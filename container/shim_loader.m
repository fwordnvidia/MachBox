// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "shim_loader.h"
#import "selfsign.h"
#import <CommonCrypto/CommonDigest.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <stdio.h>
#import <sys/stat.h>
#import <unistd.h>

static void *gMachBoxShimHandle = NULL;

static BOOL mc_compute_file_sha256(NSString *path, uint8_t outDigest[CC_SHA256_DIGEST_LENGTH]) {
    if (!path.length || !outDigest) return NO;
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return NO;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    uint8_t buf[32768];
    ssize_t n = 0;
    while ((n = read(fd, buf, sizeof(buf))) > 0) {
        CC_SHA256_Update(&ctx, buf, (CC_LONG)n);
    }
    close(fd);
    if (n < 0) return NO;
    CC_SHA256_Final(outDigest, &ctx);
    return YES;
}

static BOOL mc_copy_file_to_new_temp(NSString *srcPath, NSString *tmpPath) {
    int inFd = open(srcPath.fileSystemRepresentation, O_RDONLY);
    if (inFd < 0) return NO;
    unlink(tmpPath.fileSystemRepresentation);
    int outFd = open(tmpPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL, 0755);
    if (outFd < 0) {
        close(inFd);
        return NO;
    }
    uint8_t buf[32768];
    ssize_t n = 0;
    BOOL ok = YES;
    while ((n = read(inFd, buf, sizeof(buf))) > 0) {
        ssize_t off = 0;
        while (off < n) {
            ssize_t w = write(outFd, buf + off, (size_t)(n - off));
            if (w <= 0) {
                ok = NO;
                break;
            }
            off += w;
        }
        if (!ok) break;
    }
    if (n < 0) ok = NO;
    if (ok) (void)fsync(outFd);
    close(outFd);
    close(inFd);
    if (!ok) unlink(tmpPath.fileSystemRepresentation);
    return ok;
}

NSUInteger MCSyncGameLocalShimsIfNeeded(NSString *gameDir, NSString **outSummary) {
    if (!gameDir.length) {
        if (outSummary) *outSummary = @"";
        return 0;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *hostFwDir = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks"];
    NSArray<NSString *> *scanDirs = @[
        [gameDir stringByAppendingPathComponent:@"Shims"],
        [gameDir stringByAppendingPathComponent:@"Mac/Contents/Frameworks"],
        [gameDir stringByAppendingPathComponent:@"Frameworks"],
        [gameDir stringByAppendingPathComponent:@"Mac/Contents/MacOS"],
        gameDir,
    ];

    NSString *appSup = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MacContainer"];
    SecKeyRef savedKey = NULL;
    CFArrayRef savedChain = NULL;
    char savedTeam[64] = "";
    char savedCn[256] = "";
    BOOL hasSavedIdentity = (mc_load_saved_identity(appSup.fileSystemRepresentation,
                                                    &savedKey,
                                                    &savedChain,
                                                    savedTeam,
                                                    sizeof(savedTeam),
                                                    savedCn,
                                                    sizeof(savedCn)) == 0);

    NSUInteger updated = 0;
    NSMutableArray<NSString *> *updatedNames = [NSMutableArray array];
    unsigned long syncSeq = 0;

    for (NSString *dir in scanDirs) {
        NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:dir error:nil];
        for (NSString *fn in entries) {
            if (!([fn hasPrefix:@"libShim_"] || [fn isEqualToString:@"libMachBoxShim.dylib"]) ||
                ![fn hasSuffix:@".dylib"]) {
                continue;
            }
            NSString *hostCopy = [hostFwDir stringByAppendingPathComponent:fn];
            if (![fm fileExistsAtPath:hostCopy]) continue;
            NSString *localCopy = [dir stringByAppendingPathComponent:fn];
            uint8_t hostSha[CC_SHA256_DIGEST_LENGTH];
            uint8_t localSha[CC_SHA256_DIGEST_LENGTH];
            if (!mc_compute_file_sha256(hostCopy, hostSha)) continue;
            if (mc_compute_file_sha256(localCopy, localSha) &&
                memcmp(hostSha, localSha, CC_SHA256_DIGEST_LENGTH) == 0) {
                continue;
            }

            syncSeq += 1;
            NSString *tmpPath = [dir stringByAppendingPathComponent:
                [NSString stringWithFormat:@".machbox_sync_tmp_%d_%lu.dylib", (int)getpid(), syncSeq]];
            if (!mc_copy_file_to_new_temp(hostCopy, tmpPath)) {
                continue;
            }
            BOOL replaced = NO;
            const char *syncMethod = "host_signed_copy";
            if (hasSavedIdentity) {
                char why[256] = "";
                if (mc_sign_new_inode_atomic(tmpPath.fileSystemRepresentation,
                                             localCopy.fileSystemRepresentation,
                                             fn.UTF8String,
                                             savedTeam,
                                             savedKey,
                                             savedChain,
                                             NULL,
                                             NULL,
                                             why,
                                             sizeof(why)) == 0) {
                    replaced = YES;
                    syncMethod = "p12_resign";
                }
            }
            if (!replaced) {
                // No local .p12 imported (or resign skipped): host Frameworks/libShim_*.dylib is already
                // signed by Xcode/Apple Development certificate; install it onto a fresh inode cleanly.
                chmod(tmpPath.fileSystemRepresentation, 0755);
                unlink(localCopy.fileSystemRepresentation);
                if (rename(tmpPath.fileSystemRepresentation, localCopy.fileSystemRepresentation) == 0) {
                    replaced = YES;
                } else {
                    unlink(tmpPath.fileSystemRepresentation);
                }
            }
            if (replaced) {
                updated += 1;
                [updatedNames addObject:[NSString stringWithFormat:@"%@(%s)", fn, syncMethod]];
            }
        }
    }

    if (savedKey) CFRelease(savedKey);
    if (savedChain) CFRelease(savedChain);

    if (outSummary) {
        *outSummary = updated ? [updatedNames componentsJoinedByString:@","] : @"";
    }
    if (updated > 0) {
        NSLog(@"[MCShimSync] atomically upgraded %lu stale shim(s) in %@: %@",
              (unsigned long)updated, gameDir.lastPathComponent, [updatedNames componentsJoinedByString:@","]);
    }
    return updated;
}

