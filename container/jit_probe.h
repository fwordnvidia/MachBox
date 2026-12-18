#ifndef MACHBOX_JIT_PROBE_H
#define MACHBOX_JIT_PROBE_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifndef CS_DEBUGGED
#define MACHBOX_CS_DEBUGGED 0x10000000u
#else
#define MACHBOX_CS_DEBUGGED ((uint32_t)CS_DEBUGGED)
#endif

/// Queries XNU code-signing status flags (`csops(getpid(), CS_OPS_STATUS, ...)`) via `dlsym`.
uint32_t machbox_csops_flags(void);

/// Same query retaining the raw csops return code and errno for launch diagnostics.
uint32_t machbox_csops_flags_diag(int *out_rc, int *out_errno);

/// Returns `true` iff `CS_DEBUGGED` (`0x10000000`) is set on the current process.
bool machbox_is_jit_enabled(void);

#ifdef __cplusplus
}
#endif

#endif /* MACHBOX_JIT_PROBE_H */
