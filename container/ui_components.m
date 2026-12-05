#import "ui_components.h"
#import "lan_import.h"
#import "mc_i18n.h"
#import <QuartzCore/QuartzCore.h>

extern NSString *ShimEnhancerSummary(void);
extern void ShimEnhancerReloadSettings(void);
extern NSDictionary *ShimGetAutoHDRTelemetry(void);
extern BOOL ShimPerfHUDIsEnabled(void);
extern void ShimPerfHUDSetEnabled(BOOL enabled);
extern void ShimRefreshScreenSnapshotNow(void);
extern BOOL ShimIsExternalMirrorAttached(void);
extern NSString *ShimVirtualPadGetLayout(void);
extern void ShimVirtualPadSetLayout(NSString *layout);

void MCApplyContinuousRadius(UIView *view, CGFloat radius) {
    view.layer.cornerRadius = radius;
    view.layer.cornerCurve = kCACornerCurveContinuous;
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
    return [UIColor colorWithRed:0.20 green:0.84 blue:0.78 alpha:1.0];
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
    [lbl setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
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
    CGFloat r = MIN(self.bounds.size.height * 0.5, 22.0);
    if (r < 12.0) r = 18.0;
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
        self.layer.borderWidth = self.kbdFocused ? 2.4 : 0.5;
        self.layer.borderColor = self.kbdFocused ? focusRing.CGColor : [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
        self.layer.shadowColor = (self.accentColor ?: MCDefaultAccent()).CGColor;
        self.layer.shadowOpacity = self.kbdFocused ? 0.58 : 0.36;
        self.layer.shadowRadius = self.kbdFocused ? 16.0 : 12.0;
        self.layer.shadowOffset = CGSizeMake(0, 4);
        UIColor *fg = [UIColor colorWithRed:0.04 green:0.06 blue:0.08 alpha:1.0];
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
            : [UIColor colorWithWhite:1.0 alpha:(self.kbdFocused ? 0.16 : 0.08)];
        self.layer.borderWidth = self.kbdFocused ? 2.2 : 0.5;
        self.layer.borderColor = self.kbdFocused ? focusRing.CGColor : [UIColor colorWithWhite:1.0 alpha:0.20].CGColor;
        self.layer.shadowColor = focusRing.CGColor;
        self.layer.shadowOpacity = self.kbdFocused ? 0.40 : 0.0;
        self.layer.shadowRadius = self.kbdFocused ? 10.0 : 0.0;
        self.layer.shadowOffset = CGSizeZero;
        self.titleLabel.textColor = UIColor.whiteColor;
        self.iconView.tintColor = UIColor.whiteColor;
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
        self.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
        self.layer.borderWidth = 0.5;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.15].CGColor;
        MCApplyContinuousRadius(self, 12);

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
        lbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
        lbl.textColor = [UIColor colorWithWhite:0.90 alpha:1.0];
        lbl.lineBreakMode = NSLineBreakByTruncatingMiddle;
        _label = lbl;

        UIStackView *st = [[UIStackView alloc] initWithArrangedSubviews:@[dot, iv, lbl]];
        st.axis = UILayoutConstraintAxisHorizontal;
        st.alignment = UIStackViewAlignmentCenter;
        st.spacing = 5;
        st.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:st];
        [NSLayoutConstraint activateConstraints:@[
            [st.topAnchor constraintEqualToAnchor:self.topAnchor constant:4.5],
            [self.bottomAnchor constraintEqualToAnchor:st.bottomAnchor constant:4.5],
            [st.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:9],
            [self.trailingAnchor constraintEqualToAnchor:st.trailingAnchor constant:9],
        ]];
        [self updateWithDotColor:dotColor symbolName:symbol text:text textColor:nil];
    }
    return self;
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
        self.iconView.tintColor = textColor ?: [UIColor colorWithWhite:0.88 alpha:1.0];
        self.iconView.hidden = NO;
    } else {
        self.iconView.hidden = YES;
    }
    self.label.text = text ?: @"";
    if (textColor) self.label.textColor = textColor;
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
@property (nonatomic, strong) UIView *artworkFrame;
@property (nonatomic, strong) UIImageView *artworkView;
@property (nonatomic, strong) UIView *footerBar;
@property (nonatomic, strong) UIView *statusDot;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) UIImageView *importIconView;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *squareArtInsets;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *wideArtInsets;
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
        box.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.13 alpha:0.96];
        box.clipsToBounds = YES;
        MCApplyContinuousRadius(box, 20);
        box.layer.borderWidth = 0.75;
        box.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
        [self.contentView addSubview:box];
        [NSLayoutConstraint activateConstraints:@[
            [box.topAnchor constraintEqualToAnchor:self.contentView.topAnchor],
            [box.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor],
            [box.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor],
            [box.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor],
        ]];
        _cardBox = box;

        UIView *artBox = [UIView new];
        artBox.translatesAutoresizingMaskIntoConstraints = NO;
        artBox.backgroundColor = [UIColor colorWithRed:0.07 green:0.08 blue:0.12 alpha:1.0];
        artBox.clipsToBounds = YES;
        [box addSubview:artBox];
        _artworkFrame = artBox;

        UIImageView *iv = [UIImageView new];
        iv.translatesAutoresizingMaskIntoConstraints = NO;
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.clipsToBounds = YES;
        MCApplyContinuousRadius(iv, 14);
        [artBox addSubview:iv];
        _artworkView = iv;

        _squareArtInsets = @[
            [iv.topAnchor constraintEqualToAnchor:artBox.topAnchor constant:12],
            [iv.bottomAnchor constraintEqualToAnchor:artBox.bottomAnchor constant:-10],
            [iv.leadingAnchor constraintEqualToAnchor:artBox.leadingAnchor constant:12],
            [iv.trailingAnchor constraintEqualToAnchor:artBox.trailingAnchor constant:-12],
        ];
        _wideArtInsets = @[
            [iv.topAnchor constraintEqualToAnchor:artBox.topAnchor],
            [iv.bottomAnchor constraintEqualToAnchor:artBox.bottomAnchor],
            [iv.leadingAnchor constraintEqualToAnchor:artBox.leadingAnchor],
            [iv.trailingAnchor constraintEqualToAnchor:artBox.trailingAnchor],
        ];
        [NSLayoutConstraint activateConstraints:_squareArtInsets];

        UIImageView *impIv = [UIImageView new];
        impIv.translatesAutoresizingMaskIntoConstraints = NO;
        UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:40 weight:UIImageSymbolWeightMedium];
        impIv.image = [[UIImage systemImageNamed:@"plus.circle.fill" withConfiguration:symCfg]
            imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        impIv.tintColor = MCDefaultAccent();
        impIv.hidden = YES;
        [artBox addSubview:impIv];
        _importIconView = impIv;

        UIView *footer = [UIView new];
        footer.translatesAutoresizingMaskIntoConstraints = NO;
        footer.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.10 alpha:0.96];
        [box addSubview:footer];
        _footerBar = footer;

        UIView *sep = [UIView new];
        sep.translatesAutoresizingMaskIntoConstraints = NO;
        sep.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
        [footer addSubview:sep];

        UIView *dot = [UIView new];
        dot.translatesAutoresizingMaskIntoConstraints = NO;
        dot.layer.cornerRadius = 4.0;
        [footer addSubview:dot];
        _statusDot = dot;

        UILabel *titleLbl = [UILabel new];
        titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
        titleLbl.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightBold];
        titleLbl.textColor = UIColor.whiteColor;
        titleLbl.numberOfLines = 1;
        titleLbl.lineBreakMode = NSLineBreakByTruncatingTail;
        [footer addSubview:titleLbl];
        _titleLabel = titleLbl;

        UILabel *subLbl = [UILabel new];
        subLbl.translatesAutoresizingMaskIntoConstraints = NO;
        subLbl.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightMedium];
        subLbl.textColor = [UIColor colorWithWhite:0.66 alpha:1.0];
        subLbl.numberOfLines = 1;
        subLbl.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [footer addSubview:subLbl];
        _subtitleLabel = subLbl;

        [NSLayoutConstraint activateConstraints:@[
            [artBox.topAnchor constraintEqualToAnchor:box.topAnchor],
            [artBox.leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
            [artBox.trailingAnchor constraintEqualToAnchor:box.trailingAnchor],
            [artBox.bottomAnchor constraintEqualToAnchor:footer.topAnchor],

            [footer.leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
            [footer.trailingAnchor constraintEqualToAnchor:box.trailingAnchor],
            [footer.bottomAnchor constraintEqualToAnchor:box.bottomAnchor],
            [footer.heightAnchor constraintEqualToConstant:50],

            [sep.topAnchor constraintEqualToAnchor:footer.topAnchor],
            [sep.leadingAnchor constraintEqualToAnchor:footer.leadingAnchor],
            [sep.trailingAnchor constraintEqualToAnchor:footer.trailingAnchor],
            [sep.heightAnchor constraintEqualToConstant:0.5],

            [dot.widthAnchor constraintEqualToConstant:8],
            [dot.heightAnchor constraintEqualToConstant:8],
            [dot.trailingAnchor constraintEqualToAnchor:footer.trailingAnchor constant:-10],
            [dot.centerYAnchor constraintEqualToAnchor:titleLbl.centerYAnchor],

            [titleLbl.topAnchor constraintEqualToAnchor:footer.topAnchor constant:7],
            [titleLbl.leadingAnchor constraintEqualToAnchor:footer.leadingAnchor constant:10],
            [titleLbl.trailingAnchor constraintLessThanOrEqualToAnchor:dot.leadingAnchor constant:-6],

            [subLbl.topAnchor constraintEqualToAnchor:titleLbl.bottomAnchor constant:2],
            [subLbl.leadingAnchor constraintEqualToAnchor:footer.leadingAnchor constant:10],
            [subLbl.trailingAnchor constraintEqualToAnchor:footer.trailingAnchor constant:-10],

            [impIv.centerXAnchor constraintEqualToAnchor:artBox.centerXAnchor],
            [impIv.centerYAnchor constraintEqualToAnchor:artBox.centerYAnchor],
        ]];
    }
    return self;
}

