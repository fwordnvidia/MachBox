// Minimal CVDisplayLink implementation backed by a dedicated high-priority
// background GCD timer matching macOS CVDisplayLink's background-thread callback
// contract (avoids main-thread deadlock when SDL2's Cocoa_GL_SwapWindow blocks
// on swapIntervalCond via pthread_cond_wait on the main thread).
#import <UIKit/UIKit.h>
#import <CoreVideo/CVBase.h>
#import <CoreVideo/CVReturn.h>
#import <mach/mach_time.h>
#import <pthread.h>
#import <stdatomic.h>

typedef CVReturn (*ShimCVDisplayLinkOutputCallback)(void *displayLink,
                                                    const CVTimeStamp *inNow,
                                                    const CVTimeStamp *inOutputTime,
                                                    CVOptionFlags flagsIn,
                                                    CVOptionFlags *flagsOut,
                                                    void *displayLinkContext);

static NSInteger gCVHz = 60;
static NSHashTable *gCVLinks;
static atomic_int gCVBackgrounded = 0;
static NSLock *gCVLock;
static dispatch_queue_t gCVQueue;
static const void *const kCVQueueSpecificKey = &kCVQueueSpecificKey;

@class ShimCVDisplayLink;

static void ShimCVUpdatePausedState(BOOL paused);

static void ShimRefreshCVHz(void) {
    NSInteger hz = UIScreen.mainScreen.maximumFramesPerSecond;
    if (hz > 0) gCVHz = hz;
}

__attribute__((constructor)) static void MeasureCVHz(void) {
    gCVLock = [NSLock new];
    gCVLinks = [NSHashTable weakObjectsHashTable];
    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    gCVQueue = dispatch_queue_create("com.machbox.cvdisplaylink", attr);
    dispatch_queue_set_specific(gCVQueue, kCVQueueSpecificKey, (void *)1, NULL);
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil
                usingBlock:^(__unused NSNotification *n) { ShimCVUpdatePausedState(YES); }];
    [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:nil
                usingBlock:^(__unused NSNotification *n) { ShimCVUpdatePausedState(NO); }];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) { ShimRefreshCVHz(); ShimCVUpdatePausedState(NO); }];
    [nc addObserverForName:UISceneDidEnterBackgroundNotification object:nil queue:nil
                usingBlock:^(__unused NSNotification *n) { ShimCVUpdatePausedState(YES); }];
    [nc addObserverForName:UISceneWillEnterForegroundNotification object:nil queue:nil
                usingBlock:^(__unused NSNotification *n) { ShimCVUpdatePausedState(NO); }];
    [nc addObserverForName:UISceneDidActivateNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) { ShimRefreshCVHz(); ShimCVUpdatePausedState(NO); }];
    dispatch_async(dispatch_get_main_queue(), ^{ ShimRefreshCVHz(); });
}

@interface ShimCVDisplayLink : NSObject {
@public
    pthread_mutex_t lock;
    ShimCVDisplayLinkOutputCallback callback;
    void *userInfo;
    dispatch_source_t timer;
    BOOL running;
    uint64_t frameCount;
    uint64_t bgTickCount;
    atomic_int apiRefCount;
}
@end

static void ShimCVUpdatePausedState(BOOL paused) {
    atomic_store_explicit(&gCVBackgrounded, paused ? 1 : 0, memory_order_release);
}

@implementation ShimCVDisplayLink
- (instancetype)init {
    if ((self = [super init])) {
        pthread_mutex_init(&lock, NULL);
        [gCVLock lock];
        [gCVLinks addObject:self];
        [gCVLock unlock];
    }
    return self;
}

