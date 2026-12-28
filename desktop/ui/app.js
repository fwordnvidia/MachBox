// MachBox Desktop Frontend (100% Pure-Rust Tauri IPC — zero Python/HTTP sidecar)

const invoke = (cmd, args = {}) => {
  if (window.__TAURI__ && window.__TAURI__.core && window.__TAURI__.core.invoke) {
    return window.__TAURI__.core.invoke(cmd, args);
  }
  return Promise.reject(new Error("MachBox Tauri IPC 尚未就绪"));
};

const listenEvent = (name, handler) => {
  if (window.__TAURI__ && window.__TAURI__.event && window.__TAURI__.event.listen) {
    return window.__TAURI__.event.listen(name, handler);
  }
  return Promise.resolve(() => {});
};

let CUR_LANG = localStorage.getItem("mc_lang")
  || ((navigator.language || "").toLowerCase().startsWith("zh") ? "zh" : "en");
let LAST_SAVE_OVERVIEW = null;
let LAST_UPDATE_RES = null;
let LAST_SCANNED_GAMES = [];
let ACTIVE_JOB_ID = null;
let ACTIVE_JOB_IS_UPDATE = false;
let QR_DISMISSED_FOR_JOB = null;
const OPEN_TM_DRAWERS = new Set();

const I18N = {
  zh: {
    app_title: "MachBox Desktop",
    app_sub: "v0.8.0 可选桌面伴侣 · 手机已支持独立下载换壳 · L1/L2 离线预检 & .mbsc 着色器包核验 · 7 天无线续签",
    btn_auto_scan: "自动找设备",
    btn_connect: "连接设备",
    tab_onboard: "1. 新手安装与免费账号",
    tab_games: "2. 游戏扫描与扫码拉取",
    tab_saves: "3. 存档保险箱与同步",
    tab_resign: "4. 7 天自动续签",
    tab_remote: "5. 远程画质/音频/手柄",
    tab_updates: "6. 更新与通道",
    ob_title: "免费 Apple 账号安装引导（无需购买 688 开发者账号）",
    ob_desc: "所有导入的游戏都运行在同一个 MachBox 容器内，在免费 7 天签名规则下只占 1 个 App 名额。",
    ob_s1_title: "第 1 步 · USB 连接并开启 iOS 开发者模式",
    ob_s1_desc: "用数据线连接 iPhone / iPad，在手机端进入「设置 → 隐私与安全性 → 开发者模式」打开开关并重启。",
    ob_s2_title: "第 2 步 · 信任开发者证书（必做）",
    ob_s2_desc: "使用 Sideloadly / SideStore 安装好 MachBox 后，打开前先在手机上信任证书：",
    ob_crumb: "iOS 设置 → 通用 → VPN 与设备管理",
    ob_mock_r1: "开发者 APP",
    ob_mock_r2: "信任 \"你的 Apple ID 邮箱...\"",
    ob_mock_tap: "点击并信任",
    ob_mock_r3: "已验证 ✓",
    ob_btn_sideloadly: "启动 Sideloadly 安装 IPA",
    ob_btn_verify: "我已信任 · 验证设备状态",
    ob_s3_title: "第 3 步 · 大内存权限与免重签同步（可选）",
    ob_s3_desc: "核对大内存扩展权限（IML），并可将签名证书 .p12 通过局域网发给手机端，让新导入的游戏与容器保持同一签名。",
    ob_btn_syncp12: "同步 .p12 证书到设备",
    ob_btn_dl_sl: "下载 Sideloadly",
    ob_btn_dl_ss: "下载 SideStore",
    g_local_title: "本机游戏库扫描与一键导入（无需 Xcode）",
    g_local_sub: "自动识别本机可直跑 macOS ARM64 游戏、可零 JIT 转制的轻量引擎游戏（RPG Maker / Love2D / Godot），以及 Windows 下官方支持 macOS 版的热门游戏。",
    st_all: "全部平台 (Steam + Epic)",
    extra_ph: "可选：自定义 SteamLibrary 或 Epic 游戏文件夹路径",
    compat_only: "只看可导入游戏（可直跑 / 可重打包 / 可扫码拉取 macOS 版）",
    show_geek: "显示仅 Windows 不适用游戏",
    btn_scan: "扫描本机游戏库",
    fetch_title: "跨平台 Steam macOS ARM64 扫码拉取（Windows 玩家专用）",
    fetch_desc: "Windows 版 Steam 默认只下载 .exe。输入任意 Steam AppID，或点击上方卡片的「扫码拉取 macOS 版」，即可用手机 Steam 扫码登录你自己的账号，自动拉取正版 macOS Apple Silicon (arm64) 游戏包并零 Xcode 打包推送到手机。",
    lbl_appid: "Steam AppID（纯数字）",
    lbl_auth_mode: "登录方式",
    auth_qr: "手机 Steam 扫码登录（推荐 · 无需输密码）",
    auth_pw: "账号密码登录",
    lbl_user: "Steam 账号用户名",
    btn_check_mac: "1. 查询是否支持 macOS",
    btn_fetch_push: "2. 扫码拉取并打包推送到手机",
    btn_fetch_zip: "仅拉取并生成 ZIP",
    manual_title: "手动导入本地游戏（.app / 解压目录 / 已打包 ZIP）",
    btn_push_manual: "一键打包并推送",
    btn_zip_manual: "仅打 ZIP",
    toggle_logs: "查看详细处理日志",
    sv_hero_title: "PC 原始存档保险箱 & 时光机回滚",
    sv_hero_sub: "已开启防误覆盖保护：电脑首次主档自动锁定，每次写入前必拍快照，随时可一键撤销。",
    sv_refresh: "刷新保险箱",
    sv_ch_title: "第 1 步 · 选择电脑与手机存档同步方式",
    sv_ch_lan_t: "同 Wi-Fi 局域网直传",
    sv_ch_lan_d: "Windows + iPhone 最省心，免注册网盘账号，在家同一 Wi-Fi 点一下即可同步。",
    sv_ch_ic_t: "iCloud Drive（苹果原生）",
    sv_ch_ic_d: "Mac 玩家首选，国内直连无需翻墙。Windows 版 iCloud 易卡顿，Win 用户建议选局域网或 WebDAV。",
    sv_ch_wd_t: "WebDAV 网盘（坚果云 / NAS）",
    sv_rec_badge: "推荐",
    sv_cross_badge: "全平台",
    sv_ic_lbl: "iCloud Drive 同步目录（Mac）",
    sv_wd_url: "WebDAV 服务器地址",
    sv_wd_path: "远程文件夹",
    sv_wd_user: "账号 / 邮箱",
    sv_wd_pass: "应用专用密码",
    sv_wd_tip: "提示：使用坚果云时请在网页端「账户信息 → 安全选项」新建第三方应用密码。",
    sv_wd_test: "测试读写连接",
    sv_save_cfg: "保存设置",
    sv_sec_title: "第 2 步 · PC 存档防误覆盖策略",
    sv_m_conf_t: "🛡️ 写保护 · 回写前确认（推荐）",
    sv_m_conf_d: "PC → 手机自由推送；手机 → PC 先停在暂存区做 6 项体检，经你确认且先快照当前 PC 后再写入。",
    sv_m_ro_t: "🔒 PC 只读保险模式",
    sv_m_ro_d: "严格单向只把 PC 存档镜像到手机，永远不会改动电脑 Steam/Epic 原存档目录。",
    sv_m_auto_t: "⚡ 智能自动双向",
    sv_m_auto_d: "手机正常退出且 6 项安全体检全部通过时自动备份并应用；发现闪退、0 字节或冲突时仍强制拦截。",
    sv_games_title: "第 3 步 · 游戏存档管理与时光机回滚",
    sv_btn_add_custom: "+ 添加自定义游戏存档目录",
    sv_cf_name: "游戏名称",
    sv_cf_pc: "电脑存档文件夹路径",
    sv_cf_ios: "手机端相对路径（可选）",
    sv_cf_save: "添加到保险箱",
    sv_cf_cancel: "取消",
    rs_title: "7 天免费签名自动续签（插线 / 同 Wi-Fi 自动提醒与续期）",
    rs_desc: "关闭主窗口后自动缩入系统托盘，每 30 分钟检查描述文件剩余有效期，到期前自动拉起 Sideloadly 或推送局域网 .p12 证书。",
    rs_backend: "续签方式",
    rs_thresh: "提前多久触发续签提醒",
    rs_en: "开启托盘定时检查",
    rs_usb: "插线时自动触发",
    rs_lan: "同 Wi-Fi 时自动触发",
    rs_iphone: "设备是 iPhone（非 iPad）",
    rs_save: "保存续签策略",
    rs_check: "检查是否需要续签",
    rs_force: "立即触发续签",
    rc_title: "手机端画质超分、空间音频与触感远程配置",
    rc_desc: "无需在手机小屏幕上点来点去，一键下发到已连接的 iPhone / iPad。",
    rc_apply: "立即下发配置到已连接设备",
    up_title: "双通道在线更新（桌面端与手机端 IPA 一站下载）",
    up_desc: "下载最新手机端 IPA 后，将自动关联至「7 天自动续签」路径，点击即可拉起 Sideloadly 覆盖更新，保留手机内已有游戏和存档。",
    up_channel_lbl: "更新通道",
    up_ch_stable: "正式版 Stable（真机验证稳定）",
    up_ch_beta: "抢先体验 Beta（最新特性与测试）",
    up_auto_lbl: "启动软件时自动检查更新",
    up_btn_check: "立即检查更新",
    up_btn_dl_desktop: "下载桌面端安装包",
    up_btn_dl_ipad: "下载 iPad IPA",
    up_btn_dl_iphone: "下载 iPhone IPA",
    up_btn_web: "打开 GitHub 发布页",
    l1l2_title: "v0.8 离线 L1/L2 免 JIT 原地换壳预检",
    l1l2_desc: "输入本地 Windows 游戏文件夹或 .exe / .pck / .love 文件路径，纯离线识别引擎层级（L1/L2/L3/L4）、可替换运行库与阻塞 DLL，判断是否支持手机端免 JIT 原生 ARM64 换壳。",
    l1l2_ph: "粘贴本地游戏文件夹、Game.exe、game.pck 或 demo.love 路径",
    l1l2_btn: "开始预检",
    mbsc_title: ".mbsc 着色器预热包离线解析与核验",
    mbsc_desc: "读取本地 shader_warmup.mbsc 文件头与 Manifest 清单并校验 SHA-256 完整性；可选填入目标引擎构建号与 GPU 架构（如 apple9 / apple8）做设备兼容性比对。",
    mbsc_ph: "粘贴本地 shader_warmup.mbsc 文件路径",
    mbsc_btn: "解析与校验",
    mbsc_build_lbl: "期望引擎构建号（可选）",
    mbsc_gpu_lbl: "期望 GPU 架构（可选）",
  },
  en: {
    app_title: "MachBox Desktop",
    app_sub: "v0.8.0 Companion · Phone-First Direct Install · Offline L1/L2 Inspector & .mbsc Shader Bundle Verifier",
    btn_auto_scan: "Find Devices",
    btn_connect: "Connect",
    tab_onboard: "1. Free Account Setup",
    tab_games: "2. Games & QR Fetch",
    tab_saves: "3. Save Vault & Sync",
    tab_resign: "4. 7-Day Auto-Resign",
    tab_remote: "5. Remote Control",
    tab_updates: "6. Updates & Channels",
    ob_title: "Free Apple Account Interactive Setup Guide (7-Day Developer Profile)",
    ob_desc: "All imported games run inside the single MachBox container, using only 1 app slot and 1 App ID.",
    ob_s1_title: "Step 1 · USB Connection & iOS Developer Mode",
    ob_s1_desc: "Connect your iPad/iPhone with USB so iOS reveals Settings → Privacy & Security → Developer Mode. Turn it ON and reboot.",
    ob_s2_title: "Step 2 · Trust Developer App (Required)",
    ob_s2_desc: "After installing MachBox via Sideloadly or SideStore, trust your developer certificate before opening:",
    ob_crumb: "iOS Settings → General → VPN & Device Management",
    ob_mock_r1: "DEVELOPER APP",
    ob_mock_r2: "Trust \"your-apple-id@...\"",
    ob_mock_tap: "Tap & Trust",
    ob_mock_r3: "Verified ✓",
    ob_btn_sideloadly: "Launch Sideloadly with IPA",
    ob_btn_verify: "I Trusted It · Verify Connection",
    ob_s3_title: "Step 3 · Increased Memory Limit (IML) & .p12 Cert Sync",
    ob_s3_desc: "Checks increased-memory-limit (IML) on your provisioning profile and syncs .p12 to the device container.",
    ob_btn_syncp12: "Sync .p12 Certificate",
    ob_btn_dl_sl: "Get Sideloadly",
    ob_btn_dl_ss: "Get SideStore",
    g_local_title: "Local Game Library Scan & 1-Click Import (Zero Xcode)",
    g_local_sub: "Detects playable macOS ARM64 bundles, zero-JIT repackable engines (RPG Maker / Love2D / Godot), and Windows games that offer an official macOS version on Steam.",
    st_all: "All Stores (Steam + Epic)",
    extra_ph: "Optional: custom SteamLibrary or Epic folder path",
    compat_only: "Importable only (Ready / Repackable / macOS Fetchable)",
    show_geek: "Show Windows-only games",
    btn_scan: "Scan Local Libraries",
    fetch_title: "Cross-Platform Steam macOS ARM64 QR Fetcher (Windows & Mac)",
    fetch_desc: "On Windows, native Steam only downloads .exe files. Enter any Steam AppID or click 'QR Fetch macOS' on a game card to scan with your Steam mobile app and pull the official macOS ARM64 depot straight to iOS.",
    lbl_appid: "Steam AppID (numeric)",
    lbl_auth_mode: "Sign-in Method",
    auth_qr: "Steam Mobile QR Scan (Recommended · Passwordless)",
    auth_pw: "Account Username & Password",
    lbl_user: "Steam Username",
    btn_check_mac: "1. Check macOS Support",
    btn_fetch_push: "2. QR Fetch + Pack & Push",
    btn_fetch_zip: "Fetch & Pack ZIP Only",
    manual_title: "Manual Import: .app Bundle / Unpacked Folder / Packed .zip",
    btn_push_manual: "Pack & Push",
    btn_zip_manual: "ZIP Only",
    toggle_logs: "Show Detailed Technical Logs",
    sv_hero_title: "PC Master Save Vault & Time Machine Rollback",
    sv_hero_sub: "Anti-overwrite protection active: original PC saves are auto-locked, and every write or rollback snapshots PC first.",
    sv_refresh: "Refresh Vault",
    sv_ch_title: "Step 1 · Choose Save Sync Channel",
    sv_ch_lan_t: "Same Wi-Fi (LAN Direct)",
    sv_ch_lan_d: "Best for Windows + iPhone. Zero cloud accounts, transfers directly over home Wi-Fi.",
    sv_ch_ic_t: "iCloud Drive (Apple Native)",
    sv_ch_ic_d: "Best for Mac + iPhone. Native & zero-login. On Windows, LAN or WebDAV is more reliable.",
    sv_ch_wd_t: "WebDAV Cloud (Jianguoyun / NAS)",
    sv_rec_badge: "Recommended",
    sv_cross_badge: "Cross-Platform",
    sv_ic_lbl: "iCloud Drive Sync Folder (Mac)",
    sv_wd_url: "WebDAV Server URL",
    sv_wd_path: "Remote Folder",
    sv_wd_user: "Username / Email",
    sv_wd_pass: "App Password",
    sv_wd_tip: "Tip: On Jianguoyun, create a third-party App Password in Security Settings.",
    sv_wd_test: "Test Connection",
    sv_save_cfg: "Save Settings",
    sv_sec_title: "Step 2 · PC Master Safety Policy",
    sv_m_conf_t: "🛡️ Write-Protected (Recommended)",
    sv_m_conf_d: "PC → Mobile pushes freely. Mobile → PC stages with 6-layer health check and snapshots PC before applying.",
    sv_m_ro_t: "🔒 PC Read-Only Vault",
    sv_m_ro_d: "Strict 1-way PC → Mobile mirror. Never modifies your PC save directory.",
    sv_m_auto_t: "⚡ Smart Auto (Clean Only)",
    sv_m_auto_d: "Auto-applies when clean exit and all 6 checks pass; still blocks crashes, 0-byte payloads, or conflicts.",
    sv_games_title: "Step 3 · Game Saves & 1-Click Rollback",
    sv_btn_add_custom: "+ Add Custom Save Folder",
    sv_cf_name: "Game Name",
    sv_cf_pc: "PC Save Folder Path",
    sv_cf_ios: "iOS Relative Path (Optional)",
    sv_cf_save: "Add to Vault",
    sv_cf_cancel: "Cancel",
    rs_title: "7-Day Free Account Auto-Resign (USB & Same-LAN Wi-Fi)",
    rs_desc: "Minimizes to tray and checks provisioning expiry every 30 minutes, prompting Sideloadly or pushing .p12 before expiration.",
    rs_backend: "Signing Backend",
    rs_thresh: "Auto-Renew When Remaining Hours ≤",
    rs_en: "Enable Tray Auto-Resign",
    rs_usb: "Trigger on USB Plug-in",
    rs_lan: "Trigger on Same-LAN Wi-Fi",
    rs_iphone: "Target is iPhone (not iPad)",
    rs_save: "Save Policy",
    rs_check: "Check Now",
    rs_force: "Force Renew Now",
    rc_title: "Remote Graphics, Spatial Audio & Haptics Control Center",
    rc_desc: "Push graphics upscaling, HDR, frame cap, 7.1 spatial audio, and haptics presets directly to your iPhone / iPad.",
    rc_apply: "Apply Presets to Connected Device",
    up_title: "Dual-Channel Auto-Update & IPA Downloader",
    up_desc: "Downloading a new IPA automatically links it to your 7-Day Auto-Resign path for quick overwrite updates via Sideloadly.",
    up_channel_lbl: "Update Channel",
    up_ch_stable: "Stable (Device-Verified Release)",
    up_ch_beta: "Early Access / Beta (Previews)",
    up_auto_lbl: "Auto-check on startup",
    up_btn_check: "Check for Updates Now",
    up_btn_dl_desktop: "Download Desktop Update",
    up_btn_dl_ipad: "Download iPad IPA",
    up_btn_dl_iphone: "Download iPhone IPA",
    up_btn_web: "Open Release Page",
    l1l2_title: "v0.8 Offline L1/L2 Zero-JIT Repack Inspector",
    l1l2_desc: "Inspect a local Windows game folder or .exe / .pck / .love file offline to classify its tier (L1/L2/L3/L4), replaceable runtimes, and blocking DLLs for zero-JIT ARM64 execution.",
    l1l2_ph: "Paste local game folder, Game.exe, game.pck, or demo.love path",
    l1l2_btn: "Inspect Engine",
    mbsc_title: ".mbsc Shader Warmup Bundle Inspector & Verifier",
    mbsc_desc: "Parse a local shader_warmup.mbsc header/manifest and verify SHA-256 integrity. Optionally check against expected engine build ID and GPU family (e.g. apple9 / apple8).",
    mbsc_ph: "Paste local shader_warmup.mbsc file path",
    mbsc_btn: "Verify Bundle",
    mbsc_build_lbl: "Expected Engine Build ID (Optional)",
    mbsc_gpu_lbl: "Expected GPU Family (Optional)",
  },
};

