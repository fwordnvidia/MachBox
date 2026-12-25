/* SPDX-License-Identifier: GPL-3.0-or-later */
/*
 * steam_ugc_remote_core.h — Portable C99 core for offline Steam RemoteStorage
 * (SHA-1 + remotecache.vdf + async call slots) and ISteamUGC Workshop enumeration
 * (machbox_workshop_manifest.json + appworkshop_<appid>.acf fallback).
 *
 * Included by tools/steam_bridge/steamclient64.c (Win64) and directly compiled
 * in host unit tests on macOS/Linux.
 */
#ifndef MACHBOX_STEAM_UGC_REMOTE_CORE_H
#define MACHBOX_STEAM_UGC_REMOTE_CORE_H

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#ifdef _WIN32
#include <windows.h>
#define MB_PATH_SEP '\\'
#else
#include <dirent.h>
#include <unistd.h>
#define MB_PATH_SEP '/'
#endif

/* Steam k_EItemState flags */
#define MB_EITEM_STATE_NONE       0u
#define MB_EITEM_STATE_SUBSCRIBED 1u
#define MB_EITEM_STATE_INSTALLED  4u
#define MB_EITEM_STATE_READY      (MB_EITEM_STATE_SUBSCRIBED | MB_EITEM_STATE_INSTALLED) /* 5 */

#define MB_MAX_UGC_ITEMS      256
#define MB_MAX_ASYNC_CALLS    16
#define MB_MAX_RS_FILES       512

typedef struct {
    uint64_t id;
    uint64_t size_bytes;
    uint32_t time_updated;
    uint64_t manifest_id;
    int enabled;
    int installed;
    char host_dir[1024];
    char guest_dir[1024];
} MBWorkshopItemEntry;

typedef struct {
    uint64_t call_id;
    int completed;
    int is_read;
    int eresult;
    uint32_t offset;
    uint32_t read_len;
    uint8_t *buf;
    uint32_t buf_cap;
} MBAsyncCallSlot;

typedef struct {
    uint64_t handle;
    uint32_t app_id;
    char name[260];
    uint64_t size;
    uint64_t mtime;
    char sha1[41];
} MBRsFileMeta;

/* ---------------- FIPS 180-4 SHA-1 ---------------- */
static uint32_t mb_rol32(uint32_t v, int n) {
    return (v << n) | (v >> (32 - n));
}

static void mb_sha1_compute(const uint8_t *data, size_t len, uint8_t out[20]) {
    uint32_t h0 = 0x67452301u, h1 = 0xEFCDAB89u, h2 = 0x98BADCFEu;
    uint32_t h3 = 0x10325476u, h4 = 0xC3D2E1F0u;
    size_t padded = len + 1 + ((56 - ((len + 1) % 64) + 64) % 64) + 8;
    uint8_t *msg = (uint8_t *)calloc(1, padded);
    uint64_t bit_len = (uint64_t)len * 8ULL;
    size_t off;
    int i;
    if (!msg) { memset(out, 0, 20); return; }
    if (len > 0 && data) memcpy(msg, data, len);
    msg[len] = 0x80u;
    for (i = 0; i < 8; i++) {
        msg[padded - 1 - i] = (uint8_t)(bit_len >> (i * 8));
    }
    for (off = 0; off < padded; off += 64) {
        uint32_t w[80];
        uint32_t a, b, c, d, e;
        for (i = 0; i < 16; i++) {
            w[i] = ((uint32_t)msg[off + i * 4] << 24) |
                   ((uint32_t)msg[off + i * 4 + 1] << 16) |
                   ((uint32_t)msg[off + i * 4 + 2] << 8) |
                   ((uint32_t)msg[off + i * 4 + 3]);
        }
        for (i = 16; i < 80; i++) {
            w[i] = mb_rol32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
        }
        a = h0; b = h1; c = h2; d = h3; e = h4;
        for (i = 0; i < 80; i++) {
            uint32_t f, k, temp;
            if (i < 20)      { f = (b & c) | ((~b) & d); k = 0x5A827999u; }
            else if (i < 40) { f = b ^ c ^ d;            k = 0x6ED9EBA1u; }
            else if (i < 60) { f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDCu; }
            else             { f = b ^ c ^ d;            k = 0xCA62C1D6u; }
            temp = mb_rol32(a, 5) + f + e + k + w[i];
            e = d; d = c; c = mb_rol32(b, 30); b = a; a = temp;
        }
        h0 += a; h1 += b; h2 += c; h3 += d; h4 += e;
    }
    free(msg);
    for (i = 0; i < 4; i++) {
        out[i]      = (uint8_t)(h0 >> (24 - i * 8));
        out[4 + i]  = (uint8_t)(h1 >> (24 - i * 8));
        out[8 + i]  = (uint8_t)(h2 >> (24 - i * 8));
        out[12 + i] = (uint8_t)(h3 >> (24 - i * 8));
        out[16 + i] = (uint8_t)(h4 >> (24 - i * 8));
    }
}