- (void)configureWithTitle:(NSString *)title
                  subtitle:(NSString *)subtitle
                   artwork:(UIImage *)artwork
               isWideCover:(BOOL)isWideCover
               needsResign:(BOOL)needsResign
               accentColor:(UIColor *)accent
                   focused:(BOOL)focused {
    self.isImportCard = NO;
    self.importIconView.hidden = YES;
    self.artworkView.hidden = NO;
    self.artworkView.image = artwork;
    self.statusDot.hidden = NO;

    if (isWideCover) {
        [NSLayoutConstraint deactivateConstraints:self.squareArtInsets];
        [NSLayoutConstraint activateConstraints:self.wideArtInsets];
        self.artworkView.contentMode = UIViewContentModeScaleAspectFill;
        MCApplyContinuousRadius(self.artworkView, 0);
    } else {
        [NSLayoutConstraint deactivateConstraints:self.wideArtInsets];
        [NSLayoutConstraint activateConstraints:self.squareArtInsets];
        self.artworkView.contentMode = UIViewContentModeScaleAspectFit;
        MCApplyContinuousRadius(self.artworkView, 14);
    }

    self.titleLabel.text = title ?: @"Untitled";
    self.titleLabel.textAlignment = NSTextAlignmentLeft;
    self.subtitleLabel.text = subtitle ?: @"";
    self.subtitleLabel.textAlignment = NSTextAlignmentLeft;
    self.statusDot.backgroundColor = needsResign ? [UIColor systemOrangeColor] : [UIColor systemGreenColor];

    [self setCardFocused:focused accentColor:accent animated:NO];
}

