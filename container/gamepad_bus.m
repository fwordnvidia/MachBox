// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "gamepad_bus.h"
#import "controller_haptics.h"
#import "mc_i18n.h"
#import "shim_loader.h"
#import "unified_hud.h"

#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>

NSString *const MCGamepadControlEnabledKey = @"MCGamepadControlEnabled";
NSString *const MCGamepadWorkModeKey = @"MCGamepadWorkMode";
NSString *const MCGamepadBusDidChangeNotification = @"MCGamepadBusDidChangeNotification";
NSString *const MCGamepadBusButtonsDidChangeNotification = @"MCGamepadBusButtonsDidChangeNotification";
NSString *const MCGamepadBusButtonsKey = @"buttons";
NSString *const MCGamepadBusConnectedKey = @"connected";

static NSString *const kNS2EnabledDefaultsKey = @"MCNS2BLEEnabled";
static NSString *const kNS2MouseDefaultsKey = @"MCNS2OpticalMouseEnabled";
static NSString *const kNS2SwapDefaultsKey = @"MCNS2SwapABXY";
static NSString *const kNS2SplitDefaultsKey = @"MCNS2SplitPlayers";

static int16_t mc_pad_axis_i16(float value) {
    if (!isfinite(value)) return 0;
    if (value > 1.0f) value = 1.0f;
    if (value < -1.0f) value = -1.0f;
    float scaled = (value < 0.0f) ? (value * 32768.0f) : (value * 32767.0f);
    long rounded = lroundf(scaled);
    if (rounded > 32767) return 32767;
    if (rounded < -32768) return -32768;
    return (int16_t)rounded;
}

static uint8_t mc_pad_trigger_u8(float value) {
    if (!isfinite(value)) return 0;
    if (value < 0.0f) value = 0.0f;
    if (value > 1.0f) value = 1.0f;
    long r = lroundf(value * 255.0f);
    return (uint8_t)(r > 255 ? 255 : (r < 0 ? 0 : r));
}

void machbox_gamepad_build_state(const MCGamepadRawSnapshot *raw, MachBoxGamepadState *out_state) {
    if (!out_state) return;
    memset(out_state, 0, sizeof(*out_state));
    if (!raw) return;

    uint16_t btns = 0;
    if (raw->dpad_up)    btns |= 0x0001u;
    if (raw->dpad_down)  btns |= 0x0002u;
    if (raw->dpad_left)  btns |= 0x0004u;
    if (raw->dpad_right) btns |= 0x0008u;
    if (raw->btn_start)  btns |= 0x0010u;
    if (raw->btn_back)   btns |= 0x0020u;
    if (raw->btn_ls)     btns |= 0x0040u;
    if (raw->btn_rs)     btns |= 0x0080u;
    if (raw->btn_lb)     btns |= 0x0100u;
    if (raw->btn_rb)     btns |= 0x0200u;
    if (raw->btn_home)   btns |= 0x0400u;

    bool outA = raw->swap_abxy ? raw->btn_b : raw->btn_a;
    bool outB = raw->swap_abxy ? raw->btn_a : raw->btn_b;
    bool outX = raw->swap_abxy ? raw->btn_y : raw->btn_x;
    bool outY = raw->swap_abxy ? raw->btn_x : raw->btn_y;
    if (outA) btns |= 0x1000u;
    if (outB) btns |= 0x2000u;
    if (outX) btns |= 0x4000u;
    if (outY) btns |= 0x8000u;

    out_state->buttons = btns;
    out_state->left_trigger = mc_pad_trigger_u8(raw->lt);
    out_state->right_trigger = mc_pad_trigger_u8(raw->rt);
    out_state->lx = mc_pad_axis_i16(raw->lx);
    out_state->ly = mc_pad_axis_i16(raw->ly);
    out_state->rx = mc_pad_axis_i16(raw->rx);
    out_state->ry = mc_pad_axis_i16(raw->ry);
    out_state->connected = 1;
}

void machbox_gamepad_build_micro_state(float dpad_x, float dpad_y,
                                       bool btn_a, bool btn_b, bool btn_x, bool btn_y,
                                       bool lb, bool rb, bool menu,
                                       bool swap_abxy,
                                       MachBoxGamepadState *out_state) {
    MCGamepadRawSnapshot snap;
    memset(&snap, 0, sizeof(snap));
    snap.lx = dpad_x;
    snap.ly = dpad_y;
    snap.dpad_left = (dpad_x < -0.55f);
    snap.dpad_right = (dpad_x > 0.55f);
    snap.dpad_down = (dpad_y < -0.55f);
    snap.dpad_up = (dpad_y > 0.55f);
    snap.btn_a = btn_a;
    snap.btn_b = btn_b;
    snap.btn_x = btn_x;
    snap.btn_y = btn_y;
    snap.btn_lb = lb;
    snap.btn_rb = rb;
    snap.btn_start = menu;
    snap.swap_abxy = swap_abxy;
    machbox_gamepad_build_state(&snap, out_state);
}

static int16_t mc_merge_axis_i16(int16_t a, int16_t b) {
    return (abs((int)a) >= abs((int)b)) ? a : b;
}

void machbox_gamepad_merge_states(const MachBoxGamepadState *a,
                                  const MachBoxGamepadState *b,
                                  MachBoxGamepadState *out_merged) {
    if (!out_merged) return;
    bool ca = (a && a->connected);
    bool cb = (b && b->connected);
    if (!ca && !cb) {
        memset(out_merged, 0, sizeof(*out_merged));
        return;
    }
    const uint8_t mergedHostButtons = (uint8_t)((a ? a->host_buttons : 0u) | (b ? b->host_buttons : 0u));
    if (ca && !cb) {
        *out_merged = *a;
        return;
    }
    if (!ca && cb) {
        *out_merged = *b;
        return;
    }
    out_merged->buttons = a->buttons | b->buttons;
    out_merged->left_trigger = (a->left_trigger >= b->left_trigger) ? a->left_trigger : b->left_trigger;
    out_merged->right_trigger = (a->right_trigger >= b->right_trigger) ? a->right_trigger : b->right_trigger;
    out_merged->lx = mc_merge_axis_i16(a->lx, b->lx);
    out_merged->ly = mc_merge_axis_i16(a->ly, b->ly);
    out_merged->rx = mc_merge_axis_i16(a->rx, b->rx);
    out_merged->ry = mc_merge_axis_i16(a->ry, b->ry);
    out_merged->host_buttons = mergedHostButtons;
    out_merged->connected = 1;
    memset(out_merged->reserved, 0, sizeof(out_merged->reserved));
}

