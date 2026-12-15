#include "crash_blackbox.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

const char *machbox_blackbox_stage_name(MachBoxBlackboxStage stage) {
    switch (stage) {
        case MB_STAGE_01_TICKET_CONSUMED:     return "01_TICKET_CONSUMED";
        case MB_STAGE_02_EARLY_VA_RESERVED:   return "02_EARLY_VA_RESERVED";
        case MB_STAGE_03_PREFLIGHT_PASSED:    return "03_PREFLIGHT_PASSED";
        case MB_STAGE_04_ENGINE_DLOPEN_OK:    return "04_ENGINE_DLOPEN_OK";
        case MB_STAGE_05_FIRST_FRAME_PRESENTED: return "05_FIRST_FRAME_PRESENTED";
        case MB_STAGE_06_CLEAN_EXIT:          return "06_CLEAN_EXIT";
        default:                              return "00_NONE";
    }
}

static void ensure_caches_dir(const char *home_dir) {
    if (!home_dir || !home_dir[0]) return;
    char buf[1024];
    snprintf(buf, sizeof(buf), "%s/Library", home_dir);
    mkdir(buf, 0755);
    snprintf(buf, sizeof(buf), "%s/Library/Caches", home_dir);
    mkdir(buf, 0755);
}

int machbox_blackbox_path(const char *home_dir, char *out, size_t out_len) {
    const char *home = (home_dir && home_dir[0]) ? home_dir : getenv("HOME");
    if (!home || !home[0] || !out || out_len < 64) return -1;
    snprintf(out, out_len, "%s/Library/Caches/.crash_blackbox.json", home);
    return 0;
}

static void json_escape(const char *src, char *dst, size_t cap) {
    if (!dst || cap == 0) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t i = 0, j = 0;
    while (src[i] && j + 1 < cap) {
        unsigned char c = (unsigned char)src[i];
        if (c == '"' || c == '\\') {
            if (j + 2 >= cap) break;
            dst[j++] = '\\';
            dst[j++] = (char)c;
            i++;
        } else if (c == '\n') {
            if (j + 2 >= cap) break;
            dst[j++] = '\\';
            dst[j++] = 'n';
            i++;
        } else if (c == '\r') {
            if (j + 2 >= cap) break;
            dst[j++] = '\\';
            dst[j++] = 'r';
            i++;
        } else if (c < 0x20 || c == 0x7F) {
            dst[j++] = ' ';
            i++;
        } else if (c < 0x80) {
            dst[j++] = (char)c;
            i++;
        } else {
            size_t seq_len = 0;
            if ((c & 0xE0) == 0xC0 && c >= 0xC2 &&
                ((unsigned char)src[i + 1] & 0xC0) == 0x80) {
                seq_len = 2;
            } else if ((c & 0xF0) == 0xE0 &&
                       ((unsigned char)src[i + 1] & 0xC0) == 0x80 &&
                       ((unsigned char)src[i + 2] & 0xC0) == 0x80) {
                unsigned char c1 = (unsigned char)src[i + 1];
                if (!(c == 0xE0 && c1 < 0xA0) && !(c == 0xED && c1 >= 0xA0)) {
                    seq_len = 3;
                }
            } else if ((c & 0xF8) == 0xF0 && c <= 0xF4 &&
                       ((unsigned char)src[i + 1] & 0xC0) == 0x80 &&
                       ((unsigned char)src[i + 2] & 0xC0) == 0x80 &&
                       ((unsigned char)src[i + 3] & 0xC0) == 0x80) {
                unsigned char c1 = (unsigned char)src[i + 1];
                if (!(c == 0xF0 && c1 < 0x90) && !(c == 0xF4 && c1 >= 0x90)) {
                    seq_len = 4;
                }
            }
            if (seq_len > 0) {
                if (j + seq_len >= cap) break;
                for (size_t k = 0; k < seq_len; k++) dst[j++] = src[i + k];
                i += seq_len;
            } else {
                dst[j++] = '?';
                i++;
            }
        }
    }
    dst[j] = '\0';
}

