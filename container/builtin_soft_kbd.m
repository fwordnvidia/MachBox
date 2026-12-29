// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "builtin_soft_kbd.h"
#import "builtin_soft_kbd_core.h"
#import "diag_ring.h"
#import "mc_i18n.h"

#import <QuartzCore/QuartzCore.h>

NSString *const MCBuiltinKeyboardSetVisibleNotification = @"MCBuiltinKeyboardSetVisibleNotification";
NSString *const MCGameKeyboardTextInjectNotification = @"MCGameKeyboardTextInjectNotification";
NSString *const MCGameKeyboardKeyVKNotification = @"MCGameKeyboardKeyVKNotification";
NSString *const MCGameKeyboardForceSystemNotification = @"MCGameKeyboardForceSystemNotification";
NSString *const MCGameKeyboardCJKPromptNotification = @"MCGameKeyboardCJKPromptNotification";

@interface MCSoftKeyButton : UIButton
@property (nonatomic, copy) NSString *keyId;
@property (nonatomic, copy) NSString *normalTitle;
@property (nonatomic, copy, nullable) NSString *shiftedTitle;
@property (nonatomic, assign) BOOL isAccentKey;
@end

@implementation MCSoftKeyButton
@end

@interface MCBuiltinFloatingKeyboardView ()
@property (nonatomic, assign, readwrite) BOOL shiftActive;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) NSMutableArray<MCSoftKeyButton *> *keyButtons;
@property (nonatomic, strong) MCSoftKeyButton *shiftButton;
@property (nonatomic, strong) UIImpactFeedbackGenerator *haptic;
@end

@implementation MCBuiltinFloatingKeyboardView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _keyButtons = [NSMutableArray array];
        _haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [self buildUI];
    }
    return self;
}

- (void)applyStyleToKeyButton:(MCSoftKeyButton *)btn
                        title:(NSString *)title
                   background:(UIColor *)bg
                   foreground:(UIColor *)fg {
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = title;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(2, 1.5, 2, 1.5);
    cfg.titleLineBreakMode = NSLineBreakByClipping;
    cfg.baseForegroundColor = fg;
    cfg.background.backgroundColor = bg;
    cfg.background.cornerRadius = 6.0;
    cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *inAttr) {
        NSMutableDictionary *d = [inAttr mutableCopy];
        d[NSFontAttributeName] = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
        return d;
    };
    btn.configuration = cfg;
    btn.titleLabel.numberOfLines = 1;
    btn.titleLabel.adjustsFontSizeToFitWidth = YES;
    btn.titleLabel.minimumScaleFactor = 0.65;
    btn.titleLabel.lineBreakMode = NSLineBreakByClipping;
}

- (MCSoftKeyButton *)makeKeyButtonWithId:(NSString *)keyId
                                  normal:(NSString *)normal
                                 shifted:(nullable NSString *)shifted
                                  accent:(BOOL)accent {
    MCSoftKeyButton *b = [MCSoftKeyButton buttonWithType:UIButtonTypeSystem];
    b.keyId = keyId;
    b.normalTitle = normal;
    b.shiftedTitle = shifted;
    b.isAccentKey = accent;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b.heightAnchor constraintEqualToConstant:30].active = YES;
    UIColor *bg = accent
        ? [UIColor colorWithRed:0.16 green:0.32 blue:0.46 alpha:0.95]
        : [UIColor colorWithWhite:1.0 alpha:0.14];
    [self applyStyleToKeyButton:b title:normal background:bg foreground:UIColor.whiteColor];
    [b addTarget:self action:@selector(onTapKeyButton:) forControlEvents:UIControlEventTouchUpInside];
    [self.keyButtons addObject:b];
    return b;
}

