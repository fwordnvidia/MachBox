// Background Metal GPU gate: synchronously blocks new GPU submissions when UIKit leaves the
// foreground, drains in-flight command buffers on a background task, and resumes on foreground.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <stdatomic.h>

static _Atomic int gBgBlocked = 0;
static pthread_mutex_t gBgMu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t gBgCond = PTHREAD_COND_INITIALIZER;
static pthread_cond_t gDrainCond = PTHREAD_COND_INITIALIZER;
static int gInFlightCB = 0;
static _Thread_local int gMainWaitDepth = 0;

static IMP gOrigCommit = NULL;
static IMP gOrigNextDrawable = NULL;
static _Atomic int gBgBlockLogged = 0;

static void ShimLogBgBlock(const char *where) {
    if (atomic_fetch_add(&gBgBlockLogged, 1) < 5)
        NSLog(@"SHIM BG blocking %s while backgrounded", where);
}

// Returns YES if caller may proceed, NO if main-thread recursion forced a safe skip.
static BOOL ShimWaitIfBackgrounded(const char *where, BOOL allowMainNilSkip) {
    if (!atomic_load_explicit(&gBgBlocked, memory_order_acquire)) return YES;
    ShimLogBgBlock(where);
    if ([NSThread isMainThread]) {
        if (allowMainNilSkip || gMainWaitDepth > 0) return NO;
        gMainWaitDepth++;
        while (atomic_load_explicit(&gBgBlocked, memory_order_acquire))
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
        gMainWaitDepth--;
        return YES;
    }
    pthread_mutex_lock(&gBgMu);
    while (atomic_load_explicit(&gBgBlocked, memory_order_acquire))
        pthread_cond_wait(&gBgCond, &gBgMu);
    pthread_mutex_unlock(&gBgMu);
    return YES;
}

static void ShimCBCommit(id self, SEL _cmd) {
    if (!ShimWaitIfBackgrounded("MTLCommandBuffer.commit", NO)) {
        NSLog(@"SHIM BG skipped re-entrant main-thread commit while backgrounded");
        return;
    }
    pthread_mutex_lock(&gBgMu);
    while (atomic_load_explicit(&gBgBlocked, memory_order_acquire)) {
        if ([NSThread isMainThread]) {
            pthread_mutex_unlock(&gBgMu);
            if (!ShimWaitIfBackgrounded("MTLCommandBuffer.commit", NO)) return;
            pthread_mutex_lock(&gBgMu);
        } else {
            pthread_cond_wait(&gBgCond, &gBgMu);
        }
    }
    gInFlightCB++;
    pthread_mutex_unlock(&gBgMu);

    [(id<MTLCommandBuffer>)self addCompletedHandler:^(__unused id<MTLCommandBuffer> b) {
        pthread_mutex_lock(&gBgMu);
        if (gInFlightCB > 0) gInFlightCB--;
        if (gInFlightCB == 0) pthread_cond_broadcast(&gDrainCond);
        pthread_mutex_unlock(&gBgMu);
    }];

    ((void (*)(id, SEL))gOrigCommit)(self, _cmd);
}

static id ShimLayerNextDrawable(id self, SEL _cmd) {
    if (!ShimWaitIfBackgrounded("CAMetalLayer.nextDrawable", YES))
        return nil;
    return ((id (*)(id, SEL))gOrigNextDrawable)(self, _cmd);
}

static dispatch_queue_t ShimBgQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("shim.bg-lifecycle",
                                  dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    });
    return q;
}

static void ShimBgEnter(const char *reason) {
    int prev = atomic_exchange_explicit(&gBgBlocked, 1, memory_order_acq_rel);
    if (prev) return;
    NSLog(@"SHIM BG gate closed (%s)", reason);

    UIApplication *app = UIApplication.sharedApplication;
    __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
    task = [app beginBackgroundTaskWithName:@"SHIM Metal drain" expirationHandler:^{
        UIBackgroundTaskIdentifier exp = task;
        task = UIBackgroundTaskInvalid;
        if (exp != UIBackgroundTaskInvalid) [app endBackgroundTask:exp];
    }];

    dispatch_async(ShimBgQueue(), ^{
        struct timespec dl;
        clock_gettime(CLOCK_REALTIME, &dl);
        dl.tv_sec += 2;
        dl.tv_nsec += 500000000L;
        if (dl.tv_nsec >= 1000000000L) { dl.tv_sec++; dl.tv_nsec -= 1000000000L; }

        pthread_mutex_lock(&gBgMu);
        while (gInFlightCB > 0 && atomic_load_explicit(&gBgBlocked, memory_order_acquire)) {
            if (pthread_cond_timedwait(&gDrainCond, &gBgMu, &dl) == ETIMEDOUT) break;
        }
        int rem = gInFlightCB;
        pthread_mutex_unlock(&gBgMu);
        NSLog(@"SHIM BG drained (inFlight=%d)", rem);

        dispatch_async(dispatch_get_main_queue(), ^{
            UIBackgroundTaskIdentifier done = task;
            task = UIBackgroundTaskInvalid;
            if (done != UIBackgroundTaskInvalid) [app endBackgroundTask:done];
        });
    });
}

static void ShimBgLeave(const char *reason) {
    pthread_mutex_lock(&gBgMu);
    int prev = atomic_exchange_explicit(&gBgBlocked, 0, memory_order_acq_rel);
    pthread_cond_broadcast(&gBgCond);
    pthread_mutex_unlock(&gBgMu);
    if (prev) {
        atomic_store(&gBgBlockLogged, 0);
        NSLog(@"SHIM BG gate opened (%s)", reason);
    }
}

__attribute__((visibility("default"))) BOOL ShimBgGateIsBlocked(void) {
    return atomic_load_explicit(&gBgBlocked, memory_order_acquire) != 0;
}

__attribute__((visibility("default"))) BOOL ShimBgGateWait(const char *where, BOOL allowMainNilSkip) {
    return ShimWaitIfBackgrounded(where, allowMainNilSkip);
}

__attribute__((visibility("default"))) void ShimBgGateEnter(const char *reason) {
    ShimBgEnter(reason);
}

__attribute__((visibility("default"))) void ShimBgGateLeave(const char *reason) {
    ShimBgLeave(reason);
}

__attribute__((constructor)) static void ShimBackgroundGateInit(void) {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSNumber *flag = info[@"SHIMBackgroundGate"];
    if (flag && !flag.boolValue) {
        NSLog(@"SHIM BG gate disabled by Info.plist");
        return;
    }
    if ([info[@"SHIMNoEarlyMetal"] boolValue]) {
        NSLog(@"SHIM BG gate skipped (SHIMNoEarlyMetal)");
        return;
    }

    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    if (cb) {
        Method cm = class_getInstanceMethod(object_getClass(cb), @selector(commit));
        if (cm) gOrigCommit = method_setImplementation(cm, (IMP)ShimCBCommit);
    }
    Method nm = class_getInstanceMethod(CAMetalLayer.class, @selector(nextDrawable));
    if (nm) gOrigNextDrawable = method_setImplementation(nm, (IMP)ShimLayerNextDrawable);

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) { ShimBgEnter("didEnterBackground"); }];
    [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) { ShimBgLeave("willEnterForeground"); }];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) { ShimBgLeave("didBecomeActive"); }];

    NSLog(@"SHIM BG gate installed (commit=%s nextDrawable=%s)",
          gOrigCommit ? "hooked" : "miss", gOrigNextDrawable ? "hooked" : "miss");
}
