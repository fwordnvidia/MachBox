#import "cloud_saves.h"
#import "steam_cloud_manager.h"
#import "mc_i18n.h"
#include "include/machbox_core.h"

#import <CommonCrypto/CommonDigest.h>
#import <unistd.h>
#import <utime.h>
#import <zlib.h>

#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif

NSString *const MCCloudSyncDidUpdateNotification = @"MCCloudSyncDidUpdateNotification";

static NSString *const kMCCloudBookmarkDefaultsKey = @"mc_cloud_save_bookmark_v1";
static NSString *const kMCCloudFolderNameDefaultsKey = @"mc_cloud_save_folder_name_v1";
static NSString *const kMCCloudLastSyncDefaultsKey = @"mc_cloud_save_last_sync_v1";

static NSString *const kMCSaveActiveSessionDefaultsKey = @"mc_save_active_session_v1";
static NSString *const kMCSaveCrashMapDefaultsKey = @"mc_save_crash_map_v1";
static NSString *const kMCSaveChannelDefaultsKey = @"mc_save_sync_channel_v1";
static NSString *const kMCSaveWebDAVDefaultsKey = @"mc_save_webdav_cfg_v1";
static NSString *const kMCSaveLastHashMapDefaultsKey = @"mc_save_last_hash_map_v1";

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

