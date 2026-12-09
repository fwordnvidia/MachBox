#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *const MCInputDeviceStateDidChangeNotification;

typedef NS_ENUM(NSInteger, MCGamepadAction) {
    MCGamepadActionUp = 0,
    MCGamepadActionDown,
    MCGamepadActionLeft,
    MCGamepadActionRight,
    MCGamepadActionConfirm,       // A / Cross / Return / Space
    MCGamepadActionBack,          // B / Circle / Escape / Backspace
    MCGamepadActionX,             // X / Square (Quick Tools / Copy)
    MCGamepadActionY,             // Y / Triangle / G (Graphics Settings)
    MCGamepadActionLB,            // L1 / Tab (Toggle View Mode)
    MCGamepadActionRB,            // R1 / H (Toggle PerfHUD)
    MCGamepadActionMenu,          // Start / Options / M (Game Action Menu)
    MCGamepadActionShortcutLAN,   // L key
    MCGamepadActionShortcutCloud, // C key
    MCGamepadActionShortcutImport // I key
};

@protocol MCGamepadNavTarget <NSObject>
@optional
- (void)handleGamepadAction:(MCGamepadAction)action;
- (NSDictionary *)debugGamepadFocusSnapshot;
@end

@interface MCGamepadNavigator : NSObject

+ (instancetype)shared;
- (void)start;
- (void)suspendForGameLaunch;
- (BOOL)isSuspended;

- (void)pushTarget:(id<MCGamepadNavTarget>)target;
- (void)popTarget:(id<MCGamepadNavTarget>)target;
- (BOOL)hasConnectedController;
- (BOOL)hasConnectedKeyboard;
- (BOOL)isHardwareNavigationActive;
- (BOOL)handleUIKitPress:(UIPress *)press;
- (NSString *)statusBadgeText;

@end

NS_ASSUME_NONNULL_END
