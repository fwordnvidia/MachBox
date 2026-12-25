// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "preflight_guard.h"
#import "builtin_jit.h"
#import "crash_blackbox.h"
#import "jit_probe.h"
#import "keychain_vault.h"
#import "mc_i18n.h"
#import "p2p_jit.h"
#import "ui_components.h"

#import <CoreImage/CoreImage.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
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
    BOOL heavyMode = ([low isEqualToString:@"arm_native"] ||
                      [low isEqualToString:@"x86_madeira"] ||
                      [low isEqualToString:@"bb_native"]);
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

#import <unistd.h>

@interface MCJitWizardViewController () <UIDocumentPickerDelegate>
@property (nonatomic, strong) UILabel *statusBadge;
@property (nonatomic, strong) UILabel *metaLabel;
@property (nonatomic, strong) UIButton *builtinJitBtn;
@property (nonatomic, strong) UIButton *localWgBtn;
@property (nonatomic, strong) UIButton *vpnBtn;
@property (nonatomic, strong) UIButton *usbCmdCopyBtn;
@property (nonatomic, strong) UILabel *step1NumLabel;
@property (nonatomic, strong) UILabel *step1TitleLabel;
@property (nonatomic, strong) UILabel *step1DetailLabel;
@property (nonatomic, copy) NSString *step1DefaultTitle;
@property (nonatomic, copy) NSString *step1DefaultDetail;
@property (nonatomic, strong) UILabel *step2NumLabel;
@property (nonatomic, strong) UILabel *step2TitleLabel;
@property (nonatomic, strong) UILabel *step2DetailLabel;
@property (nonatomic, copy) NSString *step2DefaultTitle;
@property (nonatomic, copy) NSString *step2DefaultDetail;
@property (nonatomic, strong) UIView *pairingBanner;
@property (nonatomic, strong) UILabel *pairingBannerTitle;
@property (nonatomic, strong) UILabel *pairingBannerDetail;
@property (nonatomic, strong) UILabel *pairingPinLabel;
@property (nonatomic, strong) UISwitch *autoLaunchSwitch;
@property (nonatomic, strong) UIButton *launchBtn;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic) BOOL jitReady;
@property (nonatomic) BOOL builtinBusy;
@property (nonatomic) BOOL loopbackProbeInFlight;
@property (nonatomic) MCLoopbackStatus loopbackStatus;
@property (nonatomic, copy, nullable) NSString *loopbackDetail;
@property (nonatomic) BOOL didAutoTriggerLaunch;
@end

static NSString *const kMCJitAutoLaunchKey = @"mc_jit_auto_launch";
static NSString *const kMCLastWgRelayUrlKey = @"mc_last_wg_relay_url";
static NSString *const kMCLastWgConfKey = @"mc_last_wg_conf_text";

@implementation MCJitWizardViewController

- (UIView *)mcBuildStepRowWithNum:(NSString *)num
                            title:(NSString *)title
                           detail:(NSString *)detail
                       outNumLbl:(UILabel * __autoreleasing *)outNumLbl
                     outTitleLbl:(UILabel * __autoreleasing *)outTitleLbl
                    outDetailLbl:(UILabel * __autoreleasing *)outDetailLbl {
    UIView *row = [UIView new];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
    row.layer.cornerRadius = 12.0;
    row.layer.cornerCurve = kCACornerCurveContinuous;
    row.layer.borderWidth = 0.5;
    row.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.08].CGColor;

    UILabel *numLbl = [UILabel new];
    numLbl.translatesAutoresizingMaskIntoConstraints = NO;
    numLbl.text = num;
    numLbl.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightBold];
    numLbl.textColor = UIColor.blackColor;
    numLbl.backgroundColor = [UIColor colorWithRed:0.32 green:0.88 blue:0.74 alpha:1.0];
    numLbl.textAlignment = NSTextAlignmentCenter;
    numLbl.layer.cornerRadius = 11.0;
    numLbl.clipsToBounds = YES;

    UILabel *tLbl = [UILabel new];
    tLbl.translatesAutoresizingMaskIntoConstraints = NO;
    tLbl.text = title;
    tLbl.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    tLbl.textColor = UIColor.whiteColor;
    tLbl.numberOfLines = 0;

    UILabel *dLbl = [UILabel new];
    dLbl.translatesAutoresizingMaskIntoConstraints = NO;
    dLbl.text = detail;
    dLbl.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    dLbl.textColor = [UIColor colorWithWhite:0.76 alpha:1.0];
    dLbl.numberOfLines = 0;

    [row addSubview:numLbl];
    [row addSubview:tLbl];
    [row addSubview:dLbl];

    [NSLayoutConstraint activateConstraints:@[
        [numLbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:12],
        [numLbl.topAnchor constraintEqualToAnchor:row.topAnchor constant:11],
        [numLbl.widthAnchor constraintEqualToConstant:22],
        [numLbl.heightAnchor constraintEqualToConstant:22],

        [tLbl.leadingAnchor constraintEqualToAnchor:numLbl.trailingAnchor constant:10],
        [tLbl.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-12],
        [tLbl.topAnchor constraintEqualToAnchor:row.topAnchor constant:10],

        [dLbl.leadingAnchor constraintEqualToAnchor:tLbl.leadingAnchor],
        [dLbl.trailingAnchor constraintEqualToAnchor:tLbl.trailingAnchor],
        [dLbl.topAnchor constraintEqualToAnchor:tLbl.bottomAnchor constant:3],
        [dLbl.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-10],
    ]];
    if (outNumLbl) *outNumLbl = numLbl;
    if (outTitleLbl) *outTitleLbl = tLbl;
    if (outDetailLbl) *outDetailLbl = dLbl;
    return row;
}

- (UIView *)mcBuildStepRowWithNum:(NSString *)num title:(NSString *)title detail:(NSString *)detail {
    return [self mcBuildStepRowWithNum:num title:title detail:detail outNumLbl:NULL outTitleLbl:NULL outDetailLbl:NULL];
}

