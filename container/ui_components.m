#import "ui_components.h"
#include "include/machbox_core.h"
#import "bb_fingerprint.h"
#import "bb_haptics.h"
#import "bb_hud_overlay.h"
#import "builtin_jit.h"
#import "cloud_saves.h"
#import "controller_haptics.h"
#import "gamepad_bus.h"
#import "lan_import.h"
#import "mc_i18n.h"
#import "preflight_guard.h"
#import "shim_loader.h"
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

void MCApplyContinuousRadius(UIView *view, CGFloat radius) {
    view.layer.cornerRadius = radius;
    view.layer.cornerCurve = kCACornerCurveContinuous;
}

NSString *const MCUpdateCheckDidFinishNotification = @"MCUpdateCheckDidFinishNotification";

NSString *MCCurrentAppVersion(void) {
    NSString *v = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"];
    return v.length ? v : @"0.2.2";
}

NSString *MCReleaseChannel(void) {
    NSString *ch = [NSBundle.mainBundle.infoDictionary[@"MCReleaseChannel"] lowercaseString];
    if ([ch isEqualToString:@"stable"] || [ch isEqualToString:@"beta"]) return ch;
    return [MCCurrentAppVersion() containsString:@"-"] ? @"beta" : @"stable";
}

NSString *MCUpdateChannel(void) {
    NSString *ch = [[NSUserDefaults.standardUserDefaults stringForKey:@"MCUpdateChannel"] lowercaseString];
    if ([ch isEqualToString:@"stable"] || [ch isEqualToString:@"beta"]) return ch;
    return MCReleaseChannel();
}

void MCSetUpdateChannel(NSString *channel) {
    NSString *ch = [channel.lowercaseString isEqualToString:@"beta"] ? @"beta" : @"stable";
    [NSUserDefaults.standardUserDefaults setObject:ch forKey:@"MCUpdateChannel"];
    [NSUserDefaults.standardUserDefaults synchronize];
}

NSString *MCDefaultExperimentalModeForKey(NSString *key) {
    BOOL stable = [MCReleaseChannel() isEqualToString:@"stable"];
    if ([key isEqualToString:@"MCDebandMode"]) return stable ? @"off" : @"low";
    if ([key isEqualToString:@"MCSpatialAudioMode"]) return stable ? @"off" : @"auto";
    if ([key isEqualToString:@"MCHapticsMode"]) return @"auto";
    return @"off";
}

static NSComparisonResult MCCompareVersions(NSString *lhs, NSString *rhs) {
    NSString *a = [lhs stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *b = [rhs stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([a.lowercaseString hasPrefix:@"v"]) a = [a substringFromIndex:1];
    if ([b.lowercaseString hasPrefix:@"v"]) b = [b substringFromIndex:1];

    NSArray<NSString *> *aSplit = [a componentsSeparatedByString:@"-"];
    NSArray<NSString *> *bSplit = [b componentsSeparatedByString:@"-"];
    NSArray<NSString *> *aCore = [aSplit[0] componentsSeparatedByString:@"."];
    NSArray<NSString *> *bCore = [bSplit[0] componentsSeparatedByString:@"."];
    for (NSUInteger i = 0; i < 3; i++) {
        NSInteger av = (i < aCore.count) ? aCore[i].integerValue : 0;
        NSInteger bv = (i < bCore.count) ? bCore[i].integerValue : 0;
        if (av != bv) return (av > bv) ? NSOrderedDescending : NSOrderedAscending;
    }
    BOOL aStable = (aSplit.count == 1);
    BOOL bStable = (bSplit.count == 1);
    if (aStable != bStable) return aStable ? NSOrderedDescending : NSOrderedAscending;
    if (!aStable && !bStable) {
        NSArray<NSString *> *ap = [aSplit[1] componentsSeparatedByString:@"."];
        NSArray<NSString *> *bp = [bSplit[1] componentsSeparatedByString:@"."];
        NSUInteger n = MAX(ap.count, bp.count);
        for (NSUInteger i = 0; i < n; i++) {
            NSString *as = (i < ap.count) ? ap[i] : @"";
            NSString *bs = (i < bp.count) ? bp[i] : @"";
            NSScanner *sa = [NSScanner scannerWithString:as];
            NSScanner *sb = [NSScanner scannerWithString:bs];
            NSInteger ai = 0, bi = 0;
            BOOL aNum = [sa scanInteger:&ai] && sa.isAtEnd;
            BOOL bNum = [sb scanInteger:&bi] && sb.isAtEnd;
            if (aNum && bNum) {
                if (ai != bi) return (ai > bi) ? NSOrderedDescending : NSOrderedAscending;
            } else {
                NSComparisonResult cr = [as compare:bs options:NSCaseInsensitiveSearch];
                if (cr != NSOrderedSame) return cr;
            }
        }
    }
    return NSOrderedSame;
}

NSDictionary *MCCachedUpdateSnapshot(void) {
    NSDictionary *snap = [NSUserDefaults.standardUserDefaults dictionaryForKey:@"MCUpdateCachedSnapshot"];
    if ([snap isKindOfClass:NSDictionary.class] && snap[@"latest_version"]) return snap;
    return @{
        @"ok": @YES,
        @"current_version": MCCurrentAppVersion(),
        @"release_channel": MCReleaseChannel(),
        @"update_channel": MCUpdateChannel(),
        @"latest_version": @"",
        @"latest_tag": @"",
        @"update_available": @NO,
        @"release_url": @"https://github.com/fwordnvidia/MachBox/releases"
    };
}

void MCCheckUpdatesAsync(BOOL force, void (^completion)(NSDictionary *result)) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSTimeInterval lastTs = [ud doubleForKey:@"MCUpdateLastCheckTs"];
    NSString *channel = MCUpdateChannel();
    NSDictionary *cached = [ud dictionaryForKey:@"MCUpdateCachedSnapshot"];
    if (!force && (now - lastTs) < (6.0 * 3600.0) && [cached isKindOfClass:NSDictionary.class] &&
        [cached[@"update_channel"] isEqualToString:channel]) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(cached); });
        }
        return;
    }

    NSString *repo = NSBundle.mainBundle.infoDictionary[@"MCUpdateRepo"] ?: @"fwordnvidia/MachBox";
    NSString *urlStr = [NSString stringWithFormat:@"https://api.github.com/repos/%@/releases?per_page=20", repo];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
    req.timeoutInterval = 8.0;
    [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [req setValue:[NSString stringWithFormat:@"MachBox/%@", MCCurrentAppVersion()] forHTTPHeaderField:@"User-Agent"];

    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        (void)resp;
        NSDictionary *best = nil;
        NSString *errMsg = err.localizedDescription;
        if (data && !err) {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:NSArray.class]) {
                for (NSDictionary *rel in (NSArray *)obj) {
                    if (![rel isKindOfClass:NSDictionary.class] || [rel[@"draft"] boolValue]) continue;
                    NSString *tag = [rel[@"tag_name"] isKindOfClass:NSString.class] ? rel[@"tag_name"] : @"";
                    if (!tag.length) continue;
                    BOOL isPre = [rel[@"prerelease"] boolValue] ||
                                 ([tag.lowercaseString rangeOfString:@"-beta"].location != NSNotFound) ||
                                 ([tag.lowercaseString rangeOfString:@"-alpha"].location != NSNotFound) ||
                                 ([tag.lowercaseString rangeOfString:@"-rc"].location != NSNotFound);
                    if ([channel isEqualToString:@"stable"] && isPre) continue;
                    if (!best || MCCompareVersions(tag, best[@"tag_name"]) == NSOrderedDescending) {
                        best = rel;
                    }
                }
            } else if ([obj isKindOfClass:NSDictionary.class] && obj[@"message"]) {
                errMsg = obj[@"message"];
            }
        }

        NSString *curVer = MCCurrentAppVersion();
        NSString *latestTag = [best[@"tag_name"] isKindOfClass:NSString.class] ? best[@"tag_name"] : @"";
        NSString *latestVer = ([latestTag.lowercaseString hasPrefix:@"v"]) ? [latestTag substringFromIndex:1] : latestTag;
        BOOL hasUpdate = (latestVer.length > 0 && MCCompareVersions(latestVer, curVer) == NSOrderedDescending);
        NSString *relUrl = [best[@"html_url"] isKindOfClass:NSString.class]
            ? best[@"html_url"]
            : [NSString stringWithFormat:@"https://github.com/%@/releases", repo];

        NSDictionary *result = @{
            @"ok": @(best != nil || (!errMsg.length)),
            @"error": errMsg ?: @"",
            @"current_version": curVer,
            @"release_channel": MCReleaseChannel(),
            @"update_channel": channel,
            @"latest_tag": latestTag,
            @"latest_version": latestVer,
            @"is_prerelease": @([best[@"prerelease"] boolValue]),
            @"update_available": @(hasUpdate),
            @"release_url": relUrl,
            @"release_name": [best[@"name"] isKindOfClass:NSString.class] ? best[@"name"] : latestTag,
            @"checked_at": @(now),
        };
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([result[@"ok"] boolValue]) {
                [ud setDouble:now forKey:@"MCUpdateLastCheckTs"];
                [ud setObject:result forKey:@"MCUpdateCachedSnapshot"];
                [ud synchronize];
            }
            [NSNotificationCenter.defaultCenter postNotificationName:MCUpdateCheckDidFinishNotification object:result];
            if (completion) completion(result);
        });
    }] resume];
}

void MCAnimateSpring(NSTimeInterval duration,
                     CGFloat damping,
                     void (^animations)(void),
                     void (^completion)(BOOL finished)) {
    if (!animations) return;
    if (UIAccessibilityIsReduceMotionEnabled()) {
        [UIView animateWithDuration:0.16
                              delay:0
                            options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:animations
                         completion:completion];
        return;
    }
    [UIView animateWithDuration:duration
                          delay:0
         usingSpringWithDamping:damping
          initialSpringVelocity:0.0
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:animations
                     completion:completion];
}

void MCHapticImpact(UIImpactFeedbackStyle style) {
    UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:style];
    [gen prepare];
    [gen impactOccurred];
}

void MCHapticSelection(void) {
    UISelectionFeedbackGenerator *gen = [UISelectionFeedbackGenerator new];
    [gen prepare];
    [gen selectionChanged];
}

static UIColor *MCDefaultAccent(void) {
    return [UIColor colorWithRed:0.18 green:0.88 blue:0.81 alpha:1.0];
}

@interface MCKeyboardAccessoryHandler : NSObject
@property (nonatomic, weak) UIResponder *responder;
@end

@implementation MCKeyboardAccessoryHandler
- (void)onTapDismissKeyboard {
    UIResponder *r = self.responder;
    if (r) {
        [r resignFirstResponder];
    }
    [UIApplication.sharedApplication sendAction:@selector(resignFirstResponder) to:nil from:nil forEvent:nil];
}
@end

static const void *kMCKbdAccessoryHandlerKey = &kMCKbdAccessoryHandlerKey;

UIView *MCBuildKeyboardDismissAccessoryBar(UIResponder * _Nullable targetResponder) {
    UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, 320.0, 34.0)];
    bar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    bar.backgroundColor = [UIColor colorWithRed:0.07 green:0.10 blue:0.15 alpha:0.96];

    UIView *topLine = [UIView new];
    topLine.translatesAutoresizingMaskIntoConstraints = NO;
    topLine.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    [bar addSubview:topLine];

    MCKeyboardAccessoryHandler *handler = [MCKeyboardAccessoryHandler new];
    handler.responder = targetResponder;
    objc_setAssociatedObject(bar, kMCKbdAccessoryHandlerKey, handler, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = MCLoc(@"收起键盘 ▾", @"Hide Keyboard ▾");
    cfg.baseForegroundColor = [UIColor colorWithRed:0.25 green:0.92 blue:0.84 alpha:1.0];
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(3.0, 12.0, 3.0, 12.0);
    cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *incoming) {
        NSMutableDictionary *d = [incoming mutableCopy];
        d[NSFontAttributeName] = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
        return d;
    };
    btn.configuration = cfg;
    btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    btn.layer.cornerRadius = 8.0;
    btn.layer.borderWidth = 0.75;
    btn.layer.borderColor = [UIColor colorWithRed:0.25 green:0.92 blue:0.84 alpha:0.35].CGColor;
    [btn addTarget:handler action:@selector(onTapDismissKeyboard) forControlEvents:UIControlEventTouchUpInside];
    [bar addSubview:btn];

    UILayoutGuide *sg = bar.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [topLine.topAnchor constraintEqualToAnchor:bar.topAnchor],
        [topLine.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor],
        [topLine.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor],
        [topLine.heightAnchor constraintEqualToConstant:0.5],
        [btn.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-12.0],
        [btn.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        [btn.heightAnchor constraintEqualToConstant:26.0],
    ]];
    return bar;
}

void MCAttachKeyboardDismissAccessory(UITextField *textField) {
    if (!textField) return;
    textField.inputAccessoryView = MCBuildKeyboardDismissAccessoryBar(textField);
}

#pragma mark - MCGlassSurfaceView

@interface MCGlassSurfaceView ()
@property (nonatomic, strong) UIVisualEffectView *blurView;
@property (nonatomic, strong) UIView *fallbackView;
@property (nonatomic, strong) UIView *contentContainer;
@end

@implementation MCGlassSurfaceView

- (instancetype)initWithBlurStyle:(UIBlurEffectStyle)style cornerRadius:(CGFloat)radius {
    if ((self = [super initWithFrame:CGRectZero])) {
        self.clipsToBounds = YES;
        MCApplyContinuousRadius(self, radius);
        self.layer.borderWidth = 0.5;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;

        if (UIAccessibilityIsReduceTransparencyEnabled()) {
            UIView *fv = [UIView new];
            fv.translatesAutoresizingMaskIntoConstraints = NO;
            fv.backgroundColor = [UIColor colorWithRed:0.10 green:0.11 blue:0.14 alpha:0.96];
            [self addSubview:fv];
            [NSLayoutConstraint activateConstraints:@[
                [fv.topAnchor constraintEqualToAnchor:self.topAnchor],
                [fv.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
                [fv.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
                [fv.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            ]];
            _fallbackView = fv;
            _contentContainer = fv;
        } else {
            UIVisualEffectView *bv = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:style]];
            bv.translatesAutoresizingMaskIntoConstraints = NO;
            bv.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.03];
            [self addSubview:bv];
            [NSLayoutConstraint activateConstraints:@[
                [bv.topAnchor constraintEqualToAnchor:self.topAnchor],
                [bv.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
                [bv.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
                [bv.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            ]];
            _blurView = bv;
            _contentContainer = bv.contentView;
        }
    }
    return self;
}

- (void)setBorderColor:(UIColor *)color width:(CGFloat)width {
    self.layer.borderColor = color.CGColor;
    self.layer.borderWidth = width;
}

- (void)setTintBackgroundColor:(UIColor *)color {
    self.backgroundColor = color;
    if (self.fallbackView) {
        self.fallbackView.backgroundColor = color;
    }
}

@end

#pragma mark - MCGlassButton

@interface MCGlassButton ()
@property (nonatomic) MCGlassButtonStyle style;
@property (nonatomic, strong) UIVisualEffectView *blurView;
@property (nonatomic, strong) UIView *dotView;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIStackView *stack;
@property (nonatomic, strong) NSLayoutConstraint *leadingPad;
@property (nonatomic, strong) NSLayoutConstraint *trailingPad;
@property (nonatomic) BOOL kbdFocused;
@property (nonatomic, strong, nullable) UIColor *kbdFocusColor;
@end

@implementation MCGlassButton

+ (instancetype)buttonWithTitle:(NSString *)title
                     symbolName:(NSString *)symbol
                          style:(MCGlassButtonStyle)style {
    MCGlassButton *b = [[MCGlassButton alloc] initWithFrame:CGRectZero];
    [b setupWithStyle:style];
    [b setTitleText:title symbolName:symbol];
    return b;
}

- (void)setupWithStyle:(MCGlassButtonStyle)style {
    _style = style;
    _accentColor = MCDefaultAccent();
    self.clipsToBounds = NO;
    MCApplyContinuousRadius(self, 18);

    UIVisualEffectView *bv = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    bv.translatesAutoresizingMaskIntoConstraints = NO;
    bv.userInteractionEnabled = NO;
    bv.clipsToBounds = YES;
    MCApplyContinuousRadius(bv, 18);
    [self addSubview:bv];
    _blurView = bv;

    UIView *dot = [UIView new];
    dot.translatesAutoresizingMaskIntoConstraints = NO;
    dot.layer.cornerRadius = 3.5;
    dot.hidden = YES;
    [NSLayoutConstraint activateConstraints:@[
        [dot.widthAnchor constraintEqualToConstant:7],
        [dot.heightAnchor constraintEqualToConstant:7],
    ]];
    _dotView = dot;

    UIImageView *iv = [UIImageView new];
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.translatesAutoresizingMaskIntoConstraints = NO;
    [iv setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    _iconView = iv;

    UILabel *lbl = [UILabel new];
    lbl.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    lbl.lineBreakMode = NSLineBreakByTruncatingTail;
    [lbl setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [lbl setContentHuggingPriority:UILayoutPriorityDefaultHigh forAxis:UILayoutConstraintAxisHorizontal];
    _titleLabel = lbl;
    [self setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *st = [[UIStackView alloc] initWithArrangedSubviews:@[dot, iv, lbl]];
    st.axis = UILayoutConstraintAxisHorizontal;
    st.alignment = UIStackViewAlignmentCenter;
    st.spacing = 6;
    st.translatesAutoresizingMaskIntoConstraints = NO;
    st.userInteractionEnabled = NO;
    [self addSubview:st];
    _stack = st;

    _leadingPad = [st.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:13];
    _trailingPad = [self.trailingAnchor constraintEqualToAnchor:st.trailingAnchor constant:13];
    [NSLayoutConstraint activateConstraints:@[
        [bv.topAnchor constraintEqualToAnchor:self.topAnchor],
        [bv.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [bv.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [bv.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [st.topAnchor constraintEqualToAnchor:self.topAnchor constant:8],
        [self.bottomAnchor constraintEqualToAnchor:st.bottomAnchor constant:8],
        _leadingPad,
        _trailingPad,
    ]];

    [self applyAppearance];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat r = self.bounds.size.height * 0.5;
    if (r < 10.0) r = 18.0;
    MCApplyContinuousRadius(self, r);
    MCApplyContinuousRadius(self.blurView, r);
}

- (void)setAccentColor:(UIColor *)accentColor {
    _accentColor = accentColor ?: MCDefaultAccent();
    [self applyAppearance];
}

- (void)setStatusDotColor:(UIColor *)statusDotColor {
    _statusDotColor = statusDotColor;
    self.dotView.backgroundColor = statusDotColor ?: UIColor.clearColor;
    self.dotView.hidden = (statusDotColor == nil);
}

- (void)setButtonStyle:(MCGlassButtonStyle)style {
    _style = style;
    [self applyAppearance];
}

- (void)setKeyboardFocused:(BOOL)focused accentColor:(UIColor *)accent {
    self.kbdFocused = focused;
    self.kbdFocusColor = accent;
    [self applyAppearance];
    if (!self.highlighted) {
        MCAnimateSpring(0.24, 0.85, ^{
            self.transform = focused ? CGAffineTransformMakeScale(1.04, 1.04) : CGAffineTransformIdentity;
        }, nil);
    }
}

- (void)applyAppearance {
    UIColor *focusRing = (self.style == MCGlassButtonStylePrimary)
        ? UIColor.whiteColor
        : (self.kbdFocusColor ?: self.accentColor ?: MCDefaultAccent());
    if (self.style == MCGlassButtonStylePrimary) {
        self.blurView.hidden = YES;
        self.backgroundColor = self.accentColor ?: MCDefaultAccent();
        self.layer.borderWidth = self.kbdFocused ? 2.4 : 0.75;
        self.layer.borderColor = self.kbdFocused ? focusRing.CGColor : [UIColor colorWithWhite:1.0 alpha:0.52].CGColor;
        self.layer.shadowColor = (self.accentColor ?: MCDefaultAccent()).CGColor;
        self.layer.shadowOpacity = self.kbdFocused ? 0.62 : 0.42;
        self.layer.shadowRadius = self.kbdFocused ? 18.0 : 13.0;
        self.layer.shadowOffset = CGSizeMake(0, 4);
        UIColor *fg = [UIColor colorWithRed:0.02 green:0.07 blue:0.09 alpha:1.0];
        self.titleLabel.textColor = fg;
        self.iconView.tintColor = fg;
    } else if (self.style == MCGlassButtonStyleDestructive) {
        self.blurView.hidden = UIAccessibilityIsReduceTransparencyEnabled();
        self.backgroundColor = [UIColor colorWithRed:0.85 green:0.22 blue:0.24 alpha:(self.kbdFocused ? 0.34 : 0.22)];
        self.layer.borderWidth = self.kbdFocused ? 2.2 : 0.75;
        self.layer.borderColor = [UIColor colorWithRed:1.0 green:0.45 blue:0.45 alpha:(self.kbdFocused ? 0.95 : 0.45)].CGColor;
        self.layer.shadowOpacity = 0.0;
        self.titleLabel.textColor = [UIColor colorWithRed:1.0 green:0.45 blue:0.45 alpha:1.0];
        self.iconView.tintColor = [UIColor colorWithRed:1.0 green:0.45 blue:0.45 alpha:1.0];
    } else {
        BOOL reduceTrans = UIAccessibilityIsReduceTransparencyEnabled();
        self.blurView.hidden = reduceTrans;
        self.backgroundColor = reduceTrans
            ? [UIColor colorWithRed:0.15 green:0.16 blue:0.20 alpha:0.94]
            : [UIColor colorWithRed:0.06 green:0.08 blue:0.12 alpha:(self.kbdFocused ? 0.66 : 0.48)];
        self.layer.borderWidth = self.kbdFocused ? 2.2 : 0.75;
        self.layer.borderColor = self.kbdFocused ? focusRing.CGColor : [UIColor colorWithWhite:1.0 alpha:0.19].CGColor;
        self.layer.shadowColor = self.kbdFocused ? focusRing.CGColor : UIColor.blackColor.CGColor;
        self.layer.shadowOpacity = self.kbdFocused ? 0.44 : 0.28;
        self.layer.shadowRadius = self.kbdFocused ? 12.0 : 10.0;
        self.layer.shadowOffset = self.kbdFocused ? CGSizeZero : CGSizeMake(0, 4);
        self.titleLabel.textColor = [UIColor colorWithRed:0.96 green:0.97 blue:0.99 alpha:1.0];
        self.iconView.tintColor = [UIColor colorWithRed:0.96 green:0.97 blue:0.99 alpha:1.0];
    }
}

- (void)setTitleText:(NSString *)title symbolName:(NSString *)symbol {
    BOOL hasTitle = (title.length > 0);
    BOOL hasSym = (symbol.length > 0);
    self.titleLabel.text = title ?: @"";
    self.titleLabel.hidden = !hasTitle;

    if (hasSym) {
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:(hasTitle ? 13.5 : 15.0)
                                                                                           weight:UIFontWeightSemibold];
        self.iconView.image = [[UIImage systemImageNamed:symbol withConfiguration:cfg]
            imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        self.iconView.hidden = NO;
    } else {
        self.iconView.image = nil;
        self.iconView.hidden = YES;
    }

    CGFloat hPad = hasTitle ? 13.0 : 10.0;
    self.leadingPad.constant = hPad;
    self.trailingPad.constant = hPad;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    if (highlighted) {
        [UIView animateWithDuration:0.10
                              delay:0
                            options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            self.transform = CGAffineTransformMakeScale(0.95, 0.95);
            self.alpha = 0.84;
        } completion:nil];
    } else {
        MCAnimateSpring(0.32, 0.78, ^{
            self.transform = self.kbdFocused ? CGAffineTransformMakeScale(1.04, 1.04) : CGAffineTransformIdentity;
            self.alpha = 1.0;
        }, nil);
    }
}

- (void)endTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    [super endTrackingWithTouch:touch withEvent:event];
    if (touch && CGRectContainsPoint(CGRectInset(self.bounds, -12, -12), [touch locationInView:self])) {
        MCHapticImpact(UIImpactFeedbackStyleLight);
    }
}

@end

#pragma mark - MCStatusChipView

@interface MCStatusChipView ()
@property (nonatomic, strong) UIView *dotView;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *label;
@end

@implementation MCStatusChipView

- (instancetype)initWithDotColor:(UIColor *)dotColor symbolName:(NSString *)symbol text:(NSString *)text {
    if ((self = [super initWithFrame:CGRectZero])) {
        self.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.12 alpha:0.52];
        self.layer.borderWidth = 0.75;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
        self.layer.shadowColor = UIColor.blackColor.CGColor;
        self.layer.shadowOpacity = 0.24;
        self.layer.shadowRadius = 8.0;
        self.layer.shadowOffset = CGSizeMake(0, 3);
        MCApplyContinuousRadius(self, 14);

        UIView *dot = [UIView new];
        dot.translatesAutoresizingMaskIntoConstraints = NO;
        dot.layer.cornerRadius = 3.5;
        [NSLayoutConstraint activateConstraints:@[
            [dot.widthAnchor constraintEqualToConstant:7],
            [dot.heightAnchor constraintEqualToConstant:7],
        ]];
        _dotView = dot;

        UIImageView *iv = [UIImageView new];
        iv.translatesAutoresizingMaskIntoConstraints = NO;
        iv.contentMode = UIViewContentModeScaleAspectFit;
        [iv setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        _iconView = iv;

        UILabel *lbl = [UILabel new];
        lbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
        lbl.textColor = [UIColor colorWithWhite:0.93 alpha:1.0];
        lbl.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [lbl setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        _label = lbl;

        UIStackView *st = [[UIStackView alloc] initWithArrangedSubviews:@[dot, iv, lbl]];
        st.axis = UILayoutConstraintAxisHorizontal;
        st.alignment = UIStackViewAlignmentCenter;
        st.spacing = 5;
        st.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:st];
        [NSLayoutConstraint activateConstraints:@[
            [st.topAnchor constraintEqualToAnchor:self.topAnchor constant:5.0],
            [self.bottomAnchor constraintEqualToAnchor:st.bottomAnchor constant:5.0],
            [st.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:9],
            [self.trailingAnchor constraintEqualToAnchor:st.trailingAnchor constant:9],
        ]];
        [self updateWithDotColor:dotColor symbolName:symbol text:text textColor:nil];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat r = self.bounds.size.height * 0.5;
    if (r >= 10.0) {
        MCApplyContinuousRadius(self, r);
    }
}

- (void)updateWithDotColor:(UIColor *)dotColor
                symbolName:(NSString *)symbol
                      text:(NSString *)text
                 textColor:(UIColor *)textColor {
    self.dotView.backgroundColor = dotColor ?: UIColor.clearColor;
    self.dotView.hidden = (dotColor == nil);
    if (symbol.length) {
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:11 weight:UIFontWeightSemibold];
        self.iconView.image = [[UIImage systemImageNamed:symbol withConfiguration:cfg]
            imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        self.iconView.tintColor = textColor ?: [UIColor colorWithWhite:0.90 alpha:1.0];
        self.iconView.hidden = NO;
    } else {
        self.iconView.hidden = YES;
    }
    self.label.text = text ?: @"";
    if (textColor) self.label.textColor = textColor;
}

- (void)setTintedAccent:(UIColor *)accent {
    if (accent) {
        self.backgroundColor = [accent colorWithAlphaComponent:0.16];
        self.layer.borderColor = [accent colorWithAlphaComponent:0.38].CGColor;
        self.layer.borderWidth = 0.75;
    } else {
        self.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.12 alpha:0.52];
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
        self.layer.borderWidth = 0.75;
    }
}

- (void)addTapTarget:(id)target action:(SEL)action {
    self.userInteractionEnabled = YES;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:target action:action];
    [self addGestureRecognizer:tap];
}

@end

#pragma mark - MCGameCoverCardCell

@interface MCGameCoverCardCell ()
@property (nonatomic, strong) UIView *cardBox;
@property (nonatomic, strong) CAGradientLayer *iconBgLayer;
@property (nonatomic, strong) UIImageView *artworkView;
@property (nonatomic, strong) CAGradientLayer *bottomScrimLayer;
@property (nonatomic, strong) UIView *badgePill;
@property (nonatomic, strong) UIView *statusDot;
@property (nonatomic, strong) UILabel *badgeLabel;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIStackView *importStack;
@property (nonatomic, strong) UIView *importPlusCircle;
@property (nonatomic, strong) UILabel *importTitleLabel;
@property (nonatomic, strong) CAShapeLayer *importDashLayer;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *squareArtInsets;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *fullArtInsets;
@property (nonatomic) BOOL isImportCard;
@end

@implementation MCGameCoverCardCell

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = UIColor.clearColor;
        self.contentView.backgroundColor = UIColor.clearColor;
        self.clipsToBounds = NO;
        self.contentView.clipsToBounds = NO;

        UIView *box = [UIView new];
        box.translatesAutoresizingMaskIntoConstraints = NO;
        box.backgroundColor = [UIColor colorWithRed:0.07 green:0.09 blue:0.13 alpha:0.96];
        box.clipsToBounds = YES;
        MCApplyContinuousRadius(box, 14);
        box.layer.borderWidth = 0.75;
        box.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.15].CGColor;
        [self.contentView addSubview:box];
        [NSLayoutConstraint activateConstraints:@[
            [box.topAnchor constraintEqualToAnchor:self.contentView.topAnchor],
            [box.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor],
            [box.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor],
            [box.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor],
        ]];
        _cardBox = box;

        CAGradientLayer *bgGrad = [CAGradientLayer layer];
        bgGrad.colors = @[
            (id)[UIColor colorWithRed:0.09 green:0.12 blue:0.18 alpha:1.0].CGColor,
            (id)[UIColor colorWithRed:0.05 green:0.07 blue:0.11 alpha:1.0].CGColor,
        ];
        bgGrad.startPoint = CGPointMake(0.0, 0.0);
        bgGrad.endPoint = CGPointMake(1.0, 1.0);
        [box.layer addSublayer:bgGrad];
        _iconBgLayer = bgGrad;

        UIImageView *iv = [UIImageView new];
        iv.translatesAutoresizingMaskIntoConstraints = NO;
        iv.contentMode = UIViewContentModeScaleAspectFill;
        iv.clipsToBounds = YES;
        [box addSubview:iv];
        _artworkView = iv;

        _squareArtInsets = @[
            [iv.centerXAnchor constraintEqualToAnchor:box.centerXAnchor],
            [iv.centerYAnchor constraintEqualToAnchor:box.centerYAnchor constant:-14],
            [iv.widthAnchor constraintEqualToAnchor:box.widthAnchor multiplier:0.68],
            [iv.heightAnchor constraintEqualToAnchor:iv.widthAnchor],
        ];
        _fullArtInsets = @[
            [iv.topAnchor constraintEqualToAnchor:box.topAnchor],
            [iv.bottomAnchor constraintEqualToAnchor:box.bottomAnchor],
            [iv.leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
            [iv.trailingAnchor constraintEqualToAnchor:box.trailingAnchor],
        ];
        [NSLayoutConstraint activateConstraints:_fullArtInsets];

        CAGradientLayer *scrim = [CAGradientLayer layer];
        scrim.colors = @[
            (id)UIColor.clearColor.CGColor,
            (id)[UIColor colorWithRed:0.02 green:0.03 blue:0.05 alpha:0.42].CGColor,
            (id)[UIColor colorWithRed:0.02 green:0.03 blue:0.05 alpha:0.90].CGColor,
        ];
        scrim.locations = @[@0.0, @0.45, @1.0];
        [box.layer addSublayer:scrim];
        _bottomScrimLayer = scrim;

        // Compact bottom-left capsule badge (e.g. ARM64 / v1.0 / needs-sign dot)
        UIView *pill = [UIView new];
        pill.translatesAutoresizingMaskIntoConstraints = NO;
        pill.backgroundColor = [UIColor colorWithRed:0.03 green:0.05 blue:0.08 alpha:0.78];
        pill.layer.borderWidth = 0.5;
        pill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.15].CGColor;
        MCApplyContinuousRadius(pill, 8);
        [box addSubview:pill];
        _badgePill = pill;

        UIView *dot = [UIView new];
        dot.translatesAutoresizingMaskIntoConstraints = NO;
        dot.layer.cornerRadius = 3.0;
        [pill addSubview:dot];
        _statusDot = dot;

        UILabel *bLbl = [UILabel new];
        bLbl.translatesAutoresizingMaskIntoConstraints = NO;
        bLbl.font = [UIFont monospacedSystemFontOfSize:9.5 weight:UIFontWeightBold];
        bLbl.textColor = UIColor.whiteColor;
        bLbl.numberOfLines = 1;
        [pill addSubview:bLbl];
        _badgeLabel = bLbl;

        UILabel *titleLbl = [UILabel new];
        titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
        titleLbl.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightBold];
        titleLbl.textColor = UIColor.whiteColor;
        titleLbl.numberOfLines = 3;
        titleLbl.adjustsFontSizeToFitWidth = YES;
        titleLbl.minimumScaleFactor = 0.68;
        titleLbl.lineBreakMode = NSLineBreakByTruncatingTail;
        titleLbl.layer.shadowColor = UIColor.blackColor.CGColor;
        titleLbl.layer.shadowOpacity = 0.85;
        titleLbl.layer.shadowRadius = 4.0;
        titleLbl.layer.shadowOffset = CGSizeMake(0, 1);
        [box addSubview:titleLbl];
        _titleLabel = titleLbl;

        // Dashed Import Card overlay
        UIView *plusCircle = [UIView new];
        plusCircle.translatesAutoresizingMaskIntoConstraints = NO;
        plusCircle.backgroundColor = [MCDefaultAccent() colorWithAlphaComponent:0.16];
        plusCircle.layer.cornerRadius = 17.0;
        plusCircle.layer.borderWidth = 1.0;
        plusCircle.layer.borderColor = MCDefaultAccent().CGColor;
        [NSLayoutConstraint activateConstraints:@[
            [plusCircle.widthAnchor constraintEqualToConstant:34],
            [plusCircle.heightAnchor constraintEqualToConstant:34],
        ]];
        UIImageSymbolConfiguration *pCfg = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightBold];
        UIImageView *pIv = [[UIImageView alloc] initWithImage:[[UIImage systemImageNamed:@"plus" withConfiguration:pCfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
        pIv.tintColor = MCDefaultAccent();
        pIv.translatesAutoresizingMaskIntoConstraints = NO;
        [plusCircle addSubview:pIv];
        [NSLayoutConstraint activateConstraints:@[
            [pIv.centerXAnchor constraintEqualToAnchor:plusCircle.centerXAnchor],
            [pIv.centerYAnchor constraintEqualToAnchor:plusCircle.centerYAnchor],
        ]];
        _importPlusCircle = plusCircle;

        UILabel *impLbl = [UILabel new];
        impLbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
        impLbl.textColor = [UIColor colorWithWhite:0.90 alpha:0.90];
        impLbl.textAlignment = NSTextAlignmentCenter;
        _importTitleLabel = impLbl;

        UIStackView *impSt = [[UIStackView alloc] initWithArrangedSubviews:@[plusCircle, impLbl]];
        impSt.axis = UILayoutConstraintAxisVertical;
        impSt.alignment = UIStackViewAlignmentCenter;
        impSt.spacing = 8;
        impSt.translatesAutoresizingMaskIntoConstraints = NO;
        impSt.hidden = YES;
        [box addSubview:impSt];
        _importStack = impSt;

        CAShapeLayer *dash = [CAShapeLayer layer];
        dash.fillColor = UIColor.clearColor.CGColor;
        dash.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;
        dash.lineWidth = 1.25;
        dash.lineDashPattern = @[@5, @4];
        dash.hidden = YES;
        [box.layer addSublayer:dash];
        _importDashLayer = dash;

        [NSLayoutConstraint activateConstraints:@[
            [dot.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:6],
            [dot.centerYAnchor constraintEqualToAnchor:pill.centerYAnchor],
            [dot.widthAnchor constraintEqualToConstant:6],
            [dot.heightAnchor constraintEqualToConstant:6],

            [bLbl.topAnchor constraintEqualToAnchor:pill.topAnchor constant:2.5],
            [bLbl.bottomAnchor constraintEqualToAnchor:pill.bottomAnchor constant:-2.5],
            [bLbl.leadingAnchor constraintEqualToAnchor:dot.trailingAnchor constant:4],
            [bLbl.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-7],

            [pill.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:7],
            [pill.bottomAnchor constraintEqualToAnchor:box.bottomAnchor constant:-7],
            [pill.trailingAnchor constraintLessThanOrEqualToAnchor:box.trailingAnchor constant:-7],

            [titleLbl.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:6],
            [titleLbl.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-6],
            [titleLbl.bottomAnchor constraintEqualToAnchor:pill.topAnchor constant:-4],

            [impSt.centerXAnchor constraintEqualToAnchor:box.centerXAnchor],
            [impSt.centerYAnchor constraintEqualToAnchor:box.centerYAnchor],
            [impSt.leadingAnchor constraintGreaterThanOrEqualToAnchor:box.leadingAnchor constant:6],
            [impSt.trailingAnchor constraintLessThanOrEqualToAnchor:box.trailingAnchor constant:-6],
        ]];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.cardBox.bounds;
    self.iconBgLayer.frame = b;
    CGFloat scrimH = round(b.size.height * 0.48);
    self.bottomScrimLayer.frame = CGRectMake(0, b.size.height - scrimH, b.size.width, scrimH);
    if (!self.importDashLayer.hidden) {
        CGRect inset = CGRectInset(b, 1.0, 1.0);
        self.importDashLayer.frame = b;
        self.importDashLayer.path = [UIBezierPath bezierPathWithRoundedRect:inset cornerRadius:14.0].CGPath;
    }
}

- (void)configureWithTitle:(NSString *)title
                  subtitle:(NSString *)subtitle
                   artwork:(UIImage *)artwork
               isWideCover:(BOOL)isWideCover
               needsResign:(BOOL)needsResign
               accentColor:(UIColor *)accent
                   focused:(BOOL)focused {
    [self configureWithTitle:title
                   badgeText:subtitle
                     artwork:artwork
                 isWideCover:isWideCover
             isPortraitCover:NO
                 needsResign:needsResign
                 accentColor:accent
                     focused:focused];
}

- (void)configureWithTitle:(NSString *)title
                 badgeText:(NSString *)badgeText
                   artwork:(UIImage *)artwork
               isWideCover:(BOOL)isWideCover
           isPortraitCover:(BOOL)isPortraitCover
               needsResign:(BOOL)needsResign
               accentColor:(UIColor *)accent
                   focused:(BOOL)focused {
    self.isImportCard = NO;
    self.importStack.hidden = YES;
    self.importDashLayer.hidden = YES;
    self.artworkView.hidden = NO;
    self.artworkView.image = artwork;
    self.badgePill.hidden = NO;
    self.bottomScrimLayer.hidden = NO;
    self.cardBox.backgroundColor = [UIColor colorWithRed:0.07 green:0.09 blue:0.13 alpha:0.96];

    BOOL fullBleed = isPortraitCover || isWideCover;
    if (fullBleed) {
        self.iconBgLayer.hidden = YES;
        [NSLayoutConstraint deactivateConstraints:self.squareArtInsets];
        [NSLayoutConstraint activateConstraints:self.fullArtInsets];
        self.artworkView.contentMode = UIViewContentModeScaleAspectFill;
        MCApplyContinuousRadius(self.artworkView, 0);
    } else {
        self.iconBgLayer.hidden = NO;
        [NSLayoutConstraint deactivateConstraints:self.fullArtInsets];
        [NSLayoutConstraint activateConstraints:self.squareArtInsets];
        self.artworkView.contentMode = UIViewContentModeScaleAspectFit;
        MCApplyContinuousRadius(self.artworkView, 14);
    }

    self.titleLabel.text = title ?: @"Untitled";
    self.titleLabel.font = [UIFont systemFontOfSize:(self.compactGridMode ? 11.5 : 10.5) weight:UIFontWeightBold];
    self.titleLabel.hidden = fullBleed && !self.compactGridMode;

    NSString *tag = badgeText.length ? badgeText : (needsResign ? MCLoc(@"待签", @"Sign") : @"ARM64");
    self.badgeLabel.text = tag;
    self.statusDot.backgroundColor = needsResign ? [UIColor systemOrangeColor] : [UIColor colorWithRed:0.22 green:0.90 blue:0.72 alpha:1.0];

    [self setCardFocused:focused accentColor:accent animated:NO];
}

- (void)configureAsImportCardWithFocused:(BOOL)focused {
    self.isImportCard = YES;
    self.artworkView.image = nil;
    self.artworkView.hidden = YES;
    self.iconBgLayer.hidden = YES;
    self.bottomScrimLayer.hidden = YES;
    self.badgePill.hidden = YES;
    self.titleLabel.hidden = YES;
    self.importStack.hidden = NO;
    self.importDashLayer.hidden = NO;
    self.cardBox.backgroundColor = [UIColor colorWithRed:0.08 green:0.11 blue:0.15 alpha:0.52];
    self.importTitleLabel.text = MCLoc(@"导入游戏", @"Import");
    [self setNeedsLayout];

    [self setCardFocused:focused accentColor:MCDefaultAccent() animated:NO];
}

- (void)setCardFocused:(BOOL)focused accentColor:(UIColor *)accent animated:(BOOL)animated {
    UIColor *glow = accent ?: MCDefaultAccent();
    void (^apply)(void) = ^{
        CGFloat restScale = self.compactGridMode ? 1.0 : 0.96;
        CGFloat focusScale = self.compactGridMode ? 1.03 : 1.05;
        CGFloat s = focused ? focusScale : restScale;
        self.cardBox.transform = CGAffineTransformMakeScale(s, s);
        self.cardBox.alpha = focused ? 1.0 : (self.compactGridMode ? 0.90 : 0.80);
        if (self.isImportCard) {
            self.cardBox.layer.borderWidth = focused ? 2.0 : 0.0;
            self.cardBox.layer.borderColor = focused ? glow.CGColor : UIColor.clearColor.CGColor;
            self.importDashLayer.hidden = focused;
            self.importPlusCircle.backgroundColor = [glow colorWithAlphaComponent:0.18];
            self.importPlusCircle.layer.borderColor = glow.CGColor;
        } else {
            self.cardBox.layer.borderWidth = focused ? 2.0 : 0.75;
            self.cardBox.layer.borderColor = focused ? glow.CGColor : [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
        }
        self.contentView.layer.shadowColor = glow.CGColor;
        self.contentView.layer.shadowOpacity = focused ? 0.56 : 0.0;
        self.contentView.layer.shadowRadius = focused ? 18.0 : 0.0;
        self.contentView.layer.shadowOffset = CGSizeMake(0, 8);
    };
    if (animated) {
        MCAnimateSpring(0.26, 0.82, apply, nil);
    } else {
        apply();
    }
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    if (highlighted) {
        [UIView animateWithDuration:0.09
                              delay:0
                            options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            self.contentView.transform = CGAffineTransformMakeScale(0.95, 0.95);
        } completion:nil];
    } else {
        MCAnimateSpring(0.28, 0.80, ^{
            self.contentView.transform = CGAffineTransformIdentity;
        }, nil);
    }
}

@end

#pragma mark - MCActionMenuItem & MCActionMenuViewController

@implementation MCActionMenuItem
+ (instancetype)itemWithTitle:(NSString *)title
                     subtitle:(NSString *)subtitle
                   symbolName:(NSString *)symbol
                  destructive:(BOOL)destructive
                      handler:(void (^)(void))handler {
    MCActionMenuItem *it = [MCActionMenuItem new];
    it.title = title;
    it.subtitle = subtitle;
    it.symbolName = symbol;
    it.destructive = destructive;
    it.handler = handler;
    return it;
}

+ (instancetype)itemWithTitle:(NSString *)title
                     subtitle:(NSString *)subtitle
                  destructive:(BOOL)destructive
                      handler:(void (^)(void))handler {
    return [self itemWithTitle:title subtitle:subtitle symbolName:nil destructive:destructive handler:handler];
}
@end

@interface MCActionMenuViewController ()
@property (nonatomic, strong) UILabel *headerTitleLabel;
@property (nonatomic, strong) UILabel *headerSubLabel;
@end

@implementation MCActionMenuViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.controllerUserInteractionEnabled = NO;
    self.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.10 alpha:1.0];

    if (!UIAccessibilityIsReduceTransparencyEnabled()) {
        UIVisualEffectView *bgBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
        bgBlur.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:bgBlur];
        [NSLayoutConstraint activateConstraints:@[
            [bgBlur.topAnchor constraintEqualToAnchor:self.view.topAnchor],
            [bgBlur.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
            [bgBlur.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
            [bgBlur.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        ]];
    }

    UILabel *tLbl = [UILabel new];
    tLbl.translatesAutoresizingMaskIntoConstraints = NO;
    tLbl.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
    tLbl.textColor = UIColor.whiteColor;
    tLbl.text = self.menuTitle ?: MCLoc(@"操作菜单", @"Actions");
    [self.view addSubview:tLbl];
    self.headerTitleLabel = tLbl;

    MCGlassButton *closeBtn = [MCGlassButton buttonWithTitle:nil symbolName:@"xmark" style:MCGlassButtonStyleGlass];
    closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [closeBtn addTarget:self action:@selector(closeMenu) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:closeBtn];

    UILabel *sLbl = [UILabel new];
    sLbl.translatesAutoresizingMaskIntoConstraints = NO;
    sLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    sLbl.textColor = [UIColor colorWithWhite:0.70 alpha:1.0];
    sLbl.numberOfLines = 2;
    sLbl.text = self.menuSubtitle ?: MCLoc(@"使用触控或手柄 ↑↓ 选择，A 确认，B 返回", @"Tap or use D-Pad ↑↓, A to confirm, B to close");
    [self.view addSubview:sLbl];
    self.headerSubLabel = sLbl;

    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    tv.backgroundColor = UIColor.clearColor;
    tv.separatorStyle = UITableViewCellSeparatorStyleNone;
    tv.dataSource = self;
    tv.delegate = self;
    [self.view addSubview:tv];
    self.tableView = tv;

    UILayoutGuide *sg = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [tLbl.topAnchor constraintEqualToAnchor:sg.topAnchor constant:20],
        [tLbl.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:22],
        [tLbl.trailingAnchor constraintLessThanOrEqualToAnchor:closeBtn.leadingAnchor constant:-12],
        [closeBtn.centerYAnchor constraintEqualToAnchor:tLbl.centerYAnchor],
        [closeBtn.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-20],
        [sLbl.topAnchor constraintEqualToAnchor:tLbl.bottomAnchor constant:6],
        [sLbl.leadingAnchor constraintEqualToAnchor:tLbl.leadingAnchor],
        [sLbl.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-22],
        [tv.topAnchor constraintEqualToAnchor:sLbl.bottomAnchor constant:10],
        [tv.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor],
        [tv.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor],
        [tv.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor],
    ]];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [[MCGamepadNavigator shared] pushTarget:self];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[MCGamepadNavigator shared] popTarget:self];
}

- (void)closeMenu {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)handleGamepadAction:(MCGamepadAction)action {
    if (!self.items.count) {
        if (action == MCGamepadActionBack || action == MCGamepadActionMenu) [self closeMenu];
        return;
    }
    if (action == MCGamepadActionUp) {
        if (self.selectedIndex > 0) {
            self.selectedIndex -= 1;
            MCHapticSelection();
            [self.tableView reloadData];
            [self.tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:self.selectedIndex]
                                  atScrollPosition:UITableViewScrollPositionNone animated:YES];
        }
    } else if (action == MCGamepadActionDown) {
        if (self.selectedIndex + 1 < (NSInteger)self.items.count) {
            self.selectedIndex += 1;
            MCHapticSelection();
            [self.tableView reloadData];
            [self.tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:self.selectedIndex]
                                  atScrollPosition:UITableViewScrollPositionNone animated:YES];
        }
    } else if (action == MCGamepadActionConfirm) {
        [self triggerIndex:self.selectedIndex];
    } else if (action == MCGamepadActionBack || action == MCGamepadActionMenu) {
        [self closeMenu];
    }
}

