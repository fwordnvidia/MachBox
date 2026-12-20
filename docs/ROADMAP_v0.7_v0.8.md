# MachBox v0.7.0 & v0.8.0 Architecture Roadmap

**Date:** 2026-12-20  
**Branch:** `feat/v070-arch-overhaul`  
**Release Strategy:** Skip public `v0.6.0` tag/release and move directly into `v0.7.0-dev` deep architecture overhaul. Do not push or tag during the overnight run.

---

## v0.7.0-dev — Six Core Root-Cause Architecture Goals

| Milestone | Scope | Runtime Env Toggle | Objective |
|---|---|---|---|
| **M1** `M1_zero_jit_baked_patches` | `bloodborne-recomp`, `bloodborne-runtime`, `bbcpu`, `macos-on-ios-public` | `BB_ZERO_JIT_BAKED` (default `1`) | Statically bake/dispatch ~48 `Bloodborne.xml` patched functions and 4 live-rewrite switches (plus audit 2 `setjmp` functions) so pure-AOT runs with 0 patch fallbacks, no WireGuard/StikJIT required, and no 16 MiB JIT pool. |
| **M2** `M2_fastpath_hle_fallback` | `bbcpu`, `bloodborne-runtime` | `BB_HLE_FALLBACK` (default `1`) | Add `orig_rc_fn` fallback hook infrastructure in `bbcpu` and implement proven side-effect-free fastpath HLE hooks for `hkFreeListAllocator` (`0x0441420`), `Dantelion2` allocator (`0x20858a0`), and `GXWorker` packet writers (`0x26bc320` + clean neighbors). |
| **M3** `M3_wwise_vdsp_and_stereo` | `bloodborne-runtime` | `BB_HLE_AUDIO` (default `1`) | Disassemble and accelerate Wwise Top 4 DSP hotspots (`0x0e106d0`/`0x0e11460`, `0x0d82910`/`0x0d84120`, `0x0d921e0`, `0x0d88290`) via Apple `Accelerate/vDSP` and ARM64 NEON, negotiate true 2-ch stereo downmix, and pin audio threads to Tier 3 (`QOS_CLASS_UTILITY`) E-cores. |
| **M4** `M4_direct_metal_single_layer` | `bloodborne-runtime` | `BB_SGPR_DIRTY_CACHE` (`1`), `BB_DIRECT_METAL` (`1`) | Add per-stage SGPR dirty bitmask + cache generation short-circuit in `liverpool`/`vk_rasterizer` and inline direct-to-Metal recording on `GpuCommandProcessor` bypassing `VkRecorder` cross-thread queuing and secondary handle-table lookups. |
| **M5** `M5_recomp_inlining_and_fast_abi` | `bloodborne-recomp`, `bbcpu` | `BB_RECOMP_PRESERVE_NONE` (build-time) | Whole-image deterministic short-leaf call-graph inlining with strict `[rsp+disp]` `-8` compensation + Clang 21 `__attribute__((preserve_none))` internal fast recomp ABI, fuzz-verified and rebuilt into a new pre-signed `librecomp.dylib`. |
| **M6** `M6_gpu_untile_and_1plus1_topology` | `bloodborne-runtime` | `BB_GPU_UNTILE` (default `1`) | GPU Compute texture untiling for large 2D Macro/Micro tiled textures + adaptive P-Core topology (`1+1` Tier-1 cap on 2P+4E iPhone Air; multi-P-Core budget on 4P+4E iPad Pro M2). |

---

## Deferred to v0.8.0

The following items are intentionally deferred out of `v0.7.0-dev` to keep this overhaul focused and rock-solid:

1. **MachBox Desktop Companion (`desktop/`) x86 L1–L4 Offline Recompilation Pipeline** — desktop UI/worker extensions remain out of scope for `v0.7.0-dev` (version strings and `cargo test` gates stay synced and green).
2. **Offline `MTLBinaryArchive` Shader Pack Distribution** — pre-compiled shader archive generation/distribution for cold-boot zero-hitch startup.
3. **Non-Bloodborne Container & Peripheral Features** — additional game runners, store discovery extensions, and companion tooling enhancements.
