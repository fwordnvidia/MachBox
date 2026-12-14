// Native ARM64 macOS host for FNA / MonoGame / Pure .NET IL games.
// Embeds Microsoft MonoVM (libcoreclr.dylib / libmonosgen-2.0.dylib) in strict
// zero-JIT interpreter-only mode (MONO_AOT_MODE_INTERP_ONLY = 8) so managed games
// run cleanly both natively on macOS arm64 and inside MachBox iOS without JIT.
#import <Foundation/Foundation.h>
#import <TargetConditionals.h>
#include <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, const char *argv[]);

enum {
    MC_MONO_AOT_MODE_INTERP = 5,
    MC_MONO_AOT_MODE_INTERP_ONLY = 8,
};

typedef int (*fn_coreclr_initialize)(
    const char *exePath,
    const char *appDomainFriendlyName,
    int propertyCount,
    const char **propertyKeys,
    const char **propertyValues,
    void **hostHandle,
    unsigned int *domainId
);

typedef int (*fn_coreclr_execute_assembly)(
    void *hostHandle,
    unsigned int domainId,
    int argc,
    const char **argv,
    const char *managedAssemblyPath,
    unsigned int *exitCode
);

typedef int (*fn_coreclr_shutdown_2)(
    void *hostHandle,
    unsigned int domainId,
    int *latchedExitCode
);

typedef void (*fn_mono_jit_set_aot_mode)(int mode);
typedef void (*fn_mono_aot_register_module)(void **aot_info);
typedef void (*fn_mono_config_parse)(const char *filename);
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
typedef void (*fn_coreclr_set_error_writer)(void (*error_writer)(const char *message));
typedef void *(*fn_pinvoke_override)(const char *libraryName, const char *entrypointName);

static void *mc_mono_dl_fallback_load(const char *name, int flags, char **err, void *user_data) {
    (void)flags;
    (void)err;
    const char *fwDirC = (const char *)user_data;
    if (!name || !fwDirC || !fwDirC[0]) return NULL;
    const char *slash = strrchr(name, '/');
    const char *base = slash ? (slash + 1) : name;
    if (!base[0] || strstr(base, ".dll")) return NULL;

    char cand[1024];
    snprintf(cand, sizeof(cand), "%s/%s", fwDirC, base);
    if (access(cand, R_OK) == 0) {
        return dlopen(cand, RTLD_NOW | RTLD_GLOBAL);
    }
    if (!strstr(base, ".dylib")) {
        snprintf(cand, sizeof(cand), "%s/%s.dylib", fwDirC, base);
        if (access(cand, R_OK) == 0) {
            return dlopen(cand, RTLD_NOW | RTLD_GLOBAL);
        }
        if (strncmp(base, "lib", 3) != 0) {
            snprintf(cand, sizeof(cand), "%s/lib%s.dylib", fwDirC, base);
            if (access(cand, R_OK) == 0) {
                return dlopen(cand, RTLD_NOW | RTLD_GLOBAL);
            }
        }
    }
    return NULL;
}

static void *mc_mono_dl_fallback_symbol(void *handle, const char *name, char **err, void *user_data) {
    (void)err;
    (void)user_data;
    return (handle && name) ? dlsym(handle, name) : NULL;
}

static void *mc_mono_dl_fallback_close(void *handle, void *user_data) {
    (void)handle;
    (void)user_data;
    return NULL;
}

typedef int (*fn_monovm_initialize)(int propertyCount, const char **propertyKeys, const char **propertyValues);
typedef int (*fn_monovm_execute_assembly)(int argc, const char **argv, const char *managedAssemblyPath, unsigned int *exitCode);
typedef int (*fn_monovm_shutdown)(int *latchedExitCode);

static void mc_coreclr_error_writer(const char *msg) {
    if (msg) fprintf(stderr, "[FNAHost coreclr] %s\n", msg);
}

typedef struct {
    const char *canonical_key;
    void *handle;
} McNativeLibSlot;