- (UIButton *)makeHeaderActionButton:(NSString *)title
                              bgColor:(UIColor *)bgColor
                             selector:(SEL)sel {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = title;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(3, 7, 3, 7);
    cfg.titleLineBreakMode = NSLineBreakByClipping;
    cfg.baseForegroundColor = UIColor.whiteColor;
    cfg.background.backgroundColor = bgColor;
    cfg.background.cornerRadius = 7.0;
    cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *inAttr) {
        NSMutableDictionary *d = [inAttr mutableCopy];
        d[NSFontAttributeName] = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
        return d;
    };
    btn.configuration = cfg;
    btn.titleLabel.numberOfLines = 1;
    btn.titleLabel.adjustsFontSizeToFitWidth = YES;
    btn.titleLabel.minimumScaleFactor = 0.65;
    btn.titleLabel.lineBreakMode = NSLineBreakByClipping;
    [btn setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [btn addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)buildUI {
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.13 alpha:0.92];
    self.layer.cornerRadius = 14.0;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.borderWidth = 1.0;
    self.layer.borderColor = [UIColor colorWithRed:0.35 green:0.85 blue:1.0 alpha:0.42].CGColor;
    self.layer.shadowColor = UIColor.blackColor.CGColor;
    self.layer.shadowOpacity = 0.45f;
    self.layer.shadowRadius = 12.0f;
    self.layer.shadowOffset = CGSizeMake(0, 6);

    UIStackView *outer = [UIStackView new];
    outer.translatesAutoresizingMaskIntoConstraints = NO;
    outer.axis = UILayoutConstraintAxisVertical;
    outer.spacing = 4.0;
    outer.distribution = UIStackViewDistributionFill;
    [self addSubview:outer];

    [NSLayoutConstraint activateConstraints:@[
        [outer.topAnchor constraintEqualToAnchor:self.topAnchor constant:7],
        [outer.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-7],
        [outer.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:8],
        [outer.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-8],
    ]];

    // Draggable header bar
    UIView *hdr = [UIView new];
    hdr.translatesAutoresizingMaskIntoConstraints = NO;
    [hdr.heightAnchor constraintEqualToConstant:26].active = YES;
    UIPanGestureRecognizer *drag = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPanKeyboard:)];
    drag.cancelsTouchesInView = NO;
    drag.delaysTouchesBegan = NO;
    [hdr addGestureRecognizer:drag];

    UIStackView *hdrRow = [UIStackView new];
    hdrRow.translatesAutoresizingMaskIntoConstraints = NO;
    hdrRow.axis = UILayoutConstraintAxisHorizontal;
    hdrRow.spacing = 6.0;
    hdrRow.alignment = UIStackViewAlignmentCenter;
    [hdr addSubview:hdrRow];
    [NSLayoutConstraint activateConstraints:@[
        [hdrRow.topAnchor constraintEqualToAnchor:hdr.topAnchor],
        [hdrRow.bottomAnchor constraintEqualToAnchor:hdr.bottomAnchor],
        [hdrRow.leadingAnchor constraintEqualToAnchor:hdr.leadingAnchor],
        [hdrRow.trailingAnchor constraintEqualToAnchor:hdr.trailingAnchor],
    ]];

    UILabel *titleLbl = [UILabel new];
    titleLbl.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
    titleLbl.textColor = [UIColor colorWithWhite:0.92 alpha:0.95];
    titleLbl.text = MCLoc(@"⌨️ 键盘 · 拖动", @"⌨️ Kbd · Drag");
    titleLbl.adjustsFontSizeToFitWidth = YES;
    titleLbl.minimumScaleFactor = 0.75;
    [titleLbl setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh forAxis:UILayoutConstraintAxisHorizontal];
    self.titleLabel = titleLbl;

    UIButton *cjkBtn = [self makeHeaderActionButton:MCLoc(@"中文输入", @"CJK")
                                            bgColor:[UIColor colorWithRed:0.12 green:0.52 blue:0.46 alpha:0.96]
                                           selector:@selector(onTapCJKInput)];
    UIButton *pasteBtn = [self makeHeaderActionButton:MCLoc(@"粘贴剪贴板", @"Paste")
                                              bgColor:[UIColor colorWithRed:0.14 green:0.42 blue:0.56 alpha:0.95]
                                             selector:@selector(onTapPaste)];
    UIButton *sysBtn = [self makeHeaderActionButton:MCLoc(@"系统键盘", @"System Kbd")
                                            bgColor:[UIColor colorWithWhite:1.0 alpha:0.16]
                                           selector:@selector(onTapSystemKeyboard)];
    UIButton *hideBtn = [self makeHeaderActionButton:MCLoc(@"收起", @"Hide")
                                             bgColor:[UIColor colorWithRed:0.65 green:0.22 blue:0.24 alpha:0.92]
                                            selector:@selector(onTapHide)];

    [hdrRow addArrangedSubview:titleLbl];
    [hdrRow addArrangedSubview:[UIView new]];
    [hdrRow addArrangedSubview:cjkBtn];
    [hdrRow addArrangedSubview:pasteBtn];
    [hdrRow addArrangedSubview:sysBtn];
    [hdrRow addArrangedSubview:hideBtn];
    [outer addArrangedSubview:hdr];

    // Row 1: ESC (1.45x), 1..0 (1.0x), Backspace (1.45x)
    UIStackView *r1 = [UIStackView new];
    r1.axis = UILayoutConstraintAxisHorizontal;
    r1.spacing = 3.0;
    r1.distribution = UIStackViewDistributionFill;
    MCSoftKeyButton *escBtn = [self makeKeyButtonWithId:@"esc" normal:@"ESC" shifted:nil accent:YES];
    [r1 addArrangedSubview:escBtn];
    NSArray<NSString *> *digits = @[@"1", @"2", @"3", @"4", @"5", @"6", @"7", @"8", @"9", @"0"];
    NSArray<NSString *> *digitsSh = @[@"!", @"@", @"#", @"$", @"%", @"^", @"&", @"*", @"(", @")"];
    MCSoftKeyButton *refDigit = nil;
    for (NSUInteger i = 0; i < digits.count; i++) {
        MCSoftKeyButton *db = [self makeKeyButtonWithId:digits[i] normal:digits[i] shifted:digitsSh[i] accent:NO];
        [r1 addArrangedSubview:db];
        if (!refDigit) {
            refDigit = db;
        } else {
            [db.widthAnchor constraintEqualToAnchor:refDigit.widthAnchor].active = YES;
        }
    }
    MCSoftKeyButton *bkspBtn = [self makeKeyButtonWithId:@"bksp" normal:@"⌫" shifted:nil accent:YES];
    [r1 addArrangedSubview:bkspBtn];
    [escBtn.widthAnchor constraintEqualToAnchor:refDigit.widthAnchor multiplier:1.45].active = YES;
    [bkspBtn.widthAnchor constraintEqualToAnchor:refDigit.widthAnchor multiplier:1.45].active = YES;
    [outer addArrangedSubview:r1];

    // Row 2: Tab (1.45x), q..p (1.0x)
    UIStackView *r2 = [UIStackView new];
    r2.axis = UILayoutConstraintAxisHorizontal;
    r2.spacing = 3.0;
    r2.distribution = UIStackViewDistributionFill;
    MCSoftKeyButton *tabBtn = [self makeKeyButtonWithId:@"tab" normal:@"Tab" shifted:nil accent:YES];
    [r2 addArrangedSubview:tabBtn];
    MCSoftKeyButton *refQ = nil;
    for (NSString *k in @[@"q", @"w", @"e", @"r", @"t", @"y", @"u", @"i", @"o", @"p"]) {
        MCSoftKeyButton *qb = [self makeKeyButtonWithId:k normal:k shifted:k.uppercaseString accent:NO];
        [r2 addArrangedSubview:qb];
        if (!refQ) {
            refQ = qb;
        } else {
            [qb.widthAnchor constraintEqualToAnchor:refQ.widthAnchor].active = YES;
        }
    }
    [tabBtn.widthAnchor constraintEqualToAnchor:refQ.widthAnchor multiplier:1.45].active = YES;
    [outer addArrangedSubview:r2];

    // Row 3: Shift (1.45x), a..l (1.0x), Enter (1.55x)
    UIStackView *r3 = [UIStackView new];
    r3.axis = UILayoutConstraintAxisHorizontal;
    r3.spacing = 3.0;
    r3.distribution = UIStackViewDistributionFill;
    MCSoftKeyButton *shiftBtn = [self makeKeyButtonWithId:@"shift" normal:@"⇧" shifted:@"⇧" accent:YES];
    self.shiftButton = shiftBtn;
    [r3 addArrangedSubview:shiftBtn];
    MCSoftKeyButton *refA = nil;
    for (NSString *k in @[@"a", @"s", @"d", @"f", @"g", @"h", @"j", @"k", @"l"]) {
        MCSoftKeyButton *ab = [self makeKeyButtonWithId:k normal:k shifted:k.uppercaseString accent:NO];
        [r3 addArrangedSubview:ab];
        if (!refA) {
            refA = ab;
        } else {
            [ab.widthAnchor constraintEqualToAnchor:refA.widthAnchor].active = YES;
        }
    }
    MCSoftKeyButton *enterBtn = [self makeKeyButtonWithId:@"enter" normal:@"⏎" shifted:nil accent:YES];
    [r3 addArrangedSubview:enterBtn];
    [shiftBtn.widthAnchor constraintEqualToAnchor:refA.widthAnchor multiplier:1.45].active = YES;
    [enterBtn.widthAnchor constraintEqualToAnchor:refA.widthAnchor multiplier:1.55].active = YES;
    [outer addArrangedSubview:r3];

    // Row 4: z..m, -, /, arrows
    UIStackView *r4 = [self makeKeyRow];
    for (NSString *k in @[@"z", @"x", @"c", @"v", @"b", @"n", @"m"]) {
        [r4 addArrangedSubview:[self makeKeyButtonWithId:k normal:k shifted:k.uppercaseString accent:NO]];
    }
    [r4 addArrangedSubview:[self makeKeyButtonWithId:@"-" normal:@"-" shifted:@"_" accent:NO]];
    [r4 addArrangedSubview:[self makeKeyButtonWithId:@"/" normal:@"/" shifted:@"?" accent:NO]];
    [r4 addArrangedSubview:[self makeKeyButtonWithId:@"left" normal:@"←" shifted:nil accent:YES]];
    [r4 addArrangedSubview:[self makeKeyButtonWithId:@"up" normal:@"↑" shifted:nil accent:YES]];
    [r4 addArrangedSubview:[self makeKeyButtonWithId:@"down" normal:@"↓" shifted:nil accent:YES]];
    [r4 addArrangedSubview:[self makeKeyButtonWithId:@"right" normal:@"→" shifted:nil accent:YES]];
    [outer addArrangedSubview:r4];

    // Row 5: , . Space = [ ]
    UIStackView *r5 = [UIStackView new];
    r5.axis = UILayoutConstraintAxisHorizontal;
    r5.spacing = 4.0;
    r5.distribution = UIStackViewDistributionFill;

    MCSoftKeyButton *commaBtn = [self makeKeyButtonWithId:@"," normal:@"," shifted:@"<" accent:NO];
    MCSoftKeyButton *dotBtn = [self makeKeyButtonWithId:@"." normal:@"." shifted:@">" accent:NO];
    MCSoftKeyButton *eqBtn = [self makeKeyButtonWithId:@"=" normal:@"=" shifted:@"+" accent:NO];
    MCSoftKeyButton *spaceBtn = [self makeKeyButtonWithId:@"space" normal:MCLoc(@"空格 Space", @"Space") shifted:nil accent:NO];
    MCSoftKeyButton *lbrBtn = [self makeKeyButtonWithId:@"[" normal:@"[" shifted:@"{" accent:NO];
    MCSoftKeyButton *rbrBtn = [self makeKeyButtonWithId:@"]" normal:@"]" shifted:@"}" accent:NO];

    [commaBtn.widthAnchor constraintEqualToConstant:40].active = YES;
    [dotBtn.widthAnchor constraintEqualToConstant:40].active = YES;
    [eqBtn.widthAnchor constraintEqualToConstant:40].active = YES;
    [lbrBtn.widthAnchor constraintEqualToConstant:40].active = YES;
    [rbrBtn.widthAnchor constraintEqualToConstant:40].active = YES;

    [r5 addArrangedSubview:commaBtn];
    [r5 addArrangedSubview:dotBtn];
    [r5 addArrangedSubview:eqBtn];
    [r5 addArrangedSubview:spaceBtn];
    [r5 addArrangedSubview:lbrBtn];
    [r5 addArrangedSubview:rbrBtn];
    [outer addArrangedSubview:r5];
}

