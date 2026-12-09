let API_BASE = "";
let CUR_LANG = localStorage.getItem("mc_desk_lang") || ((navigator.language || "en").toLowerCase().startsWith("zh") ? "zh" : "en");
let LAST_ENV = null;
let LAST_UPDATE_RES = null;
let LAST_SAVE_OVERVIEW = null;
const OPEN_TM_DRAWERS = new Set();

function escHtml(s) {
  return String(s == null ? "" : s)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");
}

const I18N = {
  zh: {
    app_title: "MachBox Desktop",
    app_sub: "零 Xcode 打包 · Win/Mac 拉取 Steam/Epic ARM64 · 7 天免费账号自动续签",
    btn_connect: "连接设备",
    tab_onboard: "1. 免费账号引导",
    tab_games: "2. Steam/Epic 导入与拉取",
    tab_saves: "3. 存档保险箱与同步",
    tab_resign: "4. 7 天自动续签",
    tab_remote: "5. 远程控制中心",
    tab_updates: "6. 更新与通道",
    sv_hero_title: "PC 主档保险箱与时光机一键回滚",
    sv_hero_sub: "已开启防误覆盖保护：首份原始 PC 存档自动永久锁定，每次写回或回滚前都会先保留时光机快照。",
    sv_refresh: "刷新保险箱",
    sv_ch_title: "第 1 步 · 选择手机与电脑共享存档的方式",
    sv_ch_desc: "按你的设备组合挑最省心的路线，无需研究复杂桥接；Windows 不强求安装 iCloud。",
    sv_rec_badge: "推荐",
    sv_cross_badge: "Win · Mac · iOS 全通",
    sv_ch_lan_t: "同 Wi-Fi 局域网直连",
    sv_ch_lan_d: "Win + iPhone 最省心：不注册网盘、不用梯子，回家连同一 Wi-Fi 一键安全互传。",
    sv_ch_ic_t: "iCloud Drive（苹果原生）",
    sv_ch_ic_d: "Mac + iPhone 最佳选择：国内直连、免登录无感同步；不建议 Windows 端使用。",
    sv_ch_wd_t: "WebDAV 云盘（坚果云 / NAS）",
    sv_ch_wd_d: "Win · Mac · iPhone 三端直连不翻墙；支持坚果云、群晖、飞牛 NAS、Alist。",
    sv_ic_lbl: "Mac 端 iCloud Drive 同步目录",
    sv_save_cfg: "保存设置",
    sv_wd_url: "WebDAV 服务器地址",
    sv_wd_path: "远端存放目录",
    sv_wd_user: "账号 / 邮箱",
    sv_wd_pass: "应用专用密码",
    sv_wd_tip: "提示：坚果云请在「账户信息 → 安全选项 → 第三方应用管理」生成专用密码，而非直接填登录密码。",
    sv_wd_test: "一键测试连接",
    sv_sec_title: "第 2 步 · PC 主档安全策略（彻底杜绝手机端意外覆盖）",
    sv_m_conf_t: "🛡️ PC 写保护 · 回写前需我确认（推荐）",
    sv_m_conf_d: "电脑 → 手机随时推送；手机 → 电脑先停在暂存区做 6 项体检，由你核对后再先备份、后覆盖。",
    sv_m_ro_t: "🔒 PC 只读保险 · 绝不改写 Steam/Epic 存档",
    sv_m_ro_d: "严格单向电脑 → 手机；任何情况都不会自动往电脑游戏目录回写，只读 0 风险。",
    sv_m_auto_t: "⚡ 智能自动双向（仅全项体检通过时）",
    sv_m_auto_d: "仅当无闪退、无空档、体积正常且无分叉冲突时自动回写（写入前仍强制先快照），有异常照样拦截。",
    sv_games_title: "第 3 步 · 游戏存档库、待审核手机档与时光机回滚",
    sv_btn_add_custom: "+ 添加自定义游戏存档目录",
    sv_cf_name: "游戏名称",
    sv_cf_pc: "PC 存档文件夹路径",
    sv_cf_ios: "iOS 端相对路径（可选）",
    sv_cf_save: "保存到保险箱列表",
    sv_cf_cancel: "取消",
    ob_title: "免费 Apple ID 新手 3 步向导（7 天开发签名）",
    ob_desc: "所有导入的游戏都运行在同一个 MachBox 容器内，仅占用免费账号的 1 个安装名额与 1 个 App ID。",
    ob_s1_title: "步骤 1 · 插入数据线 & 开启「开发者模式」",
    ob_s1_desc: "首次用数据线连接 iPhone / iPad 后，iOS 才会在「设置 → 隐私与安全性 → 开发者模式」显示开关；打开并按提示重启一次即可。",
    ob_s2_title: "步骤 2 · 信任开发者证书（仿 S2Arm 视觉引导）",
    ob_s2_desc: "通过 Sideloadly / SideStore / Xcode 安装好 MachBox 后，打开前请按下方路径点选信任：",
    ob_crumb: "iOS 设置 → 通用 → VPN 与设备管理",
    ob_mock_r1: "开发者 App",
    ob_mock_r2: "信任 \"你的 Apple ID...\"",
    ob_mock_tap: "点击并信任",
    ob_mock_r3: "已验证 ✓",
    ob_btn_sideloadly: "用 Sideloadly 打开 IPA 安装",
    ob_btn_verify: "我已信任 · 立即检测连通性",
    ob_s3_title: "步骤 3 · IML 高内存权限与 .p12 证书无缝同步",
    ob_s3_desc: "自动核验描述文件是否启用 increased-memory-limit (IML)，并将证书同步给手机端 selfsign.c，避免游戏包与容器签名不一致。",
    ob_btn_syncp12: "同步 .p12 到手机",
    ob_btn_dl_sl: "下载 Sideloadly",
    ob_btn_dl_ss: "获取 SideStore",
    g_local_title: "本机 Steam & Epic / Heroic 一键扫描导入（无需 Xcode）",
    st_all: "全部平台 (Steam + Epic)",
    extra_ph: "可选：自定义 SteamLibrary / Epic 文件夹路径",
    compat_only: "仅显示 🟢 免 JIT 畅玩 (L0/L1/L2)",
    inc_uninst: "包含 Steam 已拥有未安装游戏 (appinfo.vdf)",
    show_geek: "显示极客实验区 (🔴 L4)",
    btn_scan: "扫描游戏库",
    fetch_title: "Windows / 跨平台自动识别与拉取 macOS ARM64 游戏",
    fetch_desc: "Windows 原生 Steam / Epic 只会下载 Windows .exe 版本。此处可先检测游戏是否提供 macOS 构建，用你自己的账号合规拉取 macOS 版后自动校验 arm64 切片并打包推送。",
    lbl_store: "商店平台",
    lbl_appid: "Steam AppID 或 Epic App 名称",
    lbl_user: "账号名（Steam 必填，按工具提示完成令牌验证）",
    btn_check_mac: "1. 检测是否支持 macOS",
    btn_fetch_push: "2. 拉取 ARM64 并打包推送",
    btn_fetch_zip: "仅拉取并打包 ZIP",
    manual_title: "手动推送：本地 .app / 已打包目录 / .zip",
    btn_push_manual: "打包 / 推送",
    rs_title: "7 天免费账号自动续签守护（插线 + 同局域网 Wi-Fi 双触发）",
    rs_desc: "最小化到系统托盘后后台定时巡检；当免费 7 天签名剩余时间低于阈值且检测到插线或同 Wi-Fi 设备时自动续签并同步 .p12。",
    rs_backend: "签名方式",
    rs_thresh: "提前续签阈值（剩余小时数 ≤）",
    rs_en: "启用托盘自动续签",
    rs_usb: "插线时自动触发",
    rs_lan: "同局域网 Wi-Fi 时自动触发",
    rs_iphone: "iPhone 横屏构建模式",
    rs_save: "保存续签策略",
    rs_check: "立即巡检续签",
    rs_force: "强制立即重签",
    rc_title: "远程画质、7.1 空间音频与 Core Haptics 控制中心",
    rc_apply: "下发配置到已连接设备",
    up_title: "双通道自动更新检测与下载 (Stable / Beta)",
    up_desc: "稳定版仅追踪已完成真机验证的发行版；抢先测试版可提前体验空间音频、线性马达双层震动与去色带。下载新 IPA 后会自动填入「7 天自动续签」。",
    up_channel_lbl: "更新通道",
    up_ch_stable: "稳定版 (Stable · 已验证核心功能)",
    up_ch_beta: "抢先体验版 (Beta / Pre-release)",
    up_auto_lbl: "启动时自动检测更新",
    up_btn_check: "立即检测更新",
    up_btn_dl_desktop: "下载桌面端更新",
    up_btn_dl_ipad: "下载最新 iPad IPA（同步续签）",
    up_btn_dl_iphone: "下载最新 iPhone IPA（同步续签）",
    up_btn_web: "打开发布页",
    lang_btn: "English"
  },
  en: {
    app_title: "MachBox Desktop",
    app_sub: "Zero-Xcode Packager · Steam/Epic ARM64 Fetcher · 7-Day Auto-Resign",
    btn_connect: "Connect",
    tab_onboard: "1. Free Account Setup",
    tab_games: "2. Steam / Epic & ARM64 Fetch",
    tab_saves: "3. Save Vault & Sync",
    tab_resign: "4. 7-Day Auto-Resign",
    tab_remote: "5. Remote Control Center",
    tab_updates: "6. Updates & Channels",
    sv_hero_title: "PC Master Save Vault & One-Click Time Machine Rollback",
    sv_hero_sub: "Overwrite protection active: your first PC master save is locked permanently, and every apply or rollback saves an undoable snapshot first.",
    sv_refresh: "Refresh Vault",
    sv_ch_title: "Step 1 · Choose How Your Devices Share Saves",
    sv_ch_desc: "Pick the simplest sync path for your PC + iPhone/iPad setup. No awkward workarounds or Windows iCloud headaches.",
    sv_rec_badge: "Recommended",
    sv_cross_badge: "Win · Mac · iOS",
    sv_ch_lan_t: "Same Wi-Fi (LAN Direct)",
    sv_ch_lan_d: "Best for Windows + iPhone. Zero cloud accounts, no proxy needed, syncs directly over home Wi-Fi.",
    sv_ch_ic_t: "iCloud Drive (Apple Native)",
    sv_ch_ic_d: "Best for Mac + iPhone. Zero sign-in, works anywhere. Not recommended on Windows due to iCloud Windows instability.",
    sv_ch_wd_t: "WebDAV Cloud (Jianguoyun / NAS)",
    sv_ch_wd_d: "Direct sync across Win, Mac & iPhone without proxy. Works with Jianguoyun, Synology, fnOS, or Alist.",
    sv_ic_lbl: "Mac iCloud Drive Sync Folder",
    sv_save_cfg: "Save Settings",
    sv_wd_url: "WebDAV Server URL",
    sv_wd_path: "Remote Folder",
    sv_wd_user: "Username / Email",
    sv_wd_pass: "App Password",
    sv_wd_tip: "Tip: On Jianguoyun, create a dedicated third-party App Password in Security Settings instead of your login password.",
    sv_wd_test: "Test Connection",
    sv_sec_title: "Step 2 · PC Master Safety Policy (Prevent Accidental Overwrites)",
    sv_m_conf_t: "🛡️ Write-Protected (Recommended)",
    sv_m_conf_d: "PC → Mobile pushes freely. Mobile → PC stages for 6-layer health checks & your 1-click confirmation, backing up PC first.",
    sv_m_ro_t: "🔒 PC Read-Only Vault",
    sv_m_ro_d: "Strict 1-way PC → Mobile mirror. Never writes back to your Steam/Epic PC save folder automatically.",
    sv_m_auto_t: "⚡ Smart Auto (Clean Only)",
    sv_m_auto_d: "Auto-applies mobile progress only when all 6 health checks pass cleanly; blocks crashes, 0-byte files & conflicts.",
    sv_games_title: "Step 3 · Game Save Vault & One-Click Rollback",
    sv_btn_add_custom: "+ Add Custom Save Folder",
    sv_cf_name: "Game Name",
    sv_cf_pc: "PC Save Folder Path",
    sv_cf_ios: "iOS Relative Path (Optional)",
    sv_cf_save: "Register Save Folder",
    sv_cf_cancel: "Cancel",
    ob_title: "Free Apple Account Interactive Setup Guide (7-Day Developer Profile)",
    ob_desc: "All imported games live inside the single MachBox app, consuming only 1 App slot and 1 App ID on a free 7-day Apple ID.",
    ob_s1_title: "Step 1 · USB Connection & iOS Developer Mode",
    ob_s1_desc: "Connect your iPad/iPhone with USB so iOS reveals Settings → Privacy & Security → Developer Mode. Turn Developer Mode ON and reboot if prompted.",
    ob_s2_title: "Step 2 · Trust Developer App (VPN & Device Management Visual Guide)",
    ob_s2_desc: "After installing MachBox via Sideloadly, SideStore, or Xcode, trust your developer certificate on the iOS device before opening:",
    ob_crumb: "iOS Settings → General → VPN & Device Management",
    ob_mock_r1: "DEVELOPER APP",
    ob_mock_r2: "Trust \"your-apple-id@...\"",
    ob_mock_tap: "Tap & Trust",
    ob_mock_r3: "Verified ✓",
    ob_btn_sideloadly: "Launch Sideloadly with IPA",
    ob_btn_verify: "I Trusted It · Verify Connection",
    ob_s3_title: "Step 3 · High Memory (IML) & Zero-Friction .p12 Sync",
    ob_s3_desc: "Checks whether increased-memory-limit (IML) is active on your profile and syncs your signing certificate to on-device selfsign.c.",
    ob_btn_syncp12: "Sync .p12 to Device",
    ob_btn_dl_sl: "Get Sideloadly",
    ob_btn_dl_ss: "Get SideStore",
    g_local_title: "Local Steam & Epic / Heroic One-Click Import (Zero Xcode)",
    st_all: "All Stores (Steam + Epic)",
    extra_ph: "Optional custom SteamLibrary / Epic path",
    compat_only: "Show 🟢 Zero-JIT Ready (L0/L1/L2) only",
    inc_uninst: "Include owned uninstalled Steam games",
    show_geek: "Show Geek Lab (🔴 L4)",
    btn_scan: "Scan Local Libraries",
    fetch_title: "Cross-Platform macOS ARM64 Fetcher (Windows & Mac)",
    fetch_desc: "On Windows, native Steam/Epic clients only download Windows binaries. Check macOS availability, fetch macOS depot with your own account, verify arm64 slices automatically, pack with Zero Xcode, and push to iOS.",
    lbl_store: "Store",
    lbl_appid: "Steam AppID / Epic App Name",
    lbl_user: "Account Username (Steam login; follow 2FA prompt)",
    btn_check_mac: "1. Check macOS Support",
    btn_fetch_push: "2. Fetch macOS ARM64 + Pack & Push",
    btn_fetch_zip: "Fetch & Pack ZIP Only",
    manual_title: "Manual Push: .app Bundle / Packed Dir / .zip",
    btn_push_manual: "Pack / Push",
    rs_title: "7-Day Free Account Auto-Resign (USB Plug-in & Same-LAN Wi-Fi)",
    rs_desc: "Runs quietly in the system tray and renews your MachBox signature + syncs .p12 before the 7-day free certificate expires.",
    rs_backend: "Signing Backend",
    rs_thresh: "Auto-Renew Threshold (Remaining Hours ≤)",
    rs_en: "Enable Tray Auto-Resign",
    rs_usb: "Trigger on USB Plug-in",
    rs_lan: "Trigger on Same-LAN Wi-Fi",
    rs_iphone: "iPhone Landscape Build",
    rs_save: "Save Auto-Resign Policy",
    rs_check: "Check Auto-Resign Now",
    rs_force: "Force Renew Now",
    rc_title: "Remote Graphics, 7.1 Spatial Audio & Core Haptics Presets",
    rc_apply: "Apply Presets to Connected Device",
    up_title: "Dual-Channel Auto-Update & Channel Switcher",
    up_desc: "Choose Stable (device-verified core) or Beta (Early Access for Spatial Audio, Core Haptics & Debanding previews). Downloading a new IPA automatically updates the 7-Day Auto-Resign path.",
    up_channel_lbl: "Update Channel",
    up_ch_stable: "Stable (Device-Verified Release)",
    up_ch_beta: "Early Access / Beta (Pre-release Previews)",
    up_auto_lbl: "Auto-check on startup",
    up_btn_check: "Check for Updates Now",
    up_btn_dl_desktop: "Download Desktop Update",
    up_btn_dl_ipad: "Download iPad IPA (Auto-Sync Resign)",
    up_btn_dl_iphone: "Download iPhone IPA (Auto-Sync Resign)",
    up_btn_web: "Open Release Page",
    lang_btn: "中文"
  }
};

