// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "bb_haptics.h"

#import <CoreHaptics/CoreHaptics.h>
#import <GameController/GameController.h>

@interface BBHapticsManager ()
@property (nonatomic, strong, nullable) CHHapticEngine *tapticEngine;
@property (nonatomic, strong, nullable) id<CHHapticAdvancedPatternPlayer> largePlayer;
@property (nonatomic, strong, nullable) id<CHHapticAdvancedPatternPlayer> smallPlayer;
@property (nonatomic, strong, nullable) GCController *boundController;
@property (nonatomic, strong, nullable) CHHapticEngine *gcEngine;
@property (nonatomic, strong, nullable) id<CHHapticAdvancedPatternPlayer> gcLargePlayer;
@property (nonatomic, strong, nullable) id<CHHapticAdvancedPatternPlayer> gcSmallPlayer;
@property (nonatomic, assign) BOOL enabledFlag;
@property (nonatomic, assign) BBHapticsMode modeValue;
@property (nonatomic, assign) BOOL inBackground;
@property (nonatomic, assign) BOOL engineStarted;
@property (nonatomic, assign) uint8_t lastLarge;
@property (nonatomic, assign) uint8_t lastSmall;
@end

@implementation BBHapticsManager

+ (instancetype)shared {
    static BBHapticsManager *s_shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_shared = [[BBHapticsManager alloc] init];
    });
    return s_shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _enabledFlag = YES;
        _modeValue = BBHapticsModeAuto;
    }
    return self;
}

- (void)setHapticsMode:(BBHapticsMode)mode {
    if (mode < BBHapticsModeAuto || mode > BBHapticsModeOff) mode = BBHapticsModeAuto;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.modeValue = mode;
        self.enabledFlag = (mode != BBHapticsModeOff);
        if (!self.enabledFlag) {
            [self stopAllPlayersLocked];
        }
    });
}

- (BBHapticsMode)hapticsMode {
    return self.modeValue;
}

- (BOOL)isEnabled {
    return self.enabledFlag;
}

- (BOOL)hasActiveTapticEngine {
    return self.tapticEngine != nil;
}

- (void)setEnabled:(BOOL)enabled {
    [self setHapticsMode:enabled ? (self.modeValue == BBHapticsModeOff ? BBHapticsModeAuto : self.modeValue) : BBHapticsModeOff];
}

- (void)stopAllPlayersLocked {
    NSError *err = nil;
    [self.largePlayer stopAtTime:CHHapticTimeImmediate error:&err];
    [self.smallPlayer stopAtTime:CHHapticTimeImmediate error:&err];
    [self.gcLargePlayer stopAtTime:CHHapticTimeImmediate error:&err];
    [self.gcSmallPlayer stopAtTime:CHHapticTimeImmediate error:&err];
    self.lastLarge = 0;
    self.lastSmall = 0;
}

- (nullable id<CHHapticAdvancedPatternPlayer>)makeContinuousPlayerForEngine:(CHHapticEngine *)engine
                                                                sharpness:(float)sharpness {
    if (!engine) return nil;
    CHHapticEventParameter *pInt = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:0.0f];
    CHHapticEventParameter *pShp = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:sharpness];
    CHHapticEvent *ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                                      parameters:@[pInt, pShp]
                                                    relativeTime:0.0
                                                        duration:300.0];
    NSError *err = nil;
    CHHapticPattern *pat = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:&err];
    if (!pat || err) return nil;
    return [engine createAdvancedPlayerWithPattern:pat error:&err];
}

- (BOOL)ensureTapticEngineReady {
    if (!CHHapticEngine.capabilitiesForHardware.supportsHaptics) return NO;
    if (!self.tapticEngine) {
        NSError *err = nil;
        CHHapticEngine *eng = [[CHHapticEngine alloc] initAndReturnError:&err];
        if (!eng || err) return NO;
        eng.playsHapticsOnly = YES;
        __weak typeof(self) weakSelf = self;
        eng.stoppedHandler = ^(CHHapticEngineStoppedReason reason) {
            (void)reason;
            dispatch_async(dispatch_get_main_queue(), ^{
                weakSelf.engineStarted = NO;
            });
        };
        eng.resetHandler = ^{
            dispatch_async(dispatch_get_main_queue(), ^{
                weakSelf.engineStarted = NO;
                weakSelf.largePlayer = nil;
                weakSelf.smallPlayer = nil;
            });
        };
        self.tapticEngine = eng;
    }
    if (!self.engineStarted) {
        NSError *err = nil;
        if (![self.tapticEngine startAndReturnError:&err] || err) return NO;
        self.engineStarted = YES;
    }
    if (!self.largePlayer) {
        self.largePlayer = [self makeContinuousPlayerForEngine:self.tapticEngine sharpness:0.15f];
    }
    if (!self.smallPlayer) {
        self.smallPlayer = [self makeContinuousPlayerForEngine:self.tapticEngine sharpness:0.75f];
    }
    return (self.largePlayer != nil && self.smallPlayer != nil);
}

