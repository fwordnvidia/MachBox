#!/usr/bin/env python3
"""Pure-gamepad signal E2E verification suite for MachBox UI in iOS Simulator.

Drives a real programmatic GCController via loopback HTTP bridge (zero touch injection)
and mathematically asserts single-step shoulder tabs, atomic option focus, viewport
scroll-follow, hysteresis, InputGate alert blocking, and Save Vault rollback flows.
"""
import argparse
import http.client
import json
import os
import subprocess
import sys
import time


class SimGamepadClient:
    def __init__(self, port: int):
        self.port = port

    def _req(self, method: str, path: str, body=None, timeout: float = 4.0):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=timeout)
        try:
            payload = json.dumps(body).encode("utf-8") if body is not None else b""
            headers = {"Content-Type": "application/json", "Content-Length": str(len(payload))} if body is not None else {}
            conn.request(method, path, body=payload if body is not None else None, headers=headers)
            resp = conn.getresponse()
            raw = resp.read().decode("utf-8", errors="replace")
            return resp.status, json.loads(raw) if raw.strip() else {}
        finally:
            conn.close()

    def wait_ready(self, timeout: float = 15.0):
        deadline = time.time() + timeout
        last_err = None
        while time.time() < deadline:
            try:
                code, st = self._req("GET", "/sim/state", timeout=1.5)
                if code == 200 and st.get("ok"):
                    return st
            except Exception as exc:
                last_err = exc
            time.sleep(0.2)
        raise RuntimeError(f"Simulator bridge on port {self.port} did not become ready: {last_err}")

    def state(self):
        code, st = self._req("GET", "/sim/state")
        assert code == 200 and st.get("ok"), f"Bad state response: {code} {st}"
        return st

    def connect(self):
        code, res = self._req("POST", "/sim/connect", {})
        assert code == 200 and res.get("ok"), res
        time.sleep(0.08)

    def zero(self):
        self._req("POST", "/sim/zero", {})
        time.sleep(0.05)

    def button(self, name: str, val: float):
        code, res = self._req("POST", "/sim/button", {"button": name, "value": val})
        assert code == 200 and res.get("ok"), f"button {name}={val} failed: {res}"

    def tap(self, name: str, hold_s: float = 0.025, settle_s: float = 0.045):
        self.button(name, 1.0)
        time.sleep(hold_s)
        self.button(name, 0.0)
        time.sleep(settle_s)

    def pad(self, pad_name: str, x: float, y: float):
        code, res = self._req("POST", "/sim/pad", {"pad": pad_name, "x": x, "y": y})
        assert code == 200 and res.get("ok"), f"pad {pad_name}=({x},{y}) failed: {res}"

    def flick_stick(self, dx: float, dy: float, hold_s: float = 0.035, settle_s: float = 0.055):
        self.pad("ls", dx, dy)
        time.sleep(hold_s)
        self.pad("ls", 0.0, 0.0)
        time.sleep(settle_s)

    def tap_dpad(self, dx: float, dy: float, hold_s: float = 0.03, settle_s: float = 0.05):
        self.pad("dpad", dx, dy)
        time.sleep(hold_s)
        self.pad("dpad", 0.0, 0.0)
        time.sleep(settle_s)

    def wait_top_vc(self, expected_cls: str, timeout: float = 2.5):
        deadline = time.time() + timeout
        last = None
        while time.time() < deadline:
            last = self.state()
            if last.get("top_vc_class") == expected_cls:
                return last
            time.sleep(0.05)
        raise AssertionError(f"Timed out waiting for top_vc_class={expected_cls}, last={last}")

    def wait_screen(self, expected_screen: str, timeout: float = 2.5):
        deadline = time.time() + timeout
        last = None
        while time.time() < deadline:
            last = self.state()
            if last.get("target_state", {}).get("screen") == expected_screen:
                return last
            time.sleep(0.05)
        raise AssertionError(f"Timed out waiting for screen={expected_screen}, last={last}")

    def set_overlay(self, attach: bool):
        code, res = self._req("POST", "/sim/overlay", {"attach": attach})
        assert code == 200 and res.get("ok"), f"overlay attach={attach} failed: {res}"
        time.sleep(0.12)
        return res

    def wait_overlay(self, predicate, desc: str, timeout: float = 2.5):
        deadline = time.time() + timeout
        last = None
        while time.time() < deadline:
            last = self.state().get("overlay_panel", {})
            if predicate(last):
                return last
            time.sleep(0.04)
        raise AssertionError(f"Timed out waiting for overlay {desc}, last={last}")