function tr(k) { return (I18N[CUR_LANG] && I18N[CUR_LANG][k]) || I18N.en[k] || k; }

function applyLang() {
  document.documentElement.lang = CUR_LANG === "zh" ? "zh-CN" : "en";
  document.querySelectorAll("[data-i18n]").forEach(el => { el.textContent = tr(el.getAttribute("data-i18n")); });
  document.querySelectorAll("[data-i18n-ph]").forEach(el => { el.placeholder = tr(el.getAttribute("data-i18n-ph")); });
  document.getElementById("langBtn").textContent = tr("lang_btn");
}

function toggleLang() {
  CUR_LANG = CUR_LANG === "zh" ? "en" : "zh";
  localStorage.setItem("mc_desk_lang", CUR_LANG);
  applyLang();
  if (LAST_SAVE_OVERVIEW) renderSaveOverview(LAST_SAVE_OVERVIEW);
}

function switchTab(name) {
  document.querySelectorAll(".tab-btn").forEach(b => b.classList.toggle("active", b.getAttribute("data-tab") === name));
  document.querySelectorAll(".tab-panel").forEach(p => p.classList.toggle("active", p.id === `tab-${name}`));
  if (name === "saves") loadSaveVault(false);
}

async function initBackendBase() {
  if (window.__TAURI__ && window.__TAURI__.core) {
    try {
      API_BASE = await window.__TAURI__.core.invoke("get_backend_url");
      if (window.__TAURI__.event) {
        window.__TAURI__.event.listen("resign-tick-requested", () => refreshAll());
        window.__TAURI__.event.listen("check-updates-requested", () => {
          switchTab("updates");
          checkUpdates(true);
        });
      }
      return;
    } catch (_) {}
  }
  API_BASE = window.location.origin.startsWith("http") ? window.location.origin : "http://127.0.0.1:18430";
}

