# MachBox v0.7.0 Release Notes (DRAFT — Pending Morning Sign-off)

> **Status:** Draft prepared overnight on branch `feat/v070-arch-overhaul`. **No `git tag` and no `git push` have been executed.**

---

## Executive Summary

MachBox `v0.7.0` skips a standalone public `v0.6.0` tag and ships a deep architecture overhaul across the iOS host container, `bloodborne-runtime` Metal/Vulkan GPU backend, `bbcpu`, and `bloodborne-recomp` static recompiler — while landing the pure-offline `v0.8.0` desktop companion foundations in `crates/machbox-core`.

- **Zero-JIT Pure-Static AOT by default** (`BB_ZERO_JIT_BAKED=1`): baked Bloodborne patches & live-rewrite switches eliminate WireGuard/StikJIT dependency on the golden path.
- **Full `v0.7.0-fix5` verified on iPhone Air (`00008150-000A3C960178401C`)**: Central Yharnam `BB_PREP_WORKERS=1` vs `0` A/B proved `28.80` vs `26.30 FPS` (`us/draw 6.65` vs `14.04`, `CPU% 285%` vs `349%`, `worst_ms 166.7` vs `433.3 ms`), `GC_EVICTIONS=0`, `host_copy_blk=0.0%`.
- **Overnight `v0.7.0-fix6` + Stages 2–4** (all offline-verified, pending morning device re-sign after Xcode sign-in):
  - **Stage 1 (`fix6`)**: Full 64-entry `SnapshotCopyBatcher` across coherent/non-coherent boundaries (`640 -> 10 batches`, `320 flushes`), `120 Hz` ProMotion `24 FPS` true `41.67 ms` cadence (`immediate_flips` under `hooks_unlocked` + `UpdateTargetFrameRate`), and non-destructive pure-memory `MC_VPAD_AUTOHIDE_SELFTEST`.
  - **Stage 2**: Hardened `MTLBinaryArchive` persistence (`BB_METAL_ARCHIVE=1` on `>= 4 GiB` devices, GPU/OS/build binding + stale archive self-healing + batch flush threshold `32`) and eliminated duplicate `SPIR-V` allocation (`BB_FREE_SPIRV_AFTER_PSO=1`).
  - **Stage 3**: Lossless `librecomp.dylib` dead-strip & local symbol strip (`-Wl,-dead_strip -Wl,-exported_symbol,_bb_recomp_init` + `strip -x`): **`335,976,976 B` -> `313,615,008 B` (`-21.3 MiB` / `-6.7%`, `__LINKEDIT` `-97.2%`)**.
  - **Stage 4**: Lazy write-combined staging pool (`BB_WC_POOL_LAZY=1`): startup prewarm cut from `8 x 16 MiB = 128 MiB` to `2 x 16 MiB = 32 MiB` (`-96 MiB` immediate savings), `keep_blocks=4 (64 MiB)`, `idle_frames=600`, preserving strict GPU completion fence guards.
  - **Stage 5**: `machbox_doctor.py` `v0.7.0` architecture invariants (`WARN=0 FAIL=0`), plus pure-offline `v0.8.0` Rust modules `offline_port_advisor` and `shader_cache_bundle`.

---

## Performance Evolution (`v0.5.0` -> `v0.6.0 P6` -> `v0.7.0`)

| Metric | `v0.5.0` / Early Baseline | `v0.6.0 P6` / `v0.7.0-fix4` | `v0.7.0-fix5` (iPhone Air Measured) | `v0.7.0` Overnight Final (Host / Offline Verified) |
|---|---|---|---|---|
| **30 FPS A/B (`BB_PREP_WORKERS=1`)** | — | — | **`28.80 FPS`** (`6.65 us/draw`, `285% CPU`) | Default `BB_PREP_WORKERS=1` preserved |
| **Texture GC Evictions** | Frequent | `473` (max `340`) | **`0`** (`0/17` & `0/12` windows) | Preserved |
| **Snapshot Ring Batching** | Unbatched | `16 MiB` partial | `1,529 batches/frame` (`7.5/batch`) | **Full 64-entry batches** (`640 -> 10` unit test) |
| **24 FPS ProMotion Pacing** | `3:2` judder | `3:2` judder | `median 49.99 ms, stddev 8.33 ms` | **`24.0f` ProMotion + immediate flips** (pending morning QA) |
| **HUD Collapsed Capsule** | Live blur | Live blur | Solid dark + idle window hide | Non-destructive selftest snapshot/restore |
| **`librecomp.dylib` Size** | `291.6 MB` | `320.4 MiB` (`335,976,976 B`) | `335,976,976 B` | **`313,615,008 B` (`-21.3 MiB`, `__LINKEDIT -97.2%`)** |
| **Staging Pool Prewarm** | `128 MiB` (8 blk) | `128 MiB` (8 blk) | `128 MiB` (8 blk, keep `512 MiB`) | **`32 MiB` (2 blk, keep `64 MiB`, idle `600f`)** |
| **Cold PSO / SPIR-V** | Archive off, 2x SPIR-V | Archive off, 2x SPIR-V | Archive off, 2x SPIR-V | **`BB_METAL_ARCHIVE=1` + 1x SPIR-V** |

---

## Known Boundaries & Compliance

- **Main App Isolation:** `MacContainer` has **0 forbidden hard-links** to `libBloodborneEngine`, `librecomp`, `libMadeiraEngine`, or game binaries (`otool -L` audited by `machbox_doctor.py`).
- **No Copyrighted Content:** Neither this repository nor any release artifact includes copyrighted game assets or user runner binaries.
- **No DRM / Anti-Tamper Bypass:** `offline_port_advisor` performs read-only heuristic reporting only and conservatively rejects DRM-marked binaries (`UnsupportedDrmPresent`).
- **Pending Morning Action:** Sign into Xcode `Settings -> Accounts` so `/tmp/deploy_overnight_morning.sh` can refresh `/tmp/mc_main.mobileprovision` for the newly issued `CS3NWAM8AX` development certificate (`49:A7:D5:F5...`) and run the 3-minute physical-device verification on **iPhone Air**.
