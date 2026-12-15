// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
//
//  moonlight_relative_touch_handler.m
//  Ported from moonlight-stream/moonlight-ios (Limelight/Input/RelativeTouchHandler.m)
//
//  Created by Cameron Gutman on 11/1/20.
//  Copyright © 2020 Moonlight Game Streaming Project. All rights reserved.
//

#import "moonlight_relative_touch_handler.h"
#include <math.h>
#include <unistd.h>

static const CGFloat REFERENCE_WIDTH = 1280.0;
static const CGFloat REFERENCE_HEIGHT = 720.0;

@implementation MCMoonlightRelativeTouchHandler {
    __weak id<MCMoonlightTouchSink> _sink;
    CGPoint _touchLocation;
    CGPoint _originalLocation;
    BOOL _touchMoved;
    BOOL _isDragging;
    NSTimer *_dragTimer;
    NSUInteger _peakTouchCount;
}

- (instancetype)initWithSink:(id<MCMoonlightTouchSink>)sink {
    self = [super init];
    if (self) {
        _sink = sink;
    }
    return self;
}

- (void)dealloc {
    [_dragTimer invalidate];
    _dragTimer = nil;
}

- (void)reset {
    [_dragTimer invalidate];
    _dragTimer = nil;
    if (_isDragging) {
        _isDragging = NO;
        [_sink sendMouseButtonAction:MC_LI_BUTTON_ACTION_RELEASE button:MC_LI_BUTTON_LEFT];
    }
    _touchMoved = NO;
    _peakTouchCount = 0;
}

- (BOOL)isConfirmedMove:(CGPoint)currentPoint from:(CGPoint)originalPoint {
    // Movements of greater than 5 pixels are considered confirmed
    return hypot(originalPoint.x - currentPoint.x, originalPoint.y - currentPoint.y) >= 5.0;
}

- (void)onDragStart:(__unused NSTimer *)timer {
    _dragTimer = nil;
    if (!_touchMoved && !_isDragging) {
        _isDragging = YES;
        [_sink sendMouseButtonAction:MC_LI_BUTTON_ACTION_PRESS button:MC_LI_BUTTON_LEFT];
    }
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
    if (!view) return;
    NSArray<UITouch *> *active = [self activeTouchesFromEvent:event inView:view fallback:touches];
    _touchMoved = NO;
    if (active.count > _peakTouchCount) {
        _peakTouchCount = active.count;
    }
    if (active.count == 1) {
        UITouch *touch = active.firstObject;
        _originalLocation = _touchLocation = [touch locationInView:view];
        if (!_isDragging) {
            [_dragTimer invalidate];
            _dragTimer = [NSTimer scheduledTimerWithTimeInterval:0.650
                                                          target:self
                                                        selector:@selector(onDragStart:)
                                                        userInfo:nil
                                                         repeats:NO];
        }
    } else if (active.count >= 2) {
        [_dragTimer invalidate];
        _dragTimer = nil;
        CGPoint firstLocation = [active[0] locationInView:view];
        CGPoint secondLocation = [active[1] locationInView:view];
        _originalLocation = _touchLocation = CGPointMake((firstLocation.x + secondLocation.x) * 0.5,
                                                         (firstLocation.y + secondLocation.y) * 0.5);
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(nullable UIEvent *)event inView:(UIView *)view {
    id<MCMoonlightTouchSink> sink = _sink;
    if (!sink || !view) return;

    NSArray<UITouch *> *active = [self activeTouchesFromEvent:event inView:view fallback:touches];
    CGSize sz = [sink videoAreaSize];
    CGFloat w = MAX(1.0, sz.width);
    CGFloat h = MAX(1.0, sz.height);

    if (active.count == 1) {
        UITouch *touch = active.firstObject;
        CGPoint currentLocation = [touch locationInView:view];
        if (_touchLocation.x != currentLocation.x || _touchLocation.y != currentLocation.y) {
            if (!_touchMoved && ![self isConfirmedMove:currentLocation from:_originalLocation]) {
                return;
            }
            int deltaX = (int)llround((currentLocation.x - _touchLocation.x) * (REFERENCE_WIDTH / w));
            int deltaY = (int)llround((currentLocation.y - _touchLocation.y) * (REFERENCE_HEIGHT / h));
            if (deltaX != 0 || deltaY != 0) {
                [sink sendMouseMoveDeltaX:(short)deltaX deltaY:(short)deltaY];
                _touchLocation = currentLocation;
                if ([self isConfirmedMove:_touchLocation from:_originalLocation]) {
                    _touchMoved = YES;
                    [_dragTimer invalidate];
                    _dragTimer = nil;
                }
            }
        }
    } else if (active.count >= 2) {
        CGPoint firstLocation = [active[0] locationInView:view];
        CGPoint secondLocation = [active[1] locationInView:view];
        CGPoint avgLocation = CGPointMake((firstLocation.x + secondLocation.x) * 0.5,
                                          (firstLocation.y + secondLocation.y) * 0.5);
        if (_touchLocation.y != avgLocation.y) {
            [sink sendHighResScrollDelta:(short)llround((avgLocation.y - _touchLocation.y) * 10.0)];
        }
        if ([self isConfirmedMove:firstLocation from:_originalLocation]) {
            _touchMoved = YES;
        }
        _touchLocation = avgLocation;
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(nullable UIEvent *)event inView:(UIView *)view {
    id<MCMoonlightTouchSink> sink = _sink;
    if (!sink || !view) return;

    [_dragTimer invalidate];
    _dragTimer = nil;

    NSArray<UITouch *> *remaining = [self activeTouchesFromEvent:event inView:view fallback:[NSSet set]];
    NSMutableArray<UITouch *> *trulyRemaining = [NSMutableArray array];
    for (UITouch *t in remaining) {
        if (![touches containsObject:t]) {
            [trulyRemaining addObject:t];
        }
    }

    if (_isDragging) {
        if (trulyRemaining.count == 0) {
            _isDragging = NO;
            [sink sendMouseButtonAction:MC_LI_BUTTON_ACTION_RELEASE button:MC_LI_BUTTON_LEFT];
        }
    } else if (!_touchMoved) {
        if (_peakTouchCount == 2) {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
                [sink sendMouseButtonAction:MC_LI_BUTTON_ACTION_PRESS button:MC_LI_BUTTON_RIGHT];
                usleep(100 * 1000);
                [sink sendMouseButtonAction:MC_LI_BUTTON_ACTION_RELEASE button:MC_LI_BUTTON_RIGHT];
            });
        } else if (_peakTouchCount == 1) {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
                [sink sendMouseButtonAction:MC_LI_BUTTON_ACTION_PRESS button:MC_LI_BUTTON_LEFT];
                usleep(100 * 1000);
                [sink sendMouseButtonAction:MC_LI_BUTTON_ACTION_RELEASE button:MC_LI_BUTTON_LEFT];
            });
        }
    }

    if (trulyRemaining.count == 1) {
        _touchLocation = [trulyRemaining[0] locationInView:view];
        _touchMoved = YES;
    } else if (trulyRemaining.count == 0) {
        _peakTouchCount = 0;
    }
}

- (void)touchesCancelled:(__unused NSSet<UITouch *> *)touches withEvent:(__unused UIEvent *)event inView:(__unused UIView *)view {
    [self reset];
}

@end