BOOL MCShimEnsureLoaded(NSString * _Nullable * _Nullable outError) {
    setenv("MACHBOX_UNIFIED_HUD", "1", 1);
    if (gMachBoxShimHandle) return YES;
    NSString *shimPath = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/libMachBoxShim.dylib"];
    void *h = dlopen(shimPath.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
    if (!h) {
        const char *e = dlerror();
        if (outError) {
            *outError = [NSString stringWithFormat:@"dlopen libMachBoxShim.dylib failed: %s", e ? e : "unknown"];
        }
        return NO;
    }
    gMachBoxShimHandle = h;
    return YES;
}

BOOL MCShimIsLoaded(void) {
    return gMachBoxShimHandle != NULL;
}

static void *resolveShimSym(const char *name) {
    if (!gMachBoxShimHandle) return NULL;
    void *p = dlsym(gMachBoxShimHandle, name);
    if (!p) p = dlsym(RTLD_DEFAULT, name);
    return p;
}

#define RESOLVE_FN(retType, name, ...) \
    typedef retType (*fn_##name##_t)(__VA_ARGS__); \
    fn_##name##_t fn = (fn_##name##_t)resolveShimSym(#name);

void ShimLibSystemConfigureGame(const char *macRoot, const char *exeName,
                                NSDictionary<NSString *, NSString *> *redirects,
                                const char *appParentRedirect) {
    RESOLVE_FN(void, ShimLibSystemConfigureGame, const char *, const char *, NSDictionary *, const char *);
    if (fn) fn(macRoot, exeName, redirects, appParentRedirect);
}

void ShimRuntimeConfigureGame(NSString *macRoot, NSString *exeName, BOOL blockNetwork) {
    RESOLVE_FN(void, ShimRuntimeConfigureGame, NSString *, NSString *, BOOL);
    if (fn) fn(macRoot, exeName, blockNetwork);
}

void ShimPSOCacheConfigureGame(NSString *gameId) {
    RESOLVE_FN(void, ShimPSOCacheConfigureGame, NSString *);
    if (fn) fn(gameId);
}

void ShimReservationsConfigure(BOOL enabled, NSArray<NSDictionary *> *sites) {
    RESOLVE_FN(void, ShimReservationsConfigure, BOOL, NSArray *);
    if (fn) fn(enabled, sites);
}

void ShimAttachGameHostWindow(UIWindow *window, const char *guestImagePath) {
    RESOLVE_FN(void, ShimAttachGameHostWindow, UIWindow *, const char *);
    if (fn) fn(window, guestImagePath);
}

void ShimTriggerColdBootLaunchSequence(void) {
    RESOLVE_FN(void, ShimTriggerColdBootLaunchSequence, void);
    if (fn) fn();
}

void ShimSetGuestImagePath(const char *guestImagePath) {
    RESOLVE_FN(void, ShimSetGuestImagePath, const char *);
    if (fn) fn(guestImagePath);
}

void ShimIMLSummary(char *buf, size_t n) {
    RESOLVE_FN(void, ShimIMLSummary, char *, size_t);
    if (fn) {
        fn(buf, n);
    } else if (buf && n > 0) {
        buf[0] = '\0';
    }
}

NSString *ShimEnhancerSummary(void) {
    RESOLVE_FN(NSString *, ShimEnhancerSummary, void);
    return fn ? (fn() ?: @"") : @"MetalFX / Auto HDR / 120Hz";
}

void ShimEnhancerReloadSettings(void) {
    RESOLVE_FN(void, ShimEnhancerReloadSettings, void);
    if (fn) fn();
}

BOOL ShimPerfHUDIsEnabled(void) {
    RESOLVE_FN(BOOL, ShimPerfHUDIsEnabled, void);
    if (fn) return fn();
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([ud objectForKey:@"MCPerfHUDEnabled"] == nil) return YES;
    return [ud boolForKey:@"MCPerfHUDEnabled"];
}

void ShimPerfHUDSetEnabled(BOOL enabled) {
    RESOLVE_FN(void, ShimPerfHUDSetEnabled, BOOL);
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:@"MCPerfHUDEnabled"];
    [NSUserDefaults.standardUserDefaults synchronize];
    if (fn) fn(enabled);
}

void ShimRefreshScreenSnapshotNow(void) {
    RESOLVE_FN(void, ShimRefreshScreenSnapshotNow, void);
    if (fn) fn();
}

NSDictionary *ShimGetAutoHDRTelemetry(void) {
    RESOLVE_FN(NSDictionary *, ShimGetAutoHDRTelemetry, void);
    return fn ? (fn() ?: @{}) : @{};
}

NSDictionary *ShimGetAudioTelemetry(void) {
    RESOLVE_FN(NSDictionary *, ShimGetAudioTelemetry, void);
    return fn ? (fn() ?: @{}) : @{};
}

void ShimAudioReloadSettings(void) {
    RESOLVE_FN(void, ShimAudioReloadSettings, void);
    if (fn) fn();
}

NSDictionary *ShimGetHapticsTelemetry(void) {
    RESOLVE_FN(NSDictionary *, ShimGetHapticsTelemetry, void);
    return fn ? (fn() ?: @{}) : @{};
}

void ShimHapticsReloadSettings(void) {
    RESOLVE_FN(void, ShimHapticsReloadSettings, void);
    if (fn) fn();
}

void ShimRegisterExternalMirrorLayer(CAMetalLayer *layer, UIScreen *screen) {
    RESOLVE_FN(void, ShimRegisterExternalMirrorLayer, CAMetalLayer *, UIScreen *);
    if (fn) fn(layer, screen);
}

void ShimSetExternalMirrorActivityHandler(void (^handler)(BOOL active)) {
    RESOLVE_FN(void, ShimSetExternalMirrorActivityHandler, void (^)(BOOL));
    if (fn) fn(handler);
}

BOOL ShimIsExternalMirrorAttached(void) {
    RESOLVE_FN(BOOL, ShimIsExternalMirrorAttached, void);
    return fn ? fn() : NO;
}

int ShimGetExternalDisplayMode(void) {
    RESOLVE_FN(int, ShimGetExternalDisplayMode, void);
    return fn ? fn() : 0;
}

void ShimSetActiveGameScreen(UIScreen *screen) {
    RESOLVE_FN(void, ShimSetActiveGameScreen, UIScreen *);
    if (fn) fn(screen);
}

UIWindow *ShimGetExternalDisplayWindow(void) {
    RESOLVE_FN(UIWindow *, ShimGetExternalDisplayWindow, void);
    return fn ? fn() : nil;
}

void ShimAudioPrepareSessionForGuestLaunch(void) {
    RESOLVE_FN(void, ShimAudioPrepareSessionForGuestLaunch, void);
    if (fn) fn();
}

void ShimRegisterExternalDisplayHost(UIWindow *window, UIScreen *screen) {
    RESOLVE_FN(void, ShimRegisterExternalDisplayHost, UIWindow *, UIScreen *);
    if (fn) fn(window, screen);
}

UIViewController *ShimGetRootVC(void) {
    RESOLVE_FN(UIViewController *, ShimGetRootVC, void);
    return fn ? fn() : nil;
}

void ShimRegisterExternalAccessoryOnVC(UIViewController *vc) {
    RESOLVE_FN(void, ShimRegisterExternalAccessoryOnVC, UIViewController *);
    if (fn) fn(vc);
}

void ShimPreviewVirtualPadInView(UIView *host, NSString *layoutName) {
    RESOLVE_FN(void, ShimPreviewVirtualPadInView, UIView *, NSString *);
    if (fn) fn(host, layoutName);
}

void ShimPreviewOverlayInView(UIView *host) {
    RESOLVE_FN(void, ShimPreviewOverlayInView, UIView *);
    if (fn) fn(host);
}

void ShimDetachOverlayPreview(void) {
    RESOLVE_FN(void, ShimDetachOverlayPreview, void);
    if (fn) fn();
}

NSDictionary *ShimOverlayDebugSnapshot(void) {
    RESOLVE_FN(NSDictionary *, ShimOverlayDebugSnapshot, void);
    return fn ? fn() : nil;
}

void ShimVirtualPadConfigureGame(NSString *gameId, NSString *gameName) {
    RESOLVE_FN(void, ShimVirtualPadConfigureGame, NSString *, NSString *);
    if (fn) fn(gameId, gameName);
}

void ShimEnhancerConfigureGame(NSString *gameId, NSString *gameName, NSDictionary *hardwareProfile) {
    RESOLVE_FN(void, ShimEnhancerConfigureGame, NSString *, NSString *, NSDictionary *);
    if (fn) fn(gameId, gameName, hardwareProfile);
}

void ShimNS2BootIfEnabled(void) {
    RESOLVE_FN(void, ShimNS2BootIfEnabled, void);
    if (fn) fn();
}

NSString *ShimVirtualPadGetLayout(void) {
    RESOLVE_FN(NSString *, ShimVirtualPadGetLayout, void);
    if (fn) return fn() ?: @"xbox";
    NSString *s = [NSUserDefaults.standardUserDefaults stringForKey:@"MCVirtualPadLayout"];
    return s.length ? s : @"xbox";
}

void ShimVirtualPadSetLayout(NSString *layout) {
    RESOLVE_FN(void, ShimVirtualPadSetLayout, NSString *);
    if (fn) {
        fn(layout);
    } else if (layout.length) {
        [NSUserDefaults.standardUserDefaults setObject:layout forKey:@"MCVirtualPadLayout"];
        [NSUserDefaults.standardUserDefaults synchronize];
    }
}

NSString *ShimVirtualPadGetGlobalLayout(void) {
    RESOLVE_FN(NSString *, ShimVirtualPadGetGlobalLayout, void);
    if (fn) return fn() ?: @"xbox";
    NSString *s = [NSUserDefaults.standardUserDefaults stringForKey:@"MCVirtualPadLayout"];
    return s.length ? s : @"xbox";
}

void ShimVirtualPadSetGlobalLayout(NSString *layout) {
    RESOLVE_FN(void, ShimVirtualPadSetGlobalLayout, NSString *);
    if (layout.length) {
        [NSUserDefaults.standardUserDefaults setObject:layout forKey:@"MCVirtualPadLayout"];
        [NSUserDefaults.standardUserDefaults synchronize];
    }
    if (fn) fn(layout);
}

BOOL ShimVirtualPadHasGlobalCustomGeometry(void) {
    RESOLVE_FN(BOOL, ShimVirtualPadHasGlobalCustomGeometry, void);
    return fn ? fn() : NO;
}

void ShimVirtualPadClearGlobalCustomLayout(void) {
    RESOLVE_FN(void, ShimVirtualPadClearGlobalCustomLayout, void);
    if (fn) fn();
}

NSArray<NSDictionary *> *ShimVirtualPadListGameOverrides(void) {
    RESOLVE_FN(NSArray *, ShimVirtualPadListGameOverrides, void);
    return fn ? (fn() ?: @[]) : @[];
}

void ShimVirtualPadClearGameOverride(NSString *gameId) {
    RESOLVE_FN(void, ShimVirtualPadClearGameOverride, NSString *);
    if (fn) fn(gameId);
}

void ShimVirtualPadClearAllGameOverrides(void) {
    RESOLVE_FN(void, ShimVirtualPadClearAllGameOverrides, void);
    if (fn) fn();
}

BOOL ShimNS2IsEnabled(void) {
    RESOLVE_FN(BOOL, ShimNS2IsEnabled, void);
    return fn ? fn() : [NSUserDefaults.standardUserDefaults boolForKey:@"MCNS2BLEEnabled"];
}

void ShimNS2SetEnabled(BOOL enabled) {
    RESOLVE_FN(void, ShimNS2SetEnabled, BOOL);
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:@"MCNS2BLEEnabled"];
    [NSUserDefaults.standardUserDefaults synchronize];
    if (fn) fn(enabled);
}

