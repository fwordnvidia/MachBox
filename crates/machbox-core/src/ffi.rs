//! Panic-safe C ABI bindings for `machbox-core`.
//!
//! Every `extern "C"` entrypoint validates pointers and wraps execution in
//! `std::panic::catch_unwind` so Rust panics never unwind across C/Objective-C frames.

use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_void};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};

use crate::archive::{self, ArchiveError};
use crate::inspector::{self, CompatIndex};
use crate::macho::{self, MachoError};
use crate::repack::{self, LocalRunnerPaths};
use crate::save_vault;

pub const MACHBOX_OK: i32 = 0;
pub const MACHBOX_ERR_NULL_PTR: i32 = -1;
pub const MACHBOX_ERR_INVALID_UTF8: i32 = -2;
pub const MACHBOX_ERR_IN_PLACE_FORBIDDEN: i32 = -3;
pub const MACHBOX_ERR_ZIP_SLIP: i32 = -4;
pub const MACHBOX_ERR_OPERATION_FAILED: i32 = -5;
pub const MACHBOX_ERR_PANIC: i32 = -99;

pub type MachboxProgressCallback =
    Option<unsafe extern "C" fn(current: u64, total: u64, ctx: *mut c_void)>;

static VERSION_CSTR: &[u8] = concat!(env!("CARGO_PKG_VERSION"), "\0").as_bytes();

fn alloc_c_string(s: &str) -> *mut c_char {
    let clean = if s.as_bytes().contains(&0) {
        s.replace('\0', " ")
    } else {
        s.to_string()
    };
    match CString::new(clean) {
        Ok(cs) => cs.into_raw(),
        Err(_) => std::ptr::null_mut(),
    }
}

unsafe fn set_err_out(err_out: *mut *mut c_char, msg: &str) {
    if !err_out.is_null() {
        *err_out = alloc_c_string(msg);
    }
}

unsafe fn read_required_str(ptr: *const c_char, name: &str) -> Result<String, (i32, String)> {
    if ptr.is_null() {
        return Err((MACHBOX_ERR_NULL_PTR, format!("null pointer: {name}")));
    }
    CStr::from_ptr(ptr)
        .to_str()
        .map(|s| s.to_string())
        .map_err(|_| (MACHBOX_ERR_INVALID_UTF8, format!("invalid UTF-8: {name}")))
}

unsafe fn read_optional_str(ptr: *const c_char) -> Result<Option<String>, (i32, String)> {
    if ptr.is_null() {
        return Ok(None);
    }
    CStr::from_ptr(ptr)
        .to_str()
        .map(|s| {
            let trimmed = s.trim();
            if trimmed.is_empty() {
                None
            } else {
                Some(s.to_string())
            }
        })
        .map_err(|_| (MACHBOX_ERR_INVALID_UTF8, "invalid UTF-8 optional string".to_string()))
}

pub(crate) fn ffi_guard_i32<F>(err_out: *mut *mut c_char, f: F) -> i32
where
    F: FnOnce() -> Result<(), (i32, String)>,
{
    if !err_out.is_null() {
        unsafe {
            *err_out = std::ptr::null_mut();
        }
    }
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(())) => MACHBOX_OK,
        Ok(Err((code, msg))) => {
            unsafe {
                set_err_out(err_out, &msg);
            }
            code
        }
        Err(_) => {
            unsafe {
                set_err_out(err_out, "internal rust panic caught at FFI boundary");
            }
            MACHBOX_ERR_PANIC
        }
    }
}

pub(crate) fn ffi_guard_json<F>(f: F) -> *mut c_char
where
    F: FnOnce() -> Result<serde_json::Value, String>,
{
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(val)) => alloc_c_string(&val.to_string()),
        Ok(Err(err)) => {
            let v = serde_json::json!({ "ok": false, "error": err });
            alloc_c_string(&v.to_string())
        }
        Err(_) => {
            let v = serde_json::json!({
                "ok": false,
                "error": "internal rust panic caught at FFI boundary",
                "code": MACHBOX_ERR_PANIC,
            });
            alloc_c_string(&v.to_string())
        }
    }
}

/// Returns a static, null-terminated version string for `machbox-core`.
/// Caller must NOT free the returned pointer.
#[no_mangle]
pub unsafe extern "C" fn machbox_core_version() -> *const c_char {
    VERSION_CSTR.as_ptr() as *const c_char
}

/// Frees a heap-allocated C string previously returned by `machbox_*` functions.
/// Safe to call with `NULL`.
#[no_mangle]
pub unsafe extern "C" fn machbox_free_string(ptr: *mut c_char) {
    if ptr.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        drop(CString::from_raw(ptr));
    }));
}

/// Inspects a game directory or binary at `path` and returns a JSON string (`InspectResult`).
/// `compat_index_xz_path` may be `NULL` or empty.
/// Caller owns the returned string and must free it with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_inspect_path_json(
    path: *const c_char,
    compat_index_xz_path: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let p = read_required_str(path, "path").map_err(|(_, m)| m)?;
        let idx_p = read_optional_str(compat_index_xz_path).map_err(|(_, m)| m)?;
        let idx = CompatIndex::load_xz(idx_p.as_deref().map(Path::new));
        let res = inspector::inspect_installed_game(Path::new(&p), None, &idx);
        let mut val = serde_json::to_value(&res).map_err(|e| e.to_string())?;
        if let Some(obj) = val.as_object_mut() {
            obj.insert("ok".to_string(), serde_json::Value::Bool(true));
        }
        Ok(val)
    })
}

