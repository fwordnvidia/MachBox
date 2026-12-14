// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <Foundation/Foundation.h>
#import "include/runtime_control.h"

NS_ASSUME_NONNULL_BEGIN

extern NSString *const MCThermalGuardDidUpdateNotification;

/// Objective-C runtime monitor driving `MachBoxThermalGuardState` with 15-second hysteresis
/// and pushing lock-free `MachBoxRuntimeControlBlock` updates across `shim_loader.m`.
@interface MCThermalGuard : NSObject

+ (instancetype)shared;

@property (nonatomic, readonly) MachBoxThermalLevel currentThermalLevel;
@property (nonatomic, readonly) uint32_t effectiveFpsCap;
@property (nonatomic, readonly) float effectiveRenderScale;
@property (nonatomic, readonly) BOOL isThrottled;
@property (nonatomic, readonly) BOOL suppressHeavySharpening;
@property (nonatomic) BOOL guardEnabled;
@property (nonatomic) uint32_t userTargetFps;

/// Starts 1Hz hysteresis cooldown timer and thermal notification monitoring for the active engine.
- (void)startForEngine:(MachBoxEngineKind)engineKind
                gameId:(nullable NSString *)gameId;
- (void)stop;

/// Applies a user FPS cap (30/60/80/120) immediately, subject to current thermal envelope.
- (void)setUserTargetFps:(uint32_t)fps persistForGameId:(nullable NSString *)gameId;

/// Populates the latest runtime control block snapshot.
- (MachBoxRuntimeControlBlock)currentControlBlock;

/// Forces an immediate evaluation (used when Auto HDR, RCAS, or Haptics toggles change in HUD).
- (void)syncControlBlockNow;

/// Test/debug hook to inject a synthetic thermal level.
- (void)evaluateThermalLevel:(MachBoxThermalLevel)level atMs:(uint64_t)nowMs;

@end

NS_ASSUME_NONNULL_END