static void mc_kbm_sync_vk(MCGamepadKbmTracker *tr, uint8_t vk, bool want_down,
                           MachBoxKbmKeyEmitFn key_fn, void *ctx) {
    if (tr->keys_down[vk] == want_down) return;
    tr->keys_down[vk] = want_down;
    if (key_fn) key_fn((int32_t)vk, want_down, ctx);
}

void machbox_gamepad_kbm_tick(MCGamepadKbmTracker *tracker,
                              const MachBoxGamepadState *pad,
                              MachBoxKbmKeyEmitFn key_fn,
                              MachBoxKbmMouseEmitFn mouse_fn,
                              void *ctx) {
    if (!tracker) return;
    if (!pad || !pad->connected) {
        for (uint16_t vk = 0; vk < 256; vk++) {
            if (tracker->keys_down[vk]) {
                tracker->keys_down[vk] = false;
                if (key_fn) key_fn((int32_t)vk, false, ctx);
            }
        }
        if (tracker->mouse_left_down) {
            tracker->mouse_left_down = false;
            if (mouse_fn) mouse_fn(MACHBOX_MOUSE_EV_LEFT_UP, 0, 0, ctx);
        }
        if (tracker->mouse_right_down) {
            tracker->mouse_right_down = false;
            if (mouse_fn) mouse_fn(MACHBOX_MOUSE_EV_RIGHT_UP, 0, 0, ctx);
        }
        return;
    }

    float lx = (float)pad->lx / 32767.0f;
    float ly = (float)pad->ly / 32767.0f;
    float rx = (float)pad->rx / 32767.0f;
    float ry = (float)pad->ry / 32767.0f;

    mc_kbm_sync_vk(tracker, 0x57 /* W */, (ly > 0.35f), key_fn, ctx);
    mc_kbm_sync_vk(tracker, 0x53 /* S */, (ly < -0.35f), key_fn, ctx);
    mc_kbm_sync_vk(tracker, 0x41 /* A */, (lx < -0.35f), key_fn, ctx);
    mc_kbm_sync_vk(tracker, 0x44 /* D */, (lx > 0.35f), key_fn, ctx);

    uint16_t b = pad->buttons;
    mc_kbm_sync_vk(tracker, 0x26 /* VK_UP */,    (b & 0x0001u) != 0, key_fn, ctx);
    mc_kbm_sync_vk(tracker, 0x28 /* VK_DOWN */,  (b & 0x0002u) != 0, key_fn, ctx);
    mc_kbm_sync_vk(tracker, 0x25 /* VK_LEFT */,  (b & 0x0004u) != 0, key_fn, ctx);
    mc_kbm_sync_vk(tracker, 0x27 /* VK_RIGHT */, (b & 0x0008u) != 0, key_fn, ctx);
    mc_kbm_sync_vk(tracker, 0x1B /* VK_ESCAPE */,(b & 0x0010u) != 0, key_fn, ctx);
    mc_kbm_sync_vk(tracker, 0x09 /* VK_TAB */,   (b & 0x0020u) != 0, key_fn, ctx);
    mc_kbm_sync_vk(tracker, 0x51 /* Q */,        (b & 0x0100u) != 0, key_fn, ctx);
    mc_kbm_sync_vk(tracker, 0x20 /* SPACE */,    (b & 0x0200u) != 0, key_fn, ctx);
    mc_kbm_sync_vk(tracker, 0x45 /* E */,        (b & 0x4000u) != 0, key_fn, ctx);
    mc_kbm_sync_vk(tracker, 0x49 /* I */,        (b & 0x8000u) != 0, key_fn, ctx);
    mc_kbm_sync_vk(tracker, 0x10 /* SHIFT */,    pad->left_trigger > 96, key_fn, ctx);

    bool wantL = ((b & 0x1000u) != 0) || (pad->right_trigger > 96);
    bool wantR = ((b & 0x2000u) != 0);
    if (wantL != tracker->mouse_left_down) {
        tracker->mouse_left_down = wantL;
        if (mouse_fn) mouse_fn(wantL ? MACHBOX_MOUSE_EV_LEFT_DOWN : MACHBOX_MOUSE_EV_LEFT_UP, 0, 0, ctx);
    }
    if (wantR != tracker->mouse_right_down) {
        tracker->mouse_right_down = wantR;
        if (mouse_fn) mouse_fn(wantR ? MACHBOX_MOUSE_EV_RIGHT_DOWN : MACHBOX_MOUSE_EV_RIGHT_UP, 0, 0, ctx);
    }

    if (fabsf(rx) > 0.14f || fabsf(ry) > 0.14f) {
        int32_t dx = (int32_t)lroundf(rx * 11.0f);
        int32_t dy = (int32_t)lroundf(-ry * 11.0f);
        if ((dx != 0 || dy != 0) && mouse_fn) {
            mouse_fn(MACHBOX_MOUSE_EV_MOVE_REL, dx, dy, ctx);
        }
    }
}

void machbox_gamepad_enforce_slot0_residency(bool control_enabled,
                                             bool native_mode,
                                             bool hud_open,
                                             MachBoxGamepadState *slots,
                                             bool *out_present) {
    if (!slots || !out_present) return;
    if (!control_enabled || !native_mode) {
        for (int i = 0; i < 4; i++) {
            out_present[i] = false;
        }
        return;
    }
    if (hud_open) {
        for (int i = 0; i < 4; i++) {
            bool keep = (i == 0) || (slots[i].connected != 0);
            memset(&slots[i], 0, sizeof(slots[i]));
            if (keep) {
                slots[i].connected = 1;
            }
            out_present[i] = keep;
        }
        return;
    }
    if (!slots[0].connected) {
        memset(&slots[0], 0, sizeof(slots[0]));
        slots[0].connected = 1;
    }
    for (int i = 0; i < 4; i++) {
        out_present[i] = (slots[i].connected != 0);
    }
}

