// SPDX-License-Identifier: MIT
// MachBox L1 Zero-JIT Love2D 12 iOS ARM64 Runner (dlopen'd on demand)

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "machbox_l1_runner.h"

extern "C" {
int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
#ifndef CS_OPS_STATUS
#define CS_OPS_STATUS 0
#endif
#ifndef CS_DEBUGGED
#define CS_DEBUGGED 0x10000000
#endif

#include <lua.h>
#include <lualib.h>
#include <lauxlib.h>
#include <luajit.h>
}

#define SDL_MAIN_HANDLED
#include <SDL3/SDL.h>
#include <SDL3/SDL_main.h>

#include "common/version.h"
#include "common/runtime.h"
#include "common/Module.h"
#include "common/Variant.h"
#include "modules/love/love.h"

#include <string>
#include <vector>

static int mc_love_is_cs_debugged(void) {
    uint32_t flags = 0;
    if (csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) == 0) {
        return (flags & CS_DEBUGGED) ? 1 : 0;
    }
    return 0;
}

static int mc_love_preload(lua_State *L, lua_CFunction f, const char *name) {
    lua_getglobal(L, "package");
    lua_getfield(L, -1, "preload");
    lua_pushcfunction(L, f);
    lua_setfield(L, -2, name);
    lua_pop(L, 2);
    return 0;
}

static void *mc_love_resolve_lua_sym(const char *name) {
    if (!name) return NULL;
    if (strcmp(name, "lua_createtable") == 0) return (void *)&lua_createtable;
    if (strcmp(name, "lua_pushcclosure") == 0) return (void *)&lua_pushcclosure;
    if (strcmp(name, "lua_pushboolean") == 0) return (void *)&lua_pushboolean;
    if (strcmp(name, "lua_pushinteger") == 0) return (void *)&lua_pushinteger;
    if (strcmp(name, "lua_pushnumber") == 0) return (void *)&lua_pushnumber;
    if (strcmp(name, "lua_pushstring") == 0) return (void *)&lua_pushstring;
    if (strcmp(name, "lua_pushlstring") == 0) return (void *)&lua_pushlstring;
    if (strcmp(name, "lua_pushnil") == 0) return (void *)&lua_pushnil;
    if (strcmp(name, "lua_setfield") == 0) return (void *)&lua_setfield;
    if (strcmp(name, "lua_tolstring") == 0) return (void *)&lua_tolstring;
    if (strcmp(name, "lua_toboolean") == 0) return (void *)&lua_toboolean;
    if (strcmp(name, "lua_tointeger") == 0) return (void *)&lua_tointeger;
    if (strcmp(name, "lua_tonumber") == 0) return (void *)&lua_tonumber;
    if (strcmp(name, "lua_gettop") == 0) return (void *)&lua_gettop;
    return NULL;
}

