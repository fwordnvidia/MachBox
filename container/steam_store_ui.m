#import "steam_store_ui.h"
#import "include/machbox_core.h"
#import "keychain_vault.h"
#import "mc_i18n.h"
#import "ondevice_packager.h"
#import "ui_components.h"

#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <stdatomic.h>

@interface MCSteamStoreViewController ()

@property (nonatomic, strong) NSDictionary *activeSession;
@property (nonatomic, copy, nullable) NSString *qrClientId;
@property (nonatomic, copy, nullable) NSString *qrRequestId;
@property (nonatomic, strong, nullable) NSTimer *qrPollTimer;

@property (nonatomic, copy) NSArray<NSDictionary *> *appResults;
@property (nonatomic, strong, nullable) NSDictionary *pendingPlan;
@property (nonatomic, copy, nullable) NSString *pendingRawDir;
@property (nonatomic, copy, nullable) NSString *pendingStagedDir;
@property (nonatomic, copy, nullable) NSString *pendingPlanJSON;

@property (nonatomic) uint64_t activeDownloadTaskId;
@property (nonatomic) BOOL isDownloading;
@property (nonatomic) UIBackgroundTaskIdentifier bgTaskId;
@property (nonatomic, strong, nullable) AVAudioPlayer *silentPlayer;
@property (nonatomic, strong) UISwitch *keepaliveSwitch;

// Auth views
@property (nonatomic, strong) UIView *authContainer;
@property (nonatomic, strong) UIImageView *qrImageView;
@property (nonatomic, strong) UILabel *qrStatusLabel;
@property (nonatomic, strong) UITextField *userField;
@property (nonatomic, strong) UITextField *passField;
@property (nonatomic, strong) UITextField *guardField;
@property (nonatomic, copy, nullable) NSString *credClientId;
@property (nonatomic, copy, nullable) NSString *credRequestId;
@property (nonatomic, copy, nullable) NSString *credSteamId;

// Store / Library views
@property (nonatomic, strong) UIView *storeContainer;
@property (nonatomic, strong) UILabel *accountStatusLabel;
@property (nonatomic, strong) UILabel *runnerStatusLabel;
@property (nonatomic, strong) UISegmentedControl *modeSegment;
@property (nonatomic, strong) UITextField *searchField;
@property (nonatomic, strong) UITableView *resultsTable;

// Plan & Progress card
@property (nonatomic, strong) MCGlassSurfaceView *planCard;
@property (nonatomic, strong) UILabel *planTitleLabel;
@property (nonatomic, strong) MCStatusChipView *planBadgeChip;
@property (nonatomic, strong) UILabel *planDetailsLabel;
@property (nonatomic, strong) UIProgressView *progressBar;
@property (nonatomic, strong) UILabel *progressLabel;
@property (nonatomic, strong) MCGlassButton *actionInstallBtn;
@property (nonatomic, strong) MCGlassButton *cancelDownloadBtn;

@property (nonatomic) NSInteger tableFocusRow;
@property (nonatomic) NSTimeInterval lastProgressTick;
@property (nonatomic) uint64_t lastProgressBytes;

- (void)updateProgressUIForTask:(uint64_t)taskId
                     downloaded:(uint64_t)downloaded
                          total:(uint64_t)total
                      speedMBps:(double)speedMBps;

@end

static NSString *mc_consume_rust_str(char *raw) {
    if (!raw) return nil;
    NSString *s = [NSString stringWithUTF8String:raw];
    machbox_free_string(raw);
    return s;
}

static NSDictionary * _Nullable mc_parse_rust_json(char *raw) {
    NSString *s = mc_consume_rust_str(raw);
    if (!s.length) return nil;
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    if (!d.length) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    return [obj isKindOfClass:NSDictionary.class] ? (NSDictionary *)obj : nil;
}

typedef struct {
    __unsafe_unretained MCSteamStoreViewController *vc;
    CFAbsoluteTime startTime;
    CFAbsoluteTime lastUiUpdate;
    uint64_t lastBytes;
} MCSteamProgressCtx;

static void mc_steam_progress_trampoline(uint64_t task_id,
                                         uint64_t downloaded_bytes,
                                         uint64_t total_bytes,
                                         void *ctx_ptr) {
    if (!ctx_ptr) return;
    MCSteamProgressCtx *ctx = (MCSteamProgressCtx *)ctx_ptr;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (downloaded_bytes < total_bytes && (now - ctx->lastUiUpdate) < 0.15) {
        return;
    }
    double dt = MAX(0.05, now - ctx->lastUiUpdate);
    double speedMBps = ((double)(downloaded_bytes >= ctx->lastBytes ? (downloaded_bytes - ctx->lastBytes) : 0) / dt) / (1024.0 * 1024.0);
    ctx->lastUiUpdate = now;
    ctx->lastBytes = downloaded_bytes;

    MCSteamStoreViewController *vc = ctx->vc;
    dispatch_async(dispatch_get_main_queue(), ^{
        [vc updateProgressUIForTask:task_id
                         downloaded:downloaded_bytes
                              total:total_bytes
                          speedMBps:speedMBps];
    });
}

@implementation MCSteamStoreViewController

- (NSString *)effectiveGamesDir {
    if (self.gamesDir.length) return self.gamesDir;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"Games"];
}

- (NSString *)effectiveAppSupportDir {
    if (self.appSupportDir.length) return self.appSupportDir;
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MacContainer"];
}

- (NSString *)steamDownloadsDir {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [docs stringByAppendingPathComponent:@"SteamDownloads"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.appResults = @[];
    self.bgTaskId = UIBackgroundTaskInvalid;
    self.tableFocusRow = 0;
    self.view.backgroundColor = [UIColor colorWithRed:0.05 green:0.07 blue:0.11 alpha:1.0];

    [self buildUI];
    [self tryAutoRestoreSession];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [[MCGamepadNavigator shared] pushTarget:self];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[MCGamepadNavigator shared] popTarget:self];
    [self.qrPollTimer invalidate];
    self.qrPollTimer = nil;
}

- (void)dealloc {
    [self.qrPollTimer invalidate];
    [self stopSilentAudioKeepalive];
}

#pragma mark - UI Construction