#define MC_MAX_PRELOADED 32
static McNativeLibSlot gPreloaded[MC_MAX_PRELOADED];
static int gPreloadedCount = 0;

static void mc_preload_dylib(const char *key, NSString *path) {
    if (!path.length || ![[NSFileManager defaultManager] fileExistsAtPath:path]) return;
    void *h = dlopen(path.UTF8String, RTLD_NOW | RTLD_GLOBAL);
    if (!h) {
        fprintf(stderr, "FNAHost: warning dlopen(%s): %s\n", path.UTF8String, dlerror() ?: "unknown");
        return;
    }
    if (gPreloadedCount < MC_MAX_PRELOADED) {
        gPreloaded[gPreloadedCount].canonical_key = key;
        gPreloaded[gPreloadedCount].handle = h;
        gPreloadedCount++;
    }
}

static void *mc_find_preloaded(const char *normKey) {
    for (int i = 0; i < gPreloadedCount; i++) {
        if (strcmp(gPreloaded[i].canonical_key, normKey) == 0) {
            return gPreloaded[i].handle;
        }
    }
    return NULL;
}

static int32_t mc_system_native_kill(int32_t pid, int32_t sig) {
    if (pid == (int32_t)getpid()) {
        _exit(0);
    }
    if (kill((pid_t)pid, (int)sig) == 0) {
        return 0;
    }
    return -1;
}

static int32_t mc_system_native_noop_zero(void) {
    return 0;
}

static void *mc_pinvoke_override(const char *libraryName, const char *entrypointName) {
    if (!libraryName || !entrypointName) return NULL;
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
    char stem[256];
    strncpy(stem, p, sizeof(stem) - 1);
    stem[sizeof(stem) - 1] = '\0';
    const char *exts[] = {".dll", ".dylib", ".so.0", ".so.1", ".so"};
    for (size_t e = 0; e < sizeof(exts) / sizeof(exts[0]); e++) {
        size_t slen = strlen(stem);
        size_t elen = strlen(exts[e]);
        if (slen > elen && strcmp(stem + slen - elen, exts[e]) == 0) {
            stem[slen - elen] = '\0';
            break;
        }
    }

    if (strcmp(stem, "system.native") == 0) {
        if (strcmp(entrypointName, "SystemNative_Kill") == 0) {
            return (void *)&mc_system_native_kill;
        }
        if (strcmp(entrypointName, "SystemNative_ConfigureTerminalForChildProcess") == 0) {
            return (void *)&mc_system_native_noop_zero;
        }
        return NULL;
    }

    const char *mappedKey = NULL;
    if (strncmp(stem, "sdl2", 4) == 0) mappedKey = "sdl2";
    else if (strncmp(stem, "fna3d", 5) == 0) mappedKey = "fna3d";
    else if (strncmp(stem, "faudio", 6) == 0) mappedKey = "faudio";
    else if (strncmp(stem, "fmodstudio", 10) == 0) mappedKey = "fmodstudio";
    else if (strncmp(stem, "fmod", 4) == 0) mappedKey = "fmod";
    else if (strcmp(stem, "steam_api") == 0 || strcmp(stem, "steam_api64") == 0 || strcmp(stem, "csteamworks") == 0) mappedKey = "steam_api";
    else if (strcmp(stem, "openal32") == 0 || strcmp(stem, "soft_oal") == 0 || strcmp(stem, "openal") == 0 || strcmp(stem, "openal.1") == 0) mappedKey = "openal";

    if (!mappedKey) return NULL;
    void *h = mc_find_preloaded(mappedKey);
    if (!h) return NULL;
    return dlsym(h, entrypointName);
}

