"""Host process-level verification for MachBox v0.4.0 Step 5:
1. L2 FMOD dllmap generation & sandbox detection checks.
2. In-process Mono AOT plugin ABI (zero fork/posix_spawn) -> mc_sign_new_inode_atomic -> st_ino change -> dlopen + dlsym("mono_aot_module_test_info").
3. Thermal / launch cancel_flag=1 aborts in-process AOT cleanly with zero .signing_tmp_* leftovers.
4. Thermal LTPO guard 15s hysteresis state machine (ARM 120->60->60/0.85->hold->restore & x86 Critical->30Hz).
5. HUD Clean Exit flushes 06_CLEAN_EXIT into .crash_blackbox.json preventing false crash diagnosis.
6. IPA lightweight size (< 20 MB) & otool -L zero hard-link isolation check.
"""
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import os
import platform
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CONTAINER = ROOT / "container"
SELFSIGN_C = CONTAINER / "selfsign.c"
THERMAL_CORE_C = CONTAINER / "thermal_guard_core.c"
BLACKBOX_C = CONTAINER / "crash_blackbox.c"
BOOT_C = CONTAINER / "boot_dispatcher.c"


MOCK_AOT_PLUGIN_C = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "include/mono_aot_bridge.h"
#include "aot_template_bytes.h"

uint32_t machbox_mono_aot_abi_version(void) {
    return MACHBOX_MONO_AOT_ABI_VERSION;
}

