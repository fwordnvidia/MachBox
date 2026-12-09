// AudioUnit macOS output unit shim on iOS:
// Maps HALOutput / DefaultOutput / SystemOutput to iOS RemoteIO with an adaptive
// multichannel & Personalized Spatial Audio pipeline:
//   - Virtual 7.1 (or Stereo when Off) reporting synced with CoreAudio.m
//   - Zero-alloc Surround Silence Hysteresis Detector (catches 8ch stereo-only games)
//   - AirPods / Headphones: native AUSpatialMixer AmbienceBed + iOS 18+ Personalized HRTF & Head Tracking
//   - HDMI / USB-C Multichannel: zero-latency 5.1 / 7.1 LPCM passthrough via RouteChange hot-swap
//   - Anti-HFP protection: locks Playback category (A2DP) and rejects microphone EnableIO on RemoteIO
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <dlfcn.h>
#import <pthread.h>
#import <stdatomic.h>
#import <stddef.h>
#import <time.h>

#import "AudioPipelineCore.h"
#import "HapticsCore.h"

#define EXPORT __attribute__((visibility("default")))

static inline uint64_t ShimAudioMonotonicMs(void) {
    struct timespec ts = {0};
    clock_gettime(CLOCK_UPTIME_RAW, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static ShimAudioTransientGate gTransientGate = { .baselineRms = 0.015f };
static _Atomic uint64_t gLastActionButtonMs = 0;
static _Atomic int gTransientPending = 0;
static _Atomic uint32_t gTransientIntensityBits = 0;
static _Atomic uint32_t gTransientSharpnessBits = 0;

static void *RealAT(const char *name) {
    static void *h = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        h = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_LAZY);
    });
    return h ? dlsym(h, name) : NULL;
}

typedef AudioComponent (*ATFindNextFn)(AudioComponent, const AudioComponentDescription *);
typedef OSStatus (*ATComponentInstanceNewFn)(AudioComponent, AudioComponentInstance *);
typedef OSStatus (*ATComponentInstanceDisposeFn)(AudioComponentInstance);
typedef OSStatus (*ATComponentGetDescFn)(AudioComponent, AudioComponentDescription *);
typedef OSStatus (*ATUnitGetPropInfoFn)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, UInt32 *, Boolean *);
typedef OSStatus (*ATUnitGetPropFn)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, void *, UInt32 *);
typedef OSStatus (*ATUnitSetPropFn)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32);
typedef OSStatus (*ATUnitInitFn)(AudioUnit);
typedef OSStatus (*ATUnitUninitFn)(AudioUnit);
typedef OSStatus (*ATUnitRenderFn)(AudioUnit, AudioUnitRenderActionFlags *, const AudioTimeStamp *, UInt32, UInt32, AudioBufferList *);
typedef OSStatus (*ATOutputStartFn)(AudioUnit);
typedef OSStatus (*ATOutputStopFn)(AudioUnit);

typedef struct ShimOutputUnitCtx {
    AudioUnit unit;
    pthread_mutex_t graphLock;

    BOOL gameHasFormat;
    AudioStreamBasicDescription gameASBD;
    AudioChannelLayoutTag gameLayoutTag;

    BOOL hasGameCallback;
    AURenderCallbackStruct gameCallback;

    BOOL initialized;
    BOOL started;
    uint32_t hwOutChannels;
    double hwSampleRate;
    _Atomic int reconfigurePending;
    int restartRetryCount;

    ShimSurroundDetector detector;
    ShimAudioChannelMeter meter;
    uint64_t lastMeterLogMs;
    float lastChannelDbfs[SHIM_AUDIO_MAX_CHANNELS];
    uint8_t lastActiveMask;
    _Atomic int lastAction;
    _Atomic int lastGameChannels;
    _Atomic int lastTrueMulti;
    _Atomic int lastPersonalizedHRTF;

    _Atomic uint64_t totalCallbacks;
    _Atomic uint64_t renderErrCount;
    _Atomic uint64_t nanInfSamples;
    _Atomic uint64_t clipSamples;
    _Atomic uint64_t silenceCallbacks;
    _Atomic uint64_t underrunGaps;
    _Atomic uint32_t maxAbsPeakBits;
    _Atomic uint64_t lastCallbackMs;

    AudioUnit spatialMixerMulti;
    uint32_t spatialMixerMultiChannels;
    double spatialMixerMultiSR;
    AudioUnit spatialMixerStereo;
    double spatialMixerStereoSR;
    uint32_t spatialSilentStreak;
    BOOL spatialBypassed;

    AudioBufferList *gameScratchABL;
    uint8_t *gameScratchRaw;
    float *canonPlanes[SHIM_AUDIO_MAX_CHANNELS];
    float *stereoOutPlanes[2];
    uint32_t currentSliceFrames;

    struct ShimOutputUnitCtx *next;
} ShimOutputUnitCtx;

static pthread_mutex_t gGlobalLock = PTHREAD_MUTEX_INITIALIZER;
static ShimOutputUnitCtx *gCtxList = NULL;
static AudioComponent gLastMappedRemoteIOComp = NULL;

static _Atomic int gAudioSessionActive = 0;
static _Atomic int gSpatialMode = SHIM_SPATIAL_AUTO;
static _Atomic int gHeadTracking = 0;
static _Atomic int gRouteKind = SHIM_ROUTE_BUILT_IN;
static _Atomic uint32_t gHwMaxChannels = 2u;
static _Atomic uint32_t gHwOutChannels = 2u;
static _Atomic int gSpatialCapable = 0;
static double gSampleRate = 48000.0;
static double gBufferDuration = 512.0 / 48000.0;
static char gPortName[128] = "Built-In Speaker";
static char gPortType[128] = "Speaker";

static void ShimScheduleReconfigureCtx(ShimOutputUnitCtx *ctx);
static void ShimReconfigureAllActiveUnits(void);
static void ShimReconfigureAllActiveUnitsEx(BOOL restartIfStopped);
static void ShimEnsureStartedUnitsRunning(void);
static void ShimUpdateLiveMixerSettings(ShimOutputUnitCtx *ctx);

static void ShimReadPrefsIntoGlobals(void) {
    NSString *modeStr = nil;
    const char *env = getenv("SHIM_SPATIAL_AUDIO_MODE");
    if (env && env[0]) {
        modeStr = [[NSString stringWithUTF8String:env] lowercaseString];
    } else {
        NSString *udMode = [NSUserDefaults.standardUserDefaults stringForKey:@"MCSpatialAudioMode"];
        NSString *relCh = [[NSBundle.mainBundle.infoDictionary[@"MCReleaseChannel"] ?: @"beta" description] lowercaseString];
        NSString *defMode = [relCh isEqualToString:@"stable"] ? @"off" : @"auto";
        modeStr = udMode ? [udMode lowercaseString] : defMode;
    }
    ShimSpatialMode m = SHIM_SPATIAL_AUTO;
    if ([modeStr isEqualToString:@"off"] || [modeStr isEqualToString:@"0"] || [modeStr isEqualToString:@"false"]) {
        m = SHIM_SPATIAL_OFF;
    } else if ([modeStr isEqualToString:@"native"] || [modeStr isEqualToString:@"native_only"]) {
        m = SHIM_SPATIAL_NATIVE;
    }
    atomic_store(&gSpatialMode, (int)m);

    BOOL ht = NO;
    const char *htEnv = getenv("SHIM_HEAD_TRACKING");
    if (htEnv && htEnv[0]) {
        NSString *hs = [[NSString stringWithUTF8String:htEnv] lowercaseString];
        ht = ([hs isEqualToString:@"1"] || [hs isEqualToString:@"true"] || [hs isEqualToString:@"on"]);
    } else {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        if ([ud objectForKey:@"MCHeadTrackingEnabled"] != nil) {
            ht = [ud boolForKey:@"MCHeadTrackingEnabled"];
        }
    }
    atomic_store(&gHeadTracking, ht ? 1 : 0);
}

