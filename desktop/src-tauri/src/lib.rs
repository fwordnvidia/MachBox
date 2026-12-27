use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{json, Value};
use tauri::menu::{Menu, MenuItem};
use tauri::tray::TrayIconBuilder;
use tauri::{AppHandle, Emitter, Manager, RunEvent, State, WindowEvent};

mod device;
mod engine_inspector;
mod engine_repack;
mod jobs;
mod pack_game;
mod paths;
mod resign;
mod save_vault;
mod store_fetcher;
mod updater;

use engine_inspector::CompatIndex;
use jobs::JobManager;
use pack_game::PackOptions;
use paths::{machbox_downloads_dir, ResourceLocator};

#[derive(Clone)]
pub struct DesktopState {
    pub locator: ResourceLocator,
    pub compat_index: Arc<CompatIndex>,
    pub jobs: JobManager,
    pub last_ipad_addr: Arc<Mutex<String>>,
}

fn remember_ipad_addr(state: &DesktopState, addr: &str) -> String {
    let norm = device::normalize_device_url(addr);
    if !norm.is_empty() {
        if let Ok(mut g) = state.last_ipad_addr.lock() {
            *g = norm.clone();
        }
    }
    norm
}

fn sanitize_slug(raw: &str) -> String {
    let s: String = raw
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() {
                c.to_ascii_lowercase()
            } else {
                '_'
            }
        })
        .collect();
    let trimmed = s.trim_matches('_').to_string();
    if trimmed.is_empty() {
        "machbox_game".to_string()
    } else {
        trimmed
    }
}

fn spawn_open_url(url: &str) -> Result<(), String> {
    let trimmed = url.trim();
    if !(trimmed.starts_with("https://") || trimmed.starts_with("http://")) {
        return Err("仅支持打开 http:// 或 https:// 链接".to_string());
    }
    #[cfg(target_os = "macos")]
    {
        Command::new("open")
            .arg(trimmed)
            .spawn()
            .map_err(|e| format!("无法打开浏览器: {e}"))?;
    }
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        Command::new("cmd")
            .args(["/C", "start", "", trimmed])
            .creation_flags(0x08000000)
            .spawn()
            .map_err(|e| format!("无法打开浏览器: {e}"))?;
    }
    #[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
    {
        Command::new("xdg-open")
            .arg(trimmed)
            .spawn()
            .map_err(|e| format!("无法打开浏览器: {e}"))?;
    }
    Ok(())
}

#[tauri::command(rename_all = "snake_case")]
async fn open_external_url(url: String) -> Result<Value, String> {
    spawn_open_url(&url)?;
    Ok(json!({ "ok": true }))
}

#[tauri::command(rename_all = "snake_case")]
async fn open_path_in_explorer(path: String) -> Result<Value, String> {
    let p = PathBuf::from(path.trim());
    if !p.exists() {
        return Err(format!("路径不存在: {}", p.display()));
    }
    #[cfg(target_os = "macos")]
    {
        let mut cmd = Command::new("open");
        if p.is_file() {
            cmd.arg("-R").arg(&p);
        } else {
            cmd.arg(&p);
        }
        cmd.spawn().map_err(|e| e.to_string())?;
    }
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        let mut cmd = Command::new("explorer.exe");
        if p.is_file() {
            cmd.arg(format!("/select,{}", p.display()));
        } else {
            cmd.arg(&p);
        }
        cmd.creation_flags(0x08000000)
            .spawn()
            .map_err(|e| e.to_string())?;
    }
    #[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
    {
        let dir = if p.is_file() {
            p.parent().unwrap_or(&p).to_path_buf()
        } else {
            p
        };
        Command::new("xdg-open")
            .arg(dir)
            .spawn()
            .map_err(|e| e.to_string())?;
    }
    Ok(json!({ "ok": true }))
}

