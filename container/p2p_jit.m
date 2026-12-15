// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "p2p_jit.h"
#import "builtin_jit.h"
#import "jit_probe.h"
#import "keychain_vault.h"
#import "mc_i18n.h"
#import "ui_components.h"

#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <unistd.h>

static NSString *const kMCP2PServiceType = @"_machbox-jit-peer._tcp.";
static NSString *const kMCP2PDeviceIdKey = @"mc_p2p_local_device_id";

NSString *MCP2PLocalDeviceId(void) {
    NSString *existing = [NSUserDefaults.standardUserDefaults stringForKey:kMCP2PDeviceIdKey];
    if (existing.length >= 8) return existing;
    NSString *fresh = NSUUID.UUID.UUIDString;
    [NSUserDefaults.standardUserDefaults setObject:fresh forKey:kMCP2PDeviceIdKey];
    return fresh;
}

NSString * _Nullable MCP2PLocalLanIPv4(void) {
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0 || !list) return nil;

    NSString *wifiIP = nil;
    NSString *hotspotIP = nil;
    NSString *otherIP = nil;

    for (struct ifaddrs *cur = list; cur != NULL; cur = cur->ifa_next) {
        if (!cur->ifa_addr || cur->ifa_addr->sa_family != AF_INET || !cur->ifa_name) continue;
        NSString *name = [NSString stringWithUTF8String:cur->ifa_name];
        if (!name.length || [name hasPrefix:@"lo"]) continue;

        const struct sockaddr_in *sin = (const struct sockaddr_in *)cur->ifa_addr;
        char buf[INET_ADDRSTRLEN] = "";
        if (!inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf))) continue;
        NSString *ip = [NSString stringWithUTF8String:buf];
        if (!ip.length || [ip hasPrefix:@"127."] || [ip hasPrefix:@"169.254."] || [ip hasPrefix:@"10.7."]) {
            continue;
        }
        if ([name isEqualToString:@"en0"] && !wifiIP) {
            wifiIP = ip;
        } else if ([name hasPrefix:@"bridge"] && !hotspotIP) {
            hotspotIP = ip;
        } else if ([name hasPrefix:@"en"] && !otherIP) {
            otherIP = ip;
        }
    }
    freeifaddrs(list);
    return wifiIP ?: (hotspotIP ?: otherIP);
}

@implementation MCP2PJitPeer
@end

#pragma mark - Target Advertiser

@interface MCP2PJitTargetAdvertiser () <NSNetServiceDelegate>
@property (nonatomic, strong, nullable) NSNetService *netService;
@property (nonatomic, assign) int listenFD;
@property (nonatomic, assign) BOOL currentJitReady;
@end

@implementation MCP2PJitTargetAdvertiser

+ (instancetype)shared {
    static MCP2PJitTargetAdvertiser *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[MCP2PJitTargetAdvertiser alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _listenFD = -1;
    }
    return self;
}

- (NSData *)buildTxtDataWithJitReady:(BOOL)jitReady {
    NSString *ip = MCP2PLocalLanIPv4() ?: @"";
    NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"com.kurosaki.macprobe";
    NSString *devName = UIDevice.currentDevice.name ?: @"iOS Device";
    NSInteger major = NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;

    NSDictionary<NSString *, NSData *> *dict = @{
        @"id": [MCP2PLocalDeviceId() dataUsingEncoding:NSUTF8StringEncoding],
        @"name": [devName dataUsingEncoding:NSUTF8StringEncoding],
        @"bid": [bid dataUsingEncoding:NSUTF8StringEncoding],
        @"pid": [[NSString stringWithFormat:@"%d", (int)getpid()] dataUsingEncoding:NSUTF8StringEncoding],
        @"ip": [ip dataUsingEncoding:NSUTF8StringEncoding],
        @"ios": [[NSString stringWithFormat:@"%ld", (long)major] dataUsingEncoding:NSUTF8StringEncoding],
        @"jit": [(jitReady ? @"1" : @"0") dataUsingEncoding:NSUTF8StringEncoding],
    };
    return [NSNetService dataFromTXTRecordDictionary:dict];
}