static NSError *MCCloudMakeError(NSInteger code, NSString *msg) {
    return [NSError errorWithDomain:@"MCCloudSaves"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: msg ?: @"Save error"}];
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
    } else if ([manifest[@"ios_rel_path"] isKindOfClass:NSString.class]) {
        addPath(manifest[@"ios_rel_path"]);
    }

    if (result.count == 0) {
        addPath(@"Library/Application Support");
        addPath(@"Documents/Saves");
        if (gameDir.length) {
            NSString *homeStd = [MCCloudContainerHome() stringByStandardizingPath];
            if ([homeStd hasPrefix:@"/private/"]) homeStd = [homeStd substringFromIndex:8];
            for (NSString *sub in @[@"Saves", @"user/savedata", @"savedata"]) {
                NSString *gameSaves = [[gameDir stringByAppendingPathComponent:sub] stringByStandardizingPath];
                if ([gameSaves hasPrefix:@"/private/"]) gameSaves = [gameSaves substringFromIndex:8];
                BOOL isDir = NO;
                if ([NSFileManager.defaultManager fileExistsAtPath:gameSaves isDirectory:&isDir] && isDir) {
                    if ([gameSaves hasPrefix:homeStd]) {
                        addPath([gameSaves substringFromIndex:homeStd.length]);
                    } else {
                        NSRange docRange = [gameSaves rangeOfString:@"/Documents/"];
                        if (docRange.location != NSNotFound) {
                            addPath([gameSaves substringFromIndex:docRange.location + 1]);
                        }
                    }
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
            @"GPUCache", @"Code Cache", @"Logs", @"SplashScreen", @"MachBox_SaveVault"
        ]];
    });
    for (NSString *part in parts) {
        if ([excludedDirs containsObject:part]) return YES;
        if ([part hasPrefix:@".cloudsync_tmp"] || [part isEqualToString:@".."]) return YES;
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
        return YES;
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

#pragma mark - PKZIP Save Helpers

static uint16_t MCReadU16LE(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t MCReadU32LE(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void MCWriteU16LE(NSMutableData *buf, uint16_t v) {
    uint8_t b[2] = {(uint8_t)(v & 0xff), (uint8_t)((v >> 8) & 0xff)};
    [buf appendBytes:b length:2];
}

static void MCWriteU32LE(NSMutableData *buf, uint32_t v) {
    uint8_t b[4] = {
        (uint8_t)(v & 0xff),
        (uint8_t)((v >> 8) & 0xff),
        (uint8_t)((v >> 16) & 0xff),
        (uint8_t)((v >> 24) & 0xff),
    };
    [buf appendBytes:b length:4];
}

static void MCTimeToDos(time_t t, uint16_t *outTime, uint16_t *outDate) {
    struct tm tmv = {0};
    localtime_r(&t, &tmv);
    int year = tmv.tm_year + 1900;
    if (year < 1980) year = 1980;
    if (year > 2107) year = 2107;
    uint16_t dTime = (uint16_t)(((tmv.tm_hour & 0x1f) << 11) |
                                ((tmv.tm_min & 0x3f) << 5) |
                                ((tmv.tm_sec / 2) & 0x1f));
    uint16_t dDate = (uint16_t)((((year - 1980) & 0x7f) << 9) |
                                (((tmv.tm_mon + 1) & 0x0f) << 5) |
                                (tmv.tm_mday & 0x1f));
    if (outTime) *outTime = dTime;
    if (outDate) *outDate = dDate;
}

static NSData * _Nullable MCDeflateRawData(NSData *rawData, NSError **outError) {
    z_stream zs;
    memset(&zs, 0, sizeof(zs));
    if (deflateInit2(&zs, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY) != Z_OK) {
        if (outError) *outError = MCCloudMakeError(10, @"deflateInit2 failed");
        return nil;
    }
    zs.next_in = (Bytef *)rawData.bytes;
    zs.avail_in = (uInt)rawData.length;

    NSMutableData *out = [NSMutableData dataWithCapacity:(rawData.length / 2 + 128)];
    uint8_t chunk[32768];
    int rc = Z_OK;
    do {
        zs.next_out = chunk;
        zs.avail_out = sizeof(chunk);
        rc = deflate(&zs, Z_FINISH);
        size_t have = sizeof(chunk) - zs.avail_out;
        if (have > 0) [out appendBytes:chunk length:have];
    } while (rc == Z_OK);
    deflateEnd(&zs);
    if (rc != Z_STREAM_END) {
        if (outError) *outError = MCCloudMakeError(11, @"deflate failed");
        return nil;
    }
    return out;
}

static NSData * _Nullable MCInflateRawData(const uint8_t *bytes, uint32_t compSize, uint32_t uncompSize, NSError **outError) {
    z_stream zs;
    memset(&zs, 0, sizeof(zs));
    if (inflateInit2(&zs, -MAX_WBITS) != Z_OK) {
        if (outError) *outError = MCCloudMakeError(12, @"inflateInit2 failed");
        return nil;
    }
    zs.next_in = (Bytef *)bytes;
    zs.avail_in = compSize;
    NSMutableData *out = [NSMutableData dataWithCapacity:uncompSize > 0 ? uncompSize : 4096];
    uint8_t chunk[32768];
    int rc = Z_OK;
    do {
        zs.next_out = chunk;
        zs.avail_out = sizeof(chunk);
        rc = inflate(&zs, Z_NO_FLUSH);
        if (rc == Z_STREAM_ERROR || rc == Z_DATA_ERROR || rc == Z_MEM_ERROR || rc == Z_NEED_DICT) {
            inflateEnd(&zs);
            if (outError) *outError = MCCloudMakeError(13, @"ZIP inflate corrupted data");
            return nil;
        }
        size_t have = sizeof(chunk) - zs.avail_out;
        if (have > 0) [out appendBytes:chunk length:have];
    } while (rc != Z_STREAM_END && zs.avail_in > 0);
    // Drain any buffered output
    while (rc != Z_STREAM_END) {
        zs.next_out = chunk;
        zs.avail_out = sizeof(chunk);
        rc = inflate(&zs, Z_FINISH);
        size_t have = sizeof(chunk) - zs.avail_out;
        if (have > 0) [out appendBytes:chunk length:have];
        if (rc == Z_STREAM_END || rc == Z_BUF_ERROR) break;
        if (rc != Z_OK) {
            inflateEnd(&zs);
            if (outError) *outError = MCCloudMakeError(14, @"ZIP inflate truncated");
            return nil;
        }
    }
    inflateEnd(&zs);
    return out;
}

BOOL MCCloudCreateZip(NSString *sourceDir,
                      NSString *zipPath,
                      NSString * _Nullable baseRelPrefix,
                      NSError **outError) {
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:sourceDir isDirectory:&isDir] || !isDir) {
        if (outError) *outError = MCCloudMakeError(20, @"Source directory does not exist");
        return NO;
    }

    NSString *parent = [zipPath stringByDeletingLastPathComponent];
    [fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:nil];

    NSString *srcPrefix = sourceDir.stringByStandardizingPath;
    if (![srcPrefix hasSuffix:@"/"]) srcPrefix = [srcPrefix stringByAppendingString:@"/"];
    NSString *cleanBase = MCNormalizeRelPath(baseRelPrefix ?: @"");

    NSMutableArray<NSString *> *relFiles = [NSMutableArray new];
    NSDirectoryEnumerator<NSURL *> *en = [fm enumeratorAtURL:[NSURL fileURLWithPath:sourceDir isDirectory:YES]
                                  includingPropertiesForKeys:@[NSURLIsDirectoryKey, NSURLIsSymbolicLinkKey]
                                                     options:0
                                                errorHandler:nil];
    for (NSURL *u in en) {
        NSNumber *isSym = nil;
        [u getResourceValue:&isSym forKey:NSURLIsSymbolicLinkKey error:nil];
        if (isSym.boolValue) {
            [en skipDescendants];
            continue;
        }
        NSString *std = u.path.stringByStandardizingPath;
        if (![std hasPrefix:srcPrefix]) continue;
        NSString *rel = [std substringFromIndex:srcPrefix.length];
        if (MCCloudShouldExcludeRelativePath(rel)) {
            NSNumber *d = nil;
            [u getResourceValue:&d forKey:NSURLIsDirectoryKey error:nil];
            if (d.boolValue) [en skipDescendants];
            continue;
        }
        NSNumber *d = nil;
        [u getResourceValue:&d forKey:NSURLIsDirectoryKey error:nil];
        if (d.boolValue) continue;
        [relFiles addObject:rel];
    }
    [relFiles sortUsingSelector:@selector(compare:)];

    NSMutableData *zipData = [NSMutableData new];
    NSMutableData *cdData = [NSMutableData new];
    uint16_t entryCount = 0;

    for (NSString *rel in relFiles) {
        NSString *fullPath = [sourceDir stringByAppendingPathComponent:rel];
        NSData *raw = [NSData dataWithContentsOfFile:fullPath];
        if (!raw) continue;

        NSString *arcName = cleanBase.length ? [cleanBase stringByAppendingPathComponent:rel] : rel;
        arcName = [arcName stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
        NSData *nameData = [arcName dataUsingEncoding:NSUTF8StringEncoding];
        if (!nameData.length || nameData.length > 65535) continue;

        NSDictionary *attrs = [fm attributesOfItemAtPath:fullPath error:nil];
        NSDate *mtime = attrs[NSFileModificationDate] ?: [NSDate date];
        uint16_t dosTime = 0, dosDate = 0;
        MCTimeToDos((time_t)[mtime timeIntervalSince1970], &dosTime, &dosDate);

        uint32_t crc = (uint32_t)crc32(0L, raw.bytes, (uInt)raw.length);
        uint16_t method = Z_DEFLATED;
        NSData *payload = MCDeflateRawData(raw, outError);
        if (!payload || payload.length >= raw.length) {
            method = 0;  // STORE if raw is small or incompressible
            payload = raw;
        }

        uint32_t localOffset = (uint32_t)zipData.length;
        // Local File Header
        MCWriteU32LE(zipData, 0x04034b50);
        MCWriteU16LE(zipData, 20);
        MCWriteU16LE(zipData, 0x0800);  // UTF-8 filename flag
        MCWriteU16LE(zipData, method);
        MCWriteU16LE(zipData, dosTime);
        MCWriteU16LE(zipData, dosDate);
        MCWriteU32LE(zipData, crc);
        MCWriteU32LE(zipData, (uint32_t)payload.length);
        MCWriteU32LE(zipData, (uint32_t)raw.length);
        MCWriteU16LE(zipData, (uint16_t)nameData.length);
        MCWriteU16LE(zipData, 0);
        [zipData appendData:nameData];
        [zipData appendData:payload];

        // Central Directory Header
        MCWriteU32LE(cdData, 0x02014b50);
        MCWriteU16LE(cdData, 20);
        MCWriteU16LE(cdData, 20);
        MCWriteU16LE(cdData, 0x0800);
        MCWriteU16LE(cdData, method);
        MCWriteU16LE(cdData, dosTime);
        MCWriteU16LE(cdData, dosDate);
        MCWriteU32LE(cdData, crc);
        MCWriteU32LE(cdData, (uint32_t)payload.length);
        MCWriteU32LE(cdData, (uint32_t)raw.length);
        MCWriteU16LE(cdData, (uint16_t)nameData.length);
        MCWriteU16LE(cdData, 0);
        MCWriteU16LE(cdData, 0);
        MCWriteU16LE(cdData, 0);
        MCWriteU16LE(cdData, 0);
        MCWriteU32LE(cdData, (0644 << 16));
        MCWriteU32LE(cdData, localOffset);
        [cdData appendData:nameData];

        entryCount++;
    }

    uint32_t cdOffset = (uint32_t)zipData.length;
    [zipData appendData:cdData];
    // End of Central Directory
    MCWriteU32LE(zipData, 0x06054b50);
    MCWriteU16LE(zipData, 0);
    MCWriteU16LE(zipData, 0);
    MCWriteU16LE(zipData, entryCount);
    MCWriteU16LE(zipData, entryCount);
    MCWriteU32LE(zipData, (uint32_t)cdData.length);
    MCWriteU32LE(zipData, cdOffset);
    MCWriteU16LE(zipData, 0);

    NSString *tmpPath = [zipPath stringByAppendingString:@".tmp"];
    if (![zipData writeToFile:tmpPath options:NSDataWritingAtomic error:outError]) {
        return NO;
    }
    if (![fm replaceItemAtURL:[NSURL fileURLWithPath:zipPath]
                withItemAtURL:[NSURL fileURLWithPath:tmpPath]
               backupItemName:nil
                      options:NSFileManagerItemReplacementUsingNewMetadataOnly
             resultingItemURL:nil
                        error:outError]) {
        [fm removeItemAtPath:tmpPath error:nil];
        return NO;
    }
    return YES;
}

BOOL MCCloudExtractZip(NSString *zipPath, NSString *destDir, NSError **outError) {
    NSData *blob = [NSData dataWithContentsOfFile:zipPath options:NSDataReadingMappedIfSafe error:outError];
    if (!blob || blob.length < 22) {
        if (outError && !*outError) *outError = MCCloudMakeError(30, @"Invalid ZIP archive");
        return NO;
    }
    const uint8_t *bytes = (const uint8_t *)blob.bytes;
    NSUInteger len = blob.length;

    NSInteger eocdOff = -1;
    NSUInteger minSearch = (len > 65557) ? (len - 65557) : 0;
    for (NSInteger pos = (NSInteger)len - 22; pos >= (NSInteger)minSearch; pos--) {
        if (bytes[pos] == 0x50 && bytes[pos + 1] == 0x4b && bytes[pos + 2] == 0x05 && bytes[pos + 3] == 0x06) {
            eocdOff = pos;
            break;
        }
    }
    if (eocdOff < 0) {
        if (outError) *outError = MCCloudMakeError(31, @"Missing ZIP EOCD");
        return NO;
    }

    uint16_t entriesTotal = MCReadU16LE(bytes + eocdOff + 10);
    uint32_t cdSize = MCReadU32LE(bytes + eocdOff + 12);
    uint32_t cdOffset = MCReadU32LE(bytes + eocdOff + 16);
    if ((NSUInteger)cdOffset + (NSUInteger)cdSize > len) {
        if (outError) *outError = MCCloudMakeError(32, @"ZIP central directory out of range");
        return NO;
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm createDirectoryAtPath:destDir withIntermediateDirectories:YES attributes:nil error:outError]) {
        return NO;
    }

    NSUInteger ptr = cdOffset;
    for (uint16_t i = 0; i < entriesTotal; i++) {
        if (ptr + 46 > len || MCReadU32LE(bytes + ptr) != 0x02014b50) {
            if (outError) *outError = MCCloudMakeError(33, @"Invalid ZIP central directory entry");
            return NO;
        }
        uint16_t method = MCReadU16LE(bytes + ptr + 10);
        uint16_t dosTime = MCReadU16LE(bytes + ptr + 12);
        uint16_t dosDate = MCReadU16LE(bytes + ptr + 14);
        uint32_t expectedCrc = MCReadU32LE(bytes + ptr + 16);
        uint32_t compSize = MCReadU32LE(bytes + ptr + 20);
        uint32_t uncompSize = MCReadU32LE(bytes + ptr + 24);
        uint16_t nameLen = MCReadU16LE(bytes + ptr + 28);
        uint16_t extraLen = MCReadU16LE(bytes + ptr + 30);
        uint16_t commentLen = MCReadU16LE(bytes + ptr + 32);
        uint32_t localOffset = MCReadU32LE(bytes + ptr + 42);
        if (ptr + 46 + nameLen + extraLen + commentLen > len) {
            if (outError) *outError = MCCloudMakeError(34, @"Truncated ZIP entry metadata");
            return NO;
        }

        NSString *name = [[NSString alloc] initWithBytes:(bytes + ptr + 46)
                                                  length:nameLen
                                                encoding:NSUTF8StringEncoding]
            ?: [[NSString alloc] initWithBytes:(bytes + ptr + 46) length:nameLen encoding:NSISOLatin1StringEncoding];
        ptr += 46 + nameLen + extraLen + commentLen;

        if (!name.length || [name hasSuffix:@"/"]) continue;
        NSString *normRel = MCNormalizeRelPath([name stringByReplacingOccurrencesOfString:@"\\" withString:@"/"]);
        if (!normRel.length || [normRel isAbsolutePath] || [normRel containsString:@".."] || MCCloudShouldExcludeRelativePath(normRel)) {
            continue;
        }

        if (localOffset + 30 > len || MCReadU32LE(bytes + localOffset) != 0x04034b50) {
            if (outError) *outError = MCCloudMakeError(35, @"Invalid ZIP local header");
            return NO;
        }
        uint16_t lNameLen = MCReadU16LE(bytes + localOffset + 26);
        uint16_t lExtraLen = MCReadU16LE(bytes + localOffset + 28);
        NSUInteger dataStart = localOffset + 30 + lNameLen + lExtraLen;
        if (dataStart + compSize > len) {
            if (outError) *outError = MCCloudMakeError(36, @"Truncated ZIP compressed data");
            return NO;
        }

        NSData *outData = nil;
        if (method == 0) {
            outData = [NSData dataWithBytes:(bytes + dataStart) length:compSize];
        } else if (method == Z_DEFLATED) {
            outData = MCInflateRawData(bytes + dataStart, compSize, uncompSize, outError);
            if (!outData) return NO;
        } else {
            if (outError) *outError = MCCloudMakeError(37, @"Unsupported ZIP compression method");
            return NO;
        }

        uint32_t gotCrc = (uint32_t)crc32(0L, outData.bytes, (uInt)outData.length);
        if (gotCrc != expectedCrc) {
            if (outError) *outError = MCCloudMakeError(38, [NSString stringWithFormat:@"CRC mismatch on %@", normRel]);
            return NO;
        }

        NSString *target = [destDir stringByAppendingPathComponent:normRel];
        [fm createDirectoryAtPath:target.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        if (![outData writeToFile:target options:NSDataWritingAtomic error:outError]) {
            return NO;
        }

        struct tm tmv = {0};
        tmv.tm_year = ((dosDate >> 9) & 0x7f) + 80;
        tmv.tm_mon = ((dosDate >> 5) & 0x0f) - 1;
        tmv.tm_mday = (dosDate & 0x1f) ?: 1;
        tmv.tm_hour = (dosTime >> 11) & 0x1f;
        tmv.tm_min = (dosTime >> 5) & 0x3f;
        tmv.tm_sec = (dosTime & 0x1f) * 2;
        tmv.tm_isdst = -1;
        time_t mt = mktime(&tmv);
        if (mt > 0) {
            struct utimbuf tb = {.actime = mt, .modtime = mt};
            utime(target.fileSystemRepresentation, &tb);
        }
    }
    return YES;
}

#pragma mark - Crash & Clean-Exit Guard

NSString *MCSaveGameSafeId(NSString * _Nullable gameId) {
    NSString *raw = [gameId stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!raw.length) return @"default";
    NSMutableString *out = [NSMutableString new];
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar c = [raw characterAtIndex:i];
        BOOL ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.';
        [out appendFormat:@"%c", ok ? (char)c : '_'];
    }
    return out.length ? [out copy] : @"default";
}

void MCSaveDetectUncleanPreviousSessionOnBoot(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSDictionary *active = [ud dictionaryForKey:kMCSaveActiveSessionDefaultsKey];
    if (![active isKindOfClass:NSDictionary.class] || !active.count) return;
    NSInteger oldPid = [active[@"pid"] integerValue];
    NSString *gid = active[@"game_id"];
    if (oldPid != (NSInteger)getpid() && [gid isKindOfClass:NSString.class] && gid.length) {
        NSMutableDictionary *map = [[ud dictionaryForKey:kMCSaveCrashMapDefaultsKey] mutableCopy] ?: [NSMutableDictionary new];
        map[MCSaveGameSafeId(gid)] = @YES;
        [ud setObject:map forKey:kMCSaveCrashMapDefaultsKey];
        [ud removeObjectForKey:kMCSaveActiveSessionDefaultsKey];
        [ud synchronize];
        NSLog(@"MCSaveVault crash guard flagged unclean previous exit for game=%@ (old pid=%ld)", gid, (long)oldPid);
    }
}

void MCSaveMarkGameSessionStarted(NSString * _Nullable gameId) {
    NSString *sid = MCSaveGameSafeId(gameId);
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setObject:@{
        @"game_id": sid,
        @"pid": @(getpid()),
        @"started_at": @((NSInteger)NSDate.date.timeIntervalSince1970)
    } forKey:kMCSaveActiveSessionDefaultsKey];
    [ud synchronize];
}

