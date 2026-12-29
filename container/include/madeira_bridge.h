#ifndef MACHBOX_MADEIRA_BRIDGE_H
#define MACHBOX_MADEIRA_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MACHBOX_MADEIRA_ABI_VERSION 1
#define MACHBOX_MADEIRA_OK 0
#define MACHBOX_MADEIRA_ERR_VA_RESERVE -1
#define MACHBOX_MADEIRA_ERR_JIT_MISSING -2
#define MACHBOX_MADEIRA_ERR_PAYLOAD_MISSING -3
#define MACHBOX_MADEIRA_ERR_LAUNCH_FAILED -4

#define MACHBOX_MOUSE_EV_MOVE_ABS   0u
#define MACHBOX_MOUSE_EV_MOVE_REL   1u
#define MACHBOX_MOUSE_EV_LEFT_DOWN  2u
#define MACHBOX_MOUSE_EV_LEFT_UP    3u
#define MACHBOX_MOUSE_EV_RIGHT_DOWN 4u
#define MACHBOX_MOUSE_EV_RIGHT_UP   5u
#define MACHBOX_MOUSE_EV_WHEEL      6u

/* host_buttons extension bits; kept out of the uint16_t buttons ABI. */
#define MACHBOX_HOST_PAD_TOUCHPAD_LEFT  (1u << 0)
#define MACHBOX_HOST_PAD_TOUCHPAD_RIGHT (1u << 1)

typedef struct {
    uint16_t buttons;      /* XINPUT_GAMEPAD_* low 16 bits (ABI v0) */
    uint8_t left_trigger;  /* 0..255 */
    uint8_t right_trigger; /* 0..255 */
    int16_t lx, ly;        /* -32768..32767, +y is up */
    int16_t rx, ry;        /* -32768..32767, +y is up */
    uint8_t connected;     /* 1 = connected, 0 = disconnected */
    uint8_t host_buttons;  /* host-only extension: BB touchpad side clicks */
    uint8_t reserved[2];
} MachBoxGamepadState;

typedef struct {
    uint32_t struct_size;
    const char *exe_path;
    const char *working_dir;
    const char *wine_prefix_dir;
    const char *game_id;
    uint32_t target_fps_cap;
    bool low_memory_mode;   /* Automatically trims JIT pool and caps 30 FPS on <= 6 GB devices */
    bool shift_jis_locale;  /* Japanese Windows Shift-JIS locale compatibility */
    uint32_t touch_mouse_mode; /* MachBoxTouchMouseMode (0=DirectTap,1=Trackpad,2=Camera3D,3=Auto) */
} MachBoxMadeiraLaunchConfig;

uint32_t machbox_madeira_abi_version(void);
bool machbox_madeira_is_full_runtime(void);
int32_t machbox_madeira_reserve_early_va(uint64_t *reserved_bytes_out,
                                         char *err_buf,
                                         size_t err_buf_len);
int32_t machbox_madeira_adopt_early_va(uint64_t win_base,
                                       uint64_t win_size,
                                       uint64_t pool_base,
                                       uint64_t pool_size,
                                       uint64_t *reserved_bytes_out,
                                       char *err_buf,
                                       size_t err_buf_len);
int32_t machbox_madeira_launch_game(const MachBoxMadeiraLaunchConfig *cfg,
                                    char *err_buf,
                                    size_t err_buf_len);
void machbox_madeira_set_metal_layer(void *ca_metal_layer);
void machbox_madeira_set_screen_size(int32_t width, int32_t height);
void machbox_madeira_set_surface_frame(double win_x,
                                       double win_y,
                                       double win_w,
                                       double win_h,
                                       double game_x,
                                       double game_y,
                                       double game_w,
                                       double game_h);
typedef void (*MachBoxMadeiraTextInputCallback)(bool active, const char *reason, void *ctx);

void machbox_madeira_touch_event(int32_t kind, int32_t x, int32_t y);
int32_t machbox_madeira_set_touch_mouse_mode(uint32_t mode);
int32_t machbox_madeira_inject_mouse_event(uint32_t event_kind,
                                           int32_t x_norm_65535,
                                           int32_t y_norm_65535,
                                           uint32_t flags);
bool machbox_madeira_is_cursor_locked_for_3d(void);
void machbox_madeira_get_guest_size(int32_t *w_out, int32_t *h_out);
bool machbox_madeira_get_cursor_pos(int32_t *x_out, int32_t *y_out, int32_t *w_out, int32_t *h_out);
void machbox_madeira_key_event(int32_t vk, bool down);
void machbox_madeira_text_event(const char *utf8_text);
void machbox_madeira_inject_unicode_text(const uint16_t *utf16_chars, size_t count);
void machbox_madeira_set_text_input_callback(MachBoxMadeiraTextInputCallback cb, void *ctx);
bool machbox_madeira_is_running(void);
uint64_t machbox_madeira_frame_count(void);
void machbox_madeira_get_live_perf(float *fps_out, float *frame_ms_out);
void machbox_madeira_set_gamepad_state(int32_t slot, const MachBoxGamepadState *state);
void machbox_madeira_set_gamepad_enabled(bool enabled, bool dinput_enabled);
void machbox_madeira_set_rumble_enabled(bool enabled);
void machbox_madeira_bind_gamepad_slot(int32_t slot, void *gc_controller_ptr);
typedef void (*MachBoxMadeiraRumbleCallback)(int32_t slot, uint16_t left, uint16_t right, void *ctx);
void machbox_madeira_set_rumble_callback(MachBoxMadeiraRumbleCallback cb, void *ctx);

#ifdef __cplusplus
}
#endif

#endif /* MACHBOX_MADEIRA_BRIDGE_H */
