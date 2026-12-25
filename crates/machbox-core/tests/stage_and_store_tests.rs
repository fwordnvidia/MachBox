//! Offline deterministic tests for `machbox_core::stage`, `machbox_core::steam::store`,
//! and the Step 3 C FFI entrypoints.

use std::ffi::{CStr, CString};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::json;

use machbox_core::ffi::{
    machbox_free_string, machbox_stage_game_for_ios_json, machbox_steam_list_owned_apps_json,
    machbox_steam_search_apps_json,
};
use machbox_core::inspector::ExecutionMode;
use machbox_core::macho::{
    self, CPU_TYPE_ARM64, LC_BUILD_VERSION, LC_LOAD_DYLIB, LC_MAIN, LC_SEGMENT_64, MH_MAGIC_64,
    PLATFORM_IOS, PLATFORM_MACOS,
};
use machbox_core::stage::{
    generate_fna_dllmap_xml, sha256_file_hex, stage_game_for_ios, validate_aot_cache_manifest,
    AotCacheEntry, AotCacheManifest,
};
use machbox_core::steam::auth::SteamSession;
use machbox_core::steam::planner::InstallPlan;
use machbox_core::steam::store::{
    list_owned_steam_apps, search_steam_store, BoxFuture as StoreBoxFuture, StoreHttpTransport,
};
use machbox_core::steam::{shared_runtime, SteamError};

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(prefix: &str) -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let path = std::env::temp_dir().join(format!(
            "machbox_stage_test_{prefix}_{}_{}",
            std::process::id(),
            nanos
        ));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).unwrap();
        Self { path }
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

fn push_seg64(buf: &mut Vec<u8>, name: &str, vmaddr: u64, vmsize: u64, fileoff: u64, filesize: u64) {
    buf.extend_from_slice(&LC_SEGMENT_64.to_le_bytes());
    buf.extend_from_slice(&72u32.to_le_bytes());
    let mut nm = [0u8; 16];
    let nb = name.as_bytes();
    let take = nb.len().min(16);
    nm[..take].copy_from_slice(&nb[..take]);
    buf.extend_from_slice(&nm);
    buf.extend_from_slice(&vmaddr.to_le_bytes());
    buf.extend_from_slice(&vmsize.to_le_bytes());
    buf.extend_from_slice(&fileoff.to_le_bytes());
    buf.extend_from_slice(&filesize.to_le_bytes());
    buf.extend_from_slice(&5u32.to_le_bytes());
    buf.extend_from_slice(&5u32.to_le_bytes());
    buf.extend_from_slice(&0u32.to_le_bytes());
    buf.extend_from_slice(&0u32.to_le_bytes());
}

fn push_load_dylib(buf: &mut Vec<u8>, path: &str) {
    let raw = path.as_bytes();
    let mut size = 24 + raw.len() + 1;
    size = (size + 7) & !7;
    buf.extend_from_slice(&LC_LOAD_DYLIB.to_le_bytes());
    buf.extend_from_slice(&(size as u32).to_le_bytes());
    buf.extend_from_slice(&24u32.to_le_bytes()); // str offset
    buf.extend_from_slice(&0u32.to_le_bytes()); // timestamp
    buf.extend_from_slice(&0x0001_0000u32.to_le_bytes()); // current version
    buf.extend_from_slice(&0x0001_0000u32.to_le_bytes()); // compat version
    buf.extend_from_slice(raw);
    buf.push(0);
    while buf.len() % 8 != 0 {
        buf.push(0);
    }
}

