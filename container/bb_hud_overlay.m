// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "bb_hud_overlay.h"
#import "bb_haptics.h"
#import "bb_fingerprint.h"
#import "preflight_guard.h"
#import "builtin_jit.h"
#import "controller_haptics.h"
#import "gamepad_bus.h"
#import "mc_i18n.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <zlib.h>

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
    }
    return @"bal_1080";
}

static BBProfilePreset BBPresetFromString(NSString *s, BOOL highMem) {
    if ([s isEqualToString:@"low_1080"]) return highMem ? BBProfilePresetLow1080 : BBProfilePresetCompat540;
    if ([s isEqualToString:@"bal_1080"]) return highMem ? BBProfilePresetBal1080 : BBProfilePresetCompat540;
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

static const char *BBHdrModeLabel(uint32_t mode) {
    switch (mode) {
        case BB_MACHBOX_HDR_NHDR: return "NHDR";
        case BB_MACHBOX_HDR_PUMBO: return "Pumbo";
        case BB_MACHBOX_HDR_BT2446A: return "BT.2446A";
        default: return "SDR";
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
        case BBProfilePresetLow1080: return MCLoc(@"低温省电 1080p", @"Eco 1080p");
        case BBProfilePresetBal1080: return MCLoc(@"高清均衡 1080p", @"Balanced 1080p");
        case BBProfilePresetRet1260: return MCLoc(@"视网膜 1260p", @"Retina 1260p");
        case BBProfilePresetCompat540:
            return highMemoryAvailable ? MCLoc(@"高帧竞技 540p", @"High-FPS 540p") : MCLoc(@"兼容基准 540p", @"Compat 540p");
    }
    return @"1080p";
}

NSString *BBMachBoxCpuModeShortTitle(BBProfileCpuMode mode) {
    switch (mode) {
        case BBProfileCpuModePureStatic: return MCLoc(@"🛡 纯静态 (免VPN)", @"🛡 Pure Static");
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
    outProfile->preset = highMemoryAvailable ? BBProfilePresetBal1080 : BBProfilePresetCompat540;
    outProfile->cpu_mode = BBProfileCpuModeAutoJIT;
    outProfile->aspect_mode = BB_MACHBOX_ASPECT_16_9;
    outProfile->effects_mask = BB_MACHBOX_FX_CA | BB_MACHBOX_FX_MOTION_BLUR | BB_MACHBOX_FX_DOF |
                               BB_MACHBOX_FX_SSAO | BB_MACHBOX_FX_DYNAMIC_SHADOWS | BB_MACHBOX_FX_SHARPEN |
                               BB_MACHBOX_FX_GAME_AA | BB_MACHBOX_FX_BLOOM;
    outProfile->touch_controls = 1;
    outProfile->hdr_mode = BB_MACHBOX_HDR_OFF;
    outProfile->audio_mode = BB_MACHBOX_AUDIO_SPATIAL_7_1;
    outProfile->haptics_mode = BBHapticsModeAuto;
    outProfile->haptics_enabled = 1;
    outProfile->swap_ox = 0;
    outProfile->metalfx_fi = 0;
    outProfile->model_lod = 0;
    outProfile->fps_limit = 30;
    outProfile->show_debug_imgui_btn = 0;
    outProfile->show_fps_bar = 1;

    NSData *raw = dataDir.length ? [NSData dataWithContentsOfFile:BBProfilePath(dataDir)] : nil;
    NSDictionary *dict = raw ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
    BOOL isCustom = NO;
    if ([dict isKindOfClass:NSDictionary.class]) {
        NSInteger schemaVer = [dict[@"schema_version"] integerValue];
        if ([dict[@"preset"] isKindOfClass:NSString.class]) {
            NSString *ps = dict[@"preset"];
            if ([ps isEqualToString:@"custom"] && highMemoryAvailable) {
                isCustom = YES;
            } else {
                outProfile->preset = BBPresetFromString(ps, highMemoryAvailable);
            }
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
            outProfile->fps_limit = (fl >= 1000 || fl == 0) ? 1000 : ((fl >= 50) ? 60 : 30);
        }
        if ([dict[@"show_debug_imgui_btn"] isKindOfClass:NSNumber.class]) {
            outProfile->show_debug_imgui_btn = [dict[@"show_debug_imgui_btn"] intValue] ? 1 : 0;
        }
        if ([dict[@"show_fps_bar"] isKindOfClass:NSNumber.class]) {
            outProfile->show_fps_bar = [dict[@"show_fps_bar"] intValue] ? 1 : 0;
        }
    }
    BBMachBoxComputeDimensions(outProfile->preset, outProfile->aspect_mode,
                               &outProfile->render_width, &outProfile->render_height,
                               &outProfile->output_width, &outProfile->output_height);
    if (isCustom) {
        uint32_t rw = [dict[@"render_width"] unsignedIntValue];
        uint32_t rh = [dict[@"render_height"] unsignedIntValue];
        uint32_t ow = [dict[@"output_width"] unsignedIntValue];
        uint32_t oh = [dict[@"output_height"] unsignedIntValue];
        if (rw >= 320 && rh >= 180 && ow >= 320 && oh >= 180) {
            outProfile->render_width = rw;
            outProfile->render_height = rh;
            outProfile->output_width = ow;
            outProfile->output_height = oh;
        }
    }
}

BOOL BBMachBoxSaveProfile(NSString *dataDir, const BBMachBoxProfile *profile) {
    if (!dataDir.length || !profile) return NO;
    uint32_t rw = 0, rh = 0, ow = 0, oh = 0;
    BBMachBoxComputeDimensions(profile->preset, profile->aspect_mode, &rw, &rh, &ow, &oh);
    NSString *cpuStr = @"auto_jit";
    if (profile->cpu_mode == BBProfileCpuModePureStatic) cpuStr = @"pure_static";
    else if (profile->cpu_mode == BBProfileCpuModeForceJIT) cpuStr = @"force_jit";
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
    };
    NSData *json = [NSJSONSerialization dataWithJSONObject:dict options:NSJSONWritingPrettyPrinted error:nil];
    if (!json) return NO;
    return [json writeToFile:BBProfilePath(dataDir) atomically:YES];
}

/* ============================================================================
 * Pass-Through Overlay Window (never steals keyWindow from SDL3)
 * ============================================================================ */

@interface BBMachBoxOverlayWindow : UIWindow
@property (nonatomic, weak, nullable) UIView *capsuleView;
@property (nonatomic, weak, nullable) UIView *edgeStripView;
@property (nonatomic, weak, nullable) UIView *panelBackdropView;
@property (nonatomic, assign) BOOL panelExpanded;
@property (nonatomic, assign) BOOL allowsKeyForTextInput;
@property (nonatomic, assign) BOOL desiredVisible;
@end

@implementation BBMachBoxOverlayWindow
- (BOOL)canBecomeKeyWindow {
    /* Never steal game input; allow key status only while a native text prompt is active. */
    return self.allowsKeyForTextInput;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.panelExpanded && self.panelBackdropView) {
        return [super hitTest:point withEvent:event];
    }
    if (self.capsuleView && !self.capsuleView.hidden) {
        CGPoint pt = [self convertPoint:point toView:self.capsuleView];
        if (CGRectContainsPoint(self.capsuleView.bounds, pt)) {
            return [super hitTest:point withEvent:event];
        }
    }
    if (self.edgeStripView && !self.edgeStripView.hidden) {
        CGPoint pt = [self convertPoint:point toView:self.edgeStripView];
        if (CGRectContainsPoint(CGRectInset(self.edgeStripView.bounds, -10.0, -8.0), pt)) {
            return [super hitTest:point withEvent:event];
        }
    }
    return nil;
}
@end

/* ============================================================================
 * Bloodborne HUD & Retina Control Center View Controller
 * ============================================================================ */

@interface BBMachBoxOverlayViewController : UIViewController
@property (nonatomic, weak, nullable) BBMachBoxOverlayWindow *overlayWindow;
@property (nonatomic, copy) NSString *dataDir;
@property (nonatomic, assign) BOOL highMemory;
@property (nonatomic, assign) BBMachBoxProfile activeProfile;
@property (nonatomic, assign) BBMachBoxProfile editedProfile;
@property (nonatomic, assign) bb_machbox_get_telemetry_fn telemetryFn;
@property (nonatomic, assign) bb_machbox_get_telemetry_v5_fn telemetryV5Fn;
@property (nonatomic, assign) bb_machbox_set_metalfx_fi_fn setMetalFxFiFn;
@property (nonatomic, assign) bb_machbox_set_live_effects_fn setEffectsFn;
@property (nonatomic, assign) bb_machbox_set_live_effects_v5_fn setEffectsV5Fn;
@property (nonatomic, assign) bb_machbox_submit_text_prompt_fn submitTextPromptFn;
@property (nonatomic, assign) bb_machbox_send_action_fn sendActionFn;
@property (nonatomic, assign) bb_machbox_set_hdr_config_fn setHdrFn;
@property (nonatomic, assign) bb_machbox_set_audio_mode_fn setAudioModeFn;
@property (nonatomic, assign) bb_machbox_set_swap_ox_fn setSwapOxFn;
@property (nonatomic, assign) uint32_t audioRouteMaxCh;
@property (nonatomic, copy, nullable) void (^audioModeChangedHandler)(uint32_t audioMode);
@property (nonatomic, copy, nullable) void (^hapticsToggledHandler)(BOOL enabled);
@property (nonatomic, copy) dispatch_block_t restartHandler;
@property (nonatomic, copy) dispatch_block_t exitHandler;

@property (nonatomic, strong) UIView *capsuleView;
@property (nonatomic, strong) UIButton *capsuleMainBtn;
@property (nonatomic, strong) UIView *thermalDot;
@property (nonatomic, strong) UILabel *capsuleLabel;
@property (nonatomic, strong) UIButton *collapseBtn;
@property (nonatomic, strong) UIButton *edgeStripView;
@property (nonatomic, strong) UIButton *restoreTab;
@property (nonatomic, strong) UIView *panelView;
@property (nonatomic, strong) UIView *panelBackdrop;
@property (nonatomic, strong) UIView *panelCard;
@property (nonatomic, strong) UIScrollView *panelScrollView;
@property (nonatomic, strong) UIView *dirtyBanner;
@property (nonatomic, strong) UILabel *statsHeaderLabel;
@property (nonatomic, strong) UILabel *cpuFallbackLabel;
@property (nonatomic, strong) UILabel *cpuStatusLabel;
@property (nonatomic, strong) UILabel *wgStatusLabel;
@property (nonatomic, strong) UILabel *gameInfoLabel;
@property (nonatomic, strong) UIView *fpsBarView;
@property (nonatomic, strong) UILabel *fpsBarLabel;
@property (nonatomic, strong) UISwitch *fpsBarSwitch;
@property (nonatomic, strong) UIButton *backToLibraryBtn;
@property (nonatomic, strong) UIButton *backupSavesBtn;
@property (nonatomic, strong) NSMutableArray<UIButton *> *presetButtons;
@property (nonatomic, strong) UISegmentedControl *cpuSeg;
@property (nonatomic, strong) UISegmentedControl *aspectSeg;
@property (nonatomic, strong) UISwitch *fiSwitch;
@property (nonatomic, strong) UISegmentedControl *fpsSeg;
@property (nonatomic, strong) UISegmentedControl *lodSeg;
@property (nonatomic, strong) UISegmentedControl *hdrSeg;
@property (nonatomic, strong) UISegmentedControl *audioSeg;
@property (nonatomic, strong) UISegmentedControl *hapticsSeg;
@property (nonatomic, strong) UISegmentedControl *hapticsStrengthSeg;
@property (nonatomic, strong) UILabel *hapticsHwLabel;
@property (nonatomic, strong) UILabel *ns2StatusLabel;
@property (nonatomic, strong) UISwitch *swapOxSwitch;
@property (nonatomic, strong) NSMutableArray<UISwitch *> *fxSwitches;
@property (nonatomic, strong) UISwitch *touchSwitch;
@property (nonatomic, strong) UIButton *f1Btn;
@property (nonatomic, weak, nullable) UIAlertController *activePromptAlert;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, strong) NSTimer *hotkeyTimer;
@property (nonatomic, assign) BOOL smokeTriggered;
@property (nonatomic, assign) NSInteger smokeTicks;
@property (nonatomic, assign) uint16_t hotkeyButtons;
@property (nonatomic, assign) BOOL hotkeyPadConnected;
@property (nonatomic, assign) BOOL l3r3Latch;
@property (nonatomic, assign) BOOL selectStartLongFired;
@property (nonatomic, assign) NSTimeInterval selectStartDownAt;
@end

@implementation BBMachBoxOverlayViewController

- (BOOL)prefersStatusBarHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    self.presetButtons = [NSMutableArray array];
    self.fxSwitches = [NSMutableArray array];
    [self buildCapsule];
    [self buildEdgeStrip];
    [self buildFPSBar];
    [self buildControlPanel];
    [self syncPanelUI];

    __weak typeof(self) weakSelf = self;
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(__unused NSTimer *t) {
        [weakSelf onTelemetryTick];
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.pollTimer forMode:NSRunLoopCommonModes];
    self.hotkeyTimer = [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(__unused NSTimer *t) {
        [weakSelf pollGamepadHotkeys];
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.hotkeyTimer forMode:NSRunLoopCommonModes];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onHapticsTopologyDidChange:)
                                               name:MCControllerHapticsDidChangeNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onGamepadButtonsChanged:)
                                               name:MCGamepadBusButtonsDidChangeNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onWindowDidBecomeKey:)
                                               name:UIWindowDidBecomeKeyNotification
                                             object:nil];

    /* Screenshot/QA hook: MC_BB_HUD_UI_TEST=1 opens the native in-game menu after attach. */
    const char *uiTest = getenv("MC_BB_HUD_UI_TEST");
    if (uiTest && uiTest[0] == '1' && uiTest[1] == '\0') {
        const char *delayEnv = getenv("MC_BB_HUD_UI_TEST_DELAY");
        double delaySec = (delayEnv && delayEnv[0]) ? atof(delayEnv) : 1.5;
        if (!(delaySec >= 0.0)) delaySec = 1.5;
        const char *closeEnv = getenv("MC_BB_HUD_UI_TEST_CLOSE");
        double closeSec = (closeEnv && closeEnv[0]) ? atof(closeEnv) : 0.0;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!weakSelf) return;
            fprintf(stderr, "[BB_HUD_UI_TEST] auto-open native Bloodborne menu delay=%.1fs\n", delaySec);
            fflush(stderr);
            [weakSelf openMenu];
            const char *scrollEnv = getenv("MC_BB_HUD_UI_TEST_SCROLL");
            double scrollSec = (scrollEnv && scrollEnv[0]) ? atof(scrollEnv) : 0.0;
            if (scrollSec > 0.0) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(scrollSec * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (!weakSelf) return;
                    [weakSelf.view layoutIfNeeded];
                    UIScrollView *sv = weakSelf.panelScrollView;
                    const CGFloat maxY = MAX(0.0, sv.contentSize.height - sv.bounds.size.height +
                                                   sv.adjustedContentInset.bottom);
                    [sv setContentOffset:CGPointMake(0.0, maxY) animated:NO];
                    fprintf(stderr, "[BB_HUD_UI_TEST] scrolled to bottom y=%.1f\n", maxY);
                    fflush(stderr);
                });
            }
            if (closeSec > 0.0) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(closeSec * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (!weakSelf) return;
                    fprintf(stderr, "[BB_HUD_UI_TEST] auto-close native Bloodborne menu\n");
                    fflush(stderr);
                    [weakSelf closePanel];
                });
            }
        });
    }
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self.pollTimer invalidate];
    [self.hotkeyTimer invalidate];
}

