// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "runtime_doctor.h"
#import "builtin_jit.h"
#import "crash_blackbox.h"
#import "diag_ring.h"
#import "jit_probe.h"
#import "keychain_vault.h"
#import "mc_i18n.h"
#import "ondevice_packager.h"
#import "shim_loader.h"
#import "touch_mouse_controller.h"
#import "unified_hud.h"

#import <AVFoundation/AVFoundation.h>
#import <GameController/GameController.h>
#import <QuartzCore/QuartzCore.h>
#import <unistd.h>
#if __has_include(<os/proc.h>)
#import <os/proc.h>
#endif

static NSDictionary *mc_make_check(NSString *cid, NSString *title, NSString *status, NSString *detail) {
    return @{
        @"id": cid ?: @"",
        @"title": title ?: @"",
        @"status": status ?: @"OK",
        @"detail": detail ?: @"",
    };
}

@interface MCRuntimeDoctorViewController ()
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *cardsStack;
@property (nonatomic, strong) UILabel *summaryLabel;
@property (nonatomic, strong) UILabel *toastLabel;
@property (nonatomic, copy) NSDictionary<NSString *, id> *latestReport;
@end

@implementation MCRuntimeDoctorViewController

+ (NSDictionary<NSString *, id> *)runDiagnosticsAndPersistReport {
    NSMutableArray<NSDictionary *> *checks = [NSMutableArray arrayWithCapacity:8];
    MCHostRuntimeDiagSnapshot snap = MCCollectHostRuntimeDiagSnapshot();

    // 1. Memory quota
    uint64_t physBytes = NSProcessInfo.processInfo.physicalMemory;
    double physGB = (double)physBytes / (1024.0 * 1024.0 * 1024.0);
    size_t availBytes = 0;
#if __has_include(<os/proc.h>)
    availBytes = os_proc_available_memory();
#endif
    double availMB = (double)availBytes / (1024.0 * 1024.0);
    double availGB = availMB / 1024.0;
    double ratio = (physBytes > 0) ? ((double)availBytes / (double)physBytes) : 0.0;
    NSString *memStatus = @"OK";
    if (availMB > 0.0 && availMB < 1500.0) {
        memStatus = @"FAIL";
    } else if (availMB > 0.0 && ratio < 0.45 && availMB < 2800.0) {
        memStatus = @"WARN";
    }
    NSString *memDetail = [NSString stringWithFormat:MCLoc(@"可用配额: %.0f MB (%.2f GB) / 物理内存 %.1f GB (%.0f%%) · increased-memory-limit %@",
                                                          @"Available: %.0f MB (%.2f GB) / Physical %.1f GB (%.0f%%) · entitlement %@"),
                           availMB, availGB, physGB, ratio * 100.0,
                           (ratio >= 0.45 || availMB >= 2800.0) ? MCLoc(@"生效", @"active") : MCLoc(@"受限", @"limited")];
    [checks addObject:mc_make_check(@"memory", MCLoc(@"[内存权限] Memory Quota", @"[Memory] Quota & High-Mem"), memStatus, memDetail)];

    // 2. JIT & tunnel
    bool jitEnabled = machbox_is_jit_enabled();
    uint32_t csFlags = machbox_csops_flags();
    pid_t pid = getpid();
    BOOL hasPairing = MCKeychainHasJitPairingData();
    BOOL helperEmbedded = MCBuiltinJITHelperIsEmbedded();
    BOOL localDevInstalled = MCLocalDevVPNIsInstalled();
    BOOL wgInstalled = MCWireGuardIsInstalled();
    NSString *jitStatus = jitEnabled ? @"OK" : ((hasPairing && helperEmbedded) ? @"WARN" : @"WARN");
    if (snap.bootMode == 2 /* BOOT_MODE_X86 */ && !jitEnabled) {
        jitStatus = @"FAIL";
    }
    NSString *jitDetail = [NSString stringWithFormat:MCLoc(@"PID=%d · CS_DEBUGGED=%@ (0x%08x) · 配对文件=%@ · 助手=%@ · VPN(LocalDev=%@/WG=%@)",
                                                          @"PID=%d · CS_DEBUGGED=%@ (0x%08x) · Pairing=%@ · Helper=%@ · VPN(LocalDev=%@/WG=%@)"),
                           (int)pid,
                           jitEnabled ? @"YES" : @"NO",
                           csFlags,
                           hasPairing ? @"YES" : @"NO",
                           helperEmbedded ? @"YES" : @"NO",
                           localDevInstalled ? @"YES" : @"NO",
                           wgInstalled ? @"YES" : @"NO"];
    [checks addObject:mc_make_check(@"jit", MCLoc(@"[JIT 与隧道] StikJIT & Loopback", @"[JIT & Tunnel] CS_DEBUGGED"), jitStatus, jitDetail)];

    // 3. Soft keyboard pipeline
    BOOL hwKbd = (GCKeyboard.coalescedKeyboard != nil);
    BOOL builtinVisible = [[MCUnifiedHUDController shared] isBuiltinKeyboardVisible];
    BOOL hudAttached = [MCUnifiedHUDController isAttached];
    NSString *kbdStatus = @"OK";
    NSString *kbdDetail = nil;
    if (snap.hostActive) {
        BOOL fieldReady = snap.keyboardFieldAttached &&
                          snap.keyboardFieldUserInteractionEnabled &&
                          !snap.keyboardFieldHidden &&
                          snap.keyboardFieldAlpha >= 0.01;
        if (!fieldReady || !snap.windowAttached) {
            kbdStatus = @"FAIL";
        } else if (!snap.windowIsKey || hwKbd) {
            kbdStatus = @"WARN";
        }
        kbdDetail = [NSString stringWithFormat:MCLoc(@"keyWindow=%@ · Field挂载=%@ · userInteraction=%@ · hidden=%@ · 外设压制=%@ · 内置悬浮键盘=%@ (%@)",
                                                     @"keyWindow=%@ · Field=%@ · userInteraction=%@ · hidden=%@ · HWKbd=%@ · BuiltinKbd=%@ (%@)"),
                     snap.windowIsKey ? @"YES" : @"NO",
                     snap.keyboardFieldAttached ? @"YES" : @"NO",
                     snap.keyboardFieldUserInteractionEnabled ? @"YES" : @"NO",
                     snap.keyboardFieldHidden ? @"YES" : @"NO",
                     hwKbd ? @"YES" : @"NO",
                     hudAttached ? @"READY" : @"DETACHED",
                     builtinVisible ? @"SHOWN" : @"STANDBY"];
    } else {
        kbdDetail = [NSString stringWithFormat:MCLoc(@"当前处于大厅/待机态 · 外设压制=%@ · 内置悬浮键盘将在进入游戏时挂载",
                                                     @"Currently in Lobby · HWKbd=%@ · Floating keyboard attaches in-game"),
                     hwKbd ? @"YES" : @"NO"];
    }
    [checks addObject:mc_make_check(@"keyboard", MCLoc(@"[软键盘链路] System + 250ms Fallback", @"[Keyboard] Pipeline & Fallback"), kbdStatus, kbdDetail)];

    // 4. Display & touch alignment
    NSString *dispStatus = @"OK";
    NSString *dispDetail = nil;
    if (snap.hostActive && snap.containerBounds.size.width > 1.0 && snap.metalViewFrame.size.width > 1.0) {
        CGFloat leftMargin = snap.metalViewFrame.origin.x;
        CGFloat rightMargin = snap.containerBounds.size.width - CGRectGetMaxX(snap.metalViewFrame);
        CGFloat symDiff = fabs(leftMargin - rightMargin);
        CGFloat metalAspect = snap.metalViewFrame.size.width / MAX(1.0, snap.metalViewFrame.size.height);
        CGFloat guestAspect = (snap.guestSize.height > 1.0) ? (snap.guestSize.width / snap.guestSize.height) : metalAspect;
        CGFloat aspectErrPct = fabs(metalAspect - guestAspect) / MAX(0.01, guestAspect) * 100.0;
        if (symDiff > 4.0 || aspectErrPct >= 2.0) {
            dispStatus = @"FAIL";
        } else if (symDiff > 2.0) {
            dispStatus = @"WARN";
        }
        dispDetail = [NSString stringWithFormat:MCLoc(@"容器 %.0fx%.0f · MetalView (%.0f,%.0f %.0fx%.0f) · 客体 %.0fx%.0f · 居中偏差 %.1fpt · 比例误差 %.2f%% · 触屏=%@",
                                                      @"Bounds %.0fx%.0f · Metal (%.0f,%.0f %.0fx%.0f) · Guest %.0fx%.0f · CenterDiff %.1fpt · AspectErr %.2f%% · Touch=%@"),
                      snap.containerBounds.size.width, snap.containerBounds.size.height,
                      snap.metalViewFrame.origin.x, snap.metalViewFrame.origin.y,
                      snap.metalViewFrame.size.width, snap.metalViewFrame.size.height,
                      snap.guestSize.width, snap.guestSize.height,
                      symDiff, aspectErrPct,
                      [MCTouchMouseController titleForMode:[MCTouchMouseController shared].mode]];
    } else {
        dispDetail = MCLoc(@"当前处于大厅界面，进入游戏后可实时校验居中与宽高比误差 (<2%)",
                           @"Currently in Lobby; aspect & centering alignment (<2%) verified in-game");
    }
    [checks addObject:mc_make_check(@"display_touch", MCLoc(@"[画面与触控对齐] Viewport & Touch", @"[Display & Touch] Alignment"), dispStatus, dispDetail)];

    // 5. Engines & isolation & .p12
    BOOL shimLoaded = MCShimIsLoaded();
    BOOL madeiraFull = [MCRunnerRegistry isMadeiraFullRuntimeAvailable];
    BOOL hasP12 = MCKeychainHasP12Credentials();
    NSString *engStatus = @"OK";
    if (shimLoaded && snap.madeiraHandleLoaded) {
        engStatus = @"FAIL";
    } else if (!madeiraFull) {
        engStatus = @"WARN";
    }
    NSString *engDetail = [NSString stringWithFormat:MCLoc(@"Shim=%@ · Madeira句柄=%@ (完整运行时=%@) · .p12证书=%@ · 硬链隔离=%@",
                                                          @"Shim=%@ · MadeiraHandle=%@ (FullRuntime=%@) · .p12=%@ · Isolation=%@"),
                           shimLoaded ? @"LOADED" : @"UNLOADED",
                           snap.madeiraHandleLoaded ? @"LOADED" : @"UNLOADED",
                           madeiraFull ? @"READY" : @"STUB",
                           hasP12 ? @"PRESENT" : @"MISSING",
                           (shimLoaded && snap.madeiraHandleLoaded) ? @"VIOLATED" : @"CLEAN"];
    [checks addObject:mc_make_check(@"engines", MCLoc(@"[引擎库与硬链隔离] Dylibs & .p12", @"[Engines & Signing] Isolation"), engStatus, engDetail)];

    // 6. Audio & Controllers
    AVAudioSession *as = [AVAudioSession sharedInstance];
    double sampleRate = as.sampleRate;
    NSString *routePort = as.currentRoute.outputs.firstObject.portName ?: @"None";
    NSUInteger padCount = GCController.controllers.count;
    BOOL ns2Conn = shimLoaded ? ShimNS2IsConnected() : NO;
    NSString *audStatus = (sampleRate > 0.0) ? @"OK" : @"WARN";
    NSString *audDetail = [NSString stringWithFormat:MCLoc(@"音频=%.0f Hz (%@) · 手柄数量=%lu · NS2 BLE=%@",
                                                          @"Audio=%.0f Hz (%@) · GCControllers=%lu · NS2 BLE=%@"),
                           sampleRate, routePort, (unsigned long)padCount, ns2Conn ? @"CONNECTED" : @"IDLE"];
    [checks addObject:mc_make_check(@"audio_input", MCLoc(@"[音频与外设] Audio & Gamepads", @"[Audio & Peripherals] Session"), audStatus, audDetail)];

    // 7. Storage & Incomplete downloads
    NSString *docsDir = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSHomeDirectory();
    NSURL *docsURL = [NSURL fileURLWithPath:docsDir];
    NSNumber *freeCap = nil;
    [docsURL getResourceValue:&freeCap forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil];
    if (!freeCap) {
        NSDictionary *fsAttrs = [NSFileManager.defaultManager attributesOfFileSystemForPath:docsDir error:nil];
        freeCap = fsAttrs[NSFileSystemFreeSize];
    }
    double freeGB = [freeCap doubleValue] / (1024.0 * 1024.0 * 1024.0);
    NSMutableArray<NSString *> *resumes = [NSMutableArray array];
    NSDirectoryEnumerator<NSString *> *de = [NSFileManager.defaultManager enumeratorAtPath:docsDir];
    NSString *rel = nil;
    while ((rel = [de nextObject]) != nil) {
        if ([rel hasSuffix:@".machbox_resume.json"] || [rel hasSuffix:@".resume.json"] || [rel hasSuffix:@".signing_tmp"]) {
            [resumes addObject:rel];
            if (resumes.count >= 8) break;
        }
    }
    NSString *stoStatus = (freeGB > 0.0 && freeGB < 1.0) ? @"FAIL" : ((freeGB < 4.0 || resumes.count > 0) ? @"WARN" : @"OK");
    NSString *stoDetail = [NSString stringWithFormat:MCLoc(@"可用空间: %.2f GB · 未完成下载/暂存文件: %lu 个",
                                                          @"Free Space: %.2f GB · Incomplete/Temp files: %lu"),
                           freeGB, (unsigned long)resumes.count];
    [checks addObject:mc_make_check(@"storage", MCLoc(@"[存储与下载] Disk & Resumes", @"[Storage & Downloads] Free Space"), stoStatus, stoDetail)];

    // 8. Recent WARN/ERR from blackbox + diag_ring
    const char *home = getenv("HOME");
    if (!home || !home[0]) home = ".";
    MachBoxBlackboxRecord bb;
    memset(&bb, 0, sizeof(bb));
    int bbRc = machbox_blackbox_read(home, &bb);
    char ringErrBuf[1536] = {0};
    size_t ringLines = machbox_diag_format_recent(ringErrBuf, sizeof(ringErrBuf), true, 8);
    uint64_t ringTotal = machbox_diag_total_count();
    BOOL hasRecentErr = (ringLines > 0) || (bbRc == 0 && bb.stage != MB_STAGE_NONE && bb.stage != MB_STAGE_06_CLEAN_EXIT && bb.last_error_detail[0] != '\0');
    NSString *errStatus = hasRecentErr ? @"WARN" : @"OK";
    NSMutableString *errDetail = [NSMutableString string];
    if (bbRc == 0 && bb.stage != MB_STAGE_NONE) {
        [errDetail appendFormat:@"Blackbox: stage=%s game=%s err=%s\n",
         bb.stage_name[0] ? bb.stage_name : "none",
         bb.game_id[0] ? bb.game_id : "-",
         bb.last_error_detail[0] ? bb.last_error_detail : "none"];
    } else {
        [errDetail appendString:@"Blackbox: clean\n"];
    }
    if (ringLines > 0) {
        [errDetail appendFormat:@"Ring WARN/ERR (%llu total events):\n%s",
         (unsigned long long)ringTotal, ringErrBuf];
    } else {
        [errDetail appendFormat:@"Ring: 0 WARN/ERR (%llu total events)", (unsigned long long)ringTotal];
    }
    [checks addObject:mc_make_check(@"recent_errors", MCLoc(@"[最近异常] Blackbox & Ring Log", @"[Recent Errors] Blackbox & Ring"), errStatus, errDetail)];

    NSUInteger okCnt = 0, warnCnt = 0, failCnt = 0;
    for (NSDictionary *c in checks) {
        NSString *st = c[@"status"];
        if ([st isEqualToString:@"FAIL"]) failCnt++;
        else if ([st isEqualToString:@"WARN"]) warnCnt++;
        else okCnt++;
    }

    NSDictionary<NSString *, id> *report = @{
        @"schema_version": @(1),
        @"generated_at_unix": @((long long)time(NULL)),
        @"app_version": NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"0.4.1",
        @"bundle_id": NSBundle.mainBundle.bundleIdentifier ?: @"",
        @"summary": @{
            @"ok": @(okCnt),
            @"warn": @(warnCnt),
            @"fail": @(failCnt),
        },
        @"checks": checks,
    };

    NSString *reportPath = [docsDir stringByAppendingPathComponent:@"machbox_doctor_report.json"];
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:nil];
    if (jsonData) {
        [jsonData writeToFile:reportPath atomically:YES];
    }
    return report;
}

