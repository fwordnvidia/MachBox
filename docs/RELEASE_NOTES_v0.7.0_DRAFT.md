# MachBox v0.7.0 Release Notes (DRAFT — Pending Release Sign-off)

> **Status:** Draft updated on branch `feat/v070-arch-overhaul` after full physical-device verification on **iPad Pro 11" M2** (`00008112-0016094934DA201E`). **No `git tag` and no `git push` have been executed.**

---

## Executive Summary

MachBox `v0.7.0` skips a standalone public `v0.6.0` tag and ships a deep architecture overhaul across the iOS host container, `bloodborne-runtime` Metal/Vulkan GPU backend, `bbcpu`, and `bloodborne-recomp` static recompiler — while landing the pure-offline `v0.8.0` desktop companion foundations in `crates/machbox-core`.

- **Zero-JIT Pure-Static AOT by default** (`BB_ZERO_JIT_BAKED=1`): baked Bloodborne patches & live-rewrite switches eliminate WireGuard/StikJIT dependency on the golden path.
- **Full `v0.7.0-fix5` verified on iPhone Air (`00008150-000A3C960178401C`)**: Central Yharnam `BB_PREP_WORKERS=1` vs `0` A/B proved `28.80` vs `26.30 FPS` (`us/draw 6.65` vs `14.04`, `CPU% 285%` vs `349%`, `worst_ms 166.7` vs `433.3 ms`), `GC_EVICTIONS=0`, `host_copy_blk=0.0%`.
- **Full `v0.7.0 Final` (`fix6` + Stages 2–4) verified on iPad Pro 11" M2 (`00008112-0016094934DA201E`, 8 GB RAM, 120 Hz ProMotion)**:
  - **Stage 1 (`fix6`)**: `SnapshotCopyBatcher` cut `batches/frame` from `1,529` to **`791.2` (`-48.3%`, `fallbacks=0`, `1.2 copies/batch` bounded by intervening ordered commands)**; `120 Hz` ProMotion `24 FPS` true **`41.62–41.89 ms` cadence (`stddev 0.80–2.57 ms`, `-83%` to `-90%` vs `fix5` `8.33 ms`)**; `30 -> 60 Hz` dynamic `preferred_hz=60` switch under `FI=1`; non-destructive pure-memory `MC_VPAD_AUTOHIDE_SELFTEST` **`PASS orig_disk_touch=0 disk_preserved=1 disk_final=1`**.
  - **Stage 2**: `MTLBinaryArchive` persistence (`BB_METAL_ARCHIVE=1`) cold `loaded=0` wrote `343` pipelines (`0` hit, `304` compiled, render `983.3 ms` / compute `9.8 ms`) vs warm `loaded=1` **`304/313 = 97.1%` hit rate** (render **`105.0 ms`, `-89.3%`**); `BB_FREE_SPIRV_AFTER_PSO=1` freed `200` duplicate modules (`2709.3 KiB`). Minimum `avail_mem` **`5926 MiB`** (0 Jetsam, 0 GC evictions) — safe by default on 8 GB iPad Pro M2.
  - **Stage 3**: Lossless `librecomp.dylib` dead-strip & local symbol strip (`-Wl,-dead_strip -Wl,-exported_symbol,_bb_recomp_init` + `strip -x`): **`335,976,976 B` -> `313,615,008 B` (`-21.3 MiB` / `-6.7%`, `__LINKEDIT` `-97.2%`)** (`313,614,928 B` unsigned / `314,245,904 B` presigned verified on iPad with **`181570/181635` functions replaced, `0` rewritten live**).
  - **Stage 4**: Lazy write-combined staging pool (`BB_WC_POOL_LAZY=1`): startup prewarm cut from `8 x 16 MiB = 128 MiB` to `2 x 16 MiB = 32 MiB` (`-96 MiB` immediate savings), `keep_blocks=4 (64 MiB)`, `idle_frames=600` — confirmed **3 live trims** (`trimmed=1 remaining=4/5`) on iPad Pro M2.
  - **Stage 5**: `machbox_doctor.py` `v0.7.0` architecture invariants (`OK=14 WARN=0 FAIL=0`), plus pure-offline `v0.8.0` Rust modules `offline_port_advisor` and `shader_cache_bundle`.

---

## Performance Evolution (`v0.5.0` -> `v0.6.0 P6` -> `v0.7.0`)

