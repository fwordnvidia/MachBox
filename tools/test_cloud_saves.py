#!/usr/bin/env python3
"""Host unit tests for container/cloud_saves.m sync rules, exclusions, and MC_CLOUD_SAVE_DIR."""
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import os
import shutil
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
CONTAINER = os.path.join(ROOT, "container")

HARNESS_OBJC = r"""
#import <Foundation/Foundation.h>
#import <utime.h>
#include <assert.h>
#import "cloud_saves.h"
#import "steam_cloud_manager.h"
#include <stdlib.h>
#include <string.h>

NSString *const MCSteamCloudDidSyncNotification = @"MCSteamCloudDidSyncNotification";
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wincomplete-implementation"
@implementation MCSteamCloudManager
+ (instancetype)shared { static MCSteamCloudManager *s; if (!s) s = [MCSteamCloudManager new]; return s; }
- (NSString *)steamAppIdFromManifest:(NSDictionary *)manifest { (void)manifest; return nil; }
- (BOOL)isCloudEnabledForGameId:(NSString *)gameId { (void)gameId; return NO; }
- (NSDictionary *)executeSyncForGameDir:(NSString *)d manifest:(NSDictionary *)m direction:(NSString *)dir policy:(MCSteamCloudResolution)p {
    (void)d; (void)m; (void)dir; (void)p; return @{@"ok": @YES};
}
- (NSString *)winePrefixDirForGameDir:(NSString *)d manifest:(NSDictionary *)m { (void)d; (void)m; return @""; }
@end
#pragma clang diagnostic pop

char *machbox_denuvo_vault_backup_json(const char *prefix_root, const char *vault_token_dir) {
    (void)prefix_root;
    (void)vault_token_dir;
    return strdup("{\"ok\":true,\"copied_count\":0}");
}

void machbox_free_string(char *ptr) {
    free(ptr);
}

static void WriteFileWithMtime(NSString *path, NSString *text, time_t mtime) {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    assert([text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    struct utimbuf tb = { .actime = mtime, .modtime = mtime };
    assert(utime(path.fileSystemRepresentation, &tb) == 0);
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        assert(argc >= 2);
        NSString *root = [NSString stringWithUTF8String:argv[1]];
        NSFileManager *fm = NSFileManager.defaultManager;

        // 1. Exclusion checks
        assert(MCCloudShouldExcludeRelativePath(@"MacContainer/state.json") == YES);
        assert(MCCloudShouldExcludeRelativePath(@"PSOCache/abc.bin") == YES);
        assert(MCCloudShouldExcludeRelativePath(@"ShaderCache/s1") == YES);
        assert(MCCloudShouldExcludeRelativePath(@"Sub/.DS_Store") == YES);
        assert(MCCloudShouldExcludeRelativePath(@"Sub/._save.dat") == YES);
        assert(MCCloudShouldExcludeRelativePath(@"Sub/slot1.tmp") == YES);
        assert(MCCloudShouldExcludeRelativePath(@"Sub/slot1.sav.icloud") == YES);
        assert(MCCloudShouldExcludeRelativePath(@"Supergiant Games/Hades II/Profile1.sav") == NO);
        assert(MCCloudShouldExcludeRelativePath(@"slot0.dat") == NO);

        // 2. RelPath resolution
        NSArray *defPaths = MCCloudResolveSaveRelPaths(nil, @{@"id": @"hades_ii"});
        assert([defPaths containsObject:@"Library/Application Support"]);
        assert([defPaths containsObject:@"Documents/Saves"]);

        NSArray *customPaths = MCCloudResolveSaveRelPaths(nil, @{
            @"id": @"custom",
            @"cloud_save_paths": @[@"/Library/Application Support/Studio/", @"Documents/Saves/..bad"]
        });
        assert(customPaths.count == 1);
        assert([customPaths[0] isEqualToString:@"Library/Application Support/Studio"]);

        // 3. Pair sync: mtime resolution + exclusion + symlink skip
        NSString *localDir = [root stringByAppendingPathComponent:@"local"];
        NSString *remoteDir = [root stringByAppendingPathComponent:@"remote"];
        time_t now = time(NULL);

        WriteFileWithMtime([localDir stringByAppendingPathComponent:@"keep_local.sav"], @"local-newer", now - 10);
        WriteFileWithMtime([remoteDir stringByAppendingPathComponent:@"keep_local.sav"], @"remote-older", now - 100);

        WriteFileWithMtime([localDir stringByAppendingPathComponent:@"pull_me.sav"], @"local-older", now - 200);
        WriteFileWithMtime([remoteDir stringByAppendingPathComponent:@"pull_me.sav"], @"remote-newer", now - 5);

        // Within 2s jitter -> should NOT overwrite
        WriteFileWithMtime([localDir stringByAppendingPathComponent:@"jitter.sav"], @"local-jitter", now - 50);
        WriteFileWithMtime([remoteDir stringByAppendingPathComponent:@"jitter.sav"], @"remote-jitter", now - 49);

        WriteFileWithMtime([remoteDir stringByAppendingPathComponent:@"new_from_cloud.sav"], @"cloud-only", now - 2);
        WriteFileWithMtime([remoteDir stringByAppendingPathComponent:@"PSOCache/ignore.bin"], @"pso", now);
        WriteFileWithMtime([remoteDir stringByAppendingPathComponent:@".DS_Store"], @"ds", now);
        [fm createSymbolicLinkAtPath:[remoteDir stringByAppendingPathComponent:@"sym.sav"]
                 withDestinationPath:@"/etc/hosts" error:nil];

        MCCloudSyncStats pullStats = {0};
        NSError *err = nil;
        assert(MCCloudSyncDirectoryPair(localDir, remoteDir, YES, NO, &pullStats, &err));
        assert(err == nil);
        assert(pullStats.errorCount == 0);
        assert(pullStats.copiedFiles == 2);   // pull_me.sav + new_from_cloud.sav
        assert(pullStats.skippedFiles == 2);  // keep_local.sav + jitter.sav

        NSString *sKeep = [NSString stringWithContentsOfFile:[localDir stringByAppendingPathComponent:@"keep_local.sav"] encoding:NSUTF8StringEncoding error:nil];
        NSString *sPull = [NSString stringWithContentsOfFile:[localDir stringByAppendingPathComponent:@"pull_me.sav"] encoding:NSUTF8StringEncoding error:nil];
        NSString *sJit  = [NSString stringWithContentsOfFile:[localDir stringByAppendingPathComponent:@"jitter.sav"] encoding:NSUTF8StringEncoding error:nil];
        NSString *sNew  = [NSString stringWithContentsOfFile:[localDir stringByAppendingPathComponent:@"new_from_cloud.sav"] encoding:NSUTF8StringEncoding error:nil];
        assert([sKeep isEqualToString:@"local-newer"]);
        assert([sPull isEqualToString:@"remote-newer"]);
        assert([sJit isEqualToString:@"local-jitter"]);
        assert([sNew isEqualToString:@"cloud-only"]);
        assert(![fm fileExistsAtPath:[localDir stringByAppendingPathComponent:@"PSOCache/ignore.bin"]]);
        assert(![fm fileExistsAtPath:[localDir stringByAppendingPathComponent:@"sym.sav"]]);

        // Now push local -> remote: keep_local.sav should update remote!
        MCCloudSyncStats pushStats = {0};
        assert(MCCloudSyncDirectoryPair(localDir, remoteDir, NO, NO, &pushStats, &err));
        assert(pushStats.copiedFiles == 1);
        NSString *sRemKeep = [NSString stringWithContentsOfFile:[remoteDir stringByAppendingPathComponent:@"keep_local.sav"] encoding:NSUTF8StringEncoding error:nil];
        assert([sRemKeep isEqualToString:@"local-newer"]);

        // 4. Env override MC_CLOUD_SAVE_DIR via MCCloudIsConfigured / MCCloudSyncGame
        NSString *fakeHome = [root stringByAppendingPathComponent:@"home"];
        NSString *envCloud = [root stringByAppendingPathComponent:@"cloud_root"];
        setenv("MC_CLOUD_HOME_OVERRIDE", fakeHome.fileSystemRepresentation, 1);
        setenv("MC_CLOUD_SAVE_DIR", envCloud.fileSystemRepresentation, 1);
        assert(MCCloudIsConfigured() == YES);

        WriteFileWithMtime([envCloud stringByAppendingPathComponent:@"test_game/Documents/Saves/Profile1.sav"],
                           @"cloud-profile-v2", now - 3);
        __block BOOL done = NO;
        __block BOOL syncOK = NO;
        __block MCCloudSyncStats gameStats = {0};
        MCCloudSyncGame(nil, @{@"id": @"test_game"}, YES, ^(BOOL ok, MCCloudSyncStats st, NSString *summary) {
            (void)summary;
            syncOK = ok;
            gameStats = st;
            done = YES;
        });
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5.0];
        while (!done && [deadline timeIntervalSinceNow] > 0) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, true);
        }
        assert(done);
        assert(syncOK);
        assert(gameStats.copiedFiles == 1);
        NSString *pulled = [NSString stringWithContentsOfFile:[fakeHome stringByAppendingPathComponent:@"Documents/Saves/Profile1.sav"]
                                                     encoding:NSUTF8StringEncoding error:nil];
        assert([pulled isEqualToString:@"cloud-profile-v2"]);

        // 5. ZIP create/extract round-trip
        NSString *zipSrc = [root stringByAppendingPathComponent:@"zip_src"];
        NSString *zipOut = [root stringByAppendingPathComponent:@"test_save.zip"];
        NSString *zipDst = [root stringByAppendingPathComponent:@"zip_dst"];
        WriteFileWithMtime([zipSrc stringByAppendingPathComponent:@"Profile1.sav"], @"zip-save-v1", now - 4);
        WriteFileWithMtime([zipSrc stringByAppendingPathComponent:@"sub/cfg.json"], @"{\"ok\":true}", now - 4);
        WriteFileWithMtime([zipSrc stringByAppendingPathComponent:@"PSOCache/skip.bin"], @"nope", now - 4);
        assert(MCCloudCreateZip(zipSrc, zipOut, nil, &err));
        assert(MCCloudExtractZip(zipOut, zipDst, &err));
        NSString *u1 = [NSString stringWithContentsOfFile:[zipDst stringByAppendingPathComponent:@"Profile1.sav"] encoding:NSUTF8StringEncoding error:nil];
        NSString *u2 = [NSString stringWithContentsOfFile:[zipDst stringByAppendingPathComponent:@"sub/cfg.json"] encoding:NSUTF8StringEncoding error:nil];
        assert([u1 isEqualToString:@"zip-save-v1"]);
        assert([u2 isEqualToString:@"{\"ok\":true}"]);
        assert(![fm fileExistsAtPath:[zipDst stringByAppendingPathComponent:@"PSOCache/skip.bin"]]);

        // 6. Local Time Machine Vault & undoable rollback
        NSString *iosVault = [root stringByAppendingPathComponent:@"ios_vault"];
        setenv("MACHBOX_IOS_SAVE_VAULT_DIR", iosVault.fileSystemRepresentation, 1);
        NSDictionary *snapMan = @{@"id": @"vault_game", @"save_rel": @"Documents/Saves"};
        WriteFileWithMtime([fakeHome stringByAppendingPathComponent:@"Documents/Saves/Profile1.sav"], @"ios-master-v1", now - 10);
        NSDictionary *snap1 = MCSaveCreateSnapshot(nil, snapMan, @"manual_backup", NO, &err);
        assert(snap1 != nil);
        assert([snap1[@"reason"] isEqualToString:@"initial_ios_backup"]);
        assert([snap1[@"locked"] boolValue] == YES);

        WriteFileWithMtime([fakeHome stringByAppendingPathComponent:@"Documents/Saves/Profile1.sav"], @"ios-progress-v2", now - 1);
        NSDictionary *preRb = nil;
        assert(MCSaveRollbackToSnapshot(nil, snapMan, snap1[@"snapshot_id"], &preRb, &err));
        assert(preRb != nil);
        assert([preRb[@"reason"] isEqualToString:@"pre_rollback_backup"]);
        NSString *restored = [NSString stringWithContentsOfFile:[fakeHome stringByAppendingPathComponent:@"Documents/Saves/Profile1.sav"]
                                                        encoding:NSUTF8StringEncoding error:nil];
        assert([restored isEqualToString:@"ios-master-v1"]);
        assert(MCSaveToggleSnapshotLock(@"vault_game", preRb[@"snapshot_id"], YES));

        // 7. Crash guard simulation (stale PID session)
        [NSUserDefaults.standardUserDefaults setObject:@{
            @"game_id": @"vault_game",
            @"pid": @(9999999),
            @"started_at": @(12345)
        } forKey:@"mc_save_active_session_v1"];
        [NSUserDefaults.standardUserDefaults synchronize];
        MCSaveDetectUncleanPreviousSessionOnBoot();
        assert(MCSaveLastSessionWasClean(@"vault_game") == NO);
        MCSaveClearCrashGuard(@"vault_game");
        assert(MCSaveLastSessionWasClean(@"vault_game") == YES);

        printf("test_cloud_saves C-harness OK\n");
        return 0;
    }
}
"""


class CloudSavesTests(unittest.TestCase):
    def test_cloud_saves_objc(self):
        tmp = tempfile.mkdtemp(prefix="mc_test_cloud_")
        try:
            harness_m = os.path.join(tmp, "harness.m")
            bin_path = os.path.join(tmp, "test_cloud_saves_bin")
            with open(harness_m, "w", encoding="utf-8") as f:
                f.write(HARNESS_OBJC)
            subprocess.check_call([
                "xcrun", "clang", "-fobjc-arc", "-Wall", "-Werror",
                "-I", CONTAINER,
                harness_m,
                os.path.join(CONTAINER, "cloud_saves.m"),
                "-framework", "Foundation",
                "-lz",
                "-o", bin_path,
            ])
            work = os.path.join(tmp, "work")
            os.makedirs(work, exist_ok=True)
            out = subprocess.check_output([bin_path, work], text=True)
            self.assertIn("test_cloud_saves C-harness OK", out)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