typedef void (*mc_madeira_set_pad_fn_t)(int32_t, const MachBoxGamepadState *);
typedef void (*mc_madeira_enable_pad_fn_t)(bool, bool);
typedef void (*mc_madeira_rumble_enable_fn_t)(bool);
typedef void (*mc_madeira_rumble_cb_fn_t)(MachBoxMadeiraRumbleCallback, void *);
typedef void (*mc_madeira_bind_slot_fn_t)(int32_t, void *);
typedef void (*mc_madeira_key_fn_t)(int32_t, bool);
typedef int32_t (*mc_madeira_mouse_fn_t)(uint32_t, int32_t, int32_t, uint32_t);

typedef bool (*mc_ns2_start_fn_t)(void);
typedef void (*mc_ns2_stop_fn_t)(void);
typedef void (*mc_ns2_scan_fn_t)(void);
typedef void (*mc_ns2_opts_fn_t)(bool, bool, bool);
typedef bool (*mc_ns2_bool_fn_t)(void);
typedef void (*mc_ns2_summary_fn_t)(char *, size_t);
typedef bool (*mc_ns2_poll_fn_t)(int, MachBoxGamepadState *);

typedef struct {
    mc_madeira_key_fn_t key_fn;
    mc_madeira_mouse_fn_t mouse_fn;
} MCKbmEmitCtx;

static void mc_emit_kbm_key(int32_t vk, bool down, void *ctx) {
    MCKbmEmitCtx *c = (MCKbmEmitCtx *)ctx;
    if (c && c->key_fn) c->key_fn(vk, down);
}

static void mc_emit_kbm_mouse(uint32_t kind, int32_t x, int32_t y, void *ctx) {
    MCKbmEmitCtx *c = (MCKbmEmitCtx *)ctx;
    if (c && c->mouse_fn) (void)c->mouse_fn(kind, x, y, 0);
}

@interface MCGamepadBus () {
    pthread_mutex_t _lock;
    MachBoxGamepadState _virtualState;
    bool _virtualConnected;
    MCGamepadKbmTracker _kbmTracker;
    atomic_bool _hudModalOpen;
}
@property (nonatomic, strong) NSMutableArray<GCController *> *slots;
@property (nonatomic, strong, nullable) dispatch_source_t pollTimer;
/* bb: 125 Hz only while a physical/virtual/BLE pad can produce input; 10 Hz otherwise so an
 * idle Bloodborne session does not wake a GCD worker 125 times a second just to find no pad. */
@property (nonatomic, assign) uint64_t pollIntervalMs;
@property (nonatomic, assign, nullable) void *madeiraHandle;
@property (nonatomic, assign, nullable) mc_madeira_set_pad_fn_t fnSetPad;
@property (nonatomic, assign, nullable) mc_madeira_enable_pad_fn_t fnEnablePad;
@property (nonatomic, assign, nullable) mc_madeira_rumble_enable_fn_t fnRumbleEnable;
@property (nonatomic, assign, nullable) mc_madeira_rumble_cb_fn_t fnRumbleCallback;
@property (nonatomic, assign, nullable) mc_madeira_bind_slot_fn_t fnBindSlot;
@property (nonatomic, assign, nullable) mc_madeira_key_fn_t fnKey;
@property (nonatomic, assign, nullable) mc_madeira_mouse_fn_t fnMouse;
@property (nonatomic, copy, nullable) void (^bbPadHandler)(const MachBoxGamepadState * _Nullable state, BOOL suppressSdlPad);
@property (nonatomic, assign) BOOL bbBridgeActive;
@property (atomic, assign) uint32_t lastButtons;
@property (atomic, assign) BOOL lastPadConnected;

@property (nonatomic, assign, nullable) void *ns2Handle;
@property (nonatomic, assign, nullable) mc_ns2_start_fn_t ns2Start;
@property (nonatomic, assign, nullable) mc_ns2_stop_fn_t ns2Stop;
@property (nonatomic, assign, nullable) mc_ns2_scan_fn_t ns2Scan;
@property (nonatomic, assign, nullable) mc_ns2_opts_fn_t ns2Opts;
@property (nonatomic, assign, nullable) mc_ns2_bool_fn_t ns2IsConn;
@property (nonatomic, assign, nullable) mc_ns2_summary_fn_t ns2Summary;
@property (nonatomic, assign, nullable) mc_ns2_poll_fn_t ns2Poll;
@end

@implementation MCGamepadBus

+ (instancetype)shared {
    static MCGamepadBus *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[MCGamepadBus alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        pthread_mutex_init(&_lock, NULL);
        memset(&_virtualState, 0, sizeof(_virtualState));
        _virtualConnected = false;
        memset(&_kbmTracker, 0, sizeof(_kbmTracker));
        _slots = [NSMutableArray array];

        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserver:self selector:@selector(onControllersChanged:) name:GCControllerDidConnectNotification object:nil];
        [nc addObserver:self selector:@selector(onControllersChanged:) name:GCControllerDidDisconnectNotification object:nil];
        atomic_init(&_hudModalOpen, false);
        [self refreshSlots];
        [GCController startWirelessControllerDiscoveryWithCompletionHandler:nil];
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (_pollTimer) {
        dispatch_source_cancel(_pollTimer);
        _pollTimer = nil;
    }
    pthread_mutex_destroy(&_lock);
}

- (void)setHudModalOpen:(BOOL)open {
    atomic_store(&_hudModalOpen, open ? true : false);
    if (self.madeiraHandle || self.bbBridgeActive) {
        [self publishTick];
    }
}

