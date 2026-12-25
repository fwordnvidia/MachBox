// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "include/runtime_control.h"
#import "bb_hud_overlay.h"

NS_ASSUME_NONNULL_BEGIN

extern NSString *const MCUnifiedHUDToggleNotification;
extern NSString *const MCGameKeyboardToggleNotification;
extern NSString *const MCGameKeyboardSetVisibleNotification;

/// Engine-agnostic, console-grade in-game overlay HUD window active in both
/// `BOOT_MODE_ARM` and `BOOT_MODE_X86`. Mounts on an independent pass-through
/// `UIWindow` (`UIWindowLevelStatusBar + 50`) and communicates with `shim/`
/// strictly via `shim_loader.m` (`dlsym`) with zero hard links.

/// Pure Bloodborne engine adapter supplied by main.m. The unified HUD owns all
/// Bloodborne UI and persistence; this object only carries profile/path data and
/// the engine's existing C callback pointers.
@interface MCBloodborneHUDContext : NSObject
@property (nonatomic, copy) NSString *dataDir;
@property (nonatomic) BOOL highMemoryAvailable;
@property (nonatomic) BBMachBoxProfile profile;
@property (nonatomic) uint32_t audioRouteMaxChannels;
@property (nonatomic, assign) bb_machbox_get_telemetry_v5_fn _Nullable telemetryV5Fn;
@property (nonatomic, assign) bb_machbox_get_telemetry_fn _Nullable telemetryFn;
@property (nonatomic, assign) bb_machbox_set_live_effects_v5_fn _Nullable setEffectsV5Fn;
@property (nonatomic, assign) bb_machbox_set_live_effects_fn _Nullable setEffectsFn;
@property (nonatomic, assign) bb_machbox_set_metalfx_fi_fn _Nullable setMetalFxFiFn;
@property (nonatomic, assign) bb_machbox_send_action_fn _Nullable sendActionFn;
@property (nonatomic, assign) bb_machbox_set_hdr_config_fn _Nullable setHdrFn;
@property (nonatomic, assign) bb_machbox_set_audio_mode_fn _Nullable setAudioModeFn;
@property (nonatomic, assign) bb_machbox_set_swap_ox_fn _Nullable setSwapOxFn;
@property (nonatomic, assign) bb_machbox_submit_text_prompt_fn _Nullable submitTextPromptFn;
@property (nonatomic, copy, nullable) void (^audioModeChangedHandler)(uint32_t audioMode);
@property (nonatomic, copy, nullable) void (^hapticsToggledHandler)(BOOL enabled);
@property (nonatomic, copy, nullable) dispatch_block_t restartHandler;
@property (nonatomic, copy, nullable) dispatch_block_t exitHandler;
@end

@interface MCUnifiedHUDController : NSObject

+ (instancetype)shared;
+ (BOOL)isAttached;

@property (nonatomic, readonly, getter=isVisible) BOOL visible;
@property (nonatomic, readonly, getter=isFullHidden) BOOL fullHidden;
@property (nonatomic, readonly, getter=isBuiltinKeyboardVisible) BOOL builtinKeyboardVisible;
@property (nonatomic, readonly) CFTimeInterval lastFullHideRevealMediaTime;

/// Attaches the pass-through HUD overlay window to `scene` for the active game.
- (void)attachToWindowScene:(UIWindowScene *)scene
                 engineKind:(MachBoxEngineKind)engineKind
                     gameId:(NSString *)gameId
                  gameTitle:(NSString *)gameTitle
                 workingDir:(NSString *)workingDir
                    modeStr:(NSString *)modeStr;

/// Supplies the Bloodborne profile/callbacks. Safe before or after attach; the
/// HUD consumes it only when engineKind == MB_ENGINE_BB.
- (void)configureBloodborneContext:(MCBloodborneHUDContext *)context;
- (void)updateBloodborneAudioRouteMaxChannels:(uint32_t)routeMaxCh;
- (void)presentNativeTextPromptWithActive:(BOOL)active
                                   prompt:(nullable NSString *)prompt
                              initialText:(nullable NSString *)initialText;

- (void)showHUD;
- (void)hideHUD;
- (void)toggleHUD;
- (void)setFullHidden:(BOOL)fullHidden;
- (void)revealFromFullHideIfNeeded;
- (void)presentSteamFriendsTabForSelftest;
- (void)detachHUD;

@end

/// Zero-deadlock hard termination: starts a 300ms detached POSIX `_exit(0)` watchdog,
/// performs fast async Save Vault flush / `.boot_ticket.json` cleanup, and calls `_exit(0)` (never `exit(0)`).
FOUNDATION_EXPORT void MCHardExitWithCleanFlush(BOOL clearBootTicket,
                                                NSString * _Nullable gameId,
                                                NSString * _Nullable gameTitle,
                                                NSString * _Nullable modeStr);

NS_ASSUME_NONNULL_END
