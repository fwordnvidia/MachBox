<p align="center">
  <img src="assets/icon.png" width="108" height="108" alt="MachBox Logo" />
</p>

# MachBox

**[English](README.md)** | **简体中文**

> **致谢声明（站在众多开源项目的肩膀上）：**
> - **macOS-on-iOS 容器基座**：[`zorrobyte/macos-on-ios-public`](https://github.com/zorrobyte/macos-on-ios-public)（Ross Fisher，MIT）—— 首创 Mach-O iOS 平台重标记、缺失符号自动垫片与 UIKit 宿主机架构，本项目完整保留其历史与版权归属。
> - **Windows x86_64 转译与图形管线**：[`willfaust/Madeira`](https://github.com/willfaust/Madeira) —— 集成了 **Wine**、[`FEX-Emu`](https://github.com/FEX-Emu/FEX)、[`DXMT`](https://github.com/3Shain/dxmt)、[`MoltenVK`](https://github.com/KhronosGroup/MoltenVK)、[`DXVK`](https://github.com/doitsujin/dxvk) 与 [`vkd3d-proton`](https://github.com/HansKristian-Work/vkd3d-proton)。
> - **内置 Steam 商店与游戏库工作流**：[`SteamRE/SteamKit`](https://github.com/SteamRE/SteamKit)、[`SteamDatabase/Protobufs`](https://github.com/SteamDatabase/Protobufs)、[`SteamRE/DepotDownloader`](https://github.com/SteamRE/DepotDownloader)、Madeira Steam 启动/登录流程，以及 [`derrod/legendary`](https://github.com/derrod/legendary) 与 [Heroic](https://heroicgameslauncher.com/)。
> - **外置《血源诅咒》静态重编译运行器生态** *(仅由用户自行放入沙盒外置加载，绝不打入主 IPA)*：[`bloodborne-native/bloodborne-runtime`](https://github.com/bloodborne-native/bloodborne-runtime)、[`bloodborne-native/bbcpu`](https://github.com/bloodborne-native/bbcpu)、[`bloodborne-native/bloodborne-recomp`](https://github.com/bloodborne-native/bloodborne-recomp)、[`shadps4-emu/shadPS4`](https://github.com/shadps4-emu/shadPS4)、[`deadinside28/bloodborne_pc`](https://github.com/deadinside28/bloodborne_pc)（`bbport`）及各社区移植分支（[`Huax-1839/bloodborne-macos`](https://github.com/Huax-1839/bloodborne-macos)、[`Wooloomooloo2/bloodborne_mac_port`](https://github.com/Wooloomooloo2/bloodborne_mac_port)、[`Supermedo/bloodborne_pc`](https://github.com/Supermedo/bloodborne_pc)、[`bmy/bbport-mac`](https://github.com/bmy/bbport-mac)、[`MaSieS4Fun/ARM_bloodborne_pc`](https://github.com/MaSieS4Fun/ARM_bloodborne_pc)、[`ducvd89/Bloodborne-Android`](https://github.com/ducvd89/Bloodborne-Android)、[`droogie/bbhost`](https://github.com/droogie/bbhost)）。
> - **iOS JIT、触控手柄、画质算法与桌面伴侣生态**：[`StikJIT`](https://github.com/StikDebug/StikJIT) / [`StikDebug`](https://github.com/StikDebug/StikDebug)、[`jkcoxson/idevice`](https://github.com/jkcoxson/idevice)、[`Moonlight iOS`](https://github.com/moonlight-stream/moonlight-ios)、[`AMD FidelityFX FSR`](https://github.com/GPUOpen-Effects/FidelityFX-FSR)、[`PumboAutoHDR`](https://github.com/Filoppi/PumboAutoHDR)、[`mpv`](https://github.com/mpv-player/mpv)、[`FNA`](https://github.com/FNA-XNA/FNA)、[`Tauri`](https://github.com/tauri-apps/tauri)、[`SideStore`](https://github.com/SideStore/SideStore) / AltStore 与 S2Arm。
>
> 非官方开源技术研究项目，与 Apple、Valve、Supergiant Games、CD PROJEKT、FromSoftware、Sony、Microsoft、Nintendo、AMD 或 NVIDIA 均无任何关联或背书关系。使用前请阅读[法律、安全与开源许可](#法律安全与开源许可)。

**MachBox** 让你无需越狱，就能在 **iPhone 和 iPad** 上直接运行**原生 Apple Silicon macOS 游戏**、**Windows x86_64 PC 游戏**以及**外置静态重编译运行器**，并在端内集成完整的国际服 Steam 登录下载能力、统一控制中心 HUD 与跨平台桌面伴侣。

---

## 它能做什么

- **免越狱、免 JIT 直玩原生 Apple Silicon macOS 游戏**：支持原生 `arm64` macOS 游戏以及基于 Unity IL2CPP、LÖVE、Godot、RPG Maker、Ren'Py、FNA / MonoGame 的作品，无需挂调试器即可开玩。
- **通过 Madeira 兼容层玩 Windows x86_64 PC 游戏（需 JIT）**：内置基于 Wine + FEX-Emu + DXMT / DXVK / MoltenVK 的 Windows 运行环境，配合内置 StikJIT 或 StikDebug 即可在手机/平板上跑通 x86_64 PC 游戏。
- **内置纯端侧 Steam 界面，不依赖电脑即可装游戏**：手机端直接支持 Steam 扫码/账密登录、搜索并浏览已购游戏库、一键领取免费游戏、高速直连下载、自动重打包与端侧自签，全流程脱离 PC 完成。
- **外置运行器扩展支持（《血源诅咒》，沙盒物理隔离）**：支持加载用户自行放置在设备沙盒内的 *Bloodborne* 静态重编译运行器，主容器 IPA 不包含任何相关二进制或游戏资产。沙盒桥接已升级至 **C ABI v5**（`19` 个 `bb_machbox_*` 接口），启动时对暂存的 `.machbox-new` 执行原子 `rename` 换库，并自动完成 16 MiB 双映射 TXM **HYBRID JIT** 握手（超时静默回退纯静态）。
- **全新右侧悬浮毛玻璃 HUD 抽屉**：宽 `372 pt` 的半透明抽屉从右侧滑出（收起态为可拖拽迷你胶囊），左半屏保留实时 3D 画面；固定顶栏让游戏标题、热状态胶囊、实时遥测条与按引擎动态生成的页签在滚动时常驻不裁切；Host-Owned 输入路由与 `TP-L` / `TP-R` 虚拟手柄取代引擎内 ImGui 输入。
- **ProMotion `24 FPS` 稳帧档与黄金默认**：帧率上限提供 `24 | 30 | 60 | 无限制`（`24` = `120 Hz ÷ 5 = 41.67 ms` 整数分频）；新安装默认 **iPhone `24 FPS` / iPad `60 FPS`**，并默认 **`model_lod = 0`** 保证 `360p` 下近景主角模型完整，同时默认启用非资产 `low_physics`。
- **掌机级画质、空间音频、细腻震动与统一控制中心**：
  - **画质与外接屏**：MetalFX 超分与原生透传、去噪 RCAS 锐化、三档 Auto HDR（NHDR / Pumbo / BT.2446A）、零显存内联去色带、光流 2× 插帧，以及电视独占控制台模式 / HDR 镜像。
  - **音频与震动**：自适应 7.1 空间音频（AirPods 个性化空间音频 / HDMI 多声道 LPCM 直通）与 iPhone Taptic Engine 双层马达震动合成（含音频瞬态兜底）。
  - **操控与统一 HUD**：全模式统一的控制中心悬浮窗、可切换 Xbox / PlayStation / Switch 键位的多点触控虚拟手柄、物理蓝牙/有线手柄即插即用与键盘鼠标支持。
- **可选 MachBox Desktop 桌面伴侣（macOS / Windows）**：零 Xcode 一键扫描推送本地 Steam / Epic / Heroic 游戏库、免费账号 7 天无线自动续签与多槽位双向存档保险箱。

---

## 快速上手与环境要求

### 普通玩家上手流程

1. **下载安装包**：从 [GitHub Releases](https://github.com/fwordnvidia/MachBox/releases) 获取最新的无签名通用 `.ipa`。
2. **侧载安装**：使用 **AltStore**、**SideStore**、**Sideloadly** 或 **MachBox Desktop** 配合你的 Apple ID 安装到 iPhone / iPad。
3. **按需开启 JIT**：原生 macOS 游戏免 JIT 直接启动；若游玩 Windows 游戏或外置运行器，配合 **StikDebug / 内置 StikJIT**（及 LocalDevVPN）启用 JIT。
4. **导入或下载游戏**：
   - **纯端侧直装**：在 App 内打开 **Steam** 页面扫码登录并直接下载安装已拥有游戏。
   - **从电脑推送**：使用 **MachBox Desktop** 或伴侣端脚本自动扫描本机 Steam / Epic / Heroic 游戏并无线推送。

### 环境要求

- **设备系统**：iPhone 或 iPad（iOS / iPadOS 17+，完整体验 Madeira x86_64 与端侧无线配对建议 iOS 26+）。
- **游戏资产**：合法自有的 macOS（`arm64` / 通用二进制）或 Windows（`x86` / `x86_64`）游戏。
- **源码编译开发者**：配备 Apple Silicon 的 Mac，已安装 Xcode（`brew install xcodegen`）及开启开发者模式的真机。

### 发布通道说明

| 发布通道 | 版本号形式 | 适用人群 | 默认开关策略 |
| :--- | :--- | :--- | :--- |
| **稳定版 (`Stable` / `Latest`)** | `v0.5.x` | 日常主力游玩 | 三引擎按需容器（ARM64 / Madeira x86_64 / 外置 `BOOT_MODE_BB` C ABI v5 Runner）、纯端侧 Steam 直装、流式自签、右侧毛玻璃 `MCUnifiedHUD` 抽屉、`24 FPS` ProMotion 稳帧档、MetalFX/RCAS、10-bit EDR Auto-HDR、4 档触感震动与统一手柄总线。 |
| **抢先体验版 (`Beta` / `Pre-release`)** | `v0.5.x-beta.x` | 尝鲜与实机测试 | 抢先启用实验性图形/音频管线扩展及最新商店与引擎兼容补丁。 |

---

## 技术架构与实现细节

<details>
<summary>点击展开查看 v0.5.0 完整三引擎隔离架构、端侧自签与 Steam 协议细节、伴侣命令行及源码编译说明</summary>

### 1. 四栖按需 `dlopen` 容器隔离架构

主二进制 `MacContainer` 全程保持 `otool -L` 零引擎/Shim 硬链，在运行时按启动模式通过 POSIX `dlopen` 动态加载对应模块：

- **`BOOT_MODE_LAUNCHER`（统一大厅与早期 VA 协调）**：启动即预占低地址早期 VA 窗口 `[0x140000000, 0x188000000)`，供同 `PID` 拉起 Madeira x86 时零窗口移交，或在进入原生 ARM 前通过 `MCReleaseHostEarlyVA()` 释放。
- **`BOOT_MODE_ARM`（免 JIT `L0`–`L2`）**：按需加载 `libMachBoxShim.dylib`（`UIKit` / `Metal` / `MetalFX` / `GameController` 垫片），运行原生 `arm64` macOS 应用（`L0`）、跨平台包装工程（`L1`：LÖVE、Godot、RPG Maker、Ren'Py）以及 `FNA`/`MonoGame`/`.NET IL`（`L2`，内置 `libfmod` `dllmap`、空闲充电 Mono AOT 与 15s 迟滞 LTPO 温控守卫）。
- **`BOOT_MODE_X86`（Madeira `L4`）**：冷启动集成 `willfaust/Madeira`（`FEX-Emu + Wine + DXMT / DXVK / MoltenVK`），配备 `os_proc_available_memory()` IML 门控、`csops` JIT 检测、启动前死回环代理端口（`127.0.0.1:<port>`）可达性校验与环境变量/`user.reg` 清理，以及 6 阶段崩溃黑匣子。上屏链路新增 **MetalFX Spatial** 视网膜空间超分、3 档 RCAS 锐化、32-bit 10-bit EDR Auto-HDR 与绝对时钟全局锁帧；自适应 `MADEIRA_EXE_WINDOW_MB` 低地址窗口预留与同进程离线 Steam 接口桥接提升大型 Win64 兼容性。
- **`BOOT_MODE_BB`（外置沙盒运行器 C ABI v5）**：绝不打入 `MachBox.ipa`，仅从设备沙盒 `Documents/Runners/Bloodborne/` 通过 `bb_machbox_*` **C ABI v5** 桥接动态加载（`19` 个接口 + `5` 个宿主 `machbox_haptics_*` 符号，主二进制 `0` 引擎硬链接）。启动时对暂存的 `*.dylib.machbox-new` 原子 `rename` 换库（新 XNU Inode、新 `cs_blob`），规避覆盖重签导致的 `dlopen` 验签失败；内置 16 MiB 双映射 TXM **HYBRID JIT** 自动握手（超时静默回退纯静态执行）、`< 5760 MiB` 低工作集设备的 `PoolPiece` 分片策略，以及 `main()` 极早期低地址预留（`MCReserveHostEarlyVA`）。

### 2. 纯 Rust Steam 核心与 `< 8 MiB` 流式自签

- **`crates/machbox-core`**：纯 Rust 净室实现的国际服 Steam 客户端，支持 CM WebSocket 二维码与账密登录、`ContentServerDirectory.GetServersForSteamPipe#1` CM 通道直连（含 `cell_id` 缓存与 CDN 节点短超时快速降权故障转移）、免费游戏自动 `ClientRequestFreeLicense` 领证、`<= 64` 有界 FD 池 `pwrite` 流式拼装与 ZIP64 解压。
- **端侧流式重签 (`container/selfsign.c`)**：按 16 KiB（`0x4000`, `CS_PAGE_SHIFT=14`）arm64 页流式计算 CodeDirectory SHA-256 并同步按 `0x4000` 对齐扩展 `__LINKEDIT.vmsize`，重签大型游戏主程序或 `librecomp.dylib` 时峰值堆内存 `< 8 MiB`，写临时文件后原子 `rename` 换新 Inode。

### 3. 统一 HUD、图形/音频管线与输入总线

- **统一控制中心 (`container/unified_hud.m`)**：单一右侧半透明毛玻璃抽屉（宽 `372 pt`，收起态为可拖拽胶囊），固定顶栏 + 按引擎（ARM64 / x86 / BB）动态生成真正生效的页签；支持 3 档 Auto HDR（`NHDR / Pumbo / BT.2446a` + 零显存内联去色带）、4 档触感模式（`MCHapticsMode`：`Auto / Native / Audio / Off`）、`GCController` / NS2BLE / XInput / DInput 统一手柄输入总线（`container/gamepad_bus.m`）、Host-Owned 输入路由及浮动键盘胶囊避让。
- **帧步进、插帧、HDR 与音频**：`24 | 30 | 60 | 无限制` 帧率上限（`24 FPS` = ProMotion `120 Hz ÷ 5`）、Fake Flip + `MTLSharedEvent` 等待、`FI=0` 零暗耗直通与游戏内热切换 MetalFX 2× 插帧（`presentDrawable:atTime:` 半周期等距排期，`present_fps` + `sim_fps` 双遥测）；Auto-HDR 升级为 `MTLPixelFormatBGR10_XR`（10-bit EDR）。外置运行器音频侧以 `~45 ms` 最大水位裁剪与绝对时钟节拍消除欠载拉长。
- **图形与音频垫片 (`shim/overrides/`)**：包含 `AppKit_MetalEnhancer.m`（`MTLFXTemporalScaler` 透传、去噪 RCAS、光流 2× 插帧、TV-Only 独占台式模式）、`CoreAudio.m` / `AudioUnit.m`（`AUSpatialMixer` `AmbienceBed` 个性化 HRTF + `RouteChange` HDMI LPCM 直通、`LSSupportsGameMode` 防 HFP 劣化锁）与 `AppKit_HapticsEngine.m`。

### 4. 零 Xcode 伴侣、源码构建与测试命令

```sh
# 启动零 Xcode 伴侣网页控制台（http://127.0.0.1:18430）或离线打包
python3 companion/maccontainer_companion.py web --open
python3 companion/maccontainer_companion.py scan --compatible-only
python3 tools/pack_game.py "/path/to/MyGame.app" "./out/my_game" --unsigned --no-xcode --zip "./out/my_game.zip"

# 从源码编译容器（请先复制 env.local.sh.example 为 env.local.sh 并填写签名参数）
source env.local.sh
tools/make_profile.sh "${BUNDLE_PREFIX}.maccontainer" \
  com.apple.developer.kernel.increased-memory-limit \
  com.apple.developer.kernel.extended-virtual-addressing
python3 tools/build_container.py \
  "$T/${BUNDLE_PREFIX}.maccontainer/MacContainer.app" \
  "${BUNDLE_PREFIX}.maccontainer" \
  --profile "$T/profiles/${BUNDLE_PREFIX}.maccontainer.mobileprovision"

# 导出无签名通用 IPA
python3 tools/build_container.py build/MacContainer.app com.macosgametoios.maccontainer --unsigned --ipa build/MachBox-universal-unsigned.ipa

# 运行全套单元测试
cargo test --manifest-path crates/machbox-core/Cargo.toml
cargo test --manifest-path desktop/src-tauri/Cargo.toml
python3 -m unittest discover -s tools -p 'test_*.py' -v
```

</details>

---

## 致谢与开源引用 / Acknowledgments & Upstream Projects

MachBox 站在众多开源项目作者、逆向工程研究者与开源游戏社区的肩膀上成长。仓库采用严格的模块化许可证隔离，边界说明见 [LICENSE-THIRD-PARTY.md](LICENSE-THIRD-PARTY.md) 与 [LICENSE-MACHBOX-EXCEPTIONS.md](LICENSE-MACHBOX-EXCEPTIONS.md)，完整第三方许可文本随构建产物内置于 `Payload/MacContainer.app/LICENSES/`。

> **隔离说明**：第 4 节中涉及 `BOOT_MODE_BB` 的项目**均未打包**进 `MachBox.ipa`；该部分仅用于说明玩家在自有设备沙盒 `Documents/Runners/Bloodborne/` 外置集成时遵循的运行时 ABI 与其上游致谢，主容器在编译期与二进制层严格保持 0 条引擎/Shim 硬链隔离（`otool -L` 零禁用依赖）。

### 1. macOS-on-iOS 容器基座与早期探索

| 项目 | 作者 / 组织 | 仓库 / 来源 | 在 MachBox 中的作用 | 开源协议 |
| :--- | :--- | :--- | :--- | :--- |
| **macos-on-ios-public** | Ross Fisher | [`zorrobyte/macos-on-ios-public`](https://github.com/zorrobyte/macos-on-ios-public) | 原始 Mach-O iOS 平台重标记管线、`gap.py` 缺失符号自动垫片、早期 VA 预留适配器与 UIKit 桥接基座（完整保留 Git 提交历史与版权声明） | MIT |

### 2. Windows x86_64 转译与图形管线（Madeira 生态）

| 项目 | 作者 / 组织 | 仓库 / 来源 | 在 MachBox 中的作用 | 开源协议 |
| :--- | :--- | :--- | :--- | :--- |
| **Madeira** | Will Faust 及贡献者（含 `thebcd69/bcd-games`、Jfishin、`125hz`） | [`willfaust/Madeira`](https://github.com/willfaust/Madeira) | `BOOT_MODE_X86` 核心引擎（`upstream/madeira` 子模块，集成 Wine + FEX + DXMT + DXVK + vkd3d-proton + Mesa + FFmpeg + GnuTLS + RPPairing 桥接与 Steam 启动/登录流程） | GPL-3.0-or-later + Madeira Converter Exception v1 |
| **Wine** | Wine Project（Alexandre Julliard 等） | [winehq.org](https://www.winehq.org/) | 由 Madeira 适配至 iOS ARM64EC 的 Windows API 与 `ntdll` / `wineserver` / `win32u` 核心层 | LGPL-2.1-or-later（分支为 GPL-3.0-or-later） |
| **FEX-Emu** | FEX-Emu 贡献者（Ryan Houdek 等） | [`FEX-Emu/FEX`](https://github.com/FEX-Emu/FEX) | x86 / x86_64 → ARM64 JIT 转译引擎（含 `rpmalloc` [0BSD]、`{fmt}` [MIT]、`xxHash` [BSD-2-Clause]、Berkeley SoftFloat 3e [BSD-3-Clause]） | MIT（分支修改为 GPL-3.0-or-later） |
| **DXMT** | `3Shain` 及贡献者；D3D9/DXSO 前端由 David Acevedo 开发 | [`3Shain/dxmt`](https://github.com/3Shain/dxmt) · [`dacevedo12/dxmt`](https://github.com/dacevedo12/dxmt) | Direct3D 11 / D3D9 → Metal 图形转译层（含 `dxmt/external/nvapi` 头文件 [MIT]） | MIT / LGPL-2.1-or-later（D3D9/DXSO） |
| **MoltenVK 与 SPIRV-Cross** | Khronos Group | [`KhronosGroup/MoltenVK`](https://github.com/KhronosGroup/MoltenVK) · [`KhronosGroup/SPIRV-Cross`](https://github.com/KhronosGroup/SPIRV-Cross) | Vulkan → Metal 运行时（`v1.4.2`）与着色器交叉编译（含 `SPIRV-Tools`、`cereal`） | Apache-2.0 / BSD-3-Clause |
| **DXVK 与 vkd3d-proton** | Philip Rebohle、Joshua Ashton、Hans-Kristian Arntzen 等 | [`doitsujin/dxvk`](https://github.com/doitsujin/dxvk) · [`HansKristian-Work/vkd3d-proton`](https://github.com/HansKristian-Work/vkd3d-proton) | 可选 D3D10/D3D11/DXGI 与 D3D12 → Vulkan 转译层（`dxbc-spirv` [MIT]、`dxil-spirv` [MIT]、`libdisplay-info` [MIT]） | zlib（`DXVK`）/ LGPL-2.1-or-later（`vkd3d-proton`） |
| **Mesa / FFmpeg / GnuTLS 及基础 C 库** | Mesa、FFmpeg、GNU/FSF、Igor Pavlov、Meta、Daniel Veillard、Google Noto | [mesa3d.org](https://www.mesa3d.org/) · [ffmpeg.org](https://ffmpeg.org/) · [`notofonts/noto-cjk`](https://github.com/notofonts/noto-cjk) | OSMesa/Zink OpenGL、音视频编解码（`7.1.5`）、TLS/密码学库（`3.8.9`、GMP/Nettle）、LuaJIT 2.1 [MIT]、Zstandard [BSD-3-Clause]、libxml2/libxslt [MIT]、Noto Sans JP [OFL-1.1] | MIT / LGPL-2.1+ / LGPL-3.0+ / BSD / OFL-1.1 |

### 3. iOS 端侧 JIT 激活与远程配对通信

| 项目 | 作者 / 组织 | 仓库 / 来源 | 在 MachBox 中的作用 | 开源协议 |
| :--- | :--- | :--- | :--- | :--- |
| **StikJIT / StikDebug** | Mattias Jansson、Dan Perks 及贡献者 | [`StikDebug/StikJIT`](https://github.com/StikDebug/StikJIT) · [`StikDebug/StikDebug`](https://github.com/StikDebug/StikDebug) | 内嵌式 iOS 26/27 RSD JIT 激活扩展（`MachBoxJITHelper.appex`、`StikJIT.xcframework` v1.9.0）与外置调试器兼容 | MPL-2.0 |
| **idevice** | Jackson Coxson | [`jkcoxson/idevice`](https://github.com/jkcoxson/idevice) | 驱动端侧 JIT 与配对通道的纯 Rust lockdown / RSD / remote-pairing 协议库（`0.1.68`） | MIT |
| **isideload** | `nab138` 及相关 crate 作者 | `isideload` `0.4.4`（crates.io；完整声明见 `LICENSES-rppairing-crates.txt`） | `libMadeiraRPPairing.dylib` 中的端侧 Apple ID 开发者会话与描述文件刷新依赖 | MIT（依赖含 MIT/Apache-2.0/BSD/ISC/Zlib/LGPL-2.1+） |

### 4. 外置 `BOOT_MODE_BB` 静态重编译与 PS4/Metal 运行时生态（不打入主 IPA）

| 项目 | 作者 / 组织 | 仓库 / 来源 | 在 MachBox 中的作用 | 开源协议 |
| :--- | :--- | :--- | :--- | :--- |
| **bloodborne-native**（`bloodborne-runtime`、`bbcpu`、`bloodborne-recomp`、`bloodborne-launcher`） | `bloodborne-native` 贡献者与 `classicrob` | [`bloodborne-native/bloodborne-runtime`](https://github.com/bloodborne-native/bloodborne-runtime) · [`bloodborne-native/bbcpu`](https://github.com/bloodborne-native/bbcpu) · [`bloodborne-native/bloodborne-recomp`](https://github.com/bloodborne-native/bloodborne-recomp) | 外置沙盒 `BOOT_MODE_BB` PS4→macOS/iOS 静态重编译运行器（位于 `Documents/Runners/Bloodborne/`，Stage 2C.4 ABI v4）及 Metal 屏障/栅栏调度优化 | GPL-2.0-or-later（`runtime`）/ MPL-2.0（`bbcpu`；`zyantific/zydis` MIT） |
| **shadPS4 与 Sirit** | shadPS4 团队 | [`shadps4-emu/shadPS4`](https://github.com/shadps4-emu/shadPS4) · [`shadps4-emu/sirit`](https://github.com/shadps4-emu/sirit) | 外置 `bloodborne-runtime` 内部的 PS4 GPU `video_core`、`buffer_cache`、SPIR-V 汇编器与着色器重编译基础 | GPL-2.0-or-later |
| **bbport 与 macOS/ARM/Windows 移植谱系** | `deadinside28`、`Huax-1839`、`Wooloomooloo2`、`Supermedo`、`bmy`、`MaSieS4Fun`、`ducvd89`、`droogie`、`maze1377` | [`deadinside28/bloodborne_pc`](https://github.com/deadinside28/bloodborne_pc) · [`Huax-1839/bloodborne-macos`](https://github.com/Huax-1839/bloodborne-macos) · [`Wooloomooloo2/bloodborne_mac_port`](https://github.com/Wooloomooloo2/bloodborne_mac_port) · [`Supermedo/bloodborne_pc`](https://github.com/Supermedo/bloodborne_pc) · [`bmy/bbport-mac`](https://github.com/bmy/bbport-mac) | 早期 PS4 加载器与钩子、Metal 后端与曲面细分/着色器转换、Retina HUD、可移植 SRT 遍历器（[`ARM_bloodborne_pc`](https://github.com/MaSieS4Fun/ARM_bloodborne_pc)、[`Bloodborne-Android`](https://github.com/ducvd89/Bloodborne-Android)）、[`SpartanPort`](https://github.com/FelipePrado0/SpartanPort/pull/1124) 纹理回收修复与联机主机（[`droogie/bbhost`](https://github.com/droogie/bbhost) [GPL-3.0-or-later]） | GPL-2.0-or-later / GPL-3.0-or-later |
| **FSR-Vulkan、fsr4-native-macos、Dear ImGui、LibAtrac9 与 SDL3** | `FireBurn`、`UzenUPoZiTiV4ik`、Omar Cornut、`Thealexbarney`、Sam Lantinga / SDL | [`FireBurn/FSR-Vulkan`](https://github.com/FireBurn/FSR-Vulkan) · [`UzenUPoZiTiV4ik/fsr4-native-macos`](https://github.com/UzenUPoZiTiV4ik/fsr4-native-macos) · [`ocornut/imgui`](https://github.com/ocornut/imgui) · [`Thealexbarney/LibAtrac9`](https://github.com/Thealexbarney/LibAtrac9) · [`libsdl-org/SDL`](https://github.com/libsdl-org/SDL) | 外置 `bloodborne-runtime` 中的超分集成、引擎内诊断浮窗、PS4 ATRAC9 音频解码及 SDL3 运行时支持 | MIT / zlib（`SDL3`） |

### 5. 触控交互、画质/音频算法、Steam 协议参考与桌面生态

| 项目 | 作者 / 组织 | 仓库 / 来源 | 在 MachBox 中的作用 | 开源协议 |
| :--- | :--- | :--- | :--- | :--- |
| **Moonlight iOS** | Cameron Gutman 与 Moonlight 项目组 | [`moonlight-stream/moonlight-ios`](https://github.com/moonlight-stream/moonlight-ios) | 相对与绝对多点触控鼠标状态机设计参考 | GPL-3.0-or-later |
| **AMD FidelityFX FSR 1.0 RCAS** | AMD GPUOpen 与 Timothy Lottes | [`GPUOpen-Effects/FidelityFX-FSR`](https://github.com/GPUOpen-Effects/FidelityFX-FSR) | 对比度自适应锐化与孤立噪点抑制 | MIT |
| **PumboAutoHDR、Lilium 与 NHDR / BT.2446** | Filippo Tarpini (`Filoppi`)、`EndlesslyFlowering` (Lilium)、ITU-R | [`Filoppi/PumboAutoHDR`](https://github.com/Filoppi/PumboAutoHDR) · `lilium-reshade` · ITU-R `BT.2446` | 贯穿 `shim/` 与统一 HUD 的 Auto-HDR 逆色调映射曲线（`NHDR`、`Pumbo`、`BT.2446A`） | MIT / 开放标准 |
| **mpv (`deband`) 与 ReShade (`Deband.fx`)** | mpv 与 ReShade 贡献者 | [`mpv-player/mpv`](https://github.com/mpv-player/mpv) | 零显存对称 4 点边缘保护内联去色带与 OLED 防纯黑抬升 IGN 微抖动 | LGPL-2.1+ / MIT |
| **SteamKit2 与 SteamDatabase/Protobufs** | SteamRE 贡献者与 SteamDB | [`SteamRE/SteamKit`](https://github.com/SteamRE/SteamKit) · [`SteamDatabase/Protobufs`](https://github.com/SteamDatabase/Protobufs) | 为端侧内置 Steam UI 与纯 Rust 下载核心提供 CM WebSocket 帧封装与 Unified Service Protobuf 协议的净室参考 | LGPL-2.1 / MIT（协议参考） |
| **DepotDownloader、SteamCMD、Legendary 与 Heroic** | SteamRE、Valve、`derrod`、Heroic | [`SteamRE/DepotDownloader`](https://github.com/SteamRE/DepotDownloader) · [`derrod/legendary`](https://github.com/derrod/legendary) · [Heroic](https://heroicgameslauncher.com/) | 桌面伴侣商店清单/Depot 扫描与用户授权 macOS ARM64 资产拉取工作流 | GPL-2.0 / GPL-3.0 |
| **FNA、Mono 与伴侣生态工具** | Ethan Lee (`FNA-XNA`)、Mono、Tauri、Riley Testut、`libimobiledevice`、Apple Inc. | [`FNA-XNA/FNA`](https://github.com/FNA-XNA/FNA) · [`tauri-apps/tauri`](https://github.com/tauri-apps/tauri) · [`SideStore/SideStore`](https://github.com/SideStore/SideStore) · [`libimobiledevice`](https://github.com/libimobiledevice) | L2 FNA/MonoGame 运行时兼容、Tauri 2.0 桌面外壳、7 天自动续签与 IML 引导生态（`SideStore`、`AltStore`、`Sideloadly`、`S2Arm`、`Delta`、`RetroArch`、`pymobiledevice3`）、ITU-R `BS.775-3` 环绕下混及 Apple `Metal` / `MetalFX` / `CoreHaptics` / `GameController` / `AudioToolbox` 系统框架 | Ms-PL / MIT / Apache-2.0 / GPL |

如在参考借鉴中有所遗漏，欢迎随时提交 Issue 或 PR 指正，我们会第一时间补充致谢。

---

## 已知限制

- **JIT 依赖边界**：原生 `arm64` macOS 游戏（`BOOT_MODE_ARM` `L0`–`L2`）在无越狱、无 JIT 环境下即可运行；Windows x86_64 转译（`BOOT_MODE_X86` Madeira）与外置 `BOOT_MODE_BB` 需通过内置 StikJIT / StikDebug 与 LocalDevVPN 激活 JIT（其中 `BOOT_MODE_BB` 在未启用或超时时可按 3500ms 软超时静默回退静态路径）。
- **免 `steam.exe` 启动限制**：内置纯 Rust Steam 客户端负责账号登录、清单解析、流式下载与端侧部署，但 `BOOT_MODE_X86` 运行游戏时不拉起后台真实 `steam.exe` 进程，因此依赖实时 Steamworks IPC 在线校验票据（`GetAuthSessionTicket`）的联机/掉宝游戏可能提示连接业务服务器失败。
- **外置 `BOOT_MODE_BB` 资产要求**：`MachBox.ipa` 不含任何外置 PS4/Bloodborne 运行器或游戏数据；需由用户在自有设备上自行准备合法获得的资产并放入沙盒 `Documents/Runners/Bloodborne/`。
- **内存与地址空间限制**：部分需预留超大连续虚拟地址空间的引擎需搭配 `com.apple.developer.kernel.extended-virtual-addressing`、`increased-memory-limit` 或 `--bounded-reservations`；`< 5760 MiB` 可用工作集设备在 `BOOT_MODE_BB` 下会自动切入低内存 `PoolPiece` 策略。
- **DRM 与反篡改边界**：商店客户端加密、反作弊与强 DRM 保护不在本项目支持范围内。

---

## 法律、安全与开源许可

以下内容仅作风险提示，不构成法律建议：

- **仅限个人正版与自有设备**：请仅转换或安装你合法购买并拥有的软件，且仅使用你自己的 Apple 开发者账号签名并安装到你自己的设备上；切勿安装他人打包分发的未知应用。
- **严禁分发**：请勿分享、传播或分发任何重签名后的应用、IPA 安装包或个人描述文件（`.mobileprovision` / `.p12`），切勿使用企业证书或提交至 App Store / TestFlight。
- **平台合规**：本项目完全依赖苹果官方开发签名与合法授权权限工作，不涉及越狱或绕过系统签名校验。请自行遵守游戏发行商的最终用户许可协议（EULA）及平台条款。
- **禁止破解用途**：严禁且不接受任何用于绕过 DRM、防篡改或正版校验的代码提交。
- **商标声明**：Apple、macOS、iOS、iPadOS、iPad、iPhone、Metal、MetalFX、Xcode 为 Apple Inc. 注册商标；*Hades II* 为 Supergiant Games 商标；*Cyberpunk 2077* 为 CD PROJEKT S.A. 商标；*Bloodborne*、PlayStation/DualSense 为 Sony Interactive Entertainment 商标；Xbox 为 Microsoft 商标；Nintendo Switch 为 Nintendo 商标。文中提及仅用于说明兼容性与手柄按键布局。
- **开源许可与模块边界**：本仓库按模块实施严格的许可隔离——根仓库工具与文档适用 MIT 协议（[LICENSE](LICENSE)）；`crates/machbox-core/` 与 `shim/` 采用 `MIT OR GPL-3.0-or-later` 双许可；`desktop/` 保持纯 `MIT`；`container/` 与打包后的 `MachBox.ipa` 适用 `GPL-3.0-or-later`（[LICENSE-GPL-3.0.txt](LICENSE-GPL-3.0.txt)）并附带 [MachBox 链接与运行时例外条款](LICENSE-MACHBOX-EXCEPTIONS.md)；`upstream/madeira/` 子模块适用 `GPL-3.0-or-later` 及 `Madeira Converter Exception (version 1)`。详见 [LICENSE-THIRD-PARTY.md](LICENSE-THIRD-PARTY.md)；开源协议均不涵盖任何第三方游戏资源或 Apple 系统软件。
