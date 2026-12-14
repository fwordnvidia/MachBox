// Nintendo Switch 2 (Joy-Con 2 / Pro 2) native CoreBluetooth transport bridge for MachBox:
// - Single Joy-Con 2 sideways & auto-paired L+R -> programmatic GCController instances (1P / 2P)
// - Tabletop Optical Mouse sensor -> relative macOS pointer / LMB / RMB / scroll wheel + overlay cursor
// - Dual-motor HD Rumble 2 forwarding from CoreHaptics / GCDeviceHaptics
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import <CoreBluetooth/CoreBluetooth.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#import "AppKit_NS2Controller.h"
#include "NS2Transport.h"

#define EXPORT __attribute__((visibility("default")))

extern GCController *ShimCreateProgrammaticGCController(NSString *vendorName, NSString *productCategory, NSInteger playerIndex);
extern void ShimSetProgrammaticGCControllerMeta(GCController *gc, NSString *vendorName, NSString *productCategory, NSInteger playerIndex);
extern void ShimSetProgrammaticGCControllerConnected(GCController *gc, BOOL connected);
extern void ShimDispatchProgrammaticButton(GCController *gc, GCControllerButtonInput *btn, float value);
extern void ShimDispatchProgrammaticPad(GCController *gc, GCControllerDirectionPad *pad, float x, float y);
extern void ShimZeroProgrammaticController(GCController *gc);
extern void ShimInjectRelativePointerEvent(CGFloat dxPts, CGFloat dyPts, int action, CGFloat scrollDeltaY, CGPoint *outUIKitPoint);
extern void ShimOverlayShowOpticalCursorAt(CGPoint uikitPt, BOOL visible);

EXPORT NSString *const ShimNS2StatusDidChangeNotification = @"ShimNS2StatusDidChangeNotification";

static NSString *const kNS2EnabledKey = @"MCNS2BLEEnabled";
static NSString *const kNS2BondHostKey = @"MCNS2BondHostAddress";
static NSString *const kNS2MouseKey = @"MCNS2OpticalMouseEnabled";
static NSString *const kNS2SwapABXYKey = @"MCNS2SwapABXY";
static NSString *const kNS2SplitKey = @"MCNS2SplitPlayers";

static BOOL gNS2Started = NO;
static BOOL gNS2SuspendedInBg = NO;
static BOOL gNS2PreviewOverrideDisabled = NO;
static BOOL gNS2ObsRegistered = NO;
static uint64_t gNS2LastAutoRescanMs = 0;
static ns2_status gNS2LastStatus = NS2_STATUS_IDLE;
static ns2_kind gNS2LastKind = NS2_KIND_NONE;
static ns2_kind gNS2Player2Kind = NS2_KIND_NONE;
static NSString *gNS2LastStatusMessage = nil;

static GCController *gNS2Controllers[2] = {nil, nil};
static BOOL gNS2ControllerConnected[2] = {NO, NO};
static ns2_state gNS2LatestStates[2];
static BOOL gNS2HasState[2] = {NO, NO};

static dispatch_source_t gNS2MouseTimer = nil;
static int gNS2ActiveMouseSide = -1; // -1 = none, 0 = left, 1 = right
static BOOL gNS2MouseHasPrev = NO;
static int16_t gNS2MousePrevX = 0;
static int16_t gNS2MousePrevY = 0;
static BOOL gNS2MouseLeftDown = NO;
static BOOL gNS2MouseRightDown = NO;

static BOOL ShimNS2PreviewActive(void) {
    const char *env = getenv("MC_PREVIEW_NS2_CONNECTED");
    return (env && env[0] == '1') && !gNS2PreviewOverrideDisabled;
}

static BOOL ShimNS2IsZh(void) {
    NSString *mode = [[NSUserDefaults.standardUserDefaults stringForKey:@"MCAppLanguage"] lowercaseString];
    if ([mode isEqualToString:@"en"]) return NO;
    if ([mode isEqualToString:@"zh"]) return YES;
    NSString *pref = NSLocale.preferredLanguages.firstObject.lowercaseString ?: @"en";
    return [pref hasPrefix:@"zh"];
}

static NSString *ShimNS2Loc(NSString *zh, NSString *en) {
    return ShimNS2IsZh() ? zh : en;
}

static NSString *ShimNS2VendorForKind(ns2_kind k) {
    switch (k) {
        case NS2_KIND_PRO: return @"Nintendo Switch 2 Pro Controller";
        case NS2_KIND_JOYCON_L: return @"Joy-Con 2 (L)";
        case NS2_KIND_JOYCON_R: return @"Joy-Con 2 (R)";
        case NS2_KIND_JOYCON_PAIR:
        default: return @"Joy-Con 2 (L+R)";
    }
}

static NSString *ShimNS2CategoryForKind(ns2_kind k) {
    switch (k) {
        case NS2_KIND_PRO: return @"Nintendo Switch Pro Controller";
        case NS2_KIND_JOYCON_L:
        case NS2_KIND_JOYCON_R: return @"Nintendo Switch Joy-Con (Sideways)";
        case NS2_KIND_JOYCON_PAIR:
        default: return @"Nintendo Switch Joy-Con (L/R)";
    }
}

