<p align="center">
  <img src="assets/icon.png" width="108" height="108" alt="MachBox Logo" />
</p>

# MachBox

**English** | **[简体中文](README_CN.md)**

> **Built on the shoulders of the open-source community:**
> - **macOS-on-iOS Foundation**: [`zorrobyte/macos-on-ios-public`](https://github.com/zorrobyte/macos-on-ios-public) (Ross Fisher, MIT) — Mach-O platform retagging, missing-symbol shimming, and UIKit host architecture.
> - **Windows x86_64 Compatibility**: [`willfaust/Madeira`](https://github.com/willfaust/Madeira) — integrating **Wine**, [`FEX-Emu`](https://github.com/FEX-Emu/FEX), [`DXMT`](https://github.com/3Shain/dxmt), [`MoltenVK`](https://github.com/KhronosGroup/MoltenVK), [`DXVK`](https://github.com/doitsujin/dxvk), and [`vkd3d-proton`](https://github.com/HansKristian-Work/vkd3d-proton).
> - **On-Device Steam & Store Workflows**: [`SteamRE/SteamKit`](https://github.com/SteamRE/SteamKit), [`SteamDatabase/Protobufs`](https://github.com/SteamDatabase/Protobufs), [`SteamRE/DepotDownloader`](https://github.com/SteamRE/DepotDownloader), Madeira's Steam workflow, plus [`derrod/legendary`](https://github.com/derrod/legendary) and [Heroic](https://heroicgameslauncher.com/).
> - **External *Bloodborne* Runner Ecosystem** *(user-supplied in sandbox only, never bundled in the IPA)*: [`bloodborne-native/bloodborne-runtime`](https://github.com/bloodborne-native/bloodborne-runtime), [`bloodborne-native/bbcpu`](https://github.com/bloodborne-native/bbcpu), [`bloodborne-native/bloodborne-recomp`](https://github.com/bloodborne-native/bloodborne-recomp), [`shadps4-emu/shadPS4`](https://github.com/shadps4-emu/shadPS4), [`deadinside28/bloodborne_pc`](https://github.com/deadinside28/bloodborne_pc) (`bbport`), and community ports ([`Huax-1839/bloodborne-macos`](https://github.com/Huax-1839/bloodborne-macos), [`Wooloomooloo2/bloodborne_mac_port`](https://github.com/Wooloomooloo2/bloodborne_mac_port), [`Supermedo/bloodborne_pc`](https://github.com/Supermedo/bloodborne_pc), [`bmy/bbport-mac`](https://github.com/bmy/bbport-mac), [`MaSieS4Fun/ARM_bloodborne_pc`](https://github.com/MaSieS4Fun/ARM_bloodborne_pc), [`ducvd89/Bloodborne-Android`](https://github.com/ducvd89/Bloodborne-Android), [`droogie/bbhost`](https://github.com/droogie/bbhost)).
> - **iOS JIT, Controls, Graphics & Companion Ecosystem**: [`StikJIT`](https://github.com/StikDebug/StikJIT) / [`StikDebug`](https://github.com/StikDebug/StikDebug), [`jkcoxson/idevice`](https://github.com/jkcoxson/idevice), [`Moonlight iOS`](https://github.com/moonlight-stream/moonlight-ios), [`AMD FidelityFX FSR`](https://github.com/GPUOpen-Effects/FidelityFX-FSR), [`PumboAutoHDR`](https://github.com/Filoppi/PumboAutoHDR), [`mpv`](https://github.com/mpv-player/mpv), [`FNA`](https://github.com/FNA-XNA/FNA), [`Tauri`](https://github.com/tauri-apps/tauri), [`SideStore`](https://github.com/SideStore/SideStore) / AltStore, and S2Arm.
>
> Unofficial open-source research project, not affiliated with or endorsed by Apple, Valve, Supergiant Games, CD PROJEKT, FromSoftware, Sony, Microsoft, Nintendo, AMD, or NVIDIA. See [Legal, Safety & Licensing](#legal-safety--licensing).

**MachBox** lets you run **native Apple Silicon macOS games**, **Windows x86_64 PC games**, and **external static-recompiled runners** on your iPhone or iPad without jailbreaking — complete with a built-in Steam downloader, an iOS Control Center HUD, and a desktop companion app.

---

## What You Can Do

- **Play Native Apple Silicon macOS Games (No Jailbreak, No JIT)**: Run native macOS games (including Unity IL2CPP, LÖVE, Godot, RPG Maker, Ren'Py, and FNA/MonoGame titles) directly on iPhone and iPad with zero debugger attachment required.
- **Play Windows x86_64 PC Games (With JIT)**: Launch Windows games directly inside the container via the integrated Madeira compatibility layer (Wine + FEX-Emu + DXMT/DXVK/MoltenVK) using built-in StikJIT or StikDebug.
- **Download & Install Steam Games Directly on iPhone/iPad**: Sign in via Steam QR code or credentials right inside the app, browse your library, claim free titles, download depots, and automatically repack and self-sign compatible games on-device — no PC required.
- **External Runner Support (*Bloodborne*, Sandbox-Only)**: Supports loading an external user-provided *Bloodborne* static-recompiled runner placed in the app's sandbox folder, keeping the main app clean and strictly isolated. The sandbox bridge now speaks **C ABI v5** (`19` `bb_machbox_*` entry points), installs staged `.machbox-new` runners atomically on boot, and auto-handshakes the 16 MiB dual-mapped TXM **HYBRID JIT** pool with a silent static fallback on timeout.
- **Redesigned Right-Side Glass HUD Drawer**: A `372 pt` translucent drawer slides in from the right (collapsed to a draggable capsule), leaving the live 3D scene visible on the left. A sticky header keeps the title, thermal pill, telemetry strip and engine-specific tabs visible while scrolling; host-owned input routing and a `TP-L` / `TP-R` virtual pad replace the in-engine ImGui input.
- **ProMotion 24 FPS Steady Bin & Golden Defaults**: The frame-rate control offers `24 | 30 | 60 | Unlimited` (`24` = `120 Hz ÷ 5 = 41.67 ms` steady bin). Fresh installs default to **24 FPS on iPhone** and **60 FPS on iPad**, with **full `model_lod = 0`** so near-camera character geometry is never clipped at `360p`, plus non-asset `low_physics`.
- **Handheld Graphics, Audio, Haptics & Controls**:
  - **Graphics & External Display**: MetalFX spatial/temporal upscaling, denoised RCAS sharpening, 3-mode Auto HDR (NHDR / Pumbo / BT.2446A), zero-VRAM debanding, 2× optical-flow frame generation, and TV-Only external display dock / HDR mirror.
  - **Audio & Haptics**: Adaptive 7.1 Spatial Audio (Personalized HRTF on AirPods, lossless 5.1/7.1 LPCM passthrough on HDMI/USB-C) and dual-motor iPhone Taptic Engine haptics synthesis with audio fallback.
  - **Unified Controls & HUD**: Built-in Control Center overlay (`Home` / swipe), customizable multi-touch virtual gamepad (Xbox / PlayStation / Switch layouts), physical Bluetooth/USB controllers, and full keyboard/mouse support.
- **Optional MachBox Desktop Companion (macOS & Windows)**: One-click local Steam/Epic game import without Xcode, wireless 7-day auto-resigning for free Apple IDs, and bidirectional Save Vault backups.

---

## Quick Start & Requirements

### For End-Users

1. **Get MachBox**: Download the latest unsigned universal `.ipa` from [GitHub Releases](https://github.com/fwordnvidia/MachBox/releases) (or build from source below).
2. **Sideload**: Install it on your iPhone or iPad using **AltStore**, **SideStore**, **Sideloadly**, or **MachBox Desktop** with your Apple ID.
3. **Enable JIT (Windows x86_64 & External Runners Only)**: Native Apple Silicon games work out of the box without JIT. For Windows games or external runners, pair with **StikDebug / Built-in StikJIT** (with LocalDevVPN).
4. **Add Games**:
   - **On-Device**: Open the built-in **Steam** tab to sign in, download, and install games directly on your device.
   - **From PC/Mac**: Use **MachBox Desktop** or the companion CLI to scan local Steam/Epic/Heroic libraries and push them wirelessly.

### Requirements

- **Device**: iPhone or iPad running iOS/iPadOS 17+ (iOS 26+ recommended for full Madeira x86_64 & remote-pairing features).
- **Games**: Legally owned macOS (`arm64` / Universal) or Windows (`x86` / `x86_64`) titles.
- **Building from source**: Apple Silicon Mac with Xcode installed (`brew install xcodegen`) and a paired iOS/iPadOS device in Developer Mode.

### Release Channels

| Channel | Tag Pattern | Target Audience | Default Behavior |
| :--- | :--- | :--- | :--- |
| **Stable (`Latest`)** | `v0.8.x` | Everyday play | Pure-static *Bloodborne* AOT (`NoteReuse` 16-seg, 32K Dedup V2 + 48 KiB churn bypass, fused AMD CAS, 23/26 NEON HLE, `.mbsc` warmup, `QoS=0` default & `>=4P` parallel texture helper), DXMT 4 MiB double-slot async readback (`-42.8%` wait), persistent Steam Cloud status bar (`6.5s` coalescing) + CoreHaptics lockless suspend guard, on-device L1/L2 zero-JIT runners (Love2D 12.0 / Godot 4.6.3 / FNA 26.12 `.NET 8`), Tauri 2.0 desktop offline inspectors, and `23/23` `machbox_doctor.py` gates. See [`docs/RELEASE_NOTES_v0.8.0.md`](docs/RELEASE_NOTES_v0.8.0.md). |
| **Beta (`Pre-release`)** | `v0.5.x-beta.x` | Early testers | Previews upcoming graphics/audio pipeline tuning and store/engine compatibility fixes. |

---

## Technical Architecture & Implementation Details

<details>
<summary>Expand for full v0.5.0 architecture, memory/signing specs, companion commands, and build instructions</summary>

### 1. Four-Mode On-Demand `dlopen` Container Isolation

MachBox isolates incompatible runtimes behind POSIX `dlopen` boundaries so the main `MacContainer` binary keeps zero hard links (`otool -L`) to engines or shims:

- **`BOOT_MODE_LAUNCHER`**: Reserves the low-address early VA window (`[0x140000000, 0x188000000)`) on startup so same-PID launches can either hand it off cleanly to Madeira x86_64 or release it via `MCReleaseHostEarlyVA()` before booting ARM64.
- **`BOOT_MODE_ARM` (Zero-JIT `L0`–`L2`)**: Loads `libMachBoxShim.dylib` on demand (`UIKit` / `Metal` / `MetalFX` / `GameController` shims), running native `arm64` macOS binaries (`L0`), cross-platform engines (`L1`: LÖVE, Godot, RPG Maker, Ren'Py), and `FNA`/`MonoGame`/`.NET IL` (`L2`, with `libfmod` `dllmap`, idle-charging Mono AOT, and 15s hysteresis LTPO thermal guard).
- **`BOOT_MODE_X86` (Madeira `L4`)**: Cold-boots `willfaust/Madeira` (`FEX-Emu + Wine + DXMT / DXVK / MoltenVK`) with `os_proc_available_memory()` IML gating, `csops` JIT probing, pre-launch dead loopback proxy sanitization (`127.0.0.1:<port>` reachability check for `HTTP_PROXY`/`HTTPS_PROXY` and Wine `user.reg`), and a 6-stage crash blackbox. Output adds **MetalFX Spatial** Retina upscaling, 3-step RCAS sharpening, 32-bit 10-bit EDR Auto-HDR and an absolute-clock frame cap; adaptive `MADEIRA_EXE_WINDOW_MB` low-address reservation and an in-process offline Steam interface bridge extend large-Win64 support.
- **`BOOT_MODE_BB` (External Sandbox Runner, C ABI v5)**: Never bundled inside `MachBox.ipa`; dynamically loads user-placed assets from `Documents/Runners/Bloodborne/` via the `bb_machbox_*` **C ABI v5** bridge (`19` exports + `5` `machbox_haptics_*` host symbols, `0` engine hard links). Staged `*.dylib.machbox-new` files are installed with an atomic `rename` at boot (new XNU inode, fresh `cs_blob`), avoiding `dlopen` verification failures. Features a 16 MiB dual-mapped TXM **HYBRID JIT** auto-handshake with timeout fallback to pure static execution, adaptive `PoolPiece` paging on `< 5760 MiB` low-working-set devices, and early low-VA reservation (`MCReserveHostEarlyVA`).

### 2. Pure-Rust Steam Core & Streaming Self-Signing

- **`crates/machbox-core`**: Clean-room pure-Rust client supporting CM WebSocket QR & credential login, `ContentServerDirectory.GetServersForSteamPipe#1` over CM WebSocket (with `cell_id` caching and fast multi-CDN penalty failover), automatic `ClientRequestFreeLicense`, bounded `<= 64` FD streaming `pwrite` depot assembly, and ZIP64 unpacking.
- **Streaming Mach-O Self-Signing (`container/selfsign.c`)**: Re-signs large ARM64 binaries and `librecomp.dylib` with `< 8 MiB` peak heap by streaming CodeDirectory SHA-256 hashes over 16 KiB (`0x4000`, `CS_PAGE_SHIFT=14`) pages, expanding `__LINKEDIT.vmsize` to `0x4000` alignment, and atomically swapping via temp file `rename` for a fresh kernel inode.

### 3. Unified HUD, Graphics, Audio & Input Pipeline

- **Unified Control Center (`container/unified_hud.m`)**: One right-side translucent glass drawer (`372 pt`, collapsed capsule) with a sticky header and real per-engine tabs for ARM64 / x86 / BB; 3-mode Auto HDR (`NHDR / Pumbo / BT.2446a` + zero-VRAM inline debanding), 4-mode haptics (`MCHapticsMode`: `Auto / Native / Audio / Off`), `GCController` / NS2BLE / XInput / DInput unified gamepad bus (`container/gamepad_bus.m`), host-owned input routing and floating keyboard capsule avoidance.
- **Frame pacing, FI, HDR & Audio**: `24 | 30 | 60 | Unlimited` frame caps (`24 FPS` = ProMotion `120 Hz ÷ 5`), Fake Flip + `MTLSharedEvent` wait, zero-cost `FI=0` bypass with live hot 2× MetalFX FI (`presentDrawable:atTime:` half-cycle pacing, dual `present_fps` + `sim_fps` telemetry), and Auto-HDR on `MTLPixelFormatBGR10_XR` (10-bit EDR). The external runner's audio path avoids underrun padding via a `~45 ms` max-watermark trim and absolute-clock pacing.
- **Graphics & Audio Shims (`shim/overrides/`)**: `AppKit_MetalEnhancer.m` (`MTLFXTemporalScaler` passthrough, denoised RCAS, 2× optical-flow frame gen, TV-Only dock), `CoreAudio.m` / `AudioUnit.m` (`AUSpatialMixer` `AmbienceBed` with iOS 18+ Personalized HRTF & `RouteChange` HDMI LPCM passthrough, `LSSupportsGameMode` anti-HFP lock), and `AppKit_HapticsEngine.m`.

### 4. Companion CLI, Build From Source & Tests

```sh
# Start the Zero-Xcode Web UI (http://127.0.0.1:18430) or scan local stores
python3 companion/maccontainer_companion.py web --open
python3 companion/maccontainer_companion.py scan --compatible-only
python3 tools/pack_game.py "/path/to/MyGame.app" "./out/my_game" --unsigned --no-xcode --zip "./out/my_game.zip"

# Build MacContainer from source (configure env.local.sh from env.local.sh.example first)
source env.local.sh
tools/make_profile.sh "${BUNDLE_PREFIX}.maccontainer" \
  com.apple.developer.kernel.increased-memory-limit \
  com.apple.developer.kernel.extended-virtual-addressing
python3 tools/build_container.py \
  "$T/${BUNDLE_PREFIX}.maccontainer/MacContainer.app" \
  "${BUNDLE_PREFIX}.maccontainer" \
  --profile "$T/profiles/${BUNDLE_PREFIX}.maccontainer.mobileprovision"

# Build an unsigned universal IPA
python3 tools/build_container.py build/MacContainer.app com.macosgametoios.maccontainer --unsigned --ipa build/MachBox-universal-unsigned.ipa

# Run test suites
cargo test --manifest-path crates/machbox-core/Cargo.toml
cargo test --manifest-path desktop/src-tauri/Cargo.toml
python3 -m unittest discover -s tools -p 'test_*.py' -v
```

</details>

---

## Acknowledgments & Upstream Projects

MachBox builds upon and integrates work from many open-source authors, researchers, and communities. Module-level license boundaries are documented in [LICENSE-THIRD-PARTY.md](LICENSE-THIRD-PARTY.md) and [LICENSE-MACHBOX-EXCEPTIONS.md](LICENSE-MACHBOX-EXCEPTIONS.md), and full third-party license texts ship inside `Payload/MacContainer.app/LICENSES/`.

> **Isolation Note**: Projects listed in Section 4 (`BOOT_MODE_BB`) are **not bundled** inside `MachBox.ipa`; they document the external sandboxed runner ABI (`Documents/Runners/Bloodborne/`) and its upstream lineage, keeping the main container strictly isolated (`otool -L` = 0 engine/shim links).

### 1. macOS-on-iOS Container Foundation

| Project | Authors / Orgs | Source | Role in MachBox | License |
| :--- | :--- | :--- | :--- | :--- |
| **macos-on-ios-public** | Ross Fisher | [`zorrobyte/macos-on-ios-public`](https://github.com/zorrobyte/macos-on-ios-public) | Original Mach-O iOS platform retagging pipeline, `gap.py` stub generation, VA reservation adapter, and UIKit-backed macOS shim foundation | MIT |

### 2. Windows x86_64 & Graphics Pipeline (Madeira Ecosystem)

| Project | Authors / Orgs | Source | Role in MachBox | License |
| :--- | :--- | :--- | :--- | :--- |
| **Madeira** | Will Faust & contributors (incl. `thebcd69/bcd-games`, Jfishin, `125hz`) | [`willfaust/Madeira`](https://github.com/willfaust/Madeira) | `BOOT_MODE_X86` engine (`upstream/madeira` submodule: Wine + FEX + DXMT + DXVK + vkd3d-proton + Mesa + FFmpeg + GnuTLS + RPPairing bridge & Steam launch/login workflow) | GPL-3.0-or-later + Madeira Converter Exception v1 |
| **Wine** | Wine Project (Alexandre Julliard et al.) | [winehq.org](https://www.winehq.org/) | Windows API & `ntdll` / `wineserver` / `win32u` layer adapted by Madeira for iOS ARM64EC | LGPL-2.1-or-later (GPL-3.0-or-later fork) |
| **FEX-Emu** | FEX-Emu Contributors (Ryan Houdek et al.) | [`FEX-Emu/FEX`](https://github.com/FEX-Emu/FEX) | x86 / x86_64 → ARM64 JIT emulator (`rpmalloc` [0BSD], `{fmt}` [MIT], `xxHash` [BSD-2-Clause], Berkeley SoftFloat 3e [BSD-3-Clause]) | MIT (fork mods GPL-3.0-or-later) |
| **DXMT** | `3Shain` & contributors; D3D9/DXSO frontend by David Acevedo | [`3Shain/dxmt`](https://github.com/3Shain/dxmt) · [`dacevedo12/dxmt`](https://github.com/dacevedo12/dxmt) | Direct3D 11 / D3D9 → Metal translation layer (`dxmt/external/nvapi` headers [MIT]) | MIT / LGPL-2.1-or-later (D3D9/DXSO) |
| **MoltenVK & SPIRV-Cross** | Khronos Group | [`KhronosGroup/MoltenVK`](https://github.com/KhronosGroup/MoltenVK) · [`KhronosGroup/SPIRV-Cross`](https://github.com/KhronosGroup/SPIRV-Cross) | Vulkan → Metal runtime (`v1.4.2`) & shader cross-compilation (`SPIRV-Tools`, `cereal`) | Apache-2.0 / BSD-3-Clause |
| **DXVK & vkd3d-proton** | Philip Rebohle, Joshua Ashton, Hans-Kristian Arntzen et al. | [`doitsujin/dxvk`](https://github.com/doitsujin/dxvk) · [`HansKristian-Work/vkd3d-proton`](https://github.com/HansKristian-Work/vkd3d-proton) | Optional D3D10/D3D11/DXGI & D3D12 → Vulkan translation (`dxbc-spirv` [MIT], `dxil-spirv` [MIT], `libdisplay-info` [MIT]) | zlib (`DXVK`) / LGPL-2.1-or-later (`vkd3d-proton`) |
| **Mesa / FFmpeg / GnuTLS / Supporting C Libs** | Mesa, FFmpeg, GNU/FSF, Igor Pavlov, Meta, Daniel Veillard, Google Noto | [mesa3d.org](https://www.mesa3d.org/) · [ffmpeg.org](https://ffmpeg.org/) · [`notofonts/noto-cjk`](https://github.com/notofonts/noto-cjk) | OSMesa/Zink OpenGL, audio/container codecs (`7.1.5`), TLS/crypto (`3.8.9`, GMP/Nettle), LuaJIT 2.1 [MIT], Zstandard [BSD-3-Clause], libxml2/libxslt [MIT], Noto Sans JP [OFL-1.1] | MIT / LGPL-2.1+ / LGPL-3.0+ / BSD / OFL-1.1 |

### 3. iOS On-Device JIT & Remote Pairing

| Project | Authors / Orgs | Source | Role in MachBox | License |
| :--- | :--- | :--- | :--- | :--- |
| **StikJIT / StikDebug** | Mattias Jansson, Dan Perks & contributors | [`StikDebug/StikJIT`](https://github.com/StikDebug/StikJIT) · [`StikDebug/StikDebug`](https://github.com/StikDebug/StikDebug) | Embedded iOS 26/27 RSD JIT activation helper (`MachBoxJITHelper.appex`, `StikJIT.xcframework` v1.9.0) & external JIT compatibility | MPL-2.0 |
| **idevice** | Jackson Coxson | [`jkcoxson/idevice`](https://github.com/jkcoxson/idevice) | Rust lockdown / RSD / remote-pairing protocol library (`0.1.68`) powering on-device JIT & pairing | MIT |
| **isideload** | `nab138` & crate authors | `isideload` `0.4.4` (crates.io; full notices in `LICENSES-rppairing-crates.txt`) | On-device Apple ID developer session & provisioning refresh dependencies in `libMadeiraRPPairing.dylib` | MIT (deps: MIT/Apache-2.0/BSD/ISC/Zlib/LGPL-2.1+) |

### 4. External `BOOT_MODE_BB` Recompilation & PS4/Metal Runtime Ecosystem (Never Bundled in IPA)

| Project | Authors / Orgs | Source | Role in MachBox | License |
| :--- | :--- | :--- | :--- | :--- |
| **bloodborne-native** (`bloodborne-runtime`, `bbcpu`, `bloodborne-recomp`, `bloodborne-launcher`) | `bloodborne-native` Contributors & `classicrob` | [`bloodborne-native/bloodborne-runtime`](https://github.com/bloodborne-native/bloodborne-runtime) · [`bloodborne-native/bbcpu`](https://github.com/bloodborne-native/bbcpu) · [`bloodborne-native/bloodborne-recomp`](https://github.com/bloodborne-native/bloodborne-recomp) | External sandboxed `BOOT_MODE_BB` PS4→macOS/iOS static recompiled runner (`Documents/Runners/Bloodborne/`, Stage 2C.4 ABI v4) & Metal barrier/fence optimizations | GPL-2.0-or-later (`runtime`) / MPL-2.0 (`bbcpu`; `zyantific/zydis` MIT) |
| **shadPS4 & Sirit** | shadPS4 Team | [`shadps4-emu/shadPS4`](https://github.com/shadps4-emu/shadPS4) · [`shadps4-emu/sirit`](https://github.com/shadps4-emu/sirit) | PS4 GPU `video_core`, `buffer_cache`, SPIR-V assembler, and shader recompiler foundation inside `bloodborne-runtime` | GPL-2.0-or-later |
| **bbport & macOS/ARM/Windows Port Lineage** | `deadinside28`, `Huax-1839`, `Wooloomooloo2`, `Supermedo`, `bmy`, `MaSieS4Fun`, `ducvd89`, `droogie`, `maze1377` | [`deadinside28/bloodborne_pc`](https://github.com/deadinside28/bloodborne_pc) · [`Huax-1839/bloodborne-macos`](https://github.com/Huax-1839/bloodborne-macos) · [`Wooloomooloo2/bloodborne_mac_port`](https://github.com/Wooloomooloo2/bloodborne_mac_port) · [`Supermedo/bloodborne_pc`](https://github.com/Supermedo/bloodborne_pc) · [`bmy/bbport-mac`](https://github.com/bmy/bbport-mac) | PS4 loader/hooks, Metal renderer & tessellation/shader conversion, Retina HUD, portable SRT walker ([`ARM_bloodborne_pc`](https://github.com/MaSieS4Fun/ARM_bloodborne_pc), [`Bloodborne-Android`](https://github.com/ducvd89/Bloodborne-Android)), [`SpartanPort`](https://github.com/FelipePrado0/SpartanPort/pull/1124) collector fix, and online host ([`droogie/bbhost`](https://github.com/droogie/bbhost) [GPL-3.0-or-later]) | GPL-2.0-or-later / GPL-3.0-or-later |
| **FSR-Vulkan, fsr4-native-macos, Dear ImGui, LibAtrac9 & SDL3** | `FireBurn`, `UzenUPoZiTiV4ik`, Omar Cornut, `Thealexbarney`, Sam Lantinga / SDL | [`FireBurn/FSR-Vulkan`](https://github.com/FireBurn/FSR-Vulkan) · [`UzenUPoZiTiV4ik/fsr4-native-macos`](https://github.com/UzenUPoZiTiV4ik/fsr4-native-macos) · [`ocornut/imgui`](https://github.com/ocornut/imgui) · [`Thealexbarney/LibAtrac9`](https://github.com/Thealexbarney/LibAtrac9) · [`libsdl-org/SDL`](https://github.com/libsdl-org/SDL) | Upscaling integration, in-engine diagnostic overlay, PS4 ATRAC9 audio decoding, and SDL3 runtime support inside external `bloodborne-runtime` | MIT / zlib (`SDL3`) |

### 5. Touch Input, Graphics/Audio Algorithms, Steam Protocol References & Companion Ecosystem

| Project | Authors / Orgs | Source | Role in MachBox | License |
| :--- | :--- | :--- | :--- | :--- |
| **Moonlight iOS** | Cameron Gutman & Moonlight Project | [`moonlight-stream/moonlight-ios`](https://github.com/moonlight-stream/moonlight-ios) | Relative & absolute multi-touch mouse state machines | GPL-3.0-or-later |
| **AMD FidelityFX FSR 1.0 RCAS** | AMD GPUOpen & Timothy Lottes | [`GPUOpen-Effects/FidelityFX-FSR`](https://github.com/GPUOpen-Effects/FidelityFX-FSR) | Contrast-adaptive sharpening & spike suppression | MIT |
| **PumboAutoHDR, Lilium & NHDR / BT.2446** | Filippo Tarpini (`Filoppi`), `EndlesslyFlowering` (Lilium), ITU-R | [`Filoppi/PumboAutoHDR`](https://github.com/Filoppi/PumboAutoHDR) · `lilium-reshade` · ITU-R `BT.2446` | Auto-HDR inverse tone-mapping curves (`NHDR`, `Pumbo`, `BT.2446A`) | MIT / Open Standards |
| **mpv (`deband`) & ReShade (`Deband.fx`)** | mpv & ReShade Contributors | [`mpv-player/mpv`](https://github.com/mpv-player/mpv) | Zero-VRAM symmetric 4-tap inline debanding & OLED-safe IGN micro-dither | LGPL-2.1+ / MIT |
| **SteamKit2 & SteamDatabase/Protobufs** | SteamRE Contributors & SteamDB | [`SteamRE/SteamKit`](https://github.com/SteamRE/SteamKit) · [`SteamDatabase/Protobufs`](https://github.com/SteamDatabase/Protobufs) | Clean-room CM WebSocket framing & Unified Service protobuf schema references for the pure-Rust built-in Steam UI & downloader | LGPL-2.1 / MIT (protocol ref) |
| **DepotDownloader, SteamCMD, Legendary & Heroic** | SteamRE, Valve, `derrod`, Heroic | [`SteamRE/DepotDownloader`](https://github.com/SteamRE/DepotDownloader) · [`derrod/legendary`](https://github.com/derrod/legendary) · [Heroic](https://heroicgameslauncher.com/) | Desktop companion store manifest/depot discovery & macOS ARM64 fetching workflows | GPL-2.0 / GPL-3.0 |
| **FNA, Mono & Companion Tooling** | Ethan Lee (`FNA-XNA`), Mono, Tauri, Riley Testut, `libimobiledevice`, Apple Inc. | [`FNA-XNA/FNA`](https://github.com/FNA-XNA/FNA) · [`tauri-apps/tauri`](https://github.com/tauri-apps/tauri) · [`SideStore/SideStore`](https://github.com/SideStore/SideStore) · [`libimobiledevice`](https://github.com/libimobiledevice) | L2 FNA/MonoGame runtime compatibility, Tauri 2.0 desktop shell, 7-day sideloading/IML onboarding (`SideStore`, `AltStore`, `Sideloadly`, `S2Arm`, `Delta`, `RetroArch`, `pymobiledevice3`), ITU-R `BS.775-3` surround fold, and Apple `Metal` / `MetalFX` / `CoreHaptics` / `GameController` / `AudioToolbox` frameworks | Ms-PL / MIT / Apache-2.0 / GPL |

If we missed any reference, paper, or contributor, please open an issue or PR and we will gladly credit them!

---

## Limits

- **JIT Boundaries**: Native `arm64` macOS titles (`BOOT_MODE_ARM` `L0`–`L2`) run without jailbreak or JIT; Windows `x86_64` games (Madeira) and external `BOOT_MODE_BB` runners require JIT via Built-in StikJIT or StikDebug + LocalDevVPN (`BOOT_MODE_BB` silently falls back to its static path after a 3500ms soft timeout if JIT is unavailable).
- **Steam-less Wine Launch**: Built-in Steam handles login, depot downloads, and staging on-device, but Wine games launch without a background `steam.exe` IPC process, so online matchmaking/drop-server checks requiring live `GetAuthSessionTicket` handshakes may report connection errors.
- **External `BOOT_MODE_BB` Assets**: `MachBox.ipa` does not ship any PS4/*Bloodborne* runner or game files; legally owned assets must be prepared separately by the user in `Documents/Runners/Bloodborne/`.
- **Memory & VA Range**: Titles reserving huge contiguous virtual address spaces require `increased-memory-limit` / `extended-virtual-addressing` entitlements (or `--bounded-reservations`). Devices under `5760 MiB` available working set automatically use memory-saving `PoolPiece` paging under `BOOT_MODE_BB`.
- **Out of Scope**: DRM, anti-cheat, anti-tamper, and store-client license bypasses are strictly unsupported.

---

## Legal, Safety & Licensing

Not legal advice; the authors are not lawyers.

- **Your copies, your devices.** Convert and install only games and apps you legally own, on devices you own, using your own Apple Developer account. Never install binaries packaged by third parties.
- **No redistribution.** Do not share converted or re-signed apps, IPAs, or personal provisioning profiles (`.mobileprovision` / `.p12`); do not use enterprise certificates or submit converted apps to the App Store or TestFlight.
- **Platform compliance.** Works strictly through Apple-issued development signing and granted entitlements; does not bypass code signing or require jailbreak. You are responsible for complying with publisher EULAs and store terms.
- **Out of scope.** DRM, anti-tamper, license, and store-client bypasses are strictly rejected.
- **Trademarks.** Apple, macOS, iOS, iPadOS, iPad, iPhone, Metal, MetalFX, and Xcode are trademarks of Apple Inc.; *Hades II* of Supergiant Games; *Cyberpunk 2077* of CD PROJEKT S.A.; *Bloodborne* of Sony Interactive Entertainment; PlayStation/DualSense of Sony Interactive Entertainment; Xbox of Microsoft; Nintendo Switch of Nintendo. Names are used solely to describe compatibility and controller layouts.
- **Open-Source Licenses & Module Boundaries.** Repository code uses strict module-level licensing: root scripts & docs ([LICENSE](LICENSE)) are `MIT`; `crates/machbox-core/` & `shim/` are `MIT OR GPL-3.0-or-later`; `desktop/` is `MIT`; `container/` & packaged `MachBox.ipa` are `GPL-3.0-or-later` ([LICENSE-GPL-3.0.txt](LICENSE-GPL-3.0.txt)) with [MachBox Linking & Runtime Exceptions](LICENSE-MACHBOX-EXCEPTIONS.md); `upstream/madeira/` is `GPL-3.0-or-later` with `Madeira Converter Exception (version 1)`. See [LICENSE-THIRD-PARTY.md](LICENSE-THIRD-PARTY.md). None of these open-source licenses cover third-party game assets or Apple system software.