- (void)fireTick {
    // Keep a low-rate (~4 Hz) VSync heartbeat while backgrounded so macOS guests
    // with runInBackground=true (e.g. Unity GfxDevice::WaitForVSync on main-thread
    // NSTimer) never deadlock the main runloop waiting on m_VSyncSemaphore. All GPU
    // drawables and MTLCommandBuffer commits remain strictly dropped by BackgroundGate.
    if (atomic_load_explicit(&gCVBackgrounded, memory_order_acquire) != 0) {
        uint64_t div = (uint64_t)MAX(gCVHz / 4, 4);
        if ((++bgTickCount % div) != 0) return;
    }

    pthread_mutex_lock(&lock);
    ShimCVDisplayLinkOutputCallback cb = callback;
    void *ctx = userInfo;
    BOOL isRunning = running;
    uint64_t fc = frameCount;
    if (cb && isRunning) frameCount++;
    pthread_mutex_unlock(&lock);
    if (!cb || !isRunning) return;

    int64_t period = (int64_t)(1000000 / MAX(gCVHz, 1));
    uint64_t nowHost = mach_absolute_time();
    CVTimeStamp now = {0};
    now.version = 0;
    now.videoTimeScale = 1000000;
    now.videoTime = (int64_t)fc * period;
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

- (void)stopTimer {
    pthread_mutex_lock(&lock);
    running = NO;
    callback = NULL;
    userInfo = NULL;
    dispatch_source_t t = timer;
    timer = nil;
    pthread_mutex_unlock(&lock);
    if (t) {
        dispatch_source_cancel(t);
    }
    if (gCVQueue && dispatch_get_specific(kCVQueueSpecificKey) == NULL) {
        dispatch_sync(gCVQueue, ^{});
    }
}

- (void)dealloc {
    pthread_mutex_lock(&lock);
    running = NO;
    callback = NULL;
    userInfo = NULL;
    dispatch_source_t t = timer;
    timer = nil;
    pthread_mutex_unlock(&lock);
    if (t) dispatch_source_cancel(t);
    pthread_mutex_destroy(&lock);
}
@end

#define EXPORT __attribute__((visibility("default")))

EXPORT CVReturn CVDisplayLinkCreateWithCGDisplay(uint32_t displayID, void **displayLinkOut) {
    (void)displayID;
    if (!displayLinkOut) return kCVReturnInvalidArgument;
    ShimCVDisplayLink *dl = [ShimCVDisplayLink new];
    atomic_init(&dl->apiRefCount, 1);
    *displayLinkOut = (void *)CFBridgingRetain(dl);
    return kCVReturnSuccess;
}

EXPORT CVReturn CVDisplayLinkCreateWithActiveCGDisplays(void **displayLinkOut) {
    return CVDisplayLinkCreateWithCGDisplay(1, displayLinkOut);
}

EXPORT CVTime CVDisplayLinkGetNominalOutputVideoRefreshPeriod(void *displayLink) {
    (void)displayLink;
    CVTime t = { .timeValue = 1, .timeScale = (int32_t)MAX(gCVHz, 1), .flags = 0 };
    return t;
}

EXPORT CVReturn CVDisplayLinkSetOutputCallback(void *displayLink, ShimCVDisplayLinkOutputCallback callback, void *userInfo) {
    if (!displayLink) return kCVReturnInvalidArgument;
    ShimCVDisplayLink *dl = (__bridge ShimCVDisplayLink *)displayLink;
    pthread_mutex_lock(&dl->lock);
    dl->callback = callback;
    dl->userInfo = userInfo;
    pthread_mutex_unlock(&dl->lock);
    return kCVReturnSuccess;
}

EXPORT CVReturn CVDisplayLinkSetCurrentCGDisplay(void *displayLink, uint32_t displayID) {
    (void)displayID;
    return displayLink ? kCVReturnSuccess : kCVReturnInvalidArgument;
}

EXPORT CVReturn CVDisplayLinkSetCurrentCGDisplayFromOpenGLContext(void *displayLink, void *cglContext, void *cglPixelFormat) {
    (void)cglContext; (void)cglPixelFormat;
    return displayLink ? kCVReturnSuccess : kCVReturnInvalidArgument;
}

EXPORT CVReturn CVDisplayLinkStart(void *displayLink) {
    if (!displayLink) return kCVReturnInvalidArgument;
    ShimCVDisplayLink *dl = (__bridge ShimCVDisplayLink *)displayLink;
    pthread_mutex_lock(&dl->lock);
    if (dl->running) {
        pthread_mutex_unlock(&dl->lock);
        return kCVReturnDisplayLinkAlreadyRunning;
    }
    dl->running = YES;
    if (!gCVQueue) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        gCVQueue = dispatch_queue_create("com.machbox.cvdisplaylink", attr);
        dispatch_queue_set_specific(gCVQueue, kCVQueueSpecificKey, (void *)1, NULL);
    }
    uint64_t intervalNs = (uint64_t)(NSEC_PER_SEC / MAX(gCVHz, 60));
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT, gCVQueue);
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, (int64_t)intervalNs), intervalNs, 0);
    __weak ShimCVDisplayLink *weakDL = dl;
    dispatch_source_set_event_handler(t, ^{
        ShimCVDisplayLink *strongDL = weakDL;
        if (strongDL) [strongDL fireTick];
    });
    dl->timer = t;
    pthread_mutex_unlock(&dl->lock);
    dispatch_resume(t);
    return kCVReturnSuccess;
}

EXPORT CVReturn CVDisplayLinkStop(void *displayLink) {
    if (!displayLink) return kCVReturnInvalidArgument;
    ShimCVDisplayLink *dl = (__bridge ShimCVDisplayLink *)displayLink;
    pthread_mutex_lock(&dl->lock);
    if (!dl->running) {
        pthread_mutex_unlock(&dl->lock);
        return kCVReturnDisplayLinkNotRunning;
    }
    dl->running = NO;
    dispatch_source_t t = dl->timer;
    dl->timer = nil;
    pthread_mutex_unlock(&dl->lock);
    if (t) dispatch_source_cancel(t);
    if (gCVQueue && dispatch_get_specific(kCVQueueSpecificKey) == NULL) {
        dispatch_sync(gCVQueue, ^{});
    }
    return kCVReturnSuccess;
}

EXPORT Boolean CVDisplayLinkIsRunning(void *displayLink) {
    if (!displayLink) return false;
    ShimCVDisplayLink *dl = (__bridge ShimCVDisplayLink *)displayLink;
    pthread_mutex_lock(&dl->lock);
    BOOL r = dl->running;
    pthread_mutex_unlock(&dl->lock);
    return r ? true : false;
}

EXPORT void *CVDisplayLinkRetain(void *displayLink) {
    if (!displayLink) return NULL;
    ShimCVDisplayLink *dl = (__bridge ShimCVDisplayLink *)displayLink;
    atomic_fetch_add(&dl->apiRefCount, 1);
    return (void *)CFRetain(displayLink);
}

EXPORT void CVDisplayLinkRelease(void *displayLink) {
    if (!displayLink) return;
    ShimCVDisplayLink *dl = (__bridge ShimCVDisplayLink *)displayLink;
    if (atomic_fetch_sub(&dl->apiRefCount, 1) == 1) {
        [dl stopTimer];
    }
    CFRelease(displayLink);
}
