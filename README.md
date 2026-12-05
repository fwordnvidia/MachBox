# macos-game-to-ios

**English** | **[简体中文](README_CN.md)**

> **Built on the shoulders of [`zorrobyte/macos-on-ios-public`](https://github.com/zorrobyte/macos-on-ios-public)** (MIT License). Upstream git commit history and copyright attribution are preserved in full.
>
> Unofficial open-source research project, not affiliated with or endorsed by Apple, Valve, Supergiant Games, CD PROJEKT, AMD, NVIDIA, Sony, Microsoft, or Nintendo. See [Legal & Safety](#legal-and-safety).

Run **native Apple-silicon macOS games & apps on iPad and iPhone** without modifying their source code or recompiling the game. Mach-O platform tags, dynamic library install names, and load paths are retargeted cleanly to iOS while macOS-only system frameworks (`AppKit`, `CoreGraphics`, `IOKit`, `AudioUnit`, `Carbon`, etc.) are bridged to iOS via `UIKit`, `Metal`, `MetalFX`, and `GameController`.

---

## Highlights & Enhancements Over Upstream

- **Unified `MacContainer` Launcher (`container/`)**:
  - Glassmorphic library launcher with **Gallery** & **Grid** modes, automatic `.icns` / asset icon extraction, ambient accent extraction, and adaptive **iPad + iPhone Landscape** layout with safe-area support.
  - Full **Bilingual UI (中文 / English)**: follows the iOS system language by default and includes an instant live language switcher in **Control Center → FPS & System → Language / 界面语言** as well as in the web dashboards.
  - Hardware **Gamepad & Keyboard navigation** alongside full multi-touch support.
- **Graphics & Display Pipeline (`shim/overrides/AppKit_MetalEnhancer.m`)**:
  - **MetalFX Spatial Upscaling + Native `MTLFXTemporalScaler` Passthrough**: automatically passes through native temporal upscaling in modern titles instead of double-scaling.
  - **Denoised AMD FidelityFX RCAS**: ported Contrast-Adaptive Sharpening paired with `FSR_RCAS_DENOISE` spike damping, low-contrast micro-noise gating, and clamp-first highlight limiting to restore crispness without amplifying smooth-gradient noise.
  - **3-Mode Auto HDR (EDR Inverse Tone-Mapping)**:
    - **NHDR**: preserves midtones ~1:1 while expanding highlights smoothly to display peak nits.
    - **Pumbo**: smooth shoulder expansion + black-floor protection + saturation compensation.
    - **BT.2446A**: perceptual log expansion + black-floor protection tuned for dark scenes & soft-EDR panels.
  - **2× Optical-Flow Frame Generation & Serial VSync Pacing**: luma optical-flow intermediate frame synthesis with static-UI anti-tear blending, monotonic CPU limiter, and `120 Hz` ProMotion pacing.
  - **External Display Support**: **TV-Only Console Dock** (1:1 external rendering with power-saving OLED blackout dock on device) and **Async HDR Mirror**.
  - **Real-Time PerfHUD (`AppKit_PerfHUD.m`)**: draggable floating glass HUD with FPS sparkline, render→output FPS, CPU/RAM bar, thermal state badge, and MetalFX/HDR pipeline readout.
- **Custom Multi-Touch Virtual Gamepad (`AppKit_InputOverlay.m`)**:
  - Full multi-touch virtual controller with **`L1 / L2 / L3`**, **`R1 / R2 / R3`**, **`Menu / Options`**, dual analog sticks, cross D-pad, and face buttons bridged into `GCController` extended gamepad profiles.
  - Switchable **Xbox (`ABXY`)**, **PlayStation (`✕○□△`)**, and **Nintendo Switch (`BAYX`)** layouts — updates virtual button glyphs, vendor profile reporting, and supports native physical Bluetooth/USB controllers via Apple's `GameController.framework`.
- **Zero-Xcode Workflow & Ecosystem**:
  - **On-device Mach-O self-signing (`container/selfsign.c`)** with imported `.p12` certificates.
  - **Cross-platform LAN Companion (`companion/maccontainer_companion.py` & `container/lan_import.m`)**: push `.zip` game packages, `.p12` certs, and graphics presets over Wi-Fi from macOS / Windows / Android browsers or CLI.
  - **Cloud / Folder Save Sync (`container/cloud_saves.m`)**: security-scoped iCloud Drive / Files folder bookmark sync before launch and on backgrounding.

### Proven Configurations

- **iPad Pro / iPhone Air / iPhone Pro (arm64, iOS/iPadOS 17+)**: *Hades II* (native MetalFX + denoised RCAS + Auto HDR + PS/Xbox/Switch virtual gamepad & physical DualSense), *Cyberpunk 2077* (from upstream), and `probe/` test harness.

---

## Prerequisites

- Apple Silicon Mac with Xcode installed and signed in to an Apple Developer account (`brew install xcodegen`).
- iPhone or iPad with Developer Mode enabled and paired (`xcrun devicectl list devices`).
- Native `arm64` macOS game or app you own (`lipo -archs <executable>` includes `arm64`).

> No jailbreak, no JIT, and no runtime debugger needed. Mono/JIT games (e.g. Unity Mono) are not supported; IL2CPP and native C/C++/Swift/Metal titles work.

---

## Quick Start

### 1. Configure Local Signing Environment (Never Committed)

```sh
cp env.local.sh.example env.local.sh
# Edit env.local.sh with your UDID, TEAM, IDENTITY, BUNDLE_PREFIX, and cache dir T
source env.local.sh
```

### 2. Create Provisioning Profile & Build `MacContainer.app`

```sh
tools/make_profile.sh "${BUNDLE_PREFIX}.maccontainer" \
  com.apple.developer.kernel.increased-memory-limit \
  com.apple.developer.kernel.extended-virtual-addressing

python3 tools/build_container.py \
  "$T/${BUNDLE_PREFIX}.maccontainer/MacContainer.app" \
  "${BUNDLE_PREFIX}.maccontainer" \
  --profile "$T/profiles/${BUNDLE_PREFIX}.maccontainer.mobileprovision"

xcrun devicectl device install app --device "$UDID" "$T/${BUNDLE_PREFIX}.maccontainer/MacContainer.app"
```

### 3. Pack a macOS Game & Push via Companion or `devicectl`

```sh
# Pack an arm64 macOS .app into a MacContainer package directory
python3 tools/pack_game.py "/path/to/MyGame.app" "$T/games/my_game" --unsigned

# Option A: Push wirelessly via LAN Companion Web UI (open http://127.0.0.1:18430)
python3 companion/maccontainer_companion.py web --open

# Option B: Direct standalone app conversion (upstream workflow)
tools/make_profile.sh "${BUNDLE_PREFIX}.mygame" com.apple.developer.kernel.increased-memory-limit
UDID="$UDID" CONVERT_ARGS="..." tools/run_app.sh "/path/to/MyGame.app" "${BUNDLE_PREFIX}.mygame"
```

### Running Unit Tests

```sh
python3 -m unittest discover -s tools -p 'test_*.py' -v
```

---

## How It Works

1. **Bundle Layout (`Mac/Contents/...`)**: iOS requires executables at bundle root and rejects root `Contents/`, so macOS app payloads live inside `Mac/Contents/...` with `NSBundle` & `libSystem` path hooks remapping bundle/resource queries and enforcing case-insensitive file lookup inside the container.
2. **Mach-O Retargeting (`tools/macho.py`, `tools/convert_app.py`, `tools/pack_game.py`)**: binaries are thinned to `arm64`, retagged to `PLATFORM_IOS` (`vtool`), framework/dylib load paths rewritten to `@rpath/libShim_*.dylib`, and re-signed.
3. **API Shims (`shim/overrides/`)**: missing macOS framework symbols are backed by `UIKit` / `Metal` / `AVFoundation` / `GameController` shims while identical iOS symbols are re-exported directly from system TBDs.
4. **Control Center & Shaders**: `AppKit_MetalEnhancer.m` intercepts `CAMetalLayer` / `MTLCommandBuffer` presentation via a single-owner serial queue, executing optional MetalFX Spatial upscaling, denoised RCAS sharpening, inverse tone-mapping Auto HDR, optical-flow 2× frame synthesis, and external display output cleanly.

---

## Acknowledgements & Open-Source Credits

This project would not exist without the work and open-source generosity of the following authors and communities:

- **Ross Fisher ([`zorrobyte/macos-on-ios-public`](https://github.com/zorrobyte/macos-on-ios-public))** — **Upstream Author & Core Foundation**. Designed and proved the original Mach-O iOS retagging pipeline, `gap.py` stub generation, reservation adapter, and UIKit-backed macOS shim architecture under the MIT License. All upstream attribution and commit history are preserved.
- **AMD GPUOpen & Timothy Lottes (`FidelityFX FSR 1.0 RCAS`)** — Our sharpening shader (`enh_rcas_sharpen`) ports FidelityFX RCAS contrast-adaptive weights and `FSR_RCAS_DENOISE` spike suppression (with an added low-contrast noise gate for compressed/dithered game textures).
- **Filippo Tarpini / Pumbo (`PumboAutoHDR` / `RenoDX`)** — Inspiration for the balanced **Pumbo** Auto HDR curve (smooth highlight shoulder expansion, black-floor preservation, and saturation compensation).
- **Lilium / EndlesslyFlowering (`lilium-reshade`) & ITU-R BT.2446 Method A** — Inspiration for the **BT.2446A** perceptual log-expansion inverse tone-mapping curve and low-headroom tone preservation.
- **RTX HDR / NHDR Community** — Curve characterization and reference measurements inspiring the neutral **NHDR** OLED/XDR expansion mode.
- **S2Arm** — Inspiration for the TV Console Dock UX and handheld graphics tuning ergonomics.
- **Moonlight iOS, Delta (Riley Testut), RetroArch (libretro), and SDL2** — Mobile multi-touch virtual controller ergonomics (`L1/L2/R1/R2`, `L3/R3`, dual-stick deadzones, and Xbox / PlayStation / Switch button conventions) bridged cleanly over Apple's **`GameController.framework`**.
- **Apple Inc.** — `Metal`, `MetalFX`, `GameController`, `CoreGraphics`, `AVFoundation`, `UIKit`, and `Xcode` developer tools.

If we missed any reference or contributor, please open an issue or PR and we will gladly credit them!

---

## Limits

- Native **Apple Silicon (`arm64`)** macOS binaries only; Intel x86_64 binaries and Windows executables are not supported.
- **No JIT**: Mono/JIT titles cannot run without jailbreak JIT; IL2CPP and native C/C++/Swift/Metal games work.
- Apps that reserve huge virtual memory ranges may require `--bounded-reservations`.
- Store-client, anti-tamper, and DRM checks are strictly out of scope.

---

## Legal and Safety

Not legal advice; the authors are not lawyers.

- **Your copies, your devices.** Convert only games and apps you own, install them only on devices you own, using your own Apple Developer account. Never install converted apps built by someone else.
- **No redistribution.** Do not share converted or re-signed apps, IPAs, or provisioning profiles; do not use enterprise certificates; do not submit converted apps to the App Store or TestFlight.
- **Platform rules.** Works strictly through Apple-issued development signing and granted entitlements; does not bypass code signing or jailbreak. You are responsible for complying with publisher EULAs and store terms.
- **Out of scope.** DRM, anti-tamper, license, and store-client bypasses are strictly rejected.
- **Trademarks.** Apple, macOS, iOS, iPadOS, iPad, iPhone, Metal, MetalFX, and Xcode are trademarks of Apple Inc.; Hades II of Supergiant Games; Cyberpunk 2077 of CD PROJEKT S.A.; PlayStation/DualSense of Sony Interactive Entertainment; Xbox of Microsoft; Nintendo Switch of Nintendo. Names are used solely to describe compatibility and controller layouts.
- **License.** MIT License ([LICENSE](LICENSE)) covers repository code only, never game assets or Apple software.