- (void)configureAsImportCardWithFocused:(BOOL)focused {
    self.isImportCard = YES;
    self.artworkView.image = nil;
    self.artworkView.hidden = YES;
    self.statusDot.hidden = YES;
    self.importIconView.hidden = NO;

    self.titleLabel.text = MCLoc(@"导入游戏", @"Import Game");
    self.titleLabel.textAlignment = NSTextAlignmentCenter;
    self.subtitleLabel.text = MCLoc(@".zip / 文件夹 / 局域网", @".zip / Folder / LAN");
    self.subtitleLabel.textAlignment = NSTextAlignmentCenter;

    [self setCardFocused:focused accentColor:MCDefaultAccent() animated:NO];
}

- (void)setCardFocused:(BOOL)focused accentColor:(UIColor *)accent animated:(BOOL)animated {
    UIColor *glow = accent ?: MCDefaultAccent();
    void (^apply)(void) = ^{
        CGFloat restScale = self.compactGridMode ? 1.0 : 0.96;
        CGFloat focusScale = self.compactGridMode ? 1.03 : 1.04;
        CGFloat s = focused ? focusScale : restScale;
        self.cardBox.transform = CGAffineTransformMakeScale(s, s);
        self.cardBox.alpha = focused ? 1.0 : (self.compactGridMode ? 0.92 : 0.85);
        self.cardBox.layer.borderWidth = focused ? 2.5 : 0.75;
        self.cardBox.layer.borderColor = focused ? glow.CGColor : [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
        self.contentView.layer.shadowColor = glow.CGColor;
        self.contentView.layer.shadowOpacity = focused ? 0.48 : 0.0;
        self.contentView.layer.shadowRadius = focused ? 18.0 : 0.0;
        self.contentView.layer.shadowOffset = CGSizeMake(0, 8);
    };
    if (animated) {
        MCAnimateSpring(0.28, 0.84, apply, nil);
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
            self.contentView.transform = CGAffineTransformMakeScale(0.96, 0.96);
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
        self.selectedIndex = (self.selectedIndex - 1 + (NSInteger)self.items.count) % (NSInteger)self.items.count;
        MCHapticSelection();
        [self.tableView reloadData];
        [self.tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:self.selectedIndex]
                              atScrollPosition:UITableViewScrollPositionNone animated:YES];
    } else if (action == MCGamepadActionDown) {
        self.selectedIndex = (self.selectedIndex + 1) % (NSInteger)self.items.count;
        MCHapticSelection();
        [self.tableView reloadData];
        [self.tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:self.selectedIndex]
                              atScrollPosition:UITableViewScrollPositionNone animated:YES];
    } else if (action == MCGamepadActionConfirm) {
        [self triggerIndex:self.selectedIndex];
    } else if (action == MCGamepadActionBack || action == MCGamepadActionMenu) {
        [self closeMenu];
    }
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

#pragma mark - MCGraphicsSettingsViewController