function openExternal(url) {
  if (window.__TAURI__ && window.__TAURI__.core) {
    window.__TAURI__.core.invoke("open_external_url", { url });
  } else {
    window.open(url, "_blank");
  }
}

async function apiGet(path) {
  const r = await fetch(`${API_BASE}${path}`);
  return r.json();
}

async function apiPost(path, body) {
  const r = await fetch(`${API_BASE}${path}`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body || {}),
  });
  return r.json();
}

function ipadAddr() {
  const v = document.getElementById("ipadUrl").value.trim();
  if (v) localStorage.setItem("mc_desk_ipad", v);
  return v;
}

function setPill(id, cls, txt) {
  const el = document.getElementById(id);
  el.className = `pill ${cls || ""}`;
  el.textContent = txt;
}

async function refreshAll() {
  try {
    const env = await apiGet("/local/env");
    LAST_ENV = env;
    const usbN = (env.usb_devices || []).length;
    setPill("usbPill", usbN > 0 ? "ok" : "", `USB: ${usbN}`);

    const pi = env.profile_info || {};
    const ev = env.resign_eval || {};
    if (pi.ok) {
      const h = Number(pi.hours_remaining || 0).toFixed(1);
      const cls = ev.urgency === "expired" ? "err" : (ev.urgency === "soon" ? "warn" : "ok");
      setPill("certPill", cls, `${pi.is_free_account ? "7d Free" : "Paid"}: ${h}h${pi.has_iml ? " · IML✓" : ""}`);
      document.getElementById("profileInspectPre").textContent = JSON.stringify(pi, null, 2);
    } else {
      setPill("certPill", "warn", CUR_LANG === "zh" ? "证书未配置" : "No Profile");
      document.getElementById("profileInspectPre").textContent = CUR_LANG === "zh" ? "未配置 .mobileprovision（可用 Sideloadly/SideStore 免配安装）" : "No .mobileprovision configured (Sideloadly / SideStore ready).";
    }

    const rc = env.resign_config || {};
    document.getElementById("rsBackend").value = rc.backend || "auto";
    document.getElementById("rsThresh").value = String(Math.round(rc.renew_threshold_hours || 48));
    document.getElementById("rsProfilePath").value = rc.profile_path || "";
    document.getElementById("rsP12Path").value = rc.p12_path || "";
    document.getElementById("rsBundleId").value = rc.bundle_id || "";
    document.getElementById("rsIpaPath").value = rc.ipa_path || "";
    document.getElementById("rsTeamId").value = rc.team_id || "";
    document.getElementById("rsIdentity").value = rc.identity || "";
    document.getElementById("rsEnabled").checked = rc.enabled !== false;
    document.getElementById("rsUsb").checked = rc.trigger_usb !== false;
    document.getElementById("rsLan").checked = rc.trigger_lan !== false;
    document.getElementById("rsIphone").checked = !!rc.iphone_mode;

    renderFetchTools(env.fetch_tools || {});
    const uc = env.update_config || {};
    document.getElementById("upChannel").value = uc.channel || "stable";
    document.getElementById("upAutoCheck").checked = uc.auto_check !== false;
    setPill("updatePill", "", `v${env.app_version || "0.2.2"} · ${(uc.channel || "stable")}`);
    await checkOnboarding();
    loadSaveVault(false);
    if (uc.auto_check !== false && !LAST_UPDATE_RES) {
      checkUpdates(false);
    }
  } catch (e) {
    setPill("lanPill", "err", `Err: ${e}`);
  }
}

function renderFetchTools(ft) {
  const row = document.getElementById("fetchToolsRow");
  row.innerHTML = "";
  for (const [k, info] of Object.entries(ft)) {
    const p = document.createElement("span");
    p.className = `pill ${info.available ? "ok" : "warn"}`;
    p.textContent = `${k}: ${info.available ? "Ready ✓" : "Missing"}`;
    if (!info.available && info.install_url) {
      p.style.cursor = "pointer";
      p.onclick = () => openExternal(info.install_url);
    }
    row.appendChild(p);
  }
}

