# `tools/` Directory Notes (`v0.4.0`)

## `[FROZEN IN v0.4.0]` Legacy Python Core Modules

Starting in **MachBox v0.4.0**, the pure-Rust library [`crates/machbox-core`](../crates/machbox-core/Cargo.toml) is the **single production source of truth** shared by both the iOS container (`libmachbox_core.a` + `container/include/machbox_core.h`) and the Desktop companion (`desktop/src-tauri`).

The following Python modules in `tools/` are **frozen in v0.4.0** and retained solely for historical regression comparison (`tools/test_*.py`) and offline helper scripts:

- `tools/macho.py` -> superseded by `crates/machbox-core/src/macho.rs`
- `tools/pack_game.py` -> superseded by `crates/machbox-core/src/repack.rs`
- `tools/engine_inspector.py` -> superseded by `crates/machbox-core/src/inspector.rs` & `vdf.rs`
- `tools/engine_repack.py` -> superseded by `crates/machbox-core/src/repack.rs`
- `tools/save_vault.py` -> superseded by `crates/machbox-core/src/save_vault.rs`

All new engine classification rules, repackers, archive normalization, and Save Vault safety guards must be implemented in `crates/machbox-core`.
