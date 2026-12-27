// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "controller_haptics.h"
#import "controller_haptics_core.h"
#import "mc_i18n.h"

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreHaptics/CoreHaptics.h>
#import <GameController/GameController.h>
#import <dlfcn.h>
#import <math.h>
#import <pthread.h>
#import <stdatomic.h>
#import <time.h>
#import <stdlib.h>

NSNotificationName const MCControllerHapticsDidChangeNotification = @"MCControllerHapticsDidChangeNotification";

typedef NS_ENUM(NSInteger, MCHapticsTopologyKind) {
    MCHapticsTopologyNone = 0,
    MCHapticsTopologyTapticOnly = 1,
    MCHapticsTopologyExternalSingle = 2,
    MCHapticsTopologyDualHandles = 3,
    MCHapticsTopologyJoyConDual = 4,
    MCHapticsTopologyNS2BLE = 5,
};

typedef BOOL (*MCShimNS2IsConnFn)(void);
typedef void (*MCShimNS2SendRumbleFn)(float lowAmp, float highAmp);

static inline float mc_clamp01(float v) {
    if (!isfinite(v) || v <= 0.0f) return 0.0f;
    return (v >= 1.0f) ? 1.0f : v;
}

static _Atomic uint64_t g_hp_pcm_calls = 0;
static _Atomic uint64_t g_hp_pcm_dwell_ns = 0;
static _Atomic uint64_t g_hp_pcm_dwell_max_ns = 0;
static _Atomic uint64_t g_hp_burst_calls = 0;
static _Atomic uint64_t g_hp_burst_alloc_players = 0;
static _Atomic uint64_t g_hp_last_perf_log_ms = 0;
static _Atomic uint64_t g_hp_exception_count = 0;
static _Atomic uint64_t g_hp_exception_suppressed = 0;
static _Atomic uint64_t g_hp_last_exception_log_ms = 0;

static inline uint64_t mc_now_ns(void) { return mc_haptics_now_ns(); }
static inline uint64_t mc_now_ms(void) { return mc_haptics_now_ms(); }

static MCHapticsLockFreeAudioState g_hc_lf_audio;
static dispatch_queue_t g_hc_wake_queue = nil;
static __unsafe_unretained MCControllerHaptics *g_hc_wake_inst = nil;

static void mc_haptics_handle_exception(const char *site, NSException *ex) {
    mc_haptics_lf_set_engine_running(&g_hc_lf_audio, false);
    uint64_t total = atomic_fetch_add_explicit(&g_hp_exception_count, 1, memory_order_relaxed) + 1;
    uint64_t nowMs = mc_now_ms();
    uint64_t lastMs = atomic_load_explicit(&g_hp_last_exception_log_ms, memory_order_relaxed);
    if (total <= 8ULL || nowMs >= lastMs + 5000ULL) {
        if (total <= 8ULL ||
            atomic_compare_exchange_strong_explicit(&g_hp_last_exception_log_ms, &lastMs, nowMs,
                                                    memory_order_acq_rel, memory_order_relaxed)) {
            uint64_t supp = atomic_exchange_explicit(&g_hp_exception_suppressed, 0, memory_order_relaxed);
            fprintf(stderr, "[MCControllerHaptics] caught NSException in %s: name=%s reason=%s (suppressed=%llu total=%llu)\n",
                    site ?: "unknown",
                    (ex.name ?: @"").UTF8String,
                    (ex.reason ?: @"").UTF8String,
                    (unsigned long long)supp,
                    (unsigned long long)total);
            fflush(stderr);
        } else {
            atomic_fetch_add_explicit(&g_hp_exception_suppressed, 1, memory_order_relaxed);
        }
    } else {
        atomic_fetch_add_explicit(&g_hp_exception_suppressed, 1, memory_order_relaxed);
    }
}

static inline void mc_atomic_max_u64(_Atomic uint64_t *slot, uint64_t val) {
    uint64_t cur = atomic_load_explicit(slot, memory_order_relaxed);
    while (val > cur && !atomic_compare_exchange_weak_explicit(slot, &cur, val, memory_order_relaxed, memory_order_relaxed)) {
    }
}

static int mc_haptics_perf_enabled(void) {
    static int enabled = -1;
    if (enabled < 0) {
        const char *a = getenv("BB_AUDIO_STATS");
        const char *b = getenv("MC_HAPTICS_PERF");
        enabled = ((a && a[0] == '1') || (b && b[0] == '1')) ? 1 : 0;
    }
    return enabled;
}

static void mc_maybe_log_haptics_perf(uint64_t nowMs) {
    if (!mc_haptics_perf_enabled()) return;
    uint64_t last = atomic_load_explicit(&g_hp_last_perf_log_ms, memory_order_relaxed);
    if (last == 0) {
        atomic_compare_exchange_strong_explicit(&g_hp_last_perf_log_ms, &last, nowMs, memory_order_relaxed, memory_order_relaxed);
        return;
    }
    if (nowMs < last + 5000ULL) return;
    if (!atomic_compare_exchange_strong_explicit(&g_hp_last_perf_log_ms, &last, nowMs, memory_order_acq_rel, memory_order_relaxed)) {
        return;
    }
    uint64_t pcmCalls = atomic_exchange_explicit(&g_hp_pcm_calls, 0, memory_order_relaxed);
    uint64_t pcmNs = atomic_exchange_explicit(&g_hp_pcm_dwell_ns, 0, memory_order_relaxed);
    uint64_t pcmMaxNs = atomic_exchange_explicit(&g_hp_pcm_dwell_max_ns, 0, memory_order_relaxed);
    uint64_t bursts = atomic_exchange_explicit(&g_hp_burst_calls, 0, memory_order_relaxed);
    uint64_t allocs = atomic_exchange_explicit(&g_hp_burst_alloc_players, 0, memory_order_relaxed);
    if (pcmCalls > 0 || bursts > 0) {
        double dtS = (double)(nowMs - last) / 1000.0;
        double avgUs = pcmCalls ? ((double)pcmNs / 1000.0) / (double)pcmCalls : 0.0;
        double maxUs = (double)pcmMaxNs / 1000.0;
        fprintf(stderr, "[MCControllerHaptics] perf (%.1fs): pcm_calls=%llu (%.1f/s, avg=%.2fus, max=%.2fus), bursts=%llu (%.1f/s), createPlayer=%llu\n",
                dtS,
                (unsigned long long)pcmCalls, dtS > 0.0 ? pcmCalls / dtS : 0.0, avgUs, maxUs,
                (unsigned long long)bursts, dtS > 0.0 ? bursts / dtS : 0.0,
                (unsigned long long)allocs);
        fflush(stderr);
    }
}

static void mc_haptics_wake_worker(void);

static BOOL mc_string_is_joycon_left_loc(NSString *loc) {
    NSString *low = loc.lowercaseString;
    if ([loc isEqualToString:@"JoyCon (L)"] || [low isEqualToString:@"joycon (l)"]) return YES;
    return ([low containsString:@"joycon"] || [low containsString:@"joy-con"]) &&
           ([low containsString:@"(l)"] || [low containsString:@"left"]);
}

static BOOL mc_string_is_joycon_right_loc(NSString *loc) {
    NSString *low = loc.lowercaseString;
    if ([loc isEqualToString:@"JoyCon (R)"] || [low isEqualToString:@"joycon (r)"]) return YES;
    return ([low containsString:@"joycon"] || [low containsString:@"joy-con"]) &&
           ([low containsString:@"(r)"] || [low containsString:@"right"]);
}

static NSInteger mc_controller_joycon_side(GCController *gc) {
    // Returns -1 for Left Joy-Con, +1 for Right Joy-Con, 0 otherwise
    NSString *cat = (gc.productCategory ?: @"").lowercaseString;
    NSString *ven = (gc.vendorName ?: @"").lowercaseString;
    NSSet<GCHapticsLocality> *locs = gc.haptics.supportedLocalities;
    BOOL hasL = NO, hasR = NO;
    for (GCHapticsLocality l in locs) {
        if (mc_string_is_joycon_left_loc(l)) hasL = YES;
        if (mc_string_is_joycon_right_loc(l)) hasR = YES;
    }
    if (hasL && !hasR) return -1;
    if (hasR && !hasL) return +1;
    BOOL looksLikeJoyCon = [cat containsString:@"joy-con"] || [cat containsString:@"joycon"] ||
                           [ven containsString:@"joy-con"] || [ven containsString:@"joycon"] ||
                           [ven containsString:@"mobapad"] || [ven containsString:@"switch"];
    if (looksLikeJoyCon) {
        if ([ven containsString:@"(l)"] || [cat containsString:@"(l)"] || [ven containsString:@"left"]) return -1;
        if ([ven containsString:@"(r)"] || [cat containsString:@"(r)"] || [ven containsString:@"right"]) return +1;
    }
    return 0;
}

@interface MCControllerHaptics () {
    pthread_mutex_t _lock;
    MCHapticsRouteMode _mode;
    float _strengthScale;

    float _nativeLarge;
    float _nativeSmall;
    uint64_t _nativeLastUpdateMs;

    float _audioLowPeak;
    float _audioHighPeak;
    uint64_t _audioLowMs;
    uint64_t _audioHighMs;

    float _peakHoldLarge;
    float _peakHoldSmall;
    float _lastSentLarge;
    float _lastSentSmall;
    uint64_t _lastNonZeroMs;
    uint64_t _testOverrideUntilMs;
    float _testLarge;
    float _testSmall;
    uint64_t _leftBurstMs;
    uint64_t _rightBurstMs;
    NSUInteger _burstSuccessLogged;
    NSUInteger _burstErrorLogged;
    BOOL _localityFallbackAttempted;

