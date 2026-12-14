// Persistent Metal PSO pipeline archive cache per game (MTLBinaryArchive).
// Writes immutable shard archives (shard_XXXX.bin) via fresh single-use MTLBinaryArchive
// instances on QOS_CLASS_UTILITY (since MTLBinaryArchive becomes single-shot after
// serializeToURL:), clears any carried-over macOS platform bit (0x80) in AIR MTLB slices,
// and attaches loaded shards to descriptor copies at PSO creation time.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <UIKit/UIKit.h>
#import <libkern/OSByteOrder.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <stdatomic.h>

static _Thread_local BOOL tInPSOHook;

static id<MTLDevice> gPSODevice;
static dispatch_queue_t gPSOQueue;
static pthread_mutex_t gStateMu = PTHREAD_MUTEX_INITIALIZER;

static NSString *gGameId;
static NSString *gCacheDir;
static NSString *gKeysPath;
static NSString *gShardsPath;
static NSString *gMetaPath;

// Loaded read-only shards and keys known to reside in them.
static NSMutableArray<id<MTLBinaryArchive>> *gReadArchives;
static NSMutableArray<NSString *> *gShardNames;
static NSMutableSet<NSNumber *> *gArchivedKeys;
static NSMutableSet<NSNumber *> *gQueuedKeys;

// Pending entries not yet written to a shard (accessed strictly on gPSOQueue).
typedef struct {
    BOOL compute;
    uint64_t key;
} ShimPSOEntryMeta;

static NSMutableArray<NSDictionary *> *gPendingEntries;
static NSUInteger gNextShardIndex;
static BOOL gDebounceScheduled;
static uint64_t gFlushGeneration;

static atomic_uint_fast64_t gConfigGen;
static atomic_uint_fast64_t gHits;
static atomic_uint_fast64_t gMisses;
static atomic_uint_fast64_t gAdded;
static atomic_uint_fast64_t gAddFailed;
static atomic_uint_fast64_t gFlushes;

static BOOL ShimPSOCacheEnabled(void) {
#if TARGET_OS_SIMULATOR
    return NO;
#endif
    const char *env = getenv("SHIM_PSO_CACHE");
    if (env && !strcmp(env, "0")) return NO;
    NSNumber *flag = NSBundle.mainBundle.infoDictionary[@"SHIMPSOCache"];
    if (flag && !flag.boolValue) return NO;
    return YES;
}

static NSString *ShimSanitizeGameId(NSString *raw) {
    if (!raw.length) return @"default";
    NSMutableString *out = [NSMutableString stringWithCapacity:raw.length];
    NSCharacterSet *ok = [NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"];
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar c = [raw characterAtIndex:i];
        [out appendString:[ok characterIsMember:c] ? [NSString stringWithCharacters:&c length:1] : @"_"];
    }
    return out.length ? out : @"default";
}

// Clear macOS platform bit (byte 5 bit 0x80) on all MTLB headers in a file (slices and embedded __metallib).
static BOOL ShimClearAllMTLBMacBits(NSMutableData *data) {
    uint8_t *b = data.mutableBytes;
    NSUInteger len = data.length;
    BOOL changed = NO;
    for (NSUInteger i = 0; i + 16 <= len; i++) {
        if (b[i] == 'M' && b[i + 1] == 'T' && b[i + 2] == 'L' && b[i + 3] == 'B' &&
            b[i + 4] == 0x01 && (b[i + 5] & 0x80) && b[i + 6] == 0x02 && b[i + 7] == 0x00) {
            b[i + 5] &= 0x7F;
            changed = YES;
        }
    }
    return changed;
}

static NSData *ShimStripMacFatSlice(NSData *raw) {
    if (raw.length < 28) return nil;
    const uint8_t *b = raw.bytes;
    uint32_t beMagic = OSReadBigInt32(b, 0);
    if (beMagic != 0xCBFEBABE && beMagic != 0xCAFEBABE) return nil;
    uint32_t nfat = OSReadBigInt32(b, 4);
    if (nfat == 0 || nfat > 16 || 8 + (NSUInteger)nfat * 20 > raw.length) return nil;

    NSMutableArray<NSDictionary *> *kept = [NSMutableArray new];
    for (uint32_t i = 0; i < nfat; i++) {
        uint32_t cpu = OSReadBigInt32(b, 8 + i * 20 + 0);
        uint32_t sub = OSReadBigInt32(b, 8 + i * 20 + 4);
        uint32_t off = OSReadBigInt32(b, 8 + i * 20 + 8);
        uint32_t sz = OSReadBigInt32(b, 8 + i * 20 + 12);
        uint32_t al = OSReadBigInt32(b, 8 + i * 20 + 16);
        if ((NSUInteger)off + (NSUInteger)sz > raw.length) continue;
        // Drop MacOS AIR slice (MTLB with bit 0x80 set).
        if (sz >= 16 && memcmp(b + off, "MTLB", 4) == 0 && (b[off + 5] & 0x80)) continue;
        NSMutableData *sliceData = [NSMutableData dataWithBytes:b + off length:sz];
        ShimClearAllMTLBMacBits(sliceData);
        [kept addObject:@{@"cpu": @(cpu), @"sub": @(sub), @"align": @(al), @"data": sliceData}];
    }
    if (!kept.count || kept.count == nfat) return nil;

    NSUInteger curOff = (8 + kept.count * 20 + 15) & ~15ULL;
    NSMutableData *out = [NSMutableData dataWithLength:curOff];
    uint8_t *ob = out.mutableBytes;
    OSWriteBigInt32(ob, 0, beMagic);
    OSWriteBigInt32(ob, 4, (uint32_t)kept.count);
    for (NSUInteger i = 0; i < kept.count; i++) {
        NSDictionary *entry = kept[i];
        NSData *sd = entry[@"data"];
        NSUInteger alPow = MIN((NSUInteger)[entry[@"align"] unsignedIntValue], 12);
        NSUInteger mask = (1ULL << alPow) - 1;
        curOff = (curOff + mask) & ~mask;
        if (curOff > out.length) [out increaseLengthBy:curOff - out.length];
        ob = out.mutableBytes;
        OSWriteBigInt32(ob, 8 + i * 20 + 0, [entry[@"cpu"] unsignedIntValue]);
        OSWriteBigInt32(ob, 8 + i * 20 + 4, [entry[@"sub"] unsignedIntValue]);
        OSWriteBigInt32(ob, 8 + i * 20 + 8, (uint32_t)curOff);
        OSWriteBigInt32(ob, 8 + i * 20 + 12, (uint32_t)sd.length);
        OSWriteBigInt32(ob, 8 + i * 20 + 16, [entry[@"align"] unsignedIntValue]);
        [out appendData:sd];
        curOff += sd.length;
    }
    return out;
}