- (void)onWindowDidBecomeKey:(NSNotification *)note {
    (void)note;
    /* SDL3 makes its own window key; keep the pass-through overlay above it. */
    BBMachBoxOverlayWindow *win = self.overlayWindow;
    if (!win || !win.desiredVisible) return;
    win.windowLevel = UIWindowLevelStatusBar + 10.0;
    if (win.hidden) win.hidden = NO;
}

- (void)releaseOverlayTextKey {
    BBMachBoxOverlayWindow *win = self.overlayWindow;
    win.allowsKeyForTextInput = NO;
    if (win.isKeyWindow) [win resignKeyWindow];
}

- (void)onGamepadButtonsChanged:(NSNotification *)note {
    NSNumber *b = note.userInfo[MCGamepadBusButtonsKey];
    NSNumber *c = note.userInfo[MCGamepadBusConnectedKey];
    if ([b isKindOfClass:NSNumber.class]) {
        uint16_t buttons = (uint16_t)b.unsignedShortValue;
        dispatch_async(dispatch_get_main_queue(), ^{
            self.hotkeyButtons = buttons;
            self.hotkeyPadConnected = c.boolValue;
            [self pollGamepadHotkeys];
        });
    }
}

- (void)pollGamepadHotkeys {
    MCGamepadBus *bus = [MCGamepadBus shared];
    uint16_t buttons = bus.lastButtons;
    BOOL connected = bus.lastPadConnected;
    self.hotkeyButtons = buttons;
    self.hotkeyPadConnected = connected;
    if (!connected) {
        self.l3r3Latch = NO;
        self.selectStartLongFired = NO;
        self.selectStartDownAt = 0;
        return;
    }
    const uint16_t kL3 = 0x0040u, kR3 = 0x0080u, kStart = 0x0010u, kSelect = 0x0020u;
    BOOL l3r3 = (buttons & (kL3 | kR3)) == (kL3 | kR3);
    if (l3r3 && !self.l3r3Latch) {
        self.l3r3Latch = YES;
        [self toggleMenu];
    } else if (!l3r3) {
        self.l3r3Latch = NO;
    }
    BOOL both = (buttons & (kStart | kSelect)) == (kStart | kSelect);
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (both) {
        if (self.selectStartDownAt <= 0) self.selectStartDownAt = now;
        if (!self.selectStartLongFired && now - self.selectStartDownAt >= 0.4) {
            self.selectStartLongFired = YES;
            [self toggleMenu];
        }
    } else {
        self.selectStartDownAt = 0;
        self.selectStartLongFired = NO;
    }
}

- (void)toggleMenu {
    if (self.panelView.hidden) {
        [self openMenu];
    } else {
        [self closePanel];
    }
}

- (void)openMenu {
    [self openPanel];
}

- (void)onHapticsTopologyDidChange:(NSNotification *)note {
    (void)note;
    if (self.hapticsHwLabel) {
        self.hapticsHwLabel.text = [NSString stringWithFormat:@"%@: %@",
                                    MCLoc(@"震动通道", @"Actuator"),
                                    [[MCControllerHaptics shared] activeHardwareSummary]];
    }
}

- (void)buildCapsule {
    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
    UIVisualEffectView *blurView = [[UIVisualEffectView alloc] initWithEffect:blur];
    blurView.layer.cornerRadius = 17.0;
    blurView.layer.masksToBounds = YES;
    blurView.layer.borderWidth = 0.75;
    blurView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    self.capsuleView = blurView;

    CGFloat w = MAX(self.view.bounds.size.width, 400.0);
    blurView.frame = CGRectMake(w - 318.0, 14.0, 304.0, 34.0);
    blurView.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleBottomMargin;
    [self.view addSubview:blurView];
    self.overlayWindow.capsuleView = blurView;

    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(11, 13, 8, 8)];
    dot.layer.cornerRadius = 4.0;
    dot.backgroundColor = [UIColor colorWithRed:0.20 green:0.86 blue:0.48 alpha:1.0];
    dot.userInteractionEnabled = NO;
    [blurView.contentView addSubview:dot];
    self.thermalDot = dot;

    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(25, 0, 235, 34)];
    lbl.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightSemibold];
    lbl.textColor = [UIColor colorWithWhite:0.96 alpha:1.0];
    lbl.adjustsFontSizeToFitWidth = YES;
    lbl.minimumScaleFactor = 0.80;
    lbl.text = @"-- FPS · -- ms · STATIC";
    lbl.userInteractionEnabled = NO;
    [blurView.contentView addSubview:lbl];
    self.capsuleLabel = lbl;

    /* Main capsule area explicitly opens the menu. The old whole-capsule tap recognizer could
       fire together with the eye button and was easily mistaken for "hide HUD forever". */
    UIButton *mainBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    mainBtn.frame = CGRectMake(0, 0, 266, 34);
    mainBtn.backgroundColor = UIColor.clearColor;
    mainBtn.accessibilityIdentifier = @"bb_hud_capsule_open_menu";
    mainBtn.accessibilityLabel = MCLoc(@"打开 Bloodborne 控制中心", @"Open Bloodborne Control Center");
    [mainBtn addTarget:self action:@selector(openMenu) forControlEvents:UIControlEventTouchUpInside];
    [blurView.contentView addSubview:mainBtn];
    self.capsuleMainBtn = mainBtn;

    UIButton *hideBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    hideBtn.frame = CGRectMake(270, 2, 30, 30);
    [hideBtn setImage:[UIImage systemImageNamed:@"eye.slash.fill"] forState:UIControlStateNormal];
    hideBtn.tintColor = [UIColor colorWithWhite:0.78 alpha:0.95];
    hideBtn.accessibilityIdentifier = @"bb_hud_capsule_minimize";
    hideBtn.accessibilityLabel = MCLoc(@"收缩为右缘唤醒条", @"Collapse to edge tab");
    [hideBtn addTarget:self action:@selector(collapseCapsule) forControlEvents:UIControlEventTouchUpInside];
    [blurView.contentView addSubview:hideBtn];
    self.collapseBtn = hideBtn;

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPanCapsule:)];
    [blurView addGestureRecognizer:pan];
}

- (void)buildEdgeStrip {
    UIButton *strip = [UIButton buttonWithType:UIButtonTypeCustom];
    CGFloat w = MAX(self.view.bounds.size.width, 400.0);
    strip.frame = CGRectMake(w - 46.0, 60.0, 42.0, 42.0);
    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
    UIVisualEffectView *bg = [[UIVisualEffectView alloc] initWithEffect:blur];
    bg.frame = strip.bounds;
    bg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    bg.layer.cornerRadius = 14.0;
    bg.layer.masksToBounds = YES;
    bg.layer.borderWidth = 0.75;
    bg.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.26].CGColor;
    bg.userInteractionEnabled = NO;
    [strip addSubview:bg];
    [strip setTitle:@"⚙️" forState:UIControlStateNormal];
    strip.titleLabel.font = [UIFont systemFontOfSize:18.0];
    strip.accessibilityIdentifier = @"bb_hud_restore_tab";
    strip.accessibilityLabel = MCLoc(@"恢复控制中心胶囊并打开菜单", @"Restore control capsule and open menu");
    strip.backgroundColor = UIColor.clearColor;
    strip.hidden = YES;
    strip.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [strip addTarget:self action:@selector(onRestoreTab) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:strip];
    self.edgeStripView = strip;
    self.restoreTab = strip;
    self.overlayWindow.edgeStripView = strip;
}

- (void)onRestoreTab {
    [self restoreCapsule];
    [self openMenu];
}

- (void)onPanCapsule:(UIPanGestureRecognizer *)pan {
    CGPoint delta = [pan translationInView:self.view];
    [pan setTranslation:CGPointZero inView:self.view];
    CGRect f = self.capsuleView.frame;
    CGRect b = self.view.bounds;
    UIEdgeInsets ins = self.view.safeAreaInsets;
    f.origin.x = MIN(MAX(ins.left + 8.0, f.origin.x + delta.x), b.size.width - f.size.width - ins.right - 8.0);
    f.origin.y = MIN(MAX(ins.top + 8.0, f.origin.y + delta.y), b.size.height - f.size.height - ins.bottom - 8.0);
    self.capsuleView.frame = f;
    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        CGFloat leftEdge = ins.left + 12.0;
        CGFloat rightEdge = b.size.width - f.size.width - ins.right - 12.0;
        f.origin.x = (CGRectGetMidX(f) < b.size.width * 0.5) ? leftEdge : rightEdge;
        [UIView animateWithDuration:0.22 animations:^{
            self.capsuleView.frame = f;
        }];
    }
}

- (void)collapseCapsule {
    CGRect cf = self.capsuleView.frame;
    CGFloat w = self.view.bounds.size.width;
    self.edgeStripView.frame = CGRectMake(w - 46.0, MAX(14.0, cf.origin.y), 42.0, 42.0);
    self.capsuleView.hidden = YES;
    self.edgeStripView.hidden = NO;
}

- (void)restoreCapsule {
    self.edgeStripView.hidden = YES;
    self.capsuleView.hidden = NO;
}

- (UISegmentedControl *)bbSegmentWithItems:(NSArray<NSString *> *)items action:(SEL)action {
    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:items];
    seg.selectedSegmentTintColor = [UIColor colorWithRed:0.14 green:0.42 blue:0.78 alpha:0.92];
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.90 alpha:1.0]}
                       forState:UIControlStateNormal];
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.whiteColor}
                       forState:UIControlStateSelected];
    [seg addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    return seg;
}

- (UIStackView *)bbSwitchRow:(NSString *)title toggle:(UISwitch *)sw {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 8.0;
    UILabel *l = [[UILabel alloc] init];
    l.text = title;
    l.font = [UIFont systemFontOfSize:13.0];
    l.textColor = [UIColor colorWithWhite:0.94 alpha:1.0];
    l.numberOfLines = 0;
    [l setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    sw.transform = CGAffineTransformMakeScale(0.82, 0.82);
    [row addArrangedSubview:l];
    [row addArrangedSubview:sw];
    return row;
}

- (UIButton *)bbActionButton:(NSString *)title
                      symbol:(NSString *)symbol
                 destructive:(BOOL)destructive
                      action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = title;
    if (symbol.length) {
        cfg.image = [UIImage systemImageNamed:symbol];
        cfg.imagePadding = 6.0;
    }
    cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *inAttr) {
        NSMutableDictionary *m = [inAttr mutableCopy];
        m[NSFontAttributeName] = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
        return m;
    };
    cfg.baseForegroundColor = UIColor.whiteColor;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(9, 8, 9, 8);
    cfg.background.backgroundColor = destructive
        ? [UIColor colorWithRed:0.65 green:0.16 blue:0.16 alpha:0.82]
        : [UIColor colorWithWhite:1.0 alpha:0.12];
    cfg.background.cornerRadius = 8.0;
    b.configuration = cfg;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)buildFPSBar {
    UIVisualEffectView *bar = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
    CGFloat w = MAX(self.view.bounds.size.width, 480.0);
    const CGFloat barW = 200.0;
    /* Sit immediately left of the default capsule position so the two glass pills never overlap. */
    bar.frame = CGRectMake(MAX(8.0, w - 318.0 - 8.0 - barW), 12.0, barW, 26.0);
    bar.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin;
    bar.layer.cornerRadius = 13.0;
    bar.layer.masksToBounds = YES;
    bar.layer.borderWidth = 0.6;
    bar.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    bar.userInteractionEnabled = NO;
    bar.accessibilityIdentifier = @"bb_hud_top_fps_bar";
    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(8, 0, 184, 26)];
    lbl.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightSemibold];
    lbl.textColor = [UIColor colorWithWhite:0.94 alpha:1.0];
    lbl.textAlignment = NSTextAlignmentCenter;
    lbl.adjustsFontSizeToFitWidth = YES;
    lbl.minimumScaleFactor = 0.75;
    lbl.text = @"-- FPS · -- JIT · --°C";
    lbl.userInteractionEnabled = NO;
    [bar.contentView addSubview:lbl];
    self.fpsBarView = bar;
    self.fpsBarLabel = lbl;
    bar.hidden = YES;
    [self.view addSubview:bar];
}

