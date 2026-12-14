// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "preflight_guard.h"
#import "crash_blackbox.h"
#import "jit_probe.h"
#import "mc_i18n.h"
#import "ui_components.h"

#if __has_include(<os/proc.h>)
#import <os/proc.h>
#endif

MCPreflightMemoryStatus MCPreflightCheckMemoryForMode(NSString *mode, BOOL bypassFlag) {
    MCPreflightMemoryStatus st;
    memset(&st, 0, sizeof(st));
    st.physicalBytes = NSProcessInfo.processInfo.physicalMemory;
    st.physicalGB = (double)st.physicalBytes / (1024.0 * 1024.0 * 1024.0);

#if defined(__APPLE__) && TARGET_OS_IPHONE
    st.availableBytes = (uint64_t)os_proc_available_memory();
#else
    st.availableBytes = st.physicalBytes;
#endif
    st.availableMB = st.availableBytes / (1024ULL * 1024ULL);

    const uint64_t kHighRamBytes = (uint64_t)(7.5 * 1024.0 * 1024.0 * 1024.0);
    const uint64_t kQuotaFloorBytes = 3584ULL * 1024ULL * 1024ULL;

    st.isHighMemoryDevice = (st.physicalBytes >= kHighRamBytes);
    st.highMemEntitlementMissing = (st.isHighMemoryDevice && st.availableBytes < kQuotaFloorBytes);

    NSString *low = mode.lowercaseString;
    BOOL heavyMode = ([low isEqualToString:@"arm_native"] || [low isEqualToString:@"x86_madeira"]);
    st.shouldWarn = (st.highMemEntitlementMissing && heavyMode && !bypassFlag);
    return st;
}

void MCPresentMemoryGuardAlertOnVC(UIViewController *vc,
                                   MCPreflightMemoryStatus status,
                                   NSString *gameTitle,
                                   void (^onBypass)(void),
                                   void (^ _Nullable onCancel)(void)) {
    NSString *title = MCLoc(@"高内存配额未激活 (Increased Memory Limit)",
                            @"High-Memory Quota Not Active");
    NSString *msg = [NSString stringWithFormat:
        MCLoc(@"目标游戏「%@」需要高内存配额。\n\n"
              "当前设备物理内存: %.1f GB\n"
              "当前进程可用配额: %llu MB (< 3584 MB 阈值)\n\n"
              "检测到侧载签名工具（SideStore / AltStore / Sideloadly）或开发证书未启用 "
              "`com.apple.developer.kernel.increased-memory-limit` 权限，强行加载高内存游戏大概率触发系统 Jetsam 强杀。\n\n"
              "建议在签名工具中重新勾选扩展内存权限，或选择忽略风险仅本次强制启动。",
              @"\"%@\" requires elevated memory quota.\n\n"
              "Device Physical RAM: %.1f GB\n"
              "Available Process Quota: %llu MB (< 3584 MB floor)\n\n"
              "The `com.apple.developer.kernel.increased-memory-limit` entitlement does not appear active in this sideloaded IPA. "
              "Heavy ARM64 or x86 Madeira titles may be killed by Jetsam.\n\n"
              "Re-sign with an entitled profile, or bypass this guard once."),
        gameTitle ?: @"Game", status.physicalGB, (unsigned long long)status.availableMB];

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                                message:msg
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"返回检查签名配置", @"Cancel")
                                           style:UIAlertActionStyleCancel
                                         handler:^(__unused UIAlertAction *act) {
        if (onCancel) onCancel();
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"忽略风险，仅本次强制启动", @"Force Launch Once (Bypass Guard)")
                                           style:UIAlertActionStyleDestructive
                                         handler:^(__unused UIAlertAction *act) {
        if (onBypass) onBypass();
    }]];
    [vc presentViewController:ac animated:YES completion:nil];
}

@interface MCJitWizardViewController ()
@property (nonatomic, strong) UILabel *statusBadge;
@property (nonatomic, strong) UILabel *guideLabel;
@property (nonatomic, strong) UIButton *launchBtn;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic) BOOL jitReady;
@end