void MCSaveMarkGameSessionCleanExit(NSString * _Nullable gameId) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *resolvedId = gameId;
    if (!resolvedId.length) {
        NSDictionary *active = [ud dictionaryForKey:kMCSaveActiveSessionDefaultsKey];
        if ([active[@"game_id"] isKindOfClass:NSString.class]) {
            resolvedId = active[@"game_id"];
        }
    }
    NSString *sid = MCSaveGameSafeId(resolvedId);
    [ud removeObjectForKey:kMCSaveActiveSessionDefaultsKey];
    NSMutableDictionary *map = [[ud dictionaryForKey:kMCSaveCrashMapDefaultsKey] mutableCopy] ?: [NSMutableDictionary new];
    map[sid] = @NO;
    [ud setObject:map forKey:kMCSaveCrashMapDefaultsKey];
    [ud synchronize];
}

BOOL MCSaveLastSessionWasClean(NSString * _Nullable gameId) {
    NSString *sid = MCSaveGameSafeId(gameId);
    NSDictionary *map = [NSUserDefaults.standardUserDefaults dictionaryForKey:kMCSaveCrashMapDefaultsKey];
    return ![map[sid] boolValue];
}

void MCSaveClearCrashGuard(NSString * _Nullable gameId) {
    NSString *sid = MCSaveGameSafeId(gameId);
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *map = [[ud dictionaryForKey:kMCSaveCrashMapDefaultsKey] mutableCopy] ?: [NSMutableDictionary new];
    map[sid] = @NO;
    [ud setObject:map forKey:kMCSaveCrashMapDefaultsKey];
    [ud synchronize];
}

