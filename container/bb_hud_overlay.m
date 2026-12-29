// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "bb_hud_overlay.h"
#import <Metal/Metal.h>
#import <GameController/GameController.h>
#import "bb_haptics.h"
#import "bb_fingerprint.h"
#import "preflight_guard.h"
#import "builtin_jit.h"
#import "controller_haptics.h"
#import "gamepad_bus.h"
#import "mc_i18n.h"

#include <TargetConditionals.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/sysctl.h>
#include <zlib.h>
#if defined(__APPLE__) && TARGET_OS_IPHONE && __has_include(<os/proc.h>)
#include <os/proc.h>
#endif

NSString *const MCAutoHideVirtualPadDefaultsKey = @"MCAutoHideVirtualPadOnController";
static NSString *g_simulatedPhysicalPadName = nil;

BOOL MCAutoHideVirtualPadEnabled(void) {
    id val = [NSUserDefaults.standardUserDefaults objectForKey:MCAutoHideVirtualPadDefaultsKey];
    if (val == nil) return YES;
    return [val boolValue];
}

void MCSetAutoHideVirtualPadEnabled(BOOL enabled) {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:MCAutoHideVirtualPadDefaultsKey];
    [NSUserDefaults.standardUserDefaults synchronize];
}

void MCSetSimulatedPhysicalControllerName(NSString * _Nullable name) {
    g_simulatedPhysicalPadName = name.length ? [name copy] : nil;
}

NSString * _Nullable MCPrimaryPhysicalControllerName(void) {
    if (g_simulatedPhysicalPadName.length) {
        return g_simulatedPhysicalPadName;
    }
    const char *simEnv = getenv("MC_SIMULATE_PHYSICAL_CONTROLLER");
    if (simEnv && simEnv[0] != '\0' && strcmp(simEnv, "0") != 0) {
        return [NSString stringWithUTF8String:simEnv];
    }
    for (GCController *c in GCController.controllers) {
        if (!c || (c.extendedGamepad == nil && c.microGamepad == nil)) continue;
        NSString *ven = c.vendorName ?: @"";
        NSString *cat = c.productCategory ?: @"";
        NSString *venLow = ven.lowercaseString;
        NSString *catLow = cat.lowercaseString;
        if ([venLow containsString:@"virtual"] || [catLow containsString:@"virtual"]) continue;
        if (ven.length) return ven;
        if (cat.length) return cat;
        return @"Controller";
    }
    if ([[MCGamepadBus shared] ns2Connected]) {
        return @"Switch 2 Controller";
    }
    return nil;
}

BOOL MCHasPhysicalControllerConnected(void) {
    return MCPrimaryPhysicalControllerName().length > 0;
}

static uint32_t bb_round_even(double v) {
    uint32_t r = (uint32_t)(llround(v / 2.0) * 2LL);
    return r >= 2u ? r : 2u;
}

static uint32_t bb_round_mult4(double v) {
    uint32_t r = (uint32_t)(llround(v / 4.0) * 4LL);
    return r >= 4u ? r : 4u;
}

static uint32_t bb_ceil_mult4(double v) {
    uint32_t r = (uint32_t)(ceil(v / 4.0) * 4.0);
    return r >= 4u ? r : 4u;
}

static void BBQueryLandscapeNativePixels(uint32_t *outW, uint32_t *outH) {
    CGSize nativeSize = CGSizeZero;
    for (UIScene *cand in UIApplication.sharedApplication.connectedScenes) {
        if ([cand isKindOfClass:UIWindowScene.class]) {
            UIWindowScene *ws = (UIWindowScene *)cand;
            if (ws.screen) {
                nativeSize = ws.screen.nativeBounds.size;
                if (cand.activationState == UISceneActivationStateForegroundActive) break;
            }
        }
    }
    if (nativeSize.width <= 0 || nativeSize.height <= 0) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        nativeSize = UIScreen.mainScreen.nativeBounds.size;
#pragma clang diagnostic pop
    }
    if (nativeSize.width <= 0 || nativeSize.height <= 0) {
        *outW = 2736u;
        *outH = 1260u;
        return;
    }
    double big = fmax(nativeSize.width, nativeSize.height);
    double small = fmin(nativeSize.width, nativeSize.height);
    *outW = bb_round_even(big);
    *outH = bb_round_even(small);
}

static NSString *BBPresetKey(BBProfilePreset preset) {
    switch (preset) {
        case BBProfilePresetLow1080: return @"low_1080";
        case BBProfilePresetBal1080: return @"bal_1080";
        case BBProfilePresetRet1260: return @"ret_1260";
        case BBProfilePresetCompat540: return @"compat_540";
        case BBProfilePresetHigh1080: return @"high_1080";
        case BBProfilePresetNative1080: return @"native_1080";
    }
    return @"bal_1080";
}

static BBProfilePreset BBPresetFromString(NSString *s, BOOL highMem) {
    if ([s isEqualToString:@"low_1080"]) return highMem ? BBProfilePresetLow1080 : BBProfilePresetCompat540;
    if ([s isEqualToString:@"bal_1080"]) return highMem ? BBProfilePresetBal1080 : BBProfilePresetCompat540;
    if ([s isEqualToString:@"high_1080"]) return highMem ? BBProfilePresetHigh1080 : BBProfilePresetCompat540;
    if ([s isEqualToString:@"native_1080"]) return highMem ? BBProfilePresetNative1080 : BBProfilePresetCompat540;
    if ([s isEqualToString:@"ret_1260"]) return highMem ? BBProfilePresetRet1260 : BBProfilePresetCompat540;
    if ([s isEqualToString:@"compat_540"]) return BBProfilePresetCompat540;
    return highMem ? BBProfilePresetBal1080 : BBProfilePresetCompat540;
}

