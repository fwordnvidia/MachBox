// Generic compatibility adapter for engines that reserve more address space than iOS grants.
// Supports both Info.plist/manifest SHIMBoundedReservations (dynamic ARM64 window analysis)
// and build-time scanned table-driven sites via ShimReservationsConfigure(). Never patches game code:
// reads caller instructions safely or matches configured image offsets, grants a bounded mapping,
// and updates the caller's live callee-saved length register (x19..x28) only upon mmap success.
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <errno.h>
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <pthread.h>
#import <stdatomic.h>
#import <string.h>
#import <sys/mman.h>

static void *(*ShimRealMmap)(void *, size_t, int, int, int, off_t);
typedef void *(*ShimOverflowMmapFn)(void *, size_t, int, int, int, off_t,
                                    void *(*)(void *, size_t, int, int, int, off_t));
static ShimOverflowMmapFn gShimOverflowMmap;

typedef struct {
    char image[128];
    uint64_t returnOffset;
    int lenReg;          // 19..28
    uint64_t minBytes;   // default 8 GiB
    uint64_t divisor;    // default 4
    uintptr_t resolvedPC;
} ShimReservationSite;

static pthread_mutex_t gSiteMu = PTHREAD_MUTEX_INITIALIZER;
static BOOL gRuntimeBoundedEnabled = NO;
static ShimReservationSite *gSites = NULL;
static size_t gSiteCount = 0;

static BOOL ShimReadInsn(uintptr_t addr, uint32_t *out) {
    if (addr < 4 || (addr & 3)) return NO;
    vm_size_t copied = 0;
    if (vm_read_overwrite(mach_task_self(), addr, sizeof(uint32_t), (vm_address_t)out, &copied) != KERN_SUCCESS ||
        copied != sizeof(uint32_t)) {
        return NO;
    }
    return YES;
}

static int64_t ShimSignExtend(uint32_t val, int bits) {
    uint32_t sign = 1U << (bits - 1);
    if (val & sign) return (int64_t)val - (int64_t)(1ULL << bits);
    return (int64_t)val;
}

static BOOL ShimIsRet(uint32_t w) {
    return w == 0xD65F03C0 || (w & 0xFFFFFC1F) == 0xD65F0000;
}

static int ShimMovX1Src(uint32_t w) {
    if ((w & 0xFFE0FFFF) == 0xAA0003E1) return (int)((w >> 16) & 0x1F); // mov x1, xR
    if ((w & 0xFFFFFC1F) == 0x91000001) return (int)((w >> 5) & 0x1F);  // add x1, xR, #0
    if ((w & 0xFFFFFC1F) == 0xAA1F0001) return (int)((w >> 5) & 0x1F);  // orr x1, xR, xzr
    return -1;
}

static BOOL ShimWritesX1(uint32_t w) {
    if ((w & 0x9C000000) == 0x14000000) return NO; // b / bl
    if ((w & 0xFF000010) == 0x54000000) return NO; // b.cond
    if ((w & 0x7E000000) == 0x34000000) return NO; // cbz / cbnz
    if ((w & 0x3B000000) == 0x39000000 && !((w >> 22) & 1)) return NO; // str*
    if ((w & 0x3E400000) == 0x28000000) return NO; // stp
    return (w & 0x1F) == 1;
}

static BOOL ShimSavesCalleeReg(uint32_t w, int reg) {
    int rn = (int)((w >> 5) & 0x1F);
    if (rn != 31 && rn != 29) return NO;
    uint32_t op = w & 0xFFC00000;
    if (op == 0xA9000000 || op == 0xA9800000 || op == 0xA8800000) { // stp 64-bit
        int rt1 = (int)(w & 0x1F);
        int rt2 = (int)((w >> 10) & 0x1F);
        return rt1 == reg || rt2 == reg;
    }
    if (op == 0xF9000000 || (w & 0xFFE00400) == 0xF8000400) { // str 64-bit
        return (int)(w & 0x1F) == reg;
    }
    return NO;
}

