// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "unified_hud.h"
#import "cloud_saves.h"
#import "crash_blackbox.h"
#import "include/machbox_core.h"
#import "mc_i18n.h"
#import "shim_loader.h"
#import "thermal_guard.h"
#import "touch_mouse_controller.h"

#import <GameController/GameController.h>
#import <QuartzCore/QuartzCore.h>
#if __has_include(<os/proc.h>)
#import <os/proc.h>
#endif

NSString *const MCUnifiedHUDToggleNotification = @"MCUnifiedHUDToggleNotification";
NSString *const MCGameKeyboardToggleNotification = @"MCGameKeyboardToggleNotification";
NSString *const MCGameKeyboardSetVisibleNotification = @"MCGameKeyboardSetVisibleNotification";

@class MCUnifiedHUDViewController;

@interface MCHudPassthroughWindow : UIWindow
@property (nonatomic, weak, nullable) UIView *pillView;
@property (nonatomic, weak, nullable) UIView *touchPillView;
@property (nonatomic, weak, nullable) UIView *touchStripView;
@property (nonatomic) BOOL hudExpanded;
@end

@implementation MCHudPassthroughWindow
- (BOOL)canBecomeKeyWindow {
    return NO;
}

- (MachBoxOverlayRect)overlayRectForView:(nullable UIView *)v {
    MachBoxOverlayRect r = {0.0f, 0.0f, 0.0f, 0.0f, false};
    if (!v || v.hidden || v.alpha <= 0.01 || !v.userInteractionEnabled) {
        return r;
    }
    CGRect frameInWin = [v convertRect:v.bounds toView:self];
    r.x = (float)frameInWin.origin.x;
    r.y = (float)frameInWin.origin.y;
    r.w = (float)frameInWin.size.width;
    r.h = (float)frameInWin.size.height;
    r.visible = (r.w > 0.0f && r.h > 0.0f);
    return r;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    MachBoxOverlayRect rects[3] = {
        [self overlayRectForView:self.touchStripView],
        [self overlayRectForView:self.touchPillView],
        [self overlayRectForView:self.pillView],
    };
    if (!machbox_hud_passthrough_should_intercept(self.hudExpanded ? true : false,
                                                  (float)point.x,
                                                  (float)point.y,
                                                  rects,
                                                  3)) {
        return nil;
    }
    UIView *hit = [super hitTest:point withEvent:event];
    if (self.hudExpanded) return hit;
    if (self.touchStripView && !self.touchStripView.hidden && hit &&
        ([hit isEqual:self.touchStripView] || [hit isDescendantOfView:self.touchStripView])) {
        return hit;
    }
    if (self.touchPillView && !self.touchPillView.hidden && hit &&
        ([hit isEqual:self.touchPillView] || [hit isDescendantOfView:self.touchPillView])) {
        return hit;
    }
    if (self.pillView && !self.pillView.hidden && hit &&
        ([hit isEqual:self.pillView] || [hit isDescendantOfView:self.pillView])) {
        return hit;
    }
    return nil;
}
@end

@interface MCUnifiedHUDViewController : UIViewController
@property (nonatomic) MachBoxEngineKind engineKind;
@property (nonatomic, copy) NSString *gameId;
@property (nonatomic, copy) NSString *gameTitle;
@property (nonatomic, copy) NSString *workingDir;
@property (nonatomic, copy) NSString *modeStr;
@property (nonatomic, copy) void (^onVisibilityChanged)(BOOL expanded);

@property (nonatomic, strong) UIButton *pillButton;
@property (nonatomic, strong) UIView *touchCapsuleView;
@property (nonatomic, strong) UIButton *touchPillButton;
@property (nonatomic, strong) UIButton *touchKbdButton;
@property (nonatomic, strong) UIView *touchStripView;
@property (nonatomic, strong) NSArray<UIButton *> *touchStripButtons;
@property (nonatomic, strong) NSLayoutConstraint *touchPillCenterXConstraint;
@property (nonatomic, strong) NSLayoutConstraint *touchPillTopConstraint;
@property (nonatomic, strong) NSTimer *touchPillIdleTimer;
@property (nonatomic) BOOL touchStripExpanded;
@property (nonatomic, strong) UIView *backdropView;
@property (nonatomic, strong) UIView *panelView;
@property (nonatomic, strong) UIScrollView *panelScrollView;
@property (nonatomic, strong) UILabel *metricsLabel;
@property (nonatomic, strong) UILabel *thermalBadge;
@property (nonatomic, strong) UISegmentedControl *touchMouseSeg;
@property (nonatomic, strong) UIButton *hudTopKbdBtn;
@property (nonatomic, strong) UILabel *touchMouseHintLabel;
@property (nonatomic, strong) UISwitch *showTouchPillSwitch;
@property (nonatomic, strong) UISwitch *crosshairSwitch;
@property (nonatomic, strong) UISegmentedControl *fpsSeg;
@property (nonatomic, strong) UISwitch *thermalSwitch;
@property (nonatomic, strong) UISwitch *hdrSwitch;
@property (nonatomic, strong) UISegmentedControl *rcasSeg;
@property (nonatomic, strong) UISwitch *hapticsSwitch;
@property (nonatomic, strong) UIButton *keyboardPanelBtn;
@property (nonatomic, strong) UIButton *snapshotBtn;
@property (nonatomic, strong) UIButton *exitBtn;
@property (nonatomic, strong) UILabel *toastLabel;
@property (nonatomic, strong) NSTimer *perfTimer;
@property (nonatomic) NSInteger focusRow;
@property (nonatomic, strong) NSArray<UIView *> *focusableRows;
@property (nonatomic) BOOL expanded;
@end

