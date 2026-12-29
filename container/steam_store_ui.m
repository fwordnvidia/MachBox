#import "steam_store_ui.h"
#import "diag_ring.h"
#import "include/machbox_core.h"
#import "keychain_vault.h"
#import "mc_i18n.h"
#import "ondevice_packager.h"
#import "storage_manager.h"
#import "ui_components.h"

#import <AVFoundation/AVFoundation.h>
#import <CFNetwork/CFNetwork.h>
#import <CoreImage/CoreImage.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

@interface MCSteamStoreViewController ()

@property (nonatomic, strong) NSDictionary *activeSession;
@property (nonatomic, copy, nullable) NSString *qrClientId;
@property (nonatomic, copy, nullable) NSString *qrRequestId;
@property (nonatomic, copy, nullable) NSString *qrChallengeUrl;
@property (nonatomic, strong, nullable) NSTimer *qrPollTimer;
@property (nonatomic) UIBackgroundTaskIdentifier qrBgTaskId;
@property (nonatomic) BOOL qrNeedsImmediateForegroundPoll;

@property (nonatomic, copy) NSArray<NSDictionary *> *appResults;
@property (nonatomic, copy) NSArray<NSDictionary *> *allOwnedApps;
@property (nonatomic) BOOL ownedSessionRefreshed;
@property (nonatomic) BOOL ownedLicenseSynced;
@property (nonatomic) BOOL ownedSyncCompleted;
@property (nonatomic, copy, nullable) NSString *ownedLastError;
@property (nonatomic, copy) NSArray<NSString *> *ownedLastWarnings;
@property (nonatomic, strong, nullable) UILabel *headerTitleLabel;
@property (nonatomic, strong, nullable) NSDictionary *pendingPlan;
@property (nonatomic, copy, nullable) NSString *pendingRawDir;
@property (nonatomic, copy, nullable) NSString *pendingStagedDir;
@property (nonatomic, copy, nullable) NSString *pendingPlanJSON;

@property (nonatomic) uint64_t activeDownloadTaskId;
@property (nonatomic) BOOL isDownloading;
@property (nonatomic) UIBackgroundTaskIdentifier bgTaskId;
@property (nonatomic, strong, nullable) AVAudioPlayer *silentPlayer;
@property (nonatomic, strong) UISwitch *keepaliveSwitch;

// Auth views (0 external jump buttons — 1:1 native on-device login + secondary QR)
@property (nonatomic, strong) UIView *authContainer;
@property (nonatomic, strong) UISegmentedControl *authModeSegment;
@property (nonatomic, strong) UIScrollView *authScrollView;
@property (nonatomic, strong) UIView *credFormCard;
@property (nonatomic, strong) UIView *guardConfirmCard;
@property (nonatomic, strong) UILabel *guardPromptLabel;
@property (nonatomic, strong) UIActivityIndicatorView *guardSpinner;
@property (nonatomic, strong) MCGlassButton *loginSubmitBtn;
@property (nonatomic, strong) MCGlassButton *guardVerifyBtn;
@property (nonatomic, strong) UIButton *passEyeBtn;
@property (nonatomic, strong) UIView *qrCardView;
@property (nonatomic, strong) UIImageView *qrImageView;
@property (nonatomic, strong) UIActivityIndicatorView *qrSpinner;
@property (nonatomic, strong) UILabel *qrStatusLabel;
@property (nonatomic, strong) MCGlassButton *qrGenerateBtn;
@property (nonatomic) BOOL isFetchingQr;
@property (nonatomic) BOOL isPollingQr;
@property (nonatomic) BOOL isSubmittingCred;
@property (nonatomic) BOOL viewDismissed;
@property (nonatomic) NSInteger qrPollConsecutiveErrors;
@property (nonatomic) NSInteger foregroundPollCount;
@property (nonatomic, strong) UITextField *userField;
@property (nonatomic, strong) UITextField *passField;
@property (nonatomic, strong) UITextField *guardField;
@property (nonatomic, copy, nullable) NSString *credClientId;
@property (nonatomic, copy, nullable) NSString *credRequestId;
@property (nonatomic, copy, nullable) NSString *credSteamId;
@property (nonatomic, copy, nullable) NSString *credGuardType;
@property (nonatomic, copy, nullable) NSString *credAccountName;
@property (nonatomic, strong, nullable) NSTimer *credPollTimer;
@property (nonatomic) BOOL isPollingCred;
@property (nonatomic) BOOL credNeedsImmediateForegroundPoll;

// Store / Library views
@property (nonatomic, strong) UIView *storeContainer;
@property (nonatomic, strong) UILabel *accountStatusLabel;
@property (nonatomic, strong) UILabel *runnerStatusLabel;
@property (nonatomic, strong) UISegmentedControl *modeSegment;
@property (nonatomic, strong) UITextField *searchField;
@property (nonatomic, strong) UITableView *resultsTable;
@property (nonatomic, strong) UILabel *listCountLabel;
@property (nonatomic, strong) UISegmentedControl *ownedFilterSeg;
@property (nonatomic, strong) UIButton *syncStatusButton;
@property (nonatomic, strong) NSLayoutConstraint *syncStatusHeightConstraint;
@property (nonatomic, strong) MCGlassButton *refreshButton;
@property (nonatomic, strong) UIRefreshControl *ownedRefreshControl;
@property (nonatomic) BOOL ownedSyncInFlight;
@property (nonatomic) BOOL libraryDirty;
@property (nonatomic) BOOL autoInstallPlanRequested;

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
- (void)autoInstallWaitForSession:(NSInteger)attempts;

@end

static NSDictionary *sMCRecentSteamSession = nil;
static NSMutableDictionary *sMCPendingAuthState = nil;

static NSString *mc_guard_data_key(NSString *accountName) {
    NSString *norm = [[accountName ?: @"" stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
    return [NSString stringWithFormat:@"mc.steam.guard_data.%@", norm];
}

static NSString * _Nullable mc_load_guard_data(NSString *accountName) {
    if (!accountName.length) return nil;
    NSString *v = [NSUserDefaults.standardUserDefaults stringForKey:mc_guard_data_key(accountName)];
    return v.length ? v : nil;
}

static void mc_save_guard_data(NSString *accountName, NSString * _Nullable guardData) {
    if (!accountName.length || !guardData.length) return;
    [NSUserDefaults.standardUserDefaults setObject:guardData forKey:mc_guard_data_key(accountName)];
}

static dispatch_queue_t mc_steam_audio_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.machbox.steam.audio", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static int mc_parse_loopback_proxy_url(const char *val, int *out_port, int *out_is_ipv6) {
    if (!val || !val[0]) return 0;
    const char *p = val;
    while (*p == ' ' || *p == '\t') p++;
    const char *scheme = strstr(p, "://");
    if (scheme) p = scheme + 3;
    const char *slash = strchr(p, '/');
    size_t authority_len = slash ? (size_t)(slash - p) : strlen(p);
    if (authority_len == 0 || authority_len >= 256) return 0;

    char buf[256];
    memcpy(buf, p, authority_len);
    buf[authority_len] = '\0';

    char *at = strrchr(buf, '@');
    char *hp = at ? (at + 1) : buf;
    char *host = hp;
    char *port_str = NULL;
    int is_ipv6 = 0;

    if (hp[0] == '[') {
        char *rb = strchr(hp, ']');
        if (!rb) return 0;
        *rb = '\0';
        host = hp + 1;
        is_ipv6 = 1;
        if (rb[1] == ':') port_str = rb + 2;
    } else {
        char *last_colon = strrchr(hp, ':');
        char *first_colon = strchr(hp, ':');
        if (last_colon && first_colon == last_colon) {
            *last_colon = '\0';
            port_str = last_colon + 1;
        } else if (first_colon && first_colon != last_colon) {
            // Bare unbracketed IPv6 without port (e.g. ::1)
            is_ipv6 = 1;
        }
    }

    if (strcasecmp(host, "127.0.0.1") == 0) {
        is_ipv6 = 0;
    } else if (strcasecmp(host, "::1") == 0) {
        is_ipv6 = 1;
    } else if (strcasecmp(host, "localhost") == 0) {
        is_ipv6 = 0;
    } else {
        return 0;
    }

    if (!port_str || !port_str[0]) return 0;
    char *endp = NULL;
    long port = strtol(port_str, &endp, 10);
    if (!endp || *endp != '\0' || port <= 0 || port > 65535) return 0;

    if (out_port) *out_port = (int)port;
    if (out_is_ipv6) *out_is_ipv6 = is_ipv6;
    return 1;
}

static int mc_loopback_port_is_listening(int port, int is_ipv6) {
    if (port <= 0 || port > 65535) return 0;
    int family = is_ipv6 ? AF_INET6 : AF_INET;
    int fd = socket(family, SOCK_STREAM, 0);
    if (fd < 0) return 0;

    int one = 1;
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    int rc = -1;
    if (is_ipv6) {
        struct sockaddr_in6 addr6;
        memset(&addr6, 0, sizeof(addr6));
        addr6.sin6_family = AF_INET6;
        addr6.sin6_port = htons((uint16_t)port);
        addr6.sin6_addr = in6addr_loopback;
        rc = connect(fd, (const struct sockaddr *)&addr6, sizeof(addr6));
    } else {
        struct sockaddr_in addr4;
        memset(&addr4, 0, sizeof(addr4));
        addr4.sin_family = AF_INET;
        addr4.sin_port = htons((uint16_t)port);
        addr4.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        rc = connect(fd, (const struct sockaddr *)&addr4, sizeof(addr4));
    }

    int ok = 0;
    if (rc == 0) {
        ok = 1;
    } else if (errno == EINPROGRESS) {
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLOUT;
        pfd.revents = 0;
        if (poll(&pfd, 1, 150) > 0 && (pfd.revents & POLLOUT)) {
            int so_err = 0;
            socklen_t slen = sizeof(so_err);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &slen) == 0 && so_err == 0) {
                ok = 1;
            }
        }
    }
    close(fd);
    return ok;
}

void MCSanitizeDeadLoopbackProxyEnv(void) {
    static const char *const kProxyVars[] = {
        "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY",
        "http_proxy", "https_proxy", "all_proxy",
    };
    for (size_t i = 0; i < sizeof(kProxyVars) / sizeof(kProxyVars[0]); i++) {
        const char *key = kProxyVars[i];
        const char *val = getenv(key);
        if (!val || !val[0]) continue;
        int port = 0;
        int is_ipv6 = 0;
        if (mc_parse_loopback_proxy_url(val, &port, &is_ipv6) &&
            !mc_loopback_port_is_listening(port, is_ipv6)) {
            NSString *valCopy = [NSString stringWithUTF8String:val] ?: @"(non-utf8)";
            unsetenv(key);
            NSLog(@"[MCProxy] Cleared unreachable loopback %s=%@", key, valCopy);
        }
    }
}

void MCSanitizeWinePrefixProxyRegistry(NSString *prefixDir) {
    MCSanitizeDeadLoopbackProxyEnv();
    if (!prefixDir.length) return;

    const char *httpProxy = getenv("HTTP_PROXY") ?: getenv("http_proxy");
    const char *httpsProxy = getenv("HTTPS_PROXY") ?: getenv("https_proxy");
    if ((httpProxy && httpProxy[0]) || (httpsProxy && httpsProxy[0])) {
        return;
    }

    NSString *userRegPath = [prefixDir stringByAppendingPathComponent:@"user.reg"];
    if (![NSFileManager.defaultManager fileExistsAtPath:userRegPath]) return;

    NSError *readErr = nil;
    NSString *regText = [NSString stringWithContentsOfFile:userRegPath
                                                  encoding:NSUTF8StringEncoding
                                                     error:&readErr];
    if (!regText.length || readErr) return;
    if (![regText containsString:@"\"ProxyEnable\"=dword:00000001"]) return;

    NSString *updated = [regText stringByReplacingOccurrencesOfString:@"\"ProxyEnable\"=dword:00000001"
                                                           withString:@"\"ProxyEnable\"=dword:00000000"];
    NSError *writeErr = nil;
    if ([updated writeToFile:userRegPath atomically:YES encoding:NSUTF8StringEncoding error:&writeErr]) {
        NSLog(@"[MCProxy] Reset ProxyEnable=0 in %@", userRegPath);
    }
}

static BOOL mc_proxy_target_is_usable(NSString *host, NSInteger port) {
    if (![host isKindOfClass:NSString.class] || !host.length || port <= 0 || port > 65535) {
        return NO;
    }
    NSString *candidate = [NSString stringWithFormat:@"http://%@:%ld", host, (long)port];
    int parsedPort = 0;
    int isIPv6 = 0;
    if (mc_parse_loopback_proxy_url(candidate.UTF8String, &parsedPort, &isIPv6)) {
        return mc_loopback_port_is_listening(parsedPort, isIPv6) ? YES : NO;
    }
    return YES;
}

