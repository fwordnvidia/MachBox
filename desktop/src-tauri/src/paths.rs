use std::path::{Path, PathBuf};

#[derive(Clone, Debug)]
pub struct ResourceLocator {
    roots: Vec<PathBuf>,
}

impl ResourceLocator {
    pub fn new(resource_dir: Option<&Path>) -> Self {
        let mut roots = Vec::new();
        if let Ok(root) = std::env::var("MACHBOX_ROOT") {
            let p = PathBuf::from(root);
            if p.is_dir() {
                roots.push(p);
            }
        }
        if let Some(res) = resource_dir {
            if res.is_dir() {
                roots.push(res.to_path_buf());
                roots.push(res.join("Resources"));
                // Tauri v2 on Windows/Linux sometimes preserves _up_/_up_ relative nesting
                roots.push(res.join("_up_").join("_up_"));
            }
        }
        if let Ok(exe) = std::env::current_exe() {
            if let Some(parent) = exe.parent() {
                roots.push(parent.to_path_buf());
                roots.push(parent.join("Resources"));
                if let Some(gp) = parent.parent() {
                    roots.push(gp.join("Resources"));
                }
            }
        }
        if let Ok(cwd) = std::env::current_dir() {
            roots.push(cwd.clone());
            if let Some(p) = cwd.parent() {
                roots.push(p.to_path_buf());
                if let Some(gp) = p.parent() {
                    roots.push(gp.to_path_buf());
                }
            }
        }
        let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        if let Some(desktop_dir) = manifest_dir.parent() {
            if let Some(repo_root) = desktop_dir.parent() {
                roots.push(repo_root.to_path_buf());
            }
        }
        Self { roots }
    }

    pub fn find(&self, rel: &str) -> Option<PathBuf> {
        let rel_path = Path::new(rel);
        for root in &self.roots {
            let cand = root.join(rel_path);
            if cand.exists() {
                return Some(cand);
            }
        }
        None
    }

    pub fn base_shims_json(&self) -> Option<PathBuf> {
        self.find("tools/base_shims.json")
    }

    pub fn ios_sdk_index(&self) -> Option<PathBuf> {
        self.find("tools/ios_sdk_index.txt.xz")
    }

    pub fn compat_index(&self) -> Option<PathBuf> {
        self.find("tools/compat_index.json.xz")
    }

    pub fn rpgmaker_host(&self) -> Option<PathBuf> {
        self.find("tools/runners/RpgMakerHost")
    }

    pub fn fna_host(&self) -> Option<PathBuf> {
        self.find("tools/runners/FNAHost")
    }

    pub fn steam_api_stub(&self) -> Option<PathBuf> {
        self.find("tools/runners/libsteam_api.dylib")
    }

    pub fn read_version(&self) -> String {
        if let Some(p) = self.find("VERSION") {
            if let Ok(raw) = std::fs::read_to_string(p) {
                let trimmed = raw.trim().trim_start_matches(|c| c == 'v' || c == 'V');
                if !trimmed.is_empty() {
                    return trimmed.to_string();
                }
            }
        }
        env!("CARGO_PKG_VERSION").to_string()
    }
}

pub fn home_dir() -> PathBuf {
    dirs::home_dir().unwrap_or_else(|| PathBuf::from("."))
}

pub fn machbox_data_dir() -> PathBuf {
    let dir = home_dir().join(".machbox");
    let _ = std::fs::create_dir_all(&dir);
    dir
}

pub fn machbox_tools_dir() -> PathBuf {
    let dir = home_dir().join(".maccontainer").join("tools");
    let _ = std::fs::create_dir_all(&dir);
    dir
}

pub fn machbox_runners_dir() -> PathBuf {
    let dir = home_dir().join(".maccontainer").join("runners");
    let _ = std::fs::create_dir_all(&dir);
    dir
}

pub fn machbox_downloads_dir() -> PathBuf {
    let dir = dirs::download_dir()
        .unwrap_or_else(|| home_dir().join("Downloads"))
        .join("MachBox-Games");
    let _ = std::fs::create_dir_all(&dir);
    dir
}

pub fn machbox_updates_dir() -> PathBuf {
    let dir = dirs::download_dir()
        .unwrap_or_else(|| home_dir().join("Downloads"))
        .join("MachBox-Updates");
    let _ = std::fs::create_dir_all(&dir);
    dir
}
