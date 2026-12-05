#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *const MCLanServerDidImportNotification;
FOUNDATION_EXPORT NSString *const MCLanServerStateDidChangeNotification;

BOOL MCLanServerStart(NSError * _Nullable * _Nullable outError);
void MCLanServerStop(void);
BOOL MCLanServerIsRunning(void);
uint16_t MCLanServerPort(void);
NSString * _Nullable MCLanServerPrimaryIPv4(void);
NSString * _Nullable MCLanServerURLString(void);

NS_ASSUME_NONNULL_END
