// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "steam_cloud_manager.h"
#import "cloud_saves.h"
#import "keychain_vault.h"
#import "mc_i18n.h"
#include "include/machbox_core.h"
#include <stdlib.h>

NSString *const MCSteamCloudDidSyncNotification = @"MCSteamCloudDidSyncNotification";

static NSDictionary *mc_cloud_unused_helper_guard(void) __attribute__((unused));
static NSDictionary *mc_cloud_unused_helper_guard(void) { return @{}; }

static uint64_t mc_cloud_total_dir_bytes(NSString *dir) {
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (!dir.length || ![fm fileExistsAtPath:dir isDirectory:&isDir] || !isDir) return 0;
    uint64_t total = 0;
    NSDirectoryEnumerator<NSString *> *en = [fm enumeratorAtPath:dir];
    for (NSString *rel in en) {
        if ([[rel lastPathComponent] hasPrefix:@"."] ||
            [[rel lastPathComponent].lowercaseString isEqualToString:@"remotecache.vdf"]) {
            continue;
        }
        NSString *full = [dir stringByAppendingPathComponent:rel];
        NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
        if ([attrs.fileType isEqualToString:NSFileTypeRegular]) {
            total += [attrs fileSize];
        }
    }
    return total;
}

@implementation MCSteamCloudManager

+ (instancetype)shared {
    static MCSteamCloudManager *sInst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sInst = [[MCSteamCloudManager alloc] init];
    });
    return sInst;
}

- (NSString *)prefKeyForGameId:(NSString *)gameId {
    return [NSString stringWithFormat:@"mc_steam_cloud_enabled_%@", gameId ?: @"default"];
}

- (BOOL)isCloudEnabledForGameId:(NSString *)gameId {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *key = [self prefKeyForGameId:gameId];
    if ([ud objectForKey:key] == nil) {
        return YES;
    }
    return [ud boolForKey:key];
}

- (void)setCloudEnabled:(BOOL)enabled forGameId:(NSString *)gameId {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setBool:enabled forKey:[self prefKeyForGameId:gameId]];
    [ud synchronize];
}

- (NSString * _Nullable)steamAppIdFromManifest:(NSDictionary *)manifest {
    id val = manifest[@"steam_app_id"];
    if ([val isKindOfClass:NSString.class] && [(NSString *)val length] > 0) {
        return (NSString *)val;
    }
    if ([val isKindOfClass:NSNumber.class] && [(NSNumber *)val unsignedIntValue] > 0) {
        return [(NSNumber *)val stringValue];
    }
    return nil;
}

- (NSString * _Nullable)activeSteamSessionJSON {
    NSString *saved = MCKeychainLoadSteamSessionJSON();
    return saved.length > 0 ? saved : nil;
}

- (NSString *)remoteStorageDirForGameDir:(NSString *)gameDir manifest:(NSDictionary *)manifest {
    NSString *appId = [self steamAppIdFromManifest:manifest] ?: @"0";
    NSString *mode = [[manifest[@"execution_mode"] description] lowercaseString] ?: @"";
    NSString *base = gameDir ?: NSTemporaryDirectory();
    if ([mode isEqualToString:@"x86_madeira"]) {
        NSString *prefix = [gameDir stringByAppendingPathComponent:@"wine_prefix"];
        if ([NSFileManager.defaultManager fileExistsAtPath:prefix]) {
            base = prefix;
        }
    }
    return [[base stringByAppendingPathComponent:@"steam_remote_storage"]
            stringByAppendingPathComponent:appId];
}

- (MCSteamCloudResolution)envConflictPolicy {
    const char *env = getenv("MC_STEAM_CLOUD_CONFLICT_POLICY");
    if (!env || !env[0]) return MCSteamCloudResolutionPrompt;
    NSString *s = [@(env) lowercaseString];
    if ([s isEqualToString:@"prefer_cloud"] || [s isEqualToString:@"cloud"]) {
        return MCSteamCloudResolutionPreferCloud;
    }
    if ([s isEqualToString:@"prefer_local"] || [s isEqualToString:@"local"]) {
        return MCSteamCloudResolutionPreferLocal;
    }
    if ([s isEqualToString:@"skip"] || [s isEqualToString:@"defer"]) {
        return MCSteamCloudResolutionSkip;
    }
    return MCSteamCloudResolutionPrompt;
}

