#include "bb_fingerprint.h"

#include <CommonCrypto/CommonDigest.h>
#include <ctype.h>
#include <dirent.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>

#define BB_MAX_IMAGE_BYTES (512ULL * 1024ULL * 1024ULL)
#define BB_MAX_SFO_BYTES   (512U * 1024U)
#define BB_SCAN_MAX_DEPTH  3
#define BB_CACHE_FILENAME  ".machbox_bb_eboot_cache"

static const char *const BB_SUPPORTED_109_SHA256 =
    "071df19c8880086d97182dbc057bc8cb37badaca57d9112683836b24a0444c0a";

static const char *const BB_WHITELIST_TITLE_IDS[] = {
    "CUSA00900", "CUSA00207", "CUSA00208", "CUSA00209", "CUSA00299",
    "CUSA01363", "CUSA03014", "CUSA03023", "CUSA03173", "CUSA03179"
};

static uint16_t rd_u16(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t rd_u32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t rd_u64(const uint8_t *p) {
    return (uint64_t)rd_u32(p) | ((uint64_t)rd_u32(p + 4) << 32);
}

static int ci_contains(const char *hay, const char *needle) {
    if (!hay || !needle || !*needle) return 0;
    size_t nlen = strlen(needle);
    for (const char *p = hay; *p; ++p) {
        size_t i = 0;
        while (i < nlen && p[i] &&
               tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) {
            ++i;
        }
        if (i == nlen) return 1;
    }
    return 0;
}

static int ci_ends_with(const char *str, const char *suffix) {
    if (!str || !suffix) return 0;
    size_t slen = strlen(str), xlen = strlen(suffix);
    if (slen < xlen) return 0;
    return strcasecmp(str + (slen - xlen), suffix) == 0;
}

static int is_dir_path(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 && S_ISDIR(st.st_mode);
}

static int is_file_path(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 && S_ISREG(st.st_mode);
}

static int path_join2(char *out, size_t cap, const char *a, const char *b) {
    int n = snprintf(out, cap, "%s/%s", a, b);
    return (n > 0 && (size_t)n < cap) ? 0 : -1;
}

static int is_bb_whitelisted_title_id(const char *tid) {
    if (!tid || !*tid) return 0;
    for (size_t i = 0; i < sizeof(BB_WHITELIST_TITLE_IDS) / sizeof(BB_WHITELIST_TITLE_IDS[0]); ++i) {
        if (strcasecmp(tid, BB_WHITELIST_TITLE_IDS[i]) == 0) return 1;
    }
    return 0;
}

static int is_pruned_dirname(const char *name) {
    static const char *const PRUNE[] = {
        ".", "..", "dvdroot_ps4", "user", "cache", ".git",
        "sce_module", "sce_sys", "savedata", "SaveData",
        "__MACOSX", "shader_cache", "shadps4", "logs", "tmp"
    };
    for (size_t i = 0; i < sizeof(PRUNE) / sizeof(PRUNE[0]); ++i) {
        if (strcmp(name, PRUNE[i]) == 0) return 1;
    }
    return 0;
}

static void copy_cstr_safe(char *dst, size_t cap, const uint8_t *src, size_t len) {
    if (!dst || cap == 0) return;
    size_t n = 0;
    while (n < len && n + 1 < cap && src[n] != '\0') {
        dst[n] = (char)src[n];
        ++n;
    }
    dst[n] = '\0';
}

int bb_fingerprint_parse_param_sfo(const char *sfo_path,
                                   char *title_id, size_t title_id_cap,
                                   char *content_id, size_t content_id_cap,
                                   char *title, size_t title_cap,
                                   char *app_ver, size_t app_ver_cap) {
    if (title_id && title_id_cap) title_id[0] = '\0';
    if (content_id && content_id_cap) content_id[0] = '\0';
    if (title && title_cap) title[0] = '\0';
    if (app_ver && app_ver_cap) app_ver[0] = '\0';
    if (!sfo_path || !*sfo_path) return -1;

    FILE *f = fopen(sfo_path, "rb");
    if (!f) return -1;

    struct stat st;
    if (fstat(fileno(f), &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 20 || st.st_size > BB_MAX_SFO_BYTES) {
        fclose(f);
        return -1;
    }

    size_t fsize = (size_t)st.st_size;
    uint8_t *buf = (uint8_t *)malloc(fsize);
    if (!buf) {
        fclose(f);
        return -1;
    }
    if (fread(buf, 1, fsize, f) != fsize) {
        free(buf);
        fclose(f);
        return -1;
    }
    fclose(f);

    if (memcmp(buf, "\x00PSF", 4) != 0) {
        free(buf);
        return -1;
    }

    uint32_t key_table_off = rd_u32(buf + 8);
    uint32_t data_table_off = rd_u32(buf + 12);
    uint32_t count = rd_u32(buf + 16);
    if (count > 4096 || (uint64_t)20 + (uint64_t)count * 16ULL > fsize ||
        key_table_off >= fsize || data_table_off > fsize) {
        free(buf);
        return -1;
    }

    char version_fallback[32] = "";
    for (uint32_t i = 0; i < count; ++i) {
        const uint8_t *ent = buf + 20 + (size_t)i * 16;
        uint16_t key_off = rd_u16(ent + 0);
        uint16_t fmt = rd_u16(ent + 2);
        uint32_t dlen = rd_u32(ent + 4);
        uint32_t doff = rd_u32(ent + 12);

        uint64_t kabs = (uint64_t)key_table_off + key_off;
        if (kabs >= fsize) continue;
        size_t kmax = fsize - (size_t)kabs;
        const char *key = (const char *)(buf + kabs);
        size_t klen = strnlen(key, kmax);
        if (klen == kmax) continue;

        /* 0x0204 = UTF-8 string, 0x0004 = UTF-8 special */
        if (fmt != 0x0204 && fmt != 0x0004) continue;
        uint64_t dabs = (uint64_t)data_table_off + doff;
        if (dabs > fsize || dlen > fsize - dabs) continue;
        const uint8_t *val = buf + dabs;

        if (strcmp(key, "TITLE_ID") == 0 && title_id) {
            copy_cstr_safe(title_id, title_id_cap, val, dlen);
        } else if (strcmp(key, "CONTENT_ID") == 0 && content_id) {
            copy_cstr_safe(content_id, content_id_cap, val, dlen);
        } else if (strcmp(key, "TITLE") == 0 && title) {
            copy_cstr_safe(title, title_cap, val, dlen);
        } else if (strcmp(key, "APP_VER") == 0 && app_ver) {
            copy_cstr_safe(app_ver, app_ver_cap, val, dlen);
        } else if (strcmp(key, "VERSION") == 0) {
            copy_cstr_safe(version_fallback, sizeof(version_fallback), val, dlen);
        }
    }
    if (app_ver && app_ver_cap && app_ver[0] == '\0' && version_fallback[0] != '\0') {
        snprintf(app_ver, app_ver_cap, "%s", version_fallback);
    }
    free(buf);
    return 0;
}

static int file_has_valid_eboot_magic(const char *eboot_path) {
    FILE *f = fopen(eboot_path, "rb");
    if (!f) return 0;
    uint8_t magic[4] = {0};
    size_t n = fread(magic, 1, 4, f);
    fclose(f);
    if (n != 4) return 0;
    return memcmp(magic, "\x7f" "ELF", 4) == 0 || memcmp(magic, "\x4f\x15\x3d\x1d", 4) == 0;
}

static int eboot_contains_sprj0005(const char *eboot_path) {
    static const char N1[] = "SPRJ0005";
    static const char N2[] = "N:\\SPRJ\\";
    static const char N3[] = "S\0P\0R\0J\0_\0C\0L\0I\0E\0N\0T";
    const size_t n1len = 8, n2len = 8, n3len = 22;
    const size_t overlap = 21;
    FILE *f = fopen(eboot_path, "rb");
    if (!f) return 0;

    uint8_t buf[65536 + 24];
    size_t carry = 0;
    int found = 0;
    for (;;) {
        size_t got = fread(buf + carry, 1, 65536, f);
        size_t total = carry + got;
        if (total >= n1len) {
            for (size_t i = 0; i <= total - n1len; ++i) {
                if (memcmp(buf + i, N1, n1len) == 0 || memcmp(buf + i, N2, n2len) == 0 ||
                    (i + n3len <= total && memcmp(buf + i, N3, n3len) == 0)) {
                    found = 1;
                    break;
                }
            }
            if (found) break;
        }
        if (got == 0) break;
        if (total >= overlap) {
            memmove(buf, buf + (total - overlap), overlap);
            carry = overlap;
        } else {
            memmove(buf, buf, total);
            carry = total;
        }
    }
    fclose(f);
    return found;
}

typedef struct {
    uint32_t type, flags;
    uint64_t offset, vaddr, filesz, memsz;
} BBPhdr;

typedef struct {
    uint64_t elf_off;
    uint64_t self_off;
    uint64_t size;
} BBSelfSeg;

static int pread_exact(int fd, void *dst, size_t len, uint64_t off) {
    uint8_t *p = (uint8_t *)dst;
    size_t done = 0;
    while (done < len) {
        ssize_t r = pread(fd, p + done, len - done, (off_t)(off + done));
        if (r <= 0) return -1;
        done += (size_t)r;
    }
    return 0;
}

static int read_elf_bytes_from_eboot(int fd, int is_self, uint64_t elf_base, uint64_t header_end,
                                     const BBSelfSeg *segs, int seg_count,
                                     uint64_t elf_off, uint8_t *dst, size_t len) {
    if (!is_self) {
        return pread_exact(fd, dst, len, elf_off);
    }
    /* Base header range [0, header_end) comes from elf_base. */
    if (elf_off < header_end) {
        size_t head_take = len;
        if (elf_off + head_take > header_end) head_take = (size_t)(header_end - elf_off);
        if (pread_exact(fd, dst, head_take, elf_base + elf_off) != 0) return -1;
    }
    for (int s = 0; s < seg_count; ++s) {
        uint64_t s_start = segs[s].elf_off;
        uint64_t s_end = s_start + segs[s].size;
        uint64_t req_end = elf_off + len;
        if (req_end <= s_start || elf_off >= s_end) continue;
        uint64_t ov_start = elf_off > s_start ? elf_off : s_start;
        uint64_t ov_end = req_end < s_end ? req_end : s_end;
        size_t ov_len = (size_t)(ov_end - ov_start);
        uint64_t src_off = segs[s].self_off + (ov_start - s_start);
        if (pread_exact(fd, dst + (ov_start - elf_off), ov_len, src_off) != 0) return -1;
    }
    return 0;
}

static BBEbootCompat compute_eboot_image_sha256(const char *eboot_path,
                                                 char *sha_hex_out, size_t sha_cap,
                                                 char *reason_out, size_t reason_cap) {
    if (sha_hex_out && sha_cap) sha_hex_out[0] = '\0';
    int fd = open(eboot_path, O_RDONLY);
    if (fd < 0) {
        snprintf(reason_out, reason_cap, "cannot open eboot.bin");
        return BB_EBOOT_ENCRYPTED_OR_INVALID;
    }

    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 64) {
        close(fd);
        snprintf(reason_out, reason_cap, "eboot.bin is empty or unreadable");
        return BB_EBOOT_ENCRYPTED_OR_INVALID;
    }
    uint64_t fsize = (uint64_t)st.st_size;

    uint8_t magic[32];
    if (pread_exact(fd, magic, 32, 0) != 0) {
        close(fd);
        snprintf(reason_out, reason_cap, "failed reading eboot.bin header");
        return BB_EBOOT_ENCRYPTED_OR_INVALID;
    }

    int is_self = 0;
    uint64_t elf_base = 0;
    BBSelfSeg *self_segs = NULL;
    int self_seg_count = 0;

    if (memcmp(magic, "\x7f" "ELF", 4) == 0) {
        is_self = 0;
        elf_base = 0;
    } else if (memcmp(magic, "\x4f\x15\x3d\x1d", 4) == 0) {
        is_self = 1;
        unsigned scount = rd_u16(magic + 24);
        elf_base = 32ULL + (uint64_t)scount * 32ULL;
        if (elf_base + 64 > fsize) {
            close(fd);
            snprintf(reason_out, reason_cap, "truncated PS4 SELF header");
            return BB_EBOOT_ENCRYPTED_OR_INVALID;
        }
        self_segs = (BBSelfSeg *)calloc(scount ? scount : 1, sizeof(BBSelfSeg));
        if (!self_segs) {
            close(fd);
            snprintf(reason_out, reason_cap, "out of memory");
            return BB_EBOOT_ENCRYPTED_OR_INVALID;
        }
        uint8_t segbuf[32];
        for (unsigned i = 0; i < scount; ++i) {
            if (pread_exact(fd, segbuf, 32, 32ULL + (uint64_t)i * 32ULL) != 0) {
                free(self_segs);
                close(fd);
                snprintf(reason_out, reason_cap, "failed reading SELF segment table");
                return BB_EBOOT_ENCRYPTED_OR_INVALID;
            }
            uint64_t flags = rd_u64(segbuf);
            if (!(flags & 0x800ULL)) continue;
            if (flags & 10ULL) {
                free(self_segs);
                close(fd);
                snprintf(reason_out, reason_cap, "encrypted/compressed SELF (requires decrypted FSELF/ELF)");
                return BB_EBOOT_ENCRYPTED_OR_INVALID;
            }
            uint64_t s_off = rd_u64(segbuf + 8);
            uint64_t s_sz = rd_u64(segbuf + 16);
            uint64_t s_mem = rd_u64(segbuf + 24);
            uint64_t s_end = 0;
            unsigned idx = (unsigned)((flags >> 20) & 4095U);
            if (s_sz != s_mem || __builtin_add_overflow(s_off, s_sz, &s_end) || s_end > fsize) {
                free(self_segs);
                close(fd);
                snprintf(reason_out, reason_cap, "invalid SELF segment layout");
                return BB_EBOOT_ENCRYPTED_OR_INVALID;
            }
            /* Temporarily store ph index in elf_off, resolved after reading phdrs. */
            self_segs[self_seg_count++] = (BBSelfSeg){(uint64_t)idx, s_off, s_sz};
        }
        if (self_seg_count == 0) {
            free(self_segs);
            close(fd);
            snprintf(reason_out, reason_cap, "encrypted retail SELF with no plaintext 0x800 segments");
            return BB_EBOOT_ENCRYPTED_OR_INVALID;
        }
    } else {
        close(fd);
        snprintf(reason_out, reason_cap, "unknown eboot.bin magic (expected ELF or PS4 FSELF)");
        return BB_EBOOT_ENCRYPTED_OR_INVALID;
    }

    uint8_t ehdr[64];
    uint64_t ehdr_end = 0;
    if (__builtin_add_overflow(elf_base, 64ULL, &ehdr_end) || ehdr_end > fsize ||
        pread_exact(fd, ehdr, 64, elf_base) != 0 ||
        memcmp(ehdr, "\x7f" "ELF\x02\x01\x01", 7) != 0 || rd_u16(ehdr + 18) != 62) {
        free(self_segs);
        close(fd);
        snprintf(reason_out, reason_cap, "expected little-endian x86-64 ELF");
        return BB_EBOOT_ENCRYPTED_OR_INVALID;
    }

    uint64_t entry = rd_u64(ehdr + 24);
    uint64_t phoff = rd_u64(ehdr + 32);
    unsigned phentsize = rd_u16(ehdr + 54);
    unsigned phnum = rd_u16(ehdr + 56);
    uint64_t ph_abs_start = 0, ph_abs_end = 0;
    if (phentsize != 56 || phnum == 0 || phnum >= 256 ||
        __builtin_add_overflow(elf_base, phoff, &ph_abs_start) ||
        __builtin_add_overflow(ph_abs_start, (uint64_t)phnum * 56ULL, &ph_abs_end) ||
        ph_abs_end > fsize) {
        free(self_segs);
        close(fd);
        snprintf(reason_out, reason_cap, "unsupported ELF program headers");
        return BB_EBOOT_ENCRYPTED_OR_INVALID;
    }

    BBPhdr ph[256];
    uint8_t pbuf[56];
    for (unsigned i = 0; i < phnum; ++i) {
        if (pread_exact(fd, pbuf, 56, ph_abs_start + (uint64_t)i * 56ULL) != 0) {
            free(self_segs);
            close(fd);
            snprintf(reason_out, reason_cap, "failed reading ELF program headers");
            return BB_EBOOT_ENCRYPTED_OR_INVALID;
        }
        ph[i].type = rd_u32(pbuf + 0);
        ph[i].flags = rd_u32(pbuf + 4);
        ph[i].offset = rd_u64(pbuf + 8);
        ph[i].vaddr = rd_u64(pbuf + 16);
        ph[i].filesz = rd_u64(pbuf + 32);
        ph[i].memsz = rd_u64(pbuf + 40);
    }

    if (is_self) {
        for (int s = 0; s < self_seg_count; ++s) {
            unsigned idx = (unsigned)self_segs[s].elf_off;
            if (idx >= phnum || self_segs[s].size != ph[idx].filesz) {
                free(self_segs);
                close(fd);
                snprintf(reason_out, reason_cap, "SELF segment/phdr mismatch");
                return BB_EBOOT_ENCRYPTED_OR_INVALID;
            }
            self_segs[s].elf_off = ph[idx].offset;
        }
    }

    BBPhdr loads[256];
    int load_count = 0;
    uint64_t image_size = 0;
    int entry_mapped = 0;
    for (unsigned i = 0; i < phnum; ++i) {
        /* PT_LOAD = 1, PT_SCE_RELRO = 0x61000010 */
        if (ph[i].type == 1U || ph[i].type == 0x61000010U) {
            uint64_t v_end = 0, f_end = 0, entry_next = 0;
            if (ph[i].filesz > ph[i].memsz ||
                __builtin_add_overflow(ph[i].vaddr, ph[i].memsz, &v_end) ||
                __builtin_add_overflow(ph[i].offset, ph[i].filesz, &f_end) ||
                (!is_self && f_end > fsize)) {
                free(self_segs);
                close(fd);
                snprintf(reason_out, reason_cap, "integer overflow or out-of-bounds ELF segment");
                return BB_EBOOT_ENCRYPTED_OR_INVALID;
            }
            loads[load_count++] = ph[i];
            if (v_end > image_size) {
                image_size = v_end;
            }
            if (!__builtin_add_overflow(entry, 1ULL, &entry_next) &&
                ph[i].vaddr <= entry && entry_next <= v_end) {
                entry_mapped = 1;
            }
        }
    }
    if (load_count == 0 || image_size == 0 || image_size > BB_MAX_IMAGE_BYTES || !entry_mapped) {
        free(self_segs);
        close(fd);
        snprintf(reason_out, reason_cap, "invalid ELF memory image");
        return BB_EBOOT_ENCRYPTED_OR_INVALID;
    }

    uint64_t header_end = phoff + (uint64_t)phnum * 56ULL;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);

    const size_t CHUNK = 65536;
    uint8_t *chunk_buf = (uint8_t *)malloc(CHUNK);
    if (!chunk_buf) {
        free(self_segs);
        close(fd);
        snprintf(reason_out, reason_cap, "out of memory hashing eboot");
        return BB_EBOOT_UNKNOWN;
    }

    for (uint64_t pos = 0; pos < image_size; pos += CHUNK) {
        size_t take = (size_t)((image_size - pos) < CHUNK ? (image_size - pos) : CHUNK);
        memset(chunk_buf, 0, take);
        for (int i = 0; i < load_count; ++i) {
            uint64_t seg_start = loads[i].vaddr;
            uint64_t seg_end = seg_start + loads[i].filesz;
            uint64_t win_end = pos + take;
            if (win_end <= seg_start || pos >= seg_end) continue;
            uint64_t ov_start = pos > seg_start ? pos : seg_start;
            uint64_t ov_end = win_end < seg_end ? win_end : seg_end;
            size_t ov_len = (size_t)(ov_end - ov_start);
            uint64_t elf_off = loads[i].offset + (ov_start - seg_start);
            if (read_elf_bytes_from_eboot(fd, is_self, elf_base, header_end,
                                          self_segs, self_seg_count,
                                          elf_off, chunk_buf + (ov_start - pos), ov_len) != 0) {
                free(chunk_buf);
                free(self_segs);
                close(fd);
                snprintf(reason_out, reason_cap, "truncated eboot.bin segment read");
                return BB_EBOOT_ENCRYPTED_OR_INVALID;
            }
        }
        CC_SHA256_Update(&ctx, chunk_buf, (CC_LONG)take);
    }

    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    free(chunk_buf);
    free(self_segs);
    close(fd);

    char hex[65];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; ++i) {
        snprintf(hex + i * 2, 3, "%02x", digest[i]);
    }
    hex[64] = '\0';
    if (sha_hex_out && sha_cap > 0) snprintf(sha_hex_out, sha_cap, "%s", hex);

    if (strcmp(hex, BB_SUPPORTED_109_SHA256) == 0) {
        snprintf(reason_out, reason_cap, "Verified Bloodborne v1.09 image");
        return BB_EBOOT_OK_109;
    }
    snprintf(reason_out, reason_cap,
             "eboot image %.12s... is not unmodified v1.09 (expected %.12s...)",
             hex, BB_SUPPORTED_109_SHA256);
    return BB_EBOOT_NOT_109;
}