static NSData *ShimExtractMachOSlice(NSData *raw) {
    if (raw.length < 28) return nil;
    const uint8_t *b = raw.bytes;
    uint32_t beMagic = OSReadBigInt32(b, 0);
    if (beMagic != 0xCBFEBABE && beMagic != 0xCAFEBABE) return nil;
    uint32_t nfat = OSReadBigInt32(b, 4);
    for (uint32_t i = 0; i < nfat && 8 + (NSUInteger)(i + 1) * 20 <= raw.length; i++) {
        uint32_t off = OSReadBigInt32(b, 8 + i * 20 + 8);
        uint32_t sz = OSReadBigInt32(b, 8 + i * 20 + 12);
        if ((NSUInteger)off + (NSUInteger)sz <= raw.length && sz >= 16 &&
            memcmp(b + off, "\xCF\xFA\xED\xFE", 4) == 0) {
            NSMutableData *slice = [NSMutableData dataWithBytes:b + off length:sz];
            ShimClearAllMTLBMacBits(slice);
            return slice;
        }
    }
    return nil;
}

static id<MTLBinaryArchive> ShimOpenShardWithSanitize(id<MTLDevice> dev, NSString *shardPath, NSError **outErr) {
    MTLBinaryArchiveDescriptor *rbd = [MTLBinaryArchiveDescriptor new];
    rbd.url = [NSURL fileURLWithPath:shardPath];
    id<MTLBinaryArchive> a = [dev newBinaryArchiveWithDescriptor:rbd error:outErr];
    if (a) return a;

    NSData *orig = [NSData dataWithContentsOfFile:shardPath];
    if (!orig.length) return nil;

    NSMutableData *patAll = [orig mutableCopy];
    if (ShimClearAllMTLBMacBits(patAll) && [patAll writeToFile:shardPath atomically:YES]) {
        a = [dev newBinaryArchiveWithDescriptor:rbd error:outErr];
        if (a) { NSLog(@"SHIM PSO shard loaded via all-MTLB bit sanitize (%@)", shardPath.lastPathComponent); return a; }
    }

    NSData *stripped = ShimStripMacFatSlice(orig);
    if (stripped.length && [stripped writeToFile:shardPath atomically:YES]) {
        a = [dev newBinaryArchiveWithDescriptor:rbd error:outErr];
        if (a) { NSLog(@"SHIM PSO shard loaded via stripped fat slice (%@)", shardPath.lastPathComponent); return a; }
    }

    NSData *machoOnly = ShimExtractMachOSlice(orig);
    if (machoOnly.length && [machoOnly writeToFile:shardPath atomically:YES]) {
        a = [dev newBinaryArchiveWithDescriptor:rbd error:outErr];
        if (a) { NSLog(@"SHIM PSO shard loaded via thin GPU Mach-O slice (%@)", shardPath.lastPathComponent); return a; }
    }

    return nil;
}

// MARK: 64-bit FNV-1a descriptor hashing

static inline uint64_t FNVBytes(uint64_t h, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    for (size_t i = 0; i < len; i++) {
        h ^= p[i];
        h *= 1099511628211ULL;
    }
    return h;
}

static inline uint64_t FNVU64(uint64_t h, uint64_t v) {
    return FNVBytes(h, &v, sizeof(v));
}

static inline uint64_t FNVStr(uint64_t h, NSString *s) {
    if (!s.length) return FNVU64(h, 0);
    const char *utf = s.UTF8String;
    if (!utf) return FNVU64(h, 0);
    return FNVBytes(h, utf, strlen(utf) + 1);
}

static uint64_t ShimHashRenderDesc(MTLRenderPipelineDescriptor *d) {
    uint64_t h = 14695981039346656037ULL;
    h = FNVU64(h, 'R');
    h = FNVStr(h, d.vertexFunction.name);
    h = FNVStr(h, d.fragmentFunction.name);
    h = FNVU64(h, (uint64_t)d.rasterSampleCount);
    h = FNVU64(h, (uint64_t)d.depthAttachmentPixelFormat);
    h = FNVU64(h, (uint64_t)d.stencilAttachmentPixelFormat);
    h = FNVU64(h, (uint64_t)d.inputPrimitiveTopology);
    h = FNVU64(h, d.alphaToCoverageEnabled ? 1 : 0);
    h = FNVU64(h, d.alphaToOneEnabled ? 1 : 0);
    h = FNVU64(h, d.rasterizationEnabled ? 1 : 0);

    MTLRenderPipelineColorAttachmentDescriptorArray *ca = d.colorAttachments;
    for (NSUInteger i = 0; i < 8; i++) {
        MTLRenderPipelineColorAttachmentDescriptor *a = ca[i];
        if (!a || a.pixelFormat == MTLPixelFormatInvalid) continue;
        h = FNVU64(h, 0xA000ULL + i);
        h = FNVU64(h, (uint64_t)a.pixelFormat);
        h = FNVU64(h, a.blendingEnabled ? 1 : 0);
        h = FNVU64(h, (uint64_t)a.rgbBlendOperation);
        h = FNVU64(h, (uint64_t)a.alphaBlendOperation);
        h = FNVU64(h, (uint64_t)a.sourceRGBBlendFactor);
        h = FNVU64(h, (uint64_t)a.destinationRGBBlendFactor);
        h = FNVU64(h, (uint64_t)a.sourceAlphaBlendFactor);
        h = FNVU64(h, (uint64_t)a.destinationAlphaBlendFactor);
        h = FNVU64(h, (uint64_t)a.writeMask);
    }

    MTLVertexDescriptor *vd = d.vertexDescriptor;
    if (vd) {
        for (NSUInteger i = 0; i < 31; i++) {
            MTLVertexAttributeDescriptor *attr = vd.attributes[i];
            if (!attr || attr.format == MTLVertexFormatInvalid) continue;
            h = FNVU64(h, 0xB000ULL + i);
            h = FNVU64(h, (uint64_t)attr.format);
            h = FNVU64(h, (uint64_t)attr.offset);
            h = FNVU64(h, (uint64_t)attr.bufferIndex);
        }
        for (NSUInteger i = 0; i < 31; i++) {
            MTLVertexBufferLayoutDescriptor *lay = vd.layouts[i];
            if (!lay || lay.stride == 0) continue;
            h = FNVU64(h, 0xC000ULL + i);
            h = FNVU64(h, (uint64_t)lay.stride);
            h = FNVU64(h, (uint64_t)lay.stepFunction);
            h = FNVU64(h, (uint64_t)lay.stepRate);
        }
    }
    return h;
}

