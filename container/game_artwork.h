#import <Foundation/Foundation.h>
#if !defined(MC_ARTWORK_UNIT_TEST)
#import <UIKit/UIKit.h>
#endif

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSData * _Nullable MCExtractBestImageDataFromICNSData(NSData * _Nullable icnsData);

#if !defined(MC_ARTWORK_UNIT_TEST)
@interface MCGameArtwork : NSObject
@property (nonatomic, strong) UIImage *image;
@property (nonatomic, strong, nullable) UIImage *heroImage;
@property (nonatomic, strong, nullable) UIImage *logoImage;
@property (nonatomic, strong) UIColor *accentColor;
@property (nonatomic, copy, nullable) NSString *versionString;
@property (nonatomic) BOOL isSynthesized;
@property (nonatomic) BOOL isWideCover;
@property (nonatomic) BOOL isPortraitCover;
@end

FOUNDATION_EXPORT MCGameArtwork *MCLoadArtworkForGame(NSString *gameDir, NSDictionary * _Nullable manifest);
FOUNDATION_EXPORT void MCInvalidateArtworkCache(NSString * _Nullable gameDir);
#endif

NS_ASSUME_NONNULL_END
