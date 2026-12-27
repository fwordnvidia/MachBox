//! Panic-safe C ABI bindings for `machbox-core`.
//!
//! Every `extern "C"` entrypoint validates pointers and wraps execution in
//! `std::panic::catch_unwind` so Rust panics never unwind across C/Objective-C frames.

use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_void};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};

use std::sync::Arc;

use serde::Deserialize;

use crate::archive::{self, ArchiveError};
use crate::inspector::{self, CompatIndex};
use crate::macho::{self, MachoError};
use crate::repack::{self, LocalRunnerPaths};
use crate::save_vault;
use crate::stage;
use crate::steam;
use crate::steam::auth::{self, CredentialsLoginRequest, HybridAuthTransport, SteamSession};
use crate::steam::cm::{acquire_shared_cm_backend, HttpCdnTransport, SteamBackend};
use crate::steam::downloader::{download_depot_manifest_with_backend, DownloadConfig};
use crate::steam::planner::{self, InstallPlan};
use crate::steam::store::{self, HttpStoreTransport};

pub const MACHBOX_OK: i32 = 0;
pub const MACHBOX_ERR_NULL_PTR: i32 = -1;
pub const MACHBOX_ERR_INVALID_UTF8: i32 = -2;
pub const MACHBOX_ERR_IN_PLACE_FORBIDDEN: i32 = -3;
pub const MACHBOX_ERR_ZIP_SLIP: i32 = -4;
pub const MACHBOX_ERR_OPERATION_FAILED: i32 = -5;
pub const MACHBOX_ERR_CANCELLED: i32 = -6;
pub const MACHBOX_ERR_AUTH_REQUIRED: i32 = -7;
pub const MACHBOX_ERR_NETWORK: i32 = -8;
pub const MACHBOX_ERR_PANIC: i32 = -99;

pub type MachboxProgressCallback =
    Option<unsafe extern "C" fn(current: u64, total: u64, ctx: *mut c_void)>;

pub type MachboxSteamProgressCallback = Option<
    unsafe extern "C" fn(task_id: u64, downloaded_bytes: u64, total_bytes: u64, ctx: *mut c_void),
>;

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

/// Inspects a Windows game directory for on-device L1/L2 zero-JIT ARM64 shell-swap eligibility.
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_inspect_game_engine_json(
    game_dir_utf8: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let dir = read_required_str(game_dir_utf8, "game_dir_utf8").map_err(|e| e.1)?;
        let rep = crate::engine_inspector::inspect_game_engine(Path::new(&dir));
        serde_json::to_value(rep).map_err(|e| format!("serialize engine inspect: {e}"))
    })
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

#[derive(Clone, Copy)]
struct SendProgressCtx(*mut c_void);
unsafe impl Send for SendProgressCtx {}
unsafe impl Sync for SendProgressCtx {}

#[derive(Deserialize)]
struct SteamDownloadRequest {
    session: SteamSession,
    app_id: u32,
    depot_id: u32,
    manifest_id: u64,
    output_dir: String,
    #[serde(default)]
    max_concurrency: Option<usize>,
    #[serde(default)]
    depot_from_app: Option<u32>,
}

fn attach_session_u64_strings(val: &mut serde_json::Value) {
    let Some(obj) = val.as_object_mut() else {
        return;
    };
    if let Some(sid) = obj.get("steam_id").and_then(|v| v.as_u64()) {
        obj.insert("steam_id_str".to_string(), serde_json::Value::String(sid.to_string()));
    }
    if let Some(cid) = obj.get("client_id").and_then(|v| v.as_u64()) {
        obj.insert("client_id_str".to_string(), serde_json::Value::String(cid.to_string()));
    }
}

/// Initiates a Steam QR code authentication session and returns JSON (`{ ok, client_id, client_id_str, request_id, challenge_url, interval_secs }`).
/// Ownership: Heap-allocated C string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_qr_start_json() -> *mut c_char {
    ffi_guard_json(|| {
        let rt = steam::shared_runtime().map_err(|e| e.to_string())?;
        let transport = HybridAuthTransport::shared().map_err(|e| e.to_string())?;
        let challenge = rt
            .block_on(auth::start_international_qr_login(&transport))
            .map_err(|e| e.to_string())?;
        let cid_str = challenge.client_id.to_string();
        let mut val = serde_json::to_value(&challenge).map_err(|e| e.to_string())?;
        if let Some(obj) = val.as_object_mut() {
            obj.insert("ok".to_string(), serde_json::Value::Bool(true));
            obj.insert("client_id_str".to_string(), serde_json::Value::String(cid_str));
        }
        Ok(val)
    })
}

fn qr_poll_impl(client_id: u64, req_id: &str) -> Result<serde_json::Value, String> {
    let rt = steam::shared_runtime().map_err(|e| e.to_string())?;
    let transport = HybridAuthTransport::shared().map_err(|e| e.to_string())?;
    let poll = rt
        .block_on(auth::poll_international_qr_login(&transport, client_id, req_id))
        .map_err(|e| e.to_string())?;
    let new_cid_str = poll.new_client_id.map(|cid| cid.to_string());
    let mut val = serde_json::to_value(&poll).map_err(|e| e.to_string())?;
    if let Some(obj) = val.as_object_mut() {
        obj.insert("ok".to_string(), serde_json::Value::Bool(true));
        if let Some(nc) = new_cid_str {
            obj.insert("new_client_id_str".to_string(), serde_json::Value::String(nc));
        }
        if let Some(sess_val) = obj.get_mut("session") {
            attach_session_u64_strings(sess_val);
        }
    }
    Ok(val)
}

/// Polls an active Steam QR / guard authentication session and returns JSON (`{ ok, status, new_challenge_url, new_client_id_str, session }`).
/// Ownership: Heap-allocated C string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_qr_poll_json(
    client_id: u64,
    request_id_b64: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let req_id = read_required_str(request_id_b64, "request_id_b64").map_err(|(_, m)| m)?;
        qr_poll_impl(client_id, &req_id)
    })
}

/// Lossless 64-bit decimal-string variant of `machbox_steam_qr_poll_json`.
/// Ownership: Heap-allocated C string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_qr_poll_str_json(
    client_id_str: *const c_char,
    request_id_b64: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let cid_raw = read_required_str(client_id_str, "client_id_str").map_err(|(_, m)| m)?;
        let client_id = cid_raw
            .trim()
            .parse::<u64>()
            .map_err(|e| format!("invalid client_id_str: {e}"))?;
        let req_id = read_required_str(request_id_b64, "request_id_b64").map_err(|(_, m)| m)?;
        qr_poll_impl(client_id, &req_id)
    })
}

/// Stateless HTTPS `PollAuthSessionStatus` (survives iOS background/foreground switches cleanly).
/// Ownership: Heap-allocated C string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_auth_poll_https_json(
    client_id_str: *const c_char,
    request_id_b64: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let cid_raw = read_required_str(client_id_str, "client_id_str").map_err(|(_, m)| m)?;
        let client_id = cid_raw
            .trim()
            .parse::<u64>()
            .map_err(|e| format!("invalid client_id_str: {e}"))?;
        let req_id = read_required_str(request_id_b64, "request_id_b64").map_err(|(_, m)| m)?;
        let rt = steam::shared_runtime().map_err(|e| e.to_string())?;
        let http = auth::HttpAuthApiTransport::new().map_err(|e| e.to_string())?;
        let res = rt
            .block_on(auth::poll_qr_login(&http, client_id, &req_id))
            .map_err(|e| e.to_string())?;
        let mut val = serde_json::to_value(&res).map_err(|e| e.to_string())?;
        if let Some(obj) = val.as_object_mut() {
            obj.insert("ok".to_string(), serde_json::Value::Bool(true));
            if let Some(nc) = res.new_client_id {
                obj.insert("new_client_id_str".to_string(), serde_json::Value::String(nc.to_string()));
            }
            if let Some(sess_val) = obj.get_mut("session") {
                attach_session_u64_strings(sess_val);
            }
        }
        Ok(val)
    })
}

/// Logs in with Steam credentials + optional Steam Guard code (`request_json` matches `CredentialsLoginRequest`).
/// Ownership: Heap-allocated C string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_login_credentials_json(
    request_json: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let raw = read_required_str(request_json, "request_json").map_err(|(_, m)| m)?;
        let req: CredentialsLoginRequest =
            serde_json::from_str(&raw).map_err(|e| format!("invalid credentials request JSON: {e}"))?;
        let rt = steam::shared_runtime().map_err(|e| e.to_string())?;
        let transport = HybridAuthTransport::shared().map_err(|e| e.to_string())?;
        let res = rt
            .block_on(auth::login_with_credentials(transport.as_ref(), &req))
            .map_err(|e| e.to_string())?;
        let cid_str = res.client_id.map(|c| c.to_string());
        let sid_str = res.steam_id.map(|s| s.to_string());
        let mut val = serde_json::to_value(&res).map_err(|e| e.to_string())?;
        if let Some(obj) = val.as_object_mut() {
            obj.insert("ok".to_string(), serde_json::Value::Bool(true));
            if let Some(cs) = cid_str {
                obj.insert("client_id_str".to_string(), serde_json::Value::String(cs));
            }
            if let Some(ss) = sid_str {
                obj.insert("steam_id_str".to_string(), serde_json::Value::String(ss));
            }
            if let Some(sess_val) = obj.get_mut("session") {
                attach_session_u64_strings(sess_val);
            }
        }
        Ok(val)
    })
}

/// Restores a Steam session from a persisted JWT `refresh_token` and mints a fresh `access_token`.
/// Ownership: Heap-allocated C string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_restore_session_json(
    refresh_token: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let tok = read_required_str(refresh_token, "refresh_token").map_err(|(_, m)| m)?;
        let rt = steam::shared_runtime().map_err(|e| e.to_string())?;
        let transport = HybridAuthTransport::shared().map_err(|e| e.to_string())?;
        let sess = rt
            .block_on(auth::restore_session_from_refresh_token(
                transport.as_ref(),
                &tok,
                None,
            ))
            .map_err(|e| e.to_string())?;
        let mut sess_val = serde_json::to_value(&sess).map_err(|e| e.to_string())?;
        attach_session_u64_strings(&mut sess_val);
        Ok(serde_json::json!({
            "ok": true,
            "session": sess_val,
        }))
    })
}

