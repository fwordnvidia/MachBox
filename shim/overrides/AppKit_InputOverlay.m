// Floating mobile input overlay: custom multi-touch virtual gamepad (Xbox / PlayStation / Switch
// with L1/L2/R1/R2/L3/R3/Menu/Options + dual sticks + D-pad) backed by GCController,
// plus compact KB/Mouse bar and live layout switcher.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <GameController/GameController.h>
#import <objc/runtime.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#import <dlfcn.h>
#import <stdatomic.h>
#include "HapticsCore.h"
#import "VirtualPadProfiles.h"

extern UIViewController *ShimGetRootVC(void);
extern void ShimSetRightClickMode(BOOL on);
extern BOOL ShimGetRightClickMode(void);
extern void ShimSetStickyModifiers(NSUInteger mask);
extern NSUInteger ShimGetStickyModifiers(void);
extern void ShimInjectKey(unsigned short keyCode, NSString *chars, BOOL down);
extern void ShimIMLSummary(char *buf, size_t n) __attribute__((weak_import));
extern BOOL ShimPerfHUDIsEnabled(void);
extern void ShimPerfHUDToggle(void);
extern void ShimPerfHUDSetEnabled(BOOL enabled);
extern void ShimPerfHUDAttachToContainer(UIView *container);
extern void ShimEnhancerReloadSettings(void);
extern NSDictionary *ShimGetAutoHDRTelemetry(void) __attribute__((weak_import));
extern NSDictionary *ShimGetHapticsTelemetry(void) __attribute__((weak_import));

typedef BOOL (*ShimNS2BoolFn)(void);
typedef void (*ShimNS2SetBoolFn)(BOOL);
typedef void (*ShimNS2VoidFn)(void);
typedef NSString *(*ShimNS2StrFn)(void);

static inline BOOL ShimCallNS2IsEnabled(void) {
    ShimNS2BoolFn fn = (ShimNS2BoolFn)dlsym(RTLD_DEFAULT, "ShimNS2IsEnabled");
    return fn ? fn() : NO;
}
static inline void ShimCallNS2SetEnabled(BOOL on) {
    ShimNS2SetBoolFn fn = (ShimNS2SetBoolFn)dlsym(RTLD_DEFAULT, "ShimNS2SetEnabled");
    if (fn) fn(on);
}
static inline BOOL ShimCallNS2IsConnected(void) {
    ShimNS2BoolFn fn = (ShimNS2BoolFn)dlsym(RTLD_DEFAULT, "ShimNS2IsConnected");
    return fn ? fn() : NO;
}
static inline void ShimCallNS2ScanNow(void) {
    ShimNS2VoidFn fn = (ShimNS2VoidFn)dlsym(RTLD_DEFAULT, "ShimNS2ScanNow");
    if (fn) fn();
}
static inline BOOL ShimCallNS2IsMouseEnabled(void) {
    ShimNS2BoolFn fn = (ShimNS2BoolFn)dlsym(RTLD_DEFAULT, "ShimNS2IsOpticalMouseEnabled");
    return fn ? fn() : NO;
}
static inline void ShimCallNS2SetMouseEnabled(BOOL on) {
    ShimNS2SetBoolFn fn = (ShimNS2SetBoolFn)dlsym(RTLD_DEFAULT, "ShimNS2SetOpticalMouseEnabled");
    if (fn) fn(on);
}
static inline NSString *ShimCallNS2StatusSummary(void) {
    ShimNS2StrFn fn = (ShimNS2StrFn)dlsym(RTLD_DEFAULT, "ShimNS2StatusSummary");
    return fn ? fn() : @"";
}

static __weak UIButton *gJc2ToggleBtn = nil;
static __weak UIButton *gJc2ScanBtn = nil;
static __weak UIButton *gJc2MouseBtn = nil;
static UIView *gOpticalCursorView = nil;
static NSTimer *gOpticalCursorHideTimer = nil;
extern id ShimHapticsCreateVirtualDeviceHaptics(void);

// MARK: Guest input gate (in-game panel open => game must not see new presses / deflections)
// Wraps every GCController element handler the guest installs so that while the in-game overlay
// panel is driven by the gamepad, press / non-zero events are swallowed; release / zero events
// always pass so the guest never sees a stuck button or stick.
static _Atomic int gShimGuestInputGated = 0;
static IMP gOrigBtnSetPressed, gOrigBtnSetValue, gOrigPadSetValue, gOrigExtSetValue;

static inline BOOL ShimGuestGated(void) { return atomic_load(&gShimGuestInputGated) != 0; }

static void ShimGateBtnSetPressed(id self, SEL _cmd, GCControllerButtonValueChangedHandler h) {
    GCControllerButtonValueChangedHandler w = h;
    if (h) {
        w = ^(GCControllerButtonInput *b, float v, BOOL pressed) {
            if (pressed && ShimGuestGated()) return;
            h(b, v, pressed);
        };
    }
    ((void (*)(id, SEL, id))gOrigBtnSetPressed)(self, _cmd, w);
}

static void ShimGateBtnSetValue(id self, SEL _cmd, GCControllerButtonValueChangedHandler h) {
    GCControllerButtonValueChangedHandler w = h;
    if (h) {
        w = ^(GCControllerButtonInput *b, float v, BOOL pressed) {
            if (v > 0.0f && ShimGuestGated()) return;
            h(b, v, pressed);
        };
    }
    ((void (*)(id, SEL, id))gOrigBtnSetValue)(self, _cmd, w);
}

static void ShimGatePadSetValue(id self, SEL _cmd, GCControllerDirectionPadValueChangedHandler h) {
    GCControllerDirectionPadValueChangedHandler w = h;
    if (h) {
        w = ^(GCControllerDirectionPad *p, float x, float y) {
            if ((x != 0.0f || y != 0.0f) && ShimGuestGated()) return;
            h(p, x, y);
        };
    }
    ((void (*)(id, SEL, id))gOrigPadSetValue)(self, _cmd, w);
}

static void ShimGateExtSetValue(id self, SEL _cmd, GCExtendedGamepadValueChangedHandler h) {
    GCExtendedGamepadValueChangedHandler w = h;
    if (h) {
        w = ^(GCExtendedGamepad *gp, GCControllerElement *el) {
            if (ShimGuestGated()) {
                BOOL release = NO;
                if ([el isKindOfClass:GCControllerButtonInput.class]) {
                    release = !((GCControllerButtonInput *)el).isPressed;
                } else if ([el isKindOfClass:GCControllerDirectionPad.class]) {
                    GCControllerDirectionPad *dp = (GCControllerDirectionPad *)el;
                    release = (dp.xAxis.value == 0.0f && dp.yAxis.value == 0.0f);
                }
                if (!release) return;
            }
            h(gp, el);
        };
    }
    ((void (*)(id, SEL, id))gOrigExtSetValue)(self, _cmd, w);
}

static void ShimInstallGuestInputGate(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Method m;
        if ((m = class_getInstanceMethod(GCControllerButtonInput.class, @selector(setPressedChangedHandler:))))
            gOrigBtnSetPressed = method_setImplementation(m, (IMP)ShimGateBtnSetPressed);
        if ((m = class_getInstanceMethod(GCControllerButtonInput.class, @selector(setValueChangedHandler:))))
            gOrigBtnSetValue = method_setImplementation(m, (IMP)ShimGateBtnSetValue);
        if ((m = class_getInstanceMethod(GCControllerDirectionPad.class, @selector(setValueChangedHandler:))))
            gOrigPadSetValue = method_setImplementation(m, (IMP)ShimGatePadSetValue);
        if ((m = class_getInstanceMethod(GCExtendedGamepad.class, @selector(setValueChangedHandler:))))
            gOrigExtSetValue = method_setImplementation(m, (IMP)ShimGateExtSetValue);
    });
}

static inline void ShimDynAudioReloadSettings(void) {
    typedef void (*Fn)(void);
    Fn fn = (Fn)dlsym(RTLD_DEFAULT, "ShimAudioReloadSettings");
    if (fn) fn();
}

static inline NSDictionary *ShimDynGetAudioTelemetry(void) {
    typedef NSDictionary *(*Fn)(void);
    Fn fn = (Fn)dlsym(RTLD_DEFAULT, "ShimGetAudioTelemetry");
    return fn ? fn() : nil;
}

static inline void ShimDynAudioNotifyActionButton(uint64_t nowMs) {
    typedef void (*Fn)(uint64_t);
    Fn fn = (Fn)dlsym(RTLD_DEFAULT, "ShimAudioNotifyActionButton");
    if (fn) fn(nowMs);
}
extern void ShimHapticsPlayButtonPress(int buttonKind, float value);
extern void ShimHapticsReloadSettings(void);

typedef NS_ENUM(NSInteger, ShimPadLayoutKind) {
    ShimPadLayoutXbox = 0,
    ShimPadLayoutPS = 1,
    ShimPadLayoutSwitch = 2,
};

static NSString *const kShimPadLayoutNotif = @"SHIMVirtualPadLayoutChangedNotification";
static NSString *gActivePadGameId = nil;
static NSString *gActivePadGameName = nil;

static ShimPadLayoutKind ShimParsePadLayout(NSString *raw) {
    NSString *s = raw.lowercaseString;
    if ([s isEqualToString:@"ps"] || [s isEqualToString:@"playstation"] || [s isEqualToString:@"dualsense"]) {
        return ShimPadLayoutPS;
    }
    if ([s isEqualToString:@"ns"] || [s isEqualToString:@"switch"] || [s isEqualToString:@"nintendo"]) {
        return ShimPadLayoutSwitch;
    }
    return ShimPadLayoutXbox;
}

static NSString *ShimPadLayoutKeyName(ShimPadLayoutKind kind) {
    switch (kind) {
        case ShimPadLayoutPS: return @"ps";
        case ShimPadLayoutSwitch: return @"ns";
        default: return @"xbox";
    }
}

static inline BOOL ShimOverlayIsChineseUI(void) {
    NSString *mode = [[NSUserDefaults standardUserDefaults] stringForKey:@"MCAppLanguage"].lowercaseString;
    if ([mode isEqualToString:@"zh"]) return YES;
    if ([mode isEqualToString:@"en"]) return NO;
    NSString *pref = [NSLocale preferredLanguages].firstObject.lowercaseString ?: @"en";
    return [pref hasPrefix:@"zh"];
}

static inline NSString *ShimOverlayLoc(NSString *zh, NSString *en) {
    return ShimOverlayIsChineseUI() ? zh : en;
}

__attribute__((visibility("default")))
void ShimVirtualPadConfigureGame(NSString *gameId, NSString *gameName) {
    gActivePadGameId = (gameId.length) ? [gameId copy] : nil;
    gActivePadGameName = (gameName.length) ? [gameName copy] : gActivePadGameId;
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:kShimPadLayoutNotif object:gActivePadGameId];
    });
}

__attribute__((visibility("default")))
NSString *ShimVirtualPadGetLayout(void) {
    const char *env = getenv("SHIM_VIRTUAL_PAD");
    if (env && env[0]) {
        return ShimPadLayoutKeyName(ShimParsePadLayout(@(env)));
    }
    return ShimVPadResolveStyle(NSUserDefaults.standardUserDefaults, gActivePadGameId);
}

__attribute__((visibility("default")))
NSString *ShimVirtualPadGetGlobalLayout(void) {
    return ShimVPadGetGlobalStyle(NSUserDefaults.standardUserDefaults);
}

__attribute__((visibility("default")))
void ShimVirtualPadSetGlobalLayout(NSString *layout) {
    NSString *canon = ShimPadLayoutKeyName(ShimParsePadLayout(layout));
    ShimVPadSaveGlobalStyle(NSUserDefaults.standardUserDefaults, canon);
    [NSNotificationCenter.defaultCenter postNotificationName:kShimPadLayoutNotif object:canon];
}

__attribute__((visibility("default")))
void ShimVirtualPadSetLayout(NSString *layout) {
    NSString *canon = ShimPadLayoutKeyName(ShimParsePadLayout(layout));
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if (gActivePadGameId.length && ShimVPadHasGameOverride(ud, gActivePadGameId)) {
        ShimVPadSaveGameProfile(ud, gActivePadGameId, gActivePadGameName, canon, nil);
    } else {
        ShimVPadSaveGlobalStyle(ud, canon);
    }
    [NSNotificationCenter.defaultCenter postNotificationName:kShimPadLayoutNotif object:canon];
}

__attribute__((visibility("default")))
BOOL ShimVirtualPadHasGlobalCustomGeometry(void) {
    return ShimVPadHasGlobalCustomGeometry(NSUserDefaults.standardUserDefaults);
}

__attribute__((visibility("default")))
void ShimVirtualPadClearGlobalCustomLayout(void) {
    ShimVPadClearGlobalGeometry(NSUserDefaults.standardUserDefaults);
    [NSNotificationCenter.defaultCenter postNotificationName:kShimPadLayoutNotif object:nil];
}

__attribute__((visibility("default")))
NSArray<NSDictionary *> *ShimVirtualPadListGameOverrides(void) {
    return ShimVPadListGameOverrides(NSUserDefaults.standardUserDefaults);
}

__attribute__((visibility("default")))
void ShimVirtualPadClearGameOverride(NSString *gameId) {
    ShimVPadClearGameOverride(NSUserDefaults.standardUserDefaults, gameId);
    [NSNotificationCenter.defaultCenter postNotificationName:kShimPadLayoutNotif object:nil];
}

__attribute__((visibility("default")))
void ShimVirtualPadClearAllGameOverrides(void) {
    ShimVPadClearAllGameOverrides(NSUserDefaults.standardUserDefaults);
    [NSNotificationCenter.defaultCenter postNotificationName:kShimPadLayoutNotif object:nil];
}

enum {
    SHIM_MOD_SHIFT = 1 << 17,
    SHIM_MOD_CMD   = 1 << 20,
};

static unsigned short ShimAsciiToKeyCode(unichar ch) {
    if (ch >= 'A' && ch <= 'Z') ch = (unichar)(ch - 'A' + 'a');
    switch (ch) {
        case 'a': return 0;   case 's': return 1;   case 'd': return 2;   case 'f': return 3;
        case 'h': return 4;   case 'g': return 5;   case 'z': return 6;   case 'x': return 7;
        case 'c': return 8;   case 'v': return 9;   case 'b': return 11;  case 'q': return 12;
        case 'w': return 13;  case 'e': return 14;  case 'r': return 15;  case 'y': return 16;
        case 't': return 17;  case '1': return 18;  case '2': return 19;  case '3': return 20;
        case '4': return 21;  case '6': return 22;  case '5': return 23;  case '=': return 24;
        case '9': return 25;  case '7': return 26;  case '-': return 27;  case '8': return 28;
        case '0': return 29;  case ']': return 30;  case 'o': return 31;  case 'u': return 32;
        case '[': return 33;  case 'i': return 34;  case 'p': return 35;  case '\n': case '\r': return 36;
        case 'l': return 37;  case 'j': return 38;  case '\'': return 39; case 'k': return 40;
        case ';': return 41;  case '\\': return 42; case ',': return 43;  case '/': return 44;
        case 'n': return 45;  case 'm': return 46;  case '.': return 47;  case '\t': return 48;
        case ' ': return 49;  case '`': return 50;  default: return 0;
    }
}

// MARK: Programmatic GCController Bridge (+[GCController controllerWithExtendedGamepad])

static GCController *gVirtualGC = nil;
static BOOL gVirtualConnected = NO;
static ShimPadLayoutKind gVirtualProfileLayout = ShimPadLayoutXbox;
static NSMutableArray<GCController *> *gExtraGCs = nil;
static NSMutableDictionary<NSValue *, NSMutableDictionary *> *gExtraGCMeta = nil;
static IMP gOrigGCControllers = NULL;
static IMP gOrigGCCurrent = NULL;
static IMP gOrigGCVendorName = NULL;
static IMP gOrigGCProductCategory = NULL;
static IMP gOrigGCHaptics = NULL;
static IMP gOrigSubGCVendorName = NULL;
static IMP gOrigSubGCProductCategory = NULL;
static IMP gOrigSubGCHaptics = NULL;

static NSMutableDictionary *ShimExtraMetaForGC(id obj) {
    if (!obj || !gExtraGCMeta) return nil;
    return gExtraGCMeta[[NSValue valueWithPointer:(__bridge const void *)obj]];
}

static NSArray<GCController *> *ShimConnectedExtraGCs(void) {
    if (!gExtraGCs.count) return @[];
    NSMutableArray<GCController *> *out = [NSMutableArray arrayWithCapacity:gExtraGCs.count];
    for (GCController *gc in gExtraGCs) {
        NSMutableDictionary *meta = ShimExtraMetaForGC(gc);
        if ([meta[@"connected"] boolValue]) [out addObject:gc];
    }
    return out;
}

__attribute__((visibility("default")))
BOOL ShimIsProgrammaticGCController(GCController *gc) {
    if (!gc) return NO;
    return (gc == gVirtualGC) || (ShimExtraMetaForGC(gc) != nil);
}

static NSArray<GCController *> *ShimGCControllers(Class self, SEL _cmd) {
    NSArray<GCController *> *orig = gOrigGCControllers
        ? ((NSArray<GCController *> *(*)(Class, SEL))gOrigGCControllers)(self, _cmd)
        : @[];
    NSArray<GCController *> *extras = ShimConnectedExtraGCs();
#if TARGET_OS_SIMULATOR
    NSMutableArray<GCController *> *simOut = [NSMutableArray arrayWithArray:extras];
    if (gVirtualGC && gVirtualConnected && ![simOut containsObject:gVirtualGC]) {
        [simOut addObject:gVirtualGC];
    }
    for (GCController *c in orig) {
        if ([c.vendorName isEqualToString:@"Gamepad"]) continue;
        if (![simOut containsObject:c]) [simOut addObject:c];
    }
    return simOut;
#else
    NSMutableArray<GCController *> *out = [NSMutableArray arrayWithArray:orig ?: @[]];
    for (GCController *gc in extras) {
        if (![out containsObject:gc]) [out addObject:gc];
    }
    if (gVirtualGC && gVirtualConnected && ![out containsObject:gVirtualGC]) {
        [out addObject:gVirtualGC];
    }
    return out;
#endif
}

static GCController *ShimGCCurrent(Class self, SEL _cmd) {
    NSArray<GCController *> *extras = ShimConnectedExtraGCs();
#if TARGET_OS_SIMULATOR
    if (extras.count) return extras.firstObject;
    if (gVirtualGC && gVirtualConnected) return gVirtualGC;
#endif
    GCController *orig = gOrigGCCurrent
        ? ((GCController *(*)(Class, SEL))gOrigGCCurrent)(self, _cmd)
        : nil;
#if TARGET_OS_SIMULATOR
    if (orig && [orig.vendorName isEqualToString:@"Gamepad"]) orig = nil;
#endif
    if (orig) return orig;
    if (extras.count) return extras.firstObject;
    return (gVirtualGC && gVirtualConnected) ? gVirtualGC : nil;
}

static NSString *ShimResolveVendorNameForGC(id obj) {
    NSMutableDictionary *meta = ShimExtraMetaForGC(obj);
    if (meta) return meta[@"vendor"] ?: @"Nintendo Switch 2 Controller";
    if (obj == gVirtualGC) {
        if (gVirtualProfileLayout == ShimPadLayoutPS) return @"DualSense Wireless Controller";
        if (gVirtualProfileLayout == ShimPadLayoutSwitch) return @"Pro Controller";
        return @"Xbox Wireless Controller";
    }
    return nil;
}

static NSString *ShimResolveCategoryForGC(id obj) {
    NSMutableDictionary *meta = ShimExtraMetaForGC(obj);
    if (meta) return meta[@"category"] ?: @"Switch 2 Controller";
    if (obj == gVirtualGC) {
        if (gVirtualProfileLayout == ShimPadLayoutPS) return @"DualSense";
        if (gVirtualProfileLayout == ShimPadLayoutSwitch) return @"Nintendo Switch Pro Controller";
        return @"Xbox One";
    }
    return nil;
}

static NSString *ShimGCVendorName(id self, SEL _cmd) {
    NSString *custom = ShimResolveVendorNameForGC(self);
    if (custom) return custom;
    return gOrigGCVendorName ? ((NSString *(*)(id, SEL))gOrigGCVendorName)(self, _cmd) : nil;
}

static NSString *ShimGCProductCategory(id self, SEL _cmd) {
    NSString *custom = ShimResolveCategoryForGC(self);
    if (custom) return custom;
    return gOrigGCProductCategory ? ((NSString *(*)(id, SEL))gOrigGCProductCategory)(self, _cmd) : nil;
}

static GCDeviceHaptics *ShimGCHaptics(id self, SEL _cmd) {
    if (self == gVirtualGC || ShimExtraMetaForGC(self) != nil) {
        id vh = ShimHapticsCreateVirtualDeviceHaptics();
        if (vh) return (GCDeviceHaptics *)vh;
    }
    return gOrigGCHaptics ? ((GCDeviceHaptics *(*)(id, SEL))gOrigGCHaptics)(self, _cmd) : nil;
}

static NSString *ShimSubGCVendorName(id self, SEL _cmd) {
    NSString *custom = ShimResolveVendorNameForGC(self);
    if (custom) return custom;
    IMP fallback = gOrigSubGCVendorName ?: gOrigGCVendorName;
    return fallback ? ((NSString *(*)(id, SEL))fallback)(self, _cmd) : nil;
}

static NSString *ShimSubGCProductCategory(id self, SEL _cmd) {
    NSString *custom = ShimResolveCategoryForGC(self);
    if (custom) return custom;
    IMP fallback = gOrigSubGCProductCategory ?: gOrigGCProductCategory;
    return fallback ? ((NSString *(*)(id, SEL))fallback)(self, _cmd) : nil;
}

static GCDeviceHaptics *ShimSubGCHaptics(id self, SEL _cmd) {
    if (self == gVirtualGC || ShimExtraMetaForGC(self) != nil) {
        id vh = ShimHapticsCreateVirtualDeviceHaptics();
        if (vh) return (GCDeviceHaptics *)vh;
    }
    IMP fallback = gOrigSubGCHaptics ?: gOrigGCHaptics;
    return fallback ? ((GCDeviceHaptics *(*)(id, SEL))fallback)(self, _cmd) : nil;
}

static void ShimEnsureGCControllerHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Method mCtrl = class_getClassMethod(GCController.class, @selector(controllers));
        if (mCtrl) gOrigGCControllers = method_setImplementation(mCtrl, (IMP)ShimGCControllers);
        Method mCur = class_getClassMethod(GCController.class, @selector(current));
        if (mCur) gOrigGCCurrent = method_setImplementation(mCur, (IMP)ShimGCCurrent);
        Method mVend = class_getInstanceMethod(GCController.class, @selector(vendorName));
        if (mVend) gOrigGCVendorName = method_setImplementation(mVend, (IMP)ShimGCVendorName);
        Method mCat = class_getInstanceMethod(GCController.class, @selector(productCategory));
        if (mCat) gOrigGCProductCategory = method_setImplementation(mCat, (IMP)ShimGCProductCategory);
        Method mHap = class_getInstanceMethod(GCController.class, @selector(haptics));
        if (mHap) gOrigGCHaptics = method_setImplementation(mHap, (IMP)ShimGCHaptics);
    });
}

static void ShimEnsureSubClassHooks(GCController *gc) {
    if (!gc) return;
    Class vCls = object_getClass(gc);
    if (vCls && vCls != GCController.class) {
        Method mVend = class_getInstanceMethod(vCls, @selector(vendorName));
        if (mVend && method_getImplementation(mVend) != (IMP)ShimGCVendorName && method_getImplementation(mVend) != (IMP)ShimSubGCVendorName) {
            gOrigSubGCVendorName = class_replaceMethod(vCls, @selector(vendorName), (IMP)ShimSubGCVendorName, method_getTypeEncoding(mVend));
        }
        Method mCat = class_getInstanceMethod(vCls, @selector(productCategory));
        if (mCat && method_getImplementation(mCat) != (IMP)ShimGCProductCategory && method_getImplementation(mCat) != (IMP)ShimSubGCProductCategory) {
            gOrigSubGCProductCategory = class_replaceMethod(vCls, @selector(productCategory), (IMP)ShimSubGCProductCategory, method_getTypeEncoding(mCat));
        }
        Method mHap = class_getInstanceMethod(vCls, @selector(haptics));
        if (mHap && method_getImplementation(mHap) != (IMP)ShimGCHaptics && method_getImplementation(mHap) != (IMP)ShimSubGCHaptics) {
            gOrigSubGCHaptics = class_replaceMethod(vCls, @selector(haptics), (IMP)ShimSubGCHaptics, method_getTypeEncoding(mHap));
        }
    }
}

static BOOL ShimIsProgrammaticGCConnected(GCController *gc) {
    if (!gc) return NO;
    if (gc == gVirtualGC) return gVirtualConnected;
    NSMutableDictionary *meta = ShimExtraMetaForGC(gc);
    return meta ? [meta[@"connected"] boolValue] : NO;
}

__attribute__((visibility("default")))
void ShimDispatchProgrammaticButton(GCController *gc, GCControllerButtonInput *btn, float value) {
    if (!gc || !btn || !ShimIsProgrammaticGCConnected(gc)) return;
    float clamped = isfinite(value) ? fminf(1.0f, fmaxf(0.0f, value)) : 0.0f;
    float prevVal = btn.value;
    BOOL wasPressed = btn.isPressed;
    BOOL exactBoundary = ((clamped == 0.0f && prevVal != 0.0f) || (clamped == 1.0f && prevVal != 1.0f));
    if (!exactBoundary && fabsf(clamped - prevVal) < 1e-4f && ((clamped > 0.25f) == wasPressed)) {
        return;
    }
    // Apple's programmatic [GCController controllerWithExtendedGamepad] automatically schedules
    // valueChangedHandler, pressedChangedHandler, and extendedGamepad.valueChangedHandler onto
    // gc.handlerQueue inside -setValue:. Do NOT invoke them manually a second time!
    [btn setValue:clamped];
}

__attribute__((visibility("default")))
void ShimDispatchProgrammaticPad(GCController *gc, GCControllerDirectionPad *pad, float x, float y) {
    if (!gc || !pad || !ShimIsProgrammaticGCConnected(gc)) return;
    float cx = isfinite(x) ? fminf(1.0f, fmaxf(-1.0f, x)) : 0.0f;
    float cy = isfinite(y) ? fminf(1.0f, fmaxf(-1.0f, y)) : 0.0f;
    float prevX = pad.xAxis.value;
    float prevY = pad.yAxis.value;
    BOOL exactBoundary = ((cx == 0.0f && prevX != 0.0f) ||
                          (cy == 0.0f && prevY != 0.0f) ||
                          (fabsf(cx) == 1.0f && cx != prevX) ||
                          (fabsf(cy) == 1.0f && cy != prevY));
    if (!exactBoundary && fabsf(cx - prevX) < 1e-4f && fabsf(cy - prevY) < 1e-4f) {
        return;
    }
    // -setValueForXAxis:yAxis: already schedules pad.valueChangedHandler and gp.valueChangedHandler
    // onto gc.handlerQueue; avoid duplicate manual invocation.
    [pad setValueForXAxis:cx yAxis:cy];
}

__attribute__((visibility("default")))
void ShimZeroProgrammaticController(GCController *gc) {
    GCExtendedGamepad *gp = gc ? gc.extendedGamepad : nil;
    if (!gp) return;
    ShimDispatchProgrammaticPad(gc, gp.leftThumbstick, 0.0f, 0.0f);
    ShimDispatchProgrammaticPad(gc, gp.rightThumbstick, 0.0f, 0.0f);
    ShimDispatchProgrammaticPad(gc, gp.dpad, 0.0f, 0.0f);
    NSArray<GCControllerButtonInput *> *allBtns = @[
        gp.buttonA, gp.buttonB, gp.buttonX, gp.buttonY,
        gp.leftShoulder, gp.rightShoulder, gp.leftTrigger, gp.rightTrigger, gp.buttonMenu
    ];
    for (GCControllerButtonInput *b in allBtns) ShimDispatchProgrammaticButton(gc, b, 0.0f);
    if (gp.leftThumbstickButton) ShimDispatchProgrammaticButton(gc, gp.leftThumbstickButton, 0.0f);
    if (gp.rightThumbstickButton) ShimDispatchProgrammaticButton(gc, gp.rightThumbstickButton, 0.0f);
    if (gp.buttonOptions) ShimDispatchProgrammaticButton(gc, gp.buttonOptions, 0.0f);
}

__attribute__((visibility("default")))
GCController *ShimCreateProgrammaticGCController(NSString *vendorName, NSString *productCategory, NSInteger playerIndex) {
    ShimEnsureGCControllerHooks();
    if (!gExtraGCs) gExtraGCs = [NSMutableArray new];
    if (!gExtraGCMeta) gExtraGCMeta = [NSMutableDictionary new];
    GCController *gc = [GCController controllerWithExtendedGamepad];
    gc.handlerQueue = dispatch_get_main_queue();
    gc.playerIndex = (GCControllerPlayerIndex)playerIndex;
    ShimEnsureSubClassHooks(gc);
    NSValue *key = [NSValue valueWithPointer:(__bridge const void *)gc];
    gExtraGCMeta[key] = [@{
        @"vendor": vendorName ?: @"Nintendo Switch 2 Controller",
        @"category": productCategory ?: @"Switch 2 Controller",
        @"playerIndex": @(playerIndex),
        @"connected": @NO
    } mutableCopy];
    [gExtraGCs addObject:gc];
    return gc;
}

__attribute__((visibility("default")))
void ShimSetProgrammaticGCControllerMeta(GCController *gc, NSString *vendorName, NSString *productCategory, NSInteger playerIndex) {
    NSMutableDictionary *meta = ShimExtraMetaForGC(gc);
    if (!meta) return;
    if (vendorName.length) meta[@"vendor"] = vendorName;
    if (productCategory.length) meta[@"category"] = productCategory;
    meta[@"playerIndex"] = @(playerIndex);
    gc.playerIndex = (GCControllerPlayerIndex)playerIndex;
}

__attribute__((visibility("default")))
void ShimSetProgrammaticGCControllerConnected(GCController *gc, BOOL connected) {
    NSMutableDictionary *meta = ShimExtraMetaForGC(gc);
    if (!meta) return;
    BOOL wasConnected = [meta[@"connected"] boolValue];
    if (wasConnected == connected) return;
    if (connected) {
        meta[@"connected"] = @YES;
        gc.playerIndex = (GCControllerPlayerIndex)[meta[@"playerIndex"] integerValue];
        [NSNotificationCenter.defaultCenter postNotificationName:@"ShimHideTouchPadForExternalController" object:nil];
        [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidConnectNotification object:gc];
        [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidBecomeCurrentNotification object:gc];
    } else {
        ShimZeroProgrammaticController(gc);
        meta[@"connected"] = @NO;
        [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidDisconnectNotification object:gc];
    }
}

static void ShimDispatchVirtualButton(GCControllerButtonInput *btn, float value) {
    ShimDispatchProgrammaticButton(gVirtualGC, btn, value);
}

static void ShimDispatchVirtualPad(GCControllerDirectionPad *pad, float x, float y) {
    ShimDispatchProgrammaticPad(gVirtualGC, pad, x, y);
}

static void ShimConnectVirtualGC(ShimPadLayoutKind kind) {
    ShimEnsureGCControllerHooks();
    if (!gVirtualGC) {
        gVirtualGC = [GCController controllerWithExtendedGamepad];
        gVirtualGC.handlerQueue = dispatch_get_main_queue();
        ShimEnsureSubClassHooks(gVirtualGC);
    }
    if (gVirtualConnected && gVirtualProfileLayout == kind) return;
    if (gVirtualConnected) {
        ShimZeroProgrammaticController(gVirtualGC);
        gVirtualConnected = NO;
        [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidDisconnectNotification object:gVirtualGC];
    }
    gVirtualProfileLayout = kind;
    gVirtualConnected = YES;
    NSLog(@"SHIM VIRTUAL GC connected cls=%@ vendor=%@ cat=%@ haptics=%d",
          NSStringFromClass(object_getClass(gVirtualGC)),
          gVirtualGC.vendorName,
          gVirtualGC.productCategory,
          (int)(gVirtualGC.haptics != nil));
    [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidConnectNotification object:gVirtualGC];
    [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidBecomeCurrentNotification object:gVirtualGC];
}

static void ShimDisconnectVirtualGC(void) {
    if (!gVirtualGC || !gVirtualConnected) return;
    ShimZeroProgrammaticController(gVirtualGC);
    gVirtualConnected = NO;
    [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidDisconnectNotification object:gVirtualGC];
}

// MARK: Multi-Touch Custom Virtual Gamepad Controls

typedef NS_ENUM(NSInteger, ShimPadControlID) {
    ShimPadCtrlA = 1,
    ShimPadCtrlB,
    ShimPadCtrlX,
    ShimPadCtrlY,
    ShimPadCtrlL1,
    ShimPadCtrlR1,
    ShimPadCtrlL2,
    ShimPadCtrlR2,
    ShimPadCtrlL3,
    ShimPadCtrlR3,
    ShimPadCtrlOptions,
    ShimPadCtrlMenu,
};

static void ShimPadHapticForControl(ShimPadControlID cid) {
    ShimHapticsButtonKind hk = SHIM_HBTN_FACE;
    switch (cid) {
        case ShimPadCtrlL1:
        case ShimPadCtrlR1: hk = SHIM_HBTN_SHOULDER; break;
        case ShimPadCtrlL2:
        case ShimPadCtrlR2: hk = SHIM_HBTN_TRIGGER; break;
        case ShimPadCtrlL3:
        case ShimPadCtrlR3: hk = SHIM_HBTN_STICK; break;
        case ShimPadCtrlOptions:
        case ShimPadCtrlMenu: hk = SHIM_HBTN_MENU; break;
        default: hk = SHIM_HBTN_FACE; break;
    }
    ShimHapticsPlayButtonPress((int)hk, 1.0f);
}

static GCControllerButtonInput *ShimResolveButton(GCExtendedGamepad *gp, ShimPadControlID cid) {
    if (!gp) return nil;
    switch (cid) {
        case ShimPadCtrlA: return gp.buttonA;
        case ShimPadCtrlB: return gp.buttonB;
        case ShimPadCtrlX: return gp.buttonX;
        case ShimPadCtrlY: return gp.buttonY;
        case ShimPadCtrlL1: return gp.leftShoulder;
        case ShimPadCtrlR1: return gp.rightShoulder;
        case ShimPadCtrlL2: return gp.leftTrigger;
        case ShimPadCtrlR2: return gp.rightTrigger;
        case ShimPadCtrlL3: return gp.leftThumbstickButton;
        case ShimPadCtrlR3: return gp.rightThumbstickButton;
        case ShimPadCtrlOptions: return gp.buttonOptions;
        case ShimPadCtrlMenu: return gp.buttonMenu;
        default: return nil;
    }
}

static inline UIColor *ShimSpatialTeal(void) {
    return [UIColor colorWithRed:0.18 green:0.88 blue:0.81 alpha:1.0];
}

static inline void ShimApplyContinuousRadius(UIView *v, CGFloat r) {
    v.layer.cornerRadius = r;
    v.layer.cornerCurve = kCACornerCurveContinuous;
}

@interface ShimVirtualButtonView : UIView
@property (nonatomic) ShimPadControlID controlID;
@property (nonatomic, strong) UIView *visualContainer;
@property (nonatomic, strong) UILabel *label;
@property (nonatomic, strong) UIView *glassClipView;
@property (nonatomic, strong) CAGradientLayer *sheenLayer;
@property (nonatomic, strong) UIColor *accentColor;
@property (nonatomic) CGFloat visualOpacity;
@property (nonatomic) BOOL isCircular;
@property (nonatomic) BOOL isDown;
@property (nonatomic, strong) UITouch *trackedTouch;
- (void)applyVisualOpacity:(CGFloat)opacity;
@end

@implementation ShimVirtualButtonView
- (instancetype)initWithControlID:(ShimPadControlID)cid circular:(BOOL)circular {
    if ((self = [super initWithFrame:CGRectZero])) {
        _controlID = cid;
        _isCircular = circular;
        _accentColor = ShimSpatialTeal();
        _visualOpacity = 1.0;
        self.multipleTouchEnabled = NO;
        self.exclusiveTouch = NO;
        self.clipsToBounds = NO;
        self.backgroundColor = UIColor.clearColor;
        self.alpha = 1.0;

        UIView *vis = [UIView new];
        vis.translatesAutoresizingMaskIntoConstraints = NO;
        vis.userInteractionEnabled = NO;
        vis.backgroundColor = UIColor.clearColor;
        [self addSubview:vis];
        _visualContainer = vis;

        UIView *clip = [UIView new];
        clip.translatesAutoresizingMaskIntoConstraints = NO;
        clip.clipsToBounds = YES;
        clip.userInteractionEnabled = NO;
        clip.backgroundColor = [UIColor colorWithRed:0.06 green:0.09 blue:0.14 alpha:(UIAccessibilityIsReduceTransparencyEnabled() ? 0.88 : 0.58)];
        clip.layer.borderWidth = 1.0;
        clip.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;
        [vis addSubview:clip];
        _glassClipView = clip;

        CAGradientLayer *sheen = [CAGradientLayer layer];
        sheen.startPoint = CGPointMake(0.5, 0.0);
        sheen.endPoint = CGPointMake(0.5, 1.0);
        sheen.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.20].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.04].CGColor,
            (id)UIColor.clearColor.CGColor,
        ];
        sheen.locations = @[@0.0, @0.38, @0.72];
        [clip.layer addSublayer:sheen];
        _sheenLayer = sheen;

        _label = [UILabel new];
        _label.translatesAutoresizingMaskIntoConstraints = NO;
        _label.textAlignment = NSTextAlignmentCenter;
        _label.textColor = [UIColor colorWithWhite:0.97 alpha:0.96];
        BOOL isMenu = (cid == ShimPadCtrlOptions || cid == ShimPadCtrlMenu);
        _label.font = circular
            ? [UIFont systemFontOfSize:16.0 weight:UIFontWeightSemibold]
            : [UIFont systemFontOfSize:(isMenu ? 10.5 : 12.0) weight:UIFontWeightBold];
        _label.adjustsFontSizeToFitWidth = YES;
        _label.minimumScaleFactor = 0.68;
        [vis addSubview:_label];

        [NSLayoutConstraint activateConstraints:@[
            [vis.topAnchor constraintEqualToAnchor:self.topAnchor],
            [vis.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [vis.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [vis.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [clip.topAnchor constraintEqualToAnchor:vis.topAnchor],
            [clip.bottomAnchor constraintEqualToAnchor:vis.bottomAnchor],
            [clip.leadingAnchor constraintEqualToAnchor:vis.leadingAnchor],
            [clip.trailingAnchor constraintEqualToAnchor:vis.trailingAnchor],
            [_label.centerXAnchor constraintEqualToAnchor:vis.centerXAnchor],
            [_label.centerYAnchor constraintEqualToAnchor:vis.centerYAnchor],
            [_label.leadingAnchor constraintGreaterThanOrEqualToAnchor:vis.leadingAnchor constant:3],
            [_label.trailingAnchor constraintLessThanOrEqualToAnchor:vis.trailingAnchor constant:-3],
        ]];
    }
    return self;
}
- (void)applyVisualOpacity:(CGFloat)opacity {
    CGFloat clamped = fmin(1.0, fmax(0.0, opacity));
    _visualOpacity = clamped;
    self.alpha = 1.0;
    self.backgroundColor = UIColor.clearColor;
    self.visualContainer.alpha = clamped;
    self.visualContainer.hidden = (clamped <= 0.001);
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat r = self.isCircular ? MIN(self.bounds.size.width, self.bounds.size.height) * 0.5 : MIN(self.bounds.size.height * 0.44, 14.0);
    ShimApplyContinuousRadius(self, r);
    ShimApplyContinuousRadius(self.glassClipView, r);
    self.sheenLayer.frame = self.glassClipView.bounds;
}
- (void)setPressedState:(BOOL)down {
    if (_isDown == down) return;
    _isDown = down;
    UIColor *ac = self.accentColor ?: ShimSpatialTeal();
    BOOL blindZero = (_visualOpacity <= 0.001);
    if (blindZero) {
        self.visualContainer.alpha = 0.0;
        self.visualContainer.hidden = YES;
        self.transform = CGAffineTransformIdentity;
    } else {
        [UIView animateWithDuration:(down ? 0.07 : 0.22)
                              delay:0
                            options:(UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState)
                         animations:^{
            self.glassClipView.backgroundColor = down
                ? [ac colorWithAlphaComponent:0.52]
                : [UIColor colorWithRed:0.06 green:0.09 blue:0.14 alpha:(UIAccessibilityIsReduceTransparencyEnabled() ? 0.88 : 0.58)];
            self.glassClipView.layer.borderColor = down
                ? ac.CGColor
                : [ac colorWithAlphaComponent:0.46].CGColor;
            self.glassClipView.layer.borderWidth = down ? 1.6 : 1.0;
            self.transform = down ? CGAffineTransformMakeScale(0.90, 0.90) : CGAffineTransformIdentity;
        } completion:nil];
    }
    if (down) ShimPadHapticForControl(self.controlID);
    GCControllerButtonInput *btn = ShimResolveButton(gVirtualGC.extendedGamepad, self.controlID);
    ShimDispatchVirtualButton(btn, down ? 1.0f : 0.0f);
}
- (void)setAccentColor:(UIColor *)accentColor {
    _accentColor = accentColor ?: ShimSpatialTeal();
    if (!_isDown) {
        self.glassClipView.layer.borderColor = [_accentColor colorWithAlphaComponent:0.46].CGColor;
    }
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (!self.trackedTouch) {
        self.trackedTouch = touches.anyObject;
        [self setPressedState:YES];
    }
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.trackedTouch && [touches containsObject:self.trackedTouch]) {
        self.trackedTouch = nil;
        [self setPressedState:NO];
    }
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self touchesEnded:touches withEvent:event];
}
@end

@interface ShimVirtualStickView : UIView
@property (nonatomic) BOOL isRightStick;
@property (nonatomic, strong) UIView *visualContainer;
@property (nonatomic, strong) UIView *wellClip;
@property (nonatomic, strong) CAShapeLayer *ticksLayer;
@property (nonatomic, strong) UIView *knob;
@property (nonatomic, strong) UIView *knobInnerRing;
@property (nonatomic, strong) UILabel *tagLabel;
@property (nonatomic, strong) UITouch *trackedTouch;
@property (nonatomic) CGFloat visualOpacity;
@property (nonatomic) CGPoint offset;
@property (nonatomic) BOOL engaged;
- (void)applyVisualOpacity:(CGFloat)opacity;
@end

