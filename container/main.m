#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <GameController/GameController.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <stdlib.h>
#import <stdio.h>
#import <string.h>
#import <unistd.h>
#import <zlib.h>

#include "selfsign.h"
#import "cloud_saves.h"
#import "lan_import.h"
#import "gamepad_nav.h"
#import "game_artwork.h"
#import "ui_components.h"
#import "mc_i18n.h"

extern void ShimLibSystemConfigureGame(const char *macRoot, const char *exeName,
                                       NSDictionary<NSString *, NSString *> *redirects,
                                       const char *appParentRedirect);
extern void ShimRuntimeConfigureGame(NSString *macRoot, NSString *exeName, BOOL blockNetwork);
extern void ShimPSOCacheConfigureGame(NSString *gameId);
extern void ShimReservationsConfigure(BOOL enabled, NSArray<NSDictionary *> *sites);
extern void ShimAttachGameHostWindow(UIWindow *window, const char *guestImagePath);
extern void ShimSetGuestImagePath(const char *guestImagePath);
extern void ShimIMLSummary(char *buf, size_t n);
extern NSString *ShimEnhancerSummary(void);
extern void ShimEnhancerReloadSettings(void);
extern BOOL ShimPerfHUDIsEnabled(void);
extern void ShimPerfHUDSetEnabled(BOOL enabled);
extern void ShimRefreshScreenSnapshotNow(void);
extern NSDictionary *ShimGetAutoHDRTelemetry(void);
extern void ShimRegisterExternalMirrorLayer(CAMetalLayer * _Nullable layer, UIScreen * _Nullable screen);
extern void ShimSetExternalMirrorActivityHandler(void (^ _Nullable handler)(BOOL active));
extern BOOL ShimIsExternalMirrorAttached(void);
extern int ShimGetExternalDisplayMode(void);
extern void ShimSetActiveGameScreen(UIScreen * _Nullable screen);
extern UIWindow * _Nullable ShimGetExternalDisplayWindow(void);
extern void ShimRegisterExternalDisplayHost(UIWindow * _Nullable window, UIScreen * _Nullable screen);
extern UIViewController * _Nullable ShimGetRootVC(void);
extern void ShimRegisterExternalAccessoryOnVC(UIViewController *vc);
extern void MCRegisterGuestCxxDelete(void (*delFn)(void *), void (*delArrFn)(void *));

static __weak UIWindow *gMainIpadWindow = nil;

static NSString *MCDocsDir(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
}

static NSString *MCGamesDir(void) {
    return [MCDocsDir() stringByAppendingPathComponent:@"Games"];
}

static NSString *MCAppSupportDir(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MacContainer"];
}

static NSString *MCPendingLaunchPath(void) {
    return [MCDocsDir() stringByAppendingPathComponent:@".pending_launch.json"];
}

static NSString *MCLastErrorPath(void) {
    return [MCDocsDir() stringByAppendingPathComponent:@".last_launch_error.txt"];
}

static const struct mach_header_64 *MCFindImageHeader(const char *dylibPath) {
    char resolved[PATH_MAX];
    const char *target = realpath(dylibPath, resolved) ? resolved : dylibPath;
    uint32_t count = _dyld_image_count();
    for (uint32_t i = count; i > 0; i--) {
        uint32_t idx = i - 1;
        const char *name = _dyld_get_image_name(idx);
        if (!name) continue;
        char imgResolved[PATH_MAX];
        const char *cand = realpath(name, imgResolved) ? imgResolved : name;
        if (strcmp(cand, target) == 0 || strcmp(name, dylibPath) == 0) {
            return (const struct mach_header_64 *)_dyld_get_image_header(idx);
        }
    }
    return NULL;
}

typedef int (*MCGuestMainFn)(int argc, char *argv[]);