- (UIButton *)mcBuildSecondaryPillWithTitle:(NSString *)title action:(SEL)sel {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    btn.layer.cornerRadius = 10.0;
    btn.layer.cornerCurve = kCACornerCurveContinuous;
    btn.layer.borderWidth = 0.5;
    btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
    btn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    btn.titleLabel.adjustsFontSizeToFitWidth = YES;
    btn.titleLabel.minimumScaleFactor = 0.78;
    [btn setTitle:title forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor colorWithWhite:0.92 alpha:1.0] forState:UIControlStateNormal];
    [btn addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.04 green:0.05 blue:0.08 alpha:0.96];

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
    titleLbl.font = [UIFont systemFontOfSize:19 weight:UIFontWeightBold];
    titleLbl.textColor = UIColor.whiteColor;
    titleLbl.text = self.standalonePanelMode
        ? MCLoc(@"⚡ JIT 激活与回环控制面板", @"⚡ JIT & Loopback Control Panel")
        : [NSString stringWithFormat:MCLoc(@"开启 JIT · %@", @"Enable JIT · %@"),
           self.gameTitle ?: @"x86 Game"];
    titleLbl.lineBreakMode = NSLineBreakByTruncatingTail;

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
    closeBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    closeBtn.layer.cornerRadius = 15.0;
    closeBtn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    [closeBtn setTitle:@"×" forState:UIControlStateNormal];
    [closeBtn setTitleColor:[UIColor colorWithWhite:0.85 alpha:1.0] forState:UIControlStateNormal];
    [closeBtn addTarget:self action:@selector(tapCancel) forControlEvents:UIControlEventTouchUpInside];

    UILabel *badge = [UILabel new];
    badge.translatesAutoresizingMaskIntoConstraints = NO;
    badge.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightBold];
    badge.layer.cornerRadius = 9.0;
    badge.clipsToBounds = YES;
    badge.textAlignment = NSTextAlignmentCenter;
    badge.adjustsFontSizeToFitWidth = YES;
    badge.minimumScaleFactor = 0.78;
    self.statusBadge = badge;

    UILabel *metaLbl = [UILabel new];
    metaLbl.translatesAutoresizingMaskIntoConstraints = NO;
    metaLbl.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightMedium];
    metaLbl.textColor = [UIColor colorWithWhite:0.65 alpha:1.0];
    metaLbl.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.metaLabel = metaLbl;

    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.showsVerticalScrollIndicator = YES;
    scroll.alwaysBounceVertical = NO;

    UIStackView *bodyStack = [UIStackView new];
    bodyStack.translatesAutoresizingMaskIntoConstraints = NO;
    bodyStack.axis = UILayoutConstraintAxisVertical;
    bodyStack.spacing = 10.0;
    [scroll addSubview:bodyStack];

    // Primary 1-tap Built-in StikJIT button
    UIButton *builtinBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    builtinBtn.translatesAutoresizingMaskIntoConstraints = NO;
    builtinBtn.backgroundColor = [UIColor colorWithRed:0.08 green:0.72 blue:0.62 alpha:1.0];
    builtinBtn.layer.cornerRadius = 12.0;
    builtinBtn.layer.cornerCurve = kCACornerCurveContinuous;
    builtinBtn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    builtinBtn.titleLabel.adjustsFontSizeToFitWidth = YES;
    builtinBtn.titleLabel.minimumScaleFactor = 0.8;
    [builtinBtn setTitle:MCLoc(@"⚡ 一键内置开启 JIT (Built-in StikJIT)", @"⚡ Enable Built-in StikJIT")
                forState:UIControlStateNormal];
    [builtinBtn setTitleColor:UIColor.blackColor forState:UIControlStateNormal];
    [builtinBtn addTarget:self action:@selector(tapEnableBuiltinJIT) forControlEvents:UIControlEventTouchUpInside];
    [builtinBtn.heightAnchor constraintEqualToConstant:44].active = YES;
    self.builtinJitBtn = builtinBtn;
    [bodyStack addArrangedSubview:builtinBtn];

    UIButton *localWgBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    localWgBtn.translatesAutoresizingMaskIntoConstraints = NO;
    localWgBtn.backgroundColor = [UIColor colorWithRed:0.12 green:0.20 blue:0.30 alpha:1.0];
    localWgBtn.layer.cornerRadius = 11.0;
    localWgBtn.layer.cornerCurve = kCACornerCurveContinuous;
    localWgBtn.layer.borderWidth = 0.8;
    localWgBtn.layer.borderColor = [UIColor colorWithRed:0.32 green:0.80 blue:0.98 alpha:0.45].CGColor;
    localWgBtn.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightBold];
    localWgBtn.titleLabel.adjustsFontSizeToFitWidth = YES;
    localWgBtn.titleLabel.minimumScaleFactor = 0.8;
    [localWgBtn setTitle:MCLoc(@"⚡ 本机单机 WireGuard 回环 (127.0.0.1:51821 · 导出/配置)",
                               @"⚡ Offline Local WireGuard (127.0.0.1:51821 · Export/Setup)")
                forState:UIControlStateNormal];
    [localWgBtn setTitleColor:[UIColor colorWithRed:0.56 green:0.92 blue:1.0 alpha:1.0] forState:UIControlStateNormal];
    [localWgBtn addTarget:self action:@selector(tapLocalWgPrimaryButton) forControlEvents:UIControlEventTouchUpInside];
    [localWgBtn.heightAnchor constraintEqualToConstant:38].active = YES;
    self.localWgBtn = localWgBtn;
    [bodyStack addArrangedSubview:localWgBtn];

    // Live on-device pairing banner (hidden until active/paired/failed)
    UIView *pBanner = [UIView new];
    pBanner.translatesAutoresizingMaskIntoConstraints = NO;
    pBanner.hidden = YES;
    pBanner.backgroundColor = [UIColor colorWithRed:0.10 green:0.16 blue:0.24 alpha:1.0];
    pBanner.layer.cornerRadius = 12.0;
    pBanner.layer.cornerCurve = kCACornerCurveContinuous;
    pBanner.layer.borderWidth = 0.8;
    pBanner.layer.borderColor = [UIColor colorWithRed:0.28 green:0.78 blue:0.96 alpha:0.45].CGColor;

    UIStackView *pStack = [UIStackView new];
    pStack.translatesAutoresizingMaskIntoConstraints = NO;
    pStack.axis = UILayoutConstraintAxisVertical;
    pStack.spacing = 6.0;

    UILabel *pTitle = [UILabel new];
    pTitle.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightBold];
    pTitle.textColor = [UIColor colorWithRed:0.45 green:0.88 blue:1.0 alpha:1.0];
    pTitle.numberOfLines = 0;

    UILabel *pDetail = [UILabel new];
    pDetail.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    pDetail.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    pDetail.numberOfLines = 0;

    UILabel *pPin = [UILabel new];
    pPin.hidden = YES;
    pPin.font = [UIFont monospacedDigitSystemFontOfSize:30 weight:UIFontWeightHeavy];
    pPin.textColor = [UIColor colorWithRed:0.46 green:0.96 blue:0.65 alpha:1.0];
    pPin.textAlignment = NSTextAlignmentCenter;

    UIButton *pSettingsBtn = [self mcBuildSecondaryPillWithTitle:MCLoc(@"⚙️ 打开开发者模式设置", @"⚙️ Open Settings")
                                                          action:@selector(tapOpenSystemSettings)];
    UIButton *pCancelBtn = [self mcBuildSecondaryPillWithTitle:MCLoc(@"取消配对", @"Cancel Pairing")
                                                        action:@selector(tapCancelOnDevicePairing)];
    UIStackView *pBtnRow = [[UIStackView alloc] initWithArrangedSubviews:@[pSettingsBtn, pCancelBtn]];
    pBtnRow.axis = UILayoutConstraintAxisHorizontal;
    pBtnRow.distribution = UIStackViewDistributionFillEqually;
    pBtnRow.spacing = 8.0;
    [pBtnRow.heightAnchor constraintEqualToConstant:32].active = YES;

    [pStack addArrangedSubview:pTitle];
    [pStack addArrangedSubview:pDetail];
    [pStack addArrangedSubview:pPin];
    [pStack addArrangedSubview:pBtnRow];
    [pBanner addSubview:pStack];
    [NSLayoutConstraint activateConstraints:@[
        [pStack.topAnchor constraintEqualToAnchor:pBanner.topAnchor constant:10],
        [pStack.leadingAnchor constraintEqualToAnchor:pBanner.leadingAnchor constant:12],
        [pStack.trailingAnchor constraintEqualToAnchor:pBanner.trailingAnchor constant:-12],
        [pStack.bottomAnchor constraintEqualToAnchor:pBanner.bottomAnchor constant:-10],
    ]];
    self.pairingBanner = pBanner;
    self.pairingBannerTitle = pTitle;
    self.pairingBannerDetail = pDetail;
    self.pairingPinLabel = pPin;
    [bodyStack addArrangedSubview:pBanner];

    // Quick-action pill row 1: Pairing, WireGuard relay, Dual-Device P2P
    UIButton *pairBtn = [self mcBuildSecondaryPillWithTitle:MCLoc(@"📱 iOS 27 本机配对", @"📱 On-Device Pair")
                                                     action:@selector(tapStartOnDevicePairing)];
    UIButton *vpnBtn = [self mcBuildSecondaryPillWithTitle:MCLoc(@"🛡️ WireGuard 回环", @"🛡️ WireGuard VPN")
                                                    action:@selector(tapOpenWireGuardRelay)];
    self.vpnBtn = vpnBtn;
    UIButton *p2pBtn = [self mcBuildSecondaryPillWithTitle:MCLoc(@"🤝 双机互助开 JIT", @"🤝 Peer LAN JIT")
                                                    action:@selector(tapOpenP2PJitHelper)];
    UIStackView *quickRow1 = [[UIStackView alloc] initWithArrangedSubviews:@[pairBtn, vpnBtn, p2pBtn]];
    quickRow1.axis = UILayoutConstraintAxisHorizontal;
    quickRow1.distribution = UIStackViewDistributionFillEqually;
    quickRow1.spacing = 8.0;
    [quickRow1.heightAnchor constraintEqualToConstant:34].active = YES;
    [bodyStack addArrangedSubview:quickRow1];

    // Quick-action pill row 2: Pairing import, DDI check, Mac USB LLDB copy
    UIButton *importBtn = [self mcBuildSecondaryPillWithTitle:MCLoc(@"📂 导入配对文件", @"📂 Import Pairing")
                                                       action:@selector(tapImportPairingFile)];
    UIButton *ddiBtn = [self mcBuildSecondaryPillWithTitle:MCLoc(@"🔧 检查/挂载 DDI", @"🔧 Check/Mount DDI")
                                                    action:@selector(tapPrepareBuiltinDDI)];
    UIButton *copyBtn = [self mcBuildSecondaryPillWithTitle:MCLoc(@"📋 复制 Mac 命令", @"📋 Copy USB LLDB")
                                                     action:@selector(tapCopyDebugCommand)];
    self.usbCmdCopyBtn = copyBtn;

    UIStackView *quickRow2 = [[UIStackView alloc] initWithArrangedSubviews:@[importBtn, ddiBtn, copyBtn]];
    quickRow2.axis = UILayoutConstraintAxisHorizontal;
    quickRow2.distribution = UIStackViewDistributionFillEqually;
    quickRow2.spacing = 8.0;
    [quickRow2.heightAnchor constraintEqualToConstant:34].active = YES;
    [bodyStack addArrangedSubview:quickRow2];

    // Concise 3-step visual cards (Built-in StikJIT + WireGuard / P2P)
    NSInteger major = NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;
    NSString *step1Detail = (major >= 27)
        ? MCLoc(@"⚠️ 注意：不是去「通用 › VPN与设备管理」点信任！\n"
                @"① 点「📱 iOS 27 本机配对」，弹出「本地网络」与「通知」请点允许（配对瞬间若开着 Shadowrocket 等全局代理请先暂关，配完再开 WireGuard 回环）；\n"
                @"② 保持本配对广播开启（切勿上滑关闭 MachBox），切到系统「设置 › 隐私与安全性 › 最底部『开发者模式』」；\n"
                @"③ 点击底部动态刷出的「与 MachBox 配对 (Pair with MachBox)」并输入 6 位 PIN 码；也支持「📂 导入配对文件」。",
                @"⚠️ NOT in General › VPN & Device Management › Trust!\n"
                @"(1) Tap '📱 On-Device Pair' and allow Local Network & Notifications (temporarily pause global proxy VPNs like Shadowrocket while pairing).\n"
                @"(2) Keep MachBox advertising open (do NOT swipe it closed) and go to Settings › Privacy & Security › Developer Mode (bottom).\n"
                @"(3) Tap 'Pair with MachBox' and enter the 6-digit PIN (or import pairingFile.plist).")
        : MCLoc(@"iOS 26 及以下或需要手工导入时，点「📂 导入配对文件」选取 pairingFile.plist / .mobiledevicepairing，将安全加密存入系统钥匙串。",
                @"Tap '📂 Import Pairing' to pick your pairingFile.plist (stored encrypted in iOS Keychain).");
    NSString *step2Detail = MCLoc(
        @"两选一：1) 点「🛡️ WireGuard 回环」从自建中继获取并开启官方免费 WireGuard 隧道；2) 手边有另一台 iPhone/iPad 或电脑时免 VPN：用另一台设备点「🤝 双机互助开 JIT」直接局域网唤醒！",
        @"Choose one: (1) Tap '🛡️ WireGuard VPN' for zero-credential official WireGuard loopback relay; OR (2) Zero-VPN LAN mode: run '🤝 Peer LAN JIT' on a second iPhone/iPad or companion Mac.");
    NSString *step3Detail = MCLoc(
        @"点击上方绿色「⚡ 一键内置开启 JIT」，无需切出 App，MachBox 会通过内置 StikJIT 扩展原地激活 CS_DEBUGGED=1 并自动启动游戏！",
        @"Tap '⚡ Enable Built-in StikJIT' above to attach in-app via MachBoxJITHelper and auto-launch the game!");

    self.step1DefaultTitle = MCLoc(@"首次配对（仅需一次，加密存钥匙串）",
                                   @"Pair Device Once (Saved in Keychain)");
    self.step1DefaultDetail = step1Detail;
    self.step2DefaultTitle = MCLoc(@"开启本地回环 VPN（重启手机后开一次）",
                                   @"Enable Loopback VPN (Once per Reboot)");
    self.step2DefaultDetail = step2Detail;

    UILabel *s1Num = nil, *s1Title = nil, *s1Detail = nil;
    UILabel *s2Num = nil, *s2Title = nil, *s2Detail = nil;
    [bodyStack addArrangedSubview:[self mcBuildStepRowWithNum:@"1"
                                                        title:self.step1DefaultTitle
                                                       detail:self.step1DefaultDetail
                                                    outNumLbl:&s1Num
                                                  outTitleLbl:&s1Title
                                                 outDetailLbl:&s1Detail]];
    self.step1NumLabel = s1Num;
    self.step1TitleLabel = s1Title;
    self.step1DetailLabel = s1Detail;
    [bodyStack addArrangedSubview:[self mcBuildStepRowWithNum:@"2"
                                                        title:self.step2DefaultTitle
                                                       detail:self.step2DefaultDetail
                                                    outNumLbl:&s2Num
                                                  outTitleLbl:&s2Title
                                                 outDetailLbl:&s2Detail]];
    self.step2NumLabel = s2Num;
    self.step2TitleLabel = s2Title;
    self.step2DetailLabel = s2Detail;
    [bodyStack addArrangedSubview:[self mcBuildStepRowWithNum:@"3"
                                                        title:MCLoc(@"点击内置一键开启 JIT 并自动入游",
                                                                    @"Enable Built-in StikJIT & Auto-Launch")
                                                       detail:step3Detail]];

    // Auto-launch switch row
    UIView *autoRow = [UIView new];
    autoRow.translatesAutoresizingMaskIntoConstraints = NO;
    autoRow.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.04];
    autoRow.layer.cornerRadius = 11.0;

    UILabel *autoLbl = [UILabel new];
    autoLbl.translatesAutoresizingMaskIntoConstraints = NO;
    autoLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    autoLbl.textColor = [UIColor colorWithWhite:0.88 alpha:1.0];
    autoLbl.text = MCLoc(@"检测到 JIT 激活后自动启动游戏", @"Auto-launch game as soon as JIT activates");
    autoLbl.adjustsFontSizeToFitWidth = YES;
    autoLbl.minimumScaleFactor = 0.8;

    UISwitch *sw = [UISwitch new];
    sw.translatesAutoresizingMaskIntoConstraints = NO;
    sw.onTintColor = [UIColor colorWithRed:0.08 green:0.72 blue:0.62 alpha:1.0];
    id savedAuto = [NSUserDefaults.standardUserDefaults objectForKey:kMCJitAutoLaunchKey];
    sw.on = (savedAuto == nil) ? YES : [savedAuto boolValue];
    [sw addTarget:self action:@selector(toggleAutoLaunch:) forControlEvents:UIControlEventValueChanged];
    self.autoLaunchSwitch = sw;

    [autoRow addSubview:autoLbl];
    [autoRow addSubview:sw];
    [NSLayoutConstraint activateConstraints:@[
        [autoRow.heightAnchor constraintEqualToConstant:44],
        [autoLbl.leadingAnchor constraintEqualToAnchor:autoRow.leadingAnchor constant:12],
        [autoLbl.trailingAnchor constraintLessThanOrEqualToAnchor:sw.leadingAnchor constant:-8],
        [autoLbl.centerYAnchor constraintEqualToAnchor:autoRow.centerYAnchor],
        [sw.trailingAnchor constraintEqualToAnchor:autoRow.trailingAnchor constant:-12],
        [sw.centerYAnchor constraintEqualToAnchor:autoRow.centerYAnchor],
    ]];
    [bodyStack addArrangedSubview:autoRow];

    // Fixed footer actions
    UIButton *cancelBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    cancelBtn.translatesAutoresizingMaskIntoConstraints = NO;
    cancelBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    cancelBtn.layer.cornerRadius = 12.0;
    cancelBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    [cancelBtn setTitle:(self.standalonePanelMode ? MCLoc(@"关闭", @"Close") : MCLoc(@"返回游戏库", @"Back")) forState:UIControlStateNormal];
    [cancelBtn setTitleColor:[UIColor colorWithWhite:0.85 alpha:1.0] forState:UIControlStateNormal];
    [cancelBtn addTarget:self action:@selector(tapCancel) forControlEvents:UIControlEventTouchUpInside];

    UIButton *launchBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    launchBtn.translatesAutoresizingMaskIntoConstraints = NO;
    launchBtn.titleLabel.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightBold];
    launchBtn.titleLabel.adjustsFontSizeToFitWidth = YES;
    launchBtn.titleLabel.minimumScaleFactor = 0.8;
    launchBtn.layer.cornerRadius = 12.0;
    [launchBtn addTarget:self action:@selector(tapLaunch) forControlEvents:UIControlEventTouchUpInside];
    self.launchBtn = launchBtn;

    UIStackView *footerRow = [[UIStackView alloc] initWithArrangedSubviews:@[cancelBtn, launchBtn]];
    footerRow.translatesAutoresizingMaskIntoConstraints = NO;
    footerRow.axis = UILayoutConstraintAxisHorizontal;
    footerRow.spacing = 10.0;
    [cancelBtn.widthAnchor constraintEqualToConstant:110].active = YES;

    [card addSubview:titleLbl];
    [card addSubview:closeBtn];
    [card addSubview:badge];
    [card addSubview:metaLbl];
    [card addSubview:scroll];
    [card addSubview:footerRow];

    NSLayoutConstraint *prefH = [card.heightAnchor constraintEqualToConstant:470];
    prefH.priority = UILayoutPriorityDefaultHigh;

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:16],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-16],
        [card.topAnchor constraintGreaterThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
        [card.bottomAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-8],
        [card.widthAnchor constraintLessThanOrEqualToConstant:580],
        prefH,

        [titleLbl.topAnchor constraintEqualToAnchor:card.topAnchor constant:16],
        [titleLbl.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [titleLbl.trailingAnchor constraintLessThanOrEqualToAnchor:closeBtn.leadingAnchor constant:-10],

        [closeBtn.centerYAnchor constraintEqualToAnchor:titleLbl.centerYAnchor],
        [closeBtn.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
        [closeBtn.widthAnchor constraintEqualToConstant:30],
        [closeBtn.heightAnchor constraintEqualToConstant:30],

        [badge.topAnchor constraintEqualToAnchor:titleLbl.bottomAnchor constant:10],
        [badge.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [badge.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
        [badge.heightAnchor constraintEqualToConstant:32],

        [metaLbl.topAnchor constraintEqualToAnchor:badge.bottomAnchor constant:5],
        [metaLbl.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [metaLbl.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],

        [scroll.topAnchor constraintEqualToAnchor:metaLbl.bottomAnchor constant:10],
        [scroll.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [scroll.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
        [scroll.bottomAnchor constraintEqualToAnchor:footerRow.topAnchor constant:-12],

        [bodyStack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [bodyStack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [bodyStack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [bodyStack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [bodyStack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],

        [footerRow.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [footerRow.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
        [footerRow.heightAnchor constraintEqualToConstant:42],
        [footerRow.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16],
    ]];

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(handleAppDidBecomeActive)
                                               name:UIApplicationDidBecomeActiveNotification
                                             object:nil];
    [self refreshJitStatus];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [MCP2PJitTargetAdvertiser.shared startAdvertising];
    [self refreshJitStatus];
    __weak typeof(self) weakSelf = self;
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(__unused NSTimer *t) {
        [weakSelf refreshJitStatus];
    }];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [MCP2PJitTargetAdvertiser.shared stopAdvertising];
    [self.pollTimer invalidate];
    self.pollTimer = nil;
}

- (void)handleAppDidBecomeActive {
    [self refreshJitStatus];
}

- (void)toggleAutoLaunch:(UISwitch *)sender {
    [NSUserDefaults.standardUserDefaults setBool:sender.isOn forKey:kMCJitAutoLaunchKey];
}

- (void)refreshMetaLabel {
    BOOL hasPair = MCKeychainHasJitPairingData();
    BOOL hasExt = MCBuiltinJITHelperIsEmbedded();
    BOOL vpnReady = (self.loopbackStatus == MCLoopbackStatusConnected);
    BOOL hasSavedWg = MCBuiltinJITHasLocalWireGuardConfig() ||
        ([NSUserDefaults.standardUserDefaults stringForKey:kMCLastWgConfKey].length > 0);
    NSString *pairStr = hasPair ? MCLoc(@"🟢 已配对", @"🟢 Paired") : MCLoc(@"🟡 未配对", @"🟡 Unpaired");
    NSString *vpnStr;
    switch (self.loopbackStatus) {
        case MCLoopbackStatusConnected:
            vpnStr = MCLoc(@"🟢 VPN已通", @"🟢 VPN Ready");
            break;
        case MCLoopbackStatusOtherVPN:
            vpnStr = MCLoc(@"⚠️ 其它VPN", @"⚠️ Other VPN");
            break;
        case MCLoopbackStatusNotConnected:
            vpnStr = MCLoc(@"🟡 VPN未连", @"🟡 VPN Off");
            break;
        case MCLoopbackStatusUnreachable:
            vpnStr = MCLoc(@"⚠️ 隧道未通", @"⚠️ Tunnel Unreachable");
            break;
        case MCLoopbackStatusUnknown:
        default:
            vpnStr = MCLoc(@"⏳ VPN探测中", @"⏳ Probing VPN");
            break;
    }
    NSString *extStr = hasExt ? @"StikJIT:ON" : @"StikJIT:OFF";
    NSString *lanIP = MCP2PLocalLanIPv4();
    NSString *lanStr = lanIP.length ? [NSString stringWithFormat:@" · LAN %@", lanIP] : @"";
    self.metaLabel.text = [NSString stringWithFormat:@"PID %d%@ · %@ · %@ · %@", (int)getpid(), lanStr, pairStr, vpnStr, extStr];

    // Hide the redundant WireGuard setup/export button once the loopback VPN is connected or JIT is active.
    self.localWgBtn.hidden = (vpnReady || self.jitReady);
    if (!self.localWgBtn.hidden) {
        NSString *wgTitle = (hasSavedWg && MCWireGuardIsInstalled())
            ? MCLoc(@"🌐 打开 WireGuard 开启已有回环隧道", @"🌐 Open WireGuard to Enable Saved Tunnel")
            : MCLoc(@"⚡ 本机单机 WireGuard 回环 (127.0.0.1:51821 · 导出/配置)",
                    @"⚡ Offline Local WireGuard (127.0.0.1:51821 · Export/Setup)");
        [self.localWgBtn setTitle:wgTitle forState:UIControlStateNormal];
    }

    if (self.builtinJitBtn && !self.builtinBusy) {
        NSInteger major = NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;
        if (self.jitReady) {
            [self.builtinJitBtn setTitle:MCLoc(@"✅ JIT 已激活 (CS_DEBUGGED=1)", @"✅ JIT Active (CS_DEBUGGED=1)")
                                forState:UIControlStateNormal];
        } else if (!hasPair && vpnReady) {
            NSString *cta = (major >= 27)
                ? MCLoc(@"📱 VPN 已通 · 点此完成一次性本机配对", @"📱 VPN Ready · Tap to Pair Once")
                : MCLoc(@"📂 VPN 已通 · 点此导入配对文件", @"📂 VPN Ready · Import Pairing File");
            [self.builtinJitBtn setTitle:cta forState:UIControlStateNormal];
        } else {
            [self.builtinJitBtn setTitle:MCLoc(@"⚡ 一键内置开启 JIT (Built-in StikJIT)", @"⚡ Enable Built-in StikJIT")
                                forState:UIControlStateNormal];
        }
    }

    if (self.step1NumLabel) {
        if (hasPair) {
            self.step1NumLabel.text = @"✓";
            self.step1TitleLabel.text = MCLoc(@"已完成：设备配对已保存", @"Done: Device Paired");
            self.step1DetailLabel.text = MCLoc(@"配对凭证已加密存入钥匙串，无需重复配对。", @"Pairing saved in Keychain.");
        } else {
            self.step1NumLabel.text = @"1";
            self.step1TitleLabel.text = self.step1DefaultTitle;
            self.step1DetailLabel.text = self.step1DefaultDetail;
        }
    }
    if (self.step2NumLabel) {
        if (vpnReady) {
            self.step2NumLabel.text = @"✓";
            self.step2TitleLabel.text = MCLoc(@"已完成：回环 VPN 已连通 (10.7.0.2)", @"Done: Loopback VPN Connected (10.7.0.2)");
            self.step2DetailLabel.text = self.loopbackDetail.length
                ? [NSString stringWithFormat:@"%@ · %@", self.loopbackDetail, MCLoc(@"无需重新配置 VPN。", @"No VPN re-setup needed.")]
                : MCLoc(@"回环隧道已就绪，无需重新配置或导出 WireGuard。", @"Loopback tunnel active; no re-setup needed.");
        } else {
            self.step2NumLabel.text = @"2";
            self.step2TitleLabel.text = self.step2DefaultTitle;
            self.step2DetailLabel.text = self.step2DefaultDetail;
        }
    }

    if (self.vpnBtn) {
        if (self.loopbackStatus == MCLoopbackStatusConnected) {
            [self.vpnBtn setTitle:MCLoc(@"🟢 VPN 已连通", @"🟢 VPN Ready") forState:UIControlStateNormal];
        } else if (self.loopbackStatus == MCLoopbackStatusOtherVPN) {
            [self.vpnBtn setTitle:MCLoc(@"⚠️ 切回环 VPN", @"⚠️ Switch VPN") forState:UIControlStateNormal];
        } else if (self.loopbackStatus == MCLoopbackStatusUnreachable) {
            [self.vpnBtn setTitle:MCLoc(@"⚠️ 隧道未通", @"⚠️ Tunnel Down") forState:UIControlStateNormal];
        } else {
            [self.vpnBtn setTitle:MCLoc(@"🛡️ WireGuard 回环", @"🛡️ WireGuard VPN") forState:UIControlStateNormal];
        }
    }
}

- (void)tapLocalWgPrimaryButton {
    BOOL vpnReady = (self.loopbackStatus == MCLoopbackStatusConnected);
    BOOL hasSavedWg = MCBuiltinJITHasLocalWireGuardConfig() ||
        ([NSUserDefaults.standardUserDefaults stringForKey:kMCLastWgConfKey].length > 0);
    if (!vpnReady && hasSavedWg && MCWireGuardIsInstalled()) {
        NSURL *u = [NSURL URLWithString:@"wireguard://"];
        if (u) {
            [UIApplication.sharedApplication openURL:u options:@{} completionHandler:nil];
            return;
        }
    }
    [self tapSetupLocalOfflineWireGuard];
}

- (void)refreshLoopbackStatus {
    if (self.loopbackProbeInFlight) return;
    self.loopbackProbeInFlight = YES;
    __weak typeof(self) weakSelf = self;
    [[MCBuiltinJITManager shared] probeLoopbackWithCompletion:^(MCLoopbackStatus status, NSString *detail) {
        MCJitWizardViewController *ss = weakSelf;
        if (!ss) return;
        ss.loopbackProbeInFlight = NO;
        ss.loopbackStatus = status;
        ss.loopbackDetail = detail;
        [ss refreshMetaLabel];
    }];
}

- (void)showWizardAlertTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                                message:message
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"确定", @"OK") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)performBuiltinJITAttach {
    self.builtinBusy = YES;
    self.builtinJitBtn.enabled = NO;
    [self.builtinJitBtn setTitle:MCLoc(@"⏳ 正在内置挂载 JIT...", @"⏳ Attaching Built-in StikJIT...")
                        forState:UIControlStateNormal];

    __weak typeof(self) weakSelf = self;
    [[MCBuiltinJITManager shared] enableJITForCurrentProcessWithStatus:^(NSString *status) {
        weakSelf.statusBadge.text = [NSString stringWithFormat:@"⏳ %@", status];
    } completion:^(BOOL ok, NSString *message) {
        MCJitWizardViewController *ss = weakSelf;
        if (!ss) return;
        ss.builtinBusy = NO;
        ss.builtinJitBtn.enabled = YES;
        [ss.builtinJitBtn setTitle:MCLoc(@"⚡ 一键内置开启 JIT (Built-in StikJIT)", @"⚡ Enable Built-in StikJIT")
                          forState:UIControlStateNormal];
        [ss refreshJitStatus];
        if (!ok) {
            NSString *lower = (message ?: @"").lowercaseString;
            BOOL isWgErr = ([lower containsString:@"[wg_key_mismatch]"] ||
                            [lower containsString:@"[wg_no_traffic]"] ||
                            [lower containsString:@"127.0.0.1:51821"] ||
                            [lower containsString:@"unreachable"] ||
                            [lower containsString:@"超时"] ||
                            [lower containsString:@"timed out"]);
            BOOL isPairErr = (!isWgErr &&
                              ([lower containsString:@"pairing"] ||
                               [lower containsString:@"配对"] ||
                               [lower containsString:@"invalidhostid"] ||
                               [lower containsString:@"pairingrejected"]));
            if (isWgErr) {
                UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"内置开启 JIT 未成功", @"Built-in StikJIT Notice")
                                                                            message:message
                                                                     preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"📤 导出最新 MachBox-LocalJIT.conf 到 WireGuard",
                                                                   @"📤 Export Latest MachBox-LocalJIT.conf")
                                                       style:UIAlertActionStyleDefault
                                                     handler:^(__unused UIAlertAction *a) {
                    [ss tapSetupLocalOfflineWireGuard];
                }]];
                [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"⚙️ 切换 VPN / 局域网中继配置",
                                                                   @"⚙️ Switch VPN / LAN Relay")
                                                       style:UIAlertActionStyleDefault
                                                     handler:^(__unused UIAlertAction *a) {
                    [ss presentWireGuardSetupMenu];
                }]];
                [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"确定", @"OK")
                                                       style:UIAlertActionStyleCancel
                                                     handler:nil]];
                [ss presentViewController:ac animated:YES completion:nil];
            } else if (isPairErr) {
                UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"内置开启 JIT 未成功", @"Built-in StikJIT Notice")
                                                                            message:message
                                                                     preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"📱 重新进行 iOS 27 本机配对",
                                                                   @"📱 Re-pair On-Device (iOS 27)")
                                                       style:UIAlertActionStyleDefault
                                                     handler:^(__unused UIAlertAction *a) {
                    [ss tapStartOnDevicePairing];
                }]];
                [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"确定", @"OK")
                                                       style:UIAlertActionStyleCancel
                                                     handler:nil]];
                [ss presentViewController:ac animated:YES completion:nil];
            } else {
                [ss showWizardAlertTitle:MCLoc(@"内置开启 JIT 未成功", @"Built-in StikJIT Notice") message:message];
            }
        }
    }];
}