@implementation MCUnifiedHUDViewController

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_touchPillIdleTimer invalidate];
    _touchPillIdleTimer = nil;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onTouchMouseModeChangedNotification:)
                                               name:MCTouchMouseModeDidChangeNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onTouchCrosshairNotification:)
                                               name:MCTouchMouseCrosshairNotification
                                             object:nil];

    // Subtle top-right capsule pill for touch trigger when controller absent
    UIButton *pill = [UIButton buttonWithType:UIButtonTypeSystem];
    pill.translatesAutoresizingMaskIntoConstraints = NO;
    pill.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.12 alpha:0.65];
    pill.layer.cornerRadius = 14;
    pill.layer.borderWidth = 1.0;
    pill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    pill.titleLabel.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightBold];
    [pill setTitle:@"HUD" forState:UIControlStateNormal];
    [pill setTitleColor:[UIColor colorWithWhite:0.95 alpha:0.9] forState:UIControlStateNormal];
    [pill addTarget:self action:@selector(toggleExpanded) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:pill];
    self.pillButton = pill;

    // Top floating quick capsule [ 👆 点哪点哪 ▾ | ⌨️ ] (draggable, 3s idle fade to 0.22)
    UIView *capsule = [UIView new];
    capsule.translatesAutoresizingMaskIntoConstraints = NO;
    capsule.backgroundColor = [UIColor colorWithRed:0.06 green:0.10 blue:0.16 alpha:0.84];
    capsule.layer.cornerRadius = 15;
    capsule.layer.cornerCurve = kCACornerCurveContinuous;
    capsule.layer.borderWidth = 1.0;
    capsule.layer.borderColor = [UIColor colorWithRed:0.35 green:0.85 blue:1.0 alpha:0.42].CGColor;
    UIPanGestureRecognizer *pillPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPanTouchPill:)];
    [capsule addGestureRecognizer:pillPan];
    [self.view addSubview:capsule];
    self.touchCapsuleView = capsule;

    UIButton *tPill = [UIButton buttonWithType:UIButtonTypeSystem];
    tPill.translatesAutoresizingMaskIntoConstraints = NO;
    if (@available(iOS 15.0, *)) {
        UIButtonConfiguration *tcfg = [UIButtonConfiguration plainButtonConfiguration];
        tcfg.contentInsets = NSDirectionalEdgeInsetsMake(4, 10, 4, 8);
        tcfg.baseForegroundColor = UIColor.whiteColor;
        tPill.configuration = tcfg;
    }
    tPill.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [tPill setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [tPill addTarget:self action:@selector(onTapTouchPill) forControlEvents:UIControlEventTouchUpInside];
    self.touchPillButton = tPill;

    UIView *vSep = [UIView new];
    vSep.translatesAutoresizingMaskIntoConstraints = NO;
    vSep.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.22];

    UIButton *tKbd = [UIButton buttonWithType:UIButtonTypeSystem];
    tKbd.translatesAutoresizingMaskIntoConstraints = NO;
    if (@available(iOS 15.0, *)) {
        UIButtonConfiguration *kcfg = [UIButtonConfiguration plainButtonConfiguration];
        kcfg.contentInsets = NSDirectionalEdgeInsetsMake(4, 7, 4, 9);
        kcfg.baseForegroundColor = UIColor.whiteColor;
        tKbd.configuration = kcfg;
    }
    [tKbd setTitle:@"⌨️" forState:UIControlStateNormal];
    tKbd.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [tKbd addTarget:self action:@selector(onTapKeyboardPill) forControlEvents:UIControlEventTouchUpInside];
    self.touchKbdButton = tKbd;

    [capsule addSubview:tPill];
    [capsule addSubview:vSep];
    [capsule addSubview:tKbd];
    [NSLayoutConstraint activateConstraints:@[
        [tPill.topAnchor constraintEqualToAnchor:capsule.topAnchor],
        [tPill.bottomAnchor constraintEqualToAnchor:capsule.bottomAnchor],
        [tPill.leadingAnchor constraintEqualToAnchor:capsule.leadingAnchor],

        [vSep.leadingAnchor constraintEqualToAnchor:tPill.trailingAnchor],
        [vSep.centerYAnchor constraintEqualToAnchor:capsule.centerYAnchor],
        [vSep.widthAnchor constraintEqualToConstant:1.0],
        [vSep.heightAnchor constraintEqualToConstant:16.0],

        [tKbd.topAnchor constraintEqualToAnchor:capsule.topAnchor],
        [tKbd.bottomAnchor constraintEqualToAnchor:capsule.bottomAnchor],
        [tKbd.leadingAnchor constraintEqualToAnchor:vSep.trailingAnchor],
        [tKbd.trailingAnchor constraintEqualToAnchor:capsule.trailingAnchor],
    ]];

    UIView *strip = [UIView new];
    strip.translatesAutoresizingMaskIntoConstraints = NO;
    strip.backgroundColor = [UIColor colorWithRed:0.07 green:0.09 blue:0.14 alpha:0.94];
    strip.layer.cornerRadius = 14;
    strip.layer.cornerCurve = kCACornerCurveContinuous;
    strip.layer.borderWidth = 1.0;
    strip.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.20].CGColor;
    strip.hidden = YES;
    [self.view addSubview:strip];
    self.touchStripView = strip;

    UIStackView *stripStack = [UIStackView new];
    stripStack.translatesAutoresizingMaskIntoConstraints = NO;
    stripStack.axis = UILayoutConstraintAxisHorizontal;
    stripStack.spacing = 6;
    stripStack.distribution = UIStackViewDistributionFillEqually;
    [strip addSubview:stripStack];
    [NSLayoutConstraint activateConstraints:@[
        [stripStack.topAnchor constraintEqualToAnchor:strip.topAnchor constant:5],
        [stripStack.bottomAnchor constraintEqualToAnchor:strip.bottomAnchor constant:-5],
        [stripStack.leadingAnchor constraintEqualToAnchor:strip.leadingAnchor constant:6],
        [stripStack.trailingAnchor constraintEqualToAnchor:strip.trailingAnchor constant:-6],
    ]];

    NSArray<NSString *> *touchTitles = @[@"点哪点哪", @"拖动光标", @"3D转视角", @"自动"];
    NSMutableArray<UIButton *> *sBtns = [NSMutableArray arrayWithCapacity:4];
    for (NSInteger idx = 0; idx < 4; idx++) {
        UIButton *sb = [UIButton buttonWithType:UIButtonTypeSystem];
        sb.tag = idx;
        sb.layer.cornerRadius = 10;
        if (@available(iOS 15.0, *)) {
            UIButtonConfiguration *bcfg = [UIButtonConfiguration plainButtonConfiguration];
            bcfg.contentInsets = NSDirectionalEdgeInsetsMake(6, 10, 6, 10);
            bcfg.baseForegroundColor = UIColor.whiteColor;
            sb.configuration = bcfg;
        }
        [sb setTitle:touchTitles[(NSUInteger)idx] forState:UIControlStateNormal];
        [sb setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        sb.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        [sb addTarget:self action:@selector(onTapTouchStripOption:) forControlEvents:UIControlEventTouchUpInside];
        [stripStack addArrangedSubview:sb];
        [sBtns addObject:sb];
    }
    self.touchStripButtons = sBtns;

    // 2-finger downward swipe trigger from top edge
    UISwipeGestureRecognizer *swipe = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(onTwoFingerSwipe:)];
    swipe.numberOfTouchesRequired = 2;
    swipe.direction = UISwipeGestureRecognizerDirectionDown;
    [self.view addGestureRecognizer:swipe];

    UIView *backdrop = [UIView new];
    backdrop.translatesAutoresizingMaskIntoConstraints = NO;
    backdrop.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    backdrop.hidden = YES;
    UITapGestureRecognizer *tapBg = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(collapseHUD)];
    [backdrop addGestureRecognizer:tapBg];
    [self.view addSubview:backdrop];
    self.backdropView = backdrop;

    UIView *panel = [UIView new];
    panel.translatesAutoresizingMaskIntoConstraints = NO;
    panel.backgroundColor = [UIColor colorWithRed:0.07 green:0.09 blue:0.14 alpha:0.96];
    panel.layer.cornerRadius = 22;
    panel.layer.cornerCurve = kCACornerCurveContinuous;
    panel.layer.borderWidth = 1.0;
    panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    panel.hidden = YES;
    [self.view addSubview:panel];
    self.panelView = panel;

    UIScrollView *panelScroll = [UIScrollView new];
    panelScroll.translatesAutoresizingMaskIntoConstraints = NO;
    panelScroll.showsVerticalScrollIndicator = YES;
    panelScroll.alwaysBounceVertical = NO;
    [panel addSubview:panelScroll];
    self.panelScrollView = panelScroll;

    UIStackView *rootStack = [UIStackView new];
    rootStack.translatesAutoresizingMaskIntoConstraints = NO;
    rootStack.axis = UILayoutConstraintAxisVertical;
    rootStack.spacing = 10;
    [panelScroll addSubview:rootStack];

    // Header
    UIStackView *hdrRow = [UIStackView new];
    hdrRow.axis = UILayoutConstraintAxisHorizontal;
    hdrRow.spacing = 10;
    hdrRow.alignment = UIStackViewAlignmentCenter;

    UILabel *titleLbl = [UILabel new];
    titleLbl.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBold];
    titleLbl.textColor = UIColor.whiteColor;
    titleLbl.text = [NSString stringWithFormat:@"MachBox HUD · %@", self.gameTitle ?: @"Game"];
    [titleLbl setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *badge = [UILabel new];
    badge.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightBold];
    badge.textAlignment = NSTextAlignmentCenter;
    badge.layer.cornerRadius = 8;
    badge.clipsToBounds = YES;
    [badge.widthAnchor constraintGreaterThanOrEqualToConstant:92].active = YES;
    [badge.heightAnchor constraintEqualToConstant:24].active = YES;
    self.thermalBadge = badge;

    [hdrRow addArrangedSubview:titleLbl];
    [hdrRow addArrangedSubview:badge];
    [rootStack addArrangedSubview:hdrRow];

    UILabel *metLbl = [UILabel new];
    metLbl.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightMedium];
    metLbl.textColor = [UIColor colorWithWhite:0.82 alpha:1.0];
    metLbl.text = @"FPS: -- · Mem: -- MB";
    self.metricsLabel = metLbl;
    [rootStack addArrangedSubview:metLbl];

    // Row 1 (Top Priority): 触屏鼠标 + 弹出键盘快捷按钮 + 4 档开关 + 一句话提示 + 胶囊/准星调试开关
    UIStackView *touchHdr = [UIStackView new];
    touchHdr.axis = UILayoutConstraintAxisHorizontal;
    touchHdr.spacing = 10;
    touchHdr.alignment = UIStackViewAlignmentCenter;
    UILabel *touchTitleLbl = [UILabel new];
    touchTitleLbl.text = @"触屏鼠标";
    touchTitleLbl.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    touchTitleLbl.textColor = [UIColor colorWithWhite:0.95 alpha:1.0];
    UIButton *topKbdBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    topKbdBtn.backgroundColor = [UIColor colorWithRed:0.14 green:0.30 blue:0.46 alpha:1.0];
    topKbdBtn.layer.cornerRadius = 8;
    if (@available(iOS 15.0, *)) {
        UIButtonConfiguration *tkcfg = [UIButtonConfiguration plainButtonConfiguration];
        tkcfg.contentInsets = NSDirectionalEdgeInsetsMake(4, 10, 4, 10);
        tkcfg.baseForegroundColor = UIColor.whiteColor;
        topKbdBtn.configuration = tkcfg;
    }
    [topKbdBtn setTitle:@"⌨️ 弹出键盘" forState:UIControlStateNormal];
    topKbdBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [topKbdBtn addTarget:self action:@selector(onTapKeyboardFromPanel) forControlEvents:UIControlEventTouchUpInside];
    self.hudTopKbdBtn = topKbdBtn;
    [touchHdr addArrangedSubview:touchTitleLbl];
    [touchHdr addArrangedSubview:[UIView new]];
    [touchHdr addArrangedSubview:topKbdBtn];
    [rootStack addArrangedSubview:touchHdr];

    UISegmentedControl *touchSeg = [[UISegmentedControl alloc] initWithItems:@[@"点哪点哪", @"拖动光标", @"3D转视角", @"自动"]];
    [touchSeg setTitleTextAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold]}
                            forState:UIControlStateNormal];
    self.touchMouseSeg = touchSeg;
    [touchSeg addTarget:self action:@selector(onTouchMouseSegChanged:) forControlEvents:UIControlEventValueChanged];
    [rootStack addArrangedSubview:touchSeg];

    UILabel *touchHintLbl = [UILabel new];
    touchHintLbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    touchHintLbl.textColor = [UIColor colorWithRed:0.65 green:0.86 blue:0.95 alpha:0.95];
    touchHintLbl.numberOfLines = 0;
    touchHintLbl.text = [MCTouchMouseController hintForMode:MB_TOUCH_MOUSE_DIRECT_TAP];
    self.touchMouseHintLabel = touchHintLbl;
    [rootStack addArrangedSubview:touchHintLbl];

    UISwitch *showPillSw = [UISwitch new];
    self.showTouchPillSwitch = showPillSw;
    [showPillSw addTarget:self action:@selector(onShowTouchPillChanged:) forControlEvents:UIControlEventValueChanged];
    [rootStack addArrangedSubview:[self rowLabeled:@"显示顶部触屏快捷胶囊" control:showPillSw]];

    UISwitch *crosshairSw = [UISwitch new];
    self.crosshairSwitch = crosshairSw;
    [crosshairSw addTarget:self action:@selector(onCrosshairChanged:) forControlEvents:UIControlEventValueChanged];
    [rootStack addArrangedSubview:[self rowLabeled:@"显示触点准星" control:crosshairSw]];

    // Row 2: FPS cap
    UISegmentedControl *fpsSeg = [[UISegmentedControl alloc] initWithItems:@[@"30 Hz", @"60 Hz", @"80 Hz", @"120 Hz"]];
    self.fpsSeg = fpsSeg;
    [fpsSeg addTarget:self action:@selector(onFpsSegChanged:) forControlEvents:UIControlEventValueChanged];
    [rootStack addArrangedSubview:[self rowLabeled:MCLoc(@"帧率上限", @"FPS Cap") control:fpsSeg]];

    // Row 1: Thermal guard
    UISwitch *thSw = [UISwitch new];
    self.thermalSwitch = thSw;
    [thSw addTarget:self action:@selector(onThermalSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    [rootStack addArrangedSubview:[self rowLabeled:MCLoc(@"过热自动降帧护栏", @"Thermal LTPO Guard") control:thSw]];

    // Row 2 & 3: Auto HDR + RCAS (disabled in x86 Madeira mode)
    BOOL isX86 = (self.engineKind == MB_ENGINE_X86_MADEIRA);
    UISwitch *hdrSw = [UISwitch new];
    hdrSw.enabled = !isX86;
    self.hdrSwitch = hdrSw;
    [hdrSw addTarget:self action:@selector(onHdrSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    NSString *hdrTitle = isX86
        ? MCLoc(@"10-bit Auto HDR (x86 由 DXMT 接管)", @"Auto HDR (DXMT Owned)")
        : MCLoc(@"10-bit PQ Auto HDR", @"10-bit PQ Auto HDR");
    [rootStack addArrangedSubview:[self rowLabeled:hdrTitle control:hdrSw]];

    UISegmentedControl *rcasSeg = [[UISegmentedControl alloc] initWithItems:@[@"Off", @"Med", @"High"]];
    rcasSeg.enabled = !isX86;
    self.rcasSeg = rcasSeg;
    [rcasSeg addTarget:self action:@selector(onRcasChanged:) forControlEvents:UIControlEventValueChanged];
    NSString *rcasTitle = isX86
        ? MCLoc(@"RCAS 锐化 (x86 由 DXMT 接管)", @"RCAS (DXMT Owned)")
        : MCLoc(@"RCAS 锐化强度", @"RCAS Sharpness");
    [rootStack addArrangedSubview:[self rowLabeled:rcasTitle control:rcasSeg]];

    // Row 4: Adaptive audio haptics
    UISwitch *hapSw = [UISwitch new];
    self.hapticsSwitch = hapSw;
    [hapSw addTarget:self action:@selector(onHapticsChanged:) forControlEvents:UIControlEventValueChanged];
    [rootStack addArrangedSubview:[self rowLabeled:MCLoc(@"低频自适应音频触感", @"Adaptive Audio Haptics") control:hapSw]];

    // Row 5: On-screen keyboard toggle
    UIButton *kbdPanelBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    kbdPanelBtn.backgroundColor = [UIColor colorWithRed:0.16 green:0.22 blue:0.32 alpha:1.0];
    kbdPanelBtn.layer.cornerRadius = 12;
    [kbdPanelBtn.heightAnchor constraintEqualToConstant:38].active = YES;
    [kbdPanelBtn setTitle:MCLoc(@"弹出 / 收起 iPhone 键盘", @"Toggle iPhone Keyboard") forState:UIControlStateNormal];
    [kbdPanelBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    kbdPanelBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    [kbdPanelBtn addTarget:self action:@selector(onTapKeyboardFromPanel) forControlEvents:UIControlEventTouchUpInside];
    self.keyboardPanelBtn = kbdPanelBtn;
    [rootStack addArrangedSubview:kbdPanelBtn];

    // Row 6: Save Vault quick snapshot + Clean Exit
    UIStackView *btnRow = [UIStackView new];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.spacing = 10;
    btnRow.distribution = UIStackViewDistributionFillEqually;

    UIButton *snapBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    snapBtn.backgroundColor = [UIColor colorWithRed:0.14 green:0.32 blue:0.56 alpha:1.0];
    snapBtn.layer.cornerRadius = 12;
    [snapBtn.heightAnchor constraintEqualToConstant:42].active = YES;
    [snapBtn setTitle:MCLoc(@"立即备份存档快照", @"Quick Save Snapshot") forState:UIControlStateNormal];
    [snapBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    snapBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    [snapBtn addTarget:self action:@selector(onTapSnapshot) forControlEvents:UIControlEventTouchUpInside];
    self.snapshotBtn = snapBtn;

    UIButton *exitBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    exitBtn.backgroundColor = [UIColor colorWithRed:0.56 green:0.16 blue:0.18 alpha:1.0];
    exitBtn.layer.cornerRadius = 12;
    [exitBtn.heightAnchor constraintEqualToConstant:42].active = YES;
    [exitBtn setTitle:MCLoc(@"安全退回游戏库", @"Clean Exit to Library") forState:UIControlStateNormal];
    [exitBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    exitBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    [exitBtn addTarget:self action:@selector(onTapCleanExit) forControlEvents:UIControlEventTouchUpInside];
    self.exitBtn = exitBtn;

    [btnRow addArrangedSubview:snapBtn];
    [btnRow addArrangedSubview:exitBtn];
    [rootStack addArrangedSubview:btnRow];

    self.focusableRows = @[touchSeg, topKbdBtn, showPillSw, crosshairSw, fpsSeg, thSw, hdrSw, rcasSeg, hapSw, kbdPanelBtn, snapBtn, exitBtn];

    UILabel *toast = [UILabel new];
    toast.translatesAutoresizingMaskIntoConstraints = NO;
    toast.backgroundColor = [UIColor colorWithRed:0.10 green:0.45 blue:0.26 alpha:0.95];
    toast.textColor = UIColor.whiteColor;
    toast.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    toast.textAlignment = NSTextAlignmentCenter;
    toast.layer.cornerRadius = 14;
    toast.clipsToBounds = YES;
    toast.hidden = YES;
    [self.view addSubview:toast];
    self.toastLabel = toast;

    self.touchPillCenterXConstraint = [capsule.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor constant:24];
    self.touchPillTopConstraint = [capsule.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8];
    NSLayoutConstraint *panelHeightFit = [panel.heightAnchor constraintEqualToAnchor:panelScroll.contentLayoutGuide.heightAnchor constant:32];
    panelHeightFit.priority = UILayoutPriorityDefaultHigh;

    [NSLayoutConstraint activateConstraints:@[
        [pill.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
        [pill.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-14],
        [pill.widthAnchor constraintGreaterThanOrEqualToConstant:68],
        [pill.heightAnchor constraintEqualToConstant:28],

        self.touchPillCenterXConstraint,
        self.touchPillTopConstraint,
        [capsule.heightAnchor constraintEqualToConstant:30],

        [strip.topAnchor constraintEqualToAnchor:capsule.bottomAnchor constant:6],
        [strip.centerXAnchor constraintEqualToAnchor:capsule.centerXAnchor],

        [backdrop.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [backdrop.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [backdrop.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [backdrop.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [panel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [panel.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [panel.widthAnchor constraintLessThanOrEqualToConstant:520],
        [panel.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:16],
        [panel.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-16],
        [panel.heightAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.heightAnchor constant:-20],
        panelHeightFit,

        [panelScroll.topAnchor constraintEqualToAnchor:panel.topAnchor constant:16],
        [panelScroll.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor constant:-16],
        [panelScroll.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:16],
        [panelScroll.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-16],

        [rootStack.topAnchor constraintEqualToAnchor:panelScroll.contentLayoutGuide.topAnchor],
        [rootStack.bottomAnchor constraintEqualToAnchor:panelScroll.contentLayoutGuide.bottomAnchor],
        [rootStack.leadingAnchor constraintEqualToAnchor:panelScroll.contentLayoutGuide.leadingAnchor],
        [rootStack.trailingAnchor constraintEqualToAnchor:panelScroll.contentLayoutGuide.trailingAnchor],
        [rootStack.widthAnchor constraintEqualToAnchor:panelScroll.frameLayoutGuide.widthAnchor],

        [toast.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12],
        [toast.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [toast.widthAnchor constraintGreaterThanOrEqualToConstant:220],
        [toast.heightAnchor constraintEqualToConstant:34],
    ]];

    [self reloadControlsFromState];
    [self refreshTouchMouseControls];
    [self scheduleTouchPillIdleFade];
}

- (UIView *)rowLabeled:(NSString *)title control:(UIView *)ctrl {
    UIStackView *row = [UIStackView new];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 12;
    row.alignment = UIStackViewAlignmentCenter;
    UILabel *lbl = [UILabel new];
    lbl.text = title;
    lbl.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    lbl.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    [lbl setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [row addArrangedSubview:lbl];
    [row addArrangedSubview:ctrl];
    return row;
}

- (void)reloadControlsFromState {
    [self refreshTouchMouseControls];
    uint32_t cap = MCThermalGuard.shared.userTargetFps;
    self.fpsSeg.selectedSegmentIndex = (cap == 30) ? 0 : (cap == 80 ? 2 : (cap == 120 ? 3 : 1));
    self.thermalSwitch.on = MCThermalGuard.shared.guardEnabled;

    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *hdr = ([ud stringForKey:@"MCAutoHDRMode"] ?: @"pumbo").lowercaseString;
    self.hdrSwitch.on = !([hdr isEqualToString:@"off"] || [hdr isEqualToString:@"0"]);

    NSString *sharp = ([ud stringForKey:@"MCSharpnessMode"] ?: @"medium").lowercaseString;
    self.rcasSeg.selectedSegmentIndex = [sharp isEqualToString:@"off"] ? 0 : ([sharp isEqualToString:@"high"] ? 2 : 1);

    NSString *hap = ([ud stringForKey:@"MCHapticsMode"] ?: @"auto").lowercaseString;
    self.hapticsSwitch.on = !([hap isEqualToString:@"off"] || [hap isEqualToString:@"0"]);
    [self refreshLiveMetrics];
}

- (void)refreshTouchMouseControls {
    MachBoxTouchMouseMode mode = [MCTouchMouseController shared].mode;
    NSInteger segIdx = (NSInteger)mode;
    if (segIdx < 0 || segIdx > 3) segIdx = 0;
    if (self.touchMouseSeg.selectedSegmentIndex != segIdx) {
        self.touchMouseSeg.selectedSegmentIndex = segIdx;
    }
    self.touchMouseHintLabel.text = [MCTouchMouseController hintForMode:mode];
    BOOL showPillSetting = [MCTouchMouseController shared].showTouchPill;
    self.showTouchPillSwitch.on = showPillSetting;
    self.crosshairSwitch.on = [MCTouchMouseController shared].showTouchCrosshair;

    NSString *pillTitle = [NSString stringWithFormat:@"👆 %@ ▾", [MCTouchMouseController titleForMode:mode]];
    [self.touchPillButton setTitle:pillTitle forState:UIControlStateNormal];

    BOOL visible = (self.engineKind == MB_ENGINE_X86_MADEIRA) && showPillSetting && !self.expanded;
    self.touchCapsuleView.hidden = !visible;
    if (!visible) {
        self.touchStripExpanded = NO;
        self.touchStripView.hidden = YES;
    }
    for (UIButton *sb in self.touchStripButtons) {
        BOOL active = (sb.tag == segIdx);
        sb.backgroundColor = active
            ? [UIColor colorWithRed:0.12 green:0.50 blue:0.48 alpha:1.0]
            : [UIColor colorWithWhite:1.0 alpha:0.08];
    }
}

- (void)scheduleTouchPillIdleFade {
    [self.touchPillIdleTimer invalidate];
    self.touchPillIdleTimer = nil;
    if (self.touchCapsuleView.hidden || self.touchStripExpanded) {
        self.touchCapsuleView.alpha = 1.0;
        return;
    }
    self.touchCapsuleView.alpha = 1.0;
    __weak typeof(self) weakSelf = self;
    self.touchPillIdleTimer = [NSTimer scheduledTimerWithTimeInterval:3.0 repeats:NO block:^(__unused NSTimer *t) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s.touchCapsuleView.hidden || s.touchStripExpanded) return;
        [UIView animateWithDuration:0.35 animations:^{
            s.touchCapsuleView.alpha = 0.22;
        }];
    }];
}

- (void)onTouchMouseModeChangedNotification:(NSNotification *)n {
    (void)n;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self refreshTouchMouseControls];
    });
}

- (void)onTouchCrosshairNotification:(NSNotification *)n {
    NSDictionary *info = n.userInfo;
    NSValue *tVal = info[@"touchWindowPoint"];
    NSValue *gVal = info[@"targetWindowPoint"];
    if (!tVal || !gVal) return;
    CGPoint touchWinPt = tVal.CGPointValue;
    CGPoint targetWinPt = gVal.CGPointValue;
    dispatch_async(dispatch_get_main_queue(), ^{
        CGPoint tp = [self.view convertPoint:touchWinPt fromView:nil];
        CGPoint gp = [self.view convertPoint:targetWinPt fromView:nil];

        UIView *redDot = [[UIView alloc] initWithFrame:CGRectMake(tp.x - 7.0, tp.y - 7.0, 14.0, 14.0)];
        redDot.layer.cornerRadius = 7.0;
        redDot.layer.borderWidth = 2.0;
        redDot.layer.borderColor = UIColor.systemRedColor.CGColor;
        redDot.backgroundColor = [UIColor colorWithRed:1.0 green:0.2 blue:0.2 alpha:0.25];
        redDot.userInteractionEnabled = NO;
        [self.view addSubview:redDot];

        UIView *greenCross = [[UIView alloc] initWithFrame:CGRectMake(gp.x - 9.0, gp.y - 9.0, 18.0, 18.0)];
        greenCross.userInteractionEnabled = NO;
        UIView *hLine = [[UIView alloc] initWithFrame:CGRectMake(0.0, 8.0, 18.0, 2.0)];
        hLine.backgroundColor = UIColor.systemGreenColor;
        UIView *vLine = [[UIView alloc] initWithFrame:CGRectMake(8.0, 0.0, 2.0, 18.0)];
        vLine.backgroundColor = UIColor.systemGreenColor;
        [greenCross addSubview:hLine];
        [greenCross addSubview:vLine];
        [self.view addSubview:greenCross];

        [UIView animateWithDuration:0.60 animations:^{
            redDot.alpha = 0.0;
            greenCross.alpha = 0.0;
        } completion:^(__unused BOOL finished) {
            [redDot removeFromSuperview];
            [greenCross removeFromSuperview];
        }];
    });
}

- (void)onTapTouchPill {
    self.touchStripExpanded = !self.touchStripExpanded;
    self.touchStripView.hidden = !self.touchStripExpanded;
    [self scheduleTouchPillIdleFade];
}

- (void)onPanTouchPill:(UIPanGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateBegan) {
        [self.touchPillIdleTimer invalidate];
        self.touchPillIdleTimer = nil;
        self.touchCapsuleView.alpha = 1.0;
    } else if (gr.state == UIGestureRecognizerStateChanged) {
        CGPoint tr = [gr translationInView:self.view];
        [gr setTranslation:CGPointZero inView:self.view];
        CGRect safe = self.view.safeAreaLayoutGuide.layoutFrame;
        CGFloat halfW = MAX(60.0, self.touchCapsuleView.bounds.size.width * 0.5);
        CGFloat maxDX = MAX(0.0, safe.size.width * 0.5 - halfW - 10.0);
        CGFloat maxTop = MAX(8.0, safe.size.height - 64.0);
        self.touchPillCenterXConstraint.constant = MAX(-maxDX, MIN(maxDX, self.touchPillCenterXConstraint.constant + tr.x));
        self.touchPillTopConstraint.constant = MAX(4.0, MIN(maxTop, self.touchPillTopConstraint.constant + tr.y));
        [self.view layoutIfNeeded];
    } else if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
        [self scheduleTouchPillIdleFade];
    }
}

- (void)onTapTouchStripOption:(UIButton *)sender {
    MachBoxTouchMouseMode mode = (MachBoxTouchMouseMode)sender.tag;
    [[MCTouchMouseController shared] setMode:mode
                              persistForGameId:self.gameId
                                    workingDir:self.workingDir];
    self.touchStripExpanded = NO;
    self.touchStripView.hidden = YES;
    [self refreshTouchMouseControls];
    [self scheduleTouchPillIdleFade];
    [self showToast:[MCTouchMouseController hintForMode:mode]];
}

- (void)onTouchMouseSegChanged:(UISegmentedControl *)seg {
    NSInteger idx = seg.selectedSegmentIndex;
    if (idx < 0 || idx > 3) idx = 0;
    MachBoxTouchMouseMode mode = (MachBoxTouchMouseMode)idx;
    [[MCTouchMouseController shared] setMode:mode
                              persistForGameId:self.gameId
                                    workingDir:self.workingDir];
    [self refreshTouchMouseControls];
    [self scheduleTouchPillIdleFade];
}

- (void)onShowTouchPillChanged:(UISwitch *)sw {
    [MCTouchMouseController shared].showTouchPill = sw.on;
    [MCThermalGuard.shared syncControlBlockNow];
    [self refreshTouchMouseControls];
    [self scheduleTouchPillIdleFade];
}

- (void)onCrosshairChanged:(UISwitch *)sw {
    [MCTouchMouseController shared].showTouchCrosshair = sw.on;
}

- (void)refreshLiveMetrics {
    float fps = 0.0f, ms = 0.0f;
    ShimQueryLivePerf(&fps, &ms);

    uint64_t availMB = 0;
#if __has_include(<os/proc.h>) && TARGET_OS_IPHONE
    availMB = (uint64_t)(os_proc_available_memory() / (1024ULL * 1024ULL));
#endif
    MachBoxThermalLevel lvl = MCThermalGuard.shared.currentThermalLevel;
    NSString *lvlStr = @"Nominal";
    UIColor *bg = [UIColor colorWithRed:0.12 green:0.42 blue:0.22 alpha:1.0];
    if (lvl == MB_THERMAL_FAIR) {
        lvlStr = @"Fair";
        bg = [UIColor colorWithRed:0.45 green:0.40 blue:0.10 alpha:1.0];
    } else if (lvl == MB_THERMAL_SERIOUS) {
        lvlStr = @"Serious";
        bg = [UIColor colorWithRed:0.65 green:0.32 blue:0.08 alpha:1.0];
    } else if (lvl >= MB_THERMAL_CRITICAL) {
        lvlStr = @"Critical";
        bg = [UIColor colorWithRed:0.62 green:0.12 blue:0.14 alpha:1.0];
    }
    self.thermalBadge.text = lvlStr;
    self.thermalBadge.backgroundColor = bg;
    self.thermalBadge.textColor = UIColor.whiteColor;

    uint32_t eff = MCThermalGuard.shared.effectiveFpsCap;
    self.metricsLabel.text = [NSString stringWithFormat:
        @"FPS: %.1f (%.1f ms) · Eff Cap: %u Hz · Mem: %llu MB",
        fps, ms, eff, (unsigned long long)availMB];

    NSString *pillTitle = fps > 0.5f
        ? [NSString stringWithFormat:@"%.0f FPS · %@", fps, lvlStr]
        : [NSString stringWithFormat:@"HUD · %@", lvlStr];
    [self.pillButton setTitle:pillTitle forState:UIControlStateNormal];
}

- (void)setExpanded:(BOOL)expanded {
    _expanded = expanded;
    self.backdropView.hidden = !expanded;
    self.panelView.hidden = !expanded;
    [self refreshTouchMouseControls];
    [self scheduleTouchPillIdleFade];
    [self.perfTimer invalidate];
    self.perfTimer = nil;
    if (expanded) {
        [self reloadControlsFromState];
        [self highlightFocusRow];
        __weak typeof(self) weakSelf = self;
        self.perfTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(__unused NSTimer *t) {
            [weakSelf refreshLiveMetrics];
        }];
    }
    if (self.onVisibilityChanged) self.onVisibilityChanged(expanded);
}

- (void)toggleExpanded { self.expanded = !self.expanded; }
- (void)collapseHUD { self.expanded = NO; }

- (void)onTwoFingerSwipe:(UISwipeGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateEnded) {
        self.expanded = YES;
    }
}

- (void)onFpsSegChanged:(UISegmentedControl *)seg {
    static const uint32_t caps[] = {30, 60, 80, 120};
    NSInteger idx = seg.selectedSegmentIndex;
    if (idx < 0 || idx > 3) idx = 1;
    [MCThermalGuard.shared setUserTargetFps:caps[idx] persistForGameId:self.gameId];
    [self refreshLiveMetrics];
}

- (void)onThermalSwitchChanged:(UISwitch *)sw {
    MCThermalGuard.shared.guardEnabled = sw.on;
    [self refreshLiveMetrics];
}

- (void)onHdrSwitchChanged:(UISwitch *)sw {
    [NSUserDefaults.standardUserDefaults setObject:(sw.on ? @"pumbo" : @"off") forKey:@"MCAutoHDRMode"];
    [NSUserDefaults.standardUserDefaults synchronize];
    ShimEnhancerReloadSettings();
    [MCThermalGuard.shared syncControlBlockNow];
}

- (void)onRcasChanged:(UISegmentedControl *)seg {
    NSString *v = (seg.selectedSegmentIndex == 0) ? @"off" : ((seg.selectedSegmentIndex == 2) ? @"high" : @"medium");
    [NSUserDefaults.standardUserDefaults setObject:v forKey:@"MCSharpnessMode"];
    [NSUserDefaults.standardUserDefaults synchronize];
    ShimEnhancerReloadSettings();
    [MCThermalGuard.shared syncControlBlockNow];
}

- (void)onHapticsChanged:(UISwitch *)sw {
    [NSUserDefaults.standardUserDefaults setObject:(sw.on ? @"audio_assist" : @"off") forKey:@"MCHapticsMode"];
    [NSUserDefaults.standardUserDefaults synchronize];
    ShimHapticsReloadSettings();
    [MCThermalGuard.shared syncControlBlockNow];
}

- (void)showToast:(NSString *)text {
    self.toastLabel.text = [NSString stringWithFormat:@"  %@  ", text];
    self.toastLabel.hidden = NO;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        self.toastLabel.hidden = YES;
    });
}

- (void)onTapSnapshot {
    self.snapshotBtn.enabled = NO;
    NSString *appSup = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MacContainer"];
    NSString *vaultRoot = [appSup stringByAppendingPathComponent:@"SaveVault"];
    NSString *savesCand = [self.workingDir stringByAppendingPathComponent:@"Saves"];
    NSString *saveDir = [NSFileManager.defaultManager fileExistsAtPath:savesCand] ? savesCand : self.workingDir;
    NSString *gid = self.gameId.length ? self.gameId : @"game";

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        char *jsonPtr = machbox_save_vault_snapshot_json(vaultRoot.fileSystemRepresentation,
                                                         gid.UTF8String,
                                                         saveDir.fileSystemRepresentation,
                                                         "hud_quick_snapshot",
                                                         "iOS",
                                                         false,
                                                         "HUD Quick Snapshot");
        NSString *msg = MCLoc(@"快照已创建", @"Snapshot Saved");
        if (jsonPtr) {
            NSData *d = [NSData dataWithBytes:jsonPtr length:strlen(jsonPtr)];
            machbox_free_string(jsonPtr);
            NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            if ([obj isKindOfClass:NSDictionary.class]) {
                NSString *sha = [obj[@"sha256"] description] ?: [obj[@"snapshot_id"] description] ?: @"";
                if ([obj[@"ok"] boolValue] && sha.length) {
                    NSString *shortHash = sha.length > 8 ? [sha substringToIndex:8] : sha;
                    msg = [NSString stringWithFormat:MCLoc(@"快照已保存 · #%@", @"Snapshot Saved · #%@"), shortHash];
                } else if (obj[@"error"]) {
                    msg = [obj[@"error"] description];
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.snapshotBtn.enabled = YES;
            [self showToast:msg];
        });
    });
}

- (void)onTapKeyboardPill {
    [self scheduleTouchPillIdleFade];
    [NSNotificationCenter.defaultCenter postNotificationName:MCGameKeyboardToggleNotification object:nil];
}

- (void)onTapKeyboardFromPanel {
    [self collapseHUD];
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:MCGameKeyboardToggleNotification object:nil];
    });
}

