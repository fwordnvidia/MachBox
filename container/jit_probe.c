#include "jit_probe.h"

#include <dlfcn.h>
#include <errno.h>
#include <stddef.h>
#include <unistd.h>

typedef int (*mc_csops_fn)(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

uint32_t machbox_csops_flags_diag(int *out_rc, int *out_errno) {
    if (out_rc) *out_rc = -999;
    if (out_errno) *out_errno = 0;
    mc_csops_fn fn = (mc_csops_fn)dlsym(RTLD_DEFAULT, "csops");
    if (!fn) {
        if (out_errno) *out_errno = ENOSYS;
        return 0;
    }
    uint32_t flags = 0;
    errno = 0;
    int rc = fn(getpid(), 0u /* CS_OPS_STATUS */, &flags, sizeof(flags));
    if (out_rc) *out_rc = rc;
    if (out_errno) *out_errno = errno;
    if (rc != 0) return 0;
    return flags;
}

uint32_t machbox_csops_flags(void) {
    return machbox_csops_flags_diag(NULL, NULL);
}

bool machbox_is_jit_enabled(void) {
    return (machbox_csops_flags() & MACHBOX_CS_DEBUGGED) != 0u;
}
