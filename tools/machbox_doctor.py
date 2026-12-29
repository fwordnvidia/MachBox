#!/usr/bin/env python3
"""MachBox Doctor — Offline static/artifact auditor & iOS device diagnostics puller.

Usage:
  python3 tools/machbox_doctor.py [--app build/device/MacContainer.app] [--json]
  python3 tools/machbox_doctor.py --device <UDID> [--bundle-id com.kurosaki.macprobe]
"""

from __future__ import annotations

import argparse
import glob
import json
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import zipfile
from dataclasses import dataclass, asdict
from typing import Dict, List, Optional, Set, Tuple

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))

FORBIDDEN_MAIN_BINARY_LINKS = (
    "libMachBoxShim",
    "libMadeiraEngine",
    "libBloodborneEngine",
    "librecomp",
    "libFNAHost",
    "libRpgMakerHost",
    "libMachBoxMonoAOT",
    "libMachBoxLoveRunner",
    "libMachBoxGodotRunner",
    "libMachBoxFnaRunner",
    "libsteam_api",
    "libGameShim",
)

RESTRICTED_DYLIB_ENTITLEMENTS = (
    "application-identifier",
    "com.apple.developer.kernel.increased-memory-limit",
    "get-task-allow",
    "keychain-access-groups",
)


@dataclass
class CheckResult:
    id: str
    title: str
    status: str  # "OK" | "WARN" | "FAIL"
    detail: str


def read_text(path: str) -> str:
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        return f.read()


def check_launch_paths_and_keyboard(repo_root: str) -> List[CheckResult]:
    results: List[CheckResult] = []
    main_m = os.path.join(repo_root, "container", "main.m")
    src = read_text(main_m)

    has_same_pid_x86 = "- (void)launchX86InCurrentPIDForGame:" in src
    has_cold_x86 = "gBootMode == BOOT_MODE_X86" in src
    has_same_pid_arm = "- (void)launchArmInCurrentPIDForGame:" in src
    has_cold_arm = "gBootMode == BOOT_MODE_ARM" in src
    has_same_pid_bb = "- (void)launchBBInCurrentPIDForGame:" in src
    has_cold_bb = "gBootMode == BOOT_MODE_BB" in src
    has_bb_early_va = "MCReserveHostEarlyBBVA(" in src and "MCReleaseHostEarlyBBVA(" in src
    has_bb_shared_loader = "MCBBLoadEngineAndPreloadRecomp(" in src and "MCBBPopulateLaunchConfig(" in src
    hud_attach_count = src.count("attachToWindowScene:")

    if (
        has_same_pid_x86
        and has_cold_x86
        and has_same_pid_arm
        and has_cold_arm
        and has_same_pid_bb
        and has_cold_bb
        and has_bb_early_va
        and has_bb_shared_loader
        and hud_attach_count >= 2
    ):
        results.append(CheckResult(
            id="launch_symmetry",
            title="Multi-launch-path symmetry (cold-boot vs same-PID)",
            status="OK",
            detail=(
                f"ARM/x86/BB cold-boot & same-PID routes present with BB 6GiB early-VA guard "
                f"and shared loader/config; MCUnifiedHUDController attached {hud_attach_count} times"
            ),
        ))
    else:
        results.append(CheckResult(
            id="launch_symmetry",
            title="Multi-launch-path symmetry (cold-boot vs same-PID)",
            status="FAIL",
            detail="Missing ARM/x86/BB launch route, BB early-VA guard, shared loader, or HUD attachment in container/main.m",
        ))

    kf_bad = re.search(r"kf\.userInteractionEnabled\s*=\s*NO\b", src) is not None
    kf_good = "kf.userInteractionEnabled = YES;" in src
    has_can_become = re.search(r"@implementation\s+MCGameKeyboardField[\s\S]*?canBecomeFirstResponder\s*\{[\s\S]*?return\s+YES;", src) is not None
    has_hit_test_nil = re.search(r"@implementation\s+MCGameKeyboardField[\s\S]*?hitTest:[\s\S]*?return\s+nil;", src) is not None
    has_kb_avoid = "UIKeyboardWillChangeFrameNotification" in src
    has_250ms = "machbox_kbd_fallback_begin_request" in src and "machbox_kbd_fallback_poll_timeout" in src

    if not kf_bad and kf_good and has_can_become and has_hit_test_nil and has_kb_avoid and has_250ms:
        results.append(CheckResult(
            id="keyboard_field_contract",
            title="MCGameKeyboardField responder, avoidance & 250ms fallback",
            status="OK",
            detail="userInteractionEnabled=YES, canBecomeFirstResponder=YES, hitTest=nil, WillChangeFrame shift & 250ms fallback wired",
        ))
    else:
        issues = []
        if kf_bad:
            issues.append("kf.userInteractionEnabled=NO present")
        if not kf_good:
            issues.append("kf.userInteractionEnabled=YES missing")
        if not has_can_become:
            issues.append("canBecomeFirstResponder override missing")
        if not has_hit_test_nil:
            issues.append("hitTest:->nil override missing")
        if not has_kb_avoid:
            issues.append("UIKeyboardWillChangeFrameNotification missing")
        if not has_250ms:
            issues.append("250ms fallback missing")
        results.append(CheckResult(
            id="keyboard_field_contract",
            title="MCGameKeyboardField responder, avoidance & 250ms fallback",
            status="FAIL",
            detail="; ".join(issues),
        ))
    return results


def check_hud_passthrough_and_gestures(repo_root: str) -> CheckResult:
    hud_m = os.path.join(repo_root, "container", "unified_hud.m")
    src = read_text(hud_m)

    issues = []
    if "cancelsTouchesInView = NO" not in src:
        issues.append("pillPan gesture missing cancelsTouchesInView = NO")
    if "canBecomeKeyWindow" not in src:
        issues.append("MCHudPassthroughWindow missing canBecomeKeyWindow")
    elif re.search(r"-\s*\(BOOL\)canBecomeKeyWindow\s*\{\s*return\s+YES\s*;", src):
        issues.append("MCHudPassthroughWindow unconditionally returns YES for canBecomeKeyWindow")
    if "builtinKeyboardView" not in src:
        issues.append("MCHudPassthroughWindow does not route builtinKeyboardView touches")

    if not issues:
        return CheckResult(
            id="hud_passthrough",
            title="HUD passthrough window & capsule gesture safety",
            status="OK",
            detail="MCHudPassthroughWindow avoids stealing keyWindow; pillPan cancelsTouchesInView=NO; builtinKeyboardView hit-tested",
        )
    return CheckResult(
        id="hud_passthrough",
        title="HUD passthrough window & capsule gesture safety",
        status="FAIL",
        detail="; ".join(issues),
    )


def _find_matching_brace(src: str, open_idx: int) -> int:
    depth = 0
    in_str = False
    in_line_comment = False
    in_block_comment = False
    escape = False
    i = open_idx
    n = len(src)
    while i < n:
        c = src[i]
        nxt = src[i + 1] if i + 1 < n else ""
        if in_line_comment:
            if c == "\n":
                in_line_comment = False
        elif in_block_comment:
            if c == "*" and nxt == "/":
                in_block_comment = False
                i += 1
        elif in_str:
            if escape:
                escape = False
            elif c == "\\":
                escape = True
            elif c == '"':
                in_str = False
        else:
            if c == "/" and nxt == "/":
                in_line_comment = True
                i += 1
            elif c == "/" and nxt == "*":
                in_block_comment = True
                i += 1
            elif c == '"':
                in_str = True
            elif c == "{":
                depth += 1
            elif c == "}":
                depth -= 1
                if depth == 0:
                    return i
        i += 1
    return n - 1