- (UIStackView *)makeKeyRow {
    UIStackView *row = [UIStackView new];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 3.0;
    row.distribution = UIStackViewDistributionFillEqually;
    return row;
}

- (void)refreshShiftAppearance {
    for (MCSoftKeyButton *btn in self.keyButtons) {
        if ([btn.keyId isEqualToString:@"shift"]) {
            UIColor *bg = self.shiftActive
                ? [UIColor colorWithRed:0.15 green:0.75 blue:0.65 alpha:1.0]
                : [UIColor colorWithRed:0.16 green:0.32 blue:0.46 alpha:0.95];
            UIColor *fg = self.shiftActive ? UIColor.blackColor : UIColor.whiteColor;
            [self applyStyleToKeyButton:btn title:@"⇧" background:bg foreground:fg];
            continue;
        }
        if (btn.shiftedTitle.length) {
            NSString *t = self.shiftActive ? btn.shiftedTitle : btn.normalTitle;
            UIColor *bg = btn.isAccentKey
                ? [UIColor colorWithRed:0.16 green:0.32 blue:0.46 alpha:0.95]
                : [UIColor colorWithWhite:1.0 alpha:0.14];
            [self applyStyleToKeyButton:btn title:t background:bg foreground:UIColor.whiteColor];
        }
    }
}