- (void)tapEnableBuiltinJIT {
    if (self.builtinBusy) return;
    if (!MCBuiltinJITHelperIsEmbedded()) {
        [self showWizardAlertTitle:MCLoc(@"内置 StikJIT 扩展未找到", @"Built-in StikJIT Missing")
                           message:MCLoc(@"当前安装包未包含 PlugIns/MachBoxJITHelper.appex（可能是部分精简签名工具移除了 App Extension）。请改用「↗ 外部 StikDebug」或「📋 复制 Mac 命令」。",
                                         @"MachBoxJITHelper.appex is missing from PlugIns/. Use external StikDebug or USB LLDB.")];
        return;
    }
    if (!MCKeychainHasJitPairingData()) {
        __weak typeof(self) weakSelf = self;
        NSString *pairMsg = (self.loopbackStatus == MCLoopbackStatusConnected)
            ? MCLoc(@"🟢 回环 VPN 已连通（无需重配 VPN）。\n\n仅因当前安装包（或新签名账号）的钥匙串中尚无配对凭证，完成一次本机配对或导入 pairingFile.plist 后将自动激活 JIT。",
                    @"🟢 Loopback VPN is already connected (no VPN re-setup needed).\n\nThis bundle/Team ID just needs a one-time device pairing file in Keychain; JIT will activate automatically right after pairing.")
            : MCLoc(@"内置 StikJIT 需要先完成一次本机配对或导入 pairingFile.plist（配对后将加密存储在系统钥匙串中，无需再次导入）。",
                    @"Built-in StikJIT needs a device pairing file once (stored securely in Keychain).");
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"尚未保存设备配对文件", @"Pairing File Required")
                                                                    message:pairMsg
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"📱 iOS 27 本机免电脑配对", @"📱 On-Device Pair (iOS 27)")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
            [weakSelf tapStartOnDevicePairing];
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"📂 导入 pairingFile.plist", @"📂 Import pairingFile.plist")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
            [weakSelf tapImportPairingFile];
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"改用外部 StikDebug", @"Use External StikDebug")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
            [weakSelf tapOpenStikDebug];
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
        return;
    }