- (void)buildUI {
    UIColor *accent = self.accentColor ?: [UIColor colorWithRed:0.18 green:0.88 blue:0.81 alpha:1.0];
    UILayoutGuide *sg = self.view.safeAreaLayoutGuide;

    // Header strip
    UIView *hdr = [UIView new];
    hdr.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:hdr];

    UILabel *titleLbl = [UILabel new];
    titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
    titleLbl.font = [UIFont systemFontOfSize:19 weight:UIFontWeightBold];
    titleLbl.textColor = UIColor.whiteColor;
    titleLbl.text = MCLoc(@"Steam 端侧直装 (v0.4.0)", @"On-Device Steam Installer (v0.4.0)");

    UILabel *accLbl = [UILabel new];
    accLbl.translatesAutoresizingMaskIntoConstraints = NO;
    accLbl.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    accLbl.textColor = [UIColor colorWithWhite:0.78 alpha:0.9];
    accLbl.text = MCLoc(@"未登录", @"Not Signed In");
    self.accountStatusLabel = accLbl;

    MCGlassButton *closeBtn = [MCGlassButton buttonWithTitle:MCLoc(@"关闭", @"Close")
                                                  symbolName:@"xmark"
                                                       style:MCGlassButtonStyleGlass];
    [closeBtn addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];

    MCGlassButton *logoutBtn = [MCGlassButton buttonWithTitle:MCLoc(@"切换账号", @"Switch Account")
                                                   symbolName:@"rectangle.portrait.and.arrow.right"
                                                        style:MCGlassButtonStyleGlass];
    [logoutBtn addTarget:self action:@selector(logoutTapped) forControlEvents:UIControlEventTouchUpInside];

    [hdr addSubview:titleLbl];
    [hdr addSubview:accLbl];
    [hdr addSubview:logoutBtn];
    [hdr addSubview:closeBtn];

    [NSLayoutConstraint activateConstraints:@[
        [hdr.topAnchor constraintEqualToAnchor:sg.topAnchor constant:12],
        [hdr.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:18],
        [hdr.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-18],
        [titleLbl.topAnchor constraintEqualToAnchor:hdr.topAnchor],
        [titleLbl.leadingAnchor constraintEqualToAnchor:hdr.leadingAnchor],
        [accLbl.topAnchor constraintEqualToAnchor:titleLbl.bottomAnchor constant:2],
        [accLbl.leadingAnchor constraintEqualToAnchor:hdr.leadingAnchor],
        [accLbl.bottomAnchor constraintEqualToAnchor:hdr.bottomAnchor],
        [closeBtn.trailingAnchor constraintEqualToAnchor:hdr.trailingAnchor],
        [closeBtn.centerYAnchor constraintEqualToAnchor:hdr.centerYAnchor],
        [closeBtn.heightAnchor constraintEqualToConstant:34],
        [logoutBtn.trailingAnchor constraintEqualToAnchor:closeBtn.leadingAnchor constant:-8],
        [logoutBtn.centerYAnchor constraintEqualToAnchor:hdr.centerYAnchor],
        [logoutBtn.heightAnchor constraintEqualToConstant:34],
    ]];

    // Runner Status + Keepalive row
    UIView *infoStrip = [UIView new];
    infoStrip.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:infoStrip];

    UILabel *runLbl = [UILabel new];
    runLbl.translatesAutoresizingMaskIntoConstraints = NO;
    runLbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    runLbl.textColor = [UIColor colorWithRed:0.42 green:0.94 blue:0.84 alpha:1.0];
    runLbl.text = [MCRunnerRegistry runnerStatusSummary];
    self.runnerStatusLabel = runLbl;

    UILabel *kaLbl = [UILabel new];
    kaLbl.translatesAutoresizingMaskIntoConstraints = NO;
    kaLbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    kaLbl.textColor = [UIColor colorWithWhite:0.82 alpha:0.9];
    kaLbl.text = MCLoc(@"锁屏静音保活", @"Background Keepalive");

    UISwitch *kaSw = [UISwitch new];
    kaSw.translatesAutoresizingMaskIntoConstraints = NO;
    kaSw.on = YES;
    kaSw.onTintColor = accent;
    self.keepaliveSwitch = kaSw;

    [infoStrip addSubview:runLbl];
    [infoStrip addSubview:kaLbl];
    [infoStrip addSubview:kaSw];

    [NSLayoutConstraint activateConstraints:@[
        [infoStrip.topAnchor constraintEqualToAnchor:hdr.bottomAnchor constant:8],
        [infoStrip.leadingAnchor constraintEqualToAnchor:hdr.leadingAnchor],
        [infoStrip.trailingAnchor constraintEqualToAnchor:hdr.trailingAnchor],
        [runLbl.leadingAnchor constraintEqualToAnchor:infoStrip.leadingAnchor],
        [runLbl.centerYAnchor constraintEqualToAnchor:infoStrip.centerYAnchor],
        [kaSw.trailingAnchor constraintEqualToAnchor:infoStrip.trailingAnchor],
        [kaSw.topAnchor constraintEqualToAnchor:infoStrip.topAnchor],
        [kaSw.bottomAnchor constraintEqualToAnchor:infoStrip.bottomAnchor],
        [kaLbl.trailingAnchor constraintEqualToAnchor:kaSw.leadingAnchor constant:-8],
        [kaLbl.centerYAnchor constraintEqualToAnchor:kaSw.centerYAnchor],
        [runLbl.trailingAnchor constraintLessThanOrEqualToAnchor:kaLbl.leadingAnchor constant:-10],
    ]];

    // Content container area
    UIView *body = [UIView new];
    body.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:body];
    [NSLayoutConstraint activateConstraints:@[
        [body.topAnchor constraintEqualToAnchor:infoStrip.bottomAnchor constant:10],
        [body.leadingAnchor constraintEqualToAnchor:hdr.leadingAnchor],
        [body.trailingAnchor constraintEqualToAnchor:hdr.trailingAnchor],
        [body.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor constant:-12],
    ]];

    [self buildAuthViewIn:body accent:accent];
    [self buildStoreViewIn:body accent:accent];
    self.storeContainer.hidden = YES;
}

- (UITextField *)makeStyledFieldWithPlaceholder:(NSString *)ph secure:(BOOL)secure {
    UITextField *tf = [UITextField new];
    tf.translatesAutoresizingMaskIntoConstraints = NO;
    tf.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    tf.textColor = UIColor.whiteColor;
    tf.font = [UIFont systemFontOfSize:13.5];
    tf.layer.cornerRadius = 9.0;
    tf.layer.borderWidth = 0.75;
    tf.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    tf.secureTextEntry = secure;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.attributedPlaceholder = [[NSAttributedString alloc] initWithString:ph attributes:@{
        NSForegroundColorAttributeName: [UIColor colorWithWhite:0.65 alpha:0.8]
    }];
    UIView *pad = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 10)];
    tf.leftView = pad;
    tf.leftViewMode = UITextFieldViewModeAlways;
    tf.delegate = self;
    [tf.heightAnchor constraintEqualToConstant:36].active = YES;
    return tf;
}

