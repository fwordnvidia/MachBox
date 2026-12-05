// Chunked file-backed memory overflow for large anonymous writable mappings.
// Based on S2Arm's vawin.c empirical finding: dirty pages in an unlinked MAP_SHARED
// temporary file live in the kernel vnode page cache and do not count toward iOS's
// phys_footprint Jetsam limit, while staying dormant (MAP_ANON) until headroom tightens.
#import <Foundation/Foundation.h>
#import <TargetConditionals.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <pthread.h>
#import <stdint.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/mman.h>
#import <unistd.h>
#ifdef __IPHONE_OS_VERSION_MIN_REQUIRED
#import <os/proc.h>
#endif

#define SHIM_OVERFLOW_CHUNK (32ULL << 20)
#define SHIM_OVERFLOW_PAGE  (16ULL << 10)

typedef struct {
    uintptr_t base;
    size_t len;
    off_t fileOff;
    int fd;
} ShimOverflowEntry;

static pthread_mutex_t gOverflowMu = PTHREAD_MUTEX_INITIALIZER;
static ShimOverflowEntry *gEntries = NULL;
static size_t gEntryCount = 0;
static size_t gEntryCap = 0;

static void *ShimOverflowRealSym(const char *name) {
    static void *h;
    if (!h) h = dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY);
    return dlsym(h, name);
}

static BOOL ShimOverflowEnabled(uint64_t *outMarginBytes) {
    static int enabled = -1;
    static uint64_t marginMB = 512;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *env = getenv("SHIM_OVERFLOW");
        if (env && *env) {
            enabled = strcmp(env, "0") != 0 ? 1 : 0;
        } else {
            NSDictionary *info = NSBundle.mainBundle.infoDictionary;
            NSNumber *flag = info[@"SHIMMemoryOverflow"];
            if (flag) {
                enabled = flag.boolValue ? 1 : 0;
            } else {
#ifdef __IPHONE_OS_VERSION_MIN_REQUIRED
                enabled = 1;
#else
                enabled = 0;
#endif
            }
        }
        const char *mEnv = getenv("SHIM_OVERFLOW_MARGIN_MB");
        if (mEnv && *mEnv) {
            unsigned long long parsed = strtoull(mEnv, NULL, 10);
            if (parsed > 0) marginMB = parsed;
        } else {
            NSNumber *mInfo = NSBundle.mainBundle.infoDictionary[@"SHIMOverflowMarginMB"];
            if (mInfo && mInfo.unsignedLongLongValue > 0) marginMB = mInfo.unsignedLongLongValue;
        }
    });
    if (outMarginBytes) *outMarginBytes = marginMB << 20;
    const char *force = getenv("SHIM_OVERFLOW_FORCE");
    if (force && !strcmp(force, "1")) return YES;
    return enabled == 1;
}

static BOOL ShimShouldOverflow(size_t len, uint64_t *outAvailMB) {
    if (outAvailMB) *outAvailMB = 0;
    uint64_t margin = 0;
    if (!ShimOverflowEnabled(&margin)) return NO;
    const char *force = getenv("SHIM_OVERFLOW_FORCE");
    if (force && !strcmp(force, "1")) return YES;
#ifdef __IPHONE_OS_VERSION_MIN_REQUIRED
    uint64_t avail = (uint64_t)os_proc_available_memory();
    if (outAvailMB) *outAvailMB = avail >> 20;
    if (avail > 0 && (avail <= margin || len > avail - margin)) return YES;
#else
    (void)len;
#endif
    return NO;
}

static BOOL ShimTrackAddLocked(uintptr_t base, size_t len, off_t fileOff, int fd) {
    if (gEntryCount == gEntryCap) {
        size_t nextCap = gEntryCap ? gEntryCap * 2 : 64;
        ShimOverflowEntry *next = realloc(gEntries, nextCap * sizeof(*next));
        if (!next) return NO;
        gEntries = next;
        gEntryCap = nextCap;
    }
    gEntries[gEntryCount++] = (ShimOverflowEntry){base, len, fileOff, fd};
    return YES;
}

static void ShimPunchHole(int fd, off_t off, size_t len) {
    if (fd < 0 || len < SHIM_OVERFLOW_PAGE) return;
    off_t end = off + (off_t)len;
    off_t alignedOff = (off + (off_t)SHIM_OVERFLOW_PAGE - 1) & ~((off_t)SHIM_OVERFLOW_PAGE - 1);
    off_t alignedEnd = end & ~((off_t)SHIM_OVERFLOW_PAGE - 1);
    if (alignedEnd <= alignedOff) return;
    fpunchhole_t fp = {0, 0, alignedOff, alignedEnd - alignedOff};
    (void)fcntl(fd, F_PUNCHHOLE, &fp);
}