#[tauri::command(rename_all = "snake_case")]
async fn get_env(state: State<'_, DesktopState>, ipad_addr: Option<String>) -> Result<Value, String> {
    let st = state.inner().clone();
    let raw_addr = ipad_addr.unwrap_or_default();
    tauri::async_runtime::spawn_blocking(move || {
        let cur_ver = st.locator.read_version();
        let addr = remember_ipad_addr(&st, &raw_addr);
        let usb_devices = device::discover_usb_devices();
        let lan_status = if addr.is_empty() {
            Value::Null
        } else {
            device::probe_device_status(&addr, 1500).unwrap_or(Value::Null)
        };
        let lan_ok = lan_status.is_object();
        let mut rcfg = resign::load_resign_config();
        if rcfg.ipa_path.is_empty() {
            rcfg.ipa_path = resign::auto_detect_local_ipa(rcfg.iphone_mode);
        }
        let prof = resign::inspect_mobileprovision(&rcfg.profile_path, None);
        let eval = resign::evaluate_resign_due(&rcfg, &prof, !usb_devices.is_empty(), lan_ok, None);
        let ucfg = updater::load_update_config(&cur_ver);
        let sideloadly_found = resign::find_sideloadly().is_some();
        let now_iso = chrono::Utc::now().to_rfc3339();

        Ok(json!({
            "ok": true,
            "os": std::env::consts::OS,
            "arch": std::env::consts::ARCH,
            "version": cur_ver,
            "now_iso": now_iso,
            "fetch_tools": store_fetcher::detect_fetch_tools(),
            "usb_devices": usb_devices,
            "device_status": lan_status,
            "device_url": addr,
            "sideloadly_installed": sideloadly_found,
            "resign_config": rcfg,
            "resign_profile": prof,
            "resign_eval": eval,
            "update_config": ucfg,
        }))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn discover_devices(
    state: State<'_, DesktopState>,
    saved_addr: Option<String>,
) -> Result<Value, String> {
    let st = state.inner().clone();
    let saved = saved_addr.unwrap_or_default();
    tauri::async_runtime::spawn_blocking(move || {
        let remembered = remember_ipad_addr(&st, &saved);
        let usb = device::discover_usb_devices();
        let lan = device::discover_lan_devices(if remembered.is_empty() {
            None
        } else {
            Some(remembered.as_str())
        });
        if let Some(first) = lan.first() {
            remember_ipad_addr(&st, &first.url);
        }
        Ok(json!({
            "ok": true,
            "usb_devices": usb,
            "lan_devices": lan,
        }))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn onboarding_check(
    state: State<'_, DesktopState>,
    ipad_addr: Option<String>,
    profile_path: Option<String>,
) -> Result<Value, String> {
    let st = state.inner().clone();
    let raw_addr = ipad_addr.unwrap_or_default();
    let prof_arg = profile_path.unwrap_or_default();
    tauri::async_runtime::spawn_blocking(move || {
        let addr = remember_ipad_addr(&st, &raw_addr);
        let usb_devices = device::discover_usb_devices();
        let dev_st = if addr.is_empty() {
            Err("未填写设备局域网地址".to_string())
        } else {
            device::probe_device_status(&addr, 1800)
        };
        let rcfg = resign::load_resign_config();
        let p_to_check = if !prof_arg.trim().is_empty() {
            prof_arg.trim().to_string()
        } else {
            rcfg.profile_path.clone()
        };
        let prof = resign::inspect_mobileprovision(&p_to_check, None);
        let sideloadly_path = resign::find_sideloadly()
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default();

        Ok(json!({
            "ok": true,
            "usb_connected": !usb_devices.is_empty(),
            "usb_devices": usb_devices,
            "device_reachable": dev_st.is_ok(),
            "device_status": dev_st.ok(),
            "sideloadly_installed": !sideloadly_path.is_empty(),
            "sideloadly_path": sideloadly_path,
            "profile": prof,
        }))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn get_device_status(
    state: State<'_, DesktopState>,
    ipad_addr: String,
) -> Result<Value, String> {
    let st = state.inner().clone();
    tauri::async_runtime::spawn_blocking(move || {
        let norm = remember_ipad_addr(&st, &ipad_addr);
        if norm.is_empty() {
            return Err("请输入或扫描选择 iPhone / iPad 设备地址".to_string());
        }
        let dev = device::probe_device_status(&norm, 2200)?;
        Ok(json!({
            "ok": true,
            "device_url": norm,
            "status": dev,
        }))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn apply_remote_config(
    state: State<'_, DesktopState>,
    ipad_addr: String,
    body: Value,
) -> Result<Value, String> {
    let st = state.inner().clone();
    tauri::async_runtime::spawn_blocking(move || {
        let norm = remember_ipad_addr(&st, &ipad_addr);
        device::set_device_config(&norm, &body)
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn push_p12(
    state: State<'_, DesktopState>,
    ipad_addr: String,
    p12_path: String,
    password: Option<String>,
) -> Result<Value, String> {
    let st = state.inner().clone();
    let pw = password.unwrap_or_default();
    tauri::async_runtime::spawn_blocking(move || {
        let norm = remember_ipad_addr(&st, &ipad_addr);
        let p = Path::new(p12_path.trim());
        if !p.is_file() {
            return Err(format!("找不到 .p12 证书文件: {}", p.display()));
        }
        device::push_p12(&norm, p, &pw)
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn scan_stores(
    state: State<'_, DesktopState>,
    store: Option<String>,
    extra_dir: Option<String>,
) -> Result<Value, String> {
    let st = state.inner().clone();
    let store_f = store.unwrap_or_else(|| "all".to_string());
    let extra = extra_dir.unwrap_or_default();
    tauri::async_runtime::spawn_blocking(move || {
        let games = engine_inspector::discover_all_games(&store_f, &extra, &st.compat_index);
        Ok(json!({
            "ok": true,
            "count": games.len(),
            "games": games,
        }))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn read_cover_image(path: String) -> Result<String, String> {
    tauri::async_runtime::spawn_blocking(move || engine_inspector::read_local_image_data_url(&path))
        .await
        .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn check_macos_support(store: Option<String>, app_id: String) -> Result<Value, String> {
    let st_name = store.unwrap_or_else(|| "steam".to_string());
    tauri::async_runtime::spawn_blocking(move || {
        if st_name.eq_ignore_ascii_case("epic") {
            return Ok(json!({
                "ok": true,
                "store": "epic",
                "app_id": app_id,
                "name": app_id,
                "mac_supported": false,
                "windows_supported": true,
                "linux_supported": false,
                "header_image": "",
                "short_description": "Epic 平台请优先使用本机已下载目录的扫描与转换功能。",
                "hardware_profile": Value::Null,
            }));
        }
        let res = store_fetcher::check_steam_macos_support(&app_id);
        serde_json::to_value(res).map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn ensure_fetch_tool(app: AppHandle, state: State<'_, DesktopState>) -> Result<Value, String> {
    let jobs = state.jobs.clone();
    let job_id = jobs.create("tool_setup", "正在检查 / 自动获取 DepotDownloader...", Some(&app));
    let jid_bg = job_id.clone();
    std::thread::spawn(move || {
        match store_fetcher::ensure_depotdownloader(&|st, msg, prog| {
            jobs.update(&jid_bg, st, msg, prog, Some(&app));
        }) {
            Ok(exe) => jobs.finish(
                &jid_bg,
                json!({ "ok": true, "path": exe.to_string_lossy() }),
                Some(&app),
            ),
            Err(e) => jobs.fail(&jid_bg, &e, Some(&app)),
        }
    });
    Ok(json!({ "ok": true, "job_id": job_id }))
}

#[tauri::command(rename_all = "snake_case")]
async fn start_fetch_game(
    app: AppHandle,
    state: State<'_, DesktopState>,
    app_id: String,
    auth_mode: Option<String>,
    username: Option<String>,
    ipad_addr: Option<String>,
    repack_after: Option<bool>,
    repack_only: Option<bool>,
) -> Result<Value, String> {
    let st = state.inner().clone();
    let aid = app_id.trim().to_string();
    if aid.is_empty() || !aid.chars().all(|c| c.is_ascii_digit()) {
        return Err("请输入纯数字的 Steam AppID（例如 1091500、2379780）".to_string());
    }
    let mode = auth_mode.unwrap_or_else(|| "qr".to_string());
    let user = username.unwrap_or_default();
    let addr = remember_ipad_addr(&st, &ipad_addr.unwrap_or_default());
    let do_repack = repack_after.unwrap_or(true);
    let only_zip = repack_only.unwrap_or(false);
    if do_repack && !only_zip && addr.is_empty() {
        return Err("请先在顶部连接手机/iPad（或改选「仅拉取并打包 ZIP」）".to_string());
    }

    let job_id = st
        .jobs
        .create("steam_fetch", &format!("准备拉取 Steam App {aid} macOS ARM64 版..."), Some(&app));
    let jid_bg = job_id.clone();
    std::thread::spawn(move || {
        let info = store_fetcher::check_steam_macos_support(&aid);
        if info.ok && !info.mac_supported {
            st.jobs.fail(
                &jid_bg,
                &format!("Steam 上的《{}》目前未提供官方 macOS 版本，无法从 Steam 拉取 ARM64 游戏包。", info.name),
                Some(&app),
            );
            return;
        }
        let hp_val = serde_json::to_value(&info.hardware_profile).ok();
        let (app_path, gname, archs) = match store_fetcher::fetch_steam_macos_arm64(
            &aid,
            &mode,
            &user,
            &st.jobs,
            &jid_bg,
            Some(&app),
        ) {
            Ok(v) => v,
            Err(e) => {
                st.jobs.fail(&jid_bg, &e, Some(&app));
                return;
            }
        };

        if !do_repack {
            st.jobs.finish(
                &jid_bg,
                json!({
                    "ok": true,
                    "app_path": app_path.to_string_lossy(),
                    "name": gname,
                    "archs": archs,
                }),
                Some(&app),
            );
            return;
        }

        let slug = sanitize_slug(&gname);
        let packed_root = machbox_downloads_dir().join("packed");
        let _ = std::fs::create_dir_all(&packed_root);
        let out_dir = packed_root.join(&slug);
        let zip_out = packed_root.join(format!("{slug}.zip"));

        let opts = PackOptions {
            input_path: app_path.clone(),
            out_game_dir: out_dir,
            zip_out: Some(zip_out.clone()),
            artwork: None,
            steam_app_id: aid.clone(),
            repack_engine: String::new(),
            allow_network: false,
            cold_boot: false,
            bounded_reservations: false,
            hardware_profile: hp_val,
        };

        let jobs_cb = st.jobs.clone();
        let jid_cb = jid_bg.clone();
        let app_cb = app.clone();
        let pack_res = match pack_game::pack_game(&opts, &st.locator, &st.compat_index, &|stage, msg, p| {
            let scaled = 0.65 + p * 0.20;
            jobs_cb.update(&jid_cb, stage, msg, scaled, Some(&app_cb));
        }) {
            Ok(r) => r,
            Err(e) => {
                st.jobs.fail(&jid_bg, &e, Some(&app));
                return;
            }
        };

        if !only_zip && !addr.is_empty() {
            let jobs_push = st.jobs.clone();
            let jid_push = jid_bg.clone();
            let app_push = app.clone();
            if let Err(e) = device::push_game_zip(&addr, &zip_out, move |stage, msg, prog| {
                jobs_push.update(&jid_push, stage, msg, prog, Some(&app_push));
            }) {
                st.jobs.fail(&jid_bg, &e, Some(&app));
                return;
            }
        }

        st.jobs.finish(
            &jid_bg,
            json!({
                "ok": true,
                "name": gname,
                "archs": archs,
                "zip_path": pack_res.zip_path,
                "out_dir": pack_res.out_dir,
                "shims_count": pack_res.shims_count,
                "pushed": !only_zip && !addr.is_empty(),
            }),
            Some(&app),
        );
    });

    Ok(json!({ "ok": true, "job_id": job_id }))
}

#[tauri::command(rename_all = "snake_case")]
async fn import_local_game(
    app: AppHandle,
    state: State<'_, DesktopState>,
    target_path: String,
    steam_app_id: Option<String>,
    name: Option<String>,
    repack_engine: Option<String>,
    ipad_addr: Option<String>,
    zip_only: Option<bool>,
    allow_network: Option<bool>,
    cold_boot: Option<bool>,
    bounded_reservations: Option<bool>,
) -> Result<Value, String> {
    let st = state.inner().clone();
    let trimmed = target_path.trim().trim_matches('"').to_string();
    let src = PathBuf::from(&trimmed);
    if !src.exists() {
        return Err(format!("找不到路径: {}", src.display()));
    }
    let only_zip = zip_only.unwrap_or(false);
    let addr = remember_ipad_addr(&st, &ipad_addr.unwrap_or_default());
    if !only_zip && addr.is_empty() {
        return Err("请先在顶部连接 iPhone / iPad（或改点 ZIP 仅本地打包）".to_string());
    }

    let gname = name
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| {
            src.file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or("Game")
                .to_string()
        });
    let appid = steam_app_id.unwrap_or_default();
    let rep_eng = repack_engine.unwrap_or_default();
    let net = allow_network.unwrap_or(false);
    let cb = cold_boot.unwrap_or(false);
    let br = bounded_reservations.unwrap_or(false);

    let job_id = st
        .jobs
        .create("local_pack", &format!("开始处理《{gname}》..."), Some(&app));
    let jid_bg = job_id.clone();

    std::thread::spawn(move || {
        // Case 1: direct .zip file push
        if src.is_file()
            && src
                .extension()
                .and_then(|s| s.to_str())
                .map(|s| s.eq_ignore_ascii_case("zip"))
                .unwrap_or(false)
        {
            if only_zip {
                st.jobs.finish(
                    &jid_bg,
                    json!({ "ok": true, "zip_path": src.to_string_lossy(), "pushed": false }),
                    Some(&app),
                );
                return;
            }
            let jobs_push = st.jobs.clone();
            let jid_push = jid_bg.clone();
            let app_push = app.clone();
            match device::push_game_zip(&addr, &src, move |stage, msg, prog| {
                jobs_push.update(&jid_push, stage, msg, prog, Some(&app_push));
            }) {
                Ok(_) => st.jobs.finish(
                    &jid_bg,
                    json!({ "ok": true, "zip_path": src.to_string_lossy(), "pushed": true }),
                    Some(&app),
                ),
                Err(e) => st.jobs.fail(&jid_bg, &e, Some(&app)),
            }
            return;
        }

        // Case 2: already packed dir (contains game_manifest.json)
        if src.is_dir() && src.join("game_manifest.json").is_file() {
            let slug = sanitize_slug(&gname);
            let packed_root = machbox_downloads_dir().join("packed");
            let _ = std::fs::create_dir_all(&packed_root);
            let zip_out = packed_root.join(format!("{slug}.zip"));
            let jobs_z = st.jobs.clone();
            let jid_z = jid_bg.clone();
            let app_z = app.clone();
            if let Err(e) = pack_game::create_game_zip(&src, &zip_out, &|stage, msg, prog| {
                jobs_z.update(&jid_z, stage, msg, prog * 0.80, Some(&app_z));
            }) {
                st.jobs.fail(&jid_bg, &e, Some(&app));
                return;
            }
            if !only_zip {
                let jobs_push = st.jobs.clone();
                let jid_push = jid_bg.clone();
                let app_push = app.clone();
                if let Err(e) = device::push_game_zip(&addr, &zip_out, move |stage, msg, prog| {
                    jobs_push.update(&jid_push, stage, msg, prog, Some(&app_push));
                }) {
                    st.jobs.fail(&jid_bg, &e, Some(&app));
                    return;
                }
            }
            st.jobs.finish(
                &jid_bg,
                json!({ "ok": true, "zip_path": zip_out.to_string_lossy(), "pushed": !only_zip }),
                Some(&app),
            );
            return;
        }

        // Case 3: full Zero-Xcode Mach-O packer / L1+L2 repacker
        let slug = sanitize_slug(&gname);
        let packed_root = machbox_downloads_dir().join("packed");
        let _ = std::fs::create_dir_all(&packed_root);
        let out_dir = packed_root.join(&slug);
        let zip_out = packed_root.join(format!("{slug}.zip"));
        let opts = PackOptions {
            input_path: src,
            out_game_dir: out_dir,
            zip_out: Some(zip_out.clone()),
            artwork: None,
            steam_app_id: appid,
            repack_engine: rep_eng,
            allow_network: net,
            cold_boot: cb,
            bounded_reservations: br,
            hardware_profile: None,
        };
        let jobs_cb = st.jobs.clone();
        let jid_cb = jid_bg.clone();
        let app_cb = app.clone();
        let pack_res = match pack_game::pack_game(&opts, &st.locator, &st.compat_index, &|stage, msg, p| {
            jobs_cb.update(&jid_cb, stage, msg, p * 0.84, Some(&app_cb));
        }) {
            Ok(r) => r,
            Err(e) => {
                st.jobs.fail(&jid_bg, &e, Some(&app));
                return;
            }
        };

        if !only_zip {
            let jobs_push = st.jobs.clone();
            let jid_push = jid_bg.clone();
            let app_push = app.clone();
            if let Err(e) = device::push_game_zip(&addr, &zip_out, move |stage, msg, prog| {
                jobs_push.update(&jid_push, stage, msg, prog, Some(&app_push));
            }) {
                st.jobs.fail(&jid_bg, &e, Some(&app));
                return;
            }
        }

        st.jobs.finish(
            &jid_bg,
            json!({
                "ok": true,
                "name": gname,
                "zip_path": pack_res.zip_path,
                "out_dir": pack_res.out_dir,
                "shims_count": pack_res.shims_count,
                "reservation_sites_count": pack_res.reservation_sites_count,
                "pushed": !only_zip,
            }),
            Some(&app),
        );
    });

    Ok(json!({ "ok": true, "job_id": job_id }))
}

#[tauri::command(rename_all = "snake_case")]
async fn submit_job_input(
    state: State<'_, DesktopState>,
    job_id: String,
    input: String,
) -> Result<Value, String> {
    state.jobs.send_input(&job_id, &input)?;
    Ok(json!({ "ok": true }))
}

#[tauri::command(rename_all = "snake_case")]
async fn get_job(state: State<'_, DesktopState>, job_id: String) -> Result<Value, String> {
    let st = state
        .jobs
        .get(&job_id)
        .ok_or_else(|| format!("任务 {job_id} 不存在"))?;
    serde_json::to_value(st).map_err(|e| e.to_string())
}

// ── Save Vault commands ──

#[tauri::command(rename_all = "snake_case")]
async fn get_saves_overview(
    state: State<'_, DesktopState>,
    ipad_addr: Option<String>,
) -> Result<Value, String> {
    let st = state.inner().clone();
    let raw_addr = ipad_addr.unwrap_or_default();
    tauri::async_runtime::spawn_blocking(move || {
        let addr = remember_ipad_addr(&st, &raw_addr);
        let cfg = save_vault::load_config();
        let games = save_vault::discover_save_games();
        let ios_saves = if addr.is_empty() {
            Value::Null
        } else {
            device::list_ios_saves(&addr).unwrap_or(Value::Null)
        };
        Ok(json!({
            "ok": true,
            "os": std::env::consts::OS,
            "vault_root": paths::home_dir().join(".machbox").join("save_vault").to_string_lossy(),
            "config": cfg,
            "games": games,
            "ios_saves": ios_saves,
        }))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn save_vault_config(patch: Value) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let cfg = save_vault::save_config(&patch)?;
        Ok(json!({ "ok": true, "config": cfg }))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn test_webdav(webdav: Option<save_vault::WebDavConfig>) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || Ok(save_vault::test_webdav(webdav.as_ref())))
        .await
        .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn register_save_game(
    name: String,
    pc_save_dir: String,
    ios_rel_path: Option<String>,
) -> Result<Value, String> {
    let rel = ios_rel_path.unwrap_or_default();
    tauri::async_runtime::spawn_blocking(move || {
        save_vault::register_custom_game(&name, &pc_save_dir, &rel)
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn backup_save(
    game_id: String,
    note: Option<String>,
    lock: Option<bool>,
) -> Result<Value, String> {
    let n = note.unwrap_or_else(|| "手动保险箱备份".to_string());
    tauri::async_runtime::spawn_blocking(move || {
        let snap = save_vault::create_snapshot(&game_id, "manual", "pc", lock, &n)?;
        Ok(json!({ "ok": true, "snapshot": snap }))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn list_save_snapshots(game_id: String) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || {
        Ok(json!({ "ok": true, "snapshots": save_vault::list_snapshots(&game_id) }))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn toggle_snapshot_lock(
    game_id: String,
    snapshot_id: String,
    locked: bool,
) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || {
        save_vault::toggle_snapshot_lock(&game_id, &snapshot_id, locked)
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn rollback_save(game_id: String, snapshot_id: String) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || {
        save_vault::rollback_to_snapshot(&game_id, &snapshot_id)
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn sync_save_push(
    state: State<'_, DesktopState>,
    game_id: String,
    ipad_addr: Option<String>,
    channel: Option<String>,
) -> Result<Value, String> {
    let st = state.inner().clone();
    let addr = remember_ipad_addr(&st, &ipad_addr.unwrap_or_default());
    tauri::async_runtime::spawn_blocking(move || {
        save_vault::sync_push(&game_id, &addr, channel.as_deref())
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn sync_save_pull(
    state: State<'_, DesktopState>,
    game_id: String,
    ipad_addr: Option<String>,
    channel: Option<String>,
) -> Result<Value, String> {
    let st = state.inner().clone();
    let addr = remember_ipad_addr(&st, &ipad_addr.unwrap_or_default());
    tauri::async_runtime::spawn_blocking(move || {
        save_vault::sync_pull(&game_id, &addr, channel.as_deref())
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn apply_staged_save(game_id: String, force: Option<bool>) -> Result<Value, String> {
    let f = force.unwrap_or(false);
    tauri::async_runtime::spawn_blocking(move || save_vault::apply_staged(&game_id, f))
        .await
        .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn discard_staged_save(game_id: String) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || save_vault::discard_staged(&game_id))
        .await
        .map_err(|e| e.to_string())?
}

// ── 7-day Auto-Resign & Dual-Channel Updates ──

#[tauri::command(rename_all = "snake_case")]
async fn save_resign_config(patch: Value) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let mut cfg = resign::load_resign_config();
        if let Some(v) = patch.get("enabled").and_then(|v| v.as_bool()) {
            cfg.enabled = v;
        }
        if let Some(v) = patch.get("trigger_usb").and_then(|v| v.as_bool()) {
            cfg.trigger_usb = v;
        }
        if let Some(v) = patch.get("trigger_lan").and_then(|v| v.as_bool()) {
            cfg.trigger_lan = v;
        }
        if let Some(v) = patch.get("renew_threshold_hours").and_then(|v| v.as_f64()) {
            cfg.renew_threshold_hours = v.clamp(1.0, 160.0);
        }
        if let Some(v) = patch.get("backend").and_then(|v| v.as_str()) {
            cfg.backend = v.to_string();
        }
        if let Some(v) = patch.get("profile_path").and_then(|v| v.as_str()) {
            cfg.profile_path = v.trim().to_string();
        }
        if let Some(v) = patch.get("p12_path").and_then(|v| v.as_str()) {
            cfg.p12_path = v.trim().to_string();
        }
        if let Some(v) = patch.get("ipa_path").and_then(|v| v.as_str()) {
            cfg.ipa_path = v.trim().to_string();
        }
        if let Some(v) = patch.get("bundle_id").and_then(|v| v.as_str()) {
            cfg.bundle_id = v.trim().to_string();
        }
        if let Some(v) = patch.get("iphone_mode").and_then(|v| v.as_bool()) {
            cfg.iphone_mode = v;
        }
        let saved = resign::save_resign_config(&cfg)?;
        let prof = resign::inspect_mobileprovision(&saved.profile_path, None);
        Ok(json!({ "ok": true, "config": saved, "profile": prof }))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn run_resign_tick(
    state: State<'_, DesktopState>,
    ipad_addr: Option<String>,
    force: Option<bool>,
) -> Result<Value, String> {
    let st = state.inner().clone();
    let addr = remember_ipad_addr(&st, &ipad_addr.unwrap_or_default());
    let f = force.unwrap_or(true);
    tauri::async_runtime::spawn_blocking(move || Ok(resign::run_resign_tick(&addr, f)))
        .await
        .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn launch_sideloadly(ipa_path: Option<String>) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let mut p = ipa_path.unwrap_or_default();
        if p.trim().is_empty() {
            let cfg = resign::load_resign_config();
            p = if !cfg.ipa_path.is_empty() {
                cfg.ipa_path
            } else {
                resign::auto_detect_local_ipa(cfg.iphone_mode)
            };
        }
        Ok(resign::launch_sideloadly(&p))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn save_update_config(
    state: State<'_, DesktopState>,
    channel: Option<String>,
    auto_check: Option<bool>,
) -> Result<Value, String> {
    let cur = state.locator.read_version();
    tauri::async_runtime::spawn_blocking(move || {
        let cfg = updater::save_update_config(channel.as_deref(), auto_check, &cur)?;
        Ok(json!({ "ok": true, "config": cfg }))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn check_updates(
    state: State<'_, DesktopState>,
    channel: Option<String>,
) -> Result<Value, String> {
    let loc = state.locator.clone();
    tauri::async_runtime::spawn_blocking(move || {
        Ok(updater::check_updates(channel.as_deref(), &loc))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn download_update(
    app: AppHandle,
    state: State<'_, DesktopState>,
    url: String,
    filename: String,
) -> Result<Value, String> {
    let jobs = state.jobs.clone();
    let job_id = jobs.create("download_update", &format!("正在下载更新 {filename}..."), Some(&app));
    let jid_bg = job_id.clone();
    std::thread::spawn(move || {
        match updater::download_asset(&url, &filename, &|st, msg, prog| {
            jobs.update(&jid_bg, st, msg, prog, Some(&app));
        }) {
            Ok(res) => jobs.finish(&jid_bg, res, Some(&app)),
            Err(e) => jobs.fail(&jid_bg, &e, Some(&app)),
        }
    });
    Ok(json!({ "ok": true, "job_id": job_id }))
}

#[tauri::command(rename_all = "snake_case")]
async fn inspect_ipa_resign_plan(ipa_path: String) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let inv = resign::inspect_ipa_resign_targets(Path::new(&ipa_path))?;
        serde_json::to_value(inv).map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn resign_ipa_full_frameworks(
    input_ipa: String,
    output_ipa: String,
    identity: String,
    profile_path: Option<String>,
) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let prof = profile_path
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .map(PathBuf::from);
        let rep = resign::resign_ipa_with_codesign(
            Path::new(&input_ipa),
            Path::new(&output_ipa),
            &identity,
            prof.as_deref(),
        )?;
        serde_json::to_value(rep).map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn plan_save_sync(
    game_id: String,
    device_save_dir: String,
    device_is_wine_prefix: bool,
    device_clean_exit: bool,
    last_synced_sha256: Option<String>,
) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || {
        save_vault::plan_dual_engine_sync(
            &game_id,
            &device_save_dir,
            device_is_wine_prefix,
            device_clean_exit,
            last_synced_sha256.as_deref(),
        )
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn backup_wine_prefix_save(
    game_id: String,
    prefix_root: String,
    note: Option<String>,
) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let meta = save_vault::backup_wine_prefix_save(
            &game_id,
            &prefix_root,
            note.as_deref().unwrap_or("Wine Prefix Cold Backup"),
        )?;
        serde_json::to_value(meta).map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command(rename_all = "snake_case")]
async fn plan_steam_pure_rust(app_id: u32, session_json: String) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || {
        store_fetcher::plan_install_pure_rust(app_id, &session_json)
    })
    .await
    .map_err(|e| e.to_string())?
}

fn trim_user_path(raw: &str) -> String {
    raw.trim().trim_matches(|c| c == '"' || c == '\'').trim().to_string()
}

pub(crate) fn inspect_ondevice_l1l2_eligibility_impl(path: &str) -> Result<Value, String> {
    let trimmed = trim_user_path(path);
    if trimmed.is_empty() {
        return Err("请输入本地 Windows 游戏目录或 .exe / .pck / .love 路径".to_string());
    }
    let p = Path::new(&trimmed);
    if !p.exists() {
        return Err(format!("找不到目标路径: {}", p.display()));
    }
    let report = machbox_core::engine_inspector::inspect_game_engine(p);
    if !report.ok {
        return Err(report.error.unwrap_or_else(|| "引擎预检失败".to_string()));
    }
    serde_json::to_value(&report).map_err(|e| format!("序列化预检结果失败: {e}"))
}

#[tauri::command(rename_all = "snake_case")]
async fn inspect_ondevice_l1l2_eligibility(path: String) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || inspect_ondevice_l1l2_eligibility_impl(&path))
        .await
        .map_err(|e| e.to_string())?
}

fn peek_mbsc_manifest(
    bytes: &[u8],
) -> Option<machbox_core::shader_cache_bundle::ShaderCacheManifest> {
    const HEADER_LEN: usize = 8 + 4;
    const SHA256_LEN: usize = 32;
    if bytes.len() < HEADER_LEN + SHA256_LEN {
        return None;
    }
    if bytes[0..8] != machbox_core::shader_cache_bundle::BUNDLE_MAGIC {
        return None;
    }
    let body_end = bytes.len() - SHA256_LEN;
    let manifest_len = u32::from_le_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]) as usize;
    let manifest_end = HEADER_LEN.checked_add(manifest_len)?;
    if manifest_end > body_end {
        return None;
    }
    serde_json::from_slice(&bytes[HEADER_LEN..manifest_end]).ok()
}

pub(crate) fn inspect_shader_warmup_bundle_impl(
    path: &str,
    expected_engine_build_id: Option<&str>,
    expected_gpu_family: Option<&str>,
) -> Result<Value, String> {
    let trimmed = trim_user_path(path);
    if trimmed.is_empty() {
        return Err("请输入本地 .mbsc 着色器预热包文件路径".to_string());
    }
    let p = Path::new(&trimmed);
    if !p.is_file() {
        return Err(format!("找不到 .mbsc 文件: {}", p.display()));
    }
    let bytes = std::fs::read(p).map_err(|e| format!("读取 .mbsc 文件失败: {e}"))?;

    let req_build = expected_engine_build_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let req_gpu = expected_gpu_family
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);

    let peeked = if req_build.is_none() || req_gpu.is_none() {
        peek_mbsc_manifest(&bytes)
    } else {
        None
    };

    let target = machbox_core::shader_cache_bundle::ExpectedTarget {
        engine_build_id: req_build
            .clone()
            .or_else(|| peeked.as_ref().map(|m| m.engine_build_id.clone()))
            .unwrap_or_default(),
        gpu_family: req_gpu
            .clone()
            .or_else(|| peeked.as_ref().map(|m| m.gpu_family.clone()))
            .unwrap_or_default(),
    };

    let manifest = machbox_core::shader_cache_bundle::verify_bundle(&bytes, &target)
        .map_err(|e| format!("着色器包校验失败: {e}"))?;
    let payload_bytes: u64 = manifest.entries.iter().map(|e| e.len).sum();

    Ok(json!({
        "ok": true,
        "verified": true,
        "path": trimmed,
        "file_size_bytes": bytes.len() as u64,
        "payload_bytes": payload_bytes,
        "format_version": manifest.format_version,
        "engine_build_id": manifest.engine_build_id,
        "gpu_family": manifest.gpu_family,
        "os_version": manifest.os_version,
        "entry_count": manifest.entry_count,
        "entries": manifest.entries,
        "target_checked": req_build.is_some() || req_gpu.is_some(),
        "expected_engine_build_id": req_build,
        "expected_gpu_family": req_gpu,
    }))
}

#[tauri::command(rename_all = "snake_case")]
async fn inspect_shader_warmup_bundle(
    path: String,
    expected_engine_build_id: Option<String>,
    expected_gpu_family: Option<String>,
) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || {
        inspect_shader_warmup_bundle_impl(
            &path,
            expected_engine_build_id.as_deref(),
            expected_gpu_family.as_deref(),
        )
    })
    .await
    .map_err(|e| e.to_string())?
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let app = tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![
            open_external_url,
            open_path_in_explorer,
            get_env,
            discover_devices,
            onboarding_check,
            get_device_status,
            apply_remote_config,
            push_p12,
            scan_stores,
            read_cover_image,
            check_macos_support,
            ensure_fetch_tool,
            start_fetch_game,
            import_local_game,
            submit_job_input,
            get_job,
            get_saves_overview,
            save_vault_config,
            test_webdav,
            register_save_game,
            backup_save,
            list_save_snapshots,
            toggle_snapshot_lock,
            rollback_save,
            sync_save_push,
            sync_save_pull,
            apply_staged_save,
            discard_staged_save,
            save_resign_config,
            run_resign_tick,
            launch_sideloadly,
            save_update_config,
            check_updates,
            download_update,
            inspect_ipa_resign_plan,
            resign_ipa_full_frameworks,
            plan_save_sync,
            backup_wine_prefix_save,
            plan_steam_pure_rust,
            inspect_ondevice_l1l2_eligibility,
            inspect_shader_warmup_bundle,
        ])
        .setup(|app| {
            let res_dir = app.path().resource_dir().ok();
            let locator = ResourceLocator::new(res_dir.as_deref());
            let compat_index = Arc::new(CompatIndex::load_xz(locator.compat_index().as_deref()));
            let state = DesktopState {
                locator,
                compat_index,
                jobs: JobManager::new(),
                last_ipad_addr: Arc::new(Mutex::new(String::new())),
            };
            app.manage(state.clone());

            let show_item = MenuItem::with_id(app, "show", "打开 MachBox Desktop", true, None::<&str>)?;
            let resign_item = MenuItem::with_id(app, "resign_now", "立即检查 7 天签名续期", true, None::<&str>)?;
            let update_item = MenuItem::with_id(app, "check_updates", "检查更新", true, None::<&str>)?;
            let quit_item = MenuItem::with_id(app, "quit", "退出", true, None::<&str>)?;
            let menu = Menu::with_items(app, &[&show_item, &resign_item, &update_item, &quit_item])?;

            let mut tray_builder = TrayIconBuilder::new()
                .menu(&menu)
                .tooltip("MachBox Desktop (Zero-Xcode & 7-Day Auto-Resign)")
                .on_menu_event(move |app, event| match event.id.as_ref() {
                    "show" => {
                        if let Some(win) = app.get_webview_window("main") {
                            let _ = win.show();
                            let _ = win.set_focus();
                        }
                    }
                    "resign_now" => {
                        let st = app.state::<DesktopState>();
                        let addr = st.last_ipad_addr.lock().map(|g| g.clone()).unwrap_or_default();
                        let app_h = app.clone();
                        std::thread::spawn(move || {
                            let res = resign::run_resign_tick(&addr, true);
                            let _ = app_h.emit("resign-tick-result", res);
                        });
                    }
                    "check_updates" => {
                        if let Some(win) = app.get_webview_window("main") {
                            let _ = win.show();
                            let _ = win.set_focus();
                        }
                        let _ = app.emit("check-updates-requested", ());
                    }
                    "quit" => {
                        app.exit(0);
                    }
                    _ => {}
                });

            if let Some(icon) = app.default_window_icon() {
                tray_builder = tray_builder.icon(icon.clone());
            }
            let _tray = tray_builder.build(app)?;

            let bg_addr = state.last_ipad_addr.clone();
            let app_bg = app.handle().clone();
            std::thread::spawn(move || {
                std::thread::sleep(Duration::from_secs(20));
                loop {
                    let addr = bg_addr.lock().map(|g| g.clone()).unwrap_or_default();
                    let res = resign::run_resign_tick(&addr, false);
                    if res.get("acted").and_then(|v| v.as_bool()).unwrap_or(false) {
                        let _ = app_bg.emit("resign-tick-result", res);
                    }
                    std::thread::sleep(Duration::from_secs(1800));
                }
            });

            Ok(())
        })
        .on_window_event(|window, event| {
            if let WindowEvent::CloseRequested { api, .. } = event {
                let _ = window.hide();
                api.prevent_close();
            }
        })
        .build(tauri::generate_context!())
        .expect("error while building MachBox Desktop");

    app.run(|_app_handle, event| {
        if let RunEvent::Exit = event {}
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn locates_bundled_resources_from_workspace() {
        let loc = ResourceLocator::new(None);
        assert!(loc.find("VERSION").is_some(), "Expected to locate VERSION");
        assert!(loc.compat_index().is_some(), "Expected to locate tools/compat_index.json.xz");
        assert!(loc.base_shims_json().is_some(), "Expected to locate tools/base_shims.json");
        assert!(loc.ios_sdk_index().is_some(), "Expected to locate tools/ios_sdk_index.txt.xz");
    }

    #[test]
    fn loads_compat_index_successfully() {
        let loc = ResourceLocator::new(None);
        let idx = CompatIndex::load_xz(loc.compat_index().as_deref());
        assert!(!idx.official_godot_minors.is_empty());
    }

    fn make_test_godot_pck(maj: u32, minv: u32, pat: u32) -> Vec<u8> {
        let mut pck = Vec::new();
        pck.extend_from_slice(b"GDPC");
        pck.extend_from_slice(&2u32.to_le_bytes());
        pck.extend_from_slice(&maj.to_le_bytes());
        pck.extend_from_slice(&minv.to_le_bytes());
        pck.extend_from_slice(&pat.to_le_bytes());
        pck.extend_from_slice(&[0u8; 64]);
        pck
    }

    fn make_test_love_zip() -> Vec<u8> {
        use std::io::Write;
        let mut zbuf = Vec::new();
        {
            let mut zw = zip::ZipWriter::new(std::io::Cursor::new(&mut zbuf));
            zw.start_file("main.lua", zip::write::SimpleFileOptions::default())
                .unwrap();
            zw.write_all(b"function love.draw() end\n").unwrap();
            zw.finish().unwrap();
        }
        zbuf
    }

    #[test]
    fn inspect_l1l2_handles_valid_veto_and_bad_paths() {
        assert!(inspect_ondevice_l1l2_eligibility_impl("").is_err());
        assert!(inspect_ondevice_l1l2_eligibility_impl("   ").is_err());
        assert!(inspect_ondevice_l1l2_eligibility_impl("/nonexistent/machbox/game_dir").is_err());

        let tmp = std::env::temp_dir().join(format!("mb_desk_l1l2_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&tmp).unwrap();

        let pck_path = tmp.join("game.pck");
        std::fs::write(&pck_path, make_test_godot_pck(4, 6, 3)).unwrap();

        let rep_file = inspect_ondevice_l1l2_eligibility_impl(&pck_path.to_string_lossy()).unwrap();
        assert_eq!(rep_file.get("tier").and_then(|v| v.as_str()), Some("L1"));
        assert_eq!(rep_file.get("runner").and_then(|v| v.as_str()), Some("godot4"));
        assert_eq!(
            rep_file.get("on_device_arm_ready").and_then(|v| v.as_bool()),
            Some(true)
        );
        assert_eq!(
            rep_file.get("engine_version").and_then(|v| v.as_str()),
            Some("4.6.3")
        );

        let rep_dir = inspect_ondevice_l1l2_eligibility_impl(&tmp.to_string_lossy()).unwrap();
        assert_eq!(rep_dir.get("tier").and_then(|v| v.as_str()), Some("L1"));
        assert_eq!(rep_dir.get("runner").and_then(|v| v.as_str()), Some("godot4"));

        // Add .gdextension to trigger x86 fallback veto
        std::fs::write(tmp.join("native.gdextension"), "[configuration]\n").unwrap();
        let rep_veto = inspect_ondevice_l1l2_eligibility_impl(&tmp.to_string_lossy()).unwrap();
        assert_eq!(
            rep_veto.get("on_device_arm_ready").and_then(|v| v.as_bool()),
            Some(false)
        );
        assert_eq!(
            rep_veto.get("requires_x86_fallback").and_then(|v| v.as_bool()),
            Some(true)
        );
        assert!(!rep_veto
            .get("blocking_dlls")
            .and_then(|v| v.as_array())
            .unwrap()
            .is_empty());

        let love_dir = tmp.join("love_game");
        std::fs::create_dir_all(&love_dir).unwrap();
        let love_path = love_dir.join("demo.love");
        std::fs::write(&love_path, make_test_love_zip()).unwrap();
        let rep_love = inspect_ondevice_l1l2_eligibility_impl(&love_path.to_string_lossy()).unwrap();
        assert_eq!(rep_love.get("tier").and_then(|v| v.as_str()), Some("L1"));
        assert_eq!(rep_love.get("runner").and_then(|v| v.as_str()), Some("love2d"));
        assert_eq!(
            rep_love.get("on_device_arm_ready").and_then(|v| v.as_bool()),
            Some(true)
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn inspect_shader_bundle_verifies_and_rejects_bad_inputs() {
        use machbox_core::shader_cache_bundle::{pack_bundle, BundleSpec};

        assert!(inspect_shader_warmup_bundle_impl("", None, None).is_err());
        assert!(inspect_shader_warmup_bundle_impl("   ", None, None).is_err());
        assert!(
            inspect_shader_warmup_bundle_impl("/nonexistent/machbox/shader_warmup.mbsc", None, None)
                .is_err()
        );

        let tmp = std::env::temp_dir().join(format!("mb_desk_mbsc_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&tmp).unwrap();

        let spec = BundleSpec {
            engine_build_id: "v0.8.0-test".to_string(),
            gpu_family: "apple9".to_string(),
            os_version: "27.0".to_string(),
        };
        let entries = [
            ("pso_graphics.binaryarchive", b"METAL_GFX_PAYLOAD_01".as_slice()),
            ("pso_compute.binaryarchive", b"METAL_CS_PAYLOAD_02".as_slice()),
        ];
        let blob = pack_bundle(&spec, &entries).unwrap();
        let good_path = tmp.join("shader_warmup.mbsc");
        std::fs::write(&good_path, &blob).unwrap();

        // Parse & self-verify without expected overrides
        let res = inspect_shader_warmup_bundle_impl(&good_path.to_string_lossy(), None, None)
            .unwrap();
        assert_eq!(res.get("ok").and_then(|v| v.as_bool()), Some(true));
        assert_eq!(res.get("verified").and_then(|v| v.as_bool()), Some(true));
        assert_eq!(res.get("target_checked").and_then(|v| v.as_bool()), Some(false));
        assert_eq!(res.get("gpu_family").and_then(|v| v.as_str()), Some("apple9"));
        assert_eq!(
            res.get("engine_build_id").and_then(|v| v.as_str()),
            Some("v0.8.0-test")
        );
        assert_eq!(res.get("os_version").and_then(|v| v.as_str()), Some("27.0"));
        assert_eq!(res.get("entry_count").and_then(|v| v.as_u64()), Some(2));
        assert_eq!(
            res.get("file_size_bytes").and_then(|v| v.as_u64()),
            Some(blob.len() as u64)
        );
        assert_eq!(
            res.get("payload_bytes").and_then(|v| v.as_u64()),
            Some((b"METAL_GFX_PAYLOAD_01".len() + b"METAL_CS_PAYLOAD_02".len()) as u64)
        );

        // Matching explicit expectations
        let res_match = inspect_shader_warmup_bundle_impl(
            &good_path.to_string_lossy(),
            Some("v0.8.0-test"),
            Some("apple9"),
        )
        .unwrap();
        assert_eq!(
            res_match.get("target_checked").and_then(|v| v.as_bool()),
            Some(true)
        );

        // Mismatched GPU family
        let err_gpu = inspect_shader_warmup_bundle_impl(
            &good_path.to_string_lossy(),
            Some("v0.8.0-test"),
            Some("apple8"),
        )
        .unwrap_err();
        assert!(err_gpu.contains("GPU family mismatch"), "got: {err_gpu}");

        // Mismatched engine build id
        let err_build = inspect_shader_warmup_bundle_impl(
            &good_path.to_string_lossy(),
            Some("v0.7.0-old"),
            Some("apple9"),
        )
        .unwrap_err();
        assert!(err_build.contains("engine build mismatch"), "got: {err_build}");

        // Tampered payload byte
        let mut tampered = blob.clone();
        let mid = tampered.len() - 34;
        tampered[mid] ^= 0xFF;
        let bad_path = tmp.join("tampered.mbsc");
        std::fs::write(&bad_path, &tampered).unwrap();
        let err_tamper =
            inspect_shader_warmup_bundle_impl(&bad_path.to_string_lossy(), None, None).unwrap_err();
        assert!(err_tamper.contains("checksum mismatch"), "got: {err_tamper}");

        // Truncated file
        let trunc_path = tmp.join("truncated.mbsc");
        std::fs::write(&trunc_path, b"MBSC").unwrap();
        assert!(
            inspect_shader_warmup_bundle_impl(&trunc_path.to_string_lossy(), None, None).is_err()
        );

        // Bad magic file
        let mut bad_magic = blob;
        bad_magic[0..4].copy_from_slice(b"XXXX");
        let magic_path = tmp.join("bad_magic.mbsc");
        std::fs::write(&magic_path, &bad_magic).unwrap();
        assert!(
            inspect_shader_warmup_bundle_impl(&magic_path.to_string_lossy(), None, None).is_err()
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
