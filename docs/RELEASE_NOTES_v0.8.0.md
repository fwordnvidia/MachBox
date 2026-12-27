# MachBox v0.8.0 Release Notes

- **Release Version**: `v0.8.0`
- **Release Date**: 2026-12-27
- **Branch**: `main` (merged from `feat/v080-bb-perf`, all 4 tracks merged cleanly)

> MachBox `v0.8.0` advances the pure-static *Bloodborne* AOT pipeline, hardens PC x86 / Denuvo / DXMT async readback performance, brings persistent native Steam Cloud sync to the launcher and HUD, introduces the on-device L1/L2 zero-JIT runner pipeline, and aligns the full stack—including `Cargo.toml` package versions and MachBox Desktop offline inspection tools—to `0.8.0`.

---

## Five Core Pillars

### 1. *Bloodborne* Pure-Static AOT Stability & Visual Upgrade
- **16-segment `NoteReuse` texture barrier**: keeps `BB_FRAME_OVERLAP=0` and eliminates texture blackening across sustained Yharnam runs.
- **32K 8-way `StreamUploadDedupCache` V2 (`<4096, 8>`, 32,768 slots, ~2.25 MiB)**: decouples cooldown from `wrap_epoch` while preserving strict epoch checks in `Lookup`.
  - Unit benchmark (`test_stream_upload_dedup`): **`99.6570%`** static hit rate (vs `98.74%` for `<8192,4>`), `stale_epoch_hits=0`.
  - iPhone Air 96 s A/B: dedup hits rose **`+36%`** (`3,774–4,202` vs `2,935–3,617 hits/f`, `2,440–2,731 KiB/f`), and snapshot ring copies dropped **`-99.8%`** (`0.0–0.2` vs `103.1–110.1 copies/f`).
- **Zero-pass, zero-VRAM fused AMD CAS sharpening**: 5-tap halo-free Contrast Adaptive Sharpening embedded directly in `present_fragment` (`BB_CAS_SHARPEN=0..100`, default `45` below 1080p), exported via the 20th bridge symbol `bb_machbox_set_cas_sharpen`. Verified halo-free in `test_v080_cas_sharpen` (`off=0.3000 → 50%=0.3290 → 100%=0.3817`).
- **4 pure-leaf ARM64 NEON HLE hooks with real `librecomp.dylib` parity**: `0x22928a0` (`RendCam::testBox`), `0x1071750`, `0x1071770`, and `0x1071790` (`Gnm::DataFormat`), verified against `dlopen(librecomp.dylib)` (181,573 functions) + real `eboot_patched.elf` (86 MiB) with **`149,152 / 149,152 PASS`** full register-level CANARY parity (all 16 GPRs, all 16 256-bit `YMM`, `FLAGS`, sentinel `RIP`/`RSP+8`). Runtime logs confirm `[BB_HLE] armed 23/26 direct RcFn HLE hooks (skipped=3, mismatch=0)`.
- **`.mbsc` offline shader warmup bundles**: Rust FFI `machbox_shader_bundle_{pack_dir,verify_file,unpack_dir}_json` with UI export/import, startup prewarm, and automatic lossless upgrade when a bundled archive exceeds an existing smaller cache (`<80%`).
- **Orthogonal FPS cap & `2×FI` controls**: removed forced pairing (`自动配平`), confirmed persistent `fps_limit=60 + metalfx_fi=1` in `journey_a`.
- **`BB_GUEST_QOS_STEER=0` default**: fair ~40 °C matched-start A/B on iPhone Air (540p → 1080p, CAS=45, FI=0) showed `QoS=0` peaking **`3.5 °C` cooler** (`53.7 °C` vs `57.2 °C`) with tighter `all_lag p50` (`2.50–2.52 ms` vs `2.55–3.51 ms`) and similar sustained thermal FPS (`20.7–26.7` vs `21.9–26.8 FPS`). On iPad Pro M2 (4P+4E), `QoS=0` lowered `all_lag p50` **2.5×** (`1.01–1.02 ms` vs `2.50–3.14 ms`) and booted faster. `BB_GUEST_QOS_STEER=1` remains available as an opt-in override.
- **Honest device telemetry summary**:
  - **iPhone Air (default `360p→1080p, CAS=45, FI=0`)**: nominal `28.2–30.0 FPS`, thermal fair steady state `24.7–28.0 FPS`, `loaded=1 (301)`, `nonfinite=0`. With `540p + 2×FI`, nominal locks `29.9 → 59.28 FPS` (`fi_enc=1,318 / fi_byp=2`), throttling to `15.7–21.5` native (`31.3–43.0` presented) under passive thermals.
  - **iPad Pro 11" M2 (`CUSA03023`, Central Yharnam 3D, `max_draws=1,219–1,267`)**: `540p` steady `30.0 FPS` (`28.0–29.9` warm with `QOS=0`); `720p + 2×FI` nominal `30.0 → 59.58 FPS` (warm `19.8–23.8 → 39.4–47.7 FPS`, `fi_enc=1,101 / fi_byp=8`), `loaded=1 (352–353)`, `0` black textures.
  - **Track C real-device A/B telemetry (`iPhone Air A19 Pro 2P+4E`, 96 s Central Yharnam `540p→1080p, CAS=45, FI=0, QoS=0, pure_static`)**:
    - Isolated matched-start A/B showed `BB_PARALLEL_TEX_HELPER=1` contending on 2P-core SoCs (spin-wait spikes under thermal throttling; at `37.2 / 37.3 °C`, `0/1` beat `1/1` by `+2.93 FPS` and `-7.49 ms` / `-46.5%` `gpu_encode_cpu_ms`). `BindHelper::ResolveWorkerCount()` now defaults ON only when `p_cores >= 4 && total_cores >= 4` (auto-OFF on 2P+4E iPhone, auto-ON on 4P+4E M-series iPad/Mac; explicit override preserved).
    - `BB_STREAM_DEDUP_HEAP_BYPASS=1` (default ON) skipped **`24.9–52.2`** drifting-heap XXH3/frame with zero hit-rate loss (`~7,359 hits/frame` peak).
    - **Final tuned defaults vs `000f263` baseline** (`39.0→53.5 °C` vs `40.3→53.7 °C`, both `nominal`): steady **`23.59–30.04 FPS` (avg `27.79`)** vs `20.71–26.72` (avg `24.06`, **`+3.73 FPS / +15.5%`**); `gpu_encode_cpu_ms` **`7.59–16.74` (avg `11.63 ms`)** vs `12.17–20.79` (avg `16.52 ms`, **`-4.89 ms / -29.6%`**); `all_lag p95` avg **`47.98 ms`** vs `58.48 ms` (**`-10.50 ms / -18.0%`**); peak die **`53.5 °C`** (**`-0.2 °C`**), `0` black textures, `0` flicker, `nonfinite=0`.