- (void)buildControlPanel {
    UIView *backdrop = [[UIView alloc] initWithFrame:self.view.bounds];
    backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    backdrop.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.48];
    backdrop.hidden = YES;
    [self.view addSubview:backdrop];
    self.panelBackdrop = backdrop;
    self.panelView = backdrop;
    self.overlayWindow.panelBackdropView = backdrop;

    UITapGestureRecognizer *dismissTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(closePanel)];
    dismissTap.cancelsTouchesInView = NO;
    UIView *scrim = [[UIView alloc] initWithFrame:backdrop.bounds];
    scrim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [scrim addGestureRecognizer:dismissTap];
    [backdrop addSubview:scrim];

    UIVisualEffectView *card = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.layer.cornerRadius = 18.0;
    card.layer.masksToBounds = YES;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    [backdrop addSubview:card];
    self.panelCard = card;

    /* A scroll view has no intrinsic height. Without a preferred card height Auto Layout
       collapses the card to 0 pt and the menu becomes invisible even though the backdrop is
       shown. Let the solver pick min(560 pt, 94% of the window): comfortable on iPad and a
       full-height scrollable sheet in iPhone landscape. */
    NSLayoutConstraint *preferredCardHeight =
        [card.heightAnchor constraintEqualToConstant:560.0];
    preferredCardHeight.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:backdrop.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:backdrop.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:500.0],
        [card.widthAnchor constraintLessThanOrEqualToAnchor:backdrop.widthAnchor constant:-24.0],
        [card.heightAnchor constraintLessThanOrEqualToAnchor:backdrop.heightAnchor multiplier:0.94],
        preferredCardHeight,
    ]];

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.showsVerticalScrollIndicator = YES;
    scroll.alwaysBounceVertical = YES;
    scroll.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    [card.contentView addSubview:scroll];
    self.panelScrollView = scroll;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:card.contentView.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:card.contentView.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:card.contentView.trailingAnchor],
    ]];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 11.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.layoutMargins = UIEdgeInsetsMake(14, 16, 18, 16);
    stack.layoutMarginsRelativeArrangement = YES;
    [scroll addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
    ]];

    /* Header: title stays visible and "Continue" is always one tap away. */
    UIStackView *hdr = [[UIStackView alloc] init];
    hdr.axis = UILayoutConstraintAxisHorizontal;
    hdr.alignment = UIStackViewAlignmentCenter;
    hdr.spacing = 8.0;
    UILabel *titleLbl = [[UILabel alloc] init];
    titleLbl.text = MCLoc(@"MachBox · Bloodborne 控制中心", @"MachBox · Bloodborne Control Center");
    titleLbl.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightBold];
    titleLbl.textColor = UIColor.whiteColor;
    titleLbl.adjustsFontSizeToFitWidth = YES;
    titleLbl.minimumScaleFactor = 0.78;
    titleLbl.accessibilityIdentifier = @"bb_hud_menu_title";
    [titleLbl setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    UIButton *closeBtn = [self bbActionButton:MCLoc(@"✕ 继续游戏", @"✕ Continue") symbol:nil destructive:NO action:@selector(closePanel)];
    closeBtn.accessibilityIdentifier = @"bb_hud_continue";
    [hdr addArrangedSubview:titleLbl];
    [hdr addArrangedSubview:closeBtn];
    [stack addArrangedSubview:hdr];

    UILabel *stats = [[UILabel alloc] init];
    stats.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightMedium];
    stats.textColor = [UIColor colorWithRed:0.55 green:0.86 blue:0.95 alpha:1.0];
    stats.numberOfLines = 0;
    stats.text = MCLoc(@"FPS -- · JIT -- · 温度 --°C", @"FPS -- · JIT -- · Temp --°C");
    [stack addArrangedSubview:stats];
    self.statsHeaderLabel = stats;

    UIStackView *homeRow = [[UIStackView alloc] init];
    homeRow.axis = UILayoutConstraintAxisHorizontal;
    homeRow.alignment = UIStackViewAlignmentCenter;
    homeRow.spacing = 8.0;
    UIButton *homeBtn = [self bbActionButton:MCLoc(@"返回游戏库", @"Back to Library") symbol:@"house.fill" destructive:YES action:@selector(onBackToLibrary)];
    homeBtn.accessibilityIdentifier = @"bb_hud_back_to_library";
    self.backToLibraryBtn = homeBtn;
    UILabel *homeNote = [[UILabel alloc] init];
    homeNote.text = MCLoc(@"安全退出引擎，下次打开自动回到游戏库", @"Safe engine exit; next launch opens the library");
    homeNote.font = [UIFont systemFontOfSize:10.5];
    homeNote.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    homeNote.numberOfLines = 0;
    [homeRow addArrangedSubview:homeBtn];
    [homeRow addArrangedSubview:homeNote];
    [stack addArrangedSubview:homeRow];

    /* High-frequency switches are first; everything lives in one vertical scroll view. */
    self.fiSwitch = [[UISwitch alloc] init];
    [self.fiSwitch addTarget:self action:@selector(onFiToggled:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:[self bbSwitchRow:MCLoc(@"MetalFX 60 帧生成 (30→60 插帧)", @"MetalFX 60 FPS Frame Gen (30→60)") toggle:self.fiSwitch]];

    self.touchSwitch = [[UISwitch alloc] init];
    [self.touchSwitch addTarget:self action:@selector(onTouchToggled:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:[self bbSwitchRow:MCLoc(@"屏幕虚拟触控手柄", @"On-Screen Virtual Gamepad") toggle:self.touchSwitch]];

    self.fpsBarSwitch = [[UISwitch alloc] init];
    self.fpsBarSwitch.accessibilityIdentifier = @"bb_hud_fpsbar_switch";
    [self.fpsBarSwitch addTarget:self action:@selector(onFPSBarToggled:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:[self bbSwitchRow:MCLoc(@"顶部帧率栏常驻显示", @"Always Show Top FPS Bar") toggle:self.fpsBarSwitch]];

    [stack addArrangedSubview:[self sectionLabel:MCLoc(@"帧率上限", @"Frame Rate Limit")]];
    self.fpsSeg = [self bbSegmentWithItems:@[MCLoc(@"锁 30", @"30 FPS"), MCLoc(@"60", @"60 FPS"), MCLoc(@"无限制", @"Unlimited")]
                                   action:@selector(onFpsLimitChanged:)];
    [stack addArrangedSubview:self.fpsSeg];

    self.hdrSeg = [self bbSegmentWithItems:@[MCLoc(@"SDR（推荐）", @"SDR (Recommended)"), MCLoc(@"Auto-HDR 64-bit", @"Auto-HDR 64-bit")]
                                   action:@selector(onHdrChanged:)];
    self.hdrSeg.accessibilityIdentifier = @"bb_hud_hdr_segment";
    [stack addArrangedSubview:self.hdrSeg];
    UILabel *hdrWarn = [[UILabel alloc] init];
    hdrWarn.text = MCLoc(@"Auto-HDR 使用 RGBA16Float 64-bit 输出（约 2× 像素带宽），高发热；建议 SDR。高温时引擎会自动回退。",
                         @"Auto-HDR uses RGBA16Float 64-bit output (~2x pixel bandwidth) and runs hot; SDR recommended. Engine falls back when thermal-critical.");
    hdrWarn.font = [UIFont systemFontOfSize:10.5];
    hdrWarn.textColor = [UIColor colorWithRed:1.0 green:0.72 blue:0.30 alpha:1.0];
    hdrWarn.numberOfLines = 0;
    [stack addArrangedSubview:hdrWarn];

    /* CPU / JIT: actual session mode is read-only telemetry; next-boot mode asks for hot restart. */
    [stack addArrangedSubview:[self sectionLabel:MCLoc(@"CPU / JIT 状态", @"CPU / JIT Status")]];
    UILabel *cpuStatus = [[UILabel alloc] init];
    cpuStatus.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightMedium];
    cpuStatus.textColor = [UIColor colorWithRed:0.55 green:0.86 blue:0.95 alpha:1.0];
    cpuStatus.numberOfLines = 0;
    cpuStatus.text = MCLoc(@"本局实际模式读取中…", @"Reading active session mode…");
    [stack addArrangedSubview:cpuStatus];
    self.cpuStatusLabel = cpuStatus;

    self.cpuSeg = [self bbSegmentWithItems:@[MCLoc(@"⚡ 自动混合 JIT", @"⚡ Auto JIT"), MCLoc(@"🔥 强制混合 JIT", @"🔥 Force JIT"), MCLoc(@"🛡 纯静态", @"🛡 Pure Static")]
                                   action:@selector(onCpuModeChanged:)];
    self.cpuSeg.accessibilityIdentifier = @"bb_hud_cpu_segment";
    [stack addArrangedSubview:self.cpuSeg];
    UILabel *cpuNote = [[UILabel alloc] init];
    cpuNote.text = MCLoc(@"实际模式需冷启动决定；切换下次启动模式会保存并询问是否立即热重启。", @"Active mode is fixed at boot; switching the next-boot mode saves and asks before a hot restart.");
    cpuNote.font = [UIFont systemFontOfSize:10.5];
    cpuNote.textColor = [UIColor colorWithWhite:0.70 alpha:1.0];
    cpuNote.numberOfLines = 0;
    [stack addArrangedSubview:cpuNote];

    UILabel *wgLbl = [[UILabel alloc] init];
    wgLbl.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
    wgLbl.numberOfLines = 0;
    [stack addArrangedSubview:wgLbl];
    self.wgStatusLabel = wgLbl;
    UIButton *wizBtn = [self bbActionButton:MCLoc(@"⚡ 打开 JIT 向导", @"⚡ Open JIT Wizard") symbol:nil destructive:NO action:@selector(onOpenJitWizard)];
    [stack addArrangedSubview:wizBtn];

    /* Live effects (film grain is bit 10, persisted and forwarded). */
    [stack addArrangedSubview:[self sectionLabel:MCLoc(@"画面特效（热调）", @"Visual Effects (Live)")]];
    NSArray<NSDictionary *> *fxList = @[
        @{@"bit": @(BB_MACHBOX_FX_MOTION_BLUR), @"name": MCLoc(@"动态模糊 (Motion Blur)", @"Motion Blur")},
        @{@"bit": @(BB_MACHBOX_FX_CA), @"name": MCLoc(@"色差 (Chromatic Aberration)", @"Chromatic Aberration")},
        @{@"bit": @(BB_MACHBOX_FX_DOF), @"name": MCLoc(@"景深 (Depth of Field)", @"Depth of Field")},
        @{@"bit": @(BB_MACHBOX_FX_SSAO), @"name": MCLoc(@"环境光遮蔽 (SSAO)", @"SSAO")},
        @{@"bit": @(BB_MACHBOX_FX_SSR), @"name": MCLoc(@"屏幕空间反射 (SSR)", @"Screen-Space Reflections")},
        @{@"bit": @(BB_MACHBOX_FX_BLOOM), @"name": MCLoc(@"泛光辉光 (Bloom)", @"Bloom")},
        @{@"bit": @(BB_MACHBOX_FX_GAME_AA), @"name": MCLoc(@"游戏内抗锯齿 (Game AA)", @"Game Anti-Aliasing")},
        @{@"bit": @(BB_MACHBOX_FX_FILM_GRAIN), @"name": MCLoc(@"胶片颗粒 (Film Grain)", @"Film Grain")},
        @{@"bit": @(BB_MACHBOX_FX_SKIP_INTRO), @"name": MCLoc(@"跳过开场动画（下次启动生效，立即保存）", @"Skip Intro (next launch; saved now)")},
        @{@"bit": @(BB_MACHBOX_FX_DYNAMIC_SHADOWS), @"name": MCLoc(@"动态阴影 (Dynamic Shadows)", @"Dynamic Shadows")},
        @{@"bit": @(BB_MACHBOX_FX_SHARPEN), @"name": MCLoc(@"MetalFX 锐化 (Sharpen)", @"MetalFX Sharpen")},
    ];
    for (NSDictionary *fx in fxList) {
        UISwitch *sw = [[UISwitch alloc] init];
        sw.tag = [fx[@"bit"] integerValue];
        sw.accessibilityIdentifier = [NSString stringWithFormat:@"bb_hud_fx_%ld", (long)sw.tag];
        [sw addTarget:self action:@selector(onEffectToggled:) forControlEvents:UIControlEventValueChanged];
        [stack addArrangedSubview:[self bbSwitchRow:fx[@"name"] toggle:sw]];
        [self.fxSwitches addObject:sw];
    }

    [stack addArrangedSubview:[self sectionLabel:MCLoc(@"Model LOD", @"Model LOD")]];
    self.lodSeg = [self bbSegmentWithItems:@[MCLoc(@"极高 (-2)", @"Ultra (-2)"), MCLoc(@"默认 (0)", @"Default (0)"), MCLoc(@"中 (+1)", @"Med (+1)"), MCLoc(@"低 (+2)", @"Low (+2)")]
                                   action:@selector(onLodChanged:)];
    [stack addArrangedSubview:self.lodSeg];

    /* Controller, haptics, audio and Switch 2 BLE. */
    [stack addArrangedSubview:[self sectionLabel:MCLoc(@"手柄与 HD 震动", @"Controller & HD Haptics")]];
    self.swapOxSwitch = [[UISwitch alloc] init];
    [self.swapOxSwitch addTarget:self action:@selector(onSwapOxToggled:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:[self bbSwitchRow:MCLoc(@"O / X 确认键互换", @"Swap O / X Confirm") toggle:self.swapOxSwitch]];

    UILabel *hapHwLbl = [[UILabel alloc] init];
    hapHwLbl.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightSemibold];
    hapHwLbl.textColor = [UIColor colorWithRed:0.46 green:0.94 blue:0.88 alpha:1.0];
    hapHwLbl.numberOfLines = 0;
    [stack addArrangedSubview:hapHwLbl];
    self.hapticsHwLabel = hapHwLbl;
    UILabel *padLbl = [[UILabel alloc] init];
    padLbl.text = [NSString stringWithFormat:MCLoc(@"已连接手柄: %@", @"Connected controller: %@"), [[MCGamepadBus shared] connectedControllersSummary]];
    padLbl.font = [UIFont systemFontOfSize:11.5];
    padLbl.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    padLbl.numberOfLines = 0;
    [stack addArrangedSubview:padLbl];

    self.hapticsSeg = [self bbSegmentWithItems:@[MCLoc(@"触感自动", @"Auto"), MCLoc(@"仅原生", @"Native"), MCLoc(@"音频加强", @"Audio"), MCLoc(@"关闭", @"Off")]
                                       action:@selector(onHapticsModeChanged:)];
    [stack addArrangedSubview:self.hapticsSeg];
    self.hapticsStrengthSeg = [self bbSegmentWithItems:@[MCLoc(@"弱 55%", @"Low 55%"), MCLoc(@"中 85%", @"Med 85%"), MCLoc(@"强 100%", @"High 100%")]
                                               action:@selector(onHapticsStrengthChanged:)];
    [stack addArrangedSubview:self.hapticsStrengthSeg];

    UIStackView *hapTestRow = [[UIStackView alloc] init];
    hapTestRow.axis = UILayoutConstraintAxisHorizontal;
    hapTestRow.distribution = UIStackViewDistributionFillEqually;
    hapTestRow.spacing = 6.0;
    const struct { const char *zh; const char *en; SEL sel; } testSpecs[3] = {
        {"测试左马达", "Test Left", @selector(onTestHapticsLeft)},
        {"测试右马达", "Test Right", @selector(onTestHapticsRight)},
        {"测试双震", "Test Dual", @selector(onTestHapticsDual)},
    };
    for (int i = 0; i < 3; i++) {
        UIButton *tb = [self bbActionButton:MCLoc(@(testSpecs[i].zh), @(testSpecs[i].en)) symbol:nil destructive:NO action:testSpecs[i].sel];
        [hapTestRow addArrangedSubview:tb];
    }
    [stack addArrangedSubview:hapTestRow];

    UIStackView *ns2Row = [[UIStackView alloc] init];
    ns2Row.axis = UILayoutConstraintAxisHorizontal;
    ns2Row.alignment = UIStackViewAlignmentCenter;
    ns2Row.spacing = 8.0;
    UILabel *ns2Lbl = [[UILabel alloc] init];
    ns2Lbl.font = [UIFont systemFontOfSize:11.5];
    ns2Lbl.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    ns2Lbl.numberOfLines = 0;
    [ns2Row addArrangedSubview:ns2Lbl];
    UIButton *ns2Btn = [self bbActionButton:MCLoc(@"扫描 Switch 2", @"Scan NS2BLE") symbol:nil destructive:NO action:@selector(onScanNs2)];
    [ns2Row addArrangedSubview:ns2Btn];
    [stack addArrangedSubview:ns2Row];
    self.ns2StatusLabel = ns2Lbl;

    [stack addArrangedSubview:[self sectionLabel:MCLoc(@"音频与显示", @"Audio & Display")]];
    self.audioSeg = [self bbSegmentWithItems:@[MCLoc(@"立体声 2.0", @"Stereo 2.0"), MCLoc(@"原生 7.1 空间音频", @"Native 7.1 Spatial")]
                                     action:@selector(onAudioModeChanged:)];
    [stack addArrangedSubview:self.audioSeg];
    self.aspectSeg = [self bbSegmentWithItems:@[MCLoc(@"16:9 标准", @"16:9 Standard"), MCLoc(@"全屏超宽", @"Full Ultrawide")]
                                      action:@selector(onAspectChanged:)];
    [stack addArrangedSubview:self.aspectSeg];

    /* Game info and save backup. */
    [stack addArrangedSubview:[self sectionLabel:MCLoc(@"游戏信息与存档", @"Game Info & Saves")]];
    UILabel *infoLbl = [[UILabel alloc] init];
    infoLbl.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightSemibold];
    infoLbl.textColor = [UIColor colorWithWhite:0.88 alpha:1.0];
    infoLbl.numberOfLines = 0;
    infoLbl.text = BBMachBoxGameInfoLine(self.dataDir);
    [stack addArrangedSubview:infoLbl];
    self.gameInfoLabel = infoLbl;
    UIButton *backupBtn = [self bbActionButton:MCLoc(@"备份并分享血源存档", @"Backup & Share Bloodborne Saves") symbol:@"square.and.arrow.up" destructive:NO action:@selector(onBackupSaves)];
    backupBtn.accessibilityIdentifier = @"bb_hud_backup_saves";
    self.backupSavesBtn = backupBtn;
    [stack addArrangedSubview:backupBtn];
    UILabel *saveNote = [[UILabel alloc] init];
    saveNote.text = MCLoc(@"打包 user/savedata 为 ZIP 并调起系统分享面板；目录不存在时会给出提示。", @"Zips user/savedata and opens the system share sheet; reports a clear error when missing.");
    saveNote.font = [UIFont systemFontOfSize:10.5];
    saveNote.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    saveNote.numberOfLines = 0;
    [stack addArrangedSubview:saveNote];

    /* Dirty banner for next-launch-only options. */
    UIView *banner = [[UIView alloc] init];
    banner.backgroundColor = [UIColor colorWithRed:0.65 green:0.18 blue:0.14 alpha:0.92];
    banner.layer.cornerRadius = 10.0;
    banner.hidden = YES;
    UIStackView *bStack = [[UIStackView alloc] init];
    bStack.axis = UILayoutConstraintAxisHorizontal;
    bStack.alignment = UIStackViewAlignmentCenter;
    bStack.spacing = 8.0;
    bStack.layoutMargins = UIEdgeInsetsMake(8, 10, 8, 10);
    bStack.layoutMarginsRelativeArrangement = YES;
    bStack.translatesAutoresizingMaskIntoConstraints = NO;
    [banner addSubview:bStack];
    [NSLayoutConstraint activateConstraints:@[
        [bStack.topAnchor constraintEqualToAnchor:banner.topAnchor],
        [bStack.bottomAnchor constraintEqualToAnchor:banner.bottomAnchor],
        [bStack.leadingAnchor constraintEqualToAnchor:banner.leadingAnchor],
        [bStack.trailingAnchor constraintEqualToAnchor:banner.trailingAnchor],
    ]];
    UILabel *bLbl = [[UILabel alloc] init];
    bLbl.text = MCLoc(@"分辨率/比例/CPU 模式将在重启后生效", @"Resolution/aspect/CPU mode apply after restart");
    bLbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    bLbl.textColor = UIColor.whiteColor;
    bLbl.numberOfLines = 0;
    UIButton *bBtn = [self bbActionButton:MCLoc(@"保存并热重启", @"Save & Restart") symbol:nil destructive:NO action:@selector(applyAndRestart)];
    [bStack addArrangedSubview:bLbl];
    [bStack addArrangedSubview:bBtn];
    [stack addArrangedSubview:banner];
    self.dirtyBanner = banner;

    UIStackView *btnRow = [[UIStackView alloc] init];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.distribution = UIStackViewDistributionFillEqually;
    btnRow.spacing = 8.0;
    UIButton *f1Btn = [self bbActionButton:MCLoc(@"底层引擎菜单 (F1)", @"Engine Menu (F1)") symbol:nil destructive:NO action:@selector(onToggleEngineMenu)];
    self.f1Btn = f1Btn;
    [btnRow addArrangedSubview:f1Btn];
    UIButton *exitBtn = [self bbActionButton:MCLoc(@"退出当前游戏", @"Exit Game") symbol:nil destructive:YES action:@selector(onExitGame)];
    [btnRow addArrangedSubview:exitBtn];
    [stack addArrangedSubview:btnRow];

    const char *showF1Env = getenv("BB_SHOW_IMGUI_BTN");
    f1Btn.hidden = !(self.editedProfile.show_debug_imgui_btn != 0 || (showF1Env && showF1Env[0] == '1'));
}

