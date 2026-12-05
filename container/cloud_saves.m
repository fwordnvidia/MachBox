#import "cloud_saves.h"
#import "mc_i18n.h"

#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif

NSString *const MCCloudSyncDidUpdateNotification = @"MCCloudSyncDidUpdateNotification";

static NSString *const kMCCloudBookmarkDefaultsKey = @"mc_cloud_save_bookmark_v1";
static NSString *const kMCCloudFolderNameDefaultsKey = @"mc_cloud_save_folder_name_v1";
static NSString *const kMCCloudLastSyncDefaultsKey = @"mc_cloud_save_last_sync_v1";

static NSString *gActiveGameDir = nil;
static NSDictionary *gActiveManifest = nil;
static NSTimeInterval gLastAutoPushTime = 0;

static dispatch_queue_t MCCloudSyncQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.maccontainer.cloudsync", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static NSString *MCCloudContainerHome(void) {
    const char *ov = getenv("MC_CLOUD_HOME_OVERRIDE");
    if (ov && ov[0]) return [NSString stringWithUTF8String:ov];
    return NSHomeDirectory();
}

static NSURL * _Nullable MCCloudOverrideRootURL(void) {
    const char *env = getenv("MC_CLOUD_SAVE_DIR");
    if (!env || !env[0]) return nil;
    NSString *raw = [NSString stringWithUTF8String:env];
    NSString *path = [raw isAbsolutePath] ? raw : [MCCloudContainerHome() stringByAppendingPathComponent:raw];
    return [NSURL fileURLWithPath:path isDirectory:YES];
}

static NSURL * _Nullable MCCloudResolveRootURL(BOOL *outAccessed, NSError **outError) {
    if (outAccessed) *outAccessed = NO;
    NSURL *overrideURL = MCCloudOverrideRootURL();
    if (overrideURL) {
        [NSFileManager.defaultManager createDirectoryAtURL:overrideURL
                               withIntermediateDirectories:YES
                                                attributes:nil
                                                     error:nil];
        return overrideURL;
    }

    NSData *bookmark = [NSUserDefaults.standardUserDefaults dataForKey:kMCCloudBookmarkDefaultsKey];
    if (!bookmark.length) return nil;

    BOOL stale = NO;
    NSError *err = nil;
    NSURL *url = [NSURL URLByResolvingBookmarkData:bookmark
                                           options:0
                                     relativeToURL:nil
                               bookmarkDataIsStale:&stale
                                             error:&err];
    if (!url) {
        if (outError) *outError = err;
        return nil;
    }
    BOOL accessed = [url startAccessingSecurityScopedResource];
    if (outAccessed) *outAccessed = accessed;
    if (stale) {
        NSData *refreshed = [url bookmarkDataWithOptions:0
                           includingResourceValuesForKeys:nil
                                            relativeToURL:nil
                                                    error:nil];
        if (refreshed.length) {
            [NSUserDefaults.standardUserDefaults setObject:refreshed forKey:kMCCloudBookmarkDefaultsKey];
        }
    }
    return url;
}

BOOL MCCloudIsConfigured(void) {
    if (MCCloudOverrideRootURL() != nil) return YES;
    NSData *bookmark = [NSUserDefaults.standardUserDefaults dataForKey:kMCCloudBookmarkDefaultsKey];
    return bookmark.length > 0;
}

NSString * _Nullable MCCloudFolderDisplayName(void) {
    NSURL *overrideURL = MCCloudOverrideRootURL();
    if (overrideURL) return overrideURL.lastPathComponent;
    return [NSUserDefaults.standardUserDefaults stringForKey:kMCCloudFolderNameDefaultsKey];
}

BOOL MCCloudSaveBookmarkFromURL(NSURL *url, NSError **outError) {
    if (!url) return NO;
    BOOL accessed = [url startAccessingSecurityScopedResource];
    NSError *err = nil;
    NSData *bookmark = [url bookmarkDataWithOptions:0
                       includingResourceValuesForKeys:nil
                                        relativeToURL:nil
                                                error:&err];
    if (accessed) [url stopAccessingSecurityScopedResource];
    if (!bookmark.length) {
        if (outError) *outError = err;
        return NO;
    }
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setObject:bookmark forKey:kMCCloudBookmarkDefaultsKey];
    [ud setObject:(url.lastPathComponent ?: @"iCloud Folder") forKey:kMCCloudFolderNameDefaultsKey];
    [ud synchronize];
    return YES;
}