### 2. PC x86 / Denuvo / DXMT Async Readback Upgrade
- **Double-buffered fixed-allocation `4 MiB` async shadow readback (`patches/madeira_dxmt_async_readback.patch`)**: replaces unsafe resizable vectors with two fixed `std::unique_ptr<uint8_t[]>` slots (`shadow_slots_[2]`, `0` `vector::resize()` calls). Defaults to `DXMT_ASYNC_READBACK_OPT=1`, `kMaxAsyncReadbackBytes=4 MiB`, `kMaxAsyncReadbackSeqLag=16` (overridable via `DXMT_ASYNC_READBACK_MAX_BYTES` / `DXMT_ASYNC_READBACK_MAX_SEQ_LAG`).
- **Real-device *Persona 5 Royal* (`1687950`) `[gpu-perf]` A/B on iPhone Air**:
  - `readback Map waits` count: `1.00/frame` → **`0.50/frame` (`-50.0%`)**
  - `readback Map waits` time: `32.7 ms/frame` → **`18.5–18.9 ms/frame` (`-42.8%`)**
  - Avoided sync stalls: `0.00/frame` → **`3.00/frame`**
  - `GPU busy`: `13.0 ms/frame (39%)` → **`9.9–10.5 ms/frame (30–31%)`** at steady **`30.0 FPS`**, `0` flicker/ghosting.
- **Wine ARM64 hardware debug & AVX verification**: `Dr0..Dr7` shadow registers (`g_mb_shadow_dr`) and real 256-bit AVX `vaddps ymm0, ymm0, [rbx]` passed **`6/6`** on iPhone Air via `denuvo_compat_probe.exe` (`dr_all_match=1`, `has_avx=1`, `xcr0=0x7`, `avx_vaddps_ok=1`, `smc_ok=1`, `page_guard_ok=1`, anti-debug `10/10`).

### 3. Native Steam Cloud Saves & Runtime Lifecycle Hardening
- **Persistent status UI & `6.5s` in-flight coalescing dedup**: added launcher cloud status bar (`launcher_steam_cloud_status_bar`) with `6.5s` in-flight inspect coalescing deduplication (eliminating redundant concurrent Valve CM round-trips), cloud manifest modal (per-file SHA-1, size, and mapped Wine Prefix path), and `MCUnifiedHUD` session sync bar.
- **Multi-user Wine profile auto-detection (`crates/machbox-core/src/steam/cloud.rs`)**: detects real game data across `mythic` / `mobile` / `steamuser` with unified scan and resolve paths.
- **Live Valve bidirectional verification (iPhone Air, *P5R* `1687950`)**: `valve_cm` + `pics_live` live `Change #1` bidirectional verification confirmed end-to-end sync of `SYSTEM.DAT` (`560 B`, SHA-1 `cffdd118ce8a736e144a6138e681a4ef22a380fa`) inside `drive_c/users/mythic/AppData/Roaming/SEGA/P5R/Steam/76561199786386235/savedata/SYSTEM/SYSTEM.DAT`.
- **Dual safety guardrails**: mandatory `SaveVault` snapshot (`pre_steam_cloud_pull`) before any pull overwrite, plus empty-dir / 0-byte auto-PUSH block.
- **`CoreHaptics` lock-screen suspend lockless crash guard**: atomic `engine_running` gate paired with synchronous `UIApplicationWillResignActiveNotification` / `AVAudioSessionInterruptionNotification` disarm and `@catch (NSException)` recovery in `container/controller_haptics.m` and `shim/overrides/AppKit_HapticsEngine.m`, preventing uncaught `CHHapticEngine` exceptions when locking or backgrounding the device.