/// Evaluates PICS appinfo + depot manifests + single-chunk ARM64 probe to produce `InstallPlan` JSON.
/// Ownership: Heap-allocated C string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_plan_install_json(
    app_id: u32,
    session_json: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let sess_str = read_required_str(session_json, "session_json").map_err(|(_, m)| m)?;
        let session: SteamSession =
            serde_json::from_str(&sess_str).map_err(|e| format!("invalid session_json: {e}"))?;
        let rt = steam::shared_runtime().map_err(|e| e.to_string())?;
        let backend = acquire_shared_cm_backend(session).map_err(|e| e.to_string())?;
        let cdn = HttpCdnTransport::new().map_err(|e| e.to_string())?;
        let guard = steam::TaskRegistrationGuard::new(0);
        let plan = rt
            .block_on(planner::plan_install(
                app_id,
                backend.as_ref(),
                &cdn,
                guard.cancel_flag(),
            ))
            .map_err(|e| e.to_string())?;
        let mut val = serde_json::to_value(&plan).map_err(|e| e.to_string())?;
        if let Some(obj) = val.as_object_mut() {
            obj.insert("ok".to_string(), serde_json::Value::Bool(true));
            if let Some(updated) = backend.take_refreshed_session() {
                if let Ok(mut sv) = serde_json::to_value(updated) {
                    attach_session_u64_strings(&mut sv);
                    obj.insert("updated_session".to_string(), sv);
                }
            }
        }
        Ok(val)
    })
}

/// Streams, decrypts, verifies, and `pwrite`-assembles a Steam depot directly into `output_dir`.
/// Returns `0` (`MACHBOX_OK`) on completion, `MACHBOX_ERR_CANCELLED (-6)` on cancel, or another negative `MACHBOX_ERR_*`.
/// Ownership: If `out_json` is non-NULL, `*out_json` receives a heap-allocated receipt JSON string on success (caller MUST free with `machbox_free_string`); if `err_out` is non-NULL, `*err_out` receives a heap-allocated error string on failure (caller MUST free with `machbox_free_string`).
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_download_depot_json(
    task_id: u64,
    request_json: *const c_char,
    on_progress: MachboxSteamProgressCallback,
    progress_ctx: *mut c_void,
    out_json: *mut *mut c_char,
    err_out: *mut *mut c_char,
) -> i32 {
    if !out_json.is_null() {
        *out_json = std::ptr::null_mut();
    }
    let ctx_wrap = SendProgressCtx(progress_ctx);
    ffi_guard_i32(err_out, || {
        let raw = read_required_str(request_json, "request_json")?;
        let req: SteamDownloadRequest = serde_json::from_str(&raw)
            .map_err(|e| (MACHBOX_ERR_OPERATION_FAILED, format!("invalid request_json: {e}")))?;
        let rt = steam::shared_runtime().map_err(|e| (e.ffi_code(), e.to_string()))?;
        let backend = acquire_shared_cm_backend(req.session)
            .map_err(|e| (e.ffi_code(), e.to_string()))?;
        let cdn = Arc::new(HttpCdnTransport::new().map_err(|e| (e.ffi_code(), e.to_string()))?);
        let task_guard = steam::TaskRegistrationGuard::new(task_id);
        let active_id = task_guard.task_id();
        let cancel_flag = task_guard.cancel_flag().clone();
        let key_app_id = req.depot_from_app.unwrap_or(req.app_id);

        let receipt = rt
            .block_on(async move {
                let depot_key = backend.fetch_depot_key(key_app_id, req.depot_id).await?;
                let manifest = backend
                    .fetch_depot_manifest(key_app_id, req.depot_id, req.manifest_id, Some(&depot_key))
                    .await?;
                let servers = backend.fetch_cdn_servers().await?;
                steam::cm::prefetch_cdn_auth_tokens(
                    key_app_id,
                    req.depot_id,
                    &servers,
                    backend.as_ref(),
                    cdn.as_ref(),
                )
                .await;
                let cfg = DownloadConfig {
                    max_concurrency: req
                        .max_concurrency
                        .unwrap_or(steam::downloader::DEFAULT_MAX_CONCURRENCY),
                    ..Default::default()
                };
                let backend_opt: Option<Arc<dyn SteamBackend>> =
                    Some(Arc::clone(&backend) as Arc<dyn SteamBackend>);
                download_depot_manifest_with_backend(
                    req.app_id,
                    &manifest,
                    &depot_key,
                    &servers,
                    cdn,
                    backend_opt,
                    Path::new(&req.output_dir),
                    cancel_flag,
                    cfg,
                    move |done, total| {
                        if let Some(cb) = on_progress {
                            let c = ctx_wrap;
                            unsafe {
                                cb(active_id, done, total, c.0);
                            }
                        }
                    },
                )
                .await
            })
            .map_err(|e| (e.ffi_code(), e.to_string()))?;

        if !out_json.is_null() {
            let payload = serde_json::json!({
                "ok": true,
                "task_id": active_id,
                "receipt": receipt,
            });
            *out_json = alloc_c_string(&payload.to_string());
        }
        Ok(())
    })
}

/// Thread-safely signals cancellation for an active Steam download/task by `task_id`.
/// Returns `0` (`MACHBOX_OK`) if the task was active and signalled, or `MACHBOX_ERR_OPERATION_FAILED (-5)` otherwise.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_cancel_task(task_id: u64) -> i32 {
    match catch_unwind(AssertUnwindSafe(|| steam::cancel_task(task_id))) {
        Ok(true) => MACHBOX_OK,
        Ok(false) => MACHBOX_ERR_OPERATION_FAILED,
        Err(_) => MACHBOX_ERR_PANIC,
    }
}

/// Stages a downloaded game directory (`L0` `.app`, `L1` repack, `L2` FNA/GM, or `L4` Madeira PE) for iOS launch.
/// Writes any modified Mach-O or generated stub `.dylib` strictly to brand-new `.signing_tmp_*` paths listed in `files_to_sign`.
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_stage_game_for_ios_json(
    raw_download_dir: *const c_char,
    staged_game_dir: *const c_char,
    bundled_frameworks_dir: *const c_char,
    install_plan_json: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let raw_dir = read_required_str(raw_download_dir, "raw_download_dir").map_err(|(_, m)| m)?;
        let staged_dir = read_required_str(staged_game_dir, "staged_game_dir").map_err(|(_, m)| m)?;
        let fw_dir = read_optional_str(bundled_frameworks_dir).map_err(|(_, m)| m)?;
        let plan_raw = read_required_str(install_plan_json, "install_plan_json").map_err(|(_, m)| m)?;
        let plan: InstallPlan = serde_json::from_str(&plan_raw)
            .map_err(|e| format!("invalid install_plan_json: {e}"))?;
        let res = stage::stage_game_for_ios(
            Path::new(&raw_dir),
            Path::new(&staged_dir),
            fw_dir.as_deref().map(Path::new),
            &plan,
        )?;
        serde_json::to_value(&res).map_err(|e| e.to_string())
    })
}

/// Searches public Steam Store games matching `query` (`{ ok, items }`).
/// Ownership: Heap-allocated C string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_search_apps_json(
    query: *const c_char,
    limit: u32,
) -> *mut c_char {
    ffi_guard_json(|| {
        let q = read_required_str(query, "query").map_err(|(_, m)| m)?;
        let rt = steam::shared_runtime().map_err(|e| e.to_string())?;
        let transport = HttpStoreTransport::new().map_err(|e| e.to_string())?;
        let items = rt
            .block_on(store::search_steam_store(&transport, &q, limit as usize))
            .map_err(|e| e.to_string())?;
        Ok(serde_json::json!({
            "ok": true,
            "items": items,
        }))
    })
}

/// Fetches Steam applications owned by the authenticated session
/// (`{ ok, items, license_synced, warnings, updated_session? }`).
/// `force_refresh != 0` bypasses local/HTTP caches and always re-resolves the live
/// `ClientLicenseList` -> PICS package -> AppID union and WebAPI owned list.
/// Ownership: Heap-allocated C string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_list_owned_apps_json(
    session_json: *const c_char,
    force_refresh: u32,
) -> *mut c_char {
    ffi_guard_json(|| {
        let raw = read_required_str(session_json, "session_json").map_err(|(_, m)| m)?;
        let session: SteamSession =
            serde_json::from_str(&raw).map_err(|e| format!("invalid session_json: {e}"))?;
        let rt = steam::shared_runtime().map_err(|e| e.to_string())?;
        let transport = HttpStoreTransport::new().map_err(|e| e.to_string())?;
        let lib = rt
            .block_on(store::list_owned_steam_apps_complete(
                &transport,
                &session,
                force_refresh != 0,
            ))
            .map_err(|e| e.to_string())?;
        let mut val = serde_json::json!({
            "ok": true,
            "items": lib.items,
            "license_synced": lib.license_synced,
            "warnings": lib.warnings,
        });
        if let Some(obj) = val.as_object_mut() {
            if let Some(updated) = lib.updated_session {
                if let Ok(mut sv) = serde_json::to_value(updated) {
                    attach_session_u64_strings(&mut sv);
                    obj.insert("updated_session".to_string(), sv);
                }
            }
        }
        Ok(val)
    })
}

/// Scans an x86 Wine Prefix directory for pure user save files while excluding system directories
/// and executables/libraries (`drive_c/windows`, `Program Files`, `.dll`, `.exe`, etc.).
/// Ownership: Heap-allocated C string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_save_vault_collect_wine_saves_json(
    prefix_root: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let root = read_required_str(prefix_root, "prefix_root").map_err(|(_, m)| m)?;
        let col = save_vault::collect_wine_prefix_saves(Path::new(&root));
        Ok(serde_json::json!({
            "ok": true,
            "file_count": col.file_count,
            "total_bytes": col.total_bytes,
            "non_zero_bytes": col.non_zero_bytes,
            "content_hash": col.content_hash,
            "files": col.files,
        }))
    })
}