- (void)startAdvertising {
    dispatch_block_t work = ^{
        if (self.netService) {
            [self.netService setTXTRecordData:[self buildTxtDataWithJitReady:self.currentJitReady]];
            return;
        }
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return;
        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_len = (uint8_t)sizeof(addr);
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_ANY);
        addr.sin_port = htons(0);
        if (bind(fd, (const struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(fd, 1) != 0) {
            close(fd);
            return;
        }
        socklen_t len = sizeof(addr);
        uint16_t port = 49153;
        if (getsockname(fd, (struct sockaddr *)&addr, &len) == 0) {
            port = ntohs(addr.sin_port);
        }
        self.listenFD = fd;

        NSString *svcName = [NSString stringWithFormat:@"MachBox-%@-%d",
                             UIDevice.currentDevice.name ?: @"iOS", (int)(getpid() % 10000)];
        NSNetService *svc = [[NSNetService alloc] initWithDomain:@"local."
                                                            type:kMCP2PServiceType
                                                            name:svcName
                                                            port:(int)port];
        svc.delegate = self;
        [svc setTXTRecordData:[self buildTxtDataWithJitReady:self.currentJitReady]];
        [svc publish];
        self.netService = svc;
        NSLog(@"[p2p-jit] advertising %@ on port %u (ip=%@ pid=%d)", svcName, port, MCP2PLocalLanIPv4() ?: @"?", (int)getpid());
    };
    if (NSThread.isMainThread) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

- (void)updateJitReady:(BOOL)ready {
    self.currentJitReady = ready;
    if (!self.netService) return;
    NSData *txt = [self buildTxtDataWithJitReady:ready];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.netService setTXTRecordData:txt];
    });
}

