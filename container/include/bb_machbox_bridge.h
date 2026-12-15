#ifndef BB_MACHBOX_BRIDGE_H
#define BB_MACHBOX_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define BB_MACHBOX_ABI_VERSION 1u

#define BB_MACHBOX_OK               0
#define BB_MACHBOX_ERR_INVALID_ARG -1
#define BB_MACHBOX_ERR_VA_MISSING  -2
#define BB_MACHBOX_ERR_RECOMP_LOAD -3
#define BB_MACHBOX_ERR_GAME_START  -4

#define BB_MACHBOX_EVENT_EXIT       1
#define BB_MACHBOX_EVENT_RESTART    2

#define BB_MACHBOX_FLAG_HIGH_MEM_PROFILE (1u << 0)
#define BB_MACHBOX_FLAG_NO_LANDSCAPE     (1u << 1)

typedef void (*bb_machbox_lifecycle_cb)(int event_code, int exit_status, void *userdata);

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
};

uint32_t bb_machbox_abi_version(void);

/* Verifies constructor(101) locked [0x7000000000, 0x7180000000) (6 GiB). */
int bb_machbox_check_early_va(uint64_t *out_base, uint64_t *out_size);

/* Pre-loads librecomp.dylib via realpath with RTLD_NOW | RTLD_LOCAL and sets BB_RECOMP_LIB. */
int bb_machbox_preload_recomp(const char *recomp_dylib_realpath, char *err_buf, size_t err_len);

/* Configures runtime/GPU defaults, switches scene to landscape, and starts bb_probe_main on the main runloop. */
int bb_machbox_start_game(const struct bb_machbox_launch_config *cfg);

typedef uint32_t (*bb_machbox_abi_version_fn)(void);
typedef int (*bb_machbox_check_early_va_fn)(uint64_t *out_base, uint64_t *out_size);
typedef int (*bb_machbox_preload_recomp_fn)(const char *recomp_dylib_realpath, char *err_buf, size_t err_len);
typedef int (*bb_machbox_start_game_fn)(const struct bb_machbox_launch_config *cfg);

#ifdef __cplusplus
}
#endif

#endif /* BB_MACHBOX_BRIDGE_H */