- (NSDictionary *)debugGamepadFocusSnapshot {
    NSString *lbl = (self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)self.items.count)
        ? (self.items[(NSUInteger)self.selectedIndex].title ?: @"") : @"";
    BOOL vis = YES;
    if (self.items.count > 0 && self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)self.items.count) {
        [self.tableView layoutIfNeeded];
        CGRect r = [self.tableView rectForSection:self.selectedIndex];
        CGRect vp = CGRectMake(0, self.tableView.contentOffset.y, self.tableView.bounds.size.width, self.tableView.bounds.size.height);
        if (vp.size.height > 10.0) {
            vis = CGRectContainsRect(CGRectInset(vp, -2.0, -4.0), r) || CGRectIntersectsRect(vp, r);
        }
    }
    return @{
        @"screen": @"action_menu",
        @"menu_title": self.menuTitle ?: @"",
        @"focused_row": @(self.selectedIndex),
        @"items_count": @(self.items.count),
        @"focused_label": lbl,
        @"is_visible_in_scroll": @(vis),
    };
}

- (void)triggerIndex:(NSInteger)idx {
    if (idx < 0 || idx >= (NSInteger)self.items.count) return;
    MCHapticImpact(UIImpactFeedbackStyleLight);
    MCActionMenuItem *it = self.items[(NSUInteger)idx];
    [self dismissViewControllerAnimated:YES completion:^{
        if (it.handler) it.handler();
    }];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return (NSInteger)self.items.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return 1;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    (void)tableView;
    return section == 0 ? 6 : 4;
}

- (CGFloat)tableView:(UITableView *)tableView heightForFooterInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return 4;
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return [UIView new];
}

- (UIView *)tableView:(UITableView *)tableView viewForFooterInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return [UIView new];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"m"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"m"];
    }
    MCActionMenuItem *it = self.items[(NSUInteger)indexPath.section];
    BOOL focused = (indexPath.section == self.selectedIndex);

    cell.textLabel.text = it.title;
    cell.textLabel.font = [UIFont systemFontOfSize:16 weight:focused ? UIFontWeightSemibold : UIFontWeightMedium];
    cell.textLabel.textColor = it.destructive ? [UIColor systemRedColor] : UIColor.whiteColor;
    cell.detailTextLabel.text = it.subtitle;
    cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
    cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    cell.detailTextLabel.numberOfLines = 2;

    if (it.symbolName.length) {
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightMedium];
        cell.imageView.image = [[UIImage systemImageNamed:it.symbolName withConfiguration:cfg]
            imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        cell.imageView.tintColor = it.destructive ? [UIColor systemRedColor] : MCDefaultAccent();
    } else {
        cell.imageView.image = nil;
    }

    cell.backgroundColor = focused
        ? [UIColor colorWithRed:0.12 green:0.25 blue:0.28 alpha:0.95]
        : [UIColor colorWithWhite:1.0 alpha:0.08];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    MCApplyContinuousRadius(cell, 16);
    cell.layer.borderWidth = focused ? 1.5 : 0.5;
    cell.layer.borderColor = focused ? MCDefaultAccent().CGColor : [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    self.selectedIndex = indexPath.section;
    [self triggerIndex:indexPath.section];
}

@end

#pragma mark - S2Arm-Style Atomic Focus Engine (MCFocusRow)

typedef NS_ENUM(NSInteger, MCFocusRowKind) {
    MCFocusRowKindButtons = 0,
    MCFocusRowKindSegment,
    MCFocusRowKindSwitch,
};

@interface MCFocusRow : NSObject
@property (nonatomic, copy) NSString *itemId;
@property (nonatomic) MCFocusRowKind kind;
@property (nonatomic, weak, nullable) MCGlassSurfaceView *parentCard;
@property (nonatomic, strong) NSArray<MCGlassButton *> *buttons;
@property (nonatomic, weak, nullable) UISegmentedControl *segment;
@property (nonatomic, weak, nullable) UISwitch *toggleSwitch;
@property (nonatomic) BOOL isFirstInCard;
@property (nonatomic, copy, nullable) NSInteger (^defaultSubIndexBlock)(void);
@end

@implementation MCFocusRow
+ (instancetype)buttonsRowWithId:(NSString *)itemId
                            card:(nullable UIView *)card
                         buttons:(NSArray<MCGlassButton *> *)buttons
                     firstInCard:(BOOL)first
                      defaultSub:(nullable NSInteger (^)(void))defBlock {
    MCFocusRow *r = [MCFocusRow new];
    r.itemId = itemId;
    r.kind = MCFocusRowKindButtons;
    r.parentCard = [card isKindOfClass:MCGlassSurfaceView.class] ? (MCGlassSurfaceView *)card : nil;
    r.buttons = buttons ?: @[];
    r.isFirstInCard = first;
    r.defaultSubIndexBlock = defBlock;
    return r;
}

+ (instancetype)segmentRowWithId:(NSString *)itemId
                            card:(nullable UIView *)card
                         segment:(UISegmentedControl *)seg
                     firstInCard:(BOOL)first {
    MCFocusRow *r = [MCFocusRow new];
    r.itemId = itemId;
    r.kind = MCFocusRowKindSegment;
    r.parentCard = [card isKindOfClass:MCGlassSurfaceView.class] ? (MCGlassSurfaceView *)card : nil;
    r.segment = seg;
    r.buttons = @[];
    r.isFirstInCard = first;
    return r;
}

+ (instancetype)switchRowWithId:(NSString *)itemId
                           card:(nullable UIView *)card
                         toggle:(UISwitch *)sw
                    firstInCard:(BOOL)first {
    MCFocusRow *r = [MCFocusRow new];
    r.itemId = itemId;
    r.kind = MCFocusRowKindSwitch;
    r.parentCard = [card isKindOfClass:MCGlassSurfaceView.class] ? (MCGlassSurfaceView *)card : nil;
    r.toggleSwitch = sw;
    r.buttons = @[];
    r.isFirstInCard = first;
    return r;
}
@end

static BOOL MCViewIsVisibleInsideRoot(UIView * _Nullable v, UIView * _Nullable root) {
    if (!v) return NO;
    UIView *cur = v;
    while (cur && cur != root) {
        if (cur.hidden || cur.alpha < 0.01) return NO;
        cur = cur.superview;
    }
    return (root == nil) || (cur == root);
}

static NSArray<MCGlassButton *> *MCFocusRowActiveButtons(MCFocusRow *row, UIView * _Nullable root) {
    if (!row || row.kind != MCFocusRowKindButtons) return @[];
    NSMutableArray<MCGlassButton *> *out = [NSMutableArray new];
    for (MCGlassButton *b in row.buttons) {
        if (b.enabled && MCViewIsVisibleInsideRoot(b, root)) {
            [out addObject:b];
        }
    }
    return out;
}

static BOOL MCFocusRowIsAvailable(MCFocusRow *row, UIView * _Nullable root) {
    if (!row) return NO;
    if (row.kind == MCFocusRowKindButtons) {
        return MCFocusRowActiveButtons(row, root).count > 0;
    } else if (row.kind == MCFocusRowKindSegment) {
        return row.segment != nil && row.segment.enabled && row.segment.numberOfSegments > 0 &&
               MCViewIsVisibleInsideRoot(row.segment, root);
    } else {
        return row.toggleSwitch != nil && row.toggleSwitch.enabled &&
               MCViewIsVisibleInsideRoot(row.toggleSwitch, root);
    }
}

static UIView * _Nullable MCFocusRowPrimaryView(MCFocusRow *row, NSInteger subIndex, UIView * _Nullable root) {
    if (!row) return nil;
    if (row.kind == MCFocusRowKindButtons) {
        NSArray<MCGlassButton *> *btns = MCFocusRowActiveButtons(row, root);
        if (!btns.count) return nil;
        NSInteger idx = MAX(0, MIN((NSInteger)btns.count - 1, subIndex));
        return btns[(NSUInteger)idx];
    } else if (row.kind == MCFocusRowKindSegment) {
        return row.segment;
    } else {
        return row.toggleSwitch;
    }
}

static void MCApplyFocusAppearanceToRows(NSArray<MCFocusRow *> *allRows,
                                         MCFocusRow * _Nullable activeRow,
                                         NSInteger subIndex,
                                         UIView * _Nullable root,
                                         BOOL hasHW,
                                         UIColor *accent) {
    UIColor *idleBorder = [UIColor colorWithWhite:1.0 alpha:0.15];
    for (MCFocusRow *r in allRows) {
        if (r.parentCard) {
            [r.parentCard setBorderColor:idleBorder width:0.65];
        }
        for (MCGlassButton *b in r.buttons) {
            [b setKeyboardFocused:NO accentColor:accent];
        }
        if (r.segment) {
            r.segment.layer.borderWidth = 0.0;
            r.segment.layer.shadowOpacity = 0.0;
        }
        if (r.toggleSwitch) {
            r.toggleSwitch.layer.borderWidth = 0.0;
            r.toggleSwitch.layer.shadowOpacity = 0.0;
        }
    }
    if (!hasHW || !activeRow) return;

    if (activeRow.parentCard) {
        [activeRow.parentCard setBorderColor:[accent colorWithAlphaComponent:0.52] width:1.25];
    }
    if (activeRow.kind == MCFocusRowKindButtons) {
        NSArray<MCGlassButton *> *btns = MCFocusRowActiveButtons(activeRow, root);
        if (btns.count) {
            NSInteger idx = MAX(0, MIN((NSInteger)btns.count - 1, subIndex));
            [btns[(NSUInteger)idx] setKeyboardFocused:YES accentColor:accent];
        }
    } else if (activeRow.kind == MCFocusRowKindSegment && activeRow.segment) {
        UISegmentedControl *seg = activeRow.segment;
        MCApplyContinuousRadius(seg, 9.0);
        seg.layer.masksToBounds = NO;
        seg.layer.borderWidth = 2.2;
        seg.layer.borderColor = accent.CGColor;
        seg.layer.shadowColor = accent.CGColor;
        seg.layer.shadowOpacity = 0.45;
        seg.layer.shadowRadius = 10.0;
        seg.layer.shadowOffset = CGSizeZero;
    } else if (activeRow.kind == MCFocusRowKindSwitch && activeRow.toggleSwitch) {
        UISwitch *sw = activeRow.toggleSwitch;
        MCApplyContinuousRadius(sw, 16.0);
        sw.layer.masksToBounds = NO;
        sw.layer.borderWidth = 2.2;
        sw.layer.borderColor = accent.CGColor;
        sw.layer.shadowColor = accent.CGColor;
        sw.layer.shadowOpacity = 0.50;
        sw.layer.shadowRadius = 10.0;
        sw.layer.shadowOffset = CGSizeZero;
    }
}

static void MCScrollFocusedRowToVisible(UIScrollView * _Nullable scrollView,
                                        MCFocusRow * _Nullable activeRow,
                                        NSInteger subIndex,
                                        BOOL isFirstRowOnPage,
                                        BOOL animated) {
    if (!scrollView || !activeRow) return;
    [scrollView.superview layoutIfNeeded];
    [scrollView layoutIfNeeded];

    CGFloat viewH = scrollView.bounds.size.height;
    CGFloat contentH = scrollView.contentSize.height;
    if (viewH < 20.0 || contentH <= viewH + 1.0) {
        if (scrollView.contentOffset.y != 0.0) {
            scrollView.contentOffset = CGPointZero;
        }
        return;
    }

    UIView *focusView = MCFocusRowPrimaryView(activeRow, subIndex, scrollView);
    if (!focusView) return;

    CGRect focusRect = [focusView convertRect:focusView.bounds toView:scrollView];
    CGRect targetRect = focusRect;
    if (activeRow.isFirstInCard && activeRow.parentCard) {
        CGRect cardRect = [activeRow.parentCard convertRect:activeRow.parentCard.bounds toView:scrollView];
        if ((CGRectGetMaxY(focusRect) - CGRectGetMinY(cardRect) + 40.0) <= viewH) {
            targetRect.size.height = CGRectGetMaxY(focusRect) - CGRectGetMinY(cardRect);
            targetRect.origin.y = CGRectGetMinY(cardRect);
        }
    }

    const CGFloat pad = 22.0;
    CGFloat minVisibleY = scrollView.contentOffset.y;
    CGFloat maxVisibleY = minVisibleY + viewH;
    CGFloat desiredY = minVisibleY;

    if (isFirstRowOnPage && (CGRectGetMaxY(focusRect) + pad) <= viewH) {
        desiredY = 0.0;
    } else if ((CGRectGetMinY(targetRect) - pad) < minVisibleY) {
        desiredY = CGRectGetMinY(targetRect) - pad;
    } else if ((CGRectGetMaxY(targetRect) + pad) > maxVisibleY) {
        desiredY = CGRectGetMaxY(targetRect) + pad - viewH;
    }

    CGFloat maxOffset = MAX(0.0, contentH - viewH);
    desiredY = MAX(0.0, MIN(maxOffset, round(desiredY)));
    if (fabs(desiredY - scrollView.contentOffset.y) < 0.5) return;

    if (animated && !UIAccessibilityIsReduceMotionEnabled()) {
        [UIView animateWithDuration:0.18
                              delay:0
                            options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            scrollView.contentOffset = CGPointMake(0.0, desiredY);
        } completion:nil];
    } else {
        scrollView.contentOffset = CGPointMake(0.0, desiredY);
    }
}

static NSDictionary *MCBuildFocusSnapshot(NSString *screen,
                                          NSInteger activeTab,
                                          NSArray<MCFocusRow *> *availRows,
                                          NSInteger focusedRow,
                                          NSInteger focusedSubIndex,
                                          UIScrollView * _Nullable scrollView) {
    [scrollView.superview layoutIfNeeded];
    [scrollView layoutIfNeeded];
    MCFocusRow *cur = (focusedRow >= 0 && focusedRow < (NSInteger)availRows.count)
        ? availRows[(NSUInteger)focusedRow] : nil;
    UIView *fv = cur ? MCFocusRowPrimaryView(cur, focusedSubIndex, scrollView) : nil;
    NSString *lbl = @"";
    if ([fv isKindOfClass:MCGlassButton.class]) {
        UILabel *tl = [fv valueForKey:@"titleLabel"];
        lbl = [tl isKindOfClass:UILabel.class] ? (tl.text ?: @"") : @"";
    } else if ([fv isKindOfClass:UISegmentedControl.class]) {
        UISegmentedControl *seg = (UISegmentedControl *)fv;
        NSInteger si = seg.selectedSegmentIndex;
        lbl = (si >= 0 && si < (NSInteger)seg.numberOfSegments) ? ([seg titleForSegmentAtIndex:(NSUInteger)si] ?: @"") : @"";
    } else if ([fv isKindOfClass:UISwitch.class]) {
        lbl = ((UISwitch *)fv).isOn ? @"ON" : @"OFF";
    }
    CGRect fRect = (fv && scrollView) ? [fv convertRect:fv.bounds toView:scrollView] : CGRectZero;
    CGFloat offY = scrollView ? scrollView.contentOffset.y : 0.0;
    CGFloat vpH = scrollView ? scrollView.bounds.size.height : 0.0;
    CGFloat ctH = scrollView ? scrollView.contentSize.height : 0.0;
    BOOL visible = YES;
    if (fv && scrollView && vpH > 10.0) {
        visible = (CGRectGetMinY(fRect) >= offY - 2.0) && (CGRectGetMaxY(fRect) <= offY + vpH + 2.0);
    }
    return @{
        @"screen": screen ?: @"",
        @"active_tab": @(activeTab),
        @"focused_row": @(focusedRow),
        @"focused_sub_index": @(focusedSubIndex),
        @"available_rows_count": @(availRows.count),
        @"focused_id": cur ? (cur.itemId ?: @"") : @"",
        @"focused_label": lbl,
        @"scroll_offset_y": @(offY),
        @"scroll_viewport_h": @(vpH),
        @"scroll_content_h": @(ctH),
        @"focused_rect_y": @(fRect.origin.y),
        @"focused_rect_h": @(fRect.size.height),
        @"is_visible_in_scroll": @(visible),
    };
}

#pragma mark - MCGraphicsSettingsViewController

@interface MCGraphicsSettingsViewController ()
@property (nonatomic, strong) UIView *dimScrimView;
@property (nonatomic, strong) UIView *sheetShadowHost;
@property (nonatomic, strong) MCGlassSurfaceView *sheetContainer;
@property (nonatomic, strong) NSLayoutConstraint *sheetWidthConstraint;
@property (nonatomic, strong) UISegmentedControl *tabSeg;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) MCGlassButton *recApplyButton;
@property (nonatomic, strong) UILabel *previewTitleLabel;
@property (nonatomic, strong) UILabel *previewDetailLabel;
@property (nonatomic, strong) UILabel *deviceRecTitleLabel;
@property (nonatomic, strong) UILabel *deviceRecDescLabel;
@property (nonatomic, strong) NSArray<MCGlassButton *> *presetButtons;
@property (nonatomic, strong) UISegmentedControl *upscaleSeg;
@property (nonatomic, strong) UILabel *upscaleStatusLabel;
@property (nonatomic, strong) UISegmentedControl *sharpnessSeg;
@property (nonatomic, strong) UISwitch *temporalPassthroughSwitch;
@property (nonatomic, strong) UILabel *temporalStatusLabel;
@property (nonatomic, strong) UISegmentedControl *frameCapSeg;
@property (nonatomic, strong) UILabel *frameCapDescLabel;
@property (nonatomic, strong) UISegmentedControl *frameGenSeg;
@property (nonatomic, strong) UILabel *frameGenDescLabel;
@property (nonatomic, strong) UISegmentedControl *autoHdrSeg;
@property (nonatomic, strong) UILabel *hdrAlgoDescLabel;
@property (nonatomic, strong) UILabel *hdrStatusLabel;
@property (nonatomic, strong) UISegmentedControl *debandSeg;
@property (nonatomic, strong) UILabel *debandDescLabel;
@property (nonatomic, strong) UISegmentedControl *extMirrorSeg;
@property (nonatomic, strong) UILabel *extMirrorStatusLabel;
@property (nonatomic, strong) MCGlassButton *openMirrorWindowBtn;
@property (nonatomic, strong) UISegmentedControl *spatialAudioSeg;
@property (nonatomic, strong) UILabel *spatialAudioDescLabel;
@property (nonatomic, strong) UISwitch *headTrackingSwitch;
@property (nonatomic, strong) UILabel *headTrackingDescLabel;
@property (nonatomic, strong) UISwitch *gamepadControlSwitch;
@property (nonatomic, strong) UISwitch *autoHideVPadSwitch;
@property (nonatomic, strong) UISegmentedControl *gamepadWorkModeSeg;
@property (nonatomic, strong) UISwitch *ns2BleSwitch;
@property (nonatomic, strong) UILabel *ns2StatusLabel;
@property (nonatomic, strong) MCGlassButton *ns2ScanBtn;
@property (nonatomic, strong) MCGlassButton *ns2BondBtn;
@property (nonatomic, strong) UISegmentedControl *ns2GripSeg;
@property (nonatomic, strong) UISegmentedControl *ns2MouseSeg;
@property (nonatomic, strong) UISegmentedControl *ns2AbxySeg;
@property (nonatomic, strong) UISwitch *perfHudSwitch;
@property (nonatomic, strong) UISegmentedControl *hudHotkeySeg;
@property (nonatomic, strong) UISegmentedControl *vpadLayoutSeg;
@property (nonatomic, strong) UILabel *vpadProfileStatusLabel;
@property (nonatomic, strong) MCGlassButton *vpadResetGlobalBtn;
@property (nonatomic, strong) MCGlassButton *vpadManageOverridesBtn;
@property (nonatomic, strong) UISegmentedControl *hapticsModeSeg;
@property (nonatomic, strong) UILabel *hapticsHwLabel;
@property (nonatomic, strong) UILabel *hapticsDescLabel;
@property (nonatomic, strong) UISegmentedControl *hapticsStrengthSeg;
@property (nonatomic, strong) UISegmentedControl *languageSeg;
@property (nonatomic, strong) UISegmentedControl *updateChannelSeg;
@property (nonatomic, strong) UILabel *updateStatusLabel;
@property (nonatomic, strong) MCGlassButton *updateCheckBtn;
@property (nonatomic, strong) MCGlassButton *updateOpenBtn;
@property (nonatomic, copy) NSString *cachedUpdateURL;
@property (nonatomic, strong) NSMutableArray<MCFocusRow *> *bbFocusRows;
@property (nonatomic) BBMachBoxProfile bbProfile;
@property (nonatomic, strong) UILabel *bbSummaryLabel;
@property (nonatomic, strong) UILabel *bbWgLabel;
@property (nonatomic, strong) UILabel *bbVersionLabel;
@property (nonatomic, strong) UILabel *bbHapHwLabel;
@property (nonatomic, strong) UILabel *bbNs2Label;
@property (nonatomic, strong) UILabel *bbBackupStatusLabel;
@property (nonatomic, strong) UILabel *bbMbscStatusLabel;
@property (nonatomic, strong) UILabel *bbPresetHintLabel;
@property (nonatomic, strong) UISegmentedControl *bbCpuSeg;
@property (nonatomic, strong) UISegmentedControl *bbPresetSeg;
@property (nonatomic, strong) UISegmentedControl *bbCasSeg;
@property (nonatomic, strong) UISegmentedControl *bbHdrSeg;
@property (nonatomic, strong) UISegmentedControl *bbFpsSeg;
@property (nonatomic, strong) UISegmentedControl *bbAudioSeg;
@property (nonatomic, strong) UISegmentedControl *bbAspectSeg;
@property (nonatomic, strong) UISegmentedControl *bbHapSeg;
@property (nonatomic, strong) UISegmentedControl *bbHapStrengthSeg;
@property (nonatomic, strong) UISegmentedControl *bbLodSeg;
@property (nonatomic, strong) UISwitch *bbFiSwitch;
@property (nonatomic, strong) UISwitch *bbTouchSwitch;
@property (nonatomic, strong) UISwitch *bbAutoHideVPadSwitch;
@property (nonatomic, strong) UISwitch *bbSwapOxSwitch;
@property (nonatomic, strong) NSMutableArray<UISwitch *> *bbFxSwitches;
@property (nonatomic, strong) NSArray<UIView *> *tabPages;
@property (nonatomic, strong) NSArray<NSArray<MCFocusRow *> *> *tabFocusItems;
@property (nonatomic) NSInteger activeTab;
@property (nonatomic) NSInteger focusedRow;
@property (nonatomic) NSInteger focusedSubIndex;
@property (nonatomic) NSInteger selectedPresetIndex;
@end

@implementation MCGraphicsSettingsViewController

+ (NSArray<NSString *> *)upscaleKeys { return @[@"auto", @"off", @"quality", @"balanced", @"performance"]; }
+ (NSArray<NSString *> *)sharpnessKeys { return @[@"off", @"medium", @"high"]; }
+ (NSArray<NSString *> *)frameCapKeys { return @[@"auto", @"30", @"60", @"80", @"120"]; }
+ (NSArray<NSString *> *)frameGenKeys { return @[@"off", @"2x"]; }
+ (NSArray<NSString *> *)autoHdrKeys { return @[@"off", @"nhdr", @"pumbo", @"bt2446a"]; }
+ (NSArray<NSString *> *)debandKeys { return @[@"off", @"low", @"medium"]; }
+ (NSArray<NSString *> *)extMirrorKeys { return @[@"off", @"mirror", @"tv_only"]; }
+ (NSArray<NSString *> *)spatialAudioKeys { return @[@"auto", @"native", @"off"]; }
+ (NSArray<NSString *> *)vpadKeys { return @[@"xbox", @"ps", @"ns"]; }
+ (NSArray<NSString *> *)hapticsModeKeys { return @[@"auto", @"native", @"audio", @"off"]; }
+ (NSArray<NSString *> *)hapticsStrengthKeys { return @[@"low", @"medium", @"high"]; }
+ (NSArray<NSString *> *)hudHotkeyKeys { return @[@"l3r3", @"rb", @"lbrb", @"home", @"off"]; }
+ (NSArray<NSString *> *)langKeys { return @[@"auto", @"zh", @"en"]; }

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (UIColor *)effectiveAccent {
    return self.accentColor ?: MCDefaultAccent();
}