- (BOOL)mc_isRumbleEnabledFromDefaults {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *hap = ([ud stringForKey:@"MCHapticsMode"] ?: @"auto").lowercaseString;
    return !([hap isEqualToString:@"off"] || [hap isEqualToString:@"0"]);
}

- (void)syncPhysicalBindingsToMadeira {
    [[MCControllerHaptics shared] reloadPreferences];
    [[MCControllerHaptics shared] refreshTopology];
    if (!self.madeiraHandle) return;
    if (self.fnRumbleEnable) {
        BOOL en = [self isControlEnabled] && [self mc_isRumbleEnabledFromDefaults];
        self.fnRumbleEnable(en ? true : false);
    }
    if (self.fnBindSlot && !self.fnRumbleCallback) {
        NSArray<GCController *> *live = [GCController controllers];
        NSMutableArray<GCController *> *pads = [NSMutableArray arrayWithCapacity:4];
        for (GCController *c in live) {
            if (pads.count >= 4) break;
            if (c.extendedGamepad || c.microGamepad) [pads addObject:c];
        }
        for (int i = 0; i < 4; i++) {
            GCController *c = ((NSUInteger)i < pads.count) ? pads[(NSUInteger)i] : nil;
            self.fnBindSlot(i, (__bridge void *)c);
        }
    }
}

static void mc_gamepad_bus_madeira_rumble_cb(int32_t slot, uint16_t left, uint16_t right, void *ctx) {
    (void)slot;
    (void)ctx;
    [[MCControllerHaptics shared] submitNativeLarge:((float)left / 65535.0f)
                                              small:((float)right / 65535.0f)];
}

- (void)reloadRumbleSettings {
    [self syncPhysicalBindingsToMadeira];
}

- (BOOL)isControlEnabled {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([ud objectForKey:MCGamepadControlEnabledKey] == nil) return YES;
    return [ud boolForKey:MCGamepadControlEnabledKey];
}

- (void)setControlEnabled:(BOOL)controlEnabled {
    [NSUserDefaults.standardUserDefaults setBool:controlEnabled forKey:MCGamepadControlEnabledKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    if (self.fnEnablePad) {
        self.fnEnablePad(controlEnabled ? true : false, controlEnabled ? true : false);
    }
    [self syncPhysicalBindingsToMadeira];
    if (!controlEnabled) {
        MCKbmEmitCtx ectx = { self.fnKey, self.fnMouse };
        pthread_mutex_lock(&_lock);
        machbox_gamepad_kbm_tick(&_kbmTracker, NULL, mc_emit_kbm_key, mc_emit_kbm_mouse, &ectx);
        pthread_mutex_unlock(&_lock);
        for (int i = 0; i < 4; i++) {
            if (self.fnSetPad) self.fnSetPad(i, NULL);
        }
    } else if (self.madeiraHandle || self.bbBridgeActive) {
        [self publishTick];
    }
    [NSNotificationCenter.defaultCenter postNotificationName:MCGamepadBusDidChangeNotification object:nil];
}

- (MCGamepadWorkMode)workMode {
    NSString *s = [[NSUserDefaults.standardUserDefaults stringForKey:MCGamepadWorkModeKey] lowercaseString] ?: @"native";
    return [s isEqualToString:@"kbm"] ? MCGamepadWorkModeKBM : MCGamepadWorkModeNative;
}

- (void)setWorkMode:(MCGamepadWorkMode)workMode {
    [NSUserDefaults.standardUserDefaults setObject:(workMode == MCGamepadWorkModeKBM ? @"kbm" : @"native")
                                            forKey:MCGamepadWorkModeKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    MCKbmEmitCtx ectx = { self.fnKey, self.fnMouse };
    pthread_mutex_lock(&_lock);
    machbox_gamepad_kbm_tick(&_kbmTracker, NULL, mc_emit_kbm_key, mc_emit_kbm_mouse, &ectx);
    pthread_mutex_unlock(&_lock);
    if (workMode == MCGamepadWorkModeNative && self.madeiraHandle) {
        [self publishTick];
    }
    [NSNotificationCenter.defaultCenter postNotificationName:MCGamepadBusDidChangeNotification object:nil];
}

- (void)onControllersChanged:(NSNotification *)n {
    (void)n;
    [self refreshSlots];
    [self syncPhysicalBindingsToMadeira];
    if (self.madeiraHandle || self.bbBridgeActive) {
        [self publishTick];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:MCGamepadBusDidChangeNotification object:nil];
    });
}

- (void)refreshSlots {
    NSArray<GCController *> *live = [GCController controllers];
    NSMutableArray<GCController *> *ordered = [NSMutableArray array];
    for (GCController *prev in self.slots) {
        if ([live containsObject:prev] && ordered.count < 4) {
            [ordered addObject:prev];
        }
    }
    for (GCController *c in live) {
        if (ordered.count >= 4) break;
        if (!c.extendedGamepad && !c.microGamepad) continue;
        if (![ordered containsObject:c]) {
            [ordered addObject:c];
        }
    }
    for (NSUInteger i = 0; i < ordered.count; i++) {
        GCController *c = ordered[i];
        c.playerIndex = (GCControllerPlayerIndex)i;
        if (c.microGamepad && !c.extendedGamepad) {
            c.microGamepad.allowsRotation = YES;
            c.microGamepad.reportsAbsoluteDpadValues = YES;
        }
    }
    self.slots = ordered;
}

+ (BOOL)isNintendoVendorOrCategory:(GCController *)gc {
    NSString *cat = gc.productCategory.lowercaseString ?: @"";
    NSString *ven = gc.vendorName.lowercaseString ?: @"";
    return [cat containsString:@"switch"] || [cat containsString:@"joy-con"] ||
           [ven containsString:@"nintendo"] || [ven containsString:@"joy-con"];
}