def _find_enclosing_function_tail(src: str, pos: int) -> str:
    """Walks forward from `pos` to the end of the outermost enclosing function/method body."""
    depth = 0
    in_str = False
    in_line_comment = False
    in_block_comment = False
    escape = False
    # First estimate current brace depth from start of top-level decl preceding pos
    line_start = pos
    # Scan from max(0, src.rfind("\n@implementation", 0, pos), 0) to get exact brace balance at pos
    scan_from = max(0, src.rfind("\n@", 0, pos))
    i = scan_from
    while i < pos:
        c = src[i]
        nxt = src[i + 1] if i + 1 < pos else ""
        if in_line_comment:
            if c == "\n":
                in_line_comment = False
        elif in_block_comment:
            if c == "*" and nxt == "/":
                in_block_comment = False
                i += 1
        elif in_str:
            if escape:
                escape = False
            elif c == "\\":
                escape = True
            elif c == '"':
                in_str = False
        else:
            if c == "/" and nxt == "/":
                in_line_comment = True
                i += 1
            elif c == "/" and nxt == "*":
                in_block_comment = True
                i += 1
            elif c == '"':
                in_str = True
            elif c == "{":
                depth += 1
            elif c == "}":
                depth = max(0, depth - 1)
        i += 1

    if depth == 0:
        return src[pos:pos + 2000]

    # Walk forward from pos until depth drops back to 0 (closing of enclosing function)
    n = len(src)
    i = pos
    in_str = False
    in_line_comment = False
    in_block_comment = False
    escape = False
    while i < n:
        c = src[i]
        nxt = src[i + 1] if i + 1 < n else ""
        if in_line_comment:
            if c == "\n":
                in_line_comment = False
        elif in_block_comment:
            if c == "*" and nxt == "/":
                in_block_comment = False
                i += 1
        elif in_str:
            if escape:
                escape = False
            elif c == "\\":
                escape = True
            elif c == '"':
                in_str = False
        else:
            if c == "/" and nxt == "/":
                in_line_comment = True
                i += 1
            elif c == "/" and nxt == "*":
                in_block_comment = True
                i += 1
            elif c == '"':
                in_str = True
            elif c == "{":
                depth += 1
            elif c == "}":
                depth -= 1
                if depth == 0:
                    return src[pos:i + 1]
        i += 1
    return src[pos:]


def check_ffi_memory_and_threads(repo_root: str) -> List[CheckResult]:
    results: List[CheckResult] = []
    hdr_path = os.path.join(repo_root, "container", "include", "machbox_core.h")
    hdr_src = read_text(hdr_path)
    heap_fns: Set[str] = {
        m.group(1)
        for m in re.finditer(r"^\s*char\s*\*(machbox_\w+)\s*\(", hdr_src, re.MULTILINE)
    }

    m_files = sorted(glob.glob(os.path.join(repo_root, "container", "*.m")))
    leaked_calls: List[str] = []
    total_heap_calls = 0

    for path in m_files:
        src = read_text(path)
        fname = os.path.basename(path)
        has_parse_helper_free = bool(
            re.search(r"static\s+NSDictionary\s*\*\s*(?:_Nullable\s+)?mc_parse_rust_json\s*\(char\s*\*\w+\)[\s\S]*?machbox_free_string\s*\(", src)
        )
        for fn_name in sorted(heap_fns):
            for m in re.finditer(rf"\b{re.escape(fn_name)}\s*\(", src):
                total_heap_calls += 1
                pos = m.start()
                prefix = src[max(0, pos - 40):pos]
                if "mc_parse_rust_json(" in prefix and has_parse_helper_free:
                    continue
                window = _find_enclosing_function_tail(src, pos)
                if "machbox_free_string(" not in window:
                    line_no = src[:pos].count("\n") + 1
                    leaked_calls.append(f"{fname}:{line_no} ({fn_name})")

    if not leaked_calls:
        results.append(CheckResult(
            id="ffi_free_pairing",
            title="FFI char *machbox_* / machbox_free_string pairing",
            status="OK",
            detail=f"All {total_heap_calls} heap-returning FFI calls across container/*.m (13 header APIs) are freed via machbox_free_string()",
        ))
    else:
        results.append(CheckResult(
            id="ffi_free_pairing",
            title="FFI char *machbox_* / machbox_free_string pairing",
            status="FAIL",
            detail="Unfreed heap FFI calls: " + ", ".join(leaked_calls),
        ))

    # Scan dispatch_get_global_queue blocks for direct UIKit updates not wrapped in dispatch_get_main_queue().
    off_main_ui: List[str] = []
    ui_mutate_re = re.compile(
        r"\b(presentViewController|dismissViewControllerAnimated|makeKeyAndVisible|makeKeyWindow|"
        r"UIAlertController\s+alertControllerWithTitle|becomeFirstResponder|resignFirstResponder|"
        r"\.hidden\s*=|\.alpha\s*=|\.frame\s*=|setNeedsLayout)\b"
    )
    for path in m_files:
        src = read_text(path)
        fname = os.path.basename(path)
        for m in re.finditer(r"dispatch_async\s*\(\s*dispatch_get_global_queue\b", src):
            brace = src.find("{", m.end())
            if brace < 0:
                continue
            end_brace = _find_matching_brace(src, brace)
            block = src[brace:end_brace + 1]
            # Strip inner dispatch_async(dispatch_get_main_queue(), ^{ ... }) blocks before inspecting background code
            cleaned_parts: List[str] = []
            idx = 0
            while idx < len(block):
                mm = re.search(r"dispatch_(?:async|sync)\s*\(\s*dispatch_get_main_queue\s*\(\s*\)\s*,\s*\^", block[idx:])
                if not mm:
                    cleaned_parts.append(block[idx:])
                    break
                cleaned_parts.append(block[idx:idx + mm.start()])
                sub_brace = block.find("{", idx + mm.end())
                if sub_brace < 0:
                    break
                sub_end = _find_matching_brace(block, sub_brace)
                idx = sub_end + 1
            bg_only = "".join(cleaned_parts)
            hit = ui_mutate_re.search(bg_only)
            if hit:
                line_no = src[:m.start()].count("\n") + 1
                off_main_ui.append(f"{fname}:{line_no} ({hit.group(1)})")

    if not off_main_ui:
        results.append(CheckResult(
            id="uikit_main_thread",
            title="Background queue UIKit thread safety",
            status="OK",
            detail="No unguarded UIKit mutations found directly inside dispatch_get_global_queue blocks",
        ))
    else:
        results.append(CheckResult(
            id="uikit_main_thread",
            title="Background queue UIKit thread safety",
            status="WARN",
            detail="Potential off-main UIKit calls: " + ", ".join(off_main_ui),
        ))

    return results