#if !TARGET_OS_SIMULATOR
    if (self.loopbackStatus != MCLoopbackStatusUnknown && self.loopbackStatus != MCLoopbackStatusConnected) {
        __weak typeof(self) weakSelf = self;
        NSString *detailMsg = self.loopbackDetail.length
            ? self.loopbackDetail
            : MCLoc(@"本地回环 VPN 通道未就绪。", @"Loopback VPN is not ready.");
        NSString *fullMsg = [NSString stringWithFormat:
            MCLoc(@"%@\n\nBuilt-in StikJIT 需要本地回环通道访问调试端口，请先在 sing-box 中启用回环配置（或连接 LocalDevVPN）。",
                  @"%@\n\nBuilt-in StikJIT needs a local loopback tunnel (sing-box loopback profile or LocalDevVPN) before attaching."),
            detailMsg];
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"需先开启回环 VPN", @"Loopback VPN Required")
                                                                    message:fullMsg
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"📤 配置 WireGuard 回环 / 其它 VPN", @"📤 Setup WireGuard / VPN")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
            [weakSelf tapOpenWireGuardRelay];
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"仍然直接开启 JIT", @"Try Anyway")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
            [weakSelf performBuiltinJITAttach];
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
        return;
    }
#endif

    [self performBuiltinJITAttach];
}