void BBMachBoxComputeDimensions(BBProfilePreset preset,
                                uint32_t aspectMode,
                                uint32_t *outRenderW,
                                uint32_t *outRenderH,
                                uint32_t *outOutputW,
                                uint32_t *outOutputH) {
    uint32_t rw = 960, rh = 540, ow = 1920, oh = 1080;
    switch (preset) {
        case BBProfilePresetLow1080:
            rw = 640; rh = 360; ow = 1920; oh = 1080;
            break;
        case BBProfilePresetBal1080:
            rw = 960; rh = 540; ow = 1920; oh = 1080;
            break;
        case BBProfilePresetHigh1080:
            rw = 1280; rh = 720; ow = 1920; oh = 1080;
            break;
        case BBProfilePresetNative1080:
            rw = 1920; rh = 1080; ow = 1920; oh = 1080;
            break;
        case BBProfilePresetRet1260:
            /* 1124x632 aligns height to multiple of 4 (matches MetalFX / Gnm alignment). */
            rw = 1124; rh = 632; ow = 2240; oh = 1260;
            break;
        case BBProfilePresetCompat540:
            rw = 640; rh = 360; ow = 960; oh = 540;
            break;
    }
    if (aspectMode == BB_MACHBOX_ASPECT_AUTO) {
        uint32_t scrW = 2736u, scrH = 1260u;
        BBQueryLandscapeNativePixels(&scrW, &scrH);
        const double ratio = (double)scrW / (double)scrH;
        if (preset == BBProfilePresetCompat540) {
            oh = 540u;
            ow = bb_round_mult4((double)oh * ratio);
        } else {
            ow = scrW;
            oh = scrH;
        }
        rw = bb_round_mult4((double)rh * ((double)ow / (double)oh));
        /* Clamp BOTH axes so MetalFX upscale ratio never exceeds hardware 3.0x limit. */
        const uint32_t minRH = bb_ceil_mult4((double)oh / 3.0);
        const uint32_t minRW = bb_ceil_mult4((double)ow / 3.0);
        if (rh < minRH) {
            rh = minRH;
            rw = bb_round_mult4((double)rh * ((double)ow / (double)oh));
        }
        if (rw < minRW) {
            rw = minRW;
            rh = bb_round_mult4((double)rw * ((double)oh / (double)ow));
        }
    }
    if (rw == 1920u && rh == 1080u) {
        rw = 1916u;
        rh = 1076u;
    }
    if (outRenderW) *outRenderW = rw;
    if (outRenderH) *outRenderH = rh;
    if (outOutputW) *outOutputW = ow;
    if (outOutputH) *outOutputH = oh;
}

NSString *BBMachBoxProfilePath(NSString *dataDir) {
    if (!dataDir.length) return nil;
    return [dataDir stringByAppendingPathComponent:@"machbox_bb_profile.json"];
}

static NSString *BBProfilePath(NSString *dataDir) {
    return BBMachBoxProfilePath(dataDir);
}


NSString *BBMachBoxGameInfoLine(NSString *dataDir) {
    char tid[32] = "", contentId[128] = "", title[128] = "", ver[32] = "";
    NSArray<NSString *> *rel = @[@"sce_sys/param.sfo", @"CUSA03173/sce_sys/param.sfo", @"app0/sce_sys/param.sfo"];
    for (NSString *r in rel) {
        NSString *path = [dataDir stringByAppendingPathComponent:r];
        if (![NSFileManager.defaultManager fileExistsAtPath:path]) continue;
        if (bb_fingerprint_parse_param_sfo(path.fileSystemRepresentation, tid, sizeof(tid),
                                           contentId, sizeof(contentId), title, sizeof(title),
                                           ver, sizeof(ver)) == 0) {
            break;
        }
    }
    NSString *tidStr = tid[0] ? @(tid) : @"CUSA03173";
    NSString *verStr = ver[0] ? @(ver) : @"1.09";
    if (![verStr.lowercaseString hasPrefix:@"v"]) verStr = [@"v" stringByAppendingString:verStr];
    NSString *titleStr = title[0] ? @(title) : @"Bloodborne";
    return [NSString stringWithFormat:@"%@ · %@ · %@", titleStr, tidStr, verStr];
}

static void BBZipAppendLE16(NSMutableData *d, uint16_t v) {
    uint8_t b[2] = {(uint8_t)(v & 0xFFu), (uint8_t)((v >> 8) & 0xFFu)};
    [d appendBytes:b length:2];
}
static void BBZipAppendLE32(NSMutableData *d, uint32_t v) {
    uint8_t b[4] = {(uint8_t)(v & 0xFFu), (uint8_t)((v >> 8) & 0xFFu),
                    (uint8_t)((v >> 16) & 0xFFu), (uint8_t)((v >> 24) & 0xFFu)};
    [d appendBytes:b length:4];
}