@implementation ShimVirtualStickView
- (instancetype)initWithRightStick:(BOOL)rightStick {
    if ((self = [super initWithFrame:CGRectZero])) {
        _isRightStick = rightStick;
        _visualOpacity = 1.0;
        self.backgroundColor = UIColor.clearColor;
        self.alpha = 1.0;
        self.clipsToBounds = NO;

        UIView *vis = [UIView new];
        vis.translatesAutoresizingMaskIntoConstraints = NO;
        vis.userInteractionEnabled = NO;
        vis.backgroundColor = UIColor.clearColor;
        [self addSubview:vis];
        _visualContainer = vis;

        UIView *wc = [UIView new];
        wc.translatesAutoresizingMaskIntoConstraints = NO;
        wc.clipsToBounds = YES;
        wc.userInteractionEnabled = NO;
        wc.backgroundColor = [UIColor colorWithRed:0.05 green:0.08 blue:0.13 alpha:(UIAccessibilityIsReduceTransparencyEnabled() ? 0.80 : 0.48)];
        wc.layer.borderWidth = 1.0;
        wc.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
        [vis addSubview:wc];
        _wellClip = wc;

        CAShapeLayer *ticks = [CAShapeLayer layer];
        ticks.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
        ticks.fillColor = UIColor.clearColor.CGColor;
        ticks.lineWidth = 1.0;
        [wc.layer addSublayer:ticks];
        _ticksLayer = ticks;

        _tagLabel = [UILabel new];
        _tagLabel.text = rightStick ? @"R" : @"L";
        _tagLabel.font = [UIFont monospacedSystemFontOfSize:9.5 weight:UIFontWeightBold];
        _tagLabel.textColor = [UIColor colorWithWhite:0.86 alpha:0.46];
        _tagLabel.textAlignment = NSTextAlignmentCenter;
        _tagLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [wc addSubview:_tagLabel];

        UIView *k = [UIView new];
        k.backgroundColor = [UIColor colorWithRed:0.15 green:0.20 blue:0.27 alpha:0.84];
        k.layer.borderWidth = 1.35;
        k.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.56].CGColor;
        k.userInteractionEnabled = NO;
        [vis addSubview:k];
        _knob = k;

        UIView *ir = [UIView new];
        ir.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.12 alpha:0.46];
        ir.layer.borderWidth = 0.75;
        ir.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
        ir.userInteractionEnabled = NO;
        [k addSubview:ir];
        _knobInnerRing = ir;

        [NSLayoutConstraint activateConstraints:@[
            [vis.topAnchor constraintEqualToAnchor:self.topAnchor],
            [vis.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [vis.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [vis.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [wc.topAnchor constraintEqualToAnchor:vis.topAnchor],
            [wc.bottomAnchor constraintEqualToAnchor:vis.bottomAnchor],
            [wc.leadingAnchor constraintEqualToAnchor:vis.leadingAnchor],
            [wc.trailingAnchor constraintEqualToAnchor:vis.trailingAnchor],
            [_tagLabel.centerXAnchor constraintEqualToAnchor:wc.centerXAnchor],
            [_tagLabel.bottomAnchor constraintEqualToAnchor:wc.bottomAnchor constant:-5],
        ]];
    }
    return self;
}
- (void)applyVisualOpacity:(CGFloat)opacity {
    CGFloat clamped = fmin(1.0, fmax(0.0, opacity));
    _visualOpacity = clamped;
    self.alpha = 1.0;
    self.backgroundColor = UIColor.clearColor;
    self.visualContainer.alpha = clamped;
    self.visualContainer.hidden = (clamped <= 0.001);
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    _wellClip.layer.cornerRadius = w * 0.5;
    _ticksLayer.frame = _wellClip.bounds;
    UIBezierPath *tp = [UIBezierPath bezierPath];
    CGFloat cx = w * 0.5, cy = w * 0.5;
    CGFloat rOut = w * 0.5 - 4.0, rIn = rOut - 5.0;
    [tp moveToPoint:CGPointMake(cx, cy - rOut)]; [tp addLineToPoint:CGPointMake(cx, cy - rIn)];
    [tp moveToPoint:CGPointMake(cx, cy + rOut)]; [tp addLineToPoint:CGPointMake(cx, cy + rIn)];
    [tp moveToPoint:CGPointMake(cx - rOut, cy)]; [tp addLineToPoint:CGPointMake(cx - rIn, cy)];
    [tp moveToPoint:CGPointMake(cx + rOut, cy)]; [tp addLineToPoint:CGPointMake(cx + rIn, cy)];
    _ticksLayer.path = tp.CGPath;

    CGFloat kw = round(w * 0.45);
    _knob.frame = CGRectMake((w - kw) * 0.5 + self.offset.x, (w - kw) * 0.5 + self.offset.y, kw, kw);
    _knob.layer.cornerRadius = kw * 0.5;
    CGFloat iw = round(kw * 0.62);
    _knobInnerRing.frame = CGRectMake((kw - iw) * 0.5, (kw - iw) * 0.5, iw, iw);
    _knobInnerRing.layer.cornerRadius = iw * 0.5;
}
- (void)updateForPoint:(CGPoint)pt {
    CGFloat r = MAX(14.0, self.bounds.size.width * 0.36);
    CGPoint center = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    CGFloat dx = pt.x - center.x;
    CGFloat dy = pt.y - center.y;
    CGFloat dist = hypot(dx, dy);
    if (dist > r) {
        dx = dx * (r / dist);
        dy = dy * (r / dist);
    }
    self.offset = CGPointMake(dx, dy);
    [self setNeedsLayout];

    float nx = (float)(dx / r);
    float ny = (float)(-dy / r); // UIKit +Y down -> GameController +Y up
    if (fabsf(nx) < 0.08f && fabsf(ny) < 0.08f) { nx = 0.0f; ny = 0.0f; }
    GCExtendedGamepad *gp = gVirtualGC.extendedGamepad;
    ShimDispatchVirtualPad(self.isRightStick ? gp.rightThumbstick : gp.leftThumbstick, nx, ny);
}
- (void)setStickEngaged:(BOOL)engaged {
    if (_engaged == engaged) return;
    _engaged = engaged;
    if (_visualOpacity <= 0.001) {
        self.visualContainer.alpha = 0.0;
        self.visualContainer.hidden = YES;
        return;
    }
    UIColor *ac = ShimSpatialTeal();
    _knob.backgroundColor = engaged
        ? [ac colorWithAlphaComponent:0.60]
        : [UIColor colorWithRed:0.15 green:0.20 blue:0.27 alpha:0.84];
    _knob.layer.borderColor = engaged ? ac.CGColor : [UIColor colorWithWhite:1.0 alpha:0.56].CGColor;
    _knob.transform = engaged ? CGAffineTransformMakeScale(1.06, 1.06) : CGAffineTransformIdentity;
}
- (void)resetStick {
    self.trackedTouch = nil;
    self.offset = CGPointZero;
    [self setStickEngaged:NO];
    [self setNeedsLayout];
    GCExtendedGamepad *gp = gVirtualGC.extendedGamepad;
    ShimDispatchVirtualPad(self.isRightStick ? gp.rightThumbstick : gp.leftThumbstick, 0.0f, 0.0f);
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (!self.trackedTouch) {
        self.trackedTouch = touches.anyObject;
        [self setStickEngaged:YES];
        [self updateForPoint:[self.trackedTouch locationInView:self]];
    }
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.trackedTouch && [touches containsObject:self.trackedTouch]) {
        [self updateForPoint:[self.trackedTouch locationInView:self]];
    }
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.trackedTouch && [touches containsObject:self.trackedTouch]) [self resetStick];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self touchesEnded:touches withEvent:event];
}
@end

@interface ShimVirtualDPadView : UIView
@property (nonatomic, strong) UIView *visualContainer;
@property (nonatomic, strong) UIView *basePlate;
@property (nonatomic, strong) UIView *crossGlassHost;
@property (nonatomic, strong) CAShapeLayer *crossMaskLayer;
@property (nonatomic, strong) CAShapeLayer *crossStrokeLayer;
@property (nonatomic, strong) UIView *centerDimple;
@property (nonatomic, strong) UIImageView *upIv;
@property (nonatomic, strong) UIImageView *downIv;
@property (nonatomic, strong) UIImageView *leftIv;
@property (nonatomic, strong) UIImageView *rightIv;
@property (nonatomic, strong) UITouch *trackedTouch;
@property (nonatomic) CGFloat visualOpacity;
@property (nonatomic) float lastX;
@property (nonatomic) float lastY;
- (void)applyVisualOpacity:(CGFloat)opacity;
@end

@implementation ShimVirtualDPadView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _visualOpacity = 1.0;
        self.backgroundColor = UIColor.clearColor;
        self.alpha = 1.0;

        UIView *vis = [UIView new];
        vis.translatesAutoresizingMaskIntoConstraints = NO;
        vis.userInteractionEnabled = NO;
        vis.backgroundColor = UIColor.clearColor;
        [self addSubview:vis];
        _visualContainer = vis;

        UIView *plate = [UIView new];
        plate.translatesAutoresizingMaskIntoConstraints = NO;
        plate.userInteractionEnabled = NO;
        plate.backgroundColor = [UIColor colorWithRed:0.04 green:0.06 blue:0.10 alpha:0.28];
        plate.layer.borderWidth = 0.75;
        plate.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
        [vis addSubview:plate];
        _basePlate = plate;

        UIView *host = [UIView new];
        host.translatesAutoresizingMaskIntoConstraints = NO;
        host.userInteractionEnabled = NO;
        host.backgroundColor = [UIColor colorWithRed:0.06 green:0.09 blue:0.14 alpha:(UIAccessibilityIsReduceTransparencyEnabled() ? 0.88 : 0.58)];
        [vis addSubview:host];
        _crossGlassHost = host;

        CAShapeLayer *mask = [CAShapeLayer layer];
        host.layer.mask = mask;
        _crossMaskLayer = mask;

        CAShapeLayer *stroke = [CAShapeLayer layer];
        stroke.fillColor = UIColor.clearColor.CGColor;
        stroke.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
        stroke.lineWidth = 1.0;
        [vis.layer addSublayer:stroke];
        _crossStrokeLayer = stroke;

        UIView *dimple = [UIView new];
        dimple.translatesAutoresizingMaskIntoConstraints = NO;
        dimple.backgroundColor = [UIColor colorWithRed:0.03 green:0.04 blue:0.07 alpha:0.42];
        dimple.layer.cornerRadius = 6.0;
        dimple.layer.borderWidth = 0.75;
        dimple.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
        dimple.userInteractionEnabled = NO;
        [vis addSubview:dimple];
        _centerDimple = dimple;

        _upIv = [self makeChevron:@"chevron.up"];
        _downIv = [self makeChevron:@"chevron.down"];
        _leftIv = [self makeChevron:@"chevron.left"];
        _rightIv = [self makeChevron:@"chevron.right"];
        [vis addSubview:_upIv];
        [vis addSubview:_downIv];
        [vis addSubview:_leftIv];
        [vis addSubview:_rightIv];

        [NSLayoutConstraint activateConstraints:@[
            [vis.topAnchor constraintEqualToAnchor:self.topAnchor],
            [vis.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [vis.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [vis.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [plate.topAnchor constraintEqualToAnchor:vis.topAnchor],
            [plate.bottomAnchor constraintEqualToAnchor:vis.bottomAnchor],
            [plate.leadingAnchor constraintEqualToAnchor:vis.leadingAnchor],
            [plate.trailingAnchor constraintEqualToAnchor:vis.trailingAnchor],
            [host.topAnchor constraintEqualToAnchor:vis.topAnchor],
            [host.bottomAnchor constraintEqualToAnchor:vis.bottomAnchor],
            [host.leadingAnchor constraintEqualToAnchor:vis.leadingAnchor],
            [host.trailingAnchor constraintEqualToAnchor:vis.trailingAnchor],
            [dimple.centerXAnchor constraintEqualToAnchor:vis.centerXAnchor],
            [dimple.centerYAnchor constraintEqualToAnchor:vis.centerYAnchor],
            [dimple.widthAnchor constraintEqualToConstant:12],
            [dimple.heightAnchor constraintEqualToConstant:12],
            [_upIv.topAnchor constraintEqualToAnchor:vis.topAnchor constant:8],
            [_upIv.centerXAnchor constraintEqualToAnchor:vis.centerXAnchor],
            [_downIv.bottomAnchor constraintEqualToAnchor:vis.bottomAnchor constant:-8],
            [_downIv.centerXAnchor constraintEqualToAnchor:vis.centerXAnchor],
            [_leftIv.leadingAnchor constraintEqualToAnchor:vis.leadingAnchor constant:8],
            [_leftIv.centerYAnchor constraintEqualToAnchor:vis.centerYAnchor],
            [_rightIv.trailingAnchor constraintEqualToAnchor:vis.trailingAnchor constant:-8],
            [_rightIv.centerYAnchor constraintEqualToAnchor:vis.centerYAnchor],
        ]];
    }
    return self;
}
- (void)applyVisualOpacity:(CGFloat)opacity {
    CGFloat clamped = fmin(1.0, fmax(0.0, opacity));
    _visualOpacity = clamped;
    self.alpha = 1.0;
    self.backgroundColor = UIColor.clearColor;
    self.visualContainer.alpha = clamped;
    self.visualContainer.hidden = (clamped <= 0.001);
}
- (UIImageView *)makeChevron:(NSString *)sym {
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:11.5 weight:UIImageSymbolWeightBold];
    UIImageView *iv = [[UIImageView alloc] initWithImage:[[UIImage systemImageNamed:sym withConfiguration:cfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    iv.translatesAutoresizingMaskIntoConstraints = NO;
    iv.tintColor = [UIColor colorWithWhite:0.90 alpha:0.78];
    iv.userInteractionEnabled = NO;
    return iv;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    self.layer.cornerRadius = MIN(w, h) * 0.5;
    _basePlate.layer.cornerRadius = MIN(w, h) * 0.5;
    _crossMaskLayer.frame = _crossGlassHost.bounds;
    _crossStrokeLayer.frame = self.visualContainer.bounds;

    // Sculpted Plus/Cross polygon inside pad bounds
    CGFloat pad = 4.0;
    CGFloat arm = round(w * 0.34);
    CGFloat x0 = pad, x3 = w - pad;
    CGFloat x1 = (w - arm) * 0.5, x2 = (w + arm) * 0.5;
    CGFloat y0 = pad, y3 = h - pad;
    CGFloat y1 = (h - arm) * 0.5, y2 = (h + arm) * 0.5;
    CGFloat cr = 6.0;

    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(x1 + cr, y0)];
    [p addLineToPoint:CGPointMake(x2 - cr, y0)];
    [p addQuadCurveToPoint:CGPointMake(x2, y0 + cr) controlPoint:CGPointMake(x2, y0)];
    [p addLineToPoint:CGPointMake(x2, y1)];
    [p addLineToPoint:CGPointMake(x3 - cr, y1)];
    [p addQuadCurveToPoint:CGPointMake(x3, y1 + cr) controlPoint:CGPointMake(x3, y1)];
    [p addLineToPoint:CGPointMake(x3, y2 - cr)];
    [p addQuadCurveToPoint:CGPointMake(x3 - cr, y2) controlPoint:CGPointMake(x3, y2)];
    [p addLineToPoint:CGPointMake(x2, y2)];
    [p addLineToPoint:CGPointMake(x2, y3 - cr)];
    [p addQuadCurveToPoint:CGPointMake(x2 - cr, y3) controlPoint:CGPointMake(x2, y3)];
    [p addLineToPoint:CGPointMake(x1 + cr, y3)];
    [p addQuadCurveToPoint:CGPointMake(x1, y3 - cr) controlPoint:CGPointMake(x1, y3)];
    [p addLineToPoint:CGPointMake(x1, y2)];
    [p addLineToPoint:CGPointMake(x0 + cr, y2)];
    [p addQuadCurveToPoint:CGPointMake(x0, y2 - cr) controlPoint:CGPointMake(x0, y2)];
    [p addLineToPoint:CGPointMake(x0, y1 + cr)];
    [p addQuadCurveToPoint:CGPointMake(x0 + cr, y1) controlPoint:CGPointMake(x0, y1)];
    [p addLineToPoint:CGPointMake(x1, y1)];
    [p addLineToPoint:CGPointMake(x1, y0 + cr)];
    [p addQuadCurveToPoint:CGPointMake(x1 + cr, y0) controlPoint:CGPointMake(x1, y0)];
    [p closePath];

    _crossMaskLayer.path = p.CGPath;
    _crossStrokeLayer.path = p.CGPath;
}
- (void)applyPoint:(CGPoint)pt {
    CGPoint c = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    CGFloat dx = pt.x - c.x, dy = pt.y - c.y;
    CGFloat r = MAX(10.0, self.bounds.size.width * 0.14);
    float nx = (fabs(dx) > r) ? (dx > 0 ? 1.0f : -1.0f) : 0.0f;
    float ny = (fabs(dy) > r) ? (dy < 0 ? 1.0f : -1.0f) : 0.0f;
    if (nx == 0.0f && ny == 0.0f) {
        if (fabs(dx) >= fabs(dy)) nx = (dx >= 0 ? 1.0f : -1.0f);
        else ny = (dy <= 0 ? 1.0f : -1.0f);
    }
    if (nx != self.lastX || ny != self.lastY) {
        ShimHapticsPlayButtonPress((int)SHIM_HBTN_DPAD, 1.0f);
        self.lastX = nx; self.lastY = ny;
        UIColor *hi = ShimSpatialTeal();
        UIColor *dim = [UIColor colorWithWhite:0.90 alpha:0.78];
        _upIv.tintColor = (ny > 0) ? hi : dim;
        _downIv.tintColor = (ny < 0) ? hi : dim;
        _leftIv.tintColor = (nx < 0) ? hi : dim;
        _rightIv.tintColor = (nx > 0) ? hi : dim;
        _crossStrokeLayer.strokeColor = [hi colorWithAlphaComponent:0.78].CGColor;
        ShimDispatchVirtualPad(gVirtualGC.extendedGamepad.dpad, nx, ny);
    }
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (!self.trackedTouch) {
        self.trackedTouch = touches.anyObject;
        [self applyPoint:[self.trackedTouch locationInView:self]];
    }
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.trackedTouch && [touches containsObject:self.trackedTouch]) {
        [self applyPoint:[self.trackedTouch locationInView:self]];
    }
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.trackedTouch && [touches containsObject:self.trackedTouch]) {
        self.trackedTouch = nil;
        self.lastX = 0.0f; self.lastY = 0.0f;
        UIColor *dim = [UIColor colorWithWhite:0.90 alpha:0.78];
        _upIv.tintColor = dim; _downIv.tintColor = dim;
        _leftIv.tintColor = dim; _rightIv.tintColor = dim;
        _crossStrokeLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
        ShimDispatchVirtualPad(gVirtualGC.extendedGamepad.dpad, 0.0f, 0.0f);
    }
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self touchesEnded:touches withEvent:event];
}
@end

@interface ShimVirtualPadView : UIView
@property (nonatomic, strong) ShimVirtualButtonView *ltBtn;
@property (nonatomic, strong) ShimVirtualButtonView *lbBtn;
@property (nonatomic, strong) ShimVirtualButtonView *l3Btn;
@property (nonatomic, strong) ShimVirtualButtonView *r3Btn;
@property (nonatomic, strong) ShimVirtualButtonView *rbBtn;
@property (nonatomic, strong) ShimVirtualButtonView *rtBtn;
@property (nonatomic, strong) ShimVirtualButtonView *btnA;
@property (nonatomic, strong) ShimVirtualButtonView *btnB;
@property (nonatomic, strong) ShimVirtualButtonView *btnX;
@property (nonatomic, strong) ShimVirtualButtonView *btnY;
@property (nonatomic, strong) ShimVirtualButtonView *optBtn;
@property (nonatomic, strong) ShimVirtualButtonView *menuBtn;
@property (nonatomic, strong) ShimVirtualStickView *leftStick;
@property (nonatomic, strong) ShimVirtualStickView *rightStick;
@property (nonatomic, strong) ShimVirtualDPadView *dpad;
@property (nonatomic) BOOL editMode;
@property (nonatomic) BOOL editingPerGameScope;
@property (nonatomic, copy, nullable) NSString *selectedEditKey;
@property (nonatomic, copy, nullable) void (^onEditStateChanged)(void);
- (void)applyLayoutKind:(ShimPadLayoutKind)kind;
- (void)reloadActiveProfilePrefs;
- (BOOL)canUsePerGameScope;
- (BOOL)activeGameHasOverride;
- (void)setEditingScopePerGame:(BOOL)perGame;
- (void)followGlobalProfile;
- (void)adjustSelectedScaleBy:(CGFloat)delta;
- (void)adjustGlobalScaleBy:(CGFloat)delta;
- (void)setPadAlphaDirect:(CGFloat)alpha;
- (void)setGlobalScaleDirect:(CGFloat)scale;
- (void)cyclePadAlpha;
- (void)resetCustomLayout;
- (CGFloat)selectedScaleValue;
- (CGFloat)globalScaleValue;
- (CGFloat)padAlphaValue;
- (NSString *)selectedDisplayName;
@end

@implementation ShimVirtualPadView {
    NSMutableDictionary<NSString *, NSDictionary *> *_customControls;
    CGFloat _globalScale;
    CGFloat _padAlpha;
    UIView *_editOverlayView;
    CAShapeLayer *_editSelectionBorder;
    NSString *_draggingKey;
    CGPoint _dragStartCenter;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.multipleTouchEnabled = YES;
        self.backgroundColor = UIColor.clearColor;
        _customControls = [NSMutableDictionary new];
        _globalScale = 1.0;
        _padAlpha = 1.0;

        _ltBtn = [[ShimVirtualButtonView alloc] initWithControlID:ShimPadCtrlL2 circular:NO];
        _lbBtn = [[ShimVirtualButtonView alloc] initWithControlID:ShimPadCtrlL1 circular:NO];
        _l3Btn = [[ShimVirtualButtonView alloc] initWithControlID:ShimPadCtrlL3 circular:YES];
        _r3Btn = [[ShimVirtualButtonView alloc] initWithControlID:ShimPadCtrlR3 circular:YES];
        _rbBtn = [[ShimVirtualButtonView alloc] initWithControlID:ShimPadCtrlR1 circular:NO];
        _rtBtn = [[ShimVirtualButtonView alloc] initWithControlID:ShimPadCtrlR2 circular:NO];
        _btnA = [[ShimVirtualButtonView alloc] initWithControlID:ShimPadCtrlA circular:YES];
        _btnB = [[ShimVirtualButtonView alloc] initWithControlID:ShimPadCtrlB circular:YES];
        _btnX = [[ShimVirtualButtonView alloc] initWithControlID:ShimPadCtrlX circular:YES];
        _btnY = [[ShimVirtualButtonView alloc] initWithControlID:ShimPadCtrlY circular:YES];
        _optBtn = [[ShimVirtualButtonView alloc] initWithControlID:ShimPadCtrlOptions circular:NO];
        _menuBtn = [[ShimVirtualButtonView alloc] initWithControlID:ShimPadCtrlMenu circular:NO];
        _leftStick = [[ShimVirtualStickView alloc] initWithRightStick:NO];
        _rightStick = [[ShimVirtualStickView alloc] initWithRightStick:YES];
        _dpad = [[ShimVirtualDPadView alloc] initWithFrame:CGRectZero];

        for (UIView *v in @[_ltBtn, _lbBtn, _l3Btn, _r3Btn, _rbBtn, _rtBtn,
                             _btnA, _btnB, _btnX, _btnY, _optBtn, _menuBtn,
                             _leftStick, _rightStick, _dpad]) {
            [self addSubview:v];
        }

        _editOverlayView = [[UIView alloc] initWithFrame:self.bounds];
        _editOverlayView.backgroundColor = [UIColor colorWithRed:0.04 green:0.06 blue:0.10 alpha:0.22];
        _editOverlayView.hidden = YES;
        _editOverlayView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleEditTap:)];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleEditPan:)];
        pan.maximumNumberOfTouches = 1;
        [_editOverlayView addGestureRecognizer:tap];
        [_editOverlayView addGestureRecognizer:pan];

        _editSelectionBorder = [CAShapeLayer layer];
        _editSelectionBorder.fillColor = [ShimSpatialTeal() colorWithAlphaComponent:0.12].CGColor;
        _editSelectionBorder.strokeColor = ShimSpatialTeal().CGColor;
        _editSelectionBorder.lineWidth = 2.0;
        _editSelectionBorder.lineDashPattern = @[@5, @4];
        [_editOverlayView.layer addSublayer:_editSelectionBorder];
        [self addSubview:_editOverlayView];

        [self reloadActiveProfilePrefs];
        [self applyLayoutKind:ShimParsePadLayout(ShimVirtualPadGetLayout())];
    }
    return self;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.editMode && _editOverlayView && !_editOverlayView.hidden) {
        return [super hitTest:point withEvent:event];
    }
    UIView *hit = [super hitTest:point withEvent:event];
    return (hit == self) ? nil : hit;
}

