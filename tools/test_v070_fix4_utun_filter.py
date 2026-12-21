#!/usr/bin/env python3
"""Offline compiled C test for v0.7.0-fix4 Shadowrocket/Tailscale utun filter."""
from __future__ import annotations

import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

HARNESS = r"""
#include <arpa/inet.h>
#include <assert.h>
#include <net/if.h>
#include <stdio.h>
#include "builtin_jit_utun.h"

static uint32_t ip4(const char *s) {
    struct in_addr a;
    assert(inet_pton(AF_INET, s, &a) == 1);
    return ntohl(a.s_addr);
}

int main(void) {
    const unsigned up_p2p = IFF_UP | IFF_RUNNING | IFF_POINTOPOINT;
    const uint32_t exact_default = ip4("10.7.0.2");

    /* Case 1: Shadowrocket 198.18.0.1 + Tailscale 100.90.1.2 + IPv6 link-local utun0 -> NO */
    {
        MCUtunIfEntry ifs[] = {
            {"utun0", up_p2p, AF_INET6, 0},
            {"utun4", up_p2p, AF_INET, ip4("198.18.0.1")},
            {"utun5", up_p2p, AF_INET, ip4("100.90.1.2")},
            {"ipsec0", IFF_UP | IFF_RUNNING, AF_INET, ip4("192.168.1.50")},
            {"utun9", up_p2p, AF_INET, ip4("198.19.255.254")},
            {"utun10", up_p2p, AF_INET, ip4("100.64.0.1")},
            {"utun11", up_p2p, AF_INET, ip4("100.127.255.254")},
        };
        MCUtunPickResult r = mc_utun_pick_loopback_index(ifs, sizeof(ifs)/sizeof(ifs[0]), 1, exact_default);
        assert(r.picked_idx == -1);
        assert(r.skipped_proxy_count == 2);
        assert(r.skipped_cgnat_count == 3);
        assert(r.skipped_non_v4_count == 1);
        assert(r.skipped_other_v4_count == 1);
    }

    /* Case 2: Shadowrocket + Tailscale + real StikJIT 10.7.0.1 -> picks utun6 */
    {
        MCUtunIfEntry ifs[] = {
            {"utun4", up_p2p, AF_INET, ip4("198.18.0.1")},
            {"utun5", up_p2p, AF_INET, ip4("100.90.1.2")},
            {"utun6", up_p2p, AF_INET, ip4("10.7.0.1")},
        };
        MCUtunPickResult r = mc_utun_pick_loopback_index(ifs, sizeof(ifs)/sizeof(ifs[0]), 1, exact_default);
        assert(r.picked_idx == 2);
        assert(r.subnet_idx == 2);
    }

    /* Case 3: Exact match 10.7.0.2 takes priority over subnet match 10.7.0.1 */
    {
        MCUtunIfEntry ifs[] = {
            {"utun6", up_p2p, AF_INET, ip4("10.7.0.1")},
            {"utun7", up_p2p, AF_INET, ip4("10.7.0.2")},
        };
        MCUtunPickResult r = mc_utun_pick_loopback_index(ifs, sizeof(ifs)/sizeof(ifs[0]), 1, exact_default);
        assert(r.picked_idx == 1);
        assert(r.exact_idx == 1);
    }

    /* Case 4: LocalDevVPN 172.18.0.2 qualifies */
    {
        MCUtunIfEntry ifs[] = {
            {"utun4", up_p2p, AF_INET, ip4("198.18.0.1")},
            {"utun8", up_p2p, AF_INET, ip4("172.18.0.2")},
        };
        MCUtunPickResult r = mc_utun_pick_loopback_index(ifs, sizeof(ifs)/sizeof(ifs[0]), 1, exact_default);
        assert(r.picked_idx == 1);
        assert(r.subnet_idx == 1);
    }

    /* Case 5: Explicitly configured exact target overrides proxy range filter */
    {
        MCUtunIfEntry ifs[] = {
            {"utun4", up_p2p, AF_INET, ip4("198.18.0.1")},
        };
        MCUtunPickResult r = mc_utun_pick_loopback_index(ifs, 1, 1, ip4("198.18.0.1"));
        assert(r.picked_idx == 0);
        assert(r.exact_idx == 0);
    }

    /* Case 6: Interface without IFF_UP is ignored even if 10.7.0.2 */
    {
        MCUtunIfEntry ifs[] = {
            {"utun7", IFF_POINTOPOINT, AF_INET, ip4("10.7.0.2")},
        };
        MCUtunPickResult r = mc_utun_pick_loopback_index(ifs, 1, 1, exact_default);
        assert(r.picked_idx == -1);
    }

    /* Case 7: Non-tun interface (en0) is ignored */
    {
        MCUtunIfEntry ifs[] = {
            {"en0", up_p2p, AF_INET, ip4("10.7.0.2")},
        };
        MCUtunPickResult r = mc_utun_pick_loopback_index(ifs, 1, 1, exact_default);
        assert(r.picked_idx == -1);
    }

    printf("UTUN_FILTER_TESTS_PASSED\n");
    return 0;
}
"""


class UtunFilterTests(unittest.TestCase):
    def test_shadowrocket_tailscale_filtered_and_stikjit_accepted(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            c_path = Path(td) / "test_utun.c"
            bin_path = Path(td) / "test_utun"
            c_path.write_text(HARNESS, encoding="utf-8")
            cc = subprocess.run(
                ["xcrun", "--sdk", "macosx", "clang", "-O2", "-Wall", "-Wextra", "-Werror",
                 f"-I{ROOT / 'container'}", str(c_path), "-o", str(bin_path)],
                capture_output=True, text=True,
            )
            self.assertEqual(cc.returncode, 0, msg=cc.stderr)
            run = subprocess.run([str(bin_path)], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, msg=run.stderr)
            self.assertIn("UTUN_FILTER_TESTS_PASSED", run.stdout)


if __name__ == "__main__":
    unittest.main()
