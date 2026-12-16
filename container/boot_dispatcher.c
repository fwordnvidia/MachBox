#include "boot_dispatcher.h"
#include "crash_blackbox.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static void ensure_ticket_dir(const char *home_dir) {
    if (!home_dir || !home_dir[0]) return;
    char buf[1024];
    snprintf(buf, sizeof(buf), "%s/Library", home_dir);
    mkdir(buf, 0755);
    snprintf(buf, sizeof(buf), "%s/Library/Caches", home_dir);
    mkdir(buf, 0755);
}

int machbox_boot_ticket_path(const char *home_dir, char *out, size_t out_len) {
    const char *home = (home_dir && home_dir[0]) ? home_dir : getenv("HOME");
    if (!home || !home[0] || !out || out_len < 64) return -1;
    snprintf(out, out_len, "%s/Library/Caches/.boot_ticket.json", home);
    return 0;
}

static void json_escape_str(const char *src, char *dst, size_t cap) {
    if (!dst || cap == 0) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t j = 0;
    for (size_t i = 0; src[i] && j + 2 < cap; i++) {
        unsigned char c = (unsigned char)src[i];
        if (c == '"' || c == '\\') {
            if (j + 3 >= cap) break;
            dst[j++] = '\\';
            dst[j++] = (char)c;
        } else if (c < 0x20) {
            dst[j++] = ' ';
        } else {
            dst[j++] = (char)c;
        }
    }
    dst[j] = '\0';
}

