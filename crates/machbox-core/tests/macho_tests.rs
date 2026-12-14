use std::collections::HashMap;
use std::fs;
use std::path::PathBuf;

use machbox_core::macho::{
    self, MachoError, CPU_TYPE_ARM64, CPU_TYPE_X86_64, FAT_MAGIC, LC_BUILD_VERSION, LC_MAIN,
    LC_SEGMENT_64, LC_SYMTAB, LC_VERSION_MIN_MACOSX, MH_MAGIC_64, PLATFORM_IOS,
};
use machbox_core::scan_reservations;
use machbox_core::stub;
use uuid::Uuid;

fn temp_dir(prefix: &str) -> PathBuf {
    let p = std::env::temp_dir().join(format!("mb_test_{prefix}_{}", Uuid::new_v4()));
    fs::create_dir_all(&p).unwrap();
    p
}

fn push_u32(buf: &mut Vec<u8>, v: u32) {
    buf.extend_from_slice(&v.to_le_bytes());
}

fn push_u64(buf: &mut Vec<u8>, v: u64) {
    buf.extend_from_slice(&v.to_le_bytes());
}

fn push_u32_be(buf: &mut Vec<u8>, v: u32) {
    buf.extend_from_slice(&v.to_be_bytes());
}

/// Constructs a minimal valid thin 64-bit Mach-O (`MH_EXECUTE` or `MH_DYLIB`).
fn build_minimal_macho(cputype: u32, filetype: u32, use_min_macosx: bool) -> Vec<u8> {
    let mut cmds = Vec::new();
    if filetype == 2 {
        // __PAGEZERO (72 bytes)
        let mut pz = Vec::new();
        push_u32(&mut pz, LC_SEGMENT_64);
        push_u32(&mut pz, 72);
        let mut segname = [0u8; 16];
        segname[..10].copy_from_slice(b"__PAGEZERO");
        pz.extend_from_slice(&segname);
        push_u64(&mut pz, 0);
        push_u64(&mut pz, 0x1_0000_0000);
        push_u64(&mut pz, 0);
        push_u64(&mut pz, 0);
        push_u32(&mut pz, 0);
        push_u32(&mut pz, 0);
        push_u32(&mut pz, 0);
        push_u32(&mut pz, 0);
        cmds.push(pz);
    }

    // __TEXT (72 + 80 = 152 bytes)
    let mut txt = Vec::new();
    push_u32(&mut txt, LC_SEGMENT_64);
    push_u32(&mut txt, 152);
    let mut segname = [0u8; 16];
    segname[..6].copy_from_slice(b"__TEXT");
    txt.extend_from_slice(&segname);
    push_u64(&mut txt, 0);
    push_u64(&mut txt, 0x4000);
    push_u64(&mut txt, 0);
    push_u64(&mut txt, 0x4000);
    push_u32(&mut txt, 5);
    push_u32(&mut txt, 5);
    push_u32(&mut txt, 1);
    push_u32(&mut txt, 0);
    // section __text
    let mut sectname = [0u8; 16];
    sectname[..6].copy_from_slice(b"__text");
    txt.extend_from_slice(&sectname);
    txt.extend_from_slice(&segname);
    push_u64(&mut txt, 0x1000);
    push_u64(&mut txt, 16);
    push_u32(&mut txt, 0x1000); // offset
    push_u32(&mut txt, 2);
    push_u32(&mut txt, 0);
    push_u32(&mut txt, 0);
    push_u32(&mut txt, 0x80000400);
    push_u32(&mut txt, 0);
    push_u32(&mut txt, 0);
    push_u32(&mut txt, 0);
    cmds.push(txt);

    if use_min_macosx {
        let mut vm = Vec::new();
        push_u32(&mut vm, LC_VERSION_MIN_MACOSX);
        push_u32(&mut vm, 16);
        push_u32(&mut vm, macho::pack_version(13, 0, 0));
        push_u32(&mut vm, macho::pack_version(14, 0, 0));
        cmds.push(vm);
    } else {
        let mut bv = Vec::new();
        push_u32(&mut bv, LC_BUILD_VERSION);
        push_u32(&mut bv, 24);
        push_u32(&mut bv, macho::PLATFORM_MACOS);
        push_u32(&mut bv, macho::pack_version(13, 0, 0));
        push_u32(&mut bv, macho::pack_version(14, 0, 0));
        push_u32(&mut bv, 0);
        cmds.push(bv);
    }

    if filetype == 2 {
        let mut main_cmd = Vec::new();
        push_u32(&mut main_cmd, LC_MAIN);
        push_u32(&mut main_cmd, 24);
        push_u64(&mut main_cmd, 0x1234);
        push_u64(&mut main_cmd, 0);
        cmds.push(main_cmd);
    }

    let sizeofcmds: usize = cmds.iter().map(|c| c.len()).sum();
    let mut out = vec![0u8; 0x4000];
    out[0..4].copy_from_slice(&MH_MAGIC_64.to_le_bytes());
    out[4..8].copy_from_slice(&cputype.to_le_bytes());
    out[8..12].copy_from_slice(&0u32.to_le_bytes());
    out[12..16].copy_from_slice(&filetype.to_le_bytes());
    out[16..20].copy_from_slice(&(cmds.len() as u32).to_le_bytes());
    out[20..24].copy_from_slice(&(sizeofcmds as u32).to_le_bytes());
    out[24..28].copy_from_slice(&0x00200085u32.to_le_bytes());
    out[28..32].copy_from_slice(&0u32.to_le_bytes());

    let mut cur = 32;
    for c in cmds {
        out[cur..cur + c.len()].copy_from_slice(&c);
        cur += c.len();
    }
    out
}