static BOOL ShimRestoresCalleeReg(uint32_t w, int reg) {
    int rn = (int)((w >> 5) & 0x1F);
    if (rn != 31 && rn != 29) return NO;
    uint32_t op = w & 0xFFC00000;
    if (op == 0xA9400000 || op == 0xA9C00000 || op == 0xA8C00000) { // ldp 64-bit
        int rt1 = (int)(w & 0x1F);
        int rt2 = (int)((w >> 10) & 0x1F);
        return rt1 == reg || rt2 == reg;
    }
    if (op == 0xF9400000 || (w & 0xFFE00400) == 0xF8400400) { // ldr 64-bit
        return (int)(w & 0x1F) == reg;
    }
    return NO;
}

static int ShimAddX0RegDest(uint32_t w, int reg) {
    if ((w & 0xFFE0FC00) != 0x8B000000) return -1;
    int rd = (int)(w & 0x1F);
    int rn = (int)((w >> 5) & 0x1F);
    int rm = (int)((w >> 16) & 0x1F);
    if ((rn == 0 && rm == reg) || (rn == reg && rm == 0)) return rd;
    return -1;
}

static BOOL ShimStoresOutBound(uint32_t w, int regA, int regB) {
    int rn = (int)((w >> 5) & 0x1F);
    if (rn == 31) return NO; // ignore stack spills
    uint32_t op = w & 0xFFC00000;
    if (op == 0xA9000000 || op == 0xA9800000 || op == 0xA8800000) {
        int rt1 = (int)(w & 0x1F);
        int rt2 = (int)((w >> 10) & 0x1F);
        return (rt1 == regA && rt2 == regB) || (rt1 == regB && rt2 == regA);
    }
    if (op == 0xF9000000 || (w & 0xFFE00400) == 0xF8000400) {
        return (int)(w & 0x1F) == regB;
    }
    return NO;
}

// Generic ARM64 reserve helper recognizer: verifies prologue save of callee-saved x<R>,
// x1 = x<R> into BL mmap, MAP_FAILED check, end = base + x<R>, and epilogue restore before ret.
static BOOL ShimMatchReservationCaller(uintptr_t pc, int *outReg) {
    if (pc < 64 || (pc & 3)) return NO;
    uint32_t blInsn = 0;
    if (!ShimReadInsn(pc - 4, &blInsn) || (blInsn & 0xFC000000) != 0x94000000) return NO;

    int reg = -1;
    BOOL prologueOk = NO;
    for (int step = 2; step <= 64; step++) {
        uint32_t w = 0;
        if (!ShimReadInsn(pc - (uintptr_t)step * 4, &w) || w == 0 || ShimIsRet(w)) break;
        if (reg < 0) {
            if ((w & 0xFC000000) == 0x94000000) break; // prior call clobbered x1
            int src = ShimMovX1Src(w);
            if (src >= 19 && src <= 28) {
                reg = src;
                continue;
            }
            if (ShimWritesX1(w)) break;
        } else {
            if (ShimSavesCalleeReg(w, reg)) {
                prologueOk = YES;
                break;
            }
        }
    }
    if (reg < 19 || !prologueOk) return NO;

    BOOL hasMapFailedCheck = NO;
    int endReg = -1;
    BOOL boundsOk = NO;
    BOOL epilogueOk = NO;
    BOOL retOk = NO;

    int cur = 0;
    for (int steps = 0; steps < 28 && cur < 32; steps++) {
        uint32_t w = 0;
        if (!ShimReadInsn(pc + (uintptr_t)cur * 4, &w) || w == 0) break;

        if (w == 0xB100041F || (w & 0xFFFFFFE0) == 0xB1000400) { // cmn x0, #1 / adds xd, x0, #1
            hasMapFailedCheck = YES;
            cur++;
            continue;
        }
        if ((w & 0xFF000010) == 0x54000000) { // b.cond
            int cond = (int)(w & 0xF);
            int64_t rel = ShimSignExtend((w >> 5) & 0x7FFFF, 19);
            if (cond == 1 && rel > 0 && cur + rel < 32) { // b.ne success_label
                hasMapFailedCheck = YES;
                cur += (int)rel;
                continue;
            }
            if (cond == 0) { // b.eq fail_label -> fallthrough is success
                hasMapFailedCheck = YES;
            }
            cur++;
            continue;
        }

        int dest = ShimAddX0RegDest(w, reg);
        if (dest >= 0) {
            endReg = dest;
            if (dest == 1) boundsOk = YES;
            cur++;
            continue;
        }
        if (endReg >= 0 && ShimStoresOutBound(w, 0, endReg)) {
            boundsOk = YES;
            cur++;
            continue;
        }
        if (ShimRestoresCalleeReg(w, reg)) {
            epilogueOk = YES;
            cur++;
            continue;
        }
        if (ShimIsRet(w)) {
            retOk = YES;
            break;
        }
        cur++;
    }

    if (hasMapFailedCheck && boundsOk && epilogueOk && retOk) {
        if (outReg) *outReg = reg;
        return YES;
    }
    return NO;
}

