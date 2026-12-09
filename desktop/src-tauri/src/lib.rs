use std::io::Write;
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tauri::menu::{Menu, MenuItem};
use tauri::tray::TrayIconBuilder;
use tauri::{Emitter, Manager, RunEvent, WindowEvent};

struct CompanionState {
    backend_url: String,
    port: u16,
    child: Arc<Mutex<Option<Child>>>,
}

fn find_free_port() -> u16 {
    if let Ok(listener) = TcpListener::bind("127.0.0.1:0") {
        if let Ok(addr) = listener.local_addr() {
            return addr.port();
        }
    }
    18432
}

pub fn find_companion_script(resource_dir: Option<&Path>) -> Option<PathBuf> {
    if let Ok(explicit) = std::env::var("MACCONTAINER_COMPANION") {
        let p = PathBuf::from(explicit);
        if p.is_file() {
            return Some(p);
        }
    }
    if let Ok(root) = std::env::var("MACCONTAINER_ROOT") {
        let p = PathBuf::from(root).join("companion").join("maccontainer_companion.py");
        if p.is_file() {
            return Some(p);
        }
    }
    if let Some(res) = resource_dir {
        let p = res.join("companion").join("maccontainer_companion.py");
        if p.is_file() {
            return Some(p);
        }
    }
    let mut seeds: Vec<PathBuf> = Vec::new();
    if let Ok(cwd) = std::env::current_dir() {
        seeds.push(cwd);
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(parent) = exe.parent() {
            seeds.push(parent.to_path_buf());
        }
    }
    seeds.push(PathBuf::from(env!("CARGO_MANIFEST_DIR")));

    for seed in seeds {
        let mut cur = Some(seed.as_path());
        while let Some(dir) = cur {
            let cand = dir.join("companion").join("maccontainer_companion.py");
            if cand.is_file() {
                return Some(cand);
            }
            let res_cand = dir.join("Resources").join("companion").join("maccontainer_companion.py");
            if res_cand.is_file() {
                return Some(res_cand);
            }
            cur = dir.parent();
        }
    }
    None
}

fn detect_python_binary() -> &'static str {
    #[cfg(target_os = "windows")]
    let cands = ["python", "python3", "py"];
    #[cfg(not(target_os = "windows"))]
    let cands = ["python3", "python"];

    for c in cands {
        if let Ok(out) = Command::new(c).arg("--version").output() {
            if out.status.success() {
                return c;
            }
        }
    }
    #[cfg(target_os = "windows")]
    return "python";
    #[cfg(not(target_os = "windows"))]
    return "python3";
}

fn wait_for_port_ready(port: u16, timeout_ms: u64) -> bool {
    let deadline = std::time::Instant::now() + Duration::from_millis(timeout_ms);
    while std::time::Instant::now() < deadline {
        if TcpStream::connect(("127.0.0.1", port)).is_ok() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(80));
    }
    false
}

fn trigger_local_post(port: u16, path: &str, json_body: &str) {
    if let Ok(mut stream) = TcpStream::connect(("127.0.0.1", port)) {
        let _ = stream.set_write_timeout(Some(Duration::from_secs(3)));
        let req = format!(
            "POST {} HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            path,
            port,
            json_body.len(),
            json_body
        );
        let _ = stream.write_all(req.as_bytes());
    }
}

#[tauri::command]
fn get_backend_url(state: tauri::State<'_, CompanionState>) -> String {
    state.backend_url.clone()
}