static int parse_hex4(const char *p, uint32_t *out) {
    uint32_t v = 0;
    for (int i = 0; i < 4; i++) {
        unsigned char c = (unsigned char)p[i];
        v <<= 4;
        if (c >= '0' && c <= '9') v |= (uint32_t)(c - '0');
        else if (c >= 'a' && c <= 'f') v |= (uint32_t)(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') v |= (uint32_t)(c - 'A' + 10);
        else return -1;
    }
    *out = v;
    return 0;
}

static size_t append_utf8(char *out, size_t j, size_t out_n, uint32_t cp) {
    if (cp < 0x80) {
        if (j + 1 < out_n) out[j++] = (char)cp;
    } else if (cp < 0x800) {
        if (j + 2 < out_n) {
            out[j++] = (char)(0xC0 | (cp >> 6));
            out[j++] = (char)(0x80 | (cp & 0x3F));
        }
    } else if (cp < 0x10000) {
        if (j + 3 < out_n) {
            out[j++] = (char)(0xE0 | (cp >> 12));
            out[j++] = (char)(0x80 | ((cp >> 6) & 0x3F));
            out[j++] = (char)(0x80 | (cp & 0x3F));
        }
    } else if (cp <= 0x10FFFF) {
        if (j + 4 < out_n) {
            out[j++] = (char)(0xF0 | (cp >> 18));
            out[j++] = (char)(0x80 | ((cp >> 12) & 0x3F));
            out[j++] = (char)(0x80 | ((cp >> 6) & 0x3F));
            out[j++] = (char)(0x80 | (cp & 0x3F));
        }
    }
    return j;
}

static int parse_str_field(const char *json, const char *key, char *out, size_t out_n) {
    if (!json || !key || !out || out_n == 0) return -1;
    out[0] = '\0';
    char pat[96];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *k = strstr(json, pat);
    if (!k) return -1;
    const char *colon = strchr(k + strlen(pat), ':');
    if (!colon) return -1;
    const char *q = colon + 1;
    while (*q == ' ' || *q == '\t' || *q == '\r' || *q == '\n') q++;
    if (*q != '"') return -1;
    q++;
    size_t j = 0;
    while (*q && *q != '"' && j + 1 < out_n) {
        if (*q == '\\' && q[1]) {
            q++;
            if (*q == 'u' && q[1] && q[2] && q[3] && q[4]) {
                uint32_t cp = 0;
                if (parse_hex4(q + 1, &cp) == 0) {
                    j = append_utf8(out, j, out_n, cp);
                    q += 5;
                    continue;
                }
            }
            if (*q == 'n') { out[j++] = '\n'; q++; }
            else if (*q == 'r') { out[j++] = '\r'; q++; }
            else if (*q == 't') { out[j++] = '\t'; q++; }
            else { out[j++] = *q++; }
        } else {
            out[j++] = *q++;
        }
    }
    if (*q != '"') {
        out[0] = '\0';
        return -1;
    }
    out[j] = '\0';
    return 0;
}

static uint64_t parse_u64_field(const char *json, const char *key, uint64_t defv) {
    if (!json || !key) return defv;
    char pat[96];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *k = strstr(json, pat);
    if (!k) return defv;
    const char *colon = strchr(k + strlen(pat), ':');
    if (!colon) return defv;
    const char *p = colon + 1;
    while (*p == ' ' || *p == '\t') p++;
    if (*p < '0' || *p > '9') return defv;
    return (uint64_t)strtoull(p, NULL, 10);
}

static bool parse_bool_field(const char *json, const char *key, bool defv) {
    if (!json || !key) return defv;
    char pat[96];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *k = strstr(json, pat);
    if (!k) return defv;
    const char *colon = strchr(k + strlen(pat), ':');
    if (!colon) return defv;
    const char *p = colon + 1;
    while (*p == ' ' || *p == '\t') p++;
    if (strncmp(p, "true", 4) == 0) return true;
    if (strncmp(p, "false", 5) == 0) return false;
    return defv;
}

int machbox_boot_write_ticket(const char *home_dir,
                              const MachBoxBootTicket *ticket,
                              char *err_buf,
                              size_t err_buf_len) {
    if (err_buf && err_buf_len) err_buf[0] = '\0';
    if (!ticket) {
        if (err_buf && err_buf_len) snprintf(err_buf, err_buf_len, "null boot ticket");
        return -1;
    }
    const char *home = (home_dir && home_dir[0]) ? home_dir : getenv("HOME");
    ensure_ticket_dir(home);

    char path[1024], tmp[1088];
    if (machbox_boot_ticket_path(home, path, sizeof(path)) != 0) {
        if (err_buf && err_buf_len) snprintf(err_buf, err_buf_len, "invalid HOME for boot ticket");
        return -1;
    }
    snprintf(tmp, sizeof(tmp), "%s.tmp", path);

    char etid[128], egid[256], etitle[384], emode[64], eentry[1024], ework[1024], erunner[1024];
    json_escape_str(ticket->ticket_id, etid, sizeof(etid));
    json_escape_str(ticket->game_id, egid, sizeof(egid));
    json_escape_str(ticket->game_title, etitle, sizeof(etitle));
    json_escape_str(ticket->mode_str, emode, sizeof(emode));
    json_escape_str(ticket->entry_path, eentry, sizeof(eentry));
    json_escape_str(ticket->working_dir, ework, sizeof(ework));
    json_escape_str(ticket->runner_dylib, erunner, sizeof(erunner));

    uint64_t created = ticket->created_at_unix ? ticket->created_at_unix : (uint64_t)time(NULL);
    uint32_t ver = ticket->schema_version ? ticket->schema_version : MACHBOX_BOOT_TICKET_SCHEMA_VERSION;

    uint32_t sanitized_tm = (ticket->touch_mouse_mode <= 3u) ? ticket->touch_mouse_mode : 0u;
    char buf[4096];
    int n = snprintf(
        buf, sizeof(buf),
        "{\n"
        "  \"schema_version\": %u,\n"
        "  \"ticket_id\": \"%s\",\n"
        "  \"game_id\": \"%s\",\n"
        "  \"game_title\": \"%s\",\n"
        "  \"mode\": \"%s\",\n"
        "  \"entry_path\": \"%s\",\n"
        "  \"working_dir\": \"%s\",\n"
        "  \"runner_dylib\": \"%s\",\n"
        "  \"requires_jit\": %s,\n"
        "  \"bypass_mem_guard\": %s,\n"
        "  \"touch_mouse_mode\": %u,\n"
        "  \"created_at_unix\": %llu\n"
        "}\n",
        (unsigned)ver, etid, egid, etitle, emode, eentry, ework, erunner,
        ticket->requires_jit ? "true" : "false",
        ticket->bypass_mem_guard ? "true" : "false",
        (unsigned)sanitized_tm,
        (unsigned long long)created
    );
    if (n <= 0 || (size_t)n >= sizeof(buf)) {
        if (err_buf && err_buf_len) snprintf(err_buf, err_buf_len, "boot ticket buffer overflow");
        return -1;
    }

    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        if (err_buf && err_buf_len) snprintf(err_buf, err_buf_len, "open ticket tmp failed: %s", strerror(errno));
        return -1;
    }
    size_t off = 0;
    while (off < (size_t)n) {
        ssize_t w = write(fd, buf + off, (size_t)n - off);
        if (w <= 0) {
            if (w < 0 && errno == EINTR) continue;
            close(fd);
            unlink(tmp);
            if (err_buf && err_buf_len) snprintf(err_buf, err_buf_len, "write ticket failed: %s", strerror(errno));
            return -1;
        }
        off += (size_t)w;
    }
    fsync(fd);
    close(fd);

    if (rename(tmp, path) != 0) {
        if (err_buf && err_buf_len) snprintf(err_buf, err_buf_len, "rename ticket failed: %s", strerror(errno));
        unlink(tmp);
        return -1;
    }
    return 0;
}