static void ShimNS2PostChanged(void) {
    dispatch_block_t blk = ^{
        [NSNotificationCenter.defaultCenter postNotificationName:ShimNS2StatusDidChangeNotification object:nil];
    };
    if (NSThread.isMainThread) blk();
    else dispatch_async(dispatch_get_main_queue(), blk);
}

static void ShimNS2EnsureControllerForSlot(int slot, ns2_kind kind, BOOL connected) {
    if (slot < 0 || slot > 1) return;
    if (!gNS2Controllers[slot]) {
        gNS2Controllers[slot] = ShimCreateProgrammaticGCController(
            ShimNS2VendorForKind(kind),
            ShimNS2CategoryForKind(kind),
            slot
        );
    } else if (kind != NS2_KIND_NONE) {
        ShimSetProgrammaticGCControllerMeta(
            gNS2Controllers[slot],
            ShimNS2VendorForKind(kind),
            ShimNS2CategoryForKind(kind),
            slot
        );
    }
    if (gNS2ControllerConnected[slot] != connected) {
        gNS2ControllerConnected[slot] = connected;
        ShimSetProgrammaticGCControllerConnected(gNS2Controllers[slot], connected);
    }
}

static void ShimNS2ReleaseMouseButtonsIfNeeded(void) {
    if (gNS2MouseLeftDown) {
        gNS2MouseLeftDown = NO;
        ShimInjectRelativePointerEvent(0, 0, 2, 0, NULL);
    }
    if (gNS2MouseRightDown) {
        gNS2MouseRightDown = NO;
        ShimInjectRelativePointerEvent(0, 0, 4, 0, NULL);
    }
}

static void ShimNS2ApplyStateToSlot(int slot, ns2_kind kind, const ns2_state *rawIn) {
    if (slot < 0 || slot > 1 || !rawIn || !gNS2ControllerConnected[slot] || !gNS2Controllers[slot]) return;
    GCController *gc = gNS2Controllers[slot];
    GCExtendedGamepad *gp = gc.extendedGamepad;
    if (!gp) return;

    ns2_state st = *rawIn;
    BOOL singleJoyCon = (kind == NS2_KIND_JOYCON_L || kind == NS2_KIND_JOYCON_R);
    BOOL mouseMaskLeft = (gNS2ActiveMouseSide == 0 && (kind == NS2_KIND_JOYCON_PAIR || kind == NS2_KIND_JOYCON_L));
    BOOL mouseMaskRight = (gNS2ActiveMouseSide == 1 && (kind == NS2_KIND_JOYCON_PAIR || kind == NS2_KIND_JOYCON_R));

    if (singleJoyCon && !mouseMaskLeft && !mouseMaskRight) {
        ns2_joycon_raw_to_sideways(kind, &st);
    } else if (mouseMaskLeft || mouseMaskRight) {
        if (mouseMaskRight) {
            st.buttons &= ~((1ULL << 7) | (1ULL << 9)); // R / ZR belong to mouse clicks
            st.rx = 0;
            st.ry = 0;
        }
        if (mouseMaskLeft) {
            st.buttons &= ~((1ULL << 6) | (1ULL << 8)); // L / ZL belong to mouse clicks
            st.lx = 0;
            st.ly = 0;
        }
    }

    uint64_t b = st.buttons;
    BOOL swapABXY = ShimNS2IsSwapABXYEnabled();
    BOOL nA = (b >> 0) & 1ULL;
    BOOL nB = (b >> 1) & 1ULL;
    BOOL nX = (b >> 2) & 1ULL;
    BOOL nY = (b >> 3) & 1ULL;

    ShimDispatchProgrammaticButton(gc, gp.buttonA, (swapABXY ? nB : nA) ? 1.0f : 0.0f);
    ShimDispatchProgrammaticButton(gc, gp.buttonB, (swapABXY ? nA : nB) ? 1.0f : 0.0f);
    ShimDispatchProgrammaticButton(gc, gp.buttonX, (swapABXY ? nY : nX) ? 1.0f : 0.0f);
    ShimDispatchProgrammaticButton(gc, gp.buttonY, (swapABXY ? nX : nY) ? 1.0f : 0.0f);

    if (gp.leftThumbstickButton) ShimDispatchProgrammaticButton(gc, gp.leftThumbstickButton, ((b >> 4) & 1ULL) ? 1.0f : 0.0f);
    if (gp.rightThumbstickButton) ShimDispatchProgrammaticButton(gc, gp.rightThumbstickButton, ((b >> 5) & 1ULL) ? 1.0f : 0.0f);
    ShimDispatchProgrammaticButton(gc, gp.leftShoulder, ((b >> 6) & 1ULL) ? 1.0f : 0.0f);
    ShimDispatchProgrammaticButton(gc, gp.rightShoulder, ((b >> 7) & 1ULL) ? 1.0f : 0.0f);
    ShimDispatchProgrammaticButton(gc, gp.leftTrigger, ((b >> 8) & 1ULL) ? 1.0f : 0.0f);
    ShimDispatchProgrammaticButton(gc, gp.rightTrigger, ((b >> 9) & 1ULL) ? 1.0f : 0.0f);
    ShimDispatchProgrammaticButton(gc, gp.buttonMenu, ((b >> 10) & 1ULL) ? 1.0f : 0.0f);
    if (gp.buttonOptions) ShimDispatchProgrammaticButton(gc, gp.buttonOptions, ((b >> 11) & 1ULL) ? 1.0f : 0.0f);

    float dpx = (((b >> 14) & 1ULL) ? 1.0f : 0.0f) - (((b >> 12) & 1ULL) ? 1.0f : 0.0f);
    float dpy = (((b >> 13) & 1ULL) ? 1.0f : 0.0f) - (((b >> 15) & 1ULL) ? 1.0f : 0.0f);
    ShimDispatchProgrammaticPad(gc, gp.dpad, dpx, dpy);

    float inv = 1.0f / (float)NS2_STICK_MAX;
    float lx = fminf(1.0f, fmaxf(-1.0f, (float)st.lx * inv));
    float ly = fminf(1.0f, fmaxf(-1.0f, (float)st.ly * inv));
    float rx = fminf(1.0f, fmaxf(-1.0f, (float)st.rx * inv));
    float ry = fminf(1.0f, fmaxf(-1.0f, (float)st.ry * inv));
    ShimDispatchProgrammaticPad(gc, gp.leftThumbstick, lx, ly);
    ShimDispatchProgrammaticPad(gc, gp.rightThumbstick, rx, ry);
}

