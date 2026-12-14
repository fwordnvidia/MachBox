// Background Metal GPU gate: synchronously blocks new GPU submissions when UIKit leaves the
// foreground, drains in-flight command buffers on a background task, and resumes on foreground.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <stdatomic.h>
#include <unistd.h>

static _Atomic int gBgBlocked = 0;
static _Atomic int gAppKitManagesGate = 0;
static _Atomic int gHasBgSkippedCBs = 0;
static pthread_mutex_t gBgMu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t gCBBoxMu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t gBgCond = PTHREAD_COND_INITIALIZER;
static pthread_cond_t gDrainCond = PTHREAD_COND_INITIALIZER;
static int gInFlightCB = 0;

static IMP gOrigCommit = NULL;
static IMP gOrigAddCompleted = NULL;
static IMP gOrigAddScheduled = NULL;
static IMP gOrigWaitCompleted = NULL;
static IMP gOrigWaitScheduled = NULL;
static IMP gOrigStatus = NULL;
static IMP gOrigNextDrawable = NULL;
static _Atomic int gBgBlockLogged = 0;
static const void *kShimCBBoxKey = &kShimCBBoxKey;

@interface ShimCBHandlerBox : NSObject {
@public
    NSMutableArray<MTLCommandBufferHandler> *_scheduled;
    NSMutableArray<MTLCommandBufferHandler> *_completed;
    BOOL _skippedInBg;
}
@end

@implementation ShimCBHandlerBox
- (instancetype)init {
    if ((self = [super init])) {
        _scheduled = [NSMutableArray new];
        _completed = [NSMutableArray new];
    }
    return self;
}
@end

