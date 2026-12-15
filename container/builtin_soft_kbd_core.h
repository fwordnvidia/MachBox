// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#ifndef MACHBOX_BUILTIN_SOFT_KBD_CORE_H
#define MACHBOX_BUILTIN_SOFT_KBD_CORE_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    bool is_vk;
    int32_t vk;
    char utf8[8];
} MachBoxSoftKeyAction;

typedef struct {
    uint64_t timeout_ms;
    uint64_t request_ms;
    bool pending;
    bool system_shown;
    bool fallback_triggered;
} MachBoxKbdFallbackState;

/// Resolves a soft key identifier ("a".."z", "0".."9", "esc", "tab", "bksp", "enter",
/// "space", "left", "up", "right", "down", "-", "=", "[", "]", ",", ".", "/")
/// into either a Win32 VK action or UTF-8 character input.
bool machbox_soft_kbd_resolve_key(const char *key_id, bool shift_on, MachBoxSoftKeyAction *out_action);

/// Initializes the 250ms system-keyboard fallback state machine.
void machbox_kbd_fallback_init(MachBoxKbdFallbackState *st, uint64_t timeout_ms);

/// Starts waiting for UIKeyboardWillShow. Returns `true` if built-in floating keyboard
/// fallback should activate immediately (becomeFirstResponder failed or hardware keyboard attached).
bool machbox_kbd_fallback_begin_request(MachBoxKbdFallbackState *st,
                                        uint64_t now_ms,
                                        bool become_ok,
                                        bool hw_kbd_attached);

/// Notifies the state machine that UIKeyboardWillShow arrived cleanly.
void machbox_kbd_fallback_on_system_shown(MachBoxKbdFallbackState *st);

/// Polls at timer expiry. Returns `true` exactly once when `now_ms - request_ms >= timeout_ms`
/// and the system keyboard never showed.
bool machbox_kbd_fallback_poll_timeout(MachBoxKbdFallbackState *st, uint64_t now_ms);

/// Cancels any pending wait state.
void machbox_kbd_fallback_reset(MachBoxKbdFallbackState *st);

#ifdef __cplusplus
}
#endif

#endif /* MACHBOX_BUILTIN_SOFT_KBD_CORE_H */
