// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#include "diag_ring.h"

#include <errno.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define MACHBOX_DIAG_LOG_MAX_BYTES (96 * 1024)

static pthread_mutex_t g_diag_lock = PTHREAD_MUTEX_INITIALIZER;
static MachBoxDiagEntry g_diag_entries[MACHBOX_DIAG_RING_CAP];
static uint64_t g_diag_total = 0;
static char g_diag_log_path[1024] = {0};
static bool g_diag_log_path_explicit = false;

static uint64_t diag_now_wall_ms(void) {
    struct timespec ts;
    memset(&ts, 0, sizeof(ts));
    if (clock_gettime(CLOCK_REALTIME, &ts) == 0) {
        return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
    }
    return (uint64_t)time(NULL) * 1000ULL;
}

static const char *diag_level_tag(MachBoxDiagLevel level) {
    switch (level) {
        case MB_DIAG_WARN: return "WARN";
        case MB_DIAG_ERR:  return "ERR";
        case MB_DIAG_INFO:
        default:           return "INFO";
    }
}

static void diag_resolve_log_path_locked(void) {
    if (g_diag_log_path[0] != '\0') return;
    const char *home = getenv("HOME");
    if (!home || !home[0]) home = "/tmp";
    char dir[1024];
    snprintf(dir, sizeof(dir), "%s/Documents", home);
    struct stat st;
    if (stat(dir, &st) != 0) {
        mkdir(dir, 0755);
    }
    snprintf(g_diag_log_path, sizeof(g_diag_log_path), "%s/Documents/machbox_ring.log", home);
}

static void diag_append_file_locked(const MachBoxDiagEntry *e) {
    diag_resolve_log_path_locked();
    if (!g_diag_log_path[0]) return;

    struct stat st;
    if (stat(g_diag_log_path, &st) == 0 && st.st_size > MACHBOX_DIAG_LOG_MAX_BYTES) {
        char bak[1040];
        snprintf(bak, sizeof(bak), "%s.prev", g_diag_log_path);
        rename(g_diag_log_path, bak);
    }

    FILE *fp = fopen(g_diag_log_path, "a");
    if (!fp) return;
    fprintf(fp, "%llu [%s] [%s] %s\n",
            (unsigned long long)e->ts_ms,
            diag_level_tag(e->level),
            e->category[0] ? e->category : "GEN",
            e->message);
    fclose(fp);
}

void machbox_diag_set_log_path(const char *path) {
    pthread_mutex_lock(&g_diag_lock);
    if (path && path[0]) {
        snprintf(g_diag_log_path, sizeof(g_diag_log_path), "%s", path);
        g_diag_log_path_explicit = true;
    } else {
        g_diag_log_path[0] = '\0';
        g_diag_log_path_explicit = false;
    }
    pthread_mutex_unlock(&g_diag_lock);
}

static void diag_sanitize_utf8_in_place(char *buf) {
    if (!buf) return;
    size_t i = 0;
    while (buf[i] != '\0') {
        unsigned char c = (unsigned char)buf[i];
        if (c < 0x20 || c == 0x7F) {
            buf[i++] = ' ';
            continue;
        }
        if (c < 0x80) {
            i++;
            continue;
        }
        size_t seq_len = 0;
        if ((c & 0xE0) == 0xC0 && c >= 0xC2 &&
            ((unsigned char)buf[i + 1] & 0xC0) == 0x80) {
            seq_len = 2;
        } else if ((c & 0xF0) == 0xE0 &&
                   ((unsigned char)buf[i + 1] & 0xC0) == 0x80 &&
                   ((unsigned char)buf[i + 2] & 0xC0) == 0x80) {
            unsigned char c1 = (unsigned char)buf[i + 1];
            if (!(c == 0xE0 && c1 < 0xA0) && !(c == 0xED && c1 >= 0xA0)) {
                seq_len = 3;
            }
        } else if ((c & 0xF8) == 0xF0 && c <= 0xF4 &&
                   ((unsigned char)buf[i + 1] & 0xC0) == 0x80 &&
                   ((unsigned char)buf[i + 2] & 0xC0) == 0x80 &&
                   ((unsigned char)buf[i + 3] & 0xC0) == 0x80) {
            unsigned char c1 = (unsigned char)buf[i + 1];
            if (!(c == 0xF0 && c1 < 0x90) && !(c == 0xF4 && c1 >= 0x90)) {
                seq_len = 4;
            }
        }
        if (seq_len > 0) {
            i += seq_len;
        } else {
            buf[i++] = '?';
        }
    }
}

