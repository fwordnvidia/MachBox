// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#include "include/madeira_bridge.h"

#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#ifndef CS_OPS_STATUS
#define CS_OPS_STATUS 0
#endif
#ifndef CS_DEBUGGED
#define CS_DEBUGGED 0x10000000U
#endif

static void *g_reserved_probe_addr = NULL;
static size_t g_reserved_probe_len = 0;

static void write_err(char *buf, size_t len, const char *msg) {
    if (!buf || len == 0 || !msg) return;
    snprintf(buf, len, "%s", msg);
}

static bool probe_cs_debugged(void) {
    typedef int (*csops_fn_t)(pid_t, unsigned int, void *, size_t);
    csops_fn_t fn = (csops_fn_t)dlsym(RTLD_DEFAULT, "csops");
    if (!fn) return false;
    uint32_t flags = 0;
    if (fn(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) != 0) {
        return false;
    }
    return (flags & CS_DEBUGGED) != 0;
}

uint32_t machbox_madeira_abi_version(void) {
    return MACHBOX_MADEIRA_ABI_VERSION;
}

bool machbox_madeira_is_full_runtime(void) {
    return false;
}

int32_t machbox_madeira_adopt_early_va(uint64_t win_base,
                                       uint64_t win_size,
                                       uint64_t pool_base,
                                       uint64_t pool_size,
                                       uint64_t *reserved_bytes_out,
                                       char *err_buf,
                                       size_t err_buf_len) {
    (void)win_base;
    (void)pool_base;
    uint64_t total = win_size + pool_size;
    if (total > 0) {
        if (reserved_bytes_out) *reserved_bytes_out = total;
        if (err_buf && err_buf_len > 0) err_buf[0] = '\0';
        return MACHBOX_MADEIRA_OK;
    }
    return machbox_madeira_reserve_early_va(reserved_bytes_out, err_buf, err_buf_len);
}

int32_t machbox_madeira_reserve_early_va(uint64_t *reserved_bytes_out,
                                         char *err_buf,
                                         size_t err_buf_len) {
    if (reserved_bytes_out) *reserved_bytes_out = 0;

    if (g_reserved_probe_addr && g_reserved_probe_len > 0) {
        munmap(g_reserved_probe_addr, g_reserved_probe_len);
        g_reserved_probe_addr = NULL;
        g_reserved_probe_len = 0;
    }

    const size_t candidates[] = {
        (size_t)64ULL * 1024ULL * 1024ULL,
        (size_t)16ULL * 1024ULL * 1024ULL,
        (size_t)4ULL * 1024ULL * 1024ULL,
    };

    for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
        size_t sz = candidates[i];
        void *p = mmap(NULL, sz, PROT_NONE, MAP_ANON | MAP_PRIVATE, -1, 0);
        if (p != MAP_FAILED) {
            g_reserved_probe_addr = p;
            g_reserved_probe_len = sz;
            if (reserved_bytes_out) *reserved_bytes_out = (uint64_t)sz;
            if (err_buf && err_buf_len > 0) err_buf[0] = '\0';
            return MACHBOX_MADEIRA_OK;
        }
    }

    write_err(err_buf, err_buf_len, "mmap(PROT_NONE, MAP_ANON) early VA probe failed");
    return MACHBOX_MADEIRA_ERR_VA_RESERVE;
}

int32_t machbox_madeira_launch_game(const MachBoxMadeiraLaunchConfig *cfg,
                                    char *err_buf,
                                    size_t err_buf_len) {
    uint32_t min_cfg_size = (uint32_t)(offsetof(MachBoxMadeiraLaunchConfig, shift_jis_locale) + sizeof(bool));
    if (!cfg || cfg->struct_size < min_cfg_size ||
        !cfg->exe_path || cfg->exe_path[0] == '\0') {
        write_err(err_buf, err_buf_len, "Invalid Madeira launch config: missing exe_path");
        return MACHBOX_MADEIRA_ERR_LAUNCH_FAILED;
    }

    if (access(cfg->exe_path, F_OK) != 0) {
        write_err(err_buf, err_buf_len, "Target Windows executable does not exist on disk");
        return MACHBOX_MADEIRA_ERR_LAUNCH_FAILED;
    }

    if (!probe_cs_debugged()) {
        write_err(err_buf, err_buf_len,
                  "JIT not active (CS_DEBUGGED == 0); attach StikDebug or wireless debugger before launching Madeira x86 games.");
        return MACHBOX_MADEIRA_ERR_JIT_MISSING;
    }

    write_err(err_buf, err_buf_len,
              "Madeira x86 runtime payload not bundled in this lightweight build; drop prebuilt Madeira bundle or build with --madeira-prebuilt");
    return MACHBOX_MADEIRA_ERR_PAYLOAD_MISSING;
}