def seed_mock_games(udid: str, bundle_id: str):
    import shutil
    data_dir = subprocess.check_output(
        ["xcrun", "simctl", "get_app_container", udid, bundle_id, "data"],
        text=True,
    ).strip()
    shutil.rmtree(os.path.join(data_dir, "Documents", "MachBox_SaveVault"), ignore_errors=True)
    games_dir = os.path.join(data_dir, "Documents", "Games")
    os.makedirs(games_dir, exist_ok=True)
    titles = [
        ("balatro", "Balatro", "com.playstack.balatro", "1.0.1"),
        ("brotato", "Brotato", "com.blobfish.brotato", "1.1.0"),
        ("hades2", "Hades II", "com.supergiant.hades2", "1.0.0"),
        ("celeste", "Celeste", "com.maddymakesgames.celeste", "1.4.0"),
        ("stardew", "Stardew Valley", "com.concernedape.stardew", "1.6.8"),
        ("hollow", "Hollow Knight", "com.teamcherry.hollowknight", "1.5.78"),
    ]
    for gid, name, bid, ver in titles:
        gdir = os.path.join(games_dir, gid)
        os.makedirs(os.path.join(gdir, "Saves"), exist_ok=True)
        man = {
            "id": gid,
            "name": name,
            "bundle_id": bid,
            "version": ver,
            "exe_name": name,
            "dylib_rel": f"Mac/Contents/MacOS/{name}.dylib",
            "save_rel": f"Documents/Games/{gid}/Saves",
        }
        with open(os.path.join(gdir, "game_manifest.json"), "w", encoding="utf-8") as f:
            json.dump(man, f, indent=2)
        with open(os.path.join(gdir, "Saves", "slot1.sav"), "w", encoding="utf-8") as f:
            f.write(f"save_data_for_{gid}_v1\n")
    return data_dir


def take_screenshot(udid: str, out_dir: str, name: str):
    os.makedirs(out_dir, exist_ok=True)
    path = os.path.join(out_dir, f"{name}.png")
    subprocess.run(["xcrun", "simctl", "io", udid, "screenshot", path], check=True, capture_output=True)
    return path