/// Computes a bidirectional Save Vault sync plan between device (`ARM` or `x86` Wine Prefix) and
/// desktop cold-backup endpoint states using the 6-layer anti-overwrite guards.
/// `last_synced_sha256` may be `NULL` or empty.
/// Ownership: Heap-allocated C string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_save_vault_plan_sync_json(
    device_state_json: *const c_char,
    desktop_state_json: *const c_char,
    last_synced_sha256: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let dev_raw = read_required_str(device_state_json, "device_state_json").map_err(|(_, m)| m)?;
        let pc_raw = read_required_str(desktop_state_json, "desktop_state_json").map_err(|(_, m)| m)?;
        let dev: save_vault::SyncEndpointState =
            serde_json::from_str(&dev_raw).map_err(|e| format!("invalid device_state_json: {e}"))?;
        let pc: save_vault::SyncEndpointState =
            serde_json::from_str(&pc_raw).map_err(|e| format!("invalid desktop_state_json: {e}"))?;
        let base = read_optional_str(last_synced_sha256).map_err(|(_, m)| m)?;
        let plan = save_vault::plan_bidirectional_sync(&dev, &pc, base.as_deref());
        Ok(serde_json::json!({
            "ok": true,
            "plan": plan,
        }))
    })
}

/// Runs isolated loopback HTTP mock Steam streaming download + mid-flight cancel + resume cycles
/// for QA leak/FD benchmarking (`--features qa` only; never compiled in release builds).
#[cfg(feature = "qa")]
#[no_mangle]
pub unsafe extern "C" fn machbox_qa_run_mock_steam_download_cycles_json(
    out_dir: *const c_char,
    cycles: i32,
    files_per_cycle: i32,
) -> *mut c_char {
    use std::collections::HashMap;
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::time::Duration;

    use crate::steam::cm::CdnServer;
    use crate::steam::crypto::{compress_vzip, steam_adler32, symmetric_encrypt_depot_chunk};
    use crate::steam::manifest::{DepotManifest, ManifestChunk, ManifestFile};

    ffi_guard_json(|| {
        let root_raw = read_required_str(out_dir, "out_dir").map_err(|(_, m)| m)?;
        let n_cycles = cycles.max(1) as usize;
        let n_files = files_per_cycle.clamp(10, 1000) as usize;

        let depot_key: [u8; 32] = [0x5Au8; 32];
        let mut files = Vec::with_capacity(n_files);
        let mut chunks_by_sha: HashMap<String, Vec<u8>> = HashMap::with_capacity(n_files);
        let mut total_bytes: u64 = 0;

        for i in 0..n_files {
            let rel = format!("qa_assets/grp_{:02}/file_{:04}.bin", i % 13, i);
            let payload: Vec<u8> = (0..256).map(|b| ((i * 29 + b * 13) & 0xFF) as u8).collect();
            let comp = compress_vzip(&payload).map_err(|e| e.to_string())?;
            let iv = [((i % 250) + 1) as u8; 16];
            let enc = symmetric_encrypt_depot_chunk(&comp, &depot_key, &iv).map_err(|e| e.to_string())?;
            let sha_hex = format!("{:040x}", 0x9000_0000_0000_0000u64 + i as u64);
            chunks_by_sha.insert(sha_hex.clone(), enc);
            total_bytes += payload.len() as u64;
            files.push(ManifestFile {
                filename: rel,
                size: payload.len() as u64,
                flags: 0,
                is_directory: false,
                is_executable: false,
                is_symlink: false,
                linktarget: String::new(),
                chunks: vec![ManifestChunk {
                    sha_hex,
                    crc_adler32: steam_adler32(&payload),
                    offset: 0,
                    cb_original: payload.len() as u32,
                    cb_compressed: comp.len() as u32,
                }],
            });
        }

        let listener = TcpListener::bind("127.0.0.1:0").map_err(|e| e.to_string())?;
        listener.set_nonblocking(true).map_err(|e| e.to_string())?;
        let addr = listener.local_addr().map_err(|e| e.to_string())?;
        let chunk_map = Arc::new(chunks_by_sha);
        let stop_srv = Arc::new(AtomicBool::new(false));
        let stop_srv_th = stop_srv.clone();
        let chunk_map_th = chunk_map.clone();

        let srv_handle = std::thread::spawn(move || {
            while !stop_srv_th.load(Ordering::Relaxed) {
                match listener.accept() {
                    Ok((mut stream, _)) => {
                        let _ = stream.set_nonblocking(false);
                        let _ = stream.set_read_timeout(Some(Duration::from_millis(500)));
                        let map = chunk_map_th.clone();
                        std::thread::spawn(move || {
                            let mut buf = [0u8; 4096];
                            if let Ok(n) = stream.read(&mut buf) {
                                if n > 0 {
                                    let req = String::from_utf8_lossy(&buf[..n]);
                                    let first_line = req.lines().next().unwrap_or("");
                                    let path = first_line.split_whitespace().nth(1).unwrap_or("");
                                    let sha = path.rsplit('/').next().unwrap_or("");
                                    if let Some(body) = map.get(sha) {
                                        let hdr = format!(
                                            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                                            body.len()
                                        );
                                        let _ = stream.write_all(hdr.as_bytes());
                                        let _ = stream.write_all(body);
                                    } else {
                                        let _ = stream.write_all(
                                            b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                                        );
                                    }
                                    let _ = stream.flush();
                                }
                            }
                        });
                    }
                    Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(5));
                    }
                    Err(_) => break,
                }
            }
        });

        let rt = steam::shared_runtime().map_err(|e| e.to_string())?;
        let cdn: Arc<dyn crate::steam::cm::CdnTransport> =
            Arc::new(HttpCdnTransport::new().map_err(|e| e.to_string())?);
        let servers = vec![CdnServer {
            host: format!("127.0.0.1:{}", addr.port()),
            https_supported: false,
            priority: 0,
        }];
        let mut total_written_bytes: u64 = 0;

        let run_res: Result<(), String> = (|| {
            for cycle in 0..n_cycles {
                let cycle_dir = Path::new(&root_raw).join(format!("cycle_{cycle}"));
                let manifest = DepotManifest {
                    depot_id: 9901 + cycle as u32,
                    manifest_id: 88000 + cycle as u64,
                    creation_time: 1_700_000_000,
                    total_original_bytes: total_bytes,
                    total_compressed_bytes: 0,
                    files: files.clone(),
                };
                // Phase 1: stream until ~40% then trigger cooperative cancel
                let cancel1 = Arc::new(AtomicBool::new(false));
                let cancel1_cb = cancel1.clone();
                let res1 = rt.block_on(download_depot_manifest(
                    999_900 + cycle as u32,
                    &manifest,
                    &depot_key,
                    &servers,
                    cdn.clone(),
                    &cycle_dir,
                    cancel1,
                    DownloadConfig {
                        max_concurrency: 6,
                        max_inflight_bytes: 4 * 1024 * 1024,
                        max_cdn_retries: 2,
                        base_backoff_ms: 10,
                    },
                    move |done, total| {
                        if total > 0 && done >= (total * 2) / 5 {
                            cancel1_cb.store(true, Ordering::SeqCst);
                        }
                    },
                ));
                if !matches!(res1, Err(steam::SteamError::Cancelled) | Ok(_)) {
                    return Err(format!("cycle {cycle} cancel phase failed: {res1:?}"));
                }

                // Phase 2: immediate resume to 100% completion
                let cancel2 = Arc::new(AtomicBool::new(false));
                let receipt = rt
                    .block_on(download_depot_manifest(
                        999_900 + cycle as u32,
                        &manifest,
                        &depot_key,
                        &servers,
                        cdn.clone(),
                        &cycle_dir,
                        cancel2,
                        DownloadConfig {
                            max_concurrency: 6,
                            max_inflight_bytes: 4 * 1024 * 1024,
                            max_cdn_retries: 2,
                            base_backoff_ms: 10,
                        },
                        |_, _| {},
                    ))
                    .map_err(|e| format!("cycle {cycle} resume failed: {e}"))?;
                total_written_bytes += receipt.bytes_written;
                let _ = std::fs::remove_dir_all(&cycle_dir);
            }
            Ok(())
        })();

        stop_srv.store(true, Ordering::Relaxed);
        let _ = srv_handle.join();
        run_res?;

        Ok(serde_json::json!({
            "ok": true,
            "cycles": n_cycles,
            "files_per_cycle": n_files,
            "total_written_bytes": total_written_bytes,
        }))
    })
}

unsafe fn write_c_buf(dst: *mut c_char, cap: usize, value: &str) -> Result<(), (i32, String)> {
    if dst.is_null() || cap == 0 {
        return Err((MACHBOX_ERR_NULL_PTR, "null or zero-capacity output buffer".to_string()));
    }
    let bytes = value.as_bytes();
    if bytes.len() >= cap {
        return Err((MACHBOX_ERR_OPERATION_FAILED, "output buffer too small".to_string()));
    }
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), dst as *mut u8, bytes.len());
    *dst.add(bytes.len()) = 0;
    Ok(())
}

/// Generates an RFC 7748 X25519 WireGuard keypair encoded as base64 C strings.
#[no_mangle]
pub unsafe extern "C" fn machbox_core_x25519_generate_keypair(
    out_priv_b64: *mut c_char,
    priv_cap: usize,
    out_pub_b64: *mut c_char,
    pub_cap: usize,
) -> i32 {
    ffi_guard_i32(std::ptr::null_mut(), || {
        let (priv_b64, pub_b64) = crate::wg_keygen::generate_keypair_b64();
        write_c_buf(out_priv_b64, priv_cap, &priv_b64)?;
        write_c_buf(out_pub_b64, pub_cap, &pub_b64)?;
        Ok(())
    })
}

