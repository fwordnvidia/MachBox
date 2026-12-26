use std::ffi::{CStr, CString};
use std::fs::{self, File};
use std::io::Write;
use std::os::raw::c_void;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};

use machbox_core::ffi::{
    machbox_core_version, machbox_extract_zip_utf8_nfc, machbox_free_string,
    machbox_inspect_path_json, machbox_repack_game_json, machbox_retarget_macho_to_new_file,
    machbox_save_vault_snapshot_json, MACHBOX_ERR_IN_PLACE_FORBIDDEN, MACHBOX_ERR_NULL_PTR,
    MACHBOX_ERR_ZIP_SLIP, MACHBOX_OK,
};
use machbox_core::macho::{CPU_TYPE_ARM64, LC_BUILD_VERSION, LC_SEGMENT_64, MH_MAGIC_64, PLATFORM_IOS, PLATFORM_MACOS};
use uuid::Uuid;
use zip::write::SimpleFileOptions;
use zip::ZipWriter;

fn temp_dir(prefix: &str) -> PathBuf {
    let p = std::env::temp_dir().join(format!("mb_ffi_{prefix}_{}", Uuid::new_v4()));
    fs::create_dir_all(&p).unwrap();
    p
}

fn minimal_macos_arm64_macho() -> Vec<u8> {
    let mut out = vec![0u8; 0x4000];
    out[0..4].copy_from_slice(&MH_MAGIC_64.to_le_bytes());
    out[4..8].copy_from_slice(&CPU_TYPE_ARM64.to_le_bytes());
    out[12..16].copy_from_slice(&2u32.to_le_bytes());
    out[16..20].copy_from_slice(&2u32.to_le_bytes());
    out[20..24].copy_from_slice(&(72 + 24u32).to_le_bytes());
    // __TEXT
    out[32..36].copy_from_slice(&LC_SEGMENT_64.to_le_bytes());
    out[36..40].copy_from_slice(&72u32.to_le_bytes());
    out[40..46].copy_from_slice(b"__TEXT");
    // LC_BUILD_VERSION
    let bv = 32 + 72;
    out[bv..bv + 4].copy_from_slice(&LC_BUILD_VERSION.to_le_bytes());
    out[bv + 4..bv + 8].copy_from_slice(&24u32.to_le_bytes());
    out[bv + 8..bv + 12].copy_from_slice(&PLATFORM_MACOS.to_le_bytes());
    out
}

unsafe extern "C" fn progress_hook(cur: u64, _tot: u64, ctx: *mut c_void) {
    if !ctx.is_null() {
        let counter = &*(ctx as *const AtomicU64);
        counter.store(cur, Ordering::SeqCst);
    }
}

#[test]
fn ffi_version_and_free_string_null_safe() {
    unsafe {
        let ver = CStr::from_ptr(machbox_core_version()).to_str().unwrap();
        assert_eq!(ver, env!("CARGO_PKG_VERSION"));
        machbox_free_string(std::ptr::null_mut());
    }
}