- (UIView *)wrapGlassRow:(UIView *)inner {
    MCGlassSurfaceView *box = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemUltraThinMaterialDark
                                                               cornerRadius:16];
    [box setTintBackgroundColor:[UIColor colorWithWhite:1.0 alpha:0.05]];
    [box setBorderColor:[UIColor colorWithWhite:1.0 alpha:0.12] width:0.75];
    inner.translatesAutoresizingMaskIntoConstraints = NO;
    [box.contentContainer addSubview:inner];
    [NSLayoutConstraint activateConstraints:@[
        [inner.topAnchor constraintEqualToAnchor:box.contentContainer.topAnchor constant:11],
        [inner.bottomAnchor constraintEqualToAnchor:box.contentContainer.bottomAnchor constant:-11],
        [inner.leadingAnchor constraintEqualToAnchor:box.contentContainer.leadingAnchor constant:13],
        [inner.trailingAnchor constraintEqualToAnchor:box.contentContainer.trailingAnchor constant:-13],
    ]];
    return box;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.controllerUserInteractionEnabled = NO;
    self.preferredContentSize = CGSizeMake(480, 680);
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(refreshFocusHighlight)
                                               name:MCInputDeviceStateDidChangeNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onDisplaySnapshotChanged:)
                                               name:@"SHIMDisplaySnapshotDidChangeNotification"
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onDisplaySnapshotChanged:)
                                               name:@"SHIMAudioTelemetryDidChangeNotification"
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onDisplaySnapshotChanged:)
                                               name:@"SHIMHapticsTelemetryDidChangeNotification"
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onDisplaySnapshotChanged:)
                                               name:MCControllerHapticsDidChangeNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onNS2StatusChanged:)
                                               name:@"ShimNS2StatusDidChangeNotification"
                                             object:nil];
    self.view.backgroundColor = UIColor.clearColor;

    UIView *scrim = [UIView new];
    scrim.translatesAutoresizingMaskIntoConstraints = NO;
    scrim.backgroundColor = [UIColor colorWithRed:0.02 green:0.03 blue:0.05 alpha:0.46];
    UITapGestureRecognizer *dismissTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(closeModal)];
    [scrim addGestureRecognizer:dismissTap];
    [self.view addSubview:scrim];
    self.dimScrimView = scrim;

    UIView *shadowHost = [UIView new];
    shadowHost.translatesAutoresizingMaskIntoConstraints = NO;
    shadowHost.backgroundColor = UIColor.clearColor;
    shadowHost.layer.shadowColor = UIColor.blackColor.CGColor;
    shadowHost.layer.shadowOpacity = 0.62;
    shadowHost.layer.shadowRadius = 28.0;
    shadowHost.layer.shadowOffset = CGSizeMake(0, 14);
    [self.view addSubview:shadowHost];
    self.sheetShadowHost = shadowHost;

    MCGlassSurfaceView *sheet = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemChromeMaterialDark
                                                                 cornerRadius:26];
    sheet.translatesAutoresizingMaskIntoConstraints = NO;
    [sheet setTintBackgroundColor:[UIColor colorWithRed:0.06 green:0.08 blue:0.13 alpha:0.64]];
    [sheet setBorderColor:[UIColor colorWithWhite:1.0 alpha:0.22] width:1.0];
    [shadowHost addSubview:sheet];
    self.sheetContainer = sheet;

    [NSLayoutConstraint activateConstraints:@[
        [scrim.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [scrim.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [scrim.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scrim.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],

        [sheet.topAnchor constraintEqualToAnchor:shadowHost.topAnchor],
        [sheet.bottomAnchor constraintEqualToAnchor:shadowHost.bottomAnchor],
        [sheet.leadingAnchor constraintEqualToAnchor:shadowHost.leadingAnchor],
        [sheet.trailingAnchor constraintEqualToAnchor:shadowHost.trailingAnchor],
    ]];

    UIView *sc = sheet.contentContainer;

    UILabel *hdrTitle = [UILabel new];
    hdrTitle.translatesAutoresizingMaskIntoConstraints = NO;
    hdrTitle.text = MCLoc(@"MachBox 控制中心", @"MachBox Control Center");
    hdrTitle.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    hdrTitle.textColor = UIColor.whiteColor;
    [sc addSubview:hdrTitle];

    MCGlassButton *doneBtn = [MCGlassButton buttonWithTitle:MCLoc(@"完成", @"Done") symbolName:@"checkmark" style:MCGlassButtonStylePrimary];
    doneBtn.accentColor = [self effectiveAccent];
    doneBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [doneBtn addTarget:self action:@selector(closeModal) forControlEvents:UIControlEventTouchUpInside];
    [sc addSubview:doneBtn];

    UISegmentedControl *tSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"画质帧率", @"Graphics"),
        MCLoc(@"显示音频", @"Display"),
        MCLoc(@"震动系统", @"System"),
        MCLoc(@"🩸 血源与补丁", @"🩸 Bloodborne"),
    ]];
    tSeg.translatesAutoresizingMaskIntoConstraints = NO;
    tSeg.selectedSegmentTintColor = [self effectiveAccent];
    [tSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [tSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    tSeg.selectedSegmentIndex = 0;
    [tSeg addTarget:self action:@selector(tabChanged:) forControlEvents:UIControlEventValueChanged];
    [sc addSubview:tSeg];
    self.tabSeg = tSeg;

    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    [sc addSubview:scroll];
    self.scrollView = scroll;

    UIStackView *stack = [UIStackView new];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10;
    [scroll addSubview:stack];

    UILayoutGuide *sg = self.view.safeAreaLayoutGuide;
    self.sheetWidthConstraint = [shadowHost.widthAnchor constraintEqualToConstant:440.0];
    self.sheetWidthConstraint.priority = 999;
    hdrTitle.adjustsFontSizeToFitWidth = YES;
    hdrTitle.minimumScaleFactor = 0.78;
    [NSLayoutConstraint activateConstraints:@[
        [shadowHost.topAnchor constraintEqualToAnchor:sg.topAnchor constant:10],
        [shadowHost.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor constant:-10],
        [shadowHost.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-14],
        [shadowHost.leadingAnchor constraintGreaterThanOrEqualToAnchor:sg.leadingAnchor constant:14],
        self.sheetWidthConstraint,

        [hdrTitle.topAnchor constraintEqualToAnchor:sc.topAnchor constant:16],
        [hdrTitle.leadingAnchor constraintEqualToAnchor:sc.leadingAnchor constant:18],
        [hdrTitle.trailingAnchor constraintLessThanOrEqualToAnchor:doneBtn.leadingAnchor constant:-10],
        [doneBtn.centerYAnchor constraintEqualToAnchor:hdrTitle.centerYAnchor],
        [doneBtn.trailingAnchor constraintEqualToAnchor:sc.trailingAnchor constant:-18],
        [tSeg.topAnchor constraintEqualToAnchor:hdrTitle.bottomAnchor constant:10],
        [tSeg.leadingAnchor constraintEqualToAnchor:sc.leadingAnchor constant:18],
        [tSeg.trailingAnchor constraintEqualToAnchor:sc.trailingAnchor constant:-18],
        [scroll.topAnchor constraintEqualToAnchor:tSeg.bottomAnchor constant:8],
        [scroll.leadingAnchor constraintEqualToAnchor:sc.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:sc.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:sc.bottomAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:4],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-16],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:18],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-18],
    ]];

    UILabel *pTop = [UILabel new];
    pTop.font = [UIFont monospacedSystemFontOfSize:13.0 weight:UIFontWeightBold];
    pTop.textColor = [self effectiveAccent];
    pTop.numberOfLines = 0;
    self.previewTitleLabel = pTop;

    UILabel *pSub = [UILabel new];
    pSub.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    pSub.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    pSub.numberOfLines = 0;
    self.previewDetailLabel = pSub;

    UIStackView *prevStack = [[UIStackView alloc] initWithArrangedSubviews:@[pTop, pSub]];
    prevStack.axis = UILayoutConstraintAxisVertical;
    prevStack.spacing = 4;
    UIView *previewBox = [self wrapGlassRow:prevStack];
    [stack addArrangedSubview:previewBox];

    UIStackView *page0 = [UIStackView new];
    page0.axis = UILayoutConstraintAxisVertical;
    page0.spacing = 12;
    UIStackView *page1 = [UIStackView new];
    page1.axis = UILayoutConstraintAxisVertical;
    page1.spacing = 12;
    page1.hidden = YES;
    UIStackView *page2 = [UIStackView new];
    page2.axis = UILayoutConstraintAxisVertical;
    page2.spacing = 12;
    page2.hidden = YES;
    UIStackView *page3 = [UIStackView new];
    page3.axis = UILayoutConstraintAxisVertical;
    page3.spacing = 12;
    page3.hidden = YES;
    page3.accessibilityIdentifier = @"mc_bloodborne_settings_page";
    [stack addArrangedSubview:page0];
    [stack addArrangedSubview:page1];
    [stack addArrangedSubview:page2];
    [stack addArrangedSubview:page3];
    self.tabPages = @[page0, page1, page2, page3];

    self.bbFxSwitches = [NSMutableArray array];
    self.bbFocusRows = [NSMutableArray array];
    BBMachBoxLoadProfile(self.bbDataDir ?: @"", self.bbHighMemoryAvailable, &_bbProfile);
    [self buildBloodbornePageIntoStack:page3];

    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSDictionary *initHT = ShimGetAutoHDRTelemetry() ?: @{};

    // === TAB 0: 画质与超分 ===
    UILabel *recTitle = [UILabel new];
    recTitle.text = MCLoc(@"本机设备画像与推荐方案", @"Device Profile & Recommendation");
    recTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    recTitle.textColor = UIColor.whiteColor;
    recTitle.adjustsFontSizeToFitWidth = YES;
    recTitle.minimumScaleFactor = 0.80;
    self.deviceRecTitleLabel = recTitle;

    UILabel *recDesc = [UILabel new];
    recDesc.font = [UIFont systemFontOfSize:12];
    recDesc.textColor = [UIColor colorWithWhite:0.76 alpha:1.0];
    recDesc.numberOfLines = 0;
    self.deviceRecDescLabel = recDesc;

    MCGlassButton *recApplyBtn = [MCGlassButton buttonWithTitle:MCLoc(@"一键应用本机推荐", @"Apply Device Recommendation")
                                                     symbolName:@"wand.and.stars"
                                                          style:MCGlassButtonStylePrimary];
    recApplyBtn.accentColor = [self effectiveAccent];
    [recApplyBtn addTarget:self action:@selector(applyDeviceRecommendation) forControlEvents:UIControlEventTouchUpInside];
    self.recApplyButton = recApplyBtn;

    NSArray<NSDictionary *> *presets = @[
        @{@"t": MCLoc(@"原生 120", @"Native 120"), @"s": @"sparkles"},
        @{@"t": MCLoc(@"锁60插120", @"60→120 FG"), @"s": @"bolt.fill"},
        @{@"t": MCLoc(@"锁30插60", @"30→60 FG"), @"s": @"leaf.fill"},
        @{@"t": MCLoc(@"超分+120", @"Scale+120"), @"s": @"wand.and.rays"},
    ];
    NSMutableArray<MCGlassButton *> *pBtns = [NSMutableArray new];
    UIStackView *pBtnRow = [UIStackView new];
    pBtnRow.axis = UILayoutConstraintAxisHorizontal;
    pBtnRow.distribution = UIStackViewDistributionFillEqually;
    pBtnRow.spacing = 8;
    for (NSInteger i = 0; i < (NSInteger)presets.count; i++) {
        MCGlassButton *b = [MCGlassButton buttonWithTitle:presets[(NSUInteger)i][@"t"]
                                               symbolName:presets[(NSUInteger)i][@"s"]
                                                    style:MCGlassButtonStyleGlass];
        b.accentColor = [self effectiveAccent];
        b.tag = i;
        [b addTarget:self action:@selector(presetTapped:) forControlEvents:UIControlEventTouchUpInside];
        [pBtnRow addArrangedSubview:b];
        [pBtns addObject:b];
    }
    self.presetButtons = pBtns;

    UIStackView *preWrap = [[UIStackView alloc] initWithArrangedSubviews:@[recTitle, recDesc, recApplyBtn, pBtnRow]];
    preWrap.axis = UILayoutConstraintAxisVertical;
    preWrap.spacing = 8;
    UIView *preRow = [self wrapGlassRow:preWrap];
    [page0 addArrangedSubview:preRow];

    UILabel *uTitle = [UILabel new];
    uTitle.text = MCLoc(@"空间超分倍率 (MetalFX Spatial)", @"Spatial Upscaling (MetalFX Spatial)");
    uTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    uTitle.textColor = UIColor.whiteColor;
    UISegmentedControl *uSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"智能推荐", @"Auto"),
        MCLoc(@"原生", @"Native"),
        MCLoc(@"质量 75%", @"Qual 75%"),
        MCLoc(@"平衡 67%", @"Bal 67%"),
        MCLoc(@"性能 50%", @"Perf 50%"),
    ]];
    uSeg.selectedSegmentTintColor = [self effectiveAccent];
    [uSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [uSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    NSString *curU = ([ud objectForKey:@"MCUpscaleMode"] != nil) ? [ud stringForKey:@"MCUpscaleMode"] : @"auto";
    NSUInteger uIdx = [[self.class upscaleKeys] indexOfObject:curU.lowercaseString];
    uSeg.selectedSegmentIndex = (uIdx != NSNotFound) ? (NSInteger)uIdx : 0;
    [uSeg addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.upscaleSeg = uSeg;
    UILabel *uDesc = [UILabel new];
    uDesc.font = [UIFont systemFontOfSize:12];
    uDesc.textColor = [UIColor colorWithWhite:0.74 alpha:1.0];
    uDesc.numberOfLines = 0;
    self.upscaleStatusLabel = uDesc;
    UIStackView *uStack = [[UIStackView alloc] initWithArrangedSubviews:@[uTitle, uSeg, uDesc]];
    uStack.axis = UILayoutConstraintAxisVertical;
    uStack.spacing = 7;
    UIView *uRow = [self wrapGlassRow:uStack];
    [page0 addArrangedSubview:uRow];

    // Global Frame Cap (placed directly on Graphics & FPS tab so any upscale × cap × FG combo is one tap away)
    UILabel *cTitle = [UILabel new];
    cTitle.text = MCLoc(@"全局锁帧 (VSync / 芯片算力感知)", @"Global Frame Cap (VSync / SoC-Aware)");
    cTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    cTitle.textColor = UIColor.whiteColor;
    UISegmentedControl *cSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"自动", @"Auto"),
        @"30",
        @"60",
        @"80",
        @"120",
    ]];
    cSeg.selectedSegmentTintColor = [self effectiveAccent];
    [cSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [cSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    NSString *curCRaw = [NSUserDefaults.standardUserDefaults stringForKey:@"MCFrameCap"];
    NSString *curC = curCRaw ? ([curCRaw isEqualToString:@"0"] ? @"120" : curCRaw.lowercaseString) : @"auto";
    NSUInteger cIdx = [[self.class frameCapKeys] indexOfObject:curC];
    cSeg.selectedSegmentIndex = (cIdx != NSNotFound) ? (NSInteger)cIdx : 0;
    [cSeg addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.frameCapSeg = cSeg;
    UILabel *cDesc = [UILabel new];
    cDesc.text = MCLoc(@"默认 60 FPS 控温护航；若局内连续监测 GPU/CPU 宽松，顶部会轻提示一键升至 80 / 120 FPS（ProMotion 240Hz 原生均匀档位）。",
                       @"Defaults to 60 FPS for thermal stability; suggests a one-tap 80 / 120 FPS ProMotion boost in-game when GPU headroom is plentiful.");
    cDesc.font = [UIFont systemFontOfSize:12];
    cDesc.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    cDesc.numberOfLines = 0;
    self.frameCapDescLabel = cDesc;
    UIStackView *cStack = [[UIStackView alloc] initWithArrangedSubviews:@[cTitle, cSeg, cDesc]];
    cStack.axis = UILayoutConstraintAxisVertical;
    cStack.spacing = 7;
    UIView *cRow = [self wrapGlassRow:cStack];
    [page0 addArrangedSubview:cRow];

    // Optical-Flow Frame Gen
    UILabel *fTitle = [UILabel new];
    fTitle.text = MCLoc(@"全局插帧 (Metal 光流 2× · 可自由叠加超分)", @"2× Frame Generation (Combines Freely w/ Upscale)");
    fTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    fTitle.textColor = UIColor.whiteColor;
    fTitle.adjustsFontSizeToFitWidth = YES;
    fTitle.minimumScaleFactor = 0.85;
    UISegmentedControl *fSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"关闭", @"Off"),
        MCLoc(@"开启 2×", @"On 2×"),
    ]];
    fSeg.selectedSegmentTintColor = [self effectiveAccent];
    [fSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [fSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    NSString *curF = [NSUserDefaults.standardUserDefaults stringForKey:@"MCFrameGenMode"] ?: @"off";
    NSUInteger fIdx = [[self.class frameGenKeys] indexOfObject:curF.lowercaseString];
    fSeg.selectedSegmentIndex = (fIdx != NSNotFound) ? (NSInteger)fIdx : 0;
    [fSeg addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.frameGenSeg = fSeg;
    UILabel *fDesc = [UILabel new];
    fDesc.text = MCLoc(@"可与任意超分档位自由组合（如 67% 超分 + 锁 30/60 + 2× 插帧）；基于相邻帧光流合成中间帧，繁忙时仅跳过合成帧。",
                       @"Combines freely with any upscale tier; synthesizes mid-frames via optical flow and drops cleanly under heavy load.");
    fDesc.font = [UIFont systemFontOfSize:12];
    fDesc.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    fDesc.numberOfLines = 0;
    self.frameGenDescLabel = fDesc;
    UIStackView *fStack = [[UIStackView alloc] initWithArrangedSubviews:@[fTitle, fSeg, fDesc]];
    fStack.axis = UILayoutConstraintAxisVertical;
    fStack.spacing = 7;
    UIView *fRow = [self wrapGlassRow:fStack];
    [page0 addArrangedSubview:fRow];

    UILabel *shTitle = [UILabel new];
    shTitle.text = MCLoc(@"AMD RCAS 自适应锐化 (配合超分/原生提锐)", @"AMD RCAS Adaptive Sharpening (Denoised)");
    shTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    shTitle.textColor = UIColor.whiteColor;
    UISegmentedControl *shSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"关闭", @"Off"),
        MCLoc(@"适中 (仅超分)", @"Med (Scaled)"),
        MCLoc(@"清晰 (全局)", @"High (Global)"),
    ]];
    shSeg.selectedSegmentTintColor = [self effectiveAccent];
    [shSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [shSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    NSString *curSh = ([ud objectForKey:@"MCSharpnessMode"] != nil) ? [ud stringForKey:@"MCSharpnessMode"] : @"medium";
    NSUInteger shIdx = [[self.class sharpnessKeys] indexOfObject:curSh.lowercaseString];
    shSeg.selectedSegmentIndex = (shIdx != NSNotFound) ? (NSInteger)shIdx : 1;
    [shSeg addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.sharpnessSeg = shSeg;
    UILabel *shDesc = [UILabel new];
    shDesc.text = MCLoc(@"移植 AMD FidelityFX RCAS 对比自适应锐化，有效消除 MetalFX 偏软感并抑制白边振铃与低对比噪点；选「清晰」时在原生分辨率也会轻度提锐。",
                        @"AMD FidelityFX RCAS with denoiser & low-contrast gate. Eliminates MetalFX softness without amplifying dark-area noise; High also lightly sharpens native output.");
    shDesc.font = [UIFont systemFontOfSize:12];
    shDesc.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    shDesc.numberOfLines = 0;
    UIStackView *shStack = [[UIStackView alloc] initWithArrangedSubviews:@[shTitle, shSeg, shDesc]];
    shStack.axis = UILayoutConstraintAxisVertical;
    shStack.spacing = 7;
    UIView *shRow = [self wrapGlassRow:shStack];
    [page0 addArrangedSubview:shRow];

    UILabel *tmpTitle = [UILabel new];
    tmpTitle.text = MCLoc(@"优先透传原生 MetalFX 时间超分", @"Prefer Native MetalFX Temporal Upscaling");
    tmpTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    tmpTitle.textColor = UIColor.whiteColor;
    UISwitch *tmpSwitch = [UISwitch new];
    tmpSwitch.on = ([ud objectForKey:@"MCNativeMetalFXPassthrough"] != nil) ? [ud boolForKey:@"MCNativeMetalFXPassthrough"] : YES;
    tmpSwitch.onTintColor = [self effectiveAccent];
    [tmpSwitch addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.temporalPassthroughSwitch = tmpSwitch;
    UIStackView *tmpTop = [[UIStackView alloc] initWithArrangedSubviews:@[tmpTitle, tmpSwitch]];
    tmpTop.axis = UILayoutConstraintAxisHorizontal;
    tmpTop.alignment = UIStackViewAlignmentCenter;
    UILabel *tmpDesc = [UILabel new];
    tmpDesc.font = [UIFont systemFontOfSize:12];
    tmpDesc.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    tmpDesc.numberOfLines = 0;
    self.temporalStatusLabel = tmpDesc;
    UIStackView *tmpStack = [[UIStackView alloc] initWithArrangedSubviews:@[tmpTop, tmpDesc]];
    tmpStack.axis = UILayoutConstraintAxisVertical;
    tmpStack.spacing = 7;
    UIView *tmpRow = [self wrapGlassRow:tmpStack];
    [page0 addArrangedSubview:tmpRow];

    // === TAB 1: HDR 与显示 ===
    UILabel *hTitle = [UILabel new];
    hTitle.text = MCLoc(@"自动 HDR 算法 (三模式开源逆色调映射)", @"Auto HDR (Inverse Tone-Mapping)");
    hTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    hTitle.textColor = UIColor.whiteColor;
    UISegmentedControl *hSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"关闭", @"Off"),
        MCLoc(@"NHDR 原味", @"NHDR Pure"),
        MCLoc(@"Pumbo 均衡", @"Pumbo Bal"),
        MCLoc(@"BT.2446A 鲜明", @"BT.2446A Vivid"),
    ]];
    hSeg.selectedSegmentTintColor = [self effectiveAccent];
    [hSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [hSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    NSString *curH = ([ud objectForKey:@"MCAutoHDRMode"] != nil) ? [ud stringForKey:@"MCAutoHDRMode"] : (initHT[@"rec_auto_hdr"] ?: @"pumbo");
    NSString *hLow = curH.lowercaseString;
    if ([hLow isEqualToString:@"soft"]) hLow = @"nhdr";
    else if ([hLow isEqualToString:@"standard"] || [hLow isEqualToString:@"on"] || [hLow isEqualToString:@"1"]) hLow = @"pumbo";
    else if ([hLow isEqualToString:@"vivid"]) hLow = @"bt2446a";
    NSUInteger hIdx = [[self.class autoHdrKeys] indexOfObject:hLow];
    hSeg.selectedSegmentIndex = (hIdx != NSNotFound) ? (NSInteger)hIdx : 2;
    [hSeg addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.autoHdrSeg = hSeg;
    UILabel *hAlgoDesc = [UILabel new];
    hAlgoDesc.font = [UIFont systemFontOfSize:12];
    hAlgoDesc.textColor = [UIColor colorWithRed:0.68 green:0.92 blue:0.88 alpha:1.0];
    hAlgoDesc.numberOfLines = 0;
    self.hdrAlgoDescLabel = hAlgoDesc;
    UILabel *hDesc = [UILabel new];
    hDesc.font = [UIFont systemFontOfSize:12];
    hDesc.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    hDesc.numberOfLines = 0;
    self.hdrStatusLabel = hDesc;
    UIStackView *hStack = [[UIStackView alloc] initWithArrangedSubviews:@[hTitle, hSeg, hAlgoDesc, hDesc]];
    hStack.axis = UILayoutConstraintAxisVertical;
    hStack.spacing = 7;
    UIView *hRow = [self wrapGlassRow:hStack];
    [page1 addArrangedSubview:hRow];

    UILabel *dbTitle = [UILabel new];
    dbTitle.text = MCLoc(@"去色带 (Auto HDR 暗场防断层)", @"Debanding (Anti-Banding for Auto HDR)");
    dbTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    dbTitle.textColor = UIColor.whiteColor;
    UISegmentedControl *dbSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"关闭", @"Off"),
        MCLoc(@"低 (推荐)", @"Low (Rec)"),
        MCLoc(@"中", @"Medium"),
    ]];
    dbSeg.selectedSegmentTintColor = [self effectiveAccent];
    [dbSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [dbSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    NSString *curDb = ([ud objectForKey:@"MCDebandMode"] != nil) ? [ud stringForKey:@"MCDebandMode"] : MCDefaultExperimentalModeForKey(@"MCDebandMode");
    NSString *dbLow = curDb.lowercaseString;
    if ([dbLow isEqualToString:@"med"] || [dbLow isEqualToString:@"high"]) dbLow = @"medium";
    NSUInteger dbIdx = [[self.class debandKeys] indexOfObject:dbLow];
    dbSeg.selectedSegmentIndex = (dbIdx != NSNotFound) ? (NSInteger)dbIdx : 1;
    [dbSeg addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.debandSeg = dbSeg;
    UILabel *dbDesc = [UILabel new];
    dbDesc.font = [UIFont systemFontOfSize:12];
    dbDesc.textColor = [UIColor colorWithWhite:0.75 alpha:1.0];
    dbDesc.numberOfLines = 0;
    self.debandDescLabel = dbDesc;
    UIStackView *dbStack = [[UIStackView alloc] initWithArrangedSubviews:@[dbTitle, dbSeg, dbDesc]];
    dbStack.axis = UILayoutConstraintAxisVertical;
    dbStack.spacing = 7;
    UIView *dbRow = [self wrapGlassRow:dbStack];
    [page1 addArrangedSubview:dbRow];

    UILabel *mTitle = [UILabel new];
    mTitle.text = MCLoc(@"外接显示与电视主机模式", @"External Display & TV Dock");
    mTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    mTitle.textColor = UIColor.whiteColor;
    UISegmentedControl *mSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"关闭", @"Off"),
        MCLoc(@"镜像外屏", @"Mirror"),
        MCLoc(@"电视独占", @"TV-Only"),
    ]];
    mSeg.selectedSegmentTintColor = [self effectiveAccent];
    [mSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [mSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    NSString *curM = ([ud objectForKey:@"MCExternalMirrorMode"] != nil) ? [ud stringForKey:@"MCExternalMirrorMode"] : @"tv_only";
    NSString *mLow = curM.lowercaseString;
    if ([mLow isEqualToString:@"on"] || [mLow isEqualToString:@"1"]) mLow = @"mirror";
    NSUInteger mIdx = [[self.class extMirrorKeys] indexOfObject:mLow];
    mSeg.selectedSegmentIndex = (mIdx != NSNotFound) ? (NSInteger)mIdx : 2;
    [mSeg addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.extMirrorSeg = mSeg;
    MCGlassButton *mirBtn = [MCGlassButton buttonWithTitle:MCLoc(@"打开外屏显示窗口", @"Open External Display")
                                                symbolName:@"tv.and.mediabox"
                                                     style:MCGlassButtonStyleGlass];
    mirBtn.accentColor = [self effectiveAccent];
    mirBtn.hidden = !UIApplication.sharedApplication.supportsMultipleScenes;
    [mirBtn addTarget:self action:@selector(openMirrorWindowTapped) forControlEvents:UIControlEventTouchUpInside];
    self.openMirrorWindowBtn = mirBtn;
    UILabel *mDesc = [UILabel new];
    mDesc.font = [UIFont systemFontOfSize:12];
    mDesc.textColor = [UIColor colorWithWhite:0.74 alpha:1.0];
    mDesc.numberOfLines = 0;
    self.extMirrorStatusLabel = mDesc;
    UIStackView *mStack = [[UIStackView alloc] initWithArrangedSubviews:@[mTitle, mSeg, mirBtn, mDesc]];
    mStack.axis = UILayoutConstraintAxisVertical;
    mStack.spacing = 7;
    UIView *mRow = [self wrapGlassRow:mStack];
    [page1 addArrangedSubview:mRow];

    UILabel *saTitle = [UILabel new];
    saTitle.text = MCLoc(@"自适应空间音频 (虚拟 7.1 / HDMI LPCM)", @"Spatial Audio & 7.1 (Adaptive Pipeline)");
    saTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    saTitle.textColor = UIColor.whiteColor;
    UISegmentedControl *saSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"自动 (推荐)", @"Auto (Rec)"),
        MCLoc(@"仅原生", @"Native Only"),
        MCLoc(@"关闭 (2.0)", @"Off (2.0)"),
    ]];
    saSeg.selectedSegmentTintColor = [self effectiveAccent];
    [saSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [saSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    NSString *curSA = ([ud objectForKey:@"MCSpatialAudioMode"] != nil) ? [ud stringForKey:@"MCSpatialAudioMode"] : MCDefaultExperimentalModeForKey(@"MCSpatialAudioMode");
    NSString *saLow = curSA.lowercaseString;
    if ([saLow isEqualToString:@"native_only"]) saLow = @"native";
    NSUInteger saIdx = [[self.class spatialAudioKeys] indexOfObject:saLow];
    saSeg.selectedSegmentIndex = (saIdx != NSNotFound) ? (NSInteger)saIdx : 0;
    [saSeg addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.spatialAudioSeg = saSeg;
    UILabel *saDesc = [UILabel new];
    saDesc.font = [UIFont systemFontOfSize:12];
    saDesc.textColor = [UIColor colorWithWhite:0.75 alpha:1.0];
    saDesc.numberOfLines = 0;
    self.spatialAudioDescLabel = saDesc;
    UIStackView *saStack = [[UIStackView alloc] initWithArrangedSubviews:@[saTitle, saSeg, saDesc]];
    saStack.axis = UILayoutConstraintAxisVertical;
    saStack.spacing = 7;
    UIView *saRow = [self wrapGlassRow:saStack];
    [page1 addArrangedSubview:saRow];

    UILabel *htTitle = [UILabel new];
    htTitle.text = MCLoc(@"AirPods 头部追踪 (Head Tracking)", @"AirPods Head Tracking");
    htTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    htTitle.textColor = UIColor.whiteColor;
    UISwitch *htSw = [UISwitch new];
    htSw.on = ([ud objectForKey:@"MCHeadTrackingEnabled"] != nil) ? [ud boolForKey:@"MCHeadTrackingEnabled"] : NO;
    htSw.onTintColor = [self effectiveAccent];
    [htSw addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.headTrackingSwitch = htSw;
    UIStackView *htTop = [[UIStackView alloc] initWithArrangedSubviews:@[htTitle, htSw]];
    htTop.axis = UILayoutConstraintAxisHorizontal;
    htTop.alignment = UIStackViewAlignmentCenter;
    UILabel *htDesc = [UILabel new];
    htDesc.font = [UIFont systemFontOfSize:12];
    htDesc.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    htDesc.numberOfLines = 0;
    self.headTrackingDescLabel = htDesc;
    UIStackView *htStack = [[UIStackView alloc] initWithArrangedSubviews:@[htTop, htDesc]];
    htStack.axis = UILayoutConstraintAxisVertical;
    htStack.spacing = 7;
    UIView *htRow = [self wrapGlassRow:htStack];
    [page1 addArrangedSubview:htRow];

    // === TAB 2: 震动与系统 ===
    // Unified Controller Mode (ARM + x86 XInput+DInput / KBM)
    UILabel *gpTitle = [UILabel new];
    gpTitle.text = MCLoc(@"手柄控制模式 (物理手柄 / 虚拟手柄)", @"Gamepad Control Mode (Physical & Virtual)");
    gpTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    gpTitle.textColor = UIColor.whiteColor;
    gpTitle.numberOfLines = 0;
    UISwitch *gpSw = [UISwitch new];
    gpSw.on = [MCGamepadBus shared].isControlEnabled;
    gpSw.onTintColor = [self effectiveAccent];
    [gpSw addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.gamepadControlSwitch = gpSw;
    UIStackView *gpTop = [[UIStackView alloc] initWithArrangedSubviews:@[gpTitle, gpSw]];
    gpTop.axis = UILayoutConstraintAxisHorizontal;
    gpTop.alignment = UIStackViewAlignmentCenter;
    gpTop.spacing = 8;

    UILabel *autoHideTitle = [UILabel new];
    autoHideTitle.text = MCLoc(@"连上手柄自动隐藏虚拟按键", @"Auto-Hide Virtual Pad With Controller");
    autoHideTitle.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightMedium];
    autoHideTitle.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    autoHideTitle.numberOfLines = 0;
    UISwitch *autoHideSw = [UISwitch new];
    autoHideSw.on = MCAutoHideVirtualPadEnabled();
    autoHideSw.onTintColor = [self effectiveAccent];
    autoHideSw.accessibilityIdentifier = @"settings_auto_hide_vpad";
    [autoHideSw addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.autoHideVPadSwitch = autoHideSw;
    UIStackView *autoHideRow = [[UIStackView alloc] initWithArrangedSubviews:@[autoHideTitle, autoHideSw]];
    autoHideRow.axis = UILayoutConstraintAxisHorizontal;
    autoHideRow.alignment = UIStackViewAlignmentCenter;
    autoHideRow.spacing = 8;

    UISegmentedControl *gpModeSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"原生手柄 (XInput+DInput)", @"Native (XInput+DInput)"),
        MCLoc(@"手柄映射键鼠", @"Map to KBM"),
    ]];
    gpModeSeg.selectedSegmentTintColor = [self effectiveAccent];
    [gpModeSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [gpModeSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    gpModeSeg.selectedSegmentIndex = ([MCGamepadBus shared].workMode == MCGamepadWorkModeKBM) ? 1 : 0;
    [gpModeSeg addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.gamepadWorkModeSeg = gpModeSeg;

    UILabel *gpDesc = [UILabel new];
    gpDesc.text = MCLoc(@"支持初代 Joy-Con 单/双握、DualSense、Xbox、Pro 及 Switch 2 BLE；游戏内悬浮 HUD 胶囊可随时热切换模式，并与本页双向同步。",
                        @"Supports Joy-Con (single/paired), DualSense, Xbox, Pro, and Switch 2 BLE; also hot-switchable inside the in-game HUD capsule.");
    gpDesc.font = [UIFont systemFontOfSize:11.5];
    gpDesc.textColor = [UIColor colorWithWhite:0.70 alpha:1.0];
    gpDesc.numberOfLines = 0;
    UIStackView *gpStack = [[UIStackView alloc] initWithArrangedSubviews:@[gpTop, autoHideRow, gpModeSeg, gpDesc]];
    gpStack.axis = UILayoutConstraintAxisVertical;
    gpStack.spacing = 7;
    UIView *gpRow = [self wrapGlassRow:gpStack];
    [page2 addArrangedSubview:gpRow];

    // Switch 2 Controller Direct BLE (Joy-Con 2 / Pro 2)
    UILabel *ns2Title = [UILabel new];
    ns2Title.text = MCLoc(@"Switch 2 手柄直连 (Joy-Con 2 / Pro 2 BLE)", @"Switch 2 Controller BLE (Joy-Con 2 / Pro 2)");
    ns2Title.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    ns2Title.textColor = UIColor.whiteColor;
    ns2Title.numberOfLines = 0;
    UISwitch *ns2Sw = [UISwitch new];
    ns2Sw.on = ShimNS2IsEnabled();
    ns2Sw.onTintColor = [self effectiveAccent];
    [ns2Sw addTarget:self action:@selector(ns2SwitchChanged:) forControlEvents:UIControlEventValueChanged];
    self.ns2BleSwitch = ns2Sw;
    UIStackView *ns2Top = [[UIStackView alloc] initWithArrangedSubviews:@[ns2Title, ns2Sw]];
    ns2Top.axis = UILayoutConstraintAxisHorizontal;
    ns2Top.alignment = UIStackViewAlignmentCenter;
    ns2Top.spacing = 8;

    UILabel *ns2Status = [UILabel new];
    ns2Status.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    ns2Status.numberOfLines = 0;
    self.ns2StatusLabel = ns2Status;

    MCGlassButton *ns2Scan = [MCGlassButton buttonWithTitle:MCLoc(@"扫描配对 (长按 SYNC 键)", @"Scan & Pair (Hold SYNC)")
                                                 symbolName:@"dot.radiowaves.left.and.right"
                                                      style:MCGlassButtonStylePrimary];
    ns2Scan.accentColor = [self effectiveAccent];
    [ns2Scan addTarget:self action:@selector(ns2ScanTapped) forControlEvents:UIControlEventTouchUpInside];
    self.ns2ScanBtn = ns2Scan;

    MCGlassButton *ns2Bond = [MCGlassButton buttonWithTitle:MCLoc(@"本机配对记忆 (免 SYNC 直连)", @"Host Pairing Memory")
                                                 symbolName:@"link"
                                                      style:MCGlassButtonStyleGlass];
    [ns2Bond addTarget:self action:@selector(ns2BondTapped) forControlEvents:UIControlEventTouchUpInside];
    self.ns2BondBtn = ns2Bond;

    UISegmentedControl *ns2Grip = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"自动拼对 (L+R 合一)", @"Auto Pair (L+R)"),
        MCLoc(@"双人横握 (1P / 2P)", @"Split 2P (Sideways)"),
    ]];
    ns2Grip.selectedSegmentTintColor = [self effectiveAccent];
    [ns2Grip setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [ns2Grip setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    ns2Grip.selectedSegmentIndex = ShimNS2IsSplitPlayersEnabled() ? 1 : 0;
    [ns2Grip addTarget:self action:@selector(ns2OptionsChanged) forControlEvents:UIControlEventValueChanged];
    self.ns2GripSeg = ns2Grip;

    UISegmentedControl *ns2Mouse = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"贴桌自动鼠标: 开", @"Optical Mouse: On"),
        MCLoc(@"仅手柄模式", @"Gamepad Only"),
    ]];
    ns2Mouse.selectedSegmentTintColor = [self effectiveAccent];
    [ns2Mouse setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [ns2Mouse setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    ns2Mouse.selectedSegmentIndex = ShimNS2IsOpticalMouseEnabled() ? 0 : 1;
    [ns2Mouse addTarget:self action:@selector(ns2OptionsChanged) forControlEvents:UIControlEventValueChanged];
    self.ns2MouseSeg = ns2Mouse;

    UISegmentedControl *ns2Abxy = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"Xbox 键位 (B下A右)", @"Xbox Map (B/A Swap)"),
        MCLoc(@"任天堂原位 (A右B下)", @"Nintendo Native"),
    ]];
    ns2Abxy.selectedSegmentTintColor = [self effectiveAccent];
    [ns2Abxy setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [ns2Abxy setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    ns2Abxy.selectedSegmentIndex = ShimNS2IsSwapABXYEnabled() ? 0 : 1;
    [ns2Abxy addTarget:self action:@selector(ns2OptionsChanged) forControlEvents:UIControlEventValueChanged];
    self.ns2AbxySeg = ns2Abxy;

    UILabel *ns2Hint = [UILabel new];
    ns2Hint.text = MCLoc(@"绕过 iOS 系统蓝牙限制直接连接 Joy-Con 2 / Pro 2：支持单只横握、L+R 自动合体、SL+SR 一键分拆、HD Rumble 2 震动与放平桌面光学鼠标（R/L 左键、ZR/ZL 右键、摇杆滚轮）。设置本机蓝牙地址后，下次只需按手柄任意键即可自动重连。",
                         @"Direct BLE for Switch 2 Joy-Con 2 & Pro 2: sideways/paired, HD Rumble 2, optical mouse. After setting this device's Bluetooth address (or syncing via Companion), press any button next time to reconnect without holding SYNC.");
    ns2Hint.font = [UIFont systemFontOfSize:11.5];
    ns2Hint.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    ns2Hint.numberOfLines = 0;

    UIStackView *ns2Stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        ns2Top, ns2Status, ns2Scan, ns2Bond, ns2Grip, ns2Mouse, ns2Abxy, ns2Hint
    ]];
    ns2Stack.axis = UILayoutConstraintAxisVertical;
    ns2Stack.spacing = 7;
    UIView *ns2Row = [self wrapGlassRow:ns2Stack];
    [page2 addArrangedSubview:ns2Row];
    [self refreshNS2Section];

    // Live PerfHUD Switch
    UILabel *pTitle = [UILabel new];
    pTitle.text = MCLoc(@"实时性能浮窗 (PerfHUD)", @"Performance HUD Overlay");
    pTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    pTitle.textColor = UIColor.whiteColor;
    UISwitch *pSwitch = [UISwitch new];
    pSwitch.on = ShimPerfHUDIsEnabled();
    pSwitch.onTintColor = [self effectiveAccent];
    [pSwitch addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.perfHudSwitch = pSwitch;
    UIStackView *pRowTop = [[UIStackView alloc] initWithArrangedSubviews:@[pTitle, pSwitch]];
    pRowTop.axis = UILayoutConstraintAxisHorizontal;
    pRowTop.alignment = UIStackViewAlignmentCenter;
    UILabel *pDesc = [UILabel new];
    pDesc.text = MCLoc(@"毛玻璃悬浮窗显示渲染/插帧 FPS、帧曲线、CPU/RAM 占用、温控与 MetalFX/HDR 状态。",
                       @"Glass overlay showing render/output FPS, sparkline, CPU/RAM footprint, thermal state, and MetalFX/HDR status.");
    pDesc.font = [UIFont systemFontOfSize:12];
    pDesc.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    pDesc.numberOfLines = 0;
    UIStackView *pStack = [[UIStackView alloc] initWithArrangedSubviews:@[pRowTop, pDesc]];
    pStack.axis = UILayoutConstraintAxisVertical;
    pStack.spacing = 7;
    UIView *pRow = [self wrapGlassRow:pStack];
    [page2 addArrangedSubview:pRow];

    UILabel *hkTitle = [UILabel new];
    hkTitle.text = MCLoc(@"手柄呼出控制中心快捷键", @"Gamepad HUD Shortcut");
    hkTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    hkTitle.textColor = UIColor.whiteColor;
    UISegmentedControl *hkSeg = [[UISegmentedControl alloc] initWithItems:@[
        @"L3+R3",
        @"RB",
        @"LB+RB",
        @"Home",
        MCLoc(@"关闭", @"Off"),
    ]];
    hkSeg.selectedSegmentTintColor = [self effectiveAccent];
    [hkSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [hkSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    NSString *curHk = ([ud stringForKey:@"MCHudGamepadHotkey"] ?: @"l3r3").lowercaseString;
    NSUInteger hkIdx = [[self.class hudHotkeyKeys] indexOfObject:curHk];
    hkSeg.selectedSegmentIndex = (hkIdx != NSNotFound) ? (NSInteger)hkIdx : 0;
    [hkSeg addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.hudHotkeySeg = hkSeg;
    UILabel *hkDesc = [UILabel new];
    hkDesc.text = MCLoc(@"与游戏内 HUD 胶囊面板「操控手柄」分页双向同步；隐藏 HUD 时亦可用三指轻点屏幕恢复。",
                        @"Syncs with in-game HUD Controls tab; 3-finger tap also wakes HUD anytime.");
    hkDesc.font = [UIFont systemFontOfSize:12];
    hkDesc.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    hkDesc.numberOfLines = 0;
    UIStackView *hkStack = [[UIStackView alloc] initWithArrangedSubviews:@[hkTitle, hkSeg, hkDesc]];
    hkStack.axis = UILayoutConstraintAxisVertical;
    hkStack.spacing = 7;
    UIView *hkRow = [self wrapGlassRow:hkStack];
    [page2 addArrangedSubview:hkRow];

    // Global Virtual Gamepad Layout (Xbox / PlayStation / Switch) + Per-Game Profiles
    UILabel *vpTitle = [UILabel new];
    vpTitle.text = MCLoc(@"全局默认虚拟手柄布局 (未单独配置的游戏均继承)", @"Global Default Gamepad Layout (Inherited by Default)");
    vpTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    vpTitle.textColor = UIColor.whiteColor;
    vpTitle.numberOfLines = 0;
    UISegmentedControl *vpSeg = [[UISegmentedControl alloc] initWithItems:@[@"Xbox (ABXY)", @"PS (✕○□△)", @"Switch (BAYX)"]];
    vpSeg.selectedSegmentTintColor = [self effectiveAccent];
    [vpSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [vpSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    NSString *curVP = ShimVirtualPadGetGlobalLayout();
    NSUInteger vpIdx = [[self.class vpadKeys] indexOfObject:curVP.lowercaseString];
    vpSeg.selectedSegmentIndex = (vpIdx != NSNotFound) ? (NSInteger)vpIdx : 0;
    [vpSeg addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.vpadLayoutSeg = vpSeg;

    UILabel *vpProfLbl = [UILabel new];
    vpProfLbl.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    vpProfLbl.textColor = [UIColor colorWithWhite:0.82 alpha:1.0];
    vpProfLbl.numberOfLines = 0;
    self.vpadProfileStatusLabel = vpProfLbl;

    MCGlassButton *vpResetBtn = [MCGlassButton buttonWithTitle:MCLoc(@"重置全局键位", @"Reset Global Keys")
                                                    symbolName:@"arrow.counterclockwise"
                                                         style:MCGlassButtonStyleGlass];
    vpResetBtn.accentColor = [self effectiveAccent];
    [vpResetBtn addTarget:self action:@selector(resetGlobalVPadTapped) forControlEvents:UIControlEventTouchUpInside];
    self.vpadResetGlobalBtn = vpResetBtn;

    MCGlassButton *vpManageBtn = [MCGlassButton buttonWithTitle:MCLoc(@"单独配置的游戏 (0)", @"Per-Game Layouts (0)")
                                                     symbolName:@"slider.horizontal.3"
                                                          style:MCGlassButtonStyleGlass];
    vpManageBtn.accentColor = [self effectiveAccent];
    [vpManageBtn addTarget:self action:@selector(manageVPadOverridesTapped) forControlEvents:UIControlEventTouchUpInside];
    self.vpadManageOverridesBtn = vpManageBtn;

    UIStackView *vpBtnRow = [[UIStackView alloc] initWithArrangedSubviews:@[vpResetBtn, vpManageBtn]];
    vpBtnRow.axis = UILayoutConstraintAxisHorizontal;
    vpBtnRow.spacing = 8;
    vpBtnRow.distribution = UIStackViewDistributionFillEqually;

    UILabel *vpDesc = [UILabel new];
    vpDesc.text = MCLoc(@"游戏内点右上角 🎮 → 「编辑按键布局」可切换为「仅此游戏」或「全局默认」；已单独自定义的游戏不会随全局切换被覆盖。",
                        @"Tap 🎮 → Edit Pad Layout in-game to customize per-game or global keys; per-game profiles stay independent from global changes.");
    vpDesc.font = [UIFont systemFontOfSize:12];
    vpDesc.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    vpDesc.numberOfLines = 0;
    UIStackView *vpStack = [[UIStackView alloc] initWithArrangedSubviews:@[vpTitle, vpSeg, vpProfLbl, vpBtnRow, vpDesc]];
    vpStack.axis = UILayoutConstraintAxisVertical;
    vpStack.spacing = 7;
    UIView *vpRow = [self wrapGlassRow:vpStack];
    [page2 addArrangedSubview:vpRow];

    // Core Haptics Taptic Engine (iPhone Virtual Pad)
    UILabel *hapTitle = [UILabel new];
    hapTitle.text = MCLoc(@"Taptic 触感引擎 (iPhone 线性马达模拟双震动)", @"Taptic Engine (Core Haptics)");
    hapTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    hapTitle.textColor = UIColor.whiteColor;
    UISegmentedControl *hapSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"自动 (推荐)", @"Auto (Rec)"),
        MCLoc(@"仅原生", @"Native"),
        MCLoc(@"音频辅助", @"Audio"),
        MCLoc(@"关闭", @"Off"),
    ]];
    hapSeg.selectedSegmentTintColor = [self effectiveAccent];
    [hapSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [hapSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    NSString *curHap = ([ud objectForKey:@"MCHapticsMode"] != nil) ? [ud stringForKey:@"MCHapticsMode"] : MCDefaultExperimentalModeForKey(@"MCHapticsMode");
    NSUInteger hapIdx = [[self.class hapticsModeKeys] indexOfObject:curHap.lowercaseString];
    hapSeg.selectedSegmentIndex = (hapIdx != NSNotFound) ? (NSInteger)hapIdx : 0;
    [hapSeg addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.hapticsModeSeg = hapSeg;
    UILabel *hapHwLbl = [UILabel new];
    hapHwLbl.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightSemibold];
    hapHwLbl.textColor = [UIColor colorWithRed:0.46 green:0.94 blue:0.88 alpha:1.0];
    hapHwLbl.numberOfLines = 0;
    self.hapticsHwLabel = hapHwLbl;

    UIStackView *hapTestRow = [UIStackView new];
    hapTestRow.axis = UILayoutConstraintAxisHorizontal;
    hapTestRow.distribution = UIStackViewDistributionFillEqually;
    hapTestRow.spacing = 6.0;
    MCGlassButton *tL = [MCGlassButton buttonWithTitle:MCLoc(@"测试左马达", @"Test Left") symbolName:nil style:MCGlassButtonStylePrimary];
    MCGlassButton *tR = [MCGlassButton buttonWithTitle:MCLoc(@"测试右马达", @"Test Right") symbolName:nil style:MCGlassButtonStylePrimary];
    MCGlassButton *tD = [MCGlassButton buttonWithTitle:MCLoc(@"测试处决双震", @"Test Dual") symbolName:nil style:MCGlassButtonStylePrimary];
    [tL addTarget:self action:@selector(onTapTestLeftHaptics) forControlEvents:UIControlEventTouchUpInside];
    [tR addTarget:self action:@selector(onTapTestRightHaptics) forControlEvents:UIControlEventTouchUpInside];
    [tD addTarget:self action:@selector(onTapTestDualHaptics) forControlEvents:UIControlEventTouchUpInside];
    [hapTestRow addArrangedSubview:tL];
    [hapTestRow addArrangedSubview:tR];
    [hapTestRow addArrangedSubview:tD];

    UILabel *hapDesc = [UILabel new];
    hapDesc.font = [UIFont systemFontOfSize:12];
    hapDesc.textColor = [UIColor colorWithWhite:0.74 alpha:1.0];
    hapDesc.numberOfLines = 0;
    self.hapticsDescLabel = hapDesc;
    UIStackView *hapStack = [[UIStackView alloc] initWithArrangedSubviews:@[hapTitle, hapHwLbl, hapSeg, hapTestRow, hapDesc]];
    hapStack.axis = UILayoutConstraintAxisVertical;
    hapStack.spacing = 7;
    UIView *hapRow = [self wrapGlassRow:hapStack];
    [page2 addArrangedSubview:hapRow];

    // Core Haptics Strength
    UILabel *hsTitle = [UILabel new];
    hsTitle.text = MCLoc(@"触感反馈强度 (震动与按键微动)", @"Haptics Strength (Rumble & Buttons)");
    hsTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    hsTitle.textColor = UIColor.whiteColor;
    UISegmentedControl *hsSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"弱 (55%)", @"Low"),
        MCLoc(@"中 (85% 推荐)", @"Med (Rec)"),
        MCLoc(@"强 (100%)", @"High"),
    ]];
    hsSeg.selectedSegmentTintColor = [self effectiveAccent];
    [hsSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [hsSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    NSString *curHs = ([ud objectForKey:@"MCHapticsStrength"] != nil) ? [ud stringForKey:@"MCHapticsStrength"] : @"medium";
    NSUInteger hsIdx = [[self.class hapticsStrengthKeys] indexOfObject:curHs.lowercaseString];
    hsSeg.selectedSegmentIndex = (hsIdx != NSNotFound) ? (NSInteger)hsIdx : 1;
    [hsSeg addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.hapticsStrengthSeg = hsSeg;
    UILabel *hsDesc = [UILabel new];
    hsDesc.text = MCLoc(@"调控双层混振与 L1/R1/L2/R2 肩键微动强度；外接物理手柄（DualSense/Xbox）直接透传原生震动。",
                        @"Scales dual-layer Taptic synthesis and L1/R1/L2/R2 micro-clicks; external controllers retain native hardware haptics.");
    hsDesc.font = [UIFont systemFontOfSize:12];
    hsDesc.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    hsDesc.numberOfLines = 0;
    UIStackView *hsStack = [[UIStackView alloc] initWithArrangedSubviews:@[hsTitle, hsSeg, hsDesc]];
    hsStack.axis = UILayoutConstraintAxisVertical;
    hsStack.spacing = 7;
    UIView *hapStrRow = [self wrapGlassRow:hsStack];
    [page2 addArrangedSubview:hapStrRow];

    // App Language Switcher
    UILabel *langTitle = [UILabel new];
    langTitle.text = MCLoc(@"界面语言 / Language", @"Language / 界面语言");
    langTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    langTitle.textColor = UIColor.whiteColor;
    UISegmentedControl *langSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"跟随系统", @"Auto"),
        @"中文",
        @"English",
    ]];
    langSeg.selectedSegmentTintColor = [self effectiveAccent];
    [langSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [langSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    NSUInteger lIdx = [[self.class langKeys] indexOfObject:MCAppLanguageMode()];
    langSeg.selectedSegmentIndex = (lIdx != NSNotFound) ? (NSInteger)lIdx : 0;
    [langSeg addTarget:self action:@selector(languageSegmentChanged:) forControlEvents:UIControlEventValueChanged];
    self.languageSeg = langSeg;
    UILabel *langDesc = [UILabel new];
    langDesc.text = MCLoc(@"默认自动匹配 iOS 系统语言；切换后控制中心、主界面、性能浮窗与游戏内摘要立即生效。",
                          @"Follows iOS system language by default; switches the launcher, Control Center, PerfHUD, and overlays immediately.");
    langDesc.font = [UIFont systemFontOfSize:12];
    langDesc.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    langDesc.numberOfLines = 0;
    UIStackView *langStack = [[UIStackView alloc] initWithArrangedSubviews:@[langTitle, langSeg, langDesc]];
    langStack.axis = UILayoutConstraintAxisVertical;
    langStack.spacing = 7;
    UIView *langRow = [self wrapGlassRow:langStack];
    [page2 addArrangedSubview:langRow];

    // MachBox Version & Dual-Channel Auto-Update Checker
    UILabel *updTitle = [UILabel new];
    updTitle.text = [NSString stringWithFormat:MCLoc(@"MachBox 版本与更新检测 (v%@)", @"MachBox Version & Updates (v%@)"), MCCurrentAppVersion()];
    updTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    updTitle.textColor = UIColor.whiteColor;
    UISegmentedControl *upSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"稳定版 (Stable)", @"Stable"),
        MCLoc(@"抢先版 (Beta)", @"Beta Preview"),
    ]];
    upSeg.selectedSegmentTintColor = [self effectiveAccent];
    [upSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [upSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    upSeg.selectedSegmentIndex = [MCUpdateChannel() isEqualToString:@"beta"] ? 1 : 0;
    [upSeg addTarget:self action:@selector(updateChannelChanged:) forControlEvents:UIControlEventValueChanged];
    self.updateChannelSeg = upSeg;

    UILabel *updDesc = [UILabel new];
    updDesc.font = [UIFont systemFontOfSize:12];
    updDesc.textColor = [UIColor colorWithWhite:0.74 alpha:1.0];
    updDesc.numberOfLines = 0;
    self.updateStatusLabel = updDesc;

    MCGlassButton *chkBtn = [MCGlassButton buttonWithTitle:MCLoc(@"立即检测更新", @"Check for Updates") symbolName:@"arrow.triangle.2.circlepath" style:MCGlassButtonStyleGlass];
    [chkBtn addTarget:self action:@selector(checkUpdatesTapped) forControlEvents:UIControlEventTouchUpInside];
    self.updateCheckBtn = chkBtn;
    MCGlassButton *dlBtn = [MCGlassButton buttonWithTitle:MCLoc(@"打开发布页", @"Open Releases") symbolName:@"arrow.down.circle.fill" style:MCGlassButtonStylePrimary];
    dlBtn.accentColor = [self effectiveAccent];
    dlBtn.hidden = YES;
    [dlBtn addTarget:self action:@selector(openUpdateDownloadTapped) forControlEvents:UIControlEventTouchUpInside];
    self.updateOpenBtn = dlBtn;
    UIStackView *updBtnRow = [[UIStackView alloc] initWithArrangedSubviews:@[chkBtn, dlBtn]];
    updBtnRow.axis = UILayoutConstraintAxisHorizontal;
    updBtnRow.distribution = UIStackViewDistributionFillEqually;
    updBtnRow.spacing = 8;

    UIStackView *updStack = [[UIStackView alloc] initWithArrangedSubviews:@[updTitle, upSeg, updDesc, updBtnRow]];
    updStack.axis = UILayoutConstraintAxisVertical;
    updStack.spacing = 7;
    UIView *updRow = [self wrapGlassRow:updStack];
    [page2 addArrangedSubview:updRow];
    [self refreshUpdateRowWithSnapshot:MCCachedUpdateSnapshot()];

    __weak typeof(self) weakFocusSelf = self;
    self.tabFocusItems = @[
        @[
            [MCFocusRow buttonsRowWithId:@"rec_apply" card:preRow buttons:@[recApplyBtn] firstInCard:YES defaultSub:nil],
            [MCFocusRow buttonsRowWithId:@"presets" card:preRow buttons:pBtns firstInCard:NO defaultSub:^NSInteger{
                MCGraphicsSettingsViewController *s = weakFocusSelf;
                return (s && s.selectedPresetIndex >= 0) ? s.selectedPresetIndex : 0;
            }],
            [MCFocusRow segmentRowWithId:@"upscale" card:uRow segment:uSeg firstInCard:YES],
            [MCFocusRow segmentRowWithId:@"frame_cap" card:cRow segment:cSeg firstInCard:YES],
            [MCFocusRow segmentRowWithId:@"frame_gen" card:fRow segment:fSeg firstInCard:YES],
            [MCFocusRow segmentRowWithId:@"sharpness" card:shRow segment:shSeg firstInCard:YES],
            [MCFocusRow switchRowWithId:@"temporal_passthrough" card:tmpRow toggle:tmpSwitch firstInCard:YES],
        ],
        @[
            [MCFocusRow segmentRowWithId:@"auto_hdr" card:hRow segment:hSeg firstInCard:YES],
            [MCFocusRow segmentRowWithId:@"deband" card:dbRow segment:dbSeg firstInCard:YES],
            [MCFocusRow segmentRowWithId:@"ext_mirror" card:mRow segment:mSeg firstInCard:YES],
            [MCFocusRow buttonsRowWithId:@"open_mirror_window" card:mRow buttons:@[mirBtn] firstInCard:NO defaultSub:nil],
            [MCFocusRow segmentRowWithId:@"spatial_audio" card:saRow segment:saSeg firstInCard:YES],
            [MCFocusRow switchRowWithId:@"head_tracking" card:htRow toggle:htSw firstInCard:YES],
        ],
        @[
            [MCFocusRow switchRowWithId:@"gamepad_control" card:gpRow toggle:gpSw firstInCard:YES],
            [MCFocusRow segmentRowWithId:@"gamepad_work_mode" card:gpRow segment:gpModeSeg firstInCard:NO],
            [MCFocusRow switchRowWithId:@"ns2_ble" card:ns2Row toggle:ns2Sw firstInCard:YES],
            [MCFocusRow buttonsRowWithId:@"ns2_scan" card:ns2Row buttons:@[ns2Scan] firstInCard:NO defaultSub:nil],
            [MCFocusRow buttonsRowWithId:@"ns2_bond" card:ns2Row buttons:@[ns2Bond] firstInCard:NO defaultSub:nil],
            [MCFocusRow segmentRowWithId:@"ns2_grip" card:ns2Row segment:ns2Grip firstInCard:NO],
            [MCFocusRow segmentRowWithId:@"ns2_mouse" card:ns2Row segment:ns2Mouse firstInCard:NO],
            [MCFocusRow segmentRowWithId:@"ns2_abxy" card:ns2Row segment:ns2Abxy firstInCard:NO],
            [MCFocusRow switchRowWithId:@"perf_hud" card:pRow toggle:pSwitch firstInCard:YES],
            [MCFocusRow segmentRowWithId:@"hud_hotkey" card:hkRow segment:hkSeg firstInCard:YES],
            [MCFocusRow segmentRowWithId:@"vpad_layout" card:vpRow segment:vpSeg firstInCard:YES],
            [MCFocusRow buttonsRowWithId:@"vpad_actions" card:vpRow buttons:@[vpResetBtn, vpManageBtn] firstInCard:NO defaultSub:nil],
            [MCFocusRow segmentRowWithId:@"haptics_mode" card:hapRow segment:hapSeg firstInCard:YES],
            [MCFocusRow segmentRowWithId:@"haptics_strength" card:hapStrRow segment:hsSeg firstInCard:YES],
            [MCFocusRow segmentRowWithId:@"language" card:langRow segment:langSeg firstInCard:YES],
            [MCFocusRow segmentRowWithId:@"update_channel" card:updRow segment:upSeg firstInCard:YES],
            [MCFocusRow buttonsRowWithId:@"update_actions" card:updRow buttons:@[chkBtn, dlBtn] firstInCard:NO defaultSub:nil],
        ],
        self.bbFocusRows ?: @[],
    ];
    NSInteger initTab = MAX(0, MIN((NSInteger)self.tabPages.count - 1, self.initialTabIndex));
    self.activeTab = initTab;
    self.focusedRow = 0;
    self.focusedSubIndex = 0;
    [self refreshPreviewAndPresetHighlight];
    [self selectTabIndex:initTab];
    if (self.initialFocusItemId.length) {
        NSArray<MCFocusRow *> *avail = [self availableFocusRowsForActiveTab];
        for (NSInteger i = 0; i < (NSInteger)avail.count; i++) {
            if ([avail[(NSUInteger)i].itemId isEqualToString:self.initialFocusItemId]) {
                self.focusedRow = i;
                break;
            }
        }
    }
    [self refreshFocusHighlight];

    UILabel *footer = [UILabel new];
    footer.text = MCLoc(@"手柄：LB / RB 切分类 · ↑↓ 逐项移动 · ←→ 选档位/按钮 · A 确认/开关 · B 关闭",
                        @"Gamepad: LB / RB Tab · ↑↓ Item · ←→ Option · A Confirm/Toggle · B Close");
    footer.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    footer.textColor = [self effectiveAccent];
    footer.textAlignment = NSTextAlignmentCenter;
    [stack addArrangedSubview:footer];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGSize safeSz = self.view.safeAreaLayoutGuide.layoutFrame.size;
    if (safeSz.width < 100.0) safeSz = self.view.bounds.size;
    if (safeSz.width >= 600.0) {
        CGFloat frac = (safeSz.height < 500.0) ? 0.56 : 0.48;
        self.sheetWidthConstraint.constant = MIN(490.0, MAX(360.0, floor(safeSz.width * frac)));
    } else {
        self.sheetWidthConstraint.constant = MAX(280.0, safeSz.width - 24.0);
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    ShimRefreshScreenSnapshotNow();
    [self refreshPreviewAndPresetHighlight];
    [[MCGamepadNavigator shared] pushTarget:self];
    if (animated && self.sheetShadowHost) {
        self.sheetShadowHost.transform = CGAffineTransformMakeTranslation(32.0, 0);
        self.sheetShadowHost.alpha = 0.0;
        MCAnimateSpring(0.32, 0.88, ^{
            self.sheetShadowHost.transform = CGAffineTransformIdentity;
            self.sheetShadowHost.alpha = 1.0;
        }, nil);
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self refreshFocusHighlight];
    NSArray<MCFocusRow *> *avail = [self availableFocusRowsForActiveTab];
    MCFocusRow *cur = (self.focusedRow >= 0 && self.focusedRow < (NSInteger)avail.count)
        ? avail[(NSUInteger)self.focusedRow] : nil;
    MCScrollFocusedRowToVisible(self.scrollView, cur, self.focusedSubIndex, (self.focusedRow == 0), NO);
}

- (void)onNS2StatusChanged:(NSNotification *)n {
    (void)n;
    [self refreshNS2Section];
}

- (void)refreshNS2Section {
    BOOL en = ShimNS2IsEnabled();
    BOOL conn = ShimNS2IsConnected();
    if (self.ns2BleSwitch) self.ns2BleSwitch.on = en;
    if (self.ns2GripSeg) self.ns2GripSeg.selectedSegmentIndex = ShimNS2IsSplitPlayersEnabled() ? 1 : 0;
    if (self.ns2MouseSeg) self.ns2MouseSeg.selectedSegmentIndex = ShimNS2IsOpticalMouseEnabled() ? 0 : 1;
    if (self.ns2AbxySeg) self.ns2AbxySeg.selectedSegmentIndex = ShimNS2IsSwapABXYEnabled() ? 0 : 1;
    if (self.ns2StatusLabel) {
        self.ns2StatusLabel.text = ShimNS2StatusSummary();
        self.ns2StatusLabel.textColor = conn
            ? [self effectiveAccent]
            : (en ? [UIColor colorWithWhite:0.84 alpha:1.0] : [UIColor colorWithWhite:0.65 alpha:1.0]);
    }
    if (self.ns2ScanBtn) {
        [self.ns2ScanBtn setTitleText:conn
            ? MCLoc(@"继续扫描另一只 (长按 SYNC)", @"Scan Partner Joy-Con (Hold SYNC)")
            : MCLoc(@"扫描配对 (长按 SYNC 键)", @"Scan & Pair (Hold SYNC)")
                           symbolName:@"dot.radiowaves.left.and.right"];
    }
    if (self.ns2BondBtn) {
        NSString *bondHost = ShimNS2BondHostAddress();
        NSString *bondTitle = bondHost.length
            ? [NSString stringWithFormat:MCLoc(@"已记住本机 (%@) · 按任意键直连", @"Host Bonded (%@) · Button Wake"), bondHost]
            : MCLoc(@"设置本机蓝牙地址 (免按 SYNC 重连)", @"Set Device Bluetooth MAC (Auto-Wake)");
        [self.ns2BondBtn setTitleText:bondTitle
                           symbolName:(bondHost.length ? @"checkmark.circle.fill" : @"link")];
    }
}

- (void)ns2SwitchChanged:(UISwitch *)sender {
    ShimNS2SetEnabled(sender.isOn);
    [self refreshNS2Section];
}

- (void)ns2ScanTapped {
    MCHapticImpact(UIImpactFeedbackStyleMedium);
    if (!ShimNS2IsEnabled()) ShimNS2SetEnabled(YES);
    ShimNS2ScanNow();
    [self refreshNS2Section];
}

- (void)ns2BondTapped {
    MCHapticImpact(UIImpactFeedbackStyleLight);
    NSString *current = ShimNS2BondHostAddress();
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"本机配对记忆 (Switch 2 手柄)", @"Host Pairing Memory (Switch 2)")
                                                                message:MCLoc(@"填入本台 iPhone / iPad 的蓝牙地址后，Joy-Con 2 / Pro 2 首次长按 SYNC 连上时会自动记住本机，之后无需每次再按导轨 SYNC，按任意键即可自动重连。\n查看路径：iOS 设置 → 通用 → 关于本机 → 蓝牙；也可连接电脑端 Companion 通过 USB 自动同步。",
                                                                              @"Enter this iPhone/iPad Bluetooth MAC address (Settings → General → About → Bluetooth), or auto-sync via USB Companion. Once paired via SYNC, pressing any button wakes and reconnects automatically.")
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"aa:bb:cc:dd:ee:ff";
        tf.text = current;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
        MCAttachKeyboardDismissAccessory(tf);
    }];
    __weak typeof(self) weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"保存并应用", @"Save") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        NSString *val = ac.textFields.firstObject.text ?: @"";
        if (!ShimNS2SetBondHostAddress(val)) {
            UIAlertController *errAc = [UIAlertController alertControllerWithTitle:MCLoc(@"蓝牙地址格式无效", @"Invalid Bluetooth MAC")
                                                                           message:MCLoc(@"请输入形如 xx:xx:xx:xx:xx:xx 的 6 字节十六进制蓝牙地址。", @"Please enter a 6-byte hex address such as xx:xx:xx:xx:xx:xx.")
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [errAc addAction:[UIAlertAction actionWithTitle:MCLoc(@"好", @"OK") style:UIAlertActionStyleDefault handler:nil]];
            [weakSelf presentViewController:errAc animated:YES completion:nil];
            return;
        }
        [weakSelf refreshNS2Section];
    }]];
    if (current.length) {
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"清除记忆", @"Clear") style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
            ShimNS2SetBondHostAddress(@"");
            [weakSelf refreshNS2Section];
        }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)ns2OptionsChanged {
    ShimNS2SetSplitPlayersEnabled(self.ns2GripSeg.selectedSegmentIndex == 1);
    ShimNS2SetOpticalMouseEnabled(self.ns2MouseSeg.selectedSegmentIndex == 0);
    ShimNS2SetSwapABXYEnabled(self.ns2AbxySeg.selectedSegmentIndex == 0);
    [self refreshNS2Section];
}