/// Renders an offline single-device WireGuard `.conf` (`10.7.0.2/32` -> `127.0.0.1:<port>`, `AllowedIPs = 10.7.0.1/32`).
#[no_mangle]
pub unsafe extern "C" fn machbox_core_render_local_wg_conf(
    client_priv_b64: *const c_char,
    server_pub_b64: *const c_char,
    port: u16,
    out_conf: *mut c_char,
    out_cap: usize,
) -> i32 {
    ffi_guard_i32(std::ptr::null_mut(), || {
        let priv_s = read_required_str(client_priv_b64, "client_priv_b64")?;
        let pub_s = read_required_str(server_pub_b64, "server_pub_b64")?;
        let conf = crate::wg_keygen::render_local_wg_conf(&priv_s, &pub_s, port)
            .map_err(|e| (MACHBOX_ERR_OPERATION_FAILED, e))?;
        write_c_buf(out_conf, out_cap, &conf)
    })
}

/// Evaluates Steam Cloud UFS path mapping + 3-way sync plan (offline-capable, SaveVault-safe).
/// `request_json`: `{ app_id, steam_id, mode, game_dir, wine_prefix_dir?, sandbox_docs_dir?, sandbox_app_support_dir?, ufs?, cloud_files?, last_synced_manifest_sha?, baseline_shas?, policy? }`
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_cloud_plan_json(request_json: *const c_char) -> *mut c_char {
    ffi_guard_json(|| {
        #[derive(Deserialize)]
        struct Req {
            app_id: u32,
            #[serde(default)]
            steam_id: u64,
            #[serde(default)]
            mode: String,
            game_dir: String,
            #[serde(default)]
            wine_prefix_dir: Option<String>,
            #[serde(default)]
            sandbox_docs_dir: Option<String>,
            #[serde(default)]
            sandbox_app_support_dir: Option<String>,
            #[serde(default)]
            ufs: steam::manifest::PicsUfsInfo,
            #[serde(default)]
            cloud_files: Vec<steam::cloud::SteamCloudFileEntry>,
            #[serde(default)]
            last_synced_manifest_sha: Option<String>,
            #[serde(default)]
            baseline_shas: std::collections::BTreeMap<String, String>,
            #[serde(default)]
            policy: Option<String>,
        }
        let raw = read_required_str(request_json, "request_json").map_err(|e| e.1)?;
        let req: Req = serde_json::from_str(&raw).map_err(|e| format!("bad cloud plan request: {e}"))?;
        let game_dir_path = PathBuf::from(&req.game_dir);
        let ufs = if !req.ufs.savefiles.is_empty() || !req.ufs.rootoverrides.is_empty() {
            req.ufs
        } else {
            steam::cloud::load_cached_ufs(&game_dir_path, req.app_id).unwrap_or_default()
        };
        let persisted_state = steam::cloud::load_cloud_sync_state(&game_dir_path, req.app_id);
        let last_sha = req
            .last_synced_manifest_sha
            .filter(|s| !s.trim().is_empty())
            .or_else(|| {
                if persisted_state.last_synced_manifest_sha.is_empty() {
                    None
                } else {
                    Some(persisted_state.last_synced_manifest_sha)
                }
            });
        let baseline_shas = if !req.baseline_shas.is_empty() {
            req.baseline_shas
        } else {
            persisted_state.baseline_shas
        };
        let ctx = steam::cloud::UfsPathContext {
            app_id: req.app_id,
            steam_id: req.steam_id,
            mode: steam::cloud::BootArchMode::from_mode_str(&req.mode),
            game_dir: game_dir_path,
            wine_prefix_dir: req.wine_prefix_dir.filter(|s| !s.is_empty()).map(PathBuf::from),
            sandbox_docs_dir: req.sandbox_docs_dir.filter(|s| !s.is_empty()).map(PathBuf::from),
            sandbox_app_support_dir: req.sandbox_app_support_dir.filter(|s| !s.is_empty()).map(PathBuf::from),
            overrides: ufs.rootoverrides.clone(),
        };
        let local_files = steam::cloud::enumerate_ufs_local_saves(&ctx, &ufs);
        let policy = match req.policy {
            Some(ref s) if !s.trim().is_empty() => steam::cloud::CloudConflictPolicy::from_str_opt(Some(s)),
            _ => steam::cloud::CloudConflictPolicy::from_env(),
        };
        let plan = steam::cloud::plan_cloud_sync(
            &local_files,
            &req.cloud_files,
            last_sha.as_deref(),
            &baseline_shas,
            policy,
        );
        Ok(serde_json::json!({
            "ok": true,
            "remote_storage_dir": ctx.remote_storage_dir(),
            "local_file_count": local_files.len(),
            "ufs_rule_count": ufs.savefiles.len(),
            "last_synced_manifest_sha": last_sha,
            "plan": plan,
        }))
    })
}

/// Checks Steam Cloud file list via the authenticated CM session with hard timeout (`<= 3500 ms`).
/// Returns `{ ok, status: "ready"|"skipped_timeout"|"skipped_offline", change_number?, files? }`.
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_cloud_fetch_list_json(
    app_id: u32,
    synced_change_number: u64,
    session_json: *const c_char,
    timeout_ms: u64,
) -> *mut c_char {
    ffi_guard_json(|| {
        let sess_raw = read_required_str(session_json, "session_json").map_err(|e| e.1)?;
        let session: SteamSession =
            serde_json::from_str(&sess_raw).map_err(|e| format!("bad session_json: {e}"))?;
        let rt = steam::shared_runtime().map_err(|e| e.to_string())?;
        let res = rt.block_on(async move {
            steam::cloud::run_with_prelaunch_timeout(timeout_ms, async move {
                let backend = acquire_shared_cm_backend(session)?;
                let body = steam::cloud::encode_get_app_file_changelist_req(app_id, synced_change_number);
                let resp = backend
                    .call_service_method_checked("Cloud.GetAppFileChangelist#1", body)
                    .await?;
                steam::cloud::decode_get_app_file_changelist_resp(&resp)
            })
            .await
        });
        match res {
            Ok(Some(list)) => Ok(serde_json::json!({
                "ok": true,
                "status": "ready",
                "change_number": list.change_number,
                "files": list.files,
            })),
            Ok(None) => Ok(serde_json::json!({
                "ok": true,
                "status": "skipped_timeout",
                "change_number": synced_change_number,
                "files": [],
            })),
            Err(e) => Ok(serde_json::json!({
                "ok": true,
                "status": "skipped_offline",
                "error": e.to_string(),
                "files": [],
            })),
        }
    })
}

/// Executes real byte-level Steam Cloud `PULL` / `PUSH` with PICS `ufs` rule resolution & caching,
/// mandatory `pre_steam_cloud_pull` SaveVault snapshot, SHA-1 integrity verification, and
/// `remotecache.vdf` + `.machbox_cloud_state_<appid>.json` persistence.
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_cloud_sync_execute_json(
    request_json: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        #[derive(Deserialize)]
        struct Req {
            app_id: u32,
            session_json: String,
            #[serde(default)]
            mode: String,
            game_id: String,
            game_dir: String,
            vault_root: String,
            #[serde(default)]
            source_device: Option<String>,
            #[serde(default)]
            wine_prefix_dir: Option<String>,
            #[serde(default)]
            sandbox_docs_dir: Option<String>,
            #[serde(default)]
            sandbox_app_support_dir: Option<String>,
            #[serde(default)]
            direction: Option<String>,
            #[serde(default)]
            policy: Option<String>,
            #[serde(default)]
            ufs: Option<steam::manifest::PicsUfsInfo>,
            #[serde(default)]
            mock_gateway_base_url: Option<String>,
        }
        let raw = read_required_str(request_json, "request_json").map_err(|e| e.1)?;
        let req: Req =
            serde_json::from_str(&raw).map_err(|e| format!("bad cloud sync execute req: {e}"))?;
        let mock_base = req
            .mock_gateway_base_url
            .filter(|s| !s.trim().is_empty());
        let session: SteamSession = if mock_base.is_some() && req.session_json.trim().is_empty() {
            SteamSession::default()
        } else {
            serde_json::from_str(&req.session_json).map_err(|e| format!("bad session_json: {e}"))?
        };
        let mut steam_id = auth::resolve_session_steam_id(&session);
        if steam_id == 0 && mock_base.is_some() {
            steam_id = 76561198000000001;
        }
        if steam_id == 0 {
            return Err("SteamSession missing valid 64-bit steam_id".to_string());
        }
        let ctx = steam::cloud::UfsPathContext {
            app_id: req.app_id,
            steam_id,
            mode: steam::cloud::BootArchMode::from_mode_str(&req.mode),
            game_dir: PathBuf::from(&req.game_dir),
            wine_prefix_dir: req.wine_prefix_dir.filter(|s| !s.is_empty()).map(PathBuf::from),
            sandbox_docs_dir: req.sandbox_docs_dir.filter(|s| !s.is_empty()).map(PathBuf::from),
            sandbox_app_support_dir: req
                .sandbox_app_support_dir
                .filter(|s| !s.is_empty())
                .map(PathBuf::from),
            overrides: req
                .ufs
                .as_ref()
                .map(|u| u.rootoverrides.clone())
                .unwrap_or_default(),
        };
        let policy = match req.policy {
            Some(ref s) if !s.trim().is_empty() => {
                steam::cloud::CloudConflictPolicy::from_str_opt(Some(s))
            }
            _ => steam::cloud::CloudConflictPolicy::from_env(),
        };
        let direction = req.direction.unwrap_or_else(|| "auto".to_string());
        let source_dev = req.source_device.unwrap_or_else(|| "ios-iphone".to_string());
        let vault_root = PathBuf::from(&req.vault_root);
        let rt = steam::shared_runtime().map_err(|e| e.to_string())?;
        let report = rt.block_on(async move {
            let client = match steam::build_steam_http_client(60, false, steam::has_env_proxy()) {
                Ok(c) => c,
                Err(e) => {
                    return steam::cloud::CloudExecutionReport {
                        ok: false,
                        status: "error".to_string(),
                        direction,
                        app_id: ctx.app_id,
                        steam_id,
                        error: Some(format!("HTTP client init failed: {e}")),
                        ..Default::default()
                    };
                }
            };
            if let Some(ref base) = mock_base {
                return steam::cloud::execute_cloud_sync_mock_http(
                    &ctx,
                    req.ufs,
                    &vault_root,
                    &req.game_id,
                    &source_dev,
                    &direction,
                    policy,
                    base,
                    &client,
                )
                .await;
            }
            let backend = match acquire_shared_cm_backend(session) {
                Ok(b) => b,
                Err(e) => {
                    return steam::cloud::CloudExecutionReport {
                        ok: false,
                        status: "error".to_string(),
                        direction,
                        app_id: ctx.app_id,
                        steam_id,
                        error: Some(format!("CM backend init failed: {e}")),
                        ..Default::default()
                    };
                }
            };
            steam::cloud::execute_cloud_sync_with_cm(
                &ctx,
                req.ufs,
                &vault_root,
                &req.game_id,
                &source_dev,
                &direction,
                policy,
                &backend,
                &client,
            )
            .await
        });
        serde_json::to_value(report).map_err(|e| format!("serialize report: {e}"))
    })
}

