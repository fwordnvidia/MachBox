// SPDX-License-Identifier: MIT
// MachBox L2 Zero-JIT FNA / MonoGame / .NET CIL iOS ARM64 Runner (dlopen'd on demand)
// Embeds Microsoft MonoVM (libmonosgen-2.0.dylib) strictly in MONO_AOT_MODE_INTERP_ONLY (8)
// with P/Invoke DllMap + PINVOKE_OVERRIDE redirects to @loader_path/{libSDL3,libFNA3D,libFAudio}.dylib
// and preloaded .NET native shims.

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#include <dlfcn.h>
#include <math.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <string>

#include "machbox_l1_runner.h"

extern "C" {
int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
#ifndef CS_OPS_STATUS
#define CS_OPS_STATUS 0
#endif
#ifndef CS_DEBUGGED
#define CS_DEBUGGED 0x10000000
#endif
}

enum {
    MC_MONO_AOT_MODE_INTERP = 5,
    MC_MONO_AOT_MODE_INTERP_ONLY = 8,
};

typedef void (*fn_mono_jit_set_aot_mode)(int mode);
typedef void (*fn_mono_aot_register_module)(void **aot_info);
typedef void (*fn_mono_dllmap_insert)(void *assembly, const char *dll, const char *func, const char *tdll, const char *tfunc);
typedef void *(*fn_mono_dl_fallback_load)(const char *name, int flags, char **err, void *user_data);
typedef void *(*fn_mono_dl_fallback_symbol)(void *handle, const char *name, char **err, void *user_data);
typedef void *(*fn_mono_dl_fallback_close)(void *handle, void *user_data);
typedef void *(*fn_mono_dl_fallback_register)(
    fn_mono_dl_fallback_load load_func,
    fn_mono_dl_fallback_symbol symbol_func,
    fn_mono_dl_fallback_close close_func,
    void *user_data
);
typedef int (*fn_monovm_initialize)(int propertyCount, const char **propertyKeys, const char **propertyValues);
typedef int (*fn_monovm_execute_assembly)(int argc, const char **argv, const char *managedAssemblyPath, unsigned int *exitCode);
typedef int (*fn_monovm_shutdown)(int *latchedExitCode);
typedef void (*fn_sdl_set_main_ready)(void);
typedef bool (*fn_sdl_set_hint)(const char *name, const char *value);
typedef bool (*fn_sdl_set_hint_with_priority)(const char *name, const char *value, int priority);
typedef void *(*fn_sdl_create_window)(const char *title, int w, int h, uint64_t flags);
typedef bool (*fn_sdl_show_window)(void *window);
typedef void **(*fn_sdl_get_windows)(int *count);
typedef void (*fn_sdl_free)(void *mem);
typedef uint32_t (*fn_sdl_get_window_id)(void *window);
typedef bool (*fn_sdl_get_window_size)(void *window, int *w, int *h);
typedef bool (*fn_sdl_get_window_size_in_pixels)(void *window, int *w, int *h);
typedef bool (*fn_sdl_set_window_fullscreen)(void *window, bool fullscreen);
typedef bool (*fn_sdl_set_window_size)(void *window, int w, int h);
typedef bool (*fn_sdl_sync_window)(void *window);
typedef bool (*fn_sdl_push_event)(void *event);

static const int MC_SDL_HINT_OVERRIDE = 2;
static const uint32_t MC_SDL_EVENT_WINDOW_RESIZED = 0x206;
static const uint32_t MC_SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED = 0x207;
static const uint32_t MC_SDL_EVENT_WINDOW_METAL_VIEW_RESIZED = 0x208;

typedef struct {
    uint32_t type;
    uint32_t reserved;
    uint64_t timestamp;
    uint32_t windowID;
    int32_t data1;
    int32_t data2;
} McSdlWindowEvent;

typedef union {
    uint32_t type;
    McSdlWindowEvent window;
    uint8_t padding[128];
} McSdlEvent;

static bool g_mc_fna_running = false;
static __weak UIWindow *g_mc_fna_host_window = nil;
static fn_sdl_create_window g_mc_real_sdl_create_window = NULL;
static fn_sdl_show_window g_mc_real_sdl_show_window = NULL;

static BOOL mc_fna_view_tree_has_sdl_or_metal(UIView *view, Class metalLayerCls) {
    if (!view) return NO;
    NSString *clsName = NSStringFromClass(view.class) ?: @"";
    if ([clsName hasPrefix:@"SDL_"]) return YES;
    if ((metalLayerCls && [view.layer isKindOfClass:metalLayerCls]) ||
        [view.layer respondsToSelector:@selector(setDrawableSize:)]) {
        return YES;
    }
    for (UIView *sub in view.subviews) {
        if (mc_fna_view_tree_has_sdl_or_metal(sub, metalLayerCls)) return YES;
    }
    return NO;
}

static BOOL mc_fna_is_sdl_window(UIWindow *w) {
    if (!w || w == g_mc_fna_host_window) return NO;
    NSString *wCls = NSStringFromClass(w.class) ?: @"";
    if ([wCls containsString:@"Keyboard"] ||
        [wCls containsString:@"TextEffects"] ||
        [wCls containsString:@"Remote"]) {
        return NO;
    }
    if (w.rootViewController) {
        NSString *vcCls = NSStringFromClass(w.rootViewController.class) ?: @"";
        if ([vcCls hasPrefix:@"SDL_"]) return YES;
    }
    Class metalLayerCls = NSClassFromString(@"CAMetalLayer");
    if (w.rootViewController && w.rootViewController.view &&
        mc_fna_view_tree_has_sdl_or_metal(w.rootViewController.view, metalLayerCls)) {
        return YES;
    }
    for (UIView *sub in w.subviews) {
        if (mc_fna_view_tree_has_sdl_or_metal(sub, metalLayerCls)) return YES;
    }
    return NO;
}

typedef struct {
    const char *canonical_key;
    void *handle;
} McFnaLibSlot;

#define MC_FNA_MAX_PRELOADED 32
static McFnaLibSlot g_mc_fna_preloaded[MC_FNA_MAX_PRELOADED];
static int g_mc_fna_preloaded_count = 0;

static void mc_fna_record_preloaded(const char *key, void *handle) {
    if (!key || !handle) return;
    for (int i = 0; i < g_mc_fna_preloaded_count; i++) {
        if (strcmp(g_mc_fna_preloaded[i].canonical_key, key) == 0) {
            g_mc_fna_preloaded[i].handle = handle;
            return;
        }
    }
    if (g_mc_fna_preloaded_count < MC_FNA_MAX_PRELOADED) {
        g_mc_fna_preloaded[g_mc_fna_preloaded_count].canonical_key = key;
        g_mc_fna_preloaded[g_mc_fna_preloaded_count].handle = handle;
        g_mc_fna_preloaded_count++;
    }
}