- (void)stopAdvertising {
    dispatch_block_t work = ^{
        if (self.netService) {
            [self.netService stop];
            self.netService.delegate = nil;
            self.netService = nil;
        }
        if (self.listenFD >= 0) {
            close(self.listenFD);
            self.listenFD = -1;
        }
    };
    if (NSThread.isMainThread) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

- (void)netService:(NSNetService *)sender didNotPublish:(NSDictionary<NSString *, NSNumber *> *)errorDict {
    (void)sender;
    NSLog(@"[p2p-jit] NSNetService publish failed: %@", errorDict);
}

@end

#pragma mark - Helper View Controller

@interface MCP2PJitHelperViewController () <NSNetServiceBrowserDelegate, NSNetServiceDelegate, UITableViewDataSource, UITableViewDelegate, UIDocumentPickerDelegate>
@property (nonatomic, strong, nullable) NSNetServiceBrowser *browser;
@property (nonatomic, strong) NSMutableArray<NSNetService *> *resolvingServices;
@property (nonatomic, strong) NSMutableArray<MCP2PJitPeer *> *peers;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UILabel *selfMetaLabel;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIView *pairingBanner;
@property (nonatomic, strong) UILabel *pairingBannerTitle;
@property (nonatomic, strong) UILabel *pairingBannerDetail;
@property (nonatomic, strong) UILabel *pairingPinLabel;
@property (nonatomic, strong, nullable) MCP2PJitPeer *pendingImportPeer;
@end

@implementation MCP2PJitHelperViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.04 green:0.05 blue:0.08 alpha:0.96];
    self.resolvingServices = [NSMutableArray array];
    self.peers = [NSMutableArray array];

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
    titleLbl.text = MCLoc(@"🤝 双机局域网互助开 JIT (无 VPN)", @"🤝 Dual-Device LAN P2P JIT (No VPN)");

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
    closeBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    closeBtn.layer.cornerRadius = 15.0;
    closeBtn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    [closeBtn setTitle:@"×" forState:UIControlStateNormal];
    [closeBtn setTitleColor:[UIColor colorWithWhite:0.85 alpha:1.0] forState:UIControlStateNormal];
    [closeBtn addTarget:self action:@selector(tapClose) forControlEvents:UIControlEventTouchUpInside];

    UILabel *selfLbl = [UILabel new];
    selfLbl.translatesAutoresizingMaskIntoConstraints = NO;
    selfLbl.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightMedium];
    selfLbl.textColor = [UIColor colorWithRed:0.46 green:0.92 blue:0.80 alpha:1.0];
    selfLbl.text = [NSString stringWithFormat:
        MCLoc(@"本机地址: %@  |  本机 PID: %d  |  在另一台设备打开 MachBox「开启 JIT」页即可自动被发现",
              @"This Device: %@  |  PID: %d  |  Open 'Enable JIT' on target device to advertise"),
        MCP2PLocalLanIPv4() ?: MCLoc(@"未连 Wi-Fi/热点", @"No Wi-Fi/Hotspot"),
        (int)getpid()];
    selfLbl.numberOfLines = 0;
    self.selfMetaLabel = selfLbl;

    UILabel *stLbl = [UILabel new];
    stLbl.translatesAutoresizingMaskIntoConstraints = NO;
    stLbl.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    stLbl.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    stLbl.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    stLbl.layer.cornerRadius = 9.0;
    stLbl.clipsToBounds = YES;
    stLbl.textAlignment = NSTextAlignmentCenter;
    stLbl.text = MCLoc(@"📡 正在扫描同一 Wi-Fi / 热点下的 MachBox 设备...", @"📡 Scanning _machbox-jit-peer._tcp on LAN...");
    stLbl.numberOfLines = 2;
    self.statusLabel = stLbl;

    // Live P2P PIN banner (hidden until pairing requested)
    UIView *pBanner = [UIView new];
    pBanner.translatesAutoresizingMaskIntoConstraints = NO;
    pBanner.hidden = YES;
    pBanner.backgroundColor = [UIColor colorWithRed:0.10 green:0.16 blue:0.24 alpha:1.0];
    pBanner.layer.cornerRadius = 12.0;
    pBanner.layer.borderWidth = 0.8;
    pBanner.layer.borderColor = [UIColor colorWithRed:0.28 green:0.78 blue:0.96 alpha:0.45].CGColor;

    UIStackView *pStack = [UIStackView new];
    pStack.translatesAutoresizingMaskIntoConstraints = NO;
    pStack.axis = UILayoutConstraintAxisVertical;
    pStack.spacing = 4.0;

    UILabel *pTitle = [UILabel new];
    pTitle.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
    pTitle.textColor = [UIColor colorWithRed:0.45 green:0.88 blue:1.0 alpha:1.0];
    pTitle.numberOfLines = 0;

    UILabel *pDetail = [UILabel new];
    pDetail.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    pDetail.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    pDetail.numberOfLines = 0;

    UILabel *pPin = [UILabel new];
    pPin.hidden = YES;
    pPin.font = [UIFont monospacedDigitSystemFontOfSize:28 weight:UIFontWeightHeavy];
    pPin.textColor = [UIColor colorWithRed:0.46 green:0.96 blue:0.65 alpha:1.0];
    pPin.textAlignment = NSTextAlignmentCenter;

    UIButton *pCancelBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    pCancelBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [pCancelBtn setTitle:MCLoc(@"取消无线配对", @"Cancel Pairing") forState:UIControlStateNormal];
    [pCancelBtn setTitleColor:[UIColor colorWithRed:1.0 green:0.55 blue:0.55 alpha:1.0] forState:UIControlStateNormal];
    [pCancelBtn addTarget:self action:@selector(tapCancelPairing) forControlEvents:UIControlEventTouchUpInside];

    [pStack addArrangedSubview:pTitle];
    [pStack addArrangedSubview:pDetail];
    [pStack addArrangedSubview:pPin];
    [pStack addArrangedSubview:pCancelBtn];
    [pBanner addSubview:pStack];
    [NSLayoutConstraint activateConstraints:@[
        [pStack.topAnchor constraintEqualToAnchor:pBanner.topAnchor constant:8],
        [pStack.leadingAnchor constraintEqualToAnchor:pBanner.leadingAnchor constant:12],
        [pStack.trailingAnchor constraintEqualToAnchor:pBanner.trailingAnchor constant:-12],
        [pStack.bottomAnchor constraintEqualToAnchor:pBanner.bottomAnchor constant:-8],
    ]];
    self.pairingBanner = pBanner;
    self.pairingBannerTitle = pTitle;
    self.pairingBannerDetail = pDetail;
    self.pairingPinLabel = pPin;

    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    tv.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.03];
    tv.layer.cornerRadius = 12.0;
    tv.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    tv.dataSource = self;
    tv.delegate = self;
    tv.rowHeight = 58.0;
    self.tableView = tv;

    UIButton *rescanBtn = [self buildActionPill:MCLoc(@"🔄 重新扫描", @"🔄 Rescan") action:@selector(tapRescan)];
    UIButton *manualBtn = [self buildActionPill:MCLoc(@"➕ 手动输入 IP / PID", @"➕ Manual IP / PID") action:@selector(tapManualPeer)];
    UIButton *backBtn = [self buildActionPill:MCLoc(@"返回", @"Close") action:@selector(tapClose)];

    UIStackView *footer = [[UIStackView alloc] initWithArrangedSubviews:@[rescanBtn, manualBtn, backBtn]];
    footer.translatesAutoresizingMaskIntoConstraints = NO;
    footer.axis = UILayoutConstraintAxisHorizontal;
    footer.distribution = UIStackViewDistributionFillEqually;
    footer.spacing = 8.0;

    UIStackView *vStack = [[UIStackView alloc] initWithArrangedSubviews:@[selfLbl, stLbl, pBanner, tv]];
    vStack.translatesAutoresizingMaskIntoConstraints = NO;
    vStack.axis = UILayoutConstraintAxisVertical;
    vStack.spacing = 8.0;
    [stLbl.heightAnchor constraintEqualToConstant:32].active = YES;

    [card addSubview:titleLbl];
    [card addSubview:closeBtn];
    [card addSubview:vStack];
    [card addSubview:footer];

    NSLayoutConstraint *prefH = [card.heightAnchor constraintEqualToConstant:470];
    prefH.priority = UILayoutPriorityDefaultHigh;

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:16],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-16],
        [card.topAnchor constraintGreaterThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
        [card.bottomAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-8],
        [card.widthAnchor constraintLessThanOrEqualToConstant:620],
        [card.widthAnchor constraintGreaterThanOrEqualToConstant:340],
        prefH,

        [titleLbl.topAnchor constraintEqualToAnchor:card.topAnchor constant:16],
        [titleLbl.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [titleLbl.trailingAnchor constraintLessThanOrEqualToAnchor:closeBtn.leadingAnchor constant:-10],

        [closeBtn.centerYAnchor constraintEqualToAnchor:titleLbl.centerYAnchor],
        [closeBtn.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
        [closeBtn.widthAnchor constraintEqualToConstant:30],
        [closeBtn.heightAnchor constraintEqualToConstant:30],

        [vStack.topAnchor constraintEqualToAnchor:titleLbl.bottomAnchor constant:10],
        [vStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [vStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
        [vStack.bottomAnchor constraintEqualToAnchor:footer.topAnchor constant:-12],

        [footer.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [footer.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
        [footer.heightAnchor constraintEqualToConstant:38],
        [footer.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16],
    ]];
}

- (UIButton *)buildActionPill:(NSString *)title action:(SEL)sel {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.09];
    btn.layer.cornerRadius = 10.0;
    btn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    btn.titleLabel.adjustsFontSizeToFitWidth = YES;
    btn.titleLabel.minimumScaleFactor = 0.78;
    [btn setTitle:title forState:UIControlStateNormal];
    [btn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [btn addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self startDiscovery];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopDiscovery];
}

- (void)startDiscovery {
    [self stopDiscovery];
    [self.peers removeAllObjects];
    [self.tableView reloadData];
    self.statusLabel.text = MCLoc(@"📡 正在扫描同一 Wi-Fi / 热点下的 MachBox 设备...",
                                  @"📡 Scanning _machbox-jit-peer._tcp on LAN...");

    NSNetServiceBrowser *b = [[NSNetServiceBrowser alloc] init];
    b.delegate = self;
    [b searchForServicesOfType:kMCP2PServiceType inDomain:@"local."];
    self.browser = b;
}

- (void)stopDiscovery {
    [self.browser stop];
    self.browser.delegate = nil;
    self.browser = nil;
    for (NSNetService *s in self.resolvingServices) {
        [s stop];
        s.delegate = nil;
    }
    [self.resolvingServices removeAllObjects];
}

- (void)tapRescan {
    self.selfMetaLabel.text = [NSString stringWithFormat:
        MCLoc(@"本机地址: %@  |  本机 PID: %d  |  在另一台设备打开 MachBox「开启 JIT」页即可自动被发现",
              @"This Device: %@  |  PID: %d  |  Open 'Enable JIT' on target device to advertise"),
        MCP2PLocalLanIPv4() ?: MCLoc(@"未连 Wi-Fi/热点", @"No Wi-Fi/Hotspot"),
        (int)getpid()];
    [self startDiscovery];
}

- (void)tapClose {
    if (MCBuiltinJITManager.shared.isPairingActive) {
        [MCBuiltinJITManager.shared cancelOnDevicePairing];
    }
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)tapCancelPairing {
    [MCBuiltinJITManager.shared cancelOnDevicePairing];
    self.pairingBanner.hidden = YES;
    self.pairingPinLabel.hidden = YES;
}

- (void)tapManualPeer {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"手动连接对端设备", @"Manual LAN Peer")
                                                                message:MCLoc(@"输入另一台设备「开启 JIT」页显示的 LAN IP 与 PID（无需 VPN）：",
                                                                              @"Enter target device's LAN IP and PID shown on its JIT wizard:")
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"192.168.x.x";
        tf.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
        MCAttachKeyboardDismissAccessory(tf);
    }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"PID (e.g. 12345)";
        tf.keyboardType = UIKeyboardTypeNumberPad;
        MCAttachKeyboardDismissAccessory(tf);
    }];
    __weak typeof(self) weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"添加并操作", @"Add Peer")
                                           style:UIAlertActionStyleDefault
                                         handler:^(__unused UIAlertAction *a) {
        MCP2PJitHelperViewController *ss = weakSelf;
        if (!ss) return;
        NSString *ip = [ac.textFields[0].text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        int32_t pid = [ac.textFields[1].text intValue];
        if (!ip.length || pid <= 0) {
            [ss showSimpleAlertTitle:MCLoc(@"输入无效", @"Invalid Input")
                             message:MCLoc(@"请填写正确的 IPv4 地址和正整数 PID。", @"Provide a valid IPv4 address and PID.")];
            return;
        }
        MCP2PJitPeer *p = [MCP2PJitPeer new];
        p.deviceId = [NSString stringWithFormat:@"manual_%@", [ip stringByReplacingOccurrencesOfString:@"." withString:@"_"]];
        p.deviceName = [NSString stringWithFormat:@"手动设备 (%@)", ip];
        p.ipAddress = ip;
        p.bundleId = @"manual";
        p.pid = pid;
        p.iosMajor = 27;
        p.manualEntry = YES;

        NSUInteger idx = [ss.peers indexOfObjectPassingTest:^BOOL(MCP2PJitPeer *obj, __unused NSUInteger i, __unused BOOL *stop) {
            return [obj.deviceId isEqualToString:p.deviceId];
        }];
        if (idx != NSNotFound) {
            [ss.peers replaceObjectAtIndex:idx withObject:p];
        } else {
            [ss.peers addObject:p];
        }
        [ss.tableView reloadData];
        [ss presentActionsForPeer:p];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)showSimpleAlertTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                                message:message
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"确定", @"OK") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