- (void)emitText:(NSString *)text {
    if (!text.length) return;
    if (self.onCommitText) {
        self.onCommitText(text);
    } else {
        [NSNotificationCenter.defaultCenter postNotificationName:MCGameKeyboardTextInjectNotification
                                                          object:nil
                                                        userInfo:@{@"text": text}];
    }
}

- (void)emitVK:(int32_t)vk {
    if (self.onKeyVK) {
        self.onKeyVK(vk, YES);
        self.onKeyVK(vk, NO);
    } else {
        [NSNotificationCenter.defaultCenter postNotificationName:MCGameKeyboardKeyVKNotification
                                                          object:nil
                                                        userInfo:@{@"vk": @(vk), @"down": @(YES)}];
        [NSNotificationCenter.defaultCenter postNotificationName:MCGameKeyboardKeyVKNotification
                                                          object:nil
                                                        userInfo:@{@"vk": @(vk), @"down": @(NO)}];
    }
}

- (void)onTapKeyButton:(MCSoftKeyButton *)btn {
    [self.haptic impactOccurred];
    if ([btn.keyId isEqualToString:@"shift"]) {
        self.shiftActive = !self.shiftActive;
        [self refreshShiftAppearance];
        return;
    }

    MachBoxSoftKeyAction act;
    if (!machbox_soft_kbd_resolve_key(btn.keyId.UTF8String ?: "", self.shiftActive ? true : false, &act)) {
        return;
    }
    if (act.is_vk) {
        [self emitVK:act.vk];
    } else if (act.utf8[0] != '\0') {
        [self emitText:@(act.utf8)];
        if (self.shiftActive) {
            self.shiftActive = NO;
            [self refreshShiftAppearance];
        }
    }
}