static uint64_t ShimHashComputeDesc(MTLComputePipelineDescriptor *d) {
    uint64_t h = 14695981039346656037ULL;
    h = FNVU64(h, 'C');
    h = FNVStr(h, d.computeFunction.name);
    h = FNVU64(h, d.threadGroupSizeIsMultipleOfThreadExecutionWidth ? 1 : 0);
    h = FNVU64(h, (uint64_t)d.maxTotalThreadsPerThreadgroup);
    return h;
}

// MARK: Disk persistence (executed on gPSOQueue)

static NSMutableSet<NSNumber *> *ShimLoadKeysFile(NSString *path) {
    NSMutableSet<NSNumber *> *set = [NSMutableSet new];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!text.length) return set;
    for (NSString *line in [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        if (!line.length) continue;
        unsigned long long v = strtoull(line.UTF8String, NULL, 16);
        if (v != 0 || [line isEqualToString:@"0"] || [line isEqualToString:@"0000000000000000"]) {
            [set addObject:@(v)];
        }
    }
    return set;
}

static BOOL ShimWriteKeysFile(NSSet<NSNumber *> *keys, NSString *path) {
    NSArray<NSNumber *> *sorted = [keys.allObjects sortedArrayUsingSelector:@selector(compare:)];
    NSMutableString *s = [NSMutableString stringWithCapacity:sorted.count * 17];
    for (NSNumber *n in sorted) {
        [s appendFormat:@"%016llx\n", n.unsignedLongLongValue];
    }
    return [s writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static BOOL ShimSerializeEntriesToPath(NSArray<NSDictionary *> *entries, NSString *outPath, NSError **outErr) {
    MTLBinaryArchiveDescriptor *bd = [MTLBinaryArchiveDescriptor new];
    id<MTLBinaryArchive> arch = [gPSODevice newBinaryArchiveWithDescriptor:bd error:outErr];
    if (!arch) return NO;

    NSUInteger count = 0;
    for (NSDictionary *item in entries) {
        id d = item[@"desc"];
        BOOL isCompute = [item[@"compute"] boolValue];
        NSError *addErr = nil;
        BOOL ok = isCompute
            ? [arch addComputePipelineFunctionsWithDescriptor:(MTLComputePipelineDescriptor *)d error:&addErr]
            : [arch addRenderPipelineFunctionsWithDescriptor:(MTLRenderPipelineDescriptor *)d error:&addErr];
        if (ok) {
            count++;
        } else if (atomic_fetch_add(&gAddFailed, 1) < 5) {
            NSLog(@"SHIM PSO add %s skipped game=%@: %@", isCompute ? "compute" : "render", gGameId, addErr);
        }
    }
    if (!count) return NO;

    [NSFileManager.defaultManager removeItemAtPath:outPath error:nil];
    return [arch serializeToURL:[NSURL fileURLWithPath:outPath] error:outErr];
}

static void ShimPSOFlushOnQueue(void) {
    if (!gPendingEntries.count || !gPSODevice || !gCacheDir.length) return;
    NSArray<NSDictionary *> *batch = [gPendingEntries copy];
    [gPendingEntries removeAllObjects];

    NSString *shardName = [NSString stringWithFormat:@"shard_%04lu.bin", (unsigned long)(++gNextShardIndex)];
    NSString *shardPath = [gCacheDir stringByAppendingPathComponent:shardName];
    NSString *tmpPath = [shardPath stringByAppendingString:@".tmp"];

    tInPSOHook = YES;
    NSError *err = nil;
    BOOL serOk = ShimSerializeEntriesToPath(batch, tmpPath, &err);
    if (!serOk) {
        [NSFileManager.defaultManager removeItemAtPath:tmpPath error:nil];
        tInPSOHook = NO;
        gNextShardIndex--;
        // OpenGL->GLES (AppleMetalGLRenderer) internal pipelines produce no archivable functions and
        // MTLBinaryArchive reports "Nothing to serialize"; that's expected, not a failure — log once only.
        BOOL nothing = err && [err.domain isEqualToString:MTLBinaryArchiveDomain] && err.code == 3;
        static _Atomic int sNothingLogged = 0;
        if (!nothing) {
            NSLog(@"SHIM PSO serialize FAILED game=%@ (batch=%lu): %@", gGameId, (unsigned long)batch.count, err);
        } else if (atomic_fetch_add(&sNothingLogged, 1) == 0) {
            NSLog(@"SHIM PSO nothing archivable game=%@ (GL bridge / non-archivable pipelines); suppressing further notices", gGameId);
        }
        return;
    }

    [NSFileManager.defaultManager removeItemAtPath:shardPath error:nil];
    NSError *mvErr = nil;
    if (![NSFileManager.defaultManager moveItemAtPath:tmpPath toPath:shardPath error:&mvErr]) {
        [NSFileManager.defaultManager removeItemAtPath:tmpPath error:nil];
        tInPSOHook = NO;
        NSLog(@"SHIM PSO move FAILED game=%@: %@", gGameId, mvErr);
        return;
    }

    NSError *reopenErr = nil;
    id<MTLBinaryArchive> loadedShard = ShimOpenShardWithSanitize(gPSODevice, shardPath, &reopenErr);
    tInPSOHook = NO;

    if (!loadedShard) {
        [NSFileManager.defaultManager removeItemAtPath:shardPath error:nil];
        NSLog(@"SHIM PSO reload shard %@ FAILED game=%@: %@", shardName, gGameId, reopenErr);
        return;
    }

    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:shardPath error:nil];
    unsigned long long shardBytes = [attrs[NSFileSize] unsignedLongLongValue];

    pthread_mutex_lock(&gStateMu);
    [gReadArchives addObject:loadedShard];
    [gShardNames addObject:shardName];
    for (NSDictionary *item in batch) {
        [gArchivedKeys addObject:item[@"key"]];
    }
    NSSet<NSNumber *> *keysSnapshot = [gArchivedKeys copy];
    NSArray<NSString *> *shardsSnapshot = [gShardNames copy];
    pthread_mutex_unlock(&gStateMu);

    ShimWriteKeysFile(keysSnapshot, gKeysPath);
    [[shardsSnapshot componentsJoinedByString:@"\n"] writeToFile:gShardsPath atomically:YES encoding:NSUTF8StringEncoding error:nil];

    atomic_fetch_add(&gFlushes, 1);
    NSLog(@"SHIM PSO flush game=%@ shard=%@ entries=%lu total_keys=%lu hits=%llu misses=%llu added=%llu bytes=%llu",
          gGameId, shardName, (unsigned long)batch.count, (unsigned long)keysSnapshot.count,
          (unsigned long long)atomic_load(&gHits),
          (unsigned long long)atomic_load(&gMisses),
          (unsigned long long)atomic_load(&gAdded),
          shardBytes);
}

static void ShimPSOScheduleDebounceOnQueue(void) {
    if (gDebounceScheduled) return;
    gDebounceScheduled = YES;
    uint64_t flushGen = gFlushGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), gPSOQueue, ^{
        gDebounceScheduled = NO;
        if (flushGen != gFlushGeneration) return;
        ShimPSOFlushOnQueue();
    });
}