/* Minimal standards-compliant stored ZIP writer (savedata is small). */
static NSURL * _Nullable BBWriteSavesZip(NSString *savedataDir, NSError **outError) {
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:savedataDir isDirectory:&isDir] || !isDir) {
        if (outError) *outError = [NSError errorWithDomain:@"MachBoxBloodborne" code:2 userInfo:@{
            NSLocalizedDescriptionKey: MCLoc(@"未找到血源存档目录（user/savedata）；请先进入游戏创建存档。",
                                             @"Bloodborne save directory (user/savedata) not found; create a save in-game first.")}];
        return nil;
    }
    NSArray<NSURL *> *files = [fm enumeratorAtURL:[NSURL fileURLWithPath:savedataDir]
                       includingPropertiesForKeys:@[NSURLIsRegularFileKey]
                                          options:NSDirectoryEnumerationSkipsHiddenFiles
                                     errorHandler:nil].allObjects;
    NSMutableData *zip = [NSMutableData data];
    NSMutableData *central = [NSMutableData data];
    NSDateComponents *dc = [NSCalendar.currentCalendar components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay | NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond
                                                         fromDate:NSDate.date];
    uint16_t dosTime = (uint16_t)((dc.hour << 11) | (dc.minute << 5) | (dc.second >> 1));
    uint16_t dosDate = (uint16_t)(((MAX(1980, dc.year) - 1980) << 9) | (dc.month << 5) | dc.day);
    NSUInteger count = 0;
    for (NSURL *url in files) {
        NSNumber *reg = nil;
        [url getResourceValue:&reg forKey:NSURLIsRegularFileKey error:nil];
        if (!reg.boolValue) continue;
        NSData *data = [NSData dataWithContentsOfURL:url];
        if (!data) continue;
        NSString *rel = [url.path substringFromIndex:savedataDir.length];
        while ([rel hasPrefix:@"/"]) rel = [rel substringFromIndex:1];
        NSString *entry = [@"savedata" stringByAppendingPathComponent:rel];
        NSData *name = [entry dataUsingEncoding:NSUTF8StringEncoding];
        if (!name.length || name.length > 0xFFFF || data.length > 0xFFFFFFFFULL) continue;
        uint32_t crc = (uint32_t)crc32(0L, data.bytes, (uInt)data.length);
        uint32_t off = (uint32_t)zip.length;
        BBZipAppendLE32(zip, 0x04034b50u);
        BBZipAppendLE16(zip, 20);
        BBZipAppendLE16(zip, 0x0800); // UTF-8 names
        BBZipAppendLE16(zip, 0);
        BBZipAppendLE16(zip, dosTime);
        BBZipAppendLE16(zip, dosDate);
        BBZipAppendLE32(zip, crc);
        BBZipAppendLE32(zip, (uint32_t)data.length);
        BBZipAppendLE32(zip, (uint32_t)data.length);
        BBZipAppendLE16(zip, (uint16_t)name.length);
        BBZipAppendLE16(zip, 0);
        [zip appendData:name];
        [zip appendData:data];

        BBZipAppendLE32(central, 0x02014b50u);
        BBZipAppendLE16(central, 20);
        BBZipAppendLE16(central, 20);
        BBZipAppendLE16(central, 0x0800);
        BBZipAppendLE16(central, 0);
        BBZipAppendLE16(central, dosTime);
        BBZipAppendLE16(central, dosDate);
        BBZipAppendLE32(central, crc);
        BBZipAppendLE32(central, (uint32_t)data.length);
        BBZipAppendLE32(central, (uint32_t)data.length);
        BBZipAppendLE16(central, (uint16_t)name.length);
        BBZipAppendLE16(central, 0);
        BBZipAppendLE16(central, 0);
        BBZipAppendLE16(central, 0);
        BBZipAppendLE16(central, 0);
        BBZipAppendLE32(central, 0);
        BBZipAppendLE32(central, off);
        [central appendData:name];
        count++;
    }
    if (count == 0) {
        if (outError) *outError = [NSError errorWithDomain:@"MachBoxBloodborne" code:3 userInfo:@{
            NSLocalizedDescriptionKey: MCLoc(@"存档目录为空，没有可导出的文件。", @"Save directory is empty; nothing to export.")}];
        return nil;
    }
    uint32_t centralOff = (uint32_t)zip.length;
    [zip appendData:central];
    BBZipAppendLE32(zip, 0x06054b50u);
    BBZipAppendLE16(zip, 0);
    BBZipAppendLE16(zip, 0);
    BBZipAppendLE16(zip, (uint16_t)count);
    BBZipAppendLE16(zip, (uint16_t)count);
    BBZipAppendLE32(zip, (uint32_t)central.length);
    BBZipAppendLE32(zip, centralOff);
    BBZipAppendLE16(zip, 0);

    NSDateFormatter *df = [NSDateFormatter new];
    df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    df.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *name = [NSString stringWithFormat:@"Bloodborne-Saves-%@.zip", [df stringFromDate:NSDate.date]];
    NSURL *out = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];
    if (![zip writeToURL:out options:NSDataWritingAtomic error:outError]) return nil;
    return out;
}

BOOL BBMachBoxShareSaves(UIViewController *presenter, NSString *dataDir, UIView * _Nullable anchor, NSError **outError) {
    if (!presenter || !dataDir.length) return NO;
    char userBuf[PATH_MAX] = "";
    if (bb_fingerprint_resolve_user_dir(dataDir.fileSystemRepresentation, NULL, userBuf, sizeof(userBuf)) < 0) {
        if (outError) *outError = [NSError errorWithDomain:@"MachBoxBloodborne" code:1 userInfo:@{
            NSLocalizedDescriptionKey: MCLoc(@"无法定位血源用户目录。", @"Cannot resolve the Bloodborne user directory.")}];
        return NO;
    }
    NSString *savedata = [@(userBuf) stringByAppendingPathComponent:@"savedata"];
    NSURL *zip = BBWriteSavesZip(savedata, outError);
    if (!zip) return NO;
    UIActivityViewController *av = [[UIActivityViewController alloc] initWithActivityItems:@[zip] applicationActivities:nil];
    UIPopoverPresentationController *pop = av.popoverPresentationController;
    if (pop) {
        pop.sourceView = anchor ?: presenter.view;
        pop.sourceRect = anchor ? anchor.bounds : CGRectMake(CGRectGetMidX(presenter.view.bounds),
                                                             CGRectGetMidY(presenter.view.bounds), 1, 1);
    }
    [presenter presentViewController:av animated:YES completion:nil];
    return YES;
}

void BBMachBoxQueryScreenEDR(UIWindowScene * _Nullable scene, float * _Nullable outCurrent, float * _Nullable outPotential) {
    UIScreen *scr = scene.screen;
    if (!scr) {
        for (UIScene *cand in UIApplication.sharedApplication.connectedScenes) {
            if ([cand isKindOfClass:UIWindowScene.class]) {
                UIWindowScene *ws = (UIWindowScene *)cand;
                if (ws.screen) {
                    scr = ws.screen;
                    if (cand.activationState == UISceneActivationStateForegroundActive) break;
                }
            }
        }
    }
    if (!scr) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        scr = UIScreen.mainScreen;
#pragma clang diagnostic pop
    }
    float cur = 1.0f;
    float pot = 1.0f;
    if (scr) {
        if (@available(iOS 16.0, *)) {
            cur = (float)scr.currentEDRHeadroom;
            pot = (float)scr.potentialEDRHeadroom;
        }
    }
    if (!(cur >= 1.0f)) cur = 1.0f;
    if (!(pot >= cur)) pot = cur;
    if (outCurrent) *outCurrent = cur;
    if (outPotential) *outPotential = pot;
}

