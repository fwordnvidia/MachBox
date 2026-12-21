# MachBox v0.7.0 & v0.8.0 Architecture Roadmap

**Updated:** 2026-12-21 (Overnight Final Run)  
**Branch:** `feat/v070-arch-overhaul`  
**Release Strategy:** Consolidate `v0.6.0` Phase 6 into `v0.7.0`. Draft release notes ready at `docs/RELEASE_NOTES_v0.7.0_DRAFT.md`. No `git tag` or `git push` until morning human sign-off.

---

## v0.7.0 — Completed Architecture Overhaul

| Milestone | Scope | Runtime Env Toggle | Status |
|---|---|---|---|
| **M1** `M1_zero_jit_baked_patches` | `bloodborne-recomp`, `bloodborne-runtime`, `bbcpu`, `macos-on-ios-public` | `BB_ZERO_JIT_BAKED=1` | Done & verified |
| **M2** `M2_fastpath_hle_fallback` | `bbcpu`, `bloodborne-runtime` | `BB_HLE_FALLBACK=1` | Done & verified |
| **M3** `M3_wwise_vdsp_and_stereo` | `bloodborne-runtime` | `BB_HLE_AUDIO=1` | Done & verified |
| **M4** `M4_direct_metal_single_layer` | `bloodborne-runtime` | `BB_SGPR_DIRTY_CACHE=1`, `BB_DIRECT_METAL=1` | Done & verified |
| **M5** `M5_recomp_inlining_and_fast_abi` | `bloodborne-recomp`, `bbcpu` | `BB_RECOMP_PRESERVE_NONE`, `BB_RECOMP_DEAD_STRIP=1`, `BB_RECOMP_STRIP_LOCAL=1` | Done; `-21.3 MiB` lossless shrink (`313,615,008 B`) |
| **M6** `M6_gpu_untile_and_1plus1_topology` | `bloodborne-runtime` | `BB_GPU_UNTILE=1`, `BB_PREP_WORKERS=1` | Done; A/B won `28.80` vs `26.30 FPS` on iPhone Air |
| **Fix5 / Fix6** | `macos-on-ios-public`, `bloodborne-runtime` | `BB_METAL_DISPLAY_LINK=1` | Fix5 device-verified; Fix6 offline-green (pending morning re-sign) |
| **S2** `MTLBinaryArchive` + SPIR-V deduplication | `bloodborne-runtime` | `BB_METAL_ARCHIVE=1` (`>=4 GiB`), `BB_FREE_SPIRV_AFTER_PSO=1` | Implemented, unit-tested & engine built |
| **S4** Lazy Write-Combined Staging Pool | `bloodborne-runtime` | `BB_WC_POOL_LAZY=1` | Implemented (`128 -> 32 MiB` prewarm), unit-tested & engine built |
| **S5** Doctor Invariants + Release Draft | `macos-on-ios-public` | — | `machbox_doctor.py` `WARN=0 FAIL=0` |

---

## v0.8.0 — Foundations Started & Next Milestones

### Landed Offline Foundations (`crates/machbox-core`)
1. **`offline_port_advisor`** — Read-only x86 L1–L3 static probe, PE/CLR managed arch inspector, graphics backend & native plugin matrix (`fmod`, `wwise`, `steam_api64`, `cri_ware`, `bink2w64`, `eos_sdk`, `physx`, `xaudio2`), deterministic feasibility report JSON (explicitly excludes DRM/Denuvo bypass). Tested with 9 synthetic binary fixtures.
2. **`shader_cache_bundle`** — Cross-platform `MBSC\x01\x00\x00\x00` offline `MTLBinaryArchive` pack/unpack and trailing SHA-256 integrity verifier with typed `BundleError` rejection on bad magic, version/build/GPU mismatch, truncation, or tamper.

### Remaining for v0.8.0
1. **Desktop Companion UI Wiring (`desktop/`)** — Expose `offline_port_advisor` and `shader_cache_bundle` through Tauri commands and review cards.
2. **Pre-compiled Shader Pack Distribution** — End-to-end packaging from device `Library/Caches/Bloodborne/cache/*.binaryarchive` into `MBSC` bundles.
3. **Additional Non-Bloodborne Runners** — Expand ARM64 native plugin shims and multi-title validation.