static BOOL ShimIsCacheableDescriptor(id desc, BOOL isCompute) {
    if (isCompute) {
        MTLComputePipelineDescriptor *cd = (MTLComputePipelineDescriptor *)desc;
        return cd.computeFunction.name.length > 0;
    }
    MTLRenderPipelineDescriptor *rd = (MTLRenderPipelineDescriptor *)desc;
    return rd.vertexFunction.name.length > 0;
}

static void ShimPSOEnqueueRecord(id desc, uint64_t key, BOOL isCompute) {
    if (!desc || !ShimIsCacheableDescriptor(desc, isCompute)) return;
    id recDesc = [desc copy];
    if (!recDesc) return;
    if ([recDesc respondsToSelector:@selector(setBinaryArchives:)]) {
        [recDesc setBinaryArchives:nil];
    }

    pthread_mutex_lock(&gStateMu);
    NSString *gameId = gGameId;
    if (!gameId.length) {
        pthread_mutex_unlock(&gStateMu);
        return;
    }
    NSNumber *keyObj = @(key);
    if ([gQueuedKeys containsObject:keyObj] || [gArchivedKeys containsObject:keyObj]) {
        pthread_mutex_unlock(&gStateMu);
        return;
    }
    [gQueuedKeys addObject:keyObj];
    uint64_t cfg = atomic_load(&gConfigGen);
    pthread_mutex_unlock(&gStateMu);

    dispatch_async(gPSOQueue, ^{
        if (cfg != atomic_load(&gConfigGen)) return;
        atomic_fetch_add(&gAdded, 1);
        [gPendingEntries addObject:@{@"desc": recDesc, @"compute": @(isCompute), @"key": @(key)}];
        if (gPendingEntries.count >= 64) {
            ShimPSOFlushOnQueue();
        } else {
            ShimPSOScheduleDebounceOnQueue();
        }
    });
}

// MARK: Configuration API (called by MacContainer before dlopen, or lazily)

__attribute__((visibility("default")))
void ShimPSOCacheConfigureGame(NSString *gameId) {
    if (!ShimPSOCacheEnabled()) {
        NSLog(@"SHIM PSO disabled");
        return;
    }
    if (!gPSODevice) gPSODevice = MTLCreateSystemDefaultDevice();
    if (!gPSODevice) return;
    if (!gPSOQueue) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        gPSOQueue = dispatch_queue_create("com.macosgametoios.shim.pso", attr);
    }

    NSString *sanitized = ShimSanitizeGameId(gameId);
    NSString *caches = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/PSOCache"];
    NSString *dir = [caches stringByAppendingPathComponent:sanitized];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];

    // Remove legacy pre-shard single archive if present.
    [NSFileManager.defaultManager removeItemAtPath:[dir stringByAppendingPathComponent:@"archive.metallib"] error:nil];

    NSString *keysPath = [dir stringByAppendingPathComponent:@"keys.txt"];
    NSString *shardsPath = [dir stringByAppendingPathComponent:@"shards.txt"];
    NSString *metaPath = [dir stringByAppendingPathComponent:@"meta.plist"];

    NSDictionary *curMeta = @{
        @"device": gPSODevice.name ?: @"",
        @"os": NSProcessInfo.processInfo.operatingSystemVersionString ?: @"",
    };
    NSDictionary *diskMeta = [NSDictionary dictionaryWithContentsOfFile:metaPath];
    if (diskMeta && (![diskMeta[@"device"] isEqual:curMeta[@"device"]] ||
                     ![diskMeta[@"os"] isEqual:curMeta[@"os"]])) {
        NSLog(@"SHIM PSO invalidating stale cache for %@ (device/OS changed)", sanitized);
        for (NSString *fn in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) {
            if ([fn hasSuffix:@".bin"] || [fn isEqualToString:@"keys.txt"] || [fn isEqualToString:@"shards.txt"]) {
                [NSFileManager.defaultManager removeItemAtPath:[dir stringByAppendingPathComponent:fn] error:nil];
            }
        }
    }
    [curMeta writeToFile:metaPath atomically:YES];

    NSMutableArray<id<MTLBinaryArchive>> *loadedArchives = [NSMutableArray new];
    NSMutableArray<NSString *> *loadedShardNames = [NSMutableArray new];
    NSString *shardsText = [NSString stringWithContentsOfFile:shardsPath encoding:NSUTF8StringEncoding error:nil];
    unsigned long long totalBytes = 0;
    NSUInteger maxShardIdx = 0;
    NSError *lastLoadErr = nil;

    for (NSString *name in [shardsText componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        if (!name.length) continue;
        NSString *p = [dir stringByAppendingPathComponent:name];
        if (![NSFileManager.defaultManager fileExistsAtPath:p]) continue;
        NSError *loadErr = nil;
        tInPSOHook = YES;
        id<MTLBinaryArchive> a = ShimOpenShardWithSanitize(gPSODevice, p, &loadErr);
        tInPSOHook = NO;
        unsigned long long bsz = [[NSFileManager.defaultManager attributesOfItemAtPath:p error:nil][NSFileSize] unsignedLongLongValue];
        if (a) {
            [loadedArchives addObject:a];
            [loadedShardNames addObject:name];
            totalBytes += bsz;
            unsigned long idx = 0;
            if (sscanf(name.UTF8String, "shard_%lu.bin", &idx) == 1 && idx > maxShardIdx) {
                maxShardIdx = idx;
            }
        } else {
            lastLoadErr = loadErr;
        }
    }

    NSMutableSet<NSNumber *> *loadedKeys = loadedArchives.count ? ShimLoadKeysFile(keysPath) : [NSMutableSet new];
    uint64_t nextGen = atomic_fetch_add(&gConfigGen, 1) + 1;
    atomic_store(&gHits, 0);
    atomic_store(&gMisses, 0);
    atomic_store(&gAdded, 0);
    atomic_store(&gAddFailed, 0);
    atomic_store(&gFlushes, 0);

    pthread_mutex_lock(&gStateMu);
    gGameId = sanitized;
    gCacheDir = dir;
    gKeysPath = keysPath;
    gShardsPath = shardsPath;
    gMetaPath = metaPath;
    gReadArchives = loadedArchives;
    gShardNames = loadedShardNames;
    gArchivedKeys = loadedKeys;
    gQueuedKeys = [loadedKeys mutableCopy];
    pthread_mutex_unlock(&gStateMu);

    dispatch_sync(gPSOQueue, ^{
        gFlushGeneration++;
        if (!gPendingEntries) gPendingEntries = [NSMutableArray new];
        [gPendingEntries removeAllObjects];
        gNextShardIndex = maxShardIdx;
        gDebounceScheduled = NO;
    });

    if (loadedArchives.count) {
        NSLog(@"SHIM PSO loaded game=%@ shards=%lu entries=%lu bytes=%llu archive=ok",
              sanitized, (unsigned long)loadedArchives.count, (unsigned long)loadedKeys.count, totalBytes);
    } else if (lastLoadErr) {
        NSLog(@"SHIM PSO loaded game=%@ shards=0 entries=0 bytes=0 archive=FAILED %@", sanitized, lastLoadErr);
    } else {
        NSLog(@"SHIM PSO cold start game=%@ dir=%@", sanitized, dir);
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (nextGen != atomic_load(&gConfigGen)) return;
        pthread_mutex_lock(&gStateMu);
        NSUInteger archivedCount = gArchivedKeys.count;
        NSUInteger shardCount = gReadArchives.count;
        NSString *gid = gGameId;
        pthread_mutex_unlock(&gStateMu);
        NSLog(@"SHIM PSO stats game=%@ hits=%llu misses=%llu added=%llu failed=%llu shards=%lu archived=%lu flushes=%llu",
              gid,
              (unsigned long long)atomic_load(&gHits),
              (unsigned long long)atomic_load(&gMisses),
              (unsigned long long)atomic_load(&gAdded),
              (unsigned long long)atomic_load(&gAddFailed),
              (unsigned long)shardCount,
              (unsigned long)archivedCount,
              (unsigned long long)atomic_load(&gFlushes));
    });
}

