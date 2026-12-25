// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "steam_cloud_manager.h"
#import "cloud_saves.h"
#import "keychain_vault.h"
#import "mc_i18n.h"
#include "include/machbox_core.h"
#include <stdlib.h>

NSString *const MCSteamCloudDidSyncNotification = @"MCSteamCloudDidSyncNotification";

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

static uint64_t mc_extract_jwt_sub_steamid(NSString *jwt) {
    if (!jwt.length) return 0;
    NSArray<NSString *> *parts = [jwt componentsSeparatedByString:@"."];
    if (parts.count < 2) return 0;
    NSString *b64 = [[parts[1] stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
                     stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    while (b64.length % 4 != 0) b64 = [b64 stringByAppendingString:@"="];
    NSData *d = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
    if (!d) return 0;
    id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (![obj isKindOfClass:NSDictionary.class]) return 0;
    id sub = obj[@"sub"];
    if ([sub isKindOfClass:NSString.class]) return strtoull([(NSString *)sub UTF8String], NULL, 10);
    if ([sub isKindOfClass:NSNumber.class]) return [(NSNumber *)sub unsignedLongLongValue];
    return 0;
}

static NSString *mc_policy_string(MCSteamCloudResolution policy) {
    if (policy == MCSteamCloudResolutionPreferCloud) return @"prefer_cloud";
    if (policy == MCSteamCloudResolutionPreferLocal) return @"prefer_local";
    if (policy == MCSteamCloudResolutionSkip) return @"skip";
    return @"prompt";
}

static NSDictionary *mc_parse_rust_json(char *raw) {
    NSDictionary *res = @{@"ok": @NO, @"error": @"null rust response"};
    if (raw) {
        NSData *data = [NSData dataWithBytes:raw length:strlen(raw)];
        machbox_free_string(raw);
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([obj isKindOfClass:NSDictionary.class]) res = obj;
    }
    return res;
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

- (uint64_t)activeSteamId64 {
    NSString *raw = [self activeSteamSessionJSON];
    if (!raw.length) return 0;
    NSData *d = [raw dataUsingEncoding:NSUTF8StringEncoding];
    if (!d) return 0;
    id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (![obj isKindOfClass:NSDictionary.class]) return 0;
    id sid = obj[@"steam_id"];
    if ([sid isKindOfClass:NSNumber.class] && [(NSNumber *)sid unsignedLongLongValue] > 0) {
        return [(NSNumber *)sid unsignedLongLongValue];
    }
    if ([sid isKindOfClass:NSString.class]) {
        uint64_t v = strtoull([(NSString *)sid UTF8String], NULL, 10);
        if (v > 0) return v;
    }
    uint64_t fromRef = mc_extract_jwt_sub_steamid([obj[@"refresh_token"] isKindOfClass:NSString.class] ? obj[@"refresh_token"] : nil);
    if (fromRef > 0) return fromRef;
    return mc_extract_jwt_sub_steamid([obj[@"access_token"] isKindOfClass:NSString.class] ? obj[@"access_token"] : nil);
}

- (NSString *)winePrefixDirForGameDir:(NSString *)gameDir manifest:(NSDictionary *)manifest {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *legacyInline = [gameDir stringByAppendingPathComponent:@"wine_prefix"];
    if (gameDir.length && [fm fileExistsAtPath:legacyInline]) {
        return legacyInline;
    }
    NSString *gameId = [manifest[@"id"] description];
    if (!gameId.length) gameId = [gameDir lastPathComponent];
    NSString *appSup = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MacContainer"];
    if (gameId.length) {
        NSString *realPrefix = [appSup stringByAppendingPathComponent:[NSString stringWithFormat:@"wineprefix_%@", gameId]];
        if ([fm fileExistsAtPath:realPrefix]) {
            return realPrefix;
        }
        return realPrefix;
    }
    return legacyInline;
}

- (NSString *)remoteStorageDirForGameDir:(NSString *)gameDir manifest:(NSDictionary *)manifest {
    NSString *appId = [self steamAppIdFromManifest:manifest] ?: @"0";
    NSString *mode = [[manifest[@"execution_mode"] description] lowercaseString] ?: @"";
    NSString *base = gameDir ?: NSTemporaryDirectory();
    if ([mode containsString:@"x86"] || [mode containsString:@"madeira"]) {
        NSString *prefix = [self winePrefixDirForGameDir:gameDir manifest:manifest];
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
    uint64_t steamId = [self activeSteamId64];

    NSMutableDictionary *req = [@{
        @"app_id": @(appId),
        @"steam_id": @(steamId),
        @"mode": mode,
        @"game_dir": gameDir ?: @"",
        @"cloud_files": cloudFiles ?: @[],
        @"policy": mc_policy_string(policy),
    } mutableCopy];
    if ([mode containsString:@"x86"] || [mode containsString:@"madeira"]) {
        req[@"wine_prefix_dir"] = [self winePrefixDirForGameDir:gameDir manifest:manifest];
    } else {
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
        NSString *appSup = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject ?: @"";
        req[@"sandbox_docs_dir"] = docs;
        req[@"sandbox_app_support_dir"] = appSup;
    }
    if (lastSha.length > 0) req[@"last_synced_manifest_sha"] = lastSha;

    NSData *reqData = [NSJSONSerialization dataWithJSONObject:req options:0 error:nil];
    NSString *reqStr = [[NSString alloc] initWithData:reqData encoding:NSUTF8StringEncoding] ?: @"{}";
    return mc_parse_rust_json(machbox_steam_cloud_plan_json(reqStr.UTF8String));
}

- (NSDictionary *)executeSyncForGameDir:(NSString *)gameDir
                               manifest:(NSDictionary *)manifest
                              direction:(NSString *)direction
                                 policy:(MCSteamCloudResolution)policy {
    NSString *sessJSON = [self activeSteamSessionJSON];
    if (!sessJSON.length) {
        return @{@"ok": @NO, @"status": @"skipped_offline", @"error": @"Not signed in to Steam"};
    }
    NSString *appIdStr = [self steamAppIdFromManifest:manifest] ?: @"0";
    uint32_t appId = (uint32_t)strtoul(appIdStr.UTF8String, NULL, 10);
    if (appId == 0) {
        return @{@"ok": @NO, @"status": @"error", @"error": @"Missing steam_app_id"};
    }
    NSString *gameId = [manifest[@"id"] description] ?: [gameDir lastPathComponent];
    NSString *mode = [[manifest[@"execution_mode"] description] lowercaseString] ?: @"arm_native";
    NSString *vaultRoot = MCSaveVaultRootPath();
    [NSFileManager.defaultManager createDirectoryAtPath:vaultRoot withIntermediateDirectories:YES attributes:nil error:nil];

    NSMutableDictionary *req = [@{
        @"app_id": @(appId),
        @"session_json": sessJSON,
        @"mode": mode,
        @"game_id": gameId ?: @"steam_game",
        @"game_dir": gameDir ?: @"",
        @"vault_root": vaultRoot ?: @"",
        @"source_device": (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone) ? @"ios-iphone" : @"ios-ipad",
        @"direction": direction ?: @"auto",
        @"policy": mc_policy_string(policy),
    } mutableCopy];
    if ([mode containsString:@"x86"] || [mode containsString:@"madeira"]) {
        req[@"wine_prefix_dir"] = [self winePrefixDirForGameDir:gameDir manifest:manifest];
    } else {
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
        NSString *appSup = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject ?: @"";
        req[@"sandbox_docs_dir"] = docs;
        req[@"sandbox_app_support_dir"] = appSup;
    }

    NSData *reqData = [NSJSONSerialization dataWithJSONObject:req options:0 error:nil];
    NSString *reqStr = [[NSString alloc] initWithData:reqData encoding:NSUTF8StringEncoding] ?: @"{}";
    NSDictionary *res = mc_parse_rust_json(machbox_steam_cloud_sync_execute_json(reqStr.UTF8String));
    fprintf(stderr, "[MCSteamCloud] exec app=%u dir=%s ok=%d status=%s dl=%ld(%lluB) ul=%ld(%lluB) ufs=%s(%ld) snap=%s err=%s\n",
            appId,
            (direction ?: @"auto").UTF8String,
            [res[@"ok"] boolValue] ? 1 : 0,
            [[res[@"status"] description] UTF8String],
            (long)[res[@"downloaded_count"] integerValue],
            (unsigned long long)[res[@"downloaded_bytes"] unsignedLongLongValue],
            (long)[res[@"uploaded_count"] integerValue],
            (unsigned long long)[res[@"uploaded_bytes"] unsignedLongLongValue],
            [[res[@"ufs_source"] description] UTF8String],
            (long)[res[@"ufs_rule_count"] integerValue],
            [res[@"snapshot_id"] isKindOfClass:NSString.class] ? [(NSString *)res[@"snapshot_id"] UTF8String] : "none",
            [res[@"error"] isKindOfClass:NSString.class] ? [(NSString *)res[@"error"] UTF8String] : "");
    fflush(stderr);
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
    NSDictionary *res = mc_parse_rust_json(machbox_save_vault_snapshot_json(
        vaultRoot.fileSystemRepresentation,
        (gameId ?: @"steam_game").UTF8String,
        saveDir.fileSystemRepresentation,
        "pre_steam_cloud_pull",
        (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone) ? "ios-iphone" : "ios-ipad",
        false,
        "Auto snapshot before Steam Cloud PULL"));
    BOOL ok = [res[@"ok"] boolValue];
    if (outMeta) *outMeta = res;
    return ok;
}

- (NSString *)formatSyncSummary:(NSDictionary *)res {
    BOOL ok = [res[@"ok"] boolValue];
    NSString *status = [res[@"status"] description] ?: @"unknown";
    if (!ok) {
        NSString *err = [res[@"error"] description] ?: status;
        return [NSString stringWithFormat:MCLoc(@"Steam 云同步失败：%@", @"Steam Cloud sync failed: %@"), err];
    }
    NSInteger dl = [res[@"downloaded_count"] integerValue];
    uint64_t dlB = [res[@"downloaded_bytes"] unsignedLongLongValue];
    NSInteger ul = [res[@"uploaded_count"] integerValue];
    uint64_t ulB = [res[@"uploaded_bytes"] unsignedLongLongValue];
    if (dl > 0 && ul > 0) {
        return [NSString stringWithFormat:MCLoc(@"双向同步完成：下载 %ld 文件 (%llu B) · 上传 %ld 文件 (%llu B)",
                                                @"Synced: pulled %ld (%llu B) · pushed %ld (%llu B)"),
                (long)dl, (unsigned long long)dlB, (long)ul, (unsigned long long)ulB];
    }
    if (dl > 0) {
        return [NSString stringWithFormat:MCLoc(@"已从 Steam 云端下载 %ld 文件 (%llu B)",
                                                @"Pulled %ld file(s) from Steam Cloud (%llu B)"),
                (long)dl, (unsigned long long)dlB];
    }
    if (ul > 0) {
        return [NSString stringWithFormat:MCLoc(@"已上传 %ld 文件至 Steam 云端 (%llu B)",
                                                @"Uploaded %ld file(s) to Steam Cloud (%llu B)"),
                (long)ul, (unsigned long long)ulB];
    }
    if ([status isEqualToString:@"in_sync"]) {
        return MCLoc(@"Steam 云存档已处于最新同步状态", @"Steam Cloud already up to date");
    }
    return [NSString stringWithFormat:MCLoc(@"Steam 云存档状态：%@", @"Steam Cloud: %@"), status];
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
    __block BOOL transferStarted = NO;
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

    // Hard <= 3.5s watchdog for the initial cloud check only (once real transfer begins, let it complete).
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3500 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        if (!finished && !transferStarted) {
            finishOnce(YES, @"skipped_timeout", MCLoc(@"Steam 云端检查超时 (3.5s)，已降级离线启动", @"Steam Cloud check timed out (3.5s); launching offline"));
        }
    });

    uint32_t appId = (uint32_t)strtoul(appIdStr.UTF8String, NULL, 10);
    MCSteamCloudResolution envPolicy = [self envConflictPolicy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *fetched = mc_parse_rust_json(
            machbox_steam_cloud_fetch_list_json(appId, 0, sessJSON.UTF8String, 3500));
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
            transferStarted = YES;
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
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                        NSDictionary *exec = [self executeSyncForGameDir:gameDir manifest:manifest direction:@"pull" policy:MCSteamCloudResolutionPreferCloud];
                        finishOnce([exec[@"ok"] boolValue], [exec[@"status"] description] ?: @"error", [self formatSyncSummary:exec]);
                    });
                }]];
                [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"保留本机进度并覆盖上传云端", @"Keep Local & Upload to Cloud")
                                                       style:UIAlertActionStyleDefault
                                                     handler:^(__unused UIAlertAction * _Nonnull action) {
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                        NSDictionary *exec = [self executeSyncForGameDir:gameDir manifest:manifest direction:@"push" policy:MCSteamCloudResolutionPreferLocal];
                        finishOnce([exec[@"ok"] boolValue], [exec[@"status"] description] ?: @"error", [self formatSyncSummary:exec]);
                    });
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
        if ([pStatus isEqualToString:@"pull"] || [pStatus isEqualToString:@"both"] ||
            ([pStatus isEqualToString:@"push"] && hostVC != nil)) {
            transferStarted = YES;
            NSString *dir = [pStatus isEqualToString:@"pull"] ? @"pull" : ([pStatus isEqualToString:@"push"] ? @"push" : @"auto");
            NSDictionary *exec = [self executeSyncForGameDir:gameDir manifest:manifest direction:dir policy:envPolicy];
            finishOnce([exec[@"ok"] boolValue], [exec[@"status"] description] ?: pStatus, [self formatSyncSummary:exec]);
            return;
        }
        finishOnce(YES, pStatus, [NSString stringWithFormat:MCLoc(@"Steam 云存档状态：%@", @"Steam Cloud: %@"), pStatus]);
    });
}