- (void)sampleGCController:(GCController *)gc into:(MachBoxGamepadState *)outState {
    memset(outState, 0, sizeof(*outState));
    if (!gc) return;

    BOOL isNintendo = [self.class isNintendoVendorOrCategory:gc];
    BOOL swapABXY = isNintendo ? [self ns2SwapABXY] : NO;

    GCExtendedGamepad *gp = gc.extendedGamepad;
    if (gp) {
        MCGamepadRawSnapshot raw;
        memset(&raw, 0, sizeof(raw));
        raw.dpad_up = gp.dpad.up.isPressed;
        raw.dpad_down = gp.dpad.down.isPressed;
        raw.dpad_left = gp.dpad.left.isPressed;
        raw.dpad_right = gp.dpad.right.isPressed;
        raw.btn_start = gp.buttonMenu.isPressed;
        raw.btn_back = gp.buttonOptions ? gp.buttonOptions.isPressed : NO;
        raw.btn_ls = gp.leftThumbstickButton ? gp.leftThumbstickButton.isPressed : NO;
        raw.btn_rs = gp.rightThumbstickButton ? gp.rightThumbstickButton.isPressed : NO;
        raw.btn_lb = gp.leftShoulder.isPressed;
        raw.btn_rb = gp.rightShoulder.isPressed;
        if (@available(iOS 14.0, *)) {
            raw.btn_home = gp.buttonHome ? gp.buttonHome.isPressed : NO;
        }
        raw.btn_a = gp.buttonA.isPressed;
        raw.btn_b = gp.buttonB.isPressed;
        raw.btn_x = gp.buttonX.isPressed;
        raw.btn_y = gp.buttonY.isPressed;
        raw.lt = gp.leftTrigger.value;
        raw.rt = gp.rightTrigger.value;
        raw.lx = gp.leftThumbstick.xAxis.value;
        raw.ly = gp.leftThumbstick.yAxis.value;
        raw.rx = gp.rightThumbstick.xAxis.value;
        raw.ry = gp.rightThumbstick.yAxis.value;
        /* A single left Joy-Con (or a Switch-mode pad that Apple exposes with the same
           profile) has no right stick. Its placeholder axis can rest at -1.0, which
           would be a full right-stick deflection and make the 3D camera turn forever. */
        BOOL leftOnlyJoyCon = isNintendo &&
            ([[(gc.vendorName ?: @"") lowercaseString] containsString:@"joy-con (l)"] ||
              [[(gc.productCategory ?: @"") lowercaseString] containsString:@"joy-con (l)"]);
        if (leftOnlyJoyCon) {
            raw.rx = 0.0f;
            raw.ry = 0.0f;
        }
        raw.swap_abxy = swapABXY ? true : false;
        machbox_gamepad_build_state(&raw, outState);
        return;
    }

    // Single sideways Joy-Con or Siri/Micro gamepad profile
    GCMicroGamepad *mg = gc.microGamepad;
    if (mg) {
        BOOL btnA = mg.buttonA.isPressed;
        BOOL btnX = mg.buttonX.isPressed;
        BOOL btnB = NO, btnY = NO, lb = NO, rb = NO, menu = NO;
        if (@available(iOS 14.0, *)) {
            NSDictionary<NSString *, GCControllerButtonInput *> *btns = gc.physicalInputProfile.buttons;
            btnB = btns[GCInputButtonB].isPressed || btns[@"Button B"].isPressed;
            btnY = btns[GCInputButtonY].isPressed || btns[@"Button Y"].isPressed;
            lb = btns[GCInputLeftShoulder].isPressed || btns[@"Left Shoulder"].isPressed;
            rb = btns[GCInputRightShoulder].isPressed || btns[@"Right Shoulder"].isPressed;
            menu = btns[GCInputButtonMenu].isPressed || btns[@"Button Menu"].isPressed || mg.buttonMenu.isPressed;
        }
        machbox_gamepad_build_micro_state(mg.dpad.xAxis.value, mg.dpad.yAxis.value,
                                          btnA, btnB, btnX, btnY,
                                          lb, rb, menu,
                                          swapABXY ? true : false,
                                          outState);
    }
}

- (BOOL)ensureX86NS2Loaded {
    if (MCShimIsLoaded()) return NO;
    if (self.ns2Handle) return YES;
    NSString *path = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/libMachBoxNS2.dylib"];
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) return NO;
    void *h = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    if (!h) return NO;
    self.ns2Handle = h;
    self.ns2Start = (mc_ns2_start_fn_t)dlsym(h, "MachBoxNS2X86Start");
    self.ns2Stop = (mc_ns2_stop_fn_t)dlsym(h, "MachBoxNS2X86Stop");
    self.ns2Scan = (mc_ns2_scan_fn_t)dlsym(h, "MachBoxNS2X86Scan");
    self.ns2Opts = (mc_ns2_opts_fn_t)dlsym(h, "MachBoxNS2X86ApplyOptions");
    self.ns2IsConn = (mc_ns2_bool_fn_t)dlsym(h, "MachBoxNS2X86IsConnected");
    self.ns2Summary = (mc_ns2_summary_fn_t)dlsym(h, "MachBoxNS2X86StatusSummary");
    self.ns2Poll = (mc_ns2_poll_fn_t)dlsym(h, "MachBoxNS2X86PollPlayerState");
    return YES;
}

- (void)syncX86NS2OptionsAndBoot {
    if (MCShimIsLoaded()) {
        ShimNS2BootIfEnabled();
        return;
    }
    if ([self ns2Enabled]) {
        if ([self ensureX86NS2Loaded]) {
            if (self.ns2Opts) {
                self.ns2Opts([NSUserDefaults.standardUserDefaults boolForKey:kNS2SplitDefaultsKey],
                             [self ns2SwapABXY],
                             [self ns2OpticalMouseEnabled]);
            }
            if (self.ns2Start) self.ns2Start();
        }
    }
}

