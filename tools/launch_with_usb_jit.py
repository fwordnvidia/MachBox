#!/usr/bin/env python3
"""Reusable host-side JIT launcher (CS_DEBUGGED=1) via CoreDevice LLDB, WireGuard check, or iPad fallback.

Channels (attempted in order):
  A) Host-paired CoreDevice `xcrun lldb` attach -> continue -> detach (zero phone VPN required).
     Supports both `cold-boot` (--start-stopped so CS_DEBUGGED=1 is set BEFORE main())
     and `attach` (instant attach/detach on an already-running PID).
  B) Status check for phone WireGuard loopback (10.7.0.2 / MachBoxJITHelper) without blocking.
  C) Optional `--fallback-ipad` to target iPad Pro 11" M2 (com.kurosaki.macprobe).
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Optional

IPHONE_AIR_UDID = "00008150-000A3C960178401C"
IPHONE_AIR_BUNDLE = "com.kurosaki.macprobe.hkb7798c37"
IPAD_PRO_M2_UDID = "00008112-0016094934DA201E"
IPAD_PRO_M2_BUNDLE = "com.kurosaki.macprobe"


def parse_pid_from_devicectl_json(raw_json: str) -> Optional[int]:
    """Extract launched process PID from `devicectl device process launch --json-output` output."""
    try:
        data = json.loads(raw_json)
    except (ValueError, TypeError):
        return None
    res = data.get("result") or {}
    proc = res.get("process") or {}
    pid = proc.get("processIdentifier") or proc.get("pid")
    if isinstance(pid, int) and pid > 0:
        return pid
    if isinstance(pid, str) and pid.isdigit() and int(pid) > 0:
        return int(pid)
    return None


def parse_pid_from_launch_text(output: str) -> Optional[int]:
    """Fallback regex parser for `devicectl` launch output when JSON is absent."""
    m = re.search(r"Launched application .*? with pid (\d+)", output)
    if m:
        return int(m.group(1))
    m2 = re.search(r"processIdentifier['\"]?\s*[:=]\s*(\d+)", output)
    if m2:
        return int(m2.group(1))
    return None


def parse_running_pid_from_processes(output: str, match_name: str = "MacContainer") -> Optional[int]:
    for line in output.splitlines():
        if match_name in line:
            parts = line.strip().split()
            if parts and parts[0].isdigit():
                return int(parts[0])
    return None


def build_lldb_attach_detach_script(
    udid: str,
    pid: int,
    mode: str,
    service_sec: int = 40,
    stay_resident: bool = False,
    detach_on_x16_0: bool = False,
    detach_after_sec: int = 0,
) -> str:
    """Generate an inline LLDB Python script that attaches, services BRK #0xf00d requests, and detaches."""
    is_cold = "True" if mode == "cold-boot" else "False"
    resident = "True" if (stay_resident and not detach_on_x16_0) else "False"
    instant_detach = "True" if detach_on_x16_0 else "False"
    return f"""
import lldb, re, signal, struct, sys, time
dbg = lldb.debugger
dbg.SetAsync(True)
ci = dbg.GetCommandInterpreter()
r = lldb.SBCommandReturnObject()
for cmd in ("device select {udid}", "device process attach --pid {pid}"):
    ci.HandleCommand(cmd, r)
    print(f"[usb-jit] {{cmd}} -> ok={{r.Succeeded()}} out={{r.GetOutput().strip()[:180]}} err={{r.GetError().strip()[:240]}}")
    sys.stdout.flush()
proc = dbg.GetSelectedTarget().GetProcess()
attached = False
for _ in range(180):
    proc = dbg.GetSelectedTarget().GetProcess()
    if proc.IsValid() and proc.GetState() in (lldb.eStateStopped, lldb.eStateRunning):
        attached = True
        break
    time.sleep(0.1)
st = proc.GetState() if proc.IsValid() else lldb.eStateInvalid
print(f"[usb-jit] attached={{attached}} state={{lldb.SBDebugger.StateAsCString(st)}} pid={{proc.GetProcessID() if proc.IsValid() else 0}} stay_resident={resident} service_sec={int(service_sec)}")
sys.stdout.flush()
if not attached:
    print("[usb-jit] ERROR: attach did not reach stopped/running state")
    sys.stdout.flush()
    sys.exit(2)

stop_requested = [False]
def _on_sig(_signum, _frame):
    stop_requested[0] = True
for _sig in (signal.SIGINT, signal.SIGTERM):
    try:
        signal.signal(_sig, _on_sig)
    except Exception:
        pass

ci.HandleCommand("process handle SIGBUS SIGSEGV SIGILL SIGFPE SIGUSR1 SIGUSR2 SIGALRM -p true -s false -n false", r)
if {is_cold} or st == lldb.eStateStopped:
    cr = proc.Continue()
    print(f"[usb-jit] continue ok={{cr.Success()}} err={{cr.GetCString() or ''}}")
    sys.stdout.flush()

deadline = time.monotonic() + {int(service_sec)}
detached = False
clean_exit = False
prepared_count = 0
stop_count = 0
non_f00d_stops = 0
detach_after_sec = {int(detach_after_sec)}
first_prep_ts = None
while not stop_requested[0] and time.monotonic() < deadline and proc.IsValid():
    if detach_after_sec > 0 and first_prep_ts is not None and (time.monotonic() - first_prep_ts) >= detach_after_sec:
        dr = proc.Detach()
        print(f"[usb-jit] detach_after_sec={{detach_after_sec}} ok={{dr.Success()}} prepared={{prepared_count}} non_f00d_stops={{non_f00d_stops}}")
        sys.stdout.flush()
        detached = dr.Success()
        break
    st = proc.GetState()
    if st in (lldb.eStateExited, lldb.eStateDetached, lldb.eStateCrashed):
        print(f"[usb-jit] process ended state={{lldb.SBDebugger.StateAsCString(st)}} prepared={{prepared_count}}")
        sys.stdout.flush()
        detached = (st == lldb.eStateDetached)
        clean_exit = (st == lldb.eStateExited)
        break
    if st == lldb.eStateStopped:
        stop_count += 1
        th = None
        for i in range(proc.GetNumThreads()):
            cand = proc.GetThreadAtIndex(i)
            sr = cand.GetStopReason()
            if sr in (lldb.eStopReasonException, lldb.eStopReasonSignal, lldb.eStopReasonBreakpoint):
                th = cand
                break
        if th is None:
            th = proc.GetSelectedThread()
        fr = th.GetFrameAtIndex(0) if th and th.IsValid() else None
        if fr and fr.IsValid():
            pc = fr.GetPC()
            merr = lldb.SBError()
            raw_insn = proc.ReadMemory(pc, 4, merr)
            if merr.Success() and raw_insn and len(raw_insn) == 4:
                insn = struct.unpack("<I", raw_insn)[0]
                if (insn & 0xFFE0001F) == 0xD4200000:
                    imm16 = (insn >> 5) & 0xFFFF
                    if imm16 == 0xF00D:
                        x16 = fr.FindRegister("x16").GetValueAsUnsigned(0)
                        x0 = fr.FindRegister("x0").GetValueAsUnsigned(0)
                        x1 = fr.FindRegister("x1").GetValueAsUnsigned(0)
                        fr.SetPC(pc + 4)
                        if x16 == 0:
                            if {resident}:
                                print(f"[usb-jit] brk 0xf00d x16=0 acknowledged (staying resident for future JIT allocs) prepared={{prepared_count}} non_f00d_stops={{non_f00d_stops}}")
                                sys.stdout.flush()
                                proc.Continue()
                                continue
                            dr = proc.Detach()
                            if {instant_detach}:
                                print(f"[usb-jit] instant detach after prealloc prepared={{prepared_count}} non_f00d_stops={{non_f00d_stops}} ok={{dr.Success()}} final_state={{lldb.SBDebugger.StateAsCString(proc.GetState())}}")
                            print(f"[usb-jit] brk 0xf00d detach ok={{dr.Success()}} err={{dr.GetCString() or ''}} prepared={{prepared_count}} non_f00d_stops={{non_f00d_stops}} final_state={{lldb.SBDebugger.StateAsCString(proc.GetState())}}")
                            sys.stdout.flush()
                            detached = dr.Success()
                            break
                        elif x16 == 1:
                            addr = x0
                            if x0 == 0 and x1 > 0:
                                aerr = lldb.SBError()
                                cand_addr = proc.AllocateMemory(x1, lldb.ePermissionsReadable | lldb.ePermissionsExecutable, aerr)
                                if aerr.Success() and cand_addr != lldb.LLDB_INVALID_ADDRESS and cand_addr != 0:
                                    addr = cand_addr
                                else:
                                    pr = lldb.SBCommandReturnObject()
                                    ci.HandleCommand(f"process plugin packet send _M{{x1:x}},rx", pr)
                                    pout = (pr.GetOutput() or "").strip()
                                    m = re.search(r"([0-9a-fA-F]{{6,16}})", pout)
                                    if m:
                                        addr = int(m.group(1), 16)
                                    print(f"[usb-jit] alloc_fallback err={{aerr.GetCString() or ''}} pkt={{pout[:120]}} -> addr={{hex(addr)}}")
                                    sys.stdout.flush()
                            prep_pages = 0
                            prep_mode = "none"
                            if addr != 0 and x1 > 0:
                                chunk = b"\\x00" * (256 * 1024)
                                werr = lldb.SBError()
                                off = 0
                                fell_back = False
                                t_prep = time.monotonic()
                                while off < x1:
                                    n = min(len(chunk), x1 - off)
                                    buf = chunk if n == len(chunk) else (b"\\x00" * n)
                                    w = proc.WriteMemory(addr + off, buf, werr)
                                    if not werr.Success() or w != n:
                                        fell_back = True
                                        break
                                    off += n
                                if fell_back:
                                    prep_mode = "1b_per_16k"
                                    for p_off in range(off, x1, 16384):
                                        pe = lldb.SBError()
                                        proc.WriteMemory(addr + p_off, b"\\x00", pe)
                                        if pe.Success():
                                            prep_pages += 1
                                else:
                                    prep_mode = "bulk_256k"
                                    prep_pages = (x1 + 16383) // 16384
                                print(f"[usb-jit] txm prepare_memory_region addr={{hex(addr)}} size={{hex(x1)}} mode={{prep_mode}} pages={{prep_pages}} dt={{(time.monotonic()-t_prep)*1000:.1f}}ms")
                                sys.stdout.flush()
                            rx0 = fr.FindRegister("x0")
                            if rx0 and rx0.IsValid():
                                rx0.SetValueFromCString(hex(addr))
                            prepared_count += 1
                            if first_prep_ts is None:
                                first_prep_ts = time.monotonic()
                            print(f"[usb-jit] brk 0xf00d prepare size={{hex(x1)}} -> addr={{hex(addr)}}")
                            sys.stdout.flush()
                            proc.Continue()
                            continue
                        elif x16 == 3:
                            rx0 = fr.FindRegister("x0")
                            if rx0 and rx0.IsValid():
                                rx0.SetValueFromCString("0x0")
                            print("[usb-jit] brk 0xf00d map_page_zero -> 0")
                            sys.stdout.flush()
                            proc.Continue()
                            continue
        non_f00d_stops += 1
        if stop_count <= 8:
            print(f"[usb-jit] non-f00d stop #{{non_f00d_stops}} pc={{hex(fr.GetPC()) if fr and fr.IsValid() else '0x0'}} reason={{th.GetStopReason() if th and th.IsValid() else -1}} -> continue")
            sys.stdout.flush()
        proc.Continue()
    time.sleep(0.05)

if not detached and not clean_exit and proc.IsValid() and proc.GetState() not in (lldb.eStateExited, lldb.eStateDetached):
    dr = proc.Detach()
    print(f"[usb-jit] timeout detach ok={{dr.Success()}} err={{dr.GetCString() or ''}} prepared={{prepared_count}} non_f00d_stops={{non_f00d_stops}} final_state={{lldb.SBDebugger.StateAsCString(proc.GetState())}}")
    sys.stdout.flush()
elif clean_exit:
    print(f"[usb-jit] clean exit ok=True prepared={{prepared_count}} non_f00d_stops={{non_f00d_stops}}")
    sys.stdout.flush()
"""