- (UILabel *)sectionLabel:(NSString *)text {
    UILabel *l = [[UILabel alloc] init];
    l.text = text;
    l.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightBold];
    l.textColor = [UIColor colorWithWhite:0.62 alpha:1.0];
    return l;
}

- (void)syncPanelUI {
    for (UIButton *b in self.presetButtons) {
        BOOL sel = (b.tag == self.editedProfile.preset);
        UIButtonConfiguration *cfg = [b.configuration copy];
        cfg.background.backgroundColor = sel
            ? [UIColor colorWithRed:0.16 green:0.46 blue:0.82 alpha:0.55]
            : [UIColor colorWithWhite:1.0 alpha:0.06];
        cfg.background.strokeColor = sel
            ? [UIColor colorWithRed:0.35 green:0.72 blue:1.0 alpha:0.95]
            : [UIColor colorWithWhite:1.0 alpha:0.12];
        b.configuration = cfg;
    }
    self.aspectSeg.selectedSegmentIndex = (self.editedProfile.aspect_mode == BB_MACHBOX_ASPECT_AUTO) ? 1 : 0;
    if (self.editedProfile.cpu_mode == BBProfileCpuModeForceJIT) self.cpuSeg.selectedSegmentIndex = 1;
    else if (self.editedProfile.cpu_mode == BBProfileCpuModePureStatic) self.cpuSeg.selectedSegmentIndex = 2;
    else self.cpuSeg.selectedSegmentIndex = 0;

    self.fiSwitch.on = (self.editedProfile.metalfx_fi != 0);
    self.fpsSeg.selectedSegmentIndex = (self.editedProfile.fps_limit >= 1000) ? 2 : ((self.editedProfile.fps_limit >= 50) ? 1 : 0);
    static const int kLodVals[] = {-2, 0, 1, 2};
    NSInteger lodIdx = 1;
    for (NSInteger i = 0; i < 4; i++) {
        if (kLodVals[i] == self.editedProfile.model_lod) { lodIdx = i; break; }
    }
    self.lodSeg.selectedSegmentIndex = lodIdx;

    self.hdrSeg.selectedSegmentIndex = (self.editedProfile.hdr_mode == BB_MACHBOX_HDR_OFF) ? 0 : 1;
    self.audioSeg.selectedSegmentIndex = (self.editedProfile.audio_mode == BB_MACHBOX_AUDIO_STEREO) ? 0 : 1;
    self.hapticsSeg.selectedSegmentIndex = (self.editedProfile.haptics_mode <= BBHapticsModeOff)
        ? (NSInteger)self.editedProfile.haptics_mode : 0;
    if (self.hapticsStrengthSeg) {
        NSString *sRaw = ([NSUserDefaults.standardUserDefaults stringForKey:@"MCHapticsStrength"] ?: @"medium").lowercaseString;
        self.hapticsStrengthSeg.selectedSegmentIndex =
            ([sRaw isEqualToString:@"low"] || [sRaw isEqualToString:@"weak"] || [sRaw isEqualToString:@"light"]) ? 0 :
            (([sRaw isEqualToString:@"high"] || [sRaw isEqualToString:@"strong"]) ? 2 : 1);
    }
    if (self.hapticsHwLabel) {
        self.hapticsHwLabel.text = [NSString stringWithFormat:@"%@: %@",
                                    MCLoc(@"震动通道", @"Actuator"),
                                    [[MCControllerHaptics shared] activeHardwareSummary]];
    }
    self.ns2StatusLabel.text = [NSString stringWithFormat:@"Switch 2 NS2BLE: %@", [[MCGamepadBus shared] ns2StatusSummary]];
    self.swapOxSwitch.on = (self.editedProfile.swap_ox != 0);
    for (UISwitch *sw in self.fxSwitches) {
        sw.on = ((self.editedProfile.effects_mask & (uint32_t)sw.tag) != 0);
    }
    self.touchSwitch.on = (self.editedProfile.touch_controls != 0);
    self.gameInfoLabel.text = BBMachBoxGameInfoLine(self.dataDir);
    self.fpsBarSwitch.on = (self.editedProfile.show_fps_bar != 0);
    self.fpsBarView.hidden = (self.editedProfile.show_fps_bar == 0);
    NSString *utunIf = nil;
    BOOL wgReady = MCBuiltinJITHasActiveLoopbackUtun(&utunIf);
    if (self.wgStatusLabel) {
        self.wgStatusLabel.text = wgReady
            ? [NSString stringWithFormat:MCLoc(@"🟢 WireGuard 回环就绪 (%@ · 10.7.0.2)", @"🟢 WireGuard loopback ready (%@ · 10.7.0.2)"), utunIf ?: @"utun"]
            : MCLoc(@"⚪ 未检测到本机 WireGuard utun（自动模式会降级纯静态）", @"⚪ Local WireGuard utun inactive (Auto falls back to Static)");
        self.wgStatusLabel.textColor = wgReady
            ? [UIColor colorWithRed:0.35 green:0.92 blue:0.55 alpha:1.0]
            : [UIColor colorWithRed:0.98 green:0.78 blue:0.32 alpha:1.0];
    }

    BOOL dirty = (self.editedProfile.preset != self.activeProfile.preset ||
                  self.editedProfile.aspect_mode != self.activeProfile.aspect_mode ||
                  self.editedProfile.cpu_mode != self.activeProfile.cpu_mode ||
                  ((self.editedProfile.effects_mask & BB_MACHBOX_FX_SKIP_INTRO) !=
                   (self.activeProfile.effects_mask & BB_MACHBOX_FX_SKIP_INTRO)));
    self.dirtyBanner.hidden = !dirty;
}

- (void)openPanel {
    /* Opening the MachBox HUD takes touches away from the engine's on-screen pad for the duration
       of the menu. Releasing its fingers here prevents a virtual right stick from staying held
       after a touch sequence is cancelled by the overlay window. */
    [self sendEngineActionAsync:2]; /* BB_MACHBOX_ACTION_TOUCH_HIDE */
    /* Opening the menu always brings the capsule back; it can never strand the user with no HUD. */
    if (self.capsuleView.hidden) [self restoreCapsule];
    self.panelBackdrop.hidden = NO;
    self.panelView.hidden = NO;
    self.overlayWindow.panelExpanded = YES;
    self.overlayWindow.desiredVisible = YES;
    self.overlayWindow.hidden = NO;
    [self syncPanelUI];
    [self.panelScrollView flashScrollIndicators];
}

- (void)closePanel {
    self.panelBackdrop.hidden = YES;
    self.overlayWindow.panelExpanded = NO;
    /* Restore the user's on-screen pad choice. AUTO would also work, but SHOW/HIDE keeps the
       runtime override in sync with the profile even when BB_TOUCH_CONTROLS was inherited. */
    [self sendEngineActionAsync:(self.editedProfile.touch_controls ? 3 : 2)];
}

/* Engine touch actions take the same locks as the game's SDL event thread.  Fire them off the
   UIKit main thread so opening the MachBox HUD can never stall the menu animation or the
   telemetry timers while the engine releases held virtual-pad fingers. */
- (void)sendEngineActionAsync:(int)action {
    bb_machbox_send_action_fn fn = self.sendActionFn;
    if (!fn) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        fn(action);
    });
}

- (void)selectPreset:(UIButton *)sender {
    BBProfilePreset preset = (BBProfilePreset)sender.tag;
    BBMachBoxProfile next = self.editedProfile;
    next.preset = preset;
    BBMachBoxComputeDimensions(next.preset, next.aspect_mode,
                               &next.render_width, &next.render_height,
                               &next.output_width, &next.output_height);
    self.editedProfile = next;
    BBMachBoxSaveProfile(self.dataDir, &next);
    [self syncPanelUI];
}

- (void)onAspectChanged:(UISegmentedControl *)seg {
    BBMachBoxProfile next = self.editedProfile;
    next.aspect_mode = (seg.selectedSegmentIndex == 1) ? BB_MACHBOX_ASPECT_AUTO : BB_MACHBOX_ASPECT_16_9;
    BBMachBoxComputeDimensions(next.preset, next.aspect_mode,
                               &next.render_width, &next.render_height,
                               &next.output_width, &next.output_height);
    self.editedProfile = next;
    BBMachBoxSaveProfile(self.dataDir, &next);
    [self syncPanelUI];
}

