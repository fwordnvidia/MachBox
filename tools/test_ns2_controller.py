#!/usr/bin/env python3
"""Host unit tests for vendored Switch 2 (Joy-Con 2 / Pro 2) BLE codecs & transforms."""
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import ctypes
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
NS2_DIR = os.path.join(ROOT, "shim", "ns2ble")

NS2_KIND_NONE = 0
NS2_KIND_PRO = 1
NS2_KIND_JOYCON_L = 2
NS2_KIND_JOYCON_R = 3
NS2_KIND_JOYCON_PAIR = 4

NS2_WAKE_UNKNOWN = 0
NS2_WAKE_PAIRING = 1
NS2_WAKE_US = 2
NS2_WAKE_OTHER = 3

NS2_ASSIGN_NONE = 0
NS2_ASSIGN_WHOLE = 1
NS2_ASSIGN_SINGLE = 2
NS2_ASSIGN_HALF = 3


class NS2RawInput(ctypes.Structure):
    _fields_ = [
        ("buttons", ctypes.c_uint64),
        ("lx", ctypes.c_uint16),
        ("ly", ctypes.c_uint16),
        ("rx", ctypes.c_uint16),
        ("ry", ctypes.c_uint16),
    ]


class NS2State(ctypes.Structure):
    _fields_ = [
        ("buttons", ctypes.c_uint64),
        ("lx", ctypes.c_int32),
        ("ly", ctypes.c_int32),
        ("rx", ctypes.c_int32),
        ("ry", ctypes.c_int32),
    ]


class NS2Mouse(ctypes.Structure):
    _fields_ = [
        ("known", ctypes.c_uint8),
        ("kind", ctypes.c_int),
        ("x", ctypes.c_int16),
        ("y", ctypes.c_int16),
        ("surface", ctypes.c_uint16),
        ("distance", ctypes.c_uint16),
        ("host_timestamp_us", ctypes.c_uint64),
    ]


class NS2Vibration(ctypes.Structure):
    _fields_ = [
        ("low_amp", ctypes.c_float),
        ("low_freq", ctypes.c_float),
        ("high_amp", ctypes.c_float),
        ("high_freq", ctypes.c_float),
    ]


def _compile_ns2_codec_dylib(tmpdir):
    out_dylib = os.path.join(tmpdir, "libns2codecs.dylib")
    c_files = [
        os.path.join(NS2_DIR, name)
        for name in ("NS2Input.c", "NS2JoyCon.c", "NS2Motion.c", "NS2Rumble.c", "NS2Bond.c", "NS2Keep.c")
    ]
    cmd = ["clang", "-shared", "-fPIC", "-O2", "-I", NS2_DIR, *c_files, "-lm", "-o", out_dylib]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"clang failed: {r.stderr}")
    lib = ctypes.CDLL(out_dylib)

    lib.ns2_kind_from_manufacturer.argtypes = [ctypes.POINTER(ctypes.c_uint8), ctypes.c_size_t]
    lib.ns2_kind_from_manufacturer.restype = ctypes.c_int

    lib.ns2_advert_wake.argtypes = [
        ctypes.POINTER(ctypes.c_uint8), ctypes.c_size_t, ctypes.POINTER(ctypes.c_uint8)
    ]
    lib.ns2_advert_wake.restype = ctypes.c_int

    lib.ns2_decode_input_report.argtypes = [
        ctypes.c_uint, ctypes.POINTER(ctypes.c_uint8), ctypes.c_size_t, ctypes.POINTER(NS2RawInput)
    ]
    lib.ns2_decode_input_report.restype = ctypes.c_int

    lib.ns2_decode_side_buttons.argtypes = [ctypes.POINTER(ctypes.c_uint8), ctypes.c_size_t]
    lib.ns2_decode_side_buttons.restype = ctypes.c_int

    lib.ns2_joycon_raw.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.POINTER(NS2State)]
    lib.ns2_joycon_raw.restype = None

    lib.ns2_joycon_raw_to_sideways.argtypes = [ctypes.c_int, ctypes.POINTER(NS2State)]
    lib.ns2_joycon_raw_to_sideways.restype = None

    lib.ns2_joycon_pair_state.argtypes = [
        ctypes.POINTER(NS2State), ctypes.POINTER(NS2State), ctypes.POINTER(NS2State)
    ]
    lib.ns2_joycon_pair_state.restype = None

    lib.ns2_decode_report05_mouse.argtypes = [
        ctypes.POINTER(ctypes.c_uint8), ctypes.c_size_t, ctypes.POINTER(NS2Mouse)
    ]
    lib.ns2_decode_report05_mouse.restype = ctypes.c_int

    lib.ns2_encode_rumble_for.argtypes = [
        ctypes.c_int, ctypes.POINTER(NS2Vibration), ctypes.c_uint8, ctypes.c_float, ctypes.POINTER(ctypes.c_uint8)
    ]
    lib.ns2_encode_rumble_for.restype = None
    return lib