- (void)tapPrepareBuiltinDDI {
    if (self.builtinBusy) return;
    if (!MCBuiltinJITHelperIsEmbedded() || !MCKeychainHasJitPairingData()) {
        [self tapEnableBuiltinJIT];
        return;
    }
    self.builtinBusy = YES;
    [self.builtinJitBtn setTitle:MCLoc(@"⏳ 正在检查回环与 DDI...", @"⏳ Checking VPN & DDI...")
                        forState:UIControlStateNormal];
    __weak typeof(self) weakSelf = self;
    [[MCBuiltinJITManager shared] prepareDeviceWithCompletion:^(BOOL ok, NSString *message) {
        MCJitWizardViewController *ss = weakSelf;
        if (!ss) return;
        ss.builtinBusy = NO;
        [ss.builtinJitBtn setTitle:MCLoc(@"⚡ 一键内置开启 JIT (Built-in StikJIT)", @"⚡ Enable Built-in StikJIT")
                          forState:UIControlStateNormal];
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:(ok ? MCLoc(@"✅ 环境与 DDI 就绪", @"✅ DDI Ready") : MCLoc(@"⚠️ 环境预检未通过", @"⚠️ DDI Check Failed"))
                                                                    message:message
                                                             preferredStyle:UIAlertControllerStyleAlert];
        if (!ok) {
            [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"重置 DDI 缓存", @"Reset DDI Cache")
                                                   style:UIAlertActionStyleDestructive
                                                 handler:^(__unused UIAlertAction *a) {
                [[MCBuiltinJITManager shared] resetCachedDDIWithCompletion:^(BOOL rOk, NSString *rMsg) {
                    [ss showWizardAlertTitle:(rOk ? @"DDI Reset" : @"Reset Failed") message:rMsg];
                }];
            }]];
        }
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"确定", @"OK") style:UIAlertActionStyleDefault handler:nil]];
        [ss presentViewController:ac animated:YES completion:nil];
    }];
}

- (void)tapStartOnDevicePairing {
    __weak typeof(self) weakSelf = self;
    [[MCBuiltinJITManager shared] startOnDevicePairingWithStateHandler:^(MCPairingState state,
                                                                         NSString * _Nullable pin,
                                                                         NSString * _Nullable detail) {
        MCJitWizardViewController *ss = weakSelf;
        if (!ss) return;
        [ss refreshMetaLabel];
        if (state == MCPairingStateIdle) {
            ss.pairingBanner.hidden = YES;
            ss.pairingPinLabel.hidden = YES;
            return;
        }
        ss.pairingBanner.hidden = NO;
        if (state == MCPairingStateWaiting) {
            ss.pairingBannerTitle.text = MCLoc(@"📡 配对广播已开启（切勿划掉 MachBox）", @"📡 Pairing Broadcast Active (Keep App Open)");
            ss.pairingBannerDetail.text = detail.length ? detail
                : MCLoc(@"⚠️ 不是去「通用 › VPN与设备管理」点信任！\n"
                        @"① 若弹出「本地网络 / 通知」请点允许，并暂关 Shadowrocket 等全局代理；\n"
                        @"② 保持本窗口广播开启，切到「设置 › 隐私与安全性 › 最底部『开发者模式』」；\n"
                        @"③ 点击「与 MachBox 配对 (Pair with MachBox)」并输入 6 位 PIN 码。",
                        @"⚠️ NOT General › VPN & Device Management › Trust!\n"
                        @"(1) Allow Local Network & Notifications; pause global proxy VPNs.\n"
                        @"(2) Keep MachBox open and go to Settings › Privacy & Security › Developer Mode.\n"
                        @"(3) Tap 'Pair with MachBox' and enter the 6-digit PIN.");
            ss.pairingPinLabel.hidden = YES;
        } else if (state == MCPairingStatePin) {
            ss.pairingBannerTitle.text = MCLoc(@"🔑 请输入以下 6 位配对 PIN 码", @"🔑 Enter 6-Digit Pairing PIN");
            ss.pairingBannerDetail.text = detail ?: @"";
            ss.pairingPinLabel.text = pin ?: @"";
            ss.pairingPinLabel.hidden = NO;
        } else if (state == MCPairingStatePaired) {
            ss.pairingBannerTitle.text = MCLoc(@"✅ 本机配对成功（已存钥匙串）", @"✅ Paired & Saved to Keychain");
            ss.pairingBannerDetail.text = detail ?: @"";
            ss.pairingPinLabel.hidden = YES;
            if (ss.loopbackStatus == MCLoopbackStatusConnected && !ss.jitReady && !ss.builtinBusy) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    MCJitWizardViewController *strongSelf = weakSelf;
                    if (strongSelf && strongSelf.loopbackStatus == MCLoopbackStatusConnected && !strongSelf.jitReady && !strongSelf.builtinBusy) {
                        [strongSelf performBuiltinJITAttach];
                    }
                });
            }
        } else if (state == MCPairingStateFailed) {
            ss.pairingBannerTitle.text = MCLoc(@"⚠️ 本机配对未完成", @"⚠️ On-Device Pairing");
            ss.pairingBannerDetail.text = detail ?: @"";
            ss.pairingPinLabel.hidden = YES;
        }
    }];
}

- (void)tapCancelOnDevicePairing {
    [[MCBuiltinJITManager shared] cancelOnDevicePairing];
    self.pairingBanner.hidden = YES;
    self.pairingPinLabel.hidden = YES;
    [self refreshMetaLabel];
}