### 4. On-Device L1/L2 Zero-JIT Runner Pipeline
- **Pure-Rust engine fingerprinter**: `crates/machbox-core/src/engine_inspector.rs` exported as `machbox_inspect_game_engine_json` (paired with `machbox_free_string`), classifying standalone/embedded Godot `.pck`, Love2D `.love`/fused PE ZIP, and pure-IL FNA/MonoGame/XNA titles against replaceable DLL allowlists and `.gdextension`/unknown-DLL vetoes.
- **Dynamic AMFI pre-signed runners (`0` hard links in `MacContainer`, loaded via `dlopen`)**:
  - **Love2D 12.0 (`libMachBoxLoveRunner.dylib`, 13 MB)**: verified **`118 FPS`** zero-JIT (`CS_DEBUGGED=0`, `jit_enabled=0`) on iPad Pro M2 with Dynamic Island `SafeArea` dynamic calibration and automatic exit cloud PUSH (`mock_gateway_e2e_on_ipad_m2`).
  - **Godot 4.6.3 (`libMachBoxGodotRunner.dylib`, `4.6.3-custom-pck`, `79.65 MiB`)**: custom SCons build supporting arbitrary external sandbox `.pck` loading (`--main-pack`) over Metal 4.0 at steady **`60 FPS`** zero-JIT (`CS_DEBUGGED=0`), dual-team AMFI pre-signed and `dlopen`-verified.
  - **FNA 26.12 + `.NET 8` MonoVM (`libMachBoxFnaRunner.dylib`, ~`80 KB` + 11 dependency dylibs + 168 `mono_bcl` DLLs)**: zero-JIT interpreter (`MC_MONO_AOT_MODE_INTERP=5`) with precompiled `libSystem.Private.CoreLib.aot.dylib` trampoline and `PINVOKE_OVERRIDE` fullscreen landscape sync (zero right-side black margin), dual-team AMFI pre-signed and verified at steady **`60 FPS`** (`CS_DEBUGGED=0`).

### 5. Desktop Companion `v0.8.0` & 23 Automated Health Gates
- **Full-stack `0.8.0` version alignment**: `VERSION`, `desktop/package.json`, `desktop/src-tauri/tauri.conf.json`, `crates/machbox-core/Cargo.toml`, and `desktop/src-tauri/Cargo.toml` are unified at `0.8.0`.
- **New offline tools in MachBox Desktop (Tauri 2.0, MIT-licensed)**:
  - **L1/L2 Zero-JIT Repack Inspector** (`inspect_ondevice_l1l2_eligibility`): wraps `machbox_core::engine_inspector::inspect_game_engine` for local Windows game folders or `.exe`/`.pck`/`.love` payloads.
  - **`.mbsc` Shader Warmup Bundle Inspector & Verifier** (`inspect_shader_warmup_bundle`): wraps `machbox_core::shader_cache_bundle::verify_bundle` with optional `engine_build_id` / `gpu_family` target checking, manifest breakdown, and SHA-256 integrity validation.
- **23-gate `tools/machbox_doctor.py`**: enforces version parity (Check 19), Tier-0 QoS coverage (Check 21), DXMT double-slot async readback wiring (Check 22), L1/L2 FFI & cloud status bar contracts, `desktop/` IPC completeness, and strict pure-MIT isolation (Check 23).

---

## Verification Summary (`v0.8.0`)
- `python3 tools/machbox_doctor.py`: **`OK=23 WARN=0 FAIL=0`** (0 forbidden hard links; 0 MIT-isolation leaks in `desktop/`)
- `cargo test --workspace`: **`0 failed`**
- `(cd desktop/src-tauri && cargo test)`: **`0 failed`** (including new L1/L2 and `.mbsc` unit tests)
- `python3 tools/test_v080_release_readiness.py`: **`OK`**
- `bloodborne-runtime` C/C++/ObjC++/TSan suite: **`15/15 PASS`** (`0 failures`, `0 TSan races`; 14 unique suites including 2 TSan suites, with `test_stream_upload_dedup` executed in both `-O2` and TSan) + **`149,152 / 149,152 PASS`** real `dlopen(librecomp.dylib)` parity
- `bash tools/release_v080_publish.sh` (default `--dry-run`): **`RC=0`** (read-only 4-repo preflight; zero tags or pushes executed)

## Compliance
- `MacContainer` binary contains **0** forbidden hard links to `libBloodborneEngine`, `librecomp`, or `libMadeiraEngine`.
- `desktop/` Tauri companion remains strictly **MIT-licensed** with **0** references to GPL / Madeira runtime paths.
- No copyrighted game assets, Steam tokens, signing certificates, or provisioning profiles are committed or distributed.