static void verify_eboot_layer4_with_cache(const char *app0_dir, BBFingerprintResult *out) {
    struct stat st;
    if (stat(out->eboot_path, &st) != 0 || !S_ISREG(st.st_mode)) {
        out->eboot_compat = BB_EBOOT_ENCRYPTED_OR_INVALID;
        snprintf(out->compat_reason, sizeof(out->compat_reason), "missing eboot.bin");
        return;
    }

    int64_t fsize = (int64_t)st.st_size;
    int64_t mtime_s = (int64_t)st.st_mtimespec.tv_sec;
    int64_t mtime_ns = (int64_t)st.st_mtimespec.tv_nsec;

    char cache_path[2048];
    if (path_join2(cache_path, sizeof(cache_path), app0_dir, BB_CACHE_FILENAME) == 0) {
        FILE *cf = fopen(cache_path, "r");
        if (cf) {
            long long c_sz = 0, c_ms = 0, c_mns = 0;
            int c_compat = 0;
            char c_sha[65] = "";
            if (fscanf(cf, "%lld %lld %lld %d %64s", &c_sz, &c_ms, &c_mns, &c_compat, c_sha) == 5 &&
                c_sz == fsize && c_ms == mtime_s && c_mns == mtime_ns &&
                c_compat >= BB_EBOOT_OK_109 && c_compat <= BB_EBOOT_ENCRYPTED_OR_INVALID) {
                fclose(cf);
                out->eboot_compat = (BBEbootCompat)c_compat;
                out->cache_hit = 1;
                snprintf(out->image_sha256, sizeof(out->image_sha256), "%s", c_sha);
                if (c_compat == BB_EBOOT_OK_109) {
                    snprintf(out->compat_reason, sizeof(out->compat_reason), "Verified Bloodborne v1.09 image (cached)");
                } else {
                    snprintf(out->compat_reason, sizeof(out->compat_reason), "Non-1.09 or invalid eboot (cached %.12s...)", c_sha);
                }
                return;
            }
            fclose(cf);
        }
    }

    out->cache_hit = 0;
    out->eboot_compat = compute_eboot_image_sha256(
        out->eboot_path, out->image_sha256, sizeof(out->image_sha256),
        out->compat_reason, sizeof(out->compat_reason));

    if (path_join2(cache_path, sizeof(cache_path), app0_dir, BB_CACHE_FILENAME) == 0) {
        char tmp_path[2060];
        snprintf(tmp_path, sizeof(tmp_path), "%s.tmp", cache_path);
        FILE *wf = fopen(tmp_path, "w");
        if (wf) {
            fprintf(wf, "%lld %lld %lld %d %s\n",
                    (long long)fsize, (long long)mtime_s, (long long)mtime_ns,
                    (int)out->eboot_compat,
                    out->image_sha256[0] ? out->image_sha256 : "0");
            if (fclose(wf) == 0) rename(tmp_path, cache_path);
            else unlink(tmp_path);
        }
    }
}