fn build_synthetic_arm64_macho(filetype: u32, deps: &[&str]) -> Vec<u8> {
    let mut cmds = Vec::new();
    push_seg64(&mut cmds, "__PAGEZERO", 0, 0x1_0000_0000, 0, 0);
    push_seg64(&mut cmds, "__TEXT", 0x1_0000_0000, 0x4000, 0, 0x4000);
    push_seg64(&mut cmds, "__LINKEDIT", 0x1_0000_4000, 0x4000, 0x4000, 0x200);

    // LC_BUILD_VERSION (macOS 13.0)
    cmds.extend_from_slice(&LC_BUILD_VERSION.to_le_bytes());
    cmds.extend_from_slice(&24u32.to_le_bytes());
    cmds.extend_from_slice(&PLATFORM_MACOS.to_le_bytes());
    cmds.extend_from_slice(&((13u32 << 16) | 0).to_le_bytes());
    cmds.extend_from_slice(&((14u32 << 16) | 0).to_le_bytes());
    cmds.extend_from_slice(&0u32.to_le_bytes());

    let mut ncmds = 4u32 + deps.len() as u32;
    if filetype == 2 {
        // LC_MAIN (24 bytes): cmd, cmdsize=24, entryoff=0x1000, stacksize=0
        cmds.extend_from_slice(&LC_MAIN.to_le_bytes());
        cmds.extend_from_slice(&24u32.to_le_bytes());
        cmds.extend_from_slice(&0x1000u64.to_le_bytes());
        cmds.extend_from_slice(&0u64.to_le_bytes());
        ncmds += 1;
    }

    for d in deps {
        push_load_dylib(&mut cmds, d);
    }

    let sizeofcmds = cmds.len() as u32;
    let mut out = vec![0u8; 0x4200];
    out[0..4].copy_from_slice(&MH_MAGIC_64.to_le_bytes());
    out[4..8].copy_from_slice(&CPU_TYPE_ARM64.to_le_bytes());
    out[8..12].copy_from_slice(&0u32.to_le_bytes());
    out[12..16].copy_from_slice(&filetype.to_le_bytes());
    out[16..20].copy_from_slice(&ncmds.to_le_bytes());
    out[20..24].copy_from_slice(&sizeofcmds.to_le_bytes());
    out[24..28].copy_from_slice(&0u32.to_le_bytes());
    out[28..32].copy_from_slice(&0u32.to_le_bytes());
    out[32..32 + cmds.len()].copy_from_slice(&cmds);
    out
}

fn base_plan(tier: &str, mode: ExecutionMode, engine: &str) -> InstallPlan {
    InstallPlan {
        app_id: 413150,
        app_name: "Test Game".to_string(),
        tier: tier.to_string(),
        badge: "green_native".to_string(),
        execution_mode: mode,
        requires_p12_resign: tier == "L0",
        requires_jit: tier == "L4" || tier == "L3",
        selected_depot_id: Some(1001),
        selected_manifest_id: Some(999),
        selected_os: "macos".to_string(),
        estimated_download_bytes: 1024,
        estimated_disk_bytes: 2048,
        engine: engine.to_string(),
        fmod_dependency: false,
        auxiliary_extractions: Vec::new(),
        companion_depots: Vec::new(),
        first_chunk_probed: true,
        mac_arm64_verified: Some(true),
        block_reason: None,
        launch_executable: None,
        launch_workingdir: None,
        launch_arguments: None,
        notes: Vec::new(),
    }
}

fn parse_build_platform(bytes: &[u8]) -> Option<u32> {
    if bytes.len() < 32 {
        return None;
    }
    let ncmds = u32::from_le_bytes(bytes[16..20].try_into().ok()?);
    let mut off = 32usize;
    for _ in 0..ncmds {
        if off + 8 > bytes.len() {
            break;
        }
        let cmd = u32::from_le_bytes(bytes[off..off + 4].try_into().ok()?);
        let sz = u32::from_le_bytes(bytes[off + 4..off + 8].try_into().ok()?) as usize;
        if cmd == LC_BUILD_VERSION && off + 12 <= bytes.len() {
            return Some(u32::from_le_bytes(bytes[off + 8..off + 12].try_into().ok()?));
        }
        if sz < 8 {
            break;
        }
        off += sz;
    }
    None
}

// ---------- 1. iOS Staging Tests ----------