static void ShimPSOEnsureInit(void) {
    if (atomic_load(&gConfigGen) != 0) return;
    static pthread_mutex_t initMu = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&initMu);
    if (atomic_load(&gConfigGen) == 0) {
        NSString *fallbackId = NSBundle.mainBundle.bundleIdentifier ?: NSProcessInfo.processInfo.processName ?: @"standalone";
        ShimPSOCacheConfigureGame(fallbackId);
    }
    pthread_mutex_unlock(&initMu);
}

static void ShimPSOSnapshotArchives(NSArray<id<MTLBinaryArchive>> **outArchs, NSSet<NSNumber *> **outKeys) {
    pthread_mutex_lock(&gStateMu);
    if (outArchs) *outArchs = gReadArchives.count ? [gReadArchives copy] : nil;
    if (outKeys) *outKeys = [gArchivedKeys copy];
    pthread_mutex_unlock(&gStateMu);
}

static id ShimCopyDescWithArchives(id desc, NSArray<id<MTLBinaryArchive>> *archs) {
    if (!desc || !archs.count) return nil;
    id copy = [desc copy];
    if (!copy || ![copy respondsToSelector:@selector(setBinaryArchives:)]) return nil;
    NSArray *existing = [copy binaryArchives];
    NSMutableArray *merged = existing ? [existing mutableCopy] : [NSMutableArray new];
    for (id<MTLBinaryArchive> a in archs) {
        if (![merged containsObject:a]) [merged addObject:a];
    }
    [copy setBinaryArchives:merged];
    return copy;
}

static void ShimPSORecordOutcome(id desc, uint64_t key, BOOL isCompute,
                                 BOOL usedArchive, NSSet<NSNumber *> *archivedKeys) {
    if (usedArchive && [archivedKeys containsObject:@(key)]) {
        atomic_fetch_add(&gHits, 1);
    } else {
        atomic_fetch_add(&gMisses, 1);
        ShimPSOEnqueueRecord(desc, key, isCompute);
    }
}

// MARK: MTLDevice swizzles

typedef __attribute__((ns_returns_retained)) id (*ShimPSO_Render1_IMP)(id, SEL, MTLRenderPipelineDescriptor *, NSError **);
typedef __attribute__((ns_returns_retained)) id (*ShimPSO_RenderOpt_IMP)(id, SEL, MTLRenderPipelineDescriptor *, MTLPipelineOption, MTLAutoreleasedRenderPipelineReflection *, NSError **);
typedef __attribute__((ns_returns_retained)) id (*ShimPSO_ComputeOpt_IMP)(id, SEL, MTLComputePipelineDescriptor *, MTLPipelineOption, MTLAutoreleasedComputePipelineReflection *, NSError **);
typedef __attribute__((ns_returns_retained)) id (*ShimPSO_ComputeFn_IMP)(id, SEL, id<MTLFunction>, NSError **);
typedef __attribute__((ns_returns_retained)) id (*ShimPSO_ComputeFnOpt_IMP)(id, SEL, id<MTLFunction>, MTLPipelineOption, MTLAutoreleasedComputePipelineReflection *, NSError **);
typedef void (*ShimPSO_RenderAsync1_IMP)(id, SEL, MTLRenderPipelineDescriptor *, MTLNewRenderPipelineStateCompletionHandler);
typedef void (*ShimPSO_RenderAsyncOpt_IMP)(id, SEL, MTLRenderPipelineDescriptor *, MTLPipelineOption, MTLNewRenderPipelineStateWithReflectionCompletionHandler);

