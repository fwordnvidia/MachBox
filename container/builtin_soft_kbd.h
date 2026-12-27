// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#ifndef MACHBOX_BUILTIN_SOFT_KBD_H
#define MACHBOX_BUILTIN_SOFT_KBD_H

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Show or hide the HUD-hosted built-in floating keyboard.
/// userInfo: @{@"visible": @(BOOL), @"reason": NSString}
extern NSString *const MCBuiltinKeyboardSetVisibleNotification;

/// Injects UTF-8 text into the active game host (payload: @{@"text": NSString}).
extern NSString *const MCGameKeyboardTextInjectNotification;

/// Injects a Win32 virtual key press/release (payload: @{@"vk": @(int32_t), @"down": @(BOOL)}).
extern NSString *const MCGameKeyboardKeyVKNotification;

/// Asks the active game host to force-retry the iOS system keyboard directly.
extern NSString *const MCGameKeyboardForceSystemNotification;

/// Requests a lightweight native CJK / Unicode input prompt that injects straight via Unicode path.
extern NSString *const MCGameKeyboardCJKPromptNotification;

@interface MCBuiltinFloatingKeyboardView : UIView

@property (nonatomic, copy, nullable) void (^onCommitText)(NSString *text);
@property (nonatomic, copy, nullable) void (^onKeyVK)(int32_t vk, BOOL down);
@property (nonatomic, copy, nullable) void (^onRequestSystemKeyboard)(void);
@property (nonatomic, copy, nullable) void (^onRequestCJKInput)(void);
@property (nonatomic, copy, nullable) void (^onRequestHide)(void);
@property (nonatomic, assign, readonly) BOOL shiftActive;

- (void)clampToSuperviewSafeArea;

@end

NS_ASSUME_NONNULL_END

#endif /* MACHBOX_BUILTIN_SOFT_KBD_H */