@interface MCGraphicsSettingsViewController ()
@property (nonatomic, strong) UISegmentedControl *tabSeg;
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
@property (nonatomic, strong) UISegmentedControl *frameGenSeg;
@property (nonatomic, strong) UISegmentedControl *autoHdrSeg;
@property (nonatomic, strong) UILabel *hdrAlgoDescLabel;
@property (nonatomic, strong) UILabel *hdrStatusLabel;
@property (nonatomic, strong) UISegmentedControl *extMirrorSeg;
@property (nonatomic, strong) UILabel *extMirrorStatusLabel;
@property (nonatomic, strong) MCGlassButton *openMirrorWindowBtn;
@property (nonatomic, strong) UISwitch *perfHudSwitch;
@property (nonatomic, strong) UISegmentedControl *vpadLayoutSeg;
@property (nonatomic, strong) UISegmentedControl *languageSeg;
@property (nonatomic, strong) NSArray<UIView *> *tabPages;
@property (nonatomic, strong) NSArray<NSArray<UIView *> *> *tabFocusRows;
@property (nonatomic) NSInteger activeTab;
@property (nonatomic) NSInteger focusedRow;
@property (nonatomic) NSInteger selectedPresetIndex;
@end

@implementation MCGraphicsSettingsViewController

+ (NSArray<NSString *> *)upscaleKeys { return @[@"auto", @"off", @"quality", @"balanced", @"performance"]; }
+ (NSArray<NSString *> *)sharpnessKeys { return @[@"off", @"medium", @"high"]; }
+ (NSArray<NSString *> *)frameCapKeys { return @[@"0", @"30", @"60"]; }
+ (NSArray<NSString *> *)frameGenKeys { return @[@"off", @"2x"]; }
+ (NSArray<NSString *> *)autoHdrKeys { return @[@"off", @"nhdr", @"pumbo", @"bt2446a"]; }
+ (NSArray<NSString *> *)extMirrorKeys { return @[@"off", @"mirror", @"tv_only"]; }
+ (NSArray<NSString *> *)vpadKeys { return @[@"xbox", @"ps", @"ns"]; }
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
    inner.translatesAutoresizingMaskIntoConstraints = NO;
    [box.contentContainer addSubview:inner];
    [NSLayoutConstraint activateConstraints:@[
        [inner.topAnchor constraintEqualToAnchor:box.contentContainer.topAnchor constant:12],
        [inner.bottomAnchor constraintEqualToAnchor:box.contentContainer.bottomAnchor constant:-12],
        [inner.leadingAnchor constraintEqualToAnchor:box.contentContainer.leadingAnchor constant:14],
        [inner.trailingAnchor constraintEqualToAnchor:box.contentContainer.trailingAnchor constant:-14],
    ]];
    return box;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.controllerUserInteractionEnabled = NO;
    self.preferredContentSize = CGSizeMake(590, 680);
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(refreshFocusHighlight)
                                               name:MCInputDeviceStateDidChangeNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onDisplaySnapshotChanged:)
                                               name:@"SHIMDisplaySnapshotDidChangeNotification"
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

    UILabel *hdrTitle = [UILabel new];
    hdrTitle.translatesAutoresizingMaskIntoConstraints = NO;
    hdrTitle.text = MCLoc(@"控制中心", @"Control Center");
    hdrTitle.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
    hdrTitle.textColor = UIColor.whiteColor;
    [self.view addSubview:hdrTitle];

    MCGlassButton *doneBtn = [MCGlassButton buttonWithTitle:MCLoc(@"完成", @"Done") symbolName:@"checkmark" style:MCGlassButtonStylePrimary];
    doneBtn.accentColor = [self effectiveAccent];
    doneBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [doneBtn addTarget:self action:@selector(closeModal) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:doneBtn];

    UISegmentedControl *tSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"画质与超分", @"Graphics & Scale"),
        MCLoc(@"HDR 与显示", @"HDR & Display"),
        MCLoc(@"帧率与监控", @"FPS & System"),
    ]];
    tSeg.translatesAutoresizingMaskIntoConstraints = NO;
    tSeg.selectedSegmentTintColor = [self effectiveAccent];
    [tSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [tSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    tSeg.selectedSegmentIndex = 0;
    [tSeg addTarget:self action:@selector(tabChanged:) forControlEvents:UIControlEventValueChanged];
    [self.view addSubview:tSeg];
    self.tabSeg = tSeg;

    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    [self.view addSubview:scroll];

    UIStackView *stack = [UIStackView new];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    [scroll addSubview:stack];

    UILayoutGuide *sg = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [hdrTitle.topAnchor constraintEqualToAnchor:sg.topAnchor constant:16],
        [hdrTitle.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:20],
        [doneBtn.centerYAnchor constraintEqualToAnchor:hdrTitle.centerYAnchor],
        [doneBtn.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-20],
        [tSeg.topAnchor constraintEqualToAnchor:hdrTitle.bottomAnchor constant:12],
        [tSeg.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:20],
        [tSeg.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-20],
        [scroll.topAnchor constraintEqualToAnchor:tSeg.bottomAnchor constant:10],
        [scroll.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:4],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-20],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-20],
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
    [stack addArrangedSubview:page0];
    [stack addArrangedSubview:page1];
    [stack addArrangedSubview:page2];
    self.tabPages = @[page0, page1, page2];

    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSDictionary *initHT = ShimGetAutoHDRTelemetry() ?: @{};

    // === TAB 0: 画质与超分 ===
    UILabel *recTitle = [UILabel new];
    recTitle.text = MCLoc(@"本机设备画像与推荐方案", @"Device Profile & Recommendation");
    recTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    recTitle.textColor = UIColor.whiteColor;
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

    // === TAB 2: 帧率与监控 ===
    // Global Frame Cap
    UILabel *cTitle = [UILabel new];
    cTitle.text = MCLoc(@"全局锁帧 (VSync 精准限帧)", @"Global Frame Cap (VSync)");
    cTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    cTitle.textColor = UIColor.whiteColor;
    UISegmentedControl *cSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"不限", @"Unlimited"),
        @"30 FPS",
        @"60 FPS",
    ]];
    cSeg.selectedSegmentTintColor = [self effectiveAccent];
    [cSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [cSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    NSString *curC = [NSUserDefaults.standardUserDefaults stringForKey:@"MCFrameCap"] ?: @"0";
    NSUInteger cIdx = [[self.class frameCapKeys] indexOfObject:curC];
    cSeg.selectedSegmentIndex = (cIdx != NSNotFound) ? (NSInteger)cIdx : 0;
    [cSeg addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.frameCapSeg = cSeg;
    UILabel *cDesc = [UILabel new];
    cDesc.text = MCLoc(@"单队列串行呈递 + 120Hz ProMotion 硬件控距，配合 2× 插帧实现稳定 30→60 / 60→120。",
                       @"Single-owner serial queue + 120Hz ProMotion pacing; pairs with 2× Frame Gen for smooth 30→60 / 60→120.");
    cDesc.font = [UIFont systemFontOfSize:12];
    cDesc.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    cDesc.numberOfLines = 0;
    UIStackView *cStack = [[UIStackView alloc] initWithArrangedSubviews:@[cTitle, cSeg, cDesc]];
    cStack.axis = UILayoutConstraintAxisVertical;
    cStack.spacing = 7;
    UIView *cRow = [self wrapGlassRow:cStack];
    [page2 addArrangedSubview:cRow];

    // Optical-Flow Frame Gen
    UILabel *fTitle = [UILabel new];
    fTitle.text = MCLoc(@"全局插帧 (Metal 光流 2×)", @"2× Frame Generation (Metal Optical Flow)");
    fTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    fTitle.textColor = UIColor.whiteColor;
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
    fDesc.text = MCLoc(@"基于相邻帧亮度光流场合成中间帧，静止 UI 自动防撕裂混合，繁忙时仅跳过合成帧。",
                       @"Synthesizes mid-frames from luma optical flow with static UI anti-tear blending; drops cleanly under heavy load.");
    fDesc.font = [UIFont systemFontOfSize:12];
    fDesc.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    fDesc.numberOfLines = 0;
    UIStackView *fStack = [[UIStackView alloc] initWithArrangedSubviews:@[fTitle, fSeg, fDesc]];
    fStack.axis = UILayoutConstraintAxisVertical;
    fStack.spacing = 7;
    UIView *fRow = [self wrapGlassRow:fStack];
    [page2 addArrangedSubview:fRow];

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

    // Virtual Gamepad Layout (Xbox / PlayStation / Switch)
    UILabel *vpTitle = [UILabel new];
    vpTitle.text = MCLoc(@"虚拟手柄按键布局 (含 L1/L2/R1/R2/L3/R3/菜单)", @"Virtual Gamepad Layout (L1/L2/R1/R2/L3/R3/Menu)");
    vpTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    vpTitle.textColor = UIColor.whiteColor;
    UISegmentedControl *vpSeg = [[UISegmentedControl alloc] initWithItems:@[@"Xbox (ABXY)", @"PS (✕○□△)", @"Switch (BAYX)"]];
    vpSeg.selectedSegmentTintColor = [self effectiveAccent];
    [vpSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]} forState:UIControlStateNormal];
    [vpSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor} forState:UIControlStateSelected];
    NSString *curVP = ShimVirtualPadGetLayout();
    NSUInteger vpIdx = [[self.class vpadKeys] indexOfObject:curVP.lowercaseString];
    vpSeg.selectedSegmentIndex = (vpIdx != NSNotFound) ? (NSInteger)vpIdx : 0;
    [vpSeg addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    self.vpadLayoutSeg = vpSeg;
    UILabel *vpDesc = [UILabel new];
    vpDesc.text = MCLoc(@"游戏内点右上角 🎮 → Pad 开启触控手柄，支持双摇杆、十字键、肩键与线性扳机多点触控；切布局可同步变更游戏内图标提示。",
                        @"Tap 🎮 → Pad in-game to enable multi-touch sticks, cross D-pad, shoulders & triggers; layout updates button glyphs.");
    vpDesc.font = [UIFont systemFontOfSize:12];
    vpDesc.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    vpDesc.numberOfLines = 0;
    UIStackView *vpStack = [[UIStackView alloc] initWithArrangedSubviews:@[vpTitle, vpSeg, vpDesc]];
    vpStack.axis = UILayoutConstraintAxisVertical;
    vpStack.spacing = 7;
    UIView *vpRow = [self wrapGlassRow:vpStack];
    [page2 addArrangedSubview:vpRow];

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

    self.tabFocusRows = @[
        @[preRow, uRow, shRow, tmpRow],
        @[hRow, mRow],
        @[cRow, fRow, pRow, vpRow, langRow],
    ];
    NSInteger initTab = MAX(0, MIN(2, self.initialTabIndex));
    self.activeTab = initTab;
    self.focusedRow = 0;
    [self selectTabIndex:initTab];
    [self refreshPreviewAndPresetHighlight];
    [self refreshFocusHighlight];

    UILabel *footer = [UILabel new];
    footer.text = MCLoc(@"手柄快捷键：LB / RB 切换分类 · ↑↓ 切换行 · ←→ / A 调整选项 · B 关闭",
                        @"Gamepad: LB / RB Switch Tab · ↑↓ Row · ←→ / A Adjust · B Close");
    footer.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    footer.textColor = [self effectiveAccent];
    footer.textAlignment = NSTextAlignmentCenter;
    [stack addArrangedSubview:footer];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    ShimRefreshScreenSnapshotNow();
    [self refreshPreviewAndPresetHighlight];
    [[MCGamepadNavigator shared] pushTarget:self];
}

