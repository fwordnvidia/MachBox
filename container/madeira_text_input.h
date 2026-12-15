// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#ifndef MACHBOX_MADEIRA_TEXT_INPUT_H
#define MACHBOX_MADEIRA_TEXT_INPUT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

static inline char mc_ascii_tolower(char c) {
    return (c >= 'A' && c <= 'Z') ? (char)(c + ('a' - 'A')) : c;
}

static inline bool mc_str_ieq(const char *a, const char *b) {
    if (!a || !b) return false;
    while (*a && *b) {
        if (mc_ascii_tolower(*a) != mc_ascii_tolower(*b)) return false;
        a++;
        b++;
    }
    return *a == '\0' && *b == '\0';
}

static inline bool mc_str_iprefix(const char *s, const char *prefix) {
    if (!s || !prefix) return false;
    while (*prefix) {
        if (!*s || mc_ascii_tolower(*s) != mc_ascii_tolower(*prefix)) return false;
        s++;
        prefix++;
    }
    return true;
}

/// Returns true for standard Win32 editable control window class names.
static inline bool mc_is_win32_text_input_class(const char *ascii_class) {
    if (!ascii_class || !ascii_class[0]) return false;
    if (mc_str_ieq(ascii_class, "edit") ||
        mc_str_ieq(ascii_class, "scintilla") ||
        mc_str_ieq(ascii_class, "tedit") ||
        mc_str_ieq(ascii_class, "textbox") ||
        mc_str_ieq(ascii_class, "combobox")) {
        return true;
    }
    if (mc_str_iprefix(ascii_class, "richedit") ||
        mc_str_iprefix(ascii_class, "msftedit") ||
        mc_str_iprefix(ascii_class, "windowsforms10.edit")) {
        return true;
    }
    return false;
}

/// Geometric detector for Windows IDC_IBEAM text-entry cursors.
static inline bool mc_is_ibeam_cursor_bgra(const uint32_t *bgra,
                                           int w,
                                           int h,
                                           int hot_x,
                                           int hot_y) {
    if (!bgra || w < 8 || h < 12 || w > 128 || h > 128) return false;

    int min_x = w, max_x = -1;
    int min_y = h, max_y = -1;
    for (int y = 0; y < h; y++) {
        const uint32_t *row = bgra + (size_t)y * (size_t)w;
        for (int x = 0; x < w; x++) {
            uint8_t alpha = (uint8_t)((row[x] >> 24) & 0xffu);
            if (alpha >= 0x40u) {
                if (x < min_x) min_x = x;
                if (x > max_x) max_x = x;
                if (y < min_y) min_y = y;
                if (y > max_y) max_y = y;
            }
        }
    }
    if (max_x < min_x || max_y < min_y) return false;

    int box_w = max_x - min_x + 1;
    int box_h = max_y - min_y + 1;
    if (box_h < 12 || box_w < 1) return false;
    if (box_w * 4 > box_h * 3) return false;

    // Require cursor hotspot to sit in the vertical middle band (rejects arrows/hands).
    if (hot_x < min_x || hot_x > max_x) return false;
    if (hot_y < min_y + box_h / 4 || hot_y > max_y - box_h / 4) return false;

    int cx = (min_x + max_x) / 2;
    int stem_rows = 0;
    int mid_y0 = min_y + box_h / 3;
    int mid_y1 = max_y - box_h / 3;
    int mid_max_span = 0;

    for (int y = min_y; y <= max_y; y++) {
        const uint32_t *row = bgra + (size_t)y * (size_t)w;
        bool has_stem = false;
        int r_min = w, r_max = -1;
        for (int x = min_x; x <= max_x; x++) {
            uint8_t alpha = (uint8_t)((row[x] >> 24) & 0xffu);
            if (alpha >= 0x40u) {
                if (x >= cx - 1 && x <= cx + 1) has_stem = true;
                if (x < r_min) r_min = x;
                if (x > r_max) r_max = x;
            }
        }
        if (has_stem) stem_rows++;
        if (y >= mid_y0 && y <= mid_y1 && r_max >= r_min) {
            int span = r_max - r_min + 1;
            if (span > mid_max_span) mid_max_span = span;
        }
    }

    if (stem_rows * 4 < box_h * 3) return false;
    if (mid_max_span == 0) return false;
    if (mid_max_span > 4 && (box_w < 5 || mid_max_span > box_w / 2)) return false;

    return true;
}

