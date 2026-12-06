let API_BASE = "";
let CUR_LANG = localStorage.getItem("mc_desk_lang") || ((navigator.language || "en").toLowerCase().startsWith("zh") ? "zh" : "en");
let LAST_ENV = null;
let LAST_UPDATE_RES = null;

const I18N = {
  zh: {
    app_title: "MatchBox Desktop",
    app_sub: "零 Xcode 打包 · Win/Mac 拉取 Steam/Epic ARM64 · 7 天免费账号自动续签",
    btn_connect: "连接设备",
    tab_onboard: "1. 免费账号引导",
    tab_games: "2. Steam/Epic 导入与拉取",
    tab_resign: "3. 7 天自动续签",
    tab_remote: "4. 远程控制中心",
    tab_updates: "5. 更新与通道",
    ob_title: "免费 Apple ID 新手 3 步向导（7 天开发签名）",
    ob_desc: "所有导入的游戏都运行在同一个 MatchBox 容器内，仅占用免费账号的 1 个安装名额与 1 个 App ID。",
    ob_s1_title: "步骤 1 · 插入数据线 & 开启「开发者模式」",
    ob_s1_desc: "首次用数据线连接 iPhone / iPad 后，iOS 才会在「设置 → 隐私与安全性 → 开发者模式」显示开关；打开并按提示重启一次即可。",
    ob_s2_title: "步骤 2 · 信任开发者证书（仿 S2Arm 视觉引导）",
    ob_s2_desc: "通过 Sideloadly / SideStore / Xcode 安装好 MatchBox 后，打开前请按下方路径点选信任：",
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
    compat_only: "仅显示 Apple Silicon arm64 兼容游戏",
    btn_scan: "扫描本机游戏库",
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
    app_title: "MatchBox Desktop",
    app_sub: "Zero-Xcode Packager · Steam/Epic ARM64 Fetcher · 7-Day Auto-Resign",
    btn_connect: "Connect",
    tab_onboard: "1. Free Account Setup",
    tab_games: "2. Steam / Epic & ARM64 Fetch",
    tab_resign: "3. 7-Day Auto-Resign",
    tab_remote: "4. Remote Control Center",
    tab_updates: "5. Updates & Channels",
    ob_title: "Free Apple Account Interactive Setup Guide (7-Day Developer Profile)",
    ob_desc: "All imported games live inside the single MatchBox app, consuming only 1 App slot and 1 App ID on a free 7-day Apple ID.",
    ob_s1_title: "Step 1 · USB Connection & iOS Developer Mode",
    ob_s1_desc: "Connect your iPad/iPhone with USB so iOS reveals Settings → Privacy & Security → Developer Mode. Turn Developer Mode ON and reboot if prompted.",
    ob_s2_title: "Step 2 · Trust Developer App (VPN & Device Management Visual Guide)",
    ob_s2_desc: "After installing MatchBox via Sideloadly, SideStore, or Xcode, trust your developer certificate on the iOS device before opening:",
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
    compat_only: "Show Apple Silicon arm64 compatible only",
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
    rs_desc: "Runs quietly in the system tray and renews your MatchBox signature + syncs .p12 before the 7-day free certificate expires.",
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
}

function switchTab(name) {
  document.querySelectorAll(".tab-btn").forEach(b => b.classList.toggle("active", b.getAttribute("data-tab") === name));
  document.querySelectorAll(".tab-panel").forEach(p => p.classList.toggle("active", p.id === `tab-${name}`));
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
    setPill("updatePill", "", `v${env.app_version || "0.2.1"} · ${(uc.channel || "stable")}`);
    await checkOnboarding();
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

async function scanLocalStores() {
  const grid = document.getElementById("gamesGrid");
  grid.innerHTML = "";
  const st = document.getElementById("storeFilter").value;
  const ex = document.getElementById("extraDir").value.trim();
  const co = document.getElementById("compatOnly").checked;
  const r = await apiPost("/local/scan-stores", { store: st, extra_dir: ex, compatible_only: co });
  const games = r.games || [];
  document.getElementById("scanSummary").textContent = `${CUR_LANG === "zh" ? "扫描到" : "Found"}: ${games.length}`;
  for (const g of games) {
    const div = document.createElement("div");
    div.className = "gcard";
    const cov = g.cover_path ? `<img class="gcov" src="${API_BASE}/local/cover?path=${encodeURIComponent(g.cover_path)}" />` : `<div class="gcov">🎮</div>`;
    div.innerHTML = `<div class="ghead">${cov}<div><div class="gtitle">${g.name}</div><div><span class="badge b-store">${g.store.toUpperCase()}</span><span class="badge ${g.compatible ? "b-ok" : "b-warn"}">${(g.archs || []).join(",") || g.compatibility}</span></div><div class="muted">${g.size_human || ""}</div></div></div>`;
    const row = document.createElement("div");
    row.className = "inline-row";
    const b1 = document.createElement("button");
    b1.className = "btn sm";
    b1.textContent = CUR_LANG === "zh" ? "一键导入" : "1-Click Import";
    b1.disabled = !g.compatible;
    b1.onclick = () => startImportLocal(g, false);
    const b2 = document.createElement("button");
    b2.className = "btn sec sm";
    b2.textContent = "ZIP";
    b2.disabled = !g.compatible;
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
  const r = await apiPost("/local/import-store", { ipad, app_path: g.app_path, cover_path: g.cover_path || "", pack_only: packOnly });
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
  if (p.endsWith(".app")) {
    const r = await apiPost("/local/import-store", { ipad, app_path: p, pack_only: false });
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
  const url = (LAST_UPDATE_RES && LAST_UPDATE_RES.release_url) || "https://github.com/fwordnvidia/macos-game-to-ios/releases";
  openExternal(url);
}

(async () => {
  applyLang();
  const savedIp = localStorage.getItem("mc_desk_ipad");
  if (savedIp) document.getElementById("ipadUrl").value = savedIp;
  await initBackendBase();
  await refreshAll();
})();
