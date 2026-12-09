# MachBox Roadmap / 待办事项

## 已完成阶段（最新）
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
- [ ] **自动升档推荐（60 → 80 / 120 FPS）真机调优与交互闭环**
  - 针对轻薄机型（如 iPhone Air）在高负载场景下 GPU DVFS 降频导致的帧耗时上升，微调升档余量判断阈值；
  - 完成局内顶部轻提示胶囊的真机点击切档、单游戏持久化与自动消失手感验证。
- [ ] **80 FPS ProMotion 锁帧档位长局稳态实测**
  - 校验 80 Hz LTPO（`12.5 ms`）档位在长时间游玩下的帧时间均匀度与温控表现。
- [ ] **真 5.1 / 7.1 多声道游戏校验 & AirPods 续航对照**
  - 使用原生输出 5.1 / 7.1 环绕音轨的 macOS 游戏测试 `active_mask=0x3F / 0xFF → spatial_bed_5_1 / 7_1`；
  - 对比关闭 iOS「游戏模式」前后 AirPods 的续航差异。

## 抢先体验中 (Beta Channel)
- [ ] **Save Vault 存档保险箱与一键回滚**（6 层安全校验 + WebDAV / LAN / iCloud Drive + 桌面端管理界面）的真机跨设备同步回归测试。
- [ ] **Steam 推荐配置自动解析入库**（`hardware_profile`）端到端拉取打包实测。
- [ ] **掌机多设备与蓝牙手柄回归**：iPhone Air、iPad Pro/Air 及外接实体手柄（Joy-Con 2 / Xbox / DualSense；注：iPhone 外接电视 HDMI 场景已正式砍掉，专注掌机 + AirPods 空间音频体验）。

## 本体彻底完工后规划 (Post-Core)
- [ ] **触感配置社区共享生态**：待 MachBox 本体（含本地 Core Haptics Phase 2 调试工作台）全部完成后，再上线社区声明式 `.ahap` / `index.json` 远程配置源。