void machbox_madeira_set_metal_layer(void *ca_metal_layer) {
    (void)ca_metal_layer;
}

void machbox_madeira_set_screen_size(int32_t width, int32_t height) {
    (void)width;
    (void)height;
}

void machbox_madeira_set_surface_frame(double win_x,
                                       double win_y,
                                       double win_w,
                                       double win_h,
                                       double game_x,
                                       double game_y,
                                       double game_w,
                                       double game_h) {
    (void)win_x; (void)win_y; (void)win_w; (void)win_h;
    (void)game_x; (void)game_y; (void)game_w; (void)game_h;
}

void machbox_madeira_touch_event(int32_t kind, int32_t x, int32_t y) {
    (void)kind;
    (void)x;
    (void)y;
}

static uint32_t g_stub_touch_mouse_mode = 0;
static int32_t g_stub_cursor_x = 640;
static int32_t g_stub_cursor_y = 360;

int32_t machbox_madeira_set_touch_mouse_mode(uint32_t mode) {
    if (mode > 3u) return -1;
    g_stub_touch_mouse_mode = mode;
    return MACHBOX_MADEIRA_OK;
}

int32_t machbox_madeira_inject_mouse_event(uint32_t event_kind,
                                           int32_t x_norm_65535,
                                           int32_t y_norm_65535,
                                           uint32_t flags) {
    (void)flags;
    if (event_kind > MACHBOX_MOUSE_EV_WHEEL) return -1;
    if (event_kind != MACHBOX_MOUSE_EV_MOVE_REL && event_kind != MACHBOX_MOUSE_EV_WHEEL) {
        int32_t nx = x_norm_65535 < 0 ? 0 : (x_norm_65535 > 65535 ? 65535 : x_norm_65535);
        int32_t ny = y_norm_65535 < 0 ? 0 : (y_norm_65535 > 65535 ? 65535 : y_norm_65535);
        g_stub_cursor_x = (int32_t)((double)nx * 1279.0 / 65535.0 + 0.5);
        g_stub_cursor_y = (int32_t)((double)ny * 719.0 / 65535.0 + 0.5);
    }
    return MACHBOX_MADEIRA_OK;
}

bool machbox_madeira_is_cursor_locked_for_3d(void) {
    (void)g_stub_touch_mouse_mode;
    return false;
}

void machbox_madeira_get_guest_size(int32_t *w_out, int32_t *h_out) {
    if (w_out) *w_out = 1280;
    if (h_out) *h_out = 720;
}

bool machbox_madeira_get_cursor_pos(int32_t *x_out, int32_t *y_out, int32_t *w_out, int32_t *h_out) {
    if (x_out) *x_out = g_stub_cursor_x;
    if (y_out) *y_out = g_stub_cursor_y;
    if (w_out) *w_out = 1280;
    if (h_out) *h_out = 720;
    return true;
}

void machbox_madeira_key_event(int32_t vk, bool down) {
    (void)vk;
    (void)down;
}

void machbox_madeira_text_event(const char *utf8_text) {
    (void)utf8_text;
}

void machbox_madeira_inject_unicode_text(const uint16_t *utf16_chars, size_t count) {
    (void)utf16_chars;
    (void)count;
}

void machbox_madeira_set_text_input_callback(MachBoxMadeiraTextInputCallback cb, void *ctx) {
    (void)cb;
    (void)ctx;
}

bool machbox_madeira_is_running(void) {
    return false;
}

uint64_t machbox_madeira_frame_count(void) {
    return 0;
}

void machbox_madeira_get_live_perf(float *fps_out, float *frame_ms_out) {
    if (fps_out) *fps_out = 0.0f;
    if (frame_ms_out) *frame_ms_out = 0.0f;
}

void machbox_madeira_set_gamepad_state(int32_t slot, const MachBoxGamepadState *state) {
    (void)slot;
    (void)state;
}

void machbox_madeira_set_gamepad_enabled(bool enabled, bool dinput_enabled) {
    (void)enabled;
    (void)dinput_enabled;
}

void machbox_madeira_set_rumble_enabled(bool enabled) {
    (void)enabled;
}

void machbox_madeira_bind_gamepad_slot(int32_t slot, void *gc_controller_ptr) {
    (void)slot;
    (void)gc_controller_ptr;
}

void machbox_madeira_set_rumble_callback(MachBoxMadeiraRumbleCallback cb, void *ctx) {
    (void)cb;
    (void)ctx;
}
