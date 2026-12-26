// SPDX-License-Identifier: MIT
// MachBox L1 Zero-JIT Love2D 12 iOS ARM64 Runner (dlopen'd on demand)

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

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

static bool g_mc_love_running = false;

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

    lua_State *L = luaL_newstate();
    if (!L) {
        fprintf(stderr, "[MachBoxLoveRunner] ERROR: luaL_newstate() returned NULL\n");
        fflush(stderr);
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
        lua_close(L);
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
    lua_pop(L, 1);

    const char *patchLua =
        "local ok, fs = pcall(require, 'love.filesystem')\n"
        "if ok and fs and fs.setIdentity then\n"
        "  local orig = fs.setIdentity\n"
        "  fs.setIdentity = function(id, append)\n"
        "    if type(id) == 'string' and #id > 0 then pcall(__machbox_link_save, id) end\n"
        "    return orig(id, append)\n"
        "  end\n"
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
        lua_close(L);
        return;
    }

    fprintf(stderr, "[MachBoxLoveRunner] entering love.boot coroutine loop (pure interpreter)\n");
    fflush(stderr);

    lua_newthread(L);
    lua_pushvalue(L, -2);
    int stackpos = lua_gettop(L);
    int nres = 0;
    int status = LUA_OK;
    while ((status = love::luax_resume(L, 0, &nres)) == LUA_YIELD) {
        lua_pop(L, lua_gettop(L) - stackpos);
    }
    if (status != LUA_OK) {
        fprintf(stderr, "[MachBoxLoveRunner] Lua runtime exited with status=%d err=%s\n",
                status, lua_tostring(L, -1) ?: "(none)");
    } else {
        fprintf(stderr, "[MachBoxLoveRunner] Lua runtime exited cleanly\n");
    }
    fflush(stderr);
    lua_close(L);
    g_mc_love_running = false;
    [[NSNotificationCenter defaultCenter] postNotificationName:@"MCL1RunnerDidFinishNotification" object:nil];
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

    fprintf(stderr, "[MachBoxLoveRunner] scheduled async launch CS_DEBUGGED=%d jit_enabled=0 payload=%s\n",
            mc_love_is_cs_debugged(), payload.c_str());
    fflush(stderr);

    dispatch_async(dispatch_get_main_queue(), ^{
        mc_love_run_session(payload, gameDir, saveDir, appId, targetFps, forceZeroJit);
    });
    return 0;
}
