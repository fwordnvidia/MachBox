// Minimal CVDisplayLink implementation backed by CADisplayLink for macOS games & SDL2 on iOS.
#import <UIKit/UIKit.h>
#import <QuartzCore/CADisplayLink.h>
#import <CoreVideo/CVBase.h>
#import <CoreVideo/CVReturn.h>
#import <mach/mach_time.h>

typedef CVReturn (*ShimCVDisplayLinkOutputCallback)(void *displayLink,
                                                    const CVTimeStamp *inNow,
                                                    const CVTimeStamp *inOutputTime,
                                                    CVOptionFlags flagsIn,
                                                    CVOptionFlags *flagsOut,
                                                    void *displayLinkContext);

static NSInteger gCVHz = 60;
static NSHashTable *gCVLinks;
static BOOL gCVBackgrounded = NO;
static NSLock *gCVLock;

@class ShimCVDisplayLink;

static void ShimCVUpdatePausedState(BOOL paused);

__attribute__((constructor)) static void MeasureCVHz(void) {
    NSInteger hz = UIScreen.mainScreen.maximumFramesPerSecond;
    if (hz > 0) gCVHz = hz;
    gCVLock = [NSLock new];
    gCVLinks = [NSHashTable weakObjectsHashTable];
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) { ShimCVUpdatePausedState(YES); }];
    [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) { ShimCVUpdatePausedState(NO); }];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) { ShimCVUpdatePausedState(NO); }];
}

@interface ShimCVDisplayLink : NSObject {
@public
    ShimCVDisplayLinkOutputCallback callback;
    void *userInfo;
    CADisplayLink *caLink;
    BOOL running;
    uint64_t frameCount;
}
@end

static void ShimCVUpdatePausedState(BOOL paused) {
    NSArray<ShimCVDisplayLink *> *links = nil;
    [gCVLock lock];
    gCVBackgrounded = paused;
    links = [gCVLinks allObjects];
    [gCVLock unlock];
    for (ShimCVDisplayLink *dl in links) {
        if (dl->caLink) dl->caLink.paused = paused || !dl->running;
    }
}

@implementation ShimCVDisplayLink
- (instancetype)init {
    if ((self = [super init])) {
        [gCVLock lock];
        [gCVLinks addObject:self];
        [gCVLock unlock];
    }
    return self;
}
- (void)tick:(CADisplayLink *)sender {
    ShimCVDisplayLinkOutputCallback cb = callback;
    void *ctx = userInfo;
    if (!cb || !running || gCVBackgrounded) return;

    int64_t period = (int64_t)(1000000 / MAX(gCVHz, 1));
    uint64_t nowHost = mach_absolute_time();
    CVTimeStamp now = {0};
    now.version = 0;
    now.videoTimeScale = 1000000;
    now.videoTime = (int64_t)(frameCount++) * period;
    now.hostTime = nowHost;
    now.rateScalar = 1.0;
    now.videoRefreshPeriod = period;
    now.flags = kCVTimeStampVideoTimeValid | kCVTimeStampHostTimeValid |
                kCVTimeStampRateScalarValid | kCVTimeStampVideoRefreshPeriodValid;

    CVTimeStamp out = now;
    out.videoTime += period;
    CVOptionFlags flagsOut = 0;
    cb((__bridge void *)self, &now, &out, 0, &flagsOut, ctx);
}

- (void)dealloc {
    [caLink invalidate];
    caLink = nil;
}
@end

#define EXPORT __attribute__((visibility("default")))

EXPORT CVReturn CVDisplayLinkCreateWithCGDisplay(uint32_t displayID, void **displayLinkOut) {
    if (!displayLinkOut) return kCVReturnInvalidArgument;
    ShimCVDisplayLink *dl = [ShimCVDisplayLink new];
    *displayLinkOut = (void *)CFBridgingRetain(dl);
    return kCVReturnSuccess;
}