def check_device_unlocked(udid: str) -> tuple[bool, str]:
    try:
        r = subprocess.run(
            ["xcrun", "devicectl", "device", "info", "lockState", "--device", udid, "--timeout", "15"],
            capture_output=True, text=True, timeout=25,
        )
    except Exception as e:
        return False, str(e)
    out = (r.stdout or "") + (r.stderr or "")
    if r.returncode != 0:
        return False, out.strip()[:200]
    unlocked = "passcodeRequired: false" in out
    return unlocked, out.strip()[:200]


def probe_wireguard_channel() -> dict:
    """Non-blocking diagnostic check for Channel B (10.7.0.2 loopback VPN)."""
    try:
        r = subprocess.run(
            ["ping", "-c", "1", "-W", "500", "10.7.0.2"],
            capture_output=True, text=True, timeout=3,
        )
        return {"reachable": r.returncode == 0, "ip": "10.7.0.2"}
    except Exception:
        return {"reachable": False, "ip": "10.7.0.2"}


def launch_cold_stopped(udid: str, bundle_id: str, env: dict[str, str], timeout_s: int = 30) -> tuple[Optional[int], str]:
    with tempfile.NamedTemporaryFile(prefix="mb_launch_", suffix=".json", delete=False) as tf:
        json_path = tf.name
    try:
        cmd = [
            "xcrun", "devicectl", "device", "process", "launch",
            "--device", udid,
            "--terminate-existing",
            "--start-stopped",
            "--json-output", json_path,
        ]
        if env:
            cmd += ["--environment-variables", json.dumps(env)]
        cmd += [bundle_id, "--timeout", str(timeout_s)]
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout_s + 15)
        raw_text = (r.stdout or "") + "\n" + (r.stderr or "")
        pid = None
        if os.path.isfile(json_path):
            content = Path(json_path).read_text(encoding="utf-8", errors="ignore")
            pid = parse_pid_from_devicectl_json(content)
        if pid is None:
            pid = parse_pid_from_launch_text(raw_text)
        if r.returncode != 0 or pid is None:
            return None, f"rc={r.returncode} pid={pid} out={raw_text.strip()[:400]}"
        return pid, raw_text.strip()
    finally:
        try:
            os.unlink(json_path)
        except OSError:
            pass