#[tauri::command]
fn open_external_url(url: String) -> Result<(), String> {
    if !(url.starts_with("https://") || url.starts_with("http://")) {
        return Err("Only http/https URLs are allowed".to_string());
    }
    #[cfg(target_os = "macos")]
    let res = Command::new("open").arg(&url).spawn();
    #[cfg(target_os = "windows")]
    let res = Command::new("cmd").args(["/C", "start", "", &url]).spawn();
    #[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
    let res = Command::new("xdg-open").arg(&url).spawn();

    res.map(|_| ()).map_err(|e| e.to_string())
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let port = find_free_port();
    let backend_url = format!("http://127.0.0.1:{}", port);
    let child_arc: Arc<Mutex<Option<Child>>> = Arc::new(Mutex::new(None));
    let child_for_exit = child_arc.clone();

    let app = tauri::Builder::default()
        .manage(CompanionState {
            backend_url: backend_url.clone(),
            port,
            child: child_arc.clone(),
        })
        .invoke_handler(tauri::generate_handler![get_backend_url, open_external_url])
        .setup(move |app| {
            let res_dir = app.path().resource_dir().ok();
            if let Some(script) = find_companion_script(res_dir.as_deref()) {
                let py = detect_python_binary();
                let port_str = port.to_string();
                let mut cmd = Command::new(py);
                cmd.arg(&script)
                    .arg("web")
                    .arg("--port")
                    .arg(&port_str)
                    .env("PYTHONUTF8", "1")
                    .env("PYTHONIOENCODING", "utf-8")
                    .stdout(Stdio::null())
                    .stderr(Stdio::null());
                #[cfg(target_os = "windows")]
                {
                    use std::os::windows::process::CommandExt;
                    cmd.creation_flags(0x08000000);
                }
                if let Ok(child) = cmd.spawn() {
                    if let Ok(mut guard) = child_arc.lock() {
                        *guard = Some(child);
                    }
                    let _ = wait_for_port_ready(port, 3500);
                }
            }

            let show_item = MenuItem::with_id(app, "show", "Open MachBox Desktop", true, None::<&str>)?;
            let resign_item = MenuItem::with_id(app, "resign_now", "Check 7-Day Auto-Resign Now", true, None::<&str>)?;
            let update_item = MenuItem::with_id(app, "check_updates", "Check for Updates", true, None::<&str>)?;
            let quit_item = MenuItem::with_id(app, "quit", "Quit", true, None::<&str>)?;
            let menu = Menu::with_items(app, &[&show_item, &resign_item, &update_item, &quit_item])?;

            let mut tray_builder = TrayIconBuilder::new()
                .menu(&menu)
                .tooltip("MachBox Desktop (7-Day Auto-Resign & Updates)")
                .on_menu_event(move |app, event| {
                    match event.id.as_ref() {
                        "show" => {
                            if let Some(win) = app.get_webview_window("main") {
                                let _ = win.show();
                                let _ = win.set_focus();
                            }
                        }
                        "resign_now" => {
                            let st = app.state::<CompanionState>();
                            let p = st.port;
                            std::thread::spawn(move || {
                                trigger_local_post(p, "/local/resign/tick", "{\"force\":false}");
                            });
                            let _ = app.emit("resign-tick-requested", ());
                        }
                        "check_updates" => {
                            if let Some(win) = app.get_webview_window("main") {
                                let _ = win.show();
                                let _ = win.set_focus();
                            }
                            let _ = app.emit("check-updates-requested", ());
                        }
                        "quit" => {
                            if let Ok(mut guard) = app.state::<CompanionState>().child.lock() {
                                if let Some(mut c) = guard.take() {
                                    let _ = c.kill();
                                }
                            }
                            app.exit(0);
                        }
                        _ => {}
                    }
                });

            if let Some(icon) = app.default_window_icon() {
                tray_builder = tray_builder.icon(icon.clone());
            }
            let _tray = tray_builder.build(app)?;

            let bg_port = port;
            std::thread::spawn(move || {
                std::thread::sleep(Duration::from_secs(20));
                loop {
                    trigger_local_post(bg_port, "/local/resign/tick", "{\"force\":false}");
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

    app.run(move |_app_handle, event| {
        if let RunEvent::Exit = event {
            if let Ok(mut guard) = child_for_exit.lock() {
                if let Some(mut child) = guard.take() {
                    let _ = child.kill();
                }
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn locates_companion_script_from_workspace() {
        let found = find_companion_script(None);
        assert!(found.is_some(), "Expected to locate companion/maccontainer_companion.py");
        assert!(found.unwrap().ends_with("maccontainer_companion.py"));
    }

    #[test]
    fn allocates_ephemeral_loopback_port() {
        let p = find_free_port();
        assert!(p > 0);
    }
}