static uint32_t BBHdrModeFromObject(id obj) {
    if ([obj isKindOfClass:NSNumber.class]) {
        uint32_t v = [obj unsignedIntValue];
        return v <= BB_MACHBOX_HDR_BT2446A ? v : BB_MACHBOX_HDR_OFF;
    }
    if ([obj isKindOfClass:NSString.class]) {
        NSString *s = [(NSString *)obj lowercaseString];
        if ([s isEqualToString:@"nhdr"] || [s isEqualToString:@"1"]) return BB_MACHBOX_HDR_NHDR;
        if ([s isEqualToString:@"pumbo"] || [s isEqualToString:@"2"]) return BB_MACHBOX_HDR_PUMBO;
        if ([s isEqualToString:@"bt2446a"] || [s isEqualToString:@"3"]) return BB_MACHBOX_HDR_BT2446A;
    }
    return BB_MACHBOX_HDR_OFF;
}

static NSString *BBHdrModeKey(uint32_t mode) {
    switch (mode) {
        case BB_MACHBOX_HDR_NHDR: return @"nhdr";
        case BB_MACHBOX_HDR_PUMBO: return @"pumbo";
        case BB_MACHBOX_HDR_BT2446A: return @"bt2446a";
        default: return @"off";
    }
}


static uint32_t BBAudioModeFromObject(id obj) {
    if ([obj isKindOfClass:NSNumber.class]) {
        return [obj unsignedIntValue] ? BB_MACHBOX_AUDIO_SPATIAL_7_1 : BB_MACHBOX_AUDIO_STEREO;
    }
    if ([obj isKindOfClass:NSString.class]) {
        NSString *s = [(NSString *)obj lowercaseString];
        if ([s isEqualToString:@"stereo"] || [s isEqualToString:@"2.0"] || [s isEqualToString:@"0"]) {
            return BB_MACHBOX_AUDIO_STEREO;
        }
        return BB_MACHBOX_AUDIO_SPATIAL_7_1;
    }
    return BB_MACHBOX_AUDIO_SPATIAL_7_1;
}

NSString *BBMachBoxPresetDisplayTitle(BBProfilePreset preset, BOOL highMemoryAvailable) {
    switch (preset) {
        case BBProfilePresetLow1080: return MCLoc(@"低温长续航 360p→1080p", @"Eco 360p→1080p");
        case BBProfilePresetBal1080: return MCLoc(@"均衡清晰 540p→1080p", @"Balanced 540p→1080p");
        case BBProfilePresetHigh1080: return MCLoc(@"高清 720p→1080p", @"HD 720p→1080p");
        case BBProfilePresetNative1080: return MCLoc(@"原生 1080p", @"Native 1080p");
        case BBProfilePresetRet1260: return MCLoc(@"视网膜 632p→1260p", @"Retina 632p→1260p");
        case BBProfilePresetCompat540:
            return highMemoryAvailable ? MCLoc(@"高帧竞技 360p→540p", @"High-FPS 360p→540p") : MCLoc(@"兼容基准 360p→540p", @"Compat 360p→540p");
    }
    return @"1080p";
}

NSString *BBMachBoxCpuModeShortTitle(BBProfileCpuMode mode) {
    switch (mode) {
        case BBProfileCpuModePureStatic: return MCLoc(@"⚡ 纯静态 AOT (零等待免VPN)", @"⚡ Pure Static AOT");
        case BBProfileCpuModeForceJIT: return MCLoc(@"🔥 强制混合 JIT", @"🔥 Force JIT");
        case BBProfileCpuModeAutoJIT:
        default: return MCLoc(@"⚡ 自动混合 JIT", @"⚡ Auto JIT");
    }
}

static NSString *BBHapticsModeKey(uint32_t mode) {
    switch (mode) {
        case BBHapticsModeNative: return @"native";
        case BBHapticsModeAudio: return @"audio";
        case BBHapticsModeOff: return @"off";
        default: return @"auto";
    }
}

static uint32_t BBHapticsModeFromObject(id obj, BOOL fallbackEnabled) {
    if ([obj isKindOfClass:NSNumber.class]) {
        uint32_t v = [obj unsignedIntValue];
        return v <= BBHapticsModeOff ? v : BBHapticsModeAuto;
    }
    if ([obj isKindOfClass:NSString.class]) {
        NSString *s = [(NSString *)obj lowercaseString];
        if ([s isEqualToString:@"native"] || [s isEqualToString:@"native_only"]) return BBHapticsModeNative;
        if ([s isEqualToString:@"audio"]) return BBHapticsModeAudio;
        if ([s isEqualToString:@"off"] || [s isEqualToString:@"0"]) return BBHapticsModeOff;
        return BBHapticsModeAuto;
    }
    return fallbackEnabled ? BBHapticsModeAuto : BBHapticsModeOff;
}

