#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, MCStageSignStatus) {
    MCStageSignStatusSuccess = 0,
    MCStageSignStatusNeedsP12 = 1,
    MCStageSignStatusFailed = -1,
};

/// Inspects pre-bundled `MacContainer.app/Frameworks/` and sandbox `Documents/Runners/`
/// to report available native ARM64 engine hosts.
@interface MCRunnerRegistry : NSObject
+ (NSDictionary<NSString *, NSNumber *> *)availabilityMap;
+ (BOOL)isEngineReady:(NSString *)engine;
+ (NSString *)runnerStatusSummary;
@end

/// Coordinates `machbox_stage_game_for_ios_json` + Keychain `.p12` validation + 6-step
/// `mc_sign_new_inode_atomic` signing into `Documents/Games/<game_id>`.
@interface MCOnDevicePackager : NSObject

/// Validates a candidate `.p12` archive & passphrase by importing and test-signing a
/// minimal ARM64 Mach-O dynamic library in a temporary directory.
+ (int)validateAndSaveP12Data:(NSData *)p12Data
                     password:(nullable NSString *)password
                appSupportDir:(NSString *)appSupportDir
                      outTeam:(NSString * _Nullable * _Nullable)outTeam
                        outCN:(NSString * _Nullable * _Nullable)outCN
                     outError:(NSString * _Nullable * _Nullable)outError;

/// Stages a downloaded directory and atomically signs any pending binaries.
+ (MCStageSignStatus)stageAndSignGameFromDir:(NSString *)rawDownloadDir
                                   toGameDir:(NSString *)stagedGameDir
                             installPlanJSON:(NSString *)installPlanJSON
                               appSupportDir:(NSString *)appSupportDir
                               outManifestDir:(NSString * _Nullable * _Nullable)outManifestDir
                                 outSignedCnt:(NSInteger * _Nullable)outSignedCnt
                                     outError:(NSString * _Nullable * _Nullable)outError;

@end

NS_ASSUME_NONNULL_END
