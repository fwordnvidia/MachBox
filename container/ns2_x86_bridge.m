// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <Foundation/Foundation.h>
#include "include/madeira_bridge.h"
#include "NS2Transport.h"
#include <math.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define NS2_EXPORT __attribute__((visibility("default")))

static pthread_mutex_t g_ns2_x86_mu = PTHREAD_MUTEX_INITIALIZER;
static bool g_ns2_x86_started = false;
static bool g_ns2_x86_swap_abxy = false;
static bool g_ns2_x86_split = false;
static ns2_status g_ns2_x86_status = NS2_STATUS_IDLE;
static ns2_kind g_ns2_x86_kinds[2] = { NS2_KIND_NONE, NS2_KIND_NONE };
static ns2_state g_ns2_x86_states[2];
static bool g_ns2_x86_has_state[2] = { false, false };

static int16_t clamp_stick_i16(int32_t v) {
    if (v > 32767) return 32767;
    if (v < -32767) return -32767;
    return (int16_t)v;
}

static void on_ns2_x86_player_state(int player, ns2_kind kind, const ns2_state *state, void *ctx) {
    (void)ctx;
    if (player < 0 || player >= 2) return;
    pthread_mutex_lock(&g_ns2_x86_mu);
    g_ns2_x86_kinds[player] = kind;
    if (state) {
        g_ns2_x86_states[player] = *state;
        g_ns2_x86_has_state[player] = true;
    } else {
        memset(&g_ns2_x86_states[player], 0, sizeof(ns2_state));
        g_ns2_x86_has_state[player] = false;
    }
    pthread_mutex_unlock(&g_ns2_x86_mu);
}

static void on_ns2_x86_p1_state(const ns2_state *state, void *ctx) {
    on_ns2_x86_player_state(0, ns2_get_output_kind(), state, ctx);
}

static void on_ns2_x86_status(ns2_status status, const char *message, void *ctx) {
    (void)message;
    (void)ctx;
    pthread_mutex_lock(&g_ns2_x86_mu);
    g_ns2_x86_status = status;
    pthread_mutex_unlock(&g_ns2_x86_mu);
}

NS2_EXPORT bool MachBoxNS2X86Start(void) {
    pthread_mutex_lock(&g_ns2_x86_mu);
    bool already = g_ns2_x86_started;
    bool split = g_ns2_x86_split;
    pthread_mutex_unlock(&g_ns2_x86_mu);
    if (already) return true;

    ns2_set_joycon_raw(0);
    ns2_set_joycon_split(split ? 1 : 0);
    ns2_set_player_callback(on_ns2_x86_player_state);
    int ok = ns2_start(on_ns2_x86_p1_state, on_ns2_x86_status, NULL);
    pthread_mutex_lock(&g_ns2_x86_mu);
    g_ns2_x86_started = (ok != 0);
    if (g_ns2_x86_started) {
        ns2_set_active(1);
    }
    pthread_mutex_unlock(&g_ns2_x86_mu);
    return ok != 0;
}

NS2_EXPORT void MachBoxNS2X86Stop(void) {
    ns2_set_player_callback(NULL);
    ns2_shutdown("x86_stop", 400);
    pthread_mutex_lock(&g_ns2_x86_mu);
    g_ns2_x86_started = false;
    g_ns2_x86_status = NS2_STATUS_IDLE;
    memset(g_ns2_x86_has_state, 0, sizeof(g_ns2_x86_has_state));
    memset(g_ns2_x86_states, 0, sizeof(g_ns2_x86_states));
    pthread_mutex_unlock(&g_ns2_x86_mu);
}

NS2_EXPORT void MachBoxNS2X86Scan(void) {
    if (!MachBoxNS2X86Start()) return;
    ns2_rescan();
}

NS2_EXPORT void MachBoxNS2X86ApplyOptions(bool splitPlayers, bool swapABXY, bool opticalMouse) {
    (void)opticalMouse;
    pthread_mutex_lock(&g_ns2_x86_mu);
    g_ns2_x86_split = splitPlayers;
    g_ns2_x86_swap_abxy = swapABXY;
    pthread_mutex_unlock(&g_ns2_x86_mu);
    ns2_set_joycon_split(splitPlayers ? 1 : 0);
}