- (NSDictionary<NSString *, UIView *> *)controlViewMap {
    return @{
        @"lt": _ltBtn, @"lb": _lbBtn, @"l3": _l3Btn,
        @"r3": _r3Btn, @"rb": _rbBtn, @"rt": _rtBtn,
        @"ls": _leftStick, @"dpad": _dpad, @"rs": _rightStick,
        @"a": _btnA, @"b": _btnB, @"x": _btnX, @"y": _btnY,
        @"opt": _optBtn, @"menu": _menuBtn,
    };
}

- (NSArray<NSString *> *)orderedControlKeys {
    return @[@"lt", @"lb", @"l3", @"r3", @"rb", @"rt", @"ls", @"dpad", @"rs", @"a", @"b", @"x", @"y", @"opt", @"menu"];
}

- (NSString *)displayNameForControlKey:(NSString *)key {
    if (!key.length) return ShimOverlayLoc(@"未选按键", @"No Selection");
    UIView *v = [self controlViewMap][key];
    if ([v isKindOfClass:ShimVirtualButtonView.class]) {
        NSString *t = ((ShimVirtualButtonView *)v).label.text;
        if (t.length) return t;
    }
    if ([key isEqualToString:@"ls"]) return ShimOverlayLoc(@"左摇杆", @"L-Stick");
    if ([key isEqualToString:@"rs"]) return ShimOverlayLoc(@"右摇杆", @"R-Stick");
    if ([key isEqualToString:@"dpad"]) return ShimOverlayLoc(@"十字键", @"D-Pad");
    return key.uppercaseString;
}

- (void)loadGeometryFromDict:(NSDictionary *)saved {
    NSDictionary *norm = ShimVPadNormalizedGeometry(saved);
    [_customControls removeAllObjects];
    _globalScale = [norm[@"globalScale"] doubleValue];
    _padAlpha = [norm[@"padAlpha"] doubleValue];
    NSDictionary *ctrls = norm[@"controls"];
    if ([ctrls isKindOfClass:NSDictionary.class]) {
        [ctrls enumerateKeysAndObjectsUsingBlock:^(id k, id obj, __unused BOOL *stop) {
            if ([k isKindOfClass:NSString.class] && [obj isKindOfClass:NSDictionary.class]) {
                _customControls[(NSString *)k] = [obj copy];
            }
        }];
    }
}

- (NSDictionary *)currentGeometryDict {
    return @{
        @"globalScale": @(_globalScale),
        @"padAlpha": @(_padAlpha),
        @"controls": [_customControls copy],
    };
}

- (BOOL)canUsePerGameScope {
    return gActivePadGameId.length > 0;
}

- (BOOL)activeGameHasOverride {
    return gActivePadGameId.length > 0 && ShimVPadHasGameOverride(NSUserDefaults.standardUserDefaults, gActivePadGameId);
}

- (void)reloadActiveProfilePrefs {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    BOOL hasOv = (gActivePadGameId.length > 0 && ShimVPadHasGameOverride(ud, gActivePadGameId));
    self.editingPerGameScope = hasOv;
    [self loadGeometryFromDict:ShimVPadResolveGeometry(ud, gActivePadGameId)];
    [self setNeedsLayout];
    [self layoutIfNeeded];
}

- (void)saveCustomLayoutPrefs {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSDictionary *payload = [self currentGeometryDict];
    if (self.editingPerGameScope && gActivePadGameId.length) {
        ShimVPadSaveGameProfile(ud, gActivePadGameId, gActivePadGameName, nil, payload);
    } else {
        ShimVPadSaveGlobalGeometry(ud, payload);
    }
}

- (void)setEditingScopePerGame:(BOOL)perGame {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if (perGame && !gActivePadGameId.length) perGame = NO;
    if (perGame) {
        if (!ShimVPadHasGameOverride(ud, gActivePadGameId)) {
            NSString *curStyle = ShimVirtualPadGetLayout();
            ShimVPadSaveGameProfile(ud, gActivePadGameId, gActivePadGameName, curStyle, [self currentGeometryDict]);
        }
        self.editingPerGameScope = YES;
        [self loadGeometryFromDict:ShimVPadResolveGeometry(ud, gActivePadGameId)];
        [self applyLayoutKind:ShimParsePadLayout(ShimVPadResolveStyle(ud, gActivePadGameId))];
    } else {
        self.editingPerGameScope = NO;
        [self loadGeometryFromDict:ShimVPadGetGlobalGeometry(ud)];
        [self applyLayoutKind:ShimParsePadLayout(ShimVPadGetGlobalStyle(ud))];
    }
    [self setNeedsLayout];
    [self layoutIfNeeded];
    if (self.onEditStateChanged) self.onEditStateChanged();
}

- (void)followGlobalProfile {
    if (gActivePadGameId.length) {
        ShimVPadClearGameOverride(NSUserDefaults.standardUserDefaults, gActivePadGameId);
    }
    [self setEditingScopePerGame:NO];
    [NSNotificationCenter.defaultCenter postNotificationName:kShimPadLayoutNotif object:nil];
}

- (void)setEditMode:(BOOL)editMode {
    if (_editMode == editMode) return;
    _editMode = editMode;
    _editOverlayView.hidden = !editMode;
    if (editMode) {
        [self reloadActiveProfilePrefs];
        [self bringSubviewToFront:_editOverlayView];
        if (!self.selectedEditKey.length) self.selectedEditKey = @"a";
    } else {
        _draggingKey = nil;
        [self saveCustomLayoutPrefs];
        [self reloadActiveProfilePrefs];
        [self applyLayoutKind:ShimParsePadLayout(ShimVirtualPadGetLayout())];
    }
    [self setNeedsLayout];
    [self layoutIfNeeded];
    [self refreshEditSelectionOverlay];
    if (self.onEditStateChanged) self.onEditStateChanged();
}

- (CGFloat)selectedScaleValue {
    if (!self.selectedEditKey.length) return 1.0;
    NSNumber *s = _customControls[self.selectedEditKey][@"scale"];
    return [s isKindOfClass:NSNumber.class] ? fmin(1.60, fmax(0.65, s.doubleValue)) : 1.0;
}

- (CGFloat)globalScaleValue { return _globalScale; }
- (CGFloat)padAlphaValue { return _padAlpha; }

- (NSString *)selectedDisplayName {
    return [self displayNameForControlKey:self.selectedEditKey];
}

- (void)adjustSelectedScaleBy:(CGFloat)delta {
    if (!self.selectedEditKey.length) self.selectedEditKey = @"a";
    NSMutableDictionary *entry = [_customControls[self.selectedEditKey] ?: @{} mutableCopy];
    CGFloat cur = [entry[@"scale"] isKindOfClass:NSNumber.class] ? [entry[@"scale"] doubleValue] : 1.0;
    CGFloat next = round(fmin(1.60, fmax(0.65, cur + delta)) * 20.0) / 20.0;
    entry[@"scale"] = @(next);
    _customControls[self.selectedEditKey] = [entry copy];
    [self saveCustomLayoutPrefs];
    [self setNeedsLayout];
    [self layoutIfNeeded];
    if (self.onEditStateChanged) self.onEditStateChanged();
}

- (void)adjustGlobalScaleBy:(CGFloat)delta {
    [self setGlobalScaleDirect:(_globalScale + delta)];
}

- (void)setGlobalScaleDirect:(CGFloat)scale {
    _globalScale = round(fmin(1.50, fmax(0.60, scale)) * 100.0) / 100.0;
    [self saveCustomLayoutPrefs];
    [self setNeedsLayout];
    [self layoutIfNeeded];
    if (self.onEditStateChanged) self.onEditStateChanged();
}

- (void)setPadAlphaDirect:(CGFloat)alpha {
    _padAlpha = fmin(1.0, fmax(0.0, alpha));
    [self saveCustomLayoutPrefs];
    [self setNeedsLayout];
    [self layoutIfNeeded];
    if (self.onEditStateChanged) self.onEditStateChanged();
}

- (void)cyclePadAlpha {
    if (_padAlpha > 0.85) _padAlpha = 0.70;
    else if (_padAlpha > 0.58) _padAlpha = 0.35;
    else if (_padAlpha > 0.15) _padAlpha = 0.0;
    else _padAlpha = 1.0;
    [self saveCustomLayoutPrefs];
    [self setNeedsLayout];
    [self layoutIfNeeded];
    if (self.onEditStateChanged) self.onEditStateChanged();
}

- (void)resetCustomLayout {
    [_customControls removeAllObjects];
    _globalScale = 1.0;
    _padAlpha = 1.0;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if (self.editingPerGameScope && gActivePadGameId.length) {
        ShimVPadSaveGameProfile(ud, gActivePadGameId, gActivePadGameName, nil, @{@"globalScale": @(1.0), @"padAlpha": @(1.0), @"controls": @{}});
    } else {
        ShimVPadClearGlobalGeometry(ud);
    }
    [self setNeedsLayout];
    [self layoutIfNeeded];
    if (self.onEditStateChanged) self.onEditStateChanged();
}

- (nullable NSString *)controlKeyAtPoint:(CGPoint)pt {
    NSDictionary<NSString *, UIView *> *map = [self controlViewMap];
    NSString *bestKey = nil;
    CGFloat bestDist = CGFLOAT_MAX;
    for (NSString *k in [self orderedControlKeys]) {
        UIView *v = map[k];
        CGRect hitRect = CGRectInset(v.frame, -12.0, -12.0);
        if (CGRectContainsPoint(hitRect, pt)) {
            CGFloat d = hypot(pt.x - CGRectGetMidX(v.frame), pt.y - CGRectGetMidY(v.frame));
            if (d < bestDist) {
                bestDist = d;
                bestKey = k;
            }
        }
    }
    return bestKey;
}

- (void)refreshEditSelectionOverlay {
    _editOverlayView.frame = self.bounds;
    if (!self.editMode || !self.selectedEditKey.length) {
        _editSelectionBorder.path = NULL;
        return;
    }
    UIView *v = [self controlViewMap][self.selectedEditKey];
    if (!v) {
        _editSelectionBorder.path = NULL;
        return;
    }
    CGRect box = CGRectInset(v.frame, -5.0, -5.0);
    CGFloat cr = MIN(16.0, MIN(box.size.width, box.size.height) * 0.35);
    _editSelectionBorder.path = [UIBezierPath bezierPathWithRoundedRect:box cornerRadius:cr].CGPath;
}

- (void)handleEditTap:(UITapGestureRecognizer *)gr {
    CGPoint pt = [gr locationInView:self];
    NSString *k = [self controlKeyAtPoint:pt];
    if (k.length) {
        self.selectedEditKey = k;
        ShimHapticsPlayButtonPress((int)SHIM_HBTN_MENU, 0.5f);
        [self refreshEditSelectionOverlay];
        if (self.onEditStateChanged) self.onEditStateChanged();
    }
}

- (void)handleEditPan:(UIPanGestureRecognizer *)gr {
    CGPoint pt = [gr locationInView:self];
    NSDictionary<NSString *, UIView *> *map = [self controlViewMap];
    if (gr.state == UIGestureRecognizerStateBegan) {
        NSString *k = [self controlKeyAtPoint:pt];
        if (!k.length) {
            _draggingKey = nil;
            return;
        }
        self.selectedEditKey = k;
        _draggingKey = k;
        _dragStartCenter = map[k].center;
        [self refreshEditSelectionOverlay];
        if (self.onEditStateChanged) self.onEditStateChanged();
    } else if (gr.state == UIGestureRecognizerStateChanged) {
        if (!_draggingKey.length) return;
        UIView *v = map[_draggingKey];
        if (!v) return;
        CGPoint delta = [gr translationInView:self];
        UIEdgeInsets ins = self.safeAreaInsets;
        CGFloat safeL = ins.left + 10.0;
        CGFloat safeT = ins.top + 8.0;
        CGFloat safeR = self.bounds.size.width - ins.right - 10.0;
        CGFloat safeB = self.bounds.size.height - MAX(ins.bottom, 6.0) - 8.0;
        CGFloat safeW = MAX(1.0, safeR - safeL);
        CGFloat safeH = MAX(1.0, safeB - safeT);
        CGFloat hw = v.bounds.size.width * 0.5;
        CGFloat hh = v.bounds.size.height * 0.5;
        CGFloat minX = MIN(safeL + hw, (safeL + safeR) * 0.5);
        CGFloat maxX = MAX(safeR - hw, (safeL + safeR) * 0.5);
        CGFloat minY = MIN(safeT + hh, (safeT + safeB) * 0.5);
        CGFloat maxY = MAX(safeB - hh, (safeT + safeB) * 0.5);
        CGFloat nxCenter = fmin(maxX, fmax(minX, _dragStartCenter.x + delta.x));
        CGFloat nyCenter = fmin(maxY, fmax(minY, _dragStartCenter.y + delta.y));
        CGFloat normX = (nxCenter - safeL) / safeW;
        CGFloat normY = (nyCenter - safeT) / safeH;

        NSMutableDictionary *entry = [_customControls[_draggingKey] ?: @{} mutableCopy];
        entry[@"cx"] = @(normX);
        entry[@"cy"] = @(normY);
        _customControls[_draggingKey] = [entry copy];
        [self setNeedsLayout];
        [self layoutIfNeeded];
    } else if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
        if (_draggingKey.length) {
            [self saveCustomLayoutPrefs];
            _draggingKey = nil;
            if (self.onEditStateChanged) self.onEditStateChanged();
        }
    }
}

- (void)applyLayoutKind:(ShimPadLayoutKind)kind {
    UIColor *teal = ShimSpatialTeal();
    if (kind == ShimPadLayoutPS) {
        _ltBtn.label.text = @"L2";  _lbBtn.label.text = @"L1";  _l3Btn.label.text = @"L3";
        _r3Btn.label.text = @"R3";  _rbBtn.label.text = @"R1";  _rtBtn.label.text = @"R2";
        _optBtn.label.text = @"SHARE"; _menuBtn.label.text = @"OPT";
        _btnA.label.text = @"✕";  _btnA.accentColor = [UIColor colorWithRed:0.42 green:0.70 blue:1.00 alpha:1.0];
        _btnB.label.text = @"○";  _btnB.accentColor = [UIColor colorWithRed:1.00 green:0.42 blue:0.46 alpha:1.0];
        _btnX.label.text = @"□";  _btnX.accentColor = [UIColor colorWithRed:0.96 green:0.55 blue:0.84 alpha:1.0];
        _btnY.label.text = @"△";  _btnY.accentColor = [UIColor colorWithRed:0.38 green:0.88 blue:0.68 alpha:1.0];
    } else if (kind == ShimPadLayoutSwitch) {
        _ltBtn.label.text = @"ZL";  _lbBtn.label.text = @"L";   _l3Btn.label.text = @"L3";
        _r3Btn.label.text = @"R3";  _rbBtn.label.text = @"R";   _rtBtn.label.text = @"ZR";
        _optBtn.label.text = @"−";  _menuBtn.label.text = @"+";
        _btnA.label.text = @"B";  _btnA.accentColor = [UIColor colorWithRed:0.85 green:0.88 blue:0.94 alpha:1.0];
        _btnB.label.text = @"A";  _btnB.accentColor = [UIColor colorWithRed:0.98 green:0.35 blue:0.40 alpha:1.0];
        _btnX.label.text = @"Y";  _btnX.accentColor = [UIColor colorWithRed:0.85 green:0.88 blue:0.94 alpha:1.0];
        _btnY.label.text = @"X";  _btnY.accentColor = [UIColor colorWithRed:0.85 green:0.88 blue:0.94 alpha:1.0];
    } else {
        _ltBtn.label.text = @"LT";  _lbBtn.label.text = @"LB";  _l3Btn.label.text = @"LS";
        _r3Btn.label.text = @"RS";  _rbBtn.label.text = @"RB";  _rtBtn.label.text = @"RT";
        _optBtn.label.text = @"⧉"; _menuBtn.label.text = @"☰";
        _btnA.label.text = @"A";  _btnA.accentColor = [UIColor colorWithRed:0.36 green:0.88 blue:0.48 alpha:1.0];
        _btnB.label.text = @"B";  _btnB.accentColor = [UIColor colorWithRed:0.96 green:0.38 blue:0.38 alpha:1.0];
        _btnX.label.text = @"X";  _btnX.accentColor = [UIColor colorWithRed:0.38 green:0.68 blue:1.00 alpha:1.0];
        _btnY.label.text = @"Y";  _btnY.accentColor = [UIColor colorWithRed:0.98 green:0.78 blue:0.28 alpha:1.0];
    }
    for (ShimVirtualButtonView *sh in @[_ltBtn, _lbBtn, _l3Btn, _r3Btn, _rbBtn, _rtBtn, _optBtn, _menuBtn]) {
        sh.accentColor = teal;
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    UIEdgeInsets ins = self.safeAreaInsets;
    CGFloat W = self.bounds.size.width;
    CGFloat H = self.bounds.size.height;
    CGFloat safeL = ins.left + 10.0;
    CGFloat safeT = ins.top + 8.0;
    CGFloat safeR = W - ins.right - 10.0;
    CGFloat safeB = H - MAX(ins.bottom, 6.0) - 8.0;
    CGFloat safeW = MAX(1.0, safeR - safeL);
    CGFloat safeH = MAX(1.0, safeB - safeT);
    BOOL compact = (W < 980.0 || H < 500.0);

    CGFloat trigW = compact ? 58.0 : 74.0;
    CGFloat trigH = compact ? 33.0 : 39.0;
    CGFloat l3Sz  = compact ? 34.0 : 40.0;
    CGFloat lsSz  = compact ? 98.0 : 124.0;
    CGFloat dpSz  = compact ? 88.0 : 112.0;
    CGFloat rsSz  = compact ? 86.0 : 108.0;
    CGFloat btnSz = compact ? 44.0 : 54.0;
    CGFloat diaSz = compact ? 128.0 : 158.0;

    // Default geometry before per-control overrides
    CGFloat shY = safeB - (compact ? 202.0 : 254.0);
    CGRect baseLT = CGRectMake(safeL, shY - 3.0, trigW, trigH + 3.0);
    CGRect baseLB = CGRectMake(safeL + trigW + 7.0, shY, trigW, trigH);
    CGRect baseL3 = CGRectMake(safeL + (trigW + 7.0) * 2.0, shY + 1.0, l3Sz, l3Sz);

    CGRect baseLS = CGRectMake(safeL + 2.0, safeB - lsSz - (compact ? 42.0 : 56.0), lsSz, lsSz);
    CGRect baseDP = CGRectMake(safeL + lsSz + 8.0, safeB - dpSz - 2.0, dpSz, dpSz);

    CGFloat rtX = safeR - trigW;
    CGFloat rbX = rtX - 7.0 - trigW;
    CGFloat r3X = rbX - 7.0 - l3Sz;
    CGRect baseRT = CGRectMake(rtX, shY - 3.0, trigW, trigH + 3.0);
    CGRect baseRB = CGRectMake(rbX, shY, trigW, trigH);
    CGRect baseR3 = CGRectMake(r3X, shY + 1.0, l3Sz, l3Sz);

    CGFloat diaX = safeR - diaSz - 2.0;
    CGFloat diaY = safeB - diaSz - (compact ? 28.0 : 38.0);
    CGFloat halfD = (diaSz - btnSz) * 0.5;
    CGRect baseY = CGRectMake(diaX + halfD, diaY, btnSz, btnSz);
    CGRect baseA = CGRectMake(diaX + halfD, diaY + diaSz - btnSz, btnSz, btnSz);
    CGRect baseX = CGRectMake(diaX, diaY + halfD, btnSz, btnSz);
    CGRect baseB = CGRectMake(diaX + diaSz - btnSz, diaY + halfD, btnSz, btnSz);
    CGRect baseRS = CGRectMake(diaX - rsSz - 8.0, safeB - rsSz - 2.0, rsSz, rsSz);

    CGFloat sysW = compact ? 62.0 : 76.0;
    CGFloat sysH = compact ? 28.0 : 32.0;
    CGFloat midX = (safeL + safeR) * 0.5;
    CGFloat sysY = safeB - sysH;
    CGRect baseOpt  = CGRectMake(midX - sysW - 6.0, sysY, sysW, sysH);
    CGRect baseMenu = CGRectMake(midX + 6.0, sysY, sysW, sysH);

    NSDictionary<NSString *, NSValue *> *baseRects = @{
        @"lt": [NSValue valueWithCGRect:baseLT],
        @"lb": [NSValue valueWithCGRect:baseLB],
        @"l3": [NSValue valueWithCGRect:baseL3],
        @"r3": [NSValue valueWithCGRect:baseR3],
        @"rb": [NSValue valueWithCGRect:baseRB],
        @"rt": [NSValue valueWithCGRect:baseRT],
        @"ls": [NSValue valueWithCGRect:baseLS],
        @"dpad": [NSValue valueWithCGRect:baseDP],
        @"rs": [NSValue valueWithCGRect:baseRS],
        @"y": [NSValue valueWithCGRect:baseY],
        @"a": [NSValue valueWithCGRect:baseA],
        @"x": [NSValue valueWithCGRect:baseX],
        @"b": [NSValue valueWithCGRect:baseB],
        @"opt": [NSValue valueWithCGRect:baseOpt],
        @"menu": [NSValue valueWithCGRect:baseMenu],
    };

    NSDictionary<NSString *, UIView *> *map = [self controlViewMap];
    for (NSString *key in [self orderedControlKeys]) {
        UIView *ctrl = map[key];
        CGRect br = [baseRects[key] CGRectValue];
        NSDictionary *custom = _customControls[key];
        CGFloat ctrlScale = ([custom[@"scale"] isKindOfClass:NSNumber.class]) ? [custom[@"scale"] doubleValue] : 1.0;
        CGFloat effScale = fmin(1.85, fmax(0.55, _globalScale * ctrlScale));
        CGFloat w = round(br.size.width * effScale);
        CGFloat h = round(br.size.height * effScale);

        CGFloat cx = CGRectGetMidX(br);
        CGFloat cy = CGRectGetMidY(br);
        if ([custom[@"cx"] isKindOfClass:NSNumber.class] && [custom[@"cy"] isKindOfClass:NSNumber.class]) {
            cx = safeL + [custom[@"cx"] doubleValue] * safeW;
            cy = safeT + [custom[@"cy"] doubleValue] * safeH;
        }
        CGFloat minX = MIN(safeL + w * 0.5, (safeL + safeR) * 0.5);
        CGFloat maxX = MAX(safeR - w * 0.5, (safeL + safeR) * 0.5);
        CGFloat minY = MIN(safeT + h * 0.5, (safeT + safeB) * 0.5);
        CGFloat maxY = MAX(safeB - h * 0.5, (safeT + safeB) * 0.5);
        cx = fmin(maxX, fmax(minX, cx));
        cy = fmin(maxY, fmax(minY, cy));

        ctrl.frame = CGRectMake(round(cx - w * 0.5), round(cy - h * 0.5), w, h);
        // True 0% blind-touch: keep interactive control alpha=1.0 so UIKit hitTest never drops touches;
        // apply opacity solely to the non-interactive visualContainer (auto-preview 70% while editing <40%).
        ctrl.alpha = 1.0;
        CGFloat effVisAlpha = (self.editMode && _padAlpha < 0.40) ? 0.70 : _padAlpha;
        if ([ctrl respondsToSelector:@selector(applyVisualOpacity:)]) {
            [(id)ctrl applyVisualOpacity:effVisAlpha];
        }
    }

    if (self.editMode) {
        [self bringSubviewToFront:_editOverlayView];
        [self refreshEditSelectionOverlay];
    }
}
@end

// MARK: Overlay Container & Soft Keyboard

@interface ShimOverlayContainerView : UIView
@end
@implementation ShimOverlayContainerView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}
@end

