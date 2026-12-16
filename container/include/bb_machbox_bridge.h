#ifndef BB_MACHBOX_BRIDGE_H
#define BB_MACHBOX_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define BB_MACHBOX_ABI_VERSION 4u

#define BB_MACHBOX_OK               0
#define BB_MACHBOX_ERR_INVALID_ARG -1
#define BB_MACHBOX_ERR_VA_MISSING  -2
#define BB_MACHBOX_ERR_RECOMP_LOAD -3
#define BB_MACHBOX_ERR_GAME_START  -4

#define BB_MACHBOX_EVENT_EXIT       1
#define BB_MACHBOX_EVENT_RESTART    2

#define BB_MACHBOX_FLAG_HIGH_MEM_PROFILE (1u << 0)
#define BB_MACHBOX_FLAG_NO_LANDSCAPE     (1u << 1)

#define BB_MACHBOX_ASPECT_16_9           0u
#define BB_MACHBOX_ASPECT_AUTO           1u

#define BB_MACHBOX_FX_CA                 (1u << 0)
#define BB_MACHBOX_FX_MOTION_BLUR        (1u << 1)
#define BB_MACHBOX_FX_DOF                (1u << 2)
#define BB_MACHBOX_FX_SSAO               (1u << 3)
#define BB_MACHBOX_FX_DYNAMIC_SHADOWS    (1u << 4)
#define BB_MACHBOX_FX_SHARPEN            (1u << 5)

#define BB_MACHBOX_ACTION_TOGGLE_ENGINE_MENU 1
#define BB_MACHBOX_ACTION_TOUCH_HIDE         2
#define BB_MACHBOX_ACTION_TOUCH_SHOW         3
#define BB_MACHBOX_ACTION_TOUCH_AUTO         4

#define BB_MACHBOX_HDR_OFF               0u
#define BB_MACHBOX_HDR_NHDR              1u
#define BB_MACHBOX_HDR_PUMBO             2u
#define BB_MACHBOX_HDR_BT2446A           3u

#define BB_MACHBOX_AUDIO_STEREO          0u
#define BB_MACHBOX_AUDIO_SPATIAL_7_1     1u

typedef void (*bb_machbox_lifecycle_cb)(int event_code, int exit_status, void *userdata);
typedef void (*bb_machbox_vibration_cb)(uint8_t large_motor, uint8_t small_motor, void *userdata);

struct bb_machbox_launch_config {
    uint32_t struct_size;
    uint32_t flags;

    const char *game_dir;          /* PS4 CUSA03173 app0 dir (contains eboot.bin & dvdroot) */
    const char *data_dir;          /* Host working/Documents dir (bbport.ini, temp) */
    const char *user_dir;          /* Save & GPU user dir (NULL -> <data_dir>/user) */
    const char *patches_xml_path;  /* Optional Bloodborne.xml path */
    const char *recomp_dylib_path; /* Optional if preloaded via bb_machbox_preload_recomp */

    uint32_t render_width;         /* 0 -> 640 (iPhone Air safe default) */
    uint32_t render_height;        /* 0 -> 360 (iPhone Air safe default) */
    uint32_t output_width;         /* 0 -> 960 (MetalFX target width) */
    uint32_t output_height;        /* 0 -> 540 (MetalFX target height) */

    uint32_t fps_limit;            /* 0 -> 30 */
    uint32_t dmem_mb;              /* 0 -> 4608 */
    uint32_t dmem_extra_mb;        /* 0 -> 0 */

    int32_t touch_controls;        /* <0 -> unset/auto, 0 -> disabled, >0 -> enabled */
    uint32_t metal_archive;        /* 0 -> BB_METAL_ARCHIVE=0 (default), 1 -> enabled */

    bb_machbox_lifecycle_cb lifecycle_cb;
    void *lifecycle_userdata;

    /* ABI v2 extensions (gated by struct_size >= offsetof(..., show_native_fps) + ...) */
    uint32_t aspect_mode;          /* BB_MACHBOX_ASPECT_16_9 (0) or BB_MACHBOX_ASPECT_AUTO (1) */
    int32_t show_native_fps;       /* 0 -> hidden under MachBox HUD (default), >0 -> show */
    uint32_t initial_effects_valid;/* 1 -> apply initial_effects_mask to bbport.ini at boot */
    uint32_t initial_effects_mask; /* bitmask of BB_MACHBOX_FX_* */

    /* ABI v3 extension */
    uint32_t cpu_jit_mode;         /* 0 -> pure static (BB_CPU_JIT=0), 1 -> hybrid JIT when CS_DEBUGGED */

    /* ABI v4 extensions */
    uint32_t hdr_mode;             /* BB_MACHBOX_HDR_* */
    float edr_current;
    float edr_potential;
    uint32_t audio_mode;           /* BB_MACHBOX_AUDIO_* */
    uint32_t audio_route_max_ch;   /* AVAudioSession maximumOutputNumberOfChannels */
    uint32_t swap_ox;              /* 0 -> standard, 1 -> swap Circle/Cross */
    bb_machbox_vibration_cb vibration_cb;
    void *vibration_userdata;
};

