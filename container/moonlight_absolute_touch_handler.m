// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
//
//  moonlight_absolute_touch_handler.m
//  Ported from moonlight-stream/moonlight-ios (Limelight/Input/AbsoluteTouchHandler.m)
//
//  Created by Cameron Gutman on 11/1/20.
//  Copyright © 2020 Moonlight Game Streaming Project. All rights reserved.
//

#import "moonlight_absolute_touch_handler.h"
#include <math.h>

// How long the fingers must be stationary to start a right click
#define LONG_PRESS_ACTIVATION_DELAY 0.650f

// How far the finger can move before it cancels a right click / unlocks touch-down deadzone
#define LONG_PRESS_ACTIVATION_DELTA 0.01f

// How long the double tap deadzone stays in effect between touch up and touch down
#define DOUBLE_TAP_DEAD_ZONE_DELAY 0.250f

// How far the finger can move before it can override the double tap deadzone
#define DOUBLE_TAP_DEAD_ZONE_DELTA 0.025f

@implementation MCMoonlightAbsoluteTouchHandler {
    __weak id<MCMoonlightTouchSink> _sink;
    NSTimer *_longPressTimer;
    __weak UITouch *_lastTouchDown;
    CGPoint _lastTouchDownLocation;
    BOOL _deadzoneBroken;
    BOOL _rightPressedByLongPress;
    NSTimeInterval _lastTouchUpTimestamp;
    CGPoint _lastTouchUpLocation;

    BOOL _twoFingerMode;
    BOOL _twoFingerMoved;
    CGPoint _lastTwoFingerAvg;
}

- (instancetype)initWithSink:(id<MCMoonlightTouchSink>)sink {
    self = [super init];
    if (self) {
        _sink = sink;
    }
    return self;
}

- (void)dealloc {
    [_longPressTimer invalidate];
    _longPressTimer = nil;
}

- (void)reset {
    [_longPressTimer invalidate];
    _longPressTimer = nil;
    _deadzoneBroken = NO;
    _rightPressedByLongPress = NO;
    _twoFingerMode = NO;
    _twoFingerMoved = NO;
    _lastTouchDown = nil;
}

- (void)onLongPressStart:(__unused NSTimer *)timer {
    _longPressTimer = nil;
    if (_twoFingerMode || _deadzoneBroken) return;
    id<MCMoonlightTouchSink> sink = _sink;
    // Raise the left click and start a right click
    [sink sendMouseButtonAction:MC_LI_BUTTON_ACTION_RELEASE button:MC_LI_BUTTON_LEFT];
    [sink sendMouseButtonAction:MC_LI_BUTTON_ACTION_PRESS button:MC_LI_BUTTON_RIGHT];
    _rightPressedByLongPress = YES;
}

