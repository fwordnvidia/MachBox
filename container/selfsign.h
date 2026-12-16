#ifndef MC_SELFSIGN_H
#define MC_SELFSIGN_H

#include <Security/Security.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Extract TeamIdentifier from <app_bundle_path>/embedded.mobileprovision.
// Returns 0 on success, -1 on failure.
int mc_read_profile_team(const char *app_bundle_path, char *team_out, size_t team_n);

// Extract Entitlements.application-identifier from <app_bundle_path>/embedded.mobileprovision.
// Returns 0 on success, -1 on failure.
int mc_read_profile_appid(const char *app_bundle_path, char *appid_out, size_t appid_n);

// Check whether <app_support_dir>/cert_0.der is listed in <app_bundle_path>/embedded.mobileprovision
// DeveloperCertificates. Returns 1 if matched, 0 if mismatched, -1 if unavailable.
int mc_profile_trusts_cert(const char *app_bundle_path, const char *app_support_dir);

// Read TeamIdentifier from an arm64 Mach-O's LC_CODE_SIGNATURE CodeDirectory.
// Returns 0 if found (team_out non-empty), -1 if unsigned or no team ID.
int mc_read_macho_team(const char *path, char *team_out, size_t team_n);

// Import a PKCS#12 (.p12) signing identity into the app keychain + app_support_dir metadata.
// Returns 0 on success, 1 if password is required or incorrect, -1 on fatal error.
int mc_p12_import(const char *app_support_dir,
                  const uint8_t *p12, size_t len,
                  const char *password,
                  char *team_out, size_t team_n,
                  char *cn_out, size_t cn_n,
                  char *why, size_t why_n);

// Load previously imported signing identity from keychain + app_support_dir.
// Caller must CFRelease *key_out and *chain_out on success (return 0).
int mc_load_saved_identity(const char *app_support_dir,
                           SecKeyRef *key_out, CFArrayRef *chain_out,
                           char *team_out, size_t team_n,
                           char *cn_out, size_t cn_n);

// Append WWDR G3 and Apple Root CA to a single-leaf Apple Dev/Dist cert chain.
void mc_append_apple_chain_if_needed(CFMutableArrayRef chain);

// Sign or re-sign a single arm64 Mach-O file in-place (atomically via .tmp + rename).
// If appid is non-NULL and non-empty (e.g. "<TEAM>.<bundle_id>"), embeds XML/DER entitlements
// required for Free Personal Team dylib loading on iOS and defaults ident to bundle_id.
// Returns 0 on success, -1 on failure.
int mc_resign_macho_file(const char *path,
                         const char *ident, const char *team, const char *appid,
                         SecKeyRef key, CFArrayRef chain,
                         char *why, size_t why_n);

// 6-step iOS XNU new-inode atomic signing sequence:
// 1. stat final_target_path (capture old st_ino if existing) & assert tmp_unsigned_path != final inode;
// 2. sign tmp_unsigned_path with zero host entitlements (appid = NULL) for dlopen safety;
// 3. fsync(fd); 4. chmod(0755); 5. unlink(final_target_path) if present + rename(tmp, final);
// 6. stat final_target_path and verify size > 0 and st_ino changed when overwriting.
// Returns 0 on success, -1 on failure (cleans up tmp_unsigned_path on error).
int mc_sign_new_inode_atomic(const char *tmp_unsigned_path,
                             const char *final_target_path,
                             const char *ident,
                             const char *team,
                             SecKeyRef key,
                             CFArrayRef chain,
                             uint64_t *old_ino_out,
                             uint64_t *new_ino_out,
                             char *why, size_t why_n);

// Recursively sign all arm64 Mach-O files under <game_dir>/Mac and <game_dir>/Shims
// whose TeamIdentifier does not match host_team (or all if force != 0).
// Returns 0 on success, -1 on failure.
void mc_selfsign_set_zh(int zh);

int mc_resign_game_dir(const char *game_dir,
                       const char *app_support_dir,
                       const char *host_team,
                       const char *host_appid,
                       int force,
                       int *signed_count_out,
                       char *why, size_t why_n);

// Streaming on-device resign for external Bloodborne runner dylibs (libBloodborneEngine.dylib + librecomp.dylib).
// Verifies >= 350 MiB free disk space on parent directory before atomic streaming resign.
// Returns 0 on success, -1 on error (with reason in why).
int mc_resign_bb_runners(const char *engine_path,
                         const char *recomp_path,
                         const char *app_support_dir,
                         const char *host_team,
                         const char *host_appid,
                         int force,
                         int *signed_count_out,
                         char *why, size_t why_n);

#ifdef __cplusplus
}
#endif

#endif