static void ShimNS2OpticalMouseTick(void) {
    if (!ShimNS2IsOpticalMouseEnabled() || !gNS2Started || gNS2LastStatus != NS2_STATUS_READY) {
        if (gNS2ActiveMouseSide != -1) {
            gNS2ActiveMouseSide = -1;
            gNS2MouseHasPrev = NO;
            ShimNS2ReleaseMouseButtonsIfNeeded();
            ShimOverlayShowOpticalCursorAt(CGPointZero, NO);
        }
        return;
    }

    ns2_mouse mr = {0}, ml = {0};
    ns2_get_mouse_side(1, &mr);
    ns2_get_mouse_side(0, &ml);

    int side = -1;
    ns2_mouse active = {0};
    if (mr.known && mr.distance <= 2) {
        side = 1;
        active = mr;
    } else if (ml.known && ml.distance <= 2) {
        side = 0;
        active = ml;
    }

    if (side < 0) {
        if (gNS2ActiveMouseSide != -1) {
            gNS2ActiveMouseSide = -1;
            gNS2MouseHasPrev = NO;
            ShimNS2ReleaseMouseButtonsIfNeeded();
            ShimOverlayShowOpticalCursorAt(CGPointZero, NO);
            if (gNS2HasState[0]) ShimNS2ApplyStateToSlot(0, gNS2LastKind, &gNS2LatestStates[0]);
            if (gNS2HasState[1]) ShimNS2ApplyStateToSlot(1, gNS2Player2Kind, &gNS2LatestStates[1]);
            ShimNS2PostChanged();
        }
        return;
    }

    BOOL sideChanged = (gNS2ActiveMouseSide != side);
    if (sideChanged) {
        gNS2ActiveMouseSide = side;
        gNS2MouseHasPrev = NO;
        ShimNS2ReleaseMouseButtonsIfNeeded();
        ShimNS2PostChanged();
    }

    CGFloat dxPts = 0.0;
    CGFloat dyPts = 0.0;
    if (gNS2MouseHasPrev) {
        int16_t dxRaw = (int16_t)((uint16_t)active.x - (uint16_t)gNS2MousePrevX);
        int16_t dyRaw = (int16_t)((uint16_t)active.y - (uint16_t)gNS2MousePrevY);
        if (abs(dxRaw) <= 2000 && abs(dyRaw) <= 2000) {
            const CGFloat kSens = 0.45;
            dxPts = (CGFloat)dxRaw * kSens;
            dyPts = (CGFloat)dyRaw * kSens;
        }
    }
    gNS2MousePrevX = active.x;
    gNS2MousePrevY = active.y;
    gNS2MouseHasPrev = YES;

    if (fabs(dxPts) >= 0.05 || fabs(dyPts) >= 0.05 || sideChanged) {
        CGPoint uiPt = CGPointZero;
        ShimInjectRelativePointerEvent(dxPts, dyPts, 0, 0.0, &uiPt);
        ShimOverlayShowOpticalCursorAt(uiPt, YES);
    }

    const ns2_state *srcState = NULL;
    if (gNS2HasState[1] && ((side == 1 && gNS2Player2Kind == NS2_KIND_JOYCON_R) || (side == 0 && gNS2Player2Kind == NS2_KIND_JOYCON_L))) {
        srcState = &gNS2LatestStates[1];
    } else if (gNS2HasState[0]) {
        srcState = &gNS2LatestStates[0];
    }

    if (srcState) {
        uint64_t b = srcState->buttons;
        BOOL wantLmb = (side == 1) ? (((b >> 7) & 1ULL) != 0) : (((b >> 6) & 1ULL) != 0);   // R or L
        BOOL wantRmb = (side == 1) ? (((b >> 9) & 1ULL) != 0) : (((b >> 8) & 1ULL) != 0);   // ZR or ZL
        if (wantLmb != gNS2MouseLeftDown) {
            gNS2MouseLeftDown = wantLmb;
            ShimInjectRelativePointerEvent(0, 0, wantLmb ? 1 : 2, 0, NULL);
        }
        if (wantRmb != gNS2MouseRightDown) {
            gNS2MouseRightDown = wantRmb;
            ShimInjectRelativePointerEvent(0, 0, wantRmb ? 3 : 4, 0, NULL);
        }
        int32_t stickY = (side == 1) ? srcState->ry : srcState->ly;
        if (abs(stickY) > 5500) {
            CGFloat scrollY = ((CGFloat)stickY / (CGFloat)NS2_STICK_MAX) * 5.0;
            ShimInjectRelativePointerEvent(0, 0, 5, scrollY, NULL);
        }
    }
}

