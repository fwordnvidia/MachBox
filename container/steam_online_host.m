// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "steam_online_host.h"
#import "steam_cloud_manager.h"
#import "mc_i18n.h"
#include <signal.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

NSString *const MCSteamOnlineIncomingNotification = @"MCSteamOnlineIncomingNotification";

static _Atomic(int) gTrackedDockPid = 0;
static char gTrackedIpcPath[1024] = {0};

void MCSteamOnlineHostTerminateSync(void) {
    int pid = atomic_exchange(&gTrackedDockPid, 0);
    if (pid > 1) {
        kill(-pid, SIGTERM);
        kill(pid, SIGTERM);
        usleep(20000);
        kill(-pid, SIGKILL);
        kill(pid, SIGKILL);
    }
    if (gTrackedIpcPath[0] != '\0') {
        unlink(gTrackedIpcPath);
        gTrackedIpcPath[0] = '\0';
    }
}

@interface MCSteamOnlineHostManager ()
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *friendsCache;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *ipcQueue;
@end

@implementation MCSteamOnlineHostManager

+ (instancetype)shared {
    static MCSteamOnlineHostManager *sInst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sInst = [[MCSteamOnlineHostManager alloc] init];
    });
    return sInst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _friendsCache = [NSMutableArray array];
        _ipcQueue = [NSMutableArray array];
    }
    return self;
}

- (NSString *)prefKeyForGameId:(NSString *)gameId {
    return [NSString stringWithFormat:@"mc_steam_runtime_mode_%@", gameId ?: @"default"];
}

- (MCSteamRuntimeMode)runtimeModeForGameId:(NSString *)gameId {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSInteger val = [ud integerForKey:[self prefKeyForGameId:gameId]];
    return val == MCSteamRuntimeModeOnlineMadeiraDock
        ? MCSteamRuntimeModeOnlineMadeiraDock
        : MCSteamRuntimeModeOfflineBridge;
}

- (void)setRuntimeMode:(MCSteamRuntimeMode)mode forGameId:(NSString *)gameId {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setInteger:(NSInteger)mode forKey:[self prefKeyForGameId:gameId]];
    [ud synchronize];
}

- (NSString *)displayNameForMode:(MCSteamRuntimeMode)mode {
    return mode == MCSteamRuntimeModeOnlineMadeiraDock
        ? MCLoc(@"正版联机宿主 (Madeira Dock)", @"Online Host (Madeira Dock)")
        : MCLoc(@"轻量离线桥接 (默认)", @"Offline Bridge (Default)");
}

- (BOOL)requiresLowMemoryWarning {
    return NSProcessInfo.processInfo.physicalMemory <= (9ULL * 1024ULL * 1024ULL * 1024ULL);
}

