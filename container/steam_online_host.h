// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import "gamepad_nav.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, MCSteamRuntimeMode) {
    /// Global default: 0 extra background daemons, uses lightweight offline steam_bridge.
    MCSteamRuntimeModeOfflineBridge = 0,
    /// Opt-in per-game official networking stack via headless madeira-dock (8 GB RAM warning).
    MCSteamRuntimeModeOnlineMadeiraDock = 1,
};

/// Posted on incoming friend chat or Rich Presence `+connect_lobby <id>` invite.
/// userInfo: @{@"type": @"invite"|@"chat", @"sender": NSString, @"lobby_id": NSString, @"message": NSString}
FOUNDATION_EXPORT NSString *const MCSteamOnlineIncomingNotification;

/// Async-signal-safe synchronous termination of any tracked headless `madeira-dock` process.
/// Invoked on normal game exit AND inside `MCHardExitWithCleanFlush` to prevent zombie processes.
FOUNDATION_EXPORT void MCSteamOnlineHostTerminateSync(void);

@interface MCSteamOnlineHostManager : NSObject

+ (instancetype)shared;

- (MCSteamRuntimeMode)runtimeModeForGameId:(NSString *)gameId;
- (void)setRuntimeMode:(MCSteamRuntimeMode)mode forGameId:(NSString *)gameId;
- (NSString *)displayNameForMode:(MCSteamRuntimeMode)mode;
- (BOOL)requiresLowMemoryWarning;

/// Applies Wine IFEO + env vars blocking `steamwebhelper.exe` and Steam Overlay injection.
- (BOOL)applySteamWebHelperBlockerToPrefix:(NSString *)prefixDir;

/// Checks whether authentic `madeira-dock` + official Windows `steamclient64.dll` payload exist.
- (BOOL)hasOnlineDockPayloadForPrefix:(NSString *)prefixDir
                        missingReason:(NSString * _Nullable * _Nullable)outReason;

/// Prepares runtime mode for an x86 launch. In default `OfflineBridge` mode, guarantees 0 daemon spawns.
- (BOOL)prepareRuntimeForGameId:(NSString *)gameId
                          appId:(NSString * _Nullable)appId
                      prefixDir:(NSString *)prefixDir
                           mode:(MCSteamRuntimeMode)mode
                          error:(NSError * _Nullable * _Nullable)error;

/// Tracks an external `madeira-dock` PID for cleanup on exit/MCHardExitWithCleanFlush.
- (void)registerDockPid:(pid_t)pid ipcPath:(NSString * _Nullable)ipcPath;
- (pid_t)activeDockPid;

/// Friends, Rich Presence `+connect_lobby <lobby_id>`, invites, and lightweight chat.
- (NSArray<NSDictionary *> *)cachedFriends;
- (void)refreshFriendsWithCompletion:(void (^)(NSArray<NSDictionary *> *friends))completion;
- (BOOL)acceptLobbyInvite:(NSString *)lobbyId forFriend:(NSString * _Nullable)friendName;
- (BOOL)sendLobbyInviteToSteamId:(NSString *)steamId lobbyId:(NSString *)lobbyId;
- (BOOL)sendChatMessage:(NSString *)message toSteamId:(NSString *)steamId;
- (void)emitIncomingNotificationType:(NSString *)type
                              sender:(NSString *)sender
                             lobbyId:(NSString * _Nullable)lobbyId
                             message:(NSString *)message;

@end

/// Launcher/modal Friends, Chat & Lobby Invite panel (solid dark translucent, zero CABackdropLayer).
@interface MCSteamFriendsViewController : GCEventViewController <MCGamepadNavTarget, UITableViewDataSource, UITableViewDelegate>

@property (nonatomic, copy, nullable) NSString *activeGameId;

@end

NS_ASSUME_NONNULL_END
