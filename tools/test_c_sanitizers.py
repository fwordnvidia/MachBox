#!/usr/bin/env python3
"""Host ASan/UBSan stress & malformed-input tests for hand-written C modules."""
from __future__ import annotations
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()


import os
import subprocess
import tempfile
import unittest

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
CONTAINER_DIR = os.path.join(REPO_ROOT, "container")

C_HARNESS = r"""
#include <assert.h>
#include <limits.h>
#include <math.h>
#include <stdint.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "selfsign.h"
#include "boot_dispatcher.h"
#include "crash_blackbox.h"
#include "touch_mouse_core.h"
#include "diag_ring.h"

static void write_bytes(const char *path, const void *data, size_t len) {
    FILE *fp = fopen(path, "wb");
    assert(fp != NULL);
    if (len > 0) {
        size_t w = fwrite(data, 1, len, fp);
        assert(w == len);
    }
    fclose(fp);
}

static void put_le32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xFFu);
    p[1] = (uint8_t)((v >> 8) & 0xFFu);
    p[2] = (uint8_t)((v >> 16) & 0xFFu);
    p[3] = (uint8_t)((v >> 24) & 0xFFu);
}

static void put_be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)((v >> 24) & 0xFFu);
    p[1] = (uint8_t)((v >> 16) & 0xFFu);
    p[2] = (uint8_t)((v >> 8) & 0xFFu);
    p[3] = (uint8_t)(v & 0xFFu);
}

static void check_valid_utf8(const char *s) {
    const unsigned char *p = (const unsigned char *)s;
    while (*p) {
        if (p[0] < 0x80) {
            p += 1;
        } else if ((p[0] & 0xE0) == 0xC0 && p[0] >= 0xC2 && (p[1] & 0xC0) == 0x80) {
            p += 2;
        } else if ((p[0] & 0xF0) == 0xE0 && (p[1] & 0xC0) == 0x80 && (p[2] & 0xC0) == 0x80) {
            assert(!(p[0] == 0xE0 && p[1] < 0xA0));
            assert(!(p[0] == 0xED && p[1] >= 0xA0));
            p += 3;
        } else if ((p[0] & 0xF8) == 0xF0 && p[0] <= 0xF4 &&
                   (p[1] & 0xC0) == 0x80 && (p[2] & 0xC0) == 0x80 && (p[3] & 0xC0) == 0x80) {
            assert(!(p[0] == 0xF0 && p[1] < 0x90));
            assert(!(p[0] == 0xF4 && p[1] >= 0x90));
            p += 4;
        } else {
            fprintf(stderr, "Invalid UTF-8 byte 0x%02x in '%s'\n", p[0], s);
            abort();
        }
    }
}

static void test_selfsign_malformed(const char *tmp) {
    char p1[512], p2[512], team[64], why[256];

    // 1. Truncated header (< 32 bytes)
    snprintf(p1, sizeof(p1), "%s/trunc.bin", tmp);
    uint8_t trunc[12] = {0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0x00, 0x00, 0x01};
    write_bytes(p1, trunc, sizeof(trunc));
    assert(mc_read_macho_team(p1, team, sizeof(team)) != 0);

    // 2. Integer-overflow ncmds / sizeofcmds in Mach-O header
    snprintf(p1, sizeof(p1), "%s/overflow_hdr.bin", tmp);
    uint8_t hdr[64];
    memset(hdr, 0, sizeof(hdr));
    put_le32(hdr + 0, 0xfeedfacfU);
    put_le32(hdr + 4, 0x0100000cU); // ARM64
    put_le32(hdr + 16, 0xFFFFFFFFU); // ncmds
    put_le32(hdr + 20, 0xFFFFFFFFU); // sizeofcmds
    write_bytes(p1, hdr, sizeof(hdr));
    assert(mc_read_macho_team(p1, team, sizeof(team)) != 0);

    // 3. Unaligned load command & 32-bit overflow inside SuperBlob offsets
    snprintf(p1, sizeof(p1), "%s/bad_superblob.bin", tmp);
    uint8_t bad_sb[256];
    memset(bad_sb, 0, sizeof(bad_sb));
    put_le32(bad_sb + 0, 0xfeedfacfU);
    put_le32(bad_sb + 4, 0x0100000cU);
    put_le32(bad_sb + 16, 2);   // ncmds
    put_le32(bad_sb + 20, 32);  // sizeofcmds
    // cmd 0: LC_CODE_SIGNATURE at offset 32 (size 16)
    put_le32(bad_sb + 32, 0x1dU);
    put_le32(bad_sb + 36, 16U);
    put_le32(bad_sb + 40, 128U); // dataoff
    put_le32(bad_sb + 44, 64U);  // datasize
    // cmd 1: unaligned cmdsize = 9
    put_le32(bad_sb + 48, 0x19U);
    put_le32(bad_sb + 52, 9U);
    // SuperBlob at offset 128 with boff overflow
    put_be32(bad_sb + 128, 0xfade0cc0U);
    put_be32(bad_sb + 132, 64U);
    put_be32(bad_sb + 136, 1U);
    put_be32(bad_sb + 140, 0U);          // type = CodeDirectory
    put_be32(bad_sb + 144, 0xFFFFFFE0U); // boff wrap overflow
    write_bytes(p1, bad_sb, sizeof(bad_sb));
    assert(mc_read_macho_team(p1, team, sizeof(team)) != 0);

    // 4. Valid boff, overflow toff = 0xFFFFFFF0 + non-NUL team
    put_be32(bad_sb + 144, 24U);
    put_be32(bad_sb + 128 + 24, 0xfade0c02U);
    put_be32(bad_sb + 128 + 24 + 48, 0xFFFFFFF0U);
    write_bytes(p1, bad_sb, sizeof(bad_sb));
    assert(mc_read_macho_team(p1, team, sizeof(team)) != 0);

    // 5. Reject src == dst (same path & same hardlink inode) in mc_sign_new_inode_atomic
    snprintf(p1, sizeof(p1), "%s/same_src.dylib", tmp);
    snprintf(p2, sizeof(p2), "%s/same_hardlink.dylib", tmp);
    write_bytes(p1, bad_sb, sizeof(bad_sb));
    assert(mc_sign_new_inode_atomic(p1, p1, "com.test.same", "TEAM123456", NULL, NULL, NULL, NULL, why, sizeof(why)) != 0);
    assert(strstr(why, "forbidden") != NULL);
    assert(link(p1, p2) == 0);
    why[0] = '\0';
    assert(mc_sign_new_inode_atomic(p1, p2, "com.test.link", "TEAM123456", NULL, NULL, NULL, NULL, why, sizeof(why)) != 0);
    assert(strstr(why, "same inode") != NULL);

    // 6. Verify failure during signing keeps an existing target file intact and cleans up tmp_unsigned_path
    snprintf(p1, sizeof(p1), "%s/bad_tmp.dylib.signing_tmp_unit", tmp);
    snprintf(p2, sizeof(p2), "%s/existing_final.dylib", tmp);
    write_bytes(p1, trunc, sizeof(trunc));
    write_bytes(p2, bad_sb, sizeof(bad_sb));
    int ro_fd = open(p2, O_RDONLY);
    assert(ro_fd >= 0);
    uint64_t old_ino = 0, new_ino = 0;
    assert(mc_sign_new_inode_atomic(p1, p2, "com.test.fail", "TEAM123456", NULL, NULL, &old_ino, &new_ino, why, sizeof(why)) != 0);
    assert(access(p1, F_OK) != 0); // tmp_unsigned_path was cleaned up
    assert(access(p2, F_OK) == 0); // original final_target_path preserved intact!
    close(ro_fd);
    printf("[ASAN/UBSAN] selfsign malformed + src==dst checks passed\n");
}

static void test_boot_dispatcher_malformed(const char *tmp) {
    char home[512], path[1024];
    snprintf(home, sizeof(home), "%s/boot_home", tmp);
    mkdir(home, 0755);
    assert(machbox_boot_ticket_path(home, path, sizeof(path)) == 0);

    // Ensure Library/Caches exists via write + consume
    MachBoxBootTicket t_in, t_out;
    memset(&t_in, 0, sizeof(t_in));
    t_in.schema_version = 1;
    snprintf(t_in.ticket_id, sizeof(t_in.ticket_id), "tid-1");
    snprintf(t_in.game_id, sizeof(t_in.game_id), "gid-1");
    snprintf(t_in.mode_str, sizeof(t_in.mode_str), "arm_native");
    t_in.touch_mouse_mode = 9999u; // illegal enum -> sanitized to 0
    t_in.created_at_unix = 1000000ULL;
    char err[256] = "";
    assert(machbox_boot_write_ticket(home, &t_in, err, sizeof(err)) == 0);
    bool exp = false;
    assert(machbox_boot_consume_ticket(home, 1000005ULL, &t_out, &exp) == BOOT_MODE_ARM);
    assert(!exp && t_out.touch_mouse_mode == 0u);

    // 1. Empty ticket
    write_bytes(path, "", 0);
    assert(machbox_boot_consume_ticket(home, 1000005ULL, &t_out, &exp) == BOOT_MODE_LAUNCHER);
    assert(access(path, F_OK) != 0);

    // 2. Truncated JSON
    const char *trunc_json = "{\"schema_version\": 1, \"mode\": \"x86_madeira\", \"entry_path\": \"/tmp/unterminated";
    write_bytes(path, trunc_json, strlen(trunc_json));
    assert(machbox_boot_consume_ticket(home, 1000005ULL, &t_out, &exp) == BOOT_MODE_LAUNCHER);
    assert(access(path, F_OK) != 0);

    // 3. Super-long path (> 4KB) + illegal mode enum
    char huge[6000];
    memset(huge, 'A', sizeof(huge));
    const char *hdr = "{\"schema_version\":1,\"mode\":\"bad_enum_mode\",\"entry_path\":\"";
    memcpy(huge, hdr, strlen(hdr));
    memcpy(huge + 5900, "\",\"created_at_unix\":1000000}", 29);
    write_bytes(path, huge, 5929);
    assert(machbox_boot_consume_ticket(home, 1000005ULL, &t_out, &exp) == BOOT_MODE_LAUNCHER);

    // 4. Valid JSON envelope, illegal mode enum & touch_mouse_mode=777
    const char *bad_enum = "{\"schema_version\":1,\"mode\":\"invalid_mode\",\"touch_mouse_mode\":777,\"created_at_unix\":1000000}";
    write_bytes(path, bad_enum, strlen(bad_enum));
    assert(machbox_boot_consume_ticket(home, 1000005ULL, &t_out, &exp) == BOOT_MODE_LAUNCHER);
    printf("[ASAN/UBSAN] boot_dispatcher malformed checks passed\n");
}

static void test_touch_mouse_edges(void) {
    MachBoxTouchMouseState st;
    MachBoxTouchMouseOut out;
    MachBoxViewportRect vp;
    machbox_touch_compute_aspect_fit_rect(912.0f, 420.0f, 1280.0f, 720.0f, &vp);

    // 1. Sub-16ms fast tap + rapid second tap
    machbox_touch_mouse_init(&st, MB_TOUCH_MOUSE_DIRECT_TAP);
    machbox_touch_mouse_touch_began(&st, &vp, 456.0f, 210.0f, 100ULL, &out);
    assert(out.count == 1 && out.events[0].kind == MACHBOX_MOUSE_EV_MOVE_ABS);
    machbox_touch_mouse_touch_ended(&st, &vp, 456.0f, 210.0f, 105ULL, &out);
    assert(out.count == 1 && out.events[0].kind == MACHBOX_MOUSE_EV_LEFT_DOWN);
    assert(st.fast_tap_pending_up);
    // Second tap arrives before +8ms tick -> flushes pending LEFT_UP first
    machbox_touch_mouse_touch_began(&st, &vp, 200.0f, 200.0f, 107ULL, &out);
    assert(out.count == 2);
    assert(out.events[0].kind == MACHBOX_MOUSE_EV_LEFT_UP);
    assert(out.events[1].kind == MACHBOX_MOUSE_EV_MOVE_ABS);

    // 2. Exact 380ms long-press boundary
    machbox_touch_mouse_init(&st, MB_TOUCH_MOUSE_DIRECT_TAP);
    machbox_touch_mouse_touch_began(&st, &vp, 456.0f, 210.0f, 1000ULL, &out);
    machbox_touch_mouse_tick(&st, 1016ULL, &out);
    assert(out.count == 1 && out.events[0].kind == MACHBOX_MOUSE_EV_LEFT_DOWN);
    machbox_touch_mouse_tick(&st, 1379ULL, &out);
    assert(out.count == 0 && !st.long_press_fired);
    machbox_touch_mouse_tick(&st, 1380ULL, &out);
    assert(st.long_press_fired && out.trigger_haptic_right_click);
    assert(out.count == 3); // LEFT_UP, RIGHT_DOWN, RIGHT_UP

    // 3. Two-finger wheel scroll + concurrent lift + NaN/Inf protection
    machbox_touch_mouse_init(&st, MB_TOUCH_MOUSE_DIRECT_TAP);
    machbox_touch_mouse_two_finger_began(&st, &vp, 300.0f, 200.0f, 340.0f, 200.0f, 2000ULL, &out);
    machbox_touch_mouse_two_finger_moved(&st, &vp, 300.0f, 240.0f, 340.0f, 240.0f, 2010ULL, &out);
    assert(out.count == 2 && out.events[0].kind == MACHBOX_MOUSE_EV_WHEEL && out.events[0].y == 120);
    machbox_touch_mouse_two_finger_moved(&st, &vp, 300.0f, NAN, 340.0f, INFINITY, 2020ULL, &out);
    machbox_touch_mouse_two_finger_moved(&st, &vp, 300.0f, 1e9f, 340.0f, 1e9f, 2030ULL, &out);
    assert(out.count <= MB_TOUCH_MAX_OUT_EVENTS);
    machbox_touch_mouse_two_finger_ended(&st, &vp, 300.0f, 240.0f, 340.0f, 240.0f, 2040ULL, &out);
    assert(out.count == 0); // scrolled, so no right-click tap

    // 4. Frequent cursor_clipped_or_recentered toggling mid-touch in AUTO mode
    machbox_touch_mouse_init(&st, MB_TOUCH_MOUSE_AUTO);
    machbox_touch_mouse_touch_began(&st, &vp, 456.0f, 210.0f, 3000ULL, &out);
    machbox_touch_mouse_tick(&st, 3020ULL, &out);
    assert(st.left_is_down);
    for (int i = 0; i < 20; i++) {
        MachBoxTouchMouseMode m = machbox_touch_mouse_update_cursor_state(&st, (i % 2) == 0, (i % 2) == 1);
        assert(m == ((i % 2) ? MB_TOUCH_MOUSE_CAMERA_3D : MB_TOUCH_MOUSE_DIRECT_TAP));
        machbox_touch_mouse_touch_moved(&st, &vp, 456.0f + (float)i, 210.0f, 3030ULL + (uint64_t)i, &out);
    }
    // End while cursor_clipped_or_recentered == true (effective_mode == CAMERA_3D)
    machbox_touch_mouse_touch_ended(&st, &vp, 476.0f, 210.0f, 3100ULL, &out);
    assert(!st.left_is_down && !st.finger_down);
    // NaN/UINT64_MAX edge
    machbox_touch_mouse_touch_began(&st, &vp, NAN, INFINITY, UINT64_MAX - 2ULL, &out);
    machbox_touch_mouse_touch_ended(&st, &vp, NAN, -INFINITY, UINT64_MAX - 1ULL, &out);
    machbox_touch_mouse_tick(&st, UINT64_MAX, &out);
    printf("[ASAN/UBSAN] touch_mouse_core edge + mode-toggle checks passed\n");
}

static void test_diag_ring_and_blackbox(const char *tmp) {
    char log_path[512], home[512], bb_path[1024];
    snprintf(log_path, sizeof(log_path), "%s/ring_stress.log", tmp);
    snprintf(home, sizeof(home), "%s/bb_home", tmp);
    mkdir(home, 0755);

    machbox_diag_reset_for_test();
    machbox_diag_set_log_path(log_path);

    // 1. >150 wrap-around + overlong line + raw non-UTF-8 byte stream
    char long_line[512];
    memset(long_line, 'X', sizeof(long_line) - 1);
    long_line[sizeof(long_line) - 1] = '\0';
    // Inject invalid UTF-8 bytes & valid Chinese bytes
    const uint8_t raw_bytes[] = {0xFF, 0xFE, 0x80, 0xC0, 0xE2, 0x28, 0xA1, 0xE4, 0xB8, 0xAD, 0xED, 0xA0, 0x80, 0x0A, 0x00};
    for (int i = 1; i <= 260; i++) {
        if (i % 3 == 0) {
            machbox_diag_log(MB_DIAG_WARN, "FUZZ", "raw=%s|%s", (const char *)raw_bytes, long_line);
        } else {
            machbox_diag_log(MB_DIAG_INFO, "STRESS", "msg_%d_%s", i, long_line);
        }
    }
    assert(machbox_diag_total_count() == 260);
    MachBoxDiagEntry recent[MACHBOX_DIAG_RING_CAP];
    size_t got = machbox_diag_copy_recent(recent, MACHBOX_DIAG_RING_CAP);
    assert(got == MACHBOX_DIAG_RING_CAP);
    assert(recent[0].seq == 111 && recent[got - 1].seq == 260);
    for (size_t i = 0; i < got; i++) {
        check_valid_utf8(recent[i].message);
    }

    char tiny[24];
    size_t lines = machbox_diag_format_recent(tiny, sizeof(tiny), true, 5);
    assert(lines >= 1);
    assert(strlen(tiny) < sizeof(tiny));

    // 2. crash_blackbox invalid stage & non-UTF-8
    MachBoxBlackboxRecord rec;
    memset(&rec, 0, sizeof(rec));
    rec.stage = MB_STAGE_04_ENGINE_DLOPEN_OK;
    snprintf(rec.game_id, sizeof(rec.game_id), "fuzz_game");
    snprintf(rec.last_error_detail, sizeof(rec.last_error_detail), "%s", (const char *)raw_bytes);
    assert(machbox_blackbox_record(home, &rec) == 0);
    MachBoxBlackboxRecord read_rec;
    assert(machbox_blackbox_read(home, &read_rec) == 0);
    check_valid_utf8(read_rec.last_error_detail);

    assert(machbox_blackbox_path(home, bb_path, sizeof(bb_path)) == 0);
    const char *bad_stage = "{\"stage\":9999,\"stage_name\":\"BAD\",\"game_id\":\"g\"}";
    write_bytes(bb_path, bad_stage, strlen(bad_stage));
    assert(machbox_blackbox_read(home, &read_rec) == 0);
    assert(read_rec.stage == MB_STAGE_NONE);
    printf("[ASAN/UBSAN] diag_ring + crash_blackbox stress & UTF-8 checks passed\n");
}

int main(int argc, char **argv) {
    assert(argc >= 2);
    const char *tmp = argv[1];
    test_selfsign_malformed(tmp);
    test_boot_dispatcher_malformed(tmp);
    test_touch_mouse_edges();
    test_diag_ring_and_blackbox(tmp);
    printf("ALL_C_SANITIZER_TESTS_OK\n");
    return 0;
}
"""


