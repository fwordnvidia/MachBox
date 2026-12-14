# MachBox Roadmap / 待办事项

## 已完成阶段（最新）
- [x] **`v0.4.0` 全链路架构演进收官（Step 1–Step 6）**
  - **Step 1**：抽离跨端纯 Rust 核心库 `crates/machbox-core`（`MIT OR GPL-3.0-or-later`），打通 `aarch64-apple-ios` `libmachbox_core.a` + Panic-Safe C FFI（`machbox_core.h`），冻结 `tools/*.py` 旧核心脚本；
  - **Step 2**：实现单进程纯 Rust Steam 登录（QR/密码+2FA/Refresh Token）、首 Chunk `CPU_TYPE_ARM64` 防虚标智能选源器及 `rustls` + `pwrite` 零双倍空间流式下载器；
  - **Step 3**：随 `.ipa` 预置 21 个原生引擎宿主/垫片 `Frameworks/*.dylib`，实现 `keychain_vault`、手机端原生 Steam 商店下载 UI（双层后台保活）与新 Inode 原子 `.p12` 自签名闭环；
  - **Step 4**：落地 `main.m` 首行零分配冷启动票据分流器（Launcher / ARM 免 JIT / x86 Madeira 三态物理隔离）、三大运行前熔断守卫（IML 高内存 / `csops` JIT 向导 / 6 阶段崩溃黑匣子）、`upstream/madeira` 插件 ABI 及 `LICENSE-MACHBOX-EXCEPTIONS.md` 合规豁免；
  - **Step 5**：补齐 L2 `libfmod` P/Invoke 映射、充电空闲态单进程 Mono AOT 新 Inode 签名与混合执行、15 秒滞回热控护栏，以及跨 ARM/x86 统一手柄原生 HUD；
  - **Step 6**：将 `desktop/` 转型为纯 MIT 无线续签（全 `Frameworks/*.dylib` 无越权深签）与 ARM/x86 Wine Prefix 双向 Save Vault 冷备伴侣，全仓版本统一升级至 `0.4.0`。

- [x] **L2.1 阶段 a：`FNA / MonoGame` & 纯 `.NET IL` 免 JIT 运行时底座与换壳打包闭环**
  - 完成双目标 ARM64 `FNAHost.app`（macOS `libcoreclr.dylib` `MONO_AOT_MODE_INTERP_ONLY=8` + iOS Simulator/真机 `libmonosgen-2.0.dylib` `MONO_AOT_MODE_INTERP=5`、静态重联 `marshal-ilgen` + 预编 `libSystem.Private.CoreLib.aot.dylib` 跳板与匹配 iOS BCL）；
  - 完成离线 ARM64 `libsteam_api.dylib` C 空壳（`tools/steam_api_stub.c`）、`repack_fna()`、`engine_inspector.py` `L2`/`L3` 守卫分流与 `pack_game.py` iOS MonoVM/BCL 运行时切换，并通过 macOS 与 iOS 模拟器 `FNAProbe.dll` 端到端实测及单元测试回归。
- [x] **L2.1 真机首款代表作验证（iPhone Air · Windows《Stardew Valley》直推与 Day 1 新手教程全流程通关）**
  - 放行自包含 `.NET 6/8` 原生运行库白名单并清理 `.so.*`/重复框架 `.dylib`，修复 `AppKit_OpenGL.m` `setView:` 重复重建 renderbuffer 导致的每帧清屏黑屏；
  - 统一底层通用 Shim 显示/输入模型：重构 `AppKit.m` / `CoreGraphics.m` / `AppKit_OpenGL.m` / `AppKit_MetalEnhancer.m`（统一 `ShimComputeVirtualDisplay` 1×/2× 虚拟 macOS 显示分辨率、`>=720p` 逻辑下限与 `CAEAGLLayer`/`CAMetalLayer` 比例映射），补全 `AppKit.m` `gPressedMouseButtons` 与 `interpretKeyEvents:` 以及 `CoreServices.m` `UCKeyTranslate` 美式键盘映射；
  - iPhone Air 真机实测《Stardew Valley》（`1831×843`）全程稳定 60 FPS（`16.7 ms` / CPU `30–65%` / RAM `763–980 MB` / 48 kHz 音频 / `SHIM_GL` 零报错），完成主菜单 → 捏脸输字建档 → 拆防风草种子礼盒 → 出门犁地播种浇水 → 背包界面 → 睡觉过夜至第 2 天（`Tue. 2`）并落盘 `Box_456416668` 存档。