- (void)onDisplaySnapshotChanged:(NSNotification *)n {
    (void)n;
    [self refreshPreviewAndPresetHighlight];
}

- (void)openMirrorWindowTapped {
    NSUserActivity *act = [[NSUserActivity alloc] initWithActivityType:@"com.macosgametoios.maccontainer.externalMirror"];
    act.title = MCLoc(@"MachBox 外屏 HDR 镜像", @"MachBox External HDR Mirror");
    UISceneSessionActivationRequest *req = [UISceneSessionActivationRequest request];
    req.userActivity = act;
    [UIApplication.sharedApplication activateSceneSessionForRequest:req errorHandler:^(NSError *err) {
        if (err) {
            NSLog(@"MC openMirrorWindow failed: %@", err.localizedDescription);
        } else {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                ShimRefreshScreenSnapshotNow();
                [self refreshPreviewAndPresetHighlight];
            });
        }
    }];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[MCGamepadNavigator shared] popTarget:self];
}

- (void)presetTapped:(MCGlassButton *)sender {
    [self applyPresetAtIndex:sender.tag];
}

- (void)tabChanged:(UISegmentedControl *)seg {
    [self selectTabIndex:seg.selectedSegmentIndex];
}

- (void)selectTabIndex:(NSInteger)idx {
    NSInteger n = (NSInteger)self.tabPages.count;
    if (n <= 0) return;
    NSInteger clamped = MAX(0, MIN(n - 1, idx));
    self.activeTab = clamped;
    self.tabSeg.selectedSegmentIndex = clamped;
    self.focusedRow = 0;
    self.focusedSubIndex = 0;
    for (NSInteger i = 0; i < n; i++) {
        self.tabPages[(NSUInteger)i].hidden = (i != clamped);
    }
    if (self.scrollView) {
        self.scrollView.contentOffset = CGPointZero;
    }
    [self refreshFocusHighlight];
}

- (void)applyDeviceRecommendation {
    NSDictionary *ht = ShimGetAutoHDRTelemetry() ?: @{};
    self.upscaleSeg.selectedSegmentIndex = 0; // auto
    NSString *recSharp = ht[@"rec_sharpness"] ?: @"off";
    NSUInteger shIdx = [[self.class sharpnessKeys] indexOfObject:recSharp];
    self.sharpnessSeg.selectedSegmentIndex = (shIdx != NSNotFound) ? (NSInteger)shIdx : 0;
    self.temporalPassthroughSwitch.on = YES;
    NSString *recHdr = ht[@"rec_auto_hdr"] ?: @"pumbo";
    NSUInteger hIdx = [[self.class autoHdrKeys] indexOfObject:recHdr];
    self.autoHdrSeg.selectedSegmentIndex = (hIdx != NSNotFound) ? (NSInteger)hIdx : 2;
    self.debandSeg.selectedSegmentIndex = 1; // low (recommended)
    self.spatialAudioSeg.selectedSegmentIndex = 0; // auto (recommended)
    long tgtHz = [ht[@"target_hz"] longValue];
    BOOL highHz = (tgtHz >= 100);
    self.frameCapSeg.selectedSegmentIndex = highHz ? 0 : 2; // 120Hz: Auto (60 start + light boost prompt); 60Hz: lock 60
    self.frameGenSeg.selectedSegmentIndex = 0; // off by default to avoid unnecessary optical flow load
    MCHapticImpact(UIImpactFeedbackStyleMedium);
    [self settingsChanged];
}

- (void)applyPresetAtIndex:(NSInteger)idx {
    self.selectedPresetIndex = idx;
    if (idx == 0) {
        self.upscaleSeg.selectedSegmentIndex = 1; // off (native)
        self.sharpnessSeg.selectedSegmentIndex = 0;
        self.frameCapSeg.selectedSegmentIndex = 4; // 120 FPS
        self.frameGenSeg.selectedSegmentIndex = 0; // off
    } else if (idx == 1) {
        // Preserve user's chosen upscale & sharpness so 60->120 combines freely with upscale
        self.frameCapSeg.selectedSegmentIndex = 2; // 60
        self.frameGenSeg.selectedSegmentIndex = 1; // 2x
    } else if (idx == 2) {
        // Preserve user's chosen upscale & sharpness so 30->60 combines freely with upscale
        self.frameCapSeg.selectedSegmentIndex = 1; // 30
        self.frameGenSeg.selectedSegmentIndex = 1; // 2x
    } else if (idx == 3) {
        self.upscaleSeg.selectedSegmentIndex = 3; // balanced 67%
        self.sharpnessSeg.selectedSegmentIndex = 1; // RCAS medium
        self.frameCapSeg.selectedSegmentIndex = 2; // 60
        self.frameGenSeg.selectedSegmentIndex = 1; // 2x
    }
    MCHapticImpact(UIImpactFeedbackStyleMedium);
    [self settingsChanged];
}

