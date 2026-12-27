// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import "gamepad_nav.h"

NS_ASSUME_NONNULL_BEGIN

/// Modal sheet showing Valve Steam Cloud manifest entries (filename, byte size, mtime, SHA-1[:8],
/// mapped local UFS disk path, and local sync status) with zero retain cycles.
@interface MCSteamCloudManifestViewController : GCEventViewController <UITableViewDataSource, UITableViewDelegate, MCGamepadNavTarget>
@property (nonatomic, copy) NSString *gameTitle;
@property (nonatomic, copy) NSString *gameDir;
@property (nonatomic, copy) NSDictionary *manifest;
@property (nonatomic, strong, nullable) UIColor *accentColor;
@property (nonatomic, copy, nullable) void (^onSyncCompleted)(NSDictionary * _Nullable payload);
@end

NS_ASSUME_NONNULL_END