static ShimAudioRouteKind ShimClassifyPort(AVAudioSessionPortDescription *port, uint32_t maxCh) {
    if (!port) return SHIM_ROUTE_BUILT_IN;
    NSString *pt = port.portType;
    if ([pt isEqualToString:AVAudioSessionPortHDMI] ||
        [pt isEqualToString:AVAudioSessionPortUSBAudio] ||
        [pt isEqualToString:AVAudioSessionPortDisplayPort] ||
        [pt isEqualToString:AVAudioSessionPortThunderbolt] ||
        [pt isEqualToString:AVAudioSessionPortLineOut]) {
        return (maxCh >= 6u) ? SHIM_ROUTE_EXT_MULTICHANNEL : SHIM_ROUTE_EXT_STEREO;
    }
    if ([pt isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
        [pt isEqualToString:AVAudioSessionPortHeadphones] ||
        [pt isEqualToString:AVAudioSessionPortBluetoothLE]) {
        return SHIM_ROUTE_HEADPHONES;
    }
    return SHIM_ROUTE_BUILT_IN;
}

static void ShimInspectCurrentRouteOnly(void) {
    AVAudioSession *s = AVAudioSession.sharedInstance;
    AVAudioSessionPortDescription *outPort = s.currentRoute.outputs.firstObject;
    NSInteger maxChNS = s.maximumOutputNumberOfChannels;
    uint32_t maxCh = (maxChNS >= 2) ? (uint32_t)maxChNS : 2u;
    if (maxCh > SHIM_AUDIO_MAX_CHANNELS) maxCh = SHIM_AUDIO_MAX_CHANNELS;

    ShimAudioRouteKind rk = ShimClassifyPort(outPort, maxCh);
    atomic_store(&gHwMaxChannels, maxCh);
    atomic_store(&gRouteKind, (int)rk);

    BOOL cap = NO;
    if (outPort && [outPort respondsToSelector:@selector(isSpatialAudioEnabled)]) {
        cap = outPort.isSpatialAudioEnabled;
    }
    atomic_store(&gSpatialCapable, cap ? 1 : 0);

    NSInteger curOut = s.outputNumberOfChannels;
    if (curOut >= 2) {
        atomic_store(&gHwOutChannels, (uint32_t)curOut);
    } else {
        atomic_store(&gHwOutChannels, 2u);
    }

    double sr = s.sampleRate;
    double dur = s.IOBufferDuration;
    pthread_mutex_lock(&gGlobalLock);
    if (sr > 0.0) gSampleRate = sr;
    if (dur > 0.0) gBufferDuration = dur;
    strlcpy(gPortName, outPort.portName.UTF8String ?: "Audio Output", sizeof(gPortName));
    strlcpy(gPortType, outPort.portType.UTF8String ?: "Speaker", sizeof(gPortType));
    pthread_mutex_unlock(&gGlobalLock);
}

static uint32_t ShimComputeDesiredHwChannelsLocked(ShimOutputUnitCtx *ctx) {
    ShimSpatialMode mode = (ShimSpatialMode)atomic_load(&gSpatialMode);
    ShimAudioRouteKind rk = (ShimAudioRouteKind)atomic_load(&gRouteKind);
    uint32_t maxHw = atomic_load(&gHwMaxChannels);

    if (mode == SHIM_SPATIAL_OFF || rk != SHIM_ROUTE_EXT_MULTICHANNEL || maxHw < 6u) {
        return 2u;
    }
    uint32_t gCh = ctx ? ctx->gameASBD.mChannelsPerFrame : 8u;
    int isMulti = ctx ? atomic_load(&ctx->lastTrueMulti) : 0;
    if (ctx && ctx->started && (!isMulti || gCh < 6u)) {
        return 2u;
    }
    if (gCh >= 8u && maxHw >= 8u) return 8u;
    if (gCh >= 6u) return 6u;
    return 2u;
}

static BOOL ShimHasAnyStartedUnit(void) {
    BOOL any = NO;
    pthread_mutex_lock(&gGlobalLock);
    for (ShimOutputUnitCtx *cur = gCtxList; cur; cur = cur->next) {
        if (cur->unit && cur->started) {
            any = YES;
            break;
        }
    }
    pthread_mutex_unlock(&gGlobalLock);
    return any;
}

static void ShimInstallObserversOnce(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        __weak NSNotificationCenter *weakNC = nc;
        [nc addObserverForName:AVAudioSessionRouteChangeNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
            (void)note;
            if (atomic_load(&gAudioSessionActive) || ShimHasAnyStartedUnit()) {
                NSError *err = nil;
                if ([AVAudioSession.sharedInstance setActive:YES error:&err]) {
                    atomic_store(&gAudioSessionActive, 1);
                }
                ShimInspectCurrentRouteOnly();
                ShimReconfigureAllActiveUnitsEx(YES);
            } else {
                ShimInspectCurrentRouteOnly();
            }
            [weakNC postNotificationName:@"SHIMAudioTelemetryDidChangeNotification" object:nil];
        }];
        [nc addObserverForName:AVAudioSessionSpatialPlaybackCapabilitiesChangedNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
            (void)note;
            ShimInspectCurrentRouteOnly();
            ShimReconfigureAllActiveUnitsEx(YES);
            [weakNC postNotificationName:@"SHIMAudioTelemetryDidChangeNotification" object:nil];
        }];
        [nc addObserverForName:AVAudioSessionInterruptionNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
            NSUInteger type = [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
            if (type == AVAudioSessionInterruptionTypeEnded && (atomic_load(&gAudioSessionActive) || ShimHasAnyStartedUnit())) {
                NSError *err = nil;
                if ([AVAudioSession.sharedInstance setActive:YES error:&err]) {
                    atomic_store(&gAudioSessionActive, 1);
                }
                ShimInspectCurrentRouteOnly();
                ShimReconfigureAllActiveUnitsEx(YES);
            }
            [weakNC postNotificationName:@"SHIMAudioTelemetryDidChangeNotification" object:nil];
        }];
        [nc addObserverForName:AVAudioSessionMediaServicesWereResetNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
            (void)note;
            if (atomic_load(&gAudioSessionActive) || ShimHasAnyStartedUnit()) {
                NSError *err = nil;
                if ([AVAudioSession.sharedInstance setActive:YES error:&err]) {
                    atomic_store(&gAudioSessionActive, 1);
                }
                ShimInspectCurrentRouteOnly();
                ShimReconfigureAllActiveUnitsEx(YES);
            }
            [weakNC postNotificationName:@"SHIMAudioTelemetryDidChangeNotification" object:nil];
        }];
        [nc addObserverForName:@"UIApplicationDidBecomeActiveNotification"
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
            (void)note;
            ShimEnsureStartedUnitsRunning();
        }];
    });
}

static void ShimConfigureAudioSession(BOOL forceActivate, uint32_t desiredChannels) {
    ShimReadPrefsIntoGlobals();
    ShimInstallObserversOnce();

    if (!forceActivate && !atomic_load(&gAudioSessionActive)) {
        ShimInspectCurrentRouteOnly();
        return;
    }

    AVAudioSession *s = AVAudioSession.sharedInstance;
    NSError *err = nil;
    // Playback without AllowBluetooth (HFP) or MixWithOthers so iOS treats us as
    // foreground A2DP/spatial multichannel playback and never drops to 16 kHz phone audio.
    [s setCategory:AVAudioSessionCategoryPlayback withOptions:0 error:&err];
    if (err) NSLog(@"SHIM AVAudioSession setCategory error: %@", err);

    err = nil;
    [s setSupportsMultichannelContent:YES error:&err];

    err = nil;
    [s setPreferredSampleRate:48000.0 error:&err];

    err = nil;
    [s setPreferredIOBufferDuration:(512.0 / 48000.0) error:&err];

    err = nil;
    [s setActive:YES error:&err];
    if (err) {
        NSLog(@"SHIM AVAudioSession setActive error: %@", err);
    } else {
        atomic_store(&gAudioSessionActive, 1);
    }

    ShimInspectCurrentRouteOnly();

    uint32_t maxHw = atomic_load(&gHwMaxChannels);
    ShimAudioRouteKind rk = (ShimAudioRouteKind)atomic_load(&gRouteKind);
    ShimSpatialMode mode = (ShimSpatialMode)atomic_load(&gSpatialMode);
    NSInteger prefCh = 2;
    if (mode != SHIM_SPATIAL_OFF && rk == SHIM_ROUTE_EXT_MULTICHANNEL && maxHw >= 6u && desiredChannels >= 6u) {
        prefCh = (NSInteger)((desiredChannels <= maxHw) ? desiredChannels : maxHw);
    }
    err = nil;
    [s setPreferredOutputNumberOfChannels:prefCh error:&err];
    ShimInspectCurrentRouteOnly();
}

static void ShimFillASBD(AudioStreamBasicDescription *asbd, double sr, uint32_t channels, BOOL isFloat, BOOL nonInterleaved) {
    memset(asbd, 0, sizeof(*asbd));
    asbd->mSampleRate = (sr > 0.0) ? sr : 48000.0;
    asbd->mFormatID = kAudioFormatLinearPCM;
    asbd->mBitsPerChannel = 32;
    asbd->mFramesPerPacket = 1;
    asbd->mChannelsPerFrame = channels;
    if (isFloat) {
        asbd->mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    } else {
        asbd->mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
        asbd->mBitsPerChannel = 16;
    }
    UInt32 sampleBytes = asbd->mBitsPerChannel / 8u;
    if (nonInterleaved) {
        asbd->mFormatFlags |= kAudioFormatFlagIsNonInterleaved;
        asbd->mBytesPerFrame = sampleBytes;
    } else {
        asbd->mBytesPerFrame = sampleBytes * channels;
    }
    asbd->mBytesPerPacket = asbd->mBytesPerFrame;
}

static AudioChannelLayoutTag ShimLayoutTagForChannels(uint32_t ch) {
    if (ch >= 8u) return kAudioChannelLayoutTag_AudioUnit_7_1;
    if (ch >= 6u) return kAudioChannelLayoutTag_AudioUnit_5_1;
    if (ch == 2u) return kAudioChannelLayoutTag_Stereo;
    return kAudioChannelLayoutTag_Mono;
}

static void ShimCopyPlanesToABL(float *const *planes, uint32_t chCount, uint32_t numFrames, AudioBufferList *ioData) {
    if (!ioData) return;
    UInt32 outBufs = ioData->mNumberBuffers;
    if (outBufs == 1u && ioData->mBuffers[0].mNumberChannels > 1u) {
        // Interleaved fallback if host ever passes an interleaved ABL
        float *dst = (float *)ioData->mBuffers[0].mData;
        UInt32 dstCh = ioData->mBuffers[0].mNumberChannels;
        if (!dst) return;
        for (uint32_t i = 0u; i < numFrames; i++) {
            for (UInt32 c = 0u; c < dstCh; c++) {
                float v = (c < chCount && planes[c]) ? planes[c][i] : 0.0f;
                dst[(size_t)i * dstCh + c] = v;
            }
        }
        return;
    }
    for (UInt32 c = 0u; c < outBufs; c++) {
        void *dst = ioData->mBuffers[c].mData;
        if (!dst) continue;
        size_t bytes = (size_t)numFrames * sizeof(float);
        if (c < chCount && planes[c]) {
            memcpy(dst, planes[c], bytes);
        } else {
            memset(dst, 0, bytes);
        }
    }
}

static void ShimZeroABL(AudioBufferList *ioData, UInt32 numFrames) {
    if (!ioData) return;
    for (UInt32 i = 0u; i < ioData->mNumberBuffers; i++) {
        if (ioData->mBuffers[i].mData && ioData->mBuffers[i].mDataByteSize > 0u) {
            UInt32 bytes = ioData->mBuffers[i].mNumberChannels * numFrames * (UInt32)sizeof(float);
            if (bytes > ioData->mBuffers[i].mDataByteSize) bytes = ioData->mBuffers[i].mDataByteSize;
            memset(ioData->mBuffers[i].mData, 0, bytes);
        }
    }
}

