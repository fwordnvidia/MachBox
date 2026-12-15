// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "include/runtime_control.h"

NS_ASSUME_NONNULL_BEGIN

extern NSString *const MCUnifiedHUDToggleNotification;
extern NSString *const MCGameKeyboardToggleNotification;
extern NSString *const MCGameKeyboardSetVisibleNotification;

/// Engine-agnostic, console-grade in-game overlay HUD window active in both
/// `BOOT_MODE_ARM` and `BOOT_MODE_X86`. Mounts on an independent pass-through
/// `UIWindow` (`UIWindowLevelStatusBar + 50`) and communicates with `shim/`
/// strictly via `shim_loader.m` (`dlsym`) with zero hard links.
@interface MCUnifiedHUDController : NSObject

+ (instancetype)shared;
+ (BOOL)isAttached;

@property (nonatomic, readonly, getter=isVisible) BOOL visible;
@property (nonatomic, readonly, getter=isBuiltinKeyboardVisible) BOOL builtinKeyboardVisible;

/// Attaches the pass-through HUD overlay window to `scene` for the active game.
- (void)attachToWindowScene:(UIWindowScene *)scene
                 engineKind:(MachBoxEngineKind)engineKind
                     gameId:(NSString *)gameId
                  gameTitle:(NSString *)gameTitle
                 workingDir:(NSString *)workingDir
                    modeStr:(NSString *)modeStr;

- (void)showHUD;
- (void)hideHUD;
- (void)toggleHUD;
- (void)detachHUD;

@end

NS_ASSUME_NONNULL_END
