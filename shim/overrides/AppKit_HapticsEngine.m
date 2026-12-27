// Singleton Core Haptics engine + virtual GCController.haptics proxy for iPhone Taptic Engine.
// External physical controllers and iPads without Taptic Engine pass through untouched.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreHaptics/CoreHaptics.h>
#import <GameController/GameController.h>
#import <dlfcn.h>
#import <math.h>
#import <pthread.h>
#import <stdatomic.h>
#import <time.h>

#import "HapticsCore.h"

#define EXPORT __attribute__((visibility("default")))

typedef void (*ShimAudioNotifyFn)(uint64_t nowMs);
typedef int (*ShimAudioPollFn)(float *outIntensity, float *outSharpness);
typedef BOOL (*ShimNS2IsConnectedFn)(void);
typedef void (*ShimNS2SendRumbleFn)(float lowAmp, float highAmp);
typedef void (*MCHapticsSubmitNativeFn)(float large, float small);
typedef void (*MCHapticsSubmitAudioFn)(float low, float high);
typedef bool (*MCHapticsHasExternalFn)(void);

static inline MCHapticsSubmitNativeFn ShimResolveMCSubmitNative(void) {
    return (MCHapticsSubmitNativeFn)dlsym(RTLD_DEFAULT, "machbox_haptics_submit_native_f32");
}

static inline MCHapticsSubmitAudioFn ShimResolveMCSubmitAudio(void) {
    return (MCHapticsSubmitAudioFn)dlsym(RTLD_DEFAULT, "machbox_haptics_submit_audio_impulse");
}

static inline MCHapticsHasExternalFn ShimResolveMCHasExternal(void) {
    return (MCHapticsHasExternalFn)dlsym(RTLD_DEFAULT, "machbox_haptics_has_external");
}

static inline ShimNS2IsConnectedFn ShimResolveNS2IsConnected(void) {
    return (ShimNS2IsConnectedFn)dlsym(RTLD_DEFAULT, "ShimNS2IsConnected");
}

static inline ShimNS2SendRumbleFn ShimResolveNS2SendRumble(void) {
    return (ShimNS2SendRumbleFn)dlsym(RTLD_DEFAULT, "ShimNS2SendRumble");
}

static inline uint64_t ShimHapticsNowMs(void) {
    struct timespec ts = {0};
    clock_gettime(CLOCK_UPTIME_RAW, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static ShimHapticsMode ShimReadHapticsModePref(void) {
    const char *env = getenv("SHIM_HAPTICS_MODE");
    NSString *s = nil;
    if (env && env[0]) {
        s = [[NSString stringWithUTF8String:env] lowercaseString];
    } else {
        NSString *ud = [NSUserDefaults.standardUserDefaults stringForKey:@"MCHapticsMode"];
        NSString *relCh = [[NSBundle.mainBundle.infoDictionary[@"MCReleaseChannel"] ?: @"beta" description] lowercaseString];
        NSString *defMode = [relCh isEqualToString:@"stable"] ? @"off" : @"auto";
        s = ud ? [ud lowercaseString] : defMode;
    }
    if ([s isEqualToString:@"off"] || [s isEqualToString:@"0"] || [s isEqualToString:@"false"]) return SHIM_HAPTICS_OFF;
    if ([s isEqualToString:@"native"] || [s isEqualToString:@"native_only"] ||
        [s isEqualToString:@"rumble"] || [s isEqualToString:@"rumble_only"]) return SHIM_HAPTICS_NATIVE_ONLY;
    if ([s isEqualToString:@"audio"] || [s isEqualToString:@"audio_assist"]) return SHIM_HAPTICS_AUDIO_ASSIST;
    return SHIM_HAPTICS_AUTO;
}

static ShimHapticsStrength ShimReadHapticsStrengthPref(void) {
    const char *env = getenv("SHIM_HAPTICS_STRENGTH");
    NSString *s = nil;
    if (env && env[0]) {
        s = [[NSString stringWithUTF8String:env] lowercaseString];
    } else {
        NSString *ud = [NSUserDefaults.standardUserDefaults stringForKey:@"MCHapticsStrength"];
        s = ud ? [ud lowercaseString] : @"medium";
    }
    if ([s isEqualToString:@"low"] || [s isEqualToString:@"weak"]) return SHIM_HAPTICS_STRENGTH_LOW;
    if ([s isEqualToString:@"high"] || [s isEqualToString:@"strong"]) return SHIM_HAPTICS_STRENGTH_HIGH;
    return SHIM_HAPTICS_STRENGTH_MEDIUM;
}

static NSString *ShimSanitizedProfileName(NSString *raw) {
    if (!raw.length) return @"default";
    NSMutableString *out = [NSMutableString new];
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar c = [raw characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-') {
            [out appendFormat:@"%C", c];
        } else {
            [out appendString:@"_"];
        }
    }
    NSString *trimmed = [out stringByReplacingOccurrencesOfString:@".." withString:@"_"];
    return trimmed.length ? trimmed : @"default";
}

static NSString *ShimHapticsProfileDirPath(void) {
    NSString *appSup = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    if (!appSup.length) appSup = NSTemporaryDirectory();
    return [[appSup stringByAppendingPathComponent:@"MacContainer"] stringByAppendingPathComponent:@"haptics_profiles"];
}

static _Atomic uint64_t g_shim_haptics_ex_count = 0;
static _Atomic uint64_t g_shim_haptics_last_ex_log_ms = 0;
static _Atomic bool g_shim_engine_running_atomic = false;
static _Atomic bool g_shim_app_active_atomic = false;

static void ShimHapticsHandleException(const char *site, NSException *ex) {
    atomic_store_explicit(&g_shim_engine_running_atomic, false, memory_order_release);
    uint64_t total = atomic_fetch_add_explicit(&g_shim_haptics_ex_count, 1, memory_order_relaxed) + 1;
    uint64_t nowMs = ShimHapticsNowMs();
    uint64_t lastMs = atomic_load_explicit(&g_shim_haptics_last_ex_log_ms, memory_order_relaxed);
    if (total <= 8ULL || nowMs >= lastMs + 5000ULL) {
        if (total <= 8ULL ||
            atomic_compare_exchange_strong_explicit(&g_shim_haptics_last_ex_log_ms, &lastMs, nowMs,
                                                    memory_order_acq_rel, memory_order_relaxed)) {
            fprintf(stderr, "[ShimHaptics] caught NSException in %s: name=%s reason=%s (total=%llu)\n",
                    site ?: "unknown",
                    (ex.name ?: @"").UTF8String,
                    (ex.reason ?: @"").UTF8String,
                    (unsigned long long)total);
            fflush(stderr);
        }
    }
}

@interface ShimHapticsManager : NSObject {
@public
    pthread_mutex_t _lock;
    ShimDualMotorState _motorState;
    ShimHapticFingerprintRule _fpRules[SHIM_HAPTICS_MAX_FINGERPRINTS];
    uint32_t _fpCount;
}
@property (nonatomic, strong, nullable) CHHapticEngine *engine;
@property (nonatomic, strong, nullable) id<CHHapticAdvancedPatternPlayer> bedPlayer;
@property (nonatomic) BOOL engineRunning;
@property (nonatomic) BOOL bedPlaying;
@property (nonatomic) BOOL supportsHardwareHaptics;
@property (nonatomic) BOOL simTelemetryEnabled;
@property (nonatomic) ShimHapticsMode mode;
@property (nonatomic) ShimHapticsStrength strength;
@property (nonatomic, strong) NSMutableArray<CHHapticPattern *> *fpPatterns;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong, nullable) dispatch_source_t tickTimer;
@property (nonatomic) BOOL timerRunning;
@property (nonatomic) uint64_t lastNativeRumbleMs;
@property (nonatomic) uint64_t lastActionButtonMs;
@property (nonatomic) uint64_t activeSinceMs;
@property (nonatomic) uint64_t totalAudioFires;
@property (nonatomic) uint64_t totalNativeFires;
@property (nonatomic) uint64_t totalFingerprintFires;
@property (nonatomic) uint64_t outOfRangeEvents;
@property (nonatomic) uint64_t stuckMotorEvents;
@property (nonatomic) float leftPeak;
@property (nonatomic) float rightPeak;
@property (nonatomic) float lastIntensity;
@property (nonatomic) uint64_t lastDurationMs;
@property (nonatomic, copy) NSString *lastTriggerSource;
@property (nonatomic, copy) NSString *loadedProfileId;
@property (nonatomic) BOOL ns2RumbleActive;

