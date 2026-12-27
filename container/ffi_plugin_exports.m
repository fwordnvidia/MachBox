// SPDX-License-Identifier: MIT
// Force-export anchor table for Rust FFI symbols resolved dynamically via dlsym(RTLD_DEFAULT, ...)
// from dlopen'd engine plugins (e.g., libMadeiraEngine.dylib).
// Paired with -Wl,-u flags in tools/build_container.py to prevent archive/dead-strip elimination.

#import "machbox_core.h"
#include <stddef.h>

__attribute__((used, visibility("default")))
const void *const kMachBoxExportedRustFFISymbols[] = {
    (const void *)&machbox_steam_request_encrypted_app_ticket_json,
    (const void *)&machbox_denuvo_vault_backup_json,
    (const void *)&machbox_denuvo_vault_restore_json,
    (const void *)&machbox_denuvo_derive_hwfp_json,
    (const void *)&machbox_steam_cloud_sync_execute_json,
    (const void *)&machbox_steam_cloud_inspect_json,
    (const void *)&machbox_inspect_game_engine_json,
    (const void *)&machbox_steam_friends_list_json,
    (const void *)&machbox_x86_resolve_compat_profile_json,
    (const void *)&machbox_free_string,
};

__attribute__((used, visibility("default")))
size_t machbox_exported_rust_ffi_symbol_count(void) {
    return sizeof(kMachBoxExportedRustFFISymbols) / sizeof(kMachBoxExportedRustFFISymbols[0]);
}
