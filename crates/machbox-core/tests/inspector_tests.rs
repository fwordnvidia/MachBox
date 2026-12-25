use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};

use machbox_core::inspector::{
    self, CompatIndex, ExecutionMode, BADGE_BLUE_REPACK, BADGE_GRAY_BLOCKED, BADGE_GREEN_NATIVE,
    BADGE_GREEN_REPACK, BADGE_RED_MADEIRA, BADGE_YELLOW_JIT,
};
use machbox_core::macho::{
    self, CPU_TYPE_ARM64, CPU_TYPE_X86_64, FAT_MAGIC, LC_LOAD_DYLIB, LC_SEGMENT_64, MH_MAGIC_64,
};
use uuid::Uuid;
use zip::write::SimpleFileOptions;
use zip::ZipWriter;

fn temp_dir(prefix: &str) -> PathBuf {
    let p = std::env::temp_dir().join(format!("mb_insp_{prefix}_{}", Uuid::new_v4()));
    fs::create_dir_all(&p).unwrap();
    p
}

fn minimal_macho_with_deps(cputype: u32, deps: &[&str]) -> Vec<u8> {
    let mut cmds = Vec::new();
    // __TEXT
    let mut txt = Vec::new();
    txt.extend_from_slice(&LC_SEGMENT_64.to_le_bytes());
    txt.extend_from_slice(&72u32.to_le_bytes());
    let mut seg = [0u8; 16];
    seg[..6].copy_from_slice(b"__TEXT");
    txt.extend_from_slice(&seg);
    txt.extend_from_slice(&0u64.to_le_bytes());
    txt.extend_from_slice(&0x4000u64.to_le_bytes());
    txt.extend_from_slice(&0u64.to_le_bytes());
    txt.extend_from_slice(&0x4000u64.to_le_bytes());
    txt.extend_from_slice(&5u32.to_le_bytes());
    txt.extend_from_slice(&5u32.to_le_bytes());
    txt.extend_from_slice(&0u32.to_le_bytes());
    txt.extend_from_slice(&0u32.to_le_bytes());
    cmds.push(txt);
    for d in deps {
        cmds.push(macho::pack_dylib_cmd(LC_LOAD_DYLIB, d, 2, 0x10000, 0x10000));
    }
    let sizeofcmds: usize = cmds.iter().map(|c| c.len()).sum();
    let mut out = vec![0u8; 0x4000];
    out[0..4].copy_from_slice(&MH_MAGIC_64.to_le_bytes());
    out[4..8].copy_from_slice(&cputype.to_le_bytes());
    out[12..16].copy_from_slice(&2u32.to_le_bytes());
    out[16..20].copy_from_slice(&(cmds.len() as u32).to_le_bytes());
    out[20..24].copy_from_slice(&(sizeofcmds as u32).to_le_bytes());
    let mut cur = 32;
    for c in cmds {
        out[cur..cur + c.len()].copy_from_slice(&c);
        cur += c.len();
    }
    out
}

fn wrap_fat(slices: &[(u32, &[u8])]) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(&FAT_MAGIC.to_be_bytes());
    out.extend_from_slice(&(slices.len() as u32).to_be_bytes());
    let mut off = 0x4000usize;
    let mut offs = Vec::new();
    for &(_, b) in slices {
        offs.push(off);
        off += (b.len() + 0x3FFF) / 0x4000 * 0x4000;
    }
    for (i, &(ct, b)) in slices.iter().enumerate() {
        out.extend_from_slice(&ct.to_be_bytes());
        out.extend_from_slice(&0u32.to_be_bytes());
        out.extend_from_slice(&(offs[i] as u32).to_be_bytes());
        out.extend_from_slice(&(b.len() as u32).to_be_bytes());
        out.extend_from_slice(&14u32.to_be_bytes());
    }
    out.resize(off, 0);
    for (i, &(_, b)) in slices.iter().enumerate() {
        out[offs[i]..offs[i] + b.len()].copy_from_slice(b);
    }
    out
}

fn make_mac_app(dir: &Path, app_name: &str, exe_name: &str, bin_bytes: &[u8]) -> PathBuf {
    let app = dir.join(app_name);
    let macos = app.join("Contents/MacOS");
    fs::create_dir_all(&macos).unwrap();
    fs::write(macos.join(exe_name), bin_bytes).unwrap();
    let plist = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>{exe_name}</string>
  <key>CFBundleIdentifier</key><string>com.test.{exe_name}</string>
</dict></plist>"#
    );
    fs::write(app.join("Contents/Info.plist"), plist).unwrap();
    app
}

