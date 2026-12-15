// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "shim_loader.h"
#import <dlfcn.h>

static void *gMachBoxShimHandle = NULL;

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
    return fn ? fn() : [NSUserDefaults.standardUserDefaults boolForKey:@"ShimPerfHUDEnabled"];
}

void ShimPerfHUDSetEnabled(BOOL enabled) {
    RESOLVE_FN(void, ShimPerfHUDSetEnabled, BOOL);
    if (fn) {
        fn(enabled);
    } else {
        [NSUserDefaults.standardUserDefaults setBool:enabled forKey:@"ShimPerfHUDEnabled"];
    }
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
    return fn ? (fn() ?: @"auto") : @"auto";
}

void ShimVirtualPadSetLayout(NSString *layout) {
    RESOLVE_FN(void, ShimVirtualPadSetLayout, NSString *);
    if (fn) fn(layout);
}

NSString *ShimVirtualPadGetGlobalLayout(void) {
    RESOLVE_FN(NSString *, ShimVirtualPadGetGlobalLayout, void);
    return fn ? (fn() ?: @"auto") : @"auto";
}

void ShimVirtualPadSetGlobalLayout(NSString *layout) {
    RESOLVE_FN(void, ShimVirtualPadSetGlobalLayout, NSString *);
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
    return fn ? fn() : NO;
}

void ShimNS2SetEnabled(BOOL enabled) {
    RESOLVE_FN(void, ShimNS2SetEnabled, BOOL);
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
    return fn ? fn() : NO;
}

void ShimNS2SetOpticalMouseEnabled(BOOL enabled) {
    RESOLVE_FN(void, ShimNS2SetOpticalMouseEnabled, BOOL);
    if (fn) fn(enabled);
}

BOOL ShimNS2IsSwapABXYEnabled(void) {
    RESOLVE_FN(BOOL, ShimNS2IsSwapABXYEnabled, void);
    return fn ? fn() : NO;
}

void ShimNS2SetSwapABXYEnabled(BOOL swapABXY) {
    RESOLVE_FN(void, ShimNS2SetSwapABXYEnabled, BOOL);
    if (fn) fn(swapABXY);
}

BOOL ShimNS2IsSplitPlayersEnabled(void) {
    RESOLVE_FN(BOOL, ShimNS2IsSplitPlayersEnabled, void);
    return fn ? fn() : NO;
}

void ShimNS2SetSplitPlayersEnabled(BOOL splitPlayers) {
    RESOLVE_FN(void, ShimNS2SetSplitPlayersEnabled, BOOL);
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