async function checkOnboarding() {
  const ipad = ipadAddr();
  const ob = await apiGet(`/local/onboarding-check?ipad=${encodeURIComponent(ipad)}`);
  setPill("obStep1Pill", ob.step1_usb_connected ? "ok" : "warn", ob.step1_usb_connected ? "USB Ready ✓" : "Waiting USB");
  document.getElementById("usbListText").textContent = (ob.usb_devices || []).length
    ? JSON.stringify(ob.usb_devices)
    : (CUR_LANG === "zh" ? "未检测到 USB 设备（若是无线 SideStore/LAN 用户可直接进行第 2 步）" : "No USB device detected (SideStore/LAN users can proceed to Step 2).");

  setPill("obStep2Pill", ob.step2_lan_trusted ? "ok" : "warn", ob.step2_lan_trusted ? "Trusted & Online ✓" : "Pending Trust");
  setPill("lanPill", ob.step2_lan_trusted ? "ok" : "", ob.step2_lan_trusted ? "LAN Online" : "LAN: Offline");

  const s3ok = ob.step3_iml_granted || ob.step3_cert_synced;
  setPill("obStep3Pill", s3ok ? "ok" : "warn", ob.step3_iml_granted ? "IML ✓" : (ob.step3_cert_synced ? "Cert ✓" : "Optional"));

  if (ob.lan_status && ob.lan_status.ok) {
    const j = ob.lan_status;
    document.getElementById("remoteStatusPre").textContent = JSON.stringify(j, null, 2);
    if (j.cert_loaded) {
      setPill(
        "certPill",
        j.cert_matches_profile === false ? "warn" : "ok",
        j.cert_matches_profile === false
          ? (CUR_LANG === "zh" ? "证书待对齐" : "Cert Mismatch")
          : (CUR_LANG === "zh" ? "证书就绪 ✓" : "Cert Ready ✓")
      );
    }
    if (j.app_version) {
      setPill("updatePill", "", `v${j.app_version} · ${j.release_channel || "beta"}`);
    }
    document.getElementById("rcUpscale").value = j.upscale || "auto";
    document.getElementById("rcSharp").value = j.sharpness || "medium";
    document.getElementById("rcHdr").value = j.auto_hdr || "pumbo";
    document.getElementById("rcDeband").value = j.deband || "low";
    document.getElementById("rcFps").value = j.frame_cap || "0";
    document.getElementById("rcFg").value = j.frame_gen || "off";
    document.getElementById("rcExt").value = j.ext_mirror || "tv_only";
    document.getElementById("rcAudio").value = j.spatial_audio || "auto";
    document.getElementById("rcHt").value = j.head_tracking ? "true" : "false";
    document.getElementById("rcHap").value = j.haptics_mode || "auto";
    document.getElementById("rcHapStr").value = j.haptics_strength || "medium";
    document.getElementById("rcHud").value = j.perf_hud === false ? "false" : "true";
  }
}

async function openSideloadly() {
  const ipa = document.getElementById("rsIpaPath").value.trim();
  const res = await apiPost("/local/resign/sideloadly", { ipa_path: ipa });
  if (!res.ok && res.install_url) openExternal(res.install_url);
}

async function syncP12Now() {
  const p12 = document.getElementById("rsP12Path").value.trim();
  const ipad = ipadAddr();
  if (!p12 || !ipad) return alert(CUR_LANG === "zh" ? "请先填写设备 IP 和 .p12 路径" : "Enter Device IP and .p12 path first.");
  const r = await apiPost("/local/push-p12", { ipad, path: p12, password: "" });
  alert(JSON.stringify(r));
  await checkOnboarding();
}

function tierBadgeHtml(g) {
  const tier = escHtml(g.tier || "L3");
  const b = g.badge || (g.compatible ? "green_no_jit" : "yellow_jit");
  if (b === "green_no_jit") {
    return `<span class="badge b-green">${CUR_LANG === "zh" ? "🟢 免 JIT 畅玩" : "🟢 Zero-JIT"} · ${tier}</span>`;
  }
  if (b === "red_geek") {
    return `<span class="badge b-red">${CUR_LANG === "zh" ? "🔴 极客实验" : "🔴 Geek Lab"} · ${tier}</span>`;
  }
  if (b === "gray_unsupported") {
    return `<span class="badge b-gray">${CUR_LANG === "zh" ? "⚪ 建议串流" : "⚪ Stream Only"} · ${tier}</span>`;
  }
  return `<span class="badge b-yellow">${CUR_LANG === "zh" ? "🟡 需开启 JIT" : "🟡 Needs JIT"} · ${tier}</span>`;
}

async function scanLocalStores() {
  const grid = document.getElementById("gamesGrid");
  grid.innerHTML = "";
  const st = document.getElementById("storeFilter").value;
  const ex = document.getElementById("extraDir").value.trim();
  const co = document.getElementById("compatOnly").checked;
  const incU = document.getElementById("incUninstalled")?.checked || false;
  const geek = document.getElementById("showGeek")?.checked || false;
  const r = await apiPost("/local/scan-stores", {
    store: st,
    extra_dir: ex,
    compatible_only: co,
    include_uninstalled: incU,
    show_geek: geek,
  });
  const games = r.games || [];
  const bc = r.badge_counts || {};
  document.getElementById("scanSummary").textContent = CUR_LANG === "zh"
    ? `共 ${games.length} 款 · 🟢 免 JIT ${bc.green_no_jit || 0} · 🟡 需 JIT ${bc.yellow_jit || 0} · 🔴 极客 ${bc.red_geek || 0} · ⚪ 串流 ${bc.gray_unsupported || 0}`
    : `Showing ${games.length} · 🟢 Zero-JIT ${bc.green_no_jit || 0} · 🟡 JIT ${bc.yellow_jit || 0} · 🔴 Geek ${bc.red_geek || 0} · ⚪ Stream ${bc.gray_unsupported || 0}`;
  for (const g of games.slice(0, 200)) {
    const div = document.createElement("div");
    div.className = "gcard";
    const cov = g.cover_path ? `<img class="gcov" src="${API_BASE}/local/cover?path=${encodeURIComponent(g.cover_path)}" />` : `<div class="gcov">🎮</div>`;
    const engBadge = g.engine && g.engine !== "unknown" ? `<span class="badge">${escHtml(g.engine + (g.engine_version ? " " + g.engine_version : ""))}</span>` : "";
    const reason = CUR_LANG === "zh" ? (g.reason_zh || g.reason_en || "") : (g.reason_en || g.reason_zh || "");
    const canAct = (g.installed !== false) && (g.compatible || g.repack_supported);
    div.innerHTML = `<div class="ghead">${cov}<div><div class="gtitle">${escHtml(g.name)}</div><div><span class="badge b-store">${escHtml(g.store.toUpperCase())}</span>${tierBadgeHtml(g)}${engBadge}</div><div class="muted">${g.installed === false ? (CUR_LANG === "zh" ? "未安装 (Steam 库)" : "Uninstalled (Steam Library)") : escHtml(g.size_human || "")}</div></div></div><div class="greason">${escHtml(reason)}</div>`;
    const row = document.createElement("div");
    row.className = "inline-row";
    const b1 = document.createElement("button");
    b1.className = "btn sm";
    b1.textContent = g.installed === false
      ? (CUR_LANG === "zh" ? "未安装" : "Not Installed")
      : (g.repack_supported ? (CUR_LANG === "zh" ? "⚡ 一键换壳导入" : "⚡ 1-Click Repack") : (CUR_LANG === "zh" ? "一键导入" : "1-Click Import"));
    b1.disabled = !canAct;
    b1.onclick = () => startImportLocal(g, false);
    const b2 = document.createElement("button");
    b2.className = "btn sec sm";
    b2.textContent = "ZIP";
    b2.disabled = !canAct;
    b2.onclick = () => startImportLocal(g, true);
    row.appendChild(b1);
    row.appendChild(b2);
    div.appendChild(row);
    grid.appendChild(div);
  }
}

