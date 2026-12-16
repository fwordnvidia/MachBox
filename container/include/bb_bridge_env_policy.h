/* SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception */
#ifndef BB_BRIDGE_ENV_POLICY_H
#define BB_BRIDGE_ENV_POLICY_H

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/sysctl.h>
#if defined(__APPLE__)
#include <TargetConditionals.h>
#if TARGET_OS_IOS && !TARGET_OS_SIMULATOR
#include <os/proc.h>
#endif
#endif

/*
 * Computes the effective Metal working set and applies the Stage 2C PoolPiece /
 * BB_POOL_SPLIT environment policy strictly on the single-threaded startup path
 * BEFORE MTLCreateSystemDefaultDevice() or any audio/haptics/JIT/SDL worker threads
 * are spawned (preventing setenv()/environ reallocation data races).
 *
 * Idempotent both within a binary and across app <-> engine dylib boundaries via
 * BB_BRIDGE_POLICY_REC_WS_MB so subsequent calls never mutate environ after threads start.
 */
static inline uint64_t bb_bridge_apply_working_set_policy(void) {
    static int s_policy_applied = 0;
    static uint64_t s_cached_rec_ws = 0;
    if (s_policy_applied) {
        return s_cached_rec_ws;
    }

    const char *already_mb = getenv("BB_BRIDGE_POLICY_REC_WS_MB");
    if (already_mb && already_mb[0]) {
        unsigned long long mb = strtoull(already_mb, NULL, 10);
        if (mb > 0ULL) {
            s_cached_rec_ws = (uint64_t)mb << 20;
            s_policy_applied = 1;
            return s_cached_rec_ws;
        }
    }

    uint64_t rec_ws = 0;
    int using_mock = 0;
    const char *mock_ws_mb = getenv("BB_MOCK_REC_WS_MB");
    if (mock_ws_mb && mock_ws_mb[0]) {
        unsigned long long mb = strtoull(mock_ws_mb, NULL, 10);
        if (mb > 0ULL) {
            rec_ws = (uint64_t)mb << 20;
            using_mock = 1;
        }
    }
    if (rec_ws == 0) {
        uint64_t phys_mem = 0;
        size_t psize = sizeof(phys_mem);
        if (sysctlbyname("hw.memsize", &phys_mem, &psize, NULL, 0) == 0 && phys_mem > 0ULL) {
            /* Match Apple Silicon iOS recommendedMaxWorkingSetSize (~2/3 of physical RAM):
             * 8 GB iPad Pro M2 -> ~5461 MiB; 12 GB iPhone Air -> ~8192 MiB. */
            rec_ws = (phys_mem * 2ULL) / 3ULL;
        }
    }
#if defined(__APPLE__) && TARGET_OS_IOS && !TARGET_OS_SIMULATOR
    if (!using_mock) {
        size_t avail = os_proc_available_memory();
        if (avail > 0 && (rec_ws == 0 || (uint64_t)avail < rec_ws)) {
            fprintf(stderr,
                    "[BB_BRIDGE] Jetsam quota cap: os_proc_available_memory=%llu MiB < est_recWS=%llu MiB\n",
                    (unsigned long long)((uint64_t)avail >> 20),
                    (unsigned long long)(rec_ws >> 20));
            rec_ws = (uint64_t)avail;
        }
    }
#else
    (void)using_mock;
#endif

    if (rec_ws > 0ULL && rec_ws < (6144ULL << 20)) {
        const char *ext_split = getenv("BB_POOL_SPLIT");
        if (ext_split && ext_split[0] == '1') {
            fprintf(stderr,
                    "[BB_BRIDGE] WARNING: blocking BB_POOL_SPLIT=1 on low Metal working set "
                    "(%llu MiB < 6144 MiB) -> forcing BB_POOL_SPLIT=0\n",
                    (unsigned long long)(rec_ws >> 20));
        }
        setenv("BB_POOL_SPLIT", "0", 1);
        setenv("BB_POOL_PIECE_MB", "16", 0);
        setenv("BB_POOL_BUDGET_MB", "3072", 0);
        fprintf(stderr,
                "[BB_BRIDGE] low Metal working set (%llu MiB) -> auto BB_POOL_PIECE_MB=%s budget=%s\n",
                (unsigned long long)(rec_ws >> 20),
                getenv("BB_POOL_PIECE_MB") ? getenv("BB_POOL_PIECE_MB") : "16",
                getenv("BB_POOL_BUDGET_MB") ? getenv("BB_POOL_BUDGET_MB") : "3072");
        fflush(stderr);
    } else {
        setenv("BB_POOL_SPLIT", "0", 0);
    }

    if (rec_ws > 0ULL) {
        char mb_buf[32];
        snprintf(mb_buf, sizeof(mb_buf), "%llu", (unsigned long long)(rec_ws >> 20));
        setenv("BB_BRIDGE_POLICY_REC_WS_MB", mb_buf, 1);
    }
    s_cached_rec_ws = rec_ws;
    s_policy_applied = 1;
    return rec_ws;
}

#endif /* BB_BRIDGE_ENV_POLICY_H */