#[test]
fn stage_l0_app_creates_fresh_signing_tmp_and_preserves_source_inodes() {
    let td = TempDir::new("l0");
    let raw_dir = td.path.join("raw");
    let app_contents = raw_dir.join("MockL0.app/Contents");
    let macos_dir = app_contents.join("MacOS");
    let fw_in_app = app_contents.join("Frameworks");
    fs::create_dir_all(&macos_dir).unwrap();
    fs::create_dir_all(&fw_in_app).unwrap();

    fs::write(
        app_contents.join("Info.plist"),
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>MockMain</string>
  <key>CFBundleIdentifier</key><string>com.example.mockl0</string>
  <key>CFBundleName</key><string>MockL0</string>
</dict></plist>"#,
    )
    .unwrap();

    let exe_path = macos_dir.join("MockMain");
    let exe_bytes = build_synthetic_arm64_macho(
        2, // MH_EXECUTE
        &[
            "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit",
            "/System/Library/Frameworks/ForceFeedback.framework/Versions/A/ForceFeedback",
        ],
    );
    fs::write(&exe_path, exe_bytes).unwrap();

    let plug_path = fw_in_app.join("libPlugin.dylib");
    let plug_bytes = build_synthetic_arm64_macho(6, &["/usr/lib/libSystem.B.dylib"]);
    fs::write(&plug_path, plug_bytes).unwrap();

    #[cfg(unix)]
    let (src_exe_ino, src_plug_ino) = {
        use std::os::unix::fs::MetadataExt;
        (
            fs::metadata(&exe_path).unwrap().ino(),
            fs::metadata(&plug_path).unwrap().ino(),
        )
    };

    let host_fw_dir = td.path.join("HostFrameworks");
    fs::create_dir_all(&host_fw_dir).unwrap();
    fs::write(host_fw_dir.join("libShim_AppKit.dylib"), b"stub").unwrap();

    let staged_dir = td.path.join("staged/mockl0");
    let plan = base_plan("L0", ExecutionMode::ArmNative, "macos_arm64_native");

    let res = stage_game_for_ios(&raw_dir, &staged_dir, Some(&host_fw_dir), &plan).unwrap();
    assert!(res.ok);
    assert!(res.requires_p12_signing);
    assert!(!res.requires_jit);
    assert_eq!(res.tier, "L0");
    // Must contain main exe + libPlugin.dylib + generated ForceFeedback stub
    assert!(res.files_to_sign.len() >= 3);
    assert!(res.files_to_sign.iter().any(|f| f.is_main_executable));

    for item in &res.files_to_sign {
        assert!(item.tmp_unsigned_path.contains(".signing_tmp_"));
        assert_ne!(item.tmp_unsigned_path, item.final_target_path);
        let tmp_p = PathBuf::from(&item.tmp_unsigned_path);
        assert!(tmp_p.is_file());
        let data = fs::read(&tmp_p).unwrap();
        assert_eq!(parse_build_platform(&data), Some(PLATFORM_IOS));
    }

    // Source files in raw_download_dir must keep exact original platform & inode
    let raw_exe_after = fs::read(&exe_path).unwrap();
    assert_eq!(parse_build_platform(&raw_exe_after), Some(PLATFORM_MACOS));
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        assert_eq!(fs::metadata(&exe_path).unwrap().ino(), src_exe_ino);
        assert_eq!(fs::metadata(&plug_path).unwrap().ino(), src_plug_ino);
    }

    let manifest_txt = fs::read_to_string(staged_dir.join("game_manifest.json")).unwrap();
    let man: serde_json::Value = serde_json::from_str(&manifest_txt).unwrap();
    assert_eq!(man["requires_p12_signing"], true);
    assert_eq!(man["execution_mode"], "arm_native");
    assert_eq!(man["dylib_rel"], "Mac/Contents/MacOS/MockMain.dylib");
    assert!(!macho::is_macho_binary(&staged_dir.join("Mac/Contents/MacOS/MockMain")));
}

#[test]
fn stage_l1_rpgmaker_and_godot_require_no_p12_or_jit() {
    let td = TempDir::new("l1");
    let fw_dir = td.path.join("HostFW");
    fs::create_dir_all(&fw_dir).unwrap();
    fs::write(fw_dir.join("libRpgMakerHost.dylib"), b"host").unwrap();
    fs::write(fw_dir.join("libGodotHost.dylib"), b"host").unwrap();

    // RPG Maker MZ
    let rpgm_raw = td.path.join("raw_rpgm");
    fs::create_dir_all(rpgm_raw.join("www/js")).unwrap();
    fs::write(rpgm_raw.join("www/index.html"), b"<html></html>").unwrap();
    fs::write(rpgm_raw.join("www/js/rmmz_core.js"), b"// mz").unwrap();
    let rpgm_staged = td.path.join("staged_rpgm");
    let rpgm_res = stage_game_for_ios(
        &rpgm_raw,
        &rpgm_staged,
        Some(&fw_dir),
        &base_plan("L1", ExecutionMode::ArmRepack, "rpgmaker"),
    )
    .unwrap();
    assert!(!rpgm_res.requires_p12_signing);
    assert!(!rpgm_res.requires_jit);
    assert!(rpgm_res.files_to_sign.is_empty());
    assert_eq!(
        rpgm_res.bundled_runner_path.as_deref(),
        Some("@executable_path/Frameworks/libRpgMakerHost.dylib")
    );
    assert!(rpgm_staged.join("Mac/Contents/Resources/www/index.html").is_file());

    // Godot .pck
    let godot_raw = td.path.join("raw_godot");
    fs::create_dir_all(&godot_raw).unwrap();
    fs::write(godot_raw.join("game.pck"), b"GDPC\x02\x00\x00\x00").unwrap();
    let godot_staged = td.path.join("staged_godot");
    let godot_res = stage_game_for_ios(
        &godot_raw,
        &godot_staged,
        Some(&fw_dir),
        &base_plan("L1", ExecutionMode::ArmRepack, "godot"),
    )
    .unwrap();
    assert!(!godot_res.requires_p12_signing);
    assert!(godot_res.files_to_sign.is_empty());
    assert!(godot_staged.join("Mac/Contents/Resources/game/game.pck").is_file());
}