static NSString *mc_resolve_contents_dir(void) {
    Dl_info dlInfo = {0};
    if (dladdr((const void *)&main, &dlInfo) && dlInfo.dli_fname) {
        NSString *binPath = [NSString stringWithUTF8String:dlInfo.dli_fname];
        NSString *contentsDir = [[binPath stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
        if ([[NSFileManager defaultManager] fileExistsAtPath:[contentsDir stringByAppendingPathComponent:@"Info.plist"]]) {
            return [contentsDir stringByStandardizingPath];
        }
    }
    return [[[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"Contents"] stringByStandardizingPath];
}

static NSString *mc_find_fallback_entry(NSString *gameDir) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *items = [[fm contentsOfDirectoryAtPath:gameDir error:nil]
                                  sortedArrayUsingSelector:@selector(compare:)];
    // 1. Check *.runtimeconfig.json -> matching .dll
    for (NSString *fn in items) {
        if ([fn.lowercaseString hasSuffix:@".runtimeconfig.json"]) {
            NSString *stem = [fn substringToIndex:fn.length - @".runtimeconfig.json".length];
            NSString *cand = [gameDir stringByAppendingPathComponent:[stem stringByAppendingString:@".dll"]];
            if ([fm fileExistsAtPath:cand]) return cand;
        }
    }
    // 2. Check primary .exe
    for (NSString *fn in items) {
        if ([fn.lowercaseString hasSuffix:@".exe"]) {
            return [gameDir stringByAppendingPathComponent:fn];
        }
    }
    return nil;
}

static NSArray<NSString *> *mc_collect_tpa_array(NSString *bclDir, NSString *gameDir, NSString *entryPath) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSMutableSet<NSString *> *seenNames = [NSMutableSet set];

    // 1. .NET 8 BCL assemblies FIRST so System.Private.CoreLib / mscorlib never collide with game copies
    if ([fm fileExistsAtPath:bclDir]) {
        NSArray<NSString *> *bclFiles = [[fm contentsOfDirectoryAtPath:bclDir error:nil]
                                         sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *fn in bclFiles) {
            if (![fn.lowercaseString hasSuffix:@".dll"]) continue;
            NSString *low = fn.lowercaseString;
            if (![seenNames containsObject:low]) {
                [seenNames addObject:low];
                [paths addObject:[bclDir stringByAppendingPathComponent:fn]];
            }
        }
    }

    // 2. Entry assembly explicitly next
    if (entryPath.length && [fm fileExistsAtPath:entryPath]) {
        NSString *entryLow = entryPath.lastPathComponent.lowercaseString;
        if (![seenNames containsObject:entryLow]) {
            [seenNames addObject:entryLow];
            [paths addObject:entryPath];
        }
    }

    // 3. Managed .dll / .exe inside gameDir (recursive top 4 levels, skipping colliding BCL names)
    NSDirectoryEnumerator<NSString *> *en = [fm enumeratorAtPath:gameDir];
    NSString *rel = nil;
    while ((rel = [en nextObject])) {
        if ([rel hasPrefix:@"."]) continue;
        NSArray<NSString *> *comps = [rel pathComponents];
        if (comps.count > 4) continue;
        NSString *lowName = rel.lastPathComponent.lowercaseString;
        if (![lowName hasSuffix:@".dll"] && ![lowName hasSuffix:@".exe"]) continue;
        if ([seenNames containsObject:lowName]) continue;
        NSString *full = [gameDir stringByAppendingPathComponent:rel];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:full isDirectory:&isDir] && !isDir) {
            [seenNames addObject:lowName];
            [paths addObject:full];
        }
    }

    return paths;
}

static NSString *mc_sha256_file_hex(NSString *path) {
    FILE *fp = fopen(path.UTF8String, "rb");
    if (!fp) return nil;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    uint8_t buf[65536];
    size_t n = 0;
    while ((n = fread(buf, 1, sizeof(buf), fp)) > 0) {
        CC_SHA256_Update(&ctx, buf, (CC_LONG)n);
    }
    fclose(fp);
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

static NSString *mc_find_first_existing(NSArray<NSString *> *candidates) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *p in candidates) {
        if (p.length && [fm fileExistsAtPath:p]) return p;
    }
    return nil;
}

