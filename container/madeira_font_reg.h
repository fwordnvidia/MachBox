// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#ifndef MACHBOX_MADEIRA_FONT_REG_H
#define MACHBOX_MADEIRA_FONT_REG_H

#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

static inline int mb_reg_starts_with(const char *line, const char *prefix) {
    return line && prefix && strncmp(line, prefix, strlen(prefix)) == 0;
}

static inline int mb_reg_is_section_header(const char *line) {
    return line && line[0] == '[';
}

/* Extract quoted key name from a Wine .reg value line like `"MS Shell Dlg"="..."`. */
static inline bool mb_reg_extract_key(const char *line, char *out, size_t out_cap) {
    if (!line || line[0] != '"' || !out || out_cap < 2) return false;
    size_t i = 1, n = 0;
    while (line[i] && line[i] != '"') {
        if (line[i] == '\\' && line[i + 1]) {
            if (n + 2 >= out_cap) return false;
            out[n++] = line[i++];
            out[n++] = line[i++];
            continue;
        }
        if (n + 1 >= out_cap) return false;
        out[n++] = line[i++];
    }
    if (line[i] != '"') return false;
    const char *after = line + i + 1;
    if (*after != '=') return false;
    out[n] = '\0';
    return true;
}

static inline bool mb_reg_is_managed_subst_key(const char *key) {
    static const char *const kKeys[] = {
        "MS Shell Dlg",
        "MS Shell Dlg 2",
        "Microsoft YaHei",
        "Microsoft YaHei UI",
        "SimSun",
        "NSimSun",
        "SimHei",
        "PMingLiU",
        "MS UI Gothic",
        "Meiryo",
    };
    for (size_t i = 0; i < sizeof(kKeys) / sizeof(kKeys[0]); i++) {
        if (strcmp(key, kKeys[i]) == 0) return true;
    }
    return false;
}

static inline bool mb_reg_should_replace_subst_value(const char *line, const char *target_family) {
    const char *eq = strchr(line, '=');
    if (!eq || eq[1] != '"') return true;
    const char *val = eq + 2;
    size_t fam_len = strlen(target_family);
    if (strncmp(val, target_family, fam_len) == 0 && val[fam_len] == '"') {
        return false; /* already mapped to target_family */
    }
    /* Replace default Wine placeholder targets that do not ship CJK glyphs on iOS. */
    static const char *const kLegacyDefaults[] = {
        "SimSun\"", "NSimSun\"", "SimHei\"", "Tahoma\"", "MS Sans Serif\"",
        "Microsoft YaHei\"", "Microsoft YaHei UI\"", "PMingLiU\"",
        "MS UI Gothic\"", "Meiryo\"", "PingFang SC\"", "Hiragino Sans W3\"",
    };
    for (size_t i = 0; i < sizeof(kLegacyDefaults) / sizeof(kLegacyDefaults[0]); i++) {
        if (strcmp(val, kLegacyDefaults[i]) == 0) return true;
    }
    return false;
}

static inline bool mb_reg_is_managed_syslink_key(const char *key) {
    return strcmp(key, "Tahoma") == 0 ||
           strcmp(key, "Segoe UI") == 0 ||
           strcmp(key, "Microsoft Sans Serif") == 0;
}

/* Idempotently updates FontSubstitutes & FontLink\SystemLink inside `input` Wine system.reg text.
 * Preserves every other section and key byte-for-byte (MachineGuid, ProductId, CurrentBuildNumber,
 * ComputerName, etc. are NEVER modified).
 * Returns a heap-allocated NUL-terminated string (caller frees) and sets *out_changed. */