/// Retargets a Mach-O binary from `src_path` to a brand-new `dst_path` (iOS XNU new-inode contract).
/// Returns `0` (`MACHBOX_OK`) on success, or negative error code (`MACHBOX_ERR_*`).
/// If non-NULL, `*err_out` receives an error string on failure (free with `machbox_free_string`).
#[no_mangle]
pub unsafe extern "C" fn machbox_retarget_macho_to_new_file(
    src_path: *const c_char,
    dst_path: *const c_char,
    minos_major: u32,
    minos_minor: u32,
    sdk_major: u32,
    sdk_minor: u32,
    platform: u32,
    err_out: *mut *mut c_char,
) -> i32 {
    ffi_guard_i32(err_out, || {
        let src = read_required_str(src_path, "src_path")?;
        let dst = read_required_str(dst_path, "dst_path")?;
        let plat = if platform == 0 {
            macho::PLATFORM_IOS
        } else {
            platform
        };
        macho::retarget_macho_to_new_file(
            Path::new(&src),
            Path::new(&dst),
            (minos_major, minos_minor, 0),
            (sdk_major, sdk_minor, 0),
            plat,
        )
        .map(|_| ())
        .map_err(|e| match e {
            MachoError::InPlaceWriteForbidden { .. } => {
                (MACHBOX_ERR_IN_PLACE_FORBIDDEN, e.to_string())
            }
            _ => (MACHBOX_ERR_OPERATION_FAILED, e.to_string()),
        })
    })
}

/// Extracts a ZIP/ZIP64 archive to `dest_dir`, normalizing CP932/GB18030/Win-1252 names to UTF-8 NFC
/// and enforcing Zip-Slip protection.
/// Returns `0` (`MACHBOX_OK`) on success, or negative error code (`MACHBOX_ERR_*`).
#[no_mangle]
pub unsafe extern "C" fn machbox_extract_zip_utf8_nfc(
    zip_path: *const c_char,
    dest_dir: *const c_char,
    on_progress: MachboxProgressCallback,
    ctx: *mut c_void,
    err_out: *mut *mut c_char,
) -> i32 {
    ffi_guard_i32(err_out, || {
        let zp = read_required_str(zip_path, "zip_path")?;
        let dst = read_required_str(dest_dir, "dest_dir")?;
        let mut adapter = |cur: u64, tot: u64| {
            if let Some(cb) = on_progress {
                cb(cur, tot, ctx);
            }
        };
        let cb_opt: Option<&mut dyn FnMut(u64, u64)> = if on_progress.is_some() {
            Some(&mut adapter)
        } else {
            None
        };
        archive::extract_zip_utf8_nfc(Path::new(&zp), Path::new(&dst), cb_opt)
            .map(|_| ())
            .map_err(|e| match e {
                ArchiveError::ZipSlip(_) => (MACHBOX_ERR_ZIP_SLIP, e.to_string()),
                _ => (MACHBOX_ERR_OPERATION_FAILED, e.to_string()),
            })
    })
}

/// Performs offline L1/L2 game repacking into `out_dir` and returns JSON status.
/// `engine` may be NULL or `"auto"`. `runner_path` may be NULL or point to a local runner bundle/binary.
/// Caller owns the returned string and must free it with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_repack_game_json(
    source_path: *const c_char,
    out_dir: *const c_char,
    engine: *const c_char,
    runner_path: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let src = read_required_str(source_path, "source_path").map_err(|(_, m)| m)?;
        let out = read_required_str(out_dir, "out_dir").map_err(|(_, m)| m)?;
        let eng = read_optional_str(engine)
            .map_err(|(_, m)| m)?
            .unwrap_or_else(|| "auto".to_string());
        let runner = read_optional_str(runner_path)
            .map_err(|(_, m)| m)?
            .map(PathBuf::from);
        let runners = LocalRunnerPaths {
            love_app: runner.clone(),
            godot_app: runner.clone(),
            rpgmaker_host: runner.clone(),
            fna_host_app: runner.clone(),
            renpy_app: runner.clone(),
            gamemaker_runner: runner,
        };
        let idx = CompatIndex::default();
        let res = repack::repack_game_local(
            Path::new(&src),
            Path::new(&out),
            &eng,
            &runners,
            &idx,
        )?;
        Ok(serde_json::json!({
            "ok": true,
            "engine": res.engine,
            "engine_version": res.engine_version,
            "game_name": res.game_name,
            "out_app": res.out_app.to_string_lossy(),
            "injected_shims": res.injected_shims,
            "manifest_path": res.manifest_path.to_string_lossy(),
        }))
    })
}

/// Creates a Save Vault snapshot inside `vault_root` for `game_id` from `save_dir` and returns JSON.
/// Caller owns the returned string and must free it with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_save_vault_snapshot_json(
    vault_root: *const c_char,
    game_id: *const c_char,
    save_dir: *const c_char,
    reason: *const c_char,
    source_device: *const c_char,
    lock_snapshot: bool,
    note: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let vr = read_required_str(vault_root, "vault_root").map_err(|(_, m)| m)?;
        let gid = read_required_str(game_id, "game_id").map_err(|(_, m)| m)?;
        let sdir = read_required_str(save_dir, "save_dir").map_err(|(_, m)| m)?;
        let rsn = read_optional_str(reason)
            .map_err(|(_, m)| m)?
            .unwrap_or_else(|| "manual".to_string());
        let dev = read_optional_str(source_device)
            .map_err(|(_, m)| m)?
            .unwrap_or_else(|| "ios".to_string());
        let nt = read_optional_str(note)
            .map_err(|(_, m)| m)?
            .unwrap_or_default();
        let snap = save_vault::create_snapshot_in_vault(
            Path::new(&vr),
            &gid,
            Path::new(&sdir),
            &rsn,
            &dev,
            Some(lock_snapshot),
            &nt,
            20,
        )?;
        Ok(serde_json::json!({
            "ok": true,
            "snapshot": snap,
        }))
    })
}
