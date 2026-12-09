// SystemConfiguration macOS shims on iOS:
// On iOS, SCDynamicStoreCopyComputerName() returns NULL under the sandbox, and engines like
// Unity 2020 (Disco Elysium) pass its return value directly to CFRelease() without a NULL check,
// triggering SIGTRAP ("CFRelease() called with NULL"). Return non-NULL retained CFStringRefs.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <unistd.h>

static NSString *gCachedDeviceName;

__attribute__((constructor)) static void ShimSysConfigInit(void) {
    @autoreleasepool {
        if (NSThread.isMainThread) {
            gCachedDeviceName = [[UIDevice currentDevice].name copy];
        }
    }
}

__attribute__((visibility("default")))
CFStringRef SCDynamicStoreCopyComputerName(void *store, CFStringEncoding *nameEncoding) {
    (void)store;
    if (nameEncoding) *nameEncoding = kCFStringEncodingUTF8;
    NSString *name = gCachedDeviceName;
    if (!name.length && NSThread.isMainThread) {
        name = [UIDevice currentDevice].name;
        if (name.length) gCachedDeviceName = [name copy];
    }
    if (!name.length) name = NSProcessInfo.processInfo.hostName;
    if (!name.length) name = @"iPad";
    return (__bridge_retained CFStringRef)[name copy];
}

__attribute__((visibility("default")))
CFStringRef SCDynamicStoreCopyLocalHostName(void *store) {
    (void)store;
    NSString *name = NSProcessInfo.processInfo.hostName;
    if (!name.length) name = @"iPad.local";
    return (__bridge_retained CFStringRef)[name copy];
}

__attribute__((visibility("default")))
CFStringRef SCDynamicStoreCopyConsoleUser(void *store, uid_t *uid, gid_t *gid) {
    (void)store;
    if (uid) *uid = getuid();
    if (gid) *gid = getgid();
    return (__bridge_retained CFStringRef)@"mobile";
}