MachBoxBootMode machbox_boot_consume_ticket(const char *home_dir,
                                            uint64_t now_unix,
                                            MachBoxBootTicket *out_ticket,
                                            bool *expired_out) {
    if (expired_out) *expired_out = false;
    if (out_ticket) memset(out_ticket, 0, sizeof(*out_ticket));

    const char *home = (home_dir && home_dir[0]) ? home_dir : getenv("HOME");
    char path[1024];
    if (machbox_boot_ticket_path(home, path, sizeof(path)) != 0) {
        return BOOT_MODE_LAUNCHER;
    }

    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        return BOOT_MODE_LAUNCHER;
    }

    char buf[4096];
    ssize_t total = 0;
    while (total < (ssize_t)(sizeof(buf) - 1)) {
        ssize_t r = read(fd, buf + total, (size_t)(sizeof(buf) - 1 - (size_t)total));
        if (r < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (r == 0) break;
        total += r;
    }
    close(fd);

    // IMMEDIATE UNLINK: delete ticket on disk before any parsing or engine loading
    // so crashes or kernel CS_KILL never cause an infinite launch crash loop.
    unlink(path);

    if (total <= 0) {
        return BOOT_MODE_LAUNCHER;
    }
    buf[total] = '\0';

    const char *start = buf;
    while (*start == ' ' || *start == '\t' || *start == '\r' || *start == '\n') start++;
    ssize_t end = total - 1;
    while (end >= 0 && (buf[end] == ' ' || buf[end] == '\t' || buf[end] == '\r' || buf[end] == '\n')) {
        buf[end--] = '\0';
    }
    if (*start != '{' || end < 0 || buf[end] != '}') {
        return BOOT_MODE_LAUNCHER;
    }

    MachBoxBootTicket t;
    memset(&t, 0, sizeof(t));
    t.schema_version = (uint32_t)parse_u64_field(start, "schema_version", 0);
    parse_str_field(start, "ticket_id", t.ticket_id, sizeof(t.ticket_id));
    parse_str_field(start, "game_id", t.game_id, sizeof(t.game_id));
    parse_str_field(start, "game_title", t.game_title, sizeof(t.game_title));
    if (parse_str_field(start, "mode", t.mode_str, sizeof(t.mode_str)) != 0) {
        return BOOT_MODE_LAUNCHER;
    }
    parse_str_field(start, "entry_path", t.entry_path, sizeof(t.entry_path));
    parse_str_field(start, "working_dir", t.working_dir, sizeof(t.working_dir));
    parse_str_field(start, "runner_dylib", t.runner_dylib, sizeof(t.runner_dylib));
    t.requires_jit = parse_bool_field(start, "requires_jit", false);
    t.bypass_mem_guard = parse_bool_field(start, "bypass_mem_guard", false);
    uint64_t raw_tm = parse_u64_field(start, "touch_mouse_mode", 0);
    t.touch_mouse_mode = (raw_tm <= 3ULL) ? (uint32_t)raw_tm : 0u;
    t.created_at_unix = parse_u64_field(start, "created_at_unix", 0);

    uint64_t now = now_unix ? now_unix : (uint64_t)time(NULL);
    if (t.schema_version != MACHBOX_BOOT_TICKET_SCHEMA_VERSION ||
        t.created_at_unix == 0 ||
        (now > t.created_at_unix && (now - t.created_at_unix) > MACHBOX_BOOT_TICKET_TTL_SECS)) {
        if (expired_out) *expired_out = true;
        return BOOT_MODE_LAUNCHER;
    }

    if (strcmp(t.mode_str, "x86_madeira") == 0) {
        t.mode = BOOT_MODE_X86;
    } else if (strcmp(t.mode_str, "arm_native") == 0 || strcmp(t.mode_str, "arm_repack") == 0) {
        t.mode = BOOT_MODE_ARM;
    } else if (strcmp(t.mode_str, "bb_native") == 0) {
        t.mode = BOOT_MODE_BB;
    } else {
        return BOOT_MODE_LAUNCHER;
    }

    if (out_ticket) *out_ticket = t;

    // Immediately record stage 01_TICKET_CONSUMED in crash blackbox before returning
    MachBoxBlackboxRecord bb;
    memset(&bb, 0, sizeof(bb));
    bb.stage = MB_STAGE_01_TICKET_CONSUMED;
    snprintf(bb.stage_name, sizeof(bb.stage_name), "%s", machbox_blackbox_stage_name(MB_STAGE_01_TICKET_CONSUMED));
    snprintf(bb.game_id, sizeof(bb.game_id), "%s", t.game_id);
    snprintf(bb.game_title, sizeof(bb.game_title), "%s", t.game_title);
    snprintf(bb.mode, sizeof(bb.mode), "%s", t.mode_str);
    bb.timestamp_unix = now;
    machbox_blackbox_record(home, &bb);

    return t.mode;
}