@interface ShimSoftKeyField : UITextField
@property (nonatomic, assign) BOOL ignoreTextChange;
@property (nonatomic, copy) void (^onDismissRequested)(void);
- (void)resetSentinel;
@end
@implementation ShimSoftKeyField
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.keyboardAppearance = UIKeyboardAppearanceDark;
        self.smartQuotesType = UITextSmartQuotesTypeNo;
        self.smartDashesType = UITextSmartDashesTypeNo;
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
- (void)emitText:(NSString *)text {
    for (NSUInteger i = 0; i < text.length; i++) {
        NSRange r = [text rangeOfComposedCharacterSequenceAtIndex:i];
        NSString *s = [text substringWithRange:r];
        unichar ch = [s characterAtIndex:0];
        if (ch == '\n' || ch == '\r') {
            ShimInjectKey(36, @"\r", YES);
            ShimInjectKey(36, @"\r", NO);
        } else {
            unsigned short code = ShimAsciiToKeyCode(ch);
            ShimInjectKey(code, s, YES);
            ShimInjectKey(code, s, NO);
        }
        i = r.location + r.length - 1;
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
    if (delta.length) {
        [self emitText:delta];
    }
}
- (void)deleteBackward {
    BOOL hadMarked = (self.markedTextRange != nil);
    [super deleteBackward];
    if (!hadMarked) {
        ShimInjectKey(51, @"\x7f", YES);
        ShimInjectKey(51, @"\x7f", NO);
    }
}
- (UIView *)buildAccessoryBar {
    UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, UIScreen.mainScreen.bounds.size.width, 42)];
    bar.backgroundColor = [UIColor colorWithRed:0.08 green:0.10 blue:0.15 alpha:0.96];
    UIStackView *row = [UIStackView new];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 8;
    row.alignment = UIStackViewAlignmentCenter;
    [bar addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        [row.trailingAnchor constraintEqualToAnchor:bar.safeAreaLayoutGuide.trailingAnchor constant:-10],
    ]];
    NSArray<NSDictionary *> *items = @[
        @{@"t": @"Paste", @"k": @(-1)},
        @{@"t": @"Esc",   @"k": @(53)},
        @{@"t": @"Enter", @"k": @(36)},
        @{@"t": @"Done",  @"k": @(-2)},
    ];
    for (NSDictionary *item in items) {
        NSInteger code = [item[@"k"] integerValue];
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.tag = code;
        UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
        cfg.title = item[@"t"];
        cfg.contentInsets = NSDirectionalEdgeInsetsMake(5, 10, 5, 10);
        cfg.baseForegroundColor = UIColor.whiteColor;
        cfg.background.backgroundColor = (code == -2)
            ? [UIColor colorWithRed:0.12 green:0.55 blue:0.48 alpha:1.0]
            : [UIColor colorWithWhite:1.0 alpha:0.14];
        cfg.background.cornerRadius = 8;
        b.configuration = cfg;
        [b addTarget:self action:@selector(onBarTap:) forControlEvents:UIControlEventTouchUpInside];
        [row addArrangedSubview:b];
    }
    return bar;
}
- (void)onBarTap:(UIButton *)b {
    if (b.tag == -2) {
        if (self.onDismissRequested) self.onDismissRequested();
        return;
    }
    if (b.tag == -1) {
        NSString *s = UIPasteboard.generalPasteboard.string;
        if (s.length) [self emitText:s];
        return;
    }
    NSString *ch = (b.tag == 53) ? @"\x1b" : @"\r";
    ShimInjectKey((unsigned short)b.tag, ch, YES);
    ShimInjectKey((unsigned short)b.tag, ch, NO);
}
@end

@interface ShimInputOverlayController : NSObject <UITextFieldDelegate>
@property (nonatomic, strong) ShimOverlayContainerView *container;
@property (nonatomic, strong) UIButton *pillButton;
@property (nonatomic, strong) UIButton *perfPillButton;
@property (nonatomic, strong) UIView *panel;
@property (nonatomic, strong) UIButton *padToggle;
@property (nonatomic, strong) UIButton *kbmToggle;
@property (nonatomic, strong) UIButton *perfToggle;
@property (nonatomic, strong) UIButton *xboxBtn;
@property (nonatomic, strong) UIButton *psBtn;
@property (nonatomic, strong) UIButton *nsBtn;
@property (nonatomic, strong) UIButton *panelScopeBtn;
@property (nonatomic, strong) UIButton *hdrOffBtn;
@property (nonatomic, strong) UIButton *hdrNhdrBtn;
@property (nonatomic, strong) UIButton *hdrPumboBtn;
@property (nonatomic, strong) UIButton *hdrBtBtn;
@property (nonatomic, strong) UIButton *hapticsToggle;
@property (nonatomic, strong) UIButton *editLayoutBtn;
@property (nonatomic, strong) UIView *editBar;
@property (nonatomic, strong) UIButton *editScopeBtn;
@property (nonatomic, strong) UILabel *editInfoLbl;
@property (nonatomic, strong) UIButton *editCtrlMinusBtn;
@property (nonatomic, strong) UIButton *editCtrlPlusBtn;
@property (nonatomic, strong) UIButton *editGlobalMinusBtn;
@property (nonatomic, strong) UIButton *editGlobalPlusBtn;
@property (nonatomic, strong) UIButton *editAlphaBtn;
@property (nonatomic, strong) UIButton *editFollowGlobalBtn;
@property (nonatomic, strong) UIButton *editResetBtn;
@property (nonatomic, strong) UIButton *editDoneBtn;
@property (nonatomic, strong) NSTimer *liveControlTimer;
@property (nonatomic, strong) NSTimer *telemetryTimer;
@property (nonatomic) BOOL signalLogEnabled;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIView *kbmBar;
@property (nonatomic, strong) UIButton *mouseBtn;
@property (nonatomic, strong) UIButton *shiftBtn;
@property (nonatomic, strong) UIButton *cmdBtn;
@property (nonatomic, strong) UIButton *kbdBtn;
@property (nonatomic, strong) ShimSoftKeyField *softKeyField;
@property (nonatomic, strong) ShimVirtualPadView *padView;
@property (nonatomic) BOOL panelOpen;
@property (nonatomic) BOOL kbmOpen;
@property (nonatomic) BOOL padOn;
@property (nonatomic) BOOL editModeOn;
@property (nonatomic) BOOL softKbdOpenedAuto;
// Gamepad-driven panel navigation (polled; never steals guest handlers)
@property (nonatomic, strong) UIStackView *panelColumn;
@property (nonatomic, strong) UIView *panelFocusRing;
@property (nonatomic, strong) NSTimer *gamepadPollTimer;
@property (nonatomic) NSInteger padFocusRow;
@property (nonatomic) NSInteger padFocusCol;
@property (nonatomic) BOOL padChordLatched;
@property (nonatomic) BOOL padPrevA;
@property (nonatomic) BOOL padPrevB;
@property (nonatomic) NSInteger padHeldDir;
@property (nonatomic) CFTimeInterval padNextRepeatAt;
@property (nonatomic) NSInteger padActivations;
@end

@implementation ShimInputOverlayController

+ (instancetype)shared {
    static ShimInputOverlayController *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [ShimInputOverlayController new]; });
    return inst;
}

- (void)dealloc {
    [self.liveControlTimer invalidate];
    self.liveControlTimer = nil;
    [self.telemetryTimer invalidate];
    self.telemetryTimer = nil;
}

- (UIButton *)makeChip:(NSString *)title action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = title;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(5, 11, 5, 11);
    cfg.baseForegroundColor = [UIColor colorWithWhite:0.94 alpha:1.0];
    cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *inAttrs) {
        NSMutableDictionary *m = [inAttrs mutableCopy];
        m[NSFontAttributeName] = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
        return m;
    };
    b.configuration = cfg;
    b.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    ShimApplyContinuousRadius(b, 14);
    b.layer.borderWidth = 0.75;
    b.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    if (sel) [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (UIButton *)makeSpatialTopPill:(NSString *)symbol action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:14.5 weight:UIImageSymbolWeightSemibold];
    [b setImage:[UIImage systemImageNamed:symbol withConfiguration:symCfg] forState:UIControlStateNormal];
    b.tintColor = UIColor.whiteColor;
    b.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.13 alpha:0.68];
    b.clipsToBounds = YES;
    ShimApplyContinuousRadius(b, 18);
    b.layer.borderWidth = 0.75;
    b.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    if (sel) [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)applyGlassChromeToPanel:(UIView *)v cornerRadius:(CGFloat)radius {
    v.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.13 alpha:(UIAccessibilityIsReduceTransparencyEnabled() ? 0.94 : 0.64)];
    ShimApplyContinuousRadius(v, radius);
    v.clipsToBounds = YES;
    v.layer.borderWidth = 0.75;
    v.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.20].CGColor;
    if (!UIAccessibilityIsReduceTransparencyEnabled()) {
        UIVisualEffectView *bv = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
        bv.translatesAutoresizingMaskIntoConstraints = NO;
        bv.userInteractionEnabled = NO;
        [v insertSubview:bv atIndex:0];
        [NSLayoutConstraint activateConstraints:@[
            [bv.topAnchor constraintEqualToAnchor:v.topAnchor],
            [bv.bottomAnchor constraintEqualToAnchor:v.bottomAnchor],
            [bv.leadingAnchor constraintEqualToAnchor:v.leadingAnchor],
            [bv.trailingAnchor constraintEqualToAnchor:v.trailingAnchor],
        ]];
    }
}