- (void)pushSyncForGameDir:(NSString *)gameDir
                  manifest:(NSDictionary *)manifest
                    reason:(NSString *)reason
                completion:(void (^ _Nullable)(BOOL ok, NSString *summary))completion {
    (void)reason;
    NSString *gameId = [manifest[@"id"] description] ?: [gameDir lastPathComponent];
    if (![self isCloudEnabledForGameId:gameId]) {
        if (completion) completion(YES, MCLoc(@"Steam 云存档未启用", @"Steam Cloud disabled"));
        return;
    }
    NSString *appIdStr = [self steamAppIdFromManifest:manifest];
    if (!appIdStr.length) {
        if (completion) completion(NO, MCLoc(@"当前游戏缺少 steam_app_id，无法上传 Steam 云端", @"Missing steam_app_id; cannot upload to Steam Cloud"));
        return;
    }
    if (![self activeSteamSessionJSON].length) {
        if (completion) completion(NO, MCLoc(@"未登录 Steam，无法上传至云端", @"Not signed in to Steam; cannot upload"));
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        MCSteamCloudResolution policy = [self envConflictPolicy];
        if (policy == MCSteamCloudResolutionPrompt) {
            policy = MCSteamCloudResolutionPreferLocal;
        }
        NSDictionary *exec = [self executeSyncForGameDir:gameDir manifest:manifest direction:@"push" policy:policy];
        BOOL ok = [exec[@"ok"] boolValue];
        NSString *sum = [self formatSyncSummary:exec];
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:MCSteamCloudDidSyncNotification
                                                              object:gameId
                                                            userInfo:@{@"status": [exec[@"status"] description] ?: @"error", @"summary": sum}];
            if (completion) completion(ok, sum);
        });
    });
}

@end
