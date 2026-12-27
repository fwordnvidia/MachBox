// SPDX-License-Identifier: MIT
// MachBox L1 Zero-JIT Godot 4.6.x iOS ARM64 Runner (dlopen'd on demand)

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include <string>
#include <vector>

#include "machbox_l1_runner.h"

extern "C" {
int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
#ifndef CS_OPS_STATUS
#define CS_OPS_STATUS 0
#endif
#ifndef CS_DEBUGGED
#define CS_DEBUGGED 0x10000000
#endif

extern int gargc;
extern char **gargv;
}

extern int apple_embedded_main(int argc, char *argv[]);
extern void apple_embedded_finish(void);

/* Required by Godot iOS export template (normally emitted in dummy.cpp when no plugins are enabled). */
void godot_apple_embedded_plugins_initialize() {}
void godot_apple_embedded_plugins_deinitialize() {}

@interface GDTViewController : UIViewController
@end

@interface GDTAppDelegateService : NSObject <UIApplicationDelegate, UISceneDelegate, UIWindowSceneDelegate>
+ (void)setViewController:(GDTViewController *)viewController;
+ (GDTViewController *)viewController;
@end

static int mc_godot_is_cs_debugged(void) {
    uint32_t flags = 0;
    if (csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) == 0) {
        return (flags & CS_DEBUGGED) ? 1 : 0;
    }
    return 0;
}

/* Extracts an embedded GDPC pack from a Windows .exe into a cached sidecar .pck. */
static std::string mc_godot_prepare_pck_path(const std::string &payloadPath, const std::string &gameDir) {
    NSString *nsPayload = @(payloadPath.c_str());
    NSString *ext = nsPayload.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"pck"] || [ext isEqualToString:@"zip"]) {
        return payloadPath;
    }
    FILE *f = fopen(payloadPath.c_str(), "rb");
    if (!f) return payloadPath;

    char head[4] = {0};
    if (fread(head, 1, 4, f) == 4 && memcmp(head, "GDPC", 4) == 0) {
        fclose(f);
        return payloadPath;
    }

    if (fseeko(f, 0, SEEK_END) != 0) {
        fclose(f);
        return payloadPath;
    }
    off_t fsize = ftello(f);
    if (fsize < 32 || fseeko(f, fsize - 12, SEEK_SET) != 0) {
        fclose(f);
        return payloadPath;
    }
    uint8_t trailer[12] = {0};
    if (fread(trailer, 1, 12, f) != 12 || memcmp(trailer + 8, "GDPC", 4) != 0) {
        fclose(f);
        return payloadPath;
    }
    uint64_t pckSize = 0;
    memcpy(&pckSize, trailer, sizeof(pckSize));
    if (pckSize < 20 || (off_t)(pckSize + 12) > fsize) {
        fclose(f);
        return payloadPath;
    }
    off_t pckOffset = fsize - 12 - (off_t)pckSize;
    if (fseeko(f, pckOffset, SEEK_SET) != 0 || fread(head, 1, 4, f) != 4 || memcmp(head, "GDPC", 4) != 0) {
        fclose(f);
        return payloadPath;
    }

    std::string outDir = gameDir.empty() ? std::string([nsPayload.stringByDeletingLastPathComponent UTF8String]) : gameDir;
    std::string outPck = outDir + "/MachBoxGodotGame.pck";
    struct stat srcSt, dstSt;
    if (stat(payloadPath.c_str(), &srcSt) == 0 && stat(outPck.c_str(), &dstSt) == 0 &&
        (uint64_t)dstSt.st_size == pckSize && dstSt.st_mtime >= srcSt.st_mtime) {
        fclose(f);
        return outPck;
    }

    std::string tmpPck = outPck + ".tmp";
    FILE *out = fopen(tmpPck.c_str(), "wb");
    if (!out) {
        fclose(f);
        return payloadPath;
    }
    fseeko(f, pckOffset, SEEK_SET);
    std::vector<uint8_t> buf(256 * 1024);
    uint64_t remaining = pckSize;
    bool ok = true;
    while (remaining > 0) {
        size_t chunk = remaining > buf.size() ? buf.size() : (size_t)remaining;
        size_t n = fread(buf.data(), 1, chunk, f);
        if (n != chunk || fwrite(buf.data(), 1, chunk, out) != chunk) {
            ok = false;
            break;
        }
        remaining -= n;
    }
    fclose(out);
    fclose(f);
    if (!ok) {
        unlink(tmpPck.c_str());
        return payloadPath;
    }
    rename(tmpPck.c_str(), outPck.c_str());
    fprintf(stderr, "[MachBoxGodotRunner] extracted embedded GDPC offset=%lld size=%llu -> %s\n",
            (long long)pckOffset, (unsigned long long)pckSize, outPck.c_str());
    fflush(stderr);
    return outPck;
}