- (void)buildAuthViewIn:(UIView *)parent accent:(UIColor *)accent {
    UIView *wrap = [UIView new];
    wrap.translatesAutoresizingMaskIntoConstraints = NO;
    [parent addSubview:wrap];
    self.authContainer = wrap;
    [NSLayoutConstraint activateConstraints:@[
        [wrap.topAnchor constraintEqualToAnchor:parent.topAnchor],
        [wrap.leadingAnchor constraintEqualToAnchor:parent.leadingAnchor],
        [wrap.trailingAnchor constraintEqualToAnchor:parent.trailingAnchor],
        [wrap.bottomAnchor constraintEqualToAnchor:parent.bottomAnchor],
    ]];

    // Left: QR Card
    MCGlassSurfaceView *qrCard = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemThinMaterialDark cornerRadius:16];
    qrCard.translatesAutoresizingMaskIntoConstraints = NO;
    [qrCard setBorderColor:[UIColor colorWithWhite:1.0 alpha:0.16] width:0.75];

    UIImageView *qrImg = [UIImageView new];
    qrImg.translatesAutoresizingMaskIntoConstraints = NO;
    qrImg.backgroundColor = UIColor.whiteColor;
    qrImg.layer.cornerRadius = 10;
    qrImg.clipsToBounds = YES;
    qrImg.contentMode = UIViewContentModeScaleAspectFit;
    self.qrImageView = qrImg;

    UILabel *qrLbl = [UILabel new];
    qrLbl.translatesAutoresizingMaskIntoConstraints = NO;
    qrLbl.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    qrLbl.textColor = [UIColor colorWithWhite:0.88 alpha:1.0];
    qrLbl.numberOfLines = 3;
    qrLbl.textAlignment = NSTextAlignmentCenter;
    qrLbl.text = MCLoc(@"点击“生成二维码”后，用手机 Steam App 扫码一键登录", @"Tap Generate QR, then scan with the Steam mobile app");
    self.qrStatusLabel = qrLbl;

    MCGlassButton *qrBtn = [MCGlassButton buttonWithTitle:MCLoc(@"生成 Steam 二维码", @"Generate Steam QR")
                                               symbolName:@"qrcode"
                                                    style:MCGlassButtonStylePrimary];
    qrBtn.accentColor = accent;
    [qrBtn addTarget:self action:@selector(startQrTapped) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *qrStack = [[UIStackView alloc] initWithArrangedSubviews:@[qrImg, qrLbl, qrBtn]];
    qrStack.axis = UILayoutConstraintAxisVertical;
    qrStack.alignment = UIStackViewAlignmentCenter;
    qrStack.spacing = 12;
    qrStack.translatesAutoresizingMaskIntoConstraints = NO;
    [qrCard.contentContainer addSubview:qrStack];
    [NSLayoutConstraint activateConstraints:@[
        [qrImg.widthAnchor constraintEqualToConstant:176],
        [qrImg.heightAnchor constraintEqualToConstant:176],
        [qrBtn.heightAnchor constraintEqualToConstant:38],
        [qrStack.topAnchor constraintEqualToAnchor:qrCard.contentContainer.topAnchor constant:18],
        [qrStack.leadingAnchor constraintEqualToAnchor:qrCard.contentContainer.leadingAnchor constant:16],
        [qrStack.trailingAnchor constraintEqualToAnchor:qrCard.contentContainer.trailingAnchor constant:-16],
        [qrStack.bottomAnchor constraintLessThanOrEqualToAnchor:qrCard.contentContainer.bottomAnchor constant:-16],
    ]];

    // Right: Credentials + 2FA Card
    MCGlassSurfaceView *credCard = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemThinMaterialDark cornerRadius:16];
    credCard.translatesAutoresizingMaskIntoConstraints = NO;
    [credCard setBorderColor:[UIColor colorWithWhite:1.0 alpha:0.16] width:0.75];

    UILabel *credTitle = [UILabel new];
    credTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    credTitle.textColor = UIColor.whiteColor;
    credTitle.text = MCLoc(@"账号密码 + 2FA 登录", @"Credentials + Steam Guard Login");

    self.userField = [self makeStyledFieldWithPlaceholder:MCLoc(@"Steam 账号名", @"Steam Account Name") secure:NO];
    self.passField = [self makeStyledFieldWithPlaceholder:MCLoc(@"Steam 密码 (本地 RSA 加密)", @"Password (encrypted with Valve RSA)") secure:YES];
    self.guardField = [self makeStyledFieldWithPlaceholder:MCLoc(@"令牌 / 邮箱验证码 (如需要)", @"Steam Guard 2FA Code (if required)") secure:NO];

    MCGlassButton *loginBtn = [MCGlassButton buttonWithTitle:MCLoc(@"登录并保存会话到钥匙串", @"Sign In & Save to Keychain")
                                                  symbolName:@"person.badge.key.fill"
                                                       style:MCGlassButtonStylePrimary];
    loginBtn.accentColor = accent;
    [loginBtn addTarget:self action:@selector(loginCredTapped) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *credStack = [[UIStackView alloc] initWithArrangedSubviews:@[credTitle, self.userField, self.passField, self.guardField, loginBtn]];
    credStack.axis = UILayoutConstraintAxisVertical;
    credStack.spacing = 10;
    credStack.translatesAutoresizingMaskIntoConstraints = NO;
    [credCard.contentContainer addSubview:credStack];
    [NSLayoutConstraint activateConstraints:@[
        [loginBtn.heightAnchor constraintEqualToConstant:38],
        [credStack.topAnchor constraintEqualToAnchor:credCard.contentContainer.topAnchor constant:18],
        [credStack.leadingAnchor constraintEqualToAnchor:credCard.contentContainer.leadingAnchor constant:18],
        [credStack.trailingAnchor constraintEqualToAnchor:credCard.contentContainer.trailingAnchor constant:-18],
        [credStack.bottomAnchor constraintLessThanOrEqualToAnchor:credCard.contentContainer.bottomAnchor constant:-18],
    ]];

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[qrCard, credCard]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.distribution = UIStackViewDistributionFillEqually;
    row.spacing = 14;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [wrap addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.topAnchor constraintEqualToAnchor:wrap.topAnchor],
        [row.leadingAnchor constraintEqualToAnchor:wrap.leadingAnchor],
        [row.trailingAnchor constraintEqualToAnchor:wrap.trailingAnchor],
        [row.bottomAnchor constraintEqualToAnchor:wrap.bottomAnchor],
    ]];
}