function isZh() {
  return CUR_LANG === "zh";
}

function escHtml(s) {
  return String(s ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function showToast(msg, isErr = false) {
  const el = document.getElementById("globalToast");
  if (!el) return;
  el.style.display = "block";
  el.className = isErr ? "toast-banner err" : "toast-banner";
  el.textContent = msg;
  clearTimeout(window.__toastTimer);
  window.__toastTimer = setTimeout(() => {
    el.style.display = "none";
  }, 6000);
}

function showSvToast(msg, isErr = false) {
  const el = document.getElementById("svToast");
  if (!el) return showToast(msg, isErr);
  el.style.display = "block";
  el.className = isErr ? "toast-banner err" : "toast-banner";
  el.textContent = msg;
}

function ipadAddr() {
  const v = (document.getElementById("ipadUrl")?.value || "").trim();
  if (v) localStorage.setItem("mc_desk_ipad", v);
  return v;
}

function formatEpoch(sec) {
  if (!sec) return "--";
  try {
    return new Date(sec * 1000).toLocaleString();
  } catch {
    return String(sec);
  }
}

function formatBytes(bytes) {
  let n = Number(bytes || 0);
  const units = ["B", "KB", "MB", "GB"];
  let idx = 0;
  while (n >= 1024 && idx < units.length - 1) {
    n /= 1024;
    idx++;
  }
  return idx === 0 ? `${n} B` : `${n.toFixed(1)} ${units[idx]}`;
}

function applyLang() {
  const dict = I18N[CUR_LANG] || I18N.zh;
  document.querySelectorAll("[data-i18n]").forEach((el) => {
    const k = el.getAttribute("data-i18n");
    if (dict[k]) el.textContent = dict[k];
  });
  document.querySelectorAll("[data-i18n-ph]").forEach((el) => {
    const k = el.getAttribute("data-i18n-ph");
    if (dict[k]) el.placeholder = dict[k];
  });
  const lb = document.getElementById("langBtn");
  if (lb) lb.textContent = isZh() ? "English" : "中文";
  document.documentElement.lang = isZh() ? "zh-CN" : "en";
}

function toggleLang() {
  CUR_LANG = isZh() ? "en" : "zh";
  localStorage.setItem("mc_lang", CUR_LANG);
  applyLang();
  renderFetchToolsStatus(window.__LAST_ENV?.fetch_tools);
  if (LAST_SCANNED_GAMES.length) renderGamesGrid(LAST_SCANNED_GAMES);
  if (LAST_SAVE_OVERVIEW) renderSaveOverview(LAST_SAVE_OVERVIEW);
  if (LAST_UPDATE_RES) renderUpdateStatus(LAST_UPDATE_RES);
}

function switchTab(tabName) {
  document.querySelectorAll(".tab-btn").forEach((b) => {
    b.classList.toggle("active", b.dataset.tab === tabName);
  });
  document.querySelectorAll(".tab-panel").forEach((p) => {
    p.classList.toggle("active", p.id === `tab-${tabName}`);
  });
  if (tabName === "saves") {
    loadSaveVault(false);
  } else if (tabName === "games" && !LAST_SCANNED_GAMES.length) {
    scanLocalStores();
  }
}

function openExternal(url) {
  invoke("open_external_url", { url }).catch((e) => showToast(String(e), true));
}

function openInExplorer(path) {
  invoke("open_path_in_explorer", { path }).catch((e) => showToast(String(e), true));
}

function toggleFetchUserField() {
  const mode = document.getElementById("fetchAuthMode")?.value || "qr";
  const wrap = document.getElementById("fetchUserWrap");
  if (wrap) wrap.style.display = mode === "password" ? "block" : "none";
}

// ── Topbar Connection & Auto Device Discovery ──

async function scanLanDevices() {
  const btn = document.getElementById("scanDevBtn");
  if (btn) {
    btn.disabled = true;
    btn.textContent = isZh() ? "搜索中..." : "Scanning...";
  }
  try {
    const saved = ipadAddr();
    const res = await invoke("discover_devices", { saved_addr: saved });
    const bar = document.getElementById("discoveredDevicesBar");
    const lans = res.lan_devices || [];
    const usbs = res.usb_devices || [];
    updateUsbPill(usbs);

    if (lans.length > 0) {
      bar.style.display = "flex";
      const curIp = ipadAddr().replace(/^https?:\/\//, "").replace(/\/.*$/, "");
      bar.innerHTML = `<span class="muted" style="font-weight:700;">${isZh() ? "🔍 已发现局域网设备：" : "🔍 Found LAN Devices:"}</span>`;
      for (const d of lans) {
        const chip = document.createElement("button");
        chip.type = "button";
        const hostPort = `${d.ip}:18420`;
        const isSel = curIp === hostPort || curIp === d.ip;
        chip.className = `dev-chip${isSel ? " selected" : ""}`;
        chip.textContent = `📱 ${d.device_name || "iPhone/iPad"} (${d.ip})${d.app_version ? ` · v${d.app_version}` : ""}`;
        chip.onclick = () => {
          document.getElementById("ipadUrl").value = hostPort;
          localStorage.setItem("mc_desk_ipad", hostPort);
          refreshAll();
          bar.querySelectorAll(".dev-chip").forEach((c) => c.classList.remove("selected"));
          chip.classList.add("selected");
        };
        bar.appendChild(chip);
      }
      if (!ipadAddr()) {
        const firstHost = `${lans[0].ip}:18420`;
        document.getElementById("ipadUrl").value = firstHost;
        localStorage.setItem("mc_desk_ipad", firstHost);
        await refreshAll();
      }
    } else {
      bar.style.display = "flex";
      bar.innerHTML = `<span class="muted">${isZh() ? "未自动扫描到手机端：请确保 iPhone/iPad 已打开 MachBox App 且与电脑在同一 Wi-Fi，或在上方输入框填入手机屏幕显示的 IP。" : "No device found automatically: open MachBox on iPhone/iPad on the same Wi-Fi, or enter its IP above."}</span>`;
    }
  } catch (e) {
    showToast(String(e), true);
  } finally {
    if (btn) {
      btn.disabled = false;
      btn.textContent = (I18N[CUR_LANG] || I18N.zh).btn_auto_scan;
    }
  }
}

function updateUsbPill(usbs) {
  const pill = document.getElementById("usbPill");
  if (!pill) return;
  if (usbs && usbs.length > 0) {
    pill.className = "pill ok";
    pill.textContent = isZh() ? `USB: 已连接 ${usbs.length} 台` : `USB: ${usbs.length} Connected`;
  } else {
    pill.className = "pill";
    pill.textContent = isZh() ? "USB: 未插线" : "USB: None";
  }
}

async function refreshAll() {
  const addr = ipadAddr();
  try {
    const env = await invoke("get_env", { ipad_addr: addr });
    window.__LAST_ENV = env;
    document.getElementById("updatePill").textContent = `v${env.version || "0.4.0"}`;
    updateUsbPill(env.usb_devices || []);
    renderFetchToolsStatus(env.fetch_tools);
    populateResignUI(env.resign_config, env.resign_profile, env.resign_eval);

    if (env.update_config) {
      document.getElementById("upChannel").value = env.update_config.channel || "stable";
      document.getElementById("upAutoCheck").checked = env.update_config.auto_check !== false;
    }

    const lanPill = document.getElementById("lanPill");
    const certPill = document.getElementById("certPill");
    const devSt = env.device_status;
    if (devSt && typeof devSt === "object") {
      const name = devSt.device_name || devSt.device || "iPhone/iPad";
      lanPill.className = "pill ok";
      lanPill.textContent = isZh() ? `📱 已连接 ${name}` : `📱 ${name}`;
      const certLoaded = !!devSt.cert_loaded;
      certPill.className = certLoaded ? "pill ok" : "pill warn";
      certPill.textContent = certLoaded ? (isZh() ? "🔐 证书就绪" : "🔐 Cert OK") : (isZh() ? "🔐 未导入 .p12" : "🔐 No Cert");
      renderRemoteStatusSummary(devSt, false);
    } else {
      lanPill.className = addr ? "pill warn" : "pill";
      lanPill.textContent = addr
        ? (isZh() ? "📡 未连上（确认手机开着 MachBox）" : "📡 Device unreachable")
        : (isZh() ? "📱 点「自动找设备」" : "📱 Click Find Devices");
      certPill.className = "pill";
      certPill.textContent = isZh() ? "证书: --" : "Cert: --";
    }
    await checkOnboarding();
  } catch (e) {
    showToast(String(e), true);
  }
}

// ── Tab 1: Onboarding ──

async function checkOnboarding() {
  try {
    const res = await invoke("onboarding_check", {
      ipad_addr: ipadAddr(),
      profile_path: document.getElementById("rsProfilePath")?.value || "",
    });
    const p1 = document.getElementById("obStep1Pill");
    const p2 = document.getElementById("obStep2Pill");
    const p3 = document.getElementById("obStep3Pill");
    const usbs = res.usb_devices || [];
    if (res.usb_connected) {
      p1.className = "pill ok";
      p1.textContent = isZh() ? "USB 已连" : "USB OK";
      document.getElementById("usbListText").textContent = usbs.map((d) => `${d.name || "iOS Device"} (${d.udid})`).join(" · ");
    } else {
      p1.className = "pill";
      p1.textContent = isZh() ? "未插 USB 线" : "No USB";
      document.getElementById("usbListText").textContent = isZh()
        ? "如已开启开发者模式或仅用同 Wi-Fi 无线传游戏，可跳过插线。"
        : "Optional if Developer Mode is already enabled and you use Wi-Fi.";
    }

    if (res.device_reachable) {
      p2.className = "pill ok";
      p2.textContent = isZh() ? "已信任并连接 ✓" : "Trusted ✓";
    } else {
      p2.className = "pill warn";
      p2.textContent = isZh() ? "等待手机端打开 MachBox" : "Waiting for app";
    }

    const prof = res.profile || {};
    if (prof.ok) {
      p3.className = prof.has_iml ? "pill ok" : "pill warn";
      p3.textContent = prof.has_iml
        ? (isZh() ? `大内存 IML ✓ · 剩余 ${prof.hours_remaining}h` : `IML ✓ · ${prof.hours_remaining}h left`)
        : (isZh() ? "普通内存描述文件" : "Standard Profile");
    } else {
      p3.className = "pill";
      p3.textContent = res.sideloadly_installed
        ? (isZh() ? "已检测到 Sideloadly ✓" : "Sideloadly Ready ✓")
        : (isZh() ? "未配置描述文件" : "Optional");
    }
  } catch (e) {
    showToast(String(e), true);
  }
}

async function openSideloadly() {
  try {
    const r = await invoke("launch_sideloadly", {
      ipa_path: document.getElementById("rsIpaPath")?.value || "",
    });
    if (r.ok) {
      showToast(isZh() ? "已拉起 Sideloadly ✓" : "Sideloadly launched ✓");
    } else {
      showToast(r.error || "Failed", true);
    }
  } catch (e) {
    showToast(String(e), true);
  }
}

async function syncP12Now() {
  const addr = ipadAddr();
  const p12 = (document.getElementById("rsP12Path")?.value || "").trim();
  if (!addr) return showToast(isZh() ? "请先在顶部连接手机/iPad" : "Connect device first", true);
  if (!p12) {
    switchTab("resign");
    return showToast(isZh() ? "请先在第 4 页填写 .p12 证书路径" : "Set .p12 path in Auto-Resign tab first", true);
  }
  const password = window.prompt(isZh() ? "请输入 .p12 证书密码（无密码请直接回车）：" : "Enter .p12 password (leave empty if none):", "") ?? "";
  try {
    const r = await invoke("push_p12", { ipad_addr: addr, p12_path: p12, password });
    showToast(r.ok ? (isZh() ? "已同步 .p12 证书到设备 ✓" : "Synced .p12 ✓") : (r.error || "Failed"), !r.ok);
    refreshAll();
  } catch (e) {
    showToast(String(e), true);
  }
}

// ── Tab 2: Local Games Scan & Steam QR ARM64 Fetch ──

function renderFetchToolsStatus(tools) {
  const row = document.getElementById("fetchToolsRow");
  if (!row) return;
  const dd = tools && tools.depotdownloader;
  if (dd && dd.available) {
    row.innerHTML = `<span class="pill ok">✓ ${isZh() ? "Steam ARM64 拉取引擎已就绪" : "DepotDownloader Ready"}</span>`;
  } else {
    row.innerHTML = `
      <span class="pill warn">⚡ ${isZh() ? "无需手动装环境：点击拉取会自动下载 Steam 拉取组件" : "Auto-managed: DepotDownloader downloads automatically on first fetch"}</span>
      <button class="btn sec sm" onclick="preinstallFetchTool()">${isZh() ? "立即预装组件" : "Pre-download Tool"}</button>
    `;
  }
}

async function preinstallFetchTool() {
  try {
    const r = await invoke("ensure_fetch_tool", {});
    if (r.job_id) watchJob(r.job_id, false);
  } catch (e) {
    showToast(String(e), true);
  }
}

async function scanLocalStores() {
  const sum = document.getElementById("scanSummary");
  sum.textContent = isZh() ? "正在扫描本机 Steam / Epic 游戏库，请稍候..." : "Scanning Steam / Epic libraries...";
  try {
    const r = await invoke("scan_stores", {
      store: document.getElementById("storeFilter").value,
      extra_dir: document.getElementById("extraDir").value.trim(),
    });
    LAST_SCANNED_GAMES = r.games || [];
    renderGamesGrid(LAST_SCANNED_GAMES);
  } catch (e) {
    sum.textContent = String(e);
    showToast(String(e), true);
  }
}

function tierDisplayInfo(g) {
  const zh = isZh();
  if (g.compatible) {
    if (g.repack_supported) {
      return {
        cls: "b-green",
        txt: zh ? `零 JIT 重打包 (${g.repack_engine || g.engine})` : `Zero-JIT Repack (${g.repack_engine || g.engine})`,
      };
    }
    return {
      cls: "b-green",
      txt: zh ? `${g.tier || "L0"} · 可直跑 macOS ARM64` : `${g.tier || "L0"} · ARM64 Ready`,
    };
  }
  if (g.mac_fetchable) {
    return {
      cls: "b-mac",
      txt: zh ? "🍎 官方支持 macOS ARM64 版" : "🍎 Official macOS Version Available",
    };
  }
  return {
    cls: "b-gray",
    txt: zh ? "仅 Windows 版（不适用）" : "Windows-only (N/A)",
  };
}

function renderGamesGrid(games) {
  const grid = document.getElementById("gamesGrid");
  const sum = document.getElementById("scanSummary");
  const compatOnly = document.getElementById("compatOnly").checked;
  const showWinOnly = document.getElementById("showGeek").checked;

  const filtered = games.filter((g) => {
    const importable = !!g.compatible || !!g.mac_fetchable;
    if (compatOnly && !importable) return false;
    if (!showWinOnly && !importable) return false;
    return true;
  });

  const nReady = games.filter((g) => g.compatible).length;
  const nFetch = games.filter((g) => !g.compatible && g.mac_fetchable).length;
  const nWin = games.filter((g) => !g.compatible && !g.mac_fetchable).length;

  sum.textContent = isZh()
    ? `共扫描到 ${games.length} 款游戏：${nReady} 款本机可直接打包导入 · ${nFetch} 款可一键扫码拉取正版 macOS 版 · ${nWin} 款仅 Windows 版${!showWinOnly && nWin > 0 ? "（已自动折叠，勾选右侧可查看）" : ""}`
    : `Found ${games.length} games: ${nReady} Ready · ${nFetch} Fetchable macOS · ${nWin} Windows-only`;

  grid.innerHTML = "";
  if (!filtered.length) {
    grid.innerHTML = `<div class="muted" style="grid-column:1/-1;padding:10px 0;">${isZh() ? "当前筛选条件下没有可显示的游戏。如果在 Windows 下，可以勾选「显示仅 Windows 不适用游戏」，或直接在下方输入任意 Steam AppID 查询/扫码拉取 macOS 版。" : "No matching games for this filter. Try entering a Steam AppID below to fetch its macOS ARM64 build."}</div>`;
    return;
  }

  for (const g of filtered) {
    const card = document.createElement("div");
    card.className = "gcard";
    const tinfo = tierDisplayInfo(g);
    const reason = isZh()
      ? (g.reason_zh || (g.mac_fetchable ? "本机当前为 Windows .exe，但 Steam 拥有官方 macOS 版，可点击下方按钮扫码拉取正版 macOS ARM64。" : ""))
      : (g.reason_en || "");

    const covId = `cov_${escHtml(g.store)}_${escHtml(g.app_id || g.name).replace(/[^a-zA-Z0-9_]/g, "_")}`;
    let actionsHtml = "";
    if (g.compatible) {
      actionsHtml = `
        <button class="btn sm">${isZh() ? "一键打包并推送" : "Pack & Push"}</button>
        <button class="btn sec sm">${isZh() ? "打包 ZIP" : "ZIP Only"}</button>
      `;
    } else if (g.mac_fetchable && g.store === "steam" && g.app_id) {
      actionsHtml = `
        <button class="btn sm">${isZh() ? "📱 扫码拉取 macOS 版并推送" : "📱 QR Fetch macOS & Push"}</button>
      `;
    } else {
      actionsHtml = `<span class="muted" style="font-size:11.5px;">${isZh() ? "暂无官方 macOS 版，无法直转" : "No official macOS depot"}</span>`;
    }

    card.innerHTML = `
      <div class="ghead">
        <div class="gcov" id="${covId}">🎮</div>
        <div style="min-width:0;">
          <div class="gtitle">${escHtml(g.name)}</div>
          <div style="margin-top:4px;display:flex;flex-wrap:wrap;gap:4px;">
            <span class="badge b-store">${escHtml(String(g.store || "").toUpperCase())}</span>
            <span class="badge ${tinfo.cls}">${escHtml(tinfo.txt)}</span>
          </div>
          <div class="muted" style="font-size:11.5px;margin-top:3px;">${escHtml(g.size_human || "")}${g.app_id ? ` · AppID ${escHtml(g.app_id)}` : ""}</div>
        </div>
      </div>
      ${reason ? `<div class="greason">${escHtml(reason)}</div>` : ""}
      <div class="inline-row" style="margin-top:auto;padding-top:4px;">${actionsHtml}</div>
    `;

    const btns = card.querySelectorAll("button");
    if (g.compatible) {
      btns[0].onclick = () => runLocalImport(g, false);
      btns[1].onclick = () => runLocalImport(g, true);
    } else if (g.mac_fetchable && g.store === "steam" && g.app_id) {
      btns[0].onclick = () => {
        document.getElementById("fetchAppId").value = g.app_id;
        startFetchJob(false, g.app_id);
      };
    }

    grid.appendChild(card);

    if (g.cover_path) {
      invoke("read_cover_image", { path: g.cover_path })
        .then((dataUrl) => {
          const box = document.getElementById(covId);
          if (box && dataUrl) {
            const img = document.createElement("img");
            img.className = "gcov";
            img.src = dataUrl;
            box.replaceWith(img);
          }
        })
        .catch(() => {});
    }
  }
}

async function runLocalImport(g, zipOnly) {
  try {
    const r = await invoke("import_local_game", {
      target_path: g.target_path || g.install_dir,
      steam_app_id: g.app_id || "",
      name: g.name || "",
      repack_engine: g.repack_engine || "",
      ipad_addr: ipadAddr(),
      zip_only: !!zipOnly,
    });
    if (r.job_id) watchJob(r.job_id, false);
  } catch (e) {
    showToast(String(e), true);
  }
}

async function checkMacSupport() {
  const box = document.getElementById("fetchCheckCard");
  const appId = document.getElementById("fetchAppId").value.trim();
  if (!appId) return showToast(isZh() ? "请先输入 Steam AppID" : "Enter Steam AppID first", true);
  box.style.display = "block";
  box.innerHTML = `<div class="muted">${isZh() ? "正在查询 Steam 商店平台支持信息..." : "Checking Steam store metadata..."}</div>`;
  try {
    const res = await invoke("check_macos_support", { store: "steam", app_id: appId });
    if (!res.ok) {
      box.innerHTML = `<div class="toast-banner err" style="margin-bottom:0;">${escHtml(res.error || "查询失败")}</div>`;
      return;
    }
    const hp = res.hardware_profile || {};
    const tierMap = { light: "轻量流畅", medium: "中等负载", heavy: "大型 3A 高负载" };
    const demandLabel = tierMap[hp.demand_tier] || hp.demand_tier || "常规";
    const ramHint = hp.recommended_ram_gb ? `${hp.recommended_ram_gb} GB RAM` : "";
    const statusBadge = res.mac_supported
      ? `<span class="badge b-green">✅ ${isZh() ? "官方支持 macOS 版（可扫码拉取 ARM64）" : "Official macOS Supported"}</span>`
      : `<span class="badge b-gray">❌ ${isZh() ? "目前仅 Windows 版（无 macOS 仓库）" : "Windows-only (No macOS)"}</span>`;

    box.innerHTML = `
      <div class="check-card">
        ${res.header_image ? `<img src="${escHtml(res.header_image)}" alt="" />` : ""}
        <div class="check-card-body">
          <div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap;">
            <strong style="font-size:15px;">${escHtml(res.name || appId)}</strong>
            ${statusBadge}
            ${ramHint ? `<span class="badge b-store">${escHtml(demandLabel)} · ${escHtml(ramHint)}</span>` : ""}
          </div>
          <div class="muted" style="margin-top:6px;">${escHtml(res.short_description || "")}</div>
          ${res.mac_supported ? `<div class="inline-row" style="margin-top:10px;"><button class="btn sm" onclick="startFetchJob(false, '${escHtml(appId)}')">📱 ${isZh() ? "立即扫码拉取并打包推送" : "QR Fetch + Pack & Push"}</button></div>` : ""}
        </div>
      </div>
    `;
  } catch (e) {
    box.innerHTML = `<div class="toast-banner err" style="margin-bottom:0;">${escHtml(String(e))}</div>`;
  }
}

async function startFetchJob(onlyZip, overrideAppId) {
  const appId = (overrideAppId || document.getElementById("fetchAppId").value).trim();
  const authMode = document.getElementById("fetchAuthMode")?.value || "qr";
  const username = document.getElementById("fetchUser")?.value.trim() || "";
  if (!appId) return showToast(isZh() ? "请先输入 Steam AppID" : "Enter Steam AppID first", true);
  if (authMode === "password" && !username) {
    return showToast(isZh() ? "账号密码模式需要填写 Steam 用户名；推荐使用「手机 Steam 扫码登录」无需输密码。" : "Username required for password mode (or use QR mode).", true);
  }
  try {
    const r = await invoke("start_fetch_game", {
      app_id: appId,
      auth_mode: authMode,
      username,
      ipad_addr: ipadAddr(),
      repack_after: true,
      repack_only: !!onlyZip,
    });
    if (r.job_id) watchJob(r.job_id, false);
  } catch (e) {
    showToast(String(e), true);
  }
}

async function pushManualPath(zipOnly) {
  const p = document.getElementById("manualPath").value.trim();
  if (!p) return showToast(isZh() ? "请先粘贴游戏路径或 ZIP 文件路径" : "Enter local path first", true);
  try {
    const r = await invoke("import_local_game", {
      target_path: p,
      steam_app_id: "",
      name: "",
      repack_engine: "",
      ipad_addr: ipadAddr(),
      zip_only: !!zipOnly,
    });
    if (r.job_id) watchJob(r.job_id, false);
  } catch (e) {
    showToast(String(e), true);
  }
}

function closeQrModal() {
  if (ACTIVE_JOB_ID) QR_DISMISSED_FOR_JOB = ACTIVE_JOB_ID;
  document.getElementById("qrModal").style.display = "none";
}

async function submitJobInteractiveInput() {
  if (!ACTIVE_JOB_ID) return;
  const field = document.getElementById("qrInputField");
  const val = field.value;
  if (!val) return;
  try {
    await invoke("submit_job_input", { job_id: ACTIVE_JOB_ID, input: val });
    field.value = "";
    document.getElementById("qrInputWrap").style.display = "none";
    document.getElementById("qrStatusText").textContent = isZh() ? "已提交验证，正在继续登录..." : "Submitted, continuing...";
  } catch (e) {
    showToast(String(e), true);
  }
}

function applyJobStateToUi(j) {
  if (!j) return;
  if (j.kind === "download_update" || ACTIVE_JOB_IS_UPDATE) {
    const wrap = document.getElementById("upJobWrap");
    wrap.style.display = "block";
    document.getElementById("upJobFill").style.width = `${Math.round((j.progress || 0) * 100)}%`;
    document.getElementById("upJobText").textContent = j.error ? `✗ ${j.error}` : j.message;
    if (j.done && !j.error && j.result?.path) {
      showToast(isZh() ? `下载完成 ✓ 已保存到 ${j.result.path}` : `Downloaded ✓ ${j.result.path}`);
      refreshAll();
    }
    return;
  }

  const wrap = document.getElementById("jobWrap");
  const pct = Math.round((j.progress || 0) * 100);
  wrap.style.display = "block";
  document.getElementById("jobText").textContent = j.error ? `✗ ${j.error}` : (j.message || "");
  document.getElementById("jobPct").textContent = `${pct}%`;
  document.getElementById("jobFill").style.width = `${pct}%`;
  document.getElementById("jobLog").textContent = (j.logs || []).join("\n");

  const act = document.getElementById("jobResultAction");
  if (j.done && !j.error && j.result) {
    act.style.display = "flex";
    act.innerHTML = "";
    if (j.result.zip_path) {
      const b = document.createElement("button");
      b.className = "btn sec sm";
      b.textContent = isZh() ? "📂 打开生成的 ZIP 所在文件夹" : "📂 Reveal Packed ZIP";
      b.onclick = () => openInExplorer(j.result.zip_path);
      act.appendChild(b);
    }
    showToast(j.result.pushed
      ? (isZh() ? "🎉 游戏已成功打包并推送到手机！" : "🎉 Game packed & pushed to device!")
      : (isZh() ? "✅ 处理已完成！" : "✅ Done!"));
    renderFetchToolsStatus({ depotdownloader: { available: true } });
  } else if (j.done && j.error) {
    act.style.display = "none";
    showToast(j.error, true);
  } else {
    act.style.display = "none";
  }

  // Handle Steam QR modal + interactive prompt
  const modal = document.getElementById("qrModal");
  if (j.done) {
    modal.style.display = "none";
    return;
  }
  if ((j.qr_svg || j.waiting_input) && QR_DISMISSED_FOR_JOB !== j.id) {
    modal.style.display = "flex";
    if (j.qr_svg) {
      document.getElementById("qrSvgBox").innerHTML = j.qr_svg;
      document.getElementById("qrStatusText").textContent = j.message || (isZh() ? "请用手机 Steam 扫码确认..." : "Scan QR with Steam app...");
    }
    const inpWrap = document.getElementById("qrInputWrap");
    if (j.waiting_input) {
      inpWrap.style.display = "block";
      document.getElementById("qrInputPrompt").textContent = j.waiting_input;
    } else {
      inpWrap.style.display = "none";
    }
  } else if (!j.qr_svg && !j.waiting_input && modal.style.display === "flex") {
    modal.style.display = "none";
  }
}

function watchJob(jobId, isUpdate) {
  ACTIVE_JOB_ID = jobId;
  ACTIVE_JOB_IS_UPDATE = !!isUpdate;
  QR_DISMISSED_FOR_JOB = null;
  if (!isUpdate) {
    const wrap = document.getElementById("jobWrap");
    if (wrap) wrap.scrollIntoView({ behavior: "smooth", block: "nearest" });
  }
  const tick = async () => {
    if (ACTIVE_JOB_ID !== jobId) return;
    try {
      const j = await invoke("get_job", { job_id: jobId });
      applyJobStateToUi(j);
      if (!j.done) {
        setTimeout(tick, 700);
      } else {
        ACTIVE_JOB_ID = null;
      }
    } catch {
      ACTIVE_JOB_ID = null;
    }
  };
  setTimeout(tick, 300);
}

// ── Tab 3: Save Vault ──

async function loadSaveVault(toastAfter) {
  try {
    const ov = await invoke("get_saves_overview", { ipad_addr: ipadAddr() });
    if (!ov || !ov.ok) return;
    LAST_SAVE_OVERVIEW = ov;
    renderSaveOverview(ov);
    if (toastAfter) showSvToast(isZh() ? "存档保险箱已刷新 ✓" : "Save Vault refreshed ✓", false);
  } catch (e) {
    showSvToast(String(e), true);
  }
}

function reasonBadgeText(reason) {
  const mapZh = {
    manual: "📌 手动备份",
    auto_sync_push: "☁️ 同步推送前备份",
    pre_apply: "🛡️ 覆盖前自动备份",
    pre_rollback: "↩️ 回滚前现场保护",
  };
  const mapEn = {
    manual: "📌 Manual Backup",
    auto_sync_push: "☁️ Pre-Push Snapshot",
    pre_apply: "🛡️ Pre-Overwrite Backup",
    pre_rollback: "↩️ Pre-Rollback State",
  };
  return (isZh() ? mapZh : mapEn)[reason] || reason;
}

function renderSaveOverview(ov) {
  const cfg = ov.config || {};
  const ch = cfg.channel || "lan";
  const mode = cfg.safety_mode || "safe_confirm";
  const zh = isZh();
  const isMac = ov.os === "macos";

  document.getElementById("svRecLan").style.display = isMac ? "none" : "inline-flex";
  document.getElementById("svRecIcloud").style.display = isMac ? "inline-flex" : "none";

  document.getElementById("svChLan").classList.toggle("active", ch === "lan");
  document.getElementById("svChIcloud").classList.toggle("active", ch === "icloud");
  document.getElementById("svChWebdav").classList.toggle("active", ch === "webdav");
  document.getElementById("svIcloudBox").style.display = ch === "icloud" ? "block" : "none";
  document.getElementById("svWebdavBox").style.display = ch === "webdav" ? "block" : "none";

  document.getElementById("svIcloudDir").value = cfg.icloud_dir || "";
  const wd = cfg.webdav || {};
  document.getElementById("svWdUrl").value = wd.url || "";
  document.getElementById("svWdPath").value = wd.remote_path || "/MachBox_Saves";
  document.getElementById("svWdUser").value = wd.username || "";
  document.getElementById("svWdPass").value = wd.password || "";

  document.getElementById("svModeConfirm").classList.toggle("active", mode === "safe_confirm");
  document.getElementById("svModeReadonly").classList.toggle("active", mode === "pc_readonly");
  document.getElementById("svModeAuto").classList.toggle("active", mode === "auto_apply");

  document.getElementById("svOsHint").textContent = isMac
    ? (zh ? "检测到 macOS：推荐 iCloud Drive（原生免登录）或同 Wi-Fi 局域网直传。" : "macOS detected: iCloud Drive or Same-Wi-Fi LAN recommended.")
    : (zh ? "检测到 Windows：强烈推荐「同 Wi-Fi 局域网」或「WebDAV（坚果云 / NAS）」，避开 Win 版 iCloud 卡顿。" : "Windows detected: LAN Direct or WebDAV recommended.");

  const games = ov.games || [];
  let totalSnaps = 0;
  let pending = 0;
  for (const g of games) {
    totalSnaps += Number(g.snapshot_count || 0);
    if (g.staged) pending++;
  }
  const pill = document.getElementById("svSummaryPill");
  pill.className = pending > 0 ? "pill warn" : "pill ok";
  pill.textContent = zh
    ? `${games.length} 款游戏 · ${totalSnaps} 份快照${pending > 0 ? ` · ${pending} 个待审核` : ""}`
    : `${games.length} Games · ${totalSnaps} Snapshots${pending > 0 ? ` · ${pending} Pending` : ""}`;
  document.getElementById("svVaultRootHint").textContent = `${zh ? "保险箱目录：" : "Vault Path: "}${ov.vault_root || ""}`;
  renderSaveGames(games);
}

function renderSaveGames(games) {
  const list = document.getElementById("svGamesList");
  list.innerHTML = "";
  const zh = isZh();
  if (!games.length) {
    list.innerHTML = `<div class="muted" style="padding:14px 4px;">${zh ? "暂未自动发现已知游戏存档目录。你可以点击右上角「+ 添加自定义游戏存档目录」把任意游戏纳入保险箱保护。" : "No save folders found automatically yet. Click '+ Add Custom Save Folder' above."}</div>`;
    return;
  }

  for (const g of games) {
    const gid = g.id;
    const card = document.createElement("div");
    card.className = `save-card${g.staged ? " has-staged" : ""}`;
    const hasLocked = (g.snapshots || []).some((s) => s.locked);
    const masterBadge = hasLocked
      ? `<span class="pill badge-lock">${zh ? "🔒 原始主档已锁定" : "🔒 Master Locked"}</span>`
      : `<span class="pill">${zh ? "尚未留快照" : "No Snapshot Yet"}</span>`;

    let stagedHtml = "";
    if (g.staged) {
      const st = g.staged;
      const blockers = st.blockers || [];
      const warnings = st.warnings || [];
      const hasBlock = blockers.length > 0;
      const sevCls = hasBlock ? "sev-block" : (warnings.length ? "" : "sev-ok");
      const sevLabel = hasBlock
        ? (zh ? "🔴 安全体检发现告警，已暂存拦截" : "🔴 Health Check Alert")
        : (warnings.length ? (zh ? "🟡 请确认变更后再覆盖 PC" : "🟡 Review Before Overwriting") : (zh ? "🟢 6 项安全体检全部通过" : "🟢 All Checks Passed"));
      const notes = blockers.concat(warnings);
      stagedHtml = `
        <div class="staged-banner ${sevCls}">
          <div style="display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:8px;">
            <strong>${sevLabel}</strong>
            <span class="muted">${escHtml(st.source_device || "Mobile")} · ${formatEpoch(st.received_at)}</span>
          </div>
          <div class="muted" style="margin-top:6px;">
            ${zh ? "拉取文件：" : "Incoming: "}${st.file_count || 0} (${formatBytes(st.total_bytes)}) · PC: ${g.pc_file_count || 0} (${escHtml(g.pc_size_human || "0 B")})
          </div>
          ${notes.length ? `<div class="muted" style="color:#ffd8a6;margin-top:6px;">${notes.map(escHtml).join("<br/>")}</div>` : ""}
          <div class="inline-row" style="margin-top:10px;">
            <button class="btn sm ${hasBlock ? "danger-btn" : ""}" onclick="applyStagedSave('${escHtml(gid)}', ${hasBlock})">${zh ? "先备份当前 PC，再应用此进度" : "Backup PC & Apply"}</button>
            <button class="btn sec sm" onclick="discardStagedSave('${escHtml(gid)}')">${zh ? "丢弃此手机档" : "Discard"}</button>
          </div>
        </div>
      `;
    }

    const drawerOpen = OPEN_TM_DRAWERS.has(gid);
    card.innerHTML = `
      <div class="save-card-top">
        <div>
          <div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap;">
            <span class="gtitle" style="font-size:15px;">${escHtml(g.name || gid)}</span>
            <span class="badge b-store">${escHtml(String(g.store || "pc").toUpperCase())}</span>
            ${masterBadge}
          </div>
          <div class="save-path">${escHtml(g.pc_save_dir || "")}</div>
          <div class="muted" style="margin-top:4px;">
            PC: ${g.pc_file_count || 0} ${zh ? "个文件" : "files"} · ${escHtml(g.pc_size_human || "0 B")}
            ${g.ios_rel_path ? ` · iOS: <code>${escHtml(g.ios_rel_path)}</code>` : ""}
          </div>
        </div>
        <div class="inline-row">
          <button class="btn sm" onclick="backupGameNow('${escHtml(gid)}')">${zh ? "立即备份" : "Backup"}</button>
          <button class="btn sec sm" onclick="pushGameSave('${escHtml(gid)}')">${zh ? "发给手机/云端" : "Push"}</button>
          <button class="btn sec sm" onclick="pullGameSave('${escHtml(gid)}')">${zh ? "从手机/云端拉取" : "Pull"}</button>
          <button class="btn warn-btn sm" onclick="toggleTmDrawer('${escHtml(gid)}')">${zh ? `时光机回滚 (${g.snapshot_count || 0})` : `Snapshots (${g.snapshot_count || 0})`}</button>
        </div>
      </div>
      ${stagedHtml}
      <div id="tm-drawer-${escHtml(gid)}" class="tm-drawer" style="display:${drawerOpen ? "block" : "none"};">
        <div class="muted">${zh ? "回滚前会自动把当前 PC 存档再备份一份，随时可反悔。" : "Rollback auto-snapshots current PC saves first."}</div>
        <div id="tm-list-${escHtml(gid)}" class="tm-list"></div>
      </div>
    `;
    list.appendChild(card);
    if (drawerOpen) loadGameSnapshots(gid);
  }
}

async function selectSaveChannel(channel) {
  await invoke("save_vault_config", { patch: { channel } });
  await loadSaveVault(false);
}

async function selectSafetyMode(safety_mode) {
  await invoke("save_vault_config", { patch: { safety_mode } });
  await loadSaveVault(false);
  showSvToast(isZh() ? "存档保护策略已更新 ✓" : "Policy updated ✓");
}

async function saveVaultChannelConfig() {
  const patch = {
    icloud_dir: document.getElementById("svIcloudDir").value.trim(),
    webdav: {
      url: document.getElementById("svWdUrl").value.trim(),
      remote_path: document.getElementById("svWdPath").value.trim() || "/MachBox_Saves",
      username: document.getElementById("svWdUser").value.trim(),
      password: document.getElementById("svWdPass").value,
    },
  };
  await invoke("save_vault_config", { patch });
  showSvToast(isZh() ? "同步通道设置已保存 ✓" : "Saved ✓");
  await loadSaveVault(false);
}

async function testWebdavConn() {
  const msg = document.getElementById("svWdTestResult");
  msg.textContent = isZh() ? "正在测试..." : "Testing...";
  const r = await invoke("test_webdav", {
    webdav: {
      url: document.getElementById("svWdUrl").value.trim(),
      remote_path: document.getElementById("svWdPath").value.trim() || "/MachBox_Saves",
      username: document.getElementById("svWdUser").value.trim(),
      password: document.getElementById("svWdPass").value,
    },
  });
  msg.style.color = r.ok ? "#3cd483" : "#ff6266";
  msg.textContent = r.ok ? (r.message || "OK ✓") : `✗ ${r.error || "Failed"}`;
}

async function backupGameNow(game_id) {
  try {
    const r = await invoke("backup_save", { game_id, note: isZh() ? "手动备份" : "Manual backup", lock: null });
    OPEN_TM_DRAWERS.add(game_id);
    showSvToast(isZh() ? `已备份 ✓ (${r.snapshot.file_count} 个文件)` : `Snapshot saved ✓`);
    await loadSaveVault(false);
  } catch (e) {
    showSvToast(String(e), true);
  }
}

async function pushGameSave(game_id) {
  const ch = LAST_SAVE_OVERVIEW?.config?.channel || "lan";
  const addr = ipadAddr();
  if (ch === "lan" && !addr) return showSvToast(isZh() ? "局域网同步请先在顶部连接手机/iPad。" : "Connect device first", true);
  try {
    const r = await invoke("sync_save_push", { game_id, ipad_addr: addr, channel: ch });
    showSvToast(isZh() ? `已推送 ${r.file_count || 0} 个存档文件 ✓` : `Pushed ${r.file_count || 0} files ✓`);
    await loadSaveVault(false);
  } catch (e) {
    showSvToast(String(e), true);
  }
}

async function pullGameSave(game_id) {
  const ch = LAST_SAVE_OVERVIEW?.config?.channel || "lan";
  const addr = ipadAddr();
  if (ch === "lan" && !addr) return showSvToast(isZh() ? "局域网同步请先在顶部连接手机/iPad。" : "Connect device first", true);
  try {
    const r = await invoke("sync_save_pull", { game_id, ipad_addr: addr, channel: ch });
    showSvToast(r.auto_applied
      ? (isZh() ? "已备份当前 PC 并自动应用手机进度 ✓" : "Auto-applied mobile save ✓")
      : (isZh() ? "已拉取到暂存区并完成体检，请点击「先备份再应用」确认。" : "Staged for review below."));
    await loadSaveVault(false);
  } catch (e) {
    showSvToast(String(e), true);
  }
}

async function applyStagedSave(game_id, force) {
  if (force && !window.confirm(isZh() ? "安全体检存在提醒，确定先备份当前 PC 再写入吗？" : "Backup PC and apply anyway?")) return;
  try {
    await invoke("apply_staged_save", { game_id, force: !!force });
    OPEN_TM_DRAWERS.add(game_id);
    showSvToast(isZh() ? "已先备份 PC 并应用手机存档 ✓" : "Applied staged save ✓");
    await loadSaveVault(false);
  } catch (e) {
    showSvToast(String(e), true);
  }
}

async function discardStagedSave(game_id) {
  await invoke("discard_staged_save", { game_id });
  showSvToast(isZh() ? "已丢弃暂存的手机存档 ✓" : "Discarded staged save ✓");
  await loadSaveVault(false);
}

async function toggleTmDrawer(game_id) {
  if (OPEN_TM_DRAWERS.has(game_id)) OPEN_TM_DRAWERS.delete(game_id);
  else OPEN_TM_DRAWERS.add(game_id);
  const el = document.getElementById(`tm-drawer-${game_id}`);
  if (el) {
    el.style.display = OPEN_TM_DRAWERS.has(game_id) ? "block" : "none";
    if (OPEN_TM_DRAWERS.has(game_id)) await loadGameSnapshots(game_id);
  }
}

async function loadGameSnapshots(game_id) {
  const box = document.getElementById(`tm-list-${game_id}`);
  if (!box) return;
  const r = await invoke("list_save_snapshots", { game_id });
  const snaps = r.snapshots || [];
  const zh = isZh();
  if (!snaps.length) {
    box.innerHTML = `<div class="muted">${zh ? "暂无历史快照，点击「立即备份」即可保留首份锁定的原始主档。" : "No snapshots yet."}</div>`;
    return;
  }
  box.innerHTML = "";
  for (const s of snaps) {
    const row = document.createElement("div");
    row.className = `tm-row${s.locked ? " locked" : ""}`;
    row.innerHTML = `
      <div>
        <div>
          <span class="pill ${s.locked ? "badge-lock" : ""}">${escHtml(reasonBadgeText(s.reason))}</span>
          <strong style="margin-left:6px;font-size:13px;">${escHtml(formatEpoch(s.created_at))}</strong>
        </div>
        <div class="muted" style="margin-top:4px;">${s.file_count || 0} ${zh ? "个文件" : "files"} · ${formatBytes(s.total_bytes)} · ${escHtml(s.source_device || "PC")}${s.note ? ` · ${escHtml(s.note)}` : ""}</div>
      </div>
      <div class="inline-row">
        <button class="btn sec sm" onclick="toggleSnapshotLock('${escHtml(game_id)}', '${escHtml(s.id)}', ${!s.locked})">${s.locked ? (zh ? "已锁定" : "Locked") : (zh ? "锁定" : "Lock")}</button>
        <button class="btn warn-btn sm" onclick="rollbackGameSnapshot('${escHtml(game_id)}', '${escHtml(s.id)}')">${zh ? "一键回滚" : "Rollback"}</button>
      </div>
    `;
    box.appendChild(row);
  }
}

async function toggleSnapshotLock(game_id, snapshot_id, locked) {
  await invoke("toggle_snapshot_lock", { game_id, snapshot_id, locked });
  await loadSaveVault(false);
}

async function rollbackGameSnapshot(game_id, snapshot_id) {
  if (!window.confirm(isZh() ? "回滚前会自动保存当前 PC 存档，确定回滚到该快照？" : "Backup current PC and roll back to this snapshot?")) return;
  try {
    await invoke("rollback_save", { game_id, snapshot_id });
    OPEN_TM_DRAWERS.add(game_id);
    showSvToast(isZh() ? "已一键回滚 ✓（已自动保留回滚前快照）" : "Rolled back ✓");
    await loadSaveVault(false);
  } catch (e) {
    showSvToast(String(e), true);
  }
}

function toggleCustomSaveForm() {
  const el = document.getElementById("svCustomForm");
  el.style.display = el.style.display === "none" ? "block" : "none";
}

async function submitCustomGameSave() {
  const name = document.getElementById("svCfName").value.trim();
  const pc_save_dir = document.getElementById("svCfPcDir").value.trim();
  const ios_rel_path = document.getElementById("svCfIosRel").value.trim();
  try {
    await invoke("register_save_game", { name, pc_save_dir, ios_rel_path });
    document.getElementById("svCfName").value = "";
    document.getElementById("svCfPcDir").value = "";
    document.getElementById("svCfIosRel").value = "";
    document.getElementById("svCustomForm").style.display = "none";
    showSvToast(isZh() ? `已添加「${name}」✓` : `Added ${name} ✓`);
    await loadSaveVault(false);
  } catch (e) {
    showSvToast(String(e), true);
  }
}

// ── Tab 4: 7-Day Auto-Resign ──

function populateResignUI(cfg, prof, ev) {
  if (!cfg) return;
  document.getElementById("rsBackend").value = cfg.backend || "auto";
  document.getElementById("rsThresh").value = String(Math.round(cfg.renew_threshold_hours || 48));
  document.getElementById("rsProfilePath").value = cfg.profile_path || "";
  document.getElementById("rsP12Path").value = cfg.p12_path || "";
  document.getElementById("rsIpaPath").value = cfg.ipa_path || "";
  document.getElementById("rsBundleId").value = cfg.bundle_id || "";
  document.getElementById("rsEnabled").checked = cfg.enabled !== false;
  document.getElementById("rsUsb").checked = cfg.trigger_usb !== false;
  document.getElementById("rsLan").checked = cfg.trigger_lan !== false;
  document.getElementById("rsIphone").checked = !!cfg.iphone_mode;

  const card = document.getElementById("profileSummaryCard");
  if (prof && prof.ok) {
    const remH = Number(prof.hours_remaining || 0);
    card.innerHTML = `
      <div class="kv-grid">
        <div class="kv-item"><div class="kv-k">描述文件</div><div class="kv-v">${escHtml(prof.name || "--")}</div></div>
        <div class="kv-item"><div class="kv-k">Team ID</div><div class="kv-v">${escHtml(prof.team_id || "--")}</div></div>
        <div class="kv-item"><div class="kv-k">剩余有效期</div><div class="kv-v" style="color:${prof.expired ? "#ff6266" : (remH <= 48 ? "#f4b740" : "#3cd483")};">${prof.expired ? "已过期" : `${remH} 小时`}</div></div>
        <div class="kv-item"><div class="kv-k">大内存 IML</div><div class="kv-v">${prof.has_iml ? "✓ 已开启" : "✗ 未开启"}</div></div>
      </div>
    `;
  } else {
    const remEv = ev && ev.hours_remaining != null ? `上次续签估算剩余：${ev.hours_remaining} 小时` : "";
    card.innerHTML = `<div class="muted">${cfg.ipa_path ? `已就绪 IPA：<code>${escHtml(cfg.ipa_path)}</code>` : "暂未配置 .mobileprovision（免费 Sideloadly 用户只需留好 IPA 路径或点击「下载 IPA」自动填充）"}${remEv ? ` · ${remEv}` : ""}</div>`;
  }
}

async function saveResignCfg() {
  try {
    const patch = {
      backend: document.getElementById("rsBackend").value,
      renew_threshold_hours: Number(document.getElementById("rsThresh").value),
      profile_path: document.getElementById("rsProfilePath").value.trim(),
      p12_path: document.getElementById("rsP12Path").value.trim(),
      ipa_path: document.getElementById("rsIpaPath").value.trim(),
      bundle_id: document.getElementById("rsBundleId").value.trim(),
      enabled: document.getElementById("rsEnabled").checked,
      trigger_usb: document.getElementById("rsUsb").checked,
      trigger_lan: document.getElementById("rsLan").checked,
      iphone_mode: document.getElementById("rsIphone").checked,
    };
    const r = await invoke("save_resign_config", { patch });
    populateResignUI(r.config, r.profile, null);
    showToast(isZh() ? "自动续签策略已保存 ✓" : "Auto-Resign policy saved ✓");
  } catch (e) {
    showToast(String(e), true);
  }
}

async function runResignTick(force) {
  try {
    const r = await invoke("run_resign_tick", { ipad_addr: ipadAddr(), force: !!force });
    const box = document.getElementById("resignResultCard");
    box.style.display = "block";
    const ok = !!r.ok;
    const msg = r.message || r.reason || r.error || (ok ? "检查完成 ✓" : "需要配置");
    box.className = ok ? "toast-banner" : "toast-banner err";
    box.textContent = msg;
    if (r.install_url) {
      box.innerHTML = `${escHtml(msg)} <button class="btn sec sm" style="margin-left:8px;" onclick="openExternal('${escHtml(r.install_url)}')">前往官网下载</button>`;
    }
  } catch (e) {
    showToast(String(e), true);
  }
}

// ── Tab 5: Remote Control Center ──

function renderRemoteStatusSummary(st, fromApply) {
  const box = document.getElementById("remoteStatusBox");
  if (!box) return;
  if (!st || typeof st !== "object") {
    box.textContent = isZh() ? "尚未连接手机或尚未下发配置。" : "Not connected yet.";
    return;
  }
  box.innerHTML = `
    <div style="font-weight:700;color:#3cd483;margin-bottom:8px;">✓ ${fromApply ? (isZh() ? "配置已成功下发到手机！" : "Presets applied!") : (isZh() ? "已读取手机当前状态" : "Device connected")}</div>
    <div class="kv-grid">
      <div class="kv-item"><div class="kv-k">设备名称</div><div class="kv-v">${escHtml(st.device_name || st.device || "iPhone/iPad")}</div></div>
      <div class="kv-item"><div class="kv-k">容器版本</div><div class="kv-v">v${escHtml(st.app_version || "--")} (${escHtml(st.release_channel || "stable")})</div></div>
      <div class="kv-item"><div class="kv-k">已安装游戏数</div><div class="kv-v">${(st.games && st.games.length) ?? 0}</div></div>
      <div class="kv-item"><div class="kv-k">容器签名证书</div><div class="kv-v">${st.cert_loaded ? "✓ 已同步" : "未导入"}</div></div>
    </div>
  `;
}

async function applyRemoteConfig() {
  const addr = ipadAddr();
  if (!addr) return showToast(isZh() ? "请先在顶部连接手机/iPad" : "Connect device first", true);
  try {
    const body = {
      metalfx_mode: document.getElementById("rcUpscale").value,
      rcas_mode: document.getElementById("rcSharp").value,
      hdr_mode: document.getElementById("rcHdr").value,
      debanding_mode: document.getElementById("rcDeband").value,
      max_fps: Number(document.getElementById("rcFps").value),
      frame_gen_mode: document.getElementById("rcFg").value,
      external_display_mode: document.getElementById("rcExt").value,
      spatial_audio_mode: document.getElementById("rcAudio").value,
      head_tracking: document.getElementById("rcHt").value === "true",
      haptics_mode: document.getElementById("rcHap").value,
      haptics_strength: document.getElementById("rcHapStr").value,
      perf_hud: document.getElementById("rcHud").value === "true",
    };
    const r = await invoke("apply_remote_config", { ipad_addr: addr, body });
    if (r.ok === false) {
      showToast(r.error || "下发失败", true);
    } else {
      showToast(isZh() ? "画质、音频与触感设置已下发 ✓" : "Remote presets applied ✓");
      refreshAll();
    }
  } catch (e) {
    showToast(String(e), true);
  }
}

// ── Tab 6: Dual-Channel Updates ──

async function saveUpdateCfg() {
  try {
    await invoke("save_update_config", {
      channel: document.getElementById("upChannel").value,
      auto_check: document.getElementById("upAutoCheck").checked,
    });
    showToast(isZh() ? "更新通道设置已保存 ✓" : "Update channel saved ✓");
  } catch (e) {
    showToast(String(e), true);
  }
}

function renderUpdateStatus(res) {
  const card = document.getElementById("upStatusCard");
  if (!res || !res.ok) {
    card.innerHTML = `<div class="toast-banner err" style="margin:0;">${escHtml(res?.error || "检查更新失败")}</div>`;
    return;
  }
  const hasDesktop = !!(res.recommended_desktop_asset && res.recommended_desktop_asset.url);
  const hasIpad = !!(res.ios_assets && res.ios_assets.ipad_ipa && res.ios_assets.ipad_ipa.url);
  const hasIphone = !!(res.ios_assets && res.ios_assets.iphone_ipa && res.ios_assets.iphone_ipa.url);
  document.getElementById("upBtnDesktop").style.display = hasDesktop ? "inline-block" : "none";
  document.getElementById("upBtnIpad").style.display = hasIpad ? "inline-block" : "none";
  document.getElementById("upBtnIphone").style.display = hasIphone ? "inline-block" : "none";

  const pill = document.getElementById("updatePill");
  if (res.update_available) {
    pill.className = "pill warn";
    pill.textContent = isZh() ? `发现新版 ${res.latest_tag}` : `Update ${res.latest_tag}`;
  } else {
    pill.className = "pill ok";
    pill.textContent = `v${res.current_version}`;
  }

  card.innerHTML = `
    <div class="kv-grid">
      <div class="kv-item"><div class="kv-k">当前桌面版本</div><div class="kv-v">v${escHtml(res.current_version || "0.4.0")}</div></div>
      <div class="kv-item"><div class="kv-k">通道最新版本</div><div class="kv-v">${escHtml(res.latest_tag || "--")} ${res.update_available ? "🆕" : "✓ 已最新"}</div></div>
      <div class="kv-item"><div class="kv-k">更新通道</div><div class="kv-v">${res.channel === "beta" ? "Beta 抢先版" : "Stable 正式版"}</div></div>
    </div>
    ${res.notes ? `<div class="muted" style="margin-top:10px;white-space:pre-wrap;">${escHtml(res.notes.slice(0, 600))}</div>` : ""}
  `;
}

async function checkUpdates(showToastResult) {
  try {
    const r = await invoke("check_updates", { channel: document.getElementById("upChannel").value });
    LAST_UPDATE_RES = r;
    renderUpdateStatus(r);
    if (showToastResult && r.ok) {
      showToast(r.update_available
        ? (isZh() ? `发现新版本 ${r.latest_tag}，可直接下载！` : `New release ${r.latest_tag} found!`)
        : (isZh() ? "当前已是最新版本 ✓" : "Already up to date ✓"));
    }
  } catch (e) {
    showToast(String(e), true);
  }
}

async function downloadSelectedAsset(kind) {
  if (!LAST_UPDATE_RES || !LAST_UPDATE_RES.ok) await checkUpdates(false);
  const res = LAST_UPDATE_RES || {};
  let asset = null;
  if (kind === "desktop") asset = res.recommended_desktop_asset;
  else if (kind === "ipad_ipa") asset = res.ios_assets && res.ios_assets.ipad_ipa;
  else if (kind === "iphone_ipa") asset = res.ios_assets && res.ios_assets.iphone_ipa;
  if (!asset || !asset.url) {
    return showToast(isZh() ? "当前版本未附带对应安装包" : "No matching installer in this release", true);
  }
  try {
    const r = await invoke("download_update", { url: asset.url, filename: asset.name });
    if (r.job_id) watchJob(r.job_id, true);
  } catch (e) {
    showToast(String(e), true);
  }
}

function openUpdateReleasePage() {
  openExternal((LAST_UPDATE_RES && LAST_UPDATE_RES.html_url) || "https://github.com/fwordnvidia/MachBox/releases");
}

function formatRunnerLabel(runner) {
  const r = String(runner || "").trim();
  if (!r) return "--";
  if (r === "web_rpgm") return isZh() ? "Web / RPG Maker 原生容器" : "Web / RPG Maker Native Runner";
  if (r.startsWith("x86_")) return isZh() ? "x86 转译回退" : "x86 translation fallback";
  return r;
}

async function runOnDeviceL1L2Inspect() {
  const input = document.getElementById("l1l2InspectPath");
  const box = document.getElementById("l1l2InspectResult");
  const p = (input?.value || "").trim();
  if (!p) {
    return showToast(isZh() ? "请先输入游戏目录或 .exe/.pck/.love 路径" : "Enter a game folder or .exe/.pck/.love path first", true);
  }
  box.style.display = "block";
  box.innerHTML = `<div class="muted">${isZh() ? "正在离线分析引擎结构..." : "Inspecting engine structure offline..."}</div>`;
  try {
    const r = await invoke("inspect_ondevice_l1l2_eligibility", { path: p });
    const ready = !!r.on_device_arm_ready;
    const readyCls = ready ? "ok" : "warn";
    const readyTxt = ready
      ? (isZh() ? "支持免 JIT 原生 ARM64 换壳" : "Zero-JIT ARM64 ready")
      : (isZh() ? "需 x86 转译回退" : "Requires x86 fallback");
    const tierTxt = escHtml(r.tier || "--");
    const engineTxt = escHtml([r.engine || "unknown", r.engine_version || ""].filter(Boolean).join(" "));
    const runnerTxt = escHtml(formatRunnerLabel(r.runner));
    const payloadTxt = escHtml(r.entry_payload || "--");
    const summaryTxt = escHtml(isZh() ? (r.summary_zh || r.summary_en || "") : (r.summary_en || r.summary_zh || ""));
    const repDlls = Array.isArray(r.replaceable_dlls) ? r.replaceable_dlls : [];
    const blkDlls = Array.isArray(r.blocking_dlls) ? r.blocking_dlls : [];
    const repHtml = repDlls.length
      ? repDlls.map((d) => `<code>${escHtml(d)}</code>`).join(", ")
      : `<span class="muted">${isZh() ? "无" : "None"}</span>`;
    const blkHtml = blkDlls.length
      ? blkDlls.map((d) => `<code>${escHtml(d)}</code>`).join(", ")
      : `<span class="muted">${isZh() ? "无" : "None"}</span>`;
    box.innerHTML = `
      <div class="inline-row" style="flex-wrap:wrap;gap:8px;margin-bottom:8px;">
        <span class="pill ${readyCls}">${tierTxt}</span>
        <span class="pill ${readyCls}">${readyTxt}</span>
        <span class="pill">${isZh() ? "引擎" : "Engine"}: ${engineTxt}</span>
        <span class="pill">Runner: ${runnerTxt}</span>
      </div>
      ${summaryTxt ? `<div style="font-size:13px;margin-bottom:8px;">${summaryTxt}</div>` : ""}
      <div class="muted" style="font-size:12px;line-height:1.7;">
        <div><strong>${isZh() ? "入口载荷" : "Entry payload"}:</strong> ${payloadTxt}</div>
        <div><strong>${isZh() ? "可替换 DLL" : "Replaceable DLLs"} (${repDlls.length}):</strong> ${repHtml}</div>
        <div><strong>${isZh() ? "阻塞 DLL / 插件" : "Blocking DLLs"} (${blkDlls.length}):</strong> ${blkHtml}</div>
      </div>
    `;
  } catch (e) {
    box.innerHTML = `<div class="pill err">${isZh() ? "预检失败" : "Inspection failed"}</div><div class="muted" style="margin-top:6px;">${escHtml(String(e))}</div>`;
    showToast(String(e), true);
  }
}

async function runShaderBundleInspect() {
  const input = document.getElementById("mbscBundlePath");
  const buildInput = document.getElementById("mbscExpectedBuild");
  const gpuInput = document.getElementById("mbscExpectedGpu");
  const box = document.getElementById("mbscInspectResult");
  const p = (input?.value || "").trim();
  if (!p) {
    return showToast(isZh() ? "请先输入 .mbsc 文件路径" : "Enter a .mbsc bundle file path first", true);
  }
  const expBuild = (buildInput?.value || "").trim() || null;
  const expGpu = (gpuInput?.value || "").trim() || null;
  box.style.display = "block";
  box.innerHTML = `<div class="muted">${isZh() ? "正在校验 .mbsc 头与载荷 SHA-256..." : "Verifying .mbsc header and payload SHA-256..."}</div>`;
  try {
    const r = await invoke("inspect_shader_warmup_bundle", {
      path: p,
      expected_engine_build_id: expBuild,
      expected_gpu_family: expGpu,
    });
    const entries = Array.isArray(r.entries) ? r.entries : [];
    const targetBadge = r.target_checked
      ? `<span class="pill ok">${isZh() ? "目标设备参数匹配" : "Target matched"}</span>`
      : `<span class="pill">${isZh() ? "仅包内自校验" : "Self-verified"}</span>`;
    const rowsHtml = entries.length
      ? entries.map((en) => {
          const shaShort = escHtml(String(en.sha256_hex || "").slice(0, 12));
          return `<div>• <code>${escHtml(en.name || "")}</code> — ${formatBytes(en.len)} <span class="muted">(SHA-256: ${shaShort}…)</span></div>`;
        }).join("")
      : `<div class="muted">${isZh() ? "无条目" : "No entries"}</div>`;
    box.innerHTML = `
      <div class="inline-row" style="flex-wrap:wrap;gap:8px;margin-bottom:8px;">
        <span class="pill ok">${isZh() ? "SHA-256 校验通过 ✓" : "SHA-256 Verified ✓"}</span>
        ${targetBadge}
        <span class="pill">GPU: ${escHtml(r.gpu_family || "--")}</span>
        <span class="pill">OS: ${escHtml(r.os_version || "--")}</span>
      </div>
      <div class="muted" style="font-size:12px;line-height:1.7;">
        <div><strong>${isZh() ? "引擎构建号" : "Engine Build ID"}:</strong> <code>${escHtml(r.engine_build_id || "--")}</code></div>
        <div><strong>${isZh() ? "包体积 / 载荷体积" : "Bundle / Payload Size"}:</strong> ${formatBytes(r.file_size_bytes)} / ${formatBytes(r.payload_bytes)} (${Number(r.entry_count || 0)} ${isZh() ? "个条目" : "entries"}, fmt v${Number(r.format_version || 1)})</div>
        <div style="margin-top:6px;"><strong>${isZh() ? "归档条目明细" : "Entries"}:</strong>${rowsHtml}</div>
      </div>
    `;
  } catch (e) {
    box.innerHTML = `<div class="pill err">${isZh() ? "校验未通过" : "Verification failed"}</div><div class="muted" style="margin-top:6px;">${escHtml(String(e))}</div>`;
    showToast(String(e), true);
  }
}

// ── Startup & Live Tauri Events ──

(async () => {
  applyLang();
  const savedIp = localStorage.getItem("mc_desk_ipad");
  if (savedIp) document.getElementById("ipadUrl").value = savedIp;

  await listenEvent("job-update", (ev) => {
    if (ev.payload && ev.payload.id === ACTIVE_JOB_ID) {
      applyJobStateToUi(ev.payload);
    }
  });
  await listenEvent("steam-qr-ready", (ev) => {
    const p = ev.payload || {};
    if (p.job_id && p.svg && QR_DISMISSED_FOR_JOB !== p.job_id) {
      ACTIVE_JOB_ID = p.job_id;
      const modal = document.getElementById("qrModal");
      modal.style.display = "flex";
      document.getElementById("qrSvgBox").innerHTML = p.svg;
      document.getElementById("qrStatusText").textContent = isZh()
        ? "请打开手机 Steam App 扫码确认登录..."
        : "Scan QR code with your Steam mobile app...";
    }
  });
  await listenEvent("resign-tick-result", (ev) => {
    const p = ev.payload || {};
    if (p.message || p.error) showToast(p.message || p.error, !p.ok);
  });
  await listenEvent("check-updates-requested", () => {
    switchTab("updates");
    checkUpdates(true);
  });

  await refreshAll();
  scanLanDevices();
  if (document.getElementById("upAutoCheck")?.checked) {
    checkUpdates(false);
  }
})();
