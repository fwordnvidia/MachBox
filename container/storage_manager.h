// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <Foundation/Foundation.h>
#include <TargetConditionals.h>

#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT uint64_t MCDefaultLogMaxBytes(void);

/// Recursively calculates total regular-file byte size under `path` without following symlinks.
FOUNDATION_EXPORT uint64_t MCComputeDirectoryBytes(NSString *path, NSUInteger * _Nullable outFileCount);

/// Clears UF_IMMUTABLE/UF_APPEND and read-only POSIX permissions (0444/0555), then physically
/// unlinks/rmdir's `path` without moving to `.Trash`.
FOUNDATION_EXPORT BOOL MCRemovePathForcefully(NSString *path,
                                              NSError * _Nullable __autoreleasing * _Nullable outError,
                                              NSUInteger * _Nullable outFailedCount);

/// Completely uninstalls a game and its associated SteamDownloads / independent Wine prefix
/// while protecting any Steam AppID or Wine prefix claimed by another installed game.
FOUNDATION_EXPORT BOOL MCUninstallGameCompletelyInHome(NSString *homeDir,
                                                       NSString *gameDirPath,
                                                       NSDictionary * _Nullable manifest,
                                                       NSString * _Nullable gameId,
                                                       BOOL removeWinePrefix,
                                                       uint64_t * _Nullable outReclaimedBytes,
                                                       NSError * _Nullable __autoreleasing * _Nullable outError);

FOUNDATION_EXPORT BOOL MCUninstallGameCompletely(NSString *gameDirPath,
                                                 NSDictionary * _Nullable manifest,
                                                 NSString * _Nullable gameId,
                                                 BOOL removeWinePrefix,
                                                 uint64_t * _Nullable outReclaimedBytes,
                                                 NSError * _Nullable __autoreleasing * _Nullable outError);

/// Rotates/caps `madeira-log.txt`, `madeira-stdout.txt`, `machbox_ring.log`, and `wineprefix_*/madeira_wine.log`
/// whenever a file exceeds `maxBytes` (0 -> 32 MiB default), preserving up to 4 MiB tail in `<file>.old`.
FOUNDATION_EXPORT NSUInteger MCRotateOversizedLogsInHomeIfNeeded(NSString *homeDir, uint64_t maxBytes);
FOUNDATION_EXPORT NSUInteger MCRotateOversizedLogsIfNeeded(uint64_t maxBytes);

/// Scans sandbox storage ledger in `homeDir` (or NSHomeDirectory() if nil).
FOUNDATION_EXPORT NSDictionary<NSString *, id> *MCScanStorageLedgerInHome(NSString *homeDir);
FOUNDATION_EXPORT NSDictionary<NSString *, id> *MCScanStorageLedger(void);

/// Cleans `.Trash`, oversized/archived logs, and optionally orphan SteamDownloads / orphan wineprefix_* dirs.
FOUNDATION_EXPORT uint64_t MCCleanOrphanStorageInHome(NSString *homeDir,
                                                      BOOL includeOrphanSteamDownloads,
                                                      BOOL includeOrphanPrefixes,
                                                      BOOL includeOversizedLogs,
                                                      BOOL includeTrash,
                                                      NSUInteger * _Nullable outRemovedDirs,
                                                      NSError * _Nullable __autoreleasing * _Nullable outError);

#if TARGET_OS_IPHONE
@interface MCStorageManagerViewController : UIViewController
@property (nonatomic, copy, nullable) UIColor *accentColor;
@property (nonatomic, copy, nullable) void (^onStorageChanged)(void);
@end
#endif

NS_ASSUME_NONNULL_END