void BBMachBoxLoadProfile(NSString *dataDir, BOOL highMemoryAvailable, BBMachBoxProfile *outProfile) {
    if (!outProfile) return;
    memset(outProfile, 0, sizeof(*outProfile));
    const BOOL isPad = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad);
    /* Golden default locked for v0.6.0 Phase 4 (2026-12-20):
       - Phone: 640x360 -> 1920x1080 (low_1080), 24 FPS ProMotion steady bin, touch controls ON.
       - iPad:  960x540 -> 1920x1080 (bal_1080), 30 FPS (avoids 85.3C thermal cliff -> 70.5-77.2C),
                controller-friendly touch controls OFF.
       Both keep full model LOD 0, bloom/sharpen/skip-intro, low_physics=1, and MetalFX FI off
       by default (FI remains one toggle away in the HUD drawer). */
    outProfile->preset = highMemoryAvailable
        ? (isPad ? BBProfilePresetBal1080 : BBProfilePresetLow1080)
        : BBProfilePresetCompat540;
    /* v0.7.0-fix4: default to Pure Static AOT (NATIVE_AOT, 0-wait, VPN-free) since all
       181,570 game functions are baked AOT with zero live rewrites. Users can still opt
       into Auto JIT or Force Hybrid JIT from the HUD drawer. */
    outProfile->cpu_mode = BBProfileCpuModePureStatic;
    outProfile->aspect_mode = BB_MACHBOX_ASPECT_16_9;
    /* High-FPS mask: keep bloom, sharpen and the intro skip; drop shadows, SSAO, DOF,
       game AA and the cinematic effects. Every switch stays live in the drawer. */
    outProfile->effects_mask = BB_MACHBOX_FX_SHARPEN | BB_MACHBOX_FX_BLOOM |
                               BB_MACHBOX_FX_SKIP_INTRO;
    outProfile->touch_controls = isPad ? 0 : 1;
    outProfile->hdr_mode = BB_MACHBOX_HDR_OFF;
    outProfile->audio_mode = BB_MACHBOX_AUDIO_SPATIAL_7_1;
    outProfile->haptics_mode = BBHapticsModeAuto;
    outProfile->haptics_enabled = 1;
    outProfile->swap_ox = 0;
    outProfile->metalfx_fi = 0;
    /* Full model geometry by default: 360p + LOD 1 clipped the hunter's near-camera
       triangle hat brim into the head wrap on device; keeping LOD 0 preserves the hat. */
    outProfile->model_lod = 0;
    /* v0.7.0 golden default: unified 30 FPS on both iPhone and iPad. */
    outProfile->fps_limit = 30;
    outProfile->show_debug_imgui_btn = 0;
    outProfile->show_fps_bar = 1;
    outProfile->low_physics = 1;
    outProfile->cas_sharpen = -1; /* resolved below based on preset (<1080p -> 45, native -> 0) */
    outProfile->auto_hide_vpad = MCAutoHideVirtualPadEnabled() ? 1 : 0;
    outProfile->vpad_opacity = 0.75f;
    outProfile->vpad_global_scale = 1.0f;

    NSData *raw = dataDir.length ? [NSData dataWithContentsOfFile:BBProfilePath(dataDir)] : nil;
    NSDictionary *dict = raw ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
    BOOL isCustom = NO;
    BOOL explicitDimsRequested = NO;
    if ([dict isKindOfClass:NSDictionary.class]) {
        NSInteger schemaVer = [dict[@"schema_version"] integerValue];
        NSString *ps = [dict[@"preset"] isKindOfClass:NSString.class] ? dict[@"preset"] : nil;
        if (ps) {
            if ([ps isEqualToString:@"custom"] && highMemoryAvailable) {
                isCustom = YES;
            } else {
                outProfile->preset = BBPresetFromString(ps, highMemoryAvailable);
            }
        }
        if ((!ps || [ps isEqualToString:@"auto"] || [ps isEqualToString:@"custom"]) &&
            highMemoryAvailable &&
            [dict[@"render_width"] isKindOfClass:NSNumber.class] &&
            [dict[@"render_height"] isKindOfClass:NSNumber.class]) {
            isCustom = YES;
            explicitDimsRequested = YES;
        }
        if ([dict[@"cpu_mode"] isKindOfClass:NSString.class]) {
            NSString *cm = dict[@"cpu_mode"];
            if ([cm isEqualToString:@"pure_static"]) {
                outProfile->cpu_mode = BBProfileCpuModePureStatic;
            } else if ([cm isEqualToString:@"force_jit"]) {
                outProfile->cpu_mode = BBProfileCpuModeForceJIT;
            } else {
                outProfile->cpu_mode = BBProfileCpuModeAutoJIT;
            }
        }
        if ([dict[@"aspect_mode"] isKindOfClass:NSString.class]) {
            NSString *am = dict[@"aspect_mode"];
            outProfile->aspect_mode = [am isEqualToString:@"auto"] ? BB_MACHBOX_ASPECT_AUTO : BB_MACHBOX_ASPECT_16_9;
        }
        if ([dict[@"effects_mask"] isKindOfClass:NSNumber.class]) {
            uint32_t m = [dict[@"effects_mask"] unsignedIntValue] & 0x7FFU;
            if (schemaVer < 4) {
                m |= (BB_MACHBOX_FX_GAME_AA | BB_MACHBOX_FX_BLOOM);
            }
            outProfile->effects_mask = m;
        }
        if ([dict[@"touch_controls"] isKindOfClass:NSNumber.class]) {
            outProfile->touch_controls = [dict[@"touch_controls"] intValue] ? 1 : 0;
        }
        if (dict[@"hdr_mode"]) {
            outProfile->hdr_mode = BBHdrModeFromObject(dict[@"hdr_mode"]);
        }
        if (dict[@"audio_mode"]) {
            outProfile->audio_mode = BBAudioModeFromObject(dict[@"audio_mode"]);
        }
        BOOL fallbackHapEn = ([dict[@"haptics_enabled"] isKindOfClass:NSNumber.class])
            ? ([dict[@"haptics_enabled"] intValue] != 0) : YES;
        if (dict[@"haptics_mode"]) {
            outProfile->haptics_mode = BBHapticsModeFromObject(dict[@"haptics_mode"], fallbackHapEn);
        } else {
            outProfile->haptics_mode = fallbackHapEn ? BBHapticsModeAuto : BBHapticsModeOff;
        }
        outProfile->haptics_enabled = (outProfile->haptics_mode != BBHapticsModeOff) ? 1 : 0;
        if ([dict[@"swap_ox"] isKindOfClass:NSNumber.class]) {
            outProfile->swap_ox = [dict[@"swap_ox"] intValue] ? 1 : 0;
        }
        if ([dict[@"metalfx_fi"] isKindOfClass:NSNumber.class]) {
            outProfile->metalfx_fi = [dict[@"metalfx_fi"] intValue] ? 1 : 0;
        }
        if ([dict[@"model_lod"] isKindOfClass:NSNumber.class]) {
            int lod = [dict[@"model_lod"] intValue];
            if (lod < -2) lod = -2;
            if (lod > 2) lod = 2;
            outProfile->model_lod = lod;
        }
        if ([dict[@"fps_limit"] isKindOfClass:NSNumber.class]) {
            int fl = [dict[@"fps_limit"] intValue];
            if (fl >= 1000 || fl == 0) outProfile->fps_limit = 1000;
            else if (fl >= 50) outProfile->fps_limit = 60;
            else if (fl >= 29) outProfile->fps_limit = 30;
            else outProfile->fps_limit = 24;
        }
        if ([dict[@"show_debug_imgui_btn"] isKindOfClass:NSNumber.class]) {
            outProfile->show_debug_imgui_btn = [dict[@"show_debug_imgui_btn"] intValue] ? 1 : 0;
        }
        if ([dict[@"show_fps_bar"] isKindOfClass:NSNumber.class]) {
            outProfile->show_fps_bar = [dict[@"show_fps_bar"] intValue] ? 1 : 0;
        }
        if ([dict[@"low_physics"] isKindOfClass:NSNumber.class]) {
            outProfile->low_physics = [dict[@"low_physics"] intValue] ? 1 : 0;
        }
        if ([dict[@"cas_sharpen"] isKindOfClass:NSNumber.class]) {
            int cs = [dict[@"cas_sharpen"] intValue];
            if (cs < 0) cs = 0;
            if (cs > 100) cs = 100;
            outProfile->cas_sharpen = cs;
        }
        if ([dict[@"auto_hide_vpad"] isKindOfClass:NSNumber.class]) {
            outProfile->auto_hide_vpad = [dict[@"auto_hide_vpad"] intValue] ? 1 : 0;
        }
        if ([dict[@"vpad_opacity"] isKindOfClass:NSNumber.class]) {
            float op = [dict[@"vpad_opacity"] floatValue];
            if (isnan(op)) op = 0.75f;
            if (op < 0.0f) op = 0.0f;
            if (op > 1.0f) op = 1.0f;
            outProfile->vpad_opacity = op;
        }
        if ([dict[@"vpad_global_scale"] isKindOfClass:NSNumber.class]) {
            float gs = [dict[@"vpad_global_scale"] floatValue];
            if (isnan(gs)) gs = 1.0f;
            if (gs < 0.60f) gs = 0.60f;
            if (gs > 1.50f) gs = 1.50f;
            outProfile->vpad_global_scale = gs;
        }
    }
    BBMachBoxComputeDimensions(outProfile->preset, outProfile->aspect_mode,
                               &outProfile->render_width, &outProfile->render_height,
                               &outProfile->output_width, &outProfile->output_height);
    if (outProfile->cas_sharpen < 0) {
        outProfile->cas_sharpen = (outProfile->render_height > 0 && outProfile->render_height < 1070u) ? 45 : 0;
    }
    if (isCustom) {
        uint32_t rw = [dict[@"render_width"] unsignedIntValue];
        uint32_t rh = [dict[@"render_height"] unsignedIntValue];
        uint32_t ow = [dict[@"output_width"] unsignedIntValue];
        uint32_t oh = [dict[@"output_height"] unsignedIntValue];
        if (explicitDimsRequested && (ow < 320 || oh < 180)) {
            ow = outProfile->output_width ? outProfile->output_width : 1920u;
            oh = outProfile->output_height ? outProfile->output_height : 1080u;
        }
        if (rw >= 320 && rh >= 180 && ow >= 320 && oh >= 180) {
            outProfile->render_width = rw;
            outProfile->render_height = rh;
            outProfile->output_width = ow;
            outProfile->output_height = oh;
        }
    }
}