static int mc_register_game_aot_cache(NSString *gameBundleRoot,
                                      fn_mono_aot_register_module regAot) {
    if (!regAot || !gameBundleRoot.length) return 0;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *manPath = [gameBundleRoot stringByAppendingPathComponent:@"AOTCache/aot_manifest.json"];
    NSData *data = [NSData dataWithContentsOfFile:manPath];
    if (!data.length) return 0;

    id rootObj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![rootObj isKindOfClass:[NSDictionary class]]) return 0;
    NSArray *entries = rootObj[@"entries"];
    if (![entries isKindOfClass:[NSArray class]]) return 0;

    int registered = 0;
    for (id item in entries) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *srcRel = [item[@"source_dll_rel"] description];
        NSString *expectedSha = [[item[@"source_sha256"] description] lowercaseString];
        NSString *aotRel = [item[@"aot_dylib_rel"] description];
        NSString *symName = [item[@"aot_symbol_name"] description];
        if (!srcRel.length || !expectedSha.length || !aotRel.length || !symName.length) continue;
        if ([srcRel containsString:@".."] || [aotRel containsString:@".."]) continue;

        NSString *srcPath = [gameBundleRoot stringByAppendingPathComponent:srcRel];
        NSString *aotPath = [gameBundleRoot stringByAppendingPathComponent:aotRel];
        if (![fm fileExistsAtPath:srcPath] || ![fm fileExistsAtPath:aotPath]) continue;

        NSString *actualSha = mc_sha256_file_hex(srcPath);
        if (!actualSha || ![actualSha isEqualToString:expectedSha]) {
            fprintf(stderr, "FNAHost: AOT stale for %s (hash changed), skipping to interp fallback\n",
                    srcRel.UTF8String);
            continue;
        }

        void *h = dlopen(aotPath.UTF8String, RTLD_NOW | RTLD_LOCAL);
        if (!h) {
            fprintf(stderr, "FNAHost: AOT dlopen(%s) failed: %s\n", aotPath.UTF8String, dlerror() ?: "unknown");
            continue;
        }
        void ***sym = (void ***)dlsym(h, symName.UTF8String);
        if (sym && *sym) {
            regAot(*sym);
            registered++;
            NSLog(@"FNAHost: registered AOT module %s (%s)", symName.UTF8String, aotPath.lastPathComponent.UTF8String);
        }
    }
    return registered;
}

__attribute__((visibility("default")))
int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *contentsDir = mc_resolve_contents_dir();
        NSString *fwDir = [contentsDir stringByAppendingPathComponent:@"Frameworks"];
        NSString *resDir = [contentsDir stringByAppendingPathComponent:@"Resources"];
        NSString *bclDir = [resDir stringByAppendingPathComponent:@"mono_bcl"];
        NSString *gameDir = [resDir stringByAppendingPathComponent:@"game"];
        NSString *manifestPath = [resDir stringByAppendingPathComponent:@"fna_manifest.json"];
#if TARGET_OS_IPHONE
        // Also support Documents/Runners/fna supplemental MonoVM/BCL pack when running on device.
        NSString *docsDir = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *sandboxFnaRunner = [docsDir stringByAppendingPathComponent:@"Runners/fna"];
        if (![fm fileExistsAtPath:[fwDir stringByAppendingPathComponent:@"libcoreclr.dylib"]] &&
            [fm fileExistsAtPath:[sandboxFnaRunner stringByAppendingPathComponent:@"libcoreclr.dylib"]]) {
            fwDir = sandboxFnaRunner;
        }
        if (![fm fileExistsAtPath:bclDir] &&
            [fm fileExistsAtPath:[sandboxFnaRunner stringByAppendingPathComponent:@"mono_bcl"]]) {
            bclDir = [sandboxFnaRunner stringByAppendingPathComponent:@"mono_bcl"];
        }
