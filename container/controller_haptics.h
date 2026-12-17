// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, MCHapticsRouteMode) {
    MCHapticsRouteModeAuto = 0,
    MCHapticsRouteModeNative = 1,
    MCHapticsRouteModeAudio = 2,
    MCHapticsRouteModeOff = 3,
};

extern NSNotificationName const MCControllerHapticsDidChangeNotification;

@interface MCControllerHaptics : NSObject

+ (instancetype)shared;

@property (nonatomic, assign) MCHapticsRouteMode mode;
@property (nonatomic, assign) float strengthScale;
@property (nonatomic, readonly) BOOL hasExternalHaptics;
@property (nonatomic, readonly) BOOL isAlpsLinearDualChannel;
@property (nonatomic, readonly) BOOL hasActiveTapticEngine;
@property (nonatomic, readonly, copy) NSString *activeHardwareSummary;

- (void)reloadPreferences;
- (void)refreshTopology;

- (void)submitNativeLarge:(float)large small:(float)small;
- (void)submitNativeU8Large:(uint8_t)large small:(uint8_t)small;
- (void)submitAudioImpulseLow:(float)low high:(float)high;
- (void)submitAudioPCMFloat:(const float *)pcm frames:(int)frames channels:(int)channels sampleRate:(int)sampleRate;
- (void)submitAudioPCMS16:(const int16_t *)pcm frames:(int)frames channels:(int)channels sampleRate:(int)sampleRate;

/// Runs a 3-stage stereo self-test: Left low-freq thump -> Right high-freq crisp pulse -> Dual punch.
- (void)playStereoTestSequence;
- (void)playLeftMotorTestPulse;
- (void)playRightMotorTestPulse;
- (void)playDualVisceralTestPulse;
- (void)pauseForBackground;
- (void)resumeForForeground;

@end

#ifdef __cplusplus
extern "C" {
#endif

__attribute__((visibility("default"))) void machbox_haptics_submit_native_f32(float large, float small);
__attribute__((visibility("default"))) void machbox_haptics_submit_audio_impulse(float low, float high);
__attribute__((visibility("default"))) void machbox_haptics_submit_audio_pcm_f32(const float *pcm, int frames, int channels, int sample_rate);
__attribute__((visibility("default"))) void machbox_haptics_submit_audio_pcm_s16(const int16_t *pcm, int frames, int channels, int sample_rate);
__attribute__((visibility("default"))) bool machbox_haptics_has_external(void);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