static OSStatus ShimMixerInputCallback(void *inRefCon,
                                       AudioUnitRenderActionFlags *ioActionFlags,
                                       const AudioTimeStamp *inTimeStamp,
                                       UInt32 inBusNumber,
                                       UInt32 inNumberFrames,
                                       AudioBufferList *ioData) {
    (void)ioActionFlags;
    (void)inTimeStamp;
    (void)inBusNumber;
    ShimOutputUnitCtx *ctx = (ShimOutputUnitCtx *)inRefCon;
    if (!ctx || !ioData) return noErr;
    uint32_t avail = ctx->currentSliceFrames;
    uint32_t nCopy = (inNumberFrames < avail) ? inNumberFrames : avail;
    for (UInt32 c = 0u; c < ioData->mNumberBuffers; c++) {
        float *dst = (float *)ioData->mBuffers[c].mData;
        if (!dst) continue;
        if (c < SHIM_AUDIO_MAX_CHANNELS && ctx->canonPlanes[c] && nCopy > 0u) {
            memcpy(dst, ctx->canonPlanes[c], (size_t)nCopy * sizeof(float));
        }
        if (inNumberFrames > nCopy) {
            memset(dst + nCopy, 0, (size_t)(inNumberFrames - nCopy) * sizeof(float));
        }
    }
    return noErr;
}

static void ShimDisposeSpatialMixer(AudioUnit *pMixer) {
    if (!pMixer || !*pMixer) return;
    ATUnitUninitFn realUninit = (ATUnitUninitFn)RealAT("AudioUnitUninitialize");
    ATComponentInstanceDisposeFn realDispose = (ATComponentInstanceDisposeFn)RealAT("AudioComponentInstanceDispose");
    if (realUninit) realUninit(*pMixer);
    if (realDispose) realDispose(*pMixer);
    *pMixer = NULL;
}

static AudioUnit ShimCreateConfiguredSpatialMixer(ShimOutputUnitCtx *ctx, uint32_t inChannels, double sampleRate) {
    ATFindNextFn realFindNext = (ATFindNextFn)RealAT("AudioComponentFindNext");
    ATComponentInstanceNewFn realNew = (ATComponentInstanceNewFn)RealAT("AudioComponentInstanceNew");
    ATUnitSetPropFn realSetProp = (ATUnitSetPropFn)RealAT("AudioUnitSetProperty");
    ATUnitInitFn realInit = (ATUnitInitFn)RealAT("AudioUnitInitialize");
    if (!realFindNext || !realNew || !realSetProp || !realInit) return NULL;

    AudioComponentDescription desc = {
        .componentType = kAudioUnitType_Mixer,
        .componentSubType = kAudioUnitSubType_SpatialMixer,
        .componentManufacturer = kAudioUnitManufacturer_Apple,
        .componentFlags = 0,
        .componentFlagsMask = 0,
    };
    AudioComponent comp = realFindNext(NULL, &desc);
    if (!comp) return NULL;

    AudioUnit mixer = NULL;
    if (realNew(comp, &mixer) != noErr || !mixer) return NULL;

    UInt32 maxFrames = SHIM_AUDIO_MAX_FRAMES;
    realSetProp(mixer, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, sizeof(maxFrames));

    AudioStreamBasicDescription outASBD;
    ShimFillASBD(&outASBD, sampleRate, 2u, YES, YES);
    realSetProp(mixer, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &outASBD, sizeof(outASBD));

    AudioChannelLayout outLayout = {0};
    outLayout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;
    realSetProp(mixer, kAudioUnitProperty_AudioChannelLayout, kAudioUnitScope_Output, 0, &outLayout, sizeof(outLayout));

    AudioStreamBasicDescription inASBD;
    ShimFillASBD(&inASBD, sampleRate, inChannels, YES, YES);
    realSetProp(mixer, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &inASBD, sizeof(inASBD));

    AudioChannelLayout inLayout = {0};
    inLayout.mChannelLayoutTag = ShimLayoutTagForChannels(inChannels);
    realSetProp(mixer, kAudioUnitProperty_AudioChannelLayout, kAudioUnitScope_Input, 0, &inLayout, sizeof(inLayout));

    UInt32 srcMode = kSpatialMixerSourceMode_AmbienceBed;
    realSetProp(mixer, kAudioUnitProperty_SpatialMixerSourceMode, kAudioUnitScope_Input, 0, &srcMode, sizeof(srcMode));

    UInt32 algo = kSpatializationAlgorithm_UseOutputType;
    realSetProp(mixer, kAudioUnitProperty_SpatializationAlgorithm, kAudioUnitScope_Input, 0, &algo, sizeof(algo));

    AURenderCallbackStruct cb = { .inputProc = ShimMixerInputCallback, .inputProcRefCon = ctx };
    realSetProp(mixer, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof(cb));

    ShimAudioRouteKind rk = (ShimAudioRouteKind)atomic_load(&gRouteKind);
    UInt32 outType = (rk == SHIM_ROUTE_HEADPHONES) ? kSpatialMixerOutputType_Headphones : kSpatialMixerOutputType_BuiltInSpeakers;
    realSetProp(mixer, kAudioUnitProperty_SpatialMixerOutputType, kAudioUnitScope_Global, 0, &outType, sizeof(outType));

    if (@available(iOS 18.0, *)) {
        UInt32 persMode = kSpatialMixerPersonalizedHRTFMode_Auto;
        realSetProp(mixer, kAudioUnitProperty_SpatialMixerPersonalizedHRTFMode, kAudioUnitScope_Global, 0, &persMode, sizeof(persMode));
        UInt32 htEn = (atomic_load(&gHeadTracking) && rk == SHIM_ROUTE_HEADPHONES) ? 1u : 0u;
        realSetProp(mixer, kAudioUnitProperty_SpatialMixerEnableHeadTracking, kAudioUnitScope_Global, 0, &htEn, sizeof(htEn));
    }

    if (realInit(mixer) != noErr) {
        ATComponentInstanceDisposeFn realDispose = (ATComponentInstanceDisposeFn)RealAT("AudioComponentInstanceDispose");
        if (realDispose) realDispose(mixer);
        return NULL;
    }
    return mixer;
}

static void ShimUpdateLiveMixerSettingsLocked(ShimOutputUnitCtx *ctx) {
    if (!ctx) return;
    ATUnitSetPropFn realSetProp = (ATUnitSetPropFn)RealAT("AudioUnitSetProperty");
    ATUnitGetPropFn realGetProp = (ATUnitGetPropFn)RealAT("AudioUnitGetProperty");
    if (!realSetProp) return;

    ShimAudioRouteKind rk = (ShimAudioRouteKind)atomic_load(&gRouteKind);
    UInt32 outType = (rk == SHIM_ROUTE_HEADPHONES) ? kSpatialMixerOutputType_Headphones : kSpatialMixerOutputType_BuiltInSpeakers;
    UInt32 htEn = (atomic_load(&gHeadTracking) && rk == SHIM_ROUTE_HEADPHONES) ? 1u : 0u;

    AudioUnit mixers[2] = { ctx->spatialMixerMulti, ctx->spatialMixerStereo };
    UInt32 anyPers = 0;
    for (int i = 0; i < 2; i++) {
        AudioUnit m = mixers[i];
        if (!m) continue;
        realSetProp(m, kAudioUnitProperty_SpatialMixerOutputType, kAudioUnitScope_Global, 0, &outType, sizeof(outType));
        if (@available(iOS 18.0, *)) {
            realSetProp(m, kAudioUnitProperty_SpatialMixerPersonalizedHRTFMode, kAudioUnitScope_Global, 0, &(UInt32){kSpatialMixerPersonalizedHRTFMode_Auto}, sizeof(UInt32));
            realSetProp(m, kAudioUnitProperty_SpatialMixerEnableHeadTracking, kAudioUnitScope_Global, 0, &htEn, sizeof(htEn));
            if (realGetProp) {
                UInt32 pers = 0;
                UInt32 sz = sizeof(pers);
                if (realGetProp(m, kAudioUnitProperty_SpatialMixerAnyInputIsUsingPersonalizedHRTF, kAudioUnitScope_Global, 0, &pers, &sz) == noErr && pers) {
                    anyPers = 1;
                }
            }
        }
    }
    atomic_store(&ctx->lastPersonalizedHRTF, (int)anyPers);
}

static void ShimUpdateLiveMixerSettings(ShimOutputUnitCtx *ctx) {
    if (!ctx) return;
    pthread_mutex_lock(&ctx->graphLock);
    ShimUpdateLiveMixerSettingsLocked(ctx);
    pthread_mutex_unlock(&ctx->graphLock);
}

static void ShimEnsureSpatialMixersLocked(ShimOutputUnitCtx *ctx, double sr, uint32_t hwOutCh, uint32_t gameCh) {
    if (!ctx) return;
    ShimSpatialMode mode = (ShimSpatialMode)atomic_load(&gSpatialMode);
    if (hwOutCh != 2u || mode == SHIM_SPATIAL_OFF) {
        return;
    }
    uint32_t multiCh = (gameCh >= 8u) ? 8u : 6u;
    if (!ctx->spatialMixerMulti || ctx->spatialMixerMultiChannels != multiCh || fabs(ctx->spatialMixerMultiSR - sr) > 1.0) {
        ShimDisposeSpatialMixer(&ctx->spatialMixerMulti);
        if (gameCh >= 6u) {
            ctx->spatialMixerMulti = ShimCreateConfiguredSpatialMixer(ctx, multiCh, sr);
            ctx->spatialMixerMultiChannels = multiCh;
            ctx->spatialMixerMultiSR = sr;
            ctx->spatialSilentStreak = 0u;
            ctx->spatialBypassed = NO;
        }
    }
    if (!ctx->spatialMixerStereo || fabs(ctx->spatialMixerStereoSR - sr) > 1.0) {
        ShimDisposeSpatialMixer(&ctx->spatialMixerStereo);
        ctx->spatialMixerStereo = ShimCreateConfiguredSpatialMixer(ctx, 2u, sr);
        ctx->spatialMixerStereoSR = sr;
        ctx->spatialSilentStreak = 0u;
        ctx->spatialBypassed = NO;
    }
    ShimUpdateLiveMixerSettingsLocked(ctx);
}