static MCGuestMainFn MCLoadAndResolveGuest(NSString *gameDir, NSDictionary *manifest,
                                            NSString **outDylibPath, NSString **outErr) {
    NSString *dylibRel = manifest[@"dylib_rel"];
    NSString *macRootRel = manifest[@"mac_root_rel"] ?: @"Mac";
    NSString *exeName = manifest[@"exe_name"];
    if (![dylibRel isKindOfClass:NSString.class] || ![exeName isKindOfClass:NSString.class]) {
        if (outErr) *outErr = MCLoc(@"game_manifest.json 缺少 dylib_rel 或 exe_name",
                                    @"game_manifest.json is missing dylib_rel or exe_name.");
        return NULL;
    }

    NSString *macRoot = [gameDir stringByAppendingPathComponent:macRootRel];
    NSString *dylibPath = [gameDir stringByAppendingPathComponent:dylibRel];
    NSDictionary *redirects = [manifest[@"redirects"] isKindOfClass:NSDictionary.class] ? manifest[@"redirects"] : @{};
    NSString *parentRedirect = [manifest[@"app_parent_redirect"] isKindOfClass:NSString.class] ? manifest[@"app_parent_redirect"] : nil;
    BOOL blockNet = manifest[@"block_network"] ? [manifest[@"block_network"] boolValue] : YES;

    ShimLibSystemConfigureGame(macRoot.fileSystemRepresentation, exeName.UTF8String,
                               redirects, parentRedirect ? parentRedirect.UTF8String : NULL);
    ShimRuntimeConfigureGame(macRoot, exeName, blockNet);
    NSString *gameId = [manifest[@"id"] isKindOfClass:NSString.class] ? manifest[@"id"] : gameDir.lastPathComponent;
    ShimPSOCacheConfigureGame(gameId);
    BOOL bounded = [manifest[@"bounded_reservations"] boolValue];
    NSArray<NSDictionary *> *resSites = [manifest[@"reservation_sites"] isKindOfClass:NSArray.class] ? manifest[@"reservation_sites"] : nil;
    ShimReservationsConfigure(bounded, resSites);
    ShimSetGuestImagePath(dylibPath.fileSystemRepresentation);

    if (chdir(macRoot.fileSystemRepresentation) != 0) {
        NSLog(@"MC chdir %@ failed (errno %d)", macRoot, errno);
    }

    void *handle = dlopen(dylibPath.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
    if (!handle) {
        const char *e = dlerror();
        if (outErr) *outErr = [NSString stringWithFormat:MCLoc(@"dlopen 失败:\n%s", @"dlopen failed:\n%s"), e ? e : "unknown error"];
        return NULL;
    }

    // Register any custom C++ operator delete defined inside loaded guest libraries (e.g. UnityPlayer).
    MCRegisterGuestCxxDelete(NULL, NULL);
    const char *rootC = macRoot.fileSystemRepresentation;
    size_t rootLen = rootC ? strlen(rootC) : 0;
    uint32_t imgCount = _dyld_image_count();
    for (uint32_t i = 0; i < imgCount && rootLen > 0; i++) {
        const char *imgPath = _dyld_get_image_name(i);
        const struct mach_header *mh = _dyld_get_image_header(i);
        if (!imgPath || !mh || strncmp(imgPath, rootC, rootLen) != 0) continue;
        void *ih = dlopen(imgPath, RTLD_NOLOAD | RTLD_LAZY);
        if (!ih) continue;
        void (*delFn)(void *) = (void (*)(void *))dlsym(ih, "_ZdlPv");
        Dl_info di = {0};
        if (delFn && dladdr((const void *)delFn, &di) && di.dli_fbase == (const void *)mh) {
            void (*delArrFn)(void *) = (void (*)(void *))dlsym(ih, "_ZdaPv");
            Dl_info da = {0};
            if (!delArrFn || !dladdr((const void *)delArrFn, &da) || da.dli_fbase != (const void *)mh) {
                delArrFn = delFn;
            }
            MCRegisterGuestCxxDelete(delFn, delArrFn);
            NSLog(@"MC registered guest C++ delete from %@", @(imgPath).lastPathComponent);
            break;
        }
    }

    uint64_t entryOff = [manifest[@"entry_offset"] unsignedLongLongValue];
    MCGuestMainFn fn = NULL;
    if (entryOff > 0) {
        const struct mach_header_64 *mh = MCFindImageHeader(dylibPath.fileSystemRepresentation);
        if (!mh) {
            if (outErr) *outErr = MCLoc(@"dlopen 成功，但未在 dyld 镜像列表中找到主模块基址",
                                        @"dlopen succeeded, but main module base address was not found in dyld.");
            return NULL;
        }
        fn = (MCGuestMainFn)((uintptr_t)mh + (uintptr_t)entryOff);
    } else {
        fn = (MCGuestMainFn)dlsym(handle, "main");
        if (!fn) {
            if (outErr) *outErr = MCLoc(@"未找到 entry_offset 且未导出 main 符号",
                                        @"Neither entry_offset nor exported main symbol found.");
            return NULL;
        }
    }
    if (outDylibPath) *outDylibPath = dylibPath;
    return fn;
}

static uint16_t MCZipLE16(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t MCZipLE32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t MCZipLE64(const uint8_t *p) {
    return (uint64_t)MCZipLE32(p) | ((uint64_t)MCZipLE32(p + 4) << 32);
}

// Streaming PKZIP / ZIP64 extractor using stdio + zlib (safe for >4 GB game archives on 8 GB iOS devices).
BOOL MCExtractZip(NSString *zipPath, NSString *destDir, NSString **outErr) {
    FILE *fp = fopen(zipPath.fileSystemRepresentation, "rb");
    if (!fp) {
        if (outErr) *outErr = MCLoc(@"无法打开 ZIP 文件", @"Cannot open ZIP archive");
        return NO;
    }
    if (fseeko(fp, 0, SEEK_END) != 0) {
        fclose(fp);
        if (outErr) *outErr = MCLoc(@"无效的 ZIP 文件", @"Invalid ZIP archive");
        return NO;
    }
    off_t rawSize = ftello(fp);
    if (rawSize < 22) {
        fclose(fp);
        if (outErr) *outErr = MCLoc(@"无效的 ZIP 文件", @"Invalid ZIP archive");
        return NO;
    }
    uint64_t fileSize = (uint64_t)rawSize;

    uint64_t tailSize = fileSize > 65557ULL ? 65557ULL : fileSize;
    uint64_t tailStart = fileSize - tailSize;
    uint8_t *tail = (uint8_t *)malloc((size_t)tailSize);
    if (!tail) {
        fclose(fp);
        if (outErr) *outErr = MCLoc(@"内存不足", @"Out of memory");
        return NO;
    }
    if (fseeko(fp, (off_t)tailStart, SEEK_SET) != 0 || fread(tail, 1, (size_t)tailSize, fp) != (size_t)tailSize) {
        free(tail);
        fclose(fp);
        if (outErr) *outErr = MCLoc(@"读取 ZIP 目录失败", @"Failed reading ZIP tail");
        return NO;
    }

    int64_t eocdRel = -1;
    for (int64_t i = (int64_t)tailSize - 22; i >= 0; i--) {
        if (tail[i] == 0x50 && tail[i + 1] == 0x4b && tail[i + 2] == 0x05 && tail[i + 3] == 0x06) {
            uint16_t cmtLen = MCZipLE16(tail + i + 20);
            if ((uint64_t)i + 22 + cmtLen == tailSize) {
                eocdRel = i;
                break;
            }
            if (eocdRel < 0) eocdRel = i;
        }
    }
    if (eocdRel < 0) {
        free(tail);
        fclose(fp);
        if (outErr) *outErr = MCLoc(@"找不到 ZIP 中央目录", @"ZIP Central Directory not found");
        return NO;
    }

    const uint8_t *eocdPtr = tail + eocdRel;
    uint64_t eocdAbsOff = tailStart + (uint64_t)eocdRel;
    uint64_t cdCount = MCZipLE16(eocdPtr + 10);
    uint64_t cdOff = MCZipLE32(eocdPtr + 16);

    if (eocdAbsOff >= 20) {
        uint8_t loc[20];
        if (fseeko(fp, (off_t)(eocdAbsOff - 20), SEEK_SET) == 0 && fread(loc, 1, sizeof(loc), fp) == sizeof(loc)) {
            if (loc[0] == 0x50 && loc[1] == 0x4b && loc[2] == 0x06 && loc[3] == 0x07) {
                uint64_t z64Off = MCZipLE64(loc + 8);
                uint8_t z64[56];
                if (z64Off + sizeof(z64) <= fileSize &&
                    fseeko(fp, (off_t)z64Off, SEEK_SET) == 0 &&
                    fread(z64, 1, sizeof(z64), fp) == sizeof(z64) &&
                    z64[0] == 0x50 && z64[1] == 0x4b && z64[2] == 0x06 && z64[3] == 0x06) {
                    if (cdCount == 0xFFFFULL || MCZipLE16(eocdPtr + 8) == 0xFFFFU) {
                        cdCount = MCZipLE64(z64 + 32);
                    }
                    if (cdOff == 0xFFFFFFFFULL) {
                        cdOff = MCZipLE64(z64 + 48);
                    }
                }
            }
        }
    }
    free(tail);

    if (cdOff >= fileSize) {
        fclose(fp);
        if (outErr) *outErr = MCLoc(@"ZIP 偏移越界", @"ZIP offset out of bounds");
        return NO;
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:destDir withIntermediateDirectories:YES attributes:nil error:nil];

    const size_t kChunkSize = 262144;
    uint8_t *inBuf = (uint8_t *)malloc(kChunkSize);
    uint8_t *outBuf = (uint8_t *)malloc(kChunkSize);
    if (!inBuf || !outBuf) {
        free(inBuf);
        free(outBuf);
        fclose(fp);
        if (outErr) *outErr = MCLoc(@"内存不足", @"Out of memory");
        return NO;
    }

    BOOL ok = YES;
    uint64_t curCdOff = cdOff;
    for (uint64_t idx = 0; idx < cdCount && curCdOff + 46 <= fileSize; idx++) {
        uint8_t hdr[46];
        if (fseeko(fp, (off_t)curCdOff, SEEK_SET) != 0 || fread(hdr, 1, sizeof(hdr), fp) != sizeof(hdr)) {
            ok = NO;
            break;
        }
        if (!(hdr[0] == 0x50 && hdr[1] == 0x4b && hdr[2] == 0x01 && hdr[3] == 0x02)) {
            break;
        }
        uint16_t method = MCZipLE16(hdr + 10);
        uint64_t compSize = MCZipLE32(hdr + 20);
        uint64_t uncompSize = MCZipLE32(hdr + 24);
        uint16_t nameLen = MCZipLE16(hdr + 28);
        uint16_t extraLen = MCZipLE16(hdr + 30);
        uint16_t commentLen = MCZipLE16(hdr + 32);
        uint64_t lfhOff = MCZipLE32(hdr + 42);

        size_t varLen = (size_t)nameLen + (size_t)extraLen + (size_t)commentLen;
        if (curCdOff + 46 + varLen > fileSize) {
            ok = NO;
            break;
        }
        uint8_t *var = varLen ? (uint8_t *)malloc(varLen) : NULL;
        if (varLen && (!var || fread(var, 1, varLen, fp) != varLen)) {
            free(var);
            ok = NO;
            break;
        }
        curCdOff += 46 + (uint64_t)varLen;

        NSString *rel = var ? [[NSString alloc] initWithBytes:var length:nameLen encoding:NSUTF8StringEncoding] : @"";
        if (extraLen >= 4 && var && (uncompSize == 0xFFFFFFFFULL || compSize == 0xFFFFFFFFULL || lfhOff == 0xFFFFFFFFULL)) {
            const uint8_t *ex = var + nameLen;
            size_t exPos = 0;
            while (exPos + 4 <= extraLen) {
                uint16_t tag = MCZipLE16(ex + exPos);
                uint16_t sz = MCZipLE16(ex + exPos + 2);
                exPos += 4;
                if (exPos + sz > extraLen) break;
                if (tag == 0x0001) {
                    size_t zPos = 0;
                    if (uncompSize == 0xFFFFFFFFULL && zPos + 8 <= sz) {
                        uncompSize = MCZipLE64(ex + exPos + zPos);
                        zPos += 8;
                    }
                    if (compSize == 0xFFFFFFFFULL && zPos + 8 <= sz) {
                        compSize = MCZipLE64(ex + exPos + zPos);
                        zPos += 8;
                    }
                    if (lfhOff == 0xFFFFFFFFULL && zPos + 8 <= sz) {
                        lfhOff = MCZipLE64(ex + exPos + zPos);
                    }
                    break;
                }
                exPos += sz;
            }
        }
        free(var);

        if (!rel.length || [rel hasPrefix:@"/"] || [rel containsString:@".."] || [rel hasPrefix:@"__MACOSX/"]) {
            continue;
        }

        NSString *outPath = [destDir stringByAppendingPathComponent:rel];
        if ([rel hasSuffix:@"/"]) {
            [fm createDirectoryAtPath:outPath withIntermediateDirectories:YES attributes:nil error:nil];
            continue;
        }
        if (lfhOff + 30 > fileSize) {
            ok = NO;
            break;
        }
        uint8_t lfh[30];
        if (fseeko(fp, (off_t)lfhOff, SEEK_SET) != 0 || fread(lfh, 1, sizeof(lfh), fp) != sizeof(lfh)) {
            ok = NO;
            break;
        }
        if (!(lfh[0] == 0x50 && lfh[1] == 0x4b && lfh[2] == 0x03 && lfh[3] == 0x04)) {
            ok = NO;
            break;
        }
        uint16_t lNameLen = MCZipLE16(lfh + 26);
        uint16_t lExtraLen = MCZipLE16(lfh + 28);
        uint64_t payloadOff = lfhOff + 30 + (uint64_t)lNameLen + (uint64_t)lExtraLen;
        if (payloadOff > fileSize || compSize > fileSize - payloadOff) {
            ok = NO;
            break;
        }

        [fm createDirectoryAtPath:outPath.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        FILE *outFp = fopen(outPath.fileSystemRepresentation, "wb");
        if (!outFp) {
            ok = NO;
            break;
        }
        if (fseeko(fp, (off_t)payloadOff, SEEK_SET) != 0) {
            fclose(outFp);
            ok = NO;
            break;
        }

        if (method == 0) {
            uint64_t rem = compSize;
            while (rem > 0) {
                size_t want = (size_t)(rem > kChunkSize ? kChunkSize : rem);
                if (fread(inBuf, 1, want, fp) != want || fwrite(inBuf, 1, want, outFp) != want) {
                    ok = NO;
                    break;
                }
                rem -= want;
            }
        } else if (method == 8) {
            if (compSize > 0) {
                z_stream zs;
                memset(&zs, 0, sizeof(zs));
                if (inflateInit2(&zs, -MAX_WBITS) != Z_OK) {
                    fclose(outFp);
                    ok = NO;
                    break;
                }
                uint64_t rem = compSize;
                int zrc = Z_OK;
                while (rem > 0 || zrc != Z_STREAM_END) {
                    if (zs.avail_in == 0) {
                        if (rem == 0) break;
                        size_t want = (size_t)(rem > kChunkSize ? kChunkSize : rem);
                        if (fread(inBuf, 1, want, fp) != want) {
                            ok = NO;
                            break;
                        }
                        rem -= want;
                        zs.next_in = inBuf;
                        zs.avail_in = (uInt)want;
                    }
                    zs.next_out = outBuf;
                    zs.avail_out = (uInt)kChunkSize;
                    zrc = inflate(&zs, Z_NO_FLUSH);
                    size_t produced = kChunkSize - (size_t)zs.avail_out;
                    if (produced > 0 && fwrite(outBuf, 1, produced, outFp) != produced) {
                        ok = NO;
                        break;
                    }
                    if (zrc == Z_STREAM_END) break;
                    if (zrc != Z_OK && zrc != Z_BUF_ERROR) {
                        ok = NO;
                        break;
                    }
                }
                inflateEnd(&zs);
            }
        } else {
            ok = NO;
        }
        fclose(outFp);
        if (!ok) break;
    }

    free(inBuf);
    free(outBuf);
    fclose(fp);
    if (!ok && outErr && !*outErr) {
        *outErr = MCLoc(@"ZIP 解压失败", @"ZIP extraction failed");
    }
    return ok;
}

@interface MCGameEntry : NSObject
@property (nonatomic, copy) NSString *gameId;
@property (nonatomic, copy) NSString *dirPath;
@property (nonatomic, strong) NSDictionary *manifest;
@property (nonatomic, copy) NSString *signedTeam;
@property (nonatomic) BOOL needsResign;
@property (nonatomic, strong) MCGameArtwork *artwork;
@end

@implementation MCGameEntry
@end

typedef NS_ENUM(NSInteger, MCPickerMode) {
    MCPickerModeGame = 0,
    MCPickerModeCert,
    MCPickerModeCloudFolder
};

typedef NS_ENUM(NSInteger, MCLibraryViewMode) {
    MCLibraryViewModeCarousel = 0,
    MCLibraryViewModeGrid = 1
};

typedef NS_ENUM(NSInteger, MCFocusZone) {
    MCFocusZoneTopBar = 0,
    MCFocusZoneHeroActions = 1,
    MCFocusZoneGameShelf = 2
};

@interface MCWindow : UIWindow
@end

@implementation MCWindow
- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    if (![[MCGamepadNavigator shared] isSuspended]) {
        UIViewController *top = self.rootViewController;
        while (top.presentedViewController) top = top.presentedViewController;
        if (![top isKindOfClass:UIAlertController.class] && ![top isKindOfClass:UIDocumentPickerViewController.class]) {
            BOOL handled = NO;
            for (UIPress *p in presses) {
                if ([[MCGamepadNavigator shared] handleUIKitPress:p]) {
                    handled = YES;
                }
            }
            if (handled) return;
        }
    }
    [super pressesBegan:presses withEvent:event];
}
@end

@interface MCLibraryViewController : GCEventViewController <
    UICollectionViewDataSource,
    UICollectionViewDelegate,
    UICollectionViewDelegateFlowLayout,
    UIDocumentPickerDelegate,
    MCGamepadNavTarget
>
// Backdrop (Studio Gradient + Dual Radial Accent Glows + Optional Wide Cover)
@property (nonatomic, strong) CAGradientLayer *backdropBaseLayer;
@property (nonatomic, strong) CAGradientLayer *glowPrimaryLayer;
@property (nonatomic, strong) CAGradientLayer *glowSecondaryLayer;
@property (nonatomic, strong) UIImageView *wideBackdropImageView;
@property (nonatomic, strong) UIVisualEffectView *wideBackdropBlurView;

// Top Floating Glass HUD
@property (nonatomic, strong) MCGlassSurfaceView *topBar;
@property (nonatomic, strong) NSLayoutConstraint *topBarTopConstraint;
@property (nonatomic, strong) NSLayoutConstraint *topBarHeightConstraint;
@property (nonatomic, strong) MCStatusChipView *padTopChip;
@property (nonatomic, strong) UISegmentedControl *viewModeSeg;
@property (nonatomic, strong) MCGlassButton *gfxTopBtn;
@property (nonatomic, strong) MCGlassButton *toolsTopBtn;

// Hero Spotlight Stage (Carousel Mode)
@property (nonatomic, strong) UILayoutGuide *heroSpaceGuide;
@property (nonatomic, strong) NSLayoutConstraint *heroGuideTopConstraint;
@property (nonatomic, strong) NSLayoutConstraint *heroGuideBottomConstraint;
@property (nonatomic, strong) UIView *heroStage;
@property (nonatomic, strong) UIStackView *heroOuterStack;
@property (nonatomic, strong) UIStackView *heroLeftWrap;
@property (nonatomic, strong) UIStackView *heroInfoStack;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *heroBtnHeightConstraints;
@property (nonatomic, strong) UIView *heroIconFrame;
@property (nonatomic, strong) UIImageView *heroIconView;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *heroSquareIconInsets;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *heroWideIconInsets;
@property (nonatomic, strong) NSLayoutConstraint *heroIconWidthConstraint;
@property (nonatomic, strong) NSLayoutConstraint *heroIconHeightConstraint;
@property (nonatomic, strong) UILabel *heroTitleLabel;
@property (nonatomic, strong) MCStatusChipView *heroStatusChip;
@property (nonatomic, strong) MCStatusChipView *heroMetaChip;
@property (nonatomic, strong) MCGlassButton *heroPlayBtn;
@property (nonatomic, strong) MCGlassButton *heroGfxBtn;
@property (nonatomic, strong) MCGlassButton *heroMoreBtn;

// Right-Side Engine Summary Card
@property (nonatomic, strong) MCGlassSurfaceView *engineSummaryCard;
@property (nonatomic, strong) UILabel *engHdrLabel;
@property (nonatomic, strong) UILabel *engUpscaleTitle;
@property (nonatomic, strong) UILabel *engPacingTitle;
@property (nonatomic, strong) UILabel *engHdrTitle;
@property (nonatomic, strong) UILabel *engMirrorTitle;
@property (nonatomic, strong) UILabel *engHudTitle;
@property (nonatomic, strong) UILabel *engUpscaleValue;
@property (nonatomic, strong) UILabel *engPacingValue;
@property (nonatomic, strong) UILabel *engHdrValue;
@property (nonatomic, strong) UILabel *engMirrorValue;
@property (nonatomic, strong) UILabel *engHudValue;

// Empty Library Onboarding Card
@property (nonatomic, strong) MCGlassSurfaceView *emptyCard;
@property (nonatomic, strong) UILabel *emptyTitleLabel;
@property (nonatomic, strong) UILabel *emptySubLabel;
@property (nonatomic, strong) MCGlassButton *emptyImportBtn;
@property (nonatomic, strong) MCGlassButton *emptyLanBtn;

// Collection View (Carousel + Grid)
@property (nonatomic, strong) UICollectionView *collectionView;
@property (nonatomic, strong) UICollectionViewFlowLayout *flowLayout;
@property (nonatomic, strong) NSLayoutConstraint *carouselHeightConstraint;
@property (nonatomic, strong) NSLayoutConstraint *gridTopConstraint;
@property (nonatomic, strong) NSLayoutConstraint *cvBottomConstraint;
@property (nonatomic) NSInteger gridColumnCount;

// Bottom Floating Dock
@property (nonatomic, strong) MCGlassSurfaceView *bottomDock;
@property (nonatomic, strong) NSLayoutConstraint *dockBottomConstraint;
@property (nonatomic, strong) NSLayoutConstraint *dockHeightConstraint;
@property (nonatomic, strong) MCStatusChipView *dockCertChip;
@property (nonatomic, strong) UILabel *dockHintLabel;

// Data & 3-Zone Focus State
@property (nonatomic, strong) NSMutableArray<MCGameEntry *> *games;
@property (nonatomic, copy) NSString *hostTeam;
@property (nonatomic, copy) NSString *hostAppId;
@property (nonatomic) BOOL hasCert;
@property (nonatomic) MCPickerMode pickerMode;
@property (nonatomic) MCLibraryViewMode viewMode;
@property (nonatomic) MCFocusZone focusZone;
@property (nonatomic) NSInteger topBarFocusIndex;
@property (nonatomic) NSInteger heroFocusIndex;
@property (nonatomic) NSInteger selectedIndex;
@property (nonatomic) CGSize lastLayoutSize;
@property (nonatomic) CGSize lastSafeLayoutSize;
@end

@implementation MCLibraryViewController

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

- (BOOL)canBecomeFirstResponder {
    return YES;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.controllerUserInteractionEnabled = NO;
    self.view.backgroundColor = [UIColor colorWithRed:0.03 green:0.04 blue:0.06 alpha:1.0];
    self.games = [NSMutableArray new];
    self.focusZone = MCFocusZoneGameShelf;
    self.gridColumnCount = 3;

    char teamBuf[64] = "", appIdBuf[512] = "";
    if (mc_read_profile_team(NSBundle.mainBundle.bundlePath.fileSystemRepresentation, teamBuf, sizeof teamBuf) == 0) {
        self.hostTeam = @(teamBuf);
    }
    if (mc_read_profile_appid(NSBundle.mainBundle.bundlePath.fileSystemRepresentation, appIdBuf, sizeof appIdBuf) == 0) {
        self.hostAppId = @(appIdBuf);
    }
    if (!self.hostAppId.length && self.hostTeam.length && NSBundle.mainBundle.bundleIdentifier.length) {
        self.hostAppId = [NSString stringWithFormat:@"%@.%@", self.hostTeam, NSBundle.mainBundle.bundleIdentifier];
    }

    NSString *savedMode = [NSUserDefaults.standardUserDefaults stringForKey:@"MCLibraryViewMode"];
    self.viewMode = [savedMode isEqualToString:@"grid"] ? MCLibraryViewModeGrid : MCLibraryViewModeCarousel;

    [self setupBackdrop];
    [self setupTopBar];
    [self setupBottomDock];
    [self setupCollectionView];
    [self setupHeroStage];
    [self setupEmptyStateCard];
    [self applyViewModeLayoutAnimated:NO];

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    mc_selfsign_set_zh(MCIsChineseUI() ? 1 : 0);
    [nc addObserver:self selector:@selector(onLibraryAsyncUpdate:) name:MCLanServerDidImportNotification object:nil];
    [nc addObserver:self selector:@selector(onStatusAsyncUpdate:) name:MCLanServerStateDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(onStatusAsyncUpdate:) name:MCCloudSyncDidUpdateNotification object:nil];
    [nc addObserver:self selector:@selector(onStatusAsyncUpdate:) name:@"SHIMDisplaySnapshotDidChangeNotification" object:nil];
    [nc addObserver:self selector:@selector(onLanguageDidChange:) name:MCAppLanguageDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(onControllerDidChange:) name:MCInputDeviceStateDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(onControllerDidChange:) name:GCControllerDidConnectNotification object:nil];
    [nc addObserver:self selector:@selector(onControllerDidChange:) name:GCControllerDidDisconnectNotification object:nil];

    [NSFileManager.defaultManager createDirectoryAtPath:MCGamesDir() withIntermediateDirectories:YES attributes:nil error:nil];
    [[MCGamepadNavigator shared] start];
    [self reloadLibrary];
}

#pragma mark - UI Construction

- (void)setupBackdrop {
    UIView *bgHost = [UIView new];
    bgHost.translatesAutoresizingMaskIntoConstraints = NO;
    bgHost.userInteractionEnabled = NO;
    [self.view addSubview:bgHost];
    [NSLayoutConstraint activateConstraints:@[
        [bgHost.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [bgHost.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [bgHost.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [bgHost.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];

    CAGradientLayer *baseGrad = [CAGradientLayer layer];
    baseGrad.colors = @[
        (id)[UIColor colorWithRed:0.03 green:0.04 blue:0.06 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:0.055 green:0.070 blue:0.105 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:0.025 green:0.032 blue:0.048 alpha:1.0].CGColor,
    ];
    baseGrad.locations = @[@0.0, @0.48, @1.0];
    [bgHost.layer addSublayer:baseGrad];
    self.backdropBaseLayer = baseGrad;

    CAGradientLayer *g1 = [CAGradientLayer layer];
    g1.type = kCAGradientLayerRadial;
    g1.startPoint = CGPointMake(0.22, 0.24);
    g1.endPoint = CGPointMake(0.85, 0.88);
    g1.locations = @[@0.0, @0.55, @1.0];
    [bgHost.layer addSublayer:g1];
    self.glowPrimaryLayer = g1;

    CAGradientLayer *g2 = [CAGradientLayer layer];
    g2.type = kCAGradientLayerRadial;
    g2.startPoint = CGPointMake(0.86, 0.78);
    g2.endPoint = CGPointMake(0.30, 0.26);
    g2.locations = @[@0.0, @0.60, @1.0];
    [bgHost.layer addSublayer:g2];
    self.glowSecondaryLayer = g2;

    UIImageView *bgIv = [UIImageView new];
    bgIv.translatesAutoresizingMaskIntoConstraints = NO;
    bgIv.contentMode = UIViewContentModeScaleAspectFill;
    bgIv.clipsToBounds = YES;
    bgIv.alpha = 0.42;
    bgIv.hidden = YES;
    bgIv.userInteractionEnabled = NO;
    [self.view addSubview:bgIv];
    [NSLayoutConstraint activateConstraints:@[
        [bgIv.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [bgIv.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [bgIv.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [bgIv.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];
    self.wideBackdropImageView = bgIv;

    if (!UIAccessibilityIsReduceTransparencyEnabled()) {
        UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
        blur.translatesAutoresizingMaskIntoConstraints = NO;
        blur.alpha = 0.85;
        blur.hidden = YES;
        blur.userInteractionEnabled = NO;
        [self.view addSubview:blur];
        [NSLayoutConstraint activateConstraints:@[
            [blur.topAnchor constraintEqualToAnchor:self.view.topAnchor],
            [blur.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
            [blur.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
            [blur.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        ]];
        self.wideBackdropBlurView = blur;
    }

    [self applyAmbientAccentColor:[UIColor colorWithRed:0.20 green:0.84 blue:0.78 alpha:1.0]];
}

- (void)applyAmbientAccentColor:(UIColor *)accent {
    UIColor *c = accent ?: [UIColor colorWithRed:0.20 green:0.84 blue:0.78 alpha:1.0];
    self.glowPrimaryLayer.colors = @[
        (id)[c colorWithAlphaComponent:0.28].CGColor,
        (id)[c colorWithAlphaComponent:0.08].CGColor,
        (id)[UIColor clearColor].CGColor,
    ];
    self.glowSecondaryLayer.colors = @[
        (id)[c colorWithAlphaComponent:0.14].CGColor,
        (id)[c colorWithAlphaComponent:0.03].CGColor,
        (id)[UIColor clearColor].CGColor,
    ];
}

- (void)setupTopBar {
    MCGlassSurfaceView *bar = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemUltraThinMaterialDark
                                                               cornerRadius:26];
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:bar];
    self.topBar = bar;

    UILayoutGuide *sg = self.view.safeAreaLayoutGuide;
    self.topBarTopConstraint = [bar.topAnchor constraintEqualToAnchor:sg.topAnchor constant:10];
    self.topBarHeightConstraint = [bar.heightAnchor constraintEqualToConstant:52];
    [NSLayoutConstraint activateConstraints:@[
        self.topBarTopConstraint,
        [bar.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:16],
        [bar.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-16],
        self.topBarHeightConstraint,
    ]];

    UIImageView *emblem = [UIImageView new];
    emblem.translatesAutoresizingMaskIntoConstraints = NO;
    UIImage *brandImg = [UIImage imageNamed:@"AppIcon60x60@2x.png"];
    if (brandImg) {
        emblem.image = brandImg;
        emblem.contentMode = UIViewContentModeScaleAspectFill;
        emblem.clipsToBounds = YES;
        MCApplyContinuousRadius(emblem, 7);
        emblem.layer.borderWidth = 0.5;
        emblem.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
        [NSLayoutConstraint activateConstraints:@[
            [emblem.widthAnchor constraintEqualToConstant:26],
            [emblem.heightAnchor constraintEqualToConstant:26],
        ]];
    } else {
        UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:19 weight:UIImageSymbolWeightSemibold];
        emblem.image = [[UIImage systemImageNamed:@"macwindow.on.rectangle" withConfiguration:symCfg]
            imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        emblem.tintColor = [UIColor colorWithRed:0.22 green:0.86 blue:0.80 alpha:1.0];
    }

    UILabel *appTitle = [UILabel new];
    appTitle.translatesAutoresizingMaskIntoConstraints = NO;
    appTitle.font = [UIFont systemFontOfSize:17.5 weight:UIFontWeightBold];
    appTitle.textColor = UIColor.whiteColor;
    appTitle.text = @"MatchBox";
    [appTitle setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh forAxis:UILayoutConstraintAxisHorizontal];

    MCStatusChipView *padChip = [[MCStatusChipView alloc] initWithDotColor:[UIColor systemGrayColor]
                                                                symbolName:@"gamecontroller"
                                                                      text:MCLoc(@"触控模式", @"Touch Mode")];
    self.padTopChip = padChip;

    UIStackView *leftGroup = [[UIStackView alloc] initWithArrangedSubviews:@[emblem, appTitle, padChip]];
    leftGroup.axis = UILayoutConstraintAxisHorizontal;
    leftGroup.alignment = UIStackViewAlignmentCenter;
    leftGroup.spacing = 9;
    leftGroup.translatesAutoresizingMaskIntoConstraints = NO;

    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"画廊", @"Gallery"),
        MCLoc(@"网格", @"Grid"),
    ]];
    seg.translatesAutoresizingMaskIntoConstraints = NO;
    seg.selectedSegmentIndex = (self.viewMode == MCLibraryViewModeGrid) ? 1 : 0;
    seg.selectedSegmentTintColor = [UIColor colorWithWhite:1.0 alpha:0.22];
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.80 alpha:1.0],
                                  NSFontAttributeName: [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium]}
                       forState:UIControlStateNormal];
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.whiteColor,
                                  NSFontAttributeName: [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold]}
                       forState:UIControlStateSelected];
    [seg addTarget:self action:@selector(viewModeChanged:) forControlEvents:UIControlEventValueChanged];
    MCApplyContinuousRadius(seg, 10);
    self.viewModeSeg = seg;

    MCGlassButton *gfxBtn = [MCGlassButton buttonWithTitle:MCLoc(@"控制中心", @"Control Center") symbolName:@"slider.horizontal.3" style:MCGlassButtonStyleGlass];
    [gfxBtn addTarget:self action:@selector(openGraphicsSettings) forControlEvents:UIControlEventTouchUpInside];
    self.gfxTopBtn = gfxBtn;

    MCGlassButton *toolsBtn = [MCGlassButton buttonWithTitle:MCLoc(@"游戏与工具", @"Library & Tools") symbolName:@"square.grid.2x2" style:MCGlassButtonStyleGlass];
    [toolsBtn addTarget:self action:@selector(openQuickToolsMenu) forControlEvents:UIControlEventTouchUpInside];
    self.toolsTopBtn = toolsBtn;

    UIStackView *rightGroup = [[UIStackView alloc] initWithArrangedSubviews:@[gfxBtn, toolsBtn]];
    rightGroup.axis = UILayoutConstraintAxisHorizontal;
    rightGroup.alignment = UIStackViewAlignmentCenter;
    rightGroup.spacing = 8;
    rightGroup.translatesAutoresizingMaskIntoConstraints = NO;

    UIView *c = bar.contentContainer;
    [c addSubview:leftGroup];
    [c addSubview:seg];
    [c addSubview:rightGroup];

    NSLayoutConstraint *segCenter = [seg.centerXAnchor constraintEqualToAnchor:c.centerXAnchor];
    segCenter.priority = 750;
    [NSLayoutConstraint activateConstraints:@[
        [leftGroup.leadingAnchor constraintEqualToAnchor:c.leadingAnchor constant:14],
        [leftGroup.centerYAnchor constraintEqualToAnchor:c.centerYAnchor],
        [rightGroup.trailingAnchor constraintEqualToAnchor:c.trailingAnchor constant:-10],
        [rightGroup.centerYAnchor constraintEqualToAnchor:c.centerYAnchor],
        [seg.centerYAnchor constraintEqualToAnchor:c.centerYAnchor],
        segCenter,
        [seg.leadingAnchor constraintGreaterThanOrEqualToAnchor:leftGroup.trailingAnchor constant:10],
        [rightGroup.leadingAnchor constraintGreaterThanOrEqualToAnchor:seg.trailingAnchor constant:10],
        [seg.widthAnchor constraintGreaterThanOrEqualToConstant:112],
    ]];
}

- (void)setupBottomDock {
    MCGlassSurfaceView *dock = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemUltraThinMaterialDark
                                                                cornerRadius:18];
    dock.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:dock];
    self.bottomDock = dock;

    MCStatusChipView *certChip = [[MCStatusChipView alloc] initWithDotColor:[UIColor systemOrangeColor] symbolName:@"key.fill" text:MCLoc(@"导入 .p12 证书", @"Import .p12 Cert")];
    [certChip addTapTarget:self action:@selector(pickCert)];
    self.dockCertChip = certChip;

    UIStackView *leftChips = [[UIStackView alloc] initWithArrangedSubviews:@[certChip]];
    leftChips.axis = UILayoutConstraintAxisHorizontal;
    leftChips.alignment = UIStackViewAlignmentCenter;
    leftChips.spacing = 8;
    leftChips.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *hintLbl = [UILabel new];
    hintLbl.translatesAutoresizingMaskIntoConstraints = NO;
    hintLbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    hintLbl.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    hintLbl.textAlignment = NSTextAlignmentRight;
    hintLbl.lineBreakMode = NSLineBreakByTruncatingHead;
    [hintLbl setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    hintLbl.text = MCLoc(@"←→ 选游 · ↑↓ 切区 · Enter 启动 · G 控制中心 · X 游戏与工具 · Tab 视图",
                         @"←→ Select · ↑↓ Zone · Enter Launch · G Control Center · X Tools · Tab View");
    self.dockHintLabel = hintLbl;

    UIView *dc = dock.contentContainer;
    [dc addSubview:leftChips];
    [dc addSubview:hintLbl];

    UILayoutGuide *sg = self.view.safeAreaLayoutGuide;
    self.dockBottomConstraint = [dock.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor constant:-10];
    self.dockHeightConstraint = [dock.heightAnchor constraintEqualToConstant:40];
    [NSLayoutConstraint activateConstraints:@[
        [dock.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:16],
        [dock.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-16],
        self.dockBottomConstraint,
        self.dockHeightConstraint,
        [leftChips.leadingAnchor constraintEqualToAnchor:dc.leadingAnchor constant:10],
        [leftChips.centerYAnchor constraintEqualToAnchor:dc.centerYAnchor],
        [hintLbl.trailingAnchor constraintEqualToAnchor:dc.trailingAnchor constant:-14],
        [hintLbl.centerYAnchor constraintEqualToAnchor:dc.centerYAnchor],
        [hintLbl.leadingAnchor constraintGreaterThanOrEqualToAnchor:leftChips.trailingAnchor constant:12],
    ]];
}

- (void)setupCollectionView {
    UICollectionViewFlowLayout *fl = [UICollectionViewFlowLayout new];
    fl.scrollDirection = UICollectionViewScrollDirectionHorizontal;
    fl.minimumLineSpacing = 20;
    fl.minimumInteritemSpacing = 16;
    self.flowLayout = fl;

    UICollectionView *cv = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:fl];
    cv.translatesAutoresizingMaskIntoConstraints = NO;
    cv.backgroundColor = UIColor.clearColor;
    cv.showsHorizontalScrollIndicator = NO;
    cv.showsVerticalScrollIndicator = YES;
    cv.alwaysBounceHorizontal = YES;
    cv.decelerationRate = UIScrollViewDecelerationRateFast;
    cv.clipsToBounds = YES;
    cv.dataSource = self;
    cv.delegate = self;
    [cv registerClass:MCGameCoverCardCell.class forCellWithReuseIdentifier:@"card"];
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleCardLongPress:)];
    [cv addGestureRecognizer:lp];
    [self.view addSubview:cv];
    self.collectionView = cv;

    UILayoutGuide *sg = self.view.safeAreaLayoutGuide;
    self.carouselHeightConstraint = [cv.heightAnchor constraintEqualToConstant:268];
    self.carouselHeightConstraint.priority = 999;
    self.gridTopConstraint = [cv.topAnchor constraintEqualToAnchor:self.topBar.bottomAnchor constant:14];
    self.cvBottomConstraint = [cv.bottomAnchor constraintEqualToAnchor:self.bottomDock.topAnchor constant:-12];

    [NSLayoutConstraint activateConstraints:@[
        [cv.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor],
        [cv.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor],
        self.cvBottomConstraint,
    ]];
}

- (UIView *)makeEngineMetricRowWithTitle:(NSString *)title titleLabelOut:(UILabel * __strong *)outTitle valueLabelOut:(UILabel * __strong *)outLbl {
    UILabel *k = [UILabel new];
    k.text = title;
    k.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    k.textColor = [UIColor colorWithWhite:0.64 alpha:1.0];
    if (outTitle) *outTitle = k;

    UILabel *v = [UILabel new];
    v.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightSemibold];
    v.textColor = [UIColor colorWithWhite:0.94 alpha:1.0];
    v.textAlignment = NSTextAlignmentRight;
    v.lineBreakMode = NSLineBreakByTruncatingTail;
    *outLbl = v;

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[k, v]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 8;
    return row;
}