void MCCloudClearBookmark(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud removeObjectForKey:kMCCloudBookmarkDefaultsKey];
    [ud removeObjectForKey:kMCCloudFolderNameDefaultsKey];
    [ud synchronize];
}

static NSString *MCNormalizeRelPath(NSString *p) {
    NSString *s = [p stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([s hasPrefix:@"/"]) s = [s substringFromIndex:1];
    while ([s hasSuffix:@"/"]) s = [s substringToIndex:s.length - 1];
    return s;
}

NSArray<NSString *> *MCCloudResolveSaveRelPaths(NSString *gameDir, NSDictionary *manifest) {
    NSMutableArray<NSString *> *result = [NSMutableArray new];
    NSMutableSet<NSString *> *seen = [NSMutableSet new];

    void (^addPath)(NSString *) = ^(NSString *raw) {
        if (![raw isKindOfClass:NSString.class]) return;
        NSString *norm = MCNormalizeRelPath(raw);
        if (!norm.length || [norm containsString:@".."] || [seen containsObject:norm]) return;
        [seen addObject:norm];
        [result addObject:norm];
    };

    id custom = manifest[@"cloud_save_paths"] ?: manifest[@"save_paths"];
    if ([custom isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)custom) addPath(item);
    } else if ([manifest[@"save_rel"] isKindOfClass:NSString.class]) {
        addPath(manifest[@"save_rel"]);
    }

    if (result.count == 0) {
        addPath(@"Library/Application Support");
        addPath(@"Documents/Saves");
        if (gameDir.length) {
            NSString *gameSaves = [gameDir stringByAppendingPathComponent:@"Saves"];
            BOOL isDir = NO;
            if ([NSFileManager.defaultManager fileExistsAtPath:gameSaves isDirectory:&isDir] && isDir) {
                NSString *home = MCCloudContainerHome();
                if ([gameSaves hasPrefix:home]) {
                    addPath([gameSaves substringFromIndex:home.length]);
                }
            }
        }
    }
    return [result copy];
}

BOOL MCCloudShouldExcludeRelativePath(NSString *relPath) {
    if (!relPath.length) return YES;
    NSArray<NSString *> *parts = [relPath pathComponents];
    static NSSet<NSString *> *excludedDirs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        excludedDirs = [NSSet setWithArray:@[
            @"MacContainer", @"PSOCache", @"ShaderCache", @"Caches", @"Cache",
            @"GPUCache", @"Code Cache", @"Logs", @"SplashScreen"
        ]];
    });
    for (NSString *part in parts) {
        if ([excludedDirs containsObject:part]) return YES;
        if ([part hasPrefix:@".cloudsync_tmp"]) return YES;
    }
    NSString *base = parts.lastObject ?: @"";
    if ([base isEqualToString:@".DS_Store"] || [base hasPrefix:@"._"]) return YES;
    if ([base hasSuffix:@".tmp"] || [base hasSuffix:@".part"] || [base hasSuffix:@".lock"]) return YES;
    if ([base hasSuffix:@".metallib"] || [base hasSuffix:@".metal"]) return YES;
    if ([base hasSuffix:@".icloud"]) return YES;
    return NO;
}

static void MCEnsureUbiquitousDownloaded(NSFileManager *fm, NSURL *fileURL) {
    NSNumber *isUbiq = nil;
    [fileURL getResourceValue:&isUbiq forKey:NSURLIsUbiquitousItemKey error:nil];
    if (!isUbiq.boolValue) return;
    NSString *dlStatus = nil;
    [fileURL getResourceValue:&dlStatus forKey:NSURLUbiquitousItemDownloadingStatusKey error:nil];
    if ([dlStatus isEqualToString:NSURLUbiquitousItemDownloadingStatusCurrent]) return;

    [fm startDownloadingUbiquitousItemAtURL:fileURL error:nil];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:3.0];
    while ([deadline timeIntervalSinceNow] > 0) {
        [NSThread sleepForTimeInterval:0.05];
        dlStatus = nil;
        [fileURL getResourceValue:&dlStatus forKey:NSURLUbiquitousItemDownloadingStatusKey error:nil];
        if ([dlStatus isEqualToString:NSURLUbiquitousItemDownloadingStatusCurrent]) break;
    }
}

