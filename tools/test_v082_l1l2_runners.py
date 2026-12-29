#!/usr/bin/env python3
"""MachBox v0.8.2 Track B unit & contract tests for L1/L2 standalone iOS ARM64 runners.

Verifies:
  1. All expected dylibs exist for both iPad (KJQFM9Q4R2) and iPhone (HKB7798C37) builds.
  2. arm64 slice, iOS platform, and zero host hardcoded paths in otool -L.
  3. codesign --verify --strict, matching TeamIdentifier, zero restricted entitlements.
  4. Godot custom static lib (4.6.3-custom-pck) & runner dylib allow --main-pack path overrides.
  5. mono_bcl completeness (>= 168 .dll assemblies + core BCL assemblies).
  6. Source contracts for Love2D safe-area passthrough and FNA zero-JIT MonoVM runner.
"""
import os
import subprocess
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
IPAD_DIR = os.path.join(ROOT, "build", "runners_ios_ipad")
IPHONE_DIR = os.path.join(ROOT, "build", "runners_ios_iphone")
GODOT_CUSTOM_LIB = os.path.expanduser(
    "~/.maccontainer/runners/godot_ios_prebuilt/4.6.3-custom-pck/libgodot.ios.template_release.arm64.a"
)

LOVE_DYLIBS = ("libMachBoxLoveRunner.dylib", "libSDL3.dylib")
GODOT_DYLIBS = ("libMachBoxGodotRunner.dylib",)
FNA_DYLIBS = (
    "libMachBoxFnaRunner.dylib",
    "libSDL3.dylib",
    "libFNA3D.dylib",
    "libFAudio.dylib",
    "libmonosgen-2.0.dylib",
    "libSystem.Private.CoreLib.aot.dylib",
    "libSystem.Native.dylib",
    "libSystem.Globalization.Native.dylib",
    "libSystem.IO.Compression.Native.dylib",
    "libSystem.Net.Security.Native.dylib",
    "libSystem.Security.Cryptography.Native.Apple.dylib",
)
ALL_DYLIBS = tuple(sorted(set(LOVE_DYLIBS + GODOT_DYLIBS + FNA_DYLIBS)))
REQUIRED_BCL = (
    "System.Private.CoreLib.dll",
    "mscorlib.dll",
    "System.Runtime.dll",
    "netstandard.dll",
)
FORBIDDEN_DEPS = ("/Users/", "/Volumes/", "/opt/homebrew/", "@rpath/SDL3.framework")
PATH_OVERRIDE_BLOCK = b"without support for path overrides"


def _run(cmd, check=True):
    r = subprocess.run(cmd, capture_output=True, text=True)
    if check and r.returncode != 0:
        raise AssertionError(f"Command failed ({r.returncode}): {cmd}\n{r.stdout}\n{r.stderr}")
    return r


def _file_contains_bytes(path, needle):
    chunk_size = 8 * 1024 * 1024
    overlap = len(needle)
    prev = b""
    with open(path, "rb") as f:
        while True:
            buf = f.read(chunk_size)
            if not buf:
                return False
            if needle in (prev + buf):
                return True
            prev = buf[-overlap:]