- (void)setupHeroStage {
    UILayoutGuide *heroGuide = [UILayoutGuide new];
    [self.view addLayoutGuide:heroGuide];
    self.heroSpaceGuide = heroGuide;

    UILayoutGuide *sg = self.view.safeAreaLayoutGuide;
    self.heroGuideTopConstraint = [heroGuide.topAnchor constraintEqualToAnchor:self.topBar.bottomAnchor constant:10];
    self.heroGuideBottomConstraint = [heroGuide.bottomAnchor constraintEqualToAnchor:self.collectionView.topAnchor constant:-8];
    [NSLayoutConstraint activateConstraints:@[
        self.heroGuideTopConstraint,
        self.heroGuideBottomConstraint,
        [heroGuide.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:24],
        [heroGuide.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-24],
    ]];

    UIView *stage = [UIView new];
    stage.translatesAutoresizingMaskIntoConstraints = NO;
    stage.clipsToBounds = YES;
    [self.view addSubview:stage];
    self.heroStage = stage;

    UIView *iconFrame = [UIView new];
    iconFrame.translatesAutoresizingMaskIntoConstraints = NO;
    iconFrame.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.13 alpha:0.96];
    MCApplyContinuousRadius(iconFrame, 30);
    iconFrame.layer.borderWidth = 1.0;
    iconFrame.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.20].CGColor;
    iconFrame.layer.shadowColor = UIColor.blackColor.CGColor;
    iconFrame.layer.shadowOpacity = 0.50;
    iconFrame.layer.shadowRadius = 24;
    iconFrame.layer.shadowOffset = CGSizeMake(0, 12);
    self.heroIconFrame = iconFrame;

    UIImageView *iconIv = [UIImageView new];
    iconIv.translatesAutoresizingMaskIntoConstraints = NO;
    iconIv.contentMode = UIViewContentModeScaleAspectFit;
    iconIv.clipsToBounds = YES;
    MCApplyContinuousRadius(iconIv, 20);
    [iconFrame addSubview:iconIv];
    self.heroIconView = iconIv;

    self.heroSquareIconInsets = @[
        [iconIv.topAnchor constraintEqualToAnchor:iconFrame.topAnchor constant:12],
        [iconIv.bottomAnchor constraintEqualToAnchor:iconFrame.bottomAnchor constant:-12],
        [iconIv.leadingAnchor constraintEqualToAnchor:iconFrame.leadingAnchor constant:12],
        [iconIv.trailingAnchor constraintEqualToAnchor:iconFrame.trailingAnchor constant:-12],
    ];
    self.heroWideIconInsets = @[
        [iconIv.topAnchor constraintEqualToAnchor:iconFrame.topAnchor],
        [iconIv.bottomAnchor constraintEqualToAnchor:iconFrame.bottomAnchor],
        [iconIv.leadingAnchor constraintEqualToAnchor:iconFrame.leadingAnchor],
        [iconIv.trailingAnchor constraintEqualToAnchor:iconFrame.trailingAnchor],
    ];
    [NSLayoutConstraint activateConstraints:self.heroSquareIconInsets];

    self.heroIconWidthConstraint = [iconFrame.widthAnchor constraintEqualToConstant:148];
    self.heroIconHeightConstraint = [iconFrame.heightAnchor constraintEqualToConstant:148];
    [NSLayoutConstraint activateConstraints:@[self.heroIconWidthConstraint, self.heroIconHeightConstraint]];

    UILabel *titleLbl = [UILabel new];
    titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
    titleLbl.font = [UIFont systemFontOfSize:34 weight:UIFontWeightBold];
    titleLbl.textColor = UIColor.whiteColor;
    titleLbl.numberOfLines = 1;
    titleLbl.lineBreakMode = NSLineBreakByTruncatingTail;
    self.heroTitleLabel = titleLbl;

    MCStatusChipView *stChip = [[MCStatusChipView alloc] initWithDotColor:[UIColor systemGreenColor] symbolName:nil text:MCLoc(@"就绪", @"Ready")];
    MCStatusChipView *metaChip = [[MCStatusChipView alloc] initWithDotColor:nil symbolName:@"cpu" text:@"ARM64"];
    self.heroStatusChip = stChip;
    self.heroMetaChip = metaChip;

    UIStackView *chipRow = [[UIStackView alloc] initWithArrangedSubviews:@[stChip, metaChip]];
    chipRow.axis = UILayoutConstraintAxisHorizontal;
    chipRow.alignment = UIStackViewAlignmentCenter;
    chipRow.spacing = 8;

    MCGlassButton *playBtn = [MCGlassButton buttonWithTitle:MCLoc(@"立即启动", @"Play Now") symbolName:@"play.fill" style:MCGlassButtonStylePrimary];
    [playBtn addTarget:self action:@selector(launchSelectedGame) forControlEvents:UIControlEventTouchUpInside];
    self.heroPlayBtn = playBtn;

    MCGlassButton *gBtn = [MCGlassButton buttonWithTitle:MCLoc(@"控制中心", @"Control Center") symbolName:@"slider.horizontal.3" style:MCGlassButtonStyleGlass];
    [gBtn addTarget:self action:@selector(openGraphicsSettings) forControlEvents:UIControlEventTouchUpInside];
    self.heroGfxBtn = gBtn;

    MCGlassButton *moreBtn = [MCGlassButton buttonWithTitle:MCLoc(@"更多", @"More") symbolName:@"ellipsis" style:MCGlassButtonStyleGlass];
    [moreBtn addTarget:self action:@selector(openSelectedGameMenu) forControlEvents:UIControlEventTouchUpInside];
    self.heroMoreBtn = moreBtn;

    UIStackView *ctaRow = [[UIStackView alloc] initWithArrangedSubviews:@[playBtn, gBtn, moreBtn]];
    ctaRow.axis = UILayoutConstraintAxisHorizontal;
    ctaRow.alignment = UIStackViewAlignmentCenter;
    ctaRow.spacing = 10;

    UIStackView *heroInfoCol = [[UIStackView alloc] initWithArrangedSubviews:@[titleLbl, chipRow, ctaRow]];
    heroInfoCol.axis = UILayoutConstraintAxisVertical;
    heroInfoCol.alignment = UIStackViewAlignmentLeading;
    heroInfoCol.spacing = 11;
    self.heroInfoStack = heroInfoCol;

    UIStackView *leftWrap = [[UIStackView alloc] initWithArrangedSubviews:@[iconFrame, heroInfoCol]];
    leftWrap.axis = UILayoutConstraintAxisHorizontal;
    leftWrap.alignment = UIStackViewAlignmentCenter;
    leftWrap.spacing = 22;
    self.heroLeftWrap = leftWrap;

    // Right column: compact Live Container & Engine Summary Card
    MCGlassSurfaceView *engCard = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemUltraThinMaterialDark
                                                                   cornerRadius:20];
    engCard.translatesAutoresizingMaskIntoConstraints = NO;
    [engCard.widthAnchor constraintEqualToConstant:288].active = YES;
    UITapGestureRecognizer *engTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(openGraphicsSettings)];
    [engCard addGestureRecognizer:engTap];
    self.engineSummaryCard = engCard;

    UILabel *engHdr = [UILabel new];
    engHdr.text = MCLoc(@"图形与容器引擎", @"Graphics & Container Engine");
    engHdr.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
    engHdr.textColor = [UIColor colorWithRed:0.46 green:0.92 blue:0.90 alpha:1.0];
    self.engHdrLabel = engHdr;

    UILabel *uTit = nil, *pTit = nil, *hdrTit = nil, *mirTit = nil, *hTit = nil;
    UILabel *uVal = nil, *pVal = nil, *hdrVal = nil, *mirVal = nil, *hVal = nil;
    UIView *r1 = [self makeEngineMetricRowWithTitle:MCLoc(@"超分锐化", @"Scale & RCAS") titleLabelOut:&uTit valueLabelOut:&uVal];
    UIView *r2 = [self makeEngineMetricRowWithTitle:MCLoc(@"锁帧插帧", @"Cap & FG") titleLabelOut:&pTit valueLabelOut:&pVal];
    UIView *rHdr = [self makeEngineMetricRowWithTitle:MCLoc(@"自动 HDR", @"Auto HDR") titleLabelOut:&hdrTit valueLabelOut:&hdrVal];
    UIView *rMir = [self makeEngineMetricRowWithTitle:MCLoc(@"外屏输出", @"External") titleLabelOut:&mirTit valueLabelOut:&mirVal];
    UIView *r3 = [self makeEngineMetricRowWithTitle:MCLoc(@"实时 HUD", @"PerfHUD") titleLabelOut:&hTit valueLabelOut:&hVal];
    self.engUpscaleTitle = uTit;
    self.engPacingTitle = pTit;
    self.engHdrTitle = hdrTit;
    self.engMirrorTitle = mirTit;
    self.engHudTitle = hTit;
    self.engUpscaleValue = uVal;
    self.engPacingValue = pVal;
    self.engHdrValue = hdrVal;
    self.engMirrorValue = mirVal;
    self.engHudValue = hVal;

    UIStackView *engRows = [[UIStackView alloc] initWithArrangedSubviews:@[engHdr, r1, r2, rHdr, rMir, r3]];
    engRows.axis = UILayoutConstraintAxisVertical;
    engRows.spacing = 5;
    engRows.translatesAutoresizingMaskIntoConstraints = NO;
    [engCard.contentContainer addSubview:engRows];
    [NSLayoutConstraint activateConstraints:@[
        [engRows.topAnchor constraintEqualToAnchor:engCard.contentContainer.topAnchor constant:11],
        [engRows.bottomAnchor constraintEqualToAnchor:engCard.contentContainer.bottomAnchor constant:-11],
        [engRows.leadingAnchor constraintEqualToAnchor:engCard.contentContainer.leadingAnchor constant:16],
        [engRows.trailingAnchor constraintEqualToAnchor:engCard.contentContainer.trailingAnchor constant:-16],
    ]];

    UIStackView *outerStack = [[UIStackView alloc] initWithArrangedSubviews:@[leftWrap, engCard]];
    outerStack.axis = UILayoutConstraintAxisHorizontal;
    outerStack.alignment = UIStackViewAlignmentCenter;
    outerStack.distribution = UIStackViewDistributionFill;
    outerStack.spacing = 24;
    outerStack.translatesAutoresizingMaskIntoConstraints = NO;
    [stage addSubview:outerStack];
    self.heroOuterStack = outerStack;

    NSLayoutConstraint *stageCenterY = [stage.centerYAnchor constraintEqualToAnchor:heroGuide.centerYAnchor];
    stageCenterY.priority = 750;
    NSLayoutConstraint *playH = [playBtn.heightAnchor constraintEqualToConstant:42];
    NSLayoutConstraint *gH = [gBtn.heightAnchor constraintEqualToConstant:42];
    NSLayoutConstraint *moreH = [moreBtn.heightAnchor constraintEqualToConstant:42];
    self.heroBtnHeightConstraints = @[playH, gH, moreH];
    [NSLayoutConstraint activateConstraints:@[
        [stage.leadingAnchor constraintEqualToAnchor:heroGuide.leadingAnchor],
        [stage.trailingAnchor constraintEqualToAnchor:heroGuide.trailingAnchor],
        [stage.topAnchor constraintGreaterThanOrEqualToAnchor:heroGuide.topAnchor],
        [stage.bottomAnchor constraintLessThanOrEqualToAnchor:heroGuide.bottomAnchor],
        stageCenterY,
        [outerStack.topAnchor constraintEqualToAnchor:stage.topAnchor],
        [outerStack.bottomAnchor constraintEqualToAnchor:stage.bottomAnchor],
        [outerStack.leadingAnchor constraintEqualToAnchor:stage.leadingAnchor],
        [outerStack.trailingAnchor constraintEqualToAnchor:stage.trailingAnchor],
        playH,
        gH,
        moreH,
    ]];
}

