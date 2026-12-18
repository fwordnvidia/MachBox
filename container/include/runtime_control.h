// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#ifndef MACHBOX_RUNTIME_CONTROL_H
#define MACHBOX_RUNTIME_CONTROL_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MACHBOX_RUNTIME_CTRL_ABI_VERSION 1
#define MACHBOX_THERMAL_HYSTERESIS_MS 15000ULL

typedef enum {
    MB_THERMAL_NOMINAL = 0,
    MB_THERMAL_FAIR = 1,
    MB_THERMAL_SERIOUS = 2,
    MB_THERMAL_CRITICAL = 3
} MachBoxThermalLevel;

typedef enum {
    MB_ENGINE_LAUNCHER = 0,
    MB_ENGINE_ARM = 1,
    MB_ENGINE_X86_MADEIRA = 2,
    MB_ENGINE_BB = 3
} MachBoxEngineKind;

typedef enum {
    MB_TOUCH_MOUSE_DIRECT_TAP = 0,    /* UI: "点哪点哪" (default) */
    MB_TOUCH_MOUSE_TRACKPAD_DRAG = 1, /* UI: "拖动光标" */
    MB_TOUCH_MOUSE_CAMERA_3D = 2,     /* UI: "3D转视角" */
    MB_TOUCH_MOUSE_AUTO = 3           /* UI: "自动" */
} MachBoxTouchMouseMode;

/// Pure-C thermal hysteresis state machine shared across ARM and x86_madeira modes.
typedef struct {
    MachBoxEngineKind engine_kind;
    bool guard_enabled;
    uint32_t user_target_fps;
    float user_render_scale;
    uint64_t hysteresis_ms;

    MachBoxThermalLevel last_level;
    bool throttled;
    uint64_t cooldown_start_ms;

    uint32_t effective_fps;
    float effective_scale;
    bool suppress_heavy_sharpening;
} MachBoxThermalGuardState;

void machbox_thermal_guard_init(MachBoxThermalGuardState *st,
                                MachBoxEngineKind engine_kind,
                                uint32_t user_target_fps,
                                float user_render_scale,
                                bool guard_enabled);

void machbox_thermal_guard_set_user_target(MachBoxThermalGuardState *st,
                                           uint32_t user_target_fps,
                                           float user_render_scale,
                                           bool guard_enabled);

/// Advances the hysteresis state machine given the current thermal level & monotonic clock (ms).
void machbox_thermal_guard_step(MachBoxThermalGuardState *st,
                                MachBoxThermalLevel level,
                                uint64_t now_ms);

/// Shared C control block pushed across `shim_loader.m` -> `libMachBoxShim.dylib` via `dlsym`
/// (zero hard link from `MacContainer`).
typedef struct {
    uint32_t abi_version;
    uint32_t struct_size;
    MachBoxEngineKind engine_kind;
    uint32_t effective_fps_cap;
    uint32_t render_scale_permille;     /* 1000 = 1.00, 850 = 0.85 */
    bool suppress_heavy_sharpening;
    MachBoxThermalLevel thermal_level;
    bool thermal_guard_enabled;
    bool auto_hdr_enabled;
    uint32_t rcas_level;                /* 0=off, 1=medium, 2=high */
    bool audio_haptics_enabled;
    MachBoxTouchMouseMode touch_mouse_mode;
    bool show_touch_pill;
} MachBoxRuntimeControlBlock;

#ifdef __cplusplus
}
#endif

#endif /* MACHBOX_RUNTIME_CONTROL_H */