- (void)tapImportPairingFile {
    NSArray<UTType *> *types = @[UTTypePropertyList, UTTypeData, UTTypeItem];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *url = urls.firstObject;
    if (!url) return;
    NSError *err = nil;
    if ([[MCBuiltinJITManager shared] importPairingFileFromURL:url error:&err]) {
        [self refreshMetaLabel];
        if (self.loopbackStatus == MCLoopbackStatusConnected && !self.jitReady && !self.builtinBusy) {
            [self performBuiltinJITAttach];
        } else {
            [self showWizardAlertTitle:MCLoc(@"✅ 配对文件已导入钥匙串", @"✅ Pairing File Imported")
                               message:MCLoc(@"已安全保存配对文件！现在只需打开「🌐 回环 VPN」，再点击「⚡ 一键内置开启 JIT」即可。",
                                             @"Pairing file saved in Keychain. Enable Loopback VPN and tap Enable Built-in StikJIT.")];
        }
    } else {
        [self showWizardAlertTitle:MCLoc(@"导入失败", @"Import Failed")
                           message:err.localizedDescription ?: @"Unknown error"];
    }
}

- (void)tapOpenStikDebug {
    NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"com.kurosaki.macprobe";
    NSString *pidStr = [NSString stringWithFormat:@"%d", (int)getpid()];
    NSArray<NSString *> *schemes = @[@"stikdebug", @"stikjit"];
    UIApplication *app = [UIApplication sharedApplication];

    NSURL *chosenURL = nil;
    for (NSString *sch in schemes) {
        NSURLComponents *comp = [NSURLComponents new];
        comp.scheme = sch;
        comp.host = @"enable-jit";
        comp.queryItems = @[
            [NSURLQueryItem queryItemWithName:@"bundle-id" value:bid],
            [NSURLQueryItem queryItemWithName:@"pid" value:pidStr],
        ];
        NSURL *cand = comp.URL;
        if (cand && [app canOpenURL:cand]) {
            chosenURL = cand;
            break;
        }
    }

    if (!chosenURL) {
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"未检测到外部 StikDebug", @"External StikDebug Not Installed")
                                                                    message:MCLoc(@"StikDebug 已从 App Store 全区下架；MachBox 现已直接内置 StikJIT 扩展，请优先使用上方绿色「⚡ 一键内置开启 JIT」，或前往 GitHub 下载旧版侧载 / 复制 Mac USB 调试命令。",
                                                                                  @"StikDebug was removed from the App Store, and MachBox already embeds Built-in StikJIT above. Alternatively download from GitHub or copy the USB LLDB command.")
                                                             preferredStyle:UIAlertControllerStyleAlert];
        __weak typeof(self) weakSelf = self;
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"使用内置 StikJIT (推荐)", @"Use Built-in StikJIT (Recommended)")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
            [weakSelf tapEnableBuiltinJIT];
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"查看 StikDebug GitHub 发布页", @"Open StikDebug GitHub Releases")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
            NSURL *ghURL = [NSURL URLWithString:@"https://github.com/StikDebug/StikDebug/releases/latest"];
            if (ghURL) [app openURL:ghURL options:@{} completionHandler:nil];
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"复制电脑 USB 开启命令", @"Copy USB LLDB Command")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
            [weakSelf tapCopyDebugCommand];
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
        return;
    }

    __weak typeof(self) weakSelf = self;
    [app openURL:chosenURL options:@{} completionHandler:^(BOOL success) {
        if (!success) {
            UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"跳转 StikDebug 失败", @"Failed to Open StikDebug")
                                                                        message:MCLoc(@"系统拒绝打开 StikDebug 链接，建议直接使用内置 StikJIT 或手动切换。",
                                                                                      @"iOS declined opening the StikDebug URL. Try Built-in StikJIT above.")
                                                                 preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"确定", @"OK") style:UIAlertActionStyleDefault handler:nil]];
            [weakSelf presentViewController:ac animated:YES completion:nil];
        }
    }];
}

- (void)shareSingBoxLoopbackProfile {
    NSURL *fileURL = MCWriteSingBoxLoopbackProfileTempFile();
    if (!fileURL) {
        [self showWizardAlertTitle:MCLoc(@"生成配置失败", @"Export Failed")
                           message:MCLoc(@"无法生成临时 sing-box 回环配置文件，请改用「复制配置 JSON」。",
                                         @"Could not write temp sing-box profile; copy the JSON instead.")];
        return;
    }
    UIActivityViewController *av = [[UIActivityViewController alloc] initWithActivityItems:@[fileURL]
                                                                     applicationActivities:nil];
    UIPopoverPresentationController *pop = av.popoverPresentationController;
    if (pop) {
        pop.sourceView = self.vpnBtn ?: self.view;
        pop.sourceRect = self.vpnBtn ? self.vpnBtn.bounds : CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    }
    [self presentViewController:av animated:YES completion:nil];
}

- (void)copySingBoxLoopbackProfile {
    UIPasteboard.generalPasteboard.string = MCSingBoxLoopbackProfileJSON();
    [self showWizardAlertTitle:MCLoc(@"✅ 已复制 sing-box 回环配置", @"✅ Copied sing-box Profile")
                       message:MCLoc(@"已将极简本地回环配置 JSON 复制到剪贴板（仅路由 10.7.0.1/32，不影响正常上网）。\n\n"
                                     "操作步骤：\n"
                                     "1. 打开 sing-box → 配置 → 新建本地配置\n"
                                     "2. 全选并清空编辑器里默认的 {}，再粘贴覆盖并保存开启\n"
                                     "3. 切回 MachBox 看到「🟢 VPN已通」后点开启 JIT 即可。",
                                     @"Copied sing-box local loopback JSON to clipboard (routes 10.7.0.1/32 only).\n\n"
                                     "1. Open sing-box -> Profiles -> Create Local\n"
                                     "2. Paste JSON, save, and enable VPN\n"
                                     "3. Return to MachBox until '🟢 VPN Ready' appears.")];
}

- (void)tapOpenP2PJitHelper {
    MCP2PJitHelperViewController *vc = [MCP2PJitHelperViewController new];
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)presentWireGuardConfShare:(NSString *)confText localMode:(BOOL)localMode {
    NSURL *fileURL = localMode ? MCWriteLocalWireGuardConfTempFile(confText) : MCWriteWireGuardConfTempFile(confText);
    if (!fileURL) {
        UIPasteboard.generalPasteboard.string = confText;
        [self showWizardAlertTitle:MCLoc(@"✅ 已复制 WireGuard 配置", @"✅ Copied WireGuard Config")
                           message:MCLoc(@"请打开 WireGuard → 从剪贴板或文件创建隧道。",
                                         @"Open WireGuard and import from clipboard or file.")];
        return;
    }
    UIActivityViewController *av = [[UIActivityViewController alloc] initWithActivityItems:@[fileURL]
                                                                     applicationActivities:nil];
    UIPopoverPresentationController *pop = av.popoverPresentationController;
    if (pop) {
        pop.sourceView = self.vpnBtn ?: self.view;
        pop.sourceRect = self.vpnBtn ? self.vpnBtn.bounds : CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    }
    [self presentViewController:av animated:YES completion:nil];
}

- (void)presentWireGuardConfShare:(NSString *)confText {
    [self presentWireGuardConfShare:confText localMode:NO];
}

- (void)tapSetupLocalOfflineWireGuard {
    NSError *err = nil;
    NSString *confText = [[MCBuiltinJITManager shared] generateOrLoadLocalWireGuardConf:&err];
    if (!confText.length) {
        [self showWizardAlertTitle:MCLoc(@"生成单机 WireGuard 配置失败", @"Local WG Error")
                           message:err.localizedDescription ?: @"Unknown error"];
        return;
    }
    [MCBuiltinJITManager shared].localWireGuardEnabled = YES;
    [NSUserDefaults.standardUserDefaults setObject:confText forKey:kMCLastWgConfKey];
    [self refreshJitStatus];

    __weak typeof(self) weakSelf = self;
    NSString *msg = MCLoc(
        @"已启用「本机单机回环模式」(127.0.0.1:51821)：\n"
        "• 完全离线运行，无需 Mac mini、电脑或公网服务器；\n"
        "• UDP 反射器仅在激活 JIT 的几秒内于辅助扩展中临时启动，游戏期 0 常驻后台；\n"
        "• 请导出 MachBox-LocalJIT.conf 到官方 WireGuard App 导入并开启隧道（仅拦截 10.7.0.1/32）。",
        @"Offline Single-Device Loopback enabled (127.0.0.1:51821):\n"
        "• Zero companion PC or server required;\n"
        "• Export MachBox-LocalJIT.conf to the official WireGuard app and turn the tunnel ON (routes 10.7.0.1/32 only).");
    UIAlertController *doneAc = [UIAlertController alertControllerWithTitle:MCLoc(@"⚡ 本机单机 WireGuard 已就绪", @"⚡ Offline Local WG Ready")
                                                                    message:msg
                                                             preferredStyle:UIAlertControllerStyleAlert];
    [doneAc addAction:[UIAlertAction actionWithTitle:MCLoc(@"📤 拷贝 MachBox-LocalJIT.conf 到 WireGuard", @"📤 Share MachBox-LocalJIT.conf")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
        [weakSelf presentWireGuardConfShare:confText localMode:YES];
    }]];
    [doneAc addAction:[UIAlertAction actionWithTitle:MCLoc(@"📱 生成扫描二维码", @"📱 Show QR Code")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
        [weakSelf presentWireGuardQRCode:confText];
    }]];
    [doneAc addAction:[UIAlertAction actionWithTitle:MCLoc(@"🔄 轮换密钥并重新生成", @"🔄 Rotate Keys")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
        NSError *rErr = nil;
        NSString *newConf = [[MCBuiltinJITManager shared] regenerateLocalWireGuardConf:&rErr];
        if (newConf.length) {
            [NSUserDefaults.standardUserDefaults setObject:newConf forKey:kMCLastWgConfKey];
            [weakSelf presentWireGuardConfShare:newConf localMode:YES];
        } else {
            [weakSelf showWizardAlertTitle:MCLoc(@"轮换密钥失败", @"Key Rotation Error")
                               message:rErr.localizedDescription ?: @"Unknown error"];
        }
    }]];
    [doneAc addAction:[UIAlertAction actionWithTitle:MCLoc(@"关闭", @"Close") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:doneAc animated:YES completion:nil];
}

