// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <GameController/GameController.h>
#import "include/runtime_control.h"

NS_ASSUME_NONNULL_BEGIN

/// Explicitly dlopen `@executable_path/Frameworks/libMachBoxShim.dylib` with RTLD_NOW | RTLD_GLOBAL.
/// Must ONLY be called when entering `BOOT_MODE_ARM`. Never called in Launcher or Madeira x86 modes.
BOOL MCShimEnsureLoaded(NSString * _Nullable * _Nullable outError);
BOOL MCShimIsLoaded(void);
NSUInteger MCSyncGameLocalShimsIfNeeded(NSString *gameDir, NSString * _Nullable * _Nullable outSummary);

// Dynamic dispatchers wrapping all MachBox Shim exports (zero hard link from MacContainer).
void ShimLibSystemConfigureGame(const char *macRoot, const char *exeName,
                                NSDictionary<NSString *, NSString *> *redirects,
                                const char * _Nullable appParentRedirect);
void ShimRuntimeConfigureGame(NSString *macRoot, NSString *exeName, BOOL blockNetwork);
void ShimPSOCacheConfigureGame(NSString *gameId);
void ShimReservationsConfigure(BOOL enabled, NSArray<NSDictionary *> * _Nullable sites);
void ShimAttachGameHostWindow(UIWindow *window, const char *guestImagePath);
void ShimTriggerColdBootLaunchSequence(void);
void ShimSetGuestImagePath(const char *guestImagePath);
void ShimIMLSummary(char *buf, size_t n);
NSString *ShimEnhancerSummary(void);
void ShimEnhancerReloadSettings(void);
BOOL ShimPerfHUDIsEnabled(void);
void ShimPerfHUDSetEnabled(BOOL enabled);
void ShimRefreshScreenSnapshotNow(void);
NSDictionary *ShimGetAutoHDRTelemetry(void);
NSDictionary *ShimGetAudioTelemetry(void);
void ShimAudioReloadSettings(void);
NSDictionary *ShimGetHapticsTelemetry(void);
void ShimHapticsReloadSettings(void);
void ShimRegisterExternalMirrorLayer(CAMetalLayer * _Nullable layer, UIScreen * _Nullable screen);
void ShimSetExternalMirrorActivityHandler(void (^ _Nullable handler)(BOOL active));
BOOL ShimIsExternalMirrorAttached(void);
int ShimGetExternalDisplayMode(void);
void ShimSetActiveGameScreen(UIScreen * _Nullable screen);
UIWindow * _Nullable ShimGetExternalDisplayWindow(void);
void ShimAudioPrepareSessionForGuestLaunch(void);
void ShimRegisterExternalDisplayHost(UIWindow * _Nullable window, UIScreen * _Nullable screen);
UIViewController * _Nullable ShimGetRootVC(void);
void ShimRegisterExternalAccessoryOnVC(UIViewController *vc);
void ShimPreviewVirtualPadInView(UIView *host, NSString * _Nullable layoutName);
void ShimPreviewOverlayInView(UIView *host);
void ShimDetachOverlayPreview(void);
NSDictionary * _Nullable ShimOverlayDebugSnapshot(void);
void ShimVirtualPadConfigureGame(NSString * _Nullable gameId, NSString * _Nullable gameName);
void ShimEnhancerConfigureGame(NSString * _Nullable gameId, NSString * _Nullable gameName, NSDictionary * _Nullable hardwareProfile);
void ShimNS2BootIfEnabled(void);
void ShimApplyRuntimeControlBlock(const MachBoxRuntimeControlBlock *ctrl);
void ShimQueryLivePerf(float *outFps, float *outFrameMs);
void ShimQueryTelemetrySummary(float * _Nullable outFps,
                               float * _Nullable outFrameMs,
                               uint32_t * _Nullable outThreads,
                               uint32_t * _Nullable outFpsCap,
                               int * _Nullable outHdrMode,
                               int * _Nullable outRcasMode,
                               int * _Nullable outFrameGenMode,
                               char * _Nullable outPipelineBuf,
                               size_t bufLen);
void ShimSetGraphicsControls(int32_t fpsCap, int hdrMode, int rcasMode, int frameGenMode);
BOOL ShimOverlayIsVirtualPadEnabled(void);
void ShimOverlaySetVirtualPadEnabled(BOOL enabled);
void ShimOverlayToggleVirtualPad(void);
void ShimOverlayEnterPadEditMode(void);
BOOL ShimOverlayIsPadEditMode(void);
void ShimOverlaySetPadAlpha(double alpha);
void ShimOverlaySetPadGlobalScale(double scale);
void ShimOverlayResetPadLayout(void);

NSString *ShimVirtualPadGetLayout(void);
void ShimVirtualPadSetLayout(NSString *layout);
NSString *ShimVirtualPadGetGlobalLayout(void);
void ShimVirtualPadSetGlobalLayout(NSString *layout);
BOOL ShimVirtualPadHasGlobalCustomGeometry(void);
void ShimVirtualPadClearGlobalCustomLayout(void);
NSArray<NSDictionary *> *ShimVirtualPadListGameOverrides(void);
void ShimVirtualPadClearGameOverride(NSString *gameId);
void ShimVirtualPadClearAllGameOverrides(void);

BOOL ShimNS2IsEnabled(void);
void ShimNS2SetEnabled(BOOL enabled);
BOOL ShimNS2IsConnected(void);
void ShimNS2ScanNow(void);
BOOL ShimNS2IsOpticalMouseEnabled(void);
void ShimNS2SetOpticalMouseEnabled(BOOL enabled);
BOOL ShimNS2IsSwapABXYEnabled(void);
void ShimNS2SetSwapABXYEnabled(BOOL swapABXY);
BOOL ShimNS2IsSplitPlayersEnabled(void);
void ShimNS2SetSplitPlayersEnabled(BOOL splitPlayers);
NSString *ShimNS2StatusSummary(void);
NSString *ShimNS2BondHostAddress(void);
BOOL ShimNS2SetBondHostAddress(NSString *macOrEmpty);

GCController * _Nullable ShimCreateProgrammaticGCController(NSString *vendorName, NSString *productCategory, NSInteger playerIndex);
void ShimSetProgrammaticGCControllerConnected(GCController *gc, BOOL connected);
void ShimDispatchProgrammaticButton(GCController *gc, GCControllerButtonInput *btn, float value);
void ShimDispatchProgrammaticPad(GCController *gc, GCControllerDirectionPad *pad, float x, float y);
void ShimZeroProgrammaticController(GCController *gc);

NS_ASSUME_NONNULL_END