static void mc_sync_system_proxy_env(void) {
    static BOOL sManagedHttpsProxy = NO;
    static BOOL sManagedHttpProxy = NO;

    MCSanitizeDeadLoopbackProxyEnv();

    CFDictionaryRef cfSettings = CFNetworkCopySystemProxySettings();
    if (!cfSettings) return;
    NSDictionary *settings = (__bridge_transfer NSDictionary *)cfSettings;

    BOOL httpsOn = [settings[(__bridge NSString *)CFSTR("HTTPSEnable")] boolValue];
    NSString *httpsHost = settings[(__bridge NSString *)CFSTR("HTTPSProxy")];
    NSInteger httpsPort = [settings[(__bridge NSString *)CFSTR("HTTPSPort")] integerValue];

    BOOL httpOn = [settings[(__bridge NSString *)CFSTR("HTTPEnable")] boolValue];
    NSString *httpHost = settings[(__bridge NSString *)CFSTR("HTTPProxy")];
    NSInteger httpPort = [settings[(__bridge NSString *)CFSTR("HTTPPort")] integerValue];

    BOOL httpsUsable = httpsOn && mc_proxy_target_is_usable(httpsHost, httpsPort);
    BOOL httpUsable = httpOn && mc_proxy_target_is_usable(httpHost, httpPort);

    if (httpsUsable) {
        NSString *url = [NSString stringWithFormat:@"http://%@:%ld", httpsHost, (long)httpsPort];
        setenv("HTTPS_PROXY", url.UTF8String, 1);
        sManagedHttpsProxy = YES;
        NSLog(@"MC Steam proxy env HTTPS_PROXY=%@:%ld", httpsHost, (long)httpsPort);
    } else if (httpUsable) {
        NSString *url = [NSString stringWithFormat:@"http://%@:%ld", httpHost, (long)httpPort];
        setenv("HTTPS_PROXY", url.UTF8String, 1);
        sManagedHttpsProxy = YES;
        NSLog(@"MC Steam proxy env HTTPS_PROXY(via HTTP)=%@:%ld", httpHost, (long)httpPort);
    } else if (sManagedHttpsProxy) {
        unsetenv("HTTPS_PROXY");
        sManagedHttpsProxy = NO;
    }

    if (httpUsable) {
        NSString *url = [NSString stringWithFormat:@"http://%@:%ld", httpHost, (long)httpPort];
        setenv("HTTP_PROXY", url.UTF8String, 1);
        sManagedHttpProxy = YES;
    } else if (sManagedHttpProxy) {
        unsetenv("HTTP_PROXY");
        sManagedHttpProxy = NO;
    }
}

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
    mc_sync_system_proxy_env();
    self.appResults = @[];
    self.allOwnedApps = @[];
    self.bgTaskId = UIBackgroundTaskInvalid;
    self.qrBgTaskId = UIBackgroundTaskInvalid;
    self.tableFocusRow = 0;
    self.view.backgroundColor = [UIColor colorWithRed:0.05 green:0.07 blue:0.11 alpha:1.0];

    [self buildUI];
    [self tryAutoRestoreSession];
    if (getenv("MC_STEAM_AUTO_INSTALL_APPID")) {
        [self autoInstallWaitForSession:0];
    }

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(onAppDidEnterBackgroundForQr:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(onAppWillEnterForegroundForQr:) name:UIApplicationWillEnterForegroundNotification object:nil];
    [nc addObserver:self selector:@selector(onAppWillEnterForegroundForQr:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(onKeyboardWillChangeFrame:) name:UIKeyboardWillChangeFrameNotification object:nil];
    [nc addObserver:self selector:@selector(onKeyboardWillHide:) name:UIKeyboardWillHideNotification object:nil];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.viewDismissed = NO;
    [[MCGamepadNavigator shared] pushTarget:self];
    [self restorePendingAuthStateIfNeeded];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    self.viewDismissed = YES;
    if (self.libraryDirty) {
        self.libraryDirty = NO;
        if (self.onLibraryUpdated) self.onLibraryUpdated();
    }
    [[MCGamepadNavigator shared] popTarget:self];
    [self.qrPollTimer invalidate];
    self.qrPollTimer = nil;
    [self.credPollTimer invalidate];
    self.credPollTimer = nil;
    [self endQrBackgroundTask];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    self.viewDismissed = YES;
    [self.view endEditing:YES];
    [self.qrPollTimer invalidate];
    self.qrPollTimer = nil;
    [self.credPollTimer invalidate];
    self.credPollTimer = nil;
    if (self.isBeingDismissed || self.movingFromParentViewController) {
        self.resultsTable.dataSource = nil;
        self.resultsTable.delegate = nil;
        self.searchField.delegate = nil;
        self.searchField.inputAccessoryView = nil;
        self.userField.delegate = nil;
        self.userField.inputAccessoryView = nil;
        self.passField.delegate = nil;
        self.passField.inputAccessoryView = nil;
        self.guardField.delegate = nil;
        self.guardField.inputAccessoryView = nil;
    }
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_qrPollTimer invalidate];
    _qrPollTimer = nil;
    [_credPollTimer invalidate];
    _credPollTimer = nil;
    [self endQrBackgroundTask];
    [self stopSilentAudioKeepalive];
}

#pragma mark - UI Construction

- (void)buildUI {
    UIColor *accent = self.accentColor ?: [UIColor colorWithRed:0.18 green:0.88 blue:0.81 alpha:1.0];
    UILayoutGuide *sg = self.view.safeAreaLayoutGuide;

    // Header strip
    UIView *hdr = [UIView new];
    hdr.translatesAutoresizingMaskIntoConstraints = NO;
    [hdr setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    [self.view addSubview:hdr];

    UILabel *titleLbl = [UILabel new];
    titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
    titleLbl.font = [UIFont systemFontOfSize:19 weight:UIFontWeightBold];
    titleLbl.textColor = UIColor.whiteColor;
    NSString *appVer = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (![appVer isKindOfClass:NSString.class] || !appVer.length) appVer = @"0.8.1";
    titleLbl.text = [NSString stringWithFormat:MCLoc(@"Steam 端侧直装 (v%@)", @"On-Device Steam Installer (v%@)"), appVer];
    self.headerTitleLabel = titleLbl;
    [titleLbl setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];

    UILabel *accLbl = [UILabel new];
    accLbl.translatesAutoresizingMaskIntoConstraints = NO;
    accLbl.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    accLbl.textColor = [UIColor colorWithWhite:0.78 alpha:0.9];
    accLbl.text = MCLoc(@"未登录", @"Not Signed In");
    [accLbl setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    self.accountStatusLabel = accLbl;

    MCGlassButton *closeBtn = [MCGlassButton buttonWithTitle:MCLoc(@"关闭", @"Close")
                                                  symbolName:@"xmark"
                                                       style:MCGlassButtonStyleGlass];
    closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [closeBtn addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];

    MCGlassButton *logoutBtn = [MCGlassButton buttonWithTitle:MCLoc(@"切换账号", @"Switch Account")
                                                   symbolName:@"rectangle.portrait.and.arrow.right"
                                                        style:MCGlassButtonStyleGlass];
    logoutBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [logoutBtn addTarget:self action:@selector(logoutTapped) forControlEvents:UIControlEventTouchUpInside];

    [hdr addSubview:titleLbl];
    [hdr addSubview:accLbl];
    [hdr addSubview:logoutBtn];
    [hdr addSubview:closeBtn];

    [NSLayoutConstraint activateConstraints:@[
        [hdr.topAnchor constraintEqualToAnchor:sg.topAnchor constant:8],
        [hdr.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:16],
        [hdr.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-16],
        [hdr.heightAnchor constraintGreaterThanOrEqualToConstant:38],
        [titleLbl.topAnchor constraintEqualToAnchor:hdr.topAnchor],
        [titleLbl.leadingAnchor constraintEqualToAnchor:hdr.leadingAnchor],
        [accLbl.topAnchor constraintEqualToAnchor:titleLbl.bottomAnchor constant:2],
        [accLbl.leadingAnchor constraintEqualToAnchor:hdr.leadingAnchor],
        [accLbl.bottomAnchor constraintEqualToAnchor:hdr.bottomAnchor],
        [closeBtn.trailingAnchor constraintEqualToAnchor:hdr.trailingAnchor],
        [closeBtn.centerYAnchor constraintEqualToAnchor:hdr.centerYAnchor],
        [closeBtn.heightAnchor constraintEqualToConstant:32],
        [logoutBtn.trailingAnchor constraintEqualToAnchor:closeBtn.leadingAnchor constant:-8],
        [logoutBtn.centerYAnchor constraintEqualToAnchor:hdr.centerYAnchor],
        [logoutBtn.heightAnchor constraintEqualToConstant:32],
    ]];

    // Runner Status + Keepalive row
    UIView *infoStrip = [UIView new];
    infoStrip.translatesAutoresizingMaskIntoConstraints = NO;
    [infoStrip setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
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
        [infoStrip.topAnchor constraintEqualToAnchor:hdr.bottomAnchor constant:4],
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
        [body.topAnchor constraintEqualToAnchor:infoStrip.bottomAnchor constant:6],
        [body.leadingAnchor constraintEqualToAnchor:hdr.leadingAnchor],
        [body.trailingAnchor constraintEqualToAnchor:hdr.trailingAnchor],
        [body.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor constant:-8],
    ]];

    [self buildAuthViewIn:body accent:accent];
    [self buildStoreViewIn:body accent:accent];
    self.storeContainer.hidden = YES;

    UITapGestureRecognizer *dismissTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismissKeyboardTap:)];
    dismissTap.cancelsTouchesInView = NO;
    dismissTap.delaysTouchesBegan = NO;
    dismissTap.delaysTouchesEnded = NO;
    dismissTap.delegate = self;
    [self.view addGestureRecognizer:dismissTap];
}