NS2_EXPORT bool MachBoxNS2X86IsConnected(void) {
    pthread_mutex_lock(&g_ns2_x86_mu);
    bool conn = g_ns2_x86_started && (g_ns2_x86_status == NS2_STATUS_READY || g_ns2_x86_has_state[0]);
    pthread_mutex_unlock(&g_ns2_x86_mu);
    return conn;
}

NS2_EXPORT void MachBoxNS2X86StatusSummary(char *buf, size_t n) {
    if (!buf || n == 0) return;
    pthread_mutex_lock(&g_ns2_x86_mu);
    bool started = g_ns2_x86_started;
    ns2_status st = g_ns2_x86_status;
    ns2_kind k = g_ns2_x86_kinds[0];
    bool hasP2 = g_ns2_x86_has_state[1];
    pthread_mutex_unlock(&g_ns2_x86_mu);
    if (!started) {
        snprintf(buf, n, "Off");
        return;
    }
    const char *kName = (k == NS2_KIND_PRO) ? "Pro 2"
        : ((k == NS2_KIND_JOYCON_PAIR) ? "Joy-Con 2 (L+R)"
        : ((k == NS2_KIND_JOYCON_L) ? "Joy-Con 2 (L)"
        : ((k == NS2_KIND_JOYCON_R) ? "Joy-Con 2 (R)" : "JC2")));
    if (st == NS2_STATUS_READY) {
        snprintf(buf, n, "%s%s", kName, hasP2 ? " + 2P" : "");
    } else if (st == NS2_STATUS_SCANNING || st == NS2_STATUS_CONNECTING || st == NS2_STATUS_INITIALIZING) {
        snprintf(buf, n, "Scanning...");
    } else {
        snprintf(buf, n, "Standby");
    }
}

NS2_EXPORT bool MachBoxNS2X86PollPlayerState(int player, MachBoxGamepadState *outState) {
    if (outState) memset(outState, 0, sizeof(*outState));
    if (player < 0 || player >= 2) return false;
    pthread_mutex_lock(&g_ns2_x86_mu);
    bool active = g_ns2_x86_started && g_ns2_x86_has_state[player];
    ns2_state raw = g_ns2_x86_states[player];
    bool swap = g_ns2_x86_swap_abxy;
    pthread_mutex_unlock(&g_ns2_x86_mu);
    if (!active) return false;

    if (outState) {
        uint64_t b = raw.buttons;
        uint16_t xb = 0;
        if ((b >> 13) & 1ULL) xb |= 0x0001u; // Dpad Up
        if ((b >> 15) & 1ULL) xb |= 0x0002u; // Dpad Down
        if ((b >> 12) & 1ULL) xb |= 0x0004u; // Dpad Left
        if ((b >> 14) & 1ULL) xb |= 0x0008u; // Dpad Right
        if ((b >> 10) & 1ULL) xb |= 0x0010u; // Plus -> Start
        if ((b >> 11) & 1ULL) xb |= 0x0020u; // Minus -> Back
        if ((b >> 4) & 1ULL)  xb |= 0x0040u; // LS
        if ((b >> 5) & 1ULL)  xb |= 0x0080u; // RS
        if ((b >> 6) & 1ULL)  xb |= 0x0100u; // L
        if ((b >> 7) & 1ULL)  xb |= 0x0200u; // R
        if ((b >> 16) & 1ULL) xb |= 0x0400u; // Home
        bool nA = ((b >> 0) & 1ULL) != 0;
        bool nB = ((b >> 1) & 1ULL) != 0;
        bool nX = ((b >> 2) & 1ULL) != 0;
        bool nY = ((b >> 3) & 1ULL) != 0;
        if (swap ? nB : nA) xb |= 0x1000u; // XINPUT A
        if (swap ? nA : nB) xb |= 0x2000u; // XINPUT B
        if (swap ? nY : nX) xb |= 0x4000u; // XINPUT X
        if (swap ? nX : nY) xb |= 0x8000u; // XINPUT Y

        outState->buttons = xb;
        outState->left_trigger = ((b >> 8) & 1ULL) ? 255 : 0;
        outState->right_trigger = ((b >> 9) & 1ULL) ? 255 : 0;
        outState->lx = clamp_stick_i16(raw.lx);
        outState->ly = clamp_stick_i16(raw.ly);
        outState->rx = clamp_stick_i16(raw.rx);
        outState->ry = clamp_stick_i16(raw.ry);
        outState->connected = 1;
    }
    return true;
}
