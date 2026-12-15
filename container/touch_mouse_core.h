// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#ifndef MACHBOX_TOUCH_MOUSE_CORE_H
#define MACHBOX_TOUCH_MOUSE_CORE_H

#include <stdbool.h>
#include <stdint.h>
#include "include/runtime_control.h"
#include "include/madeira_bridge.h"

#ifdef __cplusplus
extern "C" {
#endif

#define MB_TOUCH_HOVER_DELAY_MS       16ULL
#define MB_TOUCH_FAST_TAP_HOLD_MS     8ULL
#define MB_TOUCH_LONG_PRESS_MS        380ULL
#define MB_TOUCH_LONG_PRESS_SLOP_PT   10.0f
#define MB_TOUCH_TWO_FINGER_TAP_MS    250ULL
#define MB_TOUCH_TWO_FINGER_TAP_SLOP  14.0f
#define MB_TOUCH_TRACKPAD_TAP_MS      240ULL
#define MB_TOUCH_TRACKPAD_SLOP_PT     10.0f
#define MB_TOUCH_MAX_OUT_EVENTS       16

typedef struct {
    float x;
    float y;
    float w;
    float h;
    float game_w;
    float game_h;
} MachBoxViewportRect;

typedef struct {
    uint32_t kind;   /* MACHBOX_MOUSE_EV_* */
    int32_t x;       /* [0, 65535] normalized X, or dx for MOVE_REL */
    int32_t y;       /* [0, 65535] normalized Y, dy for MOVE_REL, delta for WHEEL */
    uint32_t flags;
} MachBoxTouchMouseEvent;

typedef struct {
    uint32_t count;
    MachBoxTouchMouseEvent events[MB_TOUCH_MAX_OUT_EVENTS];
    bool trigger_haptic_right_click;
} MachBoxTouchMouseOut;

typedef struct {
    MachBoxTouchMouseMode configured_mode;
    MachBoxTouchMouseMode effective_mode;
    bool cursor_visible;
    bool cursor_clipped_or_recentered;

    int32_t cursor_x_norm;
    int32_t cursor_y_norm;

    bool finger_down;
    bool pending_left_down;
    bool left_is_down;
    bool fast_tap_pending_up;
    bool long_press_fired;
    bool moved_past_slop;

    uint64_t down_ms;
    uint64_t fast_tap_up_ms;
    float down_pt_x;
    float down_pt_y;
    float last_pt_x;
    float last_pt_y;
    int32_t down_norm_x;
    int32_t down_norm_y;
    int32_t last_norm_x;
    int32_t last_norm_y;

    bool two_finger_active;
    bool two_finger_scrolled;
    uint64_t two_finger_down_ms;
    float two_mid_start_x;
    float two_mid_start_y;
    float two_mid_last_x;
    float two_mid_last_y;
    float wheel_accum;
} MachBoxTouchMouseState;

/// Computes aspect-fit game rectangle inside `win_w x win_h` (removes letterbox/pillarbox bars).
void machbox_touch_compute_aspect_fit_rect(float win_w,
                                           float win_h,
                                           float game_w,
                                           float game_h,
                                           MachBoxViewportRect *out_rect);

/// Builds a viewport rect directly in the coordinate space of the actual Metal render view
/// using optional `CAMetalLayer.contentsRect` `(cx, cy, cw, ch)`, avoiding double-letterboxing.
void machbox_touch_viewport_for_render_view(float render_w,
                                            float render_h,
                                            float contents_x,
                                            float contents_y,
                                            float contents_w,
                                            float contents_h,
                                            float game_w,
                                            float game_h,
                                            MachBoxViewportRect *out_rect);

/// Maps a point in container view coordinates onto `[0, 65535]` Win32 normalized coordinates
/// and optional game pixel coordinates `[0, game_w - 1] x [0, game_h - 1]`, clamping black-bar touches.
void machbox_touch_map_to_norm65535(const MachBoxViewportRect *vp,
                                    float touch_x,
                                    float touch_y,
                                    int32_t *out_x65535,
                                    int32_t *out_y65535,
                                    int32_t *out_px_x,
                                    int32_t *out_px_y);

/// Inverse-maps normalized `[0, 65535]` coordinates back into render-view coordinates.
void machbox_touch_norm65535_to_view_point(const MachBoxViewportRect *vp,
                                           int32_t x65535,
                                           int32_t y65535,
                                           float *out_x,
                                           float *out_y);

void machbox_touch_mouse_init(MachBoxTouchMouseState *st, MachBoxTouchMouseMode mode);
void machbox_touch_mouse_set_mode(MachBoxTouchMouseState *st, MachBoxTouchMouseMode mode);

/// Updates live cursor visibility and 3D lock/recenter state.
/// In `MB_TOUCH_MOUSE_AUTO`, `cursor_visible == false` alone NEVER forces 3D camera mode;
/// only `cursor_clipped_or_recentered == true` engages `MB_TOUCH_MOUSE_CAMERA_3D`.
MachBoxTouchMouseMode machbox_touch_mouse_update_cursor_state(MachBoxTouchMouseState *st,
                                                              bool cursor_visible,
                                                              bool cursor_clipped_or_recentered);

MachBoxTouchMouseMode machbox_touch_mouse_effective_mode(const MachBoxTouchMouseState *st);

void machbox_touch_mouse_touch_began(MachBoxTouchMouseState *st,
                                     const MachBoxViewportRect *vp,
                                     float x,
                                     float y,
                                     uint64_t now_ms,
                                     MachBoxTouchMouseOut *out);

void machbox_touch_mouse_touch_moved(MachBoxTouchMouseState *st,
                                     const MachBoxViewportRect *vp,
                                     float x,
                                     float y,
                                     uint64_t now_ms,
                                     MachBoxTouchMouseOut *out);

void machbox_touch_mouse_touch_ended(MachBoxTouchMouseState *st,
                                     const MachBoxViewportRect *vp,
                                     float x,
                                     float y,
                                     uint64_t now_ms,
                                     MachBoxTouchMouseOut *out);

void machbox_touch_mouse_two_finger_began(MachBoxTouchMouseState *st,
                                          const MachBoxViewportRect *vp,
                                          float x0,
                                          float y0,
                                          float x1,
                                          float y1,
                                          uint64_t now_ms,
                                          MachBoxTouchMouseOut *out);

void machbox_touch_mouse_two_finger_moved(MachBoxTouchMouseState *st,
                                          const MachBoxViewportRect *vp,
                                          float x0,
                                          float y0,
                                          float x1,
                                          float y1,
                                          uint64_t now_ms,
                                          MachBoxTouchMouseOut *out);

void machbox_touch_mouse_two_finger_ended(MachBoxTouchMouseState *st,
                                          const MachBoxViewportRect *vp,
                                          float x0,
                                          float y0,
                                          float x1,
                                          float y1,
                                          uint64_t now_ms,
                                          MachBoxTouchMouseOut *out);

void machbox_touch_mouse_tick(MachBoxTouchMouseState *st,
                              uint64_t now_ms,
                              MachBoxTouchMouseOut *out);

void machbox_touch_mouse_cancel_active(MachBoxTouchMouseState *st,
                                       MachBoxTouchMouseOut *out);

typedef struct {
    float x;
    float y;
    float w;
    float h;
    bool visible;
} MachBoxOverlayRect;

bool machbox_hud_passthrough_should_intercept(bool hud_expanded,
                                              float point_x,
                                              float point_y,
                                              const MachBoxOverlayRect *rects,
                                              uint32_t rect_count);

typedef struct {
    uint32_t peak_fingers;
    uint64_t gesture_start_ms;
    bool moved_too_far;
    float anchor_x[3];
    float anchor_y[3];
} MachBoxThreeFingerWakeState;

void machbox_three_finger_wake_init(MachBoxThreeFingerWakeState *st);

/// Passive 3-finger tap recognizer for MCWindow -sendEvent: (returns true on <350ms, <25pt release).
bool machbox_three_finger_wake_feed(MachBoxThreeFingerWakeState *st,
                                    uint32_t active_count,
                                    const float *xs,
                                    const float *ys,
                                    uint64_t now_ms);

const char *machbox_touch_mouse_mode_title_zh(MachBoxTouchMouseMode mode);
const char *machbox_touch_mouse_mode_hint_zh(MachBoxTouchMouseMode mode);

#ifdef __cplusplus
}
#endif

#endif /* MACHBOX_TOUCH_MOUSE_CORE_H */