static GDTAppDelegateService *g_mc_godot_service = nil;
static GDTViewController *g_mc_godot_vc = nil;
static UIWindow *g_mc_godot_window = nil;
static bool g_mc_godot_started = false;
static std::vector<std::string> g_mc_godot_arg_storage;
static std::vector<char *> g_mc_godot_argv;

static UIWindow *mc_godot_app_delegate_window(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    if (g_mc_godot_window) return g_mc_godot_window;
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
        if ([sc isKindOfClass:UIWindowScene.class]) {
            UIWindowScene *ws = (UIWindowScene *)sc;
            for (UIWindow *w in ws.windows) {
                if (w.isKeyWindow || !w.hidden) return w;
            }
        }
    }
    return nil;
}

static void mc_godot_ensure_delegate_window_selector(UIWindow *win) {
    g_mc_godot_window = win;
    id<UIApplicationDelegate> delegate = UIApplication.sharedApplication.delegate;
    if (!delegate) return;
    Class cls = [delegate class];
    if (!class_respondsToSelector(cls, @selector(window))) {
        class_addMethod(cls, @selector(window), (IMP)mc_godot_app_delegate_window, "@@:");
        fprintf(stderr, "[MachBoxGodotRunner] added -window selector to %s for GDTViewController\n",
                class_getName(cls));
        fflush(stderr);
    }
}

static void mc_godot_register_lifecycle_observers(void) {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:UIApplicationWillResignActiveNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        if (g_mc_godot_service) {
            [g_mc_godot_service applicationWillResignActive:UIApplication.sharedApplication];
        }
    }];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        if (g_mc_godot_service) {
            [g_mc_godot_service applicationDidEnterBackground:UIApplication.sharedApplication];
        }
    }];
    [nc addObserverForName:UIApplicationWillEnterForegroundNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        if (g_mc_godot_service) {
            [g_mc_godot_service applicationWillEnterForeground:UIApplication.sharedApplication];
        }
    }];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        if (g_mc_godot_service) {
            [g_mc_godot_service applicationDidBecomeActive:UIApplication.sharedApplication];
        }
    }];
    [nc addObserverForName:UIApplicationWillTerminateNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        if (g_mc_godot_service) {
            [g_mc_godot_service applicationWillTerminate:UIApplication.sharedApplication];
        }
    }];
}