- (void)buildStoreViewIn:(UIView *)parent accent:(UIColor *)accent {
    UIView *wrap = [UIView new];
    wrap.translatesAutoresizingMaskIntoConstraints = NO;
    [parent addSubview:wrap];
    self.storeContainer = wrap;
    [NSLayoutConstraint activateConstraints:@[
        [wrap.topAnchor constraintEqualToAnchor:parent.topAnchor],
        [wrap.leadingAnchor constraintEqualToAnchor:parent.leadingAnchor],
        [wrap.trailingAnchor constraintEqualToAnchor:parent.trailingAnchor],
        [wrap.bottomAnchor constraintEqualToAnchor:parent.bottomAnchor],
    ]];

    // Left column: Mode switch + Search + Results Table
    UIView *leftCol = [UIView new];
    leftCol.translatesAutoresizingMaskIntoConstraints = NO;

    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"已购游戏库", @"Owned Library"),
        MCLoc(@"商店搜索 / AppID", @"Search / AppID"),
    ]];
    seg.translatesAutoresizingMaskIntoConstraints = NO;
    seg.selectedSegmentIndex = 0;
    [seg addTarget:self action:@selector(storeModeChanged:) forControlEvents:UIControlEventValueChanged];
    self.modeSegment = seg;

    self.searchField = [self makeStyledFieldWithPlaceholder:MCLoc(@"输入游戏关键词或 AppID (如 413150 / Celeste)", @"Keyword or AppID (e.g. 504230 / Celeste)") secure:NO];
    MCGlassButton *goBtn = [MCGlassButton buttonWithTitle:MCLoc(@"检索/预检", @"Go / Inspect")
                                               symbolName:@"magnifyingglass"
                                                    style:MCGlassButtonStylePrimary];
    goBtn.accentColor = accent;
    [goBtn addTarget:self action:@selector(searchOrInspectTapped) forControlEvents:UIControlEventTouchUpInside];

    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    tv.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.04];
    tv.layer.cornerRadius = 12;
    tv.layer.borderWidth = 0.75;
    tv.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.12].CGColor;
    tv.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    tv.dataSource = self;
    tv.delegate = self;
    self.resultsTable = tv;

    [leftCol addSubview:seg];
    [leftCol addSubview:self.searchField];
    [leftCol addSubview:goBtn];
    [leftCol addSubview:tv];

    [NSLayoutConstraint activateConstraints:@[
        [seg.topAnchor constraintEqualToAnchor:leftCol.topAnchor],
        [seg.leadingAnchor constraintEqualToAnchor:leftCol.leadingAnchor],
        [seg.trailingAnchor constraintEqualToAnchor:leftCol.trailingAnchor],
        [self.searchField.topAnchor constraintEqualToAnchor:seg.bottomAnchor constant:8],
        [self.searchField.leadingAnchor constraintEqualToAnchor:leftCol.leadingAnchor],
        [goBtn.centerYAnchor constraintEqualToAnchor:self.searchField.centerYAnchor],
        [goBtn.leadingAnchor constraintEqualToAnchor:self.searchField.trailingAnchor constant:8],
        [goBtn.trailingAnchor constraintEqualToAnchor:leftCol.trailingAnchor],
        [goBtn.heightAnchor constraintEqualToConstant:36],
        [tv.topAnchor constraintEqualToAnchor:self.searchField.bottomAnchor constant:8],
        [tv.leadingAnchor constraintEqualToAnchor:leftCol.leadingAnchor],
        [tv.trailingAnchor constraintEqualToAnchor:leftCol.trailingAnchor],
        [tv.bottomAnchor constraintEqualToAnchor:leftCol.bottomAnchor],
    ]];

    // Right column: Pre-flight Plan + Progress Card
    MCGlassSurfaceView *card = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemThinMaterialDark cornerRadius:16];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [card setBorderColor:[UIColor colorWithWhite:1.0 alpha:0.16] width:0.75];
    self.planCard = card;

    UILabel *pTitle = [UILabel new];
    pTitle.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    pTitle.textColor = UIColor.whiteColor;
    pTitle.numberOfLines = 2;
    pTitle.text = MCLoc(@"选择左侧游戏开始 L0–L5 预检", @"Select a game to inspect compatibility");
    self.planTitleLabel = pTitle;

    MCStatusChipView *badge = [[MCStatusChipView alloc] initWithDotColor:accent
                                                              symbolName:@"cpu"
                                                                    text:MCLoc(@"等待预检", @"Awaiting Pre-flight")];
    self.planBadgeChip = badge;

    UILabel *pDet = [UILabel new];
    pDet.font = [UIFont systemFontOfSize:12.5];
    pDet.textColor = [UIColor colorWithWhite:0.84 alpha:1.0];
    pDet.numberOfLines = 0;
    pDet.text = MCLoc(@"支持首 Chunk 防虚标验证、零双倍空间 pwrite 落盘与自动换壳/.p12 新 Inode 重签。",
                      @"Includes first-chunk anti-spoofing, zero-double-space pwrite, and auto repack / .p12 signing.");
    self.planDetailsLabel = pDet;

    UIProgressView *pv = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    pv.progressTintColor = accent;
    pv.trackTintColor = [UIColor colorWithWhite:1.0 alpha:0.15];
    pv.progress = 0.0f;
    self.progressBar = pv;

    UILabel *prLbl = [UILabel new];
    prLbl.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    prLbl.textColor = [UIColor colorWithWhite:0.82 alpha:1.0];
    prLbl.text = @"";
    self.progressLabel = prLbl;

    MCGlassButton *instBtn = [MCGlassButton buttonWithTitle:MCLoc(@"流式下载并入库", @"Stream Download & Install")
                                                 symbolName:@"arrow.down.circle.fill"
                                                      style:MCGlassButtonStylePrimary];
    instBtn.accentColor = accent;
    instBtn.enabled = NO;
    [instBtn addTarget:self action:@selector(startDownloadTapped) forControlEvents:UIControlEventTouchUpInside];
    self.actionInstallBtn = instBtn;

    MCGlassButton *canBtn = [MCGlassButton buttonWithTitle:MCLoc(@"暂停 / 取消", @"Pause / Cancel")
                                                symbolName:@"pause.circle.fill"
                                                     style:MCGlassButtonStyleDestructive];
    canBtn.enabled = NO;
    [canBtn addTarget:self action:@selector(cancelDownloadTapped) forControlEvents:UIControlEventTouchUpInside];
    self.cancelDownloadBtn = canBtn;

    UIStackView *btnRow = [[UIStackView alloc] initWithArrangedSubviews:@[instBtn, canBtn]];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.distribution = UIStackViewDistributionFillEqually;
    btnRow.spacing = 10;

    UIStackView *cStack = [[UIStackView alloc] initWithArrangedSubviews:@[pTitle, badge, pDet, pv, prLbl, btnRow]];
    cStack.axis = UILayoutConstraintAxisVertical;
    cStack.spacing = 12;
    cStack.translatesAutoresizingMaskIntoConstraints = NO;
    [card.contentContainer addSubview:cStack];
    [NSLayoutConstraint activateConstraints:@[
        [instBtn.heightAnchor constraintEqualToConstant:40],
        [canBtn.heightAnchor constraintEqualToConstant:40],
        [cStack.topAnchor constraintEqualToAnchor:card.contentContainer.topAnchor constant:18],
        [cStack.leadingAnchor constraintEqualToAnchor:card.contentContainer.leadingAnchor constant:18],
        [cStack.trailingAnchor constraintEqualToAnchor:card.contentContainer.trailingAnchor constant:-18],
        [cStack.bottomAnchor constraintLessThanOrEqualToAnchor:card.contentContainer.bottomAnchor constant:-18],
    ]];

    UIStackView *split = [[UIStackView alloc] initWithArrangedSubviews:@[leftCol, card]];
    split.axis = UILayoutConstraintAxisHorizontal;
    split.distribution = UIStackViewDistributionFillEqually;
    split.spacing = 14;
    split.translatesAutoresizingMaskIntoConstraints = NO;
    [wrap addSubview:split];
    [NSLayoutConstraint activateConstraints:@[
        [split.topAnchor constraintEqualToAnchor:wrap.topAnchor],
        [split.leadingAnchor constraintEqualToAnchor:wrap.leadingAnchor],
        [split.trailingAnchor constraintEqualToAnchor:wrap.trailingAnchor],
        [split.bottomAnchor constraintEqualToAnchor:wrap.bottomAnchor],
    ]];
}

#pragma mark - Session Restore & Auth