- (void)presentWireGuardQRCode:(NSString *)confText {
    CIFilter *filter = [CIFilter filterWithName:@"CIQRCodeGenerator"];
    NSData *data = [confText dataUsingEncoding:NSUTF8StringEncoding];
    if (!filter || !data.length) return;
    [filter setValue:data forKey:@"inputMessage"];
    [filter setValue:@"M" forKey:@"inputCorrectionLevel"];
    CIImage *ciImg = filter.outputImage;
    if (!ciImg) return;
    UIImage *qrImg = [UIImage imageWithCIImage:[ciImg imageByApplyingTransform:CGAffineTransformMakeScale(8.0, 8.0)]];

    UIViewController *sheet = [UIViewController new];
    sheet.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.10 alpha:1.0];
    UIImageView *iv = [[UIImageView alloc] initWithImage:qrImg];
    iv.translatesAutoresizingMaskIntoConstraints = NO;
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.backgroundColor = UIColor.whiteColor;
    iv.layer.cornerRadius = 12.0;
    iv.clipsToBounds = YES;

    UILabel *lbl = [UILabel new];
    lbl.translatesAutoresizingMaskIntoConstraints = NO;
    lbl.textColor = UIColor.whiteColor;
    lbl.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    lbl.textAlignment = NSTextAlignmentCenter;
    lbl.numberOfLines = 0;
    lbl.text = MCLoc(@"用另一台设备打开 WireGuard 扫此码，或截屏后在 WireGuard「+ → 从照片或文件导入」",
                     @"Scan in WireGuard app (+ -> Create from QR code) or screenshot to import.");

    UIButton *doneBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    doneBtn.translatesAutoresizingMaskIntoConstraints = NO;
    doneBtn.backgroundColor = [UIColor colorWithRed:0.08 green:0.72 blue:0.62 alpha:1.0];
    doneBtn.layer.cornerRadius = 10.0;
    [doneBtn setTitle:MCLoc(@"完成", @"Done") forState:UIControlStateNormal];
    [doneBtn setTitleColor:UIColor.blackColor forState:UIControlStateNormal];
    [doneBtn addTarget:sheet action:@selector(mcDismissModalAnimated) forControlEvents:UIControlEventTouchUpInside];

    [sheet.view addSubview:iv];
    [sheet.view addSubview:lbl];
    [sheet.view addSubview:doneBtn];
    [NSLayoutConstraint activateConstraints:@[
        [iv.centerXAnchor constraintEqualToAnchor:sheet.view.centerXAnchor],
        [iv.centerYAnchor constraintEqualToAnchor:sheet.view.centerYAnchor constant:-28],
        [iv.widthAnchor constraintEqualToConstant:220],
        [iv.heightAnchor constraintEqualToConstant:220],
        [lbl.topAnchor constraintEqualToAnchor:iv.bottomAnchor constant:14],
        [lbl.leadingAnchor constraintEqualToAnchor:sheet.view.safeAreaLayoutGuide.leadingAnchor constant:24],
        [lbl.trailingAnchor constraintEqualToAnchor:sheet.view.safeAreaLayoutGuide.trailingAnchor constant:-24],
        [doneBtn.topAnchor constraintEqualToAnchor:lbl.bottomAnchor constant:16],
        [doneBtn.centerXAnchor constraintEqualToAnchor:sheet.view.centerXAnchor],
        [doneBtn.widthAnchor constraintEqualToConstant:120],
        [doneBtn.heightAnchor constraintEqualToConstant:38],
    ]];
    sheet.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)promptProvisionWireGuardRelay {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"从零凭据 WireGuard 中继获取", @"Provision WireGuard Relay")
                                                                message:MCLoc(@"输入部署了 machbox-wg-relay 的服务端 HTTP 地址（仅反射 10.7.0.1 回环，不传配对文件、不走外网流量）：",
                                                                              @"Enter your machbox-wg-relay HTTP URL (reflects 10.7.0.1 only, zero credentials):")
                                                         preferredStyle:UIAlertControllerStyleAlert];
    NSString *savedUrl = [NSUserDefaults.standardUserDefaults stringForKey:kMCLastWgRelayUrlKey] ?: @"";
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"http://192.168.1.10:8080";
        tf.text = savedUrl;
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        MCAttachKeyboardDismissAccessory(tf);
    }];
    __weak typeof(self) weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"⚡ 立即获取配置", @"⚡ Fetch Config")
                                           style:UIAlertActionStyleDefault
                                         handler:^(__unused UIAlertAction *a) {
        MCJitWizardViewController *ss = weakSelf;
        if (!ss) return;
        NSString *urlStr = ac.textFields[0].text ?: @"";
        [NSUserDefaults.standardUserDefaults setObject:urlStr forKey:kMCLastWgRelayUrlKey];
        ss.statusBadge.text = MCLoc(@"⏳ 正在从中继生成 WireGuard 回环配置...", @"⏳ Provisioning WireGuard config...");
        [[MCBuiltinJITManager shared] provisionWireGuardRelayFromURL:urlStr completion:^(BOOL ok, NSString * _Nullable confText, NSString *message) {
            [ss refreshJitStatus];
            if (!ok || !confText.length) {
                [ss showWizardAlertTitle:MCLoc(@"获取 WireGuard 配置失败", @"Relay Error") message:message];
                return;
            }
            [NSUserDefaults.standardUserDefaults setObject:confText forKey:kMCLastWgConfKey];
            [MCBuiltinJITManager shared].localWireGuardEnabled = NO;
            [ss refreshJitStatus];
            UIAlertController *doneAc = [UIAlertController alertControllerWithTitle:MCLoc(@"✅ WireGuard 回环配置已生成", @"✅ WireGuard Config Ready")
                                                                            message:message
                                                                     preferredStyle:UIAlertControllerStyleAlert];
            [doneAc addAction:[UIAlertAction actionWithTitle:MCLoc(@"📤 导入到 WireGuard (.conf)", @"📤 Share .conf to WireGuard")
                                                       style:UIAlertActionStyleDefault
                                                     handler:^(__unused UIAlertAction *b) {
                [ss presentWireGuardConfShare:confText];
            }]];
            [doneAc addAction:[UIAlertAction actionWithTitle:MCLoc(@"📱 生成扫描二维码", @"📱 Show QR Code")
                                                       style:UIAlertActionStyleDefault
                                                     handler:^(__unused UIAlertAction *b) {
                [ss presentWireGuardQRCode:confText];
            }]];
            [doneAc addAction:[UIAlertAction actionWithTitle:MCLoc(@"📋 复制配置文本", @"📋 Copy Config")
                                                       style:UIAlertActionStyleDefault
                                                     handler:^(__unused UIAlertAction *b) {
                UIPasteboard.generalPasteboard.string = confText;
            }]];
            [doneAc addAction:[UIAlertAction actionWithTitle:MCLoc(@"关闭", @"Close") style:UIAlertActionStyleCancel handler:nil]];
            [ss presentViewController:doneAc animated:YES completion:nil];
        }];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)tapOpenWireGuardRelay {
    if (self.loopbackStatus == MCLoopbackStatusConnected) {
        __weak typeof(self) weakSelf = self;
        NSString *msg = [NSString stringWithFormat:
            MCLoc(@"%@\n\n当前本地回环隧道工作正常，无需重新配置或导出 WireGuard 文件。",
                  @"%@\n\nLoopback tunnel is working normally; no re-configuration needed."),
            self.loopbackDetail.length ? self.loopbackDetail : @"10.7.0.2"];
        UIAlertController *statusAc = [UIAlertController alertControllerWithTitle:MCLoc(@"🟢 回环 VPN 已连通", @"🟢 Loopback VPN Connected")
                                                                          message:msg
                                                                   preferredStyle:UIAlertControllerStyleAlert];
        if (MCKeychainHasJitPairingData()) {
            [statusAc addAction:[UIAlertAction actionWithTitle:MCLoc(@"⚡ 立即内置开启 JIT", @"⚡ Enable Built-in StikJIT")
                                                         style:UIAlertActionStyleDefault
                                                       handler:^(__unused UIAlertAction *a) {
                [weakSelf tapEnableBuiltinJIT];
            }]];
        } else {
            [statusAc addAction:[UIAlertAction actionWithTitle:MCLoc(@"📱 去完成一次性本机配对", @"📱 Complete One-Time Pairing")
                                                         style:UIAlertActionStyleDefault
                                                       handler:^(__unused UIAlertAction *a) {
                [weakSelf tapStartOnDevicePairing];
            }]];
        }
        [statusAc addAction:[UIAlertAction actionWithTitle:MCLoc(@"⚙️ 高级：重新导出 / 切换 VPN 配置", @"⚙️ Advanced: Re-export / Switch VPN")
                                                     style:UIAlertActionStyleDefault
                                                   handler:^(__unused UIAlertAction *a) {
            [weakSelf presentWireGuardSetupMenu];
        }]];
        [statusAc addAction:[UIAlertAction actionWithTitle:MCLoc(@"知道了", @"OK") style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:statusAc animated:YES completion:nil];
        return;
    }
    [self presentWireGuardSetupMenu];
}

- (void)presentWireGuardSetupMenu {
    UIApplication *app = [UIApplication sharedApplication];
    BOOL localMode = [MCBuiltinJITManager shared].isLocalWireGuardEnabled;
    NSString *savedConf = [NSUserDefaults.standardUserDefaults stringForKey:kMCLastWgConfKey];
    __weak typeof(self) weakSelf = self;
    NSString *msg = MCLoc(
        @"• 推荐「本机单机 WireGuard 回环」(127.0.0.1:51821)：完全离线免电脑、0 常驻耗电；\n"
        "• 也支持从自建 machbox-wg-relay (局域网 51820) 下发配置。\n"
        "均仅路由 10.7.0.1/32，不传配对文件。",
        @"• Recommended: Offline Local Loopback (127.0.0.1:51821) — zero companion PC required;\n"
        "• Or fetch from a LAN machbox-wg-relay HTTP URL (51820). Routes 10.7.0.1/32 only.");
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"WireGuard 回环配置", @"WireGuard Loopback Setup")
                                                                message:msg
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"⚡ 本机单机 WireGuard 回环（免电脑 / 离线可用）", @"⚡ Offline Local WireGuard (Zero PC)")
                                           style:UIAlertActionStyleDefault
                                         handler:^(__unused UIAlertAction *a) {
        [weakSelf tapSetupLocalOfflineWireGuard];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"📡 从局域网中继地址获取配置 (51820)", @"📡 Fetch Config from LAN Relay URL")
                                           style:UIAlertActionStyleDefault
                                         handler:^(__unused UIAlertAction *a) {
        [weakSelf promptProvisionWireGuardRelay];
    }]];
    if (localMode) {
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"🔁 切回局域网中继 / 其它 VPN 检测模式", @"🔁 Switch to LAN Relay Probe Mode")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
            [MCBuiltinJITManager shared].localWireGuardEnabled = NO;
            [weakSelf refreshJitStatus];
        }]];
    }
    if (savedConf.length) {
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"📤 分享上次配置到 WireGuard (.conf)", @"📤 Share Saved .conf")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
            [weakSelf presentWireGuardConfShare:savedConf localMode:localMode];
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"📱 显示上次配置二维码", @"📱 Show Saved QR Code")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
            [weakSelf presentWireGuardQRCode:savedConf];
        }]];
    }
    if (MCWireGuardIsInstalled()) {
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"🌐 打开 WireGuard App", @"🌐 Open WireGuard")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
            NSURL *u = [NSURL URLWithString:@"wireguard://"];
            if (u) [app openURL:u options:@{} completionHandler:nil];
        }]];
    } else {
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"⬇️ 免费下载官方 WireGuard (App Store)", @"⬇️ Get WireGuard (App Store)")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
            [app openURL:MCWireGuardAppStoreURL() options:@{} completionHandler:nil];
        }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"⚙️ 其它方式 (sing-box / LocalDevVPN / 外部 StikDebug)", @"⚙️ Other (sing-box / LocalDevVPN / StikDebug)")
                                           style:UIAlertActionStyleDefault
                                         handler:^(__unused UIAlertAction *a) {
        [weakSelf tapOpenLoopbackVPN];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)tapOpenLoopbackVPN {
    UIApplication *app = [UIApplication sharedApplication];
    if (MCLocalDevVPNIsInstalled() && self.loopbackStatus != MCLoopbackStatusConnected) {
        NSURL *connectURL = MCLocalDevVPNConnectURL();
        if (connectURL) {
            [app openURL:connectURL options:@{} completionHandler:nil];
            return;
        }
    }

    __weak typeof(self) weakSelf = self;
    NSString *msg = MCLoc(
        @"因为苹果要求 VPN 权限且下架了 LocalDevVPN，可通过你手机上的 sing-box 导入极简回环配置替代：\n"
        "• 支持导出 JSON 直接分享到 sing-box，或复制 JSON 粘贴新建本地配置；\n"
        "• 仅路由 10.7.0.1/32 本机回环，不走任何代理服务器（蜂窝数据下请保持连着 Wi-Fi）。",
        @"Share or copy the minimal sing-box loopback JSON profile (routes 10.7.0.1/32 only, no proxy server needed; keep Wi-Fi ON).");
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"配置 sing-box 回环 VPN", @"Setup sing-box Loopback VPN")
                                                                message:msg
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"📤 分享 / 导入到 sing-box (.json)", @"📤 Share JSON to sing-box")
                                           style:UIAlertActionStyleDefault
                                         handler:^(__unused UIAlertAction *a) {
        [weakSelf shareSingBoxLoopbackProfile];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"📋 复制 sing-box 回环配置 JSON", @"📋 Copy sing-box JSON")
                                           style:UIAlertActionStyleDefault
                                         handler:^(__unused UIAlertAction *a) {
        [weakSelf copySingBoxLoopbackProfile];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"⚙️ 打开系统 VPN 设置", @"⚙️ Open iOS VPN Settings")
                                           style:UIAlertActionStyleDefault
                                         handler:^(__unused UIAlertAction *a) {
        NSURL *su = [NSURL URLWithString:UIApplicationOpenSettingsURLString];
        if (su) [app openURL:su options:@{} completionHandler:nil];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"↗ 使用外部 StikDebug", @"↗ External StikDebug")
                                           style:UIAlertActionStyleDefault
                                         handler:^(__unused UIAlertAction *a) {
        [weakSelf tapOpenStikDebug];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"关闭", @"Dismiss") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)tapOpenSystemSettings {
    NSURL *su = [NSURL URLWithString:UIApplicationOpenSettingsURLString];
    if (su) {
        [[UIApplication sharedApplication] openURL:su options:@{} completionHandler:nil];
    }
}