/// Maps US-layout ASCII / control codepoints to Windows virtual key codes + Shift state.
/// Returns false for non-ASCII (> 0x7E) so callers can dispatch them via KEYEVENTF_UNICODE.
static inline bool mc_ascii_to_win_vk(uint32_t cp, uint16_t *vk_out, bool *shift_out) {
    if (!vk_out || !shift_out) return false;
    *shift_out = false;

    if (cp >= 'a' && cp <= 'z') {
        *vk_out = (uint16_t)('A' + (cp - 'a'));
        return true;
    }
    if (cp >= 'A' && cp <= 'Z') {
        *vk_out = (uint16_t)cp;
        *shift_out = true;
        return true;
    }
    if (cp >= '0' && cp <= '9') {
        *vk_out = (uint16_t)cp;
        return true;
    }

    switch (cp) {
        case '\r':
        case '\n': *vk_out = 0x0D; return true; // VK_RETURN
        case '\t': *vk_out = 0x09; return true; // VK_TAB
        case '\b':
        case 0x7F: *vk_out = 0x08; return true; // VK_BACK
        case 0x1B: *vk_out = 0x1B; return true; // VK_ESCAPE
        case ' ':  *vk_out = 0x20; return true; // VK_SPACE
        case ')':  *vk_out = '0'; *shift_out = true; return true;
        case '!':  *vk_out = '1'; *shift_out = true; return true;
        case '@':  *vk_out = '2'; *shift_out = true; return true;
        case '#':  *vk_out = '3'; *shift_out = true; return true;
        case '$':  *vk_out = '4'; *shift_out = true; return true;
        case '%':  *vk_out = '5'; *shift_out = true; return true;
        case '^':  *vk_out = '6'; *shift_out = true; return true;
        case '&':  *vk_out = '7'; *shift_out = true; return true;
        case '*':  *vk_out = '8'; *shift_out = true; return true;
        case '(':  *vk_out = '9'; *shift_out = true; return true;
        case ';':  *vk_out = 0xBA; return true;
        case ':':  *vk_out = 0xBA; *shift_out = true; return true;
        case '=':  *vk_out = 0xBB; return true;
        case '+':  *vk_out = 0xBB; *shift_out = true; return true;
        case ',':  *vk_out = 0xBC; return true;
        case '<':  *vk_out = 0xBC; *shift_out = true; return true;
        case '-':  *vk_out = 0xBD; return true;
        case '_':  *vk_out = 0xBD; *shift_out = true; return true;
        case '.':  *vk_out = 0xBE; return true;
        case '>':  *vk_out = 0xBE; *shift_out = true; return true;
        case '/':  *vk_out = 0xBF; return true;
        case '?':  *vk_out = 0xBF; *shift_out = true; return true;
        case '`':  *vk_out = 0xC0; return true;
        case '~':  *vk_out = 0xC0; *shift_out = true; return true;
        case '[':  *vk_out = 0xDB; return true;
        case '{':  *vk_out = 0xDB; *shift_out = true; return true;
        case '\\': *vk_out = 0xDC; return true;
        case '|':  *vk_out = 0xDC; *shift_out = true; return true;
        case ']':  *vk_out = 0xDD; return true;
        case '}':  *vk_out = 0xDD; *shift_out = true; return true;
        case '\'': *vk_out = 0xDE; return true;
        case '"':  *vk_out = 0xDE; *shift_out = true; return true;
        default:   return false;
    }
}

#ifdef __cplusplus
}
#endif

#endif /* MACHBOX_MADEIRA_TEXT_INPUT_H */