    // 2-band DSP filter state
    float _lpState;
    float _hpPrevIn;
    float _hpState;
    float _lowEma;
    float _highEma;
    uint64_t _lastDspLowFireMs;
    uint64_t _lastDspHighFireMs;
}

@property (nonatomic, strong) dispatch_queue_t hapticQueue;
@property (nonatomic, strong, nullable) dispatch_source_t coalesceTimer;
@property (nonatomic, assign) BOOL timerRunning;
@property (nonatomic, assign) BOOL inBackground;

@property (nonatomic, assign) MCHapticsTopologyKind topologyKind;
@property (nonatomic, copy) NSString *hardwareSummaryText;

@property (nonatomic, strong, nullable) GCController *leftController;
@property (nonatomic, strong, nullable) GCController *rightController;
@property (nonatomic, copy, nullable) NSString *leftLocality;
@property (nonatomic, copy, nullable) NSString *rightLocality;

@property (nonatomic, strong, nullable) CHHapticEngine *leftEngine;
@property (nonatomic, strong, nullable) CHHapticEngine *rightEngine;
@property (nonatomic, assign) BOOL leftEngineStarted;
@property (nonatomic, assign) BOOL rightEngineStarted;
@property (nonatomic, strong, nullable) id<CHHapticAdvancedPatternPlayer> leftPlayer;
@property (nonatomic, strong, nullable) id<CHHapticAdvancedPatternPlayer> rightPlayer;
@property (nonatomic, assign) BOOL leftPlayerPlaying;
@property (nonatomic, assign) BOOL rightPlayerPlaying;

@property (nonatomic, strong, nullable) CHHapticEngine *tapticEngine;
@property (nonatomic, assign) BOOL tapticStarted;
@property (nonatomic, strong, nullable) id<CHHapticAdvancedPatternPlayer> tapticPlayer;
@property (nonatomic, assign) BOOL tapticPlaying;

@property (nonatomic, assign) BOOL ns2Active;
@property (nonatomic, assign) NSUInteger loggedProbeCount;
@property (nonatomic, strong) NSMutableArray<id> *leftBurstPool;
@property (nonatomic, strong) NSMutableArray<id> *rightBurstPool;
@end

static NSMutableArray<id> *mc_make_empty_burst_pool(void) {
    NSMutableArray<id> *arr = [NSMutableArray arrayWithCapacity:MC_HAPTICS_TIER_COUNT * 2];
    for (int i = 0; i < MC_HAPTICS_TIER_COUNT * 2; ++i) {
        [arr addObject:NSNull.null];
    }
    return arr;
}

static void mc_clear_burst_pool(NSMutableArray<id> *pool) {
    if (!pool) return;
    for (NSUInteger i = 0; i < pool.count; ++i) {
        pool[i] = NSNull.null;
    }
}

@implementation MCControllerHaptics

+ (instancetype)shared {
    static MCControllerHaptics *s_inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        mc_haptics_lf_init(&g_hc_lf_audio);
        s_inst = [[MCControllerHaptics alloc] init];
        g_hc_wake_inst = s_inst;
    });
    return s_inst;
}

static void mc_haptics_wake_worker(void) {
    dispatch_queue_t q = g_hc_wake_queue;
    MCControllerHaptics *inst = g_hc_wake_inst;
    if (!q || !inst) return;
    dispatch_async(q, ^{
        [inst ensureCoalesceTimerRunningLocked];
    });
}

- (instancetype)init {
    self = [super init];
    if (self) {
        pthread_mutex_init(&_lock, NULL);
        _mode = MCHapticsRouteModeAuto;
        _strengthScale = 0.85f;
        _lowEma = 0.015f;
        _highEma = 0.012f;
        _hapticQueue = dispatch_queue_create("com.machbox.controller.haptics",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        g_hc_wake_queue = _hapticQueue;
        _leftBurstPool = mc_make_empty_burst_pool();
        _rightBurstPool = mc_make_empty_burst_pool();
        _hardwareSummaryText = MCLoc(@"未连接震动手柄", @"No Haptic Controller");
        atomic_store_explicit(&g_hc_lf_audio.app_active, false, memory_order_release);
        mc_haptics_lf_set_engine_running(&g_hc_lf_audio, false);
        atomic_store_explicit(&g_hc_lf_audio.in_background, 1, memory_order_release);
        _inBackground = YES;
        [self reloadPreferences];

        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserver:self selector:@selector(onControllersChanged:) name:GCControllerDidConnectNotification object:nil];
        [nc addObserver:self selector:@selector(onControllersChanged:) name:GCControllerDidDisconnectNotification object:nil];
        [nc addObserver:self selector:@selector(onWillResignActive:) name:UIApplicationWillResignActiveNotification object:nil];
        [nc addObserver:self selector:@selector(onDidEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
        [nc addObserver:self selector:@selector(onDidBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
        [nc addObserver:self selector:@selector(onAudioSessionInterruption:) name:AVAudioSessionInterruptionNotification object:nil];

        dispatch_async(_hapticQueue, ^{
            [self refreshTopologyLocked];
        });
        __weak typeof(self) weakSelf = self;
        void (^activateIfActive)(void) = ^{
            MCControllerHaptics *ss = weakSelf;
            if (!ss) return;
            if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
                [ss resumeForForeground];
            }
        };
        if (NSThread.isMainThread) {
            activateIfActive();
        } else {
            dispatch_async(dispatch_get_main_queue(), activateIfActive);
        }
        const char *stressEnv = getenv("MC_HAPTICS_SUSPEND_STRESS");
        if (stressEnv && stressEnv[0] == '1') {
            [self scheduleDiagnosticSuspendStress];
        }
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (_coalesceTimer) {
        dispatch_source_cancel(_coalesceTimer);
        _coalesceTimer = nil;
    }
    pthread_mutex_destroy(&_lock);
}

#pragma mark - Preferences & Accessors

- (MCHapticsRouteMode)mode {
    pthread_mutex_lock(&_lock);
    MCHapticsRouteMode m = _mode;
    pthread_mutex_unlock(&_lock);
    return m;
}

- (void)setMode:(MCHapticsRouteMode)mode {
    if (mode < MCHapticsRouteModeAuto || mode > MCHapticsRouteModeOff) mode = MCHapticsRouteModeAuto;
    pthread_mutex_lock(&_lock);
    _mode = mode;
    int32_t audioOn = (mode == MCHapticsRouteModeAuto || mode == MCHapticsRouteModeAudio) ? 1 : 0;
    atomic_store_explicit(&g_hc_lf_audio.audio_enabled, audioOn, memory_order_release);
    if (!audioOn) {
        atomic_store_explicit(&g_hc_lf_audio.low_q16, 0, memory_order_release);
        atomic_store_explicit(&g_hc_lf_audio.high_q16, 0, memory_order_release);
        _audioLowPeak = 0.0f;
        _audioHighPeak = 0.0f;
    }
    if (mode == MCHapticsRouteModeOff) {
        _peakHoldLarge = 0.0f;
        _peakHoldSmall = 0.0f;
        _nativeLarge = 0.0f;
        _nativeSmall = 0.0f;
        _audioLowPeak = 0.0f;
        _audioHighPeak = 0.0f;
    }
    pthread_mutex_unlock(&_lock);
    if (mode == MCHapticsRouteModeOff) {
        dispatch_async(_hapticQueue, ^{
            [self stopAllOutputsLocked];
        });
    }
}

- (float)strengthScale {
    pthread_mutex_lock(&_lock);
    float s = _strengthScale;
    pthread_mutex_unlock(&_lock);
    return s;
}

- (void)setStrengthScale:(float)strengthScale {
    pthread_mutex_lock(&_lock);
    _strengthScale = mc_clamp01(strengthScale);
    pthread_mutex_unlock(&_lock);
}

- (void)reloadPreferences {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *modeRaw = ([ud stringForKey:@"MCHapticsMode"] ?: @"auto").lowercaseString;
    MCHapticsRouteMode m = MCHapticsRouteModeAuto;
    if ([modeRaw isEqualToString:@"off"] || [modeRaw isEqualToString:@"0"] || [modeRaw isEqualToString:@"false"]) {
        m = MCHapticsRouteModeOff;
    } else if ([modeRaw isEqualToString:@"native"] || [modeRaw isEqualToString:@"native_only"] ||
               [modeRaw isEqualToString:@"rumble"] || [modeRaw isEqualToString:@"rumble_only"]) {
        m = MCHapticsRouteModeNative;
    } else if ([modeRaw isEqualToString:@"audio"] || [modeRaw isEqualToString:@"audio_assist"]) {
        m = MCHapticsRouteModeAudio;
    }

    NSString *strRaw = ([ud stringForKey:@"MCHapticsStrength"] ?: @"medium").lowercaseString;
    float sc = 0.85f;
    if ([strRaw isEqualToString:@"low"] || [strRaw isEqualToString:@"weak"] || [strRaw isEqualToString:@"light"]) {
        sc = 0.55f;
    } else if ([strRaw isEqualToString:@"high"] || [strRaw isEqualToString:@"strong"]) {
        sc = 1.0f;
    }

    [self setStrengthScale:sc];
    [self setMode:m];
}

- (BOOL)hasExternalHaptics {
    MCHapticsTopologyKind k = self.topologyKind;
    return (k == MCHapticsTopologyExternalSingle ||
            k == MCHapticsTopologyDualHandles ||
            k == MCHapticsTopologyJoyConDual ||
            k == MCHapticsTopologyNS2BLE);
}

- (BOOL)isAlpsLinearDualChannel {
    return self.topologyKind == MCHapticsTopologyJoyConDual;
}

- (BOOL)hasActiveTapticEngine {
    return self.tapticEngine != nil || CHHapticEngine.capabilitiesForHardware.supportsHaptics;
}

- (NSString *)activeHardwareSummary {
    return self.hardwareSummaryText ?: MCLoc(@"未连接震动手柄", @"No Haptic Controller");
}

#pragma mark - Notifications & Topology Discovery

- (void)onControllersChanged:(NSNotification *)note {
    (void)note;
    [self refreshTopology];
}

- (void)onWillResignActive:(NSNotification *)note {
    (void)note;
    [self pauseForBackground];
}

- (void)onDidEnterBackground:(NSNotification *)note {
    (void)note;
    [self pauseForBackground];
}

- (void)onDidBecomeActive:(NSNotification *)note {
    (void)note;
    [self resumeForForeground];
}

- (void)onAudioSessionInterruption:(NSNotification *)note {
    NSNumber *typeVal = note.userInfo[AVAudioSessionInterruptionTypeKey];
    if (!typeVal) return;
    AVAudioSessionInterruptionType t = (AVAudioSessionInterruptionType)[typeVal unsignedIntegerValue];
    if (t == AVAudioSessionInterruptionTypeBegan) {
        [self pauseForBackground];
    } else if (t == AVAudioSessionInterruptionTypeEnded) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            MCControllerHaptics *ss = weakSelf;
            if (!ss) return;
            if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
                [ss resumeForForeground];
            }
        });
    }
}

