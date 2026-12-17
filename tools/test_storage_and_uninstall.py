#!/usr/bin/env python3
"""Host-compiled Objective-C tests and contract guards for storage_manager, full uninstall, and log rotation."""
from __future__ import annotations
import os as _os
import sys as _sys

if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env

_sanitize_host_clang_env()

import os
import subprocess
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))


def _read(rel: str) -> str:
    with open(os.path.join(ROOT, rel), "r", encoding="utf-8") as fh:
        return fh.read()


HOST_TEST_OBJC = r'''
#import <Foundation/Foundation.h>
#import "storage_manager.h"
#include <assert.h>
#include <stdio.h>
#include <sys/stat.h>

static void writeBytes(NSString *path, size_t len, uint8_t fill) {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent
        withIntermediateDirectories:YES attributes:nil error:nil];
    NSMutableData *d = [NSMutableData dataWithLength:len];
    memset(d.mutableBytes, fill, len);
    BOOL ok = [d writeToFile:path atomically:NO];
    assert(ok);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        assert(argc >= 2);
        NSString *home = @(argv[1]);
        NSFileManager *fm = NSFileManager.defaultManager;

        // 1. Create P5R game dir with 0444 read-only file inside 0555 read-only subdir
        NSString *p5Game = [home stringByAppendingPathComponent:@"Documents/Games/steam_1687950"];
        NSString *p5RoDir = [p5Game stringByAppendingPathComponent:@"WinGame/ro_sub"];
        NSString *p5RoFile = [p5RoDir stringByAppendingPathComponent:@"locked.cpk"];
        writeBytes(p5RoFile, 4096, 'P');
        writeBytes([p5Game stringByAppendingPathComponent:@"game_manifest.json"], 0, 0);
        NSData *p5m = [@"{\"id\":\"persona_5_royal\",\"name\":\"Persona 5 Royal\",\"steam_app_id\":\"1687950\"}"
            dataUsingEncoding:NSUTF8StringEncoding];
        assert([p5m writeToFile:[p5Game stringByAppendingPathComponent:@"game_manifest.json"] atomically:YES]);
        assert(chmod(p5RoFile.fileSystemRepresentation, 0444) == 0);
        assert(chmod(p5RoDir.fileSystemRepresentation, 0555) == 0);

        // Matching SteamDownloads & independent prefix
        NSString *p5Depot = [home stringByAppendingPathComponent:@"Documents/SteamDownloads/app_1687950_depot_1687951/BASE.CPK"];
        writeBytes(p5Depot, 8192, 'D');
        NSString *p5Prefix = [home stringByAppendingPathComponent:@"Library/Application Support/MacContainer/wineprefix_persona_5_royal/user.reg"];
        writeBytes(p5Prefix, 1024, 'R');

        // 2. Sibling protected assets (Slay the Spire + Banana depot + orphan Dark Souls depot)
        NSString *stsGame = [home stringByAppendingPathComponent:@"Documents/Games/steam_646570"];
        writeBytes([stsGame stringByAppendingPathComponent:@"WinGame/desktop-1.0.jar"], 2048, 'S');
        NSData *stsm = [@"{\"id\":\"slay_the_spire\",\"name\":\"Slay the Spire\",\"steam_app_id\":\"646570\"}"
            dataUsingEncoding:NSUTF8StringEncoding];
        assert([stsm writeToFile:[stsGame stringByAppendingPathComponent:@"game_manifest.json"] atomically:YES]);
        NSString *stsPrefix = [home stringByAppendingPathComponent:@"Library/Application Support/MacContainer/wineprefix_slay_the_spire/user.reg"];
        writeBytes(stsPrefix, 512, 'W');

        NSString *dsOrphan = [home stringByAppendingPathComponent:@"Documents/SteamDownloads/app_570940_depot_570941/test.bin"];
        writeBytes(dsOrphan, 3072, 'O');

        // 3. Oversized madeira-log.txt + .Trash
        NSString *logPath = [home stringByAppendingPathComponent:@"Documents/madeira-log.txt"];
        writeBytes(logPath, 65536, 'L');
        NSString *trashFile = [home stringByAppendingPathComponent:@"Documents/.Trash/old.bin"];
        writeBytes(trashFile, 1024, 'T');

        // Test full uninstall of P5R (even with 0444/0555 files)
        uint64_t reclaimed = 0;
        NSError *err = nil;
        NSDictionary *p5Manifest = @{@"id": @"persona_5_royal", @"name": @"Persona 5 Royal", @"steam_app_id": @"1687950"};
        BOOL uok = MCUninstallGameCompletelyInHome(home, p5Game, p5Manifest, @"persona_5_royal", YES, &reclaimed, &err);
        assert(uok == YES);
        assert(err == nil);
        assert(reclaimed >= 4096 + 8192 + 1024);
        assert(![fm fileExistsAtPath:p5Game]);
        assert(![fm fileExistsAtPath:[home stringByAppendingPathComponent:@"Documents/SteamDownloads/app_1687950_depot_1687951"]]);
        assert(![fm fileExistsAtPath:[home stringByAppendingPathComponent:@"Library/Application Support/MacContainer/wineprefix_persona_5_royal"]]);

        // Ensure siblings were untouched!
        assert([fm fileExistsAtPath:[stsGame stringByAppendingPathComponent:@"WinGame/desktop-1.0.jar"]]);
        assert([fm fileExistsAtPath:stsPrefix]);

        // 4. Test log rotation (threshold = 16 KiB)
        NSUInteger rot = MCRotateOversizedLogsInHomeIfNeeded(home, 16384);
        assert(rot == 1);
        struct stat stLog, stOld;
        assert(stat(logPath.fileSystemRepresentation, &stLog) == 0 && stLog.st_size == 0);
        NSString *oldLog = [logPath stringByAppendingString:@".old"];
        assert(stat(oldLog.fileSystemRepresentation, &stOld) == 0 && stOld.st_size == 4096);

        // 5. Test ledger scanning & orphan classification
        NSDictionary *ledger = MCScanStorageLedgerInHome(home);
        assert([ledger[@"games_bytes"] unsignedLongLongValue] >= 2048);
        assert([ledger[@"steam_downloads_bytes"] unsignedLongLongValue] >= 3072);
        assert([ledger[@"trash_bytes"] unsignedLongLongValue] >= 1024);
        NSArray *items = ledger[@"items"];
        BOOL sawStsActive = NO, sawDsOrphan = NO;
        for (NSDictionary *it in items) {
            if ([it[@"sub"] isEqualToString:@"steam_646570"]) {
                assert([it[@"orphan"] boolValue] == NO);
                sawStsActive = YES;
            }
            if ([it[@"sub"] isEqualToString:@"app_570940_depot_570941"]) {
                assert([it[@"orphan"] boolValue] == YES);
                sawDsOrphan = YES;
            }
        }
        assert(sawStsActive && sawDsOrphan);

        // 6. Clean only Trash (not SteamDownloads), verify Slay the Spire remains untouched
        NSUInteger removedDirs = 0;
        uint64_t trashRec = MCCleanOrphanStorageInHome(home, NO, NO, NO, YES, &removedDirs, &err);
        assert(err == nil && removedDirs == 1 && trashRec >= 1024);
        assert(![fm fileExistsAtPath:trashFile]);
        assert([fm fileExistsAtPath:[stsGame stringByAppendingPathComponent:@"WinGame/desktop-1.0.jar"]]);

        printf("HOST_STORAGE_TEST_OK\n");
    }
    return 0;
}
'''


