// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#include "builtin_soft_kbd_core.h"

#include <stdio.h>
#include <string.h>

static void set_utf8_char(MachBoxSoftKeyAction *out, char c) {
    out->is_vk = false;
    out->vk = 0;
    out->utf8[0] = c;
    out->utf8[1] = '\0';
}

static void set_vk(MachBoxSoftKeyAction *out, int32_t vk) {
    out->is_vk = true;
    out->vk = vk;
    out->utf8[0] = '\0';
}

bool machbox_soft_kbd_resolve_key(const char *key_id, bool shift_on, MachBoxSoftKeyAction *out_action) {
    if (!key_id || !key_id[0] || !out_action) return false;
    memset(out_action, 0, sizeof(*out_action));

    if (key_id[1] == '\0') {
        char ch = key_id[0];
        if (ch >= 'a' && ch <= 'z') {
            set_utf8_char(out_action, shift_on ? (char)(ch - 'a' + 'A') : ch);
            return true;
        }
        if (ch >= 'A' && ch <= 'Z') {
            set_utf8_char(out_action, shift_on ? ch : (char)(ch - 'A' + 'a'));
            return true;
        }
        if (ch >= '0' && ch <= '9') {
            static const char kShiftedDigits[] = ")!@#$%^&*(";
            set_utf8_char(out_action, shift_on ? kShiftedDigits[ch - '0'] : ch);
            return true;
        }
        switch (ch) {
            case '-': set_utf8_char(out_action, shift_on ? '_' : '-'); return true;
            case '=': set_utf8_char(out_action, shift_on ? '+' : '='); return true;
            case '[': set_utf8_char(out_action, shift_on ? '{' : '['); return true;
            case ']': set_utf8_char(out_action, shift_on ? '}' : ']'); return true;
            case ',': set_utf8_char(out_action, shift_on ? '<' : ','); return true;
            case '.': set_utf8_char(out_action, shift_on ? '>' : '.'); return true;
            case '/': set_utf8_char(out_action, shift_on ? '?' : '/'); return true;
            case ' ': set_utf8_char(out_action, ' '); return true;
            default: return false;
        }
    }

    if (strcmp(key_id, "space") == 0) {
        set_utf8_char(out_action, ' ');
        return true;
    }
    if (strcmp(key_id, "esc") == 0) {
        set_vk(out_action, 0x1B);
        return true;
    }
    if (strcmp(key_id, "tab") == 0) {
        set_vk(out_action, 0x09);
        return true;
    }
    if (strcmp(key_id, "bksp") == 0) {
        set_vk(out_action, 0x08);
        return true;
    }
    if (strcmp(key_id, "enter") == 0) {
        set_vk(out_action, 0x0D);
        return true;
    }
    if (strcmp(key_id, "left") == 0) {
        set_vk(out_action, 0x25);
        return true;
    }
    if (strcmp(key_id, "up") == 0) {
        set_vk(out_action, 0x26);
        return true;
    }
    if (strcmp(key_id, "right") == 0) {
        set_vk(out_action, 0x27);
        return true;
    }
    if (strcmp(key_id, "down") == 0) {
        set_vk(out_action, 0x28);
        return true;
    }

    return false;
}

void machbox_kbd_fallback_init(MachBoxKbdFallbackState *st, uint64_t timeout_ms) {
    if (!st) return;
    memset(st, 0, sizeof(*st));
    st->timeout_ms = (timeout_ms > 0) ? timeout_ms : 250ULL;
}

bool machbox_kbd_fallback_begin_request(MachBoxKbdFallbackState *st,
                                        uint64_t now_ms,
                                        bool become_ok,
                                        bool hw_kbd_attached) {
    if (!st) return !become_ok;
    if (st->timeout_ms == 0) st->timeout_ms = 250ULL;

    st->request_ms = now_ms;
    st->system_shown = false;
    st->fallback_triggered = false;

    if (!become_ok || hw_kbd_attached) {
        st->pending = false;
        st->fallback_triggered = true;
        return true;
    }

    st->pending = true;
    return false;
}

void machbox_kbd_fallback_on_system_shown(MachBoxKbdFallbackState *st) {
    if (!st) return;
    st->system_shown = true;
    st->pending = false;
}

bool machbox_kbd_fallback_poll_timeout(MachBoxKbdFallbackState *st, uint64_t now_ms) {
    if (!st) return false;
    if (!st->pending || st->system_shown || st->fallback_triggered) {
        return false;
    }
    if (now_ms >= st->request_ms && (now_ms - st->request_ms) >= st->timeout_ms) {
        st->pending = false;
        st->fallback_triggered = true;
        return true;
    }
    return false;
}

void machbox_kbd_fallback_reset(MachBoxKbdFallbackState *st) {
    if (!st) return;
    uint64_t t = st->timeout_ms;
    memset(st, 0, sizeof(*st));
    st->timeout_ms = (t > 0) ? t : 250ULL;
}