- (void)scheduleDiagnosticSuspendStress {
    static _Atomic bool s_scheduled = false;
    if (atomic_exchange_explicit(&s_scheduled, true, memory_order_acq_rel)) return;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        MCControllerHaptics *ss = weakSelf;
        if (!ss) return;
        uint64_t exBefore = atomic_load_explicit(&g_hp_exception_count, memory_order_relaxed);
        [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationWillResignActiveNotification object:UIApplication.sharedApplication];
        int pausedRunning = mc_haptics_lf_is_engine_running(&g_hc_lf_audio) ? 1 : 0;
        dispatch_group_t grp = dispatch_group_create();
        for (int t = 0; t < 2; ++t) {
            dispatch_group_async(grp, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                float pcm[256 * 2];
                for (int f = 0; f < 256; ++f) {
                    float v = sinf(2.0f * (float)M_PI * 80.0f * ((float)f / 48000.0f)) * 0.85f;
                    pcm[f * 2] = v;
                    pcm[f * 2 + 1] = v;
                }
                for (int i = 0; i < 250; ++i) {
                    machbox_haptics_submit_audio_pcm_f32(pcm, 256, 2, 48000);
                    machbox_haptics_submit_native_f32(0.85f, 0.70f);
                }
            });
        }
        dispatch_group_notify(grp, dispatch_get_main_queue(), ^{
            uint64_t exPaused = atomic_load_explicit(&g_hp_exception_count, memory_order_relaxed) - exBefore;
            fprintf(stderr, "[MCControllerHaptics] suspend_stress: paused_running=%d dropped_ok=1 exceptions=%llu\n",
                    pausedRunning, (unsigned long long)exPaused);
            fflush(stderr);
            [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationDidBecomeActiveNotification object:UIApplication.sharedApplication];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(400 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                uint64_t exTotal = atomic_load_explicit(&g_hp_exception_count, memory_order_relaxed) - exBefore;
                int resumedRunning = mc_haptics_lf_is_engine_running(&g_hc_lf_audio) ? 1 : 0;
                fprintf(stderr, "[MCControllerHaptics] suspend_stress: resumed_running=%d exceptions=%llu\n",
                        resumedRunning, (unsigned long long)exTotal);
                fflush(stderr);
            });
        });
    });
}

- (void)refreshTopology {
    dispatch_async(_hapticQueue, ^{
        [self refreshTopologyLocked];
    });
}

- (nullable CHHapticEngine *)createEngineForController:(GCController *)gc
                                              locality:(nullable GCHapticsLocality)loc
                                               isRight:(BOOL)isRight {
    if (!gc || !gc.haptics) return nil;
    CHHapticEngine *eng = nil;
    @try {
        eng = loc.length
            ? [gc.haptics createEngineWithLocality:loc]
            : [gc.haptics createEngineWithLocality:GCHapticsLocalityDefault];
        if (!eng && loc.length && ![loc isEqualToString:GCHapticsLocalityDefault]) {
            eng = [gc.haptics createEngineWithLocality:GCHapticsLocalityDefault];
        }
    } @catch (NSException *ex) {
        mc_haptics_handle_exception("createEngineWithLocality", ex);
        return nil;
    }
    if (!eng) return nil;
    eng.playsHapticsOnly = YES;
    eng.autoShutdownEnabled = NO;
    __weak typeof(self) weakSelf = self;
    __weak CHHapticEngine *weakEng = eng;
    eng.stoppedHandler = ^(CHHapticEngineStoppedReason reason) {
        (void)reason;
        mc_haptics_lf_set_engine_running(&g_hc_lf_audio, false);
        MCControllerHaptics *ss = weakSelf;
        if (!ss) return;
        dispatch_async(ss.hapticQueue, ^{
            if (isRight) {
                if (ss.rightEngine == weakEng) {
                    ss.rightEngineStarted = NO;
                    ss.rightPlayerPlaying = NO;
                    mc_clear_burst_pool(ss.rightBurstPool);
                }
            } else {
                if (ss.leftEngine == weakEng) {
                    ss.leftEngineStarted = NO;
                    ss.leftPlayerPlaying = NO;
                    mc_clear_burst_pool(ss.leftBurstPool);
                }
            }
        });
    };
    eng.resetHandler = ^{
        mc_haptics_lf_set_engine_running(&g_hc_lf_audio, false);
        MCControllerHaptics *ss = weakSelf;
        if (!ss) return;
        dispatch_async(ss.hapticQueue, ^{
            if (isRight) {
                if (ss.rightEngine == weakEng) {
                    ss.rightEngineStarted = NO;
                    ss.rightPlayerPlaying = NO;
                    ss.rightPlayer = nil;
                    mc_clear_burst_pool(ss.rightBurstPool);
                }
            } else {
                if (ss.leftEngine == weakEng) {
                    ss.leftEngineStarted = NO;
                    ss.leftPlayerPlaying = NO;
                    ss.leftPlayer = nil;
                    mc_clear_burst_pool(ss.leftBurstPool);
                }
            }
        });
    };
    return eng;
}

- (void)teardownExternalEnginesLocked {
    mc_haptics_lf_set_engine_running(&g_hc_lf_audio, false);
    @try { [self.leftPlayer stopAtTime:CHHapticTimeImmediate error:nil]; } @catch (NSException *ex) { mc_haptics_handle_exception("leftPlayer.stopAtTime(teardown)", ex); }
    @try { [self.rightPlayer stopAtTime:CHHapticTimeImmediate error:nil]; } @catch (NSException *ex) { mc_haptics_handle_exception("rightPlayer.stopAtTime(teardown)", ex); }
    self.leftPlayer = nil;
    self.rightPlayer = nil;
    mc_clear_burst_pool(self.leftBurstPool);
    mc_clear_burst_pool(self.rightBurstPool);
    self.leftPlayerPlaying = NO;
    self.rightPlayerPlaying = NO;
    @try { [self.leftEngine stopWithCompletionHandler:nil]; } @catch (NSException *ex) { mc_haptics_handle_exception("leftEngine.stop(teardown)", ex); }
    @try { [self.rightEngine stopWithCompletionHandler:nil]; } @catch (NSException *ex) { mc_haptics_handle_exception("rightEngine.stop(teardown)", ex); }
    self.leftEngine = nil;
    self.rightEngine = nil;
    self.leftEngineStarted = NO;
    self.rightEngineStarted = NO;
    self.leftController = nil;
    self.rightController = nil;
    self.leftLocality = nil;
    self.rightLocality = nil;
}

