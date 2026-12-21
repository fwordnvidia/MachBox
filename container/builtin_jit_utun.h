/* Pure C helper for filtering active StikJIT/WireGuard loopback TUN interfaces.
 * Shared between container/builtin_jit.m and offline host unit tests. */
#ifndef MACHBOX_BUILTIN_JIT_UTUN_H
#define MACHBOX_BUILTIN_JIT_UTUN_H

#include <net/if.h>
#include <netinet/in.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

typedef struct {
    const char *name;
    unsigned int flags;
    int family;
    uint32_t ipv4_host; /* host byte order, valid when family == AF_INET */
} MCUtunIfEntry;

typedef struct {
    int exact_idx;
    int subnet_idx;
    int picked_idx;
    int skipped_proxy_count;
    int skipped_cgnat_count;
    int skipped_non_v4_count;
    int skipped_other_v4_count;
} MCUtunPickResult;

static inline int mc_utun_is_tun_like_name(const char *name) {
    if (!name) return 0;
    return strncmp(name, "utun", 4) == 0 ||
           strncmp(name, "ipsec", 5) == 0 ||
           strncmp(name, "ppp", 3) == 0;
}

/* 198.18.0.0/15 (198.18.0.0 - 198.19.255.255): RFC 2544 benchmarking block used
 * as Fake-IP TUN by Shadowrocket, Clash, Surge, Stash, etc. */
static inline int mc_utun_is_proxy_fakeip_v4(uint32_t h) {
    return (h & 0xFFFE0000u) == 0xC6120000u;
}

/* 100.64.0.0/10 (100.64.0.0 - 100.127.255.255): CGNAT / Tailscale / ZeroTier. */
static inline int mc_utun_is_cgnat_v4(uint32_t h) {
    return (h & 0xFFC00000u) == 0x64400000u;
}

/* Dedicated StikJIT / WireGuard (10.7.0.0/24) and LocalDevVPN (172.18.0.0/16) subnets. */
static inline int mc_utun_is_stikjit_loopback_subnet_v4(uint32_t h) {
    return (h & 0xFFFFFF00u) == 0x0A070000u ||
           (h & 0xFFFF0000u) == 0xAC120000u;
}

static inline MCUtunPickResult mc_utun_pick_loopback_index(const MCUtunIfEntry *entries,
                                                           size_t count,
                                                           int have_exact,
                                                           uint32_t exact_host) {
    MCUtunPickResult res;
    res.exact_idx = -1;
    res.subnet_idx = -1;
    res.picked_idx = -1;
    res.skipped_proxy_count = 0;
    res.skipped_cgnat_count = 0;
    res.skipped_non_v4_count = 0;
    res.skipped_other_v4_count = 0;

    for (size_t i = 0; i < count; ++i) {
        const MCUtunIfEntry *e = &entries[i];
        if (!mc_utun_is_tun_like_name(e->name)) continue;
        if ((e->flags & IFF_UP) == 0) continue;
        if (e->family != AF_INET) {
            /* Never match pure IPv6 / link-local fe80::/10 utun interfaces as StikJIT loopback. */
            res.skipped_non_v4_count++;
            continue;
        }
        const uint32_t h = e->ipv4_host;
        if (have_exact && h == exact_host) {
            if (res.exact_idx < 0) res.exact_idx = (int)i;
            continue;
        }
        if (mc_utun_is_proxy_fakeip_v4(h)) {
            res.skipped_proxy_count++;
            continue;
        }
        if (mc_utun_is_cgnat_v4(h)) {
            res.skipped_cgnat_count++;
            continue;
        }
        if (mc_utun_is_stikjit_loopback_subnet_v4(h)) {
            if (res.subnet_idx < 0) res.subnet_idx = (int)i;
            continue;
        }
        res.skipped_other_v4_count++;
    }

    res.picked_idx = (res.exact_idx >= 0) ? res.exact_idx : res.subnet_idx;
    return res;
}

#endif /* MACHBOX_BUILTIN_JIT_UTUN_H */