- (void)onTapCleanExit {
    MCCloudTriggerActiveGamePushIfNeeded("hudCleanExit");
    const char *home = getenv("HOME");
    machbox_blackbox_mark_clean_exit(home ? home : ".",
                                     self.gameId.UTF8String ?: "",
                                     self.gameTitle.UTF8String ?: "",
                                     self.modeStr.UTF8String ?: "");
    exit(0);
}

- (void)highlightFocusRow {
    for (NSInteger i = 0; i < (NSInteger)self.focusableRows.count; i++) {
        UIView *v = self.focusableRows[(NSUInteger)i];
        v.layer.borderWidth = (self.expanded && i == self.focusRow) ? 2.0 : 0.0;
        v.layer.borderColor = [UIColor colorWithRed:0.35 green:0.85 blue:1.0 alpha:0.95].CGColor;
    }
}

- (void)handleHudPadUp {
    if (self.focusRow > 0) self.focusRow--;
    [self highlightFocusRow];
}

- (void)handleHudPadDown {
    if (self.focusRow + 1 < (NSInteger)self.focusableRows.count) self.focusRow++;
    [self highlightFocusRow];
}

- (void)handleHudPadStep:(int)delta {
    UIView *v = self.focusableRows[(NSUInteger)self.focusRow];
    if ([v isKindOfClass:UISegmentedControl.class]) {
        UISegmentedControl *seg = (UISegmentedControl *)v;
        if (!seg.enabled) return;
        NSInteger next = MAX(0, MIN((NSInteger)seg.numberOfSegments - 1, seg.selectedSegmentIndex + delta));
        if (next != seg.selectedSegmentIndex) {
            seg.selectedSegmentIndex = next;
            [seg sendActionsForControlEvents:UIControlEventValueChanged];
        }
    } else if ([v isKindOfClass:UISwitch.class]) {
        UISwitch *sw = (UISwitch *)v;
        if (!sw.enabled) return;
        [sw setOn:!sw.on animated:YES];
        [sw sendActionsForControlEvents:UIControlEventValueChanged];
    }
}