+ (NSString *)formatPlainTextReport:(NSDictionary<NSString *, id> *)report {
    NSMutableString *out = [NSMutableString string];
    NSDictionary *sum = report[@"summary"];
    [out appendFormat:@"=== MachBox Runtime Doctor (v%@ · %@) ===\n",
     report[@"app_version"] ?: @"0.4.1",
     report[@"bundle_id"] ?: @""];
    [out appendFormat:@"Summary: OK=%@ WARN=%@ FAIL=%@\n\n",
     sum[@"ok"] ?: @0, sum[@"warn"] ?: @0, sum[@"fail"] ?: @0];
    NSArray<NSDictionary *> *checks = report[@"checks"];
    for (NSDictionary *c in checks) {
        [out appendFormat:@"[%@] %@\n  %@\n",
         c[@"status"] ?: @"OK",
         c[@"title"] ?: @"",
         c[@"detail"] ?: @""];
    }
    return out;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.05 green:0.06 blue:0.09 alpha:1.0];

    UIStackView *header = [UIStackView new];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    header.axis = UILayoutConstraintAxisHorizontal;
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 8.0;
    [self.view addSubview:header];

    UILabel *titleLbl = [UILabel new];
    titleLbl.text = MCLoc(@"🛠 MachBox 运行时自检报告", @"🛠 MachBox Runtime Doctor");
    titleLbl.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    titleLbl.textColor = UIColor.whiteColor;

    UIButton *copyBtn = [self makeTopButton:MCLoc(@"📋 一键复制报告", @"📋 Copy")
                                         bg:[UIColor colorWithRed:0.12 green:0.48 blue:0.46 alpha:1.0]
                                     action:@selector(onTapCopy)];
    UIButton *rerunBtn = [self makeTopButton:MCLoc(@"🔄 重检", @"🔄 Rerun")
                                          bg:[UIColor colorWithWhite:1.0 alpha:0.16]
                                      action:@selector(onTapRerun)];
    UIButton *closeBtn = [self makeTopButton:MCLoc(@"关闭", @"Close")
                                          bg:[UIColor colorWithRed:0.55 green:0.18 blue:0.20 alpha:1.0]
                                      action:@selector(onTapClose)];

    [header addArrangedSubview:titleLbl];
    [header addArrangedSubview:[UIView new]];
    [header addArrangedSubview:copyBtn];
    [header addArrangedSubview:rerunBtn];
    [header addArrangedSubview:closeBtn];

    UILabel *sumLbl = [UILabel new];
    sumLbl.translatesAutoresizingMaskIntoConstraints = NO;
    sumLbl.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightSemibold];
    sumLbl.textColor = [UIColor colorWithRed:0.62 green:0.86 blue:0.95 alpha:1.0];
    [self.view addSubview:sumLbl];
    self.summaryLabel = sumLbl;

    UIScrollView *sv = [UIScrollView new];
    sv.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:sv];
    self.scrollView = sv;

    UIStackView *stack = [UIStackView new];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10.0;
    [sv addSubview:stack];
    self.cardsStack = stack;

    UILabel *toast = [UILabel new];
    toast.translatesAutoresizingMaskIntoConstraints = NO;
    toast.backgroundColor = [UIColor colorWithRed:0.10 green:0.48 blue:0.28 alpha:0.96];
    toast.textColor = UIColor.whiteColor;
    toast.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    toast.textAlignment = NSTextAlignmentCenter;
    toast.layer.cornerRadius = 14.0;
    toast.clipsToBounds = YES;
    toast.hidden = YES;
    [self.view addSubview:toast];
    self.toastLabel = toast;

    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12],
        [header.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:16],
        [header.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-16],

        [sumLbl.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:8],
        [sumLbl.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [sumLbl.trailingAnchor constraintEqualToAnchor:header.trailingAnchor],

        [sv.topAnchor constraintEqualToAnchor:sumLbl.bottomAnchor constant:10],
        [sv.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:16],
        [sv.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-16],
        [sv.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-12],

        [stack.topAnchor constraintEqualToAnchor:sv.contentLayoutGuide.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:sv.contentLayoutGuide.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:sv.contentLayoutGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:sv.contentLayoutGuide.trailingAnchor],
        [stack.widthAnchor constraintEqualToAnchor:sv.frameLayoutGuide.widthAnchor],

        [toast.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [toast.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-18],
        [toast.widthAnchor constraintGreaterThanOrEqualToConstant:190],
        [toast.heightAnchor constraintEqualToConstant:34],
    ]];

    [self reloadReport];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed && self.onDismissRequested) {
        self.onDismissRequested();
    }
}

