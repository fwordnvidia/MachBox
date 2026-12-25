# MachBox v0.7.0 Release Notes

- **Release Version**: `v0.7.0`
- **Release Date**: 2026-12-25
- **Branch**: `feat/v070-arch-overhaul`

> MachBox `v0.7.0` skips a standalone public `v0.6.0` tag and completes the full-stack architecture overhaul across the iOS host container, `bloodborne-runtime`, `bbcpu`, `bloodborne-recomp`, pure-Rust Steam/Denuvo compatibility layer, and Madeira x86_64 Windows runtime.

---

## Five Core Pillars

### 1. *Bloodborne* Zero-JIT Pure-Static AOT Final Pipeline
- **Early 6 GiB `VM_PROT_NONE` zero-dirty reservation + same-PID fast launch**: `< 70 ms` launch return (measured **`61.0 ms`** on iPhone Air) with no two-process hop.
- **Fully baked static AOT patches**: **`181,570 / 181,635`** game functions replaced (`0 changed by patches, 0 rewritten live`), zero VPN / zero debugger required on the golden path.
- **Lossless `librecomp.dylib` slimming**: dead-strip & local symbol strip cut binary size by **`-21.3 MiB`** (`335,976,976 B` → `313,615,008 B` unsigned; `299.7 MiB` signed on device).
- **GPU & memory pipeline**: `16 MiB` batched snapshot copy ring (`791.2 batches/frame`, `-48.3%`), persistent `MTLBinaryArchive` (`304/313 = 97.1%` warm PSO hit rate, render compile `-89.3%`), lazy write-combined staging pool (`BB_WC_POOL_LAZY=1`, startup prewarm `128 MiB` → `32 MiB`), 12 GB texture GC watermark fix (`0` evictions), and non-VEX `xorps` upper-128-bit preservation fixing cloth vertex explosions.
- **Unified `30 FPS` golden default + 120 Hz ProMotion pacing**: iPhone Air locks steady `30.0 FPS` before thermal saturation and steps smoothly onto the `120 Hz / 5 ≈ 24 FPS` hardware-divided cadence under sustained passive thermals with `0` texture eviction thrashing.

### 2. Legitimate Commercial Denuvo Anti-Tamper Compatibility & Declarative PC Game Auto-Tuning Engine
- **Zero-byte modification of game binaries**: legal runtime compatibility only — original Steam CDN `.exe`/`.dll` bytes stay untouched.
- **Denuvo runtime plumbing**: dynamic large PE64 VA window (up to `1536 MiB` on 12 GB devices), Wine `ntdll` 10-point anti-debug stealth isolating host `CS_DEBUGGED=1`, atomic `MBTR/MBTP` cross-dylib Steam `EncryptedAppTicket` bridge with **30 s** cold-CM timeout, and `DenuvoTokenVault` automatic backup/restore covering `drive_c/Program Files (x86)/Steam/userdata` and native CPU core-count HWID stability guard.
- **VPN-free Mac JIT bootstrap**: `tools/launch_with_usb_jit.py` preallocates up to `512 MiB` TXM JIT pool (`400 MiB` contiguous on iPhone Air) in one shot and immediately detaches `lldb` (`non_f00d_stops=0`), eliminating runtime debugger exception interception overhead.
- **Two-tier declarative presets (`resources/x86_compat_profiles.json`)**: Tier 1 engine/DRM family heuristics + Tier 2 exact `Steam AppID` overrides (`TSO=0`, `HalfBarrier=1`, `Multiblock=1`, `FASTSYNC`, P-Core `USER_INTERACTIVE` QoS, mandatory `FEX_SMCCHECKS=mtrack` guard on Denuvo titles).
- **Per-game x86 `2× 插帧` defaulting to OFF (`MADEIRA_FRAMEGEN="0"`)**: fixes the legacy global `MCX86FrameGen` cache issue where `MTLFXFrameInterpolator` double-drawable scheduling locked readback-heavy D3D11 titles (`Persona 5 Royal`) to `20→40 FPS`. One-time `MCV070MigratedX86FrameGenDefault` migration clears legacy global state on first launch.
- **Real-device proof (*Persona 5 Royal*, AppID `1687950`)**: verified online Steam ticket issuance, `3,997 B` offline token (`11865179933`) reuse (`ticket_requests=0`), `-27.4%` ARM64 instruction count / `-13.3%` power under `Tier auto` vs `TSO=1`, and **steady native `30 FPS` in-game** on iPhone Air with `2× 插帧` off.
- **Known current boundaries**: iOS ARM64 FEX does not yet expose writable hardware debug registers (`Dr0..Dr7` read back `0`); P5R's opening/title menu background video software decode + D3D11 synchronous readback runs in `15–20 FPS` while active 3D gameplay holds `30 FPS`.