#endif

        NSDictionary *manifest = @{};
        NSData *mData = [NSData dataWithContentsOfFile:manifestPath];
        if (mData) {
            id obj = [NSJSONSerialization JSONObjectWithData:mData options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) {
                manifest = (NSDictionary *)obj;
            }
        }

        // Default environment variables for zero-JIT FNA execution under MachBox
        setenv("FNA3D_FORCE_DRIVER", "OpenGL", 0);
        setenv("DOTNET_SYSTEM_GLOBALIZATION_INVARIANT", "1", 0);
        setenv("MC_HOST_CONTROLS_MONO_AOT", "1", 1);

        NSDictionary *envMap = manifest[@"env"];
        if ([envMap isKindOfClass:[NSDictionary class]]) {
            for (id k in envMap) {
                id v = envMap[k];
                if ([k isKindOfClass:[NSString class]] && [v isKindOfClass:[NSString class]]) {
                    setenv([k UTF8String], [v UTF8String], 0);
                }
            }
        }

        NSString *entryRel = [manifest[@"entry_assembly"] isKindOfClass:[NSString class]]
                                 ? manifest[@"entry_assembly"]
                                 : nil;
        NSString *entryPath = entryRel.length
                                  ? [gameDir stringByAppendingPathComponent:entryRel]
                                  : mc_find_fallback_entry(gameDir);
        // CLI override: allow passing an explicit .dll/.exe path (handy for compiler/probe invocation)
        int guestArgStart = 1;
        if (argc > 1 && argv[1] && (
                [[NSString stringWithUTF8String:argv[1]].lowercaseString hasSuffix:@".dll"] ||
                [[NSString stringWithUTF8String:argv[1]].lowercaseString hasSuffix:@".exe"])) {
            entryPath = [[NSString stringWithUTF8String:argv[1]] stringByStandardizingPath];
            guestArgStart = 2;
        }

        if (!entryPath.length || ![fm fileExistsAtPath:entryPath]) {
            fprintf(stderr, "FNAHost: managed entry assembly not found (gameDir=%s, entry=%s)\n",
                    gameDir.UTF8String, entryPath ? entryPath.UTF8String : "(null)");
            return 2;
        }

        NSString *effectiveGameDir = (guestArgStart == 2)
                                         ? [entryPath stringByDeletingLastPathComponent]
                                         : ([fm fileExistsAtPath:gameDir] ? gameDir : [entryPath stringByDeletingLastPathComponent]);
        if (effectiveGameDir.length && [fm fileExistsAtPath:effectiveGameDir]) {
            chdir(effectiveGameDir.UTF8String);
        }

        // Preload native FNA + optional ARM64 FMOD stack so P/Invoke overrides resolve immediately
        NSString *gameFwDir = [contentsDir stringByAppendingPathComponent:@"Frameworks"];
        NSString *sandboxFmodDir = nil;
#if TARGET_OS_IPHONE
        sandboxFmodDir = [docsDir stringByAppendingPathComponent:@"Runners/FMOD"];
