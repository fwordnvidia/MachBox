// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#include "include/runtime_control.h"
#include <string.h>

static uint32_t sanitize_fps(uint32_t fps) {
    if (fps == 0) return 60;
    return fps;
}

static float sanitize_scale(float s) {
    if (s <= 0.1f || s > 2.0f) return 1.0f;
    return s;
}

void machbox_thermal_guard_init(MachBoxThermalGuardState *st,
                                MachBoxEngineKind engine_kind,
                                uint32_t user_target_fps,
                                float user_render_scale,
                                bool guard_enabled) {
    if (!st) return;
    memset(st, 0, sizeof(*st));
    st->engine_kind = engine_kind;
    st->guard_enabled = guard_enabled;
    st->user_target_fps = sanitize_fps(user_target_fps);
    st->user_render_scale = sanitize_scale(user_render_scale);
    st->hysteresis_ms = MACHBOX_THERMAL_HYSTERESIS_MS;
    st->last_level = MB_THERMAL_NOMINAL;
    st->throttled = false;
    st->cooldown_start_ms = 0;
    st->effective_fps = st->user_target_fps;
    st->effective_scale = st->user_render_scale;
    st->suppress_heavy_sharpening = false;
}

void machbox_thermal_guard_set_user_target(MachBoxThermalGuardState *st,
                                           uint32_t user_target_fps,
                                           float user_render_scale,
                                           bool guard_enabled) {
    if (!st) return;
    st->user_target_fps = sanitize_fps(user_target_fps);
    st->user_render_scale = sanitize_scale(user_render_scale);
    st->guard_enabled = guard_enabled;
    machbox_thermal_guard_step(st, st->last_level, st->cooldown_start_ms);
}

static uint32_t min_u32(uint32_t a, uint32_t b) {
    return a < b ? a : b;
}

static float min_f32(float a, float b) {
    return a < b ? a : b;
}

void machbox_thermal_guard_step(MachBoxThermalGuardState *st,
                                MachBoxThermalLevel level,
                                uint64_t now_ms) {
    if (!st) return;
    st->last_level = level;

    if (!st->guard_enabled) {
        st->throttled = false;
        st->cooldown_start_ms = 0;
        st->effective_fps = st->user_target_fps;
        st->effective_scale = st->user_render_scale;
        st->suppress_heavy_sharpening = false;
        return;
    }

    if (level >= MB_THERMAL_CRITICAL) {
        st->throttled = true;
        st->cooldown_start_ms = 0;
        uint32_t crit_cap = (st->engine_kind == MB_ENGINE_X86_MADEIRA) ? 30u : 60u;
        st->effective_fps = min_u32(st->user_target_fps, crit_cap);
        st->effective_scale = min_f32(st->user_render_scale, 0.85f);
        st->suppress_heavy_sharpening = true;
        return;
    }

    if (level == MB_THERMAL_SERIOUS) {
        st->throttled = true;
        st->cooldown_start_ms = 0;
        st->effective_fps = min_u32(st->user_target_fps, 60u);
        st->effective_scale = st->user_render_scale;
        st->suppress_heavy_sharpening = false;
        return;
    }

    // Nominal or Fair
    if (st->throttled) {
        if (st->cooldown_start_ms == 0) {
            st->cooldown_start_ms = now_ms;
        }
        uint64_t elapsed = (now_ms >= st->cooldown_start_ms) ? (now_ms - st->cooldown_start_ms) : 0ULL;
        if (elapsed >= st->hysteresis_ms) {
            st->throttled = false;
            st->cooldown_start_ms = 0;
            st->effective_fps = st->user_target_fps;
            st->effective_scale = st->user_render_scale;
            st->suppress_heavy_sharpening = false;
        } else {
            // Keep throttled ceiling during hysteresis hold so FPS never bounces near threshold.
            uint32_t hold_cap = (st->effective_fps > 0 && st->effective_fps < 60u) ? st->effective_fps : 60u;
            st->effective_fps = min_u32(st->user_target_fps, hold_cap);
        }
        return;
    }

    st->effective_fps = st->user_target_fps;
    st->effective_scale = st->user_render_scale;
    st->suppress_heavy_sharpening = false;
}