- (void)dismissKeyboardTap:(UITapGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateEnded) {
        [self.view endEditing:YES];
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    (void)gestureRecognizer;
    UIView *v = touch.view;
    while (v && v != self.view) {
        if ([v isKindOfClass:UITextField.class] || [v isKindOfClass:UITextView.class]) {
            return NO;
        }
        v = v.superview;
    }
    return YES;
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
    MCAttachKeyboardDismissAccessory(tf);
    [tf.heightAnchor constraintEqualToConstant:32].active = YES;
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

    // Top 2-mode segmented control (default 0: On-Device Direct Password Login; 0 external jump buttons)
    UISegmentedControl *modeSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"📱 本机账号直登", @"This Device Login"),
        MCLoc(@"📷 另一台手机扫码", @"Scan From Other Phone"),
    ]];
    modeSeg.translatesAutoresizingMaskIntoConstraints = NO;
    modeSeg.accessibilityIdentifier = @"steam_auth_mode_segment";
    modeSeg.selectedSegmentIndex = 0;
    modeSeg.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    modeSeg.selectedSegmentTintColor = accent;
    [modeSeg setTitleTextAttributes:@{
        NSForegroundColorAttributeName: [UIColor colorWithWhite:0.90 alpha:1.0],
        NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold],
    } forState:UIControlStateNormal];
    [modeSeg setTitleTextAttributes:@{
        NSForegroundColorAttributeName: UIColor.blackColor,
        NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightBold],
    } forState:UIControlStateSelected];
    [modeSeg addTarget:self action:@selector(authModeChanged:) forControlEvents:UIControlEventValueChanged];
    [wrap addSubview:modeSeg];
    self.authModeSegment = modeSeg;

    // Keyboard-avoiding scroll container (keeps focused field & primary button visible in iPhone Air landscape)
    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    scroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    scroll.showsVerticalScrollIndicator = YES;
    [wrap addSubview:scroll];
    self.authScrollView = scroll;

    UIView *content = [UIView new];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:content];

    [NSLayoutConstraint activateConstraints:@[
        [modeSeg.topAnchor constraintEqualToAnchor:wrap.topAnchor constant:2],
        [modeSeg.centerXAnchor constraintEqualToAnchor:wrap.centerXAnchor],
        [modeSeg.widthAnchor constraintLessThanOrEqualToConstant:440],
        [modeSeg.leadingAnchor constraintGreaterThanOrEqualToAnchor:wrap.leadingAnchor constant:16],
        [modeSeg.trailingAnchor constraintLessThanOrEqualToAnchor:wrap.trailingAnchor constant:-16],
        [modeSeg.heightAnchor constraintEqualToConstant:32],
        [scroll.topAnchor constraintEqualToAnchor:modeSeg.bottomAnchor constant:10],
        [scroll.leadingAnchor constraintEqualToAnchor:wrap.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:wrap.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:wrap.bottomAnchor],
        [content.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [content.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [content.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [content.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
    ]];

    // Mode 0A: Direct Credentials Form (iOS AutoFill Username + Password)
    MCGlassSurfaceView *credCard = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemThinMaterialDark cornerRadius:16];
    credCard.translatesAutoresizingMaskIntoConstraints = NO;
    [credCard setBorderColor:[UIColor colorWithWhite:1.0 alpha:0.16] width:0.75];
    self.credFormCard = credCard;

    UILabel *credTitle = [UILabel new];
    credTitle.font = [UIFont systemFontOfSize:15.5 weight:UIFontWeightBold];
    credTitle.textColor = UIColor.whiteColor;
    credTitle.text = MCLoc(@"本机 Steam 账号直登", @"Sign In Directly With Steam Account");

    UILabel *credSub = [UILabel new];
    credSub.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    credSub.textColor = [UIColor colorWithWhite:0.76 alpha:0.95];
    credSub.numberOfLines = 2;
    credSub.text = MCLoc(@"使用 Steam 账号名（非邮箱），密码仅在本地经 Valve RSA 公钥加密发送，支持 iOS 系统密码自动填充。",
                         @"Use your Steam account name (not email). Password is encrypted locally with Valve RSA and never stored.");

    UITextField *userTf = [self makeStyledFieldWithPlaceholder:MCLoc(@"Steam 账号名", @"Steam Account Name") secure:NO];
    userTf.accessibilityIdentifier = @"steam_username_field";
    userTf.textContentType = UITextContentTypeUsername;
    userTf.keyboardType = UIKeyboardTypeASCIICapable;
    userTf.autocorrectionType = UITextAutocorrectionTypeNo;
    userTf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    userTf.returnKeyType = UIReturnKeyNext;
    [userTf addTarget:self action:@selector(onAuthFieldEditingDidBegin:) forControlEvents:UIControlEventEditingDidBegin];
    [userTf.heightAnchor constraintEqualToConstant:38].active = YES;
    self.userField = userTf;

    UITextField *passTf = [self makeStyledFieldWithPlaceholder:MCLoc(@"Steam 密码 (RSA 加密传输)", @"Password (encrypted with Valve RSA)") secure:YES];
    passTf.accessibilityIdentifier = @"steam_password_field";
    passTf.textContentType = UITextContentTypePassword;
    passTf.secureTextEntry = YES;
    passTf.autocorrectionType = UITextAutocorrectionTypeNo;
    passTf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    passTf.returnKeyType = UIReturnKeyGo;
    [passTf addTarget:self action:@selector(onAuthFieldEditingDidBegin:) forControlEvents:UIControlEventEditingDidBegin];
    [passTf.heightAnchor constraintEqualToConstant:38].active = YES;

    UIButton *eyeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    eyeBtn.frame = CGRectMake(0, 0, 36, 36);
    eyeBtn.tintColor = [UIColor colorWithWhite:0.8 alpha:0.9];
    [eyeBtn setImage:[UIImage systemImageNamed:@"eye"] forState:UIControlStateNormal];
    [eyeBtn addTarget:self action:@selector(togglePasswordVisibility) forControlEvents:UIControlEventTouchUpInside];
    passTf.rightView = eyeBtn;
    passTf.rightViewMode = UITextFieldViewModeAlways;
    self.passEyeBtn = eyeBtn;
    self.passField = passTf;

    MCGlassButton *loginBtn = [MCGlassButton buttonWithTitle:MCLoc(@"立即登录", @"Sign In")
                                                  symbolName:@"person.badge.key.fill"
                                                       style:MCGlassButtonStylePrimary];
    loginBtn.accessibilityIdentifier = @"steam_login_submit_btn";
    loginBtn.accentColor = accent;
    [loginBtn addTarget:self action:@selector(loginCredTapped) forControlEvents:UIControlEventTouchUpInside];
    self.loginSubmitBtn = loginBtn;

    UIStackView *credStack = [[UIStackView alloc] initWithArrangedSubviews:@[credTitle, credSub, userTf, passTf, loginBtn]];
    credStack.axis = UILayoutConstraintAxisVertical;
    credStack.spacing = 9;
    credStack.translatesAutoresizingMaskIntoConstraints = NO;
    [credCard.contentContainer addSubview:credStack];
    [NSLayoutConstraint activateConstraints:@[
        [loginBtn.heightAnchor constraintEqualToConstant:40],
        [credStack.topAnchor constraintEqualToAnchor:credCard.contentContainer.topAnchor constant:14],
        [credStack.leadingAnchor constraintEqualToAnchor:credCard.contentContainer.leadingAnchor constant:18],
        [credStack.trailingAnchor constraintEqualToAnchor:credCard.contentContainer.trailingAnchor constant:-18],
        [credStack.bottomAnchor constraintEqualToAnchor:credCard.contentContainer.bottomAnchor constant:-14],
    ]];

    // Mode 0B: In-place Steam Guard Confirmation Card (NO external jump button!)
    MCGlassSurfaceView *guardCard = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemThinMaterialDark cornerRadius:16];
    guardCard.translatesAutoresizingMaskIntoConstraints = NO;
    [guardCard setBorderColor:[accent colorWithAlphaComponent:0.45] width:1.0];
    guardCard.hidden = YES;
    self.guardConfirmCard = guardCard;

    UILabel *gTitle = [UILabel new];
    gTitle.font = [UIFont systemFontOfSize:15.5 weight:UIFontWeightBold];
    gTitle.textColor = UIColor.whiteColor;
    gTitle.text = MCLoc(@"Steam Guard 登录确认", @"Steam Guard Confirmation");

    UIActivityIndicatorView *gSpin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    gSpin.color = accent;
    gSpin.hidesWhenStopped = NO;
    [gSpin startAnimating];
    self.guardSpinner = gSpin;

    UILabel *gPrompt = [UILabel new];
    gPrompt.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    gPrompt.textColor = [UIColor colorWithWhite:0.90 alpha:1.0];
    gPrompt.numberOfLines = 0;
    gPrompt.text = MCLoc(@"已向你的 Steam 手机令牌发送登录确认通知：直接下拉屏幕顶部系统推送横幅点『批准』，或在下方输入 5 位验证码",
                         @"A Steam Guard notification was sent. Pull down the notification banner to Approve, or enter your 5-character code below.");
    self.guardPromptLabel = gPrompt;

    UIStackView *gStatusRow = [[UIStackView alloc] initWithArrangedSubviews:@[gSpin, gPrompt]];
    gStatusRow.axis = UILayoutConstraintAxisHorizontal;
    gStatusRow.alignment = UIStackViewAlignmentTop;
    gStatusRow.spacing = 10;

    UITextField *guardTf = [self makeStyledFieldWithPlaceholder:MCLoc(@"5 位令牌码 / 邮箱验证码", @"5-char Guard / Email Code") secure:NO];
    guardTf.accessibilityIdentifier = @"steam_guard_code_field";
    guardTf.textContentType = UITextContentTypeOneTimeCode;
    guardTf.keyboardType = UIKeyboardTypeASCIICapable;
    guardTf.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
    guardTf.autocorrectionType = UITextAutocorrectionTypeNo;
    guardTf.font = [UIFont monospacedSystemFontOfSize:18 weight:UIFontWeightBold];
    guardTf.textAlignment = NSTextAlignmentCenter;
    guardTf.returnKeyType = UIReturnKeyGo;
    [guardTf addTarget:self action:@selector(onAuthFieldEditingDidBegin:) forControlEvents:UIControlEventEditingDidBegin];
    [guardTf addTarget:self action:@selector(guardCodeTextChanged:) forControlEvents:UIControlEventEditingChanged];
    [guardTf.heightAnchor constraintEqualToConstant:42].active = YES;
    self.guardField = guardTf;

    MCGlassButton *pasteCodeBtn = [MCGlassButton buttonWithTitle:MCLoc(@"粘贴验证码", @"Paste Code")
                                                      symbolName:@"doc.on.clipboard"
                                                           style:MCGlassButtonStyleGlass];
    pasteCodeBtn.accentColor = accent;
    [pasteCodeBtn addTarget:self action:@selector(pasteGuardCodeTapped) forControlEvents:UIControlEventTouchUpInside];

    MCGlassButton *verifyBtn = [MCGlassButton buttonWithTitle:MCLoc(@"验证令牌", @"Verify Code")
                                                   symbolName:@"checkmark.shield.fill"
                                                        style:MCGlassButtonStylePrimary];
    verifyBtn.accentColor = accent;
    [verifyBtn addTarget:self action:@selector(submitGuardCodeTapped) forControlEvents:UIControlEventTouchUpInside];
    self.guardVerifyBtn = verifyBtn;

    UIStackView *gActionRow = [[UIStackView alloc] initWithArrangedSubviews:@[pasteCodeBtn, verifyBtn]];
    gActionRow.axis = UILayoutConstraintAxisHorizontal;
    gActionRow.distribution = UIStackViewDistributionFillEqually;
    gActionRow.spacing = 10;

    MCGlassButton *resetAuthBtn = [MCGlassButton buttonWithTitle:MCLoc(@"返回重填", @"Start Over")
                                                      symbolName:@"arrow.uturn.backward"
                                                           style:MCGlassButtonStyleGlass];
    [resetAuthBtn addTarget:self action:@selector(cancelPendingAuthTapped) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *gStack = [[UIStackView alloc] initWithArrangedSubviews:@[gTitle, gStatusRow, guardTf, gActionRow, resetAuthBtn]];
    gStack.axis = UILayoutConstraintAxisVertical;
    gStack.spacing = 10;
    gStack.translatesAutoresizingMaskIntoConstraints = NO;
    [guardCard.contentContainer addSubview:gStack];
    [NSLayoutConstraint activateConstraints:@[
        [pasteCodeBtn.heightAnchor constraintEqualToConstant:38],
        [verifyBtn.heightAnchor constraintEqualToConstant:38],
        [resetAuthBtn.heightAnchor constraintEqualToConstant:34],
        [gStack.topAnchor constraintEqualToAnchor:guardCard.contentContainer.topAnchor constant:14],
        [gStack.leadingAnchor constraintEqualToAnchor:guardCard.contentContainer.leadingAnchor constant:18],
        [gStack.trailingAnchor constraintEqualToAnchor:guardCard.contentContainer.trailingAnchor constant:-18],
        [gStack.bottomAnchor constraintEqualToAnchor:guardCard.contentContainer.bottomAnchor constant:-14],
    ]];

    // Mode 1: Secondary QR Card (other device camera only; ZERO jump buttons!)
    MCGlassSurfaceView *qrCard = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemThinMaterialDark cornerRadius:16];
    qrCard.translatesAutoresizingMaskIntoConstraints = NO;
    [qrCard setBorderColor:[UIColor colorWithWhite:1.0 alpha:0.16] width:0.75];
    qrCard.hidden = YES;
    self.qrCardView = qrCard;

    UIImageView *qrImg = [UIImageView new];
    qrImg.translatesAutoresizingMaskIntoConstraints = NO;
    qrImg.backgroundColor = UIColor.whiteColor;
    qrImg.layer.cornerRadius = 12;
    qrImg.clipsToBounds = YES;
    qrImg.contentMode = UIViewContentModeScaleAspectFit;
    self.qrImageView = qrImg;

    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    spinner.translatesAutoresizingMaskIntoConstraints = NO;
    spinner.color = [UIColor colorWithRed:0.08 green:0.12 blue:0.18 alpha:1.0];
    spinner.hidesWhenStopped = YES;
    [qrImg addSubview:spinner];
    self.qrSpinner = spinner;
    [NSLayoutConstraint activateConstraints:@[
        [spinner.centerXAnchor constraintEqualToAnchor:qrImg.centerXAnchor],
        [spinner.centerYAnchor constraintEqualToAnchor:qrImg.centerYAnchor],
    ]];

    UILabel *qrLbl = [UILabel new];
    qrLbl.translatesAutoresizingMaskIntoConstraints = NO;
    qrLbl.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    qrLbl.textColor = [UIColor colorWithWhite:0.88 alpha:1.0];
    qrLbl.numberOfLines = 3;
    qrLbl.adjustsFontSizeToFitWidth = YES;
    qrLbl.minimumScaleFactor = 0.8;
    qrLbl.textAlignment = NSTextAlignmentCenter;
    qrLbl.text = MCLoc(@"请使用另一台手机上的 Steam 相机扫码（单机游玩请切回左侧『本机账号直登』）",
                       @"Scan with the Steam app on another device (use This Device Login for single-device sign-in).");
    self.qrStatusLabel = qrLbl;

    MCGlassButton *qrBtn = [MCGlassButton buttonWithTitle:MCLoc(@"刷新二维码", @"Refresh QR")
                                               symbolName:@"qrcode"
                                                    style:MCGlassButtonStylePrimary];
    qrBtn.accentColor = accent;
    [qrBtn addTarget:self action:@selector(startQrTapped) forControlEvents:UIControlEventTouchUpInside];
    self.qrGenerateBtn = qrBtn;

    UIStackView *qrStack = [[UIStackView alloc] initWithArrangedSubviews:@[qrImg, qrLbl, qrBtn]];
    qrStack.axis = UILayoutConstraintAxisVertical;
    qrStack.alignment = UIStackViewAlignmentCenter;
    qrStack.spacing = 10;
    qrStack.translatesAutoresizingMaskIntoConstraints = NO;
    [qrCard.contentContainer addSubview:qrStack];
    [NSLayoutConstraint activateConstraints:@[
        [qrImg.widthAnchor constraintEqualToConstant:156],
        [qrImg.heightAnchor constraintEqualToConstant:156],
        [qrBtn.widthAnchor constraintEqualToConstant:180],
        [qrBtn.heightAnchor constraintEqualToConstant:36],
        [qrStack.topAnchor constraintEqualToAnchor:qrCard.contentContainer.topAnchor constant:14],
        [qrStack.leadingAnchor constraintEqualToAnchor:qrCard.contentContainer.leadingAnchor constant:18],
        [qrStack.trailingAnchor constraintEqualToAnchor:qrCard.contentContainer.trailingAnchor constant:-18],
        [qrStack.bottomAnchor constraintEqualToAnchor:qrCard.contentContainer.bottomAnchor constant:-14],
    ]];

    UIStackView *cardStack = [[UIStackView alloc] initWithArrangedSubviews:@[credCard, guardCard, qrCard]];
    cardStack.axis = UILayoutConstraintAxisVertical;
    cardStack.spacing = 10;
    cardStack.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:cardStack];

    [NSLayoutConstraint activateConstraints:@[
        [cardStack.topAnchor constraintEqualToAnchor:content.topAnchor constant:2],
        [cardStack.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [cardStack.widthAnchor constraintLessThanOrEqualToConstant:480],
        [cardStack.widthAnchor constraintLessThanOrEqualToAnchor:content.widthAnchor constant:-16],
        [cardStack.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-12],
    ]];
    NSLayoutConstraint *prefW = [cardStack.widthAnchor constraintEqualToConstant:460];
    prefW.priority = UILayoutPriorityDefaultHigh;
    prefW.active = YES;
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
    seg.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    seg.selectedSegmentTintColor = accent;
    [seg setTitleTextAttributes:@{
        NSForegroundColorAttributeName: [UIColor colorWithWhite:0.88 alpha:1.0],
        NSFontAttributeName: [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold],
    } forState:UIControlStateNormal];
    [seg setTitleTextAttributes:@{
        NSForegroundColorAttributeName: UIColor.blackColor,
        NSFontAttributeName: [UIFont systemFontOfSize:12.5 weight:UIFontWeightBold],
    } forState:UIControlStateSelected];
    [seg addTarget:self action:@selector(storeModeChanged:) forControlEvents:UIControlEventValueChanged];
    self.modeSegment = seg;

    self.searchField = [self makeStyledFieldWithPlaceholder:MCLoc(@"搜游戏名或 AppID (如 2077 / Celeste)", @"Search game name or AppID (e.g. 2077 / Celeste)") secure:NO];
    self.searchField.clearButtonMode = UITextFieldViewModeWhileEditing;
    [self.searchField addTarget:self action:@selector(searchTextChanged:) forControlEvents:UIControlEventEditingChanged];

    MCGlassButton *goBtn = [MCGlassButton buttonWithTitle:MCLoc(@"搜索", @"Search")
                                               symbolName:@"magnifyingglass"
                                                    style:MCGlassButtonStylePrimary];
    goBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [goBtn setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [goBtn setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    goBtn.accentColor = accent;
    [goBtn addTarget:self action:@selector(searchOrInspectTapped) forControlEvents:UIControlEventTouchUpInside];

    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    tv.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.04];
    tv.layer.cornerRadius = 12;
    tv.layer.borderWidth = 0.75;
    tv.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.12].CGColor;
    tv.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    tv.showsVerticalScrollIndicator = YES;
    tv.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    tv.alwaysBounceVertical = YES;
    tv.scrollEnabled = YES;
    tv.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    tv.rowHeight = 50.0;
    tv.dataSource = self;
    tv.delegate = self;
    self.resultsTable = tv;

    UIRefreshControl *ownedRefresh = [UIRefreshControl new];
    [ownedRefresh addTarget:self action:@selector(ownedRefreshPulled:) forControlEvents:UIControlEventValueChanged];
    tv.refreshControl = ownedRefresh;
    self.ownedRefreshControl = ownedRefresh;

    // Owned-library filter capsules: 全部 / 游戏 / 工具与VR.
    UISegmentedControl *ownedFilter = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"全部", @"All"),
        MCLoc(@"游戏", @"Games"),
        MCLoc(@"工具与VR", @"Tools & VR"),
    ]];
    ownedFilter.translatesAutoresizingMaskIntoConstraints = NO;
    ownedFilter.selectedSegmentIndex = 0;
    ownedFilter.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    ownedFilter.selectedSegmentTintColor = accent;
    [ownedFilter setTitleTextAttributes:@{
        NSForegroundColorAttributeName: [UIColor colorWithWhite:0.88 alpha:1.0],
        NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold],
    } forState:UIControlStateNormal];
    [ownedFilter setTitleTextAttributes:@{
        NSForegroundColorAttributeName: UIColor.blackColor,
        NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightBold],
    } forState:UIControlStateSelected];
    [ownedFilter addTarget:self action:@selector(ownedFilterChanged:) forControlEvents:UIControlEventValueChanged];
    self.ownedFilterSeg = ownedFilter;

    // Top sync status bar: amber warning (tap = force refresh) when a remote refresh fails.
    UIButton *syncBar = [UIButton buttonWithType:UIButtonTypeSystem];
    syncBar.translatesAutoresizingMaskIntoConstraints = NO;
    syncBar.hidden = YES;
    syncBar.clipsToBounds = YES;
    syncBar.layer.cornerRadius = 8;
    syncBar.backgroundColor = [UIColor colorWithRed:0.42 green:0.28 blue:0.05 alpha:0.95];
    syncBar.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    syncBar.titleLabel.numberOfLines = 2;
    syncBar.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    if (@available(iOS 15.0, *)) {
        UIButtonConfiguration *scfg = [UIButtonConfiguration plainButtonConfiguration];
        scfg.contentInsets = NSDirectionalEdgeInsetsMake(4, 8, 4, 8);
        scfg.baseForegroundColor = [UIColor colorWithRed:1.0 green:0.82 blue:0.38 alpha:1.0];
        scfg.titleLineBreakMode = NSLineBreakByTruncatingTail;
        scfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *incoming) {
            NSMutableDictionary<NSAttributedStringKey, id> *out = [incoming mutableCopy];
            out[NSFontAttributeName] = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
            return out;
        };
        syncBar.configuration = scfg;
    }
    [syncBar setTitleColor:[UIColor colorWithRed:1.0 green:0.82 blue:0.38 alpha:1.0] forState:UIControlStateNormal];
    [syncBar addTarget:self action:@selector(retryOwnedSyncTapped) forControlEvents:UIControlEventTouchUpInside];
    self.syncStatusButton = syncBar;
    self.syncStatusHeightConstraint = [syncBar.heightAnchor constraintEqualToConstant:0];

    UIView *pagerBar = [UIView new];
    pagerBar.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *cntLbl = [UILabel new];
    cntLbl.translatesAutoresizingMaskIntoConstraints = NO;
    cntLbl.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightMedium];
    cntLbl.textColor = [UIColor colorWithWhite:0.74 alpha:0.9];
    cntLbl.adjustsFontSizeToFitWidth = YES;
    cntLbl.minimumScaleFactor = 0.72;
    cntLbl.text = MCLoc(@"共 0 款", @"0 games");
    self.listCountLabel = cntLbl;

    MCGlassButton *upBtn = [MCGlassButton buttonWithTitle:MCLoc(@"▲ 上翻", @"▲ Up")
                                               symbolName:nil
                                                    style:MCGlassButtonStyleGlass];
    upBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [upBtn setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [upBtn setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [upBtn addTarget:self action:@selector(scrollListPageUp) forControlEvents:UIControlEventTouchUpInside];

    MCGlassButton *dnBtn = [MCGlassButton buttonWithTitle:MCLoc(@"▼ 下翻", @"▼ Down")
                                               symbolName:nil
                                                    style:MCGlassButtonStyleGlass];
    dnBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [dnBtn setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [dnBtn setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [dnBtn addTarget:self action:@selector(scrollListPageDown) forControlEvents:UIControlEventTouchUpInside];

    MCGlassButton *refreshBtn = [MCGlassButton buttonWithTitle:MCLoc(@"🔄 刷新", @"🔄 Refresh")
                                                  symbolName:nil
                                                       style:MCGlassButtonStyleGlass];
    refreshBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [refreshBtn setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [refreshBtn setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [refreshBtn addTarget:self action:@selector(refreshOwnedTapped) forControlEvents:UIControlEventTouchUpInside];
    self.refreshButton = refreshBtn;

    [pagerBar addSubview:cntLbl];
    [pagerBar addSubview:refreshBtn];
    [pagerBar addSubview:upBtn];
    [pagerBar addSubview:dnBtn];

    [leftCol addSubview:seg];
    [leftCol addSubview:self.searchField];
    [leftCol addSubview:goBtn];
    [leftCol addSubview:self.syncStatusButton];
    [leftCol addSubview:self.ownedFilterSeg];
    [leftCol addSubview:tv];
    [leftCol addSubview:pagerBar];

    [NSLayoutConstraint activateConstraints:@[
        [seg.topAnchor constraintEqualToAnchor:leftCol.topAnchor],
        [seg.leadingAnchor constraintEqualToAnchor:leftCol.leadingAnchor],
        [seg.trailingAnchor constraintEqualToAnchor:leftCol.trailingAnchor],
        [self.searchField.topAnchor constraintEqualToAnchor:seg.bottomAnchor constant:8],
        [self.searchField.leadingAnchor constraintEqualToAnchor:leftCol.leadingAnchor],
        [goBtn.centerYAnchor constraintEqualToAnchor:self.searchField.centerYAnchor],
        [goBtn.leadingAnchor constraintEqualToAnchor:self.searchField.trailingAnchor constant:8],
        [goBtn.trailingAnchor constraintEqualToAnchor:leftCol.trailingAnchor],
        [goBtn.heightAnchor constraintEqualToConstant:32],
        [goBtn.widthAnchor constraintGreaterThanOrEqualToConstant:76],
        [self.syncStatusButton.topAnchor constraintEqualToAnchor:self.searchField.bottomAnchor constant:6],
        [self.syncStatusButton.leadingAnchor constraintEqualToAnchor:leftCol.leadingAnchor],
        [self.syncStatusButton.trailingAnchor constraintEqualToAnchor:leftCol.trailingAnchor],
        self.syncStatusHeightConstraint,
        [self.ownedFilterSeg.topAnchor constraintEqualToAnchor:self.syncStatusButton.bottomAnchor constant:6],
        [self.ownedFilterSeg.leadingAnchor constraintEqualToAnchor:leftCol.leadingAnchor],
        [self.ownedFilterSeg.trailingAnchor constraintEqualToAnchor:leftCol.trailingAnchor],
        [self.ownedFilterSeg.heightAnchor constraintEqualToConstant:30],
        [tv.topAnchor constraintEqualToAnchor:self.ownedFilterSeg.bottomAnchor constant:8],
        [tv.leadingAnchor constraintEqualToAnchor:leftCol.leadingAnchor],
        [tv.trailingAnchor constraintEqualToAnchor:leftCol.trailingAnchor],
        [pagerBar.topAnchor constraintEqualToAnchor:tv.bottomAnchor constant:6],
        [pagerBar.leadingAnchor constraintEqualToAnchor:leftCol.leadingAnchor],
        [pagerBar.trailingAnchor constraintEqualToAnchor:leftCol.trailingAnchor],
        [pagerBar.bottomAnchor constraintEqualToAnchor:leftCol.bottomAnchor],
        [pagerBar.heightAnchor constraintEqualToConstant:28],
        [cntLbl.leadingAnchor constraintEqualToAnchor:pagerBar.leadingAnchor constant:4],
        [cntLbl.centerYAnchor constraintEqualToAnchor:pagerBar.centerYAnchor],
        [dnBtn.trailingAnchor constraintEqualToAnchor:pagerBar.trailingAnchor],
        [dnBtn.centerYAnchor constraintEqualToAnchor:pagerBar.centerYAnchor],
        [dnBtn.heightAnchor constraintEqualToConstant:26],
        [upBtn.trailingAnchor constraintEqualToAnchor:dnBtn.leadingAnchor constant:-6],
        [upBtn.centerYAnchor constraintEqualToAnchor:pagerBar.centerYAnchor],
        [upBtn.heightAnchor constraintEqualToConstant:26],
        [refreshBtn.trailingAnchor constraintEqualToAnchor:upBtn.leadingAnchor constant:-6],
        [refreshBtn.centerYAnchor constraintEqualToAnchor:pagerBar.centerYAnchor],
        [refreshBtn.heightAnchor constraintEqualToConstant:26],
        [cntLbl.trailingAnchor constraintLessThanOrEqualToAnchor:refreshBtn.leadingAnchor constant:-8],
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
    if (sMCRecentSteamSession &&
        ([sMCRecentSteamSession[@"refresh_token"] isKindOfClass:NSString.class] ||
         [sMCRecentSteamSession[@"access_token"] isKindOfClass:NSString.class])) {
        [self activateSession:sMCRecentSteamSession];
        return;
    }
    NSString *savedJSON = MCKeychainLoadSteamSessionJSON();
    if (!savedJSON.length) {
        [self updateAuthModeUI];
        return;
    }
    NSDictionary *saved = [NSJSONSerialization JSONObjectWithData:[savedJSON dataUsingEncoding:NSUTF8StringEncoding]
                                                          options:0
                                                            error:nil];
    NSString *refresh = [saved isKindOfClass:NSDictionary.class] ? saved[@"refresh_token"] : nil;
    if (![refresh isKindOfClass:NSString.class] || !refresh.length) {
        [self updateAuthModeUI];
        return;
    }

    NSString *savedAcct = [saved[@"account_name"] isKindOfClass:NSString.class] ? saved[@"account_name"] : @"";
    [self activateSession:saved];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = mc_parse_rust_json(machbox_steam_restore_session_json(refresh.UTF8String));
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ss = weakSelf;
            if (!ss || ss.viewDismissed) return;
            if ([res[@"ok"] boolValue] && [res[@"session"] isKindOfClass:NSDictionary.class]) {
                NSMutableDictionary *merged = [res[@"session"] mutableCopy];
                NSString *newAcct = [merged[@"account_name"] isKindOfClass:NSString.class] ? merged[@"account_name"] : @"";
                if (!newAcct.length && savedAcct.length) {
                    merged[@"account_name"] = savedAcct;
                }
                NSString *newRef = [merged[@"refresh_token"] isKindOfClass:NSString.class] ? merged[@"refresh_token"] : @"";
                if (!newRef.length && refresh.length) {
                    merged[@"refresh_token"] = refresh;
                }
                ss.activeSession = merged;
                sMCRecentSteamSession = merged;
                NSData *d = [NSJSONSerialization dataWithJSONObject:merged options:0 error:nil];
                if (d.length) {
                    NSString *jsonStr = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
                    if (jsonStr.length) MCKeychainSaveSteamSessionJSON(jsonStr);
                }
                NSString *acct = [merged[@"account_name"] description];
                if (!acct.length) acct = [merged[@"steam_id"] description] ?: @"Steam User";
                ss.accountStatusLabel.text = [NSString stringWithFormat:MCLoc(@"已登录: %@", @"Signed In: %@"), acct];
                if (ss.allOwnedApps.count == 0 && !ss.ownedSyncInFlight) {
                    [ss fetchOwnedAppsForce:YES];
                }
            }
        });
    });
}

- (void)beginQrBackgroundTask {
    if (self.qrBgTaskId != UIBackgroundTaskInvalid) return;
    __weak typeof(self) weakSelf = self;
    self.qrBgTaskId = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"MachBoxSteamAuth"
                                                                  expirationHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf endQrBackgroundTask];
        });
    }];
}