static int parse_json_str(const char *json, const char *key, char *out, size_t out_n) {
    if (!json || !key || !out || out_n == 0) return -1;
    out[0] = '\0';
    char pat[128];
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
            out[j++] = (*q == 'n') ? '\n' : (*q == 'r' ? '\r' : *q);
            q++;
        } else {
            out[j++] = *q++;
        }
    }
    out[j] = '\0';
    return 0;
}

static uint64_t parse_json_u64(const char *json, const char *key, uint64_t defv) {
    if (!json || !key) return defv;
    char pat[128];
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

static bool parse_json_bool(const char *json, const char *key, bool defv) {
    if (!json || !key) return defv;
    char pat[128];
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

int machbox_blackbox_record(const char *home_dir, const MachBoxBlackboxRecord *rec) {
    if (!rec) return -1;
    const char *home = (home_dir && home_dir[0]) ? home_dir : getenv("HOME");
    ensure_caches_dir(home);

    char path[1024];
    if (machbox_blackbox_path(home, path, sizeof(path)) != 0) return -1;

    const char *sname = rec->stage_name[0] ? rec->stage_name : machbox_blackbox_stage_name(rec->stage);
    uint64_t ts = rec->timestamp_unix ? rec->timestamp_unix : (uint64_t)time(NULL);

    char egid[256], etitle[384], emode[64], eerr[512];
    json_escape(rec->game_id, egid, sizeof(egid));
    json_escape(rec->game_title, etitle, sizeof(etitle));
    json_escape(rec->mode, emode, sizeof(emode));
    json_escape(rec->last_error_detail, eerr, sizeof(eerr));

    char buf[2048];
    int n = snprintf(
        buf, sizeof(buf),
        "{\n"
        "  \"stage\": %d,\n"
        "  \"stage_name\": \"%s\",\n"
        "  \"game_id\": \"%s\",\n"
        "  \"game_title\": \"%s\",\n"
        "  \"mode\": \"%s\",\n"
        "  \"boot_avail_mem_mb\": %u,\n"
        "  \"physical_mem_mb\": %u,\n"
        "  \"jit_enabled\": %s,\n"
        "  \"timestamp_unix\": %llu,\n"
        "  \"last_error_detail\": \"%s\"\n"
        "}\n",
        (int)rec->stage, sname, egid, etitle, emode,
        (unsigned)rec->boot_avail_mem_mb, (unsigned)rec->physical_mem_mb,
        rec->jit_enabled ? "true" : "false",
        (unsigned long long)ts,
        eerr
    );
    if (n <= 0 || (size_t)n >= sizeof(buf)) return -1;

    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return -1;

    size_t off = 0;
    while (off < (size_t)n) {
        ssize_t w = write(fd, buf + off, (size_t)n - off);
        if (w <= 0) {
            if (w < 0 && errno == EINTR) continue;
            close(fd);
            return -1;
        }
        off += (size_t)w;
    }
    fsync(fd);
    close(fd);
    return 0;
}

int machbox_blackbox_read(const char *home_dir, MachBoxBlackboxRecord *out_rec) {
    if (!out_rec) return -1;
    memset(out_rec, 0, sizeof(*out_rec));
    char path[1024];
    if (machbox_blackbox_path(home_dir, path, sizeof(path)) != 0) return -1;

    int fd = open(path, O_RDONLY);
    if (fd < 0) return -1;
    char buf[2048];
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
    if (total <= 0) return -1;
    buf[total] = '\0';

    uint64_t raw_stage = parse_json_u64(buf, "stage", 0);
    out_rec->stage = (raw_stage <= (uint64_t)MB_STAGE_06_CLEAN_EXIT)
        ? (MachBoxBlackboxStage)raw_stage
        : MB_STAGE_NONE;
    parse_json_str(buf, "stage_name", out_rec->stage_name, sizeof(out_rec->stage_name));
    parse_json_str(buf, "game_id", out_rec->game_id, sizeof(out_rec->game_id));
    parse_json_str(buf, "game_title", out_rec->game_title, sizeof(out_rec->game_title));
    parse_json_str(buf, "mode", out_rec->mode, sizeof(out_rec->mode));
    out_rec->boot_avail_mem_mb = (uint32_t)parse_json_u64(buf, "boot_avail_mem_mb", 0);
    out_rec->physical_mem_mb = (uint32_t)parse_json_u64(buf, "physical_mem_mb", 0);
    out_rec->jit_enabled = parse_json_bool(buf, "jit_enabled", false);
    out_rec->timestamp_unix = parse_json_u64(buf, "timestamp_unix", 0);
    parse_json_str(buf, "last_error_detail", out_rec->last_error_detail, sizeof(out_rec->last_error_detail));
    return 0;
}

void machbox_blackbox_clear(const char *home_dir) {
    char path[1024];
    if (machbox_blackbox_path(home_dir, path, sizeof(path)) == 0) {
        unlink(path);
    }
}

void machbox_blackbox_diagnose(const MachBoxBlackboxRecord *rec, int zh, char *out_buf, size_t out_len) {
    if (!rec || !out_buf || out_len == 0) return;
    const char *title = rec->game_title[0] ? rec->game_title : rec->game_id;
    const char *stageName = rec->stage_name[0] ? rec->stage_name : machbox_blackbox_stage_name(rec->stage);
    const char *detail = rec->last_error_detail[0] ? rec->last_error_detail : "-";

    if (rec->stage == MB_STAGE_05_FIRST_FRAME_PRESENTED &&
        rec->physical_mem_mb >= 7500 &&
        rec->boot_avail_mem_mb > 0 && rec->boot_avail_mem_mb < 3584) {
        snprintf(out_buf, out_len,
                 zh ? "游戏「%s」在阶段 %s 运行期间疑似因 Jetsam 内存超限被系统强杀 (启动可用内存 %u MB / 物理内存 %u MB)。请在侧载工具中开启 Increased Memory Limit 权限。"
                    : "Game \"%s\" was likely terminated by Jetsam during %s (available quota %u MB / physical %u MB). Enable Increased Memory Limit when sideloading.",
                 title, stageName, (unsigned)rec->boot_avail_mem_mb, (unsigned)rec->physical_mem_mb);
    } else if (rec->stage == MB_STAGE_04_ENGINE_DLOPEN_OK) {
        snprintf(out_buf, out_len,
                 zh ? "游戏「%s」在引擎加载后、首帧渲染前 (%s) 崩溃，可能为着色器/图形初始化异常。详情: %s"
                    : "Game \"%s\" crashed before presenting first frame (%s), likely GPU/shader init failure. Detail: %s",
                 title, stageName, detail);
    } else {
        snprintf(out_buf, out_len,
                 zh ? "游戏「%s」在启动阶段 %s 异常中断，可能为动态库 .p12 签名不匹配、缺失框架符号或预检失败。详情: %s"
                    : "Game \"%s\" aborted at stage %s (likely dylib signature mismatch, missing symbol, or preflight rejection). Detail: %s",
                 title, stageName, detail);
    }
}

int machbox_blackbox_mark_clean_exit(const char *home_dir,
                                     const char *game_id,
                                     const char *game_title,
                                     const char *mode_str) {
    const char *home = (home_dir && home_dir[0]) ? home_dir : getenv("HOME");
    if (!home || !home[0]) return -1;

    MachBoxBlackboxRecord rec;
    memset(&rec, 0, sizeof(rec));
    rec.stage = MB_STAGE_06_CLEAN_EXIT;
    snprintf(rec.stage_name, sizeof(rec.stage_name), "%s",
             machbox_blackbox_stage_name(MB_STAGE_06_CLEAN_EXIT));
    if (game_id) snprintf(rec.game_id, sizeof(rec.game_id), "%s", game_id);
    if (game_title) snprintf(rec.game_title, sizeof(rec.game_title), "%s", game_title);
    if (mode_str) snprintf(rec.mode, sizeof(rec.mode), "%s", mode_str);
    rec.timestamp_unix = (uint64_t)time(NULL);

    char ticketPath[1024];
    snprintf(ticketPath, sizeof(ticketPath), "%s/Library/Caches/.boot_ticket.json", home);
    unlink(ticketPath);

    return machbox_blackbox_record(home, &rec);
}