- (void)refreshTopologyLocked {
    NSArray<GCController *> *controllers = [GCController controllers];
    GCController *nonHapticController = nil;

    // Log discovered controllers and supported localities cleanly
    for (GCController *c in controllers) {
        NSSet<GCHapticsLocality> *locs = c.haptics.supportedLocalities;
        NSString *locDesc = locs.count ? [[locs.allObjects sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@","] : @"none";
        if (self.loggedProbeCount < 16) {
            self.loggedProbeCount++;
            fprintf(stderr, "[MCControllerHaptics] probe controller vendor='%s' category='%s' hasHaptics=%d localities=[%s]\n",
                    (c.vendorName ?: @"").UTF8String,
                    (c.productCategory ?: @"").UTF8String,
                    c.haptics != nil ? 1 : 0,
                    locDesc.UTF8String);
            fflush(stderr);
        }
        if (!c.haptics && !nonHapticController && (c.extendedGamepad || c.microGamepad)) {
            nonHapticController = c;
        }
    }

    // Tier 1: Single synthetic/combined controller exposing both JoyCon (L) & JoyCon (R) localities
    GCController *tier1Ctrl = nil;
    GCHapticsLocality tier1LeftLoc = nil, tier1RightLoc = nil;
    for (GCController *c in controllers) {
        if (!c.haptics) continue;
        GCHapticsLocality foundL = nil, foundR = nil;
        for (GCHapticsLocality l in c.haptics.supportedLocalities) {
            if (!foundL && mc_string_is_joycon_left_loc(l)) foundL = l;
            if (!foundR && mc_string_is_joycon_right_loc(l)) foundR = l;
        }
        if (foundL && foundR) {
            tier1Ctrl = c;
            tier1LeftLoc = foundL;
            tier1RightLoc = foundR;
            break;
        }
    }

    // Tier 2: Two separate split Joy-Con controllers (Left + Right)
    GCController *tier2Left = nil, *tier2Right = nil;
    if (!tier1Ctrl) {
        for (GCController *c in controllers) {
            if (!c.haptics) continue;
            NSInteger side = mc_controller_joycon_side(c);
            if (side < 0 && !tier2Left) tier2Left = c;
            else if (side > 0 && !tier2Right) tier2Right = c;
        }
    }

    // Tier 3: Standard LeftHandle + RightHandle
    GCController *tier3Ctrl = nil;
    if (!tier1Ctrl && !(tier2Left && tier2Right)) {
        for (GCController *c in controllers) {
            if (!c.haptics) continue;
            NSSet<GCHapticsLocality> *locs = c.haptics.supportedLocalities;
            if ([locs containsObject:GCHapticsLocalityLeftHandle] &&
                [locs containsObject:GCHapticsLocalityRightHandle]) {
                tier3Ctrl = c;
                break;
            }
        }
    }

    // Tier 4: Single-locality external controller
    GCController *tier4Ctrl = nil;
    GCHapticsLocality tier4Loc = nil;
    if (!tier1Ctrl && !(tier2Left && tier2Right) && !tier3Ctrl) {
        for (GCController *c in controllers) {
            if (!c.haptics) continue;
            NSSet<GCHapticsLocality> *locs = c.haptics.supportedLocalities;
            tier4Ctrl = c;
            if ([locs containsObject:GCHapticsLocalityHandles]) tier4Loc = GCHapticsLocalityHandles;
            else if ([locs containsObject:GCHapticsLocalityDefault]) tier4Loc = GCHapticsLocalityDefault;
            else tier4Loc = locs.anyObject ?: GCHapticsLocalityDefault;
            break;
        }
    }

    MCHapticsTopologyKind nextKind = MCHapticsTopologyNone;
    NSString *nextSummary = nil;

    if (tier1Ctrl) {
        nextKind = MCHapticsTopologyJoyConDual;
        nextSummary = MCLoc(@"Joy-Con (L/R) · 双通道 HD 线性 (ALPS)", @"Joy-Con (L/R) · Dual ALPS HD Linear");
        if (self.topologyKind != nextKind || self.leftController != tier1Ctrl ||
            ![self.leftLocality isEqualToString:tier1LeftLoc] || ![self.rightLocality isEqualToString:tier1RightLoc]) {
            [self teardownExternalEnginesLocked];
            self.leftController = tier1Ctrl;
            self.rightController = tier1Ctrl;
            self.leftLocality = tier1LeftLoc;
            self.rightLocality = tier1RightLoc;
            self.leftEngine = [self createEngineForController:tier1Ctrl locality:tier1LeftLoc isRight:NO];
            self.rightEngine = [self createEngineForController:tier1Ctrl locality:tier1RightLoc isRight:YES];
        }
    } else if (tier2Left && tier2Right) {
        nextKind = MCHapticsTopologyJoyConDual;
        nextSummary = MCLoc(@"分体 Joy-Con (L)+(R) · 双通道 HD 线性 (ALPS)", @"Split Joy-Con (L)+(R) · Dual ALPS HD");
        if (self.topologyKind != nextKind || self.leftController != tier2Left || self.rightController != tier2Right) {
            [self teardownExternalEnginesLocked];
            self.leftController = tier2Left;
            self.rightController = tier2Right;
            self.leftLocality = GCHapticsLocalityDefault;
            self.rightLocality = GCHapticsLocalityDefault;
            for (GCHapticsLocality l in tier2Left.haptics.supportedLocalities) {
                if (mc_string_is_joycon_left_loc(l)) { self.leftLocality = l; break; }
            }
            for (GCHapticsLocality l in tier2Right.haptics.supportedLocalities) {
                if (mc_string_is_joycon_right_loc(l)) { self.rightLocality = l; break; }
            }
            self.leftEngine = [self createEngineForController:tier2Left locality:self.leftLocality isRight:NO];
            self.rightEngine = [self createEngineForController:tier2Right locality:self.rightLocality isRight:YES];
        }
    } else if (tier3Ctrl) {
        nextKind = MCHapticsTopologyDualHandles;
        NSString *name = tier3Ctrl.vendorName.length ? tier3Ctrl.vendorName : (tier3Ctrl.productCategory ?: @"Controller");
        nextSummary = [NSString stringWithFormat:MCLoc(@"%@ · 双握把马达", @"%@ · Dual Handle"), name];
        if (self.topologyKind != nextKind || self.leftController != tier3Ctrl) {
            [self teardownExternalEnginesLocked];
            self.leftController = tier3Ctrl;
            self.rightController = tier3Ctrl;
            self.leftLocality = GCHapticsLocalityLeftHandle;
            self.rightLocality = GCHapticsLocalityRightHandle;
            self.leftEngine = [self createEngineForController:tier3Ctrl locality:GCHapticsLocalityLeftHandle isRight:NO];
            self.rightEngine = [self createEngineForController:tier3Ctrl locality:GCHapticsLocalityRightHandle isRight:YES];
        }
    } else if (tier4Ctrl) {
        NSInteger side = mc_controller_joycon_side(tier4Ctrl);
        nextKind = (side != 0) ? MCHapticsTopologyJoyConDual : MCHapticsTopologyExternalSingle;
        NSString *name = tier4Ctrl.vendorName.length ? tier4Ctrl.vendorName : (tier4Ctrl.productCategory ?: @"Controller");
        nextSummary = (side != 0)
            ? [NSString stringWithFormat:MCLoc(@"%@ · 单侧 HD 线性 (ALPS)", @"%@ · Single ALPS HD"), name]
            : [NSString stringWithFormat:MCLoc(@"%@ · 单通道混音震动", @"%@ · Single Channel"), name];
        if (self.topologyKind != nextKind || self.leftController != tier4Ctrl) {
            [self teardownExternalEnginesLocked];
            self.leftController = tier4Ctrl;
            self.rightController = nil;
            self.leftLocality = tier4Loc;
            self.rightLocality = nil;
            self.leftEngine = [self createEngineForController:tier4Ctrl locality:tier4Loc isRight:NO];
        }
    } else {
        [self teardownExternalEnginesLocked];
        MCShimNS2IsConnFn ns2Conn = (MCShimNS2IsConnFn)dlsym(RTLD_DEFAULT, "ShimNS2IsConnected");
        if (ns2Conn && ns2Conn()) {
            nextKind = MCHapticsTopologyNS2BLE;
            nextSummary = MCLoc(@"Switch 2 NS2BLE · 原生双侧 HD 线性", @"Switch 2 NS2BLE · Dual HD Linear");
        } else if (mc_haptics_should_use_device_fallback(false, controllers.count > 0,
                                                         CHHapticEngine.capabilitiesForHardware.supportsHaptics)) {
            nextKind = MCHapticsTopologyTapticOnly;
            NSString *name = nonHapticController
                ? (nonHapticController.vendorName.length ? nonHapticController.vendorName
                                                         : (nonHapticController.productCategory ?: @"外接手柄"))
                : @"外接手柄";
            nextSummary = [NSString stringWithFormat:MCLoc(@"%@ · 回退机身 Taptic Engine", @"%@ · Fallback to device Taptic Engine"), name];
        } else if (CHHapticEngine.capabilitiesForHardware.supportsHaptics) {
            nextKind = MCHapticsTopologyTapticOnly;
            nextSummary = MCLoc(@"iPhone Taptic Engine (机身线性马达)", @"iPhone Taptic Engine");
        } else {
            nextKind = MCHapticsTopologyNone;
            nextSummary = MCLoc(@"无可用震动马达（可连接双子星/外接手柄）", @"No Haptic Actuator (Connect Controller)");
        }
    }

    // A controller can advertise haptics yet fail to create an engine (or only produce nil engines).
    // Never leave the selected external topology silent when the device itself has a Taptic Engine.
    const BOOL externalEngineMissing =
        (nextKind == MCHapticsTopologyJoyConDual ||
         nextKind == MCHapticsTopologyDualHandles ||
         nextKind == MCHapticsTopologyExternalSingle) &&
        self.leftEngine == nil && self.rightEngine == nil;
    if (externalEngineMissing) {
        GCController *failed = self.leftController ?: nonHapticController;
        NSString *name = failed
            ? (failed.vendorName.length ? failed.vendorName : (failed.productCategory ?: @"外接手柄"))
            : @"外接手柄";
        [self teardownExternalEnginesLocked];
        if (CHHapticEngine.capabilitiesForHardware.supportsHaptics) {
            nextKind = MCHapticsTopologyTapticOnly;
            nextSummary = [NSString stringWithFormat:MCLoc(@"%@ · 回退机身 Taptic Engine", @"%@ · Fallback to device Taptic Engine"), name];
        } else {
            nextKind = MCHapticsTopologyNone;
            nextSummary = MCLoc(@"无可用震动马达（可连接双子星/外接手柄）", @"No Haptic Actuator (Connect Controller)");
        }
    }

    BOOL changed = (self.topologyKind != nextKind) || ![self.hardwareSummaryText isEqualToString:nextSummary];
    self.topologyKind = nextKind;
    self.hardwareSummaryText = nextSummary;
    if (changed) {
        fprintf(stderr, "[MCControllerHaptics] active topology=%ld summary='%s'\n",
                (long)nextKind, nextSummary.UTF8String);
        fflush(stderr);
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:MCControllerHapticsDidChangeNotification object:self];
        });
    }
}