- (void)endQrBackgroundTask {
    if (self.qrBgTaskId != UIBackgroundTaskInvalid) {
        UIBackgroundTaskIdentifier tid = self.qrBgTaskId;
        self.qrBgTaskId = UIBackgroundTaskInvalid;
        [UIApplication.sharedApplication endBackgroundTask:tid];
    }
}

- (void)persistPendingAuthState {
    if (!self.credClientId.length || !self.credRequestId.length) {
        sMCPendingAuthState = nil;
        return;
    }
    sMCPendingAuthState = [@{
        @"client_id": self.credClientId,
        @"request_id": self.credRequestId,
        @"steam_id": self.credSteamId ?: @"",
        @"guard_type": self.credGuardType ?: @"totp",
        @"account_name": self.credAccountName ?: @"",
    } mutableCopy];
}

- (void)restorePendingAuthStateIfNeeded {
    if (self.activeSession != nil) return;
    if (!sMCPendingAuthState) return;
    if (!self.credClientId.length) {
        self.credClientId = sMCPendingAuthState[@"client_id"];
        self.credRequestId = sMCPendingAuthState[@"request_id"];
        self.credSteamId = sMCPendingAuthState[@"steam_id"];
        self.credGuardType = sMCPendingAuthState[@"guard_type"];
        self.credAccountName = sMCPendingAuthState[@"account_name"];
    }
    if (self.credClientId.length && self.credRequestId.length) {
        [self updateAuthModeUI];
        [self startCredPollingWithInterval:2.5];
    }
}

- (void)onAppDidEnterBackgroundForQr:(NSNotification *)n {
    (void)n;
    BOOL hasPendingQr = (!self.viewDismissed && !self.activeSession && self.qrClientId.length && self.qrRequestId.length);
    BOOL hasPendingCred = (!self.viewDismissed && !self.activeSession && self.credClientId.length && self.credRequestId.length);
    if (hasPendingQr || hasPendingCred) {
        [self beginQrBackgroundTask];
        machbox_diag_log(MB_DIAG_INFO, "STEAM_AUTH", "background keepalive started during pending auth (qr=%d cred=%d)",
                         hasPendingQr ? 1 : 0, hasPendingCred ? 1 : 0);
    }
}

- (void)triggerImmediateForegroundQrPoll {
    if (self.viewDismissed || self.activeSession != nil) return;
    if (self.credClientId.length && self.credRequestId.length) {
        self.foregroundPollCount += 1;
        if (self.isPollingCred) {
            self.credNeedsImmediateForegroundPoll = YES;
            return;
        }
        self.credNeedsImmediateForegroundPoll = NO;
        [self pollCredTick];
        return;
    }
    if (!self.qrClientId.length || !self.qrRequestId.length) return;
    self.foregroundPollCount += 1;
    if (self.isFetchingQr || self.isPollingQr) {
        self.qrNeedsImmediateForegroundPoll = YES;
        return;
    }
    self.qrNeedsImmediateForegroundPoll = NO;
    [self pollQrTick];
}

- (void)onAppWillEnterForegroundForQr:(NSNotification *)n {
    (void)n;
    [self endQrBackgroundTask];
    if (self.viewDismissed || self.activeSession != nil) return;
    if ((self.credClientId.length && self.credRequestId.length) ||
        (self.qrClientId.length && self.qrRequestId.length)) {
        machbox_diag_log(MB_DIAG_INFO, "STEAM_AUTH", "foreground resume -> 0.05s immediate stateless HTTPS PollAuthSessionStatus");
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf triggerImmediateForegroundQrPoll];
        });
    }
}

- (NSDictionary *)auditSimulatePendingAuthForegroundResume {
    BOOL origDismissed = self.viewDismissed;
    NSDictionary *origSess = self.activeSession;
    NSString *origCid = self.credClientId;
    NSString *origRid = self.credRequestId;
    NSInteger beforeCount = self.foregroundPollCount;
    self.viewDismissed = NO;
    self.activeSession = nil;
    self.credClientId = @"999999999999";
    self.credRequestId = @"AAAA";
    [self onAppWillEnterForegroundForQr:nil];
    [self triggerImmediateForegroundQrPoll];
    NSInteger afterCount = self.foregroundPollCount;
    [self.credPollTimer invalidate];
    self.credPollTimer = nil;
    self.isPollingCred = NO;
    self.credClientId = origCid;
    self.credRequestId = origRid;
    self.activeSession = origSess;
    self.viewDismissed = origDismissed;
    sMCPendingAuthState = nil;
    return @{
        @"ok": @(afterCount > beforeCount),
        @"before": @(beforeCount),
        @"after": @(afterCount),
        @"timer_leaked": @(self.credPollTimer != nil),
    };
}