async function startImportLocal(g, packOnly) {
  const ipad = ipadAddr();
  if (!packOnly && !ipad) return alert(CUR_LANG === "zh" ? "请先在顶部填写设备 IP" : "Enter Device IP at top first.");
  const target = g.target_path || g.app_path || g.install_dir || "";
  const r = await apiPost("/local/import-store", {
    ipad,
    target_path: target,
    app_path: g.app_path || "",
    cover_path: g.cover_path || "",
    steam_app_id: g.app_id ? String(g.app_id) : "",
    pack_only: packOnly,
    repack_engine: g.repack_engine || "auto",
  });
  if (r.job_id) pollJob(r.job_id);
}

async function checkMacSupport() {
  const store = document.getElementById("fetchStore").value;
  const app_id = document.getElementById("fetchAppId").value.trim();
  const r = await apiPost("/local/fetch/check", { store, app_id });
  document.getElementById("fetchCheckResult").textContent = JSON.stringify(r);
}

async function startFetchJob(packOnly) {
  const store = document.getElementById("fetchStore").value;
  const app_id = document.getElementById("fetchAppId").value.trim();
  const username = document.getElementById("fetchUser").value.trim();
  const ipad = ipadAddr();
  if (!packOnly && !ipad) return alert(CUR_LANG === "zh" ? "请先在顶部填写设备 IP" : "Enter Device IP at top first.");
  const r = await apiPost("/local/fetch/start", { store, app_id, username, ipad, pack_only: packOnly });
  if (r.job_id) pollJob(r.job_id);
}

async function pushManualPath() {
  const p = document.getElementById("manualPath").value.trim();
  const ipad = ipadAddr();
  if (!p || !ipad) return;
  if (!p.toLowerCase().endsWith(".zip")) {
    const r = await apiPost("/local/import-store", {
      ipad,
      target_path: p,
      repack_engine: "auto",
      pack_only: false,
    });
    if (r.job_id) pollJob(r.job_id);
  } else {
    const r = await apiPost("/local/push-game", { ipad, path: p });
    alert(JSON.stringify(r));
  }
}

async function pollJob(id) {
  const wrap = document.getElementById("jobWrap");
  wrap.style.display = "block";
  const j = await apiGet(`/local/job/${id}`);
  document.getElementById("jobFill").style.width = `${Math.round((j.progress || 0) * 100)}%`;
  document.getElementById("jobText").textContent = `[${j.stage}] ${j.message}`;
  document.getElementById("jobLog").textContent = (j.logs || []).join("\n") + (j.done ? "\n" + JSON.stringify(j.result || { error: j.error }, null, 2) : "");
  if (!j.done) setTimeout(() => pollJob(id), 750);
  else refreshAll();
}

async function saveResignCfg() {
  const body = {
    enabled: document.getElementById("rsEnabled").checked,
    trigger_usb: document.getElementById("rsUsb").checked,
    trigger_lan: document.getElementById("rsLan").checked,
    iphone_mode: document.getElementById("rsIphone").checked,
    backend: document.getElementById("rsBackend").value,
    renew_threshold_hours: Number(document.getElementById("rsThresh").value),
    profile_path: document.getElementById("rsProfilePath").value.trim(),
    p12_path: document.getElementById("rsP12Path").value.trim(),
    bundle_id: document.getElementById("rsBundleId").value.trim(),
    ipa_path: document.getElementById("rsIpaPath").value.trim(),
    team_id: document.getElementById("rsTeamId").value.trim(),
    identity: document.getElementById("rsIdentity").value.trim(),
  };
  const r = await apiPost("/local/resign/config", body);
  const pre = document.getElementById("resignLogPre");
  pre.style.display = "block";
  pre.textContent = JSON.stringify(r, null, 2);
  await refreshAll();
}

async function runResignTick(force) {
  const r = await apiPost("/local/resign/tick", { ipad: ipadAddr(), force });
  const pre = document.getElementById("resignLogPre");
  pre.style.display = "block";
  pre.textContent = JSON.stringify(r, null, 2);
  await refreshAll();
}

async function applyRemoteConfig() {
  const ipad = ipadAddr();
  if (!ipad) return;
  const r = await apiPost("/local/config", {
    ipad,
    upscale: document.getElementById("rcUpscale").value,
    sharpness: document.getElementById("rcSharp").value,
    auto_hdr: document.getElementById("rcHdr").value,
    deband: document.getElementById("rcDeband").value,
    frame_cap: document.getElementById("rcFps").value,
    frame_gen: document.getElementById("rcFg").value,
    ext_mirror: document.getElementById("rcExt").value,
    spatial_audio: document.getElementById("rcAudio").value,
    head_tracking: document.getElementById("rcHt").value === "true",
    haptics_mode: document.getElementById("rcHap").value,
    haptics_strength: document.getElementById("rcHapStr").value,
    perf_hud: document.getElementById("rcHud").value === "true",
  });
  document.getElementById("remoteStatusPre").textContent = JSON.stringify(r, null, 2);
  await checkOnboarding();
}

async function saveUpdateCfg() {
  const ch = document.getElementById("upChannel").value;
  const ac = document.getElementById("upAutoCheck").checked;
  await apiPost("/local/update/config", { channel: ch, auto_check: ac });
  checkUpdates(false);
}

async function checkUpdates(interactive) {
  const ch = document.getElementById("upChannel").value;
  const pre = document.getElementById("upStatusPre");
  if (interactive) pre.textContent = CUR_LANG === "zh" ? "正在向 GitHub Releases 查询更新..." : "Checking GitHub Releases...";
  const res = await apiGet(`/local/update/check?channel=${encodeURIComponent(ch)}`);
  LAST_UPDATE_RES = res;
  if (!res.ok) {
    setPill("updatePill", "warn", `v${res.current_version || "?"}`);
    if (interactive) pre.textContent = `Error: ${res.error || "Network error"}`;
    return;
  }
  const hasUpd = !!res.update_available;
  const chLabel = res.channel === "beta" ? "Beta" : "Stable";
  if (hasUpd) {
    setPill("updatePill", "warn", `${res.latest_tag} Available!`);
  } else {
    setPill("updatePill", "ok", `v${res.current_version} (${chLabel})`);
  }
  const dAsset = res.recommended_desktop_asset;
  const ipadAsset = res.ios_assets && res.ios_assets.ipad_ipa;
  const iphoneAsset = res.ios_assets && res.ios_assets.iphone_ipa;
  document.getElementById("upBtnDesktop").style.display = dAsset ? "inline-flex" : "none";
  document.getElementById("upBtnIpad").style.display = ipadAsset ? "inline-flex" : "none";
  document.getElementById("upBtnIphone").style.display = iphoneAsset ? "inline-flex" : "none";

  pre.textContent = JSON.stringify({
    current_version: res.current_version,
    channel: res.channel,
    latest_tag: res.latest_tag,
    is_prerelease: res.is_prerelease,
    update_available: res.update_available,
    published_at: res.published_at,
    release_name: res.release_name,
    desktop_asset: dAsset ? dAsset.name : null,
    ipad_ipa: ipadAsset ? ipadAsset.name : null,
    iphone_ipa: iphoneAsset ? iphoneAsset.name : null,
    notes_preview: (res.release_notes || "").slice(0, 500),
  }, null, 2);
}