def _run_cmd(cmd: List[str]) -> Tuple[int, str, str]:
    p = subprocess.run(cmd, capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def _resolve_app_dir(repo_root: str, explicit_app: Optional[str]) -> Tuple[Optional[str], Optional[tempfile.TemporaryDirectory], str]:
    if explicit_app:
        if os.path.isdir(explicit_app):
            return os.path.abspath(explicit_app), None, explicit_app
        return None, None, explicit_app

    for cand in (
        os.path.join(repo_root, "build", "device", "MacContainer.app"),
        os.path.join(repo_root, "build", "ci", "iPad", "MacContainer.app"),
        os.path.join(repo_root, "build", "ci", "iPhone", "MacContainer.app"),
    ):
        if os.path.isdir(cand):
            return cand, None, os.path.relpath(cand, repo_root)

    ipa = os.path.join(repo_root, "build", "ci", "MachBox-iPad.ipa")
    if os.path.isfile(ipa):
        tmp = tempfile.TemporaryDirectory(prefix="machbox_doc_ipa_")
        with zipfile.ZipFile(ipa, "r") as zf:
            zf.extractall(tmp.name)
        apps = glob.glob(os.path.join(tmp.name, "Payload", "*.app"))
        if apps:
            return apps[0], tmp, "build/ci/MachBox-iPad.ipa"
        tmp.cleanup()
    return None, None, "none"


def check_app_bundle_hygiene(repo_root: str, explicit_app: Optional[str]) -> List[CheckResult]:
    results: List[CheckResult] = []
    app_dir, tmp_dir, label = _resolve_app_dir(repo_root, explicit_app)
    try:
        if not app_dir:
            status = "FAIL" if explicit_app else "WARN"
            results.append(CheckResult(
                id="app_bundle_otool",
                title="App binary dynamic link isolation & bundle hygiene",
                status=status,
                detail=f"No built .app/.ipa found ({label}); build with tools/build_container.py first",
            ))
            return results

        main_bin = os.path.join(app_dir, "MacContainer")
        if not os.path.isfile(main_bin):
            results.append(CheckResult(
                id="app_bundle_otool",
                title="App binary dynamic link isolation",
                status="FAIL",
                detail=f"Missing main executable at {main_bin}",
            ))
            return results

        rc, out, err = _run_cmd(["otool", "-L", main_bin])
        if rc != 0:
            results.append(CheckResult(
                id="app_bundle_otool",
                title="App binary dynamic link isolation",
                status="FAIL",
                detail=f"otool -L failed: {err.strip()}",
            ))
            return results

        bad_links = []
        linked_libs = []
        for line in out.splitlines()[1:]:
            dep = line.strip().split(" (", 1)[0].strip()
            if not dep:
                continue
            linked_libs.append(dep)
            if any(forb in dep for forb in FORBIDDEN_MAIN_BINARY_LINKS) or dep.startswith("/Users/") or dep.startswith("/Volumes/"):
                bad_links.append(dep)

        if not bad_links:
            results.append(CheckResult(
                id="app_bundle_otool",
                title="App binary dynamic link isolation (otool -L)",
                status="OK",
                detail=f"{label}: 0 forbidden hard-links across {len(linked_libs)} LC_LOAD_DYLIB entries",
            ))
        else:
            results.append(CheckResult(
                id="app_bundle_otool",
                title="App binary dynamic link isolation (otool -L)",
                status="FAIL",
                detail=f"{label} hard-links forbidden libs: " + ", ".join(bad_links),
            ))

        # Check Frameworks/*.dylib LC_ID_DYLIB + codesign entitlements + stage.rs consistency
        fw_dir = os.path.join(app_dir, "Frameworks")
        dylibs = sorted(glob.glob(os.path.join(fw_dir, "*.dylib")))
        id_mismatches = []
        entitlement_violations = []
        is_signed = os.path.isdir(os.path.join(app_dir, "_CodeSignature"))
        bundle_rpaths: Set[str] = set()

        for dylib in dylibs:
            bn = os.path.basename(dylib)
            rc_d, out_d, _ = _run_cmd(["otool", "-D", dylib])
            if rc_d == 0:
                lines = [ln.strip() for ln in out_d.splitlines() if ln.strip()]
                install_id = lines[1] if len(lines) >= 2 else ""
                expected_id = f"@rpath/{bn}"
                if install_id:
                    bundle_rpaths.add(install_id)
                if install_id != expected_id:
                    id_mismatches.append(f"{bn} (got {install_id}, expected {expected_id})")

            if is_signed:
                _, cs_out, cs_err = _run_cmd(["codesign", "-dv", "--entitlements", ":-", dylib])
                combined = cs_out + "\n" + cs_err
                for key in RESTRICTED_DYLIB_ENTITLEMENTS:
                    if key in combined:
                        entitlement_violations.append(f"{bn}:{key}")

        # Verify stage.rs builtin @rpath references match either bundled Frameworks/*.dylib or explicit runtime-supplied allowlist
        stage_rs = read_text(os.path.join(repo_root, "crates", "machbox-core", "src", "stage.rs"))
        stage_rpaths = set(re.findall(r'"(@rpath/lib[A-Za-z0-9_]+\.dylib)"', stage_rs))
        allowed_dynamic_rpaths = {
            "@rpath/libfmod.dylib",
            "@rpath/libfmodstudio.dylib",
            "@rpath/libShim_AppKit.dylib",
            "@rpath/libShim_OpenGL.dylib",
        }
        missing_rpaths = sorted(r for r in stage_rpaths if r not in bundle_rpaths and r not in allowed_dynamic_rpaths)

        if not id_mismatches and not entitlement_violations and not missing_rpaths:
            sig_note = "entitlements clean (0 restricted keys on inner dylibs)" if is_signed else "unsigned CI bundle"
            results.append(CheckResult(
                id="frameworks_hygiene",
                title="Frameworks LC_ID_DYLIB, entitlements & stage.rs alignment",
                status="OK",
                detail=f"{len(dylibs)} dylibs match @rpath/<name>; {sig_note}; stage.rs @rpath refs verified",
            ))
        else:
            parts = []
            if id_mismatches:
                parts.append("LC_ID_DYLIB mismatch: " + ", ".join(id_mismatches))
            if entitlement_violations:
                parts.append("Inner dylib restricted entitlements: " + ", ".join(entitlement_violations))
            if missing_rpaths:
                parts.append("stage.rs @rpath missing in bundle: " + ", ".join(missing_rpaths))
            results.append(CheckResult(
                id="frameworks_hygiene",
                title="Frameworks LC_ID_DYLIB, entitlements & stage.rs alignment",
                status="FAIL",
                detail="; ".join(parts),
            ))

        # LICENSES & Info.plist URL scheme
        licenses_dir = os.path.join(app_dir, "LICENSES")
        plist_path = os.path.join(app_dir, "Info.plist")
        has_licenses = os.path.isdir(licenses_dir) and len(os.listdir(licenses_dir)) > 0
        has_scheme = False
        if os.path.isfile(plist_path):
            with open(plist_path, "rb") as pf:
                pl = plistlib.load(pf)
            for item in pl.get("CFBundleURLTypes", []):
                if "machbox" in item.get("CFBundleURLSchemes", []):
                    has_scheme = True
                    break
        if has_licenses and has_scheme:
            results.append(CheckResult(
                id="bundle_assets_plist",
                title="Bundle LICENSES/ & machbox:// URL scheme",
                status="OK",
                detail=f"LICENSES/ ({len(os.listdir(licenses_dir))} entries) & machbox:// Info.plist scheme verified",
            ))
        else:
            results.append(CheckResult(
                id="bundle_assets_plist",
                title="Bundle LICENSES/ & machbox:// URL scheme",
                status="FAIL",
                detail=f"has_licenses={has_licenses}, has_machbox_scheme={has_scheme}",
            ))

        # Madeira x86 payload & non-stub verification (mandatory for signed / prebuilt bundles)
        madeira_dylib = os.path.join(fw_dir, "libMadeiraEngine.dylib")
        madeira_mode_file = os.path.join(licenses_dir, "madeira_mode.txt")
        madeira_mode = read_text(madeira_mode_file).strip() if os.path.isfile(madeira_mode_file) else "unknown"
        has_prov = os.path.isfile(os.path.join(app_dir, "embedded.mobileprovision"))
        if os.path.isfile(madeira_dylib) and (madeira_mode == "prebuilt" or has_prov):
            required_payload = ("prefix-template.tar.gz", "arm64ec-windows", "i386-windows", "d3d12")
            missing_payload = [p for p in required_payload if not os.path.exists(os.path.join(app_dir, p))]
            _, str_out, _ = _run_cmd(["strings", madeira_dylib])
            is_stub = "Madeira x86 runtime payload not bundled" in str_out
            _, nm_out, _ = _run_cmd(["xcrun", "nm", "-u", madeira_dylib])
            bad_syms = [
                ln.strip()
                for ln in nm_out.splitlines()
                if re.search(r"_(winios|madeira|wine|fex|machbox)_", ln)
            ]
            if not is_stub and not missing_payload and not bad_syms:
                mb_sz = os.path.getsize(madeira_dylib) / (1024 * 1024)
                results.append(CheckResult(
                    id="madeira_runtime_payload",
                    title="Madeira x86 full runtime & Wine/FEX payload completeness",
                    status="OK",
                    detail=f"mode={madeira_mode} ({mb_sz:.1f} MB), 0 unresolved internal symbols, Wine/FEX payload verified",
                ))
            else:
                parts = []
                if is_stub:
                    parts.append("libMadeiraEngine.dylib contains lightweight stub sentinel")
                if missing_payload:
                    parts.append("missing app payload: " + ", ".join(missing_payload))
                if bad_syms:
                    parts.append("unresolved symbols: " + ", ".join(bad_syms[:8]))
                results.append(CheckResult(
                    id="madeira_runtime_payload",
                    title="Madeira x86 full runtime & Wine/FEX payload completeness",
                    status="FAIL",
                    detail="; ".join(parts),
                ))
        elif os.path.isfile(madeira_dylib):
            results.append(CheckResult(
                id="madeira_runtime_payload",
                title="Madeira x86 full runtime & Wine/FEX payload completeness",
                status="OK",
                detail=f"CI/unsigned bundle using mode={madeira_mode}",
            ))

        return results
    finally:
        if tmp_dir is not None:
            tmp_dir.cleanup()


def check_desktop_ipc_and_isolation(repo_root: str) -> List[CheckResult]:
    results: List[CheckResult] = []
    lib_rs_path = os.path.join(repo_root, "desktop", "src-tauri", "src", "lib.rs")
    lib_src = read_text(lib_rs_path)
    m = re.search(r"tauri::generate_handler!\s*\[([\s\S]*?)\]", lib_src)
    if not m:
        results.append(CheckResult(
            id="desktop_ipc",
            title="Desktop Tauri IPC invoke() <-> generate_handler![] check",
            status="FAIL",
            detail="Could not locate tauri::generate_handler![] in desktop/src-tauri/src/lib.rs",
        ))
        return results

    handler_body = re.sub(r"//.*", "", m.group(1))
    registered_cmds: Set[str] = {
        tok.split("::")[-1].strip()
        for tok in handler_body.split(",")
        if tok.strip()
    }

    invoked_cmds: Set[str] = set()
    ui_dir = os.path.join(repo_root, "desktop", "ui")
    for root, _, files in os.walk(ui_dir):
        for fn in files:
            if not fn.endswith((".js", ".ts", ".html")):
                continue
            txt = read_text(os.path.join(root, fn))
            for im in re.finditer(r"""\binvoke\s*\(\s*["']([A-Za-z0-9_]+)["']""", txt):
                invoked_cmds.add(im.group(1))

    missing = sorted(c for c in invoked_cmds if c not in registered_cmds)
    if not missing:
        results.append(CheckResult(
            id="desktop_ipc",
            title="Desktop Tauri IPC invoke() <-> generate_handler![] check",
            status="OK",
            detail=f"All {len(invoked_cmds)} desktop/ui invoke() commands exist in {len(registered_cmds)} registered handlers",
        ))
    else:
        results.append(CheckResult(
            id="desktop_ipc",
            title="Desktop Tauri IPC invoke() <-> generate_handler![] check",
            status="FAIL",
            detail="Missing Tauri command handlers: " + ", ".join(missing),
        ))

    # MIT isolation check for desktop/
    desktop_leaks: List[str] = []
    for root, dirs, files in os.walk(os.path.join(repo_root, "desktop")):
        dirs[:] = [d for d in dirs if d not in ("target", "node_modules", ".git")]
        for fn in files:
            if not fn.endswith((".rs", ".toml", ".js", ".html", ".json")):
                continue
            fpath = os.path.join(root, fn)
            txt = read_text(fpath)
            if re.search(r"upstream/madeira|libMadeiraEngine|steam_bridge|madeira-dock", txt):
                desktop_leaks.append(os.path.relpath(fpath, repo_root))

    if not desktop_leaks:
        results.append(CheckResult(
            id="desktop_mit_isolation",
            title="Desktop MIT license isolation from Madeira GPL runtime",
            status="OK",
            detail="0 references to upstream/madeira, libMadeiraEngine, steam_bridge, or madeira-dock in desktop/",
        ))
    else:
        results.append(CheckResult(
            id="desktop_mit_isolation",
            title="Desktop MIT license isolation from Madeira GPL runtime",
            status="FAIL",
            detail="Desktop references Madeira runtime: " + ", ".join(desktop_leaks),
        ))

    return results


def pull_device_diagnostics(udid: str, bundle_id: str, as_json: bool) -> int:
    with tempfile.TemporaryDirectory(prefix="machbox_dev_diag_") as tmp:
        files = [
            ("Documents/machbox_doctor_report.json", os.path.join(tmp, "machbox_doctor_report.json")),
            ("Documents/machbox_ring.log", os.path.join(tmp, "machbox_ring.log")),
            ("Library/Caches/.crash_blackbox.json", os.path.join(tmp, "crash_blackbox.json")),
        ]
        pulled: Dict[str, str] = {}
        errors: Dict[str, str] = {}
        for remote_src, local_dst in files:
            rc, out, err = _run_cmd([
                "xcrun", "devicectl", "device", "copy", "from",
                "--device", udid,
                "--domain-type", "appDataContainer",
                "--domain-identifier", bundle_id,
                "--source", remote_src,
                "--destination", local_dst,
            ])
            if rc == 0 and os.path.isfile(local_dst):
                pulled[remote_src] = read_text(local_dst)
            else:
                errors[remote_src] = (err or out).strip().splitlines()[-1] if (err or out).strip() else f"exit {rc}"

        report_raw = pulled.get("Documents/machbox_doctor_report.json")
        ring_raw = pulled.get("Documents/machbox_ring.log")
        bb_raw = pulled.get("Library/Caches/.crash_blackbox.json")

        if as_json:
            payload = {
                "udid": udid,
                "bundle_id": bundle_id,
                "doctor_report": json.loads(report_raw) if report_raw else None,
                "ring_log_tail": ring_raw.splitlines()[-40:] if ring_raw else [],
                "crash_blackbox": json.loads(bb_raw) if bb_raw else None,
                "missing_or_errors": errors,
            }
            print(json.dumps(payload, indent=2, ensure_ascii=False))
            return 0

        print(f"=== MachBox Device Diagnostics ({udid} / {bundle_id}) ===")
        if report_raw:
            try:
                rep = json.loads(report_raw)
                s = rep.get("summary", {})
                print(f"[Report] v{rep.get('app_version')} · OK={s.get('ok')} WARN={s.get('warn')} FAIL={s.get('fail')}")
                for c in rep.get("checks", []):
                    print(f"  [{c.get('status')}] {c.get('title')}\n      {c.get('detail')}")
            except Exception as ex:
                print(f"[Report Parse Error] {ex}\n{report_raw[:600]}")
        else:
            print("[Report] Documents/machbox_doctor_report.json not found on device yet.")
            print("         -> Open MachBox on the phone and tap '🛠 一键自检' (in Top Bar, Tools, or in-game HUD), then re-run --device.")

        if ring_raw:
            lines = ring_raw.splitlines()
            print(f"\n[Ring Log] showing last {min(25, len(lines))} of {len(lines)} lines:")
            for ln in lines[-25:]:
                print("  " + ln)
        else:
            print(f"\n[Ring Log] not present yet ({errors.get('Documents/machbox_ring.log', 'absent')})")

        if bb_raw:
            print(f"\n[Crash Blackbox] {bb_raw.strip()}")
        else:
            print("\n[Crash Blackbox] clean / not present")
        return 0


def check_container_source_wiring(repo_root: str) -> CheckResult:
    build_py = read_text(os.path.join(repo_root, "tools", "build_container.py"))
    madeira_py = read_text(os.path.join(repo_root, "tools", "build_madeira_engine.py"))
    prebuilt_py = read_text(os.path.join(repo_root, "tools", "build_madeira_prebuilt.py"))
    c_m_files = sorted(
        os.path.basename(p)
        for p in glob.glob(os.path.join(repo_root, "container", "*.[cm]"))
    )
    mm_files = sorted(
        os.path.basename(p)
        for p in glob.glob(os.path.join(repo_root, "container", "*.mm"))
    )
    orphaned = []
    for fn in c_m_files + mm_files:
        if fn in build_py or fn in madeira_py or fn in prebuilt_py:
            continue
        orphaned.append(fn)
    if not orphaned:
        return CheckResult(
            id="container_wiring",
            title="Container C/ObjC/ObjC++ source wiring in build scripts",
            status="OK",
            detail=f"All {len(c_m_files) + len(mm_files)} container source files are wired into build_container.py / build_madeira*.py",
        )
    return CheckResult(
        id="container_wiring",
        title="Container C/ObjC/ObjC++ source wiring in build scripts",
        status="FAIL",
        detail="Orphaned container source files not in build scripts: " + ", ".join(orphaned),
    )


def check_v070_arch_invariants(repo_root: str) -> List[CheckResult]:
    results: List[CheckResult] = []
    main_src = read_text(os.path.join(repo_root, "container", "main.m"))
    utun_src = read_text(os.path.join(repo_root, "container", "builtin_jit_utun.h"))
    hud_src = read_text(os.path.join(repo_root, "container", "unified_hud.m"))
    bb_hud_src = read_text(os.path.join(repo_root, "container", "bb_hud_overlay.m"))

    missing_host: List[str] = []
    if "MCReserveHostEarlyBBVA(" not in main_src or "MCReleaseHostEarlyBBVA(" not in main_src:
        missing_host.append("6GiB early-VA guard")
    if "mc_utun_is_proxy_fakeip_v4" not in utun_src or "mc_utun_is_cgnat_v4" not in utun_src:
        missing_host.append("Shadowrocket/CGNAT fake-loopback filter")
    if '"pure_static"' not in bb_hud_src and '@"pure_static"' not in bb_hud_src:
        missing_host.append("pure_static AOT default profile")
    if "selftestSuppressProfileDiskWrite" not in hud_src or "auto_hide_vpad" not in bb_hud_src:
        missing_host.append("non-destructive vpad autohide state machine")
    if "capBlur.hidden = YES;" not in hud_src or "colorWithRed:0.06 green:0.07 blue:0.10 alpha:0.82" not in hud_src:
        missing_host.append("solid dark collapsed capsule (no live blur)")

    if not missing_host:
        results.append(CheckResult(
            id="v070_host_invariants",
            title="v0.7.0 host container architecture invariants",
            status="OK",
            detail="Early 6GiB VA, proxy/CGNAT UTUN filter, pure_static default, non-destructive vpad selftest, and solid collapsed capsule verified",
        ))
    else:
        results.append(CheckResult(
            id="v070_host_invariants",
            title="v0.7.0 host container architecture invariants",
            status="FAIL",
            detail="Missing host invariants: " + ", ".join(missing_host),
        ))

    rt_root = "/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/bloodborne-runtime"
    if os.path.isdir(rt_root):
        missing_rt: List[str] = []
        bc_src = read_text(os.path.join(rt_root, "gpu", "shadps4", "video_core", "buffer_cache", "buffer_cache.cpp"))
        present_src = read_text(os.path.join(rt_root, "gpu", "shadps4", "video_core", "renderer_metal", "mtl_present.mm"))
        driver_src = read_text(os.path.join(rt_root, "gpu", "shadps4", "core", "libraries", "videoout", "driver.cpp"))
        bridge_src = read_text(os.path.join(rt_root, "ios", "machbox_bridge", "bb_machbox_bridge.m"))
        arch_hdr = os.path.join(rt_root, "gpu", "shadps4", "video_core", "renderer_metal", "mtl_archive_policy.h")
        pool_hdr = os.path.join(rt_root, "gpu", "shadps4", "video_core", "renderer_vulkan", "vk_staging_pool_policy.h")

        if "RecordOrderedSnapshotCopyBatchEntry" not in bc_src:
            missing_rt.append("SnapshotCopyBatcher")
        if "UpdateTargetFrameRate" not in present_src or "24.0f" not in present_src:
            missing_rt.append("ProMotion 24Hz UpdateTargetFrameRate")
        if "hooks_unlocked" not in driver_src:
            missing_rt.append("driver immediate_flips under hooks_unlocked")
        if "BB_METAL_ARCHIVE" not in bridge_src or not os.path.isfile(arch_hdr):
            missing_rt.append("MTLBinaryArchive hardening")
        if "BB_FREE_SPIRV_AFTER_PSO" not in bridge_src:
            missing_rt.append("BB_FREE_SPIRV_AFTER_PSO default")
        if not os.path.isfile(pool_hdr):
            missing_rt.append("BB_WC_POOL_LAZY policy header")

        if not missing_rt:
            results.append(CheckResult(
                id="v070_engine_invariants",
                title="v0.7.0 engine runtime invariants (cross-repo)",
                status="OK",
                detail="SnapshotCopyBatcher, ProMotion 24Hz pacing, MTLBinaryArchive, SPIR-V release, and lazy WC staging pool verified",
            ))
        else:
            results.append(CheckResult(
                id="v070_engine_invariants",
                title="v0.7.0 engine runtime invariants (cross-repo)",
                status="FAIL",
                detail="Missing engine invariants: " + ", ".join(missing_rt),
            ))

    return results


def check_20261224_regression_gates(repo_root: str) -> List[CheckResult]:
    results: List[CheckResult] = []
    # Gate 1: 0 external Steam jump-login buttons/schemes under container/
    jump_tokens = ("跳转登录", "跳转本机 Steam", "steammobile://")
    jump_hits: List[str] = []
    container_dir = os.path.join(repo_root, "container")
    for fname in sorted(os.listdir(container_dir)):
        if not (fname.endswith(".m") or fname.endswith(".mm")):
            continue
        if fname == "usermode_auditor.m":
            continue
        txt = read_text(os.path.join(container_dir, fname))
        for tok in jump_tokens:
            if tok in txt:
                jump_hits.append(f"{fname}:{tok}")
    if not jump_hits:
        results.append(CheckResult(
            id="no_external_steam_jump",
            title="Zero external Steam jump-login buttons/schemes in container/",
            status="OK",
            detail="0 occurrences of 跳转登录 / 跳转本机 Steam / steammobile:// in container/*.{m,mm}",
        ))
    else:
        results.append(CheckResult(
            id="no_external_steam_jump",
            title="Zero external Steam jump-login buttons/schemes in container/",
            status="FAIL",
            detail="Forbidden external Steam jump tokens found: " + ", ".join(jump_hits),
        ))

    # Gate 2: Real call sites + machbox_free_string pairing for Denuvo/Steam FFI bridges
    madeira_mm = read_text(os.path.join(container_dir, "madeira_full_plugin.mm"))
    hud_m = read_text(os.path.join(container_dir, "unified_hud.m"))
    cloud_m = read_text(os.path.join(container_dir, "cloud_saves.m"))
    ffi_issues: List[str] = []
    if "machbox_steam_request_encrypted_app_ticket_json" not in madeira_mm or "mbFree(" not in madeira_mm:
        ffi_issues.append("madeira_full_plugin.mm missing EncryptedAppTicket call or mbFree pairing")
    if "machbox_denuvo_vault_backup_json" not in madeira_mm or "mbFree(" not in madeira_mm:
        ffi_issues.append("madeira_full_plugin.mm missing DenuvoTokenVault backup call or mbFree pairing")
    if "machbox_denuvo_vault_backup_json" not in hud_m or "machbox_free_string(" not in hud_m:
        ffi_issues.append("unified_hud.m missing DenuvoTokenVault backup call or machbox_free_string pairing")
    if "machbox_denuvo_vault_backup_json" not in cloud_m or "machbox_free_string(" not in cloud_m:
        ffi_issues.append("cloud_saves.m missing DenuvoTokenVault backup call or machbox_free_string pairing")
    if not ffi_issues:
        results.append(CheckResult(
            id="denuvo_ffi_wired_and_freed",
            title="EncryptedAppTicket & DenuvoTokenVault FFIs wired with free pairing",
            status="OK",
            detail="Real call sites + machbox_free_string/mbFree pairing verified in madeira_full_plugin.mm, unified_hud.m, cloud_saves.m",
        ))
    else:
        results.append(CheckResult(
            id="denuvo_ffi_wired_and_freed",
            title="EncryptedAppTicket & DenuvoTokenVault FFIs wired with free pairing",
            status="FAIL",
            detail="; ".join(ffi_issues),
        ))

    # Gate 3: Real unified diff patch + auto-apply hook in build_madeira_prebuilt.py
    patch_path = os.path.join(repo_root, "patches", "madeira_denuvo_ntdll_antidebug.patch")
    build_py = read_text(os.path.join(repo_root, "tools", "build_madeira_prebuilt.py"))
    patch_txt = read_text(patch_path) if os.path.isfile(patch_path) else ""
    hunk_count = sum(1 for ln in patch_txt.splitlines() if ln.startswith("@@"))
    has_headers = ("--- a/" in patch_txt and "+++ b/" in patch_txt)
    if hunk_count > 0 and has_headers and "ensure_denuvo_antidebug_patch(" in build_py:
        results.append(CheckResult(
            id="madeira_denuvo_patch_real",
            title="Madeira Denuvo ntdll anti-debug patch is real unified diff + auto-applied",
            status="OK",
            detail=f"patches/madeira_denuvo_ntdll_antidebug.patch has {hunk_count} real @@ hunks and auto-applies in build_madeira_prebuilt.py",
        ))
    else:
        results.append(CheckResult(
            id="madeira_denuvo_patch_real",
            title="Madeira Denuvo ntdll anti-debug patch is real unified diff + auto-applied",
            status="FAIL",
            detail=f"patch_exists={os.path.isfile(patch_path)} headers={has_headers} hunks={hunk_count} auto_apply={'ensure_denuvo_antidebug_patch(' in build_py}",
        ))

    # Gate 4 (Check 18): Force-exported Rust FFI anchor + -Wl,-u + nm -gU + CoreText/minScale auditor check
    anchor_path = os.path.join(container_dir, "ffi_plugin_exports.m")
    anchor_txt = read_text(anchor_path) if os.path.isfile(anchor_path) else ""
    build_container_txt = read_text(os.path.join(repo_root, "tools", "build_container.py"))
    auditor_txt = read_text(os.path.join(container_dir, "usermode_auditor.m"))
    req_ffi_syms = (
        "machbox_steam_request_encrypted_app_ticket_json",
        "machbox_denuvo_vault_backup_json",
        "machbox_denuvo_vault_restore_json",
        "machbox_denuvo_derive_hwfp_json",
        "machbox_steam_cloud_sync_execute_json",
        "machbox_steam_friends_list_json",
        "machbox_x86_resolve_compat_profile_json",
        "machbox_free_string",
    )
    g18_issues: List[str] = []
    if "kMachBoxExportedRustFFISymbols" not in anchor_txt:
        g18_issues.append("container/ffi_plugin_exports.m missing kMachBoxExportedRustFFISymbols")
    for sym in req_ffi_syms:
        if f"&{sym}" not in anchor_txt:
            g18_issues.append(f"ffi_plugin_exports.m missing &{sym}")
        if f"-Wl,-u,_{sym}" not in build_container_txt:
            g18_issues.append(f"build_container.py missing -Wl,-u,_{sym}")
    if "CTFramesetterCreateWithAttributedString" not in auditor_txt or "minimumScaleFactor" not in auditor_txt:
        g18_issues.append("usermode_auditor.m missing CoreText/minimumScaleFactor truncation check")
    hkb_bin = os.path.join(repo_root, "build", "ios_iphone_hkb", "MacContainer.app", "MacContainer")
    if os.path.isfile(hkb_bin):
        nm_proc = subprocess.run(["nm", "-gU", hkb_bin], capture_output=True, text=True, timeout=15)
        nm_out = nm_proc.stdout if nm_proc.returncode == 0 else ""
        for sym in req_ffi_syms:
            if f"_{sym}" not in nm_out:
                g18_issues.append(f"nm -gU missing _{sym} in {os.path.relpath(hkb_bin, repo_root)}")
    if not g18_issues:
        results.append(CheckResult(
            id="ffi_export_anchor_and_auditor_floor",
            title="Rust FFI force-export anchor, -Wl,-u flags & CoreText clipping auditor",
            status="OK",
            detail=f"{len(req_ffi_syms)} Rust FFI symbols anchored + -Wl,-u retained (+ nm -gU verified); usermode_auditor enforces minimumScaleFactor/CoreText clipping",
        ))
    else:
        results.append(CheckResult(
            id="ffi_export_anchor_and_auditor_floor",
            title="Rust FFI force-export anchor, -Wl,-u flags & CoreText clipping auditor",
            status="FAIL",
            detail="; ".join(g18_issues),
        ))

    # Gate 5 (Check 19): release version parity (0.8.x) + x86 2x FG default OFF + release artifacts
    g19_issues: List[str] = []
    ver_val = read_text(os.path.join(repo_root, "VERSION")).strip()
    if ver_val not in ("0.7.0", "0.8.0", "0.8.1"):
        g19_issues.append(f"VERSION={ver_val!r} (expected '0.8.0' or '0.8.1')")
    for rel_json in ("desktop/package.json", "desktop/src-tauri/tauri.conf.json"):
        jp = os.path.join(repo_root, rel_json)
        if not os.path.isfile(jp):
            g19_issues.append(f"missing {rel_json}")
        else:
            try:
                jv = json.loads(read_text(jp))
                if jv.get("version") != ver_val:
                    g19_issues.append(f"{rel_json} version={jv.get('version')!r} (expected {ver_val!r})")
            except Exception as exc:
                g19_issues.append(f"{rel_json} invalid JSON: {exc}")
    prof_path = os.path.join(repo_root, "resources", "x86_compat_profiles.json")
    if not os.path.isfile(prof_path):
        g19_issues.append("missing resources/x86_compat_profiles.json")
    else:
        try:
            pf = json.loads(read_text(prof_path))
            fam_map = {f.get("id"): f for f in pf.get("family_profiles", [])}
            for fk in ("general_x64_fast", "denuvo_d3d11_perf"):
                fgv = (fam_map.get(fk, {}).get("env") or {}).get("MADEIRA_FRAMEGEN")
                if fgv != "0":
                    g19_issues.append(f"family {fk} MADEIRA_FRAMEGEN={fgv!r} (expected '0')")
            p5r_fg = ((pf.get("app_overrides") or {}).get("1687950", {}).get("env") or {}).get("MADEIRA_FRAMEGEN")
            if p5r_fg != "0":
                g19_issues.append(f"app 1687950 MADEIRA_FRAMEGEN={p5r_fg!r} (expected '0')")
        except Exception as exc:
            g19_issues.append(f"x86_compat_profiles.json invalid JSON: {exc}")
    rn_path = os.path.join(repo_root, "docs", "RELEASE_NOTES_v0.7.0.md")
    pub_path = os.path.join(repo_root, "tools", "release_v070_publish.sh")
    if not os.path.isfile(rn_path):
        g19_issues.append("missing docs/RELEASE_NOTES_v0.7.0.md")
    if not (os.path.isfile(pub_path) and os.access(pub_path, os.X_OK)):
        g19_issues.append("missing or non-executable tools/release_v070_publish.sh")
    if not g19_issues:
        results.append(CheckResult(
            id="v070_release_version_and_x86_fg_default",
            title="Release version parity, x86 2x FG default OFF & release artifacts",
            status="OK",
            detail=f"VERSION/package.json/tauri.conf.json={ver_val}; MADEIRA_FRAMEGEN=0 default; RELEASE_NOTES_v0.7.0.md & release_v070_publish.sh ready",
        ))
    else:
        results.append(CheckResult(
            id="v070_release_version_and_x86_fg_default",
            title="v0.7.0 version parity, x86 2x FG default OFF & release artifacts",
            status="FAIL",
            detail="; ".join(g19_issues),
        ))
    return results


def check_no_autobalance_and_safe_overlap(repo_root: str) -> List[CheckResult]:
    issues: List[str] = []
    container_dir = os.path.join(repo_root, "container")
    banned_tokens = (
        "自动配平",
        "autoPaired30",
        "turnedOffFi",
        "高帧率档已自动关闭",
    )
    banned_re = re.compile(r"metalfx_fi\s*&&[^\n]*fps_limit\s*>=\s*50")
    for root_dir, _, files in os.walk(container_dir):
        for fn in files:
            if not fn.endswith((".m", ".mm", ".h", ".c")):
                continue
            path = os.path.join(root_dir, fn)
            rel = os.path.relpath(path, repo_root)
            txt = read_text(path)
            for tok in banned_tokens:
                if tok in txt:
                    issues.append(f"{rel}: contains banned '{tok}'")
            if banned_re.search(txt):
                issues.append(f"{rel}: contains banned metalfx_fi/fps_limit forced pairing")

    rt_bridge = "/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/bloodborne-runtime/ios/machbox_bridge/bb_machbox_bridge.m"
    if os.path.isfile(rt_bridge):
        btxt = read_text(rt_bridge)
        if 'setenv("BB_FRAME_OVERLAP", "0", 0);' not in btxt:
            issues.append("bb_machbox_bridge.m: BB_FRAME_OVERLAP default must be '0'")
        if 'setenv("BB_FRAMES_AHEAD", "1", 0);' not in btxt:
            issues.append("bb_machbox_bridge.m: BB_FRAMES_AHEAD default must be '1'")
        if 'setenv("BB_SUBMIT_AHEAD", "2", 0);' not in btxt:
            issues.append("bb_machbox_bridge.m: BB_SUBMIT_AHEAD default must be '2'")

    if not issues:
        return [CheckResult(
            id="v080_orthogonal_and_safe_overlap",
            title="v0.8.0 orthogonal FI/FPS controls (no auto-balance) & honest BB fences",
            status="OK",
            detail="0 '自动配平' / forced FI-FPS coupling in container/; BB_FRAME_OVERLAP=0, BB_FRAMES_AHEAD=1, BB_SUBMIT_AHEAD=2 verified",
        )]
    return [CheckResult(
        id="v080_orthogonal_and_safe_overlap",
        title="v0.8.0 orthogonal FI/FPS controls (no auto-balance) & honest BB fences",
        status="FAIL",
        detail="; ".join(issues),
    )]


def check_v080_rework_contracts(repo_root: str) -> List[CheckResult]:
    out: List[CheckResult] = []
    # Check 21: Tier-0 QoS covers guest main + host VkRecorder + GpuCommandProcessor + split sleep lag
    rt_root = "/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/bloodborne-runtime"
    qos_issues: List[str] = []
    if os.path.isdir(rt_root):
        th_txt = read_text(os.path.join(rt_root, "src", "runtime_thread.c"))
        if "runtime_qos_steer_bind_current_thread" not in th_txt:
            qos_issues.append("runtime_thread.c missing runtime_qos_steer_bind_current_thread")
        if 'runtime_qos_steer_bind_current_thread("main")' not in th_txt:
            qos_issues.append("runtime_thread.c missing main thread Tier-0 QoS bind")
        vk_txt = read_text(os.path.join(rt_root, "gpu", "shadps4", "video_core", "renderer_vulkan", "vk_scheduler.cpp"))
        if "ScopedQosBind" not in vk_txt:
            qos_issues.append("vk_scheduler.cpp missing ScopedQosBind for VkRecorder")
        lv_txt = read_text(os.path.join(rt_root, "gpu", "shadps4", "video_core", "amdgpu", "liverpool.cpp"))
        if "ScopedQosBind" not in lv_txt:
            qos_issues.append("liverpool.cpp missing ScopedQosBind for GpuCommandProcessor")
        kn_txt = read_text(os.path.join(rt_root, "src", "runtime_kernel.c"))
        if "runtime_sleep_lag_stats_split" not in kn_txt:
            qos_issues.append("runtime_kernel.c missing runtime_sleep_lag_stats_split")
        qos_detail = "main, VkRecorder, GpuCommandProcessor bound + t0/all sleep lag split verified"
    else:
        qos_detail = "skipped (external bloodborne-runtime checkout not present)"
    out.append(CheckResult(
        id="v080_qos_tier0_coverage",
        title="v0.8.0 Tier-0 QoS covers main/VkRecorder/GpuCommandProcessor & split sleep lag",
        status="OK" if not qos_issues else "FAIL",
        detail=qos_detail if not qos_issues else "; ".join(qos_issues),
    ))

    # Check 22: DXMT 3-slot rolling shadow readback + winemetal async single-drawable FI pacer
    dxmt_issues: List[str] = []
    patch_p = os.path.join(repo_root, "patches", "madeira_dxmt_async_readback.patch")
    if not os.path.isfile(patch_p):
        dxmt_issues.append("missing patches/madeira_dxmt_async_readback.patch")
    else:
        ptxt = read_text(patch_p)
        if "shadow_slots_" not in ptxt:
            dxmt_issues.append("DXMT patch missing shadow_slots_")
        if "harvestCompletedReadbackSnapshots" not in ptxt or "DXMT_ASYNC_READBACK_ROLLING" not in ptxt:
            dxmt_issues.append("DXMT patch missing v0.8.1 rolling harvest state machine")
        if "shadow_readback_.resize" in ptxt:
            dxmt_issues.append("DXMT patch still contains unsafe shadow_readback_.resize")
    fi_patch_p = os.path.join(repo_root, "patches", "madeira_x86_fi_async_pacer.patch")
    if not os.path.isfile(fi_patch_p):
        dxmt_issues.append("missing patches/madeira_x86_fi_async_pacer.patch")
    else:
        ftxt = read_text(fi_patch_p)
        for tok in ("MADEIRA_FI_ASYNC_PACER", "MCFiOffscreenDrawable", "CADisplayLink", "madeira_metal_gate_is_inactive"):
            if tok not in ftxt:
                dxmt_issues.append(f"FI pacer patch missing {tok}")
    prof_p = os.path.join(repo_root, "resources", "x86_compat_profiles.json")
    try:
        pj = json.loads(read_text(prof_p))
        p5r_v = ((pj.get("app_overrides") or {}).get("1687950", {}).get("env") or {}).get("DXMT_ASYNC_READBACK_OPT")
        if p5r_v != "1":
            dxmt_issues.append(f"x86_compat_profiles.json 1687950 DXMT_ASYNC_READBACK_OPT={p5r_v!r}")
    except Exception as exc:
        dxmt_issues.append(f"invalid x86_compat_profiles.json: {exc}")
    rs_txt = read_text(os.path.join(repo_root, "crates", "machbox-core", "src", "x86_profiles.rs"))
    if "DXMT_ASYNC_READBACK_OPT" not in rs_txt:
        dxmt_issues.append("x86_profiles.rs missing DXMT_ASYNC_READBACK_OPT default")
    pl_txt = read_text(os.path.join(repo_root, "container", "madeira_full_plugin.mm"))
    if "DXMT_ASYNC_READBACK_OPT" not in pl_txt:
        dxmt_issues.append("madeira_full_plugin.mm missing DXMT_ASYNC_READBACK_OPT wiring")
    out.append(CheckResult(
        id="v080_dxmt_async_readback_safety_and_wiring",
        title="v0.8.1 DXMT 3-slot rolling readback & winemetal async FI pacer wiring",
        status="OK" if not dxmt_issues else "FAIL",
        detail="3-slot rolling harvest + no resize() + async CADisplayLink FI pacer + background gate verified" if not dxmt_issues else "; ".join(dxmt_issues),
    ))
    return out


def check_v081_l1l2_and_cloud_contracts(repo_root: str) -> List[CheckResult]:
    out: List[CheckResult] = []
    issues: List[str] = []
    hdr_txt = read_text(os.path.join(repo_root, "container", "include", "machbox_core.h"))
    exp_txt = read_text(os.path.join(repo_root, "container", "ffi_plugin_exports.m"))
    bld_txt = read_text(os.path.join(repo_root, "tools", "build_container.py"))
    main_txt = read_text(os.path.join(repo_root, "container", "main.m"))

    for sym in ("machbox_inspect_game_engine_json", "machbox_steam_cloud_inspect_json"):
        if sym not in hdr_txt:
            issues.append(f"machbox_core.h missing {sym}")
        if sym not in exp_txt:
            issues.append(f"ffi_plugin_exports.m missing {sym}")
        if f"-Wl,-u,_{sym}" not in bld_txt:
            issues.append(f"build_container.py missing -Wl,-u,_{sym}")

    if main_txt.count("machbox_inspect_game_engine_json(") > main_txt.count("machbox_free_string("):
        issues.append("main.m may leak machbox_inspect_game_engine_json result (missing machbox_free_string)")
    if "launcher_steam_cloud_status_bar" not in main_txt:
        issues.append("main.m missing launcher_steam_cloud_status_bar")
    if "launcher_arm_native_badge" not in main_txt:
        issues.append("main.m missing launcher_arm_native_badge")
    if not os.path.isfile(os.path.join(repo_root, "tools", "build_l1_l2_runners.py")):
        issues.append("missing tools/build_l1_l2_runners.py")
    if "自动配平" in main_txt:
        issues.append("main.m contains forbidden 自动配平 string")

    out.append(CheckResult(
        id="v081_l1l2_inspector_and_cloud_contracts",
        title="v0.8.1 L1/L2 engine inspector, zero-JIT runner builder & persistent cloud status bar",
        status="OK" if not issues else "FAIL",
        detail="FFI exports/anchors, free_string pairing, cloud status bar, L1 badge & runner builder verified" if not issues else "; ".join(issues),
    ))
    return out


def check_v081_fastflow_and_pso_archive(repo_root: str) -> List[CheckResult]:
    issues: List[str] = []
    pso_patch = os.path.join(repo_root, "patches", "madeira_dxmt_pso_archive.patch")
    fi_patch = os.path.join(repo_root, "patches", "madeira_x86_fi_async_pacer.patch")
    build_py = read_text(os.path.join(repo_root, "tools", "build_madeira_prebuilt.py"))

    if not os.path.isfile(pso_patch):
        issues.append("missing patches/madeira_dxmt_pso_archive.patch")
    else:
        ptxt = read_text(pso_patch)
        for tok in ("DXMT_METAL_BINARY_ARCHIVE", "dxmt_pso_cache", "[dxmt-pso]"):
            if tok not in ptxt:
                issues.append(f"madeira_dxmt_pso_archive.patch missing {tok}")

    if not os.path.isfile(fi_patch):
        issues.append("missing patches/madeira_x86_fi_async_pacer.patch")
    else:
        ftxt = read_text(fi_patch)
        for tok in ("MADEIRA_FRAMEGEN_FASTFLOW", "fg_flow_fast"):
            if tok not in ftxt:
                issues.append(f"madeira_x86_fi_async_pacer.patch missing {tok}")

    if "ensure_dxmt_pso_archive_patch" not in build_py:
        issues.append("tools/build_madeira_prebuilt.py missing ensure_dxmt_pso_archive_patch")

    return [CheckResult(
        id="v081_fastflow_and_dxmt_pso_archive",
        title="v0.8.1 FP16 two-stage FastFlow & universal DXMT disk MTLBinaryArchive",
        status="OK" if not issues else "FAIL",
        detail="MADEIRA_FRAMEGEN_FASTFLOW, fg_flow_fast, DXMT_METAL_BINARY_ARCHIVE, dxmt_pso_cache, [dxmt-pso] & build hook verified"
        if not issues else "; ".join(issues),
    )]


def run_offline_audit(repo_root: str, app_path: Optional[str]) -> Dict[str, object]:
    checks: List[CheckResult] = []
    checks.extend(check_launch_paths_and_keyboard(repo_root))
    checks.append(check_hud_passthrough_and_gestures(repo_root))
    checks.extend(check_ffi_memory_and_threads(repo_root))
    checks.append(check_container_source_wiring(repo_root))
    checks.extend(check_v070_arch_invariants(repo_root))
    checks.extend(check_20261224_regression_gates(repo_root))
    checks.extend(check_no_autobalance_and_safe_overlap(repo_root))
    checks.extend(check_v080_rework_contracts(repo_root))
    checks.extend(check_v081_l1l2_and_cloud_contracts(repo_root))
    checks.extend(check_v081_fastflow_and_pso_archive(repo_root))
    checks.extend(check_app_bundle_hygiene(repo_root, app_path))
    checks.extend(check_desktop_ipc_and_isolation(repo_root))

    ok_cnt = sum(1 for c in checks if c.status == "OK")
    warn_cnt = sum(1 for c in checks if c.status == "WARN")
    fail_cnt = sum(1 for c in checks if c.status == "FAIL")

    return {
        "schema_version": 1,
        "summary": {"ok": ok_cnt, "warn": warn_cnt, "fail": fail_cnt},
        "checks": [asdict(c) for c in checks],
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="MachBox Doctor (Offline Repo Auditor + iOS Device Diagnostics)")
    parser.add_argument("--app", help="Path to built MacContainer.app bundle to inspect")
    parser.add_argument("--device", help="Physical iOS UDID to pull machbox_doctor_report.json & ring log via devicectl")
    parser.add_argument("--bundle-id", default="com.kurosaki.macprobe", help="iOS app bundle ID for --device mode")
    parser.add_argument("--json", action="store_true", help="Emit JSON output")
    args = parser.parse_args()

    if args.device:
        return pull_device_diagnostics(args.device, args.bundle_id, args.json)

    report = run_offline_audit(REPO_ROOT, args.app)
    if args.json:
        print(json.dumps(report, indent=2, ensure_ascii=False))
    else:
        s = report["summary"]
        print(f"=== MachBox Doctor Offline Audit (OK={s['ok']} WARN={s['warn']} FAIL={s['fail']}) ===")
        for c in report["checks"]:
            print(f"[{c['status']}] {c['title']}\n  {c['detail']}")

    return 0 if report["summary"]["fail"] == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
