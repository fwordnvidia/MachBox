<p align="center">
  <img src="assets/icon.png" width="108" height="108" alt="MatchBox Logo" />
</p>

# MatchBox (`macos-game-to-ios`)

**[English](README.md)** | **简体中文**

> **致敬与基础来源：本项目基于 [`zorrobyte/macos-on-ios-public`](https://github.com/zorrobyte/macos-on-ios-public)（MIT 协议）构建**，完整保留上游 Git 提交历史与原作者版权信息。
>
> 非官方开源技术研究项目，与 Apple、Valve、Supergiant Games、CD PROJEKT、AMD、NVIDIA、Sony、Microsoft 或 Nintendo 均无任何关联或背书关系。使用前请阅读[法律与安全声明](#法律与安全声明)。

无需修改游戏源码或重新编译，将**原生 Apple Silicon (`arm64`) macOS 游戏与应用**直接运行在 **iPad 和 iPhone** 上，并配套跨平台 **MatchBox Desktop** 桌面伴侣（Windows / macOS）。核心原理是在不破坏系统签名机制的前提下，对 Mach-O 平台标记、动态库路径与加载目录进行重定位，并通过自研 `UIKit`、`Metal`、`MetalFX` 与 `GameController` 垫片（Shim）桥接缺失的 macOS 系统框架（`AppKit`、`CoreGraphics`、`IOKit`、`AudioUnit`、`Carbon` 等）。

## 双通道发布与自动更新检测

MatchBox 在 GitHub Releases 提供**稳定版 / 抢先版**双通道，并在 iOS 控制中心与桌面端（**5. 更新与通道**）内置**通道切换 + 启动自动检测 + 一键下载**：

| 发布通道 | 版本号形式 | 适用人群 | 默认开关策略 |
| :--- | :--- | :--- | :--- |
| **稳定版 (`Stable` / `Latest`)** | `v0.2.x` | 日常主力游玩 | 仅默认启用经真机完整实测的核心能力（MetalFX/RCAS、Auto HDR、光流插帧、虚拟手柄、Zero-Xcode 导包、7 天续签）；自适应 7.1 空间音频、Core Haptics 震动、去色带默认关闭（可随时在控制中心手动开启）。 |
| **抢先体验版 (`Beta` / `Pre-release`)** | `v0.3.x-beta.x` | 尝鲜与硬件反馈测试 | 默认开启自适应 7.1 空间音频、Core Haptics 双层马达震动与去色带等新特性，方便提前实机验证。 |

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
  - **MacContainer Desktop 跨平台桌面端 (`desktop/` —— Tauri 2.0 原生 macOS `.dmg` & Windows `.exe`)**：
    - **免费账号交互式 3 步新手向导（仿 S2Arm 视觉引导）**：自动检测 USB 开发者模式，提供清晰的 `设置 → 通用 → VPN 与设备管理` 图文引导、一键唤起 Sideloadly、自动检查 `IML (increased-memory-limit)` 并无缝同步 `.p12` 至手机端 `selfsign.c`。
    - **7 天免费账号托盘自动续签（`tools/auto_resign.py`）**：纯 Python 解析 `.mobileprovision` 精确剩余小时数，支持 **插线自动续签** 与 **同局域网 Wi-Fi 自动续签**（兼容 Xcode / Sideloadly / 局域网 `.p12` 同步）。
    - **Windows 跨平台识别并拉取 macOS ARM64 版本（`tools/store_fetcher.py`）**：自动检测 Steam / Epic 游戏是否提供 macOS 版本，基于玩家自有账号驱动 `DepotDownloader` / `SteamCMD` / `Legendary` 下载 macOS 包体，自动核验 `arm64` 切片后零 Xcode 打包推送。
  - **100% 纯 Python 零 Xcode 打包引擎 (`tools/macho.py`, `tools/stub_emitter.py`, `tools/pack_game.py`)**：完全不依赖 `clang`、`otool`、`lipo`、`vtool` 或 Xcode，纯 Python 即可完成 `arm64` 抽离、iOS 平台重标记、`MH_EXECUTE -> MH_DYLIB` 转换、加载命令重写、离线 iOS SDK 符号查漏（`tools/ios_sdk_index.txt.xz` + `tools/base_shims.json`）以及直接生成带 `MCStubObject` 继承与 ObjC/CFString/C 存根的 `libGameShim_*.dylib`，支持 macOS / Windows / Linux 直接打包！
  - **Steam & Epic / Heroic 一键扫描导入 (`tools/store_discovery.py`, `companion/maccontainer_companion.py`)**：自动只读扫描本机 Steam（`libraryfolders.vdf`、`appmanifest_*.acf`）、Epic Games Launcher（`.item` / `LauncherInstalled.dat`）与 Heroic / Legendary（`installed.json`）游戏库，检测 Apple Silicon (`arm64` / 通用二进制) 兼容性、自动抓取封面图并一键 ZIP64 打包无线推送至 iPad / iPhone；提供双语图形网页及双端一键启动脚本（`launch_mac.command` / `launch_windows.bat`）。
  - **端侧自签与 ZIP64 流式解包 (`container/selfsign.c`, `MCExtractZip`)**：导入 `.p12` 证书后直接在 iOS 设备端完成全量 Mach-O 递归重签，支持 >4 GB 大体积 ZIP64 游戏包流式解压。
  - **GitHub Actions CI 与 Releases 预编直装包 (`.github/workflows/`)**：自动构建无签名 `MacContainer-iPad.ipa`、`MacContainer-iPhone.ipa`（可直接用 AltStore / SideStore / LiveContainer 侧载安装）、`MacContainer-Universal-Shims.zip` 与 `MacContainer-Companion.zip`。
  - **iCloud Drive / 文件夹存档同步 (`container/cloud_saves.m`)**：支持启动前自动拉取、退后台自动上传存档。

### 已实机验证环境

- **iPad Pro / iPhone Air / iPhone Pro（ARM64，iOS/iPadOS 17+）**：实机验证 *Hades II*（原生 MetalFX + 去噪 RCAS + 三模式 Auto HDR + PS/Xbox/Switch 虚拟手柄与 DualSense 物理手柄）、*Cyberpunk 2077*（上游验证），以及 `probe/` 基础测试探针。

---

## 环境要求

### 普通玩家（直接侧载预编译 IPA + 免 Xcode 一键导游戏）
- 从 GitHub Releases / Actions 下载预编译的 `MacContainer-iPad.ipa` 或 `MacContainer-iPhone.ipa`，使用 AltStore / SideStore / LiveContainer 直接侧载安装。
- 下载 `MacContainer-Companion.zip`，**无需安装 Xcode**，仅需系统自带 Python 3 即可扫描本地 Steam / Epic 游戏库并一键打包无线推送至设备（Mac 双击 `companion/launch_mac.command`，Windows 双击 `companion/launch_windows.bat`）。
- 你自己合法拥有的原生 **`arm64` 或通用架构 (`x86_64 + arm64`)** macOS 游戏或应用。

### 从源码编译容器（开发者）
- 配备 Apple Silicon 的 Mac，已安装 Xcode 并登录 Apple 开发者账号（`brew install xcodegen`）。
- 开启开发者模式并已与 Mac 配对的 iPad 或 iPhone（`xcrun devicectl list devices` 可见）。

> 无需越狱、无需 JIT、无需运行时调试器。注意：Mono/JIT 运行时游戏（如 Unity Mono）无法在无 JIT 环境下运行，IL2CPP 与原生 C/C++/Swift/Metal 游戏不受此限。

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

### 方式二：从源码编译并安装 `MacContainer`（需 Xcode）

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

## 致谢与开源借鉴（社区礼仪声明）

本项目的诞生与演进深深受益于众多开源项目、原作者、行业标准与玩家研究社区的无私分享。我们在此对每一项借鉴与灵感来源致以诚挚感谢：

- **核心基石与上游项目**
  - **Ross Fisher ([`zorrobyte/macos-on-ios-public`](https://github.com/zorrobyte/macos-on-ios-public))** —— **上游原作者与核心基石**。开创性地设计并验证了 Mach-O 平台重标记、`gap.py` 缺失符号自动垫片、地址空间预留适配与 UIKit 桥接架构（MIT 协议）。本仓库完整保留其 Git 提交历史与版权声明。
- **图形增强、HDR、锐化与去色带**
  - **AMD GPUOpen 与 Timothy Lottes (`FidelityFX FSR 1.0 RCAS`)** —— `enh_rcas_sharpen` 锐化着色器借鉴并移植了 FSR 1.0 RCAS 对比自适应权重与 `FSR_RCAS_DENOISE` 孤立噪点抑制思想，并补充了低对比度门控。
  - **Filippo Tarpini / Pumbo (`PumboAutoHDR` / `RenoDX`)** —— 为 **Pumbo** 自动 HDR 模式提供了平滑高光肩部扩展、黑位保护与色彩饱和度补偿思路。
  - **Lilium / EndlesslyFlowering (`lilium-reshade`) 与 ITU-R BT.2446 Method A** —— 为 **BT.2446A** 对数扩张逆色调映射及低净空高动态保护曲线提供了关键参考。
  - **mpv (`deband`) 与 ReShade (`Deband.fx`)** —— 为融合在 Auto HDR 之前的零显存对称边缘保护 4 点采样去色带与防纯黑抬升 IGN 抖动提供了核心算法参考。
  - **RTX HDR / NHDR 研究社区** —— 为 **NHDR** 有理扩张曲线在 OLED / XDR 屏幕上的中灰保真映射提供了重要参考。
- **自适应 7.1 与空间音频管线**
  - **ITU-R BS.775-3 标准** —— 参考了标准的 `7.1 → 5.1 / 2.0` 多声道折叠与下混系数及限幅思路。
  - **Apple `AudioToolbox` (`AUSpatialMixer` `AmbienceBed`) 与 `AVAudioSession`** —— 依托苹果原生 `AmbienceBed` 实现 iOS 18+ 个性化空间音频（Personalized HRTF）与头部追踪、HDMI/USB-C 多声道 LPCM 零延迟透传以及 `LSSupportsGameMode` 蓝牙降延迟能力。
- **Core Haptics 震动与虚拟手柄**
  - **Apple `CoreHaptics` (`CHHapticEngine`) 与 `GameController` (`GCDeviceHaptics`)** —— 参考苹果官方触觉模型，构建面向 iPhone Taptic Engine 的「低锐度连续底波 + 高锐度瞬态纹理」双层合成器（物理手柄与 iPad 完全原路透传）。
  - **Moonlight iOS、Delta (Riley Testut)、RetroArch (libretro) 与 SDL2 社区** —— 借鉴移动端多点触控虚拟手柄人体工学排布（肩键/线性扳机、`L3/R3` 布局及 Xbox / PlayStation / Switch 按键符号规范）与双马达震动映射语义。
- **交互体验、云存档、免费账号引导与跨平台生态**
  - **S2Arm** —— 在外接电视独占输出（TV Dock）、移动端图形调优交互、基于系统文件夹选择器（`Security-Scoped Bookmark`）的 iCloud 存档同步思路，以及面向免费账号的 **「设置 → VPN 与设备管理」可视化新手引导** 上给予了重要启发。
  - **Sideloadly、SideStore、AltStore (Riley Testut)、GetMoreRam、`libimobiledevice` 与 `pymobiledevice3`** —— 借鉴了社区成熟的 7 天免费账号侧载、USB 配对管理与 `increased-memory-limit` 权限适配理念，启发了本项目插线/局域网自动续签与 Sideloadly 协同流程。
  - **SteamRE (`DepotDownloader`)、Valve (`SteamCMD`)、derrod (`Legendary`) 与 Heroic Games Launcher** —— 借鉴并对接其商店清单格式及玩家自主授权的跨平台 macOS 版本拉取能力。
  - **Tauri (`tauri-apps/tauri`) 与 Apple Inc.** —— 提供跨平台桌面应用外壳与 `Metal`、`MetalFX`、`GameController`、`CoreHaptics`、`AudioToolbox`、`AVFoundation`、`UIKit` 及 `Xcode` 底层框架支持。

如在参考借鉴中有所遗漏，欢迎随时提交 Issue 或 PR 指正，我们会第一时间补充致谢。

---

## 已知限制

- 仅支持原生 **Apple Silicon (`arm64`)** macOS 应用/游戏；不支持 Intel x86_64 构建或 Windows `.exe`（非 Wine/转译器方案）。
- **无 JIT**：iOS 非越狱环境下禁止动态 JIT，依赖 Mono/JIT 的游戏无法启动；原生编译的 IL2CPP 与 C/C++/Swift/Metal 游戏可运行。
- 预留超大虚拟地址空间的游戏引擎需要开启 `--bounded-reservations`。
- DRM、反篡改与商店客户端验证不在本项目支持范围内。

---

## 法律与安全声明

以下内容仅作风险提示，不构成法律建议：

- **仅限个人正版与自有设备**：请仅转换你合法购买并拥有的软件，且仅使用你自己的 Apple 开发者账号签名并安装到你自己的设备上；切勿安装他人打包分发的未知应用。
- **严禁分发**：请勿分享、传播或分发任何重签名后的应用、IPA 安装包或个人描述文件（`.mobileprovision` / `.p12`），切勿使用企业证书或提交至 App Store / TestFlight。
- **平台合规**：本项目完全依赖苹果官方开发签名与合法授权权限工作，不涉及越狱或绕过系统签名校验。请自行遵守游戏发行商的最终用户许可协议（EULA）及平台条款。
- **禁止破解用途**：严禁且不接受任何用于绕过 DRM、防篡改或正版校验的代码提交。
- **商标声明**：Apple、macOS、iOS、iPadOS、iPad、iPhone、Metal、MetalFX、Xcode 为 Apple Inc. 注册商标；Hades II 为 Supergiant Games 商标；Cyberpunk 2077 为 CD PROJEKT S.A. 商标；PlayStation/DualSense 为 Sony Interactive Entertainment 商标；Xbox 为 Microsoft 商标；Nintendo Switch 为 Nintendo 商标。文中提及仅用于说明兼容性与手柄按键布局。
- **开源许可**：[LICENSE](LICENSE) 中的 MIT 协议仅适用于本仓库源码本身，不涵盖任何游戏资源文件或 Apple 系统软件。