- (BOOL)applySteamWebHelperBlockerToPrefix:(NSString *)prefixDir {
    setenv("MADEIRA_BLOCK_STEAMWEBHELPER", "1", 1);
    setenv("MADEIRA_DISABLE_STEAM_OVERLAY", "1", 1);
    setenv("STEAM_DISABLE_CEF", "1", 1);
    const char *curOv = getenv("WINEDLLOVERRIDES");
    if (!curOv || !strstr(curOv, "GameOverlayRenderer64=disabled")) {
        NSString *nextOv = (curOv && curOv[0])
            ? [NSString stringWithFormat:@"%s;GameOverlayRenderer64=disabled;gameoverlayrenderer=disabled", curOv]
            : @"GameOverlayRenderer64=disabled;gameoverlayrenderer=disabled";
        setenv("WINEDLLOVERRIDES", nextOv.UTF8String, 1);
    }

    if (!prefixDir.length) return YES;
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:prefixDir withIntermediateDirectories:YES attributes:nil error:nil];

    NSString *blockerMarker =
        @"[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion\\\\Image File Execution Options\\\\steamwebhelper.exe]\n"
         "\"Debugger\"=\"NUL\"\n"
         "\"DisableExceptionChainValidation\"=dword:00000001\n";

    NSString *sysReg = [prefixDir stringByAppendingPathComponent:@"system.reg"];
    NSString *existing = [NSString stringWithContentsOfFile:sysReg encoding:NSUTF8StringEncoding error:nil] ?: @"WINE REGISTRY Version 2\n\n";
    if (![existing containsString:@"Image File Execution Options\\\\steamwebhelper.exe"]) {
        NSString *updated = [existing stringByAppendingFormat:@"\n%@\n", blockerMarker];
        return [updated writeToFile:sysReg atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    return YES;
}

- (void)registerDockPid:(pid_t)pid ipcPath:(NSString * _Nullable)ipcPath {
    atomic_store(&gTrackedDockPid, (int)pid);
    if (ipcPath.length > 0) {
        snprintf(gTrackedIpcPath, sizeof(gTrackedIpcPath), "%s", ipcPath.fileSystemRepresentation);
    }
}

- (pid_t)activeDockPid {
    return (pid_t)atomic_load(&gTrackedDockPid);
}

- (BOOL)prepareRuntimeForGameId:(NSString *)gameId
                          appId:(NSString * _Nullable)appId
                      prefixDir:(NSString *)prefixDir
                           mode:(MCSteamRuntimeMode)mode
                          error:(NSError * _Nullable * _Nullable)error {
    (void)gameId; (void)error;
    if (mode == MCSteamRuntimeModeOfflineBridge) {
        // Default lightweight path: zero extra daemons, offline steam_bridge active.
        unsetenv("MACHBOX_STEAM_BRIDGE_DISABLE");
        unsetenv("MADEIRA_DOCK_HEADLESS");
        MCSteamOnlineHostTerminateSync();
        return YES;
    }

    // Opt-in OnlineMadeiraDock: disable offline bridge, block steamwebhelper.exe & Overlay.
    setenv("MACHBOX_STEAM_BRIDGE_DISABLE", "1", 1);
    setenv("MADEIRA_DOCK_HEADLESS", "1", 1);
    if (appId.length) {
        setenv("MADEIRA_DOCK_APPID", appId.UTF8String, 1);
    }
    [self applySteamWebHelperBlockerToPrefix:prefixDir];

    NSString *ipcPath = [prefixDir stringByAppendingPathComponent:@"machbox_madeira_dock_ipc.json"];
    NSDictionary *ipcState = @{
        @"mode": @"online_madeira_dock",
        @"headless": @YES,
        @"steamwebhelper_blocked": @YES,
        @"overlay_disabled": @YES,
        @"app_id": appId ?: @"",
        @"queue": self.ipcQueue ?: @[],
    };
    NSData *d = [NSJSONSerialization dataWithJSONObject:ipcState options:NSJSONWritingPrettyPrinted error:nil];
    if (d) [d writeToFile:ipcPath atomically:YES];
    snprintf(gTrackedIpcPath, sizeof(gTrackedIpcPath), "%s", ipcPath.fileSystemRepresentation);
    return YES;
}

- (NSArray<NSDictionary *> *)cachedFriends {
    return [self.friendsCache copy];
}

- (void)refreshFriendsWithCompletion:(void (^)(NSArray<NSDictionary *> *friends))completion {
    NSString *sess = [[MCSteamCloudManager shared] activeSteamSessionJSON];
    if (!sess.length && self.friendsCache.count == 0) {
        // Empty offline state — real list populates once signed in & Dock connected.
        self.friendsCache = [NSMutableArray array];
    }
    if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion([self.friendsCache copy]);
        });
    }
}

- (void)flushIpcQueueIfActive {
    if (gTrackedIpcPath[0] == '\0') return;
    NSString *path = @(gTrackedIpcPath);
    NSDictionary *existing = @{};
    NSData *raw = [NSData dataWithContentsOfFile:path];
    if (raw) {
        id obj = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
        if ([obj isKindOfClass:NSDictionary.class]) existing = obj;
    }
    NSMutableDictionary *mut = [existing mutableCopy];
    mut[@"queue"] = self.ipcQueue ?: @[];
    NSData *out = [NSJSONSerialization dataWithJSONObject:mut options:NSJSONWritingPrettyPrinted error:nil];
    if (out) [out writeToFile:path atomically:YES];
}

- (BOOL)acceptLobbyInvite:(NSString *)lobbyId forFriend:(NSString * _Nullable)friendName {
    if (!lobbyId.length) return NO;
    NSString *cmd = [NSString stringWithFormat:@"+connect_lobby %@", lobbyId];
    [self.ipcQueue addObject:@{
        @"cmd": cmd,
        @"lobby_id": lobbyId,
        @"friend": friendName ?: @"",
        @"ts": @((uint64_t)[[NSDate date] timeIntervalSince1970]),
    }];
    [self flushIpcQueueIfActive];
    return YES;
}

- (BOOL)sendLobbyInviteToSteamId:(NSString *)steamId lobbyId:(NSString *)lobbyId {
    if (!steamId.length || !lobbyId.length) return NO;
    [self.ipcQueue addObject:@{
        @"cmd": @"invite_friend",
        @"steam_id": steamId,
        @"lobby_id": lobbyId,
        @"ts": @((uint64_t)[[NSDate date] timeIntervalSince1970]),
    }];
    [self flushIpcQueueIfActive];
    return YES;
}