- (void)activateSession:(NSDictionary *)session {
    self.activeSession = session;
    sMCRecentSteamSession = session;
    sMCPendingAuthState = nil;
    [self.qrPollTimer invalidate];
    self.qrPollTimer = nil;
    [self.credPollTimer invalidate];
    self.credPollTimer = nil;
    self.credClientId = nil;
    self.credRequestId = nil;
    self.credSteamId = nil;
    self.qrChallengeUrl = nil;
    [self endQrBackgroundTask];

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
    NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!trimmed.length) return nil;
    CIFilter *f = [CIFilter filterWithName:@"CIQRCodeGenerator"];
    [f setValue:[trimmed dataUsingEncoding:NSUTF8StringEncoding] forKey:@"inputMessage"];
    [f setValue:@"M" forKey:@"inputCorrectionLevel"];
    CIImage *ci = f.outputImage;
    if (!ci) return nil;
    CGFloat quietPad = 16.0;
    CGFloat innerPx = MAX(32.0, px - quietPad * 2.0);
    CGFloat scale = innerPx / MAX(1.0, ci.extent.size.width);
    CIContext *ctx = [CIContext contextWithOptions:nil];
    CGImageRef cg = [ctx createCGImage:ci fromRect:ci.extent];
    if (!cg) return nil;
    CGFloat qrW = ci.extent.size.width * scale;
    CGFloat qrH = ci.extent.size.height * scale;
    CGSize canvasSize = CGSizeMake(qrW + quietPad * 2.0, qrH + quietPad * 2.0);
    UIGraphicsBeginImageContextWithOptions(canvasSize, YES, 1.0);
    CGContextRef g = UIGraphicsGetCurrentContext();
    CGContextSetFillColorWithColor(g, UIColor.whiteColor.CGColor);
    CGContextFillRect(g, CGRectMake(0, 0, canvasSize.width, canvasSize.height));
    CGContextSetInterpolationQuality(g, kCGInterpolationNone);
    CGContextTranslateCTM(g, 0, canvasSize.height);
    CGContextScaleCTM(g, 1.0, -1.0);
    CGContextDrawImage(g, CGRectMake(quietPad, quietPad, qrW, qrH), cg);
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    CGImageRelease(cg);
    return img;
}

- (void)updateAuthModeUI {
    BOOL hasPendingCred = (self.credClientId.length > 0 && self.credRequestId.length > 0);
    if (hasPendingCred) {
        self.authModeSegment.hidden = YES;
        self.credFormCard.hidden = YES;
        self.guardConfirmCard.hidden = NO;
        self.qrCardView.hidden = YES;
        return;
    }
    self.authModeSegment.hidden = NO;
    BOOL qrMode = (self.authModeSegment.selectedSegmentIndex == 1);
    self.credFormCard.hidden = qrMode;
    self.guardConfirmCard.hidden = YES;
    self.qrCardView.hidden = !qrMode;
}

- (void)authModeChanged:(UISegmentedControl *)seg {
    [self.view endEditing:YES];
    [self updateAuthModeUI];
    if (seg.selectedSegmentIndex == 1) {
        [self startQrTapped];
    } else {
        [self.qrPollTimer invalidate];
        self.qrPollTimer = nil;
    }
}

- (void)togglePasswordVisibility {
    BOOL nowSecure = !self.passField.secureTextEntry;
    self.passField.secureTextEntry = nowSecure;
    NSString *sym = nowSecure ? @"eye" : @"eye.slash";
    [self.passEyeBtn setImage:[UIImage systemImageNamed:sym] forState:UIControlStateNormal];
}

- (void)scrollActiveAuthFieldIntoView {
    if (!self.authScrollView || self.authContainer.hidden) return;
    UIView *active = nil;
    if (self.userField.isFirstResponder) active = self.userField;
    else if (self.passField.isFirstResponder) active = self.passField;
    else if (self.guardField.isFirstResponder) active = self.guardField;
    UIView *target = active ?: (self.loginSubmitBtn.hidden ? self.guardVerifyBtn : self.loginSubmitBtn);
    if (!target || target.hidden || !target.window) return;
    [self.authScrollView.superview layoutIfNeeded];
    [self.authScrollView layoutIfNeeded];
    CGRect r = [target convertRect:target.bounds toView:self.authScrollView];
    CGFloat bottomInset = self.authScrollView.contentInset.bottom;
    CGFloat visibleH = MAX(56.0, self.authScrollView.bounds.size.height - bottomInset);
    CGFloat maxOffY = MAX(0.0, self.authScrollView.contentSize.height + bottomInset - self.authScrollView.bounds.size.height);
    CGFloat desiredY = active
        ? (CGRectGetMinY(r) - MAX(8.0, (visibleH - r.size.height) * 0.25))
        : (CGRectGetMaxY(r) - visibleH + 10.0);
    CGFloat clampedY = MIN(maxOffY, MAX(0.0, desiredY));
    [self.authScrollView setContentOffset:CGPointMake(self.authScrollView.contentOffset.x, clampedY) animated:NO];
}

- (void)onAuthFieldEditingDidBegin:(UITextField *)sender {
    (void)sender;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self scrollActiveAuthFieldIntoView];
    });
}

- (void)onKeyboardWillChangeFrame:(NSNotification *)n {
    if (!self.authScrollView || self.authContainer.hidden) return;
    CGRect kbEnd = [n.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGRect kbInView = [self.authScrollView convertRect:kbEnd fromView:nil];
    CGRect overlap = CGRectIntersection(self.authScrollView.bounds, kbInView);
    CGFloat bottomInset = CGRectIsNull(overlap) ? 0.0 : overlap.size.height + 16.0;
    UIEdgeInsets ins = self.authScrollView.contentInset;
    ins.bottom = bottomInset;
    self.authScrollView.contentInset = ins;
    self.authScrollView.scrollIndicatorInsets = ins;
    [self scrollActiveAuthFieldIntoView];
}

- (void)onKeyboardWillHide:(NSNotification *)n {
    (void)n;
    if (!self.authScrollView) return;
    UIEdgeInsets ins = self.authScrollView.contentInset;
    ins.bottom = 0.0;
    self.authScrollView.contentInset = ins;
    self.authScrollView.scrollIndicatorInsets = ins;
}

- (void)startQrTapped {
    if (self.isFetchingQr || self.viewDismissed) return;
    mc_sync_system_proxy_env();
    self.isFetchingQr = YES;
    self.isPollingQr = NO;
    self.qrNeedsImmediateForegroundPoll = NO;
    self.qrPollConsecutiveErrors = 0;
    self.qrChallengeUrl = nil;
    self.qrGenerateBtn.enabled = NO;
    [self.qrSpinner startAnimating];
    self.qrStatusLabel.text = MCLoc(@"正在连接国际服 Steam CM 申请二维码...", @"Requesting international Steam QR challenge...");
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = mc_parse_rust_json(machbox_steam_qr_start_json());
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ss = weakSelf;
            if (!ss) return;
            ss.isFetchingQr = NO;
            ss.qrGenerateBtn.enabled = YES;
            [ss.qrSpinner stopAnimating];
            if (ss.viewDismissed || ss.activeSession != nil) return;
            if (![res[@"ok"] boolValue]) {
                NSString *errMsg = res[@"error"] ?: MCLoc(@"二维码申请失败，请点击重试", @"QR request failed, tap to retry");
                ss.qrStatusLabel.text = errMsg;
                machbox_diag_log(MB_DIAG_WARN, "STEAM_QR", "startQr failed: %s", errMsg.UTF8String ?: "");
                return;
            }
            NSString *cidStr = [res[@"client_id_str"] isKindOfClass:NSString.class]
                ? res[@"client_id_str"]
                : [res[@"client_id"] description];
            ss.qrClientId = cidStr;
            ss.qrRequestId = [res[@"request_id"] description];
            NSString *url = [[res[@"challenge_url"] description] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            ss.qrChallengeUrl = url;
            ss.qrImageView.image = [ss renderQRCodeImage:url size:352.0];
            machbox_diag_log(MB_DIAG_INFO, "STEAM_QR", "startQr ok cid=%s", cidStr.UTF8String ?: "");
            ss.qrStatusLabel.text = MCLoc(@"请使用另一台手机上的 Steam 相机扫码（单机游玩请切回左侧『本机账号直登』）",
                                          @"Scan with the Steam app on another device (use This Device Login for single-device sign-in).");
            [ss.qrPollTimer invalidate];
            ss.qrPollTimer = [NSTimer scheduledTimerWithTimeInterval:2.5 repeats:YES block:^(__unused NSTimer *t) {
                [weakSelf pollQrTick];
            }];
            if (ss.qrPollTimer) {
                [[NSRunLoop mainRunLoop] addTimer:ss.qrPollTimer forMode:NSRunLoopCommonModes];
            }
        });
    });
}

- (void)pollQrTick {
    if (self.viewDismissed || self.isFetchingQr || self.isPollingQr) return;
    if (!self.qrClientId.length || !self.qrRequestId.length) return;
    mc_sync_system_proxy_env();
    self.isPollingQr = YES;
    NSString *cidStr = [self.qrClientId copy];
    NSString *reqId = [self.qrRequestId copy];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = mc_parse_rust_json(machbox_steam_qr_poll_str_json(cidStr.UTF8String, reqId.UTF8String));
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ss = weakSelf;
            if (!ss) return;
            ss.isPollingQr = NO;
            if (ss.viewDismissed) {
                [ss.qrPollTimer invalidate];
                ss.qrPollTimer = nil;
                return;
            }
            if (![res[@"ok"] boolValue]) {
                ss.qrPollConsecutiveErrors += 1;
                NSString *errStr = [res[@"error"] isKindOfClass:NSString.class] ? res[@"error"] : @"";
                machbox_diag_log(MB_DIAG_WARN, "STEAM_QR", "pollQr error (count=%ld cid=%s): %s",
                                 (long)ss.qrPollConsecutiveErrors, cidStr.UTF8String ?: "", errStr.UTF8String ?: "");
                if ([errStr rangeOfString:@"expired" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                    [errStr rangeOfString:@"EResult=27" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                    [errStr rangeOfString:@"EResult=42" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                    [ss.qrPollTimer invalidate];
                    ss.qrPollTimer = nil;
                    [ss startQrTapped];
                    return;
                }
                if (ss.qrPollConsecutiveErrors >= 3) {
                    ss.qrStatusLabel.text = errStr.length ? errStr : MCLoc(@"等待扫码确认时网络轮询异常，请点击刷新重试", @"QR poll network error, tap refresh to retry");
                }
                return;
            }
            ss.qrPollConsecutiveErrors = 0;
            if ([res[@"session"] isKindOfClass:NSDictionary.class]) {
                [ss activateSession:res[@"session"]];
                return;
            }
            NSString *newCidStr = [res[@"new_client_id_str"] isKindOfClass:NSString.class] ? res[@"new_client_id_str"] : nil;
            if (newCidStr.length && ![newCidStr isEqualToString:@"0"]) {
                ss.qrClientId = newCidStr;
            } else if ([res[@"new_client_id"] respondsToSelector:@selector(unsignedLongLongValue)]) {
                uint64_t newCid = [res[@"new_client_id"] unsignedLongLongValue];
                if (newCid != 0) {
                    ss.qrClientId = [NSString stringWithFormat:@"%llu", newCid];
                }
            }
            if ([res[@"new_challenge_url"] isKindOfClass:NSString.class] && [res[@"new_challenge_url"] length]) {
                NSString *newUrl = [[res[@"new_challenge_url"] description] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (newUrl.length) {
                    ss.qrChallengeUrl = newUrl;
                    ss.qrImageView.image = [ss renderQRCodeImage:newUrl size:352.0];
                }
            }
            if ([res[@"had_remote_interaction"] boolValue]) {
                ss.qrStatusLabel.text = MCLoc(@"已检测到扫码，请在手机 Steam App 点击确认登录...", @"QR scanned! Confirm sign-in in the Steam Mobile App...");
            }
            if (ss.qrNeedsImmediateForegroundPoll) {
                ss.qrNeedsImmediateForegroundPoll = NO;
                [ss triggerImmediateForegroundQrPoll];
            }
        });
    });
}

- (void)startCredPollingWithInterval:(NSTimeInterval)interval {
    [self.credPollTimer invalidate];
    NSTimeInterval iv = MAX(1.5, MIN(10.0, interval));
    __weak typeof(self) weakSelf = self;
    self.credPollTimer = [NSTimer scheduledTimerWithTimeInterval:iv repeats:YES block:^(__unused NSTimer *t) {
        [weakSelf pollCredTick];
    }];
    if (self.credPollTimer) {
        [[NSRunLoop mainRunLoop] addTimer:self.credPollTimer forMode:NSRunLoopCommonModes];
    }
    [self beginQrBackgroundTask];
}

- (void)pollCredTick {
    if (self.viewDismissed || self.activeSession != nil || self.isPollingCred) return;
    if (!self.credClientId.length || !self.credRequestId.length) return;
    mc_sync_system_proxy_env();
    self.isPollingCred = YES;
    NSString *cidStr = [self.credClientId copy];
    NSString *reqId = [self.credRequestId copy];
    NSString *acctName = [self.credAccountName copy] ?: @"";
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = mc_parse_rust_json(machbox_steam_auth_poll_https_json(cidStr.UTF8String, reqId.UTF8String));
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ss = weakSelf;
            if (!ss) return;
            ss.isPollingCred = NO;
            if (ss.viewDismissed || ss.activeSession != nil) return;
            if (![res[@"ok"] boolValue]) {
                NSString *err = [res[@"error"] isKindOfClass:NSString.class] ? res[@"error"] : @"";
                if ([err rangeOfString:@"expired" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                    [err rangeOfString:@"EResult=27" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                    [err rangeOfString:@"EResult=42" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                    [ss cancelPendingAuthTapped];
                    [ss showAlert:MCLoc(@"登录会话已过期", @"Sign-In Session Expired")
                          message:MCLoc(@"等待确认超时，请重新输入密码登录。", @"Confirmation timed out. Please sign in again.")];
                }
                return;
            }
            NSString *gd = [res[@"guard_data"] isKindOfClass:NSString.class] ? res[@"guard_data"] : nil;
            if (gd.length && acctName.length) {
                mc_save_guard_data(acctName, gd);
            }
            NSString *newCid = [res[@"new_client_id_str"] isKindOfClass:NSString.class] ? res[@"new_client_id_str"] : nil;
            if (newCid.length && ![newCid isEqualToString:@"0"]) {
                ss.credClientId = newCid;
                [ss persistPendingAuthState];
            }
            if ([res[@"session"] isKindOfClass:NSDictionary.class]) {
                NSMutableDictionary *sess = [res[@"session"] mutableCopy];
                if (![sess[@"account_name"] description].length && acctName.length) {
                    sess[@"account_name"] = acctName;
                }
                [ss activateSession:sess];
                return;
            }
            if (ss.credNeedsImmediateForegroundPoll) {
                ss.credNeedsImmediateForegroundPoll = NO;
                [ss triggerImmediateForegroundQrPoll];
            }
        });
    });
}