static BOOL ShimNS2ShouldRunMouseTimer(void) {
    return ShimNS2IsOpticalMouseEnabled() &&
           gNS2Started &&
           gNS2LastStatus == NS2_STATUS_READY &&
           gNS2LastKind != NS2_KIND_PRO;
}

static void ShimNS2SetMouseTimerRunning(BOOL run) {
    if (run) {
        if (!gNS2MouseTimer) {
            gNS2MouseTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
            dispatch_source_set_timer(gNS2MouseTimer, dispatch_time(DISPATCH_TIME_NOW, 0), 8ULL * NSEC_PER_MSEC, 2ULL * NSEC_PER_MSEC);
            dispatch_source_set_event_handler(gNS2MouseTimer, ^{
                ShimNS2OpticalMouseTick();
            });
            dispatch_resume(gNS2MouseTimer);
        }
    } else if (gNS2MouseTimer) {
        dispatch_source_cancel(gNS2MouseTimer);
        gNS2MouseTimer = nil;
        BOOL wasMouseActive = (gNS2ActiveMouseSide != -1);
        gNS2ActiveMouseSide = -1;
        gNS2MouseHasPrev = NO;
        ShimNS2ReleaseMouseButtonsIfNeeded();
        ShimOverlayShowOpticalCursorAt(CGPointZero, NO);
        if (wasMouseActive) {
            if (gNS2HasState[0]) ShimNS2ApplyStateToSlot(0, gNS2LastKind, &gNS2LatestStates[0]);
            if (gNS2HasState[1]) ShimNS2ApplyStateToSlot(1, gNS2Player2Kind, &gNS2LatestStates[1]);
        }
    }
}

static void OnNS2State(const ns2_state *state, void *context) {
    (void)context;
    if (!state) return;
    ns2_state copy = *state;
    ns2_kind k = ns2_get_output_kind();
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gNS2Started && !ShimNS2PreviewActive()) return;
        ns2_kind effKind = (k != NS2_KIND_NONE) ? k : gNS2LastKind;
        if (effKind != gNS2LastKind && effKind != NS2_KIND_NONE) {
            gNS2LastKind = effKind;
            ShimNS2EnsureControllerForSlot(0, effKind, gNS2ControllerConnected[0]);
            ShimNS2SetMouseTimerRunning(ShimNS2ShouldRunMouseTimer());
            ShimNS2PostChanged();
        }
        gNS2LatestStates[0] = copy;
        gNS2HasState[0] = YES;
        ShimNS2ApplyStateToSlot(0, effKind, &copy);
    });
}

static void OnNS2PlayerState(int player, ns2_kind kind, const ns2_state *state, void *context) {
    (void)context;
    if (player != 1) return;
    BOOL hasState = (state != NULL);
    ns2_state copy = hasState ? *state : (ns2_state){0};
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gNS2Started) return;
        if (!hasState) {
            gNS2HasState[1] = NO;
            gNS2Player2Kind = NS2_KIND_NONE;
            ShimNS2EnsureControllerForSlot(1, NS2_KIND_NONE, NO);
            ShimNS2PostChanged();
            return;
        }
        gNS2Player2Kind = kind;
        gNS2LatestStates[1] = copy;
        gNS2HasState[1] = YES;
        ShimNS2EnsureControllerForSlot(1, kind, YES);
        ShimNS2ApplyStateToSlot(1, kind, &copy);
    });
}

static void OnNS2Motion(const ns2_motion *motion, void *context) {
    (void)motion;
    (void)context;
    // IMU report05 stream stays enabled so optical mouse packets arrive on the same report05 channel.
}