/// Builds a minimal valid Windows PE32+ (`x86_64`) binary with optional CLR (.NET)
/// header, import DLL names, and custom section name (e.g. `.denuvo`).
fn build_minimal_pe(
    machine: u16,
    dotnet_il_only: Option<bool>,
    import_dlls: &[&str],
    extra_section: Option<&str>,
) -> Vec<u8> {
    let pe_off = 0x80usize;
    let nsec: u16 = if extra_section.is_some() { 2 } else { 1 };
    let opt_sz = 240usize; // PE32+ standard optional header with 16 data dirs
    let dd_off = pe_off + 24 + 112;
    let sec_off = pe_off + 24 + opt_sz;

    let mut data = vec![0u8; 0x2000];
    data[0..2].copy_from_slice(b"MZ");
    data[0x3C..0x40].copy_from_slice(&(pe_off as u32).to_le_bytes());
    data[pe_off..pe_off + 4].copy_from_slice(b"PE\x00\x00");
    data[pe_off + 4..pe_off + 6].copy_from_slice(&machine.to_le_bytes());
    data[pe_off + 6..pe_off + 8].copy_from_slice(&nsec.to_le_bytes());
    data[pe_off + 20..pe_off + 22].copy_from_slice(&(opt_sz as u16).to_le_bytes());

    let opt_off = pe_off + 24;
    data[opt_off..opt_off + 2].copy_from_slice(&0x020Bu16.to_le_bytes()); // PE32+
    data[dd_off - 4..dd_off].copy_from_slice(&16u32.to_le_bytes()); // NumberOfRvaAndSizes

    // Section 1: .rdata mapped RVA 0x1000 -> FileOffset 0x1000, size 0x1000
    data[sec_off..sec_off + 6].copy_from_slice(b".rdata");
    data[sec_off + 8..sec_off + 12].copy_from_slice(&0x1000u32.to_le_bytes());
    data[sec_off + 12..sec_off + 16].copy_from_slice(&0x1000u32.to_le_bytes());
    data[sec_off + 16..sec_off + 20].copy_from_slice(&0x1000u32.to_le_bytes());
    data[sec_off + 20..sec_off + 24].copy_from_slice(&0x1000u32.to_le_bytes());
    data[sec_off + 36..sec_off + 40].copy_from_slice(&0x40000040u32.to_le_bytes());

    if let Some(sname) = extra_section {
        let s2 = sec_off + 40;
        let sb = sname.as_bytes();
        let l = sb.len().min(8);
        data[s2..s2 + l].copy_from_slice(&sb[..l]);
        data[s2 + 8..s2 + 12].copy_from_slice(&0x100u32.to_le_bytes());
        data[s2 + 12..s2 + 16].copy_from_slice(&0x2000u32.to_le_bytes());
        data[s2 + 16..s2 + 20].copy_from_slice(&0x100u32.to_le_bytes());
        data[s2 + 20..s2 + 24].copy_from_slice(&0x1F00u32.to_le_bytes());
        data[s2 + 36..s2 + 40].copy_from_slice(&0x60000020u32.to_le_bytes());
    }

    if let Some(il_only) = dotnet_il_only {
        // Put CLR header at RVA/FileOffset 0x1100
        let clr_rva = 0x1100u32;
        data[dd_off + 14 * 8..dd_off + 14 * 8 + 4].copy_from_slice(&clr_rva.to_le_bytes());
        data[dd_off + 14 * 8 + 4..dd_off + 14 * 8 + 8].copy_from_slice(&72u32.to_le_bytes());
        let flags = if il_only { 1u32 } else { 0u32 };
        data[0x1100..0x1104].copy_from_slice(&72u32.to_le_bytes());
        data[0x1110..0x1114].copy_from_slice(&flags.to_le_bytes());
    }

    if !import_dlls.is_empty() {
        let imp_rva = 0x1200u32;
        let imp_sz = ((import_dlls.len() + 1) * 20) as u32;
        data[dd_off + 1 * 8..dd_off + 1 * 8 + 4].copy_from_slice(&imp_rva.to_le_bytes());
        data[dd_off + 1 * 8 + 4..dd_off + 1 * 8 + 8].copy_from_slice(&imp_sz.to_le_bytes());
        let mut str_cursor = 0x1500usize;
        for (i, dll) in import_dlls.iter().enumerate() {
            let desc = 0x1200 + i * 20;
            data[desc..desc + 4].copy_from_slice(&0x1400u32.to_le_bytes());
            data[desc + 12..desc + 16].copy_from_slice(&(str_cursor as u32).to_le_bytes());
            let b = dll.as_bytes();
            data[str_cursor..str_cursor + b.len()].copy_from_slice(b);
            data[str_cursor + b.len()] = 0;
            str_cursor += b.len() + 1;
        }
    }

    data
}