BOOL BBMachBoxExplicit720pEligible(uint64_t physMemBytes,
                                  int perfCoreCount,
                                  uint64_t availBytes,
                                  BOOL * _Nullable outMemGuardClamped) {
    if (outMemGuardClamped) *outMemGuardClamped = NO;
    if (availBytes >= BB_MACHBOX_HIGH_MEM_AVAIL_BYTES) {
        return YES;
    }
    if (physMemBytes >= BB_MACHBOX_EXPLICIT_720P_PHYS_BYTES &&
        perfCoreCount >= BB_MACHBOX_EXPLICIT_720P_PERF_CORES) {
        if (availBytes >= BB_MACHBOX_EXPLICIT_720P_MIN_AVAIL) {
            return YES;
        }
        if (outMemGuardClamped) *outMemGuardClamped = YES;
        return NO;
    }
    return NO;
}

void BBMachBoxQueryHardwareMemoryContext(uint64_t * _Nullable outPhysMemBytes,
                                         int * _Nullable outPerfCoreCount,
                                         uint64_t * _Nullable outAvailBytes) {
    uint64_t phys = (uint64_t)NSProcessInfo.processInfo.physicalMemory;
    int perfCores = 0;
    size_t sz = sizeof(perfCores);
    if (sysctlbyname("hw.perflevel0.physicalcpu", &perfCores, &sz, NULL, 0) != 0 || perfCores <= 0) {
        perfCores = 0;
        sz = sizeof(perfCores);
        if (sysctlbyname("hw.physicalcpu", &perfCores, &sz, NULL, 0) != 0 || perfCores < 0) {
            perfCores = 0;
        }
    }
    uint64_t avail = 0;
#if defined(__APPLE__) && TARGET_OS_IPHONE && __has_include(<os/proc.h>)
    avail = (uint64_t)os_proc_available_memory();
#endif
    if (outPhysMemBytes) *outPhysMemBytes = phys;
    if (outPerfCoreCount) *outPerfCoreCount = perfCores;
    if (outAvailBytes) *outAvailBytes = avail;
}