- (void)onCpuModeChanged:(UISegmentedControl *)seg {
    BBMachBoxProfile next = self.editedProfile;
    if (seg.selectedSegmentIndex == 1) next.cpu_mode = BBProfileCpuModeForceJIT;
    else if (seg.selectedSegmentIndex == 2) next.cpu_mode = BBProfileCpuModePureStatic;
    else next.cpu_mode = BBProfileCpuModeAutoJIT;
    self.editedProfile = next;
    BBMachBoxSaveProfile(self.dataDir, &next);
    [self syncPanelUI];

    const char *smoke = getenv("BB_HUD_SMOKE");
    if (smoke && smoke[0] == '1') return;

    NSString *modeTitle = BBMachBoxCpuModeShortTitle(next.cpu_mode);
    UIAlertController *al = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:MCLoc(@"已切换下次启动为［%@］", @"Next Boot Saved: [%@]"), modeTitle]
                                                                message:MCLoc(@"JIT 内存池与静态重编译调度需在游戏冷启动时初始化。\n当前这一局仍维持启动时的模式运行，是否立即保存配置并重进游戏以应用新模式？",
                                                                              @"TXM JIT pool initializes on cold start only.\nCurrent session keeps its boot CPU mode. Restart cleanly now to apply?")
                                                         preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [al addAction:[UIAlertAction actionWithTitle:MCLoc(@"保存并立即重进游戏", @"Save & Restart Now") style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
        [weakSelf applyAndRestart];
    }]];
    [al addAction:[UIAlertAction actionWithTitle:MCLoc(@"稍后手动重进", @"Later") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:al animated:YES completion:nil];
}

- (void)onFiToggled:(UISwitch *)sw {
    BBMachBoxProfile next = self.editedProfile;
    next.metalfx_fi = sw.isOn ? 1 : 0;
    self.editedProfile = next;
    self->_activeProfile.metalfx_fi = next.metalfx_fi;
    BBMachBoxSaveProfile(self.dataDir, &next);
    if (self.setMetalFxFiFn) {
        self.setMetalFxFiFn(next.metalfx_fi);
    }
    [self syncPanelUI];
}

- (void)onLodChanged:(UISegmentedControl *)seg {
    static const int kLodVals[] = {-2, 0, 1, 2};
    NSInteger idx = MAX(0, MIN(3, seg.selectedSegmentIndex));
    BBMachBoxProfile next = self.editedProfile;
    next.model_lod = kLodVals[idx];
    self.editedProfile = next;
    self->_activeProfile.model_lod = next.model_lod;
    [self pushLiveEffects:next.effects_mask];
    [self syncPanelUI];
}

- (void)onFpsLimitChanged:(UISegmentedControl *)seg {
    int lim = 30;
    if (seg.selectedSegmentIndex == 1) lim = 60;
    else if (seg.selectedSegmentIndex == 2) lim = 1000;
    BBMachBoxProfile next = self.editedProfile;
    next.fps_limit = lim;
    self.editedProfile = next;
    self->_activeProfile.fps_limit = lim;
    [self pushLiveEffects:next.effects_mask];
    [self syncPanelUI];
}

- (void)applyHdrMode:(uint32_t)hdrMode {
    BBMachBoxProfile next = self.editedProfile;
    next.hdr_mode = (hdrMode <= BB_MACHBOX_HDR_BT2446A) ? hdrMode : BB_MACHBOX_HDR_OFF;
    self.editedProfile = next;
    self->_activeProfile.hdr_mode = next.hdr_mode;
    BBMachBoxSaveProfile(self.dataDir, &next);
    if (self.setHdrFn) {
        float curEDR = 1.0f, potEDR = 1.0f;
        BBMachBoxQueryScreenEDR(self.view.window.windowScene, &curEDR, &potEDR);
        self.setHdrFn(next.hdr_mode, curEDR, potEDR);
    }
}

- (void)onHdrChanged:(UISegmentedControl *)seg {
    if (seg.selectedSegmentIndex == 0) {
        [self applyHdrMode:BB_MACHBOX_HDR_OFF];
    } else {
        /* "Auto-HDR 64-bit" maps to the thermal-aware Pumbo 16F pipeline. */
        uint32_t mode = (self.editedProfile.hdr_mode != BB_MACHBOX_HDR_OFF)
            ? self.editedProfile.hdr_mode : BB_MACHBOX_HDR_PUMBO;
        [self applyHdrMode:mode];
    }
    [self syncPanelUI];
}

- (void)applyAudioMode:(uint32_t)audioMode {
    BBMachBoxProfile next = self.editedProfile;
    next.audio_mode = (audioMode == BB_MACHBOX_AUDIO_STEREO) ? BB_MACHBOX_AUDIO_STEREO : BB_MACHBOX_AUDIO_SPATIAL_7_1;
    self.editedProfile = next;
    self->_activeProfile.audio_mode = next.audio_mode;
    BBMachBoxSaveProfile(self.dataDir, &next);
    if (self.audioModeChangedHandler) {
        self.audioModeChangedHandler(next.audio_mode);
    }
    if (self.setAudioModeFn) {
        self.setAudioModeFn(next.audio_mode, self.audioRouteMaxCh ?: 2u);
    }
}

- (void)onAudioModeChanged:(UISegmentedControl *)seg {
    uint32_t m = (seg.selectedSegmentIndex == 0) ? BB_MACHBOX_AUDIO_STEREO : BB_MACHBOX_AUDIO_SPATIAL_7_1;
    [self applyAudioMode:m];
    [self syncPanelUI];
}

- (void)onHapticsModeChanged:(UISegmentedControl *)seg {
    uint32_t m = (uint32_t)MAX(0, MIN(3, seg.selectedSegmentIndex));
    BBMachBoxProfile next = self.editedProfile;
    next.haptics_mode = m;
    next.haptics_enabled = (m != BBHapticsModeOff) ? 1 : 0;
    self.editedProfile = next;
    self->_activeProfile.haptics_mode = m;
    self->_activeProfile.haptics_enabled = next.haptics_enabled;
    BBMachBoxSaveProfile(self.dataDir, &next);
    [[BBHapticsManager shared] setHapticsMode:(BBHapticsMode)m];
    if (next.haptics_enabled) {
        [[BBHapticsManager shared] playTestPulse];
    }
    if (self.hapticsToggledHandler) {
        self.hapticsToggledHandler(next.haptics_enabled != 0);
    }
    [self syncPanelUI];
}

- (void)onHapticsStrengthChanged:(UISegmentedControl *)seg {
    static NSString *const keys[] = {@"low", @"medium", @"high"};
    NSInteger idx = MAX(0, MIN(2, seg.selectedSegmentIndex));
    [NSUserDefaults.standardUserDefaults setObject:keys[(NSUInteger)idx] forKey:@"MCHapticsStrength"];
    [NSUserDefaults.standardUserDefaults synchronize];
    [[MCControllerHaptics shared] reloadPreferences];
}

- (void)onTestHaptics {
    [[MCControllerHaptics shared] playStereoTestSequence];
}

- (void)onTestHapticsLeft {
    [[MCControllerHaptics shared] playLeftMotorTestPulse];
}

- (void)onTestHapticsRight {
    [[MCControllerHaptics shared] playRightMotorTestPulse];
}

- (void)onTestHapticsDual {
    [[MCControllerHaptics shared] playDualVisceralTestPulse];
}

- (void)onScanNs2 {
    [[MCGamepadBus shared] ns2ScanNow];
    self.ns2StatusLabel.text = [NSString stringWithFormat:@"Switch 2 NS2BLE: %@", [[MCGamepadBus shared] ns2StatusSummary]];
}

- (void)applySwapOx:(int)enabled {
    BBMachBoxProfile next = self.editedProfile;
    next.swap_ox = enabled ? 1 : 0;
    self.editedProfile = next;
    self->_activeProfile.swap_ox = next.swap_ox;
    BBMachBoxSaveProfile(self.dataDir, &next);
    if (self.setSwapOxFn) {
        self.setSwapOxFn(next.swap_ox);
    }
}

- (void)onSwapOxToggled:(UISwitch *)sw {
    [self applySwapOx:(sw.isOn ? 1 : 0)];
    [self syncPanelUI];
}

- (void)pushLiveEffects:(uint32_t)mask {
    BBMachBoxProfile next = self.editedProfile;
    next.effects_mask = mask & 0x7FFU;
    self.editedProfile = next;
    self->_activeProfile.effects_mask = next.effects_mask;
    BBMachBoxSaveProfile(self.dataDir, &next);
    if (self.setEffectsV5Fn) {
        bb_machbox_live_effects_v5_t fx;
        memset(&fx, 0, sizeof(fx));
        fx.struct_size = sizeof(fx);
        fx.chromatic_aberration = (mask & BB_MACHBOX_FX_CA) ? 1 : 0;
        fx.motion_blur = (mask & BB_MACHBOX_FX_MOTION_BLUR) ? 1 : 0;
        fx.dof = (mask & BB_MACHBOX_FX_DOF) ? 1 : 0;
        fx.ssao = (mask & BB_MACHBOX_FX_SSAO) ? 1 : 0;
        fx.dynamic_shadows = (mask & BB_MACHBOX_FX_DYNAMIC_SHADOWS) ? 1 : 0;
        fx.sharpen = (mask & BB_MACHBOX_FX_SHARPEN) ? 1 : 0;
        fx.game_aa = (mask & BB_MACHBOX_FX_GAME_AA) ? 1 : 0;
        fx.ssr = (mask & BB_MACHBOX_FX_SSR) ? 1 : 0;
        fx.bloom = (mask & BB_MACHBOX_FX_BLOOM) ? 1 : 0;
        fx.skip_intro = (mask & BB_MACHBOX_FX_SKIP_INTRO) ? 1 : 0;
        fx.model_lod = next.model_lod;
        fx.fps_limit = (next.fps_limit >= 1000) ? 0 : (next.fps_limit > 0 ? next.fps_limit : 30);
        self.setEffectsV5Fn(&fx);
    } else if (self.setEffectsFn) {
        struct bb_machbox_effects_config fx;
        memset(&fx, 0, sizeof(fx));
        fx.struct_size = sizeof(fx);
        fx.chromatic_aberration = (mask & BB_MACHBOX_FX_CA) ? 1 : 0;
        fx.motion_blur = (mask & BB_MACHBOX_FX_MOTION_BLUR) ? 1 : 0;
        fx.dof = (mask & BB_MACHBOX_FX_DOF) ? 1 : 0;
        fx.ssao = (mask & BB_MACHBOX_FX_SSAO) ? 1 : 0;
        fx.dynamic_shadows = (mask & BB_MACHBOX_FX_DYNAMIC_SHADOWS) ? 1 : 0;
        fx.sharpen = (mask & BB_MACHBOX_FX_SHARPEN) ? 1 : 0;
        self.setEffectsFn(&fx);
    }
    // Film grain is a present-shader effect outside the v5 effects struct; the existing
    // action channel keeps the 19-symbol ABI untouched and updates the running engine now.
    if (self.sendActionFn) {
        self.sendActionFn((mask & BB_MACHBOX_FX_FILM_GRAIN)
                              ? BB_MACHBOX_ACTION_FILM_GRAIN_ON
                              : BB_MACHBOX_ACTION_FILM_GRAIN_OFF);
    }
}

- (void)onEffectToggled:(UISwitch *)sw {
    uint32_t mask = self.editedProfile.effects_mask;
    uint32_t bit = (uint32_t)sw.tag;
    if (sw.isOn) mask |= bit;
    else mask &= ~bit;
    [self pushLiveEffects:mask];
}

- (void)onTouchToggled:(UISwitch *)sw {
    BBMachBoxProfile next = self.editedProfile;
    next.touch_controls = sw.isOn ? 1 : 0;
    self.editedProfile = next;
    self->_activeProfile.touch_controls = next.touch_controls;
    BBMachBoxSaveProfile(self.dataDir, &next);
    /* Keep the engine's overlay-ring draw path off so toggling TouchControls stays cheap. */
    setenv("ov_ring", "0", 1);
    if (self.sendActionFn) {
        self.sendActionFn(next.touch_controls ? BB_MACHBOX_ACTION_TOUCH_SHOW : BB_MACHBOX_ACTION_TOUCH_HIDE);
    }
}

- (void)onToggleEngineMenu {
    if (self.sendActionFn) {
        self.sendActionFn(BB_MACHBOX_ACTION_TOGGLE_ENGINE_MENU);
    }
    [self closePanel];
}

- (void)applyAndRestart {
    BBMachBoxProfile next = self.editedProfile;
    BBMachBoxSaveProfile(self.dataDir, &next);
    if (self.restartHandler) {
        self.restartHandler();
    }
}

- (void)onExitGame {
    if (self.exitHandler) {
        self.exitHandler();
    }
}