+ (instancetype)shared;
- (void)reloadSettingsAndProfiles;
- (void)playButtonKind:(ShimHapticsButtonKind)kind value:(float)value;
- (void)submitMotorIsRight:(BOOL)isRight isTrigger:(BOOL)isTrigger intensity:(float)intensity durationMs:(uint64_t)durationMs;
- (NSDictionary *)telemetrySnapshot;
@end

@implementation ShimHapticsManager

+ (instancetype)shared {
    static ShimHapticsManager *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [[ShimHapticsManager alloc] init];
    });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        pthread_mutex_init(&_lock, NULL);
        shim_dual_motor_reset(&_motorState);
        _fpPatterns = [NSMutableArray new];
        _supportsHardwareHaptics = CHHapticEngine.capabilitiesForHardware.supportsHaptics;
        const char *simEnv = getenv("SHIM_SIM_HAPTICS_TELEMETRY");
#if TARGET_OS_SIMULATOR
        _simTelemetryEnabled = (!_supportsHardwareHaptics);
#else
        _simTelemetryEnabled = (!_supportsHardwareHaptics && simEnv && simEnv[0] && simEnv[0] != '0');
#endif
        if (simEnv && simEnv[0] == '0') _simTelemetryEnabled = NO;
        _queue = dispatch_queue_create("com.macosgametoios.haptics", DISPATCH_QUEUE_SERIAL);
        _lastTriggerSource = @"idle";
        _loadedProfileId = @"";
        atomic_store_explicit(&g_shim_engine_running_atomic, false, memory_order_release);
        atomic_store_explicit(&g_shim_app_active_atomic, false, memory_order_release);
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserver:self selector:@selector(onAppWillResignActive:) name:UIApplicationWillResignActiveNotification object:nil];
        [nc addObserver:self selector:@selector(onAppDidEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
        [nc addObserver:self selector:@selector(onAppDidBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
        [nc addObserver:self selector:@selector(onAudioSessionInterruption:) name:AVAudioSessionInterruptionNotification object:nil];
        __weak typeof(self) weakSelf = self;
        void (^checkActive)(void) = ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
                atomic_store_explicit(&g_shim_app_active_atomic, true, memory_order_release);
            }
        };
        if (NSThread.isMainThread) checkActive();
        else dispatch_async(dispatch_get_main_queue(), checkActive);
        [self reloadSettingsAndProfiles];
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    pthread_mutex_destroy(&_lock);
}

- (void)pauseForSuspend {
    atomic_store_explicit(&g_shim_engine_running_atomic, false, memory_order_release);
    atomic_store_explicit(&g_shim_app_active_atomic, false, memory_order_release);
    dispatch_async(self.queue, ^{
        pthread_mutex_lock(&self->_lock);
        [self stopBedLocked];
        self.engineRunning = NO;
        if (self.engine) {
            @try { [self.engine stopWithCompletionHandler:nil]; } @catch (NSException *ex) { ShimHapticsHandleException("pauseForSuspend.stop", ex); }
        }
        pthread_mutex_unlock(&self->_lock);
    });
}

- (void)onAppWillResignActive:(NSNotification *)note {
    (void)note;
    [self pauseForSuspend];
}

- (void)onAppDidEnterBackground:(NSNotification *)note {
    (void)note;
    [self pauseForSuspend];
}

- (void)onAppDidBecomeActive:(NSNotification *)note {
    (void)note;
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    atomic_store_explicit(&g_shim_app_active_atomic, true, memory_order_release);
    dispatch_async(self.queue, ^{
        pthread_mutex_lock(&self->_lock);
        [self ensureEngineReadyLocked];
        pthread_mutex_unlock(&self->_lock);
    });
}

- (void)onAudioSessionInterruption:(NSNotification *)note {
    NSNumber *typeVal = note.userInfo[AVAudioSessionInterruptionTypeKey];
    if (!typeVal) return;
    AVAudioSessionInterruptionType t = (AVAudioSessionInterruptionType)[typeVal unsignedIntegerValue];
    if (t == AVAudioSessionInterruptionTypeBegan) {
        [self pauseForSuspend];
    } else if (t == AVAudioSessionInterruptionTypeEnded) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
                [s onAppDidBecomeActive:nil];
            }
        });
    }
}

- (ShimAudioNotifyFn)resolveAudioNotify {
    static ShimAudioNotifyFn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fn = (ShimAudioNotifyFn)dlsym(RTLD_DEFAULT, "ShimAudioNotifyActionButton");
    });
    return fn;
}

- (ShimAudioPollFn)resolveAudioPoll {
    static ShimAudioPollFn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fn = (ShimAudioPollFn)dlsym(RTLD_DEFAULT, "ShimAudioPollTransientImpulse");
    });
    return fn;
}

