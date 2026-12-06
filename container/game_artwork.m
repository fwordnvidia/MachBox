#import "game_artwork.h"
#include <string.h>

static uint32_t MCReadBE32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8)  | (uint32_t)p[3];
}

static NSUInteger MCICNSRankForTag(const uint8_t tag[4]) {
    if (memcmp(tag, "ic10", 4) == 0) return 1024;
    if (memcmp(tag, "ic14", 4) == 0 || memcmp(tag, "ic09", 4) == 0 || memcmp(tag, "ic13", 4) == 0) return 512;
    if (memcmp(tag, "ic08", 4) == 0 || memcmp(tag, "ic12", 4) == 0) return 256;
    if (memcmp(tag, "ic07", 4) == 0) return 128;
    if (memcmp(tag, "icp6", 4) == 0 || memcmp(tag, "ic11", 4) == 0) return 64;
    if (memcmp(tag, "icp5", 4) == 0) return 32;
    if (memcmp(tag, "icp4", 4) == 0 || memcmp(tag, "ic04", 4) == 0) return 16;
    return 0;
}

static BOOL MCIsSupportedIconPayload(const uint8_t *payload, NSUInteger len) {
    static const uint8_t kPNG[8] = {0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A};
    static const uint8_t kJP2[6] = {0x00, 0x00, 0x00, 0x0C, 0x6A, 0x50};
    if (len >= sizeof(kPNG) && memcmp(payload, kPNG, sizeof(kPNG)) == 0) return YES;
    if (len >= sizeof(kJP2) && memcmp(payload, kJP2, sizeof(kJP2)) == 0) return YES;
    return NO;
}

NSData *MCExtractBestImageDataFromICNSData(NSData *icnsData) {
    if (!icnsData || icnsData.length < 16) return nil;
    const uint8_t *bytes = (const uint8_t *)icnsData.bytes;
    NSUInteger totalLen = icnsData.length;
    if (memcmp(bytes, "icns", 4) != 0) return nil;

    NSUInteger bestScore = 0;
    NSUInteger bestPayloadLen = 0;
    NSData *bestData = nil;

    NSUInteger off = 8;
    while (off + 8 <= totalLen) {
        const uint8_t *tag = bytes + off;
        uint32_t chunkSize = MCReadBE32(bytes + off + 4);
        if (chunkSize < 8 || (NSUInteger)chunkSize > totalLen - off) break;

        const uint8_t *payload = bytes + off + 8;
        NSUInteger payloadLen = (NSUInteger)chunkSize - 8;
        if (MCIsSupportedIconPayload(payload, payloadLen)) {
            NSUInteger rank = MCICNSRankForTag(tag);
            // Composite rank: resolution tier first, payload size breaks ties.
            NSUInteger score = (rank > 0) ? rank : 1;
            if (!bestData || score > bestScore || (score == bestScore && payloadLen > bestPayloadLen)) {
                bestScore = score;
                bestPayloadLen = payloadLen;
                bestData = [NSData dataWithBytes:payload length:payloadLen];
            }
        }
        off += (NSUInteger)chunkSize;
    }
    return bestData;
}

#if !defined(MC_ARTWORK_UNIT_TEST)
#import "mc_i18n.h"

@implementation MCGameArtwork
@end

static NSCache<NSString *, MCGameArtwork *> *MCArtworkCache(void) {
    static NSCache<NSString *, MCGameArtwork *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = 64;
    });
    return cache;
}

void MCInvalidateArtworkCache(NSString *gameDir) {
    if (gameDir.length) {
        [MCArtworkCache() removeObjectForKey:gameDir];
    } else {
        [MCArtworkCache() removeAllObjects];
    }
}

static UIColor *MCDefaultTealAccent(void) {
    return [UIColor colorWithRed:0.20 green:0.82 blue:0.78 alpha:1.0];
}