class TestNS2ControllerCodecs(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if sys.platform != "darwin" or not shutil.which("clang"):
            raise unittest.SkipTest("clang on macOS is required to compile Switch 2 C codecs")
        cls._tmp = tempfile.TemporaryDirectory()
        cls.lib = _compile_ns2_codec_dylib(cls._tmp.name)

    @classmethod
    def tearDownClass(cls):
        if hasattr(cls, "_tmp"):
            cls._tmp.cleanup()

    def test_manufacturer_pid_and_wake_detection(self):
        cases = [
            (0x2069, NS2_KIND_PRO),
            (0x2067, NS2_KIND_JOYCON_L),
            (0x2066, NS2_KIND_JOYCON_R),
            (0x9999, NS2_KIND_NONE),
        ]
        for pid, expected_kind in cases:
            buf = (ctypes.c_uint8 * 18)()
            buf[0], buf[1] = 0x53, 0x05
            buf[5], buf[6] = 0x7E, 0x05
            buf[7], buf[8] = pid & 0xFF, (pid >> 8) & 0xFF
            self.assertEqual(self.lib.ns2_kind_from_manufacturer(buf, 18), expected_kind)
            if expected_kind != NS2_KIND_NONE:
                self.assertEqual(self.lib.ns2_advert_wake(buf, 18, None), NS2_WAKE_PAIRING)
                buf[12] = 0xAA
                our = (ctypes.c_uint8 * 6)(0xAA, 0, 0, 0, 0, 0)
                self.assertEqual(self.lib.ns2_advert_wake(buf, 18, our), NS2_WAKE_US)

    def test_report05_decode_and_sideways_transform(self):
        pkt = (ctypes.c_uint8 * 63)()
        # report05 bytes+4: bit 18 -> bit14(RIGHT) on Left JC; + side byte[2] 0x20=SL_L, 0x10=SR_L
        pkt[4 + 2] = (1 << (18 - 16)) | 0x20
        pkt[4 + 0] = 0x00
        # Left stick raw: x=0x123, y=0x456
        pkt[10] = 0x23
        pkt[11] = ((0x456 & 0xF) << 4) | 0x1
        pkt[12] = 0x45

        raw = NS2RawInput()
        self.assertEqual(self.lib.ns2_decode_input_report(5, pkt, 63, ctypes.byref(raw)), 1)
        self.assertEqual(raw.lx, 0x123)
        self.assertEqual(raw.ly, 0x456)
        side = self.lib.ns2_decode_side_buttons(pkt, 63)
        self.assertEqual(side & 1, 1)  # NS2_SIDE_SL_L

        # Raw -> Sideways on Left Joy-Con: D-pad DOWN (bit 15) rotates to east (A = bit 0), stick (lx, ly) -> (-ly, lx)
        st = NS2State(buttons=(1 << 15), lx=1000, ly=-2000, rx=0, ry=0)
        self.lib.ns2_joycon_raw(NS2_KIND_JOYCON_L, 1 | 2, ctypes.byref(st))
        self.lib.ns2_joycon_raw_to_sideways(NS2_KIND_JOYCON_L, ctypes.byref(st))
        self.assertEqual(st.buttons & 1, 1)           # A bit set
        self.assertNotEqual(st.buttons & (1 << 6), 0) # L shoulder from SL_L
        self.assertNotEqual(st.buttons & (1 << 7), 0) # R shoulder from SR_L
        self.assertEqual(st.lx, 2000)
        self.assertEqual(st.ly, 1000)

    def test_pair_union_and_mouse_wraparound(self):
        left = NS2State(buttons=(1 << 6) | (1 << 13), lx=12000, ly=-4000, rx=0, ry=0)
        right = NS2State(buttons=(1 << 0) | (1 << 7), lx=0, ly=0, rx=5000, ry=15000)
        pair = NS2State()
        self.lib.ns2_joycon_pair_state(ctypes.byref(left), ctypes.byref(right), ctypes.byref(pair))
        self.assertEqual(pair.buttons, left.buttons | right.buttons)
        self.assertEqual((pair.lx, pair.ly, pair.rx, pair.ry), (12000, -4000, 5000, 15000))

        # Mouse block inside report05: x=32760 (near int16 wrap), y=-32760, surface=0x1234, distance=0
        pkt = (ctypes.c_uint8 * 63)()
        pkt[0x10] = 32760 & 0xFF
        pkt[0x11] = (32760 >> 8) & 0xFF
        pkt[0x12] = (-32760) & 0xFF
        pkt[0x13] = ((-32760) >> 8) & 0xFF
        pkt[0x14], pkt[0x15] = 0x34, 0x12
        pkt[0x17] = 0
        m = NS2Mouse()
        self.assertEqual(self.lib.ns2_decode_report05_mouse(pkt, 63, ctypes.byref(m)), 1)
        self.assertEqual((m.known, m.x, m.y, m.surface, m.distance), (1, 32760, -32760, 0x1234, 0))

        # Wrap-around delta when moving +16 across int16 max boundary
        prev_x = 32760
        next_x = -32760
        dx = ctypes.c_int16(next_x - prev_x).value
        self.assertEqual(dx, 16)

    def test_hd_rumble_encoding_pro_vs_joycon(self):
        vals = (NS2Vibration * 2)(
            NS2Vibration(0.6, 160.0, 0.3, 320.0),
            NS2Vibration(0.8, 160.0, 0.5, 320.0),
        )
        out_pro = (ctypes.c_uint8 * 42)()
        out_jc_l = (ctypes.c_uint8 * 42)()
        self.lib.ns2_encode_rumble_for(NS2_KIND_PRO, vals, 3, 2.0, out_pro)
        self.lib.ns2_encode_rumble_for(NS2_KIND_JOYCON_L, vals, 3, 2.0, out_jc_l)
        # Pro populates both motor blocks (offset 1 and 17); Joy-Con L populates only offset 1 and zeros 17..41
        self.assertEqual(out_pro[1] & 0xF0, 0x50)
        self.assertEqual(out_pro[17] & 0xF0, 0x50)
        self.assertEqual(out_jc_l[1] & 0xF0, 0x50)
        self.assertTrue(all(out_jc_l[i] == 0 for i in range(17, 42)))

    def test_bond_address_parsing_and_host_wiring(self):
        self.lib.ns2_parse_bt_address.argtypes = [ctypes.c_char_p, ctypes.POINTER(ctypes.c_uint8)]
        self.lib.ns2_parse_bt_address.restype = ctypes.c_int
        self.lib.ns2_advert_connect.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int]
        self.lib.ns2_advert_connect.restype = ctypes.c_int
        self.lib.ns2_bond_command.argtypes = [
            ctypes.c_uint, ctypes.POINTER(ctypes.c_uint8), ctypes.POINTER(ctypes.c_uint8),
            ctypes.POINTER(ctypes.c_uint8), ctypes.POINTER(ctypes.c_uint8)
        ]
        self.lib.ns2_bond_command.restype = ctypes.c_size_t

        le = (ctypes.c_uint8 * 6)()
        self.assertEqual(self.lib.ns2_parse_bt_address(b"12:34:56:78:9a:bc", le), 1)
        self.assertEqual(list(le), [0xBC, 0x9A, 0x78, 0x56, 0x34, 0x12])
        self.assertEqual(self.lib.ns2_parse_bt_address(b"00:00:00:00:00:00", le), 0)
        self.assertEqual(self.lib.ns2_parse_bt_address(b"invalid-mac", le), 0)

        # When host_known=0, WAKE_OTHER is still allowed so pairing-less scan works;
        # when host_known=1, Joy-Con waking another console is skipped, while WAKE_US/WAKE_PAIRING connect.
        self.assertEqual(self.lib.ns2_advert_connect(NS2_KIND_JOYCON_L, NS2_WAKE_OTHER, 0), 1)
        self.assertEqual(self.lib.ns2_advert_connect(NS2_KIND_JOYCON_L, NS2_WAKE_OTHER, 1), 0)
        self.assertEqual(self.lib.ns2_advert_connect(NS2_KIND_JOYCON_L, NS2_WAKE_US, 1), 1)
        self.assertEqual(self.lib.ns2_advert_connect(NS2_KIND_JOYCON_R, NS2_WAKE_PAIRING, 1), 1)

        # Source contracts in AppKit_NS2Controller.m, NS2Transport.m, AppKit_HapticsEngine.m, lan_import.m
        with open(os.path.join(ROOT, "shim", "overrides", "AppKit_NS2Controller.m"), "r", encoding="utf-8") as f:
            ctrl_src = f.read()
        self.assertIn("ShimNS2SetBondHostAddress", ctrl_src)
        self.assertIn("UIApplicationDidBecomeActiveNotification", ctrl_src)
        self.assertIn("if ([ud objectForKey:kNS2EnabledKey] == nil) return YES;", ctrl_src)
        self.assertIn("ns2_set_bond_host(", ctrl_src)
        self.assertIn("kind == NS2_KIND_JOYCON_PAIR || kind == NS2_KIND_JOYCON_L", ctrl_src)
        self.assertIn("kind == NS2_KIND_JOYCON_PAIR || kind == NS2_KIND_JOYCON_R", ctrl_src)
        self.assertIn("ShimNS2ShouldRunMouseTimer", ctrl_src)
        self.assertIn("gNS2LastKind != NS2_KIND_PRO", ctrl_src)
        self.assertIn("CBManagerAuthorizationAllowedAlways", ctrl_src)

        with open(os.path.join(NS2_DIR, "NS2Transport.m"), "r", encoding="utf-8") as f:
            tr_src = f.read()
        self.assertIn("if (!ns2_advert_connect(found, wake, bondEnabled))", tr_src)
        self.assertIn("if (wake != NS2_WAKE_PAIRING && retryAfter[peripheral.identifier].unsignedLongLongValue > now_ns()) return;", tr_src)
        self.assertIn("[self presentLinkOtherThan:nil] != nil", tr_src)
        self.assertGreaterEqual(tr_src.count("if (wasSplit) emit_player_gone();"), 2)
        self.assertIn("playerCallback = NULL; assignCallback = NULL; pressCallback = NULL; acceptFilter = NULL;", tr_src)

        with open(os.path.join(ROOT, "shim", "overrides", "AppKit_HapticsEngine.m"), "r", encoding="utf-8") as f:
            hap_src = f.read()
        self.assertIn("BOOL hasNS2Bridge = (ShimResolveNS2IsConnected() != NULL);", hap_src)
        self.assertIn("!CHHapticEngine.capabilitiesForHardware.supportsHaptics && !simTelemetry && !hasNS2Bridge", hap_src)

        with open(os.path.join(ROOT, "container", "lan_import.m"), "r", encoding="utf-8") as f:
            lan_src = f.read()
        self.assertIn("ns2_bond_host", lan_src)
        self.assertIn("ShimNS2SetBondHostAddress", lan_src)

    def test_ble_state_machine_decisions(self):
        self.lib.ns2_advert_connect.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int]
        self.lib.ns2_advert_connect.restype = ctypes.c_int
        self.lib.ns2_rearm_after_disconnect.argtypes = [ctypes.c_int, ctypes.c_int]
        self.lib.ns2_rearm_after_disconnect.restype = ctypes.c_int
        self.lib.ns2_link_idle.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int]
        self.lib.ns2_link_idle.restype = ctypes.c_int
        self.lib.ns2_scan_wants_other_side.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int]
        self.lib.ns2_scan_wants_other_side.restype = ctypes.c_int
        self.lib.ns2_link_failure_stops_scan.argtypes = [ctypes.c_int]
        self.lib.ns2_link_failure_stops_scan.restype = ctypes.c_int
        self.lib.ns2_pro_direct_pending.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int]
        self.lib.ns2_pro_direct_pending.restype = ctypes.c_int
        self.lib.ns2_pro_take_pairing.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int]
        self.lib.ns2_pro_take_pairing.restype = ctypes.c_int
        self.lib.ns2_pro_rescan_after_drop.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int]
        self.lib.ns2_pro_rescan_after_drop.restype = ctypes.c_int
        self.lib.ns2_output_kind.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int]
        self.lib.ns2_output_kind.restype = ctypes.c_int
        self.lib.ns2_joycon_split_wanted.argtypes = [ctypes.c_int, ctypes.c_int]
        self.lib.ns2_joycon_split_wanted.restype = ctypes.c_int
        self.lib.ns2_assign_gesture_of.argtypes = [ctypes.c_int, ctypes.c_uint64, ctypes.c_int]
        self.lib.ns2_assign_gesture_of.restype = ctypes.c_int
        self.lib.ns2_keepalive_due.argtypes = [ctypes.c_uint64, ctypes.c_uint64]
        self.lib.ns2_keepalive_due.restype = ctypes.c_int
        self.lib.ns2_step_required.argtypes = [ctypes.c_uint]
        self.lib.ns2_step_required.restype = ctypes.c_int
        self.lib.ns2_input_length_ok.argtypes = [ctypes.c_size_t]
        self.lib.ns2_input_length_ok.restype = ctypes.c_int
        self.lib.ns2_bond_command.argtypes = [
            ctypes.c_uint, ctypes.POINTER(ctypes.c_uint8), ctypes.POINTER(ctypes.c_uint8),
            ctypes.POINTER(ctypes.c_uint8), ctypes.POINTER(ctypes.c_uint8)
        ]
        self.lib.ns2_bond_command.restype = ctypes.c_size_t
        self.lib.ns2_bond_reply.argtypes = [ctypes.POINTER(ctypes.c_uint8), ctypes.c_size_t]
        self.lib.ns2_bond_reply.restype = ctypes.c_int

        # 1. Advert accept matrix
        for kind in (NS2_KIND_PRO, NS2_KIND_JOYCON_L, NS2_KIND_JOYCON_R):
            for wake in (NS2_WAKE_UNKNOWN, NS2_WAKE_PAIRING, NS2_WAKE_US, NS2_WAKE_OTHER):
                for host_known in (0, 1):
                    exp = 0 if (host_known == 1 and wake == NS2_WAKE_OTHER and kind in (NS2_KIND_JOYCON_L, NS2_KIND_JOYCON_R)) else 1
                    self.assertEqual(self.lib.ns2_advert_connect(kind, wake, host_known), exp)

        # 2. Rearm & idle link rules
        for sr in (0, 1):
            for sf in (0, 1):
                self.assertEqual(self.lib.ns2_rearm_after_disconnect(sr, sf), 1 if (sr and not sf) else 0)
        for ww in (0, 1):
            for sr in (0, 1):
                for conn in (0, 1):
                    self.assertEqual(self.lib.ns2_link_idle(ww, sr, conn), 1 if (ww and not sr and not conn) else 0)

        # 3. Scan continuation, failure handling, Pro direct-pending takeover
        self.assertEqual(self.lib.ns2_scan_wants_other_side(NS2_KIND_JOYCON_L, 0, 0), 1)
        self.assertEqual(self.lib.ns2_scan_wants_other_side(NS2_KIND_JOYCON_R, 1, 1), 0)
        self.assertEqual(self.lib.ns2_scan_wants_other_side(NS2_KIND_PRO, 1, 0), 0)
        self.assertEqual(self.lib.ns2_link_failure_stops_scan(NS2_KIND_PRO), 1)
        self.assertEqual(self.lib.ns2_link_failure_stops_scan(NS2_KIND_JOYCON_L), 0)
        self.assertEqual(self.lib.ns2_link_failure_stops_scan(NS2_KIND_JOYCON_R), 0)
        self.assertEqual(self.lib.ns2_pro_direct_pending(NS2_KIND_PRO, 0, 0), 1)
        self.assertEqual(self.lib.ns2_pro_direct_pending(NS2_KIND_PRO, 1, 0), 0)
        self.assertEqual(self.lib.ns2_pro_take_pairing(NS2_KIND_PRO, 0, 0, NS2_KIND_PRO, NS2_WAKE_PAIRING), 1)
        self.assertEqual(self.lib.ns2_pro_take_pairing(NS2_KIND_PRO, 1, 0, NS2_KIND_PRO, NS2_WAKE_PAIRING), 0)
        self.assertEqual(self.lib.ns2_pro_rescan_after_drop(NS2_KIND_PRO, 0, 0), 1)
        self.assertEqual(self.lib.ns2_pro_rescan_after_drop(NS2_KIND_PRO, 1, 0), 0)

        # 4. Pair output kind & split/assign gestures
        self.assertEqual(self.lib.ns2_output_kind(NS2_KIND_JOYCON_L, 1, NS2_KIND_JOYCON_R, 1), NS2_KIND_JOYCON_PAIR)
        self.assertEqual(self.lib.ns2_output_kind(NS2_KIND_JOYCON_L, 1, NS2_KIND_JOYCON_R, 0), NS2_KIND_JOYCON_L)
        self.assertEqual(self.lib.ns2_output_kind(NS2_KIND_JOYCON_L, 0, NS2_KIND_JOYCON_R, 1), NS2_KIND_JOYCON_R)
        self.assertEqual(self.lib.ns2_output_kind(NS2_KIND_JOYCON_L, 1, NS2_KIND_JOYCON_L, 1), NS2_KIND_JOYCON_L)
        self.assertEqual(self.lib.ns2_output_kind(NS2_KIND_JOYCON_L, 0, NS2_KIND_JOYCON_R, 0), NS2_KIND_NONE)

        self.assertEqual(self.lib.ns2_joycon_split_wanted(NS2_KIND_JOYCON_L, 1 | 2), 1)
        self.assertEqual(self.lib.ns2_joycon_split_wanted(NS2_KIND_JOYCON_L, 1), 0)
        self.assertEqual(self.lib.ns2_joycon_split_wanted(NS2_KIND_JOYCON_R, 4 | 8), 1)
        self.assertEqual(self.lib.ns2_assign_gesture_of(NS2_KIND_PRO, (1 << 6) | (1 << 7), 0), NS2_ASSIGN_WHOLE)
        self.assertEqual(self.lib.ns2_assign_gesture_of(NS2_KIND_JOYCON_L, 0, 1 | 2), NS2_ASSIGN_SINGLE)
        self.assertEqual(self.lib.ns2_assign_gesture_of(NS2_KIND_JOYCON_L, (1 << 6), 0), NS2_ASSIGN_HALF)
        self.assertEqual(self.lib.ns2_assign_gesture_of(NS2_KIND_JOYCON_R, 0, 0), NS2_ASSIGN_NONE)

        # 5. Keepalive, handshake steps, input bounds, and full 4-step bond command sequence
        self.assertEqual(self.lib.ns2_keepalive_due(0, 999_999_999), 0)
        self.assertEqual(self.lib.ns2_keepalive_due(0, 1_000_000_000), 1)
        self.assertEqual(self.lib.ns2_step_required(4), 1)
        self.assertEqual(self.lib.ns2_step_required(6), 1)
        self.assertEqual(self.lib.ns2_step_required(0), 0)
        self.assertEqual(self.lib.ns2_input_length_ok(62), 0)
        self.assertEqual(self.lib.ns2_input_length_ok(63), 1)
        self.assertEqual(self.lib.ns2_input_length_ok(80), 1)
        self.assertEqual(self.lib.ns2_input_length_ok(81), 0)

        host = (ctypes.c_uint8 * 6)(0x11, 0x22, 0x33, 0x44, 0x55, 0x66)
        k1 = (ctypes.c_uint8 * 16)(*range(1, 17))
        k2 = (ctypes.c_uint8 * 16)(*range(17, 33))
        expected = [(0x01, 22), (0x04, 25), (0x02, 25), (0x03, 9)]
        out = (ctypes.c_uint8 * 25)()
        for step, (sub, total_len) in enumerate(expected):
            n = self.lib.ns2_bond_command(step, host, k1, k2, out)
            self.assertEqual(n, total_len)
            self.assertEqual((out[0], out[1], out[2], out[3], out[5]), (0x15, 0x91, 0x01, sub, total_len - 8))
        self.lib.ns2_bond_command(0, host, k1, k2, out)
        self.assertEqual(list(out[10:16]), list(host))
        self.assertEqual(list(out[16:22]), list(host))
        self.lib.ns2_bond_command(1, host, k1, k2, out)
        self.assertEqual(list(out[9:25]), list(k1))
        self.lib.ns2_bond_command(2, host, k1, k2, out)
        self.assertEqual(list(out[9:25]), list(k2))
        self.assertEqual(self.lib.ns2_bond_command(4, host, k1, k2, out), 0)
        ack = (ctypes.c_uint8 * 8)(0x15, 0x01, 0x01, 0x01, 0, 0x78, 0, 0)
        self.assertEqual(self.lib.ns2_bond_reply(ack, 8), 1)
        ack[0] = 0x10
        self.assertEqual(self.lib.ns2_bond_reply(ack, 8), 0)

    def test_ns2_background_suspend_resume_and_rescan_direct_reconnect(self):
        with open(os.path.join(ROOT, "shim", "overrides", "AppKit_NS2Controller.m"), encoding="utf-8") as f:
            appkit_src = f.read()
        with open(os.path.join(NS2_DIR, "NS2Transport.m"), encoding="utf-8") as f:
            transport_src = f.read()
        with open(os.path.join(HERE, "build_container.py"), encoding="utf-8") as f:
            build_src = f.read()
        for needle in ("gNS2SuspendedInBg", "if (ns2_suspend())", "if (ns2_resume())", "NS2_STATUS_PAUSED", "NS2_STATUS_CONNECTING"):
            self.assertIn(needle, appkit_src)
        self.assertIn("connectRememberedPeripherals", transport_src)
        self.assertGreaterEqual(transport_src.count("[self connectRememberedPeripherals]"), 2)
        self.assertIn("if (w && [w idle])", transport_src)
        self.assertIn("wake == NS2_WAKE_US", transport_src)
        self.assertIn("UIBackgroundModes=[", build_src)
        self.assertIn('"bluetooth-central"', build_src)


if __name__ == "__main__":
    unittest.main()