static inline float ShimPeakStereoPlanes(float * const planes[2], uint32_t nFrames) {
    float peak = 0.0f;
    for (uint32_t c = 0u; c < 2u; c++) {
        const float *p = planes[c];
        if (!p) continue;
        for (uint32_t i = 0u; i < nFrames; i++) {
            float a = fabsf(p[i]);
            if (a > peak) peak = a;
        }
    }
    return peak;
}

static OSStatus ShimRemoteIORenderCallback(void *inRefCon,
                                           AudioUnitRenderActionFlags *ioActionFlags,
                                           const AudioTimeStamp *inTimeStamp,
                                           UInt32 inBusNumber,
                                           UInt32 inNumberFrames,
                                           AudioBufferList *ioData) {
    ShimOutputUnitCtx *ctx = (ShimOutputUnitCtx *)inRefCon;
    if (!ctx || !ioData || inNumberFrames == 0u) return noErr;

    if (pthread_mutex_trylock(&ctx->graphLock) != 0) {
        ShimZeroABL(ioData, inNumberFrames);
        return noErr;
    }

    if (!ctx->hasGameCallback || !ctx->gameCallback.inputProc || !ctx->gameScratchABL) {
        ShimZeroABL(ioData, inNumberFrames);
        pthread_mutex_unlock(&ctx->graphLock);
        return noErr;
    }

    uint32_t nFrames = (inNumberFrames > SHIM_AUDIO_MAX_FRAMES) ? SHIM_AUDIO_MAX_FRAMES : (uint32_t)inNumberFrames;
    uint32_t gCh = ctx->gameASBD.mChannelsPerFrame;
    if (gCh < 1u) gCh = 2u;
    if (gCh > SHIM_AUDIO_MAX_CHANNELS) gCh = SHIM_AUDIO_MAX_CHANNELS;

    BOOL gFloat = (ctx->gameASBD.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    BOOL gNonInt = (ctx->gameASBD.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    UInt32 gBits = ctx->gameASBD.mBitsPerChannel ? ctx->gameASBD.mBitsPerChannel : (gFloat ? 32u : 16u);
    UInt32 sampleBytes = gBits / 8u;
    if (sampleBytes == 0u) sampleBytes = 4u;

    AudioBufferList *gABL = ctx->gameScratchABL;
    if (gNonInt) {
        gABL->mNumberBuffers = gCh;
        for (uint32_t c = 0u; c < gCh; c++) {
            gABL->mBuffers[c].mNumberChannels = 1u;
            gABL->mBuffers[c].mDataByteSize = nFrames * sampleBytes;
            gABL->mBuffers[c].mData = ctx->gameScratchRaw + (size_t)c * SHIM_AUDIO_MAX_FRAMES * 4u;
            memset(gABL->mBuffers[c].mData, 0, gABL->mBuffers[c].mDataByteSize);
        }
    } else {
        gABL->mNumberBuffers = 1u;
        gABL->mBuffers[0].mNumberChannels = gCh;
        gABL->mBuffers[0].mDataByteSize = nFrames * gCh * sampleBytes;
        gABL->mBuffers[0].mData = ctx->gameScratchRaw;
        memset(gABL->mBuffers[0].mData, 0, gABL->mBuffers[0].mDataByteSize);
    }

    OSStatus cbSt = ctx->gameCallback.inputProc(ctx->gameCallback.inputProcRefCon,
                                              ioActionFlags, inTimeStamp, inBusNumber, nFrames, gABL);
    if (cbSt != noErr) {
        atomic_fetch_add(&ctx->renderErrCount, 1ULL);
        ShimZeroABL(ioData, inNumberFrames);
        pthread_mutex_unlock(&ctx->graphLock);
        return cbSt;
    }

    const void *srcPtrs[SHIM_AUDIO_MAX_CHANNELS] = {0};
    for (UInt32 i = 0u; i < gABL->mNumberBuffers && i < SHIM_AUDIO_MAX_CHANNELS; i++) {
        srcPtrs[i] = gABL->mBuffers[i].mData;
    }
    shim_audio_normalize_to_planar_f32(srcPtrs, gABL->mNumberBuffers, gCh, nFrames,
                                       gFloat ? 1 : 0, gNonInt ? 1 : 0, (int)gBits,
                                       ctx->canonPlanes);
    shim_audio_meter_accumulate(&ctx->meter, ctx->canonPlanes, gCh, nFrames);
    ctx->currentSliceFrames = nFrames;

    double gSR = (ctx->gameASBD.mSampleRate > 0.0) ? ctx->gameASBD.mSampleRate : ctx->hwSampleRate;
    uint64_t nowMs = ShimAudioMonotonicMs();
    atomic_fetch_add(&ctx->totalCallbacks, 1ULL);
    uint64_t prevMs = atomic_exchange(&ctx->lastCallbackMs, nowMs);
    if (ctx->started && prevMs > 0ULL && nowMs > prevMs) {
        uint64_t dtMs = nowMs - prevMs;
        double expectedMs = ((double)nFrames * 1000.0) / ((gSR > 100.0) ? gSR : 48000.0);
        uint64_t gapThresh = (uint64_t)fmax(80.0, expectedMs * 4.5);
        if (dtMs > gapThresh) {
            atomic_fetch_add(&ctx->underrunGaps, 1ULL);
        }
    }
    float inputMaxAbs = 0.0f;
    {
        uint64_t nanCnt = 0ULL, clipCnt = 0ULL;
        float maxAbs = 0.0f;
        for (uint32_t c = 0u; c < gCh; c++) {
            const float *p = ctx->canonPlanes[c];
            if (!p) continue;
            for (uint32_t i = 0u; i < nFrames; i++) {
                float v = p[i];
                if (!isfinite(v)) {
                    nanCnt++;
                } else {
                    float a = fabsf(v);
                    if (a > maxAbs) maxAbs = a;
                    if (a > 1.001f) clipCnt++;
                }
            }
        }
        inputMaxAbs = maxAbs;
        if (nanCnt > 0ULL) atomic_fetch_add(&ctx->nanInfSamples, nanCnt);
        if (clipCnt > 0ULL) atomic_fetch_add(&ctx->clipSamples, clipCnt);
        if (maxAbs <= 1e-6f) atomic_fetch_add(&ctx->silenceCallbacks, 1ULL);
        uint32_t curBits = atomic_load_explicit(&ctx->maxAbsPeakBits, memory_order_relaxed);
        float curPeak = 0.0f;
        memcpy(&curPeak, &curBits, sizeof(curPeak));
        if (maxAbs > curPeak) {
            uint32_t nextBits = 0u;
            memcpy(&nextBits, &maxAbs, sizeof(nextBits));
            atomic_store_explicit(&ctx->maxAbsPeakBits, nextBits, memory_order_relaxed);
        }
    }
    {
        gTransientGate.lastButtonMs = atomic_load(&gLastActionButtonMs);
        float tInt = 0.0f, tSharp = 0.0f;
        if (shim_audio_transient_process(&gTransientGate,
                                         ctx->canonPlanes[0],
                                         (gCh >= 2u) ? ctx->canonPlanes[1] : ctx->canonPlanes[0],
                                         nFrames, gSR, nowMs, &tInt, &tSharp)) {
            uint32_t iBits = 0, sBits = 0;
            memcpy(&iBits, &tInt, sizeof(iBits));
            memcpy(&sBits, &tSharp, sizeof(sBits));
            atomic_store(&gTransientIntensityBits, iBits);
            atomic_store(&gTransientSharpnessBits, sBits);
            atomic_store(&gTransientPending, 1);
        }
    }
    int prevMulti = (int)ctx->detector.isTrueMultichannel;
    uint8_t isMulti = shim_surround_detector_update(&ctx->detector, ctx->canonPlanes, gCh, nFrames, gSR);
    atomic_store(&ctx->lastGameChannels, (int)gCh);
    atomic_store(&ctx->lastTrueMulti, (int)isMulti);

    ShimSpatialMode mode = (ShimSpatialMode)atomic_load(&gSpatialMode);
    ShimAudioRouteKind rk = (ShimAudioRouteKind)atomic_load(&gRouteKind);
    uint32_t maxHw = atomic_load(&gHwMaxChannels);

    ShimAudioAction action = shim_audio_decide_route(mode, rk, maxHw, gCh, (int)isMulti);
    atomic_store(&ctx->lastAction, (int)action);

    if (ctx->lastMeterLogMs == 0ULL) {
        ctx->lastMeterLogMs = nowMs;
    } else if (nowMs - ctx->lastMeterLogMs >= 3000ULL && ctx->meter.frames > 0u) {
        ctx->lastMeterLogMs = nowMs;
        float snapDbfs[SHIM_AUDIO_MAX_CHANNELS];
        uint8_t snapMask = 0u;
        shim_audio_meter_snapshot(&ctx->meter, snapDbfs, &snapMask);
        memcpy(ctx->lastChannelDbfs, snapDbfs, sizeof(snapDbfs));
        ctx->lastActiveMask = snapMask;
        uint32_t logGameCh = gCh;
        int logMulti = (int)isMulti;
        ShimAudioAction logAct = action;
        ShimAudioRouteKind logRoute = rk;
        uint32_t logHwOut = ctx->hwOutChannels;
        double logSr = gSR;
        int logPers = atomic_load(&ctx->lastPersonalizedHRTF);
        float d0 = snapDbfs[0], d1 = snapDbfs[1], d2 = snapDbfs[2], d3 = snapDbfs[3];
        float d4 = snapDbfs[4], d5 = snapDbfs[5], d6 = snapDbfs[6], d7 = snapDbfs[7];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            pthread_mutex_lock(&gGlobalLock);
            double bufMs = gBufferDuration * 1000.0;
            NSString *pName = gPortName[0] ? [NSString stringWithUTF8String:gPortName] : @"Speaker";
            pthread_mutex_unlock(&gGlobalLock);
            NSLog(@"SHIM AUDIO route=%s(%@) game_ch=%u true_multi=%d action=%s hw_out=%u sr=%.0f buf=%.1fms hrtf=%d active_mask=0x%02X dbfs=[FL:%.1f FR:%.1f C:%.1f LFE:%.1f SL:%.1f SR:%.1f RL:%.1f RR:%.1f]",
                  shim_audio_route_name(logRoute), pName, logGameCh, logMulti,
                  shim_audio_action_name(logAct), logHwOut, logSr, bufMs, logPers,
                  (unsigned)snapMask, d0, d1, d2, d3, d4, d5, d6, d7);
        });
    }

    if (rk == SHIM_ROUTE_EXT_MULTICHANNEL && (int)isMulti != prevMulti) {
        ShimScheduleReconfigureCtx(ctx);
    }

    UInt32 outBufs = ioData->mNumberBuffers;
    if (action == SHIM_ACT_PASSTHROUGH_LPCM_7_1 && outBufs >= 8u) {
        ShimCopyPlanesToABL(ctx->canonPlanes, 8u, nFrames, ioData);
    } else if (action == SHIM_ACT_PASSTHROUGH_LPCM_5_1 && outBufs >= 6u) {
        if (gCh >= 8u) {
            float *out6[6] = {
                (float *)ioData->mBuffers[0].mData,
                (float *)ioData->mBuffers[1].mData,
                (float *)ioData->mBuffers[2].mData,
                (float *)ioData->mBuffers[3].mData,
                (float *)ioData->mBuffers[4].mData,
                (float *)ioData->mBuffers[5].mData,
            };
            shim_audio_fold_71_to_51(ctx->canonPlanes, out6, nFrames);
            for (UInt32 c = 6u; c < outBufs; c++) {
                if (ioData->mBuffers[c].mData) memset(ioData->mBuffers[c].mData, 0, (size_t)nFrames * sizeof(float));
            }
        } else {
            ShimCopyPlanesToABL(ctx->canonPlanes, 6u, nFrames, ioData);
        }
    } else if ((action == SHIM_ACT_SPATIAL_BED_7_1 || action == SHIM_ACT_SPATIAL_BED_5_1) && ctx->spatialMixerMulti && !ctx->spatialBypassed) {
        ATUnitRenderFn realRender = (ATUnitRenderFn)RealAT("AudioUnitRender");
        uint8_t ablMem[offsetof(AudioBufferList, mBuffers) + 2 * sizeof(AudioBuffer)];
        AudioBufferList *stABL = (AudioBufferList *)ablMem;
        stABL->mNumberBuffers = 2u;
        for (UInt32 c = 0u; c < 2u; c++) {
            stABL->mBuffers[c].mNumberChannels = 1u;
            stABL->mBuffers[c].mDataByteSize = nFrames * (UInt32)sizeof(float);
            stABL->mBuffers[c].mData = ctx->stereoOutPlanes[c];
        }
        AudioUnitRenderActionFlags flags = 0;
        BOOL useDirectFallback = NO;
        if (realRender && realRender(ctx->spatialMixerMulti, &flags, inTimeStamp, 0, nFrames, stABL) == noErr) {
            float outPeak = ShimPeakStereoPlanes(ctx->stereoOutPlanes, nFrames);
            if (inputMaxAbs > 1e-4f && outPeak <= 1e-6f) {
                ctx->spatialSilentStreak++;
                if (ctx->spatialSilentStreak >= 10u) {
                    ctx->spatialBypassed = YES;
                    useDirectFallback = YES;
                    NSLog(@"SHIM AUDIO spatial mixer silent on active signal; falling back to direct stereo");
                }
            } else if (outPeak > 1e-6f) {
                ctx->spatialSilentStreak = 0u;
            }
            if (!useDirectFallback) {
                ShimCopyPlanesToABL(ctx->stereoOutPlanes, 2u, nFrames, ioData);
            }
        } else {
            useDirectFallback = YES;
        }
        if (useDirectFallback) {
            shim_audio_downmix_to_stereo(ctx->canonPlanes, gCh, ctx->stereoOutPlanes[0], ctx->stereoOutPlanes[1], nFrames);
            ShimCopyPlanesToABL(ctx->stereoOutPlanes, 2u, nFrames, ioData);
        }
    } else if (action == SHIM_ACT_SPATIAL_BED_STEREO && ctx->spatialMixerStereo && !ctx->spatialBypassed) {
        ATUnitRenderFn realRender = (ATUnitRenderFn)RealAT("AudioUnitRender");
        uint8_t ablMem[offsetof(AudioBufferList, mBuffers) + 2 * sizeof(AudioBuffer)];
        AudioBufferList *stABL = (AudioBufferList *)ablMem;
        stABL->mNumberBuffers = 2u;
        for (UInt32 c = 0u; c < 2u; c++) {
            stABL->mBuffers[c].mNumberChannels = 1u;
            stABL->mBuffers[c].mDataByteSize = nFrames * (UInt32)sizeof(float);
            stABL->mBuffers[c].mData = ctx->stereoOutPlanes[c];
        }
        AudioUnitRenderActionFlags flags = 0;
        BOOL useDirectFallback = NO;
        if (realRender && realRender(ctx->spatialMixerStereo, &flags, inTimeStamp, 0, nFrames, stABL) == noErr) {
            float outPeak = ShimPeakStereoPlanes(ctx->stereoOutPlanes, nFrames);
            if (inputMaxAbs > 1e-4f && outPeak <= 1e-6f) {
                ctx->spatialSilentStreak++;
                if (ctx->spatialSilentStreak >= 10u) {
                    ctx->spatialBypassed = YES;
                    useDirectFallback = YES;
                    NSLog(@"SHIM AUDIO spatial mixer silent on active signal; falling back to direct stereo");
                }
            } else if (outPeak > 1e-6f) {
                ctx->spatialSilentStreak = 0u;
            }
            if (!useDirectFallback) {
                ShimCopyPlanesToABL(ctx->stereoOutPlanes, 2u, nFrames, ioData);
            }
        } else {
            useDirectFallback = YES;
        }
        if (useDirectFallback) {
            ShimCopyPlanesToABL(ctx->canonPlanes, 2u, nFrames, ioData);
        }
    } else if (action == SHIM_ACT_DOWNMIX_TO_STEREO || ((action == SHIM_ACT_SPATIAL_BED_7_1 || action == SHIM_ACT_SPATIAL_BED_5_1) && (!ctx->spatialMixerMulti || ctx->spatialBypassed))) {
        shim_audio_downmix_to_stereo(ctx->canonPlanes, gCh, ctx->stereoOutPlanes[0], ctx->stereoOutPlanes[1], nFrames);
        ShimCopyPlanesToABL(ctx->stereoOutPlanes, 2u, nFrames, ioData);
    } else {
        ShimCopyPlanesToABL(ctx->canonPlanes, 2u, nFrames, ioData);
    }

    if (inNumberFrames > nFrames) {
        for (UInt32 c = 0u; c < ioData->mNumberBuffers; c++) {
            float *dst = (float *)ioData->mBuffers[c].mData;
            if (dst) memset(dst + nFrames, 0, (size_t)(inNumberFrames - nFrames) * sizeof(float));
        }
    }

    pthread_mutex_unlock(&ctx->graphLock);
    return noErr;
}