#pragma mark - NSNetServiceBrowserDelegate / NSNetServiceDelegate

- (void)netServiceBrowser:(NSNetServiceBrowser *)browser didFindService:(NSNetService *)service moreComing:(BOOL)moreComing {
    (void)browser; (void)moreComing;
    if (![self.resolvingServices containsObject:service]) {
        [self.resolvingServices addObject:service];
        service.delegate = self;
        [service resolveWithTimeout:5.0];
    }
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)browser didRemoveService:(NSNetService *)service moreComing:(BOOL)moreComing {
    (void)browser; (void)moreComing;
    NSData *txtData = service.TXTRecordData;
    NSDictionary *dict = txtData ? [NSNetService dictionaryFromTXTRecordData:txtData] : nil;
    NSData *idData = dict[@"id"];
    NSString *devId = idData ? [[NSString alloc] initWithData:idData encoding:NSUTF8StringEncoding] : nil;
    if (devId.length) {
        [self.peers removeObjectsInArray:[self.peers filteredArrayUsingPredicate:
            [NSPredicate predicateWithBlock:^BOOL(MCP2PJitPeer *p, __unused NSDictionary *b) {
                return !p.manualEntry && [p.deviceId isEqualToString:devId];
            }]]];
        [self.tableView reloadData];
    }
}