class TestV082L1L2Runners(unittest.TestCase):
    def _verify_team_bundle(self, directory, expected_team):
        self.assertTrue(os.path.isdir(directory), f"Missing runner dir: {directory}")
        for name in ALL_DYLIBS:
            path = os.path.join(directory, name)
            with self.subTest(team=expected_team, dylib=name):
                self.assertTrue(os.path.isfile(path), f"Missing {path}")
                lipo = _run(["lipo", "-info", path]).stdout
                self.assertIn("arm64", lipo)
                vtool = _run(["vtool", "-show-build", path]).stdout
                self.assertTrue("platform IOS" in vtool or "IOS" in vtool or "LC_VERSION_MIN_IPHONEOS" in vtool)
                otool_l = _run(["otool", "-L", path]).stdout
                deps = "\n".join(otool_l.splitlines()[1:])
                for bad in FORBIDDEN_DEPS:
                    self.assertNotIn(bad, deps, f"{path} leaks forbidden dep {bad}:\n{deps}")
                _run(["codesign", "--verify", "--strict", "--verbose=2", path])
                dv = _run(["codesign", "-dv", path]).stderr
                self.assertIn(f"TeamIdentifier={expected_team}", dv, f"{path}: wrong team\n{dv}")
                ents = _run(["codesign", "-d", "--entitlements", "-", path], check=False).stdout
                self.assertNotIn("get-task-allow", ents)
                self.assertNotIn("dynamic-codesigning", ents)

    @unittest.skipUnless(os.path.isdir(IPAD_DIR), "local prebuilt iPad runners not present (clean clone / CI)")
    def test_01_ipad_runner_bundle_signed_and_clean(self):
        self.assertEqual(len(FNA_DYLIBS), 11)
        self._verify_team_bundle(IPAD_DIR, "KJQFM9Q4R2")

    @unittest.skipUnless(os.path.isdir(IPHONE_DIR), "local prebuilt iPhone runners not present (clean clone / CI)")
    def test_02_iphone_runner_bundle_signed_and_clean(self):
        self._verify_team_bundle(IPHONE_DIR, "HKB7798C37")

    @unittest.skipUnless(
        os.path.isfile(GODOT_CUSTOM_LIB) and os.path.isdir(IPAD_DIR) and os.path.isdir(IPHONE_DIR),
        "local prebuilt Godot/runner artifacts not present (clean clone / CI)",
    )
    def test_03_godot_path_overrides_enabled(self):
        self.assertTrue(os.path.isfile(GODOT_CUSTOM_LIB), f"Missing custom Godot static lib: {GODOT_CUSTOM_LIB}")
        self.assertFalse(
            _file_contains_bytes(GODOT_CUSTOM_LIB, PATH_OVERRIDE_BLOCK),
            "Custom Godot static lib still contains 'without support for path overrides'",
        )
        for d in (IPAD_DIR, IPHONE_DIR):
            gd = os.path.join(d, "libMachBoxGodotRunner.dylib")
            self.assertTrue(os.path.isfile(gd), f"Missing {gd}")
            self.assertFalse(
                _file_contains_bytes(gd, PATH_OVERRIDE_BLOCK),
                f"{gd} still contains 'without support for path overrides'",
            )

    @unittest.skipUnless(
        os.path.isdir(IPAD_DIR) and os.path.isdir(IPHONE_DIR),
        "local prebuilt runners not present (clean clone / CI)",
    )
    def test_04_mono_bcl_integrity(self):
        for label, d in (("ipad", IPAD_DIR), ("iphone", IPHONE_DIR)):
            bcl = os.path.join(d, "mono_bcl")
            self.assertTrue(os.path.isdir(bcl), f"Missing mono_bcl dir for {label}: {bcl}")
            dlls = [fn for fn in os.listdir(bcl) if fn.endswith(".dll")]
            self.assertGreaterEqual(len(dlls), 168, f"{label} mono_bcl has only {len(dlls)} dlls")
            for req in REQUIRED_BCL:
                self.assertIn(req, dlls, f"{label} mono_bcl missing {req}")

    def test_05_love_safe_area_source_contract(self):
        with open(os.path.join(ROOT, "tools", "runners_src", "love_runner_ios.mm"), encoding="utf-8") as f:
            src = f.read()
        for tok in (
            "safeAreaInsets",
            "MACHBOX_SAFE_AREA_INSETS",
            "MACHBOX_SAFE_AREA_TOP",
            "MACHBOX_SAFE_AREA_LEFT",
            "MACHBOX_SAFE_AREA_BOTTOM",
            "MACHBOX_SAFE_AREA_RIGHT",
            "__machbox_uikit_safe_area",
            "getSafeArea",
        ):
            self.assertIn(tok, src, f"love_runner_ios.mm missing safe-area contract token: {tok}")

    def test_06_fna_and_godot_source_contracts(self):
        with open(os.path.join(ROOT, "tools", "runners_src", "fna_runner_ios.mm"), encoding="utf-8") as f:
            fna = f.read()
        for tok in (
            "MC_MONO_AOT_MODE_INTERP",
            "MC_MONO_AOT_MODE_INTERP_ONLY",
            "PINVOKE_OVERRIDE",
            "libSystem.Private.CoreLib.aot.dylib",
            "mono_aot_register_module",
            "UIWindowDidBecomeVisibleNotification",
            "bclDir",
            "CAMetalLayer",
            "drawableSize",
            "contentsScale",
            "SDL_CreateWindow",
            "SDL_GetWindows",
            "SDL_SetWindowFullscreen",
            "SDL_SetWindowSize",
            "SDL_SyncWindow",
            "SDL_PushEvent",
            "MC_SDL_EVENT_WINDOW_RESIZED",
            "SDL_SetHintWithPriority",
        ):
            self.assertIn(tok, fna, f"fna_runner_ios.mm missing token: {tok}")
        self.assertNotIn("dllIns(", fna, "fna_runner_ios.mm must not call stubbed mono_dllmap_insert()")

        with open(os.path.join(ROOT, "scripts", "run_iphone_v081_catchup.sh"), encoding="utf-8") as f:
            catchup = f.read()
        for tok in ("WITH_GODOT=1", "--without-godot", "--engines love,godot,fna", "79.65 MiB custom Godot"):
            self.assertIn(tok, catchup, f"run_iphone_v081_catchup.sh missing token: {tok}")

        with open(os.path.join(ROOT, "tools", "runners_src", "godot_runner_ios.mm"), encoding="utf-8") as f:
            gd = f.read()
        for tok in ("--main-pack", "mc_godot_ensure_delegate_window_selector", "--log-file"):
            self.assertIn(tok, gd, f"godot_runner_ios.mm missing token: {tok}")

        with open(os.path.join(ROOT, "tools", "build_l1_l2_runners.py"), encoding="utf-8") as f:
            bld = f.read()
        self.assertIn("4.6.3-custom-pck", bld)
        self.assertIn("without support for path overrides", bld)
        self.assertIn("libSDL3.dylib", bld)


    @unittest.skipUnless(
        os.path.isdir(IPAD_DIR) and os.path.isdir(IPHONE_DIR),
        "local prebuilt runners not present (clean clone / CI)",
    )
    def test_07_steam_shim_and_web_runner_signed_and_exports(self):
        expected = (
            (
                os.path.join("SteamShim", "libMachBoxSteamShim.dylib"),
                ("_luaopen_luasteam", "_SteamAPI_Init", "_SteamAPI_InitFlat"),
            ),
            (
                os.path.join("Web", "libMachBoxWebRunner.dylib"),
                ("_machbox_web_runner_launch",),
            ),
        )
        for team, directory in (("KJQFM9Q4R2", IPAD_DIR), ("HKB7798C37", IPHONE_DIR)):
            for rel, required_syms in expected:
                path = os.path.join(directory, rel)
                with self.subTest(team=team, dylib=rel):
                    self.assertTrue(os.path.isfile(path), f"Missing {path}")
                    lipo = _run(["lipo", "-info", path]).stdout
                    self.assertIn("arm64", lipo)
                    otool_l = _run(["otool", "-L", path]).stdout
                    deps = "\n".join(otool_l.splitlines()[1:])
                    for bad in FORBIDDEN_DEPS:
                        self.assertNotIn(bad, deps, f"{path} leaks forbidden dep {bad}:\n{deps}")
                    _run(["codesign", "--verify", "--strict", "--verbose=2", path])
                    dv = _run(["codesign", "-dv", path]).stderr
                    self.assertIn(f"TeamIdentifier={team}", dv, f"{path}: wrong team\n{dv}")
                    nm_out = _run(["nm", "-gU", path]).stdout
                    for sym in required_syms:
                        self.assertIn(sym, nm_out, f"{path} missing exported symbol {sym}")

    def test_08_owned_steam_library_scanner(self):
        lib_json = "/tmp/steam_owned_library_76561199786386235.json"
        if not os.path.isfile(lib_json):
            self.skipTest(f"Staged Steam library JSON not present: {lib_json}")
        import json
        import tempfile
        scanner = os.path.join(ROOT, "tools", "scan_owned_steam_library_compat.py")
        self.assertTrue(os.path.isfile(scanner))
        with tempfile.TemporaryDirectory() as td:
            out_json = os.path.join(td, "scan.json")
            out_md = os.path.join(td, "scan.md")
            _run(["python3", scanner, "--library-json", lib_json, "--out-json", out_json, "--out-md", out_md])
            with open(out_json, encoding="utf-8") as f:
                data = json.load(f)
            self.assertEqual(data["inspection_mode"], "offline_metadata_only")
            self.assertGreaterEqual(data["total"], 90)
            self.assertGreaterEqual(data["tier_counts"].get("L1", 0), 3)
            self.assertGreaterEqual(data["tier_counts"].get("L2", 0), 2)
            with open(out_md, encoding="utf-8") as f:
                md = f.read()
            self.assertIn("Balatro", md)
            self.assertIn("Dome Keeper", md)
            self.assertIn("Stardew Valley", md)
            self.assertIn("Terraria", md)

    def test_09_web_and_love_polish_contracts(self):
        with open(os.path.join(ROOT, "tools", "runners_src", "web_runner_ios.mm"), encoding="utf-8") as f:
            web = f.read()
        for tok in (
            "[WKWebsiteDataStore nonPersistentDataStore]",
            "WKUserScriptInjectionTimeAtDocumentStart",
            "window.localStorage.setItem",
            "sp.setItem",
            "sp.removeItem",
            "sp.clear",
            "machboxStorage",
            "exitBtn.topAnchor constraintEqualToAnchor:safe.topAnchor constant:10",
            "exitBtn.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:10",
            "padBtn.leadingAnchor constraintEqualToAnchor:exitBtn.trailingAnchor constant:8",
            "padBtn.centerYAnchor constraintEqualToAnchor:exitBtn.centerYAnchor",
            "window.__mbFlushStorage",
            "evaluateJavaScript:flushJS",
            "250 * NSEC_PER_MSEC",
            "dispatch_after",
            "__block BOOL finished = NO;",
            "persistStorageDictionary:",
            "MCL1RunnerDidFinishNotification",
        ):
            self.assertIn(tok, web, f"web_runner_ios.mm missing polish contract token: {tok}")
        self.assertNotIn(
            "[exitBtn.trailingAnchor",
            web,
            "web_runner_ios.mm must not pin exitBtn to trailingAnchor (top-right reserved for HUD)",
        )
        self.assertNotIn(
            "exitBtn.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor",
            web,
        )

        # Ensure synchronous flush happens before removing script message handler and stopLoading
        flush_idx = web.index("evaluateJavaScript:flushJS")
        rm_idx = web.index('removeScriptMessageHandlerForName:@"machboxStorage"')
        stop_idx = web.index("[wv stopLoading]")
        cleanup_idx = web.index("void (^finishCleanup)(void)")
        self.assertLess(cleanup_idx, rm_idx)
        self.assertLess(rm_idx, stop_idx)
        self.assertLess(stop_idx, flush_idx)  # handler/stop live inside finishCleanup, invoked after flush or timeout

        with open(os.path.join(ROOT, "tools", "runners_src", "love_runner_ios.mm"), encoding="utf-8") as f:
            love = f.read()
        for tok in (
            "mc_love_finish_session",
            "mc_love_restore_host_window",
            "love.audio.stop",
            "love.graphics.setCanvas",
            "love.window.close",
            "love.event.clear",
            "SDL_PumpEvents()",
            "love::Module::M_FONT",
            "love::Module::M_AUDIO",
            "love::Module::M_FILESYSTEM",
            "keepFont->retain();",
            "keepFont->release();",
            "lua_close(L);",
            "hw.hidden = NO;",
            "[hw makeKeyAndVisible];",
            "lua_xmove(L, bootCo, 1);",
            "love::luax_resume(bootCo, 0, &nres)",
            "MCL1RunnerDidFinishNotification",
        ):
            self.assertIn(tok, love, f"love_runner_ios.mm missing teardown contract token: {tok}")
        self.assertLess(love.index("love.audio.stop"), love.index("lua_close(L);"))
        self.assertLess(love.index("love.window.close"), love.index("lua_close(L);"))
        self.assertLess(love.index("SDL_PumpEvents()"), love.index("lua_close(L);"))
        self.assertLess(love.index("lua_close(L);"), love.index("mc_love_restore_host_window();"))


if __name__ == "__main__":
    unittest.main()
