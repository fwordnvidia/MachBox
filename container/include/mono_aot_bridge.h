// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#ifndef MACHBOX_MONO_AOT_BRIDGE_H
#define MACHBOX_MONO_AOT_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MACHBOX_MONO_AOT_ABI_VERSION 1

#define MACHBOX_MONO_AOT_OK 0
#define MACHBOX_MONO_AOT_ERR_INVALID_ARG -1
#define MACHBOX_MONO_AOT_ERR_CANCELLED -2
#define MACHBOX_MONO_AOT_ERR_COMPILE_FAILED -3

/// Returns `MACHBOX_MONO_AOT_ABI_VERSION`.
uint32_t machbox_mono_aot_abi_version(void);

/// Compiles a managed `.dll` or `.exe` in-process (zero `fork`/`posix_spawn`) into a native
/// unsigned ARM64 Mach-O `.aot.dylib` written strictly to the brand-new temporary path
/// `output_tmp_dylib_path` (e.g. `<AOTCache>/<Name>.aot.dylib.signing_tmp_<uuid>`).
///
/// The plugin MUST poll `*cancel_flag` during compilation; if non-zero, abort cleanly,
/// unlink partial temp output, and return `MACHBOX_MONO_AOT_ERR_CANCELLED`.
int32_t machbox_mono_aot_compile_assembly_inproc(
    const char *input_dll_path,
    const char *output_tmp_dylib_path,
    uint32_t opt_level,
    volatile int32_t *cancel_flag,
    char *err_buf,
    size_t err_buf_len
);

#ifdef __cplusplus
}
#endif

#endif /* MACHBOX_MONO_AOT_BRIDGE_H */