#pragma mark - Engine Startup & Continuous Players

- (nullable id<CHHapticAdvancedPatternPlayer>)makeContinuousPlayerForEngine:(CHHapticEngine *)engine
                                                                sharpness:(float)sharpness {
    if (!engine) return nil;
    // Base intensity MUST be 1.0f because CHHapticDynamicParameterIDHapticIntensityControl
    // scales the event amplitude multiplicatively on iOS CoreHaptics.
    CHHapticEventParameter *pInt = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1.0f];
    CHHapticEventParameter *pShp = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:sharpness];
    CHHapticEvent *ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                                      parameters:@[pInt, pShp]
                                                    relativeTime:0.0
                                                        duration:600.0];
    NSError *err = nil;
    CHHapticPattern *pat = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:&err];
    if (!pat || err) return nil;
    @try {
        id<CHHapticAdvancedPatternPlayer> p = [engine createAdvancedPlayerWithPattern:pat error:&err];
        if (p && !err) {
            p.loopEnabled = YES;
            return p;
        }
    } @catch (NSException *ex) {
        mc_haptics_handle_exception("createAdvancedPlayerWithPattern", ex);
    }
    return nil;
}

- (void)fallbackExternalLocalityLockedWithReason:(NSString *)reason {
    if (_localityFallbackAttempted) return;
    GCController *ctrl = self.leftController ?: self.rightController;
    if (!ctrl || !ctrl.haptics) return;
    _localityFallbackAttempted = YES;
    NSSet<GCHapticsLocality> *locs = ctrl.haptics.supportedLocalities;
    GCHapticsLocality fbLoc = [locs containsObject:GCHapticsLocalityDefault]
        ? GCHapticsLocalityDefault
        : ([locs containsObject:GCHapticsLocalityAll] ? GCHapticsLocalityAll : (locs.anyObject ?: GCHapticsLocalityDefault));
    fprintf(stderr, "[MCControllerHaptics] locality fallback -> %s (reason=%s)\n",
            fbLoc.UTF8String, (reason ?: @"unknown").UTF8String);
    fflush(stderr);
    [self teardownExternalEnginesLocked];
    self.leftController = ctrl;
    self.rightController = nil;
    self.leftLocality = fbLoc;
    self.rightLocality = nil;
    self.topologyKind = MCHapticsTopologyExternalSingle;
    NSString *name = ctrl.vendorName.length ? ctrl.vendorName : (ctrl.productCategory ?: @"Controller");
    self.hardwareSummaryText = [NSString stringWithFormat:MCLoc(@"%@ · 单通道回退震动", @"%@ · Single Fallback"), name];
    self.leftEngine = [self createEngineForController:ctrl locality:fbLoc isRight:NO];
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:MCControllerHapticsDidChangeNotification object:self];
    });
}

- (BOOL)fireBurstOnExternalEngine:(CHHapticEngine *)eng
                      startedFlag:(BOOL *)startedFlag
                         locality:(nullable NSString *)loc
                          isRight:(BOOL)isRight
                        intensity:(float)intensity
                        sharpness:(float)sharpness
                         duration:(NSTimeInterval)duration
                            nowMs:(uint64_t)nowMs
                      lastBurstMs:(uint64_t *)lastBurstMs
                        sharpEdge:(BOOL)sharpEdge {
    if (!eng || intensity <= 0.01f) return YES;
    if (!sharpEdge && *lastBurstMs != 0 && nowMs < *lastBurstMs + 50ULL) {
        return YES;
    }
    const char *sideTag = isRight ? "R" : "L";
    const char *locTag = (loc ?: GCHapticsLocalityDefault).UTF8String;
    if (!*startedFlag) {
        if (self.inBackground || !atomic_load_explicit(&g_hc_lf_audio.app_active, memory_order_acquire)) {
            return NO;
        }
        NSError *startErr = nil;
        BOOL ok = NO;
        @try {
            ok = [eng startAndReturnError:&startErr];
        } @catch (NSException *ex) {
            mc_haptics_handle_exception("external.startAndReturnError", ex);
            *startedFlag = NO;
            return NO;
        }
        if (!ok || startErr) {
            if (_burstErrorLogged < 16) {
                _burstErrorLogged++;
                fprintf(stderr, "[MCControllerHaptics] startAndReturnError side=%s loc=%s err=%s\n",
                        sideTag, locTag, startErr ? startErr.localizedDescription.UTF8String : "false");
                fflush(stderr);
            }
            return NO;
        }
        *startedFlag = YES;
        mc_haptics_lf_set_engine_running(&g_hc_lf_audio, true);
    }
    if (!mc_haptics_lf_is_engine_running(&g_hc_lf_audio)) {
        return NO;
    }
    atomic_fetch_add_explicit(&g_hp_burst_calls, 1, memory_order_relaxed);
    NSError *playErr = nil;
    id<CHHapticPatternPlayer> player = nil;
    NSMutableArray<id> *pool = isRight ? self.rightBurstPool : self.leftBurstPool;
    const BOOL canUsePool = (pool != nil && duration <= 0.12);
    NSUInteger poolIdx = 0;
    float effIntensity = mc_clamp01(intensity);
    if (canUsePool) {
        const int tier = mc_haptics_quantize_tier(effIntensity);
        const int sharpBucket = (sharpness > 0.45f) ? 1 : 0;
        poolIdx = (NSUInteger)(sharpBucket * MC_HAPTICS_TIER_COUNT + tier);
        effIntensity = kMCHapticsTierIntensities[tier];
        id cached = pool[poolIdx];
        if (cached && cached != NSNull.null) {
            player = cached;
        }
    }
    if (!player) {
        CHHapticEventParameter *pInt = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:effIntensity];
        CHHapticEventParameter *pShp = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:mc_clamp01(sharpness)];
        CHHapticEvent *ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                                          parameters:@[pInt, pShp]
                                                        relativeTime:0.0
                                                            duration:canUsePool ? 0.095 : fmax(0.06, duration)];
        NSError *patErr = nil;
        CHHapticPattern *pat = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:&patErr];
        if (!pat || patErr) {
            if (_burstErrorLogged < 16) {
                _burstErrorLogged++;
                fprintf(stderr, "[MCControllerHaptics] initWithEvents error side=%s loc=%s err=%s\n",
                        sideTag, locTag, patErr ? patErr.localizedDescription.UTF8String : "nil");
                fflush(stderr);
            }
            return NO;
        }
        atomic_fetch_add_explicit(&g_hp_burst_alloc_players, 1, memory_order_relaxed);
        @try {
            player = [eng createPlayerWithPattern:pat error:&playErr];
        } @catch (NSException *ex) {
            mc_haptics_handle_exception("external.createPlayerWithPattern", ex);
            *startedFlag = NO;
            if (canUsePool) mc_clear_burst_pool(pool);
            return NO;
        }
        if (!player || playErr) {
            if (_burstErrorLogged < 16) {
                _burstErrorLogged++;
                fprintf(stderr, "[MCControllerHaptics] createPlayerWithPattern side=%s loc=%s err=%s\n",
                        sideTag, locTag, playErr ? playErr.localizedDescription.UTF8String : "nil");
                fflush(stderr);
            }
            return NO;
        }
        if (canUsePool) {
            pool[poolIdx] = player;
        }
    }
    BOOL startedOk = NO;
    @try {
        startedOk = [player startAtTime:CHHapticTimeImmediate error:&playErr];
    } @catch (NSException *ex) {
        mc_haptics_handle_exception("external.startAtTime", ex);
        *startedFlag = NO;
        if (canUsePool) mc_clear_burst_pool(pool);
        return NO;
    }
    if (!startedOk || playErr) {
        if (canUsePool) {
            pool[poolIdx] = NSNull.null;
        }
        if (_burstErrorLogged < 16) {
            _burstErrorLogged++;
            fprintf(stderr, "[MCControllerHaptics] startAtTime side=%s loc=%s err=%s\n",
                    sideTag, locTag, playErr ? playErr.localizedDescription.UTF8String : "nil");
            fflush(stderr);
        }
        return NO;
    }
    *lastBurstMs = nowMs;
    if (_burstSuccessLogged < 12) {
        _burstSuccessLogged++;
        fprintf(stderr, "[MCControllerHaptics] burst OK side=%s loc=%s intensity=%.2f sharp=%.2f dur=%.2fs startError=nil playError=nil\n",
                sideTag, locTag, effIntensity, sharpness, canUsePool ? 0.095 : duration);
        fflush(stderr);
    }
    return YES;
}