static void *mc_fna_find_preloaded(const char *key) {
    if (!key) return NULL;
    for (int i = 0; i < g_mc_fna_preloaded_count; i++) {
        if (strcmp(g_mc_fna_preloaded[i].canonical_key, key) == 0) {
            return g_mc_fna_preloaded[i].handle;
        }
    }
    return NULL;
}

static int mc_fna_is_cs_debugged(void) {
    uint32_t flags = 0;
    if (csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) == 0) {
        return (flags & CS_DEBUGGED) ? 1 : 0;
    }
    return 0;
}

static NSString *mc_fna_runner_dir(void) {
    Dl_info info;
    if (dladdr((const void *)&machbox_fna_runner_launch, &info) && info.dli_fname) {
        return [@(info.dli_fname) stringByDeletingLastPathComponent];
    }
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"Runners/FNA"];
}

static int32_t mc_fna_system_native_kill(int32_t pid, int32_t sig) {
    if (pid == (int32_t)getpid()) {
        _exit(0);
    }
    return (kill((pid_t)pid, (int)sig) == 0) ? 0 : -1;
}

static int32_t mc_fna_system_native_noop_zero(void) {
    return 0;
}

static void mc_fna_normalize_lib_stem(const char *libraryName, char *outStem, size_t outCap) {
    if (!outStem || outCap == 0) return;
    outStem[0] = '\0';
    if (!libraryName) return;

    const char *slash = strrchr(libraryName, '/');
    const char *bslash = strrchr(libraryName, '\\');
    const char *base = libraryName;
    if (slash && slash + 1 > base) base = slash + 1;
    if (bslash && bslash + 1 > base) base = bslash + 1;

    char clean[256];
    size_t j = 0;
    for (size_t i = 0; base[i] && j + 1 < sizeof(clean); i++) {
        char c = base[i];
        if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a');
        clean[j++] = c;
    }
    clean[j] = '\0';

    const char *p = clean;
    if (strncmp(p, "lib", 3) == 0) p += 3;
    strncpy(outStem, p, outCap - 1);
    outStem[outCap - 1] = '\0';

    const char *exts[] = {".dll", ".dylib", ".so.0", ".so.1", ".so"};
    for (size_t e = 0; e < sizeof(exts) / sizeof(exts[0]); e++) {
        size_t slen = strlen(outStem);
        size_t elen = strlen(exts[e]);
        if (slen > elen && strcmp(outStem + slen - elen, exts[e]) == 0) {
            outStem[slen - elen] = '\0';
            break;
        }
    }
}

static const char *mc_fna_canonical_key_for_stem(const char *stem) {
    if (!stem || !stem[0]) return NULL;
    if (strncmp(stem, "sdl3", 4) == 0 || strncmp(stem, "sdl2", 4) == 0) return "sdl3";
    if (strncmp(stem, "fna3d", 5) == 0 || strncmp(stem, "mojoshader", 10) == 0) return "fna3d";
    if (strncmp(stem, "faudio", 6) == 0) return "faudio";
    if (strncmp(stem, "theorafile", 10) == 0) return "theorafile";
    if (strcmp(stem, "steam_api") == 0 || strcmp(stem, "steam_api64") == 0 || strcmp(stem, "csteamworks") == 0) return "steam_api";
    if (strcmp(stem, "system.native") == 0) return "system.native";
    if (strcmp(stem, "system.globalization.native") == 0) return "system.globalization.native";
    if (strcmp(stem, "system.io.compression.native") == 0) return "system.io.compression.native";
    if (strcmp(stem, "system.net.security.native") == 0) return "system.net.security.native";
    if (strcmp(stem, "system.security.cryptography.native.apple") == 0) return "system.security.cryptography.native.apple";
    return NULL;
}

static bool mc_fna_rect_approx_eq(CGRect a, CGRect b) {
    return fabs(a.origin.x - b.origin.x) < 0.5 &&
           fabs(a.origin.y - b.origin.y) < 0.5 &&
           fabs(a.size.width - b.size.width) < 0.5 &&
           fabs(a.size.height - b.size.height) < 0.5;
}

