// SPDX-License-Identifier: MIT
// MachBox L2 Zero-JIT FNA / MonoGame / .NET CIL iOS ARM64 Runner (dlopen'd on demand)
// Embeds Microsoft MonoVM (libmonosgen-2.0.dylib) strictly in MONO_AOT_MODE_INTERP_ONLY (8)
// with P/Invoke DllMap redirects to @loader_path/{libSDL3,libFNA3D,libFAudio}.dylib.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#include <dlfcn.h>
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
    MC_MONO_AOT_MODE_INTERP_ONLY = 8,
};

typedef void (*fn_mono_jit_set_aot_mode)(int mode);
typedef void (*fn_mono_dllmap_insert)(void *assembly, const char *dll, const char *func, const char *tdll, const char *tfunc);
typedef int (*fn_monovm_initialize)(int propertyCount, const char **propertyKeys, const char **propertyValues);
typedef int (*fn_monovm_execute_assembly)(int argc, const char **argv, const char *managedAssemblyPath, unsigned int *exitCode);
typedef int (*fn_monovm_shutdown)(int *latchedExitCode);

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

static void mc_fna_register_dllmap(fn_mono_dllmap_insert ins, NSString *runnerDir) {
    if (!ins) return;
    NSString *sdl3 = [runnerDir stringByAppendingPathComponent:@"libSDL3.dylib"];
    NSString *fna3d = [runnerDir stringByAppendingPathComponent:@"libFNA3D.dylib"];
    NSString *faudio = [runnerDir stringByAppendingPathComponent:@"libFAudio.dylib"];
    const char *sdlNames[] = {"SDL2", "SDL2.dll", "libSDL2-2.0.so.0", "SDL3", "SDL3.dll", "libSDL3.so.0"};
    for (size_t i = 0; i < sizeof(sdlNames) / sizeof(sdlNames[0]); i++) {
        ins(NULL, sdlNames[i], NULL, sdl3.UTF8String, NULL);
    }
    const char *fnaNames[] = {"FNA3D", "FNA3D.dll", "libFNA3D.so.0"};
    for (size_t i = 0; i < sizeof(fnaNames) / sizeof(fnaNames[0]); i++) {
        ins(NULL, fnaNames[i], NULL, fna3d.UTF8String, NULL);
    }
    const char *faudioNames[] = {"FAudio", "FAudio.dll", "libFAudio.so.0"};
    for (size_t i = 0; i < sizeof(faudioNames) / sizeof(faudioNames[0]); i++) {
        ins(NULL, faudioNames[i], NULL, faudio.UTF8String, NULL);
    }
}

static NSString *mc_fna_collect_tpa(NSString *bclDir, NSString *gameDir, NSString *entryPath) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *items = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *dir in @[entryPath.stringByDeletingLastPathComponent ?: @"", gameDir ?: @"", bclDir ?: @""]) {
        if (!dir.length || ![fm fileExistsAtPath:dir]) continue;
        NSArray<NSString *> *list = [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[];
        for (NSString *fn in list) {
            NSString *low = fn.lowercaseString;
            if (![low hasSuffix:@".dll"] && ![low hasSuffix:@".exe"]) continue;
            if ([seen containsObject:low]) continue;
            [seen addObject:low];
            [items addObject:[dir stringByAppendingPathComponent:fn]];
        }
    }
    return [items componentsJoinedByString:@":"];
}

static bool g_mc_fna_running = false;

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
    NSString *runnerDir = mc_fna_runner_dir();
    const int csDbg = mc_fna_is_cs_debugged();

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

        /* Preload native SDL3/FNA3D/FAudio dependencies beside this runner. */
        for (NSString *lib in @[@"libSDL3.dylib", @"libFAudio.dylib", @"libFNA3D.dylib"]) {
            NSString *lp = [runnerDir stringByAppendingPathComponent:lib];
            if ([fm fileExistsAtPath:lp]) {
                void *lh = dlopen(lp.UTF8String, RTLD_NOW | RTLD_GLOBAL);
                if (!lh) {
                    fprintf(stderr, "[MachBoxFnaRunner] warning dlopen(%s): %s\n", lp.UTF8String, dlerror() ?: "unknown");
                }
            }
        }

        void *mono = dlopen(monoPath.UTF8String, RTLD_NOW | RTLD_GLOBAL);
        if (!mono) {
            fprintf(stderr, "[MachBoxFnaRunner] ERROR dlopen(%s): %s\n", monoPath.UTF8String, dlerror() ?: "unknown");
            fflush(stderr);
            g_mc_fna_running = false;
            return;
        }

        fn_mono_jit_set_aot_mode setAot = (fn_mono_jit_set_aot_mode)dlsym(mono, "mono_jit_set_aot_mode");
        fn_mono_dllmap_insert dllIns = (fn_mono_dllmap_insert)dlsym(mono, "mono_dllmap_insert");
        fn_monovm_initialize initFn = (fn_monovm_initialize)dlsym(mono, "monovm_initialize");
        fn_monovm_execute_assembly execFn = (fn_monovm_execute_assembly)dlsym(mono, "monovm_execute_assembly");
        fn_monovm_shutdown shutFn = (fn_monovm_shutdown)dlsym(mono, "monovm_shutdown");

        if (setAot) setAot(MC_MONO_AOT_MODE_INTERP_ONLY);
        mc_fna_register_dllmap(dllIns, runnerDir);

        if (!initFn || !execFn) {
            fprintf(stderr, "[MachBoxFnaRunner] ERROR missing monovm_initialize / monovm_execute_assembly\n");
            fflush(stderr);
            g_mc_fna_running = false;
            return;
        }

        NSString *tpa = mc_fna_collect_tpa(bclDir, nsGameDir, nsPayload);
        NSString *appPaths = [NSString stringWithFormat:@"%@:%@", nsGameDir, bclDir];
        NSString *nativeDirs = [NSString stringWithFormat:@"%@:%@", runnerDir, nsGameDir];
        const char *keys[] = {
            "TRUSTED_PLATFORM_ASSEMBLIES",
            "APP_PATHS",
            "NATIVE_DLL_SEARCH_DIRECTORIES",
            "APP_CONTEXT_BASE_DIRECTORY",
        };
        const char *vals[] = {
            tpa.UTF8String,
            appPaths.UTF8String,
            nativeDirs.UTF8String,
            nsGameDir.UTF8String,
        };
        int irc = initFn(4, keys, vals);
        fprintf(stderr, "[MachBoxFnaRunner] monovm_initialize rc=%d (INTERP_ONLY=8)\n", irc);
        fflush(stderr);
        if (irc != 0) {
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
        g_mc_fna_running = false;
    });
    return 0;
}