static void mb_sha1_hex(const uint8_t *data, size_t len, char out_hex[41]) {
    static const char *HEX = "0123456789abcdef";
    uint8_t dig[20];
    int i;
    mb_sha1_compute(data, len, dig);
    for (i = 0; i < 20; i++) {
        out_hex[i * 2]     = HEX[(dig[i] >> 4) & 0xF];
        out_hex[i * 2 + 1] = HEX[dig[i] & 0xF];
    }
    out_hex[40] = '\0';
}

/* ---------------- Portable file / dir helpers ---------------- */
static int mb_core_dir_exists(const char *path) {
    struct stat st;
    if (!path || !*path) return 0;
#ifdef _WIN32
    {
        DWORD attr = GetFileAttributesA(path);
        return (attr != INVALID_FILE_ATTRIBUTES) && ((attr & FILE_ATTRIBUTE_DIRECTORY) != 0);
    }
#else
    return stat(path, &st) == 0 && S_ISDIR(st.st_mode);
#endif
}

static uint64_t mb_core_dir_size_bytes(const char *dir) {
    uint64_t total = 0;
#ifdef _WIN32
    char pat[1100];
    WIN32_FIND_DATAA fd;
    HANDLE h;
    snprintf(pat, sizeof(pat), "%s\\*", dir);
    h = FindFirstFileA(pat, &fd);
    if (h == INVALID_HANDLE_VALUE) return 0;
    do {
        if (strcmp(fd.cFileName, ".") == 0 || strcmp(fd.cFileName, "..") == 0) continue;
        char child[1100];
        snprintf(child, sizeof(child), "%s\\%s", dir, fd.cFileName);
        if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
            total += mb_core_dir_size_bytes(child);
        } else {
            total += ((uint64_t)fd.nFileSizeHigh << 32) | (uint64_t)fd.nFileSizeLow;
        }
    } while (FindNextFileA(h, &fd));
    FindClose(h);
#else
    DIR *d = opendir(dir);
    struct dirent *de;
    if (!d) return 0;
    while ((de = readdir(d)) != NULL) {
        char child[1100];
        struct stat st;
        if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
        snprintf(child, sizeof(child), "%s/%s", dir, de->d_name);
        if (stat(child, &st) == 0) {
            if (S_ISDIR(st.st_mode)) total += mb_core_dir_size_bytes(child);
            else if (S_ISREG(st.st_mode)) total += (uint64_t)st.st_size;
        }
    }
    closedir(d);
#endif
    return total;
}

static int mb_core_read_file_all(const char *path, uint8_t **out_buf, size_t *out_len) {
    FILE *f = fopen(path, "rb");
    long sz;
    uint8_t *buf;
    size_t rd;
    if (!f) return 0;
    fseek(f, 0, SEEK_END);
    sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (sz < 0) { fclose(f); return 0; }
    buf = (uint8_t *)malloc((size_t)sz + 1);
    if (!buf) { fclose(f); return 0; }
    rd = sz > 0 ? fread(buf, 1, (size_t)sz, f) : 0;
    fclose(f);
    buf[rd] = 0;
    *out_buf = buf;
    *out_len = rd;
    return 1;
}

static int mb_rs_meta_cmp(const void *a, const void *b) {
    return strcmp(((const MBRsFileMeta *)a)->name, ((const MBRsFileMeta *)b)->name);
}