BOOL BBMachBoxApplyExplicit720pPolicy(NSString *dataDir,
                                     uint64_t physMemBytes,
                                     int perfCoreCount,
                                     uint64_t availBytes,
                                     BOOL isPad,
                                     BBMachBoxProfile *inOutProfile,
                                     BOOL * _Nullable outExplicit720pGranted,
                                     BOOL * _Nullable outMemGuardClamped) {
    if (outExplicit720pGranted) *outExplicit720pGranted = NO;
    if (outMemGuardClamped) *outMemGuardClamped = NO;
    if (!inOutProfile) return NO;

    BOOL clampedByMemGuard = NO;
    const BOOL eligible = BBMachBoxExplicit720pEligible(physMemBytes, perfCoreCount, availBytes, &clampedByMemGuard);

    NSData *raw = dataDir.length ? [NSData dataWithContentsOfFile:BBProfilePath(dataDir)] : nil;
    NSDictionary *dict = raw ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
    const BOOL hasDict = [dict isKindOfClass:NSDictionary.class];
    NSString *ps = (hasDict && [dict[@"preset"] isKindOfClass:NSString.class]) ? dict[@"preset"] : nil;
    const BOOL hasExplicitDims = hasDict &&
        [dict[@"render_width"] isKindOfClass:NSNumber.class] &&
        [dict[@"render_height"] isKindOfClass:NSNumber.class];
    const uint32_t reqRW = hasExplicitDims ? [dict[@"render_width"] unsignedIntValue] : 0u;
    const uint32_t reqRH = hasExplicitDims ? [dict[@"render_height"] unsignedIntValue] : 0u;
    const uint32_t reqOW = (hasDict && [dict[@"output_width"] isKindOfClass:NSNumber.class])
        ? [dict[@"output_width"] unsignedIntValue] : 0u;
    const uint32_t reqOH = (hasDict && [dict[@"output_height"] isKindOfClass:NSNumber.class])
        ? [dict[@"output_height"] unsignedIntValue] : 0u;

    const BOOL wantsHigh1080 = [ps isEqualToString:@"high_1080"];
    const BOOL wantsCustom = [ps isEqualToString:@"custom"] && hasExplicitDims && reqRW >= 320u && reqRH >= 180u;
    const BOOL wantsAutoExplicitDims = (!ps || [ps isEqualToString:@"auto"]) && hasExplicitDims && reqRW >= 320u && reqRH >= 180u;
    const BOOL wantsBal1080 = [ps isEqualToString:@"bal_1080"];
    const BOOL wantsLow1080 = [ps isEqualToString:@"low_1080"];
    const BOOL isAutoDefault = (!ps || [ps isEqualToString:@"auto"]) && !wantsAutoExplicitDims;

    const BOOL explicit720pReq = wantsHigh1080 ||
        ((wantsCustom || wantsAutoExplicitDims) && (reqRH > 540u || reqOH > 540u || reqRW > 960u));

    if (!eligible) {
        if (explicit720pReq && clampedByMemGuard) {
            if (outMemGuardClamped) *outMemGuardClamped = YES;
            fprintf(stderr,
                    "[BB_MEM_GUARD] explicit 720p clamped to compat_540 avail_mb=%llu threshold_mb=%llu phys_mb=%llu perf_cores=%d preset=%s req=%ux%u->%ux%u\n",
                    (unsigned long long)(availBytes >> 20),
                    (unsigned long long)(BB_MACHBOX_EXPLICIT_720P_MIN_AVAIL >> 20),
                    (unsigned long long)(physMemBytes >> 20),
                    perfCoreCount,
                    ps ? ps.UTF8String : "(auto)",
                    reqRW, reqRH, reqOW, reqOH);
            fflush(stderr);
            inOutProfile->preset = BBProfilePresetCompat540;
            BBMachBoxComputeDimensions(BBProfilePresetCompat540, inOutProfile->aspect_mode,
                                       &inOutProfile->render_width, &inOutProfile->render_height,
                                       &inOutProfile->output_width, &inOutProfile->output_height);
            return YES;
        }
        return NO;
    }

    if (wantsHigh1080) {
        inOutProfile->preset = BBProfilePresetHigh1080;
        BBMachBoxComputeDimensions(BBProfilePresetHigh1080, inOutProfile->aspect_mode,
                                   &inOutProfile->render_width, &inOutProfile->render_height,
                                   &inOutProfile->output_width, &inOutProfile->output_height);
        if (inOutProfile->output_width > 1920u || inOutProfile->output_height > 1080u) {
            inOutProfile->render_width = 1280u;
            inOutProfile->render_height = 720u;
            inOutProfile->output_width = 1920u;
            inOutProfile->output_height = 1080u;
        }
        if (outExplicit720pGranted) *outExplicit720pGranted = YES;
        return YES;
    }

    if (wantsCustom || wantsAutoExplicitDims) {
        uint32_t rw = reqRW;
        uint32_t rh = reqRH;
        uint32_t ow = (reqOW >= 320u && reqOH >= 180u) ? reqOW : 1920u;
        uint32_t oh = (reqOW >= 320u && reqOH >= 180u) ? reqOH : 1080u;
        if (rw > 1280u) rw = 1280u;
        if (rh > 720u) rh = 720u;
        if (ow > 1920u) ow = 1920u;
        if (oh > 1080u) oh = 1080u;
        inOutProfile->render_width = rw;
        inOutProfile->render_height = rh;
        inOutProfile->output_width = ow;
        inOutProfile->output_height = oh;
        if (outExplicit720pGranted && (rh > 540u || oh > 540u || rw > 960u)) {
            *outExplicit720pGranted = YES;
        }
        return YES;
    }

    if (wantsBal1080 || (isAutoDefault && isPad)) {
        inOutProfile->preset = BBProfilePresetBal1080;
        BBMachBoxComputeDimensions(BBProfilePresetBal1080, inOutProfile->aspect_mode,
                                   &inOutProfile->render_width, &inOutProfile->render_height,
                                   &inOutProfile->output_width, &inOutProfile->output_height);
        if (inOutProfile->output_width > 1920u || inOutProfile->output_height > 1080u) {
            inOutProfile->render_width = 960u;
            inOutProfile->render_height = 540u;
            inOutProfile->output_width = 1920u;
            inOutProfile->output_height = 1080u;
        }
        return YES;
    }

    if (wantsLow1080) {
        inOutProfile->preset = BBProfilePresetLow1080;
        BBMachBoxComputeDimensions(BBProfilePresetLow1080, inOutProfile->aspect_mode,
                                   &inOutProfile->render_width, &inOutProfile->render_height,
                                   &inOutProfile->output_width, &inOutProfile->output_height);
        if (inOutProfile->output_width > 1920u || inOutProfile->output_height > 1080u) {
            inOutProfile->render_width = 640u;
            inOutProfile->render_height = 360u;
            inOutProfile->output_width = 1920u;
            inOutProfile->output_height = 1080u;
        }
        return YES;
    }

    return NO;
}