- (void)refreshPreviewAndPresetHighlight {
    NSInteger u = self.upscaleSeg.selectedSegmentIndex;
    NSInteger sh = self.sharpnessSeg.selectedSegmentIndex;
    NSInteger c = self.frameCapSeg.selectedSegmentIndex;
    NSInteger f = self.frameGenSeg.selectedSegmentIndex;
    NSInteger h = self.autoHdrSeg.selectedSegmentIndex;

    NSInteger matchPreset = -1;
    if (u == 1 && c == 4 && f == 0) matchPreset = 0;
    else if (u == 3 && c == 2 && f == 1) matchPreset = 3;
    else if (c == 2 && f == 1) matchPreset = 1;
    else if (c == 1 && f == 1) matchPreset = 2;
    self.selectedPresetIndex = (matchPreset >= 0) ? matchPreset : self.selectedPresetIndex;

    for (NSInteger i = 0; i < (NSInteger)self.presetButtons.count; i++) {
        [self.presetButtons[(NSUInteger)i] setButtonStyle:(i == matchPreset) ? MCGlassButtonStylePrimary : MCGlassButtonStyleGlass];
    }

    NSString *uTxt = (u == 0) ? MCLoc(@"智能推荐", @"Auto")
        : (u == 2 ? MCLoc(@"MetalFX 质量75%", @"MetalFX Qual 75%")
        : (u == 3 ? MCLoc(@"MetalFX 平衡67%", @"MetalFX Bal 67%")
        : (u == 4 ? MCLoc(@"MetalFX 性能50%", @"MetalFX Perf 50%") : MCLoc(@"原生渲染", @"Native"))));
    NSString *shTxt = (sh == 2) ? MCLoc(@"+RCAS高", @"+RCAS Hi") : (sh == 1 ? MCLoc(@"+RCAS中", @"+RCAS Med") : @"");
    NSString *cTxt = (c == 1) ? MCLoc(@"锁 30 帧", @"Cap 30")
        : (c == 2 ? MCLoc(@"锁 60 帧", @"Cap 60")
        : (c == 3 ? MCLoc(@"锁 80 帧", @"Cap 80")
        : (c == 4 ? MCLoc(@"锁 120 帧", @"Cap 120") : MCLoc(@"智能帧率", @"Auto FPS"))));
    NSString *fTxt = (f == 1)
        ? (c == 1 ? MCLoc(@"光流2×→60", @"OF 2×→60")
        : (c == 2 ? MCLoc(@"光流2×→120", @"OF 2×→120")
        : ((c == 3 || c == 4) ? MCLoc(@"2×待命(80/120直出)", @"2× Standby") : MCLoc(@"自适应2×", @"Auto 2×"))))
        : MCLoc(@"插帧关", @"FG Off");
    if (self.frameGenDescLabel) {
        if (f == 1 && (c == 3 || c == 4)) {
            self.frameGenDescLabel.text = MCLoc(@"当前锁帧为 80 / 120 FPS（已接近或达到屏幕上限），插帧已自动旁路直出；改选「自动 / 30 / 60」即可实时介入 2× 插帧。",
                                                @"Cap is 80 / 120 FPS so 2× FG is automatically bypassed; switch Cap to Auto / 30 / 60 to engage 2× interpolation.");
        } else {
            self.frameGenDescLabel.text = MCLoc(@"可与任意超分档位自由组合（如 67% 超分 + 锁 30/60 + 2× 插帧）；基于相邻帧光流合成中间帧，繁忙时仅跳过合成帧。",
                                                @"Combines freely with any upscale tier; synthesizes mid-frames via optical flow and drops cleanly under heavy load.");
        }
    }
    NSString *hTxt = (h == 1) ? @"NHDR" : (h == 2 ? @"Pumbo" : (h == 3 ? @"BT.2446A" : MCLoc(@"HDR关", @"HDR Off")));
    NSInteger sa = self.spatialAudioSeg.selectedSegmentIndex;
    NSString *saTxt = (sa == 0) ? MCLoc(@"空间自动", @"Spatial Auto") : (sa == 1 ? MCLoc(@"原生7.1", @"7.1 Native") : @"2.0");
    NSString *hudTxt = self.perfHudSwitch.isOn ? MCLoc(@"HUD开", @"HUD On") : MCLoc(@"HUD关", @"HUD Off");
    self.previewTitleLabel.text = [NSString stringWithFormat:@"%@%@ · %@ · %@ · %@ · %@ · %@", uTxt, shTxt, cTxt, fTxt, hTxt, saTxt, hudTxt];
    self.previewDetailLabel.text = ShimEnhancerSummary();

    NSDictionary *ht = ShimGetAutoHDRTelemetry() ?: @{};
    NSString *hw = ht[@"hw_machine"] ?: @"iPad";
    NSString *prof = ht[@"panel_profile"] ?: @"unknown";
    NSString *profLabel = [prof isEqualToString:@"external_hdr"] ? MCLoc(@"外接 HDR 显示屏", @"External HDR Display")
        : ([prof isEqualToString:@"mini_led_xdr"] ? MCLoc(@"mini-LED XDR 屏 (分区控光)", @"mini-LED XDR (Local Dimming)")
        : ([prof isEqualToString:@"oled_xdr"] ? MCLoc(@"OLED XDR 屏 (自发光高对比)", @"OLED XDR (Tandem/OLED)")
        : ([prof isEqualToString:@"lcd_soft_edr"] ? MCLoc(@"LCD 屏 (600 nit 全局背光软 EDR 净空)", @"LCD (600 nit Soft EDR)")
        : ([prof isEqualToString:@"lcd"] ? MCLoc(@"LCD 屏 (无硬件 EDR 净空)", @"LCD (No Hardware EDR)") : MCLoc(@"当前显示设备", @"Display")))));
    long scrW = [ht[@"screen_w"] longValue];
    long scrH = [ht[@"screen_h"] longValue];
    long scrHz = [ht[@"screen_hz"] longValue];
    double curEDR = [ht[@"current_edr"] doubleValue];
    double potEDR = [ht[@"potential_edr"] doubleValue];
    double effH = [ht[@"effective_headroom"] doubleValue];
    BOOL hasExt = [ht[@"has_external"] boolValue];
    BOOL isExt = [ht[@"is_external"] boolValue];
    BOOL mirAttached = [ht[@"ext_mirror_attached"] boolValue];
    double extCur = [ht[@"ext_current_edr"] doubleValue];
    double extPot = [ht[@"ext_potential_edr"] doubleValue];
    long extW = [ht[@"ext_w"] longValue];
    long extH = [ht[@"ext_h"] longValue];
    long extHz = [ht[@"ext_hz"] longValue];
    long tgtW = [ht[@"target_w"] longValue];
    long tgtH = [ht[@"target_h"] longValue];
    long tgtHz = [ht[@"target_hz"] longValue];
    BOOL tgtExt = [ht[@"target_is_external"] boolValue];
    NSString *recU = ht[@"rec_upscale"] ?: @"off";
    long recW = [ht[@"rec_render_w"] longValue];
    long recH = [ht[@"rec_render_h"] longValue];
    NSString *recHdr = ht[@"rec_auto_hdr"] ?: @"pumbo";
    NSString *recName = [recU isEqualToString:@"performance"] ? MCLoc(@"性能 50%", @"Perf 50%")
        : ([recU isEqualToString:@"balanced"] ? MCLoc(@"平衡 67%", @"Bal 67%")
        : ([recU isEqualToString:@"quality"] ? MCLoc(@"质量 75%", @"Qual 75%") : MCLoc(@"原生 100%", @"Native 100%")));
    NSString *recHdrName = [recHdr isEqualToString:@"nhdr"] ? MCLoc(@"NHDR 原味", @"NHDR Pure")
        : ([recHdr isEqualToString:@"bt2446a"] ? MCLoc(@"BT.2446A 鲜明", @"BT.2446A Vivid")
        : ([recHdr isEqualToString:@"pumbo"] ? MCLoc(@"Pumbo 均衡", @"Pumbo Bal") : MCLoc(@"关闭", @"Off")));
    NSString *fgHint = (tgtHz > 0 && tgtHz < 100) ? MCLoc(@"60Hz 自动旁路插帧", @"60Hz Auto-Bypass FG") : MCLoc(@"120Hz 支持自适应 2×", @"120Hz Auto 2× FG Ready");

    NSString *socName = [ht[@"soc_name"] isKindOfClass:NSString.class] ? ht[@"soc_name"] : @"Apple Silicon";
    NSString *gpuEquiv = [ht[@"gpu_equiv"] isKindOfClass:NSString.class] ? ht[@"gpu_equiv"] : @"GTX 1050";
    self.deviceRecTitleLabel.text = [NSString stringWithFormat:MCLoc(@"本机设备画像: %@ (%@ · ≈ %@) · %@", @"Device Profile: %@ (%@ · ≈ %@) · %@"), hw, socName, gpuEquiv, profLabel];
    self.deviceRecDescLabel.text = [NSString stringWithFormat:
        MCLoc(@"当前输出目标: %@ %ld×%ld @ %ldHz\n推荐组合: 超分 %@ (%ld×%ld) · HDR %@ · %@ · 优先透传原生 MFX-T",
              @"Target: %@ %ld×%ld @ %ldHz\nRecommended: Scale %@ (%ld×%ld) · HDR %@ · %@ · Prefer MFX-T"),
        (tgtExt ? MCLoc(@"外接电视", @"External TV") : MCLoc(@"本机内屏", @"Built-in Screen")), tgtW, tgtH, tgtHz, recName, recW, recH, recHdrName, fgHint];
    if (self.frameCapDescLabel) {
        self.frameCapDescLabel.text = [NSString stringWithFormat:
            MCLoc(@"芯片: %@ (算力 ≈ %@) · 「自动」结合 Steam 配置与本机算力默认稳态 60 FPS，实测负载宽松时在局内轻提示 80 / 120 FPS（80Hz 下自动护航防插帧降半）。",
                  @"SoC: %@ (≈ %@) · Auto starts at 60 FPS using SoC + Steam specs, then offers a quiet in-game 80 / 120 FPS boost toast when GPU headroom is high (auto-protects 80Hz from FG back-pressure)."),
            socName, gpuEquiv];
    }

    self.upscaleStatusLabel.text = [NSString stringWithFormat:
        MCLoc(@"当前目标屏: %@ %ld×%ld @ %ldHz · 智能推荐: %@ (%ld×%ld)。移动端优先原生清晰度；重度 3D 或 4K 外屏再降分辨率配合 RCAS 提锐。",
              @"Target: %@ %ld×%ld @ %ldHz · Auto: %@ (%ld×%ld). Native sharpness on handheld/iPad; lower scale + RCAS for heavy 3D or 4K TV."),
        (tgtExt ? MCLoc(@"外接电视", @"External TV") : MCLoc(@"本机内屏", @"Built-in Screen")), tgtW, tgtH, tgtHz, recName, recW, recH];

    BOOL tempAct = [ht[@"native_metalfx_active"] boolValue];
    if (tempAct) {
        long tiw = [ht[@"native_metalfx_in_w"] longValue], tih = [ht[@"native_metalfx_in_h"] longValue];
        long tow = [ht[@"native_metalfx_out_w"] longValue], toh = [ht[@"native_metalfx_out_h"] longValue];
        self.temporalStatusLabel.text = [NSString stringWithFormat:MCLoc(@"已检测到游戏原生 MTLFXTemporalScaler (%ld×%ld→%ld×%ld)，容器空间超分已自动旁路让路。",
                                                                         @"Detected native MTLFXTemporalScaler (%ld×%ld→%ld×%ld); container spatial upscale bypassed."), tiw, tih, tow, toh];
        self.temporalStatusLabel.textColor = [UIColor colorWithRed:0.46 green:0.94 blue:0.88 alpha:1.0];
    } else {
        self.temporalStatusLabel.text = self.temporalPassthroughSwitch.isOn
            ? MCLoc(@"已启用（默认）：若游戏内置 MetalFX 时间超分（如 3A 大作），自动透传并关闭容器重复缩放。",
                    @"Enabled (default): Automatically passes through native game MTLFXTemporalScaler and avoids double-scaling.")
            : MCLoc(@"已关闭：强制按上方容器超分设置处理（不推荐对内置 MetalFX 游戏关闭）。",
                    @"Disabled: Forces container spatial scaling above (not recommended if game has native MetalFX).");
        self.temporalStatusLabel.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    }

    if (h == 1) {
        self.hdrAlgoDescLabel.text = MCLoc(@"【NHDR 原味】基于 RTX HDR 实测有理曲线：前 85% 中调近乎 1:1 零改动，仅将高光推向峰值 · 适合：OLED/mini-LED/HDR10 电视，追求原汁原味不改影调。",
                                           @"[NHDR Pure] RTX HDR rational curve: preserves midtones ~1:1 while expanding highlights to peak nits. Best for OLED / mini-LED / HDR10 TVs.");
    } else if (h == 2) {
        self.hdrAlgoDescLabel.text = MCLoc(@"【Pumbo 均衡】参考 PumboAutoHDR：平滑肩部高光扩张 + 黑位保护 + +8% 色彩饱和度补偿 · 适合：绝大多数 3A 与动作游戏，通透自然不易发灰。",
                                           @"[Pumbo Balanced] Inspired by PumboAutoHDR: smooth highlight shoulder + black protection + +8% saturation boost. Great all-rounder.");
    } else if (h == 3) {
        self.hdrAlgoDescLabel.text = MCLoc(@"【BT.2446A 鲜明】参考 Lilium ITU-R BT.2446 Method A 对数扩张 + 黑位压缩保护 · 适合：暗调游戏 (如 Hades II) 或 2.0× 软净空 LCD 机型，拉开立体光影反差。",
                                           @"[BT.2446A Vivid] Inspired by Lilium ITU-R BT.2446 Method A log expansion + black-floor clamp. Ideal for dark games or soft-EDR LCD panels.");
    } else {
        self.hdrAlgoDescLabel.text = MCLoc(@"【关闭】完全透传游戏原始色彩输出，省电且色彩忠实于 SDR/原生格式。",
                                           @"[Off] Pass-through original SDR/HDR output untouched for maximum battery efficiency and color fidelity.");
    }

    if (hasExt && !isExt && extPot > 1.05) {
        self.hdrStatusLabel.text = [NSString stringWithFormat:MCLoc(@"外接屏 %ld×%ld @ %ldHz (EDR %.2fx/%.2fx) · 当前屏净空 %.2fx/%.2fx · 原生 HDR 自动旁路",
                                                                    @"External %ld×%ld @ %ldHz (EDR %.2fx/%.2fx) · Local %.2fx/%.2fx · Native HDR Bypass"), extW, extH, extHz, extCur, extPot, curEDR, potEDR];
    } else if (potEDR > 1.05) {
        self.hdrStatusLabel.text = [NSString stringWithFormat:MCLoc(@"%@ (%ld×%ld @ %ldHz) · 实时净空 %.2fx (上限 %.2fx) · 有效倍率 %.2fx",
                                                                    @"%@ (%ld×%ld @ %ldHz) · Headroom %.2fx (max %.2fx) · Effective %.2fx"), profLabel, scrW, scrH, scrHz, curEDR, potEDR, effH];
    } else {
        self.hdrStatusLabel.text = [NSString stringWithFormat:MCLoc(@"%@ (%ld×%ld @ %ldHz) · 实时净空 %.2fx/%.2fx · 当前链路无可用硬件 EDR 净空",
                                                                    @"%@ (%ld×%ld @ %ldHz) · Headroom %.2fx/%.2fx · No hardware EDR headroom"), profLabel, scrW, scrH, scrHz, curEDR, potEDR];
    }

    NSInteger dbIdx = self.debandSeg.selectedSegmentIndex;
    if (h == 0) {
        self.debandDescLabel.text = MCLoc(@"当前 Auto HDR 已关闭；去色带仅在开启 Auto HDR 且输入为 8-bit SDR 时生效（原生 HDR 自动旁路）。",
                                          @"Auto HDR is Off; Debanding activates automatically only when Auto HDR stretches 8-bit SDR input.");
    } else if (dbIdx == 0) {
        self.debandDescLabel.text = MCLoc(@"【关闭】保留 8-bit 原始色彩分布，适合本身已有精细颗粒或无渐变断层的画面。",
                                          @"[Off] Keeps raw 8-bit pixel values untouched.");
    } else if (dbIdx == 1) {
        self.debandDescLabel.text = MCLoc(@"【低（推荐）】单轮对称 4 点边缘保护采样 + OLED 纯黑防抬升抖动，平滑暗场/雾效断层同时几乎不虚化文字与 UI。",
                                          @"[Low (Rec)] 1-pass symmetric 4-tap edge-aware debanding + OLED-safe IGN dither; smooths dark/fog banding while keeping text crisp.");
    } else {
        self.debandDescLabel.text = MCLoc(@"【中】双环更宽阈值采样，针对电视独占大屏下的明显天空/雾效/暗调渐变断层加强柔化（保留纯黑与高对比边缘）。",
                                          @"[Medium] 2-pass wider-radius debanding for heavy sky/fog/shadow banding on large HDR TVs while preserving hard edges and pure blacks.");
    }

    NSInteger mirSegIdx = self.extMirrorSeg.selectedSegmentIndex;
    self.openMirrorWindowBtn.hidden = !UIApplication.sharedApplication.supportsMultipleScenes || isExt || (mirSegIdx == 0);
    if (mirSegIdx == 0) {
        self.extMirrorStatusLabel.text = MCLoc(@"外屏输出已关闭，仅在设备内屏全速运行。", @"External display output disabled; running solely on internal screen.");
    } else if (mirSegIdx == 1) {
        if (mirAttached && hasExt) {
            self.extMirrorStatusLabel.text = [NSString stringWithFormat:MCLoc(@"镜像外屏已就绪 (%ld×%ld @ %ldHz，EDR %.2fx/%.2fx)。内外屏异步双显，互不拖慢帧率。",
                                                                              @"Mirror active (%ld×%ld @ %ldHz, EDR %.2fx/%.2fx). Async dual-screen output without slowing device FPS."), extW, extH, extHz, extCur, extPot];
        } else if (hasExt) {
            self.extMirrorStatusLabel.text = [NSString stringWithFormat:MCLoc(@"检测到外接屏 (%ld×%ld @ %ldHz)。可点击上方按钮打开镜像窗口。",
                                                                              @"External screen detected (%ld×%ld @ %ldHz). Tap above to open mirror window."), extW, extH, extHz];
        } else {
            self.extMirrorStatusLabel.text = MCLoc(@"镜像模式：接入电视后自动同步等比裁剪 + 轻度锐化画面至外屏，同时保留本机画面。",
                                                   @"Mirror Mode: Mirrors aspect-cropped & lightly sharpened output to TV while keeping internal screen live.");
        }
    } else {
        if (isExt) {
            self.extMirrorStatusLabel.text = [NSString stringWithFormat:MCLoc(@"电视独占模式激活中 (%ld×%ld @ %ldHz)，本机已暂停重复渲染以省电。",
                                                                              @"TV-Only mode active (%ld×%ld @ %ldHz); internal screen renders minimal power-saving dock."), scrW, scrH, scrHz];
        } else if (hasExt) {
            self.extMirrorStatusLabel.text = [NSString stringWithFormat:MCLoc(@"电视独占已就绪 (%ld×%ld @ %ldHz，HDR 净空 %.2fx/%.2fx)。启动游戏后直接 1:1 渲染到电视，本机显示省电控制台。",
                                                                              @"TV-Only ready (%ld×%ld @ %ldHz, HDR %.2fx/%.2fx). Renders 1:1 directly to TV while device shows power-saving dock."), extW, extH, extHz, extCur, extPot];
        } else {
            self.extMirrorStatusLabel.text = MCLoc(@"电视独占模式（推荐）：接入外接电视后启动游戏，直接原生 4K 输出至电视，本机自动停止双倍渲染，零抖动更省电。",
                                                   @"TV-Only Mode (Recommended): Connect a TV and launch to render directly at native TV res with zero double-render overhead.");
        }
    }

    NSDictionary *at = ShimGetAudioTelemetry() ?: @{};
    NSString *aPort = at[@"port_name"] ?: MCLoc(@"默认输出", @"Audio Output");
    NSString *aRoute = at[@"route_kind"] ?: @"built_in";
    NSString *aAct = at[@"active_action"] ?: @"stereo_passthrough";
    long aMaxCh = [at[@"hw_max_channels"] longValue];
    long aGameCh = [at[@"game_channels"] longValue];
    double aBufMs = [at[@"buffer_ms"] doubleValue];
    BOOL aPers = [at[@"personalized_hrtf_active"] boolValue];
    BOOL aIos18 = [at[@"ios18_head_tracking_supported"] boolValue];

    NSString *routeBadge = [aRoute isEqualToString:@"ext_multichannel"]
        ? [NSString stringWithFormat:MCLoc(@"HDMI/USB-C %ld 声道 LPCM 硬件直通", @"HDMI/USB-C %ldch LPCM Hardware"), aMaxCh]
        : ([aRoute isEqualToString:@"headphones"]
           ? MCLoc(@"耳机/AirPods 个性化空间音频就绪", @"Headphones/AirPods Spatial Ready")
           : ([aRoute isEqualToString:@"ext_stereo"] ? MCLoc(@"外接 2.0 显示器/音响", @"External 2.0 Audio") : MCLoc(@"本机扬声器", @"Built-in Speakers")));
    NSString *gameInfo = (aGameCh > 0)
        ? [NSString stringWithFormat:MCLoc(@"游戏=%ldch → %@%@", @"Game=%ldch → %@%@"), aGameCh, aAct, aPers ? @" (Personalized HRTF)" : @""]
        : MCLoc(@"纯 Playback 防 HFP 降采样 · LSSupportsGameMode 已启用", @"A2DP Playback anti-HFP lock · LSSupportsGameMode active");

    if (sa == 0) {
        self.spatialAudioDescLabel.text = [NSString stringWithFormat:
            MCLoc(@"【自动（推荐）】当前路由: %@ (%@, %.1fms)\n%@。支持 7.1 真多声道直通/HRTF、8ch 空声道自动退回 Stereo AmbienceBed 无失真空间化。",
                  @"[Auto (Rec)] Route: %@ (%@, %.1fms)\n%@. Passes true 7.1 to HDMI LPCM or Apple AmbienceBed HRTF; stereo streams get phase-safe Stereo AmbienceBed on AirPods."),
            aPort, routeBadge, aBufMs > 0 ? aBufMs : 10.7, gameInfo];
    } else if (sa == 1) {
        self.spatialAudioDescLabel.text = [NSString stringWithFormat:
            MCLoc(@"【仅原生】当前路由: %@ (%@, %.1fms)\n仅当游戏输出真 5.1/7.1 环绕信号时启用空间音频或 LPCM 直通；纯 2.0 游戏保持原始双声道。",
                  @"[Native Only] Route: %@ (%@, %.1fms)\nEngages Spatial Audio / HDMI LPCM only for games actively outputting true 5.1/7.1; stereo games remain raw 2.0."),
            aPort, routeBadge, aBufMs > 0 ? aBufMs : 10.7];
    } else {
        self.spatialAudioDescLabel.text = MCLoc(@"【关闭 (2.0)】HAL 垫片直接上报双声道设备，适合假设必须为 2.0 的老旧游戏兼容。",
                                                @"[Off (2.0)] Reports a classic 2.0 stereo device at the HAL shim for maximum compatibility with legacy stereo-only titles.");
    }

    if (sa == 2) {
        self.headTrackingDescLabel.text = MCLoc(@"空间音频已关闭；开启「自动」或「仅原生」并佩戴支持头部追踪的 AirPods 时生效。",
                                                @"Spatial Audio is Off; enable Auto or Native Only with compatible AirPods to use Head Tracking.");
    } else if (!aIos18) {
        self.headTrackingDescLabel.text = MCLoc(@"需要 iOS / iPadOS 18+ 原生 AUSpatialMixer API 支持 AirPods 头部追踪（当前为固定头位空间声场）。",
                                                @"Requires iOS / iPadOS 18+ AUSpatialMixer Head Tracking API (currently using Head-Fixed Spatial Audio).");
    } else if ([aRoute isEqualToString:@"ext_multichannel"] || [aRoute isEqualToString:@"ext_stereo"]) {
        self.headTrackingDescLabel.text = MCLoc(@"当前为 HDMI / 外接音频输出，系统已自动旁路耳机 HRTF 与头部追踪以实现零延迟 LPCM 直通。",
                                                @"External HDMI/USB-C route active; HRTF & Head Tracking are automatically bypassed for zero-latency LPCM.");
    } else {
        self.headTrackingDescLabel.text = self.headTrackingSwitch.isOn
            ? MCLoc(@"【开启】随头部转动实时旋转声场坐标（推荐坐姿/桌面游玩，移动途中建议关闭以防声场漂移）。",
                    @"[On] Rotates the 7.1 soundstage dynamically with head motion via AirPods IMU.")
            : MCLoc(@"【关闭（固定声场）】锁定 7.1 声场面向屏幕中心，动作/竞技游戏方向定位更稳定，零声像漂移。",
                    @"[Off (Fixed)] Locks the 7.1 soundstage centered to the screen for consistent directional cues.");
    }

    if (self.hapticsHwLabel) {
        self.hapticsHwLabel.text = [NSString stringWithFormat:@"%@: %@",
                                    MCLoc(@"已识别震动通道", @"Detected Actuator"),
                                    [[MCControllerHaptics shared] activeHardwareSummary]];
    }
    NSDictionary *htap = ShimGetHapticsTelemetry() ?: @{};
    BOOL hasTaptic = [htap[@"supports_taptic"] boolValue];
    long fpRules = [htap[@"fingerprint_rules"] longValue];
    NSString *fpName = htap[@"profile_loaded"] ?: @"";
    NSString *lastSrc = htap[@"last_source"] ?: @"idle";
    NSInteger hapSel = self.hapticsModeSeg.selectedSegmentIndex;
    if (!hasTaptic) {
        self.hapticsDescLabel.text = MCLoc(@"当前设备无内置 Taptic Engine（如 iPad），外接物理蓝牙手柄直接走原生 GCDeviceHaptics。",
                                           @"No built-in Taptic Engine detected (e.g. iPad); external Bluetooth controllers use native GCDeviceHaptics directly.");
    } else if (hapSel == 3) {
        self.hapticsDescLabel.text = MCLoc(@"【关闭】已禁用虚拟手柄 Taptic 震动合成与按键微动（外接物理手柄不受影响）。",
                                           @"[Off] Disables virtual controller Taptic synthesis and button clicks (physical controllers unaffected).");
    } else {
        NSString *fpInfo = (fpRules > 0)
            ? [NSString stringWithFormat:MCLoc(@" · 已加载 %ld 条 .ahap 指纹 (%@)", @" · %ld .ahap rules (%@)"), fpRules, fpName]
            : @"";
        self.hapticsDescLabel.text = [NSString stringWithFormat:
            MCLoc(@"iPhone Taptic Engine 就绪（左低频连续底波 + 右高频瞬态纹理 + 按键瞬态音频窗口兜底%@ · 最近触发: %@）。",
                  @"iPhone Taptic ready (Continuous L-bed + Transient R-texture + Audio-SNR hit gate%@ · Last: %@)."),
            fpInfo, lastSrc];
    }

    [self refreshVPadProfileStatus];
}

- (void)refreshVPadProfileStatus {
    if (!self.vpadProfileStatusLabel) return;
    NSArray<NSDictionary *> *ovList = ShimVirtualPadListGameOverrides();
    BOOL hasGlobalCustom = ShimVirtualPadHasGlobalCustomGeometry();
    self.vpadProfileStatusLabel.text = [NSString stringWithFormat:
        MCLoc(@"全局自定义键位：%@ · 单独配置的游戏：%lu 款",
              @"Global custom keys: %@ · Per-game overrides: %lu"),
        hasGlobalCustom ? MCLoc(@"已调整", @"Customized") : MCLoc(@"默认", @"Default"),
        (unsigned long)ovList.count];
    [self.vpadResetGlobalBtn setTitleText:MCLoc(@"重置全局键位", @"Reset Global Keys") symbolName:@"arrow.counterclockwise"];
    self.vpadResetGlobalBtn.enabled = hasGlobalCustom;
    self.vpadResetGlobalBtn.alpha = hasGlobalCustom ? 1.0 : 0.55;
    [self.vpadManageOverridesBtn setTitleText:[NSString stringWithFormat:
        MCLoc(@"单独配置的游戏 (%lu)", @"Per-Game Layouts (%lu)"), (unsigned long)ovList.count]
                                   symbolName:@"slider.horizontal.3"];
}

- (void)resetGlobalVPadTapped {
    ShimVirtualPadClearGlobalCustomLayout();
    [self refreshVPadProfileStatus];
    if (self.onSettingsChanged) self.onSettingsChanged();
}

- (void)manageVPadOverridesTapped {
    NSArray<NSDictionary *> *ovList = ShimVirtualPadListGameOverrides();
    __weak typeof(self) weakSelf = self;
    NSMutableArray<MCActionMenuItem *> *items = [NSMutableArray new];
    for (NSDictionary *entry in ovList) {
        NSString *gid = entry[@"gameId"] ?: @"";
        NSString *gName = entry[@"gameName"] ?: gid;
        NSString *st = [entry[@"layoutStyle"] ?: @"xbox" uppercaseString];
        NSInteger cnt = [entry[@"customCount"] integerValue];
        NSString *sub = [NSString stringWithFormat:
            MCLoc(@"%@ · %ld 键自定义 → 按 A 恢复跟随全局", @"%@ · %ld custom → Press A to Follow Global"),
            st, (long)cnt];
        [items addObject:[MCActionMenuItem itemWithTitle:gName
                                                subtitle:sub
                                              symbolName:@"gamecontroller"
                                             destructive:NO
                                                 handler:^{
            ShimVirtualPadClearGameOverride(gid);
            [weakSelf refreshVPadProfileStatus];
            [weakSelf refreshFocusHighlight];
            if (weakSelf.onSettingsChanged) weakSelf.onSettingsChanged();
        }]];
    }
    if (ovList.count > 1) {
        [items addObject:[MCActionMenuItem itemWithTitle:MCLoc(@"全部恢复跟随全局", @"Clear All Overrides")
                                                subtitle:MCLoc(@"移除所有游戏的独立手柄配置", @"Reset all per-game custom pad profiles")
                                              symbolName:@"arrow.counterclockwise"
                                             destructive:YES
                                                 handler:^{
            ShimVirtualPadClearAllGameOverrides();
            [weakSelf refreshVPadProfileStatus];
            [weakSelf refreshFocusHighlight];
            if (weakSelf.onSettingsChanged) weakSelf.onSettingsChanged();
        }]];
    }
    [items addObject:[MCActionMenuItem itemWithTitle:MCLoc(@"返回控制中心", @"Back to Control Center")
                                            subtitle:ovList.count ? nil : MCLoc(@"暂无单独配置的游戏，所有游戏均继承全局默认布局", @"No per-game overrides yet; all games follow Global Default")
                                          symbolName:@"xmark.circle"
                                         destructive:NO
                                             handler:^{}]];

    MCActionMenuViewController *menu = [MCActionMenuViewController new];
    menu.menuTitle = MCLoc(@"单独配置虚拟手柄的游戏", @"Per-Game Virtual Gamepad Layouts");
    menu.menuSubtitle = ovList.count
        ? MCLoc(@"↑↓ 选择游戏 · A 恢复跟随全局 · B 返回", @"↑↓ Select · A Restore Global · B Back")
        : MCLoc(@"在游戏内打开「编辑按键布局」切换为「仅此游戏」即可创建独立配置", @"Toggle Per-Game inside in-game Edit Pad Layout to create an override");
    menu.items = items;
    menu.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:menu animated:YES completion:nil];
}

- (NSArray<MCFocusRow *> *)allFocusRowsAcrossTabs {
    NSMutableArray<MCFocusRow *> *all = [NSMutableArray new];
    for (NSArray<MCFocusRow *> *tab in self.tabFocusItems) {
        [all addObjectsFromArray:tab];
    }
    return all;
}

- (NSArray<MCFocusRow *> *)availableFocusRowsForActiveTab {
    if (self.activeTab < 0 || self.activeTab >= (NSInteger)self.tabFocusItems.count) return @[];
    NSMutableArray<MCFocusRow *> *avail = [NSMutableArray new];
    for (MCFocusRow *r in self.tabFocusItems[(NSUInteger)self.activeTab]) {
        if (MCFocusRowIsAvailable(r, self.scrollView)) {
            [avail addObject:r];
        }
    }
    return avail;
}

- (void)refreshFocusHighlight {
    BOOL hasHW = [[MCGamepadNavigator shared] isHardwareNavigationActive];
    NSArray<MCFocusRow *> *avail = [self availableFocusRowsForActiveTab];
    if (avail.count > 0) {
        self.focusedRow = MAX(0, MIN((NSInteger)avail.count - 1, self.focusedRow));
    } else {
        self.focusedRow = 0;
    }
    MCFocusRow *cur = (avail.count > 0) ? avail[(NSUInteger)self.focusedRow] : nil;
    if (cur && cur.kind == MCFocusRowKindButtons) {
        NSArray<MCGlassButton *> *btns = MCFocusRowActiveButtons(cur, self.scrollView);
        self.focusedSubIndex = btns.count ? MAX(0, MIN((NSInteger)btns.count - 1, self.focusedSubIndex)) : 0;
    } else {
        self.focusedSubIndex = 0;
    }
    MCApplyFocusAppearanceToRows([self allFocusRowsAcrossTabs], cur, self.focusedSubIndex, self.scrollView, hasHW, [self effectiveAccent]);
}

- (void)handleGamepadAction:(MCGamepadAction)action {
    if (action == MCGamepadActionLB) {
        if (self.activeTab > 0) {
            MCHapticSelection();
            [self selectTabIndex:self.activeTab - 1];
        }
        return;
    } else if (action == MCGamepadActionRB) {
        if (self.activeTab + 1 < (NSInteger)self.tabPages.count) {
            MCHapticSelection();
            [self selectTabIndex:self.activeTab + 1];
        }
        return;
    } else if (action == MCGamepadActionBack || action == MCGamepadActionMenu) {
        [self closeModal];
        return;
    }

    NSArray<MCFocusRow *> *avail = [self availableFocusRowsForActiveTab];
    if (!avail.count) return;
    self.focusedRow = MAX(0, MIN((NSInteger)avail.count - 1, self.focusedRow));

    if (action == MCGamepadActionUp) {
        if (self.focusedRow > 0) {
            self.focusedRow -= 1;
            MCFocusRow *nextRow = avail[(NSUInteger)self.focusedRow];
            self.focusedSubIndex = nextRow.defaultSubIndexBlock ? nextRow.defaultSubIndexBlock() : 0;
            MCHapticSelection();
            [self refreshFocusHighlight];
            MCScrollFocusedRowToVisible(self.scrollView, nextRow, self.focusedSubIndex, (self.focusedRow == 0), YES);
        }
        return;
    } else if (action == MCGamepadActionDown) {
        if (self.focusedRow + 1 < (NSInteger)avail.count) {
            self.focusedRow += 1;
            MCFocusRow *nextRow = avail[(NSUInteger)self.focusedRow];
            self.focusedSubIndex = nextRow.defaultSubIndexBlock ? nextRow.defaultSubIndexBlock() : 0;
            MCHapticSelection();
            [self refreshFocusHighlight];
            MCScrollFocusedRowToVisible(self.scrollView, nextRow, self.focusedSubIndex, NO, YES);
        }
        return;
    }

    MCFocusRow *cur = avail[(NSUInteger)self.focusedRow];
    if (cur.kind == MCFocusRowKindButtons) {
        NSArray<MCGlassButton *> *btns = MCFocusRowActiveButtons(cur, self.scrollView);
        if (!btns.count) return;
        self.focusedSubIndex = MAX(0, MIN((NSInteger)btns.count - 1, self.focusedSubIndex));
        if (action == MCGamepadActionLeft) {
            if (self.focusedSubIndex > 0) {
                self.focusedSubIndex -= 1;
                MCHapticSelection();
                [self refreshFocusHighlight];
                MCScrollFocusedRowToVisible(self.scrollView, cur, self.focusedSubIndex, (self.focusedRow == 0), YES);
            }
        } else if (action == MCGamepadActionRight) {
            if (self.focusedSubIndex + 1 < (NSInteger)btns.count) {
                self.focusedSubIndex += 1;
                MCHapticSelection();
                [self refreshFocusHighlight];
                MCScrollFocusedRowToVisible(self.scrollView, cur, self.focusedSubIndex, (self.focusedRow == 0), YES);
            }
        } else if (action == MCGamepadActionConfirm) {
            MCHapticImpact(UIImpactFeedbackStyleLight);
            [btns[(NSUInteger)self.focusedSubIndex] sendActionsForControlEvents:UIControlEventTouchUpInside];
            [self refreshFocusHighlight];
        }
    } else if (cur.kind == MCFocusRowKindSegment && cur.segment) {
        UISegmentedControl *seg = cur.segment;
        NSInteger n = (NSInteger)seg.numberOfSegments;
        if (n <= 0) return;
        NSInteger curIdx = MAX(0, MIN(n - 1, seg.selectedSegmentIndex));
        NSInteger nextIdx = curIdx;
        if (action == MCGamepadActionLeft) {
            nextIdx = MAX(0, curIdx - 1);
        } else if (action == MCGamepadActionRight) {
            nextIdx = MIN(n - 1, curIdx + 1);
        } else if (action == MCGamepadActionConfirm) {
            nextIdx = (curIdx + 1) % n;
        }
        if (nextIdx != curIdx) {
            seg.selectedSegmentIndex = nextIdx;
            MCHapticSelection();
            [seg sendActionsForControlEvents:UIControlEventValueChanged];
            [self refreshFocusHighlight];
            NSArray<MCFocusRow *> *postAvail = [self availableFocusRowsForActiveTab];
            if (self.focusedRow < (NSInteger)postAvail.count) {
                MCScrollFocusedRowToVisible(self.scrollView, postAvail[(NSUInteger)self.focusedRow], self.focusedSubIndex, (self.focusedRow == 0), YES);
            }
        }
    } else if (cur.kind == MCFocusRowKindSwitch && cur.toggleSwitch) {
        UISwitch *sw = cur.toggleSwitch;
        BOOL curOn = sw.isOn;
        BOOL nextOn = curOn;
        if (action == MCGamepadActionConfirm) nextOn = !curOn;
        else if (action == MCGamepadActionLeft) nextOn = NO;
        else if (action == MCGamepadActionRight) nextOn = YES;
        if (nextOn != curOn) {
            [sw setOn:nextOn animated:YES];
            MCHapticSelection();
            [sw sendActionsForControlEvents:UIControlEventValueChanged];
            [self refreshFocusHighlight];
        }
    }
}