static void OnNS2Status(ns2_status status, const char *message, void *context) {
    (void)context;
    NSString *msg = message ? [NSString stringWithUTF8String:message] : @"";
    ns2_kind k = ns2_get_output_kind();
    dispatch_async(dispatch_get_main_queue(), ^{
        gNS2LastStatus = status;
        gNS2LastStatusMessage = msg;
        if (k != NS2_KIND_NONE) gNS2LastKind = k;

        if (status == NS2_STATUS_READY) {
            ns2_kind useK = (gNS2LastKind != NS2_KIND_NONE) ? gNS2LastKind : NS2_KIND_JOYCON_PAIR;
            ShimNS2EnsureControllerForSlot(0, useK, YES);
            ShimNS2SetMouseTimerRunning(ShimNS2ShouldRunMouseTimer());
        } else if (status == NS2_STATUS_DISCONNECTED || status == NS2_STATUS_STOPPED || status == NS2_STATUS_UNAVAILABLE || status == NS2_STATUS_PAUSED) {
            ShimNS2SetMouseTimerRunning(NO);
            if (status != NS2_STATUS_PAUSED) {
                gNS2HasState[0] = NO;
                gNS2HasState[1] = NO;
                ShimNS2EnsureControllerForSlot(0, gNS2LastKind, NO);
                ShimNS2EnsureControllerForSlot(1, gNS2Player2Kind, NO);
            }
        }
        ShimNS2PostChanged();
    });
}

static NSString *ShimNS2SeededBondHostFromDisk(void) {
    NSArray<NSString *> *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if (!docs.count) return nil;
    NSString *seedPath = [docs.firstObject stringByAppendingPathComponent:@".mc_ns2_bond_host"];
    NSString *raw = [NSString stringWithContentsOfFile:seedPath encoding:NSUTF8StringEncoding error:nil];
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!trimmed.length) return nil;
    uint8_t le[6] = {0};
    if (!ns2_parse_bt_address(trimmed.UTF8String, le)) return nil;
    return [NSString stringWithFormat:@"%02x:%02x:%02x:%02x:%02x:%02x",
            le[5], le[4], le[3], le[2], le[1], le[0]];
}

static NSString *ShimNS2ResolveSavedOrSeededBondHost(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *saved = [[ud stringForKey:kNS2BondHostKey] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (saved.length) return saved;
    NSString *seeded = ShimNS2SeededBondHostFromDisk();
    if (seeded.length) {
        [ud setObject:seeded forKey:kNS2BondHostKey];
        [ud synchronize];
        return seeded;
    }
    return @"";
}

static void ShimNS2ApplySavedBondHost(void) {
    NSString *trimmed = ShimNS2ResolveSavedOrSeededBondHost();
    uint8_t le[6] = {0};
    if (trimmed.length && ns2_parse_bt_address(trimmed.UTF8String, le)) {
        ns2_set_bond_host(le);
    } else {
        ns2_set_bond_host(NULL);
    }
}

static void ShimNS2StartSession(void);

static void ShimNS2RegisterLifecycleObservers(void) {
    if (gNS2ObsRegistered) return;
    gNS2ObsRegistered = YES;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) {
        if (!gNS2Started) return;
        ShimNS2SetMouseTimerRunning(NO);
        ns2_stop_rumble();
        if (ns2_suspend()) {
            gNS2SuspendedInBg = YES;
            return;
        }
        gNS2SuspendedInBg = NO;
        ns2_shutdown("app_background", 120);
        gNS2Started = NO;
        gNS2HasState[0] = NO;
        gNS2HasState[1] = NO;
        ShimNS2EnsureControllerForSlot(0, gNS2LastKind, NO);
        ShimNS2EnsureControllerForSlot(1, gNS2Player2Kind, NO);
        gNS2LastStatus = NS2_STATUS_IDLE;
        ShimNS2PostChanged();
    }];
    void (^resumeOrAutoScan)(NSNotification *) = ^(__unused NSNotification *n) {
        if (!ShimNS2IsEnabled()) return;
        if (!gNS2Started) {
            gNS2SuspendedInBg = NO;
            ShimNS2StartSession();
            return;
        }
        if (gNS2SuspendedInBg) {
            gNS2SuspendedInBg = NO;
            if (ns2_resume()) {
                return;
            }
        }
        if (!ShimNS2IsConnected() &&
            (gNS2LastStatus == NS2_STATUS_SCAN_FINISHED ||
             gNS2LastStatus == NS2_STATUS_DISCONNECTED ||
             gNS2LastStatus == NS2_STATUS_STOPPED ||
             gNS2LastStatus == NS2_STATUS_ERROR ||
             gNS2LastStatus == NS2_STATUS_PAUSED ||
             gNS2LastStatus == NS2_STATUS_CONNECTING ||
             gNS2LastStatus == NS2_STATUS_IDLE)) {
            uint64_t nowMs = (uint64_t)(CFAbsoluteTimeGetCurrent() * 1000.0);
            BOOL forceAfterResume = (gNS2LastStatus == NS2_STATUS_PAUSED || gNS2LastStatus == NS2_STATUS_DISCONNECTED);
            if (forceAfterResume || nowMs >= gNS2LastAutoRescanMs + 3000ull) {
                gNS2LastAutoRescanMs = nowMs;
                if (ns2_rescan()) {
                    gNS2LastStatus = NS2_STATUS_SCANNING;
                    ShimNS2PostChanged();
                }
            }
        }
    };
    [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:resumeOrAutoScan];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:resumeOrAutoScan];
}

