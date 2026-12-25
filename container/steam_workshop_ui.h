// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import "gamepad_nav.h"

NS_ASSUME_NONNULL_BEGIN

/// Lossless Steam Workshop manager (dual download backend + appworkshop_<appid>.acf + ARM symlink).
@interface MCSteamWorkshopManager : NSObject

+ (instancetype)shared;

- (NSString *)workshopRootForGameDir:(NSString *)gameDir;
- (NSArray<NSDictionary *> *)loadLocalItemsForAppId:(uint32_t)appId workshopRoot:(NSString *)workshopRoot;
- (BOOL)setItemId:(uint64_t)itemId enabled:(BOOL)enabled forAppId:(uint32_t)appId workshopRoot:(NSString *)workshopRoot;
- (BOOL)deleteItemId:(uint64_t)itemId forAppId:(uint32_t)appId workshopRoot:(NSString *)workshopRoot;
- (NSString * _Nullable)prepareArmWorkshopSymlinkForAppId:(uint32_t)appId
                                            workshopRoot:(NSString *)workshopRoot
                                                 gameDir:(NSString *)gameDir;

/// Queries Steam PublishedFile service ("subscribed" | "browse" | "details" | "subscribe" | "unsubscribe").
- (void)queryWorkshopAction:(NSString *)action
                      appId:(uint32_t)appId
                      order:(NSString * _Nullable)order
                      query:(NSString * _Nullable)query
                     itemId:(uint64_t)itemId
                 completion:(void (^)(BOOL ok, NSArray<NSDictionary *> *items, NSString *message))completion;

/// Downloads a Workshop item (`hcontent_file` Depot Manifest or legacy `file_url` ZIP/file).
- (void)downloadWorkshopItem:(NSDictionary *)item
                workshopRoot:(NSString *)workshopRoot
                  completion:(void (^)(BOOL ok, NSString *message))completion;

@end

/// Touch + gamepad navigable Steam Workshop panel (solid dark translucent, zero CABackdropLayer).
@interface MCSteamWorkshopViewController : GCEventViewController <MCGamepadNavTarget, UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate>

@property (nonatomic, assign) uint32_t appId;
@property (nonatomic, copy) NSString *gameTitle;
@property (nonatomic, copy) NSString *gameDir;

@end

NS_ASSUME_NONNULL_END
