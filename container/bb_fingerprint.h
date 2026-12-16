#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    BB_FINGERPRINT_NONE = 0,
    BB_FINGERPRINT_LAYER1_PARAM_SFO = 1,
    BB_FINGERPRINT_LAYER2_EBOOT_SPRJ = 2
} BBFingerprintLayer;

typedef enum {
    BB_EBOOT_UNKNOWN = 0,
    BB_EBOOT_OK_109 = 1,
    BB_EBOOT_NOT_109 = 2,
    BB_EBOOT_ENCRYPTED_OR_INVALID = 3
} BBEbootCompat;

typedef struct {
    int matched;                       /* 1 if identified as Bloodborne, 0 otherwise */
    BBFingerprintLayer match_layer;    /* Layer 1 (param.sfo) or Layer 2 (SPRJ0005 + dvdroot_ps4) */
    int stripped_pc_launcher_shell;    /* 1 if outer Windows launcher (.exe) files were present */
    int has_savedata;                  /* 1 if PS4 user/savedata was detected */
    BBEbootCompat eboot_compat;        /* Layer 4: v1.09 binary verification */
    int cache_hit;                     /* 1 if Layer 4 hit st_size+st_mtime metadata cache */

    char app0_dir[1024];               /* Exact directory containing eboot.bin */
    char eboot_path[1024];             /* Full path to eboot.bin */
    char detected_user_dir[1024];      /* Path to PS4 'user' dir if found (empty otherwise) */
    char title_id[32];                 /* e.g. CUSA03173 */
    char title[128];                   /* e.g. Bloodborne */
    char app_ver[32];                  /* e.g. 01.09 */
    char image_sha256[65];             /* Layer 4 unpacked PT_LOAD+PT_SCE_RELRO SHA-256 */
    char compat_reason[256];           /* Human-readable diagnostic / status */
} BBFingerprintResult;

/* Pure C/POSIX four-layer Bloodborne detector (scans up to depth 3 with pruning).
 * Returns 1 if matched as Bloodborne, 0 otherwise. */
int bb_fingerprint_scan_dir(const char *game_root_dir, BBFingerprintResult *out);

/* Layer 1 helper: parse PS4 \0PSF (param.sfo). Returns 0 on success, -1 on error. */
int bb_fingerprint_parse_param_sfo(const char *sfo_path,
                                   char *title_id, size_t title_id_cap,
                                   char *content_id, size_t content_id_cap,
                                   char *title, size_t title_cap,
                                   char *app_ver, size_t app_ver_cap);

/* Resolve and realpath-confine the PS4 'user' directory inside data_dir.
 * Returns 1 if an existing user/savedata directory was found inside data_dir,
 * 0 if falling back to <realpath(data_dir)>/user, or -1 if data_dir is invalid. */
int bb_fingerprint_resolve_user_dir(const char *data_dir,
                                    const char *hint_user_dir,
                                    char *out_dir,
                                    size_t out_cap);

#ifdef __cplusplus
}
#endif