#[test]
fn stage_l2_fna_managed_vs_native_fmod_plugin() {
    let td = TempDir::new("l2");
    let fw_dir = td.path.join("HostFW");
    fs::create_dir_all(&fw_dir).unwrap();
    fs::write(fw_dir.join("libFNAHost.dylib"), b"host").unwrap();
    fs::write(fw_dir.join("libsteam_api.dylib"), b"stub").unwrap();

    // Pure managed FNA -> requires_p12_signing = false
    let pure_raw = td.path.join("fna_pure");
    fs::create_dir_all(&pure_raw).unwrap();
    fs::write(pure_raw.join("Celeste.exe"), b"MZmanaged").unwrap();
    fs::write(pure_raw.join("FNA.dll"), b"MZfna").unwrap();
    let pure_staged = td.path.join("staged_pure");
    let pure_res = stage_game_for_ios(
        &pure_raw,
        &pure_staged,
        Some(&fw_dir),
        &base_plan("L2", ExecutionMode::ArmRepack, "fna"),
    )
    .unwrap();
    assert!(!pure_res.requires_p12_signing);
    assert!(pure_res.files_to_sign.is_empty());
    assert!(pure_staged.join("Mac/Contents/Resources/fna_manifest.json").is_file());

    // FNA + native ARM64 libfmod.dylib -> requires_p12_signing = true, 1 temp item
    let fmod_raw = td.path.join("fna_fmod");
    fs::create_dir_all(&fmod_raw).unwrap();
    fs::write(fmod_raw.join("Celeste.exe"), b"MZmanaged").unwrap();
    fs::write(
        fmod_raw.join("libfmod.dylib"),
        build_synthetic_arm64_macho(6, &["/usr/lib/libSystem.B.dylib"]),
    )
    .unwrap();
    let fmod_staged = td.path.join("staged_fmod");
    let fmod_res = stage_game_for_ios(
        &fmod_raw,
        &fmod_staged,
        Some(&fw_dir),
        &base_plan("L2", ExecutionMode::ArmRepack, "fna"),
    )
    .unwrap();
    assert!(fmod_res.requires_p12_signing);
    assert_eq!(fmod_res.files_to_sign.len(), 1);
    assert!(fmod_res.files_to_sign[0]
        .final_target_path
        .replace('\\', "/")
        .ends_with("Frameworks/libfmod.dylib"));
}

#[test]
fn stage_l4_madeira_windows_pe_sets_requires_jit_no_p12() {
    let td = TempDir::new("l4");
    let win_raw = td.path.join("win_raw");
    fs::create_dir_all(&win_raw).unwrap();
    fs::write(win_raw.join("AwesomeGame.exe"), vec![b'M', b'Z', 0, 0]).unwrap();
    let staged = td.path.join("win_staged");
    let plan = base_plan("L4", ExecutionMode::X86Madeira, "windows_x86_64");
    let res = stage_game_for_ios(&win_raw, &staged, None, &plan).unwrap();

    assert!(!res.requires_p12_signing);
    assert!(res.requires_jit);
    assert_eq!(res.execution_mode, ExecutionMode::X86Madeira);
    assert!(res.files_to_sign.is_empty());

    let man: serde_json::Value =
        serde_json::from_str(&fs::read_to_string(staged.join("game_manifest.json")).unwrap()).unwrap();
    assert_eq!(man["win_root_rel"], "WinGame");
    assert_eq!(man["exe_name"], "AwesomeGame.exe");
    assert_eq!(man["requires_jit"], true);
}

#[test]
fn stage_l5_blocked_and_same_dir_rejected() {
    let td = TempDir::new("l5");
    let raw = td.path.join("raw");
    fs::create_dir_all(&raw).unwrap();

    let mut blocked = base_plan("L5", ExecutionMode::Blocked, "anti_cheat_blocked");
    blocked.block_reason = Some("EasyAntiCheat blocked".to_string());
    let err1 = stage_game_for_ios(&raw, &td.path.join("out"), None, &blocked).unwrap_err();
    assert!(err1.contains("EasyAntiCheat"));

    let l4 = base_plan("L4", ExecutionMode::X86Madeira, "windows_x86_64");
    let err2 = stage_game_for_ios(&raw, &raw, None, &l4).unwrap_err();
    assert!(err2.contains("must differ"));
}