- (void)handleHudPadConfirm {
    UIView *v = self.focusableRows[(NSUInteger)self.focusRow];
    if ([v isKindOfClass:UIButton.class]) {
        [(UIButton *)v sendActionsForControlEvents:UIControlEventTouchUpInside];
    } else {
        [self handleHudPadStep:1];
    }
}

@end

@interface MCUnifiedHUDController ()
@property (nonatomic, strong, nullable) MCHudPassthroughWindow *window;
@property (nonatomic, strong, nullable) MCUnifiedHUDViewController *hudVC;
@property (nonatomic, strong, nullable) NSTimer *comboPollTimer;
@property (nonatomic) NSTimeInterval bothSticksHeldStart;
@property (nonatomic) BOOL comboTriggered;
@end

@implementation MCUnifiedHUDController

+ (instancetype)shared {
    static MCUnifiedHUDController *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[MCUnifiedHUDController alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(onControllerConnected:)
                                                   name:GCControllerDidConnectNotification
                                                 object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(onToggleNotification:)
                                                   name:MCUnifiedHUDToggleNotification
                                                 object:nil];
    }
    return self;
}

- (BOOL)isVisible {
    return self.hudVC.expanded;
}

- (void)onToggleNotification:(NSNotification *)n {
    (void)n;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self toggleHUD];
    });
}