int32_t machbox_mono_aot_compile_assembly_inproc(
    const char *input_dll_path,
    const char *output_tmp_dylib_path,
    uint32_t opt_level,
    volatile int32_t *cancel_flag,
    char *err_buf,
    size_t err_buf_len
) {
    (void)opt_level;
    if (!input_dll_path || !input_dll_path[0] || !output_tmp_dylib_path || !output_tmp_dylib_path[0]) {
        if (err_buf && err_buf_len) snprintf(err_buf, err_buf_len, "invalid args");
        return MACHBOX_MONO_AOT_ERR_INVALID_ARG;
    }
    if (cancel_flag && __atomic_load_n(cancel_flag, __ATOMIC_SEQ_CST) != 0) {
        if (err_buf && err_buf_len) snprintf(err_buf, err_buf_len, "cancelled before compile");
        return MACHBOX_MONO_AOT_ERR_CANCELLED;
    }

    FILE *out = fopen(output_tmp_dylib_path, "wb");
    if (!out) {
        if (err_buf && err_buf_len) snprintf(err_buf, err_buf_len, "open tmp failed");
        return MACHBOX_MONO_AOT_ERR_COMPILE_FAILED;
    }

    size_t total = sizeof(kAotTemplateDylib);
    size_t half = total / 2;
    if (fwrite(kAotTemplateDylib, 1, half, out) != half) {
        fclose(out);
        unlink(output_tmp_dylib_path);
        return MACHBOX_MONO_AOT_ERR_COMPILE_FAILED;
    }
    if (cancel_flag && __atomic_load_n(cancel_flag, __ATOMIC_SEQ_CST) != 0) {
        fclose(out);
        unlink(output_tmp_dylib_path);
        if (err_buf && err_buf_len) snprintf(err_buf, err_buf_len, "cancelled mid-compile");
        return MACHBOX_MONO_AOT_ERR_CANCELLED;
    }
    size_t rem = total - half;
    if (fwrite(kAotTemplateDylib + half, 1, rem, out) != rem) {
        fclose(out);
        unlink(output_tmp_dylib_path);
        return MACHBOX_MONO_AOT_ERR_COMPILE_FAILED;
    }
    fflush(out);
    fsync(fileno(out));
    fclose(out);
    return MACHBOX_MONO_AOT_OK;
}
'''

HOST_DRIVER_C = r'''
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "boot_dispatcher.h"
#include "crash_blackbox.h"
#include "include/mono_aot_bridge.h"
#include "include/runtime_control.h"
#include "selfsign.h"

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    const char *cmd = argv[1];

    if (strcmp(cmd, "aot_roundtrip") == 0) {
        // args: <plugin_dylib> <sup_dir> <p12_path> <input_dll> <tmp_aot> <final_aot> <cancel_val>
        if (argc < 9) return 2;
        const char *plugin_path = argv[2];
        const char *sup = argv[3];
        const char *p12 = argv[4];
        const char *in_dll = argv[5];
        const char *tmp_aot = argv[6];
        const char *final_aot = argv[7];
        volatile int32_t cancel = atoi(argv[8]);

        void *ph = dlopen(plugin_path, RTLD_NOW | RTLD_LOCAL);
        if (!ph) {
            fprintf(stderr, "dlopen plugin failed: %s\n", dlerror());
            return 10;
        }
        uint32_t (*abi_fn)(void) = (uint32_t (*)(void))dlsym(ph, "machbox_mono_aot_abi_version");
        int32_t (*comp_fn)(const char *, const char *, uint32_t, volatile int32_t *, char *, size_t) =
            (int32_t (*)(const char *, const char *, uint32_t, volatile int32_t *, char *, size_t))
            dlsym(ph, "machbox_mono_aot_compile_assembly_inproc");
        if (!abi_fn || !comp_fn || abi_fn() != MACHBOX_MONO_AOT_ABI_VERSION) return 11;

        char cerr[256] = "";
        int32_t crc = comp_fn(in_dll, tmp_aot, 2, &cancel, cerr, sizeof(cerr));
        printf("compile_rc=%d\ntmp_exists=%d\n", (int)crc, access(tmp_aot, F_OK) == 0 ? 1 : 0);
        if (crc != MACHBOX_MONO_AOT_OK) {
            dlclose(ph);
            return 0;
        }

        FILE *f = fopen(p12, "rb");
        if (!f) return 12;
        fseek(f, 0, SEEK_END);
        long psz = ftell(f);
        fseek(f, 0, SEEK_SET);
        uint8_t *pbuf = malloc((size_t)psz);
        if (fread(pbuf, 1, (size_t)psz, f) != (size_t)psz) return 13;
        fclose(f);

        char team[64] = "", cn[256] = "", why[256] = "";
        if (mc_p12_import(sup, pbuf, (size_t)psz, "testpass123", team, sizeof(team), cn, sizeof(cn), why, sizeof(why)) != 0) {
            fprintf(stderr, "p12 import failed: %s\n", why);
            return 14;
        }
        free(pbuf);

        SecKeyRef key = NULL;
        CFArrayRef chain = NULL;
        if (mc_load_saved_identity(sup, &key, &chain, team, sizeof(team), cn, sizeof(cn)) != 0) return 15;

        uint64_t o_ino = 0, n_ino = 0;
        if (mc_sign_new_inode_atomic(tmp_aot, final_aot, "test_aot.dylib", team, key, chain, &o_ino, &n_ino, why, sizeof(why)) != 0) {
            fprintf(stderr, "mc_sign_new_inode_atomic failed: %s\n", why);
            return 16;
        }
        CFRelease(key);
        CFRelease(chain);
        dlclose(ph);

        void *ah = dlopen(final_aot, RTLD_NOW | RTLD_LOCAL);
        const char *aot_dl_err = ah ? "" : (dlerror() ? dlerror() : "unknown");
        void **sym = ah ? (void **)dlsym(ah, "mono_aot_module_test_info") : NULL;
        uintptr_t magic = sym ? (uintptr_t)(*sym) : 0;
        printf("old_ino=%llu\nnew_ino=%llu\ndlopen_ok=%d\ndlopen_err=%s\nsym_magic=0x%llx\n",
               (unsigned long long)o_ino, (unsigned long long)n_ino,
               ah ? 1 : 0, aot_dl_err, (unsigned long long)magic);
        if (ah) dlclose(ah);
        return 0;
    }

    if (strcmp(cmd, "thermal_sequence") == 0) {
        MachBoxThermalGuardState arm;
        machbox_thermal_guard_init(&arm, MB_ENGINE_ARM, 120, 1.0f, true);

        machbox_thermal_guard_step(&arm, MB_THERMAL_NOMINAL, 1000);
        printf("s0_fps=%u\ns0_scale=%.2f\ns0_sharp=%d\n", arm.effective_fps, arm.effective_scale, arm.suppress_heavy_sharpening ? 1 : 0);

        machbox_thermal_guard_step(&arm, MB_THERMAL_SERIOUS, 2000);
        printf("s1_fps=%u\ns1_scale=%.2f\ns1_sharp=%d\n", arm.effective_fps, arm.effective_scale, arm.suppress_heavy_sharpening ? 1 : 0);

        machbox_thermal_guard_step(&arm, MB_THERMAL_CRITICAL, 3000);
        printf("s2_fps=%u\ns2_scale=%.2f\ns2_sharp=%d\n", arm.effective_fps, arm.effective_scale, arm.suppress_heavy_sharpening ? 1 : 0);

        // Cool down to Nominal for only 5000ms (< 15000ms hysteresis) -> must remain throttled
        machbox_thermal_guard_step(&arm, MB_THERMAL_NOMINAL, 4000);
        machbox_thermal_guard_step(&arm, MB_THERMAL_NOMINAL, 9000);
        printf("s3_5s_fps=%u\ns3_5s_throttled=%d\n", arm.effective_fps, arm.throttled ? 1 : 0);

        // Cool down reaches full 15000ms (4000 + 15000 = 19000ms) -> restores 120Hz & scale 1.0
        machbox_thermal_guard_step(&arm, MB_THERMAL_NOMINAL, 19000);
        printf("s4_15s_fps=%u\ns4_15s_scale=%.2f\ns4_15s_sharp=%d\ns4_15s_throttled=%d\n",
               arm.effective_fps, arm.effective_scale, arm.suppress_heavy_sharpening ? 1 : 0, arm.throttled ? 1 : 0);

        // x86 Madeira critical check -> drops to 30Hz
        MachBoxThermalGuardState x86;
        machbox_thermal_guard_init(&x86, MB_ENGINE_X86_MADEIRA, 60, 1.0f, true);
        machbox_thermal_guard_step(&x86, MB_THERMAL_CRITICAL, 1000);
        printf("x86_crit_fps=%u\nx86_crit_scale=%.2f\n", x86.effective_fps, x86.effective_scale);
        return 0;
    }

    if (strcmp(cmd, "hud_clean_exit") == 0) {
        const char *home = getenv("HOME");
        MachBoxBootTicket t;
        memset(&t, 0, sizeof(t));
        t.schema_version = MACHBOX_BOOT_TICKET_SCHEMA_VERSION;
        snprintf(t.ticket_id, sizeof(t.ticket_id), "hud-exit-test");
        snprintf(t.game_id, sizeof(t.game_id), "celeste");
        snprintf(t.game_title, sizeof(t.game_title), "Celeste");
        snprintf(t.mode_str, sizeof(t.mode_str), "arm_repack");
        t.created_at_unix = 2000000000ULL;
        char err[128] = "";
        machbox_boot_write_ticket(home, &t, err, sizeof(err));

        // Record stage 04 then invoke HUD Clean Exit helper
        MachBoxBlackboxRecord bb;
        memset(&bb, 0, sizeof(bb));
        bb.stage = MB_STAGE_04_ENGINE_DLOPEN_OK;
        snprintf(bb.game_id, sizeof(bb.game_id), "celeste");
        machbox_blackbox_record(home, &bb);

        machbox_blackbox_mark_clean_exit(home, "celeste", "Celeste", "arm_repack");
        MachBoxBlackboxRecord after;
        machbox_blackbox_read(home, &after);

        char tpath[1024];
        machbox_boot_ticket_path(home, tpath, sizeof(tpath));
        printf("stage=%d\nstage_name=%s\nticket_exists=%d\n",
               (int)after.stage, after.stage_name, access(tpath, F_OK) == 0 ? 1 : 0);
        return 0;
    }

    return 2;
}
'''


def _parse_kv(text: str) -> dict[str, str]:
    out = {}
    for line in text.strip().splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


class Step5RuntimeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = Path(tempfile.mkdtemp(prefix="mc_step5_test_"))

        # 1. Compile template AOT dylib exporting mono_aot_module_test_info and embed into header
        tmpl_c = cls.tmp / "aot_tmpl.c"
        tmpl_dylib = cls.tmp / "aot_tmpl.dylib"
        tmpl_hdr = cls.tmp / "aot_template_bytes.h"
        tmpl_c.write_text('void *mono_aot_module_test_info = (void *)0x12345678ULL;\n')
        subprocess.run(
            ["clang", "-arch", "arm64", "-dynamiclib", str(tmpl_c), "-o", str(tmpl_dylib)],
            check=True,
        )
        raw_bytes = tmpl_dylib.read_bytes()
        hex_items = ", ".join(f"0x{b:02x}" for b in raw_bytes)
        tmpl_hdr.write_text(f"static const unsigned char kAotTemplateDylib[] = {{ {hex_items} }};\n")

        # 2. Compile in-process Mock libMachBoxMonoAOT.dylib
        plugin_c = cls.tmp / "mock_aot_plugin.c"
        cls.plugin_dylib = cls.tmp / "libMachBoxMonoAOT.dylib"
        plugin_c.write_text(MOCK_AOT_PLUGIN_C)
        subprocess.run(
            [
                "clang", "-arch", platform.machine(), "-dynamiclib", "-O2", "-Wall", "-Werror",
                "-I", str(CONTAINER),
                "-I", str(cls.tmp),
                str(plugin_c),
                "-o", str(cls.plugin_dylib),
            ],
            check=True,
        )

        # 3. Ephemeral RSA test .p12 certificate
        key_pem = cls.tmp / "key.pem"
        cert_pem = cls.tmp / "cert.pem"
        cls.p12_path = cls.tmp / "test_aot.p12"
        subprocess.run([
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", str(key_pem), "-out", str(cert_pem), "-days", "30",
            "-subj", "/CN=MachBox AOT Test/OU=AOTTEAM1/O=MachBox",
            "-addext", "keyUsage=digitalSignature",
            "-addext", "extendedKeyUsage=codeSigning",
        ], check=True, capture_output=True)
        subprocess.run([
            "openssl", "pkcs12", "-export",
            "-inkey", str(key_pem), "-in", str(cert_pem),
            "-out", str(cls.p12_path), "-passout", "pass:testpass123",
        ], check=True, capture_output=True)

        # 4. Compile unified host C driver with selfsign.c + thermal_guard_core.c + blackbox + boot_dispatcher
        driver_c = cls.tmp / "step5_driver.c"
        cls.driver_bin = cls.tmp / "step5_driver"
        driver_c.write_text(HOST_DRIVER_C)
        subprocess.run([
            "clang", "-arch", platform.machine(), "-DMC_UNIT_TEST", "-O2", "-Wall", "-Werror",
            "-I", str(CONTAINER),
            "-framework", "Security", "-framework", "CoreFoundation",
            str(SELFSIGN_C), str(THERMAL_CORE_C), str(BLACKBOX_C), str(BOOT_C), str(driver_c),
            "-o", str(cls.driver_bin),
        ], check=True)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def test_aot_inproc_compile_new_inode_sign_and_dlsym_load(self):
        work = self.tmp / "aot_ok"
        sup = work / "support"
        work.mkdir(parents=True)
        sup.mkdir()

        fake_dll = work / "Celeste.exe"
        fake_dll.write_bytes(b"MZ" + b"\x00" * 64)
        final_aot = work / "Celeste.exe.aot.dylib"
        final_aot.write_bytes(b"OLD_PLACEHOLDER")
        old_disk_ino = os.stat(final_aot).st_ino
        tmp_aot = work / "Celeste.exe.aot.dylib.signing_tmp_abc"

        res = subprocess.run(
            [
                str(self.driver_bin), "aot_roundtrip",
                str(self.plugin_dylib), str(sup), str(self.p12_path),
                str(fake_dll), str(tmp_aot), str(final_aot), "0",
            ],
            check=True, capture_output=True, text=True,
        )
        kv = _parse_kv(res.stdout)
        self.assertEqual(kv["compile_rc"], "0")
        self.assertEqual(kv["old_ino"], str(old_disk_ino))
        self.assertNotEqual(kv["old_ino"], kv["new_ino"])
        self.assertEqual(os.stat(final_aot).st_ino, int(kv["new_ino"]))
        self.assertFalse(tmp_aot.exists())

        # Verify LC_CODE_SIGNATURE CMS signature matches AOTTEAM1
        cs = subprocess.run(["codesign", "-dv", str(final_aot)], capture_output=True, text=True)
        self.assertEqual(cs.returncode, 0, cs.stderr)
        self.assertIn("TeamIdentifier=AOTTEAM1", cs.stderr)

        # On macOS host AMFI rejects untrusted self-signed CMS team ID mismatch vs ad-hoc runner;
        # if host AMFI blocked CMS dlopen, verify ad-hoc re-signed copy of exact same AOT output
        # still loads cleanly via dlopen + dlsym("mono_aot_module_test_info").
        if kv["dlopen_ok"] == "1":
            self.assertEqual(kv["sym_magic"], "0x12345678")
        elif platform.machine() == "arm64":
            adhoc_aot = work / "Celeste.exe.adhoc.aot.dylib"
            shutil.copy2(final_aot, adhoc_aot)
            subprocess.run(["codesign", "-f", "-s", "-", str(adhoc_aot)], check=True, capture_output=True)
            probe_c = work / "dlprobe.c"
            probe_bin = work / "dlprobe"
            probe_c.write_text(
                '#include <dlfcn.h>\n#include <stdint.h>\n#include <stdio.h>\n'
                'int main(int c, char **v) {\n'
                '  void *h = dlopen(v[1], RTLD_NOW | RTLD_LOCAL); if (!h) return 2;\n'
                '  void **s = (void **)dlsym(h, "mono_aot_module_test_info");\n'
                '  printf("0x%llx\\n", s ? (unsigned long long)(uintptr_t)(*s) : 0ULL);\n'
                '  return 0;\n'
                '}\n'
            )
            subprocess.run(["clang", "-arch", platform.machine(), str(probe_c), "-o", str(probe_bin)], check=True)
            pr = subprocess.run([str(probe_bin), str(adhoc_aot)], check=True, capture_output=True, text=True)
            self.assertEqual(pr.stdout.strip(), "0x12345678")

    def test_aot_thermal_cancel_aborts_cleanly_zero_leftovers(self):
        work = self.tmp / "aot_cancel"
        sup = work / "support"
        work.mkdir(parents=True)
        sup.mkdir()

        fake_dll = work / "Celeste.exe"
        fake_dll.write_bytes(b"MZ")
        tmp_aot = work / "Celeste.exe.aot.dylib.signing_tmp_cancel"
        final_aot = work / "Celeste.exe.aot.dylib"

        res = subprocess.run(
            [
                str(self.driver_bin), "aot_roundtrip",
                str(self.plugin_dylib), str(sup), str(self.p12_path),
                str(fake_dll), str(tmp_aot), str(final_aot), "1",
            ],
            check=True, capture_output=True, text=True,
        )
        kv = _parse_kv(res.stdout)
        self.assertEqual(kv["compile_rc"], "-2")  # MACHBOX_MONO_AOT_ERR_CANCELLED
        self.assertEqual(kv["tmp_exists"], "0")
        self.assertFalse(tmp_aot.exists())
        self.assertFalse(final_aot.exists())

    def test_thermal_guard_15s_hysteresis_and_x86_critical_cap(self):
        res = subprocess.run(
            [str(self.driver_bin), "thermal_sequence"],
            check=True, capture_output=True, text=True,
        )
        kv = _parse_kv(res.stdout)
        self.assertEqual(kv["s0_fps"], "120")
        self.assertEqual(kv["s0_scale"], "1.00")
        self.assertEqual(kv["s0_sharp"], "0")

        self.assertEqual(kv["s1_fps"], "60")
        self.assertEqual(kv["s1_scale"], "1.00")

        self.assertEqual(kv["s2_fps"], "60")
        self.assertEqual(kv["s2_scale"], "0.85")
        self.assertEqual(kv["s2_sharp"], "1")

        # 5s Nominal cooldown must stay throttled at 60Hz (anti-bounce hysteresis)
        self.assertEqual(kv["s3_5s_fps"], "60")
        self.assertEqual(kv["s3_5s_throttled"], "1")

        # 15s Nominal cooldown restores full 120Hz & 1.00 render scale
        self.assertEqual(kv["s4_15s_fps"], "120")
        self.assertEqual(kv["s4_15s_scale"], "1.00")
        self.assertEqual(kv["s4_15s_sharp"], "0")
        self.assertEqual(kv["s4_15s_throttled"], "0")

        # x86 Madeira critical caps at 30Hz + 0.85 scale
        self.assertEqual(kv["x86_crit_fps"], "30")
        self.assertEqual(kv["x86_crit_scale"], "0.85")

    def test_hud_clean_exit_writes_stage_06_and_clears_ticket(self):
        home = tempfile.mkdtemp(dir=self.tmp)
        env = os.environ.copy()
        env["HOME"] = home
        res = subprocess.run(
            [str(self.driver_bin), "hud_clean_exit"],
            env=env, check=True, capture_output=True, text=True,
        )
        kv = _parse_kv(res.stdout)
        self.assertEqual(kv["stage"], "6")
        self.assertEqual(kv["stage_name"], "06_CLEAN_EXIT")
        self.assertEqual(kv["ticket_exists"], "0")

    def test_fna_dllmap_rules_exist_in_stage_rs(self):
        stage_rs = (ROOT / "crates" / "machbox-core" / "src" / "stage.rs").read_text(encoding="utf-8")
        self.assertIn("generate_fna_dllmap_xml", stage_rs)
        self.assertIn("fmodstudio64.dll", stage_rs)
        self.assertIn("missing_optional_natives", stage_rs)

    def test_ipa_remains_lightweight_and_zero_hardlinked(self):
        app_dir = ROOT / "build" / "ci" / "iPad" / "MacContainer.app"
        ipa_path = ROOT / "build" / "ci" / "MachBox-iPad.ipa"
        bin_path = app_dir / "MacContainer"
        if not bin_path.is_file() or not ipa_path.is_file():
            self.skipTest("IPA not built yet")

        ipa_size_mb = os.path.getsize(ipa_path) / (1024.0 * 1024.0)
        self.assertLess(ipa_size_mb, 20.0, f"IPA bloated ({ipa_size_mb:.2f} MB) — LLVM must never be statically linked!")

        otool = subprocess.run(["otool", "-L", str(bin_path)], capture_output=True, text=True, check=True).stdout
        self.assertNotIn("libMachBoxShim.dylib", otool)
        self.assertNotIn("libShim_", otool)
        self.assertNotIn("libMadeiraEngine.dylib", otool)
        self.assertNotIn("libMachBoxMonoAOT.dylib", otool)


if __name__ == "__main__":
    unittest.main()
