// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <Foundation/Foundation.h>
#import <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#else
@class UIViewController;
#endif

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, MCSteamCloudResolution) {
    MCSteamCloudResolutionPrompt = 0,
    MCSteamCloudResolutionPreferCloud = 1,
    MCSteamCloudResolutionPreferLocal = 2,
    MCSteamCloudResolutionSkip = 3,
};

FOUNDATION_EXPORT NSString *const MCSteamCloudDidSyncNotification;

/// Lightweight host-native Steam Cloud UFS sync manager with zero `steam.exe` memory overhead.
/// Reuses the saved Keychain Steam session, enforces SaveVault `pre_steam_cloud_pull` snapshots,
/// blocks empty-directory auto-PUSH, and caps pre-launch checks at <= 3.5 seconds.
@interface MCSteamCloudManager : NSObject

+ (instancetype)shared;

- (BOOL)isCloudEnabledForGameId:(NSString *)gameId;
- (void)setCloudEnabled:(BOOL)enabled forGameId:(NSString *)gameId;

- (NSString *)remoteStorageDirForGameDir:(NSString *)gameDir
                                manifest:(NSDictionary *)manifest;
- (NSString *)winePrefixDirForGameDir:(NSString *)gameDir
                             manifest:(NSDictionary *)manifest;

- (NSString * _Nullable)steamAppIdFromManifest:(NSDictionary *)manifest;
- (NSString * _Nullable)activeSteamSessionJSON;
- (uint64_t)activeSteamId64;
- (NSString * _Nullable)mockGatewayBaseURL;
- (BOOL)hasMockGatewayConfigured;

/// Reads `MC_STEAM_CLOUD_CONFLICT_POLICY=prefer_cloud|prefer_local|skip`.
- (MCSteamCloudResolution)envConflictPolicy;

/// Local non-blocking status cache (`{game_dir}/.machbox_cloud_status_{appid}.json`).
- (NSDictionary * _Nullable)cachedStatusForGameDir:(NSString *)gameDir
                                          manifest:(NSDictionary *)manifest;
- (NSString *)formattedStatusBarTextForPayload:(NSDictionary * _Nullable)payload
                                      signedIn:(BOOL)signedIn;

/// Asynchronously inspects live (or mock-gateway) Steam Cloud metadata & caches the result.
- (void)inspectCloudStatusForGameDir:(NSString *)gameDir
                            manifest:(NSDictionary *)manifest
                           timeoutMs:(uint64_t)timeoutMs
                          completion:(void (^)(NSDictionary *report))completion;

/// Synchronous bounded pre-launch cloud sync for cold-boot `BOOT_MODE_X86` / `BOOT_MODE_ARM`.
- (BOOL)executeColdBootPreLaunchSyncForGameDir:(NSString *)gameDir
                                      manifest:(NSDictionary *)manifest
                                     timeoutMs:(uint64_t)timeoutMs
                                    outSummary:(NSString * _Nullable * _Nullable)outSummary;

/// Evaluates sync plan via Rust `machbox_steam_cloud_plan_json` and enforces zero-byte guard.
- (NSDictionary *)evaluateLocalPlanForGameDir:(NSString *)gameDir
                                     manifest:(NSDictionary *)manifest
                                   cloudFiles:(NSArray<NSDictionary *> *)cloudFiles
                         lastSyncedManifestSha:(NSString * _Nullable)lastSha
                                       policy:(MCSteamCloudResolution)policy;

/// Executes real byte-level Steam Cloud sync (`auto` | `pull` | `push`) via Rust CM/HTTPS.
- (NSDictionary *)executeSyncForGameDir:(NSString *)gameDir
                               manifest:(NSDictionary *)manifest
                              direction:(NSString *)direction
                                 policy:(MCSteamCloudResolution)policy;

/// Creates mandatory `pre_steam_cloud_pull` SaveVault SHA-256 snapshot before overwriting local saves.
- (BOOL)createPrePullSnapshotForGameId:(NSString *)gameId
                               saveDir:(NSString *)saveDir
                               outMeta:(NSDictionary * _Nullable * _Nullable)outMeta;

/// Non-blocking pre-launch cloud check (hard timeout <= 3.5s; degrades cleanly offline).
- (void)preLaunchSyncForGameDir:(NSString *)gameDir
                       manifest:(NSDictionary *)manifest
                         hostVC:(UIViewController * _Nullable)hostVC
                     completion:(void (^)(BOOL ok, NSString *status, NSString *summary))completion;

/// Async PUSH triggered on game exit or HUD "立即同步存档".
- (void)pushSyncForGameDir:(NSString *)gameDir
                  manifest:(NSDictionary *)manifest
                    reason:(NSString *)reason
                completion:(void (^ _Nullable)(BOOL ok, NSString *summary))completion;

@end

NS_ASSUME_NONNULL_END
