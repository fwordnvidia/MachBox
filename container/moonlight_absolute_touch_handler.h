// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
//
//  moonlight_absolute_touch_handler.h
//  Ported from moonlight-stream/moonlight-ios (Limelight/Input/AbsoluteTouchHandler.h)
//
//  Created by Cameron Gutman on 11/1/20.
//  Copyright © 2020 Moonlight Game Streaming Project. All rights reserved.
//

#import <UIKit/UIKit.h>
#import "moonlight_input_bridge.h"

NS_ASSUME_NONNULL_BEGIN

@interface MCMoonlightAbsoluteTouchHandler : NSObject

- (instancetype)initWithSink:(id<MCMoonlightTouchSink>)sink;
- (void)reset;
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(nullable UIEvent *)event inView:(UIView *)view;
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(nullable UIEvent *)event inView:(UIView *)view;
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(nullable UIEvent *)event inView:(UIView *)view;
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(nullable UIEvent *)event inView:(UIView *)view;

@end

NS_ASSUME_NONNULL_END