#pragma mark - Local Time Machine Save Vault & One-Click Rollback

NSString *MCSaveVaultRootPath(void) {
    const char *ov = getenv("MACHBOX_IOS_SAVE_VAULT_DIR");
    if (ov && ov[0]) return [NSString stringWithUTF8String:ov];
    return [MCCloudContainerHome() stringByAppendingPathComponent:@"Documents/MachBox_SaveVault"];
}

static NSString *MCSaveGameVaultDir(NSString *gameId) {
    return [MCSaveVaultRootPath() stringByAppendingPathComponent:MCSaveGameSafeId(gameId)];
}

static NSString *MCSaveVaultIndexPath(NSString *gameId) {
    return [MCSaveGameVaultDir(gameId) stringByAppendingPathComponent:@"vault_index.json"];
}

static NSString *MCSHA256HexForData(NSData *data) {
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return [hex copy];
}

static NSArray<NSDictionary *> *MCSaveCollectFileEntries(NSString *home, NSArray<NSString *> *relPaths, unsigned long long *outTotalBytes, NSString **outTreeHash) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray new];
    unsigned long long totalBytes = 0;

    for (NSString *relRoot in relPaths) {
        NSString *dirPath = [home stringByAppendingPathComponent:relRoot];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:dirPath isDirectory:&isDir] || !isDir) continue;

        NSURL *rootURL = [NSURL fileURLWithPath:dirPath isDirectory:YES];
        NSString *prefix = dirPath.stringByStandardizingPath;
        if (![prefix hasSuffix:@"/"]) prefix = [prefix stringByAppendingString:@"/"];

        NSDirectoryEnumerator<NSURL *> *en = [fm enumeratorAtURL:rootURL
                                      includingPropertiesForKeys:@[NSURLIsDirectoryKey, NSURLIsSymbolicLinkKey]
                                                         options:0
                                                    errorHandler:nil];
        for (NSURL *u in en) {
            NSNumber *isSym = nil;
            [u getResourceValue:&isSym forKey:NSURLIsSymbolicLinkKey error:nil];
            if (isSym.boolValue) {
                [en skipDescendants];
                continue;
            }
            NSString *std = u.path.stringByStandardizingPath;
            if (![std hasPrefix:prefix]) continue;
            NSString *subRel = [std substringFromIndex:prefix.length];
            NSString *homeRel = [relRoot stringByAppendingPathComponent:subRel];
            if (MCCloudShouldExcludeRelativePath(subRel) || MCCloudShouldExcludeRelativePath(homeRel)) {
                NSNumber *d = nil;
                [u getResourceValue:&d forKey:NSURLIsDirectoryKey error:nil];
                if (d.boolValue) [en skipDescendants];
                continue;
            }
            NSNumber *d = nil;
            [u getResourceValue:&d forKey:NSURLIsDirectoryKey error:nil];
            if (d.boolValue) continue;

            NSData *data = [NSData dataWithContentsOfFile:u.path];
            if (!data) continue;
            NSDictionary *attrs = [fm attributesOfItemAtPath:u.path error:nil];
            unsigned long long sz = [attrs[NSFileSize] unsignedLongLongValue];
            totalBytes += sz;
            [entries addObject:@{
                @"home_rel": homeRel,
                @"sub_rel": subRel,
                @"rel_root": relRoot,
                @"full_path": u.path,
                @"size": @(sz),
                @"sha256": MCSHA256HexForData(data),
            }];
        }
    }

    [entries sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"home_rel"] compare:b[@"home_rel"]];
    }];

    if (outTotalBytes) *outTotalBytes = totalBytes;
    if (outTreeHash) {
        if (!entries.count) {
            *outTreeHash = @"";
        } else {
            NSMutableString *acc = [NSMutableString new];
            for (NSDictionary *e in entries) {
                [acc appendFormat:@"%@|%@|%@\n", e[@"home_rel"], e[@"size"], e[@"sha256"]];
            }
            *outTreeHash = MCSHA256HexForData([acc dataUsingEncoding:NSUTF8StringEncoding]);
        }
    }
    return entries;
}

NSDictionary *MCSaveComputeLocalStats(NSString * _Nullable gameDir,
                                      NSDictionary * _Nullable manifest,
                                      NSString * _Nullable explicitSaveRel) {
    NSString *home = MCCloudContainerHome();
    NSArray<NSString *> *relPaths = explicitSaveRel.length
        ? @[MCNormalizeRelPath(explicitSaveRel)]
        : MCCloudResolveSaveRelPaths(gameDir, manifest);
    unsigned long long bytes = 0;
    NSString *treeHash = @"";
    NSArray *entries = MCSaveCollectFileEntries(home, relPaths, &bytes, &treeHash);
    return @{
        @"file_count": @(entries.count),
        @"total_bytes": @(bytes),
        @"tree_hash": treeHash ?: @"",
        @"rel_paths": relPaths,
    };
}

static NSMutableArray<NSMutableDictionary *> *MCSaveReadIndexArray(NSString *gameId) {
    NSData *d = [NSData dataWithContentsOfFile:MCSaveVaultIndexPath(gameId)];
    if (!d) return [NSMutableArray new];
    id obj = [NSJSONSerialization JSONObjectWithData:d options:NSJSONReadingMutableContainers error:nil];
    if ([obj isKindOfClass:NSArray.class]) return obj;
    return [NSMutableArray new];
}

static BOOL MCSaveWriteIndexArray(NSString *gameId, NSArray *arr, NSError **outError) {
    NSString *dir = MCSaveGameVaultDir(gameId);
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSData *d = [NSJSONSerialization dataWithJSONObject:arr options:NSJSONWritingPrettyPrinted error:outError];
    if (!d) return NO;
    return [d writeToFile:MCSaveVaultIndexPath(gameId) options:NSDataWritingAtomic error:outError];
}