static void ShimNS2StartSession(void) {
    ShimNS2RegisterLifecycleObservers();
    if (ShimNS2PreviewActive()) {
        gNS2LastKind = NS2_KIND_JOYCON_PAIR;
        gNS2LastStatus = NS2_STATUS_READY;
        ShimNS2EnsureControllerForSlot(0, NS2_KIND_JOYCON_PAIR, YES);
        ShimNS2PostChanged();
        return;
    }
    if (gNS2Started) return;
    gNS2Started = YES;
    gNS2LastAutoRescanMs = (uint64_t)(CFAbsoluteTimeGetCurrent() * 1000.0);
    ShimNS2ApplySavedBondHost();
    ns2_set_joycon_raw(1);
    ns2_set_joycon_split(ShimNS2IsSplitPlayersEnabled() ? 1 : 0);
    ns2_set_player_callback(OnNS2PlayerState);
    gNS2LastStatus = NS2_STATUS_SCANNING;
    int ok = ns2_start_with_motion(OnNS2State, OnNS2Status, OnNS2Motion, NULL);
    if (!ok) {
        NSLog(@"SHIM NS2BLE ns2_start_with_motion returned 0");
    }
    ShimNS2PostChanged();
}

static void ShimNS2StopSession(void) {
    ShimNS2SetMouseTimerRunning(NO);
    gNS2HasState[0] = NO;
    gNS2HasState[1] = NO;
    ShimNS2EnsureControllerForSlot(0, gNS2LastKind, NO);
    ShimNS2EnsureControllerForSlot(1, gNS2Player2Kind, NO);
    if (gNS2Started) {
        gNS2Started = NO;
        gNS2SuspendedInBg = NO;
        ns2_stop_rumble();
        ns2_shutdown("user_disabled", 180);
    }
    gNS2LastStatus = NS2_STATUS_STOPPED;
    ShimNS2PostChanged();
}

EXPORT void ShimNS2BootIfEnabled(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ ShimNS2BootIfEnabled(); });
        return;
    }
    if (!ShimNS2IsEnabled()) return;
    // Defer CoreBluetooth initialization until user explicitly enables/scans in Input Overlay;
    // once authorized, auto-boot Switch 2 controller transport on future launches.
    if (!ShimNS2PreviewActive() && CBManager.authorization != CBManagerAuthorizationAllowedAlways) {
        return;
    }
    ShimNS2StartSession();
}

EXPORT BOOL ShimNS2IsEnabled(void) {
    if (ShimNS2PreviewActive()) return YES;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([ud objectForKey:kNS2EnabledKey] == nil) return YES;
    return [ud boolForKey:kNS2EnabledKey];
}

EXPORT NSString *ShimNS2BondHostAddress(void) {
    NSString *raw = ShimNS2ResolveSavedOrSeededBondHost();
    return raw.length ? raw : @"";
}

EXPORT BOOL ShimNS2SetBondHostAddress(NSString *macOrEmpty) {
    NSString *trimmed = [macOrEmpty isKindOfClass:NSString.class]
        ? [macOrEmpty stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
        : @"";
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if (!trimmed.length) {
        [ud removeObjectForKey:kNS2BondHostKey];
        [ud synchronize];
        ns2_set_bond_host(NULL);
        dispatch_block_t post = ^{ ShimNS2PostChanged(); };
        if (NSThread.isMainThread) post(); else dispatch_async(dispatch_get_main_queue(), post);
        return YES;
    }
    uint8_t le[6] = {0};
    if (!ns2_parse_bt_address(trimmed.UTF8String, le)) {
        return NO;
    }
    NSString *normalized = [NSString stringWithFormat:@"%02x:%02x:%02x:%02x:%02x:%02x",
                            le[5], le[4], le[3], le[2], le[1], le[0]];
    [ud setObject:normalized forKey:kNS2BondHostKey];
    [ud synchronize];
    ns2_set_bond_host(le);
    dispatch_block_t rescanAndPost = ^{
        if (gNS2Started && !ShimNS2IsConnected()) {
            if (ns2_rescan()) {
                gNS2LastStatus = NS2_STATUS_SCANNING;
            }
        }
        ShimNS2PostChanged();
    };
    if (NSThread.isMainThread) rescanAndPost(); else dispatch_async(dispatch_get_main_queue(), rescanAndPost);
    return YES;
}

EXPORT void ShimNS2SetEnabled(BOOL enabled) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ ShimNS2SetEnabled(enabled); });
        return;
    }
    const char *env = getenv("MC_PREVIEW_NS2_CONNECTED");
    if (env && env[0] == '1') {
        gNS2PreviewOverrideDisabled = !enabled;
    }
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setBool:enabled forKey:kNS2EnabledKey];
    [ud synchronize];
    if (enabled) ShimNS2StartSession();
    else ShimNS2StopSession();
}

EXPORT BOOL ShimNS2IsConnected(void) {
    if (ShimNS2PreviewActive()) return YES;
    if (!gNS2Started) return NO;
    return (gNS2LastStatus == NS2_STATUS_READY) || gNS2ControllerConnected[0] || gNS2ControllerConnected[1];
}

