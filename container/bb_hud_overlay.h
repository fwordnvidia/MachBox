// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <UIKit/UIKit.h>
#include "include/bb_machbox_bridge.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, BBProfilePreset) {
    BBProfilePresetLow1080 = 0,    /* 640x360 -> MetalFX 1920x1080 (A19 Pro natively supports 3.0x) */
    BBProfilePresetBal1080 = 1,    /* 960x540 -> MetalFX 1920x1080 (2.0x clarity tier) */
    BBProfilePresetRet1260 = 2,    /* 1124x632 -> MetalFX 2240x1260 (4px aligned) */
    BBProfilePresetCompat540 = 3,  /* 640x360 -> MetalFX 960x540 (High-FPS 540p / <4.5 GiB compat) */
    BBProfilePresetHigh1080 = 4,   /* 1280x720 -> MetalFX 1920x1080 (1.5x HD tier) */
    BBProfilePresetNative1080 = 5, /* 1920x1080 -> 1920x1080 (clamped 1916x1076->1920x1080 for MetalFX) */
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
    int32_t fps_limit;             /* 24, 30, 60, or 1000 (unlimited -> 0) */
    uint32_t haptics_mode;         /* BBHapticsMode: 0=Auto, 1=Native, 2=Audio, 3=Off */
    int32_t show_debug_imgui_btn;  /* 0 default (hidden), 1 shown */
    int32_t show_fps_bar;          /* 0 hidden, 1 MachBox top FPS/status bar (default) */
    int32_t low_physics;           /* 0 or 1: non-asset "Lower object/corpse physics" patch (next boot) */
    int32_t cas_sharpen;           /* v0.8.0 Bone 2: 0..100 (default 45 on upscaled <1080p, 0 on native) */
    int32_t auto_hide_vpad;        /* 0 or 1: auto-hide on-screen vpad when physical controller connects (default 1) */
    float vpad_opacity;            /* 0.0 (true blind-touch) .. 1.0 (default 0.75) */
    float vpad_global_scale;       /* 0.60 .. 1.50 (default 1.0) */
} BBMachBoxProfile;

/* Hardware-aware explicit 720p eligibility thresholds:
 * - Always allowed when os_proc_available_memory() >= 4608 MiB.
 * - On >= 7500 MiB RAM + >= 4 P-core devices (e.g. 8 GB iPad Pro M2), explicit 720p
 *   (high_1080 or custom up to 1280x720 -> 1920x1080) is allowed when live available
 *   memory >= 3276 MiB; otherwise *outMemGuardClamped is set to YES. */
#define BB_MACHBOX_HIGH_MEM_AVAIL_BYTES     (4608ULL << 20)
#define BB_MACHBOX_EXPLICIT_720P_PHYS_BYTES (7500ULL << 20)
#define BB_MACHBOX_EXPLICIT_720P_PERF_CORES 4
#define BB_MACHBOX_EXPLICIT_720P_MIN_AVAIL  (3276ULL << 20)

/* Pure decision helper for explicit 720p eligibility on high-RAM >=4P-core devices. */
BOOL BBMachBoxExplicit720pEligible(uint64_t physMemBytes,
                                  int perfCoreCount,
                                  uint64_t availBytes,
                                  BOOL * _Nullable outMemGuardClamped);

/* Query physical RAM, performance core count (hw.perflevel0.physicalcpu fallback hw.physicalcpu),
 * and live os_proc_available_memory(). */
void BBMachBoxQueryHardwareMemoryContext(uint64_t * _Nullable outPhysMemBytes,
                                         int * _Nullable outPerfCoreCount,
                                         uint64_t * _Nullable outAvailBytes);

/* Apply explicit 720p / 8 GB iPad Auto policy onto a profile loaded with highMemoryAvailable=NO.
 * Preserves conservative Auto defaults (bal_1080 on eligible 8 GB iPad, compat_540 otherwise),
 * honors explicit high_1080 / custom up to 1280x720 -> 1920x1080 when eligible, and clamps with
 * a [BB_MEM_GUARD] log when live available memory falls below 3276 MiB on >=7.5 GiB >=4P devices. */
BOOL BBMachBoxApplyExplicit720pPolicy(NSString *dataDir,
                                     uint64_t physMemBytes,
                                     int perfCoreCount,
                                     uint64_t availBytes,
                                     BOOL isPad,
                                     BBMachBoxProfile *inOutProfile,
                                     BOOL * _Nullable outExplicit720pGranted,
                                     BOOL * _Nullable outMemGuardClamped);

/* Convenience wrapper combining BBMachBoxLoadProfile + BBMachBoxApplyExplicit720pPolicy. */
void BBMachBoxLoadProfileWithMemoryContext(NSString *dataDir,
                                           BOOL highMemoryAvailable,
                                           uint64_t physMemBytes,
                                           int perfCoreCount,
                                           uint64_t availBytes,
                                           BBMachBoxProfile *outProfile,
                                           BOOL * _Nullable outExplicit720pGranted,
                                           BOOL * _Nullable outMemGuardClamped);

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

/* Global auto-hide virtual pad when physical controller is connected (default YES). */
extern NSString *const MCAutoHideVirtualPadDefaultsKey;
BOOL MCAutoHideVirtualPadEnabled(void);
void MCSetAutoHideVirtualPadEnabled(BOOL enabled);
BOOL MCHasPhysicalControllerConnected(void);
NSString * _Nullable MCPrimaryPhysicalControllerName(void);
void MCSetSimulatedPhysicalControllerName(NSString * _Nullable name);

/* Localized short label helper for preset/CPU mode. */
NSString *BBMachBoxPresetDisplayTitle(BBProfilePreset preset, BOOL highMemoryAvailable);
NSString *BBMachBoxCpuModeShortTitle(BBProfileCpuMode mode);
NSString *BBMachBoxCurrentGpuFamily(void);
NSString *BBMachBoxEngineBuildId(void);

NS_ASSUME_NONNULL_END
