//! Pure-Rust Steam authentication, CM/PICS pre-flight inspection, and streaming CDN downloader.
//!
//! Zero external `.NET`/CLI subprocesses (`DepotDownloader` is no longer spawned),
//! zero `openssl-sys` / `aws-lc-sys` / `zstd-sys` C dependencies, and bounded in-flight
//! memory (`<= 32 MB`) with cross-platform `pwrite` in-place assembly and instant cancellation.

pub mod auth;
pub mod cm;
pub mod crypto;
pub mod downloader;
pub mod manifest;
pub mod planner;
pub mod proto;
pub mod store;

use std::collections::HashMap;
use std::fmt;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

/// FFI/operation error classification for Steam subsystems.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SteamError {
    Cancelled,
    AuthRequired(String),
    Network(String),
    ZipSlip(String),
    InvalidInput(String),
    Crypto(String),
    Protocol(String),
    Io(String),
}

impl SteamError {
    /// Returns the numeric `MACHBOX_ERR_*` code matching `ffi.rs`.
    pub fn ffi_code(&self) -> i32 {
        match self {
            SteamError::Cancelled => -6,
            SteamError::AuthRequired(_) => -7,
            SteamError::Network(_) => -8,
            SteamError::ZipSlip(_) => -4,
            SteamError::InvalidInput(_)
            | SteamError::Crypto(_)
            | SteamError::Protocol(_)
            | SteamError::Io(_) => -5,
        }
    }
}

impl fmt::Display for SteamError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            SteamError::Cancelled => write!(f, "operation cancelled by caller"),
            SteamError::AuthRequired(m) => write!(f, "steam auth required: {m}"),
            SteamError::Network(m) => write!(f, "steam network error: {m}"),
            SteamError::ZipSlip(m) => write!(f, "unsafe path rejected: {m}"),
            SteamError::InvalidInput(m) => write!(f, "invalid input: {m}"),
            SteamError::Crypto(m) => write!(f, "steam crypto/verification error: {m}"),
            SteamError::Protocol(m) => write!(f, "steam protocol error: {m}"),
            SteamError::Io(m) => write!(f, "io error: {m}"),
        }
    }
}

impl std::error::Error for SteamError {}

impl From<std::io::Error> for SteamError {
    fn from(e: std::io::Error) -> Self {
        SteamError::Io(e.to_string())
    }
}

/// Redacts sensitive values so tokens, passwords, and depot keys never enter logs.
#[inline]
pub fn redact_secret(_secret: &str) -> &'static str {
    "[REDACTED]"
}

/// Sanitizes an arbitrary message string by scrubbing any sensitive substrings.
pub fn sanitize_error_msg(msg: &str, secrets: &[&str]) -> String {
    let mut out = msg.to_string();
    for s in secrets {
        if !s.is_empty() && s.len() >= 4 {
            out = out.replace(s, "[REDACTED]");
        }
    }
    out
}

static SHARED_RUNTIME: OnceLock<Result<tokio::runtime::Runtime, String>> = OnceLock::new();

#[allow(deprecated)]
pub(crate) fn ring_crypto_provider() -> rustls::crypto::CryptoProvider {
    rustls::crypto::ring::default_provider()
}

/// Ensures the process-wide `rustls` `ring` CryptoProvider is installed cleanly.
pub fn ensure_crypto_provider() {
    #[allow(deprecated)]
    let _ = rustls::crypto::ring::default_provider().install_default();
}

/// Returns the process-wide shared Tokio runtime with bounded worker threads (2 on iOS, 4 elsewhere).
///
/// Ensures the `rustls` `ring` CryptoProvider is installed once prior to TLS handshakes.
pub fn shared_runtime() -> Result<&'static tokio::runtime::Runtime, SteamError> {
    let res = SHARED_RUNTIME.get_or_init(|| {
        ensure_crypto_provider();
        let workers = if cfg!(target_os = "ios") { 2 } else { 4 };
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(workers)
            .thread_name("machbox-steam")
            .enable_all()
            .build()
            .map_err(|e| format!("failed to build tokio runtime: {e}"))
    });
    match res {
        Ok(rt) => Ok(rt),
        Err(msg) => Err(SteamError::Network(msg.clone())),
    }
}

static NEXT_TASK_ID: AtomicU64 = AtomicU64::new(1);
static TASK_REGISTRY: OnceLock<Mutex<HashMap<u64, Arc<AtomicBool>>>> = OnceLock::new();

fn registry() -> &'static Mutex<HashMap<u64, Arc<AtomicBool>>> {
    TASK_REGISTRY.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Allocates a fresh unique non-zero task identifier.
pub fn allocate_task_id() -> u64 {
    NEXT_TASK_ID.fetch_add(1, Ordering::Relaxed)
}

/// Registers a task cancellation token for `task_id` (if `task_id == 0`, generates a new one).
pub fn register_task(task_id: u64) -> (u64, Arc<AtomicBool>) {
    let id = if task_id == 0 {
        allocate_task_id()
    } else {
        task_id
    };
    let flag = Arc::new(AtomicBool::new(false));
    if let Ok(mut guard) = registry().lock() {
        guard.insert(id, flag.clone());
    }
    (id, flag)
}

/// Signals an active download/plan task to cancel ASAP. Returns `true` if the task was registered.
pub fn cancel_task(task_id: u64) -> bool {
    if task_id == 0 {
        return false;
    }
    if let Ok(guard) = registry().lock() {
        if let Some(flag) = guard.get(&task_id) {
            flag.store(true, Ordering::SeqCst);
            return true;
        }
    }
    false
}

/// Unregisters `task_id` after completion or abort.
pub fn unregister_task(task_id: u64) {
    if task_id == 0 {
        return;
    }
    if let Ok(mut guard) = registry().lock() {
        guard.remove(&task_id);
    }
}

/// RAII guard that removes a registered task when dropped.
pub struct TaskRegistrationGuard {
    task_id: u64,
    cancel: Arc<AtomicBool>,
}

impl TaskRegistrationGuard {
    pub fn new(task_id: u64) -> Self {
        let (id, cancel) = register_task(task_id);
        Self {
            task_id: id,
            cancel,
        }
    }

    pub fn task_id(&self) -> u64 {
        self.task_id
    }

    pub fn cancel_flag(&self) -> &Arc<AtomicBool> {
        &self.cancel
    }
}

impl Drop for TaskRegistrationGuard {
    fn drop(&mut self) {
        unregister_task(self.task_id);
    }
}