- (void)onControllerConnected:(NSNotification *)n {
    GCController *ctrl = (GCController *)n.object;
    if ([ctrl isKindOfClass:GCController.class]) {
        [self wireGamepad:ctrl];
    }
}

- (void)wireGamepad:(GCController *)ctrl {
    GCExtendedGamepad *gp = ctrl.extendedGamepad;
    if (!gp) return;
    __weak typeof(self) weakSelf = self;
    if (@available(iOS 14.0, *)) {
        if (gp.buttonHome) {
            gp.buttonHome.pressedChangedHandler = ^(__unused GCControllerButtonInput *b, __unused float val, BOOL pressed) {
                if (pressed) {
                    dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf toggleHUD]; });
                }
            };
        }
    }
    gp.dpad.up.pressedChangedHandler = ^(__unused GCControllerButtonInput *b, __unused float v, BOOL pressed) {
        if (pressed && weakSelf.hudVC.expanded) dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf.hudVC handleHudPadUp]; });
    };
    gp.dpad.down.pressedChangedHandler = ^(__unused GCControllerButtonInput *b, __unused float v, BOOL pressed) {
        if (pressed && weakSelf.hudVC.expanded) dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf.hudVC handleHudPadDown]; });
    };
    gp.dpad.left.pressedChangedHandler = ^(__unused GCControllerButtonInput *b, __unused float v, BOOL pressed) {
        if (pressed && weakSelf.hudVC.expanded) dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf.hudVC handleHudPadStep:-1]; });
    };
    gp.dpad.right.pressedChangedHandler = ^(__unused GCControllerButtonInput *b, __unused float v, BOOL pressed) {
        if (pressed && weakSelf.hudVC.expanded) dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf.hudVC handleHudPadStep:1]; });
    };
    gp.buttonA.pressedChangedHandler = ^(__unused GCControllerButtonInput *b, __unused float v, BOOL pressed) {
        if (pressed && weakSelf.hudVC.expanded) dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf.hudVC handleHudPadConfirm]; });
    };
    gp.buttonB.pressedChangedHandler = ^(__unused GCControllerButtonInput *b, __unused float v, BOOL pressed) {
        if (pressed && weakSelf.hudVC.expanded) dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf hideHUD]; });
    };
}