- (void)ensureEngineReadyLocked {
    if (!self.supportsHardwareHaptics) return;
    if (!atomic_load_explicit(&g_shim_app_active_atomic, memory_order_acquire)) {
        self.engineRunning = NO;
        atomic_store_explicit(&g_shim_engine_running_atomic, false, memory_order_release);
        return;
    }
    if (!self.engine) {
        NSError *err = nil;
        CHHapticEngine *eng = nil;
        @try {
            eng = [[CHHapticEngine alloc] initAndReturnError:&err];
        } @catch (NSException *ex) {
            ShimHapticsHandleException("initAndReturnError", ex);
            return;
        }
        if (!eng || err) {
            NSLog(@"SHIM CoreHaptics init error: %@", err);
            return;
        }
        eng.playsHapticsOnly = YES;
        eng.autoShutdownEnabled = NO;
        __weak typeof(self) weakSelf = self;
        eng.resetHandler = ^{
            atomic_store_explicit(&g_shim_engine_running_atomic, false, memory_order_release);
            dispatch_async(weakSelf.queue, ^{
                __strong typeof(weakSelf) s = weakSelf;
                if (!s) return;
                pthread_mutex_lock(&s->_lock);
                s.engineRunning = NO;
                s.bedPlaying = NO;
                s.bedPlayer = nil;
                if (atomic_load_explicit(&g_shim_app_active_atomic, memory_order_acquire)) {
                    NSError *sErr = nil;
                    @try {
                        if ([s.engine startAndReturnError:&sErr]) {
                            s.engineRunning = YES;
                            atomic_store_explicit(&g_shim_engine_running_atomic, true, memory_order_release);
                        }
                    } @catch (NSException *ex) {
                        ShimHapticsHandleException("resetHandler.startAndReturnError", ex);
                    }
                }
                pthread_mutex_unlock(&s->_lock);
            });
        };
        eng.stoppedHandler = ^(CHHapticEngineStoppedReason reason) {
            (void)reason;
            atomic_store_explicit(&g_shim_engine_running_atomic, false, memory_order_release);
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            pthread_mutex_lock(&s->_lock);
            s.engineRunning = NO;
            s.bedPlaying = NO;
            pthread_mutex_unlock(&s->_lock);
        };
        self.engine = eng;
    }

    if (!self.engineRunning) {
        NSError *err = nil;
        @try {
            if ([self.engine startAndReturnError:&err]) {
                self.engineRunning = YES;
                atomic_store_explicit(&g_shim_engine_running_atomic, true, memory_order_release);
            }
        } @catch (NSException *ex) {
            ShimHapticsHandleException("ensureEngineReadyLocked.startAndReturnError", ex);
            self.engineRunning = NO;
            return;
        }
    }

    if (self.engine && self.engineRunning && !self.bedPlayer) {
        CHHapticEventParameter *pInt = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1.0f];
        CHHapticEventParameter *pShp = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0.22f];
        CHHapticEvent *ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                                           parameters:@[pInt, pShp]
                                                         relativeTime:0.0
                                                             duration:600.0];
        NSError *err = nil;
        CHHapticPattern *pat = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:&err];
        if (pat && !err) {
            @try {
                id<CHHapticAdvancedPatternPlayer> player = [self.engine createAdvancedPlayerWithPattern:pat error:&err];
                if (player && !err) {
                    player.loopEnabled = YES;
                    self.bedPlayer = player;
                }
            } @catch (NSException *ex) {
                ShimHapticsHandleException("createAdvancedPlayerWithPattern", ex);
                self.engineRunning = NO;
            }
        }
    }
}

static void ShimFireUIKitImpactFallback(float intensity, float sharpness) {
    float clamped = shim_haptics_clamp01(intensity);
    if (clamped < 0.03f) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIImpactFeedbackStyle style = UIImpactFeedbackStyleMedium;
        if (clamped >= 0.72f) style = UIImpactFeedbackStyleHeavy;
        else if (sharpness >= 0.76f) style = UIImpactFeedbackStyleRigid;
        else if (clamped < 0.30f) style = UIImpactFeedbackStyleLight;
        UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:style];
        [gen prepare];
        [gen impactOccurredWithIntensity:(CGFloat)fminf(1.0f, fmaxf(0.28f, clamped))];
    });
}

- (void)playOneShotTransientLockedWithIntensity:(float)intensity sharpness:(float)sharpness {
    if (!self.supportsHardwareHaptics || self.mode == SHIM_HAPTICS_OFF) return;
    float amp = shim_haptics_clamp01(intensity);
    float shp = shim_haptics_clamp01(sharpness);
    if (amp < 0.03f) return;

    [self ensureEngineReadyLocked];
    if (!self.engine || !self.engineRunning) {
        ShimFireUIKitImpactFallback(amp, shp);
        return;
    }

    CHHapticEventParameter *pInt = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:amp];
    CHHapticEventParameter *pShp = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:shp];
    CHHapticEvent *ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticTransient
                                                       parameters:@[pInt, pShp]
                                                     relativeTime:0.0];
    NSError *err = nil;
    CHHapticPattern *pat = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:&err];
    if (pat && !err) {
        @try {
            id<CHHapticPatternPlayer> p = [self.engine createPlayerWithPattern:pat error:&err];
            if (p && !err) {
                NSError *pErr = nil;
                if (![p startAtTime:CHHapticTimeImmediate error:&pErr]) {
                    NSLog(@"SHIM CoreHaptics transient start err (restarting): %@", pErr);
                    self.engineRunning = NO;
                    atomic_store_explicit(&g_shim_engine_running_atomic, false, memory_order_release);
                    [self ensureEngineReadyLocked];
                    BOOL okRetry = NO;
                    if (self.engine && self.engineRunning) {
                        id<CHHapticPatternPlayer> p2 = [self.engine createPlayerWithPattern:pat error:nil];
                        okRetry = (p2 && [p2 startAtTime:CHHapticTimeImmediate error:nil]);
                    }
                    if (!okRetry) {
                        ShimFireUIKitImpactFallback(amp, shp);
                    }
                }
                return;
            }
        } @catch (NSException *ex) {
            ShimHapticsHandleException("playOneShotTransientLocked", ex);
            self.engineRunning = NO;
            self.bedPlaying = NO;
        }
    }
    ShimFireUIKitImpactFallback(amp, shp);
}