@implementation MCJitWizardViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.05 green:0.06 blue:0.09 alpha:0.98];

    UIView *card = [UIView new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [UIColor colorWithRed:0.09 green:0.11 blue:0.16 alpha:1.0];
    card.layer.cornerRadius = 22.0;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
    [self.view addSubview:card];

    UILabel *titleLbl = [UILabel new];
    titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
    titleLbl.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
    titleLbl.textColor = UIColor.whiteColor;
    titleLbl.text = [NSString stringWithFormat:MCLoc(@"JIT 动态调试挂载向导 · %@", @"JIT Activation Wizard · %@"),
                     self.gameTitle ?: @"x86 Game"];
    titleLbl.numberOfLines = 0;

    UILabel *badge = [UILabel new];
    badge.translatesAutoresizingMaskIntoConstraints = NO;
    badge.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightBold];
    badge.layer.cornerRadius = 10;
    badge.clipsToBounds = YES;
    badge.textAlignment = NSTextAlignmentCenter;
    self.statusBadge = badge;

    NSInteger major = NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;
    NSString *guideText = nil;
    if (major >= 27) {
        guideText = [NSString stringWithFormat:
            MCLoc(@"检测到当前系统为 iOS / iPadOS %ld：\n\n"
                  "1. 打开系统「设置 → 开发者 / 无线调试」并启用本机调试配对；\n"
                  "2. 使用配套本机调试器向当前 MachBox 进程挂载一次调试许可（激活 CS_DEBUGGED）；\n"
                  "3. 保持本页面开启，每秒会自动检测 csops 状态，变绿后即可直接冷启动 x86 Madeira 引擎。",
                  @"Detected iOS / iPadOS %ld:\n\n"
                  "1. Open Settings → Developer / Wireless Debugging and verify local pairing;\n"
                  "2. Attach JIT permission cleanly to this MachBox process (sets CS_DEBUGGED=1);\n"
                  "3. Keep this screen open — csops status polls every second and enables Launch automatically."),
            (long)major];
    } else {
        guideText = [NSString stringWithFormat:
            MCLoc(@"检测到当前系统为 iOS / iPadOS %ld：\n\n"
                  "1. 先在「sing-box MT」（LocalDevVPN 已从商店下架，请使用 sing-box MT Loopback VPN）中开启本地回环 VPN；\n"
                  "2. 切换至「StikDebug」并选择 MachBox 进程激活 JIT（挂载后切回 MachBox）；\n"
                  "3. 本页每秒自动轮询 `csops(CS_DEBUGGED)` 状态，检测到激活后将自动亮起绿灯。",
                  @"Detected iOS / iPadOS %ld:\n\n"
                  "1. Enable your Loopback VPN via sing-box MT (note: LocalDevVPN is no longer available);\n"
                  "2. Open StikDebug and attach JIT to MachBox, then return to this screen;\n"
                  "3. This view polls `csops(CS_DEBUGGED)` every second and unlocks Launch automatically."),
            (long)major];
    }

    UILabel *guide = [UILabel new];
    guide.translatesAutoresizingMaskIntoConstraints = NO;
    guide.font = [UIFont systemFontOfSize:15 weight:UIFontWeightRegular];
    guide.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    guide.numberOfLines = 0;
    guide.text = guideText;
    self.guideLabel = guide;

    UIButton *launchBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    launchBtn.translatesAutoresizingMaskIntoConstraints = NO;
    launchBtn.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    launchBtn.layer.cornerRadius = 14;
    [launchBtn addTarget:self action:@selector(tapLaunch) forControlEvents:UIControlEventTouchUpInside];
    self.launchBtn = launchBtn;

    UIButton *cancelBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    cancelBtn.translatesAutoresizingMaskIntoConstraints = NO;
    cancelBtn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    [cancelBtn setTitle:MCLoc(@"取消返回游戏库", @"Cancel") forState:UIControlStateNormal];
    [cancelBtn setTitleColor:[UIColor colorWithWhite:0.75 alpha:1.0] forState:UIControlStateNormal];
    [cancelBtn addTarget:self action:@selector(tapCancel) forControlEvents:UIControlEventTouchUpInside];

    [card addSubview:titleLbl];
    [card addSubview:badge];
    [card addSubview:guide];
    [card addSubview:launchBtn];
    [card addSubview:cancelBtn];

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:24],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-24],
        [card.widthAnchor constraintLessThanOrEqualToConstant:560],

        [titleLbl.topAnchor constraintEqualToAnchor:card.topAnchor constant:24],
        [titleLbl.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:24],
        [titleLbl.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-24],

        [badge.topAnchor constraintEqualToAnchor:titleLbl.bottomAnchor constant:14],
        [badge.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:24],
        [badge.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-24],
        [badge.heightAnchor constraintEqualToConstant:36],

        [guide.topAnchor constraintEqualToAnchor:badge.bottomAnchor constant:16],
        [guide.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:24],
        [guide.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-24],

        [launchBtn.topAnchor constraintEqualToAnchor:guide.bottomAnchor constant:22],
        [launchBtn.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:24],
        [launchBtn.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-24],
        [launchBtn.heightAnchor constraintEqualToConstant:48],

        [cancelBtn.topAnchor constraintEqualToAnchor:launchBtn.bottomAnchor constant:10],
        [cancelBtn.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [cancelBtn.heightAnchor constraintEqualToConstant:38],
        [cancelBtn.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-18],
    ]];

    [self refreshJitStatus];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self refreshJitStatus];
    __weak typeof(self) weakSelf = self;
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(__unused NSTimer *t) {
        [weakSelf refreshJitStatus];
    }];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.pollTimer invalidate];
    self.pollTimer = nil;
}