static IMP gOrigRender1, gOrigRenderOpt, gOrigComputeOpt, gOrigComputeFn, gOrigComputeFnOpt;
static IMP gOrigRenderAsync1, gOrigRenderAsyncOpt;

static id<MTLRenderPipelineState> ShimNewRenderPSO1(id self, SEL _cmd,
                                                    MTLRenderPipelineDescriptor *desc,
                                                    NSError **error) NS_RETURNS_RETAINED;
static void ShimSanitizeRenderPSODesc(id<MTLDevice> dev, MTLRenderPipelineDescriptor *desc) {
    if (!desc) return;
    if ((NSUInteger)desc.depthAttachmentPixelFormat == 255) {
        desc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    }
    if ((NSUInteger)desc.stencilAttachmentPixelFormat == 255) {
        desc.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    }
    NSUInteger rsc = desc.rasterSampleCount;
    if (rsc > 1 && dev && ![dev supportsTextureSampleCount:rsc]) {
        NSUInteger clamped = [dev supportsTextureSampleCount:4] ? 4 : ([dev supportsTextureSampleCount:2] ? 2 : 1);
        desc.rasterSampleCount = clamped;
    }
}

static void ShimLogRenderPSOFailureIfNeeded(MTLRenderPipelineDescriptor *desc, NSError *err) {
    if (!desc) return;
    static int failLogged = 0;
    if (failLogged < 8) {
        failLogged++;
        NSLog(@"SHIM PSO render pipeline FAILED (label=%@ rsc=%lu depth=%lu stencil=%lu err=%@)",
              desc.label ?: @"", (unsigned long)desc.rasterSampleCount,
              (unsigned long)desc.depthAttachmentPixelFormat,
              (unsigned long)desc.stencilAttachmentPixelFormat,
              err ?: @"unknown");
    }
}

static id<MTLRenderPipelineState> ShimNewRenderPSO1(id self, SEL _cmd,
                                                    MTLRenderPipelineDescriptor *desc,
                                                    NSError **error) {
    ShimSanitizeRenderPSODesc((id<MTLDevice>)self, desc);
    if (tInPSOHook || !ShimPSOCacheEnabled() || !desc) {
        NSError *localErr = nil;
        id<MTLRenderPipelineState> p = ((ShimPSO_Render1_IMP)gOrigRender1)(self, _cmd, desc, &localErr);
        if (!p) ShimLogRenderPSOFailureIfNeeded(desc, localErr);
        if (error) *error = localErr;
        return p;
    }
    ShimPSOEnsureInit();
    NSArray<id<MTLBinaryArchive>> *readArchs = nil;
    NSSet<NSNumber *> *archivedKeys = nil;
    ShimPSOSnapshotArchives(&readArchs, &archivedKeys);

    id<MTLRenderPipelineState> pso = nil;
    NSError *localErr = nil;
    MTLRenderPipelineDescriptor *attached = readArchs.count ? ShimCopyDescWithArchives(desc, readArchs) : nil;
    tInPSOHook = YES;
    if (attached) {
        NSError *archErr = nil;
        pso = ((ShimPSO_Render1_IMP)gOrigRender1)(self, _cmd, attached, &archErr);
        if (!pso) {
            pso = ((ShimPSO_Render1_IMP)gOrigRender1)(self, _cmd, desc, &localErr);
            attached = nil;
        }
    } else {
        pso = ((ShimPSO_Render1_IMP)gOrigRender1)(self, _cmd, desc, &localErr);
    }
    tInPSOHook = NO;

    if (pso) {
        ShimPSORecordOutcome(desc, ShimHashRenderDesc(desc), NO, attached != nil, archivedKeys);
    } else {
        ShimLogRenderPSOFailureIfNeeded(desc, localErr);
    }
    if (error) *error = localErr;
    return pso;
}

static id<MTLRenderPipelineState> ShimNewRenderPSOOpt(id self, SEL _cmd,
                                                      MTLRenderPipelineDescriptor *desc,
                                                      MTLPipelineOption options,
                                                      MTLAutoreleasedRenderPipelineReflection *reflection,
                                                      NSError **error) NS_RETURNS_RETAINED;
static id<MTLRenderPipelineState> ShimNewRenderPSOOpt(id self, SEL _cmd,
                                                      MTLRenderPipelineDescriptor *desc,
                                                      MTLPipelineOption options,
                                                      MTLAutoreleasedRenderPipelineReflection *reflection,
                                                      NSError **error) {
    ShimSanitizeRenderPSODesc((id<MTLDevice>)self, desc);
    if (tInPSOHook || !ShimPSOCacheEnabled() || !desc) {
        NSError *localErr = nil;
        id<MTLRenderPipelineState> p = ((ShimPSO_RenderOpt_IMP)gOrigRenderOpt)(self, _cmd, desc, options, reflection, &localErr);
        if (!p) ShimLogRenderPSOFailureIfNeeded(desc, localErr);
        if (error) *error = localErr;
        return p;
    }
    ShimPSOEnsureInit();
    NSArray<id<MTLBinaryArchive>> *readArchs = nil;
    NSSet<NSNumber *> *archivedKeys = nil;
    ShimPSOSnapshotArchives(&readArchs, &archivedKeys);

    id<MTLRenderPipelineState> pso = nil;
    NSError *localErr = nil;
    MTLRenderPipelineDescriptor *attached = readArchs.count ? ShimCopyDescWithArchives(desc, readArchs) : nil;
    tInPSOHook = YES;
    if (attached) {
        NSError *archErr = nil;
        pso = ((ShimPSO_RenderOpt_IMP)gOrigRenderOpt)(self, _cmd, attached, options, reflection, &archErr);
        if (!pso) {
            pso = ((ShimPSO_RenderOpt_IMP)gOrigRenderOpt)(self, _cmd, desc, options, reflection, &localErr);
            attached = nil;
        }
    } else {
        pso = ((ShimPSO_RenderOpt_IMP)gOrigRenderOpt)(self, _cmd, desc, options, reflection, &localErr);
    }
    tInPSOHook = NO;

    if (pso) {
        ShimPSORecordOutcome(desc, ShimHashRenderDesc(desc), NO, attached != nil, archivedKeys);
    } else {
        ShimLogRenderPSOFailureIfNeeded(desc, localErr);
    }
    if (error) *error = localErr;
    return pso;
}