EXPORT void ShimNS2ScanNow(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ ShimNS2ScanNow(); });
        return;
    }
    if (!ShimNS2IsEnabled()) {
        ShimNS2SetEnabled(YES);
        return;
    }
    if (ShimNS2PreviewActive()) {
        ShimNS2StartSession();
        return;
    }
    if (!gNS2Started) {
        ShimNS2StartSession();
        return;
    }
    int res = ns2_rescan();
    if (res) gNS2LastStatus = NS2_STATUS_SCANNING;
    ShimNS2PostChanged();
}

EXPORT BOOL ShimNS2IsOpticalMouseEnabled(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([ud objectForKey:kNS2MouseKey] == nil) return YES;
    return [ud boolForKey:kNS2MouseKey];
}

EXPORT void ShimNS2SetOpticalMouseEnabled(BOOL enabled) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ ShimNS2SetOpticalMouseEnabled(enabled); });
        return;
    }
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setBool:enabled forKey:kNS2MouseKey];
    [ud synchronize];
    ShimNS2SetMouseTimerRunning(ShimNS2ShouldRunMouseTimer());
    if (!enabled && gNS2ActiveMouseSide != -1) {
        gNS2ActiveMouseSide = -1;
        gNS2MouseHasPrev = NO;
        ShimNS2ReleaseMouseButtonsIfNeeded();
        ShimOverlayShowOpticalCursorAt(CGPointZero, NO);
        if (gNS2HasState[0]) ShimNS2ApplyStateToSlot(0, gNS2LastKind, &gNS2LatestStates[0]);
        if (gNS2HasState[1]) ShimNS2ApplyStateToSlot(1, gNS2Player2Kind, &gNS2LatestStates[1]);
    }
    ShimNS2PostChanged();
}

EXPORT BOOL ShimNS2IsSwapABXYEnabled(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([ud objectForKey:kNS2SwapABXYKey] == nil) return YES;
    return [ud boolForKey:kNS2SwapABXYKey];
}

EXPORT void ShimNS2SetSwapABXYEnabled(BOOL swapABXY) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setBool:swapABXY forKey:kNS2SwapABXYKey];
    [ud synchronize];
    ShimNS2PostChanged();
}

EXPORT BOOL ShimNS2IsSplitPlayersEnabled(void) {
    return [NSUserDefaults.standardUserDefaults boolForKey:kNS2SplitKey];
}

EXPORT void ShimNS2SetSplitPlayersEnabled(BOOL splitPlayers) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setBool:splitPlayers forKey:kNS2SplitKey];
    [ud synchronize];
    if (gNS2Started) {
        ns2_set_joycon_split(splitPlayers ? 1 : 0);
    }
    ShimNS2PostChanged();
}