- (void)startForMadeiraHandle:(void *)madeiraHandle {
    [self refreshSlots];
    self.madeiraHandle = madeiraHandle;
    if (madeiraHandle) {
        self.fnSetPad = (mc_madeira_set_pad_fn_t)dlsym(madeiraHandle, "machbox_madeira_set_gamepad_state");
        self.fnEnablePad = (mc_madeira_enable_pad_fn_t)dlsym(madeiraHandle, "machbox_madeira_set_gamepad_enabled");
        self.fnRumbleEnable = (mc_madeira_rumble_enable_fn_t)dlsym(madeiraHandle, "machbox_madeira_set_rumble_enabled");
        self.fnRumbleCallback = (mc_madeira_rumble_cb_fn_t)dlsym(madeiraHandle, "machbox_madeira_set_rumble_callback");
        self.fnBindSlot = (mc_madeira_bind_slot_fn_t)dlsym(madeiraHandle, "machbox_madeira_bind_gamepad_slot");
        self.fnKey = (mc_madeira_key_fn_t)dlsym(madeiraHandle, "machbox_madeira_key_event");
        self.fnMouse = (mc_madeira_mouse_fn_t)dlsym(madeiraHandle, "machbox_madeira_inject_mouse_event");
        if (self.fnRumbleCallback) {
            self.fnRumbleCallback(mc_gamepad_bus_madeira_rumble_cb, NULL);
        }
        if (self.fnEnablePad) {
            self.fnEnablePad([self isControlEnabled] ? true : false, [self isControlEnabled] ? true : false);
        }
        [self syncPhysicalBindingsToMadeira];
    }
    [self syncX86NS2OptionsAndBoot];

    if (self.pollTimer) {
        dispatch_source_cancel(self.pollTimer);
        self.pollTimer = nil;
    }
    if (!madeiraHandle || !self.fnSetPad) return;

    // Seed slot 0 synchronously before Wine starts when Control Mode is ON so DInput/XInput sees P1 immediately.
    [self publishTick];

    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 8ULL * NSEC_PER_MSEC, 1ULL * NSEC_PER_MSEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        [weakSelf publishTick];
    });
    self.pollTimer = timer;
    dispatch_resume(timer);
}

- (void)publishButtons:(uint32_t)buttons connected:(BOOL)connected {
    if (self.lastButtons == buttons && self.lastPadConnected == connected) return;
    self.lastButtons = buttons;
    self.lastPadConnected = connected;
    [NSNotificationCenter.defaultCenter postNotificationName:MCGamepadBusButtonsDidChangeNotification
                                                      object:self
                                                    userInfo:@{MCGamepadBusButtonsKey: @(buttons),
                                                               MCGamepadBusConnectedKey: @(connected)}];
}

- (void)startForBloodborneWithStateHandler:(void (^)(const MachBoxGamepadState * _Nullable state, BOOL suppressSdlPad))handler {
    [self refreshSlots];
    self.madeiraHandle = NULL;
    self.fnSetPad = NULL;
    self.fnEnablePad = NULL;
    self.fnRumbleEnable = NULL;
    self.fnRumbleCallback = NULL;
    self.fnBindSlot = NULL;
    self.fnKey = NULL;
    self.fnMouse = NULL;
    self.bbPadHandler = handler;
    self.bbBridgeActive = (handler != nil);
    [self syncX86NS2OptionsAndBoot];

    if (self.pollTimer) {
        dispatch_source_cancel(self.pollTimer);
        self.pollTimer = nil;
    }
    if (!self.bbBridgeActive) return;

    [self publishTick];

    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    self.pollIntervalMs = 8;
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 8ULL * NSEC_PER_MSEC, 1ULL * NSEC_PER_MSEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        [weakSelf publishTick];
    });
    self.pollTimer = timer;
    dispatch_resume(timer);
}

- (void)stopSession {
    [self publishButtons:0 connected:NO];
    if (self.pollTimer) {
        dispatch_source_cancel(self.pollTimer);
        self.pollTimer = nil;
    }
    if (self.bbBridgeActive && self.bbPadHandler) {
        self.bbPadHandler(NULL, NO);
    }
    self.bbPadHandler = nil;
    self.bbBridgeActive = NO;
    [self publishButtons:0 connected:NO];
    MCKbmEmitCtx ectx = { self.fnKey, self.fnMouse };
    pthread_mutex_lock(&_lock);
    machbox_gamepad_kbm_tick(&_kbmTracker, NULL, mc_emit_kbm_key, mc_emit_kbm_mouse, &ectx);
    _virtualConnected = false;
    memset(&_virtualState, 0, sizeof(_virtualState));
    pthread_mutex_unlock(&_lock);
    if (self.fnRumbleCallback) {
        self.fnRumbleCallback(NULL, NULL);
    }
    if (self.fnRumbleEnable) {
        self.fnRumbleEnable(false);
    }
    [[MCControllerHaptics shared] submitNativeLarge:0.0f small:0.0f];
    if (self.fnBindSlot) {
        for (int i = 0; i < 4; i++) {
            self.fnBindSlot(i, NULL);
        }
    }
    if (self.fnSetPad) {
        for (int i = 0; i < 4; i++) {
            self.fnSetPad(i, NULL);
        }
    }
    self.madeiraHandle = NULL;
    self.fnSetPad = NULL;
    self.fnEnablePad = NULL;
    self.fnRumbleEnable = NULL;
    self.fnRumbleCallback = NULL;
    self.fnBindSlot = NULL;
    self.fnKey = NULL;
    self.fnMouse = NULL;
}

- (void)setVirtualPadState:(MachBoxGamepadState)state connected:(BOOL)connected {
    pthread_mutex_lock(&_lock);
    _virtualConnected = connected ? true : false;
    if (connected) {
        _virtualState = state;
        _virtualState.connected = 1;
    } else {
        memset(&_virtualState, 0, sizeof(_virtualState));
    }
    pthread_mutex_unlock(&_lock);
    if (self.madeiraHandle || self.bbBridgeActive) {
        [self publishTick];
    }
}

- (void)applyPollIntervalMs:(uint64_t)ms {
    if (ms == 0) ms = 8;
    if (self.pollIntervalMs == ms) return;
    self.pollIntervalMs = ms;
    if (self.pollTimer) {
        dispatch_source_set_timer(self.pollTimer, DISPATCH_TIME_NOW,
                                  ms * NSEC_PER_MSEC, 1ULL * NSEC_PER_MSEC);
    }
}

