// CoreGraphics display APIs (macOS-only): one display, the iPad screen, one mode.
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <dlfcn.h>

typedef uint32_t CGDirectDisplayID;
@interface ShimDisplayMode : NSObject
@end
@implementation ShimDisplayMode
@end
typedef void *CGDisplayModeRef;
static ShimDisplayMode *ShimMode(void) {
    static ShimDisplayMode *m;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ m = [ShimDisplayMode new]; });
    return m;
}
enum { kShimDisplay = 1 };

// Measured once on the main thread at load (game threads must not touch UIKit).
static CGSize gPixels = {2752, 2064};
static CGFloat gDisplayScale = 2.0;
static double gHz = 120;
static void ShimMeasureScreenNow(void) {
    CGSize s = UIScreen.mainScreen.nativeBounds.size;
    if (s.width > 0) gPixels = s.width >= s.height ? s : CGSizeMake(s.height, s.width);  // games run landscape
    CGFloat sc = UIScreen.mainScreen.scale;
    if (sc <= 0.1) sc = UIScreen.mainScreen.nativeScale;
    if (sc > 0.1) gDisplayScale = sc;
    if (UIScreen.mainScreen.maximumFramesPerSecond > 0) gHz = UIScreen.mainScreen.maximumFramesPerSecond;
}
__attribute__((constructor)) static void MeasureScreen(void) {
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) { ShimMeasureScreenNow(); }];
    [nc addObserverForName:UISceneDidActivateNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) { ShimMeasureScreenNow(); }];
    dispatch_async(dispatch_get_main_queue(), ^{ ShimMeasureScreenNow(); });
}
static CGSize ScreenPixels(void) { return gPixels; }

static CGFloat ShimCoreGraphicsDisplayScale(void) {
    typedef CGFloat (*DispScaleFn)(void);
    static DispScaleFn sDispScale = NULL;
    if (!sDispScale) {
        sDispScale = (DispScaleFn)dlsym(RTLD_DEFAULT, "ShimDisplayScale");
    }
    if (sDispScale) {
        CGFloat ds = sDispScale();
        if (ds > 0.1) return ds;
    }
    return (gPixels.height >= 1440 && gDisplayScale >= 1.5) ? 2.0 : 1.0;
}

static double ShimCoreGraphicsRenderScale(void) {
    typedef double (*EnhScaleFn)(void);
    static EnhScaleFn sEnhScale = NULL;
    static dispatch_once_t enhOnce;
    dispatch_once(&enhOnce, ^{
        sEnhScale = (EnhScaleFn)dlsym(RTLD_DEFAULT, "ShimEnhancerRenderScale");
    });
    if (sEnhScale) {
        return sEnhScale();
    }
    const char *env = getenv("SHIM_UPSCALE_MODE");
    NSString *mode = (env && env[0]) ? @(env).lowercaseString
        : [[NSUserDefaults.standardUserDefaults stringForKey:@"MCUpscaleMode"] lowercaseString];
    if ([mode isEqualToString:@"quality"]) return 0.75;
    if ([mode isEqualToString:@"balanced"]) return 0.67;
    if ([mode isEqualToString:@"performance"]) return 0.50;
    return 1.0;
}

static CGSize ScaledScreenPixels(void) {
    double s = ShimCoreGraphicsRenderScale();
    if (s >= 0.99) return gPixels;
    size_t w = ((size_t)llround(gPixels.width * s) + 2) & ~3ULL;
    size_t h = ((size_t)llround(gPixels.height * s) + 2) & ~3ULL;
    if (w < 256) w = 256;
    if (h < 256) h = 256;
    return CGSizeMake(w, h);
}

#define EXPORT __attribute__((visibility("default")))

