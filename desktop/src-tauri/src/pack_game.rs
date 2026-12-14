//! Desktop wrapper over `machbox_core::repack::pack_macho_app` and `machbox_core::archive`.

use std::fs;
use std::path::PathBuf;

pub use machbox_core::archive::create_game_zip;
use machbox_core::inspector as ei;
pub use machbox_core::repack::PackResult;
use machbox_core::repack::{self, MachoPackConfig};

use crate::engine_repack;
use crate::paths::ResourceLocator;

#[derive(Clone, Debug)]
pub struct PackOptions {
    pub input_path: PathBuf,
    pub out_game_dir: PathBuf,
    pub zip_out: Option<PathBuf>,
    pub artwork: Option<PathBuf>,
    pub steam_app_id: String,
    pub repack_engine: String,
    pub allow_network: bool,
    pub cold_boot: bool,
    pub bounded_reservations: bool,
    pub hardware_profile: Option<serde_json::Value>,
}

pub fn pack_game(
    opts: &PackOptions,
    locator: &ResourceLocator,
    index: &ei::CompatIndex,
    progress_cb: &dyn Fn(&str, &str, f32),
) -> Result<PackResult, String> {
    let shims_json = locator
        .base_shims_json()
        .ok_or_else(|| "安装包缺少 tools/base_shims.json".to_string())?;
    let sdk_index_p = locator
        .ios_sdk_index()
        .ok_or_else(|| "安装包缺少 tools/ios_sdk_index.txt.xz".to_string())?;

    let mut mac_app = opts.input_path.clone();
    let mut repack_tmp: Option<PathBuf> = None;
    let mut repack_meta: Option<(String, String, Vec<String>, String)> = None;
    let orig_source = if opts.input_path.is_dir() {
        opts.input_path.clone()
    } else {
        opts.input_path.parent().unwrap_or(&opts.input_path).to_path_buf()
    };

    let want_repack = !opts.repack_engine.eq_ignore_ascii_case("none");
    let is_app_dir = mac_app.is_dir()
        && mac_app
            .file_name()
            .and_then(|s| s.to_str())
            .map(|s| s.ends_with(".app"))
            .unwrap_or(false);

    if want_repack {
        let should_try_repack = if !is_app_dir {
            true
        } else {
            let insp = ei::inspect_installed_game(&mac_app, Some(&mac_app), index);
            insp.repack_supported
        };
        if should_try_repack {
            progress_cb("repack", "正在进行 L1/L2 零 JIT 引擎换壳...", 0.08);
            let tmp_dir = std::env::temp_dir().join(format!("machbox_repack_{}", uuid::Uuid::new_v4()));
            let out_repacked = tmp_dir.join("Repacked.app");
            let rep = engine_repack::repack_game(
                &mac_app,
                &out_repacked,
                &opts.repack_engine,
                locator,
                index,
                progress_cb,
            )?;
            mac_app = rep.out_app.clone();
            repack_meta = Some((rep.engine, rep.engine_version, rep.injected_shims, rep.game_name));
            repack_tmp = Some(tmp_dir);
        }
    }

    let cfg = MachoPackConfig {
        mac_app,
        orig_source,
        out_game_dir: opts.out_game_dir.clone(),
        zip_out: opts.zip_out.clone(),
        artwork: opts.artwork.clone(),
        steam_app_id: opts.steam_app_id.clone(),
        allow_network: opts.allow_network,
        cold_boot: opts.cold_boot,
        bounded_reservations: opts.bounded_reservations,
        hardware_profile: opts.hardware_profile.clone(),
        repack_meta,
    };

    let result = repack::pack_macho_app(&cfg, &shims_json, &sdk_index_p, progress_cb);
    if let Some(td) = repack_tmp {
        let _ = fs::remove_dir_all(td);
    }
    result
}