void machbox_diag_log(MachBoxDiagLevel level, const char *category, const char *fmt, ...) {
    if (!fmt) return;

    char msg_buf[224];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg_buf, sizeof(msg_buf), fmt, ap);
    va_end(ap);

    diag_sanitize_utf8_in_place(msg_buf);

    pthread_mutex_lock(&g_diag_lock);
    uint64_t idx = g_diag_total % MACHBOX_DIAG_RING_CAP;
    MachBoxDiagEntry *slot = &g_diag_entries[idx];
    memset(slot, 0, sizeof(*slot));
    g_diag_total += 1;
    slot->seq = g_diag_total;
    slot->ts_ms = diag_now_wall_ms();
    slot->level = level;
    snprintf(slot->category, sizeof(slot->category), "%s", (category && category[0]) ? category : "GEN");
    snprintf(slot->message, sizeof(slot->message), "%s", msg_buf);

    diag_append_file_locked(slot);
    pthread_mutex_unlock(&g_diag_lock);
}

size_t machbox_diag_copy_recent(MachBoxDiagEntry *out_entries, size_t max_entries) {
    if (!out_entries || max_entries == 0) return 0;

    pthread_mutex_lock(&g_diag_lock);
    size_t count = (g_diag_total < MACHBOX_DIAG_RING_CAP)
        ? (size_t)g_diag_total
        : (size_t)MACHBOX_DIAG_RING_CAP;
    if (count == 0) {
        pthread_mutex_unlock(&g_diag_lock);
        return 0;
    }

    size_t take = (count < max_entries) ? count : max_entries;
    uint64_t start_seq = g_diag_total - take;
    for (size_t i = 0; i < take; i++) {
        uint64_t ring_idx = (start_seq + i) % MACHBOX_DIAG_RING_CAP;
        out_entries[i] = g_diag_entries[ring_idx];
    }
    pthread_mutex_unlock(&g_diag_lock);
    return take;
}

size_t machbox_diag_format_recent(char *out_buf, size_t out_buf_len, bool warn_err_only, size_t max_lines) {
    if (!out_buf || out_buf_len == 0) return 0;
    out_buf[0] = '\0';

    MachBoxDiagEntry tmp[MACHBOX_DIAG_RING_CAP];
    size_t n = machbox_diag_copy_recent(tmp, MACHBOX_DIAG_RING_CAP);
    if (n == 0) return 0;

    size_t match_indices[MACHBOX_DIAG_RING_CAP];
    size_t m = 0;
    for (size_t i = 0; i < n; i++) {
        if (warn_err_only && tmp[i].level == MB_DIAG_INFO) continue;
        match_indices[m++] = i;
    }
    if (m == 0) return 0;

    size_t start = 0;
    if (max_lines > 0 && m > max_lines) {
        start = m - max_lines;
    }

    size_t used = 0;
    size_t lines_written = 0;
    for (size_t k = start; k < m; k++) {
        const MachBoxDiagEntry *e = &tmp[match_indices[k]];
        int w = snprintf(out_buf + used,
                         out_buf_len - used,
                         "%s#%llu [%s] [%s] %s",
                         (lines_written > 0 ? "\n" : ""),
                         (unsigned long long)e->seq,
                         diag_level_tag(e->level),
                         e->category,
                         e->message);
        if (w < 0) break;
        if ((size_t)w >= out_buf_len - used) {
            used = out_buf_len - 1;
            out_buf[used] = '\0';
            lines_written++;
            break;
        }
        used += (size_t)w;
        lines_written++;
    }
    return lines_written;
}

uint64_t machbox_diag_total_count(void) {
    pthread_mutex_lock(&g_diag_lock);
    uint64_t total = g_diag_total;
    pthread_mutex_unlock(&g_diag_lock);
    return total;
}

void machbox_diag_reset_for_test(void) {
    pthread_mutex_lock(&g_diag_lock);
    memset(g_diag_entries, 0, sizeof(g_diag_entries));
    g_diag_total = 0;
    if (!g_diag_log_path_explicit) {
        g_diag_log_path[0] = '\0';
    }
    pthread_mutex_unlock(&g_diag_lock);
}
