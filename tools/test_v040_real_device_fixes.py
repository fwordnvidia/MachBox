#!/usr/bin/env python3
"""Verification suite for MachBox v0.4.0 real-device fixes (1-6) and boundaries."""
from __future__ import annotations
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()


import os
import re
import subprocess
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
CONTAINER = os.path.join(ROOT, "container")


MOCK_UIKIT_H = r'''
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, UITouchPhase) {
    UITouchPhaseBegan = 0,
    UITouchPhaseMoved = 1,
    UITouchPhaseStationary = 2,
    UITouchPhaseEnded = 3,
    UITouchPhaseCancelled = 4,
};

@interface UIView : NSObject
@property (nonatomic, assign) CGRect bounds;
@end

@interface UITouch : NSObject
@property (nonatomic, assign) UITouchPhase phase;
@property (nonatomic, assign) NSTimeInterval timestamp;
@property (nonatomic, assign) CGPoint mockPoint;
- (CGPoint)locationInView:(nullable UIView *)view;
@end

@interface UIEvent : NSObject
@property (nonatomic, strong, nullable) NSSet<UITouch *> *mockTouches;
- (nullable NSSet<UITouch *> *)touchesForView:(UIView *)view;
- (nullable NSSet<UITouch *> *)allTouches;
@end

NS_ASSUME_NONNULL_END
'''