NSDictionary * _Nullable MCSaveCreateSnapshot(NSString * _Nullable gameDir,
                                              NSDictionary * _Nullable manifest,
                                              NSString *reason,
                                              BOOL lockSnapshot,
                                              NSError **outError) {
    NSString *gameId = MCSaveGameSafeId([manifest[@"id"] isKindOfClass:NSString.class] ? manifest[@"id"] : @"default");
    NSString *home = MCCloudContainerHome();
    NSArray<NSString *> *relPaths = MCCloudResolveSaveRelPaths(gameDir, manifest);
    unsigned long long totalBytes = 0;
    NSString *treeHash = @"";
    NSArray<NSDictionary *> *entries = MCSaveCollectFileEntries(home, relPaths, &totalBytes, &treeHash);
    if (!entries.count) {
        if (outError) *outError = MCCloudMakeError(40, MCLoc(@"暂无可备份的存档文件", @"No save files found to back up"));
        return nil;
    }

    NSMutableArray *existing = MCSaveReadIndexArray(gameId);
    BOOL isFirst = (existing.count == 0);
    NSString *effReason = (isFirst && [reason isEqualToString:@"manual_backup"]) ? @"initial_ios_backup" : (reason.length ? reason : @"manual_backup");
    BOOL effLock = isFirst ? YES : lockSnapshot;

    NSDateFormatter *df = [NSDateFormatter new];
    df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    df.dateFormat = @"yyyyMMdd_HHmmss";
    NSString *snapId = [NSString stringWithFormat:@"%@_%@", [df stringFromDate:[NSDate date]], [NSUUID.UUID.UUIDString substringToIndex:6]];

    NSString *snapFilesRoot = [[MCSaveGameVaultDir(gameId) stringByAppendingPathComponent:snapId] stringByAppendingPathComponent:@"files"];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSDictionary *e in entries) {
        NSURL *srcURL = [NSURL fileURLWithPath:e[@"full_path"]];
        NSURL *dstURL = [NSURL fileURLWithPath:[snapFilesRoot stringByAppendingPathComponent:e[@"home_rel"]]];
        if (!MCCopyFileAtomic(fm, srcURL, dstURL, NO, outError)) {
            [fm removeItemAtPath:[MCSaveGameVaultDir(gameId) stringByAppendingPathComponent:snapId] error:nil];
            return nil;
        }
    }

    NSMutableDictionary *rec = [@{
        @"snapshot_id": snapId,
        @"created_at": @((NSInteger)NSDate.date.timeIntervalSince1970),
        @"reason": effReason,
        @"locked": @(effLock),
        @"file_count": @(entries.count),
        @"total_bytes": @(totalBytes),
        @"tree_hash": treeHash ?: @"",
        @"rel_paths": relPaths,
    } mutableCopy];
    // Best-effort DenuvoTokenVault backup alongside every SaveVault snapshot for Wine prefixes.
    {
        NSMutableDictionary *manHint = [NSMutableDictionary dictionaryWithObject:(gameId ?: @"") forKey:@"id"];
        NSString *prefixDir = [[MCSteamCloudManager shared] winePrefixDirForGameDir:gameDir manifest:manHint];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:prefixDir isDirectory:&isDir] && isDir) {
            NSString *vaultTokenDir = [MCSaveGameVaultDir(gameId) stringByAppendingPathComponent:@"denuvo_tokens"];
            char *bk = machbox_denuvo_vault_backup_json(prefixDir.fileSystemRepresentation,
                                                        vaultTokenDir.fileSystemRepresentation);
            if (bk) {
                NSData *bkData = [NSData dataWithBytes:bk length:strlen(bk)];
                machbox_free_string(bk);
                id bkObj = [NSJSONSerialization JSONObjectWithData:bkData options:0 error:nil];
                if ([bkObj isKindOfClass:NSDictionary.class] && [bkObj[@"ok"] boolValue]) {
                    rec[@"denuvo_tokens_backed_up"] = @YES;
                }
            }
        }
    }
    [existing insertObject:rec atIndex:0];

    // Rolling prune: keep all locked snapshots + at most 15 unlocked snapshots
    NSInteger unlockedSeen = 0;
    NSMutableArray *kept = [NSMutableArray new];
    for (NSDictionary *s in existing) {
        BOOL locked = [s[@"locked"] boolValue];
        if (!locked) {
            unlockedSeen++;
            if (unlockedSeen > 15) {
                NSString *oldId = s[@"snapshot_id"];
                if (oldId.length) {
                    [fm removeItemAtPath:[MCSaveGameVaultDir(gameId) stringByAppendingPathComponent:oldId] error:nil];
                }
                continue;
            }
        }
        [kept addObject:s];
    }
    MCSaveWriteIndexArray(gameId, kept, nil);
    return [rec copy];
}

NSArray<NSDictionary *> *MCSaveListSnapshots(NSString * _Nullable gameId) {
    NSString *sid = MCSaveGameSafeId(gameId);
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray *out = [NSMutableArray new];
    for (NSDictionary *s in MCSaveReadIndexArray(sid)) {
        NSString *snapId = s[@"snapshot_id"];
        NSString *filesDir = [[MCSaveGameVaultDir(sid) stringByAppendingPathComponent:snapId] stringByAppendingPathComponent:@"files"];
        if (snapId.length && [fm fileExistsAtPath:filesDir]) {
            [out addObject:s];
        }
    }
    return [out copy];
}

BOOL MCSaveToggleSnapshotLock(NSString * _Nullable gameId, NSString *snapshotId, BOOL locked) {
    NSString *sid = MCSaveGameSafeId(gameId);
    NSMutableArray *arr = MCSaveReadIndexArray(sid);
    BOOL found = NO;
    for (NSMutableDictionary *s in arr) {
        if ([s[@"snapshot_id"] isEqualToString:snapshotId]) {
            s[@"locked"] = @(locked);
            found = YES;
            break;
        }
    }
    if (!found) return NO;
    return MCSaveWriteIndexArray(sid, arr, nil);
}

BOOL MCSaveRollbackToSnapshot(NSString * _Nullable gameDir,
                              NSDictionary * _Nullable manifest,
                              NSString *snapshotId,
                              NSDictionary * _Nullable * _Nullable outPreBackup,
                              NSError **outError) {
    NSString *sid = MCSaveGameSafeId([manifest[@"id"] isKindOfClass:NSString.class] ? manifest[@"id"] : @"default");
    NSString *snapFilesRoot = [[MCSaveGameVaultDir(sid) stringByAppendingPathComponent:snapshotId] stringByAppendingPathComponent:@"files"];
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:snapFilesRoot isDirectory:&isDir] || !isDir) {
        if (outError) *outError = MCCloudMakeError(41, MCLoc(@"找不到该备份快照", @"Backup snapshot not found"));
        return NO;
    }

    // Always snapshot current iOS state BEFORE rollback so rollback is 100% undoable
    NSDictionary *localStats = MCSaveComputeLocalStats(gameDir, manifest, nil);
    if ([localStats[@"file_count"] unsignedIntegerValue] > 0) {
        NSError *bErr = nil;
        NSDictionary *pre = MCSaveCreateSnapshot(gameDir, manifest, @"pre_rollback_backup", NO, &bErr);
        if (!pre && outError && bErr) {
            *outError = bErr;
            return NO;
        }
        if (outPreBackup) *outPreBackup = pre;
    }

    NSString *home = MCCloudContainerHome();
    NSURL *srcURL = [NSURL fileURLWithPath:snapFilesRoot isDirectory:YES];
    NSString *prefix = snapFilesRoot.stringByStandardizingPath;
    if (![prefix hasSuffix:@"/"]) prefix = [prefix stringByAppendingString:@"/"];

    NSDirectoryEnumerator<NSURL *> *en = [fm enumeratorAtURL:srcURL
                                  includingPropertiesForKeys:@[NSURLIsDirectoryKey, NSURLIsSymbolicLinkKey]
                                                     options:0
                                                errorHandler:nil];
    for (NSURL *u in en) {
        NSNumber *isSym = nil;
        [u getResourceValue:&isSym forKey:NSURLIsSymbolicLinkKey error:nil];
        if (isSym.boolValue) {
            [en skipDescendants];
            continue;
        }
        NSNumber *d = nil;
        [u getResourceValue:&d forKey:NSURLIsDirectoryKey error:nil];
        if (d.boolValue) continue;
        NSString *std = u.path.stringByStandardizingPath;
        if (![std hasPrefix:prefix]) continue;
        NSString *rel = [std substringFromIndex:prefix.length];
        if (!rel.length || [rel containsString:@".."]) continue;
        NSURL *dst = [NSURL fileURLWithPath:[home stringByAppendingPathComponent:rel]];
        if (!MCCopyFileAtomic(fm, u, dst, NO, outError)) {
            return NO;
        }
    }
    return YES;
}