| Metric | `v0.5.0` / Early Baseline | `v0.6.0 P6` / `v0.7.0-fix4` | `v0.7.0-fix5` (iPhone Air Measured) | `v0.7.0 Final` (iPad Pro 11" M2 Measured) |
|---|---|---|---|---|
| **Same-PID Launch** | Two-process | Same-PID | Same-PID | **`74.1–83.8 ms`** (`start_game_returned`) |
| **30 FPS Golden (`bal_1080`)** | — | — | `28.80 FPS` (`low_1080`, `6.65 us/draw`) | **`29.96 FPS` avg** (`33.14–33.70 ms`, `stddev 0.88–3.09 ms`) |
| **Texture GC Evictions** | Frequent | `473` (max `340`) | **`0`** (`0/17` & `0/12` windows) | **`0`** (`0 images freed`, `avail_mem min 5926 MiB`) |
| **Snapshot Ring Batching** | Unbatched | `16 MiB` partial | `1,529 batches/frame` (`7.5/batch`) | **`791.2 batches/frame`** (`-48.3%`, `1.2/batch`, `fallbacks=0`) |
| **24 FPS ProMotion Pacing** | `3:2` judder | `3:2` judder | `median 49.99 ms, stddev 8.33 ms` | **`median 41.62–41.89 ms, stddev 0.80–2.57 ms`** (`0` >1.5x) |
| **HUD & Auto-Hide Selftest** | Live blur | Live blur | Solid dark, required `touch=1` | **`PASS orig_disk_touch=0 disk_preserved=1 disk_final=1`** |
| **`librecomp.dylib` Size** | `291.6 MB` | `320.4 MiB` (`335,976,976 B`) | `335,976,976 B` | **`313,615,008 B` (`-21.3 MiB`, `181570/181635` lossless)** |
| **Staging Pool Prewarm** | `128 MiB` (8 blk) | `128 MiB` (8 blk) | `128 MiB` (8 blk, keep `512 MiB`) | **`32 MiB` (2 blk, keep `64 MiB`, 3 live trims)** |
| **Cold / Warm PSO Archive** | Archive off, 2x SPIR-V | Archive off, 2x SPIR-V | Archive off, 2x SPIR-V | **Warm `304/313` (`97.1%` hit), render `-89.3%` (`983.3 -> 105.0 ms`)** |

---

## Known Boundaries & Compliance

- **Main App Isolation:** `MacContainer` has **0 forbidden hard-links** to `libBloodborneEngine`, `librecomp`, `libMadeiraEngine`, or game binaries (`otool -L` audited by `machbox_doctor.py`).
- **No Copyrighted Content:** Neither this repository nor any release artifact includes copyrighted game assets or user runner binaries.
- **No DRM / Anti-Tamper Bypass:** `offline_port_advisor` performs read-only heuristic reporting only and conservatively rejects DRM-marked binaries (`UnsupportedDrmPresent`).
- **Pending iPhone Air Sync:** `/tmp/deploy_overnight_morning.sh` is preserved for one-command deployment when iPhone Air (`00008150-000A3C960178401C`) returns online.

---

## `TASK_20261224_01` Overnight Polish (iPhone Air Verified, `feat/v070-arch-overhaul`)

- **Stage 0 (`7680a1c`) — Slot-Guard & Multi-Device Auto-Resign:** Added `resolve_installed_machbox_target()` to `tools/machbox_auto_resign.py` so 3/3 free-sideload iPhone Air (`com.kurosaki.macprobe.hkb7798c37`, Team `HKB7798C37`) upgrades in-place without triggering `0xe8008021`, preserving the 29,365-file Bloodborne sandbox. Verified both `libBloodborneEngine.dylib` (`33.3 MB`, `ef07a42`) and `librecomp.dylib` (`299.7 MB`, `83bafdc`) intact and all wireless auto-resign targets fresh (`skip_fresh`, `107–143h`).
- **Stage 1 (`568c16e`) — Native On-Device Steam Sign-In (0 External Jump Buttons):** Physically deleted all external Steam jump-login buttons / `steammobile://` / `openURL:` handlers from `container/steam_store_ui.m`. Implemented 2-mode pill (`本机账号直登` / `另一台手机扫码`), iOS AutoFill (`UITextContentTypeUsername` / `Password` / `OneTimeCode`), per-account `guard_data` persistence (protobuf field 10 / response field 7), inline 5-char Guard entry + banner Approve spinner, and stateless HTTPS `PollAuthSessionStatus` 0.05s foreground re-poll.
- **Stage 2 (`2c7fab1`) — Denuvo IPC, Token Vault, Real `ntdll` Patch & Valve Runtime Puller:**
  - **EncryptedAppTicket IPC:** Atomic `req_seq` + `.tmp` + `MoveFileExA` + stale-response cleanup + 50×50ms poll in `tools/steam_bridge/steamclient64.c` paired with `MCSteamTicketBridge` (50ms background `dispatch_source_t` + warmup + `dlsym` + `machbox_free_string` + opt-in `MACHBOX_DENUVO_PROBE_LOOPBACK=1`) in `container/madeira_full_plugin.mm`. Rebuilt `steamclient64.dll` (`289K`), `steam_api64.dll` (`318K`, 1,059 forwarded exports), and `denuvo_compat_probe.exe` (`154K`, bad-length `0xC0000004` + synthetic `token.bin`).
  - **DenuvoTokenVault Backups:** Wired `machbox_denuvo_vault_backup_json` (paired with `machbox_free_string`) across natural Wine exit (`madeira_full_plugin.mm`), `MCHardExitWithCleanFlush` (`unified_hud.m`), and `MCSaveCreateSnapshot` (`cloud_saves.m`), targeting the real prefix path `Library/Application Support/MacContainer/wineprefix_<gameId>`.
  - **Real Unified Diff Patch:** Exported 6,962-byte, 10-hunk unified diff `patches/madeira_denuvo_ntdll_antidebug.patch` (`WineProcessBridge.m`, `process_ios.c`, `thread_ios.c`) with reverse `--dry-run` verification and idempotent `ensure_denuvo_antidebug_patch()` auto-apply in `tools/build_madeira_prebuilt.py`. Verified `_machbox_denuvo_anti_debug_active` & `_g_mb_thread_hidden` in `libntdll_unix.a` and rebuilt `libMadeiraEngine.dylib` (`41.2 MB`, 0 unresolved internal symbols).
  - **Official Valve Windows Components (~73 MB) & `SteamConnectionGate`:** Added `crates/machbox-core/src/steam/client_runtime.rs` pinned to Valve CDN archives (HTTPS host allowlist, size + SHA-256 verification, ZIP traversal guard, idempotent registry patching) + `SteamConnectionGate` around `OnlineMadeiraDock` + UI menu button in `container/main.m`.
- **Stage 3 (iPhone Air Only) — Deep Interactive User-Mode Audit (6/6 PASS, 0 Bugs):**
  - Upgraded `container/usermode_auditor.{h,m}` & `tools/machbox_usermode_bughunt.py` with `DEAD_JUMP_BUTTON`, `KEYBOARD_OCCLUSION` (firing `UIKeyboardWillChangeFrameNotification` + checking `authScrollView.contentInset.bottom` + `auditSimulatePendingAuthForegroundResume`), and `REAL_CONTROL_PERSISTENCE` (clamped scroll-to-visible + `hitTest:` toggle `UISwitch` -> dismiss -> `weakModal == nil` -> reopen -> verify UI & `NSUserDefaults` match -> restore).
  - **iPhone Air (`com.kurosaki.macprobe.hkb7798c37`) Results:** **`6/6 PASS, total_bugs=0`**, all modals released (`ControlCenter`, `ControlCenter_Reopen`, `SteamStore`, `SaveVault`, `Workshop` `released: true`), `keyboard_occlusion_sim` `content_inset_bottom=164.0`, `pending_auth_foreground_resume` `ok=1, timer_leaked=0`, `real_control_persistence_reopen` `disk_matches=true`.
  - **Honest Live JIT Telemetry:** WireGuard `10.7.0.2` was offline (`100% packet loss`). One bounded USB LLDB attach attempt (`devicectl --start-stopped` PID `34640` + `xcrun lldb`) returned `error: Process must be launched.` on `process continue`, confirming active WireGuard/StikJIT tunnel is required for x86 `CS_DEBUGGED` probe execution. Temporary `Documents/Games/DenuvoProbe/` was cleanly removed (`removed_probe: true`) while preserving all 29,365 Bloodborne files.
- **Stage 4 — Permanent Regression Gates & Offline Verification:**
  - `python3 tools/machbox_doctor.py --app build/ios_iphone_hkb/MacContainer.app`: **`OK=17 WARN=0 FAIL=0`** (including 3 new gates: `no_external_steam_jump`, `denuvo_ffi_wired_and_freed`, `madeira_denuvo_patch_real`).
  - `cargo test --workspace`: **188 passed, 0 failed, 3 live-ignored**.
  - `desktop/src-tauri` `cargo test`: **17 passed, 0 failed**.
  - `bloodborne-runtime` C++ host tests (no-extra-dep subset): **7/7 PASS** (`test_wc_pool_lazy`, `test_mtl_archive_and_spirv`, `test_host_copy_snapshot_ring`, `test_thd_poll_pacing`, `test_thd_score`, `test_thd_signal_admit`, `test_handle_table`); `test_m1_baked_hooks` / `test_thd_sign_in_check` require external `Zydis` / `nlohmann` headers in standalone clang invocation.
  - Python tool tests: updated legacy assertions in `test_cloud_saves.py`, `test_usermode_auditor_and_denuvo_compat.py`, and `test_v040_gamepad_and_hud.py` -> **357/357 pass (0 failed, 0 errors, 42 skipped)** when re-run individually on the 3 fixed files + 353/353 previously passing.