- (void)netService:(NSNetService *)sender didUpdateTXTRecordData:(NSData *)data {
    (void)data;
    [self netServiceDidResolveAddress:sender];
}

- (void)netServiceDidResolveAddress:(NSNetService *)sender {
    NSDictionary<NSString *, NSData *> *txt = sender.TXTRecordData
        ? [NSNetService dictionaryFromTXTRecordData:sender.TXTRecordData]
        : @{};
    NSString * (^txtStr)(NSString *) = ^NSString *(NSString *k) {
        NSData *d = txt[k];
        return d.length ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
    };

    NSString *devId = txtStr(@"id");
    if (!devId.length || [devId isEqualToString:MCP2PLocalDeviceId()]) {
        return; // ignore self
    }

    NSString *ip = txtStr(@"ip");
    if (!ip.length) {
        for (NSData *addrData in sender.addresses) {
            const struct sockaddr *sa = (const struct sockaddr *)addrData.bytes;
            if (sa && sa->sa_family == AF_INET && addrData.length >= sizeof(struct sockaddr_in)) {
                const struct sockaddr_in *sin = (const struct sockaddr_in *)sa;
                char buf[INET_ADDRSTRLEN] = "";
                if (inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf))) {
                    NSString *cand = [NSString stringWithUTF8String:buf];
                    if (cand.length && ![cand hasPrefix:@"127."]) {
                        ip = cand;
                        break;
                    }
                }
            }
        }
    }
    if (!ip.length) return;

    MCP2PJitPeer *peer = [MCP2PJitPeer new];
    peer.deviceId = devId;
    peer.deviceName = txtStr(@"name") ?: sender.name;
    peer.ipAddress = ip;
    peer.bundleId = txtStr(@"bid") ?: @"unknown";
    peer.pid = [txtStr(@"pid") intValue];
    peer.iosMajor = [txtStr(@"ios") integerValue];
    peer.jitReady = [txtStr(@"jit") isEqualToString:@"1"];

    NSUInteger idx = [self.peers indexOfObjectPassingTest:^BOOL(MCP2PJitPeer *obj, __unused NSUInteger i, __unused BOOL *stop) {
        return [obj.deviceId isEqualToString:peer.deviceId];
    }];
    if (idx != NSNotFound) {
        [self.peers replaceObjectAtIndex:idx withObject:peer];
    } else {
        [self.peers addObject:peer];
    }
    self.statusLabel.text = [NSString stringWithFormat:
        MCLoc(@"✅ 已发现 %lu 台同局域网 MachBox 设备（点击设备操作）", @"✅ Found %lu LAN peer(s) (tap to manage)"),
        (unsigned long)self.peers.count];
    [self.tableView reloadData];
}

