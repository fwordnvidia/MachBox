// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "aot_optimizer.h"
#import "include/mono_aot_bridge.h"
#import "mc_i18n.h"
#import "ondevice_packager.h"
#import "selfsign.h"

#import <CommonCrypto/CommonDigest.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <unistd.h>

typedef uint32_t (*MCAotAbiFn)(void);
typedef int32_t (*MCAotCompileFn)(const char *, const char *, uint32_t, volatile int32_t *, char *, size_t);

@interface MCAotOptimizer () {
    volatile int32_t _cancelFlag;
}
@property (nonatomic, strong) dispatch_queue_t workerQueue;
@property (nonatomic, readwrite) BOOL running;
@end

@implementation MCAotOptimizer

+ (instancetype)shared {
    static MCAotOptimizer *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[MCAotOptimizer alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _workerQueue = dispatch_queue_create("com.macosgametoios.aot_optimizer", DISPATCH_QUEUE_SERIAL);
        _cancelFlag = 0;
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(onThermalStateDidChange:)
                                                   name:NSProcessInfoThermalStateDidChangeNotification
                                                 object:nil];
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)onThermalStateDidChange:(NSNotification *)note {
    (void)note;
    NSProcessInfoThermalState st = NSProcessInfo.processInfo.thermalState;
    if (st >= NSProcessInfoThermalStateSerious) {
        [self cancelAllImmediately];
    }
}

- (void)cancelAllImmediately {
    __atomic_store_n(&_cancelFlag, 1, __ATOMIC_SEQ_CST);
}

+ (NSString *)sha256HexForFile:(NSString *)path {
    FILE *fp = fopen(path.fileSystemRepresentation, "rb");
    if (!fp) return nil;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    uint8_t buf[65536];
    size_t n = 0;
    while ((n = fread(buf, 1, sizeof(buf), fp)) > 0) {
        CC_SHA256_Update(&ctx, buf, (CC_LONG)n);
    }
    fclose(fp);
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

+ (NSString *)sanitizedAotSymbolForAssembly:(NSString *)name {
    NSString *stem = name.stringByDeletingPathExtension;
    NSMutableString *clean = [NSMutableString stringWithCapacity:stem.length];
    for (NSUInteger i = 0; i < stem.length; i++) {
        unichar c = [stem characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
            [clean appendFormat:@"%C", c];
        } else {
            [clean appendString:@"_"];
        }
    }
    return [NSString stringWithFormat:@"mono_aot_module_%@_info", clean];
}

+ (NSArray<NSString *> *)collectHotspotAssembliesInGameDir:(NSString *)gameDir {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *managedDir = [gameDir stringByAppendingPathComponent:@"Mac/Contents/Resources/game"];
    if (![fm fileExistsAtPath:managedDir]) return @[];

    NSString *fnaManPath = [gameDir stringByAppendingPathComponent:@"Mac/Contents/Resources/fna_manifest.json"];
    NSData *fnaData = [NSData dataWithContentsOfFile:fnaManPath];
    NSDictionary *fnaMan = fnaData ? [NSJSONSerialization JSONObjectWithData:fnaData options:0 error:nil] : nil;
    NSString *entryRel = [fnaMan isKindOfClass:NSDictionary.class] ? [fnaMan[@"entry_assembly"] description] : nil;

    NSMutableArray<NSString *> *results = [NSMutableArray array];
    if (entryRel.length) {
        NSString *p = [managedDir stringByAppendingPathComponent:entryRel];
        if ([fm fileExistsAtPath:p]) [results addObject:p];
    }

    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:managedDir error:nil] ?: @[];
    NSMutableArray<NSDictionary *> *dllCandidates = [NSMutableArray array];
    for (NSString *fn in items) {
        NSString *low = fn.lowercaseString;
        if (![low hasSuffix:@".dll"] && ![low hasSuffix:@".exe"]) continue;
        if ([low hasPrefix:@"system."] || [low hasPrefix:@"microsoft."] || [low hasPrefix:@"mono."] ||
            [low isEqualToString:@"mscorlib.dll"] || [low isEqualToString:@"netstandard.dll"]) {
            continue;
        }
        NSString *full = [managedDir stringByAppendingPathComponent:fn];
        if (entryRel.length && [fn caseInsensitiveCompare:entryRel] == NSOrderedSame) continue;
        NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
        unsigned long long sz = [attrs fileSize];
        [dllCandidates addObject:@{@"path": full, @"size": @(sz)}];
    }
    [dllCandidates sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"size"] compare:a[@"size"]];
    }];
    NSUInteger limit = MIN((NSUInteger)5, dllCandidates.count);
    for (NSUInteger i = 0; i < limit; i++) {
        [results addObject:dllCandidates[i][@"path"]];
    }
    return results;
}