static BOOL ShimReservationCaller(uintptr_t pc) {
    return ShimMatchReservationCaller(pc, NULL);
}

static BOOL ShimMatchesImageName(const char *path, const char *image) {
    if (!path || !image || !image[0]) return NO;
    const char *base = strrchr(path, '/');
    base = base ? base + 1 : path;
    return strcmp(base, image) == 0;
}

static void ShimResolveSitesAgainstImageLocked(const struct mach_header *mh, const char *path) {
    if (!mh || !path || !gSiteCount) return;
    for (size_t i = 0; i < gSiteCount; i++) {
        if (gSites[i].resolvedPC || !ShimMatchesImageName(path, gSites[i].image)) continue;
        gSites[i].resolvedPC = (uintptr_t)mh + (uintptr_t)gSites[i].returnOffset;
        NSLog(@"SHIM reserve site resolved %s+0x%llx -> %p (x%d /%llu)",
              gSites[i].image, gSites[i].returnOffset, (void *)gSites[i].resolvedPC,
              gSites[i].lenReg, gSites[i].divisor);
    }
}

static void ShimResImageAdded(const struct mach_header *mh, intptr_t slide) {
    (void)slide;
    Dl_info di = {0};
    if (!dladdr(mh, &di) || !di.dli_fname) return;
    pthread_mutex_lock(&gSiteMu);
    ShimResolveSitesAgainstImageLocked(mh, di.dli_fname);
    pthread_mutex_unlock(&gSiteMu);
}

static void ShimApplySiteListLocked(NSArray<NSDictionary *> *sites) {
    free(gSites);
    gSites = NULL;
    gSiteCount = 0;
    if (![sites isKindOfClass:NSArray.class] || !sites.count) return;

    gSites = calloc(sites.count, sizeof(ShimReservationSite));
    if (!gSites) return;
    for (NSDictionary *d in sites) {
        if (![d isKindOfClass:NSDictionary.class]) continue;
        NSString *img = [d[@"image"] isKindOfClass:NSString.class] ? d[@"image"] : nil;
        int reg = [d[@"len_reg"] intValue];
        uint64_t off = [d[@"return_offset"] unsignedLongLongValue];
        uint64_t minGib = d[@"min_size_gib"] ? [d[@"min_size_gib"] unsignedLongLongValue] : 8;
        uint64_t div = d[@"divisor"] ? [d[@"divisor"] unsignedLongLongValue] : 4;
        if (!img.length || !off || reg < 19 || reg > 28 || div < 2 || minGib == 0) continue;

        ShimReservationSite *s = &gSites[gSiteCount++];
        strlcpy(s->image, img.UTF8String, sizeof(s->image));
        s->returnOffset = off;
        s->lenReg = reg;
        s->minBytes = minGib << 30;
        s->divisor = div;
    }

    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        ShimResolveSitesAgainstImageLocked(_dyld_get_image_header(i), _dyld_get_image_name(i));
    }
}