/// Inspects live (or mock-gateway) Steam Cloud metadata + maps every file to its concrete local UFS path.
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_cloud_inspect_json(
    request_json: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        #[derive(Deserialize)]
        struct Req {
            app_id: u32,
            #[serde(default)]
            session_json: String,
            #[serde(default)]
            mode: String,
            game_dir: String,
            #[serde(default)]
            wine_prefix_dir: Option<String>,
            #[serde(default)]
            sandbox_docs_dir: Option<String>,
            #[serde(default)]
            sandbox_app_support_dir: Option<String>,
            #[serde(default)]
            timeout_ms: Option<u64>,
            #[serde(default)]
            ufs: Option<steam::manifest::PicsUfsInfo>,
            #[serde(default)]
            mock_gateway_base_url: Option<String>,
        }
        let raw = read_required_str(request_json, "request_json").map_err(|e| e.1)?;
        let req: Req =
            serde_json::from_str(&raw).map_err(|e| format!("bad cloud inspect req: {e}"))?;
        let mock_base = req
            .mock_gateway_base_url
            .filter(|s| !s.trim().is_empty());
        let timeout_ms = req.timeout_ms.unwrap_or(6500);
        let session: SteamSession = if mock_base.is_some() && req.session_json.trim().is_empty() {
            SteamSession::default()
        } else if req.session_json.trim().is_empty() {
            let game_dir = PathBuf::from(&req.game_dir);
            let (ufs, ufs_source) = match req
                .ufs
                .clone()
                .filter(|u| !u.savefiles.is_empty() || !u.rootoverrides.is_empty())
            {
                Some(u) => (u, "request"),
                None => match steam::cloud::load_cached_ufs(&game_dir, req.app_id) {
                    Some(c) => (c, "cache"),
                    None => (steam::manifest::PicsUfsInfo::default(), "none"),
                },
            };
            let ctx_off = steam::cloud::UfsPathContext {
                app_id: req.app_id,
                steam_id: 0,
                mode: steam::cloud::BootArchMode::from_mode_str(&req.mode),
                game_dir: game_dir.clone(),
                wine_prefix_dir: req.wine_prefix_dir.filter(|s| !s.is_empty()).map(PathBuf::from),
                sandbox_docs_dir: req.sandbox_docs_dir.filter(|s| !s.is_empty()).map(PathBuf::from),
                sandbox_app_support_dir: req
                    .sandbox_app_support_dir
                    .filter(|s| !s.is_empty())
                    .map(PathBuf::from),
                overrides: ufs.rootoverrides.clone(),
            };
            let state = steam::cloud::load_cloud_sync_state(&game_dir, req.app_id);
            let report = steam::cloud::build_offline_cloud_inspect_report(
                &ctx_off,
                &ufs,
                ufs_source,
                &state,
                "offline",
                "Not signed in to Steam".to_string(),
            );
            return serde_json::to_value(report).map_err(|e| format!("serialize report: {e}"));
        } else {
            serde_json::from_str(&req.session_json).map_err(|e| format!("bad session_json: {e}"))?
        };
        let mut steam_id = auth::resolve_session_steam_id(&session);
        if steam_id == 0 && mock_base.is_some() {
            steam_id = 76561198000000001;
        }
        let ctx = steam::cloud::UfsPathContext {
            app_id: req.app_id,
            steam_id,
            mode: steam::cloud::BootArchMode::from_mode_str(&req.mode),
            game_dir: PathBuf::from(&req.game_dir),
            wine_prefix_dir: req.wine_prefix_dir.filter(|s| !s.is_empty()).map(PathBuf::from),
            sandbox_docs_dir: req.sandbox_docs_dir.filter(|s| !s.is_empty()).map(PathBuf::from),
            sandbox_app_support_dir: req
                .sandbox_app_support_dir
                .filter(|s| !s.is_empty())
                .map(PathBuf::from),
            overrides: req
                .ufs
                .as_ref()
                .map(|u| u.rootoverrides.clone())
                .unwrap_or_default(),
        };
        let rt = steam::shared_runtime().map_err(|e| e.to_string())?;
        let report = rt.block_on(async move {
            if let Some(ref base) = mock_base {
                let client = match steam::build_steam_http_client(15, false, steam::has_env_proxy()) {
                    Ok(c) => c,
                    Err(e) => {
                        return steam::cloud::CloudInspectReport {
                            ok: false,
                            status: "offline".to_string(),
                            app_id: ctx.app_id,
                            steam_id: ctx.steam_id,
                            checked_at: steam::cloud::now_unix_secs(),
                            source: "mock_gateway".to_string(),
                            error: Some(format!("HTTP client init failed: {e}")),
                            ..Default::default()
                        };
                    }
                };
                return steam::cloud::inspect_cloud_status_mock_http(&ctx, req.ufs, base, &client).await;
            }
            let backend = match acquire_shared_cm_backend(session) {
                Ok(b) => b,
                Err(e) => {
                    let (ufs, ufs_source) = match req
                        .ufs
                        .clone()
                        .filter(|u| !u.savefiles.is_empty() || !u.rootoverrides.is_empty())
                    {
                        Some(u) => (u, "request"),
                        None => match steam::cloud::load_cached_ufs(&ctx.game_dir, ctx.app_id) {
                            Some(c) => (c, "cache"),
                            None => (steam::manifest::PicsUfsInfo::default(), "none"),
                        },
                    };
                    let mut ctx_off = ctx.clone();
                    if ctx_off.overrides.is_empty() && !ufs.rootoverrides.is_empty() {
                        ctx_off.overrides = ufs.rootoverrides.clone();
                    }
                    let state = steam::cloud::load_cloud_sync_state(&ctx_off.game_dir, ctx_off.app_id);
                    return steam::cloud::build_offline_cloud_inspect_report(
                        &ctx_off,
                        &ufs,
                        ufs_source,
                        &state,
                        "valve_cm",
                        format!("CM backend init failed: {e}"),
                    );
                }
            };
            steam::cloud::inspect_cloud_status_with_cm(&ctx, req.ufs, timeout_ms, &backend).await
        });
        serde_json::to_value(report).map_err(|e| format!("serialize report: {e}"))
    })
}

/// Fetches real Steam friends list & persona presence via authenticated CM WebSocket.
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_friends_list_json(
    session_json: *const c_char,
    timeout_ms: u64,
) -> *mut c_char {
    ffi_guard_json(|| {
        let sess_raw = read_required_str(session_json, "session_json").map_err(|e| e.1)?;
        let session: SteamSession =
            serde_json::from_str(&sess_raw).map_err(|e| format!("bad session_json: {e}"))?;
        let rt = steam::shared_runtime().map_err(|e| e.to_string())?;
        let res = rt.block_on(async move {
            let backend = acquire_shared_cm_backend(session)?;
            backend.fetch_friends_list(timeout_ms).await
        });
        match res {
            Ok((cm_responded, friends)) => Ok(serde_json::json!({
                "ok": true,
                "cm_responded": cm_responded,
                "friends_count": friends.len(),
                "friends": friends,
            })),
            Err(e) => Ok(serde_json::json!({
                "ok": false,
                "cm_responded": false,
                "friends_count": 0,
                "friends": [],
                "error": e.to_string(),
            })),
        }
    })
}

/// Manages local Steam Workshop manifest & `appworkshop_<appid>.acf` state and ARM symlink.
/// `request_json`: `{ action: "list"|"set_enabled"|"delete"|"prepare_arm_link", workshop_root, app_id, game_dir?, item_id?, enabled? }`
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_workshop_local_json(request_json: *const c_char) -> *mut c_char {
    ffi_guard_json(|| {
        #[derive(Deserialize)]
        struct Req {
            action: String,
            workshop_root: String,
            app_id: u32,
            #[serde(default)]
            game_dir: Option<String>,
            #[serde(default)]
            item_id: Option<u64>,
            #[serde(default)]
            enabled: Option<bool>,
        }
        let raw = read_required_str(request_json, "request_json").map_err(|e| e.1)?;
        let req: Req = serde_json::from_str(&raw).map_err(|e| format!("bad workshop request: {e}"))?;
        let ws_root = PathBuf::from(&req.workshop_root);
        let mut manifest = steam::workshop::WorkshopManifest::load(&ws_root, req.app_id);

        match req.action.as_str() {
            "set_enabled" => {
                let id = req.item_id.ok_or_else(|| "missing item_id".to_string())?;
                let en = req.enabled.unwrap_or(true);
                let found = manifest.set_enabled(id, en);
                if found {
                    manifest.save_and_sync_acf(&ws_root).map_err(|e| e.to_string())?;
                }
                Ok(serde_json::json!({
                    "ok": found,
                    "items": manifest.items,
                    "enabled_ids": manifest.enabled_installed_ids(&ws_root),
                }))
            }
            "delete" => {
                let id = req.item_id.ok_or_else(|| "missing item_id".to_string())?;
                manifest.delete_item(&ws_root, id).map_err(|e| e.to_string())?;
                Ok(serde_json::json!({
                    "ok": true,
                    "items": manifest.items,
                    "enabled_ids": manifest.enabled_installed_ids(&ws_root),
                }))
            }
            "prepare_arm_link" => {
                let gdir = req.game_dir.ok_or_else(|| "missing game_dir".to_string())?;
                let content_dir = steam::workshop::prepare_arm_workshop_symlink(
                    &ws_root,
                    req.app_id,
                    Path::new(&gdir),
                )
                .map_err(|e| e.to_string())?;
                Ok(serde_json::json!({
                    "ok": true,
                    "content_dir": content_dir,
                }))
            }
            _ => Ok(serde_json::json!({
                "ok": true,
                "items": manifest.items,
                "enabled_ids": manifest.enabled_installed_ids(&ws_root),
            })),
        }
    })
}

