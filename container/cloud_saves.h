#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    NSUInteger scannedFiles;
    NSUInteger copiedFiles;
    NSUInteger skippedFiles;
    NSUInteger errorCount;
} MCCloudSyncStats;

FOUNDATION_EXPORT NSString *const MCCloudSyncDidUpdateNotification;

BOOL MCCloudIsConfigured(void);
NSString * _Nullable MCCloudFolderDisplayName(void);
BOOL MCCloudSaveBookmarkFromURL(NSURL *url, NSError * _Nullable * _Nullable outError);
void MCCloudClearBookmark(void);

NSArray<NSString *> *MCCloudResolveSaveRelPaths(NSString * _Nullable gameDir,
                                                NSDictionary * _Nullable manifest);

BOOL MCCloudShouldExcludeRelativePath(NSString *relPath);

BOOL MCCloudSyncDirectoryPair(NSString *localDir,
                              NSString *remoteDir,
                              BOOL pull,
                              BOOL useCoordinator,
                              MCCloudSyncStats * _Nullable outStats,
                              NSError * _Nullable * _Nullable outError);

void MCCloudRegisterActiveGame(NSString * _Nullable gameDir,
                               NSDictionary * _Nullable manifest);

void MCCloudSyncGame(NSString * _Nullable gameDir,
                     NSDictionary * _Nullable manifest,
                     BOOL pull,
                     void (^ _Nullable completion)(BOOL ok, MCCloudSyncStats stats, NSString *summary));

void MCCloudTriggerActiveGamePushIfNeeded(const char *reason);

NSString *MCCloudStatusSummary(void);

// ---- PKZIP Save Helpers (Foundation + zlib) ----
BOOL MCCloudCreateZip(NSString *sourceDir,
                      NSString *zipPath,
                      NSString * _Nullable baseRelPrefix,
                      NSError * _Nullable * _Nullable outError);

BOOL MCCloudExtractZip(NSString *zipPath,
                       NSString *destDir,
                       NSError * _Nullable * _Nullable outError);

// ---- Crash & Clean-Exit Guard ----
void MCSaveDetectUncleanPreviousSessionOnBoot(void);
void MCSaveMarkGameSessionStarted(NSString * _Nullable gameId);
void MCSaveMarkGameSessionCleanExit(NSString * _Nullable gameId);
BOOL MCSaveLastSessionWasClean(NSString * _Nullable gameId);
void MCSaveClearCrashGuard(NSString * _Nullable gameId);

// ---- Local Time Machine Save Vault & One-Click Rollback ----
NSString *MCSaveVaultRootPath(void);
NSString *MCSaveGameSafeId(NSString * _Nullable gameId);
NSDictionary *MCSaveComputeLocalStats(NSString * _Nullable gameDir,
                                      NSDictionary * _Nullable manifest,
                                      NSString * _Nullable explicitSaveRel);

NSDictionary * _Nullable MCSaveCreateSnapshot(NSString * _Nullable gameDir,
                                              NSDictionary * _Nullable manifest,
                                              NSString *reason,
                                              BOOL lockSnapshot,
                                              NSError * _Nullable * _Nullable outError);

NSArray<NSDictionary *> *MCSaveListSnapshots(NSString * _Nullable gameId);
BOOL MCSaveToggleSnapshotLock(NSString * _Nullable gameId, NSString *snapshotId, BOOL locked);
BOOL MCSaveRollbackToSnapshot(NSString * _Nullable gameDir,
                              NSDictionary * _Nullable manifest,
                              NSString *snapshotId,
                              NSDictionary * _Nullable * _Nullable outPreBackup,
                              NSError * _Nullable * _Nullable outError);

// ---- Sync Channels & Native WebDAV ----
NSString *MCSaveSyncChannel(void);  // "icloud" | "webdav" | "lan"
void MCSaveSetSyncChannel(NSString *channel);
NSDictionary *MCSaveWebDAVConfig(void);
void MCSaveSetWebDAVConfig(NSDictionary *cfg);
BOOL MCSaveWebDAVIsConfigured(void);
void MCSaveWebDAVTestConnection(void (^completion)(BOOL ok, NSString *message));
void MCSaveWebDAVSyncGame(NSString * _Nullable gameDir,
                          NSDictionary * _Nullable manifest,
                          BOOL pull,
                          void (^ _Nullable completion)(BOOL ok, NSString *summary));

NS_ASSUME_NONNULL_END