BOOL ShimNS2IsConnected(void) {
    RESOLVE_FN(BOOL, ShimNS2IsConnected, void);
    return fn ? fn() : NO;
}

void ShimNS2ScanNow(void) {
    RESOLVE_FN(void, ShimNS2ScanNow, void);
    if (fn) fn();
}

BOOL ShimNS2IsOpticalMouseEnabled(void) {
    RESOLVE_FN(BOOL, ShimNS2IsOpticalMouseEnabled, void);
    if (fn) return fn();
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    return ([ud objectForKey:@"MCNS2OpticalMouseEnabled"] == nil) ? YES : [ud boolForKey:@"MCNS2OpticalMouseEnabled"];
}

void ShimNS2SetOpticalMouseEnabled(BOOL enabled) {
    RESOLVE_FN(void, ShimNS2SetOpticalMouseEnabled, BOOL);
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:@"MCNS2OpticalMouseEnabled"];
    [NSUserDefaults.standardUserDefaults synchronize];
    if (fn) fn(enabled);
}

BOOL ShimNS2IsSwapABXYEnabled(void) {
    RESOLVE_FN(BOOL, ShimNS2IsSwapABXYEnabled, void);
    return fn ? fn() : [NSUserDefaults.standardUserDefaults boolForKey:@"MCNS2SwapABXY"];
}