- (NSDictionary *)debugGamepadFocusSnapshot {
    return MCBuildFocusSnapshot(@"control_center",
                                self.activeTab,
                                [self availableFocusRowsForActiveTab],
                                self.focusedRow,
                                self.focusedSubIndex,
                                self.scrollView);
}

- (void)refreshUpdateRowWithSnapshot:(NSDictionary *)snap {
    NSString *cur = MCCurrentAppVersion();
    NSString *ch = MCUpdateChannel();
    NSString *chZh = [ch isEqualToString:@"beta"] ? @"抢先版 (Beta)" : @"稳定版 (Stable)";
    NSString *chEn = [ch isEqualToString:@"beta"] ? @"Beta" : @"Stable";
    NSString *relUrl = [snap[@"release_url"] isKindOfClass:NSString.class]
        ? snap[@"release_url"]
        : @"https://github.com/fwordnvidia/MachBox/releases";
    self.cachedUpdateURL = relUrl;

    NSString *latestTag = [snap[@"latest_tag"] isKindOfClass:NSString.class] ? snap[@"latest_tag"] : @"";
    BOOL avail = [snap[@"update_available"] boolValue];
    NSString *err = [snap[@"error"] isKindOfClass:NSString.class] ? snap[@"error"] : @"";
    if (avail && latestTag.length) {
        self.updateStatusLabel.text = [NSString stringWithFormat:
            MCLoc(@"发现 %@ 通道新版本：%@（当前 v%@）", @"New %@ release found: %@ (current v%@)"),
            chZh, latestTag, cur];
        self.updateStatusLabel.textColor = [self effectiveAccent];
        self.updateOpenBtn.hidden = NO;
    } else if (latestTag.length) {
        self.updateStatusLabel.text = [NSString stringWithFormat:
            MCLoc(@"当前 v%@ 已是 %@ 通道最新（最近检测: %@）", @"Up to date on %@ channel: v%@ (latest: %@)"),
            cur, chZh, latestTag];
        self.updateStatusLabel.textColor = [UIColor colorWithWhite:0.74 alpha:1.0];
        self.updateOpenBtn.hidden = YES;
    } else if (err.length) {
        self.updateStatusLabel.text = [NSString stringWithFormat:
            MCLoc(@"版本检测暂不可用：%@", @"Update check unavailable: %@"), err];
        self.updateStatusLabel.textColor = [UIColor colorWithWhite:0.74 alpha:1.0];
        self.updateOpenBtn.hidden = YES;
    } else {
        self.updateStatusLabel.text = [NSString stringWithFormat:
            MCLoc(@"当前 v%@ · 订阅通道：%@（启动自动检测，也可点下方立即检查）", @"Current v%@ · Channel: %@ (auto-checks on launch)"),
            cur, chEn];
        self.updateStatusLabel.textColor = [UIColor colorWithWhite:0.74 alpha:1.0];
        self.updateOpenBtn.hidden = YES;
    }
}

- (void)updateChannelChanged:(UISegmentedControl *)seg {
    MCSetUpdateChannel(seg.selectedSegmentIndex == 1 ? @"beta" : @"stable");
    [self checkUpdatesTapped];
}

- (void)checkUpdatesTapped {
    self.updateStatusLabel.text = MCLoc(@"正在向 GitHub Releases 查询最新版本...", @"Checking GitHub Releases...");
    __weak typeof(self) weakSelf = self;
    MCCheckUpdatesAsync(YES, ^(NSDictionary *result) {
        [weakSelf refreshUpdateRowWithSnapshot:result];
    });
}

- (void)openUpdateDownloadTapped {
    NSString *urlStr = self.cachedUpdateURL.length
        ? self.cachedUpdateURL
        : @"https://github.com/fwordnvidia/MachBox/releases";
    NSURL *u = [NSURL URLWithString:urlStr];
    if (u) {
        [UIApplication.sharedApplication openURL:u options:@{} completionHandler:nil];
    }
}

- (void)languageSegmentChanged:(UISegmentedControl *)seg {
    NSArray<NSString *> *lKeys = [self.class langKeys];
    NSInteger li = MAX(0, MIN((NSInteger)lKeys.count - 1, seg.selectedSegmentIndex));
    MCSetAppLanguageMode(lKeys[(NSUInteger)li]);
    [self settingsChanged];
    if (self.onLanguageChanged) {
        self.onLanguageChanged(self.tabSeg.selectedSegmentIndex);
    }
}

- (void)onTapTestLeftHaptics {
    [[MCControllerHaptics shared] playLeftMotorTestPulse];
}

- (void)onTapTestRightHaptics {
    [[MCControllerHaptics shared] playRightMotorTestPulse];
}

- (void)onTapTestDualHaptics {
    [[MCControllerHaptics shared] playDualVisceralTestPulse];
}

- (UILabel *)bbSectionLabel:(NSString *)text {
    UILabel *l = [UILabel new];
    l.text = text;
    l.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightBold];
    l.textColor = UIColor.whiteColor;
    l.numberOfLines = 0;
    return l;
}

- (UISegmentedControl *)bbSegmented:(NSArray<NSString *> *)items action:(SEL)action {
    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:items];
    seg.selectedSegmentTintColor = [self effectiveAccent];
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]}
                       forState:UIControlStateNormal];
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor}
                       forState:UIControlStateSelected];
    [seg addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    return seg;
}

- (UIView *)bbSwitchRow:(NSString *)title toggle:(UISwitch *)sw {
    UIStackView *r = [UIStackView new];
    r.axis = UILayoutConstraintAxisHorizontal;
    r.alignment = UIStackViewAlignmentCenter;
    r.spacing = 8.0;
    UILabel *l = [UILabel new];
    l.text = title;
    l.font = [UIFont systemFontOfSize:13.0];
    l.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    l.numberOfLines = 0;
    [l setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [r addArrangedSubview:l];
    [r addArrangedSubview:sw];
    return r;
}

- (UIButton *)bbActionButton:(NSString *)title symbol:(NSString *)symbol action:(SEL)action destructive:(BOOL)destructive {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = title;
    if (symbol.length) {
        cfg.image = [UIImage systemImageNamed:symbol];
        cfg.imagePadding = 6.0;
    }
    cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *inAttr) {
        NSMutableDictionary *m = [inAttr mutableCopy];
        m[NSFontAttributeName] = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
        return m;
    };
    cfg.baseForegroundColor = UIColor.whiteColor;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(8, 9, 8, 9);
    cfg.background.backgroundColor = destructive
        ? [UIColor colorWithRed:0.64 green:0.16 blue:0.16 alpha:0.74]
        : [UIColor colorWithWhite:1.0 alpha:0.12];
    cfg.background.cornerRadius = 9.0;
    b.configuration = cfg;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)buildBloodbornePageIntoStack:(UIStackView *)page {
    page.accessibilityIdentifier = @"mc_bloodborne_settings_page";
    UILabel *intro = [UILabel new];
    intro.text = MCLoc(@"《血源诅咒》引擎与补丁。所有控件即时读写同一份 machbox_bb_profile.json，并保留其他游戏共用的控制中心分页。",
                       @"Bloodborne engine & patches. Every control reads and writes the same machbox_bb_profile.json, while the other shared Control Center tabs stay intact.");
    intro.font = [UIFont systemFontOfSize:12.0];
    intro.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    intro.numberOfLines = 0;
    [page addArrangedSubview:intro];

    if (!self.bbDataDir.length) {
        UILabel *empty = [UILabel new];
        empty.text = MCLoc(@"请先在游戏库选中《血源诅咒》（bb_native），再从“控制中心”进入此分页。",
                           @"Select Bloodborne (bb_native) in the library, then open this tab from the Control Center.");
        empty.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
        empty.textColor = [UIColor colorWithWhite:0.82 alpha:1.0];
        empty.numberOfLines = 0;
        UIView *emptyCard = [self wrapGlassRow:empty];
        [page addArrangedSubview:emptyCard];
        return;
    }

    /* ---------------- G1: performance, resolution, JIT, HDR ---------------- */
    UIStackView *g1 = [UIStackView new];
    g1.axis = UILayoutConstraintAxisVertical;
    g1.spacing = 8.0;
    [g1 addArrangedSubview:[self bbSectionLabel:MCLoc(@"G1 · 性能与 JIT", @"G1 · Performance & JIT")]];

    UILabel *summary = [UILabel new];
    summary.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightSemibold];
    summary.textColor = [self effectiveAccent];
    summary.numberOfLines = 0;
    [g1 addArrangedSubview:summary];
    self.bbSummaryLabel = summary;

    self.bbCpuSeg = [self bbSegmented:@[MCLoc(@"⚡ 自动混合 JIT", @"⚡ Auto JIT"), MCLoc(@"🔥 强制混合 JIT", @"🔥 Force JIT"), MCLoc(@"🛡 纯静态", @"🛡 Pure Static")]
                               action:@selector(bbControlChanged:)];
    self.bbCpuSeg.accessibilityIdentifier = @"bb_settings_cpu_mode";
    [g1 addArrangedSubview:self.bbCpuSeg];

    UILabel *wg = [UILabel new];
    wg.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    wg.numberOfLines = 0;
    [g1 addArrangedSubview:wg];
    self.bbWgLabel = wg;
    UIButton *wiz = [self bbActionButton:MCLoc(@"⚡ 打开 JIT 向导 / 本机 WireGuard", @"⚡ Open JIT Wizard / Local WireGuard") symbol:@"bolt.fill" action:@selector(bbOpenJitWizard) destructive:NO];
    wiz.accessibilityIdentifier = @"bb_settings_jit_wizard";
    [g1 addArrangedSubview:wiz];

    UILabel *presetTitle = [UILabel new];
    presetTitle.text = MCLoc(@"MetalFX 超分档", @"MetalFX Upscale Preset");
    presetTitle.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    presetTitle.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    [g1 addArrangedSubview:presetTitle];
    self.bbPresetSeg = [self bbSegmented:@[
        MCLoc(@"360p", @"360p"),
        MCLoc(@"540p", @"540p"),
        MCLoc(@"720p", @"720p"),
        MCLoc(@"1080p", @"1080p"),
        MCLoc(@"视网膜", @"Retina"),
    ]
                                 action:@selector(bbControlChanged:)];
    self.bbPresetSeg.apportionsSegmentWidthsByContent = YES;
    UIFont *bbPresetFont = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
    [self.bbPresetSeg setTitleTextAttributes:@{
        NSFontAttributeName: bbPresetFont,
        NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0],
    } forState:UIControlStateNormal];
    [self.bbPresetSeg setTitleTextAttributes:@{
        NSFontAttributeName: bbPresetFont,
        NSForegroundColorAttributeName: UIColor.blackColor,
    } forState:UIControlStateSelected];
    if (!self.bbHighMemoryAvailable) {
        for (NSUInteger i = 0; i < 5; i++) {
            [self.bbPresetSeg setEnabled:NO forSegmentAtIndex:i];
        }
    }
    self.bbPresetSeg.accessibilityIdentifier = @"bb_settings_preset";
    [g1 addArrangedSubview:self.bbPresetSeg];
    self.bbPresetHintLabel = [UILabel new];
    self.bbPresetHintLabel.font = [UIFont systemFontOfSize:10.5];
    self.bbPresetHintLabel.textColor = [UIColor colorWithWhite:0.70 alpha:1.0];
    self.bbPresetHintLabel.numberOfLines = 0;
    [g1 addArrangedSubview:self.bbPresetHintLabel];

    self.bbFiSwitch = [UISwitch new];
    [self.bbFiSwitch addTarget:self action:@selector(bbControlChanged:) forControlEvents:UIControlEventValueChanged];
    self.bbFiSwitch.accessibilityIdentifier = @"bb_settings_metalfx_fi";
    [g1 addArrangedSubview:[self bbSwitchRow:MCLoc(@"MetalFX 2× 插帧 (帧生成)", @"MetalFX 2× Frame Interpolation") toggle:self.bbFiSwitch]];

    UILabel *casTitle = [UILabel new];
    casTitle.text = MCLoc(@"CAS 锐化", @"CAS Sharpen");
    casTitle.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    casTitle.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    [g1 addArrangedSubview:casTitle];
    self.bbCasSeg = [self bbSegmented:@[MCLoc(@"关", @"Off"), MCLoc(@"标准", @"Std"), MCLoc(@"清晰", @"Crisp")] action:@selector(bbControlChanged:)];
    self.bbCasSeg.accessibilityIdentifier = @"bb_settings_cas_sharpen";
    [g1 addArrangedSubview:self.bbCasSeg];

    UILabel *fpsTitle = [UILabel new];
    fpsTitle.text = MCLoc(@"帧率上限", @"Frame Rate Limit");
    fpsTitle.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    fpsTitle.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    [g1 addArrangedSubview:fpsTitle];
    self.bbFpsSeg = [self bbSegmented:@[MCLoc(@"30", @"30"), MCLoc(@"60", @"60"), MCLoc(@"无限制", @"Unlimited")] action:@selector(bbControlChanged:)];
    self.bbFpsSeg.accessibilityIdentifier = @"bb_settings_fps_limit";
    [g1 addArrangedSubview:self.bbFpsSeg];

    UILabel *hdrTitle = [UILabel new];
    hdrTitle.text = MCLoc(@"色彩模式", @"Color Mode");
    hdrTitle.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    hdrTitle.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    [g1 addArrangedSubview:hdrTitle];
    self.bbHdrSeg = [self bbSegmented:@[MCLoc(@"SDR（推荐）", @"SDR (Recommended)"), @"NHDR 64-bit", @"Pumbo 64-bit", @"BT.2446A 64-bit"]
                               action:@selector(bbControlChanged:)];
    self.bbHdrSeg.accessibilityIdentifier = @"bb_settings_hdr_mode";
    [g1 addArrangedSubview:self.bbHdrSeg];
    UILabel *hdrWarn = [UILabel new];
    hdrWarn.text = MCLoc(@"Auto-HDR 使用 64-bit RGBA16Float 输出（约 2× 像素带宽），高发热；推荐 SDR，高温时自动回退。",
                         @"Auto-HDR uses 64-bit RGBA16Float output (~2x pixel bandwidth) and runs hot; SDR recommended, with thermal fallback.");
    hdrWarn.font = [UIFont systemFontOfSize:10.5];
    hdrWarn.textColor = [UIColor colorWithRed:1.0 green:0.72 blue:0.30 alpha:1.0];
    hdrWarn.numberOfLines = 0;
    [g1 addArrangedSubview:hdrWarn];

    self.bbAudioSeg = [self bbSegmented:@[MCLoc(@"立体声 2.0", @"Stereo 2.0"), MCLoc(@"原生 7.1 空间音频", @"Native 7.1 Spatial")] action:@selector(bbControlChanged:)];
    self.bbAudioSeg.accessibilityIdentifier = @"bb_settings_audio_mode";
    [g1 addArrangedSubview:self.bbAudioSeg];
    self.bbAspectSeg = [self bbSegmented:@[MCLoc(@"16:9 标准", @"16:9 Standard"), MCLoc(@"全屏超宽 Auto", @"Full Ultrawide Auto")] action:@selector(bbControlChanged:)];
    self.bbAspectSeg.accessibilityIdentifier = @"bb_settings_aspect";
    [g1 addArrangedSubview:self.bbAspectSeg];
    self.bbSwapOxSwitch = [UISwitch new];
    [self.bbSwapOxSwitch addTarget:self action:@selector(bbControlChanged:) forControlEvents:UIControlEventValueChanged];
    [g1 addArrangedSubview:[self bbSwitchRow:MCLoc(@"O / X 确认键互换", @"Swap O / X Confirm") toggle:self.bbSwapOxSwitch]];
    UIView *g1Card = [self wrapGlassRow:g1];
    [page addArrangedSubview:g1Card];

    /* ---------------- G2: original launcher effects & patches ---------------- */
    UIStackView *g2 = [UIStackView new];
    g2.axis = UILayoutConstraintAxisVertical;
    g2.spacing = 8.0;
    [g2 addArrangedSubview:[self bbSectionLabel:MCLoc(@"G2 · 原启动器特效与补丁", @"G2 · Launcher Effects & Patches")]];
    NSArray<NSDictionary *> *fxList = @[
        @{@"bit": @(BB_MACHBOX_FX_SKIP_INTRO), @"title": MCLoc(@"跳过开场动画", @"Skip Opening Cinematics")},
        @{@"bit": @(BB_MACHBOX_FX_MOTION_BLUR), @"title": MCLoc(@"动态模糊 (Motion Blur)", @"Motion Blur")},
        @{@"bit": @(BB_MACHBOX_FX_CA), @"title": MCLoc(@"色差 (Chromatic Aberration)", @"Chromatic Aberration")},
        @{@"bit": @(BB_MACHBOX_FX_DOF), @"title": MCLoc(@"景深 (Depth of Field)", @"Depth of Field")},
        @{@"bit": @(BB_MACHBOX_FX_SSAO), @"title": MCLoc(@"环境光遮蔽 (SSAO)", @"SSAO")},
        @{@"bit": @(BB_MACHBOX_FX_SSR), @"title": MCLoc(@"屏幕空间反射 (SSR)", @"Screen-Space Reflections")},
        @{@"bit": @(BB_MACHBOX_FX_BLOOM), @"title": MCLoc(@"泛光辉光 (Bloom)", @"Bloom")},
        @{@"bit": @(BB_MACHBOX_FX_GAME_AA), @"title": MCLoc(@"游戏内抗锯齿 (Game AA)", @"Game Anti-Aliasing")},
        @{@"bit": @(BB_MACHBOX_FX_FILM_GRAIN), @"title": MCLoc(@"胶片颗粒 (Film Grain)", @"Film Grain")},
        @{@"bit": @(BB_MACHBOX_FX_DYNAMIC_SHADOWS), @"title": MCLoc(@"动态阴影 (Dynamic Shadows)", @"Dynamic Shadows")},
        @{@"bit": @(BB_MACHBOX_FX_SHARPEN), @"title": MCLoc(@"MetalFX 锐化 (Sharpen)", @"MetalFX Sharpen")},
    ];
    for (NSDictionary *fx in fxList) {
        UISwitch *sw = [UISwitch new];
        sw.tag = [fx[@"bit"] integerValue];
        sw.accessibilityIdentifier = [NSString stringWithFormat:@"bb_settings_fx_%ld", (long)sw.tag];
        [sw addTarget:self action:@selector(bbControlChanged:) forControlEvents:UIControlEventValueChanged];
        [self.bbFxSwitches addObject:sw];
        [g2 addArrangedSubview:[self bbSwitchRow:fx[@"title"] toggle:sw]];
    }
    UILabel *lodTitle = [UILabel new];
    lodTitle.text = MCLoc(@"Model LOD（4 档）", @"Model LOD (4 levels)");
    lodTitle.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    lodTitle.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    [g2 addArrangedSubview:lodTitle];
    self.bbLodSeg = [self bbSegmented:@[MCLoc(@"极高 -2", @"Ultra -2"), MCLoc(@"默认 0", @"Default 0"), MCLoc(@"中 +1", @"Med +1"), MCLoc(@"低 +2", @"Low +2")]
                               action:@selector(bbControlChanged:)];
    self.bbLodSeg.accessibilityIdentifier = @"bb_settings_model_lod";
    [g2 addArrangedSubview:self.bbLodSeg];
    UILabel *skipNote = [UILabel new];
    skipNote.text = MCLoc(@"“跳过开场动画”在启动时由引擎应用（下次启动生效），这里会立即保存到同一 profile。",
                          @"Skip Opening Cinematics is applied by the engine at launch (next start); it is saved immediately to the shared profile.");
    skipNote.font = [UIFont systemFontOfSize:10.5];
    skipNote.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    skipNote.numberOfLines = 0;
    [g2 addArrangedSubview:skipNote];
    UIView *g2Card = [self wrapGlassRow:g2];
    [page addArrangedSubview:g2Card];

    /* ---------------- G3: controls, haptics, version & saves ---------------- */
    UIStackView *g3 = [UIStackView new];
    g3.axis = UILayoutConstraintAxisVertical;
    g3.spacing = 8.0;
    [g3 addArrangedSubview:[self bbSectionLabel:MCLoc(@"G3 · 操控 / 震动 / 存档与信息", @"G3 · Controls / Haptics / Saves & Info")]];
    self.bbTouchSwitch = [UISwitch new];
    [self.bbTouchSwitch addTarget:self action:@selector(bbControlChanged:) forControlEvents:UIControlEventValueChanged];
    self.bbTouchSwitch.accessibilityIdentifier = @"bb_settings_touch_controls";
    [g3 addArrangedSubview:[self bbSwitchRow:MCLoc(@"屏幕虚拟触控手柄默认显示", @"Show On-Screen Virtual Gamepad") toggle:self.bbTouchSwitch]];
    self.bbAutoHideVPadSwitch = [UISwitch new];
    [self.bbAutoHideVPadSwitch addTarget:self action:@selector(bbControlChanged:) forControlEvents:UIControlEventValueChanged];
    self.bbAutoHideVPadSwitch.accessibilityIdentifier = @"bb_settings_auto_hide_vpad";
    [g3 addArrangedSubview:[self bbSwitchRow:MCLoc(@"连上手柄自动隐藏虚拟手柄", @"Auto-Hide When Controller Connected") toggle:self.bbAutoHideVPadSwitch]];

    UILabel *padLbl = [UILabel new];
    padLbl.font = [UIFont systemFontOfSize:12.5];
    padLbl.textColor = [UIColor colorWithWhite:0.88 alpha:1.0];
    padLbl.numberOfLines = 0;
    padLbl.text = [NSString stringWithFormat:MCLoc(@"已连接手柄: %@", @"Connected controller: %@"), [[MCGamepadBus shared] connectedControllersSummary]];
    [g3 addArrangedSubview:padLbl];

    UILabel *hapHw = [UILabel new];
    hapHw.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightSemibold];
    hapHw.textColor = [self effectiveAccent];
    hapHw.numberOfLines = 0;
    [g3 addArrangedSubview:hapHw];
    self.bbHapHwLabel = hapHw;
    self.bbHapSeg = [self bbSegmented:@[MCLoc(@"触感自动", @"Auto"), MCLoc(@"仅原生", @"Native"), MCLoc(@"音频加强", @"Audio"), MCLoc(@"关闭", @"Off")]
                               action:@selector(bbControlChanged:)];
    self.bbHapSeg.accessibilityIdentifier = @"bb_settings_haptics_mode";
    [g3 addArrangedSubview:self.bbHapSeg];
    self.bbHapStrengthSeg = [self bbSegmented:@[MCLoc(@"弱 55%", @"Low 55%"), MCLoc(@"中 85%", @"Med 85%"), MCLoc(@"强 100%", @"High 100%")]
                                       action:@selector(bbControlChanged:)];
    [g3 addArrangedSubview:self.bbHapStrengthSeg];

    UIStackView *testRow = [UIStackView new];
    testRow.axis = UILayoutConstraintAxisHorizontal;
    testRow.distribution = UIStackViewDistributionFillEqually;
    testRow.spacing = 6.0;
    [testRow addArrangedSubview:[self bbActionButton:MCLoc(@"测试左马达", @"Test Left") symbol:nil action:@selector(bbTestHapticsLeft) destructive:NO]];
    [testRow addArrangedSubview:[self bbActionButton:MCLoc(@"测试右马达", @"Test Right") symbol:nil action:@selector(bbTestHapticsRight) destructive:NO]];
    [testRow addArrangedSubview:[self bbActionButton:MCLoc(@"测试双震", @"Test Dual") symbol:nil action:@selector(bbTestHapticsDual) destructive:NO]];
    [g3 addArrangedSubview:testRow];

    UIStackView *ns2Row = [UIStackView new];
    ns2Row.axis = UILayoutConstraintAxisHorizontal;
    ns2Row.alignment = UIStackViewAlignmentCenter;
    ns2Row.spacing = 8.0;
    UILabel *ns2 = [UILabel new];
    ns2.font = [UIFont systemFontOfSize:11.5];
    ns2.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    ns2.numberOfLines = 0;
    [ns2Row addArrangedSubview:ns2];
    self.bbNs2Label = ns2;
    [ns2Row addArrangedSubview:[self bbActionButton:MCLoc(@"扫描 Switch 2", @"Scan NS2BLE") symbol:nil action:@selector(bbScanNs2) destructive:NO]];
    [g3 addArrangedSubview:ns2Row];

    UILabel *ver = [UILabel new];
    ver.font = [UIFont monospacedSystemFontOfSize:12.0 weight:UIFontWeightSemibold];
    ver.textColor = [UIColor colorWithWhite:0.90 alpha:1.0];
    ver.numberOfLines = 0;
    ver.text = BBMachBoxGameInfoLine(self.bbDataDir);
    [g3 addArrangedSubview:ver];
    self.bbVersionLabel = ver;

    UIButton *backup = [self bbActionButton:MCLoc(@"💾 备份 / 导出并分享血源存档", @"💾 Backup / Export & Share Bloodborne Saves") symbol:@"square.and.arrow.up" action:@selector(bbShareSavesTapped) destructive:NO];
    backup.accessibilityIdentifier = @"bb_settings_backup_saves";
    [g3 addArrangedSubview:backup];
    UILabel *status = [UILabel new];
    status.font = [UIFont systemFontOfSize:10.5];
    status.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    status.numberOfLines = 0;
    status.text = MCLoc(@"打包 user/savedata 为 ZIP 并调起系统分享；目录不存在或为空时会提示。", @"Zips user/savedata into a ZIP and opens the share sheet; reports missing or empty saves.");
    [g3 addArrangedSubview:status];
    self.bbBackupStatusLabel = status;

    UIStackView *mbscRow = [UIStackView new];
    mbscRow.axis = UILayoutConstraintAxisHorizontal;
    mbscRow.spacing = 8;
    mbscRow.distribution = UIStackViewDistributionFillEqually;
    UIButton *expMbsc = [self bbActionButton:MCLoc(@"导出着色器包", @"Export .mbsc") symbol:@"shippingbox" action:@selector(bbExportMbscTapped) destructive:NO];
    expMbsc.accessibilityIdentifier = @"bb_settings_export_mbsc";
    UIButton *impMbsc = [self bbActionButton:MCLoc(@"导入预热包", @"Import .mbsc") symbol:@"arrow.down.doc" action:@selector(bbImportMbscTapped) destructive:NO];
    impMbsc.accessibilityIdentifier = @"bb_settings_import_mbsc";
    [mbscRow addArrangedSubview:expMbsc];
    [mbscRow addArrangedSubview:impMbsc];
    [g3 addArrangedSubview:mbscRow];
    UILabel *mbscSt = [UILabel new];
    mbscSt.font = [UIFont systemFontOfSize:10.5];
    mbscSt.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    mbscSt.numberOfLines = 0;
    mbscSt.text = MCLoc(@"将 MetalBinaryArchive 打包/解包为 shader_warmup.mbsc（严格校验 GPU 架构与构建版本）。",
                        @"Packs/unpacks MetalBinaryArchive as shader_warmup.mbsc (strict GPU & build check).");
    [g3 addArrangedSubview:mbscSt];
    self.bbMbscStatusLabel = mbscSt;
    UIView *g3Card = [self wrapGlassRow:g3];
    [page addArrangedSubview:g3Card];

    /* Gamepad focus rows for the new tab. */
    [self.bbFocusRows addObjectsFromArray:@[
        [MCFocusRow segmentRowWithId:@"bb_cpu_mode" card:g1Card segment:self.bbCpuSeg firstInCard:YES],
        [MCFocusRow segmentRowWithId:@"bb_preset" card:g1Card segment:self.bbPresetSeg firstInCard:YES],
        [MCFocusRow switchRowWithId:@"bb_metalfx_fi" card:g1Card toggle:self.bbFiSwitch firstInCard:YES],
        [MCFocusRow segmentRowWithId:@"bb_cas_sharpen" card:g1Card segment:self.bbCasSeg firstInCard:YES],
        [MCFocusRow segmentRowWithId:@"bb_fps_limit" card:g1Card segment:self.bbFpsSeg firstInCard:YES],
        [MCFocusRow segmentRowWithId:@"bb_hdr_mode" card:g1Card segment:self.bbHdrSeg firstInCard:YES],
        [MCFocusRow segmentRowWithId:@"bb_audio_mode" card:g1Card segment:self.bbAudioSeg firstInCard:YES],
        [MCFocusRow segmentRowWithId:@"bb_aspect" card:g1Card segment:self.bbAspectSeg firstInCard:YES],
        [MCFocusRow switchRowWithId:@"bb_swap_ox" card:g1Card toggle:self.bbSwapOxSwitch firstInCard:YES],
        [MCFocusRow segmentRowWithId:@"bb_haptics_mode" card:g3Card segment:self.bbHapSeg firstInCard:YES],
        [MCFocusRow segmentRowWithId:@"bb_haptics_strength" card:g3Card segment:self.bbHapStrengthSeg firstInCard:YES],
        [MCFocusRow segmentRowWithId:@"bb_model_lod" card:g2Card segment:self.bbLodSeg firstInCard:YES],
    ]];
    for (UISwitch *sw in self.bbFxSwitches) {
        [self.bbFocusRows addObject:[MCFocusRow switchRowWithId:[NSString stringWithFormat:@"bb_fx_%ld", (long)sw.tag]
                                                          card:g2Card toggle:sw firstInCard:NO]];
    }
    [self bbRefreshBloodborneUI];
}

- (void)bbRefreshBloodborneUI {
    if (!self.bbSummaryLabel || !self.bbDataDir.length) return;
    BBMachBoxProfile p = self.bbProfile;
    uint32_t rw = 0, rh = 0, ow = 0, oh = 0;
    BBMachBoxComputeDimensions(p.preset, p.aspect_mode, &rw, &rh, &ow, &oh);
    self.bbSummaryLabel.text = [NSString stringWithFormat:@"%ux%u → MetalFX %ux%u · %@ · FI %@",
                                rw, rh, ow, oh,
                                BBMachBoxCpuModeShortTitle(p.cpu_mode),
                                (p.metalfx_fi ? @"ON" : @"Off")];
    NSString *utun = nil;
    BOOL hasUtun = MCBuiltinJITHasActiveLoopbackUtun(&utun);
    if (hasUtun) {
        self.bbWgLabel.text = [NSString stringWithFormat:MCLoc(@"🟢 WireGuard 回环就绪 (%@ · 10.7.0.2)", @"🟢 WireGuard loopback ready (%@ · 10.7.0.2)"), utun ?: @"utun"];
        self.bbWgLabel.textColor = [UIColor colorWithRed:0.35 green:0.92 blue:0.55 alpha:1.0];
    } else {
        self.bbWgLabel.text = MCLoc(@"⚪ 未检测到 10.7.0.2 WireGuard 回环（自动模式会静默降级纯静态）",
                                    @"⚪ 10.7.0.2 WireGuard loopback inactive (Auto silently falls back to Pure Static)");
        self.bbWgLabel.textColor = [UIColor colorWithRed:0.98 green:0.78 blue:0.32 alpha:1.0];
    }
    self.bbCpuSeg.selectedSegmentIndex = (p.cpu_mode == BBProfileCpuModeForceJIT) ? 1
        : ((p.cpu_mode == BBProfileCpuModePureStatic) ? 2 : 0);
    static const BBProfilePreset kBBCCPresetOrder[5] = {
        BBProfilePresetLow1080,
        BBProfilePresetBal1080,
        BBProfilePresetHigh1080,
        BBProfilePresetNative1080,
        BBProfilePresetRet1260,
    };
    NSInteger presetSegIdx = UISegmentedControlNoSegment;
    for (NSInteger i = 0; i < 5; i++) {
        if (kBBCCPresetOrder[i] == p.preset) { presetSegIdx = i; break; }
    }
    self.bbPresetSeg.selectedSegmentIndex = presetSegIdx;
    if (self.bbPresetHintLabel) {
        uint32_t rw = 0, rh = 0, ow = 0, oh = 0;
        BBMachBoxComputeDimensions(p.preset, p.aspect_mode, &rw, &rh, &ow, &oh);
        self.bbPresetHintLabel.text = [NSString stringWithFormat:@"%@ · %u×%u → %u×%u (MetalFX)",
                                       BBMachBoxPresetDisplayTitle(p.preset, self.bbHighMemoryAvailable),
                                       (unsigned)rw, (unsigned)rh, (unsigned)ow, (unsigned)oh];
    }
    self.bbFiSwitch.on = (p.metalfx_fi != 0);
    if (self.bbCasSeg) {
        self.bbCasSeg.selectedSegmentIndex = (p.cas_sharpen >= 65) ? 2 : ((p.cas_sharpen >= 20) ? 1 : 0);
    }
    self.bbFpsSeg.selectedSegmentIndex = (p.fps_limit >= 1000) ? 2 : ((p.fps_limit >= 50) ? 1 : 0);
    self.bbHdrSeg.selectedSegmentIndex = (p.hdr_mode <= BB_MACHBOX_HDR_BT2446A) ? (NSInteger)p.hdr_mode : 0;
    self.bbAudioSeg.selectedSegmentIndex = (p.audio_mode == BB_MACHBOX_AUDIO_STEREO) ? 0 : 1;
    self.bbAspectSeg.selectedSegmentIndex = (p.aspect_mode == BB_MACHBOX_ASPECT_AUTO) ? 1 : 0;
    self.bbSwapOxSwitch.on = (p.swap_ox != 0);
    for (UISwitch *sw in self.bbFxSwitches) {
        sw.on = ((p.effects_mask & (uint32_t)sw.tag) != 0);
    }
    static const int kLodVals[] = {-2, 0, 1, 2};
    NSInteger lodIdx = 1;
    for (NSInteger i = 0; i < 4; i++) {
        if (kLodVals[i] == p.model_lod) { lodIdx = i; break; }
    }
    self.bbLodSeg.selectedSegmentIndex = lodIdx;
    self.bbTouchSwitch.on = (p.touch_controls != 0);
    if (self.bbAutoHideVPadSwitch) self.bbAutoHideVPadSwitch.on = (p.auto_hide_vpad != 0);
    if (self.autoHideVPadSwitch) self.autoHideVPadSwitch.on = MCAutoHideVirtualPadEnabled();
    self.bbHapSeg.selectedSegmentIndex = (p.haptics_mode <= BBHapticsModeOff) ? (NSInteger)p.haptics_mode : 0;
    NSString *sRaw = ([NSUserDefaults.standardUserDefaults stringForKey:@"MCHapticsStrength"] ?: @"medium").lowercaseString;
    self.bbHapStrengthSeg.selectedSegmentIndex =
        ([sRaw isEqualToString:@"low"] || [sRaw isEqualToString:@"weak"] || [sRaw isEqualToString:@"light"]) ? 0 :
        (([sRaw isEqualToString:@"high"] || [sRaw isEqualToString:@"strong"]) ? 2 : 1);
    if (self.bbHapHwLabel) {
        self.bbHapHwLabel.text = [NSString stringWithFormat:@"%@: %@",
                                  MCLoc(@"震动通道", @"Actuator"),
                                  [[MCControllerHaptics shared] activeHardwareSummary]];
    }
    self.bbNs2Label.text = [NSString stringWithFormat:@"Switch 2 NS2BLE: %@", [[MCGamepadBus shared] ns2StatusSummary]];
    self.bbVersionLabel.text = BBMachBoxGameInfoLine(self.bbDataDir);
}

