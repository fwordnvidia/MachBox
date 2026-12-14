# MachBox License Boundaries & Third-Party Notices

This document records the module-level license isolation enforced across the
MachBox (`v0.4.0+`) repository so desktop tooling, shared core libraries, and
the iOS container remain cleanly separated:

| Path / Component | License | Notes |
|---|---|---|
| `crates/machbox-core/` | `MIT OR GPL-3.0-or-later` | Pure Rust cross-platform core library (Mach-O, inspector, archive, repack, Steam, save vault, C FFI). Declared in `crates/machbox-core/Cargo.toml`. |
| `shim/` | `MIT OR GPL-3.0-or-later` | macOS-to-iOS API shim layer and `ns2ble` controller stack; dynamically loaded via `dlopen` only in `BOOT_MODE_ARM`. |
| `desktop/` | `MIT` | Tauri desktop companion app. Does **not** depend on, link against, or bundle any `upstream/madeira` or GPLv3-only code. |
| `container/` & `MachBox.ipa` | `GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception` | iOS container host + Madeira plugin ABI + runtime loaders; see `LICENSE-GPL-3.0.txt` and `LICENSE-MACHBOX-EXCEPTIONS.md`. |
| `upstream/madeira/` | `GPL-3.0-or-later` with `Madeira Converter Exception (version 1)` | Non-recursive submodule (`willfaust/Madeira`); see `upstream/madeira/COPYING`, `upstream/madeira/LICENSE-EXCEPTION.md`, and `upstream/madeira/THIRD-PARTY-NOTICES.md`. |
| Root repository tooling & docs (`LICENSE`) | `MIT` | Original MIT repository license for standalone scripts and root files. |
