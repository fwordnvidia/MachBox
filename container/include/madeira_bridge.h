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

typedef struct {
    uint32_t struct_size;
    const char *exe_path;
    const char *working_dir;
    const char *wine_prefix_dir;
    const char *game_id;
    uint32_t target_fps_cap;
    bool low_memory_mode;   /* Automatically trims JIT pool and caps 30 FPS on <= 6 GB devices */
    bool shift_jis_locale;  /* Japanese Windows Shift-JIS locale compatibility */
} MachBoxMadeiraLaunchConfig;

uint32_t machbox_madeira_abi_version(void);
bool machbox_madeira_is_full_runtime(void);
int32_t machbox_madeira_reserve_early_va(uint64_t *reserved_bytes_out,
                                         char *err_buf,
                                         size_t err_buf_len);
int32_t machbox_madeira_launch_game(const MachBoxMadeiraLaunchConfig *cfg,
                                    char *err_buf,
                                    size_t err_buf_len);
void machbox_madeira_set_metal_layer(void *ca_metal_layer);
void machbox_madeira_set_screen_size(int32_t width, int32_t height);
typedef void (*MachBoxMadeiraTextInputCallback)(bool active, const char *reason, void *ctx);

void machbox_madeira_touch_event(int32_t kind, int32_t x, int32_t y);
void machbox_madeira_key_event(int32_t vk, bool down);
void machbox_madeira_text_event(const char *utf8_text);
void machbox_madeira_set_text_input_callback(MachBoxMadeiraTextInputCallback cb, void *ctx);
bool machbox_madeira_is_running(void);

#ifdef __cplusplus
}
#endif

#endif /* MACHBOX_MADEIRA_BRIDGE_H */