- (void)onDisplaySnapshotChanged:(NSNotification *)n {
    (void)n;
    [self refreshPreviewAndPresetHighlight];
}

- (void)openMirrorWindowTapped {
    NSUserActivity *act = [[NSUserActivity alloc] initWithActivityType:@"com.macosgametoios.maccontainer.externalMirror"];
    act.title = MCLoc(@"MacContainer 外屏 HDR 镜像", @"MacContainer External HDR Mirror");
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
    NSInteger clamped = (idx + n) % n;
    self.activeTab = clamped;
    self.tabSeg.selectedSegmentIndex = clamped;
    self.focusedRow = 0;
    for (NSInteger i = 0; i < n; i++) {
        self.tabPages[(NSUInteger)i].hidden = (i != clamped);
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
    long tgtHz = [ht[@"target_hz"] longValue];
    BOOL highHz = (tgtHz >= 100);
    self.frameCapSeg.selectedSegmentIndex = highHz ? 0 : 2; // 120Hz: unlimited+Auto2x; 60Hz TV: lock 60
    self.frameGenSeg.selectedSegmentIndex = highHz ? 1 : 0;
    MCHapticImpact(UIImpactFeedbackStyleMedium);
    [self settingsChanged];
}

- (void)applyPresetAtIndex:(NSInteger)idx {
    self.selectedPresetIndex = idx;
    if (idx == 0) {
        self.upscaleSeg.selectedSegmentIndex = 1; // off (native)
        self.sharpnessSeg.selectedSegmentIndex = 0;
        self.frameCapSeg.selectedSegmentIndex = 0; // unlim
        self.frameGenSeg.selectedSegmentIndex = 0; // off
    } else if (idx == 1) {
        self.upscaleSeg.selectedSegmentIndex = 1; // off
        self.sharpnessSeg.selectedSegmentIndex = 0;
        self.frameCapSeg.selectedSegmentIndex = 2; // 60
        self.frameGenSeg.selectedSegmentIndex = 1; // 2x
    } else if (idx == 2) {
        self.upscaleSeg.selectedSegmentIndex = 1; // off
        self.sharpnessSeg.selectedSegmentIndex = 0;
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
    if (u == 1 && c == 0 && f == 0) matchPreset = 0;
    else if (u == 1 && c == 2 && f == 1) matchPreset = 1;
    else if (u == 1 && c == 1 && f == 1) matchPreset = 2;
    else if (u == 3 && c == 2 && f == 1) matchPreset = 3;
    self.selectedPresetIndex = (matchPreset >= 0) ? matchPreset : self.selectedPresetIndex;

    for (NSInteger i = 0; i < (NSInteger)self.presetButtons.count; i++) {
        [self.presetButtons[(NSUInteger)i] setButtonStyle:(i == matchPreset) ? MCGlassButtonStylePrimary : MCGlassButtonStyleGlass];
    }

    NSString *uTxt = (u == 0) ? MCLoc(@"智能推荐", @"Auto")
        : (u == 2 ? MCLoc(@"MetalFX 质量75%", @"MetalFX Qual 75%")
        : (u == 3 ? MCLoc(@"MetalFX 平衡67%", @"MetalFX Bal 67%")
        : (u == 4 ? MCLoc(@"MetalFX 性能50%", @"MetalFX Perf 50%") : MCLoc(@"原生渲染", @"Native"))));
    NSString *shTxt = (sh == 2) ? MCLoc(@"+RCAS高", @"+RCAS Hi") : (sh == 1 ? MCLoc(@"+RCAS中", @"+RCAS Med") : @"");
    NSString *cTxt = (c == 1) ? MCLoc(@"锁 30 帧", @"Cap 30") : (c == 2 ? MCLoc(@"锁 60 帧", @"Cap 60") : MCLoc(@"不限帧", @"Uncapped"));
    NSString *fTxt = (f == 1) ? (c == 1 ? MCLoc(@"光流2×→60", @"OF 2×→60") : (c == 2 ? MCLoc(@"光流2×→120", @"OF 2×→120") : MCLoc(@"自适应2×", @"Auto 2×"))) : MCLoc(@"插帧关", @"FG Off");
    NSString *hTxt = (h == 1) ? @"NHDR" : (h == 2 ? @"Pumbo" : (h == 3 ? @"BT.2446A" : MCLoc(@"HDR关", @"HDR Off")));
    NSString *hudTxt = self.perfHudSwitch.isOn ? MCLoc(@"HUD开", @"HUD On") : MCLoc(@"HUD关", @"HUD Off");
    self.previewTitleLabel.text = [NSString stringWithFormat:@"%@%@ · %@ · %@ · %@ · %@", uTxt, shTxt, cTxt, fTxt, hTxt, hudTxt];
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

    self.deviceRecTitleLabel.text = [NSString stringWithFormat:MCLoc(@"本机设备画像: %@ · %@", @"Device Profile: %@ · %@"), hw, profLabel];
    self.deviceRecDescLabel.text = [NSString stringWithFormat:
        MCLoc(@"当前输出目标: %@ %ld×%ld @ %ldHz\n推荐组合: 超分 %@ (%ld×%ld) · HDR %@ · %@ · 优先透传原生 MFX-T",
              @"Target: %@ %ld×%ld @ %ldHz\nRecommended: Scale %@ (%ld×%ld) · HDR %@ · %@ · Prefer MFX-T"),
        (tgtExt ? MCLoc(@"外接电视", @"External TV") : MCLoc(@"本机内屏", @"Built-in Screen")), tgtW, tgtH, tgtHz, recName, recW, recH, recHdrName, fgHint];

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
}

- (void)refreshFocusHighlight {
    BOOL hasHW = [[MCGamepadNavigator shared] isHardwareNavigationActive];
    NSArray<UIView *> *rows = (self.activeTab < (NSInteger)self.tabFocusRows.count)
        ? self.tabFocusRows[(NSUInteger)self.activeTab] : @[];
    for (NSInteger t = 0; t < (NSInteger)self.tabFocusRows.count; t++) {
        for (MCGlassSurfaceView *box in self.tabFocusRows[(NSUInteger)t]) {
            [box setBorderColor:[UIColor colorWithWhite:1.0 alpha:0.16] width:0.5];
        }
    }
    for (NSInteger i = 0; i < (NSInteger)rows.count; i++) {
        MCGlassSurfaceView *box = (MCGlassSurfaceView *)rows[(NSUInteger)i];
        BOOL focused = hasHW && (i == self.focusedRow);
        [box setBorderColor:focused ? [self effectiveAccent] : [UIColor colorWithWhite:1.0 alpha:0.16]
                      width:focused ? 2.0 : 0.5];
    }
}

- (void)handleGamepadAction:(MCGamepadAction)action {
    if (action == MCGamepadActionLB) {
        MCHapticSelection();
        [self selectTabIndex:self.activeTab - 1];
        return;
    } else if (action == MCGamepadActionRB) {
        MCHapticSelection();
        [self selectTabIndex:self.activeTab + 1];
        return;
    }
    NSArray<UIView *> *rows = (self.activeTab < (NSInteger)self.tabFocusRows.count)
        ? self.tabFocusRows[(NSUInteger)self.activeTab] : @[];
    NSInteger count = MAX(1, (NSInteger)rows.count);
    if (action == MCGamepadActionUp) {
        self.focusedRow = (self.focusedRow - 1 + count) % count;
        MCHapticSelection();
        [self refreshFocusHighlight];
    } else if (action == MCGamepadActionDown) {
        self.focusedRow = (self.focusedRow + 1) % count;
        MCHapticSelection();
        [self refreshFocusHighlight];
    } else if (action == MCGamepadActionLeft || action == MCGamepadActionRight || action == MCGamepadActionConfirm) {
        NSInteger step = (action == MCGamepadActionLeft) ? -1 : 1;
        if (self.activeTab == 0) {
            if (self.focusedRow == 0) {
                if (action == MCGamepadActionConfirm) {
                    [self applyDeviceRecommendation];
                    return;
                }
                NSInteger np = (NSInteger)self.presetButtons.count;
                NSInteger nextP = (self.selectedPresetIndex + step + np) % np;
                [self applyPresetAtIndex:nextP];
                return;
            } else if (self.focusedRow == 1) {
                NSInteger n = self.upscaleSeg.numberOfSegments;
                self.upscaleSeg.selectedSegmentIndex = (self.upscaleSeg.selectedSegmentIndex + step + n) % n;
            } else if (self.focusedRow == 2) {
                NSInteger n = self.sharpnessSeg.numberOfSegments;
                self.sharpnessSeg.selectedSegmentIndex = (self.sharpnessSeg.selectedSegmentIndex + step + n) % n;
            } else if (self.focusedRow == 3) {
                self.temporalPassthroughSwitch.on = !self.temporalPassthroughSwitch.on;
            }
        } else if (self.activeTab == 1) {
            if (self.focusedRow == 0) {
                NSInteger n = self.autoHdrSeg.numberOfSegments;
                self.autoHdrSeg.selectedSegmentIndex = (self.autoHdrSeg.selectedSegmentIndex + step + n) % n;
            } else if (self.focusedRow == 1) {
                NSInteger n = self.extMirrorSeg.numberOfSegments;
                self.extMirrorSeg.selectedSegmentIndex = (self.extMirrorSeg.selectedSegmentIndex + step + n) % n;
            }
        } else if (self.activeTab == 2) {
            if (self.focusedRow == 0) {
                NSInteger n = self.frameCapSeg.numberOfSegments;
                self.frameCapSeg.selectedSegmentIndex = (self.frameCapSeg.selectedSegmentIndex + step + n) % n;
            } else if (self.focusedRow == 1) {
                NSInteger n = self.frameGenSeg.numberOfSegments;
                self.frameGenSeg.selectedSegmentIndex = (self.frameGenSeg.selectedSegmentIndex + step + n) % n;
            } else if (self.focusedRow == 2) {
                self.perfHudSwitch.on = !self.perfHudSwitch.on;
            } else if (self.focusedRow == 3) {
                NSInteger n = self.vpadLayoutSeg.numberOfSegments;
                self.vpadLayoutSeg.selectedSegmentIndex = (self.vpadLayoutSeg.selectedSegmentIndex + step + n) % n;
            } else if (self.focusedRow == 4) {
                NSInteger n = self.languageSeg.numberOfSegments;
                self.languageSeg.selectedSegmentIndex = (self.languageSeg.selectedSegmentIndex + step + n) % n;
                MCHapticSelection();
                [self languageSegmentChanged:self.languageSeg];
                return;
            }
        }
        MCHapticSelection();
        [self settingsChanged];
    } else if (action == MCGamepadActionBack || action == MCGamepadActionMenu) {
        [self closeModal];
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

- (void)settingsChanged {
    NSArray<NSString *> *uKeys = [self.class upscaleKeys];
    NSArray<NSString *> *sKeys = [self.class sharpnessKeys];
    NSArray<NSString *> *cKeys = [self.class frameCapKeys];
    NSArray<NSString *> *fKeys = [self.class frameGenKeys];
    NSArray<NSString *> *hKeys = [self.class autoHdrKeys];
    NSArray<NSString *> *mKeys = [self.class extMirrorKeys];
    NSArray<NSString *> *vKeys = [self.class vpadKeys];
    NSInteger ui = MAX(0, MIN((NSInteger)uKeys.count - 1, self.upscaleSeg.selectedSegmentIndex));
    NSInteger si = MAX(0, MIN((NSInteger)sKeys.count - 1, self.sharpnessSeg.selectedSegmentIndex));
    NSInteger ci = MAX(0, MIN((NSInteger)cKeys.count - 1, self.frameCapSeg.selectedSegmentIndex));
    NSInteger fi = MAX(0, MIN((NSInteger)fKeys.count - 1, self.frameGenSeg.selectedSegmentIndex));
    NSInteger hi = MAX(0, MIN((NSInteger)hKeys.count - 1, self.autoHdrSeg.selectedSegmentIndex));
    NSInteger mi = MAX(0, MIN((NSInteger)mKeys.count - 1, self.extMirrorSeg.selectedSegmentIndex));
    NSInteger vi = MAX(0, MIN((NSInteger)vKeys.count - 1, self.vpadLayoutSeg.selectedSegmentIndex));
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setObject:uKeys[(NSUInteger)ui] forKey:@"MCUpscaleMode"];
    [ud setObject:sKeys[(NSUInteger)si] forKey:@"MCSharpnessMode"];
    [ud setBool:self.temporalPassthroughSwitch.isOn forKey:@"MCNativeMetalFXPassthrough"];
    [ud setObject:cKeys[(NSUInteger)ci] forKey:@"MCFrameCap"];
    [ud setObject:fKeys[(NSUInteger)fi] forKey:@"MCFrameGenMode"];
    [ud setObject:hKeys[(NSUInteger)hi] forKey:@"MCAutoHDRMode"];
    [ud setObject:mKeys[(NSUInteger)mi] forKey:@"MCExternalMirrorMode"];
    [ud synchronize];
    ShimVirtualPadSetLayout(vKeys[(NSUInteger)vi]);
    ShimEnhancerReloadSettings();
    ShimPerfHUDSetEnabled(self.perfHudSwitch.isOn);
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

- (void)closeModal {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end