static CGRect mc_fna_landscape_scene_bounds(UIWindow *w, CGFloat *outScale) {
    CGRect raw = CGRectMake(0.0, 0.0, 0.0, 0.0);
    CGFloat scale = 0.0;

    if (w && w.windowScene) {
        raw = w.windowScene.coordinateSpace.bounds;
        scale = w.windowScene.screen.scale;
    }
    if (raw.size.width <= 0.0 || raw.size.height <= 0.0) {
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
            if (![sc isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *ws = (UIWindowScene *)sc;
            if (ws.activationState == UISceneActivationStateBackground) continue;
            CGRect b = ws.coordinateSpace.bounds;
            if (b.size.width > 0.0 && b.size.height > 0.0) {
                raw = b;
                scale = ws.screen.scale;
                break;
            }
        }
    }
    if (raw.size.width <= 0.0 || raw.size.height <= 0.0) {
        UIWindow *hw = g_mc_fna_host_window;
        if (hw && hw.windowScene) {
            raw = hw.windowScene.coordinateSpace.bounds;
            scale = hw.windowScene.screen.scale;
        }
    }
    if (raw.size.width <= 0.0 || raw.size.height <= 0.0) {
        raw = UIScreen.mainScreen.bounds;
    }
    if (scale <= 0.0) {
        scale = (w && w.screen) ? w.screen.scale : UIScreen.mainScreen.scale;
    }
    if (scale <= 0.0) scale = 2.0;

    CGFloat lw = fmax(raw.size.width, raw.size.height);
    CGFloat lh = fmin(raw.size.width, raw.size.height);
    if (outScale) *outScale = scale;
    return CGRectMake(0.0, 0.0, lw, lh);
}

static void mc_fna_sync_calayer_tree(CALayer *layer,
                                     CGRect targetBounds,
                                     CGFloat scale,
                                     Class metalLayerCls,
                                     int *outMetalCount,
                                     CGSize *outLastDrawable) {
    if (!layer) return;
    BOOL isMetal = (metalLayerCls && [layer isKindOfClass:metalLayerCls]) ||
                   [layer respondsToSelector:@selector(setDrawableSize:)];
    if (isMetal) {
        CGSize targetDrawable = CGSizeMake(round(targetBounds.size.width * scale),
                                           round(targetBounds.size.height * scale));
        CAMetalLayer *ml = (CAMetalLayer *)layer;
        CGRect oldFrame = ml.frame;
        CGSize oldDrawable = ml.drawableSize;
        if (!mc_fna_rect_approx_eq(oldFrame, targetBounds) ||
            fabs(oldDrawable.width - targetDrawable.width) > 0.5 ||
            fabs(oldDrawable.height - targetDrawable.height) > 0.5 ||
            fabs(ml.contentsScale - scale) > 0.01) {
            fprintf(stderr,
                    "[MachBoxFnaRunner] updating CAMetalLayer frame=%.0fx%.0f->%.0fx%.0f scale=%.1f->%.1f drawableSize=%.0fx%.0f->%.0fx%.0f\n",
                    oldFrame.size.width, oldFrame.size.height,
                    targetBounds.size.width, targetBounds.size.height,
                    ml.contentsScale, scale,
                    oldDrawable.width, oldDrawable.height,
                    targetDrawable.width, targetDrawable.height);
            fflush(stderr);
        }
        ml.frame = targetBounds;
        ml.contentsScale = scale;
        ml.drawableSize = targetDrawable;
        if (outMetalCount) (*outMetalCount)++;
        if (outLastDrawable) *outLastDrawable = targetDrawable;
    }
    NSArray<CALayer *> *sublayers = [layer.sublayers copy];
    for (CALayer *sub in sublayers) {
        mc_fna_sync_calayer_tree(sub, targetBounds, scale, metalLayerCls, outMetalCount, outLastDrawable);
    }
}

static void mc_fna_sync_view_tree(UIView *view,
                                  CGRect targetBounds,
                                  CGFloat scale,
                                  Class metalLayerCls,
                                  int depth,
                                  int *outMetalCount,
                                  CGSize *outLastDrawable) {
    if (!view) return;
    if ([view isKindOfClass:UITextField.class] || [view isKindOfClass:UITextView.class]) {
        return;
    }

    NSString *clsName = NSStringFromClass(view.class) ?: @"";
    BOOL isMetalView = (metalLayerCls && [view.layer isKindOfClass:metalLayerCls]) ||
                       [view.layer respondsToSelector:@selector(setDrawableSize:)];
    BOOL isSdlContainer = [clsName hasPrefix:@"SDL_"];

    if (isMetalView || isSdlContainer) {
        CGRect oldFrame = view.frame;
        if (!mc_fna_rect_approx_eq(oldFrame, targetBounds)) {
            fprintf(stderr,
                    "[MachBoxFnaRunner] resizing view %s (depth=%d metal=%d) frame=%.0fx%.0f->%.0fx%.0f\n",
                    clsName.UTF8String, depth, isMetalView ? 1 : 0,
                    oldFrame.size.width, oldFrame.size.height,
                    targetBounds.size.width, targetBounds.size.height);
            fflush(stderr);
        }
        view.frame = targetBounds;
        view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        view.autoresizesSubviews = YES;
        view.contentScaleFactor = scale;
        if (isMetalView) {
            [view setNeedsLayout];
            [view layoutIfNeeded];
        }
    }

    mc_fna_sync_calayer_tree(view.layer, targetBounds, scale, metalLayerCls, outMetalCount, outLastDrawable);

    NSArray<UIView *> *subviews = [view.subviews copy];
    for (UIView *sub in subviews) {
        mc_fna_sync_view_tree(sub, targetBounds, scale, metalLayerCls, depth + 1, outMetalCount, outLastDrawable);
    }
}

static void mc_fna_sync_sdl_windows(int targetW, int targetH, int pixelW, int pixelH, BOOL forcePushEvents) {
    void *sdlHandle = mc_fna_find_preloaded("sdl3");
    if (!sdlHandle || targetW <= 0 || targetH <= 0) return;

    fn_sdl_get_windows getWindows = (fn_sdl_get_windows)dlsym(sdlHandle, "SDL_GetWindows");
    fn_sdl_free sdlFree = (fn_sdl_free)dlsym(sdlHandle, "SDL_free");
    fn_sdl_get_window_id getWinId = (fn_sdl_get_window_id)dlsym(sdlHandle, "SDL_GetWindowID");
    fn_sdl_get_window_size getWinSize = (fn_sdl_get_window_size)dlsym(sdlHandle, "SDL_GetWindowSize");
    fn_sdl_get_window_size_in_pixels getWinPixels = (fn_sdl_get_window_size_in_pixels)dlsym(sdlHandle, "SDL_GetWindowSizeInPixels");
    fn_sdl_set_window_fullscreen setFullscreen = (fn_sdl_set_window_fullscreen)dlsym(sdlHandle, "SDL_SetWindowFullscreen");
    fn_sdl_set_window_size setWinSize = (fn_sdl_set_window_size)dlsym(sdlHandle, "SDL_SetWindowSize");
    fn_sdl_sync_window syncWin = (fn_sdl_sync_window)dlsym(sdlHandle, "SDL_SyncWindow");
    fn_sdl_push_event pushEvent = (fn_sdl_push_event)dlsym(sdlHandle, "SDL_PushEvent");
    if (!getWindows) return;

    int count = 0;
    void **wins = getWindows(&count);
    if (!wins) return;

    for (int i = 0; i < count; i++) {
        void *sdlWin = wins[i];
        if (!sdlWin) continue;
        int curW = 0, curH = 0, curPW = 0, curPH = 0;
        if (getWinSize) getWinSize(sdlWin, &curW, &curH);
        if (getWinPixels) getWinPixels(sdlWin, &curPW, &curPH);
        uint32_t winId = getWinId ? getWinId(sdlWin) : 0;
        BOOL sizeChanged = (curW != targetW || curH != targetH);
        BOOL pixelChanged = (curPW != pixelW || curPH != pixelH);

        if (sizeChanged) {
            if (setFullscreen) setFullscreen(sdlWin, true);
            if (setWinSize) setWinSize(sdlWin, targetW, targetH);
            if (syncWin) syncWin(sdlWin);
            if (getWinSize) getWinSize(sdlWin, &curW, &curH);
            if (getWinPixels) getWinPixels(sdlWin, &curPW, &curPH);
        }

        if (pushEvent && winId != 0 && (sizeChanged || pixelChanged || forcePushEvents)) {
            McSdlEvent ev;
            memset(&ev, 0, sizeof(ev));
            ev.window.type = MC_SDL_EVENT_WINDOW_RESIZED;
            ev.window.windowID = winId;
            ev.window.data1 = targetW;
            ev.window.data2 = targetH;
            pushEvent(&ev);

            memset(&ev, 0, sizeof(ev));
            ev.window.type = MC_SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED;
            ev.window.windowID = winId;
            ev.window.data1 = pixelW;
            ev.window.data2 = pixelH;
            pushEvent(&ev);

            memset(&ev, 0, sizeof(ev));
            ev.window.type = MC_SDL_EVENT_WINDOW_METAL_VIEW_RESIZED;
            ev.window.windowID = winId;
            ev.window.data1 = pixelW;
            ev.window.data2 = pixelH;
            pushEvent(&ev);
        }

        fprintf(stderr,
                "[MachBoxFnaRunner] SDL_Window id=%u size=%dx%d pixels=%dx%d target=%dx%d targetPixels=%dx%d\n",
                winId, curW, curH, curPW, curPH, targetW, targetH, pixelW, pixelH);
        fflush(stderr);
    }

    if (sdlFree) sdlFree(wins);
}

static void mc_fna_sync_single_window_viewport(UIWindow *w, const char *reason, BOOL pushEvents) {
    if (!g_mc_fna_running || !mc_fna_is_sdl_window(w)) return;

    CGFloat scale = 2.0;
    CGRect full = mc_fna_landscape_scene_bounds(w, &scale);
    if (full.size.width <= 0.0 || full.size.height <= 0.0) return;

    w.frame = full;
    w.backgroundColor = [UIColor blackColor];
    w.autoresizesSubviews = YES;

    UIView *rv = w.rootViewController ? w.rootViewController.view : nil;
    if (rv) {
        rv.frame = w.bounds;
        rv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        rv.autoresizesSubviews = YES;
        rv.contentScaleFactor = scale;
    }

    Class metalLayerCls = NSClassFromString(@"CAMetalLayer");
    int metalCount = 0;
    CGSize lastDrawable = CGSizeMake(0.0, 0.0);
    BOOL walkedRv = NO;
    NSArray<UIView *> *topSubviews = [w.subviews copy];
    for (UIView *sub in topSubviews) {
        if (sub == rv) walkedRv = YES;
        mc_fna_sync_view_tree(sub, w.bounds, scale, metalLayerCls, 0, &metalCount, &lastDrawable);
    }
    if (rv && !walkedRv) {
        mc_fna_sync_view_tree(rv, w.bounds, scale, metalLayerCls, 0, &metalCount, &lastDrawable);
    }

    int targetW = (int)lround(full.size.width);
    int targetH = (int)lround(full.size.height);
    int pixelW = (int)lround(full.size.width * scale);
    int pixelH = (int)lround(full.size.height * scale);
    mc_fna_sync_sdl_windows(targetW, targetH, pixelW, pixelH, pushEvents);

    fprintf(stderr,
            "[MachBoxFnaRunner] fitted SDL3 UIWindow (%s, win=%s, vc=%s) to full scene bounds %.0fx%.0f scale=%.1f metalLayers=%d drawableSize=%.0fx%.0f\n",
            reason ?: "sync",
            NSStringFromClass(w.class).UTF8String ?: "UIWindow",
            w.rootViewController ? (NSStringFromClass(w.rootViewController.class).UTF8String ?: "VC") : "nil",
            full.size.width, full.size.height, scale,
            metalCount, lastDrawable.width, lastDrawable.height);
    fflush(stderr);
}

static void mc_fna_sync_window_viewport(UIWindow *targetWin, const char *reason, BOOL pushEvents) {
    static BOOL g_inViewportSync = NO;
    if (!g_mc_fna_running || g_inViewportSync) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            mc_fna_sync_window_viewport(targetWin, reason, pushEvents);
        });
        return;
    }
    g_inViewportSync = YES;
    if (targetWin) {
        if (mc_fna_is_sdl_window(targetWin)) {
            mc_fna_sync_single_window_viewport(targetWin, reason, pushEvents);
        }
    } else {
        BOOL syncedAny = NO;
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
            if (![sc isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *ws = (UIWindowScene *)sc;
            for (UIWindow *w in ws.windows) {
                if (mc_fna_is_sdl_window(w)) {
                    mc_fna_sync_single_window_viewport(w, reason, pushEvents);
                    syncedAny = YES;
                }
            }
        }
        if (!syncedAny) {
            CGFloat scale = 2.0;
            CGRect full = mc_fna_landscape_scene_bounds(nil, &scale);
            mc_fna_sync_sdl_windows((int)lround(full.size.width),
                                    (int)lround(full.size.height),
                                    (int)lround(full.size.width * scale),
                                    (int)lround(full.size.height * scale),
                                    pushEvents);
        }
    }
    g_inViewportSync = NO;
}