typedef struct {
    int matched;
    BBFingerprintLayer layer;
    char app0_dir[1024];
    char eboot_path[1024];
    char title_id[32];
    char title[128];
    char app_ver[32];
    int saw_pc_exe;
    char detected_user_dir[1024];
} BBScanCtx;

static void check_user_dir_at(const char *parent_dir, BBScanCtx *ctx) {
    if (ctx->detected_user_dir[0] != '\0') return;
    char udir[2048], sdir[2048];
    if (path_join2(udir, sizeof(udir), parent_dir, "user") != 0 || !is_dir_path(udir)) return;
    if (path_join2(sdir, sizeof(sdir), udir, "savedata") != 0 || !is_dir_path(sdir)) return;
    snprintf(ctx->detected_user_dir, sizeof(ctx->detected_user_dir), "%s", udir);
}

static void inspect_candidate_dir(const char *dir, int depth, BBScanCtx *ctx) {
    if (!dir || depth > BB_SCAN_MAX_DEPTH) return;

    check_user_dir_at(dir, ctx);

    /* Detect Windows launcher shells in any visited dir (even after app0 match). */
    DIR *dp = opendir(dir);
    if (!dp) return;

    struct dirent *de;
    char subdirs[64][256];
    int n_subdirs = 0;

    while ((de = readdir(dp)) != NULL) {
        if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
        if (ci_ends_with(de->d_name, ".exe")) {
            ctx->saw_pc_exe = 1;
        }
        if (is_pruned_dirname(de->d_name)) continue;
        if (depth < BB_SCAN_MAX_DEPTH && n_subdirs < 64) {
            char child[2048];
            if (path_join2(child, sizeof(child), dir, de->d_name) == 0 && is_dir_path(child)) {
                snprintf(subdirs[n_subdirs++], sizeof(subdirs[0]), "%s", de->d_name);
            }
        }
    }
    closedir(dp);

    /* If we haven't matched a Bloodborne app0 directory yet, test Layer 1 then Layer 2 here. */
    if (!ctx->matched) {
        char eboot[2048], sfo[2048], dvdroot[2048];
        if (path_join2(eboot, sizeof(eboot), dir, "eboot.bin") == 0 && is_file_path(eboot)) {
            int explicitly_other_ps4 = 0;
            char tid[32] = "", cid[64] = "", title[128] = "", ver[32] = "";
            if (path_join2(sfo, sizeof(sfo), dir, "sce_sys/param.sfo") == 0 &&
                bb_fingerprint_parse_param_sfo(sfo, tid, sizeof(tid), cid, sizeof(cid),
                                               title, sizeof(title), ver, sizeof(ver)) == 0) {
                int bb_by_id = is_bb_whitelisted_title_id(tid);
                int bb_by_text = ci_contains(cid, "BLOODBORNE") || ci_contains(cid, "SPRJ0005") ||
                                 ci_contains(title, "BLOODBORNE") || ci_contains(title, "SPRJ0005");
                if (bb_by_id || bb_by_text) {
                    ctx->matched = 1;
                    ctx->layer = BB_FINGERPRINT_LAYER1_PARAM_SFO;
                    snprintf(ctx->app0_dir, sizeof(ctx->app0_dir), "%s", dir);
                    snprintf(ctx->eboot_path, sizeof(ctx->eboot_path), "%s", eboot);
                    snprintf(ctx->title_id, sizeof(ctx->title_id), "%s", tid[0] ? tid : "CUSA03173");
                    snprintf(ctx->title, sizeof(ctx->title), "%s", title[0] ? title : "Bloodborne");
                    snprintf(ctx->app_ver, sizeof(ctx->app_ver), "%s", ver);
                } else if (tid[0] != '\0' &&
                           (strncasecmp(tid, "CUSA", 4) == 0 || strncasecmp(tid, "PPSA", 4) == 0)) {
                    explicitly_other_ps4 = 1;
                }
            }

            /* Layer 2 fallback: param.sfo absent or blank/mod-stripped (and not another PS4 title). */
            if (!ctx->matched && !explicitly_other_ps4 &&
                path_join2(dvdroot, sizeof(dvdroot), dir, "dvdroot_ps4") == 0 && is_dir_path(dvdroot) &&
                file_has_valid_eboot_magic(eboot) && eboot_contains_sprj0005(eboot)) {
                ctx->matched = 1;
                ctx->layer = BB_FINGERPRINT_LAYER2_EBOOT_SPRJ;
                snprintf(ctx->app0_dir, sizeof(ctx->app0_dir), "%s", dir);
                snprintf(ctx->eboot_path, sizeof(ctx->eboot_path), "%s", eboot);
                snprintf(ctx->title_id, sizeof(ctx->title_id), "%s", tid[0] ? tid : "CUSA03173");
                snprintf(ctx->title, sizeof(ctx->title), "%s", title[0] ? title : "Bloodborne");
                snprintf(ctx->app_ver, sizeof(ctx->app_ver), "%s", ver);
            }
        }
    }

    for (int i = 0; i < n_subdirs; ++i) {
        char child[2048];
        if (path_join2(child, sizeof(child), dir, subdirs[i]) == 0) {
            inspect_candidate_dir(child, depth + 1, ctx);
        }
    }
}