- (void)onBackToLibrary {
    if (!self.exitHandler) return;
    __weak typeof(self) weakSelf = self;
    UIAlertController *al = [UIAlertController alertControllerWithTitle:MCLoc(@"返回游戏库？", @"Return to Library?")
                                                                message:MCLoc(@"将安全停止当前 Bloodborne 引擎并退出本局（存档已由游戏写入）。下次打开 MachBox 会直接回到游戏库。",
                                                                              @"This safely stops the current Bloodborne engine and exits the session (saves were written by the game). Next MachBox launch opens the library.")
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [al addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [al addAction:[UIAlertAction actionWithTitle:MCLoc(@"安全返回游戏库", @"Safely Return to Library") style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
        BBMachBoxOverlayViewController *strongSelf = weakSelf;
        if (!strongSelf) return;
        BBMachBoxProfile saved = strongSelf.editedProfile;
        BBMachBoxSaveProfile(strongSelf.dataDir, &saved);
        if (strongSelf.exitHandler) strongSelf.exitHandler();
    }]];
    [self presentViewController:al animated:YES completion:nil];
}

- (void)onFPSBarToggled:(UISwitch *)sw {
    BBMachBoxProfile next = self.editedProfile;
    next.show_fps_bar = sw.isOn ? 1 : 0;
    self.editedProfile = next;
    self->_activeProfile.show_fps_bar = next.show_fps_bar;
    BBMachBoxSaveProfile(self.dataDir, &next);
    self.fpsBarView.hidden = (next.show_fps_bar == 0);
    [self syncPanelUI];
}

- (void)onOpenJitWizard {
    MCJitWizardViewController *wiz = [MCJitWizardViewController new];
    wiz.gameTitle = @"Bloodborne";
    wiz.standalonePanelMode = YES;
    wiz.accentColor = [UIColor colorWithRed:0.78 green:0.18 blue:0.16 alpha:1.0];
    wiz.modalPresentationStyle = UIModalPresentationOverFullScreen;
    __weak typeof(self) weakSelf = self;
    wiz.onJitReady = ^{ [weakSelf syncPanelUI]; };
    wiz.onCancel = ^{ [weakSelf syncPanelUI]; };
    self.overlayWindow.allowsKeyForTextInput = YES;
    [self presentViewController:wiz animated:YES completion:^{
        [weakSelf releaseOverlayTextKey];
    }];
}

- (void)onBackupSaves {
    NSError *err = nil;
    if (!BBMachBoxShareSaves(self, self.dataDir, self.backupSavesBtn, &err)) {
        UIAlertController *al = [UIAlertController alertControllerWithTitle:MCLoc(@"无法导出存档", @"Save Export Failed")
                                                                    message:err.localizedDescription ?: MCLoc(@"未找到可导出的血源存档。", @"No Bloodborne saves found.")
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [al addAction:[UIAlertAction actionWithTitle:MCLoc(@"好", @"OK") style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:al animated:YES completion:nil];
    }
}

- (void)presentNativeTextPromptWithActive:(BOOL)active
                                   prompt:(nullable NSString *)prompt
                              initialText:(nullable NSString *)initialText {
    if (!active) {
        if (self.activePromptAlert) {
            [self.activePromptAlert dismissViewControllerAnimated:YES completion:nil];
            self.activePromptAlert = nil;
        }
        [self releaseOverlayTextKey];
        return;
    }
    if (self.activePromptAlert) return;

    NSString *title = prompt.length ? prompt : MCLoc(@"输入角色名称 / 文本", @"Enter Name / Text");
    UIAlertController *al = [UIAlertController alertControllerWithTitle:title
                                                                message:nil
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [al addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = initialText ?: @"";
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
        tf.returnKeyType = UIReturnKeyDone;
    }];
    __weak typeof(self) weakSelf = self;
    [al addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel")
                                           style:UIAlertActionStyleCancel
                                         handler:^(__unused UIAlertAction *a) {
        weakSelf.activePromptAlert = nil;
        [weakSelf releaseOverlayTextKey];
        if (weakSelf.submitTextPromptFn) {
            weakSelf.submitTextPromptFn(0, "");
        }
    }]];
    [al addAction:[UIAlertAction actionWithTitle:MCLoc(@"确定", @"Confirm")
                                           style:UIAlertActionStyleDefault
                                         handler:^(__unused UIAlertAction *a) {
        weakSelf.activePromptAlert = nil;
        [weakSelf releaseOverlayTextKey];
        NSString *val = al.textFields.firstObject.text ?: @"";
        if (weakSelf.submitTextPromptFn) {
            weakSelf.submitTextPromptFn(1, val.UTF8String);
        }
    }]];
    self.activePromptAlert = al;
    self.overlayWindow.allowsKeyForTextInput = YES;
    UIViewController *presenter = self.presentedViewController ?: self;
    [presenter presentViewController:al animated:YES completion:nil];
}

static NSString *BBFallbackReasonDesc(uint32_t reason) {
    switch (reason) {
        case BB_MACHBOX_JIT_REASON_NO_PAIRING: return MCLoc(@"未导入配对或 Helper", @"No pairing/helper");
        case BB_MACHBOX_JIT_REASON_TIMEOUT: return MCLoc(@"WireGuard 握手超时降级", @"WG handshake timeout");
        case BB_MACHBOX_JIT_REASON_POOL_FAIL: return MCLoc(@"TXM 内存池分配失败", @"TXM pool failed");
        case BB_MACHBOX_JIT_REASON_MANUAL: return MCLoc(@"用户设为纯静态模式", @"Pure Static profile");
        case BB_MACHBOX_JIT_REASON_NO_UTUN: return MCLoc(@"未连接回环 VPN / 未完成 JIT 配对", @"Loopback VPN / JIT pairing unavailable");
        default: return MCLoc(@"纯静态", @"Static");
    }
}

- (void)onTelemetryTick {
    float curEDR = 1.0f, potEDR = 1.0f;
    BBMachBoxQueryScreenEDR(self.view.window.windowScene, &curEDR, &potEDR);
    if (self.setHdrFn && self.editedProfile.hdr_mode > BB_MACHBOX_HDR_OFF) {
        self.setHdrFn(self.editedProfile.hdr_mode, curEDR, potEDR);
    }

    bb_machbox_telemetry_v5_t t5;
    memset(&t5, 0, sizeof(t5));
    t5.struct_size = sizeof(t5);
    int rc5 = self.telemetryV5Fn ? self.telemetryV5Fn(&t5) : -1;

    struct bb_machbox_telemetry tel;
    memset(&tel, 0, sizeof(tel));
    tel.struct_size = sizeof(tel);
    int rc4 = (rc5 != 0 && self.telemetryFn) ? self.telemetryFn(&tel) : rc5;

    BOOL jitActive = (rc5 == 0) ? (t5.cpu_jit_active != 0) : (rc4 == 0 && tel.cpu_jit_active != 0);
    uint32_t jitBlocks = (rc5 == 0) ? t5.jit_blocks : tel.jit_blocks;
    uint32_t jitPoolUsedKb = (rc5 == 0) ? t5.jit_pool_used_kb : tel.jit_pool_used_kb;
    uint32_t jitPoolTotalKb = (rc5 == 0 && t5.jit_pool_total_kb) ? t5.jit_pool_total_kb : 16384u;
    uint32_t transCps = (rc5 == 0) ? t5.translator_calls_per_sec : tel.translator_calls_per_sec;
    uint32_t hdrActive = (rc5 == 0) ? t5.hdr_mode_active : tel.hdr_mode_active;
    uint32_t activeCh = (rc5 == 0) ? t5.audio_channels_active : tel.audio_channels_active;
    if (activeCh == 0) activeCh = 2u;
    uint32_t rw = ((rc5 == 0) ? t5.render_width : tel.render_width) ?: self.activeProfile.render_width;
    uint32_t rh = ((rc5 == 0) ? t5.render_height : tel.render_height) ?: self.activeProfile.render_height;
    uint32_t ow = ((rc5 == 0) ? t5.output_width : tel.output_width) ?: self.activeProfile.output_width;
    uint32_t oh = ((rc5 == 0) ? t5.output_height : tel.output_height) ?: self.activeProfile.output_height;
    uint32_t metalMb = (rc5 == 0) ? t5.metal_allocated_mb : tel.metal_allocated_mb;

    float simFps = (rc5 == 0) ? t5.sim_fps : tel.fps;
    float simP50 = (rc5 == 0) ? t5.sim_p50_ms : tel.frame_ms_p50;
    float simP95 = (rc5 == 0) ? t5.sim_p95_ms : tel.frame_ms_p95;
    float presFps = (rc5 == 0 && t5.present_fps > 0.01f) ? t5.present_fps : simFps;
    float presP50 = (rc5 == 0 && t5.present_p50_ms > 0.01f) ? t5.present_p50_ms : simP50;
    BOOL fiActive = (rc5 == 0) ? (t5.fi_active != 0) : (self.editedProfile.metalfx_fi != 0);

    NSString *jitShort = jitActive
        ? ((jitBlocks >= 1000u)
           ? [NSString stringWithFormat:@"🟢 JIT (%.1fk)", (double)jitBlocks / 1000.0]
           : [NSString stringWithFormat:@"🟢 JIT (%u)", jitBlocks])
        : @"⚪ STATIC";
    NSString *hdrTag = (hdrActive > 0u) ? @" · HDR" : @"";

    NSString *capsuleText;
    if (simFps > 0.01f) {
        if (fiActive && t5.fi_encoded_frames > 0ULL && presFps > simFps + 3.0f) {
            capsuleText = [NSString stringWithFormat:@"%.0f→%.0f FPS FI · %@%@",
                           simFps, presFps, jitShort, hdrTag];
        } else {
            capsuleText = [NSString stringWithFormat:@"%.1f FPS · %.0f ms · %@%@",
                           simFps, simP50, jitShort, hdrTag];
        }
    } else {
        capsuleText = [NSString stringWithFormat:@"%ux%u · %@%@",
                       ow, oh, jitShort, hdrTag];
    }
    // One label.text assignment per actual change. Unconditional 1 Hz updates forced
    // backboardd to composite the 64-bit glass capsule even when the digits were identical.
    if (![self.capsuleLabel.text isEqualToString:capsuleText]) {
        self.capsuleLabel.text = capsuleText;
    }

    NSProcessInfoThermalState ts = NSProcessInfo.processInfo.thermalState;
    const char *tsStr = "Nominal";
    UIColor *dotColor = [UIColor colorWithRed:0.20 green:0.86 blue:0.48 alpha:1.0];
    if (ts == NSProcessInfoThermalStateFair) {
        tsStr = "Fair";
        dotColor = [UIColor colorWithRed:0.96 green:0.78 blue:0.22 alpha:1.0];
    } else if (ts == NSProcessInfoThermalStateSerious) {
        tsStr = "Serious";
        dotColor = [UIColor colorWithRed:0.98 green:0.48 blue:0.18 alpha:1.0];
    } else if (ts == NSProcessInfoThermalStateCritical) {
        tsStr = "Critical";
        dotColor = [UIColor colorWithRed:0.95 green:0.22 blue:0.24 alpha:1.0];
    }
    if (![self.thermalDot.backgroundColor isEqual:dotColor]) {
        self.thermalDot.backgroundColor = dotColor;
    }

    NSString *nextPresetDesc = BBMachBoxCpuModeShortTitle(self.editedProfile.cpu_mode);
    NSString *cpuLine = jitActive
        ? [NSString stringWithFormat:MCLoc(@"本局实际生效: 🟢 HYBRID JIT (%u 块 · %u/%u KiB) | 回退 %u/s\n下次启动预设: %@",
                                           @"Active Session: 🟢 HYBRID JIT (%u blks · %u/%u KiB) | Trans %u/s\nNext Boot Preset: %@"),
           jitBlocks, jitPoolUsedKb, jitPoolTotalKb, transCps, nextPresetDesc]
        : [NSString stringWithFormat:MCLoc(@"本局实际生效: ⚪ PURE STATIC (%@) | 回退 %u/s\n下次启动预设: %@",
                                           @"Active Session: ⚪ PURE STATIC (%@) | Trans %u/s\nNext Boot Preset: %@"),
           BBFallbackReasonDesc(rc5 == 0 ? t5.jit_fallback_reason : (self.activeProfile.cpu_mode == BBProfileCpuModePureStatic ? BB_MACHBOX_JIT_REASON_MANUAL : BB_MACHBOX_JIT_REASON_TIMEOUT)),
           transCps, nextPresetDesc];

    NSString *fiLine = fiActive
        ? [NSString stringWithFormat:@"MetalFX FI: ON | Present %.1f FPS (p50 %.1fms) | enc=%llu byp=%llu",
           presFps, presP50, (unsigned long long)t5.fi_encoded_frames, (unsigned long long)t5.fi_bypassed_frames]
        : [NSString stringWithFormat:@"MetalFX FI: OFF | Sim %.1f FPS (p50 %.1fms / p95 %.1fms)",
           simFps, simP50, simP95];

    const char *hdrName = BBHdrModeLabel(hdrActive);
    float dieTemp = (rc5 == 0) ? t5.die_temp_c : tel.die_temp_c;
    NSString *statsText = [NSString stringWithFormat:
        @"Render %ux%u → MetalFX %ux%u | Metal %u MiB | %s %.0f°C\n"
        @"%@\n"
        @"HDR %s (%.2f/%.2fx) | Audio %s (%uch)\n%@",
        rw, rh, ow, oh, metalMb, tsStr, dieTemp,
        fiLine,
        hdrName, curEDR, potEDR,
        (activeCh >= 6u) ? "7.1 Spatial" : "2.0 Stereo", (unsigned)activeCh,
        cpuLine];
    if (![self.statsHeaderLabel.text isEqualToString:statsText]) {
        self.statsHeaderLabel.text = statsText;
    }
    if (![self.cpuStatusLabel.text isEqualToString:cpuLine]) {
        self.cpuStatusLabel.text = cpuLine;
    }
    NSString *tempText = (dieTemp > 0.1f)
        ? [NSString stringWithFormat:@"%.0f°C", dieTemp]
        : [NSString stringWithUTF8String:tsStr];
    NSString *barText = [NSString stringWithFormat:@"%.1f FPS · %@ · %@ · %@",
                         (presFps > 0.01f ? presFps : simFps),
                         jitActive ? [NSString stringWithFormat:@"JIT %u", jitBlocks] : @"STATIC",
                         tempText,
                         (hdrActive > 0u ? @"HDR" : @"SDR")];
    if (![self.fpsBarLabel.text isEqualToString:barText]) {
        self.fpsBarLabel.text = barText;
    }

    BOOL showFallback = ((rc5 == 0 || rc4 == 0) && !jitActive && self.activeProfile.cpu_mode != BBProfileCpuModePureStatic);
    self.cpuFallbackLabel.hidden = !showFallback;
    if (showFallback && rc5 == 0) {
        self.cpuFallbackLabel.text = [NSString stringWithFormat:
            MCLoc(@"⚠️ 本局降级原因: %@（已在静态模式运行）", @"⚠️ Static Fallback Reason: %@"),
            BBFallbackReasonDesc(t5.jit_fallback_reason)];
    }

    /* Automated HUD & fallback verification under BB_HUD_SMOKE=1 */
    const char *smoke = getenv("BB_HUD_SMOKE");
    if (smoke && smoke[0] == '1' && !self.smokeTriggered) {
        self.smokeTicks++;
        if (((rc5 == 0 || rc4 == 0) && simFps > 1.0f && self.smokeTicks >= 6) || self.smokeTicks >= 20) {
            self.smokeTriggered = YES;
            fprintf(stderr, "[BB_HUD_SMOKE] capsule fps=%.1f pres=%.1f p50=%.2f metal=%uMiB res=%ux%u->%ux%u cpu=%s fallbackNotice=%d hdr=%s edr=%.2f audioCh=%u\n",
                    simFps, presFps, simP50, metalMb,
                    rw, rh, ow, oh, jitActive ? "JIT" : "STATIC", showFallback ? 1 : 0, hdrName, curEDR, (unsigned)activeCh);
            fflush(stderr);
            [self runSmokeSequence];
        }
    }
}

- (void)runSmokeSequence {
    __weak typeof(self) weakSelf = self;
    [self collapseCapsule];
    BOOL hiddenOk = self.capsuleView.hidden && !self.edgeStripView.hidden;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf restoreCapsule];
        BOOL restoredOk = !weakSelf.capsuleView.hidden && weakSelf.edgeStripView.hidden;
        fprintf(stderr, "[BB_HUD_SMOKE] collapse_restore hiddenOk=%d restoredOk=%d\n", hiddenOk ? 1 : 0, restoredOk ? 1 : 0);
        fflush(stderr);
        [weakSelf openPanel];
        uint32_t origMask = weakSelf.editedProfile.effects_mask;
        uint32_t origHdr = weakSelf.editedProfile.hdr_mode;
        uint32_t origAudio = weakSelf.editedProfile.audio_mode;
        int32_t origSwap = weakSelf.editedProfile.swap_ox;
        uint32_t offMask = origMask & ~(BB_MACHBOX_FX_CA | BB_MACHBOX_FX_MOTION_BLUR);
        [weakSelf pushLiveEffects:offMask];
        [weakSelf applyHdrMode:BB_MACHBOX_HDR_PUMBO];
        [weakSelf applyAudioMode:BB_MACHBOX_AUDIO_STEREO];
        [weakSelf applySwapOx:1];
        [[BBHapticsManager shared] applyMotorLarge:180 small:220];
        [weakSelf syncPanelUI];
        fprintf(stderr, "[BB_HUD_SMOKE] live_stage2c_on mask=0x%x hdr=2 audio=0 swap_ox=1 haptics=180/220\n", offMask);
        fflush(stderr);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [[BBHapticsManager shared] applyMotorLarge:0 small:0];
            [weakSelf pushLiveEffects:origMask];
            [weakSelf applyHdrMode:origHdr];
            [weakSelf applyAudioMode:origAudio];
            [weakSelf applySwapOx:origSwap];
            [weakSelf syncPanelUI];
            fprintf(stderr, "[BB_HUD_SMOKE] live_stage2c_restored mask=0x%x hdr=%u audio=%u swap_ox=%d\n",
                    origMask, origHdr, origAudio, origSwap);
            fflush(stderr);
            int mrc = weakSelf.sendActionFn ? weakSelf.sendActionFn(BB_MACHBOX_ACTION_TOGGLE_ENGINE_MENU) : -1;
            fprintf(stderr, "[BB_HUD_SMOKE] f1_menu_toggled rc=%d\n", mrc);
            fflush(stderr);
            [weakSelf closePanel];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                fprintf(stderr, "[BB_HUD_SMOKE] triggering_clean_exit\n");
                fflush(stderr);
                if (weakSelf.exitHandler) weakSelf.exitHandler();
            });
        });
    });
}