def run_suite_on_simulator(udid: str, label: str, app_path: str, bundle_id: str, port: int, shot_dir: str):
    print(f"\n=== [{label}] Booting & installing {os.path.basename(app_path)} on {udid} ===", flush=True)
    subprocess.run(["xcrun", "simctl", "boot", udid], capture_output=True)
    subprocess.run(["xcrun", "simctl", "bootstatus", udid, "-b"], check=True)
    subprocess.run(["xcrun", "simctl", "terminate", udid, bundle_id], capture_output=True)
    subprocess.run(["xcrun", "simctl", "install", udid, app_path], check=True)

    data_dir = seed_mock_games(udid, bundle_id)
    print(f"[{label}] Seeded 6 mock games & save files into {data_dir}", flush=True)

    env = dict(os.environ)
    env["SIMCTL_CHILD_MC_SIM_GAMEPAD_PORT"] = str(port)
    subprocess.run(["xcrun", "simctl", "launch", udid, bundle_id], check=True, env=env, capture_output=True)

    cli = SimGamepadClient(port)
    st = cli.wait_ready(timeout=15.0)
    cli.connect()
    cli.zero()
    st = cli.state()
    assert st["has_controller"] is True and st["hw_active"] is True, f"Controller not active: {st}"
    assert st["target_state"]["screen"] == "library", st
    print(f"[{label}] Connected pure GCController ({st['badge_text']}); items={st['target_state']['total_shelf_items']}", flush=True)

    # 1. Launcher 3-Zone Navigation (Carousel, Grid, Hero, TopBar)
    cli.flick_stick(0.85, 0.0)
    cli.flick_stick(0.85, 0.0)
    st = cli.state()
    assert st["target_state"]["selected_game_index"] == 2, st["target_state"]
    assert st["target_state"]["is_visible_in_scroll"] is True, st["target_state"]

    # LB -> Grid mode & vertical row navigation
    cli.tap("LB", settle_s=0.15)
    st = cli.state()
    assert st["target_state"]["view_mode"] == "grid", st["target_state"]
    cli.flick_stick(0.0, -0.85, settle_s=0.12)
    st = cli.state()
    assert st["target_state"]["is_visible_in_scroll"] is True, st["target_state"]
    take_screenshot(udid, shot_dir, f"{label}_01_library_grid")

    # LB -> back to Carousel, Up -> Hero -> Up -> TopBar -> B back to Shelf
    cli.tap("LB", settle_s=0.15)
    cli.tap_dpad(0.0, 1.0)
    assert cli.state()["target_state"]["focus_zone"] == "hero_actions"
    cli.tap_dpad(1.0, 0.0)
    assert cli.state()["target_state"]["hero_index"] == 1
    cli.tap_dpad(0.0, 1.0)
    assert cli.state()["target_state"]["focus_zone"] == "top_bar"
    cli.tap("B")
    assert cli.state()["target_state"]["focus_zone"] == "game_shelf"
    print(f"[{label}] PASS 1/10: Launcher 3-zone Carousel & Grid pure-gamepad navigation", flush=True)

    # 2. Open Control Center (Y) & 30-press Shoulder Button (LB/RB) Anti-Double-Jump Stress Test
    cli.tap("Y", settle_s=0.35)
    st = cli.state()
    assert st["target_state"]["screen"] == "control_center", st
    assert st["target_state"]["active_tab"] == 0, st

    # Test variable cadences specifically around the old 35ms bug window!
    cadences = [(0.012, 0.020), (0.020, 0.032), (0.025, 0.036), (0.030, 0.045), (0.040, 0.070)]
    for round_idx, (hold_s, gap_s) in enumerate(cadences):
        # Tab 0 -> RB -> Tab 1 (strictly +1 action, active_tab == 1!)
        c0 = cli.state()["action_count"]
        cli.tap("RB", hold_s=hold_s, settle_s=gap_s)
        s1 = cli.state()
        assert s1["action_count"] - c0 == 1, f"Duplicate RB dispatch at cadence {hold_s}/{gap_s}: {s1['action_count']} vs {c0}"
        assert s1["target_state"]["active_tab"] == 1, f"RB jumped >1 tab at round {round_idx}: {s1['target_state']}"

        # Tab 1 -> RB -> Tab 2
        c1 = cli.state()["action_count"]
        cli.tap("RB", hold_s=hold_s, settle_s=gap_s)
        s2 = cli.state()
        assert s2["action_count"] - c1 == 1
        assert s2["target_state"]["active_tab"] == 2, f"Expected tab 2: {s2['target_state']}"

        # Extra RB at rightmost tab 2 must clamp at 2
        cli.tap("RB", hold_s=hold_s, settle_s=gap_s)
        assert cli.state()["target_state"]["active_tab"] == 2

        # Tab 2 -> LB -> Tab 1 -> LB -> Tab 0
        cli.tap("LB", hold_s=hold_s, settle_s=gap_s)
        assert cli.state()["target_state"]["active_tab"] == 1, "LB jumped >1 tab!"
        cli.tap("LB", hold_s=hold_s, settle_s=gap_s)
        assert cli.state()["target_state"]["active_tab"] == 0
        cli.tap("LB", hold_s=hold_s, settle_s=gap_s)
        assert cli.state()["target_state"]["active_tab"] == 0
    print(f"[{label}] PASS 2/10: 30x LB/RB stress test across 12ms..70ms cadences (0 double-jumps!)", flush=True)

    # 3. Fine-Grained Preset Chip Focus & Confirm (原生 120 / 锁60插120 / 锁30插60 / 超分+120)
    assert cli.state()["target_state"]["focused_id"] == "rec_apply"
    # Push Left Stick Down once -> lands on individual preset chips row ("presets")
    cli.flick_stick(0.0, -0.88)
    st = cli.state()
    assert st["target_state"]["focused_id"] == "presets", st["target_state"]

    # Normalize to leftmost chip 0 ("原生 120") and press A
    for _ in range(4):
        cli.tap_dpad(-1.0, 0.0)
    assert cli.state()["target_state"]["focused_sub_index"] == 0
    cli.tap("A")
    assert cli.state()["defaults"]["frame_cap"] == "120" and cli.state()["defaults"]["frame_gen"] == "off"

    # Move Right to chip 1 ("锁60插120") -> verify moving focus alone did NOT mutate settings yet!
    cli.tap_dpad(1.0, 0.0)
    st_pre = cli.state()
    assert st_pre["target_state"]["focused_sub_index"] == 1
    assert st_pre["defaults"]["frame_cap"] == "120", "Focus move must not mutate preset before pressing A!"
    take_screenshot(udid, shot_dir, f"{label}_02_cc_preset_chip_focus")

    # Press A to confirm "锁60插120"
    cli.tap("A")
    st_60 = cli.state()
    assert st_60["defaults"]["frame_cap"] == "60" and st_60["defaults"]["frame_gen"] == "2x", st_60["defaults"]

    # Move Right to chip 2 ("锁30插60") and press A
    cli.tap_dpad(1.0, 0.0)
    assert cli.state()["target_state"]["focused_sub_index"] == 2
    cli.tap("A")
    st_30 = cli.state()
    assert st_30["defaults"]["frame_cap"] == "30" and st_30["defaults"]["frame_gen"] == "2x", st_30["defaults"]
    print(f"[{label}] PASS 3/10: Individual preset chips (原生120 / 锁60插120 / 锁30插60) focus & A-confirm", flush=True)

    # 4. Full Scroll-Follow Verification Across All 3 Control Center Tabs (7 + 6 + 14 atomic items)
    while cli.state()["target_state"]["focused_row"] > 0:
        cli.tap_dpad(0.0, 1.0)
    for tab_idx in (0, 1, 2):
        while cli.state()["target_state"]["active_tab"] < tab_idx:
            cli.tap("RB", settle_s=0.10)
        st = cli.state()["target_state"]
        total_rows = st["available_rows_count"]
        assert st["focused_row"] == 0 and st["is_visible_in_scroll"] is True, st
        visited = [st["focused_id"]]
        for expected_r in range(1, total_rows):
            cli.flick_stick(0.0, -0.88, settle_s=0.07)
            ts = cli.state()["target_state"]
            assert ts["focused_row"] == expected_r, f"Tab {tab_idx} expected row {expected_r}, got {ts}"
            assert ts["is_visible_in_scroll"] is True, f"Tab {tab_idx} row {expected_r} ({ts['focused_id']}) NOT scrolled into viewport! {ts}"
            visited.append(ts["focused_id"])
        take_screenshot(udid, shot_dir, f"{label}_03_cc_tab{tab_idx}_bottom_scrolled")
        # Scroll all the way back to row 0 and verify scroll returns cleanly to top
        for expected_r in range(total_rows - 2, -1, -1):
            cli.flick_stick(0.0, 0.88, settle_s=0.05)
            ts = cli.state()["target_state"]
            assert ts["focused_row"] == expected_r
            assert ts["is_visible_in_scroll"] is True, f"Upward scroll failed on tab {tab_idx} row {expected_r}: {ts}"
        print(f"[{label}]   Tab {tab_idx} traversed {len(visited)} atomic controls with 100% viewport scroll-follow: {visited}", flush=True)

    # Verify Switch 2 BLE switch on Tab 2 row 0 does NOT accidentally disconnect on Right!
    assert cli.state()["target_state"]["active_tab"] == 2
    assert cli.state()["target_state"]["focused_id"] == "ns2_ble"
    if cli.state()["target_state"]["focused_label"] == "OFF":
        cli.tap("A")
    assert cli.state()["target_state"]["focused_label"] == "ON"
    cli.tap_dpad(1.0, 0.0)  # Pressing Right while ON must keep it ON
    assert cli.state()["target_state"]["focused_label"] == "ON"
    cli.tap_dpad(-1.0, 0.0)  # Pressing Left turns OFF deterministically
    assert cli.state()["target_state"]["focused_label"] == "OFF"
    cli.tap("A")  # Toggle back ON
    assert cli.state()["target_state"]["focused_label"] == "ON"
    print(f"[{label}] PASS 4/10: All 3 Control Center tabs atomic focus + scroll-follow + safe BLE switch", flush=True)

    # 5. Analog Stick Hold-Repeat (0.40s initial + 0.12s repeat) & Schmitt Hysteresis Jitter
    cli.pad("ls", 0.0, -0.92)
    time.sleep(1.25)  # Should repeat smoothly down Tab 2 and clamp cleanly at bottom without wrapping!
    cli.pad("ls", 0.0, 0.0)
    time.sleep(0.15)
    after_hold = cli.state()
    bottom_row = after_hold["target_state"]["focused_row"]
    assert bottom_row >= 5, f"Hold-repeat did not advance down Tab 2: {after_hold['target_state']}"
    assert after_hold["target_state"]["is_visible_in_scroll"] is True, after_hold["target_state"]
    assert after_hold["held_dir"] == -1 and after_hold["repeat_active"] is False
    time.sleep(0.25)
    assert cli.state()["target_state"]["focused_row"] == bottom_row, "Runaway repeat timer after stick release!"

    # Schmitt hysteresis jitter test: push Up (- > +0.62), dip to +0.40 (> 0.30 releaseDead), ensure NO double trigger
    c_before = cli.state()["action_count"]
    cli.pad("ls", 0.0, 0.65)
    time.sleep(0.05)
    cli.pad("ls", 0.12, 0.40)
    time.sleep(0.05)
    cli.pad("ls", 0.0, 0.58)
    time.sleep(0.05)
    cli.pad("ls", 0.00005, 0.00005)
    time.sleep(0.03)
    cli.pad("ls", 0.0, 0.0)  # Must not be swallowed by 1e-4 deadband!
    time.sleep(0.06)
    st_hyst = cli.state()
    assert st_hyst["action_count"] - c_before == 1, f"Schmitt hysteresis failed: delta={st_hyst['action_count'] - c_before}"
    assert st_hyst["held_dir"] == -1, f"Exact 0.0 stick release was swallowed! {st_hyst}"
    print(f"[{label}] PASS 5/10: Stick hold-repeat (0.40s/0.12s) + Schmitt hysteresis + micro-step 0.0f release", flush=True)

    # 6. InputGate Protection on Text-Field UIAlertController (ns2_bond)
    # Navigate to ns2_bond on Tab 2
    while cli.state()["target_state"]["focused_row"] > 0:
        cli.tap_dpad(0.0, 1.0, settle_s=0.03)
    while cli.state()["target_state"]["focused_id"] != "ns2_bond":
        cli.tap_dpad(0.0, -1.0, settle_s=0.04)
    cli.tap("A", settle_s=0.15)
    st_alert = cli.wait_top_vc("UIAlertController")
    assert st_alert["alert_info"]["text_field_count"] == 1, st_alert
    c_alert = st_alert["action_count"]
    # Try pressing LB, RB, Down, Left, A while alert is up -> MUST NOT leak to Control Center!
    for btn_or_dir in ("LB", "RB", "A"):
        cli.tap(btn_or_dir, settle_s=0.05)
    cli.flick_stick(0.0, -0.9, settle_s=0.05)
    assert cli.state()["action_count"] == c_alert, "Gamepad leaked through UIAlertController InputGate!"
    assert cli.state()["top_vc_class"] == "UIAlertController"
    # Press B -> cleanly cancels UIAlertController!
    cli.tap("B", settle_s=0.10)
    st_after_alert = cli.wait_top_vc("MCGraphicsSettingsViewController")
    assert st_after_alert["target_state"]["focused_id"] == "ns2_bond"
    print(f"[{label}] PASS 6/10: InputGate blocks background bleed on text UIAlertController and B cancels cleanly", flush=True)

    # 7. Live Language Switch Focus & Scroll Preservation
    while cli.state()["target_state"]["focused_id"] != "language":
        cli.tap_dpad(0.0, -1.0, settle_s=0.05)
    assert cli.state()["target_state"]["is_visible_in_scroll"] is True
    cli.tap_dpad(1.0, 0.0, settle_s=0.45)
    st_lang = cli.wait_screen("control_center")
    assert st_lang["target_state"]["active_tab"] == 2
    assert st_lang["target_state"]["focused_id"] == "language", f"Lost focus after language reload: {st_lang['target_state']}"
    assert st_lang["target_state"]["is_visible_in_scroll"] is True, f"Language row not scrolled into view after reload: {st_lang['target_state']}"
    cli.tap_dpad(-1.0, 0.0, settle_s=0.45)
    cli.wait_screen("control_center")
    print(f"[{label}] PASS 7/10: Language switch reloads Control Center keeping focus & scroll on 'language'", flush=True)

    # Close Control Center with B
    cli.tap("B", settle_s=0.15)
    cli.wait_screen("library")

    # 8. Quick Tools (X), LAN Companion, Game Menu (Menu), and Save Vault Full Loop (Snapshots + Lock + Rollback)
    cli.tap("X", settle_s=0.15)
    cli.wait_screen("action_menu")
    cli.tap("A", settle_s=0.15)  # Item 0: LAN Companion
    cli.wait_screen("lan_companion")
    cli.tap("A", settle_s=0.15)  # Start LAN server
    assert cli.state()["target_state"]["server_running"] is True
    cli.tap_dpad(1.0, 0.0)
    assert cli.state()["target_state"]["focused_id"] == "copy_url"
    cli.tap_dpad(-1.0, 0.0)
    cli.tap("A", settle_s=0.15)  # Stop LAN server
    assert cli.state()["target_state"]["server_running"] is False
    cli.tap("B", settle_s=0.15)
    cli.wait_screen("library")

    # Ensure a real game card (not the trailing +Import card) is selected, then open Game Menu via Menu -> item 1: Save Vault
    while cli.state()["target_state"]["selected_game_index"] >= 6:
        cli.tap_dpad(-1.0, 0.0)
    cli.tap("Menu", settle_s=0.15)
    cli.wait_screen("action_menu")
    cli.tap_dpad(0.0, -1.0)
    cli.tap("A", settle_s=0.15)
    cli.wait_screen("save_vault")

    # Create 4 snapshots using pure gamepad A/X and dismiss info alerts with A!
    for i in range(4):
        cli.tap("X", settle_s=0.10)
        cli.wait_top_vc("UIAlertController")
        cli.tap("A", settle_s=0.10)  # Dismiss 1-button "Backup Saved" alert via pure gamepad A!
        cli.wait_top_vc("MCSaveVaultViewController")

    sv_rows = cli.state()["target_state"]["available_rows_count"]
    assert sv_rows >= 7, f"Expected Save Vault rows + 4 snapshots, got {cli.state()['target_state']}"
    # Scroll down through every item & snapshot in Save Vault, verifying 100% viewport visibility!
    for r in range(1, sv_rows):
        cli.flick_stick(0.0, -0.88, settle_s=0.07)
        ts = cli.state()["target_state"]
        assert ts["focused_row"] == r and ts["is_visible_in_scroll"] is True, f"Save Vault scroll-follow failed at {r}: {ts}"
    take_screenshot(udid, shot_dir, f"{label}_04_save_vault_snapshots_scrolled")

    # On bottom snapshot: Left -> Lock button -> A (toggles lock while preserving focus!), Right -> Rollback -> A -> Confirm menu!
    snap_id = cli.state()["target_state"]["focused_id"]
    assert snap_id.startswith("snapshot_"), snap_id
    cli.tap_dpad(-1.0, 0.0)
    assert cli.state()["target_state"]["focused_sub_index"] == 0
    cli.tap("A", settle_s=0.12)
    assert cli.state()["target_state"]["focused_id"] == snap_id
    cli.tap_dpad(1.0, 0.0)
    assert cli.state()["target_state"]["focused_sub_index"] == 1
    cli.tap("A", settle_s=0.15)  # Opens Rollback MCActionMenuViewController (default selectedIndex=1 Cancel)
    st_rb = cli.wait_screen("action_menu")
    assert st_rb["target_state"]["focused_row"] == 1, "Rollback confirmation should default to safe Cancel!"
    take_screenshot(udid, shot_dir, f"{label}_05_save_vault_rollback_choice")
    cli.tap_dpad(0.0, 1.0)  # Move Up to row 0 ("Backup & Roll Back")
    assert cli.state()["target_state"]["focused_row"] == 0
    cli.tap("A", settle_s=0.15)  # Execute rollback!
    cli.wait_top_vc("UIAlertController")  # "Rolled Back ✓" alert
    cli.tap("A", settle_s=0.10)  # Dismiss info alert with gamepad A
    cli.wait_top_vc("MCSaveVaultViewController")
    assert cli.state()["target_state"]["screen"] == "save_vault"
    cli.tap("B", settle_s=0.15)
    cli.wait_screen("library")
    print(f"[{label}] PASS 8/10: Quick Tools, LAN Companion, Save Vault snapshots scroll, lock & rollback choice flow", flush=True)

    # 9. Simultaneous D-Pad + Left Stick Conflict Resolution
    while cli.state()["target_state"]["selected_game_index"] > 0:
        cli.tap_dpad(-1.0, 0.0, settle_s=0.04)
    assert cli.state()["target_state"]["selected_game_index"] == 0
    cli.pad("ls", 0.85, 0.0)
    time.sleep(0.06)
    idx_after_ls = cli.state()["target_state"]["selected_game_index"]
    assert idx_after_ls == 1, f"Expected Left Stick Right to reach index 1, got {idx_after_ls}"
    # While Stick is still held Right, press D-Pad Left -> D-Pad must take priority!
    cli.pad("dpad", -1.0, 0.0)
    time.sleep(0.06)
    st_conflict = cli.state()
    assert st_conflict["target_state"]["selected_game_index"] == 0, (
        f"D-Pad Left did not take priority over held Stick Right: {st_conflict['target_state']}"
    )
    cli.pad("dpad", 0.0, 0.0)
    time.sleep(0.06)
    st_fallback = cli.state()
    assert st_fallback["target_state"]["selected_game_index"] == 1, (
        f"Releasing D-Pad while Stick still held Right should resume Stick Right: {st_fallback['target_state']}"
    )
    cli.pad("ls", 0.0, 0.0)
    time.sleep(0.25)
    st_clean = cli.state()
    assert st_clean["held_dir"] == -1 and st_clean["repeat_active"] is False, st_clean
    assert st_clean["target_state"]["selected_game_index"] == 1, f"Runaway drift after dual-pad release: {st_clean}"
    print(f"[{label}] PASS 9/10: Simultaneous D-Pad + Left Stick priority & clean release", flush=True)

    # 10. In-Game Overlay Panel Pure-Gamepad Control + Guest Input Gate
    cli.set_overlay(True)
    st_ov = cli.state()
    assert bool(st_ov["suspended"]), st_ov
    assert bool(st_ov["overlay_panel"]["attached"]), st_ov
    assert not st_ov["overlay_panel"]["panel_open"], st_ov
    assert not st_ov["overlay_panel"]["gated"], st_ov

    # Open via Options + Menu chord
    cli.button("options", 1.0)
    cli.button("menu", 1.0)
    time.sleep(0.10)
    cli.button("options", 0.0)
    cli.button("menu", 0.0)
    ov = cli.wait_overlay(lambda o: bool(o.get("panel_open")), "Options+Menu open")
    assert bool(ov["gated"]) and bool(ov["ring_visible"]), ov
    assert ov["focus_row"] == 0 and ov["focus_col"] == 0, ov
    hud_before = bool(ov["hud_enabled"])
    act_before = ov["activations"]

    # Navigate Right twice across row 0 -> HUD chip (col 2), confirm with A
    for exp_col in (1, 2):
        cli.tap_dpad(1.0, 0.0, hold_s=0.085, settle_s=0.085)
        ov = cli.wait_overlay(lambda o, ec=exp_col: o.get("focus_col") == ec, f"focus_col={exp_col}")
    cli.tap("A", hold_s=0.085, settle_s=0.095)
    ov = cli.wait_overlay(lambda o: o.get("activations", 0) >= act_before + 1, "HUD toggle activation")
    assert bool(ov["hud_enabled"]) == (not hud_before), ov

    # Navigate Down twice to HDR row (row 2) and Left once, then capture screenshot with visible teal focus ring
    cli.tap_dpad(0.0, -1.0, hold_s=0.085, settle_s=0.085)
    cli.tap_dpad(0.0, -1.0, hold_s=0.085, settle_s=0.085)
    cli.wait_overlay(lambda o: o.get("focus_row") == 2, "focus_row=2")
    cli.tap_dpad(-1.0, 0.0, hold_s=0.085, settle_s=0.085)
    cli.tap("A", hold_s=0.085, settle_s=0.095)
    ov = cli.wait_overlay(lambda o: o.get("activations", 0) >= act_before + 2, "HDR chip activation")
    assert bool(ov["gated"]) and bool(ov["ring_visible"]), ov
    take_screenshot(udid, shot_dir, f"{label}_06_ingame_overlay_gamepad_panel")

    # Press B -> panel closes & guest input gate clears
    cli.tap("B", hold_s=0.085, settle_s=0.095)
    ov = cli.wait_overlay(lambda o: not o.get("panel_open"), "B close")
    assert not ov["gated"] and not ov["ring_visible"], ov

    # Also verify L3 + R3 chord opens and B closes cleanly
    cli.button("l3", 1.0)
    cli.button("r3", 1.0)
    time.sleep(0.10)
    cli.button("l3", 0.0)
    cli.button("r3", 0.0)
    ov = cli.wait_overlay(lambda o: bool(o.get("panel_open")), "L3+R3 open")
    assert bool(ov["gated"]), ov
    cli.tap("B", hold_s=0.085, settle_s=0.095)
    ov = cli.wait_overlay(lambda o: not o.get("panel_open"), "L3+R3 close")
    assert not ov["gated"], ov

    cli.set_overlay(False)
    assert not cli.state()["suspended"]
    print(f"[{label}] PASS 10/10: In-game overlay panel pure-gamepad chord (Options+Menu / L3+R3), focus ring & guest input gate", flush=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--iphone-udid", required=True)
    ap.add_argument("--iphone-app", required=True)
    ap.add_argument("--ipad-udid", default="")
    ap.add_argument("--ipad-app", default="")
    ap.add_argument("--screenshots", required=True)
    args = ap.parse_args()

    run_suite_on_simulator(
        udid=args.iphone_udid,
        label="iPhone_Landscape",
        app_path=args.iphone_app,
        bundle_id="com.macosgametoios.maccontainer.sim",
        port=18491,
        shot_dir=args.screenshots,
    )
    if args.ipad_udid and args.ipad_app:
        run_suite_on_simulator(
            udid=args.ipad_udid,
            label="iPad",
            app_path=args.ipad_app,
            bundle_id="com.macosgametoios.maccontainer.simpad",
            port=18492,
            shot_dir=args.screenshots,
        )
    print("\nALL PURE-GAMEPAD SIMULATOR E2E SUITES PASSED 100%!", flush=True)


if __name__ == "__main__":
    main()
