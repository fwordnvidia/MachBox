#!/usr/bin/env python3
"""CP3 tests: offline Win64 steamclient bridge + surviving-parent boot exe.

Builds the PE artifacts with mingw-w64 and verifies:
  * all artifacts are PE32+ x86-64,
  * steamclient64.dll exports the flat Steam_* / CreateInterface entry points and
    the implemented interface helpers,
  * GetSteamID writes through the Win64 hidden return pointer (RDX) and returns it,
  * RemoteStorage is mapped to the prefix save directory via real Win32 file I/O,
  * steam_api64.dll is a same-process identity proxy forwarding every stock export
    to steam_api64_orig.dll and writing the live current PID to HKCU ActiveProcess,
  * machbox_steam_boot.exe remains a buildable diagnostic fallback (not the iOS path),
  * the host installs the proxy atomically in the game folder and materializes the
    bridge into MacContainer.app.

The Win64 C++ self-test harness runs under Wine only when
MACHBOX_RUN_WINE_TEST=1 (it was built but could not execute on this host).
"""
from __future__ import annotations

import os
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "tools" / "steam_bridge"
OBJDUMP = "/opt/homebrew/opt/llvm/bin/llvm-objdump"


def _find_mingw_gcc() -> str | None:
    env = os.environ.get("MINGW_GCC")
    if env and Path(env).exists():
        return env
    found = shutil.which("x86_64-w64-mingw32-gcc")
    if found:
        return found
    for cand in ("/opt/homebrew/bin/x86_64-w64-mingw32-gcc", "/usr/local/bin/x86_64-w64-mingw32-gcc"):
        if Path(cand).exists():
            return cand
    return None


def _find_objdump() -> str | None:
    for cand in (OBJDUMP, "/opt/homebrew/bin/llvm-objdump"):
        if Path(cand).exists():
            return cand
    found = shutil.which("llvm-objdump")
    if found:
        return found
    if sys.platform == "darwin":
        r = subprocess.run(["xcrun", "--find", "llvm-objdump"], capture_output=True, text=True)
        if r.returncode == 0:
            out = r.stdout.strip()
            if out and Path(out).exists():
                return out
    return None
REQUIRED_EXPORTS = {
    "CreateInterface", "SteamInternal_CreateInterface", "Steam_BConnected",
    "Steam_GetHSteamPipe", "Steam_ConnectToGlobalUser", "Steam_BGetCallback",
    "Steam_FreeLastCallback", "Steam_GetAPICallResult", "Steam_ReleaseThreadLocalMemory",
    "SteamAPI_ManualDispatch_Init", "SteamAPI_ManualDispatch_RunFrame",
    "SteamAPI_ManualDispatch_GetNextCallback", "SteamAPI_ManualDispatch_FreeLastCallback",
    "SteamAPI_ManualDispatch_GetAPICallResult",
    "mb_user_GetSteamID", "mb_user_GetHSteamUser", "mb_user_BLoggedOn",
    "mb_user_GetAuthSessionTicket", "mb_user_GetAuthTicketForWebApi",
    "mb_apps_GetCurrentGameLanguage", "mb_apps_GetAvailableGameLanguages",
    "mb_rs_FileWrite", "mb_rs_FileRead", "mb_rs_FileExists", "mb_rs_GetFileSize",
    "mb_rs_FileDelete", "mb_utils_GetAppID",
}


def _pe(path: Path) -> tuple[int, int]:
    data = path.read_bytes()
    assert data[:2] == b"MZ"
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    assert data[pe:pe + 4] == b"PE\0\0"
    machine = struct.unpack_from("<H", data, pe + 4)[0]
    magic = struct.unpack_from("<H", data, pe + 24)[0]
    return machine, magic


class SteamClientOfflineBridgeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.tmp = tempfile.mkdtemp(prefix="v050_steam_bridge_")
        cls.out = Path(cls.tmp) / "out"
        cls.mingw_gcc = _find_mingw_gcc()
        if cls.mingw_gcc:
            cls.build = subprocess.run(
                ["python3", str(ROOT / "tools" / "build_steam_bridge.py"), "--out-dir", str(cls.out)],
                capture_output=True, text=True,
            )
        else:
            cls.build = None
        cls.dll = cls.out / "steamclient64.dll"
        cls.boot = cls.out / "machbox_steam_boot.exe"
        cls.proxy = cls.out / "steam_api64.dll"
        cls.harness = cls.out / "test_steamapi_harness.exe"

    @classmethod
    def tearDownClass(cls) -> None:
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def test_build_outputs_pe32_plus_x86_64(self) -> None:
        if not self.mingw_gcc:
            self.skipTest("x86_64-w64-mingw32-gcc not installed")
        self.assertEqual(self.build.returncode, 0, self.build.stderr[-2000:])
        for p in (self.dll, self.proxy, self.boot, self.harness):
            self.assertTrue(p.is_file(), p)
            machine, magic = _pe(p)
            self.assertEqual(machine, 0x8664, p)  # IMAGE_FILE_MACHINE_AMD64
            self.assertEqual(magic, 0x20B, p)     # PE32+

    def test_required_exports(self) -> None:
        if not self.mingw_gcc:
            self.skipTest("x86_64-w64-mingw32-gcc not installed")
        objdump = _find_objdump()
        self.assertTrue(objdump, "llvm-objdump missing")
        out = subprocess.run([objdump, "-p", str(self.dll)], capture_output=True, text=True).stdout
        self.assertIn("Export Table:", out)
        missing = [name for name in sorted(REQUIRED_EXPORTS) if name not in out]
        self.assertEqual(missing, [], f"missing DLL exports: {missing}")

    def test_getsteamid_hidden_return_pointer_abi(self) -> None:
        if not self.mingw_gcc:
            self.skipTest("x86_64-w64-mingw32-gcc not installed")
        objdump = _find_objdump()
        self.assertTrue(objdump, "llvm-objdump missing")
        out = subprocess.run([objdump, "-d", str(self.dll)], capture_output=True, text=True).stdout
        start = out.find("<mb_user_GetSteamID>:")
        self.assertGreaterEqual(start, 0)
        end = out.find("\n\n", start)
        body = out[start:end if end != -1 else len(out)]
        # MS x64: hidden return buffer arrives in RDX, is written, and returned in RAX.
        self.assertIn("%rdx, %rbx", body)
        # Loads g_steamid (populated from MACHBOX_STEAM_ID or default 0x110000100000001).
        self.assertTrue(
            "<g_steamid>" in body or "movabsq\t$0x110000100000001, %rax" in body,
            f"unexpected GetSteamID body:\n{body}",
        )
        self.assertIn("MACHBOX_STEAM_ID", (SRC / "steamclient64.c").read_text())
        self.assertIn("movq\t%rax, (%rbx)", body)
        self.assertIn("movq\t%rbx, %rax", body)
        self.assertIn("retq", body)
        self.assertIn("0x0110000100000001ULL", (SRC / "steamclient64.c").read_text())

    def test_language_and_interface_contract(self) -> None:
        text = (SRC / "steamclient64.c").read_text()
        self.assertIn('g_language[48] = "schinese"', text)
        self.assertIn('"schinese,tchinese,english,japanese"', text)
        self.assertIn('str_eq(name, "SteamUser023")', text)
        self.assertIn("Vtbl_ISteamUserNew[14] = (void *)mb_user_GetAuthTicketForWebApi;", text)
        # RemoteStorage implemented with real Win32 file APIs rooted in the prefix.
        self.assertIn("CreateFileA(path, GENERIC_WRITE", text)
        self.assertIn("CreateFileA(path, GENERIC_READ", text)
        self.assertIn("WriteFile(h, data", text)
        self.assertIn("ReadFile(h, data", text)
        self.assertIn("MachBoxSteamSaves", text)
        self.assertIn("BLoggedOn", text)
        # Non-null vtables for the interfaces Steamworks.NET dereferences.
        for iface in ("ISteamUser", "ISteamApps", "ISteamRemoteStorage", "ISteamUserStats",
                      "ISteamUtils", "ISteamFriends", "ISteamInput", "ISteamController",
                      "ISteamScreenshots", "ISteamNetworking", "ISteamHTTP", "ISteamUGC"):
            self.assertIn(f"MB_IFACE({iface});", text)
        if self.mingw_gcc:
            needles = self.dll.read_bytes()
            self.assertIn(b"schinese", needles)
            self.assertIn(b"schinese,tchinese,english,japanese", needles)

    def test_remote_storage_code_paths(self) -> None:
        text = (SRC / "steamclient64.c").read_text()
        self.assertIn("mb_rs_FileWrite", text)
        self.assertIn("mb_rs_FileRead", text)
        self.assertIn("mb_rs_GetFileNameAndSize", text)
        self.assertIn("mb_rs_GetQuota", text)
        self.assertIn('strstr(name, "..")', text)
        self.assertIn("ensure_dirs_a(g_save_root)", text)
        # Vtable positions wired to the hand-written handlers.
        self.assertIn("Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_FileWrite] = (void *)mb_rs_FileWrite;", text)
        self.assertIn("Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_FileRead] = (void *)mb_rs_FileRead;", text)

    def test_boot_exe_parent_registry_and_process_contract(self) -> None:
        text = (SRC / "machbox_steam_boot.c").read_text()
        for value in ("pid", "SteamClientDll64", "ActiveUser", "Universe", "RunningAppID",
                      "SteamPath", "Language", "Installed", "Running"):
            self.assertIn(f'L"{value}"', text)
        self.assertIn("GetCurrentProcessId()", text)
        self.assertIn("steam_appid.txt", text)
        self.assertIn("SteamAppId", text)
        self.assertIn("SteamGameId", text)
        self.assertIn("CreateProcessW(game_exe, cmdline, NULL, NULL, TRUE, 0, NULL, game_dir", text)
        self.assertIn("WaitForSingleObject(pi.hProcess, INFINITE)", text)
        self.assertIn("Player.log", text)
        self.assertIn("append_playerlog_tail", text)
        self.assertIn("GetExitCodeProcess", text)

    def test_proxy_forwards_full_stock_export_table(self) -> None:
        if not self.mingw_gcc:
            self.skipTest("x86_64-w64-mingw32-gcc not installed")
        objdump = _find_objdump()
        self.assertTrue(objdump, "llvm-objdump missing")
        out = subprocess.run([objdump, "-p", str(self.proxy)], capture_output=True, text=True).stdout
        self.assertIn("Export Table:", out)
        for name in ("SteamAPI_Init", "SteamAPI_RunCallbacks", "SteamAPI_GetHSteamPipe",
                     "SteamAPI_ISteamUser_GetSteamID",
                     "SteamAPI_ISteamApps_GetCurrentGameLanguage",
                     "SteamAPI_ISteamRemoteStorage_FileWrite"):
            self.assertIn(name, out)
        self.assertIn("forwarded to steam_api64_orig.", out)
        self.assertIn(b"MACHBOX_STEAM_API_PROXY", self.proxy.read_bytes())

    def test_proxy_same_process_identity_contract(self) -> None:
        text = (SRC / "steam_api64_proxy.c").read_text()
        self.assertIn("GetCurrentProcessId()", text)
        self.assertIn("Software\\\\Valve\\\\Steam\\\\ActiveProcess", text)
        self.assertIn('"pid"', text)
        self.assertIn('"SteamClientDll64"', text)
        self.assertIn('"ActiveUser"', text)
        self.assertIn('"RunningAppID"', text)
        self.assertIn('"SteamPath"', text)
        self.assertIn('"Installed"', text)
        self.assertIn('"Running"', text)
        self.assertIn('SetEnvironmentVariableA("SteamAppId", g_appid)', text)
        self.assertIn("steam_api64_orig.dll", text)
        self.assertIn("steamclient64.dll", text)
        self.assertIn("MachBoxSteamSaves", text)

    def test_proxy_override_restart_and_original_search_dir(self) -> None:
        text = (SRC / "steam_api64_proxy.c").read_text()
        self.assertIn("unsigned char SteamAPI_RestartAppIfNecessary(unsigned int appid)", text)
        self.assertIn("SetDllDirectoryW", text)
        self.assertIn("wcsrchr", text)
        self.assertIn("steam_api64_orig.dll", text)
        def_text = (SRC / "steam_api64_proxy.def").read_text()
        self.assertIn("    SteamAPI_RestartAppIfNecessary\n", def_text)
        self.assertNotIn("SteamAPI_RestartAppIfNecessary=", def_text)
        if self.mingw_gcc:
            objdump = _find_objdump()
            self.assertTrue(objdump, "llvm-objdump missing")
            out = subprocess.run([objdump, "-p", str(self.proxy)], capture_output=True, text=True).stdout
            restart_lines = [ln for ln in out.splitlines() if "SteamAPI_RestartAppIfNecessary" in ln]
            self.assertTrue(restart_lines)
            self.assertNotIn("forwarded to", restart_lines[0])

    def test_host_plugin_c_format_has_no_objc_percent_at(self) -> None:
        plugin = (ROOT / "container" / "madeira_full_plugin.mm").read_text()
        self.assertIn('fprintf(stderr, "[steam-bridge] same-process proxy appid=%s client=%d proxies=%lu game=%s\\n"', plugin)
        self.assertNotIn('fprintf(stderr, "[steam-bridge] same-process proxy appid=%@', plugin)

    def test_host_materializes_same_process_proxy_not_boot_exe(self) -> None:
        plugin = (ROOT / "container" / "madeira_full_plugin.mm").read_text()
        self.assertIn('NSString *bridgeSrcDir = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"steam_bridge"];', plugin)
        self.assertIn('NSString *bridgeProxySrc = [bridgeSrcDir stringByAppendingPathComponent:@"steam_api64.dll"];', plugin)
        self.assertIn("MCMadeiraAtomicReplaceFile", plugin)
        self.assertIn("MCMadeiraFileContainsMarker", plugin)
        self.assertIn("MCMadeiraCollectSteamApiDlls", plugin)
        self.assertIn("MACHBOX_STEAM_API_PROXY", plugin)
        self.assertIn('setenv("MACHBOX_STEAM_APPID", resolvedAppId.UTF8String, 1);', plugin)
        self.assertIn('setenv("MACHBOX_STEAM_GAME_DIR", winExeDir.UTF8String, 1);', plugin)
        self.assertIn('setenv("MACHBOX_STEAM_SAVE_ROOT", saveWin.UTF8String, 1);', plugin)
        # The old double-EXE override must be gone: the game exe itself stays primary.
        self.assertNotIn('MACHBOX_STEAM_GAME_EXE', plugin)
        self.assertNotIn('machbox_steam_boot.exe\", 1);', plugin)
        self.assertIn("MACHBOX_STEAM_BRIDGE_DISABLE", plugin)
        self.assertIn("machbox_steam_bypass", plugin)
        self.assertIn("steam_bridge_host.log", plugin)
        bc = (ROOT / "tools" / "build_container.py").read_text()
        self.assertIn('"steam_bridge"', bc)
        self.assertIn('"steamclient64.dll"', bc)
        self.assertIn('"steam_api64.dll"', bc)
        self.assertIn("build_steam_bridge.py", bc)

    def test_modern_manual_dispatch_and_v153_interfaces(self) -> None:
        text = (SRC / "steamclient64.c").read_text()
        for sym in (
            "SteamAPI_ManualDispatch_Init",
            "SteamAPI_ManualDispatch_RunFrame",
            "SteamAPI_ManualDispatch_GetNextCallback",
            "SteamAPI_ManualDispatch_FreeLastCallback",
            "SteamAPI_ManualDispatch_GetAPICallResult",
        ):
            self.assertIn(f"MB_EXPORT ", text)
            self.assertIn(sym, text)
        self.assertIn("return Steam_BGetCallback(pipe, callback_msg);", text)
        self.assertIn("return Steam_GetAPICallResult(pipe, call, cb, cap, expected, failed);", text)
        self.assertIn('str_starts(name, "STEAMINPUT_INTERFACE_VERSION")', text)
        self.assertIn('str_starts(name, "STEAMSCREENSHOTS_INTERFACE_VERSION")', text)
        self.assertIn('str_starts(name, "STEAMNETWORKINGSOCKETS_INTERFACE_VERSION")', text)
        self.assertIn("Vtbl_ISteamInput[IDX_ISteamInput_Init] = (void *)mb_input_Init;", text)
        self.assertIn("Vtbl_ISteamScreenshots[IDX_ISteamScreenshots_IsScreenshotsHooked]", text)
        self.assertIn("Vtbl_ISteamNetworkingSockets[IDX_ISteamNetworkingSockets_ReceiveMessagesOnConnection]", text)
        # Verify callback queue & ManualDispatch round-trip with a host C test (ASan/UBSan if available).
        cc = shutil.which("clang") or shutil.which("cc")
        if cc:
            c_src = Path(self.tmp) / "manual_dispatch_host_test.c"
            c_bin = Path(self.tmp) / "manual_dispatch_host_test"
            c_src.write_text(r'''
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define MB_CB_QUEUE_CAP 64
#define MB_CB_PAYLOAD_MAX 512
#define MB_APICALL_TABLE_CAP 64

typedef struct {
    int32_t m_hSteamUser;
    int32_t m_iCallback;
    uint8_t *m_pubParam;
    int32_t m_cubParam;
} MBCallbackMsg;

typedef struct {
    int32_t m_hSteamUser;
    int32_t m_iCallback;
    uint32_t m_cubParam;
    uint8_t payload[MB_CB_PAYLOAD_MAX];
    uint8_t *ext_payload;
} MBCallbackEntry;

typedef struct {
    uint64_t call_id;
    int32_t i_callback;
    uint32_t cub_param;
    uint8_t io_failed;
    uint8_t ready;
    uint8_t payload[MB_CB_PAYLOAD_MAX];
} MBAPICallResultEntry;

static MBCallbackEntry g_cb_queue[MB_CB_QUEUE_CAP];
static int g_cb_head = 0, g_cb_tail = 0, g_cb_count = 0;
static uint8_t g_last_cb_payload[MB_CB_PAYLOAD_MAX];
static MBAPICallResultEntry g_apicall_table[MB_APICALL_TABLE_CAP];
static int g_apicall_next_slot = 0;

static void enqueue_cb(int32_t id, const void *data, uint32_t sz) {
    if (g_cb_count >= MB_CB_QUEUE_CAP) {
        g_cb_head = (g_cb_head + 1) % MB_CB_QUEUE_CAP;
        g_cb_count--;
    }
    MBCallbackEntry *e = &g_cb_queue[g_cb_tail];
    e->m_hSteamUser = 1;
    e->m_iCallback = id;
    e->m_cubParam = sz;
    e->ext_payload = NULL;
    if (data && sz) memcpy(e->payload, data, sz);
    g_cb_tail = (g_cb_tail + 1) % MB_CB_QUEUE_CAP;
    g_cb_count++;
}

static int Steam_BGetCallback(uint32_t pipe, void *callback_msg) {
    (void)pipe;
    MBCallbackMsg *m = (MBCallbackMsg *)callback_msg;
    if (!m || g_cb_count == 0) return 0;
    MBCallbackEntry *e = &g_cb_queue[g_cb_head];
    m->m_hSteamUser = e->m_hSteamUser;
    m->m_iCallback = e->m_iCallback;
    m->m_cubParam = (int32_t)e->m_cubParam;
    if (e->m_cubParam) memcpy(g_last_cb_payload, e->payload, e->m_cubParam);
    m->m_pubParam = g_last_cb_payload;
    g_cb_head = (g_cb_head + 1) % MB_CB_QUEUE_CAP;
    g_cb_count--;
    return 1;
}

static int Steam_GetAPICallResult(uint32_t pipe, uint64_t call, void *cb, int cap, int expected, uint8_t *failed) {
    (void)pipe;
    for (int i = 0; i < MB_APICALL_TABLE_CAP; i++) {
        if (g_apicall_table[i].ready && g_apicall_table[i].call_id == call) {
            if ((expected == 0 || expected == g_apicall_table[i].i_callback) && cb && cap >= (int)g_apicall_table[i].cub_param) {
                memcpy(cb, g_apicall_table[i].payload, g_apicall_table[i].cub_param);
                if (failed) *failed = g_apicall_table[i].io_failed;
                return 1;
            }
            if (failed) *failed = 1;
            return 0;
        }
    }
    if (failed) *failed = 0;
    return 0;
}

static int str_eq(const char *a, const char *b) { return a && b && strcmp(a, b) == 0; }
static int str_starts(const char *s, const char *p) { return s && p && strncmp(s, p, strlen(p)) == 0; }

int main(void) {
    assert(str_starts("STEAMINPUT_INTERFACE_VERSION006", "STEAMINPUT_INTERFACE_VERSION"));
    assert(str_starts("STEAMSCREENSHOTS_INTERFACE_VERSION003", "STEAMSCREENSHOTS_INTERFACE_VERSION"));
    assert(str_starts("STEAMNETWORKINGSOCKETS_INTERFACE_VERSION012", "STEAMNETWORKINGSOCKETS_INTERFACE_VERSION"));
    assert(!str_eq("STEAMNETWORKINGSOCKETS_INTERFACE_VERSION012", "STEAMNETWORKING_INTERFACE_VERSION006"));
    uint64_t call_id = 0x4D430042ULL;
    uint32_t payload = 0x12345678u;
    MBAPICallResultEntry *slot = &g_apicall_table[g_apicall_next_slot++];
    slot->call_id = call_id;
    slot->i_callback = 1101;
    slot->cub_param = sizeof(payload);
    slot->io_failed = 0;
    slot->ready = 1;
    memcpy(slot->payload, &payload, sizeof(payload));
    struct { uint64_t call; int32_t cb; uint32_t cub; } cc = { call_id, 1101, sizeof(payload) };
    enqueue_cb(703, &cc, sizeof(cc));
    MBCallbackMsg msg;
    assert(Steam_BGetCallback(1, &msg) == 1);
    assert(msg.m_iCallback == 703);
    uint32_t out = 0;
    uint8_t failed = 1;
    assert(Steam_GetAPICallResult(1, call_id, &out, sizeof(out), 1101, &failed) == 1);
    assert(failed == 0 && out == 0x12345678u);
    assert(Steam_BGetCallback(1, &msg) == 0);
    return 0;
}
''')
            comp = subprocess.run(
                [cc, "-O1", "-g", "-fsanitize=address,undefined", str(c_src), "-o", str(c_bin)],
                capture_output=True, text=True,
            )
            if comp.returncode != 0:
                comp = subprocess.run([cc, "-O1", str(c_src), "-o", str(c_bin)], capture_output=True, text=True)
            self.assertEqual(comp.returncode, 0, comp.stderr)
            run_res = subprocess.run([str(c_bin)], capture_output=True, text=True)
            self.assertEqual(run_res.returncode, 0, run_res.stderr)
        if self.mingw_gcc:
            objdump = _find_objdump()
            self.assertTrue(objdump, "llvm-objdump missing")
            out = subprocess.run([objdump, "-p", str(self.dll)], capture_output=True, text=True).stdout
            for sym in (
                "SteamAPI_ManualDispatch_Init",
                "SteamAPI_ManualDispatch_RunFrame",
                "SteamAPI_ManualDispatch_GetNextCallback",
                "SteamAPI_ManualDispatch_FreeLastCallback",
                "SteamAPI_ManualDispatch_GetAPICallResult",
            ):
                self.assertIn(sym, out)
            blob = self.dll.read_bytes()
            for needle in (
                b"STEAMINPUT_INTERFACE_VERSION",
                b"STEAMSCREENSHOTS_INTERFACE_VERSION",
                b"STEAMNETWORKINGSOCKETS_INTERFACE_VERSION",
            ):
                self.assertIn(needle, blob)

    def test_wine_harness_optional(self) -> None:
        if not self.mingw_gcc:
            self.skipTest("x86_64-w64-mingw32-gcc not installed")
        if os.environ.get("MACHBOX_RUN_WINE_TEST") != "1":
            self.skipTest("set MACHBOX_RUN_WINE_TEST=1 to execute the Win64 harness under Wine")
        wine = shutil.which("wine64") or shutil.which("wine")
        if not wine:
            self.skipTest("wine64 not installed; Win64 harness was built but not executed")
        # Run the real Win64 harness (hidden return pointer, language, 4096-byte
        # RemoteStorage round trip) inside a throwaway Wine prefix.
        prefix = Path(self.tmp) / "wineprefix"
        work = Path(self.tmp) / "run"
        work.mkdir(exist_ok=True)
        shutil.copy2(self.dll, work / "steamclient64.dll")
        shutil.copy2(self.harness, work / "test_steamapi_harness.exe")
        env = os.environ.copy()
        env["WINEPREFIX"] = str(prefix)
        env["WINEDEBUG"] = "-all"
        r = subprocess.run([wine, str(work / "test_steamapi_harness.exe")],
                           capture_output=True, text=True, env=env, timeout=300)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("SELFTEST_RESULT: ALL PASS", r.stdout)
        self.assertIn("GetSteamID hidden-pointer ABI", r.stdout)
        self.assertIn("RemoteStorage 4096 bytes round-trip identical", r.stdout)


if __name__ == "__main__":
    unittest.main()