@end

/* ============================================================================
 * Singleton Controller
 * ============================================================================ */

@interface BBMachBoxHUDController ()
@property (nonatomic, strong, nullable) BBMachBoxOverlayWindow *window;
@property (nonatomic, strong, nullable) BBMachBoxOverlayViewController *vc;
@end

@implementation BBMachBoxHUDController

+ (instancetype)shared {
    static BBMachBoxHUDController *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [BBMachBoxHUDController new]; });
    return inst;
}

- (void)attachToWindowScene:(UIWindowScene *)scene
                    dataDir:(NSString *)dataDir
        highMemoryAvailable:(BOOL)highMem
              activeProfile:(const BBMachBoxProfile *)profile
                telemetryFn:(nullable bb_machbox_get_telemetry_fn)telemetryFn
               setEffectsFn:(nullable bb_machbox_set_live_effects_fn)setEffectsFn
               sendActionFn:(nullable bb_machbox_send_action_fn)sendActionFn
                   setHdrFn:(nullable bb_machbox_set_hdr_config_fn)setHdrFn
             setAudioModeFn:(nullable bb_machbox_set_audio_mode_fn)setAudioModeFn
                setSwapOxFn:(nullable bb_machbox_set_swap_ox_fn)setSwapOxFn
      audioRouteMaxChannels:(uint32_t)routeMaxCh
    audioModeChangedHandler:(nullable void (^)(uint32_t audioMode))audioHandler
      hapticsToggledHandler:(nullable void (^)(BOOL enabled))hapticsHandler
             restartHandler:(dispatch_block_t)restartHandler
                exitHandler:(dispatch_block_t)exitHandler {
    if (!scene || self.window) return;
    BBMachBoxOverlayWindow *win = [[BBMachBoxOverlayWindow alloc] initWithWindowScene:scene];
    win.backgroundColor = UIColor.clearColor;
    win.windowLevel = UIWindowLevelStatusBar + 10.0;
    win.desiredVisible = YES;

    BBMachBoxOverlayViewController *vc = [BBMachBoxOverlayViewController new];
    vc.overlayWindow = win;
    vc.dataDir = dataDir;
    vc.highMemory = highMem;
    vc.activeProfile = *profile;
    vc.editedProfile = *profile;
    vc.telemetryFn = telemetryFn;
    vc.setEffectsFn = setEffectsFn;
    vc.sendActionFn = sendActionFn;
    vc.setHdrFn = setHdrFn;
    vc.setAudioModeFn = setAudioModeFn;
    vc.setSwapOxFn = setSwapOxFn;
    vc.audioRouteMaxCh = routeMaxCh ?: 2u;
    vc.audioModeChangedHandler = audioHandler;
    vc.hapticsToggledHandler = hapticsHandler;
    vc.restartHandler = restartHandler;
    vc.exitHandler = exitHandler;

    win.rootViewController = vc;
    win.hidden = NO;
    self.vc = vc;
    self.window = win;
}

- (void)updateAudioRouteMaxChannels:(uint32_t)routeMaxCh {
    if (self.vc) {
        self.vc.audioRouteMaxCh = routeMaxCh ?: 2u;
    }
}

- (void)configureV5WithTelemetryV5Fn:(nullable bb_machbox_get_telemetry_v5_fn)telemetryV5Fn
                      setMetalFxFiFn:(nullable bb_machbox_set_metalfx_fi_fn)setMetalFxFiFn
                       setEffectsV5Fn:(nullable bb_machbox_set_live_effects_v5_fn)setEffectsV5Fn
                   submitTextPromptFn:(nullable bb_machbox_submit_text_prompt_fn)submitTextPromptFn {
    if (self.vc) {
        self.vc.telemetryV5Fn = telemetryV5Fn;
        self.vc.setMetalFxFiFn = setMetalFxFiFn;
        self.vc.setEffectsV5Fn = setEffectsV5Fn;
        self.vc.submitTextPromptFn = submitTextPromptFn;
    }
}

- (void)presentNativeTextPromptWithActive:(BOOL)active
                                   prompt:(nullable NSString *)prompt
                              initialText:(nullable NSString *)initialText {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.vc presentNativeTextPromptWithActive:active prompt:prompt initialText:initialText];
    });
}

- (void)detach {
    [self.vc.pollTimer invalidate];
    [self.vc.hotkeyTimer invalidate];
    self.window.desiredVisible = NO;
    self.window.hidden = YES;
    self.window.rootViewController = nil;
    self.vc = nil;
    self.window = nil;
}

@end

/* ============================================================================
 * Pre-Launch Bloodborne Retina & JIT Control Center Sheet
 * ============================================================================ */

@interface BBMachBoxPreLaunchProfileViewController : UIViewController
@property (nonatomic, copy) NSString *dataDir;
@property (nonatomic, assign) BOOL highMem;
@property (nonatomic, assign) BBMachBoxProfile prof;
@property (nonatomic, copy, nullable) dispatch_block_t onSaved;
@property (nonatomic, strong) UILabel *summaryLbl;
@property (nonatomic, strong) UILabel *wgLbl;
@property (nonatomic, strong) UISegmentedControl *cpuSeg;
@property (nonatomic, strong) UISegmentedControl *presetSeg;
@property (nonatomic, strong) UISegmentedControl *aspectSeg;
@property (nonatomic, strong) UISwitch *fiSwitch;
@property (nonatomic, strong) UISegmentedControl *fpsSeg;
@property (nonatomic, strong) UISegmentedControl *lodSeg;
@property (nonatomic, strong) UISegmentedControl *hdrSeg;
@property (nonatomic, strong) UISegmentedControl *audioSeg;
@property (nonatomic, strong) UISegmentedControl *hapSeg;
@property (nonatomic, strong) UILabel *hapHwLbl;
@property (nonatomic, strong) NSMutableArray<UISwitch *> *fxSwitches;
@property (nonatomic, strong) UISwitch *touchSwitch;
@property (nonatomic, strong) UISwitch *swapOxSwitch;
@property (nonatomic, strong) UILabel *ns2Lbl;
@end

@implementation BBMachBoxPreLaunchProfileViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.12 alpha:1.0];
    self.title = MCLoc(@"《血源诅咒》启动前控制中心", @"Bloodborne Pre-Launch Control Center");
    self.fxSwitches = [NSMutableArray array];

    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:MCLoc(@"关闭", @"Close")
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(onClose)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:MCLoc(@"保存预设", @"Save")
                style:UIBarButtonItemStyleDone
               target:self
               action:@selector(onSave)];

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor],
    ]];

    UIStackView *st = [[UIStackView alloc] init];
    st.axis = UILayoutConstraintAxisVertical;
    st.spacing = 12.0;
    st.layoutMargins = UIEdgeInsetsMake(16, 18, 28, 18);
    st.layoutMarginsRelativeArrangement = YES;
    st.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:st];
    [NSLayoutConstraint activateConstraints:@[
        [st.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [st.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [st.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [st.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [st.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
    ]];

    UILabel *sum = [UILabel new];
    sum.font = [UIFont monospacedDigitSystemFontOfSize:12.5 weight:UIFontWeightSemibold];
    sum.textColor = [UIColor colorWithRed:0.46 green:0.94 blue:0.88 alpha:1.0];
    sum.numberOfLines = 0;
    [st addArrangedSubview:sum];
    self.summaryLbl = sum;

    UILabel *wg = [UILabel new];
    wg.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    wg.numberOfLines = 0;
    [st addArrangedSubview:wg];
    self.wgLbl = wg;

    [st addArrangedSubview:[self hdrLabel:MCLoc(@"1. CPU 执行模式（冷启动前决定）", @"1. CPU Execution Mode (Cold Boot)")]];
    UISegmentedControl *cpuSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"⚡ 自动混合 JIT", @"⚡ Auto JIT"),
        MCLoc(@"🔥 强制混合 JIT", @"🔥 Force JIT"),
        MCLoc(@"🛡 纯静态免 VPN", @"🛡 Pure Static"),
    ]];
    [cpuSeg addTarget:self action:@selector(onValChanged) forControlEvents:UIControlEventValueChanged];
    [st addArrangedSubview:cpuSeg];
    self.cpuSeg = cpuSeg;

    [st addArrangedSubview:[self hdrLabel:MCLoc(@"2. 分辨率档位 · MetalFX 超分与 60 帧生成", @"2. Resolution · MetalFX Upscale & 60 FPS FI")]];
    UISegmentedControl *pSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"省电 1080p", @"Eco 1080p"),
        MCLoc(@"均衡 1080p", @"Bal 1080p"),
        MCLoc(@"视网膜 1260p", @"Ret 1260p"),
        MCLoc(@"兼容 540p", @"Compat 540p"),
    ]];
    if (!self.highMem) {
        [pSeg setEnabled:NO forSegmentAtIndex:0];
        [pSeg setEnabled:NO forSegmentAtIndex:1];
        [pSeg setEnabled:NO forSegmentAtIndex:2];
    }
    [pSeg addTarget:self action:@selector(onValChanged) forControlEvents:UIControlEventValueChanged];
    [st addArrangedSubview:pSeg];
    self.presetSeg = pSeg;

    UISegmentedControl *aSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"16:9 标准", @"16:9 Standard"),
        MCLoc(@"全屏超宽", @"Full Ultrawide"),
    ]];
    [aSeg addTarget:self action:@selector(onValChanged) forControlEvents:UIControlEventValueChanged];
    [st addArrangedSubview:aSeg];
    self.aspectSeg = aSeg;

    UISwitch *fiSw = nil;
    [st addArrangedSubview:[self switchRow:MCLoc(@"MetalFX 60 帧生成 (30→60 插帧)", @"MetalFX Frame Interp (30→60)") outSwitch:&fiSw]];
    self.fiSwitch = fiSw;

    UISegmentedControl *fpsSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"锁 30 FPS", @"30 FPS"),
        MCLoc(@"解锁 60 FPS", @"60 FPS"),
        MCLoc(@"不限帧率", @"Unlimited"),
    ]];
    [fpsSeg addTarget:self action:@selector(onValChanged) forControlEvents:UIControlEventValueChanged];
    [st addArrangedSubview:fpsSeg];
    self.fpsSeg = fpsSeg;

    UISegmentedControl *lodSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"LOD 极高 (-2)", @"LOD Ultra (-2)"),
        MCLoc(@"LOD 默认 (0)", @"LOD Default (0)"),
        MCLoc(@"LOD 中 (+1)", @"LOD Med (+1)"),
        MCLoc(@"LOD 低 (+2)", @"LOD Low (+2)"),
    ]];
    [lodSeg addTarget:self action:@selector(onValChanged) forControlEvents:UIControlEventValueChanged];
    [st addArrangedSubview:lodSeg];
    self.lodSeg = lodSeg;

    [st addArrangedSubview:[self hdrLabel:MCLoc(@"3. 自动 HDR · 空间音频 · 四档触感", @"3. Auto HDR · Spatial Audio · Haptics")]];
    UISegmentedControl *hSeg = [[UISegmentedControl alloc] initWithItems:@[@"SDR", @"NHDR", @"Pumbo", @"BT.2446A"]];
    [hSeg addTarget:self action:@selector(onValChanged) forControlEvents:UIControlEventValueChanged];
    [st addArrangedSubview:hSeg];
    self.hdrSeg = hSeg;
    UILabel *hdrWarn = [[UILabel alloc] init];
    hdrWarn.text = MCLoc(@"RGBA16Float 为 64-bit 输出（约 2× 带宽），高发热；建议 SDR。",
                         @"RGBA16Float is 64-bit output (~2x bandwidth), runs hot; SDR recommended.");
    hdrWarn.font = [UIFont systemFontOfSize:10.5];
    hdrWarn.textColor = [UIColor colorWithRed:1.0 green:0.72 blue:0.30 alpha:1.0];
    hdrWarn.numberOfLines = 0;
    [st addArrangedSubview:hdrWarn];

    UISegmentedControl *auSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"立体声 2.0", @"Stereo 2.0"),
        MCLoc(@"空间音频 7.1", @"7.1 Spatial"),
    ]];
    [auSeg addTarget:self action:@selector(onValChanged) forControlEvents:UIControlEventValueChanged];
    [st addArrangedSubview:auSeg];
    self.audioSeg = auSeg;

    UISegmentedControl *hapSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"触感自动", @"Auto"),
        MCLoc(@"仅原生", @"Native"),
        MCLoc(@"音频震动", @"Audio"),
        MCLoc(@"关闭", @"Off"),
    ]];
    [hapSeg addTarget:self action:@selector(onValChanged) forControlEvents:UIControlEventValueChanged];
    [st addArrangedSubview:hapSeg];
    self.hapSeg = hapSeg;

    UILabel *hapHwLbl = [UILabel new];
    hapHwLbl.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightSemibold];
    hapHwLbl.textColor = [UIColor colorWithRed:0.46 green:0.94 blue:0.88 alpha:1.0];
    hapHwLbl.numberOfLines = 0;
    [st addArrangedSubview:hapHwLbl];
    self.hapHwLbl = hapHwLbl;

    UIStackView *hapTestRow = [UIStackView new];
    hapTestRow.axis = UILayoutConstraintAxisHorizontal;
    hapTestRow.distribution = UIStackViewDistributionFillEqually;
    hapTestRow.spacing = 6.0;
    const struct { const char *zh; const char *en; SEL sel; } preTestSpecs[3] = {
        {"测试左马达", "Test Left", @selector(onTestHapticsLeft)},
        {"测试右马达", "Test Right", @selector(onTestHapticsRight)},
        {"测试处决双震", "Test Dual", @selector(onTestHapticsDual)},
    };
    for (int i = 0; i < 3; i++) {
        UIButton *tb = [UIButton buttonWithType:UIButtonTypeSystem];
        UIButtonConfiguration *tCfg = [UIButtonConfiguration plainButtonConfiguration];
        tCfg.title = MCLoc(@(preTestSpecs[i].zh), @(preTestSpecs[i].en));
        tCfg.baseForegroundColor = UIColor.whiteColor;
        tCfg.contentInsets = NSDirectionalEdgeInsetsMake(7, 6, 7, 6);
        tCfg.background.backgroundColor = [UIColor colorWithRed:0.14 green:0.42 blue:0.78 alpha:0.45];
        tCfg.background.cornerRadius = 8.0;
        tb.configuration = tCfg;
        [tb addTarget:self action:preTestSpecs[i].sel forControlEvents:UIControlEventTouchUpInside];
        [hapTestRow addArrangedSubview:tb];
    }
    [st addArrangedSubview:hapTestRow];

    [st addArrangedSubview:[self hdrLabel:MCLoc(@"4. 画面特效与补丁 / 手柄触控", @"4. Effects, Patches & Controller")]];
    NSArray<NSDictionary *> *fxList = @[
        @{@"bit": @(BB_MACHBOX_FX_CA), @"t": MCLoc(@"色差 (Chromatic Aberration)", @"Chromatic Aberration")},
        @{@"bit": @(BB_MACHBOX_FX_MOTION_BLUR), @"t": MCLoc(@"动态模糊 (Motion Blur)", @"Motion Blur")},
        @{@"bit": @(BB_MACHBOX_FX_DOF), @"t": MCLoc(@"景深 (Depth of Field)", @"Depth of Field")},
        @{@"bit": @(BB_MACHBOX_FX_SSAO), @"t": MCLoc(@"环境光遮蔽 (SSAO)", @"SSAO")},
        @{@"bit": @(BB_MACHBOX_FX_GAME_AA), @"t": MCLoc(@"游戏内抗锯齿 (Game AA)", @"Game Anti-Aliasing")},
        @{@"bit": @(BB_MACHBOX_FX_DYNAMIC_SHADOWS), @"t": MCLoc(@"动态阴影", @"Dynamic Shadows")},
        @{@"bit": @(BB_MACHBOX_FX_BLOOM), @"t": MCLoc(@"泛光辉光 (Bloom)", @"Bloom")},
        @{@"bit": @(BB_MACHBOX_FX_SSR), @"t": MCLoc(@"屏幕空间反射 (SSR)", @"SSR")},
        @{@"bit": @(BB_MACHBOX_FX_SHARPEN), @"t": MCLoc(@"MetalFX 锐化", @"MetalFX Sharpen")},
        @{@"bit": @(BB_MACHBOX_FX_FILM_GRAIN), @"t": MCLoc(@"胶片颗粒 (Film Grain)", @"Film Grain")},
        @{@"bit": @(BB_MACHBOX_FX_SKIP_INTRO), @"t": MCLoc(@"跳过开场徽标动画", @"Skip Startup Intros")},
    ];
    for (NSDictionary *fx in fxList) {
        UISwitch *sw = nil;
        [st addArrangedSubview:[self switchRow:fx[@"t"] outSwitch:&sw]];
        sw.tag = [fx[@"bit"] integerValue];
        [self.fxSwitches addObject:sw];
    }

    UISwitch *tSw = nil, *oxSw = nil;
    [st addArrangedSubview:[self switchRow:MCLoc(@"虚拟触控按键", @"On-Screen Touch Pad") outSwitch:&tSw]];
    self.touchSwitch = tSw;
    [st addArrangedSubview:[self switchRow:MCLoc(@"O / X 确认键互换", @"Swap O / X Buttons") outSwitch:&oxSw]];
    self.swapOxSwitch = oxSw;

    UIStackView *ns2Row = [UIStackView new];
    ns2Row.axis = UILayoutConstraintAxisHorizontal;
    ns2Row.alignment = UIStackViewAlignmentCenter;
    UILabel *nLbl = [UILabel new];
    nLbl.font = [UIFont systemFontOfSize:12.5];
    nLbl.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    UIButton *nBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [nBtn setTitle:MCLoc(@"连接 Switch 2 手柄", @"Scan NS2BLE") forState:UIControlStateNormal];
    [nBtn addTarget:self action:@selector(onScanNs2) forControlEvents:UIControlEventTouchUpInside];
    [ns2Row addArrangedSubview:nLbl];
    [ns2Row addArrangedSubview:nBtn];
    [st addArrangedSubview:ns2Row];
    self.ns2Lbl = nLbl;

    [self syncFromProfile];
}