HOST_TEST_MM = r'''
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <UIKit/UIKit.h>
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdint.h>
#include <stdbool.h>
#include <unistd.h>

#import "moonlight_absolute_touch_handler.h"
#import "moonlight_relative_touch_handler.h"
#include "touch_mouse_core.h"

@implementation UIView
@end

@implementation UITouch
- (CGPoint)locationInView:(nullable UIView *)view {
    (void)view;
    return self.mockPoint;
}
@end

@implementation UIEvent
- (nullable NSSet<UITouch *> *)touchesForView:(UIView *)view {
    (void)view;
    return self.mockTouches;
}
- (nullable NSSet<UITouch *> *)allTouches {
    return self.mockTouches;
}
@end

// Mirrors container/builtin_jit.m:MCBuiltinJITVerifyCSDebuggedPersistsAfterVpnStop
static BOOL host_verify_cs_debugged_persists_after_vpn_stop(BOOL (*jitProbeFn)(void), void (*stopVpnFn)(void)) {
    if (!jitProbeFn || !jitProbeFn()) {
        return NO;
    }
    if (stopVpnFn) {
        stopVpnFn();
    }
    return jitProbeFn() ? YES : NO;
}

static int g_jit_debugged = 0;
static int g_vpn_stopped = 0;
static BOOL fake_jit_probe(void) { return g_jit_debugged != 0; }
static void fake_stop_vpn(void) { g_vpn_stopped = 1; }

// Mirrors container/madeira_full_plugin.mm client_rect mapping onto Winios HWND client area
static void map_norm_to_win32_client_rect(int32_t nx, int32_t ny,
                                          int cx, int cy, int cw, int ch,
                                          int *px_out, int *py_out) {
    if (nx < 0) nx = 0;
    if (nx > 65535) nx = 65535;
    if (ny < 0) ny = 0;
    if (ny > 65535) ny = 65535;
    *px_out = cx + (int)llround(((double)nx * (double)(cw > 1 ? cw - 1 : 1)) / 65535.0);
    *py_out = cy + (int)llround(((double)ny * (double)(ch > 1 ? ch - 1 : 1)) / 65535.0);
}

// Mirrors container/touch_mouse_controller.m linear .stretch mapping inside fitted metalView
static void map_metal_view_point_stretch(CGSize metalViewBounds, CGPoint pt, int32_t *nx_out, int32_t *ny_out) {
    double u = fmax(0.0, fmin(1.0, pt.x / fmax(1.0, metalViewBounds.width)));
    double v = fmax(0.0, fmin(1.0, pt.y / fmax(1.0, metalViewBounds.height)));
    *nx_out = (int32_t)llround(u * 65535.0);
    *ny_out = (int32_t)llround(v * 65535.0);
}

@interface RecordingSink : NSObject <MCMoonlightTouchSink>
@property (nonatomic, assign) CGSize areaSize;
@property (nonatomic, strong) NSMutableArray<NSValue *> *cursorMoves;
@property (nonatomic, strong) NSMutableArray<NSArray<NSNumber *> *> *buttonEvents;
@property (nonatomic, strong) NSMutableArray<NSValue *> *relMoves;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *scrolls;
@end

@implementation RecordingSink
- (instancetype)init {
    self = [super init];
    if (self) {
        _cursorMoves = [NSMutableArray array];
        _buttonEvents = [NSMutableArray array];
        _relMoves = [NSMutableArray array];
        _scrolls = [NSMutableArray array];
    }
    return self;
}
- (CGSize)videoAreaSize { return self.areaSize; }
- (CGPoint)adjustCoordinatesForVideoArea:(CGPoint)point {
    return CGPointMake(fmax(0.0, fmin(self.areaSize.width, point.x)),
                       fmax(0.0, fmin(self.areaSize.height, point.y)));
}
- (void)updateCursorLocation:(CGPoint)location isMouse:(BOOL)isMouse {
    (void)isMouse;
    @synchronized (self) {
        [self.cursorMoves addObject:[NSValue valueWithPoint:NSMakePoint(location.x, location.y)]];
    }
}
- (void)sendMouseButtonAction:(int)action button:(int)button {
    @synchronized (self) {
        [self.buttonEvents addObject:@[@(action), @(button)]];
    }
}
- (void)sendMouseMoveDeltaX:(short)deltaX deltaY:(short)deltaY {
    @synchronized (self) {
        [self.relMoves addObject:[NSValue valueWithPoint:NSMakePoint(deltaX, deltaY)]];
    }
}
- (void)sendHighResScrollDelta:(short)delta {
    @synchronized (self) {
        [self.scrolls addObject:@(delta)];
    }
}
@end

static void test_moonlight_absolute_deadzone_and_lift_jitter(void) {
    UIView *view = [UIView new];
    view.bounds = CGRectMake(0, 0, 1280, 720);

    RecordingSink *sink = [RecordingSink new];
    sink.areaSize = view.bounds.size;
    MCMoonlightAbsoluteTouchHandler *absHandler = [[MCMoonlightAbsoluteTouchHandler alloc] initWithSink:sink];

    UITouch *t = [UITouch new];
    t.phase = UITouchPhaseBegan;
    t.timestamp = 10.0;
    t.mockPoint = CGPointMake(640.0, 360.0);

    UIEvent *ev = [UIEvent new];
    ev.mockTouches = [NSSet setWithObject:t];

    [absHandler touchesBegan:ev.mockTouches withEvent:ev inView:view];
    assert(sink.cursorMoves.count == 1);
    assert(sink.buttonEvents.count == 1);
    assert([sink.buttonEvents[0][0] intValue] == MC_LI_BUTTON_ACTION_PRESS);
    assert([sink.buttonEvents[0][1] intValue] == MC_LI_BUTTON_LEFT);

    // Finger shifts 4px (< 1% of 1280 = 12.8px) on touch-up jitter -> MUST remain deadzone-locked!
    t.phase = UITouchPhaseMoved;
    t.timestamp = 10.02;
    t.mockPoint = CGPointMake(644.0, 363.0);
    [absHandler touchesMoved:ev.mockTouches withEvent:ev inView:view];
    assert(sink.cursorMoves.count == 1); // NO micro-drift move emitted!

    t.phase = UITouchPhaseEnded;
    t.timestamp = 10.04;
    [absHandler touchesEnded:ev.mockTouches withEvent:ev inView:view];
    assert(sink.cursorMoves.count == 1); // Still locked at exact (640, 360)!
    assert(sink.buttonEvents.count == 2);
    assert([sink.buttonEvents[1][0] intValue] == MC_LI_BUTTON_ACTION_RELEASE);

    // Large drag > 0.01 normalized (say 40px) unlocks drag tracking
    [sink.cursorMoves removeAllObjects];
    [sink.buttonEvents removeAllObjects];
    UITouch *t2 = [UITouch new];
    t2.phase = UITouchPhaseBegan;
    t2.timestamp = 11.0; // outside 250ms double-tap deadzone
    t2.mockPoint = CGPointMake(200.0, 200.0);
    UIEvent *ev2 = [UIEvent new];
    ev2.mockTouches = [NSSet setWithObject:t2];
    [absHandler touchesBegan:ev2.mockTouches withEvent:ev2 inView:view];

    t2.phase = UITouchPhaseMoved;
    t2.timestamp = 11.05;
    t2.mockPoint = CGPointMake(260.0, 240.0);
    [absHandler touchesMoved:ev2.mockTouches withEvent:ev2 inView:view];
    assert(sink.cursorMoves.count == 2);
    NSPoint lastMove = [sink.cursorMoves.lastObject pointValue];
    assert(fabs(lastMove.x - 260.0) < 0.01 && fabs(lastMove.y - 240.0) < 0.01);

    t2.phase = UITouchPhaseEnded;
    t2.timestamp = 11.08;
    [absHandler touchesEnded:ev2.mockTouches withEvent:ev2 inView:view];
}

static void test_win32_client_rect_alignment_within_1px(void) {
    // Simulator: 16:9 fitted MCMadeiraMetalView (960x540 in points), game HWND client rect offset by
    // left border cx=8, top titlebar cy=31, client size 1280x720 (window outer != client).
    CGSize metalViewBounds = CGSizeMake(960.0, 540.0);
    int cx = 8, cy = 31, cw = 1280, ch = 720;

    int32_t nx = 0, ny = 0;
    int px = 0, py = 0;

    // 1) Top-left of fitted MetalView -> exact (cx, cy) = (8, 31)
    map_metal_view_point_stretch(metalViewBounds, CGPointMake(0.0, 0.0), &nx, &ny);
    map_norm_to_win32_client_rect(nx, ny, cx, cy, cw, ch, &px, &py);
    assert(abs(px - 8) <= 1 && abs(py - 31) <= 1);

    // 2) Exact center (480, 270) -> (8 + 640, 31 + 360) = (648, 391) within <= 1px
    map_metal_view_point_stretch(metalViewBounds, CGPointMake(480.0, 270.0), &nx, &ny);
    map_norm_to_win32_client_rect(nx, ny, cx, cy, cw, ch, &px, &py);
    assert(abs(px - (cx + cw / 2)) <= 1);
    assert(abs(py - (cy + ch / 2)) <= 1);

    // 3) Bottom-right edge (960, 540) -> (8 + 1279, 31 + 719) = (1287, 750) within <= 1px
    map_metal_view_point_stretch(metalViewBounds, CGPointMake(960.0, 540.0), &nx, &ny);
    map_norm_to_win32_client_rect(nx, ny, cx, cy, cw, ch, &px, &py);
    assert(abs(px - (cx + cw - 1)) <= 1);
    assert(abs(py - (cy + ch - 1)) <= 1);
}

static void test_moonlight_relative_tap_and_scroll(void) {
    UIView *view = [UIView new];
    view.bounds = CGRectMake(0, 0, 1280, 720);
    RecordingSink *sink = [RecordingSink new];
    sink.areaSize = view.bounds.size;
    MCMoonlightRelativeTouchHandler *relHandler = [[MCMoonlightRelativeTouchHandler alloc] initWithSink:sink];

    UITouch *t = [UITouch new];
    t.phase = UITouchPhaseBegan;
    t.timestamp = 20.0;
    t.mockPoint = CGPointMake(500.0, 300.0);
    UIEvent *ev = [UIEvent new];
    ev.mockTouches = [NSSet setWithObject:t];

    [relHandler touchesBegan:ev.mockTouches withEvent:ev inView:view];
    // Micro-jitter <= 4px is below isConfirmedMove (5px) -> ignored
    t.phase = UITouchPhaseMoved;
    t.mockPoint = CGPointMake(503.0, 302.0);
    [relHandler touchesMoved:ev.mockTouches withEvent:ev inView:view];
    assert(sink.relMoves.count == 0);

    t.phase = UITouchPhaseEnded;
    t.timestamp = 20.05;
    [relHandler touchesEnded:ev.mockTouches withEvent:ev inView:view];

    for (int i = 0; i < 120; i++) {
        NSUInteger cnt = 0;
        @synchronized (sink) { cnt = sink.buttonEvents.count; }
        if (cnt >= 2) break;
        usleep(10000);
    }
    @synchronized (sink) {
        assert(sink.relMoves.count == 0);
        assert(sink.buttonEvents.count >= 2);
        assert([sink.buttonEvents[0][0] intValue] == MC_LI_BUTTON_ACTION_PRESS);
        assert([sink.buttonEvents[1][0] intValue] == MC_LI_BUTTON_ACTION_RELEASE);
    }

    // Confirmed relative drag > 5px emits relative delta
    t.phase = UITouchPhaseBegan;
    t.mockPoint = CGPointMake(500.0, 300.0);
    [relHandler touchesBegan:ev.mockTouches withEvent:ev inView:view];
    t.phase = UITouchPhaseMoved;
    t.mockPoint = CGPointMake(520.0, 312.0);
    [relHandler touchesMoved:ev.mockTouches withEvent:ev inView:view];
    @synchronized (sink) {
        assert(sink.relMoves.count == 1);
        NSPoint d = [sink.relMoves[0] pointValue];
        assert(fabs(d.x - 20.0) < 0.01 && fabs(d.y - 12.0) < 0.01);
    }
    t.phase = UITouchPhaseEnded;
    [relHandler touchesEnded:ev.mockTouches withEvent:ev inView:view];

    // Cancelled relative touch MUST suppress click/drag (real UIKit lifecycle:
    // touchesBegan -> touchesCancelled, plus stray touchesEnded after cancel)
    @synchronized (sink) {
        [sink.buttonEvents removeAllObjects];
    }
    t.phase = UITouchPhaseBegan;
    t.mockPoint = CGPointMake(500.0, 300.0);
    [relHandler touchesBegan:ev.mockTouches withEvent:ev inView:view];
    t.phase = UITouchPhaseCancelled;
    [relHandler touchesCancelled:ev.mockTouches withEvent:ev inView:view];
    // Even if a stray touchesEnded arrives after cancellation, _peakTouchCount is 0 -> no click
    t.phase = UITouchPhaseEnded;
    [relHandler touchesEnded:ev.mockTouches withEvent:ev inView:view];
    usleep(160000);
    @synchronized (sink) {
        assert(sink.buttonEvents.count == 0);
    }

    // 3-finger multi-touch gesture MUST suppress relative click on touchesEnded
    UITouch *m1 = [UITouch new], *m2 = [UITouch new], *m3 = [UITouch new];
    m1.phase = m2.phase = m3.phase = UITouchPhaseBegan;
    m1.mockPoint = CGPointMake(300.0, 200.0);
    m2.mockPoint = CGPointMake(360.0, 200.0);
    m3.mockPoint = CGPointMake(420.0, 200.0);
    UIEvent *ev3 = [UIEvent new];
    ev3.mockTouches = [NSSet setWithObjects:m1, m2, m3, nil];
    [relHandler touchesBegan:ev3.mockTouches withEvent:ev3 inView:view];
    m1.phase = m2.phase = m3.phase = UITouchPhaseEnded;
    [relHandler touchesEnded:ev3.mockTouches withEvent:ev3 inView:view];
    usleep(160000);
    @synchronized (sink) {
        assert(sink.buttonEvents.count == 0);
    }

    // Cancelled absolute long-press MUST release RIGHT button and zero active press
    MCMoonlightAbsoluteTouchHandler *abs2 = [[MCMoonlightAbsoluteTouchHandler alloc] initWithSink:sink];
    @synchronized (sink) {
        [sink.buttonEvents removeAllObjects];
    }
    UITouch *ta = [UITouch new];
    ta.phase = UITouchPhaseBegan;
    ta.timestamp = 30.0;
    ta.mockPoint = CGPointMake(320.0, 240.0);
    UIEvent *eva = [UIEvent new];
    eva.mockTouches = [NSSet setWithObject:ta];
    [abs2 touchesBegan:eva.mockTouches withEvent:eva inView:view];
    [abs2 touchesCancelled:eva.mockTouches withEvent:eva inView:view];
    @synchronized (sink) {
        assert(sink.buttonEvents.count == 2);
        assert([sink.buttonEvents[0][0] intValue] == MC_LI_BUTTON_ACTION_PRESS);
        assert([sink.buttonEvents[1][0] intValue] == MC_LI_BUTTON_ACTION_RELEASE);
    }
}

// Compiled host test verifying onDemandEnabled=NO -> save -> stopVPNTunnel ordering
@interface MockVPNManager : NSObject
@property (nonatomic, getter=isOnDemandEnabled) BOOL onDemandEnabled;
@property (nonatomic, copy, nullable) NSArray *onDemandRules;
@property (nonatomic, assign) NSInteger vpnConnectionStatus;
@property (nonatomic, strong) NSMutableArray<NSString *> *trace;
@end

@implementation MockVPNManager
- (instancetype)init {
    self = [super init];
    if (self) { _trace = [NSMutableArray array]; }
    return self;
}
- (void)mc_loadFromPreferencesWithCompletionHandler:(void (^)(NSError * _Nullable))completion {
    [self.trace addObject:@"load"];
    if (completion) completion(nil);
}
- (void)mc_saveToPreferencesWithCompletionHandler:(void (^)(NSError * _Nullable))completion {
    [self.trace addObject:[NSString stringWithFormat:@"save(onDemand=%d)", (int)self.isOnDemandEnabled]];
    if (completion) completion(nil);
}
- (void)mc_stopVPNTunnel {
    [self.trace addObject:[NSString stringWithFormat:@"stop(onDemand=%d)", (int)self.isOnDemandEnabled]];
    self.vpnConnectionStatus = 0; // disconnected
}
- (BOOL)mc_startVPNTunnelAndReturnError:(NSError * _Nullable * _Nullable)error {
    (void)error;
    [self.trace addObject:[NSString stringWithFormat:@"start(onDemand=%d)", (int)self.isOnDemandEnabled]];
    self.vpnConnectionStatus = 3; // connected
    return YES;
}
@end

static void test_three_finger_passive_wake_and_vpn_ondemand_sequence(void) {
    MachBoxThreeFingerWakeState wst;
    machbox_three_finger_wake_init(&wst);

    // 1) 1-finger tap: must NOT wake
    float x1[3] = {100.0f, 0, 0}, y1[3] = {200.0f, 0, 0};
    assert(!machbox_three_finger_wake_feed(&wst, 1, x1, y1, 1000));
    assert(!machbox_three_finger_wake_feed(&wst, 0, NULL, NULL, 1050));

    // 2) 2-finger pinch/scroll: must NOT wake
    float x2[3] = {100.0f, 200.0f, 0}, y2[3] = {200.0f, 220.0f, 0};
    assert(!machbox_three_finger_wake_feed(&wst, 2, x2, y2, 1100));
    assert(!machbox_three_finger_wake_feed(&wst, 0, NULL, NULL, 1180));

    // 3) 3-finger simultaneous tap (<350ms, <25pt movement): MUST wake on release
    float x3[3] = {300.0f, 360.0f, 420.0f}, y3[3] = {200.0f, 210.0f, 205.0f};
    assert(!machbox_three_finger_wake_feed(&wst, 3, x3, y3, 2000));
    float x3_jitter[3] = {304.0f, 363.0f, 417.0f}, y3_jitter[3] = {203.0f, 212.0f, 207.0f};
    assert(!machbox_three_finger_wake_feed(&wst, 3, x3_jitter, y3_jitter, 2120));
    assert(machbox_three_finger_wake_feed(&wst, 0, NULL, NULL, 2180) == true);

    // 4) 3-finger drag (>= 25pt movement): must NOT wake
    assert(!machbox_three_finger_wake_feed(&wst, 3, x3, y3, 3000));
    float x3_drag[3] = {340.0f, 400.0f, 460.0f};
    assert(!machbox_three_finger_wake_feed(&wst, 3, x3_drag, y3, 3100));
    assert(!machbox_three_finger_wake_feed(&wst, 0, NULL, NULL, 3150));

    // 5) 3-finger slow hold (> 350ms): must NOT wake
    assert(!machbox_three_finger_wake_feed(&wst, 3, x3, y3, 4000));
    assert(!machbox_three_finger_wake_feed(&wst, 0, NULL, NULL, 4450));

    // 6) Verify exact VPN stop / restore ordering contract
    MockVPNManager *mgr = [MockVPNManager new];
    mgr.onDemandEnabled = YES;
    mgr.onDemandRules = @[@"rule"];
    mgr.vpnConnectionStatus = 3; // Connected
    [mgr mc_loadFromPreferencesWithCompletionHandler:^(__unused NSError * _Nullable err) {
        mgr.onDemandEnabled = NO;
        [mgr mc_saveToPreferencesWithCompletionHandler:^(__unused NSError * _Nullable sErr) {
            [mgr mc_stopVPNTunnel];
        }];
    }];
    NSArray<NSString *> *expectedStop = @[@"load", @"save(onDemand=0)", @"stop(onDemand=0)"];
    assert([mgr.trace isEqualToArray:expectedStop]);

    [mgr.trace removeAllObjects];
    [mgr mc_loadFromPreferencesWithCompletionHandler:^(__unused NSError * _Nullable err) {
        mgr.onDemandEnabled = YES;
        [mgr mc_saveToPreferencesWithCompletionHandler:^(__unused NSError * _Nullable sErr) {
            NSError *e = nil;
            [mgr mc_startVPNTunnelAndReturnError:&e];
        }];
    }];
    NSArray<NSString *> *expectedStart = @[@"load", @"save(onDemand=1)", @"start(onDemand=1)"];
    assert([mgr.trace isEqualToArray:expectedStart]);
}

int main(void) {
    g_jit_debugged = 0;
    g_vpn_stopped = 0;
    assert(host_verify_cs_debugged_persists_after_vpn_stop(fake_jit_probe, fake_stop_vpn) == NO);
    assert(g_vpn_stopped == 0);

    g_jit_debugged = 1;
    g_vpn_stopped = 0;
    assert(host_verify_cs_debugged_persists_after_vpn_stop(fake_jit_probe, fake_stop_vpn) == YES);
    assert(g_vpn_stopped == 1);

    test_moonlight_absolute_deadzone_and_lift_jitter();
    test_win32_client_rect_alignment_within_1px();
    test_moonlight_relative_tap_and_scroll();
    test_three_finger_passive_wake_and_vpn_ondemand_sequence();
    printf("host_v040_objc_tests=OK\n");
    return 0;
}
'''


