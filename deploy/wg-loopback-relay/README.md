# MachBox Zero-Credential WireGuard Loopback Relay (`machbox-wg-relay`)

纯用户态 Rust (`boringtun`) 实现的零凭据回环反射中继，配合 App Store 官方免费 **WireGuard** 客户端即可替 iOS 设备提供 `10.7.0.1` 回环通道，摆脱 `LocalDevVPN` 下架与 `sing-box` 禁用限制。

## 安全与隐私设计
- **只反射 `peer_ip -> 10.7.0.1`**：丢弃所有非 `10.7.0.1` 目的地址流量，无法被当作翻墙代理或开放转发节点使用。
- **零凭据留存**：不上传、不存储用户的 `.mobiledevicepairing` 配对文件；调试握手全程仍由 iPhone 本地 `MachBoxJITHelper.appex` 完成。
- **无需特权/内核 TUN**：无需 `NET_ADMIN` 或 `root`，任意最低配 VPS / NAS / 本地 Docker 容器即可运行。

## 快速部署

### 1. 本机直接运行（macOS / Linux）
```bash
cargo run --release -p machbox-wg-relay -- serve \
  --listen 0.0.0.0:51820 \
  --endpoint YOUR_SERVER_IP:51820 \
  --http-bind 0.0.0.0:8080 \
  --config relay.json
```

### 2. Docker Compose 部署
```bash
cd deploy/wg-loopback-relay
WG_PUBLIC_ENDPOINT=your.domain.or.ip:51820 docker compose up -d
```

启动后，在 iPhone 端 MachBox 的「开启 JIT」页点击 **`🛡️ WireGuard 回环` → `⚡ 从中继地址获取配置`**，填入 `http://YOUR_SERVER_IP:8080` 即可一键生成并导入 `.conf` 到官方 `WireGuard` App。