static BOOL MCCopyFileAtomic(NSFileManager *fm, NSURL *srcURL, NSURL *dstURL, BOOL useCoordinator, NSError **outError) {
    NSURL *dstParent = [dstURL URLByDeletingLastPathComponent];
    if (![fm createDirectoryAtURL:dstParent withIntermediateDirectories:YES attributes:nil error:outError]) {
        return NO;
    }
    __block BOOL ok = NO;
    __block NSError *opErr = nil;

    void (^performCopy)(NSURL *, NSURL *) = ^(NSURL *s, NSURL *d) {
        NSError *err = nil;
        NSString *tmpName = [NSString stringWithFormat:@".cloudsync_tmp_%@_%@",
                             @(getpid()), NSUUID.UUID.UUIDString];
        NSURL *tmpURL = [[d URLByDeletingLastPathComponent] URLByAppendingPathComponent:tmpName];
        [fm removeItemAtURL:tmpURL error:nil];
        if (![fm copyItemAtURL:s toURL:tmpURL error:&err]) {
            opErr = err;
            return;
        }
        NSDictionary *attrs = [fm attributesOfItemAtPath:s.path error:nil];
        NSDate *mtime = attrs[NSFileModificationDate];
        if (![fm replaceItemAtURL:d
                    withItemAtURL:tmpURL
                   backupItemName:nil
                          options:NSFileManagerItemReplacementUsingNewMetadataOnly
                 resultingItemURL:nil
                            error:&err]) {
            [fm removeItemAtURL:tmpURL error:nil];
            opErr = err;
            return;
        }
        if (mtime) {
            [fm setAttributes:@{NSFileModificationDate: mtime} ofItemAtPath:d.path error:nil];
        }
        ok = YES;
    };

    if (useCoordinator) {
        NSFileCoordinator *coord = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
        NSError *coordErr = nil;
        [coord coordinateReadingItemAtURL:srcURL
                                  options:NSFileCoordinatorReadingWithoutChanges
                         writingItemAtURL:dstURL
                                  options:NSFileCoordinatorWritingForReplacing
                                    error:&coordErr
                               byAccessor:^(NSURL *newReadingURL, NSURL *newWritingURL) {
            performCopy(newReadingURL, newWritingURL);
        }];
        if (coordErr && !opErr) opErr = coordErr;
    } else {
        performCopy(srcURL, dstURL);
    }

    if (!ok && outError) *outError = opErr;
    return ok;
}