+ (BOOL)writeManifest:(NSDictionary *)manifest toPath:(NSString *)finalPath {
    NSData *data = [NSJSONSerialization dataWithJSONObject:manifest options:NSJSONWritingPrettyPrinted error:nil];
    if (!data.length) return NO;
    NSString *tmpPath = [NSString stringWithFormat:@"%@.tmp_%@", finalPath, NSUUID.UUID.UUIDString];
    int fd = open(tmpPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return NO;
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    size_t off = 0;
    while (off < data.length) {
        ssize_t w = write(fd, bytes + off, data.length - off);
        if (w <= 0) {
            close(fd);
            unlink(tmpPath.fileSystemRepresentation);
            return NO;
        }
        off += (size_t)w;
    }
    fsync(fd);
    close(fd);
    if (rename(tmpPath.fileSystemRepresentation, finalPath.fileSystemRepresentation) != 0) {
        unlink(tmpPath.fileSystemRepresentation);
        return NO;
    }
    return YES;
}

- (BOOL)isBatteryEligibleForIdleAot {
    UIDevice *dev = UIDevice.currentDevice;
    BOOL prevMon = dev.isBatteryMonitoringEnabled;
    dev.batteryMonitoringEnabled = YES;
    UIDeviceBatteryState st = dev.batteryState;
    if (!prevMon) dev.batteryMonitoringEnabled = NO;
    return (st == UIDeviceBatteryStateCharging || st == UIDeviceBatteryStateFull);
}

- (BOOL)isL2FnaGameDir:(NSString *)gameDir {
    NSData *data = [NSData dataWithContentsOfFile:[gameDir stringByAppendingPathComponent:@"game_manifest.json"]];
    if (!data.length) return NO;
    NSDictionary *man = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![man isKindOfClass:NSDictionary.class]) return NO;
    NSString *eng = [[man[@"engine"] description] lowercaseString] ?: @"";
    return ([eng isEqualToString:@"fna"] || [eng isEqualToString:@"monogame"]);
}

- (void)startIdleOptimizationForGamesDir:(NSString *)gamesDir appSupportDir:(NSString *)appSupportDir {
    if (!gamesDir.length || !appSupportDir.length || self.running) return;
    if (NSProcessInfo.processInfo.thermalState != NSProcessInfoThermalStateNominal) return;
    if (![self isBatteryEligibleForIdleAot]) return;
    if (![MCRunnerRegistry resolvedMonoAotPluginPath].length) return;

    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *subs = [fm contentsOfDirectoryAtPath:gamesDir error:nil] ?: @[];
    for (NSString *sub in subs) {
        NSString *gDir = [gamesDir stringByAppendingPathComponent:sub];
        if (![self isL2FnaGameDir:gDir]) continue;
        [self optimizeGameAtDir:gDir appSupportDir:appSupportDir manualOverride:NO completion:nil];
        break; // Compile one idle candidate per pass
    }
}