#pragma mark - UITableView

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return (NSInteger)self.peers.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"peer"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"peer"];
        cell.backgroundColor = UIColor.clearColor;
        cell.textLabel.textColor = UIColor.whiteColor;
        cell.textLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
        cell.detailTextLabel.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightRegular];
    }
    MCP2PJitPeer *p = self.peers[(NSUInteger)indexPath.row];
    BOOL paired = MCKeychainHasPeerJitPairingData(p.deviceId);
    NSString *jitTag = p.jitReady ? @"⚡ JIT已开" : @"⏳ 待开JIT";
    cell.textLabel.text = [NSString stringWithFormat:@"%@ · %@ · %@",
                           p.deviceName,
                           paired ? MCLoc(@"🟢 已配对", @"🟢 Paired") : MCLoc(@"🟡 未配对", @"🟡 Unpaired"),
                           jitTag];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"IP: %@  |  PID: %d  |  iOS %ld",
                                 p.ipAddress, p.pid, (long)p.iosMajor];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    MCP2PJitPeer *peer = self.peers[(NSUInteger)indexPath.row];
    [self presentActionsForPeer:peer];
}

#pragma mark - Peer Actions

- (void)presentActionsForPeer:(MCP2PJitPeer *)peer {
    NSData *pairingData = MCKeychainLoadPeerJitPairingData(peer.deviceId);
    NSString *msg = [NSString stringWithFormat:@"%@ (%@ · PID %d)\n%@",
                     peer.deviceName, peer.ipAddress, peer.pid,
                     pairingData.length
                         ? MCLoc(@"🟢 本机钥匙串已有该设备的配对证书，可直接无 VPN 开启 JIT。",
                                 @"🟢 Pairing file ready in Keychain. Ready for zero-VPN LAN JIT.")
                         : MCLoc(@"🟡 首次助战需先无线配对对方（iOS 27），或导入对方的 pairingFile.plist。",
                                 @"🟡 First time: pair with target wirelessly (iOS 27) or import their pairing file.")];

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:peer.deviceName
                                                                message:msg
                                                         preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    if (pairingData.length) {
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"⚡ 一键为对方开启 JIT (无 VPN)", @"⚡ Enable Peer JIT (No VPN)")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
            [weakSelf triggerRemoteJITForPeer:peer pairingData:pairingData];
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"🔧 检查连通性 / 预挂载 DDI", @"🔧 Prepare Peer DDI")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
            [weakSelf triggerRemotePrepareForPeer:peer pairingData:pairingData];
        }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"📱 无线配对对方 (iOS 27)", @"📱 Wireless Pair Target (iOS 27)")
                                           style:UIAlertActionStyleDefault
                                         handler:^(__unused UIAlertAction *a) {
        [weakSelf startWirelessPairForPeer:peer];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"📂 导入对方配对文件", @"📂 Import Peer Pairing File")
                                           style:UIAlertActionStyleDefault
                                         handler:^(__unused UIAlertAction *a) {
        MCP2PJitHelperViewController *ss = weakSelf;
        if (!ss) return;
        ss.pendingImportPeer = peer;
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
            initForOpeningContentTypes:@[UTTypePropertyList, UTTypeData, UTTypeItem] asCopy:YES];
        picker.delegate = ss;
        [ss presentViewController:picker animated:YES completion:nil];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)startWirelessPairForPeer:(MCP2PJitPeer *)peer {
    __weak typeof(self) weakSelf = self;
    [[MCBuiltinJITManager shared] startOnDevicePairingWithHostName:@"MachBox-Peer"
                                                      saveAsPeerId:peer.deviceId
                                                      stateHandler:^(MCPairingState state,
                                                                     NSString * _Nullable pin,
                                                                     NSString * _Nullable detail) {
        MCP2PJitHelperViewController *ss = weakSelf;
        if (!ss) return;
        [ss.tableView reloadData];
        if (state == MCPairingStateIdle) {
            ss.pairingBanner.hidden = YES;
            ss.pairingPinLabel.hidden = YES;
            return;
        }
        ss.pairingBanner.hidden = NO;
        if (state == MCPairingStateWaiting) {
            ss.pairingBannerTitle.text = MCLoc(@"📡 等待目标设备发起配对 (设置 › 开发者模式 › 与 MachBox-Peer 配对)...",
                                               @"📡 Waiting for target device (Settings › Developer Mode › Pair with MachBox-Peer)...");
            ss.pairingBannerDetail.text = detail ?: @"";
            ss.pairingPinLabel.hidden = YES;
        } else if (state == MCPairingStatePin) {
            ss.pairingBannerTitle.text = MCLoc(@"🔑 请在目标设备上输入本机显示的 6 位 PIN 码",
                                               @"🔑 Enter this 6-digit PIN on the TARGET device");
            ss.pairingBannerDetail.text = detail ?: @"";
            ss.pairingPinLabel.text = pin ?: @"";
            ss.pairingPinLabel.hidden = NO;
        } else if (state == MCPairingStatePaired) {
            ss.pairingBannerTitle.text = MCLoc(@"✅ 对端无线配对成功！现可点击列表设备开启 JIT",
                                               @"✅ Peer Paired! Tap device below to enable JIT");
            ss.pairingBannerDetail.text = detail ?: @"";
            ss.pairingPinLabel.hidden = YES;
        } else if (state == MCPairingStateFailed) {
            ss.pairingBannerTitle.text = MCLoc(@"⚠️ 无线配对未完成", @"⚠️ Pairing Failed");
            ss.pairingBannerDetail.text = detail ?: @"";
            ss.pairingPinLabel.hidden = YES;
        }
    }];
}