static void ShimEnsureDyldRegistered(void) {
    static dispatch_once_t regOnce;
    dispatch_once(&regOnce, ^{
        _dyld_register_func_for_add_image(ShimResImageAdded);
    });
}

__attribute__((visibility("default")))
void ShimReservationsConfigure(BOOL enabled, NSArray<NSDictionary *> *sites) {
    ShimEnsureDyldRegistered();
    pthread_mutex_lock(&gSiteMu);
    gRuntimeBoundedEnabled = enabled || (sites.count > 0);
    ShimApplySiteListLocked(sites);
    pthread_mutex_unlock(&gSiteMu);
    if (gRuntimeBoundedEnabled) {
        NSLog(@"SHIM reservations configured enabled=%d sites=%lu",
              gRuntimeBoundedEnabled ? 1 : 0, (unsigned long)sites.count);
    }
}

static BOOL ShimBoundedReservations(void) {
    static BOOL plistEnabled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSDictionary *info = NSBundle.mainBundle.infoDictionary;
        plistEnabled = [info[@"SHIMBoundedReservations"] boolValue] ||
                       [info[@"SHIMShrinkReservations"] boolValue];
        NSArray *plistSites = [info[@"SHIMReservationSites"] isKindOfClass:NSArray.class]
            ? info[@"SHIMReservationSites"] : nil;
        if (plistSites.count) {
            ShimEnsureDyldRegistered();
            pthread_mutex_lock(&gSiteMu);
            if (!gSiteCount) ShimApplySiteListLocked(plistSites);
            pthread_mutex_unlock(&gSiteMu);
        }
    });
    pthread_mutex_lock(&gSiteMu);
    BOOL dyn = gRuntimeBoundedEnabled;
    pthread_mutex_unlock(&gSiteMu);
    return plistEnabled || dyn;
}

static int ShimLookupTableSite(uintptr_t caller, uint64_t *outMinBytes, uint64_t *outDivisor) {
    int reg = -1;
    pthread_mutex_lock(&gSiteMu);
    for (size_t i = 0; i < gSiteCount; i++) {
        if (gSites[i].resolvedPC == caller) {
            reg = gSites[i].lenReg;
            if (outMinBytes) *outMinBytes = gSites[i].minBytes;
            if (outDivisor) *outDivisor = gSites[i].divisor;
            break;
        }
    }
    pthread_mutex_unlock(&gSiteMu);
    return reg;
}

static void ShimDumpVM(void) {
    static atomic_flag dumped = ATOMIC_FLAG_INIT;
    if (atomic_flag_test_and_set(&dumped)) return;
    vm_address_t address = 0, previousEnd = 0;
    for (;;) {
        vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        kern_return_t kr = vm_region_64(mach_task_self(), &address, &size, VM_REGION_BASIC_INFO_64,
                                          (vm_region_info_t)&info, &count, &object);
        if (object != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object);
        if (kr != KERN_SUCCESS) break;
        if (address - previousEnd >= (1ULL << 30))
            NSLog(@"SHIM vm gap %#lx-%#lx %.1f GB", previousEnd, address, (address - previousEnd) / 1073741824.0);
        if (size >= (256ULL << 20))
            NSLog(@"SHIM vm region %#lx-%#lx %.1f GB prot=%d/%d", address, address + size,
                  size / 1073741824.0, info.protection, info.max_protection);
        if (!size || address > UINT64_MAX - size) break;
        previousEnd = address + size;
        address = previousEnd;
    }
    NSLog(@"SHIM vm end %#lx", previousEnd);
}

typedef struct { void *base; uint64_t modified; } ShimMmapResult;