- (void)playPatternLocked:(CHHapticPattern *)pat {
    if (!pat || !self.supportsHardwareHaptics || self.mode == SHIM_HAPTICS_OFF) return;
    [self ensureEngineReadyLocked];
    if (!self.engine || !self.engineRunning) {
        ShimFireUIKitImpactFallback(0.65f, 0.75f);
        return;
    }
    NSError *err = nil;
    @try {
        id<CHHapticPatternPlayer> p = [self.engine createPlayerWithPattern:pat error:&err];
        if (p && !err) {
            NSError *pErr = nil;
            if (![p startAtTime:CHHapticTimeImmediate error:&pErr]) {
                NSLog(@"SHIM CoreHaptics pattern start err (restarting): %@", pErr);
                self.engineRunning = NO;
                atomic_store_explicit(&g_shim_engine_running_atomic, false, memory_order_release);
                [self ensureEngineReadyLocked];
                BOOL okRetry = NO;
                if (self.engine && self.engineRunning) {
                    id<CHHapticPatternPlayer> p2 = [self.engine createPlayerWithPattern:pat error:nil];
                    okRetry = (p2 && [p2 startAtTime:CHHapticTimeImmediate error:nil]);
                }
                if (!okRetry) {
                    ShimFireUIKitImpactFallback(0.65f, 0.75f);
                }
            }
            return;
        }
    } @catch (NSException *ex) {
        ShimHapticsHandleException("playPatternLocked", ex);
        self.engineRunning = NO;
        self.bedPlaying = NO;
    }
    ShimFireUIKitImpactFallback(0.65f, 0.75f);
}

- (void)stopBedLocked {
    if (self.bedPlayer && self.bedPlaying) {
        @try {
            [self.bedPlayer stopAtTime:CHHapticTimeImmediate error:nil];
        } @catch (NSException *ex) {
            ShimHapticsHandleException("stopBedLocked", ex);
        }
    }
    self.bedPlaying = NO;
}

- (void)ensureTickTimerRunningLocked {
    ShimNS2IsConnectedFn ns2IsConn = ShimResolveNS2IsConnected();
    MCHapticsHasExternalFn mcHasExt = ShimResolveMCHasExternal();
    BOOL ns2Connected = ns2IsConn ? ns2IsConn() : NO;
    BOOL extConnected = mcHasExt ? (mcHasExt() ? YES : NO) : NO;
    if (self.timerRunning || (!self.supportsHardwareHaptics && !self.simTelemetryEnabled && !ns2Connected && !extConnected) || self.mode == SHIM_HAPTICS_OFF) return;
    if (!self.tickTimer) {
        dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.queue);
        dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 0), 16ULL * NSEC_PER_MSEC, 2ULL * NSEC_PER_MSEC);
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(t, ^{
            [weakSelf onTick];
        });
        self.tickTimer = t;
    }
    self.timerRunning = YES;
    dispatch_resume(self.tickTimer);
}