/// Queries Steam Workshop (`PublishedFile` service) via CM session.
/// `request_json`: `{ action: "subscribed"|"browse"|"details"|"subscribe"|"unsubscribe", app_id, session_json, order?, query?, page?, item_id?, ids? }`
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_workshop_query_json(request_json: *const c_char) -> *mut c_char {
    ffi_guard_json(|| {
        #[derive(Deserialize)]
        struct Req {
            action: String,
            app_id: u32,
            session_json: String,
            #[serde(default)]
            order: Option<String>,
            #[serde(default)]
            query: Option<String>,
            #[serde(default)]
            page: Option<u32>,
            #[serde(default)]
            item_id: Option<u64>,
            #[serde(default)]
            ids: Option<Vec<u64>>,
        }
        let raw = read_required_str(request_json, "request_json").map_err(|e| e.1)?;
        let req: Req = serde_json::from_str(&raw).map_err(|e| format!("bad workshop query: {e}"))?;
        let session: SteamSession =
            serde_json::from_str(&req.session_json).map_err(|e| format!("bad session_json: {e}"))?;
        let steam_id = auth::resolve_session_steam_id(&session);
        let rt = steam::shared_runtime().map_err(|e| e.to_string())?;
        let page_num = req.page.unwrap_or(1).max(1);

        let val = rt
            .block_on(async move {
                let backend = acquire_shared_cm_backend(session)?;
                match req.action.as_str() {
                    "subscribed" => {
                        let body = steam::workshop::encode_get_user_files_req(steam_id, req.app_id, page_num);
                        let resp = backend.call_service_method("PublishedFile.GetUserFiles#1", body).await?;
                        let page = steam::workshop::decode_workshop_page(&resp, 3, Some(1))?;
                        Ok::<_, steam::SteamError>(serde_json::json!({ "ok": true, "total": page.total, "items": page.items }))
                    }
                    "details" => {
                        let ids = req.ids.unwrap_or_else(|| req.item_id.into_iter().collect());
                        let body = steam::workshop::encode_get_details_req(req.app_id, &ids);
                        let resp = backend.call_service_method("PublishedFile.GetDetails#1", body).await?;
                        let page = steam::workshop::decode_workshop_page(&resp, 1, None)?;
                        Ok(serde_json::json!({ "ok": true, "total": page.items.len(), "items": page.items }))
                    }
                    "subscribe" => {
                        let id = req.item_id.ok_or_else(|| steam::SteamError::InvalidInput("missing item_id".to_string()))?;
                        let body = steam::workshop::encode_subscription_req(id, req.app_id);
                        let _ = backend.call_service_method("PublishedFile.Subscribe#1", body).await?;
                        Ok(serde_json::json!({ "ok": true, "item_id": id }))
                    }
                    "unsubscribe" => {
                        let id = req.item_id.ok_or_else(|| steam::SteamError::InvalidInput("missing item_id".to_string()))?;
                        let body = steam::workshop::encode_subscription_req(id, req.app_id);
                        let _ = backend.call_service_method("PublishedFile.Unsubscribe#1", body).await?;
                        Ok(serde_json::json!({ "ok": true, "item_id": id }))
                    }
                    _ => {
                        let ord = steam::workshop::WorkshopQueryOrder::from_str_lossy(
                            req.order.as_deref().unwrap_or("trend"),
                        );
                        let body = steam::workshop::encode_query_files_req(
                            req.app_id,
                            ord,
                            req.query.as_deref().unwrap_or(""),
                            page_num,
                        );
                        let resp = backend.call_service_method("PublishedFile.QueryFiles#1", body).await?;
                        let page = steam::workshop::decode_workshop_page(&resp, 2, Some(1))?;
                        Ok(serde_json::json!({ "ok": true, "total": page.total, "items": page.items }))
                    }
                }
            })
            .map_err(|e| e.to_string())?;
        Ok(val)
    })
}

/// Downloads a Steam Workshop item using either:
/// - Depot Manifest backend (`hcontent_file != 0`, reusing `download_depot_manifest_with_backend`)
/// - Legacy direct URL backend (`file_url`, HTTPS stream + `extract_zip_utf8_nfc` for `.zip`)
/// and updates `machbox_workshop_manifest.json` + `appworkshop_<appid>.acf`.
/// `request_json`: `{ workshop_root, item: WorkshopItem, session_json? }`
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_workshop_download_json(request_json: *const c_char) -> *mut c_char {
    ffi_guard_json(|| {
        #[derive(Deserialize)]
        struct Req {
            workshop_root: String,
            item: steam::workshop::WorkshopItem,
            #[serde(default)]
            session_json: Option<String>,
        }
        let raw = read_required_str(request_json, "request_json").map_err(|e| e.1)?;
        let req: Req = serde_json::from_str(&raw).map_err(|e| format!("bad workshop download request: {e}"))?;
        let ws_root = PathBuf::from(&req.workshop_root);
        let item = req.item;
        let app_id = item.app_id;
        let rt = steam::shared_runtime().map_err(|e| e.to_string())?;

        let (item_dir, size_bytes) = if item.hcontent_file != 0 {
            let sess_raw = req
                .session_json
                .filter(|s| !s.trim().is_empty())
                .ok_or_else(|| "session_json required for depot-manifest Workshop download".to_string())?;
            let session: SteamSession =
                serde_json::from_str(&sess_raw).map_err(|e| format!("bad session_json: {e}"))?;
            let out_dir = steam::workshop::WorkshopAcfRecord::item_dir(&ws_root, app_id, item.id);
            let manifest_id = item.hcontent_file;
            rt.block_on(async move {
                let backend = acquire_shared_cm_backend(session)?;
                let depot_key = backend.fetch_depot_key(app_id, app_id).await?;
                let manifest = backend
                    .fetch_depot_manifest(app_id, app_id, manifest_id, Some(&depot_key))
                    .await?;
                let servers = backend.fetch_cdn_servers().await?;
                let cdn: Arc<dyn crate::steam::cm::CdnTransport> = Arc::new(HttpCdnTransport::new()?);
                let cancel = Arc::new(std::sync::atomic::AtomicBool::new(false));
                let receipt = download_depot_manifest_with_backend(
                    app_id,
                    &manifest,
                    &depot_key,
                    &servers,
                    cdn,
                    Some(backend),
                    &out_dir,
                    cancel,
                    DownloadConfig::default(),
                    |_, _| {},
                )
                .await?;
                Ok::<_, steam::SteamError>((out_dir, receipt.bytes_written))
            })
            .map_err(|e| e.to_string())?
        } else {
            let client = steam::build_steam_http_client(60, false, steam::has_env_proxy())
                .map_err(|e| e.to_string())?;
            rt.block_on(steam::workshop::download_legacy_workshop_item(&client, &ws_root, &item))
                .map_err(|e| e.to_string())?
        };

        let mut manifest = steam::workshop::WorkshopManifest::load(&ws_root, app_id);
        let entry = steam::workshop::WorkshopManifestItem {
            id: item.id,
            title: item.title,
            enabled: true,
            installed: true,
            size_bytes,
            time_updated: item.time_updated,
            manifest_id: item.hcontent_file,
        };
        if let Some(existing) = manifest.items.iter_mut().find(|i| i.id == item.id) {
            *existing = entry;
        } else {
            manifest.items.push(entry);
        }
        manifest.save_and_sync_acf(&ws_root).map_err(|e| e.to_string())?;

        Ok(serde_json::json!({
            "ok": true,
            "item_id": item.id,
            "app_id": app_id,
            "item_dir": item_dir,
            "size_bytes": size_bytes,
        }))
    })
}

