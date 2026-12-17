"""Process-level C unit & integration tests for Step 4:
1. Pure-POSIX boot_dispatcher default BOOT_MODE_LAUNCHER (no ticket).
2. Immediate unlink anti-crash-loop + child _exit(137) crash blackbox recovery.
3. Expired boot ticket (> 45s TTL) auto-discarded to BOOT_MODE_LAUNCHER.
4. Madeira bridge plugin ABI (dlopen libMadeiraEngine.dylib, early VA reserve, CS_DEBUGGED guard).
5. Static IPA binary audit (`otool -L` zero hard links to libMachBoxShim / 16 libShim_* / libMadeiraEngine, plus LICENSES/).
"""
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import os
import shutil
import subprocess
import tempfile
import time
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
CONTAINER = os.path.join(ROOT, "container")


HOST_HARNESS_C = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <dlfcn.h>
#include <unistd.h>
#include "boot_dispatcher.h"
#include "crash_blackbox.h"
#include "jit_probe.h"
#include "include/madeira_bridge.h"

int main(int argc, char *argv[]) {
    if (argc < 2) return 2;
    const char *cmd = argv[1];
    const char *home = getenv("HOME");
    if (!home || !home[0]) home = "/tmp";

        if (strcmp(cmd, "consume") == 0) {
        MachBoxBootTicket t;
        bool expired = false;
        uint64_t now = (argc >= 3) ? (uint64_t)strtoull(argv[2], NULL, 10) : (uint64_t)time(NULL);
        MachBoxBootMode mode = machbox_boot_consume_ticket(home, now, &t, &expired);
        char tpath[1024];
        machbox_boot_ticket_path(home, tpath, sizeof(tpath));
        int still_exists = (access(tpath, F_OK) == 0) ? 1 : 0;
        printf("mode=%d\nexpired=%d\nticket_exists=%d\ngame_id=%s\nentry_path=%s\n",
               (int)mode, expired ? 1 : 0, still_exists, t.game_id, t.entry_path);
        return 0;
    }

    if (strcmp(cmd, "crash_after_consume") == 0) {
        MachBoxBootTicket t;
        bool expired = false;
        MachBoxBootMode mode = machbox_boot_consume_ticket(home, (uint64_t)time(NULL), &t, &expired);
        if (mode != BOOT_MODE_ARM) {
            fprintf(stderr, "unexpected mode %d\n", (int)mode);
            return 3;
        }
        // Check ticket is already gone BEFORE simulated crash
        char tpath[1024];
        machbox_boot_ticket_path(home, tpath, sizeof(tpath));
        if (access(tpath, F_OK) == 0) {
            fprintf(stderr, "ticket was NOT unlinked immediately!\n");
            return 4;
        }
        // Advance blackbox to stage 04 then crash hard with SIGKILL-like _exit(137)
        MachBoxBlackboxRecord bb;
        memset(&bb, 0, sizeof(bb));
        bb.stage = MB_STAGE_04_ENGINE_DLOPEN_OK;
        snprintf(bb.stage_name, sizeof(bb.stage_name), "%s", machbox_blackbox_stage_name(MB_STAGE_04_ENGINE_DLOPEN_OK));
        snprintf(bb.game_id, sizeof(bb.game_id), "%s", t.game_id);
        snprintf(bb.game_title, sizeof(bb.game_title), "%s", t.game_title);
        snprintf(bb.mode, sizeof(bb.mode), "%s", t.mode_str);
        snprintf(bb.last_error_detail, sizeof(bb.last_error_detail), "simulated guest crash after dlopen");
        machbox_blackbox_record(home, &bb);
        fflush(NULL);
        _exit(137);
    }

    if (strcmp(cmd, "write_ticket") == 0) {
        // args: write_ticket <game_id> <mode_str> <created_at_unix> <entry_path>
        if (argc < 6) return 2;
        MachBoxBootTicket t;
        memset(&t, 0, sizeof(t));
        t.schema_version = MACHBOX_BOOT_TICKET_SCHEMA_VERSION;
        snprintf(t.ticket_id, sizeof(t.ticket_id), "test-ticket-1");
        snprintf(t.game_id, sizeof(t.game_id), "%s", argv[2]);
        snprintf(t.game_title, sizeof(t.game_title), "Test Title %s", argv[2]);
        snprintf(t.mode_str, sizeof(t.mode_str), "%s", argv[3]);
        t.created_at_unix = (uint64_t)strtoull(argv[4], NULL, 10);
        snprintf(t.entry_path, sizeof(t.entry_path), "%s", argv[5]);
        snprintf(t.working_dir, sizeof(t.working_dir), "%s", home);
        char err[256] = "";
        int rc = machbox_boot_write_ticket(home, &t, err, sizeof(err));
        if (rc != 0) {
            fprintf(stderr, "write_ticket failed: %s\n", err);
            return 5;
        }
        return 0;
    }

    if (strcmp(cmd, "read_blackbox") == 0) {
        MachBoxBlackboxRecord rec;
        if (machbox_blackbox_read(home, &rec) != 0) {
            printf("present=0\n");
            return 0;
        }
        char diag[1024] = "";
        machbox_blackbox_diagnose(&rec, 0, diag, sizeof(diag));
        printf("present=1\nstage=%d\nstage_name=%s\ngame_id=%s\ndetail=%s\ndiag=%s\n",
               (int)rec.stage, rec.stage_name, rec.game_id, rec.last_error_detail, diag);
        return 0;
    }

    if (strcmp(cmd, "test_madeira_abi") == 0) {
        if (argc < 4) return 2;
        const char *dylib_path = argv[2];
        const char *dummy_exe = argv[3];
        void *h = dlopen(dylib_path, RTLD_NOW | RTLD_LOCAL);
        if (!h) {
            fprintf(stderr, "dlopen failed: %s\n", dlerror());
            return 6;
        }
        uint32_t (*abi_fn)(void) = (uint32_t (*)(void))dlsym(h, "machbox_madeira_abi_version");
        bool (*full_fn)(void) = (bool (*)(void))dlsym(h, "machbox_madeira_is_full_runtime");
        int32_t (*va_fn)(uint64_t *, char *, size_t) = (int32_t (*)(uint64_t *, char *, size_t))dlsym(h, "machbox_madeira_reserve_early_va");
        int32_t (*launch_fn)(const MachBoxMadeiraLaunchConfig *, char *, size_t) =
            (int32_t (*)(const MachBoxMadeiraLaunchConfig *, char *, size_t))dlsym(h, "machbox_madeira_launch_game");
        if (!abi_fn || !full_fn || !va_fn || !launch_fn) {
            fprintf(stderr, "missing ABI symbol\n");
            return 7;
        }
        uint32_t abi = abi_fn();
        bool is_full = full_fn();
        uint64_t reserved = 0;
        char err[512] = "";
        int32_t va_rc = va_fn(&reserved, err, sizeof(err));
        MachBoxMadeiraLaunchConfig cfg;
        memset(&cfg, 0, sizeof(cfg));
        cfg.struct_size = (uint32_t)sizeof(cfg);
        cfg.exe_path = dummy_exe;
        cfg.working_dir = home;
        cfg.wine_prefix_dir = home;
        cfg.game_id = "test_x86";
        cfg.target_fps_cap = 60;
        char lerr[512] = "";
        int32_t launch_rc = launch_fn(&cfg, lerr, sizeof(lerr));
        bool jit = machbox_is_jit_enabled();
        printf("abi=%u\nfull=%d\nva_rc=%d\nreserved=%llu\nlaunch_rc=%d\njit=%d\nlerr=%s\n",
               abi, is_full ? 1 : 0, va_rc, (unsigned long long)reserved,
               launch_rc, jit ? 1 : 0, lerr);
        return 0;
    }

    return 2;
}
'''


def _parse_kv(stdout: str) -> dict[str, str]:
    out = {}
    for line in stdout.strip().splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


class BootDispatcherTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="mc_boot_test_")
        cls.harness_c = os.path.join(cls.tmp, "harness.c")
        cls.harness_bin = os.path.join(cls.tmp, "harness")
        cls.madeira_dylib = os.path.join(cls.tmp, "libMadeiraEngine.dylib")
        with open(cls.harness_c, "w", encoding="utf-8") as f:
            f.write(HOST_HARNESS_C)

        subprocess.run(
            [
                "clang",
                "-O2",
                "-Wall",
                "-Werror",
                "-I",
                CONTAINER,
                cls.harness_c,
                os.path.join(CONTAINER, "boot_dispatcher.c"),
                os.path.join(CONTAINER, "crash_blackbox.c"),
                os.path.join(CONTAINER, "jit_probe.c"),
                "-o",
                cls.harness_bin,
            ],
            check=True,
        )
        subprocess.run(
            [
                "clang",
                "-dynamiclib",
                "-O2",
                "-Wall",
                "-Werror",
                "-I",
                os.path.join(CONTAINER, "include"),
                os.path.join(CONTAINER, "madeira_stub_plugin.c"),
                "-o",
                cls.madeira_dylib,
            ],
            check=True,
        )

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def _run_harness(self, home_dir: str, *args: str, check: bool = True) -> subprocess.CompletedProcess:
        env = os.environ.copy()
        env["HOME"] = home_dir
        return subprocess.run(
            [self.harness_bin, *args],
            capture_output=True,
            text=True,
            env=env,
            check=check,
        )

    def test_no_ticket_defaults_to_launcher(self):
        home = tempfile.mkdtemp(dir=self.tmp)
        res = self._run_harness(home, "consume")
        kv = _parse_kv(res.stdout)
        self.assertEqual(kv["mode"], "0")  # BOOT_MODE_LAUNCHER
        self.assertEqual(kv["expired"], "0")
        self.assertEqual(kv["ticket_exists"], "0")
        bb = _parse_kv(self._run_harness(home, "read_blackbox").stdout)
        self.assertEqual(bb["present"], "0")

    def test_immediate_unlink_prevents_crash_loop_and_recovers_blackbox(self):
        home = tempfile.mkdtemp(dir=self.tmp)
        now = int(time.time())
        self._run_harness(home, "write_ticket", "hollow_knight", "arm_native", str(now), "/tmp/HollowKnight")
        ticket_file = os.path.join(home, "Library", "Caches", ".boot_ticket.json")
        self.assertTrue(os.path.isfile(ticket_file))

        # Child consumes ticket and aborts with exit code 137 after recording stage 04
        crashed = self._run_harness(home, "crash_after_consume", check=False)
        self.assertEqual(crashed.returncode, 137)
        # Immediate unlink must have cleared ticket BEFORE the crash
        self.assertFalse(os.path.exists(ticket_file))

        # Subsequent app launch safely falls back to BOOT_MODE_LAUNCHER (0)
        res = self._run_harness(home, "consume")
        kv = _parse_kv(res.stdout)
        self.assertEqual(kv["mode"], "0")

        # Crash blackbox captures exact stage 04 and diagnosis text
        bb = _parse_kv(self._run_harness(home, "read_blackbox").stdout)
        self.assertEqual(bb["present"], "1")
        self.assertEqual(bb["stage"], "4")
        self.assertEqual(bb["stage_name"], "04_ENGINE_DLOPEN_OK")
        self.assertEqual(bb["game_id"], "hollow_knight")
        self.assertIn("Test Title hollow_knight", bb["diag"])

    def test_expired_ticket_over_45s_discarded(self):
        home = tempfile.mkdtemp(dir=self.tmp)
        stale_ts = int(time.time()) - 120
        self._run_harness(home, "write_ticket", "stale_game", "x86_madeira", str(stale_ts), "/tmp/game.exe")
        ticket_file = os.path.join(home, "Library", "Caches", ".boot_ticket.json")
        self.assertTrue(os.path.isfile(ticket_file))

        res = self._run_harness(home, "consume")
        kv = _parse_kv(res.stdout)
        self.assertEqual(kv["mode"], "0")
        self.assertEqual(kv["expired"], "1")
        self.assertEqual(kv["ticket_exists"], "0")
        self.assertFalse(os.path.exists(ticket_file))

    def test_madeira_plugin_abi_dlopen_and_cs_debugged_guard(self):
        home = tempfile.mkdtemp(dir=self.tmp)
        dummy_exe = os.path.join(home, "game.exe")
        with open(dummy_exe, "wb") as f:
            f.write(b"MZ" + b"\x00" * 64)

        res = self._run_harness(home, "test_madeira_abi", self.madeira_dylib, dummy_exe)
        kv = _parse_kv(res.stdout)
        self.assertEqual(kv["abi"], "1")
        self.assertEqual(kv["full"], "0")
        self.assertEqual(kv["va_rc"], "0")
        self.assertGreaterEqual(int(kv["reserved"]), 4 * 1024 * 1024)
        if kv["jit"] == "0":
            self.assertEqual(kv["launch_rc"], "-2")  # MACHBOX_MADEIRA_ERR_JIT_MISSING
        else:
            self.assertEqual(kv["launch_rc"], "-3")  # MACHBOX_MADEIRA_ERR_PAYLOAD_MISSING

    def test_bb_native_ticket_consumes_to_boot_mode_bb(self):
        home = tempfile.mkdtemp(dir=self.tmp)
        now = int(time.time())
        self._run_harness(home, "write_ticket", "CUSA03173", "bb_native", str(now), "/tmp/Games/Bloodborne/CUSA03173")
        ticket_file = os.path.join(home, "Library", "Caches", ".boot_ticket.json")
        self.assertTrue(os.path.isfile(ticket_file))

        res = self._run_harness(home, "consume")
        kv = _parse_kv(res.stdout)
        self.assertEqual(kv["mode"], "3")  # BOOT_MODE_BB
        self.assertEqual(kv["expired"], "0")
        self.assertEqual(kv["ticket_exists"], "0")
        self.assertEqual(kv["game_id"], "CUSA03173")

        bb = _parse_kv(self._run_harness(home, "read_blackbox").stdout)
        self.assertEqual(bb["present"], "1")
        self.assertEqual(bb["stage"], "1")
        self.assertEqual(bb["stage_name"], "01_TICKET_CONSUMED")
        self.assertEqual(bb["game_id"], "CUSA03173")

    def test_ipa_binary_zero_hardlink_isolation_and_licenses(self):
        app_dir = os.path.join(ROOT, "build", "ci", "iPad", "MacContainer.app")
        bin_path = os.path.join(app_dir, "MacContainer")
        if not os.path.isfile(bin_path):
            self.skipTest("build/ci/iPad/MacContainer.app not built yet")

        out = subprocess.run(["otool", "-L", bin_path], capture_output=True, text=True, check=True).stdout
        self.assertNotIn("libMachBoxShim.dylib", out)
        self.assertNotIn("libShim_", out)
        self.assertNotIn("libMadeiraEngine.dylib", out)
        self.assertNotIn("libBloodborneEngine.dylib", out)
        self.assertNotIn("librecomp.dylib", out)

        lic_dir = os.path.join(app_dir, "LICENSES")
        self.assertTrue(os.path.isfile(os.path.join(lic_dir, "LICENSE-GPL-3.0.txt")))
        self.assertTrue(os.path.isfile(os.path.join(lic_dir, "LICENSE-MACHBOX-EXCEPTIONS.md")))
        self.assertTrue(os.path.isfile(os.path.join(lic_dir, "LICENSE-THIRD-PARTY.md")))


if __name__ == "__main__":
    unittest.main()