static ShimOutputUnitCtx *ShimFindCtx(AudioUnit unit) {
    if (!unit) return NULL;
    pthread_mutex_lock(&gGlobalLock);
    ShimOutputUnitCtx *cur = gCtxList;
    while (cur) {
        if (cur->unit == unit) break;
        cur = cur->next;
    }
    pthread_mutex_unlock(&gGlobalLock);
    return cur;
}

static void ShimRemoveAndFreeCtx(AudioUnit unit) {
    pthread_mutex_lock(&gGlobalLock);
    ShimOutputUnitCtx **pp = &gCtxList;
    ShimOutputUnitCtx *found = NULL;
    while (*pp) {
        if ((*pp)->unit == unit) {
            found = *pp;
            *pp = found->next;
            break;
        }
        pp = &((*pp)->next);
    }
    pthread_mutex_unlock(&gGlobalLock);

    if (!found) return;
    pthread_mutex_lock(&found->graphLock);
    ShimDisposeSpatialMixer(&found->spatialMixerMulti);
    ShimDisposeSpatialMixer(&found->spatialMixerStereo);
    free(found->gameScratchABL);
    free(found->gameScratchRaw);
    for (uint32_t c = 0u; c < SHIM_AUDIO_MAX_CHANNELS; c++) free(found->canonPlanes[c]);
    free(found->stereoOutPlanes[0]);
    free(found->stereoOutPlanes[1]);
    pthread_mutex_unlock(&found->graphLock);
    pthread_mutex_destroy(&found->graphLock);
    free(found);
}

static ShimOutputUnitCtx *ShimAllocCtx(AudioUnit unit) {
    ShimOutputUnitCtx *ctx = (ShimOutputUnitCtx *)calloc(1, sizeof(ShimOutputUnitCtx));
    if (!ctx) return NULL;
    ctx->unit = unit;
    pthread_mutex_init(&ctx->graphLock, NULL);
    shim_audio_meter_reset(&ctx->meter);
    for (uint32_t c = 0u; c < SHIM_AUDIO_MAX_CHANNELS; c++) {
        ctx->lastChannelDbfs[c] = -96.0f;
    }

    size_t ablBytes = offsetof(AudioBufferList, mBuffers) + SHIM_AUDIO_MAX_CHANNELS * sizeof(AudioBuffer);
    ctx->gameScratchABL = (AudioBufferList *)calloc(1, ablBytes);
    ctx->gameScratchRaw = (uint8_t *)calloc(SHIM_AUDIO_MAX_CHANNELS * SHIM_AUDIO_MAX_FRAMES, 4u);
    for (uint32_t c = 0u; c < SHIM_AUDIO_MAX_CHANNELS; c++) {
        ctx->canonPlanes[c] = (float *)calloc(SHIM_AUDIO_MAX_FRAMES, sizeof(float));
    }
    ctx->stereoOutPlanes[0] = (float *)calloc(SHIM_AUDIO_MAX_FRAMES, sizeof(float));
    ctx->stereoOutPlanes[1] = (float *)calloc(SHIM_AUDIO_MAX_FRAMES, sizeof(float));

    double sr = (gSampleRate > 0.0) ? gSampleRate : 48000.0;
    ShimFillASBD(&ctx->gameASBD, sr, 2u, YES, YES);
    ctx->gameLayoutTag = kAudioChannelLayoutTag_Stereo;
    ctx->hwOutChannels = 2u;
    ctx->hwSampleRate = sr;
    shim_surround_detector_reset(&ctx->detector);
    atomic_store(&ctx->lastAction, SHIM_ACT_PASSTHROUGH_STEREO);
    atomic_store(&ctx->lastGameChannels, 2);

    pthread_mutex_lock(&gGlobalLock);
    ctx->next = gCtxList;
    gCtxList = ctx;
    pthread_mutex_unlock(&gGlobalLock);
    return ctx;
}