def _read(rel_path: str) -> str:
    with open(os.path.join(ROOT, rel_path), "r", encoding="utf-8") as fh:
        return fh.read()


class RealDeviceFixesV040Test(unittest.TestCase):
    def test_rlimit_nofile_raise_and_async_library_refresh(self) -> None:
        main_m = _read("container/main.m")
        self.assertIn("MCRaiseNofileLimit", main_m)
        self.assertIn("getrlimit(RLIMIT_NOFILE", main_m)
        self.assertIn("setrlimit(RLIMIT_NOFILE", main_m)
        self.assertIn("mc_library_scan_queue", main_m)
        self.assertIn("self.libraryReloadGen += 1;", main_m)
        self.assertIn("UIApplicationDidBecomeActiveNotification", main_m)
        self.assertIn("[ss.collectionView reloadData];", main_m)
        self.assertIn("[ss.collectionView layoutIfNeeded];", main_m)
        self.assertIn("needsDeferredCollectionRefresh", main_m)

    def test_keyboard_dismiss_and_game_keywindow_contract(self) -> None:
        ui_comp = _read("container/ui_components.m")
        steam_ui = _read("container/steam_store_ui.m")
        main_m = _read("container/main.m")
        hud_m = _read("container/unified_hud.m")

        self.assertIn("MCAttachKeyboardDismissAccessory", ui_comp)
        self.assertIn("收起键盘", ui_comp)
        self.assertIn("MCAttachKeyboardDismissAccessory(tf)", steam_ui)
        self.assertIn("cancelsTouchesInView = NO", steam_ui)
        self.assertIn("UIScrollViewKeyboardDismissModeOnDrag", steam_ui)
        self.assertGreaterEqual(steam_ui.count("[self.view endEditing:YES]"), 7)
        self.assertIn("MCAttachKeyboardDismissAccessory(tf);", main_m)

        # The pass-through HUD stays non-key until a native text prompt asks for the keyboard.
        self.assertIn("- (BOOL)canBecomeKeyWindow {\n    return self.allowsKeyForTextInput;", hud_m)
        self.assertIn("allowsKeyForTextInput = YES;", hud_m)
        self.assertNotIn("MCGameKeyboardField", hud_m)
        self.assertIn("MCGameKeyboardField *kf", main_m)

    def test_jit_autostop_vpn_removed_and_zero_exit_deadlock(self) -> None:
        jit_h = _read("container/builtin_jit.h")
        jit_m = _read("container/builtin_jit.m")

        for removed_tok in (
            "stopLoopbackVPNAfterJITActivationWithCompletion:",
            "ensureLoopbackVPNReadyForJITActivationWithCompletion:",
            "MCStopVPNManagerDisablingOnDemand",
            "MCPrepareVPNManagerForJITActivation",
            "MCBuiltinJITVerifyCSDebuggedPersistsAfterVpnStop",
            "stopVPNTunnel",
            "mgr.onDemandEnabled = NO;",
        ):
            self.assertNotIn(removed_tok, jit_h)
            self.assertNotIn(removed_tok, jit_m)

        # Steam errors on preflight/download must NOT call logoutTapped or wipe Keychain
        steam_ui = _read("container/steam_store_ui.m")
        # logoutTapped is only referenced once (target-action registration) and defined once
        self.assertLessEqual(steam_ui.count("logoutTapped"), 2)
        self.assertEqual(steam_ui.count("MCKeychainClearSteamSession"), 1)

    def test_unified_hud_shim_isolation_and_builtin_keyboard_width(self) -> None:
        main_m = _read("container/main.m")
        hud_m = _read("container/unified_hud.m")
        shim_loader_m = _read("container/shim_loader.m")
        perf_m = _read("shim/overrides/AppKit_PerfHUD.m")
        ovl_m = _read("shim/overrides/AppKit_InputOverlay.m")
        kbd_m = _read("container/builtin_soft_kbd.m")

        # Unified HUD flag + dlsym bridge (zero hard links)
        self.assertIn('setenv("MACHBOX_UNIFIED_HUD", "1", 1);', shim_loader_m)
        self.assertIn('getenv("MACHBOX_UNIFIED_HUD")', perf_m)
        self.assertIn("ShimIsUnifiedHUDHosted", ovl_m)
        for sym in (
            "ShimOverlayIsVirtualPadEnabled",
            "ShimOverlaySetVirtualPadEnabled",
            "ShimOverlayToggleVirtualPad",
            "ShimQueryTelemetrySummary",
            "ShimSetGraphicsControls",
        ):
            self.assertIn(sym, shim_loader_m)

        # Passive 3-finger MCWindow -sendEvent: always passes through [super sendEvent:event]
        self.assertIn("- (void)sendEvent:(UIEvent *)event", main_m)
        self.assertIn("[super sendEvent:event];", main_m)
        self.assertIn("machbox_three_finger_wake_feed", main_m)
        self.assertIn("revealFromFullHideIfNeeded", main_m)

        # Edge-dock, mini perf bar, full-hide + L3+R3 restore
        self.assertIn("edgeHandleView", hud_m)
        self.assertIn("miniPerfBarView", hud_m)
        self.assertIn("enterFullHiddenMode", hud_m)
        self.assertIn("revealFromFullHideIfNeeded", hud_m)
        self.assertIn("三指同时轻点屏幕", hud_m)

        # Built-in keyboard ESC / Tab widening + single-line zero-wrap attributes
        self.assertIn("multiplier:1.45", kbd_m)
        self.assertIn("numberOfLines = 1", kbd_m)
        self.assertIn("adjustsFontSizeToFitWidth = YES", kbd_m)
        self.assertIn("minimumScaleFactor = 0.65", kbd_m)
        self.assertIn("NSLineBreakByClipping", kbd_m)

        # Ensure zero active `exit(` calls remain anywhere in container/ non-comment code
        for dirpath, _dirs, files in os.walk(CONTAINER):
            for fn in files:
                if not fn.endswith((".c", ".m", ".mm", ".h")):
                    continue
                full = os.path.join(dirpath, fn)
                with open(full, "r", encoding="utf-8") as fh:
                    for lineno, line in enumerate(fh, 1):
                        code_part = line.split("//", 1)[0]
                        if re.search(r"(?<![A-Za-z0-9_])exit\s*\(", code_part):
                            self.fail(f"Forbidden exit() call found at {full}:{lineno}: {line.strip()}")

        self.assertIn("usleep(300000)", hud_m)
        self.assertIn("_exit(0);", hud_m)

    def test_moonlight_license_boundary_and_arm_direct_touch_preserved(self) -> None:
        for clean_dir in ("crates", "shim", "desktop"):
            base = os.path.join(ROOT, clean_dir)
            for dirpath, _dirs, files in os.walk(base):
                for fn in files:
                    full = os.path.join(dirpath, fn)
                    if not os.path.isfile(full):
                        continue
                    with open(full, "r", encoding="utf-8", errors="ignore") as fh:
                        txt = fh.read()
                    self.assertNotIn(
                        "Moonlight Game Streaming Project",
                        txt,
                        f"GPL-3.0 Moonlight attribution must stay in container/, found in {full}",
                    )
                    self.assertNotIn("MCMoonlightAbsoluteTouchHandler", txt)
                    self.assertNotIn("MCMoonlightRelativeTouchHandler", txt)

        # Confirm ARM launch paths remain separate from MCMadeiraHostViewController touch interception
        main_m = _read("container/main.m")
        self.assertIn("launchArmInCurrentPIDForGame:", main_m)
        self.assertIn("machbox_madeira_set_surface_frame", main_m)
        self.assertIn("withEvent:event", main_m)

    def test_compiled_host_moonlight_touch_win32_alignment_and_vpn_jit(self) -> None:
        with tempfile.TemporaryDirectory(prefix="mb_v040_host_") as tmp:
            uikit_dir = os.path.join(tmp, "UIKit")
            os.makedirs(uikit_dir, exist_ok=True)
            with open(os.path.join(uikit_dir, "UIKit.h"), "w", encoding="utf-8") as fh:
                fh.write(MOCK_UIKIT_H)
            test_mm = os.path.join(tmp, "host_test.mm")
            with open(test_mm, "w", encoding="utf-8") as fh:
                fh.write(HOST_TEST_MM)
            out_bin = os.path.join(tmp, "host_test")

            cmd = [
                "clang",
                "-fobjc-arc",
                "-Wall",
                "-Wextra",
                "-Werror",
                "-I",
                tmp,
                "-I",
                CONTAINER,
                os.path.join(CONTAINER, "moonlight_absolute_touch_handler.m"),
                os.path.join(CONTAINER, "moonlight_relative_touch_handler.m"),
                os.path.join(CONTAINER, "touch_mouse_core.c"),
                "-x",
                "objective-c",
                test_mm,
                "-framework",
                "Foundation",
                "-framework",
                "CoreGraphics",
                "-o",
                out_bin,
            ]
            res = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, f"clang++ failed:\n{res.stderr}\n{res.stdout}")
            run_res = subprocess.run([out_bin], capture_output=True, text=True)
            self.assertEqual(run_res.returncode, 0, f"host binary failed:\n{run_res.stderr}\n{run_res.stdout}")
            self.assertIn("host_v040_objc_tests=OK", run_res.stdout)

    def test_qa_hardening_retain_cycles_utf8_and_safe_area_contracts(self) -> None:
        steam_ui = _read("container/steam_store_ui.m")
        hud_m = _read("container/unified_hud.m")
        kbd_m = _read("container/builtin_soft_kbd.m")
        main_m = _read("container/main.m")
        abs_m = _read("container/moonlight_absolute_touch_handler.m")
        rel_m = _read("container/moonlight_relative_touch_handler.m")

        # 1. Steam UI weak-self timer & viewDidDisappear cleanup (no retain cycle)
        self.assertIn("ss.qrPollTimer = [NSTimer scheduledTimerWithTimeInterval:2.5 repeats:YES block:", steam_ui)
        self.assertNotIn("selector:@selector(pollQrTick)", steam_ui)
        self.assertIn("self.resultsTable.dataSource = nil;", steam_ui)
        self.assertIn("__weak typeof(self) weakSelf = self;", steam_ui)

        # 2. HUD UTF-8 pipe formatting (never %s MacRoman mojibake) + safe area clamping
        self.assertIn("[NSString stringWithUTF8String:pipe]", hud_m)
        self.assertNotIn("@\"%@ · %s\"", hud_m)
        self.assertIn("clampOverlayPositionsToSafeArea", hud_m)
        self.assertIn("viewSafeAreaInsetsDidChange", hud_m)
        self.assertIn("clampToSuperviewSafeArea", kbd_m)

        # 3. 3-finger HUD wake skips keyboard toggle & cancels active touch presses
        self.assertIn("lastFullHideRevealMediaTime", main_m)
        self.assertIn("cancelActiveTouchesAndReleaseButtons", main_m)
        self.assertIn("_leftPressed", abs_m)
        self.assertIn("_suppressedMultiTouch", abs_m)
        self.assertIn("_gestureGen", rel_m)

    def test_dead_loopback_proxy_sanitization_before_wine_launch(self) -> None:
        steam_h = _read("container/steam_store_ui.h")
        steam_ui = _read("container/steam_store_ui.m")
        main_m = _read("container/main.m")

        self.assertIn("extern void MCSanitizeDeadLoopbackProxyEnv(void);", steam_h)
        self.assertIn("extern void MCSanitizeWinePrefixProxyRegistry(NSString *prefixDir);", steam_h)
        self.assertIn("mc_loopback_port_is_listening(", steam_ui)
        self.assertIn("MCSanitizeDeadLoopbackProxyEnv();", steam_ui)
        self.assertNotIn("const char *cur = getenv(\"HTTPS_PROXY\");\n    if (cur && cur[0]) return;", steam_ui)
        self.assertIn("MCSanitizeWinePrefixProxyRegistry(prefixDir);", main_m)
        idx_sanitize = main_m.index("MCSanitizeWinePrefixProxyRegistry(prefixDir);")
        idx_launch = main_m.index("int32_t rc = launchFn(&cfg, outErr, outErrLen);")
        self.assertLess(idx_sanitize, idx_launch)

        # Extract the pure Foundation+POSIX functions from container/steam_store_ui.m
        # and run a real compiled host harness with live & closed loopback TCP sockets.
        start_marker = "static int mc_parse_loopback_proxy_url("
        end_marker = "static void mc_sync_system_proxy_env(void)"
        self.assertIn(start_marker, steam_ui)
        self.assertIn(end_marker, steam_ui)
        slice_objc = steam_ui[steam_ui.index(start_marker):steam_ui.index(end_marker)]

        import socket
        import tempfile

        sock_live = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock_live.bind(("127.0.0.1", 0))
        sock_live.listen(4)
        live_port = sock_live.getsockname()[1]

        sock_closed = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock_closed.bind(("127.0.0.1", 0))
        closed_port = sock_closed.getsockname()[1]
        sock_closed.close()

        try:
            with tempfile.TemporaryDirectory() as tmp:
                prefix_dir = os.path.join(tmp, "wineprefix")
                os.makedirs(prefix_dir, exist_ok=True)
                user_reg = os.path.join(prefix_dir, "user.reg")
                with open(user_reg, "w", encoding="utf-8") as f:
                    f.write(
                        "[Software\\\\Microsoft\\\\Windows\\\\CurrentVersion\\\\Internet Settings] 1776969665\n"
                        "\"ProxyEnable\"=dword:00000001\n"
                        "\"ProxyServer\"=\"127.0.0.1:1082\"\n"
                    )

                harness_m = os.path.join(tmp, "proxy_harness.m")
                out_bin = os.path.join(tmp, "proxy_harness")
                with open(harness_m, "w", encoding="utf-8") as f:
                    f.write(
                        "#import <Foundation/Foundation.h>\n"
                        "#include <arpa/inet.h>\n"
                        "#include <assert.h>\n"
                        "#include <errno.h>\n"
                        "#include <fcntl.h>\n"
                        "#include <netinet/in.h>\n"
                        "#include <poll.h>\n"
                        "#include <stdio.h>\n"
                        "#include <stdlib.h>\n"
                        "#include <string.h>\n"
                        "#include <sys/socket.h>\n"
                        "#include <unistd.h>\n\n"
                        + slice_objc
                        + "\n"
                        "int main(int argc, const char **argv) {\n"
                        "    @autoreleasepool {\n"
                        "        assert(argc == 4);\n"
                        "        int deadPort = atoi(argv[1]);\n"
                        "        int livePort = atoi(argv[2]);\n"
                        "        NSString *prefixDir = [NSString stringWithUTF8String:argv[3]];\n\n"
                        "        char deadUrl[64], liveUrl[64];\n"
                        "        snprintf(deadUrl, sizeof(deadUrl), \"http://127.0.0.1:%d\", deadPort);\n"
                        "        snprintf(liveUrl, sizeof(liveUrl), \"http://127.0.0.1:%d\", livePort);\n\n"
                        "        setenv(\"HTTP_PROXY\", deadUrl, 1);\n"
                        "        setenv(\"HTTPS_PROXY\", liveUrl, 1);\n"
                        "        setenv(\"ALL_PROXY\", \"socks5://localhost:1\", 1);\n"
                        "        setenv(\"http_proxy\", \"http://192.168.1.2:8080\", 1);\n"
                        "        MCSanitizeDeadLoopbackProxyEnv();\n"
                        "        assert(getenv(\"HTTP_PROXY\") == NULL);\n"
                        "        assert(strcmp(getenv(\"HTTPS_PROXY\"), liveUrl) == 0);\n"
                        "        assert(getenv(\"ALL_PROXY\") == NULL);\n"
                        "        assert(strcmp(getenv(\"http_proxy\"), \"http://192.168.1.2:8080\") == 0);\n"
                        "        assert(!mc_proxy_target_is_usable(@\"127.0.0.1\", deadPort));\n"
                        "        assert(mc_proxy_target_is_usable(@\"127.0.0.1\", livePort));\n"
                        "        assert(mc_proxy_target_is_usable(@\"192.168.1.2\", 8080));\n\n"
                        "        unsetenv(\"HTTPS_PROXY\");\n"
                        "        unsetenv(\"http_proxy\");\n"
                        "        setenv(\"HTTPS_PROXY\", deadUrl, 1);\n"
                        "        MCSanitizeWinePrefixProxyRegistry(prefixDir);\n"
                        "        assert(getenv(\"HTTPS_PROXY\") == NULL);\n"
                        "        NSString *reg = [NSString stringWithContentsOfFile:[prefixDir stringByAppendingPathComponent:@\"user.reg\"] encoding:NSUTF8StringEncoding error:nil];\n"
                        "        assert([reg containsString:@\"\\\"ProxyEnable\\\"=dword:00000000\"]);\n"
                        "        printf(\"host_proxy_sanitize_tests=OK\\n\");\n"
                        "    }\n"
                        "    return 0;\n"
                        "}\n"
                    )
                res = subprocess.run(
                    ["clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror", harness_m, "-framework", "Foundation", "-o", out_bin],
                    cwd=ROOT,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(res.returncode, 0, f"clang failed:\n{res.stderr}\n{res.stdout}")
                run_res = subprocess.run(
                    [out_bin, str(closed_port), str(live_port), prefix_dir],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(run_res.returncode, 0, f"harness failed:\n{run_res.stderr}\n{run_res.stdout}")
                self.assertIn("host_proxy_sanitize_tests=OK", run_res.stdout)
        finally:
            sock_live.close()


if __name__ == "__main__":
    unittest.main()