- (BOOL)ensureEngine:(CHHapticEngine *)eng
         startedFlag:(BOOL *)startedFlag
          playerSlot:(__strong id<CHHapticAdvancedPatternPlayer> *)playerSlot
           sharpness:(float)sharpness {
    if (!eng) return NO;
    if (self.inBackground || !atomic_load_explicit(&g_hc_lf_audio.app_active, memory_order_acquire)) {
        return NO;
    }
    if (!*startedFlag) {
        NSError *err = nil;
        BOOL ok = NO;
        @try {
            ok = [eng startAndReturnError:&err];
        } @catch (NSException *ex) {
            mc_haptics_handle_exception("ensureEngine.startAndReturnError", ex);
            *startedFlag = NO;
            return NO;
        }
        if (!ok || err) {
            return NO;
        }
        *startedFlag = YES;
        mc_haptics_lf_set_engine_running(&g_hc_lf_audio, true);
    }
    if (!*playerSlot) {
        *playerSlot = [self makeContinuousPlayerForEngine:eng sharpness:sharpness];
    }
    return (*playerSlot != nil);
}

- (BOOL)ensureTapticReadyLocked {
    if (!CHHapticEngine.capabilitiesForHardware.supportsHaptics) return NO;
    if (self.inBackground || !atomic_load_explicit(&g_hc_lf_audio.app_active, memory_order_acquire)) {
        return NO;
    }
    if (!self.tapticEngine) {
        NSError *err = nil;
        CHHapticEngine *eng = nil;
        @try {
            eng = [[CHHapticEngine alloc] initAndReturnError:&err];
        } @catch (NSException *ex) {
            mc_haptics_handle_exception("taptic.initAndReturnError", ex);
            return NO;
        }
        if (!eng || err) return NO;
        eng.playsHapticsOnly = YES;
        eng.autoShutdownEnabled = NO;
        __weak typeof(self) weakSelf = self;
        eng.stoppedHandler = ^(CHHapticEngineStoppedReason reason) {
            (void)reason;
            mc_haptics_lf_set_engine_running(&g_hc_lf_audio, false);
            MCControllerHaptics *ss = weakSelf;
            if (!ss) return;
            dispatch_async(ss.hapticQueue, ^{
                ss.tapticStarted = NO;
                ss.tapticPlaying = NO;
            });
        };
        eng.resetHandler = ^{
            mc_haptics_lf_set_engine_running(&g_hc_lf_audio, false);
            MCControllerHaptics *ss = weakSelf;
            if (!ss) return;
            dispatch_async(ss.hapticQueue, ^{
                ss.tapticStarted = NO;
                ss.tapticPlaying = NO;
                ss.tapticPlayer = nil;
            });
        };
        self.tapticEngine = eng;
    }
    return [self ensureEngine:self.tapticEngine
                  startedFlag:&_tapticStarted
                   playerSlot:&_tapticPlayer
                    sharpness:0.35f];
}

- (void)startActiveEnginesLocked {
    if (self.inBackground || !atomic_load_explicit(&g_hc_lf_audio.app_active, memory_order_acquire)) {
        mc_haptics_lf_set_engine_running(&g_hc_lf_audio, false);
        return;
    }
    if (self.topologyKind == MCHapticsTopologyJoyConDual || self.topologyKind == MCHapticsTopologyDualHandles) {
        BOOL okL = [self ensureEngine:self.leftEngine startedFlag:&_leftEngineStarted playerSlot:&_leftPlayer sharpness:0.20f];
        BOOL okR = [self ensureEngine:self.rightEngine startedFlag:&_rightEngineStarted playerSlot:&_rightPlayer sharpness:0.72f];
        mc_haptics_lf_set_engine_running(&g_hc_lf_audio, (okL || okR || self.leftEngineStarted || self.rightEngineStarted));
    } else if (self.topologyKind == MCHapticsTopologyExternalSingle) {
        BOOL ok = [self ensureEngine:self.leftEngine startedFlag:&_leftEngineStarted playerSlot:&_leftPlayer sharpness:0.35f];
        mc_haptics_lf_set_engine_running(&g_hc_lf_audio, (ok || self.leftEngineStarted));
    } else if (self.topologyKind == MCHapticsTopologyNS2BLE) {
        mc_haptics_lf_set_engine_running(&g_hc_lf_audio, true);
    } else if (self.topologyKind == MCHapticsTopologyTapticOnly) {
        BOOL ok = [self ensureTapticReadyLocked];
        mc_haptics_lf_set_engine_running(&g_hc_lf_audio, (ok && self.tapticStarted));
    } else {
        mc_haptics_lf_set_engine_running(&g_hc_lf_audio, false);
    }
}

#pragma mark - ALPS Curve Mapping, Continuous Drive & Step-Edge Transient Punch

static inline float mc_map_intensity(float raw, BOOL isAlps, float strengthScale) {
    if (raw <= 0.02f || strengthScale <= 0.01f) return 0.0f;
    float norm = mc_clamp01((raw - 0.02f) / 0.98f);
    float mapped = isAlps
        ? (0.22f + 0.78f * powf(norm, 0.85f))
        : (0.12f + 0.88f * norm);
    return mc_clamp01(mapped * strengthScale);
}

- (void)driveContinuousPlayer:(id<CHHapticAdvancedPatternPlayer>)player
                  playingFlag:(BOOL *)playingFlag
                    intensity:(float)intensity
                    sharpness:(float)sharpness {
    if (!player || self.inBackground || !mc_haptics_lf_is_engine_running(&g_hc_lf_audio)) return;
    NSError *err = nil;
    if (intensity <= 0.01f) {
        if (*playingFlag) {
            @try {
                [player stopAtTime:CHHapticTimeImmediate error:&err];
            } @catch (NSException *ex) {
                mc_haptics_handle_exception("driveContinuous.stopAtTime", ex);
            }
            *playingFlag = NO;
        }
        return;
    }
    if (!*playingFlag) {
        BOOL started = NO;
        @try {
            started = [player startAtTime:CHHapticTimeImmediate error:&err];
        } @catch (NSException *ex) {
            mc_haptics_handle_exception("driveContinuous.startAtTime", ex);
            *playingFlag = NO;
            self.tapticStarted = NO;
            return;
        }
        if (!started || err) {
            *playingFlag = NO;
            return;
        }
        *playingFlag = YES;
    }
    CHHapticDynamicParameter *pInt = [[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl
                                                                                     value:intensity
                                                                              relativeTime:0.0];
    CHHapticDynamicParameter *pShp = [[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticSharpnessControl
                                                                                     value:sharpness
                                                                              relativeTime:0.0];
    BOOL sent = NO;
    @try {
        sent = [player sendParameters:@[pInt, pShp] atTime:CHHapticTimeImmediate error:&err];
    } @catch (NSException *ex) {
        mc_haptics_handle_exception("driveContinuous.sendParameters", ex);
        *playingFlag = NO;
        self.tapticStarted = NO;
        return;
    }
    if (!sent || err) {
        *playingFlag = NO;
    }
}

- (void)fireTransientOnEngine:(CHHapticEngine *)eng intensity:(float)intensity sharpness:(float)sharpness {
    if (!eng || intensity < 0.08f || self.inBackground || !mc_haptics_lf_is_engine_running(&g_hc_lf_audio)) return;
    CHHapticEventParameter *pInt = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:mc_clamp01(intensity)];
    CHHapticEventParameter *pShp = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:mc_clamp01(sharpness)];
    CHHapticEvent *ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticTransient
                                                       parameters:@[pInt, pShp]
                                                     relativeTime:0.0];
    NSError *err = nil;
    CHHapticPattern *pat = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:&err];
    if (pat && !err) {
        @try {
            id<CHHapticPatternPlayer> p = [eng createPlayerWithPattern:pat error:&err];
            if (p && !err) {
                [p startAtTime:CHHapticTimeImmediate error:nil];
            }
        } @catch (NSException *ex) {
            mc_haptics_handle_exception("fireTransientOnEngine", ex);
            self.tapticStarted = NO;
            self.tapticPlaying = NO;
        }
    }
}

- (void)stopAllOutputsLocked {
    if (self.leftPlayerPlaying) {
        @try { [self.leftPlayer stopAtTime:CHHapticTimeImmediate error:nil]; } @catch (NSException *ex) { mc_haptics_handle_exception("stopAll.leftPlayer", ex); }
    }
    if (self.rightPlayerPlaying) {
        @try { [self.rightPlayer stopAtTime:CHHapticTimeImmediate error:nil]; } @catch (NSException *ex) { mc_haptics_handle_exception("stopAll.rightPlayer", ex); }
    }
    if (self.tapticPlaying) {
        @try { [self.tapticPlayer stopAtTime:CHHapticTimeImmediate error:nil]; } @catch (NSException *ex) { mc_haptics_handle_exception("stopAll.tapticPlayer", ex); }
    }
    self.leftPlayerPlaying = NO;
    self.rightPlayerPlaying = NO;
    self.tapticPlaying = NO;
    if (self.ns2Active) {
        MCShimNS2SendRumbleFn ns2Send = (MCShimNS2SendRumbleFn)dlsym(RTLD_DEFAULT, "ShimNS2SendRumble");
        if (ns2Send) ns2Send(0.0f, 0.0f);
        self.ns2Active = NO;
    }
}

- (void)ensureCoalesceTimerRunningLocked {
    if (self.timerRunning) return;
    if (!self.coalesceTimer) {
        dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.hapticQueue);
        dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 0), 50ULL * NSEC_PER_MSEC, 5ULL * NSEC_PER_MSEC);
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(t, ^{
            [weakSelf flushCoalescedTick];
        });
        self.coalesceTimer = t;
    }
    atomic_store_explicit(&g_hc_lf_audio.worker_armed, 1, memory_order_release);
    self.timerRunning = YES;
    dispatch_resume(self.coalesceTimer);
}

