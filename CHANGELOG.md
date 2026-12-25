# Changelog

All notable changes to **MachBox** are documented in this file.  
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses [Semantic Versioning](https://semver.org/). 中文与 English 并列记录。

## [0.7.0] - 2026-12-25

Full release notes: [`docs/RELEASE_NOTES_v0.7.0.md`](docs/RELEASE_NOTES_v0.7.0.md).

### Added & Changed
- **Bloodborne zero-JIT pure-static AOT final pipeline**: `61.0 ms` same-PID launch, `181,570 / 181,635` baked static replacements (`0 rewritten live`), `-21.3 MiB` lossless `librecomp.dylib` slimming (`299.7 MiB` signed), `MTLBinaryArchive` (`97.1%` warm PSO hit), lazy `write-combined` staging pool (`BB_WC_POOL_LAZY=1`), unified `30 FPS` golden default + 120 Hz ProMotion pacing (`24 FPS` steady thermal fallback).
- **Legitimate commercial Denuvo Anti-Tamper x64 compat & auto-tuning presets**: zero-byte game exe modification, dynamic large PE64 VA window, Wine `ntdll` 10-point anti-debug patch, 30 s atomic `MBTR/MBTP` Valve `EncryptedAppTicket` bridge, `DenuvoTokenVault` (`Steam/userdata` + native core-count HWID guard), VPN-free `tools/launch_with_usb_jit.py` (`512 MiB` prealloc + instant `lldb` detach), and two-tier `resources/x86_compat_profiles.json` (`TSO=0 + HB=1 + MB=1 + FASTSYNC + mtrack` guard). Verified on *Persona 5 Royal* (`1687950`).
- **Per-game x86 `2× 插帧` defaulting to OFF (`MADEIRA_FRAMEGEN="0"`)**: replaced legacy global `MCX86FrameGen` with `MCX86FrameGenPerGame` and one-time `MCV070MigratedX86FrameGenDefault` cleanup migration so readback-heavy D3D11 games run at native `30 FPS` instead of locking to `20→40 FPS`.
- **Native zero-jump Steam suite**: removed all external jump-login buttons; added on-device `SwiftSteam`-style login, `HTTP 401` token refresh + CM PICS fallback, bidirectional Steam Cloud sync with pre-pull `SaveVault` snapshot, Workshop `ISteamUGC` mapping, CM friends, and official Valve ~73 MB `steamclient64.dll` puller.
- **Dual Apple ID wireless auto-resign & 19-check `machbox_doctor.py`**: added `tools/release_v070_publish.sh` (`--dry-run` default), promoted all workspace/desktop/iOS versions from `0.7.0-dev` to **`0.7.0`**, and verified `OK=19 WARN=0 FAIL=0`.

## [0.5.0] - 2026-12-19

### Added

- **Unified three-engine container (`BOOT_MODE_BB` C ABI v5)** — 中文：三引擎统一容器与 C ABI v5 动态 Runner 桥接。
  - External *Bloodborne* sandbox runner bridge at C ABI v5 (`19` `bb_machbox_*` exports + `5` `machbox_haptics_*` host symbols), always `0` engine hard links in the main binary and strict license isolation (`Documents/Runners/Bloodborne/` is user-supplied only, never bundled).
  - `.machbox-new` atomic `rename` runner install on boot, avoiding XNU `vnode cs_blob` signature-cache mismatch after overwriting a signed dylib.
  - iOS/iPadOS 26/27 unjailed TXM **16 MiB dual-mapped HYBRID JIT** auto-handshake with silent static fallback on timeout, and early low-VA reservation (`MCReserveHostEarlyVA`).
- **`MCUnifiedHUD` right-side glass drawer** — 中文：全新右侧悬浮毛玻璃抽屉。
  - Replaced the old centered cards and redundant 5-tab layout with a `372 pt` right-side translucent drawer (collapsed to a draggable mini capsule), leaving the left half of the screen live for 3D comparison.
  - Sticky header (game title, thermal pill, live telemetry strip, category tabs) that never clips while scrolling; engine-specific real tabs (`ARM64` / `x86` / `BB`), uniform light high-contrast segmented controls.
  - Host-owned input routing (no residual ImGui/SDL interference), native UIKit virtual gamepad with `TP-L` / `TP-R` zones, and automatic Taptic Engine fallback for controllers without motors.
- **Madeira (`BOOT_MODE_X86`) graphics and large-EXE support** — 中文：Madeira 视网膜超分后处理与大容量 EXE 兼容。
  - MetalFX Spatial Retina upscaling, 3-step AMD FidelityFX RCAS sharpening, 32-bit 10-bit EDR Auto-HDR, and absolute-clock global frame cap on DXMT/Wine Metal.
  - Adaptive `MADEIRA_EXE_WINDOW_MB` low-address window reservation and same-process offline Steam interface bridge for large Win64 titles.
- **Frame pacing, QoS, FI and audio tuning** — 中文：帧步进、大小核 QoS、MetalFX 2× 热插帧与音频管线调优。
  - **ProMotion integer-division steady bin**: single-VBlank + late-frame zero-wait Fake Flip, and a **`24 FPS` (`120 Hz ÷ 5 = 41.67 ms`)** hardware-divided option; frame-limit UI now offers `24 | 30 | 60 | Unlimited`.
  - **Golden defaults by device**: iPhone `24 FPS`, iPad `60 FPS`, `model_lod = 0` (full near-camera hunter geometry; LOD 1 clipped the hat brim at 360p), non-asset `low_physics` on, `preset = low_1080 (640×360 → 1080p)`, `metalfx_fi = 0`, `hdr_mode = off`, `effects_mask = 800`. The "High FPS" one-click preset also keeps `model_lod = 0`; the `0|1|2|3` LOD control remains manual.
  - **Three-tier QoS and background-noise reduction**: game logic, GPU command processor, Metal recording and real-time audio on `USER_INTERACTIVE` (Tier 1); sync workers on `USER_INITIATED` (Tier 2, zero-sleep backoff); reduced `DrawPrep` prefetch workers (iOS defaults to one), inline descriptor storage (`small_vector<Bound, 4>`), Sampler TLS cache, `OpArrayLength` size-buffer bind cache and late-write payload inline storage; collapsed HUD refresh at 1.0 s, idle gamepad polling trimmed, and all periodic engine/host diagnostics default-off.
  - **Audio anti-stretch fix**: removed the underrun silence-padding queue; uses a `~45 ms` max-watermark trim and absolute-clock pacing to eliminate stretched/choppy audio under high load, HDR and FI.
  - **FI=0 zero-overhead bypass, lazy hot 2× FI and 32-bit 10-bit EDR HDR**: FI=0/bypass no longer captures frames; FI can be enabled live in-game without restart via MetalFX 2× interpolation with `presentDrawable:atTime:` half-cycle even pacing; dual-rate telemetry (`present_fps` + native `sim_fps`); Auto-HDR upgraded to `MTLPixelFormatBGR10_XR` (10-bit EDR) at the same bandwidth as SDR.
- **Engineering gates** — `machbox_doctor.py` (12/12), Python host regression suite expanded to 264 tests, Rust `machbox-core` / `desktop` workspace tests. Local fixtures now use `BLOODBORNE_RUNTIME`, `BLOODBORNE_EBOOT` and `BLOODBORNE_LIBRECOMP` environment variables instead of personal absolute paths.

### Changed

- Release version `0.5.0`; README / README_CN version matrix and architecture notes updated.
- `BOOT_MODE_BB` now targets the C ABI v5 bridge (`_bb_machbox_*` 19 exports); runner binaries stay outside the IPA.
- Default iPhone frame cap `24 FPS` (ProMotion 41.67 ms steady bin); iPad keeps `60 FPS`.
- Frame cap, profile save/load and `bbport.ini` handling made profile-authoritative; stale `bbport.ini fps_limit=` no longer overrides the saved profile.

### Fixed

- `VideoOut` frame cap was read once before the pacer hooks installed, so booting at 24/30 FPS kept the limit even after switching to 60 in the HUD; the cap is now released once `BbFrameRate::Unlocked()` is observed.
- `24 FPS` profile persistence (including a stale `bbport.ini` override) and `Unlimited` restoring `MaxRate`.
- Old HUD cards / 5th tab removed; drawer title no longer truncated at the colon.
- Host HUD touch handling, joy-con right-stick neutral release, Taptic fallback for motorless controllers, and dead loopback proxy sanitization before Wine launch.

### Removed

- Legacy centered Bloodborne HUD card and redundant 5th tab; `FI=0` frame-capture overhead; periodic frame/thread/audio stats prints unless explicitly enabled by environment.

### Notes / 实测说明

- On iPhone Air in the 3D *Bloodborne* scene, the `24 FPS` bin holds `present_p50 = 41.68 ms` (24.0 Hz pacing); 5 s-window averages were `23.6–24.0 FPS` with occasional guest simulation spikes (`present_p90 ≈ 46–54 ms`), process CPU about `~307%` at `model_lod = 0`, mean die temperature about `50 °C`.
- The 60 FPS 3D path is limited by the guest's own simulation/GX/Havok worker load in the external runner; host/engine micro-optimizations only gave modest, run-to-run-noisy changes, and 60 FPS `1% low` was not materially improved without changing guest behaviour.

## [0.4.0]

- Native ARM + Madeira x86_64 + Bloodborne Stage 2C.4 runner; `< 8 MiB` streaming self-signing; Rust Steam direct-install.

## [0.3.0]

- Stable unified HUD / graphics / audio pipeline release.

## [0.2.3]

- Stable maintenance release.

## [0.2.0]

- MacContainer Desktop (Tauri 2.0), zero-Xcode packager, zero-VRAM Metal debanding, 7.1 spatial audio, Core Haptics.

## [0.1.0]

- Initial release.