- (void)bbControlChanged:(id)sender {
    (void)sender;
    if (!self.bbDataDir.length || !self.bbCpuSeg) return;
    BBMachBoxProfile p = self.bbProfile;
    p.cpu_mode = (self.bbCpuSeg.selectedSegmentIndex == 1) ? BBProfileCpuModeForceJIT
        : ((self.bbCpuSeg.selectedSegmentIndex == 2) ? BBProfileCpuModePureStatic : BBProfileCpuModeAutoJIT);
    static const BBProfilePreset kBBCCPresetOrder[5] = {
        BBProfilePresetLow1080,
        BBProfilePresetBal1080,
        BBProfilePresetHigh1080,
        BBProfilePresetNative1080,
        BBProfilePresetRet1260,
    };
    const NSInteger selPresetIdx = self.bbPresetSeg.selectedSegmentIndex;
    if (self.bbHighMemoryAvailable && selPresetIdx >= 0 && selPresetIdx < 5) {
        p.preset = kBBCCPresetOrder[selPresetIdx];
    } else if (!self.bbHighMemoryAvailable) {
        p.preset = BBProfilePresetCompat540;
    }
    p.metalfx_fi = self.bbFiSwitch.isOn ? 1 : 0;
    if (self.bbCasSeg) {
        const NSInteger casIdx = self.bbCasSeg.selectedSegmentIndex;
        p.cas_sharpen = (casIdx == 2) ? 80 : ((casIdx == 1) ? 45 : 0);
    }
    p.fps_limit = (self.bbFpsSeg.selectedSegmentIndex == 2) ? 1000 : ((self.bbFpsSeg.selectedSegmentIndex == 1) ? 60 : 30);
    p.hdr_mode = (uint32_t)MAX(0, MIN(3, self.bbHdrSeg.selectedSegmentIndex));
    p.audio_mode = (self.bbAudioSeg.selectedSegmentIndex == 0) ? BB_MACHBOX_AUDIO_STEREO : BB_MACHBOX_AUDIO_SPATIAL_7_1;
    p.aspect_mode = (self.bbAspectSeg.selectedSegmentIndex == 1) ? BB_MACHBOX_ASPECT_AUTO : BB_MACHBOX_ASPECT_16_9;
    p.swap_ox = self.bbSwapOxSwitch.isOn ? 1 : 0;
    uint32_t mask = 0;
    for (UISwitch *sw in self.bbFxSwitches) {
        if (sw.isOn) mask |= (uint32_t)sw.tag;
    }
    p.effects_mask = mask & 0x7FFU;
    static const int kLodVals[] = {-2, 0, 1, 2};
    p.model_lod = kLodVals[MAX(0, MIN(3, self.bbLodSeg.selectedSegmentIndex))];
    p.touch_controls = self.bbTouchSwitch.isOn ? 1 : 0;
    if (self.bbAutoHideVPadSwitch) p.auto_hide_vpad = self.bbAutoHideVPadSwitch.isOn ? 1 : 0;
    if (self.autoHideVPadSwitch) self.autoHideVPadSwitch.on = (p.auto_hide_vpad != 0);
    p.haptics_mode = (uint32_t)MAX(0, MIN(3, self.bbHapSeg.selectedSegmentIndex));
    p.haptics_enabled = (p.haptics_mode != BBHapticsModeOff) ? 1 : 0;
    BBMachBoxComputeDimensions(p.preset, p.aspect_mode, &p.render_width, &p.render_height, &p.output_width, &p.output_height);
    self.bbProfile = p;
    static NSString *const strengths[] = {@"low", @"medium", @"high"};
    [NSUserDefaults.standardUserDefaults setObject:strengths[(NSUInteger)MAX(0, MIN(2, self.bbHapStrengthSeg.selectedSegmentIndex))]
                                            forKey:@"MCHapticsStrength"];
    [NSUserDefaults.standardUserDefaults synchronize];
    [[MCControllerHaptics shared] reloadPreferences];
    [[BBHapticsManager shared] setHapticsMode:(BBHapticsMode)p.haptics_mode];
    BOOL saved = BBMachBoxSaveProfile(self.bbDataDir, &p);
    if (self.bbBackupStatusLabel) {
        self.bbBackupStatusLabel.text = saved
            ? MCLoc(@"已保存并同步 machbox_bb_profile.json", @"Saved and synced to machbox_bb_profile.json")
            : MCLoc(@"写入 machbox_bb_profile.json 失败，请检查游戏目录权限", @"Failed writing machbox_bb_profile.json; check game directory permissions");
    }
    [self bbRefreshBloodborneUI];
    if (self.onSettingsChanged) self.onSettingsChanged();
}

- (void)bbOpenJitWizard {
    MCJitWizardViewController *wiz = [MCJitWizardViewController new];
    wiz.gameTitle = @"Bloodborne";
    wiz.accentColor = [self effectiveAccent];
    wiz.modalPresentationStyle = UIModalPresentationOverFullScreen;
    __weak typeof(self) weakSelf = self;
    wiz.onJitReady = ^{ [weakSelf bbRefreshBloodborneUI]; };
    wiz.onCancel = ^{ [weakSelf bbRefreshBloodborneUI]; };
    [self presentViewController:wiz animated:YES completion:nil];
}

- (void)bbShareSavesTapped {
    if (!self.bbDataDir.length) return;
    NSError *err = nil;
    UIButton *anchor = nil;
    for (UIView *v in self.view.subviews) {
        if ([v isKindOfClass:UIButton.class] && v.accessibilityIdentifier.length) {
            anchor = (UIButton *)v;
            break;
        }
    }
    BOOL ok = BBMachBoxShareSaves(self, self.bbDataDir, anchor, &err);
    if (!ok) {
        UIAlertController *al = [UIAlertController alertControllerWithTitle:MCLoc(@"无法导出血源存档", @"Bloodborne Save Export Failed")
                                                                    message:err.localizedDescription ?: MCLoc(@"未找到 user/savedata。", @"user/savedata was not found.")
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [al addAction:[UIAlertAction actionWithTitle:MCLoc(@"好", @"OK") style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:al animated:YES completion:nil];
    } else if (self.bbBackupStatusLabel) {
        self.bbBackupStatusLabel.text = MCLoc(@"已生成存档 ZIP，系统分享面板已打开。", @"Save ZIP generated; the share sheet is open.");
    }
}

- (void)bbExportMbscTapped {
    NSString *home = NSHomeDirectory();
    NSString *msDir = [home stringByAppendingPathComponent:@"Library/Caches/Bloodborne/cache/metal-shadow"];
    NSString *outPath = [home stringByAppendingPathComponent:@"Documents/Games/Bloodborne/shader_warmup.mbsc"];
    NSString *gpuFam = BBMachBoxCurrentGpuFamily();
    NSString *engId = BBMachBoxEngineBuildId();
    NSString *osVer = UIDevice.currentDevice.systemVersion ?: @"26.0";
    char *res = machbox_shader_bundle_pack_dir_json(msDir.UTF8String, outPath.UTF8String,
                                                    engId.UTF8String, gpuFam.UTF8String, osVer.UTF8String);
    if (res) {
        NSString *rs = @(res);
        machbox_free_string(res);
        NSData *d = [rs dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
        if (self.bbMbscStatusLabel) {
            if ([j[@"ok"] boolValue]) {
                self.bbMbscStatusLabel.text = [NSString stringWithFormat:
                    MCLoc(@"✅ 已导出 shader_warmup.mbsc（%@ 个归档，%.1f KiB）",
                          @"✅ Exported shader_warmup.mbsc (%@ archives, %.1f KiB)"),
                    j[@"entry_count"] ?: @0, [j[@"bundle_bytes"] doubleValue] / 1024.0];
            } else {
                self.bbMbscStatusLabel.text = [NSString stringWithFormat:
                    MCLoc(@"⚠️ 导出失败：%@", @"⚠️ Export failed: %@"), j[@"error"] ?: rs];
            }
        }
    }
}

- (void)bbImportMbscTapped {
    NSString *home = NSHomeDirectory();
    NSString *msDir = [home stringByAppendingPathComponent:@"Library/Caches/Bloodborne/cache/metal-shadow"];
    NSString *mbscPath = [home stringByAppendingPathComponent:@"Documents/Games/Bloodborne/shader_warmup.mbsc"];
    NSString *gpuFam = BBMachBoxCurrentGpuFamily();
    NSString *engId = BBMachBoxEngineBuildId();
    char *res = machbox_shader_bundle_unpack_dir_json(mbscPath.UTF8String, msDir.UTF8String,
                                                      engId.UTF8String, gpuFam.UTF8String);
    if (res) {
        NSString *rs = @(res);
        machbox_free_string(res);
        NSData *d = [rs dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
        if (self.bbMbscStatusLabel) {
            if ([j[@"ok"] boolValue]) {
                self.bbMbscStatusLabel.text = [NSString stringWithFormat:
                    MCLoc(@"✅ 已预热导入 %@ 个归档（%.1f KiB，%@）",
                          @"✅ Unpacked %@ archives (%.1f KiB, %@)"),
                    j[@"entry_count"] ?: @0, [j[@"unpacked_bytes"] doubleValue] / 1024.0, gpuFam];
            } else {
                self.bbMbscStatusLabel.text = [NSString stringWithFormat:
                    MCLoc(@"⚠️ 校验拒绝：%@", @"⚠️ Rejected: %@"), j[@"error"] ?: rs];
            }
        }
    }
}

- (void)bbScanNs2 {
    [[MCGamepadBus shared] ns2ScanNow];
    [self bbRefreshBloodborneUI];
}

- (void)bbTestHapticsLeft { [[MCControllerHaptics shared] playLeftMotorTestPulse]; }
- (void)bbTestHapticsRight { [[MCControllerHaptics shared] playRightMotorTestPulse]; }
- (void)bbTestHapticsDual { [[MCControllerHaptics shared] playDualVisceralTestPulse]; }

- (void)settingsChanged {
    NSArray<NSString *> *uKeys = [self.class upscaleKeys];
    NSArray<NSString *> *sKeys = [self.class sharpnessKeys];
    NSArray<NSString *> *cKeys = [self.class frameCapKeys];
    NSArray<NSString *> *fKeys = [self.class frameGenKeys];
    NSArray<NSString *> *hKeys = [self.class autoHdrKeys];
    NSArray<NSString *> *dbKeys = [self.class debandKeys];
    NSArray<NSString *> *mKeys = [self.class extMirrorKeys];
    NSArray<NSString *> *saKeys = [self.class spatialAudioKeys];
    NSArray<NSString *> *vKeys = [self.class vpadKeys];
    NSArray<NSString *> *hapKeys = [self.class hapticsModeKeys];
    NSArray<NSString *> *hsKeys = [self.class hapticsStrengthKeys];
    NSArray<NSString *> *hkKeys = [self.class hudHotkeyKeys];
    NSInteger ui = MAX(0, MIN((NSInteger)uKeys.count - 1, self.upscaleSeg.selectedSegmentIndex));
    NSInteger si = MAX(0, MIN((NSInteger)sKeys.count - 1, self.sharpnessSeg.selectedSegmentIndex));
    NSInteger ci = MAX(0, MIN((NSInteger)cKeys.count - 1, self.frameCapSeg.selectedSegmentIndex));
    NSInteger fi = MAX(0, MIN((NSInteger)fKeys.count - 1, self.frameGenSeg.selectedSegmentIndex));
    NSInteger hi = MAX(0, MIN((NSInteger)hKeys.count - 1, self.autoHdrSeg.selectedSegmentIndex));
    NSInteger dbi = MAX(0, MIN((NSInteger)dbKeys.count - 1, self.debandSeg.selectedSegmentIndex));
    NSInteger mi = MAX(0, MIN((NSInteger)mKeys.count - 1, self.extMirrorSeg.selectedSegmentIndex));
    NSInteger sai = MAX(0, MIN((NSInteger)saKeys.count - 1, self.spatialAudioSeg.selectedSegmentIndex));
    NSInteger vi = MAX(0, MIN((NSInteger)vKeys.count - 1, self.vpadLayoutSeg.selectedSegmentIndex));
    NSInteger hmi = MAX(0, MIN((NSInteger)hapKeys.count - 1, self.hapticsModeSeg.selectedSegmentIndex));
    NSInteger hsi = MAX(0, MIN((NSInteger)hsKeys.count - 1, self.hapticsStrengthSeg.selectedSegmentIndex));
    NSInteger hki = MAX(0, MIN((NSInteger)hkKeys.count - 1, self.hudHotkeySeg.selectedSegmentIndex));
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setObject:uKeys[(NSUInteger)ui] forKey:@"MCUpscaleMode"];
    [ud setObject:sKeys[(NSUInteger)si] forKey:@"MCSharpnessMode"];
    [ud setBool:self.temporalPassthroughSwitch.isOn forKey:@"MCNativeMetalFXPassthrough"];
    [ud setObject:cKeys[(NSUInteger)ci] forKey:@"MCFrameCap"];
    [ud setObject:fKeys[(NSUInteger)fi] forKey:@"MCFrameGenMode"];
    [ud setObject:hKeys[(NSUInteger)hi] forKey:@"MCAutoHDRMode"];
    [ud setObject:dbKeys[(NSUInteger)dbi] forKey:@"MCDebandMode"];
    [ud setObject:mKeys[(NSUInteger)mi] forKey:@"MCExternalMirrorMode"];
    [ud setObject:saKeys[(NSUInteger)sai] forKey:@"MCSpatialAudioMode"];
    [ud setBool:self.headTrackingSwitch.isOn forKey:@"MCHeadTrackingEnabled"];
    [ud setObject:hapKeys[(NSUInteger)hmi] forKey:@"MCHapticsMode"];
    [ud setObject:hsKeys[(NSUInteger)hsi] forKey:@"MCHapticsStrength"];
    [ud setObject:hkKeys[(NSUInteger)hki] forKey:@"MCHudGamepadHotkey"];
    [ud synchronize];
    [MCGamepadBus shared].controlEnabled = self.gamepadControlSwitch.isOn;
    if (self.autoHideVPadSwitch) {
        MCSetAutoHideVirtualPadEnabled(self.autoHideVPadSwitch.isOn);
        if (self.bbAutoHideVPadSwitch) self.bbAutoHideVPadSwitch.on = self.autoHideVPadSwitch.isOn;
    }
    [MCGamepadBus shared].workMode = (self.gamepadWorkModeSeg.selectedSegmentIndex == 1)
        ? MCGamepadWorkModeKBM
        : MCGamepadWorkModeNative;
    [[MCControllerHaptics shared] reloadPreferences];
    [[MCGamepadBus shared] reloadRumbleSettings];
    ShimVirtualPadSetGlobalLayout(vKeys[(NSUInteger)vi]);
    ShimEnhancerReloadSettings();
    ShimAudioReloadSettings();
    ShimHapticsReloadSettings();
    ShimPerfHUDSetEnabled(self.perfHudSwitch.isOn);
    if (!self.perfHudSwitch.isOn) {
        [ud setObject:@"off" forKey:@"MCPerfOverlayMode"];
        [ud setBool:NO forKey:@"MCShowMiniPerfBar"];
    } else if ([[ud stringForKey:@"MCPerfOverlayMode"] isEqualToString:@"off"]) {
        [ud setObject:@"full" forKey:@"MCPerfOverlayMode"];
    }
    [ud synchronize];
    [self refreshPreviewAndPresetHighlight];
    if (self.onSettingsChanged) self.onSettingsChanged();
}

- (void)closeModal {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

#pragma mark - MCLanCompanionViewController

@interface MCLanCompanionViewController ()
@property (nonatomic, strong) MCStatusChipView *stateChip;
@property (nonatomic, strong) UILabel *urlLabel;
@property (nonatomic, strong) MCGlassButton *urlCopyButton;
@property (nonatomic, strong) MCGlassButton *toggleBtn;
@property (nonatomic, strong) UILabel *errLabel;
@property (nonatomic) NSInteger focusedBtnIndex;
@end

@implementation MCLanCompanionViewController

- (UIColor *)effectiveAccent {
    return self.accentColor ?: MCDefaultAccent();
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.controllerUserInteractionEnabled = NO;
    self.preferredContentSize = CGSizeMake(520, 490);
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(refreshState)
                                               name:MCInputDeviceStateDidChangeNotification
                                             object:nil];
    self.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.10 alpha:1.0];

    if (!UIAccessibilityIsReduceTransparencyEnabled()) {
        UIVisualEffectView *bg = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
        bg.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:bg];
        [NSLayoutConstraint activateConstraints:@[
            [bg.topAnchor constraintEqualToAnchor:self.view.topAnchor],
            [bg.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
            [bg.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
            [bg.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        ]];
    }

    UILabel *titleLbl = [UILabel new];
    titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
    titleLbl.text = MCLoc(@"局域网伴侣与无线导入", @"LAN Companion & Wireless Import");
    titleLbl.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
    titleLbl.textColor = UIColor.whiteColor;
    [self.view addSubview:titleLbl];

    MCGlassButton *closeBtn = [MCGlassButton buttonWithTitle:nil symbolName:@"xmark" style:MCGlassButtonStyleGlass];
    closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [closeBtn addTarget:self action:@selector(closeModal) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:closeBtn];

    MCStatusChipView *chip = [[MCStatusChipView alloc] initWithDotColor:[UIColor systemGrayColor]
                                                             symbolName:@"wifi"
                                                                   text:MCLoc(@"检测中...", @"Checking...")];
    chip.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:chip];
    self.stateChip = chip;

    MCGlassSurfaceView *urlBox = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemUltraThinMaterialDark
                                                                  cornerRadius:16];
    urlBox.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:urlBox];

    UILabel *uLbl = [UILabel new];
    uLbl.translatesAutoresizingMaskIntoConstraints = NO;
    uLbl.font = [UIFont monospacedSystemFontOfSize:15 weight:UIFontWeightSemibold];
    uLbl.textColor = UIColor.whiteColor;
    uLbl.numberOfLines = 0;
    [urlBox.contentContainer addSubview:uLbl];
    self.urlLabel = uLbl;

    MCGlassButton *copyBtn = [MCGlassButton buttonWithTitle:MCLoc(@"复制地址", @"Copy URL") symbolName:@"doc.on.doc" style:MCGlassButtonStyleGlass];
    copyBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [copyBtn addTarget:self action:@selector(copyURLTapped) forControlEvents:UIControlEventTouchUpInside];
    [urlBox.contentContainer addSubview:copyBtn];
    self.urlCopyButton = copyBtn;

    [NSLayoutConstraint activateConstraints:@[
        [uLbl.topAnchor constraintEqualToAnchor:urlBox.contentContainer.topAnchor constant:14],
        [uLbl.leadingAnchor constraintEqualToAnchor:urlBox.contentContainer.leadingAnchor constant:16],
        [copyBtn.centerYAnchor constraintEqualToAnchor:urlBox.contentContainer.centerYAnchor],
        [copyBtn.trailingAnchor constraintEqualToAnchor:urlBox.contentContainer.trailingAnchor constant:-14],
        [uLbl.trailingAnchor constraintLessThanOrEqualToAnchor:copyBtn.leadingAnchor constant:-12],
        [urlBox.contentContainer.bottomAnchor constraintEqualToAnchor:uLbl.bottomAnchor constant:14],
    ]];

    MCGlassSurfaceView *guideBox = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemUltraThinMaterialDark
                                                                    cornerRadius:16];
    guideBox.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:guideBox];

    UILabel *gLbl = [UILabel new];
    gLbl.translatesAutoresizingMaskIntoConstraints = NO;
    gLbl.numberOfLines = 0;
    gLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    gLbl.textColor = [UIColor colorWithWhite:0.84 alpha:1.0];
    gLbl.text = MCLoc(
        @"1. 同一 Wi-Fi 下，用 Mac / Windows / Android 浏览器打开上方地址，即可拖拽直传 .zip 游戏包、.p12 证书与画质预设。\n"
        @"2. 在 Mac 终端运行 companion/maccontainer_companion.py 或双击 launch_mac.command 可全自动打包并推送。\n"
        @"3. 启动游戏时将自动停止 HTTP 服务，避免占用游戏内存与网络端口。",
        @"1. On the same Wi-Fi, open the URL above on Mac / Windows / Android to drag-and-drop .zip game bundles, .p12 certificates, or presets.\n"
        @"2. Run companion/maccontainer_companion.py (or double-click launch_mac.command) on Mac to auto-pack & push games.\n"
        @"3. The HTTP server stops automatically when launching a game so no RAM or ports are held.");
    [guideBox.contentContainer addSubview:gLbl];
    [NSLayoutConstraint activateConstraints:@[
        [gLbl.topAnchor constraintEqualToAnchor:guideBox.contentContainer.topAnchor constant:14],
        [gLbl.bottomAnchor constraintEqualToAnchor:guideBox.contentContainer.bottomAnchor constant:-14],
        [gLbl.leadingAnchor constraintEqualToAnchor:guideBox.contentContainer.leadingAnchor constant:16],
        [gLbl.trailingAnchor constraintEqualToAnchor:guideBox.contentContainer.trailingAnchor constant:-16],
    ]];

    UILabel *eLbl = [UILabel new];
    eLbl.translatesAutoresizingMaskIntoConstraints = NO;
    eLbl.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    eLbl.textColor = [UIColor systemOrangeColor];
    eLbl.numberOfLines = 0;
    eLbl.hidden = YES;
    [self.view addSubview:eLbl];
    self.errLabel = eLbl;

    MCGlassButton *toggleBtn = [MCGlassButton buttonWithTitle:MCLoc(@"开启局域网伴侣", @"Start LAN Companion") symbolName:@"antenna.radiowaves.left.and.right" style:MCGlassButtonStylePrimary];
    toggleBtn.accentColor = [self effectiveAccent];
    toggleBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [toggleBtn addTarget:self action:@selector(toggleServerTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:toggleBtn];
    self.toggleBtn = toggleBtn;

    UILayoutGuide *sg = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [titleLbl.topAnchor constraintEqualToAnchor:sg.topAnchor constant:20],
        [titleLbl.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:20],
        [closeBtn.centerYAnchor constraintEqualToAnchor:titleLbl.centerYAnchor],
        [closeBtn.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-20],
        [chip.topAnchor constraintEqualToAnchor:titleLbl.bottomAnchor constant:10],
        [chip.leadingAnchor constraintEqualToAnchor:titleLbl.leadingAnchor],
        [urlBox.topAnchor constraintEqualToAnchor:chip.bottomAnchor constant:14],
        [urlBox.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:20],
        [urlBox.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-20],
        [guideBox.topAnchor constraintEqualToAnchor:urlBox.bottomAnchor constant:12],
        [guideBox.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:20],
        [guideBox.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-20],
        [eLbl.topAnchor constraintEqualToAnchor:guideBox.bottomAnchor constant:10],
        [eLbl.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:20],
        [eLbl.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-20],
        [toggleBtn.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:20],
        [toggleBtn.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-20],
        [toggleBtn.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor constant:-20],
        [toggleBtn.heightAnchor constraintEqualToConstant:46],
    ]];

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(refreshState)
                                               name:MCLanServerStateDidChangeNotification
                                             object:nil];
    [self refreshState];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [[MCGamepadNavigator shared] pushTarget:self];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[MCGamepadNavigator shared] popTarget:self];
}

- (void)refreshState {
    BOOL running = MCLanServerIsRunning();
    NSString *url = MCLanServerURLString();
    if (running) {
        [self.stateChip updateWithDotColor:[UIColor systemGreenColor]
                                symbolName:@"wifi"
                                      text:[NSString stringWithFormat:MCLoc(@"服务运行中 · 端口 %u", @"Running · Port %u"), MCLanServerPort()]
                                 textColor:[UIColor colorWithRed:0.55 green:0.96 blue:0.68 alpha:1.0]];
        self.urlLabel.text = url.length ? url : @"http://127.0.0.1:18420/";
        self.urlLabel.textColor = [self effectiveAccent];
        self.urlCopyButton.enabled = YES;
        self.urlCopyButton.alpha = 1.0;
        [self.toggleBtn setTitleText:MCLoc(@"停止局域网伴侣", @"Stop LAN Companion") symbolName:@"stop.circle.fill"];
        [self.toggleBtn setButtonStyle:MCGlassButtonStyleDestructive];
    } else {
        [self.stateChip updateWithDotColor:[UIColor systemGrayColor]
                                symbolName:@"wifi.slash"
                                      text:MCLoc(@"当前未开启", @"Stopped")
                                 textColor:[UIColor colorWithWhite:0.74 alpha:1.0]];
        self.urlLabel.text = MCLoc(@"点击下方按钮开启局域网传输服务", @"Tap below to start LAN transfer server");
        self.urlLabel.textColor = [UIColor colorWithWhite:0.65 alpha:1.0];
        self.urlCopyButton.enabled = NO;
        self.urlCopyButton.alpha = 0.45;
        [self.toggleBtn setTitleText:MCLoc(@"开启局域网伴侣", @"Start LAN Companion") symbolName:@"antenna.radiowaves.left.and.right"];
        [self.toggleBtn setButtonStyle:MCGlassButtonStylePrimary];
    }
    BOOL hw = [[MCGamepadNavigator shared] isHardwareNavigationActive];
    [self.toggleBtn setKeyboardFocused:(hw && self.focusedBtnIndex == 0) accentColor:[self effectiveAccent]];
    [self.urlCopyButton setKeyboardFocused:(hw && self.focusedBtnIndex == 1 && running) accentColor:[self effectiveAccent]];
}

- (void)copyURLTapped {
    NSString *url = MCLanServerURLString();
    if (!url.length) return;
    UIPasteboard.generalPasteboard.string = url;
    MCHapticImpact(UIImpactFeedbackStyleLight);
    [self.urlCopyButton setTitleText:MCLoc(@"已复制", @"Copied") symbolName:@"checkmark"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self.urlCopyButton setTitleText:MCLoc(@"复制地址", @"Copy URL") symbolName:@"doc.on.doc"];
    });
}

- (void)toggleServerTapped {
    self.errLabel.hidden = YES;
    if (MCLanServerIsRunning()) {
        MCLanServerStop();
    } else {
        NSError *err = nil;
        if (!MCLanServerStart(&err)) {
            self.errLabel.text = err.localizedDescription ?: MCLoc(@"局域网服务启动失败", @"Failed to start LAN server");
            self.errLabel.hidden = NO;
        }
    }
    [self refreshState];
    if (self.onStateChanged) self.onStateChanged();
}

- (void)handleGamepadAction:(MCGamepadAction)action {
    if (action == MCGamepadActionUp || action == MCGamepadActionDown ||
        action == MCGamepadActionLeft || action == MCGamepadActionRight) {
        if (MCLanServerIsRunning()) {
            self.focusedBtnIndex = (self.focusedBtnIndex == 0) ? 1 : 0;
        } else {
            self.focusedBtnIndex = 0;
        }
        MCHapticSelection();
        [self refreshState];
    } else if (action == MCGamepadActionConfirm) {
        if (self.focusedBtnIndex == 1 && MCLanServerIsRunning()) {
            [self copyURLTapped];
        } else {
            [self toggleServerTapped];
        }
    } else if (action == MCGamepadActionX) {
        [self copyURLTapped];
    } else if (action == MCGamepadActionBack || action == MCGamepadActionMenu) {
        [self closeModal];
    }
}

- (NSDictionary *)debugGamepadFocusSnapshot {
    BOOL running = MCLanServerIsRunning();
    NSString *fid = (self.focusedBtnIndex == 1 && running) ? @"copy_url" : @"toggle_server";
    return @{
        @"screen": @"lan_companion",
        @"server_running": @(running),
        @"focused_row": @(self.focusedBtnIndex),
        @"focused_id": fid,
        @"is_visible_in_scroll": @YES,
    };
}

- (void)closeModal {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

#pragma mark - MCSaveVaultViewController

static NSString *MCSaveFormatByteCount(unsigned long long bytes) {
    if (bytes < 1024ULL) return [NSString stringWithFormat:@"%llu B", bytes];
    if (bytes < 1024ULL * 1024ULL) return [NSString stringWithFormat:@"%.1f KB", (double)bytes / 1024.0];
    return [NSString stringWithFormat:@"%.2f MB", (double)bytes / (1024.0 * 1024.0)];
}

@interface MCSaveVaultViewController ()
@property (nonatomic, strong) UIView *dimScrimView;
@property (nonatomic, strong) UIView *sheetShadowHost;
@property (nonatomic, strong) MCGlassSurfaceView *sheetContainer;
@property (nonatomic, strong) NSLayoutConstraint *sheetWidthConstraint;
@property (nonatomic, strong) MCStatusChipView *gameChip;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) MCGlassSurfaceView *shieldCard;
@property (nonatomic, strong) MCGlassSurfaceView *channelCard;
@property (nonatomic, strong) UILabel *shieldTitleLabel;
@property (nonatomic, strong) UILabel *shieldDetailLabel;
@property (nonatomic, strong) MCGlassButton *crashClearBtn;
@property (nonatomic, strong) MCGlassButton *backupBtn;
@property (nonatomic, strong) MCGlassButton *syncBtn;
@property (nonatomic, strong) UISegmentedControl *channelSeg;
@property (nonatomic, strong) UILabel *channelDescLabel;
@property (nonatomic, strong) MCGlassButton *channelPrimaryBtn;
@property (nonatomic, strong) MCGlassButton *channelSecondaryBtn;
@property (nonatomic, strong) UIStackView *snapshotsStack;
@property (nonatomic, strong) NSMutableArray<NSString *> *displayedSnapshotIds;
@property (nonatomic, strong) NSMutableArray<MCFocusRow *> *focusRows;
@property (nonatomic) NSInteger focusedRow;
@property (nonatomic) NSInteger focusedSubIndex;
@end

@implementation MCSaveVaultViewController

- (UIColor *)effectiveAccent {
    return self.accentColor ?: MCDefaultAccent();
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (UIView *)wrapGlassCard:(UIView *)inner tint:(UIColor *)tint border:(UIColor *)border {
    MCGlassSurfaceView *box = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemUltraThinMaterialDark
                                                               cornerRadius:14];
    [box setTintBackgroundColor:tint];
    [box setBorderColor:border width:0.85];
    inner.translatesAutoresizingMaskIntoConstraints = NO;
    [box.contentContainer addSubview:inner];
    [NSLayoutConstraint activateConstraints:@[
        [inner.topAnchor constraintEqualToAnchor:box.contentContainer.topAnchor constant:10],
        [inner.bottomAnchor constraintEqualToAnchor:box.contentContainer.bottomAnchor constant:-10],
        [inner.leadingAnchor constraintEqualToAnchor:box.contentContainer.leadingAnchor constant:12],
        [inner.trailingAnchor constraintEqualToAnchor:box.contentContainer.trailingAnchor constant:-12],
    ]];
    return box;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.controllerUserInteractionEnabled = NO;
    self.displayedSnapshotIds = [NSMutableArray new];
    self.focusRows = [NSMutableArray new];
    self.view.backgroundColor = UIColor.clearColor;

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(refreshFocusHighlight)
                                               name:MCInputDeviceStateDidChangeNotification
                                             object:nil];

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onCloudUpdate:)
                                               name:MCCloudSyncDidUpdateNotification
                                             object:nil];

    UIView *scrim = [UIView new];
    scrim.translatesAutoresizingMaskIntoConstraints = NO;
    scrim.backgroundColor = [UIColor colorWithRed:0.02 green:0.03 blue:0.05 alpha:0.72];
    [scrim addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(closeModal)]];
    [self.view addSubview:scrim];
    self.dimScrimView = scrim;

    UIView *shadowHost = [UIView new];
    shadowHost.translatesAutoresizingMaskIntoConstraints = NO;
    shadowHost.backgroundColor = UIColor.clearColor;
    shadowHost.layer.shadowColor = UIColor.blackColor.CGColor;
    shadowHost.layer.shadowOpacity = 0.68;
    shadowHost.layer.shadowRadius = 28.0;
    shadowHost.layer.shadowOffset = CGSizeMake(0, 14);
    [self.view addSubview:shadowHost];
    self.sheetShadowHost = shadowHost;

    MCGlassSurfaceView *sheet = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemThickMaterialDark
                                                                 cornerRadius:26];
    sheet.translatesAutoresizingMaskIntoConstraints = NO;
    [sheet setTintBackgroundColor:[UIColor colorWithRed:0.06 green:0.08 blue:0.13 alpha:0.86]];
    [sheet setBorderColor:[UIColor colorWithWhite:1.0 alpha:0.22] width:1.0];
    [shadowHost addSubview:sheet];
    self.sheetContainer = sheet;

    [NSLayoutConstraint activateConstraints:@[
        [scrim.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [scrim.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [scrim.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scrim.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],

        [sheet.topAnchor constraintEqualToAnchor:shadowHost.topAnchor],
        [sheet.bottomAnchor constraintEqualToAnchor:shadowHost.bottomAnchor],
        [sheet.leadingAnchor constraintEqualToAnchor:shadowHost.leadingAnchor],
        [sheet.trailingAnchor constraintEqualToAnchor:shadowHost.trailingAnchor],
    ]];

    UIView *sc = sheet.contentContainer;

    UILabel *hdrTitle = [UILabel new];
    hdrTitle.translatesAutoresizingMaskIntoConstraints = NO;
    hdrTitle.text = MCLoc(@"存档保险箱与回滚", @"Save Vault");
    hdrTitle.font = [UIFont systemFontOfSize:19 weight:UIFontWeightBold];
    hdrTitle.textColor = UIColor.whiteColor;
    hdrTitle.adjustsFontSizeToFitWidth = YES;
    hdrTitle.minimumScaleFactor = 0.78;
    [hdrTitle setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [sc addSubview:hdrTitle];

    NSString *gDisplay = self.gameName.length ? self.gameName : (self.gameId.length ? self.gameId : @"MachBox");
    MCStatusChipView *gChip = [[MCStatusChipView alloc] initWithDotColor:[self effectiveAccent]
                                                              symbolName:@"shield.checkered"
                                                                    text:gDisplay];
    [gChip setTintedAccent:[self effectiveAccent]];
    gChip.translatesAutoresizingMaskIntoConstraints = NO;
    [sc addSubview:gChip];
    self.gameChip = gChip;

    MCGlassButton *doneBtn = [MCGlassButton buttonWithTitle:MCLoc(@"完成", @"Done") symbolName:@"checkmark" style:MCGlassButtonStylePrimary];
    doneBtn.accentColor = [self effectiveAccent];
    doneBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [doneBtn addTarget:self action:@selector(closeModal) forControlEvents:UIControlEventTouchUpInside];
    [sc addSubview:doneBtn];

    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    [sc addSubview:scroll];
    self.scrollView = scroll;

    UIStackView *stack = [UIStackView new];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 9;
    [scroll addSubview:stack];

    UILayoutGuide *sg = self.view.safeAreaLayoutGuide;
    self.sheetWidthConstraint = [shadowHost.widthAnchor constraintEqualToConstant:456.0];
    self.sheetWidthConstraint.priority = 999;
    [NSLayoutConstraint activateConstraints:@[
        [shadowHost.topAnchor constraintEqualToAnchor:sg.topAnchor constant:8],
        [shadowHost.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor constant:-8],
        [shadowHost.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-14],
        [shadowHost.leadingAnchor constraintGreaterThanOrEqualToAnchor:sg.leadingAnchor constant:14],
        self.sheetWidthConstraint,

        [hdrTitle.topAnchor constraintEqualToAnchor:sc.topAnchor constant:14],
        [hdrTitle.leadingAnchor constraintEqualToAnchor:sc.leadingAnchor constant:16],
        [hdrTitle.trailingAnchor constraintLessThanOrEqualToAnchor:doneBtn.leadingAnchor constant:-10],
        [doneBtn.centerYAnchor constraintEqualToAnchor:hdrTitle.centerYAnchor],
        [doneBtn.trailingAnchor constraintEqualToAnchor:sc.trailingAnchor constant:-16],

        [gChip.topAnchor constraintEqualToAnchor:hdrTitle.bottomAnchor constant:6],
        [gChip.leadingAnchor constraintEqualToAnchor:sc.leadingAnchor constant:16],
        [gChip.trailingAnchor constraintLessThanOrEqualToAnchor:sc.trailingAnchor constant:-16],

        [scroll.topAnchor constraintEqualToAnchor:gChip.bottomAnchor constant:8],
        [scroll.leadingAnchor constraintEqualToAnchor:sc.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:sc.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:sc.bottomAnchor constant:-6],

        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:2],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-12],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-16],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-32],
    ]];

    // Card 1: Safety Shield + Quick Backup / Sync Actions
    UILabel *sTitle = [UILabel new];
    sTitle.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightBold];
    sTitle.numberOfLines = 0;
    self.shieldTitleLabel = sTitle;

    UILabel *sDesc = [UILabel new];
    sDesc.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    sDesc.textColor = [UIColor colorWithWhite:0.84 alpha:1.0];
    sDesc.numberOfLines = 0;
    self.shieldDetailLabel = sDesc;

    MCGlassButton *clearBtn = [MCGlassButton buttonWithTitle:MCLoc(@"确认本地存档正常 · 恢复同步", @"Confirm Save Healthy · Resume Sync")
                                                  symbolName:@"checkmark.shield.fill"
                                                       style:MCGlassButtonStyleGlass];
    clearBtn.accentColor = [UIColor systemOrangeColor];
    [clearBtn addTarget:self action:@selector(clearCrashGuardTapped) forControlEvents:UIControlEventTouchUpInside];
    clearBtn.hidden = YES;
    self.crashClearBtn = clearBtn;

    MCGlassButton *backupBtn = [MCGlassButton buttonWithTitle:MCLoc(@"立即备份", @"Backup Now")
                                                   symbolName:@"lock.shield.fill"
                                                        style:MCGlassButtonStylePrimary];
    backupBtn.accentColor = [self effectiveAccent];
    [backupBtn addTarget:self action:@selector(backupNowTapped) forControlEvents:UIControlEventTouchUpInside];
    self.backupBtn = backupBtn;

    MCGlassButton *syncBtn = [MCGlassButton buttonWithTitle:MCLoc(@"立即同步", @"Sync Now")
                                                 symbolName:@"arrow.triangle.2.circlepath"
                                                      style:MCGlassButtonStyleGlass];
    syncBtn.accentColor = [self effectiveAccent];
    [syncBtn addTarget:self action:@selector(syncNowTapped) forControlEvents:UIControlEventTouchUpInside];
    self.syncBtn = syncBtn;

    UIStackView *btnRow = [[UIStackView alloc] initWithArrangedSubviews:@[backupBtn, syncBtn]];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.distribution = UIStackViewDistributionFillEqually;
    btnRow.spacing = 8;

    UIStackView *shieldInner = [[UIStackView alloc] initWithArrangedSubviews:@[sTitle, sDesc, clearBtn, btnRow]];
    shieldInner.axis = UILayoutConstraintAxisVertical;
    shieldInner.spacing = 6;
    MCGlassSurfaceView *shieldBox = (MCGlassSurfaceView *)[self wrapGlassCard:shieldInner
                                                                          tint:[UIColor colorWithRed:0.12 green:0.55 blue:0.40 alpha:0.20]
                                                                        border:[UIColor colorWithRed:0.24 green:0.86 blue:0.60 alpha:0.42]];
    self.shieldCard = shieldBox;
    [stack addArrangedSubview:shieldBox];

    // Card 2: Sync Channel Selector (iCloud / WebDAV / LAN)
    UILabel *chTitle = [UILabel new];
    chTitle.text = MCLoc(@"同步通道（Win / Mac 均可互通）", @"Sync Channel (Win & Mac Friendly)");
    chTitle.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    chTitle.textColor = UIColor.whiteColor;

    UISegmentedControl *chSeg = [[UISegmentedControl alloc] initWithItems:@[
        @"iCloud",
        @"WebDAV",
        MCLoc(@"局域网", @"LAN"),
    ]];
    chSeg.selectedSegmentTintColor = [self effectiveAccent];
    [chSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [chSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    [chSeg addTarget:self action:@selector(channelChanged:) forControlEvents:UIControlEventValueChanged];
    self.channelSeg = chSeg;

    UILabel *chDesc = [UILabel new];
    chDesc.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    chDesc.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    chDesc.numberOfLines = 0;
    self.channelDescLabel = chDesc;

    MCGlassButton *chBtn1 = [MCGlassButton buttonWithTitle:MCLoc(@"配置", @"Configure") symbolName:@"slider.horizontal.3" style:MCGlassButtonStyleGlass];
    chBtn1.accentColor = [self effectiveAccent];
    [chBtn1 addTarget:self action:@selector(channelPrimaryTapped) forControlEvents:UIControlEventTouchUpInside];
    self.channelPrimaryBtn = chBtn1;

    MCGlassButton *chBtn2 = [MCGlassButton buttonWithTitle:MCLoc(@"测试", @"Test") symbolName:@"checkmark.circle" style:MCGlassButtonStyleGlass];
    chBtn2.accentColor = [self effectiveAccent];
    [chBtn2 addTarget:self action:@selector(channelSecondaryTapped) forControlEvents:UIControlEventTouchUpInside];
    self.channelSecondaryBtn = chBtn2;

    UIStackView *chBtnRow = [[UIStackView alloc] initWithArrangedSubviews:@[chBtn1, chBtn2]];
    chBtnRow.axis = UILayoutConstraintAxisHorizontal;
    chBtnRow.distribution = UIStackViewDistributionFillProportionally;
    chBtnRow.spacing = 8;

    UIStackView *chInner = [[UIStackView alloc] initWithArrangedSubviews:@[chTitle, chSeg, chDesc, chBtnRow]];
    chInner.axis = UILayoutConstraintAxisVertical;
    chInner.spacing = 6;
    MCGlassSurfaceView *chCard = (MCGlassSurfaceView *)[self wrapGlassCard:chInner
                                                                      tint:[UIColor colorWithWhite:1.0 alpha:0.06]
                                                                    border:[UIColor colorWithWhite:1.0 alpha:0.14]];
    self.channelCard = chCard;
    [stack addArrangedSubview:chCard];

    // Card 3: Time Machine Snapshot History & 1-Click Rollback
    UILabel *tmTitle = [UILabel new];
    tmTitle.text = MCLoc(@"时光机快照与一键回滚", @"Time Machine Snapshots & 1-Click Rollback");
    tmTitle.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    tmTitle.textColor = UIColor.whiteColor;

    UILabel *tmSub = [UILabel new];
    tmSub.text = MCLoc(@"回滚前会自动保留您当前的存档，随时可以反悔。", @"MachBox snapshots your current save first so rollback is always undoable.");
    tmSub.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    tmSub.textColor = [UIColor colorWithWhite:0.74 alpha:1.0];
    tmSub.numberOfLines = 0;

    UIStackView *snapsStack = [UIStackView new];
    snapsStack.axis = UILayoutConstraintAxisVertical;
    snapsStack.spacing = 7;
    self.snapshotsStack = snapsStack;

    UIStackView *tmInner = [[UIStackView alloc] initWithArrangedSubviews:@[tmTitle, tmSub, snapsStack]];
    tmInner.axis = UILayoutConstraintAxisVertical;
    tmInner.spacing = 7;
    [stack addArrangedSubview:[self wrapGlassCard:tmInner
                                             tint:[UIColor colorWithWhite:1.0 alpha:0.06]
                                           border:[UIColor colorWithWhite:1.0 alpha:0.14]]];

    [self refreshState];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGSize safeSz = self.view.safeAreaLayoutGuide.layoutFrame.size;
    if (safeSz.width < 100.0) safeSz = self.view.bounds.size;
    if (safeSz.width >= 600.0) {
        CGFloat frac = (safeSz.height < 500.0) ? 0.56 : 0.48;
        self.sheetWidthConstraint.constant = MIN(500.0, MAX(380.0, floor(safeSz.width * frac)));
    } else {
        self.sheetWidthConstraint.constant = MAX(290.0, safeSz.width - 24.0);
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshState];
    [[MCGamepadNavigator shared] pushTarget:self];
    if (animated && self.sheetShadowHost) {
        self.sheetShadowHost.transform = CGAffineTransformMakeTranslation(24.0, 0);
        MCAnimateSpring(0.30, 0.88, ^{
            self.sheetShadowHost.transform = CGAffineTransformIdentity;
        }, nil);
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self refreshFocusHighlight];
    NSArray<MCFocusRow *> *avail = [self availableFocusRows];
    MCFocusRow *cur = (self.focusedRow >= 0 && self.focusedRow < (NSInteger)avail.count)
        ? avail[(NSUInteger)self.focusedRow] : nil;
    MCScrollFocusedRowToVisible(self.scrollView, cur, self.focusedSubIndex, (self.focusedRow == 0), NO);
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[MCGamepadNavigator shared] popTarget:self];
}

