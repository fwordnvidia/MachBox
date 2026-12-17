// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, BBHapticsMode) {
    BBHapticsModeAuto = 0,
    BBHapticsModeNative = 1,
    BBHapticsModeAudio = 2,
    BBHapticsModeOff = 3,
};

@interface BBHapticsManager : NSObject

+ (instancetype)shared;

- (void)setHapticsMode:(BBHapticsMode)mode;
- (BBHapticsMode)hapticsMode;
- (void)setEnabled:(BOOL)enabled;
- (BOOL)isEnabled;
- (BOOL)hasActiveTapticEngine;

- (void)applyMotorLarge:(uint8_t)large small:(uint8_t)small;
- (void)playTestPulse;
- (void)pauseForBackground;
- (void)resumeForForeground;

@end

void BBMachBoxVibrationCallback(uint8_t large_motor, uint8_t small_motor, void * _Nullable userdata);

NS_ASSUME_NONNULL_END