// IMPORTANT: Never use @synchronized(cb) on guest MTLCommandBuffer objects!
// Unity's Metal backend holds objc_sync_enter(cmdBuf) across [cmdBuf commit] +
// [cmdBuf waitUntilCompleted], which deadlocks if a Metal completion handler tries
// to acquire objc_sync_enter(cmdBuf). Always guard box state with gCBBoxMu.
static ShimCBHandlerBox *ShimGetCBBoxLocked(id cb, BOOL create) {
    if (!cb) return nil;
    ShimCBHandlerBox *box = objc_getAssociatedObject(cb, kShimCBBoxKey);
    if (!box && create) {
        box = [ShimCBHandlerBox new];
        objc_setAssociatedObject(cb, kShimCBBoxKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return box;
}

static BOOL ShimIsCBSkippedInBg(id cb) {
    if (!cb || !atomic_load_explicit(&gHasBgSkippedCBs, memory_order_acquire)) return NO;
    pthread_mutex_lock(&gCBBoxMu);
    ShimCBHandlerBox *box = ShimGetCBBoxLocked(cb, NO);
    BOOL skipped = (box && box->_skippedInBg);
    pthread_mutex_unlock(&gCBBoxMu);
    return skipped;
}

static void ShimLogBgBlock(const char *where) {
    if (atomic_fetch_add(&gBgBlockLogged, 1) < 5)
        NSLog(@"SHIM BG blocking %s while backgrounded", where);
}

static dispatch_queue_t ShimBgQueue(void);

// Returns YES if caller may proceed with GPU work, NO if backgrounded and caller must skip.
// Never blocks main thread or render worker threads (such as Unity's GfxDeviceWorker), which
// would deadlock main-thread foreground notifications when guest apps have runInBackground=true.
static BOOL ShimWaitIfBackgrounded(const char *where, BOOL allowNilSkip) {
    if (!atomic_load_explicit(&gBgBlocked, memory_order_acquire)) return YES;
    ShimLogBgBlock(where);
    (void)allowNilSkip;
    if (![NSThread isMainThread]) {
        usleep(16000);
        if (!atomic_load_explicit(&gBgBlocked, memory_order_acquire)) return YES;
    }
    return NO;
}

static void ShimCBAddScheduled(id self, SEL _cmd, MTLCommandBufferHandler block) {
    if (block) {
        pthread_mutex_lock(&gCBBoxMu);
        ShimCBHandlerBox *box = ShimGetCBBoxLocked(self, YES);
        if (box) [box->_scheduled addObject:[block copy]];
        pthread_mutex_unlock(&gCBBoxMu);
    }
    if (gOrigAddScheduled) {
        ((void (*)(id, SEL, MTLCommandBufferHandler))gOrigAddScheduled)(self, _cmd, block);
    }
}

static void ShimCBAddCompleted(id self, SEL _cmd, MTLCommandBufferHandler block) {
    if (block) {
        pthread_mutex_lock(&gCBBoxMu);
        ShimCBHandlerBox *box = ShimGetCBBoxLocked(self, YES);
        if (box) [box->_completed addObject:[block copy]];
        pthread_mutex_unlock(&gCBBoxMu);
    }
    if (gOrigAddCompleted) {
        ((void (*)(id, SEL, MTLCommandBufferHandler))gOrigAddCompleted)(self, _cmd, block);
    }
}

static void ShimCBWaitScheduled(id self, SEL _cmd) {
    if (ShimIsCBSkippedInBg(self)) return;
    if (gOrigWaitScheduled) {
        ((void (*)(id, SEL))gOrigWaitScheduled)(self, _cmd);
    }
}

static void ShimCBWaitCompleted(id self, SEL _cmd) {
    if (ShimIsCBSkippedInBg(self)) return;
    if (gOrigWaitCompleted) {
        ((void (*)(id, SEL))gOrigWaitCompleted)(self, _cmd);
    }
}

static MTLCommandBufferStatus ShimCBStatus(id self, SEL _cmd) {
    if (ShimIsCBSkippedInBg(self)) return MTLCommandBufferStatusCompleted;
    if (gOrigStatus) {
        return ((MTLCommandBufferStatus (*)(id, SEL))gOrigStatus)(self, _cmd);
    }
    return MTLCommandBufferStatusNotEnqueued;
}

static void ShimDropCBInBackground(id self) {
    atomic_store_explicit(&gHasBgSkippedCBs, 1, memory_order_release);
    NSArray<MTLCommandBufferHandler> *sched = nil;
    NSArray<MTLCommandBufferHandler> *comp = nil;
    pthread_mutex_lock(&gCBBoxMu);
    ShimCBHandlerBox *box = ShimGetCBBoxLocked(self, YES);
    if (box) {
        box->_skippedInBg = YES;
        sched = [box->_scheduled copy];
        comp = [box->_completed copy];
        [box->_scheduled removeAllObjects];
        [box->_completed removeAllObjects];
    }
    pthread_mutex_unlock(&gCBBoxMu);
    if (sched.count > 0 || comp.count > 0) {
        id<MTLCommandBuffer> cbRef = (id<MTLCommandBuffer>)self;
        dispatch_async(ShimBgQueue(), ^{
            for (MTLCommandBufferHandler h in sched) h(cbRef);
            for (MTLCommandBufferHandler h in comp) h(cbRef);
        });
    }
}

static void ShimCBCommit(id self, SEL _cmd) {
    if (!ShimWaitIfBackgrounded("MTLCommandBuffer.commit", NO)) {
        ShimDropCBInBackground(self);
        return;
    }
    pthread_mutex_lock(&gBgMu);
    if (atomic_load_explicit(&gBgBlocked, memory_order_acquire)) {
        pthread_mutex_unlock(&gBgMu);
        ShimLogBgBlock("MTLCommandBuffer.commit");
        ShimDropCBInBackground(self);
        return;
    }
    gInFlightCB++;
    pthread_mutex_unlock(&gBgMu);

    void (^cleanupBlock)(id<MTLCommandBuffer>) = ^(id<MTLCommandBuffer> b) {
        pthread_mutex_lock(&gCBBoxMu);
        ShimCBHandlerBox *box = objc_getAssociatedObject(b, kShimCBBoxKey);
        if (box) {
            [box->_scheduled removeAllObjects];
            [box->_completed removeAllObjects];
        }
        pthread_mutex_unlock(&gCBBoxMu);
        pthread_mutex_lock(&gBgMu);
        if (gInFlightCB > 0) gInFlightCB--;
        if (gInFlightCB == 0) pthread_cond_broadcast(&gDrainCond);
        pthread_mutex_unlock(&gBgMu);
    };
    if (gOrigAddCompleted) {
        ((void (*)(id, SEL, MTLCommandBufferHandler))gOrigAddCompleted)(self, @selector(addCompletedHandler:), cleanupBlock);
    } else {
        [(id<MTLCommandBuffer>)self addCompletedHandler:cleanupBlock];
    }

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

__attribute__((visibility("default"))) void ShimBgGateSetAppKitManaged(BOOL managed) {
    atomic_store_explicit(&gAppKitManagesGate, managed ? 1 : 0, memory_order_release);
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
        Class cbCls = object_getClass(cb);
        Method cm = class_getInstanceMethod(cbCls, @selector(commit));
        if (cm) gOrigCommit = method_setImplementation(cm, (IMP)ShimCBCommit);
        Method mSched = class_getInstanceMethod(cbCls, @selector(addScheduledHandler:));
        if (mSched) gOrigAddScheduled = method_setImplementation(mSched, (IMP)ShimCBAddScheduled);
        Method mComp = class_getInstanceMethod(cbCls, @selector(addCompletedHandler:));
        if (mComp) gOrigAddCompleted = method_setImplementation(mComp, (IMP)ShimCBAddCompleted);
        Method mWaitSched = class_getInstanceMethod(cbCls, @selector(waitUntilScheduled));
        if (mWaitSched) gOrigWaitScheduled = method_setImplementation(mWaitSched, (IMP)ShimCBWaitScheduled);
        Method mWaitComp = class_getInstanceMethod(cbCls, @selector(waitUntilCompleted));
        if (mWaitComp) gOrigWaitCompleted = method_setImplementation(mWaitComp, (IMP)ShimCBWaitCompleted);
        Method mStatus = class_getInstanceMethod(cbCls, @selector(status));
        if (mStatus) gOrigStatus = method_setImplementation(mStatus, (IMP)ShimCBStatus);
    }
    Method nm = class_getInstanceMethod(CAMetalLayer.class, @selector(nextDrawable));
    if (nm) gOrigNextDrawable = method_setImplementation(nm, (IMP)ShimLayerNextDrawable);

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) {
        if (atomic_load_explicit(&gAppKitManagesGate, memory_order_acquire)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) {
                    ShimBgEnter("didEnterBackground-fallback");
                }
            });
            return;
        }
        ShimBgEnter("didEnterBackground");
    }];
    [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) { ShimBgLeave("willEnterForeground"); }];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) { ShimBgLeave("didBecomeActive"); }];

    NSLog(@"SHIM BG gate installed (commit=%s nextDrawable=%s)",
          gOrigCommit ? "hooked" : "miss", gOrigNextDrawable ? "hooked" : "miss");
}
