// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#include "touch_mouse_core.h"

#include <math.h>
#include <string.h>

static int32_t clamp_i32(int32_t v, int32_t lo, int32_t hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static float clamp01(float v) {
    if (!(v > 0.0f)) return 0.0f;
    if (v > 1.0f) return 1.0f;
    return v;
}

static int32_t clamp_double_to_i32(double v, int32_t lo, int32_t hi) {
    if (!isfinite(v)) return lo;
    if (v <= (double)lo) return lo;
    if (v >= (double)hi) return hi;
    return (int32_t)llround(v);
}

static void push_ev(MachBoxTouchMouseOut *out, uint32_t kind, int32_t x, int32_t y) {
    if (!out || out->count >= MB_TOUCH_MAX_OUT_EVENTS) return;
    MachBoxTouchMouseEvent *ev = &out->events[out->count++];
    ev->kind = kind;
    ev->x = x;
    ev->y = y;
    ev->flags = 0;
}

static void zero_out(MachBoxTouchMouseOut *out) {
    if (out) memset(out, 0, sizeof(*out));
}

static MachBoxTouchMouseMode resolve_effective_mode(const MachBoxTouchMouseState *st) {
    if (!st) return MB_TOUCH_MOUSE_DIRECT_TAP;
    if (st->configured_mode == MB_TOUCH_MOUSE_AUTO) {
        return st->cursor_clipped_or_recentered
            ? MB_TOUCH_MOUSE_CAMERA_3D
            : MB_TOUCH_MOUSE_DIRECT_TAP;
    }
    if ((uint32_t)st->configured_mode > (uint32_t)MB_TOUCH_MOUSE_AUTO) {
        return MB_TOUCH_MOUSE_DIRECT_TAP;
    }
    return st->configured_mode;
}

void machbox_touch_compute_aspect_fit_rect(float win_w,
                                           float win_h,
                                           float game_w,
                                           float game_h,
                                           MachBoxViewportRect *out_rect) {
    if (!out_rect) return;
    float ww = (win_w > 0.0f) ? win_w : 1.0f;
    float wh = (win_h > 0.0f) ? win_h : 1.0f;
    float gw = (game_w > 0.0f) ? game_w : ww;
    float gh = (game_h > 0.0f) ? game_h : wh;

    float scale_x = ww / gw;
    float scale_y = wh / gh;
    float scale = (scale_x < scale_y) ? scale_x : scale_y;
    float vw = gw * scale;
    float vh = gh * scale;

    out_rect->x = (ww - vw) * 0.5f;
    out_rect->y = (wh - vh) * 0.5f;
    out_rect->w = vw;
    out_rect->h = vh;
    out_rect->game_w = gw;
    out_rect->game_h = gh;
}

void machbox_touch_viewport_for_render_view(float render_w,
                                            float render_h,
                                            float contents_x,
                                            float contents_y,
                                            float contents_w,
                                            float contents_h,
                                            float game_w,
                                            float game_h,
                                            MachBoxViewportRect *out_rect) {
    if (!out_rect) return;
    float rw = (render_w > 0.0f) ? render_w : 1.0f;
    float rh = (render_h > 0.0f) ? render_h : 1.0f;
    float cw = (contents_w > 0.0f && contents_w <= 1.0f) ? contents_w : 1.0f;
    float ch = (contents_h > 0.0f && contents_h <= 1.0f) ? contents_h : 1.0f;
    float cx = clamp01(contents_x);
    float cy = clamp01(contents_y);
    float gw = (game_w > 0.0f) ? game_w : rw;
    float gh = (game_h > 0.0f) ? game_h : rh;

    out_rect->x = cx * rw;
    out_rect->y = cy * rh;
    out_rect->w = cw * rw;
    out_rect->h = ch * rh;
    out_rect->game_w = gw;
    out_rect->game_h = gh;
}

void machbox_touch_map_to_norm65535(const MachBoxViewportRect *vp,
                                    float touch_x,
                                    float touch_y,
                                    int32_t *out_x65535,
                                    int32_t *out_y65535,
                                    int32_t *out_px_x,
                                    int32_t *out_px_y) {
    float vpx = (vp && isfinite(vp->x)) ? vp->x : 0.0f;
    float vpy = (vp && isfinite(vp->y)) ? vp->y : 0.0f;
    float vpw = (vp && isfinite(vp->w) && vp->w > 0.0f) ? vp->w : 1.0f;
    float vph = (vp && isfinite(vp->h) && vp->h > 0.0f) ? vp->h : 1.0f;
    float gw = (vp && isfinite(vp->game_w) && vp->game_w > 0.0f) ? vp->game_w : 1280.0f;
    float gh = (vp && isfinite(vp->game_h) && vp->game_h > 0.0f) ? vp->game_h : 720.0f;
    float tx = isfinite(touch_x) ? touch_x : vpx;
    float ty = isfinite(touch_y) ? touch_y : vpy;

    float ux = clamp01((tx - vpx) / vpw);
    float uy = clamp01((ty - vpy) / vph);

    int32_t nx = clamp_i32((int32_t)llround((double)ux * 65535.0), 0, 65535);
    int32_t ny = clamp_i32((int32_t)llround((double)uy * 65535.0), 0, 65535);

    if (out_x65535) *out_x65535 = nx;
    if (out_y65535) *out_y65535 = ny;

    int32_t max_px_x = (gw > 1.0f) ? clamp_double_to_i32((double)gw - 1.0, 0, 1000000) : 0;
    int32_t max_px_y = (gh > 1.0f) ? clamp_double_to_i32((double)gh - 1.0, 0, 1000000) : 0;
    if (out_px_x) *out_px_x = clamp_i32((int32_t)llround((double)ux * (double)max_px_x), 0, max_px_x);
    if (out_px_y) *out_px_y = clamp_i32((int32_t)llround((double)uy * (double)max_px_y), 0, max_px_y);
}

void machbox_touch_norm65535_to_view_point(const MachBoxViewportRect *vp,
                                           int32_t x65535,
                                           int32_t y65535,
                                           float *out_x,
                                           float *out_y) {
    float vpx = vp ? vp->x : 0.0f;
    float vpy = vp ? vp->y : 0.0f;
    float vpw = (vp && vp->w > 0.0f) ? vp->w : 1.0f;
    float vph = (vp && vp->h > 0.0f) ? vp->h : 1.0f;
    float ux = (float)clamp_i32(x65535, 0, 65535) / 65535.0f;
    float uy = (float)clamp_i32(y65535, 0, 65535) / 65535.0f;
    if (out_x) *out_x = vpx + ux * vpw;
    if (out_y) *out_y = vpy + uy * vph;
}

void machbox_touch_mouse_init(MachBoxTouchMouseState *st, MachBoxTouchMouseMode mode) {
    if (!st) return;
    memset(st, 0, sizeof(*st));
    st->configured_mode = ((uint32_t)mode <= (uint32_t)MB_TOUCH_MOUSE_AUTO) ? mode : MB_TOUCH_MOUSE_DIRECT_TAP;
    st->cursor_visible = true;
    st->cursor_clipped_or_recentered = false;
    st->effective_mode = resolve_effective_mode(st);
    st->cursor_x_norm = 32767;
    st->cursor_y_norm = 32767;
}

void machbox_touch_mouse_set_mode(MachBoxTouchMouseState *st, MachBoxTouchMouseMode mode) {
    if (!st) return;
    st->configured_mode = ((uint32_t)mode <= (uint32_t)MB_TOUCH_MOUSE_AUTO) ? mode : MB_TOUCH_MOUSE_DIRECT_TAP;
    st->effective_mode = resolve_effective_mode(st);
}

MachBoxTouchMouseMode machbox_touch_mouse_update_cursor_state(MachBoxTouchMouseState *st,
                                                              bool cursor_visible,
                                                              bool cursor_clipped_or_recentered) {
    if (!st) return MB_TOUCH_MOUSE_DIRECT_TAP;
    st->cursor_visible = cursor_visible;
    st->cursor_clipped_or_recentered = cursor_clipped_or_recentered;
    st->effective_mode = resolve_effective_mode(st);
    return st->effective_mode;
}

MachBoxTouchMouseMode machbox_touch_mouse_effective_mode(const MachBoxTouchMouseState *st) {
    return st ? st->effective_mode : MB_TOUCH_MOUSE_DIRECT_TAP;
}

static void flush_fast_tap_up(MachBoxTouchMouseState *st, MachBoxTouchMouseOut *out) {
    if (st->fast_tap_pending_up) {
        push_ev(out, MACHBOX_MOUSE_EV_LEFT_UP, st->last_norm_x, st->last_norm_y);
        st->fast_tap_pending_up = false;
        st->left_is_down = false;
    }
}

static void release_single_finger_if_needed(MachBoxTouchMouseState *st, MachBoxTouchMouseOut *out) {
    st->pending_left_down = false;
    if (st->left_is_down) {
        push_ev(out, MACHBOX_MOUSE_EV_LEFT_UP, st->last_norm_x, st->last_norm_y);
        st->left_is_down = false;
    }
    st->fast_tap_pending_up = false;
    st->finger_down = false;
}

void machbox_touch_mouse_cancel_active(MachBoxTouchMouseState *st,
                                       MachBoxTouchMouseOut *out) {
    zero_out(out);
    if (!st) return;
    release_single_finger_if_needed(st, out);
    st->long_press_fired = false;
    st->moved_past_slop = false;
    st->two_finger_active = false;
    st->two_finger_scrolled = false;
    st->wheel_accum = 0.0f;
}

void machbox_touch_mouse_tick(MachBoxTouchMouseState *st,
                              uint64_t now_ms,
                              MachBoxTouchMouseOut *out) {
    zero_out(out);
    if (!st) return;

    if (st->fast_tap_pending_up && now_ms >= st->fast_tap_up_ms) {
        push_ev(out, MACHBOX_MOUSE_EV_LEFT_UP, st->last_norm_x, st->last_norm_y);
        st->fast_tap_pending_up = false;
        st->left_is_down = false;
    }

    if (!st->finger_down) return;
    MachBoxTouchMouseMode mode = st->effective_mode;
    if (mode != MB_TOUCH_MOUSE_DIRECT_TAP) return;

    if (st->pending_left_down && now_ms >= st->down_ms &&
        (now_ms - st->down_ms) >= MB_TOUCH_HOVER_DELAY_MS) {
        push_ev(out, MACHBOX_MOUSE_EV_LEFT_DOWN, st->last_norm_x, st->last_norm_y);
        st->pending_left_down = false;
        st->left_is_down = true;
    }

    if (!st->long_press_fired && !st->moved_past_slop && now_ms >= st->down_ms &&
        (now_ms - st->down_ms) >= MB_TOUCH_LONG_PRESS_MS) {
        st->pending_left_down = false;
        if (st->left_is_down) {
            push_ev(out, MACHBOX_MOUSE_EV_LEFT_UP, st->last_norm_x, st->last_norm_y);
            st->left_is_down = false;
        }
        push_ev(out, MACHBOX_MOUSE_EV_RIGHT_DOWN, st->last_norm_x, st->last_norm_y);
        push_ev(out, MACHBOX_MOUSE_EV_RIGHT_UP, st->last_norm_x, st->last_norm_y);
        st->long_press_fired = true;
        if (out) out->trigger_haptic_right_click = true;
    }
}

void machbox_touch_mouse_touch_began(MachBoxTouchMouseState *st,
                                     const MachBoxViewportRect *vp,
                                     float x,
                                     float y,
                                     uint64_t now_ms,
                                     MachBoxTouchMouseOut *out) {
    zero_out(out);
    if (!st) return;

    flush_fast_tap_up(st, out);
    st->two_finger_active = false;

    int32_t nx = st->cursor_x_norm;
    int32_t ny = st->cursor_y_norm;
    if (st->effective_mode == MB_TOUCH_MOUSE_DIRECT_TAP) {
        machbox_touch_map_to_norm65535(vp, x, y, &nx, &ny, NULL, NULL);
        st->cursor_x_norm = nx;
        st->cursor_y_norm = ny;
        push_ev(out, MACHBOX_MOUSE_EV_MOVE_ABS, nx, ny);
        st->pending_left_down = true;
    } else {
        st->pending_left_down = false;
    }

    st->finger_down = true;
    st->left_is_down = false;
    st->long_press_fired = false;
    st->moved_past_slop = false;
    st->down_ms = now_ms;
    st->down_pt_x = x;
    st->down_pt_y = y;
    st->last_pt_x = x;
    st->last_pt_y = y;
    st->down_norm_x = nx;
    st->down_norm_y = ny;
    st->last_norm_x = nx;
    st->last_norm_y = ny;
}

void machbox_touch_mouse_touch_moved(MachBoxTouchMouseState *st,
                                     const MachBoxViewportRect *vp,
                                     float x,
                                     float y,
                                     uint64_t now_ms,
                                     MachBoxTouchMouseOut *out) {
    zero_out(out);
    if (!st || !st->finger_down) return;

    float total_dx = x - st->down_pt_x;
    float total_dy = y - st->down_pt_y;
    float total_dist = hypotf(total_dx, total_dy);

    MachBoxTouchMouseMode mode = st->effective_mode;
    if (mode == MB_TOUCH_MOUSE_DIRECT_TAP) {
        if (total_dist >= MB_TOUCH_LONG_PRESS_SLOP_PT) {
            st->moved_past_slop = true;
        }
        int32_t nx = st->last_norm_x;
        int32_t ny = st->last_norm_y;
        machbox_touch_map_to_norm65535(vp, x, y, &nx, &ny, NULL, NULL);
        st->cursor_x_norm = nx;
        st->cursor_y_norm = ny;
        st->last_norm_x = nx;
        st->last_norm_y = ny;
        st->last_pt_x = x;
        st->last_pt_y = y;

        if (st->long_press_fired) return;
        if (st->pending_left_down && now_ms >= st->down_ms &&
            (now_ms - st->down_ms) >= MB_TOUCH_HOVER_DELAY_MS) {
            push_ev(out, MACHBOX_MOUSE_EV_LEFT_DOWN, nx, ny);
            st->pending_left_down = false;
            st->left_is_down = true;
        }
        push_ev(out, MACHBOX_MOUSE_EV_MOVE_ABS, nx, ny);
        return;
    }

    if (total_dist >= MB_TOUCH_TRACKPAD_SLOP_PT) {
        st->moved_past_slop = true;
    }

    float dx = x - st->last_pt_x;
    float dy = y - st->last_pt_y;
    st->last_pt_x = x;
    st->last_pt_y = y;

    if (mode == MB_TOUCH_MOUSE_TRACKPAD_DRAG) {
        if (!isfinite(dx)) dx = 0.0f;
        if (!isfinite(dy)) dy = 0.0f;
        float step = hypotf(dx, dy);
        float gain = 1.25f + fminf(1.0f, step / 24.0f) * 0.45f;
        float vpw = (vp && isfinite(vp->w) && vp->w > 0.0f) ? vp->w : 800.0f;
        float vph = (vp && isfinite(vp->h) && vp->h > 0.0f) ? vp->h : 600.0f;
        int32_t delta_x = clamp_double_to_i32(((double)dx * (double)gain * 65535.0) / (double)vpw, -65535, 65535);
        int32_t delta_y = clamp_double_to_i32(((double)dy * (double)gain * 65535.0) / (double)vph, -65535, 65535);
        st->cursor_x_norm = clamp_i32(st->cursor_x_norm + delta_x, 0, 65535);
        st->cursor_y_norm = clamp_i32(st->cursor_y_norm + delta_y, 0, 65535);
        st->last_norm_x = st->cursor_x_norm;
        st->last_norm_y = st->cursor_y_norm;
        push_ev(out, MACHBOX_MOUSE_EV_MOVE_ABS, st->cursor_x_norm, st->cursor_y_norm);
        return;
    }

    // MB_TOUCH_MOUSE_CAMERA_3D
    if (!isfinite(dx)) dx = 0.0f;
    if (!isfinite(dy)) dy = 0.0f;
    int32_t rel_x = clamp_double_to_i32((double)dx * 1.6, -32768, 32768);
    int32_t rel_y = clamp_double_to_i32((double)dy * 1.6, -32768, 32768);
    if (rel_x != 0 || rel_y != 0) {
        push_ev(out, MACHBOX_MOUSE_EV_MOVE_REL, rel_x, rel_y);
    }
}

void machbox_touch_mouse_touch_ended(MachBoxTouchMouseState *st,
                                     const MachBoxViewportRect *vp,
                                     float x,
                                     float y,
                                     uint64_t now_ms,
                                     MachBoxTouchMouseOut *out) {
    zero_out(out);
    if (!st || !st->finger_down) return;

    MachBoxTouchMouseMode mode = st->effective_mode;
    if (mode == MB_TOUCH_MOUSE_DIRECT_TAP) {
        if (st->long_press_fired) {
            st->finger_down = false;
            return;
        }
        int32_t nx = st->last_norm_x;
        int32_t ny = st->last_norm_y;
        machbox_touch_map_to_norm65535(vp, x, y, &nx, &ny, NULL, NULL);
        st->cursor_x_norm = nx;
        st->cursor_y_norm = ny;
        st->last_norm_x = nx;
        st->last_norm_y = ny;

        if (st->pending_left_down) {
            // Fast tap (< 16ms): emit LEFT_DOWN immediately and schedule LEFT_UP +8ms
            // so rapid taps NEVER drop clicks even when lifted before the 16ms hover window.
            st->pending_left_down = false;
            push_ev(out, MACHBOX_MOUSE_EV_LEFT_DOWN, nx, ny);
            st->left_is_down = true;
            st->fast_tap_pending_up = true;
            st->fast_tap_up_ms = (now_ms <= UINT64_MAX - MB_TOUCH_FAST_TAP_HOLD_MS)
                ? (now_ms + MB_TOUCH_FAST_TAP_HOLD_MS)
                : UINT64_MAX;
            st->finger_down = false;
            return;
        }

        if (st->left_is_down) {
            push_ev(out, MACHBOX_MOUSE_EV_MOVE_ABS, nx, ny);
            push_ev(out, MACHBOX_MOUSE_EV_LEFT_UP, nx, ny);
            st->left_is_down = false;
        }
        st->finger_down = false;
        return;
    }

    // If Auto mode switched to 3D Camera mid-touch while left button was held, release it cleanly.
    if (st->left_is_down || st->pending_left_down) {
        release_single_finger_if_needed(st, out);
        return;
    }

    // Trackpad / 3D Camera mode: short tap -> left click at virtual cursor position
    bool is_short_tap = !st->moved_past_slop && now_ms >= st->down_ms &&
        (now_ms - st->down_ms) <= MB_TOUCH_TRACKPAD_TAP_MS;
    st->finger_down = false;
    if (is_short_tap) {
        push_ev(out, MACHBOX_MOUSE_EV_LEFT_DOWN, st->cursor_x_norm, st->cursor_y_norm);
        st->left_is_down = true;
        st->last_norm_x = st->cursor_x_norm;
        st->last_norm_y = st->cursor_y_norm;
        st->fast_tap_pending_up = true;
        st->fast_tap_up_ms = (now_ms <= UINT64_MAX - MB_TOUCH_FAST_TAP_HOLD_MS)
            ? (now_ms + MB_TOUCH_FAST_TAP_HOLD_MS)
            : UINT64_MAX;
    }
}

void machbox_touch_mouse_two_finger_began(MachBoxTouchMouseState *st,
                                          const MachBoxViewportRect *vp,
                                          float x0,
                                          float y0,
                                          float x1,
                                          float y1,
                                          uint64_t now_ms,
                                          MachBoxTouchMouseOut *out) {
    (void)vp;
    zero_out(out);
    if (!st) return;

    release_single_finger_if_needed(st, out);

    float mx = (x0 + x1) * 0.5f;
    float my = (y0 + y1) * 0.5f;
    st->two_finger_active = true;
    st->two_finger_scrolled = false;
    st->two_finger_down_ms = now_ms;
    st->two_mid_start_x = mx;
    st->two_mid_start_y = my;
    st->two_mid_last_x = mx;
    st->two_mid_last_y = my;
    st->wheel_accum = 0.0f;
}

void machbox_touch_mouse_two_finger_moved(MachBoxTouchMouseState *st,
                                          const MachBoxViewportRect *vp,
                                          float x0,
                                          float y0,
                                          float x1,
                                          float y1,
                                          uint64_t now_ms,
                                          MachBoxTouchMouseOut *out) {
    (void)vp;
    (void)now_ms;
    zero_out(out);
    if (!st || !st->two_finger_active) return;

    float mx = (x0 + x1) * 0.5f;
    float my = (y0 + y1) * 0.5f;
    float total_dist = hypotf(mx - st->two_mid_start_x, my - st->two_mid_start_y);
    if (total_dist >= MB_TOUCH_TWO_FINGER_TAP_SLOP) {
        st->two_finger_scrolled = true;
    }

    float dy = my - st->two_mid_last_y;
    st->two_mid_last_x = mx;
    st->two_mid_last_y = my;
    if (!isfinite(dy)) return;

    // Swipe down (+dy) -> wheel up (+120); swipe up (-dy) -> wheel down (-120).
    st->wheel_accum += dy;
    if (!isfinite(st->wheel_accum)) {
        st->wheel_accum = 0.0f;
        return;
    }
    const float kStepPt = 16.0f;
    uint32_t steps = 0;
    while (st->wheel_accum >= kStepPt && steps < MB_TOUCH_MAX_OUT_EVENTS) {
        st->wheel_accum -= kStepPt;
        st->two_finger_scrolled = true;
        push_ev(out, MACHBOX_MOUSE_EV_WHEEL, 0, 120);
        steps++;
    }
    while (st->wheel_accum <= -kStepPt && steps < MB_TOUCH_MAX_OUT_EVENTS) {
        st->wheel_accum += kStepPt;
        st->two_finger_scrolled = true;
        push_ev(out, MACHBOX_MOUSE_EV_WHEEL, 0, -120);
        steps++;
    }
    if (steps == MB_TOUCH_MAX_OUT_EVENTS) {
        st->wheel_accum = 0.0f;
    }
}

void machbox_touch_mouse_two_finger_ended(MachBoxTouchMouseState *st,
                                          const MachBoxViewportRect *vp,
                                          float x0,
                                          float y0,
                                          float x1,
                                          float y1,
                                          uint64_t now_ms,
                                          MachBoxTouchMouseOut *out) {
    zero_out(out);
    if (!st || !st->two_finger_active) return;

    bool is_tap = !st->two_finger_scrolled && now_ms >= st->two_finger_down_ms &&
        (now_ms - st->two_finger_down_ms) <= MB_TOUCH_TWO_FINGER_TAP_MS;
    st->two_finger_active = false;
    st->two_finger_scrolled = false;
    st->wheel_accum = 0.0f;

    if (!is_tap) return;

    int32_t rx = st->cursor_x_norm;
    int32_t ry = st->cursor_y_norm;
    if (st->effective_mode == MB_TOUCH_MOUSE_DIRECT_TAP) {
        float mx = (x0 + x1) * 0.5f;
        float my = (y0 + y1) * 0.5f;
        machbox_touch_map_to_norm65535(vp, mx, my, &rx, &ry, NULL, NULL);
        st->cursor_x_norm = rx;
        st->cursor_y_norm = ry;
    }
    push_ev(out, MACHBOX_MOUSE_EV_RIGHT_DOWN, rx, ry);
    push_ev(out, MACHBOX_MOUSE_EV_RIGHT_UP, rx, ry);
    if (out) out->trigger_haptic_right_click = true;
}

bool machbox_hud_passthrough_should_intercept(bool hud_expanded,
                                              float point_x,
                                              float point_y,
                                              const MachBoxOverlayRect *rects,
                                              uint32_t rect_count) {
    if (hud_expanded) return true;
    if (!rects || rect_count == 0) return false;
    for (uint32_t i = 0; i < rect_count; i++) {
        const MachBoxOverlayRect *r = &rects[i];
        if (!r->visible || r->w <= 0.0f || r->h <= 0.0f) continue;
        if (point_x >= r->x && point_x <= (r->x + r->w) &&
            point_y >= r->y && point_y <= (r->y + r->h)) {
            return true;
        }
    }
    return false;
}

void machbox_three_finger_wake_init(MachBoxThreeFingerWakeState *st) {
    if (!st) return;
    memset(st, 0, sizeof(*st));
}

bool machbox_three_finger_wake_feed(MachBoxThreeFingerWakeState *st,
                                    uint32_t active_count,
                                    const float *xs,
                                    const float *ys,
                                    uint64_t now_ms) {
    if (!st) return false;
    if (active_count > 0) {
        if (st->gesture_start_ms == 0) {
            st->gesture_start_ms = now_ms;
        }
        if (active_count >= 3 && st->peak_fingers < 3 && xs && ys) {
            for (uint32_t i = 0; i < 3; i++) {
                st->anchor_x[i] = xs[i];
                st->anchor_y[i] = ys[i];
            }
        }
        if (active_count > st->peak_fingers) {
            st->peak_fingers = active_count;
        }
        if (st->peak_fingers >= 3 && active_count >= 3 && xs && ys) {
            for (uint32_t i = 0; i < 3; i++) {
                float dx = xs[i] - st->anchor_x[i];
                float dy = ys[i] - st->anchor_y[i];
                if (hypotf(dx, dy) >= 25.0f) {
                    st->moved_too_far = true;
                }
            }
        }
        return false;
    }

    // active_count == 0: gesture completed
    bool fired = (st->peak_fingers >= 3 &&
                  !st->moved_too_far &&
                  st->gesture_start_ms > 0 &&
                  now_ms >= st->gesture_start_ms &&
                  (now_ms - st->gesture_start_ms) < 350ULL);
    machbox_three_finger_wake_init(st);
    return fired;
}

const char *machbox_touch_mouse_mode_title_zh(MachBoxTouchMouseMode mode) {
    switch (mode) {
        case MB_TOUCH_MOUSE_TRACKPAD_DRAG: return "拖动光标";
        case MB_TOUCH_MOUSE_CAMERA_3D:     return "3D转视角";
        case MB_TOUCH_MOUSE_AUTO:          return "自动";
        case MB_TOUCH_MOUSE_DIRECT_TAP:
        default:                           return "点哪点哪";
    }
}

const char *machbox_touch_mouse_mode_hint_zh(MachBoxTouchMouseMode mode) {
    switch (mode) {
        case MB_TOUCH_MOUSE_TRACKPAD_DRAG:
            return "像触控板一样滑动推着鼠标走 · 轻点=左键";
        case MB_TOUCH_MOUSE_CAMERA_3D:
            return "滑动屏幕转动 3D 镜头视角";
        case MB_TOUCH_MOUSE_AUTO:
            return "平时点哪点哪，游戏锁死镜头时自动切 3D 转视角";
        case MB_TOUCH_MOUSE_DIRECT_TAP:
        default:
            return "手指点哪里就点哪里 · 长按或双指轻点=右键";
    }
}