async function downloadSelectedAsset(kind) {
  if (!LAST_UPDATE_RES || !LAST_UPDATE_RES.ok) await checkUpdates(true);
  const res = LAST_UPDATE_RES || {};
  let asset = null;
  if (kind === "desktop") asset = res.recommended_desktop_asset;
  else if (kind === "ipad_ipa") asset = res.ios_assets && res.ios_assets.ipad_ipa;
  else if (kind === "iphone_ipa") asset = res.ios_assets && res.ios_assets.iphone_ipa;
  if (!asset || !asset.url) return alert(CUR_LANG === "zh" ? "该通道当前版本未附带对应安装包。" : "No matching asset in this release.");

  const r = await apiPost("/local/update/download", {
    url: asset.url,
    filename: asset.name,
    kind,
    auto_open: kind === "desktop",
  });
  if (r.job_id) pollUpdateJob(r.job_id);
}

async function pollUpdateJob(id) {
  const wrap = document.getElementById("upJobWrap");
  wrap.style.display = "block";
  const j = await apiGet(`/local/job/${id}`);
  document.getElementById("upJobFill").style.width = `${Math.round((j.progress || 0) * 100)}%`;
  document.getElementById("upJobText").textContent = `[${j.stage}] ${j.message}`;
  if (!j.done) setTimeout(() => pollUpdateJob(id), 500);
  else if (j.ok && j.result && j.result.path) {
    document.getElementById("upJobText").textContent = `✓ ${j.result.path}`;
    refreshAll();
  }
}

function openUpdateReleasePage() {
  const url = (LAST_UPDATE_RES && LAST_UPDATE_RES.release_url) || "https://github.com/fwordnvidia/MachBox/releases";
  openExternal(url);
}

// ---- Save Vault, Cloud/LAN Sync & One-Click Time Machine Rollback ----

function showSvToast(msg, isErr) {
  const el = document.getElementById("svToast");
  if (!el) return;
  el.style.display = "block";
  el.className = isErr ? "toast-banner err" : "toast-banner";
  el.textContent = msg;
}

function formatEpoch(sec) {
  if (!sec) return "--";
  try {
    return new Date(sec * 1000).toLocaleString();
  } catch (_) {
    return String(sec);
  }
}

function reasonBadgeText(reason) {
  const mapZh = {
    initial_pc_master: "🔒 原始 PC 主档",
    pre_apply_backup: "🛡️ 覆盖前自动备份",
    pre_rollback_backup: "↩️ 回滚前现场",
    pre_sync_backup: "☁️ 同步前备份",
    manual_backup: "📌 手动备份",
  };
  const mapEn = {
    initial_pc_master: "🔒 Original PC Master",
    pre_apply_backup: "🛡️ Pre-Overwrite Backup",
    pre_rollback_backup: "↩️ Pre-Rollback State",
    pre_sync_backup: "☁️ Pre-Sync Backup",
    manual_backup: "📌 Manual Backup",
  };
  return (CUR_LANG === "zh" ? mapZh : mapEn)[reason] || reason;
}

async function loadSaveVault(showToast) {
  try {
    const ov = await apiGet("/local/saves/overview");
    if (!ov || !ov.ok) return;
    LAST_SAVE_OVERVIEW = ov;
    renderSaveOverview(ov);
    if (showToast) {
      showSvToast(CUR_LANG === "zh" ? "存档保险箱已刷新 ✓" : "Save Vault refreshed ✓", false);
    }
  } catch (e) {
    showSvToast(String(e), true);
  }
}

function renderSaveOverview(ov) {
  const cfg = ov.config || {};
  const ch = cfg.channel || "lan";
  const mode = cfg.safety_mode || "safe_confirm";
  const isZh = CUR_LANG === "zh";

  const recCh = ov.recommended_channel || "lan";
  document.getElementById("svRecLan").style.display = recCh === "lan" ? "inline-flex" : "none";
  document.getElementById("svRecIcloud").style.display = recCh === "icloud" ? "inline-flex" : "none";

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

  const osTxt = ov.platform === "darwin"
    ? (isZh ? "检测到当前为 macOS：推荐 iCloud Drive（国内直连免登录）或同 Wi-Fi 局域网。" : "macOS detected: iCloud Drive (native) or Same Wi-Fi LAN recommended.")
    : (isZh ? "检测到当前为 Windows：强烈推荐使用「同 Wi-Fi 局域网」或「WebDAV（坚果云/NAS）」，避开 Win 版 iCloud 卡顿。" : "Windows detected: LAN Direct or WebDAV recommended (avoids iCloud for Windows reliability issues).");
  document.getElementById("svOsHint").textContent = osTxt;

  const games = ov.games || [];
  const pend = Number(ov.pending_review_count || 0);
  const snaps = Number(ov.total_snapshots || 0);
  const sumPill = document.getElementById("svSummaryPill");
  sumPill.className = pend > 0 ? "pill warn" : "pill ok";
  sumPill.textContent = isZh
    ? `${games.length} 款游戏 · ${snaps} 份快照${pend > 0 ? ` · ${pend} 个手机档待确认` : ""}`
    : `${games.length} Games · ${snaps} Snapshots${pend > 0 ? ` · ${pend} Pending Review` : ""}`;
  document.getElementById("svVaultRootHint").textContent = isZh
    ? `保险箱位置: ${ov.vault_root || ""}`
    : `Vault Location: ${ov.vault_root || ""}`;

  renderSaveGames(games);
}

