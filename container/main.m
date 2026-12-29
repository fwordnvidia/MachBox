// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <GameController/GameController.h>
#import <AVFoundation/AVFoundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <arpa/inet.h>
#import <errno.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <netinet/in.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#include <dirent.h>
#include <limits.h>
#include <sys/resource.h>
#include <sys/stat.h>
#import <stdlib.h>
#import <stdio.h>
#import <string.h>
#import <time.h>
#import <unistd.h>
#import <zlib.h>

#include "selfsign.h"
#include "machbox_core.h"
#include "boot_dispatcher.h"
#include "crash_blackbox.h"
#include "jit_probe.h"
#include "include/madeira_bridge.h"
#include "include/bb_machbox_bridge.h"
#include "include/bb_bridge_env_policy.h"
#include "madeira_va_policy.h"
#include "bb_fingerprint.h"
#import "bb_haptics.h"
#import "controller_haptics.h"
#if defined(__APPLE__) && TARGET_OS_IPHONE && __has_include(<os/proc.h>)
#include <os/proc.h>
#endif
#import "cloud_saves.h"
#import "lan_import.h"
#import "gamepad_nav.h"
#import "gamepad_bus.h"
#import "game_artwork.h"
#import "ui_components.h"
#import "mc_i18n.h"
#import "keychain_vault.h"
#import "usermode_auditor.h"
#import "ondevice_packager.h"
#import "preflight_guard.h"
#import "p2p_jit.h"
#import "builtin_jit.h"
#import "shim_loader.h"
#import "steam_store_ui.h"
#import "steam_cloud_manager.h"
#import "steam_cloud_manifest_ui.h"
#import "steam_workshop_ui.h"
#import "steam_online_host.h"
#import "storage_manager.h"
#import "aot_optimizer.h"
#import "builtin_soft_kbd.h"
#import "builtin_soft_kbd_core.h"
#import "diag_ring.h"
#import "runtime_doctor.h"
#import "thermal_guard.h"
#import "touch_mouse_controller.h"
#import "touch_mouse_core.h"
#import "unified_hud.h"
#import "bb_hud_overlay.h"
#import "include/machbox_l1_runner.h"

#define SURROUND_AUDIO_PROBE_EMBEDDED 1
#include "../tools/surround_audio_probe.c"

// Defined directly in container/cxx_alloc.mm (compiled into MacContainer).
extern void MCRegisterGuestCxxDelete(void (*delFn)(void *), void (*delArrFn)(void *));

static MachBoxBootMode gBootMode = BOOT_MODE_LAUNCHER;
static MachBoxBootTicket gBootTicket;
static bool gBootTicketExpired = false;
static bool gBootGameActive = false;
static void *gMadeiraHandle = NULL;
static bool gMadeiraEarlyVAReserved = false;
static uint64_t gMadeiraEarlyVABytes = 0;
static char gMadeiraEarlyBootErr[512] = "";
static void *gBBEngineHandle = NULL;
static bb_machbox_start_game_fn gBBStartGameFn = NULL;
static bb_machbox_get_telemetry_fn gBBTelemetryFn = NULL;
static bb_machbox_set_live_effects_fn gBBSetEffectsFn = NULL;
static bb_machbox_send_action_fn gBBSendActionFn = NULL;
static bb_machbox_prepare_jit_pool_fn gBBPrepareJitPoolFn = NULL;
static bb_machbox_latch_static_cpu_fn gBBLatchStaticCpuFn = NULL;
static bb_machbox_set_hdr_config_fn gBBSetHdrFn = NULL;
static bb_machbox_set_audio_mode_fn gBBSetAudioModeFn = NULL;
static bb_machbox_set_swap_ox_fn gBBSetSwapOxFn = NULL;
static bb_machbox_set_vibration_cb_fn gBBSetVibrationCbFn = NULL;
static bb_machbox_get_telemetry_v5_fn gBBTelemetryV5Fn = NULL;
static bb_machbox_set_metalfx_fi_fn gBBSetMetalFxFiFn = NULL;
static bb_machbox_set_cas_sharpen_fn gBBSetCasSharpenFn = NULL;
static bb_machbox_set_live_effects_v5_fn gBBSetEffectsV5Fn = NULL;
static bb_machbox_set_external_pad_fn gBBSetExternalPadFn = NULL;
static bb_machbox_set_text_prompt_callback_fn gBBSetTextPromptCbFn = NULL;
static bb_machbox_submit_text_prompt_fn gBBSubmitTextPromptFn = NULL;

static uint8_t MCBBAxisToOrbis(int16_t v, BOOL invertY) {
    double norm = (double)v / 32768.0;
    if (invertY) norm = -norm;
    /* Console-grade radial deadzone: a resting or slightly drifting stick must stay at the
       PS4 neutral value 128. Rescale the remaining travel so full deflection still reaches 255/0. */
    const double dead = 0.08;
    if (fabs(norm) < dead) {
        norm = 0.0;
    } else {
        norm = copysign((fabs(norm) - dead) / (1.0 - dead), norm);
    }
    long r = lround(128.0 + norm * 127.0);
    if (r < 0) r = 0;
    if (r > 255) r = 255;
    return (uint8_t)r;
}

static void MCBBForwardGamepadToEngine(const MachBoxGamepadState *st, BOOL suppressSdlPad) {
    if (!gBBSetExternalPadFn) return;
    bb_machbox_external_pad_t ext;
    memset(&ext, 0, sizeof(ext));
    ext.struct_size = sizeof(ext);
    ext.left_x = 128u;
    ext.left_y = 128u;
    ext.right_x = 128u;
    ext.right_y = 128u;
    ext.suppress_sdl_pad = suppressSdlPad ? 1u : 0u;
    if (st && st->connected) {
        uint32_t btn = 0;
        const uint32_t x = st->buttons;
        if (x & 0x0001u) btn |= 0x00000010u; /* DPAD UP */
        if (x & 0x0008u) btn |= 0x00000020u; /* DPAD RIGHT */
        if (x & 0x0002u) btn |= 0x00000040u; /* DPAD DOWN */
        if (x & 0x0004u) btn |= 0x00000080u; /* DPAD LEFT */
        if (x & 0x0010u) btn |= 0x00000008u; /* START -> OPTIONS */
        if (x & 0x0020u) btn |= 0x00100000u; /* BACK -> TOUCHPAD */
        if (x & 0x0040u) btn |= 0x00000002u; /* LS -> L3 */
        if (x & 0x0080u) btn |= 0x00000004u; /* RS -> R3 */
        if (x & 0x0100u) btn |= 0x00000400u; /* LB -> L1 */
        if (x & 0x0200u) btn |= 0x00000800u; /* RB -> R1 */
        if (x & 0x1000u) btn |= 0x00004000u; /* A -> CROSS */
        if (x & 0x2000u) btn |= 0x00002000u; /* B -> CIRCLE */
        if (x & 0x4000u) btn |= 0x00008000u; /* X -> SQUARE */
        if (x & 0x8000u) btn |= 0x00001000u; /* Y -> TRIANGLE */
        if (st->left_trigger > 30u) btn |= 0x00000100u;  /* L2 */
        if (st->right_trigger > 30u) btn |= 0x00000200u; /* R2 */
        if (st->host_buttons & MACHBOX_HOST_PAD_TOUCHPAD_LEFT) btn |= BB_MACHBOX_PAD_TOUCHPAD_LEFT;
        if (st->host_buttons & MACHBOX_HOST_PAD_TOUCHPAD_RIGHT) btn |= BB_MACHBOX_PAD_TOUCHPAD_RIGHT;
        ext.buttons = btn;
        ext.left_x = MCBBAxisToOrbis(st->lx, NO);
        ext.left_y = MCBBAxisToOrbis(st->ly, YES);
        ext.right_x = MCBBAxisToOrbis(st->rx, NO);
        ext.right_y = MCBBAxisToOrbis(st->ry, YES);
        ext.l2 = st->left_trigger;
        ext.r2 = st->right_trigger;
        ext.connected = 1u;
    }
    gBBSetExternalPadFn(&ext);
}

static void MCBBTextPromptBridgeCallback(int active, const char *prompt, const char *initialText, void *userdata) {
    (void)userdata;
    NSString *pStr = (prompt && prompt[0]) ? @(prompt) : @"";
    NSString *tStr = (initialText && initialText[0]) ? @(initialText) : @"";
    [[MCUnifiedHUDController shared] presentNativeTextPromptWithActive:(active != 0)
                                                                prompt:pStr
                                                           initialText:tStr];
}
static struct bb_machbox_launch_config gBBLaunchConfig;
static CFAbsoluteTime gBBBootT0 = 0.0;
static inline double MCBBBootElapsedMs(void) {
    if (gBBBootT0 <= 0.0) gBBBootT0 = CFAbsoluteTimeGetCurrent();
    return (CFAbsoluteTimeGetCurrent() - gBBBootT0) * 1000.0;
}
static BBMachBoxProfile gBBActiveProfile;
static BOOL gBBHighMemAvailable = NO;
static uint32_t gBBAudioRouteMaxCh = 2u;
static id gBBAudioRouteObserver = nil;

static uint32_t MCConfigureBBAudioSession(uint32_t audioMode) {
    AVAudioSession *sess = [AVAudioSession sharedInstance];
    NSError *err = nil;
    NSError *mcErr = nil;
    NSError *prefErr = nil;
    [sess setCategory:AVAudioSessionCategoryPlayback
                  mode:AVAudioSessionModeDefault
               options:0
                 error:&err];
    /* Activate first so iOS resolves the real output route and maximumOutputNumberOfChannels
       before we decide whether multichannel content or preferred output channel count is valid.
       Requesting 2 channels while multichannel/route negotiation was inactive produced OSStatus -50
       on built-in iPhone speakers. */
    [sess setActive:YES withOptions:0 error:&err];
    NSInteger ch = sess.maximumOutputNumberOfChannels;
    BOOL allowMulti = (audioMode == BB_MACHBOX_AUDIO_SPATIAL_7_1 && ch > 2);
    if (@available(iOS 15.0, *)) {
        [sess setSupportsMultichannelContent:allowMulti error:&mcErr];
    }
    if (@available(iOS 15.0, *)) {
        NSInteger hwMax = sess.maximumOutputNumberOfChannels;
        if (hwMax > 0) {
            NSInteger wantCh = allowMulti ? MIN(hwMax, 8) : MIN(hwMax, 2);
            if (wantCh >= 1 && wantCh <= hwMax && sess.outputNumberOfChannels != wantCh) {
                [sess setPreferredOutputNumberOfChannels:wantCh error:&prefErr];
            }
            ch = hwMax;
        }
    }
    uint32_t maxCh = (ch > 0 && ch <= 64) ? (uint32_t)ch : 2u;
    /* The guest audio route is stereo (7.1 only when the hardware advertises > 2
       channels). Never let a transient 1-channel route report turn into mono. */
    if (maxCh < 2u) maxCh = 2u;
    uint32_t routeCh = 2u;
    if (@available(iOS 15.0, *)) {
        NSInteger actual = sess.outputNumberOfChannels;
        if (actual > 0 && actual <= 64) routeCh = (uint32_t)actual;
    }
    fprintf(stderr, "[BOOT_MODE_BB] AVAudioSession audioMode=%u maxOutputCh=%u routeCh=%u "
                    "prefErr=%s activeErr=%s\n",
            (unsigned)audioMode, (unsigned)maxCh, (unsigned)routeCh,
            prefErr ? prefErr.localizedDescription.UTF8String : "none",
            err ? err.localizedDescription.UTF8String : "none");
    fflush(stderr);
    return maxCh;
}
static char gBBDataDirBuf[1024] = "";
static char gBBGameDirBuf[1024] = "";
static char gBBUserDirBuf[1024] = "";
static char gBBPatchesXmlBuf[1024] = "";
static char gBBRecompPathBuf[1024] = "";
static char gBBEarlyBootErr[1536] = "";
static bool gBBLaunchReady = false;
static int gHostArgc = 0;
static char **gHostArgv = NULL;

static vm_address_t gHostEarlyWinBase = 0;
static vm_size_t gHostEarlyWinSize = 0;
static vm_address_t gHostEarlyPoolBase = 0;
static vm_size_t gHostEarlyPoolSize = 0;
static vm_address_t gHostEarlyBBVABase = 0;
static vm_size_t gHostEarlyBBVASize = 0;
static const vm_address_t kBBHostEarlyVABase = (vm_address_t)0x7000000000ULL;
static const vm_size_t kBBHostEarlyVASize = (vm_size_t)0x180000000ULL; /* 6 GiB */

/* A stale launcher fps_limit in bbport.ini would beat the MachBox profile: the profile
 * (24/30/60/unlimited) is the only source of truth for BOOT_MODE_BB. Remove that key
 * before libBloodborneEngine reads the ini; BB_FPS_LIMIT is set from the profile by the bridge. */
static void MCStripBBPortFpsLimit(const char *dataDir) {
    if (!dataDir || !dataDir[0]) return;
    char path[4096], tmp[4096];
    snprintf(path, sizeof path, "%s/bbport.ini", dataDir);
    FILE *in = fopen(path, "rb");
    if (!in) return;
    char line[1024];
    BOOL found = NO;
    while (fgets(line, sizeof line, in)) {
        if (strncmp(line, "fps_limit=", 10) == 0) { found = YES; break; }
    }
    fclose(in);
    if (!found) return;
    in = fopen(path, "rb");
    if (!in) return;
    snprintf(tmp, sizeof tmp, "%s.tmp", path);
    FILE *out = fopen(tmp, "wb");
    if (!out) { fclose(in); return; }
    while (fgets(line, sizeof line, in)) {
        if (strncmp(line, "fps_limit=", 10) == 0) continue;
        fputs(line, out);
    }
    fclose(in);
    fclose(out);
    if (rename(tmp, path) != 0) remove(tmp);
}

static void MCReserveHostEarlyVA(void) {
    if (gHostEarlyWinBase != 0 || gHostEarlyPoolBase != 0) return;
    const vm_address_t win = MADEIRA_VA_EXE_BASE;
    // Fixed-base Windows x64 images may need more than the old 128 MB window (P5R.exe has a
    // 0x18133000 image). The env override and the PE-header path below choose a larger window;
    // fall back in 16 MB steps if the low executable band has already been fragmented.
    vm_size_t wanted = (vm_size_t)madeira_window_bytes_from_mb(getenv("MADEIRA_EXE_WINDOW_MB"));
    if (wanted == 0) wanted = (vm_size_t)MADEIRA_VA_MIN_WINDOW_BYTES;
    vm_size_t winsz = wanted;
    vm_address_t a = win;
    bool held = false;
    for (vm_size_t sz = wanted; sz >= (vm_size_t)MADEIRA_VA_MIN_WINDOW_BYTES;
         sz -= (vm_size_t)MADEIRA_VA_WINDOW_ALIGN) {
        a = win;
        if (vm_allocate(mach_task_self(), &a, sz, VM_FLAGS_FIXED) == KERN_SUCCESS && a == win) {
            vm_protect(mach_task_self(), a, sz, 0, VM_PROT_NONE);
            gHostEarlyWinBase = a;
            gHostEarlyWinSize = sz;
            winsz = sz;
            held = true;
            break;
        }
        if (sz <= (vm_size_t)MADEIRA_VA_MIN_WINDOW_BYTES) break;
    }
    if (!held) winsz = wanted;
    for (vm_size_t sz = (1024ULL << 20); sz >= (256ULL << 20); sz -= (16ULL << 20)) {
        a = win + winsz;
        if (vm_allocate(mach_task_self(), &a, sz, VM_FLAGS_FIXED) == KERN_SUCCESS && a == (win + winsz)) {
            vm_protect(mach_task_self(), a, sz, 0, VM_PROT_NONE);
            gHostEarlyPoolBase = a;
            gHostEarlyPoolSize = sz;
            break;
        }
    }
    machbox_diag_log((gHostEarlyWinBase != 0 && gHostEarlyPoolBase != 0) ? MB_DIAG_INFO : MB_DIAG_WARN,
                     "BOOT",
                     "host early VA reserved win=0x%llx size=%lluMB pool=%lluMB",
                     (unsigned long long)gHostEarlyWinBase,
                     (unsigned long long)(gHostEarlyWinSize >> 20),
                     (unsigned long long)(gHostEarlyPoolSize >> 20));
}

static void MCDisarmHostEarlyVAWithoutDealloc(void) {
    gHostEarlyWinBase = 0;
    gHostEarlyWinSize = 0;
    gHostEarlyPoolBase = 0;
    gHostEarlyPoolSize = 0;
}

static void MCReleaseHostEarlyVA(void) {
    if (gHostEarlyPoolBase != 0 && gHostEarlyPoolSize > 0) {
        vm_deallocate(mach_task_self(), gHostEarlyPoolBase, gHostEarlyPoolSize);
        gHostEarlyPoolBase = 0;
        gHostEarlyPoolSize = 0;
    }
    if (gHostEarlyWinBase != 0 && gHostEarlyWinSize > 0) {
        vm_deallocate(mach_task_self(), gHostEarlyWinBase, gHostEarlyWinSize);
        gHostEarlyWinBase = 0;
        gHostEarlyWinSize = 0;
    }
}

/* v0.7.0-fix4: Zero-dirty-RSS PROT_NONE guard over Bloodborne's fixed 6 GiB guest VA window
 * [0x7000000000, 0x7180000000) while running the launcher UI. Freed immediately before
 * dlopen(libBloodborneEngine.dylib) for same-PID BB launch, or right away for ARM/x86 launches. */
static void MCReserveHostEarlyBBVA(void) {
    if (gHostEarlyBBVABase != 0) return;
    vm_address_t addr = kBBHostEarlyVABase;
    kern_return_t kr = vm_allocate(mach_task_self(), &addr, kBBHostEarlyVASize, VM_FLAGS_FIXED);
    if (kr == KERN_SUCCESS && addr == kBBHostEarlyVABase) {
        kern_return_t pkr = vm_protect(mach_task_self(), addr, kBBHostEarlyVASize, FALSE, VM_PROT_NONE);
        gHostEarlyBBVABase = addr;
        gHostEarlyBBVASize = kBBHostEarlyVASize;
        fprintf(stderr, "[BOOT_EARLY_VA] reserved BB 6GiB PROT_NONE [0x%llx..0x%llx) kr=%d pkr=%d\n",
                (unsigned long long)addr, (unsigned long long)(addr + kBBHostEarlyVASize),
                (int)kr, (int)pkr);
        fflush(stderr);
    } else {
        fprintf(stderr, "[BOOT_EARLY_VA] WARN BB 6GiB reserve failed target=0x%llx got=0x%llx kr=%d\n",
                (unsigned long long)kBBHostEarlyVABase, (unsigned long long)addr, (int)kr);
        fflush(stderr);
    }
}

static void MCReleaseHostEarlyBBVA(void) {
    if (gHostEarlyBBVABase != 0 && gHostEarlyBBVASize > 0) {
        vm_address_t base = gHostEarlyBBVABase;
        vm_size_t sz = gHostEarlyBBVASize;
        kern_return_t kr = vm_deallocate(mach_task_self(), base, sz);
        gHostEarlyBBVABase = 0;
        gHostEarlyBBVASize = 0;
        fprintf(stderr, "[BOOT_EARLY_VA] released BB 6GiB VA [0x%llx..0x%llx) kr=%d\n",
                (unsigned long long)base, (unsigned long long)(base + sz), (int)kr);
        fflush(stderr);
    }
}

static BOOL MCBBLoadEngineAndPreloadRecomp(const char *home,
                                           BOOL releaseEarlyBBVA,
                                           BOOL *outVaFailed,
                                           char *outErr,
                                           size_t outErrLen);
static void MCBBPopulateLaunchConfig(const char *home);
static void MCJitNetworkDiag(const char *home);
@interface MCSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
- (void)startBBGameSequenceIfNeededOnScene:(nullable UIWindowScene *)ws;
@end

static __weak UIWindow *gMainIpadWindow = nil;
static int32_t gMadeiraLaunchRc = 0;
static BOOL gMCColdBootActive = NO;
static NSString *gMCColdBootDylibPath = nil;
static BOOL gMadeiraShouldPresentHost = NO;

static NSString *MCDocsDir(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
}

static NSString *MCGamesDir(void) {
    return [MCDocsDir() stringByAppendingPathComponent:@"Games"];
}

static NSString *MCAppSupportDir(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MacContainer"];
}

static NSString *MCBootHome(void) {
    return NSHomeDirectory();
}

__attribute__((visibility("default")))
NSString *MCCollectWinePrefixSavesJSON(NSString *prefixRoot) {
    if (!prefixRoot.length) return @"{\"ok\":false,\"error\":\"empty prefixRoot\"}";
    char *raw = machbox_save_vault_collect_wine_saves_json(prefixRoot.fileSystemRepresentation);
    if (!raw) return @"{\"ok\":false,\"error\":\"null\"}";
    NSString *s = @(raw);
    machbox_free_string(raw);
    return s;
}

__attribute__((visibility("default")))
NSString *MCPlanDualEngineSyncJSON(NSString *deviceStateJSON, NSString *desktopStateJSON, NSString *lastSyncedSha256) {
    char *raw = machbox_save_vault_plan_sync_json(deviceStateJSON.UTF8String ?: "",
                                                  desktopStateJSON.UTF8String ?: "",
                                                  lastSyncedSha256.length ? lastSyncedSha256.UTF8String : NULL);
    if (!raw) return @"{\"ok\":false,\"error\":\"null\"}";
    NSString *s = @(raw);
    machbox_free_string(raw);
    return s;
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
    NSString *dylibPath = [dylibRel hasPrefix:@"@executable_path/"]
        ? [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:[dylibRel substringFromIndex:@"@executable_path/".length]]
        : [gameDir stringByAppendingPathComponent:dylibRel];
    if ([[manifest[@"engine"] description].lowercaseString isEqualToString:@"rpgmaker"]) {
        NSString *wwwDir = [macRoot stringByAppendingPathComponent:@"Contents/Resources/www"];
        setenv("MACHBOX_RPGM_WWW", wwwDir.fileSystemRepresentation, 1);
    }
    NSDictionary *redirects = [manifest[@"redirects"] isKindOfClass:NSDictionary.class] ? manifest[@"redirects"] : @{};
    NSString *parentRedirect = [manifest[@"app_parent_redirect"] isKindOfClass:NSString.class] ? manifest[@"app_parent_redirect"] : nil;
    BOOL isDenuvoCompat = [[manifest[@"drm_profile"] description] isEqualToString:@"denuvo_x64"];
    const char *dcModeEnv = getenv("MACHBOX_DENUVO_COMPAT");
    if (dcModeEnv && strcmp(dcModeEnv, "1") == 0) isDenuvoCompat = YES;
    if (dcModeEnv && strcmp(dcModeEnv, "0") == 0) isDenuvoCompat = NO;
    BOOL blockNet = isDenuvoCompat ? NO : (manifest[@"block_network"] ? [manifest[@"block_network"] boolValue] : YES);

    ShimLibSystemConfigureGame(macRoot.fileSystemRepresentation, exeName.UTF8String,
                               redirects, parentRedirect ? parentRedirect.UTF8String : NULL);
    ShimRuntimeConfigureGame(macRoot, exeName, blockNet);
    NSString *guestBid = [manifest[@"bundle_id"] isKindOfClass:NSString.class] ? manifest[@"bundle_id"] : nil;
    if (!guestBid.length) {
        NSDictionary *appPlist = [NSDictionary dictionaryWithContentsOfFile:
            [macRoot stringByAppendingPathComponent:@"Contents/Info.plist"]];
        if ([appPlist[@"CFBundleIdentifier"] isKindOfClass:NSString.class]) {
            guestBid = appPlist[@"CFBundleIdentifier"];
        }
    }
    if (!guestBid.length) {
        guestBid = NSBundle.mainBundle.bundleIdentifier;
    }
    if (guestBid.length) {
        setenv("__CFBundleIdentifier", guestBid.UTF8String, 1);
    }
    NSString *gameId = [manifest[@"id"] isKindOfClass:NSString.class] ? manifest[@"id"] : gameDir.lastPathComponent;
    NSString *gameDisplayName = [manifest[@"name"] isKindOfClass:NSString.class] ? manifest[@"name"] : gameId;
    ShimPSOCacheConfigureGame(gameId);
    ShimVirtualPadConfigureGame(gameId, gameDisplayName);
    NSDictionary *hwProf = [manifest[@"hardware_profile"] isKindOfClass:NSDictionary.class] ? manifest[@"hardware_profile"] : nil;
    ShimEnhancerConfigureGame(gameId, gameDisplayName, hwProf);
    BOOL bounded = [manifest[@"bounded_reservations"] boolValue];
    NSArray<NSDictionary *> *resSites = [manifest[@"reservation_sites"] isKindOfClass:NSArray.class] ? manifest[@"reservation_sites"] : nil;
    ShimReservationsConfigure(bounded, resSites);
    ShimSetGuestImagePath(dylibPath.fileSystemRepresentation);

    NSString *steamAppId = [manifest[@"steam_app_id"] description];
    if (!steamAppId.length) {
        NSData *sdData = [NSData dataWithContentsOfFile:[macRoot stringByAppendingPathComponent:@"steam_data.json"]];
        if (sdData.length) {
            NSDictionary *sd = [NSJSONSerialization JSONObjectWithData:sdData options:0 error:nil];
            if ([sd isKindOfClass:NSDictionary.class] && [sd[@"app_id"] description].length) {
                steamAppId = [sd[@"app_id"] description];
            }
        }
    }
    if (!steamAppId.length) {
        NSString *txt = [NSString stringWithContentsOfFile:[macRoot stringByAppendingPathComponent:@"steam_appid.txt"]
                                                  encoding:NSUTF8StringEncoding error:nil];
        txt = [txt stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (txt.length) steamAppId = txt;
    }
    if (steamAppId.length > 0) {
        setenv("SteamAppId", steamAppId.UTF8String, 1);
        setenv("SteamGameId", steamAppId.UTF8String, 1);
        NSString *appIdBody = [NSString stringWithFormat:@"%@\n", steamAppId];
        NSFileManager *sfm = NSFileManager.defaultManager;
        for (NSString *dir in @[macRoot, [macRoot stringByAppendingPathComponent:@"Contents/MacOS"]]) {
            NSString *p = [dir stringByAppendingPathComponent:@"steam_appid.txt"];
            if ([sfm fileExistsAtPath:dir] && ![sfm fileExistsAtPath:p]) {
                [appIdBody writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil];
            }
        }
    }

    if (chdir(macRoot.fileSystemRepresentation) != 0) {
        NSLog(@"MC chdir %@ failed (errno %d)", macRoot, errno);
    }

    ShimAudioPrepareSessionForGuestLaunch();

    MCSyncGameLocalShimsIfNeeded(gameDir, NULL);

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
@property (nonatomic, strong, nullable) NSDictionary *l1l2Report;
@property (nonatomic, copy, nullable) NSString *l1l2RunnerKind;
@property (nonatomic, copy, nullable) NSString *l1l2EngineLabel;
@property (nonatomic, copy, nullable) NSString *l1l2PayloadPath;
@property (nonatomic) BOOL l1l2ArmReady;
@end

static BOOL MCIsL1L2ModeString(NSString * _Nullable modeStr) {
    NSString *low = modeStr.lowercaseString ?: @"";
    return ([low isEqualToString:@"l1_love2d"] ||
            [low isEqualToString:@"l1_godot4"] ||
            [low isEqualToString:@"l1_godot3"] ||
            [low isEqualToString:@"l1_web_rpgm"] ||
            [low isEqualToString:@"l2_fna"]);
}

static NSString * _Nullable MCResolveRunnerDylibForL1L2Kind(NSString * _Nullable kind) {
    NSString *low = kind.lowercaseString ?: @"";
    if ([low isEqualToString:@"love2d"] || [low isEqualToString:@"l1_love2d"]) {
        return [MCRunnerRegistry resolvedLoveRunnerDylibPath];
    }
    if ([low isEqualToString:@"godot4"] || [low isEqualToString:@"godot3"] ||
        [low isEqualToString:@"l1_godot4"] || [low isEqualToString:@"l1_godot3"]) {
        return [MCRunnerRegistry resolvedGodotRunnerDylibPath];
    }
    if ([low isEqualToString:@"fna_interp"] || [low isEqualToString:@"l2_fna"]) {
        return [MCRunnerRegistry resolvedFnaRunnerDylibPath];
    }
    if ([low isEqualToString:@"web_rpgm"] || [low isEqualToString:@"l1_web_rpgm"]) {
        return [MCRunnerRegistry resolvedWebRunnerDylibPath];
    }
    return nil;
}

static NSString *MCL1L2ModeForRunnerKind(NSString * _Nullable kind) {
    NSString *low = kind.lowercaseString ?: @"";
    if ([low isEqualToString:@"love2d"]) return @"l1_love2d";
    if ([low isEqualToString:@"godot4"]) return @"l1_godot4";
    if ([low isEqualToString:@"godot3"]) return @"l1_godot3";
    if ([low isEqualToString:@"fna_interp"]) return @"l2_fna";
    if ([low isEqualToString:@"web_rpgm"]) return @"l1_web_rpgm";
    return @"";
}

static NSString * _Nullable MCBackendOverrideForGameId(NSString * _Nullable gameId) {
    if (!gameId.length) return nil;
    NSDictionary *map = [NSUserDefaults.standardUserDefaults dictionaryForKey:@"MCPerGameBackendOverrides"];
    id v = map[gameId];
    return [v isKindOfClass:NSString.class] ? [(NSString *)v lowercaseString] : nil;
}

static void MCSetBackendOverrideForGameId(NSString * _Nullable gameId, NSString * _Nullable backend) {
    if (!gameId.length) return;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *mut = [[ud dictionaryForKey:@"MCPerGameBackendOverrides"] mutableCopy] ?: [NSMutableDictionary dictionary];
    if (backend.length) {
        mut[gameId] = backend.lowercaseString;
    } else {
        [mut removeObjectForKey:gameId];
    }
    [ud setObject:mut forKey:@"MCPerGameBackendOverrides"];
    [ud synchronize];
}

static BOOL MCEffectiveUseL1L2ArmForEntry(MCGameEntry *g, NSString * _Nullable *outMode, NSString * _Nullable *outRunnerDylib) {
    if (!g) return NO;
    NSString *execMode = [[g.manifest[@"execution_mode"] description] lowercaseString] ?: @"";
    if ([execMode isEqualToString:@"bb_native"]) return NO;
    NSString *ov = MCBackendOverrideForGameId(g.gameId);
    if ([ov isEqualToString:@"x86"]) return NO;
    if (!g.l1l2ArmReady || !g.l1l2RunnerKind.length) return NO;
    NSString *runnerPath = MCResolveRunnerDylibForL1L2Kind(g.l1l2RunnerKind);
    if (!runnerPath.length) return NO;
    NSString *m = MCL1L2ModeForRunnerKind(g.l1l2RunnerKind);
    if (!m.length) return NO;
    if (outMode) *outMode = m;
    if (outRunnerDylib) *outRunnerDylib = runnerPath;
    return YES;
}

static BOOL MCLaunchL1L2RunnerDylib(NSString *gameDir,
                                    NSDictionary *manifest,
                                    NSString *modeStr,
                                    NSString *runnerDylib,
                                    NSString *payloadPath,
                                    UIWindow * _Nullable hostWindow,
                                    char *outErr,
                                    size_t outErrLen) {
    if (!runnerDylib.length || ![NSFileManager.defaultManager fileExistsAtPath:runnerDylib]) {
        if (outErr && outErrLen) snprintf(outErr, outErrLen, "Runner dylib missing: %s", runnerDylib.UTF8String ?: "");
        return NO;
    }
    dlerror();
    void *h = dlopen(runnerDylib.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    if (!h) {
        const char *de = dlerror();
        fprintf(stderr, "[BOOT_L1L2] full dlerror for %s: %s\n",
                runnerDylib.UTF8String ?: "(null)", de ? de : "unknown");
        fflush(stderr);
        if (outErr && outErrLen) snprintf(outErr, outErrLen, "dlopen %s failed: %s", runnerDylib.lastPathComponent.UTF8String, de ? de : "unknown");
        return NO;
    }
    const char *sym = "machbox_love_runner_launch";
    if ([modeStr isEqualToString:@"l1_godot4"] || [modeStr isEqualToString:@"l1_godot3"]) {
        sym = "machbox_godot_runner_launch";
    } else if ([modeStr isEqualToString:@"l2_fna"]) {
        sym = "machbox_fna_runner_launch";
    } else if ([modeStr isEqualToString:@"l1_web_rpgm"]) {
        sym = "machbox_web_runner_launch";
    }
    machbox_l1_runner_launch_fn fn = (machbox_l1_runner_launch_fn)dlsym(h, sym);
    if (!fn) {
        if (outErr && outErrLen) snprintf(outErr, outErrLen, "dlsym(%s) failed in %s", sym, runnerDylib.lastPathComponent.UTF8String);
        return NO;
    }
    NSString *execMode = [[manifest[@"execution_mode"] description] lowercaseString] ?: @"";
    NSString *saveDir = nil;
    if ([execMode isEqualToString:@"x86_madeira"]) {
        NSString *prefix = [[MCSteamCloudManager shared] winePrefixDirForGameDir:gameDir manifest:manifest];
        saveDir = [prefix stringByAppendingPathComponent:@"drive_c/users/steamuser/Saved Games"];
    } else {
        saveDir = [gameDir stringByAppendingPathComponent:@"Saves"];
    }
    [NSFileManager.defaultManager createDirectoryAtPath:saveDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *appId = [[MCSteamCloudManager shared] steamAppIdFromManifest:manifest] ?: @"";
    NSString *effPayload = payloadPath.length ? payloadPath : gameDir;

    MachBoxL1RunnerConfig cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.struct_size = (uint32_t)sizeof(cfg);
    cfg.abi_version = MACHBOX_L1_RUNNER_ABI_VERSION;
    cfg.game_dir = gameDir.fileSystemRepresentation;
    cfg.payload_path = effPayload.fileSystemRepresentation;
    cfg.save_dir = saveDir.fileSystemRepresentation;
    cfg.steam_app_id = appId.length ? appId.UTF8String : NULL;
    cfg.host_ui_window = (__bridge void *)hostWindow;
    cfg.target_fps = 60u;
    cfg.flags = MACHBOX_L1_FLAG_FORCE_ZERO_JIT;
    cfg.argc = 0;
    cfg.argv = NULL;

    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification * _Nonnull note) {
        MCCloudTriggerActiveGamePushIfNeeded("l1RunnerBackground");
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:@"MCL1RunnerDidFinishNotification"
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification * _Nonnull note) {
        fprintf(stderr, "[BOOT_L1L2] runner finished cleanly, triggering Steam Cloud auto-PUSH\n");
        fflush(stderr);
        MCCloudTriggerActiveGamePushIfNeeded("l1RunnerCleanExit");
    }];

    fprintf(stderr, "[BOOT_L1L2] launching mode=%s runner=%s payload=%s save_dir=%s app_id=%s\n",
            modeStr.UTF8String, runnerDylib.lastPathComponent.UTF8String,
            effPayload.UTF8String, saveDir.UTF8String, appId.UTF8String);
    fflush(stderr);
    int32_t rc = fn(&cfg);
    if (rc != 0) {
        if (outErr && outErrLen) snprintf(outErr, outErrLen, "%s returned rc=%d", sym, (int)rc);
        return NO;
    }
    return YES;
}

static void MCPopulateL1L2InspectOnEntry(MCGameEntry *e) {
    if (!e || !e.dirPath.length) return;
    NSString *execMode = [[e.manifest[@"execution_mode"] description] lowercaseString] ?: @"";
    if ([execMode isEqualToString:@"bb_native"]) return;
    char *raw = machbox_inspect_game_engine_json(e.dirPath.fileSystemRepresentation);
    if (!raw) return;
    NSData *data = [NSData dataWithBytes:raw length:strlen(raw)];
    machbox_free_string(raw);
    if (!data.length) return;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![obj isKindOfClass:NSDictionary.class]) return;
    NSDictionary *rep = (NSDictionary *)obj;
    e.l1l2Report = rep;
    BOOL ok = [rep[@"ok"] boolValue];
    BOOL armReady = [rep[@"on_device_arm_ready"] boolValue];
    NSString *runner = [rep[@"runner"] isKindOfClass:NSString.class] ? rep[@"runner"] : @"";
    NSString *eng = [rep[@"engine"] isKindOfClass:NSString.class] ? rep[@"engine"] : @"";
    NSString *ver = [rep[@"engine_version"] isKindOfClass:NSString.class] ? rep[@"engine_version"] : @"";
    NSString *payloadRel = [rep[@"entry_payload"] isKindOfClass:NSString.class] ? rep[@"entry_payload"] : @"";
    if (ok && armReady && runner.length && ![runner isEqualToString:@"x86_madeira"]) {
        e.l1l2ArmReady = YES;
        e.l1l2RunnerKind = runner;
        if ([runner isEqualToString:@"love2d"]) {
            e.l1l2EngineLabel = ver.length ? [NSString stringWithFormat:@"Love2D %@ ARM64", ver] : @"Love2D ARM64";
        } else if ([runner isEqualToString:@"godot4"] || [runner isEqualToString:@"godot3"]) {
            e.l1l2EngineLabel = ver.length ? [NSString stringWithFormat:@"Godot %@ Metal", ver] : @"Godot 4.x Metal";
        } else if ([runner isEqualToString:@"fna_interp"]) {
            e.l1l2EngineLabel = @"FNA Mono INTERP";
        } else if ([runner isEqualToString:@"web_rpgm"]) {
            e.l1l2EngineLabel = [eng isEqualToString:@"nwjs_webgl"] ? @"NW.js WKWebView" : @"RPG Maker WKWebView";
        } else {
            e.l1l2EngineLabel = eng.length ? eng : runner;
        }
        e.l1l2PayloadPath = payloadRel.length
            ? [e.dirPath stringByAppendingPathComponent:payloadRel]
            : e.dirPath;
        if (!MCBackendOverrideForGameId(e.gameId) || ![MCBackendOverrideForGameId(e.gameId) isEqualToString:@"x86"]) {
            if (MCResolveRunnerDylibForL1L2Kind(runner).length > 0) {
                e.needsResign = NO;
            }
        }
    } else {
        e.l1l2ArmReady = NO;
        e.l1l2RunnerKind = runner.length ? runner : nil;
        e.l1l2EngineLabel = eng.length ? eng : nil;
        e.l1l2PayloadPath = nil;
    }
}

@implementation MCGameEntry
@end

typedef NS_ENUM(NSInteger, MCPickerMode) {
    MCPickerModeGame = 0,
    MCPickerModeCert,
    MCPickerModeCloudFolder,
    MCPickerModeMadeiraHotSwap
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

@interface MCWindow : UIWindow {
    MachBoxThreeFingerWakeState _wakeState;
}
@end

@implementation MCWindow
- (void)mc_handleTouchEventForWakeAndCancel:(UIEvent *)event {
    if (event.type == UIEventTypeTouches) {
        NSSet<UITouch *> *all = [event allTouches];
        float xs[3] = {0}, ys[3] = {0};
        uint32_t activeCount = 0;
        for (UITouch *t in all) {
            if (t.phase != UITouchPhaseEnded && t.phase != UITouchPhaseCancelled) {
                if (activeCount < 3) {
                    CGPoint pt = [t locationInView:self];
                    xs[activeCount] = (float)pt.x;
                    ys[activeCount] = (float)pt.y;
                }
                activeCount++;
            }
        }
        struct timespec ts = {0};
        clock_gettime(CLOCK_MONOTONIC, &ts);
        uint64_t nowMs = (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
        if (activeCount >= 3) {
            [[MCTouchMouseController shared] cancelActiveTouchesAndReleaseButtons];
        }
        if (machbox_three_finger_wake_feed(&_wakeState, activeCount, xs, ys, nowMs)) {
            [[MCTouchMouseController shared] cancelActiveTouchesAndReleaseButtons];
            [[MCUnifiedHUDController shared] revealFromFullHideIfNeeded];
        }
    }
}

- (void)sendEvent:(UIEvent *)event {
    [self mc_handleTouchEventForWakeAndCancel:event];
    [super sendEvent:event];
}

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
// Backdrop (Full-bleed Hero Cinema + Dual Directional Scrims + Accent Bloom)
@property (nonatomic, strong) CAGradientLayer *backdropBaseLayer;
@property (nonatomic, strong) UIImageView *wideBackdropImageView;
@property (nonatomic, strong) UIVisualEffectView *wideBackdropBlurView;
@property (nonatomic, strong) CAGradientLayer *scrimHorizontalLayer;
@property (nonatomic, strong) CAGradientLayer *scrimVerticalLayer;
@property (nonatomic, strong) CAGradientLayer *glowPrimaryLayer;

// Top Detached Spatial-Glass Pills HUD
@property (nonatomic, strong) UIView *topBar;
@property (nonatomic, strong) NSLayoutConstraint *topBarTopConstraint;
@property (nonatomic, strong) NSLayoutConstraint *topBarHeightConstraint;
@property (nonatomic, strong) MCStatusChipView *padTopChip;
@property (nonatomic, strong) UISegmentedControl *viewModeSeg;
@property (nonatomic, strong) MCGlassSurfaceView *viewModePill;
@property (nonatomic, strong) MCGlassButton *jitTopBtn;
@property (nonatomic, strong) MCGlassButton *gfxTopBtn;
@property (nonatomic, strong) MCGlassButton *toolsTopBtn;
@property (nonatomic, strong) MCGlassButton *doctorTopBtn;
@property (nonatomic, strong) MCGlassButton *steamTopBtn;
@property (nonatomic, strong) MCGlassButton *friendsTopBtn;
@property (nonatomic, strong) MCGlassButton *importTopBtn;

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
@property (nonatomic, strong) UIImageView *heroLogoImageView;
@property (nonatomic, strong) NSLayoutConstraint *heroLogoWidthConstraint;
@property (nonatomic, strong) NSLayoutConstraint *heroLogoHeightConstraint;
@property (nonatomic, strong) UILabel *heroTitleLabel;
@property (nonatomic, strong) MCStatusChipView *heroStatusChip;
@property (nonatomic, strong) MCStatusChipView *heroMetaChip;
@property (nonatomic, strong) MCStatusChipView *heroEnhancerChip;
@property (nonatomic, strong) MCStatusChipView *heroArmNativeBadgeChip;
@property (nonatomic, strong) MCGlassButton *heroPlayBtn;
@property (nonatomic, strong) MCGlassButton *heroGfxBtn;
@property (nonatomic, strong) MCGlassButton *heroMoreBtn;

// Right-Side Engine Telemetry Card + Persistent Steam Cloud Status Bar
@property (nonatomic, strong) UIStackView *rightDetailColumn;
@property (nonatomic, strong) MCGlassSurfaceView *engineSummaryCard;
@property (nonatomic, strong) NSLayoutConstraint *engineCardWidthConstraint;
@property (nonatomic, strong) MCGlassSurfaceView *steamCloudStatusBar;
@property (nonatomic, strong) UIImageView *cloudStatusIcon;
@property (nonatomic, strong) UILabel *cloudStatusLabel;
@property (nonatomic, strong) UIButton *cloudSyncNowBtn;
@property (nonatomic, strong) UIButton *cloudManifestBtn;
@property (nonatomic, strong) UIActivityIndicatorView *cloudSyncSpinner;
@property (nonatomic, assign) NSUInteger cloudInspectGen;
@property (nonatomic, copy, nullable) NSString *cloudLastInspectedKey;
@property (nonatomic, strong) UILabel *engHdrLabel;
@property (nonatomic, strong) UILabel *engVersionLabel;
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

// Shelf Header & Collection View (Carousel + Grid)
@property (nonatomic, strong) UIView *shelfHeaderView;
@property (nonatomic, strong) NSLayoutConstraint *shelfHeaderGridTopConstraint;
@property (nonatomic, strong) UILabel *shelfCountLabel;
@property (nonatomic, strong) MCStatusChipView *dockCertChip;
@property (nonatomic, strong) UILabel *dockHintLabel;
@property (nonatomic, strong) UICollectionView *collectionView;
@property (nonatomic, strong) UICollectionViewFlowLayout *flowLayout;
@property (nonatomic, strong) NSLayoutConstraint *carouselHeightConstraint;
@property (nonatomic, strong) NSLayoutConstraint *cvBottomConstraint;
@property (nonatomic) NSInteger gridColumnCount;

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
@property (nonatomic) NSUInteger libraryReloadGen;
@property (nonatomic) BOOL needsDeferredCollectionRefresh;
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
    UIApplication.sharedApplication.idleTimerDisabled = YES;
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
    [self setupCollectionView];
    [self setupHeroStage];
    [self setupEmptyStateCard];
    [self applyViewModeLayoutAnimated:NO];

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    mc_selfsign_set_zh(MCIsChineseUI() ? 1 : 0);
    [nc addObserver:self selector:@selector(onLibraryAsyncUpdate:) name:MCLanServerDidImportNotification object:nil];
    [nc addObserver:self selector:@selector(onStatusAsyncUpdate:) name:MCLanServerStateDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(onStatusAsyncUpdate:) name:MCCloudSyncDidUpdateNotification object:nil];
    [nc addObserver:self selector:@selector(onSteamCloudDidSync:) name:MCSteamCloudDidSyncNotification object:nil];
    [nc addObserver:self selector:@selector(onStatusAsyncUpdate:) name:@"SHIMDisplaySnapshotDidChangeNotification" object:nil];
    [nc addObserver:self selector:@selector(onLanguageDidChange:) name:MCAppLanguageDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(onControllerDidChange:) name:MCInputDeviceStateDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(onControllerDidChange:) name:GCControllerDidConnectNotification object:nil];
    [nc addObserver:self selector:@selector(onControllerDidChange:) name:GCControllerDidDisconnectNotification object:nil];
    [nc addObserver:self selector:@selector(onLibraryAsyncUpdate:) name:UIApplicationDidBecomeActiveNotification object:nil];

    [NSFileManager.defaultManager createDirectoryAtPath:MCGamesDir() withIntermediateDirectories:YES attributes:nil error:nil];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        MCRotateOversizedLogsIfNeeded(MCDefaultLogMaxBytes());
    });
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
        (id)[UIColor colorWithRed:0.025 green:0.035 blue:0.055 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:0.045 green:0.062 blue:0.095 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:0.020 green:0.028 blue:0.044 alpha:1.0].CGColor,
    ];
    baseGrad.locations = @[@0.0, @0.48, @1.0];
    [bgHost.layer addSublayer:baseGrad];
    self.backdropBaseLayer = baseGrad;

    UIImageView *bgIv = [UIImageView new];
    bgIv.translatesAutoresizingMaskIntoConstraints = NO;
    bgIv.contentMode = UIViewContentModeScaleAspectFill;
    bgIv.clipsToBounds = YES;
    bgIv.alpha = 0.92;
    bgIv.hidden = YES;
    bgIv.userInteractionEnabled = NO;
    [bgHost addSubview:bgIv];
    [NSLayoutConstraint activateConstraints:@[
        [bgIv.topAnchor constraintEqualToAnchor:bgHost.topAnchor],
        [bgIv.bottomAnchor constraintEqualToAnchor:bgHost.bottomAnchor],
        [bgIv.leadingAnchor constraintEqualToAnchor:bgHost.leadingAnchor],
        [bgIv.trailingAnchor constraintEqualToAnchor:bgHost.trailingAnchor],
    ]];
    self.wideBackdropImageView = bgIv;

    if (!UIAccessibilityIsReduceTransparencyEnabled()) {
        UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        blur.translatesAutoresizingMaskIntoConstraints = NO;
        blur.alpha = 0.58;
        blur.hidden = YES;
        blur.userInteractionEnabled = NO;
        [bgHost addSubview:blur];
        [NSLayoutConstraint activateConstraints:@[
            [blur.topAnchor constraintEqualToAnchor:bgHost.topAnchor],
            [blur.bottomAnchor constraintEqualToAnchor:bgHost.bottomAnchor],
            [blur.leadingAnchor constraintEqualToAnchor:bgHost.leadingAnchor],
            [blur.trailingAnchor constraintEqualToAnchor:bgHost.trailingAnchor],
        ]];
        self.wideBackdropBlurView = blur;
    }

    // Dual directional Spatial Cinema scrims so hero art breathes on top-right while typography stays crisp on left/bottom
    CAGradientLayer *scrimH = [CAGradientLayer layer];
    scrimH.startPoint = CGPointMake(0.0, 0.5);
    scrimH.endPoint = CGPointMake(1.0, 0.5);
    scrimH.colors = @[
        (id)[UIColor colorWithRed:0.024 green:0.035 blue:0.055 alpha:0.92].CGColor,
        (id)[UIColor colorWithRed:0.024 green:0.035 blue:0.055 alpha:0.64].CGColor,
        (id)[UIColor colorWithRed:0.024 green:0.035 blue:0.055 alpha:0.14].CGColor,
        (id)[UIColor colorWithRed:0.024 green:0.035 blue:0.055 alpha:0.32].CGColor,
    ];
    scrimH.locations = @[@0.0, @0.38, @0.72, @1.0];
    [bgHost.layer addSublayer:scrimH];
    self.scrimHorizontalLayer = scrimH;

    CAGradientLayer *scrimV = [CAGradientLayer layer];
    scrimV.startPoint = CGPointMake(0.5, 0.0);
    scrimV.endPoint = CGPointMake(0.5, 1.0);
    scrimV.colors = @[
        (id)[UIColor colorWithRed:0.024 green:0.035 blue:0.055 alpha:0.46].CGColor,
        (id)UIColor.clearColor.CGColor,
        (id)[UIColor colorWithRed:0.024 green:0.035 blue:0.055 alpha:0.58].CGColor,
        (id)[UIColor colorWithRed:0.020 green:0.028 blue:0.044 alpha:0.96].CGColor,
    ];
    scrimV.locations = @[@0.0, @0.26, @0.66, @1.0];
    [bgHost.layer addSublayer:scrimV];
    self.scrimVerticalLayer = scrimV;

    CAGradientLayer *g1 = [CAGradientLayer layer];
    g1.type = kCAGradientLayerRadial;
    g1.startPoint = CGPointMake(0.24, 0.72);
    g1.endPoint = CGPointMake(0.75, 0.12);
    g1.locations = @[@0.0, @0.55, @1.0];
    [bgHost.layer addSublayer:g1];
    self.glowPrimaryLayer = g1;

    [self applyAmbientAccentColor:[UIColor colorWithRed:0.18 green:0.88 blue:0.81 alpha:1.0]];
}

- (void)applyAmbientAccentColor:(UIColor *)accent {
    UIColor *c = accent ?: [UIColor colorWithRed:0.18 green:0.88 blue:0.81 alpha:1.0];
    self.glowPrimaryLayer.colors = @[
        (id)[c colorWithAlphaComponent:0.22].CGColor,
        (id)[c colorWithAlphaComponent:0.06].CGColor,
        (id)[UIColor clearColor].CGColor,
    ];
}

- (void)setupTopBar {
    UIView *bar = [UIView new];
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    bar.backgroundColor = UIColor.clearColor;
    [self.view addSubview:bar];
    self.topBar = bar;

    UILayoutGuide *sg = self.view.safeAreaLayoutGuide;
    self.topBarTopConstraint = [bar.topAnchor constraintEqualToAnchor:sg.topAnchor constant:8];
    self.topBarHeightConstraint = [bar.heightAnchor constraintEqualToConstant:40];
    [NSLayoutConstraint activateConstraints:@[
        self.topBarTopConstraint,
        [bar.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:16],
        [bar.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-16],
        self.topBarHeightConstraint,
    ]];

    // Brand detached spatial-glass capsule
    MCGlassSurfaceView *brandPill = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemUltraThinMaterialDark
                                                                     cornerRadius:18];
    brandPill.translatesAutoresizingMaskIntoConstraints = NO;
    [brandPill setTintBackgroundColor:[UIColor colorWithRed:0.06 green:0.08 blue:0.12 alpha:0.48]];
    [brandPill setBorderColor:[UIColor colorWithWhite:1.0 alpha:0.18] width:0.75];

    UIImageView *emblem = [UIImageView new];
    emblem.translatesAutoresizingMaskIntoConstraints = NO;
    UIImage *brandImg = [UIImage imageNamed:@"AppIcon60x60@2x.png"];
    if (brandImg) {
        emblem.image = brandImg;
        emblem.contentMode = UIViewContentModeScaleAspectFill;
        emblem.clipsToBounds = YES;
        MCApplyContinuousRadius(emblem, 6);
        emblem.layer.borderWidth = 0.5;
        emblem.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;
        [NSLayoutConstraint activateConstraints:@[
            [emblem.widthAnchor constraintEqualToConstant:24],
            [emblem.heightAnchor constraintEqualToConstant:24],
        ]];
    } else {
        UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightSemibold];
        emblem.image = [[UIImage systemImageNamed:@"macwindow.on.rectangle" withConfiguration:symCfg]
            imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        emblem.tintColor = [UIColor colorWithRed:0.18 green:0.88 blue:0.81 alpha:1.0];
    }

    UILabel *appTitle = [UILabel new];
    appTitle.translatesAutoresizingMaskIntoConstraints = NO;
    appTitle.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightBold];
    appTitle.textColor = UIColor.whiteColor;
    appTitle.text = @"MachBox";

    [appTitle setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *brandRow = [[UIStackView alloc] initWithArrangedSubviews:@[emblem, appTitle]];
    brandRow.axis = UILayoutConstraintAxisHorizontal;
    brandRow.alignment = UIStackViewAlignmentCenter;
    brandRow.spacing = 7;
    brandRow.translatesAutoresizingMaskIntoConstraints = NO;
    [brandPill.contentContainer addSubview:brandRow];
    [NSLayoutConstraint activateConstraints:@[
        [brandRow.topAnchor constraintEqualToAnchor:brandPill.contentContainer.topAnchor constant:6],
        [brandRow.bottomAnchor constraintEqualToAnchor:brandPill.contentContainer.bottomAnchor constant:-6],
        [brandRow.leadingAnchor constraintEqualToAnchor:brandPill.contentContainer.leadingAnchor constant:7],
        [brandRow.trailingAnchor constraintEqualToAnchor:brandPill.contentContainer.trailingAnchor constant:-13],
    ]];

    MCStatusChipView *padChip = [[MCStatusChipView alloc] initWithDotColor:[UIColor systemGrayColor]
                                                                symbolName:@"gamecontroller"
                                                                      text:MCLoc(@"触控模式", @"Touch Mode")];
    [padChip setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [padChip addTapTarget:self action:@selector(openHapticsSettingsTab)];
    self.padTopChip = padChip;

    BOOL compactPhone = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone);
    UIStackView *leftGroup = [[UIStackView alloc] initWithArrangedSubviews:@[brandPill, padChip]];
    leftGroup.axis = UILayoutConstraintAxisHorizontal;
    leftGroup.alignment = UIStackViewAlignmentCenter;
    leftGroup.spacing = compactPhone ? 5 : 8;
    leftGroup.translatesAutoresizingMaskIntoConstraints = NO;

    // Right detached spatial-glass pills: ViewMode segmented capsule, Control Center, Tools, + Import
    MCGlassSurfaceView *modePill = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemUltraThinMaterialDark
                                                                    cornerRadius:18];
    modePill.translatesAutoresizingMaskIntoConstraints = NO;
    [modePill setTintBackgroundColor:[UIColor colorWithRed:0.06 green:0.08 blue:0.12 alpha:0.48]];
    [modePill setBorderColor:[UIColor colorWithWhite:1.0 alpha:0.18] width:0.75];
    self.viewModePill = modePill;

    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"画廊", @"Gallery"),
        MCLoc(@"网格", @"Grid"),
    ]];
    seg.translatesAutoresizingMaskIntoConstraints = NO;
    seg.selectedSegmentIndex = (self.viewMode == MCLibraryViewModeGrid) ? 1 : 0;
    seg.selectedSegmentTintColor = [UIColor colorWithWhite:1.0 alpha:0.20];
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.78 alpha:1.0],
                                  NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightMedium]}
                       forState:UIControlStateNormal];
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.whiteColor,
                                  NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold]}
                       forState:UIControlStateSelected];
    [seg addTarget:self action:@selector(viewModeChanged:) forControlEvents:UIControlEventValueChanged];
    [modePill.contentContainer addSubview:seg];
    [NSLayoutConstraint activateConstraints:@[
        [seg.topAnchor constraintEqualToAnchor:modePill.contentContainer.topAnchor constant:3],
        [seg.bottomAnchor constraintEqualToAnchor:modePill.contentContainer.bottomAnchor constant:-3],
        [seg.leadingAnchor constraintEqualToAnchor:modePill.contentContainer.leadingAnchor constant:3],
        [seg.trailingAnchor constraintEqualToAnchor:modePill.contentContainer.trailingAnchor constant:-3],
        [seg.widthAnchor constraintGreaterThanOrEqualToConstant:compactPhone ? 78 : 104],
    ]];
    self.viewModeSeg = seg;

    MCGlassButton *jitBtn = [MCGlassButton buttonWithTitle:@"⚡ JIT" symbolName:nil style:MCGlassButtonStyleGlass];
    [jitBtn addTarget:self action:@selector(openJitControlPanel) forControlEvents:UIControlEventTouchUpInside];
    self.jitTopBtn = jitBtn;

    MCGlassButton *gfxBtn = [MCGlassButton buttonWithTitle:(compactPhone ? MCLoc(@"控制", @"Ctrl") : MCLoc(@"控制中心", @"Control Center"))
                                                symbolName:(compactPhone ? nil : @"slider.horizontal.3")
                                                     style:MCGlassButtonStyleGlass];
    [gfxBtn addTarget:self action:@selector(openGraphicsSettings) forControlEvents:UIControlEventTouchUpInside];
    self.gfxTopBtn = gfxBtn;

    MCGlassButton *toolsBtn = [MCGlassButton buttonWithTitle:(compactPhone ? MCLoc(@"工具", @"Tools") : MCLoc(@"工具与存档", @"Tools"))
                                                  symbolName:(compactPhone ? nil : @"square.grid.2x2")
                                                       style:MCGlassButtonStyleGlass];
    [toolsBtn addTarget:self action:@selector(openQuickToolsMenu) forControlEvents:UIControlEventTouchUpInside];
    self.toolsTopBtn = toolsBtn;

    MCGlassButton *doctorBtn = [MCGlassButton buttonWithTitle:(compactPhone ? MCLoc(@"自检", @"Doctor") : MCLoc(@"一键自检", @"Doctor"))
                                                   symbolName:(compactPhone ? nil : @"wrench.and.screwdriver")
                                                        style:MCGlassButtonStyleGlass];
    [doctorBtn addTarget:self action:@selector(openRuntimeDoctor) forControlEvents:UIControlEventTouchUpInside];
    self.doctorTopBtn = doctorBtn;

    MCGlassButton *steamBtn = [MCGlassButton buttonWithTitle:(compactPhone ? @"Steam" : MCLoc(@"Steam 直装", @"Steam"))
                                                  symbolName:(compactPhone ? nil : @"arrow.down.circle.fill")
                                                       style:MCGlassButtonStylePrimary];
    [steamBtn addTarget:self action:@selector(openSteamStore) forControlEvents:UIControlEventTouchUpInside];
    self.steamTopBtn = steamBtn;

    MCGlassButton *friendsBtn = [MCGlassButton buttonWithTitle:(compactPhone ? MCLoc(@"好友", @"Friends") : MCLoc(@"👥 好友", @"👥 Friends"))
                                                     symbolName:nil
                                                          style:MCGlassButtonStyleGlass];
    [friendsBtn addTarget:self action:@selector(openSteamFriends) forControlEvents:UIControlEventTouchUpInside];
    self.friendsTopBtn = friendsBtn;

    MCGlassButton *impBtn = [MCGlassButton buttonWithTitle:(compactPhone ? MCLoc(@"导入", @"Import") : MCLoc(@"导入游戏", @"Import"))
                                                symbolName:@"plus"
                                                     style:MCGlassButtonStyleGlass];
    [impBtn addTarget:self action:@selector(pickGame) forControlEvents:UIControlEventTouchUpInside];
    self.importTopBtn = impBtn;

    for (UIView *tb in @[jitBtn, gfxBtn, toolsBtn, doctorBtn, steamBtn, friendsBtn, impBtn]) {
        [tb setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    }

    UIStackView *rightGroup = [[UIStackView alloc] initWithArrangedSubviews:@[modePill, jitBtn, gfxBtn, toolsBtn, doctorBtn, steamBtn, friendsBtn, impBtn]];
    rightGroup.axis = UILayoutConstraintAxisHorizontal;
    rightGroup.alignment = UIStackViewAlignmentCenter;
    rightGroup.spacing = compactPhone ? 4 : 6;
    rightGroup.translatesAutoresizingMaskIntoConstraints = NO;

    [bar addSubview:leftGroup];
    [bar addSubview:rightGroup];

    [NSLayoutConstraint activateConstraints:@[
        [leftGroup.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor],
        [leftGroup.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        [rightGroup.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor],
        [rightGroup.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        [rightGroup.leadingAnchor constraintGreaterThanOrEqualToAnchor:leftGroup.trailingAnchor constant:10],
        [modePill.heightAnchor constraintEqualToConstant:34],
        [jitBtn.heightAnchor constraintEqualToConstant:34],
        [gfxBtn.heightAnchor constraintEqualToConstant:34],
        [toolsBtn.heightAnchor constraintEqualToConstant:34],
        [doctorBtn.heightAnchor constraintEqualToConstant:34],
        [steamBtn.heightAnchor constraintEqualToConstant:34],
        [friendsBtn.heightAnchor constraintEqualToConstant:34],
        [impBtn.heightAnchor constraintEqualToConstant:34],
    ]];
}

- (void)setupCollectionView {
    // Shelf header strip (library count + missing cert chip + gamepad/keyboard hints)
    UIView *shHdr = [UIView new];
    shHdr.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:shHdr];
    self.shelfHeaderView = shHdr;

    UILabel *cntLbl = [UILabel new];
    cntLbl.translatesAutoresizingMaskIntoConstraints = NO;
    cntLbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    cntLbl.textColor = [UIColor colorWithWhite:0.86 alpha:0.82];
    cntLbl.text = MCLoc(@"我的原生游戏库 (0)", @"My Native Library (0)");
    self.shelfCountLabel = cntLbl;

    MCStatusChipView *certChip = [[MCStatusChipView alloc] initWithDotColor:[UIColor systemOrangeColor] symbolName:@"key.fill" text:MCLoc(@"导入 .p12 证书", @"Import .p12 Cert")];
    [certChip setTintedAccent:[UIColor systemOrangeColor]];
    [certChip addTapTarget:self action:@selector(pickCert)];
    self.dockCertChip = certChip;

    UIStackView *leftShelfInfo = [[UIStackView alloc] initWithArrangedSubviews:@[cntLbl, certChip]];
    leftShelfInfo.axis = UILayoutConstraintAxisHorizontal;
    leftShelfInfo.alignment = UIStackViewAlignmentCenter;
    leftShelfInfo.spacing = 10;
    leftShelfInfo.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *hintLbl = [UILabel new];
    hintLbl.translatesAutoresizingMaskIntoConstraints = NO;
    hintLbl.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];
    hintLbl.textColor = [UIColor colorWithWhite:0.78 alpha:0.70];
    hintLbl.textAlignment = NSTextAlignmentRight;
    hintLbl.lineBreakMode = NSLineBreakByTruncatingHead;
    [hintLbl setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    hintLbl.text = MCLoc(@"←→ 选游 · ↑↓ 切区 · Enter 启动 · G 控制中心 · X 工具",
                         @"←→ Select · ↑↓ Zone · Enter Launch · G Control Center · X Tools");
    self.dockHintLabel = hintLbl;

    [shHdr addSubview:leftShelfInfo];
    [shHdr addSubview:hintLbl];
    [NSLayoutConstraint activateConstraints:@[
        [leftShelfInfo.leadingAnchor constraintEqualToAnchor:shHdr.leadingAnchor],
        [leftShelfInfo.centerYAnchor constraintEqualToAnchor:shHdr.centerYAnchor],
        [hintLbl.trailingAnchor constraintEqualToAnchor:shHdr.trailingAnchor],
        [hintLbl.centerYAnchor constraintEqualToAnchor:shHdr.centerYAnchor],
        [hintLbl.leadingAnchor constraintGreaterThanOrEqualToAnchor:leftShelfInfo.trailingAnchor constant:12],
        [shHdr.heightAnchor constraintEqualToConstant:24],
    ]];

    UICollectionViewFlowLayout *fl = [UICollectionViewFlowLayout new];
    fl.scrollDirection = UICollectionViewScrollDirectionHorizontal;
    fl.minimumLineSpacing = 14;
    fl.minimumInteritemSpacing = 14;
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
    self.carouselHeightConstraint = [cv.heightAnchor constraintEqualToConstant:168];
    self.carouselHeightConstraint.priority = 999;
    self.shelfHeaderGridTopConstraint = [shHdr.topAnchor constraintEqualToAnchor:self.topBar.bottomAnchor constant:10];
    self.cvBottomConstraint = [cv.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor constant:-2];

    [NSLayoutConstraint activateConstraints:@[
        [shHdr.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:20],
        [shHdr.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-20],
        [cv.topAnchor constraintEqualToAnchor:shHdr.bottomAnchor constant:4],
        [cv.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor],
        [cv.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor],
        self.cvBottomConstraint,
    ]];
}

- (UIView *)makeEngineMetricRowWithTitle:(NSString *)title titleLabelOut:(UILabel * __strong *)outTitle valueLabelOut:(UILabel * __strong *)outLbl {
    UILabel *k = [UILabel new];
    k.text = title;
    k.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    k.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    [k setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [k setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    if (outTitle) *outTitle = k;

    UILabel *v = [UILabel new];
    v.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightSemibold];
    v.textColor = [UIColor colorWithWhite:0.95 alpha:1.0];
    v.textAlignment = NSTextAlignmentRight;
    v.lineBreakMode = NSLineBreakByTruncatingTail;
    v.adjustsFontSizeToFitWidth = YES;
    v.minimumScaleFactor = 0.82;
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
    self.heroGuideTopConstraint = [heroGuide.topAnchor constraintEqualToAnchor:self.topBar.bottomAnchor constant:6];
    self.heroGuideBottomConstraint = [heroGuide.bottomAnchor constraintEqualToAnchor:self.shelfHeaderView.topAnchor constant:-4];
    [NSLayoutConstraint activateConstraints:@[
        self.heroGuideTopConstraint,
        self.heroGuideBottomConstraint,
        [heroGuide.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:22],
        [heroGuide.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-22],
    ]];

    UIView *stage = [UIView new];
    stage.translatesAutoresizingMaskIntoConstraints = NO;
    stage.clipsToBounds = NO;
    [self.view addSubview:stage];
    self.heroStage = stage;

    UIView *iconFrame = [UIView new];
    iconFrame.translatesAutoresizingMaskIntoConstraints = NO;
    iconFrame.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.13 alpha:0.96];
    MCApplyContinuousRadius(iconFrame, 16);
    iconFrame.layer.borderWidth = 1.0;
    iconFrame.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.20].CGColor;
    iconFrame.layer.shadowColor = UIColor.blackColor.CGColor;
    iconFrame.layer.shadowOpacity = 0.50;
    iconFrame.layer.shadowRadius = 18;
    iconFrame.layer.shadowOffset = CGSizeMake(0, 10);
    self.heroIconFrame = iconFrame;

    UIImageView *iconIv = [UIImageView new];
    iconIv.translatesAutoresizingMaskIntoConstraints = NO;
    iconIv.contentMode = UIViewContentModeScaleAspectFit;
    iconIv.clipsToBounds = YES;
    MCApplyContinuousRadius(iconIv, 12);
    [iconFrame addSubview:iconIv];
    self.heroIconView = iconIv;

    self.heroSquareIconInsets = @[
        [iconIv.topAnchor constraintEqualToAnchor:iconFrame.topAnchor constant:8],
        [iconIv.bottomAnchor constraintEqualToAnchor:iconFrame.bottomAnchor constant:-8],
        [iconIv.leadingAnchor constraintEqualToAnchor:iconFrame.leadingAnchor constant:8],
        [iconIv.trailingAnchor constraintEqualToAnchor:iconFrame.trailingAnchor constant:-8],
    ];
    self.heroWideIconInsets = @[
        [iconIv.topAnchor constraintEqualToAnchor:iconFrame.topAnchor],
        [iconIv.bottomAnchor constraintEqualToAnchor:iconFrame.bottomAnchor],
        [iconIv.leadingAnchor constraintEqualToAnchor:iconFrame.leadingAnchor],
        [iconIv.trailingAnchor constraintEqualToAnchor:iconFrame.trailingAnchor],
    ];
    [NSLayoutConstraint activateConstraints:self.heroSquareIconInsets];

    self.heroIconWidthConstraint = [iconFrame.widthAnchor constraintEqualToConstant:64];
    self.heroIconHeightConstraint = [iconFrame.heightAnchor constraintEqualToConstant:64];
    [NSLayoutConstraint activateConstraints:@[self.heroIconWidthConstraint, self.heroIconHeightConstraint]];

    UIImageView *logoIv = [UIImageView new];
    logoIv.translatesAutoresizingMaskIntoConstraints = NO;
    logoIv.contentMode = UIViewContentModeScaleAspectFit;
    logoIv.layer.shadowColor = UIColor.blackColor.CGColor;
    logoIv.layer.shadowOpacity = 0.72;
    logoIv.layer.shadowRadius = 16;
    logoIv.layer.shadowOffset = CGSizeMake(0, 6);
    logoIv.hidden = YES;
    self.heroLogoImageView = logoIv;
    self.heroLogoWidthConstraint = [logoIv.widthAnchor constraintLessThanOrEqualToConstant:280];
    self.heroLogoHeightConstraint = [logoIv.heightAnchor constraintLessThanOrEqualToConstant:68];
    [NSLayoutConstraint activateConstraints:@[self.heroLogoWidthConstraint, self.heroLogoHeightConstraint]];

    UILabel *titleLbl = [UILabel new];
    titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
    titleLbl.font = [UIFont systemFontOfSize:32 weight:UIFontWeightBold];
    titleLbl.textColor = UIColor.whiteColor;
    titleLbl.numberOfLines = 1;
    titleLbl.adjustsFontSizeToFitWidth = YES;
    titleLbl.minimumScaleFactor = 0.68;
    titleLbl.lineBreakMode = NSLineBreakByTruncatingTail;
    titleLbl.layer.shadowColor = UIColor.blackColor.CGColor;
    titleLbl.layer.shadowOpacity = 0.72;
    titleLbl.layer.shadowRadius = 10;
    titleLbl.layer.shadowOffset = CGSizeMake(0, 3);
    self.heroTitleLabel = titleLbl;

    MCStatusChipView *stChip = [[MCStatusChipView alloc] initWithDotColor:[UIColor systemGreenColor] symbolName:nil text:MCLoc(@"就绪", @"Ready")];
    MCStatusChipView *metaChip = [[MCStatusChipView alloc] initWithDotColor:nil symbolName:@"cpu" text:@"ARM64"];
    MCStatusChipView *enhChip = [[MCStatusChipView alloc] initWithDotColor:nil symbolName:@"sparkles" text:@"MetalFX · Auto HDR"];
    MCStatusChipView *armBadgeChip = [[MCStatusChipView alloc] initWithDotColor:[UIColor colorWithRed:0.24 green:0.90 blue:0.62 alpha:1.0]
                                                                     symbolName:nil
                                                                           text:MCLoc(@"ARM64 原生换壳 · 免JIT", @"ARM64 Native · Zero-JIT")];
    armBadgeChip.accessibilityIdentifier = @"launcher_arm_native_badge";
    armBadgeChip.hidden = YES;
    self.heroStatusChip = stChip;
    self.heroMetaChip = metaChip;
    self.heroEnhancerChip = enhChip;
    self.heroArmNativeBadgeChip = armBadgeChip;

    UIStackView *chipRow = [[UIStackView alloc] initWithArrangedSubviews:@[stChip, armBadgeChip, metaChip, enhChip]];
    chipRow.axis = UILayoutConstraintAxisHorizontal;
    chipRow.alignment = UIStackViewAlignmentCenter;
    chipRow.spacing = 7;

    MCGlassButton *playBtn = [MCGlassButton buttonWithTitle:MCLoc(@"立即启动", @"Play Now") symbolName:@"play.fill" style:MCGlassButtonStylePrimary];
    [playBtn addTarget:self action:@selector(launchSelectedGame) forControlEvents:UIControlEventTouchUpInside];
    self.heroPlayBtn = playBtn;

    MCGlassButton *gBtn = [MCGlassButton buttonWithTitle:MCLoc(@"控制中心预设", @"Control Center") symbolName:@"slider.horizontal.3" style:MCGlassButtonStyleGlass];
    [gBtn addTarget:self action:@selector(openSelectedGameControlCenter) forControlEvents:UIControlEventTouchUpInside];
    self.heroGfxBtn = gBtn;

    MCGlassButton *moreBtn = [MCGlassButton buttonWithTitle:MCLoc(@"更多", @"More") symbolName:@"ellipsis" style:MCGlassButtonStyleGlass];
    [moreBtn addTarget:self action:@selector(openSelectedGameMenu) forControlEvents:UIControlEventTouchUpInside];
    self.heroMoreBtn = moreBtn;

    UIStackView *ctaRow = [[UIStackView alloc] initWithArrangedSubviews:@[playBtn, gBtn, moreBtn]];
    ctaRow.axis = UILayoutConstraintAxisHorizontal;
    ctaRow.alignment = UIStackViewAlignmentCenter;
    ctaRow.spacing = 9;

    UIStackView *heroInfoCol = [[UIStackView alloc] initWithArrangedSubviews:@[logoIv, titleLbl, chipRow, ctaRow]];
    heroInfoCol.axis = UILayoutConstraintAxisVertical;
    heroInfoCol.alignment = UIStackViewAlignmentLeading;
    heroInfoCol.spacing = 8;
    self.heroInfoStack = heroInfoCol;

    UIStackView *leftWrap = [[UIStackView alloc] initWithArrangedSubviews:@[iconFrame, heroInfoCol]];
    leftWrap.axis = UILayoutConstraintAxisHorizontal;
    leftWrap.alignment = UIStackViewAlignmentBottom;
    leftWrap.spacing = 16;
    self.heroLeftWrap = leftWrap;

    // Right column: compact Spatial Cinema Telemetry Card
    MCGlassSurfaceView *engCard = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemUltraThinMaterialDark
                                                                   cornerRadius:18];
    engCard.translatesAutoresizingMaskIntoConstraints = NO;
    [engCard setTintBackgroundColor:[UIColor colorWithRed:0.055 green:0.075 blue:0.11 alpha:0.54]];
    [engCard setBorderColor:[UIColor colorWithWhite:1.0 alpha:0.17] width:0.75];
    self.engineCardWidthConstraint = [engCard.widthAnchor constraintEqualToConstant:264];
    self.engineCardWidthConstraint.active = YES;
    UITapGestureRecognizer *engTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(openSelectedGameControlCenter)];
    [engCard addGestureRecognizer:engTap];
    self.engineSummaryCard = engCard;

    UILabel *engHdr = [UILabel new];
    engHdr.text = MCLoc(@"图形与声学画像", @"Engine Profile");
    engHdr.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightBold];
    engHdr.textColor = [UIColor colorWithRed:0.18 green:0.88 blue:0.81 alpha:1.0];
    self.engHdrLabel = engHdr;

    UILabel *engVer = [UILabel new];
    engVer.text = [NSString stringWithFormat:@"v%@", MCCurrentAppVersion()];
    engVer.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightSemibold];
    engVer.textColor = [UIColor colorWithRed:0.18 green:0.88 blue:0.81 alpha:0.92];
    engVer.textAlignment = NSTextAlignmentRight;
    self.engVersionLabel = engVer;

    UIStackView *engTopRow = [[UIStackView alloc] initWithArrangedSubviews:@[engHdr, engVer]];
    engTopRow.axis = UILayoutConstraintAxisHorizontal;
    engTopRow.alignment = UIStackViewAlignmentCenter;
    engTopRow.spacing = 6;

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

    UIStackView *engRows = [[UIStackView alloc] initWithArrangedSubviews:@[engTopRow, r1, r2, rHdr, rMir, r3]];
    engRows.axis = UILayoutConstraintAxisVertical;
    engRows.spacing = 4;
    engRows.translatesAutoresizingMaskIntoConstraints = NO;
    [engCard.contentContainer addSubview:engRows];
    [NSLayoutConstraint activateConstraints:@[
        [engRows.topAnchor constraintEqualToAnchor:engCard.contentContainer.topAnchor constant:10],
        [engRows.bottomAnchor constraintEqualToAnchor:engCard.contentContainer.bottomAnchor constant:-10],
        [engRows.leadingAnchor constraintEqualToAnchor:engCard.contentContainer.leadingAnchor constant:13],
        [engRows.trailingAnchor constraintEqualToAnchor:engCard.contentContainer.trailingAnchor constant:-13],
    ]];

    // Persistent Steam Cloud Status Bar (only shown when selected game has steam_app_id)
    MCGlassSurfaceView *cloudBar = [[MCGlassSurfaceView alloc] initWithBlurStyle:UIBlurEffectStyleSystemUltraThinMaterialDark
                                                                    cornerRadius:14];
    cloudBar.translatesAutoresizingMaskIntoConstraints = NO;
    cloudBar.accessibilityIdentifier = @"launcher_steam_cloud_status_bar";
    [cloudBar setTintBackgroundColor:[UIColor colorWithRed:0.055 green:0.085 blue:0.125 alpha:0.72]];
    [cloudBar setBorderColor:[UIColor colorWithRed:0.32 green:0.78 blue:0.96 alpha:0.30] width:0.75];
    cloudBar.hidden = YES;

    UIImageView *cIcon = [UIImageView new];
    UIImageSymbolConfiguration *cSymCfg = [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightSemibold];
    cIcon.image = [[UIImage systemImageNamed:@"cloud.fill" withConfiguration:cSymCfg]
        imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    cIcon.tintColor = [UIColor colorWithRed:0.42 green:0.84 blue:1.0 alpha:1.0];
    cIcon.contentMode = UIViewContentModeScaleAspectFit;
    [cIcon setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [cIcon setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [cIcon.widthAnchor constraintEqualToConstant:16].active = YES;
    [cIcon.heightAnchor constraintEqualToConstant:16].active = YES;
    self.cloudStatusIcon = cIcon;

    UILabel *cLbl = [UILabel new];
    cLbl.accessibilityIdentifier = @"launcher_steam_cloud_status_label";
    cLbl.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
    cLbl.textColor = [UIColor colorWithWhite:0.94 alpha:1.0];
    cLbl.numberOfLines = 2;
    cLbl.adjustsFontSizeToFitWidth = YES;
    cLbl.minimumScaleFactor = 0.70;
    cLbl.lineBreakMode = NSLineBreakByTruncatingTail;
    cLbl.text = MCLoc(@"Steam 云存档：检查中...", @"Steam Cloud: Checking...");
    self.cloudStatusLabel = cLbl;

    UIActivityIndicatorView *cSpin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    cSpin.transform = CGAffineTransformMakeScale(0.72, 0.72);
    cSpin.color = [UIColor colorWithRed:0.46 green:0.90 blue:1.0 alpha:1.0];
    cSpin.hidesWhenStopped = YES;
    self.cloudSyncSpinner = cSpin;

    UIStackView *cTopRow = [[UIStackView alloc] initWithArrangedSubviews:@[cIcon, cLbl, cSpin]];
    cTopRow.axis = UILayoutConstraintAxisHorizontal;
    cTopRow.alignment = UIStackViewAlignmentCenter;
    cTopRow.spacing = 6;

    UIButton *cSyncBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    cSyncBtn.accessibilityIdentifier = @"launcher_steam_cloud_sync_btn";
    [cSyncBtn setTitle:MCLoc(@"立即同步", @"Sync Now") forState:UIControlStateNormal];
    [cSyncBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    cSyncBtn.backgroundColor = [UIColor colorWithRed:0.15 green:0.40 blue:0.60 alpha:0.92];
    cSyncBtn.layer.cornerRadius = 8;
    cSyncBtn.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    cSyncBtn.titleLabel.adjustsFontSizeToFitWidth = YES;
    cSyncBtn.titleLabel.minimumScaleFactor = 0.75;
    [cSyncBtn.heightAnchor constraintEqualToConstant:26].active = YES;
    [cSyncBtn addTarget:self action:@selector(syncCloudNowForSelectedGame) forControlEvents:UIControlEventTouchUpInside];
    self.cloudSyncNowBtn = cSyncBtn;

    UIButton *cListBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    cListBtn.accessibilityIdentifier = @"launcher_steam_cloud_manifest_btn";
    [cListBtn setTitle:MCLoc(@"云端清单", @"Cloud List") forState:UIControlStateNormal];
    [cListBtn setTitleColor:[UIColor colorWithWhite:0.94 alpha:1.0] forState:UIControlStateNormal];
    cListBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.13];
    cListBtn.layer.cornerRadius = 8;
    cListBtn.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    cListBtn.titleLabel.adjustsFontSizeToFitWidth = YES;
    cListBtn.titleLabel.minimumScaleFactor = 0.75;
    [cListBtn.heightAnchor constraintEqualToConstant:26].active = YES;
    [cListBtn addTarget:self action:@selector(openCloudManifestForSelectedGame) forControlEvents:UIControlEventTouchUpInside];
    self.cloudManifestBtn = cListBtn;

    UIStackView *cBtnRow = [[UIStackView alloc] initWithArrangedSubviews:@[cSyncBtn, cListBtn]];
    cBtnRow.axis = UILayoutConstraintAxisHorizontal;
    cBtnRow.distribution = UIStackViewDistributionFillEqually;
    cBtnRow.spacing = 7;

    UIStackView *cCol = [[UIStackView alloc] initWithArrangedSubviews:@[cTopRow, cBtnRow]];
    cCol.axis = UILayoutConstraintAxisVertical;
    cCol.spacing = 6;
    cCol.translatesAutoresizingMaskIntoConstraints = NO;
    [cloudBar.contentContainer addSubview:cCol];
    [NSLayoutConstraint activateConstraints:@[
        [cCol.topAnchor constraintEqualToAnchor:cloudBar.contentContainer.topAnchor constant:8],
        [cCol.bottomAnchor constraintEqualToAnchor:cloudBar.contentContainer.bottomAnchor constant:-8],
        [cCol.leadingAnchor constraintEqualToAnchor:cloudBar.contentContainer.leadingAnchor constant:10],
        [cCol.trailingAnchor constraintEqualToAnchor:cloudBar.contentContainer.trailingAnchor constant:-10],
    ]];
    self.steamCloudStatusBar = cloudBar;

    UIStackView *rightCol = [[UIStackView alloc] initWithArrangedSubviews:@[engCard, cloudBar]];
    rightCol.axis = UILayoutConstraintAxisVertical;
    rightCol.alignment = UIStackViewAlignmentFill;
    rightCol.spacing = 8;
    self.rightDetailColumn = rightCol;

    UIStackView *outerStack = [[UIStackView alloc] initWithArrangedSubviews:@[leftWrap, rightCol]];
    outerStack.axis = UILayoutConstraintAxisHorizontal;
    outerStack.alignment = UIStackViewAlignmentBottom;
    outerStack.distribution = UIStackViewDistributionFill;
    outerStack.spacing = 20;
    outerStack.translatesAutoresizingMaskIntoConstraints = NO;
    [stage addSubview:outerStack];
    self.heroOuterStack = outerStack;

    NSLayoutConstraint *stageBottom = [stage.bottomAnchor constraintEqualToAnchor:heroGuide.bottomAnchor constant:-4];
    stageBottom.priority = 750;
    NSLayoutConstraint *playH = [playBtn.heightAnchor constraintEqualToConstant:38];
    NSLayoutConstraint *gH = [gBtn.heightAnchor constraintEqualToConstant:38];
    NSLayoutConstraint *moreH = [moreBtn.heightAnchor constraintEqualToConstant:38];
    self.heroBtnHeightConstraints = @[playH, gH, moreH];
    [NSLayoutConstraint activateConstraints:@[
        [stage.leadingAnchor constraintEqualToAnchor:heroGuide.leadingAnchor],
        [stage.trailingAnchor constraintEqualToAnchor:heroGuide.trailingAnchor],
        [stage.topAnchor constraintGreaterThanOrEqualToAnchor:heroGuide.topAnchor],
        [stage.bottomAnchor constraintLessThanOrEqualToAnchor:heroGuide.bottomAnchor],
        stageBottom,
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
    t.text = MCLoc(@"欢迎使用 MachBox", @"Welcome to MachBox");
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
        [card.bottomAnchor constraintLessThanOrEqualToAnchor:self.shelfHeaderView.topAnchor constant:-10],
        [card.widthAnchor constraintLessThanOrEqualToConstant:460],
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.heroSpaceGuide.leadingAnchor],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:self.heroSpaceGuide.trailingAnchor],
    ]];
}

#pragma mark - Layout & View Mode

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.backdropBaseLayer.frame = self.view.bounds;
    self.scrimHorizontalLayer.frame = self.view.bounds;
    self.scrimVerticalLayer.frame = self.view.bounds;
    self.glowPrimaryLayer.frame = self.view.bounds;

    CGSize boundsSz = self.view.bounds.size;
    CGSize safeSz = self.view.safeAreaLayoutGuide.layoutFrame.size;
    if (safeSz.width < 100.0 || safeSz.height < 100.0) safeSz = boundsSz;

    BOOL phoneLandscape = (safeSz.height < 500.0);
    BOOL compactH = (safeSz.height < 680.0);
    BOOL compactW = (safeSz.width < 700.0);
    BOOL compactTitles = (safeSz.width > 1.0 && safeSz.width < 880.0);

    self.topBarTopConstraint.constant = phoneLandscape ? 6.0 : 10.0;
    self.topBarHeightConstraint.constant = phoneLandscape ? 36.0 : 42.0;
    self.heroGuideTopConstraint.constant = phoneLandscape ? 6.0 : 12.0;
    self.heroGuideBottomConstraint.constant = phoneLandscape ? -2.0 : -6.0;
    self.cvBottomConstraint.constant = phoneLandscape ? -2.0 : -8.0;

    [self.gfxTopBtn setTitleText:(compactW ? nil : (compactTitles ? MCLoc(@"控制", @"Ctrl") : MCLoc(@"控制中心", @"Control Center")))
                        symbolName:(compactTitles && !compactW ? nil : @"slider.horizontal.3")];
    [self.toolsTopBtn setTitleText:(compactW ? nil : (compactTitles ? MCLoc(@"工具", @"Tools") : MCLoc(@"工具与存档", @"Tools")))
                          symbolName:(compactTitles && !compactW ? nil : @"square.grid.2x2")];
    [self.doctorTopBtn setTitleText:(compactW ? nil : (compactTitles ? MCLoc(@"自检", @"Doctor") : MCLoc(@"一键自检", @"Doctor")))
                           symbolName:(compactTitles && !compactW ? nil : @"wrench.and.screwdriver")];
    [self.steamTopBtn setTitleText:(compactTitles ? @"Steam" : MCLoc(@"Steam 直装", @"Steam"))
                          symbolName:(compactTitles ? nil : @"arrow.down.circle.fill")];
    [self.importTopBtn setTitleText:(safeSz.width < 940.0 ? nil : MCLoc(@"导入游戏", @"Import")) symbolName:@"plus"];
    self.padTopChip.hidden = compactW || (safeSz.width < 680.0);
    self.dockHintLabel.hidden = (safeSz.width < 680.0);
    self.dockHintLabel.font = [UIFont systemFontOfSize:(phoneLandscape ? 10.5 : 11.5) weight:UIFontWeightMedium];

    // Show Spatial Telemetry Card on iPhone Air landscape (~794x399) and iPad cleanly
    self.engineSummaryCard.hidden = (safeSz.width < 700.0 || safeSz.height < 330.0);
    self.engineCardWidthConstraint.constant = phoneLandscape ? 284.0 : 306.0;
    self.shelfHeaderView.hidden = phoneLandscape && (self.viewMode == MCLibraryViewModeCarousel) && (self.games.count == 0) && self.hasCert;
    self.collectionView.hidden = phoneLandscape && (self.viewMode == MCLibraryViewModeCarousel) && (self.games.count == 0);

    CGFloat iconSide = phoneLandscape ? 54.0 : 68.0;
    self.heroIconWidthConstraint.constant = iconSide;
    self.heroIconHeightConstraint.constant = iconSide;
    MCApplyContinuousRadius(self.heroIconFrame, phoneLandscape ? 14.0 : 18.0);
    self.heroLogoWidthConstraint.constant = phoneLandscape ? 250.0 : 340.0;
    self.heroLogoHeightConstraint.constant = phoneLandscape ? 62.0 : 96.0;
    self.heroTitleLabel.font = [UIFont systemFontOfSize:(phoneLandscape ? 24.0 : (compactH ? 28.0 : 36.0)) weight:UIFontWeightBold];
    self.heroInfoStack.spacing = phoneLandscape ? 6.0 : 10.0;
    self.heroLeftWrap.spacing = phoneLandscape ? 12.0 : 16.0;
    self.heroEnhancerChip.hidden = (safeSz.width < 880.0);

    CGFloat btnH = phoneLandscape ? 34.0 : 40.0;
    for (NSLayoutConstraint *hc in self.heroBtnHeightConstraints) {
        hc.constant = btnH;
    }

    if (!CGSizeEqualToSize(self.lastLayoutSize, boundsSz) || !CGSizeEqualToSize(self.lastSafeLayoutSize, safeSz)) {
        self.lastLayoutSize = boundsSz;
        self.lastSafeLayoutSize = safeSz;
        [self updateCollectionLayoutMetrics];
        if (!self.needsDeferredCollectionRefresh) {
            self.needsDeferredCollectionRefresh = YES;
            __weak typeof(self) weakSelf = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) ss = weakSelf;
                if (!ss) return;
                ss.needsDeferredCollectionRefresh = NO;
                [ss applyViewModeLayoutAnimated:NO];
                [ss.collectionView reloadData];
                [ss.collectionView layoutIfNeeded];
                [ss refreshAllFocusRingsAnimated:NO];
            });
        }
    }
}

- (void)updateCollectionLayoutMetrics {
    CGSize safeSz = self.view.safeAreaLayoutGuide.layoutFrame.size;
    if (safeSz.width < 100.0 || safeSz.height < 100.0) safeSz = self.view.bounds.size;

    BOOL phoneLandscape = (safeSz.height < 500.0);
    BOOL compactH = (safeSz.height < 680.0);

    if (self.viewMode == MCLibraryViewModeCarousel) {
        CGFloat insetV = phoneLandscape ? 6.0 : 8.0;
        CGFloat insetH = phoneLandscape ? 20.0 : 24.0;
        CGFloat cardH;
        if (phoneLandscape) {
            CGFloat maxAvail = MAX(108.0, floor(safeSz.height * 0.32));
            cardH = MAX(106.0, MIN(132.0, maxAvail));
        } else {
            cardH = compactH ? 168.0 : 196.0;
        }
        CGFloat cardW = floor(cardH * 0.69); // true Steam 2:3 cinema poster proportion
        if (phoneLandscape && cardW < 124.0) {
            cardW = 124.0;
        }
        self.carouselHeightConstraint.constant = cardH + 2.0 * insetV;
        self.flowLayout.scrollDirection = UICollectionViewScrollDirectionHorizontal;
        self.flowLayout.itemSize = CGSizeMake(cardW, cardH);
        self.flowLayout.minimumLineSpacing = phoneLandscape ? 12.0 : 16.0;
        self.flowLayout.sectionInset = UIEdgeInsetsMake(insetV, insetH, insetV, insetH);
        self.collectionView.alwaysBounceHorizontal = YES;
        self.collectionView.alwaysBounceVertical = NO;
    } else {
        CGFloat availW = MAX(260.0, safeSz.width - 40.0);
        NSInteger cols = (availW >= 1020.0) ? 6 : ((availW >= 740.0) ? 5 : ((availW >= 520.0) ? 4 : 2));
        self.gridColumnCount = cols;
        CGFloat gap = phoneLandscape ? 12.0 : 16.0;
        CGFloat cardW = floor((availW - gap * (CGFloat)(cols - 1)) / (CGFloat)cols);
        CGFloat cardH = floor(cardW * 1.36);
        self.flowLayout.scrollDirection = UICollectionViewScrollDirectionVertical;
        self.flowLayout.itemSize = CGSizeMake(cardW, cardH);
        self.flowLayout.minimumLineSpacing = gap;
        self.flowLayout.minimumInteritemSpacing = gap;
        self.flowLayout.sectionInset = UIEdgeInsetsMake(8, 20, 18, 20);
        self.collectionView.alwaysBounceHorizontal = NO;
        self.collectionView.alwaysBounceVertical = YES;
    }
    [self.flowLayout invalidateLayout];
}

- (void)applyViewModeLayoutAnimated:(BOOL)animated {
    BOOL isGrid = (self.viewMode == MCLibraryViewModeGrid);
    self.carouselHeightConstraint.active = !isGrid;
    self.shelfHeaderGridTopConstraint.active = isGrid;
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
    [self refreshTopBarJitPill];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[MCGamepadNavigator shared] popTarget:self];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    UIApplication.sharedApplication.idleTimerDisabled = YES;
    [self becomeFirstResponder];

    const char *suppressBootEnv = getenv("MC_SUPPRESS_BOOT_ALERTS");
    BOOL suppressBootAlerts = (suppressBootEnv && suppressBootEnv[0] == '1');

    static BOOL bootGuardsShown;
    if (!bootGuardsShown) {
        bootGuardsShown = YES;
        BOOL expired = gBootTicketExpired;
        gBootTicketExpired = false;
        if (suppressBootAlerts) {
            machbox_blackbox_clear(MCBootHome().fileSystemRepresentation);
        } else {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (expired) {
                    MCPresentExpiredTicketAlertIfNeededOnVC(self, YES);
                } else if (gBootMode == BOOT_MODE_LAUNCHER) {
                    MCPresentBlackboxDiagnosisIfNeededOnVC(self, MCBootHome().fileSystemRepresentation);
                }
            });
        }
    }

    NSString *errFile = MCLastErrorPath();
    if ([NSFileManager.defaultManager fileExistsAtPath:errFile]) {
        NSString *msg = [NSString stringWithContentsOfFile:errFile encoding:NSUTF8StringEncoding error:nil];
        [NSFileManager.defaultManager removeItemAtPath:errFile error:nil];
        if (msg.length && !suppressBootAlerts) {
            [self showAlert:MCLoc(@"上次冷启动失败", @"Previous Cold-Boot Failed") message:msg];
        }
    }

    static BOOL steamSuiteSelftestRan;
    if (!steamSuiteSelftestRan && getenv("MC_STEAM_SUITE_SELFTEST")) {
        steamSuiteSelftestRan = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self runSteamSuiteSelftestAndShots];
        });
    }

    static BOOL liveE2ERan;
    const char *liveE2EEnv = getenv("MC_LIVE_E2E_ACTION");
    if (!liveE2ERan && liveE2EEnv && liveE2EEnv[0]) {
        liveE2ERan = YES;
        NSString *action = @(liveE2EEnv);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self runLiveE2EAction:action];
        });
    }

    static BOOL umAuditRan;
    const char *umAuditEnv = getenv("MC_USERMODE_AUDIT_SCENARIO");
    if (!umAuditRan && umAuditEnv && umAuditEnv[0]) {
        umAuditRan = YES;
        NSString *scenario = @(umAuditEnv);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [MCUserModeAuditor runScenario:scenario onLauncher:self];
        });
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
        if (tabIdx < 0 || tabIdx > 3) tabIdx = 0;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self openGraphicsSettingsAtTab:tabIdx];
        });
    }

    static BOOL autoSteamInstallOpened;
    const char *autoSteamInstallEnv = getenv("MC_STEAM_AUTO_INSTALL_APPID");
    if (autoSteamInstallEnv && autoSteamInstallEnv[0] && !autoSteamInstallOpened) {
        autoSteamInstallOpened = YES;
        UIApplication.sharedApplication.idleTimerDisabled = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self openSteamStore];
        });
    }

    static BOOL autoUpdateChecked;
    if (!autoUpdateChecked) {
        autoUpdateChecked = YES;
        MCCheckUpdatesAsync(NO, nil);
    }

    [self reloadLibrary];

    static BOOL idleAotChecked;
    if (!idleAotChecked && gBootMode == BOOT_MODE_LAUNCHER) {
        idleAotChecked = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [[MCAotOptimizer shared] startIdleOptimizationForGamesDir:MCGamesDir() appSupportDir:MCAppSupportDir()];
        });
        const char *hapSelfTest = getenv("MC_HAPTICS_SELF_TEST");
        if (hapSelfTest && hapSelfTest[0] == '1') {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [[MCControllerHaptics shared] playStereoTestSequence];
            });
        }
    }

    static BOOL vpadPreviewed;
    const char *vpadPreviewEnv = getenv("MC_PREVIEW_VPAD");
    if (vpadPreviewEnv && vpadPreviewEnv[0] && !vpadPreviewed) {
        vpadPreviewed = YES;
        ShimPreviewVirtualPadInView(self.view, @(vpadPreviewEnv));
    }

    static BOOL overlayPreviewed;
    const char *ovPreviewEnv = getenv("MC_PREVIEW_OVERLAY");
    if (ovPreviewEnv && ovPreviewEnv[0] == '1' && !overlayPreviewed) {
        overlayPreviewed = YES;
        ShimPreviewOverlayInView(self.view);
    }

    static BOOL saveVaultPreviewed;
    const char *svPreviewEnv = getenv("MC_PREVIEW_SAVE_VAULT");
    if (svPreviewEnv && svPreviewEnv[0] && !saveVaultPreviewed) {
        saveVaultPreviewed = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self openSaveVaultForSelectedGame];
        });
    }

    static BOOL probeRan;
    const char *probeChEnv = getenv("MC_SURROUND_PROBE_CHANNELS");
    if (probeChEnv && probeChEnv[0] && !probeRan) {
        probeRan = YES;
        uint32_t probeCh = (uint32_t)strtoul(probeChEnv, NULL, 10);
        const char *probeSecEnv = getenv("MC_SURROUND_PROBE_SECONDS");
        double probeSec = (probeSecEnv && probeSecEnv[0]) ? fmax(1.0, strtod(probeSecEnv, NULL)) : 7.0;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *auPath = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/libShim_AudioUnit.dylib"];
            void *auHandle = dlopen(auPath.UTF8String, RTLD_NOW | RTLD_LOCAL);
            void (*prepFn)(void) = auHandle ? (void (*)(void))dlsym(auHandle, "ShimAudioPrepareSessionForGuestLaunch") : NULL;
            if (prepFn) {
                prepFn();
            } else {
                ShimAudioPrepareSessionForGuestLaunch();
            }
            int rc = surround_audio_probe_run_with_handle(auHandle, probeCh, probeSec);
            NSLog(@"SHIM SURROUND_PROBE completed channels=%u seconds=%.1f rc=%d", probeCh, probeSec, rc);
        });
    }

    const char *perGameCapEnv = getenv("MC_SET_PER_GAME_CAP");
    if (perGameCapEnv && perGameCapEnv[0]) {
        NSString *spec = @(perGameCapEnv);
        NSRange colon = [spec rangeOfString:@":"];
        if (colon.location != NSNotFound && colon.location > 0) {
            NSString *gid = [spec substringToIndex:colon.location];
            NSString *capVal = [spec substringFromIndex:colon.location + 1];
            NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
            NSMutableDictionary *map = [[ud dictionaryForKey:@"MCPerGameFrameCaps"] mutableCopy] ?: [NSMutableDictionary new];
            if ([capVal isEqualToString:@"clear"] || [capVal isEqualToString:@"auto"]) {
                [map removeObjectForKey:gid];
            } else if (capVal.length > 0) {
                map[gid] = capVal;
            }
            [ud setObject:map forKey:@"MCPerGameFrameCaps"];
            [ud synchronize];
            NSLog(@"MC per-game cap updated game=%@ cap=%@", gid, capVal);
        }
    }

    const char *autoSteamEnv = getenv("MC_AUTO_OPEN_STEAM");
    if (autoSteamEnv && autoSteamEnv[0] == '1') {
        static BOOL autoSteamRan;
        if (!autoSteamRan) {
            autoSteamRan = YES;
            __weak MCLibraryViewController *weakSteamSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                MCLibraryViewController *strong = weakSteamSelf;
                if (strong) [strong openSteamStore];
            });
        }
    }

    [self maybeAutoLaunchForTest];
}

/* Host-only smoke-test hook: wait until the asynchronous library scan has populated
   self.games before resolving MC_AUTO_LAUNCH. viewDidAppear can run before the scan ends. */
- (void)maybeAutoLaunchForTest {
    static BOOL autoRan;
    const char *autoId = getenv("MC_AUTO_LAUNCH");
    if (!autoId || !autoId[0] || autoRan) return;
    NSString *want = @(autoId);
    const char *delayEnv = getenv("MC_AUTO_LAUNCH_DELAY");
    double delaySec = delayEnv && delayEnv[0] ? fmax(0.5, atof(delayEnv)) : 0.5;
    BOOL matched = NO;
    for (MCGameEntry *g in self.games) {
        NSString *manifestName = [g.manifest[@"name"] isKindOfClass:NSString.class] ? g.manifest[@"name"] : nil;
        NSString *dirName = g.dirPath.lastPathComponent;
        if ([g.gameId isEqualToString:want]
            || (manifestName && [manifestName isEqualToString:want])
            || (dirName && [dirName isEqualToString:want])) {
            autoRan = YES;
            matched = YES;
            NSLog(@"MC auto-launching %@ id=%@ in %.1fs", want, g.gameId, delaySec);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self launchGame:g coldBoot:NO];
            });
            break;
        }
    }
    if (!matched) {
        NSMutableArray *ids = [NSMutableArray array];
        for (MCGameEntry *g in self.games) [ids addObject:g.gameId ?: @"?"];
        NSLog(@"MC auto-launch did not match %@; available ids=%@", want, [ids componentsJoinedByString:@","]);
    }
}

- (void)maybeAutoTestSelectOrSheet {
    static BOOL selRan;
    const char *selId = getenv("MC_AUTO_SELECT_GAME");
    if (!selId || !selId[0] || selRan || self.games.count == 0) return;
    NSString *want = @(selId);
    for (NSUInteger i = 0; i < self.games.count; i++) {
        MCGameEntry *g = self.games[i];
        if ([g.gameId isEqualToString:want] || [g.dirPath.lastPathComponent isEqualToString:want]) {
            selRan = YES;
            self.selectedIndex = (NSInteger)i;
            [self.collectionView reloadData];
            [self refreshHeroSpotlight];
            if (getenv("MC_AUTO_OPEN_CLOUD_MANIFEST") && getenv("MC_AUTO_OPEN_CLOUD_MANIFEST")[0] == '1') {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [self openCloudManifestForSelectedGame];
                });
            } else if (getenv("MC_AUTO_OPEN_GAME_MENU") && getenv("MC_AUTO_OPEN_GAME_MENU")[0] == '1') {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [self presentGameMenuForEntry:g];
                });
            }
            break;
        }
    }
}

- (void)onLibraryAsyncUpdate:(NSNotification *)n { (void)n; [self reloadLibrary]; }
- (void)onStatusAsyncUpdate:(NSNotification *)n { (void)n; [self updateStatusUI]; }
- (void)onSteamCloudDidSync:(NSNotification *)n {
    (void)n;
    [self refreshSteamCloudStatusBarForSelectedGameForce:NO];
}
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
    BOOL compactW = (safeSz.width > 1.0 && safeSz.width < 700.0);
    BOOL compactTitles = (safeSz.width > 1.0 && safeSz.width < 880.0);
    [self.gfxTopBtn setTitleText:(compactW ? nil : (compactTitles ? MCLoc(@"控制", @"Ctrl") : MCLoc(@"控制中心", @"Control Center")))
                        symbolName:(compactTitles && !compactW ? nil : @"slider.horizontal.3")];
    [self.toolsTopBtn setTitleText:(compactW ? nil : (compactTitles ? MCLoc(@"工具", @"Tools") : MCLoc(@"工具与存档", @"Tools")))
                          symbolName:(compactTitles && !compactW ? nil : @"square.grid.2x2")];
    [self.doctorTopBtn setTitleText:(compactW ? nil : (compactTitles ? MCLoc(@"自检", @"Doctor") : MCLoc(@"一键自检", @"Doctor")))
                           symbolName:(compactTitles && !compactW ? nil : @"wrench.and.screwdriver")];
    [self.steamTopBtn setTitleText:(compactTitles ? @"Steam" : MCLoc(@"Steam 直装", @"Steam"))
                          symbolName:(compactTitles ? nil : @"arrow.down.circle.fill")];
    [self.importTopBtn setTitleText:(safeSz.width < 940.0 ? nil : MCLoc(@"导入游戏", @"Import")) symbolName:@"plus"];
    [self.heroPlayBtn setTitleText:MCLoc(@"立即启动", @"Play Now") symbolName:@"play.fill"];
    [self.heroGfxBtn setTitleText:MCLoc(@"控制中心预设", @"Control Center") symbolName:@"slider.horizontal.3"];
    [self.heroMoreBtn setTitleText:MCLoc(@"更多", @"More") symbolName:@"ellipsis"];
    self.engHdrLabel.text = MCLoc(@"图形与声学画像", @"Engine Profile");
    self.engVersionLabel.text = [NSString stringWithFormat:@"v%@", MCCurrentAppVersion()];
    self.engUpscaleTitle.text = MCLoc(@"超分锐化", @"Scale & RCAS");
    self.engPacingTitle.text = MCLoc(@"锁帧插帧", @"Cap & FG");
    self.engHdrTitle.text = MCLoc(@"自动 HDR", @"Auto HDR");
    self.engMirrorTitle.text = MCLoc(@"外屏输出", @"External");
    self.engHudTitle.text = MCLoc(@"实时 HUD", @"PerfHUD");
    self.emptyTitleLabel.text = MCLoc(@"欢迎使用 MachBox", @"Welcome to MachBox");
    self.emptySubLabel.text = MCLoc(@"从电脑或文件 App 导入经过打包的 macOS 原生 ARM64 游戏，即可在 iPad / iPhone 上直接运行。",
                                    @"Import packed native ARM64 macOS games from Files or via LAN Companion to run directly on iPad / iPhone.");
    [self.emptyImportBtn setTitleText:MCLoc(@"导入第一个游戏", @"Import First Game") symbolName:@"plus.circle.fill"];
    [self.emptyLanBtn setTitleText:MCLoc(@"开启局域网伴侣", @"Start LAN Companion") symbolName:@"wifi"];
    [self.dockCertChip updateWithDotColor:[UIColor systemOrangeColor]
                               symbolName:@"key.fill"
                                     text:MCLoc(@"导入 .p12 证书", @"Import .p12 Cert")
                                textColor:[UIColor systemOrangeColor]];
    self.shelfCountLabel.text = [NSString stringWithFormat:MCLoc(@"我的原生游戏库 (%lu)", @"My Native Library (%lu)"), (unsigned long)self.games.count];
}

#pragma mark - Library, Engine Summary & 3-Zone Focus

- (void)refreshTopBarJitPill {
    if (!self.jitTopBtn) return;
    BOOL compactPhone = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone);
    if (machbox_is_jit_enabled()) {
        [self.jitTopBtn setTitleText:(compactPhone ? MCLoc(@"JIT 已开", @"JIT On") : MCLoc(@"JIT 已激活", @"JIT Active")) symbolName:nil];
        self.jitTopBtn.statusDotColor = [UIColor systemGreenColor];
        self.jitTopBtn.accentColor = [UIColor systemGreenColor];
    } else if (MCBuiltinJITHasActiveLoopbackUtun(NULL)) {
        [self.jitTopBtn setTitleText:(compactPhone ? MCLoc(@"⚡ JIT", @"⚡ JIT") : MCLoc(@"⚡ 回环在线", @"⚡ Loopback")) symbolName:nil];
        self.jitTopBtn.statusDotColor = [UIColor colorWithRed:0.25 green:0.82 blue:1.0 alpha:1.0];
        self.jitTopBtn.accentColor = [UIColor colorWithRed:0.25 green:0.82 blue:1.0 alpha:1.0];
    } else {
        [self.jitTopBtn setTitleText:(compactPhone ? @"⚡ JIT" : MCLoc(@"⚡ JIT 设置", @"⚡ JIT Setup")) symbolName:nil];
        self.jitTopBtn.statusDotColor = [UIColor systemOrangeColor];
        self.jitTopBtn.accentColor = [UIColor systemOrangeColor];
    }
}

- (void)openJitControlPanel {
    MCHapticImpact(UIImpactFeedbackStyleLight);
    MCJitWizardViewController *wiz = [MCJitWizardViewController new];
    wiz.standalonePanelMode = YES;
    wiz.gameTitle = @"MachBox JIT";
    wiz.accentColor = [self currentAccentColor];
    wiz.modalPresentationStyle = UIModalPresentationOverFullScreen;
    __weak typeof(self) weakSelf = self;
    wiz.onJitReady = ^{
        [weakSelf refreshTopBarJitPill];
        [weakSelf syncBBEngineSummaryCardIfSelected];
    };
    wiz.onCancel = ^{
        [weakSelf refreshTopBarJitPill];
        [weakSelf syncBBEngineSummaryCardIfSelected];
    };
    [self presentViewController:wiz animated:YES completion:nil];
}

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
    [self refreshTopBarJitPill];

    self.dockCertChip.hidden = self.hasCert;
    self.shelfCountLabel.text = [NSString stringWithFormat:MCLoc(@"我的原生游戏库 (%lu)", @"My Native Library (%lu)"), (unsigned long)self.games.count];
    self.dockHintLabel.text = padConnected
        ? MCLoc(@"十字键/摇杆 导航 · A 启动 · Y 控制中心 · X 工具 · LB 视图 · RB HUD",
                @"D-Pad/Stick Nav · A Play · Y Control Center · X Tools · LB View · RB HUD")
        : MCLoc(@"←→/WASD 选游 · ↑↓ 切区 · Enter 启动 · G 控制中心 · X 工具 · Tab 视图",
                @"←→/WASD Select · ↑↓ Zone · Enter Launch · G Control Center · X Tools · Tab View");

    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *uStr = ([ud objectForKey:@"MCUpscaleMode"] ? [ud stringForKey:@"MCUpscaleMode"] : @"auto").lowercaseString;
    NSString *cStr = ([ud objectForKey:@"MCFrameCap"] ? [ud stringForKey:@"MCFrameCap"] : @"auto").lowercaseString;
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
    long effCapVal = [ht[@"effective_frame_cap"] longValue];
    BOOL capAuto = [cStr isEqualToString:@"auto"];
    BOOL cap30 = [cStr isEqualToString:@"30"];
    BOOL cap60 = [cStr isEqualToString:@"60"];
    BOOL cap80 = [cStr isEqualToString:@"80"];
    BOOL cap120 = [cStr isEqualToString:@"120"];
    BOOL fgOn = ![fStr isEqualToString:@"off"];
    NSString *capDisp = capAuto
        ? [NSString stringWithFormat:MCLoc(@"智能(%ld)", @"Auto(%ld)"), effCapVal > 0 ? effCapVal : 60L]
        : (cap30 ? MCLoc(@"锁30", @"Cap 30")
        : (cap60 ? MCLoc(@"锁60", @"Cap 60")
        : (cap80 ? MCLoc(@"锁80", @"Cap 80")
        : (cap120 ? MCLoc(@"锁120", @"Cap 120") : MCLoc(@"不限", @"Unlim")))));
    self.engPacingValue.text = [NSString stringWithFormat:@"%@ · %@",
        capDisp,
        (fgOn ? MCLoc(@"光流2×", @"OF 2×") : MCLoc(@"无插帧", @"No FG"))];
    NSString *hkRaw = ([ud stringForKey:@"MCHudGamepadHotkey"] ?: @"l3r3").lowercaseString;
    NSString *hkTag = [hkRaw isEqualToString:@"rb"] ? @"RB"
        : ([hkRaw isEqualToString:@"lbrb"] ? @"LB+RB"
        : ([hkRaw isEqualToString:@"home"] ? @"Home"
        : ([hkRaw isEqualToString:@"off"] ? MCLoc(@"触控", @"Touch") : @"L3+R3")));
    self.engHudValue.text = ShimPerfHUDIsEnabled()
        ? [NSString stringWithFormat:MCLoc(@"开启 (%@)", @"On (%@)"), hkTag]
        : [NSString stringWithFormat:MCLoc(@"关闭 (%@)", @"Off (%@)"), hkTag];
    self.engHudValue.textColor = ShimPerfHUDIsEnabled()
        ? [UIColor colorWithRed:0.46 green:0.94 blue:0.88 alpha:1.0]
        : [UIColor colorWithWhite:0.72 alpha:1.0];

    [self refreshHeroSpotlight];
    [self syncBBEngineSummaryCardIfSelected];
}

- (void)syncBBEngineSummaryCardIfSelected {
    if (self.selectedIndex < 0 || self.selectedIndex >= (NSInteger)self.games.count) return;
    MCGameEntry *g = self.games[(NSUInteger)self.selectedIndex];
    BOOL isBB = [[g.manifest[@"execution_mode"] description] isEqualToString:@"bb_native"];
    if (!isBB) {
        self.engUpscaleTitle.text = MCLoc(@"超分锐化", @"Scale & RCAS");
        self.engPacingTitle.text = MCLoc(@"锁帧插帧", @"Cap & FG");
        self.engHdrTitle.text = MCLoc(@"自动 HDR", @"Auto HDR");
        self.engMirrorTitle.text = MCLoc(@"外屏输出", @"External");
        self.engHudTitle.text = MCLoc(@"实时 HUD", @"PerfHUD");
        return;
    }

    MCPreflightMemoryStatus memSt = MCPreflightCheckMemoryForMode(@"bb_native", NO);
    BOOL highMem = (memSt.availableMB >= 4608ULL);
    BBMachBoxProfile prof;
    BBMachBoxLoadProfile(g.dirPath, highMem, &prof);
    NSString *utun = nil;
    BOOL wgReady = MCBuiltinJITHasActiveLoopbackUtun(&utun);

    self.engUpscaleTitle.text = MCLoc(@"CPU 模式", @"CPU Mode");
    if (prof.cpu_mode == BBProfileCpuModePureStatic) {
        self.engUpscaleValue.text = MCLoc(@"⚡ 纯静态 AOT (零等待免VPN)", @"⚡ Pure Static AOT");
        self.engUpscaleValue.textColor = [UIColor colorWithRed:0.46 green:0.94 blue:0.88 alpha:1.0];
    } else if (prof.cpu_mode == BBProfileCpuModeForceJIT) {
        self.engUpscaleValue.text = wgReady
            ? [NSString stringWithFormat:MCLoc(@"🔥 强制 JIT · %@", @"🔥 Force JIT · %@"), utun]
            : MCLoc(@"🔥 强制 JIT (待连WG)", @"🔥 Force JIT (No WG)");
        self.engUpscaleValue.textColor = wgReady
            ? [UIColor colorWithRed:0.35 green:0.94 blue:0.58 alpha:1.0]
            : [UIColor colorWithRed:1.0 green:0.72 blue:0.30 alpha:1.0];
    } else {
        self.engUpscaleValue.text = wgReady
            ? MCLoc(@"⚡ 自动 JIT · 10.7.0.2", @"⚡ Auto JIT · 10.7.0.2")
            : MCLoc(@"⚡ 自动 JIT (未连转静态)", @"⚡ Auto JIT (Static Fallback)");
        self.engUpscaleValue.textColor = wgReady
            ? [UIColor colorWithRed:0.35 green:0.94 blue:0.58 alpha:1.0]
            : [UIColor colorWithRed:0.96 green:0.82 blue:0.42 alpha:1.0];
    }

    self.engPacingTitle.text = MCLoc(@"超分 / 60帧", @"Scale / FI");
    NSString *fpsBaseLabel = (prof.fps_limit >= 1000) ? MCLoc(@"不限帧", @"Unlim")
        : [NSString stringWithFormat:@"%d FPS", prof.fps_limit ?: 30];
    self.engPacingValue.text = [NSString stringWithFormat:@"%@ · %@%@",
        BBMachBoxPresetDisplayTitle(prof.preset, highMem),
        fpsBaseLabel,
        prof.metalfx_fi ? @" · 2×FI" : @""];
    self.engPacingValue.textColor = prof.metalfx_fi
        ? [UIColor colorWithRed:0.46 green:0.94 blue:0.88 alpha:1.0]
        : [UIColor colorWithWhite:0.92 alpha:1.0];

    self.engHdrTitle.text = MCLoc(@"自动 HDR", @"Auto HDR");
    self.engHdrValue.text = (prof.hdr_mode == BB_MACHBOX_HDR_OFF) ? MCLoc(@"关闭 (SDR)", @"Off")
        : (prof.hdr_mode == BB_MACHBOX_HDR_NHDR ? @"NHDR" : (prof.hdr_mode == BB_MACHBOX_HDR_BT2446A ? @"BT.2446A" : @"Pumbo"));
    self.engHdrValue.textColor = (prof.hdr_mode > BB_MACHBOX_HDR_OFF)
        ? [UIColor colorWithRed:0.46 green:0.94 blue:0.88 alpha:1.0]
        : [UIColor colorWithWhite:0.72 alpha:1.0];

    self.engMirrorTitle.text = MCLoc(@"隧道 / 音频", @"WG / Audio");
    self.engMirrorValue.text = [NSString stringWithFormat:@"%@ · %@",
        wgReady ? MCLoc(@"🟢 10.7.0.2", @"🟢 10.7.0.2") : MCLoc(@"⚪ 无隧道", @"⚪ Offline"),
        (prof.audio_mode == BB_MACHBOX_AUDIO_STEREO ? @"2.0" : @"7.1")];

    self.engHudTitle.text = MCLoc(@"触感手柄", @"Haptics/Pad");
    static NSString *kHapShort[] = {@"自动", @"原生", @"音频", @"关闭"};
    uint32_t hm = prof.haptics_mode <= 3u ? prof.haptics_mode : 0u;
    NSString *ns2 = [[MCGamepadBus shared] ns2Connected] ? @"NS2" : (prof.touch_controls ? MCLoc(@"触控", @"Touch") : @"MFi");
    self.engHudValue.text = [NSString stringWithFormat:@"%@ · %@", kHapShort[hm], ns2];

    NSString *bbChipText = wgReady
        ? [NSString stringWithFormat:@"%@ · JIT", prof.metalfx_fi ? @"60 FI" : @"Native"]
        : (prof.cpu_mode == BBProfileCpuModePureStatic ? @"Static AOT" : @"AutoJIT");
    [self.heroEnhancerChip updateWithDotColor:nil symbolName:@"sparkles" text:bbChipText textColor:[UIColor colorWithWhite:0.88 alpha:1.0]];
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
        self.wideBackdropImageView.image = nil;
        [self applyAmbientAccentColor:nil];
        return;
    }

    NSInteger idx = MAX(0, MIN((NSInteger)self.games.count - 1, self.selectedIndex));
    MCGameEntry *g = self.games[(NSUInteger)idx];
    MCGameArtwork *art = g.artwork ?: MCLoadArtworkForGame(g.dirPath, g.manifest);
    UIColor *accent = art.accentColor ?: [UIColor colorWithRed:0.18 green:0.88 blue:0.81 alpha:1.0];

    BOOL hasLogo = (art.logoImage != nil);
    BOOL hasHeroBackdrop = (art.heroImage != nil || art.isWideCover);
    BOOL isPosterGame = hasHeroBackdrop || art.isPortraitCover;

    self.heroLogoImageView.hidden = !hasLogo;
    self.heroLogoImageView.image = art.logoImage;
    self.heroTitleLabel.hidden = hasLogo;
    self.heroTitleLabel.text = g.manifest[@"name"] ?: g.gameId;

    // Show app icon emblem beside title only when game lacks hero/poster artwork
    self.heroIconFrame.hidden = isPosterGame;
    self.heroIconView.image = art.image;
    if (art.isWideCover) {
        [NSLayoutConstraint deactivateConstraints:self.heroSquareIconInsets];
        [NSLayoutConstraint activateConstraints:self.heroWideIconInsets];
        self.heroIconView.contentMode = UIViewContentModeScaleAspectFill;
        MCApplyContinuousRadius(self.heroIconView, 14);
    } else {
        [NSLayoutConstraint deactivateConstraints:self.heroWideIconInsets];
        [NSLayoutConstraint activateConstraints:self.heroSquareIconInsets];
        self.heroIconView.contentMode = UIViewContentModeScaleAspectFit;
        MCApplyContinuousRadius(self.heroIconView, 12);
    }

    self.heroIconFrame.layer.shadowColor = accent.CGColor;
    self.heroPlayBtn.accentColor = accent;
    self.engHdrLabel.textColor = accent;
    self.engVersionLabel.textColor = [accent colorWithAlphaComponent:0.90];

    BOOL isX86Madeira = ([[g.manifest[@"execution_mode"] description] isEqualToString:@"x86_madeira"] ||
                         [g.manifest[@"requires_jit"] boolValue]);
    BOOL isBBNative = [[g.manifest[@"execution_mode"] description] isEqualToString:@"bb_native"];
    NSString *l1Mode = nil;
    NSString *l1Runner = nil;
    BOOL useL1Arm = MCEffectiveUseL1L2ArmForEntry(g, &l1Mode, &l1Runner);
    if (useL1Arm) {
        isX86Madeira = NO;
    }
    NSString *statusText = g.needsResign
        ? [NSString stringWithFormat:MCLoc(@"需签名 (%@)", @"Needs Sign (%@)"), g.signedTeam.length ? g.signedTeam : MCLoc(@"未签", @"Unsigned")]
        : (isBBNative
           ? MCLoc(@"PS4 原生就绪", @"PS4 Native Ready")
           : (useL1Arm
              ? (g.l1l2EngineLabel.length ? g.l1l2EngineLabel : MCLoc(@"ARM64 原生换壳", @"ARM64 Native"))
              : (isX86Madeira
                 ? MCLoc(@"x86 动态模式 (L4 · 需 JIT)", @"x86 Dynamic (L4 · JIT)")
                 : MCLoc(@"ARM64 原生就绪", @"ARM64 Native Ready"))));
    UIColor *statusAccent = (g.needsResign || isX86Madeira) ? [UIColor systemOrangeColor] : accent;
    [self.heroStatusChip updateWithDotColor:statusAccent
                                 symbolName:nil
                                       text:statusText
                                  textColor:((g.needsResign || isX86Madeira) ? [UIColor systemOrangeColor] : [UIColor colorWithWhite:0.96 alpha:1.0])];
    [self.heroStatusChip setTintedAccent:statusAccent];

    if (self.heroArmNativeBadgeChip) {
        self.heroArmNativeBadgeChip.hidden = !useL1Arm;
        if (useL1Arm) {
            UIColor *greenAccent = [UIColor colorWithRed:0.24 green:0.90 blue:0.62 alpha:1.0];
            [self.heroArmNativeBadgeChip updateWithDotColor:greenAccent
                                                 symbolName:nil
                                                       text:MCLoc(@"ARM64 原生换壳 · 免JIT", @"ARM64 Native · Zero-JIT")
                                                  textColor:[UIColor colorWithRed:0.78 green:1.0 blue:0.88 alpha:1.0]];
            [self.heroArmNativeBadgeChip setTintedAccent:greenAccent];
        }
    }

    NSString *gid = g.gameId.length ? g.gameId : (g.manifest[@"bundle_id"] ?: @"macos");
    NSString *metaText = art.versionString.length
        ? [NSString stringWithFormat:@"v%@", art.versionString]
        : gid;
    [self.heroMetaChip updateWithDotColor:nil symbolName:@"cpu" text:metaText textColor:[UIColor colorWithWhite:0.88 alpha:1.0]];

    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    BOOL mfxPassthrough = ([ud objectForKey:@"MCNativeMetalFXPassthrough"] == nil) || [ud boolForKey:@"MCNativeMetalFXPassthrough"];
    NSString *hdrMode = ([ud stringForKey:@"MCAutoHDRMode"] ?: @"pumbo").lowercaseString;
    NSString *enhSummary = [NSString stringWithFormat:@"%@ · %@",
        mfxPassthrough ? @"MetalFX" : @"MFX Spatial",
        [hdrMode isEqualToString:@"off"] ? @"SDR 120Hz" : @"Auto HDR"];
    [self.heroEnhancerChip updateWithDotColor:nil symbolName:@"sparkles" text:enhSummary textColor:[UIColor colorWithWhite:0.88 alpha:1.0]];

    [self applyAmbientAccentColor:accent];
    UIImage *bgTarget = art.heroImage ?: (art.isSynthesized ? nil : art.image);
    if (bgTarget) {
        BOOL needCrossfade = (self.wideBackdropImageView.hidden || self.wideBackdropImageView.image != bgTarget);
        self.wideBackdropImageView.hidden = NO;
        self.wideBackdropBlurView.hidden = hasHeroBackdrop;
        if (needCrossfade) {
            [UIView transitionWithView:self.wideBackdropImageView
                              duration:0.28
                               options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction
                            animations:^{
                self.wideBackdropImageView.image = bgTarget;
            } completion:nil];
        }
    } else {
        self.wideBackdropImageView.hidden = YES;
        self.wideBackdropBlurView.hidden = YES;
        self.wideBackdropImageView.image = nil;
    }
    [self syncBBEngineSummaryCardIfSelected];
    [self refreshSteamCloudStatusBarForSelectedGameForce:NO];
}

- (void)applyCloudStatusPayload:(NSDictionary * _Nullable)payload {
    MCSteamCloudManager *mgr = [MCSteamCloudManager shared];
    BOOL signedIn = ([mgr activeSteamSessionJSON].length > 0 || [mgr hasMockGatewayConfigured]);
    NSString *st = [payload[@"status"] description] ?: (signedIn ? @"checking" : @"offline");
    self.cloudStatusLabel.text = [mgr formattedStatusBarTextForPayload:payload signedIn:signedIn];
    UIColor *tint = [UIColor colorWithRed:0.42 green:0.84 blue:1.0 alpha:1.0];
    if ([st isEqualToString:@"synced"]) tint = [UIColor colorWithRed:0.35 green:0.94 blue:0.65 alpha:1.0];
    else if ([st isEqualToString:@"conflict"]) tint = [UIColor colorWithRed:1.0 green:0.42 blue:0.40 alpha:1.0];
    else if ([st isEqualToString:@"local_newer"]) tint = [UIColor colorWithRed:1.0 green:0.78 blue:0.32 alpha:1.0];
    else if ([st isEqualToString:@"offline"] || !signedIn) tint = [UIColor colorWithWhite:0.72 alpha:1.0];
    else if ([st isEqualToString:@"cloud_empty"]) tint = [UIColor colorWithWhite:0.78 alpha:1.0];
    self.cloudStatusIcon.tintColor = tint;
    [self.steamCloudStatusBar setBorderColor:[tint colorWithAlphaComponent:0.38] width:0.75];
}

- (void)refreshSteamCloudStatusBarForSelectedGameForce:(BOOL)force {
    if (!self.steamCloudStatusBar) return;
    if (self.selectedIndex < 0 || self.selectedIndex >= (NSInteger)self.games.count) {
        self.steamCloudStatusBar.hidden = YES;
        return;
    }
    MCGameEntry *g = self.games[(NSUInteger)self.selectedIndex];
    MCSteamCloudManager *mgr = [MCSteamCloudManager shared];
    NSString *appId = [mgr steamAppIdFromManifest:g.manifest];
    if (!appId.length) {
        self.steamCloudStatusBar.hidden = YES;
        self.cloudLastInspectedKey = nil;
        return;
    }
    self.steamCloudStatusBar.hidden = NO;
    [self.cloudSyncNowBtn setTitle:MCLoc(@"立即同步", @"Sync Now") forState:UIControlStateNormal];
    [self.cloudManifestBtn setTitle:MCLoc(@"云端清单", @"Cloud List") forState:UIControlStateNormal];

    NSDictionary *cached = [mgr cachedStatusForGameDir:g.dirPath manifest:g.manifest];
    [self applyCloudStatusPayload:cached];

    NSString *key = [NSString stringWithFormat:@"%@:%@", g.gameId ?: @"", appId];
    if (!force && [self.cloudLastInspectedKey isEqualToString:key]) {
        return;
    }
    self.cloudLastInspectedKey = key;
    self.cloudInspectGen += 1;
    NSUInteger gen = self.cloudInspectGen;
    __weak typeof(self) weakSelf = self;
    [mgr inspectCloudStatusForGameDir:g.dirPath
                             manifest:g.manifest
                            timeoutMs:6500
                           completion:^(NSDictionary *report) {
        __strong typeof(weakSelf) ss = weakSelf;
        if (!ss || ss.cloudInspectGen != gen) return;
        [ss applyCloudStatusPayload:report];
    }];
}

- (void)syncCloudNowForSelectedGame {
    if (self.selectedIndex < 0 || self.selectedIndex >= (NSInteger)self.games.count) return;
    MCGameEntry *g = self.games[(NSUInteger)self.selectedIndex];
    MCSteamCloudManager *mgr = [MCSteamCloudManager shared];
    if (![mgr steamAppIdFromManifest:g.manifest].length) return;
    self.cloudSyncNowBtn.enabled = NO;
    [self.cloudSyncSpinner startAnimating];
    self.cloudStatusLabel.text = MCLoc(@"Steam 云存档：正在双向同步...", @"Steam Cloud: Syncing...");
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        MCSteamCloudResolution pol = [mgr envConflictPolicy];
        if (pol == MCSteamCloudResolutionPrompt) pol = MCSteamCloudResolutionPreferCloud;
        NSDictionary *exec = [mgr executeSyncForGameDir:g.dirPath manifest:g.manifest direction:@"auto" policy:pol];
        (void)exec;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ss = weakSelf;
            if (!ss) return;
            ss.cloudSyncNowBtn.enabled = YES;
            [ss.cloudSyncSpinner stopAnimating];
            [ss refreshSteamCloudStatusBarForSelectedGameForce:YES];
        });
    });
}

- (void)openCloudManifestForSelectedGame {
    if (self.selectedIndex < 0 || self.selectedIndex >= (NSInteger)self.games.count) return;
    MCGameEntry *g = self.games[(NSUInteger)self.selectedIndex];
    if (![[MCSteamCloudManager shared] steamAppIdFromManifest:g.manifest].length) return;
    MCSteamCloudManifestViewController *vc = [MCSteamCloudManifestViewController new];
    vc.gameTitle = g.manifest[@"name"] ?: g.gameId;
    vc.gameDir = g.dirPath;
    vc.manifest = g.manifest;
    vc.accentColor = g.artwork.accentColor;
    __weak typeof(self) weakSelf = self;
    vc.onSyncCompleted = ^(NSDictionary * _Nullable payload) {
        __strong typeof(weakSelf) ss = weakSelf;
        if (!ss || !payload) return;
        [ss applyCloudStatusPayload:payload];
    };
    vc.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:vc animated:YES completion:nil];
}

- (UIColor *)currentAccentColor {
    if (self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)self.games.count) {
        return self.games[(NSUInteger)self.selectedIndex].artwork.accentColor ?: [UIColor colorWithRed:0.18 green:0.88 blue:0.81 alpha:1.0];
    }
    return [UIColor colorWithRed:0.18 green:0.88 blue:0.81 alpha:1.0];
}

- (void)refreshAllFocusRingsAnimated:(BOOL)animated {
    UIColor *accent = [self currentAccentColor];
    BOOL hw = [[MCGamepadNavigator shared] isHardwareNavigationActive];

    // Zone 0: Top Detached Spatial-Glass Pills (ViewMode / Control Center / Tools / Import)
    BOOL inTop = hw && (self.focusZone == MCFocusZoneTopBar);
    [self.viewModePill setBorderColor:(inTop && self.topBarFocusIndex == 0) ? accent : [UIColor colorWithWhite:1.0 alpha:0.18]
                                width:(inTop && self.topBarFocusIndex == 0) ? 2.0 : 0.75];
    [self.jitTopBtn setKeyboardFocused:(inTop && self.topBarFocusIndex == 1) accentColor:accent];
    [self.gfxTopBtn setKeyboardFocused:(inTop && self.topBarFocusIndex == 2) accentColor:accent];
    [self.toolsTopBtn setKeyboardFocused:(inTop && self.topBarFocusIndex == 3) accentColor:accent];
    [self.doctorTopBtn setKeyboardFocused:(inTop && self.topBarFocusIndex == 4) accentColor:accent];
    [self.steamTopBtn setKeyboardFocused:(inTop && self.topBarFocusIndex == 5) accentColor:accent];
    [self.friendsTopBtn setKeyboardFocused:(inTop && self.topBarFocusIndex == 6) accentColor:accent];
    [self.importTopBtn setKeyboardFocused:(inTop && self.topBarFocusIndex == 7) accentColor:accent];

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
        UIColor *cellAccent = [UIColor colorWithRed:0.18 green:0.88 blue:0.81 alpha:1.0];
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
        [self.collectionView layoutIfNeeded];
        UICollectionViewScrollPosition pos = (self.viewMode == MCLibraryViewModeCarousel)
            ? UICollectionViewScrollPositionCenteredHorizontally
            : UICollectionViewScrollPositionCenteredVertically;
        [self.collectionView scrollToItemAtIndexPath:[NSIndexPath indexPathForItem:clamped inSection:0]
                                    atScrollPosition:pos
                                            animated:animated];
    }
}

- (NSDictionary *)debugGamepadFocusSnapshot {
    NSInteger totalItems = [self.collectionView numberOfItemsInSection:0];
    BOOL cellVisible = NO;
    if (self.selectedIndex >= 0 && self.selectedIndex < totalItems) {
        NSIndexPath *ip = [NSIndexPath indexPathForItem:self.selectedIndex inSection:0];
        UICollectionViewLayoutAttributes *attr = [self.collectionView layoutAttributesForItemAtIndexPath:ip];
        if (attr) {
            CGRect vis = CGRectMake(self.collectionView.contentOffset.x,
                                    self.collectionView.contentOffset.y,
                                    self.collectionView.bounds.size.width,
                                    self.collectionView.bounds.size.height);
            cellVisible = CGRectIntersectsRect(CGRectInset(vis, -4.0, -4.0), attr.frame);
        }
    }
    NSString *zoneStr = (self.focusZone == MCFocusZoneTopBar) ? @"top_bar"
        : ((self.focusZone == MCFocusZoneHeroActions) ? @"hero_actions" : @"game_shelf");
    return @{
        @"screen": @"library",
        @"view_mode": (self.viewMode == MCLibraryViewModeCarousel) ? @"carousel" : @"grid",
        @"focus_zone": zoneStr,
        @"top_bar_index": @(self.topBarFocusIndex),
        @"hero_index": @(self.heroFocusIndex),
        @"selected_game_index": @(self.selectedIndex),
        @"games_count": @(self.games.count),
        @"total_shelf_items": @(totalItems),
        @"is_visible_in_scroll": @(cellVisible),
        @"perf_hud": @(ShimPerfHUDIsEnabled()),
    };
}

static dispatch_queue_t mc_library_scan_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.machbox.library.scan", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

- (void)reloadLibrary {
    self.libraryReloadGen += 1;
    NSUInteger gen = self.libraryReloadGen;
    NSString *hostTeam = [self.hostTeam copy] ?: @"";
    NSString *prevSelectedId = (self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)self.games.count)
        ? [self.games[(NSUInteger)self.selectedIndex].gameId copy]
        : nil;

    __weak typeof(self) weakSelf = self;
    dispatch_async(mc_library_scan_queue(), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *root = MCGamesDir();
        [fm createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:nil];
        NSArray *items = [[fm contentsOfDirectoryAtPath:root error:nil] sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
        NSMutableArray<MCGameEntry *> *scanned = [NSMutableArray arrayWithCapacity:items.count];
        NSUInteger decodedIconCount = 0;

        NSString *bbEnginePath = [MCBootHome() stringByAppendingPathComponent:@"Documents/Runners/Bloodborne/libBloodborneEngine.dylib"];
        BOOL hasBBEngine = [fm fileExistsAtPath:bbEnginePath];

        for (NSString *sub in items) {
            NSString *dir = [root stringByAppendingPathComponent:sub];
            NSString *mp = [dir stringByAppendingPathComponent:@"game_manifest.json"];
            if (![fm fileExistsAtPath:mp]) mp = [dir stringByAppendingPathComponent:@"manifest.json"];
            NSData *md = [NSData dataWithContentsOfFile:mp];
            NSDictionary *rawManifest = md ? [NSJSONSerialization JSONObjectWithData:md options:0 error:nil] : nil;

            BBFingerprintResult bbFp;
            NSString *bbGameDir = nil;
            NSString *bbRecompPath = nil;
            if (hasBBEngine && bb_fingerprint_scan_dir(dir.fileSystemRepresentation, &bbFp)) {
                bbGameDir = @(bbFp.app0_dir);
                NSArray<NSString *> *recompCandidates = @[
                    [dir stringByAppendingPathComponent:@"librecomp.dylib"],
                    [bbGameDir stringByAppendingPathComponent:@"librecomp.dylib"],
                    [MCBootHome() stringByAppendingPathComponent:@"Documents/Runners/Bloodborne/librecomp.dylib"],
                ];
                for (NSString *cand in recompCandidates) {
                    if ([fm fileExistsAtPath:cand]) {
                        bbRecompPath = cand;
                        break;
                    }
                }
            }

            if (bbGameDir && hasBBEngine && bbRecompPath) {
                NSMutableDictionary *mMut = [rawManifest isKindOfClass:NSDictionary.class]
                    ? [rawManifest mutableCopy]
                    : [NSMutableDictionary dictionary];
                if (!mMut[@"id"]) mMut[@"id"] = bbFp.title_id[0] ? @(bbFp.title_id) : sub;
                if (!mMut[@"name"]) {
                    NSString *lowSub = sub.lowercaseString;
                    if (bbFp.title[0]) {
                        mMut[@"name"] = @(bbFp.title);
                    } else {
                        mMut[@"name"] = ([lowSub containsString:@"bloodborne"] || [lowSub containsString:@"cusa03173"])
                            ? @"Bloodborne"
                            : sub;
                    }
                }
                mMut[@"execution_mode"] = @"bb_native";
                mMut[@"engine"] = @"bloodborne-native";
                mMut[@"requires_jit"] = @NO;
                mMut[@"bb_game_dir"] = bbGameDir;
                mMut[@"bb_engine_dylib"] = bbEnginePath;
                mMut[@"bb_recomp_dylib"] = bbRecompPath;
                mMut[@"bb_eboot_compat"] = @(bbFp.eboot_compat);
                mMut[@"bb_title_id"] = @(bbFp.title_id);
                mMut[@"bb_match_layer"] = @(bbFp.match_layer);
                mMut[@"bb_stripped_shell"] = @(bbFp.stripped_pc_launcher_shell);
                mMut[@"bb_compat_reason"] = @(bbFp.compat_reason);
                if (bbFp.has_savedata && bbFp.detected_user_dir[0]) {
                    mMut[@"bb_user_dir"] = @(bbFp.detected_user_dir);
                }

                MCGameEntry *e = [MCGameEntry new];
                e.gameId = [mMut[@"id"] isKindOfClass:NSString.class] ? mMut[@"id"] : sub;
                e.dirPath = dir;
                e.manifest = [mMut copy];

                char engTeam[64] = "", recTeam[64] = "";
                BOOL engOk = (mc_read_macho_team(bbEnginePath.fileSystemRepresentation, engTeam, sizeof engTeam) == 0);
                BOOL recOk = (mc_read_macho_team(bbRecompPath.fileSystemRepresentation, recTeam, sizeof recTeam) == 0);
                NSString *engTeamStr = engOk ? @(engTeam) : @"";
                NSString *recTeamStr = recOk ? @(recTeam) : @"";
                e.signedTeam = recTeamStr.length ? recTeamStr : engTeamStr;
                if (hostTeam.length > 0) {
                    e.needsResign = !([engTeamStr isEqualToString:hostTeam] && [recTeamStr isEqualToString:hostTeam]);
                } else {
                    e.needsResign = NO;
                }
                e.artwork = MCLoadArtworkForGame(dir, e.manifest);
                if (!e.artwork.isSynthesized) decodedIconCount++;
                [scanned addObject:e];
                continue;
            }

            if (![rawManifest isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *m = rawManifest;

            MCGameEntry *e = [MCGameEntry new];
            e.gameId = [m[@"id"] isKindOfClass:NSString.class] ? m[@"id"] : sub;
            e.dirPath = dir;
            e.manifest = m;

            NSString *dylibRel = [m[@"dylib_rel"] isKindOfClass:NSString.class] ? m[@"dylib_rel"] : nil;
            NSString *dylibPath = dylibRel ? [dir stringByAppendingPathComponent:dylibRel] : nil;
            char tbuf[64] = "";
            e.signedTeam = (dylibPath && mc_read_macho_team(dylibPath.fileSystemRepresentation, tbuf, sizeof tbuf) == 0) ? @(tbuf) : @"";
            if (m[@"requires_p12_signing"] != nil && ![m[@"requires_p12_signing"] boolValue]) {
                e.needsResign = NO;
            } else {
                e.needsResign = hostTeam.length > 0 && ![e.signedTeam isEqualToString:hostTeam];
            }
            e.artwork = MCLoadArtworkForGame(dir, m);
            if (!e.artwork.isSynthesized) decodedIconCount++;
            MCPopulateL1L2InspectOnEntry(e);
            [scanned addObject:e];
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ss = weakSelf;
            if (!ss || ss.libraryReloadGen != gen) return;

            [ss.games setArray:scanned];
            NSInteger restoredIdx = ss.selectedIndex;
            if (prevSelectedId.length > 0) {
                for (NSUInteger i = 0; i < ss.games.count; i++) {
                    if ([ss.games[i].gameId isEqualToString:prevSelectedId]) {
                        restoredIdx = (NSInteger)i;
                        break;
                    }
                }
            }
            if (ss.games.count == 0) {
                ss.selectedIndex = 0;
            } else if (restoredIdx < 0) {
                ss.selectedIndex = 0;
            } else if (restoredIdx >= (NSInteger)ss.games.count) {
                ss.selectedIndex = (NSInteger)ss.games.count - 1;
            } else {
                ss.selectedIndex = restoredIdx;
            }

            [ss updateStatusUI];
            [ss applyViewModeLayoutAnimated:NO];
            [ss.flowLayout invalidateLayout];
            [ss.collectionView reloadData];
            [ss.collectionView layoutIfNeeded];
            [ss refreshAllFocusRingsAnimated:NO];
            NSLog(@"MC library loaded %lu games (icons=%lu)", (unsigned long)ss.games.count, (unsigned long)decodedIconCount);
            [ss maybeAutoTestSelectOrSheet];
            [ss maybeAutoLaunchForTest];
        });
    });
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
        BOOL isL1ArmCell = MCEffectiveUseL1L2ArmForEntry(g, NULL, NULL);
        BOOL isX86Cell = !isL1ArmCell && ([[g.manifest[@"execution_mode"] description] isEqualToString:@"x86_madeira"] ||
                          [g.manifest[@"requires_jit"] boolValue]);
        BOOL isBBCell = [[g.manifest[@"execution_mode"] description] isEqualToString:@"bb_native"];
        NSInteger bbCompat = (isBBCell && g.manifest[@"bb_eboot_compat"] != nil)
            ? [g.manifest[@"bb_eboot_compat"] integerValue]
            : BB_EBOOT_OK_109;
        NSString *badge = g.needsResign
            ? MCLoc(@"待签", @"Sign")
            : (isBBCell
               ? (bbCompat == BB_EBOOT_OK_109 ? @"PS4" : MCLoc(@"需 1.09", @"Need 1.09"))
               : (isL1ArmCell
                  ? MCLoc(@"ARM64 · 免JIT", @"ARM64 · 0-JIT")
                  : (isX86Cell
                     ? @"x86 · JIT"
                     : (g.artwork.versionString.length ? [NSString stringWithFormat:@"v%@", g.artwork.versionString] : @"ARM64"))));
        [cell configureWithTitle:title
                       badgeText:badge
                         artwork:g.artwork.image
                     isWideCover:g.artwork.isWideCover
                 isPortraitCover:g.artwork.isPortraitCover
                     needsResign:(g.needsResign || isX86Cell)
                     accentColor:(g.artwork.accentColor ?: [UIColor colorWithRed:0.18 green:0.88 blue:0.81 alpha:1.0])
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
        [self openJitControlPanel];
    } else if (idx == 2) {
        [self openGraphicsSettings];
    } else if (idx == 3) {
        [self openQuickToolsMenu];
    } else if (idx == 4) {
        [self openRuntimeDoctor];
    } else if (idx == 5) {
        [self openSteamStore];
    } else if (idx == 6) {
        [self openSteamFriends];
    } else if (idx == 7) {
        [self pickGame];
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
            self.topBarFocusIndex = MIN(7, self.topBarFocusIndex + 1);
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
    MCGameEntry *selected = self.games[(NSUInteger)self.selectedIndex];
    if ([[selected.manifest[@"execution_mode"] description] isEqualToString:@"bb_native"]) {
        /* The Bloodborne card's More button opens the dedicated native tab directly. */
        [self openSelectedGameControlCenter];
        return;
    }
    [self presentGameMenuForEntry:selected];
}

- (void)presentMenuWithTitle:(NSString *)title subtitle:(NSString *)subtitle items:(NSArray<MCActionMenuItem *> *)items {
    MCActionMenuViewController *menu = [MCActionMenuViewController new];
    menu.menuTitle = title;
    menu.menuSubtitle = subtitle;
    menu.items = items;
    menu.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:menu animated:YES completion:nil];
}

- (void)openRuntimeDoctor {
    MCRuntimeDoctorViewController *doc = [MCRuntimeDoctorViewController new];
    doc.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:doc animated:YES completion:nil];
}

- (void)openQuickToolsMenu {
    __weak typeof(self) weakSelf = self;
    NSString *lanSub = MCLanServerIsRunning()
        ? [NSString stringWithFormat:MCLoc(@"运行中: %@", @"Running: %@"), MCLanServerURLString() ?: MCLoc(@"已开启", @"Active")]
        : MCLoc(@"支持 Mac / Windows / Android 浏览器无线推送", @"Push games wirelessly from Mac / Windows / Android browsers");
    NSArray<MCActionMenuItem *> *items = @[
        [MCActionMenuItem itemWithTitle:MCLoc(@"🛠 一键自检 (MachBox Doctor)", @"🛠 One-Click Diagnostics (MachBox Doctor)")
                               subtitle:MCLoc(@"检查内存配额、JIT/隧道、软键盘链路、画面对齐与最近异常", @"Check memory quota, JIT/tunnel, keyboard pipeline, layout & recent errors")
                             symbolName:@"wrench.and.screwdriver.fill"
                            destructive:NO
                                handler:^{ [weakSelf openRuntimeDoctor]; }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"💾 存储空间占用明细与残留清理", @"💾 Storage Ledger & Orphan Cleanup")
                               subtitle:MCLoc(@"查看游戏、Steam 缓存、前缀与日志占用，一键清理卸载残留与 .Trash", @"Inspect games, Steam cache, Wine prefixes & logs; clean orphans & .Trash")
                             symbolName:@"internaldrive.fill"
                            destructive:NO
                                handler:^{
            MCStorageManagerViewController *vc = [MCStorageManagerViewController new];
            if (weakSelf.selectedIndex >= 0 && weakSelf.selectedIndex < (NSInteger)weakSelf.games.count) {
                vc.accentColor = weakSelf.games[(NSUInteger)weakSelf.selectedIndex].artwork.accentColor;
            }
            vc.onStorageChanged = ^{
                [weakSelf reloadLibrary];
            };
            vc.modalPresentationStyle = UIModalPresentationFormSheet;
            [weakSelf presentViewController:vc animated:YES completion:nil];
        }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"Steam 端侧直装 (免电脑换壳/签名)", @"On-Device Steam Store (Direct Download & Repack)")
                               subtitle:[MCRunnerRegistry runnerStatusSummary]
                             symbolName:@"arrow.down.circle.fill"
                            destructive:NO
                                handler:^{ [weakSelf openSteamStore]; }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"局域网导入伴侣面板", @"LAN Companion & Wireless Push")
                               subtitle:lanSub
                             symbolName:@"wifi"
                            destructive:NO
                                handler:^{ [weakSelf openLanCompanion]; }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"存档保险箱与一键回滚", @"Save Vault & 1-Click Rollback")
                               subtitle:MCCloudStatusSummary()
                             symbolName:@"lock.shield.fill"
                            destructive:NO
                                handler:^{ [weakSelf openSaveVaultForSelectedGame]; }],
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
        [MCActionMenuItem itemWithTitle:MCLoc(@"热插拔更新 Madeira x86 引擎 (.dylib)", @"Hot-Swap Madeira x86 Engine (.dylib)")
                               subtitle:([MCRunnerRegistry isMadeiraFullRuntimeAvailable]
                                         ? MCLoc(@"完整 Wine/FEX Madeira 运行时已就绪", @"Full Madeira Wine/FEX runtime ready")
                                         : MCLoc(@"当前为轻量诊断插件 · 选择完整 libMadeiraEngine.dylib 并重签", @"Lightweight stub active · Pick full libMadeiraEngine.dylib to sign & swap"))
                             symbolName:@"shippingbox.fill"
                            destructive:NO
                                handler:^{ [weakSelf pickMadeiraHotSwap]; }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"开源许可证与 GPLv3 豁免声明", @"Open-Source Licenses & GPLv3 Exceptions")
                               subtitle:MCLoc(@"查看 GPL-3.0、Commercial Binary 与 Apple Converter 豁免", @"View GPL-3.0, Commercial Binary & Apple Converter Exceptions")
                             symbolName:@"doc.text.fill"
                            destructive:NO
                                handler:^{ MCPresentLicensesViewerOnVC(weakSelf); }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"🤝 双机互助开 JIT (无 VPN / 无电脑)", @"🤝 Peer LAN JIT Helper (Zero VPN)")
                               subtitle:MCLoc(@"帮助同 Wi-Fi / 热点下的另一台 iPhone/iPad 开启 JIT", @"Attach & enable JIT for another iPhone/iPad over LAN")
                             symbolName:@"antenna.radiowaves.left.and.right"
                            destructive:NO
                                handler:^{
            MCP2PJitHelperViewController *p2p = [MCP2PJitHelperViewController new];
            p2p.modalPresentationStyle = UIModalPresentationOverFullScreen;
            [weakSelf presentViewController:p2p animated:YES completion:nil];
        }],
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

- (void)openSteamFriends {
    MCSteamFriendsViewController *vc = [MCSteamFriendsViewController new];
    if (self.selectedIndex < (NSInteger)self.games.count) {
        vc.activeGameId = self.games[(NSUInteger)self.selectedIndex].gameId;
    }
    vc.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)openWorkshopForEntry:(MCGameEntry *)g {
    NSString *appIdStr = [[MCSteamCloudManager shared] steamAppIdFromManifest:g.manifest];
    MCSteamWorkshopViewController *vc = [MCSteamWorkshopViewController new];
    vc.appId = (uint32_t)strtoul((appIdStr ?: @"0").UTF8String, NULL, 10);
    vc.gameTitle = g.manifest[@"name"] ?: g.gameId;
    vc.gameDir = g.dirPath;
    vc.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)runLiveE2EAction:(NSString *)action {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
    NSString *shotDir = [docs stringByAppendingPathComponent:@"e2e_shots"];
    [fm createDirectoryAtPath:shotDir withIntermediateDirectories:YES attributes:nil error:nil];

    void (^writeJSON)(NSString *, NSDictionary *) = ^(NSString *name, NSDictionary *obj) {
        NSData *d = [NSJSONSerialization dataWithJSONObject:obj ?: @{} options:NSJSONWritingPrettyPrinted error:nil];
        if (d) [d writeToFile:[docs stringByAppendingPathComponent:name] atomically:YES];
        fprintf(stderr, "[MC_LIVE_E2E] wrote %s\n", name.UTF8String);
        fflush(stderr);
    };
    void (^captureWin)(UIWindow *, NSString *) = ^(UIWindow *w, NSString *name) {
        if (!w) return;
        UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithBounds:w.bounds];
        UIImage *img = [r imageWithActions:^(__unused UIGraphicsImageRendererContext *ctx) {
            [w drawViewHierarchyInRect:w.bounds afterScreenUpdates:YES];
        }];
        NSData *png = UIImagePNGRepresentation(img);
        if (png) {
            [png writeToFile:[shotDir stringByAppendingPathComponent:name] atomically:YES];
            fprintf(stderr, "[MC_LIVE_E2E] captured %s (%lu B)\n", name.UTF8String, (unsigned long)png.length);
            fflush(stderr);
        }
    };

    NSString *paraDir = [MCGamesDir() stringByAppendingPathComponent:@"steam_2106840"];
    NSMutableDictionary *paraMan = [NSMutableDictionary dictionary];
    NSData *pmd = [NSData dataWithContentsOfFile:[paraDir stringByAppendingPathComponent:@"game_manifest.json"]];
    if (pmd) {
        id o = [NSJSONSerialization JSONObjectWithData:pmd options:0 error:nil];
        if ([o isKindOfClass:NSDictionary.class]) [paraMan addEntriesFromDictionary:o];
    }
    uint64_t sid = [[MCSteamCloudManager shared] activeSteamId64];
    NSString *sessJSON = [[MCSteamCloudManager shared] activeSteamSessionJSON];
    NSString *maskedSid = (sid > 0) ? [NSString stringWithFormat:@"%llu...%04llu",
                                       (unsigned long long)(sid / 10000ULL),
                                       (unsigned long long)(sid % 10000ULL)] : @"none";

    if ([action isEqualToString:@"steam_library_verify"]) {
        MCSteamStoreViewController *vc = [MCSteamStoreViewController new];
        vc.appSupportDir = MCAppSupportDir();
        vc.gamesDir = MCGamesDir();
        if (self.selectedIndex < (NSInteger)self.games.count) {
            vc.accentColor = self.games[(NSUInteger)self.selectedIndex].artwork.accentColor;
        }
        __weak typeof(self) weakSelf = self;
        vc.onLibraryUpdated = ^{
            [weakSelf reloadLibrary];
        };
        vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
        vc.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
        [self presentViewController:vc animated:NO completion:^{
            __block int ticks = 0;
            [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
                ticks++;
                BOOL done = [[vc valueForKey:@"ownedSyncCompleted"] boolValue];
                if (!done && ticks < 70) return;
                [timer invalidate];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    NSArray *items = [vc valueForKey:@"allOwnedApps"];
                    if (![items isKindOfClass:NSArray.class]) items = @[];
                    BOOL has2106840 = NO;
                    for (NSDictionary *it in items) {
                        if ([it isKindOfClass:NSDictionary.class] && [it[@"app_id"] unsignedIntValue] == 2106840u) {
                            has2106840 = YES;
                            break;
                        }
                    }
                    NSString *cachePath = @"";
                    SEL cacheSel = NSSelectorFromString(@"ownedAppsCachePath");
                    if ([vc respondsToSelector:cacheSel]) {
                        id cp = ((id (*)(id, SEL))objc_msgSend)(vc, cacheSel);
                        if ([cp isKindOfClass:NSString.class]) cachePath = cp;
                    }
                    UILabel *titleLbl = [vc valueForKey:@"headerTitleLabel"];
                    UIButton *bannerBtn = [vc valueForKey:@"syncStatusButton"];
                    NSString *bannerText = @"";
                    if (bannerBtn) {
                        if (@available(iOS 15.0, *)) {
                            bannerText = bannerBtn.configuration.title ?: bannerBtn.currentTitle ?: @"";
                        } else {
                            bannerText = bannerBtn.currentTitle ?: @"";
                        }
                    }
                    NSString *lastErr = [vc valueForKey:@"ownedLastError"];
                    NSArray *warns = [vc valueForKey:@"ownedLastWarnings"];
                    BOOL licSynced = [[vc valueForKey:@"ownedLicenseSynced"] boolValue];
                    BOOL sessRefreshed = [[vc valueForKey:@"ownedSessionRefreshed"] boolValue];
                    BOOL cacheExists = cachePath.length > 0 && [fm fileExistsAtPath:cachePath];
                    NSString *cacheBase = cachePath.lastPathComponent ?: @"";
                    BOOL ok = (items.count > 0) && !(lastErr.length > 0);
                    NSDictionary *(^decodeJwtMeta)(NSString *) = ^NSDictionary *(NSString *jwt) {
                        if (![jwt isKindOfClass:NSString.class] || !jwt.length) return @{};
                        NSArray<NSString *> *parts = [jwt componentsSeparatedByString:@"."];
                        if (parts.count < 2) return @{@"malformed": @YES};
                        NSMutableString *b64 = [parts[1] mutableCopy];
                        [b64 replaceOccurrencesOfString:@"-" withString:@"+" options:0 range:NSMakeRange(0, b64.length)];
                        [b64 replaceOccurrencesOfString:@"_" withString:@"/" options:0 range:NSMakeRange(0, b64.length)];
                        while (b64.length % 4 != 0) [b64 appendString:@"="];
                        NSData *pd = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
                        if (!pd.length) return @{@"malformed": @YES};
                        id obj = [NSJSONSerialization JSONObjectWithData:pd options:0 error:nil];
                        if (![obj isKindOfClass:NSDictionary.class]) return @{@"malformed": @YES};
                        NSDictionary *d = (NSDictionary *)obj;
                        return @{
                            @"exp": d[@"exp"] ?: @0,
                            @"iat": d[@"iat"] ?: @0,
                            @"aud": d[@"aud"] ?: @[],
                            @"per": d[@"per"] ?: @0,
                            @"rt_exp": d[@"rt_exp"] ?: @0,
                        };
                    };
                    NSMutableDictionary *sessionDiag = [NSMutableDictionary dictionary];
                    uint64_t nowUnix = (uint64_t)time(NULL);
                    sessionDiag[@"now_unix"] = @(nowUnix);
                    NSString *kcRaw = MCKeychainLoadSteamSessionJSON();
                    if (kcRaw.length > 0) {
                        id kcObj = [NSJSONSerialization JSONObjectWithData:[kcRaw dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
                        if ([kcObj isKindOfClass:NSDictionary.class]) {
                            NSDictionary *kc = (NSDictionary *)kcObj;
                            NSString *at = [kc[@"access_token"] isKindOfClass:NSString.class] ? kc[@"access_token"] : @"";
                            NSString *rt = [kc[@"refresh_token"] isKindOfClass:NSString.class] ? kc[@"refresh_token"] : @"";
                            NSString *an = [kc[@"account_name"] isKindOfClass:NSString.class] ? kc[@"account_name"] : @"";
                            NSDictionary *am = decodeJwtMeta(at);
                            NSDictionary *rm = decodeJwtMeta(rt);
                            sessionDiag[@"has_access"] = @(at.length > 0);
                            sessionDiag[@"has_refresh"] = @(rt.length > 0);
                            sessionDiag[@"same_token"] = @(at.length > 0 && [at isEqualToString:rt]);
                            sessionDiag[@"account_name_present"] = @(an.length > 0);
                            sessionDiag[@"access_exp"] = am[@"exp"] ?: @0;
                            sessionDiag[@"access_iat"] = am[@"iat"] ?: @0;
                            sessionDiag[@"access_aud"] = am[@"aud"] ?: @[];
                            sessionDiag[@"refresh_exp"] = rm[@"exp"] ?: @0;
                            sessionDiag[@"refresh_iat"] = rm[@"iat"] ?: @0;
                            sessionDiag[@"refresh_aud"] = rm[@"aud"] ?: @[];
                            sessionDiag[@"refresh_per"] = rm[@"per"] ?: @0;
                            sessionDiag[@"refresh_rt_exp"] = rm[@"rt_exp"] ?: @0;
                        }
                    }
                    NSDictionary *report = @{
                        @"ok": @(ok),
                        @"owned_count": @(items.count),
                        @"has_2106840": @(has2106840),
                        @"license_synced": @(licSynced),
                        @"session_refreshed": @(sessRefreshed),
                        @"cache_file": cacheBase,
                        @"cache_path_exists": @(cacheExists),
                        @"title_text": titleLbl.text ?: @"",
                        @"sync_banner_hidden": @(bannerBtn ? bannerBtn.hidden : YES),
                        @"sync_banner_text": bannerText ?: @"",
                        @"error": lastErr ?: @"",
                        @"warnings": [warns isKindOfClass:NSArray.class] ? warns : @[],
                        @"session_diag": sessionDiag,
                    };
                    writeJSON(@"e2e_steam_library_verify.json", report);
                    captureWin(vc.view.window, @"01_iphone_steam_library_fixed.png");
                });
            }];
        }];
        return;
    }

    if ([action isEqualToString:@"status"]) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *prefix = [[MCSteamCloudManager shared] winePrefixDirForGameDir:paraDir manifest:paraMan];
            NSString *missingReason = nil;
            BOOL hasDock = [[MCSteamOnlineHostManager shared] hasOnlineDockPayloadForPrefix:prefix missingReason:&missingReason];
            NSDictionary *cloudList = @{@"ok": @NO, @"status": @"not_signed_in"};
            NSDictionary *cloud1687950 = @{@"ok": @NO, @"status": @"not_signed_in"};
            NSDictionary *friendsRes = @{@"ok": @NO, @"cm_responded": @NO, @"friends_count": @0};
            if (sessJSON.length > 0) {
                char *cr = machbox_steam_cloud_fetch_list_json(2106840, 0, sessJSON.UTF8String, 6000);
                if (cr) {
                    NSData *cd = [NSData dataWithBytes:cr length:strlen(cr)];
                    machbox_free_string(cr);
                    id co = [NSJSONSerialization JSONObjectWithData:cd options:0 error:nil];
                    if ([co isKindOfClass:NSDictionary.class]) cloudList = co;
                }
                char *p5r = machbox_steam_cloud_fetch_list_json(1687950, 0, sessJSON.UTF8String, 6000);
                if (p5r) {
                    NSData *pd = [NSData dataWithBytes:p5r length:strlen(p5r)];
                    machbox_free_string(p5r);
                    id po = [NSJSONSerialization JSONObjectWithData:pd options:0 error:nil];
                    if ([po isKindOfClass:NSDictionary.class]) cloud1687950 = po;
                }
                char *fr = machbox_steam_friends_list_json(sessJSON.UTF8String, 6000);
                if (fr) {
                    NSData *fd = [NSData dataWithBytes:fr length:strlen(fr)];
                    machbox_free_string(fr);
                    id fo = [NSJSONSerialization JSONObjectWithData:fd options:0 error:nil];
                    if ([fo isKindOfClass:NSDictionary.class]) friendsRes = fo;
                }
            }
            const char *wsEnv = getenv("MC_LIVE_E2E_WS_APPID");
            uint32_t wsApp = (wsEnv && wsEnv[0]) ? (uint32_t)strtoul(wsEnv, NULL, 10) : 646570u;
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block NSDictionary *wsSummary = @{@"ok": @NO};
            [[MCSteamWorkshopManager shared] queryWorkshopAction:@"browse" appId:wsApp order:@"trend" query:@"" itemId:0
                                                      completion:^(BOOL ok, NSArray<NSDictionary *> *items, NSString *msg) {
                NSMutableArray *top = [NSMutableArray array];
                for (NSUInteger i = 0; i < MIN((NSUInteger)5, items.count); i++) {
                    NSDictionary *it = items[i];
                    [top addObject:@{
                        @"id": it[@"id"] ?: @0,
                        @"title": it[@"title"] ?: @"",
                        @"size_bytes": it[@"size_bytes"] ?: @0,
                        @"hcontent_file": it[@"hcontent_file"] ?: @0,
                        @"has_file_url": @([[it[@"file_url"] description] length] > 0),
                    }];
                }
                wsSummary = @{@"ok": @(ok), @"app_id": @(wsApp), @"count": @(items.count), @"message": msg ?: @"", @"top": top};
                dispatch_semaphore_signal(sem);
            }];
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)));

            NSDictionary *out = @{
                @"signed_in": @(sessJSON.length > 0),
                @"steam_id_masked": maskedSid,
                @"steam_id_exact_nonzero": @(sid > 0),
                @"para_prefix": prefix ?: @"",
                @"has_online_dock_payload": @(hasDock),
                @"online_dock_missing_reason": missingReason ?: @"",
                @"cloud_2106840": cloudList,
                @"cloud_1687950": cloud1687950,
                @"friends": friendsRes,
                @"workshop_probe": wsSummary,
            };
            writeJSON(@"e2e_live_status.json", out);
        });
        return;
    }

    if ([action isEqualToString:@"cloud_push"] || [action isEqualToString:@"cloud_pull"]) {
        NSString *dir = [action isEqualToString:@"cloud_push"] ? @"push" : @"pull";
        MCSteamCloudResolution pol = [dir isEqualToString:@"push"] ? MCSteamCloudResolutionPreferLocal : MCSteamCloudResolutionPreferCloud;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSDictionary *res = [[MCSteamCloudManager shared] executeSyncForGameDir:paraDir manifest:paraMan direction:dir policy:pol];
            writeJSON(@"e2e_cloud_result.json", res);
        });
        return;
    }

    if ([action isEqualToString:@"online_guard"]) {
        NSString *prefix = [[MCSteamCloudManager shared] winePrefixDirForGameDir:paraDir manifest:paraMan];
        NSError *err = nil;
        BOOL ok = [[MCSteamOnlineHostManager shared] prepareRuntimeForGameId:@"paranormasight_the_seven_mysteries_of_honjo"
                                                                       appId:@"2106840"
                                                                   prefixDir:prefix
                                                                        mode:MCSteamRuntimeModeOnlineMadeiraDock
                                                                       error:&err];
        const char *disEnv = getenv("MACHBOX_STEAM_BRIDGE_DISABLE");
        BOOL bridgeDisabled = (disEnv && disEnv[0] && strcmp(disEnv, "0") != 0);
        writeJSON(@"e2e_online_guard.json", @{
            @"prepare_returned_ok": @(ok),
            @"bridge_disabled_env_set": @(bridgeDisabled),
            @"error_reason": err.localizedDescription ?: @"",
            @"fallback_safe": @(!ok && !bridgeDisabled),
        });
        return;
    }

    if ([action isEqualToString:@"workshop_live"]) {
        const char *wsEnv = getenv("MC_LIVE_E2E_WS_APPID");
        uint32_t wsApp = (wsEnv && wsEnv[0]) ? (uint32_t)strtoul(wsEnv, NULL, 10) : 646570u;
        const char *dlEnv = getenv("MC_LIVE_E2E_WS_DOWNLOAD");
        BOOL doDownload = (dlEnv && strcmp(dlEnv, "1") == 0);
        NSString *wsGameDir = [docs stringByAppendingPathComponent:[NSString stringWithFormat:@"e2e_ws_test_%u", wsApp]];
        [fm createDirectoryAtPath:wsGameDir withIntermediateDirectories:YES attributes:nil error:nil];

        MCSteamWorkshopViewController *wsVC = [MCSteamWorkshopViewController new];
        wsVC.appId = wsApp;
        wsVC.gameTitle = [NSString stringWithFormat:@"Workshop %u", wsApp];
        wsVC.gameDir = wsGameDir;
        wsVC.modalPresentationStyle = UIModalPresentationOverFullScreen;
        UIWindow *hostWin = self.view.window;
        [self presentViewController:wsVC animated:NO completion:^{
            UISegmentedControl *seg = [wsVC valueForKey:@"modeSeg"];
            if ([seg isKindOfClass:UISegmentedControl.class]) {
                seg.selectedSegmentIndex = 1;
                [seg sendActionsForControlEvents:UIControlEventValueChanged];
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                captureWin(wsVC.view.window ?: hostWin, @"04_workshop_live_list.png");
                NSArray *items = [wsVC valueForKey:@"displayedItems"];
                NSMutableDictionary *report = [@{
                    @"app_id": @(wsApp),
                    @"fetched_count": @(items.count),
                    @"first_title": items.count ? ([items[0][@"title"] description] ?: @"") : @"",
                } mutableCopy];
                if (!doDownload || items.count == 0) {
                    writeJSON(@"e2e_workshop_result.json", report);
                    return;
                }
                NSDictionary *pick = nil;
                for (NSDictionary *it in items) {
                    uint64_t sz = [it[@"size_bytes"] unsignedLongLongValue];
                    if (sz > 0 && sz <= (15ULL * 1024ULL * 1024ULL)) {
                        pick = it;
                        break;
                    }
                }
                if (!pick) pick = items[0];
                report[@"picked_id"] = pick[@"id"] ?: @0;
                report[@"picked_title"] = pick[@"title"] ?: @"";
                report[@"picked_size"] = pick[@"size_bytes"] ?: @0;
                [[MCSteamWorkshopManager shared] downloadWorkshopItem:pick workshopRoot:wsGameDir completion:^(BOOL ok, NSString *msg) {
                    report[@"download_ok"] = @(ok);
                    report[@"download_message"] = msg ?: @"";
                    if (ok) {
                        uint64_t mid = [pick[@"id"] unsignedLongLongValue];
                        BOOL disOk = [[MCSteamWorkshopManager shared] setItemId:mid enabled:NO forAppId:wsApp workshopRoot:wsGameDir];
                        NSArray *afterDis = [[MCSteamWorkshopManager shared] loadLocalItemsForAppId:wsApp workshopRoot:wsGameDir];
                        BOOL enOk = [[MCSteamWorkshopManager shared] setItemId:mid enabled:YES forAppId:wsApp workshopRoot:wsGameDir];
                        NSString *itemDir = [wsGameDir stringByAppendingPathComponent:[NSString stringWithFormat:@"steamapps/workshop/content/%u/%llu", wsApp, (unsigned long long)mid]];
                        NSString *acfPath = [wsGameDir stringByAppendingPathComponent:[NSString stringWithFormat:@"steamapps/workshop/appworkshop_%u.acf", wsApp]];
                        report[@"disable_ok"] = @(disOk);
                        report[@"enable_ok"] = @(enOk);
                        report[@"local_count_while_disabled"] = @(afterDis.count);
                        report[@"item_dir_exists"] = @([fm fileExistsAtPath:itemDir]);
                        report[@"acf_exists"] = @([fm fileExistsAtPath:acfPath]);
                    }
                    writeJSON(@"e2e_workshop_result.json", report);
                }];
            });
        }];
        return;
    }

    if ([action isEqualToString:@"friends_live"]) {
        UIWindow *hostWin = self.view.window;
        __weak typeof(self) weakSelf = self;
        [[MCSteamOnlineHostManager shared] refreshFriendsWithCompletion:^(NSArray<NSDictionary *> *friends) {
            UIWindowScene *ws = hostWin.windowScene;
            if (ws) {
                [[MCUnifiedHUDController shared] attachToWindowScene:ws
                                                          engineKind:MB_ENGINE_X86_MADEIRA
                                                              gameId:@"2106840"
                                                           gameTitle:@"PARANORMASIGHT"
                                                          workingDir:paraDir
                                                             modeStr:@"x86_madeira"];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [[MCUnifiedHUDController shared] presentSteamFriendsTabForSelftest];
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        UIWindow *hudWin = nil;
                        for (UIWindow *cand in ws.windows) {
                            if (cand.windowLevel > hostWin.windowLevel && !cand.hidden) hudWin = cand;
                        }
                        UIWindow *target = hudWin ?: hostWin;
                        UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithBounds:target.bounds];
                        UIImage *img = [r imageWithActions:^(__unused UIGraphicsImageRendererContext *ctx) {
                            [hostWin drawViewHierarchyInRect:hostWin.bounds afterScreenUpdates:YES];
                            if (hudWin) [hudWin drawViewHierarchyInRect:hudWin.bounds afterScreenUpdates:YES];
                        }];
                        NSData *png = UIImagePNGRepresentation(img);
                        if (png) [png writeToFile:[shotDir stringByAppendingPathComponent:@"06_iphone_live_friends.png"] atomically:YES];
                        writeJSON(@"e2e_friends_result.json", @{
                            @"friends_count": @(friends.count),
                            @"friends": friends ?: @[],
                            @"top_bar_shot": @"06_iphone_live_friends.png",
                        });
                        [[MCUnifiedHUDController shared] detachHUD];
                        (void)weakSelf;
                    });
                });
            }
        }];
        return;
    }

    if ([action isEqualToString:@"clear_para_save"]) {
        NSString *prefix = [[MCSteamCloudManager shared] winePrefixDirForGameDir:paraDir manifest:paraMan];
        NSString *steamSavesDir = [prefix stringByAppendingPathComponent:@"drive_c/users/mobile/Documents/My Games/PARANORMASIGHT/Steam"];
        NSArray<NSString *> *subs = [fm contentsOfDirectoryAtPath:steamSavesDir error:nil] ?: @[];
        NSMutableArray *removed = [NSMutableArray array];
        for (NSString *sub in subs) {
            NSString *sf = [[steamSavesDir stringByAppendingPathComponent:sub] stringByAppendingPathComponent:@"save.bytes"];
            if ([fm fileExistsAtPath:sf]) {
                [fm removeItemAtPath:sf error:nil];
                [removed addObject:sub];
            }
        }
        writeJSON(@"e2e_clear_para_save.json", @{@"removed_steam_ids": removed, @"steam_saves_dir": steamSavesDir ?: @""});
        return;
    }

    if ([action isEqualToString:@"bb_savevault_restore"]) {
        NSString *bbDir = [MCGamesDir() stringByAppendingPathComponent:@"Bloodborne"];
        NSMutableDictionary *bbMan = [@{@"id": @"Bloodborne", @"name": @"Bloodborne", @"engine": @"bloodborne", @"save_rel": @"Documents/Games/Bloodborne/user/savedata"} mutableCopy];
        NSData *bmd = [NSData dataWithContentsOfFile:[bbDir stringByAppendingPathComponent:@"game_manifest.json"]];
        if (bmd) {
            id o = [NSJSONSerialization JSONObjectWithData:bmd options:0 error:nil];
            if ([o isKindOfClass:NSDictionary.class]) [bbMan addEntriesFromDictionary:o];
        }
        NSError *snapErr = nil;
        NSDictionary *snapMeta = MCSaveCreateSnapshot(bbDir, bbMan, @"e2e_bb_verify", NO, &snapErr);
        NSString *snapId = [snapMeta[@"snapshot_id"] description] ?: [snapMeta[@"id"] description] ?: @"";
        BOOL snapOk = (snapMeta != nil && snapId.length > 0);
        NSDictionary *preBackup = nil;
        NSError *restErr = nil;
        BOOL restOk = NO;
        if (snapOk) {
            restOk = MCSaveRollbackToSnapshot(bbDir, bbMan, snapId, &preBackup, &restErr);
        }
        writeJSON(@"e2e_bb_savevault.json", @{
            @"snapshot_ok": @(snapOk),
            @"snapshot_id": snapId,
            @"snapshot_error": snapErr.localizedDescription ?: @"",
            @"restore_ok": @(restOk),
            @"restore_error": restErr.localizedDescription ?: @"",
            @"pre_backup_id": [preBackup[@"snapshot_id"] description] ?: [preBackup[@"id"] description] ?: @"",
        });
        return;
    }

    if ([action isEqualToString:@"bb_clear_save"]) {
        NSString *bbSaveDir = [MCGamesDir() stringByAppendingPathComponent:@"Bloodborne/user/savedata"];
        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:bbSaveDir error:nil] ?: @[];
        NSMutableArray<NSString *> *removed = [NSMutableArray array];
        for (NSString *item in items) {
            NSString *full = [bbSaveDir stringByAppendingPathComponent:item];
            if ([fm removeItemAtPath:full error:nil]) {
                [removed addObject:item];
            }
        }
        NSArray<NSString *> *after = [fm contentsOfDirectoryAtPath:bbSaveDir error:nil] ?: @[];
        writeJSON(@"e2e_bb_clear_save.json", @{
            @"save_dir": bbSaveDir ?: @"",
            @"removed_items": removed,
            @"remaining_count": @(after.count),
        });
        return;
    }

    if ([action isEqualToString:@"bb_restore_snapshot"]) {
        NSString *bbDir = [MCGamesDir() stringByAppendingPathComponent:@"Bloodborne"];
        NSMutableDictionary *bbMan = [@{@"id": @"Bloodborne", @"name": @"Bloodborne", @"engine": @"bloodborne", @"save_rel": @"Documents/Games/Bloodborne/user/savedata"} mutableCopy];
        NSData *bmd = [NSData dataWithContentsOfFile:[bbDir stringByAppendingPathComponent:@"game_manifest.json"]];
        if (bmd) {
            id o = [NSJSONSerialization JSONObjectWithData:bmd options:0 error:nil];
            if ([o isKindOfClass:NSDictionary.class]) [bbMan addEntriesFromDictionary:o];
        }
        const char *sidEnv = getenv("MC_LIVE_E2E_SNAP_ID");
        NSString *snapId = (sidEnv && sidEnv[0]) ? @(sidEnv) : @"";
        NSDictionary *preBackup = nil;
        NSError *restErr = nil;
        BOOL restOk = NO;
        if (snapId.length > 0) {
            restOk = MCSaveRollbackToSnapshot(bbDir, bbMan, snapId, &preBackup, &restErr);
        }
        writeJSON(@"e2e_bb_restore_snapshot.json", @{
            @"snapshot_id": snapId,
            @"restore_ok": @(restOk),
            @"restore_error": restErr.localizedDescription ?: @"",
            @"pre_backup_id": [preBackup[@"snapshot_id"] description] ?: [preBackup[@"id"] description] ?: @"",
        });
        return;
    }
}

- (void)runSteamSuiteSelftestAndShots {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:@"mc_steam_suite_selftest"];
    [fm removeItemAtPath:tmp error:nil];
    [fm createDirectoryAtPath:tmp withIntermediateDirectories:YES attributes:nil error:nil];

    // Module 1: UFS plan + 0-byte push block + conflict policies + pre_steam_cloud_pull snapshot
    NSString *gameDir = [tmp stringByAppendingPathComponent:@"game_2106840"];
    NSString *remDir = [[gameDir stringByAppendingPathComponent:@"steam_remote_storage"] stringByAppendingPathComponent:@"2106840"];
    [fm createDirectoryAtPath:remDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSDictionary *manifest = @{@"id": @"steam_2106840", @"steam_app_id": @"2106840", @"execution_mode": @"arm_native", @"name": @"Steam Suite Demo"};
    NSArray *cloudOnly = @[@{@"path": @"slot1.sav", @"sha1_hex": @"a9993e364706816aba3e25717850c26c9cd0d89d", @"timestamp": @200, @"size": @3, @"persist_state": @0}];
    NSDictionary *emptyPlan = [[MCSteamCloudManager shared] evaluateLocalPlanForGameDir:gameDir manifest:manifest cloudFiles:cloudOnly lastSyncedManifestSha:nil policy:MCSteamCloudResolutionPreferLocal];
    BOOL zeroByteBlocked = [emptyPlan[@"plan"][@"push_blocked_empty_local"] boolValue];
    [@"local-save-bytes" writeToFile:[remDir stringByAppendingPathComponent:@"slot1.sav"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSDictionary *snapMeta = nil;
    BOOL snapOk = [[MCSteamCloudManager shared] createPrePullSnapshotForGameId:@"steam_suite_selftest" saveDir:remDir outMeta:&snapMeta];
    NSDictionary *skipPlan = [[MCSteamCloudManager shared] evaluateLocalPlanForGameDir:gameDir manifest:manifest cloudFiles:cloudOnly lastSyncedManifestSha:nil policy:MCSteamCloudResolutionSkip];
    BOOL conflictSkipOk = [[skipPlan[@"plan"][@"status"] description] isEqualToString:@"skipped"];

    // Module 2: 4 synthetic mods (3 enabled / 1 disabled) + appworkshop_<appid>.acf + ARM symlink
    NSString *wsBase = [gameDir stringByAppendingPathComponent:@"steamapps/workshop"];
    NSString *contentBase = [wsBase stringByAppendingPathComponent:@"content/2106840"];
    NSMutableArray *items = [NSMutableArray array];
    for (int i = 0; i < 4; i++) {
        uint64_t mid = 1001 + (uint64_t)i;
        NSString *mdir = [contentBase stringByAppendingPathComponent:[NSString stringWithFormat:@"%llu", (unsigned long long)mid]];
        [fm createDirectoryAtPath:mdir withIntermediateDirectories:YES attributes:nil error:nil];
        [@"mod" writeToFile:[mdir stringByAppendingPathComponent:@"mod.dat"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        [items addObject:@{
            @"id": @(mid),
            @"title": [NSString stringWithFormat:@"Workshop Mod %d (%@)", i + 1, i < 3 ? @"Enabled" : @"Disabled"],
            @"enabled": (i < 3 ? @YES : @NO),
            @"installed": @YES,
            @"size_bytes": @1024,
            @"time_updated": @(1700000000 + i),
            @"manifest_id": @(9000 + i),
        }];
    }
    NSData *mData = [NSJSONSerialization dataWithJSONObject:@{@"app_id": @2106840, @"items": items} options:NSJSONWritingPrettyPrinted error:nil];
    [mData writeToFile:[wsBase stringByAppendingPathComponent:@"machbox_workshop_manifest.json"] atomically:YES];
    NSArray *loadedMods = [[MCSteamWorkshopManager shared] loadLocalItemsForAppId:2106840 workshopRoot:gameDir];
    NSInteger enabledMods = 0;
    for (NSDictionary *lm in loadedMods) {
        if ([lm[@"enabled"] boolValue]) enabledMods++;
    }
    NSString *armLink = [[MCSteamWorkshopManager shared] prepareArmWorkshopSymlinkForAppId:2106840 workshopRoot:gameDir gameDir:gameDir];
    BOOL wsOk = (loadedMods.count == 4) && (enabledMods == 3) && (armLink.length > 0);

    // Module 3: OfflineBridge default + steamwebhelper blocker + +connect_lobby IPC + terminate sync
    NSString *prefixDir = [tmp stringByAppendingPathComponent:@"prefix"];
    MCSteamRuntimeMode defMode = [[MCSteamOnlineHostManager shared] runtimeModeForGameId:@"__selftest_default__"];
    BOOL blockerOk = [[MCSteamOnlineHostManager shared] applySteamWebHelperBlockerToPrefix:prefixDir];
    BOOL lobbyOk = [[MCSteamOnlineHostManager shared] acceptLobbyInvite:@"109775240001" forFriend:@"Alice"];
    MCSteamOnlineHostTerminateSync();
    BOOL onlineOk = (defMode == MCSteamRuntimeModeOfflineBridge) && blockerOk && lobbyOk;

    BOOL allPass = zeroByteBlocked && snapOk && conflictSkipOk && wsOk && onlineOk;
    NSDictionary *report = @{
        @"ok": @(allPass),
        @"zero_byte_blocked": @(zeroByteBlocked),
        @"pre_pull_snapshot_ok": @(snapOk),
        @"conflict_skip_ok": @(conflictSkipOk),
        @"workshop_count": @(loadedMods.count),
        @"workshop_enabled_count": @(enabledMods),
        @"arm_workshop_link_ok": @(armLink.length > 0),
        @"default_offline_bridge": @(defMode == MCSteamRuntimeModeOfflineBridge),
        @"steamwebhelper_blocker_ok": @(blockerOk),
        @"lobby_ipc_ok": @(lobbyOk),
    };
    NSData *repData = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:nil];
    [repData writeToFile:[docs stringByAppendingPathComponent:@"steam_suite_selftest.json"] atomically:YES];
    fprintf(stderr, "[MC_STEAM_SUITE_SELFTEST] %s zero_byte=%d snap=%d skip=%d ws=%d online=%d\n",
            allPass ? "PASS" : "FAIL", zeroByteBlocked, snapOk, conflictSkipOk, wsOk, onlineOk);
    fflush(stderr);

    const char *shotEnv = getenv("MC_STEAM_SUITE_UI_SHOT");
    if (!shotEnv || strcmp(shotEnv, "all") != 0) return;

    NSString *shotDir = [docs stringByAppendingPathComponent:@"steam_suite_shots"];
    [fm createDirectoryAtPath:shotDir withIntermediateDirectories:YES attributes:nil error:nil];
    void (^captureTargetWindow)(UIWindow *, NSString *) = ^(UIWindow *w, NSString *name) {
        if (!w) return;
        UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithBounds:w.bounds];
        UIImage *img = [r imageWithActions:^(__unused UIGraphicsImageRendererContext *ctx) {
            [w drawViewHierarchyInRect:w.bounds afterScreenUpdates:YES];
        }];
        NSData *png = UIImagePNGRepresentation(img);
        if (png) [png writeToFile:[shotDir stringByAppendingPathComponent:name] atomically:YES];
    };
    UIWindow *hostWindow = self.view.window;

    // Shot 1: Game Detail menu with Steam Cloud / Workshop / Runtime Mode
    MCGameEntry *demo = [MCGameEntry new];
    demo.gameId = @"steam_2106840";
    demo.dirPath = gameDir;
    demo.manifest = @{@"id": @"steam_2106840", @"steam_app_id": @"2106840", @"name": @"Steam Suite Demo", @"execution_mode": @"x86_madeira"};
    [self presentGameMenuForEntry:demo];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        captureTargetWindow(hostWindow, @"detail.png");
        [self dismissViewControllerAnimated:NO completion:^{
            // Shot 2: Workshop VC populated with the 4 synthetic mods
            MCSteamWorkshopViewController *wsVC = [MCSteamWorkshopViewController new];
            wsVC.appId = 2106840;
            wsVC.gameTitle = @"Steam Suite Demo";
            wsVC.gameDir = gameDir;
            wsVC.modalPresentationStyle = UIModalPresentationOverFullScreen;
            [self presentViewController:wsVC animated:NO completion:^{
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    captureTargetWindow(wsVC.view.window ?: hostWindow, @"workshop.png");
                    [self dismissViewControllerAnimated:NO completion:^{
                        // Shot 3: MCUnifiedHUD expanded on 👥 Friends & Online tab
                        UIWindowScene *ws = hostWindow.windowScene;
                        if (ws) {
                            [[MCUnifiedHUDController shared] attachToWindowScene:ws
                                                                      engineKind:MB_ENGINE_X86_MADEIRA
                                                                          gameId:@"2106840"
                                                                       gameTitle:@"Steam Suite Demo"
                                                                      workingDir:gameDir
                                                                         modeStr:@"x86_madeira"];
                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                [[MCUnifiedHUDController shared] presentSteamFriendsTabForSelftest];
                                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                    UIWindow *hudWin = nil;
                                    for (UIWindow *cand in ws.windows) {
                                        if (cand.windowLevel > hostWindow.windowLevel && !cand.hidden) {
                                            hudWin = cand;
                                        }
                                    }
                                    UIWindow *target = hudWin ?: hostWindow;
                                    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithBounds:target.bounds];
                                    UIImage *img = [r imageWithActions:^(__unused UIGraphicsImageRendererContext *ctx) {
                                        [hostWindow drawViewHierarchyInRect:hostWindow.bounds afterScreenUpdates:YES];
                                        if (hudWin) [hudWin drawViewHierarchyInRect:hudWin.bounds afterScreenUpdates:YES];
                                    }];
                                    NSData *png = UIImagePNGRepresentation(img);
                                    if (png) [png writeToFile:[shotDir stringByAppendingPathComponent:@"hud_friends.png"] atomically:YES];
                                    fprintf(stderr, "[MC_STEAM_SUITE_UI_SHOT] DONE\n");
                                    fflush(stderr);
                                    [[MCUnifiedHUDController shared] detachHUD];
                                });
                            });
                        }
                    }];
                });
            }];
        }];
    });
}

- (void)openSteamStore {
    MCSteamStoreViewController *vc = [MCSteamStoreViewController new];
    vc.appSupportDir = MCAppSupportDir();
    vc.gamesDir = MCGamesDir();
    if (self.selectedIndex < (NSInteger)self.games.count) {
        vc.accentColor = self.games[(NSUInteger)self.selectedIndex].artwork.accentColor;
    }
    __weak typeof(self) weakSelf = self;
    vc.onLibraryUpdated = ^{
        [weakSelf reloadLibrary];
    };
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    vc.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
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

- (void)openSaveVaultForSelectedGame {
    if (self.selectedIndex < (NSInteger)self.games.count && self.games.count) {
        [self openSaveVaultForEntry:self.games[(NSUInteger)self.selectedIndex]];
    } else {
        [self openSaveVaultForEntry:nil];
    }
}

- (void)openSaveVaultForEntry:(MCGameEntry * _Nullable)g {
    MCSaveVaultViewController *vc = [MCSaveVaultViewController new];
    if (g) {
        vc.gameId = g.gameId;
        vc.gameName = g.manifest[@"name"] ?: g.gameId;
        vc.gameDir = g.dirPath;
        vc.manifest = g.manifest;
        vc.accentColor = g.artwork.accentColor;
    } else {
        vc.gameId = @"machbox_vault";
        vc.gameName = @"MachBox";
        if (self.selectedIndex < (NSInteger)self.games.count) {
            vc.accentColor = self.games[(NSUInteger)self.selectedIndex].artwork.accentColor;
        }
    }
    __weak typeof(self) weakSelf = self;
    vc.onPickCloudFolder = ^{ [weakSelf pickCloudFolder]; };
    vc.onOpenLanCompanion = ^{ [weakSelf openLanCompanion]; };
    vc.onStateChanged = ^{ [weakSelf updateStatusUI]; };
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    vc.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)openSelectedGameControlCenter {
    if (self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)self.games.count) {
        MCGameEntry *g = self.games[(NSUInteger)self.selectedIndex];
        if ([[g.manifest[@"execution_mode"] description] isEqualToString:@"bb_native"]) {
            /* Bloodborne launcher features now live inside the native Control Center tab 3. */
            [self openGraphicsSettingsAtTab:3 focusItemId:nil];
            return;
        }
    }
    [self openGraphicsSettingsAtTab:0 focusItemId:nil];
}

- (void)openGraphicsSettings {
    if (self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)self.games.count) {
        MCGameEntry *g = self.games[(NSUInteger)self.selectedIndex];
        if ([[g.manifest[@"execution_mode"] description] isEqualToString:@"bb_native"]) {
            [self openSelectedGameControlCenter];
            return;
        }
    }
    [self openGraphicsSettingsAtTab:0 focusItemId:nil];
}

- (void)openHapticsSettingsTab {
    MCHapticImpact(UIImpactFeedbackStyleLight);
    [self openGraphicsSettingsAtTab:2 focusItemId:nil];
}

- (void)openGraphicsSettingsAtTab:(NSInteger)tabIdx {
    [self openGraphicsSettingsAtTab:tabIdx focusItemId:nil];
}

- (void)openGraphicsSettingsAtTab:(NSInteger)tabIdx focusItemId:(nullable NSString *)focusId {
    [self openGraphicsSettingsAtTab:tabIdx focusItemId:focusId entry:nil];
}

- (void)openGraphicsSettingsAtTab:(NSInteger)tabIdx
                      focusItemId:(nullable NSString *)focusId
                            entry:(nullable MCGameEntry *)explicitEntry {
    MCGraphicsSettingsViewController *vc = [MCGraphicsSettingsViewController new];
    vc.initialTabIndex = tabIdx;
    vc.initialFocusItemId = focusId;
    MCGameEntry *game = explicitEntry;
    if (!game && self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)self.games.count) {
        game = self.games[(NSUInteger)self.selectedIndex];
    }
    if (game) {
        vc.accentColor = game.artwork.accentColor;
        if ([[game.manifest[@"execution_mode"] description] isEqualToString:@"bb_native"]) {
            vc.bbDataDir = game.dirPath;
            MCPreflightMemoryStatus memSt = MCPreflightCheckMemoryForMode(@"bb_native", NO);
            vc.bbHighMemoryAvailable = (memSt.availableMB >= 4608ULL);
        }
    }
    __weak typeof(self) weakSelf = self;
    vc.onSettingsChanged = ^{
        [weakSelf updateStatusUI];
        [weakSelf refreshHeroSpotlight];
    };
    vc.onLanguageChanged = ^(NSInteger selectedTab) {
        [weakSelf dismissViewControllerAnimated:NO completion:^{
            [weakSelf openGraphicsSettingsAtTab:selectedTab focusItemId:@"language"];
        }];
    };
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    vc.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [self presentViewController:vc animated:(tabIdx == 0 && !focusId.length) completion:nil];
}

- (void)openTouchMouseSelectorForEntry:(MCGameEntry *)g {
    NSString *title = g.manifest[@"name"] ?: g.gameId;
    MachBoxTouchMouseMode curMode = [[MCTouchMouseController shared] persistedModeForGameId:g.gameId workingDir:g.dirPath];
    NSArray<NSString *> *symbols = @[@"hand.tap.fill", @"rectangle.and.hand.point.up.left.filled", @"view.3d", @"sparkles"];
    NSMutableArray<MCActionMenuItem *> *modeItems = [NSMutableArray arrayWithCapacity:4];
    __weak typeof(self) weakSelf = self;
    for (uint32_t i = 0; i < 4; i++) {
        MachBoxTouchMouseMode m = (MachBoxTouchMouseMode)i;
        BOOL selected = (m == curMode);
        NSString *mTitle = selected
            ? [NSString stringWithFormat:@"✓ %@", [MCTouchMouseController titleForMode:m]]
            : [MCTouchMouseController titleForMode:m];
        NSString *sym = selected ? @"checkmark.circle.fill" : symbols[i];
        [modeItems addObject:[MCActionMenuItem itemWithTitle:mTitle
                                                    subtitle:[MCTouchMouseController hintForMode:m]
                                                  symbolName:sym
                                                 destructive:NO
                                                     handler:^{
            [[MCTouchMouseController shared] setMode:m persistForGameId:g.gameId workingDir:g.dirPath];
            [weakSelf reloadLibrary];
            [weakSelf presentGameMenuForEntry:g];
        }]];
    }
    [self presentMenuWithTitle:@"触屏鼠标"
                      subtitle:[NSString stringWithFormat:@"「%@」当前：%@", title, [MCTouchMouseController titleForMode:curMode]]
                         items:modeItems];
}

- (void)presentGameMenuForEntry:(MCGameEntry *)g {
    NSString *title = g.manifest[@"name"] ?: g.gameId;
    NSString *sub = g.needsResign
        ? MCLoc(@"当前需使用同团队 .p12 重签后启动", @"Requires re-signing with a matching-team .p12 cert before launch")
        : [NSString stringWithFormat:@"Bundle ID: %@", g.manifest[@"bundle_id"] ?: g.gameId];

    MachBoxTouchMouseMode curTouchMode = [[MCTouchMouseController shared] persistedModeForGameId:g.gameId workingDir:g.dirPath];
    __weak typeof(self) weakSelf = self;
    NSMutableArray<MCActionMenuItem *> *items = [NSMutableArray arrayWithArray:@[
        [MCActionMenuItem itemWithTitle:[NSString stringWithFormat:@"触屏鼠标 · %@", [MCTouchMouseController titleForMode:curTouchMode]]
                               subtitle:[MCTouchMouseController hintForMode:curTouchMode]
                             symbolName:@"hand.tap.fill"
                            destructive:NO
                                handler:^{ [weakSelf openTouchMouseSelectorForEntry:g]; }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"立即启动游戏", @"Launch Game")
                               subtitle:MCLoc(@"应用超分/锁帧/插帧并在启动前自动拉取云存档", @"Applies MetalFX/Pacing/HDR & pulls cloud saves before launch")
                             symbolName:@"play.fill"
                            destructive:NO
                                handler:^{ [weakSelf launchGame:g coldBoot:NO]; }],
        [MCActionMenuItem itemWithTitle:MCLoc(@"存档保险箱与一键回滚", @"Save Vault & 1-Click Rollback")
                               subtitle:MCCloudStatusSummary()
                             symbolName:@"lock.shield.fill"
                            destructive:NO
                                handler:^{ [weakSelf openSaveVaultForEntry:g]; }],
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
    if ([[g.manifest[@"execution_mode"] description] isEqualToString:@"bb_native"]) {
        [items insertObject:[MCActionMenuItem itemWithTitle:MCLoc(@"《血源》引擎与补丁（控制中心）", @"Bloodborne Engine & Patches (Control Center)")
                                                   subtitle:MCLoc(@"CPU/JIT、MetalFX、特效、触感与存档备份（原生第 4 分页）", @"CPU/JIT, MetalFX, effects, haptics and save backup (native tab 4)")
                                                 symbolName:@"sparkles.tv"
                                                destructive:NO
                                                    handler:^{
            [weakSelf openGraphicsSettingsAtTab:3 focusItemId:nil entry:g];
        }] atIndex:1];
    }
    if (g.l1l2ArmReady && g.l1l2RunnerKind.length > 0) {
        NSString *effL1Mode = nil;
        NSString *effL1Runner = nil;
        BOOL currentlyArm = MCEffectiveUseL1L2ArmForEntry(g, &effL1Mode, &effL1Runner);
        BOOL runnerInstalled = (MCResolveRunnerDylibForL1L2Kind(g.l1l2RunnerKind).length > 0);
        NSString *beTitle = currentlyArm
            ? MCLoc(@"运行后端：原生 ARM64 换壳（免JIT）", @"Backend: Native ARM64 Shell (Zero-JIT)")
            : MCLoc(@"运行后端：x86 Wine+FEX 兼容模式", @"Backend: x86 Wine+FEX Compat");
        NSString *beSub = currentlyArm
            ? [NSString stringWithFormat:MCLoc(@"已识别 %@ · 点此切回 x86 Wine+FEX（正交独立，不改动其他开关）",
                                               @"Detected %@ · Tap to switch to x86 Wine+FEX (orthogonal)"),
               g.l1l2EngineLabel ?: g.l1l2RunnerKind]
            : (runnerInstalled
               ? MCLoc(@"点此切换至原生 ARM64 换壳（免JIT）（正交独立，不改动其他开关）",
                       @"Tap to switch to Native ARM64 Shell (Zero-JIT, orthogonal)")
               : MCLoc(@"未检测到对应 ARM64 Runner 动态库", @"ARM64 runner dylib not installed"));
        [items insertObject:[MCActionMenuItem itemWithTitle:beTitle
                                                   subtitle:beSub
                                                 symbolName:@"arrow.left.arrow.right.circle.fill"
                                                destructive:NO
                                                    handler:^{
            if (!currentlyArm && !runnerInstalled) {
                [weakSelf showAlert:MCLoc(@"缺少 Runner 动态库", @"Runner Dylib Missing")
                            message:[NSString stringWithFormat:@"Documents/Runners/ (%@)", g.l1l2RunnerKind]];
                return;
            }
            MCSetBackendOverrideForGameId(g.gameId, currentlyArm ? @"x86" : @"arm");
            [weakSelf reloadLibrary];
            [weakSelf refreshHeroSpotlight];
            [weakSelf presentGameMenuForEntry:g];
        }] atIndex:1];
    }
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
    NSString *menuSteamAppId = [[MCSteamCloudManager shared] steamAppIdFromManifest:g.manifest];
    if (menuSteamAppId.length > 0) {
        BOOL scOn = [[MCSteamCloudManager shared] isCloudEnabledForGameId:g.gameId];
        [items addObject:[MCActionMenuItem itemWithTitle:(scOn ? MCLoc(@"Steam 云存档：已开启（点此关闭）", @"Steam Cloud: ON (Tap to Disable)")
                                                               : MCLoc(@"Steam 云存档：已关闭（点此开启）", @"Steam Cloud: OFF (Tap to Enable)"))
                                                subtitle:MCLoc(@"启动前 <=3.5s 检查，覆写前自动 SaveVault 快照", @"<=3.5s pre-launch check; SaveVault snapshot before PULL")
                                              symbolName:@"cloud.fill"
                                             destructive:NO
                                                 handler:^{
            [[MCSteamCloudManager shared] setCloudEnabled:!scOn forGameId:g.gameId];
            [weakSelf presentGameMenuForEntry:g];
        }]];
        [items addObject:[MCActionMenuItem itemWithTitle:MCLoc(@"立即云同步 (Steam Cloud)", @"Sync Steam Cloud Now")
                                                subtitle:MCLoc(@"零 steam.exe 开销 · 空目录防误推保护", @"Zero steam.exe overhead · empty-dir push guard")
                                              symbolName:@"arrow.triangle.2.circlepath.icloud"
                                             destructive:NO
                                                 handler:^{
            [[MCSteamCloudManager shared] preLaunchSyncForGameDir:g.dirPath manifest:g.manifest hostVC:weakSelf completion:^(__unused BOOL ok, __unused NSString *status, NSString *summary) {
                [weakSelf showAlert:MCLoc(@"Steam 云同步", @"Steam Cloud Sync") message:summary];
            }];
        }]];
        [items addObject:[MCActionMenuItem itemWithTitle:MCLoc(@"🧩 创意工坊 (Workshop)", @"🧩 Steam Workshop")
                                                subtitle:[NSString stringWithFormat:@"AppID %@", menuSteamAppId]
                                              symbolName:@"puzzlepiece.extension.fill"
                                             destructive:NO
                                                 handler:^{
            [weakSelf openWorkshopForEntry:g];
        }]];
    }
    NSString *menuExecMode = [[g.manifest[@"execution_mode"] description] lowercaseString] ?: @"";
    if ([menuExecMode isEqualToString:@"x86_madeira"]) {
        MCSteamRuntimeMode curRt = [[MCSteamOnlineHostManager shared] runtimeModeForGameId:g.gameId];
        MCSteamRuntimeMode nextRt = (curRt == MCSteamRuntimeModeOfflineBridge)
            ? MCSteamRuntimeModeOnlineMadeiraDock
            : MCSteamRuntimeModeOfflineBridge;
        [items addObject:[MCActionMenuItem itemWithTitle:[NSString stringWithFormat:MCLoc(@"Steam 运行时：%@", @"Steam Runtime: %@"),
                                                          [[MCSteamOnlineHostManager shared] displayNameForMode:curRt]]
                                                subtitle:MCLoc(@"默认轻量离线桥接 (0 额外进程)；按需切换正版联机宿主", @"Default OfflineBridge (0 daemons); opt-in OnlineMadeiraDock")
                                              symbolName:@"person.2.wave.2.fill"
                                             destructive:NO
                                                 handler:^{
            NSString *rtPrefix = [[MCSteamCloudManager shared] winePrefixDirForGameDir:g.dirPath manifest:g.manifest];
            if (nextRt == MCSteamRuntimeModeOnlineMadeiraDock) {
                NSString *missingReason = nil;
                if (![[MCSteamOnlineHostManager shared] hasOnlineDockPayloadForPrefix:rtPrefix missingReason:&missingReason]) {
                    [[MCSteamOnlineHostManager shared] setRuntimeMode:MCSteamRuntimeModeOfflineBridge forGameId:g.gameId];
                    [weakSelf showAlert:MCLoc(@"未检测到联机载荷", @"Online Host Payload Missing")
                                message:missingReason ?: MCLoc(@"已保持离线桥接防崩溃。", @"Keeping OfflineBridge safely.")];
                    return;
                }
            }
            if (nextRt == MCSteamRuntimeModeOnlineMadeiraDock && [[MCSteamOnlineHostManager shared] requiresLowMemoryWarning]) {
                UIAlertController *warn = [UIAlertController alertControllerWithTitle:MCLoc(@"8 GB 内存提示", @"8 GB Memory Notice")
                                                                              message:MCLoc(@"开启「正版联机宿主 (Madeira Dock)」会加载官方网络堆栈。已自动阻断 steamwebhelper.exe 与 Overlay，并在退出时强制回收子进程。确认开启？",
                                                                                            @"Online Host (Madeira Dock) loads the official networking stack. steamwebhelper.exe & Overlay are blocked and processes are cleaned on exit. Enable?")
                                                                       preferredStyle:UIAlertControllerStyleAlert];
                [warn addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
                [warn addAction:[UIAlertAction actionWithTitle:MCLoc(@"确认开启", @"Enable") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction * _Nonnull a) {
                    [[MCSteamOnlineHostManager shared] setRuntimeMode:nextRt forGameId:g.gameId];
                    [weakSelf presentGameMenuForEntry:g];
                }]];
                [weakSelf presentViewController:warn animated:YES completion:nil];
            } else {
                [[MCSteamOnlineHostManager shared] setRuntimeMode:nextRt forGameId:g.gameId];
                [weakSelf presentGameMenuForEntry:g];
            }
        }]];
        NSString *curDrm = [[g.manifest[@"drm_profile"] description] lowercaseString] ?: @"";
        BOOL denuvoOn = [curDrm isEqualToString:@"denuvo_x64"];
        [items addObject:[MCActionMenuItem itemWithTitle:(denuvoOn ? MCLoc(@"🛡 D加密正版兼容模式：已开启（点此关闭）", @"🛡 Denuvo Compat Mode: ON (Tap to Disable)")
                                                                   : MCLoc(@"🛡 D加密正版兼容模式：已关闭（点此开启）", @"🛡 Denuvo Compat Mode: OFF (Tap to Enable)"))
                                                subtitle:MCLoc(@"固定 Windows 硬件指纹 · TokenVault 备份 · 反调试隐身 · SMC 追踪", @"Constant HW fingerprint · TokenVault backup · anti-debug · SMC track")
                                              symbolName:@"shield.checkered"
                                             destructive:NO
                                                 handler:^{
            NSString *mp = [g.dirPath stringByAppendingPathComponent:@"game_manifest.json"];
            NSData *md = [NSData dataWithContentsOfFile:mp];
            NSMutableDictionary *mut = [NSMutableDictionary dictionary];
            if (md.length) {
                id obj = [NSJSONSerialization JSONObjectWithData:md options:NSJSONReadingMutableContainers error:nil];
                if ([obj isKindOfClass:NSMutableDictionary.class]) mut = (NSMutableDictionary *)obj;
            }
            mut[@"drm_profile"] = denuvoOn ? @"none" : @"denuvo_x64";
            NSData *out = [NSJSONSerialization dataWithJSONObject:mut options:NSJSONWritingPrettyPrinted error:nil];
            if (out.length) [out writeToFile:mp atomically:YES];
            [weakSelf reloadLibrary];
            [weakSelf presentGameMenuForEntry:g];
        }]];
        NSUserDefaults *udTier = NSUserDefaults.standardUserDefaults;
        NSDictionary *tierMap = [udTier dictionaryForKey:@"MCPerGameX86PerfTiers"];
        NSString *curTier = (g.gameId.length ? tierMap[g.gameId] : nil);
        if (![curTier isKindOfClass:NSString.class] || !curTier.length) {
            curTier = [udTier stringForKey:@"MCX86PerfTier"] ?: @"auto";
        }
        NSString *tl = curTier.lowercaseString;
        NSString *nextTier = [tl isEqualToString:@"auto"] ? @"fast" : ([tl isEqualToString:@"fast"] ? @"strict" : @"auto");
        NSString *tierTitle = [tl isEqualToString:@"fast"]
            ? MCLoc(@"⚡ 转译性能档位：极速帧率 (关TSO)", @"⚡ Translation Tier: Max Speed (NoTSO)")
            : ([tl isEqualToString:@"strict"]
                ? MCLoc(@"⚡ 转译性能档位：严格兼容 (开TSO+mtrack)", @"⚡ Translation Tier: Strict (TSO+mtrack)")
                : MCLoc(@"⚡ 转译性能档位：自动最优 (推荐)", @"⚡ Translation Tier: Auto Optimal"));
        [items addObject:[MCActionMenuItem itemWithTitle:tierTitle
                                                subtitle:MCLoc(@"点此循环切换：自动最优 → 极速帧率 → 严格兼容（下次启动生效）",
                                                               @"Tap to cycle: Auto Optimal → Max Speed → Strict Compat")
                                              symbolName:@"bolt.circle.fill"
                                             destructive:NO
                                                 handler:^{
            NSUserDefaults *udW = NSUserDefaults.standardUserDefaults;
            [udW setObject:nextTier forKey:@"MCX86PerfTier"];
            if (g.gameId.length) {
                NSMutableDictionary *mutT = [[udW dictionaryForKey:@"MCPerGameX86PerfTiers"] mutableCopy] ?: [NSMutableDictionary dictionary];
                mutT[g.gameId] = nextTier;
                [udW setObject:mutT forKey:@"MCPerGameX86PerfTiers"];
            }
            [udW synchronize];
            [weakSelf presentGameMenuForEntry:g];
        }]];
        [items addObject:[MCActionMenuItem itemWithTitle:MCLoc(@"下载/校验官方 Steam 客户端组件 (~73 MB)", @"Download/Verify Official Steam Client Components (~73 MB)")
                                                subtitle:MCLoc(@"从 Valve 官方 CDN 拉取并 SHA-256 校验，按需部署至本游戏 Wine 前缀", @"Fetch from Valve CDN with SHA-256 verify & install into prefix")
                                              symbolName:@"arrow.down.circle.fill"
                                             destructive:NO
                                                 handler:^{
            NSString *rtPrefix = [[MCSteamCloudManager shared] winePrefixDirForGameDir:g.dirPath manifest:g.manifest];
            NSString *cacheRoot = [MCAppSupportDir() stringByAppendingPathComponent:@"steam_client_components"];
            [weakSelf showAlert:MCLoc(@"正在下载/校验组件", @"Downloading/Verifying Components")
                        message:MCLoc(@"正在从 Valve 官方 CDN 拉取约 73 MB 组件并执行 SHA-256 校验，请稍候…",
                                      @"Fetching ~73 MB from Valve CDN and verifying SHA-256…")];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                char *raw = machbox_steam_client_components_install_json(
                    cacheRoot.fileSystemRepresentation,
                    rtPrefix.fileSystemRepresentation);
                NSDictionary *res = nil;
                if (raw) {
                    NSData *d = [NSData dataWithBytes:raw length:strlen(raw)];
                    machbox_free_string(raw);
                    id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
                    if ([obj isKindOfClass:NSDictionary.class]) res = (NSDictionary *)obj;
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    BOOL ok = [res[@"ok"] boolValue] && [res[@"verified"] boolValue];
                    NSString *sha = [res[@"steamclient64_sha256"] description] ?: @"";
                    NSString *err = [res[@"error"] description] ?: @"";
                    NSString *msg = ok
                        ? [NSString stringWithFormat:MCLoc(@"官方组件校验通过并已写入前缀。\nsteamclient64.dll SHA-256: %@", @"Verified and installed into prefix.\nsteamclient64.dll SHA-256: %@"), sha]
                        : [NSString stringWithFormat:MCLoc(@"组件拉取/校验失败：%@", @"Component install failed: %@"), err.length ? err : @"unknown"];
                    [weakSelf showAlert:ok ? MCLoc(@"组件就绪", @"Components Ready") : MCLoc(@"组件失败", @"Components Failed") message:msg];
                });
            });
        }]];
    }
    NSString *engLower = [[g.manifest[@"engine"] description] lowercaseString] ?: @"";
    if ([engLower isEqualToString:@"fna"] || [engLower isEqualToString:@"monogame"]) {
        [items addObject:[MCActionMenuItem itemWithTitle:MCLoc(@"生成 Mono AOT 加速缓存", @"Generate Mono AOT Cache")
                                                subtitle:MCLoc(@"免 JIT 渐进预编译热点程序集并新 Inode 签名（安全回退解释器）",
                                                               @"In-process zero-JIT precompile + new-inode sign (safe interpreter fallback)")
                                              symbolName:@"hare.fill"
                                             destructive:NO
                                                 handler:^{
            [[MCAotOptimizer shared] optimizeGameAtDir:g.dirPath
                                         appSupportDir:MCAppSupportDir()
                                        manualOverride:YES
                                            completion:^(__unused BOOL ok, __unused NSInteger compiledCount, NSString *summary) {
                [weakSelf showAlert:MCLoc(@"Mono AOT 加速引擎", @"Mono AOT Optimizer") message:summary ?: @""];
            }];
        }]];
    }
    [items addObject:[MCActionMenuItem itemWithTitle:MCLoc(@"移除/卸载游戏", @"Uninstall / Remove Game")
                                            subtitle:MCLoc(@"彻底物理删除游戏本体及关联 Steam/Wine 缓存（不入回收站）", @"Force-delete game payload & associated Steam/Wine caches")
                                          symbolName:@"trash"
                                         destructive:YES
                                             handler:^{
        void (^performUninstall)(BOOL) = ^(BOOL removePrefix) {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                MCInvalidateArtworkCache(g.dirPath);
                uint64_t reclaimed = 0;
                NSError *rmErr = nil;
                BOOL ok = MCUninstallGameCompletely(g.dirPath, g.manifest, g.gameId, removePrefix, &reclaimed, &rmErr);
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf reloadLibrary];
                    NSString *sizeStr = (reclaimed >= 1000000000ULL)
                        ? [NSString stringWithFormat:@"%.2f GB", (double)reclaimed / 1000000000.0]
                        : [NSString stringWithFormat:@"%.1f MB", (double)reclaimed / (1024.0 * 1024.0)];
                    if (ok) {
                        [weakSelf showAlert:MCLoc(@"卸载完成", @"Uninstall Complete")
                                    message:[NSString stringWithFormat:MCLoc(@"已永久移除《%@》，共释放 %@。", @"Permanently removed %@, reclaiming %@."),
                                             g.manifest[@"name"] ?: g.gameId, sizeStr]];
                    } else {
                        [weakSelf showAlert:MCLoc(@"部分残留未能删除", @"Partial Uninstall Failure")
                                    message:[NSString stringWithFormat:MCLoc(@"已释放 %@，但仍有文件删除失败：%@", @"Reclaimed %@, but some items failed: %@"),
                                             sizeStr, rmErr.localizedDescription ?: @"Unknown error"]];
                    }
                });
            });
        };
        UIAlertController *confirm = [UIAlertController alertControllerWithTitle:MCLoc(@"确认卸载游戏", @"Confirm Uninstall")
                                                                         message:[NSString stringWithFormat:MCLoc(@"选择如何卸载《%@》？删除操作不经过回收站且可彻底清理对应 Steam 下载缓存。", @"How would you like to uninstall %@? Files are physically deleted without moving to .Trash."),
                                                                                  g.manifest[@"name"] ?: g.gameId]
                                                                  preferredStyle:UIAlertControllerStyleAlert];
        [confirm addAction:[UIAlertAction actionWithTitle:MCLoc(@"彻底卸载（删本体 + 缓存 + 独立前缀）", @"Full Uninstall (Game + Cache + Prefix)")
                                                    style:UIAlertActionStyleDestructive
                                                  handler:^(__unused UIAlertAction *act) {
            performUninstall(YES);
        }]];
        [confirm addAction:[UIAlertAction actionWithTitle:MCLoc(@"仅删游戏（保留 Wine 前缀存档）", @"Remove Game Only (Keep Wine Saves)")
                                                    style:UIAlertActionStyleDefault
                                                  handler:^(__unused UIAlertAction *act) {
            performUninstall(NO);
        }]];
        [confirm addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
        [weakSelf presentViewController:confirm animated:YES completion:nil];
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

- (void)pickMadeiraHotSwap {
    self.pickerMode = MCPickerModeMadeiraHotSwap;
    UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeData] asCopy:YES];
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
            MCAttachKeyboardDismissAccessory(tf);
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
    MCKeychainSaveP12Data(data, password);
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

    if (self.pickerMode == MCPickerModeMadeiraHotSwap) {
        NSString *team = nil, *err = nil;
        if ([MCOnDevicePackager installHotSwapMadeiraDylibFromPath:u.path
                                                    appSupportDir:MCAppSupportDir()
                                                          outTeam:&team
                                                         outError:&err]) {
            [self showAlert:MCLoc(@"Madeira 热插拔成功", @"Madeira Hot-Swap Complete")
                    message:[NSString stringWithFormat:MCLoc(@"已通过新 Inode 原子重签并安装至 Documents/Runners/Madeira/libMadeiraEngine.dylib (团队: %@)",
                                                             @"Signed with a new inode and installed to Documents/Runners/Madeira/libMadeiraEngine.dylib (Team: %@)"), team ?: @"default"]];
        } else {
            [self showAlert:MCLoc(@"Madeira 热插拔失败", @"Madeira Hot-Swap Failed")
                    message:err ?: MCLoc(@"无法签名所选动态库", @"Could not sign selected dylib")];
        }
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
    BOOL isBB = [[g.manifest[@"execution_mode"] description] isEqualToString:@"bb_native"];
    if (isBB) {
        NSString *bbEnginePath = [g.manifest[@"bb_engine_dylib"] isKindOfClass:NSString.class]
            ? g.manifest[@"bb_engine_dylib"]
            : [MCBootHome() stringByAppendingPathComponent:@"Documents/Runners/Bloodborne/libBloodborneEngine.dylib"];
        NSString *bbRecompPath = [g.manifest[@"bb_recomp_dylib"] isKindOfClass:NSString.class]
            ? g.manifest[@"bb_recomp_dylib"]
            : [MCBootHome() stringByAppendingPathComponent:@"Documents/Runners/Bloodborne/librecomp.dylib"];
        SecKeyRef tmpKey = NULL;
        CFArrayRef tmpChain = NULL;
        char certTeam[64] = "", certCn[256] = "";
        BOOL hasCert = [MCOnDevicePackager ensureIdentityLoadedFromAppSupport:MCAppSupportDir()
                                                                      outKey:&tmpKey
                                                                    outChain:&tmpChain
                                                                     outTeam:certTeam
                                                                    teamSize:sizeof(certTeam)
                                                                       outCN:certCn
                                                                      cnSize:sizeof(certCn)];
        if (tmpKey) CFRelease(tmpKey);
        if (tmpChain) CFRelease(tmpChain);
        if (!hasCert) {
            [self showAlert:MCLoc(@"需要同团队预签动态库", @"Pre-Signed Dylibs Required")
                    message:[NSString stringWithFormat:
                        MCLoc(@"未检测到 .p12 证书。请先导入 .p12 进行流式端侧重签，或在 Mac 端运行 tools/presign_bb_runner.sh（mc_sign_mac），使用团队证书 (%@) 预签 libBloodborneEngine.dylib 与 librecomp.dylib 后放入 Documents/Runners/Bloodborne/。",
                              @"No .p12 certificate imported. Import a .p12 for streaming on-device re-signing, or run tools/presign_bb_runner.sh (mc_sign_mac) on Mac with team %@ to pre-sign libBloodborneEngine.dylib and librecomp.dylib before placing them in Documents/Runners/Bloodborne/."),
                        self.hostTeam.length ? self.hostTeam : @"TEAM"]];
            if (done) done(NO);
            return;
        }
        UIAlertController *busy = [UIAlertController alertControllerWithTitle:MCLoc(@"正在流式重签 Runner...", @"Streaming Runner Re-sign...")
                                                                      message:MCLoc(@"正在低内存流式签名 libBloodborneEngine / librecomp（需要 >= 350 MiB 可用空间）",
                                                                                    @"Streaming Mach-O signature (< 16 MiB RAM, requires >= 350 MiB free disk)")
                                                               preferredStyle:UIAlertControllerStyleAlert];
        [self presentViewController:busy animated:YES completion:^{
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                int count = 0;
                char why[512] = "";
                int rc = mc_resign_bb_runners(bbEnginePath.fileSystemRepresentation,
                                              bbRecompPath.fileSystemRepresentation,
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
                            [self showAlert:MCLoc(@"Runner 流式自签失败", @"Runner Streaming Sign Failed") message:whyStr];
                            if (done) done(NO);
                        } else {
                            if (!done) {
                                [self showAlert:MCLoc(@"签名完成", @"Signing Complete")
                                        message:[NSString stringWithFormat:MCLoc(@"已流式重签 %d 个 Bloodborne Runner 模块", @"Streaming re-signed %d Bloodborne runner binary(ies)"), count]];
                            }
                            if (done) done(YES);
                        }
                    }];
                });
            });
        }];
        return;
    }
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

static void MCRecordBlackboxWithTicket(const char *home,
                                       MachBoxBlackboxStage stage,
                                       const MachBoxBootTicket *t,
                                       uint32_t availMB,
                                       uint32_t physMB,
                                       bool jitEnabled,
                                       const char *errDetail);
static bool MCResolveMadeiraEnginePathC(const char *home, char *outPath, size_t outLen);
static void MCFinishMadeiraLaunchAfterJitReady(UIViewController *presenter);

static void MCPopulateBootTicketInMemory(MCGameEntry *g,
                                         NSString *modeStr,
                                         BOOL requiresJit,
                                         NSString *entryPath,
                                         NSString *runnerDylib,
                                         BOOL bypassMemGuard) {
    memset(&gBootTicket, 0, sizeof(gBootTicket));
    gBootTicket.schema_version = MACHBOX_BOOT_TICKET_SCHEMA_VERSION;
    snprintf(gBootTicket.ticket_id, sizeof(gBootTicket.ticket_id), "%s", NSUUID.UUID.UUIDString.UTF8String);
    snprintf(gBootTicket.game_id, sizeof(gBootTicket.game_id), "%s", (g.gameId ?: @"game").UTF8String);
    NSString *title = [g.manifest[@"name"] description] ?: g.gameId ?: @"Game";
    snprintf(gBootTicket.game_title, sizeof(gBootTicket.game_title), "%s", title.UTF8String);
    snprintf(gBootTicket.mode_str, sizeof(gBootTicket.mode_str), "%s", modeStr.UTF8String);
    snprintf(gBootTicket.entry_path, sizeof(gBootTicket.entry_path), "%s", (entryPath ?: @"").fileSystemRepresentation);
    snprintf(gBootTicket.working_dir, sizeof(gBootTicket.working_dir), "%s", (g.dirPath ?: @"").fileSystemRepresentation);
    snprintf(gBootTicket.runner_dylib, sizeof(gBootTicket.runner_dylib), "%s", (runnerDylib ?: @"").UTF8String);
    gBootTicket.requires_jit = (requiresJit == YES);
    gBootTicket.bypass_mem_guard = (bypassMemGuard == YES);
    gBootTicket.touch_mouse_mode = (uint32_t)[[MCTouchMouseController shared] persistedModeForGameId:g.gameId workingDir:g.dirPath];
    gBootTicket.created_at_unix = (uint64_t)time(NULL);
}

- (void)armColdBootForGame:(MCGameEntry *)g
                      mode:(NSString *)modeStr
               requiresJit:(BOOL)requiresJit
                 entryPath:(NSString *)entryPath
               runnerDylib:(NSString *)runnerDylib
            bypassMemGuard:(BOOL)bypassMemGuard {
    BOOL isX86 = [modeStr isEqualToString:@"x86_madeira"];
    if (requiresJit && !machbox_is_jit_enabled()) {
        MCJitWizardViewController *wiz = [MCJitWizardViewController new];
        wiz.gameTitle = g.manifest[@"name"] ?: g.gameId;
        wiz.accentColor = g.artwork.accentColor;
        wiz.modalPresentationStyle = UIModalPresentationOverFullScreen;
        __weak typeof(self) weakSelf = self;
        wiz.onJitReady = ^{
            [weakSelf armColdBootForGame:g
                                    mode:modeStr
                             requiresJit:requiresJit
                               entryPath:entryPath
                             runnerDylib:runnerDylib
                          bypassMemGuard:bypassMemGuard];
        };
        [self presentViewController:wiz animated:YES completion:nil];
        return;
    }

    MCPreflightMemoryStatus memSt = MCPreflightCheckMemoryForMode(modeStr, bypassMemGuard);
    if (memSt.shouldWarn) {
        NSString *gTitle = [g.manifest[@"name"] description] ?: g.gameId;
        __weak typeof(self) weakSelf = self;
        MCPresentMemoryGuardAlertOnVC(self, memSt, gTitle, ^{
            [weakSelf armColdBootForGame:g
                                    mode:modeStr
                             requiresJit:requiresJit
                               entryPath:entryPath
                             runnerDylib:runnerDylib
                          bypassMemGuard:YES];
        }, nil);
        return;
    }

    MachBoxBootTicket ticket;
    memset(&ticket, 0, sizeof(ticket));
    ticket.schema_version = MACHBOX_BOOT_TICKET_SCHEMA_VERSION;
    snprintf(ticket.ticket_id, sizeof(ticket.ticket_id), "%s", NSUUID.UUID.UUIDString.UTF8String);
    snprintf(ticket.game_id, sizeof(ticket.game_id), "%s", (g.gameId ?: @"game").UTF8String);
    NSString *title = [g.manifest[@"name"] description] ?: g.gameId ?: @"Game";
    snprintf(ticket.game_title, sizeof(ticket.game_title), "%s", title.UTF8String);
    snprintf(ticket.mode_str, sizeof(ticket.mode_str), "%s", modeStr.UTF8String);
    snprintf(ticket.entry_path, sizeof(ticket.entry_path), "%s", (entryPath ?: @"").fileSystemRepresentation);
    snprintf(ticket.working_dir, sizeof(ticket.working_dir), "%s", (g.dirPath ?: @"").fileSystemRepresentation);
    snprintf(ticket.runner_dylib, sizeof(ticket.runner_dylib), "%s", (runnerDylib ?: @"").UTF8String);
    ticket.requires_jit = (requiresJit == YES);
    ticket.bypass_mem_guard = (bypassMemGuard == YES);
    ticket.touch_mouse_mode = (uint32_t)[[MCTouchMouseController shared] persistedModeForGameId:g.gameId workingDir:g.dirPath];
    ticket.created_at_unix = (uint64_t)time(NULL);

    char errBuf[256] = "";
    if (machbox_boot_write_ticket(MCBootHome().fileSystemRepresentation, &ticket, errBuf, sizeof(errBuf)) != 0) {
        [self showAlert:MCLoc(@"写入冷启动票据失败", @"Failed Writing Boot Ticket") message:@(errBuf)];
        return;
    }

    // Attempt clean pre-launch registration of cloud saves before terminating to cold-boot.
    MCCloudRegisterActiveGame(g.dirPath, g.manifest);
    [[NSUserDefaults standardUserDefaults] synchronize];

    NSString *madeiraHint = @"";
    if (isX86 && ![MCRunnerRegistry isMadeiraFullRuntimeAvailable]) {
        madeiraHint = MCLoc(@"\n\n提示：当前 IPA 为纯 ARM 轻量包（未内嵌 Wine/FEX 运行时包），冷启动将执行 Madeira Early-VA 探针与诊断校验。",
                            @"\n\nNote: This lightweight IPA bundles the Madeira stub plugin (no Wine/FEX payload); cold boot will run early-VA probe & diagnostics.");
    }
    NSString *msg = [NSString stringWithFormat:
        MCLoc(@"已为「%@」写入一次性干净冷启动票据（模式: %@，有效期 45 秒）。\n"
              "为彻底隔离 Wine/FEX 虚拟地址空间与 AppKit Swizzle 状态，请退出本进程并重新打开 MachBox 图标即刻启动。%@",
              @"One-shot cold-boot ticket armed for \"%@\" (mode: %@, 45s TTL).\n"
              "To keep Madeira VA and AppKit shim states cleanly isolated, exit now and reopen MachBox.%@"),
        title, modeStr, madeiraHint];

    /* Unattended device automation: arm the ticket and exit immediately so the caller can
       relaunch the icon itself (the alert is otherwise the only path to the exit action). */
    const char *autoConfirm = getenv("MC_AUTO_CONFIRM_COLD_BOOT");
    if (autoConfirm && autoConfirm[0] == '1') {
        MCCloudTriggerActiveGamePushIfNeeded("coldBootArmedExit");
        MCHardExitWithCleanFlush(NO, g.gameId, title, modeStr);
        return;
    }
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"干净冷启动已就绪 (45s)", @"Clean Cold Boot Armed (45s)")
                                                                message:msg
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"立即退出以冷启动", @"Exit Now for Clean Cold Boot")
                                           style:UIAlertActionStyleDestructive
                                         handler:^(__unused UIAlertAction *act) {
        MCCloudTriggerActiveGamePushIfNeeded("coldBootArmedExit");
        MCHardExitWithCleanFlush(NO, g.gameId, title, modeStr);
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"稍后手动重启", @"I'll Reopen Manually")
                                           style:UIAlertActionStyleCancel
                                         handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)launchX86InCurrentPIDForGame:(MCGameEntry *)g
                              entryPath:(NSString *)entryPath
                            runnerDylib:(NSString *)runnerDylib
                         bypassMemGuard:(BOOL)bypassMemGuard {
    MCPopulateBootTicketInMemory(g, @"x86_madeira", YES, entryPath, runnerDylib, bypassMemGuard);
    MCCloudRegisterActiveGame(g.dirPath, g.manifest);
    NSString *x86AppId = [[MCSteamCloudManager shared] steamAppIdFromManifest:g.manifest];
    NSString *x86Prefix = [[MCSteamCloudManager shared] winePrefixDirForGameDir:g.dirPath manifest:g.manifest];
    MCSteamRuntimeMode rtMode = [[MCSteamOnlineHostManager shared] runtimeModeForGameId:g.gameId];
    [[MCSteamOnlineHostManager shared] prepareRuntimeForGameId:g.gameId
                                                         appId:x86AppId
                                                     prefixDir:x86Prefix
                                                          mode:rtMode
                                                         error:nil];
    [[NSUserDefaults standardUserDefaults] synchronize];

    __weak typeof(self) weakSelf = self;
    void (^presentWizard)(void) = ^{
        MCJitWizardViewController *wiz = [MCJitWizardViewController new];
        wiz.gameTitle = g.manifest[@"name"] ?: g.gameId;
        wiz.accentColor = g.artwork.accentColor;
        wiz.modalPresentationStyle = UIModalPresentationOverFullScreen;
        wiz.onJitReady = ^{
            [weakSelf launchX86InCurrentPIDForGame:g
                                         entryPath:entryPath
                                       runnerDylib:runnerDylib
                                    bypassMemGuard:bypassMemGuard];
        };
        [weakSelf presentViewController:wiz animated:YES completion:nil];
    };

    if (!machbox_is_jit_enabled()) {
        NSData *pairData = MCKeychainLoadJitPairingData();
        if (pairData.length > 0) {
            UIAlertController *busy = [UIAlertController alertControllerWithTitle:MCLoc(@"正在开启 JIT...", @"Activating JIT...")
                                                                          message:MCLoc(@"正在当前进程内自动激活内置 StikJIT（免重启直进游戏）",
                                                                                        @"Activating built-in StikJIT in current PID (zero-restart)...")
                                                                   preferredStyle:UIAlertControllerStyleAlert];
            [self presentViewController:busy animated:YES completion:^{
                [[MCBuiltinJITManager shared] enableJITForCurrentProcessWithStatus:^(NSString *status) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        busy.message = status;
                    });
                } completion:^(BOOL ok, __unused NSString *message) {
                    [busy dismissViewControllerAnimated:YES completion:^{
                        if (ok && machbox_is_jit_enabled()) {
                            [weakSelf launchX86InCurrentPIDForGame:g
                                                         entryPath:entryPath
                                                       runnerDylib:runnerDylib
                                                    bypassMemGuard:bypassMemGuard];
                        } else {
                            presentWizard();
                        }
                    }];
                }];
            }];
            return;
        }
        presentWizard();
        return;
    }

    MCPreflightMemoryStatus memSt = MCPreflightCheckMemoryForMode(@"x86_madeira", bypassMemGuard);
    if (memSt.shouldWarn) {
        NSString *gTitle = [g.manifest[@"name"] description] ?: g.gameId;
        MCPresentMemoryGuardAlertOnVC(self, memSt, gTitle, ^{
            [weakSelf launchX86InCurrentPIDForGame:g
                                         entryPath:entryPath
                                       runnerDylib:runnerDylib
                                    bypassMemGuard:YES];
        }, nil);
        return;
    }

    const char *home = MCBootHome().fileSystemRepresentation;
    MCReleaseHostEarlyBBVA();
    machbox_diag_log(MB_DIAG_INFO, "BOOT", "same-PID launchX86 game=%s jit=%d",
                     g.gameId.UTF8String ?: "", (int)machbox_is_jit_enabled());
    if (!gMadeiraHandle) {
        char madeiraPath[2048];
        if (MCResolveMadeiraEnginePathC(home, madeiraPath, sizeof(madeiraPath))) {
            gMadeiraHandle = dlopen(madeiraPath, RTLD_NOW | RTLD_GLOBAL);
            if (!gMadeiraHandle) {
                const char *dlerr = dlerror();
                fprintf(stderr, "[DLOPEN-FULL] %s failed: %s\n", madeiraPath, dlerr ? dlerr : "unknown");
                fflush(stderr);
                machbox_diag_log(MB_DIAG_ERR, "DLOPEN", "dlopen %s failed: %s", madeiraPath, dlerr ? dlerr : "unknown");
                // Fallback to app bundle Frameworks/libMadeiraEngine.dylib when sandbox copy fails AMFI/dyld.
                char exePath[2048];
                uint32_t sz = (uint32_t)sizeof(exePath);
                if (_NSGetExecutablePath(exePath, &sz) == 0) {
                    char *slash = strrchr(exePath, '/');
                    if (slash) {
                        *slash = '\0';
                        char fwPath[2048];
                        snprintf(fwPath, sizeof(fwPath), "%s/Frameworks/libMadeiraEngine.dylib", exePath);
                        if (strcmp(fwPath, madeiraPath) != 0 && access(fwPath, R_OK) == 0) {
                            gMadeiraHandle = dlopen(fwPath, RTLD_NOW | RTLD_GLOBAL);
                            if (gMadeiraHandle) {
                                fprintf(stderr, "[DLOPEN-FULL] fallback loaded %s\n", fwPath);
                                fflush(stderr);
                                machbox_diag_log(MB_DIAG_INFO, "DLOPEN", "fallback loaded %s", fwPath);
                            } else {
                                const char *dlerr2 = dlerror();
                                fprintf(stderr, "[DLOPEN-FULL] fallback %s failed: %s\n", fwPath, dlerr2 ? dlerr2 : "unknown");
                                fflush(stderr);
                                machbox_diag_log(MB_DIAG_ERR, "DLOPEN", "fallback %s failed: %s", fwPath, dlerr2 ? dlerr2 : "unknown");
                            }
                        }
                    }
                }
            } else {
                machbox_diag_log(MB_DIAG_INFO, "DLOPEN", "loaded Madeira runtime %s", madeiraPath);
            }
        }
    }
    if (gMadeiraHandle && !gMadeiraEarlyVAReserved) {
        typedef int32_t (*adopt_fn_t)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t *, char *, size_t);
        typedef int32_t (*reserve_fn_t)(uint64_t *, char *, size_t);
        adopt_fn_t adoptFn = (adopt_fn_t)dlsym(gMadeiraHandle, "machbox_madeira_adopt_early_va");
        reserve_fn_t reserveFn = (reserve_fn_t)dlsym(gMadeiraHandle, "machbox_madeira_reserve_early_va");
        if (adoptFn && (gHostEarlyWinBase != 0 || gHostEarlyPoolBase != 0) &&
            adoptFn((uint64_t)gHostEarlyWinBase, (uint64_t)gHostEarlyWinSize,
                    (uint64_t)gHostEarlyPoolBase, (uint64_t)gHostEarlyPoolSize,
                    &gMadeiraEarlyVABytes, gMadeiraEarlyBootErr, sizeof(gMadeiraEarlyBootErr)) == MACHBOX_MADEIRA_OK) {
            MCDisarmHostEarlyVAWithoutDealloc();
            gMadeiraEarlyVAReserved = true;
            machbox_diag_log(MB_DIAG_INFO, "BOOT", "Madeira VA zero-window adopt ok (%llu MB)",
                             (unsigned long long)(gMadeiraEarlyVABytes >> 20));
        } else {
            MCReleaseHostEarlyVA();
            if (reserveFn &&
                reserveFn(&gMadeiraEarlyVABytes, gMadeiraEarlyBootErr, sizeof(gMadeiraEarlyBootErr)) == MACHBOX_MADEIRA_OK) {
                gMadeiraEarlyVAReserved = true;
                machbox_diag_log(MB_DIAG_INFO, "BOOT", "Madeira VA handoff ok (%llu MB)",
                                 (unsigned long long)(gMadeiraEarlyVABytes >> 20));
            } else {
                machbox_diag_log(MB_DIAG_ERR, "BOOT", "Madeira VA handoff failed: %s", gMadeiraEarlyBootErr);
                MCReserveHostEarlyVA();
            }
        }
    }
    if (!gMadeiraHandle) {
        [self showAlert:MCLoc(@"Madeira x86 引擎加载失败", @"Madeira x86 Engine Load Failed")
                message:MCLoc(@"未找到或无法加载 libMadeiraEngine.dylib", @"Could not locate or dlopen libMadeiraEngine.dylib")];
        return;
    }

    [self teardownLauncherForSamePIDLaunch:NO];
    gBootMode = BOOT_MODE_X86;
    MCRecordBlackboxWithTicket(home, MB_STAGE_02_EARLY_VA_RESERVED, &gBootTicket,
                               (uint32_t)memSt.availableMB, (uint32_t)(memSt.physicalGB * 1024.0),
                               machbox_is_jit_enabled(), "");
    MCFinishMadeiraLaunchAfterJitReady(self);
}

- (void)teardownLauncherForSamePIDLaunch:(BOOL)replacingRootVC {
    [[MCGamepadNavigator shared] suspendForGameLaunch];
    [[MCAotOptimizer shared] cancelAllImmediately];
    if (self.presentedViewController) {
        [self dismissViewControllerAnimated:NO completion:nil];
    }
    if ([self isFirstResponder]) {
        [self resignFirstResponder];
    }
    if (replacingRootVC) {
        [NSNotificationCenter.defaultCenter removeObserver:self];
        for (UIGestureRecognizer *gr in self.view.gestureRecognizers) {
            gr.enabled = NO;
        }
        for (UIGestureRecognizer *gr in self.collectionView.gestureRecognizers) {
            gr.enabled = NO;
        }
        self.collectionView.delegate = nil;
        self.collectionView.dataSource = nil;
    }
}

- (void)launchArmInCurrentPIDForGame:(MCGameEntry *)g
                                mode:(NSString *)modeStr
                           entryPath:(NSString *)entryPath
                         runnerDylib:(NSString *)runnerDylib
                      bypassMemGuard:(BOOL)bypassMemGuard {
    MCPreflightMemoryStatus memSt = MCPreflightCheckMemoryForMode(modeStr, bypassMemGuard);
    __weak typeof(self) weakSelf = self;
    if (memSt.shouldWarn) {
        NSString *gTitle = [g.manifest[@"name"] description] ?: g.gameId;
        MCPresentMemoryGuardAlertOnVC(self, memSt, gTitle, ^{
            [weakSelf launchArmInCurrentPIDForGame:g
                                              mode:modeStr
                                         entryPath:entryPath
                                       runnerDylib:runnerDylib
                                    bypassMemGuard:YES];
        }, nil);
        return;
    }

    MCPopulateBootTicketInMemory(g, modeStr, NO, entryPath, runnerDylib, bypassMemGuard);
    MCCloudRegisterActiveGame(g.dirPath, g.manifest);
    NSString *armAppId = [[MCSteamCloudManager shared] steamAppIdFromManifest:g.manifest];
    if (armAppId.length > 0) {
        uint32_t aid = (uint32_t)strtoul(armAppId.UTF8String, NULL, 10);
        NSString *wsRoot = [[MCSteamWorkshopManager shared] workshopRootForGameDir:g.dirPath];
        NSString *contentDir = [[MCSteamWorkshopManager shared] prepareArmWorkshopSymlinkForAppId:aid
                                                                                     workshopRoot:wsRoot
                                                                                          gameDir:g.dirPath];
        if (contentDir.length > 0) {
            setenv("MACHBOX_WORKSHOP_CONTENT_DIR", contentDir.UTF8String, 1);
        }
    }
    [[NSUserDefaults standardUserDefaults] synchronize];

    MCReleaseHostEarlyVA();
    MCReleaseHostEarlyBBVA();
    setenv("MACHBOX_UNIFIED_HUD", "1", 1);
    const char *home = MCBootHome().fileSystemRepresentation;
    machbox_diag_log(MB_DIAG_INFO, "BOOT", "same-PID launchArm game=%s mode=%s",
                     g.gameId.UTF8String ?: "", modeStr.UTF8String ?: "");
    NSString *shimErr = nil;
    if (!MCShimEnsureLoaded(&shimErr)) {
        machbox_diag_log(MB_DIAG_ERR, "DLOPEN", "Shim dlopen failed: %s", (shimErr ?: @"unknown").UTF8String);
        MCRecordBlackboxWithTicket(home, MB_STAGE_01_TICKET_CONSUMED, &gBootTicket,
                                   (uint32_t)memSt.availableMB, (uint32_t)(memSt.physicalGB * 1024.0),
                                   false, (shimErr ?: @"libMachBoxShim dlopen failed").UTF8String);
        [self showAlert:MCLoc(@"Shim 加载失败", @"Shim Load Failed")
                message:shimErr ?: @"libMachBoxShim.dylib failed to load"];
        return;
    }

    NSString *dylibPath = nil, *guestErr = nil;
    MCGuestMainFn entry = MCLoadAndResolveGuest(g.dirPath, g.manifest, &dylibPath, &guestErr);
    if (!entry) {
        [self showAlert:MCLoc(@"游戏启动失败", @"Game Launch Failed")
                message:guestErr ?: MCLoc(@"无法解析游戏主入口", @"Failed resolving guest entry")];
        return;
    }

    UIWindow *hostWin = gMainIpadWindow ?: self.view.window;
    UIWindowScene *ws = hostWin.windowScene;
    gBootMode = BOOT_MODE_ARM;
    gMCColdBootActive = YES;
    gMCColdBootDylibPath = [dylibPath copy];
    gBootGameActive = true;

    MCRecordBlackboxWithTicket(home, MB_STAGE_04_ENGINE_DLOPEN_OK, &gBootTicket,
                               (uint32_t)memSt.availableMB, (uint32_t)(memSt.physicalGB * 1024.0),
                               false, "");
    MachBoxBootTicket savedTicket = gBootTicket;
    uint32_t avMB = (uint32_t)memSt.availableMB;
    uint32_t phMB = (uint32_t)(memSt.physicalGB * 1024.0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        MCRecordBlackboxWithTicket(home, MB_STAGE_05_FIRST_FRAME_PRESENTED, &savedTicket,
                                   avMB, phMB, false, "");
    });
    MCSaveMarkGameSessionStarted([g.manifest[@"id"] isKindOfClass:NSString.class]
                                     ? g.manifest[@"id"]
                                     : g.gameId);

    [self teardownLauncherForSamePIDLaunch:YES];
    ShimAttachGameHostWindow(hostWin, dylibPath.fileSystemRepresentation);
    if (ws) {
        [[MCThermalGuard shared] startForEngine:MB_ENGINE_ARM gameId:@(gBootTicket.game_id)];
        [[MCUnifiedHUDController shared] attachToWindowScene:ws
                                                  engineKind:MB_ENGINE_ARM
                                                      gameId:@(gBootTicket.game_id)
                                                   gameTitle:@(gBootTicket.game_title)
                                                  workingDir:@(gBootTicket.working_dir)
                                                     modeStr:@(gBootTicket.mode_str)];
    }
    // Schedule guest entry on CFRunLoop rather than dispatch_get_main_queue() so
    // blocking -[NSApplication run] / poll loops never starve GCD's serial main queue.
    CFRunLoopTimerRef launchTimer = CFRunLoopTimerCreateWithHandler(
        NULL,
        CFAbsoluteTimeGetCurrent() + 0.02,
        0,
        0,
        0,
        ^(__unused CFRunLoopTimerRef timer) {
            char fallbackArg0[] = "MacContainer";
            char *fallbackArgv[] = { fallbackArg0, NULL };
            int effArgc = (gHostArgc > 0 && gHostArgv) ? gHostArgc : 1;
            char **effArgv = (gHostArgc > 0 && gHostArgv) ? gHostArgv : fallbackArgv;
            (void)entry(effArgc, effArgv);
        });
    CFRunLoopAddTimer(CFRunLoopGetMain(), launchTimer, kCFRunLoopCommonModes);
    CFRelease(launchTimer);
}

- (void)launchBBInCurrentPIDForGame:(MCGameEntry *)g
                          entryPath:(NSString *)entryPath
                        runnerDylib:(NSString *)runnerDylib
                     bypassMemGuard:(BOOL)bypassMemGuard {
    MCPreflightMemoryStatus memSt = MCPreflightCheckMemoryForMode(@"bb_native", bypassMemGuard);
    __weak typeof(self) weakSelf = self;
    if (memSt.shouldWarn) {
        NSString *gTitle = [g.manifest[@"name"] description] ?: g.gameId;
        MCPresentMemoryGuardAlertOnVC(self, memSt, gTitle, ^{
            [weakSelf launchBBInCurrentPIDForGame:g
                                        entryPath:entryPath
                                      runnerDylib:runnerDylib
                                   bypassMemGuard:YES];
        }, nil);
        return;
    }

    MCPopulateBootTicketInMemory(g, @"bb_native", NO, entryPath, runnerDylib, bypassMemGuard);
    MCCloudRegisterActiveGame(g.dirPath, g.manifest);
    [[NSUserDefaults standardUserDefaults] synchronize];
    MCInvalidateArtworkCache(nil);
    MCReleaseHostEarlyVA();

    const char *home = MCBootHome().fileSystemRepresentation;
    fprintf(stderr, "[BOOT_MODE_BB] same-PID direct launch game=%s pid=%d\n",
            g.gameId.UTF8String ?: "", (int)getpid());
    fflush(stderr);
    machbox_diag_log(MB_DIAG_INFO, "BOOT", "same-PID launchBB game=%s pid=%d",
                     g.gameId.UTF8String ?: "", (int)getpid());

    BOOL vaFailed = NO;
    char bbErr[1536] = "";
    if (!MCBBLoadEngineAndPreloadRecomp(home, YES, &vaFailed, bbErr, sizeof(bbErr))) {
        if (vaFailed) {
            fprintf(stderr, "[BOOT_MODE_BB] same-PID early VA failed (%s); falling back to cold boot\n", bbErr);
            fflush(stderr);
            machbox_diag_log(MB_DIAG_WARN, "BB", "same-PID VA fallback to cold boot: %s", bbErr);
            [self armColdBootForGame:g
                                mode:@"bb_native"
                         requiresJit:NO
                           entryPath:entryPath
                         runnerDylib:runnerDylib
                      bypassMemGuard:bypassMemGuard];
            return;
        }
        [self showAlert:MCLoc(@"Bloodborne 引擎加载失败", @"Bloodborne Engine Load Failed")
                message:bbErr[0] ? @(bbErr) : MCLoc(@"无法加载 libBloodborneEngine.dylib", @"Failed to load libBloodborneEngine.dylib")];
        return;
    }

    MCBBPopulateLaunchConfig(home);
    MCJitNetworkDiag(home);

    UIWindow *hostWin = gMainIpadWindow ?: self.view.window;
    UIWindowScene *ws = hostWin.windowScene;
    if (!ws) {
        for (UIScene *cand in UIApplication.sharedApplication.connectedScenes) {
            if ([cand isKindOfClass:UIWindowScene.class]) {
                ws = (UIWindowScene *)cand;
                if (cand.activationState == UISceneActivationStateForegroundActive) break;
            }
        }
    }
    MCSceneDelegate *sceneDel = (ws && [ws.delegate isKindOfClass:MCSceneDelegate.class])
        ? (MCSceneDelegate *)ws.delegate
        : nil;

    [self teardownLauncherForSamePIDLaunch:YES];

    /* Release launcher UIKit window before bb_bridge_enter_landscape() so portrait launcher
     * UI does not contend with SDL's landscape window or inflate jetsam working set. */
    if (hostWin) {
        hostWin.hidden = YES;
        hostWin.rootViewController = nil;
    }
    if (sceneDel && sceneDel.window == hostWin) {
        sceneDel.window = nil;
    }
    if (gMainIpadWindow == hostWin) {
        gMainIpadWindow = nil;
    }

    gBootMode = BOOT_MODE_BB;
    gBBLaunchReady = true;
    gBootGameActive = true;
    UIApplication.sharedApplication.idleTimerDisabled = YES;

    if (sceneDel) {
        [sceneDel startBBGameSequenceIfNeededOnScene:ws];
    } else {
        fprintf(stderr, "[BOOT_MODE_BB] ERROR: no MCSceneDelegate found for same-PID launch\n");
        fflush(stderr);
    }
}

- (void)launchGame:(MCGameEntry *)g coldBoot:(BOOL)coldBoot {
    [[MCAotOptimizer shared] cancelAllImmediately];
    void (^launchNow)(void) = ^{
        NSString *execMode = [[g.manifest[@"execution_mode"] description] lowercaseString] ?: @"";
        if (!execMode.length) {
            execMode = [[g.manifest[@"mode"] description] lowercaseString] ?: @"";
        }
        NSString *engine = [[g.manifest[@"engine"] description] lowercaseString] ?: @"";
        NSString *modeStr = @"arm_native";
        if ([execMode isEqualToString:@"bb_native"] || [engine isEqualToString:@"bloodborne-native"]) {
            modeStr = @"bb_native";
        } else if ([execMode isEqualToString:@"x86_madeira"] || [engine containsString:@"madeira"]) {
            modeStr = @"x86_madeira";
        } else if ([execMode isEqualToString:@"arm_repack"] ||
                   [engine isEqualToString:@"rpgmaker"] ||
                   [engine isEqualToString:@"fna"] ||
                   [engine isEqualToString:@"monogame"] ||
                   [engine isEqualToString:@"godot"] ||
                   [engine isEqualToString:@"love"] ||
                   [engine isEqualToString:@"renpy"] ||
                   [engine isEqualToString:@"gamemaker"]) {
            modeStr = @"arm_repack";
        }
        NSString *l1ModeStr = nil;
        NSString *l1RunnerPath = nil;
        BOOL useL1Arm = MCEffectiveUseL1L2ArmForEntry(g, &l1ModeStr, &l1RunnerPath);
        if (useL1Arm) {
            modeStr = l1ModeStr;
        }
        BOOL isBB = [modeStr isEqualToString:@"bb_native"];
        BOOL reqJit = !isBB && !useL1Arm && ([modeStr isEqualToString:@"x86_madeira"] || [g.manifest[@"requires_jit"] boolValue]);

        NSString *entryRel = [g.manifest[@"entry_exe"] description];
        if (!entryRel.length) entryRel = [g.manifest[@"exe_rel"] description];
        if (!entryRel.length) entryRel = [g.manifest[@"dylib_rel"] description];
        if (!entryRel.length) entryRel = [g.manifest[@"exe_name"] description] ?: @"";
        NSString *entryPath = entryRel;
        if (entryRel.length && ![entryRel hasPrefix:@"/"] && ![entryRel hasPrefix:@"@"]) {
            entryPath = [g.dirPath stringByAppendingPathComponent:entryRel];
        }
        if (isBB) {
            NSString *bbGameDir = [g.manifest[@"bb_game_dir"] isKindOfClass:NSString.class] ? g.manifest[@"bb_game_dir"] : nil;
            if (!bbGameDir.length) {
                NSString *subCusa = [g.dirPath stringByAppendingPathComponent:@"CUSA03173"];
                bbGameDir = [NSFileManager.defaultManager fileExistsAtPath:[subCusa stringByAppendingPathComponent:@"eboot.bin"]]
                    ? subCusa
                    : g.dirPath;
            }
            entryPath = bbGameDir;
        }
        NSString *runnerDylib = isBB
            ? ([g.manifest[@"bb_recomp_dylib"] isKindOfClass:NSString.class] ? g.manifest[@"bb_recomp_dylib"] : @"")
            : (useL1Arm
               ? (l1RunnerPath ?: @"")
               : ([modeStr isEqualToString:@"x86_madeira"]
                  ? ([MCRunnerRegistry resolvedMadeiraEngineDylibPath] ?: @"")
                  : ([g.manifest[@"dylib_rel"] description] ?: @"")));

        BOOL isX86 = [modeStr isEqualToString:@"x86_madeira"];
        if (useL1Arm && !coldBoot && !gBootGameActive && !MCShimIsLoaded() && !gMadeiraHandle) {
            MCPopulateBootTicketInMemory(g, modeStr, NO, g.l1l2PayloadPath ?: entryPath, runnerDylib, NO);
            MCCloudRegisterActiveGame(g.dirPath, g.manifest);
            [[NSUserDefaults standardUserDefaults] synchronize];
            MCReleaseHostEarlyVA();
            MCReleaseHostEarlyBBVA();
            UIWindow *hostWin = gMainIpadWindow ?: self.view.window;
            UIWindowScene *ws = hostWin.windowScene;
            gBootMode = BOOT_MODE_ARM;
            gBootGameActive = true;
            [self teardownLauncherForSamePIDLaunch:YES];
            char l1Err[256] = "";
            if (!MCLaunchL1L2RunnerDylib(g.dirPath, g.manifest, modeStr, runnerDylib,
                                         g.l1l2PayloadPath ?: entryPath, hostWin, l1Err, sizeof(l1Err))) {
                fprintf(stderr, "[BOOT_L1L2] ERROR: %s\n", l1Err);
                fflush(stderr);
                [self showAlert:MCLoc(@"原生换壳启动失败", @"Native Runner Launch Failed") message:@(l1Err)];
                return;
            }
            if (ws) {
                [[MCThermalGuard shared] startForEngine:MB_ENGINE_ARM gameId:@(gBootTicket.game_id)];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [[MCUnifiedHUDController shared] attachToWindowScene:ws
                                                              engineKind:MB_ENGINE_ARM
                                                                  gameId:@(gBootTicket.game_id)
                                                               gameTitle:@(gBootTicket.game_title)
                                                              workingDir:@(gBootTicket.working_dir)
                                                                 modeStr:@(gBootTicket.mode_str)];
                });
            }
            return;
        }
        if (!coldBoot && !gBootGameActive) {
            if (isBB && !MCShimIsLoaded() && !gMadeiraHandle) {
                [self launchBBInCurrentPIDForGame:g
                                        entryPath:entryPath
                                      runnerDylib:runnerDylib
                                   bypassMemGuard:NO];
                return;
            }
            if (isX86 && !MCShimIsLoaded()) {
                [self launchX86InCurrentPIDForGame:g
                                         entryPath:entryPath
                                       runnerDylib:runnerDylib
                                    bypassMemGuard:NO];
                return;
            }
            if (!isBB && !isX86 && !gMadeiraHandle) {
                [self launchArmInCurrentPIDForGame:g
                                              mode:modeStr
                                         entryPath:entryPath
                                       runnerDylib:runnerDylib
                                    bypassMemGuard:NO];
                return;
            }
        }

        [self armColdBootForGame:g
                            mode:modeStr
                     requiresJit:reqJit
                       entryPath:entryPath
                     runnerDylib:runnerDylib
                  bypassMemGuard:NO];
    };

    void (^syncThenLaunch)(void) = ^{
        void (^afterSteamCloud)(void) = ^{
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
        if ([[MCSteamCloudManager shared] steamAppIdFromManifest:g.manifest].length > 0) {
            [[MCSteamCloudManager shared] preLaunchSyncForGameDir:g.dirPath
                                                         manifest:g.manifest
                                                           hostVC:self
                                                       completion:^(__unused BOOL ok, __unused NSString *status, NSString *summary) {
                NSLog(@"MC pre-launch Steam Cloud: %@", summary);
                afterSteamCloud();
            }];
        } else {
            afterSteamCloud();
        }
    };

    if ([[g.manifest[@"execution_mode"] description] isEqualToString:@"bb_native"]) {
        if (g.manifest[@"bb_eboot_compat"] != nil &&
            [g.manifest[@"bb_eboot_compat"] integerValue] != BB_EBOOT_OK_109) {
            NSString *reason = [g.manifest[@"bb_compat_reason"] isKindOfClass:NSString.class]
                ? g.manifest[@"bb_compat_reason"] : @"";
            [self showAlert:MCLoc(@"需要纯净 1.09 版 eboot.bin", @"Clean v1.09 eboot.bin Required")
                    message:[NSString stringWithFormat:
                        MCLoc(@"已识别到《血源诅咒》，但当前 eboot.bin 不是受支持的纯净 v1.09（%@）。\n\ndvdroot_ps4/ 下的汉化与资源 Mod 可完整保留，仅需将 eboot.bin 替换为未离线硬改的纯净 v1.09 版本即可启动。",
                              @"Bloodborne was recognized, but eboot.bin is not clean v1.09 (%@).\n\nMods under dvdroot_ps4/ can remain untouched; replace only eboot.bin with an unmodified v1.09 binary."),
                        reason]];
            return;
        }
        NSString *bbEnginePath = [g.manifest[@"bb_engine_dylib"] isKindOfClass:NSString.class]
            ? g.manifest[@"bb_engine_dylib"]
            : [MCBootHome() stringByAppendingPathComponent:@"Documents/Runners/Bloodborne/libBloodborneEngine.dylib"];
        NSString *bbRecompPath = [g.manifest[@"bb_recomp_dylib"] isKindOfClass:NSString.class]
            ? g.manifest[@"bb_recomp_dylib"]
            : [MCBootHome() stringByAppendingPathComponent:@"Documents/Runners/Bloodborne/librecomp.dylib"];
        char engTeam[64] = "", recTeam[64] = "";
        BOOL engOk = (mc_read_macho_team(bbEnginePath.fileSystemRepresentation, engTeam, sizeof engTeam) == 0);
        BOOL recOk = (mc_read_macho_team(bbRecompPath.fileSystemRepresentation, recTeam, sizeof recTeam) == 0);
        NSString *engTeamStr = engOk ? @(engTeam) : @"unsigned";
        NSString *recTeamStr = recOk ? @(recTeam) : @"unsigned";
        BOOL teamMatch = (!self.hostTeam.length) ||
            (engOk && recOk && [self.hostTeam isEqualToString:engTeamStr] && [self.hostTeam isEqualToString:recTeamStr]);
        if (!teamMatch) {
            SecKeyRef tmpKey = NULL;
            CFArrayRef tmpChain = NULL;
            char certTeam[64] = "", certCn[256] = "";
            BOOL hasCert = [MCOnDevicePackager ensureIdentityLoadedFromAppSupport:MCAppSupportDir()
                                                                          outKey:&tmpKey
                                                                        outChain:&tmpChain
                                                                         outTeam:certTeam
                                                                        teamSize:sizeof(certTeam)
                                                                           outCN:certCn
                                                                          cnSize:sizeof(certCn)];
            if (tmpKey) CFRelease(tmpKey);
            if (tmpChain) CFRelease(tmpChain);
            if (hasCert) {
                [self resignGame:g force:NO completion:^(BOOL ok) {
                    if (ok) syncThenLaunch();
                }];
                return;
            }
            [self showAlert:MCLoc(@"需要同团队预签动态库", @"Pre-Signed Dylibs Required")
                    message:[NSString stringWithFormat:
                        MCLoc(@"未检测到 .p12 证书。请先导入 .p12 进行流式端侧重签，或在 Mac 端运行 tools/presign_bb_runner.sh（mc_sign_mac），使用团队证书 (%@) 预签 libBloodborneEngine.dylib (%@) 与 librecomp.dylib (%@) 后放入 Documents/Runners/Bloodborne/。",
                              @"No .p12 certificate imported. Import a .p12 for streaming on-device re-signing, or run tools/presign_bb_runner.sh (mc_sign_mac) on Mac with team %@ to pre-sign libBloodborneEngine.dylib (%@) and librecomp.dylib (%@) before placing them in Documents/Runners/Bloodborne/."),
                        self.hostTeam, engTeamStr, recTeamStr]];
            return;
        }
        MCPreflightMemoryStatus bbMem = MCPreflightCheckMemoryForMode(@"bb_native", NO);
        BOOL bbHi = (bbMem.availableMB >= 4608ULL);
        BBMachBoxProfile bbProf;
        BBMachBoxLoadProfile(g.dirPath, bbHi, &bbProf);
        if (bbProf.cpu_mode == BBProfileCpuModeForceJIT &&
            !MCBuiltinJITHasActiveLoopbackUtun(NULL) &&
            !machbox_is_jit_enabled()) {
            UIAlertController *al = [UIAlertController alertControllerWithTitle:MCLoc(@"需要 WireGuard 回环隧道以启用 Hybrid JIT", @"WireGuard Loopback Required for Hybrid JIT")
                                                                        message:MCLoc(@"你已将《血源诅咒》CPU 模式设为「🔥 强制混合 JIT」，但当前未检测到本机 10.7.0.2 WireGuard 隧道。\n\n请先打开 WireGuard 连接回环，或本次改用纯静态免 JIT 启动。",
                                                                                      @"Bloodborne CPU mode is set to [Force Hybrid JIT], but the 10.7.0.2 WireGuard loopback tunnel is inactive.\n\nConnect WireGuard first, or switch to Pure Static for this launch.")
                                                                 preferredStyle:UIAlertControllerStyleAlert];
            __weak typeof(self) weakSelf = self;
            [al addAction:[UIAlertAction actionWithTitle:MCLoc(@"打开 WireGuard", @"Open WireGuard") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
                NSURL *wgURL = [NSURL URLWithString:@"wireguard://"];
                if ([UIApplication.sharedApplication canOpenURL:wgURL]) {
                    [UIApplication.sharedApplication openURL:wgURL options:@{} completionHandler:nil];
                } else {
                    [weakSelf openGraphicsSettingsAtTab:2 focusItemId:nil];
                }
            }]];
            [al addAction:[UIAlertAction actionWithTitle:MCLoc(@"切为纯静态并启动", @"Use Pure Static & Launch") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
                BBMachBoxProfile p = bbProf;
                p.cpu_mode = BBProfileCpuModePureStatic;
                BBMachBoxSaveProfile(g.dirPath, &p);
                [weakSelf syncBBEngineSummaryCardIfSelected];
                syncThenLaunch();
            }]];
            [al addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
            [self presentViewController:al animated:YES completion:nil];
            return;
        }
        syncThenLaunch();
    } else if (g.needsResign) {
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
    UIApplication.sharedApplication.idleTimerDisabled = YES;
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
    title.text = self.gameTitle.length ? self.gameTitle : @"MachBox";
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
    t.text = MCLoc(@"MachBox 外屏 HDR 镜像已就绪", @"MachBox External HDR Mirror Ready");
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
        ? MCLoc(@"MachBox 电视独占输出已就绪", @"MachBox TV-Only Output Ready")
        : MCLoc(@"MachBox 外屏 HDR 镜像已就绪", @"MachBox External HDR Mirror Ready");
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
    if (gBootMode == BOOT_MODE_BB) return;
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
    if (gBootMode == BOOT_MODE_BB) return;
    (void)windowScene; (void)previousCoordinateSpace;
    (void)previousInterfaceOrientation; (void)previousTraitCollection;
    [self.mirrorVC syncMetalDrawableSize];
    ShimRefreshScreenSnapshotNow();
}
- (void)sceneDidDisconnect:(UIScene *)scene {
    (void)scene;
    if (gBootMode == BOOT_MODE_BB) return;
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

static void MCRecordBlackboxWithTicket(const char *home,
                                       MachBoxBlackboxStage stage,
                                       const MachBoxBootTicket *t,
                                       uint32_t availMB,
                                       uint32_t physMB,
                                       bool jitEnabled,
                                       const char *errDetail) {
    MachBoxBlackboxRecord bb;
    memset(&bb, 0, sizeof(bb));
    bb.stage = stage;
    snprintf(bb.stage_name, sizeof(bb.stage_name), "%s", machbox_blackbox_stage_name(stage));
    if (t) {
        snprintf(bb.game_id, sizeof(bb.game_id), "%s", t->game_id);
        snprintf(bb.game_title, sizeof(bb.game_title), "%s", t->game_title);
        snprintf(bb.mode, sizeof(bb.mode), "%s", t->mode_str);
    }
    bb.boot_avail_mem_mb = availMB;
    bb.physical_mem_mb = physMB;
    bb.jit_enabled = jitEnabled;
    bb.timestamp_unix = (uint64_t)time(NULL);
    if (errDetail && errDetail[0]) {
        snprintf(bb.last_error_detail, sizeof(bb.last_error_detail), "%s", errDetail);
    }
    machbox_blackbox_record(home, &bb);
}

static bool MCResolveMadeiraEnginePathC(const char *home, char *outPath, size_t outLen) {
    if (!outPath || outLen < 64) return false;
    outPath[0] = '\0';
    if (home && home[0]) {
        snprintf(outPath, outLen, "%s/Documents/Runners/Madeira/libMadeiraEngine.dylib", home);
        if (access(outPath, R_OK) == 0) return true;
    }
    char exePath[2048];
    uint32_t sz = (uint32_t)sizeof(exePath);
    if (_NSGetExecutablePath(exePath, &sz) == 0) {
        char *slash = strrchr(exePath, '/');
        if (slash) {
            *slash = '\0';
            snprintf(outPath, outLen, "%s/Frameworks/libMadeiraEngine.dylib", exePath);
            if (access(outPath, R_OK) == 0) return true;
        }
    }
    return false;
}

static bool MCResolveBBEnginePathC(const char *home, char *outPath, size_t outLen) {
    if (!home || !home[0] || !outPath || outLen < 64) return false;
    char raw[PATH_MAX];
    snprintf(raw, sizeof(raw), "%s/Documents/Runners/Bloodborne/libBloodborneEngine.dylib", home);
    char resolved[PATH_MAX];
    const char *p = realpath(raw, resolved) ? resolved : raw;
    if (access(p, R_OK) != 0) return false;
    snprintf(outPath, outLen, "%s", p);
    return true;
}

static bool MCResolveBBRecompPathC(const char *home, const MachBoxBootTicket *t, char *outPath, size_t outLen) {
    if (!outPath || outLen < 64) return false;
    const char *candidates[4] = { NULL, NULL, NULL, NULL };
    char buf1[PATH_MAX], buf2[PATH_MAX], buf3[PATH_MAX], buf4[PATH_MAX];
    int n = 0;
    if (t && t->runner_dylib[0]) {
        if (t->runner_dylib[0] == '/') {
            snprintf(buf1, sizeof(buf1), "%s", t->runner_dylib);
        } else if (home && home[0]) {
            snprintf(buf1, sizeof(buf1), "%s/%s", home, t->runner_dylib);
        } else {
            snprintf(buf1, sizeof(buf1), "%s", t->runner_dylib);
        }
        candidates[n++] = buf1;
    }
    if (t && t->working_dir[0]) {
        if (t->working_dir[0] == '/') {
            snprintf(buf2, sizeof(buf2), "%s/librecomp.dylib", t->working_dir);
        } else if (home && home[0]) {
            snprintf(buf2, sizeof(buf2), "%s/%s/librecomp.dylib", home, t->working_dir);
        } else {
            snprintf(buf2, sizeof(buf2), "%s/librecomp.dylib", t->working_dir);
        }
        candidates[n++] = buf2;
    }
    if (t && t->entry_path[0]) {
        if (t->entry_path[0] == '/') {
            snprintf(buf3, sizeof(buf3), "%s/librecomp.dylib", t->entry_path);
        } else if (home && home[0]) {
            snprintf(buf3, sizeof(buf3), "%s/%s/librecomp.dylib", home, t->entry_path);
        } else {
            snprintf(buf3, sizeof(buf3), "%s/librecomp.dylib", t->entry_path);
        }
        candidates[n++] = buf3;
    }
    if (home && home[0]) {
        snprintf(buf4, sizeof(buf4), "%s/Documents/Runners/Bloodborne/librecomp.dylib", home);
        candidates[n++] = buf4;
    }
    for (int i = 0; i < n; i++) {
        char resolved[PATH_MAX];
        const char *p = realpath(candidates[i], resolved) ? resolved : candidates[i];
        if (access(p, R_OK) == 0) {
            snprintf(outPath, outLen, "%s", p);
            return true;
        }
    }
    return false;
}

static void MCBBLifecycleCallback(int event_code, int exit_status, void *userdata) {
    (void)userdata;
    const char *home = getenv("HOME");
    if (!home || !home[0]) home = ".";
    if (event_code == BB_MACHBOX_EVENT_RESTART) {
        gBootTicket.created_at_unix = (uint64_t)time(NULL);
        machbox_boot_write_ticket(home, &gBootTicket, NULL, 0);
        MCRecordBlackboxWithTicket(home, MB_STAGE_06_CLEAN_EXIT, &gBootTicket, 0, 0, false, "bb_native restart");
        MCSaveMarkGameSessionCleanExit(gBootTicket.game_id[0] ? @(gBootTicket.game_id) : nil);
    } else if (event_code == BB_MACHBOX_EVENT_EXIT) {
        char tpath[1024];
        if (machbox_boot_ticket_path(home, tpath, sizeof(tpath)) == 0) {
            unlink(tpath);
        }
        char msg[64] = "";
        if (exit_status != 0) {
            snprintf(msg, sizeof(msg), "bb_native exit=%d", exit_status);
        }
        MCRecordBlackboxWithTicket(home, MB_STAGE_06_CLEAN_EXIT, &gBootTicket, 0, 0, false, msg);
        MCSaveMarkGameSessionCleanExit(gBootTicket.game_id[0] ? @(gBootTicket.game_id) : nil);
    }
}

static bool MCMadeiraIsFullRuntimeLoaded(void) {
    if (!gMadeiraHandle) return false;
    typedef bool (*is_full_fn_t)(void);
    is_full_fn_t fn = (is_full_fn_t)dlsym(gMadeiraHandle, "machbox_madeira_is_full_runtime");
    return fn ? fn() : false;
}

static int32_t MCExecuteMadeiraLaunchWithCurrentTicket(const MCPreflightMemoryStatus *memSt,
                                                       char *outErr,
                                                       size_t outErrLen) {
    if (outErr && outErrLen > 0) outErr[0] = '\0';
    const char *home = MCBootHome().fileSystemRepresentation;
    bool jitOk = machbox_is_jit_enabled();
    MCRecordBlackboxWithTicket(home, MB_STAGE_03_PREFLIGHT_PASSED, &gBootTicket,
                               (uint32_t)memSt->availableMB, (uint32_t)(memSt->physicalGB * 1024.0),
                               jitOk, "");
    typedef int32_t (*launch_fn_t)(const MachBoxMadeiraLaunchConfig *, char *, size_t);
    launch_fn_t launchFn = gMadeiraHandle
        ? (launch_fn_t)dlsym(gMadeiraHandle, "machbox_madeira_launch_game")
        : NULL;
    if (!launchFn) {
        if (outErr && outErrLen > 0) {
            snprintf(outErr, outErrLen, "Missing machbox_madeira_launch_game symbol in libMadeiraEngine.dylib");
        }
        return MACHBOX_MADEIRA_ERR_LAUNCH_FAILED;
    }

    MCRecordBlackboxWithTicket(home, MB_STAGE_04_ENGINE_DLOPEN_OK, &gBootTicket,
                               (uint32_t)memSt->availableMB, (uint32_t)(memSt->physicalGB * 1024.0),
                               jitOk, "");
    MachBoxMadeiraLaunchConfig cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.struct_size = (uint32_t)sizeof(cfg);
    NSString *x86Entry = @(gBootTicket.entry_path);
    if (x86Entry.length && ![x86Entry hasPrefix:@"/"]) {
        x86Entry = [NSHomeDirectory() stringByAppendingPathComponent:x86Entry];
    }
    NSString *x86Work = @(gBootTicket.working_dir);
    if (x86Work.length && ![x86Work hasPrefix:@"/"]) {
        x86Work = [NSHomeDirectory() stringByAppendingPathComponent:x86Work];
    }
    cfg.exe_path = x86Entry.fileSystemRepresentation;
    cfg.working_dir = x86Work.fileSystemRepresentation;
    NSDictionary *x86Manifest = nil;
    if (x86Work.length) {
        NSData *md0 = [NSData dataWithContentsOfFile:[x86Work stringByAppendingPathComponent:@"game_manifest.json"]];
        if (md0) {
            id obj0 = [NSJSONSerialization JSONObjectWithData:md0 options:0 error:nil];
            if ([obj0 isKindOfClass:NSDictionary.class]) x86Manifest = (NSDictionary *)obj0;
        }
    }
    NSString *prefixDir = x86Work.length
        ? [[MCSteamCloudManager shared] winePrefixDirForGameDir:x86Work
                                                       manifest:(x86Manifest ?: @{@"id": @(gBootTicket.game_id)})]
        : [MCAppSupportDir() stringByAppendingPathComponent:
           [NSString stringWithFormat:@"wineprefix_%s", gBootTicket.game_id]];
    [NSFileManager.defaultManager createDirectoryAtPath:prefixDir withIntermediateDirectories:YES attributes:nil error:nil];
    cfg.wine_prefix_dir = prefixDir.fileSystemRepresentation;
    cfg.game_id = gBootTicket.game_id;
    cfg.target_fps_cap = (memSt->physicalGB < 6.5) ? 30 : 60;
    cfg.low_memory_mode = (memSt->physicalGB < 6.5);
    cfg.touch_mouse_mode = gBootTicket.touch_mouse_mode;
    BOOL useShiftJIS = NO;
    NSString *x86SteamAppId = nil;
    if (x86Work.length) {
        NSData *md = [NSData dataWithContentsOfFile:[x86Work stringByAppendingPathComponent:@"game_manifest.json"]];
        if (md) {
            NSDictionary *m = [NSJSONSerialization JSONObjectWithData:md options:0 error:nil];
            if ([m isKindOfClass:NSDictionary.class]) {
                if ([m[@"shift_jis_locale"] respondsToSelector:@selector(boolValue)]) {
                    useShiftJIS = [m[@"shift_jis_locale"] boolValue];
                }
                id sid = m[@"steam_app_id"];
                if (sid && [sid description].length && ![[sid description] isEqualToString:@"0"]) {
                    x86SteamAppId = [sid description];
                }
            }
        }
        if (!x86SteamAppId.length) {
            NSString *winDir = [x86Work stringByAppendingPathComponent:@"WinGame"];
            NSString *txt = [NSString stringWithContentsOfFile:[winDir stringByAppendingPathComponent:@"steam_appid.txt"]
                                                      encoding:NSUTF8StringEncoding error:nil];
            txt = [txt stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (txt.length && ![txt isEqualToString:@"0"]) x86SteamAppId = txt;
        }
        if (x86SteamAppId.length) {
            setenv("SteamAppId", x86SteamAppId.UTF8String, 1);
            setenv("SteamGameId", x86SteamAppId.UTF8String, 1);
            NSString *body = [NSString stringWithFormat:@"%@\n", x86SteamAppId];
            NSFileManager *sfm = NSFileManager.defaultManager;
            NSString *winDir = [x86Work stringByAppendingPathComponent:@"WinGame"];
            NSString *exeDir = [x86Entry stringByDeletingLastPathComponent];
            for (NSString *dir in @[winDir ?: @"", exeDir ?: @""]) {
                if (dir.length && [sfm fileExistsAtPath:dir]) {
                    NSString *p = [dir stringByAppendingPathComponent:@"steam_appid.txt"];
                    if (![sfm fileExistsAtPath:p]) {
                        [body writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil];
                    }
                }
            }
        }
    }
    cfg.shift_jis_locale = useShiftJIS ? true : false;
    uint64_t activeSid = [[MCSteamCloudManager shared] activeSteamId64];
    if (activeSid > 0) {
        NSString *sidStr = [NSString stringWithFormat:@"%llu", (unsigned long long)activeSid];
        setenv("MACHBOX_STEAM_ID", sidStr.UTF8String, 1);
    }
    MCSanitizeWinePrefixProxyRegistry(prefixDir);
    MCRotateOversizedLogsIfNeeded(MCDefaultLogMaxBytes());

    int32_t rc = launchFn(&cfg, outErr, outErrLen);
    if (rc == MACHBOX_MADEIRA_OK) {
        gBootGameActive = true;
        MCSaveMarkGameSessionStarted(@(gBootTicket.game_id));
        if (MCMadeiraIsFullRuntimeLoaded()) {
            MachBoxBootTicket savedTicket = gBootTicket;
            uint32_t avMB = (uint32_t)memSt->availableMB;
            uint32_t phMB = (uint32_t)(memSt->physicalGB * 1024.0);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                MCRecordBlackboxWithTicket(MCBootHome().fileSystemRepresentation,
                                           MB_STAGE_05_FIRST_FRAME_PRESENTED, &savedTicket,
                                           avMB, phMB, true, "");
            });
        } else {
            MCRecordBlackboxWithTicket(home, MB_STAGE_06_CLEAN_EXIT, &gBootTicket,
                                       (uint32_t)memSt->availableMB, (uint32_t)(memSt->physicalGB * 1024.0),
                                       jitOk, "");
        }
    } else {
        MCRecordBlackboxWithTicket(home, MB_STAGE_04_ENGINE_DLOPEN_OK, &gBootTicket,
                                   (uint32_t)memSt->availableMB, (uint32_t)(memSt->physicalGB * 1024.0),
                                   jitOk, (outErr && outErr[0]) ? outErr : "Madeira launch failed");
    }
    return rc;
}

@interface MCMadeiraMetalView : UIView
@property (nonatomic, readonly) CAMetalLayer *metalLayer;
@end

@implementation MCMadeiraMetalView
+ (Class)layerClass { return CAMetalLayer.class; }
- (CAMetalLayer *)metalLayer { return (CAMetalLayer *)self.layer; }
@end

@interface MCGameKeyboardField : UITextField <UITextFieldDelegate>
@property (nonatomic, copy) void (^onCommitText)(NSString *text);
@property (nonatomic, copy) void (^onKeyVK)(int32_t vk, BOOL down);
@property (nonatomic, copy) void (^onDismissRequested)(void);
@property (nonatomic, assign) BOOL ignoreTextChange;
- (void)resetSentinel;
@end

@implementation MCGameKeyboardField

- (BOOL)canBecomeFirstResponder {
    return YES;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    (void)point;
    (void)event;
    // Never steal touch gestures from the game surface, while staying 100% eligible for UIKit first responder.
    return nil;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.alpha = 0.02;
        self.userInteractionEnabled = YES;
        self.enabled = YES;
        self.hidden = NO;
        self.autocorrectionType = UITextAutocorrectionTypeNo;
        self.autocapitalizationType = UITextAutocapitalizationTypeNone;
        self.smartQuotesType = UITextSmartQuotesTypeNo;
        self.smartDashesType = UITextSmartDashesTypeNo;
        self.spellCheckingType = UITextSpellCheckingTypeNo;
        self.returnKeyType = UIReturnKeySend;
        self.keyboardAppearance = UIKeyboardAppearanceDark;
        self.delegate = self;
        self.text = @" ";
        [self addTarget:self action:@selector(handleEditingChanged) forControlEvents:UIControlEventEditingChanged];
        self.inputAccessoryView = [self buildAccessoryBar];
    }
    return self;
}

- (void)resetSentinel {
    self.ignoreTextChange = YES;
    self.text = @" ";
    self.ignoreTextChange = NO;
}

- (void)deleteBackward {
    BOOL hadMarked = (self.markedTextRange != nil);
    [super deleteBackward];
    if (!hadMarked && self.onKeyVK) {
        self.onKeyVK(0x08 /* VK_BACK */, YES);
        self.onKeyVK(0x08 /* VK_BACK */, NO);
    }
}

- (void)handleEditingChanged {
    if (self.ignoreTextChange) return;
    if (self.markedTextRange != nil) return;
    NSString *cur = self.text ?: @"";
    NSString *delta = nil;
    if (cur.length > 1 && [cur hasPrefix:@" "]) {
        delta = [cur substringFromIndex:1];
    } else if (cur.length > 0 && ![cur isEqualToString:@" "]) {
        delta = cur;
    }
    [self resetSentinel];
    if (delta.length && self.onCommitText) {
        self.onCommitText(delta);
    }
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    (void)textField;
    if (self.onKeyVK) {
        self.onKeyVK(0x0D /* VK_RETURN */, YES);
        self.onKeyVK(0x0D /* VK_RETURN */, NO);
    }
    return NO;
}

- (UIView *)buildAccessoryBar {
    UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, UIScreen.mainScreen.bounds.size.width, 44)];
    bar.backgroundColor = [UIColor colorWithRed:0.08 green:0.10 blue:0.15 alpha:0.96];
    UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(0, 0, UIScreen.mainScreen.bounds.size.width, 0.5)];
    sep.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    sep.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.18];
    [bar addSubview:sep];

    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.showsHorizontalScrollIndicator = NO;
    [bar addSubview:scroll];

    UIStackView *row = [UIStackView new];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 8;
    row.alignment = UIStackViewAlignmentCenter;
    [scroll addSubview:row];

    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:bar.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:bar.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor constant:8],
        [scroll.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:-8],
        [row.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:6],
        [row.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-6],
        [row.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [row.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [row.heightAnchor constraintEqualToConstant:32],
    ]];

    NSArray<NSDictionary *> *items = @[
        @{@"t": @"ESC",                              @"k": @(0x1B)},
        @{@"t": MCLoc(@"中文输入", @"CJK"),          @"k": @(-3)},
        @{@"t": @"Tab",                              @"k": @(0x09)},
        @{@"t": MCLoc(@"回车 Enter", @"Enter"),      @"k": @(0x0D)},
        @{@"t": MCLoc(@"退格 Backspace", @"Backspace"), @"k": @(0x08)},
        @{@"t": MCLoc(@"粘贴", @"Paste"),            @"k": @(-1)},
        @{@"t": @"←",                                @"k": @(0x25)},
        @{@"t": @"↑",                                @"k": @(0x26)},
        @{@"t": @"↓",                                @"k": @(0x28)},
        @{@"t": @"→",                                @"k": @(0x27)},
        @{@"t": MCLoc(@"收起键盘", @"Hide Keyboard"), @"k": @(-2)},
    ];

    for (NSDictionary *item in items) {
        NSInteger code = [item[@"k"] integerValue];
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.tag = code;
        UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
        cfg.title = item[@"t"];
        cfg.contentInsets = NSDirectionalEdgeInsetsMake(4, 10, 4, 10);
        cfg.baseForegroundColor = UIColor.whiteColor;
        cfg.background.backgroundColor = (code == -3)
            ? [UIColor colorWithRed:0.12 green:0.52 blue:0.46 alpha:0.96]
            : (code == -2)
                ? [UIColor colorWithRed:0.12 green:0.55 blue:0.48 alpha:1.0]
                : [UIColor colorWithWhite:1.0 alpha:0.12];
        cfg.background.cornerRadius = 8;
        btn.configuration = cfg;
        [btn addTarget:self action:@selector(onAccessoryButtonTap:) forControlEvents:UIControlEventTouchUpInside];
        [row addArrangedSubview:btn];
    }
    return bar;
}

- (void)onAccessoryButtonTap:(UIButton *)btn {
    NSInteger code = btn.tag;
    if (code == -3) {
        if (self.onDismissRequested) self.onDismissRequested();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:MCGameKeyboardCJKPromptNotification object:nil];
        });
        return;
    }
    if (code == -2) {
        if (self.onDismissRequested) self.onDismissRequested();
        return;
    }
    if (code == -1) {
        NSString *s = UIPasteboard.generalPasteboard.string;
        if (s.length && self.onCommitText) {
            self.onCommitText(s);
        }
        return;
    }
    if (self.onKeyVK) {
        self.onKeyVK((int32_t)code, YES);
        self.onKeyVK((int32_t)code, NO);
    }
}

@end

@interface MCMadeiraHostViewController : GCEventViewController {
    MachBoxKbdFallbackState _kbdFallbackState;
}
@property (nonatomic) MCPreflightMemoryStatus memStatus;
@property (nonatomic, strong) MCMadeiraMetalView *metalView;
@property (nonatomic, strong) UIView *statusPill;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) MCGameKeyboardField *keyboardField;
@property (nonatomic, assign) BOOL keyboardVisible;
@property (nonatomic, assign) BOOL keyboardOpenedAutomatically;
@property (nonatomic, assign) BOOL forceSystemKbdOnce;
@property (nonatomic, assign) uint64_t kbdRequestToken;
@property (nonatomic, assign) CGSize guestSize;
@property (nonatomic, assign) CGRect lastLoggedContainerBounds;
@property (nonatomic, assign) CGRect lastLoggedMetalFrame;
@property (nonatomic, assign) CGSize lastLoggedGuestSize;
@property (nonatomic, assign) BOOL launchStarted;
@property (nonatomic, assign) BOOL surfaceSeeded;
@property (nonatomic, assign) BOOL observingDrawableSize;
@property (nonatomic, strong) NSTimer *exitMonitorTimer;
@property (nonatomic, assign) BOOL exitAlertShown;
@property (nonatomic, assign) BOOL firstFrameLogged;
@end

static __weak MCMadeiraHostViewController *gActiveMadeiraHostVC = nil;
static void MCMadeiraTextInputStateCallback(bool active, const char *reason, void *ctx);

@implementation MCMadeiraHostViewController

- (void)dealloc {
    if (gActiveMadeiraHostVC == self) {
        gActiveMadeiraHostVC = nil;
    }
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (_observingDrawableSize && _metalView.metalLayer) {
        @try {
            [_metalView.metalLayer removeObserver:self forKeyPath:@"drawableSize" context:nil];
        } @catch (__unused NSException *ex) {
        }
        _observingDrawableSize = NO;
    }
    [[MCTouchMouseController shared] detachSession];
    [[MCGamepadBus shared] stopSession];
    if (gMadeiraHandle) {
        typedef void (*set_ti_cb_t)(MachBoxMadeiraTextInputCallback, void *);
        set_ti_cb_t setCb = (set_ti_cb_t)dlsym(gMadeiraHandle, "machbox_madeira_set_text_input_callback");
        if (setCb) setCb(NULL, NULL);
    }
    [_exitMonitorTimer invalidate];
    _exitMonitorTimer = nil;
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[MCTouchMouseController shared] detachSession];
    [[MCGamepadBus shared] stopSession];
    if (gMadeiraHandle) {
        typedef void (*set_ti_cb_t)(MachBoxMadeiraTextInputCallback, void *);
        set_ti_cb_t setCb = (set_ti_cb_t)dlsym(gMadeiraHandle, "machbox_madeira_set_text_input_callback");
        if (setCb) setCb(NULL, NULL);
    }
    [self.keyboardField resignFirstResponder];
    [self.exitMonitorTimer invalidate];
    self.exitMonitorTimer = nil;
}

- (void)returnToLibrary {
    [[MCTouchMouseController shared] detachSession];
    [[MCGamepadBus shared] stopSession];
    if (gMadeiraHandle) {
        typedef void (*set_ti_cb_t)(MachBoxMadeiraTextInputCallback, void *);
        set_ti_cb_t setCb = (set_ti_cb_t)dlsym(gMadeiraHandle, "machbox_madeira_set_text_input_callback");
        if (setCb) setCb(NULL, NULL);
    }
    [self.keyboardField resignFirstResponder];
    [self.exitMonitorTimer invalidate];
    self.exitMonitorTimer = nil;
    [[MCUnifiedHUDController shared] detachHUD];
    if (self.presentingViewController) {
        [self dismissViewControllerAnimated:YES completion:^{
            [[MCGamepadNavigator shared] start];
        }];
    } else if (gMainIpadWindow) {
        MCLibraryViewController *lib = [MCLibraryViewController new];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:lib];
        nav.navigationBarHidden = YES;
        gMainIpadWindow.rootViewController = nav;
        [[MCGamepadNavigator shared] start];
    }
}

- (NSString *)recentMadeiraLogSummary {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *logPath = [docs stringByAppendingPathComponent:@"madeira-log.txt"];
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:logPath];
    if (!fh) {
        return MCLoc(@"Wine 进程已退出（未找到 Documents/madeira-log.txt）。",
                     @"Wine process exited (Documents/madeira-log.txt not found).");
    }
    unsigned long long len = [fh seekToEndOfFile];
    unsigned long long tail = 16384;
    if (len > tail) {
        [fh seekToFileOffset:(len - tail)];
    } else {
        [fh seekToFileOffset:0];
    }
    NSData *data = [fh readDataToEndOfFile];
    [fh closeFile];
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
        ?: [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    if (!text.length) {
        return MCLoc(@"Wine 进程已退出（日志为空）。", @"Wine process exited (empty log).");
    }
    NSArray<NSString *> *rawLines = [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    NSMutableArray<NSString *> *filtered = [NSMutableArray array];
    NSMutableArray<NSString *> *nonEmpty = [NSMutableArray array];
    for (NSString *line in rawLines) {
        NSString *t = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!t.length) continue;
        [nonEmpty addObject:t];
        if ([t rangeOfString:@"err:"].location != NSNotFound ||
            [t rangeOfString:@"Wine exited"].location != NSNotFound ||
            [t rangeOfString:@"Unhandled exception"].location != NSNotFound ||
            [t rangeOfString:@"[nls-missing]"].location != NSNotFound ||
            [t rangeOfString:@"[display]"].location != NSNotFound ||
            [t rangeOfString:@"FAIL"].location != NSNotFound) {
            [filtered addObject:t];
        }
    }
    NSArray<NSString *> *src = filtered.count ? filtered : nonEmpty;
    NSUInteger keep = MIN((NSUInteger)8, src.count);
    NSArray<NSString *> *tailLines = [src subarrayWithRange:NSMakeRange(src.count - keep, keep)];
    NSString *joined = [tailLines componentsJoinedByString:@"\n"];
    if (joined.length > 700) {
        joined = [@"...\n" stringByAppendingString:[joined substringFromIndex:(joined.length - 696)]];
    }
    return joined.length ? joined : MCLoc(@"Wine 进程已意外退出。", @"Wine process exited unexpectedly.");
}

- (void)startExitMonitor {
    [self.exitMonitorTimer invalidate];
    self.exitMonitorTimer = nil;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s.exitAlertShown) return;
        s.exitMonitorTimer = [NSTimer scheduledTimerWithTimeInterval:1.5 repeats:YES block:^(__unused NSTimer *t) {
            __strong typeof(weakSelf) ss = weakSelf;
            if (!ss || ss.exitAlertShown) {
                [t invalidate];
                return;
            }
            typedef bool (*is_running_fn_t)(void);
            typedef uint64_t (*frame_count_fn_t)(void);
            is_running_fn_t isRunning = gMadeiraHandle
                ? (is_running_fn_t)dlsym(gMadeiraHandle, "machbox_madeira_is_running")
                : NULL;
            if (!isRunning || isRunning()) {
                frame_count_fn_t frameFn = gMadeiraHandle
                    ? (frame_count_fn_t)dlsym(gMadeiraHandle, "machbox_madeira_frame_count")
                    : NULL;
                if (frameFn) {
                    uint64_t frames = frameFn();
                    NSLog(@"[MadeiraHost] running=1 frames=%llu", (unsigned long long)frames);
                    if (frames > 0 && !ss.firstFrameLogged) {
                        ss.firstFrameLogged = YES;
                        ss.statusPill.hidden = YES;
                        ss.statusPill.alpha = 0.0;
                        MCRecordBlackboxWithTicket(MCBootHome().fileSystemRepresentation,
                                                   MB_STAGE_05_FIRST_FRAME_PRESENTED, &gBootTicket,
                                                   (uint32_t)ss.memStatus.availableMB,
                                                   (uint32_t)(ss.memStatus.physicalGB * 1024.0),
                                                   true, "");
                    }
                }
                return;
            }

            ss.exitAlertShown = YES;
            [ss.exitMonitorTimer invalidate];
            ss.exitMonitorTimer = nil;
            [[MCUnifiedHUDController shared] detachHUD];
            ss.statusPill.hidden = YES;

            NSString *summary = [ss recentMadeiraLogSummary];
            UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"Madeira x86 进程已退出", @"Madeira x86 Process Exited")
                                                                        message:summary
                                                                 preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"返回游戏库", @"Back to Library")
                                                   style:UIAlertActionStyleDefault
                                                 handler:^(__unused UIAlertAction *act) {
                [ss returnToLibrary];
            }]];
            if (!ss.presentedViewController) {
                [ss presentViewController:ac animated:YES completion:nil];
            }
        }];
    });
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }

- (void)viewDidLoad {
    [super viewDidLoad];
    gActiveMadeiraHostVC = self;
    self.controllerUserInteractionEnabled = NO;
    machbox_kbd_fallback_init(&_kbdFallbackState, 250);
    self.view.backgroundColor = UIColor.blackColor;
    self.view.multipleTouchEnabled = YES;

    MCMadeiraMetalView *mv = [[MCMadeiraMetalView alloc] initWithFrame:self.view.bounds];
    mv.autoresizingMask = UIViewAutoresizingNone;
    mv.backgroundColor = UIColor.blackColor;
    mv.userInteractionEnabled = NO;
    [self.view addSubview:mv];
    self.metalView = mv;
    [mv.metalLayer addObserver:self forKeyPath:@"drawableSize" options:NSKeyValueObservingOptionNew context:nil];
    self.observingDrawableSize = YES;

    MCGameKeyboardField *kf = [[MCGameKeyboardField alloc] initWithFrame:CGRectMake(2, 2, 4, 4)];
    kf.alpha = 0.02;
    kf.userInteractionEnabled = YES;
    kf.enabled = YES;
    kf.hidden = NO;
    kf.backgroundColor = UIColor.clearColor;
    kf.textColor = UIColor.clearColor;
    kf.tintColor = UIColor.clearColor;
    __weak typeof(self) weakSelf = self;
    kf.onCommitText = ^(NSString *text) {
        [weakSelf injectTextIntoMadeira:text];
    };
    kf.onKeyVK = ^(int32_t vk, BOOL down) {
        [weakSelf injectKeyVKIntoMadeira:vk down:down];
    };
    kf.onDismissRequested = ^{
        [weakSelf hideSoftKeyboardFromAuto:NO];
    };
    [self.view addSubview:kf];
    self.keyboardField = kf;

    UITapGestureRecognizer *threeTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onThreeFingerTap:)];
    threeTap.numberOfTouchesRequired = 3;
    threeTap.cancelsTouchesInView = NO;
    [self.view addGestureRecognizer:threeTap];

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(onKeyboardToggleNotification:) name:MCGameKeyboardToggleNotification object:nil];
    [nc addObserver:self selector:@selector(onKeyboardSetVisibleNotification:) name:MCGameKeyboardSetVisibleNotification object:nil];
    [nc addObserver:self selector:@selector(onKeyboardTextInjectNotification:) name:MCGameKeyboardTextInjectNotification object:nil];
    [nc addObserver:self selector:@selector(onKeyboardKeyVKNotification:) name:MCGameKeyboardKeyVKNotification object:nil];
    [nc addObserver:self selector:@selector(onKeyboardForceSystemNotification:) name:MCGameKeyboardForceSystemNotification object:nil];
    [nc addObserver:self selector:@selector(onKeyboardCJKPromptNotification:) name:MCGameKeyboardCJKPromptNotification object:nil];
    [nc addObserver:self selector:@selector(onMadeiraDisplayModeChangedNotification:) name:@"MadeiraDisplayModeChanged" object:nil];
    [nc addObserver:self selector:@selector(onSystemKeyboardWillShow:) name:UIKeyboardWillShowNotification object:nil];
    [nc addObserver:self selector:@selector(onSystemKeyboardWillChangeFrame:) name:UIKeyboardWillChangeFrameNotification object:nil];
    [nc addObserver:self selector:@selector(onSystemKeyboardWillHide:) name:UIKeyboardWillHideNotification object:nil];
}

- (void)injectUnicodeTextIntoMadeira:(NSString *)text {
    if (!text.length || !gMadeiraHandle) return;
    typedef void (*unicode_fn_t)(const uint16_t *, size_t);
    static void *cachedHandle = NULL;
    static unicode_fn_t unicodeFn = NULL;
    if (cachedHandle != gMadeiraHandle) {
        cachedHandle = gMadeiraHandle;
        unicodeFn = (unicode_fn_t)dlsym(gMadeiraHandle, "machbox_madeira_inject_unicode_text");
    }
    if (unicodeFn) {
        NSUInteger len = text.length;
        uint16_t stackBuf[128];
        uint16_t *buf = (len <= 128) ? stackBuf : (uint16_t *)malloc(len * sizeof(uint16_t));
        if (buf) {
            [text getCharacters:buf range:NSMakeRange(0, len)];
            unicodeFn(buf, (size_t)len);
            if (buf != stackBuf) free(buf);
            return;
        }
    }
    typedef void (*text_fn_t)(const char *);
    text_fn_t textFn = (text_fn_t)dlsym(gMadeiraHandle, "machbox_madeira_text_event");
    if (textFn) textFn(text.UTF8String);
}

- (void)injectTextIntoMadeira:(NSString *)text {
    if (!text.length || !gMadeiraHandle) return;
    NSUInteger len = text.length;
    for (NSUInteger i = 0; i < len; i++) {
        if ([text characterAtIndex:i] > 0x7E) {
            [self injectUnicodeTextIntoMadeira:text];
            return;
        }
    }
    typedef void (*text_fn_t)(const char *);
    static void *cachedHandle = NULL;
    static text_fn_t textFn = NULL;
    if (cachedHandle != gMadeiraHandle) {
        cachedHandle = gMadeiraHandle;
        textFn = (text_fn_t)dlsym(gMadeiraHandle, "machbox_madeira_text_event");
    }
    if (textFn) {
        textFn(text.UTF8String);
    }
}

- (void)injectKeyVKIntoMadeira:(int32_t)vk down:(BOOL)down {
    if (!gMadeiraHandle) return;
    typedef void (*key_fn_t)(int32_t, bool);
    static void *cachedHandle = NULL;
    static key_fn_t keyFn = NULL;
    if (cachedHandle != gMadeiraHandle) {
        cachedHandle = gMadeiraHandle;
        keyFn = (key_fn_t)dlsym(gMadeiraHandle, "machbox_madeira_key_event");
    }
    if (keyFn) {
        keyFn(vk, down ? true : false);
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    if ([keyPath isEqualToString:@"drawableSize"] && object == self.metalView.metalLayer) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self layoutMetalViewForCurrentSurface];
        });
        return;
    }
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
}

- (void)onMadeiraDisplayModeChangedNotification:(NSNotification *)n {
    (void)n;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self layoutMetalViewForCurrentSurface];
    });
}

- (void)showSoftKeyboardAuto:(BOOL)isAuto {
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL forceSys = self.forceSystemKbdOnce;
        self.forceSystemKbdOnce = NO;
        BOOL hwAttached = (GCKeyboard.coalescedKeyboard != nil);
        if (isAuto && hwAttached) {
            machbox_diag_log(MB_DIAG_INFO, "KBD", "auto keyboard skipped (hardware/HID keyboard attached)");
            return;
        }
        if (!self.keyboardField) {
            machbox_diag_log(MB_DIAG_ERR, "KBD", "showSoftKeyboard failed: keyboardField nil");
            if (!isAuto) {
                [NSNotificationCenter.defaultCenter postNotificationName:MCBuiltinKeyboardSetVisibleNotification
                                                                  object:nil
                                                                userInfo:@{@"visible": @(YES), @"reason": @"field_nil"}];
            }
            return;
        }
        if (isAuto) {
            if (!self.keyboardVisible && ![self.keyboardField isFirstResponder]) {
                self.keyboardOpenedAutomatically = YES;
            }
        } else {
            self.keyboardOpenedAutomatically = NO;
        }
        if (self.view.window && !self.view.window.isKeyWindow) {
            [self.view.window makeKeyWindow];
        }
        BOOL ok = [self.keyboardField isFirstResponder];
        if (forceSys && ok) {
            [self.keyboardField resignFirstResponder];
            [self.keyboardField reloadInputViews];
            ok = NO;
        }
        if (!ok) {
            [self.keyboardField resetSentinel];
            ok = [self.keyboardField becomeFirstResponder];
        }
        machbox_diag_log(ok ? MB_DIAG_INFO : MB_DIAG_WARN,
                         "KBD",
                         "becomeFirstResponder auto=%d ok=%d win=%p canKey=%d key=%d uie=%d hw=%d",
                         (int)isAuto,
                         (int)ok,
                         (__bridge void *)self.view.window,
                         (int)(self.view.window ? self.view.window.canBecomeKeyWindow : NO),
                         (int)(self.view.window ? self.view.window.isKeyWindow : NO),
                         (int)self.keyboardField.userInteractionEnabled,
                         (int)hwAttached);

        if (!isAuto) {
            uint64_t nowMs = (uint64_t)llround(CACurrentMediaTime() * 1000.0);
            BOOL hwSuppressed = forceSys ? NO : hwAttached;
            BOOL immFallback = machbox_kbd_fallback_begin_request(&self->_kbdFallbackState,
                                                                  nowMs,
                                                                  ok ? true : false,
                                                                  hwSuppressed ? true : false);
            if (immFallback) {
                machbox_diag_log(MB_DIAG_WARN, "KBD", "immediate fallback to builtin keyboard (ok=%d hw=%d)", (int)ok, (int)hwAttached);
                [NSNotificationCenter.defaultCenter postNotificationName:MCBuiltinKeyboardSetVisibleNotification
                                                                  object:nil
                                                                userInfo:@{@"visible": @(YES), @"reason": ok ? @"hw_kbd" : @"become_no"}];
                return;
            }

            uint64_t tok = ++self.kbdRequestToken;
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(250 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) s = weakSelf;
                if (!s || s.kbdRequestToken != tok) return;
                uint64_t pollMs = (uint64_t)llround(CACurrentMediaTime() * 1000.0);
                if (!s.keyboardVisible && machbox_kbd_fallback_poll_timeout(&s->_kbdFallbackState, pollMs)) {
                    machbox_diag_log(MB_DIAG_WARN, "KBD", "system keyboard 250ms timeout -> presenting builtin keyboard");
                    [NSNotificationCenter.defaultCenter postNotificationName:MCBuiltinKeyboardSetVisibleNotification
                                                                      object:nil
                                                                    userInfo:@{@"visible": @(YES), @"reason": @"timeout_250ms"}];
                }
            });
        }
    });
}

- (void)hideSoftKeyboardFromAuto:(BOOL)isAuto {
    if (isAuto && !self.keyboardOpenedAutomatically) {
        return;
    }
    self.keyboardOpenedAutomatically = NO;
    self.keyboardVisible = NO;
    self.kbdRequestToken++;
    machbox_kbd_fallback_reset(&_kbdFallbackState);
    if ([self.keyboardField isFirstResponder]) {
        [self.keyboardField resignFirstResponder];
    }
    if (self.metalView && !CGAffineTransformIsIdentity(self.metalView.transform)) {
        self.metalView.transform = CGAffineTransformIdentity;
    }
    if (!isAuto) {
        [NSNotificationCenter.defaultCenter postNotificationName:MCBuiltinKeyboardSetVisibleNotification
                                                          object:nil
                                                        userInfo:@{@"visible": @(NO), @"reason": @"hide_manual"}];
    }
}

- (void)toggleSoftKeyboard {
    if ([self.keyboardField isFirstResponder] || self.keyboardVisible || [[MCUnifiedHUDController shared] isBuiltinKeyboardVisible]) {
        [self hideSoftKeyboardFromAuto:NO];
    } else {
        [self showSoftKeyboardAuto:NO];
    }
}

- (void)onThreeFingerTap:(UITapGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateEnded) {
        MCUnifiedHUDController *hud = [MCUnifiedHUDController shared];
        if (hud.isFullHidden || (CACurrentMediaTime() - hud.lastFullHideRevealMediaTime) < 0.45) {
            return;
        }
        [self toggleSoftKeyboard];
    }
}

- (void)onKeyboardToggleNotification:(NSNotification *)n {
    (void)n;
    [self toggleSoftKeyboard];
}

- (void)onKeyboardSetVisibleNotification:(NSNotification *)n {
    NSDictionary *info = n.userInfo;
    BOOL visible = [info[@"visible"] boolValue];
    BOOL isAuto = [info[@"auto"] boolValue];
    if (visible) {
        [self showSoftKeyboardAuto:isAuto];
    } else {
        [self hideSoftKeyboardFromAuto:isAuto];
    }
}

- (void)onKeyboardTextInjectNotification:(NSNotification *)n {
    NSString *text = [n.userInfo[@"text"] description];
    if (text.length) {
        [self injectTextIntoMadeira:text];
    }
}

- (void)onKeyboardKeyVKNotification:(NSNotification *)n {
    NSNumber *vkNum = n.userInfo[@"vk"];
    if (!vkNum) return;
    int32_t vk = [vkNum intValue];
    BOOL down = [n.userInfo[@"down"] boolValue];
    [self injectKeyVKIntoMadeira:vk down:down];
}

- (void)onKeyboardForceSystemNotification:(NSNotification *)n {
    (void)n;
    self.forceSystemKbdOnce = YES;
    [self showSoftKeyboardAuto:NO];
}

- (void)onKeyboardCJKPromptNotification:(NSNotification *)n {
    (void)n;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.keyboardField && [self.keyboardField isFirstResponder]) {
            [self.keyboardField resignFirstResponder];
        }
        UIViewController *presenter = self;
        while (presenter.presentedViewController && !presenter.presentedViewController.isBeingDismissed) {
            presenter = presenter.presentedViewController;
        }
        if ([presenter isKindOfClass:UIAlertController.class]) return;
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"中文 / Unicode 输入", @"CJK / Unicode Input")
                                                                    message:MCLoc(@"使用系统拼音、手写或语音输入后点发送，将直接注入当前游戏焦点窗口。",
                                                                                  @"Compose text with the system IME and tap Send to inject Unicode characters directly into the active window.")
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.placeholder = MCLoc(@"例如：雨宫莲", @"e.g. 雨宫莲");
            tf.clearButtonMode = UITextFieldViewModeWhileEditing;
            tf.returnKeyType = UIReturnKeySend;
            tf.autocorrectionType = UITextAutocorrectionTypeDefault;
            tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        }];
        __weak typeof(self) weakSelf = self;
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel")
                                               style:UIAlertActionStyleCancel
                                             handler:nil]];
        [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"发送", @"Send")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *act) {
            NSString *val = ac.textFields.firstObject.text ?: @"";
            if (val.length > 0) {
                [weakSelf injectUnicodeTextIntoMadeira:val];
            }
        }]];
        [presenter presentViewController:ac animated:YES completion:nil];
    });
}

- (void)onSystemKeyboardWillShow:(NSNotification *)n {
    (void)n;
    self.keyboardVisible = YES;
    machbox_kbd_fallback_on_system_shown(&_kbdFallbackState);
    machbox_diag_log(MB_DIAG_INFO, "KBD", "UIKeyboardWillShow received");
    [NSNotificationCenter.defaultCenter postNotificationName:MCBuiltinKeyboardSetVisibleNotification
                                                      object:nil
                                                    userInfo:@{@"visible": @(NO), @"reason": @"sys_shown"}];
}

- (void)onSystemKeyboardWillChangeFrame:(NSNotification *)n {
    NSDictionary *info = n.userInfo;
    NSValue *endVal = info[UIKeyboardFrameEndUserInfoKey];
    if (!endVal || !self.view.window || !self.metalView) return;
    CGRect endScreen = endVal.CGRectValue;
    CGRect endInView = [self.view convertRect:endScreen fromView:nil];
    CGFloat viewH = self.view.bounds.size.height;
    CGFloat kbTop = endInView.origin.y;
    BOOL visible = (kbTop < viewH - 24.0) && (endInView.size.height > 80.0);
    CGFloat shift = 0.0;
    if (visible) {
        CGPoint tapWin = [MCTouchMouseController shared].lastTouchWindowPoint;
        CGPoint tapInView = [self.view convertPoint:tapWin fromView:self.view.window];
        if (tapInView.y >= kbTop - 44.0) {
            shift = MIN(endInView.size.height * 0.85, MAX(0.0, tapInView.y - (kbTop - 52.0)));
        } else if (self.keyboardOpenedAutomatically) {
            shift = MIN(endInView.size.height * 0.40, 100.0);
        }
    }
    NSTimeInterval dur = [info[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    if (dur <= 0.0) dur = 0.22;
    [UIView animateWithDuration:dur
                          delay:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.metalView.transform = (shift > 1.0)
            ? CGAffineTransformMakeTranslation(0.0, -shift)
            : CGAffineTransformIdentity;
    } completion:nil];
}

- (void)onSystemKeyboardWillHide:(NSNotification *)n {
    NSDictionary *info = n.userInfo;
    self.keyboardVisible = NO;
    self.keyboardOpenedAutomatically = NO;
    machbox_diag_log(MB_DIAG_INFO, "KBD", "UIKeyboardWillHide received");
    NSTimeInterval dur = [info[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    if (dur <= 0.0) dur = 0.20;
    [UIView animateWithDuration:dur
                          delay:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.metalView.transform = CGAffineTransformIdentity;
    } completion:^(__unused BOOL finished) {
        if (!self.keyboardVisible && !CGAffineTransformIsIdentity(self.metalView.transform)) {
            self.metalView.transform = CGAffineTransformIdentity;
        }
    }];
}

- (void)layoutMetalViewForCurrentSurface {
    CGSize pts = self.view.bounds.size;
    if (pts.width <= 0 || pts.height <= 0 || !self.metalView) return;
    if (!self.keyboardVisible && !CGAffineTransformIsIdentity(self.metalView.transform)) {
        self.metalView.transform = CGAffineTransformIdentity;
    }

    CAMetalLayer *ml = self.metalView.metalLayer;
    ml.contentsGravity = kCAGravityResize;

    if (!self.surfaceSeeded) {
        self.surfaceSeeded = YES;
        CGFloat longEdge = MAX(pts.width, pts.height);
        CGFloat shortEdge = MIN(pts.width, pts.height);
        CGFloat landAspect = longEdge / MAX(1.0, shortEdge);
        int32_t initW = (landAspect < 1.55) ? 1152 : 1280;
        int32_t initH = (landAspect < 1.55) ? 864 : 720;
        self.guestSize = CGSizeMake(initW, initH);

        char wbuf[16], hbuf[16];
        snprintf(wbuf, sizeof(wbuf), "%d", initW);
        snprintf(hbuf, sizeof(hbuf), "%d", initH);
        setenv("MADEIRA_SCREEN_W", wbuf, 1);
        setenv("MADEIRA_SCREEN_H", hbuf, 1);

        CGFloat scale = self.view.window.screen.scale ?: UIScreen.mainScreen.scale;
        ml.contentsScale = scale;
        ml.drawableSize = CGSizeMake(initW, initH);
        if (gMadeiraHandle) {
            typedef void (*set_layer_fn_t)(void *);
            typedef void (*set_size_fn_t)(int32_t, int32_t);
            set_layer_fn_t setLayer = (set_layer_fn_t)dlsym(gMadeiraHandle, "machbox_madeira_set_metal_layer");
            set_size_fn_t setSize = (set_size_fn_t)dlsym(gMadeiraHandle, "machbox_madeira_set_screen_size");
            if (setLayer) setLayer((__bridge void *)ml);
            if (setSize) setSize(initW, initH);
        }
    }

    int32_t gw = (int32_t)llround(self.guestSize.width);
    int32_t gh = (int32_t)llround(self.guestSize.height);
    if (gMadeiraHandle) {
        typedef void (*get_guest_fn_t)(int32_t *, int32_t *);
        get_guest_fn_t getGuest = (get_guest_fn_t)dlsym(gMadeiraHandle, "machbox_madeira_get_guest_size");
        if (getGuest) {
            int32_t rw = 0, rh = 0;
            getGuest(&rw, &rh);
            if (rw > 0 && rh > 0) {
                gw = rw;
                gh = rh;
            }
        }
    }
    if (gw <= 0 || gh <= 0) {
        gw = 1280;
        gh = 720;
    }
    self.guestSize = CGSizeMake(gw, gh);

    CGFloat shapeW = (CGFloat)gw;
    CGFloat shapeH = (CGFloat)gh;
    if (gMadeiraHandle) {
        typedef uint64_t (*frame_count_fn_t)(void);
        frame_count_fn_t fcFn = (frame_count_fn_t)dlsym(gMadeiraHandle, "machbox_madeira_frame_count");
        if (fcFn && fcFn() > 0 && ml.drawableSize.width > 64.0 && ml.drawableSize.height > 64.0) {
            shapeW = ml.drawableSize.width;
            shapeH = ml.drawableSize.height;
        }
    }

    MachBoxViewportRect fitRect;
    machbox_touch_compute_aspect_fit_rect((float)pts.width, (float)pts.height,
                                          (float)shapeW, (float)shapeH, &fitRect);
    CGFloat vpW = MAX(1.0, floor(fitRect.w + 0.5));
    CGFloat vpH = MAX(1.0, floor(fitRect.h + 0.5));
    CGFloat vpX = floor((pts.width - vpW) * 0.5);
    CGFloat vpY = floor((pts.height - vpH) * 0.5);
    CGRect targetFrame = CGRectMake(vpX, vpY, vpW, vpH);
    CGRect targetBounds = CGRectMake(0.0, 0.0, vpW, vpH);
    CGPoint targetCenter = CGPointMake(vpX + vpW * 0.5, vpY + vpH * 0.5);
    if (!CGRectEqualToRect(self.metalView.bounds, targetBounds) ||
        !CGPointEqualToPoint(self.metalView.center, targetCenter)) {
        self.metalView.bounds = targetBounds;
        self.metalView.center = targetCenter;
    }
    if (gMadeiraHandle) {
        typedef void (*set_surface_frame_fn_t)(double, double, double, double, double, double, double, double);
        set_surface_frame_fn_t sfFn = (set_surface_frame_fn_t)dlsym(gMadeiraHandle, "machbox_madeira_set_surface_frame");
        if (sfFn) {
            CGRect winRect = self.view.window
                ? [self.view convertRect:self.view.bounds toView:self.view.window]
                : self.view.bounds;
            sfFn((double)winRect.origin.x, (double)winRect.origin.y,
                 (double)winRect.size.width, (double)winRect.size.height,
                 (double)vpX, (double)vpY, (double)vpW, (double)vpH);
        }
        /* Tell the presentation hook the aspect-fitted native pixel target. The
           game keeps rendering at its own (e.g. 1280x720) swapchain while MetalFX
           spatial upscales to these pixels on the final drawable. */
        typedef void (*set_present_target_fn_t)(int32_t, int32_t);
        set_present_target_fn_t ptFn = (set_present_target_fn_t)dlsym(gMadeiraHandle, "machbox_madeira_set_present_target");
        UIScreen *scr = self.view.window.windowScene.screen ?: UIScreen.mainScreen;
        CGFloat nativeScale = (scr.nativeScale > 0.1) ? scr.nativeScale : MAX(1.0, self.traitCollection.displayScale);
        if (ptFn && targetFrame.size.width > 8.0 && targetFrame.size.height > 8.0) {
            ptFn((int32_t)llround(targetFrame.size.width * nativeScale),
                 (int32_t)llround(targetFrame.size.height * nativeScale));
        }
        typedef void (*set_hdr_headroom_fn_t)(float, float);
        set_hdr_headroom_fn_t hdrFn = (set_hdr_headroom_fn_t)dlsym(gMadeiraHandle, "machbox_madeira_set_hdr_headroom");
        if (hdrFn && scr) {
            hdrFn((float)scr.currentEDRHeadroom, (float)scr.potentialEDRHeadroom);
        }
    }
    if (!CGRectEqualToRect(self.lastLoggedContainerBounds, self.view.bounds) ||
        !CGRectEqualToRect(self.lastLoggedMetalFrame, targetFrame) ||
        !CGSizeEqualToSize(self.lastLoggedGuestSize, self.guestSize)) {
        self.lastLoggedContainerBounds = self.view.bounds;
        self.lastLoggedMetalFrame = targetFrame;
        self.lastLoggedGuestSize = self.guestSize;
        machbox_diag_log(MB_DIAG_INFO,
                         "VIEW",
                         "layout bounds=(%.0f,%.0f) metal=(%.0f,%.0f,%.0f,%.0f) drawable=(%.0f,%.0f) guest=(%d,%d)",
                         pts.width, pts.height,
                         vpX, vpY, vpW, vpH,
                         ml.drawableSize.width, ml.drawableSize.height,
                         gw, gh);
    }
}

- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    __weak typeof(self) weakSelf = self;
    [coordinator animateAlongsideTransition:^(__unused id<UIViewControllerTransitionCoordinatorContext> ctx) {
        [weakSelf layoutMetalViewForCurrentSurface];
    } completion:^(__unused id<UIViewControllerTransitionCoordinatorContext> ctx) {
        [weakSelf layoutMetalViewForCurrentSurface];
    }];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutMetalViewForCurrentSurface];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    gActiveMadeiraHostVC = self;
    self.controllerUserInteractionEnabled = NO;
    [self layoutMetalViewForCurrentSurface];
    if (self.launchStarted) return;
    self.launchStarted = YES;

    [[MCGamepadBus shared] startForMadeiraHandle:gMadeiraHandle];

    NSString *x86Work = @(gBootTicket.working_dir);
    if (x86Work.length && ![x86Work hasPrefix:@"/"]) {
        x86Work = [NSHomeDirectory() stringByAppendingPathComponent:x86Work];
    }
    [[MCTouchMouseController shared] configureForGameId:@(gBootTicket.game_id)
                                             workingDir:x86Work
                                            defaultMode:(MachBoxTouchMouseMode)gBootTicket.touch_mouse_mode
                                          madeiraHandle:gMadeiraHandle];

    UIWindowScene *ws = self.view.window.windowScene;
    if (ws) {
        [[MCThermalGuard shared] startForEngine:MB_ENGINE_X86_MADEIRA gameId:@(gBootTicket.game_id)];
        [[MCUnifiedHUDController shared] attachToWindowScene:ws
                                                  engineKind:MB_ENGINE_X86_MADEIRA
                                                      gameId:@(gBootTicket.game_id)
                                                   gameTitle:@(gBootTicket.game_title)
                                                  workingDir:x86Work
                                                     modeStr:@(gBootTicket.mode_str)];
        [MCUserModeAuditor runJourneyEIfRequestedOnScene:ws];
    }

    if (gMadeiraHandle) {
        typedef void (*set_ti_cb_t)(MachBoxMadeiraTextInputCallback, void *);
        set_ti_cb_t setCb = (set_ti_cb_t)dlsym(gMadeiraHandle, "machbox_madeira_set_text_input_callback");
        if (setCb) {
            setCb(MCMadeiraTextInputStateCallback, (__bridge void *)self);
        }
    }

    MCPreflightMemoryStatus memSt = self.memStatus;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char launchErr[512] = "";
        int32_t rc = MCExecuteMadeiraLaunchWithCurrentTicket(&memSt, launchErr, sizeof(launchErr));
        NSString *errMsg = @(launchErr[0] ? launchErr : "Madeira launch did not complete.");
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            if (rc == MACHBOX_MADEIRA_OK) {
                [s startExitMonitor];
                const char *stTextEnv = getenv("MACHBOX_UNICODE_SELFTEST_TEXT");
                if (stTextEnv && stTextEnv[0] != '\0') {
                    NSString *stText = [NSString stringWithUTF8String:stTextEnv];
                    if (stText.length > 0) {
                        double delaySec = 16.0;
                        const char *stDelayEnv = getenv("MACHBOX_UNICODE_SELFTEST_DELAY");
                        if (stDelayEnv && stDelayEnv[0] != '\0') {
                            double parsed = atof(stDelayEnv);
                            if (parsed >= 2.0 && parsed <= 90.0) delaySec = parsed;
                        }
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            __strong typeof(weakSelf) s2 = weakSelf;
                            if (!s2) return;
                            [s2 injectUnicodeTextIntoMadeira:stText];
                            const char *modeEnv = getenv("MADEIRA_UNICODE_INJECT_MODE");
                            fprintf(stderr, "[unicode-selftest] injected len=%lu mode=%s text=%s\n",
                                    (unsigned long)stText.length,
                                    (modeEnv && modeEnv[0]) ? modeEnv : "wm_char",
                                    stText.UTF8String ?: "");
                            fflush(stderr);
                        });
                    }
                }
            } else {
                [[MCUnifiedHUDController shared] detachHUD];
                s.statusPill.hidden = YES;
                NSString *msg = errMsg;
                UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"Madeira x86 引擎状态", @"Madeira x86 Runtime Notice")
                                                                            message:msg
                                                                     preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"返回游戏库", @"Back to Library")
                                                       style:UIAlertActionStyleDefault
                                                     handler:^(__unused UIAlertAction *act) {
                    [s returnToLibrary];
                }]];
                [s presentViewController:ac animated:YES completion:nil];
            }
        });
    });
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [[MCTouchMouseController shared] handleTouchesBegan:touches
                                              withEvent:event
                                                 inView:self.metalView
                                              guestSize:self.guestSize
                                          madeiraHandle:gMadeiraHandle];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [[MCTouchMouseController shared] handleTouchesMoved:touches
                                              withEvent:event
                                                 inView:self.metalView
                                              guestSize:self.guestSize
                                          madeiraHandle:gMadeiraHandle];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [[MCTouchMouseController shared] handleTouchesEnded:touches
                                              withEvent:event
                                                 inView:self.metalView
                                              guestSize:self.guestSize
                                          madeiraHandle:gMadeiraHandle];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [[MCTouchMouseController shared] handleTouchesCancelled:touches
                                                  withEvent:event
                                                     inView:self.metalView
                                                  guestSize:self.guestSize
                                              madeiraHandle:gMadeiraHandle];
}

@end

MCHostRuntimeDiagSnapshot MCCollectHostRuntimeDiagSnapshot(void) {
    MCHostRuntimeDiagSnapshot snap;
    memset(&snap, 0, sizeof(snap));
    snap.bootMode = (int)gBootMode;
    snap.madeiraHandleLoaded = (gMadeiraHandle != NULL);
    MCMadeiraHostViewController *vc = gActiveMadeiraHostVC;
    if (vc) {
        snap.hostActive = YES;
        snap.windowAttached = (vc.view.window != nil);
        snap.windowIsKey = (vc.view.window != nil && vc.view.window.isKeyWindow);
        snap.keyboardFieldAttached = (vc.keyboardField != nil && vc.keyboardField.superview != nil);
        snap.keyboardFieldUserInteractionEnabled = (vc.keyboardField != nil && vc.keyboardField.userInteractionEnabled);
        snap.keyboardFieldHidden = (vc.keyboardField == nil || vc.keyboardField.hidden);
        snap.keyboardFieldAlpha = vc.keyboardField ? (double)vc.keyboardField.alpha : 0.0;
        snap.keyboardVisible = vc.keyboardVisible;
        snap.containerBounds = vc.view.bounds;
        snap.metalViewFrame = vc.metalView ? CGRectMake(vc.metalView.center.x - vc.metalView.bounds.size.width * 0.5,
                                                         vc.metalView.center.y - vc.metalView.bounds.size.height * 0.5,
                                                         vc.metalView.bounds.size.width,
                                                         vc.metalView.bounds.size.height)
                                           : CGRectZero;
        snap.guestSize = vc.guestSize;
    }
    return snap;
}

static void MCMadeiraTextInputStateCallback(bool active, const char *reason, void *ctx) {
    machbox_diag_log(MB_DIAG_INFO, "KBD", "Madeira text input probe active=%d reason=%s",
                     (int)active, reason ? reason : "none");
    MCMadeiraHostViewController *vc = (__bridge MCMadeiraHostViewController *)ctx;
    if (![vc isKindOfClass:MCMadeiraHostViewController.class]) return;
    if (active) {
        [vc showSoftKeyboardAuto:YES];
    } else {
        [vc hideSoftKeyboardFromAuto:YES];
    }
}

static void MCFinishMadeiraLaunchAfterJitReady(UIViewController *presenter) {
    MCPreflightMemoryStatus memSt = MCPreflightCheckMemoryForMode(@"x86_madeira", gBootTicket.bypass_mem_guard);
    void (^runLaunch)(void) = ^{
        if (MCMadeiraIsFullRuntimeLoaded()) {
            MCMadeiraHostViewController *host = [MCMadeiraHostViewController new];
            host.memStatus = memSt;
            host.modalPresentationStyle = UIModalPresentationFullScreen;
            [presenter presentViewController:host animated:YES completion:nil];
            return;
        }
        char launchErr[512] = "";
        int32_t rc = MCExecuteMadeiraLaunchWithCurrentTicket(&memSt, launchErr, sizeof(launchErr));
        if (rc != MACHBOX_MADEIRA_OK) {
            UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"Madeira x86 引擎状态", @"Madeira x86 Runtime Notice")
                                                                        message:@(launchErr[0] ? launchErr : "Madeira launch did not complete.")
                                                                 preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"确定", @"OK") style:UIAlertActionStyleDefault handler:nil]];
            [presenter presentViewController:ac animated:YES completion:nil];
        }
    };
    if (memSt.shouldWarn) {
        MCPresentMemoryGuardAlertOnVC(presenter, memSt, @(gBootTicket.game_title), runLaunch, nil);
        return;
    }
    runLaunch();
}

@implementation MCSceneDelegate
#if TARGET_OS_SIMULATOR
static int32_t MCSimStage2cTelemetry(struct bb_machbox_telemetry *out) {
    if (!out || out->struct_size < sizeof(struct bb_machbox_telemetry)) {
        return BB_MACHBOX_ERR_INVALID_ARG;
    }
    out->fps = 30.0f;
    out->frame_ms_avg = 33.3f;
    out->frame_ms_p50 = 33.3f;
    out->frame_ms_p95 = 35.1f;
    out->metal_allocated_mb = 3099u;
    out->render_width = 960u;
    out->render_height = 540u;
    out->output_width = 1920u;
    out->output_height = 1080u;
    out->thermal_state = 0;
    out->die_temp_c = 38.5f;
    out->cpu_jit_active = 0;
    out->jit_blocks = 0u;
    out->jit_pool_used_kb = 0u;
    out->translator_calls_per_sec = 0u;
    out->hdr_mode_active = 3u;
    out->audio_channels_active = 2u;
    out->jit_link_patches = 0u;
    out->jit_link_skips = 0u;
    out->jit_invalidations = 0u;
    return BB_MACHBOX_OK;
}

static uint64_t gSimDiagRecWs = 0;
static volatile int gSimDiagStaticLatched = 0;
static void MCSimDiagLatchStatic(void) {
    __atomic_store_n(&gSimDiagStaticLatched, 1, __ATOMIC_RELEASE);
    fprintf(stderr, "[BB_SIM_DIAG] bbcpu_latch_static_mode() invoked (STATIC latched=1)\n");
    fflush(stderr);
}
#endif

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)session;
#if TARGET_OS_SIMULATOR
    const char *simDiag = getenv("BB_SIM_STAGE2C_DIAG");
    if (simDiag && simDiag[0] == '1') {
        UIWindowScene *ws = (UIWindowScene *)scene;
        MCWindow *w = [[MCWindow alloc] initWithWindowScene:ws];
        UIViewController *bg = [UIViewController new];
        bg.view.backgroundColor = [UIColor colorWithRed:0.04 green:0.05 blue:0.07 alpha:1.0];
        w.rootViewController = bg;
        [w makeKeyAndVisible];
        self.window = w;
        gMainIpadWindow = w;
        UIApplication.sharedApplication.idleTimerDisabled = YES;

        static BBMachBoxProfile sSimProf;
        BBMachBoxLoadProfile(NSTemporaryDirectory(), NO, &sSimProf);
        sSimProf.render_width = 960;
        sSimProf.render_height = 540;
        sSimProf.output_width = 1920;
        sSimProf.output_height = 1080;
        sSimProf.hdr_mode = BB_MACHBOX_HDR_BT2446A;
        sSimProf.cpu_mode = BBProfileCpuModeAutoJIT;

        MCBloodborneHUDContext *simHud = [MCBloodborneHUDContext new];
        simHud.dataDir = NSTemporaryDirectory();
        simHud.highMemoryAvailable = NO;
        simHud.profile = sSimProf;
        simHud.audioRouteMaxChannels = 2u;
        simHud.telemetryFn = MCSimStage2cTelemetry;
        simHud.restartHandler = ^{};
        simHud.exitHandler = ^{};
        [[MCUnifiedHUDController shared] configureBloodborneContext:simHud];
        [[MCUnifiedHUDController shared] attachToWindowScene:ws
                                                  engineKind:MB_ENGINE_BB
                                                      gameId:@"CUSA03173"
                                                   gameTitle:@"Bloodborne"
                                                  workingDir:NSTemporaryDirectory()
                                                     modeStr:@"bb_sim_diag"];

        [[BBHapticsManager shared] setEnabled:YES];
        [[BBHapticsManager shared] applyMotorLarge:200 small:128];
        [[BBHapticsManager shared] playTestPulse];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            fprintf(stderr,
                    "[BB_SIM_DIAG] env BB_POOL_SPLIT=%s BB_POOL_PIECE_MB=%s BB_POOL_BUDGET_MB=%s recWS=%lluMiB\n",
                    getenv("BB_POOL_SPLIT") ?: "(null)",
                    getenv("BB_POOL_PIECE_MB") ?: "(null)",
                    getenv("BB_POOL_BUDGET_MB") ?: "(null)",
                    (unsigned long long)(gSimDiagRecWs >> 20));
            fprintf(stderr, "[BB_SIM_DIAG] haptics supportsHaptics=0 tapticEngine=%s\n",
                    [[BBHapticsManager shared] hasActiveTapticEngine] ? "active" : "nil");
            fflush(stderr);
        });

        const char *simTimeoutEnv = getenv("BB_JIT_HANDSHAKE_TIMEOUT_MS");
        int simTimeoutMs = (simTimeoutEnv && atoi(simTimeoutEnv) > 0) ? atoi(simTimeoutEnv) : 1800;
        if (simTimeoutMs > 5000) simTimeoutMs = 5000;
        struct timespec tsStart;
        clock_gettime(CLOCK_MONOTONIC, &tsStart);
        [[MCBuiltinJITManager shared] enableJITForCurrentProcessWithTimeoutMs:simTimeoutMs
                                                           latchStaticBlock:^{
            MCSimDiagLatchStatic();
        }
                                                                 completion:^(BOOL ok, NSString *reason) {
            struct timespec tsEnd;
            clock_gettime(CLOCK_MONOTONIC, &tsEnd);
            double elapsedMs = ((double)(tsEnd.tv_sec - tsStart.tv_sec) * 1000.0) +
                               ((double)(tsEnd.tv_nsec - tsStart.tv_nsec) / 1e6);
            fprintf(stderr,
                    "[BB_SIM_DIAG] jit_handshake_done ok=%d reason=%s elapsed_ms=%.1f static_latched=%d\n",
                    ok ? 1 : 0, reason ? reason.UTF8String : "(null)", elapsedMs,
                    __atomic_load_n(&gSimDiagStaticLatched, __ATOMIC_ACQUIRE));
            fflush(stderr);
        }];
        return;
    }
#endif
    if (gBootMode == BOOT_MODE_BB) {
        (void)scene; (void)options;
        UIApplication.sharedApplication.idleTimerDisabled = YES;
        return;
    }
    UIWindowScene *ws = (UIWindowScene *)scene;
    MCWindow *w = [[MCWindow alloc] initWithWindowScene:ws];
    UIApplication.sharedApplication.idleTimerDisabled = YES;

    // Strict isolation: ONLY activate MachBox Shim when running in BOOT_MODE_ARM with libMachBoxShim loaded.
    if (gBootMode == BOOT_MODE_ARM && MCIsL1L2ModeString(@(gBootTicket.mode_str))) {
        NSString *l1Mode = @(gBootTicket.mode_str);
        NSString *gameDir = @(gBootTicket.working_dir);
        if (gameDir.length && ![gameDir hasPrefix:@"/"]) {
            gameDir = [NSHomeDirectory() stringByAppendingPathComponent:gameDir];
        }
        NSData *manData = [NSData dataWithContentsOfFile:[gameDir stringByAppendingPathComponent:@"game_manifest.json"]];
        NSDictionary *manifest = manData ? [NSJSONSerialization JSONObjectWithData:manData options:0 error:nil] : @{};
        NSString *runnerPath = @(gBootTicket.runner_dylib);
        if (!runnerPath.length) runnerPath = MCResolveRunnerDylibForL1L2Kind(l1Mode) ?: @"";
        NSString *payloadPath = @(gBootTicket.entry_path);
        if (payloadPath.length && ![payloadPath hasPrefix:@"/"]) {
            payloadPath = [NSHomeDirectory() stringByAppendingPathComponent:payloadPath];
        }
        self.window = w;
        gMainIpadWindow = w;
        gBootGameActive = true;
        char l1Err[256] = "";
        MCLaunchL1L2RunnerDylib(gameDir, manifest, l1Mode, runnerPath, payloadPath, w, l1Err, sizeof(l1Err));
        if (l1Err[0]) {
            fprintf(stderr, "[BOOT_L1L2] cold-boot ERROR: %s\n", l1Err);
            fflush(stderr);
        }
        [[MCThermalGuard shared] startForEngine:MB_ENGINE_ARM gameId:@(gBootTicket.game_id)];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [[MCUnifiedHUDController shared] attachToWindowScene:ws
                                                      engineKind:MB_ENGINE_ARM
                                                          gameId:@(gBootTicket.game_id)
                                                       gameTitle:@(gBootTicket.game_title)
                                                      workingDir:@(gBootTicket.working_dir)
                                                         modeStr:l1Mode];
        });
        return;
    }
    if (gBootMode == BOOT_MODE_ARM && MCShimIsLoaded()) {
        ShimNS2BootIfEnabled();
        if (gMCColdBootActive) {
            self.window = w;
            gMainIpadWindow = w;
            ShimAttachGameHostWindow(w, gMCColdBootDylibPath ? gMCColdBootDylibPath.fileSystemRepresentation : "");
            ShimTriggerColdBootLaunchSequence();
            [[MCThermalGuard shared] startForEngine:MB_ENGINE_ARM gameId:@(gBootTicket.game_id)];
            [[MCUnifiedHUDController shared] attachToWindowScene:ws
                                                      engineKind:MB_ENGINE_ARM
                                                          gameId:@(gBootTicket.game_id)
                                                       gameTitle:@(gBootTicket.game_title)
                                                      workingDir:@(gBootTicket.working_dir)
                                                         modeStr:@(gBootTicket.mode_str)];
            return;
        }
    }

    if (gBootMode == BOOT_MODE_X86 && gMadeiraShouldPresentHost) {
        gMadeiraShouldPresentHost = NO;
        MCMadeiraHostViewController *host = [MCMadeiraHostViewController new];
        host.memStatus = MCPreflightCheckMemoryForMode(@"x86_madeira", gBootTicket.bypass_mem_guard);
        w.rootViewController = host;
        [w makeKeyAndVisible];
        self.window = w;
        gMainIpadWindow = w;
        return;
    }

    MCLibraryViewController *vc = [MCLibraryViewController new];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.navigationBarHidden = YES;
    w.rootViewController = nav;
    [w makeKeyAndVisible];
    self.window = w;
    gMainIpadWindow = w;
#if defined(MACHBOX_QA_BUILD) && MACHBOX_QA_BUILD
    extern void MCQAStartIfRequested(UIWindow *mainWindow);
    MCQAStartIfRequested(w);
#endif

    if (gBootMode == BOOT_MODE_ARM && MCShimIsLoaded()) {
        ShimRegisterExternalAccessoryOnVC(nav);
        ShimRefreshScreenSnapshotNow();
    }

    if (gBootMode == BOOT_MODE_X86 && gMadeiraEarlyBootErr[0] != '\0') {
        NSString *errText = @(gMadeiraEarlyBootErr);
        int32_t rc = gMadeiraLaunchRc;
        gMadeiraEarlyBootErr[0] = '\0';
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (rc == MACHBOX_MADEIRA_ERR_JIT_MISSING) {
                const char *autoJit = getenv("MACHBOX_AUTO_STIKJIT");
                if (autoJit && autoJit[0] == '1') {
                    NSLog(@"[MCAutoJIT] Triggering built-in StikJIT automatically for %s", gBootTicket.game_id);
                    __weak typeof(nav) weakNav = nav;
                    [[MCBuiltinJITManager shared] enableJITForCurrentProcessWithStatus:^(NSString *status) {
                        NSLog(@"[MCAutoJIT] status: %@", status);
                    } completion:^(BOOL ok, NSString *message) {
                        NSLog(@"[MCAutoJIT] done ok=%d msg=%@", ok, message);
                        if (ok && machbox_is_jit_enabled()) {
                            UIViewController *presenter = weakNav;
                            if (presenter) {
                                MCFinishMadeiraLaunchAfterJitReady(presenter);
                            }
                        }
                    }];
                    return;
                }
                MCJitWizardViewController *wiz = [MCJitWizardViewController new];
                wiz.gameTitle = @(gBootTicket.game_title);
                wiz.modalPresentationStyle = UIModalPresentationOverFullScreen;
                __weak typeof(nav) weakNav = nav;
                wiz.onJitReady = ^{
                    UIViewController *presenter = weakNav;
                    if (presenter) {
                        MCFinishMadeiraLaunchAfterJitReady(presenter);
                    }
                };
                [nav presentViewController:wiz animated:YES completion:nil];
            } else {
                UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"Madeira x86 引擎状态", @"Madeira x86 Runtime Notice")
                                                                            message:errText
                                                                     preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"确定", @"OK") style:UIAlertActionStyleDefault handler:nil]];
                [nav presentViewController:ac animated:YES completion:nil];
            }
        });
    }

    if (gBBEarlyBootErr[0] != '\0') {
        NSString *bbErr = @(gBBEarlyBootErr);
        gBBEarlyBootErr[0] = '\0';
        NSLog(@"[BOOT_MODE_BB] fallback alert: %@", bbErr);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIAlertController *ac = [UIAlertController alertControllerWithTitle:MCLoc(@"Bloodborne 启动状态", @"Bloodborne Runner Notice")
                                                                        message:bbErr
                                                                 preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:MCLoc(@"确定", @"OK") style:UIAlertActionStyleDefault handler:nil]];
            [nav presentViewController:ac animated:YES completion:nil];
        });
    }

    (void)options;
}
- (void)launchResolvedBBGameOnScene:(nullable UIWindowScene *)ws {
    if (gBBLaunchConfig.cpu_jit_mode != 0) {
        setenv("BB_JIT_FALLBACK_REASON", "active", 1);
    }
    gBBAudioRouteMaxCh = MCConfigureBBAudioSession(gBBActiveProfile.audio_mode);
    gBBLaunchConfig.audio_mode = gBBActiveProfile.audio_mode;
    gBBLaunchConfig.audio_route_max_ch = gBBAudioRouteMaxCh;
    float curEDR = 1.0f, potEDR = 1.0f;
    BBMachBoxQueryScreenEDR(ws, &curEDR, &potEDR);
    gBBLaunchConfig.hdr_mode = gBBActiveProfile.hdr_mode;
    gBBLaunchConfig.edr_current = curEDR;
    gBBLaunchConfig.edr_potential = potEDR;
    gBBLaunchConfig.swap_ox = (uint32_t)(gBBActiveProfile.swap_ox ? 1u : 0u);
    gBBLaunchConfig.vibration_cb = BBMachBoxVibrationCallback;
    gBBLaunchConfig.vibration_userdata = NULL;
    [[BBHapticsManager shared] setHapticsMode:(BBHapticsMode)(gBBActiveProfile.haptics_mode <= 3u ? gBBActiveProfile.haptics_mode : 0u)];
    if (gBBSetVibrationCbFn) {
        gBBSetVibrationCbFn(BBMachBoxVibrationCallback, NULL);
    }
    if (gBBSetTextPromptCbFn) {
        gBBSetTextPromptCbFn(MCBBTextPromptBridgeCallback, NULL);
    }
    if (gBBSetExternalPadFn) {
        [[MCGamepadBus shared] startForBloodborneWithStateHandler:^(const MachBoxGamepadState *state, BOOL suppressSdlPad) {
            MCBBForwardGamepadToEngine(state, suppressSdlPad);
        }];
    }
    if (!gBBAudioRouteObserver) {
        gBBAudioRouteObserver = [NSNotificationCenter.defaultCenter
            addObserverForName:AVAudioSessionRouteChangeNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
            if (gBootMode != BOOT_MODE_BB || !gBootGameActive) return;
            gBBAudioRouteMaxCh = MCConfigureBBAudioSession(gBBActiveProfile.audio_mode);
            if (gBBSetAudioModeFn) {
                gBBSetAudioModeFn(gBBActiveProfile.audio_mode, gBBAudioRouteMaxCh);
            }
            [[MCUnifiedHUDController shared] updateBloodborneAudioRouteMaxChannels:gBBAudioRouteMaxCh];
        }];
    }
    int rc = gBBStartGameFn(&gBBLaunchConfig);
    fprintf(stderr, "[BB_BOOT_PROF] start_game_returned=%.1fms rc=%d\n", MCBBBootElapsedMs(), rc);
    fprintf(stderr, "[BOOT_MODE_BB] bb_machbox_start_game returned %d (cpu_jit_mode=%u hdr=%u edr=%.2f/%.2f audio=%u maxCh=%u swap_ox=%u)\n",
            rc, (unsigned)gBBLaunchConfig.cpu_jit_mode, (unsigned)gBBLaunchConfig.hdr_mode,
            curEDR, potEDR, (unsigned)gBBLaunchConfig.audio_mode, (unsigned)gBBAudioRouteMaxCh,
            (unsigned)gBBLaunchConfig.swap_ox);
    fflush(stderr);
    if (rc != BB_MACHBOX_OK) {
        const char *home = getenv("HOME");
        MCRecordBlackboxWithTicket(home ? home : ".",
                                   MB_STAGE_04_ENGINE_DLOPEN_OK,
                                   &gBootTicket, 0, 0, false,
                                   "bb_machbox_start_game failed");
        return;
    }
    const char *bbBtnSeqEnv = getenv("MC_BB_BTN_SEQ");
    if (bbBtnSeqEnv && bbBtnSeqEnv[0]) {
        NSString *seqStr = @(bbBtnSeqEnv);
        for (NSString *part in [seqStr componentsSeparatedByString:@","]) {
            NSArray<NSString *> *toks = [part componentsSeparatedByString:@":"];
            if (toks.count < 2) continue;
            double delaySec = toks[0].doubleValue;
            unsigned int maskVal = 0;
            [[NSScanner scannerWithString:toks[1]] scanHexInt:&maskVal];
            double holdMs = (toks.count >= 3) ? toks[2].doubleValue : 250.0;
            if (delaySec < 0 || maskVal == 0) continue;
            uint16_t mask = (uint16_t)maskVal;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                MachBoxGamepadState st = {0};
                st.buttons = mask;
                st.connected = 1;
                fprintf(stderr, "[MC_BB_BTN_SEQ] press t=%.1fs mask=0x%04x hold=%.0fms\n", delaySec, (unsigned)mask, holdMs);
                fflush(stderr);
                [[MCGamepadBus shared] setVirtualPadState:st connected:YES];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(holdMs * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    MachBoxGamepadState rel = {0};
                    [[MCGamepadBus shared] setVirtualPadState:rel connected:NO];
                    fprintf(stderr, "[MC_BB_BTN_SEQ] release mask=0x%04x\n", (unsigned)mask);
                    fflush(stderr);
                });
            });
        }
    }
    if (!ws) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        MCBloodborneHUDContext *bbHud = [MCBloodborneHUDContext new];
        bbHud.dataDir = @(gBBDataDirBuf);
        bbHud.highMemoryAvailable = gBBHighMemAvailable;
        bbHud.profile = gBBActiveProfile;
        bbHud.audioRouteMaxChannels = gBBAudioRouteMaxCh;
        bbHud.telemetryV5Fn = gBBTelemetryV5Fn;
        bbHud.telemetryFn = gBBTelemetryFn;
        bbHud.setEffectsV5Fn = gBBSetEffectsV5Fn;
        bbHud.setEffectsFn = gBBSetEffectsFn;
        bbHud.setMetalFxFiFn = gBBSetMetalFxFiFn;
        bbHud.sendActionFn = gBBSendActionFn;
        bbHud.setHdrFn = gBBSetHdrFn;
        bbHud.setAudioModeFn = gBBSetAudioModeFn;
        bbHud.setSwapOxFn = gBBSetSwapOxFn;
        bbHud.submitTextPromptFn = gBBSubmitTextPromptFn;
        bbHud.audioModeChangedHandler = ^(uint32_t audioMode) {
            gBBActiveProfile.audio_mode = audioMode;
            gBBAudioRouteMaxCh = MCConfigureBBAudioSession(audioMode);
            [[MCUnifiedHUDController shared] updateBloodborneAudioRouteMaxChannels:gBBAudioRouteMaxCh];
        };
        bbHud.hapticsToggledHandler = ^(BOOL enabled) {
            gBBActiveProfile.haptics_enabled = enabled ? 1 : 0;
        };
        bbHud.restartHandler = ^{
            [[MCGamepadBus shared] stopSession];
            MCBBLifecycleCallback(BB_MACHBOX_EVENT_RESTART, 0, NULL);
            fflush(NULL);
            _exit(0);
        };
        bbHud.exitHandler = ^{
            [[MCGamepadBus shared] stopSession];
            MCBBLifecycleCallback(BB_MACHBOX_EVENT_EXIT, 0, NULL);
            fflush(NULL);
            _exit(0);
        };
        [[MCUnifiedHUDController shared] configureBloodborneContext:bbHud];
        NSString *bbGameId = @(gBootTicket.game_id);
        if (!bbGameId.length) bbGameId = @"CUSA03173";
        [[MCUnifiedHUDController shared] attachToWindowScene:ws
                                                  engineKind:MB_ENGINE_BB
                                                      gameId:bbGameId
                                                   gameTitle:@"Bloodborne"
                                                  workingDir:@(gBBDataDirBuf)
                                                     modeStr:@"bb"];
    });
}

- (void)startBBGameSequenceIfNeededOnScene:(nullable UIWindowScene *)ws {
    static bool sBBGameLaunched = false;
    if (!sBBGameLaunched && gBBLaunchReady && gBBStartGameFn != NULL) {
        sBBGameLaunched = true;
        dispatch_async(dispatch_get_main_queue(), ^{
            const char *envCpuJit = getenv("BB_CPU_JIT");
            const char *envJit = getenv("BB_JIT");
            const char *envBaked = getenv("BB_ZERO_JIT_BAKED");
            const BOOL bakedZeroJit = !(envBaked && envBaked[0] == '0' && envBaked[1] == '\0');
            const BOOL envForceStatic = (envCpuJit && envCpuJit[0] == '0') || (envJit && envJit[0] == '0');
            const BOOL envForceJit = (envCpuJit && envCpuJit[0] == '1') || (envJit && envJit[0] == '1');
            const BOOL csDebugged = machbox_is_jit_enabled();
            const BOOL profilePureStatic = (gBBActiveProfile.cpu_mode == BBProfileCpuModePureStatic);
            if (bakedZeroJit) {
                setenv("BB_ZERO_JIT_BAKED", "1", 0);
            }

            /* v0.7.0 M1 (BB_ZERO_JIT_BAKED=1): if pure AOT is requested or CS_DEBUGGED=0
             * without forcing JIT, boot cleanly into full-speed Native AOT without allocating
             * the 16 MiB JIT pool or requiring WireGuard / StikJIT pairing. */
            if (bakedZeroJit && (envForceStatic || (!csDebugged && !envForceJit && profilePureStatic))) {
                setenv("BB_JIT_FALLBACK_REASON", "native_aot", 1);
                if (gBBLatchStaticCpuFn) gBBLatchStaticCpuFn();
                gBBLaunchConfig.cpu_jit_mode = 0;
                fprintf(stderr, "[BOOT_MODE_BB] CPU mode=NATIVE_AOT (BB_ZERO_JIT_BAKED=1, 0-JIT pool, CS_DEBUGGED=%d) elapsed=%.1fms\n",
                        csDebugged ? 1 : 0, MCBBBootElapsedMs());
                fflush(stderr);
                [self launchResolvedBBGameOnScene:ws];
                return;
            }

            /* Highest priority: a manually/externally enabled JIT (CS_DEBUGGED)
             * always enters HYBRID JIT, even when the saved next-boot preset is
             * Pure Static. (BB_CPU_JIT=0 remains an explicit developer override.) */
            if (csDebugged && !envForceStatic) {
                if (profilePureStatic) {
                    fprintf(stderr,
                            "[BOOT_MODE_BB] CS_DEBUGGED=1 overrides saved pure_static preset -> HYBRID JIT\n");
                    fflush(stderr);
                }
                uint64_t rx = 0, rw = 0, psz = 0;
                int prc = gBBPrepareJitPoolFn ? gBBPrepareJitPoolFn(16u, &rx, &rw, &psz) : -1;
                gBBLaunchConfig.cpu_jit_mode = (prc == 0) ? 1u : 0u;
                setenv("BB_JIT_FALLBACK_REASON", (prc == 0) ? "active" : "pool_fail", 1);
                if (gBBLaunchConfig.cpu_jit_mode == 0 && gBBLatchStaticCpuFn) {
                    gBBLatchStaticCpuFn();
                }
                fprintf(stderr,
                        "[BOOT_MODE_BB] CS_DEBUGGED=1 jit_pool rc=%d rx=0x%llx rw=0x%llx size=%lluMiB cpu_jit_mode=%u\n",
                        prc, (unsigned long long)rx, (unsigned long long)rw,
                        (unsigned long long)(psz >> 20), (unsigned)gBBLaunchConfig.cpu_jit_mode);
                fflush(stderr);
                [self launchResolvedBBGameOnScene:ws];
                return;
            }

            const BOOL forceStatic = envForceStatic || (profilePureStatic && !envForceJit);
            if (forceStatic) {
                setenv("BB_JIT_FALLBACK_REASON", "manual", 1);
                if (gBBLatchStaticCpuFn) gBBLatchStaticCpuFn();
                gBBLaunchConfig.cpu_jit_mode = 0;
                fprintf(stderr, "[BOOT_MODE_BB] CPU mode=STATIC (forced/profile CS_DEBUGGED=%d env=%s) elapsed=%.1fms\n",
                        csDebugged ? 1 : 0,
                        envForceStatic ? "BB_CPU_JIT=0" : (profilePureStatic ? "pure_static" : "profile"),
                        MCBBBootElapsedMs());
                fflush(stderr);
                [self launchResolvedBBGameOnScene:ws];
                return;
            }

            MCBuiltinJITImportStagedPairingIfPresent();
            BOOL canTryBuiltin = MCBuiltinJITHelperIsEmbedded() && (MCKeychainLoadJitPairingData().length > 0);
            if (!canTryBuiltin) {
                setenv("BB_JIT_FALLBACK_REASON", bakedZeroJit ? "native_aot" : "no_pairing", 1);
                if (gBBLatchStaticCpuFn) gBBLatchStaticCpuFn();
                gBBLaunchConfig.cpu_jit_mode = 0;
                fprintf(stderr, "[BOOT_MODE_BB] auto_jit: no pairing/helper, %s elapsed=%.1fms\n",
                        bakedZeroJit ? "instant NATIVE_AOT (BB_ZERO_JIT_BAKED=1, full speed)" : "silent fallback to STATIC",
                        MCBBBootElapsedMs());
                fflush(stderr);
                [self launchResolvedBBGameOnScene:ws];
                return;
            }

            setenv("BB_JIT_FALLBACK_REASON", "timeout", 1);
            const char *timeoutEnv = getenv("BB_JIT_HANDSHAKE_TIMEOUT_MS");
            int timeoutMs = (timeoutEnv && atoi(timeoutEnv) > 0) ? atoi(timeoutEnv) : 3500;
            NSString *utunIf = nil;
            BOOL hasUtun = MCBuiltinJITHasActiveLoopbackUtun(&utunIf);
            if (!hasUtun && !timeoutEnv) {
                setenv("BB_JIT_FALLBACK_REASON", "no_utun", 1);
                if (gBBLatchStaticCpuFn) gBBLatchStaticCpuFn();
                gBBLaunchConfig.cpu_jit_mode = 0;
                fprintf(stderr, "[BOOT_MODE_BB] auto_jit: no active utun loopback, instant fallback to STATIC elapsed=%.1fms\n",
                        MCBBBootElapsedMs());
                fflush(stderr);
                [self launchResolvedBBGameOnScene:ws];
                return;
            }
            if (hasUtun && !timeoutEnv) {
                timeoutMs = 7500;
            }
            if (timeoutMs > 10000) timeoutMs = 10000;
            fprintf(stderr, "[BOOT_MODE_BB] auto_jit: utun=%s localWg=%d timeoutMs=%d\n",
                    utunIf ? utunIf.UTF8String : "(none)",
                    MCBuiltinJITManager.shared.isLocalWireGuardEnabled ? 1 : 0,
                    timeoutMs);
            fflush(stderr);
            [[MCBuiltinJITManager shared] enableJITForCurrentProcessWithTimeoutMs:timeoutMs
                                                               latchStaticBlock:^{
                if (gBBLatchStaticCpuFn) gBBLatchStaticCpuFn();
            } completion:^(BOOL ok, NSString *reason) {
                if (ok && machbox_is_jit_enabled()) {
                    uint64_t rx = 0, rw = 0, psz = 0;
                    int prc = gBBPrepareJitPoolFn ? gBBPrepareJitPoolFn(16u, &rx, &rw, &psz) : -1;
                    gBBLaunchConfig.cpu_jit_mode = (prc == 0) ? 1u : 0u;
                    if (gBBLaunchConfig.cpu_jit_mode == 0) {
                        setenv("BB_JIT_FALLBACK_REASON", "pool_fail", 1);
                        if (gBBLatchStaticCpuFn) gBBLatchStaticCpuFn();
                    }
                    fprintf(stderr,
                            "[BOOT_MODE_BB] auto_jit handshake OK (%s) pool_rc=%d rx=0x%llx size=%lluMiB\n",
                            reason ? reason.UTF8String : "done", prc,
                            (unsigned long long)rx, (unsigned long long)(psz >> 20));
                } else {
                    if (gBBLatchStaticCpuFn) gBBLatchStaticCpuFn();
                    gBBLaunchConfig.cpu_jit_mode = 0;
                    fprintf(stderr, "[BOOT_MODE_BB] auto_jit silent fallback to STATIC (%s)\n",
                            reason ? reason.UTF8String : "done");
                }
                fprintf(stderr, "[BB_BOOT_PROF] auto_jit_done=%.1fms cpu_jit_mode=%u\n",
                        MCBBBootElapsedMs(), (unsigned)gBBLaunchConfig.cpu_jit_mode);
                fflush(stderr);
                [self launchResolvedBBGameOnScene:ws];
            }];
        });
    } else if (sBBGameLaunched && gBootGameActive) {
        [[BBHapticsManager shared] resumeForForeground];
        const char *home = getenv("HOME");
        MCRecordBlackboxWithTicket(home ? home : ".",
                                   MB_STAGE_04_ENGINE_DLOPEN_OK,
                                   &gBootTicket, 0, 0, false, "bb_native resumed");
        MCSaveMarkGameSessionStarted(gBootTicket.game_id[0] ? @(gBootTicket.game_id) : nil);
    }
}

- (void)sceneDidBecomeActive:(UIScene *)scene {
    UIApplication.sharedApplication.idleTimerDisabled = YES;
    // v0.5.0 simulator/test HUD demo hooks (no engine/game window needed):
    //   MC_HUD_DEMO_KIND=arm|x86|bb  attaches MCUnifiedHUD for that engine kind;
    //   MC_BB_HUD_DEMO=1             legacy Bloodborne-only alias.
    // Pair with MC_UNIFIED_HUD_UI_TEST=1 (+ delay/tab env) to auto-expand for screenshots.
    const char *hudDemoKindEnv = getenv("MC_HUD_DEMO_KIND");
    NSString *hudDemoKind = (hudDemoKindEnv && hudDemoKindEnv[0]) ? @(hudDemoKindEnv) : nil;
    BOOL hudDemoIsBB = getenv("MC_BB_HUD_DEMO") != nil || [hudDemoKind isEqualToString:@"bb"];
    if (hudDemoIsBB && [scene isKindOfClass:UIWindowScene.class]) {
        static BOOL demoAttached = NO;
        if (!demoAttached) {
            demoAttached = YES;
            UIWindowScene *demoWS = (UIWindowScene *)scene;
            NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
            NSString *dir = [docs stringByAppendingPathComponent:@"Games/Bloodborne"];
            [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            BBMachBoxProfile demoProf;
            memset(&demoProf, 0, sizeof(demoProf));
            demoProf.preset = BBProfilePresetBal1080;
            demoProf.cpu_mode = BBProfileCpuModeAutoJIT;
            demoProf.aspect_mode = BB_MACHBOX_ASPECT_16_9;
            demoProf.render_width = 960; demoProf.render_height = 540;
            demoProf.output_width = 1920; demoProf.output_height = 1080;
            demoProf.effects_mask = 0x7FFu;
            demoProf.touch_controls = 1;
            demoProf.hdr_mode = BB_MACHBOX_HDR_OFF;
            demoProf.audio_mode = BB_MACHBOX_AUDIO_SPATIAL_7_1;
            demoProf.haptics_enabled = 1;
            demoProf.metalfx_fi = 1;
            demoProf.fps_limit = 30;
            demoProf.show_fps_bar = 1;
            BBMachBoxSaveProfile(dir, &demoProf);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                MCBloodborneHUDContext *bbHud = [MCBloodborneHUDContext new];
                bbHud.dataDir = dir;
                bbHud.highMemoryAvailable = YES;
                bbHud.profile = demoProf;
                bbHud.audioRouteMaxChannels = 2;
                bbHud.restartHandler = ^{};
                bbHud.exitHandler = ^{};
                [[MCUnifiedHUDController shared] configureBloodborneContext:bbHud];
                [[MCUnifiedHUDController shared] attachToWindowScene:demoWS
                                                          engineKind:MB_ENGINE_BB
                                                              gameId:@"CUSA03173"
                                                           gameTitle:@"Bloodborne"
                                                          workingDir:dir
                                                             modeStr:@"bb_demo"];
            });
        }
    }
    if (hudDemoKind.length && !hudDemoIsBB && [scene isKindOfClass:UIWindowScene.class]) {
        static BOOL genericDemoAttached = NO;
        if (!genericDemoAttached) {
            genericDemoAttached = YES;
            UIWindowScene *demoWS = (UIWindowScene *)scene;
            NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
            NSString *dir = [docs stringByAppendingPathComponent:@"Games/HUDDemo"];
            [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            BOOL isX86Demo = [hudDemoKind isEqualToString:@"x86"];
            NSString *demoTitle = isX86Demo ? @"HUD Demo (x86)" : @"HUD Demo (ARM64)";
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [[MCUnifiedHUDController shared] attachToWindowScene:demoWS
                                                          engineKind:isX86Demo ? MB_ENGINE_X86_MADEIRA : MB_ENGINE_ARM
                                                              gameId:@"HUDDEMO"
                                                           gameTitle:demoTitle
                                                          workingDir:dir
                                                             modeStr:hudDemoKind];
            });
        }
    }
    if (gBootMode == BOOT_MODE_BB) {
        UIWindowScene *ws = [scene isKindOfClass:UIWindowScene.class] ? (UIWindowScene *)scene : nil;
        [self startBBGameSequenceIfNeededOnScene:ws];
    } else if (gBootMode == BOOT_MODE_LAUNCHER) {
#if defined(MACHBOX_QA_BUILD) && MACHBOX_QA_BUILD
        const char *extractSpec = getenv("MACHBOX_EXTRACT_ZIP_SPEC");
        if (extractSpec && extractSpec[0]) {
            static bool sExtractStarted = false;
            if (!sExtractStarted) {
                sExtractStarted = true;
                NSString *spec = @(extractSpec);
                UIApplication.sharedApplication.idleTimerDisabled = YES;
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    NSArray<NSString *> *parts = [spec componentsSeparatedByString:@"|"];
                    if (parts.count == 2 && parts[0].length && parts[1].length) {
                        NSString *src = [parts[0] hasPrefix:@"/"] ? parts[0] : [MCBootHome() stringByAppendingPathComponent:parts[0]];
                        NSString *dst = [parts[1] hasPrefix:@"/"] ? parts[1] : [MCBootHome() stringByAppendingPathComponent:parts[1]];
                        NSString *zErr = nil;
                        BOOL zOk = MCExtractZip(src, dst, &zErr);
                        fprintf(stderr, "[MCExtractZipSpec] src=%s dst=%s ok=%d err=%s\n",
                                src.fileSystemRepresentation, dst.fileSystemRepresentation,
                                zOk ? 1 : 0, zErr ? zErr.UTF8String : "");
                        fflush(stderr);
                        if (zOk) unlink(src.fileSystemRepresentation);
                        _exit(zOk ? 0 : 1);
                    }
                    _exit(2);
                });
            }
        }
#endif
    }
}
- (void)scene:(UIScene *)scene openURLContexts:(NSSet<UIOpenURLContext *> *)URLContexts {
    (void)scene;
    for (UIOpenURLContext *ctx in URLContexts) {
        NSLog(@"MC opened URL scheme: %@", ctx.URL.absoluteString);
    }
}
- (void)windowScene:(UIWindowScene *)windowScene
didUpdateCoordinateSpace:(id<UICoordinateSpace>)previousCoordinateSpace
interfaceOrientation:(UIInterfaceOrientation)previousInterfaceOrientation
    traitCollection:(UITraitCollection *)previousTraitCollection {
    if (gBootMode == BOOT_MODE_BB) return;
    (void)windowScene; (void)previousCoordinateSpace;
    (void)previousInterfaceOrientation; (void)previousTraitCollection;
    if (MCShimIsLoaded()) {
        ShimRefreshScreenSnapshotNow();
    }
}
- (void)sceneWillResignActive:(UIScene *)scene {
    (void)scene;
    if (gBootMode == BOOT_MODE_BB) {
        [[BBHapticsManager shared] pauseForBackground];
        if (gBootGameActive) {
            const char *home = getenv("HOME");
            MCRecordBlackboxWithTicket(home ? home : ".", MB_STAGE_06_CLEAN_EXIT, &gBootTicket,
                                       0, 0, false, "bb_native resignActive");
            MCSaveMarkGameSessionCleanExit(@(gBootTicket.game_id));
        }
        return;
    }
    MCCloudTriggerActiveGamePushIfNeeded("sceneWillResignActive");
}
- (void)sceneDidEnterBackground:(UIScene *)scene {
    (void)scene;
    if (gBootMode == BOOT_MODE_BB) {
        [[BBHapticsManager shared] pauseForBackground];
        if (gBootGameActive) {
            const char *home = getenv("HOME");
            MCRecordBlackboxWithTicket(home ? home : ".", MB_STAGE_06_CLEAN_EXIT, &gBootTicket,
                                       0, 0, false, "bb_native backgrounded");
            MCSaveMarkGameSessionCleanExit(@(gBootTicket.game_id));
        }
        return;
    }
    MCCloudTriggerActiveGamePushIfNeeded("sceneDidEnterBackground");
}
@end

@interface MCAppDelegate : UIResponder <UIApplicationDelegate>
@end

@implementation MCAppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    (void)launchOptions;
    // v0.7.0 one-time migration: clear legacy global MCX86FrameGen so x86 2x FG
    // defaults OFF per-game and never locks readback-heavy D3D11 games to 20->40 FPS.
    NSUserDefaults *udMig = NSUserDefaults.standardUserDefaults;
    if (![udMig boolForKey:@"MCV070MigratedX86FrameGenDefault"]) {
        [udMig removeObjectForKey:@"MCX86FrameGen"];
        NSMutableDictionary *fgMap = [[udMig dictionaryForKey:@"MCX86FrameGenPerGame"] mutableCopy]
            ?: [NSMutableDictionary dictionary];
        [fgMap removeObjectForKey:@"persona_5_royal"];
        [udMig setObject:fgMap forKey:@"MCX86FrameGenPerGame"];
        [udMig setBool:YES forKey:@"MCV070MigratedX86FrameGenDefault"];
        [udMig synchronize];
    }
    application.idleTimerDisabled = YES;
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification * _Nonnull note) {
        (void)note;
        UIApplication.sharedApplication.idleTimerDisabled = YES;
    }];
    return YES;
}
- (void)applicationDidBecomeActive:(UIApplication *)application {
    application.idleTimerDisabled = YES;
}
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
    if (wantExternal && MCShimIsLoaded()) {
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
- (void)applicationWillTerminate:(UIApplication *)application {
    (void)application;
    if (gBootGameActive) {
        const char *home = getenv("HOME");
        MCRecordBlackboxWithTicket(home ? home : ".", MB_STAGE_06_CLEAN_EXIT, &gBootTicket, 0, 0,
                                   machbox_is_jit_enabled(), "");
        MCSaveMarkGameSessionCleanExit(nil);
    }
    MCCloudTriggerActiveGamePushIfNeeded("applicationWillTerminate");
}
@end

static void MCRaiseNofileLimit(void) {
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) != 0) return;
    rlim_t cap = rl.rlim_max;
#ifdef OPEN_MAX
    if (cap == RLIM_INFINITY || cap > (rlim_t)OPEN_MAX) {
        cap = (rlim_t)OPEN_MAX;
    }
#endif
    const rlim_t targets[] = { 4096, 2048, 1024 };
    for (size_t i = 0; i < sizeof(targets) / sizeof(targets[0]); i++) {
        rlim_t target = targets[i];
        if (cap != RLIM_INFINITY && target > cap) target = cap;
        if (target <= rl.rlim_cur) return;
        struct rlimit next = rl;
        next.rlim_cur = target;
        if (setrlimit(RLIMIT_NOFILE, &next) == 0) {
            machbox_diag_log(MB_DIAG_INFO, "BOOT", "RLIMIT_NOFILE raised %llu -> %llu (max=%llu)",
                             (unsigned long long)rl.rlim_cur,
                             (unsigned long long)target,
                             (unsigned long long)rl.rlim_max);
            return;
        }
    }
}


/* Atomically install staged Bloodborne runner updates (lib*.dylib.machbox-new).
 * Updating a signed dylib by overwriting it in place keeps the old XNU vnode
 * cs_blob and makes dlopen(RTLD_NOW) fail; staging under a new name and rename()
 * creates a new inode with a valid signature. Called once before the BB dlopen. */
static void MCMainAtomicInstallRunnersInSubdir(const char *home, const char *subdir, const char *logPath) {
    char dir[PATH_MAX];
    snprintf(dir, sizeof(dir), "%s/Documents/Runners/%s", home, subdir);
    DIR *d = opendir(dir);
    if (!d) return;
    static const char suffix[] = ".machbox-new";
    const size_t suffixLen = sizeof(suffix) - 1;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        size_t len = strlen(ent->d_name);
        if (len <= suffixLen || strcmp(ent->d_name + len - suffixLen, suffix) != 0) continue;
        char target[256];
        size_t baseLen = len - suffixLen;
        if (baseLen == 0 || baseLen >= sizeof(target)) continue;
        memcpy(target, ent->d_name, baseLen);
        target[baseLen] = '\0';
        char src[PATH_MAX], dst[PATH_MAX];
        if (snprintf(src, sizeof(src), "%s/%s", dir, ent->d_name) >= (int)sizeof(src) ||
            snprintf(dst, sizeof(dst), "%s/%s", dir, target) >= (int)sizeof(dst)) {
            continue;
        }
        chmod(src, 0755);
        struct stat st;
        long long bytes = (stat(src, &st) == 0) ? (long long)st.st_size : -1LL;
        if (rename(src, dst) == 0) {
            fprintf(stderr, "[BOOT] atomic runner install %s/%s (%lld B)\n", subdir, target, bytes);
            fflush(stderr);
            machbox_diag_log(MB_DIAG_INFO, "BOOT", "atomic runner install %s/%s (%lld B)", subdir, target, bytes);
            FILE *lf = fopen(logPath, "a");
            if (lf) {
                fprintf(lf, "%ld atomic_runner_install %s/%s %lld\n", (long)time(NULL), subdir, target, bytes);
                fclose(lf);
            }
        } else {
            int e = errno;
            fprintf(stderr, "[BOOT] atomic runner install FAILED %s/%s errno=%d\n", subdir, target, e);
            fflush(stderr);
            machbox_diag_log(MB_DIAG_ERR, "BOOT", "atomic runner install FAILED %s/%s errno=%d", subdir, target, e);
        }
    }
    closedir(d);
    if (strcmp(subdir, "Bloodborne") == 0) {
        char staleProfile[1024];
        snprintf(staleProfile, sizeof(staleProfile), "%s/machbox_bb_profile.json", dir);
        unlink(staleProfile);
    }
}

static void MCMainAtomicInstallRunners(const char *home) {
    if (!home || !home[0]) return;
    char logPath[PATH_MAX];
    snprintf(logPath, sizeof(logPath), "%s/Documents/runner_install.log", home);
    static const char *const kSubdirs[] = {"Bloodborne", "Madeira", "Love", "Godot", "FNA", "Web", "SteamShim"};
    for (size_t i = 0; i < sizeof(kSubdirs) / sizeof(kSubdirs[0]); i++) {
        MCMainAtomicInstallRunnersInSubdir(home, kSubdirs[i], logPath);
    }
    const char *traceEnv = getenv("MACHBOX_STEAM_BRIDGE_TRACE");
    if (!(traceEnv && strcmp(traceEnv, "1") == 0)) {
        char staleTrace[PATH_MAX];
        snprintf(staleTrace, sizeof(staleTrace), "%s/Documents/machbox_steam_trace.flag", home);
        if (unlink(staleTrace) == 0) {
            fprintf(stderr, "[MC_CLEANUP] removed stale machbox_steam_trace.flag\n");
            fflush(stderr);
        }
    }
    const char *cleanupId = getenv("MC_CLEANUP_TEST_GAME_ID");
    if (cleanupId &&
        strchr(cleanupId, '/') == NULL &&
        strstr(cleanupId, "..") == NULL &&
        (strcmp(cleanupId, "l1_love2d_demo") == 0 ||
         strcmp(cleanupId, "l1_godot4_demo") == 0 ||
         strcmp(cleanupId, "DenuvoProbe") == 0 ||
         strcmp(cleanupId, "CJKProbe") == 0 ||
         strcmp(cleanupId, "_l1_love_steam_demo") == 0 ||
         strcmp(cleanupId, "_l2_fna_steam_demo") == 0 ||
         strcmp(cleanupId, "_l1_web_rpgm_demo") == 0)) {
        @autoreleasepool {
            NSFileManager *fm = NSFileManager.defaultManager;
            NSString *targetDir = [NSString stringWithFormat:@"%s/Documents/Games/%s", home, cleanupId];
            if ([fm fileExistsAtPath:targetDir]) {
                NSError *rmErr = nil;
                BOOL rmOk = [fm removeItemAtPath:targetDir error:&rmErr];
                fprintf(stderr, "[MC_CLEANUP] removed %s ok=%d err=%s\n",
                        cleanupId, rmOk ? 1 : 0, rmErr.localizedDescription.UTF8String ?: "none");
                fflush(stderr);
            }
            if (strcmp(cleanupId, "DenuvoProbe") == 0) {
                NSString *prefixDir = [NSString stringWithFormat:@"%s/Library/Application Support/MacContainer/wineprefix_DenuvoProbe", home];
                if ([fm fileExistsAtPath:prefixDir]) {
                    NSError *pfxErr = nil;
                    BOOL pfxOk = [fm removeItemAtPath:prefixDir error:&pfxErr];
                    fprintf(stderr, "[MC_CLEANUP] removed wineprefix_DenuvoProbe ok=%d err=%s\n",
                            pfxOk ? 1 : 0, pfxErr.localizedDescription.UTF8String ?: "none");
                    fflush(stderr);
                }
            } else if (strcmp(cleanupId, "CJKProbe") == 0) {
                NSString *prefixDir = [NSString stringWithFormat:@"%s/Library/Application Support/MacContainer/wineprefix_CJKProbe", home];
                if ([fm fileExistsAtPath:prefixDir]) {
                    NSError *pfxErr = nil;
                    BOOL pfxOk = [fm removeItemAtPath:prefixDir error:&pfxErr];
                    fprintf(stderr, "[MC_CLEANUP] removed wineprefix_CJKProbe ok=%d err=%s\n",
                            pfxOk ? 1 : 0, pfxErr.localizedDescription.UTF8String ?: "none");
                    fflush(stderr);
                }
            }
        }
    }
}

/* Redact the per-install container prefix that made the dlopen error dialog hide
 * the real dyld reason after the repeated long path. */
static NSString *MCRedactDyldPaths(NSString *s) {
    if (!s.length) return s ?: @"";
    static NSRegularExpression *containerRE;
    static NSRegularExpression *sharedRE;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        containerRE = [NSRegularExpression regularExpressionWithPattern:
            @"/(?:private/)?var/(?:mobile/)?Containers/(?:Data|Bundle)/Application/[0-9A-Fa-f-]{36}/"
            options:0 error:nil];
        sharedRE = [NSRegularExpression regularExpressionWithPattern:
            @"/(?:private/)?var/containers/Shared/SystemGroup/[0-9A-Fa-f-]{36}/"
            options:0 error:nil];
    });
    NSRange whole = NSMakeRange(0, s.length);
    NSString *out = containerRE ? [containerRE stringByReplacingMatchesInString:s options:0 range:whole withTemplate:@"<Sandbox>/"] : s;
    whole = NSMakeRange(0, out.length);
    if (sharedRE) out = [sharedRE stringByReplacingMatchesInString:out options:0 range:whole withTemplate:@"<Shared>/"];
    return out;
}

/* One-shot launch diagnostics: csops flags (CS_DEBUGGED) plus all utun/lo0
 * interfaces as seen by getifaddrs(). Written to stderr and Documents/jit_diag.log. */
static void MCJitNetworkDiag(const char *home) {
    if (!home || !home[0]) return;
    char logPath[PATH_MAX];
    snprintf(logPath, sizeof(logPath), "%s/Documents/jit_diag.log", home);
    struct stat st;
    if (stat(logPath, &st) == 0 && st.st_size > 512 * 1024) {
        char prev[PATH_MAX];
        snprintf(prev, sizeof(prev), "%s.prev", logPath);
        rename(logPath, prev);
        unlink(logPath);
    }
    FILE *lf = fopen(logPath, "a");
    int rc = 0, e = 0;
    uint32_t flags = machbox_csops_flags_diag(&rc, &e);
    BOOL enabled = machbox_is_jit_enabled();
    if (lf) {
        fprintf(lf, "\n=== jit_diag %ld pid=%d ===\n", (long)time(NULL), (int)getpid());
        fprintf(lf, "csops rc=%d errno=%d flags=0x%08x CS_DEBUGGED=0x%08x present=%d machbox_is_jit_enabled=%d\n",
                rc, e, flags, (unsigned)(flags & MACHBOX_CS_DEBUGGED),
                (flags & MACHBOX_CS_DEBUGGED) ? 1 : 0, enabled ? 1 : 0);
    }
    fprintf(stderr, "[JITDIAG] pid=%d csops_rc=%d errno=%d flags=0x%08x CS_DEBUGGED=%d jit_enabled=%d\n",
            (int)getpid(), rc, e, flags, (flags & MACHBOX_CS_DEBUGGED) ? 1 : 0, enabled ? 1 : 0);
    fflush(stderr);
    machbox_diag_log(MB_DIAG_INFO, "JITDIAG",
                     "pid=%d csops_rc=%d errno=%d flags=0x%08x CS_DEBUGGED=%d jit_enabled=%d",
                     (int)getpid(), rc, e, flags,
                     (flags & MACHBOX_CS_DEBUGGED) ? 1 : 0, enabled ? 1 : 0);
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) {
        if (lf) fprintf(lf, "getifaddrs failed errno=%d\n", errno);
        fprintf(stderr, "[JITDIAG] getifaddrs failed errno=%d\n", errno);
    } else {
        for (struct ifaddrs *cur = list; cur != NULL; cur = cur->ifa_next) {
            if (!cur->ifa_name) continue;
            const char *n = cur->ifa_name;
            BOOL interesting = (strncmp(n, "utun", 4) == 0 || strcmp(n, "lo0") == 0 ||
                                strncmp(n, "ipsec", 5) == 0 || strncmp(n, "ppp", 3) == 0);
            if (!interesting) continue;
            char addr[INET6_ADDRSTRLEN] = "-";
            int family = cur->ifa_addr ? cur->ifa_addr->sa_family : -1;
            if (cur->ifa_addr && family == AF_INET) {
                inet_ntop(AF_INET, &((struct sockaddr_in *)cur->ifa_addr)->sin_addr, addr, sizeof(addr));
            } else if (cur->ifa_addr && family == AF_INET6) {
                inet_ntop(AF_INET6, &((struct sockaddr_in6 *)cur->ifa_addr)->sin6_addr, addr, sizeof(addr));
            }
            if (lf) {
                fprintf(lf, "if name=%s flags=0x%08x family=%d addr=%s\n",
                        n, (unsigned)cur->ifa_flags, family, addr);
            }
            fprintf(stderr, "[JITDIAG] if name=%s flags=0x%08x family=%d addr=%s\n",
                    n, (unsigned)cur->ifa_flags, family, addr);
        }
        freeifaddrs(list);
    }
    @autoreleasepool {
        NSString *utunIf = nil;
        BOOL hasUtun = MCBuiltinJITHasActiveLoopbackUtun(&utunIf);
        if (lf) {
            fprintf(lf, "utun_active=%d picked=%s\n", hasUtun ? 1 : 0,
                    utunIf.length ? utunIf.UTF8String : "(none)");
        }
        fprintf(stderr, "[JITDIAG] utun_active=%d picked=%s\n",
                hasUtun ? 1 : 0, utunIf.length ? utunIf.UTF8String : "(none)");
        fflush(stderr);
    }
    if (lf) fclose(lf);
}

static BOOL MCBBLoadEngineAndPreloadRecomp(const char *home,
                                           BOOL releaseEarlyBBVA,
                                           BOOL *outVaFailed,
                                           char *outErr,
                                           size_t outErrLen) {
    if (outVaFailed) *outVaFailed = NO;
    if (outErr && outErrLen) outErr[0] = '\0';

    MCMainAtomicInstallRunners(home);
    // Apply working-set / PoolPiece env policy before creating BB_GPU_USER_DIR or dlopen(libBloodborneEngine.dylib).
    (void)bb_bridge_apply_working_set_policy();
    // Set BB_GPU_USER_DIR BEFORE dlopen() because path_util.cpp evaluates it in a static initializer
    // and requires the target directory to already exist, keeping shader caches in Library/Caches (no iCloud backup).
    {
        char libDir[PATH_MAX], cachesDir[PATH_MAX], bbCacheDir[PATH_MAX];
        snprintf(libDir, sizeof(libDir), "%s/Library", home);
        mkdir(libDir, 0755);
        snprintf(cachesDir, sizeof(cachesDir), "%s/Library/Caches", home);
        mkdir(cachesDir, 0755);
        snprintf(bbCacheDir, sizeof(bbCacheDir), "%s/Library/Caches/Bloodborne", home);
        mkdir(bbCacheDir, 0755);
        setenv("BB_GPU_USER_DIR", bbCacheDir, 0);
        /* v0.8.0 Bone 5 / Rework 6: automatic .mbsc shader warmup unpack when metal-shadow cache
         * is empty OR significantly smaller than the verified bundle payload (e.g. title-only cache). */
        @autoreleasepool {
            NSString *mbscPath = [NSString stringWithFormat:@"%s/Documents/Games/Bloodborne/shader_warmup.mbsc", home];
            NSString *msDir = [NSString stringWithFormat:@"%s/Library/Caches/Bloodborne/cache/metal-shadow", home];
            NSFileManager *fm = [NSFileManager defaultManager];
            if ([fm fileExistsAtPath:mbscPath]) {
                BOOL hasArchive = NO;
                unsigned long long existingArchiveBytes = 0;
                for (NSString *fn in ([fm contentsOfDirectoryAtPath:msDir error:nil] ?: @[])) {
                    if ([fn hasSuffix:@".binaryarchive"]) {
                        hasArchive = YES;
                        NSDictionary *attrs = [fm attributesOfItemAtPath:[msDir stringByAppendingPathComponent:fn] error:nil];
                        existingArchiveBytes += [attrs fileSize];
                    }
                }
                NSString *gpuFam = BBMachBoxCurrentGpuFamily();
                NSString *engId = BBMachBoxEngineBuildId();
                char *vres = machbox_shader_bundle_verify_file_json(
                    mbscPath.UTF8String, engId.UTF8String, gpuFam.UTF8String);
                BOOL vOk = NO;
                unsigned long long bundleBytes = 0;
                if (vres) {
                    NSData *vd = [NSData dataWithBytes:vres length:strlen(vres)];
                    id vobj = [NSJSONSerialization JSONObjectWithData:vd options:0 error:nil];
                    if ([vobj isKindOfClass:NSDictionary.class]) {
                        vOk = [((NSDictionary *)vobj)[@"ok"] boolValue];
                        bundleBytes = [((NSDictionary *)vobj)[@"bundle_bytes"] unsignedLongLongValue];
                    }
                    if (!vOk) {
                        fprintf(stderr, "[BB_MBSC] verify rejected %s\n", vres);
                        fflush(stderr);
                    }
                    machbox_free_string(vres);
                }
                BOOL shouldUpgrade = hasArchive && bundleBytes > 0 &&
                                     existingArchiveBytes < (bundleBytes * 8ULL) / 10ULL;
                if (vOk && (!hasArchive || shouldUpgrade)) {
                    char *res = machbox_shader_bundle_unpack_dir_json(
                        mbscPath.UTF8String, msDir.UTF8String,
                        engId.UTF8String, gpuFam.UTF8String);
                    if (res) {
                        NSString *rs = @(res);
                        BOOL ok = [rs containsString:@"\"ok\":true"];
                        fprintf(stderr, "[BB_MBSC] auto-warmup (%s existing=%llu bundle=%llu) %s %s\n",
                                shouldUpgrade ? "upgrade" : "empty",
                                existingArchiveBytes, bundleBytes,
                                ok ? "ok" : "failed", rs.UTF8String);
                        fflush(stderr);
                        machbox_free_string(res);
                    }
                }
            }
            /* Seed BB_CAS_SHARPEN from saved profile if not explicitly overridden by caller env. */
            if (!getenv("BB_CAS_SHARPEN")) {
                BBMachBoxProfile pf;
                NSString *bbData = [NSString stringWithFormat:@"%s/Documents/Games/Bloodborne", home];
                BBMachBoxLoadProfile(bbData, YES, &pf);
                char casBuf[16];
                snprintf(casBuf, sizeof(casBuf), "%d", (int)MAX(0, MIN(100, pf.cas_sharpen)));
                setenv("BB_CAS_SHARPEN", casBuf, 0);
            }
        }
    }

    char enginePath[PATH_MAX];
    char recompPath[PATH_MAX];
    if (!MCResolveBBEnginePathC(home, enginePath, sizeof(enginePath))) {
        if (outErr && outErrLen) {
            snprintf(outErr, outErrLen, "libBloodborneEngine.dylib not found in Documents/Runners/Bloodborne");
        }
        fprintf(stderr, "[BOOT_MODE_BB] ERROR: %s (home=%s)\n", (outErr && outErr[0]) ? outErr : "engine missing", home);
        fflush(stderr);
        machbox_diag_log(MB_DIAG_ERR, "BB", "libBloodborneEngine.dylib not found (home=%s)", home);
        MCRecordBlackboxWithTicket(home, MB_STAGE_01_TICKET_CONSUMED, &gBootTicket, 0, 0, false,
                                   (outErr && outErr[0]) ? outErr : "engine missing");
        return NO;
    }

    gBBBootT0 = CFAbsoluteTimeGetCurrent();
    fprintf(stderr, "[BB_BOOT_PROF] start=0.0ms\n");
    fprintf(stderr, "[BOOT_MODE_BB] attempting dlopen(%s)\n", enginePath);
    fflush(stderr);
    machbox_diag_log(MB_DIAG_INFO, "BB", "attempting dlopen(%s)", enginePath);

    /* Release the PROT_NONE guard on the exact line immediately before dlopen() so the engine's
     * static constructor claims the clean 6 GiB [0x7000000000, 0x7180000000) window atomically. */
    if (releaseEarlyBBVA) {
        MCReleaseHostEarlyBBVA();
    }

    dlerror();
    gBBEngineHandle = dlopen(enginePath, RTLD_NOW | RTLD_LOCAL);
    fprintf(stderr, "[BB_BOOT_PROF] dlopen_engine_ok=%.1fms ok=%d\n",
            MCBBBootElapsedMs(), gBBEngineHandle ? 1 : 0);
    if (!gBBEngineHandle) {
        const char *de = dlerror();
        @autoreleasepool {
            NSString *rawErr = de ? [NSString stringWithUTF8String:de] : nil;
            if (!rawErr) {
                rawErr = de ? [[NSString alloc] initWithBytes:de
                                                       length:strlen(de)
                                                     encoding:NSISOLatin1StringEncoding]
                            : @"unknown";
            }
            NSString *cleanErr = MCRedactDyldPaths(rawErr);
            if (outErr && outErrLen) {
                snprintf(outErr, outErrLen, "dlopen libBloodborneEngine.dylib failed: %s", cleanErr.UTF8String);
            }
            fprintf(stderr, "[BOOT_MODE_BB] full dlerror: %s\n", de ? de : "(null)");
            fprintf(stderr, "[BOOT_MODE_BB] ERROR: %s\n", (outErr && outErr[0]) ? outErr : cleanErr.UTF8String);
            fflush(stderr);
            machbox_diag_log(MB_DIAG_ERR, "BB", "%s", (outErr && outErr[0]) ? outErr : cleanErr.UTF8String);
            NSString *dlErrFile = [NSString stringWithFormat:@"%s/Library/Caches/bb_dlopen_error.txt", home];
            NSString *dlErrReport = [NSString stringWithFormat:
                @"raw_dlerror:\n%@\n\nreadable_dlerror:\n%@\n", rawErr, cleanErr];
            [dlErrReport writeToFile:dlErrFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
        MCRecordBlackboxWithTicket(home, MB_STAGE_01_TICKET_CONSUMED, &gBootTicket, 0, 0, false,
                                   (outErr && outErr[0]) ? outErr : "dlopen failed");
        return NO;
    }

    bb_machbox_abi_version_fn abiFn = (bb_machbox_abi_version_fn)dlsym(gBBEngineHandle, "bb_machbox_abi_version");
    bb_machbox_check_early_va_fn vaFn = (bb_machbox_check_early_va_fn)dlsym(gBBEngineHandle, "bb_machbox_check_early_va");
    bb_machbox_preload_recomp_fn preloadFn = (bb_machbox_preload_recomp_fn)dlsym(gBBEngineHandle, "bb_machbox_preload_recomp");
    gBBStartGameFn = (bb_machbox_start_game_fn)dlsym(gBBEngineHandle, "bb_machbox_start_game");
    gBBTelemetryFn = (bb_machbox_get_telemetry_fn)dlsym(gBBEngineHandle, "bb_machbox_get_telemetry");
    gBBSetEffectsFn = (bb_machbox_set_live_effects_fn)dlsym(gBBEngineHandle, "bb_machbox_set_live_effects");
    gBBSendActionFn = (bb_machbox_send_action_fn)dlsym(gBBEngineHandle, "bb_machbox_send_action");
    gBBPrepareJitPoolFn = (bb_machbox_prepare_jit_pool_fn)dlsym(gBBEngineHandle, "bb_machbox_prepare_jit_pool");
    gBBLatchStaticCpuFn = (bb_machbox_latch_static_cpu_fn)dlsym(gBBEngineHandle, "bb_machbox_latch_static_cpu");
    gBBSetHdrFn = (bb_machbox_set_hdr_config_fn)dlsym(gBBEngineHandle, "bb_machbox_set_hdr_config");
    gBBSetAudioModeFn = (bb_machbox_set_audio_mode_fn)dlsym(gBBEngineHandle, "bb_machbox_set_audio_mode");
    gBBSetSwapOxFn = (bb_machbox_set_swap_ox_fn)dlsym(gBBEngineHandle, "bb_machbox_set_swap_ox");
    gBBSetVibrationCbFn = (bb_machbox_set_vibration_cb_fn)dlsym(gBBEngineHandle, "bb_machbox_set_vibration_cb");
    gBBTelemetryV5Fn = (bb_machbox_get_telemetry_v5_fn)dlsym(gBBEngineHandle, "bb_machbox_get_telemetry_v5");
    gBBSetMetalFxFiFn = (bb_machbox_set_metalfx_fi_fn)dlsym(gBBEngineHandle, "bb_machbox_set_metalfx_fi");
    gBBSetCasSharpenFn = (bb_machbox_set_cas_sharpen_fn)dlsym(gBBEngineHandle, "bb_machbox_set_cas_sharpen");
    gBBSetEffectsV5Fn = (bb_machbox_set_live_effects_v5_fn)dlsym(gBBEngineHandle, "bb_machbox_set_live_effects_v5");
    gBBSetExternalPadFn = (bb_machbox_set_external_pad_fn)dlsym(gBBEngineHandle, "bb_machbox_set_external_pad");
    gBBSetTextPromptCbFn = (bb_machbox_set_text_prompt_callback_fn)dlsym(gBBEngineHandle, "bb_machbox_set_text_prompt_callback");
    gBBSubmitTextPromptFn = (bb_machbox_submit_text_prompt_fn)dlsym(gBBEngineHandle, "bb_machbox_submit_text_prompt");

    uint32_t abiVer = abiFn ? abiFn() : 0;
    uint64_t vaBase = 0, vaSize = 0;
    int vaRc = (vaFn != NULL) ? vaFn(&vaBase, &vaSize) : BB_MACHBOX_ERR_VA_MISSING;
#if defined(__APPLE__) && TARGET_OS_IPHONE && __has_include(<os/proc.h>)
    size_t availBytes = os_proc_available_memory();
#else
    size_t availBytes = 0;
#endif
    fprintf(stderr, "[BOOT_MODE_BB] engine=%s abi=%u vaRc=%d vaBase=0x%llx vaSize=%lluMiB availMem=%zuMiB\n",
            enginePath, (unsigned)abiVer, vaRc,
            (unsigned long long)vaBase, (unsigned long long)(vaSize >> 20),
            availBytes >> 20);
    fflush(stderr);
    machbox_diag_log(MB_DIAG_INFO, "BB",
                     "engine=%s abi=%u vaRc=%d vaBase=0x%llx vaSize=%lluMiB availMem=%zuMiB",
                     enginePath, (unsigned)abiVer, vaRc,
                     (unsigned long long)vaBase, (unsigned long long)(vaSize >> 20),
                     availBytes >> 20);

    if (abiVer < 1u || abiVer > BB_MACHBOX_ABI_VERSION || vaRc != BB_MACHBOX_OK || !preloadFn || !gBBStartGameFn) {
        if (outVaFailed) *outVaFailed = (vaRc != BB_MACHBOX_OK);
        if (outErr && outErrLen) {
            snprintf(outErr, outErrLen,
                     "BB early VA/ABI check failed (abi=%u vaRc=%d vaBase=0x%llx vaSize=%lluMiB)",
                     (unsigned)abiVer, vaRc, (unsigned long long)vaBase, (unsigned long long)(vaSize >> 20));
        }
        fprintf(stderr, "[BOOT_MODE_BB] ERROR: %s\n", (outErr && outErr[0]) ? outErr : "VA/ABI check failed");
        fflush(stderr);
        machbox_diag_log(MB_DIAG_ERR, "BB", "%s", (outErr && outErr[0]) ? outErr : "VA/ABI check failed");
        MCRecordBlackboxWithTicket(home, MB_STAGE_01_TICKET_CONSUMED, &gBootTicket,
                                   (uint32_t)(availBytes >> 20), 0, false,
                                   (outErr && outErr[0]) ? outErr : "VA/ABI check failed");
        return NO;
    }

    MCRecordBlackboxWithTicket(home, MB_STAGE_02_EARLY_VA_RESERVED, &gBootTicket,
                               (uint32_t)(availBytes >> 20), 0, false, "");
    if (!MCResolveBBRecompPathC(home, &gBootTicket, recompPath, sizeof(recompPath))) {
        if (outErr && outErrLen) {
            snprintf(outErr, outErrLen, "librecomp.dylib not found");
        }
        fprintf(stderr, "[BOOT_MODE_BB] ERROR: librecomp.dylib not found\n");
        fflush(stderr);
        machbox_diag_log(MB_DIAG_ERR, "BB", "librecomp.dylib not found");
        MCRecordBlackboxWithTicket(home, MB_STAGE_02_EARLY_VA_RESERVED, &gBootTicket,
                                   (uint32_t)(availBytes >> 20), 0, false, "librecomp.dylib not found");
        return NO;
    }

    char preErr[256] = "";
    int preRc = preloadFn(recompPath, preErr, sizeof(preErr));
    fprintf(stderr, "[BB_BOOT_PROF] preload_recomp_ok=%.1fms rc=%d\n",
            MCBBBootElapsedMs(), preRc);
    fprintf(stderr, "[BOOT_MODE_BB] preload_recomp=%s rc=%d err=%s\n", recompPath, preRc, preErr);
    fflush(stderr);
    machbox_diag_log(preRc == BB_MACHBOX_OK ? MB_DIAG_INFO : MB_DIAG_ERR, "BB",
                     "preload_recomp=%s rc=%d err=%s", recompPath, preRc, preErr);
    if (preRc != BB_MACHBOX_OK) {
        if (outErr && outErrLen) {
            snprintf(outErr, outErrLen, "%s", preErr[0] ? preErr : "bb_machbox_preload_recomp failed");
        }
        MCRecordBlackboxWithTicket(home, MB_STAGE_02_EARLY_VA_RESERVED, &gBootTicket,
                                   (uint32_t)(availBytes >> 20), 0, false,
                                   (outErr && outErr[0]) ? outErr : "preload_recomp failed");
        return NO;
    }

    snprintf(gBBRecompPathBuf, sizeof(gBBRecompPathBuf), "%s", recompPath);
    MCRecordBlackboxWithTicket(home, MB_STAGE_04_ENGINE_DLOPEN_OK, &gBootTicket,
                               (uint32_t)(availBytes >> 20), 0, false, "");
    gBBLaunchReady = true;
    return YES;
}

static void MCBBPopulateLaunchConfig(const char *home) {
    if (gBootTicket.working_dir[0] == '/') {
        snprintf(gBBDataDirBuf, sizeof(gBBDataDirBuf), "%s", gBootTicket.working_dir);
    } else if (gBootTicket.working_dir[0]) {
        snprintf(gBBDataDirBuf, sizeof(gBBDataDirBuf), "%s/%s", home, gBootTicket.working_dir);
    } else {
        snprintf(gBBDataDirBuf, sizeof(gBBDataDirBuf), "%s/Documents/Games/Bloodborne", home);
    }
    if (gBootTicket.entry_path[0] == '/') {
        snprintf(gBBGameDirBuf, sizeof(gBBGameDirBuf), "%s", gBootTicket.entry_path);
    } else if (gBootTicket.entry_path[0]) {
        snprintf(gBBGameDirBuf, sizeof(gBBGameDirBuf), "%s/%s", home, gBootTicket.entry_path);
    } else {
        snprintf(gBBGameDirBuf, sizeof(gBBGameDirBuf), "%s/CUSA03173", gBBDataDirBuf);
        char ebootProbe[PATH_MAX];
        snprintf(ebootProbe, sizeof(ebootProbe), "%s/eboot.bin", gBBGameDirBuf);
        if (access(ebootProbe, R_OK) != 0) {
            snprintf(gBBGameDirBuf, sizeof(gBBGameDirBuf), "%s", gBBDataDirBuf);
        }
    }
    if (bb_fingerprint_resolve_user_dir(gBBDataDirBuf, NULL, gBBUserDirBuf, sizeof(gBBUserDirBuf)) < 0) {
        snprintf(gBBUserDirBuf, sizeof(gBBUserDirBuf), "%s/user", gBBDataDirBuf);
    }
    char xmlCand[PATH_MAX];
    snprintf(xmlCand, sizeof(xmlCand), "%s/Documents/Runners/Bloodborne/Bloodborne.xml", home);
    if (access(xmlCand, R_OK) == 0) {
        snprintf(gBBPatchesXmlBuf, sizeof(gBBPatchesXmlBuf), "%s", xmlCand);
    }

    memset(&gBBLaunchConfig, 0, sizeof(gBBLaunchConfig));
    gBBLaunchConfig.struct_size = sizeof(gBBLaunchConfig);
#if defined(__APPLE__) && TARGET_OS_IPHONE && __has_include(<os/proc.h>)
    size_t availBytes = os_proc_available_memory();
#else
    size_t availBytes = 0;
#endif
    gBBHighMemAvailable = (availBytes >= BB_MACHBOX_HIGH_MEM_AVAIL_BYTES);
    if (gBBHighMemAvailable) {
        gBBLaunchConfig.flags |= BB_MACHBOX_FLAG_HIGH_MEM_PROFILE;
    }
    BBMachBoxLoadProfile(@(gBBDataDirBuf), gBBHighMemAvailable, &gBBActiveProfile);
    if (!gBBHighMemAvailable) {
        uint64_t bbPhysBytes = 0;
        int bbPerfCores = 0;
        BOOL bbExplicit720pGranted = NO;
        BOOL bbMemGuardClamped = NO;
        BBMachBoxQueryHardwareMemoryContext(&bbPhysBytes, &bbPerfCores, NULL);
        const BOOL bbIsPad = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad);
        const BOOL bbPolicyApplied = BBMachBoxApplyExplicit720pPolicy(@(gBBDataDirBuf),
                                                                     bbPhysBytes,
                                                                     bbPerfCores,
                                                                     (uint64_t)availBytes,
                                                                     bbIsPad,
                                                                     &gBBActiveProfile,
                                                                     &bbExplicit720pGranted,
                                                                     &bbMemGuardClamped);
        if (bbPolicyApplied && !bbMemGuardClamped &&
            (bbExplicit720pGranted || gBBActiveProfile.output_height > 540u)) {
            gBBLaunchConfig.flags |= BB_MACHBOX_FLAG_HIGH_MEM_PROFILE;
        }
        fprintf(stderr,
                "[BOOT_MODE_BB] mem_policy phys_mb=%llu perf_cores=%d avail_mb=%llu is_pad=%d granted_720p=%d mem_guard_clamped=%d res=%ux%u->%ux%u flags=0x%x\n",
                (unsigned long long)(bbPhysBytes >> 20),
                bbPerfCores,
                (unsigned long long)((uint64_t)availBytes >> 20),
                bbIsPad ? 1 : 0,
                bbExplicit720pGranted ? 1 : 0,
                bbMemGuardClamped ? 1 : 0,
                gBBActiveProfile.render_width,
                gBBActiveProfile.render_height,
                gBBActiveProfile.output_width,
                gBBActiveProfile.output_height,
                gBBLaunchConfig.flags);
        fflush(stderr);
    }
    {
        const char *envHdr = getenv("BB_HDR_MODE");
        if (envHdr && envHdr[0]) {
            int hm = atoi(envHdr);
            if (hm >= 0 && hm <= 3) {
                gBBActiveProfile.hdr_mode = (uint32_t)hm;
            }
        }
    }

    gBBLaunchConfig.game_dir = gBBGameDirBuf;
    gBBLaunchConfig.data_dir = gBBDataDirBuf;
    gBBLaunchConfig.user_dir = gBBUserDirBuf;
    gBBLaunchConfig.patches_xml_path = gBBPatchesXmlBuf[0] ? gBBPatchesXmlBuf : NULL;
    gBBLaunchConfig.recomp_dylib_path = gBBRecompPathBuf;
    gBBLaunchConfig.render_width = gBBActiveProfile.render_width;
    gBBLaunchConfig.render_height = gBBActiveProfile.render_height;
    gBBLaunchConfig.output_width = gBBActiveProfile.output_width;
    gBBLaunchConfig.output_height = gBBActiveProfile.output_height;
    gBBLaunchConfig.fps_limit = (uint32_t)(gBBActiveProfile.fps_limit > 0 ? gBBActiveProfile.fps_limit : 30);
    MCStripBBPortFpsLimit(gBBDataDirBuf);
    setenv("BB_METALFX_FI", gBBActiveProfile.metalfx_fi ? "1" : "0", 0);
    setenv("BB_PATCH_LOW_PHYSICS", gBBActiveProfile.low_physics ? "1" : "0", 0);
    {
        char lodStr[16];
        snprintf(lodStr, sizeof(lodStr), "%d", (int)gBBActiveProfile.model_lod);
        setenv("BB_INITIAL_MODEL_LOD", lodStr, 0);
    }
    gBBLaunchConfig.dmem_mb = 4608;
    gBBLaunchConfig.dmem_extra_mb = 0;
    gBBLaunchConfig.touch_controls = gBBActiveProfile.touch_controls;
    gBBLaunchConfig.metal_archive = 0;
    gBBLaunchConfig.lifecycle_cb = MCBBLifecycleCallback;
    gBBLaunchConfig.lifecycle_userdata = NULL;
    gBBLaunchConfig.aspect_mode = gBBActiveProfile.aspect_mode;
    gBBLaunchConfig.show_native_fps = 0;
    gBBLaunchConfig.initial_effects_valid = 1;
    gBBLaunchConfig.initial_effects_mask = gBBActiveProfile.effects_mask;
    gBBLaunchConfig.cpu_jit_mode = (gBBActiveProfile.cpu_mode != BBProfileCpuModePureStatic) ? 1u : 0u;
    gBBLaunchConfig.hdr_mode = gBBActiveProfile.hdr_mode;
    gBBLaunchConfig.edr_current = 1.0f;
    gBBLaunchConfig.edr_potential = 1.0f;
    gBBLaunchConfig.audio_mode = gBBActiveProfile.audio_mode;
    gBBLaunchConfig.audio_route_max_ch = 2u;
    gBBLaunchConfig.swap_ox = (uint32_t)(gBBActiveProfile.swap_ox ? 1u : 0u);
    gBBLaunchConfig.vibration_cb = BBMachBoxVibrationCallback;
    gBBLaunchConfig.vibration_userdata = NULL;

    gBootGameActive = true;
    MCSaveMarkGameSessionStarted(@(gBootTicket.game_id));
    fprintf(stderr,
            "[BOOT_MODE_BB] config ready data=%s game=%s xml=%s availMem=%zuMiB flags=0x%x cpu_mode=%d\n",
            gBBDataDirBuf, gBBGameDirBuf,
            gBBPatchesXmlBuf[0] ? gBBPatchesXmlBuf : "(none)",
            availBytes >> 20, gBBLaunchConfig.flags, (int)gBBActiveProfile.cpu_mode);
    fflush(stderr);
}

extern size_t machbox_exported_rust_ffi_symbol_count(void);

int main(int argc, char *argv[]) {
    // LINE 1 PURE POSIX BOOT DISPATCHER (Zero Foundation / ObjC / heap allocation before ticket unlink)
    (void)machbox_exported_rust_ffi_symbol_count();
    gHostArgc = argc;
    gHostArgv = argv;
    const char *home = getenv("HOME");
    if (!home || !home[0]) home = ".";
#if TARGET_OS_SIMULATOR
    {
        const char *simDiag = getenv("BB_SIM_STAGE2C_DIAG");
        if (simDiag && simDiag[0] == '1') {
            gSimDiagRecWs = bb_bridge_apply_working_set_policy();
            return UIApplicationMain(argc, argv, nil, NSStringFromClass(MCAppDelegate.class));
        }
    }
#endif
    gBootMode = machbox_boot_consume_ticket(home, (uint64_t)time(NULL), &gBootTicket, &gBootTicketExpired);
    machbox_diag_log(MB_DIAG_INFO, "BOOT", "main() consumed ticket mode=%d expired=%d game=%s",
                     (int)gBootMode, (int)gBootTicketExpired, gBootTicket.game_id);
    MCRaiseNofileLimit();

    if (gBootMode == BOOT_MODE_LAUNCHER) {
        // Reserve Wine/FEX early VA and Bloodborne's 6 GiB guest VA window with PROT_NONE
        // before UIKit/ObjC allocations so same-PID launching can immediately hand clean
        // VA space to either engine without exit(0).
        MCReserveHostEarlyVA();
        MCReserveHostEarlyBBVA();
    }

    // Install staged atomic runner updates (.machbox-new) BEFORE any dlopen().
    MCMainAtomicInstallRunners(home);

    if (gBootMode == BOOT_MODE_X86) {
        // Branch C: Madeira x86_madeira cold boot — reserve early VA BEFORE Objective-C / UIKit allocations.
        // NEVER loads libMachBoxShim.dylib (strict isolation).
        // Read the fixed-base PE image before dlopen() so the early window reservation is sized
        // for the actual game instead of always ending at 0x148000000.
        if (gBootTicket.entry_path[0] && !getenv("MADEIRA_EXE_WINDOW_MB")) {
            char exeAbs[PATH_MAX];
            if (gBootTicket.entry_path[0] == '/') {
                snprintf(exeAbs, sizeof(exeAbs), "%s", gBootTicket.entry_path);
            } else {
                snprintf(exeAbs, sizeof(exeAbs), "%s/%s", home, gBootTicket.entry_path);
            }
            const uint64_t need = madeira_pe_required_window_bytes(exeAbs);
            uint32_t recMb = (uint32_t)(need >> 20);
            const char *dcEnv = getenv("MACHBOX_DENUVO_COMPAT");
            if (dcEnv && strcmp(dcEnv, "1") == 0 && recMb < 512u) {
                uint64_t avail = os_proc_available_memory();
                uint32_t dm = madeira_denuvo_recommended_window_mb(recMb > 0 ? recMb : 384u, avail);
                if (dm > recMb) recMb = dm;
            }
            if (recMb > (uint32_t)(MADEIRA_VA_MIN_WINDOW_BYTES >> 20)) {
                char mb[32];
                snprintf(mb, sizeof(mb), "%u", recMb);
                setenv("MADEIRA_EXE_WINDOW_MB", mb, 1);
                machbox_diag_log(MB_DIAG_INFO, "BOOT",
                                 "fixed-base PE window requested=%uMB exe=%s",
                                 recMb, gBootTicket.entry_path);
            }
        }
        char madeiraPath[2048];
        if (MCResolveMadeiraEnginePathC(home, madeiraPath, sizeof(madeiraPath))) {
            gMadeiraHandle = dlopen(madeiraPath, RTLD_NOW | RTLD_GLOBAL);
            if (!gMadeiraHandle) {
                const char *dlerr = dlerror();
                fprintf(stderr, "[DLOPEN-BOOT] %s failed: %s\n", madeiraPath, dlerr ? dlerr : "unknown");
                fflush(stderr);
                char exePath[2048];
                uint32_t sz = (uint32_t)sizeof(exePath);
                if (_NSGetExecutablePath(exePath, &sz) == 0) {
                    char *slash = strrchr(exePath, '/');
                    if (slash) {
                        *slash = '\0';
                        char fwPath[2048];
                        snprintf(fwPath, sizeof(fwPath), "%s/Frameworks/libMadeiraEngine.dylib", exePath);
                        if (strcmp(fwPath, madeiraPath) != 0 && access(fwPath, R_OK) == 0) {
                            gMadeiraHandle = dlopen(fwPath, RTLD_NOW | RTLD_GLOBAL);
                            if (gMadeiraHandle) {
                                fprintf(stderr, "[DLOPEN-BOOT] fallback loaded %s\n", fwPath);
                                fflush(stderr);
                            }
                        }
                    }
                }
            }
            if (gMadeiraHandle) {
                typedef int32_t (*reserve_fn_t)(uint64_t *, char *, size_t);
                reserve_fn_t reserveFn = (reserve_fn_t)dlsym(gMadeiraHandle, "machbox_madeira_reserve_early_va");
                if (reserveFn &&
                    reserveFn(&gMadeiraEarlyVABytes, gMadeiraEarlyBootErr, sizeof(gMadeiraEarlyBootErr)) == MACHBOX_MADEIRA_OK) {
                    gMadeiraEarlyVAReserved = true;
                    MCRecordBlackboxWithTicket(home, MB_STAGE_02_EARLY_VA_RESERVED, &gBootTicket,
                                               0, 0, machbox_is_jit_enabled(), "");
                } else if (gMadeiraEarlyBootErr[0] == '\0') {
                    snprintf(gMadeiraEarlyBootErr, sizeof(gMadeiraEarlyBootErr),
                             "Madeira early VA reservation failed");
                }
            } else {
                const char *de = dlerror();
                snprintf(gMadeiraEarlyBootErr, sizeof(gMadeiraEarlyBootErr),
                         "dlopen libMadeiraEngine.dylib failed: %s", de ? de : "unknown");
            }
        } else {
            snprintf(gMadeiraEarlyBootErr, sizeof(gMadeiraEarlyBootErr),
                     "libMadeiraEngine.dylib not found in Frameworks or Documents/Runners/Madeira");
        }
    }

    if (gBootMode == BOOT_MODE_BB) {
        // Strict isolation: NEVER calls MCReserveHostEarlyVA(), MCShimEnsureLoaded(), or libMadeiraEngine.
        if (!MCBBLoadEngineAndPreloadRecomp(home, NO, NULL, gBBEarlyBootErr, sizeof(gBBEarlyBootErr))) {
            gBootMode = BOOT_MODE_LAUNCHER;
        }
    }

    MCJitNetworkDiag(home);

    @autoreleasepool {
        NSLog(@"MC machbox-core v%s boot_mode=%d", machbox_core_version(), (int)gBootMode);

        if (gBootMode == BOOT_MODE_X86) {
            MCPreflightMemoryStatus memSt = MCPreflightCheckMemoryForMode(@"x86_madeira", gBootTicket.bypass_mem_guard);
            bool jitOk = machbox_is_jit_enabled();
            if (!gMadeiraEarlyVAReserved) {
                MCRecordBlackboxWithTicket(home, MB_STAGE_01_TICKET_CONSUMED, &gBootTicket,
                                           (uint32_t)memSt.availableMB, (uint32_t)(memSt.physicalGB * 1024.0),
                                           jitOk, gMadeiraEarlyBootErr);
            } else if (!jitOk) {
                gMadeiraLaunchRc = MACHBOX_MADEIRA_ERR_JIT_MISSING;
                snprintf(gMadeiraEarlyBootErr, sizeof(gMadeiraEarlyBootErr),
                         "JIT not active (CS_DEBUGGED == 0); attach StikDebug or wireless debugger.");
                MCRecordBlackboxWithTicket(home, MB_STAGE_02_EARLY_VA_RESERVED, &gBootTicket,
                                           (uint32_t)memSt.availableMB, (uint32_t)(memSt.physicalGB * 1024.0),
                                           false, gMadeiraEarlyBootErr);
            } else if (memSt.shouldWarn) {
                snprintf(gMadeiraEarlyBootErr, sizeof(gMadeiraEarlyBootErr),
                         "High-memory quota (< 3584 MB, avail %llu MB) missing; enable Increased Memory Limit or bypass once.",
                         (unsigned long long)memSt.availableMB);
                MCRecordBlackboxWithTicket(home, MB_STAGE_02_EARLY_VA_RESERVED, &gBootTicket,
                                           (uint32_t)memSt.availableMB, (uint32_t)(memSt.physicalGB * 1024.0),
                                           jitOk, gMadeiraEarlyBootErr);
            } else if (MCMadeiraIsFullRuntimeLoaded()) {
                NSString *cw = @(gBootTicket.working_dir);
                if (cw.length && ![cw hasPrefix:@"/"]) cw = [NSHomeDirectory() stringByAppendingPathComponent:cw];
                NSData *cm = [NSData dataWithContentsOfFile:[cw stringByAppendingPathComponent:@"game_manifest.json"]];
                NSDictionary *cMan = cm ? [NSJSONSerialization JSONObjectWithData:cm options:0 error:nil] : nil;
                if ([cMan isKindOfClass:NSDictionary.class]) {
                    MCCloudRegisterActiveGame(cw, cMan);
                    NSString *cSum = nil;
                    [[MCSteamCloudManager shared] executeColdBootPreLaunchSyncForGameDir:cw
                                                                                manifest:cMan
                                                                               timeoutMs:3500
                                                                              outSummary:&cSum];
                    NSLog(@"MC X86 cold-boot pre-launch Steam Cloud: %@", cSum ?: @"done");
                }
                gMadeiraShouldPresentHost = YES;
            } else {
                gMadeiraLaunchRc = MCExecuteMadeiraLaunchWithCurrentTicket(
                    &memSt, gMadeiraEarlyBootErr, sizeof(gMadeiraEarlyBootErr));
                if (gMadeiraLaunchRc == MACHBOX_MADEIRA_OK) {
                    return 0;
                }
            }
            // Fall through into clean Launcher UI window to display JIT Wizard or Madeira diagnostic alert.
            return UIApplicationMain(argc, argv, nil, NSStringFromClass(MCAppDelegate.class));
        }

        if (gBootMode == BOOT_MODE_ARM) {
            NSString *bootModeStr = @(gBootTicket.mode_str);
            if (MCIsL1L2ModeString(bootModeStr)) {
                /* Zero-JIT L1/L2 standalone runner cold boot: NEVER load libMachBoxShim or libMadeiraEngine. */
                setenv("MACHBOX_UNIFIED_HUD", "1", 1);
                MCReleaseHostEarlyVA();
                MCReleaseHostEarlyBBVA();
                NSString *gameDir = @(gBootTicket.working_dir);
                if (gameDir.length && ![gameDir hasPrefix:@"/"]) {
                    gameDir = [NSHomeDirectory() stringByAppendingPathComponent:gameDir];
                }
                NSData *manData = [NSData dataWithContentsOfFile:[gameDir stringByAppendingPathComponent:@"game_manifest.json"]];
                NSDictionary *manifest = manData ? [NSJSONSerialization JSONObjectWithData:manData options:0 error:nil] : nil;
                if (gameDir.length && [manifest isKindOfClass:NSDictionary.class]) {
                    MCCloudRegisterActiveGame(gameDir, manifest);
                    NSString *armCloudSum = nil;
                    [[MCSteamCloudManager shared] executeColdBootPreLaunchSyncForGameDir:gameDir
                                                                                manifest:manifest
                                                                               timeoutMs:3500
                                                                              outSummary:&armCloudSum];
                    NSLog(@"MC L1/L2 cold-boot pre-launch Steam Cloud: %@", armCloudSum ?: @"done");
                }
                return UIApplicationMain(argc, argv, nil, NSStringFromClass(MCAppDelegate.class));
            }
            // Branch B: ARM Native / Repack cold boot — dynamically dlopen libMachBoxShim.dylib.
            // NEVER loads libMadeiraEngine.dylib (strict isolation).
            setenv("MACHBOX_UNIFIED_HUD", "1", 1);
            MCPreflightMemoryStatus memSt = MCPreflightCheckMemoryForMode(@(gBootTicket.mode_str), gBootTicket.bypass_mem_guard);
            NSString *shimErr = nil;
            if (!MCShimEnsureLoaded(&shimErr)) {
                MCRecordBlackboxWithTicket(home, MB_STAGE_01_TICKET_CONSUMED, &gBootTicket,
                                           (uint32_t)memSt.availableMB, (uint32_t)(memSt.physicalGB * 1024.0),
                                           false, (shimErr ?: @"libMachBoxShim dlopen failed").UTF8String);
            } else {
                MCRecordBlackboxWithTicket(home, MB_STAGE_03_PREFLIGHT_PASSED, &gBootTicket,
                                           (uint32_t)memSt.availableMB, (uint32_t)(memSt.physicalGB * 1024.0),
                                           false, "");
                NSString *gameDir = @(gBootTicket.working_dir);
                if (gameDir.length && ![gameDir hasPrefix:@"/"]) {
                    gameDir = [NSHomeDirectory() stringByAppendingPathComponent:gameDir];
                }
                NSData *manData = [NSData dataWithContentsOfFile:[gameDir stringByAppendingPathComponent:@"game_manifest.json"]];
                NSDictionary *manifest = manData ? [NSJSONSerialization JSONObjectWithData:manData options:0 error:nil] : nil;
                if ([gameDir length] && [manifest isKindOfClass:NSDictionary.class]) {
                    MCCloudRegisterActiveGame(gameDir, manifest);
                    NSString *armCloudSum = nil;
                    [[MCSteamCloudManager shared] executeColdBootPreLaunchSyncForGameDir:gameDir
                                                                                manifest:manifest
                                                                               timeoutMs:3500
                                                                              outSummary:&armCloudSum];
                    NSLog(@"MC ARM cold-boot pre-launch Steam Cloud: %@", armCloudSum ?: @"done");
                    NSString *dylibPath = nil, *err = nil;
                    MCGuestMainFn entry = MCLoadAndResolveGuest(gameDir, manifest, &dylibPath, &err);
                    if (entry) {
                        NSLog(@"MC ARM cold-booting %@ (%@)", gameDir.lastPathComponent, dylibPath.lastPathComponent);
                        gMCColdBootActive = YES;
                        gMCColdBootDylibPath = [dylibPath copy];
                        gBootGameActive = true;
                        MCRecordBlackboxWithTicket(home, MB_STAGE_04_ENGINE_DLOPEN_OK, &gBootTicket,
                                                   (uint32_t)memSt.availableMB, (uint32_t)(memSt.physicalGB * 1024.0),
                                                   false, "");
                        MachBoxBootTicket savedTicket = gBootTicket;
                        uint32_t avMB = (uint32_t)memSt.availableMB;
                        uint32_t phMB = (uint32_t)(memSt.physicalGB * 1024.0);
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            MCRecordBlackboxWithTicket(home, MB_STAGE_05_FIRST_FRAME_PRESENTED, &savedTicket,
                                                       avMB, phMB, false, "");
                        });
                        MCSaveMarkGameSessionStarted([manifest[@"id"] isKindOfClass:NSString.class]
                                                         ? manifest[@"id"]
                                                         : gameDir.lastPathComponent);
                        return entry(argc, argv);
                    }
                    MCRecordBlackboxWithTicket(home, MB_STAGE_03_PREFLIGHT_PASSED, &gBootTicket,
                                               (uint32_t)memSt.availableMB, (uint32_t)(memSt.physicalGB * 1024.0),
                                               false, (err ?: @"Guest dlopen failed").UTF8String);
                    NSLog(@"MC ARM cold-boot error: %@", err);
                    _exit(1);
                } else {
                    NSString *missErr = [NSString stringWithFormat:@"Missing or invalid game_manifest.json at %@", gameDir];
                    MCRecordBlackboxWithTicket(home, MB_STAGE_03_PREFLIGHT_PASSED, &gBootTicket,
                                               (uint32_t)memSt.availableMB, (uint32_t)(memSt.physicalGB * 1024.0),
                                               false, missErr.UTF8String);
                    NSLog(@"MC ARM cold-boot error: %@", missErr);
                    _exit(1);
                }
            }
            return UIApplicationMain(argc, argv, nil, NSStringFromClass(MCAppDelegate.class));
        }

        if (gBootMode == BOOT_MODE_BB) {
            MCBBPopulateLaunchConfig(home);
            return UIApplicationMain(argc, argv, nil, NSStringFromClass(MCAppDelegate.class));
        }

        // Branch A: BOOT_MODE_LAUNCHER — Pure native UI (neither libMachBoxShim nor libMadeiraEngine loaded).
        MCBuiltinJITImportStagedPairingIfPresent();
        MCSaveDetectUncleanPreviousSessionOnBoot();
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(MCAppDelegate.class));
    }
}
