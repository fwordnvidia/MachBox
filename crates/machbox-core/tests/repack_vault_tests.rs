use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};

use machbox_core::inspector::CompatIndex;
use machbox_core::macho::{CPU_TYPE_ARM64, LC_SEGMENT_64, MH_MAGIC_64};
use machbox_core::repack::{self, LocalRunnerPaths};
use machbox_core::save_vault;
use uuid::Uuid;
use zip::write::SimpleFileOptions;
use zip::{ZipArchive, ZipWriter};

fn temp_dir(prefix: &str) -> PathBuf {
    let p = std::env::temp_dir().join(format!("mb_rv_{prefix}_{}", Uuid::new_v4()));
    fs::create_dir_all(&p).unwrap();
    p
}

fn minimal_arm64_macho() -> Vec<u8> {
    let mut out = vec![0u8; 0x4000];
    out[0..4].copy_from_slice(&MH_MAGIC_64.to_le_bytes());
    out[4..8].copy_from_slice(&CPU_TYPE_ARM64.to_le_bytes());
    out[12..16].copy_from_slice(&2u32.to_le_bytes());
    out[16..20].copy_from_slice(&1u32.to_le_bytes());
    out[20..24].copy_from_slice(&72u32.to_le_bytes());
    out[32..36].copy_from_slice(&LC_SEGMENT_64.to_le_bytes());
    out[36..40].copy_from_slice(&72u32.to_le_bytes());
    out[40..46].copy_from_slice(b"__TEXT");
    out
}

fn minimal_dotnet_pe(il_only: bool) -> Vec<u8> {
    let pe_off = 0x80usize;
    let opt_sz = 240usize;
    let dd_off = pe_off + 24 + 112;
    let sec_off = pe_off + 24 + opt_sz;
    let mut data = vec![0u8; 0x2000];
    data[0..2].copy_from_slice(b"MZ");
    data[0x3C..0x40].copy_from_slice(&(pe_off as u32).to_le_bytes());
    data[pe_off..pe_off + 4].copy_from_slice(b"PE\x00\x00");
    data[pe_off + 4..pe_off + 6].copy_from_slice(&0x8664u16.to_le_bytes());
    data[pe_off + 6..pe_off + 8].copy_from_slice(&1u16.to_le_bytes());
    data[pe_off + 20..pe_off + 22].copy_from_slice(&(opt_sz as u16).to_le_bytes());
    data[pe_off + 24..pe_off + 26].copy_from_slice(&0x020Bu16.to_le_bytes());
    data[dd_off - 4..dd_off].copy_from_slice(&16u32.to_le_bytes());
    data[sec_off..sec_off + 6].copy_from_slice(b".rdata");
    data[sec_off + 8..sec_off + 12].copy_from_slice(&0x1000u32.to_le_bytes());
    data[sec_off + 12..sec_off + 16].copy_from_slice(&0x1000u32.to_le_bytes());
    data[sec_off + 16..sec_off + 20].copy_from_slice(&0x1000u32.to_le_bytes());
    data[sec_off + 20..sec_off + 24].copy_from_slice(&0x1000u32.to_le_bytes());
    data[dd_off + 14 * 8..dd_off + 14 * 8 + 4].copy_from_slice(&0x1100u32.to_le_bytes());
    data[dd_off + 14 * 8 + 4..dd_off + 14 * 8 + 8].copy_from_slice(&72u32.to_le_bytes());
    data[0x1100..0x1104].copy_from_slice(&72u32.to_le_bytes());
    data[0x1110..0x1114].copy_from_slice(&u32::from(il_only).to_le_bytes());
    data
}

fn make_zip_bytes(files: &[(&str, &[u8])]) -> Vec<u8> {
    let mut cur = std::io::Cursor::new(Vec::new());
    {
        let mut zf = ZipWriter::new(&mut cur);
        for &(name, data) in files {
            zf.start_file(name, SimpleFileOptions::default()).unwrap();
            zf.write_all(data).unwrap();
        }
        zf.finish().unwrap();
    }
    cur.into_inner()
}