function renderSaveGames(games) {
  const list = document.getElementById("svGamesList");
  list.innerHTML = "";
  const isZh = CUR_LANG === "zh";
  if (!games.length) {
    const empty = document.createElement("div");
    empty.className = "muted";
    empty.style.padding = "14px 4px";
    empty.textContent = isZh
      ? "暂未自动发现已知游戏存档目录。你可以点击右上角「+ 添加自定义游戏存档目录」把任意游戏纳入保险箱保护。"
      : "No known PC game save folders found automatically yet. Click '+ Add Custom Save Folder' above to protect any game.";
    list.appendChild(empty);
    return;
  }

  for (const g of games) {
    const gid = g.game_id;
    const card = document.createElement("div");
    card.className = `save-card${g.staged_mobile ? " has-staged" : ""}`;

    const masterBadge = g.has_locked_master
      ? `<span class="pill badge-lock">${isZh ? "🔒 原始主档已锁定" : "🔒 Master Locked"}</span>`
      : `<span class="pill">${isZh ? "尚未留首份快照" : "No Snapshot Yet"}</span>`;
    const snapCount = Number(g.snapshot_count || 0);
    const storeTag = `<span class="badge b-store">${escHtml(String(g.store || "pc").toUpperCase())}</span>`;
    const rcInfo = (g.remotecache && g.remotecache.has_remotecache)
      ? `<span class="badge b-ok">${isZh ? "Steam 云缓存已识别" : "Steam Cloud VDF"}</span>`
      : "";

    let stagedHtml = "";
    if (g.staged_mobile) {
      const st = g.staged_mobile;
      const rep = st.report || {};
      const sev = rep.severity || "warn";
      const sevCls = sev === "block" ? "sev-block" : (sev === "ok" ? "sev-ok" : "");
      const sevLabel = sev === "ok"
        ? (isZh ? "🟢 6 项安全体检全部通过" : "🟢 All 6 Health Checks Passed")
        : (sev === "block"
          ? (isZh ? "🔴 拦截告警：检测到疑似异常存档" : "🔴 Blocked: Possible Corrupt/Crash Save")
          : (isZh ? "🟡 注意：请核对差异与冲突后再决定" : "🟡 Review Required: Divergence or Size Warning"));
      const issues = []
        .concat(rep.blocks || [])
        .concat(rep.conflicts || [])
        .concat(rep.warnings || []);
      const issueHtml = issues.length
        ? `<div class="muted" style="color:#ffd8a6;margin-top:6px;">${issues.map(escHtml).join("<br/>")}</div>`
        : "";
      const safeId = escHtml(gid);
      stagedHtml = `
        <div class="staged-banner ${sevCls}">
          <div style="display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:8px;">
            <strong>${sevLabel}</strong>
            <span class="muted">${isZh ? "来源设备" : "Source"}: ${escHtml(st.source_device || "Mobile")} · ${formatEpoch(st.received_at)}</span>
          </div>
          <div class="muted" style="margin-top:6px;">
            ${isZh ? "手机端待应用" : "Incoming"}: ${rep.incoming_files || 0} ${isZh ? "文件" : "files"} (${escHtml(rep.incoming_size_human || "0 B")})
            &nbsp;|&nbsp;
            ${isZh ? "当前 PC 主档" : "Current PC"}: ${rep.pc_files || 0} ${isZh ? "文件" : "files"} (${escHtml(rep.pc_size_human || "0 B")})
          </div>
          ${issueHtml}
          <div class="inline-row" style="margin-top:10px;">
            <button class="btn sm ${sev === "block" ? "danger-btn" : ""}" onclick="applyStagedSave('${safeId}', ${sev !== "ok"})">
              ${isZh ? "先备份当前 PC，再应用此进度" : "Backup PC First & Apply"}
            </button>
            <button class="btn sec sm" onclick="discardStagedSave('${safeId}')">
              ${isZh ? "忽略并丢弃此手机档" : "Discard Staged Save"}
            </button>
          </div>
        </div>
      `;
    }

    const safeId = escHtml(gid);
    const drawerOpen = OPEN_TM_DRAWERS.has(gid);
    card.innerHTML = `
      <div class="save-card-top">
        <div>
          <div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap;">
            <span class="gtitle" style="font-size:15px;">${escHtml(g.name || gid)}</span>
            ${storeTag}
            ${rcInfo}
            ${masterBadge}
          </div>
          <div class="save-path">${escHtml(g.pc_save_dir || (isZh ? "未设置 PC 路径" : "PC path unset"))}</div>
          <div class="muted" style="margin-top:4px;">
            PC: ${g.file_count || 0} ${isZh ? "个文件" : "files"} · ${escHtml(g.size_human || "0 B")}
            &nbsp;·&nbsp;
            iOS: <code>${escHtml(g.ios_rel_path || "")}</code>
            ${g.last_sync_at ? ` &nbsp;·&nbsp; ${isZh ? "上次同步" : "Last Sync"}: ${formatEpoch(g.last_sync_at)}` : ""}
          </div>
        </div>
        <div class="inline-row">
          <button class="btn sm" onclick="backupGameNow('${safeId}')">${isZh ? "立即备份" : "Backup Now"}</button>
          <button class="btn sec sm" onclick="pushGameSave('${safeId}')">${isZh ? "发给手机 / 云端" : "Push to Mobile"}</button>
          <button class="btn sec sm" onclick="pullGameSave('${safeId}')">${isZh ? "从手机 / 云端拉取" : "Pull for Review"}</button>
          <button class="btn warn-btn sm" onclick="toggleTmDrawer('${safeId}')">${isZh ? `时光机回滚 (${snapCount})` : `Time Machine (${snapCount})`}</button>
        </div>
      </div>
      ${stagedHtml}
      <div id="tm-drawer-${safeId}" class="tm-drawer" style="display:${drawerOpen ? "block" : "none"};">
        <div class="muted">${isZh ? "回滚前会自动把当前 PC 存档也拍一份快照存好，随时可以反悔。" : "Rollback automatically snapshots your current PC saves first so every restore is undoable."}</div>
        <div id="tm-list-${safeId}" class="tm-list"><div class="muted">${isZh ? "加载快照中..." : "Loading snapshots..."}</div></div>
      </div>
    `;
    list.appendChild(card);
    if (drawerOpen) {
      loadGameSnapshots(gid);
    }
  }
}

async function selectSaveChannel(channel) {
  await apiPost("/local/saves/config", { channel });
  await loadSaveVault(false);
}

async function selectSafetyMode(safety_mode) {
  await apiPost("/local/saves/config", { safety_mode });
  await loadSaveVault(false);
  const zhMsg = safety_mode === "pc_readonly"
    ? "已切换为「PC 只读保险模式」，不会主动写入电脑游戏目录。"
    : (safety_mode === "auto_apply"
      ? "已切换为「智能自动双向」，仍会在碰撞/闪退/空档时强制拦截。"
      : "已切换为「PC 写保护 · 回写前需确认（推荐）」。");
  if (CUR_LANG === "zh") showSvToast(zhMsg, false);
}

async function saveVaultChannelConfig() {
  const payload = {
    icloud_dir: document.getElementById("svIcloudDir").value.trim(),
    webdav: {
      url: document.getElementById("svWdUrl").value.trim(),
      remote_path: document.getElementById("svWdPath").value.trim() || "/MachBox_Saves",
      username: document.getElementById("svWdUser").value.trim(),
      password: document.getElementById("svWdPass").value,
    },
  };
  const r = await apiPost("/local/saves/config", payload);
  showSvToast(r.ok ? (CUR_LANG === "zh" ? "同步通道配置已保存 ✓" : "Sync channel saved ✓") : (r.error || "Save failed"), !r.ok);
  await loadSaveVault(false);
}

async function testWebdavConn() {
  const msg = document.getElementById("svWdTestResult");
  msg.textContent = CUR_LANG === "zh" ? "正在连接测试..." : "Testing WebDAV...";
  const r = await apiPost("/local/saves/webdav-test", {
    url: document.getElementById("svWdUrl").value.trim(),
    remote_path: document.getElementById("svWdPath").value.trim() || "/MachBox_Saves",
    username: document.getElementById("svWdUser").value.trim(),
    password: document.getElementById("svWdPass").value,
  });
  msg.style.color = r.ok ? "#3cd483" : "#ff6266";
  msg.textContent = r.ok ? (CUR_LANG === "zh" ? "读写连接成功 ✓" : "Read/Write Verified ✓") : `✗ ${r.error || "Failed"}`;
}

async function backupGameNow(game_id) {
  const r = await apiPost("/local/saves/backup", { game_id, reason: "manual_backup" });
  if (r.ok) {
    OPEN_TM_DRAWERS.add(game_id);
    showSvToast(CUR_LANG === "zh" ? `已创建时光机备份快照 ✓ (${r.snapshot.file_count} 个文件)` : `Snapshot created ✓ (${r.snapshot.file_count} files)`, false);
    await loadSaveVault(false);
  } else {
    showSvToast(r.error || "Backup failed", true);
  }
}