EXPORT NSString *ShimNS2StatusSummary(void) {
    if (!ShimNS2IsEnabled()) {
        return ShimNS2Loc(@"未启用（开启开关或按“扫描配对”后长按手柄 SYNC）", @"Disabled (enable or tap Pair, then hold SYNC)");
    }
    if (ShimNS2PreviewActive()) {
        if (ShimNS2IsSplitPlayersEnabled()) {
            return ShimNS2Loc(@"已连接 · Joy-Con 2 双人横握 (1P + 2P) · 电量 90% · 桌面光学鼠就绪",
                              @"Connected · Joy-Con 2 Split 2P · 90% · Optical Mouse Ready");
        }
        return ShimNS2Loc(@"已连接 · Joy-Con 2 (L+R 自动拼对 · 1P) · 电量 90% · 桌面光学鼠就绪",
                          @"Connected · Joy-Con 2 (L+R Paired · 1P) · 90% · Optical Mouse Ready");
    }
    ns2_info info = {0};
    if (gNS2Started) ns2_get_info(&info);
    ns2_kind k = gNS2Started ? ns2_get_output_kind() : gNS2LastKind;
    if (k == NS2_KIND_NONE) k = gNS2LastKind;

    if (ShimNS2IsConnected()) {
        NSString *bat = @"";
        if (info.battery_level_known) {
            bat = [NSString stringWithFormat:@" · %d%%", (int)((info.battery_level + 1) * 10)];
        }
        NSString *mouseTag = (gNS2ActiveMouseSide >= 0)
            ? ShimNS2Loc(@" · 桌面光学鼠标激活", @" · Optical Mouse Active")
            : (ShimNS2IsOpticalMouseEnabled()
                ? ShimNS2Loc(@" · 贴桌自动鼠标", @" · Auto Mouse Ready")
                : @"");
        NSString *splitTag = gNS2ControllerConnected[1]
            ? ShimNS2Loc(@" (双人 1P+2P)", @" (2P Split)")
            : @"";
        return [NSString stringWithFormat:@"%@ · %@%@%@%@",
                ShimNS2Loc(@"已连接", @"Connected"),
                ShimNS2VendorForKind(k),
                splitTag, bat, mouseTag];
    }

    BOOL hasBond = ShimNS2BondHostAddress().length > 0;
    switch (gNS2LastStatus) {
        case NS2_STATUS_SCANNING:
            if ([gNS2LastStatusMessage containsString:@"looking for the console"]) {
                return ShimNS2Loc(@"检测到手柄正在唤醒原主机，请长按导轨侧 SYNC 键直到灯光循环闪烁",
                                  @"Controller waking previous console; hold SYNC on rail until lights sweep");
            }
            if (hasBond) {
                return ShimNS2Loc(@"已开启本机配对记忆：唤醒已配对手柄（按任意键直连），或长按新设备 SYNC 绑定",
                                  @"Host bond active: press any button on paired controller, or hold SYNC on a new one");
            }
            return ShimNS2Loc(@"正在自动检测 Switch 2 手柄… 请长按 Joy-Con 2 / Pro 2 导轨侧 SYNC 键",
                              @"Auto-scanning Switch 2 BLE… Hold SYNC on Joy-Con 2 rail / Pro 2");
        case NS2_STATUS_CONNECTING:
            return ShimNS2Loc(@"已发现手柄，正在建立 BLE 连接…",
                              @"Controller found, opening BLE link…");
        case NS2_STATUS_INITIALIZING:
            return ShimNS2Loc(@"BLE 已连通，正在握手与校准摇杆…",
                              @"BLE connected, handshaking & calibrating…");
        case NS2_STATUS_UNAVAILABLE:
            return ShimNS2Loc(@"蓝牙不可用或未授予权限（请在 iOS 设置中允许 MachBox 使用蓝牙）",
                              @"Bluetooth unavailable/unauthorized (enable Bluetooth in iOS Settings)");
        case NS2_STATUS_ERROR:
            return gNS2LastStatusMessage.length
                ? [NSString stringWithFormat:@"%@: %@", ShimNS2Loc(@"连接失败", @"Connection error"), gNS2LastStatusMessage]
                : ShimNS2Loc(@"连接出错，请点击“扫描配对”重试", @"Connection error; tap Pair to retry");
        case NS2_STATUS_DISCONNECTED:
            if ([gNS2LastStatusMessage containsString:@"Timed out"] || [gNS2LastStatusMessage containsString:@"failed"]) {
                return [NSString stringWithFormat:@"%@ (%@)",
                        ShimNS2Loc(@"BLE 连接/握手超时，请长按导轨 SYNC 重试", @"BLE handshake timed out; hold rail SYNC and retry"),
                        gNS2LastStatusMessage];
            }
            if (hasBond) {
                return ShimNS2Loc(@"已断开 · 已开启配对记忆，按手柄任意键可自动回连",
                                  @"Disconnected · Host bond active; press any button to reconnect");
            }
            return ShimNS2Loc(@"未发现已就绪手柄；请长按导轨侧 SYNC 键至灯闪烁后点“扫描配对”",
                              @"No controller found; hold rail SYNC until lights sweep, then tap Pair");
        case NS2_STATUS_SCAN_FINISHED:
            if (hasBond) {
                return ShimNS2Loc(@"等待唤醒：按已配对手柄任意键直连（若曾连过 Switch 需长按 SYNC 重新绑定）",
                                  @"Waiting for wake: press any button on bonded controller (hold SYNC to re-bond)");
            }
            return ShimNS2Loc(@"未发现已就绪手柄；请长按导轨侧 SYNC 键至灯闪烁后点“扫描配对”",
                              @"No controller found; hold rail SYNC until lights sweep, then tap Pair");
        default:
            return hasBond
                ? ShimNS2Loc(@"已开启本机配对记忆：按任意键唤醒直连", @"Host bond active: press any button to wake & connect")
                : ShimNS2Loc(@"待连接（唤醒已配对手柄或长按 SYNC 配对）", @"Waiting (wake paired controller or hold SYNC)");
    }
}

EXPORT NSDictionary *ShimNS2TelemetrySnapshot(void) {
    return @{
        @"enabled": @(ShimNS2IsEnabled()),
        @"connected": @(ShimNS2IsConnected()),
        @"bond_host": ShimNS2BondHostAddress() ?: @"",
        @"optical_mouse_enabled": @(ShimNS2IsOpticalMouseEnabled()),
        @"optical_mouse_active_side": @(gNS2ActiveMouseSide),
        @"swap_abxy": @(ShimNS2IsSwapABXYEnabled()),
        @"split_players": @(ShimNS2IsSplitPlayersEnabled()),
        @"kind": @(gNS2LastKind),
        @"player2_connected": @(gNS2ControllerConnected[1]),
        @"summary": ShimNS2StatusSummary() ?: @"",
    };
}

EXPORT void ShimNS2SendRumble(float lowAmp, float highAmp) {
    if (!gNS2Started || !ShimNS2IsConnected()) return;
    float la = isfinite(lowAmp) ? fminf(1.0f, fmaxf(0.0f, lowAmp)) : 0.0f;
    float ha = isfinite(highAmp) ? fminf(1.0f, fmaxf(0.0f, highAmp)) : 0.0f;
    if (la <= 0.01f && ha <= 0.01f) {
        ns2_stop_rumble();
        return;
    }
    ns2_vibration vals[2] = {
        {la, 160.0f, la * 0.45f, 320.0f},
        {ha * 0.45f, 160.0f, ha, 320.0f}
    };
    ns2_send_pair_lease(vals, 240);
}