def find_running_pid(udid: str, match_name: str = "MacContainer") -> Optional[int]:
    r = subprocess.run(
        ["xcrun", "devicectl", "device", "info", "processes", "--device", udid, "--timeout", "15"],
        capture_output=True, text=True, timeout=25,
    )
    if r.returncode != 0:
        return None
    return parse_running_pid_from_processes(r.stdout or "", match_name)


def run_lldb_jit_activate(
    udid: str,
    pid: int,
    mode: str,
    timeout_s: int = 60,
    service_sec: int = 40,
    stay_resident: bool = False,
    detach_on_x16_0: bool = False,
    detach_after_sec: int = 0,
) -> tuple[bool, str]:
    eff_timeout = max(timeout_s, service_sec + 45)
    with tempfile.NamedTemporaryFile(prefix="mb_usb_jit_", suffix=".py", mode="w", delete=False) as tf:
        tf.write(
            build_lldb_attach_detach_script(
                udid,
                pid,
                mode,
                service_sec=service_sec,
                stay_resident=stay_resident,
                detach_on_x16_0=detach_on_x16_0,
                detach_after_sec=detach_after_sec,
            )
        )
        script_path = tf.name
    try:
        cmd = [
            "xcrun", "lldb", "--no-lldbinit", "--batch",
            "-o", f"command script import {script_path}",
            "-o", "quit",
        ]
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=eff_timeout)
        out = ((r.stdout or "") + "\n" + (r.stderr or "")).strip()
        m_prep = re.search(r"prepared=(\d+)", out)
        prep_cnt = int(m_prep.group(1)) if m_prep else 0
        ok = (
            r.returncode == 0
            and "attached=True" in out
            and (
                "detach ok=True" in out
                or ("clean exit ok=True" in out and prep_cnt >= 1)
            )
        )
        return ok, out
    except subprocess.TimeoutExpired as e:
        return False, f"lldb timeout after {eff_timeout}s: {e}"
    finally:
        try:
            os.unlink(script_path)
        except OSError:
            pass