- (void)triggerRemotePrepareForPeer:(MCP2PJitPeer *)peer pairingData:(NSData *)pairingData {
    self.statusLabel.text = [NSString stringWithFormat:MCLoc(@"⏳ 正在校验并挂载 DDI (%@)...", @"⏳ Preparing DDI on %@..."), peer.ipAddress];
    __weak typeof(self) weakSelf = self;
    [[MCBuiltinJITManager shared] prepareRemoteDeviceAtAddress:peer.ipAddress
                                                       rsdPort:49152
                                                   pairingData:pairingData
                                                    completion:^(BOOL ok, NSString *message) {
        MCP2PJitHelperViewController *ss = weakSelf;
        if (!ss) return;
        ss.statusLabel.text = ok ? MCLoc(@"✅ 对端 DDI 就绪", @"✅ Peer DDI ready") : MCLoc(@"⚠️ 对端 DDI 失败", @"⚠️ Peer DDI failed");
        [ss showSimpleAlertTitle:(ok ? MCLoc(@"✅ 对端设备就绪", @"✅ Peer Ready") : MCLoc(@"⚠️ 预检未通过", @"⚠️ Prepare Failed"))
                         message:message];
    }];
}

- (void)triggerRemoteJITForPeer:(MCP2PJitPeer *)peer pairingData:(NSData *)pairingData {
    self.statusLabel.text = [NSString stringWithFormat:MCLoc(@"⏳ 正在给 %@ (PID %d) 开启 JIT...", @"⏳ Attaching %@ (PID %d)..."), peer.deviceName, peer.pid];
    __weak typeof(self) weakSelf = self;
    [[MCBuiltinJITManager shared] enableJITForRemotePID:peer.pid
                                                address:peer.ipAddress
                                                rsdPort:49152
                                            pairingData:pairingData
                                               onStatus:^(NSString *status) {
        weakSelf.statusLabel.text = [NSString stringWithFormat:@"⚡ %@", status];
    } completion:^(BOOL ok, NSString *message) {
        MCP2PJitHelperViewController *ss = weakSelf;
        if (!ss) return;
        ss.statusLabel.text = ok
            ? MCLoc(@"✅ 已为对端退出/完成 JIT 挂载（请保持本机在前台直到游戏起池）", @"✅ Peer JIT session finished")
            : [NSString stringWithFormat:@"⚠️ %@", message];
        if (!ok) {
            [ss showSimpleAlertTitle:MCLoc(@"双机开 JIT 未成功", @"Peer JIT Notice") message:message];
        }
    }];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *url = urls.firstObject;
    MCP2PJitPeer *peer = self.pendingImportPeer;
    self.pendingImportPeer = nil;
    if (!url || !peer) return;

    NSError *err = nil;
    NSData *data = [[MCBuiltinJITManager shared] readValidatedPairingDataFromURL:url error:&err];
    if (data.length && MCKeychainSavePeerJitPairingData(peer.deviceId, data)) {
        [self.tableView reloadData];
        [self showSimpleAlertTitle:MCLoc(@"✅ 对端配对文件已保存", @"✅ Peer Pairing Saved")
                           message:MCLoc(@"现在点击列表中该设备，选「⚡ 一键为对方开启 JIT」即可。",
                                         @"Tap the peer row now to enable JIT over LAN.")];
    } else {
        [self showSimpleAlertTitle:MCLoc(@"导入失败", @"Import Failed")
                           message:err.localizedDescription ?: @"Invalid pairing file"];
    }
}

@end