- (void)setupEmptyStateCard {
    MCGlassSurfaceView *card = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemUltraThinMaterialDark
                                                                cornerRadius:24];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.hidden = YES;
    [self.view addSubview:card];
    self.emptyCard = card;

    UIImageView *iv = [UIImageView new];
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:32 weight:UIImageSymbolWeightMedium];
    iv.image = [[UIImage systemImageNamed:@"square.stack.3d.up.fill" withConfiguration:cfg]
        imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    iv.tintColor = [UIColor colorWithRed:0.22 green:0.86 blue:0.80 alpha:1.0];

    UILabel *t = [UILabel new];
    t.text = MCLoc(@"欢迎使用 MatchBox", @"Welcome to MatchBox");
    t.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
    t.textColor = UIColor.whiteColor;
    self.emptyTitleLabel = t;

    UILabel *sub = [UILabel new];
    sub.text = MCLoc(@"从电脑或文件 App 导入经过打包的 macOS 原生 ARM64 游戏，即可在 iPad / iPhone 上直接运行。",
                     @"Import packed native ARM64 macOS games from Files or via LAN Companion to run directly on iPad / iPhone.");
    sub.font = [UIFont systemFontOfSize:13.5];
    sub.textColor = [UIColor colorWithWhite:0.74 alpha:1.0];
    sub.numberOfLines = 0;
    sub.textAlignment = NSTextAlignmentCenter;
    self.emptySubLabel = sub;

    MCGlassButton *imp = [MCGlassButton buttonWithTitle:MCLoc(@"导入第一个游戏", @"Import First Game") symbolName:@"plus.circle.fill" style:MCGlassButtonStylePrimary];
    [imp addTarget:self action:@selector(pickGame) forControlEvents:UIControlEventTouchUpInside];
    self.emptyImportBtn = imp;

    MCGlassButton *lan = [MCGlassButton buttonWithTitle:MCLoc(@"开启局域网伴侣", @"Start LAN Companion") symbolName:@"wifi" style:MCGlassButtonStyleGlass];
    [lan addTarget:self action:@selector(openLanCompanion) forControlEvents:UIControlEventTouchUpInside];
    self.emptyLanBtn = lan;

    UIStackView *btns = [[UIStackView alloc] initWithArrangedSubviews:@[imp, lan]];
    btns.axis = UILayoutConstraintAxisHorizontal;
    btns.spacing = 12;

    UIStackView *st = [[UIStackView alloc] initWithArrangedSubviews:@[iv, t, sub, btns]];
    st.axis = UILayoutConstraintAxisVertical;
    st.alignment = UIStackViewAlignmentCenter;
    st.spacing = 10;
    st.translatesAutoresizingMaskIntoConstraints = NO;
    [card.contentContainer addSubview:st];

    NSLayoutConstraint *centerY = [card.centerYAnchor constraintEqualToAnchor:self.heroSpaceGuide.centerYAnchor];
    centerY.priority = UILayoutPriorityDefaultHigh;

    [NSLayoutConstraint activateConstraints:@[
        [st.topAnchor constraintEqualToAnchor:card.contentContainer.topAnchor constant:16],
        [st.bottomAnchor constraintEqualToAnchor:card.contentContainer.bottomAnchor constant:-16],
        [st.leadingAnchor constraintEqualToAnchor:card.contentContainer.leadingAnchor constant:24],
        [st.trailingAnchor constraintEqualToAnchor:card.contentContainer.trailingAnchor constant:-24],
        [card.centerXAnchor constraintEqualToAnchor:self.heroSpaceGuide.centerXAnchor],
        centerY,
        [card.topAnchor constraintGreaterThanOrEqualToAnchor:self.topBar.bottomAnchor constant:10],
        [card.bottomAnchor constraintLessThanOrEqualToAnchor:self.bottomDock.topAnchor constant:-10],
        [card.widthAnchor constraintLessThanOrEqualToConstant:460],
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.heroSpaceGuide.leadingAnchor],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:self.heroSpaceGuide.trailingAnchor],
    ]];
}

#pragma mark - Layout & View Mode

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.backdropBaseLayer.frame = self.view.bounds;
    self.glowPrimaryLayer.frame = self.view.bounds;
    self.glowSecondaryLayer.frame = self.view.bounds;

    CGSize boundsSz = self.view.bounds.size;
    CGSize safeSz = self.view.safeAreaLayoutGuide.layoutFrame.size;
    if (safeSz.width < 100.0 || safeSz.height < 100.0) safeSz = boundsSz;

    BOOL phoneLandscape = (safeSz.height < 500.0);
    BOOL compactH = (safeSz.height < 680.0);
    BOOL compactW = (safeSz.width < 640.0);

    self.topBarTopConstraint.constant = phoneLandscape ? 4.0 : 10.0;
    self.topBarHeightConstraint.constant = phoneLandscape ? 42.0 : 52.0;
    self.dockBottomConstraint.constant = phoneLandscape ? -4.0 : -10.0;
    self.dockHeightConstraint.constant = phoneLandscape ? 32.0 : 40.0;
    self.heroGuideTopConstraint.constant = phoneLandscape ? 6.0 : 10.0;
    self.heroGuideBottomConstraint.constant = phoneLandscape ? -4.0 : -8.0;
    self.cvBottomConstraint.constant = phoneLandscape ? -6.0 : -12.0;

    [self.gfxTopBtn setTitleText:(compactW ? nil : MCLoc(@"控制中心", @"Control Center")) symbolName:@"slider.horizontal.3"];
    [self.toolsTopBtn setTitleText:(compactW ? nil : MCLoc(@"游戏与工具", @"Library & Tools")) symbolName:@"square.grid.2x2"];
    self.padTopChip.hidden = compactW || (safeSz.width < 820.0);
    self.dockHintLabel.hidden = (safeSz.width < 640.0);
    self.dockHintLabel.font = [UIFont systemFontOfSize:(phoneLandscape ? 10.5 : 11.5) weight:UIFontWeightMedium];

    self.engineSummaryCard.hidden = (safeSz.width < 840.0 || safeSz.height < 520.0);
    self.collectionView.hidden = phoneLandscape && (self.viewMode == MCLibraryViewModeCarousel) && (self.games.count == 0);
    CGFloat iconSide = phoneLandscape ? 82.0 : (compactH ? 112.0 : 148.0);
    self.heroIconWidthConstraint.constant = iconSide;
    self.heroIconHeightConstraint.constant = iconSide;
    MCApplyContinuousRadius(self.heroIconFrame, phoneLandscape ? 18.0 : 30.0);
    self.heroTitleLabel.font = [UIFont systemFontOfSize:(phoneLandscape ? 21.0 : (compactH ? 26.0 : 34.0)) weight:UIFontWeightBold];
    self.heroInfoStack.spacing = phoneLandscape ? 5.0 : 11.0;
    self.heroLeftWrap.spacing = phoneLandscape ? 14.0 : 22.0;
    CGFloat btnH = phoneLandscape ? 34.0 : 42.0;
    for (NSLayoutConstraint *hc in self.heroBtnHeightConstraints) {
        hc.constant = btnH;
    }

    if (!CGSizeEqualToSize(self.lastLayoutSize, boundsSz) || !CGSizeEqualToSize(self.lastSafeLayoutSize, safeSz)) {
        self.lastLayoutSize = boundsSz;
        self.lastSafeLayoutSize = safeSz;
        [self updateCollectionLayoutMetrics];
    }
}

- (void)updateCollectionLayoutMetrics {
    CGSize safeSz = self.view.safeAreaLayoutGuide.layoutFrame.size;
    if (safeSz.width < 100.0 || safeSz.height < 100.0) safeSz = self.view.bounds.size;
    CGSize bounds = self.collectionView.bounds.size;
    if (bounds.width < 100.0) bounds = safeSz;

    BOOL phoneLandscape = (safeSz.height < 500.0);
    BOOL compactH = (safeSz.height < 680.0);

    if (self.viewMode == MCLibraryViewModeCarousel) {
        CGFloat insetV = phoneLandscape ? 8.0 : 11.0;
        CGFloat insetH = phoneLandscape ? 20.0 : 28.0;
        CGFloat cardH;
        if (phoneLandscape) {
            CGFloat maxCarouselH = MAX(142.0, floor(safeSz.height - 210.0));
            cardH = MAX(124.0, floor(MIN(166.0, maxCarouselH - 2.0 * insetV - 2.0)));
        } else {
            cardH = compactH ? 214.0 : 246.0;
        }
        CGFloat cardW = MAX(104.0, cardH - 50.0); // strict 1:1 artwork top + 50pt footer bar
        self.carouselHeightConstraint.constant = cardH + 2.0 * insetV + 2.0;
        self.flowLayout.scrollDirection = UICollectionViewScrollDirectionHorizontal;
        self.flowLayout.itemSize = CGSizeMake(cardW, cardH);
        self.flowLayout.minimumLineSpacing = phoneLandscape ? 14.0 : 20.0;
        self.flowLayout.sectionInset = UIEdgeInsetsMake(insetV, insetH, insetV, insetH);
        self.collectionView.alwaysBounceHorizontal = YES;
        self.collectionView.alwaysBounceVertical = NO;
    } else {
        CGFloat availW = MAX(260.0, safeSz.width - 36.0);
        NSInteger cols = (availW >= 1020.0) ? 5 : ((availW >= 740.0) ? 4 : ((availW >= 520.0) ? 3 : 2));
        self.gridColumnCount = cols;
        CGFloat gap = phoneLandscape ? 12.0 : 16.0;
        CGFloat cardW = floor((availW - gap * (CGFloat)(cols - 1)) / (CGFloat)cols);
        CGFloat cardH = cardW + 50.0;
        self.flowLayout.scrollDirection = UICollectionViewScrollDirectionVertical;
        self.flowLayout.itemSize = CGSizeMake(cardW, cardH);
        self.flowLayout.minimumLineSpacing = gap;
        self.flowLayout.minimumInteritemSpacing = gap;
        self.flowLayout.sectionInset = UIEdgeInsetsMake(8, 18, 18, 18);
        self.collectionView.alwaysBounceHorizontal = NO;
        self.collectionView.alwaysBounceVertical = YES;
    }
    [self.flowLayout invalidateLayout];
}

- (void)applyViewModeLayoutAnimated:(BOOL)animated {
    BOOL isGrid = (self.viewMode == MCLibraryViewModeGrid);
    self.carouselHeightConstraint.active = !isGrid;
    self.gridTopConstraint.active = isGrid;
    self.heroStage.hidden = isGrid || (self.games.count == 0);
    self.emptyCard.hidden = isGrid || (self.games.count > 0);
    CGSize safeSz = self.view.safeAreaLayoutGuide.layoutFrame.size;
    CGFloat layoutH = safeSz.height >= 100.0 ? safeSz.height : self.view.bounds.size.height;
    self.collectionView.hidden = (!isGrid && self.games.count == 0 && layoutH < 500.0);
    self.viewModeSeg.selectedSegmentIndex = isGrid ? 1 : 0;

    if (isGrid && self.focusZone == MCFocusZoneHeroActions) {
        self.focusZone = MCFocusZoneGameShelf;
    }

    [self updateCollectionLayoutMetrics];
    [self.collectionView reloadData];

    if (animated) {
        MCAnimateSpring(0.30, 0.88, ^{
            [self.view layoutIfNeeded];
        }, ^(__unused BOOL finished) {
            [self refreshAllFocusRingsAnimated:YES];
        });
    } else {
        [self.view layoutIfNeeded];
        [self refreshAllFocusRingsAnimated:NO];
    }
}

- (void)viewModeChanged:(UISegmentedControl *)seg {
    self.viewMode = (seg.selectedSegmentIndex == 1) ? MCLibraryViewModeGrid : MCLibraryViewModeCarousel;
    [NSUserDefaults.standardUserDefaults setObject:(self.viewMode == MCLibraryViewModeGrid ? @"grid" : @"carousel")
                                              forKey:@"MCLibraryViewMode"];
    MCHapticSelection();
    [self applyViewModeLayoutAnimated:YES];
}

#pragma mark - Lifecycle Hooks

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [[MCGamepadNavigator shared] pushTarget:self];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[MCGamepadNavigator shared] popTarget:self];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self becomeFirstResponder];

    NSString *errFile = MCLastErrorPath();
    if ([NSFileManager.defaultManager fileExistsAtPath:errFile]) {
        NSString *msg = [NSString stringWithContentsOfFile:errFile encoding:NSUTF8StringEncoding error:nil];
        [NSFileManager.defaultManager removeItemAtPath:errFile error:nil];
        if (msg.length) [self showAlert:MCLoc(@"上次冷启动失败", @"Previous Cold-Boot Failed") message:msg];
    }

    static BOOL autoLanStarted;
    const char *lanEnv = getenv("MC_AUTO_START_LAN");
    if (lanEnv && strcmp(lanEnv, "1") == 0 && !autoLanStarted) {
        autoLanStarted = YES;
        NSError *lanErr = nil;
        if (!MCLanServerStart(&lanErr)) {
            NSLog(@"MC auto LAN start failed: %@", lanErr);
        }
    }

    static BOOL autoSettingsOpened;
    const char *settingsEnv = getenv("MC_AUTO_OPEN_SETTINGS");
    if (settingsEnv && settingsEnv[0] && !autoSettingsOpened) {
        autoSettingsOpened = YES;
        NSInteger tabIdx = (NSInteger)atoi(settingsEnv);
        if (tabIdx < 0 || tabIdx > 2) tabIdx = 0;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self openGraphicsSettingsAtTab:tabIdx];
        });
    }

    static BOOL autoUpdateChecked;
    if (!autoUpdateChecked) {
        autoUpdateChecked = YES;
        MCCheckUpdatesAsync(NO, nil);
    }

    [self reloadLibrary];

    static BOOL autoRan;
    const char *autoId = getenv("MC_AUTO_LAUNCH");
    if (autoId && autoId[0] && !autoRan) {
        autoRan = YES;
        NSString *want = @(autoId);
        const char *delayEnv = getenv("MC_AUTO_LAUNCH_DELAY");
        double delaySec = delayEnv && delayEnv[0] ? fmax(0.5, atof(delayEnv)) : 0.5;
        for (MCGameEntry *g in self.games) {
            if ([g.gameId isEqualToString:want]) {
                NSLog(@"MC auto-launching %@ in %.1fs", want, delaySec);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [self launchGame:g coldBoot:NO];
                });
                break;
            }
        }
    }
}

- (void)onLibraryAsyncUpdate:(NSNotification *)n { (void)n; [self reloadLibrary]; }
- (void)onStatusAsyncUpdate:(NSNotification *)n { (void)n; [self updateStatusUI]; }
- (void)onControllerDidChange:(NSNotification *)n {
    (void)n;
    [self updateStatusUI];
    [self refreshAllFocusRingsAnimated:YES];
}

- (void)onLanguageDidChange:(NSNotification *)n {
    (void)n;
    mc_selfsign_set_zh(MCIsChineseUI() ? 1 : 0);
    [self applyLocalizedStrings];
    [self.collectionView reloadData];
    [self updateStatusUI];
    [self refreshAllFocusRingsAnimated:NO];
}

- (void)applyLocalizedStrings {
    [self.viewModeSeg setTitle:MCLoc(@"画廊", @"Gallery") forSegmentAtIndex:0];
    [self.viewModeSeg setTitle:MCLoc(@"网格", @"Grid") forSegmentAtIndex:1];
    CGSize safeSz = self.view.safeAreaLayoutGuide.layoutFrame.size;
    BOOL compactW = (safeSz.width > 1.0 && safeSz.width < 640.0);
    [self.gfxTopBtn setTitleText:(compactW ? nil : MCLoc(@"控制中心", @"Control Center")) symbolName:@"slider.horizontal.3"];
    [self.toolsTopBtn setTitleText:(compactW ? nil : MCLoc(@"游戏与工具", @"Library & Tools")) symbolName:@"square.grid.2x2"];
    [self.heroPlayBtn setTitleText:MCLoc(@"立即启动", @"Play Now") symbolName:@"play.fill"];
    [self.heroGfxBtn setTitleText:MCLoc(@"控制中心", @"Control Center") symbolName:@"slider.horizontal.3"];
    [self.heroMoreBtn setTitleText:MCLoc(@"更多", @"More") symbolName:@"ellipsis"];
    self.engHdrLabel.text = MCLoc(@"图形与容器引擎", @"Graphics & Container Engine");
    self.engUpscaleTitle.text = MCLoc(@"超分锐化", @"Scale & RCAS");
    self.engPacingTitle.text = MCLoc(@"锁帧插帧", @"Cap & FG");
    self.engHdrTitle.text = MCLoc(@"自动 HDR", @"Auto HDR");
    self.engMirrorTitle.text = MCLoc(@"外屏输出", @"External");
    self.engHudTitle.text = MCLoc(@"实时 HUD", @"PerfHUD");
    self.emptyTitleLabel.text = MCLoc(@"欢迎使用 MatchBox", @"Welcome to MatchBox");
    self.emptySubLabel.text = MCLoc(@"从电脑或文件 App 导入经过打包的 macOS 原生 ARM64 游戏，即可在 iPad / iPhone 上直接运行。",
                                    @"Import packed native ARM64 macOS games from Files or via LAN Companion to run directly on iPad / iPhone.");
    [self.emptyImportBtn setTitleText:MCLoc(@"导入第一个游戏", @"Import First Game") symbolName:@"plus.circle.fill"];
    [self.emptyLanBtn setTitleText:MCLoc(@"开启局域网伴侣", @"Start LAN Companion") symbolName:@"wifi"];
    [self.dockCertChip updateWithDotColor:[UIColor systemOrangeColor]
                               symbolName:@"key.fill"
                                     text:MCLoc(@"导入 .p12 证书", @"Import .p12 Cert")
                                textColor:[UIColor colorWithWhite:0.92 alpha:1.0]];
}

