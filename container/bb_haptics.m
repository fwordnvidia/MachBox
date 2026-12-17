// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "bb_haptics.h"
#import "controller_haptics.h"

@implementation BBHapticsManager

+ (instancetype)shared {
    static BBHapticsManager *s_shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_shared = [[BBHapticsManager alloc] init];
    });
    return s_shared;
}

- (void)setHapticsMode:(BBHapticsMode)mode {
    if (mode < BBHapticsModeAuto || mode > BBHapticsModeOff) mode = BBHapticsModeAuto;
    MCHapticsRouteMode mapped = (MCHapticsRouteMode)mode;
    [MCControllerHaptics shared].mode = mapped;
}

- (BBHapticsMode)hapticsMode {
    return (BBHapticsMode)[MCControllerHaptics shared].mode;
}

- (BOOL)isEnabled {
    return [MCControllerHaptics shared].mode != MCHapticsRouteModeOff;
}

- (BOOL)hasActiveTapticEngine {
    MCControllerHaptics *h = [MCControllerHaptics shared];
    return h.hasExternalHaptics || h.hasActiveTapticEngine;
}

- (void)setEnabled:(BOOL)enabled {
    BBHapticsMode cur = [self hapticsMode];
    [self setHapticsMode:enabled ? (cur == BBHapticsModeOff ? BBHapticsModeAuto : cur) : BBHapticsModeOff];
}

- (void)applyMotorLarge:(uint8_t)large small:(uint8_t)small {
    [[MCControllerHaptics shared] submitNativeU8Large:large small:small];
}

- (void)playTestPulse {
    [[MCControllerHaptics shared] playStereoTestSequence];
}

- (void)pauseForBackground {
    [[MCControllerHaptics shared] pauseForBackground];
}

- (void)resumeForForeground {
    [[MCControllerHaptics shared] resumeForForeground];
}

@end

void BBMachBoxVibrationCallback(uint8_t large_motor, uint8_t small_motor, void * _Nullable userdata) {
    (void)userdata;
    [[MCControllerHaptics shared] submitNativeU8Large:large_motor small:small_motor];
}