- [x] **Joy-Con 2 切后台再切回前台断连且无法自动重连（需长按 SYNC 重新配对）**
  - 已在 `AppKit_NS2Controller.m` 改用 `ns2_suspend()` 退后台保活链路（并保留原关闭兜底）+ 回前台优先 `ns2_resume()`、若已断开则绕过 3s 节流立即触发 `ns2_rescan()`；在 `NS2Transport.m` 抽离 `connectRememberedPeripherals` 让 `rescan` 也直接发起 `retrievePeripheralsWithIdentifiers:` 记住设备直连，并在 `build_container.py` 启用 `UIBackgroundModes=["bluetooth-central"]`。已通过单元测试与真机启动日志验证（物理手柄切后台手感待真机实操验收）。
- [x] **AirPods 摘下再戴上后游戏彻底无声**
  - 已在 `AudioUnit.m` 新增 `ShimIsOutputUnitRunning` / `ShimConfigureRemoteIOOutputEx` / `ShimEnsureStartedUnitsRunning`，在 `AVAudioSessionRouteChangeNotification`、`InterruptionNotification`、`MediaServicesWereResetNotification` 及 `UIApplicationDidBecomeActiveNotification` 下重新激活 `AVAudioSession`、强制重启已停止的 RemoteIO 输出单元，并提供最多 3×350 ms 有界重试。已通过 `-Wall -Werror` 编译、单元测试及真机容器安装（物理 AirPods 摘戴恢复待真机实操验收）。
- [x] **FNA / MonoGame 退出回调 `Process.Kill()` `PlatformNotSupportedException` 拦截**
  - 已在 `tools/fna_host.m` 通过 `mc_pinvoke_override` 拦截 `libSystem.Native` 的 `SystemNative_Kill`（自杀返回 `_exit(0)`）与 `SystemNative_ConfigureTerminalForChildProcess`，并在 `tools/build_fna_runner.py` staging 桌面端 `System.Diagnostics.Process.dll` 后通过 ECMA-335 IL 修补令 `get_PlatformDoesNotSupportProcessStartAndKill()` 返回 `false`。已于 iPhone Air 真机点击《Stardew Valley》主菜单 `EXIT` 实测通过（`exit code 0`，`ErrorLogs/` 新增错误 0 条）。

## 近期计划 (Next Up)
- [ ] **L2.1 阶段 b 性能收口：离线 Mono Full AOT 加速流水线 & 可选 FMOD 桥接**
  - 按大场景性能需要补入宿主机 Mono 离线 Full AOT 与 FMOD 可选桥接。
- [ ] **GodotSteam / `luasteam` 局域网与 P2P 联机仿真模块**
  - 为依赖 `GodotSteam` / `luasteam` 大厅与 P2P 发包的游戏（如《恶魔轮盘》）实现类似 Goldberg LAN Emulator 的离线局域网/直连联机垫片，并支持单游戏放开局域网权限（iPad ↔ iPad / iPad ↔ PC）。
- [ ] **L1 剩余轻量引擎（RPG Maker MV/MZ & Ren'Py）真机过教程实测**
  - 挑代表作完成 `RpgMakerHost`（`WKWebView`）与 Ren'Py 在物理 iPad Pro 上进入开局与交互的真机实操验收。
- [ ] **Godot 3 GLES3 局部粒子/Blend 黑块与启动 GPU Hang 排查**
  - 针对《Banana Hell》关闭 MSAA 后仍偶发的 `PLAY` 后方黑块与启动单次 `MTLCommandBufferErrorDomain Code=2`，排查对应 GLES3 Shader/Blend 状态在 `AppleMetalGLRenderer` 上的表现差异。