#pragma mark - Library, Engine Summary & 3-Zone Focus

- (void)updateStatusUI {
    SecKeyRef k = NULL;
    CFArrayRef ch = NULL;
    char certTeam[64] = "", certCN[256] = "";
    self.hasCert = (mc_load_saved_identity(MCAppSupportDir().fileSystemRepresentation,
                                           &k, &ch, certTeam, sizeof certTeam, certCN, sizeof certCN) == 0);
    if (k) CFRelease(k);
    if (ch) CFRelease(ch);

    BOOL padConnected = [[MCGamepadNavigator shared] hasConnectedController];
    BOOL kbConnected = [[MCGamepadNavigator shared] hasConnectedKeyboard];
    BOOL hwActive = [[MCGamepadNavigator shared] isHardwareNavigationActive];
    [self.padTopChip updateWithDotColor:(hwActive ? [UIColor systemGreenColor] : [UIColor systemGrayColor])
                             symbolName:(padConnected ? @"gamecontroller.fill" : (kbConnected || hwActive ? @"keyboard" : @"hand.tap"))
                                   text:[[MCGamepadNavigator shared] statusBadgeText]
                              textColor:(hwActive ? [UIColor colorWithRed:0.58 green:0.96 blue:0.70 alpha:1.0]
                                                  : [UIColor colorWithWhite:0.78 alpha:1.0])];

    BOOL lanOn = MCLanServerIsRunning();
    BOOL cloudOn = MCCloudIsConfigured();
    self.toolsTopBtn.statusDotColor = lanOn
        ? [UIColor systemGreenColor]
        : (!self.hasCert ? [UIColor systemOrangeColor] : (cloudOn ? [UIColor systemTealColor] : nil));

    self.dockCertChip.hidden = self.hasCert;
    self.dockHintLabel.text = padConnected
        ? MCLoc(@"十字键/摇杆 导航 · A 启动 · Y 控制中心 · X 游戏与工具 · LB 视图 · RB HUD · Menu 菜单",
                @"D-Pad/Stick Nav · A Play · Y Control Center · X Tools · LB View · RB HUD · Menu")
        : MCLoc(@"←→/WASD 选游 · ↑↓ 切区 · Enter 启动 · G 控制中心 · X 游戏与工具 · Tab 视图",
                @"←→/WASD Select · ↑↓ Zone · Enter Launch · G Control Center · X Tools · Tab View");

    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *uStr = ([ud objectForKey:@"MCUpscaleMode"] ? [ud stringForKey:@"MCUpscaleMode"] : @"auto").lowercaseString;
    NSString *cStr = [ud stringForKey:@"MCFrameCap"] ?: @"0";
    NSString *fStr = ([ud stringForKey:@"MCFrameGenMode"] ?: @"off").lowercaseString;
    NSDictionary *ht = ShimGetAutoHDRTelemetry() ?: @{};
    NSString *hStr = ([ht[@"mode"] isKindOfClass:NSString.class] ? ht[@"mode"] : @"off");
    NSString *mStr = ([ud objectForKey:@"MCExternalMirrorMode"] ? [ud stringForKey:@"MCExternalMirrorMode"] : @"tv_only").lowercaseString;
    NSString *shStr = [ht[@"sharpness_mode"] isKindOfClass:NSString.class] ? ht[@"sharpness_mode"] : @"medium";
    BOOL tempPT = [ht[@"native_metalfx_passthrough"] boolValue];

    NSString *resU = [ht[@"resolved_upscale"] isKindOfClass:NSString.class] ? ht[@"resolved_upscale"] : @"";
    NSString *uLbl = [uStr isEqualToString:@"auto"]
        ? [NSString stringWithFormat:@"%@(%@)", MCLoc(@"智能", @"Auto"),
            [resU isEqualToString:@"performance"] ? @"50%"
            : ([resU isEqualToString:@"balanced"] ? @"67%"
            : ([resU isEqualToString:@"quality"] ? @"75%" : MCLoc(@"原生", @"Native")))]
        : ([uStr isEqualToString:@"quality"] ? @"75%"
        : ([uStr isEqualToString:@"balanced"] ? @"67%"
        : ([uStr isEqualToString:@"performance"] ? @"50%" : MCLoc(@"原生", @"Native"))));
    NSString *shTag = [shStr isEqualToString:@"high"] ? MCLoc(@" · RCAS高", @" · RCAS Hi")
        : ([shStr isEqualToString:@"medium"] ? MCLoc(@" · RCAS中", @" · RCAS Med") : @"");
    self.engUpscaleValue.text = [NSString stringWithFormat:@"%@%@%@", uLbl, shTag, tempPT ? @" · MFX-T" : @""];

    BOOL hdrOff = [hStr isEqualToString:@"off"] || [hStr isEqualToString:@"0"];
    NSString *hModeText = [hStr isEqualToString:@"nhdr"] ? @"NHDR"
        : ([hStr isEqualToString:@"bt2446a"] ? @"BT2446A"
        : ([hStr isEqualToString:@"pumbo"] ? @"Pumbo" : MCLoc(@"关闭", @"Off")));
    BOOL hasExt = [ht[@"has_external"] boolValue];
    BOOL isExt = [ht[@"is_external"] boolValue];
    double effH = [ht[@"effective_headroom"] doubleValue];
    double extPot = [ht[@"ext_potential_edr"] doubleValue];
    double potEDR = [ht[@"potential_edr"] doubleValue];
    if (hdrOff) {
        self.engHdrValue.text = MCLoc(@"关闭", @"Off");
        self.engHdrValue.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    } else if (hasExt && extPot > 1.05 && !isExt) {
        self.engHdrValue.text = [NSString stringWithFormat:MCLoc(@"%@ · 外屏 %.2fx", @"%@ · Ext %.2fx"), hModeText, extPot];
        self.engHdrValue.textColor = [UIColor colorWithRed:1.0 green:0.84 blue:0.42 alpha:1.0];
    } else if (potEDR > 1.05) {
        self.engHdrValue.text = [NSString stringWithFormat:@"%@ · %.2fx", hModeText, effH];
        self.engHdrValue.textColor = isExt
            ? [UIColor colorWithRed:1.0 green:0.84 blue:0.42 alpha:1.0]
            : [UIColor colorWithRed:0.46 green:0.94 blue:0.88 alpha:1.0];
    } else {
        self.engHdrValue.text = [NSString stringWithFormat:MCLoc(@"%@ · 待机", @"%@ · Standby"), hModeText];
        self.engHdrValue.textColor = [UIColor colorWithWhite:0.76 alpha:1.0];
    }

    BOOL mirOff = [mStr isEqualToString:@"off"] || [mStr isEqualToString:@"0"];
    BOOL mirMirror = [mStr isEqualToString:@"mirror"] || [mStr isEqualToString:@"on"] || [mStr isEqualToString:@"1"];
    BOOL mirAttached = [ht[@"ext_mirror_attached"] boolValue];
    long extW = [ht[@"ext_w"] longValue];
    long extH = [ht[@"ext_h"] longValue];
    long scrW = [ht[@"screen_w"] longValue];
    long scrH = [ht[@"screen_h"] longValue];
    if (mirOff && !isExt) {
        self.engMirrorValue.text = MCLoc(@"已关闭", @"Off");
        self.engMirrorValue.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    } else if (isExt) {
        self.engMirrorValue.text = [NSString stringWithFormat:MCLoc(@"电视独占 %ld×%ld", @"TV-Only %ld×%ld"), scrW, scrH];
        self.engMirrorValue.textColor = [UIColor colorWithRed:0.56 green:0.95 blue:0.68 alpha:1.0];
    } else if (!mirMirror) {
        self.engMirrorValue.text = hasExt
            ? [NSString stringWithFormat:MCLoc(@"独占待播 %ld×%ld", @"TV Ready %ld×%ld"), extW, extH]
            : MCLoc(@"电视独占(待接)", @"TV-Only (Standby)");
        self.engMirrorValue.textColor = hasExt
            ? [UIColor colorWithRed:0.56 green:0.95 blue:0.68 alpha:1.0]
            : [UIColor colorWithWhite:0.76 alpha:1.0];
    } else if (mirAttached) {
        self.engMirrorValue.text = (extW > 0 && extH > 0)
            ? [NSString stringWithFormat:MCLoc(@"镜像 %ld×%ld", @"Mirror %ld×%ld"), extW, extH]
            : MCLoc(@"镜像已挂载", @"Mirror Active");
        self.engMirrorValue.textColor = [UIColor colorWithRed:0.56 green:0.95 blue:0.68 alpha:1.0];
    } else if (hasExt) {
        self.engMirrorValue.text = [NSString stringWithFormat:MCLoc(@"外屏 %ld×%ld", @"Ext %ld×%ld"), extW, extH];
        self.engMirrorValue.textColor = [UIColor colorWithRed:0.46 green:0.94 blue:0.88 alpha:1.0];
    } else {
        self.engMirrorValue.text = MCLoc(@"镜像待机", @"Mirror Standby");
        self.engMirrorValue.textColor = [UIColor colorWithWhite:0.76 alpha:1.0];
    }
    BOOL cap60 = [cStr isEqualToString:@"60"];
    BOOL cap30 = [cStr isEqualToString:@"30"];
    BOOL fgOn = ![fStr isEqualToString:@"off"];
    self.engPacingValue.text = [NSString stringWithFormat:@"%@ · %@",
        (cap30 ? MCLoc(@"锁30", @"Cap 30") : (cap60 ? MCLoc(@"锁60", @"Cap 60") : MCLoc(@"不限", @"Unlim"))),
        (fgOn ? MCLoc(@"光流2×", @"OF 2×") : MCLoc(@"无插帧", @"No FG"))];
    self.engHudValue.text = ShimPerfHUDIsEnabled() ? MCLoc(@"开启 (RB)", @"On (RB)") : MCLoc(@"关闭 (RB)", @"Off (RB)");
    self.engHudValue.textColor = ShimPerfHUDIsEnabled()
        ? [UIColor colorWithRed:0.46 green:0.94 blue:0.88 alpha:1.0]
        : [UIColor colorWithWhite:0.72 alpha:1.0];

    [self refreshHeroSpotlight];
}

- (void)refreshHeroSpotlight {
    BOOL hasGames = (self.games.count > 0);
    BOOL isCarousel = (self.viewMode == MCLibraryViewModeCarousel);
    self.heroStage.hidden = (!hasGames || !isCarousel);
    self.emptyCard.hidden = (hasGames || !isCarousel);
    CGSize safeSz = self.view.safeAreaLayoutGuide.layoutFrame.size;
    CGFloat layoutH = safeSz.height >= 100.0 ? safeSz.height : self.view.bounds.size.height;
    self.collectionView.hidden = (isCarousel && !hasGames && layoutH < 500.0);

    if (!hasGames) {
        self.wideBackdropImageView.hidden = YES;
        self.wideBackdropBlurView.hidden = YES;
        [self applyAmbientAccentColor:nil];
        return;
    }

    NSInteger idx = MAX(0, MIN((NSInteger)self.games.count - 1, self.selectedIndex));
    MCGameEntry *g = self.games[(NSUInteger)idx];
    MCGameArtwork *art = g.artwork ?: MCLoadArtworkForGame(g.dirPath, g.manifest);
    UIColor *accent = art.accentColor ?: [UIColor systemTealColor];

    self.heroIconView.image = art.image;
    if (art.isWideCover) {
        [NSLayoutConstraint deactivateConstraints:self.heroSquareIconInsets];
        [NSLayoutConstraint activateConstraints:self.heroWideIconInsets];
        self.heroIconView.contentMode = UIViewContentModeScaleAspectFill;
        MCApplyContinuousRadius(self.heroIconView, 30);
    } else {
        [NSLayoutConstraint deactivateConstraints:self.heroWideIconInsets];
        [NSLayoutConstraint activateConstraints:self.heroSquareIconInsets];
        self.heroIconView.contentMode = UIViewContentModeScaleAspectFit;
        MCApplyContinuousRadius(self.heroIconView, 20);
    }

    self.heroIconFrame.layer.shadowColor = accent.CGColor;
    self.heroPlayBtn.accentColor = accent;
    self.heroTitleLabel.text = g.manifest[@"name"] ?: g.gameId;

    NSString *statusText = g.needsResign
        ? [NSString stringWithFormat:MCLoc(@"需签名 (%@)", @"Needs Sign (%@)"), g.signedTeam.length ? g.signedTeam : MCLoc(@"未签", @"Unsigned")]
        : [NSString stringWithFormat:MCLoc(@"已签名 (%@)", @"Signed (%@)"), g.signedTeam.length ? g.signedTeam : @"ok"];
    [self.heroStatusChip updateWithDotColor:(g.needsResign ? [UIColor systemOrangeColor] : [UIColor systemGreenColor])
                                 symbolName:nil
                                       text:statusText
                                  textColor:(g.needsResign ? [UIColor systemOrangeColor] : [UIColor colorWithRed:0.60 green:0.96 blue:0.72 alpha:1.0])];

    NSString *gid = g.gameId.length ? g.gameId : (g.manifest[@"bundle_id"] ?: @"macos");
    NSString *metaText = art.versionString.length
        ? [NSString stringWithFormat:@"v%@ · %@", art.versionString, gid]
        : gid;
    [self.heroMetaChip updateWithDotColor:nil symbolName:@"cpu" text:metaText textColor:[UIColor colorWithWhite:0.86 alpha:1.0]];

    [self applyAmbientAccentColor:accent];
    if (art.isWideCover) {
        self.wideBackdropImageView.hidden = NO;
        self.wideBackdropBlurView.hidden = NO;
        self.wideBackdropImageView.image = art.image;
    } else {
        self.wideBackdropImageView.hidden = YES;
        self.wideBackdropBlurView.hidden = YES;
        self.wideBackdropImageView.image = nil;
    }
}

- (UIColor *)currentAccentColor {
    if (self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)self.games.count) {
        return self.games[(NSUInteger)self.selectedIndex].artwork.accentColor ?: [UIColor systemTealColor];
    }
    return [UIColor systemTealColor];
}

- (void)refreshAllFocusRingsAnimated:(BOOL)animated {
    UIColor *accent = [self currentAccentColor];
    BOOL hw = [[MCGamepadNavigator shared] isHardwareNavigationActive];

    // Zone 0: Top Bar
    BOOL inTop = hw && (self.focusZone == MCFocusZoneTopBar);
    self.viewModeSeg.layer.borderWidth = (inTop && self.topBarFocusIndex == 0) ? 2.2 : 0.0;
    self.viewModeSeg.layer.borderColor = (inTop && self.topBarFocusIndex == 0) ? accent.CGColor : UIColor.clearColor.CGColor;
    [self.gfxTopBtn setKeyboardFocused:(inTop && self.topBarFocusIndex == 1) accentColor:accent];
    [self.toolsTopBtn setKeyboardFocused:(inTop && self.topBarFocusIndex == 2) accentColor:accent];

    // Zone 1: Hero Actions
    BOOL inHero = hw && (self.focusZone == MCFocusZoneHeroActions) && !self.heroStage.hidden;
    [self.heroPlayBtn setKeyboardFocused:(inHero && self.heroFocusIndex == 0) accentColor:accent];
    [self.heroGfxBtn setKeyboardFocused:(inHero && self.heroFocusIndex == 1) accentColor:accent];
    [self.heroMoreBtn setKeyboardFocused:(inHero && self.heroFocusIndex == 2) accentColor:accent];

    // Zone 2: Game Shelf / Grid cards
    BOOL shelfActive = (self.focusZone == MCFocusZoneGameShelf) || !hw;
    for (NSIndexPath *visibleIP in self.collectionView.indexPathsForVisibleItems) {
        MCGameCoverCardCell *cell = (MCGameCoverCardCell *)[self.collectionView cellForItemAtIndexPath:visibleIP];
        if (!cell) continue;
        BOOL isFocused = shelfActive && (visibleIP.item == self.selectedIndex);
        UIColor *cellAccent = [UIColor systemTealColor];
        if (visibleIP.item < (NSInteger)self.games.count) {
            cellAccent = self.games[(NSUInteger)visibleIP.item].artwork.accentColor ?: cellAccent;
        }
        [cell setCardFocused:isFocused accentColor:cellAccent animated:animated];
    }
}

- (void)focusItemAtIndex:(NSInteger)index scroll:(BOOL)scroll animated:(BOOL)animated {
    NSInteger maxIdx = (NSInteger)self.games.count;
    NSInteger clamped = MAX(0, MIN(maxIdx, index));
    self.selectedIndex = clamped;

    [self refreshHeroSpotlight];
    [self refreshAllFocusRingsAnimated:animated];

    if (scroll && [self.collectionView numberOfItemsInSection:0] > clamped) {
        UICollectionViewScrollPosition pos = (self.viewMode == MCLibraryViewModeCarousel)
            ? UICollectionViewScrollPositionCenteredHorizontally
            : UICollectionViewScrollPositionCenteredVertically;
        [self.collectionView scrollToItemAtIndexPath:[NSIndexPath indexPathForItem:clamped inSection:0]
                                    atScrollPosition:pos
                                            animated:animated];
    }
}

