#!/usr/bin/env python3
"""Regression guards for BOOT_MODE_BB (Stage 2C.2) integration into MachBox v0.4.0."""
from __future__ import annotations
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()


import os
import re
import subprocess
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))


def read_text(rel: str) -> str:
    with open(os.path.join(ROOT, rel), "r", encoding="utf-8") as f:
        return f.read()


def extract_main_queue_blocks(src: str) -> list[str]:
    """Extract brace-balanced bodies for every dispatch_get_main_queue() block closure.

    Skips // line comments, /* ... */ block comments, C/ObjC strings, and char literals
    so nested { ... } inside closures or braces in comments/strings never truncate scans.
    """
    blocks: list[str] = []
    n = len(src)
    i = 0

    def skip_trivia_and_literals(idx: int) -> int:
        if idx >= n:
            return idx
        # Line comment
        if src[idx:idx + 2] == "//":
            nl = src.find("\n", idx + 2)
            return n if nl == -1 else nl + 1
        # Block comment
        if src[idx:idx + 2] == "/*":
            end = src.find("*/", idx + 2)
            return n if end == -1 else end + 2
        # ObjC @"..." or C "..." string literal
        if src[idx] == '"' or src[idx:idx + 2] == '@"':
            j = idx + (2 if src[idx] == "@" else 1)
            while j < n:
                ch = src[j]
                if ch == "\\":
                    j += 2
                    continue
                if ch == '"':
                    return j + 1
                j += 1
            return n
        # Char literal '...'
        if src[idx] == "'":
            j = idx + 1
            while j < n:
                ch = src[j]
                if ch == "\\":
                    j += 2
                    continue
                if ch == "'":
                    return j + 1
                j += 1
            return n
        return idx

    needle = "dispatch_get_main_queue()"
    while i < n:
        nxt = skip_trivia_and_literals(i)
        if nxt != i:
            i = nxt
            continue
        if src.startswith(needle, i):
            # Look ahead (outside comments/strings) for block caret closure `^{`
            j = i + len(needle)
            caret_seen = False
            open_brace = -1
            while j < n:
                jnxt = skip_trivia_and_literals(j)
                if jnxt != j:
                    j = jnxt
                    continue
                ch = src[j]
                if ch == ";":
                    break
                if ch == "^":
                    caret_seen = True
                elif ch == "{" and caret_seen:
                    open_brace = j
                    break
                elif ch == "{":
                    break
                j += 1
            if open_brace != -1:
                depth = 0
                k = open_brace
                while k < n:
                    knxt = skip_trivia_and_literals(k)
                    if knxt != k:
                        k = knxt
                        continue
                    if src[k] == "{":
                        depth += 1
                    elif src[k] == "}":
                        depth -= 1
                        if depth == 0:
                            blocks.append(src[open_brace + 1:k])
                            i = k + 1
                            break
                    k += 1
                else:
                    i = open_brace + 1
                continue
        i += 1
    return blocks


