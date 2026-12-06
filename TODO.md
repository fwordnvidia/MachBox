# MachBox Roadmap / 待办事项

## 近期计划 (Next Up)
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
- [ ] **多设备外设回归**：iPad Pro/Air、外接 4K HDR 电视（独占/镜像）、以及外接实体手柄（Xbox / DualSense）。
