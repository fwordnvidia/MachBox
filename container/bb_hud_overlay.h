// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <UIKit/UIKit.h>
#include "include/bb_machbox_bridge.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, BBProfilePreset) {
    BBProfilePresetLow1080 = 0,    /* 640x360 -> MetalFX 1920x1080 (A19 Pro natively supports 3.0x) */
    BBProfilePresetBal1080 = 1,    /* 960x540 -> MetalFX 1920x1080 (high-mem default) */
    BBProfilePresetRet1260 = 2,    /* 1124x632 -> MetalFX 2240x1260 (4px aligned) */
    BBProfilePresetCompat540 = 3,  /* 640x360 -> MetalFX 960x540 (High-FPS 540p / <4.5 GiB compat) */
};

typedef NS_ENUM(NSInteger, BBProfileCpuMode) {
    BBProfileCpuModePureStatic = 0, /* BB_CPU_JIT=0 (instant boot, zero handshake) */
    BBProfileCpuModeAutoJIT = 1,    /* Seamless same-PID handshake -> hybrid ARM64 JIT, silent fallback */
};

typedef struct {
    BBProfilePreset preset;
    BBProfileCpuMode cpu_mode;
    uint32_t aspect_mode;          /* BB_MACHBOX_ASPECT_16_9 or BB_MACHBOX_ASPECT_AUTO */
    uint32_t render_width;
    uint32_t render_height;
    uint32_t output_width;
    uint32_t output_height;
    uint32_t effects_mask;         /* BB_MACHBOX_FX_* bitmask */
    int32_t touch_controls;        /* 0 or 1 */
} BBMachBoxProfile;

/* Resolve active profile from <dataDir>/machbox_bb_profile.json (enforcing <4.5 GiB safe lock). */
void BBMachBoxLoadProfile(NSString *dataDir, BOOL highMemoryAvailable, BBMachBoxProfile *outProfile);

/* Persist active profile atomically to <dataDir>/machbox_bb_profile.json. */
BOOL BBMachBoxSaveProfile(NSString *dataDir, const BBMachBoxProfile *profile);

/* Compute exact render/output dimensions for a preset + aspect mode. */
void BBMachBoxComputeDimensions(BBProfilePreset preset,
                                uint32_t aspectMode,
                                uint32_t *outRenderW,
                                uint32_t *outRenderH,
                                uint32_t *outOutputW,
                                uint32_t *outOutputH);

/* Attach unified floating capsule + Bloodborne Retina control center overlay onto windowScene. */
@interface BBMachBoxHUDController : NSObject

+ (instancetype)shared;

- (void)attachToWindowScene:(UIWindowScene *)scene
                    dataDir:(NSString *)dataDir
        highMemoryAvailable:(BOOL)highMem
              activeProfile:(const BBMachBoxProfile *)profile
                telemetryFn:(nullable bb_machbox_get_telemetry_fn)telemetryFn
               setEffectsFn:(nullable bb_machbox_set_live_effects_fn)setEffectsFn
               sendActionFn:(nullable bb_machbox_send_action_fn)sendActionFn
             restartHandler:(dispatch_block_t)restartHandler
                exitHandler:(dispatch_block_t)exitHandler;

- (void)detach;

@end

/* Pre-launch Bloodborne Retina profile configuration sheet from game library menu. */
void BBMachBoxPresentProfileSheet(UIViewController *presenter,
                                  NSString *dataDir,
                                  BOOL highMemoryAvailable,
                                  dispatch_block_t _Nullable onSaved);

NS_ASSUME_NONNULL_END