- (void)onCloudUpdate:(NSNotification *)n {
    (void)n;
    [self refreshState];
}

- (NSDictionary *)effectiveManifest {
    if (self.manifest.count) return self.manifest;
    return @{@"id": self.gameId ?: @"default", @"name": self.gameName ?: @"MachBox"};
}

- (NSString *)effectiveGameId {
    NSDictionary *m = [self effectiveManifest];
    return [m[@"id"] isKindOfClass:NSString.class] && [m[@"id"] length] ? m[@"id"] : (self.gameId ?: @"default");
}

- (NSString *)localizedReasonLabel:(NSString *)reason {
    if ([reason isEqualToString:@"initial_ios_backup"] || [reason isEqualToString:@"initial_pc_master"]) {
        return MCLoc(@"🔒 原始主档", @"🔒 Master Copy");
    }
    if ([reason isEqualToString:@"pre_sync_backup"] || [reason isEqualToString:@"pre_lan_sync_backup"]) {
        return MCLoc(@"☁️ 同步前备份", @"☁️ Pre-Sync");
    }
    if ([reason isEqualToString:@"pre_rollback_backup"]) {
        return MCLoc(@"↩️ 回滚前现场", @"↩️ Pre-Rollback");
    }
    return MCLoc(@"📌 手动备份", @"📌 Manual");
}

- (void)refreshState {
    NSString *gid = [self effectiveGameId];
    NSDictionary *man = [self effectiveManifest];
    NSDictionary *stats = MCSaveComputeLocalStats(self.gameDir, man, nil);
    NSUInteger fileCount = [stats[@"file_count"] unsignedIntegerValue];
    unsigned long long totalBytes = [stats[@"total_bytes"] unsignedLongLongValue];
    BOOL clean = MCSaveLastSessionWasClean(gid);

    if (clean) {
        [self.shieldCard setTintBackgroundColor:[UIColor colorWithRed:0.15 green:0.75 blue:0.52 alpha:0.12]];
        [self.shieldCard setBorderColor:[UIColor colorWithRed:0.24 green:0.86 blue:0.60 alpha:0.36] width:0.85];
        self.shieldTitleLabel.text = MCLoc(@"🛡️ 防误覆盖保护已开启", @"🛡️ Overwrite Protection Active");
        self.shieldTitleLabel.textColor = [UIColor colorWithRed:0.54 green:0.98 blue:0.78 alpha:1.0];
        self.shieldDetailLabel.text = [NSString stringWithFormat:
            MCLoc(@"当前本机共 %lu 个存档文件 (%@)。每次同步覆盖或回滚前都会先保留时光机快照。",
                  @"%lu local save files (%@). A Time Machine snapshot is always created before overwrite or rollback."),
            (unsigned long)fileCount, MCSaveFormatByteCount(totalBytes)];
        self.crashClearBtn.hidden = YES;
    } else {
        [self.shieldCard setTintBackgroundColor:[UIColor colorWithRed:0.95 green:0.56 blue:0.15 alpha:0.15]];
        [self.shieldCard setBorderColor:[UIColor systemOrangeColor] width:1.0];
        self.shieldTitleLabel.text = MCLoc(@"⚠️ 检测到上次运行闪退/强退 · 已暂停自动上传", @"⚠️ Unclean Previous Exit · Auto-Upload Paused");
        self.shieldTitleLabel.textColor = [UIColor systemOrangeColor];
        self.shieldDetailLabel.text = MCLoc(@"为避免未写完的残缺存档污染电脑或云端主档，请先确认存档完好后再恢复。",
                                            @"To prevent partial crash saves from overwriting PC/cloud progress, verify saves first or restore a snapshot below.");
        self.crashClearBtn.hidden = NO;
    }

    NSString *ch = MCSaveSyncChannel();
    if ([ch isEqualToString:@"webdav"]) {
        self.channelSeg.selectedSegmentIndex = 1;
        NSDictionary *wd = MCSaveWebDAVConfig();
        BOOL ok = MCSaveWebDAVIsConfigured();
        self.channelDescLabel.text = ok
            ? [NSString stringWithFormat:MCLoc(@"已配置 WebDAV (%@)。Win · Mac · iPhone 三端直连不翻墙。", @"WebDAV linked (%@). Cross-platform Win · Mac · iOS direct sync."), wd[@"url"]]
            : MCLoc(@"支持坚果云、群晖、飞牛 NAS 与 Alist（国内直连，推荐 Win 用户使用）。", @"Works with Jianguoyun, Synology, fnOS & Alist (great for Windows + iPhone without VPN).");
        [self.channelPrimaryBtn setTitleText:MCLoc(@"配置 WebDAV", @"Configure WebDAV") symbolName:@"server.rack"];
        [self.channelSecondaryBtn setTitleText:MCLoc(@"测试连接", @"Test") symbolName:@"checkmark.circle"];
        self.channelSecondaryBtn.hidden = NO;
    } else if ([ch isEqualToString:@"lan"]) {
        self.channelSeg.selectedSegmentIndex = 2;
        self.channelDescLabel.text = MCLoc(@"回家与电脑连同一个 Wi-Fi，在桌面端点击推送/拉取即可安全同步并留档回滚。",
                                           @"Connect to the same Wi-Fi as your Windows/Mac PC and use MachBox Desktop to sync & review safely.");
        [self.channelPrimaryBtn setTitleText:MCLoc(@"打开局域网伴侣", @"Open LAN Companion") symbolName:@"wifi"];
        self.channelSecondaryBtn.hidden = YES;
    } else {
        self.channelSeg.selectedSegmentIndex = 0;
        self.channelDescLabel.text = MCCloudStatusSummary();
        [self.channelPrimaryBtn setTitleText:(MCCloudIsConfigured() ? MCLoc(@"更换 iCloud 目录", @"Change iCloud Folder") : MCLoc(@"选择 iCloud 目录", @"Link iCloud Folder"))
                                  symbolName:@"folder.badge.gearshape"];
        [self.channelSecondaryBtn setTitleText:MCLoc(@"解绑", @"Unlink") symbolName:@"icloud.slash"];
        self.channelSecondaryBtn.hidden = !MCCloudIsConfigured();
    }

    // Preserve previously focused itemId across state rebuilds
    NSArray<MCFocusRow *> *prevAvail = [self availableFocusRows];
    NSString *prevFocusId = (self.focusedRow >= 0 && self.focusedRow < (NSInteger)prevAvail.count)
        ? prevAvail[(NSUInteger)self.focusedRow].itemId : nil;

    // Rebuild Time Machine snapshot list
    for (UIView *v in [self.snapshotsStack.arrangedSubviews copy]) {
        [self.snapshotsStack removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    [self.displayedSnapshotIds removeAllObjects];
    [self.focusRows removeAllObjects];

    [self.focusRows addObject:[MCFocusRow buttonsRowWithId:@"crash_clear" card:self.shieldCard buttons:(self.crashClearBtn ? @[self.crashClearBtn] : @[]) firstInCard:YES defaultSub:nil]];
    [self.focusRows addObject:[MCFocusRow buttonsRowWithId:@"vault_quick_actions" card:self.shieldCard buttons:((self.backupBtn && self.syncBtn) ? @[self.backupBtn, self.syncBtn] : @[]) firstInCard:clean defaultSub:nil]];
    [self.focusRows addObject:[MCFocusRow segmentRowWithId:@"sync_channel" card:self.channelCard segment:self.channelSeg firstInCard:YES]];
    [self.focusRows addObject:[MCFocusRow buttonsRowWithId:@"channel_actions" card:self.channelCard buttons:((self.channelPrimaryBtn && self.channelSecondaryBtn) ? @[self.channelPrimaryBtn, self.channelSecondaryBtn] : @[]) firstInCard:NO defaultSub:nil]];

    NSArray<NSDictionary *> *snaps = MCSaveListSnapshots(gid);
    if (!snaps.count) {
        UILabel *empty = [UILabel new];
        empty.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular];
        empty.textColor = [UIColor colorWithWhite:0.65 alpha:1.0];
        empty.numberOfLines = 0;
        empty.text = MCLoc(@"暂无历史快照。点上方「立即备份」即可保留首份永久锁定的原始存档。",
                           @"No snapshots yet. Tap 'Backup Now' above to lock your first master save copy.");
        [self.snapshotsStack addArrangedSubview:empty];
        [self restoreFocusItemId:prevFocusId];
        [self refreshFocusHighlight];
        return;
    }

    NSDateFormatter *df = [NSDateFormatter new];
    df.dateStyle = NSDateFormatterShortStyle;
    df.timeStyle = NSDateFormatterShortStyle;

    for (NSUInteger idx = 0; idx < snaps.count; idx++) {
        NSDictionary *s = snaps[idx];
        NSString *snapId = s[@"snapshot_id"] ?: @"";
        [self.displayedSnapshotIds addObject:snapId];
        BOOL locked = [s[@"locked"] boolValue];
        NSDate *dt = [NSDate dateWithTimeIntervalSince1970:[s[@"created_at"] doubleValue]];

        UILabel *topLbl = [UILabel new];
        topLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        topLbl.textColor = UIColor.whiteColor;
        topLbl.text = [NSString stringWithFormat:@"%@ · %@", [self localizedReasonLabel:s[@"reason"] ?: @""], [df stringFromDate:dt]];
        topLbl.numberOfLines = 0;

        UILabel *subLbl = [UILabel new];
        subLbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
        subLbl.textColor = [UIColor colorWithWhite:0.74 alpha:1.0];
        subLbl.text = [NSString stringWithFormat:MCLoc(@"%@ 个文件 · %@%@", @"%@ files · %@%@"),
                       s[@"file_count"] ?: @0,
                       MCSaveFormatByteCount([s[@"total_bytes"] unsignedLongLongValue]),
                       locked ? MCLoc(@" · 已锁定防清理", @" · Locked") : @""];

        UIStackView *leftInfo = [[UIStackView alloc] initWithArrangedSubviews:@[topLbl, subLbl]];
        leftInfo.axis = UILayoutConstraintAxisVertical;
        leftInfo.spacing = 2;

        MCGlassButton *lockBtn = [MCGlassButton buttonWithTitle:nil
                                                     symbolName:(locked ? @"lock.fill" : @"lock.open")
                                                          style:MCGlassButtonStyleGlass];
        lockBtn.tag = (NSInteger)idx;
        [lockBtn addTarget:self action:@selector(snapshotLockTapped:) forControlEvents:UIControlEventTouchUpInside];

        MCGlassButton *rbBtn = [MCGlassButton buttonWithTitle:MCLoc(@"一键回滚", @"Rollback")
                                                   symbolName:@"arrow.uturn.backward.circle"
                                                        style:MCGlassButtonStyleGlass];
        rbBtn.accentColor = [UIColor systemOrangeColor];
        rbBtn.tag = (NSInteger)idx;
        [rbBtn addTarget:self action:@selector(snapshotRollbackTapped:) forControlEvents:UIControlEventTouchUpInside];

        UIStackView *rowBtns = [[UIStackView alloc] initWithArrangedSubviews:@[lockBtn, rbBtn]];
        rowBtns.axis = UILayoutConstraintAxisHorizontal;
        rowBtns.spacing = 6;

        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[leftInfo, rowBtns]];
        row.axis = UILayoutConstraintAxisHorizontal;
        row.alignment = UIStackViewAlignmentCenter;
        row.spacing = 8;

        UIView *pillCard = [self wrapGlassCard:row
                                          tint:(locked ? [UIColor colorWithRed:0.18 green:0.88 blue:0.81 alpha:0.08] : [UIColor colorWithWhite:1.0 alpha:0.03])
                                        border:(locked ? [UIColor colorWithRed:0.18 green:0.88 blue:0.81 alpha:0.34] : [UIColor colorWithWhite:1.0 alpha:0.09])];
        [self.snapshotsStack addArrangedSubview:pillCard];
        NSString *fId = [NSString stringWithFormat:@"snapshot_%lu", (unsigned long)idx];
        [self.focusRows addObject:[MCFocusRow buttonsRowWithId:fId card:pillCard buttons:@[lockBtn, rbBtn] firstInCard:YES defaultSub:^NSInteger{ return 1; }]];
    }
    [self restoreFocusItemId:prevFocusId];
    [self refreshFocusHighlight];
}

- (void)showVaultAlert:(NSString *)title message:(NSString *)msg {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:MCLoc(@"好", @"OK") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)clearCrashGuardTapped {
    MCSaveClearCrashGuard([self effectiveGameId]);
    MCHapticImpact(UIImpactFeedbackStyleMedium);
    [self refreshState];
    if (self.onStateChanged) self.onStateChanged();
}

- (void)backupNowTapped {
    NSError *err = nil;
    NSDictionary *snap = MCSaveCreateSnapshot(self.gameDir, [self effectiveManifest], @"manual_backup", NO, &err);
    if (snap) {
        MCHapticImpact(UIImpactFeedbackStyleMedium);
        [self refreshState];
        if (self.onStateChanged) self.onStateChanged();
        [self showVaultAlert:MCLoc(@"备份已保存", @"Backup Saved")
                     message:[NSString stringWithFormat:MCLoc(@"已为当前存档拍摄时光机快照（%@ 个文件），随时可一键回滚。",
                                                              @"Created Time Machine snapshot (%@ files). You can roll back to it anytime."), snap[@"file_count"]]];
    } else {
        [self showVaultAlert:MCLoc(@"暂无可备份存档", @"Nothing to Back Up")
                     message:err.localizedDescription ?: MCLoc(@"当前还未产生游戏存档文件。", @"No save files exist yet for this game.")];
    }
}

- (void)syncNowTapped {
    NSString *ch = MCSaveSyncChannel();
    if ([ch isEqualToString:@"lan"]) {
        if (self.onOpenLanCompanion) {
            [self dismissViewControllerAnimated:YES completion:self.onOpenLanCompanion];
        } else {
            [self showVaultAlert:MCLoc(@"局域网同步", @"LAN Sync")
                         message:MCLoc(@"请确保手机与电脑连在同一 Wi-Fi，然后在桌面端 MachBox 中一键推送或拉取。",
                                       @"Connect to the same Wi-Fi as your PC and sync from MachBox Desktop.")];
        }
        return;
    }
    if ([ch isEqualToString:@"webdav"] && !MCSaveWebDAVIsConfigured()) {
        [self showWebDAVConfigDialog];
        return;
    }
    if ([ch isEqualToString:@"icloud"] && !MCCloudIsConfigured()) {
        [self channelPrimaryTapped];
        return;
    }

    __weak typeof(self) weakSelf = self;
    NSArray<MCActionMenuItem *> *items = @[
        [MCActionMenuItem itemWithTitle:MCLoc(@"拉取云端存档到本机 (先自动备份本地)", @"Pull Cloud Saves (Auto-Backup First)")
                               subtitle:MCLoc(@"覆盖前自动拍摄本地时光机快照", @"Automatically creates a local Time Machine snapshot first")
                             symbolName:@"icloud.and.arrow.down"
                            destructive:NO
                                handler:^{
            MCCloudSyncGame(weakSelf.gameDir, [weakSelf effectiveManifest], YES, ^(BOOL ok, MCCloudSyncStats st, NSString *sum) {
                (void)st;
                [weakSelf refreshState];
                if (weakSelf.onStateChanged) weakSelf.onStateChanged();
                [weakSelf showVaultAlert:(ok ? MCLoc(@"拉取完成", @"Pull Complete") : MCLoc(@"拉取失败", @"Pull Failed")) message:sum];
            });
        }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"上传本机最新存档到云端", @"Push Local Saves to Cloud")
                               subtitle:MCLoc(@"将当前本机存档推送至远端目录", @"Uploads your latest local save files to cloud storage")
                             symbolName:@"icloud.and.arrow.up"
                            destructive:NO
                                handler:^{
            MCCloudSyncGame(weakSelf.gameDir, [weakSelf effectiveManifest], NO, ^(BOOL ok, MCCloudSyncStats st, NSString *sum) {
                (void)st;
                [weakSelf refreshState];
                if (weakSelf.onStateChanged) weakSelf.onStateChanged();
                [weakSelf showVaultAlert:(ok ? MCLoc(@"上传完成", @"Push Complete") : MCLoc(@"上传失败", @"Push Failed")) message:sum];
            });
        }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"取消", @"Cancel")
                               subtitle:nil
                             symbolName:@"xmark.circle"
                            destructive:NO
                                handler:^{}],
    ];
    MCActionMenuViewController *menu = [MCActionMenuViewController new];
    menu.menuTitle = MCLoc(@"选择同步方向", @"Choose Sync Direction");
    menu.menuSubtitle = MCLoc(@"↑↓ 选择 · A 确认 · B 返回", @"↑↓ Select · A Confirm · B Back");
    menu.items = items;
    menu.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:menu animated:YES completion:nil];
}

- (void)channelChanged:(UISegmentedControl *)seg {
    NSArray<NSString *> *chs = @[@"icloud", @"webdav", @"lan"];
    NSInteger idx = MAX(0, MIN(2, seg.selectedSegmentIndex));
    MCSaveSetSyncChannel(chs[(NSUInteger)idx]);
    MCHapticSelection();
    [self refreshState];
    if (self.onStateChanged) self.onStateChanged();
}

- (void)channelPrimaryTapped {
    NSString *ch = MCSaveSyncChannel();
    if ([ch isEqualToString:@"webdav"]) {
        [self showWebDAVConfigDialog];
    } else if ([ch isEqualToString:@"lan"]) {
        if (self.onOpenLanCompanion) {
            [self dismissViewControllerAnimated:YES completion:self.onOpenLanCompanion];
        }
    } else {
        if (self.onPickCloudFolder) {
            [self dismissViewControllerAnimated:YES completion:self.onPickCloudFolder];
        }
    }
}

- (void)channelSecondaryTapped {
    NSString *ch = MCSaveSyncChannel();
    if ([ch isEqualToString:@"webdav"]) {
        __weak typeof(self) weakSelf = self;
        MCSaveWebDAVTestConnection(^(BOOL ok, NSString *message) {
            [weakSelf showVaultAlert:(ok ? MCLoc(@"连接成功", @"Connected") : MCLoc(@"连接失败", @"Connection Failed"))
                             message:message];
        });
    } else if ([ch isEqualToString:@"icloud"]) {
        MCCloudClearBookmark();
        [self refreshState];
        if (self.onStateChanged) self.onStateChanged();
    }
}

- (void)showWebDAVConfigDialog {
    NSDictionary *cur = MCSaveWebDAVConfig();
    UIAlertController *a = [UIAlertController alertControllerWithTitle:MCLoc(@"配置 WebDAV 云盘", @"Configure WebDAV")
                                                               message:MCLoc(@"坚果云示例: https://dav.jianguoyun.com/dav（请填写安全选项里生成的应用密码）",
                                                                             @"Jianguoyun example: https://dav.jianguoyun.com/dav (use an app password)")
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"https://dav.jianguoyun.com/dav";
        tf.text = cur[@"url"];
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        MCAttachKeyboardDismissAccessory(tf);
    }];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = MCLoc(@"远端目录 (默认 /MachBox_Saves)", @"Remote Folder (/MachBox_Saves)");
        tf.text = cur[@"remote_path"];
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        MCAttachKeyboardDismissAccessory(tf);
    }];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = MCLoc(@"账号 / 邮箱", @"Username / Email");
        tf.text = cur[@"username"];
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        MCAttachKeyboardDismissAccessory(tf);
    }];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = MCLoc(@"应用专用密码", @"App Password");
        tf.text = cur[@"password"];
        tf.secureTextEntry = YES;
        MCAttachKeyboardDismissAccessory(tf);
    }];
    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:MCLoc(@"保存并测试", @"Save & Test") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *act) {
        NSArray<UITextField *> *tfs = a.textFields;
        MCSaveSetWebDAVConfig(@{
            @"url": tfs.count > 0 ? (tfs[0].text ?: @"") : @"",
            @"remote_path": tfs.count > 1 ? (tfs[1].text ?: @"/MachBox_Saves") : @"/MachBox_Saves",
            @"username": tfs.count > 2 ? (tfs[2].text ?: @"") : @"",
            @"password": tfs.count > 3 ? (tfs[3].text ?: @"") : @"",
        });
        [weakSelf refreshState];
        if (weakSelf.onStateChanged) weakSelf.onStateChanged();
        MCSaveWebDAVTestConnection(^(BOOL ok, NSString *message) {
            [weakSelf showVaultAlert:(ok ? MCLoc(@"WebDAV 已就绪", @"WebDAV Ready") : MCLoc(@"WebDAV 测试失败", @"WebDAV Test Failed"))
                             message:message];
        });
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)snapshotLockTapped:(MCGlassButton *)sender {
    NSInteger idx = sender.tag;
    if (idx < 0 || idx >= (NSInteger)self.displayedSnapshotIds.count) return;
    NSString *snapId = self.displayedSnapshotIds[(NSUInteger)idx];
    NSString *gid = [self effectiveGameId];
    BOOL currentlyLocked = NO;
    for (NSDictionary *s in MCSaveListSnapshots(gid)) {
        if ([s[@"snapshot_id"] isEqualToString:snapId]) {
            currentlyLocked = [s[@"locked"] boolValue];
            break;
        }
    }
    MCSaveToggleSnapshotLock(gid, snapId, !currentlyLocked);
    MCHapticSelection();
    [self refreshState];
}

- (void)snapshotRollbackTapped:(MCGlassButton *)sender {
    NSInteger idx = sender.tag;
    if (idx < 0 || idx >= (NSInteger)self.displayedSnapshotIds.count) return;
    NSString *snapId = self.displayedSnapshotIds[(NSUInteger)idx];
    __weak typeof(self) weakSelf = self;
    NSArray<MCActionMenuItem *> *items = @[
        [MCActionMenuItem itemWithTitle:MCLoc(@"先自动备份当前存档，再回滚到此快照", @"Backup Current Save & Roll Back")
                               subtitle:MCLoc(@"回滚前会为您保留当前现场，100% 可撤销反悔", @"Snapshots current progress first so rollback is always undoable")
                             symbolName:@"arrow.uturn.backward.circle.fill"
                            destructive:YES
                                handler:^{
            NSError *err = nil;
            NSDictionary *pre = nil;
            BOOL ok = MCSaveRollbackToSnapshot(weakSelf.gameDir, [weakSelf effectiveManifest], snapId, &pre, &err);
            MCHapticImpact(UIImpactFeedbackStyleHeavy);
            [weakSelf refreshState];
            if (weakSelf.onStateChanged) weakSelf.onStateChanged();
            if (ok) {
                [weakSelf showVaultAlert:MCLoc(@"已一键回滚 ✓", @"Rolled Back ✓")
                                 message:MCLoc(@"已恢复所选时间点存档，并已为您自动保留了回滚前现场。",
                                               @"Restored selected snapshot cleanly and saved a pre-rollback backup.")];
            } else {
                [weakSelf showVaultAlert:MCLoc(@"回滚失败", @"Rollback Failed")
                                 message:err.localizedDescription ?: @"Unknown error"];
            }
        }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"取消", @"Cancel")
                               subtitle:MCLoc(@"保持当前本地存档不变", @"Keep current local save files unchanged")
                             symbolName:@"xmark.circle"
                            destructive:NO
                                handler:^{}],
    ];
    MCActionMenuViewController *menu = [MCActionMenuViewController new];
    menu.menuTitle = MCLoc(@"确认一键回滚存档？", @"Confirm 1-Click Rollback?");
    menu.menuSubtitle = MCLoc(@"↑↓ 选择 · A 确认 · B 取消返回", @"↑↓ Select · A Confirm · B Cancel");
    menu.items = items;
    menu.selectedIndex = 1; // Default focus on Cancel for safety against double-confirm
    menu.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:menu animated:YES completion:nil];
}

- (NSArray<MCFocusRow *> *)availableFocusRows {
    NSMutableArray<MCFocusRow *> *avail = [NSMutableArray new];
    for (MCFocusRow *r in self.focusRows) {
        if (MCFocusRowIsAvailable(r, self.scrollView)) {
            [avail addObject:r];
        }
    }
    return avail;
}

- (void)restoreFocusItemId:(nullable NSString *)itemId {
    if (!itemId.length) return;
    NSArray<MCFocusRow *> *avail = [self availableFocusRows];
    for (NSInteger i = 0; i < (NSInteger)avail.count; i++) {
        if ([avail[(NSUInteger)i].itemId isEqualToString:itemId]) {
            self.focusedRow = i;
            return;
        }
    }
}

- (void)refreshFocusHighlight {
    BOOL hasHW = [[MCGamepadNavigator shared] isHardwareNavigationActive];
    NSArray<MCFocusRow *> *avail = [self availableFocusRows];
    if (avail.count > 0) {
        self.focusedRow = MAX(0, MIN((NSInteger)avail.count - 1, self.focusedRow));
    } else {
        self.focusedRow = 0;
    }
    MCFocusRow *cur = (avail.count > 0) ? avail[(NSUInteger)self.focusedRow] : nil;
    if (cur && cur.kind == MCFocusRowKindButtons) {
        NSArray<MCGlassButton *> *btns = MCFocusRowActiveButtons(cur, self.scrollView);
        self.focusedSubIndex = btns.count ? MAX(0, MIN((NSInteger)btns.count - 1, self.focusedSubIndex)) : 0;
    } else {
        self.focusedSubIndex = 0;
    }
    MCApplyFocusAppearanceToRows(self.focusRows, cur, self.focusedSubIndex, self.scrollView, hasHW, [self effectiveAccent]);
    // Restore shieldCard custom status border when shieldCard is not currently focused
    if (self.shieldCard && (!hasHW || !cur || cur.parentCard != self.shieldCard)) {
        BOOL clean = MCSaveLastSessionWasClean([self effectiveGameId]);
        [self.shieldCard setBorderColor:(clean ? [UIColor colorWithRed:0.24 green:0.86 blue:0.60 alpha:0.36] : [UIColor systemOrangeColor])
                                  width:(clean ? 0.85 : 1.0)];
    }
}

- (void)handleGamepadAction:(MCGamepadAction)action {
    if (action == MCGamepadActionBack || action == MCGamepadActionMenu) {
        [self closeModal];
        return;
    } else if (action == MCGamepadActionX) {
        [self backupNowTapped];
        return;
    }

    NSArray<MCFocusRow *> *avail = [self availableFocusRows];
    if (!avail.count) return;
    self.focusedRow = MAX(0, MIN((NSInteger)avail.count - 1, self.focusedRow));

    if (action == MCGamepadActionUp) {
        if (self.focusedRow > 0) {
            self.focusedRow -= 1;
            MCFocusRow *nextRow = avail[(NSUInteger)self.focusedRow];
            self.focusedSubIndex = nextRow.defaultSubIndexBlock ? nextRow.defaultSubIndexBlock() : 0;
            MCHapticSelection();
            [self refreshFocusHighlight];
            MCScrollFocusedRowToVisible(self.scrollView, nextRow, self.focusedSubIndex, (self.focusedRow == 0), YES);
        }
        return;
    } else if (action == MCGamepadActionDown) {
        if (self.focusedRow + 1 < (NSInteger)avail.count) {
            self.focusedRow += 1;
            MCFocusRow *nextRow = avail[(NSUInteger)self.focusedRow];
            self.focusedSubIndex = nextRow.defaultSubIndexBlock ? nextRow.defaultSubIndexBlock() : 0;
            MCHapticSelection();
            [self refreshFocusHighlight];
            MCScrollFocusedRowToVisible(self.scrollView, nextRow, self.focusedSubIndex, NO, YES);
        }
        return;
    }

    MCFocusRow *cur = avail[(NSUInteger)self.focusedRow];
    if (cur.kind == MCFocusRowKindButtons) {
        NSArray<MCGlassButton *> *btns = MCFocusRowActiveButtons(cur, self.scrollView);
        if (!btns.count) return;
        self.focusedSubIndex = MAX(0, MIN((NSInteger)btns.count - 1, self.focusedSubIndex));
        if (action == MCGamepadActionLeft) {
            if (self.focusedSubIndex > 0) {
                self.focusedSubIndex -= 1;
                MCHapticSelection();
                [self refreshFocusHighlight];
                MCScrollFocusedRowToVisible(self.scrollView, cur, self.focusedSubIndex, (self.focusedRow == 0), YES);
            }
        } else if (action == MCGamepadActionRight) {
            if (self.focusedSubIndex + 1 < (NSInteger)btns.count) {
                self.focusedSubIndex += 1;
                MCHapticSelection();
                [self refreshFocusHighlight];
                MCScrollFocusedRowToVisible(self.scrollView, cur, self.focusedSubIndex, (self.focusedRow == 0), YES);
            }
        } else if (action == MCGamepadActionConfirm) {
            MCHapticImpact(UIImpactFeedbackStyleLight);
            [btns[(NSUInteger)self.focusedSubIndex] sendActionsForControlEvents:UIControlEventTouchUpInside];
            [self refreshFocusHighlight];
        }
    } else if (cur.kind == MCFocusRowKindSegment && cur.segment) {
        UISegmentedControl *seg = cur.segment;
        NSInteger n = (NSInteger)seg.numberOfSegments;
        if (n <= 0) return;
        NSInteger curIdx = MAX(0, MIN(n - 1, seg.selectedSegmentIndex));
        NSInteger nextIdx = curIdx;
        if (action == MCGamepadActionLeft) nextIdx = MAX(0, curIdx - 1);
        else if (action == MCGamepadActionRight) nextIdx = MIN(n - 1, curIdx + 1);
        else if (action == MCGamepadActionConfirm) nextIdx = (curIdx + 1) % n;
        if (nextIdx != curIdx) {
            seg.selectedSegmentIndex = nextIdx;
            MCHapticSelection();
            [seg sendActionsForControlEvents:UIControlEventValueChanged];
            [self refreshFocusHighlight];
        }
    }
}

- (NSDictionary *)debugGamepadFocusSnapshot {
    return MCBuildFocusSnapshot(@"save_vault",
                                0,
                                [self availableFocusRows],
                                self.focusedRow,
                                self.focusedSubIndex,
                                self.scrollView);
}

- (void)closeModal {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end