class TestBBStage2CMergeGuards(unittest.TestCase):
    def test_no_vpn_stop_or_network_extension_in_builtin_jit_and_build(self) -> None:
        h_txt = read_text("container/builtin_jit.h")
        m_txt = read_text("container/builtin_jit.m")
        build_txt = read_text("tools/build_container.py")

        forbidden = (
            "ensureLoopbackVPNReadyForJITActivationWithCompletion",
            "stopLoopbackVPNAfterJITActivationWithCompletion",
            "MCStopVPNManagerDisablingOnDemand",
            "MCPrepareVPNManagerForJITActivation",
            "MCBuiltinJITDisabledOnDemandVPNsKey",
            "NetworkExtension",
        )
        for sym in forbidden:
            self.assertNotIn(sym, h_txt, f"Unexpected VPN symbol {sym} in builtin_jit.h")
            self.assertNotIn(sym, m_txt, f"Unexpected VPN symbol {sym} in builtin_jit.m")
        self.assertNotIn("NetworkExtension", build_txt, "Unexpected NetworkExtension link in build_container.py")

    def test_builtin_jit_main_thread_settled_and_queue_serialization(self) -> None:
        m_txt = read_text("container/builtin_jit.m")
        self.assertIn("#import <stdatomic.h>", m_txt)
        self.assertIn("@interface MCJITRequestState", m_txt)
        self.assertIn("atomic_bool _settled;", m_txt)
        self.assertIn("- (BOOL)trySettle", m_txt)
        self.assertIn("- (BOOL)isSettled", m_txt)
        self.assertIn("mainDelivered", m_txt)
        self.assertIn("- (void)dispatchStatus:", m_txt)
        self.assertIn("- (void)settleRequestState:", m_txt)

        # Ensure brace-balanced scan finds main-queue blocks and none access queue-confined state
        blocks = extract_main_queue_blocks(m_txt)
        self.assertGreater(len(blocks), 0, "Expected at least one dispatch_get_main_queue() block closure")
        for idx, body in enumerate(blocks):
            self.assertNotIn("activeCalls", body, f"activeCalls accessed inside main-queue block #{idx}")
            self.assertNotIn(".detached =", body, f"detached mutated inside main-queue block #{idx}")
            self.assertNotIn("handshakeGeneration", body, f"handshakeGeneration accessed inside main-queue block #{idx}")

        # Ensure retry dispatch_after targets handshakeQueue directly
        self.assertNotRegex(
            m_txt,
            r"enableJITForCurrentProcessAttempt[\s\S]*?dispatch_after\([^;]*dispatch_get_main_queue\(\)",
        )

    def test_builtin_jit_timeout_isolation_abort_handler_and_late_enable_delay(self) -> None:
        m_txt = read_text("container/builtin_jit.m")

        # Decoupled outer timeout resolution (handshakeResolved) + nil inner requestState
        timeout_fn = re.search(
            r"- \(void\)enableJITForCurrentProcessWithTimeoutMs:[\s\S]*?\n\}\n",
            m_txt,
        )
        self.assertIsNotNone(timeout_fn)
        timeout_body = timeout_fn.group(0)
        self.assertIn("__block BOOL handshakeResolved = NO;", timeout_body)
        self.assertIn("requestState:nil", timeout_body)
        self.assertNotIn("MCJITRequestState *reqState", timeout_body)

        # Abort handler declared, cleared/invoked in cancelHandshakeLockedWithDelayedExtensionCancel,
        # and enableJITForCurrentProcessAllowRetry: cancels prior handshake first.
        self.assertIn("activeHandshakeAbortHandler", m_txt)
        cancel_fn = re.search(
            r"- \(void\)cancelHandshakeLockedWithDelayedExtensionCancel:\(BOOL\)deferCancel \{[\s\S]*?\n\}\n",
            m_txt,
        )
        self.assertIsNotNone(cancel_fn)
        self.assertIn("self.activeHandshakeAbortHandler", cancel_fn.group(0))

        allow_fn = re.search(
            r"- \(void\)enableJITForCurrentProcessAllowRetry:[\s\S]*?\n\}\n",
            m_txt,
        )
        self.assertIsNotNone(allow_fn)
        self.assertIn("cancelHandshakeLockedWithDelayedExtensionCancel:YES", allow_fn.group(0))

        # Late requestIdentifier for "enable" must delay cancel by +3.0s
        late_fn = re.search(
            r"\[extObj beginExtensionRequestWithInputItems:@\[item\][\s\S]*?pidForRequestIdentifier:",
            m_txt,
        )
        self.assertIsNotNone(late_fn)
        late_body = late_fn.group(0)
        self.assertIn('isEqualToString:@"enable"', late_body)
        self.assertIn("3.0 * NSEC_PER_SEC", late_body)

    def test_default_3500ms_timeout_race_rescue_and_launcher_only_blackbox(self) -> None:
        m_txt = read_text("container/builtin_jit.m")
        main_txt = read_text("container/main.m")

        timeout_fn = re.search(
            r"- \(void\)enableJITForCurrentProcessWithTimeoutMs:[\s\S]*?\n\}\n",
            m_txt,
        )
        self.assertIsNotNone(timeout_fn)
        timeout_body = timeout_fn.group(0)
        self.assertIn("if (timeoutMs <= 0) timeoutMs = 3500;", timeout_body)
        self.assertIn("!ok && !fromAbort && allowLateJitRescue && machbox_is_jit_enabled()", timeout_body)

        bb_timeout_m = re.search(
            r'const char \*timeoutEnv = getenv\("BB_JIT_HANDSHAKE_TIMEOUT_MS"\);[\s\S]{0,3000}auto_jit silent fallback to STATIC',
            main_txt,
        )
        self.assertIsNotNone(bb_timeout_m)
        bb_body = bb_timeout_m.group(0)
        self.assertIn(") : 3500;", bb_body)
        self.assertIn("if (ok && machbox_is_jit_enabled())", bb_body)

        blackbox_m = re.search(
            r"MCPresentExpiredTicketAlertIfNeededOnVC[\s\S]{0,250}MCPresentBlackboxDiagnosisIfNeededOnVC",
            main_txt,
        )
        self.assertIsNotNone(blackbox_m)
        self.assertIn("else if (gBootMode == BOOT_MODE_LAUNCHER)", blackbox_m.group(0))

    def test_main_m_working_set_policy_scoped_to_bb_and_sim_diag(self) -> None:
        main_txt = read_text("container/main.m")
        calls = [m.start() for m in re.finditer(r"bb_bridge_apply_working_set_policy\(\)", main_txt)]
        self.assertEqual(len(calls), 2, f"Expected exactly 2 policy callsites, got {len(calls)}")

        # One callsite must be inside #if TARGET_OS_SIMULATOR BB_SIM_STAGE2C_DIAG,
        # and the other inside MCMainLoadAndStartBloodborne (or if (gBootMode == BOOT_MODE_BB)) before dlopen.
        ctxs = [main_txt[max(0, pos - 800):pos] for pos in calls]
        sim_ctxs = [c for c in ctxs if "#if TARGET_OS_SIMULATOR" in c and "BB_SIM_STAGE2C_DIAG" in c]
        bb_ctxs = [
            c for c in ctxs
            if ("MCBBLoadEngineAndPreloadRecomp" in c or "if (gBootMode == BOOT_MODE_BB)" in c)
            and "dlopen" in c
        ]
        self.assertEqual(len(sim_ctxs), 1, f"Expected 1 simulator diag callsite, got {len(sim_ctxs)}")
        self.assertEqual(len(bb_ctxs), 1, f"Expected 1 BB launch helper callsite, got {len(bb_ctxs)}")

        # Verify resignGame: refuses bb_native to avoid 294 MB librecomp OOM
        resign_m = re.search(r"- \(void\)resignGame:[\s\S]{0,600}", main_txt)
        self.assertIsNotNone(resign_m)
        self.assertIn("bb_native", resign_m.group(0))

    def test_machbox_doctor_forbids_bb_engine_and_recomp_links(self) -> None:
        doc_txt = read_text("tools/machbox_doctor.py")
        m = re.search(r"FORBIDDEN_MAIN_BINARY_LINKS\s*=\s*\(([\s\S]*?)\)", doc_txt)
        self.assertIsNotNone(m)
        block = m.group(1)
        self.assertIn('"libBloodborneEngine"', block)
        self.assertIn('"librecomp"', block)

    def test_presign_bb_runner_atomic_new_inode_flow(self) -> None:
        sh_txt = read_text("tools/presign_bb_runner.sh")
        self.assertIn("-L \"$target\"", sh_txt)
        self.assertIn(".presign.", sh_txt)
        self.assertIn('cp -p "$target" "$tmp_target"', sh_txt)
        self.assertIn('chmod u+w "$tmp_target"', sh_txt)
        self.assertIn("stat -f '%i'", sh_txt)
        self.assertIn('"$old_inode" == "$new_inode"', sh_txt)
        self.assertIn('"$SIGN_BIN" "$tmp_target"', sh_txt)
        self.assertIn('mv -f "$tmp_target" "$target"', sh_txt)
        self.assertNotIn('"$SIGN_BIN" "$target"', sh_txt)

    def test_presign_bb_runner_rejects_symlink(self) -> None:
        script_path = os.path.join(ROOT, "tools", "presign_bb_runner.sh")
        with tempfile.TemporaryDirectory() as tmpdir:
            real_bin = os.path.join(tmpdir, "real.dylib")
            link_bin = os.path.join(tmpdir, "link.dylib")
            with open("/bin/echo", "rb") as src_f, open(real_bin, "wb") as dst_f:
                dst_f.write(src_f.read())
            os.symlink(real_bin, link_bin)
            proc = subprocess.run(
                ["bash", script_path, link_bin],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(proc.returncode, 0, "Expected non-zero exit when passing a symlink")
            self.assertIn("symlink", proc.stderr.lower())
            self.assertTrue(os.path.islink(link_bin), "Symlink should remain untouched on rejection")

    def test_bb_bridge_env_policy_5760_threshold_and_12gb_guard(self) -> None:
        hdr = read_text("container/include/bb_bridge_env_policy.h")
        self.assertIn("#define BB_BRIDGE_LOW_WS_THRESHOLD_BYTES (5760ULL << 20)", hdr)
        self.assertIn("#define BB_BRIDGE_HIGH_RAM_GUARD_BYTES (10240ULL << 20)", hdr)
        self.assertIn("rec_ws < BB_BRIDGE_LOW_WS_THRESHOLD_BYTES", hdr)
        self.assertNotIn("(6144ULL << 20)", hdr)
        self.assertIn("bb_bridge_compute_effective_rec_ws", hdr)
        self.assertIn("phys_mem >= BB_BRIDGE_HIGH_RAM_GUARD_BYTES", hdr)
        self.assertIn("avail_mem >= BB_BRIDGE_LOW_WS_THRESHOLD_BYTES", hdr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