### 3. Native Zero-Jump Steam Suite
- **Zero external Steam jump-login buttons** (`steammobile://` / `openURL:` completely removed from `container/`).
- In-app sign-in aligned with upstream `SwiftSteam`: iOS AutoFill (`Username` / `Password` / `OneTimeCode`), inline 5-char Guard code + banner Approve spinner, and stateless HTTPS `PollAuthSessionStatus` 0.05 s foreground re-poll.
- Automatic `HTTP 401` token refresh + CM `EMSG_CLIENT_LICENSE_LIST / PICS` fallback + persistent local library cache.
- Host-side bidirectional **Steam Cloud** `PUSH/PULL` sync (mandatory `SaveVault` SHA-256 snapshot before pull overwrite, empty-dir push guard), **Workshop** download + offline `ISteamUGC` mapping, CM friends list, and official Valve ~73 MB `steamclient64.dll` runtime puller with `SteamConnectionGate`.

### 4. Dual Apple ID Free-Slot 分流 & Wireless Auto-Resign
- `tools/machbox_auto_resign.py` + `launchd` daemon + home-gateway MAC verification:
  - Team `KJQFM9Q4R2` dedicated to **iPad Pro 11" M2** (`com.kurosaki.macprobe`) and **Apple TV 4K** (`Freedom Player`);
  - Team `HKB7798C37` dedicated to **iPhone Air** (`com.kurosaki.macprobe.hkb7798c37` + `io.s2arm.games.hkb7798c37`), honoring the 3-app free sideload slot limit with in-place updates and `<= 84h` silent wireless renewal.

### 5. Controls, HUD Polish & 19-Check Engineering Gates
- Non-destructive physical gamepad hot-plug virtual pad auto-hide, `0%` transparent blind-touch controls, zero `CABackdropLayer` solid-dark collapsed capsule.
- Embedded UIKit `usermode_auditor` covering 6 deep interactive bug-hunt journeys (`DEAD_JUMP_BUTTON`, `KEYBOARD_OCCLUSION`, `CoreText` / `minimumScaleFactor` clipping floor, `REAL_CONTROL_PERSISTENCE`).
- **`tools/machbox_doctor.py` (19/19 gates)**: enforces multi-launch symmetry, keyboard avoidance, FFI free pairing, zero external Steam jumps, Denuvo patch integrity, 8 force-exported Rust FFI symbols (`-Wl,-u` + `nm -gU`), `otool -L` zero engine hard links, `desktop/` pure-MIT GPL isolation, `0.7.0` release version parity, and `MADEIRA_FRAMEGEN="0"` default.

---

## Verification Summary (`v0.7.0`)
- `python3 tools/machbox_doctor.py`: **`OK=19 WARN=0 FAIL=0`**
- `python3 -m unittest discover -s tools -p 'test_*.py'`: **366+ tests `OK`**
- `cargo test --workspace` & `desktop/src-tauri` `cargo test`: **`0 failed`**
- `bloodborne-runtime` standalone C++ host unit tests: **`8/8 PASS`**
- `bash tools/release_v070_publish.sh --dry-run`: **`RC=0`** (clean 4-repo preflight; no remote push/tag executed automatically)

## Compliance
- `MacContainer` binary contains **0** forbidden hard links to `libBloodborneEngine`, `librecomp`, or `libMadeiraEngine`.
- `desktop/` Tauri companion remains strictly **MIT-licensed** with **0** GPL / Madeira references.
- No copyrighted game assets, tokens, signing certificates, or provisioning profiles are committed or distributed.