EXPORT CVReturn CVDisplayLinkCreateWithActiveCGDisplays(void **displayLinkOut) {
    return CVDisplayLinkCreateWithCGDisplay(1, displayLinkOut);
}

EXPORT CVTime CVDisplayLinkGetNominalOutputVideoRefreshPeriod(void *displayLink) {
    CVTime t = { .timeValue = 1, .timeScale = (int32_t)MAX(gCVHz, 1), .flags = 0 };
    return t;
}

EXPORT CVReturn CVDisplayLinkSetOutputCallback(void *displayLink, ShimCVDisplayLinkOutputCallback callback, void *userInfo) {
    if (!displayLink) return kCVReturnInvalidArgument;
    ShimCVDisplayLink *dl = (__bridge ShimCVDisplayLink *)displayLink;
    dl->callback = callback;
    dl->userInfo = userInfo;
    return kCVReturnSuccess;
}

EXPORT CVReturn CVDisplayLinkSetCurrentCGDisplay(void *displayLink, uint32_t displayID) {
    return displayLink ? kCVReturnSuccess : kCVReturnInvalidArgument;
}

EXPORT CVReturn CVDisplayLinkSetCurrentCGDisplayFromOpenGLContext(void *displayLink, void *cglContext, void *cglPixelFormat) {
    return displayLink ? kCVReturnSuccess : kCVReturnInvalidArgument;
}

EXPORT CVReturn CVDisplayLinkStart(void *displayLink) {
    if (!displayLink) return kCVReturnInvalidArgument;
    ShimCVDisplayLink *dl = (__bridge ShimCVDisplayLink *)displayLink;
    if (dl->running) return kCVReturnDisplayLinkAlreadyRunning;
    dl->running = YES;
    void (^attach)(void) = ^{
        if (!dl->running || dl->caLink) return;
        dl->caLink = [CADisplayLink displayLinkWithTarget:dl selector:@selector(tick:)];
        [gCVLock lock];
        BOOL paused = gCVBackgrounded;
        [gCVLock unlock];
        dl->caLink.paused = paused;
        [dl->caLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    };
    if (NSThread.isMainThread) attach();
    else dispatch_sync(dispatch_get_main_queue(), attach);
    return kCVReturnSuccess;
}

EXPORT CVReturn CVDisplayLinkStop(void *displayLink) {
    if (!displayLink) return kCVReturnInvalidArgument;
    ShimCVDisplayLink *dl = (__bridge ShimCVDisplayLink *)displayLink;
    if (!dl->running) return kCVReturnDisplayLinkNotRunning;
    dl->running = NO;
    CADisplayLink *link = dl->caLink;
    dl->caLink = nil;
    if (link) {
        if (NSThread.isMainThread) [link invalidate];
        else dispatch_async(dispatch_get_main_queue(), ^{ [link invalidate]; });
    }
    return kCVReturnSuccess;
}

EXPORT Boolean CVDisplayLinkIsRunning(void *displayLink) {
    if (!displayLink) return false;
    ShimCVDisplayLink *dl = (__bridge ShimCVDisplayLink *)displayLink;
    return dl->running ? true : false;
}

EXPORT void *CVDisplayLinkRetain(void *displayLink) {
    return displayLink ? (void *)CFRetain(displayLink) : NULL;
}

EXPORT void CVDisplayLinkRelease(void *displayLink) {
    if (!displayLink) return;
    ShimCVDisplayLink *dl = (__bridge ShimCVDisplayLink *)displayLink;
    if (CFGetRetainCount(displayLink) <= 1 && dl->caLink) {
        CADisplayLink *link = dl->caLink;
        dl->caLink = nil;
        dl->running = NO;
        if (NSThread.isMainThread) [link invalidate];
        else dispatch_async(dispatch_get_main_queue(), ^{ [link invalidate]; });
    }
    CFRelease(displayLink);
}