- (void)publishTick {
    if (self.bbBridgeActive && self.bbPadHandler) {
        bool ctrlOn = [self isControlEnabled] ? true : false;
        if (!ctrlOn || atomic_load(&_hudModalOpen)) {
            [self applyPollIntervalMs:100];
            [self publishButtons:0 connected:NO];
            self.bbPadHandler(NULL, ctrlOn ? YES : NO);
            return;
        }
        NSArray<GCController *> *curSlots = [GCController controllers];
        NSMutableArray<GCController *> *pads = [NSMutableArray arrayWithCapacity:4];
        for (GCController *c in curSlots) {
            if (pads.count >= 4) break;
            if (c.extendedGamepad || c.microGamepad) [pads addObject:c];
        }
        MachBoxGamepadState p0;
        memset(&p0, 0, sizeof(p0));
        BOOL anyPhys = NO;
        const BOOL ns2On = (self.ns2Poll && [self ns2Enabled]);
        if (pads.count > 0) {
            [self sampleGCController:pads[0] into:&p0];
            if (p0.connected) anyPhys = YES;
            static CFAbsoluteTime lastRawLog = 0;
            CFAbsoluteTime rawNow = CFAbsoluteTimeGetCurrent();
            const char *rawDebug = getenv("MC_GAMEPAD_DEBUG");
            if (rawDebug && rawDebug[0] == '1' && rawNow - lastRawLog >= 1.0) {
                lastRawLog = rawNow;
                GCController *dbc = pads[0];
                GCExtendedGamepad *dbg = dbc.extendedGamepad;
                fprintf(stderr, "[MC_GAMEPAD_RAW] vendor='%s' category='%s' ext=%d lx=%.3f ly=%.3f rx=%.3f ry=%.3f state_l=(%d,%d) state_r=(%d,%d)\n",
                        (dbc.vendorName ?: @"").UTF8String,
                        (dbc.productCategory ?: @"").UTF8String,
                        dbg ? 1 : 0,
                        dbg ? dbg.leftThumbstick.xAxis.value : 0.0f,
                        dbg ? dbg.leftThumbstick.yAxis.value : 0.0f,
                        dbg ? dbg.rightThumbstick.xAxis.value : 0.0f,
                        dbg ? dbg.rightThumbstick.yAxis.value : 0.0f,
                        (int)p0.lx, (int)p0.ly, (int)p0.rx, (int)p0.ry);
                fflush(stderr);
            }
        }
        if (ns2On) {
            MachBoxGamepadState ns2St;
            if (self.ns2Poll(0, &ns2St) && ns2St.connected) {
                MachBoxGamepadState merged;
                machbox_gamepad_merge_states(&p0, &ns2St, &merged);
                p0 = merged;
                anyPhys = YES;
            }
        }
        pthread_mutex_lock(&_lock);
        bool vConn = _virtualConnected;
        MachBoxGamepadState vSt = _virtualState;
        pthread_mutex_unlock(&_lock);
        if (vConn) {
            MachBoxGamepadState merged;
            machbox_gamepad_merge_states(&p0, &vSt, &merged);
            p0 = merged;
        }
        [self applyPollIntervalMs:(anyPhys || vConn || ns2On) ? 8 : 100];
        if (anyPhys || vConn) {
            [self publishButtons:p0.buttons connected:YES];
            self.bbPadHandler(&p0, anyPhys);
        } else {
            [self publishButtons:0 connected:NO];
            self.bbPadHandler(NULL, NO);
        }
        return;
    }
    if (!self.madeiraHandle || !self.fnSetPad) return;

    MCKbmEmitCtx ectx = { self.fnKey, self.fnMouse };

    bool ctrlOn = [self isControlEnabled] ? true : false;
    if (!ctrlOn) {
        pthread_mutex_lock(&_lock);
        machbox_gamepad_kbm_tick(&_kbmTracker, NULL, mc_emit_kbm_key, mc_emit_kbm_mouse, &ectx);
        pthread_mutex_unlock(&_lock);
        for (int i = 0; i < 4; i++) self.fnSetPad(i, NULL);
        return;
    }

    bool hudOpen = atomic_load(&_hudModalOpen);
    NSArray<GCController *> *curSlots = [GCController controllers];
    NSMutableArray<GCController *> *pads = [NSMutableArray arrayWithCapacity:4];
    for (GCController *c in curSlots) {
        if (pads.count >= 4) break;
        if (c.extendedGamepad || c.microGamepad) [pads addObject:c];
    }

    MachBoxGamepadState finalSlots[4];
    memset(finalSlots, 0, sizeof(finalSlots));
    for (NSUInteger i = 0; i < pads.count && i < 4; i++) {
        [self sampleGCController:pads[i] into:&finalSlots[i]];
    }

    if (!MCShimIsLoaded() && self.ns2Poll && [self ns2Enabled]) {
        for (int p = 0; p < 2; p++) {
            MachBoxGamepadState ns2St;
            if (self.ns2Poll(p, &ns2St)) {
                MachBoxGamepadState merged;
                machbox_gamepad_merge_states(&finalSlots[p], &ns2St, &merged);
                finalSlots[p] = merged;
            }
        }
    }

    pthread_mutex_lock(&_lock);
    bool vConn = _virtualConnected;
    MachBoxGamepadState vSt = _virtualState;
    pthread_mutex_unlock(&_lock);
    if (vConn) {
        MachBoxGamepadState merged;
        machbox_gamepad_merge_states(&finalSlots[0], &vSt, &merged);
        finalSlots[0] = merged;
    }

    bool nativeMode = ([self workMode] != MCGamepadWorkModeKBM);
    if (!nativeMode && !hudOpen) {
        MachBoxGamepadState *p0 = finalSlots[0].connected ? &finalSlots[0] : NULL;
        pthread_mutex_lock(&_lock);
        machbox_gamepad_kbm_tick(&_kbmTracker, p0, mc_emit_kbm_key, mc_emit_kbm_mouse, &ectx);
        pthread_mutex_unlock(&_lock);
        for (int i = 0; i < 4; i++) {
            self.fnSetPad(i, NULL);
        }
        return;
    }

    // Release any previous KBM holds whenever HUD is open or returning to Native mode.
    pthread_mutex_lock(&_lock);
    machbox_gamepad_kbm_tick(&_kbmTracker, NULL, mc_emit_kbm_key, mc_emit_kbm_mouse, &ectx);
    pthread_mutex_unlock(&_lock);

    bool present[4] = {false, false, false, false};
    machbox_gamepad_enforce_slot0_residency(ctrlOn, true, hudOpen, finalSlots, present);
    for (int i = 0; i < 4; i++) {
        self.fnSetPad(i, present[i] ? &finalSlots[i] : NULL);
    }
}