- (void)refreshJitStatus {
    bool enabled = machbox_is_jit_enabled();
    uint32_t flags = machbox_csops_flags();
    self.jitReady = enabled;
    if (enabled) {
        self.statusBadge.text = [NSString stringWithFormat:MCLoc(@"JIT 已就绪 (CS_DEBUGGED=1 · 0x%08x)", @"JIT Active (CS_DEBUGGED=1 · 0x%08x)"), flags];
        self.statusBadge.backgroundColor = [UIColor colorWithRed:0.11 green:0.35 blue:0.20 alpha:1.0];
        self.statusBadge.textColor = [UIColor colorWithRed:0.46 green:0.96 blue:0.65 alpha:1.0];
        self.launchBtn.enabled = YES;
        self.launchBtn.backgroundColor = [UIColor colorWithRed:0.16 green:0.68 blue:0.38 alpha:1.0];
        [self.launchBtn setTitle:MCLoc(@"已就绪，立即启动游戏", @"JIT Ready · Launch Game Now") forState:UIControlStateNormal];
        [self.launchBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    } else {
        self.statusBadge.text = [NSString stringWithFormat:MCLoc(@"等待 JIT 挂载 (CS_DEBUGGED=0 · 0x%08x)", @"Waiting for JIT (CS_DEBUGGED=0 · 0x%08x)"), flags];
        self.statusBadge.backgroundColor = [UIColor colorWithRed:0.35 green:0.24 blue:0.08 alpha:1.0];
        self.statusBadge.textColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.35 alpha:1.0];
        self.launchBtn.enabled = NO;
        self.launchBtn.backgroundColor = [UIColor colorWithWhite:0.22 alpha:1.0];
        [self.launchBtn setTitle:MCLoc(@"请先激活 JIT (每秒自动检测)", @"Attach JIT First (Polling 1Hz...)") forState:UIControlStateNormal];
        [self.launchBtn setTitleColor:[UIColor colorWithWhite:0.6 alpha:1.0] forState:UIControlStateNormal];
    }
}

- (void)tapLaunch {
    if (!self.jitReady) return;
    [self.pollTimer invalidate];
    self.pollTimer = nil;
    void (^cb)(void) = [self.onJitReady copy];
    [self dismissViewControllerAnimated:YES completion:^{
        if (cb) cb();
    }];
}

- (void)tapCancel {
    [self.pollTimer invalidate];
    self.pollTimer = nil;
    void (^cb)(void) = [self.onCancel copy];
    [self dismissViewControllerAnimated:YES completion:^{
        if (cb) cb();
    }];
}

@end

