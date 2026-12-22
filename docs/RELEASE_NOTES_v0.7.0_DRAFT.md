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