#[test]
fn repack_rpgmaker_mv_and_mz_generates_manifest_and_strips_x86() {
    let tmp = temp_dir("repack_rm");
    let src = tmp.join("MyRPG");
    fs::create_dir_all(src.join("www/js")).unwrap();
    fs::write(src.join("www/index.html"), "<html></html>").unwrap();
    fs::write(src.join("www/js/rpg_core.js"), "// mv").unwrap();
    fs::write(src.join("www/nw.exe"), b"MZ").unwrap();

    let host = tmp.join("RpgMakerHost");
    fs::write(&host, minimal_arm64_macho()).unwrap();
    let out = tmp.join("OutMV.app");
    let runners = LocalRunnerPaths {
        rpgmaker_host: Some(host),
        ..Default::default()
    };
    let res = repack::repack_game_local(&src, &out, "auto", &runners, &CompatIndex::default()).unwrap();
    assert_eq!(res.engine, "rpgmaker_mv");
    assert!(out.join("Contents/Resources/www/index.html").is_file());
    assert!(!out.join("Contents/Resources/www/nw.exe").exists());
    assert!(res.manifest_path.is_file());
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn repack_love2d_injects_offline_luasteam_and_https() {
    let tmp = temp_dir("repack_love");
    let love_src = tmp.join("Balatro.love");
    fs::write(
        &love_src,
        make_zip_bytes(&[("main.lua", b"local s = require('luasteam')")]),
    )
    .unwrap();

    let runner = tmp.join("love.app");
    fs::create_dir_all(runner.join("Contents/MacOS")).unwrap();
    fs::create_dir_all(runner.join("Contents/Frameworks/love.framework")).unwrap();
    fs::write(runner.join("Contents/MacOS/love"), minimal_arm64_macho()).unwrap();
    fs::write(
        runner.join("Contents/Info.plist"),
        r#"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleExecutable</key><string>love</string></dict></plist>"#,
    )
    .unwrap();

    let out = tmp.join("OutLove.app");
    let runners = LocalRunnerPaths {
        love_app: Some(runner),
        ..Default::default()
    };
    let res = repack::repack_game_local(&love_src, &out, "love2d", &runners, &CompatIndex::default()).unwrap();
    assert_eq!(res.engine, "love2d");
    assert!(res.injected_shims.contains(&"luasteam.lua".to_string()));
    assert!(res.injected_shims.contains(&"https.lua".to_string()));
    let dst_love = out.join("Contents/Resources/Balatro.love");
    let zf = ZipArchive::new(File::open(&dst_love).unwrap()).unwrap();
    assert_eq!(zf.len(), 3);
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn repack_godot4_rebases_embedded_pck_and_injects_steam_stub() {
    let tmp = temp_dir("repack_godot4");
    let mut pck = Vec::new();
    pck.extend_from_slice(b"GDPC");
    pck.extend_from_slice(&2u32.to_le_bytes());
    pck.extend_from_slice(&4u32.to_le_bytes());
    pck.extend_from_slice(&3u32.to_le_bytes());
    pck.extend_from_slice(&0u32.to_le_bytes());
    pck.extend_from_slice(&0u32.to_le_bytes()); // flags
    pck.extend_from_slice(&200u64.to_le_bytes()); // file_base = 100 (offset) + 100
    pck.extend_from_slice(b"GodotSteam");

    let mut fused = vec![b'P'; 100];
    let pck_len = pck.len() as u64;
    fused.extend_from_slice(&pck);
    fused.extend_from_slice(&pck_len.to_le_bytes());
    fused.extend_from_slice(b"GDPC");
    let exe_src = tmp.join("Brotato.exe");
    fs::write(&exe_src, fused).unwrap();

    let runner = tmp.join("Godot.app");
    fs::create_dir_all(runner.join("Contents/MacOS")).unwrap();
    fs::write(runner.join("Contents/MacOS/Godot"), minimal_arm64_macho()).unwrap();
    fs::write(
        runner.join("Contents/Info.plist"),
        r#"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleExecutable</key><string>Godot</string></dict></plist>"#,
    )
    .unwrap();

    let out = tmp.join("OutGodot.app");
    let runners = LocalRunnerPaths {
        godot_app: Some(runner),
        ..Default::default()
    };
    let res = repack::repack_game_local(&exe_src, &out, "godot", &runners, &CompatIndex::default()).unwrap();
    assert_eq!(res.engine, "godot4");
    assert!(res.injected_shims.contains(&"_machbox_steam_stub.gd".to_string()));
    let dst_pck = fs::read(out.join("Contents/Resources/Godot.pck")).unwrap();
    let new_fbase = u64::from_le_bytes(dst_pck[24..32].try_into().unwrap());
    assert_eq!(new_fbase, 100);
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn repack_renpy_offline_payload_and_manifest() {
    let tmp = temp_dir("repack_renpy");
    let src = tmp.join("VN");
    fs::create_dir_all(src.join("game")).unwrap();
    fs::write(src.join("game/archive.rpa"), b"RPA-3.0").unwrap();
    fs::write(src.join("VN.exe"), b"MZ").unwrap();

    let out = tmp.join("OutVN");
    let res = repack::repack_game_local(&src, &out, "auto", &LocalRunnerPaths::default(), &CompatIndex::default()).unwrap();
    assert_eq!(res.engine, "renpy");
    assert!(out.join("game/archive.rpa").is_file());
    assert!(!out.join("game/VN.exe").exists());
    let man: serde_json::Value = serde_json::from_str(&fs::read_to_string(&res.manifest_path).unwrap()).unwrap();
    assert_eq!(man["tier"], "L1");
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn repack_gamemaker_vm_offline_manifest_and_strips_win_bins() {
    let tmp = temp_dir("repack_gm");
    let src = tmp.join("Undertale");
    fs::create_dir_all(&src).unwrap();
    let mut gm = Vec::new();
    let body = b"GEN8\x04\x00\x00\x00\x01\x00\x00\x00CODE\x08\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00";
    gm.extend_from_slice(b"FORM");
    gm.extend_from_slice(&(body.len() as u32).to_le_bytes());
    gm.extend_from_slice(body);
    fs::write(src.join("data.win"), gm).unwrap();
    fs::write(src.join("Game.exe"), b"MZ").unwrap();

    let out = tmp.join("OutGM");
    let res = repack::repack_game_local(&src, &out, "auto", &LocalRunnerPaths::default(), &CompatIndex::default()).unwrap();
    assert_eq!(res.engine, "gamemaker_vm");
    assert!(out.join("data.win").is_file());
    assert!(!out.join("Game.exe").exists());
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn repack_fna_offline_detects_fmod_into_manifest() {
    let tmp = temp_dir("repack_fna");
    let src = tmp.join("Celeste");
    fs::create_dir_all(&src).unwrap();
    fs::write(src.join("Celeste.exe"), minimal_dotnet_pe(true)).unwrap();
    fs::write(src.join("FNA.dll"), minimal_dotnet_pe(true)).unwrap();
    fs::write(src.join("fmodstudio.dll"), b"MZ").unwrap();

    let out = tmp.join("OutFNA");
    let res = repack::repack_game_local(&src, &out, "auto", &LocalRunnerPaths::default(), &CompatIndex::default()).unwrap();
    assert_eq!(res.engine, "fna");
    let fna_man: serde_json::Value = serde_json::from_str(&fs::read_to_string(out.join("fna_manifest.json")).unwrap()).unwrap();
    assert_eq!(fna_man["entry_assembly"], "Celeste.exe");
    assert_eq!(fna_man["fmod_dependency"], true);
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn save_vault_6_layer_guards_unclean_empty_zipslip_zero_and_shrink() {
    let tmp = temp_dir("sv_guards");
    let pc_dir = tmp.join("pc_save");
    fs::create_dir_all(&pc_dir).unwrap();
    fs::write(pc_dir.join("big.sav"), vec![0x42u8; 8192]).unwrap();

    // 1. Unclean exit
    let valid_zip = make_zip_bytes(&[("s.sav", &[1u8; 4096])]);
    let rep1 = save_vault::inspect_incoming_zip(&valid_zip, false, None);
    assert!(!rep1.blockers.is_empty());

    // 2. Empty bytes
    assert!(!save_vault::inspect_incoming_zip(&[], true, None).blockers.is_empty());

    // 3. All-zero payload
    let zero_zip = make_zip_bytes(&[("s.sav", &[0u8; 128])]);
    assert!(!save_vault::inspect_incoming_zip(&zero_zip, true, None).blockers.is_empty());

    // 4. Shrink guard (<35% of existing >4096 bytes)
    let small_zip = make_zip_bytes(&[("s.sav", &[7u8; 256])]);
    let rep_shrink = save_vault::inspect_incoming_zip(&small_zip, true, Some(&pc_dir));
    assert!(!rep_shrink.blockers.is_empty());

    // 5. Zip-slip
    let slip_zip = make_zip_bytes(&[("../evil.sav", b"abc")]);
    assert!(!save_vault::inspect_incoming_zip(&slip_zip, true, None).blockers.is_empty());

    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn save_vault_snapshot_lock_and_rolling_prune() {
    let tmp = temp_dir("sv_prune");
    let vault = tmp.join("vault");
    let save_dir = tmp.join("saves");
    fs::create_dir_all(&save_dir).unwrap();

    for i in 0..5 {
        fs::write(save_dir.join("slot.sav"), format!("state_{i}").as_bytes()).unwrap();
        let snap = save_vault::create_snapshot_in_vault(
            &vault,
            "balatro",
            &save_dir,
            "manual",
            "pc",
            None,
            &format!("n{i}"),
            3,
        )
        .unwrap();
        if i == 0 {
            assert!(snap.locked, "first snapshot auto-locks");
        }
    }
    let snaps = save_vault::list_snapshots_in_vault(&vault, "balatro");
    assert_eq!(snaps.len(), 3);
    assert!(snaps.iter().any(|s| s.note == "n0" && s.locked));
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn save_vault_rollback_verifies_sha256_and_creates_undo_snapshot() {
    let tmp = temp_dir("sv_rollback");
    let vault = tmp.join("vault");
    let save_dir = tmp.join("saves");
    fs::create_dir_all(&save_dir).unwrap();
    fs::write(save_dir.join("slot.sav"), b"DAY_1_DATA").unwrap();

    let s1 = save_vault::create_snapshot_in_vault(&vault, "stardew", &save_dir, "manual", "pc", Some(true), "day1", 10).unwrap();
    fs::write(save_dir.join("slot.sav"), b"DAY_2_CORRUPT").unwrap();

    let rb = save_vault::rollback_to_snapshot_in_vault(&vault, "stardew", &s1.id, &save_dir, 10).unwrap();
    assert!(rb.ok);
    assert!(!rb.undo_snapshot.is_empty());
    assert_eq!(fs::read(save_dir.join("slot.sav")).unwrap(), b"DAY_1_DATA");

    // Corrupt snapshot zip -> SHA-256 verification must block rollback
    let snap_zip = save_vault::game_vault_dir(&vault, "stardew")
        .join("snapshots")
        .join(&s1.zip_name);
    fs::write(&snap_zip, b"CORRUPTED_ZIP").unwrap();
    let err = save_vault::rollback_to_snapshot_in_vault(&vault, "stardew", &s1.id, &save_dir, 10).unwrap_err();
    assert!(err.contains("SHA-256"));
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn save_vault_apply_staged_respects_pc_readonly_and_blockers() {
    let tmp = temp_dir("sv_stage");
    let vault = tmp.join("vault");
    let save_dir = tmp.join("saves");
    fs::create_dir_all(&save_dir).unwrap();
    fs::write(save_dir.join("slot.sav"), b"ORIG_SAVE").unwrap();

    let incoming = make_zip_bytes(&[("slot.sav", b"NEW_MOBILE_SAVE")]);
    save_vault::stage_incoming_zip_in_vault(&vault, "hades", &incoming, "ios", true, Some(&save_dir)).unwrap();
    let err_ro = save_vault::apply_staged_in_vault(&vault, "hades", &save_dir, "pc_readonly", 10, false).unwrap_err();
    assert!(err_ro.contains("只读"));

    let undo = save_vault::apply_staged_in_vault(&vault, "hades", &save_dir, "safe_confirm", 10, false).unwrap();
    assert!(!undo.is_empty());
    assert_eq!(fs::read(save_dir.join("slot.sav")).unwrap(), b"NEW_MOBILE_SAVE");

    // Unclean exit blocker blocks apply unless forced
    let bad = make_zip_bytes(&[("slot.sav", b"UNCLEAN")]);
    let st = save_vault::stage_incoming_zip_in_vault(&vault, "hades", &bad, "ios", false, Some(&save_dir)).unwrap();
    assert!(!st.blockers.is_empty());
    assert!(save_vault::apply_staged_in_vault(&vault, "hades", &save_dir, "safe_confirm", 10, false).is_err());
    let _ = Path::new(&st.zip_path);
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn wine_prefix_collection_excludes_system_and_captures_user_saves() {
    let tmp = temp_dir("wine_collect");
    let prefix = tmp.join("pfx");
    fs::create_dir_all(prefix.join("drive_c/windows/system32")).unwrap();
    fs::create_dir_all(prefix.join("drive_c/Program Files/TestGame")).unwrap();
    fs::create_dir_all(prefix.join("drive_c/Program Files (x86)/Common")).unwrap();
    fs::create_dir_all(prefix.join("drive_c/users/steamuser/AppData/Roaming/TestGame")).unwrap();
    fs::create_dir_all(prefix.join("drive_c/users/steamuser/Documents/My Games/TestGame")).unwrap();
    fs::create_dir_all(prefix.join("drive_c/users/steamuser/AppData/Local/CrashDumps")).unwrap();

    fs::write(prefix.join("drive_c/windows/system32/kernel32.dll"), b"MZ_FAKE_SYS").unwrap();
    fs::write(prefix.join("drive_c/Program Files/TestGame/game.exe"), b"MZ_FAKE_EXE").unwrap();
    fs::write(prefix.join("drive_c/Program Files (x86)/Common/helper.dll"), b"MZ_FAKE_DLL").unwrap();
    fs::write(prefix.join("drive_c/users/steamuser/AppData/Roaming/TestGame/save1.dat"), b"USER_SAVE_1").unwrap();
    fs::write(prefix.join("drive_c/users/steamuser/Documents/My Games/TestGame/slot0.sav"), b"USER_SAVE_2").unwrap();
    fs::write(prefix.join("drive_c/users/steamuser/AppData/Local/CrashDumps/dump.dmp"), b"CRASH_LOG").unwrap();

    let col = save_vault::collect_wine_prefix_saves(&prefix);
    assert_eq!(col.files.len(), 2);
    assert!(col.files.iter().any(|f| f.ends_with("save1.dat")));
    assert!(col.files.iter().any(|f| f.ends_with("slot0.sav")));
    assert_eq!(col.file_count, 2);
    assert!(col.non_zero_bytes > 0);

    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn wine_prefix_snapshot_creation_and_empty_device_overwrite_blocked() {
    let tmp = temp_dir("wine_sync_block");
    let vault = tmp.join("vault");
    let desktop_pfx = tmp.join("desktop_pfx");
    let fresh_device_pfx = tmp.join("device_pfx");

    fs::create_dir_all(desktop_pfx.join("drive_c/users/steamuser/AppData/Roaming/GameA")).unwrap();
    fs::write(
        desktop_pfx.join("drive_c/users/steamuser/AppData/Roaming/GameA/progress.json"),
        br#"{"level":12,"gold":999}"#,
    )
    .unwrap();
    // Fresh Wine prefix has system dir only, 0 user save files
    fs::create_dir_all(fresh_device_pfx.join("drive_c/windows/system32")).unwrap();
    fs::write(fresh_device_pfx.join("drive_c/windows/system32/ntdll.dll"), b"SYSTEM").unwrap();

    let snap = save_vault::create_wine_prefix_snapshot_in_vault(
        &vault,
        "game_a",
        &desktop_pfx,
        "cold_backup",
        "desktop",
        Some(true),
        "history",
        10,
    )
    .unwrap();
    assert_eq!(snap.file_count, 1);

    let device_ep = save_vault::scan_endpoint_state(&fresh_device_pfx, true, "ios", "x86_madeira", true);
    let desktop_ep = save_vault::scan_endpoint_state(&desktop_pfx, true, "desktop", "arm_or_pc", true);
    let plan = save_vault::plan_bidirectional_sync(&device_ep, &desktop_ep, None);
    assert_eq!(plan.decision, save_vault::SyncDecision::PushDesktopToDevice);
    assert!(!plan.blockers.is_empty());

    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn bidirectional_sync_detects_pull_up_to_date_and_conflict() {
    let tmp = temp_dir("sync_matrix");
    let dev_dir = tmp.join("dev");
    let dsk_dir = tmp.join("dsk");
    fs::create_dir_all(&dev_dir).unwrap();
    fs::create_dir_all(&dsk_dir).unwrap();

    fs::write(dev_dir.join("save.bin"), b"STATE_V1_DEVICE").unwrap();
    fs::write(dsk_dir.join("save.bin"), b"STATE_V1_DEVICE").unwrap();

    let dev1 = save_vault::scan_endpoint_state(&dev_dir, false, "ios", "arm_repack", true);
    let dsk1 = save_vault::scan_endpoint_state(&dsk_dir, false, "desktop", "pc", true);
    let base_sha = dev1.tree_sha256.clone();

    let up = save_vault::plan_bidirectional_sync(&dev1, &dsk1, Some(&base_sha));
    assert_eq!(up.decision, save_vault::SyncDecision::UpToDate);

    // Only device advances
    fs::write(dev_dir.join("save.bin"), b"STATE_V2_FROM_IOS").unwrap();
    let dev2 = save_vault::scan_endpoint_state(&dev_dir, false, "ios", "arm_repack", true);
    let pull = save_vault::plan_bidirectional_sync(&dev2, &dsk1, Some(&base_sha));
    assert_eq!(pull.decision, save_vault::SyncDecision::PullDeviceToDesktop);

    // Desktop also advances differently -> conflict
    fs::write(dsk_dir.join("save.bin"), b"STATE_V2_FROM_PC").unwrap();
    let dsk2 = save_vault::scan_endpoint_state(&dsk_dir, false, "desktop", "pc", true);
    let conflict = save_vault::plan_bidirectional_sync(&dev2, &dsk2, Some(&base_sha));
    assert_eq!(conflict.decision, save_vault::SyncDecision::ConflictRequiresResolution);

    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn save_vault_rejects_zero_byte_truncated_save_preserving_existing_cold_snapshot() {
    let tmp = temp_dir("sv_zero_byte_guard");
    let vault = tmp.join("vault");
    let save_dir = tmp.join("saves");
    fs::create_dir_all(&save_dir).unwrap();
    fs::write(save_dir.join("slot1.sav"), b"VALID_GAME_SAVE_DATA_1234").unwrap();

    let s1 = save_vault::create_snapshot_in_vault(
        &vault,
        "hollow",
        &save_dir,
        "manual",
        "ios",
        Some(true),
        "good save",
        10,
    )
    .unwrap();
    assert_eq!(s1.file_count, 1);
    assert!(s1.total_bytes > 0);

    // Crash truncates slot1.sav to 0 bytes (file exists, 0 bytes total)
    fs::write(save_dir.join("slot1.sav"), b"").unwrap();
    let err = save_vault::create_snapshot_in_vault(
        &vault,
        "hollow",
        &save_dir,
        "crash_empty",
        "ios",
        None,
        "empty save",
        10,
    )
    .unwrap_err();
    assert!(err.contains("为空"), "unexpected err: {err}");

    let snaps = save_vault::list_snapshots_in_vault(&vault, "hollow");
    assert_eq!(snaps.len(), 1);
    assert_eq!(snaps[0].id, s1.id);

    let _ = fs::remove_dir_all(&tmp);
}