- (void)tryAutoRestoreSession {
    NSString *savedJSON = MCKeychainLoadSteamSessionJSON();
    if (!savedJSON.length) return;
    NSDictionary *saved = [NSJSONSerialization JSONObjectWithData:[savedJSON dataUsingEncoding:NSUTF8StringEncoding]
                                                          options:0
                                                            error:nil];
    NSString *refresh = [saved isKindOfClass:NSDictionary.class] ? saved[@"refresh_token"] : nil;
    if (![refresh isKindOfClass:NSString.class] || !refresh.length) return;

    self.accountStatusLabel.text = MCLoc(@"正在自动恢复钥匙串会话...", @"Restoring saved Keychain session...");
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = mc_parse_rust_json(machbox_steam_restore_session_json(refresh.UTF8String));
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([res[@"ok"] boolValue] && [res[@"session"] isKindOfClass:NSDictionary.class]) {
                [self activateSession:res[@"session"]];
            } else {
                self.accountStatusLabel.text = MCLoc(@"会话已过期，请重新登录", @"Session expired, please sign in");
            }
        });
    });
}

- (void)activateSession:(NSDictionary *)session {
    self.activeSession = session;
    [self.qrPollTimer invalidate];
    self.qrPollTimer = nil;

    NSData *d = [NSJSONSerialization dataWithJSONObject:session options:0 error:nil];
    if (d.length) {
        NSString *jsonStr = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
        if (jsonStr.length) MCKeychainSaveSteamSessionJSON(jsonStr);
    }

    NSString *acct = [session[@"account_name"] description];
    if (!acct.length) acct = [session[@"steam_id"] description] ?: @"Steam User";
    self.accountStatusLabel.text = [NSString stringWithFormat:MCLoc(@"已登录: %@", @"Signed In: %@"), acct];
    self.authContainer.hidden = YES;
    self.storeContainer.hidden = NO;
    [self fetchOwnedApps];
}

- (UIImage *)renderQRCodeImage:(NSString *)text size:(CGFloat)px {
    CIFilter *f = [CIFilter filterWithName:@"CIQRCodeGenerator"];
    [f setValue:[text dataUsingEncoding:NSUTF8StringEncoding] forKey:@"inputMessage"];
    [f setValue:@"M" forKey:@"inputCorrectionLevel"];
    CIImage *ci = f.outputImage;
    if (!ci) return nil;
    CGFloat scale = px / MAX(1.0, ci.extent.size.width);
    CIContext *ctx = [CIContext contextWithOptions:nil];
    CGImageRef cg = [ctx createCGImage:ci fromRect:ci.extent];
    if (!cg) return nil;
    CGSize outSize = CGSizeMake(ci.extent.size.width * scale, ci.extent.size.height * scale);
    UIGraphicsBeginImageContextWithOptions(outSize, YES, 1.0);
    CGContextRef g = UIGraphicsGetCurrentContext();
    CGContextSetInterpolationQuality(g, kCGInterpolationNone);
    CGContextTranslateCTM(g, 0, outSize.height);
    CGContextScaleCTM(g, 1.0, -1.0);
    CGContextDrawImage(g, CGRectMake(0, 0, outSize.width, outSize.height), cg);
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    CGImageRelease(cg);
    return img;
}

- (void)startQrTapped {
    self.qrStatusLabel.text = MCLoc(@"正在向 Steam CM 申请二维码...", @"Requesting QR challenge from Steam...");
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = mc_parse_rust_json(machbox_steam_qr_start_json());
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![res[@"ok"] boolValue]) {
                self.qrStatusLabel.text = res[@"error"] ?: MCLoc(@"二维码申请失败", @"QR request failed");
                return;
            }
            self.qrClientId = [res[@"client_id"] description];
            self.qrRequestId = [res[@"request_id"] description];
            NSString *url = [res[@"challenge_url"] description];
            self.qrImageView.image = [self renderQRCodeImage:url size:352.0];
            self.qrStatusLabel.text = MCLoc(@"请使用手机 Steam App 扫码并确认登录", @"Scan this QR code with the Steam Mobile App");
            [self.qrPollTimer invalidate];
            self.qrPollTimer = [NSTimer scheduledTimerWithTimeInterval:2.5
                                                                target:self
                                                              selector:@selector(pollQrTick)
                                                              userInfo:nil
                                                               repeats:YES];
        });
    });
}

- (void)pollQrTick {
    if (!self.qrClientId.length || !self.qrRequestId.length) return;
    uint64_t cid = (uint64_t)strtoull(self.qrClientId.UTF8String, NULL, 10);
    NSString *reqId = [self.qrRequestId copy];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = mc_parse_rust_json(machbox_steam_qr_poll_json(cid, reqId.UTF8String));
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![res[@"ok"] boolValue]) return;
            if ([res[@"session"] isKindOfClass:NSDictionary.class]) {
                [self activateSession:res[@"session"]];
            } else if ([res[@"new_challenge_url"] isKindOfClass:NSString.class] && [res[@"new_challenge_url"] length]) {
                self.qrImageView.image = [self renderQRCodeImage:res[@"new_challenge_url"] size:352.0];
            }
        });
    });
}

- (void)loginCredTapped {
    [self.view endEditing:YES];
    NSMutableDictionary *payload = [@{
        @"account_name": self.userField.text ?: @"",
        @"password": self.passField.text ?: @"",
    } mutableCopy];
    if (self.guardField.text.length) {
        payload[@"guard_code"] = self.guardField.text;
    }
    if (self.credClientId.length && self.credRequestId.length && self.credSteamId.length) {
        payload[@"client_id"] = @((uint64_t)strtoull(self.credClientId.UTF8String, NULL, 10));
        payload[@"request_id"] = self.credRequestId;
        payload[@"steam_id"] = @((uint64_t)strtoull(self.credSteamId.UTF8String, NULL, 10));
    }
    NSData *d = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    NSString *reqJSON = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    self.accountStatusLabel.text = MCLoc(@"正在验证凭据...", @"Authenticating with Steam...");

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = mc_parse_rust_json(machbox_steam_login_credentials_json(reqJSON.UTF8String));
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![res[@"ok"] boolValue]) {
                self.accountStatusLabel.text = MCLoc(@"登录失败", @"Sign-in Failed");
                [self showAlert:MCLoc(@"Steam 登录失败", @"Steam Sign-In Failed")
                        message:res[@"error"] ?: @"Unknown error"];
                return;
            }
            if ([res[@"session"] isKindOfClass:NSDictionary.class]) {
                self.credClientId = nil;
                self.credRequestId = nil;
                self.credSteamId = nil;
                [self activateSession:res[@"session"]];
                return;
            }
            self.credClientId = [res[@"client_id"] description];
            self.credRequestId = [res[@"request_id"] description];
            self.credSteamId = [res[@"steam_id"] description];
            NSString *gt = [res[@"guard_type"] description] ?: @"2FA";
            [self showAlert:MCLoc(@"需要 Steam Guard 验证", @"Steam Guard Verification Required")
                    message:[NSString stringWithFormat:MCLoc(@"请在输入框填入 %@ 验证码后再次点击登录。", @"Enter your %@ verification code and tap Sign In again."), gt]];
        });
    });
}

- (void)logoutTapped {
    [self.qrPollTimer invalidate];
    self.qrPollTimer = nil;
    MCKeychainClearSteamSession();
    self.activeSession = nil;
    self.authContainer.hidden = NO;
    self.storeContainer.hidden = YES;
    self.accountStatusLabel.text = MCLoc(@"未登录", @"Not Signed In");
}

