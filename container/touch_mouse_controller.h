// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#ifndef MACHBOX_TOUCH_MOUSE_CONTROLLER_H
#define MACHBOX_TOUCH_MOUSE_CONTROLLER_H

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "touch_mouse_core.h"

NS_ASSUME_NONNULL_BEGIN

extern NSString *const MCTouchMouseModeDidChangeNotification;
extern NSString *const MCTouchMouseCrosshairNotification;

@interface MCTouchMouseController : NSObject

+ (instancetype)shared;

@property (nonatomic, readonly) MachBoxTouchMouseMode mode;
@property (nonatomic, readonly) MachBoxTouchMouseMode effectiveMode;
@property (nonatomic, assign) BOOL showTouchPill;
@property (nonatomic, assign) BOOL showTouchCrosshair;
@property (nonatomic, copy, nullable, readonly) NSString *activeGameId;
@property (nonatomic, copy, nullable, readonly) NSString *activeWorkingDir;
@property (nonatomic, assign, readonly) CGPoint lastTouchWindowPoint;

- (MachBoxTouchMouseMode)persistedModeForGameId:(nullable NSString *)gameId
                                     workingDir:(nullable NSString *)workingDir;

- (void)configureForGameId:(nullable NSString *)gameId
                workingDir:(nullable NSString *)workingDir
               defaultMode:(MachBoxTouchMouseMode)mode
             madeiraHandle:(nullable void *)handle;

- (void)setMode:(MachBoxTouchMouseMode)mode
    persistForGameId:(nullable NSString *)gameId
          workingDir:(nullable NSString *)workingDir;

- (void)handleTouchesBegan:(NSSet<UITouch *> *)touches
                 withEvent:(nullable UIEvent *)event
                    inView:(UIView *)view
                 guestSize:(CGSize)guestSize
             madeiraHandle:(nullable void *)handle;

- (void)handleTouchesMoved:(NSSet<UITouch *> *)touches
                 withEvent:(nullable UIEvent *)event
                    inView:(UIView *)view
                 guestSize:(CGSize)guestSize
             madeiraHandle:(nullable void *)handle;

- (void)handleTouchesEnded:(NSSet<UITouch *> *)touches
                 withEvent:(nullable UIEvent *)event
                    inView:(UIView *)view
                 guestSize:(CGSize)guestSize
             madeiraHandle:(nullable void *)handle;

- (void)handleTouchesCancelled:(NSSet<UITouch *> *)touches
                     withEvent:(nullable UIEvent *)event
                        inView:(UIView *)view
                     guestSize:(CGSize)guestSize
                 madeiraHandle:(nullable void *)handle;

- (void)handleTouchesBegan:(NSSet<UITouch *> *)touches
                    inView:(UIView *)view
                 guestSize:(CGSize)guestSize
             madeiraHandle:(nullable void *)handle;

- (void)handleTouchesMoved:(NSSet<UITouch *> *)touches
                    inView:(UIView *)view
                 guestSize:(CGSize)guestSize
             madeiraHandle:(nullable void *)handle;

- (void)handleTouchesEnded:(NSSet<UITouch *> *)touches
                    inView:(UIView *)view
                 guestSize:(CGSize)guestSize
             madeiraHandle:(nullable void *)handle;

- (void)handleTouchesCancelled:(NSSet<UITouch *> *)touches
                        inView:(UIView *)view
                     guestSize:(CGSize)guestSize
                 madeiraHandle:(nullable void *)handle;

- (void)cancelActiveTouchesAndReleaseButtons;
- (void)detachSession;

+ (NSString *)titleForMode:(MachBoxTouchMouseMode)mode;
+ (NSString *)hintForMode:(MachBoxTouchMouseMode)mode;

@end

NS_ASSUME_NONNULL_END

#endif /* MACHBOX_TOUCH_MOUSE_CONTROLLER_H */