fn make_godot_pck(maj: u32, min: u32, pat: u32) -> Vec<u8> {
    let mut b = Vec::new();
    b.extend_from_slice(b"GDPC");
    b.extend_from_slice(&2u32.to_le_bytes());
    b.extend_from_slice(&maj.to_le_bytes());
    b.extend_from_slice(&min.to_le_bytes());
    b.extend_from_slice(&pat.to_le_bytes());
    b.extend_from_slice(&[0u8; 16]);
    b
}

fn make_gamemaker_form(has_code: bool) -> Vec<u8> {
    let mut body = Vec::new();
    body.extend_from_slice(b"GEN8");
    body.extend_from_slice(&4u32.to_le_bytes());
    body.extend_from_slice(&1u32.to_le_bytes());
    if has_code {
        body.extend_from_slice(b"CODE");
        body.extend_from_slice(&8u32.to_le_bytes());
        body.extend_from_slice(&1u32.to_le_bytes());
        body.extend_from_slice(&0u32.to_le_bytes());
    }
    let mut out = Vec::new();
    out.extend_from_slice(b"FORM");
    out.extend_from_slice(&(body.len() as u32).to_le_bytes());
    out.extend_from_slice(&body);
    out
}

#[test]
fn l0_native_arm64_metal_sets_green_native_and_p12_resign() {
    let tmp = temp_dir("l0_metal");
    let bin = minimal_macho_with_deps(
        CPU_TYPE_ARM64,
        &["/System/Library/Frameworks/Metal.framework/Versions/A/Metal"],
    );
    let app = make_mac_app(&tmp, "Balatro.app", "Balatro", &bin);
    let res = inspector::inspect_installed_game(&app, None, &CompatIndex::default());
    assert_eq!(res.tier, "L0");
    assert_eq!(res.badge, BADGE_GREEN_NATIVE);
    assert_eq!(res.execution_mode, ExecutionMode::ArmNative);
    assert!(res.requires_p12_resign);
    assert!(!res.requires_jit);
    assert_eq!(res.gfx_api, "metal");
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn l0_fat_universal_unity_il2cpp_arm64_mac() {
    let tmp = temp_dir("l0_unity_il2cpp");
    let fat = wrap_fat(&[
        (CPU_TYPE_X86_64, &minimal_macho_with_deps(CPU_TYPE_X86_64, &[])),
        (
            CPU_TYPE_ARM64,
            &minimal_macho_with_deps(
                CPU_TYPE_ARM64,
                &["/System/Library/Frameworks/Metal.framework/Versions/A/Metal"],
            ),
        ),
    ]);
    let app = make_mac_app(&tmp, "UnityIL2CPP.app", "UnityGame", &fat);
    fs::create_dir_all(app.join("Contents/Frameworks")).unwrap();
    fs::write(
        app.join("Contents/Frameworks/GameAssembly.dylib"),
        minimal_macho_with_deps(CPU_TYPE_ARM64, &[]),
    )
    .unwrap();

    let res = inspector::inspect_installed_game(&app, None, &CompatIndex::default());
    assert_eq!(res.tier, "L0");
    assert_eq!(res.badge, BADGE_GREEN_NATIVE);
    assert_eq!(res.execution_mode, ExecutionMode::ArmNative);
    assert_eq!(res.engine, "unity_il2cpp");
    assert!(res.requires_p12_resign);
    assert!(!res.requires_jit);
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn l0_native_arm64_unity_mono_mac() {
    let tmp = temp_dir("l0_unity_mono");
    let app = make_mac_app(
        &tmp,
        "UnityMono.app",
        "UnityMonoGame",
        &minimal_macho_with_deps(
            CPU_TYPE_ARM64,
            &["/System/Library/Frameworks/Metal.framework/Versions/A/Metal"],
        ),
    );
    let managed = app.join("Contents/Resources/Data/Managed");
    fs::create_dir_all(&managed).unwrap();
    fs::write(managed.join("Assembly-CSharp.dll"), build_minimal_pe(0x8664, Some(true), &[], None)).unwrap();

    let res = inspector::inspect_installed_game(&app, None, &CompatIndex::default());
    assert_eq!(res.tier, "L0");
    assert_eq!(res.badge, BADGE_GREEN_NATIVE);
    assert_eq!(res.execution_mode, ExecutionMode::ArmNative);
    assert_eq!(res.engine, "unity_mono");
    assert!(res.requires_p12_resign);
    assert!(!res.requires_jit);
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn l1_love2d_archive_and_fused_exe() {
    let tmp = temp_dir("l1_love");
    let love_p = tmp.join("game.love");
    {
        let mut zf = ZipWriter::new(File::create(&love_p).unwrap());
        zf.start_file("main.lua", SimpleFileOptions::default()).unwrap();
        zf.write_all(b"function love.draw() end").unwrap();
        zf.finish().unwrap();
    }
    let res = inspector::inspect_installed_game(&tmp, None, &CompatIndex::default());
    assert_eq!(res.tier, "L1");
    assert_eq!(res.badge, BADGE_GREEN_REPACK);
    assert_eq!(res.execution_mode, ExecutionMode::ArmRepack);
    assert_eq!(res.repack_engine, "love2d");
    assert!(!res.requires_p12_resign);
    assert!(!res.requires_jit);
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn l1_godot3_and_godot4_pck_and_fused_exe() {
    let tmp = temp_dir("l1_godot");
    fs::write(tmp.join("game.pck"), make_godot_pck(4, 3, 0)).unwrap();
    let res = inspector::inspect_installed_game(&tmp, None, &CompatIndex::default());
    assert_eq!(res.tier, "L1");
    assert_eq!(res.badge, BADGE_GREEN_REPACK);
    assert_eq!(res.execution_mode, ExecutionMode::ArmRepack);
    assert_eq!(res.engine, "godot4");
    assert_eq!(res.engine_version, "4.3.0");
    assert_eq!(res.repack_engine, "godot");
    assert!(!res.requires_jit);

    let tmp3 = temp_dir("l1_godot3_fused");
    let mut fused = build_minimal_pe(0x8664, None, &[], None);
    let pck = make_godot_pck(3, 5, 3);
    let pck_sz = pck.len() as u64;
    fused.extend_from_slice(&pck);
    fused.extend_from_slice(&pck_sz.to_le_bytes());
    fused.extend_from_slice(b"GDPC");
    fs::write(tmp3.join("Game.exe"), fused).unwrap();
    let res3 = inspector::inspect_installed_game(&tmp3, None, &CompatIndex::default());
    assert_eq!(res3.tier, "L1");
    assert_eq!(res3.engine, "godot3");
    assert_eq!(res3.gfx_api, "opengl");
    let _ = fs::remove_dir_all(&tmp);
    let _ = fs::remove_dir_all(&tmp3);
}

#[test]
fn l1_rpgmaker_mv_and_mz() {
    let tmp_mv = temp_dir("l1_rm_mv");
    fs::create_dir_all(tmp_mv.join("www/js")).unwrap();
    fs::write(tmp_mv.join("www/package.json"), r#"{"name":"mv"}"#).unwrap();
    let res_mv = inspector::inspect_installed_game(&tmp_mv, None, &CompatIndex::default());
    assert_eq!(res_mv.tier, "L1");
    assert_eq!(res_mv.badge, BADGE_GREEN_REPACK);
    assert_eq!(res_mv.execution_mode, ExecutionMode::ArmRepack);
    assert_eq!(res_mv.engine, "rpgmaker_mv");

    let tmp_mz = temp_dir("l1_rm_mz");
    fs::create_dir_all(tmp_mz.join("js")).unwrap();
    fs::write(tmp_mz.join("js/rmmz_core.js"), "// mz").unwrap();
    let res_mz = inspector::inspect_installed_game(&tmp_mz, None, &CompatIndex::default());
    assert_eq!(res_mz.tier, "L1");
    assert_eq!(res_mz.engine, "rpgmaker_mz");
    assert_eq!(res_mz.repack_engine, "rpgmaker");

    let _ = fs::remove_dir_all(&tmp_mv);
    let _ = fs::remove_dir_all(&tmp_mz);
}

#[test]
fn l1_renpy_rpa_and_rpyb() {
    let tmp = temp_dir("l1_renpy");
    fs::create_dir_all(tmp.join("game")).unwrap();
    fs::write(tmp.join("game/archive.rpa"), b"RPA-3.0 0000000000000000 00000000\n").unwrap();
    fs::write(tmp.join("game/script.rpyb"), b"renpy").unwrap();

    let res = inspector::inspect_installed_game(&tmp, None, &CompatIndex::default());
    assert_eq!(res.tier, "L1");
    assert_eq!(res.badge, BADGE_GREEN_REPACK);
    assert_eq!(res.execution_mode, ExecutionMode::ArmRepack);
    assert_eq!(res.engine, "renpy");
    assert_eq!(res.repack_engine, "renpy");
    assert!(!res.requires_p12_resign);
    assert!(!res.requires_jit);
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn l2_fna_monogame_pure_il_and_fmod_dll_detection() {
    let tmp = temp_dir("l2_fna_fmod");
    fs::write(tmp.join("Celeste.exe"), build_minimal_pe(0x014C, Some(true), &[], None)).unwrap();
    fs::write(tmp.join("FNA.dll"), build_minimal_pe(0x014C, Some(true), &[], None)).unwrap();
    fs::write(tmp.join("fmodstudio.dll"), build_minimal_pe(0x8664, None, &[], None)).unwrap();
    fs::write(tmp.join("fmod.dll"), build_minimal_pe(0x8664, None, &[], None)).unwrap();

    let res = inspector::inspect_installed_game(&tmp, None, &CompatIndex::default());
    assert_eq!(res.tier, "L2");
    assert_eq!(res.badge, BADGE_BLUE_REPACK);
    assert_eq!(res.execution_mode, ExecutionMode::ArmRepack);
    assert_eq!(res.engine, "fna_monogame");
    assert!(res.fmod_dependency);
    assert!(res.fmod_libs.iter().any(|f| f == "fmod.dll"));
    assert!(res.fmod_libs.iter().any(|f| f == "fmodstudio.dll"));
    assert!(!res.requires_jit);
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn l2_pure_dotnet_il_via_pe_clr_header_and_pe_import_fmod() {
    let tmp = temp_dir("l2_dotnet_pe");
    fs::write(
        tmp.join("MyManagedGame.exe"),
        build_minimal_pe(0x8664, Some(true), &["fmod64.dll"], None),
    )
    .unwrap();

    let res = inspector::inspect_installed_game(&tmp, None, &CompatIndex::default());
    assert_eq!(res.tier, "L2");
    assert_eq!(res.badge, BADGE_BLUE_REPACK);
    assert_eq!(res.engine, "dotnet_il");
    assert!(res.fmod_dependency);
    assert_eq!(res.fmod_libs, vec!["fmod64.dll"]);
    assert!(!res.requires_jit);
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn l2_gamemaker_vm_gen8_with_code_chunk() {
    let tmp = temp_dir("l2_gm_vm");
    fs::write(tmp.join("data.win"), make_gamemaker_form(true)).unwrap();
    let res = inspector::inspect_installed_game(&tmp, None, &CompatIndex::default());
    assert_eq!(res.tier, "L2");
    assert_eq!(res.badge, BADGE_BLUE_REPACK);
    assert_eq!(res.execution_mode, ExecutionMode::ArmRepack);
    assert_eq!(res.engine, "gamemaker_vm");
    assert_eq!(res.repack_engine, "gamemaker_vm");
    assert!(!res.requires_jit);
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn l3_gamemaker_yyc_without_code_chunk() {
    let tmp = temp_dir("l3_gm_yyc");
    fs::write(tmp.join("data.win"), make_gamemaker_form(false)).unwrap();
    let res = inspector::inspect_installed_game(&tmp, None, &CompatIndex::default());
    assert_eq!(res.tier, "L3");
    assert_eq!(res.badge, BADGE_YELLOW_JIT);
    assert_eq!(res.execution_mode, ExecutionMode::X86Madeira);
    assert_eq!(res.engine, "gamemaker_yyc");
    assert!(res.requires_jit);
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn l3_intel_only_x86_64_mac_macho() {
    let tmp = temp_dir("l3_intel_mac");
    let app = make_mac_app(
        &tmp,
        "IntelMac.app",
        "IntelGame",
        &minimal_macho_with_deps(
            CPU_TYPE_X86_64,
            &["/System/Library/Frameworks/OpenGL.framework/Versions/A/OpenGL"],
        ),
    );
    let res = inspector::inspect_installed_game(&app, None, &CompatIndex::default());
    assert_eq!(res.tier, "L3");
    assert_eq!(res.badge, BADGE_YELLOW_JIT);
    assert_eq!(res.execution_mode, ExecutionMode::X86Madeira);
    assert!(res.requires_jit);
    assert_eq!(res.archs, vec!["x86_64"]);
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn l3_hybrid_unknown_x86_plugin_veto() {
    let tmp = temp_dir("l3_veto");
    fs::write(tmp.join("Game.exe"), build_minimal_pe(0x8664, Some(true), &[], None)).unwrap();
    fs::write(tmp.join("FNA.dll"), build_minimal_pe(0x8664, Some(true), &[], None)).unwrap();
    fs::write(tmp.join("custom_native_drm.dll"), build_minimal_pe(0x8664, None, &[], None)).unwrap();

    let res = inspector::inspect_installed_game(&tmp, None, &CompatIndex::default());
    assert_eq!(res.tier, "L3");
    assert_eq!(res.badge, BADGE_YELLOW_JIT);
    assert!(res.blocking_plugins.iter().any(|p| p.contains("custom_native_drm.dll")));
    assert!(res.requires_jit);
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn l4_windows_x86_64_pe_native_and_unity_route_to_madeira() {
    let tmp = temp_dir("l4_win_pe");
    fs::write(
        tmp.join("WinNative.exe"),
        build_minimal_pe(0x8664, None, &["d3d11.dll"], None),
    )
    .unwrap();
    let res = inspector::inspect_installed_game(&tmp, None, &CompatIndex::default());
    assert_eq!(res.tier, "L4");
    assert_eq!(res.badge, BADGE_RED_MADEIRA);
    assert_eq!(res.execution_mode, ExecutionMode::X86Madeira);
    assert!(!res.requires_p12_resign);
    assert!(res.requires_jit);
    assert_eq!(res.gfx_api, "d3d11");
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn l5_anticheat_eac_battleye_vanguard_and_denuvo_blocked() {
    for (dir_name, file_rel, expected_ac) in [
        ("eac", "EasyAntiCheat/EasyAntiCheat_x64.dll", "eac"),
        ("be", "BattlEye/BEClient_x64.dll", "battleye"),
        ("vgk", "vgk.sys", "vanguard"),
    ] {
        let tmp = temp_dir(dir_name);
        let fp = tmp.join(file_rel);
        fs::create_dir_all(fp.parent().unwrap()).unwrap();
        fs::write(&fp, b"marker").unwrap();
        let res = inspector::inspect_installed_game(&tmp, None, &CompatIndex::default());
        assert_eq!(res.tier, "L5");
        assert_eq!(res.badge, BADGE_GRAY_BLOCKED);
        assert_eq!(res.execution_mode, ExecutionMode::Blocked);
        assert_eq!(res.anti_cheat, expected_ac);
        assert!(!res.requires_jit);
        assert!(!res.requires_p12_resign);
        let _ = fs::remove_dir_all(&tmp);
    }

    let tmp_den = temp_dir("denuvo");
    fs::write(
        tmp_den.join("Game.exe"),
        build_minimal_pe(0x8664, None, &["d3d12.dll"], Some(".denuvo")),
    )
    .unwrap();
    let res_den = inspector::inspect_installed_game(&tmp_den, None, &CompatIndex::default());
    assert_eq!(res_den.tier, "L4");
    assert_eq!(res_den.drm_profile, "denuvo_x64");
    assert_eq!(res_den.execution_mode, ExecutionMode::X86Madeira);
    let _ = fs::remove_dir_all(&tmp_den);
}