static UIColor *MCExtractAccentColor(UIImage *img) {
    if (!img || !img.CGImage) return MCDefaultTealAccent();
    const size_t w = 16, h = 16;
    uint8_t buf[16 * 16 * 4];
    memset(buf, 0, sizeof(buf));
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(buf, w, h, 8, w * 4, cs,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return MCDefaultTealAccent();
    CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), img.CGImage);
    CGContextRelease(ctx);

    CGFloat bestScore = -1.0;
    CGFloat bestH = 0.49, bestS = 0.72, bestB = 0.84;
    for (size_t i = 0; i < w * h; i++) {
        uint8_t r8 = buf[i * 4 + 0];
        uint8_t g8 = buf[i * 4 + 1];
        uint8_t b8 = buf[i * 4 + 2];
        uint8_t a8 = buf[i * 4 + 3];
        if (a8 < 180) continue;
        CGFloat a = (CGFloat)a8 / 255.0;
        CGFloat r = fmin(1.0, ((CGFloat)r8 / 255.0) / a);
        CGFloat g = fmin(1.0, ((CGFloat)g8 / 255.0) / a);
        CGFloat b = fmin(1.0, ((CGFloat)b8 / 255.0) / a);

        UIColor *c = [UIColor colorWithRed:r green:g blue:b alpha:1.0];
        CGFloat hue = 0, sat = 0, bri = 0, al = 0;
        if (![c getHue:&hue saturation:&sat brightness:&bri alpha:&al]) continue;
        if (bri < 0.22 || bri > 0.96 || sat < 0.18) continue;

        CGFloat lumMid = 1.0 - fabs(bri - 0.60);
        CGFloat score = sat * 1.4 + lumMid * 0.4;
        if (score > bestScore) {
            bestScore = score;
            bestH = hue;
            bestS = sat;
            bestB = bri;
        }
    }

    if (bestScore < 0.0) return MCDefaultTealAccent();
    CGFloat normS = fmin(0.85, fmax(0.55, bestS));
    CGFloat normB = fmin(0.92, fmax(0.65, bestB));
    return [UIColor colorWithHue:bestH saturation:normS brightness:normB alpha:1.0];
}

static UIImage *MCSynthesizeFallbackArtwork(NSDictionary *manifest, NSString *gameDir) {
    NSString *gid = [manifest[@"id"] isKindOfClass:NSString.class]
        ? [manifest[@"id"] lowercaseString]
        : gameDir.lastPathComponent.lowercaseString;
    BOOL isProbe = [gid containsString:@"probe"] || [gid containsString:@"cli"];
    NSString *symName = isProbe ? @"terminal.fill" : @"gamecontroller.fill";

    CGSize sz = CGSizeMake(512, 512);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
    fmt.scale = 1.0;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *ren = [[UIGraphicsImageRenderer alloc] initWithSize:sz format:fmt];
    return [ren imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        NSArray *bgColors = @[
            (id)[UIColor colorWithRed:0.08 green:0.10 blue:0.17 alpha:1.0].CGColor,
            (id)[UIColor colorWithRed:0.11 green:0.14 blue:0.25 alpha:1.0].CGColor,
            (id)[UIColor colorWithRed:0.06 green:0.08 blue:0.13 alpha:1.0].CGColor,
        ];
        CGFloat locs[3] = {0.0, 0.52, 1.0};
        CGGradientRef grad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)bgColors, locs);
        CGContextDrawLinearGradient(c, grad, CGPointMake(0, 0), CGPointMake(sz.width, sz.height), 0);
        CGGradientRelease(grad);

        NSArray *glowColors = @[
            (id)[UIColor colorWithRed:0.20 green:0.78 blue:0.76 alpha:0.30].CGColor,
            (id)[UIColor colorWithRed:0.20 green:0.78 blue:0.76 alpha:0.0].CGColor,
        ];
        CGFloat glowLocs[2] = {0.0, 1.0};
        CGGradientRef glow = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)glowColors, glowLocs);
        CGPoint center = CGPointMake(sz.width * 0.5, sz.height * 0.48);
        CGContextDrawRadialGradient(c, glow, center, 10.0, center, 230.0, 0);
        CGGradientRelease(glow);
        CGColorSpaceRelease(cs);

        UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:164
                                                                                           weight:UIImageSymbolWeightMedium];
        UIImage *sym = [[UIImage systemImageNamed:symName withConfiguration:symCfg]
            imageWithTintColor:[UIColor colorWithWhite:0.95 alpha:0.90]
                 renderingMode:UIImageRenderingModeAlwaysOriginal];
        if (sym) {
            CGRect r = CGRectMake((sz.width - sym.size.width) * 0.5,
                                  (sz.height - sym.size.height) * 0.5 - 12.0,
                                  sym.size.width, sym.size.height);
            [sym drawInRect:r];
        }
    }];
}

static UIImage *MCImageFromICNSFile(NSString *path) {
    if (!path.length) return nil;
    NSData *icns = [NSData dataWithContentsOfFile:path];
    if (!icns.length) return nil;
    NSData *imgData = MCExtractBestImageDataFromICNSData(icns);
    if (!imgData.length) return nil;
    return [UIImage imageWithData:imgData];
}