- (void)startComboMonitor {
    for (GCController *ctrl in GCController.controllers) {
        [self wireGamepad:ctrl];
    }
    [self.comboPollTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.comboPollTimer = [NSTimer scheduledTimerWithTimeInterval:0.06 repeats:YES block:^(__unused NSTimer *t) {
        BOOL bothHeld = NO;
        for (GCController *c in GCController.controllers) {
            GCExtendedGamepad *gp = c.extendedGamepad;
            if (gp && gp.leftThumbstickButton.isPressed && gp.rightThumbstickButton.isPressed) {
                bothHeld = YES;
                break;
            }
        }
        NSTimeInterval now = CACurrentMediaTime();
        if (bothHeld) {
            if (weakSelf.bothSticksHeldStart == 0) {
                weakSelf.bothSticksHeldStart = now;
            } else if (!weakSelf.comboTriggered && (now - weakSelf.bothSticksHeldStart) >= 0.35) {
                weakSelf.comboTriggered = YES;
                [weakSelf toggleHUD];
            }
        } else {
            weakSelf.bothSticksHeldStart = 0;
            weakSelf.comboTriggered = NO;
        }
    }];
}

- (void)attachToWindowScene:(UIWindowScene *)scene
                 engineKind:(MachBoxEngineKind)engineKind
                     gameId:(NSString *)gameId
                  gameTitle:(NSString *)gameTitle
                 workingDir:(NSString *)workingDir
                    modeStr:(NSString *)modeStr {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindowScene *targetScene = scene;
        if (!targetScene) {
            UIWindowScene *fallbackScene = nil;
            for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
                if (![s isKindOfClass:UIWindowScene.class]) continue;
                UIWindowScene *ws = (UIWindowScene *)s;
                if (ws.activationState == UISceneActivationStateForegroundActive) {
                    targetScene = ws;
                    break;
                }
                if (!fallbackScene) fallbackScene = ws;
            }
            if (!targetScene) targetScene = fallbackScene;
        }
        if (!targetScene) return;

        if (self.window) {
            [self.comboPollTimer invalidate];
            self.comboPollTimer = nil;
            [self.hudVC.perfTimer invalidate];
            self.hudVC.perfTimer = nil;
            [self.hudVC.touchPillIdleTimer invalidate];
            self.hudVC.touchPillIdleTimer = nil;
            self.window.hidden = YES;
            self.window = nil;
            self.hudVC = nil;
        }
        MCUnifiedHUDViewController *vc = [MCUnifiedHUDViewController new];
        vc.engineKind = engineKind;
        vc.gameId = gameId ?: @"game";
        vc.gameTitle = gameTitle ?: gameId ?: @"Game";
        vc.workingDir = workingDir ?: @"";
        vc.modeStr = modeStr ?: @"arm_native";

        MCHudPassthroughWindow *win = [[MCHudPassthroughWindow alloc] initWithWindowScene:targetScene];
        win.windowLevel = UIWindowLevelStatusBar + 50.0;
        win.backgroundColor = UIColor.clearColor;
        win.rootViewController = vc;
        win.hidden = NO;

        __weak typeof(win) weakWin = win;
        vc.onVisibilityChanged = ^(BOOL expanded) {
            weakWin.hudExpanded = expanded;
        };
        [vc loadViewIfNeeded];
        win.pillView = vc.pillButton;
        win.touchPillView = vc.touchCapsuleView;
        win.touchStripView = vc.touchStripView;

        self.window = win;
        self.hudVC = vc;
        [self startComboMonitor];
    });
}

- (void)showHUD { self.hudVC.expanded = YES; }
- (void)hideHUD { self.hudVC.expanded = NO; }
- (void)toggleHUD { [self.hudVC toggleExpanded]; }

- (void)detachHUD {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.comboPollTimer invalidate];
        self.comboPollTimer = nil;
        [self.hudVC.perfTimer invalidate];
        self.hudVC.perfTimer = nil;
        [self.hudVC.touchPillIdleTimer invalidate];
        self.hudVC.touchPillIdleTimer = nil;
        self.window.hidden = YES;
        self.window = nil;
        self.hudVC = nil;
    });
}

@end
