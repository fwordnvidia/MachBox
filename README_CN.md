# macos-game-to-ios

**[English](README.md)** | **简体中文**

> **致敬与基础来源：本项目基于 [`zorrobyte/macos-on-ios-public`](https://github.com/zorrobyte/macos-on-ios-public)（MIT 协议）构建**，完整保留上游 Git 提交历史与原作者版权信息。
>
> 非官方开源技术研究项目，与 Apple、Valve、Supergiant Games、CD PROJEKT、AMD、NVIDIA、Sony、Microsoft 或 Nintendo 均无任何关联或背书关系。使用前请阅读[法律与安全声明](#法律与安全声明)。

无需修改游戏源码或重新编译，将**原生 Apple Silicon (`arm64`) macOS 游戏与应用**直接运行在 **iPad 和 iPhone** 上。核心原理是在不破坏系统签名机制的前提下，对 Mach-O 平台标记、动态库路径与加载目录进行重定位，并通过自研 `UIKit`、`Metal`、`MetalFX` 与 `GameController` 垫片（Shim）桥接缺失的 macOS 系统框架（`AppKit`、`CoreGraphics`、`IOKit`、`AudioUnit`、`Carbon` 等）。

---

## 核心特性与相对上游的增强

- **一体化游戏容器启动器 (`container/`)**：
  - 磨砂玻璃主机风格界面，支持 **画廊模式** 与 **网格模式** 切换、自动解析 `.icns`/资源图标、提取封面主题氛围光，并针对 **iPad 与 iPhone 横屏安全区** 做了完整自适应。
  - **中英文双语界面**：默认自动跟随 iOS 系统语言，同时可在 **控制中心 → 帧率与监控 → 界面语言 / Language** 中实时一键切换（`跟随系统 / 中文 / English`）；局域网网页控制台亦支持双语实时切换。
  - 完整支持 **物理手柄与外接键盘** 导航，同时兼顾纯触控操作。
- **Metal 图形与显示增强管线 (`shim/overrides/AppKit_MetalEnhancer.m`)**：
  - **MetalFX 空间超分 + 原生 `MTLFXTemporalScaler` 透传**：当游戏自身启用了原生时间超分时自动让路透传，避免双重缩放损失画质。
  - **去噪版 AMD FidelityFX RCAS 自适应锐化**：移植 RCAS 对比自适应锐化，结合 `FSR_RCAS_DENOISE` 孤立噪点抑制、3% 低对比度门控与先行限幅顺序，在不放大暗部/渐变噪点的前提下显著恢复细节锐度。
  - **三模式自动 HDR（EDR 逆色调映射）**：
    - **NHDR 原味**：中灰几乎 1:1 保留，高光自然推向屏幕峰值亮度。
    - **Pumbo 均衡**：平滑高光肩部扩展 + 黑位保护 + 饱和度补偿。
    - **BT.2446A 鲜明**：对数扩张 + 黑位压缩保护，适合暗调画面与软 EDR LCD 屏幕。
  - **Metal 光流 2× 插帧与精准 VSync 控帧**：基于亮度光流场合成中间帧，静止 UI 自动防撕裂混合，配合单队列串行呈递与 `120 Hz` ProMotion 控距。
  - **外接电视主机模式**：支持 **电视独占输出（TV-Only）**（1:1 原生输出至外屏，本机显示可纯黑息屏的省电控制台）与 **异步 HDR 镜像**。
  - **实时性能监控浮窗 (`AppKit_PerfHUD.m`)**：可拖拽贴边悬浮窗，实时展示 FPS 曲线、渲染→输出帧率、CPU/RAM 占用条、温控状态与超分/HDR 状态。
- **自定义多点触控虚拟手柄 (`AppKit_InputOverlay.m`)**：
  - 原生实现多点触控虚拟手柄，补齐 **`L1 / L2 / L3`**、**`R1 / R2 / R3`**、**`Menu / Options`**、双摇杆与十字键，通过 `GCController` 扩展手柄接口无缝接入游戏。
  - 支持在 **Xbox (`ABXY`)**、**PlayStation (`✕○□△`)**、**Nintendo Switch (`BAYX`)** 三种布局间实时切换，并完整保留苹果原生 `GameController.framework` 对物理蓝牙/有线手柄的即插即用支持。
- **免 Xcode 工作流、伴侣端与云存档**：
  - **端侧自签引擎 (`container/selfsign.c`)**：导入 `.p12` 证书后即可直接在手机/平板端完成 Mach-O 重签。
  - **跨平台局域网伴侣 (`companion/maccontainer_companion.py` & `container/lan_import.m`)**：同一 Wi-Fi 下可直接从 macOS / Windows / Android 浏览器或命令行推送 `.zip` 游戏包、`.p12` 证书与画质预设。
  - **iCloud Drive / 文件夹存档同步 (`container/cloud_saves.m`)**：支持启动前自动拉取、退后台自动上传存档。

### 已实机验证环境

- **iPad Pro / iPhone Air / iPhone Pro（ARM64，iOS/iPadOS 17+）**：实机验证 *Hades II*（原生 MetalFX + 去噪 RCAS + 三模式 Auto HDR + PS/Xbox/Switch 虚拟手柄与 DualSense 物理手柄）、*Cyberpunk 2077*（上游验证），以及 `probe/` 基础测试探针。

---

## 环境要求

- 配备 Apple Silicon 的 Mac，已安装 Xcode 并登录 Apple 开发者账号（`brew install xcodegen`）。
- 开启开发者模式并已与 Mac 配对的 iPad 或 iPhone（`xcrun devicectl list devices` 可见）。
- 你自己合法拥有的原生 `arm64` macOS 游戏或应用（`lipo -archs <可执行文件>` 需包含 `arm64`）。

> 无需越狱、无需 JIT、无需运行时调试器。注意：Mono/JIT 运行时游戏（如 Unity Mono）无法在无 JIT 环境下运行，IL2CPP 与原生 C/C++/Swift/Metal 游戏不受此限。

---

## 快速上手

### 1. 配置本地签名环境变量（请勿提交到仓库）

```sh
cp env.local.sh.example env.local.sh
# 编辑 env.local.sh，填入你自己的 UDID、TEAM、IDENTITY、BUNDLE_PREFIX 和缓存目录 T
source env.local.sh
```

### 2. 生成描述文件并编译安装 `MacContainer.app`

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

### 3. 打包游戏并无线推送 / 独立转换

```sh
# 将原生 arm64 macOS .app 打包为 MacContainer 游戏包目录
python3 tools/pack_game.py "/path/to/MyGame.app" "$T/games/my_game" --unsigned

# 方式 A：启动局域网伴侣网页端无线推送（或打开容器内「游戏与工具 → 局域网伴侣」）
python3 companion/maccontainer_companion.py web --open

# 方式 B：沿用上游独立 App 转换流程
tools/make_profile.sh "${BUNDLE_PREFIX}.mygame" com.apple.developer.kernel.increased-memory-limit
UDID="$UDID" CONVERT_ARGS="..." tools/run_app.sh "/path/to/MyGame.app" "${BUNDLE_PREFIX}.mygame"
```

### 运行单元测试

```sh
python3 -m unittest discover -s tools -p 'test_*.py' -v
```

---

## 致谢与开源借鉴（社区礼仪声明）

本项目的诞生与演进深深受益于以下开源项目、作者与研究社区的贡献，在此致以诚挚感谢：

- **Ross Fisher ([`zorrobyte/macos-on-ios-public`](https://github.com/zorrobyte/macos-on-ios-public))** —— **上游原作者与核心基石**。感谢作者开创性地设计并验证了整套 Mach-O 平台重标记、`gap.py` 缺失符号自动垫片、地址空间预留适配与 UIKit 桥接架构（MIT 协议）。本仓库完整保留其提交历史与版权声明。
- **AMD GPUOpen 与 Timothy Lottes (`FidelityFX FSR 1.0 RCAS`)** —— 本容器中的 `enh_rcas_sharpen` 锐化着色器借鉴并移植了 FSR 1.0 RCAS 对比自适应权重与 `FSR_RCAS_DENOISE` 孤立噪点抑制思想，并在此基础上补充了低对比度门控。
- **Filippo Tarpini / Pumbo (`PumboAutoHDR` / `RenoDX`)** —— 为本项目的 **Pumbo** 自动 HDR 模式提供了平滑肩部高光扩展、黑位保护与色彩饱和度补偿思路。
- **Lilium / EndlesslyFlowering (`lilium-reshade`) 与 ITU-R BT.2446 Method A** —— 为 **BT.2446A** 对数扩张逆色调映射及黑位压缩保护曲线提供了重要参考。
- **RTX HDR / NHDR 研究社区** —— 为 **NHDR** 有理扩张曲线在高动态范围 OLED / XDR 屏幕上的中灰保真映射提供了模型拟合灵感。
- **S2Arm** —— 在外接电视独占输出（TV Dock）交互设计及移动端图形参数调优体验上给予了重要启发。
- **Moonlight iOS、Delta (Riley Testut)、RetroArch (libretro) 与 SDL2 社区** —— 借鉴了经过大量玩家验证的移动端多点触控虚拟手柄人体工学排布（肩键/线性扳机区、L3/R3 布局及 Xbox / PlayStation / Switch 按键符号规范），并基于 Apple 原生 **`GameController.framework`** 完成事件桥接。
- **Apple Inc.** —— 提供 `Metal`、`MetalFX`、`GameController`、`CoreGraphics`、`AVFoundation`、`UIKit` 与 `Xcode` 工具链支持。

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