#endif
        mc_preload_dylib("sdl2", [fwDir stringByAppendingPathComponent:@"libSDL2-2.0.0.dylib"]);
        mc_preload_dylib("fna3d", [fwDir stringByAppendingPathComponent:@"libFNA3D.0.dylib"]);
        mc_preload_dylib("faudio", [fwDir stringByAppendingPathComponent:@"libFAudio.0.dylib"]);
        mc_preload_dylib("steam_api", [fwDir stringByAppendingPathComponent:@"libsteam_api.dylib"]);
        mc_preload_dylib("openal", [fwDir stringByAppendingPathComponent:@"libopenal.1.dylib"]);

        NSString *fmodPath = mc_find_first_existing(@[
            [gameFwDir stringByAppendingPathComponent:@"libfmod.dylib"],
            [fwDir stringByAppendingPathComponent:@"libfmod.dylib"],
            sandboxFmodDir ? [sandboxFmodDir stringByAppendingPathComponent:@"libfmod.dylib"] : @"",
        ]);
        if (fmodPath.length) mc_preload_dylib("fmod", fmodPath);

        NSString *fmodStudioPath = mc_find_first_existing(@[
            [gameFwDir stringByAppendingPathComponent:@"libfmodstudio.dylib"],
            [fwDir stringByAppendingPathComponent:@"libfmodstudio.dylib"],
            sandboxFmodDir ? [sandboxFmodDir stringByAppendingPathComponent:@"libfmodstudio.dylib"] : @"",
        ]);
        if (fmodStudioPath.length) mc_preload_dylib("fmodstudio", fmodStudioPath);

        // Load MonoVM runtime
        NSString *coreclrPath = [fwDir stringByAppendingPathComponent:@"libcoreclr.dylib"];
        if (![fm fileExistsAtPath:coreclrPath]) {
            coreclrPath = [fwDir stringByAppendingPathComponent:@"libmonosgen-2.0.dylib"];
        }
        void *monoLib = dlopen(coreclrPath.UTF8String, RTLD_NOW | RTLD_GLOBAL);
        if (!monoLib) {
            fprintf(stderr, "FNAHost: failed to load MonoVM (%s): %s\n",
                    coreclrPath.UTF8String, dlerror() ?: "unknown");
            return 3;
        }

        fn_coreclr_set_error_writer setErrWriter = (fn_coreclr_set_error_writer)dlsym(monoLib, "coreclr_set_error_writer");
        if (setErrWriter) setErrWriter(mc_coreclr_error_writer);

        // Register Frameworks directory fallback so Mono runtime components (e.g. marshal-ilgen)
        // resolve cleanly inside iOS/Simulator container bundles where @executable_path != fwDir.
        fn_mono_dl_fallback_register regDlFallback =
            (fn_mono_dl_fallback_register)dlsym(monoLib, "mono_dl_fallback_register");
        if (regDlFallback) {
            regDlFallback(mc_mono_dl_fallback_load, mc_mono_dl_fallback_symbol,
                          mc_mono_dl_fallback_close, strdup(fwDir.UTF8String));
            if (![gameFwDir isEqualToString:fwDir] && [fm fileExistsAtPath:gameFwDir]) {
                regDlFallback(mc_mono_dl_fallback_load, mc_mono_dl_fallback_symbol,
                              mc_mono_dl_fallback_close, strdup(gameFwDir.UTF8String));
            }
        }

        // Load fna_dllmap.config and explicit FMOD P/Invoke dllmap entries BEFORE initializing MonoVM.
        NSString *gameBundleRoot = [[contentsDir stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
        fn_mono_config_parse cfgParse = (fn_mono_config_parse)dlsym(monoLib, "mono_config_parse");
        if (cfgParse) {
            NSString *dllmapPath = mc_find_first_existing(@[
                [resDir stringByAppendingPathComponent:@"fna_dllmap.config"],
                [effectiveGameDir stringByAppendingPathComponent:@"fna_dllmap.config"],
                [gameBundleRoot stringByAppendingPathComponent:@"fna_dllmap.config"],
            ]);
            if (dllmapPath.length) {
                cfgParse(dllmapPath.UTF8String);
            }
        }
        fn_mono_dllmap_insert dllmapInsert = (fn_mono_dllmap_insert)dlsym(monoLib, "mono_dllmap_insert");
        if (dllmapInsert) {
            const char *fmodTarget = fmodPath.length ? fmodPath.UTF8String : "@rpath/libfmod.dylib";
            const char *studioTarget = fmodStudioPath.length ? fmodStudioPath.UTF8String : "@rpath/libfmodstudio.dylib";
            const char *fmodNames[] = {"fmod", "fmod.dll", "fmod64", "fmod64.dll", "fmodL", "fmodL.dll"};
            for (size_t i = 0; i < sizeof(fmodNames) / sizeof(fmodNames[0]); i++) {
                dllmapInsert(NULL, fmodNames[i], NULL, fmodTarget, NULL);
            }
            const char *studioNames[] = {"fmodstudio", "fmodstudio.dll", "fmodstudio64", "fmodstudio64.dll", "fmodstudioL", "fmodstudioL.dll"};
            for (size_t i = 0; i < sizeof(studioNames) / sizeof(studioNames[0]); i++) {
                dllmapInsert(NULL, studioNames[i], NULL, studioTarget, NULL);
            }
        }

        // Load precompiled corlib trampoline AOT module if bundled (enables MONO_AOT_MODE_INTERP = 5
        // with zero mmap(PROT_EXEC) calls on non-JIT iOS & iOS Simulator), plus any idle-compiled
        // game assemblies registered in <game_dir>/AOTCache/aot_manifest.json.
        NSString *corlibAotPath = [fwDir stringByAppendingPathComponent:@"libSystem.Private.CoreLib.aot.dylib"];
        void ***corlibAotSym = NULL;
        if ([fm fileExistsAtPath:corlibAotPath]) {
            void *aotLib = dlopen(corlibAotPath.UTF8String, RTLD_NOW | RTLD_GLOBAL);
            if (aotLib) {
                corlibAotSym = (void ***)dlsym(aotLib, "mono_aot_module_System_Private_CoreLib_info");
            } else {
                fprintf(stderr, "FNAHost: warning dlopen(%s): %s\n", corlibAotPath.UTF8String, dlerror() ?: "unknown");
            }
        }

        // Enforce strict zero-JIT hybrid/interpreter mode BEFORE initializing the runtime.
        fn_mono_jit_set_aot_mode setAotMode = (fn_mono_jit_set_aot_mode)dlsym(monoLib, "mono_jit_set_aot_mode");
        fn_mono_aot_register_module regAot = (fn_mono_aot_register_module)dlsym(monoLib, "mono_aot_register_module");

        NSString *aotRoot = [fm fileExistsAtPath:[gameBundleRoot stringByAppendingPathComponent:@"AOTCache/aot_manifest.json"]]
            ? gameBundleRoot
            : effectiveGameDir;
        int gameAotCount = mc_register_game_aot_cache(aotRoot, regAot);

        const char *aotEnv = getenv("SHIM_MONO_AOT_MODE");
        BOOL hasCorlibAot = (corlibAotSym && *corlibAotSym && regAot);
        int defaultMode = (hasCorlibAot || gameAotCount > 0) ? MC_MONO_AOT_MODE_INTERP : MC_MONO_AOT_MODE_INTERP_ONLY;
        int aotMode = aotEnv ? atoi(aotEnv) : defaultMode;
        NSLog(@"FNAHost: mono=%s aotPath=%d gameAot=%d mode=%d",
              coreclrPath.lastPathComponent.UTF8String,
              (int)[fm fileExistsAtPath:corlibAotPath],
              gameAotCount, aotMode);
        if (setAotMode && !getenv("MC_SHIM_MONO_AOT_SET")) {
            setAotMode(aotMode);
        }
        if (aotMode == MC_MONO_AOT_MODE_INTERP && hasCorlibAot) {
            // monovm_execute_assembly runs mono_parse_env_options -> mono_main; passing "--interp"
            // in MONO_ENV_OPTIONS zeros mono_use_aot_trampolines while leaving mono_aot_only=1.
            const char *monoEnvOpts = getenv("MONO_ENV_OPTIONS");
            if (monoEnvOpts && strstr(monoEnvOpts, "--interp")) {
                unsetenv("MONO_ENV_OPTIONS");
            }
            regAot(*corlibAotSym);
        }

        NSArray<NSString *> *tpaArray = mc_collect_tpa_array(bclDir, effectiveGameDir, entryPath);
        NSString *tpa = [tpaArray componentsJoinedByString:@":"];
        NSString *appPaths = [NSString stringWithFormat:@"%@:%@", effectiveGameDir, bclDir];
        NSString *nativeSearchDirs = [NSString stringWithFormat:@"%@:%@:%@", gameFwDir, fwDir, effectiveGameDir];
        char pinvokePtrBuf[32];
        snprintf(pinvokePtrBuf, sizeof(pinvokePtrBuf), "%llu", (unsigned long long)(uintptr_t)&mc_pinvoke_override);

        const char *propKeys[] = {
            "TRUSTED_PLATFORM_ASSEMBLIES",
            "APP_PATHS",
            "NATIVE_DLL_SEARCH_DIRECTORIES",
            "APP_CONTEXT_BASE_DIRECTORY",
            "PINVOKE_OVERRIDE",
        };
        const char *propVals[] = {
            tpa.UTF8String,
            appPaths.UTF8String,
            nativeSearchDirs.UTF8String,
            effectiveGameDir.UTF8String,
            pinvokePtrBuf,
        };
        int propCount = (int)(sizeof(propKeys) / sizeof(propKeys[0]));

        unsigned int exitCode = 0;
        int guestArgc = (argc > guestArgStart) ? (argc - guestArgStart) : 0;
        const char **guestArgv = (guestArgc > 0) ? &argv[guestArgStart] : NULL;

        fn_monovm_initialize vmInit = (fn_monovm_initialize)dlsym(monoLib, "monovm_initialize");
        fn_monovm_execute_assembly vmExecAsm = (fn_monovm_execute_assembly)dlsym(monoLib, "monovm_execute_assembly");
        fn_monovm_shutdown vmShutdown = (fn_monovm_shutdown)dlsym(monoLib, "monovm_shutdown");
        if (vmInit && vmExecAsm) {
            int rc = vmInit(propCount, propKeys, propVals);
            if (rc != 0) {
                fprintf(stderr, "FNAHost: monovm_initialize failed (0x%x)\n", rc);
                return 4;
            }
            rc = vmExecAsm(guestArgc, guestArgv, entryPath.UTF8String, &exitCode);
            fflush(stdout);
            fflush(stderr);
            if (rc != 0) {
                fprintf(stderr, "FNAHost: monovm_execute_assembly(%s) failed (0x%x)\n",
                        entryPath.UTF8String, rc);
            } else {
                NSLog(@"FNAHost: managed entry exited cleanly (code=%u)", exitCode);
            }
            if (vmShutdown) {
                int latched = 0;
                vmShutdown(&latched);
            }
            return (rc == 0) ? (int)exitCode : 5;
        }

        void *hostHandle = NULL;
        unsigned int domainId = 0;
        fn_coreclr_initialize clrInit = (fn_coreclr_initialize)dlsym(monoLib, "coreclr_initialize");
        fn_coreclr_execute_assembly clrExec = (fn_coreclr_execute_assembly)dlsym(monoLib, "coreclr_execute_assembly");
        fn_coreclr_shutdown_2 clrShut = (fn_coreclr_shutdown_2)dlsym(monoLib, "coreclr_shutdown_2");
        if (!clrInit || !clrExec) {
            fprintf(stderr, "FNAHost: MonoVM coreclr entrypoints not found in %s\n", coreclrPath.UTF8String);
            return 3;
        }
        int rc = clrInit(
            argv[0],
            "FNAHost",
            propCount,
            propKeys,
            propVals,
            &hostHandle,
            &domainId
        );
        if (rc != 0) {
            fprintf(stderr, "FNAHost: coreclr_initialize failed (0x%x)\n", rc);
            return 4;
        }
        rc = clrExec(hostHandle, domainId, guestArgc, guestArgv, entryPath.UTF8String, &exitCode);
        if (rc != 0) {
            fprintf(stderr, "FNAHost: coreclr_execute_assembly(%s) failed (0x%x)\n",
                    entryPath.UTF8String, rc);
        }
        if (clrShut) {
            int latched = 0;
            clrShut(hostHandle, domainId, &latched);
        }
        return (rc == 0) ? (int)exitCode : 5;
    }
}

__attribute__((visibility("default")))
int MachBoxFnaHostMain(int argc, const char *argv[]) {
    return main(argc, argv);
}