void BBMachBoxLoadProfileWithMemoryContext(NSString *dataDir,
                                           BOOL highMemoryAvailable,
                                           uint64_t physMemBytes,
                                           int perfCoreCount,
                                           uint64_t availBytes,
                                           BBMachBoxProfile *outProfile,
                                           BOOL * _Nullable outExplicit720pGranted,
                                           BOOL * _Nullable outMemGuardClamped) {
    if (outExplicit720pGranted) *outExplicit720pGranted = NO;
    if (outMemGuardClamped) *outMemGuardClamped = NO;
    if (!outProfile) return;
    BBMachBoxLoadProfile(dataDir, highMemoryAvailable, outProfile);
    if (!highMemoryAvailable) {
        const BOOL isPad = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad);
        (void)BBMachBoxApplyExplicit720pPolicy(dataDir,
                                               physMemBytes,
                                               perfCoreCount,
                                               availBytes,
                                               isPad,
                                               outProfile,
                                               outExplicit720pGranted,
                                               outMemGuardClamped);
    }
}

BOOL BBMachBoxSaveProfile(NSString *dataDir, const BBMachBoxProfile *profile) {
    if (!dataDir.length || !profile) return NO;
    uint32_t rw = 0, rh = 0, ow = 0, oh = 0;
    BBMachBoxComputeDimensions(profile->preset, profile->aspect_mode, &rw, &rh, &ow, &oh);
    NSString *cpuStr = @"auto_jit";
    if (profile->cpu_mode == BBProfileCpuModePureStatic) cpuStr = @"pure_static";
    else if (profile->cpu_mode == BBProfileCpuModeForceJIT) cpuStr = @"force_jit";
    float op = profile->vpad_opacity;
    if (isnan(op)) op = 0.75f;
    op = fmaxf(0.0f, fminf(1.0f, op));
    float gs = profile->vpad_global_scale;
    if (isnan(gs) || gs <= 0.0f) gs = 1.0f;
    gs = fmaxf(0.60f, fminf(1.50f, gs));
    NSDictionary *dict = @{
        @"schema_version": @5,
        @"preset": BBPresetKey(profile->preset),
        @"cpu_mode": cpuStr,
        @"aspect_mode": (profile->aspect_mode == BB_MACHBOX_ASPECT_AUTO ? @"auto" : @"16:9"),
        @"render_width": @(rw),
        @"render_height": @(rh),
        @"output_width": @(ow),
        @"output_height": @(oh),
        @"effects_mask": @(profile->effects_mask & 0x7FFU),
        @"touch_controls": @(profile->touch_controls ? 1 : 0),
        @"hdr_mode": BBHdrModeKey(profile->hdr_mode),
        @"audio_mode": (profile->audio_mode == BB_MACHBOX_AUDIO_STEREO ? @"stereo" : @"spatial_7_1"),
        @"haptics_mode": BBHapticsModeKey(profile->haptics_mode),
        @"haptics_enabled": @((profile->haptics_mode != BBHapticsModeOff) ? 1 : 0),
        @"swap_ox": @(profile->swap_ox ? 1 : 0),
        @"metalfx_fi": @(profile->metalfx_fi ? 1 : 0),
        @"model_lod": @(profile->model_lod),
        @"fps_limit": @(profile->fps_limit),
        @"show_debug_imgui_btn": @(profile->show_debug_imgui_btn ? 1 : 0),
        @"show_fps_bar": @(profile->show_fps_bar ? 1 : 0),
        @"low_physics": @(profile->low_physics ? 1 : 0),
        @"cas_sharpen": @(MAX(0, MIN(100, profile->cas_sharpen))),
        @"auto_hide_vpad": @(profile->auto_hide_vpad ? 1 : 0),
        @"vpad_opacity": @(roundf(op * 1000.0f) / 1000.0f),
        @"vpad_global_scale": @(roundf(gs * 1000.0f) / 1000.0f),
    };
    MCSetAutoHideVirtualPadEnabled(profile->auto_hide_vpad != 0);
    NSData *json = [NSJSONSerialization dataWithJSONObject:dict options:NSJSONWritingPrettyPrinted error:nil];
    if (!json) return NO;
    return [json writeToFile:BBProfilePath(dataDir) atomically:YES];
}

NSString *BBMachBoxCurrentGpuFamily(void) {
    static NSString *cached = nil;
    if (cached) return cached;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) return @"unknown";
    if ([dev supportsFamily:MTLGPUFamilyApple9]) cached = @"apple9";
    else if ([dev supportsFamily:MTLGPUFamilyApple8]) cached = @"apple8";
    else if ([dev supportsFamily:MTLGPUFamilyApple7]) cached = @"apple7";
    else if ([dev supportsFamily:MTLGPUFamilyApple6]) cached = @"apple6";
    else cached = @"apple";
    return cached;
}

NSString *BBMachBoxEngineBuildId(void) {
    return @"v0.8.0-bb-perf";
}