async function pushGameSave(game_id) {
  const ch = (LAST_SAVE_OVERVIEW && LAST_SAVE_OVERVIEW.config && LAST_SAVE_OVERVIEW.config.channel) || "lan";
  const ipad = ipadAddr();
  if (ch === "lan" && !ipad) {
    return showSvToast(CUR_LANG === "zh" ? "使用局域网同步请先在顶部输入 iPhone/iPad 的局域网地址。" : "Enter iPhone/iPad LAN IP at top first for LAN sync.", true);
  }
  const r = await apiPost("/local/saves/sync-push", { game_id, ipad, channel: ch });
  showSvToast(r.ok ? (CUR_LANG === "zh" ? `已安全推送 ${r.pushed_files || r.copied_files || 0} 个存档文件 ✓` : `Pushed ${r.pushed_files || r.copied_files || 0} save files ✓`) : (r.error || "Push failed"), !r.ok);
  await loadSaveVault(false);
}

async function pullGameSave(game_id) {
  const ch = (LAST_SAVE_OVERVIEW && LAST_SAVE_OVERVIEW.config && LAST_SAVE_OVERVIEW.config.channel) || "lan";
  const ipad = ipadAddr();
  if (ch === "lan" && !ipad) {
    return showSvToast(CUR_LANG === "zh" ? "使用局域网同步请先在顶部输入 iPhone/iPad 的局域网地址。" : "Enter iPhone/iPad LAN IP at top first for LAN sync.", true);
  }
  const r = await apiPost("/local/saves/sync-pull", { game_id, ipad, channel: ch });
  if (!r.ok) {
    showSvToast(r.error || "Pull failed", true);
  } else if (r.auto_applied) {
    OPEN_TM_DRAWERS.add(game_id);
    showSvToast(CUR_LANG === "zh" ? "已自动备份旧 PC 档并应用最新手机进度 ✓" : "Backed up PC and auto-applied mobile progress ✓", false);
  } else {
    showSvToast(CUR_LANG === "zh" ? "已拉取到安全暂存区并完成 6 项体检，请在下方卡片确认是否写入 PC。" : "Staged for review with 6-layer health check. Review below before writing to PC.", false);
  }
  await loadSaveVault(false);
}

async function applyStagedSave(game_id, needsConfirm) {
  const isZh = CUR_LANG === "zh";
  if (needsConfirm) {
    const ok = confirm(isZh
      ? "安全检查发现冲突或体积异常。系统仍会先完整备份当前 PC 主档后再写入，确定继续应用吗？"
      : "Safety check flagged a warning or conflict. MachBox will still snapshot your current PC saves first. Apply anyway?");
    if (!ok) return;
  }
  const r = await apiPost("/local/saves/apply-staged", { game_id, force: !!needsConfirm });
  if (r.ok) {
    OPEN_TM_DRAWERS.add(game_id);
    showSvToast(isZh ? `已先备份 PC 并应用 ${r.copied_files} 个文件 ✓（不想要可随时在时光机一键回滚）` : `Backed up PC & applied ${r.copied_files} files ✓`, false);
    await loadSaveVault(false);
  } else {
    showSvToast(r.error || "Apply failed", true);
  }
}

async function discardStagedSave(game_id) {
  await apiPost("/local/saves/discard-staged", { game_id });
  showSvToast(CUR_LANG === "zh" ? "已丢弃待审核的手机档，PC 原档未受任何影响。" : "Discarded staged mobile save; PC saves untouched.", false);
  await loadSaveVault(false);
}

async function toggleTmDrawer(game_id) {
  if (OPEN_TM_DRAWERS.has(game_id)) {
    OPEN_TM_DRAWERS.delete(game_id);
  } else {
    OPEN_TM_DRAWERS.add(game_id);
  }
  const drawer = document.getElementById(`tm-drawer-${game_id}`);
  if (drawer) {
    drawer.style.display = OPEN_TM_DRAWERS.has(game_id) ? "block" : "none";
    if (OPEN_TM_DRAWERS.has(game_id)) await loadGameSnapshots(game_id);
  }
}

async function loadGameSnapshots(game_id) {
  const box = document.getElementById(`tm-list-${game_id}`);
  if (!box) return;
  const isZh = CUR_LANG === "zh";
  const r = await apiGet(`/local/saves/snapshots?game_id=${encodeURIComponent(game_id)}`);
  const snaps = (r && r.snapshots) || [];
  if (!snaps.length) {
    box.innerHTML = `<div class="muted">${isZh ? "暂无历史快照，点击右上角「立即备份」即可保留首份永久锁定的原始 PC 主档。" : "No snapshots yet. Click Backup Now to lock your first PC master snapshot."}</div>`;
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
        <div class="muted" style="margin-top:4px;">
          ${s.file_count || 0} ${isZh ? "个文件" : "files"} · ${escHtml(s.size_human || "0 B")}
          · ${isZh ? "设备" : "Device"}: ${escHtml(s.source_device || "PC")}
          ${s.note ? ` · ${escHtml(s.note)}` : ""}
        </div>
      </div>
      <div class="inline-row">
        <button class="btn sec sm" onclick="toggleSnapshotLock('${escHtml(game_id)}', '${escHtml(s.snapshot_id)}', ${!s.locked})">
          ${s.locked ? (isZh ? "已锁定" : "Locked") : (isZh ? "锁定" : "Lock")}
        </button>
        <button class="btn warn-btn sm" onclick="rollbackGameSnapshot('${escHtml(game_id)}', '${escHtml(s.snapshot_id)}', '${escHtml(formatEpoch(s.created_at))}')">
          ${isZh ? "一键回滚" : "1-Click Rollback"}
        </button>
      </div>
    `;
    box.appendChild(row);
  }
}

async function toggleSnapshotLock(game_id, snapshot_id, locked) {
  const r = await apiPost("/local/saves/snapshot-lock", { game_id, snapshot_id, locked });
  if (r.ok) {
    await loadSaveVault(false);
  } else {
    showSvToast(r.error || "Lock update failed", true);
  }
}

async function rollbackGameSnapshot(game_id, snapshot_id, timeStr) {
  const isZh = CUR_LANG === "zh";
  const ok = confirm(isZh
    ? `确认将 PC 存档一键回滚到「${timeStr}」？\n\n放心：回滚前会自动为您当前的 PC 存档也保留一份快照，不会丢失当前进度。`
    : `Roll back PC saves to ${timeStr}?\n\nMachBox will automatically snapshot your current PC saves first so you can undo anytime.`);
  if (!ok) return;
  const r = await apiPost("/local/saves/rollback", { game_id, snapshot_id });
  if (r.ok) {
    OPEN_TM_DRAWERS.add(game_id);
    showSvToast(isZh ? `已一键回滚 ${r.restored_files} 个文件 ✓（已自动保留回滚前现场快照）` : `Rolled back ${r.restored_files} files ✓ (pre-rollback snapshot saved)`, false);
    await loadSaveVault(false);
  } else {
    showSvToast(r.error || "Rollback failed", true);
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
  if (!name || !pc_save_dir) {
    return showSvToast(CUR_LANG === "zh" ? "请填写游戏名称和 PC 存档文件夹路径。" : "Enter game name and PC save folder path.", true);
  }
  const r = await apiPost("/local/saves/register", { name, pc_save_dir, ios_rel_path, store: "custom" });
  if (r.ok) {
    document.getElementById("svCfName").value = "";
    document.getElementById("svCfPcDir").value = "";
    document.getElementById("svCfIosRel").value = "";
    document.getElementById("svCustomForm").style.display = "none";
    showSvToast(CUR_LANG === "zh" ? `已添加「${name}」到存档保险箱 ✓` : `Added ${name} to Save Vault ✓`, false);
    await loadSaveVault(false);
  } else {
    showSvToast(r.error || "Register failed", true);
  }
}

(async () => {
  applyLang();
  const savedIp = localStorage.getItem("mc_desk_ipad");
  if (savedIp) document.getElementById("ipadUrl").value = savedIp;
  await initBackendBase();
  await refreshAll();
})();