void ShimNS2SetSwapABXYEnabled(BOOL swapABXY) {
    RESOLVE_FN(void, ShimNS2SetSwapABXYEnabled, BOOL);
    [NSUserDefaults.standardUserDefaults setBool:swapABXY forKey:@"MCNS2SwapABXY"];
    [NSUserDefaults.standardUserDefaults synchronize];
    if (fn) fn(swapABXY);
}

BOOL ShimNS2IsSplitPlayersEnabled(void) {
    RESOLVE_FN(BOOL, ShimNS2IsSplitPlayersEnabled, void);
    return fn ? fn() : [NSUserDefaults.standardUserDefaults boolForKey:@"MCNS2SplitPlayers"];
}

void ShimNS2SetSplitPlayersEnabled(BOOL splitPlayers) {
    RESOLVE_FN(void, ShimNS2SetSplitPlayersEnabled, BOOL);
    [NSUserDefaults.standardUserDefaults setBool:splitPlayers forKey:@"MCNS2SplitPlayers"];
    [NSUserDefaults.standardUserDefaults synchronize];
    if (fn) fn(splitPlayers);
}

NSString *ShimNS2StatusSummary(void) {
    RESOLVE_FN(NSString *, ShimNS2StatusSummary, void);
    return fn ? (fn() ?: @"") : @"Idle (Launcher Mode)";
}