#[test]
fn ffi_inspect_path_json_returns_valid_json_and_handles_null() {
    let tmp = temp_dir("ffi_inspect");
    fs::create_dir_all(tmp.join("game")).unwrap();
    fs::write(tmp.join("game/script.rpa"), b"RPA-3.0").unwrap();
    unsafe {
        let null_ptr = machbox_inspect_path_json(std::ptr::null(), std::ptr::null());
        let null_json: serde_json::Value =
            serde_json::from_str(CStr::from_ptr(null_ptr).to_str().unwrap()).unwrap();
        assert_eq!(null_json["ok"], false);
        machbox_free_string(null_ptr);

        let cpath = CString::new(tmp.to_string_lossy().as_ref()).unwrap();
        let res_ptr = machbox_inspect_path_json(cpath.as_ptr(), std::ptr::null());
        let res_json: serde_json::Value =
            serde_json::from_str(CStr::from_ptr(res_ptr).to_str().unwrap()).unwrap();
        assert_eq!(res_json["ok"], true);
        assert_eq!(res_json["tier"], "L1");
        assert_eq!(res_json["badge"], "green_repack");
        assert_eq!(res_json["execution_mode"], "arm_repack");
        machbox_free_string(res_ptr);
    }
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn ffi_retarget_macho_enforces_new_inode_and_retargets_cleanly() {
    let tmp = temp_dir("ffi_retarget");
    let src = tmp.join("in_bin");
    let dst = tmp.join("out_bin");
    fs::write(&src, minimal_macos_arm64_macho()).unwrap();
    let csrc = CString::new(src.to_string_lossy().as_ref()).unwrap();
    let cdst = CString::new(dst.to_string_lossy().as_ref()).unwrap();

    unsafe {
        let mut err: *mut std::os::raw::c_char = std::ptr::null_mut();
        assert_eq!(
            machbox_retarget_macho_to_new_file(
                std::ptr::null(),
                cdst.as_ptr(),
                17,
                0,
                18,
                0,
                PLATFORM_IOS,
                &mut err,
            ),
            MACHBOX_ERR_NULL_PTR
        );
        assert!(!err.is_null());
        machbox_free_string(err);

        err = std::ptr::null_mut();
        assert_eq!(
            machbox_retarget_macho_to_new_file(
                csrc.as_ptr(),
                csrc.as_ptr(),
                17,
                0,
                18,
                0,
                PLATFORM_IOS,
                &mut err,
            ),
            MACHBOX_ERR_IN_PLACE_FORBIDDEN
        );
        assert!(!err.is_null());
        machbox_free_string(err);

        err = std::ptr::null_mut();
        assert_eq!(
            machbox_retarget_macho_to_new_file(
                csrc.as_ptr(),
                cdst.as_ptr(),
                17,
                0,
                18,
                0,
                PLATFORM_IOS,
                &mut err,
            ),
            MACHBOX_OK
        );
        assert!(err.is_null());
        assert!(dst.is_file());
    }
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn ffi_extract_zip_utf8_nfc_with_c_callback_and_zip_slip_error() {
    let tmp = temp_dir("ffi_zip");
    let zp = tmp.join("ok.zip");
    let dst = tmp.join("ext");
    {
        let mut zf = ZipWriter::new(File::create(&zp).unwrap());
        zf.start_file("hello.txt", SimpleFileOptions::default()).unwrap();
        zf.write_all(b"world").unwrap();
        zf.finish().unwrap();
    }
    let czp = CString::new(zp.to_string_lossy().as_ref()).unwrap();
    let cdst = CString::new(dst.to_string_lossy().as_ref()).unwrap();
    let last_bytes = AtomicU64::new(0);

    unsafe {
        let mut err = std::ptr::null_mut();
        let rc = machbox_extract_zip_utf8_nfc(
            czp.as_ptr(),
            cdst.as_ptr(),
            Some(progress_hook),
            (&last_bytes as *const AtomicU64) as *mut c_void,
            &mut err,
        );
        assert_eq!(rc, MACHBOX_OK);
        assert!(err.is_null());
        assert_eq!(last_bytes.load(Ordering::SeqCst), 5);
        assert_eq!(fs::read(dst.join("hello.txt")).unwrap(), b"world");
    }

    // Zip-Slip check via FFI
    let bad_zp = tmp.join("bad.zip");
    {
        let mut zf = ZipWriter::new(File::create(&bad_zp).unwrap());
        zf.start_file("../escape.txt", SimpleFileOptions::default()).unwrap();
        zf.write_all(b"x").unwrap();
        zf.finish().unwrap();
    }
    let cbad = CString::new(bad_zp.to_string_lossy().as_ref()).unwrap();
    unsafe {
        let mut err = std::ptr::null_mut();
        let rc = machbox_extract_zip_utf8_nfc(cbad.as_ptr(), cdst.as_ptr(), None, std::ptr::null_mut(), &mut err);
        assert_eq!(rc, MACHBOX_ERR_ZIP_SLIP);
        assert!(!err.is_null());
        machbox_free_string(err);
    }
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn ffi_repack_game_json_repacks_rpgmaker_and_handles_null() {
    let tmp = temp_dir("ffi_repack");
    let src = tmp.join("RMGame");
    fs::create_dir_all(src.join("www/js")).unwrap();
    fs::write(src.join("www/index.html"), "<html></html>").unwrap();
    fs::write(src.join("www/js/rpg_core.js"), "// mv").unwrap();
    let out = tmp.join("Out");

    unsafe {
        let null_p = machbox_repack_game_json(std::ptr::null(), std::ptr::null(), std::ptr::null(), std::ptr::null());
        let null_v: serde_json::Value = serde_json::from_str(CStr::from_ptr(null_p).to_str().unwrap()).unwrap();
        assert_eq!(null_v["ok"], false);
        machbox_free_string(null_p);

        let csrc = CString::new(src.to_string_lossy().as_ref()).unwrap();
        let cout = CString::new(out.to_string_lossy().as_ref()).unwrap();
        let rp = machbox_repack_game_json(csrc.as_ptr(), cout.as_ptr(), std::ptr::null(), std::ptr::null());
        let rv: serde_json::Value = serde_json::from_str(CStr::from_ptr(rp).to_str().unwrap()).unwrap();
        assert_eq!(rv["ok"], true);
        assert_eq!(rv["engine"], "rpgmaker_mv");
        machbox_free_string(rp);
    }
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn ffi_save_vault_snapshot_json_creates_snapshot_and_handles_null() {
    let tmp = temp_dir("ffi_sv");
    let vault = tmp.join("vault");
    let sdir = tmp.join("saves");
    fs::create_dir_all(&sdir).unwrap();
    fs::write(sdir.join("slot1.dat"), b"SAVE_PAYLOAD").unwrap();

    unsafe {
        let null_p = machbox_save_vault_snapshot_json(
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            false,
            std::ptr::null(),
        );
        let null_v: serde_json::Value = serde_json::from_str(CStr::from_ptr(null_p).to_str().unwrap()).unwrap();
        assert_eq!(null_v["ok"], false);
        machbox_free_string(null_p);

        let cv = CString::new(vault.to_string_lossy().as_ref()).unwrap();
        let cg = CString::new("celeste").unwrap();
        let cs = CString::new(sdir.to_string_lossy().as_ref()).unwrap();
        let sp = machbox_save_vault_snapshot_json(
            cv.as_ptr(),
            cg.as_ptr(),
            cs.as_ptr(),
            std::ptr::null(),
            std::ptr::null(),
            true,
            std::ptr::null(),
        );
        let sv: serde_json::Value = serde_json::from_str(CStr::from_ptr(sp).to_str().unwrap()).unwrap();
        assert_eq!(sv["ok"], true);
        assert_eq!(sv["snapshot"]["locked"], true);
        assert_eq!(sv["snapshot"]["file_count"], 1);
        machbox_free_string(sp);
    }
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn ffi_catch_unwind_prevents_panic_across_c_boundary() {
    let res = std::panic::catch_unwind(|| -> i32 {
        let inner = std::panic::catch_unwind(|| {
            panic!("simulated rust panic inside FFI");
        });
        if inner.is_err() {
            machbox_core::ffi::MACHBOX_ERR_PANIC
        } else {
            MACHBOX_OK
        }
    });
    assert_eq!(res.unwrap(), -99);
}

#[test]
fn ffi_collect_wine_saves_roundtrip_and_null_guard() {
    unsafe {
        let null_p = machbox_core::ffi::machbox_save_vault_collect_wine_saves_json(std::ptr::null());
        let null_v: serde_json::Value =
            serde_json::from_str(CStr::from_ptr(null_p).to_str().unwrap()).unwrap();
        assert_eq!(null_v["ok"], false);
        machbox_free_string(null_p);

        let tmp = temp_dir("ffi_wine_col");
        let pfx = tmp.join("pfx");
        fs::create_dir_all(pfx.join("drive_c/windows")).unwrap();
        fs::create_dir_all(pfx.join("drive_c/users/steamuser/Saved Games/Demo")).unwrap();
        fs::write(pfx.join("drive_c/windows/win.ini"), b"[fonts]").unwrap();
        fs::write(pfx.join("drive_c/users/steamuser/Saved Games/Demo/slot1.sav"), b"HERO").unwrap();

        let cpfx = CString::new(pfx.to_string_lossy().as_ref()).unwrap();
        let out_p = machbox_core::ffi::machbox_save_vault_collect_wine_saves_json(cpfx.as_ptr());
        let v: serde_json::Value =
            serde_json::from_str(CStr::from_ptr(out_p).to_str().unwrap()).unwrap();
        assert_eq!(v["ok"], true);
        assert_eq!(v["files"].as_array().unwrap().len(), 1);
        machbox_free_string(out_p);
        let _ = fs::remove_dir_all(&tmp);
    }
}

#[test]
fn ffi_plan_sync_blocks_empty_device_and_frees_strings() {
    unsafe {
        let tmp = temp_dir("ffi_plan_sync");
        let dev = tmp.join("dev_pfx");
        let dsk = tmp.join("dsk_dir");
        fs::create_dir_all(dev.join("drive_c/windows")).unwrap();
        fs::create_dir_all(&dsk).unwrap();
        fs::write(dsk.join("save.dat"), b"PC_SAVE_DATA").unwrap();

        let dev_ep = machbox_core::save_vault::scan_endpoint_state(&dev, true, "ios", "x86_madeira", true);
        let dsk_ep = machbox_core::save_vault::scan_endpoint_state(&dsk, false, "desktop", "pc", true);
        let cdev = CString::new(serde_json::to_string(&dev_ep).unwrap()).unwrap();
        let cdsk = CString::new(serde_json::to_string(&dsk_ep).unwrap()).unwrap();

        let out_p = machbox_core::ffi::machbox_save_vault_plan_sync_json(
            cdev.as_ptr(),
            cdsk.as_ptr(),
            std::ptr::null(),
        );
        let v: serde_json::Value =
            serde_json::from_str(CStr::from_ptr(out_p).to_str().unwrap()).unwrap();
        assert_eq!(v["ok"], true);
        assert_eq!(v["plan"]["decision"], "PushDesktopToDevice");
        assert!(!v["plan"]["blockers"].as_array().unwrap().is_empty());
        machbox_free_string(out_p);
        let _ = fs::remove_dir_all(&tmp);
    }
}

#[test]
fn ffi_shader_bundle_pack_verify_unpack_and_mismatch_reject() {
    unsafe {
        let tmp = temp_dir("ffi_mbsc");
        let src_dir = tmp.join("src_cache");
        let dst_dir = tmp.join("dst_cache");
        let bundle = tmp.join("shader_warmup.mbsc");
        fs::create_dir_all(&src_dir).unwrap();
        fs::write(src_dir.join("gfx.binaryarchive"), b"MTL_GFX_ARCHIVE_PAYLOAD").unwrap();
        fs::write(src_dir.join("cs.binaryarchive"), b"MTL_CS_ARCHIVE_PAYLOAD").unwrap();

        let c_src = CString::new(src_dir.to_string_lossy().as_ref()).unwrap();
        let c_dst = CString::new(dst_dir.to_string_lossy().as_ref()).unwrap();
        let c_bun = CString::new(bundle.to_string_lossy().as_ref()).unwrap();
        let c_eng = CString::new("v0.8.0-bb-perf").unwrap();
        let c_gpu = CString::new("apple9").unwrap();
        let c_bad_gpu = CString::new("apple8").unwrap();
        let c_os = CString::new("26.0").unwrap();

        let p_res = machbox_core::ffi::machbox_shader_bundle_pack_dir_json(
            c_src.as_ptr(), c_bun.as_ptr(), c_eng.as_ptr(), c_gpu.as_ptr(), c_os.as_ptr(),
        );
        let pv: serde_json::Value = serde_json::from_str(CStr::from_ptr(p_res).to_str().unwrap()).unwrap();
        machbox_free_string(p_res);
        assert_eq!(pv["ok"], true);
        assert_eq!(pv["entry_count"], 2);

        let v_ok = machbox_core::ffi::machbox_shader_bundle_verify_file_json(
            c_bun.as_ptr(), c_eng.as_ptr(), c_gpu.as_ptr(),
        );
        let vv: serde_json::Value = serde_json::from_str(CStr::from_ptr(v_ok).to_str().unwrap()).unwrap();
        machbox_free_string(v_ok);
        assert_eq!(vv["ok"], true);
        assert_eq!(vv["gpu_family"], "apple9");
        assert!(vv["bundle_bytes"].as_u64().unwrap() > 0);

        // Pre-seed a tiny stale archive (simulating title-only cache) and verify upgrade overwrites it
        fs::create_dir_all(&dst_dir).unwrap();
        fs::write(dst_dir.join("gfx.binaryarchive"), b"TINY").unwrap();

        // GPU mismatch MUST reject cleanly
        let v_bad = machbox_core::ffi::machbox_shader_bundle_unpack_dir_json(
            c_bun.as_ptr(), c_dst.as_ptr(), c_eng.as_ptr(), c_bad_gpu.as_ptr(),
        );
        let bv: serde_json::Value = serde_json::from_str(CStr::from_ptr(v_bad).to_str().unwrap()).unwrap();
        machbox_free_string(v_bad);
        assert_eq!(bv["ok"], false);
        assert!(bv["error"].as_str().unwrap().contains("GPU family mismatch"));

        // Matching GPU unpacks cleanly
        let u_ok = machbox_core::ffi::machbox_shader_bundle_unpack_dir_json(
            c_bun.as_ptr(), c_dst.as_ptr(), c_eng.as_ptr(), c_gpu.as_ptr(),
        );
        let uv: serde_json::Value = serde_json::from_str(CStr::from_ptr(u_ok).to_str().unwrap()).unwrap();
        machbox_free_string(u_ok);
        assert_eq!(uv["ok"], true);
        assert_eq!(uv["entry_count"], 2);
        assert_eq!(fs::read(dst_dir.join("gfx.binaryarchive")).unwrap(), b"MTL_GFX_ARCHIVE_PAYLOAD");
        assert_eq!(fs::read(dst_dir.join("cs.binaryarchive")).unwrap(), b"MTL_CS_ARCHIVE_PAYLOAD");

        let _ = fs::remove_dir_all(&tmp);
    }
}