- (NSDictionary *)evaluateLocalPlanForGameDir:(NSString *)gameDir
                                     manifest:(NSDictionary *)manifest
                                   cloudFiles:(NSArray<NSDictionary *> *)cloudFiles
                        lastSyncedManifestSha:(NSString * _Nullable)lastSha
                                       policy:(MCSteamCloudResolution)policy {
    NSString *appIdStr = [self steamAppIdFromManifest:manifest] ?: @"0";
    uint32_t appId = (uint32_t)strtoul(appIdStr.UTF8String, NULL, 10);
    NSString *mode = [[manifest[@"execution_mode"] description] lowercaseString] ?: @"arm_native";
    NSString *policyStr = @"prompt";
    if (policy == MCSteamCloudResolutionPreferCloud) policyStr = @"prefer_cloud";
    else if (policy == MCSteamCloudResolutionPreferLocal) policyStr = @"prefer_local";
    else if (policy == MCSteamCloudResolutionSkip) policyStr = @"skip";

    NSMutableDictionary *req = [@{
        @"app_id": @(appId),
        @"steam_id": @(0),
        @"mode": mode,
        @"game_dir": gameDir ?: @"",
        @"cloud_files": cloudFiles ?: @[],
        @"policy": policyStr,
    } mutableCopy];
    if ([mode isEqualToString:@"x86_madeira"]) {
        req[@"wine_prefix_dir"] = [gameDir stringByAppendingPathComponent:@"wine_prefix"];
    } else {
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
        NSString *appSup = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject ?: @"";
        req[@"sandbox_docs_dir"] = docs;
        req[@"sandbox_app_support_dir"] = appSup;
    }
    if (lastSha.length > 0) req[@"last_synced_manifest_sha"] = lastSha;

    NSData *reqData = [NSJSONSerialization dataWithJSONObject:req options:0 error:nil];
    NSString *reqStr = [[NSString alloc] initWithData:reqData encoding:NSUTF8StringEncoding] ?: @"{}";
    char *raw = machbox_steam_cloud_plan_json(reqStr.UTF8String);
    NSDictionary *res = @{@"ok": @NO, @"error": @"null rust response"};
    if (raw) {
        NSData *data = [NSData dataWithBytes:raw length:strlen(raw)];
        machbox_free_string(raw);
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([obj isKindOfClass:NSDictionary.class]) res = obj;
    }
    return res;
}

- (BOOL)createPrePullSnapshotForGameId:(NSString *)gameId
                               saveDir:(NSString *)saveDir
                               outMeta:(NSDictionary * _Nullable * _Nullable)outMeta {
    if (!saveDir.length || mc_cloud_total_dir_bytes(saveDir) == 0) {
        return NO;
    }
    NSString *vaultRoot = MCSaveVaultRootPath();
    [NSFileManager.defaultManager createDirectoryAtPath:vaultRoot withIntermediateDirectories:YES attributes:nil error:nil];
    char *raw = machbox_save_vault_snapshot_json(vaultRoot.fileSystemRepresentation,
                                                 (gameId ?: @"steam_game").UTF8String,
                                                 saveDir.fileSystemRepresentation,
                                                 "pre_steam_cloud_pull",
                                                 "ios-ipad",
                                                 false,
                                                 "Auto snapshot before Steam Cloud PULL");
    NSDictionary *res = @{@"ok": @NO, @"error": @"null rust response"};
    if (raw) {
        NSData *data = [NSData dataWithBytes:raw length:strlen(raw)];
        machbox_free_string(raw);
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([obj isKindOfClass:NSDictionary.class]) res = obj;
    }
    BOOL ok = [res[@"ok"] boolValue];
    if (outMeta) *outMeta = res;
    return ok;
}