static void mb_rs_collect_dir(const char *root, MBRsFileMeta *items, int *count, int max_items) {
#ifdef _WIN32
    char pat[1100];
    WIN32_FIND_DATAA fd;
    HANDLE h;
    snprintf(pat, sizeof(pat), "%s*", root);
    h = FindFirstFileA(pat, &fd);
    if (h == INVALID_HANDLE_VALUE) return;
    do {
        if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
        if (_stricmp(fd.cFileName, "remotecache.vdf") == 0) continue;
        if (fd.cFileName[0] == '.') continue;
        if (*count >= max_items) break;
        char full[1200];
        uint8_t *data = NULL;
        size_t len = 0;
        ULARGE_INTEGER t;
        MBRsFileMeta *m = &items[(*count)++];
        memset(m, 0, sizeof(*m));
        snprintf(m->name, sizeof(m->name), "%s", fd.cFileName);
        snprintf(full, sizeof(full), "%s%s", root, fd.cFileName);
        m->size = ((uint64_t)fd.nFileSizeHigh << 32) | (uint64_t)fd.nFileSizeLow;
        t.LowPart = fd.ftLastWriteTime.dwLowDateTime;
        t.HighPart = fd.ftLastWriteTime.dwHighDateTime;
        m->mtime = (t.QuadPart / 10000000ULL) > 11644473600ULL
            ? (t.QuadPart / 10000000ULL) - 11644473600ULL : 0;
        if (mb_core_read_file_all(full, &data, &len)) {
            mb_sha1_hex(data, len, m->sha1);
            free(data);
        } else {
            mb_sha1_hex((const uint8_t *)"", 0, m->sha1);
        }
    } while (FindNextFileA(h, &fd));
    FindClose(h);
#else
    DIR *d = opendir(root);
    struct dirent *de;
    if (!d) return;
    while ((de = readdir(d)) != NULL && *count < max_items) {
        char full[1200];
        struct stat st;
        uint8_t *data = NULL;
        size_t len = 0;
        if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
        if (strcasecmp(de->d_name, "remotecache.vdf") == 0) continue;
        if (de->d_name[0] == '.') continue;
        snprintf(full, sizeof(full), "%s%s", root, de->d_name);
        if (stat(full, &st) != 0 || !S_ISREG(st.st_mode)) continue;
        MBRsFileMeta *m = &items[(*count)++];
        memset(m, 0, sizeof(*m));
        snprintf(m->name, sizeof(m->name), "%s", de->d_name);
        m->size = (uint64_t)st.st_size;
        m->mtime = (uint64_t)st.st_mtime;
        if (mb_core_read_file_all(full, &data, &len)) {
            mb_sha1_hex(data, len, m->sha1);
            free(data);
        } else {
            mb_sha1_hex((const uint8_t *)"", 0, m->sha1);
        }
    }
    closedir(d);
#endif
    if (*count > 1) qsort(items, (size_t)*count, sizeof(MBRsFileMeta), mb_rs_meta_cmp);
}

static int mb_rs_core_write_remotecache(const char *save_root, uint32_t app_id) {
    char rc_path[1200];
    MBRsFileMeta *items;
    int count = 0, i;
    FILE *f;
    size_t l;
    if (!save_root || !*save_root) return 0;
    items = (MBRsFileMeta *)calloc(MB_MAX_RS_FILES, sizeof(MBRsFileMeta));
    if (!items) return 0;
    mb_rs_collect_dir(save_root, items, &count, MB_MAX_RS_FILES);
    l = strlen(save_root);
    snprintf(rc_path, sizeof(rc_path), "%s%sremotecache.vdf",
             save_root, (l > 0 && (save_root[l - 1] == '\\' || save_root[l - 1] == '/')) ? "" : (MB_PATH_SEP == '\\' ? "\\" : "/"));
    f = fopen(rc_path, "wb");
    if (!f) { free(items); return 0; }
    fprintf(f, "\"%u\"\n{\n\t\"ChangeNumber\"\t\t\"0\"\n\t\"OSType\"\t\t\"0\"\n", app_id);
    for (i = 0; i < count; i++) {
        fprintf(f,
            "\t\"%s\"\n\t{\n"
            "\t\t\"root\"\t\t\"0\"\n"
            "\t\t\"size\"\t\t\"%llu\"\n"
            "\t\t\"localtime\"\t\t\"%llu\"\n"
            "\t\t\"time\"\t\t\"%llu\"\n"
            "\t\t\"remotetime\"\t\t\"0\"\n"
            "\t\t\"sha\"\t\t\"%s\"\n"
            "\t\t\"syncstate\"\t\t\"3\"\n"
            "\t\t\"persiststate\"\t\t\"0\"\n"
            "\t\t\"platformstosync2\"\t\t\"-1\"\n"
            "\t}\n",
            items[i].name,
            (unsigned long long)items[i].size,
            (unsigned long long)items[i].mtime,
            (unsigned long long)items[i].mtime,
            items[i].sha1);
    }
    fprintf(f, "}\n");
    fclose(f);
    free(items);
    return 1;
}