- (void)onTapCJKInput {
    [self.haptic impactOccurred];
    machbox_diag_log(MB_DIAG_INFO, "KBD", "builtin keyboard requested native CJK input prompt");
    if (self.onRequestCJKInput) {
        self.onRequestCJKInput();
    } else {
        [NSNotificationCenter.defaultCenter postNotificationName:MCGameKeyboardCJKPromptNotification object:nil];
    }
}

- (void)onTapPaste {
    [self.haptic impactOccurred];
    NSString *s = UIPasteboard.generalPasteboard.string;
    if (s.length) {
        machbox_diag_log(MB_DIAG_INFO, "KBD", "builtin keyboard pasted %lu chars", (unsigned long)s.length);
        [self emitText:s];
    }
}

- (void)onTapSystemKeyboard {
    [self.haptic impactOccurred];
    machbox_diag_log(MB_DIAG_INFO, "KBD", "builtin keyboard user switched to system keyboard");
    if (self.onRequestSystemKeyboard) {
        self.onRequestSystemKeyboard();
    } else {
        [NSNotificationCenter.defaultCenter postNotificationName:MCGameKeyboardForceSystemNotification object:nil];
    }
}

- (void)onTapHide {
    [self.haptic impactOccurred];
    if (self.onRequestHide) {
        self.onRequestHide();
    } else {
        [NSNotificationCenter.defaultCenter postNotificationName:MCBuiltinKeyboardSetVisibleNotification
                                                          object:nil
                                                        userInfo:@{@"visible": @(NO), @"reason": @"user_hide"}];
    }
}