MCGameArtwork *MCLoadArtworkForGame(NSString *gameDir, NSDictionary *manifest) {
    if (gameDir.length) {
        MCGameArtwork *cached = [MCArtworkCache() objectForKey:gameDir];
        if (cached) return cached;
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    UIImage *decoded = nil;
    NSString *versionStr = nil;

    NSString *macRootRel = [manifest[@"mac_root_rel"] isKindOfClass:NSString.class] ? manifest[@"mac_root_rel"] : @"Mac";
    NSString *macRoot = [gameDir stringByAppendingPathComponent:macRootRel];
    NSString *infoPath = [macRoot stringByAppendingPathComponent:@"Contents/Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
    if ([info isKindOfClass:NSDictionary.class]) {
        NSString *v = info[@"CFBundleShortVersionString"];
        if (![v isKindOfClass:NSString.class] || !v.length) v = info[@"CFBundleVersion"];
        if ([v isKindOfClass:NSString.class] && v.length) versionStr = v;
    }

    // 1. Custom cover artwork dropped in gameDir
    BOOL fromCustomCover = NO;
    NSArray<NSString *> *coverNames = @[@"cover.jpg", @"cover.png", @"hero.jpg", @"hero.png", @"icon.png", @"icon.jpg"];
    for (NSString *fn in coverNames) {
        NSString *p = [gameDir stringByAppendingPathComponent:fn];
        if ([fm fileExistsAtPath:p]) {
            decoded = [UIImage imageWithContentsOfFile:p];
            if (decoded) {
                fromCustomCover = YES;
                break;
            }
        }
    }

    // 2. Declared CFBundleIconFile inside Mac Contents/Resources
    NSString *resDir = [macRoot stringByAppendingPathComponent:@"Contents/Resources"];
    if (!decoded && [info isKindOfClass:NSDictionary.class]) {
        NSString *iconFile = info[@"CFBundleIconFile"];
        if ([iconFile isKindOfClass:NSString.class] && iconFile.length) {
            NSString *candName = [iconFile hasSuffix:@".icns"] ? iconFile : [iconFile stringByAppendingString:@".icns"];
            decoded = MCImageFromICNSFile([resDir stringByAppendingPathComponent:candName]);
            if (!decoded && ![iconFile hasSuffix:@".png"]) {
                decoded = [UIImage imageWithContentsOfFile:[resDir stringByAppendingPathComponent:iconFile]];
            }
        }
    }

    // 3. Scan Contents/Resources/*.icns largest first
    if (!decoded && [fm fileExistsAtPath:resDir]) {
        NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:resDir error:nil];
        NSMutableArray<NSDictionary *> *icnsFiles = [NSMutableArray new];
        for (NSString *name in entries) {
            if ([name.pathExtension.lowercaseString isEqualToString:@"icns"]) {
                NSString *full = [resDir stringByAppendingPathComponent:name];
                NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
                unsigned long long sz = [attrs fileSize];
                [icnsFiles addObject:@{@"path": full, @"size": @(sz)}];
            }
        }
        [icnsFiles sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [b[@"size"] compare:a[@"size"]];
        }];
        for (NSDictionary *entry in icnsFiles) {
            decoded = MCImageFromICNSFile(entry[@"path"]);
            if (decoded) break;
        }
    }

    BOOL synthesized = NO;
    if (!decoded) {
        decoded = MCSynthesizeFallbackArtwork(manifest, gameDir);
        synthesized = YES;
    }

    UIImage *heroImg = nil;
    NSArray<NSString *> *heroNames = @[@"hero.jpg", @"hero.png", @"library_hero.jpg", @"library_hero.png", @"header.jpg"];
    for (NSString *fn in heroNames) {
        NSString *p = [gameDir stringByAppendingPathComponent:fn];
        if ([fm fileExistsAtPath:p]) {
            heroImg = [UIImage imageWithContentsOfFile:p];
            if (heroImg) break;
        }
    }
    BOOL isWide = fromCustomCover && decoded && (decoded.size.width / fmax(1.0, decoded.size.height) >= 1.35);
    BOOL isPortrait = fromCustomCover && decoded && (decoded.size.height / fmax(1.0, decoded.size.width) >= 1.15);
    if (!heroImg && isWide) {
        heroImg = decoded;
    }

    UIImage *logoImg = nil;
    NSArray<NSString *> *logoNames = MCIsChineseUI()
        ? @[@"logo_zh.png", @"logo_schinese.png", @"logo.png", @"logo_en.png"]
        : @[@"logo.png", @"logo_en.png", @"logo_zh.png", @"logo_schinese.png"];
    for (NSString *fn in logoNames) {
        NSString *p = [gameDir stringByAppendingPathComponent:fn];
        if ([fm fileExistsAtPath:p]) {
            logoImg = [UIImage imageWithContentsOfFile:p];
            if (logoImg) break;
        }
    }

    MCGameArtwork *art = [MCGameArtwork new];
    art.image = decoded;
    art.heroImage = heroImg;
    art.logoImage = logoImg;
    art.isSynthesized = synthesized;
    art.isWideCover = isWide;
    art.isPortraitCover = isPortrait;
    art.versionString = versionStr;
    art.accentColor = synthesized ? MCDefaultTealAccent() : MCExtractAccentColor(heroImg ?: decoded);

    if (gameDir.length) {
        [MCArtworkCache() setObject:art forKey:gameDir];
    }
    return art;
}

#endif // !MC_ARTWORK_UNIT_TEST