BOOL MCCloudSyncDirectoryPair(NSString *localDir,
                              NSString *remoteDir,
                              BOOL pull,
                              BOOL useCoordinator,
                              MCCloudSyncStats *outStats,
                              NSError **outError) {
    __block MCCloudSyncStats stats = {0};
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *srcRoot = pull ? remoteDir : localDir;
    NSString *dstRoot = pull ? localDir : remoteDir;

    BOOL srcIsDir = NO;
    if (![fm fileExistsAtPath:srcRoot isDirectory:&srcIsDir] || !srcIsDir) {
        if (outStats) *outStats = stats;
        return YES;  // Nothing to sync yet.
    }
    if (![fm createDirectoryAtPath:dstRoot withIntermediateDirectories:YES attributes:nil error:outError]) {
        if (outStats) *outStats = stats;
        return NO;
    }

    NSURL *srcRootURL = [NSURL fileURLWithPath:srcRoot isDirectory:YES];
    NSURL *dstRootURL = [NSURL fileURLWithPath:dstRoot isDirectory:YES];
    NSArray<NSURLResourceKey> *keys = @[
        NSURLIsDirectoryKey,
        NSURLIsSymbolicLinkKey,
        NSURLContentModificationDateKey,
        NSURLNameKey
    ];
    NSDirectoryEnumerator<NSURL *> *en = [fm enumeratorAtURL:srcRootURL
                                  includingPropertiesForKeys:keys
                                                     options:0
                                                errorHandler:^BOOL(NSURL *u, NSError *e) {
        (void)u; (void)e;
        stats.errorCount++;
        return YES;
    }];

    NSString *srcPrefix = srcRoot.stringByStandardizingPath;
    if (![srcPrefix hasSuffix:@"/"]) srcPrefix = [srcPrefix stringByAppendingString:@"/"];

    NSError *lastErr = nil;
    for (NSURL *itemURL in en) {
        NSNumber *isSym = nil;
        [itemURL getResourceValue:&isSym forKey:NSURLIsSymbolicLinkKey error:nil];
        if (isSym.boolValue) {
            [en skipDescendants];
            continue;
        }
        NSString *stdPath = itemURL.path.stringByStandardizingPath;
        if (![stdPath hasPrefix:srcPrefix]) continue;
        NSString *relPath = [stdPath substringFromIndex:srcPrefix.length];
        if (MCCloudShouldExcludeRelativePath(relPath)) {
            NSNumber *isDir = nil;
            [itemURL getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];
            if (isDir.boolValue) [en skipDescendants];
            continue;
        }

        NSNumber *isDir = nil;
        [itemURL getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];
        if (isDir.boolValue) continue;

        stats.scannedFiles++;
        if (pull) MCEnsureUbiquitousDownloaded(fm, itemURL);

        NSURL *dstURL = [dstRootURL URLByAppendingPathComponent:relPath isDirectory:NO];
        NSDate *srcDate = nil;
        [itemURL getResourceValue:&srcDate forKey:NSURLContentModificationDateKey error:nil];
        if (!srcDate) {
            NSDictionary *a = [fm attributesOfItemAtPath:itemURL.path error:nil];
            srcDate = a[NSFileModificationDate];
        }

        BOOL shouldCopy = ![fm fileExistsAtPath:dstURL.path];
        if (!shouldCopy) {
            NSDictionary *dstAttrs = [fm attributesOfItemAtPath:dstURL.path error:nil];
            NSDate *dstDate = dstAttrs[NSFileModificationDate];
            if (!dstDate || (srcDate && [srcDate timeIntervalSinceDate:dstDate] > 2.0)) {
                shouldCopy = YES;
            }
        }

        if (!shouldCopy) {
            stats.skippedFiles++;
            continue;
        }

        NSError *copyErr = nil;
        if (MCCopyFileAtomic(fm, itemURL, dstURL, useCoordinator, &copyErr)) {
            stats.copiedFiles++;
        } else {
            stats.errorCount++;
            if (copyErr) lastErr = copyErr;
        }
    }

    if (outStats) *outStats = stats;
    if (lastErr && outError) *outError = lastErr;
    return stats.errorCount == 0;
}

void MCCloudRegisterActiveGame(NSString *gameDir, NSDictionary *manifest) {
    dispatch_async(MCCloudSyncQueue(), ^{
        gActiveGameDir = [gameDir copy];
        gActiveManifest = [manifest copy];
    });
}

static MCCloudSyncStats MCCloudSyncGameSyncInternal(NSString *gameDir, NSDictionary *manifest, BOOL pull, NSError **outError) {
    MCCloudSyncStats total = {0};
    BOOL accessed = NO;
    NSError *err = nil;
    NSURL *cloudRoot = MCCloudResolveRootURL(&accessed, &err);
    if (!cloudRoot) {
        if (outError) *outError = err;
        return total;
    }

    NSString *gameId = [manifest[@"id"] isKindOfClass:NSString.class] && [manifest[@"id"] length]
        ? manifest[@"id"] : @"default";
    NSURL *gameCloudRoot = [cloudRoot URLByAppendingPathComponent:gameId isDirectory:YES];
    NSString *home = MCCloudContainerHome();
    NSArray<NSString *> *relPaths = MCCloudResolveSaveRelPaths(gameDir, manifest);
    BOOL useCoord = (MCCloudOverrideRootURL() == nil);

    NSError *firstErr = nil;
    for (NSString *rel in relPaths) {
        NSString *localDir = [home stringByAppendingPathComponent:rel];
        NSString *remoteDir = [gameCloudRoot.path stringByAppendingPathComponent:rel];
        MCCloudSyncStats part = {0};
        NSError *partErr = nil;
        MCCloudSyncDirectoryPair(localDir, remoteDir, pull, useCoord, &part, &partErr);
        total.scannedFiles += part.scannedFiles;
        total.copiedFiles += part.copiedFiles;
        total.skippedFiles += part.skippedFiles;
        total.errorCount += part.errorCount;
        if (partErr && !firstErr) firstErr = partErr;
    }

    if (accessed) [cloudRoot stopAccessingSecurityScopedResource];
    if (firstErr && outError) *outError = firstErr;

    NSString *stamp = [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                     dateStyle:NSDateFormatterNoStyle
                                                     timeStyle:NSDateFormatterMediumStyle];
    NSString *summary = [NSString stringWithFormat:MCLoc(@"%@ %@: %lu/%lu 个文件 (跳过 %lu, 错误 %lu)",
                                                         @"%@ %@: %lu/%lu files (skipped %lu, errors %lu)"),
                         pull ? MCLoc(@"拉取", @"Pull") : MCLoc(@"上传", @"Push"),
                         stamp,
                         (unsigned long)total.copiedFiles,
                         (unsigned long)total.scannedFiles,
                         (unsigned long)total.skippedFiles,
                         (unsigned long)total.errorCount];
    [NSUserDefaults.standardUserDefaults setObject:summary forKey:kMCCloudLastSyncDefaultsKey];
    NSLog(@"MCCloudSync %s game=%@ scanned=%lu copied=%lu skipped=%lu err=%lu",
          pull ? "PULL" : "PUSH",
          gameId,
          (unsigned long)total.scannedFiles,
          (unsigned long)total.copiedFiles,
          (unsigned long)total.skippedFiles,
          (unsigned long)total.errorCount);
    return total;
}

