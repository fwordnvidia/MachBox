<p align="center">
  <img src="assets/icon.png" width="108" height="108" alt="MachBox Logo" />
</p>

# MachBox

**English** | **[简体中文](README_CN.md)**

> **Built on the shoulders of [`zorrobyte/macos-on-ios-public`](https://github.com/zorrobyte/macos-on-ios-public)** (MIT License). Upstream git commit history and copyright attribution are preserved in full.
>
> Unofficial open-source research project, not affiliated with or endorsed by Apple, Valve, Supergiant Games, CD PROJEKT, AMD, NVIDIA, Sony, Microsoft, or Nintendo. See [Legal & Safety](#legal-and-safety).

Run **native Apple-silicon macOS games & cross-platform Windows indie games on iPad and iPhone** without jailbreaking. In **v0.4.0**, MachBox transitions into an **on-device dual-engine all-in-one handheld container** powered by the pure-Rust `crates/machbox-core` library:

- **Zero-PC On-Device Steam & Dual-Engine Execution**:
  - **ARM JIT-Free First (`L0`–`L2`)**: Native `arm64` macOS titles (via new-inode `.p12` atomic self-signing and `libMachBoxShim.dylib`), cross-platform L1 packages (`LÖVE`, `Godot`, `RPG Maker`, `Ren'Py`), and L2 `FNA`/`MonoGame`/`.NET IL` titles (pre-bundled host + `libfmod` `dllmap` + idle-charging in-process Mono AOT + 15s hysteresis LTPO thermal guard + cross-engine Unified HUD).
  - **x86 `Madeira` Fallback (`L4`)**: Isolated early-VA cold-boot dispatcher (`boot_dispatcher.c` + `madeira_bridge.h`) integrating [`willfaust/Madeira`](https://github.com/willfaust/Madeira) (`FEX + Wine + DXMT`) alongside `os_proc_available_memory()` IML gating, `csops` JIT probing, and a 6-stage crash blackbox.
- **MachBox Desktop Companion (`desktop/`, MIT)**: Optional wireless 7-day auto-resigning (deeply signing all `Frameworks/*.dylib` before the main bundle while keeping inner dylibs free of restricted entitlements), ARM + x86 Wine Prefix bidirectional Save Vault cold backup (`6`-layer anti-overwrite protection), and LAN push.
- **Dual-Track Licensing**: `crates/machbox-core` & `shim/` are dual-licensed under `MIT OR GPL-3.0-or-later`; `desktop/` remains pure `MIT`; `container/` (`MachBox.ipa`) is `GPL-3.0-or-later` with [MachBox Linking & Runtime Exceptions](LICENSE-MACHBOX-EXCEPTIONS.md).

## Dual-Channel Releases & Auto-Update

MachBox publishes two release tracks on GitHub Releases and includes built-in **channel selection + auto-update checks** in both the iOS Control Center and **MachBox Desktop (`5. Updates & Channels`)**:

| Channel | Tag Pattern | Target Audience | Default Behavior |
| :--- | :--- | :--- | :--- |
| **Stable (`Latest`)** | `v0.2.x` | Everyday play | Real-device verified core (MetalFX/RCAS, Auto HDR, Frame Gen, Virtual Pad, Zero-Xcode Importer, 7-Day Auto-Resign). Experimental 7.1 Spatial Audio, Core Haptics synthesis, and Inline Debanding default to `Off` (toggleable anytime). |
| **Early Access / Beta (`Pre-release`)** | `v0.3.x-beta.x` | Testers & early adopters | Enables Adaptive 7.1 Spatial Audio, Core Haptics Taptic synthesis, and Auto HDR Inline Debanding by default for field testing. |

---

## Highlights & Enhancements Over Upstream

- **Unified `MachBox` Launcher (`container/`)**:
  - Glassmorphic library launcher with **Gallery** & **Grid** modes, automatic `.icns` / asset icon extraction, ambient accent extraction, and adaptive **iPad + iPhone Landscape** layout with safe-area support.
  - Full **Bilingual UI (中文 / English)**: follows the iOS system language by default and includes an instant live language switcher in **Control Center → FPS & System → Language / 界面语言** as well as in the web dashboards.
  - Hardware **Gamepad & Keyboard navigation** alongside full multi-touch support.
- **Graphics & Display Pipeline (`shim/overrides/AppKit_MetalEnhancer.m`)**:
  - **MetalFX Spatial Upscaling + Native `MTLFXTemporalScaler` Passthrough**: automatically passes through native temporal upscaling in modern titles instead of double-scaling.
  - **Denoised AMD FidelityFX RCAS**: ported Contrast-Adaptive Sharpening paired with `FSR_RCAS_DENOISE` spike damping, low-contrast micro-noise gating, and clamp-first highlight limiting to restore crispness without amplifying smooth-gradient noise.
  - **3-Mode Auto HDR (EDR Inverse Tone-Mapping) + Inline Debanding**:
    - **NHDR**: preserves midtones ~1:1 while expanding highlights smoothly to display peak nits.
    - **Pumbo**: smooth shoulder expansion + black-floor protection + saturation compensation.
    - **BT.2446A**: perceptual log expansion + black-floor protection tuned for dark scenes & soft-EDR panels.
    - **Zero-VRAM Inline Debanding (`Off / Low / Medium`)**: fused inside `enh_autohdr_present` & `enh_autohdr_mirror_fit` (0 extra render target), smoothing 8-bit shadow/fog staircase banding via symmetric edge-aware 4-tap sampling + OLED true-black-safe IGN micro-dither before HDR stretching (auto-bypasses native 10/16-bit HDR & SDR).
  - **2× Optical-Flow Frame Generation & Serial VSync Pacing**: luma optical-flow intermediate frame synthesis with static-UI anti-tear blending, monotonic CPU limiter, and `120 Hz` ProMotion pacing.
  - **External Display Support**: **TV-Only Console Dock** (1:1 external rendering with power-saving OLED blackout dock on device) and **Async HDR Mirror**.
  - **Adaptive 7.1 & Spatial Audio Pipeline (`CoreAudio.m`, `AudioUnit.m`, `AudioPipelineCore.h`)**:
    - Reports an adaptive virtual 7.1 output device (`MachBox 7.1 Audio` when enabled; `2.0 Stereo` when Off) so native surround engines (FMOD / Wwise / SDL2 / Unreal) output true 5.1/7.1 PCM.
    - **Surround Silence Hysteresis Detector**: catches 8-channel games that only drive `L/R` (keeps stereo music/dialogue clean via phase-safe `Stereo AmbienceBed` or 2.0 passthrough without artificial matrix artifacts).
    - **Automatic Output Routing**: **AirPods / Headphones** feed Apple's native `AUSpatialMixer` (`AmbienceBed`) with iOS 18+ **Personalized HRTF** & toggleable **Head Tracking**; **HDMI / USB-C Multichannel TVs** bypass HRTF via `RouteChange` hot-swap for lossless, zero-latency **5.1 / 7.1 LPCM passthrough**.
    - **Low Latency & Anti-HFP Protection**: declares **`LSSupportsGameMode`** alongside `GCSupportsGameMode` to halve AirPods wireless latency, and locks `AVAudioSession` strictly to A2DP Playback (refusing RemoteIO mic input) to prevent accidental 16 kHz HFP degradation.
  - **Real-Time PerfHUD (`AppKit_PerfHUD.m`)**: draggable floating glass HUD with FPS sparkline, render→output FPS, CPU/RAM bar, thermal state badge, and MetalFX/HDR pipeline readout.
- **Custom Multi-Touch Virtual Gamepad & Core Haptics (`AppKit_InputOverlay.m`, `AppKit_HapticsEngine.m`, `HapticsCore.h`)**:
  - Full multi-touch virtual controller with **`L1 / L2 / L3`**, **`R1 / R2 / R3`**, **`Menu / Options`**, dual analog sticks, cross D-pad, and face buttons bridged into `GCController` extended gamepad profiles.
  - Switchable **Xbox (`ABXY`)**, **PlayStation (`✕○□△`)**, and **Nintendo Switch (`BAYX`)** layouts — updates virtual button glyphs, vendor profile reporting, and supports native physical Bluetooth/USB controllers via Apple's `GameController.framework`.
  - **Singleton `CHHapticEngine` Taptic Synthesizer (iPhone)**: hooks virtual `GCController.haptics` (`Default / LeftHandle / RightHandle / Triggers`), synthesizing dual-motor rumble as a **low-sharpness Continuous rumble bed (Left) + high-sharpness Transient texture (Right)** without hijacking physical DualSense/Xbox/iPad controllers; upgrades shoulder/trigger micro-haptics; supports local `(L, R)` `.ahap` fingerprint remapping; and includes a **button-gated SNR Audio Transient Detector** fallback (`AudioUnit.m`) for titles lacking rumble support.
- **Zero-Xcode Workflow, Desktop App & Store Ecosystem**:
  - **MachBox Desktop (`desktop/` — Tauri 2.0 Native App for macOS `.dmg` & Windows `.exe`)**:
    - **Free Apple ID Interactive Setup (S2Arm-inspired Visual Guide)**: guides users through USB Developer Mode activation, `Settings → General → VPN & Device Management` trust steps, `increased-memory-limit` (`IML`) verification, and silent `.p12` sync into on-device `selfsign.c`.
    - **7-Day Auto-Resign Tray Daemon (`tools/auto_resign.py`)**: monitors CMS `.mobileprovision` expiry and triggers automatic renewal on **USB plug-in** or **Same-LAN Wi-Fi** (compatible with Xcode, Sideloadly, and LAN `.p12` sync).
    - **Windows / Cross-Platform macOS ARM64 Fetcher (`tools/store_fetcher.py`)**: checks Steam / Epic macOS support, downloads macOS depots via user-authenticated `DepotDownloader` / `SteamCMD` / `Legendary`, verifies `arm64` Mach-O slices automatically, and runs the Zero-Xcode packager.
  - **100% Pure-Python Zero-Xcode Game Packager (`tools/macho.py`, `tools/stub_emitter.py`, `tools/pack_game.py`)**: performs Mach-O slicing (`arm64`), iOS platform retagging, `MH_EXECUTE -> MH_DYLIB` conversion, load-command rewriting, offline iOS SDK symbol gap analysis (`tools/ios_sdk_index.txt.xz` + `tools/base_shims.json`), and dynamic ARM64 stub dylib synthesis (`MCStubObject`) directly in Python — zero `clang`, `otool`, `lipo`, `vtool`, or Xcode needed to pack games on macOS, Windows, or Linux!
  - **Steam & Epic / Heroic One-Click Import (`tools/store_discovery.py`, `companion/maccontainer_companion.py`)**: automatically discovers installed Steam (`libraryfolders.vdf`, `appmanifest_*.acf`), Epic Games Launcher (`.item` / `LauncherInstalled.dat`), and Heroic / Legendary (`installed.json`) macOS libraries, checks `arm64` / Universal compatibility, grabs box-art covers, packs with zero Xcode, and streams ZIP64 packages wirelessly to `MachBox` (or exports standalone `.zip`s). Double-click launchers included (`launch_mac.command`, `launch_windows.bat`).
  - **On-device Mach-O self-signing (`container/selfsign.c`)** with imported `.p12` certificates and **ZIP64 streaming unpacker (`MCExtractZip`)**.
  - **GitHub Actions CI & Prebuilt IPAs (`.github/workflows/`)**: builds unsigned `MachBox-iPad.ipa`, `MachBox-iPhone.ipa` (AltStore / SideStore / LiveContainer ready), `MachBox-Universal-Shims.zip`, and `MachBox-Companion.zip`.
  - **Cloud / Folder Save Sync (`container/cloud_saves.m`)**: security-scoped iCloud Drive / Files folder bookmark sync before launch and on backgrounding.

### Proven Configurations

- **iPad Pro / iPhone Air / iPhone Pro (arm64, iOS/iPadOS 17+)**: *Hades II* (native MetalFX + denoised RCAS + Auto HDR + PS/Xbox/Switch virtual gamepad & physical DualSense), *Cyberpunk 2077* (from upstream), and `probe/` test harness.

---

## Prerequisites

### End-Users (Sideloading + Zero-Xcode Game Packing)
- **GitHub Releases / CI** provides unsigned `MachBox-iPad.ipa` / `MachBox-iPhone.ipa` (install via AltStore, SideStore, or LiveContainer) and `MachBox-Companion.zip`.
- **No Xcode required** to convert and push macOS `.app` / Steam / Epic games — Python 3 stdlib only (`companion/launch_mac.command` on macOS or `companion/launch_windows.bat` on Windows).
- An owned **native `arm64` or Universal (`x86_64 + arm64`)** macOS game or app.

### Building `MachBox` From Source
- Apple Silicon Mac with Xcode installed and signed in to an Apple Developer account (`brew install xcodegen`).
- iPhone or iPad with Developer Mode enabled and paired (`xcrun devicectl list devices`).

> No jailbreak, no JIT, and no runtime debugger needed. Mono/JIT games (e.g. Unity Mono) are not supported; IL2CPP and native C/C++/Swift/Metal titles work.

---

## Quick Start

### Option A: Zero-Xcode Companion (Steam & Epic 1-Click Import)

```sh
# 1. Start the bilingual Web UI (opens http://127.0.0.1:18430)
python3 companion/maccontainer_companion.py web --open
# On Windows, double-click companion/launch_windows.bat

# 2. Or use the CLI to scan Steam/Epic libraries and 1-click import:
python3 companion/maccontainer_companion.py scan --compatible-only
python3 companion/maccontainer_companion.py import-store --ipad 192.168.1.50:18420 --game "Hades II"

# 3. Pack any .app without Xcode into a portable directory or ZIP64 archive:
python3 tools/pack_game.py "/path/to/MyGame.app" "./out/my_game" --unsigned --no-xcode --zip "./out/my_game.zip"
```

### Option B: Build & Sign Container From Source (Xcode)

#### 1. Configure Local Signing Environment (Never Committed)

```sh
cp env.local.sh.example env.local.sh
# Edit env.local.sh with your UDID, TEAM, IDENTITY, BUNDLE_PREFIX, and cache dir T
source env.local.sh
```

#### 2. Create Provisioning Profile & Build `MacContainer.app` / `.ipa`

```sh
tools/make_profile.sh "${BUNDLE_PREFIX}.maccontainer" \
  com.apple.developer.kernel.increased-memory-limit \
  com.apple.developer.kernel.extended-virtual-addressing

python3 tools/build_container.py \
  "$T/${BUNDLE_PREFIX}.maccontainer/MacContainer.app" \
  "${BUNDLE_PREFIX}.maccontainer" \
  --profile "$T/profiles/${BUNDLE_PREFIX}.maccontainer.mobileprovision"

# Or build an unsigned sideloadable .ipa (iPad or iPhone landscape):
python3 tools/build_container.py build/MacContainer.app com.macosgametoios.maccontainer --unsigned --ipa build/MacContainer-iPad.ipa
python3 tools/build_container.py build/MacContainer_iPhone.app com.macosgametoios.maccontainer --unsigned --iphone --ipa build/MacContainer-iPhone.ipa

xcrun devicectl device install app --device "$UDID" "$T/${BUNDLE_PREFIX}.maccontainer/MacContainer.app"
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

## 致谢与开源引用 / Acknowledgments & Upstream Projects

MachBox stands on the shoulders of many open-source authors, researchers, and gaming communities. Module-level license isolation is documented in [LICENSE-THIRD-PARTY.md](LICENSE-THIRD-PARTY.md) and [LICENSE-MACHBOX-EXCEPTIONS.md](LICENSE-MACHBOX-EXCEPTIONS.md), and full third-party license texts ship inside `Payload/MacContainer.app/LICENSES/`.

> **Isolation Note / 隔离说明**: Projects listed under `BOOT_MODE_BB` are **not bundled** inside `MachBox.ipa`; they describe the external runner ABI (`Documents/Runners/Bloodborne/`) integrated on user-owned devices, preserving strict compile-time and binary license isolation (`otool -L` = 0 engine/shim hard-links).

### 1. macOS-on-iOS Container Foundation / 容器基座与早期探索

| Project / 项目 | Authors / Orgs | Source | Role in MachBox | License |
| :--- | :--- | :--- | :--- | :--- |
| **macos-on-ios-public** | Ross Fisher | [`zorrobyte/macos-on-ios-public`](https://github.com/zorrobyte/macos-on-ios-public) | Original Mach-O iOS platform retagging pipeline, `gap.py` stub generation, VA reservation adapter, and UIKit-backed macOS shim foundation | MIT |

### 2. Windows x86_64 & Graphics Pipeline (Madeira Ecosystem) / Windows 转译与图形管线

| Project / 项目 | Authors / Orgs | Source | Role in MachBox | License |
| :--- | :--- | :--- | :--- | :--- |
| **Madeira** | Will Faust & contributors (incl. `thebcd69/bcd-games`, Jfishin, `125hz`) | [`willfaust/Madeira`](https://github.com/willfaust/Madeira) | `BOOT_MODE_X86` engine (`upstream/madeira` submodule, Wine + FEX + DXMT + DXVK + vkd3d-proton + Mesa + FFmpeg + GnuTLS + RPPairing bridge) | GPL-3.0-or-later + Madeira Converter Exception v1 |
| **Wine** | Wine Project (Alexandre Julliard et al.) | [winehq.org](https://www.winehq.org/) | Windows API & `ntdll` / `wineserver` / `win32u` layer adapted by Madeira for iOS ARM64EC | LGPL-2.1-or-later (GPL-3.0-or-later fork) |
| **FEX-Emu** | FEX-Emu Contributors (Ryan Houdek et al.) | [`FEX-Emu/FEX`](https://github.com/FEX-Emu/FEX) | x86 / x86_64 → ARM64 JIT emulator (bundles `rpmalloc` [0BSD], `{fmt}` [MIT], `xxHash` [BSD-2-Clause], Berkeley SoftFloat 3e [BSD-3-Clause]) | MIT (fork mods GPL-3.0-or-later) |
| **DXMT** | `3Shain` & contributors; D3D9/DXSO frontend by David Acevedo | [`3Shain/dxmt`](https://github.com/3Shain/dxmt) · [`dacevedo12/dxmt`](https://github.com/dacevedo12/dxmt) | Direct3D 11 / D3D9 → Metal translation layer (`dxmt/external/nvapi` headers [MIT]) | MIT / LGPL-2.1-or-later (D3D9/DXSO) |
| **MoltenVK & SPIRV-Cross** | Khronos Group | [`KhronosGroup/MoltenVK`](https://github.com/KhronosGroup/MoltenVK) · [`KhronosGroup/SPIRV-Cross`](https://github.com/KhronosGroup/SPIRV-Cross) | Vulkan → Metal runtime (`v1.4.2`) & shader cross-compilation (`SPIRV-Tools`, `cereal`) | Apache-2.0 / BSD-3-Clause |
| **DXVK & vkd3d-proton** | Philip Rebohle, Joshua Ashton, Hans-Kristian Arntzen et al. | [`doitsujin/dxvk`](https://github.com/doitsujin/dxvk) · [`HansKristian-Work/vkd3d-proton`](https://github.com/HansKristian-Work/vkd3d-proton) | Optional D3D10/D3D11/DXGI & D3D12 → Vulkan translation (`dxbc-spirv` [MIT], `dxil-spirv` [MIT], `libdisplay-info` [MIT]) | zlib (`DXVK`) / LGPL-2.1-or-later (`vkd3d-proton`) |
| **Mesa / FFmpeg / GnuTLS / Supporting C Libs** | Mesa, FFmpeg, GNU/FSF, Igor Pavlov, Meta, Daniel Veillard, Google Noto | [mesa3d.org](https://www.mesa3d.org/) · [ffmpeg.org](https://ffmpeg.org/) · [`notofonts/noto-cjk`](https://github.com/notofonts/noto-cjk) | OSMesa/Zink OpenGL, audio/container codecs (`7.1.5`), TLS/crypto (`3.8.9`, GMP/Nettle), LuaJIT 2.1 [MIT], Zstandard [BSD-3-Clause], libxml2/libxslt [MIT], Noto Sans JP [OFL-1.1] | MIT / LGPL-2.1+ / LGPL-3.0+ / BSD / OFL-1.1 |

### 3. iOS On-Device JIT & Remote Pairing / iOS 端侧 JIT 激活与配对

| Project / 项目 | Authors / Orgs | Source | Role in MachBox | License |
| :--- | :--- | :--- | :--- | :--- |
| **StikJIT / StikDebug** | Mattias Jansson, Dan Perks & contributors | [`StikDebug/StikJIT`](https://github.com/StikDebug/StikJIT) · [`StikDebug/StikDebug`](https://github.com/StikDebug/StikDebug) | Embedded iOS 26/27 RSD JIT activation helper (`MachBoxJITHelper.appex`, `StikJIT.xcframework` v1.9.0) & external JIT compatibility | MPL-2.0 |
| **idevice** | Jackson Coxson | [`jkcoxson/idevice`](https://github.com/jkcoxson/idevice) | Rust lockdown / RSD / remote-pairing protocol library (`0.1.68`) powering on-device JIT & pairing | MIT |
| **isideload** | `nab138` & crate authors | `isideload` `0.4.4` (crates.io; full notices in `LICENSES-rppairing-crates.txt`) | On-device Apple ID developer session & provisioning refresh dependencies in `libMadeiraRPPairing.dylib` | MIT (deps: MIT/Apache-2.0/BSD/ISC/Zlib/LGPL-2.1+) |

### 4. External `BOOT_MODE_BB` Recompilation & PS4/Metal Runtime Ecosystem / 外置静态重编译与 PS4 生态

| Project / 项目 | Authors / Orgs | Source | Role in MachBox | License |
| :--- | :--- | :--- | :--- | :--- |
| **bloodborne-native** (`bloodborne-runtime`, `bbcpu`, `bloodborne-recomp`) | `bloodborne-native` Contributors | [`bloodborne-native/bloodborne-runtime`](https://github.com/bloodborne-native/bloodborne-runtime) · [`bloodborne-native/bbcpu`](https://github.com/bloodborne-native/bbcpu) · [`bloodborne-native/bloodborne-recomp`](https://github.com/bloodborne-native/bloodborne-recomp) | External sandboxed `BOOT_MODE_BB` PS4-to-macOS/iOS static recompiled runner (`Documents/Runners/Bloodborne/`, Stage 2C.4 ABI v4) | GPL-2.0-or-later (`runtime`) / MPL-2.0 (`bbcpu`; `zyantific/zydis` MIT) |
| **shadPS4 & Sirit** | shadPS4 Team | [`shadps4-emu/shadPS4`](https://github.com/shadps4-emu/shadPS4) · [`shadps4-emu/sirit`](https://github.com/shadps4-emu/sirit) | PS4 GPU `video_core`, `buffer_cache`, SPIR-V assembler, and shader recompiler foundation inside `bloodborne-runtime` | GPL-2.0-or-later |
| **bbport & macOS/ARM Port Lineage** | `deadinside28`, `Huax-1839`, `Wooloomooloo2`, `Supermedo`, `bmy`, `MaSieS4Fun`, `ducvd89`, `droogie` | [`deadinside28/bloodborne_pc`](https://github.com/deadinside28/bloodborne_pc) · [`Huax-1839/bloodborne-macos`](https://github.com/Huax-1839/bloodborne-macos) · [`Wooloomooloo2/bloodborne_mac_port`](https://github.com/Wooloomooloo2/bloodborne_mac_port) · [`bmy/bbport-mac`](https://github.com/bmy/bbport-mac) | Original PS4 loader/hooks, Metal backend & tessellation/shader conversion, Retina HUD, portable SRT walker, and online host (`droogie/bbhost` [GPL-3.0-or-later]) | GPL-2.0-or-later / GPL-3.0-or-later |
| **FSR-Vulkan, Dear ImGui, LibAtrac9 & SDL3** | `FireBurn`, AMD FidelityFX, Omar Cornut, `Thealexbarney`, Sam Lantinga / SDL | [`FireBurn/FSR-Vulkan`](https://github.com/FireBurn/FSR-Vulkan) · [`ocornut/imgui`](https://github.com/ocornut/imgui) · [`Thealexbarney/LibAtrac9`](https://github.com/Thealexbarney/LibAtrac9) · [`libsdl-org/SDL`](https://github.com/libsdl-org/SDL) | Upscaling integration, in-engine diagnostic overlay, PS4 ATRAC9 audio decoding, and SDL3 runtime support inside external `bloodborne-runtime` | MIT / zlib (`SDL3`) |

### 5. Touch Input, HDR/Sharpening/Audio, Protocol References & Ecosystem / 触控、画质、协议与生态参考

| Project / 项目 | Authors / Orgs | Source | Role in MachBox | License |
| :--- | :--- | :--- | :--- | :--- |
| **Moonlight iOS** | Cameron Gutman & Moonlight Project | [`moonlight-stream/moonlight-ios`](https://github.com/moonlight-stream/moonlight-ios) | Relative & absolute multi-touch mouse state machines (`container/moonlight_absolute_touch_handler.*`, `moonlight_relative_touch_handler.*`) | GPL-3.0-or-later |
| **AMD FidelityFX FSR 1.0 RCAS** | AMD GPUOpen & Timothy Lottes | [`GPUOpen-Effects/FidelityFX-FSR`](https://github.com/GPUOpen-Effects/FidelityFX-FSR) | Contrast-adaptive sharpening & spike suppression (`enh_rcas_sharpen`) | MIT |
| **PumboAutoHDR, Lilium & NHDR / BT.2446** | Filippo Tarpini (`Filoppi`), `EndlesslyFlowering` (Lilium), ITU-R | [`Filoppi/PumboAutoHDR`](https://github.com/Filoppi/PumboAutoHDR) · `lilium-reshade` · ITU-R `BT.2446` | Auto-HDR inverse tone-mapping curves (`NHDR`, `Pumbo`, `BT.2446A`) across `shim/` and Unified HUD | MIT / Open Standards |
| **mpv (`deband`) & ReShade (`Deband.fx`)** | mpv & ReShade Contributors | [`mpv-player/mpv`](https://github.com/mpv-player/mpv) | Zero-VRAM symmetric edge-aware 4-tap inline debanding & OLED-safe IGN micro-dither | LGPL-2.1+ / MIT |
| **SteamKit2 & SteamDatabase/Protobufs** | SteamRE Contributors & SteamDB | [`SteamRE/SteamKit`](https://github.com/SteamRE/SteamKit) · [`SteamDatabase/Protobufs`](https://github.com/SteamDatabase/Protobufs) | Clean-room CM WebSocket framing & Unified Service protobuf schema references for pure-Rust `crates/machbox-core` | LGPL-2.1 / MIT (protocol ref) |
| **DepotDownloader, SteamCMD, Legendary & Heroic** | SteamRE, Valve, `derrod`, Heroic | [`SteamRE/DepotDownloader`](https://github.com/SteamRE/DepotDownloader) · [`derrod/legendary`](https://github.com/derrod/legendary) · [Heroic](https://heroicgameslauncher.com/) | Desktop companion store manifest/depot discovery & macOS ARM64 fetching workflows | GPL-2.0 / GPL-3.0 |
| **FNA, Mono & Companion Tooling** | Ethan Lee (`FNA-XNA`), Mono, Tauri, Riley Testut, `libimobiledevice`, Apple Inc. | [`FNA-XNA/FNA`](https://github.com/FNA-XNA/FNA) · [`tauri-apps/tauri`](https://github.com/tauri-apps/tauri) · [`SideStore/SideStore`](https://github.com/SideStore/SideStore) · [`libimobiledevice`](https://github.com/libimobiledevice) | L2 FNA/MonoGame runtime compatibility, Tauri 2.0 desktop shell, 7-day sideloading/IML onboarding (`SideStore`, `AltStore`, `Sideloadly`, `S2Arm`, `Delta`, `RetroArch`, `pymobiledevice3`), ITU-R `BS.775-3` surround fold, and Apple `Metal` / `MetalFX` / `CoreHaptics` / `GameController` / `AudioToolbox` frameworks | Ms-PL / MIT / Apache-2.0 / GPL |

If we missed any reference, paper, or contributor, please open an issue or PR and we will gladly credit them!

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