// ---------- 2. Offline Steam Store & Owned Library Tests ----------

struct MockStoreHttp {
    response: Result<serde_json::Value, SteamError>,
}

impl StoreHttpTransport for MockStoreHttp {
    fn get_json<'a>(
        &'a self,
        _url: &'a str,
    ) -> StoreBoxFuture<'a, Result<serde_json::Value, SteamError>> {
        Box::pin(async move { self.response.clone() })
    }
}

#[test]
fn store_search_parses_results_offline_mock() {
    let mock = MockStoreHttp {
        response: Ok(json!({
            "total": 2,
            "items": [
                {
                    "id": 504230,
                    "name": "Celeste",
                    "tiny_image": "https://cdn.example/celeste.jpg",
                    "price": { "final": 1999 },
                    "platforms": { "windows": true, "mac": true, "linux": true }
                },
                {
                    "id": 1145360,
                    "name": "Hades",
                    "tiny_image": "https://cdn.example/hades.jpg",
                    "price": { "final": 0 },
                    "platforms": { "windows": true, "mac": true }
                }
            ]
        })),
    };

    let items = shared_runtime()
        .unwrap()
        .block_on(search_steam_store(&mock, "Celeste", 10))
        .unwrap();
    assert_eq!(items.len(), 2);
    assert_eq!(items[0].app_id, 504230);
    assert_eq!(items[0].price_text.as_deref(), Some("$19.99"));
    assert!(items[0].platforms.contains(&"macos".to_string()));
    assert_eq!(items[1].price_text.as_deref(), Some("Free"));
}

#[test]
fn store_owned_apps_parses_and_redacts_token_on_error() {
    let mock_ok = MockStoreHttp {
        response: Ok(json!({
            "response": {
                "game_count": 2,
                "games": [
                    { "appid": 413150, "name": "Stardew Valley", "img_icon_url": "abc123" },
                    { "appid": 504230, "name": "Celeste", "img_icon_url": "" }
                ]
            }
        })),
    };
    let sess = SteamSession {
        steam_id: 76561198000000123,
        account_name: "player".to_string(),
        refresh_token: "SECRET_REFRESH_TOKEN_XYZ".to_string(),
        access_token: "SECRET_ACCESS_TOKEN_999".to_string(),
        client_id: 1,
    };

    let owned = shared_runtime()
        .unwrap()
        .block_on(list_owned_steam_apps(&mock_ok, &sess))
        .unwrap();
    assert_eq!(owned.len(), 2);
    // Alphabetically sorted: Celeste before Stardew Valley
    assert_eq!(owned[0].name, "Celeste");
    assert_eq!(owned[1].name, "Stardew Valley");
    assert!(owned[1].icon_url.contains("abc123.jpg"));

    let mock_err = MockStoreHttp {
        response: Err(SteamError::Network(format!(
            "request failed with token={}",
            sess.access_token
        ))),
    };
    let err = shared_runtime()
        .unwrap()
        .block_on(list_owned_steam_apps(&mock_err, &sess))
        .unwrap_err()
        .to_string();
    assert!(!err.contains("SECRET_ACCESS_TOKEN_999"));
    assert!(err.contains("[REDACTED]"));
}

// ---------- 3. C FFI Staging & Store Boundary Tests ----------

#[test]
fn ffi_stage_game_for_ios_json_l1_and_null_guards() {
    let td = TempDir::new("ffi_stage");
    let raw = td.path.join("raw");
    fs::create_dir_all(raw.join("www")).unwrap();
    fs::write(raw.join("www/index.html"), b"<html></html>").unwrap();

    let staged = td.path.join("staged");
    let plan = base_plan("L1", ExecutionMode::ArmRepack, "rpgmaker");
    let plan_c = CString::new(serde_json::to_string(&plan).unwrap()).unwrap();
    let raw_c = CString::new(raw.to_str().unwrap()).unwrap();
    let staged_c = CString::new(staged.to_str().unwrap()).unwrap();

    unsafe {
        let p_null = machbox_stage_game_for_ios_json(
            std::ptr::null(),
            staged_c.as_ptr(),
            std::ptr::null(),
            plan_c.as_ptr(),
        );
        let s_null = CStr::from_ptr(p_null).to_str().unwrap().to_string();
        machbox_free_string(p_null);
        assert!(s_null.contains("\"ok\":false"));

        let p_ok = machbox_stage_game_for_ios_json(
            raw_c.as_ptr(),
            staged_c.as_ptr(),
            std::ptr::null(),
            plan_c.as_ptr(),
        );
        let s_ok = CStr::from_ptr(p_ok).to_str().unwrap().to_string();
        machbox_free_string(p_ok);
        let v: serde_json::Value = serde_json::from_str(&s_ok).unwrap();
        assert_eq!(v["ok"], true);
        assert_eq!(v["requires_p12_signing"], false);
        assert_eq!(v["tier"], "L1");
    }
}