- (UIButton *)makeTopButton:(NSString *)title bg:(UIColor *)bg action:(SEL)sel {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = title;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(6, 10, 6, 10);
    cfg.baseForegroundColor = UIColor.whiteColor;
    cfg.background.backgroundColor = bg;
    cfg.background.cornerRadius = 9.0;
    cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *inAttr) {
        NSMutableDictionary *d = [inAttr mutableCopy];
        d[NSFontAttributeName] = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
        return d;
    };
    btn.configuration = cfg;
    [btn addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)reloadReport {
    self.latestReport = [MCRuntimeDoctorViewController runDiagnosticsAndPersistReport];
    NSDictionary *sum = self.latestReport[@"summary"];
    self.summaryLabel.text = [NSString stringWithFormat:MCLoc(@"通过 %@ · 警告 %@ · 失败 %@ · 已写入 Documents/machbox_doctor_report.json",
                                                              @"OK %@ · WARN %@ · FAIL %@ · Saved Documents/machbox_doctor_report.json"),
                              sum[@"ok"] ?: @0, sum[@"warn"] ?: @0, sum[@"fail"] ?: @0];

    for (UIView *sub in [self.cardsStack.arrangedSubviews copy]) {
        [self.cardsStack removeArrangedSubview:sub];
        [sub removeFromSuperview];
    }

    NSArray<NSDictionary *> *checks = self.latestReport[@"checks"];
    for (NSDictionary *c in checks) {
        [self.cardsStack addArrangedSubview:[self buildCardForCheck:c]];
    }
}