extern "C" __attribute__((visibility("default")))
int32_t machbox_godot_runner_launch(const MachBoxL1RunnerConfig *cfg) {
    if (!cfg || cfg->struct_size < sizeof(uint32_t) * 2 || cfg->abi_version != MACHBOX_L1_RUNNER_ABI_VERSION) {
        fprintf(stderr, "[MachBoxGodotRunner] ERROR: invalid MachBoxL1RunnerConfig\n");
        fflush(stderr);
        return -1;
    }
    if (!cfg->payload_path || !cfg->payload_path[0]) {
        fprintf(stderr, "[MachBoxGodotRunner] ERROR: empty payload_path\n");
        fflush(stderr);
        return -2;
    }
    if (g_mc_godot_started) {
        fprintf(stderr, "[MachBoxGodotRunner] ERROR: Godot runner already active in this process\n");
        fflush(stderr);
        return -3;
    }
    g_mc_godot_started = true;

    std::string payload(cfg->payload_path);
    std::string gameDir(cfg->game_dir ? cfg->game_dir : "");
    std::string saveDir(cfg->save_dir ? cfg->save_dir : "");
    std::string pckPath = mc_godot_prepare_pck_path(payload, gameDir);
    if (!saveDir.empty()) {
        setenv("MACHBOX_SAVE_DIR", saveDir.c_str(), 1);
        [[NSFileManager defaultManager] createDirectoryAtPath:@(saveDir.c_str())
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
    }

    setvbuf(stdout, NULL, _IONBF, 0);
    setvbuf(stderr, NULL, _IONBF, 0);
    NSString *exePath = NSBundle.mainBundle.executablePath ?: @"godot";

    const int csDbg = mc_godot_is_cs_debugged();
    const char *rendererEnv = getenv("MC_GODOT_RENDERER");
    const char *renderer = (rendererEnv && rendererEnv[0]) ? rendererEnv : "metal";
    fprintf(stderr, "[MachBoxGodotRunner] CS_DEBUGGED=%d jit_enabled=0 renderer=%s pck=%s save_dir=%s target_fps=%u\n",
            csDbg, renderer, pckPath.c_str(), saveDir.c_str(), cfg->target_fps);
    fflush(stderr);

    g_mc_godot_arg_storage.clear();
    g_mc_godot_arg_storage.push_back(exePath.UTF8String);
    g_mc_godot_arg_storage.push_back("--main-pack");
    g_mc_godot_arg_storage.push_back(pckPath);
    g_mc_godot_arg_storage.push_back("--rendering-driver");
    g_mc_godot_arg_storage.push_back(renderer);
    g_mc_godot_arg_storage.push_back("--verbose");
    if (!saveDir.empty()) {
        std::string logFile = saveDir + "/godot_engine.log";
        g_mc_godot_arg_storage.push_back("--log-file");
        g_mc_godot_arg_storage.push_back(logFile);
    }
    if (cfg->target_fps > 0) {
        g_mc_godot_arg_storage.push_back("--max-fps");
        g_mc_godot_arg_storage.push_back(std::to_string(cfg->target_fps));
    }
    g_mc_godot_argv.clear();
    for (auto &s : g_mc_godot_arg_storage) {
        g_mc_godot_argv.push_back(const_cast<char *>(s.c_str()));
    }
    g_mc_godot_argv.push_back(nullptr);

    gargc = (int)g_mc_godot_arg_storage.size();
    gargv = g_mc_godot_argv.data();

    UIWindow *hostWindow = (__bridge UIWindow *)cfg->host_ui_window;
    dispatch_async(dispatch_get_main_queue(), ^{
        fprintf(stderr, "[MachBoxGodotRunner] calling apple_embedded_main(argc=%d, pack=%s, renderer=%s)\n",
                gargc, pckPath.c_str(), renderer);
        fflush(stderr);
        int rc = apple_embedded_main(gargc, gargv);
        fprintf(stderr, "[MachBoxGodotRunner] apple_embedded_main returned rc=%d\n", rc);
        fflush(stderr);
        if (rc != 0) {
            fprintf(stderr, "[MachBoxGodotRunner] ABORT attaching GDTViewController because apple_embedded_main rc=%d\n", rc);
            fflush(stderr);
            g_mc_godot_started = false;
            return;
        }

        g_mc_godot_service = [[GDTAppDelegateService alloc] init];
        g_mc_godot_vc = [[GDTViewController alloc] init];
        [GDTAppDelegateService setViewController:g_mc_godot_vc];

        UIWindow *win = hostWindow;
        if (!win) {
            for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
                if ([sc isKindOfClass:UIWindowScene.class]) {
                    win = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)sc];
                    break;
                }
            }
        }
        if (win) {
            mc_godot_ensure_delegate_window_selector(win);
            win.rootViewController = g_mc_godot_vc;
            [win makeKeyAndVisible];
        } else {
            mc_godot_ensure_delegate_window_selector(nil);
        }
        mc_godot_register_lifecycle_observers();
        fprintf(stderr, "[MachBoxGodotRunner] GDTViewController attached to UIWindow (%s)\n", win ? "ok" : "nil");
        fflush(stderr);
    });
    return 0;
}