static BOOL ShimIsOutputUnitRunning(AudioUnit unit) {
    if (!unit) return NO;
    ATUnitGetPropFn realGetProp = (ATUnitGetPropFn)RealAT("AudioUnitGetProperty");
    if (!realGetProp) return NO;
    UInt32 isRunning = 0;
    UInt32 sz = sizeof(isRunning);
    OSStatus st = realGetProp(unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0, &isRunning, &sz);
    return (st == noErr && isRunning != 0);
}

static OSStatus ShimConfigureRemoteIOOutputEx(ShimOutputUnitCtx *ctx, BOOL reinitIfStarted, BOOL restartIfStopped) {
    if (!ctx || !ctx->unit) return noErr;
    ATUnitSetPropFn realSetProp = (ATUnitSetPropFn)RealAT("AudioUnitSetProperty");
    ATUnitInitFn realInit = (ATUnitInitFn)RealAT("AudioUnitInitialize");
    ATUnitUninitFn realUninit = (ATUnitUninitFn)RealAT("AudioUnitUninitialize");
    ATOutputStartFn realStart = (ATOutputStartFn)RealAT("AudioOutputUnitStart");
    ATOutputStopFn realStop = (ATOutputStopFn)RealAT("AudioOutputUnitStop");
    if (!realSetProp || !realInit || !realUninit) return noErr;

    pthread_mutex_lock(&ctx->graphLock);
    uint32_t desiredCh = ShimComputeDesiredHwChannelsLocked(ctx);
    ShimConfigureAudioSession(YES, desiredCh);
    uint32_t actualHwCh = atomic_load(&gHwOutChannels);
    if (actualHwCh < 2u) actualHwCh = 2u;
    if (desiredCh == 2u) actualHwCh = 2u;
    if (actualHwCh > desiredCh) actualHwCh = desiredCh;
    double sr = (ctx->gameASBD.mSampleRate > 0.0) ? ctx->gameASBD.mSampleRate : gSampleRate;
    if (sr <= 0.0) sr = 48000.0;

    BOOL needReinit = ctx->initialized && (ctx->hwOutChannels != actualHwCh || fabs(ctx->hwSampleRate - sr) > 1.0);
    if (needReinit && !reinitIfStarted) {
        pthread_mutex_unlock(&ctx->graphLock);
        return noErr;
    }

    BOOL wasStarted = ctx->started;
    if (needReinit) {
        if (wasStarted && realStop) realStop(ctx->unit);
        realUninit(ctx->unit);
        ctx->initialized = NO;
    }

    AudioStreamBasicDescription rioASBD;
    ShimFillASBD(&rioASBD, sr, actualHwCh, YES, YES);
    OSStatus st = realSetProp(ctx->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &rioASBD, sizeof(rioASBD));
    if (st != noErr && actualHwCh > 2u) {
        actualHwCh = 2u;
        ShimFillASBD(&rioASBD, sr, 2u, YES, YES);
        st = realSetProp(ctx->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &rioASBD, sizeof(rioASBD));
    }

    if (ctx->hasGameCallback) {
        AURenderCallbackStruct rc = { .inputProc = ShimRemoteIORenderCallback, .inputProcRefCon = ctx };
        realSetProp(ctx->unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &rc, sizeof(rc));
    }

    ctx->hwOutChannels = actualHwCh;
    ctx->hwSampleRate = sr;
    ctx->spatialSilentStreak = 0u;
    ctx->spatialBypassed = NO;

    ShimEnsureSpatialMixersLocked(ctx, sr, actualHwCh, ctx->gameASBD.mChannelsPerFrame);

    if (needReinit) {
        st = realInit(ctx->unit);
        if (st == noErr) {
            ctx->initialized = YES;
            if (wasStarted && realStart) realStart(ctx->unit);
        }
    } else if (restartIfStopped && ctx->initialized && wasStarted && realStart && !ShimIsOutputUnitRunning(ctx->unit)) {
        OSStatus startSt = realStart(ctx->unit);
        if (startSt != noErr) {
            if (realStop) realStop(ctx->unit);
            realUninit(ctx->unit);
            ctx->initialized = NO;
            OSStatus initSt = realInit(ctx->unit);
            if (initSt == noErr) {
                ctx->initialized = YES;
                startSt = realStart(ctx->unit);
            }
        }
        st = startSt;
    }

    BOOL scheduleRetry = NO;
    if (restartIfStopped && wasStarted) {
        if (ShimIsOutputUnitRunning(ctx->unit)) {
            ctx->restartRetryCount = 0;
        } else if (ctx->restartRetryCount < 3) {
            ctx->restartRetryCount++;
            scheduleRetry = YES;
        }
    }
    pthread_mutex_unlock(&ctx->graphLock);

    if (scheduleRetry) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(350 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            ShimEnsureStartedUnitsRunning();
        });
    }
    return st;
}

static OSStatus ShimConfigureRemoteIOOutput(ShimOutputUnitCtx *ctx, BOOL reinitIfStarted) {
    return ShimConfigureRemoteIOOutputEx(ctx, reinitIfStarted, NO);
}

static void ShimScheduleReconfigureCtx(ShimOutputUnitCtx *ctx) {
    if (!ctx) return;
    if (atomic_exchange(&ctx->reconfigurePending, 1) != 0) return;
    AudioUnit unit = ctx->unit;
    dispatch_async(dispatch_get_main_queue(), ^{
        ShimOutputUnitCtx *c = ShimFindCtx(unit);
        if (!c) return;
        atomic_store(&c->reconfigurePending, 0);
        ShimConfigureRemoteIOOutput(c, YES);
        [NSNotificationCenter.defaultCenter postNotificationName:@"SHIMAudioTelemetryDidChangeNotification" object:nil];
    });
}

static void ShimReconfigureAllActiveUnitsEx(BOOL restartIfStopped) {
    NSMutableArray<NSValue *> *units = [NSMutableArray new];
    pthread_mutex_lock(&gGlobalLock);
    for (ShimOutputUnitCtx *cur = gCtxList; cur; cur = cur->next) {
        if (cur->unit) [units addObject:[NSValue valueWithPointer:cur->unit]];
    }
    pthread_mutex_unlock(&gGlobalLock);

    for (NSValue *v in units) {
        ShimOutputUnitCtx *ctx = ShimFindCtx((AudioUnit)v.pointerValue);
        if (ctx) {
            ShimConfigureRemoteIOOutputEx(ctx, YES, restartIfStopped);
            ShimUpdateLiveMixerSettings(ctx);
        }
    }
}

static void ShimReconfigureAllActiveUnits(void) {
    ShimReconfigureAllActiveUnitsEx(NO);
}

static void ShimEnsureStartedUnitsRunning(void) {
    if (!atomic_load(&gAudioSessionActive) && !ShimHasAnyStartedUnit()) return;
    NSError *err = nil;
    if ([AVAudioSession.sharedInstance setActive:YES error:&err]) {
        atomic_store(&gAudioSessionActive, 1);
    }
    ShimInspectCurrentRouteOnly();

    NSMutableArray<NSValue *> *units = [NSMutableArray new];
    pthread_mutex_lock(&gGlobalLock);
    for (ShimOutputUnitCtx *cur = gCtxList; cur; cur = cur->next) {
        if (cur->unit && cur->started) [units addObject:[NSValue valueWithPointer:cur->unit]];
    }
    pthread_mutex_unlock(&gGlobalLock);

    for (NSValue *v in units) {
        ShimOutputUnitCtx *ctx = ShimFindCtx((AudioUnit)v.pointerValue);
        if (!ctx) continue;
        pthread_mutex_lock(&ctx->graphLock);
        BOOL needsRecover = ctx->started && ctx->initialized && !ShimIsOutputUnitRunning(ctx->unit);
        if (!needsRecover && ctx->started) {
            ctx->restartRetryCount = 0;
        }
        pthread_mutex_unlock(&ctx->graphLock);
        if (needsRecover) {
            ShimConfigureRemoteIOOutputEx(ctx, YES, YES);
            ShimUpdateLiveMixerSettings(ctx);
        }
    }
}

EXPORT AudioComponent AudioComponentFindNext(AudioComponent inComponent, const AudioComponentDescription *inDesc) {
    ATFindNextFn real = (ATFindNextFn)RealAT("AudioComponentFindNext");
    if (!real) return NULL;
    if (inDesc && inDesc->componentType == kAudioUnitType_Output &&
        (inDesc->componentSubType == 0x6168616C /* 'ahal' */ ||
         inDesc->componentSubType == 0x64656620 /* 'def ' */ ||
         inDesc->componentSubType == 0x73797320 /* 'sys ' */ ||
         inDesc->componentSubType == kAudioUnitSubType_RemoteIO)) {
        AudioComponentDescription mapped = *inDesc;
        mapped.componentSubType = kAudioUnitSubType_RemoteIO;
        ShimConfigureAudioSession(YES, 2u);
        AudioComponent comp = real(inComponent, &mapped);
        pthread_mutex_lock(&gGlobalLock);
        gLastMappedRemoteIOComp = comp;
        pthread_mutex_unlock(&gGlobalLock);
        return comp;
    }
    return real(inComponent, inDesc);
}