- (void)guardCodeTextChanged:(UITextField *)tf {
    NSString *raw = tf.text ?: @"";
    NSCharacterSet *alnum = NSCharacterSet.alphanumericCharacterSet;
    NSMutableString *clean = [NSMutableString stringWithCapacity:8];
    for (NSUInteger i = 0; i < raw.length && clean.length < 5; i++) {
        unichar ch = [raw characterAtIndex:i];
        if ([alnum characterIsMember:ch]) {
            [clean appendString:[[NSString stringWithCharacters:&ch length:1] uppercaseString]];
        }
    }
    if (![clean isEqualToString:raw]) {
        tf.text = clean;
    }
    if (clean.length == 5 && !self.isSubmittingCred && self.credClientId.length && self.credRequestId.length) {
        [self submitGuardCodeTapped];
    }
}

- (void)pasteGuardCodeTapped {
    // Only reads clipboard when the user explicitly taps this button.
    NSString *clip = UIPasteboard.generalPasteboard.string ?: @"";
    self.guardField.text = clip;
    [self guardCodeTextChanged:self.guardField];
}

- (void)cancelPendingAuthTapped {
    [self.view endEditing:YES];
    [self.credPollTimer invalidate];
    self.credPollTimer = nil;
    self.isPollingCred = NO;
    self.isSubmittingCred = NO;
    self.credClientId = nil;
    self.credRequestId = nil;
    self.credSteamId = nil;
    self.credGuardType = nil;
    self.guardField.text = @"";
    sMCPendingAuthState = nil;
    [self endQrBackgroundTask];
    self.accountStatusLabel.text = MCLoc(@"未登录", @"Not Signed In");
    [self updateAuthModeUI];
}

- (void)submitGuardCodeTapped {
    NSString *code = [[self.guardField.text ?: @"" stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] uppercaseString];
    if (code.length < 5 || self.isSubmittingCred || !self.credClientId.length || !self.credRequestId.length) return;
    [self.view endEditing:YES];
    self.isSubmittingCred = YES;
    self.guardVerifyBtn.enabled = NO;
    NSDictionary *payload = @{
        @"account_name": self.credAccountName ?: @"",
        @"password": @"",
        @"guard_code": code,
        @"guard_type": self.credGuardType ?: @"totp",
        @"client_id": self.credClientId,
        @"request_id": self.credRequestId,
        @"steam_id": self.credSteamId ?: @"0",
    };
    NSData *d = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    NSString *reqJSON = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    self.accountStatusLabel.text = MCLoc(@"正在验证 Steam Guard 令牌...", @"Verifying Steam Guard code...");
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = mc_parse_rust_json(machbox_steam_login_credentials_json(reqJSON.UTF8String));
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ss = weakSelf;
            if (!ss || ss.viewDismissed) return;
            ss.isSubmittingCred = NO;
            ss.guardVerifyBtn.enabled = YES;
            if (![res[@"ok"] boolValue]) {
                ss.accountStatusLabel.text = MCLoc(@"验证码校验失败", @"Guard Verification Failed");
                ss.guardField.text = @"";
                [ss showAlert:MCLoc(@"令牌校验失败", @"Steam Guard Verification Failed")
                      message:res[@"error"] ?: @"Invalid code"];
                return;
            }
            NSString *gd = [res[@"guard_data"] isKindOfClass:NSString.class] ? res[@"guard_data"] : nil;
            if (gd.length && ss.credAccountName.length) {
                mc_save_guard_data(ss.credAccountName, gd);
            }
            if ([res[@"session"] isKindOfClass:NSDictionary.class]) {
                [ss activateSession:res[@"session"]];
                return;
            }
            [ss pollCredTick];
        });
    });
}

- (void)loginCredTapped {
    if (self.isSubmittingCred) return;
    NSString *acct = [self.userField.text ?: @"" stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *pw = self.passField.text ?: @"";
    if (!acct.length || !pw.length) {
        [self showAlert:MCLoc(@"请输入账号与密码", @"Account & Password Required")
              message:MCLoc(@"请填写 Steam 账号名（非邮箱）和密码后登录。", @"Enter your Steam account name (not email) and password.")];
        return;
    }
    [self.view endEditing:YES];
    self.isSubmittingCred = YES;
    self.loginSubmitBtn.enabled = NO;
    self.credAccountName = acct;
    NSMutableDictionary *payload = [@{
        @"account_name": acct,
        @"password": pw,
    } mutableCopy];
    NSString *savedGuard = mc_load_guard_data(acct);
    if (savedGuard.length) {
        payload[@"guard_data"] = savedGuard;
    }
    // Never retain plaintext password in UI after submitting to local RSA encryption.
    self.passField.text = @"";
    NSData *d = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    NSString *reqJSON = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    self.accountStatusLabel.text = MCLoc(@"正在 RSA 加密并验证凭据...", @"Encrypting credentials with Valve RSA...");

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = mc_parse_rust_json(machbox_steam_login_credentials_json(reqJSON.UTF8String));
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ss = weakSelf;
            if (!ss || ss.viewDismissed) return;
            ss.isSubmittingCred = NO;
            ss.loginSubmitBtn.enabled = YES;
            if (![res[@"ok"] boolValue]) {
                ss.accountStatusLabel.text = MCLoc(@"登录失败", @"Sign-in Failed");
                [ss showAlert:MCLoc(@"Steam 登录失败", @"Steam Sign-In Failed")
                      message:res[@"error"] ?: @"Unknown error"];
                return;
            }
            NSString *gd = [res[@"guard_data"] isKindOfClass:NSString.class] ? res[@"guard_data"] : nil;
            if (gd.length && acct.length) {
                mc_save_guard_data(acct, gd);
            }
            if ([res[@"session"] isKindOfClass:NSDictionary.class]) {
                [ss activateSession:res[@"session"]];
                return;
            }
            ss.credClientId = [res[@"client_id_str"] isKindOfClass:NSString.class]
                ? res[@"client_id_str"]
                : [res[@"client_id"] description];
            ss.credRequestId = [res[@"request_id"] description];
            ss.credSteamId = [res[@"steam_id_str"] isKindOfClass:NSString.class]
                ? res[@"steam_id_str"]
                : [res[@"steam_id"] description];
            ss.credGuardType = [res[@"guard_type"] description] ?: @"totp";
            NSString *emailHint = [res[@"email_hint"] isKindOfClass:NSString.class] ? res[@"email_hint"] : @"";
            if ([res[@"can_code_email"] boolValue] && ![res[@"can_code_device"] boolValue]) {
                ss.guardPromptLabel.text = emailHint.length
                    ? [NSString stringWithFormat:MCLoc(@"已向邮箱 (%@) 发送 5 位验证码，请在下方输入并点『验证令牌』：", @"Enter the 5-character code sent to %@:"), emailHint]
                    : MCLoc(@"已向绑定邮箱发送 5 位验证码，请在下方输入并点『验证令牌』：", @"Enter the 5-character code sent to your email:");
            } else {
                ss.guardPromptLabel.text = MCLoc(@"已向你的 Steam 手机令牌发送登录确认通知：直接下拉屏幕顶部系统推送横幅点『批准』，或在下方输入 5 位验证码",
                                                 @"A Steam Guard notification was sent. Pull down the notification banner to Approve, or enter your 5-character code below.");
            }
            ss.guardField.text = @"";
            [ss persistPendingAuthState];
            [ss updateAuthModeUI];
            NSTimeInterval iv = [res[@"poll_interval_sec"] doubleValue];
            if (iv <= 0.0) iv = 2.5;
            [ss startCredPollingWithInterval:iv];
            ss.accountStatusLabel.text = MCLoc(@"等待 Steam Guard 批准或 5 位令牌...", @"Waiting for Steam Guard approval or code...");
        });
    });
}

- (void)logoutTapped {
    [self.view endEditing:YES];
    [self.qrPollTimer invalidate];
    self.qrPollTimer = nil;
    [self.credPollTimer invalidate];
    self.credPollTimer = nil;
    sMCPendingAuthState = nil;
    self.credClientId = nil;
    self.credRequestId = nil;
    self.credSteamId = nil;
    MCKeychainClearSteamSession();
    sMCRecentSteamSession = nil;
    self.activeSession = nil;
    self.qrChallengeUrl = nil;
    self.authContainer.hidden = NO;
    self.storeContainer.hidden = YES;
    self.authModeSegment.selectedSegmentIndex = 0;
    [self updateAuthModeUI];
    self.accountStatusLabel.text = MCLoc(@"未登录", @"Not Signed In");
}

- (void)closeTapped {
    [self.view endEditing:YES];
    if (self.isDownloading) {
        [self cancelDownloadTapped];
    }
    [self dismissViewControllerAnimated:YES completion:nil];
}

#pragma mark - Store / Owned Search & Pre-Flight Plan

- (BOOL)ownedItemIsToolOrVR:(NSDictionary *)item {
    if (![item isKindOfClass:NSDictionary.class]) return NO;
    id vr = item[@"is_vr"];
    if ([vr respondsToSelector:@selector(boolValue)] && [vr boolValue]) return YES;
    NSString *t = [[item[@"app_type"] description] ?: @"" lowercaseString];
    return t.length > 0 && ![t isEqualToString:@"game"];
}

- (NSUInteger)ownedToolOrVRCountIn:(NSArray<NSDictionary *> *)items {
    NSUInteger n = 0;
    for (NSDictionary *item in items) {
        if ([self ownedItemIsToolOrVR:item]) n++;
    }
    return n;
}

- (void)updateListCountLabel {
    self.tableFocusRow = 0;
    if (self.listCountLabel) {
        NSUInteger total = self.appResults.count;
        NSUInteger toolVr = [self ownedToolOrVRCountIn:self.appResults];
        self.listCountLabel.text = [NSString stringWithFormat:
            MCLoc(@"共 %lu 款（工具/VR %lu）", @"%lu (%lu tool/VR)"),
            (unsigned long)total, (unsigned long)toolVr];
    }
}