- (void)closeTapped {
    if (self.isDownloading) {
        [self cancelDownloadTapped];
    }
    [self dismissViewControllerAnimated:YES completion:nil];
}

#pragma mark - Store / Owned Search & Pre-Flight Plan

- (void)storeModeChanged:(UISegmentedControl *)seg {
    if (seg.selectedSegmentIndex == 0 && self.activeSession) {
        [self fetchOwnedApps];
    }
}

- (void)fetchOwnedApps {
    if (!self.activeSession) return;
    NSData *d = [NSJSONSerialization dataWithJSONObject:self.activeSession options:0 error:nil];
    NSString *sessJSON = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = mc_parse_rust_json(machbox_steam_list_owned_apps_json(sessJSON.UTF8String));
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([res[@"ok"] boolValue] && [res[@"items"] isKindOfClass:NSArray.class]) {
                self.appResults = res[@"items"];
                [self.resultsTable reloadData];
            }
        });
    });
}

- (void)searchOrInspectTapped {
    [self.view endEditing:YES];
    NSString *q = [self.searchField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!q.length) {
        if (self.activeSession) [self fetchOwnedApps];
        return;
    }
    NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
    if ([q stringByTrimmingCharactersInSet:digits].length == 0) {
        uint32_t appId = (uint32_t)strtoul(q.UTF8String, NULL, 10);
        [self runPreFlightPlanForAppId:appId fallbackTitle:[NSString stringWithFormat:@"App %u", appId]];
        return;
    }

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = mc_parse_rust_json(machbox_steam_search_apps_json(q.UTF8String, 25));
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([res[@"ok"] boolValue] && [res[@"items"] isKindOfClass:NSArray.class]) {
                self.appResults = res[@"items"];
                self.modeSegment.selectedSegmentIndex = 1;
                [self.resultsTable reloadData];
            } else {
                [self showAlert:MCLoc(@"搜索失败", @"Search Failed") message:res[@"error"] ?: @"No results"];
            }
        });
    });
}

- (uint64_t)availableSandboxBytes {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSURL *u = [NSURL fileURLWithPath:docs];
    NSNumber *cap = nil;
    if ([u getResourceValue:&cap forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil] && cap) {
        return cap.unsignedLongLongValue;
    }
    return UINT64_MAX;
}

- (void)runPreFlightPlanForAppId:(uint32_t)appId fallbackTitle:(NSString *)title {
    if (!self.activeSession) return;
    self.planTitleLabel.text = title;
    self.planDetailsLabel.text = MCLoc(@"正在读取 Steam PICS 与首 Chunk 架构探针...", @"Inspecting PICS metadata & first-chunk architecture...");
    self.actionInstallBtn.enabled = NO;

    NSData *sd = [NSJSONSerialization dataWithJSONObject:self.activeSession options:0 error:nil];
    NSString *sessJSON = [[NSString alloc] initWithData:sd encoding:NSUTF8StringEncoding];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *plan = mc_parse_rust_json(machbox_steam_plan_install_json(appId, sessJSON.UTF8String));
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![plan[@"ok"] boolValue]) {
                self.planBadgeChip = self.planBadgeChip;
                self.planDetailsLabel.text = plan[@"error"] ?: MCLoc(@"预检失败", @"Pre-flight failed");
                return;
            }
            self.pendingPlan = plan;
            NSData *pd = [NSJSONSerialization dataWithJSONObject:plan options:0 error:nil];
            self.pendingPlanJSON = [[NSString alloc] initWithData:pd encoding:NSUTF8StringEncoding];

            NSString *tier = [plan[@"tier"] description] ?: @"";
            NSString *mode = [plan[@"execution_mode"] description] ?: @"";
            NSString *engine = [plan[@"engine"] description] ?: @"";
            uint64_t estDisk = [plan[@"estimated_disk_bytes"] unsignedLongLongValue];
            uint64_t estDL = [plan[@"estimated_download_bytes"] unsignedLongLongValue];
            uint64_t freeBytes = [self availableSandboxBytes];

            UIColor *chipColor = [UIColor systemGreenColor];
            NSString *badgeText = @"";
            BOOL allowDownload = YES;

            if ([tier isEqualToString:@"L5"] || [mode isEqualToString:@"blocked"]) {
                chipColor = [UIColor systemRedColor];
                badgeText = MCLoc(@"⛔ 不兼容反作弊拦截 (L5)", @"⛔ Blocked by Anti-Cheat (L5)");
                allowDownload = NO;
            } else if ([tier isEqualToString:@"L0"]) {
                chipColor = [UIColor systemGreenColor];
                badgeText = MCLoc(@"🟢 ARM 原生 (L0) · 免 JIT · 需 .p12 自动重签",
                                  @"🟢 ARM Native (L0) · Zero JIT · Auto .p12 Resign");
            } else if ([tier isEqualToString:@"L1"] || [tier isEqualToString:@"L2"]) {
                chipColor = [UIColor systemGreenColor];
                badgeText = MCLoc(@"🟢 ARM 引擎换壳 (L1/L2) · 免 JIT · 免证书即下即玩",
                                  @"🟢 ARM Repack (L1/L2) · Zero JIT · Cert-Free Play");
            } else {
                chipColor = [UIColor systemOrangeColor];
                if ([MCRunnerRegistry isMadeiraFullRuntimeAvailable]) {
                    badgeText = MCLoc(@"🟡 x86 动态模式 (L4 · Madeira 就绪) · 免证书 · 启动需 JIT",
                                      @"🟡 x86 Dynamic Mode (L4 · Madeira Full) · Cert-Free · Requires JIT");
                } else {
                    badgeText = MCLoc(@"🟡 x86 动态模式 (L4) · 当前 IPA 为纯 ARM 轻量包（未内嵌 Wine/FEX 运行时包）",
                                      @"🟡 x86 Dynamic (L4) · Lightweight ARM-Only IPA (No Wine/FEX Payload)");
                }
            }

            [self.planBadgeChip updateWithDotColor:chipColor symbolName:@"cpu" text:badgeText textColor:UIColor.whiteColor];
            self.planTitleLabel.text = [plan[@"app_name"] description] ?: title;

            double dlMB = (double)estDL / (1024.0 * 1024.0);
            double diskMB = (double)estDisk / (1024.0 * 1024.0);
            double freeGB = (double)freeBytes / (1024.0 * 1024.0 * 1024.0);
            NSString *extraReason = plan[@"block_reason"] ? [NSString stringWithFormat:@"\n%@", plan[@"block_reason"]] : @"";
            NSString *spaceWarn = @"";
            if (freeBytes != UINT64_MAX && estDisk + (256ULL << 20) > freeBytes) {
                allowDownload = NO;
                spaceWarn = MCLoc(@"\n⚠️ 设备剩余存储空间不足，已拦截下载。", @"\n⚠️ Insufficient free storage on device.");
            }
            self.planDetailsLabel.text = [NSString stringWithFormat:
                MCLoc(@"AppID: %u · 引擎: %@ · 选中 OS: %@\n预计下载: %.1f MB · 解压占用: %.1f MB · 可用空间: %.1f GB%@%@",
                      @"AppID: %u · Engine: %@ · Target OS: %@\nDownload: %.1f MB · Disk: %.1f MB · Free: %.1f GB%@%@"),
                appId, engine, plan[@"selected_os"] ?: @"-", dlMB, diskMB, freeGB, spaceWarn, extraReason];
            self.actionInstallBtn.enabled = allowDownload;
        });
    });
}