- (void)reloadLibrary {
    [self.games removeAllObjects];

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *root = MCGamesDir();
    NSArray *items = [[fm contentsOfDirectoryAtPath:root error:nil] sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
    NSUInteger decodedIconCount = 0;

    for (NSString *sub in items) {
        NSString *dir = [root stringByAppendingPathComponent:sub];
        NSString *mp = [dir stringByAppendingPathComponent:@"game_manifest.json"];
        if (![fm fileExistsAtPath:mp]) mp = [dir stringByAppendingPathComponent:@"manifest.json"];
        NSData *md = [NSData dataWithContentsOfFile:mp];
        if (!md) continue;
        NSDictionary *m = [NSJSONSerialization JSONObjectWithData:md options:0 error:nil];
        if (![m isKindOfClass:NSDictionary.class]) continue;

        MCGameEntry *e = [MCGameEntry new];
        e.gameId = [m[@"id"] isKindOfClass:NSString.class] ? m[@"id"] : sub;
        e.dirPath = dir;
        e.manifest = m;

        NSString *dylibRel = [m[@"dylib_rel"] isKindOfClass:NSString.class] ? m[@"dylib_rel"] : nil;
        NSString *dylibPath = dylibRel ? [dir stringByAppendingPathComponent:dylibRel] : nil;
        char tbuf[64] = "";
        if (dylibPath && mc_read_macho_team(dylibPath.fileSystemRepresentation, tbuf, sizeof tbuf) == 0) {
            e.signedTeam = @(tbuf);
        } else {
            e.signedTeam = @"";
        }
        e.needsResign = self.hostTeam.length > 0 && ![e.signedTeam isEqualToString:self.hostTeam];
        e.artwork = MCLoadArtworkForGame(dir, m);
        if (!e.artwork.isSynthesized) decodedIconCount++;
        [self.games addObject:e];
    }

    if (self.games.count == 0) {
        self.selectedIndex = 0;
    } else if (self.selectedIndex >= (NSInteger)self.games.count) {
        self.selectedIndex = (NSInteger)self.games.count - 1;
    }

    [self updateStatusUI];
    [self applyViewModeLayoutAnimated:NO];
    NSLog(@"MC library loaded %lu games (icons=%lu)", (unsigned long)self.games.count, (unsigned long)decodedIconCount);
}

#pragma mark - UICollectionViewDataSource & Delegate

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    (void)collectionView; (void)section;
    return (NSInteger)self.games.count + 1;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    MCGameCoverCardCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"card" forIndexPath:indexPath];
    cell.compactGridMode = (self.viewMode == MCLibraryViewModeGrid);
    BOOL hw = [[MCGamepadNavigator shared] isHardwareNavigationActive];
    BOOL shelfActive = (self.focusZone == MCFocusZoneGameShelf) || !hw;
    BOOL focused = shelfActive && (indexPath.item == self.selectedIndex);

    if (indexPath.item < (NSInteger)self.games.count) {
        MCGameEntry *g = self.games[(NSUInteger)indexPath.item];
        NSString *title = g.manifest[@"name"] ?: g.gameId;
        NSString *sub = g.artwork.versionString.length
            ? [NSString stringWithFormat:@"v%@ · %@", g.artwork.versionString, g.gameId]
            : (g.manifest[@"bundle_id"] ?: g.gameId);
        [cell configureWithTitle:title
                        subtitle:sub
                         artwork:g.artwork.image
                     isWideCover:g.artwork.isWideCover
                     needsResign:g.needsResign
                     accentColor:(g.artwork.accentColor ?: [UIColor systemTealColor])
                         focused:focused];
    } else {
        [cell configureAsImportCardWithFocused:focused];
    }
    return cell;
}

- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    (void)collectionView;
    MCHapticImpact(UIImpactFeedbackStyleLight);
    self.focusZone = MCFocusZoneGameShelf;
    if (indexPath.item >= (NSInteger)self.games.count) {
        [self pickGame];
        return;
    }
    if (self.viewMode == MCLibraryViewModeCarousel && indexPath.item != self.selectedIndex) {
        [self focusItemAtIndex:indexPath.item scroll:YES animated:YES];
        return;
    }
    self.selectedIndex = indexPath.item;
    MCGameEntry *g = self.games[(NSUInteger)indexPath.item];
    [self focusItemAtIndex:indexPath.item scroll:NO animated:YES];
    [self launchGame:g coldBoot:NO];
}

- (void)handleCardLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    CGPoint pt = [g locationInView:self.collectionView];
    NSIndexPath *ip = [self.collectionView indexPathForItemAtPoint:pt];
    if (!ip || ip.item >= (NSInteger)self.games.count) return;
    MCHapticImpact(UIImpactFeedbackStyleMedium);
    self.focusZone = MCFocusZoneGameShelf;
    [self focusItemAtIndex:ip.item scroll:NO animated:YES];
    [self presentGameMenuForEntry:self.games[(NSUInteger)ip.item]];
}

#pragma mark - Unified 3-Zone Keyboard & Gamepad Navigation

- (void)triggerTopBarActionAtIndex:(NSInteger)idx {
    if (idx == 0) {
        self.viewModeSeg.selectedSegmentIndex = (self.viewMode == MCLibraryViewModeCarousel) ? 1 : 0;
        [self viewModeChanged:self.viewModeSeg];
    } else if (idx == 1) {
        [self openGraphicsSettings];
    } else if (idx == 2) {
        [self openQuickToolsMenu];
    }
}

- (void)triggerHeroActionAtIndex:(NSInteger)idx {
    if (idx == 0) {
        [self launchSelectedGame];
    } else if (idx == 1) {
        [self openGraphicsSettings];
    } else {
        [self openSelectedGameMenu];
    }
}

- (void)handleGamepadAction:(MCGamepadAction)action {
    // Global direct shortcuts available from every zone
    if (action == MCGamepadActionY) { [self openGraphicsSettings]; return; }
    if (action == MCGamepadActionX) { [self openQuickToolsMenu]; return; }
    if (action == MCGamepadActionLB) { [self triggerTopBarActionAtIndex:0]; return; }
    if (action == MCGamepadActionRB) { [self togglePerfHUD]; return; }
    if (action == MCGamepadActionShortcutLAN) { [self openLanCompanion]; return; }
    if (action == MCGamepadActionShortcutCloud) { [self openCloudMenu]; return; }
    if (action == MCGamepadActionShortcutImport) { [self pickGame]; return; }

    if (action == MCGamepadActionMenu) {
        if (self.selectedIndex < (NSInteger)self.games.count && self.games.count > 0) {
            [self presentGameMenuForEntry:self.games[(NSUInteger)self.selectedIndex]];
        } else {
            [self openQuickToolsMenu];
        }
        return;
    }

    if (action == MCGamepadActionBack) {
        if (self.focusZone != MCFocusZoneGameShelf) {
            self.focusZone = MCFocusZoneGameShelf;
            MCHapticSelection();
            [self refreshAllFocusRingsAnimated:YES];
        }
        return;
    }

    NSInteger totalShelfItems = (NSInteger)self.games.count + 1;
    BOOL hasHeroButtons = (self.viewMode == MCLibraryViewModeCarousel) && (self.games.count > 0);

    if (self.focusZone == MCFocusZoneTopBar) {
        if (action == MCGamepadActionLeft) {
            self.topBarFocusIndex = MAX(0, self.topBarFocusIndex - 1);
            MCHapticSelection();
            [self refreshAllFocusRingsAnimated:YES];
        } else if (action == MCGamepadActionRight) {
            self.topBarFocusIndex = MIN(2, self.topBarFocusIndex + 1);
            MCHapticSelection();
            [self refreshAllFocusRingsAnimated:YES];
        } else if (action == MCGamepadActionDown) {
            self.focusZone = hasHeroButtons ? MCFocusZoneHeroActions : MCFocusZoneGameShelf;
            MCHapticSelection();
            [self refreshAllFocusRingsAnimated:YES];
        } else if (action == MCGamepadActionConfirm) {
            MCHapticImpact(UIImpactFeedbackStyleLight);
            [self triggerTopBarActionAtIndex:self.topBarFocusIndex];
        }
        return;
    }

    if (self.focusZone == MCFocusZoneHeroActions) {
        if (action == MCGamepadActionLeft) {
            self.heroFocusIndex = MAX(0, self.heroFocusIndex - 1);
            MCHapticSelection();
            [self refreshAllFocusRingsAnimated:YES];
        } else if (action == MCGamepadActionRight) {
            self.heroFocusIndex = MIN(2, self.heroFocusIndex + 1);
            MCHapticSelection();
            [self refreshAllFocusRingsAnimated:YES];
        } else if (action == MCGamepadActionUp) {
            self.focusZone = MCFocusZoneTopBar;
            MCHapticSelection();
            [self refreshAllFocusRingsAnimated:YES];
        } else if (action == MCGamepadActionDown) {
            self.focusZone = MCFocusZoneGameShelf;
            MCHapticSelection();
            [self refreshAllFocusRingsAnimated:YES];
        } else if (action == MCGamepadActionConfirm) {
            MCHapticImpact(UIImpactFeedbackStyleLight);
            [self triggerHeroActionAtIndex:self.heroFocusIndex];
        }
        return;
    }

    // Zone 2: Game Shelf / Grid
    if (action == MCGamepadActionLeft) {
        if (self.selectedIndex > 0) {
            MCHapticSelection();
            [self focusItemAtIndex:self.selectedIndex - 1 scroll:YES animated:YES];
        }
    } else if (action == MCGamepadActionRight) {
        if (self.selectedIndex < totalShelfItems - 1) {
            MCHapticSelection();
            [self focusItemAtIndex:self.selectedIndex + 1 scroll:YES animated:YES];
        }
    } else if (action == MCGamepadActionUp) {
        NSInteger cols = MAX(1, self.gridColumnCount);
        if (self.viewMode == MCLibraryViewModeGrid && self.selectedIndex >= cols) {
            MCHapticSelection();
            [self focusItemAtIndex:self.selectedIndex - cols scroll:YES animated:YES];
        } else {
            self.focusZone = hasHeroButtons ? MCFocusZoneHeroActions : MCFocusZoneTopBar;
            MCHapticSelection();
            [self refreshAllFocusRingsAnimated:YES];
        }
    } else if (action == MCGamepadActionDown) {
        if (self.viewMode == MCLibraryViewModeGrid) {
            NSInteger cols = MAX(1, self.gridColumnCount);
            NSInteger next = self.selectedIndex + cols;
            if (next < totalShelfItems) {
                MCHapticSelection();
                [self focusItemAtIndex:next scroll:YES animated:YES];
            } else if (self.selectedIndex < totalShelfItems - 1) {
                MCHapticSelection();
                [self focusItemAtIndex:totalShelfItems - 1 scroll:YES animated:YES];
            }
        }
    } else if (action == MCGamepadActionConfirm) {
        [self launchSelectedGame];
    }
}

#pragma mark - Modals & Actions

- (void)launchSelectedGame {
    if (self.selectedIndex >= (NSInteger)self.games.count || !self.games.count) {
        [self pickGame];
        return;
    }
    [self launchGame:self.games[(NSUInteger)self.selectedIndex] coldBoot:NO];
}

- (void)openSelectedGameMenu {
    if (self.selectedIndex >= (NSInteger)self.games.count || !self.games.count) return;
    [self presentGameMenuForEntry:self.games[(NSUInteger)self.selectedIndex]];
}

- (void)presentMenuWithTitle:(NSString *)title subtitle:(NSString *)subtitle items:(NSArray<MCActionMenuItem *> *)items {
    MCActionMenuViewController *menu = [MCActionMenuViewController new];
    menu.menuTitle = title;
    menu.menuSubtitle = subtitle;
    menu.items = items;
    menu.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:menu animated:YES completion:nil];
}

- (void)openQuickToolsMenu {
    __weak typeof(self) weakSelf = self;
    NSString *lanSub = MCLanServerIsRunning()
        ? [NSString stringWithFormat:MCLoc(@"运行中: %@", @"Running: %@"), MCLanServerURLString() ?: MCLoc(@"已开启", @"Active")]
        : MCLoc(@"支持 Mac / Windows / Android 浏览器无线推送", @"Push games wirelessly from Mac / Windows / Android browsers");
    NSArray<MCActionMenuItem *> *items = @[
        [MCActionMenuItem itemWithTitle:MCLoc(@"局域网导入伴侣面板", @"LAN Companion & Wireless Push")
                               subtitle:lanSub
                             symbolName:@"wifi"
                            destructive:NO
                                handler:^{ [weakSelf openLanCompanion]; }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"iCloud Drive 云存档管理", @"iCloud Drive Cloud Saves")
                               subtitle:MCCloudStatusSummary()
                             symbolName:@"icloud"
                            destructive:NO
                                handler:^{ [weakSelf openCloudMenu]; }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"控制中心 (画质 · 超分 · HDR · 外屏)", @"Control Center (Scale · HDR · Display · Language)")
                               subtitle:ShimEnhancerSummary()
                             symbolName:@"slider.horizontal.3"
                            destructive:NO
                                handler:^{ [weakSelf openGraphicsSettings]; }],
        [MCActionMenuItem itemWithTitle:(ShimPerfHUDIsEnabled() ? MCLoc(@"关闭实时性能 HUD", @"Hide Performance HUD") : MCLoc(@"开启实时性能 HUD", @"Show Performance HUD"))
                               subtitle:MCLoc(@"毛玻璃悬浮窗显示帧率、CPU/RAM 与温控", @"Glass overlay showing FPS, CPU/RAM & thermal state")
                             symbolName:@"gauge.with.dots.needle.67percent"
                            destructive:NO
                                handler:^{ [weakSelf togglePerfHUD]; }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"从文件 App 导入游戏 (.zip / 文件夹)", @"Import Game from Files (.zip / Folder)")
                               subtitle:MCLoc(@"选择经 tools/pack_game.py 打包的游戏", @"Select a game folder or .zip packed with tools/pack_game.py")
                             symbolName:@"plus.square.on.square"
                            destructive:NO
                                handler:^{ [weakSelf pickGame]; }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"导入端侧签名证书 (.p12)", @"Import Signing Certificate (.p12)")
                               subtitle:(self.hasCert ? MCLoc(@"已加载证书 (点击更换)", @"Certificate loaded (tap to replace)") : MCLoc(@"未导入 · 用于免 Xcode 重签游戏模块", @"Not imported · Required for on-device re-signing"))
                             symbolName:@"key.fill"
                            destructive:NO
                                handler:^{ [weakSelf pickCert]; }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"刷新游戏库与图标缓存", @"Refresh Library & Artwork Cache")
                               subtitle:MCLoc(@"重新扫描 Documents/Games", @"Rescan Documents/Games")
                             symbolName:@"arrow.clockwise"
                            destructive:NO
                                handler:^{
            MCInvalidateArtworkCache(nil);
            [weakSelf reloadLibrary];
        }],
    ];
    [self presentMenuWithTitle:MCLoc(@"游戏与工具 (X)", @"Library & Tools (X)")
                      subtitle:MCLoc(@"可使用触控或手柄 ↑↓/A/B 操作以下全部功能", @"Use touch or gamepad ↑↓ / A / B to control all tools")
                         items:items];
}

- (void)openLanCompanion {
    MCLanCompanionViewController *vc = [MCLanCompanionViewController new];
    if (self.selectedIndex < (NSInteger)self.games.count) {
        vc.accentColor = self.games[(NSUInteger)self.selectedIndex].artwork.accentColor;
    }
    __weak typeof(self) weakSelf = self;
    vc.onStateChanged = ^{
        [weakSelf updateStatusUI];
    };
    vc.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)togglePerfHUD {
    ShimPerfHUDSetEnabled(!ShimPerfHUDIsEnabled());
    [self updateStatusUI];
}

- (void)openCloudMenu {
    if (!MCCloudIsConfigured()) {
        [self pickCloudFolder];
        return;
    }
    __weak typeof(self) weakSelf = self;
    NSArray<MCActionMenuItem *> *items = @[
        [MCActionMenuItem itemWithTitle:MCLoc(@"立即双端同步所有游戏存档", @"Sync All Game Saves Now")
                               subtitle:MCLoc(@"先从云端拉取更新，再上传本地最新存档", @"Pull newer saves from cloud, then push local updates")
                             symbolName:@"arrow.triangle.2.circlepath.icloud"
                            destructive:NO
                                handler:^{ [weakSelf syncAllGamesNow]; }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"更换云存档同步文件夹", @"Change Cloud Sync Folder")
                               subtitle:MCLoc(@"通过系统文件选择器切换 iCloud Drive 目录", @"Choose an iCloud Drive / Files folder via picker")
                             symbolName:@"folder.badge.gearshape"
                            destructive:NO
                                handler:^{ [weakSelf pickCloudFolder]; }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"解绑云存档文件夹", @"Unlink Cloud Folder")
                               subtitle:MCLoc(@"仅清除同步绑定，不会删除本地或云端存档文件", @"Removes bookmark only; local and cloud save files are untouched")
                             symbolName:@"icloud.slash"
                            destructive:YES
                                handler:^{
            MCCloudClearBookmark();
            [weakSelf updateStatusUI];
        }],
    ];
    [self presentMenuWithTitle:MCLoc(@"iCloud Drive 云存档", @"iCloud Drive Cloud Saves")
                      subtitle:MCCloudStatusSummary()
                         items:items];
}

- (void)syncAllGamesNow {
    if (!self.games.count) {
        [self showAlert:MCLoc(@"暂无游戏", @"No Games") message:MCLoc(@"请先导入游戏，再同步存档。", @"Import a game first before syncing saves.")];
        return;
    }
    dispatch_group_t grp = dispatch_group_create();
    __block NSString *lastSummary = MCLoc(@"同步完成", @"Sync completed");
    for (MCGameEntry *g in [self.games copy]) {
        dispatch_group_enter(grp);
        MCCloudSyncGame(g.dirPath, g.manifest, YES, ^(BOOL ok1, MCCloudSyncStats s1, NSString *sum1) {
            (void)ok1; (void)s1; (void)sum1;
            MCCloudSyncGame(g.dirPath, g.manifest, NO, ^(BOOL ok2, MCCloudSyncStats s2, NSString *sum2) {
                (void)ok2; (void)s2;
                lastSummary = sum2;
                dispatch_group_leave(grp);
            });
        });
    }
    dispatch_group_notify(grp, dispatch_get_main_queue(), ^{
        [self updateStatusUI];
        [self showAlert:MCLoc(@"云存档同步完成", @"Cloud Save Sync Complete") message:lastSummary];
    });
}

- (void)openGraphicsSettings {
    [self openGraphicsSettingsAtTab:0];
}

- (void)openGraphicsSettingsAtTab:(NSInteger)tabIdx {
    MCGraphicsSettingsViewController *vc = [MCGraphicsSettingsViewController new];
    vc.initialTabIndex = tabIdx;
    if (self.selectedIndex < (NSInteger)self.games.count) {
        vc.accentColor = self.games[(NSUInteger)self.selectedIndex].artwork.accentColor;
    }
    __weak typeof(self) weakSelf = self;
    vc.onSettingsChanged = ^{
        [weakSelf updateStatusUI];
    };
    vc.onLanguageChanged = ^(NSInteger selectedTab) {
        [weakSelf dismissViewControllerAnimated:NO completion:^{
            [weakSelf openGraphicsSettingsAtTab:selectedTab];
        }];
    };
    vc.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:vc animated:(tabIdx == 0) completion:nil];
}