__attribute__((used, noinline))
static ShimMmapResult ShimMmapReservation(void *addr, size_t len, int prot, int flags, int fd,
                                         off_t off, uintptr_t caller, uint64_t *calleeRegs) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ShimRealMmap = dlsym(dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY), "mmap");
        Dl_info di = {0};
        if (dladdr((const void *)ShimMmapReservation, &di) && di.dli_fname) {
            void *selfH = dlopen(di.dli_fname, RTLD_NOLOAD | RTLD_LAZY);
            if (selfH) gShimOverflowMmap = (ShimOverflowMmapFn)dlsym(selfH, "ShimOverflowMmap");
        }
        if (!gShimOverflowMmap)
            gShimOverflowMmap = (ShimOverflowMmapFn)dlsym(RTLD_DEFAULT, "ShimOverflowMmap");
    });

    size_t actual = len;
    int targetReg = -1;
    BOOL matchedByTable = NO;
    if (!addr && fd == -1 && !off && prot == (PROT_READ | PROT_WRITE) &&
        flags == (MAP_PRIVATE | MAP_ANON) && len >= (8ULL << 30) && ShimBoundedReservations()) {
        uint64_t minBytes = (8ULL << 30);
        uint64_t divisor = 4;
        int reg = ShimLookupTableSite(caller, &minBytes, &divisor);
        if (reg >= 19) {
            matchedByTable = YES;
        } else if (ShimMatchReservationCaller(caller, &reg)) {
            // Dynamically matched helper.
        } else {
            reg = -1;
        }

        if (reg >= 19 && reg <= 28 && calleeRegs && calleeRegs[reg - 19] == len &&
            len >= minBytes && !(len & (minBytes - 1)) && (len % divisor) == 0) {
            actual = len / divisor;
            targetReg = reg;
        } else {
            NSLog(@"SHIM reserve unchanged len=%zu caller=%p (unsupported helper or size)", len, (void *)caller);
        }
    }

    void *base = NULL;
    if (gShimOverflowMmap)
        base = gShimOverflowMmap(addr, actual, prot, flags, fd, off, ShimRealMmap);
    if (!base)
        base = ShimRealMmap(addr, actual, prot, flags, fd, off);
    if (base == MAP_FAILED) {
        int error = errno;
        NSLog(@"SHIM mmap FAILED requested=%zu mapped=%zu prot=0x%x flags=0x%x fd=%d errno=%d",
              len, actual, prot, flags, fd, error);
        ShimDumpVM();
        errno = error;
        return (ShimMmapResult){base, 0};
    }
    if (actual != len && targetReg >= 19 && calleeRegs) {
        calleeRegs[targetReg - 19] = (uint64_t)actual;
        NSLog(@"SHIM reserve bounded %.0f -> %.0f GiB base=%p end=%p caller=%p x%d (%s)",
              len / 1073741824.0, actual / 1073741824.0, base, (char *)base + actual,
              (void *)caller, targetReg, matchedByTable ? "table" : "scan");
        return (ShimMmapResult){base, 1};
    }
    return (ShimMmapResult){base, 0};
}

#if defined(__arm64__)
// Saves x19..x28 + fp/lr, passes pointer to saved x19..x28 as x7, and reloads x19..x28
// only when ShimMmapReservation returns modified=1 (x1 != 0).
__attribute__((visibility("default"), naked))
void *mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off) {
    __asm__ volatile(
        "sub sp, sp, #96\n"
        "stp x29, x30, [sp, #80]\n"
        "add x29, sp, #80\n"
        "stp x19, x20, [sp, #0]\n"
        "stp x21, x22, [sp, #16]\n"
        "stp x23, x24, [sp, #32]\n"
        "stp x25, x26, [sp, #48]\n"
        "stp x27, x28, [sp, #64]\n"
        "mov x6, x30\n"
        "mov x7, sp\n"
        "bl _ShimMmapReservation\n"
        "cbz x1, 1f\n"
        "ldp x19, x20, [sp, #0]\n"
        "ldp x21, x22, [sp, #16]\n"
        "ldp x23, x24, [sp, #32]\n"
        "ldp x25, x26, [sp, #48]\n"
        "ldp x27, x28, [sp, #64]\n"
        "1: ldp x29, x30, [sp, #80]\n"
        "add sp, sp, #96\n"
        "ret\n");
}
#else
__attribute__((visibility("default")))
void *mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off) {
    return ShimMmapReservation(addr, len, prot, flags, fd, off, 0, NULL).base;
}
#endif