- (NSArray<UITouch *> *)activeTouchesFromEvent:(nullable UIEvent *)event inView:(UIView *)view fallback:(NSSet<UITouch *> *)touches {
    NSSet<UITouch *> *pool = event ? [event touchesForView:view] : nil;
    if (!pool.count && event) {
        pool = [event allTouches];
    }
    if (!pool.count) {
        pool = touches;
    }
    NSMutableArray<UITouch *> *out = [NSMutableArray arrayWithCapacity:pool.count];
    for (UITouch *t in pool) {
        if (t.phase != UITouchPhaseEnded && t.phase != UITouchPhaseCancelled) {
            [out addObject:t];
        }
    }
    return out;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(nullable UIEvent *)event inView:(UIView *)view {
    id<MCMoonlightTouchSink> sink = _sink;
    if (!sink || !view) return;

    NSArray<UITouch *> *active = [self activeTouchesFromEvent:event inView:view fallback:touches];
    if (active.count == 2) {
        [_longPressTimer invalidate];
        _longPressTimer = nil;
        if (_lastTouchDown) {
            [sink sendMouseButtonAction:MC_LI_BUTTON_ACTION_RELEASE button:MC_LI_BUTTON_LEFT];
            _lastTouchDown = nil;
        }
        if (_rightPressedByLongPress) {
            [sink sendMouseButtonAction:MC_LI_BUTTON_ACTION_RELEASE button:MC_LI_BUTTON_RIGHT];
            _rightPressedByLongPress = NO;
        }
        CGPoint p0 = [active[0] locationInView:view];
        CGPoint p1 = [active[1] locationInView:view];
        _lastTwoFingerAvg = CGPointMake((p0.x + p1.x) * 0.5, (p0.y + p1.y) * 0.5);
        _twoFingerMode = YES;
        _twoFingerMoved = NO;
        return;
    }
    if (active.count > 2 || _twoFingerMode) {
        return;
    }

    UITouch *touch = active.firstObject ?: touches.anyObject;
    if (!touch) return;
    CGPoint touchLocation = [touch locationInView:view];
    CGSize sz = [sink videoAreaSize];
    CGFloat w = MAX(1.0, sz.width);
    CGFloat h = MAX(1.0, sz.height);

    // Don't reposition for finger down events within the double-tap deadzone.
    if ((touch.timestamp - _lastTouchUpTimestamp) > DOUBLE_TAP_DEAD_ZONE_DELAY ||
        hypot((touchLocation.x - _lastTouchUpLocation.x) / w,
              (touchLocation.y - _lastTouchUpLocation.y) / h) > DOUBLE_TAP_DEAD_ZONE_DELTA) {
        [sink updateCursorLocation:touchLocation isMouse:NO];
    }

    // Press the left button down
    [sink sendMouseButtonAction:MC_LI_BUTTON_ACTION_PRESS button:MC_LI_BUTTON_LEFT];

    // Start the long press timer
    [_longPressTimer invalidate];
    _longPressTimer = [NSTimer scheduledTimerWithTimeInterval:LONG_PRESS_ACTIVATION_DELAY
                                                       target:self
                                                     selector:@selector(onLongPressStart:)
                                                     userInfo:nil
                                                      repeats:NO];

    _lastTouchDown = touch;
    _lastTouchDownLocation = touchLocation;
    _deadzoneBroken = NO;
    _rightPressedByLongPress = NO;
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(nullable UIEvent *)event inView:(UIView *)view {
    id<MCMoonlightTouchSink> sink = _sink;
    if (!sink || !view) return;

    NSArray<UITouch *> *active = [self activeTouchesFromEvent:event inView:view fallback:touches];
    if (_twoFingerMode && active.count >= 2) {
        CGPoint p0 = [active[0] locationInView:view];
        CGPoint p1 = [active[1] locationInView:view];
        CGPoint avg = CGPointMake((p0.x + p1.x) * 0.5, (p0.y + p1.y) * 0.5);
        CGFloat dy = avg.y - _lastTwoFingerAvg.y;
        if (fabs(dy) >= 2.0) {
            _twoFingerMoved = YES;
        }
        if (dy != 0.0) {
            [sink sendHighResScrollDelta:(short)llround(dy * 10.0)];
        }
        _lastTwoFingerAvg = avg;
        return;
    }

    if (active.count > 1 || _twoFingerMode) {
        return;
    }

    UITouch *touch = _lastTouchDown ?: (active.firstObject ?: touches.anyObject);
    if (!touch) return;
    CGPoint touchLocation = [touch locationInView:view];
    CGSize sz = [sink videoAreaSize];
    CGFloat w = MAX(1.0, sz.width);
    CGFloat h = MAX(1.0, sz.height);

    if (!_deadzoneBroken &&
        hypot((touchLocation.x - _lastTouchDownLocation.x) / w,
              (touchLocation.y - _lastTouchDownLocation.y) / h) > LONG_PRESS_ACTIVATION_DELTA) {
        // Moved too far since touch down: cancel long-press timer and unlock drag movement.
        _deadzoneBroken = YES;
        [_longPressTimer invalidate];
        _longPressTimer = nil;
    }

    // Lock cursor inside initial press deadzone so finger-lift micro-jitter never pulls the click off target.
    if (_deadzoneBroken) {
        [sink updateCursorLocation:touchLocation isMouse:NO];
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(nullable UIEvent *)event inView:(UIView *)view {
    id<MCMoonlightTouchSink> sink = _sink;
    if (!sink || !view) return;

    NSSet<UITouch *> *pool = event ? [event touchesForView:view] : nil;
    if (!pool.count && event) {
        pool = [event allTouches];
    }
    NSArray<UITouch *> *remaining = [self activeTouchesFromEvent:event inView:view fallback:[NSSet set]];
    // activeTouchesFromEvent excludesEnded touches; if called cleanly, also double-check against `touches` set
    NSMutableArray<UITouch *> *trulyRemaining = [NSMutableArray array];
    for (UITouch *t in remaining) {
        if (![touches containsObject:t]) {
            [trulyRemaining addObject:t];
        }
    }

    if (_twoFingerMode) {
        if (trulyRemaining.count == 0) {
            BOOL wasTap = !_twoFingerMoved;
            _twoFingerMode = NO;
            _twoFingerMoved = NO;
            if (wasTap) {
                [sink updateCursorLocation:_lastTwoFingerAvg isMouse:NO];
                [sink sendMouseButtonAction:MC_LI_BUTTON_ACTION_PRESS button:MC_LI_BUTTON_RIGHT];
                [sink sendMouseButtonAction:MC_LI_BUTTON_ACTION_RELEASE button:MC_LI_BUTTON_RIGHT];
            }
        }
        return;
    }

    if (trulyRemaining.count == 0 || (pool.count > 0 && pool.count == touches.count)) {
        [_longPressTimer invalidate];
        _longPressTimer = nil;

        if (_deadzoneBroken) {
            UITouch *t = _lastTouchDown ?: touches.anyObject;
            if (t) {
                [sink updateCursorLocation:[t locationInView:view] isMouse:NO];
            }
        }

        // Left button up on finger up
        [sink sendMouseButtonAction:MC_LI_BUTTON_ACTION_RELEASE button:MC_LI_BUTTON_LEFT];

        // Raise right button too in case we triggered a long press gesture
        if (_rightPressedByLongPress) {
            [sink sendMouseButtonAction:MC_LI_BUTTON_ACTION_RELEASE button:MC_LI_BUTTON_RIGHT];
            _rightPressedByLongPress = NO;
        }

        UITouch *upTouch = touches.anyObject;
        if (upTouch) {
            _lastTouchUpTimestamp = upTouch.timestamp;
            _lastTouchUpLocation = _deadzoneBroken ? [upTouch locationInView:view] : _lastTouchDownLocation;
        }
        _lastTouchDown = nil;
        _deadzoneBroken = NO;
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(nullable UIEvent *)event inView:(UIView *)view {
    _twoFingerMoved = YES; // Suppress right-click tap on cancelled 2-finger touch
    [self touchesEnded:touches withEvent:event inView:view];
    [self reset];
}

@end
