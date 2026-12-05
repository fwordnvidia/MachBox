// Carbon HIToolbox text input source & legacy keyboard helpers on iOS.
// Games (Unity, SDL2) query the active keyboard layout via TISCopyCurrent*InputSource and
// pass TISGetInputSourceProperty(..., kTISPropertyUnicodeKeyLayoutData) straight to CFDataGetBytePtr.
#import <Foundation/Foundation.h>
#include <stdint.h>
#include <string.h>

#define EXPORT __attribute__((visibility("default")))

EXPORT CFStringRef const kTISNotifySelectedKeyboardInputSourceChanged = CFSTR("kTISNotifySelectedKeyboardInputSourceChanged");
EXPORT CFStringRef const kTISPropertyInputSourceID = CFSTR("kTISPropertyInputSourceID");
EXPORT CFStringRef const kTISPropertyInputSourceType = CFSTR("kTISPropertyInputSourceType");
EXPORT CFStringRef const kTISPropertyUnicodeKeyLayoutData = CFSTR("kTISPropertyUnicodeKeyLayoutData");
EXPORT CFStringRef const kTISTypeKeyboardLayout = CFSTR("kTISTypeKeyboardLayout");

static CFDataRef ShimUSKeyboardLayoutData(void) {
    static CFDataRef data;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Minimal UCKeyboardLayout header (format 0x1002, 1 keyboard type entry) so parsers
        // checking header fields and CFDataGetBytePtr / CFDataGetLength receive valid storage.
        uint8_t buf[256];
        memset(buf, 0, sizeof(buf));
        buf[0] = 0x02; buf[1] = 0x10; // keyLayoutHeaderFormat = 0x1002 (kUCKeyLayoutHeaderFormat)
        buf[2] = 0x00; buf[3] = 0x01; // keyLayoutDataVersion = 0x0100
        buf[8] = 0x01;                // keyboardTypeCount = 1
        buf[16] = 0xff;               // keyboardTypeLast = 255
        data = CFDataCreate(kCFAllocatorDefault, buf, sizeof(buf));
    });
    return data;
}

EXPORT CFTypeRef TISCopyCurrentKeyboardInputSource(void) {
    return CFStringCreateCopy(kCFAllocatorDefault, CFSTR("com.apple.keylayout.US"));
}

EXPORT CFTypeRef TISCopyCurrentKeyboardLayoutInputSource(void) {
    return TISCopyCurrentKeyboardInputSource();
}

EXPORT CFTypeRef TISCopyCurrentASCIICapableKeyboardLayoutInputSource(void) {
    return TISCopyCurrentKeyboardInputSource();
}

EXPORT CFTypeRef TISGetInputSourceProperty(CFTypeRef inputSource, CFStringRef propertyKey) {
    (void)inputSource;
    if (!propertyKey) return NULL;
    NSString *key = (__bridge NSString *)propertyKey;
    if ([key isEqualToString:@"kTISPropertyUnicodeKeyLayoutData"] ||
        [key hasSuffix:@"UnicodeKeyLayoutData"]) {
        return ShimUSKeyboardLayoutData();
    }
    if ([key isEqualToString:@"kTISPropertyInputSourceID"] ||
        [key hasSuffix:@"InputSourceID"]) {
        return CFSTR("com.apple.keylayout.US");
    }
    if ([key isEqualToString:@"kTISPropertyInputSourceType"] ||
        [key hasSuffix:@"InputSourceType"]) {
        return kTISTypeKeyboardLayout;
    }
    return NULL;
}

EXPORT uint8_t LMGetKbdType(void) {
    return 40; // ANSI US hardware keyboard type
}

EXPORT double GetCurrentEventTime(void) {
    return CFAbsoluteTimeGetCurrent();
}