void MCCloudSyncGame(NSString *gameDir,
                     NSDictionary *manifest,
                     BOOL pull,
                     void (^completion)(BOOL ok, MCCloudSyncStats stats, NSString *summary)) {
    NSString *gDir = [gameDir copy];
    NSDictionary *man = [manifest copy];
    dispatch_async(MCCloudSyncQueue(), ^{
        NSError *err = nil;
        MCCloudSyncStats stats = MCCloudSyncGameSyncInternal(gDir, man, pull, &err);
        BOOL ok = (err == nil && stats.errorCount == 0);
        NSString *summary = [NSUserDefaults.standardUserDefaults stringForKey:kMCCloudLastSyncDefaultsKey]
            ?: (ok ? MCLoc(@"同步完成", @"Sync completed") : (err.localizedDescription ?: MCLoc(@"同步失败", @"Sync failed")));
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:MCCloudSyncDidUpdateNotification object:nil];
            if (completion) completion(ok, stats, summary);
        });
    });
}

void MCCloudTriggerActiveGamePushIfNeeded(const char *reason) {
    if (!MCCloudIsConfigured()) return;
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    if ((now - gLastAutoPushTime) < 10.0) return;
    gLastAutoPushTime = now;

#if TARGET_OS_IPHONE
    __block UIBackgroundTaskIdentifier bgTask = UIBackgroundTaskInvalid;
    UIApplication *app = UIApplication.sharedApplication;
    if (app) {
        bgTask = [app beginBackgroundTaskWithName:@"MCCloudSavePush" expirationHandler:^{
            if (bgTask != UIBackgroundTaskInvalid) {
                [app endBackgroundTask:bgTask];
                bgTask = UIBackgroundTaskInvalid;
            }
        }];
    }
#endif

    dispatch_async(MCCloudSyncQueue(), ^{
        NSString *gameDir = gActiveGameDir;
        NSDictionary *manifest = gActiveManifest;
        if (gameDir.length || manifest.count) {
            NSLog(@"MCCloudSync auto-push reason=%s", reason ?: "unknown");
            MCCloudSyncGameSyncInternal(gameDir, manifest, NO, nil);
        }
#if TARGET_OS_IPHONE
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:MCCloudSyncDidUpdateNotification object:nil];
            if (bgTask != UIBackgroundTaskInvalid && app) {
                [app endBackgroundTask:bgTask];
                bgTask = UIBackgroundTaskInvalid;
            }
        });
#endif
    });
}

NSString *MCCloudStatusSummary(void) {
    if (!MCCloudIsConfigured()) return MCLoc(@"未设置同步文件夹", @"No sync folder set");
    NSString *name = MCCloudFolderDisplayName() ?: @"iCloud Drive";
    NSString *last = [NSUserDefaults.standardUserDefaults stringForKey:kMCCloudLastSyncDefaultsKey];
    return last.length
        ? [NSString stringWithFormat:@"%@ · %@", name, last]
        : [NSString stringWithFormat:MCLoc(@"已绑定: %@", @"Linked: %@"), name];
}