- (BOOL)ensureControllerHapticsFor:(GCController *)gc {
    if (!gc || !gc.haptics) return NO;
    if (self.boundController != gc || !self.gcEngine) {
        self.boundController = gc;
        [self.gcEngine stopWithCompletionHandler:nil];
        self.gcLargePlayer = nil;
        self.gcSmallPlayer = nil;
        GCHapticsLocality loc = GCHapticsLocalityDefault;
        if ([gc.haptics.supportedLocalities containsObject:GCHapticsLocalityHandles]) {
            loc = GCHapticsLocalityHandles;
        }
        self.gcEngine = [gc.haptics createEngineWithLocality:loc];
        if (!self.gcEngine) return NO;
        self.gcEngine.playsHapticsOnly = YES;
        NSError *err = nil;
        if (![self.gcEngine startAndReturnError:&err] || err) {
            self.gcEngine = nil;
            return NO;
        }
        self.gcLargePlayer = [self makeContinuousPlayerForEngine:self.gcEngine sharpness:0.15f];
        self.gcSmallPlayer = [self makeContinuousPlayerForEngine:self.gcEngine sharpness:0.75f];
    }
    return (self.gcLargePlayer != nil && self.gcSmallPlayer != nil);
}

- (void)drivePlayer:(id<CHHapticAdvancedPatternPlayer>)player intensity:(float)intensity sharpness:(float)sharpness {
    if (!player) return;
    NSError *err = nil;
    if (intensity <= 0.01f) {
        [player stopAtTime:CHHapticTimeImmediate error:&err];
        return;
    }
    CHHapticDynamicParameter *pInt = [[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl value:intensity relativeTime:0.0];
    CHHapticDynamicParameter *pShp = [[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticSharpnessControl value:sharpness relativeTime:0.0];
    [player startAtTime:CHHapticTimeImmediate error:&err];
    [player sendParameters:@[pInt, pShp] atTime:CHHapticTimeImmediate error:&err];
}

- (void)applyMotorLarge:(uint8_t)large small:(uint8_t)small {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.enabledFlag || self.modeValue == BBHapticsModeOff || self.inBackground) {
            [self stopAllPlayersLocked];
            return;
        }
        self.lastLarge = large;
        self.lastSmall = small;
        const float boost = (self.modeValue == BBHapticsModeAudio) ? 1.15f : 1.0f;
        const float lVal = fminf(1.0f, ((float)large / 255.0f) * boost);
        const float sVal = fminf(1.0f, ((float)small / 255.0f) * boost);

        GCController *gc = GCController.current;
        if (self.modeValue != BBHapticsModeAudio && gc && [self ensureControllerHapticsFor:gc]) {
            [self drivePlayer:self.gcLargePlayer intensity:lVal sharpness:0.15f];
            [self drivePlayer:self.gcSmallPlayer intensity:sVal sharpness:0.75f];
            NSError *err = nil;
            [self.largePlayer stopAtTime:CHHapticTimeImmediate error:&err];
            [self.smallPlayer stopAtTime:CHHapticTimeImmediate error:&err];
            return;
        }
        if ([self ensureTapticEngineReady]) {
            const float sharpL = (self.modeValue == BBHapticsModeAudio) ? 0.28f : 0.15f;
            const float sharpS = (self.modeValue == BBHapticsModeAudio) ? 0.90f : 0.75f;
            [self drivePlayer:self.largePlayer intensity:lVal sharpness:sharpL];
            [self drivePlayer:self.smallPlayer intensity:sVal sharpness:sharpS];
        }
    });
}

- (void)playTestPulse {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.enabledFlag || self.inBackground) return;
        CHHapticEngine *eng = nil;
        GCController *gc = GCController.current;
        if (gc && [self ensureControllerHapticsFor:gc]) {
            eng = self.gcEngine;
        } else if ([self ensureTapticEngineReady]) {
            eng = self.tapticEngine;
        }
        if (!eng) return;
        CHHapticEventParameter *pInt = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:0.85f];
        CHHapticEventParameter *pShp = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0.45f];
        CHHapticEvent *ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                                          parameters:@[pInt, pShp]
                                                        relativeTime:0.0
                                                            duration:0.08];
        NSError *err = nil;
        CHHapticPattern *pat = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:&err];
        if (pat && !err) {
            id<CHHapticPatternPlayer> p = [eng createPlayerWithPattern:pat error:&err];
            [p startAtTime:CHHapticTimeImmediate error:&err];
        }
    });
}

- (void)pauseForBackground {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.inBackground = YES;
        [self stopAllPlayersLocked];
        [self.tapticEngine stopWithCompletionHandler:nil];
        [self.gcEngine stopWithCompletionHandler:nil];
        self.engineStarted = NO;
    });
}

- (void)resumeForForeground {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.inBackground = NO;
    });
}

@end

void BBMachBoxVibrationCallback(uint8_t large_motor, uint8_t small_motor, void * _Nullable userdata) {
    (void)userdata;
    [[BBHapticsManager shared] applyMotorLarge:large_motor small:small_motor];
}