#pragma mark - Active Game & iCloud / WebDAV Sync

void MCCloudRegisterActiveGame(NSString *gameDir, NSDictionary *manifest) {
    dispatch_async(MCCloudSyncQueue(), ^{
        gActiveGameDir = [gameDir copy];
        gActiveManifest = [manifest copy];
    });
}

static void MCSaveRecordBaselineHash(NSString *gameId, NSString *hash) {
    if (!gameId.length || !hash.length) return;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *map = [[ud dictionaryForKey:kMCSaveLastHashMapDefaultsKey] mutableCopy] ?: [NSMutableDictionary new];
    map[MCSaveGameSafeId(gameId)] = hash;
    [ud setObject:map forKey:kMCSaveLastHashMapDefaultsKey];
    [ud synchronize];
}

static NSString *MCSaveGetBaselineHash(NSString *gameId) {
    NSDictionary *map = [NSUserDefaults.standardUserDefaults dictionaryForKey:kMCSaveLastHashMapDefaultsKey];
    return map[MCSaveGameSafeId(gameId)] ?: @"";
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

    // Safety: always snapshot local saves BEFORE pulling cloud data over them
    if (pull) {
        NSDictionary *st = MCSaveComputeLocalStats(gameDir, manifest, nil);
        if ([st[@"file_count"] unsignedIntegerValue] > 0) {
            MCSaveCreateSnapshot(gameDir, manifest, @"pre_sync_backup", NO, nil);
        }
    }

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

    NSDictionary *afterStats = MCSaveComputeLocalStats(gameDir, manifest, nil);
    if ([afterStats[@"tree_hash"] length]) {
        MCSaveRecordBaselineHash(gameId, afterStats[@"tree_hash"]);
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
    if ([MCSaveSyncChannel() isEqualToString:@"webdav"] && MCSaveWebDAVIsConfigured()) {
        MCSaveWebDAVSyncGame(gDir, man, pull, ^(BOOL ok, NSString *summary) {
            MCCloudSyncStats st = {0};
            if (completion) completion(ok, st, summary);
        });
        return;
    }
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
    NSString *ch = MCSaveSyncChannel();
    BOOL externalReady = ([ch isEqualToString:@"webdav"] && MCSaveWebDAVIsConfigured()) || MCCloudIsConfigured();
    MCSteamCloudManager *scMgr = [MCSteamCloudManager shared];
    NSString *snapGameDir = gActiveGameDir;
    NSDictionary *snapManifest = gActiveManifest;
    NSString *snapGid = [snapManifest[@"id"] isKindOfClass:NSString.class] ? snapManifest[@"id"] : [snapGameDir lastPathComponent];
    BOOL hasSteamApp = ([scMgr steamAppIdFromManifest:snapManifest].length > 0);
    BOOL steamReady = hasSteamApp && [scMgr isCloudEnabledForGameId:snapGid] &&
                      ([scMgr activeSteamSessionJSON].length > 0 || [scMgr hasMockGatewayConfigured]);
    if (!externalReady && !steamReady) return;

    BOOL isExitReason = reason && (strcmp(reason, "applicationWillTerminate") == 0 ||
                                   strcmp(reason, "coldBootArmedExit") == 0 ||
                                   strcmp(reason, "cleanExit") == 0);
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (!isExitReason && (now - gLastAutoPushTime) < 10.0) return;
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
        NSString *gameDir = gActiveGameDir ?: snapGameDir;
        NSDictionary *manifest = gActiveManifest ?: snapManifest;
        NSString *gid = [manifest[@"id"] isKindOfClass:NSString.class] ? manifest[@"id"] : [gameDir lastPathComponent];
        if (gid && !MCSaveLastSessionWasClean(gid)) {
            NSLog(@"MCCloudSync auto-push skipped due to crash guard for game=%@", gid);
        } else if (gameDir.length || manifest.count) {
            NSLog(@"MCCloudSync auto-push reason=%s channel=%@ steam=%d", reason ?: "unknown", ch, steamReady ? 1 : 0);
            if (externalReady) {
                if ([ch isEqualToString:@"webdav"] && MCSaveWebDAVIsConfigured()) {
                    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                    MCSaveWebDAVSyncGame(gameDir, manifest, NO, ^(BOOL ok, NSString *summary) {
                        (void)ok; (void)summary;
                        dispatch_semaphore_signal(sem);
                    });
                    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
                } else if (MCCloudIsConfigured()) {
                    MCCloudSyncGameSyncInternal(gameDir, manifest, NO, nil);
                }
            }
            if (steamReady && [scMgr steamAppIdFromManifest:manifest].length > 0) {
                // SaveVault local snapshot + synchronous Steam Cloud PUSH inside background grace task.
                MCSaveCreateSnapshot(gameDir, manifest, @"pre_steam_cloud_push", NO, nil);
                MCSteamCloudResolution pol = [scMgr envConflictPolicy];
                if (pol == MCSteamCloudResolutionPrompt) pol = MCSteamCloudResolutionPreferLocal;
                NSDictionary *res = [scMgr executeSyncForGameDir:gameDir manifest:manifest direction:@"push" policy:pol];
                fprintf(stderr, "[MCSteamCloud] auto-push reason=%s ok=%d status=%s ul=%ld\n",
                        reason ?: "unknown", [res[@"ok"] boolValue] ? 1 : 0,
                        [[res[@"status"] description] UTF8String],
                        (long)[res[@"uploaded_count"] integerValue]);
                fflush(stderr);
                dispatch_async(dispatch_get_main_queue(), ^{
                    [NSNotificationCenter.defaultCenter postNotificationName:MCSteamCloudDidSyncNotification
                                                                      object:gid
                                                                    userInfo:@{@"status": [res[@"status"] description] ?: @"offline"}];
                });
            }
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
    NSString *ch = MCSaveSyncChannel();
    if ([ch isEqualToString:@"webdav"]) {
        if (!MCSaveWebDAVIsConfigured()) return MCLoc(@"WebDAV 未配置", @"WebDAV not set");
        NSDictionary *wd = MCSaveWebDAVConfig();
        return [NSString stringWithFormat:@"WebDAV · %@", wd[@"url"] ?: @"Configured"];
    }
    if ([ch isEqualToString:@"lan"]) {
        return MCLoc(@"局域网直连 · 与 PC 同 Wi-Fi 安全同步", @"LAN Direct · Safe Same-Wi-Fi Sync");
    }
    if (!MCCloudIsConfigured()) return MCLoc(@"未设置同步文件夹", @"No sync folder set");
    NSString *name = MCCloudFolderDisplayName() ?: @"iCloud Drive";
    NSString *last = [NSUserDefaults.standardUserDefaults stringForKey:kMCCloudLastSyncDefaultsKey];
    return last.length
        ? [NSString stringWithFormat:@"%@ · %@", name, last]
        : [NSString stringWithFormat:MCLoc(@"已绑定: %@", @"Linked: %@"), name];
}

#pragma mark - Sync Channels & Native WebDAV

NSString *MCSaveSyncChannel(void) {
    NSString *v = [NSUserDefaults.standardUserDefaults stringForKey:kMCSaveChannelDefaultsKey];
    if ([v isEqualToString:@"icloud"] || [v isEqualToString:@"webdav"] || [v isEqualToString:@"lan"]) {
        return v;
    }
    return @"icloud";
}

void MCSaveSetSyncChannel(NSString *channel) {
    if (!channel.length) return;
    [NSUserDefaults.standardUserDefaults setObject:channel forKey:kMCSaveChannelDefaultsKey];
    [NSUserDefaults.standardUserDefaults synchronize];
}

NSDictionary *MCSaveWebDAVConfig(void) {
    NSDictionary *raw = [NSUserDefaults.standardUserDefaults dictionaryForKey:kMCSaveWebDAVDefaultsKey];
    return @{
        @"url": [raw[@"url"] isKindOfClass:NSString.class] ? raw[@"url"] : @"",
        @"username": [raw[@"username"] isKindOfClass:NSString.class] ? raw[@"username"] : @"",
        @"password": [raw[@"password"] isKindOfClass:NSString.class] ? raw[@"password"] : @"",
        @"remote_path": ([raw[@"remote_path"] isKindOfClass:NSString.class] && [raw[@"remote_path"] length])
            ? raw[@"remote_path"] : @"/MachBox_Saves",
    };
}

void MCSaveSetWebDAVConfig(NSDictionary *cfg) {
    if (![cfg isKindOfClass:NSDictionary.class]) return;
    NSDictionary *cur = MCSaveWebDAVConfig();
    NSString *url = [cfg[@"url"] isKindOfClass:NSString.class] ? [cfg[@"url"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : cur[@"url"];
    NSString *user = [cfg[@"username"] isKindOfClass:NSString.class] ? [cfg[@"username"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : cur[@"username"];
    NSString *pw = [cfg[@"password"] isKindOfClass:NSString.class] ? cfg[@"password"] : cur[@"password"];
    NSString *rpath = [cfg[@"remote_path"] isKindOfClass:NSString.class] ? [cfg[@"remote_path"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : cur[@"remote_path"];
    if (!rpath.length) rpath = @"/MachBox_Saves";
    if (![rpath hasPrefix:@"/"]) rpath = [@"/" stringByAppendingString:rpath];
    [NSUserDefaults.standardUserDefaults setObject:@{
        @"url": url ?: @"",
        @"username": user ?: @"",
        @"password": pw ?: @"",
        @"remote_path": rpath,
    } forKey:kMCSaveWebDAVDefaultsKey];
    [NSUserDefaults.standardUserDefaults synchronize];
}

BOOL MCSaveWebDAVIsConfigured(void) {
    NSDictionary *wd = MCSaveWebDAVConfig();
    return [wd[@"url"] length] > 0;
}

static NSString *MCWebDAVAuthHeader(NSDictionary *wd) {
    NSString *u = wd[@"username"] ?: @"";
    NSString *p = wd[@"password"] ?: @"";
    NSData *raw = [[NSString stringWithFormat:@"%@:%@", u, p] dataUsingEncoding:NSUTF8StringEncoding];
    return [NSString stringWithFormat:@"Basic %@", [raw base64EncodedStringWithOptions:0]];
}

static NSURL * _Nullable MCWebDAVJoinURL(NSString *baseURL, NSArray<NSString *> *parts) {
    NSString *cur = baseURL ?: @"";
    while ([cur hasSuffix:@"/"]) cur = [cur substringToIndex:cur.length - 1];
    NSMutableString *full = [cur mutableCopy];
    for (NSString *part in parts) {
        NSArray<NSString *> *segs = [part componentsSeparatedByString:@"/"];
        for (NSString *s in segs) {
            if (!s.length) continue;
            NSString *esc = [s stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
            [full appendFormat:@"/%@", esc ?: s];
        }
    }
    return [NSURL URLWithString:full];
}

static void MCWebDAVSyncRequest(NSString *method, NSURL *url, NSDictionary *wd, NSData * _Nullable body, NSString * _Nullable ctype,
                                NSInteger *outStatus, NSData **outData, NSError **outError) {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:25.0];
    req.HTTPMethod = method;
    if ([wd[@"username"] length] || [wd[@"password"] length]) {
        [req setValue:MCWebDAVAuthHeader(wd) forHTTPHeaderField:@"Authorization"];
    }
    if (ctype.length) [req setValue:ctype forHTTPHeaderField:@"Content-Type"];
    if (body) req.HTTPBody = body;

    __block NSInteger code = 0;
    __block NSData *respData = nil;
    __block NSError *reqErr = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if ([resp isKindOfClass:NSHTTPURLResponse.class]) {
            code = [(NSHTTPURLResponse *)resp statusCode];
        }
        respData = data;
        reqErr = err;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
    if (outStatus) *outStatus = code;
    if (outData) *outData = respData;
    if (outError) *outError = reqErr;
}

static BOOL MCWebDAVEnsureDirs(NSDictionary *wd, NSString * _Nullable subFolder, NSError **outError) {
    NSString *base = wd[@"url"] ?: @"";
    NSString *rpath = wd[@"remote_path"] ?: @"/MachBox_Saves";
    NSMutableArray<NSString *> *segs = [NSMutableArray new];
    for (NSString *p in [rpath componentsSeparatedByString:@"/"]) if (p.length) [segs addObject:p];
    if (subFolder.length) [segs addObject:subFolder];

    NSMutableArray<NSString *> *prefix = [NSMutableArray new];
    for (NSString *s in segs) {
        [prefix addObject:s];
        NSURL *u = MCWebDAVJoinURL(base, prefix);
        if (!u) continue;
        NSInteger code = 0;
        NSError *err = nil;
        MCWebDAVSyncRequest(@"MKCOL", u, wd, nil, nil, &code, nil, &err);
        if (err) {
            if (outError) *outError = err;
            return NO;
        }
        if (code == 401 || code == 403) {
            if (outError) *outError = MCCloudMakeError(code, @"WebDAV authentication failed");
            return NO;
        }
    }
    return YES;
}

void MCSaveWebDAVTestConnection(void (^completion)(BOOL ok, NSString *message)) {
    NSDictionary *wd = MCSaveWebDAVConfig();
    if (![wd[@"url"] length]) {
        if (completion) completion(NO, MCLoc(@"请先填写 WebDAV 服务器地址", @"Please enter WebDAV server URL first"));
        return;
    }
    dispatch_async(MCCloudSyncQueue(), ^{
        NSError *err = nil;
        BOOL ok = MCWebDAVEnsureDirs(wd, nil, &err);
        NSString *msg = err.localizedDescription;
        if (ok) {
            NSURL *probeURL = MCWebDAVJoinURL(wd[@"url"], @[wd[@"remote_path"], @".machbox_ios_probe.txt"]);
            NSInteger cPut = 0, cGet = 0;
            NSData *got = nil;
            MCWebDAVSyncRequest(@"PUT", probeURL, wd, [@"MachBox iOS OK\n" dataUsingEncoding:NSUTF8StringEncoding], @"text/plain", &cPut, nil, &err);
            if (err || cPut < 200 || cPut >= 300) {
                ok = NO;
                msg = err.localizedDescription ?: [NSString stringWithFormat:@"PUT HTTP %ld", (long)cPut];
            } else {
                MCWebDAVSyncRequest(@"GET", probeURL, wd, nil, nil, &cGet, &got, &err);
                NSString *txt = got ? [[NSString alloc] initWithData:got encoding:NSUTF8StringEncoding] : @"";
                if (cGet == 200 && [txt containsString:@"MachBox iOS OK"]) {
                    msg = MCLoc(@"WebDAV 读写连接验证成功 ✓", @"WebDAV read/write verified ✓");
                } else {
                    ok = NO;
                    msg = [NSString stringWithFormat:@"GET HTTP %ld", (long)cGet];
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(ok, msg ?: @"OK");
        });
    });
}

void MCSaveWebDAVSyncGame(NSString * _Nullable gameDir,
                          NSDictionary * _Nullable manifest,
                          BOOL pull,
                          void (^ _Nullable completion)(BOOL ok, NSString *summary)) {
    NSString *gDir = [gameDir copy];
    NSDictionary *man = [manifest copy];
    NSDictionary *wd = MCSaveWebDAVConfig();
    dispatch_async(MCCloudSyncQueue(), ^{
        if (![wd[@"url"] length]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(NO, MCLoc(@"WebDAV 未配置", @"WebDAV not configured"));
            });
            return;
        }
        NSString *rawId = [man[@"id"] isKindOfClass:NSString.class] && [man[@"id"] length] ? man[@"id"] : @"default";
        NSString *sid = MCSaveGameSafeId(rawId);
        NSString *home = MCCloudContainerHome();
        NSArray<NSString *> *relPaths = MCCloudResolveSaveRelPaths(gDir, man);
        NSString *primaryRel = relPaths.firstObject ?: @"Documents/Saves";

        NSURL *zipURL = MCWebDAVJoinURL(wd[@"url"], @[wd[@"remote_path"], sid, @"latest.zip"]);
        NSURL *manURL = MCWebDAVJoinURL(wd[@"url"], @[wd[@"remote_path"], sid, @"manifest.json"]);

        BOOL ok = NO;
        NSString *summary = @"";
        NSError *err = nil;

        if (pull) {
            NSInteger cZip = 0, cMan = 0;
            NSData *zipData = nil, *manData = nil;
            MCWebDAVSyncRequest(@"GET", manURL, wd, nil, nil, &cMan, &manData, nil);
            if (cMan == 200 && manData) {
                NSDictionary *remoteMan = [NSJSONSerialization JSONObjectWithData:manData options:0 error:nil];
                if ([remoteMan[@"ios_rel_path"] isKindOfClass:NSString.class] && [remoteMan[@"ios_rel_path"] length]) {
                    primaryRel = MCNormalizeRelPath(remoteMan[@"ios_rel_path"]);
                }
            }
            MCWebDAVSyncRequest(@"GET", zipURL, wd, nil, nil, &cZip, &zipData, &err);
            if (cZip != 200 || !zipData.length) {
                summary = err.localizedDescription ?: [NSString stringWithFormat:MCLoc(@"WebDAV 上暂无该游戏存档 (HTTP %ld)", @"No remote WebDAV save yet (HTTP %ld)"), (long)cZip];
            } else {
                // Backup local state before overwriting
                NSDictionary *st = MCSaveComputeLocalStats(gDir, man, primaryRel);
                if ([st[@"file_count"] unsignedIntegerValue] > 0) {
                    MCSaveCreateSnapshot(gDir, man, @"pre_sync_backup", NO, nil);
                }
                NSString *tmpZip = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"mc_wd_%@.zip", NSUUID.UUID.UUIDString]];
                [zipData writeToFile:tmpZip atomically:YES];
                NSString *destDir = [home stringByAppendingPathComponent:primaryRel];
                ok = MCCloudExtractZip(tmpZip, destDir, &err);
                [NSFileManager.defaultManager removeItemAtPath:tmpZip error:nil];
                if (ok) {
                    NSDictionary *after = MCSaveComputeLocalStats(gDir, man, primaryRel);
                    if ([after[@"tree_hash"] length]) MCSaveRecordBaselineHash(sid, after[@"tree_hash"]);
                    summary = [NSString stringWithFormat:MCLoc(@"WebDAV 拉取成功 (%@ 个文件)", @"WebDAV pull OK (%@ files)"), after[@"file_count"]];
                } else {
                    summary = err.localizedDescription ?: MCLoc(@"解压 WebDAV 存档失败", @"Failed extracting WebDAV save");
                }
            }
        } else {
            if (!MCSaveLastSessionWasClean(sid)) {
                summary = MCLoc(@"检测到上次异常退出，已暂停自动上传", @"Crash guard active; upload paused until confirmed");
            } else if (!MCWebDAVEnsureDirs(wd, sid, &err)) {
                summary = err.localizedDescription ?: MCLoc(@"WebDAV 目录创建失败", @"Failed creating WebDAV directory");
            } else {
                // Pick the most specific local save directory that has files
                NSString *chosenRel = primaryRel;
                for (NSString *r in relPaths) {
                    NSDictionary *st = MCSaveComputeLocalStats(gDir, man, r);
                    if ([st[@"file_count"] unsignedIntegerValue] > 0) {
                        chosenRel = r;
                        break;
                    }
                }
                NSString *srcDir = [home stringByAppendingPathComponent:chosenRel];
                NSString *tmpZip = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"mc_wd_up_%@.zip", NSUUID.UUID.UUIDString]];
                if (!MCCloudCreateZip(srcDir, tmpZip, nil, &err)) {
                    summary = err.localizedDescription ?: MCLoc(@"打包本地存档失败", @"Failed packing local saves");
                } else {
                    NSData *zipData = [NSData dataWithContentsOfFile:tmpZip];
                    [NSFileManager.defaultManager removeItemAtPath:tmpZip error:nil];
                    NSDictionary *st = MCSaveComputeLocalStats(gDir, man, chosenRel);
                    NSInteger cZip = 0;
                    MCWebDAVSyncRequest(@"PUT", zipURL, wd, zipData, @"application/zip", &cZip, nil, &err);
                    if (cZip >= 200 && cZip < 300) {
                        NSString *baseHash = MCSaveGetBaselineHash(sid);
                        NSDictionary *manObj = @{
                            @"game_id": sid,
                            @"name": man[@"name"] ?: sid,
                            @"ios_rel_path": chosenRel,
                            @"base_hash": baseHash,
                            @"clean_exit": @(MCSaveLastSessionWasClean(sid)),
                            @"source_device": @"MachBox iOS",
                            @"file_count": st[@"file_count"] ?: @0,
                            @"total_bytes": st[@"total_bytes"] ?: @0,
                            @"updated_at": @((NSInteger)NSDate.date.timeIntervalSince1970),
                        };
                        NSData *manBytes = [NSJSONSerialization dataWithJSONObject:manObj options:NSJSONWritingPrettyPrinted error:nil];
                        NSInteger cMan = 0;
                        MCWebDAVSyncRequest(@"PUT", manURL, wd, manBytes, @"application/json", &cMan, nil, nil);
                        if ([st[@"tree_hash"] length]) MCSaveRecordBaselineHash(sid, st[@"tree_hash"]);
                        ok = YES;
                        summary = [NSString stringWithFormat:MCLoc(@"WebDAV 上传成功 (%@ 个文件)", @"WebDAV push OK (%@ files)"), st[@"file_count"]];
                    } else {
                        summary = err.localizedDescription ?: [NSString stringWithFormat:@"WebDAV PUT HTTP %ld", (long)cZip];
                    }
                }
            }
        }

        [NSUserDefaults.standardUserDefaults setObject:summary forKey:kMCCloudLastSyncDefaultsKey];
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:MCCloudSyncDidUpdateNotification object:nil];
            if (completion) completion(ok, summary);
        });
    });
}
