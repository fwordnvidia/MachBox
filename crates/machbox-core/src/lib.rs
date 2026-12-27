//! SPDX-License-Identifier: MIT OR GPL-3.0-or-later
//!
//! Cross-platform pure-Rust core library for MachBox.
//!
//! Provides Mach-O parsing/retagging with the iOS XNU new-inode safety contract,
//! stub dylib emission, iOS SDK symbol gap analysis, ARM64 reservation scanning,
//! L0-L5 engine inspection, UTF-8 NFC ZIP64 archive handling, L1/L2 offline repack,
//! VDF/appinfo parsing, Save Vault 6-layer protection, and a panic-safe C FFI.

pub mod archive;
pub mod engine_inspector;
pub mod gap;
pub mod inspector;
pub mod macho;
pub mod offline_port_advisor;
pub mod repack;
pub mod save_vault;
pub mod scan_reservations;
pub mod shader_cache_bundle;
pub mod stage;
pub mod steam;
pub mod stub;
pub mod vdf;
pub mod wg_keygen;
pub mod x86_profiles;

#[cfg(feature = "ffi")]
pub mod ffi;

/// Crate semantic version.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");