static void *mc_fna_sdl_create_window_hook(const char *title, int w, int h, uint64_t flags) {
    if (!g_mc_real_sdl_create_window) {
        void *sdlHandle = mc_fna_find_preloaded("sdl3");
        if (sdlHandle) {
            g_mc_real_sdl_create_window = (fn_sdl_create_window)dlsym(sdlHandle, "SDL_CreateWindow");
        }
    }
    if (!g_mc_real_sdl_create_window) return NULL;

    CGFloat scale = 2.0;
    CGRect full = mc_fna_landscape_scene_bounds(nil, &scale);
    int effW = (full.size.width > 0.0) ? (int)lround(full.size.width) : w;
    int effH = (full.size.height > 0.0) ? (int)lround(full.size.height) : h;
    fprintf(stderr,
            "[MachBoxFnaRunner] SDL_CreateWindow hook requested=%dx%d -> landscape=%dx%d flags=0x%llx\n",
            w, h, effW, effH, (unsigned long long)flags);
    fflush(stderr);

    void *win = g_mc_real_sdl_create_window(title, effW, effH, flags);
    if (win) {
        mc_fna_sync_window_viewport(nil, "SDL_CreateWindow", NO);
    }
    return win;
}

static bool mc_fna_sdl_show_window_hook(void *window) {
    if (!g_mc_real_sdl_show_window) {
        void *sdlHandle = mc_fna_find_preloaded("sdl3");
        if (sdlHandle) {
            g_mc_real_sdl_show_window = (fn_sdl_show_window)dlsym(sdlHandle, "SDL_ShowWindow");
        }
    }
    if (!g_mc_real_sdl_show_window) return false;
    bool ok = g_mc_real_sdl_show_window(window);
    mc_fna_sync_window_viewport(nil, "SDL_ShowWindow", YES);
    return ok;
}

