#ifndef MACHBOX_CRASH_BLACKBOX_H
#define MACHBOX_CRASH_BLACKBOX_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    MB_STAGE_NONE = 0,
    MB_STAGE_01_TICKET_CONSUMED = 1,
    MB_STAGE_02_EARLY_VA_RESERVED = 2,
    MB_STAGE_03_PREFLIGHT_PASSED = 3,
    MB_STAGE_04_ENGINE_DLOPEN_OK = 4,
    MB_STAGE_05_FIRST_FRAME_PRESENTED = 5,
    MB_STAGE_06_CLEAN_EXIT = 6
} MachBoxBlackboxStage;

typedef struct {
    MachBoxBlackboxStage stage;
    char stage_name[40];
    char game_id[128];
    char game_title[192];
    char mode[32];
    uint32_t boot_avail_mem_mb;
    uint32_t physical_mem_mb;
    bool jit_enabled;
    uint64_t timestamp_unix;
    char last_error_detail[256];
} MachBoxBlackboxRecord;

const char *machbox_blackbox_stage_name(MachBoxBlackboxStage stage);
int machbox_blackbox_path(const char *home_dir, char *out, size_t out_len);
int machbox_blackbox_record(const char *home_dir, const MachBoxBlackboxRecord *rec);
int machbox_blackbox_read(const char *home_dir, MachBoxBlackboxRecord *out_rec);
void machbox_blackbox_clear(const char *home_dir);
void machbox_blackbox_diagnose(const MachBoxBlackboxRecord *rec, int zh, char *out_buf, size_t out_len);

/// Helper called by `unified_hud` Clean Exit and `applicationWillTerminate:` to flush
/// `06_CLEAN_EXIT` (`fsync`ed) and clear any leftover `.boot_ticket.json`.
int machbox_blackbox_mark_clean_exit(const char *home_dir,
                                     const char *game_id,
                                     const char *game_title,
                                     const char *mode_str);

#ifdef __cplusplus
}
#endif

#endif /* MACHBOX_CRASH_BLACKBOX_H */
