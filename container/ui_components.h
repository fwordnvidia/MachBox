#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import "gamepad_nav.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT void MCApplyContinuousRadius(UIView *view, CGFloat radius);
FOUNDATION_EXPORT void MCAnimateSpring(NSTimeInterval duration,
                                       CGFloat damping,
                                       void (^animations)(void),
                                       void (^ _Nullable completion)(BOOL finished));
FOUNDATION_EXPORT void MCHapticImpact(UIImpactFeedbackStyle style);
FOUNDATION_EXPORT void MCHapticSelection(void);
FOUNDATION_EXPORT UIView *MCBuildKeyboardDismissAccessoryBar(UIResponder * _Nullable targetResponder);
FOUNDATION_EXPORT void MCAttachKeyboardDismissAccessory(UITextField *textField);

FOUNDATION_EXPORT NSString *const MCUpdateCheckDidFinishNotification;
FOUNDATION_EXPORT NSString *MCCurrentAppVersion(void);
FOUNDATION_EXPORT NSString *MCReleaseChannel(void);
FOUNDATION_EXPORT NSString *MCUpdateChannel(void);
FOUNDATION_EXPORT void MCSetUpdateChannel(NSString *channel);
FOUNDATION_EXPORT NSString *MCDefaultExperimentalModeForKey(NSString *key);
FOUNDATION_EXPORT NSDictionary *MCCachedUpdateSnapshot(void);
FOUNDATION_EXPORT void MCCheckUpdatesAsync(BOOL force, void (^ _Nullable completion)(NSDictionary *result));

@interface MCGlassSurfaceView : UIView
@property (nonatomic, strong, readonly) UIView *contentContainer;
- (instancetype)initWithBlurStyle:(UIBlurEffectStyle)style cornerRadius:(CGFloat)radius;
- (void)setBorderColor:(UIColor *)color width:(CGFloat)width;
- (void)setTintBackgroundColor:(UIColor *)color;
@end

typedef NS_ENUM(NSInteger, MCGlassButtonStyle) {
    MCGlassButtonStyleGlass = 0,
    MCGlassButtonStylePrimary,
    MCGlassButtonStyleDestructive
};

@interface MCGlassButton : UIControl
@property (nonatomic, strong, nullable) UIColor *accentColor;
@property (nonatomic, strong, nullable) UIColor *statusDotColor;
+ (instancetype)buttonWithTitle:(nullable NSString *)title
                     symbolName:(nullable NSString *)symbol
                          style:(MCGlassButtonStyle)style;
- (void)setTitleText:(nullable NSString *)title symbolName:(nullable NSString *)symbol;
- (void)setButtonStyle:(MCGlassButtonStyle)style;
- (void)setKeyboardFocused:(BOOL)focused accentColor:(nullable UIColor *)accent;
@end

@interface MCStatusChipView : UIView
- (instancetype)initWithDotColor:(nullable UIColor *)dotColor
                      symbolName:(nullable NSString *)symbol
                            text:(NSString *)text;
- (void)updateWithDotColor:(nullable UIColor *)dotColor
                symbolName:(nullable NSString *)symbol
                      text:(NSString *)text
                 textColor:(nullable UIColor *)textColor;
- (void)setTintedAccent:(nullable UIColor *)accent;
- (void)addTapTarget:(id)target action:(SEL)action;
@end

@interface MCGameCoverCardCell : UICollectionViewCell
@property (nonatomic) BOOL compactGridMode;
- (void)configureWithTitle:(NSString *)title
                  subtitle:(nullable NSString *)subtitle
                   artwork:(nullable UIImage *)artwork
               isWideCover:(BOOL)isWideCover
               needsResign:(BOOL)needsResign
               accentColor:(UIColor *)accent
                   focused:(BOOL)focused;
- (void)configureWithTitle:(NSString *)title
                 badgeText:(nullable NSString *)badgeText
                   artwork:(nullable UIImage *)artwork
               isWideCover:(BOOL)isWideCover
           isPortraitCover:(BOOL)isPortraitCover
               needsResign:(BOOL)needsResign
               accentColor:(UIColor *)accent
                   focused:(BOOL)focused;
- (void)configureAsImportCardWithFocused:(BOOL)focused;
- (void)setCardFocused:(BOOL)focused accentColor:(UIColor *)accent animated:(BOOL)animated;
@end

@interface MCActionMenuItem : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy, nullable) NSString *subtitle;
@property (nonatomic, copy, nullable) NSString *symbolName;
@property (nonatomic) BOOL destructive;
@property (nonatomic, copy) void (^handler)(void);
+ (instancetype)itemWithTitle:(NSString *)title
                     subtitle:(nullable NSString *)subtitle
                   symbolName:(nullable NSString *)symbol
                  destructive:(BOOL)destructive
                      handler:(void (^)(void))handler;
+ (instancetype)itemWithTitle:(NSString *)title
                     subtitle:(nullable NSString *)subtitle
                  destructive:(BOOL)destructive
                      handler:(void (^)(void))handler;
@end

@interface MCActionMenuViewController : GCEventViewController <UITableViewDataSource, UITableViewDelegate, MCGamepadNavTarget>
@property (nonatomic, copy) NSString *menuTitle;
@property (nonatomic, copy, nullable) NSString *menuSubtitle;
@property (nonatomic, copy) NSArray<MCActionMenuItem *> *items;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic) NSInteger selectedIndex;
@end

@interface MCGraphicsSettingsViewController : GCEventViewController <MCGamepadNavTarget>
@property (nonatomic, copy, nullable) void (^onSettingsChanged)(void);
@property (nonatomic, copy, nullable) void (^onLanguageChanged)(NSInteger selectedTab);
@property (nonatomic) NSInteger initialTabIndex;
@property (nonatomic, copy, nullable) NSString *initialFocusItemId;
@property (nonatomic, copy, nullable) NSString *bbDataDir;
@property (nonatomic) BOOL bbHighMemoryAvailable;
@property (nonatomic, strong, nullable) UIColor *accentColor;
@end

@interface MCLanCompanionViewController : GCEventViewController <MCGamepadNavTarget>
@property (nonatomic, copy, nullable) void (^onStateChanged)(void);
@property (nonatomic, strong, nullable) UIColor *accentColor;
@end

@interface MCSaveVaultViewController : GCEventViewController <MCGamepadNavTarget>
@property (nonatomic, copy, nullable) NSString *gameId;
@property (nonatomic, copy, nullable) NSString *gameName;
@property (nonatomic, copy, nullable) NSString *gameDir;
@property (nonatomic, copy, nullable) NSDictionary *manifest;
@property (nonatomic, strong, nullable) UIColor *accentColor;
@property (nonatomic, copy, nullable) void (^onPickCloudFolder)(void);
@property (nonatomic, copy, nullable) void (^onOpenLanCompanion)(void);
@property (nonatomic, copy, nullable) void (^onStateChanged)(void);
@end

NS_ASSUME_NONNULL_END