class CSanitizerTests(unittest.TestCase):
    def test_asan_ubsan_malformed_and_boundary_inputs(self):
        with tempfile.TemporaryDirectory() as tmp:
            harness_c = os.path.join(tmp, "c_sanitizer_harness.c")
            bin_path = os.path.join(tmp, "c_sanitizer_harness")
            with open(harness_c, "w", encoding="utf-8") as f:
                f.write(C_HARNESS)

            cmd = [
                "clang",
                "-fsanitize=address,undefined",
                "-fno-omit-frame-pointer",
                "-g",
                "-O1",
                "-Wall",
                "-Werror",
                f"-I{CONTAINER_DIR}",
                f"-I{os.path.join(CONTAINER_DIR, 'include')}",
                harness_c,
                os.path.join(CONTAINER_DIR, "selfsign.c"),
                os.path.join(CONTAINER_DIR, "boot_dispatcher.c"),
                os.path.join(CONTAINER_DIR, "crash_blackbox.c"),
                os.path.join(CONTAINER_DIR, "touch_mouse_core.c"),
                os.path.join(CONTAINER_DIR, "diag_ring.c"),
                "-framework",
                "CoreFoundation",
                "-framework",
                "Security",
                "-lm",
                "-pthread",
                "-o",
                bin_path,
            ]
            subprocess.run(cmd, check=True)

            env = os.environ.copy()
            env["ASAN_OPTIONS"] = "detect_leaks=0:abort_on_error=1"
            env["UBSAN_OPTIONS"] = "print_stacktrace=1:halt_on_error=1"
            res = subprocess.run(
                [bin_path, tmp],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(
                res.returncode,
                0,
                msg=f"Sanitizer binary failed (rc={res.returncode}):\n{res.stdout}\n{res.stderr}",
            )
            self.assertIn("ALL_C_SANITIZER_TESTS_OK", res.stdout)


if __name__ == "__main__":
    unittest.main()