static void mc_love_register_steam_shim(lua_State *L) {
    NSMutableArray<NSString *> *cands = [NSMutableArray array];
    Dl_info info;
    if (dladdr((const void *)&machbox_love_runner_launch, &info) && info.dli_fname) {
        NSString *selfDir = [@(info.dli_fname) stringByDeletingLastPathComponent];
        [cands addObject:[selfDir stringByAppendingPathComponent:@"libMachBoxSteamShim.dylib"]];
        [cands addObject:[[selfDir stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"SteamShim/libMachBoxSteamShim.dylib"]];
    }
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (docs.length) {
        [cands addObject:[docs stringByAppendingPathComponent:@"Runners/SteamShim/libMachBoxSteamShim.dylib"]];
    }
    NSString *fw = NSBundle.mainBundle.privateFrameworksPath;
    if (fw.length) {
        [cands addObject:[fw stringByAppendingPathComponent:@"libMachBoxSteamShim.dylib"]];
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *path in cands) {
        if (![fm fileExistsAtPath:path]) continue;
        void *h = dlopen(path.UTF8String, RTLD_NOW | RTLD_LOCAL);
        if (!h) {
            fprintf(stderr, "[MachBoxLoveRunner] warning dlopen(%s): %s\n", path.UTF8String, dlerror() ?: "unknown");
            continue;
        }
        typedef void (*fn_set_resolver)(void *(*)(const char *));
        fn_set_resolver setRes = (fn_set_resolver)dlsym(h, "machbox_steam_shim_set_lua_resolver");
        if (setRes) {
            setRes(&mc_love_resolve_lua_sym);
        }
        lua_CFunction openFn = (lua_CFunction)dlsym(h, "luaopen_luasteam");
        if (openFn) {
            mc_love_preload(L, openFn, "luasteam");
            fprintf(stderr, "[MachBoxLoveRunner] preloaded package.preload['luasteam'] from %s\n", path.UTF8String);
            fflush(stderr);
            return;
        }
    }
}

static void mc_love_ensure_dir(const std::string &path) {
    if (path.empty()) return;
    [[NSFileManager defaultManager] createDirectoryAtPath:@(path.c_str())
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
}

static void mc_love_link_identity_to_save_dir(const std::string &saveDir, const std::string &identity) {
    if (saveDir.empty() || identity.empty()) return;
    mc_love_ensure_dir(saveDir);
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *appSupport = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSMutableArray<NSString *> *roots = [NSMutableArray array];
    if (appSupport.length) [roots addObject:[appSupport stringByAppendingPathComponent:@"LOVE"]];
    if (docs.length) [roots addObject:[docs stringByAppendingPathComponent:@"LOVE"]];
    NSString *dst = @(saveDir.c_str());
    for (NSString *r in roots) {
        [fm createDirectoryAtPath:r withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *linkPath = [r stringByAppendingPathComponent:@(identity.c_str())];
        NSDictionary *attrs = [fm attributesOfItemAtPath:linkPath error:nil];
        if (attrs) {
            if ([attrs[NSFileType] isEqualToString:NSFileTypeSymbolicLink]) {
                NSString *cur = [fm destinationOfSymbolicLinkAtPath:linkPath error:nil];
                if ([cur isEqualToString:dst]) continue;
            }
            [fm removeItemAtPath:linkPath error:nil];
        }
        NSError *err = nil;
        if (![fm createSymbolicLinkAtPath:linkPath withDestinationPath:dst error:&err]) {
            fprintf(stderr, "[MachBoxLoveRunner] symlink %s -> %s failed: %s\n",
                    linkPath.UTF8String, dst.UTF8String, err.localizedDescription.UTF8String ?: "unknown");
        }
    }
}

static std::string mc_love_identity_from_payload(const std::string &payload) {
    NSString *base = [[@(payload.c_str()) lastPathComponent] stringByDeletingPathExtension];
    if (!base.length) return "machbox_love_game";
    NSMutableString *clean = [NSMutableString string];
    for (NSUInteger i = 0; i < base.length; i++) {
        unichar c = [base characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-') {
            [clean appendFormat:@"%C", c];
        } else {
            [clean appendString:@"_"];
        }
    }
    return clean.length ? std::string(clean.UTF8String) : std::string("machbox_love_game");
}

static int mc_love_lua_symlink_save(lua_State *L) {
    const char *ident = luaL_optstring(L, 1, "");
    const char *saveDir = getenv("MACHBOX_SAVE_DIR");
    if (ident && ident[0] && saveDir && saveDir[0]) {
        mc_love_link_identity_to_save_dir(saveDir, ident);
    }
    return 0;
}

static __weak UIWindow *g_mc_love_host_window = nil;

static void mc_love_query_uikit_safe_insets(UIEdgeInsets *outInsets, CGSize *outBounds) {
    __block UIEdgeInsets best = UIEdgeInsetsZero;
    __block CGSize bounds = CGSizeZero;

    auto mergeWindow = ^(UIWindow *w) {
        if (!w) return;
        UIEdgeInsets wi = UIEdgeInsetsZero;
        UIEdgeInsets vi = UIEdgeInsetsZero;
        if (@available(iOS 11.0, *)) {
            wi = w.safeAreaInsets;
            if (w.rootViewController && w.rootViewController.view) {
                vi = w.rootViewController.view.safeAreaInsets;
            }
        }
        best.top = fmax(best.top, fmax(wi.top, vi.top));
        best.left = fmax(best.left, fmax(wi.left, vi.left));
        best.bottom = fmax(best.bottom, fmax(wi.bottom, vi.bottom));
        best.right = fmax(best.right, fmax(wi.right, vi.right));
        if (w.bounds.size.width > bounds.width) bounds.width = w.bounds.size.width;
        if (w.bounds.size.height > bounds.height) bounds.height = w.bounds.size.height;
    };

    if (@available(iOS 13.0, *)) {
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
            if (![sc isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *ws = (UIWindowScene *)sc;
            if (ws.activationState == UISceneActivationStateBackground) continue;
            for (UIWindow *w in ws.windows) {
                if (!w.hidden || w.isKeyWindow) {
                    mergeWindow(w);
                }
            }
        }
    }
    UIWindow *hw = g_mc_love_host_window;
    if (hw) {
        mergeWindow(hw);
    }
    if (bounds.width <= 0.0 || bounds.height <= 0.0) {
        CGRect sb = UIScreen.mainScreen.bounds;
        bounds = sb.size;
    }
    if (outInsets) *outInsets = best;
    if (outBounds) *outBounds = bounds;
}

static void mc_love_export_safe_area_env(void) {
    UIEdgeInsets insets = UIEdgeInsetsZero;
    CGSize bounds = CGSizeZero;
    mc_love_query_uikit_safe_insets(&insets, &bounds);
    char buf[128];
    snprintf(buf, sizeof(buf), "%.2f,%.2f,%.2f,%.2f", insets.top, insets.left, insets.bottom, insets.right);
    setenv("MACHBOX_SAFE_AREA_INSETS", buf, 1);
    snprintf(buf, sizeof(buf), "%.2f", insets.top);
    setenv("MACHBOX_SAFE_AREA_TOP", buf, 1);
    snprintf(buf, sizeof(buf), "%.2f", insets.left);
    setenv("MACHBOX_SAFE_AREA_LEFT", buf, 1);
    snprintf(buf, sizeof(buf), "%.2f", insets.bottom);
    setenv("MACHBOX_SAFE_AREA_BOTTOM", buf, 1);
    snprintf(buf, sizeof(buf), "%.2f", insets.right);
    setenv("MACHBOX_SAFE_AREA_RIGHT", buf, 1);
    fprintf(stderr, "[MachBoxLoveRunner] exported safeAreaInsets=(top=%.1f left=%.1f bottom=%.1f right=%.1f) bounds=(%.0fx%.0f)\n",
            insets.top, insets.left, insets.bottom, insets.right, bounds.width, bounds.height);
    fflush(stderr);
}

static int mc_love_lua_uikit_safe_area(lua_State *L) {
    double winW = luaL_optnumber(L, 1, 0.0);
    double winH = luaL_optnumber(L, 2, 0.0);
    UIEdgeInsets insets = UIEdgeInsetsZero;
    CGSize bounds = CGSizeZero;
    mc_love_query_uikit_safe_insets(&insets, &bounds);

    double scaleX = (bounds.width > 0.0 && winW > 0.0) ? (winW / bounds.width) : 1.0;
    double scaleY = (bounds.height > 0.0 && winH > 0.0) ? (winH / bounds.height) : 1.0;
    double left = insets.left * scaleX;
    double right = insets.right * scaleX;
    double top = insets.top * scaleY;
    double bottom = insets.bottom * scaleY;

    double sx = left;
    double sy = top;
    double sw = (winW > 0.0 ? winW : bounds.width) - left - right;
    double sh = (winH > 0.0 ? winH : bounds.height) - top - bottom;
    if (sw < 0.0) sw = 0.0;
    if (sh < 0.0) sh = 0.0;

    lua_pushnumber(L, sx);
    lua_pushnumber(L, sy);
    lua_pushnumber(L, sw);
    lua_pushnumber(L, sh);
    lua_pushnumber(L, insets.top);
    lua_pushnumber(L, insets.left);
    lua_pushnumber(L, insets.bottom);
    lua_pushnumber(L, insets.right);
    return 8;
}

static int mc_love_lua_log(lua_State *L) {
    const char *msg = luaL_optstring(L, 1, "");
    fprintf(stderr, "%s\n", msg);
    fflush(stderr);
    return 0;
}

static bool g_mc_love_running = false;

static void mc_love_restore_host_window(void) {
    UIWindow *hw = g_mc_love_host_window;
    if (hw) {
        hw.hidden = NO;
        if (hw.rootViewController && hw.rootViewController.view) {
            hw.rootViewController.view.hidden = NO;
        }
        [hw makeKeyAndVisible];
    }
}

static void mc_love_finish_session(lua_State *L) {
    /* Retain Font (owns FT_Library), Audio (owns OpenAL Pool/context), and
     * Filesystem across lua_close(L) so Window -> Graphics -> defaultFont ->
     * HarfbuzzShaper/FT_Done_Face and any live audio Sources ALWAYS finalize
     * before FT_Done_FreeType / Pool deletion. */
    love::Module *keepFont = love::Module::getInstance<love::Module>(love::Module::M_FONT);
    love::Module *keepAudio = love::Module::getInstance<love::Module>(love::Module::M_AUDIO);
    love::Module *keepFs = love::Module::getInstance<love::Module>(love::Module::M_FILESYSTEM);
    if (keepFont) keepFont->retain();
    if (keepAudio) keepAudio->retain();
    if (keepFs) keepFs->retain();

    if (L) {
        const char *shutdownLua =
            "if love then\n"
            "  if love.audio and love.audio.stop then pcall(love.audio.stop) end\n"
            "  if love.event and love.event._setDefaultModalDrawCallback then\n"
            "    pcall(love.event._setDefaultModalDrawCallback, nil)\n"
            "  end\n"
            "  if love.graphics then\n"
            "    if love.graphics.flushBatch then pcall(love.graphics.flushBatch) end\n"
            "    if love.graphics.setCanvas then pcall(love.graphics.setCanvas) end\n"
            "  end\n"
            "  if love.window and love.window.close then pcall(love.window.close) end\n"
            "  if love.event and love.event.clear then pcall(love.event.clear) end\n"
            "end\n"
            "if debug and debug.getregistry then\n"
            "  local reg = debug.getregistry()\n"
            "  local objs = reg and reg._loveobjects\n"
            "  if type(objs) == 'table' then\n"
            "    local srcs = {}\n"
            "    for _, obj in pairs(objs) do\n"
            "      if obj and obj.typeOf then\n"
            "        local ok, isSrc = pcall(obj.typeOf, obj, 'Source')\n"
            "        if ok and isSrc and obj.release then srcs[#srcs + 1] = obj end\n"
            "      end\n"
            "    end\n"
            "    for i = 1, #srcs do pcall(srcs[i].release, srcs[i]) end\n"
            "  end\n"
            "end\n"
            "collectgarbage('collect')\n"
            "collectgarbage('collect')\n";
        if (luaL_dostring(L, shutdownLua) != 0) {
            fprintf(stderr, "[MachBoxLoveRunner] warning shutdownLua: %s\n",
                    lua_tostring(L, -1) ?: "(none)");
            lua_pop(L, 1);
        }
        SDL_PumpEvents();
        lua_close(L);
    }
    /* Release dependent owners last: every FT_Done_Face and OpenAL Source is now gone. */
    if (keepFont) keepFont->release();
    if (keepAudio) keepAudio->release();
    if (keepFs) keepFs->release();
    mc_love_restore_host_window();
    g_mc_love_running = false;
    [[NSNotificationCenter defaultCenter] postNotificationName:@"MCL1RunnerDidFinishNotification" object:nil];
}

static void mc_love_run_session(const std::string &payloadPath,
                                const std::string &gameDir,
                                const std::string &saveDir,
                                const std::string &appId,
                                uint32_t targetFps,
                                bool forceZeroJit) {
    const int csDbg = mc_love_is_cs_debugged();
    fprintf(stderr, "[MachBoxLoveRunner] CS_DEBUGGED=%d jit_enabled=0 love=%s (%s) payload=%s save_dir=%s target_fps=%u force_zero_jit=%d\n",
            csDbg, love_version(), love_codename(), payloadPath.c_str(), saveDir.c_str(),
            targetFps, forceZeroJit ? 1 : 0);
    fflush(stderr);

    if (!saveDir.empty()) {
        setenv("MACHBOX_SAVE_DIR", saveDir.c_str(), 1);
        mc_love_link_identity_to_save_dir(saveDir, mc_love_identity_from_payload(payloadPath));
    }
    if (!appId.empty()) {
        setenv("MACHBOX_STEAM_APP_ID", appId.c_str(), 1);
    }
    if (!gameDir.empty()) {
        setenv("MACHBOX_GAME_DIR", gameDir.c_str(), 1);
    }
    if (targetFps > 0) {
        char fpsBuf[16];
        snprintf(fpsBuf, sizeof(fpsBuf), "%u", targetFps);
        setenv("MACHBOX_TARGET_FPS", fpsBuf, 1);
    }

    SDL_SetHint(SDL_HINT_IOS_HIDE_HOME_INDICATOR, "1");
    SDL_SetHint("SDL_ORIENTATIONS", "LandscapeLeft LandscapeRight");
    SDL_SetMainReady();
    mc_love_export_safe_area_env();

    lua_State *L = luaL_newstate();
    if (!L) {
        fprintf(stderr, "[MachBoxLoveRunner] ERROR: luaL_newstate() returned NULL\n");
        fflush(stderr);
        mc_love_finish_session(NULL);
        return;
    }
    luaL_openlibs(L);
    /* Belt-and-suspenders: force LuaJIT pure-interpreter mode (zero MAP_JIT / W^X). */
    luaJIT_setmode(L, 0, LUAJIT_MODE_ENGINE | LUAJIT_MODE_OFF);
    luaJIT_setmode(L, 0, LUAJIT_MODE_ENGINE | LUAJIT_MODE_FLUSH);

    mc_love_preload(L, luaopen_love_jitsetup, "love.jitsetup");
    lua_getglobal(L, "require");
    lua_pushstring(L, "love.jitsetup");
    if (lua_pcall(L, 1, 0, 0) != 0) {
        fprintf(stderr, "[MachBoxLoveRunner] warning love.jitsetup: %s\n", lua_tostring(L, -1));
        lua_pop(L, 1);
    }

    mc_love_preload(L, luaopen_love, "love");
    mc_love_register_steam_shim(L);

    /* Build standard argv table matching love.cpp so boot.lua mounts the payload in fused mode. */
    std::string argv0 = "machbox-love";
    {
        lua_newtable(L);
        lua_pushstring(L, argv0.c_str());
        lua_rawseti(L, -2, -2);
        lua_pushstring(L, "embedded boot.lua");
        lua_rawseti(L, -2, -1);
        lua_pushstring(L, payloadPath.c_str());
        lua_rawseti(L, -2, 1);
        lua_pushstring(L, "--fused");
        lua_rawseti(L, -2, 2);
        lua_setglobal(L, "arg");
    }

    lua_getglobal(L, "require");
    lua_pushstring(L, "love");
    if (lua_pcall(L, 1, 1, 0) != 0) {
        fprintf(stderr, "[MachBoxLoveRunner] ERROR require love: %s\n", lua_tostring(L, -1));
        fflush(stderr);
        mc_love_finish_session(L);
        return;
    }

    lua_pushboolean(L, 1);
    lua_setfield(L, -2, "_exe");
    love::Variant emptyRestart;
    love::luax_pushvariant(L, emptyRestart);
    lua_setfield(L, -2, "restart");

    /* Hook love.filesystem.setIdentity so ANY unmodified game's save identity symlinks to cfg->save_dir. */
    lua_pushcfunction(L, mc_love_lua_symlink_save);
    lua_setglobal(L, "__machbox_link_save");
    lua_pushcfunction(L, mc_love_lua_uikit_safe_area);
    lua_setglobal(L, "__machbox_uikit_safe_area");
    lua_pushcfunction(L, mc_love_lua_log);
    lua_setglobal(L, "__machbox_log");
    lua_pop(L, 1);

    const char *patchLua =
        "local function installFsHook(fs)\n"
        "  if not fs or fs.__mb_save_hooked or not fs.setIdentity then return end\n"
        "  fs.__mb_save_hooked = true\n"
        "  local orig = fs.setIdentity\n"
        "  fs.setIdentity = function(id, append)\n"
        "    if type(id) == 'string' and #id > 0 then pcall(__machbox_link_save, id) end\n"
        "    return orig(id, append)\n"
        "  end\n"
        "end\n"
        "local safeLogged = false\n"
        "local function installSafeAreaHook(win)\n"
        "  if not win or win.__mb_safe_hooked or not win.getSafeArea then return end\n"
        "  win.__mb_safe_hooked = true\n"
        "  local orig = win.getSafeArea\n"
        "  win.getSafeArea = function()\n"
        "    local sx, sy, sw, sh = orig()\n"
        "    local dw, dh = 0, 0\n"
        "    if win.getMode then\n"
        "      local mw, mh = win.getMode()\n"
        "      dw, dh = mw or 0, mh or 0\n"
        "    end\n"
        "    if (dw <= 0 or dh <= 0) and love and love.graphics and love.graphics.getDimensions then\n"
        "      dw, dh = love.graphics.getDimensions()\n"
        "    end\n"
        "    local ux, uy, uw, uh, it, il, ib, ir = __machbox_uikit_safe_area(dw, dh)\n"
        "    local x1 = math.max(sx or 0, ux or 0)\n"
        "    local y1 = math.max(sy or 0, uy or 0)\n"
        "    local rx2 = (sx or 0) + (sw or dw)\n"
        "    local ux2 = (ux or 0) + (uw or dw)\n"
        "    local ry2 = (sy or 0) + (sh or dh)\n"
        "    local uy2 = (uy or 0) + (uh or dh)\n"
        "    local x2 = math.min(rx2, ux2)\n"
        "    local y2 = math.min(ry2, uy2)\n"
        "    local ew = math.max(0, math.floor(x2 - x1 + 0.5))\n"
        "    local eh = math.max(0, math.floor(y2 - y1 + 0.5))\n"
        "    local ex = math.floor(x1 + 0.5)\n"
        "    local ey = math.floor(y1 + 0.5)\n"
        "    if not safeLogged then\n"
        "      safeLogged = true\n"
        "      pcall(__machbox_log, string.format(\n"
        "        '[MachBoxLoveRunner] safeArea calibrated: sdl=(%d,%d,%d,%d) uikit=(%d,%d,%d,%d) insets=(t=%.1f,l=%.1f,b=%.1f,r=%.1f) effective=(%d,%d,%d,%d)',\n"
        "        math.floor(sx or 0), math.floor(sy or 0), math.floor(sw or 0), math.floor(sh or 0),\n"
        "        math.floor(ux or 0), math.floor(uy or 0), math.floor(uw or 0), math.floor(uh or 0),\n"
        "        it or 0, il or 0, ib or 0, ir or 0, ex, ey, ew, eh))\n"
        "    end\n"
        "    return ex, ey, ew, eh\n"
        "  end\n"
        "end\n"
        "local okFs, fs = pcall(require, 'love.filesystem')\n"
        "if okFs then installFsHook(fs) end\n"
        "local okWin, win = pcall(require, 'love.window')\n"
        "if okWin then installSafeAreaHook(win) end\n"
        "local origRequire = require\n"
        "require = function(modname, ...)\n"
        "  local res = origRequire(modname, ...)\n"
        "  if modname == 'love.window' then\n"
        "    installSafeAreaHook(res)\n"
        "  elseif modname == 'love.filesystem' then\n"
        "    installFsHook(res)\n"
        "  end\n"
        "  return res\n"
        "end\n"
        "if jit and jit.off then jit.off() end\n";
    if (luaL_dostring(L, patchLua) != 0) {
        fprintf(stderr, "[MachBoxLoveRunner] warning save hook: %s\n", lua_tostring(L, -1));
        lua_pop(L, 1);
    }

    lua_getglobal(L, "require");
    lua_pushstring(L, "love.boot");
    if (lua_pcall(L, 1, 1, 0) != 0) {
        fprintf(stderr, "[MachBoxLoveRunner] ERROR require love.boot: %s\n", lua_tostring(L, -1));
        fflush(stderr);
        mc_love_finish_session(L);
        return;
    }

    fprintf(stderr, "[MachBoxLoveRunner] entering love.boot coroutine loop (pure interpreter)\n");
    fflush(stderr);

    /* Run love.boot on the newly created coroutine (keeping it anchored on L's stack)
     * so L stays clean for deterministic shutdown and we never pass a negative lua_pop. */
    lua_State *bootCo = lua_newthread(L);
    lua_pushvalue(L, -2);
    lua_xmove(L, bootCo, 1);
    int nres = 0;
    int status = LUA_OK;
    while ((status = love::luax_resume(bootCo, 0, &nres)) == LUA_YIELD) {
        lua_settop(bootCo, 0);
    }
    if (status != LUA_OK) {
        fprintf(stderr, "[MachBoxLoveRunner] Lua runtime exited with status=%d err=%s\n",
                status, lua_tostring(bootCo, -1) ?: "(none)");
    } else {
        fprintf(stderr, "[MachBoxLoveRunner] Lua runtime exited cleanly\n");
    }
    fflush(stderr);
    lua_settop(bootCo, 0);
    lua_pop(L, 2); /* pop bootCo and boot_fn */
    mc_love_finish_session(L);
}

extern "C" __attribute__((visibility("default")))
int32_t machbox_love_runner_launch(const MachBoxL1RunnerConfig *cfg) {
    if (!cfg || cfg->struct_size < sizeof(uint32_t) * 2 || cfg->abi_version != MACHBOX_L1_RUNNER_ABI_VERSION) {
        fprintf(stderr, "[MachBoxLoveRunner] ERROR: invalid MachBoxL1RunnerConfig\n");
        fflush(stderr);
        return -1;
    }
    if (!cfg->payload_path || !cfg->payload_path[0]) {
        fprintf(stderr, "[MachBoxLoveRunner] ERROR: empty payload_path\n");
        fflush(stderr);
        return -2;
    }
    if (g_mc_love_running) {
        fprintf(stderr, "[MachBoxLoveRunner] ERROR: Love runner already active in this process\n");
        fflush(stderr);
        return -3;
    }
    g_mc_love_running = true;

    std::string payload(cfg->payload_path);
    std::string gameDir(cfg->game_dir ? cfg->game_dir : "");
    std::string saveDir(cfg->save_dir ? cfg->save_dir : "");
    std::string appId(cfg->steam_app_id ? cfg->steam_app_id : "");
    uint32_t targetFps = cfg->target_fps ? cfg->target_fps : 60u;
    bool forceZeroJit = (cfg->flags & MACHBOX_L1_FLAG_FORCE_ZERO_JIT) != 0;
    g_mc_love_host_window = (__bridge UIWindow *)cfg->host_ui_window;

    fprintf(stderr, "[MachBoxLoveRunner] scheduled async launch CS_DEBUGGED=%d jit_enabled=0 payload=%s\n",
            mc_love_is_cs_debugged(), payload.c_str());
    fflush(stderr);

    dispatch_async(dispatch_get_main_queue(), ^{
        mc_love_run_session(payload, gameDir, saveDir, appId, targetFps, forceZeroJit);
    });
    return 0;
}