#[test]
fn ffi_steam_search_and_owned_apps_invalid_inputs_safe() {
    unsafe {
        let p1 = machbox_steam_search_apps_json(std::ptr::null(), 10);
        let s1 = CStr::from_ptr(p1).to_str().unwrap().to_string();
        machbox_free_string(p1);
        assert!(s1.contains("\"ok\":false"));

        let empty_q = CString::new("   ").unwrap();
        let p2 = machbox_steam_search_apps_json(empty_q.as_ptr(), 10);
        let s2 = CStr::from_ptr(p2).to_str().unwrap().to_string();
        machbox_free_string(p2);
        assert!(s2.contains("\"ok\":false"));

        let bad_sess = CString::new("{invalid").unwrap();
        let p3 = machbox_steam_list_owned_apps_json(bad_sess.as_ptr(), 0);
        let s3 = CStr::from_ptr(p3).to_str().unwrap().to_string();
        machbox_free_string(p3);
        assert!(s3.contains("\"ok\":false"));
    }
}

#[test]
fn l2_fna_dllmap_xml_maps_fmod_fmodstudio_and_sdl2() {
    let xml = generate_fna_dllmap_xml("@rpath/libfmod.dylib", "@rpath/libfmodstudio.dylib");
    assert!(xml.contains("<configuration>"));
    assert!(xml.contains("dll=\"fmod64.dll\" target=\"@rpath/libfmod.dylib\""));
    assert!(xml.contains("dll=\"fmodstudio.dll\" target=\"@rpath/libfmodstudio.dylib\""));
    assert!(xml.contains("dll=\"SDL2.dll\" target=\"@rpath/libFNAHost.dylib\""));
}

#[test]
fn stage_l2_fna_with_fmod_dll_generates_dllmap_and_flags_missing_native() {
    let td = TempDir::new("l2_fmod_missing");
    let raw = td.path.join("raw");
    fs::create_dir_all(&raw).unwrap();
    fs::write(raw.join("Celeste.exe"), b"MZ").unwrap();
    fs::write(raw.join("FNA.dll"), b"MZ").unwrap();
    fs::write(raw.join("fmod.dll"), b"MZ").unwrap();
    fs::write(raw.join("fmodstudio.dll"), b"MZ").unwrap();

    let staged = td.path.join("staged");
    let mut plan = base_plan("L2", ExecutionMode::ArmRepack, "fna");
    plan.fmod_dependency = true;

    let res = stage_game_for_ios(&raw, &staged, None, &plan).expect("stage L2 missing fmod");
    assert!(res.missing_optional_natives.contains(&"libfmod.dylib".to_string()));
    assert!(res.missing_optional_natives.contains(&"libfmodstudio.dylib".to_string()));
    assert!(staged.join("fna_dllmap.config").is_file());
    assert!(staged.join("Mac/Contents/Resources/fna_dllmap.config").is_file());

    let man: serde_json::Value =
        serde_json::from_str(&fs::read_to_string(&res.manifest_path).unwrap()).unwrap();
    assert_eq!(man["fmod_dependency"], true);
    assert_eq!(man["dllmap_rel"], "Mac/Contents/Resources/fna_dllmap.config");
}

#[test]
fn stage_l2_fna_picks_up_sandbox_runners_fmod_arm64_for_new_inode_signing() {
    let td = TempDir::new("l2_fmod_sandbox");
    let docs = td.path.join("Documents");
    let raw = td.path.join("raw");
    let staged = docs.join("Games/celeste");
    let runners_fmod = docs.join("Runners/FMOD");
    fs::create_dir_all(&raw).unwrap();
    fs::create_dir_all(&runners_fmod).unwrap();

    fs::write(raw.join("Celeste.exe"), b"MZ").unwrap();
    fs::write(raw.join("fmod.dll"), b"MZ").unwrap();
    let fake_fmod = build_synthetic_arm64_macho(6, &["/usr/lib/libSystem.B.dylib"]);
    fs::write(runners_fmod.join("libfmod.dylib"), &fake_fmod).unwrap();

    let mut plan = base_plan("L2", ExecutionMode::ArmRepack, "fna");
    plan.fmod_dependency = true;

    let res = stage_game_for_ios(&raw, &staged, None, &plan).expect("stage L2 sandbox fmod");
    assert!(res.requires_p12_signing);
    assert!(res.missing_optional_natives.is_empty());
    assert_eq!(res.files_to_sign.len(), 1);
    assert!(res.files_to_sign[0].tmp_unsigned_path.contains(".signing_tmp_"));
    assert!(res.files_to_sign[0]
        .final_target_path
        .replace('\\', "/")
        .ends_with("Mac/Contents/Frameworks/libfmod.dylib"));
}