static void *mc_fna_pinvoke_override(const char *libraryName, const char *entrypointName) {
    if (!libraryName || !entrypointName) return NULL;
    char stem[256];
    mc_fna_normalize_lib_stem(libraryName, stem, sizeof(stem));

    if (strcmp(stem, "system.native") == 0) {
        if (strcmp(entrypointName, "SystemNative_Kill") == 0) {
            return (void *)&mc_fna_system_native_kill;
        }
        if (strcmp(entrypointName, "SystemNative_ConfigureTerminalForChildProcess") == 0) {
            return (void *)&mc_fna_system_native_noop_zero;
        }
    }

    const char *key = mc_fna_canonical_key_for_stem(stem);
    if (!key) return NULL;
    void *h = mc_fna_find_preloaded(key);
    if (!h) {
        fprintf(stderr, "[MachBoxFnaRunner] PINVOKE_OVERRIDE missing preloaded handle for lib=%s key=%s sym=%s\n",
                libraryName, key, entrypointName);
        fflush(stderr);
        return NULL;
    }
    if (strcmp(key, "sdl3") == 0) {
        if (strcmp(entrypointName, "SDL_CreateWindow") == 0) {
            if (!g_mc_real_sdl_create_window) {
                g_mc_real_sdl_create_window = (fn_sdl_create_window)dlsym(h, "SDL_CreateWindow");
            }
            if (g_mc_real_sdl_create_window) {
                return (void *)&mc_fna_sdl_create_window_hook;
            }
        }
        if (strcmp(entrypointName, "SDL_ShowWindow") == 0) {
            if (!g_mc_real_sdl_show_window) {
                g_mc_real_sdl_show_window = (fn_sdl_show_window)dlsym(h, "SDL_ShowWindow");
            }
            if (g_mc_real_sdl_show_window) {
                return (void *)&mc_fna_sdl_show_window_hook;
            }
        }
    }
    void *sym = dlsym(h, entrypointName);
    if (!sym && (strcmp(key, "sdl3") == 0 || strcmp(key, "fna3d") == 0 || strcmp(key, "faudio") == 0 || strcmp(key, "theorafile") == 0)) {
        fprintf(stderr, "[MachBoxFnaRunner] PINVOKE_OVERRIDE unresolved sym=%s in lib=%s (key=%s)\n",
                entrypointName, libraryName, key);
        fflush(stderr);
    }
    return sym;
}

static void *mc_fna_dl_fallback_load(const char *name, int flags, char **err, void *user_data) {
    (void)flags;
    (void)err;
    const char *dir = (const char *)user_data;
    if (!name || !dir || !dir[0]) return NULL;
    const char *slash = strrchr(name, '/');
    const char *base = slash ? (slash + 1) : name;
    if (!base[0]) return NULL;

    char stem[256];
    mc_fna_normalize_lib_stem(base, stem, sizeof(stem));
    const char *key = mc_fna_canonical_key_for_stem(stem);
    if (key) {
        void *pre = mc_fna_find_preloaded(key);
        if (pre) return pre;
    }

    char cand[1024];
    snprintf(cand, sizeof(cand), "%s/%s", dir, base);
    if (access(cand, R_OK) == 0) {
        return dlopen(cand, RTLD_NOW | RTLD_GLOBAL);
    }
    if (!strstr(base, ".dylib") && !strstr(base, ".dll")) {
        snprintf(cand, sizeof(cand), "%s/%s.dylib", dir, base);
        if (access(cand, R_OK) == 0) {
            return dlopen(cand, RTLD_NOW | RTLD_GLOBAL);
        }
        if (strncmp(base, "lib", 3) != 0) {
            snprintf(cand, sizeof(cand), "%s/lib%s.dylib", dir, base);
            if (access(cand, R_OK) == 0) {
                return dlopen(cand, RTLD_NOW | RTLD_GLOBAL);
            }
        }
    }
    return NULL;
}

static void *mc_fna_dl_fallback_symbol(void *handle, const char *name, char **err, void *user_data) {
    (void)err;
    (void)user_data;
    return (handle && name) ? dlsym(handle, name) : NULL;
}

static void *mc_fna_dl_fallback_close(void *handle, void *user_data) {
    (void)handle;
    (void)user_data;
    return NULL;
}

static void mc_fna_register_dllmap(fn_mono_dllmap_insert ins, NSString *runnerDir) {
    if (!ins) return;
    NSString *sdl3 = [runnerDir stringByAppendingPathComponent:@"libSDL3.dylib"];
    NSString *fna3d = [runnerDir stringByAppendingPathComponent:@"libFNA3D.dylib"];
    NSString *faudio = [runnerDir stringByAppendingPathComponent:@"libFAudio.dylib"];
    NSString *theora = [runnerDir stringByAppendingPathComponent:@"libtheorafile.dylib"];
    NSString *sysNative = [runnerDir stringByAppendingPathComponent:@"libSystem.Native.dylib"];
    NSString *sysGlob = [runnerDir stringByAppendingPathComponent:@"libSystem.Globalization.Native.dylib"];
    NSString *sysComp = [runnerDir stringByAppendingPathComponent:@"libSystem.IO.Compression.Native.dylib"];
    NSString *sysNet = [runnerDir stringByAppendingPathComponent:@"libSystem.Net.Security.Native.dylib"];
    NSString *sysCrypto = [runnerDir stringByAppendingPathComponent:@"libSystem.Security.Cryptography.Native.Apple.dylib"];

    const char *sdlNames[] = {
        "SDL3", "SDL3.dll", "libSDL3", "libSDL3.dylib", "libSDL3.so", "libSDL3.so.0", "sdl3", "sdl3.dll",
        "SDL2", "SDL2.dll", "libSDL2", "libSDL2.dylib", "libSDL2-2.0.so.0", "libSDL2-2.0.0.dylib", "sdl2", "sdl2.dll",
    };
    for (size_t i = 0; i < sizeof(sdlNames) / sizeof(sdlNames[0]); i++) {
        ins(NULL, sdlNames[i], NULL, sdl3.UTF8String, NULL);
    }

    const char *fnaNames[] = {
        "FNA3D", "FNA3D.dll", "libFNA3D", "libFNA3D.dylib", "libFNA3D.0.dylib", "libFNA3D.so", "libFNA3D.so.0", "fna3d", "fna3d.dll",
        "mojoshader", "mojoshader.dll", "libmojoshader", "libmojoshader.dylib", "libmojoshader.so",
    };
    for (size_t i = 0; i < sizeof(fnaNames) / sizeof(fnaNames[0]); i++) {
        ins(NULL, fnaNames[i], NULL, fna3d.UTF8String, NULL);
    }

    const char *faudioNames[] = {
        "FAudio", "FAudio.dll", "libFAudio", "libFAudio.dylib", "libFAudio.0.dylib", "libFAudio.so", "libFAudio.so.0", "faudio", "faudio.dll",
    };
    for (size_t i = 0; i < sizeof(faudioNames) / sizeof(faudioNames[0]); i++) {
        ins(NULL, faudioNames[i], NULL, faudio.UTF8String, NULL);
    }

    if ([NSFileManager.defaultManager fileExistsAtPath:theora]) {
        const char *theoraNames[] = {
            "libtheorafile", "libtheorafile.dll", "libtheorafile.dylib", "libtheorafile.so", "theorafile", "theorafile.dll",
        };
        for (size_t i = 0; i < sizeof(theoraNames) / sizeof(theoraNames[0]); i++) {
            ins(NULL, theoraNames[i], NULL, theora.UTF8String, NULL);
        }
    }

    ins(NULL, "libSystem.Native", NULL, sysNative.UTF8String, NULL);
    ins(NULL, "libSystem.Globalization.Native", NULL, sysGlob.UTF8String, NULL);
    ins(NULL, "libSystem.IO.Compression.Native", NULL, sysComp.UTF8String, NULL);
    ins(NULL, "libSystem.Net.Security.Native", NULL, sysNet.UTF8String, NULL);
    ins(NULL, "libSystem.Security.Cryptography.Native.Apple", NULL, sysCrypto.UTF8String, NULL);
}