- (UIView *)buildCardForCheck:(NSDictionary *)c {
    NSString *status = c[@"status"] ?: @"OK";
    UIColor *badgeColor = [status isEqualToString:@"FAIL"]
        ? [UIColor colorWithRed:0.82 green:0.22 blue:0.24 alpha:1.0]
        : ([status isEqualToString:@"WARN"]
            ? [UIColor colorWithRed:0.86 green:0.55 blue:0.12 alpha:1.0]
            : [UIColor colorWithRed:0.14 green:0.65 blue:0.38 alpha:1.0]);

    UIView *card = [UIView new];
    card.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    card.layer.cornerRadius = 12.0;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [badgeColor colorWithAlphaComponent:0.45].CGColor;

    UIStackView *v = [UIStackView new];
    v.translatesAutoresizingMaskIntoConstraints = NO;
    v.axis = UILayoutConstraintAxisVertical;
    v.spacing = 6.0;
    [card addSubview:v];

    UIStackView *top = [UIStackView new];
    top.axis = UILayoutConstraintAxisHorizontal;
    top.spacing = 8.0;
    top.alignment = UIStackViewAlignmentCenter;

    UILabel *badge = [UILabel new];
    badge.text = [NSString stringWithFormat:@" %@ ", status];
    badge.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightBold];
    badge.textColor = UIColor.whiteColor;
    badge.backgroundColor = badgeColor;
    badge.layer.cornerRadius = 5.0;
    badge.clipsToBounds = YES;
    [badge setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *titleLbl = [UILabel new];
    titleLbl.text = c[@"title"] ?: @"";
    titleLbl.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightBold];
    titleLbl.textColor = UIColor.whiteColor;
    titleLbl.numberOfLines = 0;

    [top addArrangedSubview:badge];
    [top addArrangedSubview:titleLbl];

    UILabel *detLbl = [UILabel new];
    detLbl.text = c[@"detail"] ?: @"";
    detLbl.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightRegular];
    detLbl.textColor = [UIColor colorWithWhite:0.86 alpha:0.95];
    detLbl.numberOfLines = 0;

    [v addArrangedSubview:top];
    [v addArrangedSubview:detLbl];

    [NSLayoutConstraint activateConstraints:@[
        [v.topAnchor constraintEqualToAnchor:card.topAnchor constant:10],
        [v.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10],
        [v.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
        [v.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12],
    ]];
    return card;
}

- (void)onTapCopy {
    NSString *txt = [MCRuntimeDoctorViewController formatPlainTextReport:self.latestReport];
    UIPasteboard.generalPasteboard.string = txt;
    self.toastLabel.text = MCLoc(@"  已复制到剪贴板  ", @"  Copied to Clipboard  ");
    self.toastLabel.hidden = NO;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        self.toastLabel.hidden = YES;
    });
}

- (void)onTapRerun {
    [self reloadReport];
}

- (void)onTapClose {
    if (self.onDismissRequested) {
        self.onDismissRequested();
    }
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end
