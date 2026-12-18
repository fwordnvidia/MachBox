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
    BBProfileCpuModeForceJIT = 2,   /* Require active 10.7.0.2 WireGuard loopback / CS_DEBUGGED before launch */
};

typedef struct {
    BBProfilePreset preset;
    BBProfileCpuMode cpu_mode;
    uint32_t aspect_mode;          /* BB_MACHBOX_ASPECT_16_9 or BB_MACHBOX_ASPECT_AUTO */
    uint32_t render_width;
    uint32_t render_height;
    uint32_t output_width;
    uint32_t output_height;
    uint32_t effects_mask;         /* BB_MACHBOX_FX_* bitmask (bits 0..10) */
    int32_t touch_controls;        /* 0 or 1 */
    uint32_t hdr_mode;             /* BB_MACHBOX_HDR_* */
    uint32_t audio_mode;           /* BB_MACHBOX_AUDIO_* */
    int32_t haptics_enabled;       /* 0 or 1 (derived from haptics_mode != Off) */
    int32_t swap_ox;               /* 0 or 1 */
    int32_t metalfx_fi;            /* 0 or 1 (MetalFX 30->60 Frame Interpolation) */
    int32_t model_lod;             /* -2 (Ultra) .. 2 (Low), 0 default */
    int32_t fps_limit;             /* 30 (default), 60, or 1000 (unlimited -> 0) */
    uint32_t haptics_mode;         /* BBHapticsMode: 0=Auto, 1=Native, 2=Audio, 3=Off */
    int32_t show_debug_imgui_btn;  /* 0 default (hidden), 1 shown */
    int32_t show_fps_bar;          /* 0 hidden, 1 MachBox top FPS/status bar (default) */
} BBMachBoxProfile;

/* Resolve active profile from <dataDir>/machbox_bb_profile.json (enforcing <4.5 GiB safe lock). */
void BBMachBoxLoadProfile(NSString *dataDir, BOOL highMemoryAvailable, BBMachBoxProfile *outProfile);

/* Persist active profile atomically to <dataDir>/machbox_bb_profile.json. */
BOOL BBMachBoxSaveProfile(NSString *dataDir, const BBMachBoxProfile *profile);

/* Single canonical profile path shared by launcher, Control Center and in-game HUD. */
NSString * _Nullable BBMachBoxProfilePath(NSString * _Nullable dataDir);

/* Game title / CUSA / APP_VER line, e.g. "CUSA03173 · v01.09". */
NSString *BBMachBoxGameInfoLine(NSString *dataDir);

/* Builds a ZIP of <dataDir>/user/savedata and presents UIActivityViewController. */
BOOL BBMachBoxShareSaves(UIViewController *presenter, NSString *dataDir, UIView * _Nullable anchor, NSError * _Nullable * _Nullable outError);

/* Compute exact render/output dimensions for a preset + aspect mode. */
void BBMachBoxComputeDimensions(BBProfilePreset preset,
                                uint32_t aspectMode,
                                uint32_t *outRenderW,
                                uint32_t *outRenderH,
                                uint32_t *outOutputW,
                                uint32_t *outOutputH);

/* Query current & potential EDR headroom from active scene screen (defaults 1.0 if SDR). */
void BBMachBoxQueryScreenEDR(UIWindowScene * _Nullable scene, float * _Nullable outCurrent, float * _Nullable outPotential);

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
                   setHdrFn:(nullable bb_machbox_set_hdr_config_fn)setHdrFn
             setAudioModeFn:(nullable bb_machbox_set_audio_mode_fn)setAudioModeFn
                setSwapOxFn:(nullable bb_machbox_set_swap_ox_fn)setSwapOxFn
      audioRouteMaxChannels:(uint32_t)routeMaxCh
    audioModeChangedHandler:(nullable void (^)(uint32_t audioMode))audioHandler
      hapticsToggledHandler:(nullable void (^)(BOOL enabled))hapticsHandler
             restartHandler:(dispatch_block_t)restartHandler
                exitHandler:(dispatch_block_t)exitHandler;

- (void)updateAudioRouteMaxChannels:(uint32_t)routeMaxCh;
- (void)configureV5WithTelemetryV5Fn:(nullable bb_machbox_get_telemetry_v5_fn)telemetryV5Fn
                      setMetalFxFiFn:(nullable bb_machbox_set_metalfx_fi_fn)setMetalFxFiFn
                       setEffectsV5Fn:(nullable bb_machbox_set_live_effects_v5_fn)setEffectsV5Fn
                   submitTextPromptFn:(nullable bb_machbox_submit_text_prompt_fn)submitTextPromptFn;
- (void)presentNativeTextPromptWithActive:(BOOL)active
                                   prompt:(nullable NSString *)prompt
                              initialText:(nullable NSString *)initialText;
- (void)detach;

@end

/* Localized short label helper for preset/CPU mode. */
NSString *BBMachBoxPresetDisplayTitle(BBProfilePreset preset, BOOL highMemoryAvailable);
NSString *BBMachBoxCpuModeShortTitle(BBProfileCpuMode mode);

/* Pre-launch Bloodborne Control Center modal sheet from game library menu / inspector. */
void BBMachBoxPresentProfileSheet(UIViewController *presenter,
                                  NSString *dataDir,
                                  BOOL highMemoryAvailable,
                                  dispatch_block_t _Nullable onSaved);

NS_ASSUME_NONNULL_END
