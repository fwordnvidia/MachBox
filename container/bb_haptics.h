// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface BBHapticsManager : NSObject

+ (instancetype)shared;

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