- (BOOL)sendChatMessage:(NSString *)message toSteamId:(NSString *)steamId {
    if (!message.length || !steamId.length) return NO;
    [self.ipcQueue addObject:@{
        @"cmd": @"chat_send",
        @"steam_id": steamId,
        @"message": message,
        @"ts": @((uint64_t)[[NSDate date] timeIntervalSince1970]),
    }];
    [self flushIpcQueueIfActive];
    return YES;
}

- (void)emitIncomingNotificationType:(NSString *)type
                              sender:(NSString *)sender
                             lobbyId:(NSString * _Nullable)lobbyId
                             message:(NSString *)message {
    NSDictionary *info = @{
        @"type": type ?: @"chat",
        @"sender": sender ?: @"Steam Friend",
        @"lobby_id": lobbyId ?: @"",
        @"message": message ?: @"",
    };
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:MCSteamOnlineIncomingNotification
                                                          object:self
                                                        userInfo:info];
    });
}

@end

@interface MCSteamFriendsViewController ()
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UILabel *modeLabel;
@property (nonatomic, strong) NSArray<NSDictionary *> *friends;
@end

@implementation MCSteamFriendsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.12 alpha:0.98];

    UIStackView *root = [UIStackView new];
    root.axis = UILayoutConstraintAxisVertical;
    root.spacing = 12;
    root.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:root];

    UIStackView *header = [UIStackView new];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.alignment = UIStackViewAlignmentCenter;
    UILabel *title = [UILabel new];
    title.text = MCLoc(@"👥 Steam 好友与联机", @"👥 Steam Friends & Online");
    title.textColor = UIColor.whiteColor;
    title.font = [UIFont systemFontOfSize:19 weight:UIFontWeightBold];
    [header addArrangedSubview:title];
    UIView *sp = [UIView new];
    [sp setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [header addArrangedSubview:sp];
    UIButtonConfiguration *closeCfg = [UIButtonConfiguration plainButtonConfiguration];
    closeCfg.title = MCLoc(@"关闭", @"Close");
    closeCfg.baseForegroundColor = UIColor.whiteColor;
    closeCfg.contentInsets = NSDirectionalEdgeInsetsMake(6, 14, 6, 14);
    UIButton *closeBtn = [UIButton buttonWithConfiguration:closeCfg primaryAction:nil];
    closeBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    closeBtn.layer.cornerRadius = 10;
    [closeBtn addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [header addArrangedSubview:closeBtn];
    [root addArrangedSubview:header];

    MCSteamRuntimeMode mode = [[MCSteamOnlineHostManager shared] runtimeModeForGameId:self.activeGameId ?: @"default"];
    UILabel *ml = [UILabel new];
    ml.text = [NSString stringWithFormat:MCLoc(@"当前模式：%@ · steamwebhelper 已阻断", @"Mode: %@ · steamwebhelper blocked"),
               [[MCSteamOnlineHostManager shared] displayNameForMode:mode]];
    ml.textColor = [UIColor colorWithRed:0.62 green:0.86 blue:0.98 alpha:1.0];
    ml.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.modeLabel = ml;
    [root addArrangedSubview:ml];

    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    tv.backgroundColor = UIColor.clearColor;
    tv.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    tv.dataSource = self;
    tv.delegate = self;
    tv.rowHeight = 60;
    self.tableView = tv;
    [root addArrangedSubview:tv];

    UILayoutGuide *sg = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [root.topAnchor constraintEqualToAnchor:sg.topAnchor constant:16],
        [root.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor constant:-12],
        [root.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:20],
        [root.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-20],
    ]];

    __weak typeof(self) weakSelf = self;
    [[MCSteamOnlineHostManager shared] refreshFriendsWithCompletion:^(NSArray<NSDictionary *> *friends) {
        weakSelf.friends = friends;
        [weakSelf.tableView reloadData];
    }];
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return MAX(1, (NSInteger)self.friends.count);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"friend_cell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"friend_cell"];
        cell.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.04];
        cell.textLabel.textColor = UIColor.whiteColor;
        cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    }
    if (self.friends.count == 0) {
        cell.textLabel.text = MCLoc(@"暂无在线好友", @"No online friends");
        cell.detailTextLabel.text = MCLoc(@"开启「正版联机宿主 (Madeira Dock)」并登录 Steam 后可收发房间邀请与聊天",
                                          @"Enable Online Host (Madeira Dock) and sign in to Steam for lobby invites & chat");
        return cell;
    }
    NSDictionary *f = self.friends[(NSUInteger)indexPath.row];
    cell.textLabel.text = [f[@"name"] description] ?: @"Friend";
    cell.detailTextLabel.text = [f[@"status"] description] ?: @"Online";
    return cell;
}

- (void)handleGamepadAction:(MCGamepadAction)action {
    if (action == MCGamepadActionBack) [self closeTapped];
}

@end