- (NSArray<NSDictionary *> *)filteredOwnedAppsForQuery:(NSString *)q {
    NSString *trimmed = [q stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *lowQ = trimmed.lowercaseString;
    NSInteger filter = self.ownedFilterSeg ? self.ownedFilterSeg.selectedSegmentIndex : 0;
    NSMutableArray<NSDictionary *> *out = [NSMutableArray new];
    for (NSDictionary *item in self.allOwnedApps) {
        BOOL toolVr = [self ownedItemIsToolOrVR:item];
        if (filter == 1 && toolVr) continue;   // 游戏
        if (filter == 2 && !toolVr) continue;  // 工具与VR
        if (lowQ.length) {
            NSString *name = [[item[@"name"] description] ?: @"" lowercaseString];
            NSString *aid = [item[@"app_id"] description] ?: @"";
            if (![name containsString:lowQ] && ![aid hasPrefix:trimmed]) continue;
        }
        [out addObject:item];
    }
    return out;
}

- (void)ownedFilterChanged:(UISegmentedControl *)seg {
    (void)seg;
    self.appResults = [self filteredOwnedAppsForQuery:self.searchField.text ?: @""];
    [self.resultsTable reloadData];
    [self updateListCountLabel];
}

- (void)scrollListPageByFraction:(CGFloat)frac {
    if (!self.resultsTable) return;
    CGFloat visibleH = self.resultsTable.bounds.size.height;
    if (visibleH <= 0.0) return;
    CGFloat maxOffY = MAX(0.0, self.resultsTable.contentSize.height - visibleH);
    CGFloat targetY = self.resultsTable.contentOffset.y + visibleH * frac;
    targetY = MAX(0.0, MIN(maxOffY, targetY));
    [self.resultsTable setContentOffset:CGPointMake(0.0, targetY) animated:YES];
}

- (void)scrollListPageUp {
    [self.view endEditing:YES];
    [self scrollListPageByFraction:-0.75];
}

- (void)scrollListPageDown {
    [self.view endEditing:YES];
    [self scrollListPageByFraction:0.75];
}

- (void)storeModeChanged:(UISegmentedControl *)seg {
    [self.view endEditing:YES];
    if (seg.selectedSegmentIndex == 0 && self.activeSession) {
        if (self.allOwnedApps.count > 0) {
            self.appResults = [self filteredOwnedAppsForQuery:self.searchField.text ?: @""];
            [self.resultsTable reloadData];
            [self updateListCountLabel];
        } else {
            [self fetchOwnedApps];
        }
    } else if (seg.selectedSegmentIndex == 1) {
        NSString *q = [self.searchField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (q.length) [self searchOrInspectTapped];
    }
}

- (void)searchTextChanged:(UITextField *)tf {
    if (self.modeSegment.selectedSegmentIndex == 0 && self.allOwnedApps.count > 0) {
        self.appResults = [self filteredOwnedAppsForQuery:tf.text ?: @""];
        [self.resultsTable reloadData];
        [self updateListCountLabel];
    }
}

- (NSString *)legacyOwnedAppsCachePath {
    return [[self effectiveAppSupportDir] stringByAppendingPathComponent:@"owned_apps_cache.json"];
}

- (NSString *)ownedAppsCachePath {
    NSString *sidStr = @"";
    id sidObj = self.activeSession[@"steam_id"];
    if ([sidObj isKindOfClass:NSString.class]) {
        sidStr = [(NSString *)sidObj stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    } else if ([sidObj isKindOfClass:NSNumber.class] && [sidObj unsignedLongLongValue] > 0) {
        sidStr = [NSString stringWithFormat:@"%llu", [sidObj unsignedLongLongValue]];
    }
    if (sidStr.length > 0 && ![sidStr isEqualToString:@"0"]) {
        NSString *safe = [[sidStr componentsSeparatedByCharactersInSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]] componentsJoinedByString:@""];
        if (safe.length > 0) {
            return [[self effectiveAppSupportDir] stringByAppendingPathComponent:[NSString stringWithFormat:@"steam_owned_library_%@.json", safe]];
        }
    }
    return [self legacyOwnedAppsCachePath];
}

- (void)loadOwnedAppsFromCacheIfEmpty {
    if (self.allOwnedApps.count > 0) return;
    NSData *d = [NSData dataWithContentsOfFile:[self ownedAppsCachePath]];
    if (!d.length) {
        NSString *legacy = [self legacyOwnedAppsCachePath];
        if (![legacy isEqualToString:[self ownedAppsCachePath]]) {
            d = [NSData dataWithContentsOfFile:legacy];
        }
    }
    if (!d.length) return;
    NSArray *arr = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if ([arr isKindOfClass:NSArray.class] && arr.count > 0) {
        self.allOwnedApps = arr;
        self.appResults = [self filteredOwnedAppsForQuery:self.searchField.text ?: @""];
        [self.resultsTable reloadData];
        [self updateListCountLabel];
    }
}

- (void)saveOwnedAppsToCache:(NSArray<NSDictionary *> *)items {
    if (!items.count) return;
    NSString *dir = [self effectiveAppSupportDir];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSData *d = [NSJSONSerialization dataWithJSONObject:items options:0 error:nil];
    if (d.length) {
        [d writeToFile:[self ownedAppsCachePath] atomically:YES];
    }
}

- (void)setOwnedSyncStatusMessage:(nullable NSString *)message {
    if (!self.syncStatusButton || !self.syncStatusHeightConstraint) return;
    if (message.length) {
        self.syncStatusButton.hidden = NO;
        self.syncStatusHeightConstraint.constant = 44.0;
        if (@available(iOS 15.0, *)) {
            UIButtonConfiguration *cfg = self.syncStatusButton.configuration;
            cfg.title = message;
            self.syncStatusButton.configuration = cfg;
        } else {
            [self.syncStatusButton setTitle:message forState:UIControlStateNormal];
        }
    } else {
        self.syncStatusButton.hidden = YES;
        self.syncStatusHeightConstraint.constant = 0.0;
        if (@available(iOS 15.0, *)) {
            UIButtonConfiguration *cfg = self.syncStatusButton.configuration;
            cfg.title = nil;
            self.syncStatusButton.configuration = cfg;
        } else {
            [self.syncStatusButton setTitle:nil forState:UIControlStateNormal];
        }
    }
    [self.view layoutIfNeeded];
}

- (void)retryOwnedSyncTapped { [self fetchOwnedAppsForce:YES]; }
- (void)refreshOwnedTapped { [self fetchOwnedAppsForce:YES]; }
- (void)ownedRefreshPulled:(UIRefreshControl *)rc {
    (void)rc;
    [self fetchOwnedAppsForce:YES];
}

- (void)fetchOwnedApps { [self fetchOwnedAppsForce:NO]; }

- (void)fetchOwnedAppsForce:(BOOL)force {
    if (!self.activeSession) {
        [self.ownedRefreshControl endRefreshing];
        return;
    }
    if (self.ownedSyncInFlight) {
        // A refresh is already running; a later force refresh is coalesced into it.
        [self.ownedRefreshControl endRefreshing];
        return;
    }
    self.ownedSyncInFlight = YES;
    mc_sync_system_proxy_env();
    // Stale-While-Revalidate: paint the local JSON cache instantly, then always hit the
    // remote list in the background. `force` ignores the cache (in-memory rows stay visible
    // while loading) and forces a fresh ClientLicenseList / PICS resolution.
    if (!force) {
        [self loadOwnedAppsFromCacheIfEmpty];
    }
    NSData *d = [NSJSONSerialization dataWithJSONObject:self.activeSession options:0 error:nil];
    NSString *sessJSON = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (!sessJSON.length) {
        self.ownedSyncInFlight = NO;
        [self.ownedRefreshControl endRefreshing];
        return;
    }
    [self setOwnedSyncStatusMessage:nil];
    if (!self.appResults.count) {
        self.planDetailsLabel.text = MCLoc(@"正在同步 Steam 已购游戏库（含许可证并集与 VR/工具识别）...",
                                           @"Syncing the Steam owned library (license union + VR/tool metadata)...");
    } else {
        self.planDetailsLabel.text = [NSString stringWithFormat:MCLoc(@"已显示本地缓存 %lu 款已购游戏，正在后台同步最新列表...",
                                                                      @"Showing %lu cached owned games while refreshing..."),
                                      (unsigned long)self.allOwnedApps.count];
    }
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = mc_parse_rust_json(machbox_steam_list_owned_apps_json(sessJSON.UTF8String, force ? 1u : 0u));
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ss = weakSelf;
            if (!ss) return;
            ss.ownedSyncInFlight = NO;
            [ss.ownedRefreshControl endRefreshing];
            if (ss.viewDismissed) return;
            if ([res[@"ok"] boolValue] && [res[@"items"] isKindOfClass:NSArray.class]) {
                NSArray *newItems = res[@"items"];
                NSMutableSet *oldIds = [NSMutableSet set];
                for (NSDictionary *it in ss.allOwnedApps) {
                    id aid = [it isKindOfClass:NSDictionary.class] ? it[@"app_id"] : nil;
                    if (aid) [oldIds addObject:aid];
                }
                BOOL changed = (newItems.count != ss.allOwnedApps.count);
                if (!changed) {
                    for (NSDictionary *it in newItems) {
                        id aid = [it isKindOfClass:NSDictionary.class] ? it[@"app_id"] : nil;
                        if (aid && ![oldIds containsObject:aid]) { changed = YES; break; }
                    }
                }
                ss.allOwnedApps = newItems;
                [ss saveOwnedAppsToCache:ss.allOwnedApps];
                ss.appResults = [ss filteredOwnedAppsForQuery:ss.searchField.text ?: @""];
                [ss.resultsTable reloadData];
                [ss updateListCountLabel];
                [ss setOwnedSyncStatusMessage:nil];
                if (changed) ss.libraryDirty = YES;

                if ([res[@"updated_session"] isKindOfClass:NSDictionary.class]) {
                    ss.ownedSessionRefreshed = YES;
                    NSMutableDictionary *merged = [res[@"updated_session"] mutableCopy];
                    NSString *oldAcct = [ss.activeSession[@"account_name"] isKindOfClass:NSString.class] ? ss.activeSession[@"account_name"] : @"";
                    if (![merged[@"account_name"] isKindOfClass:NSString.class] || ![merged[@"account_name"] length]) {
                        if (oldAcct.length) merged[@"account_name"] = oldAcct;
                    }
                    ss.activeSession = merged;
                    sMCRecentSteamSession = merged;
                    NSData *sd = [NSJSONSerialization dataWithJSONObject:merged options:0 error:nil];
                    if (sd.length) {
                        NSString *jsonStr = [[NSString alloc] initWithData:sd encoding:NSUTF8StringEncoding];
                        if (jsonStr.length) MCKeychainSaveSteamSessionJSON(jsonStr);
                    }
                }

                NSArray *warnings = [res[@"warnings"] isKindOfClass:NSArray.class] ? res[@"warnings"] : @[];
                BOOL licenseSynced = [res[@"license_synced"] boolValue];
                ss.ownedLicenseSynced = licenseSynced;
                ss.ownedLastWarnings = warnings;
                ss.ownedLastError = nil;
                ss.ownedSyncCompleted = YES;
                if (ss.allOwnedApps.count == 0) {
                    ss.planDetailsLabel.text = MCLoc(@"未读取到公开已购列表（Steam 个人资料可能为私密）。可直接在上方输入游戏名搜索商店。",
                                                     @"No owned games returned (profile may be private). Enter any game title above to search the Steam Store.");
                } else if (!licenseSynced) {
                    ss.planDetailsLabel.text = [NSString stringWithFormat:
                        MCLoc(@"已加载 %lu 款（部分来源不可用：%@）。\n输入关键词实时筛选或点击任意游戏自动检测 ARM/x86 方案。",
                              @"Loaded %lu games (partial source: %@).\nType to filter or tap any game to auto-plan ARM vs x86."),
                        (unsigned long)ss.allOwnedApps.count,
                        warnings.count ? [warnings componentsJoinedByString:@"；"] : @"CM license union"];
                } else {
                    ss.planDetailsLabel.text = [NSString stringWithFormat:
                        MCLoc(@"已加载 %lu 款已购游戏（含 %lu 款工具/VR），输入关键词实时筛选或点击任意游戏自动检测 ARM/x86 方案。",
                              @"Loaded %lu owned games (%lu tools/VR). Type to filter or tap any game to auto-plan ARM vs x86."),
                        (unsigned long)ss.allOwnedApps.count,
                        (unsigned long)[ss ownedToolOrVRCountIn:ss.allOwnedApps]];
                }
            } else {
                NSString *err = [res[@"error"] isKindOfClass:NSString.class] ? res[@"error"] : @"Network error";
                BOOL revoked = [err containsString:@"EResult=15"] || [err containsString:@"EResult=42"];
                NSString *displayErr = revoked
                    ? MCLoc(@"Steam 登录凭证已在服务端失效/吊销 (EResult=15)，请点右上角「切换账号」重新扫码登录",
                            @"Steam session was revoked server-side (EResult=15); tap Switch Account to sign in again")
                    : err;
                ss.ownedLastError = err;
                ss.ownedSyncCompleted = YES;
                if (ss.allOwnedApps.count == 0) {
                    [ss loadOwnedAppsFromCacheIfEmpty];
                }
                if (ss.allOwnedApps.count > 0) {
                    [ss setOwnedSyncStatusMessage:revoked
                        ? displayErr
                        : MCLoc(@"⚠️ 同步最新 Steam 库失败（当前显示本地缓存），点击重试",
                                @"⚠️ Failed to sync the latest Steam library (showing local cache). Tap to retry")];
                    ss.planDetailsLabel.text = [NSString stringWithFormat:
                        MCLoc(@"已加载缓存库 %lu 款游戏（本次在线刷新失败：%@）。可直接选中预检或点击上方状态条重试。",
                              @"Using %lu cached owned games (online refresh failed: %@). Tap a game to inspect or the status bar to retry."),
                        (unsigned long)ss.allOwnedApps.count, displayErr];
                } else {
                    [ss setOwnedSyncStatusMessage:revoked
                        ? [NSString stringWithFormat:@"⚠️ %@", displayErr]
                        : [NSString stringWithFormat:
                            MCLoc(@"⚠️ 同步最新 Steam 库失败，点击重试（%@）",
                                  @"⚠️ Failed to sync the latest Steam library. Tap to retry (%@)"), displayErr]];
                    ss.planDetailsLabel.text = revoked
                        ? [NSString stringWithFormat:@"%@\n%@", displayErr, MCLoc(@"也可直接输入游戏名搜索商店。", @"You can still search the Steam Store above.")]
                        : [NSString stringWithFormat:MCLoc(@"已购库同步失败：%@\n可直接输入游戏名搜索商店。",
                                                           @"Failed to load owned library: %@\nType a game name above to search."), displayErr];
                }
            }
        });
    });
}