#pragma mark - Background Keepalive (Layer 1 BG Task + Layer 2 Silent Audio)

- (NSData *)buildSilentWav1SecondPCM {
    uint32_t sampleRate = 8000;
    uint32_t dataBytes = sampleRate * 2;
    uint32_t fileBytes = 36 + dataBytes;
    NSMutableData *wav = [NSMutableData dataWithLength:44 + dataBytes];
    uint8_t *p = (uint8_t *)wav.mutableBytes;
    memcpy(p + 0, "RIFF", 4);
    memcpy(p + 4, &fileBytes, 4);
    memcpy(p + 8, "WAVEfmt ", 8);
    uint32_t fmtSz = 16; memcpy(p + 16, &fmtSz, 4);
    uint16_t pcm = 1; memcpy(p + 20, &pcm, 2);
    uint16_t ch = 1; memcpy(p + 22, &ch, 2);
    memcpy(p + 24, &sampleRate, 4);
    uint32_t byteRate = sampleRate * 2; memcpy(p + 28, &byteRate, 4);
    uint16_t align = 2; memcpy(p + 32, &align, 2);
    uint16_t bits = 16; memcpy(p + 34, &bits, 2);
    memcpy(p + 36, "data", 4);
    memcpy(p + 40, &dataBytes, 4);
    return wav;
}

- (void)startSilentAudioKeepaliveIfEnabled {
    if (!self.keepaliveSwitch.isOn) return;
    AVAudioSession *sess = [AVAudioSession sharedInstance];
    [sess setCategory:AVAudioSessionCategoryPlayback
          withOptions:AVAudioSessionCategoryOptionMixWithOthers
                error:nil];
    [sess setActive:YES error:nil];
    NSError *err = nil;
    self.silentPlayer = [[AVAudioPlayer alloc] initWithData:[self buildSilentWav1SecondPCM] error:&err];
    if (self.silentPlayer && !err) {
        self.silentPlayer.numberOfLoops = -1;
        self.silentPlayer.volume = 0.0f;
        [self.silentPlayer play];
    }
}

- (void)stopSilentAudioKeepalive {
    if (self.silentPlayer) {
        [self.silentPlayer stop];
        self.silentPlayer = nil;
    }
    [[AVAudioSession sharedInstance] setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
}

- (void)endBgTaskSafely {
    if (self.bgTaskId != UIBackgroundTaskInvalid) {
        UIBackgroundTaskIdentifier bid = self.bgTaskId;
        self.bgTaskId = UIBackgroundTaskInvalid;
        [[UIApplication sharedApplication] endBackgroundTask:bid];
    }
}

#pragma mark - Streaming Download + Staging + New Inode Signing

- (void)startDownloadTapped {
    if (!self.pendingPlan || !self.activeSession || self.isDownloading) return;
    uint32_t appId = [self.pendingPlan[@"app_id"] unsignedIntValue];
    uint32_t depotId = [self.pendingPlan[@"selected_depot_id"] unsignedIntValue];
    uint64_t manifestId = [self.pendingPlan[@"selected_manifest_id"] unsignedLongLongValue];
    if (!depotId || !manifestId) return;

    NSString *rawDir = [[self steamDownloadsDir] stringByAppendingPathComponent:[NSString stringWithFormat:@"app_%u_depot_%u", appId, depotId]];
    NSString *stagedDir = [[self effectiveGamesDir] stringByAppendingPathComponent:[NSString stringWithFormat:@"steam_%u", appId]];
    self.pendingRawDir = rawDir;
    self.pendingStagedDir = stagedDir;

    static atomic_uint_fast64_t sTaskSeq = 1000;
    uint64_t taskId = (uint64_t)atomic_fetch_add(&sTaskSeq, 1);
    self.activeDownloadTaskId = taskId;
    self.isDownloading = YES;
    self.actionInstallBtn.enabled = NO;
    self.cancelDownloadBtn.enabled = YES;
    self.progressBar.progress = 0.0f;
    self.progressLabel.text = MCLoc(@"正在连接 CDN 并并发 pwrite 写入...", @"Connecting CDN & streaming pwrite...");

    __weak typeof(self) weakSelf = self;
    self.bgTaskId = [[UIApplication sharedApplication] beginBackgroundTaskWithName:@"MachBoxSteamDownload"
                                                                 expirationHandler:^{
        uint64_t tid = weakSelf.activeDownloadTaskId;
        if (tid != 0) machbox_steam_cancel_task(tid);
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf stopSilentAudioKeepalive];
            [weakSelf endBgTaskSafely];
        });
    }];
    [self startSilentAudioKeepaliveIfEnabled];

    NSDictionary *dlReq = @{
        @"session": self.activeSession,
        @"app_id": @(appId),
        @"depot_id": @(depotId),
        @"manifest_id": @(manifestId),
        @"output_dir": rawDir,
        @"max_concurrency": @8,
    };
    NSData *reqData = [NSJSONSerialization dataWithJSONObject:dlReq options:0 error:nil];
    NSString *reqJSON = [[NSString alloc] initWithData:reqData encoding:NSUTF8StringEncoding];

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        MCSteamProgressCtx *ctx = calloc(1, sizeof(MCSteamProgressCtx));
        ctx->vc = weakSelf;
        ctx->startTime = CFAbsoluteTimeGetCurrent();
        ctx->lastUiUpdate = ctx->startTime;

        char *outJson = NULL;
        char *errOut = NULL;
        int32_t rc = machbox_steam_download_depot_json(taskId,
                                                       reqJSON.UTF8String,
                                                       mc_steam_progress_trampoline,
                                                       ctx,
                                                       &outJson,
                                                       &errOut);
        NSString *errMsg = mc_consume_rust_str(errOut);
        if (outJson) machbox_free_string(outJson);
        free(ctx);

        dispatch_async(dispatch_get_main_queue(), ^{
            [self stopSilentAudioKeepalive];
            [self endBgTaskSafely];
            self.isDownloading = NO;
            self.cancelDownloadBtn.enabled = NO;

            if (rc == MACHBOX_ERR_CANCELLED) {
                self.actionInstallBtn.enabled = YES;
                self.progressLabel.text = MCLoc(@"已暂停下载 (断点位图已保存，可随时继续)", @"Paused (resume bitmap saved)");
                return;
            }
            if (rc != MACHBOX_OK) {
                self.actionInstallBtn.enabled = YES;
                self.progressLabel.text = errMsg ?: MCLoc(@"下载失败", @"Download failed");
                [self showAlert:MCLoc(@"下载出错", @"Download Error") message:self.progressLabel.text];
                return;
            }

            self.progressBar.progress = 1.0f;
            self.progressLabel.text = MCLoc(@"下载校验完成，正在执行端侧换壳/新 Inode 签名...", @"Verified. Staging & signing on-device...");
            [self runStageAndSign];
        });
    });
}