- [ ] **旧版固定管线 OpenGL 1.x/2.1 与 LÖVE 0.10 游戏逐步兼容适配**
  - 为桌面 OpenGL 1.x/2.1 及 LÖVE 0.10 固定管线游戏（如《Kingdom Rush》）逐步补充固定管线转译 / 运行时适配，不直接将其标记为永久不支持。
- [x] **自动升档推荐（60 → 80 / 120 FPS）真机调优与交互闭环**
  - 已在 `DevicePerfProfile.h` 新增 `shim_compute_dvfs_adjusted_gpu_limit`（轻薄机型 1.12× DVFS 弹性放宽，封顶 `targetBudgetMs * 0.82`）与 `shim_should_downgrade_or_suppress_boost`，对 `sustainedFactor < 0.85 && steamDemandScore > 35` 压制 120 FPS 次级升档并优先推荐 80 FPS；
  - 已完善顶部轻提示胶囊（`>=36pt`、`safeAreaInsets.top + 8pt`、8.0s 自动淡出移除、`MCPerGameFrameCaps` 单游戏持久化）与 `SHIM STATS` / `SHIM ENHANCE` 的 `fps_cap/p95_ms/jitter_ms/thermal` 遥测，并于 iPhone Air 真机触发 `60 -> 80 FPS` 升档提示。
- [x] **80 FPS ProMotion 锁帧档位与多档位帧生成/MSAA/后台真机修复验证**
  - iPhone Air 真机实测《Disco Elysium》`80 FPS`（`12.50 ms`、`4x MSAA`、`metalfx+rcas + NHDR`）、`30 FPS`（`33.35 ms`、`jitter_ms=0.00`）及 `30 FPS + FrameGen 2×`（修复 `queueBusy` 隔帧丢弃与 `afterMinimumDuration` 覆盖导致锁死 45 FPS 的问题，实测稳定 `60.0 FPS` 输出、`mid=150/150`、`jitter_ms=0.00`）；
  - 修复 iOS MSAA `sampleCount` 上限钳制（`8x -> 4x`）与 `Private` 存储模式守卫（消除开启抗锯齿紫屏，`failed=0`），修复后台门控跨线程死锁（非阻塞丢帧 + 异步回调放行），修复 Joy-Con 2 `connectRememberedPeripherals` 返回值与 `.mc_ns2_bond_host` 自动种子迁移，并虚拟化 `CAMetalLayer.framebufferOnly` 消除《Hades II》运行中黑屏闪烁。
- [x] **真 5.1 / 7.1 多声道空间音频探针校验 & Stage 01 真机回归报告**
  - 新增 `tools/surround_audio_probe.c` 与 `tools/device_stage01_regression.py`，在 iPhone Air + AirPods Pro 真机完成 `active_mask=0x3F -> spatial_bed_5_1` 与 `active_mask=0xFF -> spatial_bed_7_1` 实测并生成 `build/stage01_regression_report.md`（未触发的物理锁屏/实体唤醒诚实标记为 `PENDING_PHYSICAL_ACTION` / `SKIPPED_HARDWARE_NOT_CONNECTED`）。

## 抢先体验中 (Beta Channel)
- [ ] **Save Vault 存档保险箱与一键回滚**（6 层安全校验 + WebDAV / LAN / iCloud Drive + 桌面端管理界面）的真机跨设备同步回归测试。
- [ ] **Steam 推荐配置自动解析入库**（`hardware_profile`）端到端拉取打包实测。
- [ ] **掌机多设备与蓝牙手柄回归**：iPhone Air、iPad Pro/Air 及外接实体手柄（Joy-Con 2 / Xbox / DualSense；注：iPhone 外接电视 HDMI 场景已正式砍掉，专注掌机 + AirPods 空间音频体验）。

## 本体彻底完工后规划 (Post-Core)
- [ ] **触感配置社区共享生态**：待 MachBox 本体（含本地 Core Haptics Phase 2 调试工作台）全部完成后，再上线社区声明式 `.ahap` / `index.json` 远程配置源。
