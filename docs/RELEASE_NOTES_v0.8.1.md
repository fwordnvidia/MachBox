# MachBox v0.8.1 Release Notes

- **Release Version**: `v0.8.1`
- **Release Date**: 2026-12-29
- **Branch**: `main` (merged from `feat/v081-x86-fi-pacer`, all polish tracks verified)

> MachBox `v0.8.1` expands zero-JIT commercial indie game support (Steam/GOG glue shims + `WKWebView` RPG Maker MV/MZ runner), fixes Love2D exit `SIGSEGV` and WebRunner HUD/sandbox issues, eliminates Wine `system.reg` audio-name recursion, cuts x86 `2×FI` optical-flow GPU load via FP16 threadgroup FastFlow + universal DXMT disk `MTLBinaryArchive`, unlocks explicit `1280×720 → 1920×1080` (with `2×FI`) on 8 GB `>=4P`-core iPad Pro M2, and hardens wireless auto-resign tooling.

---

## Highlights

### 1. L1/L2 Commercial Indie Zero-JIT Expansion (`CS_DEBUGGED=0`)
- **Steam/GOG glue DLL allowlist & `libMachBoxSteamShim.dylib`**: unblocks commercial Love2D, FNA, and MonoGame structures carrying `steam_api*.dll` / `CSteamworks.dll` / `luasteam.dll` / `galaxy*.dll`, pre-registering `package.preload["luasteam"]` in Love2D and routing `CSteamworks` P/Invoke in FNA (`CS_DEBUGGED=0`).
- **WKWebView RPG Maker MV/MZ & NW.js Runner (`libMachBoxWebRunner.dylib`)**:
  - Custom CORS-free `machbox-game://` scheme handler + HTML5 Gamepad bridge + `Saves/web_storage.json` mirroring.
  - **Polish fixes**: `Exit` and `Pad` placed side-by-side in the top-left safe area (zero overlap with right-side `-- FPS · ARM` HUD pill), `WKWebsiteDataStore.nonPersistentDataStore` (**0** `sandbox_extension_issue_file` warnings), and synchronous `window.__mbFlushStorage` exit flush with `250 ms` fallback timeout.
  - Verified on iPhone Air (`CS_DEBUGGED=0`) at **60 FPS** with verified `web_storage.json` persistence.
- **Love2D 12 Exit `SIGSEGV` Fix**:
  - Root-caused via device `.ips` trace to `FT_Done_FreeType` running before `HarfbuzzShaper::~HarfbuzzShaper` → `FT_Done_Face(0x78)` during `lua_close(L)`.
  - Fixed by retaining `love::Module::M_FONT`, `M_AUDIO`, and `M_FILESYSTEM` across `lua_close(L)`, fixing `bootCo` coroutine resumption, and restoring the host window cleanly.
  - Verified on iPhone Air (`CS_DEBUGGED=0`): `Lua runtime exited cleanly` → `[BOOT_L1L2] runner finished cleanly, triggering Steam Cloud auto-PUSH`, **0 `signal 11` / 0 new `.ips`**.

### 2. x86 Compatibility, SteamSDK v1.53+ & Wine `mmdevapi` Fix
- **`steamclient64.dll` modernization**: implemented `SteamAPI_ManualDispatch_*` and safe vtable stubs for `ISteamInput`, `ISteamScreenshots`, and `ISteamNetworkingSockets`.
- **5 new x86 engine family profiles & `[x86-preflight]`**: keeps `MADEIRA_FRAMEGEN="0"` default intact and performs non-blocking PE runtime diagnostics/idempotent symlinking.
- **Wine `system.reg` audio-name recursion eliminated**: patched `wine/dlls/mmdevapi/devenum.c` (`patches/madeira_mmdevapi_idempotent_name.patch`), rebuilt ARM64EC `mmdevapi.dll` (`786,432 B`), and added a strictly scoped pre-launch `system.reg` cleaner in `container/madeira_full_plugin.mm` (never touches `MachineGuid`, `ProductId`, or tokens).
  - Verified across 2 consecutive *Persona 5 Royal* (`1687950`) boots on iPhone Air: `3,731,269 B (nested=4, max_len=813)` → `3,729,179 B (nested=0, max_len=65)` → **`3,729,179 B` (`+0 B` delta)**.