int bb_fingerprint_scan_dir(const char *game_root_dir, BBFingerprintResult *out) {
    if (!out) return 0;
    memset(out, 0, sizeof(*out));
    if (!game_root_dir || !*game_root_dir || !is_dir_path(game_root_dir)) return 0;

    BBScanCtx ctx;
    memset(&ctx, 0, sizeof(ctx));
    inspect_candidate_dir(game_root_dir, 0, &ctx);

    if (!ctx.matched) return 0;

    out->matched = 1;
    out->match_layer = ctx.layer;
    out->stripped_pc_launcher_shell = ctx.saw_pc_exe;
    out->has_savedata = (ctx.detected_user_dir[0] != '\0') ? 1 : 0;
    snprintf(out->app0_dir, sizeof(out->app0_dir), "%s", ctx.app0_dir);
    snprintf(out->eboot_path, sizeof(out->eboot_path), "%s", ctx.eboot_path);
    snprintf(out->detected_user_dir, sizeof(out->detected_user_dir), "%s", ctx.detected_user_dir);
    snprintf(out->title_id, sizeof(out->title_id), "%s", ctx.title_id);
    snprintf(out->title, sizeof(out->title), "%s", ctx.title);
    snprintf(out->app_ver, sizeof(out->app_ver), "%s", ctx.app_ver);

    verify_eboot_layer4_with_cache(out->app0_dir, out);
    return 1;
}