- (void)presentGameMenuForEntry:(MCGameEntry *)g {
    NSString *title = g.manifest[@"name"] ?: g.gameId;
    NSString *sub = g.needsResign
        ? MCLoc(@"当前需使用同团队 .p12 重签后启动", @"Requires re-signing with a matching-team .p12 cert before launch")
        : [NSString stringWithFormat:@"Bundle ID: %@", g.manifest[@"bundle_id"] ?: g.gameId];

    __weak typeof(self) weakSelf = self;
    NSMutableArray<MCActionMenuItem *> *items = [NSMutableArray arrayWithArray:@[
        [MCActionMenuItem itemWithTitle:MCLoc(@"立即启动游戏", @"Launch Game")
                               subtitle:MCLoc(@"应用超分/锁帧/插帧并在启动前自动拉取云存档", @"Applies MetalFX/Pacing/HDR & pulls cloud saves before launch")
                             symbolName:@"play.fill"
                            destructive:NO
                                handler:^{ [weakSelf launchGame:g coldBoot:NO]; }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"冷启动模式（下次打开生效）", @"Cold-Boot Mode (Next App Launch)")
                               subtitle:MCLoc(@"独立进程入口启动，兼容复杂初始化游戏", @"Launches as primary process entry for complex initializers")
                             symbolName:@"bolt.circle"
                            destructive:NO
                                handler:^{ [weakSelf launchGame:g coldBoot:YES]; }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"端侧重签所有 Mach-O 二进制", @"Re-Sign All Mach-O Binaries")
                               subtitle:[NSString stringWithFormat:MCLoc(@"当前签名团队: %@", @"Current Team: %@"),
                                         g.signedTeam.length ? g.signedTeam : MCLoc(@"未签名", @"Unsigned")]
                             symbolName:@"signature"
                            destructive:NO
                                handler:^{ [weakSelf resignGame:g force:YES completion:nil]; }],
    ]];
    if (MCCloudIsConfigured()) {
        [items addObject:[MCActionMenuItem itemWithTitle:MCLoc(@"立即上传该游戏存档到云端", @"Push Saves for This Game to Cloud")
                                                subtitle:MCCloudFolderDisplayName() ?: @"iCloud Drive"
                                              symbolName:@"icloud.and.arrow.up"
                                             destructive:NO
                                                 handler:^{
            MCCloudSyncGame(g.dirPath, g.manifest, NO, ^(BOOL ok, MCCloudSyncStats st, NSString *sum) {
                (void)st;
                [weakSelf updateStatusUI];
                [weakSelf showAlert:(ok ? MCLoc(@"上传完成", @"Upload Complete") : MCLoc(@"上传失败", @"Upload Failed")) message:sum];
            });
        }]];
    }
    [items addObject:[MCActionMenuItem itemWithTitle:MCLoc(@"移除游戏", @"Remove Game")
                                            subtitle:MCLoc(@"删除 Documents/Games 中的本地游戏包", @"Deletes local game package from Documents/Games")
                                          symbolName:@"trash"
                                         destructive:YES
                                             handler:^{
        MCInvalidateArtworkCache(g.dirPath);
        [NSFileManager.defaultManager removeItemAtPath:g.dirPath error:nil];
        [weakSelf reloadLibrary];
    }]];

    [self presentMenuWithTitle:title subtitle:sub items:items];
}

- (void)showAlert:(NSString *)title message:(NSString *)msg {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:MCLoc(@"好", @"OK") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark - Pickers (.p12, Game & iCloud Folder)

- (void)pickCert {
    self.pickerMode = MCPickerModeCert;
    UTType *p12Type = [UTType typeWithIdentifier:@"com.rsa.pkcs-12"] ?: UTTypeData;
    UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[p12Type, UTTypeData] asCopy:YES];
    p.delegate = self;
    [self presentViewController:p animated:YES completion:nil];
}

- (void)pickGame {
    self.pickerMode = MCPickerModeGame;
    UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeFolder, UTTypeZIP]];
    p.delegate = self;
    [self presentViewController:p animated:YES completion:nil];
}

- (void)pickCloudFolder {
    self.pickerMode = MCPickerModeCloudFolder;
    UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeFolder]];
    p.delegate = self;
    [self presentViewController:p animated:YES completion:nil];
}

- (void)importP12Data:(NSData *)data filename:(NSString *)name password:(NSString *)password {
    char team[64] = "", cn[256] = "", why[256] = "";
    int rc = mc_p12_import(MCAppSupportDir().fileSystemRepresentation,
                           data.bytes, data.length, password ? password.UTF8String : "",
                           team, sizeof team, cn, sizeof cn, why, sizeof why);
    if (rc == 1) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:MCLoc(@"输入 .p12 密码", @"Enter .p12 Password")
                                                                   message:[NSString stringWithFormat:password
                                                                            ? MCLoc(@"密码不正确，请重试 (%@)", @"Incorrect password, please retry (%@)")
                                                                            : MCLoc(@"请输入 %@ 的导出密码（无密码可直接点确定）", @"Enter export password for %@ (leave blank if none)"), name]
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.secureTextEntry = YES;
            tf.placeholder = MCLoc(@"证书密码", @"Certificate Password");
        }];
        [a addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
        [a addAction:[UIAlertAction actionWithTitle:MCLoc(@"确定", @"OK") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *act) {
            [self importP12Data:data filename:name password:a.textFields.firstObject.text ?: @""];
        }]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }
    if (rc != 0) {
        [self showAlert:MCLoc(@"导入证书失败", @"Certificate Import Failed") message:@(why)];
        return;
    }
    [self reloadLibrary];
    NSString *mismatch = (self.hostTeam.length && team[0] && ![self.hostTeam isEqualToString:@(team)])
        ? [NSString stringWithFormat:MCLoc(@"\n\n注意：证书团队 (%s) 与当前容器团队 (%@) 不同，iOS 不允许加载不同团队签名的二进制。",
                                           @"\n\nNote: Certificate team (%s) differs from this container's team (%@); iOS rejects dylibs signed by another team."), team, self.hostTeam]
        : @"";
    [self showAlert:MCLoc(@"证书已导入", @"Certificate Imported")
            message:[NSString stringWithFormat:MCLoc(@"名称: %s\n团队: %s%@", @"Name: %s\nTeam: %s%@"), cn, team, mismatch]];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *u = urls.firstObject;
    if (!u) return;

    if (self.pickerMode == MCPickerModeCert) {
        NSData *d = [NSData dataWithContentsOfURL:u];
        if (!d.length) {
            [self showAlert:MCLoc(@"读取失败", @"Read Failed")
                    message:MCLoc(@"无法读取所选证书文件", @"Could not read the selected certificate file.")];
            return;
        }
        [self importP12Data:d filename:u.lastPathComponent password:nil];
        return;
    }

    if (self.pickerMode == MCPickerModeCloudFolder) {
        NSError *err = nil;
        if (!MCCloudSaveBookmarkFromURL(u, &err)) {
            [self showAlert:MCLoc(@"绑定云存档文件夹失败", @"Failed to Link Cloud Folder")
                    message:err.localizedDescription ?: MCLoc(@"无法保存目录权限书签", @"Could not save folder security bookmark.")];
            return;
        }
        [self updateStatusUI];
        [self showAlert:MCLoc(@"iCloud Drive 同步已启用", @"iCloud Drive Sync Enabled")
                message:[NSString stringWithFormat:MCLoc(@"已绑定目录「%@」。启动游戏前将自动拉取最新存档，切后台时自动回传。",
                                                         @"Linked folder \"%@\". Saves pull automatically before launch and push on background."), MCCloudFolderDisplayName() ?: u.lastPathComponent]];
        return;
    }

    BOOL scoped = [u startAccessingSecurityScopedResource];
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    [fm fileExistsAtPath:u.path isDirectory:&isDir];

    NSString *base = u.lastPathComponent.stringByDeletingPathExtension;
    if (!base.length) base = @"imported_game";
    NSString *dest = [MCGamesDir() stringByAppendingPathComponent:base];
    MCInvalidateArtworkCache(dest);

    if (isDir) {
        [fm removeItemAtPath:dest error:nil];
        NSError *err = nil;
        BOOL ok = [fm copyItemAtURL:u toURL:[NSURL fileURLWithPath:dest] error:&err];
        if (scoped) [u stopAccessingSecurityScopedResource];
        if (!ok) {
            [self showAlert:MCLoc(@"导入游戏失败", @"Game Import Failed")
                    message:err.localizedDescription ?: MCLoc(@"拷贝目录失败", @"Failed to copy folder.")];
            return;
        }
    } else if ([u.pathExtension.lowercaseString isEqualToString:@"zip"]) {
        [fm removeItemAtPath:dest error:nil];
        NSString *err = nil;
        BOOL ok = MCExtractZip(u.path, dest, &err);
        if (scoped) [u stopAccessingSecurityScopedResource];
        if (!ok) {
            [self showAlert:MCLoc(@"解压导入失败", @"ZIP Extraction Failed")
                    message:err ?: MCLoc(@"ZIP 解压失败", @"Failed to extract ZIP archive.")];
            return;
        }
        if (![fm fileExistsAtPath:[dest stringByAppendingPathComponent:@"game_manifest.json"]]) {
            NSArray *subs = [fm contentsOfDirectoryAtPath:dest error:nil];
            if (subs.count == 1) {
                NSString *nested = [dest stringByAppendingPathComponent:subs.firstObject];
                if ([fm fileExistsAtPath:[nested stringByAppendingPathComponent:@"game_manifest.json"]]) {
                    NSString *tmp = [dest stringByAppendingString:@".nested_tmp"];
                    [fm moveItemAtPath:nested toPath:tmp error:nil];
                    [fm removeItemAtPath:dest error:nil];
                    [fm moveItemAtPath:tmp toPath:dest error:nil];
                }
            }
        }
    } else {
        if (scoped) [u stopAccessingSecurityScopedResource];
        [self showAlert:MCLoc(@"格式不支持", @"Unsupported Format")
                message:MCLoc(@"请选择打包后的游戏文件夹或 .zip 压缩包", @"Please choose a packed game folder or .zip archive.")];
        return;
    }

    if (![fm fileExistsAtPath:[dest stringByAppendingPathComponent:@"game_manifest.json"]]) {
        [self showAlert:MCLoc(@"缺少清单", @"Missing Manifest")
                message:MCLoc(@"所选目录中未找到 game_manifest.json，请先用 tools/pack_game.py 打包",
                              @"game_manifest.json not found in selected package. Pack the game with tools/pack_game.py first.")];
        return;
    }
    [self reloadLibrary];
}

#pragma mark - Resign & Launch

- (void)resignGame:(MCGameEntry *)g force:(BOOL)force completion:(void (^)(BOOL ok))done {
    UIAlertController *busy = [UIAlertController alertControllerWithTitle:MCLoc(@"正在端侧重签...", @"Re-signing Mach-O...")
                                                                  message:MCLoc(@"正在签名 Mach-O 模块", @"Signing game binaries on-device")
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:busy animated:YES completion:^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            int count = 0;
            char why[256] = "";
            int rc = mc_resign_game_dir(g.dirPath.fileSystemRepresentation,
                                        MCAppSupportDir().fileSystemRepresentation,
                                        self.hostTeam ? self.hostTeam.UTF8String : NULL,
                                        self.hostAppId ? self.hostAppId.UTF8String : NULL,
                                        force ? 1 : 0,
                                        &count, why, sizeof why);
            NSString *whyStr = rc != 0 ? @(why) : @"";
            dispatch_async(dispatch_get_main_queue(), ^{
                [busy dismissViewControllerAnimated:YES completion:^{
                    [self reloadLibrary];
                    if (rc != 0) {
                        [self showAlert:MCLoc(@"端侧自签失败", @"On-Device Signing Failed") message:whyStr];
                        if (done) done(NO);
                    } else {
                        if (!done) {
                            [self showAlert:MCLoc(@"签名完成", @"Signing Complete")
                                    message:[NSString stringWithFormat:MCLoc(@"已重签 %d 个 Mach-O 文件", @"Re-signed %d Mach-O file(s)"), count]];
                        }
                        if (done) done(YES);
                    }
                }];
            });
        });
    }];
}

- (void)launchGame:(MCGameEntry *)g coldBoot:(BOOL)coldBoot {
    void (^launchNow)(void) = ^{
        if (coldBoot) {
            NSDictionary *pending = @{@"game_dir": g.dirPath, @"manifest": g.manifest};
            NSData *jd = [NSJSONSerialization dataWithJSONObject:pending options:0 error:nil];
            [jd writeToFile:MCPendingLaunchPath() atomically:YES];
            [self showAlert:MCLoc(@"冷启动已就绪", @"Cold Boot Armed")
                    message:MCLoc(@"请上滑关闭 MatchBox 并重新打开，将直接冷启动该游戏。",
                                  @"Force-quit MatchBox and reopen it to cold-boot this game.")];
            return;
        }

        MCLanServerStop();
        [[MCGamepadNavigator shared] suspendForGameLaunch];
        MCCloudRegisterActiveGame(g.dirPath, g.manifest);

        NSString *dylibPath = nil, *err = nil;
        MCGuestMainFn entry = MCLoadAndResolveGuest(g.dirPath, g.manifest, &dylibPath, &err);
        if (!entry) {
            NSLog(@"MC launch failed (%@): %@", g.gameId, err ?: @"unknown");
            [[MCGamepadNavigator shared] start];
            [self showAlert:MCLoc(@"启动失败", @"Launch Failed")
                    message:err ?: MCLoc(@"未知加载错误", @"Unknown loader error")];
            return;
        }

        UIWindow *win = self.view.window;
        UIWindow *extWin = (ShimGetExternalDisplayMode() == 2) ? ShimGetExternalDisplayWindow() : nil;
        if (extWin) {
            NSString *dockSummary = [NSString stringWithFormat:@"%@", ShimEnhancerSummary() ?: @""];
            UIViewController *dockVC = nil;
            Class dockCls = NSClassFromString(@"MCConsoleDockViewController");
            if (dockCls) {
                dockVC = [dockCls new];
                [dockVC setValue:(g.manifest[@"name"] ?: g.gameId) forKey:@"gameTitle"];
                [dockVC setValue:dockSummary forKey:@"tvSummary"];
            }
            if (dockVC && self.navigationController) {
                [self.navigationController pushViewController:dockVC animated:NO];
            }
            ShimAttachGameHostWindow(extWin, dylibPath.fileSystemRepresentation);
            NSLog(@"MC launching guest %@ in TV-exclusive mode (%@ -> extWin=%p) at entry=%p",
                  g.gameId, dockSummary, extWin, (void *)entry);
        } else {
            ShimAttachGameHostWindow(win, dylibPath.fileSystemRepresentation);
            NSLog(@"MC launching guest %@ at entry=%p", g.gameId, (void *)entry);
        }

        CFRunLoopTimerRef t = CFRunLoopTimerCreateWithHandler(NULL, CFAbsoluteTimeGetCurrent() + 0.01, 0, 0, 0,
                                                              ^(__unused CFRunLoopTimerRef timer) {
            NSString *exePath = [NSBundle.mainBundle executablePath];
            char *arg0 = strdup(exePath.fileSystemRepresentation);
            char *argv[] = {arg0, NULL};
            entry(1, argv);
        });
        CFRunLoopAddTimer(CFRunLoopGetMain(), t, kCFRunLoopCommonModes);
        CFRelease(t);
    };

    void (^syncThenLaunch)(void) = ^{
        if (!MCCloudIsConfigured()) {
            launchNow();
            return;
        }
        MCCloudSyncGame(g.dirPath, g.manifest, YES, ^(BOOL ok, MCCloudSyncStats stats, NSString *summary) {
            (void)ok; (void)stats;
            NSLog(@"MC pre-launch cloud pull: %@", summary);
            launchNow();
        });
    };

    if (g.needsResign) {
        [self resignGame:g force:NO completion:^(BOOL ok) {
            if (ok) syncThenLaunch();
        }];
    } else {
        syncThenLaunch();
    }
}

@end

@interface MCConsoleDockViewController : GCEventViewController
@property (nonatomic, copy) NSString *gameTitle;
@property (nonatomic, copy) NSString *tvSummary;
@property (nonatomic, strong) UIView *contentCard;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UILabel *wakeHintLabel;
@property (nonatomic) BOOL oledBlackOut;
@end