def activate_with_usb_jit(
    udid: str,
    bundle_id: str,
    mode: str = "cold-boot",
    env: Optional[dict[str, str]] = None,
    pid: Optional[int] = None,
    lldb_timeout: int = 40,
    service_sec: int = 40,
    stay_resident: Optional[bool] = None,
    detach_on_x16_0: bool = False,
    detach_after_sec: int = 0,
) -> dict:
    env = env or {}
    if stay_resident is None:
        stay_resident = (service_sec >= 120 and not detach_on_x16_0)
    t0 = time.monotonic()
    unlocked, lock_info = check_device_unlocked(udid)
    if not unlocked:
        return {
            "ok": False,
            "channel": "none",
            "udid": udid,
            "bundle_id": bundle_id,
            "error": f"device locked or unreachable: {lock_info}",
        }

    target_pid = pid
    if mode == "cold-boot":
        target_pid, launch_info = launch_cold_stopped(udid, bundle_id, env)
        if target_pid is None:
            return {
                "ok": False,
                "channel": "channel_a_lldb",
                "mode": mode,
                "udid": udid,
                "bundle_id": bundle_id,
                "error": f"cold-boot launch failed: {launch_info}",
            }
    elif target_pid is None:
        target_pid = find_running_pid(udid, "MacContainer")
        if target_pid is None:
            return {
                "ok": False,
                "channel": "channel_a_lldb",
                "mode": mode,
                "udid": udid,
                "bundle_id": bundle_id,
                "error": "no running MacContainer process found",
            }

    ok, lldb_out = run_lldb_jit_activate(
        udid,
        target_pid,
        mode,
        timeout_s=lldb_timeout,
        service_sec=service_sec,
        stay_resident=bool(stay_resident),
        detach_on_x16_0=detach_on_x16_0,
        detach_after_sec=detach_after_sec,
    )
    elapsed_ms = round((time.monotonic() - t0) * 1000.0, 1)
    result = {
        "ok": ok,
        "channel": "channel_a_lldb",
        "mode": mode,
        "udid": udid,
        "bundle_id": bundle_id,
        "pid": target_pid,
        "service_sec": service_sec,
        "stay_resident": bool(stay_resident),
        "elapsed_ms": elapsed_ms,
        "lldb_log": lldb_out[-3500:],
    }
    if not ok:
        result["channel_b_wireguard"] = probe_wireguard_channel()
    return result