NSString *ShimNS2BondHostAddress(void) {
    RESOLVE_FN(NSString *, ShimNS2BondHostAddress, void);
    return fn ? (fn() ?: @"") : @"";
}

BOOL ShimNS2SetBondHostAddress(NSString *macOrEmpty) {
    RESOLVE_FN(BOOL, ShimNS2SetBondHostAddress, NSString *);
    return fn ? fn(macOrEmpty) : NO;
}

GCController *ShimCreateProgrammaticGCController(NSString *vendorName, NSString *productCategory, NSInteger playerIndex) {
    RESOLVE_FN(GCController *, ShimCreateProgrammaticGCController, NSString *, NSString *, NSInteger);
    return fn ? fn(vendorName, productCategory, playerIndex) : nil;
}

void ShimSetProgrammaticGCControllerConnected(GCController *gc, BOOL connected) {
    RESOLVE_FN(void, ShimSetProgrammaticGCControllerConnected, GCController *, BOOL);
    if (fn) fn(gc, connected);
}

void ShimDispatchProgrammaticButton(GCController *gc, GCControllerButtonInput *btn, float value) {
    RESOLVE_FN(void, ShimDispatchProgrammaticButton, GCController *, GCControllerButtonInput *, float);
    if (fn) fn(gc, btn, value);
}