- (UIButton *)makeHoldKey:(NSString *)title tag:(NSInteger)keyCode {
    UIButton *b = [self makeChip:title action:nil];
    b.tag = keyCode;
    [b addTarget:self action:@selector(keyDown:) forControlEvents:UIControlEventTouchDown];
    [b addTarget:self action:@selector(keyUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    return b;
}

static inline BOOL ShimIsUnifiedHUDHosted(void) {
    const char *uh = getenv("MACHBOX_UNIFIED_HUD");
    if (uh && uh[0] && strcmp(uh, "0") == 0) {
        return NO;
    }
    return YES;
}

- (void)removeLegacyOverlayControlsIfAny {
    if (self.pillButton) {
        self.pillButton.hidden = YES;
        [self.pillButton removeFromSuperview];
        self.pillButton = nil;
    }
    if (self.perfPillButton) {
        self.perfPillButton.hidden = YES;
        [self.perfPillButton removeFromSuperview];
        self.perfPillButton = nil;
    }
    if (self.panel) {
        self.panel.hidden = YES;
        [self.panel removeFromSuperview];
        self.panel = nil;
    }
    if (self.kbmBar) {
        self.kbmBar.hidden = YES;
        [self.kbmBar removeFromSuperview];
        self.kbmBar = nil;
    }
    self.panelOpen = NO;
    atomic_store(&gShimGuestInputGated, 0);
}

- (void)attachToHostView:(UIView *)hostView {
    if (!hostView) return;
    BOOL unifiedHosted = ShimIsUnifiedHUDHosted();
    if (unifiedHosted) {
        [self removeLegacyOverlayControlsIfAny];
    }
    if (self.container && self.container.superview == hostView) {
        [hostView bringSubviewToFront:self.container];
        if (!unifiedHosted) {
            ShimPerfHUDAttachToContainer(self.container);
            [self refreshPerfButtons];
            [self refreshPadLayoutButtons];
            [self refreshHdrButtons];
            [self refreshHapticsButton];
        }
        [self refreshEditBar];
        return;
    }

    ShimOverlayContainerView *c = [[ShimOverlayContainerView alloc] initWithFrame:hostView.bounds];
    c.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    c.backgroundColor = UIColor.clearColor;
    [hostView addSubview:c];
    self.container = c;

    // Virtual Gamepad overlay (hidden until toggled or SHIM_VIRTUAL_PAD env)
    ShimVirtualPadView *pv = [[ShimVirtualPadView alloc] initWithFrame:c.bounds];
    pv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    pv.hidden = YES;
    __weak typeof(self) weakPadOwner = self;
    pv.onEditStateChanged = ^{
        [weakPadOwner refreshEditBar];
    };
    [c addSubview:pv];
    self.padView = pv;

    if (unifiedHosted) {
        // Unified HUD mode: keep only virtual gamepad + layout editor; suppress legacy green/white pills,
        // old panel, and legacy PerfHUD window so ARM & x86 render one adaptive HUD.
        UIView *eb = [UIView new];
        [self applyGlassChromeToPanel:eb cornerRadius:16];
        eb.translatesAutoresizingMaskIntoConstraints = NO;
        eb.hidden = YES;
        [c addSubview:eb];
        self.editBar = eb;

        self.editScopeBtn = [self makeChip:ShimOverlayLoc(@"全局默认", @"Global") action:@selector(toggleEditScope)];
        UILabel *eInfo = [UILabel new];
        eInfo.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
        eInfo.textColor = UIColor.whiteColor;
        eInfo.adjustsFontSizeToFitWidth = YES;
        eInfo.minimumScaleFactor = 0.72;
        [eInfo setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
        eInfo.text = ShimOverlayLoc(@"拖动调整按键 · 点击选中调大小", @"Drag to move · Tap to resize");
        self.editInfoLbl = eInfo;
        self.editDoneBtn = [self makeChip:ShimOverlayLoc(@"完成", @"Done") action:@selector(exitPadEditMode)];
        [self refreshChip:self.editDoneBtn active:YES title:ShimOverlayLoc(@"完成", @"Done")];

        UIStackView *ebTop = [[UIStackView alloc] initWithArrangedSubviews:@[self.editScopeBtn, eInfo, self.editDoneBtn]];
        ebTop.axis = UILayoutConstraintAxisHorizontal;
        ebTop.alignment = UIStackViewAlignmentCenter;
        ebTop.spacing = 7;

        self.editCtrlMinusBtn = [self makeChip:ShimOverlayLoc(@"键−", @"Key−") action:@selector(editSelectedSmaller)];
        self.editCtrlPlusBtn = [self makeChip:ShimOverlayLoc(@"键+", @"Key+") action:@selector(editSelectedLarger)];
        self.editGlobalMinusBtn = [self makeChip:ShimOverlayLoc(@"全−", @"All−") action:@selector(editGlobalSmaller)];
        self.editGlobalPlusBtn = [self makeChip:ShimOverlayLoc(@"全+", @"All+") action:@selector(editGlobalLarger)];
        self.editAlphaBtn = [self makeChip:ShimOverlayLoc(@"透100%", @"100%") action:@selector(editCycleAlpha)];
        self.editFollowGlobalBtn = [self makeChip:ShimOverlayLoc(@"跟随全局", @"Use Global") action:@selector(editFollowGlobal)];
        self.editResetBtn = [self makeChip:ShimOverlayLoc(@"重置", @"Reset") action:@selector(editResetLayout)];
        for (UIButton *b in @[self.editScopeBtn, self.editCtrlMinusBtn, self.editCtrlPlusBtn, self.editGlobalMinusBtn, self.editGlobalPlusBtn, self.editAlphaBtn, self.editFollowGlobalBtn, self.editResetBtn, self.editDoneBtn]) {
            if (b.configuration) {
                UIButtonConfiguration *cCfg = b.configuration;
                cCfg.contentInsets = NSDirectionalEdgeInsetsMake(4, 7, 4, 7);
                b.configuration = cCfg;
            }
        }
        UIStackView *ebActions = [[UIStackView alloc] initWithArrangedSubviews:@[
            self.editCtrlMinusBtn, self.editCtrlPlusBtn,
            self.editGlobalMinusBtn, self.editGlobalPlusBtn,
            self.editAlphaBtn, self.editFollowGlobalBtn, self.editResetBtn
        ]];
        ebActions.axis = UILayoutConstraintAxisHorizontal;
        ebActions.alignment = UIStackViewAlignmentCenter;
        ebActions.spacing = 5;

        UIStackView *ebCol = [[UIStackView alloc] initWithArrangedSubviews:@[ebTop, ebActions]];
        ebCol.axis = UILayoutConstraintAxisVertical;
        ebCol.alignment = UIStackViewAlignmentCenter;
        ebCol.spacing = 6;
        ebCol.translatesAutoresizingMaskIntoConstraints = NO;
        [eb addSubview:ebCol];

        UILayoutGuide *safe = c.safeAreaLayoutGuide;
        [NSLayoutConstraint activateConstraints:@[
            [eb.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
            [eb.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
            [eb.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-12],
            [ebCol.topAnchor constraintEqualToAnchor:eb.topAnchor constant:8],
            [ebCol.bottomAnchor constraintEqualToAnchor:eb.bottomAnchor constant:-8],
            [ebCol.leadingAnchor constraintEqualToAnchor:eb.leadingAnchor constant:10],
            [ebCol.trailingAnchor constraintEqualToAnchor:eb.trailingAnchor constant:-10],
        ]];
        [self refreshEditBar];
        const char *padEnv = getenv("SHIM_VIRTUAL_PAD");
        if (padEnv && padEnv[0] && strcmp(padEnv, "off") != 0 && strcmp(padEnv, "0") != 0) {
            if (!self.padOn) [self togglePad];
        }
        NSLog(@"SHIM OVERLAY attached (unified HUD mode — legacy pills suppressed)");
        return;
    }

    // Collapsed spatial glass pills (top-right inside safe area: HUD toggle + input menu)
    UIButton *pill = [self makeSpatialTopPill:@"gamecontroller.fill" action:@selector(togglePanel)];
    [c addSubview:pill];
    self.pillButton = pill;

    UIButton *perfPill = [self makeSpatialTopPill:@"gauge.with.dots.needle.67percent" action:@selector(togglePerfHud)];
    [c addSubview:perfPill];
    self.perfPillButton = perfPill;

    // Expanded panel
    UIView *panel = [UIView new];
    [self applyGlassChromeToPanel:panel cornerRadius:16];
    panel.translatesAutoresizingMaskIntoConstraints = NO;
    panel.hidden = YES;
    [c addSubview:panel];
    self.panel = panel;

    self.padToggle = [self makeChip:@"Pad: Off" action:@selector(togglePad)];
    self.kbmToggle = [self makeChip:@"KB/M: Off" action:@selector(toggleKbm)];
    self.perfToggle = [self makeChip:@"HUD: On" action:@selector(togglePerfHud)];
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[self.padToggle, self.kbmToggle, self.perfToggle]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 8;

    UILabel *layoutLbl = [UILabel new];
    layoutLbl.text = ShimOverlayLoc(@"布局:", @"Layout:");
    layoutLbl.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
    layoutLbl.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    self.xboxBtn = [self makeChip:@"Xbox" action:@selector(selectXboxLayout)];
    self.psBtn = [self makeChip:@"PS" action:@selector(selectPSLayout)];
    self.nsBtn = [self makeChip:@"Switch" action:@selector(selectSwitchLayout)];
    self.panelScopeBtn = [self makeChip:ShimOverlayLoc(@"全局", @"Global") action:@selector(togglePanelScope)];
    if (self.panelScopeBtn.configuration) {
        UIButtonConfiguration *scCfg = self.panelScopeBtn.configuration;
        scCfg.contentInsets = NSDirectionalEdgeInsetsMake(4, 8, 4, 8);
        self.panelScopeBtn.configuration = scCfg;
    }
    UIStackView *layoutRow = [[UIStackView alloc] initWithArrangedSubviews:@[layoutLbl, self.xboxBtn, self.psBtn, self.nsBtn, self.panelScopeBtn]];
    layoutRow.axis = UILayoutConstraintAxisHorizontal;
    layoutRow.alignment = UIStackViewAlignmentCenter;
    layoutRow.spacing = 6;

    UILabel *hdrLbl = [UILabel new];
    hdrLbl.text = @"HDR:";
    hdrLbl.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
    hdrLbl.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    self.hdrOffBtn = [self makeChip:ShimOverlayLoc(@"关", @"Off") action:@selector(selectHdrChip:)];
    self.hdrNhdrBtn = [self makeChip:@"NHDR" action:@selector(selectHdrChip:)];
    self.hdrPumboBtn = [self makeChip:@"Pumbo" action:@selector(selectHdrChip:)];
    self.hdrBtBtn = [self makeChip:@"BT2446A" action:@selector(selectHdrChip:)];
    self.hdrOffBtn.accessibilityIdentifier = @"off";
    self.hdrNhdrBtn.accessibilityIdentifier = @"nhdr";
    self.hdrPumboBtn.accessibilityIdentifier = @"pumbo";
    self.hdrBtBtn.accessibilityIdentifier = @"bt2446a";
    UIStackView *hdrRow = [[UIStackView alloc] initWithArrangedSubviews:@[hdrLbl, self.hdrOffBtn, self.hdrNhdrBtn, self.hdrPumboBtn, self.hdrBtBtn]];
    hdrRow.axis = UILayoutConstraintAxisHorizontal;
    hdrRow.alignment = UIStackViewAlignmentCenter;
    hdrRow.spacing = 5;

    self.hapticsToggle = [self makeChip:ShimOverlayLoc(@"震动: 自动", @"Haptics: Auto") action:@selector(toggleHapticsQuick)];
    self.editLayoutBtn = [self makeChip:ShimOverlayLoc(@"编辑按键布局", @"Edit Pad Layout") action:@selector(enterPadEditMode)];
    UIStackView *toolsRow = [[UIStackView alloc] initWithArrangedSubviews:@[self.hapticsToggle, self.editLayoutBtn]];
    toolsRow.axis = UILayoutConstraintAxisHorizontal;
    toolsRow.alignment = UIStackViewAlignmentCenter;
    toolsRow.spacing = 6;

    UIButton *jc2Toggle = [self makeChip:@"JC2: 关" action:@selector(toggleJC2Quick)];
    UIButton *jc2Scan = [self makeChip:ShimOverlayLoc(@"配对", @"Pair") action:@selector(scanJC2Quick)];
    UIButton *jc2Mouse = [self makeChip:ShimOverlayLoc(@"桌面鼠: 开", @"Mouse: On") action:@selector(toggleJC2MouseQuick)];
    gJc2ToggleBtn = jc2Toggle;
    gJc2ScanBtn = jc2Scan;
    gJc2MouseBtn = jc2Mouse;
    UIStackView *jc2Row = [[UIStackView alloc] initWithArrangedSubviews:@[jc2Toggle, jc2Scan, jc2Mouse]];
    jc2Row.axis = UILayoutConstraintAxisHorizontal;
    jc2Row.alignment = UIStackViewAlignmentCenter;
    jc2Row.spacing = 5;

    UIView *optCur = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 18, 18)];
    optCur.userInteractionEnabled = NO;
    optCur.hidden = YES;
    optCur.layer.cornerRadius = 9.0;
    optCur.backgroundColor = [ShimSpatialTeal() colorWithAlphaComponent:0.25];
    optCur.layer.borderWidth = 1.6;
    optCur.layer.borderColor = ShimSpatialTeal().CGColor;
    UIView *optDot = [[UIView alloc] initWithFrame:CGRectMake(6, 6, 6, 6)];
    optDot.layer.cornerRadius = 3.0;
    optDot.backgroundColor = UIColor.whiteColor;
    [optCur addSubview:optDot];
    [gOpticalCursorHideTimer invalidate];
    gOpticalCursorHideTimer = nil;
    if (gOpticalCursorView) {
        [gOpticalCursorView removeFromSuperview];
        gOpticalCursorView = nil;
    }
    [c insertSubview:optCur belowSubview:panel];
    gOpticalCursorView = optCur;

    UILabel *status = [UILabel new];
    status.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightRegular];
    status.textColor = [UIColor colorWithWhite:0.84 alpha:1.0];
    status.numberOfLines = 0;
    self.statusLabel = status;

    UIStackView *col = [[UIStackView alloc] initWithArrangedSubviews:@[row, layoutRow, hdrRow, toolsRow, jc2Row, status]];
    col.axis = UILayoutConstraintAxisVertical;
    col.spacing = 7;
    col.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:col];
    self.panelColumn = col;

    UIView *ring = [UIView new];
    ring.userInteractionEnabled = NO;
    ring.hidden = YES;
    ring.layer.borderWidth = 2.0;
    ring.layer.borderColor = ShimSpatialTeal().CGColor;
    ring.layer.cornerRadius = 14.0;
    [panel addSubview:ring];
    self.panelFocusRing = ring;
    [self startGamepadPollIfNeeded];

    // Floating Spatial Glass Virtual Pad Layout & Size Editor Bar
    UIView *eb = [UIView new];
    [self applyGlassChromeToPanel:eb cornerRadius:16];
    eb.translatesAutoresizingMaskIntoConstraints = NO;
    eb.hidden = YES;
    [c addSubview:eb];
    self.editBar = eb;

    self.editScopeBtn = [self makeChip:ShimOverlayLoc(@"全局默认", @"Global") action:@selector(toggleEditScope)];
    UILabel *eInfo = [UILabel new];
    eInfo.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    eInfo.textColor = UIColor.whiteColor;
    eInfo.adjustsFontSizeToFitWidth = YES;
    eInfo.minimumScaleFactor = 0.72;
    [eInfo setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    eInfo.text = ShimOverlayLoc(@"拖动调整按键 · 点击选中调大小", @"Drag to move · Tap to resize");
    self.editInfoLbl = eInfo;
    self.editDoneBtn = [self makeChip:ShimOverlayLoc(@"完成", @"Done") action:@selector(exitPadEditMode)];
    [self refreshChip:self.editDoneBtn active:YES title:ShimOverlayLoc(@"完成", @"Done")];

    UIStackView *ebTop = [[UIStackView alloc] initWithArrangedSubviews:@[self.editScopeBtn, eInfo, self.editDoneBtn]];
    ebTop.axis = UILayoutConstraintAxisHorizontal;
    ebTop.alignment = UIStackViewAlignmentCenter;
    ebTop.spacing = 7;

    self.editCtrlMinusBtn = [self makeChip:ShimOverlayLoc(@"键−", @"Key−") action:@selector(editSelectedSmaller)];
    self.editCtrlPlusBtn = [self makeChip:ShimOverlayLoc(@"键+", @"Key+") action:@selector(editSelectedLarger)];
    self.editGlobalMinusBtn = [self makeChip:ShimOverlayLoc(@"全−", @"All−") action:@selector(editGlobalSmaller)];
    self.editGlobalPlusBtn = [self makeChip:ShimOverlayLoc(@"全+", @"All+") action:@selector(editGlobalLarger)];
    self.editAlphaBtn = [self makeChip:ShimOverlayLoc(@"透100%", @"100%") action:@selector(editCycleAlpha)];
    self.editFollowGlobalBtn = [self makeChip:ShimOverlayLoc(@"跟随全局", @"Use Global") action:@selector(editFollowGlobal)];
    self.editResetBtn = [self makeChip:ShimOverlayLoc(@"重置", @"Reset") action:@selector(editResetLayout)];
    for (UIButton *b in @[self.editScopeBtn, self.editCtrlMinusBtn, self.editCtrlPlusBtn, self.editGlobalMinusBtn, self.editGlobalPlusBtn, self.editAlphaBtn, self.editFollowGlobalBtn, self.editResetBtn, self.editDoneBtn]) {
        if (b.configuration) {
            UIButtonConfiguration *cCfg = b.configuration;
            cCfg.contentInsets = NSDirectionalEdgeInsetsMake(4, 7, 4, 7);
            b.configuration = cCfg;
        }
    }

    UIStackView *ebActions = [[UIStackView alloc] initWithArrangedSubviews:@[
        self.editCtrlMinusBtn, self.editCtrlPlusBtn,
        self.editGlobalMinusBtn, self.editGlobalPlusBtn,
        self.editAlphaBtn, self.editFollowGlobalBtn, self.editResetBtn
    ]];
    ebActions.axis = UILayoutConstraintAxisHorizontal;
    ebActions.alignment = UIStackViewAlignmentCenter;
    ebActions.spacing = 5;

    UIStackView *ebCol = [[UIStackView alloc] initWithArrangedSubviews:@[ebTop, ebActions]];
    ebCol.axis = UILayoutConstraintAxisVertical;
    ebCol.alignment = UIStackViewAlignmentCenter;
    ebCol.spacing = 6;
    ebCol.translatesAutoresizingMaskIntoConstraints = NO;
    [eb addSubview:ebCol];

    // Strategy KB/Mouse bottom spatial glass bar
    UIView *bar = [UIView new];
    [self applyGlassChromeToPanel:bar cornerRadius:16];
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    bar.hidden = YES;
    [c addSubview:bar];
    self.kbmBar = bar;

    self.mouseBtn = [self makeChip:@"LMB" action:@selector(toggleMouseBtn)];
    UIButton *esc = [self makeHoldKey:@"Esc" tag:53];
    UIButton *spc = [self makeHoldKey:@"Space" tag:49];
    UIButton *tab = [self makeHoldKey:@"Tab" tag:48];
    UIButton *ret = [self makeHoldKey:@"Enter" tag:36];
    self.shiftBtn = [self makeChip:@"Shift" action:@selector(toggleShift)];
    self.cmdBtn = [self makeChip:@"Cmd" action:@selector(toggleCmd)];
    self.kbdBtn = [self makeChip:@"KBD" action:@selector(toggleSoftKbd)];
    [self.kbdBtn setImage:[UIImage systemImageNamed:@"keyboard" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIImageSymbolWeightSemibold]] forState:UIControlStateNormal];
    if (self.kbdBtn.configuration) {
        UIButtonConfiguration *kCfg = self.kbdBtn.configuration;
        kCfg.title = nil;
        kCfg.image = [UIImage systemImageNamed:@"keyboard" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightSemibold]];
        self.kbdBtn.configuration = kCfg;
    }

    UIStackView *barRow = [[UIStackView alloc] initWithArrangedSubviews:@[
        self.mouseBtn, esc, spc, tab, ret, self.shiftBtn, self.cmdBtn, self.kbdBtn
    ]];
    barRow.axis = UILayoutConstraintAxisHorizontal;
    barRow.spacing = 6;
    barRow.translatesAutoresizingMaskIntoConstraints = NO;
    [bar addSubview:barRow];

    ShimSoftKeyField *tf = [[ShimSoftKeyField alloc] initWithFrame:CGRectMake(0, 0, 1, 1)];
    tf.alpha = 0.01;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.spellCheckingType = UITextSpellCheckingTypeNo;
    tf.returnKeyType = UIReturnKeySend;
    tf.delegate = self;
    __weak typeof(self) weakSelf = self;
    tf.onDismissRequested = ^{
        [weakSelf setSoftKeyboardVisible:NO isAuto:NO];
    };
    [c addSubview:tf];
    self.softKeyField = tf;

    UILayoutGuide *safe = c.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [pill.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [pill.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-10],
        [pill.widthAnchor constraintEqualToConstant:36],
        [pill.heightAnchor constraintEqualToConstant:36],

        [perfPill.centerYAnchor constraintEqualToAnchor:pill.centerYAnchor],
        [perfPill.trailingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:-8],
        [perfPill.widthAnchor constraintEqualToConstant:36],
        [perfPill.heightAnchor constraintEqualToConstant:36],

        [panel.topAnchor constraintEqualToAnchor:pill.bottomAnchor constant:8],
        [panel.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor],
        [col.topAnchor constraintEqualToAnchor:panel.topAnchor constant:10],
        [col.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor constant:-10],
        [col.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:12],
        [col.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-12],

        [bar.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-10],
        [bar.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [barRow.topAnchor constraintEqualToAnchor:bar.topAnchor constant:6],
        [barRow.bottomAnchor constraintEqualToAnchor:bar.bottomAnchor constant:-6],
        [barRow.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor constant:8],
        [barRow.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:-8],

        [eb.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [eb.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [eb.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-12],
        [ebCol.topAnchor constraintEqualToAnchor:eb.topAnchor constant:8],
        [ebCol.bottomAnchor constraintEqualToAnchor:eb.bottomAnchor constant:-8],
        [ebCol.leadingAnchor constraintEqualToAnchor:eb.leadingAnchor constant:10],
        [ebCol.trailingAnchor constraintEqualToAnchor:eb.trailingAnchor constant:-10],
    ]];

    ShimPerfHUDAttachToContainer(c);
    [self refreshPerfButtons];
    [self refreshPadLayoutButtons];
    [self refreshHdrButtons];
    [self refreshHapticsButton];
    [self refreshJC2Buttons];
    [self refreshOverlayStatusLabel];
    [self refreshEditBar];

    if (!self.liveControlTimer) {
        const char *liveEnv = getenv("SHIM_LIVE_CONTROL_FAST");
        NSTimeInterval pollSec = (liveEnv && liveEnv[0] && strcmp(liveEnv, "0") != 0) ? 0.05 : 0.75;
        __weak typeof(self) weakSelf = self;
        self.liveControlTimer = [NSTimer scheduledTimerWithTimeInterval:pollSec repeats:YES block:^(__unused NSTimer *t) {
            [weakSelf pollLiveControlFile];
        }];
    }
    const char *sigEnv = getenv("SHIM_SIGNAL_LOG");
    if (sigEnv && sigEnv[0] && strcmp(sigEnv, "0") != 0 && strcmp(sigEnv, "off") != 0) {
        self.signalLogEnabled = YES;
    }
    if (!self.telemetryTimer) {
        __weak typeof(self) weakSelf = self;
        self.telemetryTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(__unused NSTimer *t) {
            [weakSelf writeSignalTelemetryLineIfEnabled];
        }];
    }

    static BOOL obsRegistered = NO;
    if (!obsRegistered) {
        obsRegistered = YES;
        __weak typeof(self) weakSelf = self;
        [NSNotificationCenter.defaultCenter addObserverForName:@"SHIMPerfHUDChangedNotification" object:nil queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(__unused NSNotification *n) {
            [weakSelf refreshPerfButtons];
        }];
        [NSNotificationCenter.defaultCenter addObserverForName:kShimPadLayoutNotif object:nil queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(__unused NSNotification *n) {
            [weakSelf applyPadLayoutChange];
        }];
        [NSNotificationCenter.defaultCenter addObserverForName:@"ShimNS2StatusDidChangeNotification" object:nil queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(__unused NSNotification *n) {
            [weakSelf refreshJC2Buttons];
            [weakSelf refreshOverlayStatusLabel];
        }];
        [NSNotificationCenter.defaultCenter addObserverForName:@"ShimHideTouchPadForExternalController" object:nil queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(__unused NSNotification *n) {
            if (weakSelf.padOn) [weakSelf togglePad];
        }];
    }

    const char *padEnv = getenv("SHIM_VIRTUAL_PAD");
    if (padEnv && padEnv[0] && strcmp(padEnv, "off") != 0 && strcmp(padEnv, "0") != 0) {
        if (!self.padOn) [self togglePad];
    }

    NSLog(@"SHIM OVERLAY attached");
}

- (void)attachIfReady {
    UIViewController *root = ShimGetRootVC();
    if (!root || !root.view) return;
    [self attachToHostView:root.view];
}

- (void)refreshOverlayStatusLabel {
    if (!self.statusLabel) return;
    char sum[192] = "IML:unknown";
    if (ShimIMLSummary) ShimIMLSummary(sum, sizeof(sum));
    NSString *jc2Tag = @"";
    if (ShimCallNS2IsEnabled()) {
        NSString *ns2Sum = ShimCallNS2StatusSummary();
        if (ns2Sum.length) jc2Tag = [NSString stringWithFormat:@" · JC2:%@", ns2Sum];
    }
    if (ShimGetAutoHDRTelemetry) {
        NSDictionary *ht = ShimGetAutoHDRTelemetry();
        if ([ht isKindOfClass:NSDictionary.class]) {
            NSString *mode = [ht[@"mode"] ?: @"off" uppercaseString];
            NSString *stName = ht[@"state_name"] ?: @"off";
            double effH = [ht[@"effective_headroom"] doubleValue];
            unsigned long outFmt = [ht[@"output_pixel_format"] unsignedLongValue];
            NSString *fmtStr = (outFmt == 90) ? @"10-bit PQ" : ((outFmt == 115) ? @"FP16" : @"SDR");
            NSString *hdrTag = [stName isEqualToString:@"active"]
                ? [NSString stringWithFormat:@"%@ %.2fx (%@)", mode, effH, fmtStr]
                : ([stName isEqualToString:@"native_hdr_bypass"]
                    ? ShimOverlayLoc(@"原生HDR透传", @"Native HDR")
                    : ([stName isEqualToString:@"sdr_display_bypass"]
                        ? [NSString stringWithFormat:@"%@(%@)", mode, ShimOverlayLoc(@"SDR旁路", @"SDR Bypass")]
                        : ShimOverlayLoc(@"关", @"Off")));
            self.statusLabel.text = [NSString stringWithFormat:@"%s · HDR:%@%@", sum, hdrTag, jc2Tag];
            return;
        }
    }
    self.statusLabel.text = [NSString stringWithFormat:@"%s%@", sum, jc2Tag];
}

- (void)refreshJC2Buttons {
    BOOL en = ShimCallNS2IsEnabled();
    BOOL conn = ShimCallNS2IsConnected();
    BOOL mouseOn = ShimCallNS2IsMouseEnabled();
    if (gJc2ToggleBtn) {
        NSString *t = conn
            ? ShimOverlayLoc(@"JC2: 已连", @"JC2: On")
            : (en ? ShimOverlayLoc(@"JC2: 待连", @"JC2: Wait") : ShimOverlayLoc(@"JC2: 关", @"JC2: Off"));
        [self refreshChip:gJc2ToggleBtn active:(en || conn) title:t];
    }
    if (gJc2ScanBtn) {
        [self refreshChip:gJc2ScanBtn active:NO title:ShimOverlayLoc(@"配对", @"Pair")];
    }
    if (gJc2MouseBtn) {
        [self refreshChip:gJc2MouseBtn active:(en && mouseOn)
                    title:mouseOn ? ShimOverlayLoc(@"桌面鼠: 开", @"Mouse: On")
                                  : ShimOverlayLoc(@"桌面鼠: 关", @"Mouse: Off")];
    }
}

- (void)toggleJC2Quick {
    BOOL next = !ShimCallNS2IsEnabled();
    ShimCallNS2SetEnabled(next);
    [self refreshJC2Buttons];
    [self refreshOverlayStatusLabel];
}

- (void)scanJC2Quick {
    if (!ShimCallNS2IsEnabled()) ShimCallNS2SetEnabled(YES);
    ShimCallNS2ScanNow();
    [self refreshJC2Buttons];
    [self refreshOverlayStatusLabel];
}

- (void)toggleJC2MouseQuick {
    BOOL next = !ShimCallNS2IsMouseEnabled();
    ShimCallNS2SetMouseEnabled(next);
    [self refreshJC2Buttons];
    [self refreshOverlayStatusLabel];
}

- (void)togglePanel {
    if (ShimIsUnifiedHUDHosted()) {
        [self removeLegacyOverlayControlsIfAny];
        return;
    }
    [self setPanelOpenState:!self.panelOpen fromGamepad:NO];
}

- (void)setPanelOpenState:(BOOL)open fromGamepad:(BOOL)fromPad {
    if (ShimIsUnifiedHUDHosted()) {
        [self removeLegacyOverlayControlsIfAny];
        return;
    }
    if (open && self.editModeOn) return;
    self.panelOpen = open;
    self.panel.hidden = !open;
    atomic_store(&gShimGuestInputGated, open ? 1 : 0);
    if (open) {
        [self refreshHdrButtons];
        [self refreshJC2Buttons];
        [self refreshOverlayStatusLabel];
        [self.container bringSubviewToFront:self.panel];
        self.padFocusRow = 0;
        self.padFocusCol = 0;
        self.padHeldDir = -1;
        [self.container layoutIfNeeded];
        [self.panel layoutIfNeeded];
        [self updatePanelFocusRingVisible:fromPad];
    } else {
        self.panelFocusRing.hidden = YES;
    }
    NSLog(@"SHIM OVERLAY panel %@ (%@)", open ? @"open" : @"closed", fromPad ? @"gamepad" : @"touch");
}

// Visible, enabled UIButtons grouped by panel row (horizontal stacks), top to bottom.
- (NSArray<NSArray<UIButton *> *> *)panelFocusRows {
    NSMutableArray *rows = [NSMutableArray new];
    for (UIView *rv in self.panelColumn.arrangedSubviews) {
        if (rv.hidden || ![rv isKindOfClass:UIStackView.class]) continue;
        NSMutableArray *btns = [NSMutableArray new];
        for (UIView *v in ((UIStackView *)rv).arrangedSubviews) {
            if ([v isKindOfClass:UIButton.class] && !v.hidden && ((UIButton *)v).enabled) [btns addObject:v];
        }
        if (btns.count) [rows addObject:btns];
    }
    return rows;
}

- (UIButton *)panelFocusedButton {
    NSArray<NSArray<UIButton *> *> *rows = [self panelFocusRows];
    if (!rows.count) return nil;
    self.padFocusRow = MAX(0, MIN(self.padFocusRow, (NSInteger)rows.count - 1));
    NSArray<UIButton *> *r = rows[(NSUInteger)self.padFocusRow];
    self.padFocusCol = MAX(0, MIN(self.padFocusCol, (NSInteger)r.count - 1));
    return r[(NSUInteger)self.padFocusCol];
}

- (void)updatePanelFocusRingVisible:(BOOL)visible {
    UIButton *b = [self panelFocusedButton];
    if (!b || !visible || !self.panelOpen) { self.panelFocusRing.hidden = YES; return; }
    [self.panel layoutIfNeeded];
    CGRect r = [b convertRect:b.bounds toView:self.panel];
    self.panelFocusRing.frame = CGRectInset(r, -3, -3);
    self.panelFocusRing.layer.cornerRadius = MIN(16.0, CGRectGetHeight(self.panelFocusRing.frame) / 2.0);
    self.panelFocusRing.hidden = NO;
    [self.panel bringSubviewToFront:self.panelFocusRing];
}

- (void)movePanelFocus:(NSInteger)dir {
    NSArray<NSArray<UIButton *> *> *rows = [self panelFocusRows];
    if (!rows.count) return;
    (void)[self panelFocusedButton];
    if (dir == 0 || dir == 1) {           // up / down: keep approximate column
        NSInteger nr = self.padFocusRow + (dir == 0 ? -1 : 1);
        nr = MAX(0, MIN(nr, (NSInteger)rows.count - 1));
        if (nr != self.padFocusRow) {
            self.padFocusRow = nr;
            self.padFocusCol = MIN(self.padFocusCol, (NSInteger)rows[(NSUInteger)nr].count - 1);
        }
    } else {                               // left / right inside the row
        NSInteger nc = self.padFocusCol + (dir == 2 ? -1 : 1);
        self.padFocusCol = MAX(0, MIN(nc, (NSInteger)rows[(NSUInteger)self.padFocusRow].count - 1));
    }
    ShimHapticsPlayButtonPress((int)SHIM_HBTN_DPAD, 0.6f);
    [self updatePanelFocusRingVisible:YES];
}

- (void)startGamepadPollIfNeeded {
    if (ShimIsUnifiedHUDHosted()) return;
    if (self.gamepadPollTimer) return;
    __weak typeof(self) weakSelf = self;
    self.gamepadPollTimer = [NSTimer scheduledTimerWithTimeInterval:(1.0 / 30.0) repeats:YES block:^(__unused NSTimer *t) {
        [weakSelf pollGamepadForPanel];
    }];
    self.gamepadPollTimer.tolerance = 0.01;
}

- (void)pollGamepadForPanel {
    if (!self.container.superview || self.container.hidden) return;
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    BOOL chord = NO, a = NO, b = NO;
    float bx = 0.0f, by = 0.0f;
    for (GCController *c in GCController.controllers) {
        GCExtendedGamepad *gp = c.extendedGamepad;
        if (!gp) continue;
        if ((gp.buttonOptions.isPressed && gp.buttonMenu.isPressed) ||
            (gp.leftThumbstickButton.isPressed && gp.rightThumbstickButton.isPressed)) chord = YES;
        a = a || gp.buttonA.isPressed;
        b = b || gp.buttonB.isPressed;
        float pads[2][2] = {{gp.dpad.xAxis.value, gp.dpad.yAxis.value},
                            {gp.leftThumbstick.xAxis.value, gp.leftThumbstick.yAxis.value}};
        for (int i = 0; i < 2; i++) {
            if (fabsf(pads[i][0]) + fabsf(pads[i][1]) > fabsf(bx) + fabsf(by)) { bx = pads[i][0]; by = pads[i][1]; }
        }
    }
    if (chord && !self.padChordLatched) {
        self.padChordLatched = YES;
        [self setPanelOpenState:!self.panelOpen fromGamepad:YES];
        self.padPrevA = a; self.padPrevB = b;
        return;
    }
    if (!chord) self.padChordLatched = NO;
    if (!self.panelOpen) { self.padPrevA = a; self.padPrevB = b; self.padHeldDir = -1; return; }

    if (b && !self.padPrevB) {
        self.padPrevB = YES;
        [self setPanelOpenState:NO fromGamepad:YES];
        return;
    }
    if (a && !self.padPrevA) {
        UIButton *btn = [self panelFocusedButton];
        if (btn) {
            [self updatePanelFocusRingVisible:YES];
            self.padActivations += 1;
            [btn sendActionsForControlEvents:UIControlEventTouchUpInside];
            ShimHapticsPlayButtonPress((int)SHIM_HBTN_FACE, 1.0f);
            if (self.panelOpen) [self updatePanelFocusRingVisible:YES];
        }
    }
    self.padPrevA = a;
    self.padPrevB = b;
    if (!self.panelOpen) return;

    // Direction with hysteresis (enter 0.55 / release 0.30) + 0.40s/0.12s repeat (S2Arm RepeatTiming)
    NSInteger dir = -1;
    if (fabsf(bx) >= fabsf(by)) {
        if (bx > 0.55f) dir = 3; else if (bx < -0.55f) dir = 2;
    } else {
        if (by > 0.55f) dir = 0; else if (by < -0.55f) dir = 1;
    }
    if (dir < 0 && self.padHeldDir >= 0) {
        BOOL keep = (self.padHeldDir == 3 && bx > 0.30f) || (self.padHeldDir == 2 && bx < -0.30f) ||
                    (self.padHeldDir == 0 && by > 0.30f) || (self.padHeldDir == 1 && by < -0.30f);
        if (keep) dir = self.padHeldDir;
    }
    CFTimeInterval now = CACurrentMediaTime();
    if (dir < 0) { self.padHeldDir = -1; return; }
    if (dir != self.padHeldDir) {
        self.padHeldDir = dir;
        self.padNextRepeatAt = now + 0.40;
        [self movePanelFocus:dir];
    } else if (now >= self.padNextRepeatAt) {
        self.padNextRepeatAt = now + 0.12;
        [self movePanelFocus:dir];
    }
}

- (NSDictionary *)debugPanelSnapshot {
    UIButton *b = self.panelOpen ? [self panelFocusedButton] : nil;
    NSString *title = b.configuration.title ?: [b titleForState:UIControlStateNormal] ?: @"";
    return @{
        @"attached": @(self.container.superview != nil),
        @"panel_open": @(self.panelOpen),
        @"gated": @(ShimGuestGated()),
        @"focus_row": @(self.padFocusRow),
        @"focus_col": @(self.padFocusCol),
        @"focus_title": title,
        @"ring_visible": @(self.panelFocusRing != nil && !self.panelFocusRing.hidden),
        @"rows": @([self panelFocusRows].count),
        @"activations": @(self.padActivations),
        @"hud_enabled": @(ShimPerfHUDIsEnabled()),
    };
}

- (void)detachFromHostView {
    [self setPanelOpenState:NO fromGamepad:NO];
    atomic_store(&gShimGuestInputGated, 0);
    if (self.gamepadPollTimer) {
        [self.gamepadPollTimer invalidate];
        self.gamepadPollTimer = nil;
    }
    if (self.liveControlTimer) {
        [self.liveControlTimer invalidate];
        self.liveControlTimer = nil;
    }
    if (self.telemetryTimer) {
        [self.telemetryTimer invalidate];
        self.telemetryTimer = nil;
    }
    if (self.container) {
        [self.container removeFromSuperview];
        self.container = nil;
    }
}

- (void)togglePerfHud {
    ShimPerfHUDToggle();
}

- (void)refreshPerfButtons {
    BOOL on = ShimPerfHUDIsEnabled();
    if (self.perfPillButton) {
        UIColor *teal = ShimSpatialTeal();
        self.perfPillButton.backgroundColor = on
            ? [teal colorWithAlphaComponent:0.24]
            : [UIColor colorWithRed:0.06 green:0.08 blue:0.12 alpha:0.62];
        self.perfPillButton.tintColor = on ? teal : UIColor.whiteColor;
        self.perfPillButton.layer.borderColor = (on ? [teal colorWithAlphaComponent:0.55] : [UIColor colorWithWhite:1.0 alpha:0.22]).CGColor;
    }
    if (self.perfToggle) {
        [self refreshChip:self.perfToggle active:on title:on ? @"HUD: On" : @"HUD: Off"];
    }
}

- (void)refreshPadLayoutButtons {
    BOOL globalScopeInEdit = (self.editModeOn && !self.padView.editingPerGameScope);
    NSString *curStyle = globalScopeInEdit ? ShimVirtualPadGetGlobalLayout() : ShimVirtualPadGetLayout();
    ShimPadLayoutKind k = ShimParsePadLayout(curStyle);
    if (self.xboxBtn) [self refreshChip:self.xboxBtn active:(k == ShimPadLayoutXbox) title:@"Xbox"];
    if (self.psBtn) [self refreshChip:self.psBtn active:(k == ShimPadLayoutPS) title:@"PS"];
    if (self.nsBtn) [self refreshChip:self.nsBtn active:(k == ShimPadLayoutSwitch) title:@"Switch"];
    if (self.panelScopeBtn) {
        BOOL hasGame = (gActivePadGameId.length > 0);
        self.panelScopeBtn.hidden = !hasGame;
        if (hasGame) {
            BOOL hasOv = ShimVPadHasGameOverride(NSUserDefaults.standardUserDefaults, gActivePadGameId);
            [self refreshChip:self.panelScopeBtn active:hasOv
                        title:hasOv ? ShimOverlayLoc(@"仅此游戏", @"Per-Game")
                                    : ShimOverlayLoc(@"全局", @"Global")];
        }
    }
}

- (void)applyPadLayoutChange {
    if (!self.editModeOn) {
        [self.padView reloadActiveProfilePrefs];
    }
    BOOL globalScopeInEdit = (self.editModeOn && !self.padView.editingPerGameScope);
    NSString *curStyle = globalScopeInEdit ? ShimVirtualPadGetGlobalLayout() : ShimVirtualPadGetLayout();
    ShimPadLayoutKind k = ShimParsePadLayout(curStyle);
    [self.padView applyLayoutKind:k];
    [self refreshPadLayoutButtons];
    [self refreshEditBar];
    if (self.padOn) {
        ShimConnectVirtualGC(k);
    }
}

- (void)selectPadStyleByKey:(NSString *)key {
    if (self.editModeOn && !self.padView.editingPerGameScope) {
        ShimVirtualPadSetGlobalLayout(key);
    } else {
        ShimVirtualPadSetLayout(key);
    }
}

- (void)selectXboxLayout { [self selectPadStyleByKey:@"xbox"]; }
- (void)selectPSLayout { [self selectPadStyleByKey:@"ps"]; }
- (void)selectSwitchLayout { [self selectPadStyleByKey:@"ns"]; }

- (void)togglePanelScope {
    if (!gActivePadGameId.length) return;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if (ShimVPadHasGameOverride(ud, gActivePadGameId)) {
        ShimVirtualPadClearGameOverride(gActivePadGameId);
    } else {
        ShimVPadSaveGameProfile(ud, gActivePadGameId, gActivePadGameName,
                                ShimVirtualPadGetLayout(), [self.padView currentGeometryDict]);
        [NSNotificationCenter.defaultCenter postNotificationName:kShimPadLayoutNotif object:gActivePadGameId];
    }
}

- (void)refreshHdrButtons {
    NSString *cur = ([[NSUserDefaults standardUserDefaults] stringForKey:@"MCAutoHDRMode"] ?: @"pumbo").lowercaseString;
    if (self.hdrOffBtn) [self refreshChip:self.hdrOffBtn active:[cur isEqualToString:@"off"] title:ShimOverlayLoc(@"关", @"Off")];
    if (self.hdrNhdrBtn) [self refreshChip:self.hdrNhdrBtn active:[cur isEqualToString:@"nhdr"] title:@"NHDR"];
    if (self.hdrPumboBtn) [self refreshChip:self.hdrPumboBtn active:[cur isEqualToString:@"pumbo"] title:@"Pumbo"];
    if (self.hdrBtBtn) [self refreshChip:self.hdrBtBtn active:[cur isEqualToString:@"bt2446a"] title:@"BT2446A"];
}

- (void)applyLiveHdrMode:(NSString *)mode {
    if (!mode.length) return;
    NSString *norm = mode.lowercaseString;
    if (!([norm isEqualToString:@"off"] || [norm isEqualToString:@"nhdr"] || [norm isEqualToString:@"pumbo"] || [norm isEqualToString:@"bt2446a"])) {
        return;
    }
    unsetenv("SHIM_AUTO_HDR");
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setObject:norm forKey:@"MCAutoHDRMode"];
    [ud synchronize];
    ShimEnhancerReloadSettings();
    [self refreshHdrButtons];
    [self refreshOverlayStatusLabel];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf refreshOverlayStatusLabel];
    });
    NSLog(@"SHIM LIVE HDR switched -> %@", norm);
}