void MCPresentBlackboxDiagnosisIfNeededOnVC(UIViewController *vc, const char *homeDir) {
    if (!vc || !homeDir || !homeDir[0]) return;
    MachBoxBlackboxRecord rec;
    if (machbox_blackbox_read(homeDir, &rec) != 0) return;
    if (rec.stage == MB_STAGE_NONE || rec.stage == MB_STAGE_06_CLEAN_EXIT) {
        machbox_blackbox_clear(homeDir);
        return;
    }
    int zh = [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"] ? 1 : 0;
    char diag[1024] = "";
    machbox_blackbox_diagnose(&rec, zh, diag, sizeof(diag));

    NSString *diagStr = @(diag);
    NSString *summary = [NSString stringWithFormat:
        @"MachBox Crash Blackbox Report\n"
        "Game: %s (%s)\n"
        "Mode: %s | Last Stage: %s\n"
        "Memory at Boot: %llu MB avail / %llu MB physical | JIT: %s\n"
        "Detail: %s\n"
        "Diagnosis:\n%@",
        rec.game_title, rec.game_id,
        rec.mode, machbox_blackbox_stage_name(rec.stage),
        (unsigned long long)rec.boot_avail_mem_mb,
        (unsigned long long)rec.physical_mem_mb,
        rec.jit_enabled ? "ON" : "OFF",
        rec.last_error_detail,
        diagStr];

    machbox_blackbox_clear(homeDir);

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"检测到上次启动异常中断", @"Previous Boot Interrupted")
                                                                message:diagStr
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"复制诊断摘要", @"Copy Diagnosis")
                                           style:UIAlertActionStyleDefault
                                         handler:^(__unused UIAlertAction *a) {
        UIPasteboard.generalPasteboard.string = summary;
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"清除并继续", @"Dismiss")
                                           style:UIAlertActionStyleCancel
                                         handler:nil]];
    [vc presentViewController:ac animated:YES completion:nil];
}

void MCPresentExpiredTicketAlertIfNeededOnVC(UIViewController *vc, BOOL ticketExpired) {
    if (!vc || !ticketExpired) return;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"已取消过期的启动请求", @"Expired Launch Ticket Cancelled")
                                                                message:MCLoc(@"检测到超过 45 秒未执行的启动票据，已自动作废并安全回到启动器主界面。",
                                                                              @"Found a launch ticket older than 45 seconds. It was safely discarded so you can browse normally.")
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"知道了", @"OK") style:UIAlertActionStyleDefault handler:nil]];
    [vc presentViewController:ac animated:YES completion:nil];
}

void MCPresentLicensesViewerOnVC(UIViewController *vc) {
    if (!vc) return;
    NSString *licDir = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"LICENSES"];
    NSMutableString *body = [NSMutableString string];
    NSArray<NSString *> *files = @[
        @"LICENSE-MACHBOX-EXCEPTIONS.md",
        @"LICENSE-THIRD-PARTY.md",
        @"LICENSE-EXCEPTION.md",
        @"LICENSE",
        @"LICENSE-GPL-3.0.txt",
    ];
    for (NSString *fn in files) {
        NSString *p = [licDir stringByAppendingPathComponent:fn];
        NSString *txt = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
        if (txt.length) {
            [body appendFormat:@"================ %@ ================\n%@\n\n", fn, txt];
        }
    }
    if (!body.length) {
        [body appendString:MCLoc(@"未找到 LICENSES 目录文本（请通过 build_container.py 打包）。",
                                  @"No files found inside LICENSES/ bundle folder.")];
    }

    UIViewController *sheet = [UIViewController new];
    sheet.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.10 alpha:1.0];
    sheet.title = MCLoc(@"开源许可证与 GPLv3 豁免声明", @"Open-Source Licenses & Exceptions");

    UITextView *tv = [UITextView new];
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    tv.editable = NO;
    tv.backgroundColor = [UIColor colorWithRed:0.04 green:0.05 blue:0.08 alpha:1.0];
    tv.textColor = [UIColor colorWithWhite:0.9 alpha:1.0];
    tv.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    tv.text = body;
    [sheet.view addSubview:tv];

    [NSLayoutConstraint activateConstraints:@[
        [tv.topAnchor constraintEqualToAnchor:sheet.view.safeAreaLayoutGuide.topAnchor constant:8],
        [tv.leadingAnchor constraintEqualToAnchor:sheet.view.safeAreaLayoutGuide.leadingAnchor constant:12],
        [tv.trailingAnchor constraintEqualToAnchor:sheet.view.safeAreaLayoutGuide.trailingAnchor constant:-12],
        [tv.bottomAnchor constraintEqualToAnchor:sheet.view.safeAreaLayoutGuide.bottomAnchor constant:-12],
    ]];

    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:sheet];
    sheet.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                             target:nav
                             action:@selector(mcDismissLicenseSheet)];
    [vc presentViewController:nav animated:YES completion:nil];
}

@implementation UINavigationController (MCLicenseDismiss)
- (void)mcDismissLicenseSheet {
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end