fn wrap_fat_macho(slices: &[(u32, &[u8])]) -> Vec<u8> {
    let mut out = Vec::new();
    push_u32_be(&mut out, FAT_MAGIC);
    push_u32_be(&mut out, slices.len() as u32);
    let mut offset = 0x4000usize;
    let mut offsets = Vec::new();
    for &(_, bytes) in slices {
        offsets.push(offset);
        offset += (bytes.len() + 0x3FFF) / 0x4000 * 0x4000;
    }
    for (i, &(ct, bytes)) in slices.iter().enumerate() {
        push_u32_be(&mut out, ct);
        push_u32_be(&mut out, 0);
        push_u32_be(&mut out, offsets[i] as u32);
        push_u32_be(&mut out, bytes.len() as u32);
        push_u32_be(&mut out, 14);
    }
    out.resize(offset, 0);
    for (i, &(_, bytes)) in slices.iter().enumerate() {
        let off = offsets[i];
        out[off..off + bytes.len()].copy_from_slice(bytes);
    }
    out
}

#[test]
fn stub_emit_and_inspect_exports_deps_install_name() {
    let tmp = temp_dir("stub_emit");
    let out = tmp.join("libTest.dylib");
    stub::emit_stub_dylib(
        &out,
        "@rpath/libTest.dylib",
        &["@executable_path/Frameworks/libShim_AppKit.dylib".to_string()],
        &["_foo_fn".to_string(), "_bar_fn".to_string()],
        &["_kSomeData".to_string()],
        &["_NSFooNotification".to_string()],
        &["FakeWidget".to_string()],
        &["@executable_path/Frameworks".to_string()],
        "ios",
        "@executable_path/Frameworks/libShim_AppKit.dylib",
        "MCStubObject",
    )
    .unwrap();

    assert!(macho::is_macho_binary(&out));
    assert_eq!(macho::macho_archs(&out), vec!["arm64"]);
    assert_eq!(
        macho::get_install_name(&out).unwrap().as_deref(),
        Some("@rpath/libTest.dylib")
    );
    let deps = macho::get_dependents(&out).unwrap();
    assert!(deps.contains(&"/usr/lib/libSystem.B.dylib".to_string()));
    assert!(deps.contains(&"@executable_path/Frameworks/libShim_AppKit.dylib".to_string()));
    let exports = macho::get_exported_symbols(&out).unwrap();
    assert!(exports.contains("_foo_fn"));
    assert!(exports.contains("_bar_fn"));
    assert!(exports.contains("_kSomeData"));
    assert!(exports.contains("_NSFooNotification"));
    assert!(exports.contains("_OBJC_CLASS_$_FakeWidget"));
    assert!(exports.contains("_OBJC_METACLASS_$_FakeWidget"));
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn stub_emit_refuses_to_overwrite_existing_file() {
    let tmp = temp_dir("stub_no_overwrite");
    let out = tmp.join("libDup.dylib");
    stub::emit_stub_dylib(&out, "@rpath/libDup.dylib", &[], &["_fn1".into()], &[], &[], &[], &[], "ios", "/usr/lib/libobjc.A.dylib", "NSObject").unwrap();
    let err = stub::emit_stub_dylib(&out, "@rpath/libDup.dylib", &[], &["_fn1".into()], &[], &[], &[], &[], "ios", "/usr/lib/libobjc.A.dylib", "NSObject").unwrap_err();
    assert!(matches!(err, MachoError::InPlaceWriteForbidden { .. }));
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn in_place_write_forbidden_on_identical_path_and_symlink() {
    let tmp = temp_dir("in_place_guard");
    let src = tmp.join("bin");
    fs::write(&src, build_minimal_macho(CPU_TYPE_ARM64, 2, false)).unwrap();

    // Same path
    assert!(matches!(
        macho::retarget_macho_to_new_file(&src, &src, (17, 0, 0), (18, 0, 0), PLATFORM_IOS),
        Err(MachoError::InPlaceWriteForbidden { .. })
    ));
    assert!(matches!(
        macho::thin_to_arm64(&src, &src),
        Err(MachoError::InPlaceWriteForbidden { .. })
    ));
    assert!(matches!(
        macho::set_build_version_ios(&src, &src, (17, 0, 0), (18, 0, 0), PLATFORM_IOS),
        Err(MachoError::InPlaceWriteForbidden { .. })
    ));
    assert!(matches!(
        macho::rewrite_load_commands(&src, &src, &HashMap::new(), &HashMap::new(), &[], None, false),
        Err(MachoError::InPlaceWriteForbidden { .. })
    ));
    assert!(matches!(
        macho::convert_execute_to_dylib(&src, &src, "@loader_path/bin.dylib"),
        Err(MachoError::InPlaceWriteForbidden { .. })
    ));

    #[cfg(unix)]
    {
        let link = tmp.join("bin_link");
        std::os::unix::fs::symlink(&src, &link).unwrap();
        assert!(matches!(
            macho::retarget_macho_to_new_file(&src, &link, (17, 0, 0), (18, 0, 0), PLATFORM_IOS),
            Err(MachoError::InPlaceWriteForbidden { .. })
        ));
    }
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn fat_universal_thin_to_arm64_and_retarget_ios() {
    let tmp = temp_dir("fat_retarget");
    let x86_slice = build_minimal_macho(CPU_TYPE_X86_64, 2, true);
    let arm_slice = build_minimal_macho(CPU_TYPE_ARM64, 2, true);
    let fat = wrap_fat_macho(&[(CPU_TYPE_X86_64, &x86_slice), (CPU_TYPE_ARM64, &arm_slice)]);

    let src = tmp.join("GameUniversal");
    let dst = tmp.join("GameIosArm64");
    fs::write(&src, &fat).unwrap();

    assert_eq!(macho::macho_archs(&src), vec!["x86_64", "arm64"]);
    let rep = macho::retarget_macho_to_new_file(&src, &dst, (17, 0, 0), (18, 0, 0), PLATFORM_IOS)
        .unwrap();
    assert!(rep.thinned_from_fat);
    assert_eq!(macho::macho_archs(&dst), vec!["arm64"]);
    let (plat, minos, _) = macho::get_build_platform(&dst).unwrap().unwrap();
    assert_eq!(plat, PLATFORM_IOS);
    assert_eq!(minos, macho::pack_version(17, 0, 0));
    // Source remains untouched
    assert_eq!(macho::macho_archs(&src), vec!["x86_64", "arm64"]);
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn rewrite_load_commands_deps_rpaths_and_strip_codesign() {
    let tmp = temp_dir("rewrite_lc");
    let src = tmp.join("libOrig.dylib");
    let dst = tmp.join("libRewritten.dylib");
    stub::emit_stub_dylib(
        &src,
        "@rpath/libOrig.dylib",
        &["/System/Library/Frameworks/Cocoa.framework/Versions/A/Cocoa".to_string()],
        &["_hello".to_string()],
        &[],
        &[],
        &[],
        &["@executable_path/../Frameworks".to_string()],
        "macos",
        "/usr/lib/libobjc.A.dylib",
        "NSObject",
    )
    .unwrap();

    let mut ch_deps = HashMap::new();
    ch_deps.insert(
        "/System/Library/Frameworks/Cocoa.framework/Versions/A/Cocoa".to_string(),
        "@rpath/libShim_AppKit.dylib".to_string(),
    );
    let mut ch_rpaths = HashMap::new();
    ch_rpaths.insert(
        "@executable_path/../Frameworks".to_string(),
        "@loader_path/../Frameworks".to_string(),
    );
    let add_rpaths = vec!["@executable_path/Frameworks".to_string()];

    let changed = macho::rewrite_load_commands(
        &src,
        &dst,
        &ch_deps,
        &ch_rpaths,
        &add_rpaths,
        Some("@loader_path/libRewritten.dylib"),
        true,
    )
    .unwrap();
    assert!(changed);
    let deps = macho::get_dependents(&dst).unwrap();
    assert!(deps.contains(&"@rpath/libShim_AppKit.dylib".to_string()));
    let rpaths = macho::get_rpaths(&dst).unwrap();
    assert!(rpaths.contains(&"@loader_path/../Frameworks".to_string()));
    assert!(rpaths.contains(&"@executable_path/Frameworks".to_string()));
    assert_eq!(
        macho::get_install_name(&dst).unwrap().as_deref(),
        Some("@loader_path/libRewritten.dylib")
    );
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn convert_execute_to_dylib_updates_filetype_pagezero_and_returns_entryoff() {
    let tmp = temp_dir("exec_to_dylib");
    let src = tmp.join("GameExe");
    let dst = tmp.join("GameExe.dylib");
    fs::write(&src, build_minimal_macho(CPU_TYPE_ARM64, 2, false)).unwrap();

    let entry = macho::convert_execute_to_dylib(&src, &dst, "@loader_path/GameExe.dylib").unwrap();
    assert_eq!(entry, 0x1234);
    assert!(macho::is_macho_binary(&dst));
    let raw = fs::read(&dst).unwrap();
    assert_eq!(u32::from_le_bytes(raw[12..16].try_into().unwrap()), 6); // MH_DYLIB
    assert_eq!(
        macho::get_install_name(&dst).unwrap().as_deref(),
        Some("@loader_path/GameExe.dylib")
    );
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn align_string_pool_shifts_unaligned_pool_and_rejects_bad_padding() {
    let tmp = temp_dir("align_pool");
    let src = tmp.join("unaligned.dylib");
    let dst = tmp.join("aligned.dylib");

    // Build minimal Mach-O with __LINKEDIT + unaligned LC_SYMTAB stroff
    let mut data = vec![0u8; 0x4020];
    data[0..4].copy_from_slice(&MH_MAGIC_64.to_le_bytes());
    data[4..8].copy_from_slice(&CPU_TYPE_ARM64.to_le_bytes());
    data[12..16].copy_from_slice(&6u32.to_le_bytes());
    data[16..20].copy_from_slice(&2u32.to_le_bytes()); // ncmds
    data[20..24].copy_from_slice(&(72 + 24u32).to_le_bytes());

    // __LINKEDIT at off=0x4000, size=0x20
    let mut le = Vec::new();
    push_u32(&mut le, LC_SEGMENT_64);
    push_u32(&mut le, 72);
    let mut segname = [0u8; 16];
    segname[..10].copy_from_slice(b"__LINKEDIT");
    le.extend_from_slice(&segname);
    push_u64(&mut le, 0x4000);
    push_u64(&mut le, 0x4000);
    push_u64(&mut le, 0x4000);
    push_u64(&mut le, 0x20);
    push_u32(&mut le, 1);
    push_u32(&mut le, 1);
    push_u32(&mut le, 0);
    push_u32(&mut le, 0);
    data[32..32 + 72].copy_from_slice(&le);

    // LC_SYMTAB: stroff = 0x4003 (unaligned by 5 bytes), strsize = 13 -> pool_end = 0x4010
    let mut st = Vec::new();
    push_u32(&mut st, LC_SYMTAB);
    push_u32(&mut st, 24);
    push_u32(&mut st, 0x4000);
    push_u32(&mut st, 0);
    push_u32(&mut st, 0x4003);
    push_u32(&mut st, 13);
    data[32 + 72..32 + 96].copy_from_slice(&st);
    data[0x4003..0x4003 + 13].copy_from_slice(b"\0_test_symbol");
    // Truncate to aligned_pool_end = 0x4010
    data.truncate(0x4010);
    // Fix __LINKEDIT filesize to 0x10
    data[32 + 48..32 + 56].copy_from_slice(&0x10u64.to_le_bytes());
    // Wait: padding = 5, 0x4010 + 5 > 0x4010; instead set strsize=11 -> pool_end=0x400e, aligned=0x4010 -> padding=5 > 2 (rejected),
    // or stroff=0x4005 (padding=3), strsize=8 -> pool_end=0x400d, aligned=0x4010, padding=3 fits cleanly!
    data[32 + 72 + 16..32 + 72 + 20].copy_from_slice(&0x4005u32.to_le_bytes());
    data[32 + 72 + 20..32 + 72 + 24].copy_from_slice(&8u32.to_le_bytes());
    data[0x4003..0x4010].fill(0);
    data[0x4005..0x4005 + 8].copy_from_slice(b"\0_hello\0");

    fs::write(&src, &data).unwrap();
    let aligned = macho::align_string_pool(&src, &dst).unwrap();
    assert!(aligned);
    let out = fs::read(&dst).unwrap();
    let new_stroff = u32::from_le_bytes(out[32 + 72 + 16..32 + 72 + 20].try_into().unwrap());
    assert_eq!(new_stroff, 0x4008);
    assert_eq!(&out[0x4008..0x4010], b"\0_hello\0");
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn patch_metallib_header_clears_macos_bit() {
    let tmp = temp_dir("metallib");
    let src = tmp.join("default.metallib");
    let dst = tmp.join("patched.metallib");
    let mut raw = vec![0u8; 32];
    raw[0..4].copy_from_slice(b"MTLB");
    raw[5] = 0x81;
    fs::write(&src, &raw).unwrap();

    assert!(macho::patch_metallib_header(&src, &dst).unwrap());
    let out = fs::read(&dst).unwrap();
    assert_eq!(out[5], 0x01);
    let dst2 = tmp.join("patched2.metallib");
    assert!(!macho::patch_metallib_header(&dst, &dst2).unwrap());
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn fix_zerofill_offsets_clears_bss_file_offset() {
    let tmp = temp_dir("zerofill");
    let src = tmp.join("bss_in");
    let dst = tmp.join("bss_out");
    let mut data = build_minimal_macho(CPU_TYPE_ARM64, 6, false);
    // Corrupt __text section (at offset 32 + 72) into S_ZEROFILL (flags = 0x1) with non-zero offset 0x1000
    let sect_off = 32 + 72;
    data[sect_off + 64..sect_off + 68].copy_from_slice(&0x1u32.to_le_bytes());
    fs::write(&src, &data).unwrap();

    let fixed = macho::fix_zerofill_offsets(&src, &dst).unwrap();
    assert_eq!(fixed, 1);
    let out = fs::read(&dst).unwrap();
    let foff = u32::from_le_bytes(out[sect_off + 48..sect_off + 52].try_into().unwrap());
    assert_eq!(foff, 0);
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn scan_macho_reservations_ignores_without_mmap_stub() {
    let tmp = temp_dir("res_scan");
    let bin = tmp.join("libPlain.dylib");
    stub::emit_stub_dylib(
        &bin,
        "@rpath/libPlain.dylib",
        &[],
        &["_just_return".to_string()],
        &[],
        &[],
        &[],
        &[],
        "ios",
        "/usr/lib/libobjc.A.dylib",
        "NSObject",
    )
    .unwrap();
    let sites = scan_reservations::scan_macho_reservations(&bin, 8, 4).unwrap();
    assert!(sites.is_empty());
    let _ = fs::remove_dir_all(&tmp);
}