static int path_is_within_root(const char *candidate, const char *real_root,
                               char *real_out, size_t real_cap) {
    char tmp[PATH_MAX];
    if (!candidate || !*candidate || !real_root || !*real_root) return 0;
    if (!realpath(candidate, tmp) || !is_dir_path(tmp)) return 0;
    size_t rlen = strlen(real_root);
    if (strcmp(tmp, real_root) != 0) {
        if (strncmp(tmp, real_root, rlen) != 0) return 0;
        if (real_root[rlen - 1] != '/' && tmp[rlen] != '/') return 0;
    }
    if (real_out && real_cap > 0) {
        if ((size_t)snprintf(real_out, real_cap, "%s", tmp) >= real_cap) return 0;
    }
    return 1;
}

static int find_user_dir_depth3(const char *dir, const char *real_root, int depth,
                                char *out_dir, size_t out_cap) {
    if (!dir || depth > BB_SCAN_MAX_DEPTH) return 0;

    char udir[2048], sdir[2048], real_u[PATH_MAX];
    if (path_join2(udir, sizeof(udir), dir, "user") == 0 &&
        path_is_within_root(udir, real_root, real_u, sizeof(real_u)) &&
        path_join2(sdir, sizeof(sdir), real_u, "savedata") == 0 &&
        is_dir_path(sdir)) {
        if ((size_t)snprintf(out_dir, out_cap, "%s", real_u) < out_cap) {
            return 1;
        }
    }

    if (depth >= BB_SCAN_MAX_DEPTH) return 0;
    DIR *dp = opendir(dir);
    if (!dp) return 0;
    struct dirent *de;
    while ((de = readdir(dp)) != NULL) {
        if (is_pruned_dirname(de->d_name)) continue;
        char child[2048];
        if (path_join2(child, sizeof(child), dir, de->d_name) == 0 && is_dir_path(child)) {
            if (find_user_dir_depth3(child, real_root, depth + 1, out_dir, out_cap)) {
                closedir(dp);
                return 1;
            }
        }
    }
    closedir(dp);
    return 0;
}

int bb_fingerprint_resolve_user_dir(const char *data_dir,
                                    const char *hint_user_dir,
                                    char *out_dir,
                                    size_t out_cap) {
    if (!data_dir || !*data_dir || !out_dir || out_cap == 0) return -1;
    out_dir[0] = '\0';

    char real_root[PATH_MAX];
    if (!realpath(data_dir, real_root) || !is_dir_path(real_root)) return -1;

    if (hint_user_dir && *hint_user_dir) {
        char real_hint[PATH_MAX], sdir[2048];
        if (path_is_within_root(hint_user_dir, real_root, real_hint, sizeof(real_hint)) &&
            path_join2(sdir, sizeof(sdir), real_hint, "savedata") == 0 &&
            is_dir_path(sdir)) {
            if ((size_t)snprintf(out_dir, out_cap, "%s", real_hint) < out_cap) {
                return 1;
            }
        }
    }

    if (find_user_dir_depth3(real_root, real_root, 0, out_dir, out_cap)) {
        return 1;
    }

    if (path_join2(out_dir, out_cap, real_root, "user") != 0) {
        out_dir[0] = '\0';
        return -1;
    }
    return 0;
}