- (void)clampToSuperviewSafeArea {
    if (!self.superview) return;
    CGRect safe = self.superview.safeAreaLayoutGuide.layoutFrame;
    if (safe.size.width <= 0.0 || safe.size.height <= 0.0) {
        safe = self.superview.bounds;
    }
    CGRect cur = self.frame;
    if (cur.size.width <= 0.0 || cur.size.height <= 0.0) return;

    CGFloat minX = CGRectGetMinX(safe) + 4.0;
    CGFloat maxX = MAX(minX, CGRectGetMaxX(safe) - cur.size.width - 4.0);
    CGFloat minY = CGRectGetMinY(safe) + 4.0;
    CGFloat maxY = MAX(minY, CGRectGetMaxY(safe) - cur.size.height - 4.0);

    CGFloat nextX = MAX(minX, MIN(maxX, cur.origin.x));
    CGFloat nextY = MAX(minY, MIN(maxY, cur.origin.y));
    CGFloat dx = nextX - cur.origin.x;
    CGFloat dy = nextY - cur.origin.y;
    if (fabs(dx) > 0.25 || fabs(dy) > 0.25) {
        self.transform = CGAffineTransformTranslate(self.transform, dx, dy);
    }
}

- (void)onPanKeyboard:(UIPanGestureRecognizer *)gr {
    if (!self.superview) return;
    CGPoint t = [gr translationInView:self.superview];
    [gr setTranslation:CGPointZero inView:self.superview];

    CGRect cur = self.frame;
    CGRect safe = self.superview.safeAreaLayoutGuide.layoutFrame;
    if (safe.size.width <= 0.0 || safe.size.height <= 0.0) {
        safe = self.superview.bounds;
    }
    CGFloat minX = CGRectGetMinX(safe) + 4.0;
    CGFloat maxX = MAX(minX, CGRectGetMaxX(safe) - cur.size.width - 4.0);
    CGFloat minY = CGRectGetMinY(safe) + 4.0;
    CGFloat maxY = MAX(minY, CGRectGetMaxY(safe) - cur.size.height - 4.0);

    CGFloat nextX = MAX(minX, MIN(maxX, cur.origin.x + t.x));
    CGFloat nextY = MAX(minY, MIN(maxY, cur.origin.y + t.y));
    CGFloat dx = nextX - cur.origin.x;
    CGFloat dy = nextY - cur.origin.y;
    self.transform = CGAffineTransformTranslate(self.transform, dx, dy);
}

@end