static NSString *mc_fna_collect_tpa(NSString *bclDir, NSString *gameDir, NSString *entryPath) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *items = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    // 1. .NET 8 BCL assemblies FIRST so System.Private.CoreLib / mscorlib never collide with game copies.
    if (bclDir.length && [fm fileExistsAtPath:bclDir]) {
        NSArray<NSString *> *bclList = [[fm contentsOfDirectoryAtPath:bclDir error:nil]
                                        sortedArrayUsingSelector:@selector(compare:)] ?: @[];
        for (NSString *fn in bclList) {
            NSString *low = fn.lowercaseString;
            if (![low hasSuffix:@".dll"]) continue;
            if ([seen containsObject:low]) continue;
            [seen addObject:low];
            [items addObject:[bclDir stringByAppendingPathComponent:fn]];
        }
    }

    // 2. Entry assembly explicitly next.
    if (entryPath.length && [fm fileExistsAtPath:entryPath]) {
        NSString *low = entryPath.lastPathComponent.lowercaseString;
        if (![seen containsObject:low]) {
            [seen addObject:low];
            [items addObject:entryPath];
        }
    }

    // 3. Managed .dll / .exe inside gameDir (recursive top 4 levels, skipping colliding BCL names).
    if (gameDir.length && [fm fileExistsAtPath:gameDir]) {
        NSDirectoryEnumerator<NSString *> *en = [fm enumeratorAtPath:gameDir];
        NSString *rel = nil;
        while ((rel = [en nextObject])) {
            if ([rel hasPrefix:@"."]) continue;
            if ([rel pathComponents].count > 4) continue;
            NSString *lowName = rel.lastPathComponent.lowercaseString;
            if (![lowName hasSuffix:@".dll"] && ![lowName hasSuffix:@".exe"]) continue;
            if ([seen containsObject:lowName]) continue;
            NSString *full = [gameDir stringByAppendingPathComponent:rel];
            BOOL isDir = NO;
            if ([fm fileExistsAtPath:full isDirectory:&isDir] && !isDir) {
                [seen addObject:lowName];
                [items addObject:full];
            }
        }
    }
    return [items componentsJoinedByString:@":"];
}