/* ---------------- Workshop Manifest / ACF Enumeration ---------------- */
static int mb_ugc_cmp(const void *a, const void *b) {
    uint64_t ia = ((const MBWorkshopItemEntry *)a)->id;
    uint64_t ib = ((const MBWorkshopItemEntry *)b)->id;
    if (ia < ib) return -1;
    if (ia > ib) return 1;
    return 0;
}

static const char *mb_json_skip_ws(const char *p) {
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    return p;
}

static int mb_json_read_uint64(const char *obj, const char *key, uint64_t *out) {
    char pat[64];
    const char *p;
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    p = strstr(obj, pat);
    if (!p) return 0;
    p = mb_json_skip_ws(p + strlen(pat));
    if (*p != ':') return 0;
    p = mb_json_skip_ws(p + 1);
    if (*p == '"') p++;
    *out = strtoull(p, NULL, 10);
    return 1;
}

static int mb_json_read_bool(const char *obj, const char *key, int *out) {
    char pat[64];
    const char *p;
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    p = strstr(obj, pat);
    if (!p) return 0;
    p = mb_json_skip_ws(p + strlen(pat));
    if (*p != ':') return 0;
    p = mb_json_skip_ws(p + 1);
    if (strncmp(p, "true", 4) == 0) { *out = 1; return 1; }
    if (strncmp(p, "false", 5) == 0) { *out = 0; return 1; }
    *out = (*p == '1') ? 1 : 0;
    return 1;
}

/*
 * Loads enabled & on-disk Workshop items for `app_id` from:
 *   <workshop_base>/machbox_workshop_manifest.json (preferred)
 * or falls back to scanning <workshop_base>/appworkshop_<appid>.acf.
 * `workshop_base` points to `...\steamapps\workshop`.
 * `guest_content_base` is the guest path prefix (`C:\Program Files (x86)\Steam\steamapps\workshop\content\<appid>`).
 */