class StorageAndUninstallTests(unittest.TestCase):
    def test_host_objc_storage_manager_and_readonly_uninstall(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            driver = os.path.join(tmp, "test_storage.m")
            bin_path = os.path.join(tmp, "test_storage_bin")
            fake_home = os.path.join(tmp, "fake_home")
            os.makedirs(fake_home, exist_ok=True)
            with open(driver, "w", encoding="utf-8") as f:
                f.write(HOST_TEST_OBJC)
            subprocess.run([
                "xcrun", "--sdk", "macosx", "clang", "-fobjc-arc", "-O2", "-Wall", "-Werror",
                "-I", os.path.join(ROOT, "container"),
                driver,
                os.path.join(ROOT, "container", "storage_manager.m"),
                "-framework", "Foundation",
                "-o", bin_path,
            ], check=True)
            out = subprocess.check_output([bin_path, fake_home], text=True)
            self.assertIn("HOST_STORAGE_TEST_OK", out)

    def test_container_uninstall_and_rotation_wiring(self) -> None:
        main_m = _read("container/main.m")
        steam_m = _read("container/steam_store_ui.m")
        build_py = _read("tools/build_container.py")

        self.assertNotIn("removeItemAtPath:g.dirPath error:nil", main_m)
        self.assertIn("MCUninstallGameCompletely", main_m)
        self.assertIn("MCRotateOversizedLogsIfNeeded", main_m)
        self.assertIn("MCStorageManagerViewController", main_m)
        self.assertIn("MCRemovePathForcefully(rawDir", steam_m)
        self.assertIn('"storage_manager.m"', build_py)


if __name__ == "__main__":
    unittest.main()
