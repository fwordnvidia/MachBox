// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Idle charging-time progressive Mono AOT optimizer for L2 FNA/.NET games.
/// Never links LLVM into the base IPA; dynamically dlopen-loads `libMachBoxMonoAOT.dylib`
/// when available and signs every compiled `.aot.dylib` using `mc_sign_new_inode_atomic`.
@interface MCAotOptimizer : NSObject

+ (instancetype)shared;

@property (nonatomic, readonly) BOOL running;

/// Evaluates the 4 gating preconditions (L2 target with stale assemblies, valid .p12 + AOT plugin,
/// device charging/full battery, and thermalState == Nominal) and runs background compilation if met.
- (void)startIdleOptimizationForGamesDir:(NSString *)gamesDir appSupportDir:(NSString *)appSupportDir;

/// Manually triggers AOT compilation for a single game directory (exempt from charging gate unless
/// thermal state is Serious/Critical).
- (void)optimizeGameAtDir:(NSString *)gameDir
            appSupportDir:(NSString *)appSupportDir
           manualOverride:(BOOL)manualOverride
               completion:(nullable void (^)(BOOL ok, NSInteger compiledCount, NSString *summary))completion;

/// Immediately sets `*cancel_flag = 1`, aborts any in-flight AOT pass, and cleans temp artifacts.
- (void)cancelAllImmediately;

@end

NS_ASSUME_NONNULL_END