- (void)flushCoalescedTick {
    uint64_t nowMs = mc_now_ms();
    MCHapticsRouteMode mode;
    float scale;
    float outL = 0.0f, outR = 0.0f;
    float prevL = 0.0f, prevR = 0.0f;
    BOOL shouldSuspend = NO;

    pthread_mutex_lock(&_lock);
    mode = _mode;
    scale = _strengthScale;
    BOOL testOverride = (_testOverrideUntilMs != 0 && nowMs <= _testOverrideUntilMs);
    if ((mode == MCHapticsRouteModeOff && !testOverride) ||
        self.inBackground ||
        !mc_haptics_lf_is_engine_running(&g_hc_lf_audio)) {
        _peakHoldLarge = 0.0f;
        _peakHoldSmall = 0.0f;
        _lastSentLarge = 0.0f;
        _lastSentSmall = 0.0f;
        _audioLowPeak = 0.0f;
        _audioHighPeak = 0.0f;
        shouldSuspend = YES;
        pthread_mutex_unlock(&_lock);
        if (self.leftPlayerPlaying || self.rightPlayerPlaying || self.tapticPlaying || self.ns2Active) {
            [self stopAllOutputsLocked];
        }
        atomic_store_explicit(&g_hc_lf_audio.worker_armed, 0, memory_order_release);
        if (self.coalesceTimer && self.timerRunning) {
            dispatch_suspend(self.coalesceTimer);
            self.timerRunning = NO;
        }
        return;
    }

    // Drain lock-free audio peaks written by pure-C audio callback thread
    float lfLow = 0.0f, lfHigh = 0.0f;
    mc_haptics_lf_consume_peaks(&g_hc_lf_audio, nowMs, &lfLow, &lfHigh);
    if (lfLow > _audioLowPeak) { _audioLowPeak = lfLow; _audioLowMs = nowMs; }
    if (lfHigh > _audioHighPeak) { _audioHighPeak = lfHigh; _audioHighMs = nowMs; }

    // Expire stale audio peaks cleanly (short crisp envelopes ~75ms)
    if (nowMs > _audioLowMs + 75ULL) _audioLowPeak = 0.0f;
    if (nowMs > _audioHighMs + 65ULL) _audioHighPeak = 0.0f;

    float curNativeL = _nativeLarge;
    float curNativeS = _nativeSmall;

    if (testOverride) {
        outL = _testLarge;
        outR = _testSmall;
        if (scale < 0.75f) scale = 0.75f;
    } else if (mode == MCHapticsRouteModeNative) {
        outL = fmaxf(curNativeL, _peakHoldLarge);
        outR = fmaxf(curNativeS, _peakHoldSmall);
    } else if (mode == MCHapticsRouteModeAudio) {
        outL = _audioLowPeak;
        outR = _audioHighPeak;
    } else { // MCHapticsRouteModeAuto
        float natL = fmaxf(curNativeL, _peakHoldLarge);
        float natS = fmaxf(curNativeS, _peakHoldSmall);
        BOOL nativeLIdle = (natL <= 0.02f) && (nowMs > _nativeLastUpdateMs + 120ULL);
        outL = nativeLIdle ? _audioLowPeak : fmaxf(natL, _audioLowPeak * 0.55f);
        outR = fmaxf(natS, _audioHighPeak);
    }

    _peakHoldLarge = 0.0f;
    _peakHoldSmall = 0.0f;

    prevL = _lastSentLarge;
    prevR = _lastSentSmall;
    _lastSentLarge = outL;
    _lastSentSmall = outR;

    if (outL > 0.01f || outR > 0.01f) {
        _lastNonZeroMs = nowMs;
    } else if (nowMs > _lastNonZeroMs + 140ULL) {
        shouldSuspend = YES;
    }
    pthread_mutex_unlock(&_lock);

    BOOL alps = (self.topologyKind == MCHapticsTopologyJoyConDual);
    float mappedL = mc_map_intensity(outL, alps, scale);
    float mappedR = mc_map_intensity(outR, alps, scale);
    float deltaL = outL - prevL;
    float deltaR = outR - prevR;

    const float sharpL = alps ? 0.20f : 0.15f;
    const float sharpR = alps ? 0.72f : 0.75f;
    const NSTimeInterval burstDur = testOverride ? 0.26 : 0.095;

    if (self.topologyKind == MCHapticsTopologyJoyConDual || self.topologyKind == MCHapticsTopologyDualHandles) {
        BOOL okL = YES, okR = YES;
        if (mappedL > 0.01f) {
            okL = [self fireBurstOnExternalEngine:self.leftEngine
                                      startedFlag:&_leftEngineStarted
                                         locality:self.leftLocality
                                          isRight:NO
                                        intensity:mappedL
                                        sharpness:sharpL
                                         duration:burstDur
                                            nowMs:nowMs
                                      lastBurstMs:&_leftBurstMs
                                        sharpEdge:(deltaL > 0.28f || testOverride)];
        }
        if (mappedR > 0.01f) {
            okR = [self fireBurstOnExternalEngine:self.rightEngine
                                      startedFlag:&_rightEngineStarted
                                         locality:self.rightLocality
                                          isRight:YES
                                        intensity:mappedR
                                        sharpness:sharpR
                                         duration:burstDur
                                            nowMs:nowMs
                                      lastBurstMs:&_rightBurstMs
                                        sharpEdge:(deltaR > 0.28f || testOverride)];
        }
        if ((!okL || !okR) && !_localityFallbackAttempted) {
            [self fallbackExternalLocalityLockedWithReason:@"dual_locality_error"];
            if (self.leftEngine) {
                float mix = fmaxf(mappedL, mappedR);
                float shp = (mappedR > mappedL * 1.15f) ? sharpR : sharpL;
                [self fireBurstOnExternalEngine:self.leftEngine
                                    startedFlag:&_leftEngineStarted
                                       locality:self.leftLocality
                                        isRight:NO
                                      intensity:mix
                                      sharpness:shp
                                       duration:burstDur
                                          nowMs:nowMs
                                    lastBurstMs:&_leftBurstMs
                                      sharpEdge:YES];
            }
        }
    } else if (self.topologyKind == MCHapticsTopologyExternalSingle) {
        float mix = fmaxf(mappedL, mappedR);
        float shp = (mappedR > mappedL * 1.15f) ? sharpR : sharpL;
        if (mix > 0.01f) {
            [self fireBurstOnExternalEngine:self.leftEngine
                                startedFlag:&_leftEngineStarted
                                   locality:self.leftLocality
                                    isRight:NO
                                  intensity:mix
                                  sharpness:shp
                                   duration:burstDur
                                      nowMs:nowMs
                                lastBurstMs:&_leftBurstMs
                                  sharpEdge:(deltaL > 0.28f || deltaR > 0.28f || testOverride)];
        }
    } else if (self.topologyKind == MCHapticsTopologyNS2BLE) {
        MCShimNS2SendRumbleFn ns2Send = (MCShimNS2SendRumbleFn)dlsym(RTLD_DEFAULT, "ShimNS2SendRumble");
        if (ns2Send) {
            ns2Send(mappedL, mappedR);
            self.ns2Active = (mappedL > 0.01f || mappedR > 0.01f);
        }
    } else if (self.topologyKind == MCHapticsTopologyTapticOnly) {
        if ([self ensureTapticReadyLocked]) {
            float mix = fmaxf(mappedL, mappedR * 0.85f);
            float shp = (mappedL >= mappedR) ? 0.22f : 0.75f;
            [self driveContinuousPlayer:self.tapticPlayer playingFlag:&_tapticPlaying intensity:mix sharpness:shp];
            if ((deltaL > 0.28f || deltaR > 0.28f) && mix > 0.25f) {
                [self fireTransientOnEngine:self.tapticEngine intensity:fminf(1.0f, mix * 1.1f) sharpness:shp];
            }
        }
    }

    if (shouldSuspend && self.coalesceTimer && self.timerRunning) {
        atomic_store_explicit(&g_hc_lf_audio.worker_armed, 0, memory_order_release);
        atomic_thread_fence(memory_order_seq_cst);
        if (atomic_load_explicit(&g_hc_lf_audio.low_q16, memory_order_acquire) == 0 &&
            atomic_load_explicit(&g_hc_lf_audio.high_q16, memory_order_acquire) == 0) {
            dispatch_suspend(self.coalesceTimer);
            self.timerRunning = NO;
        } else {
            atomic_store_explicit(&g_hc_lf_audio.worker_armed, 1, memory_order_release);
        }
    }
    mc_maybe_log_haptics_perf(nowMs);
}

#pragma mark - Input Submissions

- (void)submitNativeLarge:(float)large small:(float)small {
    if (atomic_load_explicit(&g_hc_lf_audio.in_background, memory_order_relaxed) ||
        !mc_haptics_lf_is_engine_running(&g_hc_lf_audio)) {
        return;
    }
    float l = mc_clamp01(large);
    float s = mc_clamp01(small);
    uint64_t nowMs = mc_now_ms();
    BOOL sharpEdge = NO;
    BOOL needWake = NO;

    pthread_mutex_lock(&_lock);
    if (_mode == MCHapticsRouteModeOff || _mode == MCHapticsRouteModeAudio || self.inBackground) {
        pthread_mutex_unlock(&_lock);
        return;
    }
    if ((l - _lastSentLarge) > 0.28f || (s - _lastSentSmall) > 0.28f) {
        sharpEdge = YES;
    }
    _nativeLarge = l;
    _nativeSmall = s;
    _nativeLastUpdateMs = nowMs;
    if (l > _peakHoldLarge) _peakHoldLarge = l;
    if (s > _peakHoldSmall) _peakHoldSmall = s;
    if (l > 0.01f || s > 0.01f || _lastSentLarge > 0.01f || _lastSentSmall > 0.01f) {
        needWake = YES;
    }
    pthread_mutex_unlock(&_lock);

    if (needWake || sharpEdge) {
        dispatch_async(_hapticQueue, ^{
            if (sharpEdge) {
                [self flushCoalescedTick];
            } else {
                [self ensureCoalesceTimerRunningLocked];
            }
        });
    }
}