- (void)tapCopyDebugCommand {
    int pid = (int)getpid();
    NSString *cmd = [NSString stringWithFormat:@"lldb --batch -o \"device process attach -p %d\" -o \"process detach\"", pid];
    UIPasteboard.generalPasteboard.string = cmd;
    [self.usbCmdCopyBtn setTitle:[NSString stringWithFormat:MCLoc(@"✓ 已复制 PID %d", @"✓ Copied PID %d"), pid]
                     forState:UIControlStateNormal];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf.usbCmdCopyBtn setTitle:MCLoc(@"📋 复制 Mac 调试命令", @"📋 Copy USB LLDB")
                             forState:UIControlStateNormal];
    });
}

- (void)refreshJitStatus {
    [self refreshMetaLabel];
    [self refreshLoopbackStatus];
    bool enabled = machbox_is_jit_enabled();
    [MCP2PJitTargetAdvertiser.shared updateJitReady:enabled];
    uint32_t flags = machbox_csops_flags();
    self.jitReady = enabled;
    if (enabled) {
        self.statusBadge.backgroundColor = [UIColor colorWithRed:0.11 green:0.35 blue:0.20 alpha:1.0];
        self.statusBadge.textColor = [UIColor colorWithRed:0.46 green:0.96 blue:0.65 alpha:1.0];
        self.launchBtn.enabled = YES;
        self.launchBtn.backgroundColor = [UIColor colorWithRed:0.16 green:0.68 blue:0.38 alpha:1.0];
        [self.launchBtn setTitle:(self.standalonePanelMode
                                  ? MCLoc(@"完成并返回大厅", @"Done · Back to Library")
                                  : MCLoc(@"已就绪，立即启动", @"JIT Ready · Launch"))
                        forState:UIControlStateNormal];
        [self.launchBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        if (!self.standalonePanelMode && self.autoLaunchSwitch.isOn && !self.didAutoTriggerLaunch) {
            self.didAutoTriggerLaunch = YES;
            self.statusBadge.text = [NSString stringWithFormat:MCLoc(@"✅ JIT 已激活 (0x%08x) · 正在自动进入游戏...", @"✅ JIT Active (0x%08x) · Auto-launching..."), flags];
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (weakSelf && weakSelf.jitReady && weakSelf.presentingViewController) {
                    [weakSelf tapLaunch];
                }
            });
        } else if (!self.didAutoTriggerLaunch) {
            self.statusBadge.text = [NSString stringWithFormat:MCLoc(@"✅ JIT 已激活 (CS_DEBUGGED=1 · 0x%08x)", @"✅ JIT Active (CS_DEBUGGED=1 · 0x%08x)"), flags];
        }
    } else {
        self.didAutoTriggerLaunch = NO;
        if (!self.builtinBusy) {
            self.statusBadge.text = [NSString stringWithFormat:MCLoc(@"⏳ 等待 JIT 激活 (CS_DEBUGGED=0 · PID %d)", @"⏳ Waiting for JIT (CS_DEBUGGED=0 · PID %d)"), (int)getpid()];
        }
        self.statusBadge.backgroundColor = [UIColor colorWithRed:0.35 green:0.24 blue:0.08 alpha:1.0];
        self.statusBadge.textColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.35 alpha:1.0];
        self.launchBtn.enabled = NO;
        self.launchBtn.backgroundColor = [UIColor colorWithWhite:0.22 alpha:1.0];
        [self.launchBtn setTitle:MCLoc(@"等待开启 JIT...", @"Waiting for JIT...") forState:UIControlStateNormal];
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
    self.didAutoTriggerLaunch = YES;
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

@implementation UIViewController (MCModalDismissHelper)
- (void)mcDismissModalAnimated {
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

@implementation UINavigationController (MCLicenseDismiss)
- (void)mcDismissLicenseSheet {
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end
