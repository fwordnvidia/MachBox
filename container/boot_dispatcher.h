#ifndef MACHBOX_BOOT_DISPATCHER_H
#define MACHBOX_BOOT_DISPATCHER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MACHBOX_BOOT_TICKET_SCHEMA_VERSION 1
#define MACHBOX_BOOT_TICKET_TTL_SECS 45

typedef enum {
    BOOT_MODE_LAUNCHER = 0,
    BOOT_MODE_ARM = 1,
    BOOT_MODE_X86 = 2,
    BOOT_MODE_BB = 3
} MachBoxBootMode;

typedef struct {
    uint32_t schema_version;
    char ticket_id[64];
    char game_id[128];
    char game_title[192];
    char mode_str[32];
    MachBoxBootMode mode;
    char entry_path[1024];
    char working_dir[1024];
    char runner_dylib[1024];
    bool requires_jit;
    bool bypass_mem_guard;
    uint32_t touch_mouse_mode;
    uint64_t created_at_unix;
} MachBoxBootTicket;

int machbox_boot_ticket_path(const char *home_dir, char *out, size_t out_len);

/// Atomically writes `.boot_ticket.json` via `<path>.tmp` + `fsync` + `rename`.
int machbox_boot_write_ticket(const char *home_dir,
                              const MachBoxBootTicket *ticket,
                              char *err_buf,
                              size_t err_buf_len);

/// Pure-POSIX zero-Foundation early-boot ticket consumer.
/// MUST be invoked at line 1 of `main()` prior to `@autoreleasepool` / `UIApplicationMain`.
/// Immediately calls `unlink()` on `.boot_ticket.json` before returning so crashes never loop.
MachBoxBootMode machbox_boot_consume_ticket(const char *home_dir,
                                            uint64_t now_unix,
                                            MachBoxBootTicket *out_ticket,
                                            bool *expired_out);

#ifdef __cplusplus
}
#endif

#endif /* MACHBOX_BOOT_DISPATCHER_H */