- (void)optimizeGameAtDir:(NSString *)gameDir
            appSupportDir:(NSString *)appSupportDir
           manualOverride:(BOOL)manualOverride
               completion:(nullable void (^)(BOOL ok, NSInteger compiledCount, NSString *summary))completion {
    void (^finish)(BOOL, NSInteger, NSString *) = ^(BOOL ok, NSInteger cnt, NSString *msg) {
        if (!completion) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(ok, cnt, msg);
        });
    };

    if (self.running) {
        finish(NO, 0, MCLoc(@"AOT 编译任务已在后台运行中", @"An AOT optimization task is already active"));
        return;
    }

    if (!manualOverride && ![self isBatteryEligibleForIdleAot]) {
        finish(NO, 0, MCLoc(@"未连接充电器，已跳过空闲 AOT 优化", @"Skipped idle AOT (device not charging)"));
        return;
    }

    NSProcessInfoThermalState th = NSProcessInfo.processInfo.thermalState;
    if (th >= NSProcessInfoThermalStateSerious || (!manualOverride && th != NSProcessInfoThermalStateNominal)) {
        finish(NO, 0, MCLoc(@"机身温度偏高，已延后 AOT 编译", @"Device thermal state elevated; AOT deferred"));
        return;
    }

    NSString *pluginPath = [MCRunnerRegistry resolvedMonoAotPluginPath];
    if (!pluginPath.length) {
        finish(NO, 0, MCLoc(@"未检测到 libMachBoxMonoAOT.dylib 插件，游戏将以纯解释器秒开。",
                              @"libMachBoxMonoAOT.dylib not installed; game continues seamlessly in interpreter mode."));
        return;
    }

    NSArray<NSString *> *targets = [MCAotOptimizer collectHotspotAssembliesInGameDir:gameDir];
    if (!targets.count) {
        finish(NO, 0, MCLoc(@"未找到可优化的 FNA/.NET 热点程序集", @"No hotspot managed assemblies found"));
        return;
    }

    SecKeyRef key = NULL;
    CFArrayRef chain = NULL;
    char team[64] = "", cn[256] = "";
    if (![MCOnDevicePackager ensureIdentityLoadedFromAppSupport:appSupportDir
                                                         outKey:&key
                                                       outChain:&chain
                                                        outTeam:team
                                                       teamSize:sizeof(team)
                                                          outCN:cn
                                                         cnSize:sizeof(cn)]) {
        finish(NO, 0, MCLoc(@"生成端侧 AOT 加速缓存需先导入 .p12 签名证书", @"A .p12 certificate is required to sign generated AOT caches"));
        return;
    }

    char hostTeam[64] = "";
    mc_read_profile_team(NSBundle.mainBundle.bundlePath.fileSystemRepresentation, hostTeam, sizeof(hostTeam));
    const char *signTeam = hostTeam[0] ? hostTeam : team;
    NSString *signTeamStr = @(signTeam);

    self.running = YES;
    __atomic_store_n(&_cancelFlag, 0, __ATOMIC_SEQ_CST);

    dispatch_async(self.workerQueue, ^{
        void *handle = dlopen(pluginPath.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
        MCAotAbiFn abiFn = handle ? (MCAotAbiFn)dlsym(handle, "machbox_mono_aot_abi_version") : NULL;
        MCAotCompileFn compileFn = handle ? (MCAotCompileFn)dlsym(handle, "machbox_mono_aot_compile_assembly_inproc") : NULL;

        if (!handle || !abiFn || !compileFn || abiFn() != MACHBOX_MONO_AOT_ABI_VERSION) {
            if (handle) dlclose(handle);
            CFRelease(key);
            CFRelease(chain);
            self.running = NO;
            finish(NO, 0, MCLoc(@"libMachBoxMonoAOT.dylib 符号或 ABI 不匹配", @"libMachBoxMonoAOT.dylib symbol/ABI mismatch"));
            return;
        }

        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *cacheDir = [gameDir stringByAppendingPathComponent:@"AOTCache"];
        [fm createDirectoryAtPath:cacheDir withIntermediateDirectories:YES attributes:nil error:nil];

        NSString *manPath = [cacheDir stringByAppendingPathComponent:@"aot_manifest.json"];
        NSMutableDictionary<NSString *, NSDictionary *> *existingMap = [NSMutableDictionary dictionary];
        NSData *oldData = [NSData dataWithContentsOfFile:manPath];
        NSDictionary *oldRoot = oldData ? [NSJSONSerialization JSONObjectWithData:oldData options:0 error:nil] : nil;
        if ([oldRoot isKindOfClass:NSDictionary.class] && [oldRoot[@"entries"] isKindOfClass:NSArray.class]) {
            for (NSDictionary *e in oldRoot[@"entries"]) {
                NSString *an = [e[@"assembly_name"] description];
                if (an.length) existingMap[an] = e;
            }
        }

        NSMutableArray<NSDictionary *> *newEntries = [NSMutableArray array];
        NSInteger compiled = 0;
        NSString *stopReason = nil;

        for (NSString *srcAbs in targets) {
            if (__atomic_load_n(&self->_cancelFlag, __ATOMIC_SEQ_CST) != 0) {
                stopReason = MCLoc(@"AOT 编译因升温或游戏启动被安全中止", @"AOT compilation cancelled safely due to thermal pressure or launch");
                break;
            }

            NSString *asmName = srcAbs.lastPathComponent;
            NSString *shaHex = [MCAotOptimizer sha256HexForFile:srcAbs];
            NSString *srcRel = [srcAbs hasPrefix:gameDir]
                ? [[srcAbs substringFromIndex:gameDir.length] stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"/"]]
                : asmName;
            NSString *aotName = [NSString stringWithFormat:@"%@.aot.dylib", asmName];
            NSString *aotRel = [@"AOTCache" stringByAppendingPathComponent:aotName];
            NSString *aotFinal = [cacheDir stringByAppendingPathComponent:aotName];

            NSDictionary *prev = existingMap[asmName];
            if (prev && shaHex.length &&
                [[prev[@"source_sha256"] description] caseInsensitiveCompare:shaHex] == NSOrderedSame &&
                [fm fileExistsAtPath:aotFinal]) {
                [newEntries addObject:prev];
                continue;
            }

            NSString *tmpOut = [cacheDir stringByAppendingPathComponent:
                                [NSString stringWithFormat:@"%@.signing_tmp_%@", aotName, NSUUID.UUID.UUIDString]];
            char errBuf[512] = "";
            int32_t crc = compileFn(srcAbs.fileSystemRepresentation,
                                    tmpOut.fileSystemRepresentation,
                                    2,
                                    &self->_cancelFlag,
                                    errBuf,
                                    sizeof(errBuf));
            if (crc != MACHBOX_MONO_AOT_OK) {
                unlink(tmpOut.fileSystemRepresentation);
                stopReason = errBuf[0]
                    ? @(errBuf)
                    : MCLoc(@"进程内 AOT 编译中止", @"In-process AOT compile aborted");
                break;
            }

            uint64_t oldIno = 0, newIno = 0;
            char signWhy[256] = "";
            int srcCode = mc_sign_new_inode_atomic(tmpOut.fileSystemRepresentation,
                                                   aotFinal.fileSystemRepresentation,
                                                   aotName.UTF8String,
                                                   signTeamStr.UTF8String,
                                                   key,
                                                   chain,
                                                   &oldIno,
                                                   &newIno,
                                                   signWhy,
                                                   sizeof(signWhy));
            if (srcCode != 0) {
                unlink(tmpOut.fileSystemRepresentation);
                stopReason = [NSString stringWithFormat:MCLoc(@"AOT 新 Inode 签名失败: %s", @"AOT new-inode signing failed: %s"), signWhy];
                break;
            }

            compiled++;
            [newEntries addObject:@{
                @"assembly_name": asmName,
                @"source_dll_rel": srcRel,
                @"source_sha256": shaHex ?: @"",
                @"aot_dylib_rel": aotRel,
                @"aot_symbol_name": [MCAotOptimizer sanitizedAotSymbolForAssembly:asmName],
                @"opt_level": @2,
                @"signed_team": signTeamStr,
            }];
        }

        [MCAotOptimizer writeManifest:@{@"schema_version": @1, @"entries": newEntries} toPath:manPath];

        CFRelease(key);
        CFRelease(chain);
        dlclose(handle);
        self.running = NO;

        if (stopReason.length && compiled == 0) {
            finish(NO, 0, stopReason);
        } else {
            NSString *okMsg = [NSString stringWithFormat:
                MCLoc(@"已完成 %ld 个热点程序集的 AOT 新 Inode 编译与签名（共 %lu 个已就绪）",
                      @"Compiled and new-inode signed %ld hotspot assemblies (%lu cached total)"),
                (long)compiled, (unsigned long)newEntries.count];
            finish(YES, compiled, okMsg);
        }
    });
}

@end