#[test]
fn aot_manifest_validation_succeeds_for_matching_sha256() {
    let td = TempDir::new("aot_valid");
    let game_dir = td.path.join("game");
    let dll_dir = game_dir.join("Mac/Contents/Resources/game");
    let aot_dir = game_dir.join("AOTCache");
    fs::create_dir_all(&dll_dir).unwrap();
    fs::create_dir_all(&aot_dir).unwrap();

    let dll_path = dll_dir.join("Celeste.exe");
    fs::write(&dll_path, b"MZ_VALID_ASSEMBLY_BYTES").unwrap();
    fs::write(aot_dir.join("Celeste.exe.aot.dylib"), b"FAKE_AOT").unwrap();

    let sha = sha256_file_hex(&dll_path).unwrap();
    let man = AotCacheManifest {
        schema_version: 1,
        entries: vec![AotCacheEntry {
            assembly_name: "Celeste.exe".to_string(),
            source_dll_rel: "Mac/Contents/Resources/game/Celeste.exe".to_string(),
            source_sha256: sha,
            aot_dylib_rel: "AOTCache/Celeste.exe.aot.dylib".to_string(),
            aot_symbol_name: "mono_aot_module_Celeste_info".to_string(),
            opt_level: 2,
            signed_team: "TEAM123".to_string(),
        }],
    };
    fs::write(
        aot_dir.join("aot_manifest.json"),
        serde_json::to_string_pretty(&man).unwrap(),
    )
    .unwrap();

    let v = validate_aot_cache_manifest(&game_dir);
    assert_eq!(v.valid_entries.len(), 1);
    assert!(v.stale_assemblies.is_empty());
}

#[test]
fn aot_manifest_validation_marks_modified_dll_as_stale() {
    let td = TempDir::new("aot_stale");
    let game_dir = td.path.join("game");
    let dll_dir = game_dir.join("Mac/Contents/Resources/game");
    let aot_dir = game_dir.join("AOTCache");
    fs::create_dir_all(&dll_dir).unwrap();
    fs::create_dir_all(&aot_dir).unwrap();

    let dll_path = dll_dir.join("Celeste.exe");
    fs::write(&dll_path, b"VERSION_1").unwrap();
    fs::write(aot_dir.join("Celeste.exe.aot.dylib"), b"FAKE_AOT").unwrap();

    let sha_v1 = sha256_file_hex(&dll_path).unwrap();
    let man = AotCacheManifest {
        schema_version: 1,
        entries: vec![AotCacheEntry {
            assembly_name: "Celeste.exe".to_string(),
            source_dll_rel: "Mac/Contents/Resources/game/Celeste.exe".to_string(),
            source_sha256: sha_v1,
            aot_dylib_rel: "AOTCache/Celeste.exe.aot.dylib".to_string(),
            aot_symbol_name: "mono_aot_module_Celeste_info".to_string(),
            opt_level: 2,
            signed_team: "TEAM123".to_string(),
        }],
    };
    fs::write(
        aot_dir.join("aot_manifest.json"),
        serde_json::to_string_pretty(&man).unwrap(),
    )
    .unwrap();

    // Mutate source .exe to simulate game update
    fs::write(&dll_path, b"VERSION_2_PATCHED").unwrap();
    let v = validate_aot_cache_manifest(&game_dir);
    assert!(v.valid_entries.is_empty());
    assert_eq!(v.stale_assemblies, vec!["Celeste.exe".to_string()]);
}