- (void)onTick {
    pthread_mutex_lock(&_lock);
    uint64_t nowMs = ShimHapticsNowMs();
    ShimHapticsMode mode = self.mode;
    ShimHapticsStrength strength = self.strength;
    ShimNS2IsConnectedFn ns2IsConn = ShimResolveNS2IsConnected();
    ShimNS2SendRumbleFn ns2Send = ShimResolveNS2SendRumble();
    MCHapticsHasExternalFn mcHasExt = ShimResolveMCHasExternal();
    MCHapticsSubmitNativeFn mcNative = ShimResolveMCSubmitNative();
    MCHapticsSubmitAudioFn mcAudio = ShimResolveMCSubmitAudio();
    BOOL ns2Connected = ns2IsConn ? ns2IsConn() : NO;
    BOOL extConnected = mcHasExt ? (mcHasExt() ? YES : NO) : NO;
    BOOL canProcess = self.supportsHardwareHaptics || self.simTelemetryEnabled || ns2Connected || extConnected;

    if (!canProcess || mode == SHIM_HAPTICS_OFF) {
        [self stopBedLocked];
        if (mcNative) mcNative(0.0f, 0.0f);
        if (self.ns2RumbleActive && ns2Send) {
            ns2Send(0.0f, 0.0f);
            self.ns2RumbleActive = NO;
        }
        if (self.tickTimer && self.timerRunning) {
            dispatch_suspend(self.tickTimer);
            self.timerRunning = NO;
        }
        pthread_mutex_unlock(&_lock);
        return;
    }

    /* Check Level-3 button-gated audio transient fallback if appropriate */
    ShimAudioPollFn pollFn = [self resolveAudioPoll];
    float tInt = 0.0f, tSharp = 0.0f;
    if (pollFn && pollFn(&tInt, &tSharp)) {
        BOOL allowAudio = (mode == SHIM_HAPTICS_AUDIO_ASSIST) ||
                          (mode == SHIM_HAPTICS_AUTO && (self.lastNativeRumbleMs == 0ULL || nowMs > self.lastNativeRumbleMs + 1200ULL));
        if (allowAudio) {
            float scale = shim_haptics_strength_scale(strength);
            if (extConnected && mcAudio) {
                float lowComp = (tSharp < 0.45f) ? (tInt * scale) : (tInt * scale * 0.45f);
                float highComp = (tSharp >= 0.45f) ? (tInt * scale) : (tInt * scale * 0.65f);
                mcAudio(lowComp, highComp);
            } else if (self.supportsHardwareHaptics) {
                [self playOneShotTransientLockedWithIntensity:tInt * scale sharpness:tSharp];
            }
            self.totalAudioFires += 1ULL;
            self.lastIntensity = tInt * scale;
            self.lastDurationMs = 20ULL;
            self.lastTriggerSource = @"audio_transient";
            if (self.totalAudioFires == 1ULL) {
                NSLog(@"SHIM HAPTICS first audio-transient pulse fired (int=%.2f sharp=%.2f ext=%d sim=%d)", tInt * scale, tSharp, (int)extConnected, (int)self.simTelemetryEnabled);
            }
        }
    }

    ShimDualLayerCmd cmd;
    shim_dual_motor_step(&_motorState, strength, nowMs, &cmd);
    if (extConnected && mcNative) {
        float scale = shim_haptics_strength_scale(strength);
        float leftAmp = shim_haptics_clamp01(fmaxf(_motorState.leftMotor, _motorState.triggerMotor * 0.5f)) * scale;
        float rightAmp = shim_haptics_clamp01(fmaxf(_motorState.rightMotor, _motorState.triggerMotor * 0.5f)) * scale;
        mcNative(cmd.anyActive ? leftAmp : 0.0f, cmd.anyActive ? rightAmp : 0.0f);
    }
    if (ns2Connected && ns2Send) {
        float scale = shim_haptics_strength_scale(strength);
        float leftAmp = shim_haptics_clamp01(fmaxf(_motorState.leftMotor, _motorState.triggerMotor * 0.5f)) * scale;
        float rightAmp = shim_haptics_clamp01(fmaxf(_motorState.rightMotor, _motorState.triggerMotor * 0.5f)) * scale;
        if (cmd.anyActive && (leftAmp > 0.01f || rightAmp > 0.01f)) {
            ns2Send(leftAmp, rightAmp);
            self.ns2RumbleActive = YES;
        } else if (self.ns2RumbleActive) {
            ns2Send(0.0f, 0.0f);
            self.ns2RumbleActive = NO;
        }
    } else if (self.ns2RumbleActive && ns2Send) {
        ns2Send(0.0f, 0.0f);
        self.ns2RumbleActive = NO;
    }
    if (cmd.anyActive) {
        if (self.activeSinceMs == 0ULL) self.activeSinceMs = nowMs;
        else if (nowMs > self.activeSinceMs + 6000ULL) {
            self.stuckMotorEvents += 1ULL;
            self.activeSinceMs = nowMs;
        }
    } else {
        self.activeSinceMs = 0ULL;
    }

    if (!extConnected && cmd.contIntensity > 0.01f && self.supportsHardwareHaptics) {
        [self ensureEngineReadyLocked];
        if (self.bedPlayer && self.engineRunning) {
            CHHapticDynamicParameter *dpInt = [[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl
                                                                                              value:cmd.contIntensity
                                                                                       relativeTime:0.0];
            float sharpDelta = fminf(0.50f, fmaxf(-0.22f, cmd.contSharpness - 0.22f));
            CHHapticDynamicParameter *dpShp = [[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticSharpnessControl
                                                                                              value:sharpDelta
                                                                                       relativeTime:0.0];
            NSError *bErr = nil;
            NSError *sErr = nil;
            BOOL okBed = YES;
            BOOL okSend = NO;
            @try {
                if (!self.bedPlaying) {
                    okBed = [self.bedPlayer startAtTime:CHHapticTimeImmediate error:&bErr];
                    self.bedPlaying = okBed;
                }
                okSend = okBed ? [self.bedPlayer sendParameters:@[dpInt, dpShp] atTime:CHHapticTimeImmediate error:&sErr] : NO;
                if (!okBed || !okSend) {
                    NSLog(@"SHIM HAPTICS bedPlayer err (retrying): start=%@ send=%@", bErr, sErr);
                    self.bedPlaying = NO;
                    self.bedPlayer = nil;
                    self.engineRunning = NO;
                    atomic_store_explicit(&g_shim_engine_running_atomic, false, memory_order_release);
                    [self ensureEngineReadyLocked];
                    if (self.bedPlayer && self.engineRunning) {
                        if ([self.bedPlayer startAtTime:CHHapticTimeImmediate error:nil]) {
                            self.bedPlaying = YES;
                            [self.bedPlayer sendParameters:@[dpInt, dpShp] atTime:CHHapticTimeImmediate error:nil];
                        }
                    }
                }
            } @catch (NSException *ex) {
                ShimHapticsHandleException("bedPlayer.startOrSend", ex);
                self.bedPlaying = NO;
                self.bedPlayer = nil;
                self.engineRunning = NO;
            }
        }
    } else {
        [self stopBedLocked];
    }

    if (!extConnected && cmd.emitTransient && cmd.transientIntensity >= 0.05f && self.supportsHardwareHaptics) {
        [self playOneShotTransientLockedWithIntensity:cmd.transientIntensity sharpness:cmd.transientSharpness];
    }

    BOOL audioWindowActive = (self.lastActionButtonMs != 0ULL && nowMs <= self.lastActionButtonMs + 280ULL) &&
                             (mode == SHIM_HAPTICS_AUTO || mode == SHIM_HAPTICS_AUDIO_ASSIST);
    if (!cmd.anyActive && !audioWindowActive && self.tickTimer && self.timerRunning) {
        dispatch_suspend(self.tickTimer);
        self.timerRunning = NO;
    }
    pthread_mutex_unlock(&_lock);
}

- (void)loadLocalProfilesLocked {
    _fpCount = 0;
    [self.fpPatterns removeAllObjects];
    self.loadedProfileId = @"";

    NSString *dir = ShimHapticsProfileDirPath();
    NSString *bid = NSBundle.mainBundle.bundleIdentifier;
    if (!bid.length) bid = @"default";

    NSArray<NSString *> *candidates = @[
        [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.json", ShimSanitizedProfileName(bid)]],
        [dir stringByAppendingPathComponent:@"default.json"],
    ];
    for (NSString *path in candidates) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data) continue;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSArray *rules = nil;
        if ([obj isKindOfClass:NSDictionary.class] && [obj[@"rules"] isKindOfClass:NSArray.class]) {
            rules = obj[@"rules"];
        } else if ([obj isKindOfClass:NSArray.class]) {
            rules = obj;
        }
        if (!rules.count) continue;

        for (id item in rules) {
            if (_fpCount >= SHIM_HAPTICS_MAX_FINGERPRINTS) break;
            if (![item isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *rd = (NSDictionary *)item;

            CHHapticPattern *pat = nil;
            id ahap = rd[@"ahap"];
            if ([ahap isKindOfClass:NSDictionary.class]) {
                pat = [[CHHapticPattern alloc] initWithDictionary:ahap error:nil];
            } else if ([ahap isKindOfClass:NSString.class]) {
                NSString *fn = (NSString *)ahap;
                if (![fn containsString:@"/"] && ![fn containsString:@"\\"] && ![fn containsString:@".."] && fn.length > 0) {
                    NSData *ad = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:fn]];
                    id adObj = ad ? [NSJSONSerialization JSONObjectWithData:ad options:0 error:nil] : nil;
                    if ([adObj isKindOfClass:NSDictionary.class]) {
                        pat = [[CHHapticPattern alloc] initWithDictionary:adObj error:nil];
                    }
                }
            }
            if (!pat) continue;

            ShimHapticFingerprintRule *r = &_fpRules[_fpCount];
            memset(r, 0, sizeof(*r));
            r->minLeft = rd[@"min_left"] ? [rd[@"min_left"] floatValue] : 0.0f;
            r->maxLeft = rd[@"max_left"] ? [rd[@"max_left"] floatValue] : 1.0f;
            r->minRight = rd[@"min_right"] ? [rd[@"min_right"] floatValue] : 0.0f;
            r->maxRight = rd[@"max_right"] ? [rd[@"max_right"] floatValue] : 1.0f;
            r->cooldownMs = rd[@"cooldown_ms"] ? (uint64_t)MAX(20LL, [rd[@"cooldown_ms"] longLongValue]) : 90ULL;
            [self.fpPatterns addObject:pat];
            _fpCount++;
        }
        if (_fpCount > 0) {
            self.loadedProfileId = path.lastPathComponent;
            break;
        }
    }
}

- (void)reloadSettingsAndProfiles {
    pthread_mutex_lock(&_lock);
    self.mode = ShimReadHapticsModePref();
    self.strength = ShimReadHapticsStrengthPref();
    [self loadLocalProfilesLocked];
    if (self.mode == SHIM_HAPTICS_OFF) {
        shim_dual_motor_reset(&_motorState);
        [self stopBedLocked];
    }
    NSLog(@"SHIM HAPTICS config supports=%d mode=%d strength=%d fp=%u",
          (int)self.supportsHardwareHaptics, (int)self.mode, (int)self.strength, (unsigned)_fpCount);
    pthread_mutex_unlock(&_lock);
}

- (void)playButtonKind:(ShimHapticsButtonKind)kind value:(float)value {
    float scale = 1.0f;
    ShimHapticsMode mode = SHIM_HAPTICS_AUTO;
    BOOL canProcess = NO;

    pthread_mutex_lock(&_lock);
    mode = self.mode;
    scale = shim_haptics_strength_scale(self.strength);
    ShimNS2IsConnectedFn ns2IsConn = ShimResolveNS2IsConnected();
    BOOL ns2Connected = ns2IsConn ? ns2IsConn() : NO;
    canProcess = self.supportsHardwareHaptics || self.simTelemetryEnabled || ns2Connected;
    if (canProcess && mode != SHIM_HAPTICS_OFF) {
        uint64_t nowMs = ShimHapticsNowMs();
        if (kind == SHIM_HBTN_FACE || kind == SHIM_HBTN_SHOULDER || kind == SHIM_HBTN_TRIGGER || kind == SHIM_HBTN_STICK) {
            self.lastActionButtonMs = nowMs;
            ShimAudioNotifyFn notifyFn = [self resolveAudioNotify];
            if (notifyFn) notifyFn(nowMs);
            if (mode == SHIM_HAPTICS_AUTO || mode == SHIM_HAPTICS_AUDIO_ASSIST) {
                [self ensureTickTimerRunningLocked];
            }
        }

        if (self.supportsHardwareHaptics && [NSUserDefaults.standardUserDefaults boolForKey:@"MCVirtualPadButtonClick"]) {
            float baseInt = 0.45f;
            float sharp = 0.75f;
            switch (kind) {
                case SHIM_HBTN_SHOULDER: baseInt = 0.62f; sharp = 0.92f; break;
                case SHIM_HBTN_TRIGGER:  baseInt = 0.78f; sharp = 0.48f; break;
                case SHIM_HBTN_STICK:    baseInt = 0.68f; sharp = 0.60f; break;
                case SHIM_HBTN_FACE:     baseInt = 0.46f; sharp = 0.78f; break;
                case SHIM_HBTN_DPAD:     baseInt = 0.42f; sharp = 0.72f; break;
                case SHIM_HBTN_MENU:     baseInt = 0.45f; sharp = 0.65f; break;
            }
            float v = shim_haptics_clamp01(value);
            [self playOneShotTransientLockedWithIntensity:(baseInt * (0.45f + 0.55f * v) * scale) sharpness:sharp];
        }
    }
    pthread_mutex_unlock(&_lock);
}

- (void)submitMotorIsRight:(BOOL)isRight isTrigger:(BOOL)isTrigger intensity:(float)intensity durationMs:(uint64_t)durationMs {
    pthread_mutex_lock(&_lock);
    ShimNS2IsConnectedFn ns2IsConn = ShimResolveNS2IsConnected();
    ShimNS2SendRumbleFn ns2Send = ShimResolveNS2SendRumble();
    BOOL ns2Connected = ns2IsConn ? ns2IsConn() : NO;
    BOOL canProcess = self.supportsHardwareHaptics || self.simTelemetryEnabled || ns2Connected;
    if (!canProcess || self.mode == SHIM_HAPTICS_OFF || self.mode == SHIM_HAPTICS_AUDIO_ASSIST) {
        pthread_mutex_unlock(&_lock);
        return;
    }
    if (!isfinite(intensity) || intensity < -0.01f || intensity > 1.05f) {
        self.outOfRangeEvents += 1ULL;
    }

    uint64_t nowMs = ShimHapticsNowMs();
    shim_dual_motor_set(&_motorState, isRight ? 1 : 0, isTrigger ? 1 : 0, intensity, durationMs, nowMs);

    if (intensity >= 0.02f) {
        self.lastNativeRumbleMs = nowMs;
        self.totalNativeFires += 1ULL;
        self.lastIntensity = intensity;
        self.lastDurationMs = durationMs;
        if (isRight) {
            if (intensity > self.rightPeak) self.rightPeak = intensity;
        } else {
            if (intensity > self.leftPeak) self.leftPeak = intensity;
        }
        if (self.totalNativeFires == 1ULL) {
            NSLog(@"SHIM HAPTICS first native rumble (right=%d trig=%d int=%.2f dur=%llu sim=%d)",
                  (int)isRight, (int)isTrigger, intensity, (unsigned long long)durationMs, (int)self.simTelemetryEnabled);
        }

        int fpIdx = shim_haptics_match_fingerprint(_fpRules, _fpCount, _motorState.leftMotor, _motorState.rightMotor, nowMs);
        if (fpIdx >= 0 && (NSUInteger)fpIdx < self.fpPatterns.count) {
            if (self.supportsHardwareHaptics) {
                [self playPatternLocked:self.fpPatterns[(NSUInteger)fpIdx]];
            }
            self.totalFingerprintFires += 1ULL;
            self.lastTriggerSource = @"fingerprint_ahap";
        } else {
            self.lastTriggerSource = @"native_rumble";
        }
    }
    [self ensureTickTimerRunningLocked];
    if (ns2Connected && ns2Send) {
        float scale = shim_haptics_strength_scale(self.strength);
        float leftAmp = shim_haptics_clamp01(fmaxf(_motorState.leftMotor, _motorState.triggerMotor * 0.5f)) * scale;
        float rightAmp = shim_haptics_clamp01(fmaxf(_motorState.rightMotor, _motorState.triggerMotor * 0.5f)) * scale;
        if (leftAmp > 0.01f || rightAmp > 0.01f) {
            ns2Send(leftAmp, rightAmp);
            self.ns2RumbleActive = YES;
        } else if (self.ns2RumbleActive) {
            ns2Send(0.0f, 0.0f);
            self.ns2RumbleActive = NO;
        }
    }
    pthread_mutex_unlock(&_lock);
}

- (NSDictionary *)telemetrySnapshot {
    pthread_mutex_lock(&_lock);
    NSString *modeKey = @"auto";
    if (self.mode == SHIM_HAPTICS_OFF) modeKey = @"off";
    else if (self.mode == SHIM_HAPTICS_NATIVE_ONLY) modeKey = @"native";
    else if (self.mode == SHIM_HAPTICS_AUDIO_ASSIST) modeKey = @"audio";

    NSString *strKey = @"medium";
    if (self.strength == SHIM_HAPTICS_STRENGTH_LOW) strKey = @"low";
    else if (self.strength == SHIM_HAPTICS_STRENGTH_HIGH) strKey = @"high";

    NSDictionary *snap = @{
        @"supports_taptic": @(self.supportsHardwareHaptics),
        @"sim_telemetry": @(self.simTelemetryEnabled),
        @"mode": modeKey,
        @"strength": strKey,
        @"last_source": self.lastTriggerSource ?: @"idle",
        @"profile_loaded": self.loadedProfileId ?: @"",
        @"fingerprint_rules": @(_fpCount),
        @"native_fires": @(self.totalNativeFires),
        @"audio_fires": @(self.totalAudioFires),
        @"fingerprint_fires": @(self.totalFingerprintFires),
        @"left_peak": @(self.leftPeak),
        @"right_peak": @(self.rightPeak),
        @"last_intensity": @(self.lastIntensity),
        @"last_duration_ms": @(self.lastDurationMs),
        @"out_of_range_events": @(self.outOfRangeEvents),
        @"stuck_motor_events": @(self.stuckMotorEvents),
    };
    pthread_mutex_unlock(&_lock);
    return snap;
}

@end

#pragma mark - Virtual GCDeviceHaptics / CHHapticEngine / CHHapticPatternPlayer Proxy

@interface ShimVirtualHapticPlayerProxy : NSObject <CHHapticAdvancedPatternPlayer>
@property (nonatomic) BOOL isRightMotor;
@property (nonatomic) BOOL isTriggerMotor;
@property (nonatomic) float baseIntensity;
@property (nonatomic) uint64_t durationMs;
@property (nonatomic) BOOL playing;
@property (nonatomic) BOOL isPaused;
@property (atomic, readwrite) BOOL isMuted;
@property (atomic, readwrite) BOOL loopEnabled;
@property (atomic, readwrite) NSTimeInterval loopEnd;
@property (atomic, readwrite) float playbackRate;
@property (atomic, readwrite, nullable) CHHapticAdvancedPatternPlayerCompletionHandler completionHandler;
@end

@implementation ShimVirtualHapticPlayerProxy
@synthesize isMuted = _isMuted;

- (instancetype)initWithPattern:(CHHapticPattern *)pattern isRight:(BOOL)isRight isTrigger:(BOOL)isTrigger {
    if ((self = [super init])) {
        _isRightMotor = isRight;
        _isTriggerMotor = isTrigger;
        _baseIntensity = 0.65f;
        _durationMs = 200ULL;
        _playbackRate = 1.0f;

        if (pattern) {
            NSDictionary *dict = [pattern exportDictionaryAndReturnError:nil];
            NSArray *events = [dict isKindOfClass:NSDictionary.class] ? dict[@"Pattern"] : nil;
            double maxEnd = 0.0;
            float maxInt = 0.0f;
            if ([events isKindOfClass:NSArray.class]) {
                for (id entry in events) {
                    if (![entry isKindOfClass:NSDictionary.class]) continue;
                    NSDictionary *ev = entry[@"Event"];
                    if (![ev isKindOfClass:NSDictionary.class]) continue;
                    double t = [ev[@"Time"] doubleValue];
                    double dur = ev[@"EventDuration"] ? [ev[@"EventDuration"] doubleValue] : 0.06;
                    if (!isfinite(dur) || dur > 5.0) dur = 5.0;
                    if (t + dur > maxEnd) maxEnd = t + dur;
                    NSArray *params = ev[@"EventParameters"];
                    if ([params isKindOfClass:NSArray.class]) {
                        for (id p in params) {
                            if (![p isKindOfClass:NSDictionary.class]) continue;
                            if ([p[@"ParameterID"] isEqualToString:@"HapticIntensity"]) {
                                float v = [p[@"ParameterValue"] floatValue];
                                if (v > maxInt) maxInt = v;
                            }
                        }
                    }
                }
            }
            if (maxInt > 0.0f) _baseIntensity = maxInt;
            if (maxEnd > 0.02) _durationMs = (uint64_t)(maxEnd * 1000.0);
        }
    }
    return self;
}

- (BOOL)startAtTime:(NSTimeInterval)time error:(NSError **)outError {
    (void)time;
    if (outError) *outError = nil;
    self.playing = YES;
    self.isPaused = NO;
    if (!self.isMuted) {
        [[ShimHapticsManager shared] submitMotorIsRight:self.isRightMotor
                                              isTrigger:self.isTriggerMotor
                                              intensity:self.baseIntensity
                                             durationMs:self.durationMs];
    }
    return YES;
}

- (BOOL)stopAtTime:(NSTimeInterval)time error:(NSError **)outError {
    (void)time;
    if (outError) *outError = nil;
    self.playing = NO;
    [[ShimHapticsManager shared] submitMotorIsRight:self.isRightMotor
                                          isTrigger:self.isTriggerMotor
                                          intensity:0.0f
                                         durationMs:0ULL];
    return YES;
}

- (BOOL)sendParameters:(NSArray<CHHapticDynamicParameter *> *)parameters
                atTime:(NSTimeInterval)time
                 error:(NSError **)outError {
    (void)time;
    if (outError) *outError = nil;
    for (CHHapticDynamicParameter *dp in parameters) {
        if ([dp.parameterID isEqualToString:CHHapticDynamicParameterIDHapticIntensityControl]) {
            self.baseIntensity = dp.value;
            if (self.playing && !self.isPaused && !self.isMuted) {
                uint64_t extDur = (dp.value > 0.01f) ? 5000ULL : 0ULL;
                [[ShimHapticsManager shared] submitMotorIsRight:self.isRightMotor
                                                      isTrigger:self.isTriggerMotor
                                                      intensity:dp.value
                                                     durationMs:extDur];
            }
        }
    }
    return YES;
}

- (BOOL)scheduleParameterCurve:(CHHapticParameterCurve *)parameterCurve
                        atTime:(NSTimeInterval)time
                         error:(NSError **)outError {
    (void)parameterCurve;
    (void)time;
    if (outError) *outError = nil;
    return YES;
}

- (BOOL)cancelAndReturnError:(NSError **)outError {
    return [self stopAtTime:0.0 error:outError];
}

- (BOOL)pauseAtTime:(NSTimeInterval)time error:(NSError **)outError {
    (void)time;
    if (outError) *outError = nil;
    self.isPaused = YES;
    [[ShimHapticsManager shared] submitMotorIsRight:self.isRightMotor isTrigger:self.isTriggerMotor intensity:0.0f durationMs:0ULL];
    return YES;
}

- (BOOL)resumeAtTime:(NSTimeInterval)time error:(NSError **)outError {
    (void)time;
    if (outError) *outError = nil;
    self.isPaused = NO;
    if (self.playing && !self.isMuted) {
        [[ShimHapticsManager shared] submitMotorIsRight:self.isRightMotor
                                              isTrigger:self.isTriggerMotor
                                              intensity:self.baseIntensity
                                             durationMs:self.durationMs];
    }
    return YES;
}

- (BOOL)seekToOffset:(NSTimeInterval)offsetTime error:(NSError **)outError {
    (void)offsetTime;
    if (outError) *outError = nil;
    return YES;
}

- (BOOL)isMuted {
    @synchronized (self) {
        return _isMuted;
    }
}

- (void)setIsMuted:(BOOL)isMuted {
    @synchronized (self) {
        _isMuted = isMuted;
    }
    if (isMuted) {
        [[ShimHapticsManager shared] submitMotorIsRight:self.isRightMotor isTrigger:self.isTriggerMotor intensity:0.0f durationMs:0ULL];
    }
}

@end

@interface ShimVirtualHapticEngineProxy : NSObject
@property (nonatomic) BOOL isRightMotor;
@property (nonatomic) BOOL isTriggerMotor;
@property (nonatomic) BOOL isMutedForPlayers;
@property (nonatomic) BOOL playsHapticsOnly;
@property (nonatomic, getter=isAutoShutdownEnabled) BOOL autoShutdownEnabled;
@property (nonatomic, copy, nullable) void (^resetHandler)(void);
@property (nonatomic, copy, nullable) void (^stoppedHandler)(CHHapticEngineStoppedReason reason);
@end

@implementation ShimVirtualHapticEngineProxy

- (BOOL)isKindOfClass:(Class)aClass {
    if (aClass == CHHapticEngine.class) return YES;
    return [super isKindOfClass:aClass];
}

- (NSTimeInterval)currentTime {
    return (NSTimeInterval)ShimHapticsNowMs() / 1000.0;
}

- (BOOL)startAndReturnError:(NSError **)outError {
    if (outError) *outError = nil;
    return YES;
}

- (void)startWithCompletionHandler:(CHHapticCompletionHandler)completionHandler {
    if (completionHandler) completionHandler(nil);
}

- (void)stopWithCompletionHandler:(CHHapticCompletionHandler)completionHandler {
    [[ShimHapticsManager shared] submitMotorIsRight:self.isRightMotor isTrigger:self.isTriggerMotor intensity:0.0f durationMs:0ULL];
    if (completionHandler) completionHandler(nil);
}

- (void)notifyWhenPlayersFinished:(CHHapticEngineFinishedHandler)finishedHandler {
    if (finishedHandler) finishedHandler(nil);
}

- (nullable id<CHHapticPatternPlayer>)createPlayerWithPattern:(CHHapticPattern *)pattern error:(NSError **)outError {
    return [self createAdvancedPlayerWithPattern:pattern error:outError];
}

- (nullable id<CHHapticAdvancedPatternPlayer>)createAdvancedPlayerWithPattern:(CHHapticPattern *)pattern error:(NSError **)outError {
    if (outError) *outError = nil;
    return [[ShimVirtualHapticPlayerProxy alloc] initWithPattern:pattern isRight:self.isRightMotor isTrigger:self.isTriggerMotor];
}

@end

@interface ShimVirtualDeviceHaptics : NSObject
@end

@implementation ShimVirtualDeviceHaptics

- (BOOL)isKindOfClass:(Class)aClass {
    if (aClass == GCDeviceHaptics.class) return YES;
    return [super isKindOfClass:aClass];
}

- (NSSet<GCHapticsLocality> *)supportedLocalities {
    return [NSSet setWithObjects:
        GCHapticsLocalityDefault,
        GCHapticsLocalityAll,
        GCHapticsLocalityHandles,
        GCHapticsLocalityLeftHandle,
        GCHapticsLocalityRightHandle,
        GCHapticsLocalityTriggers,
        GCHapticsLocalityLeftTrigger,
        GCHapticsLocalityRightTrigger,
        nil];
}

- (nullable CHHapticEngine *)createEngineWithLocality:(GCHapticsLocality)locality {
    ShimVirtualHapticEngineProxy *proxy = [ShimVirtualHapticEngineProxy new];
    proxy.playsHapticsOnly = YES;
    proxy.autoShutdownEnabled = YES;
    proxy.isRightMotor = ([locality isEqualToString:GCHapticsLocalityRightHandle] || [locality isEqualToString:GCHapticsLocalityRightTrigger]);
    proxy.isTriggerMotor = ([locality isEqualToString:GCHapticsLocalityTriggers] ||
                            [locality isEqualToString:GCHapticsLocalityLeftTrigger] ||
                            [locality isEqualToString:GCHapticsLocalityRightTrigger]);
    static int sLogCount = 0;
    if (sLogCount < 8) {
        sLogCount++;
        NSLog(@"SHIM HAPTICS virtual createEngineWithLocality:%@ (right=%d trig=%d)",
              locality, (int)proxy.isRightMotor, (int)proxy.isTriggerMotor);
    }
    return (CHHapticEngine *)proxy;
}

@end

#pragma mark - Exported Bridge APIs

EXPORT id ShimHapticsCreateVirtualDeviceHaptics(void) {
    const char *simEnv = getenv("SHIM_SIM_HAPTICS_TELEMETRY");
    BOOL simTelemetry = (simEnv && simEnv[0] && simEnv[0] != '0');
#if TARGET_OS_SIMULATOR
    if (!simEnv || simEnv[0] != '0') simTelemetry = YES;
#endif
    BOOL hasNS2Bridge = (ShimResolveNS2IsConnected() != NULL);
    if (!CHHapticEngine.capabilitiesForHardware.supportsHaptics && !simTelemetry && !hasNS2Bridge) return nil;
    static ShimVirtualDeviceHaptics *sharedHaptics = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sharedHaptics = [ShimVirtualDeviceHaptics new];
    });
    return sharedHaptics;
}