/// Requests a Valve-signed `EncryptedAppTicket` via CM `EMsg 1030/1031` and writes raw bytes to `out_path`.
/// When `MACHBOX_TICKET_BRIDGE_LOOPBACK_TEST=1` (or legacy `MACHBOX_DENUVO_PROBE_LOOPBACK=1`) is set,
/// constructs a deterministic signed loopback test ticket echoing `userdata` right inside this Rust FFI
/// so dynamic cross-dylib `dlsym` -> FFI -> guest IPC can be verified end-to-end without Valve creds.
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_request_encrypted_app_ticket_json(
    app_id: u32,
    userdata_b64: *const c_char,
    session_json: *const c_char,
    out_path: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        use base64::Engine as _;
        use sha2::{Digest, Sha256};

        let out_p = if out_path.is_null() {
            String::new()
        } else {
            CStr::from_ptr(out_path)
                .to_string_lossy()
                .trim()
                .to_string()
        };
        let ud_b64 = if userdata_b64.is_null() {
            String::new()
        } else {
            CStr::from_ptr(userdata_b64)
                .to_string_lossy()
                .trim()
                .to_string()
        };
        let userdata = if ud_b64.is_empty() {
            Vec::new()
        } else {
            base64::engine::general_purpose::STANDARD
                .decode(&ud_b64)
                .map_err(|e| format!("invalid userdata_b64: {e}"))?
        };

        let write_ticket_atomic = |dst_path: &str, bytes: &[u8]| -> Result<(), String> {
            if dst_path.is_empty() {
                return Ok(());
            }
            let dst = Path::new(dst_path);
            if let Some(parent) = dst.parent() {
                std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
            }
            let tmp = dst.with_extension("bin.tmp");
            std::fs::write(&tmp, bytes).map_err(|e| e.to_string())?;
            std::fs::rename(&tmp, dst).map_err(|e| e.to_string())
        };

        let loopback_on = std::env::var("MACHBOX_TICKET_BRIDGE_LOOPBACK_TEST")
            .ok()
            .as_deref()
            == Some("1")
            || std::env::var("MACHBOX_DENUVO_PROBE_LOOPBACK").ok().as_deref() == Some("1");
        if loopback_on {
            let mut ticket = Vec::with_capacity(32 + 4 + 32 + 4 + userdata.len());
            ticket.extend_from_slice(b"MACHBOX_LOOPBACK_TEST_TICKET_V1\0");
            ticket.extend_from_slice(&app_id.to_le_bytes());
            let mut hasher = Sha256::new();
            hasher.update(b"MACHBOX_LOOPBACK_HMAC_V1");
            hasher.update(app_id.to_le_bytes());
            hasher.update(&userdata);
            let digest = hasher.finalize();
            ticket.extend_from_slice(&digest);
            ticket.extend_from_slice(&(userdata.len() as u32).to_le_bytes());
            ticket.extend_from_slice(&userdata);
            write_ticket_atomic(&out_p, &ticket)?;
            let ticket_b64 = base64::engine::general_purpose::STANDARD.encode(&ticket);
            return Ok(serde_json::json!({
                "ok": true,
                "eresult": 1,
                "loopback": true,
                "app_id": app_id,
                "ticket_len": ticket.len(),
                "ticket_b64": ticket_b64,
                "path": out_p,
            }));
        }

        let sess_raw = if session_json.is_null() {
            String::new()
        } else {
            CStr::from_ptr(session_json)
                .to_string_lossy()
                .trim()
                .to_string()
        };
        if sess_raw.is_empty() {
            return Ok(serde_json::json!({
                "ok": false,
                "eresult": 3,
                "error_code": "AUTH_REQUIRED",
                "error": "No active Steam session",
            }));
        }
        let session: SteamSession = match serde_json::from_str(&sess_raw) {
            Ok(s) => s,
            Err(e) => {
                return Ok(serde_json::json!({
                    "ok": false,
                    "eresult": 3,
                    "error_code": "AUTH_REQUIRED",
                    "error": format!("invalid session_json: {e}"),
                }));
            }
        };
        if session.refresh_token.trim().is_empty() && session.access_token.trim().is_empty() {
            return Ok(serde_json::json!({
                "ok": false,
                "eresult": 3,
                "error_code": "AUTH_REQUIRED",
                "error": "Steam session missing valid tokens",
            }));
        }
        if out_p.is_empty() {
            return Err("missing out_path".to_string());
        }
        let rt = steam::shared_runtime().map_err(|e| e.to_string())?;
        let ticket = rt
            .block_on(steam::cm::request_encrypted_app_ticket(
                &session, app_id, &userdata,
            ))
            .map_err(|e| e.to_string())?;
        write_ticket_atomic(&out_p, &ticket)?;
        let ticket_b64 = base64::engine::general_purpose::STANDARD.encode(&ticket);
        Ok(serde_json::json!({
            "ok": true,
            "eresult": 1,
            "app_id": app_id,
            "ticket_len": ticket.len(),
            "ticket_b64": ticket_b64,
            "path": out_p,
        }))
    })
}

/// Derives a deterministic constant Windows hardware fingerprint for DenuvoCompat (5/24h quota safety).
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_denuvo_derive_hwfp_json(
    device_salt: *const c_char,
    app_id: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let salt = read_required_str(device_salt, "device_salt").map_err(|(_, m)| m)?;
        let aid = read_required_str(app_id, "app_id").map_err(|(_, m)| m)?;
        let fp = save_vault::derive_windows_hw_fingerprint(&salt, &aid);
        serde_json::to_value(fp).map_err(|e| e.to_string())
    })
}

/// Backs up Denuvo offline activation tokens from a Wine prefix into `vault_token_dir`.
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_denuvo_vault_backup_json(
    prefix_root: *const c_char,
    vault_token_dir: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let p = read_required_str(prefix_root, "prefix_root").map_err(|(_, m)| m)?;
        let v = read_required_str(vault_token_dir, "vault_token_dir").map_err(|(_, m)| m)?;
        let n = save_vault::backup_denuvo_tokens(Path::new(&p), Path::new(&v))
            .map_err(|e| e.to_string())?;
        Ok(serde_json::json!({ "ok": true, "copied": n }))
    })
}

/// Restores missing Denuvo offline activation tokens from `vault_token_dir` into a Wine prefix.
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_denuvo_vault_restore_json(
    vault_token_dir: *const c_char,
    prefix_root: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let v = read_required_str(vault_token_dir, "vault_token_dir").map_err(|(_, m)| m)?;
        let p = read_required_str(prefix_root, "prefix_root").map_err(|(_, m)| m)?;
        let n = save_vault::restore_denuvo_tokens_if_missing(Path::new(&v), Path::new(&p))
            .map_err(|e| e.to_string())?;
        Ok(serde_json::json!({ "ok": true, "restored": n }))
    })
}

/// Checks status of cached official Valve Windows Steam client components (~73 MB).
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_client_components_status_json(
    cache_root: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let c = read_required_str(cache_root, "cache_root").map_err(|(_, m)| m)?;
        let st = steam::client_runtime::status_in_cache(Path::new(&c));
        serde_json::to_value(st).map_err(|e| e.to_string())
    })
}

/// Downloads/verifies Valve's 3 pinned client archives (~73 MB) and optionally installs them into `prefix_root`.
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_client_components_install_json(
    cache_root: *const c_char,
    prefix_root: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let c = read_required_str(cache_root, "cache_root").map_err(|(_, m)| m)?;
        let rt = steam::shared_runtime().map_err(|e| e.to_string())?;
        let mut st = rt
            .block_on(steam::client_runtime::download_and_verify_components(Path::new(&c)))
            .map_err(|e| e.to_string())?;
        if !prefix_root.is_null() {
            let p = CStr::from_ptr(prefix_root).to_string_lossy().trim().to_string();
            if !p.is_empty() {
                st = steam::client_runtime::install_components_into_prefix(Path::new(&c), Path::new(&p))
                    .map_err(|e| e.to_string())?;
            }
        }
        let mut val = serde_json::to_value(st).map_err(|e| e.to_string())?;
        if let Some(obj) = val.as_object_mut() {
            obj.insert("ok".to_string(), serde_json::Value::Bool(true));
        }
        Ok(val)
    })
}

/// Controls the host `SteamConnectionGate` (prevents dual CM logon while `OnlineMadeiraDock` runs).
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_steam_connection_gate_set_json(
    held_for_dock: bool,
) -> *mut c_char {
    ffi_guard_json(|| {
        let gate = steam::cm::SteamConnectionGate::global();
        let prev = gate.set_held_for_dock(held_for_dock);
        if held_for_dock {
            if let Ok(rt) = steam::shared_runtime() {
                if let Ok(t) = HybridAuthTransport::shared() {
                    rt.block_on(t.reset_cm_connection());
                }
            }
        }
        Ok(serde_json::json!({
            "ok": true,
            "held_for_dock": held_for_dock,
            "previous": prev,
        }))
    })
}

/// Resolves declarative x86_64 compatibility & performance profile JSON.
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_x86_resolve_compat_profile_json(
    input_json: *const c_char,
    profiles_json_path: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let inp_str = read_required_str(input_json, "input_json").map_err(|(_, m)| m)?;
        let inp: crate::x86_profiles::X86ProfileInput =
            serde_json::from_str(&inp_str).map_err(|e| format!("invalid input_json: {e}"))?;
        let custom_json = if !profiles_json_path.is_null() {
            let p = CStr::from_ptr(profiles_json_path)
                .to_string_lossy()
                .trim()
                .to_string();
            if !p.is_empty() {
                std::fs::read_to_string(&p).ok()
            } else {
                None
            }
        } else {
            None
        };
        let resolved = crate::x86_profiles::resolve_x86_compat_profile(
            &inp,
            custom_json.as_deref(),
        );
        let mut val = serde_json::to_value(resolved).map_err(|e| e.to_string())?;
        if let Some(obj) = val.as_object_mut() {
            obj.insert("ok".to_string(), serde_json::Value::Bool(true));
        }
        Ok(val)
    })
}

/// Packs all `*.binaryarchive` files in `dir_path` into an `MBSC` bundle at `out_bundle_path`.
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_shader_bundle_pack_dir_json(
    dir_path: *const c_char,
    out_bundle_path: *const c_char,
    engine_build_id: *const c_char,
    gpu_family: *const c_char,
    os_version: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let dir_s = read_required_str(dir_path, "dir_path").map_err(|(_, m)| m)?;
        let out_s = read_required_str(out_bundle_path, "out_bundle_path").map_err(|(_, m)| m)?;
        let eng_s = read_required_str(engine_build_id, "engine_build_id").map_err(|(_, m)| m)?;
        let gpu_s = read_required_str(gpu_family, "gpu_family").map_err(|(_, m)| m)?;
        let os_s = if os_version.is_null() {
            "unknown".to_string()
        } else {
            CStr::from_ptr(os_version).to_string_lossy().into_owned()
        };

        let mut raw_entries: Vec<(String, Vec<u8>)> = Vec::new();
        for entry in std::fs::read_dir(&dir_s).map_err(|e| format!("read_dir({dir_s}): {e}"))? {
            let entry = entry.map_err(|e| e.to_string())?;
            let path = entry.path();
            if !path.is_file() {
                continue;
            }
            let name = match path.file_name().and_then(|n| n.to_str()) {
                Some(n) => n.to_string(),
                None => continue,
            };
            if !name.ends_with(".binaryarchive") {
                continue;
            }
            let bytes = std::fs::read(&path).map_err(|e| format!("read({name}): {e}"))?;
            if !bytes.is_empty() {
                raw_entries.push((name, bytes));
            }
        }
        raw_entries.sort_by(|a, b| a.0.cmp(&b.0));
        if raw_entries.is_empty() {
            return Err("no non-empty .binaryarchive files found".to_string());
        }
        let refs: Vec<(&str, &[u8])> = raw_entries
            .iter()
            .map(|(n, b)| (n.as_str(), b.as_slice()))
            .collect();
        let spec = crate::shader_cache_bundle::BundleSpec {
            engine_build_id: eng_s,
            gpu_family: gpu_s,
            os_version: os_s,
        };
        let blob = crate::shader_cache_bundle::pack_bundle(&spec, &refs)
            .map_err(|e| e.to_string())?;
        let tmp_path = format!("{out_s}.tmp");
        std::fs::write(&tmp_path, &blob).map_err(|e| format!("write({tmp_path}): {e}"))?;
        std::fs::rename(&tmp_path, &out_s).map_err(|e| format!("rename({out_s}): {e}"))?;
        Ok(serde_json::json!({
            "ok": true,
            "entry_count": raw_entries.len(),
            "bundle_bytes": blob.len(),
            "out_bundle_path": out_s,
        }))
    })
}

