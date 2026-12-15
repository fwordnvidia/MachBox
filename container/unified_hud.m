// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "unified_hud.h"
#import "cloud_saves.h"
#import "crash_blackbox.h"
#import "include/machbox_core.h"
#import "mc_i18n.h"
#import "shim_loader.h"
#import "thermal_guard.h"

#import <GameController/GameController.h>
#import <QuartzCore/QuartzCore.h>
#if __has_include(<os/proc.h>)
#import <os/proc.h>
#endif

NSString *const MCUnifiedHUDToggleNotification = @"MCUnifiedHUDToggleNotification";
NSString *const MCGameKeyboardToggleNotification = @"MCGameKeyboardToggleNotification";
NSString *const MCGameKeyboardSetVisibleNotification = @"MCGameKeyboardSetVisibleNotification";

@class MCUnifiedHUDViewController;

@interface MCUnifiedHUDPassThroughWindow : UIWindow
@property (nonatomic, weak, nullable) UIView *pillView;
@property (nonatomic, weak, nullable) UIView *kbdPillView;
@property (nonatomic) BOOL hudExpanded;
@end

@implementation MCUnifiedHUDPassThroughWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (self.hudExpanded) return hit;
    if (self.pillView && hit && ([hit isEqual:self.pillView] || [hit isDescendantOfView:self.pillView])) {
        return hit;
    }
    if (self.kbdPillView && hit && ([hit isEqual:self.kbdPillView] || [hit isDescendantOfView:self.kbdPillView])) {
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
@property (nonatomic, strong) UIButton *kbdPillButton;
@property (nonatomic, strong) UIView *backdropView;
@property (nonatomic, strong) UIView *panelView;
@property (nonatomic, strong) UILabel *metricsLabel;
@property (nonatomic, strong) UILabel *thermalBadge;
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

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;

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

    UIButton *kbdPill = [UIButton buttonWithType:UIButtonTypeSystem];
    kbdPill.translatesAutoresizingMaskIntoConstraints = NO;
    kbdPill.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.12 alpha:0.65];
    kbdPill.layer.cornerRadius = 14;
    kbdPill.layer.borderWidth = 1.0;
    kbdPill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    UIImageSymbolConfiguration *kbdCfg = [UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIImageSymbolWeightSemibold];
    [kbdPill setImage:[UIImage systemImageNamed:@"keyboard" withConfiguration:kbdCfg] forState:UIControlStateNormal];
    kbdPill.tintColor = [UIColor colorWithWhite:0.95 alpha:0.92];
    [kbdPill addTarget:self action:@selector(onTapKeyboardPill) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:kbdPill];
    self.kbdPillButton = kbdPill;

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

    UIStackView *rootStack = [UIStackView new];
    rootStack.translatesAutoresizingMaskIntoConstraints = NO;
    rootStack.axis = UILayoutConstraintAxisVertical;
    rootStack.spacing = 12;
    [panel addSubview:rootStack];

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

    // Row 0: FPS cap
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

    self.focusableRows = @[fpsSeg, thSw, hdrSw, rcasSeg, hapSw, kbdPanelBtn, snapBtn, exitBtn];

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

    [NSLayoutConstraint activateConstraints:@[
        [pill.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
        [pill.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-14],
        [pill.widthAnchor constraintGreaterThanOrEqualToConstant:68],
        [pill.heightAnchor constraintEqualToConstant:28],

        [kbdPill.centerYAnchor constraintEqualToAnchor:pill.centerYAnchor],
        [kbdPill.trailingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:-8],
        [kbdPill.widthAnchor constraintEqualToConstant:36],
        [kbdPill.heightAnchor constraintEqualToConstant:28],

        [backdrop.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [backdrop.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [backdrop.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [backdrop.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [panel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [panel.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [panel.widthAnchor constraintLessThanOrEqualToConstant:500],
        [panel.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:20],
        [panel.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-20],

        [rootStack.topAnchor constraintEqualToAnchor:panel.topAnchor constant:18],
        [rootStack.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:18],
        [rootStack.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-18],
        [rootStack.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor constant:-18],

        [toast.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12],
        [toast.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [toast.widthAnchor constraintGreaterThanOrEqualToConstant:220],
        [toast.heightAnchor constraintEqualToConstant:34],
    ]];

    [self reloadControlsFromState];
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
@property (nonatomic, strong, nullable) MCUnifiedHUDPassThroughWindow *window;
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
        if (self.window) {
            [self.comboPollTimer invalidate];
            self.comboPollTimer = nil;
            [self.hudVC.perfTimer invalidate];
            self.hudVC.perfTimer = nil;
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

        MCUnifiedHUDPassThroughWindow *win = [[MCUnifiedHUDPassThroughWindow alloc] initWithWindowScene:scene];
        win.windowLevel = UIWindowLevelStatusBar + 50.0;
        win.backgroundColor = UIColor.clearColor;
        win.rootViewController = vc;
        win.hidden = NO;

        __weak typeof(win) weakWin = win;
        vc.onVisibilityChanged = ^(BOOL expanded) {
            weakWin.hudExpanded = expanded;
            if (expanded) {
                [weakWin makeKeyWindow];
            } else {
                [weakWin resignKeyWindow];
            }
        };
        [vc loadViewIfNeeded];
        win.pillView = vc.pillButton;
        win.kbdPillView = vc.kbdPillButton;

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
        self.window.hidden = YES;
        [self.window resignKeyWindow];
        self.window = nil;
        self.hudVC = nil;
    });
}

@end