EXPORT OSStatus AudioComponentInstanceNew(AudioComponent inComponent, AudioComponentInstance *outInstance) {
    ATComponentInstanceNewFn real = (ATComponentInstanceNewFn)RealAT("AudioComponentInstanceNew");
    if (!real) return -50;
    OSStatus st = real(inComponent, outInstance);
    if (st == noErr && outInstance && *outInstance && inComponent) {
        BOOL isOutput = NO;
        pthread_mutex_lock(&gGlobalLock);
        isOutput = (inComponent == gLastMappedRemoteIOComp);
        pthread_mutex_unlock(&gGlobalLock);
        if (!isOutput) {
            ATComponentGetDescFn getDesc = (ATComponentGetDescFn)RealAT("AudioComponentGetDescription");
            AudioComponentDescription d = {0};
            if (getDesc && getDesc(inComponent, &d) == noErr) {
                if (d.componentType == kAudioUnitType_Output && d.componentSubType == kAudioUnitSubType_RemoteIO) {
                    isOutput = YES;
                }
            }
        }
        if (isOutput) {
            ShimConfigureAudioSession(YES, 2u);
            ShimAllocCtx((AudioUnit)(*outInstance));
        }
    }
    return st;
}

EXPORT OSStatus AudioComponentInstanceDispose(AudioComponentInstance inInstance) {
    ShimRemoveAndFreeCtx((AudioUnit)inInstance);
    ATComponentInstanceDisposeFn real = (ATComponentInstanceDisposeFn)RealAT("AudioComponentInstanceDispose");
    return real ? real(inInstance) : noErr;
}

EXPORT OSStatus AudioUnitGetPropertyInfo(AudioUnit inUnit,
                                         AudioUnitPropertyID inID,
                                         AudioUnitScope inScope,
                                         AudioUnitElement inElement,
                                         UInt32 *outDataSize,
                                         Boolean *outWritable) {
    if (inID == kAudioOutputUnitProperty_CurrentDevice) {
        if (outDataSize) *outDataSize = sizeof(UInt32);
        if (outWritable) *outWritable = true;
        return noErr;
    }
    ShimOutputUnitCtx *ctx = ShimFindCtx(inUnit);
    if (ctx && inID == kAudioUnitProperty_AudioChannelLayout && inElement == 0) {
        if (outDataSize) *outDataSize = sizeof(AudioChannelLayout);
        if (outWritable) *outWritable = (inScope == kAudioUnitScope_Input);
        return noErr;
    }
    ATUnitGetPropInfoFn real = (ATUnitGetPropInfoFn)RealAT("AudioUnitGetPropertyInfo");
    return real ? real(inUnit, inID, inScope, inElement, outDataSize, outWritable) : -50;
}

EXPORT OSStatus AudioUnitGetProperty(AudioUnit inUnit,
                                     AudioUnitPropertyID inID,
                                     AudioUnitScope inScope,
                                     AudioUnitElement inElement,
                                     void *outData,
                                     UInt32 *ioDataSize) {
    if (inID == kAudioOutputUnitProperty_CurrentDevice) {
        if (outData && ioDataSize && *ioDataSize >= sizeof(UInt32)) *(UInt32 *)outData = 2;
        if (ioDataSize) *ioDataSize = sizeof(UInt32);
        return noErr;
    }
    ShimOutputUnitCtx *ctx = ShimFindCtx(inUnit);
    if (ctx && inElement == 0) {
        if (inID == kAudioUnitProperty_StreamFormat) {
            if (inScope == kAudioUnitScope_Input) {
                if (outData && ioDataSize && *ioDataSize >= sizeof(AudioStreamBasicDescription)) {
                    pthread_mutex_lock(&ctx->graphLock);
                    *(AudioStreamBasicDescription *)outData = ctx->gameASBD;
                    pthread_mutex_unlock(&ctx->graphLock);
                }
                if (ioDataSize) *ioDataSize = sizeof(AudioStreamBasicDescription);
                return noErr;
            }
            if (inScope == kAudioUnitScope_Output) {
                ShimReadPrefsIntoGlobals();
                uint32_t ch = ((ShimSpatialMode)atomic_load(&gSpatialMode) == SHIM_SPATIAL_OFF) ? 2u : 8u;
                double sr = (gSampleRate > 0.0) ? gSampleRate : 48000.0;
                if (outData && ioDataSize && *ioDataSize >= sizeof(AudioStreamBasicDescription)) {
                    ShimFillASBD((AudioStreamBasicDescription *)outData, sr, ch, YES, YES);
                }
                if (ioDataSize) *ioDataSize = sizeof(AudioStreamBasicDescription);
                return noErr;
            }
        }
        if (inID == kAudioUnitProperty_AudioChannelLayout) {
            if (outData && ioDataSize && *ioDataSize >= sizeof(AudioChannelLayout)) {
                AudioChannelLayout *cl = (AudioChannelLayout *)outData;
                memset(cl, 0, sizeof(*cl));
                if (inScope == kAudioUnitScope_Output) {
                    ShimReadPrefsIntoGlobals();
                    uint32_t ch = ((ShimSpatialMode)atomic_load(&gSpatialMode) == SHIM_SPATIAL_OFF) ? 2u : 8u;
                    cl->mChannelLayoutTag = ShimLayoutTagForChannels(ch);
                } else {
                    pthread_mutex_lock(&ctx->graphLock);
                    cl->mChannelLayoutTag = ctx->gameLayoutTag;
                    pthread_mutex_unlock(&ctx->graphLock);
                }
            }
            if (ioDataSize) *ioDataSize = sizeof(AudioChannelLayout);
            return noErr;
        }
    }
    ATUnitGetPropFn real = (ATUnitGetPropFn)RealAT("AudioUnitGetProperty");
    return real ? real(inUnit, inID, inScope, inElement, outData, ioDataSize) : -50;
}

EXPORT OSStatus AudioUnitSetProperty(AudioUnit inUnit,
                                     AudioUnitPropertyID inID,
                                     AudioUnitScope inScope,
                                     AudioUnitElement inElement,
                                     const void *inData,
                                     UInt32 inDataSize) {
    if (inID == kAudioOutputUnitProperty_CurrentDevice) return noErr;
    if (inID == 1718839674u /* kAudioDevicePropertyBufferFrameSize ('fsiz') */) return noErr;

    // Anti-HFP: always allow disabling input (elem 1), refuse enabling microphone input
    // so Bluetooth headsets stay in high-quality A2DP/Game Mode instead of 16 kHz HFP.
    if (inID == kAudioOutputUnitProperty_EnableIO && inScope == kAudioUnitScope_Input &&
        inElement == 1 && inData && inDataSize >= sizeof(UInt32)) {
        UInt32 en = *(const UInt32 *)inData;
        return (en == 0) ? noErr : kAudioUnitErr_InvalidPropertyValue;
    }

    ShimOutputUnitCtx *ctx = ShimFindCtx(inUnit);
    if (ctx && inScope == kAudioUnitScope_Input && inElement == 0) {
        if (inID == kAudioUnitProperty_StreamFormat && inData && inDataSize >= sizeof(AudioStreamBasicDescription)) {
            const AudioStreamBasicDescription *asbd = (const AudioStreamBasicDescription *)inData;
            if (asbd->mFormatID == kAudioFormatLinearPCM && asbd->mChannelsPerFrame >= 1 && asbd->mChannelsPerFrame <= SHIM_AUDIO_MAX_CHANNELS) {
                pthread_mutex_lock(&ctx->graphLock);
                ctx->gameASBD = *asbd;
                ctx->gameHasFormat = YES;
                if (ctx->gameLayoutTag == 0 || asbd->mChannelsPerFrame != 0) {
                    ctx->gameLayoutTag = ShimLayoutTagForChannels(asbd->mChannelsPerFrame);
                }
                shim_surround_detector_reset(&ctx->detector);
                ctx->spatialSilentStreak = 0u;
                ctx->spatialBypassed = NO;
                atomic_store(&ctx->lastGameChannels, (int)asbd->mChannelsPerFrame);
                pthread_mutex_unlock(&ctx->graphLock);
                return noErr;
            }
        }
        if (inID == kAudioUnitProperty_AudioChannelLayout && inData && inDataSize >= sizeof(AudioChannelLayout)) {
            const AudioChannelLayout *cl = (const AudioChannelLayout *)inData;
            pthread_mutex_lock(&ctx->graphLock);
            ctx->gameLayoutTag = cl->mChannelLayoutTag;
            pthread_mutex_unlock(&ctx->graphLock);
            return noErr;
        }
        if (inID == kAudioUnitProperty_SetRenderCallback && inData && inDataSize >= sizeof(AURenderCallbackStruct)) {
            const AURenderCallbackStruct *cb = (const AURenderCallbackStruct *)inData;
            pthread_mutex_lock(&ctx->graphLock);
            ctx->gameCallback = *cb;
            ctx->hasGameCallback = (cb->inputProc != NULL);
            pthread_mutex_unlock(&ctx->graphLock);

            AURenderCallbackStruct wrapped = {
                .inputProc = cb->inputProc ? ShimRemoteIORenderCallback : NULL,
                .inputProcRefCon = cb->inputProc ? ctx : NULL,
            };
            ATUnitSetPropFn real = (ATUnitSetPropFn)RealAT("AudioUnitSetProperty");
            return real ? real(inUnit, inID, inScope, inElement, &wrapped, sizeof(wrapped)) : noErr;
        }
    }

    ATUnitSetPropFn real = (ATUnitSetPropFn)RealAT("AudioUnitSetProperty");
    OSStatus st = real ? real(inUnit, inID, inScope, inElement, inData, inDataSize) : -50;
    if (st != noErr) {
        static NSMutableSet *seen;
        NSString *k = [NSString stringWithFormat:@"%u:%u:%u:%d", (unsigned)inID, (unsigned)inScope, (unsigned)inElement, (int)st];
        BOOL log = NO;
        @synchronized (NSNull.null) {
            if (!seen) seen = [NSMutableSet new];
            if (![seen containsObject:k]) { [seen addObject:k]; log = YES; }
        }
        if (log) NSLog(@"SHIM AudioUnitSetProperty id=%u scope=%u elem=%u -> %d", (unsigned)inID, (unsigned)inScope, (unsigned)inElement, (int)st);
    }
    return st;
}