- (void)updateProgressUIForTask:(uint64_t)taskId
                     downloaded:(uint64_t)downloaded
                          total:(uint64_t)total
                      speedMBps:(double)speedMBps {
    if (taskId != self.activeDownloadTaskId || !self.isDownloading) return;
    float frac = total > 0 ? (float)((double)downloaded / (double)total) : 0.0f;
    self.progressBar.progress = MAX(0.0f, MIN(1.0f, frac));
    double doneMB = (double)downloaded / (1024.0 * 1024.0);
    double totMB = (double)total / (1024.0 * 1024.0);
    self.progressLabel.text = [NSString stringWithFormat:@"%.1f / %.1f MB · %.2f MB/s", doneMB, totMB, speedMBps];
}

- (void)cancelDownloadTapped {
    if (self.isDownloading && self.activeDownloadTaskId != 0) {
        machbox_steam_cancel_task(self.activeDownloadTaskId);
    }
}

- (void)runStageAndSign {
    if (!self.pendingRawDir.length || !self.pendingStagedDir.length || !self.pendingPlanJSON.length) return;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *errMsg = nil;
        NSInteger signedCnt = 0;
        MCStageSignStatus st = [MCOnDevicePackager stageAndSignGameFromDir:self.pendingRawDir
                                                                 toGameDir:self.pendingStagedDir
                                                           installPlanJSON:self.pendingPlanJSON
                                                             appSupportDir:[self effectiveAppSupportDir]
                                                            outManifestDir:nil
                                                              outSignedCnt:&signedCnt
                                                                  outError:&errMsg];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (st == MCStageSignStatusNeedsP12) {
                [self promptOnDemandP12Picker:errMsg];
                return;
            }
            if (st != MCStageSignStatusSuccess) {
                self.actionInstallBtn.enabled = YES;
                [self showAlert:MCLoc(@"端侧组装/签名失败", @"Packaging / Signing Failed")
                        message:errMsg ?: @"Unknown error"];
                return;
            }
            self.progressLabel.text = [NSString stringWithFormat:MCLoc(@"✅ 已入库游戏库 (签名模块 %ld 个)", @"✅ Installed into Library (%ld signed binaries)"), (long)signedCnt];
            if (self.onLibraryUpdated) self.onLibraryUpdated();
            [self showAlert:MCLoc(@"安装完成", @"Installation Complete")
                    message:self.progressLabel.text];
        });
    });
}

- (void)promptOnDemandP12Picker:(nullable NSString *)reason {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:MCLoc(@"需要导入 .p12 签名证书", @"Certificate (.p12) Required")
                                                               message:reason ?: MCLoc(@"该游戏包含原生 ARM64 模块，请选择个人 .p12 证书（仅首次需要）。", @"Select a .p12 certificate to sign native ARM64 binaries.")
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:MCLoc(@"稍后", @"Later") style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:MCLoc(@"选择 .p12 文件", @"Choose .p12 File") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *act) {
        UTType *p12Type = [UTType typeWithIdentifier:@"com.rsa.pkcs-12"] ?: UTTypeData;
        UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[p12Type, UTTypeData] asCopy:YES];
        p.delegate = self;
        [self presentViewController:p animated:YES completion:nil];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)importP12Data:(NSData *)data filename:(NSString *)filename password:(nullable NSString *)password {
    NSString *team = nil, *cn = nil, *err = nil;
    int rc = [MCOnDevicePackager validateAndSaveP12Data:data
                                               password:password
                                          appSupportDir:[self effectiveAppSupportDir]
                                                outTeam:&team
                                                  outCN:&cn
                                               outError:&err];
    if (rc == 1) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:MCLoc(@"输入 .p12 证书密码", @"Enter .p12 Password")
                                                                   message:[NSString stringWithFormat:MCLoc(@"请输入 %@ 的导出密码", @"Enter export password for %@"), filename]
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [a addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.secureTextEntry = YES; }];
        [a addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
        [a addAction:[UIAlertAction actionWithTitle:MCLoc(@"确定", @"OK") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *act) {
            [self importP12Data:data filename:filename password:a.textFields.firstObject.text ?: @""];
        }]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }
    if (rc != 0) {
        [self showAlert:MCLoc(@"证书校验失败", @"Certificate Validation Failed") message:err ?: @"Invalid certificate"];
        return;
    }
    [self runStageAndSign];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *u = urls.firstObject;
    if (!u) return;
    NSData *d = [NSData dataWithContentsOfURL:u];
    if (!d.length) return;
    [self importP12Data:d filename:u.lastPathComponent password:nil];
}

#pragma mark - TableView, TextField & Gamepad Navigation

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return (NSInteger)self.appResults.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"app"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"app"];
        cell.backgroundColor = UIColor.clearColor;
        cell.textLabel.textColor = UIColor.whiteColor;
        cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.75 alpha:0.85];
    }
    NSDictionary *item = self.appResults[(NSUInteger)indexPath.row];
    cell.textLabel.text = [item[@"name"] description] ?: @"App";
    NSString *price = [item[@"price_text"] isKindOfClass:NSString.class] ? [NSString stringWithFormat:@" · %@", item[@"price_text"]] : @"";
    cell.detailTextLabel.text = [NSString stringWithFormat:@"AppID %@%@", item[@"app_id"] ?: @"0", price];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row >= (NSInteger)self.appResults.count) return;
    self.tableFocusRow = indexPath.row;
    NSDictionary *item = self.appResults[(NSUInteger)indexPath.row];
    uint32_t appId = [item[@"app_id"] unsignedIntValue];
    [self runPreFlightPlanForAppId:appId fallbackTitle:[item[@"name"] description] ?: @"Game"];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    if (textField == self.searchField) {
        [self searchOrInspectTapped];
    }
    return YES;
}

- (void)handleGamepadAction:(MCGamepadAction)action {
    if (action == MCGamepadActionBack) {
        [self closeTapped];
        return;
    }
    if (self.storeContainer.hidden || !self.appResults.count) return;
    if (action == MCGamepadActionUp && self.tableFocusRow > 0) {
        self.tableFocusRow--;
        [self.resultsTable selectRowAtIndexPath:[NSIndexPath indexPathForRow:self.tableFocusRow inSection:0]
                                       animated:YES
                                 scrollPosition:UITableViewScrollPositionMiddle];
    } else if (action == MCGamepadActionDown && self.tableFocusRow + 1 < (NSInteger)self.appResults.count) {
        self.tableFocusRow++;
        [self.resultsTable selectRowAtIndexPath:[NSIndexPath indexPathForRow:self.tableFocusRow inSection:0]
                                       animated:YES
                                 scrollPosition:UITableViewScrollPositionMiddle];
    } else if (action == MCGamepadActionConfirm) {
        NSDictionary *item = self.appResults[(NSUInteger)self.tableFocusRow];
        [self runPreFlightPlanForAppId:[item[@"app_id"] unsignedIntValue]
                         fallbackTitle:[item[@"name"] description] ?: @"Game"];
    } else if (action == MCGamepadActionX && self.actionInstallBtn.enabled) {
        [self startDownloadTapped];
    }
}

- (void)showAlert:(NSString *)title message:(NSString *)msg {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:MCLoc(@"好", @"OK") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

@end