static int ShimOpenUnlinkedTemp(size_t len) {
    NSString *tmpDir = NSTemporaryDirectory();
    if (!tmpDir.length) tmpDir = @"/tmp";
    char tmpl[1024];
    int n = snprintf(tmpl, sizeof(tmpl), "%s/shim_mem_XXXXXX", tmpDir.fileSystemRepresentation);
    if (n <= 0 || (size_t)n >= sizeof(tmpl)) return -1;
    int tfd = mkstemp(tmpl);
    if (tfd < 0) return -1;
    (void)unlink(tmpl);
    if (ftruncate(tfd, (off_t)len) != 0) {
        close(tfd);
        return -1;
    }
    return tfd;
}

__attribute__((visibility("default")))
void *ShimOverflowMmap(void *addr, size_t len, int prot, int flags, int fd, off_t off,
                       void *(*realMmap)(void *, size_t, int, int, int, off_t)) {
    if (addr != NULL || fd != -1 || off != 0) return NULL;
    if ((flags & (MAP_ANON | MAP_PRIVATE)) != (MAP_ANON | MAP_PRIVATE)) return NULL;
    if (!(prot & PROT_WRITE) || len < SHIM_OVERFLOW_CHUNK) return NULL;
    uint64_t availMB = 0;
    if (!ShimShouldOverflow(len, &availMB)) return NULL;

    size_t alignedLen = (len + SHIM_OVERFLOW_PAGE - 1) & ~(SHIM_OVERFLOW_PAGE - 1);
    int tfd = ShimOpenUnlinkedTemp(alignedLen);
    if (tfd < 0) return NULL;

    void *base = realMmap(NULL, alignedLen, prot, MAP_SHARED, tfd, 0);
    if (base == MAP_FAILED) {
        close(tfd);
        return NULL;
    }

    pthread_mutex_lock(&gOverflowMu);
    BOOL ok = ShimTrackAddLocked((uintptr_t)base, alignedLen, 0, tfd);
    pthread_mutex_unlock(&gOverflowMu);
    if (!ok) {
        int (*realMunmap)(void *, size_t) = (int (*)(void *, size_t))ShimOverflowRealSym("munmap");
        if (realMunmap) realMunmap(base, alignedLen);
        close(tfd);
        return NULL;
    }

    size_t chunks = (alignedLen + SHIM_OVERFLOW_CHUNK - 1) / SHIM_OVERFLOW_CHUNK;
    NSLog(@"SHIM OVERFLOW mmap %.1f MiB (%zu chunks) -> unlinked MAP_SHARED (avail=%llu MiB)",
          alignedLen / 1048576.0, chunks, (unsigned long long)availMB);
    return base;
}

__attribute__((visibility("default")))
int munmap(void *addr, size_t len) {
    static int (*realMunmap)(void *, size_t);
    if (!realMunmap) realMunmap = (int (*)(void *, size_t))ShimOverflowRealSym("munmap");
    int r = realMunmap(addr, len);
    if (r != 0 || !len) return r;

    uintptr_t uStart = (uintptr_t)addr;
    uintptr_t uEnd = uStart + len;
    if (uEnd < uStart) return r;

    pthread_mutex_lock(&gOverflowMu);
    for (size_t i = 0; i < gEntryCount; ) {
        ShimOverflowEntry e = gEntries[i];
        uintptr_t eStart = e.base;
        uintptr_t eEnd = eStart + e.len;
        if (uEnd <= eStart || uStart >= eEnd) {
            i++;
            continue;
        }
        uintptr_t ovStart = uStart > eStart ? uStart : eStart;
        uintptr_t ovEnd = uEnd < eEnd ? uEnd : eEnd;
        off_t holeOff = e.fileOff + (off_t)(ovStart - eStart);
        size_t holeLen = (size_t)(ovEnd - ovStart);

        if (ovStart == eStart && ovEnd == eEnd) {
            close(e.fd);
            gEntries[i] = gEntries[--gEntryCount];
            continue;
        }
        ShimPunchHole(e.fd, holeOff, holeLen);
        if (ovStart == eStart) {
            gEntries[i].base = ovEnd;
            gEntries[i].fileOff += (off_t)(ovEnd - eStart);
            gEntries[i].len = (size_t)(eEnd - ovEnd);
        } else if (ovEnd == eEnd) {
            gEntries[i].len = (size_t)(ovStart - eStart);
        } else {
            gEntries[i].len = (size_t)(ovStart - eStart);
            int dupFd = dup(e.fd);
            if (dupFd >= 0) {
                if (!ShimTrackAddLocked(ovEnd, (size_t)(eEnd - ovEnd),
                                        e.fileOff + (off_t)(ovEnd - eStart), dupFd)) {
                    close(dupFd);
                }
            }
        }
        i++;
    }
    pthread_mutex_unlock(&gOverflowMu);
    return r;
}

__attribute__((constructor)) static void ShimOverflowInit(void) {
    uint64_t marginBytes = 0;
    BOOL en = ShimOverflowEnabled(&marginBytes);
    NSLog(@"SHIM OVERFLOW enabled=%d margin_mb=%llu chunk_mb=32",
          en ? 1 : 0, (unsigned long long)(marginBytes >> 20));
}