EXPORT OSStatus AudioUnitInitialize(AudioUnit inUnit) {
    ShimOutputUnitCtx *ctx = ShimFindCtx(inUnit);
    if (ctx) {
        ShimConfigureRemoteIOOutput(ctx, NO);
    }
    ATUnitInitFn real = (ATUnitInitFn)RealAT("AudioUnitInitialize");
    OSStatus st = real ? real(inUnit) : -50;
    if (ctx && st == noErr) {
        pthread_mutex_lock(&ctx->graphLock);
        ctx->initialized = YES;
        pthread_mutex_unlock(&ctx->graphLock);
    }
    return st;
}

EXPORT OSStatus AudioUnitUninitialize(AudioUnit inUnit) {
    ShimOutputUnitCtx *ctx = ShimFindCtx(inUnit);
    if (ctx) {
        pthread_mutex_lock(&ctx->graphLock);
        ctx->initialized = NO;
        pthread_mutex_unlock(&ctx->graphLock);
    }
    ATUnitUninitFn real = (ATUnitUninitFn)RealAT("AudioUnitUninitialize");
    return real ? real(inUnit) : -50;
}

EXPORT OSStatus AudioOutputUnitStart(AudioUnit ci) {
    ShimOutputUnitCtx *ctx = ShimFindCtx(ci);
    if (ctx) {
        ShimConfigureAudioSession(YES, ShimComputeDesiredHwChannelsLocked(ctx));
    } else {
        ShimConfigureAudioSession(YES, 2u);
    }
    ATOutputStartFn real = (ATOutputStartFn)RealAT("AudioOutputUnitStart");
    OSStatus st = real ? real(ci) : -50;
    if (ctx && st == noErr) {
        pthread_mutex_lock(&ctx->graphLock);
        ctx->started = YES;
        ctx->restartRetryCount = 0;
        pthread_mutex_unlock(&ctx->graphLock);
    }
    return st;
}

EXPORT OSStatus AudioOutputUnitStop(AudioUnit ci) {
    ShimOutputUnitCtx *ctx = ShimFindCtx(ci);
    if (ctx) {
        pthread_mutex_lock(&ctx->graphLock);
        ctx->started = NO;
        ctx->restartRetryCount = 0;
        pthread_mutex_unlock(&ctx->graphLock);
    }
    ATOutputStopFn real = (ATOutputStopFn)RealAT("AudioOutputUnitStop");
    return real ? real(ci) : -50;
}

#pragma mark - Container Telemetry & Live Control Bridge

EXPORT void ShimAudioPrepareSessionForGuestLaunch(void) {
    ShimConfigureAudioSession(YES, 2u);
}

EXPORT void ShimAudioReloadSettings(void) {
    ShimReadPrefsIntoGlobals();
    ShimInspectCurrentRouteOnly();
    if (atomic_load(&gAudioSessionActive)) {
        ShimReconfigureAllActiveUnits();
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:@"SHIMAudioTelemetryDidChangeNotification" object:nil];
    });
}

EXPORT NSDictionary *ShimGetAudioTelemetry(void) {
    ShimReadPrefsIntoGlobals();
    ShimInspectCurrentRouteOnly();

    ShimSpatialMode mode = (ShimSpatialMode)atomic_load(&gSpatialMode);
    NSString *modeKey = (mode == SHIM_SPATIAL_OFF) ? @"off" : ((mode == SHIM_SPATIAL_NATIVE) ? @"native" : @"auto");
    BOOL ht = (atomic_load(&gHeadTracking) != 0);
    ShimAudioRouteKind rk = (ShimAudioRouteKind)atomic_load(&gRouteKind);
    uint32_t maxHw = atomic_load(&gHwMaxChannels);
    uint32_t hwOut = atomic_load(&gHwOutChannels);
    BOOL cap = (atomic_load(&gSpatialCapable) != 0);

    int gameCh = 0;
    int trueMulti = 0;
    int act = (int)shim_audio_decide_route(mode, rk, maxHw, 2u, 0);
    int persHRTF = 0;
    BOOL unitActive = NO;
    float dbfsCopy[SHIM_AUDIO_MAX_CHANNELS];
    for (uint32_t c = 0u; c < SHIM_AUDIO_MAX_CHANNELS; c++) dbfsCopy[c] = -96.0f;
    uint8_t activeMask = 0u;
    uint64_t totalCB = 0ULL, renderErrs = 0ULL, nanInf = 0ULL, clipCnt = 0ULL, silCB = 0ULL, underGaps = 0ULL;
    float maxPeak = 0.0f;

    pthread_mutex_lock(&gGlobalLock);
    ShimOutputUnitCtx *ctx = gCtxList;
    if (ctx) {
        unitActive = YES;
        gameCh = atomic_load(&ctx->lastGameChannels);
        trueMulti = atomic_load(&ctx->lastTrueMulti);
        act = atomic_load(&ctx->lastAction);
        persHRTF = atomic_load(&ctx->lastPersonalizedHRTF);
        memcpy(dbfsCopy, ctx->lastChannelDbfs, sizeof(dbfsCopy));
        activeMask = ctx->lastActiveMask;
        totalCB = atomic_load(&ctx->totalCallbacks);
        renderErrs = atomic_load(&ctx->renderErrCount);
        nanInf = atomic_load(&ctx->nanInfSamples);
        clipCnt = atomic_load(&ctx->clipSamples);
        silCB = atomic_load(&ctx->silenceCallbacks);
        underGaps = atomic_load(&ctx->underrunGaps);
        uint32_t pkBits = atomic_load(&ctx->maxAbsPeakBits);
        memcpy(&maxPeak, &pkBits, sizeof(maxPeak));
    }
    double sr = gSampleRate;
    double bufMs = gBufferDuration * 1000.0;
    NSString *pName = gPortName[0] ? [NSString stringWithUTF8String:gPortName] : @"Speaker";
    NSString *pType = gPortType[0] ? [NSString stringWithUTF8String:gPortType] : @"Speaker";
    pthread_mutex_unlock(&gGlobalLock);

    NSMutableArray<NSNumber *> *dbfsArr = [NSMutableArray arrayWithCapacity:SHIM_AUDIO_MAX_CHANNELS];
    for (uint32_t c = 0u; c < SHIM_AUDIO_MAX_CHANNELS; c++) {
        [dbfsArr addObject:@(dbfsCopy[c])];
    }

    BOOL ios18 = NO;
    if (@available(iOS 18.0, *)) {
        ios18 = YES;
    }

    return @{
        @"spatial_mode": modeKey,
        @"head_tracking": @(ht),
        @"route_kind": @(shim_audio_route_name(rk)),
        @"port_name": pName ?: @"",
        @"port_type": pType ?: @"",
        @"hw_max_channels": @(maxHw),
        @"hw_out_channels": @(hwOut),
        @"sample_rate": @(sr),
        @"buffer_ms": @(bufMs),
        @"unit_active": @(unitActive),
        @"game_channels": @(gameCh),
        @"true_multichannel": @(trueMulti != 0),
        @"active_action": @(shim_audio_action_name((ShimAudioAction)act)),
        @"personalized_hrtf_active": @(persHRTF != 0),
        @"spatial_audio_capable": @(cap),
        @"ios18_head_tracking_supported": @(ios18),
        @"channel_dbfs": dbfsArr,
        @"active_channel_mask": @(activeMask),
        @"total_callbacks": @(totalCB),
        @"render_errors": @(renderErrs),
        @"nan_inf_samples": @(nanInf),
        @"clip_samples": @(clipCnt),
        @"silence_callbacks": @(silCB),
        @"underrun_gaps": @(underGaps),
        @"max_abs_peak": @(maxPeak),
    };
}

EXPORT NSString *ShimAudioSummary(void) {
    NSDictionary *t = ShimGetAudioTelemetry();
    NSString *mode = t[@"spatial_mode"] ?: @"auto";
    NSString *rk = t[@"route_kind"] ?: @"built_in";
    NSString *port = t[@"port_name"] ?: @"Audio";
    long maxCh = [t[@"hw_max_channels"] longValue];
    long gCh = [t[@"game_channels"] longValue];
    BOOL ht = [t[@"head_tracking"] boolValue];
    NSString *act = t[@"active_action"] ?: @"stereo_passthrough";
    if ([mode isEqualToString:@"off"]) {
        return [NSString stringWithFormat:@"%@ (2.0 Stereo)", port];
    }
    NSString *htStr = (ht && [rk isEqualToString:@"headphones"]) ? @" +HT" : @"";
    if (gCh > 0) {
        return [NSString stringWithFormat:@"%@ (%ldch->%@%@)", port, gCh, act, htStr];
    }
    return [NSString stringWithFormat:@"%@ (max %ldch, %@%@)", port, maxCh, rk, htStr];
}

EXPORT void ShimAudioNotifyActionButton(uint64_t nowMs) {
    uint64_t t = (nowMs != 0ULL) ? nowMs : ShimAudioMonotonicMs();
    atomic_store(&gLastActionButtonMs, t);
}

EXPORT int ShimAudioPollTransientImpulse(float *outIntensity, float *outSharpness) {
    if (atomic_exchange(&gTransientPending, 0) != 0) {
        uint32_t iBits = atomic_load(&gTransientIntensityBits);
        uint32_t sBits = atomic_load(&gTransientSharpnessBits);
        float iv = 0.0f, sv = 0.0f;
        memcpy(&iv, &iBits, sizeof(iv));
        memcpy(&sv, &sBits, sizeof(sv));
        if (outIntensity) *outIntensity = iv;
        if (outSharpness) *outSharpness = sv;
        return 1;
    }
    return 0;
}