static int mb_ugc_core_load(const char *workshop_base,
                            const char *guest_content_base,
                            uint32_t app_id,
                            MBWorkshopItemEntry *out_items,
                            int max_items) {
    char manifest_path[1200];
    uint8_t *data = NULL;
    size_t len = 0;
    int count = 0;
    if (!workshop_base || !*workshop_base || !out_items || max_items <= 0) return 0;

    snprintf(manifest_path, sizeof(manifest_path), "%s%cmachbox_workshop_manifest.json",
             workshop_base, MB_PATH_SEP);
    if (mb_core_read_file_all(manifest_path, &data, &len)) {
        const char *arr = strstr((const char *)data, "\"items\"");
        const char *p = arr ? strchr(arr, '[') : NULL;
        while (p && count < max_items) {
            const char *open = strchr(p, '{');
            const char *close;
            char obj[2048];
            size_t olen;
            uint64_t id = 0, sz = 0, tu = 0, mf = 0;
            int enabled = 0, installed = 1;
            if (!open) break;
            close = strchr(open, '}');
            if (!close) break;
            olen = (size_t)(close - open + 1);
            if (olen >= sizeof(obj)) olen = sizeof(obj) - 1;
            memcpy(obj, open, olen);
            obj[olen] = '\0';
            p = close + 1;

            if (!mb_json_read_uint64(obj, "id", &id) || id == 0) continue;
            mb_json_read_bool(obj, "enabled", &enabled);
            mb_json_read_bool(obj, "installed", &installed);
            mb_json_read_uint64(obj, "size_bytes", &sz);
            mb_json_read_uint64(obj, "time_updated", &tu);
            mb_json_read_uint64(obj, "manifest_id", &mf);

            if (!enabled || !installed) continue;

            MBWorkshopItemEntry *it = &out_items[count];
            memset(it, 0, sizeof(*it));
            snprintf(it->host_dir, sizeof(it->host_dir), "%s%ccontent%c%u%c%llu",
                     workshop_base, MB_PATH_SEP, MB_PATH_SEP, app_id, MB_PATH_SEP, (unsigned long long)id);
            if (!mb_core_dir_exists(it->host_dir)) continue;

            it->id = id;
            it->enabled = 1;
            it->installed = 1;
            it->manifest_id = mf;
            it->time_updated = (uint32_t)tu;
            it->size_bytes = sz > 0 ? sz : mb_core_dir_size_bytes(it->host_dir);
            if (guest_content_base && *guest_content_base) {
                snprintf(it->guest_dir, sizeof(it->guest_dir), "%s%c%llu",
                         guest_content_base, (strchr(guest_content_base, '\\') ? '\\' : MB_PATH_SEP),
                         (unsigned long long)id);
            } else {
                snprintf(it->guest_dir, sizeof(it->guest_dir), "%s", it->host_dir);
            }
            count++;
        }
        free(data);
    } else {
        /* Fallback: parse appworkshop_<appid>.acf WorkshopItemsInstalled */
        char acf_path[1200];
        snprintf(acf_path, sizeof(acf_path), "%s%cappworkshop_%u.acf",
                 workshop_base, MB_PATH_SEP, app_id);
        if (mb_core_read_file_all(acf_path, &data, &len)) {
            const char *sec = strstr((const char *)data, "\"WorkshopItemsInstalled\"");
            const char *p = sec ? strchr(sec, '{') : NULL;
            if (p) {
                int depth = 1;
                p++;
                while (*p && depth > 0 && count < max_items) {
                    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
                    if (*p == '{') { depth++; p++; continue; }
                    if (*p == '}') { depth--; p++; continue; }
                    if (*p == '"' && depth == 1) {
                        char id_str[64] = {0};
                        size_t k = 0;
                        uint64_t id = 0;
                        p++;
                        while (*p && *p != '"' && k < sizeof(id_str) - 1) id_str[k++] = *p++;
                        if (*p == '"') p++;
                        id = strtoull(id_str, NULL, 10);
                        if (id != 0) {
                            MBWorkshopItemEntry *it = &out_items[count];
                            memset(it, 0, sizeof(*it));
                            snprintf(it->host_dir, sizeof(it->host_dir), "%s%ccontent%c%u%c%llu",
                                     workshop_base, MB_PATH_SEP, MB_PATH_SEP, app_id, MB_PATH_SEP,
                                     (unsigned long long)id);
                            if (mb_core_dir_exists(it->host_dir)) {
                                it->id = id;
                                it->enabled = 1;
                                it->installed = 1;
                                it->size_bytes = mb_core_dir_size_bytes(it->host_dir);
                                if (guest_content_base && *guest_content_base) {
                                    snprintf(it->guest_dir, sizeof(it->guest_dir), "%s%c%llu",
                                             guest_content_base,
                                             (strchr(guest_content_base, '\\') ? '\\' : MB_PATH_SEP),
                                             (unsigned long long)id);
                                } else {
                                    snprintf(it->guest_dir, sizeof(it->guest_dir), "%s", it->host_dir);
                                }
                                count++;
                            }
                        }
                        continue;
                    }
                    p++;
                }
            }
            free(data);
        }
    }

    if (count > 1) qsort(out_items, (size_t)count, sizeof(MBWorkshopItemEntry), mb_ugc_cmp);
    return count;
}

static const MBWorkshopItemEntry *mb_ugc_core_find(const MBWorkshopItemEntry *items,
                                                   int count,
                                                   uint64_t id) {
    int i;
    for (i = 0; i < count; i++) {
        if (items[i].id == id) return &items[i];
    }
    return NULL;
}

#endif /* MACHBOX_STEAM_UGC_REMOTE_CORE_H */