### 3. GPU Optical-Flow Offload, Universal DXMT PSO Archive & TSan Stability
- **FP16 Two-Stage FastFlow (`MADEIRA_FRAMEGEN_FASTFLOW=1`)**: threadgroup shared-memory coarse-to-fine search in `winemetal_unix.c`; host Apple GPU speedup `19.55×` (moving) / `91.86×` (static), real-device *P5R* steady `GPU busy` **`30.76 ms (92.5%)` → `26.75 ms (80.4%)` (`-4.01 ms`, FI drops `2 → 0`)**.
- **Universal DXMT Disk `MTLBinaryArchive` (`DXMT_METAL_BINARY_ARCHIVE=1`)**: atomic background serialization with corrupt-file self-healing and warm PSO hits across restarts.
- **DXMT Rolling Readback TSan Deflake**: replaced busy-spin with `q_cv` + `retired_seq` deterministic 1-frame-behind retirement barrier while retaining real multithreaded race detection (**30/30** 16-way stress + **10/10** Stage 3 direct pass, 0 races).

### 4. *Bloodborne* Cross-Frame Dedup & iPad Pro M2 (8 GB) Explicit `720p`
- **Cross-frame `PageChurnEntry` self-heal (`BB_STREAM_DEDUP_CROSSFRAME_HEAL=1`)**: prevents same-frame VS+PS dual binds from falsely kicking drifting-heap page buckets out of bypass; replay `dyn_skip` rises from `0.0%` → **`95.92%`** (`static_hit=99.9987%`, `stale_epoch_hits=0`).
- **Explicit `1280×720 → 1920×1080` Unlock on 8 GB `>=4P`-Core iPad Pro M2**: `BBMachBoxExplicit720pEligible` grants explicit `high_1080`/`custom` `720p` when `phys >= 7500 MiB && perf_cores >= 4 && avail >= 3276 MiB` (with `[BB_MEM_GUARD]` clamping when live memory drops lower); `Auto` default stays conservatively at `540p`.
  - Real iPad Pro 11" M2 Central Yharnam 3D (`avail_mem=8157 MiB`, `Texture helper: enabled=1 (p_cores=4)`):
    - **`FI=0`**: true `1280×720 → 1920×1080`, steady **`30.0 FPS · AOT`**, zero black textures.
    - **`2×FI`**: `[BB_METALFX_FI] 1280x720 -> 1920x1080 fmt=70 (clean_composite)`, **`37.7 → 43.0 FPS · 2×FI`**, zero OOM.

### 5. Auto-Resign Hardening
- Hardened `tools/make_profile.sh` with `EXIT`/`INT`/`TERM`/`HUP` idempotent restore traps and atomic `manifest.json` writes.
- Upgraded `tools/machbox_auto_resign.py --target` to accept repeated, space-separated, and comma-separated target lists; added opt-in `--allow-cached-profile-on-reauth` (default `False`).

---

## Verification Summary (`v0.8.1`)
- `python3 tools/machbox_doctor.py`: **`OK=24 WARN=0 FAIL=0`** (0 forbidden hard links; 0 MIT-isolation leaks in `desktop/`)
- `cargo test --workspace`: **`222 passed; 0 failed`**
- `(cd desktop/src-tauri && cargo test)`: **`19 passed; 0 failed`**
- `python3 -W default -m unittest discover -s tools -p 'test_*.py'`: **`Ran 405 tests — OK (skipped=45), 0 warnings`**
- `test_dxmt_rolling_readback_tsan` (10× direct TSan): **`10/10 PASS` (0 races)**
- `bloodborne-runtime` 15 C++/ObjC++/C/TSan suites: **`15/15 PASS`** (16/16 runs)
- `machbox_usermode_bughunt.py --journeys journey_a` (iPhone Air): **`ok=True, total_bugs=0`**

## Compliance
- `MacContainer` binary contains **0** forbidden hard links to `libBloodborneEngine`, `librecomp`, or `libMadeiraEngine`.
- `desktop/` Tauri companion remains strictly **MIT-licensed** with **0** references to GPL / Madeira runtime paths.
- Only `origin` belonging to `fwordnvidia/*` is pushed; external upstream/companion repos (`bloodborne-native/*`, `zorrobyte/*`) are never pushed.
- No copyrighted game assets, Steam tokens, signing certificates, or provisioning profiles are committed or distributed.
