<p align="center">
  <img src="assets/icon.png" width="108" height="108" alt="MachBox Logo" />
</p>

# MachBox

**[English](README.md)** | **简体中文**

> **致敬与基础来源：本项目基于 [`zorrobyte/macos-on-ios-public`](https://github.com/zorrobyte/macos-on-ios-public)（MIT 协议）构建**，完整保留上游 Git 提交历史与原作者版权信息。
>
> 非官方开源技术研究项目，与 Apple、Valve、Supergiant Games、CD PROJEKT、AMD、NVIDIA、Sony、Microsoft 或 Nintendo 均无任何关联或背书关系。使用前请阅读[法律与安全声明](#法律与安全声明)。

无需越狱，在 **iPad 与 iPhone** 上以四栖按需 `dlopen` 容器架构运行**原生 Apple Silicon (`arm64`) macOS 游戏、跨平台 Windows x86_64 独立游戏及外置静态重编译运行器**，并由纯 Rust 核心库 `crates/machbox-core` 与跨平台 **MachBox Desktop**（macOS / Windows）桌面伴侣协同驱动：

- **四栖按需 `dlopen` 容器架构（模块零硬链隔离）**：
  - **`BOOT_MODE_LAUNCHER`（统一大厅与早期 VA 协调）**：启动时预占低地址早期 VA 窗口 `[0x140000000, 0x188000000)`，供同 `PID` 启动 Madeira x86 零窗口移交或在切换原生 ARM 前释放。
  - **`BOOT_MODE_ARM`（免 JIT 原生优先 `L0`–`L2`）**：按需 `dlopen` 加载 `libMachBoxShim.dylib`（`UIKit` / `Metal` / `MetalFX` / `GameController` 垫片），支持原生 `arm64` macOS（`L0`）、`LÖVE`/`Godot`/`RPG Maker`/`Ren'Py`（`L1`）与 `FNA`/`MonoGame`/`.NET IL`（`L2`，含 `libfmod` `dllmap`、空闲充电 Mono AOT 与 15s 迟滞 LTPO 温控）。
  - **`BOOT_MODE_X86`（Madeira x86_64 转译 `L4`）**：冷启动集成 [`willfaust/Madeira`](https://github.com/willfaust/Madeira)（`FEX-Emu + Wine + DXMT / DXVK / MoltenVK`），配备 `os_proc_available_memory()` IML 门控、启动前死回环代理端口（`127.0.0.1:<port>`）自动清理，以及 6 阶段崩溃黑匣子。
  - **`BOOT_MODE_BB`（外置沙盒 Bloodborne Stage 2C.4 运行器）**：永不打入主 IPA，运行时从沙盒 `Documents/Runners/Bloodborne/` 按需加载（主二进制 `otool -L` 保持 0 条引擎/Shim 硬链）；支持 16 MiB TXM 混合 Auto-JIT（3500ms 软超时静默静态回退）与 `< 5760 MiB` 低工作集 `PoolPiece` 自适应分配。
- **纯 Rust 端侧国际服 Steam 直装与 `< 8 MiB` 流式自签**：
  - **免 PC Steam 客户端（`crates/machbox-core`）**：支持 CM WebSocket 匿名二维码登录、`ContentServerDirectory.GetServersForSteamPipe#1` 目录直连与 CDN 节点短超时快速轮换故障转移、免费游戏自动 `ClientRequestFreeLicense` 领证、`<= 64` 有界 FD 池流式下载与 ZIP64 解包。
  - **端侧流式重签（`container/selfsign.c`）**：按 16 KiB（`0x4000`, `CS_PAGE_SHIFT=14`）arm64 页流式计算 CodeDirectory SHA-256 并同步扩展 `__LINKEDIT.vmsize` 页对齐，大体积游戏包与 `librecomp` 重签峰值堆内存 `< 8 MiB`，写临时文件后原子 `rename` 换新 Inode。
- **1:1 控制中心统一 HUD 与跨平台桌面端**：
  - **统一 HUD（`container/unified_hud.m`）**：覆盖全模式控制中心，`NHDR / Pumbo / BT.2446a` 三档 Auto-HDR、`Auto / Native / Audio / Off` 四档 `MCHapticsMode`、`GCController` / NS2BLE / XInput / DInput 统一手柄输入总线及浮动键盘胶囊避让。
  - **MachBox Desktop（`desktop/`，MIT）**：提供无线 7 天自动续签、ARM + x86 Wine Prefix 双向冷备份（6 层防覆盖保护）与局域网直传。
- **双轨模块化开源许可隔离**：`crates/machbox-core` 与 `shim/` 采用 `MIT OR GPL-3.0-or-later` 双许可；`desktop/` 保持纯 `MIT`；`container/`（`MachBox.ipa`）采用 `GPL-3.0-or-later` 并附带 [MachBox 链接与运行时例外条款](LICENSE-MACHBOX-EXCEPTIONS.md)，模块边界详见 [LICENSE-THIRD-PARTY.md](LICENSE-THIRD-PARTY.md)。

## 双通道发布与自动更新检测

MachBox 在 GitHub Releases 提供**稳定版 / 抢先版**双通道，并在 iOS 控制中心与桌面端（**5. 更新与通道**）内置**通道切换 + 启动自动检测 + 一键下载**：

| 发布通道 | 版本号形式 | 适用人群 | 默认开关策略 |
| :--- | :--- | :--- | :--- |
| **稳定版 (`Stable` / `Latest`)** | `v0.4.x` | 日常主力游玩 | 整合四栖按需 `dlopen` 容器、纯 Rust 端侧 Steam 直装、`< 8 MiB` 16 KiB 页流式自签、1:1 统一 HUD（MetalFX/RCAS、3 档 Auto HDR、4 档触感震动、虚拟/物理手柄总线）、Madeira `BOOT_MODE_X86` 与外置 `BOOT_MODE_BB` 隔离接口；高耗或实验性音频增强可随时在控制中心按需开关。 |
| **抢先体验版 (`Beta` / `Pre-release`)** | `v0.4.x-beta.x` | 尝鲜与硬件反馈测试 | 默认提前启用实验性图形/音频管线扩展及最新商店/引擎兼容补丁，方便社区实机验证反馈。 |

---

## 核心特性与相对上游的增强

- **一体化游戏容器启动器 (`container/`)**：
  - 磨砂玻璃主机风格界面，支持 **画廊模式** 与 **网格模式** 切换、自动解析 `.icns`/资源图标、提取封面主题氛围光，并针对 **iPad 与 iPhone 横屏安全区** 做了完整自适应。
  - **中英文双语界面**：默认自动跟随 iOS 系统语言，同时可在 **控制中心 → 帧率与监控 → 界面语言 / Language** 中实时一键切换（`跟随系统 / 中文 / English`）；局域网网页控制台亦支持双语实时切换。
  - 完整支持 **物理手柄与外接键盘** 导航，同时兼顾纯触控操作。
- **Metal 图形与显示增强管线 (`shim/overrides/AppKit_MetalEnhancer.m`)**：
  - **MetalFX 空间超分 + 原生 `MTLFXTemporalScaler` 透传**：当游戏自身启用了原生时间超分时自动让路透传，避免双重缩放损失画质。
  - **去噪版 AMD FidelityFX RCAS 自适应锐化**：移植 RCAS 对比自适应锐化，结合 `FSR_RCAS_DENOISE` 孤立噪点抑制、3% 低对比度门控与先行限幅顺序，在不放大暗部/渐变噪点的前提下显著恢复细节锐度。
  - **三模式自动 HDR（EDR 逆色调映射）+ 零显存内联去色带**：
    - **NHDR 原味**：中灰几乎 1:1 保留，高光自然推向屏幕峰值亮度。
    - **Pumbo 均衡**：平滑高光肩部扩展 + 黑位保护 + 饱和度补偿。
    - **BT.2446A 鲜明**：对数扩张 + 黑位压缩保护，适合暗调画面与软 EDR LCD 屏幕。
    - **内联去色带（关闭 / 低 / 中）**：直接融合在 `enh_autohdr_present` 与外屏 `enh_autohdr_mirror_fit` 逆色调映射之前（零额外纹理显存），在 sRGB 感知空间通过对称 4 点边缘保护采样 + OLED 纯黑防抬升 IGN 抖动消除 8-bit 暗场/雾效色阶断层（原生 10/16-bit HDR 与 SDR 直通自动旁路）。
  - **Metal 光流 2× 插帧与精准 VSync 控帧**：基于亮度光流场合成中间帧，静止 UI 自动防撕裂混合，配合单队列串行呈递与 `120 Hz` ProMotion 控距。
  - **外接电视主机模式**：支持 **电视独占输出（TV-Only）**（1:1 原生输出至外屏，本机显示可纯黑息屏的省电控制台）与 **异步 HDR 镜像**。
  - **自适应 7.1 与空间音频管线 (`CoreAudio.m`, `AudioUnit.m`, `AudioPipelineCore.h`)**：
    - 在 HAL 垫片层动态上报虚拟 7.1 输出设备（开关设「关闭」时回落 2.0 兼容老游戏），让 FMOD / Wwise / SDL2 / 3A 游戏引擎直接输出原生真 5.1/7.1 PCM。
    - **环绕静默滞回检测**：实时识别「挂着 8 声道流但只给 L/R 发声」的假多声道游戏，避免无谓混音劣化（纯立体声在耳机下采用无相位失真的 `Stereo AmbienceBed`，电视端直接透传纯净 2.0 LPCM）。
    - **按输出设备自适应热切换路由**：佩戴 **AirPods / 耳机** 时直连苹果原生 `AUSpatialMixer` (`AmbienceBed`) 调用 iOS 18+ **个性化空间音频 (Personalized HRTF)** 与可选 **头部追踪**；接入 **HDMI / USB-C 多声道电视** 时监听 `RouteChange` 自动旁路 HRTF，热切为无损零延迟 **5.1 / 7.1 LPCM 直通**。
    - **游戏低延迟与防 HFP 劣化**：声明 **`LSSupportsGameMode`** 与 `GCSupportsGameMode` 激活 iOS 游戏模式以减半 AirPods 无线延迟，同时锁定 `AVAudioSessionCategoryPlayback` 并拦截麦克风 `EnableIO`，彻底杜绝游戏误触 16 kHz 通话音质。
  - **实时性能监控浮窗 (`AppKit_PerfHUD.m`)**：可拖拽贴边悬浮窗，实时展示 FPS 曲线、渲染→输出帧率、CPU/RAM 占用条、温控状态与超分/HDR 状态。
- **自定义多点触控虚拟手柄与 Core Haptics 触感引擎 (`AppKit_InputOverlay.m`, `AppKit_HapticsEngine.m`, `HapticsCore.h`)**：
  - 原生实现多点触控虚拟手柄，补齐 **`L1 / L2 / L3`**、**`R1 / R2 / R3`**、**`Menu / Options`**、双摇杆与十字键，通过 `GCController` 扩展手柄接口无缝接入游戏。
  - 支持在 **Xbox (`ABXY`)**、**PlayStation (`✕○□△`)**、**Nintendo Switch (`BAYX`)** 三种布局间实时切换，并完整保留苹果原生 `GameController.framework` 对物理蓝牙/有线手柄的即插即用支持。
  - **iPhone 单例 `CHHapticEngine` 触感引擎**：仅为虚拟手柄接管 `GCController.haptics`（外接物理手柄与 iPad 完全原路透传不干扰），以「**左马达低锐度连续底波 + 右马达高锐度瞬态纹理**」双层叠加精准还原双马达质感；升级 `L1/R1/L2/R2` 微动触发手感；支持本地 `(L, R)` `.ahap` 指纹波形替换；并为无原生震动游戏内置基于 `AudioUnit.m` 音频流的**按键+自适应 SNR 瞬态打击兜底**（可有效抗 BGM 误触）。
- **零 Xcode 打包生态、Tauri 桌面应用、商店一键导入与 7 天自动续签**：
  - **MachBox Desktop 跨平台桌面端 (`desktop/` —— Tauri 2.0 原生 macOS `.dmg` & Windows `.exe`)**：
    - **免费账号交互式 3 步新手向导（仿 S2Arm 视觉引导）**：自动检测 USB 开发者模式，提供清晰的 `设置 → 通用 → VPN 与设备管理` 图文引导、一键唤起 Sideloadly、自动检查 `IML (increased-memory-limit)` 并无缝同步 `.p12` 至手机端 `selfsign.c`。
    - **7 天免费账号托盘自动续签（`tools/auto_resign.py`）**：纯 Python 解析 `.mobileprovision` 精确剩余小时数，支持 **插线自动续签** 与 **同局域网 Wi-Fi 自动续签**（兼容 Xcode / Sideloadly / 局域网 `.p12` 同步）。
    - **Windows 跨平台识别并拉取 macOS ARM64 版本（`tools/store_fetcher.py`）**：自动检测 Steam / Epic 游戏是否提供 macOS 版本，基于玩家自有账号驱动 `DepotDownloader` / `SteamCMD` / `Legendary` 下载 macOS 包体，自动核验 `arm64` 切片后零 Xcode 打包推送。
  - **100% 纯 Python 零 Xcode 打包引擎 (`tools/macho.py`, `tools/stub_emitter.py`, `tools/pack_game.py`)**：完全不依赖 `clang`、`otool`、`lipo`、`vtool` 或 Xcode，纯 Python 即可完成 `arm64` 抽离、iOS 平台重标记、`MH_EXECUTE -> MH_DYLIB` 转换、加载命令重写、离线 iOS SDK 符号查漏（`tools/ios_sdk_index.txt.xz` + `tools/base_shims.json`）以及直接生成带 `MCStubObject` 继承与 ObjC/CFString/C 存根的 `libGameShim_*.dylib`，支持 macOS / Windows / Linux 直接打包！
  - **Steam & Epic / Heroic 一键扫描导入 (`tools/store_discovery.py`, `companion/maccontainer_companion.py`)**：自动只读扫描本机 Steam（`libraryfolders.vdf`、`appmanifest_*.acf`）、Epic Games Launcher（`.item` / `LauncherInstalled.dat`）与 Heroic / Legendary（`installed.json`）游戏库，检测 Apple Silicon (`arm64` / 通用二进制) 兼容性、自动抓取封面图并一键 ZIP64 打包无线推送至 iPad / iPhone；提供双语图形网页及双端一键启动脚本（`launch_mac.command` / `launch_windows.bat`）。
  - **端侧流式自签与 ZIP64 解包 (`container/selfsign.c`, `MCExtractZip`)**：导入 `.p12` 证书后直接在 iOS 设备端按 16 KiB（`0x4000`, `CS_PAGE_SHIFT=14`）arm64 页流式计算 CodeDirectory SHA-256 并同步按 `0x4000` 对齐扩展 `__LINKEDIT.vmsize`（峰值堆内存 `< 8 MiB`，写新临时文件原子换新 Inode），支持 >4 GB 大体积 ZIP64 游戏包流式解压。
  - **GitHub Actions CI 与 Releases 预编直装包 (`.github/workflows/`)**：自动构建无签名 `MachBox-iPad.ipa`、`MachBox-iPhone.ipa`（可直接用 AltStore / SideStore / LiveContainer 侧载安装）、`MachBox-Universal-Shims.zip` 与 `MachBox-Companion.zip`。
  - **iCloud Drive / 文件夹存档同步 (`container/cloud_saves.m`)**：支持启动前自动拉取、退后台自动上传存档。

### 已实机验证环境

- **iPad Pro / iPhone Air / iPhone Pro（ARM64，iOS/iPadOS 17+ / 26+）**：实机验证免 JIT 原生 `BOOT_MODE_ARM`（*Hades II* 等，MetalFX + 去噪 RCAS + 三档 Auto HDR + 统一手柄总线）、Madeira `BOOT_MODE_X86`（纯 Rust Steam 端侧下载与 Wine/FEX 启动）、外置沙盒 `BOOT_MODE_BB`（Stage 2C.4 双机稳态验证），以及 `probe/` 基础测试探针。

---

## 环境要求

### 普通玩家（直接侧载预编译 IPA + 免 Xcode 一键导游戏）
- 从 GitHub Releases / Actions 下载预编译的 `MachBox-iPad.ipa` 或 `MachBox-iPhone.ipa`，使用 AltStore / SideStore / LiveContainer 直接侧载安装。
- 下载 `MachBox-Companion.zip`，**无需安装 Xcode**，仅需系统自带 Python 3 即可扫描本地 Steam / Epic 游戏库并一键打包无线推送至设备（Mac 双击 `companion/launch_mac.command`，Windows 双击 `companion/launch_windows.bat`）。
- 具备 **Apple Silicon (`arm64`)** 或 **通用架构 (`x86_64 + arm64`)** 的自有 macOS 游戏/应用，自有 **Windows x86_64** 游戏（可通过内置 Steam 客户端或 `BOOT_MODE_X86` Madeira 管线运行），或自行放置于沙盒 `Documents/Runners/Bloodborne/` 的合法自有外置运行器资产。

### 从源码编译容器（开发者）
- 配备 Apple Silicon 的 Mac，已安装 Xcode 并登录 Apple 开发者账号（`brew install xcodegen`）。
- 开启开发者模式并已与 Mac 配对的 iPad 或 iPhone（`xcrun devicectl list devices` 可见）。

> 原生 ARM64 游戏（`BOOT_MODE_ARM` `L0`–`L2`）无需越狱与 JIT 即可运行；`BOOT_MODE_X86`（Madeira Windows x86_64 转译）与外置 `BOOT_MODE_BB` 需要通过内置 StikJIT / StikDebug（配合 LocalDevVPN）激活 JIT（未启用 JIT 时 `BOOT_MODE_BB` 支持 3500ms 软超时静默回退静态路径）。

---

## 快速上手

### 方式一：零 Xcode 伴侣端（Steam & Epic 一键扫描导入）

```sh
# 1. 启动双语图形网页控制台（自动打开 http://127.0.0.1:18430）
python3 companion/maccontainer_companion.py web --open
# Windows 用户可直接双击 companion/launch_windows.bat

# 2. 或用命令行直接扫描 Steam / Epic 库并一键导入到设备：
python3 companion/maccontainer_companion.py scan --compatible-only
python3 companion/maccontainer_companion.py import-store --ipad 192.168.1.50:18420 --game "Hades II"

# 3. 也可以零 Xcode 离线将 .app 打包成便携目录或 ZIP64 压缩包：
python3 tools/pack_game.py "/path/to/MyGame.app" "./out/my_game" --unsigned --no-xcode --zip "./out/my_game.zip"
```

### 方式二：从源码编译并安装 `MachBox`（需 Xcode）

#### 1. 配置本地签名环境变量（请勿提交到仓库）

```sh
cp env.local.sh.example env.local.sh
# 编辑 env.local.sh，填入你自己的 UDID、TEAM、IDENTITY、BUNDLE_PREFIX 和缓存目录 T
source env.local.sh
```

#### 2. 生成描述文件并编译 `MacContainer.app` / `.ipa`

```sh
tools/make_profile.sh "${BUNDLE_PREFIX}.maccontainer" \
  com.apple.developer.kernel.increased-memory-limit \
  com.apple.developer.kernel.extended-virtual-addressing

python3 tools/build_container.py \
  "$T/${BUNDLE_PREFIX}.maccontainer/MacContainer.app" \
  "${BUNDLE_PREFIX}.maccontainer" \
  --profile "$T/profiles/${BUNDLE_PREFIX}.maccontainer.mobileprovision"

# 或者构建无签名通用侧载包（iPad 版与 iPhone 横屏版 IPA）：
python3 tools/build_container.py build/MacContainer.app com.macosgametoios.maccontainer --unsigned --ipa build/MacContainer-iPad.ipa
python3 tools/build_container.py build/MacContainer_iPhone.app com.macosgametoios.maccontainer --unsigned --iphone --ipa build/MacContainer-iPhone.ipa

xcrun devicectl device install app --device "$UDID" "$T/${BUNDLE_PREFIX}.maccontainer/MacContainer.app"
```

### 运行单元测试

```sh
python3 -m unittest discover -s tools -p 'test_*.py' -v
```

---

## 致谢与开源引用 / Acknowledgments & Upstream Projects

MachBox 站在众多开源项目作者、逆向工程研究者与开源游戏社区的肩膀上成长。仓库采用严格的模块化许可证隔离，边界说明见 [LICENSE-THIRD-PARTY.md](LICENSE-THIRD-PARTY.md) 与 [LICENSE-MACHBOX-EXCEPTIONS.md](LICENSE-MACHBOX-EXCEPTIONS.md)，完整第三方许可文本随构建产物内置于 `Payload/MacContainer.app/LICENSES/`。

> **隔离说明 / Isolation Note**：第 4 节中涉及 `BOOT_MODE_BB` 的项目**均未打包**进 `MachBox.ipa`；该部分仅用于说明玩家在自有设备沙盒 `Documents/Runners/Bloodborne/` 外置集成时遵循的运行时 ABI 与其上游致谢，主容器在编译期与二进制层严格保持 0 条引擎/Shim 硬链隔离（`otool -L` 零禁用依赖）。

### 1. macOS-on-iOS 容器基座与早期探索

| 项目 | 作者 / 组织 | 仓库 / 来源 | 在 MachBox 中的作用 | 开源协议 |
| :--- | :--- | :--- | :--- | :--- |
| **macos-on-ios-public** | Ross Fisher | [`zorrobyte/macos-on-ios-public`](https://github.com/zorrobyte/macos-on-ios-public) | 原始 Mach-O iOS 平台重标记管线、`gap.py` 缺失符号自动垫片、早期 VA 预留适配器与 UIKit 桥接基座（完整保留 Git 提交历史与版权声明） | MIT |

### 2. Windows x86_64 转译与图形管线（Madeira 生态）

| 项目 | 作者 / 组织 | 仓库 / 来源 | 在 MachBox 中的作用 | 开源协议 |
| :--- | :--- | :--- | :--- | :--- |
| **Madeira** | Will Faust 及贡献者（含 `thebcd69/bcd-games`、Jfishin、`125hz`） | [`willfaust/Madeira`](https://github.com/willfaust/Madeira) | `BOOT_MODE_X86` 核心引擎（`upstream/madeira` 子模块，集成 Wine + FEX + DXMT + DXVK + vkd3d-proton + Mesa + FFmpeg + GnuTLS + RPPairing 桥接） | GPL-3.0-or-later + Madeira Converter Exception v1 |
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
| **bloodborne-native**（`bloodborne-runtime`、`bbcpu`、`bloodborne-recomp`） | `bloodborne-native` 贡献者 | [`bloodborne-native/bloodborne-runtime`](https://github.com/bloodborne-native/bloodborne-runtime) · [`bloodborne-native/bbcpu`](https://github.com/bloodborne-native/bbcpu) · [`bloodborne-native/bloodborne-recomp`](https://github.com/bloodborne-native/bloodborne-recomp) | 外置沙盒 `BOOT_MODE_BB` PS4→macOS/iOS 静态重编译运行器（位于 `Documents/Runners/Bloodborne/`，Stage 2C.4 ABI v4） | GPL-2.0-or-later（`runtime`）/ MPL-2.0（`bbcpu`；`zyantific/zydis` MIT） |
| **shadPS4 与 Sirit** | shadPS4 团队 | [`shadps4-emu/shadPS4`](https://github.com/shadps4-emu/shadPS4) · [`shadps4-emu/sirit`](https://github.com/shadps4-emu/sirit) | 外置 `bloodborne-runtime` 内部的 PS4 GPU `video_core`、`buffer_cache`、SPIR-V 汇编器与着色器重编译基础 | GPL-2.0-or-later |
| **bbport 与 macOS/ARM 移植谱系** | `deadinside28`、`Huax-1839`、`Wooloomooloo2`、`Supermedo`、`bmy`、`MaSieS4Fun`、`ducvd89`、`droogie` | [`deadinside28/bloodborne_pc`](https://github.com/deadinside28/bloodborne_pc) · [`Huax-1839/bloodborne-macos`](https://github.com/Huax-1839/bloodborne-macos) · [`Wooloomooloo2/bloodborne_mac_port`](https://github.com/Wooloomooloo2/bloodborne_mac_port) · [`bmy/bbport-mac`](https://github.com/bmy/bbport-mac) | 早期 PS4 加载器与钩子、Metal 后端与曲面细分/着色器转换、Retina HUD、可移植 SRT 遍历器及联机主机（`droogie/bbhost` [GPL-3.0-or-later]） | GPL-2.0-or-later / GPL-3.0-or-later |
| **FSR-Vulkan、Dear ImGui、LibAtrac9 与 SDL3** | `FireBurn`、AMD FidelityFX、Omar Cornut、`Thealexbarney`、Sam Lantinga / SDL | [`FireBurn/FSR-Vulkan`](https://github.com/FireBurn/FSR-Vulkan) · [`ocornut/imgui`](https://github.com/ocornut/imgui) · [`Thealexbarney/LibAtrac9`](https://github.com/Thealexbarney/LibAtrac9) · [`libsdl-org/SDL`](https://github.com/libsdl-org/SDL) | 外置 `bloodborne-runtime` 中的超分集成、引擎内诊断浮窗、PS4 ATRAC9 音频解码及 SDL3 运行时支持 | MIT / zlib（`SDL3`） |

### 5. 触控交互、画质/音频算法、Steam 协议参考与桌面生态

| 项目 | 作者 / 组织 | 仓库 / 来源 | 在 MachBox 中的作用 | 开源协议 |
| :--- | :--- | :--- | :--- | :--- |
| **Moonlight iOS** | Cameron Gutman 与 Moonlight 项目组 | [`moonlight-stream/moonlight-ios`](https://github.com/moonlight-stream/moonlight-ios) | 相对与绝对多点触控鼠标状态机设计参考（`container/moonlight_absolute_touch_handler.*`、`moonlight_relative_touch_handler.*`） | GPL-3.0-or-later |
| **AMD FidelityFX FSR 1.0 RCAS** | AMD GPUOpen 与 Timothy Lottes | [`GPUOpen-Effects/FidelityFX-FSR`](https://github.com/GPUOpen-Effects/FidelityFX-FSR) | 对比度自适应锐化与孤立噪点抑制（`enh_rcas_sharpen`） | MIT |
| **PumboAutoHDR、Lilium 与 NHDR / BT.2446** | Filippo Tarpini (`Filoppi`)、`EndlesslyFlowering` (Lilium)、ITU-R | [`Filoppi/PumboAutoHDR`](https://github.com/Filoppi/PumboAutoHDR) · `lilium-reshade` · ITU-R `BT.2446` | 贯穿 `shim/` 与统一 HUD 的 Auto-HDR 逆色调映射曲线（`NHDR`、`Pumbo`、`BT.2446A`） | MIT / 开放标准 |
| **mpv (`deband`) 与 ReShade (`Deband.fx`)** | mpv 与 ReShade 贡献者 | [`mpv-player/mpv`](https://github.com/mpv-player/mpv) | 零显存对称 4 点边缘保护内联去色带与 OLED 防纯黑抬升 IGN 微抖动 | LGPL-2.1+ / MIT |
| **SteamKit2 与 SteamDatabase/Protobufs** | SteamRE 贡献者与 SteamDB | [`SteamRE/SteamKit`](https://github.com/SteamRE/SteamKit) · [`SteamDatabase/Protobufs`](https://github.com/SteamDatabase/Protobufs) | 供纯 Rust `crates/machbox-core` 净室实现 CM WebSocket 帧封装与 Unified Service Protobuf 协议的公开参考 | LGPL-2.1 / MIT（协议参考） |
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

## 法律与安全声明

以下内容仅作风险提示，不构成法律建议：

- **仅限个人正版与自有设备**：请仅转换你合法购买并拥有的软件，且仅使用你自己的 Apple 开发者账号签名并安装到你自己的设备上；切勿安装他人打包分发的未知应用。
- **严禁分发**：请勿分享、传播或分发任何重签名后的应用、IPA 安装包或个人描述文件（`.mobileprovision` / `.p12`），切勿使用企业证书或提交至 App Store / TestFlight。
- **平台合规**：本项目完全依赖苹果官方开发签名与合法授权权限工作，不涉及越狱或绕过系统签名校验。请自行遵守游戏发行商的最终用户许可协议（EULA）及平台条款。
- **禁止破解用途**：严禁且不接受任何用于绕过 DRM、防篡改或正版校验的代码提交。
- **商标声明**：Apple、macOS、iOS、iPadOS、iPad、iPhone、Metal、MetalFX、Xcode 为 Apple Inc. 注册商标；Hades II 为 Supergiant Games 商标；Cyberpunk 2077 为 CD PROJEKT S.A. 商标；PlayStation/DualSense 为 Sony Interactive Entertainment 商标；Xbox 为 Microsoft 商标；Nintendo Switch 为 Nintendo 商标。文中提及仅用于说明兼容性与手柄按键布局。
- **开源许可与模块边界**：本仓库按模块实施严格的许可隔离——根仓库工具与文档适用 MIT 协议（[LICENSE](LICENSE)）；`crates/machbox-core/` 与 `shim/` 采用 `MIT OR GPL-3.0-or-later` 双许可；`desktop/` 保持纯 `MIT`；`container/` 与打包后的 `MachBox.ipa` 适用 `GPL-3.0-or-later`（[LICENSE-GPL-3.0.txt](LICENSE-GPL-3.0.txt)）并附带 [MachBox 链接与运行时例外条款](LICENSE-MACHBOX-EXCEPTIONS.md)；`upstream/madeira/` 子模块适用 `GPL-3.0-or-later` 及 `Madeira Converter Exception (version 1)`。详见 [LICENSE-THIRD-PARTY.md](LICENSE-THIRD-PARTY.md)；开源协议均不涵盖任何第三方游戏资源或 Apple 系统软件。