def main() -> int:
    ap = argparse.ArgumentParser(description="Activate CS_DEBUGGED=1 on iOS device via paired CoreDevice LLDB.")
    ap.add_argument("--udid", default=IPHONE_AIR_UDID)
    ap.add_argument("--bundle-id", default=IPHONE_AIR_BUNDLE)
    ap.add_argument("--mode", choices=["cold-boot", "attach"], default="cold-boot")
    ap.add_argument("--pid", type=int, default=None)
    ap.add_argument("--env", default=None, help="JSON dict of environment variables for cold-boot")
    ap.add_argument("--service-sec", type=int, default=40, help="Seconds LLDB stays active servicing BRK #0xf00d")
    ap.add_argument("--stay-resident", action="store_true", help="Ignore x16=0 early detach (auto-enabled when service-sec >= 120)")
    ap.add_argument("--detach-on-x16-0", action="store_true", help="Immediately detach on BRK #0xf00d x16=0 after preallocating the JIT pool")
    ap.add_argument("--detach-after-sec", type=int, default=0, help="Force detach N seconds after first TXM pool prepare (0 = disabled)")
    ap.add_argument("--lldb-timeout", type=int, default=60)
    ap.add_argument("--fallback-ipad", action="store_true")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()

    env = json.loads(args.env) if args.env else {}
    stay_res = False if args.detach_on_x16_0 else (True if (args.stay_resident or args.service_sec >= 120) else False)
    eff_lldb_timeout = max(args.lldb_timeout, args.service_sec + 45)
    res = activate_with_usb_jit(
        args.udid,
        args.bundle_id,
        mode=args.mode,
        env=env,
        pid=args.pid,
        lldb_timeout=eff_lldb_timeout,
        service_sec=args.service_sec,
        stay_resident=stay_res,
        detach_on_x16_0=args.detach_on_x16_0,
        detach_after_sec=args.detach_after_sec,
    )
    if not res["ok"] and args.fallback_ipad and args.udid != IPAD_PRO_M2_UDID:
        res_fb = activate_with_usb_jit(
            IPAD_PRO_M2_UDID, IPAD_PRO_M2_BUNDLE, mode=args.mode, env=env, lldb_timeout=args.lldb_timeout
        )
        res_fb["fallback_from"] = res
        res = res_fb

    if args.json:
        print(json.dumps(res, ensure_ascii=False, indent=2))
    else:
        print(f"[usb-jit] ok={res['ok']} channel={res.get('channel')} pid={res.get('pid')} elapsed={res.get('elapsed_ms')}ms")
        if res.get("error"):
            print(f"[usb-jit] error={res['error']}", file=sys.stderr)
        if res.get("lldb_log"):
            print(res["lldb_log"])
    return 0 if res["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