static id<MTLComputePipelineState> ShimNewComputePSOOpt(id self, SEL _cmd,
                                                        MTLComputePipelineDescriptor *desc,
                                                        MTLPipelineOption options,
                                                        MTLAutoreleasedComputePipelineReflection *reflection,
                                                        NSError **error) NS_RETURNS_RETAINED;
static id<MTLComputePipelineState> ShimNewComputePSOOpt(id self, SEL _cmd,
                                                        MTLComputePipelineDescriptor *desc,
                                                        MTLPipelineOption options,
                                                        MTLAutoreleasedComputePipelineReflection *reflection,
                                                        NSError **error) {
    if (tInPSOHook || !ShimPSOCacheEnabled() || !desc) {
        return ((ShimPSO_ComputeOpt_IMP)gOrigComputeOpt)(self, _cmd, desc, options, reflection, error);
    }
    ShimPSOEnsureInit();
    NSArray<id<MTLBinaryArchive>> *readArchs = nil;
    NSSet<NSNumber *> *archivedKeys = nil;
    ShimPSOSnapshotArchives(&readArchs, &archivedKeys);

    id<MTLComputePipelineState> pso = nil;
    MTLComputePipelineDescriptor *attached = readArchs.count ? ShimCopyDescWithArchives(desc, readArchs) : nil;
    tInPSOHook = YES;
    if (attached) {
        NSError *archErr = nil;
        pso = ((ShimPSO_ComputeOpt_IMP)gOrigComputeOpt)(self, _cmd, attached, options, reflection, &archErr);
        if (!pso) {
            pso = ((ShimPSO_ComputeOpt_IMP)gOrigComputeOpt)(self, _cmd, desc, options, reflection, error);
            attached = nil;
        }
    } else {
        pso = ((ShimPSO_ComputeOpt_IMP)gOrigComputeOpt)(self, _cmd, desc, options, reflection, error);
    }
    tInPSOHook = NO;

    if (pso) {
        ShimPSORecordOutcome(desc, ShimHashComputeDesc(desc), YES, attached != nil, archivedKeys);
    }
    return pso;
}

static id<MTLComputePipelineState> ShimNewComputePSOFn(id self, SEL _cmd,
                                                       id<MTLFunction> fn,
                                                       NSError **error) NS_RETURNS_RETAINED;
static id<MTLComputePipelineState> ShimNewComputePSOFn(id self, SEL _cmd,
                                                       id<MTLFunction> fn,
                                                       NSError **error) {
    if (tInPSOHook || !ShimPSOCacheEnabled() || !fn) {
        return ((ShimPSO_ComputeFn_IMP)gOrigComputeFn)(self, _cmd, fn, error);
    }
    ShimPSOEnsureInit();
    NSArray<id<MTLBinaryArchive>> *readArchs = nil;
    NSSet<NSNumber *> *archivedKeys = nil;
    ShimPSOSnapshotArchives(&readArchs, &archivedKeys);

    MTLComputePipelineDescriptor *desc = [MTLComputePipelineDescriptor new];
    desc.computeFunction = fn;

    id<MTLComputePipelineState> pso = nil;
    BOOL usedArch = NO;
    tInPSOHook = YES;
    if (readArchs.count && gOrigComputeOpt) {
        desc.binaryArchives = readArchs;
        NSError *archErr = nil;
        pso = ((ShimPSO_ComputeOpt_IMP)gOrigComputeOpt)(
            self, @selector(newComputePipelineStateWithDescriptor:options:reflection:error:),
            desc, MTLPipelineOptionNone, nil, &archErr);
        desc.binaryArchives = nil;
        usedArch = (pso != nil);
    }
    if (!pso) {
        pso = ((ShimPSO_ComputeFn_IMP)gOrigComputeFn)(self, _cmd, fn, error);
    }
    tInPSOHook = NO;

    if (pso) {
        ShimPSORecordOutcome(desc, ShimHashComputeDesc(desc), YES, usedArch, archivedKeys);
    }
    return pso;
}

static id<MTLComputePipelineState> ShimNewComputePSOFnOpt(id self, SEL _cmd,
                                                          id<MTLFunction> fn,
                                                          MTLPipelineOption options,
                                                          MTLAutoreleasedComputePipelineReflection *reflection,
                                                          NSError **error) NS_RETURNS_RETAINED;
static id<MTLComputePipelineState> ShimNewComputePSOFnOpt(id self, SEL _cmd,
                                                          id<MTLFunction> fn,
                                                          MTLPipelineOption options,
                                                          MTLAutoreleasedComputePipelineReflection *reflection,
                                                          NSError **error) {
    if (tInPSOHook || !ShimPSOCacheEnabled() || !fn) {
        return ((ShimPSO_ComputeFnOpt_IMP)gOrigComputeFnOpt)(self, _cmd, fn, options, reflection, error);
    }
    ShimPSOEnsureInit();
    NSArray<id<MTLBinaryArchive>> *readArchs = nil;
    NSSet<NSNumber *> *archivedKeys = nil;
    ShimPSOSnapshotArchives(&readArchs, &archivedKeys);

    MTLComputePipelineDescriptor *desc = [MTLComputePipelineDescriptor new];
    desc.computeFunction = fn;

    id<MTLComputePipelineState> pso = nil;
    BOOL usedArch = NO;
    tInPSOHook = YES;
    if (readArchs.count && gOrigComputeOpt) {
        desc.binaryArchives = readArchs;
        NSError *archErr = nil;
        pso = ((ShimPSO_ComputeOpt_IMP)gOrigComputeOpt)(
            self, @selector(newComputePipelineStateWithDescriptor:options:reflection:error:),
            desc, options, reflection, &archErr);
        desc.binaryArchives = nil;
        usedArch = (pso != nil);
    }
    if (!pso) {
        pso = ((ShimPSO_ComputeFnOpt_IMP)gOrigComputeFnOpt)(self, _cmd, fn, options, reflection, error);
    }
    tInPSOHook = NO;

    if (pso) {
        ShimPSORecordOutcome(desc, ShimHashComputeDesc(desc), YES, usedArch, archivedKeys);
    }
    return pso;
}