void ShimDispatchProgrammaticPad(GCController *gc, GCControllerDirectionPad *pad, float x, float y) {
    RESOLVE_FN(void, ShimDispatchProgrammaticPad, GCController *, GCControllerDirectionPad *, float, float);
    if (fn) fn(gc, pad, x, y);
}

void ShimZeroProgrammaticController(GCController *gc) {
    RESOLVE_FN(void, ShimZeroProgrammaticController, GCController *);
    if (fn) fn(gc);
}

void ShimApplyRuntimeControlBlock(const MachBoxRuntimeControlBlock *ctrl) {
    RESOLVE_FN(void, ShimApplyRuntimeControlBlock, const MachBoxRuntimeControlBlock *);
    if (fn) fn(ctrl);
}

void ShimQueryLivePerf(float *outFps, float *outFrameMs) {
    RESOLVE_FN(void, ShimQueryLivePerf, float *, float *);
    if (fn) {
        fn(outFps, outFrameMs);
    } else {
        if (outFps) *outFps = 0.0f;
        if (outFrameMs) *outFrameMs = 0.0f;
    }
}

void ShimQueryTelemetrySummary(float *outFps,
                               float *outFrameMs,
                               uint32_t *outThreads,
                               uint32_t *outFpsCap,
                               int *outHdrMode,
                               int *outRcasMode,
                               int *outFrameGenMode,
                               char *outPipelineBuf,
                               size_t bufLen) {
    RESOLVE_FN(void, ShimQueryTelemetrySummary, float *, float *, uint32_t *, uint32_t *, int *, int *, int *, char *, size_t);
    if (fn) {
        fn(outFps, outFrameMs, outThreads, outFpsCap, outHdrMode, outRcasMode, outFrameGenMode, outPipelineBuf, bufLen);
    } else {
        if (outFps) *outFps = 0.0f;
        if (outFrameMs) *outFrameMs = 0.0f;
        if (outThreads) *outThreads = 0;
        if (outFpsCap) *outFpsCap = 60;
        if (outHdrMode) *outHdrMode = 0;
        if (outRcasMode) *outRcasMode = 1;
        if (outFrameGenMode) *outFrameGenMode = 0;
        if (outPipelineBuf && bufLen > 0) outPipelineBuf[0] = '\0';
    }
}

void ShimSetGraphicsControls(int32_t fpsCap, int hdrMode, int rcasMode, int frameGenMode) {
    RESOLVE_FN(void, ShimSetGraphicsControls, int32_t, int, int, int);
    if (fn) fn(fpsCap, hdrMode, rcasMode, frameGenMode);
}

BOOL ShimOverlayIsVirtualPadEnabled(void) {
    RESOLVE_FN(BOOL, ShimOverlayIsVirtualPadEnabled, void);
    return fn ? fn() : NO;
}

void ShimOverlaySetVirtualPadEnabled(BOOL enabled) {
    RESOLVE_FN(void, ShimOverlaySetVirtualPadEnabled, BOOL);
    if (fn) fn(enabled);
}

void ShimOverlayToggleVirtualPad(void) {
    RESOLVE_FN(void, ShimOverlayToggleVirtualPad, void);
    if (fn) fn();
}

void ShimOverlayEnterPadEditMode(void) {
    RESOLVE_FN(void, ShimOverlayEnterPadEditMode, void);
    if (fn) fn();
}

BOOL ShimOverlayIsPadEditMode(void) {
    RESOLVE_FN(BOOL, ShimOverlayIsPadEditMode, void);
    return fn ? fn() : NO;
}

void ShimOverlaySetPadAlpha(double alpha) {
    RESOLVE_FN(void, ShimOverlaySetPadAlpha, double);
    if (fn) fn(alpha);
}

void ShimOverlaySetPadGlobalScale(double scale) {
    RESOLVE_FN(void, ShimOverlaySetPadGlobalScale, double);
    if (fn) fn(scale);
}

void ShimOverlayResetPadLayout(void) {
    RESOLVE_FN(void, ShimOverlayResetPadLayout, void);
    if (fn) fn();
}
