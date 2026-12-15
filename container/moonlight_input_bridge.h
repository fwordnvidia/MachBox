// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
// Ported from moonlight-stream/moonlight-ios (Limelight/Input/StreamView & Limelight constants).
// Copyright © 2020 Moonlight Game Streaming Project. All rights reserved.

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

#define MC_LI_BUTTON_ACTION_PRESS   0x07
#define MC_LI_BUTTON_ACTION_RELEASE 0x08
#define MC_LI_BUTTON_LEFT           0x01
#define MC_LI_BUTTON_MIDDLE         0x02
#define MC_LI_BUTTON_RIGHT          0x03

@protocol MCMoonlightTouchSink <NSObject>
- (CGSize)videoAreaSize;
- (CGPoint)adjustCoordinatesForVideoArea:(CGPoint)point;
- (void)updateCursorLocation:(CGPoint)location isMouse:(BOOL)isMouse;
- (void)sendMouseButtonAction:(int)action button:(int)button;
- (void)sendMouseMoveDeltaX:(short)deltaX deltaY:(short)deltaY;
- (void)sendHighResScrollDelta:(short)delta;
@end

NS_ASSUME_NONNULL_END