- (UILabel *)hdrLabel:(NSString *)text {
    UILabel *l = [UILabel new];
    l.text = text;
    l.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightBold];
    l.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    return l;
}

- (UIView *)switchRow:(NSString *)title outSwitch:(UISwitch **)outSw {
    UIStackView *r = [UIStackView new];
    r.axis = UILayoutConstraintAxisHorizontal;
    r.alignment = UIStackViewAlignmentCenter;
    UILabel *l = [UILabel new];
    l.text = title;
    l.font = [UIFont systemFontOfSize:13.5];
    l.textColor = UIColor.whiteColor;
    UISwitch *sw = [UISwitch new];
    [sw addTarget:self action:@selector(onValChanged) forControlEvents:UIControlEventValueChanged];
    [r addArrangedSubview:l];
    [r addArrangedSubview:sw];
    if (outSw) *outSw = sw;
    return r;
}

- (void)syncFromProfile {
    if (self.prof.cpu_mode == BBProfileCpuModeForceJIT) self.cpuSeg.selectedSegmentIndex = 1;
    else if (self.prof.cpu_mode == BBProfileCpuModePureStatic) self.cpuSeg.selectedSegmentIndex = 2;
    else self.cpuSeg.selectedSegmentIndex = 0;

    self.presetSeg.selectedSegmentIndex = (NSInteger)self.prof.preset;
    self.aspectSeg.selectedSegmentIndex = (self.prof.aspect_mode == BB_MACHBOX_ASPECT_AUTO) ? 1 : 0;
    self.fiSwitch.on = (self.prof.metalfx_fi != 0);
    self.fpsSeg.selectedSegmentIndex = (self.prof.fps_limit >= 1000) ? 2 : ((self.prof.fps_limit >= 50) ? 1 : 0);
    static const int kLodVals[] = {-2, 0, 1, 2};
    NSInteger lodIdx = 1;
    for (NSInteger i = 0; i < 4; i++) if (kLodVals[i] == self.prof.model_lod) lodIdx = i;
    self.lodSeg.selectedSegmentIndex = lodIdx;
    self.hdrSeg.selectedSegmentIndex = (NSInteger)MIN(3u, self.prof.hdr_mode);
    self.audioSeg.selectedSegmentIndex = (self.prof.audio_mode == BB_MACHBOX_AUDIO_STEREO) ? 0 : 1;
    self.hapSeg.selectedSegmentIndex = (NSInteger)MIN(3u, self.prof.haptics_mode);
    for (UISwitch *sw in self.fxSwitches) {
        sw.on = ((self.prof.effects_mask & (uint32_t)sw.tag) != 0);
    }
    self.touchSwitch.on = (self.prof.touch_controls != 0);
    self.swapOxSwitch.on = (self.prof.swap_ox != 0);
    [self refreshSummary];
}

- (void)refreshSummary {
    uint32_t rw = 0, rh = 0, ow = 0, oh = 0;
    BBMachBoxComputeDimensions(self.prof.preset, self.prof.aspect_mode, &rw, &rh, &ow, &oh);
    self.summaryLbl.text = [NSString stringWithFormat:@"%ux%u → MetalFX %ux%u (%@) · %@ · FI %@",
                            rw, rh, ow, oh,
                            (self.prof.aspect_mode == BB_MACHBOX_ASPECT_AUTO ? @"Ultrawide" : @"16:9"),
                            BBMachBoxCpuModeShortTitle(self.prof.cpu_mode),
                            (self.prof.metalfx_fi ? @"30→60" : @"Off")];
    NSString *utun = nil;
    BOOL hasUtun = MCBuiltinJITHasActiveLoopbackUtun(&utun);
    if (hasUtun) {
        self.wgLbl.text = [NSString stringWithFormat:MCLoc(@"🟢 单机回环隧道已连通 (%@ · 10.7.0.2)，支持立即激活 Hybrid JIT",
                                                           @"🟢 WireGuard Loopback Ready (%@ · 10.7.0.2) for Hybrid JIT"), utun];
        self.wgLbl.textColor = [UIColor colorWithRed:0.35 green:0.92 blue:0.55 alpha:1.0];
    } else {
        self.wgLbl.text = MCLoc(@"⚪ 未检测到 10.7.0.2 隧道（自动模式将静默降级为纯静态直跑；若要 Hybrid JIT 请先连 WireGuard）",
                                @"⚪ 10.7.0.2 Tunnel Inactive (Auto falls back to Pure Static; enable WireGuard for Hybrid JIT)");
        self.wgLbl.textColor = [UIColor colorWithRed:0.98 green:0.78 blue:0.32 alpha:1.0];
    }
    self.ns2Lbl.text = [NSString stringWithFormat:@"Switch 2 NS2BLE: %@", [[MCGamepadBus shared] ns2StatusSummary]];
    if (self.hapHwLbl) {
        self.hapHwLbl.text = [NSString stringWithFormat:@"%@: %@",
                              MCLoc(@"震动通道", @"Actuator"),
                              [[MCControllerHaptics shared] activeHardwareSummary]];
    }
}

- (void)onValChanged {
    BBMachBoxProfile p = self.prof;
    if (self.cpuSeg.selectedSegmentIndex == 1) p.cpu_mode = BBProfileCpuModeForceJIT;
    else if (self.cpuSeg.selectedSegmentIndex == 2) p.cpu_mode = BBProfileCpuModePureStatic;
    else p.cpu_mode = BBProfileCpuModeAutoJIT;
    p.preset = (BBProfilePreset)MAX(0, MIN(3, self.presetSeg.selectedSegmentIndex));
    p.aspect_mode = (self.aspectSeg.selectedSegmentIndex == 1) ? BB_MACHBOX_ASPECT_AUTO : BB_MACHBOX_ASPECT_16_9;
    p.metalfx_fi = self.fiSwitch.isOn ? 1 : 0;
    p.fps_limit = (self.fpsSeg.selectedSegmentIndex == 2) ? 1000 : ((self.fpsSeg.selectedSegmentIndex == 1) ? 60 : 30);
    static const int kLodVals[] = {-2, 0, 1, 2};
    p.model_lod = kLodVals[MAX(0, MIN(3, self.lodSeg.selectedSegmentIndex))];
    p.hdr_mode = (uint32_t)MAX(0, MIN(3, self.hdrSeg.selectedSegmentIndex));
    p.audio_mode = (self.audioSeg.selectedSegmentIndex == 0) ? BB_MACHBOX_AUDIO_STEREO : BB_MACHBOX_AUDIO_SPATIAL_7_1;
    p.haptics_mode = (uint32_t)MAX(0, MIN(3, self.hapSeg.selectedSegmentIndex));
    p.haptics_enabled = (p.haptics_mode != BBHapticsModeOff) ? 1 : 0;
    uint32_t mask = 0;
    for (UISwitch *sw in self.fxSwitches) {
        if (sw.isOn) mask |= (uint32_t)sw.tag;
    }
    p.effects_mask = mask & 0x7FFU;
    p.touch_controls = self.touchSwitch.isOn ? 1 : 0;
    p.swap_ox = self.swapOxSwitch.isOn ? 1 : 0;
    BBMachBoxComputeDimensions(p.preset, p.aspect_mode, &p.render_width, &p.render_height, &p.output_width, &p.output_height);
    self.prof = p;
    [self refreshSummary];
}

- (void)onTestHaptics {
    [[MCControllerHaptics shared] playStereoTestSequence];
}

- (void)onTestHapticsLeft {
    [[MCControllerHaptics shared] playLeftMotorTestPulse];
}

- (void)onTestHapticsRight {
    [[MCControllerHaptics shared] playRightMotorTestPulse];
}

- (void)onTestHapticsDual {
    [[MCControllerHaptics shared] playDualVisceralTestPulse];
}

- (void)onScanNs2 {
    [[MCGamepadBus shared] ns2ScanNow];
    [self refreshSummary];
}

- (void)onClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)onSave {
    [self onValChanged];
    BBMachBoxSaveProfile(self.dataDir, &_prof);
    dispatch_block_t cb = self.onSaved;
    [self dismissViewControllerAnimated:YES completion:^{
        if (cb) cb();
    }];
}

@end

void BBMachBoxPresentProfileSheet(UIViewController *presenter,
                                  NSString *dataDir,
                                  BOOL highMemoryAvailable,
                                  dispatch_block_t _Nullable onSaved) {
    if (!presenter || !dataDir.length) return;
    BBMachBoxPreLaunchProfileViewController *vc = [BBMachBoxPreLaunchProfileViewController new];
    vc.dataDir = dataDir;
    vc.highMem = highMemoryAvailable;
    BBMachBoxProfile prof;
    BBMachBoxLoadProfile(dataDir, highMemoryAvailable, &prof);
    vc.prof = prof;
    vc.onSaved = onSaved;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [presenter presentViewController:nav animated:YES completion:nil];
}