- (NSUInteger)connectedPhysicalControllerCount {
    NSUInteger count = 0;
    for (GCController *c in GCController.controllers) {
        if (c.extendedGamepad || c.microGamepad) count++;
    }
    return count;
}

- (NSString *)connectedControllersSummary {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSArray<GCController *> *live = [GCController controllers];
    NSInteger idx = 1;
    for (GCController *c in live) {
        if (!c.extendedGamepad && !c.microGamepad) continue;
        NSString *name = c.vendorName.length ? c.vendorName : (c.productCategory ?: @"Controller");
        if (!c.extendedGamepad && c.microGamepad) {
            name = [NSString stringWithFormat:@"%@ (单只/Micro)", name];
        }
        [parts addObject:[NSString stringWithFormat:@"P%ld:%@", (long)idx++, name]];
        if (idx > 4) break;
    }
    if ([self ns2Connected]) {
        [parts addObject:[NSString stringWithFormat:@"NS2:%@", [self ns2StatusSummary]]];
    }
    if (!parts.count) {
        return MCLoc(@"未检测到物理手柄（可用虚拟手柄，P1 槽位已就绪）",
                     @"No physical pad detected (P1 slot ready for plug & play or Virtual Pad)");
    }
    return [parts componentsJoinedByString:@" · "];
}

#pragma mark - NS2 Unified Accessors

- (BOOL)ns2Enabled {
    if (MCShimIsLoaded()) return ShimNS2IsEnabled();
    return [NSUserDefaults.standardUserDefaults boolForKey:kNS2EnabledDefaultsKey];
}

- (void)setNs2Enabled:(BOOL)enabled {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:kNS2EnabledDefaultsKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    if (MCShimIsLoaded()) {
        ShimNS2SetEnabled(enabled);
    } else if (enabled) {
        [self syncX86NS2OptionsAndBoot];
    } else if (self.ns2Stop) {
        self.ns2Stop();
    }
}

- (BOOL)ns2Connected {
    if (MCShimIsLoaded()) return ShimNS2IsConnected();
    return self.ns2IsConn ? self.ns2IsConn() : NO;
}

- (void)ns2ScanNow {
    [self setNs2Enabled:YES];
    if (MCShimIsLoaded()) {
        ShimNS2ScanNow();
    } else if ([self ensureX86NS2Loaded] && self.ns2Scan) {
        self.ns2Scan();
    }
}

- (NSString *)ns2StatusSummary {
    if (MCShimIsLoaded()) return ShimNS2StatusSummary();
    if (![self ns2Enabled]) return MCLoc(@"已关闭", @"Off");
    if (self.ns2Summary) {
        char buf[128] = "";
        self.ns2Summary(buf, sizeof(buf));
        if (buf[0]) return @(buf);
    }
    return MCLoc(@"待机", @"Standby");
}

- (BOOL)ns2SplitPlayers {
    if (MCShimIsLoaded()) return ShimNS2IsSplitPlayersEnabled();
    return [NSUserDefaults.standardUserDefaults boolForKey:kNS2SplitDefaultsKey];
}

- (void)setNs2SplitPlayers:(BOOL)splitPlayers {
    [NSUserDefaults.standardUserDefaults setBool:splitPlayers forKey:kNS2SplitDefaultsKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    if (MCShimIsLoaded()) {
        ShimNS2SetSplitPlayersEnabled(splitPlayers);
    } else if (self.ns2Opts) {
        self.ns2Opts(splitPlayers,
                     [self ns2SwapABXY],
                     [self ns2OpticalMouseEnabled]);
    }
}

- (BOOL)ns2OpticalMouseEnabled {
    if (MCShimIsLoaded()) return ShimNS2IsOpticalMouseEnabled();
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([ud objectForKey:kNS2MouseDefaultsKey] == nil) return YES;
    return [ud boolForKey:kNS2MouseDefaultsKey];
}

- (void)setNs2OpticalMouseEnabled:(BOOL)enabled {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:kNS2MouseDefaultsKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    if (MCShimIsLoaded()) {
        ShimNS2SetOpticalMouseEnabled(enabled);
    } else if (self.ns2Opts) {
        self.ns2Opts([NSUserDefaults.standardUserDefaults boolForKey:kNS2SplitDefaultsKey],
                     [self ns2SwapABXY],
                     enabled);
    }
}

- (BOOL)ns2SwapABXY {
    if (MCShimIsLoaded()) return ShimNS2IsSwapABXYEnabled();
    return [NSUserDefaults.standardUserDefaults boolForKey:kNS2SwapDefaultsKey];
}

- (void)setNs2SwapABXY:(BOOL)swapABXY {
    [NSUserDefaults.standardUserDefaults setBool:swapABXY forKey:kNS2SwapDefaultsKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    if (MCShimIsLoaded()) {
        ShimNS2SetSwapABXYEnabled(swapABXY);
    } else if (self.ns2Opts) {
        self.ns2Opts([NSUserDefaults.standardUserDefaults boolForKey:kNS2SplitDefaultsKey],
                     swapABXY,
                     [self ns2OpticalMouseEnabled]);
    }
}

@end
