// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "storage_manager.h"
#import "mc_i18n.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static NSError *MCStorageError(NSString *desc) {
    return [NSError errorWithDomain:@"com.kurosaki.machbox.storage"
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey : desc ?: @"Storage operation failed"}];
}

uint64_t MCDefaultLogMaxBytes(void) {
    return 32ULL * 1024ULL * 1024ULL;
}

#if TARGET_OS_IPHONE
static NSString *MCFormatBytesHuman(uint64_t bytes) {
    double b = (double)bytes;
    if (b >= 1000.0 * 1000.0 * 1000.0) {
        return [NSString stringWithFormat:@"%.2f GB", b / (1000.0 * 1000.0 * 1000.0)];
    }
    if (b >= 1024.0 * 1024.0) {
        return [NSString stringWithFormat:@"%.1f MB", b / (1024.0 * 1024.0)];
    }
    if (b >= 1024.0) {
        return [NSString stringWithFormat:@"%.0f KB", b / 1024.0];
    }
    return [NSString stringWithFormat:@"%llu B", (unsigned long long)bytes];
}
#endif

static uint64_t MCSumPathPosix(const char *cpath, NSUInteger *outFileCount) {
    if (!cpath || !cpath[0]) return 0;
    struct stat st;
    if (lstat(cpath, &st) != 0) return 0;
    if (S_ISLNK(st.st_mode)) return 0;
    if (!S_ISDIR(st.st_mode)) {
        if (outFileCount) (*outFileCount)++;
        return (uint64_t)MAX(0LL, (long long)st.st_size);
    }
    DIR *dir = opendir(cpath);
    if (!dir) return 0;
    uint64_t total = 0;
    struct dirent *ent = NULL;
    while ((ent = readdir(dir)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        size_t clen = strlen(cpath) + 1 + strlen(ent->d_name) + 1;
        char *child = (char *)malloc(clen);
        if (!child) continue;
        snprintf(child, clen, "%s/%s", cpath, ent->d_name);
        total += MCSumPathPosix(child, outFileCount);
        free(child);
    }
    closedir(dir);
    return total;
}

uint64_t MCComputeDirectoryBytes(NSString *path, NSUInteger *outFileCount) {
    if (outFileCount) *outFileCount = 0;
    if (!path.length) return 0;
    return MCSumPathPosix(path.fileSystemRepresentation, outFileCount);
}

static void MCClearImmutableAndChmod(const char *cpath, const struct stat *st, BOOL isDir) {
    if (!cpath || !st || S_ISLNK(st->st_mode)) return;
#ifdef UF_IMMUTABLE
    uint32_t badFlags = UF_IMMUTABLE | UF_APPEND;
    if ((st->st_flags & badFlags) != 0) {
        (void)chflags(cpath, st->st_flags & ~badFlags);
    }
#endif
    mode_t want = isDir ? (st->st_mode | 0700) : (st->st_mode | 0600);
    if ((want & 07777) != (st->st_mode & 07777)) {
        (void)chmod(cpath, want & 07777);
    }
}

static void MCRemovePosixRecursive(const char *cpath,
                                   NSUInteger *failedCount,
                                   NSMutableString *firstErr) {
    if (!cpath || !cpath[0]) return;
    struct stat st;
    if (lstat(cpath, &st) != 0) {
        if (errno != ENOENT) {
            (*failedCount)++;
            if (firstErr.length == 0) {
                [firstErr appendFormat:@"%s (%s)", cpath, strerror(errno)];
            }
        }
        return;
    }
    if (S_ISLNK(st.st_mode)) {
        if (unlink(cpath) != 0 && errno != ENOENT) {
            (*failedCount)++;
            if (firstErr.length == 0) {
                [firstErr appendFormat:@"%s (%s)", cpath, strerror(errno)];
            }
        }
        return;
    }
    if (!S_ISDIR(st.st_mode)) {
        MCClearImmutableAndChmod(cpath, &st, NO);
        if (unlink(cpath) != 0 && errno != ENOENT) {
            (*failedCount)++;
            if (firstErr.length == 0) {
                [firstErr appendFormat:@"%s (%s)", cpath, strerror(errno)];
            }
        }
        return;
    }

    MCClearImmutableAndChmod(cpath, &st, YES);
    DIR *dir = opendir(cpath);
    if (!dir) {
        (*failedCount)++;
        if (firstErr.length == 0) {
            [firstErr appendFormat:@"%s (%s)", cpath, strerror(errno)];
        }
        return;
    }
    struct dirent *ent = NULL;
    while ((ent = readdir(dir)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        size_t clen = strlen(cpath) + 1 + strlen(ent->d_name) + 1;
        char *child = (char *)malloc(clen);
        if (!child) {
            (*failedCount)++;
            continue;
        }
        snprintf(child, clen, "%s/%s", cpath, ent->d_name);
        MCRemovePosixRecursive(child, failedCount, firstErr);
        free(child);
    }
    closedir(dir);

    if (rmdir(cpath) != 0 && errno != ENOENT) {
        (*failedCount)++;
        if (firstErr.length == 0) {
            [firstErr appendFormat:@"%s (%s)", cpath, strerror(errno)];
        }
    }
}

BOOL MCRemovePathForcefully(NSString *path,
                            NSError * _Nullable __autoreleasing * _Nullable outError,
                            NSUInteger * _Nullable outFailedCount) {
    if (outFailedCount) *outFailedCount = 0;
    if (!path.length) return YES;

    NSUInteger failed = 0;
    NSMutableString *firstErr = [NSMutableString string];
    const char *cpath = path.fileSystemRepresentation;
    MCRemovePosixRecursive(cpath, &failed, firstErr);

    struct stat verifySt;
    if (lstat(cpath, &verifySt) == 0) {
        if (failed == 0) {
            failed = 1;
            [firstErr appendFormat:@"%@ (%s)", path.lastPathComponent, strerror(EEXIST)];
        }
    } else if (errno == ENOENT) {
        failed = 0;
    }

    if (outFailedCount) *outFailedCount = failed;
    if (failed > 0) {
        if (outError) {
            NSString *msg = [NSString stringWithFormat:MCLoc(@"%lu 个项目删除失败：%@", @"Failed to remove %lu item(s): %@"),
                             (unsigned long)failed, firstErr.length ? firstErr : path];
            *outError = MCStorageError(msg);
        }
        return NO;
    }
    return YES;
}

static NSDictionary *MCReadManifestAtGameDir(NSString *dir) {
    if (!dir.length) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *mp = [dir stringByAppendingPathComponent:@"game_manifest.json"];
    if (![fm fileExistsAtPath:mp]) mp = [dir stringByAppendingPathComponent:@"manifest.json"];
    NSData *d = [NSData dataWithContentsOfFile:mp];
    if (!d.length) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    return [obj isKindOfClass:NSDictionary.class] ? (NSDictionary *)obj : nil;
}

static NSString * _Nullable MCExtractSteamAppId(NSString * _Nullable dirPath, NSDictionary * _Nullable manifest) {
    if ([manifest[@"steam_app_id"] respondsToSelector:@selector(description)]) {
        NSString *s = [[manifest[@"steam_app_id"] description] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (s.length && ![s isEqualToString:@"0"]) return s;
    }
    if (dirPath.length) {
        NSString *base = dirPath.lastPathComponent;
        if ([base hasPrefix:@"steam_"] && base.length > 6) {
            NSString *suffix = [base substringFromIndex:6];
            if (suffix.length && [suffix rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location == NSNotFound) {
                return suffix;
            }
        }
        for (NSString *sub in @[@"steam_appid.txt", @"WinGame/steam_appid.txt", @"Mac/steam_appid.txt"]) {
            NSString *txt = [NSString stringWithContentsOfFile:[dirPath stringByAppendingPathComponent:sub]
                                                      encoding:NSUTF8StringEncoding error:nil];
            txt = [txt stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (txt.length && ![txt isEqualToString:@"0"] &&
                [txt rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location == NSNotFound) {
                return txt;
            }
        }
    }
    return nil;
}

static NSString * _Nullable MCExtractResolvedGameId(NSString * _Nullable dirPath, NSDictionary * _Nullable manifest, NSString * _Nullable gameId) {
    if (gameId.length) return gameId;
    if ([manifest[@"id"] isKindOfClass:NSString.class] && [manifest[@"id"] length]) {
        return manifest[@"id"];
    }
    return dirPath.lastPathComponent.length ? dirPath.lastPathComponent : nil;
}

static NSString * _Nullable MCExtractAppIdFromDepotFolder(NSString *folderName) {
    if (![folderName hasPrefix:@"app_"]) return nil;
    NSString *rest = [folderName substringFromIndex:4];
    NSRange us = [rest rangeOfString:@"_"];
    NSString *digits = (us.location != NSNotFound) ? [rest substringToIndex:us.location] : rest;
    if (!digits.length) return nil;
    if ([digits rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location != NSNotFound) {
        return nil;
    }
    return digits;
}

BOOL MCUninstallGameCompletelyInHome(NSString *homeDir,
                                     NSString *gameDirPath,
                                     NSDictionary * _Nullable manifest,
                                     NSString * _Nullable gameId,
                                     BOOL removeWinePrefix,
                                     uint64_t * _Nullable outReclaimedBytes,
                                     NSError * _Nullable __autoreleasing * _Nullable outError) {
    if (outReclaimedBytes) *outReclaimedBytes = 0;
    NSString *home = homeDir.length ? homeDir : NSHomeDirectory();
    if (!gameDirPath.length) {
        if (outError) *outError = MCStorageError(@"Empty game directory path");
        return NO;
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *resolvedManifest = manifest ?: MCReadManifestAtGameDir(gameDirPath);
    NSString *targetAppId = MCExtractSteamAppId(gameDirPath, resolvedManifest);
    NSString *resolvedGameId = MCExtractResolvedGameId(gameDirPath, resolvedManifest, gameId);

    // Collect AppIDs and GameIDs still referenced by sibling installed games so shared assets stay safe.
    NSMutableSet<NSString *> *survivingAppIds = [NSMutableSet set];
    NSMutableSet<NSString *> *survivingGameIds = [NSMutableSet set];
    NSString *gamesRoot = [home stringByAppendingPathComponent:@"Documents/Games"];
    NSString *stdTarget = gameDirPath.stringByStandardizingPath;
    for (NSString *sub in ([fm contentsOfDirectoryAtPath:gamesRoot error:nil] ?: @[])) {
        NSString *cand = [gamesRoot stringByAppendingPathComponent:sub];
        if ([cand.stringByStandardizingPath isEqualToString:stdTarget]) continue;
        NSDictionary *sm = MCReadManifestAtGameDir(cand);
        NSString *sAppId = MCExtractSteamAppId(cand, sm);
        if (sAppId.length) [survivingAppIds addObject:sAppId];
        NSString *sGid = MCExtractResolvedGameId(cand, sm, nil);
        if (sGid.length) [survivingGameIds addObject:sGid];
    }

    uint64_t reclaimed = 0;
    NSMutableArray<NSString *> *errs = [NSMutableArray array];

    uint64_t gameBytes = MCComputeDirectoryBytes(gameDirPath, NULL);
    NSError *rmErr = nil;
    if (MCRemovePathForcefully(gameDirPath, &rmErr, NULL)) {
        reclaimed += gameBytes;
    } else if (rmErr) {
        [errs addObject:rmErr.localizedDescription];
    }

    if (targetAppId.length && ![survivingAppIds containsObject:targetAppId]) {
        NSString *dlRoot = [home stringByAppendingPathComponent:@"Documents/SteamDownloads"];
        NSString *prefix = [NSString stringWithFormat:@"app_%@_", targetAppId];
        for (NSString *sub in ([fm contentsOfDirectoryAtPath:dlRoot error:nil] ?: @[])) {
            if ([sub hasPrefix:prefix] || [sub isEqualToString:[NSString stringWithFormat:@"app_%@", targetAppId]]) {
                NSString *dlPath = [dlRoot stringByAppendingPathComponent:sub];
                uint64_t dlBytes = MCComputeDirectoryBytes(dlPath, NULL);
                NSError *dlErr = nil;
                if (MCRemovePathForcefully(dlPath, &dlErr, NULL)) {
                    reclaimed += dlBytes;
                } else if (dlErr) {
                    [errs addObject:dlErr.localizedDescription];
                }
            }
        }
    }

    if (removeWinePrefix && resolvedGameId.length && ![survivingGameIds containsObject:resolvedGameId]) {
        NSString *prefixDir = [home stringByAppendingPathComponent:
                               [NSString stringWithFormat:@"Library/Application Support/MacContainer/wineprefix_%@", resolvedGameId]];
        if ([fm fileExistsAtPath:prefixDir]) {
            uint64_t pBytes = MCComputeDirectoryBytes(prefixDir, NULL);
            NSError *pErr = nil;
            if (MCRemovePathForcefully(prefixDir, &pErr, NULL)) {
                reclaimed += pBytes;
            } else if (pErr) {
                [errs addObject:pErr.localizedDescription];
            }
        }
    }

    if (outReclaimedBytes) *outReclaimedBytes = reclaimed;
    if (errs.count > 0) {
        if (outError) *outError = MCStorageError([errs componentsJoinedByString:@"\n"]);
        return NO;
    }
    return YES;
}

BOOL MCUninstallGameCompletely(NSString *gameDirPath,
                               NSDictionary * _Nullable manifest,
                               NSString * _Nullable gameId,
                               BOOL removeWinePrefix,
                               uint64_t * _Nullable outReclaimedBytes,
                               NSError * _Nullable __autoreleasing * _Nullable outError) {
    return MCUninstallGameCompletelyInHome(NSHomeDirectory(), gameDirPath, manifest, gameId,
                                           removeWinePrefix, outReclaimedBytes, outError);
}

static BOOL MCRotateSingleLogFile(NSString *path, uint64_t maxBytes) {
    if (!path.length) return NO;
    const char *cpath = path.fileSystemRepresentation;
    struct stat st;
    if (lstat(cpath, &st) != 0 || S_ISLNK(st.st_mode) || S_ISDIR(st.st_mode)) {
        return NO;
    }
    if ((uint64_t)st.st_size <= maxBytes) {
        return NO;
    }
    uint64_t tailKeep = 4ULL * 1024ULL * 1024ULL;
    if (maxBytes < tailKeep * 2ULL) {
        tailKeep = MAX(1024ULL, maxBytes / 4ULL);
    }
    uint64_t fsize = (uint64_t)st.st_size;
    uint64_t copyLen = MIN(fsize, tailKeep);
    uint64_t offset = fsize - copyLen;

    int inFd = open(cpath, O_RDONLY);
    if (inFd < 0) return NO;
    NSString *oldPath = [path stringByAppendingString:@".old"];
    NSString *tmpPath = [path stringByAppendingString:@".old.tmp"];
    int outFd = open(tmpPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (outFd >= 0) {
        if (lseek(inFd, (off_t)offset, SEEK_SET) >= 0) {
            uint8_t buf[65536];
            uint64_t rem = copyLen;
            while (rem > 0) {
                size_t chunk = (size_t)MIN((uint64_t)sizeof(buf), rem);
                ssize_t nr = read(inFd, buf, chunk);
                if (nr <= 0) break;
                ssize_t nw = 0;
                while (nw < nr) {
                    ssize_t w = write(outFd, buf + nw, (size_t)(nr - nw));
                    if (w <= 0) break;
                    nw += w;
                }
                if (nw < nr) break;
                rem -= (uint64_t)nr;
            }
        }
        close(outFd);
        (void)rename(tmpPath.fileSystemRepresentation, oldPath.fileSystemRepresentation);
    }
    close(inFd);
    (void)truncate(cpath, 0);
    return YES;
}

NSUInteger MCRotateOversizedLogsInHomeIfNeeded(NSString *homeDir, uint64_t maxBytes) {
    NSString *home = homeDir.length ? homeDir : NSHomeDirectory();
    uint64_t limit = maxBytes > 0 ? maxBytes : MCDefaultLogMaxBytes();
    NSUInteger rotated = 0;

    NSArray<NSString *> *fixed = @[
        [home stringByAppendingPathComponent:@"Documents/madeira-log.txt"],
        [home stringByAppendingPathComponent:@"Documents/madeira-stdout.txt"],
        [home stringByAppendingPathComponent:@"Documents/machbox_ring.log"],
    ];
    for (NSString *p in fixed) {
        if (MCRotateSingleLogFile(p, limit)) rotated++;
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *mcAppSup = [home stringByAppendingPathComponent:@"Library/Application Support/MacContainer"];
    for (NSString *sub in ([fm contentsOfDirectoryAtPath:mcAppSup error:nil] ?: @[])) {
        if ([sub hasPrefix:@"wineprefix_"]) {
            NSString *lp = [[mcAppSup stringByAppendingPathComponent:sub]
                            stringByAppendingPathComponent:@"madeira_wine.log"];
            if (MCRotateSingleLogFile(lp, limit)) rotated++;
        }
    }
    return rotated;
}

NSUInteger MCRotateOversizedLogsIfNeeded(uint64_t maxBytes) {
    return MCRotateOversizedLogsInHomeIfNeeded(NSHomeDirectory(), maxBytes);
}

NSDictionary<NSString *, id> *MCScanStorageLedgerInHome(NSString *homeDir) {
    NSString *home = homeDir.length ? homeDir : NSHomeDirectory();
    NSFileManager *fm = NSFileManager.defaultManager;

    NSMutableSet<NSString *> *activeAppIds = [NSMutableSet set];
    NSMutableSet<NSString *> *activeGameIds = [NSMutableSet set];
    NSMutableArray<NSDictionary<NSString *, id> *> *items = [NSMutableArray array];

    uint64_t gamesBytes = 0, runnersBytes = 0, steamDlBytes = 0, prefixesBytes = 0;
    uint64_t logsBytes = 0, cachesBytes = 0, tmpBytes = 0, trashBytes = 0, orphanBytes = 0;

    NSString *gamesRoot = [home stringByAppendingPathComponent:@"Documents/Games"];
    for (NSString *sub in ([[fm contentsOfDirectoryAtPath:gamesRoot error:nil] sortedArrayUsingSelector:@selector(localizedStandardCompare:)] ?: @[])) {
        NSString *p = [gamesRoot stringByAppendingPathComponent:sub];
        NSDictionary *m = MCReadManifestAtGameDir(p);
        NSString *appId = MCExtractSteamAppId(p, m);
        NSString *gid = MCExtractResolvedGameId(p, m, nil);
        if (appId.length) [activeAppIds addObject:appId];
        if (gid.length) [activeGameIds addObject:gid];
        NSString *disp = ([m[@"name"] isKindOfClass:NSString.class] && [m[@"name"] length]) ? m[@"name"] : sub;
        NSUInteger fc = 0;
        uint64_t sz = MCComputeDirectoryBytes(p, &fc);
        gamesBytes += sz;
        [items addObject:@{
            @"category" : @"game",
            @"name" : disp,
            @"sub" : sub,
            @"path" : p,
            @"bytes" : @(sz),
            @"files" : @(fc),
            @"orphan" : @NO,
            @"protected" : @YES,
        }];
    }

    NSString *runnersRoot = [home stringByAppendingPathComponent:@"Documents/Runners"];
    for (NSString *sub in ([[fm contentsOfDirectoryAtPath:runnersRoot error:nil] sortedArrayUsingSelector:@selector(localizedStandardCompare:)] ?: @[])) {
        NSString *p = [runnersRoot stringByAppendingPathComponent:sub];
        NSUInteger fc = 0;
        uint64_t sz = MCComputeDirectoryBytes(p, &fc);
        runnersBytes += sz;
        [items addObject:@{
            @"category" : @"runner",
            @"name" : [NSString stringWithFormat:@"Runner: %@", sub],
            @"sub" : sub,
            @"path" : p,
            @"bytes" : @(sz),
            @"files" : @(fc),
            @"orphan" : @NO,
            @"protected" : @YES,
        }];
    }

    NSString *dlRoot = [home stringByAppendingPathComponent:@"Documents/SteamDownloads"];
    for (NSString *sub in ([[fm contentsOfDirectoryAtPath:dlRoot error:nil] sortedArrayUsingSelector:@selector(localizedStandardCompare:)] ?: @[])) {
        NSString *p = [dlRoot stringByAppendingPathComponent:sub];
        NSUInteger fc = 0;
        uint64_t sz = MCComputeDirectoryBytes(p, &fc);
        steamDlBytes += sz;
        NSString *appId = MCExtractAppIdFromDepotFolder(sub);
        BOOL isOrphan = (appId.length == 0) || ![activeAppIds containsObject:appId];
        if (isOrphan) orphanBytes += sz;
        [items addObject:@{
            @"category" : @"steam_download",
            @"name" : sub,
            @"sub" : sub,
            @"path" : p,
            @"bytes" : @(sz),
            @"files" : @(fc),
            @"orphan" : @(isOrphan),
            @"protected" : @NO,
        }];
    }

    NSString *mcSup = [home stringByAppendingPathComponent:@"Library/Application Support/MacContainer"];
    for (NSString *sub in ([[fm contentsOfDirectoryAtPath:mcSup error:nil] sortedArrayUsingSelector:@selector(localizedStandardCompare:)] ?: @[])) {
        if (![sub hasPrefix:@"wineprefix_"]) continue;
        NSString *p = [mcSup stringByAppendingPathComponent:sub];
        NSUInteger fc = 0;
        uint64_t sz = MCComputeDirectoryBytes(p, &fc);
        prefixesBytes += sz;
        NSString *gid = [sub substringFromIndex:@"wineprefix_".length];
        BOOL isOrphan = (gid.length == 0) || ![activeGameIds containsObject:gid];
        if (isOrphan) orphanBytes += sz;
        [items addObject:@{
            @"category" : @"wine_prefix",
            @"name" : sub,
            @"sub" : sub,
            @"path" : p,
            @"bytes" : @(sz),
            @"files" : @(fc),
            @"orphan" : @(isOrphan),
            @"protected" : @NO,
        }];
    }

    NSArray<NSString *> *logNames = @[
        @"Documents/madeira-log.txt",
        @"Documents/madeira-log.txt.old",
        @"Documents/madeira-stdout.txt",
        @"Documents/madeira-stdout.txt.old",
        @"Documents/machbox_ring.log",
        @"Documents/machbox_ring.log.prev",
        @"Documents/machbox_ring.log.old",
    ];
    for (NSString *rel in logNames) {
        NSString *p = [home stringByAppendingPathComponent:rel];
        struct stat st;
        if (lstat(p.fileSystemRepresentation, &st) == 0 && !S_ISDIR(st.st_mode)) {
            uint64_t sz = (uint64_t)MAX(0LL, (long long)st.st_size);
            logsBytes += sz;
            [items addObject:@{
                @"category" : @"log",
                @"name" : rel.lastPathComponent,
                @"sub" : rel,
                @"path" : p,
                @"bytes" : @(sz),
                @"files" : @1,
                @"orphan" : @(sz > (1024ULL * 1024ULL)),
                @"protected" : @NO,
            }];
        }
    }

    for (NSString *tRel in @[@"Documents/.Trash", @".Trash"]) {
        NSString *tp = [home stringByAppendingPathComponent:tRel];
        if ([fm fileExistsAtPath:tp]) {
            NSUInteger fc = 0;
            uint64_t sz = MCComputeDirectoryBytes(tp, &fc);
            trashBytes += sz;
            orphanBytes += sz;
            if (sz > 0 || fc > 0) {
                [items addObject:@{
                    @"category" : @"trash",
                    @"name" : tRel,
                    @"sub" : tRel,
                    @"path" : tp,
                    @"bytes" : @(sz),
                    @"files" : @(fc),
                    @"orphan" : @YES,
                    @"protected" : @NO,
                }];
            }
        }
    }

    cachesBytes = MCComputeDirectoryBytes([home stringByAppendingPathComponent:@"Library/Caches"], NULL);
    tmpBytes = MCComputeDirectoryBytes([home stringByAppendingPathComponent:@"tmp"], NULL);
    uint64_t totalBytes = gamesBytes + runnersBytes + steamDlBytes + prefixesBytes + logsBytes + cachesBytes + tmpBytes + trashBytes;

    [items sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        uint64_t ba = [a[@"bytes"] unsignedLongLongValue];
        uint64_t bb = [b[@"bytes"] unsignedLongLongValue];
        if (ba > bb) return NSOrderedAscending;
        if (ba < bb) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    return @{
        @"total_bytes" : @(totalBytes),
        @"games_bytes" : @(gamesBytes),
        @"runners_bytes" : @(runnersBytes),
        @"steam_downloads_bytes" : @(steamDlBytes),
        @"wine_prefixes_bytes" : @(prefixesBytes),
        @"logs_bytes" : @(logsBytes),
        @"caches_bytes" : @(cachesBytes),
        @"tmp_bytes" : @(tmpBytes),
        @"trash_bytes" : @(trashBytes),
        @"reclaimable_orphan_bytes" : @(orphanBytes),
        @"items" : items,
    };
}

NSDictionary<NSString *, id> *MCScanStorageLedger(void) {
    return MCScanStorageLedgerInHome(NSHomeDirectory());
}

uint64_t MCCleanOrphanStorageInHome(NSString *homeDir,
                                    BOOL includeOrphanSteamDownloads,
                                    BOOL includeOrphanPrefixes,
                                    BOOL includeOversizedLogs,
                                    BOOL includeTrash,
                                    NSUInteger * _Nullable outRemovedDirs,
                                    NSError * _Nullable __autoreleasing * _Nullable outError) {
    NSString *home = homeDir.length ? homeDir : NSHomeDirectory();
    NSDictionary *ledger = MCScanStorageLedgerInHome(home);
    NSArray<NSDictionary *> *items = ledger[@"items"];
    uint64_t reclaimed = 0;
    NSUInteger removed = 0;
    NSMutableArray<NSString *> *errs = [NSMutableArray array];

    for (NSDictionary *it in items) {
        NSString *cat = it[@"category"];
        NSString *path = it[@"path"];
        uint64_t sz = [it[@"bytes"] unsignedLongLongValue];
        BOOL orphan = [it[@"orphan"] boolValue];
        BOOL shouldDelete = NO;
        if (includeOrphanSteamDownloads && [cat isEqualToString:@"steam_download"] && orphan) shouldDelete = YES;
        if (includeOrphanPrefixes && [cat isEqualToString:@"wine_prefix"] && orphan) shouldDelete = YES;
        if (includeOversizedLogs && [cat isEqualToString:@"log"]) shouldDelete = YES;
        if (includeTrash && [cat isEqualToString:@"trash"]) shouldDelete = YES;
        if (!shouldDelete || !path.length) continue;

        NSError *e = nil;
        if (MCRemovePathForcefully(path, &e, NULL)) {
            reclaimed += sz;
            removed++;
        } else if (e) {
            [errs addObject:e.localizedDescription];
        }
    }

    if (outRemovedDirs) *outRemovedDirs = removed;
    if (errs.count && outError) *outError = MCStorageError([errs componentsJoinedByString:@"\n"]);
    return reclaimed;
}

#if TARGET_OS_IPHONE

@interface MCStorageManagerViewController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UILabel *summaryLabel;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UIButton *cleanOrphansBtn;
@property (nonatomic, strong) UIButton *cleanLogsBtn;
@property (nonatomic, copy) NSDictionary<NSString *, id> *ledger;
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, id> *> *items;
@property (nonatomic, assign) BOOL busy;
@end

@implementation MCStorageManagerViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.12 alpha:1.0];
    self.items = @[];
    [self buildUI];
    [self reloadLedger];
}

- (void)buildUI {
    UIColor *accent = self.accentColor ?: [UIColor colorWithRed:0.18 green:0.88 blue:0.81 alpha:1.0];
    UILayoutGuide *sg = self.view.safeAreaLayoutGuide;

    UIView *hdr = [UIView new];
    hdr.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:hdr];

    UILabel *titleLbl = [UILabel new];
    titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
    titleLbl.font = [UIFont systemFontOfSize:19 weight:UIFontWeightBold];
    titleLbl.textColor = UIColor.whiteColor;
    titleLbl.text = MCLoc(@"存储空间明细与残留清理", @"Storage Ledger & Orphan Cleanup");

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [closeBtn setTitle:MCLoc(@"关闭", @"Close") forState:UIControlStateNormal];
    [closeBtn setTitleColor:accent forState:UIControlStateNormal];
    closeBtn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [closeBtn addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];

    UILabel *sumLbl = [UILabel new];
    sumLbl.translatesAutoresizingMaskIntoConstraints = NO;
    sumLbl.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    sumLbl.textColor = [UIColor colorWithWhite:0.78 alpha:0.95];
    sumLbl.numberOfLines = 0;
    sumLbl.text = MCLoc(@"正在扫描沙盒目录大小...", @"Scanning sandbox usage...");
    self.summaryLabel = sumLbl;

    [hdr addSubview:titleLbl];
    [hdr addSubview:closeBtn];
    [hdr addSubview:sumLbl];

    UIStackView *btnBar = [UIStackView new];
    btnBar.translatesAutoresizingMaskIntoConstraints = NO;
    btnBar.axis = UILayoutConstraintAxisHorizontal;
    btnBar.spacing = 10;
    btnBar.distribution = UIStackViewDistributionFillEqually;
    [self.view addSubview:btnBar];

    UIButton *orphanBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    orphanBtn.backgroundColor = [UIColor colorWithRed:0.65 green:0.18 blue:0.20 alpha:0.90];
    orphanBtn.layer.cornerRadius = 10;
    [orphanBtn setTitle:MCLoc(@"清理孤儿残留与 .Trash", @"Clean Orphans & .Trash") forState:UIControlStateNormal];
    [orphanBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    orphanBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [orphanBtn addTarget:self action:@selector(cleanOrphansTapped) forControlEvents:UIControlEventTouchUpInside];
    self.cleanOrphansBtn = orphanBtn;

    UIButton *logBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    logBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    logBtn.layer.cornerRadius = 10;
    [logBtn setTitle:MCLoc(@"清空运行日志", @"Clear Logs") forState:UIControlStateNormal];
    [logBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    logBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [logBtn addTarget:self action:@selector(cleanLogsTapped) forControlEvents:UIControlEventTouchUpInside];
    self.cleanLogsBtn = logBtn;

    [btnBar addArrangedSubview:orphanBtn];
    [btnBar addArrangedSubview:logBtn];

    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    tv.backgroundColor = UIColor.clearColor;
    tv.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    tv.dataSource = self;
    tv.delegate = self;
    [self.view addSubview:tv];
    self.tableView = tv;

    [NSLayoutConstraint activateConstraints:@[
        [hdr.topAnchor constraintEqualToAnchor:sg.topAnchor constant:12],
        [hdr.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:16],
        [hdr.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-16],
        [titleLbl.topAnchor constraintEqualToAnchor:hdr.topAnchor],
        [titleLbl.leadingAnchor constraintEqualToAnchor:hdr.leadingAnchor],
        [closeBtn.centerYAnchor constraintEqualToAnchor:titleLbl.centerYAnchor],
        [closeBtn.trailingAnchor constraintEqualToAnchor:hdr.trailingAnchor],
        [sumLbl.topAnchor constraintEqualToAnchor:titleLbl.bottomAnchor constant:6],
        [sumLbl.leadingAnchor constraintEqualToAnchor:hdr.leadingAnchor],
        [sumLbl.trailingAnchor constraintEqualToAnchor:hdr.trailingAnchor],
        [sumLbl.bottomAnchor constraintEqualToAnchor:hdr.bottomAnchor],

        [btnBar.topAnchor constraintEqualToAnchor:hdr.bottomAnchor constant:10],
        [btnBar.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:16],
        [btnBar.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-16],
        [btnBar.heightAnchor constraintEqualToConstant:38],

        [tv.topAnchor constraintEqualToAnchor:btnBar.bottomAnchor constant:10],
        [tv.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor],
        [tv.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor],
        [tv.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor],
    ]];
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)reloadLedger {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *led = MCScanStorageLedger();
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ss = weakSelf;
            if (!ss) return;
            ss.ledger = led;
            ss.items = [led[@"items"] isKindOfClass:NSArray.class] ? led[@"items"] : @[];
            uint64_t tot = [led[@"total_bytes"] unsignedLongLongValue];
            uint64_t g = [led[@"games_bytes"] unsignedLongLongValue];
            uint64_t sd = [led[@"steam_downloads_bytes"] unsignedLongLongValue];
            uint64_t lg = [led[@"logs_bytes"] unsignedLongLongValue];
            uint64_t orph = [led[@"reclaimable_orphan_bytes"] unsignedLongLongValue];
            ss.summaryLabel.text = [NSString stringWithFormat:
                MCLoc(@"沙盒总计 %@（游戏本体 %@ · Steam 缓存 %@ · 日志 %@ · 可清理孤儿/回收站 %@）",
                      @"Total %@ (Games %@ · SteamCache %@ · Logs %@ · Reclaimable Orphans %@)"),
                MCFormatBytesHuman(tot), MCFormatBytesHuman(g), MCFormatBytesHuman(sd),
                MCFormatBytesHuman(lg), MCFormatBytesHuman(orph)];
            [ss.tableView reloadData];
        });
    });
}

- (void)cleanOrphansTapped {
    if (self.busy) return;
    NSMutableArray<NSString *> *targets = [NSMutableArray array];
    uint64_t sum = 0;
    for (NSDictionary *it in self.items) {
        NSString *cat = it[@"category"];
        BOOL orph = [it[@"orphan"] boolValue];
        if ((orph && ([cat isEqualToString:@"steam_download"] || [cat isEqualToString:@"wine_prefix"] || [cat isEqualToString:@"trash"]))) {
            uint64_t b = [it[@"bytes"] unsignedLongLongValue];
            sum += b;
            [targets addObject:[NSString stringWithFormat:@"• %@ (%@)", it[@"name"], MCFormatBytesHuman(b)]];
        }
    }
    if (targets.count == 0) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:MCLoc(@"无需清理", @"Nothing to Clean")
                                                                   message:MCLoc(@"未检测到孤儿 Steam 缓存、孤儿 Wine 前缀或 .Trash 残留。",
                                                                                 @"No orphan Steam downloads, Wine prefixes, or .Trash items found.")
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:MCLoc(@"好", @"OK") style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }
    NSString *msg = [NSString stringWithFormat:MCLoc(@"将永久删除以下无对应已安装游戏的残留项，预计释放 %@：\n\n%@",
                                                     @"Permanently remove orphan entries not linked to any installed game (%@):\n\n%@"),
                     MCFormatBytesHuman(sum), [targets componentsJoinedByString:@"\n"]];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:MCLoc(@"确认清理孤儿残留", @"Confirm Orphan Cleanup")
                                                               message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:MCLoc(@"永久删除", @"Delete Permanently") style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *act) {
        [self runCleanupOrphans:YES logs:NO];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)cleanLogsTapped {
    if (self.busy) return;
    [self runCleanupOrphans:NO logs:YES];
}

- (void)runCleanupOrphans:(BOOL)orphans logs:(BOOL)logs {
    self.busy = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSError *err = nil;
        NSUInteger cnt = 0;
        uint64_t rec = MCCleanOrphanStorageInHome(NSHomeDirectory(), orphans, orphans, logs, orphans, &cnt, &err);
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ss = weakSelf;
            if (!ss) return;
            ss.busy = NO;
            [ss reloadLedger];
            if (ss.onStorageChanged) ss.onStorageChanged();
            NSString *msg = err
                ? [NSString stringWithFormat:MCLoc(@"已释放 %@（%lu 项），部分失败：%@", @"Reclaimed %@ (%lu items); errors: %@"),
                   MCFormatBytesHuman(rec), (unsigned long)cnt, err.localizedDescription]
                : [NSString stringWithFormat:MCLoc(@"已彻底清理 %lu 项，释放空间 %@。", @"Removed %lu item(s), reclaimed %@."),
                   (unsigned long)cnt, MCFormatBytesHuman(rec)];
            UIAlertController *a = [UIAlertController alertControllerWithTitle:MCLoc(@"清理结果", @"Cleanup Result")
                                                                       message:msg
                                                                preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:MCLoc(@"好", @"OK") style:UIAlertActionStyleCancel handler:nil]];
            [ss presentViewController:a animated:YES completion:nil];
        });
    });
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return (NSInteger)self.items.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *kCellId = @"MCStorageCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kCellId];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:kCellId];
        cell.backgroundColor = UIColor.clearColor;
        cell.textLabel.textColor = UIColor.whiteColor;
        cell.textLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.70 alpha:0.95];
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
    }
    NSDictionary *it = self.items[(NSUInteger)indexPath.row];
    NSString *cat = it[@"category"];
    BOOL orphan = [it[@"orphan"] boolValue];
    uint64_t b = [it[@"bytes"] unsignedLongLongValue];
    NSString *tag = @"";
    if ([cat isEqualToString:@"game"]) tag = MCLoc(@"[已安装本体]", @"[Installed Game]");
    else if ([cat isEqualToString:@"runner"]) tag = MCLoc(@"[外置引擎]", @"[Runner]");
    else if ([cat isEqualToString:@"steam_download"]) tag = orphan ? MCLoc(@"[孤儿 Steam 缓存]", @"[Orphan Steam Cache]") : MCLoc(@"[Steam 缓存]", @"[Steam Cache]");
    else if ([cat isEqualToString:@"wine_prefix"]) tag = orphan ? MCLoc(@"[孤儿 Wine 前缀]", @"[Orphan Wine Prefix]") : MCLoc(@"[Wine 前缀]", @"[Wine Prefix]");
    else if ([cat isEqualToString:@"log"]) tag = MCLoc(@"[运行日志]", @"[Log]");
    else if ([cat isEqualToString:@"trash"]) tag = MCLoc(@"[回收站]", @"[Trash]");
    cell.textLabel.text = [NSString stringWithFormat:@"%@  %@", MCFormatBytesHuman(b), it[@"name"]];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %lu 文件 · %@", tag, (unsigned long)[it[@"files"] unsignedIntegerValue], it[@"sub"]];
    cell.textLabel.textColor = orphan ? [UIColor colorWithRed:1.0 green:0.65 blue:0.45 alpha:1.0] : UIColor.whiteColor;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.busy) return;
    NSDictionary *it = self.items[(NSUInteger)indexPath.row];
    NSString *cat = it[@"category"];
    if ([cat isEqualToString:@"game"] || [cat isEqualToString:@"runner"]) {
        return; // Protected: uninstall games from the library card menu instead.
    }
    NSString *path = it[@"path"];
    NSString *name = it[@"name"];
    uint64_t b = [it[@"bytes"] unsignedLongLongValue];
    NSString *msg = [NSString stringWithFormat:MCLoc(@"永久删除 %@（%@）？此操作不经过回收站且不可撤销。",
                                                     @"Permanently delete %@ (%@)? This bypasses Trash and cannot be undone."),
                     name, MCFormatBytesHuman(b)];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:MCLoc(@"确认删除", @"Confirm Delete")
                                                               message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:MCLoc(@"永久删除", @"Delete") style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *act) {
        self.busy = YES;
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            NSError *err = nil;
            BOOL ok = MCRemovePathForcefully(path, &err, NULL);
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) ss = weakSelf;
                if (!ss) return;
                ss.busy = NO;
                [ss reloadLedger];
                if (!ok && err) {
                    UIAlertController *ea = [UIAlertController alertControllerWithTitle:MCLoc(@"删除失败", @"Delete Failed")
                                                                                message:err.localizedDescription
                                                                         preferredStyle:UIAlertControllerStyleAlert];
                    [ea addAction:[UIAlertAction actionWithTitle:MCLoc(@"好", @"OK") style:UIAlertActionStyleCancel handler:nil]];
                    [ss presentViewController:ea animated:YES completion:nil];
                }
            });
        });
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

@end

#endif
