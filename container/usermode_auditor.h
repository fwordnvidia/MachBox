#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Pure user-mode automated UI auditor & bug-hunting driver (Stage 1).
/// Zero overhead when MC_USERMODE_AUDIT_SCENARIO env var is unset/empty.
@interface MCUserModeAuditor : NSObject

+ (void)runScenario:(NSString *)scenario onLauncher:(UIViewController *)launcher;
+ (void)runJourneyEIfRequestedOnScene:(UIWindowScene *)scene;

/// Helper scanners exposed for unit tests and scenario checks.
+ (NSArray<NSDictionary *> *)scanLayoutAndClippingInWindow:(UIWindow *)window;
+ (NSArray<NSDictionary *> *)scanErrorAndMojibakeInWindow:(UIWindow *)window
                                       allowRevokedSteam:(BOOL)allowRevoked;
+ (NSArray<NSDictionary *> *)scanDeadJumpButtonsInView:(UIView *)root;
+ (BOOL)verifyHitTestAndTapControl:(UIControl *)control
                          inWindow:(UIWindow *)window
                              bugs:(NSMutableArray<NSDictionary *> *)bugs
                             label:(NSString *)label;

@end

NS_ASSUME_NONNULL_END
