// SPDX-License-Identifier: MIT
#ifndef MACHBOX_L1_RUNNER_H
#define MACHBOX_L1_RUNNER_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MACHBOX_L1_RUNNER_ABI_VERSION 1u
#define MACHBOX_L1_FLAG_FORCE_ZERO_JIT (1u << 0)

typedef struct {
    uint32_t struct_size;
    uint32_t abi_version;
    const char *game_dir;
    const char *payload_path;     /* .pck / fused .exe / .love / managed .exe */
    const char *save_dir;         /* aligned with MCSteamCloudManager / SaveVault */
    const char *steam_app_id;     /* optional decimal app id */
    void *host_ui_window;         /* bridged UIWindow* or NULL for cold boot */
    uint32_t target_fps;          /* 30 / 60 / 120 */
    uint32_t flags;               /* bit 0: force_zero_jit (always 1 on sideload) */
    int argc;
    char **argv;
} MachBoxL1RunnerConfig;

typedef int32_t (*machbox_l1_runner_launch_fn)(const MachBoxL1RunnerConfig *cfg);

/* Exported entry points implemented by the standalone dlopen'd runner dylibs:
 *   libMachBoxLoveRunner.dylib  -> machbox_love_runner_launch
 *   libMachBoxGodotRunner.dylib -> machbox_godot_runner_launch
 *   libMachBoxFnaRunner.dylib   -> machbox_fna_runner_launch
 *   libMachBoxWebRunner.dylib   -> machbox_web_runner_launch
 */
int32_t machbox_love_runner_launch(const MachBoxL1RunnerConfig *cfg);
int32_t machbox_godot_runner_launch(const MachBoxL1RunnerConfig *cfg);
int32_t machbox_fna_runner_launch(const MachBoxL1RunnerConfig *cfg);
int32_t machbox_web_runner_launch(const MachBoxL1RunnerConfig *cfg);

#ifdef __cplusplus
}
#endif

#endif /* MACHBOX_L1_RUNNER_H */