#[test]
fn stage_l0_rewrites_flattened_framework_rpath_deps() {
    let td = TempDir::new("stage_l0_fw_rpath");
    let raw_dir = td.path.join("raw");
    let contents = raw_dir.join("MockLove.app/Contents");
    let macos = contents.join("MacOS");
    let fw_ver = contents.join("Frameworks/love.framework/Versions/A");
    fs::create_dir_all(&macos).unwrap();
    fs::create_dir_all(&fw_ver).unwrap();

    fs::write(
        contents.join("Info.plist"),
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>love</string>
<key>CFBundleIdentifier</key><string>org.love2d.mock</string>
<key>CFBundleName</key><string>MockLove</string>
</dict></plist>"#,
    )
    .unwrap();

    let exe_path = macos.join("love");
    fs::write(
        &exe_path,
        build_synthetic_arm64_macho(
            2,
            &[
                "@rpath/love.framework/Versions/A/love",
                "/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation",
                "/usr/lib/libSystem.B.dylib",
            ],
        ),
    )
    .unwrap();

    let fw_bin = fw_ver.join("love");
    fs::write(
        &fw_bin,
        build_synthetic_arm64_macho(6, &["/usr/lib/libSystem.B.dylib"]),
    )
    .unwrap();

    let host_fw_dir = td.path.join("HostFrameworks");
    fs::create_dir_all(&host_fw_dir).unwrap();
    fs::write(host_fw_dir.join("libShim_AppKit.dylib"), b"stub").unwrap();

    let staged_dir = td.path.join("staged/mocklove");
    let plan = base_plan("L0", ExecutionMode::ArmNative, "macos_arm64_native");
    let res = stage_game_for_ios(&raw_dir, &staged_dir, Some(&host_fw_dir), &plan).unwrap();

    // Known iOS syslibs must not generate fake libGameShim stubs even without ios_sdk_index.txt.xz
    assert!(
        res.generated_shims.iter().all(|s| !s.contains("Foundation") && !s.contains("libSystem")),
        "unexpected syslib shims: {:?}",
        res.generated_shims
    );

    let main_item = res.files_to_sign.iter().find(|f| f.is_main_executable).unwrap();
    let deps = machbox_core::macho::get_dependents(Path::new(&main_item.tmp_unsigned_path)).unwrap();
    assert!(
        deps.iter().any(|d| d == "@rpath/love.framework/love"),
        "expected flattened framework rpath dep, got: {deps:?}"
    );
    assert!(
        !deps.iter().any(|d| d.contains("/Versions/")),
        "flattened framework dep still contained /Versions/: {deps:?}"
    );
}

#[test]
fn stage_l0_patches_love_framework_jit_warmup_loops() {
    let td = TempDir::new("stage_l0_love_nojit");
    let raw_dir = td.path.join("raw");
    let contents = raw_dir.join("MockBalatro.app/Contents");
    let macos = contents.join("MacOS");
    let fw_ver = contents.join("Frameworks/love.framework/Versions/A");
    fs::create_dir_all(&macos).unwrap();
    fs::create_dir_all(&fw_ver).unwrap();

    fs::write(
        contents.join("Info.plist"),
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>love</string>
<key>CFBundleIdentifier</key><string>com.mock.balatro</string>
<key>CFBundleName</key><string>MockBalatro</string>
</dict></plist>"#,
    )
    .unwrap();

    fs::write(
        macos.join("love"),
        build_synthetic_arm64_macho(2, &["/usr/lib/libSystem.B.dylib"]),
    )
    .unwrap();
    let mut fw_bytes = build_synthetic_arm64_macho(6, &["/usr/lib/libSystem.B.dylib"]);
    fw_bytes.extend_from_slice(b"for i=1, 100 do end\nfor i=1, 100 do end\n");
    fs::write(fw_ver.join("love"), &fw_bytes).unwrap();

    let host_fw_dir = td.path.join("HostFrameworks");
    fs::create_dir_all(&host_fw_dir).unwrap();
    fs::write(host_fw_dir.join("libShim_AppKit.dylib"), b"stub").unwrap();

    let staged_dir = td.path.join("staged/balatro");
    let plan = base_plan("L0", ExecutionMode::ArmNative, "macos_arm64_native");
    let res = stage_game_for_ios(&raw_dir, &staged_dir, Some(&host_fw_dir), &plan).unwrap();

    let love_fw_item = res
        .files_to_sign
        .iter()
        .find(|f| {
            f.final_target_path
                .replace('\\', "/")
                .ends_with("love.framework/love")
        })
        .unwrap();
    let patched = fs::read(&love_fw_item.tmp_unsigned_path).unwrap();
    assert!(!patched.windows(b"for i=1, 100 do end".len()).any(|w| w == b"for i=1, 100 do end"));
    assert!(patched.windows(b"jit.off()          ".len()).any(|w| w == b"jit.off()          "));
}