static inline char *mb_reg_patch_cjk_fonts(const char *input,
                                           const char *font_filename,
                                           const char *font_family,
                                           bool *out_changed) {
    if (out_changed) *out_changed = false;
    if (!input || !font_filename || !font_filename[0] || !font_family || !font_family[0]) {
        return NULL;
    }

    static const char *const kSubstKeys[] = {
        "MS Shell Dlg",
        "MS Shell Dlg 2",
        "Microsoft YaHei",
        "Microsoft YaHei UI",
        "SimSun",
        "NSimSun",
        "SimHei",
        "PMingLiU",
        "MS UI Gothic",
        "Meiryo",
    };
    static const char *const kLinkKeys[] = {
        "Tahoma",
        "Segoe UI",
        "Microsoft Sans Serif",
    };
    const size_t kSubstCount = sizeof(kSubstKeys) / sizeof(kSubstKeys[0]);
    const size_t kLinkCount = sizeof(kLinkKeys) / sizeof(kLinkKeys[0]);
    bool subst_seen[10] = {false};
    bool link_seen[3] = {false};

    const char *kSubstHdr = "[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion\\\\FontSubstitutes]";
    const char *kLinkHdr = "[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion\\\\FontLink\\\\SystemLink]";

    size_t in_len = strlen(input);
    size_t out_cap = in_len + 4096;
    size_t out_len = 0;
    char *out = (char *)malloc(out_cap);
    if (!out) return NULL;

    char link_prefix[256];
    snprintf(link_prefix, sizeof(link_prefix), "%s,%s\\0", font_filename, font_family);

    bool changed = false;
    bool has_subst_section = false;
    bool has_link_section = false;
    int cur_sec = 0; /* 0=other, 1=FontSubstitutes, 2=FontLink\SystemLink */

    const char *p = input;
    while (*p) {
        const char *nl = strchr(p, '\n');
        size_t line_len = nl ? (size_t)(nl - p) : strlen(p);
        size_t raw_len = nl ? (line_len + 1) : line_len;
        bool has_cr = (line_len > 0 && p[line_len - 1] == '\r');
        size_t content_len = has_cr ? (line_len - 1) : line_len;

        char line_stack[4096];
        char *line = (content_len < sizeof(line_stack)) ? line_stack : (char *)malloc(content_len + 1);
        if (!line) { free(out); return NULL; }
        memcpy(line, p, content_len);
        line[content_len] = '\0';

        if (mb_reg_is_section_header(line)) {
            /* Flush any missing keys at the end of the section we are leaving. */
            if (cur_sec == 1) {
                for (size_t i = 0; i < kSubstCount; i++) {
                    if (!subst_seen[i]) {
                        char add[512];
                        int al = snprintf(add, sizeof(add), "\"%s\"=\"%s\"\n", kSubstKeys[i], font_family);
                        if (al > 0) {
                            if (out_len + (size_t)al + 1 > out_cap) {
                                out_cap = (out_len + (size_t)al + 4096) * 2;
                                char *no = (char *)realloc(out, out_cap);
                                if (!no) { if (line != line_stack) free(line); free(out); return NULL; }
                                out = no;
                            }
                            memcpy(out + out_len, add, (size_t)al);
                            out_len += (size_t)al;
                            changed = true;
                        }
                    }
                }
            } else if (cur_sec == 2) {
                for (size_t i = 0; i < kLinkCount; i++) {
                    if (!link_seen[i]) {
                        char add[512];
                        int al = snprintf(add, sizeof(add), "\"%s\"=str(7):\"%s\"\n", kLinkKeys[i], link_prefix);
                        if (al > 0) {
                            if (out_len + (size_t)al + 1 > out_cap) {
                                out_cap = (out_len + (size_t)al + 4096) * 2;
                                char *no = (char *)realloc(out, out_cap);
                                if (!no) { if (line != line_stack) free(line); free(out); return NULL; }
                                out = no;
                            }
                            memcpy(out + out_len, add, (size_t)al);
                            out_len += (size_t)al;
                            changed = true;
                        }
                    }
                }
            }
            if (mb_reg_starts_with(line, kSubstHdr)) {
                cur_sec = 1;
                has_subst_section = true;
            } else if (mb_reg_starts_with(line, kLinkHdr)) {
                cur_sec = 2;
                has_link_section = true;
            } else {
                cur_sec = 0;
            }
            if (out_len + raw_len + 1 > out_cap) {
                out_cap = (out_len + raw_len + 4096) * 2;
                char *no = (char *)realloc(out, out_cap);
                if (!no) { if (line != line_stack) free(line); free(out); return NULL; }
                out = no;
            }
            memcpy(out + out_len, p, raw_len);
            out_len += raw_len;
        } else if (cur_sec == 1) {
            char key[256];
            if (mb_reg_extract_key(line, key, sizeof(key)) && mb_reg_is_managed_subst_key(key)) {
                for (size_t i = 0; i < kSubstCount; i++) {
                    if (strcmp(key, kSubstKeys[i]) == 0) subst_seen[i] = true;
                }
                if (mb_reg_should_replace_subst_value(line, font_family)) {
                    char repl[512];
                    int rl = snprintf(repl, sizeof(repl), "\"%s\"=\"%s\"%s",
                                      key, font_family, nl ? "\n" : "");
                    if (rl > 0) {
                        if (out_len + (size_t)rl + 1 > out_cap) {
                            out_cap = (out_len + (size_t)rl + 4096) * 2;
                            char *no = (char *)realloc(out, out_cap);
                            if (!no) { if (line != line_stack) free(line); free(out); return NULL; }
                            out = no;
                        }
                        memcpy(out + out_len, repl, (size_t)rl);
                        out_len += (size_t)rl;
                        changed = true;
                    }
                } else {
                    if (out_len + raw_len + 1 > out_cap) {
                        out_cap = (out_len + raw_len + 4096) * 2;
                        char *no = (char *)realloc(out, out_cap);
                        if (!no) { if (line != line_stack) free(line); free(out); return NULL; }
                        out = no;
                    }
                    memcpy(out + out_len, p, raw_len);
                    out_len += raw_len;
                }
            } else {
                if (out_len + raw_len + 1 > out_cap) {
                    out_cap = (out_len + raw_len + 4096) * 2;
                    char *no = (char *)realloc(out, out_cap);
                    if (!no) { if (line != line_stack) free(line); free(out); return NULL; }
                    out = no;
                }
                memcpy(out + out_len, p, raw_len);
                out_len += raw_len;
            }
        } else if (cur_sec == 2) {
            char key[256];
            if (mb_reg_extract_key(line, key, sizeof(key)) && mb_reg_is_managed_syslink_key(key)) {
                for (size_t i = 0; i < kLinkCount; i++) {
                    if (strcmp(key, kLinkKeys[i]) == 0) link_seen[i] = true;
                }
                const char *tag = "=str(7):\"";
                const char *tagpos = strstr(line, tag);
                if (tagpos) {
                    const char *rest = tagpos + strlen(tag);
                    const char *stale_pf = "PingFangUI.ttc,PingFang SC\\0";
                    const char *stale_hira = "HiraginoKakuGothic.ttc,Hiragino Sans W3\\0";
                    bool strip_stale = false;
                    if (strcmp(font_filename, "PingFangUI.ttc") != 0 &&
                        strncmp(rest, stale_pf, strlen(stale_pf)) == 0) {
                        rest += strlen(stale_pf);
                        strip_stale = true;
                    }
                    if (strcmp(font_filename, "HiraginoKakuGothic.ttc") != 0 &&
                        strncmp(rest, stale_hira, strlen(stale_hira)) == 0) {
                        rest += strlen(stale_hira);
                        strip_stale = true;
                    }
                    bool need_prepend = (strstr(rest, link_prefix) == NULL);
                    if (strip_stale || need_prepend) {
                        size_t head_len = (size_t)((tagpos + strlen(tag)) - line);
                        size_t pfx_len = need_prepend ? strlen(link_prefix) : 0;
                        size_t rest_len = strlen(rest);
                        size_t need = head_len + pfx_len + rest_len + 4;
                        if (out_len + need + 1 > out_cap) {
                            out_cap = (out_len + need + 4096) * 2;
                            char *no = (char *)realloc(out, out_cap);
                            if (!no) { if (line != line_stack) free(line); free(out); return NULL; }
                            out = no;
                        }
                        memcpy(out + out_len, line, head_len);
                        out_len += head_len;
                        if (pfx_len > 0) {
                            memcpy(out + out_len, link_prefix, pfx_len);
                            out_len += pfx_len;
                        }
                        memcpy(out + out_len, rest, rest_len);
                        out_len += rest_len;
                        if (nl) out[out_len++] = '\n';
                        changed = true;
                    } else {
                        if (out_len + raw_len + 1 > out_cap) {
                            out_cap = (out_len + raw_len + 4096) * 2;
                            char *no = (char *)realloc(out, out_cap);
                            if (!no) { if (line != line_stack) free(line); free(out); return NULL; }
                            out = no;
                        }
                        memcpy(out + out_len, p, raw_len);
                        out_len += raw_len;
                    }
                } else {
                    if (out_len + raw_len + 1 > out_cap) {
                        out_cap = (out_len + raw_len + 4096) * 2;
                        char *no = (char *)realloc(out, out_cap);
                        if (!no) { if (line != line_stack) free(line); free(out); return NULL; }
                        out = no;
                    }
                    memcpy(out + out_len, p, raw_len);
                    out_len += raw_len;
                }
            } else {
                if (out_len + raw_len + 1 > out_cap) {
                    out_cap = (out_len + raw_len + 4096) * 2;
                    char *no = (char *)realloc(out, out_cap);
                    if (!no) { if (line != line_stack) free(line); free(out); return NULL; }
                    out = no;
                }
                memcpy(out + out_len, p, raw_len);
                out_len += raw_len;
            }
        } else {
            if (out_len + raw_len + 1 > out_cap) {
                out_cap = (out_len + raw_len + 4096) * 2;
                char *no = (char *)realloc(out, out_cap);
                if (!no) { if (line != line_stack) free(line); free(out); return NULL; }
                out = no;
            }
            memcpy(out + out_len, p, raw_len);
            out_len += raw_len;
        }

        if (line != line_stack) free(line);
        if (!nl) break;
        p = nl + 1;
    }

    /* Flush EOF if the last section was one of the managed sections. */
    if (cur_sec == 1) {
        for (size_t i = 0; i < kSubstCount; i++) {
            if (!subst_seen[i]) {
                char add[512];
                int al = snprintf(add, sizeof(add), "\n\"%s\"=\"%s\"", kSubstKeys[i], font_family);
                if (al > 0) {
                    if (out_len + (size_t)al + 2 > out_cap) {
                        out_cap = out_len + (size_t)al + 4096;
                        char *no = (char *)realloc(out, out_cap);
                        if (!no) { free(out); return NULL; }
                        out = no;
                    }
                    memcpy(out + out_len, add, (size_t)al);
                    out_len += (size_t)al;
                    changed = true;
                }
            }
        }
    } else if (cur_sec == 2) {
        for (size_t i = 0; i < kLinkCount; i++) {
            if (!link_seen[i]) {
                char add[512];
                int al = snprintf(add, sizeof(add), "\n\"%s\"=str(7):\"%s\"", kLinkKeys[i], link_prefix);
                if (al > 0) {
                    if (out_len + (size_t)al + 2 > out_cap) {
                        out_cap = out_len + (size_t)al + 4096;
                        char *no = (char *)realloc(out, out_cap);
                        if (!no) { free(out); return NULL; }
                        out = no;
                    }
                    memcpy(out + out_len, add, (size_t)al);
                    out_len += (size_t)al;
                    changed = true;
                }
            }
        }
    }

    if (!has_subst_section) {
        char hdr[256];
        int hl = snprintf(hdr, sizeof(hdr), "\n%s\n", kSubstHdr);
        if (hl > 0) {
            if (out_len + (size_t)hl + 4096 > out_cap) {
                out_cap = out_len + (size_t)hl + 4096;
                char *no = (char *)realloc(out, out_cap);
                if (!no) { free(out); return NULL; }
                out = no;
            }
            memcpy(out + out_len, hdr, (size_t)hl);
            out_len += (size_t)hl;
            for (size_t i = 0; i < kSubstCount; i++) {
                int al = snprintf(out + out_len, out_cap - out_len, "\"%s\"=\"%s\"\n", kSubstKeys[i], font_family);
                if (al > 0) out_len += (size_t)al;
            }
            changed = true;
        }
    }
    if (!has_link_section) {
        char hdr[256];
        int hl = snprintf(hdr, sizeof(hdr), "\n%s\n", kLinkHdr);
        if (hl > 0) {
            if (out_len + (size_t)hl + 4096 > out_cap) {
                out_cap = out_len + (size_t)hl + 4096;
                char *no = (char *)realloc(out, out_cap);
                if (!no) { free(out); return NULL; }
                out = no;
            }
            memcpy(out + out_len, hdr, (size_t)hl);
            out_len += (size_t)hl;
            for (size_t i = 0; i < kLinkCount; i++) {
                int al = snprintf(out + out_len, out_cap - out_len, "\"%s\"=str(7):\"%s\"\n", kLinkKeys[i], link_prefix);
                if (al > 0) out_len += (size_t)al;
            }
            changed = true;
        }
    }

    out[out_len] = '\0';
    if (out_changed) *out_changed = changed;
    return out;
}

#ifdef __cplusplus
}
#endif

#endif /* MACHBOX_MADEIRA_FONT_REG_H */