EXPORT void ShimHapticsPlayButtonPress(int buttonKind, float value) {
    [[ShimHapticsManager shared] playButtonKind:(ShimHapticsButtonKind)buttonKind value:value];
}

EXPORT void ShimHapticsReloadSettings(void) {
    [[ShimHapticsManager shared] reloadSettingsAndProfiles];
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:@"SHIMHapticsTelemetryDidChangeNotification" object:nil];
    });
}

EXPORT NSDictionary *ShimGetHapticsTelemetry(void) {
    return [[ShimHapticsManager shared] telemetrySnapshot];
}

EXPORT BOOL ShimHapticsSaveProfileJSON(NSData *jsonData, NSString *bundleId, NSError **outError) {
    if (!jsonData.length) return NO;
    id parsed = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:outError];
    if (!parsed) return NO;
    if (![parsed isKindOfClass:NSDictionary.class] && ![parsed isKindOfClass:NSArray.class]) return NO;

    NSString *dir = ShimHapticsProfileDirPath();
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *fn = [NSString stringWithFormat:@"%@.json", ShimSanitizedProfileName(bundleId)];
    NSString *dest = [dir stringByAppendingPathComponent:fn];
    BOOL ok = [jsonData writeToFile:dest options:NSDataWritingAtomic error:outError];
    if (ok) ShimHapticsReloadSettings();
    return ok;
}
