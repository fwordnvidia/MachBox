#include "jit_probe.h"

#include <dlfcn.h>
#include <stddef.h>
#include <unistd.h>

typedef int (*mc_csops_fn)(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

uint32_t machbox_csops_flags(void) {
    mc_csops_fn fn = (mc_csops_fn)dlsym(RTLD_DEFAULT, "csops");
    if (!fn) return 0;
    uint32_t flags = 0;
    if (fn(getpid(), 0u /* CS_OPS_STATUS */, &flags, sizeof(flags)) != 0) {
        return 0;
    }
    return flags;
}

bool machbox_is_jit_enabled(void) {
    return (machbox_csops_flags() & MACHBOX_CS_DEBUGGED) != 0u;
}