extern "C" __attribute__((visibility("default")))
int32_t machbox_fna_runner_launch(const MachBoxL1RunnerConfig *cfg) {
    if (!cfg || cfg->struct_size < sizeof(uint32_t) * 2 || cfg->abi_version != MACHBOX_L1_RUNNER_ABI_VERSION) {
        fprintf(stderr, "[MachBoxFnaRunner] ERROR: invalid MachBoxL1RunnerConfig\n");
        fflush(stderr);
        return -1;
    }
    if (!cfg->payload_path || !cfg->payload_path[0]) {
        fprintf(stderr, "[MachBoxFnaRunner] ERROR: empty payload_path\n");
        fflush(stderr);
        return -2;
    }
    if (g_mc_fna_running) {
        fprintf(stderr, "[MachBoxFnaRunner] ERROR: FNA runner already active\n");
        fflush(stderr);
        return -3;
    }
    g_mc_fna_running = true;

    std::string payload(cfg->payload_path);
    std::string gameDir(cfg->game_dir ? cfg->game_dir : "");
    std::string saveDir(cfg->save_dir ? cfg->save_dir : "");
    UIWindow *hostWin = (__bridge UIWindow *)cfg->host_ui_window;
    NSString *runnerDir = mc_fna_runner_dir();
    const int csDbg = mc_fna_is_cs_debugged();

    setvbuf(stdout, NULL, _IONBF, 0);
    setvbuf(stderr, NULL, _IONBF, 0);

    fprintf(stderr, "[MachBoxFnaRunner] CS_DEBUGGED=%d jit_enabled=0 mono_aot_mode=INTERP_ONLY runner_dir=%s payload=%s save_dir=%s\n",
            csDbg, runnerDir.UTF8String, payload.c_str(), saveDir.c_str());
    fflush(stderr);

    if (!saveDir.empty()) {
        setenv("MACHBOX_SAVE_DIR", saveDir.c_str(), 1);
        [[NSFileManager defaultManager] createDirectoryAtPath:@(saveDir.c_str())
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *nsPayload = @(payload.c_str());
        NSString *nsGameDir = !gameDir.empty() ? @(gameDir.c_str()) : nsPayload.stringByDeletingLastPathComponent;
        NSString *monoPath = [runnerDir stringByAppendingPathComponent:@"libmonosgen-2.0.dylib"];
        NSString *bclDir = [runnerDir stringByAppendingPathComponent:@"mono_bcl"];

        setenv("DOTNET_SYSTEM_GLOBALIZATION_INVARIANT", "1", 0);
        setenv("FNA3D_FORCE_DRIVER", "SDLGPU", 0);
        setenv("SDL_GPU_DRIVER", "metal", 0);
        setenv("MC_HOST_CONTROLS_MONO_AOT", "1", 1);

        struct PreloadSpec {
            const char *key;
            const char *filename;
        };
        const PreloadSpec specs[] = {
            {"sdl3", "libSDL3.dylib"},
            {"faudio", "libFAudio.dylib"},
            {"fna3d", "libFNA3D.dylib"},
            {"theorafile", "libtheorafile.dylib"},
            {"system.native", "libSystem.Native.dylib"},
            {"system.globalization.native", "libSystem.Globalization.Native.dylib"},
            {"system.io.compression.native", "libSystem.IO.Compression.Native.dylib"},
            {"system.net.security.native", "libSystem.Net.Security.Native.dylib"},
            {"system.security.cryptography.native.apple", "libSystem.Security.Cryptography.Native.Apple.dylib"},
        };
        for (size_t i = 0; i < sizeof(specs) / sizeof(specs[0]); i++) {
            NSString *lp = [runnerDir stringByAppendingPathComponent:@(specs[i].filename)];
            if (![fm fileExistsAtPath:lp]) continue;
            fprintf(stderr, "[MachBoxFnaRunner] preloading %s\n", specs[i].filename);
            fflush(stderr);
            void *lh = dlopen(lp.UTF8String, RTLD_NOW | RTLD_GLOBAL);
            if (!lh) {
                fprintf(stderr, "[MachBoxFnaRunner] warning dlopen(%s): %s\n", lp.UTF8String, dlerror() ?: "unknown");
                fflush(stderr);
            } else {
                mc_fna_record_preloaded(specs[i].key, lh);
                fprintf(stderr, "[MachBoxFnaRunner] preloaded %s ok=%p\n", specs[i].filename, lh);
                fflush(stderr);
            }
        }

        // Preload libMachBoxSteamShim.dylib for P/Invoke routing (steam_api / steam_api64 / libsteam_api / CSteamworks)
        {
            NSMutableArray<NSString *> *steamCands = [NSMutableArray array];
            [steamCands addObject:[runnerDir stringByAppendingPathComponent:@"libMachBoxSteamShim.dylib"]];
            [steamCands addObject:[[runnerDir stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"SteamShim/libMachBoxSteamShim.dylib"]];
            NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
            if (docs.length) {
                [steamCands addObject:[docs stringByAppendingPathComponent:@"Runners/SteamShim/libMachBoxSteamShim.dylib"]];
            }
            NSString *fw = NSBundle.mainBundle.privateFrameworksPath;
            if (fw.length) {
                [steamCands addObject:[fw stringByAppendingPathComponent:@"libMachBoxSteamShim.dylib"]];
            }
            for (NSString *sp in steamCands) {
                if (![fm fileExistsAtPath:sp]) continue;
                void *sh = dlopen(sp.UTF8String, RTLD_NOW | RTLD_GLOBAL);
                if (sh) {
                    mc_fna_record_preloaded("steam_api", sh);
                    fprintf(stderr, "[MachBoxFnaRunner] preloaded steam_api shim from %s ok=%p\n", sp.UTF8String, sh);
                    fflush(stderr);
                    break;
                } else {
                    fprintf(stderr, "[MachBoxFnaRunner] warning dlopen(%s): %s\n", sp.UTF8String, dlerror() ?: "unknown");
                }
            }
        }

        void *sdlHandle = mc_fna_find_preloaded("sdl3");
        if (sdlHandle) {
            fn_sdl_set_hint setHint = (fn_sdl_set_hint)dlsym(sdlHandle, "SDL_SetHint");
            fn_sdl_set_hint_with_priority setHintPri =
                (fn_sdl_set_hint_with_priority)dlsym(sdlHandle, "SDL_SetHintWithPriority");
            fn_sdl_set_main_ready setMainReady = (fn_sdl_set_main_ready)dlsym(sdlHandle, "SDL_SetMainReady");
            g_mc_real_sdl_create_window = (fn_sdl_create_window)dlsym(sdlHandle, "SDL_CreateWindow");
            g_mc_real_sdl_show_window = (fn_sdl_show_window)dlsym(sdlHandle, "SDL_ShowWindow");
            if (setHintPri) {
                setHintPri("SDL_IOS_HIDE_HOME_INDICATOR", "1", MC_SDL_HINT_OVERRIDE);
                setHintPri("SDL_ORIENTATIONS", "LandscapeLeft LandscapeRight", MC_SDL_HINT_OVERRIDE);
            } else if (setHint) {
                setHint("SDL_IOS_HIDE_HOME_INDICATOR", "1");
                setHint("SDL_ORIENTATIONS", "LandscapeLeft LandscapeRight");
            }
            if (setMainReady) {
                setMainReady();
            }
        }

        fprintf(stderr, "[MachBoxFnaRunner] dlopening %s\n", monoPath.lastPathComponent.UTF8String);
        fflush(stderr);
        void *mono = dlopen(monoPath.UTF8String, RTLD_NOW | RTLD_GLOBAL);
        if (!mono) {
            fprintf(stderr, "[MachBoxFnaRunner] ERROR dlopen(%s): %s\n", monoPath.UTF8String, dlerror() ?: "unknown");
            fflush(stderr);
            g_mc_fna_running = false;
            return;
        }

        fn_mono_dl_fallback_register regDlFallback =
            (fn_mono_dl_fallback_register)dlsym(mono, "mono_dl_fallback_register");
        if (regDlFallback) {
            regDlFallback(mc_fna_dl_fallback_load, mc_fna_dl_fallback_symbol,
                          mc_fna_dl_fallback_close, strdup(runnerDir.UTF8String));
            if (nsGameDir.length && ![nsGameDir isEqualToString:runnerDir]) {
                regDlFallback(mc_fna_dl_fallback_load, mc_fna_dl_fallback_symbol,
                              mc_fna_dl_fallback_close, strdup(nsGameDir.UTF8String));
            }
        }

        fn_mono_jit_set_aot_mode setAot = (fn_mono_jit_set_aot_mode)dlsym(mono, "mono_jit_set_aot_mode");
        fn_mono_aot_register_module regAot = (fn_mono_aot_register_module)dlsym(mono, "mono_aot_register_module");
        fn_monovm_initialize initFn = (fn_monovm_initialize)dlsym(mono, "monovm_initialize");
        fn_monovm_execute_assembly execFn = (fn_monovm_execute_assembly)dlsym(mono, "monovm_execute_assembly");
        fn_monovm_shutdown shutFn = (fn_monovm_shutdown)dlsym(mono, "monovm_shutdown");

        // Load precompiled CoreLib AOT trampoline module so non-JIT iOS (CS_DEBUGGED=0)
        // never calls mono_arch_create_sdb_trampoline() / mmap(PROT_EXEC).
        NSString *corlibAotPath = [runnerDir stringByAppendingPathComponent:@"libSystem.Private.CoreLib.aot.dylib"];
        void ***corlibAotSym = NULL;
        if ([fm fileExistsAtPath:corlibAotPath]) {
            void *aotLib = dlopen(corlibAotPath.UTF8String, RTLD_NOW | RTLD_GLOBAL);
            if (aotLib) {
                corlibAotSym = (void ***)dlsym(aotLib, "mono_aot_module_System_Private_CoreLib_info");
            } else {
                fprintf(stderr, "[MachBoxFnaRunner] warning dlopen(%s): %s\n", corlibAotPath.UTF8String, dlerror() ?: "unknown");
            }
        }
        BOOL hasCorlibAot = (corlibAotSym && *corlibAotSym && regAot);
        const char *aotModeEnv = getenv("MC_FNA_AOT_MODE");
        int aotMode = aotModeEnv ? atoi(aotModeEnv) : (hasCorlibAot ? MC_MONO_AOT_MODE_INTERP : MC_MONO_AOT_MODE_INTERP_ONLY);
        if (setAot) setAot(aotMode);
        if (aotMode == MC_MONO_AOT_MODE_INTERP && hasCorlibAot) {
            const char *monoEnvOpts = getenv("MONO_ENV_OPTIONS");
            if (monoEnvOpts && strstr(monoEnvOpts, "--interp")) {
                unsetenv("MONO_ENV_OPTIONS");
            }
            regAot(*corlibAotSym);
            fprintf(stderr, "[MachBoxFnaRunner] registered CoreLib AOT trampoline module (zero-JIT interp mode=%d)\n", aotMode);
            fflush(stderr);
        }
        // NOTE: .NET 8 iOS MonoVM stubs mono_dllmap_insert() as g_assert_not_reached() (SIGABRT).
        // All P/Invoke redirects (SDL3/SDL2, FNA3D/mojoshader, FAudio, theorafile, System.*Native)
        // are handled via PINVOKE_OVERRIDE (mc_fna_pinvoke_override) + mono_dl_fallback_register.
        (void)mc_fna_register_dllmap;

        if (!initFn || !execFn) {
            fprintf(stderr, "[MachBoxFnaRunner] ERROR missing monovm_initialize / monovm_execute_assembly\n");
            fflush(stderr);
            g_mc_fna_running = false;
            return;
        }

        NSString *tpa = mc_fna_collect_tpa(bclDir, nsGameDir, nsPayload);
        NSString *appPaths = [NSString stringWithFormat:@"%@:%@", nsGameDir, bclDir];
        NSString *nativeDirs = [NSString stringWithFormat:@"%@:%@", runnerDir, nsGameDir];
        char pinvokePtrBuf[32];
        snprintf(pinvokePtrBuf, sizeof(pinvokePtrBuf), "%llu", (unsigned long long)(uintptr_t)&mc_fna_pinvoke_override);

        // Keep host launcher hidden once SDL3 creates its window, and ensure SDL3's UIWindow,
        // CAMetalLayer-backed subviews, drawableSize, and SDL_Window/FNA3D swapchain match the
        // full landscape UIWindowScene coordinate space (avoids portrait-width clipping/squish).
        g_mc_fna_host_window = hostWin;
        if (hostWin) {
            hostWin.rootViewController.view.hidden = YES;
            hostWin.hidden = YES;
        }
        id<NSObject> obsVisible = [[NSNotificationCenter defaultCenter]
            addObserverForName:UIWindowDidBecomeVisibleNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification * _Nonnull note) {
            UIWindow *w = [note.object isKindOfClass:UIWindow.class] ? (UIWindow *)note.object : nil;
            if (!mc_fna_is_sdl_window(w)) return;
            mc_fna_sync_window_viewport(w, "UIWindowDidBecomeVisible", YES);
            __weak UIWindow *weakW = w;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(100 * NSEC_PER_MSEC)),
                           dispatch_get_main_queue(), ^{
                UIWindow *sw = weakW;
                if (sw && g_mc_fna_running) mc_fna_sync_window_viewport(sw, "post-visible-100ms", NO);
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(350 * NSEC_PER_MSEC)),
                           dispatch_get_main_queue(), ^{
                UIWindow *sw = weakW;
                if (sw && g_mc_fna_running) mc_fna_sync_window_viewport(sw, "post-visible-350ms", NO);
            });
        }];
        id<NSObject> obsKey = [[NSNotificationCenter defaultCenter]
            addObserverForName:UIWindowDidBecomeKeyNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification * _Nonnull note) {
            UIWindow *w = [note.object isKindOfClass:UIWindow.class] ? (UIWindow *)note.object : nil;
            if (!mc_fna_is_sdl_window(w)) return;
            mc_fna_sync_window_viewport(w, "UIWindowDidBecomeKey", NO);
        }];
        id<NSObject> obsOrient = [[NSNotificationCenter defaultCenter]
            addObserverForName:UIDeviceOrientationDidChangeNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification * _Nonnull note) {
            (void)note;
            if (!g_mc_fna_running) return;
            mc_fna_sync_window_viewport(nil, "orientation-change", YES);
        }];

        const char *keys[] = {
            "TRUSTED_PLATFORM_ASSEMBLIES",
            "APP_PATHS",
            "NATIVE_DLL_SEARCH_DIRECTORIES",
            "APP_CONTEXT_BASE_DIRECTORY",
            "PINVOKE_OVERRIDE",
        };
        const char *vals[] = {
            tpa.UTF8String,
            appPaths.UTF8String,
            nativeDirs.UTF8String,
            nsGameDir.UTF8String,
            pinvokePtrBuf,
        };
        NSUInteger tpaCount = tpa.length ? [tpa componentsSeparatedByString:@":"].count : 0;
        fprintf(stderr, "[MachBoxFnaRunner] driver=%s/%s tpa_count=%lu bcl_dir=%s\n",
                getenv("FNA3D_FORCE_DRIVER") ?: "", getenv("SDL_GPU_DRIVER") ?: "",
                (unsigned long)tpaCount, bclDir.UTF8String);
        fflush(stderr);

        int irc = initFn(5, keys, vals);
        fprintf(stderr, "[MachBoxFnaRunner] monovm_initialize rc=%d (aot_mode=%d has_corlib_aot=%d)\n",
                irc, aotMode, hasCorlibAot ? 1 : 0);
        fflush(stderr);
        if (irc != 0) {
            [[NSNotificationCenter defaultCenter] removeObserver:obsVisible];
            [[NSNotificationCenter defaultCenter] removeObserver:obsKey];
            [[NSNotificationCenter defaultCenter] removeObserver:obsOrient];
            g_mc_fna_running = false;
            return;
        }
        chdir(nsGameDir.UTF8String);
        unsigned int exitCode = 0;
        const char *gargv[] = {nsPayload.UTF8String, nullptr};
        int erc = execFn(1, gargv, nsPayload.UTF8String, &exitCode);
        fprintf(stderr, "[MachBoxFnaRunner] assembly exited rc=%d exitCode=%u\n", erc, exitCode);
        fflush(stderr);
        if (shutFn) {
            int latched = 0;
            shutFn(&latched);
        }
        [[NSNotificationCenter defaultCenter] removeObserver:obsVisible];
        [[NSNotificationCenter defaultCenter] removeObserver:obsKey];
        [[NSNotificationCenter defaultCenter] removeObserver:obsOrient];
        g_mc_fna_running = false;
        [[NSNotificationCenter defaultCenter] postNotificationName:@"MCL1RunnerDidFinishNotification" object:nil];
    });
    return 0;
}