static void ShimNewRenderPSOAsync1(id self, SEL _cmd,
                                   MTLRenderPipelineDescriptor *desc,
                                   MTLNewRenderPipelineStateCompletionHandler handler) {
    ShimSanitizeRenderPSODesc((id<MTLDevice>)self, desc);
    if (tInPSOHook || !ShimPSOCacheEnabled() || !desc || !handler) {
        ((ShimPSO_RenderAsync1_IMP)gOrigRenderAsync1)(self, _cmd, desc, handler);
        return;
    }
    ShimPSOEnsureInit();
    NSArray<id<MTLBinaryArchive>> *readArchs = nil;
    NSSet<NSNumber *> *archivedKeys = nil;
    ShimPSOSnapshotArchives(&readArchs, &archivedKeys);
    uint64_t key = ShimHashRenderDesc(desc);
    MTLRenderPipelineDescriptor *recDesc = [desc copy];
    MTLRenderPipelineDescriptor *attached = readArchs.count ? ShimCopyDescWithArchives(desc, readArchs) : nil;

    MTLNewRenderPipelineStateCompletionHandler wrapped = ^(id<MTLRenderPipelineState> pso, NSError *err) {
        if (pso) {
            ShimPSORecordOutcome(recDesc, key, NO, attached != nil, archivedKeys);
        } else if (attached) {
            tInPSOHook = YES;
            ((ShimPSO_RenderAsync1_IMP)gOrigRenderAsync1)(self, _cmd, recDesc, ^(id<MTLRenderPipelineState> pso2, NSError *err2) {
                if (pso2) ShimPSORecordOutcome(recDesc, key, NO, NO, archivedKeys);
                handler(pso2, err2);
            });
            tInPSOHook = NO;
            return;
        }
        handler(pso, err);
    };

    tInPSOHook = YES;
    ((ShimPSO_RenderAsync1_IMP)gOrigRenderAsync1)(self, _cmd, attached ?: desc, wrapped);
    tInPSOHook = NO;
}

static void ShimNewRenderPSOAsyncOpt(id self, SEL _cmd,
                                     MTLRenderPipelineDescriptor *desc,
                                     MTLPipelineOption options,
                                     MTLNewRenderPipelineStateWithReflectionCompletionHandler handler) {
    ShimSanitizeRenderPSODesc((id<MTLDevice>)self, desc);
    if (tInPSOHook || !ShimPSOCacheEnabled() || !desc || !handler) {
        ((ShimPSO_RenderAsyncOpt_IMP)gOrigRenderAsyncOpt)(self, _cmd, desc, options, handler);
        return;
    }
    ShimPSOEnsureInit();
    NSArray<id<MTLBinaryArchive>> *readArchs = nil;
    NSSet<NSNumber *> *archivedKeys = nil;
    ShimPSOSnapshotArchives(&readArchs, &archivedKeys);
    uint64_t key = ShimHashRenderDesc(desc);
    MTLRenderPipelineDescriptor *recDesc = [desc copy];
    MTLRenderPipelineDescriptor *attached = readArchs.count ? ShimCopyDescWithArchives(desc, readArchs) : nil;

    MTLNewRenderPipelineStateWithReflectionCompletionHandler wrapped =
        ^(id<MTLRenderPipelineState> pso, MTLRenderPipelineReflection *refl, NSError *err) {
        if (pso) {
            ShimPSORecordOutcome(recDesc, key, NO, attached != nil, archivedKeys);
        } else if (attached) {
            tInPSOHook = YES;
            ((ShimPSO_RenderAsyncOpt_IMP)gOrigRenderAsyncOpt)(self, _cmd, recDesc, options,
                ^(id<MTLRenderPipelineState> pso2, MTLRenderPipelineReflection *refl2, NSError *err2) {
                if (pso2) ShimPSORecordOutcome(recDesc, key, NO, NO, archivedKeys);
                handler(pso2, refl2, err2);
            });
            tInPSOHook = NO;
            return;
        }
        handler(pso, refl, err);
    };

    tInPSOHook = YES;
    ((ShimPSO_RenderAsyncOpt_IMP)gOrigRenderAsyncOpt)(self, _cmd, attached ?: desc, options, wrapped);
    tInPSOHook = NO;
}

static void ShimPSOBoundedFlushOnLifecycle(void) {
    if (!gPSOQueue) return;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(gPSOQueue, ^{
        ShimPSOFlushOnQueue();
        dispatch_semaphore_signal(sem);
    });
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)));
}

static IMP SwapPSO(Class c, SEL s, IMP imp) {
    Method m = class_getInstanceMethod(c, s);
    return m ? method_setImplementation(m, imp) : NULL;
}

__attribute__((constructor)) static void ShimPSOCacheInit(void) {
    if ([NSBundle.mainBundle.infoDictionary[@"SHIMNoEarlyMetal"] boolValue]) return;
    if (!ShimPSOCacheEnabled()) return;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) return;
    gPSODevice = dev;
    if (!gPSOQueue) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        gPSOQueue = dispatch_queue_create("com.macosgametoios.shim.pso", attr);
    }

    Class dc = object_getClass(dev);
    gOrigRender1 = SwapPSO(dc, @selector(newRenderPipelineStateWithDescriptor:error:), (IMP)ShimNewRenderPSO1);
    gOrigRenderOpt = SwapPSO(dc, @selector(newRenderPipelineStateWithDescriptor:options:reflection:error:), (IMP)ShimNewRenderPSOOpt);
    gOrigComputeOpt = SwapPSO(dc, @selector(newComputePipelineStateWithDescriptor:options:reflection:error:), (IMP)ShimNewComputePSOOpt);
    gOrigComputeFn = SwapPSO(dc, @selector(newComputePipelineStateWithFunction:error:), (IMP)ShimNewComputePSOFn);
    gOrigComputeFnOpt = SwapPSO(dc, @selector(newComputePipelineStateWithFunction:options:reflection:error:), (IMP)ShimNewComputePSOFnOpt);
    gOrigRenderAsync1 = SwapPSO(dc, @selector(newRenderPipelineStateWithDescriptor:completionHandler:), (IMP)ShimNewRenderPSOAsync1);
    gOrigRenderAsyncOpt = SwapPSO(dc, @selector(newRenderPipelineStateWithDescriptor:options:completionHandler:), (IMP)ShimNewRenderPSOAsyncOpt);

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n) {
        ShimPSOBoundedFlushOnLifecycle();
    }];
    [nc addObserverForName:UIApplicationWillTerminateNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n) {
        ShimPSOBoundedFlushOnLifecycle();
    }];
}