- (void)selectHdrChip:(UIButton *)sender {
    [self applyLiveHdrMode:sender.accessibilityIdentifier ?: @"pumbo"];
}

- (NSString *)effectiveHapticsMode {
    NSString *ud = [NSUserDefaults.standardUserDefaults stringForKey:@"MCHapticsMode"];
    if (ud.length) return ud.lowercaseString;
    NSString *rel = [[NSBundle.mainBundle.infoDictionary[@"MCReleaseChannel"] ?: @"beta" description] lowercaseString];
    return [rel isEqualToString:@"stable"] ? @"off" : @"auto";
}

- (void)refreshHapticsButton {
    if (!self.hapticsToggle) return;
    NSString *m = [self effectiveHapticsMode];
    BOOL on = ![m isEqualToString:@"off"];
    NSString *title = on
        ? ShimOverlayLoc(@"震动: 开", @"Haptics: On")
        : ShimOverlayLoc(@"震动: 关", @"Haptics: Off");
    [self refreshChip:self.hapticsToggle active:on title:title];
}

- (void)applyLiveHapticsMode:(NSString *)mode {
    NSString *norm = mode.lowercaseString;
    if (!([norm isEqualToString:@"auto"] || [norm isEqualToString:@"off"] ||
          [norm isEqualToString:@"native"] || [norm isEqualToString:@"audio"])) {
        return;
    }
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setObject:norm forKey:@"MCHapticsMode"];
    [ud synchronize];
    ShimHapticsReloadSettings();
    [self refreshHapticsButton];
    if (![norm isEqualToString:@"off"]) {
        ShimHapticsPlayButtonPress((int)SHIM_HBTN_STICK, 1.0f);
    }
    NSLog(@"SHIM LIVE HAPTICS switched -> %@", norm);
}

- (void)toggleHapticsQuick {
    NSString *cur = [self effectiveHapticsMode];
    [self applyLiveHapticsMode:[cur isEqualToString:@"off"] ? @"auto" : @"off"];
}

- (void)refreshEditBar {
    if (!self.editBar) return;
    self.editBar.hidden = !self.editModeOn;
    if (self.editLayoutBtn) {
        [self refreshChip:self.editLayoutBtn active:self.editModeOn
                    title:self.editModeOn ? ShimOverlayLoc(@"退出布局编辑", @"Editing Layout")
                                          : ShimOverlayLoc(@"编辑按键布局", @"Edit Pad Layout")];
    }
    if (!self.editModeOn) return;
    BOOL canGame = [self.padView canUsePerGameScope];
    BOOL perGame = self.padView.editingPerGameScope;
    BOOL hasOv = [self.padView activeGameHasOverride];
    if (self.editScopeBtn) {
        self.editScopeBtn.hidden = !canGame;
        if (canGame) {
            [self refreshChip:self.editScopeBtn active:perGame
                        title:perGame ? ShimOverlayLoc(@"仅此游戏", @"Per-Game")
                                      : ShimOverlayLoc(@"全局默认", @"Global")];
        }
    }
    if (self.editFollowGlobalBtn) {
        self.editFollowGlobalBtn.hidden = !(canGame && hasOv);
    }
    NSString *selName = [self.padView selectedDisplayName];
    NSInteger selPct = (NSInteger)llround([self.padView selectedScaleValue] * 100.0);
    NSInteger globPct = (NSInteger)llround([self.padView globalScaleValue] * 100.0);
    NSInteger alphaPct = (NSInteger)llround([self.padView padAlphaValue] * 100.0);
    self.editInfoLbl.text = [NSString stringWithFormat:ShimOverlayLoc(@"选中[%@] %ld%% · 全 %ld%% · 拖挪", @"Sel[%@] %ld%% · All %ld%% · Drag"),
                             selName, (long)selPct, (long)globPct];
    [self refreshChip:self.editAlphaBtn active:NO
                title:[NSString stringWithFormat:ShimOverlayLoc(@"透%ld%%", @"%ld%%"), (long)alphaPct]];
}

- (void)toggleEditScope {
    [self.padView setEditingScopePerGame:!self.padView.editingPerGameScope];
    [self refreshPadLayoutButtons];
}

- (void)editFollowGlobal {
    [self.padView followGlobalProfile];
    [self refreshPadLayoutButtons];
}

- (void)enterPadEditMode {
    if (self.editModeOn) {
        [self exitPadEditMode];
        return;
    }
    if (!self.padOn) [self togglePad];
    [self setPanelOpenState:NO fromGamepad:NO];
    self.editModeOn = YES;
    self.padView.editMode = YES;
    [self.container bringSubviewToFront:self.editBar];
    [self refreshEditBar];
}

- (void)exitPadEditMode {
    self.editModeOn = NO;
    self.padView.editMode = NO;
    [self refreshEditBar];
}

- (void)editSelectedSmaller { [self.padView adjustSelectedScaleBy:-0.10]; }
- (void)editSelectedLarger  { [self.padView adjustSelectedScaleBy:0.10]; }
- (void)editGlobalSmaller   { [self.padView adjustGlobalScaleBy:-0.05]; }
- (void)editGlobalLarger    { [self.padView adjustGlobalScaleBy:0.05]; }
- (void)editCycleAlpha      { [self.padView cyclePadAlpha]; }
- (void)editResetLayout     { [self.padView resetCustomLayout]; }

static GCControllerButtonInput *ShimResolveButtonByName(GCExtendedGamepad *gp, NSString *name, ShimHapticsButtonKind *outHK) {
    if (!gp || !name.length) return nil;
    NSString *b = name.lowercaseString;
    if (outHK) *outHK = SHIM_HBTN_FACE;
    if ([b isEqualToString:@"a"] || [b isEqualToString:@"cross"]) return gp.buttonA;
    if ([b isEqualToString:@"b"] || [b isEqualToString:@"circle"]) return gp.buttonB;
    if ([b isEqualToString:@"x"] || [b isEqualToString:@"square"]) return gp.buttonX;
    if ([b isEqualToString:@"y"] || [b isEqualToString:@"triangle"]) return gp.buttonY;
    if ([b isEqualToString:@"l1"] || [b isEqualToString:@"lb"]) { if (outHK) *outHK = SHIM_HBTN_SHOULDER; return gp.leftShoulder; }
    if ([b isEqualToString:@"r1"] || [b isEqualToString:@"rb"]) { if (outHK) *outHK = SHIM_HBTN_SHOULDER; return gp.rightShoulder; }
    if ([b isEqualToString:@"l2"] || [b isEqualToString:@"lt"]) { if (outHK) *outHK = SHIM_HBTN_TRIGGER; return gp.leftTrigger; }
    if ([b isEqualToString:@"r2"] || [b isEqualToString:@"rt"]) { if (outHK) *outHK = SHIM_HBTN_TRIGGER; return gp.rightTrigger; }
    if ([b isEqualToString:@"l3"] || [b isEqualToString:@"ls_click"]) { if (outHK) *outHK = SHIM_HBTN_STICK; return gp.leftThumbstickButton; }
    if ([b isEqualToString:@"r3"] || [b isEqualToString:@"rs_click"]) { if (outHK) *outHK = SHIM_HBTN_STICK; return gp.rightThumbstickButton; }
    if ([b isEqualToString:@"menu"] || [b isEqualToString:@"start"]) { if (outHK) *outHK = SHIM_HBTN_MENU; return gp.buttonMenu; }
    if ([b isEqualToString:@"options"] || [b isEqualToString:@"select"] || [b isEqualToString:@"back"]) { if (outHK) *outHK = SHIM_HBTN_MENU; return gp.buttonOptions; }
    return nil;
}

static void ShimEnsureLiveVirtualGC(void) {
    if (!gVirtualGC || !gVirtualConnected) {
        ShimConnectVirtualGC(gVirtualProfileLayout);
    }
}

- (void)writeSignalTelemetryLineIfEnabled {
    if (!self.signalLogEnabled) return;
    NSMutableDictionary *entry = [NSMutableDictionary new];
    entry[@"ts"] = @(CFAbsoluteTimeGetCurrent());
    entry[@"pad_on"] = @(self.padOn);
    if (ShimGetAutoHDRTelemetry) {
        NSDictionary *vt = ShimGetAutoHDRTelemetry();
        if ([vt isKindOfClass:NSDictionary.class]) entry[@"video"] = vt;
    }
    NSDictionary *at = ShimDynGetAudioTelemetry();
    if ([at isKindOfClass:NSDictionary.class]) entry[@"audio"] = at;
    if (ShimGetHapticsTelemetry) {
        NSDictionary *ht = ShimGetHapticsTelemetry();
        if ([ht isKindOfClass:NSDictionary.class]) entry[@"haptics"] = ht;
    }
    NSError *err = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:entry options:0 error:&err];
    if (!json || err) return;
    NSMutableData *line = [json mutableCopy];
    [line appendBytes:"\n" length:1];
    NSString *logPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/shim_signal_telemetry.jsonl"];
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:logPath]) {
        [fm createFileAtPath:logPath contents:line attributes:nil];
    } else {
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:line];
            [fh closeFile];
        }
    }
}