- (void)submitNativeU8Large:(uint8_t)large small:(uint8_t)small {
    [self submitNativeLarge:(float)large / 255.0f small:(float)small / 255.0f];
}

- (void)submitAudioImpulseLow:(float)low high:(float)high {
    uint64_t nowMs = mc_now_ms();
    if (mc_haptics_lf_publish_impulse(&g_hc_lf_audio, low, high, nowMs)) {
        mc_haptics_wake_worker();
    }
}

- (void)submitAudioPCMFloat:(const float *)pcm frames:(int)frames channels:(int)channels sampleRate:(int)sampleRate {
    (void)sampleRate;
    if (mc_haptics_lf_submit_pcm_f32(&g_hc_lf_audio, pcm, frames, channels, mc_now_ms())) {
        mc_haptics_wake_worker();
    }
}

- (void)submitAudioPCMS16:(const int16_t *)pcm frames:(int)frames channels:(int)channels sampleRate:(int)sampleRate {
    (void)sampleRate;
    if (mc_haptics_lf_submit_pcm_s16(&g_hc_lf_audio, pcm, frames, channels, mc_now_ms())) {
        mc_haptics_wake_worker();
    }
}

#pragma mark - Stereo Test & Lifecycle

- (void)playTestMotorLarge:(float)large small:(float)small clearOverride:(BOOL)clearOverride {
    float l = mc_clamp01(large);
    float s = mc_clamp01(small);
    uint64_t nowMs = mc_now_ms();
    pthread_mutex_lock(&_lock);
    if (clearOverride) {
        _testOverrideUntilMs = 0;
        _testLarge = 0.0f;
        _testSmall = 0.0f;
    } else {
        _testOverrideUntilMs = nowMs + 300ULL;
        _testLarge = l;
        _testSmall = s;
    }
    pthread_mutex_unlock(&_lock);
    dispatch_async(_hapticQueue, ^{
        [self flushCoalescedTick];
    });
}

- (void)playLeftMotorTestPulse {
    dispatch_async(_hapticQueue, ^{
        [self refreshTopologyLocked];
    });
    [self playTestMotorLarge:0.92f small:0.0f clearOverride:NO];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(280 * NSEC_PER_MSEC)), dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        [self playTestMotorLarge:0.0f small:0.0f clearOverride:YES];
    });
}

- (void)playRightMotorTestPulse {
    dispatch_async(_hapticQueue, ^{
        [self refreshTopologyLocked];
    });
    [self playTestMotorLarge:0.0f small:0.92f clearOverride:NO];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(260 * NSEC_PER_MSEC)), dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        [self playTestMotorLarge:0.0f small:0.0f clearOverride:YES];
    });
}

- (void)playDualVisceralTestPulse {
    dispatch_async(_hapticQueue, ^{
        [self refreshTopologyLocked];
    });
    [self playTestMotorLarge:1.0f small:0.95f clearOverride:NO];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(340 * NSEC_PER_MSEC)), dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        [self playTestMotorLarge:0.0f small:0.0f clearOverride:YES];
    });
}

- (void)playStereoTestSequence {
    dispatch_async(_hapticQueue, ^{
        [self refreshTopologyLocked];
    });
    // 1) T=0.0s: Left low-frequency thump
    [self playTestMotorLarge:0.92f small:0.0f clearOverride:NO];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(260 * NSEC_PER_MSEC)), dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        [self playTestMotorLarge:0.0f small:0.0f clearOverride:NO];
    });
    // 2) T=0.38s: Right high-frequency crisp pulse
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(380 * NSEC_PER_MSEC)), dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        [self playTestMotorLarge:0.0f small:0.92f clearOverride:NO];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(640 * NSEC_PER_MSEC)), dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        [self playTestMotorLarge:0.0f small:0.0f clearOverride:NO];
    });
    // 3) T=0.76s: Dual-motor visceral punch
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(760 * NSEC_PER_MSEC)), dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        [self playTestMotorLarge:1.0f small:0.95f clearOverride:NO];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1080 * NSEC_PER_MSEC)), dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        [self playTestMotorLarge:0.0f small:0.0f clearOverride:YES];
    });
}

- (void)pauseForBackground {
    mc_haptics_lf_set_engine_running(&g_hc_lf_audio, false);
    atomic_store_explicit(&g_hc_lf_audio.app_active, false, memory_order_release);
    atomic_store_explicit(&g_hc_lf_audio.in_background, 1, memory_order_release);
    dispatch_async(_hapticQueue, ^{
        self.inBackground = YES;
        [self stopAllOutputsLocked];
        @try { [self.leftEngine stopWithCompletionHandler:nil]; } @catch (NSException *ex) { mc_haptics_handle_exception("pause.leftEngine.stop", ex); }
        @try { [self.rightEngine stopWithCompletionHandler:nil]; } @catch (NSException *ex) { mc_haptics_handle_exception("pause.rightEngine.stop", ex); }
        @try { [self.tapticEngine stopWithCompletionHandler:nil]; } @catch (NSException *ex) { mc_haptics_handle_exception("pause.tapticEngine.stop", ex); }
        mc_clear_burst_pool(self.leftBurstPool);
        mc_clear_burst_pool(self.rightBurstPool);
        self.leftEngineStarted = NO;
        self.rightEngineStarted = NO;
        self.tapticStarted = NO;
        self.tapticPlaying = NO;
    });
}

- (void)resumeForForeground {
    if (!NSThread.isMainThread) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf resumeForForeground];
        });
        return;
    }
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        mc_haptics_lf_set_engine_running(&g_hc_lf_audio, false);
        atomic_store_explicit(&g_hc_lf_audio.app_active, false, memory_order_release);
        return;
    }
    atomic_store_explicit(&g_hc_lf_audio.app_active, true, memory_order_release);
    atomic_store_explicit(&g_hc_lf_audio.in_background, 0, memory_order_release);
    dispatch_async(_hapticQueue, ^{
        self.inBackground = NO;
        [self refreshTopologyLocked];
        [self startActiveEnginesLocked];
    });
}

@end

void machbox_haptics_submit_native_f32(float large, float small) {
    [[MCControllerHaptics shared] submitNativeLarge:large small:small];
}

void machbox_haptics_submit_audio_impulse(float low, float high) {
    uint64_t nowMs = mc_now_ms();
    if (mc_haptics_lf_publish_impulse(&g_hc_lf_audio, low, high, nowMs)) {
        mc_haptics_wake_worker();
    }
}

void machbox_haptics_submit_audio_pcm_f32(const float *pcm, int frames, int channels, int sample_rate) {
    (void)sample_rate;
    /* Off/Native mode (or background / stopped engine) must cost zero: do not even take timestamps
       or touch the diagnostic counters. The core keeps the same guard for direct callers. */
    if (!atomic_load_explicit(&g_hc_lf_audio.audio_enabled, memory_order_relaxed) ||
        atomic_load_explicit(&g_hc_lf_audio.in_background, memory_order_relaxed) ||
        !mc_haptics_lf_is_engine_running(&g_hc_lf_audio)) {
        return;
    }
    const int perf = mc_haptics_perf_enabled();
    uint64_t t0 = perf ? mc_now_ns() : 0;
    if (mc_haptics_lf_submit_pcm_f32(&g_hc_lf_audio, pcm, frames, channels, mc_now_ms())) {
        mc_haptics_wake_worker();
    }
    if (perf) {
        uint64_t dt = mc_now_ns() - t0;
        atomic_fetch_add_explicit(&g_hp_pcm_calls, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_hp_pcm_dwell_ns, dt, memory_order_relaxed);
        mc_atomic_max_u64(&g_hp_pcm_dwell_max_ns, dt);
    }
    if (perf) mc_maybe_log_haptics_perf(mc_now_ms());
}

void machbox_haptics_submit_audio_pcm_s16(const int16_t *pcm, int frames, int channels, int sample_rate) {
    (void)sample_rate;
    if (!atomic_load_explicit(&g_hc_lf_audio.audio_enabled, memory_order_relaxed) ||
        atomic_load_explicit(&g_hc_lf_audio.in_background, memory_order_relaxed) ||
        !mc_haptics_lf_is_engine_running(&g_hc_lf_audio)) {
        return;
    }
    const int perf = mc_haptics_perf_enabled();
    uint64_t t0 = perf ? mc_now_ns() : 0;
    if (mc_haptics_lf_submit_pcm_s16(&g_hc_lf_audio, pcm, frames, channels, mc_now_ms())) {
        mc_haptics_wake_worker();
    }
    if (perf) {
        uint64_t dt = mc_now_ns() - t0;
        atomic_fetch_add_explicit(&g_hp_pcm_calls, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_hp_pcm_dwell_ns, dt, memory_order_relaxed);
        mc_atomic_max_u64(&g_hp_pcm_dwell_max_ns, dt);
    }
    if (perf) mc_maybe_log_haptics_perf(mc_now_ms());
}

bool machbox_haptics_has_external(void) {
    return [[MCControllerHaptics shared] hasExternalHaptics] ? true : false;
}
