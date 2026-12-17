#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import "gamepad_nav.h"

NS_ASSUME_NONNULL_BEGIN

/// Clears unreachable loopback HTTP_PROXY/HTTPS_PROXY/ALL_PROXY env vars before launching child runtimes.
extern void MCSanitizeDeadLoopbackProxyEnv(void);

/// Clears dead loopback proxy env vars and disables Wine user.reg ProxyEnable when no active proxy remains.
extern void MCSanitizeWinePrefixProxyRegistry(NSString *prefixDir);

/// Native iOS Steam login, Store/Owned search, L0-L5 pre-flight inspection,
/// streaming CDN downloader (with background keepalive), and on-device packager UI.
@interface MCSteamStoreViewController : GCEventViewController <MCGamepadNavTarget, UIDocumentPickerDelegate, UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate, UIGestureRecognizerDelegate>

@property (nonatomic, copy, nullable) NSString *appSupportDir;
@property (nonatomic, copy, nullable) NSString *gamesDir;
@property (nonatomic, strong, nullable) UIColor *accentColor;
@property (nonatomic, copy, nullable) void (^onLibraryUpdated)(void);

@end

NS_ASSUME_NONNULL_END