@implementation MCConsoleDockViewController
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (void)viewDidLoad {
    [super viewDidLoad];
    self.controllerUserInteractionEnabled = NO;
    self.view.backgroundColor = [UIColor colorWithRed:0.03 green:0.04 blue:0.06 alpha:1.0];

    MCGlassSurfaceView *card = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemUltraThinMaterialDark
                                                                cornerRadius:24];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:card];
    self.contentCard = card;

    UILabel *badge = [UILabel new];
    badge.translatesAutoresizingMaskIntoConstraints = NO;
    badge.text = MCLoc(@"TV CONSOLE DOCK · 电视独占输出中", @"TV CONSOLE DOCK · TV-ONLY OUTPUT");
    badge.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
    badge.textColor = [UIColor colorWithRed:0.42 green:0.94 blue:0.88 alpha:1.0];
    badge.textAlignment = NSTextAlignmentCenter;

    UILabel *title = [UILabel new];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = self.gameTitle.length ? self.gameTitle : @"MatchBox";
    title.font = [UIFont systemFontOfSize:26 weight:UIFontWeightBold];
    title.textColor = UIColor.whiteColor;
    title.textAlignment = NSTextAlignmentCenter;
    self.titleLabel = title;

    UILabel *detail = [UILabel new];
    detail.translatesAutoresizingMaskIntoConstraints = NO;
    detail.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightMedium];
    detail.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    detail.textAlignment = NSTextAlignmentCenter;
    detail.numberOfLines = 0;
    self.detailLabel = detail;

    MCGlassButton *blackBtn = [MCGlassButton buttonWithTitle:MCLoc(@"纯黑息屏省电模式 (轻触恢复)", @"OLED Blackout Power-Save (Tap to Wake)")
                                                  symbolName:@"moon.fill"
                                                       style:MCGlassButtonStyleGlass];
    blackBtn.translatesAutoresizingMaskIntoConstraints = NO;
    blackBtn.accentColor = [UIColor colorWithRed:0.42 green:0.94 blue:0.88 alpha:1.0];
    [blackBtn addTarget:self action:@selector(toggleBlackMode) forControlEvents:UIControlEventTouchUpInside];

    [card.contentContainer addSubview:badge];
    [card.contentContainer addSubview:title];
    [card.contentContainer addSubview:detail];
    [card.contentContainer addSubview:blackBtn];

    UILabel *wake = [UILabel new];
    wake.translatesAutoresizingMaskIntoConstraints = NO;
    wake.text = MCLoc(@"电视独占输出中 · 轻触屏幕唤醒控制面板", @"TV-Only Output Active · Tap Screen to Wake Dock");
    wake.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    wake.textColor = [UIColor colorWithWhite:1.0 alpha:0.22];
    wake.textAlignment = NSTextAlignmentCenter;
    wake.hidden = YES;
    [self.view addSubview:wake];
    self.wakeHintLabel = wake;

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleWakeTap)];
    [self.view addGestureRecognizer:tap];

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [card.widthAnchor constraintLessThanOrEqualToConstant:620],
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:24],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.trailingAnchor constant:-24],

        [badge.topAnchor constraintEqualToAnchor:card.contentContainer.topAnchor constant:26],
        [badge.leadingAnchor constraintEqualToAnchor:card.contentContainer.leadingAnchor constant:28],
        [badge.trailingAnchor constraintEqualToAnchor:card.contentContainer.trailingAnchor constant:-28],

        [title.topAnchor constraintEqualToAnchor:badge.bottomAnchor constant:10],
        [title.leadingAnchor constraintEqualToAnchor:badge.leadingAnchor],
        [title.trailingAnchor constraintEqualToAnchor:badge.trailingAnchor],

        [detail.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:12],
        [detail.leadingAnchor constraintEqualToAnchor:badge.leadingAnchor],
        [detail.trailingAnchor constraintEqualToAnchor:badge.trailingAnchor],

        [blackBtn.topAnchor constraintEqualToAnchor:detail.bottomAnchor constant:20],
        [blackBtn.centerXAnchor constraintEqualToAnchor:card.contentContainer.centerXAnchor],
        [blackBtn.bottomAnchor constraintEqualToAnchor:card.contentContainer.bottomAnchor constant:-26],

        [wake.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [wake.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-28],
    ]];
    [self refreshInfo];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(refreshInfo)
                                               name:@"SHIMDisplaySnapshotDidChangeNotification"
                                             object:nil];
}
- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}
- (void)refreshInfo {
    NSDictionary *ht = ShimGetAutoHDRTelemetry() ?: @{};
    long w = [ht[@"target_w"] longValue];
    long h = [ht[@"target_h"] longValue];
    long hz = [ht[@"target_hz"] longValue];
    self.detailLabel.text = [NSString stringWithFormat:
        MCLoc(@"目标屏幕: %ld×%ld @ %ldHz\n"
              "本机已停止重复渲染，手柄与键盘输入保持全速响应\n"
              "%@",
              @"Target Display: %ld×%ld @ %ldHz\n"
              "Internal double-rendering paused; controller & keyboard stay responsive\n"
              "%@"),
        w, h, hz, self.tvSummary ?: (ShimEnhancerSummary() ?: @"")];
}
- (void)toggleBlackMode {
    self.oledBlackOut = YES;
    self.view.backgroundColor = UIColor.blackColor;
    self.contentCard.hidden = YES;
    self.wakeHintLabel.hidden = NO;
}
- (void)handleWakeTap {
    if (!self.oledBlackOut) return;
    self.oledBlackOut = NO;
    self.view.backgroundColor = [UIColor colorWithRed:0.03 green:0.04 blue:0.06 alpha:1.0];
    self.contentCard.hidden = NO;
    self.wakeHintLabel.hidden = YES;
}
- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    UIViewController *root = ShimGetRootVC();
    if (root && root != self) {
        [root pressesBegan:presses withEvent:event];
        return;
    }
    [super pressesBegan:presses withEvent:event];
}
- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    UIViewController *root = ShimGetRootVC();
    if (root && root != self) {
        [root pressesEnded:presses withEvent:event];
        return;
    }
    [super pressesEnded:presses withEvent:event];
}
@end

@interface MCExternalMetalView : UIView
@property (nonatomic, readonly) CAMetalLayer *metalLayer;
@end

@implementation MCExternalMetalView
+ (Class)layerClass { return CAMetalLayer.class; }
- (CAMetalLayer *)metalLayer { return (CAMetalLayer *)self.layer; }
@end

@interface MCExternalMirrorViewController : UIViewController
@property (nonatomic, strong) UIView *standbyCard;
@property (nonatomic, strong) UILabel *standbyTitleLabel;
@property (nonatomic, strong) UILabel *standbyDetailLabel;
@property (nonatomic) BOOL gameActive;
- (CAMetalLayer *)metalLayer;
- (void)syncMetalDrawableSize;
@end

@implementation MCExternalMirrorViewController
- (void)loadView {
    MCExternalMetalView *mv = [[MCExternalMetalView alloc] initWithFrame:CGRectZero];
    mv.backgroundColor = UIColor.blackColor;
    self.view = mv;
}
- (CAMetalLayer *)metalLayer {
    return ((MCExternalMetalView *)self.view).metalLayer;
}
- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}
- (void)configureInitialEDRForScreen:(UIScreen *)scr {
    const char *fExt = getenv("SHIM_FORCE_EXT_EDR");
    BOOL forceExtEDR = (fExt && fExt[0] && fExt[0] != '0');
    if ((!scr || scr.potentialEDRHeadroom <= 1.05) && !forceExtEDR) return;
    CAMetalLayer *ml = self.metalLayer;
    if (ml.pixelFormat != MTLPixelFormatRGBA16Float) {
        ml.pixelFormat = MTLPixelFormatRGBA16Float;
    }
    if (!ml.wantsExtendedDynamicRangeContent) {
        ml.wantsExtendedDynamicRangeContent = YES;
    }
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearSRGB);
    if (cs) {
        if (ml.colorspace != cs) ml.colorspace = cs;
        CGColorSpaceRelease(cs);
    }
}
- (void)viewDidLoad {
    [super viewDidLoad];
    CAMetalLayer *ml = self.metalLayer;
    ml.device = MTLCreateSystemDefaultDevice();
    ml.framebufferOnly = NO;
    ml.maximumDrawableCount = 3;
    [self configureInitialEDRForScreen:self.view.window.windowScene.screen];

    UIView *card = [UIView new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.11 alpha:0.88];
    card.layer.cornerRadius = 24;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    [self.view addSubview:card];
    self.standbyCard = card;

    UILabel *t = [UILabel new];
    t.translatesAutoresizingMaskIntoConstraints = NO;
    t.font = [UIFont systemFontOfSize:26 weight:UIFontWeightBold];
    t.textColor = [UIColor colorWithRed:0.42 green:0.94 blue:0.88 alpha:1.0];
    t.textAlignment = NSTextAlignmentCenter;
    t.text = MCLoc(@"MatchBox 外屏 HDR 镜像已就绪", @"MatchBox External HDR Mirror Ready");
    self.standbyTitleLabel = t;

    UILabel *d = [UILabel new];
    d.translatesAutoresizingMaskIntoConstraints = NO;
    d.font = [UIFont monospacedSystemFontOfSize:16 weight:UIFontWeightMedium];
    d.textColor = [UIColor colorWithWhite:0.88 alpha:1.0];
    d.textAlignment = NSTextAlignmentCenter;
    d.numberOfLines = 0;
    self.standbyDetailLabel = d;

    [card addSubview:t];
    [card addSubview:d];
    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [card.widthAnchor constraintLessThanOrEqualToConstant:720],
        [t.topAnchor constraintEqualToAnchor:card.topAnchor constant:28],
        [t.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:34],
        [t.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-34],
        [d.topAnchor constraintEqualToAnchor:t.bottomAnchor constant:12],
        [d.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:34],
        [d.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-34],
        [d.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-28],
    ]];

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(refreshStandbyText)
                                               name:@"SHIMDisplaySnapshotDidChangeNotification"
                                             object:nil];

    __weak typeof(self) weakSelf = self;
    ShimSetExternalMirrorActivityHandler(^(BOOL active) {
        __strong typeof(weakSelf) ss = weakSelf;
        if (!ss) return;
        ss.gameActive = active;
        ss.standbyCard.hidden = active;
    });
    [self refreshStandbyText];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self syncMetalDrawableSize];
}
- (void)syncMetalDrawableSize {
    CAMetalLayer *ml = self.metalLayer;
    UIScreen *scr = self.view.window.windowScene.screen;
    [self configureInitialEDRForScreen:scr];
    CGFloat sc = (scr && scr.nativeScale > 0.1) ? scr.nativeScale : MAX(1.0, self.traitCollection.displayScale);
    ml.contentsScale = sc;
    CGSize sz = self.view.bounds.size;
    if (sz.width >= 32.0 && sz.height >= 32.0) {
        CGFloat pw = floor(sz.width * sc + 0.5);
        CGFloat ph = floor(sz.height * sc + 0.5);
        if (scr && scr.nativeBounds.size.width >= 64.0 && scr.nativeBounds.size.height >= 64.0) {
            CGSize nb = scr.nativeBounds.size;
            CGFloat natW = (sz.width >= sz.height) ? MAX(nb.width, nb.height) : MIN(nb.width, nb.height);
            CGFloat natH = (sz.width >= sz.height) ? MIN(nb.width, nb.height) : MAX(nb.width, nb.height);
            if (pw > natW || ph > natH) {
                CGFloat k = MIN(natW / pw, natH / ph);
                pw = floor(pw * k + 0.5);
                ph = floor(ph * k + 0.5);
            }
        }
        if (pw >= 64.0 && ph >= 64.0 &&
            (fabs(ml.drawableSize.width - pw) > 1.0 || fabs(ml.drawableSize.height - ph) > 1.0)) {
            ml.drawableSize = CGSizeMake(pw, ph);
        }
    }
    [self refreshStandbyText];
}
- (void)refreshStandbyText {
    self.standbyCard.hidden = self.gameActive;
    UIScreen *scr = self.view.window.windowScene.screen;
    NSDictionary *ht = ShimGetAutoHDRTelemetry() ?: @{};
    CGSize px = scr ? scr.nativeBounds.size : self.metalLayer.drawableSize;
    NSInteger hz = scr ? scr.maximumFramesPerSecond : [ht[@"ext_hz"] integerValue];
    double curEDR = scr ? (double)scr.currentEDRHeadroom : [ht[@"ext_current_edr"] doubleValue];
    double potEDR = scr ? (double)scr.potentialEDRHeadroom : [ht[@"ext_potential_edr"] doubleValue];
    NSString *mode = ht[@"mode"] ?: @"standard";
    BOOL tvOnly = (ShimGetExternalDisplayMode() == 2);
    self.standbyTitleLabel.text = tvOnly
        ? MCLoc(@"MatchBox 电视独占输出已就绪", @"MatchBox TV-Only Output Ready")
        : MCLoc(@"MatchBox 外屏 HDR 镜像已就绪", @"MatchBox External HDR Mirror Ready");
    NSString *text = [NSString stringWithFormat:
        MCLoc(@"外屏分辨率: %.0f×%.0f @ %ldHz\n"
              "外屏 EDR 净空: %.2fx (峰值上限 %.2fx) · Auto HDR: %@\n"
              "%@",
              @"External Resolution: %.0f×%.0f @ %ldHz\n"
              "External EDR Headroom: %.2fx (peak %.2fx) · Auto HDR: %@\n"
              "%@"),
        MAX(px.width, px.height), MIN(px.width, px.height), (long)MAX(30, hz),
        curEDR, potEDR, mode,
        tvOnly ? MCLoc(@"启动游戏后，将直接全屏渲染至本电视", @"Launch a game to render fullscreen directly on this TV")
               : MCLoc(@"启动游戏后，画面将自动同步至本屏", @"Launch a game to mirror frames automatically to this display")];
    self.standbyDetailLabel.text = text;
    static NSString *sLastStandbyLog = nil;
    NSString *oneLine = [text stringByReplacingOccurrencesOfString:@"\n" withString:@" | "];
    if (!sLastStandbyLog || ![sLastStandbyLog isEqualToString:oneLine]) {
        sLastStandbyLog = [oneLine copy];
        NSLog(@"MC external mirror standby: %@", sLastStandbyLog);
    }
}
@end

@interface MCExternalMirrorSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) MCExternalMirrorViewController *mirrorVC;
@end

@implementation MCExternalMirrorSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)session; (void)options;
    UIWindowScene *ws = (UIWindowScene *)scene;
    UIWindow *w = [[UIWindow alloc] initWithWindowScene:ws];
    MCExternalMirrorViewController *vc = [MCExternalMirrorViewController new];
    w.rootViewController = vc;
    [w makeKeyAndVisible];
    self.window = w;
    self.mirrorVC = vc;
    [vc syncMetalDrawableSize];
    ShimRegisterExternalMirrorLayer(vc.metalLayer, ws.screen);
    ShimRegisterExternalDisplayHost(w, ws.screen);
    NSLog(@"MC external mirror scene connected (%@ @ %ldHz potEDR=%.2f)",
          NSStringFromCGSize(ws.coordinateSpace.bounds.size),
          (long)ws.screen.maximumFramesPerSecond,
          (double)ws.screen.potentialEDRHeadroom);
    __weak MCExternalMirrorViewController *weakVC = vc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        ShimRefreshScreenSnapshotNow();
        [weakVC refreshStandbyText];
    });
}
- (void)windowScene:(UIWindowScene *)windowScene
didUpdateCoordinateSpace:(id<UICoordinateSpace>)previousCoordinateSpace
interfaceOrientation:(UIInterfaceOrientation)previousInterfaceOrientation
    traitCollection:(UITraitCollection *)previousTraitCollection {
    (void)windowScene; (void)previousCoordinateSpace;
    (void)previousInterfaceOrientation; (void)previousTraitCollection;
    [self.mirrorVC syncMetalDrawableSize];
    ShimRefreshScreenSnapshotNow();
}
- (void)sceneDidDisconnect:(UIScene *)scene {
    (void)scene;
    UIViewController *gameVC = ShimGetRootVC();
    if (gameVC && self.window && self.window.rootViewController == gameVC && gMainIpadWindow) {
        gMainIpadWindow.rootViewController = gameVC;
        [gMainIpadWindow makeKeyAndVisible];
        ShimSetActiveGameScreen(gMainIpadWindow.windowScene.screen);
    }
    ShimSetExternalMirrorActivityHandler(nil);
    ShimRegisterExternalMirrorLayer(nil, nil);
    ShimRegisterExternalDisplayHost(nil, nil);
    self.window = nil;
    self.mirrorVC = nil;
    ShimRefreshScreenSnapshotNow();
    NSLog(@"MC external mirror scene disconnected");
}
@end

@interface MCSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation MCSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)session; (void)options;
    UIWindowScene *ws = (UIWindowScene *)scene;
    MCWindow *w = [[MCWindow alloc] initWithWindowScene:ws];
    MCLibraryViewController *vc = [MCLibraryViewController new];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.navigationBarHidden = YES;
    w.rootViewController = nav;
    [w makeKeyAndVisible];
    self.window = w;
    gMainIpadWindow = w;
    ShimRegisterExternalAccessoryOnVC(nav);
    ShimRefreshScreenSnapshotNow();
}
- (void)windowScene:(UIWindowScene *)windowScene
didUpdateCoordinateSpace:(id<UICoordinateSpace>)previousCoordinateSpace
interfaceOrientation:(UIInterfaceOrientation)previousInterfaceOrientation
    traitCollection:(UITraitCollection *)previousTraitCollection {
    (void)windowScene; (void)previousCoordinateSpace;
    (void)previousInterfaceOrientation; (void)previousTraitCollection;
    ShimRefreshScreenSnapshotNow();
}
- (void)sceneWillResignActive:(UIScene *)scene {
    (void)scene;
    MCCloudTriggerActiveGamePushIfNeeded("sceneWillResignActive");
}
- (void)sceneDidEnterBackground:(UIScene *)scene {
    (void)scene;
    MCCloudTriggerActiveGamePushIfNeeded("sceneDidEnterBackground");
}
@end

@interface MCAppDelegate : UIResponder <UIApplicationDelegate>
@end

@implementation MCAppDelegate
- (UISceneConfiguration *)application:(UIApplication *)application
configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession
                             options:(UISceneConnectionOptions *)options {
    (void)application;
    BOOL wantExternal = [connectingSceneSession.role isEqualToString:UIWindowSceneSessionRoleExternalDisplayNonInteractive];
    if (!wantExternal) {
        for (NSUserActivity *act in options.userActivities) {
            if ([act.activityType isEqualToString:@"com.macosgametoios.maccontainer.externalMirror"]) {
                wantExternal = YES;
                break;
            }
        }
    }
    if (wantExternal) {
        UISceneConfiguration *cfg = [[UISceneConfiguration alloc] initWithName:@"ExternalMirror"
                                                                    sessionRole:connectingSceneSession.role];
        cfg.delegateClass = MCExternalMirrorSceneDelegate.class;
        return cfg;
    }
    UISceneConfiguration *cfg = [[UISceneConfiguration alloc] initWithName:@"Default"
                                                                sessionRole:connectingSceneSession.role];
    cfg.delegateClass = MCSceneDelegate.class;
    return cfg;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        NSString *pendingPath = MCPendingLaunchPath();
        if ([NSFileManager.defaultManager fileExistsAtPath:pendingPath]) {
            NSData *pd = [NSData dataWithContentsOfFile:pendingPath];
            [NSFileManager.defaultManager removeItemAtPath:pendingPath error:nil];
            NSDictionary *pending = pd ? [NSJSONSerialization JSONObjectWithData:pd options:0 error:nil] : nil;
            NSString *gameDir = pending[@"game_dir"];
            NSDictionary *manifest = pending[@"manifest"];
            if ([gameDir isKindOfClass:NSString.class] && [manifest isKindOfClass:NSDictionary.class]) {
                NSString *dylibPath = nil, *err = nil;
                MCGuestMainFn entry = MCLoadAndResolveGuest(gameDir, manifest, &dylibPath, &err);
                if (entry) {
                    NSLog(@"MC cold-booting %@ (%@)", gameDir.lastPathComponent, dylibPath.lastPathComponent);
                    return entry(argc, argv);
                }
                [err ?: @"Cold-boot dlopen failed" writeToFile:MCLastErrorPath()
                                                    atomically:YES
                                                      encoding:NSUTF8StringEncoding
                                                         error:nil];
                NSLog(@"MC cold-boot error: %@", err);
            }
        }
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(MCAppDelegate.class));
    }
}
