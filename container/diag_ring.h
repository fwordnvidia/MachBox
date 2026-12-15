// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#ifndef MACHBOX_DIAG_RING_H
#define MACHBOX_DIAG_RING_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MACHBOX_DIAG_RING_CAP 150

typedef enum {
    MB_DIAG_INFO = 0,
    MB_DIAG_WARN = 1,
    MB_DIAG_ERR  = 2
} MachBoxDiagLevel;

typedef struct {
    uint64_t seq;
    uint64_t ts_ms;
    MachBoxDiagLevel level;
    char category[16];
    char message[224];
} MachBoxDiagEntry;

/// Overrides the mirrored log file path (default: <HOME>/Documents/machbox_ring.log).
void machbox_diag_set_log_path(const char *path);

/// Appends an entry into the 150-slot circular buffer and mirrors it to disk.
void machbox_diag_log(MachBoxDiagLevel level, const char *category, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));

/// Copies up to `max_entries` recent entries in chronological order (oldest -> newest).
size_t machbox_diag_copy_recent(MachBoxDiagEntry *out_entries, size_t max_entries);

/// Formats recent entries (optionally filtering to WARN/ERR only) as newline-delimited lines.
size_t machbox_diag_format_recent(char *out_buf, size_t out_buf_len, bool warn_err_only, size_t max_lines);

/// Returns total number of events logged since process start (or last test reset).
uint64_t machbox_diag_total_count(void);

/// Clears the in-memory ring buffer (primarily for unit tests).
void machbox_diag_reset_for_test(void);

#ifdef __cplusplus
}
#endif

#endif /* MACHBOX_DIAG_RING_H */
