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

NS_ASSUME_NONNULL_END
