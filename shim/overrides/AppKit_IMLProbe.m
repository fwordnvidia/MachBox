// Startup IML & virtual address space probe: verifies effective increased-memory-limit
// entitlement via SecTaskCopyValueForEntitlement, measures VA ceiling / largest contiguous
// anonymous reservation, and records phys_footprint + available RAM headroom.
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <TargetConditionals.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <mach/vm_map.h>
#import <sys/mman.h>
#ifdef __IPHONE_OS_VERSION_MIN_REQUIRED
#import <os/proc.h>
#endif

typedef struct __SecTask *ShimSecTaskRef;

static char gIMLSummary[192] = "IML:pending";

__attribute__((visibility("default")))
void ShimIMLSummary(char *buf, size_t n) {
    if (!buf || !n) return;
    snprintf(buf, n, "%s", gIMLSummary);
}

static int ShimProbeIMLEntitlement(void) {
    ShimSecTaskRef (*create)(CFAllocatorRef) =
        (ShimSecTaskRef (*)(CFAllocatorRef))dlsym(RTLD_DEFAULT, "SecTaskCreateFromSelf");
    CFTypeRef (*copy)(ShimSecTaskRef, CFStringRef, CFErrorRef *) =
        (CFTypeRef (*)(ShimSecTaskRef, CFStringRef, CFErrorRef *))dlsym(RTLD_DEFAULT, "SecTaskCopyValueForEntitlement");
    if (!create || !copy) return -1;
    ShimSecTaskRef task = create(NULL);
    if (!task) return -1;
    CFStringRef key = CFSTR("com.apple.developer.kernel.increased-memory-limit");
    CFErrorRef err = NULL;
    CFTypeRef val = copy(task, key, &err);
    int res = err ? -1 : (val && CFGetTypeID(val) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)val)) ? 1 : 0;
    if (val) CFRelease(val);
    if (err) CFRelease(err);
    CFRelease(task);
    return res;
}

static uint64_t ShimScanVATop(void) {
    vm_address_t addr = 0;
    uint64_t top = 0;
    const uint64_t limit = 1ULL << 39;
    while (addr < limit) {
        vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj = MACH_PORT_NULL;
        kern_return_t kr = vm_region_64(mach_task_self(), &addr, &size, VM_REGION_BASIC_INFO_64,
                                        (vm_region_info_t)&info, &count, &obj);
        if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
        if (kr != KERN_SUCCESS || !size) break;
        if (addr < limit) {
            uint64_t end = addr + size;
            if (end <= limit && end > top) top = end;
        }
        if (addr > UINT64_MAX - size) break;
        addr += size;
    }
    return top;
}

static double ShimProbeMaxReserveGB(void) {
    static const size_t gbChoices[] = {48, 32, 16, 8, 4, 2, 1};
    for (size_t i = 0; i < sizeof(gbChoices) / sizeof(gbChoices[0]); i++) {
        size_t len = gbChoices[i] * (1ULL << 30);
        void *p = mmap(NULL, len, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (p != MAP_FAILED) {
            munmap(p, len);
            return (double)gbChoices[i];
        }
    }
    return 0.0;
}

__attribute__((constructor)) static void ShimIMLProbeInit(void) {
    int ent = ShimProbeIMLEntitlement();
    uint64_t vaTop = ShimScanVATop();
    double probeMaxGB = ShimProbeMaxReserveGB();
    double vaTopGB = (double)vaTop / 1073741824.0;
    BOOL jumbo = (vaTop >= (32ULL << 30)) || (probeMaxGB >= 16.0);

    task_vm_info_data_t vmi;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    uint64_t footprintMB = 0;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmi, &count) == KERN_SUCCESS)
        footprintMB = vmi.phys_footprint >> 20;

    uint64_t availMB = 0;
#ifdef __IPHONE_OS_VERSION_MIN_REQUIRED
    availMB = os_proc_available_memory() >> 20;
#endif
    uint64_t limitEstMB = availMB ? (footprintMB + availMB) : 0;

    const char *entStr = ent == 1 ? "yes" : ent == 0 ? "no" : "unknown";
    const char *tierStr = jumbo ? "jumbo" : "small";
    snprintf(gIMLSummary, sizeof(gIMLSummary), "IML:%s VA:%s(%.0fG) RAM:%llu/%lluM",
             entStr, tierStr, probeMaxGB > 0 ? probeMaxGB : vaTopGB,
             (unsigned long long)footprintMB, (unsigned long long)limitEstMB);

    NSLog(@"SHIM IML ent=%s va_tier=%s va_top_gb=%.1f probe_max_gb=%.1f footprint_mb=%llu avail_mb=%llu limit_est_mb=%llu",
          entStr, tierStr, vaTopGB, probeMaxGB,
          (unsigned long long)footprintMB, (unsigned long long)availMB, (unsigned long long)limitEstMB);

    NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    [NSFileManager.defaultManager createDirectoryAtPath:docs withIntermediateDirectories:YES attributes:nil error:nil];
    NSDictionary *rec = @{
        @"has_iml_ent": ent < 0 ? NSNull.null : @(ent == 1),
        @"va_tier": @(tierStr),
        @"va_top_gb": @(round(vaTopGB * 10.0) / 10.0),
        @"probe_max_gb": @(probeMaxGB),
        @"footprint_mb": @(footprintMB),
        @"avail_mb": @(availMB),
        @"limit_est_mb": @(limitEstMB),
        @"bundle_id": NSBundle.mainBundle.bundleIdentifier ?: @"",
        @"ios_major": @((int)NSProcessInfo.processInfo.operatingSystemVersion.majorVersion),
    };
    NSData *json = [NSJSONSerialization dataWithJSONObject:rec options:NSJSONWritingPrettyPrinted error:nil];
    if (json) [json writeToFile:[docs stringByAppendingPathComponent:@"shim_iml_probe.json"] atomically:YES];
}