- (void)searchOrInspectTapped {
    [self.view endEditing:YES];
    NSString *q = [self.searchField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!q.length) {
        if (self.activeSession) {
            self.modeSegment.selectedSegmentIndex = 0;
            [self fetchOwnedApps];
        }
        return;
    }

    if (self.modeSegment.selectedSegmentIndex == 0 && self.allOwnedApps.count > 0) {
        NSArray<NSDictionary *> *filtered = [self filteredOwnedAppsForQuery:q];
        if (filtered.count > 0) {
            self.appResults = filtered;
            [self.resultsTable reloadData];
            [self updateListCountLabel];
            if (filtered.count == 1) {
                NSDictionary *only = filtered.firstObject;
                [self runPreFlightPlanForAppId:[only[@"app_id"] unsignedIntValue]
                                 fallbackTitle:[only[@"name"] description] ?: @"Game"];
            }
            return;
        }
    }

    NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
    BOOL isNumeric = ([q stringByTrimmingCharactersInSet:digits].length == 0);
    uint32_t directAppId = isNumeric ? (uint32_t)strtoul(q.UTF8String, NULL, 10) : 0;

    mc_sync_system_proxy_env();
    self.modeSegment.selectedSegmentIndex = 1;
    self.planDetailsLabel.text = [NSString stringWithFormat:MCLoc(@"正在搜索 Steam 商店: \"%@\"...", @"Searching Steam Store for \"%@\"..."), q];

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = mc_parse_rust_json(machbox_steam_search_apps_json(q.UTF8String, 30));
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ss = weakSelf;
            if (!ss || ss.viewDismissed) return;
            NSMutableArray<NSDictionary *> *items = [NSMutableArray new];
            if ([res[@"ok"] boolValue] && [res[@"items"] isKindOfClass:NSArray.class]) {
                [items addObjectsFromArray:res[@"items"]];
            }
            if (isNumeric && directAppId > 0) {
                BOOL alreadyListed = NO;
                for (NSDictionary *it in items) {
                    if ([it[@"app_id"] unsignedIntValue] == directAppId) {
                        alreadyListed = YES;
                        break;
                    }
                }
                if (!alreadyListed) {
                    [items addObject:@{
                        @"app_id": @(directAppId),
                        @"name": [NSString stringWithFormat:MCLoc(@"直接预检 AppID %u", @"Inspect AppID %u Directly"), directAppId],
                        @"price_text": @"AppID",
                    }];
                }
            }

            if (items.count > 0) {
                ss.appResults = items;
                [ss.resultsTable reloadData];
                [ss updateListCountLabel];
                [ss.resultsTable setContentOffset:CGPointZero animated:NO];
                ss.planDetailsLabel.text = [NSString stringWithFormat:MCLoc(@"找到 %lu 个商店结果，点击左侧条目开始 ARM/x86 自动检测。",
                                                                            @"Found %lu store results. Tap an item to inspect ARM vs x86."),
                                            (unsigned long)items.count];
            } else {
                [ss showAlert:MCLoc(@"未找到匹配游戏", @"No Matching Games")
                      message:res[@"error"] ?: MCLoc(@"未在商店找到匹配结果，请换个关键词重试。", @"Try a different keyword or AppID.")];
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
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *plan = mc_parse_rust_json(machbox_steam_plan_install_json(appId, sessJSON.UTF8String));
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ss = weakSelf;
            if (!ss || ss.viewDismissed) return;
            NSDictionary *upd = [plan[@"updated_session"] isKindOfClass:NSDictionary.class] ? plan[@"updated_session"] : nil;
            if (upd.count) {
                NSMutableDictionary *merged = [upd mutableCopy];
                NSString *newAcct = [merged[@"account_name"] isKindOfClass:NSString.class] ? merged[@"account_name"] : @"";
                NSString *curAcct = [ss.activeSession[@"account_name"] isKindOfClass:NSString.class] ? ss.activeSession[@"account_name"] : @"";
                if (!newAcct.length && curAcct.length) {
                    merged[@"account_name"] = curAcct;
                }
                NSString *newRef = [merged[@"refresh_token"] isKindOfClass:NSString.class] ? merged[@"refresh_token"] : @"";
                NSString *curRef = [ss.activeSession[@"refresh_token"] isKindOfClass:NSString.class] ? ss.activeSession[@"refresh_token"] : @"";
                if (!newRef.length && curRef.length) {
                    merged[@"refresh_token"] = curRef;
                }
                ss.activeSession = merged;
                sMCRecentSteamSession = merged;
                NSData *ud = [NSJSONSerialization dataWithJSONObject:merged options:0 error:nil];
                if (ud.length) {
                    NSString *jsonStr = [[NSString alloc] initWithData:ud encoding:NSUTF8StringEncoding];
                    if (jsonStr.length) MCKeychainSaveSteamSessionJSON(jsonStr);
                }
            }
            if (![plan[@"ok"] boolValue]) {
                ss.planBadgeChip = ss.planBadgeChip;
                NSString *err = [plan[@"error"] isKindOfClass:NSString.class] ? plan[@"error"] : nil;
                ss.planDetailsLabel.text = err ?: MCLoc(@"预检失败", @"Pre-flight failed");
                return;
            }
            ss.pendingPlan = plan;
            NSData *pd = [NSJSONSerialization dataWithJSONObject:plan options:0 error:nil];
            ss.pendingPlanJSON = [[NSString alloc] initWithData:pd encoding:NSUTF8StringEncoding];

            NSString *tier = [plan[@"tier"] isKindOfClass:NSString.class] ? plan[@"tier"] : @"";
            NSString *mode = [plan[@"execution_mode"] isKindOfClass:NSString.class] ? plan[@"execution_mode"] : @"";
            NSString *engine = [plan[@"engine"] isKindOfClass:NSString.class] ? plan[@"engine"] : @"";
            uint64_t estDisk = [plan[@"estimated_disk_bytes"] isKindOfClass:NSNumber.class] ? [plan[@"estimated_disk_bytes"] unsignedLongLongValue] : 0;
            uint64_t estDL = [plan[@"estimated_download_bytes"] isKindOfClass:NSNumber.class] ? [plan[@"estimated_download_bytes"] unsignedLongLongValue] : 0;
            uint64_t freeBytes = [ss availableSandboxBytes];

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

            [ss.planBadgeChip updateWithDotColor:chipColor symbolName:@"cpu" text:badgeText textColor:UIColor.whiteColor];
            NSString *resolvedName = [plan[@"app_name"] isKindOfClass:NSString.class] ? plan[@"app_name"] : nil;
            ss.planTitleLabel.text = resolvedName.length ? resolvedName : title;

            double dlMB = (double)estDL / (1024.0 * 1024.0);
            double diskMB = (double)estDisk / (1024.0 * 1024.0);
            double freeGB = (double)freeBytes / (1024.0 * 1024.0 * 1024.0);
            NSString *blockReasonStr = [plan[@"block_reason"] isKindOfClass:NSString.class] ? plan[@"block_reason"] : nil;
            NSString *extraReason = blockReasonStr.length ? [NSString stringWithFormat:@"\n%@", blockReasonStr] : @"";
            NSString *selOS = [plan[@"selected_os"] isKindOfClass:NSString.class] ? plan[@"selected_os"] : @"-";
            NSString *spaceWarn = @"";
            if (freeBytes != UINT64_MAX && estDisk + (256ULL << 20) > freeBytes) {
                allowDownload = NO;
                spaceWarn = MCLoc(@"\n⚠️ 设备剩余存储空间不足，已拦截下载。", @"\n⚠️ Insufficient free storage on device.");
            }
            ss.planDetailsLabel.text = [NSString stringWithFormat:
                MCLoc(@"AppID: %u · 引擎: %@ · 选中 OS: %@\n预计下载: %.1f MB · 解压占用: %.1f MB · 可用空间: %.1f GB%@%@",
                      @"AppID: %u · Engine: %@ · Target OS: %@\nDownload: %.1f MB · Disk: %.1f MB · Free: %.1f GB%@%@"),
                appId, engine, selOS, dlMB, diskMB, freeGB, spaceWarn, extraReason];
            ss.actionInstallBtn.enabled = allowDownload;
            const char *autoEnv = getenv("MC_STEAM_AUTO_INSTALL_APPID");
            if (autoEnv && autoEnv[0] && (uint32_t)strtoul(autoEnv, NULL, 10) == appId && allowDownload) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (ss.viewDismissed || ss.isDownloading) return;
                    if (ss.pendingPlan && [ss.pendingPlan[@"app_id"] unsignedIntegerValue] == appId) {
                        [ss startDownloadTapped];
                    }
                });
            }
        });
    });
}

- (void)autoInstallWaitForSession:(NSInteger)attempts {
    const char *env = getenv("MC_STEAM_AUTO_INSTALL_APPID");
    if (!env || !env[0] || self.viewDismissed) return;
    uint32_t appId = (uint32_t)strtoul(env, NULL, 10);
    if (!appId) return;
    if (!self.activeSession) {
        if (attempts < 45) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self autoInstallWaitForSession:attempts + 1];
            });
        }
        return;
    }
    if (self.autoInstallPlanRequested) return;
    self.autoInstallPlanRequested = YES;
    [self runPreFlightPlanForAppId:appId fallbackTitle:MCLoc(@"恢复游戏库", @"Restore Library")];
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
    NSData *wav = [self buildSilentWav1SecondPCM];
    __weak typeof(self) weakSelf = self;
    dispatch_async(mc_steam_audio_queue(), ^{
        AVAudioSession *sess = [AVAudioSession sharedInstance];
        [sess setCategory:AVAudioSessionCategoryPlayback
              withOptions:AVAudioSessionCategoryOptionMixWithOthers
                    error:nil];
        [sess setActive:YES error:nil];
        NSError *err = nil;
        AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithData:wav error:&err];
        if (player && !err) {
            player.numberOfLoops = -1;
            player.volume = 0.0f;
            [player play];
            dispatch_async(dispatch_get_main_queue(), ^{
                weakSelf.silentPlayer = player;
            });
        }
    });
}

- (void)stopSilentAudioKeepalive {
    AVAudioPlayer *player = self.silentPlayer;
    self.silentPlayer = nil;
    if (!player) return;
    dispatch_async(mc_steam_audio_queue(), ^{
        [player stop];
        [[AVAudioSession sharedInstance] setActive:NO
                                       withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                             error:nil];
    });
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
    [self.view endEditing:YES];
    if (!self.pendingPlan || !self.activeSession || self.isDownloading) return;
    uint32_t appId = [self.pendingPlan[@"app_id"] isKindOfClass:NSNumber.class] ? [self.pendingPlan[@"app_id"] unsignedIntValue] : 0;
    uint32_t depotId = [self.pendingPlan[@"selected_depot_id"] isKindOfClass:NSNumber.class] ? [self.pendingPlan[@"selected_depot_id"] unsignedIntValue] : 0;
    uint64_t manifestId = [self.pendingPlan[@"selected_manifest_id"] isKindOfClass:NSNumber.class] ? [self.pendingPlan[@"selected_manifest_id"] unsignedLongLongValue] : 0;
    if (!appId || !depotId || !manifestId) {
        [self showAlert:MCLoc(@"无法下载该条目", @"Cannot Download Title")
                message:MCLoc(@"该游戏当前未命中可用下载 Depot（可能受平台或反作弊限制）。", @"No downloadable depot selected for this title.")];
        return;
    }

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

        // Download required companion depots (e.g. Simplified Chinese / English language CPKs) into the same rawDir.
        NSArray *companions = [self.pendingPlan[@"companion_depots"] isKindOfClass:NSArray.class]
            ? self.pendingPlan[@"companion_depots"]
            : @[];
        if (rc == MACHBOX_OK && companions.count > 0) {
            NSUInteger cidx = 0;
            for (NSDictionary *comp in companions) {
                if (![comp isKindOfClass:NSDictionary.class]) continue;
                uint32_t cDepot = [comp[@"depot_id"] isKindOfClass:NSNumber.class] ? [comp[@"depot_id"] unsignedIntValue] : 0;
                uint64_t cManifest = [comp[@"manifest_id"] isKindOfClass:NSNumber.class] ? [comp[@"manifest_id"] unsignedLongLongValue] : 0;
                if (!cDepot || !cManifest) continue;
                cidx++;
                NSDictionary *cReq = @{
                    @"session": self.activeSession,
                    @"app_id": @(appId),
                    @"depot_id": @(cDepot),
                    @"manifest_id": @(cManifest),
                    @"output_dir": rawDir,
                    @"max_concurrency": @8,
                };
                NSData *cReqData = [NSJSONSerialization dataWithJSONObject:cReq options:0 error:nil];
                NSString *cReqJSON = [[NSString alloc] initWithData:cReqData encoding:NSUTF8StringEncoding];
                char *cOutJson = NULL;
                char *cErrOut = NULL;
                int32_t crc = machbox_steam_download_depot_json(taskId + cidx,
                                                                cReqJSON.UTF8String,
                                                                mc_steam_progress_trampoline,
                                                                ctx,
                                                                &cOutJson,
                                                                &cErrOut);
                NSString *cErrMsg = mc_consume_rust_str(cErrOut);
                if (cOutJson) machbox_free_string(cOutJson);
                if (crc != MACHBOX_OK) {
                    rc = crc;
                    errMsg = cErrMsg ?: [NSString stringWithFormat:@"Companion depot %u download failed (rc=%d)", cDepot, crc];
                    break;
                }
            }
        }
        free(ctx);

        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ss = weakSelf;
            if (!ss) return;
            [ss stopSilentAudioKeepalive];
            [ss endBgTaskSafely];
            ss.isDownloading = NO;
            ss.cancelDownloadBtn.enabled = NO;
            if (ss.viewDismissed) return;

            if (rc == MACHBOX_ERR_CANCELLED) {
                ss.actionInstallBtn.enabled = YES;
                ss.progressLabel.text = MCLoc(@"已暂停下载 (断点位图已保存，可随时继续)", @"Paused (resume bitmap saved)");
                return;
            }
            if (rc != MACHBOX_OK) {
                ss.actionInstallBtn.enabled = YES;
                ss.progressLabel.text = errMsg ?: MCLoc(@"下载失败", @"Download failed");
                [ss showAlert:MCLoc(@"下载出错", @"Download Error") message:ss.progressLabel.text];
                return;
            }

            ss.progressBar.progress = 1.0f;
            ss.progressLabel.text = MCLoc(@"下载校验完成，正在执行端侧换壳/新 Inode 签名...", @"Verified. Staging & signing on-device...");
            [ss runStageAndSign];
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
    [self.view endEditing:YES];
    if (self.isDownloading && self.activeDownloadTaskId != 0) {
        machbox_steam_cancel_task(self.activeDownloadTaskId);
    }
}

- (void)runStageAndSign {
    if (!self.pendingRawDir.length || !self.pendingStagedDir.length || !self.pendingPlanJSON.length) return;
    NSString *rawDir = [self.pendingRawDir copy];
    NSString *stagedDir = [self.pendingStagedDir copy];
    NSString *planJSON = [self.pendingPlanJSON copy];
    NSString *appSupportDir = [[self effectiveAppSupportDir] copy];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *errMsg = nil;
        NSInteger signedCnt = 0;
        MCStageSignStatus st = [MCOnDevicePackager stageAndSignGameFromDir:rawDir
                                                                 toGameDir:stagedDir
                                                           installPlanJSON:planJSON
                                                             appSupportDir:appSupportDir
                                                            outManifestDir:nil
                                                              outSignedCnt:&signedCnt
                                                                  outError:&errMsg];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ss = weakSelf;
            if (!ss || ss.viewDismissed) return;
            if (st == MCStageSignStatusNeedsP12) {
                [ss promptOnDemandP12Picker:errMsg];
                return;
            }
            if (st != MCStageSignStatusSuccess) {
                ss.actionInstallBtn.enabled = YES;
                [ss showAlert:MCLoc(@"端侧组装/签名失败", @"Packaging / Signing Failed")
                      message:errMsg ?: @"Unknown error"];
                return;
            }
            ss.progressLabel.text = [NSString stringWithFormat:MCLoc(@"✅ 已入库游戏库 (签名模块 %ld 个)", @"✅ Installed into Library (%ld signed binaries)"), (long)signedCnt];
            if (![stagedDir.stringByStandardizingPath isEqualToString:rawDir.stringByStandardizingPath]) {
                dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
                    MCRemovePathForcefully(rawDir, nil, nil);
                });
            }
            ss.libraryDirty = NO;
            if (ss.onLibraryUpdated) ss.onLibraryUpdated();
            [ss showAlert:MCLoc(@"安装完成", @"Installation Complete")
                  message:ss.progressLabel.text];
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
        [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.secureTextEntry = YES;
            MCAttachKeyboardDismissAccessory(tf);
        }];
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
    [self.view endEditing:YES];
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row >= (NSInteger)self.appResults.count) return;
    self.tableFocusRow = indexPath.row;
    NSDictionary *item = self.appResults[(NSUInteger)indexPath.row];
    uint32_t appId = [item[@"app_id"] unsignedIntValue];
    [self runPreFlightPlanForAppId:appId fallbackTitle:[item[@"name"] description] ?: @"Game"];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    if (textField == self.userField) {
        [self.passField becomeFirstResponder];
        return NO;
    }
    if (textField == self.passField) {
        [self loginCredTapped];
        return YES;
    }
    if (textField == self.guardField) {
        [self submitGuardCodeTapped];
        return YES;
    }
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
    if (self.storeContainer.hidden) return;
    if (action == MCGamepadActionLB && self.modeSegment.selectedSegmentIndex != 0) {
        self.modeSegment.selectedSegmentIndex = 0;
        [self storeModeChanged:self.modeSegment];
        return;
    }
    if (action == MCGamepadActionRB && self.modeSegment.selectedSegmentIndex != 1) {
        self.modeSegment.selectedSegmentIndex = 1;
        [self storeModeChanged:self.modeSegment];
        return;
    }
    if (!self.appResults.count) return;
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
    } else if (action == MCGamepadActionLeft && self.tableFocusRow > 0) {
        self.tableFocusRow = MAX(0, self.tableFocusRow - 5);
        [self.resultsTable selectRowAtIndexPath:[NSIndexPath indexPathForRow:self.tableFocusRow inSection:0]
                                       animated:YES
                                 scrollPosition:UITableViewScrollPositionMiddle];
    } else if (action == MCGamepadActionRight && self.tableFocusRow + 1 < (NSInteger)self.appResults.count) {
        self.tableFocusRow = MIN((NSInteger)self.appResults.count - 1, self.tableFocusRow + 5);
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
    [self.view endEditing:YES];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:MCLoc(@"好", @"OK") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

@end