- (void)pollLiveControlFile {
    NSString *ctrlPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/.mc_live_hdr"];
    if (access(ctrlPath.UTF8String, F_OK) != 0) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *raw = [NSString stringWithContentsOfFile:ctrlPath encoding:NSUTF8StringEncoding error:nil];
    [fm removeItemAtPath:ctrlPath error:nil];
    if (!raw.length) return;

    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    BOOL enhDirty = NO;
    BOOL audDirty = NO;
    BOOL hapDirty = NO;
    NSArray<NSString *> *tokens = [raw componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    for (NSString *tok in tokens) {
        if (!tok.length) continue;
        NSString *low = tok.lowercaseString;
        if ([low isEqualToString:@"hud=0"] || [low isEqualToString:@"hud=off"]) {
            ShimPerfHUDSetEnabled(NO);
            [self refreshPerfButtons];
        } else if ([low isEqualToString:@"hud=1"] || [low isEqualToString:@"hud=on"]) {
            ShimPerfHUDSetEnabled(YES);
            [self refreshPerfButtons];
        } else if ([low isEqualToString:@"telemetry=1"] || [low isEqualToString:@"telemetry=on"]) {
            self.signalLogEnabled = YES;
            [self writeSignalTelemetryLineIfEnabled];
        } else if ([low isEqualToString:@"telemetry=0"] || [low isEqualToString:@"telemetry=off"]) {
            self.signalLogEnabled = NO;
        } else if ([low isEqualToString:@"pad=1"] || [low isEqualToString:@"pad=on"]) {
            if (!self.padOn) [self togglePad];
        } else if ([low isEqualToString:@"pad=0"] || [low isEqualToString:@"pad=off"]) {
            if (self.padOn) [self togglePad];
        } else if ([low hasPrefix:@"upscale="]) {
            NSString *v = [low substringFromIndex:8];
            if ([v isEqualToString:@"auto"] || [v isEqualToString:@"off"] || [v isEqualToString:@"quality"] ||
                [v isEqualToString:@"balanced"] || [v isEqualToString:@"performance"]) {
                unsetenv("SHIM_UPSCALE_MODE");
                [ud setObject:v forKey:@"MCUpscaleMode"];
                enhDirty = YES;
            }
        } else if ([low hasPrefix:@"cap="]) {
            NSString *v = [low substringFromIndex:4];
            if ([v isEqualToString:@"auto"] || [v isEqualToString:@"0"] || [v isEqualToString:@"30"] ||
                [v isEqualToString:@"60"] || [v isEqualToString:@"80"] || [v isEqualToString:@"120"]) {
                unsetenv("SHIM_FRAME_CAP");
                [ud setObject:v forKey:@"MCFrameCap"];
                NSMutableDictionary *pg = [[ud dictionaryForKey:@"MCPerGameFrameCaps"] mutableCopy];
                if (pg && gActivePadGameId.length) {
                    pg[gActivePadGameId] = v;
                    [ud setObject:pg forKey:@"MCPerGameFrameCaps"];
                }
                enhDirty = YES;
            }
        } else if ([low hasPrefix:@"fg="]) {
            NSString *v = [low substringFromIndex:3];
            if ([v isEqualToString:@"off"] || [v isEqualToString:@"2x"] || [v isEqualToString:@"2x_force"]) {
                unsetenv("SHIM_FRAMEGEN_MODE");
                [ud setObject:v forKey:@"MCFrameGenMode"];
                enhDirty = YES;
            }
        } else if ([low hasPrefix:@"rcas="]) {
            NSString *v = [low substringFromIndex:5];
            if ([v isEqualToString:@"off"] || [v isEqualToString:@"medium"] || [v isEqualToString:@"high"]) {
                unsetenv("SHIM_SHARPNESS");
                [ud setObject:v forKey:@"MCSharpnessMode"];
                enhDirty = YES;
            }
        } else if ([low hasPrefix:@"hdr="]) {
            [self applyLiveHdrMode:[low substringFromIndex:4]];
        } else if ([low hasPrefix:@"audio="]) {
            NSString *v = [low substringFromIndex:6];
            if ([v isEqualToString:@"auto"] || [v isEqualToString:@"native"] || [v isEqualToString:@"off"]) {
                unsetenv("SHIM_SPATIAL_AUDIO");
                [ud setObject:v forKey:@"MCSpatialAudioMode"];
                audDirty = YES;
            }
        } else if ([low hasPrefix:@"headtrack="]) {
            NSString *v = [low substringFromIndex:10];
            BOOL ht = ([v isEqualToString:@"1"] || [v isEqualToString:@"on"] || [v isEqualToString:@"true"]);
            unsetenv("SHIM_HEAD_TRACKING");
            [ud setBool:ht forKey:@"MCHeadTrackingEnabled"];
            audDirty = YES;
        } else if ([low hasPrefix:@"haptics="]) {
            [self applyLiveHapticsMode:[low substringFromIndex:8]];
        } else if ([low hasPrefix:@"haptics_str="]) {
            NSString *v = [low substringFromIndex:12];
            if ([v isEqualToString:@"low"] || [v isEqualToString:@"medium"] || [v isEqualToString:@"high"]) {
                unsetenv("SHIM_HAPTICS_STRENGTH");
                [ud setObject:v forKey:@"MCHapticsStrength"];
                hapDirty = YES;
            }
        } else if ([low hasPrefix:@"deband="]) {
            NSString *db = [low substringFromIndex:7];
            if ([db isEqualToString:@"off"] || [db isEqualToString:@"low"] || [db isEqualToString:@"medium"]) {
                unsetenv("SHIM_DEBAND_MODE");
                [ud setObject:db forKey:@"MCDebandMode"];
                enhDirty = YES;
            }
        } else if ([low isEqualToString:@"clear_input"]) {
            if (gVirtualGC && gVirtualConnected) {
                GCExtendedGamepad *gp = gVirtualGC.extendedGamepad;
                if (gp) {
                    ShimDispatchVirtualPad(gp.leftThumbstick, 0.0f, 0.0f);
                    ShimDispatchVirtualPad(gp.rightThumbstick, 0.0f, 0.0f);
                    ShimDispatchVirtualPad(gp.dpad, 0.0f, 0.0f);
                    NSArray<GCControllerButtonInput *> *allBtns = @[
                        gp.buttonA, gp.buttonB, gp.buttonX, gp.buttonY,
                        gp.leftShoulder, gp.rightShoulder, gp.leftTrigger, gp.rightTrigger, gp.buttonMenu
                    ];
                    for (GCControllerButtonInput *b in allBtns) ShimDispatchVirtualButton(b, 0.0f);
                    if (gp.buttonOptions) ShimDispatchVirtualButton(gp.buttonOptions, 0.0f);
                }
            }
        } else if ([low hasPrefix:@"ls="] || [low hasPrefix:@"rs="] || [low hasPrefix:@"dpad="]) {
            ShimEnsureLiveVirtualGC();
            BOOL isLS = [low hasPrefix:@"ls="];
            BOOL isRS = [low hasPrefix:@"rs="];
            NSString *coords = [low substringFromIndex:(isLS || isRS) ? 3 : 5];
            NSArray<NSString *> *parts = [coords componentsSeparatedByString:@","];
            if (parts.count == 2 && gVirtualGC.extendedGamepad) {
                float x = fmaxf(-1.0f, fminf(1.0f, parts[0].floatValue));
                float y = fmaxf(-1.0f, fminf(1.0f, parts[1].floatValue));
                GCExtendedGamepad *gp = gVirtualGC.extendedGamepad;
                GCControllerDirectionPad *pad = isLS ? gp.leftThumbstick : (isRS ? gp.rightThumbstick : gp.dpad);
                ShimDispatchVirtualPad(pad, x, y);
            }
        } else if ([low hasPrefix:@"btn="] || [low hasPrefix:@"tap="]) {
            ShimEnsureLiveVirtualGC();
            BOOL isTap = [low hasPrefix:@"tap="];
            NSString *arg = [low substringFromIndex:4];
            NSArray<NSString *> *parts = [arg componentsSeparatedByString:@":"];
            NSString *bName = parts.firstObject;
            ShimHapticsButtonKind hk = SHIM_HBTN_FACE;
            GCControllerButtonInput *btn = ShimResolveButtonByName(gVirtualGC.extendedGamepad, bName, &hk);
            if (btn) {
                if (isTap) {
                    int ms = (parts.count >= 2) ? MAX(20, MIN(3000, parts[1].intValue)) : 80;
                    ShimDispatchVirtualButton(btn, 1.0f);
                    ShimHapticsPlayButtonPress((int)hk, 1.0f);
                    ShimDynAudioNotifyActionButton(0);
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)ms * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                        ShimDispatchVirtualButton(btn, 0.0f);
                    });
                } else {
                    float val = (parts.count >= 2) ? fmaxf(0.0f, fminf(1.0f, parts[1].floatValue)) : 1.0f;
                    ShimDispatchVirtualButton(btn, val);
                    if (val > 0.1f) {
                        ShimHapticsPlayButtonPress((int)hk, val);
                        ShimDynAudioNotifyActionButton(0);
                    }
                }
            }
        } else if ([low hasPrefix:@"key="]) {
            NSString *arg = [low substringFromIndex:4];
            NSArray<NSString *> *parts = [arg componentsSeparatedByString:@":"];
            NSString *kName = parts.firstObject;
            int ms = (parts.count >= 2) ? MAX(20, MIN(2000, parts[1].intValue)) : 60;
            unsigned short kc = 0;
            NSString *chars = @"";
            if ([kName isEqualToString:@"enter"] || [kName isEqualToString:@"return"]) { kc = 36; chars = @"\r"; }
            else if ([kName isEqualToString:@"esc"]) { kc = 53; chars = @"\x1b"; }
            else if ([kName isEqualToString:@"space"]) { kc = 49; chars = @" "; }
            else if ([kName isEqualToString:@"tab"]) { kc = 48; chars = @"\t"; }
            else if (kName.length == 1) {
                unichar ch = [kName characterAtIndex:0];
                kc = ShimAsciiToKeyCode(ch);
                chars = kName;
            } else {
                kc = (unsigned short)kName.intValue;
            }
            ShimInjectKey(kc, chars, YES);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)ms * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                ShimInjectKey(kc, chars, NO);
            });
        } else if ([low isEqualToString:@"edit=1"] || [low isEqualToString:@"edit=on"]) {
            [self enterPadEditMode];
        } else if ([low isEqualToString:@"edit=0"] || [low isEqualToString:@"edit=off"]) {
            [self exitPadEditMode];
        } else {
            [self applyLiveHdrMode:low];
        }
    }
    if (enhDirty || audDirty || hapDirty) {
        [ud synchronize];
        if (enhDirty) {
            ShimEnhancerReloadSettings();
            [self refreshHdrButtons];
            [self refreshOverlayStatusLabel];
        }
        if (audDirty) ShimDynAudioReloadSettings();
        if (hapDirty) {
            ShimHapticsReloadSettings();
            [self refreshHapticsButton];
        }
    }
}

- (void)refreshChip:(UIButton *)b active:(BOOL)on title:(NSString *)t {
    UIButtonConfiguration *cfg = b.configuration;
    UIColor *teal = ShimSpatialTeal();
    UIColor *fg = on ? [UIColor colorWithRed:0.02 green:0.07 blue:0.09 alpha:1.0] : [UIColor colorWithWhite:0.94 alpha:1.0];
    if (cfg) {
        if (t != nil) cfg.title = t;
        cfg.baseForegroundColor = fg;
        b.configuration = cfg;
    } else if (t != nil) {
        [b setTitle:t forState:UIControlStateNormal];
        [b setTitleColor:fg forState:UIControlStateNormal];
    }
    b.backgroundColor = on ? teal : [UIColor colorWithWhite:1.0 alpha:0.08];
    b.layer.borderColor = on ? [UIColor colorWithWhite:1.0 alpha:0.52].CGColor : [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
}

- (void)togglePad {
    if (!self.padOn) {
        ShimPadLayoutKind k = ShimParsePadLayout(ShimVirtualPadGetLayout());
        [self.padView applyLayoutKind:k];
        self.padView.hidden = NO;
        ShimConnectVirtualGC(k);
        self.padOn = YES;
        [self refreshChip:self.padToggle active:YES title:@"Pad: On"];
        [self refreshPadLayoutButtons];
        NSLog(@"SHIM OVERLAY custom virtualPad connected (layout=%@)", ShimPadLayoutKeyName(k));
    } else {
        if (self.editModeOn) [self exitPadEditMode];
        self.padView.hidden = YES;
        ShimDisconnectVirtualGC();
        self.padOn = NO;
        [self refreshChip:self.padToggle active:NO title:@"Pad: Off"];
        NSLog(@"SHIM OVERLAY custom virtualPad disconnected");
    }
}

- (void)toggleKbm {
    self.kbmOpen = !self.kbmOpen;
    self.kbmBar.hidden = !self.kbmOpen;
    [self refreshChip:self.kbmToggle active:self.kbmOpen title:self.kbmOpen ? @"KB/M: On" : @"KB/M: Off"];
    if (!self.kbmOpen && [self.softKeyField isFirstResponder]) [self.softKeyField resignFirstResponder];
}

- (void)toggleMouseBtn {
    BOOL next = !ShimGetRightClickMode();
    ShimSetRightClickMode(next);
    [self refreshChip:self.mouseBtn active:next title:next ? @"RMB" : @"LMB"];
}

- (void)toggleShift {
    NSUInteger cur = ShimGetStickyModifiers();
    NSUInteger next = cur ^ SHIM_MOD_SHIFT;
    ShimSetStickyModifiers(next);
    [self refreshChip:self.shiftBtn active:(next & SHIM_MOD_SHIFT) != 0 title:@"Shift"];
}

- (void)toggleCmd {
    NSUInteger cur = ShimGetStickyModifiers();
    NSUInteger next = cur ^ SHIM_MOD_CMD;
    ShimSetStickyModifiers(next);
    [self refreshChip:self.cmdBtn active:(next & SHIM_MOD_CMD) != 0 title:@"Cmd"];
}

- (void)setSoftKeyboardVisible:(BOOL)visible isAuto:(BOOL)isAuto {
    if (visible) {
        if (isAuto && GCKeyboard.coalescedKeyboard != nil) return;
        if (!self.softKeyField) return;
        if (isAuto) {
            if (![self.softKeyField isFirstResponder]) {
                self.softKbdOpenedAuto = YES;
            }
        } else {
            self.softKbdOpenedAuto = NO;
        }
        if (![self.softKeyField isFirstResponder]) {
            [self.softKeyField resetSentinel];
            [self.softKeyField becomeFirstResponder];
        }
        [self refreshChip:self.kbdBtn active:YES title:nil];
    } else {
        if (isAuto && !self.softKbdOpenedAuto) return;
        self.softKbdOpenedAuto = NO;
        if ([self.softKeyField isFirstResponder]) {
            [self.softKeyField resignFirstResponder];
        }
        [self refreshChip:self.kbdBtn active:NO title:nil];
    }
}

- (void)toggleSoftKbd {
    if ([self.softKeyField isFirstResponder]) {
        [self setSoftKeyboardVisible:NO isAuto:NO];
    } else {
        [self setSoftKeyboardVisible:YES isAuto:NO];
    }
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    (void)textField;
    ShimInjectKey(36, @"\r", YES);
    ShimInjectKey(36, @"\r", NO);
    return NO;
}

- (void)keyDown:(UIButton *)b {
    NSString *ch = b.tag == 53 ? @"\x1b" : b.tag == 49 ? @" " : b.tag == 48 ? @"\t" : b.tag == 36 ? @"\r" : @"";
    ShimInjectKey((unsigned short)b.tag, ch, YES);
}

- (void)keyUp:(UIButton *)b {
    NSString *ch = b.tag == 53 ? @"\x1b" : b.tag == 49 ? @" " : b.tag == 48 ? @"\t" : b.tag == 36 ? @"\r" : @"";
    ShimInjectKey((unsigned short)b.tag, ch, NO);
}

@end

static UIWindow *ShimOverlayActiveKeyWindow(void) {
    UIWindow *fallback = nil;
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)sc;
        if (ws.activationState != UISceneActivationStateForegroundActive && fallback) continue;
        for (UIWindow *win in ws.windows) {
            if (win.hidden || win.alpha < 0.01) continue;
            if (win.isKeyWindow) return win;
            if (!fallback) fallback = win;
        }
    }
    return fallback;
}

__attribute__((visibility("default")))
void ShimOverlayShowOpticalCursorAt(CGPoint uikitPt, BOOL visible) {
    [gOpticalCursorHideTimer invalidate];
    gOpticalCursorHideTimer = nil;
    if (!visible) {
        if (gOpticalCursorView) gOpticalCursorView.hidden = YES;
        return;
    }
    UIWindow *win = ShimOverlayActiveKeyWindow();
    if (!win) return;
    UIView *cur = gOpticalCursorView;
    if (!cur) {
        cur = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 26, 26)];
        cur.userInteractionEnabled = NO;
        cur.layer.cornerRadius = 13.0;
        cur.backgroundColor = [UIColor colorWithRed:56.0 / 255.0 green:189.0 / 255.0 blue:248.0 / 255.0 alpha:0.82];
        cur.layer.borderWidth = 2.5;
        cur.layer.borderColor = UIColor.whiteColor.CGColor;
        cur.layer.shadowColor = UIColor.blackColor.CGColor;
        cur.layer.shadowOpacity = 0.45;
        cur.layer.shadowRadius = 4.0;
        cur.layer.shadowOffset = CGSizeMake(0, 1);
        cur.layer.zPosition = 999999.0;
        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(10, 10, 6, 6)];
        dot.layer.cornerRadius = 3.0;
        dot.backgroundColor = UIColor.whiteColor;
        [cur addSubview:dot];
        gOpticalCursorView = cur;
    }
    if (cur.superview != win) {
        [win addSubview:cur];
    }
    [win bringSubviewToFront:cur];
    cur.center = uikitPt;
    cur.hidden = NO;
    gOpticalCursorHideTimer = [NSTimer scheduledTimerWithTimeInterval:2.8 repeats:NO block:^(__unused NSTimer *t) {
        gOpticalCursorView.hidden = YES;
    }];
}

__attribute__((visibility("default")))
void ShimPreviewVirtualPadInView(UIView *host, NSString *layoutName) {
    if (!host) return;
    if (layoutName.length) {
        ShimVirtualPadSetLayout(layoutName);
    }
    ShimInputOverlayController *ctrl = [ShimInputOverlayController shared];
    [ctrl attachToHostView:host];
    if (!ctrl.padOn) [ctrl togglePad];
}

// Attach only the in-game overlay chrome (no virtual pad) — used by Simulator gamepad E2E.
__attribute__((visibility("default")))
void ShimPreviewOverlayInView(UIView *host) {
    if (!host) return;
    [[ShimInputOverlayController shared] attachToHostView:host];
}

__attribute__((visibility("default")))
void ShimDetachOverlayPreview(void) {
    [[ShimInputOverlayController shared] detachFromHostView];
}

__attribute__((visibility("default")))
NSDictionary *ShimOverlayDebugSnapshot(void) {
    return [[ShimInputOverlayController shared] debugPanelSnapshot];
}

__attribute__((visibility("default")))
BOOL ShimOverlayIsVirtualPadEnabled(void) {
    return [ShimInputOverlayController shared].padOn;
}

__attribute__((visibility("default")))
void ShimOverlaySetVirtualPadEnabled(BOOL enabled) {
    dispatch_block_t blk = ^{
        ShimInputOverlayController *ctrl = [ShimInputOverlayController shared];
        [ctrl attachIfReady];
        if (enabled != ctrl.padOn) {
            [ctrl togglePad];
        }
    };
    if (NSThread.isMainThread) {
        blk();
    } else {
        dispatch_async(dispatch_get_main_queue(), blk);
    }
}

__attribute__((visibility("default")))
void ShimOverlayToggleVirtualPad(void) {
    dispatch_block_t blk = ^{
        ShimInputOverlayController *ctrl = [ShimInputOverlayController shared];
        [ctrl attachIfReady];
        [ctrl togglePad];
    };
    if (NSThread.isMainThread) {
        blk();
    } else {
        dispatch_async(dispatch_get_main_queue(), blk);
    }
}

__attribute__((visibility("default")))
void ShimOverlayEnterPadEditMode(void) {
    dispatch_block_t blk = ^{
        ShimInputOverlayController *ctrl = [ShimInputOverlayController shared];
        [ctrl attachIfReady];
        [ctrl enterPadEditMode];
    };
    if (NSThread.isMainThread) {
        blk();
    } else {
        dispatch_async(dispatch_get_main_queue(), blk);
    }
}

__attribute__((visibility("default")))
BOOL ShimOverlayIsPadEditMode(void) {
    return [ShimInputOverlayController shared].editModeOn;
}

__attribute__((visibility("default")))
void ShimOverlaySetPadAlpha(double alpha) {
    dispatch_block_t blk = ^{
        ShimInputOverlayController *ctrl = [ShimInputOverlayController shared];
        if (ctrl.padView) [ctrl.padView setPadAlphaDirect:(CGFloat)alpha];
    };
    if (NSThread.isMainThread) blk();
    else dispatch_async(dispatch_get_main_queue(), blk);
}

__attribute__((visibility("default")))
void ShimOverlaySetPadGlobalScale(double scale) {
    dispatch_block_t blk = ^{
        ShimInputOverlayController *ctrl = [ShimInputOverlayController shared];
        if (ctrl.padView) [ctrl.padView setGlobalScaleDirect:(CGFloat)scale];
    };
    if (NSThread.isMainThread) blk();
    else dispatch_async(dispatch_get_main_queue(), blk);
}

__attribute__((visibility("default")))
void ShimOverlayResetPadLayout(void) {
    dispatch_block_t blk = ^{
        ShimInputOverlayController *ctrl = [ShimInputOverlayController shared];
        if (ctrl.padView) [ctrl.padView resetCustomLayout];
    };
    if (NSThread.isMainThread) blk();
    else dispatch_async(dispatch_get_main_queue(), blk);
}

__attribute__((visibility("default")))
void ShimSetSoftKeyboardVisible(BOOL visible, BOOL isAuto) {
    dispatch_async(dispatch_get_main_queue(), ^{
        ShimInputOverlayController *ctrl = [ShimInputOverlayController shared];
        [ctrl attachIfReady];
        [ctrl setSoftKeyboardVisible:visible isAuto:isAuto];
    });
}

__attribute__((visibility("default")))
void ShimToggleSoftKeyboard(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        ShimInputOverlayController *ctrl = [ShimInputOverlayController shared];
        [ctrl attachIfReady];
        [ctrl toggleSoftKbd];
    });
}

__attribute__((constructor)) static void ShimInputOverlayInit(void) {
    ShimInstallGuestInputGate();
    NSNumber *flag = NSBundle.mainBundle.infoDictionary[@"SHIMInputOverlay"];
    if (flag && !flag.boolValue) {
        NSLog(@"SHIM OVERLAY disabled by Info.plist");
        return;
    }
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) { [[ShimInputOverlayController shared] attachIfReady]; }];
    [nc addObserverForName:@"SHIMOverlayBringToFrontNotification" object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) { [[ShimInputOverlayController shared] attachIfReady]; }];
    [nc addObserverForName:@"MCGameKeyboardToggleNotification" object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) {
                    ShimToggleSoftKeyboard();
                }];
    [nc addObserverForName:@"MCGameKeyboardSetVisibleNotification" object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *n) {
                    NSDictionary *info = n.userInfo;
                    ShimSetSoftKeyboardVisible([info[@"visible"] boolValue], [info[@"auto"] boolValue]);
                }];
    [nc addObserverForName:UIKeyboardWillHideNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) {
                    ShimInputOverlayController *ctrl = [ShimInputOverlayController shared];
                    ctrl.softKbdOpenedAuto = NO;
                    [ctrl refreshChip:ctrl.kbdBtn active:NO title:nil];
                }];
}