EXPORT int32_t CGGetActiveDisplayList(uint32_t max, CGDirectDisplayID *displays, uint32_t *count) {
    if (displays && max) displays[0] = kShimDisplay;
    if (count) *count = 1;
    return 0;
}
EXPORT int32_t CGGetOnlineDisplayList(uint32_t max, CGDirectDisplayID *displays, uint32_t *count) {
    return CGGetActiveDisplayList(max, displays, count);
}
EXPORT CGDirectDisplayID CGMainDisplayID(void) { return kShimDisplay; }
EXPORT CGDisplayModeRef CGDisplayCopyDisplayMode(CGDirectDisplayID d) {
    return (CGDisplayModeRef)CFBridgingRetain(ShimMode());
}
EXPORT CFArrayRef CGDisplayCopyAllDisplayModes(CGDirectDisplayID d, CFDictionaryRef options) {
    return (CFArrayRef)CFBridgingRetain(@[ShimMode()]);
}
EXPORT void CGDisplayModeRelease(CGDisplayModeRef m) { if (m) CFRelease(m); }
EXPORT CGDisplayModeRef CGDisplayModeRetain(CGDisplayModeRef m) { return m ? (CGDisplayModeRef)CFRetain(m) : NULL; }
EXPORT size_t CGDisplayModeGetWidth(CGDisplayModeRef m) { return (size_t)llround(ScaledScreenPixels().width / ShimCoreGraphicsDisplayScale()); }   // points
EXPORT size_t CGDisplayModeGetHeight(CGDisplayModeRef m) { return (size_t)llround(ScaledScreenPixels().height / ShimCoreGraphicsDisplayScale()); }
EXPORT size_t CGDisplayModeGetPixelWidth(CGDisplayModeRef m) { return ScaledScreenPixels().width; }
EXPORT size_t CGDisplayModeGetPixelHeight(CGDisplayModeRef m) { return ScaledScreenPixels().height; }
EXPORT double CGDisplayModeGetRefreshRate(CGDisplayModeRef m) { return gHz; }
EXPORT CGRect CGDisplayBounds(CGDirectDisplayID d) {
    CGSize p = ScaledScreenPixels();
    CGFloat ds = ShimCoreGraphicsDisplayScale();
    return CGRectMake(0, 0, p.width / ds, p.height / ds);
}
EXPORT size_t CGDisplayPixelsWide(CGDirectDisplayID d) { return ScaledScreenPixels().width; }
EXPORT size_t CGDisplayPixelsHigh(CGDirectDisplayID d) { return ScaledScreenPixels().height; }
EXPORT int32_t CGWarpMouseCursorPosition(CGPoint p) { return 0; }
EXPORT int32_t CGAssociateMouseAndMouseCursorPosition(int connected) { return 0; }
EXPORT int CGDisplayIsBuiltin(CGDirectDisplayID d) { return 1; }
EXPORT int CGDisplayIsInMirrorSet(CGDirectDisplayID d) { return 0; }
EXPORT int CGDisplayModeIsUsableForDesktopGUI(CGDisplayModeRef m) { return 1; }
EXPORT uint32_t CGDisplayModeGetIOFlags(CGDisplayModeRef m) { return 0x3; }  // valid + safe
EXPORT uint32_t CGDisplayVendorNumber(CGDirectDisplayID d) { return 0x610; }  // Apple
EXPORT uint32_t CGDisplayModelNumber(CGDirectDisplayID d) { return 1; }
EXPORT uint32_t CGDisplaySerialNumber(CGDirectDisplayID d) { return 1; }
EXPORT CGSize CGDisplayScreenSize(CGDirectDisplayID d) {  // millimetres; iPad Pro/Air panels are 264 ppi
    CGSize p = ScreenPixels(); return CGSizeMake(p.width / 264.0 * 25.4, p.height / 264.0 * 25.4);
}
EXPORT id<MTLDevice> CGDirectDisplayCopyCurrentMetalDevice(CGDirectDisplayID d) NS_RETURNS_RETAINED {
    return MTLCreateSystemDefaultDevice();
}
EXPORT int CGDisplayIsMain(CGDirectDisplayID d) { return d == kShimDisplay; }
EXPORT CGDirectDisplayID CGDisplayMirrorsDisplay(CGDirectDisplayID d) { return 0; }
EXPORT uint32_t CGDisplayIOServicePort(CGDirectDisplayID d) { return 0; }
EXPORT CFStringRef CGDisplayModeCopyPixelEncoding(CGDisplayModeRef m) {
    return CFStringCreateCopy(NULL, CFSTR("--------RRRRRRRRGGGGGGGGBBBBBBBB"));
}
EXPORT int32_t CGDisplayMoveCursorToPoint(CGDirectDisplayID d, CGPoint p) { return 0; }
EXPORT int32_t CGDisplayCapture(CGDirectDisplayID d) { return 0; }
EXPORT int32_t CGDisplayRelease(CGDirectDisplayID d) { return 0; }
EXPORT int32_t CGCaptureAllDisplays(void) { return 0; }
EXPORT int32_t CGReleaseAllDisplays(void) { return 0; }
EXPORT int32_t CGDisplaySetDisplayMode(CGDirectDisplayID d, CGDisplayModeRef m, CFDictionaryRef opts) { return 0; }
EXPORT int32_t CGAcquireDisplayFadeReservation(float secs, uint32_t *token) { if (token) *token = 1; return 0; }
EXPORT int32_t CGReleaseDisplayFadeReservation(uint32_t token) { return 0; }
EXPORT int32_t CGDisplayFade(uint32_t token, float dur, float start, float end, float r, float g, float b, int sync) { return 0; }
EXPORT int32_t CGShieldingWindowLevel(void) { return 2000; }
EXPORT uint32_t CGDisplayIDToOpenGLDisplayMask(CGDirectDisplayID d) { return 1; }
EXPORT int32_t CGGetDisplayTransferByTable(CGDirectDisplayID d, uint32_t cap, float *r, float *g, float *b, uint32_t *cnt) {
    if (cnt) *cnt = 0;
    return 0;
}
EXPORT int32_t CGSetDisplayTransferByTable(CGDirectDisplayID d, uint32_t cnt, const float *r, const float *g, const float *b) { return 0; }
EXPORT CFStringRef const kCGDisplayShowDuplicateLowResolutionModes = CFSTR("kCGDisplayShowDuplicateLowResolutionModes");

EXPORT void ShimCoreGraphicsUpdateDisplay(CGSize nativePixels, double hz) {
    if (nativePixels.width >= 64 && nativePixels.height >= 64) {
        gPixels = nativePixels.width >= nativePixels.height
            ? nativePixels : CGSizeMake(nativePixels.height, nativePixels.width);
    }
    if (hz >= 24.0) gHz = hz;
}

EXPORT void *CGEventSourceCreate(int32_t stateID) {
    (void)stateID;
    return (void *)CFBridgingRetain([ShimDisplayMode new]);
}
EXPORT void CGEventSourceSetLocalEventsSuppressionInterval(void *source, double seconds) {
    (void)source; (void)seconds;
}
