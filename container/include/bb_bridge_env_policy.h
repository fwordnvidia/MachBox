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

#define BB_BRIDGE_LOW_WS_THRESHOLD_BYTES (5760ULL << 20)
#define BB_BRIDGE_HIGH_RAM_GUARD_BYTES (10240ULL << 20)

static inline uint64_t bb_bridge_compute_effective_rec_ws(uint64_t phys_mem,
                                                          uint64_t avail_mem,
                                                          int has_avail,
                                                          int *out_clamped_by_jetsam,
                                                          int *out_guarded_high_ram) {
    uint64_t rec_ws = phys_mem > 0ULL ? (phys_mem * 2ULL) / 3ULL : 0ULL;
    if (out_clamped_by_jetsam) *out_clamped_by_jetsam = 0;
    if (out_guarded_high_ram) *out_guarded_high_ram = 0;
    if (has_avail && avail_mem > 0ULL && (rec_ws == 0ULL || avail_mem < rec_ws)) {
        if (phys_mem >= BB_BRIDGE_HIGH_RAM_GUARD_BYTES &&
            avail_mem >= BB_BRIDGE_LOW_WS_THRESHOLD_BYTES) {
            if (out_guarded_high_ram) *out_guarded_high_ram = 1;
        } else {
            rec_ws = avail_mem;
            if (out_clamped_by_jetsam) *out_clamped_by_jetsam = 1;
        }
    }
    return rec_ws;
}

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
    uint64_t phys_mem = 0;
    int using_mock = 0;
    const char *mock_ws_mb = getenv("BB_MOCK_REC_WS_MB");
    if (mock_ws_mb && mock_ws_mb[0]) {
        unsigned long long mb = strtoull(mock_ws_mb, NULL, 10);
        if (mb > 0ULL) {
            rec_ws = (uint64_t)mb << 20;
            using_mock = 1;
        }
    }
    if (!using_mock) {
        size_t psize = sizeof(phys_mem);
        if (sysctlbyname("hw.memsize", &phys_mem, &psize, NULL, 0) != 0) {
            phys_mem = 0;
        }
#if defined(__APPLE__) && TARGET_OS_IOS && !TARGET_OS_SIMULATOR
        size_t avail = os_proc_available_memory();
        int clamped = 0;
        int guarded = 0;
        /* Match Apple Silicon iOS recommendedMaxWorkingSetSize (~2/3 of physical RAM):
         * 8 GB iPad Pro M2 -> ~5461 MiB; 12 GB iPhone Air -> ~7823 MiB. */
        rec_ws = bb_bridge_compute_effective_rec_ws(phys_mem, (uint64_t)avail, 1, &clamped, &guarded);
        if (guarded) {
            fprintf(stderr,
                    "[BB_BRIDGE] 12GB+ Jetsam guard: os_proc_available_memory=%llu MiB >= 5760 MiB "
                    "on %llu MiB RAM -> keeping est_recWS=%llu MiB\n",
                    (unsigned long long)((uint64_t)avail >> 20),
                    (unsigned long long)(phys_mem >> 20),
                    (unsigned long long)(rec_ws >> 20));
        } else if (clamped) {
            fprintf(stderr,
                    "[BB_BRIDGE] Jetsam quota cap: os_proc_available_memory=%llu MiB < est_recWS=%llu MiB\n",
                    (unsigned long long)((uint64_t)avail >> 20),
                    (unsigned long long)(((phys_mem * 2ULL) / 3ULL) >> 20));
        }
#else
        rec_ws = bb_bridge_compute_effective_rec_ws(phys_mem, 0ULL, 0, NULL, NULL);
#endif
    }

    if (rec_ws > 0ULL && rec_ws < BB_BRIDGE_LOW_WS_THRESHOLD_BYTES) {
        const char *ext_split = getenv("BB_POOL_SPLIT");
        if (ext_split && ext_split[0] == '1') {
            fprintf(stderr,
                    "[BB_BRIDGE] WARNING: blocking BB_POOL_SPLIT=1 on low Metal working set "
                    "(%llu MiB < 5760 MiB) -> forcing BB_POOL_SPLIT=0\n",
                    (unsigned long long)(rec_ws >> 20));
        }
        setenv("BB_POOL_SPLIT", "0", 1);
#if defined(__APPLE__) && TARGET_OS_IOS && !TARGET_OS_SIMULATOR
        const uint64_t pool_avail = (uint64_t)os_proc_available_memory();
#else
        const uint64_t pool_avail = 0ULL;
#endif
        if (pool_avail >= BB_BRIDGE_LOW_WS_THRESHOLD_BYTES) {
            /* 8 GiB iPad Pro (increased-memory-limit -> ~8 GiB Jetsam budget, ~6 GiB free):
             * 64 MiB pieces cut PoolPiece regions 54->22 (-59%) & merges 37->13 (-65%) while
             * GC budget 6400 MiB (70% = 4480 MiB) prevents colliding with the 3822 MiB mark. */
            setenv("BB_POOL_PIECE_MB", "64", 0);
            setenv("BB_POOL_BUDGET_MB", "3584", 0);
            setenv("BB_GC_BUDGET_MB", "6400", 0);
        } else {
            setenv("BB_POOL_PIECE_MB", "16", 0);
            setenv("BB_POOL_BUDGET_MB", "3072", 0);
        }
        fprintf(stderr,
                "[BB_BRIDGE] low Metal working set (%llu MiB) -> auto BB_POOL_PIECE_MB=%s budget=%s gc=%s\n",
                (unsigned long long)(rec_ws >> 20),
                getenv("BB_POOL_PIECE_MB") ? getenv("BB_POOL_PIECE_MB") : "16",
                getenv("BB_POOL_BUDGET_MB") ? getenv("BB_POOL_BUDGET_MB") : "3072",
                getenv("BB_GC_BUDGET_MB") ? getenv("BB_GC_BUDGET_MB") : "auto");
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