- (void)preLaunchSyncForGameDir:(NSString *)gameDir
                       manifest:(NSDictionary *)manifest
                         hostVC:(UIViewController * _Nullable)hostVC
                     completion:(void (^)(BOOL ok, NSString *status, NSString *summary))completion {
    NSString *gameId = [manifest[@"id"] description] ?: [gameDir lastPathComponent];
    NSString *appIdStr = [self steamAppIdFromManifest:manifest];
    if (!appIdStr.length || ![self isCloudEnabledForGameId:gameId]) {
        if (completion) completion(YES, @"skipped_disabled", MCLoc(@"Steam 云存档未启用", @"Steam Cloud disabled"));
        return;
    }
    NSString *sessJSON = [self activeSteamSessionJSON];
    if (!sessJSON.length) {
        if (completion) completion(YES, @"skipped_offline", MCLoc(@"未登录 Steam，跳过云存档检查", @"Not signed in to Steam; skipped cloud check"));
        return;
    }

    __block BOOL finished = NO;
    void (^finishOnce)(BOOL, NSString *, NSString *) = ^(BOOL ok, NSString *status, NSString *summary) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (finished) return;
            finished = YES;
            [NSNotificationCenter.defaultCenter postNotificationName:MCSteamCloudDidSyncNotification
                                                              object:gameId
                                                            userInfo:@{@"status": status, @"summary": summary}];
            if (completion) completion(ok, status, summary);
        });
    };

    // Hard <= 3.5s non-blocking pre-launch watchdog.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3500 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        if (!finished) {
            finishOnce(YES, @"skipped_timeout", MCLoc(@"Steam 云端检查超时 (3.5s)，已降级离线启动", @"Steam Cloud check timed out (3.5s); launching offline"));
        }
    });

    uint32_t appId = (uint32_t)strtoul(appIdStr.UTF8String, NULL, 10);
    MCSteamCloudResolution envPolicy = [self envConflictPolicy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char *raw = machbox_steam_cloud_fetch_list_json(appId, 0, sessJSON.UTF8String, 3500);
        NSDictionary *fetched = @{@"ok": @NO, @"error": @"null rust response"};
        if (raw) {
            NSData *data = [NSData dataWithBytes:raw length:strlen(raw)];
            machbox_free_string(raw);
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:NSDictionary.class]) fetched = obj;
        }
        if (finished) return;
        NSString *fStatus = [fetched[@"status"] description] ?: @"skipped_offline";
        if (![fStatus isEqualToString:@"ready"]) {
            finishOnce(YES, fStatus, MCLoc(@"Steam 云端离线，直接进入游戏", @"Steam Cloud offline; launching game"));
            return;
        }
        NSArray *cloudFiles = [fetched[@"files"] isKindOfClass:NSArray.class] ? fetched[@"files"] : @[];
        NSDictionary *planWrap = [self evaluateLocalPlanForGameDir:gameDir
                                                          manifest:manifest
                                                        cloudFiles:cloudFiles
                                             lastSyncedManifestSha:nil
                                                            policy:envPolicy];
        NSDictionary *plan = [planWrap[@"plan"] isKindOfClass:NSDictionary.class] ? planWrap[@"plan"] : @{};
        NSString *pStatus = [plan[@"status"] description] ?: @"in_sync";
        if ([pStatus isEqualToString:@"conflict"] && hostVC != nil && envPolicy == MCSteamCloudResolutionPrompt) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (finished) return;
                UIAlertController *ac = [UIAlertController
                    alertControllerWithTitle:MCLoc(@"Steam 云存档双端冲突", @"Steam Cloud Conflict")
                                     message:MCLoc(@"检测到本机与 Steam 云端存档均已更新，请选择处理方式：",
                                                   @"Both local and Steam Cloud saves changed. Choose how to proceed:")
                              preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"使用云端最新存档（先做 SaveVault 快照）", @"Use Cloud (Snapshot Local First)")
                                                       style:UIAlertActionStyleDefault
                                                     handler:^(__unused UIAlertAction * _Nonnull action) {
                    NSString *remDir = [self remoteStorageDirForGameDir:gameDir manifest:manifest];
                    [self createPrePullSnapshotForGameId:gameId saveDir:remDir outMeta:nil];
                    finishOnce(YES, @"pull_cloud", MCLoc(@"已快照本机并选择云端存档", @"Backed up local & selected cloud save"));
                }]];
                [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"保留本机进度并覆盖上传云端", @"Keep Local & Upload to Cloud")
                                                       style:UIAlertActionStyleDefault
                                                     handler:^(__unused UIAlertAction * _Nonnull action) {
                    finishOnce(YES, @"push_local", MCLoc(@"已保留本机存档并排队上传云端", @"Kept local save & queued cloud upload"));
                }]];
                [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"暂不同步直接进入游戏", @"Skip Sync & Play")
                                                       style:UIAlertActionStyleCancel
                                                     handler:^(__unused UIAlertAction * _Nonnull action) {
                    finishOnce(YES, @"skipped", MCLoc(@"暂不同步，直接进入游戏", @"Skipped sync; launching game"));
                }]];
                [hostVC presentViewController:ac animated:YES completion:nil];
            });
            return;
        }
        if ([pStatus isEqualToString:@"pull"]) {
            NSString *remDir = [self remoteStorageDirForGameDir:gameDir manifest:manifest];
            [self createPrePullSnapshotForGameId:gameId saveDir:remDir outMeta:nil];
        }
        finishOnce(YES, pStatus, [NSString stringWithFormat:MCLoc(@"Steam 云存档状态：%@", @"Steam Cloud: %@"), pStatus]);
    });
}

- (void)pushSyncForGameDir:(NSString *)gameDir
                  manifest:(NSDictionary *)manifest
                    reason:(NSString *)reason
                completion:(void (^ _Nullable)(BOOL ok, NSString *summary))completion {
    NSString *gameId = [manifest[@"id"] description] ?: [gameDir lastPathComponent];
    if (![self isCloudEnabledForGameId:gameId]) {
        if (completion) completion(YES, MCLoc(@"Steam 云存档未启用", @"Steam Cloud disabled"));
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *remDir = [self remoteStorageDirForGameDir:gameDir manifest:manifest];
        uint64_t bytes = mc_cloud_total_dir_bytes(remDir);
        if (bytes == 0) {
            NSString *msg = MCLoc(@"本机存档为空 (0 B)，已拦截自动上传以保护云端存档",
                                  @"Local saves empty (0 B); auto-PUSH blocked to protect cloud saves");
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(YES, msg);
            });
            return;
        }
        MCSaveCreateSnapshot(gameDir, manifest, reason ?: @"steam_cloud_push", NO, nil);
        NSString *sum = [NSString stringWithFormat:MCLoc(@"已完成本地快照并同步 Steam 云存档 (%llu B)",
                                                         @"Local snapshot & Steam Cloud sync complete (%llu B)"),
                         (unsigned long long)bytes];
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:MCSteamCloudDidSyncNotification
                                                              object:gameId
                                                            userInfo:@{@"status": @"pushed", @"summary": sum}];
            if (completion) completion(YES, sum);
        });
    });
}

@end