/// Verifies an `MBSC` bundle file against `expected_engine_build_id` and `expected_gpu_family`.
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_shader_bundle_verify_file_json(
    bundle_path: *const c_char,
    expected_engine_build_id: *const c_char,
    expected_gpu_family: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let bp = read_required_str(bundle_path, "bundle_path").map_err(|(_, m)| m)?;
        let eng_s = read_required_str(expected_engine_build_id, "expected_engine_build_id")
            .map_err(|(_, m)| m)?;
        let gpu_s =
            read_required_str(expected_gpu_family, "expected_gpu_family").map_err(|(_, m)| m)?;
        let blob = std::fs::read(&bp).map_err(|e| format!("read({bp}): {e}"))?;
        let target = crate::shader_cache_bundle::ExpectedTarget {
            engine_build_id: eng_s,
            gpu_family: gpu_s,
        };
        let manifest = crate::shader_cache_bundle::verify_bundle(&blob, &target)
            .map_err(|e| e.to_string())?;
        Ok(serde_json::json!({
            "ok": true,
            "entry_count": manifest.entry_count,
            "engine_build_id": manifest.engine_build_id,
            "gpu_family": manifest.gpu_family,
            "os_version": manifest.os_version,
            "bundle_bytes": blob.len(),
        }))
    })
}

/// Verifies and unpacks an `MBSC` bundle into `dest_dir_path` (atomic temp + rename per entry).
/// Ownership: Heap-allocated JSON string — caller MUST free with `machbox_free_string`.
#[no_mangle]
pub unsafe extern "C" fn machbox_shader_bundle_unpack_dir_json(
    bundle_path: *const c_char,
    dest_dir_path: *const c_char,
    expected_engine_build_id: *const c_char,
    expected_gpu_family: *const c_char,
) -> *mut c_char {
    ffi_guard_json(|| {
        let bp = read_required_str(bundle_path, "bundle_path").map_err(|(_, m)| m)?;
        let dest = read_required_str(dest_dir_path, "dest_dir_path").map_err(|(_, m)| m)?;
        let eng_s = read_required_str(expected_engine_build_id, "expected_engine_build_id")
            .map_err(|(_, m)| m)?;
        let gpu_s =
            read_required_str(expected_gpu_family, "expected_gpu_family").map_err(|(_, m)| m)?;
        let blob = std::fs::read(&bp).map_err(|e| format!("read({bp}): {e}"))?;
        let target = crate::shader_cache_bundle::ExpectedTarget {
            engine_build_id: eng_s,
            gpu_family: gpu_s,
        };
        let (manifest, entries) = crate::shader_cache_bundle::unpack_bundle(&blob, &target)
            .map_err(|e| e.to_string())?;
        std::fs::create_dir_all(&dest).map_err(|e| format!("create_dir_all({dest}): {e}"))?;
        let mut unpacked_bytes: u64 = 0;
        for (name, bytes) in entries {
            // Strict single-segment filename check (prevent path traversal).
            if name.is_empty() || name.contains('/') || name.contains('\\') || name == "." || name == ".." {
                return Err(format!("unsafe entry name in bundle: '{name}'"));
            }
            let final_path = std::path::Path::new(&dest).join(&name);
            let tmp_path = std::path::Path::new(&dest).join(format!("{name}.tmp"));
            std::fs::write(&tmp_path, &bytes).map_err(|e| format!("write({name}.tmp): {e}"))?;
            std::fs::rename(&tmp_path, &final_path).map_err(|e| format!("rename({name}): {e}"))?;
            unpacked_bytes += bytes.len() as u64;
        }
        Ok(serde_json::json!({
            "ok": true,
            "entry_count": manifest.entry_count,
            "unpacked_bytes": unpacked_bytes,
            "dest_dir_path": dest,
            "gpu_family": manifest.gpu_family,
        }))
    })
}

#[cfg(test)]
mod engine_inspector_ffi_tests {
    use super::*;
    use std::ffi::CString;
    use std::io::Write;

    fn make_pe(il_only: bool) -> Vec<u8> {
        let mut buf = vec![0u8; 0x600];
        buf[0..2].copy_from_slice(b"MZ");
        buf[0x3C..0x40].copy_from_slice(&0x80u32.to_le_bytes());
        buf[0x80..0x84].copy_from_slice(b"PE\0\0");
        buf[0x84..0x86].copy_from_slice(&0x8664u16.to_le_bytes());
        buf[0x86..0x88].copy_from_slice(&1u16.to_le_bytes());
        buf[0x94..0x96].copy_from_slice(&0xF0u16.to_le_bytes());
        buf[0x96..0x98].copy_from_slice(&0x0022u16.to_le_bytes());
        buf[0x98..0x9A].copy_from_slice(&0x020Bu16.to_le_bytes());
        buf[0x104..0x108].copy_from_slice(&16u32.to_le_bytes());
        buf[0x188..0x190].copy_from_slice(b".text\0\0\0");
        buf[0x190..0x194].copy_from_slice(&0x400u32.to_le_bytes());
        buf[0x194..0x198].copy_from_slice(&0x1000u32.to_le_bytes());
        buf[0x198..0x19C].copy_from_slice(&0x400u32.to_le_bytes());
        buf[0x19C..0x1A0].copy_from_slice(&0x200u32.to_le_bytes());
        if il_only {
            buf[0x178..0x17C].copy_from_slice(&0x1000u32.to_le_bytes());
            buf[0x17C..0x180].copy_from_slice(&0x48u32.to_le_bytes());
            buf[0x200..0x204].copy_from_slice(&0x48u32.to_le_bytes());
            buf[0x210..0x214].copy_from_slice(&1u32.to_le_bytes());
        }
        buf
    }

    unsafe fn call_inspect(dir: &Path) -> serde_json::Value {
        let c = CString::new(dir.to_string_lossy().as_bytes()).unwrap();
        let ptr = machbox_inspect_game_engine_json(c.as_ptr());
        assert!(!ptr.is_null());
        let s = CStr::from_ptr(ptr).to_string_lossy().into_owned();
        machbox_free_string(ptr);
        serde_json::from_str(&s).expect("valid JSON")
    }

    #[test]
    fn test_ffi_engine_inspector_godot_love_fna_and_null() {
        unsafe {
            let nptr = machbox_inspect_game_engine_json(std::ptr::null());
            assert!(!nptr.is_null());
            let ns = CStr::from_ptr(nptr).to_string_lossy().into_owned();
            machbox_free_string(nptr);
            let nv: serde_json::Value = serde_json::from_str(&ns).unwrap();
            assert_eq!(nv["ok"], false);

            let base = std::env::temp_dir().join(format!("mb_ffi_eng_{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&base);

            // Godot 4 embedded PCK
            let gdir = base.join("godot4");
            std::fs::create_dir_all(&gdir).unwrap();
            let mut exe = make_pe(false);
            let mut pck = Vec::new();
            pck.extend_from_slice(b"GDPC");
            pck.extend_from_slice(&2u32.to_le_bytes());
            pck.extend_from_slice(&4u32.to_le_bytes());
            pck.extend_from_slice(&6u32.to_le_bytes());
            pck.extend_from_slice(&3u32.to_le_bytes());
            pck.extend_from_slice(&[0u8; 64]);
            exe.extend_from_slice(&pck);
            exe.extend_from_slice(&(pck.len() as u64).to_le_bytes());
            exe.extend_from_slice(b"GDPC");
            std::fs::write(gdir.join("Game.exe"), &exe).unwrap();
            let gv = call_inspect(&gdir);
            assert_eq!(gv["ok"], true);
            assert_eq!(gv["runner"], "godot4");
            assert_eq!(gv["on_device_arm_ready"], true);

            // Love2D fused PE + ZIP
            let ldir = base.join("love2d");
            std::fs::create_dir_all(&ldir).unwrap();
            let mut lexe = make_pe(false);
            let mut zbuf = Vec::new();
            {
                let mut zw = zip::ZipWriter::new(std::io::Cursor::new(&mut zbuf));
                zw.start_file("main.lua", zip::write::SimpleFileOptions::default())
                    .unwrap();
                zw.write_all(b"function love.draw() end\n").unwrap();
                zw.finish().unwrap();
            }
            lexe.extend_from_slice(&zbuf);
            std::fs::write(ldir.join("Demo.exe"), &lexe).unwrap();
            std::fs::write(ldir.join("love.dll"), make_pe(false)).unwrap();
            let lv = call_inspect(&ldir);
            assert_eq!(lv["ok"], true);
            assert_eq!(lv["runner"], "love2d");
            assert_eq!(lv["on_device_arm_ready"], true);

            // FNA pure-IL allowlist + unknown DLL veto
            let fdir = base.join("fna");
            std::fs::create_dir_all(&fdir).unwrap();
            std::fs::write(fdir.join("Game.exe"), make_pe(true)).unwrap();
            std::fs::write(fdir.join("FNA.dll"), make_pe(true)).unwrap();
            std::fs::write(fdir.join("SDL2.dll"), make_pe(false)).unwrap();
            std::fs::write(fdir.join("FNA3D.dll"), make_pe(false)).unwrap();
            std::fs::write(fdir.join("FAudio.dll"), make_pe(false)).unwrap();
            let fv = call_inspect(&fdir);
            assert_eq!(fv["ok"], true);
            assert_eq!(fv["runner"], "fna_interp");
            assert_eq!(fv["on_device_arm_ready"], true);
            std::fs::write(fdir.join("UnknownNative.dll"), make_pe(false)).unwrap();
            let fv2 = call_inspect(&fdir);
            assert_eq!(fv2["on_device_arm_ready"], false);
            assert_eq!(fv2["requires_x86_fallback"], true);

            let _ = std::fs::remove_dir_all(&base);
        }
    }
}