struct bb_machbox_telemetry {
    uint32_t struct_size;
    float fps;
    float frame_ms_avg;
    float frame_ms_p50;
    float frame_ms_p95;
    uint32_t metal_allocated_mb;
    uint32_t render_width;
    uint32_t render_height;
    uint32_t output_width;
    uint32_t output_height;
    int32_t thermal_state; /* 0 nominal, 1 fair, 2 serious, 3 critical, -1 unknown */
    float die_temp_c;

    /* ABI v3 telemetry extensions */
    int32_t cpu_jit_active;          /* 1 if bbcpu arm64 JIT active, 0 if pure static/interp */
    uint32_t jit_blocks;             /* translated arm64 JIT blocks */
    uint32_t jit_pool_used_kb;       /* committed JIT pool KiB */
    uint32_t translator_calls_per_sec; /* recomp -> translator calls/s */

    /* ABI v4 telemetry extensions */
    uint32_t hdr_mode_active;        /* currently engaged HDR mode (0 if SDR/headroom<=1.05) */
    uint32_t audio_channels_active;  /* active host output channels (2 or 8) */
    uint64_t jit_link_patches;       /* link_exit patches committed */
    uint64_t jit_link_skips;         /* link_exit fast skips (already linked) */
    uint64_t jit_invalidations;      /* bbcpu_invalidate calls */
};

struct bb_machbox_effects_config {
    uint32_t struct_size;
    int32_t chromatic_aberration; /* <0 leave unchanged, 0 off, 1 on */
    int32_t motion_blur;
    int32_t dof;
    int32_t ssao;
    int32_t dynamic_shadows;
    int32_t sharpen;
};

uint32_t bb_machbox_abi_version(void);

/* Verifies constructor(101) locked [0x7000000000, 0x7180000000) (6 GiB). */
int bb_machbox_check_early_va(uint64_t *out_base, uint64_t *out_size);

/* Pre-loads librecomp.dylib via realpath with RTLD_NOW | RTLD_LOCAL and sets BB_RECOMP_LIB. */
int bb_machbox_preload_recomp(const char *recomp_dylib_realpath, char *err_buf, size_t err_len);

/* Configures runtime/GPU defaults, switches scene to landscape, and starts bb_probe_main on the main runloop. */
int bb_machbox_start_game(const struct bb_machbox_launch_config *cfg);

/* ABI v2 runtime telemetry, live post-processing toggle, and engine UI/touch action helpers. */
int bb_machbox_get_telemetry(struct bb_machbox_telemetry *out);
int bb_machbox_set_live_effects(const struct bb_machbox_effects_config *fx);
int bb_machbox_send_action(int action);

/* ABI v3: Pre-allocate & validate iOS TXM dual-mapped JIT pool (clamped [4, 32] MiB). */
int bb_machbox_prepare_jit_pool(uint32_t pool_mb, uint64_t *out_rx, uint64_t *out_rw, uint64_t *out_size);
void bb_machbox_latch_static_cpu(void);

/* ABI v4: Auto HDR, 7.1 spatial audio, O/X button swap, and CoreHaptics bridge controls. */
int bb_machbox_set_hdr_config(uint32_t hdr_mode, float current_edr, float potential_edr);
int bb_machbox_set_audio_mode(uint32_t spatial_7_1, uint32_t route_max_ch);
int bb_machbox_set_swap_ox(int enabled);
int bb_machbox_set_vibration_cb(bb_machbox_vibration_cb cb, void *userdata);

typedef uint32_t (*bb_machbox_abi_version_fn)(void);
typedef int (*bb_machbox_check_early_va_fn)(uint64_t *out_base, uint64_t *out_size);
typedef int (*bb_machbox_preload_recomp_fn)(const char *recomp_dylib_realpath, char *err_buf, size_t err_len);
typedef int (*bb_machbox_start_game_fn)(const struct bb_machbox_launch_config *cfg);
typedef int (*bb_machbox_get_telemetry_fn)(struct bb_machbox_telemetry *out);
typedef int (*bb_machbox_set_live_effects_fn)(const struct bb_machbox_effects_config *fx);
typedef int (*bb_machbox_send_action_fn)(int action);
typedef int (*bb_machbox_prepare_jit_pool_fn)(uint32_t pool_mb, uint64_t *out_rx, uint64_t *out_rw, uint64_t *out_size);
typedef void (*bb_machbox_latch_static_cpu_fn)(void);
typedef int (*bb_machbox_set_hdr_config_fn)(uint32_t hdr_mode, float current_edr, float potential_edr);
typedef int (*bb_machbox_set_audio_mode_fn)(uint32_t spatial_7_1, uint32_t route_max_ch);
typedef int (*bb_machbox_set_swap_ox_fn)(int enabled);
typedef int (*bb_machbox_set_vibration_cb_fn)(bb_machbox_vibration_cb cb, void *userdata);

#ifdef __cplusplus
}
#endif

#endif /* BB_MACHBOX_BRIDGE_H */
