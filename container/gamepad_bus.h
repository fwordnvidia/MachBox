// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <Foundation/Foundation.h>
#import <GameController/GameController.h>
#import "include/madeira_bridge.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *const MCGamepadControlEnabledKey;
FOUNDATION_EXPORT NSString *const MCGamepadWorkModeKey;
FOUNDATION_EXPORT NSString *const MCGamepadBusDidChangeNotification;
/// Low-latency raw XInput-style buttons for in-game overlays (L3=0x40, R3=0x80, Start=0x10, Back/Select=0x20).
FOUNDATION_EXPORT NSString *const MCGamepadBusButtonsDidChangeNotification;
FOUNDATION_EXPORT NSString *const MCGamepadBusButtonsKey;
FOUNDATION_EXPORT NSString *const MCGamepadBusConnectedKey;

typedef NS_ENUM(NSInteger, MCGamepadWorkMode) {
    MCGamepadWorkModeNative = 0, // XInput + DirectInput simultaneous exposure
    MCGamepadWorkModeKBM = 1,    // Translate Player 1 gamepad to keyboard & mouse
};

typedef struct {
    bool dpad_up, dpad_down, dpad_left, dpad_right;
    bool btn_start, btn_back, btn_ls, btn_rs, btn_lb, btn_rb, btn_home;
    bool btn_a, btn_b, btn_x, btn_y;
    float lt, rt;
    float lx, ly, rx, ry;
    bool swap_abxy;
} MCGamepadRawSnapshot;

typedef struct {
    bool keys_down[256];
    bool mouse_left_down;
    bool mouse_right_down;
} MCGamepadKbmTracker;

/// Pure-C mapping helpers (shared with macOS host unit tests).
void machbox_gamepad_build_state(const MCGamepadRawSnapshot *raw, MachBoxGamepadState *out_state);
void machbox_gamepad_build_micro_state(float dpad_x, float dpad_y,
                                       bool btn_a, bool btn_b, bool btn_x, bool btn_y,
                                       bool lb, bool rb, bool menu,
                                       bool swap_abxy,
                                       MachBoxGamepadState *out_state);
void machbox_gamepad_merge_states(const MachBoxGamepadState *a,
                                  const MachBoxGamepadState *b,
                                  MachBoxGamepadState *out_merged);

/// Enforces Player 1 (Slot 0) residency rules for Wine XInput/DirectInput so JInput/DirectInput
/// never loses the controller during startup or idle ticks when Control Mode + Native mode is active.
void machbox_gamepad_enforce_slot0_residency(bool control_enabled,
                                             bool native_mode,
                                             bool hud_open,
                                             MachBoxGamepadState *slots,
                                             bool *out_present);

typedef void (*MachBoxKbmKeyEmitFn)(int32_t vk, bool down, void *ctx);
typedef void (*MachBoxKbmMouseEmitFn)(uint32_t kind, int32_t x_val, int32_t y_val, void *ctx);

/// Translates `pad` into KBM events and maintains press/release edge tracking.
/// Pass `pad == NULL` (or disconnected) to release all currently held keys and mouse buttons.
void machbox_gamepad_kbm_tick(MCGamepadKbmTracker *tracker,
                              const MachBoxGamepadState * _Nullable pad,
                              MachBoxKbmKeyEmitFn key_fn,
                              MachBoxKbmMouseEmitFn mouse_fn,
                              void * _Nullable ctx);

@interface MCGamepadBus : NSObject

+ (instancetype)shared;

@property (nonatomic, getter=isControlEnabled) BOOL controlEnabled;
/// Latest raw button mask and physical-pad presence (read-only snapshot for HUD hotkeys).
@property (atomic, readonly) uint32_t lastButtons;
@property (atomic, readonly) BOOL lastPadConnected;
@property (nonatomic) MCGamepadWorkMode workMode;

/// Starts scanning `GCController.controllers` and publishing to Madeira x86 (if `madeiraHandle != NULL`).
- (void)startForMadeiraHandle:(void * _Nullable)madeiraHandle;
/// Starts scanning `GCController.controllers` + Switch 2 `NS2BLE` (Slot 0) and forwarding merged state to Bloodborne (`BOOT_MODE_BB`).
- (void)startForBloodborneWithStateHandler:(nullable void (^)(const MachBoxGamepadState * _Nullable state, BOOL suppressSdlPad))handler;
- (void)stopSession;
- (void)setHudModalOpen:(BOOL)open;
- (void)reloadRumbleSettings;

/// Updates the Player 1 on-screen Virtual Gamepad snapshot (merged cleanly with physical/NS2 controllers).
- (void)setVirtualPadState:(MachBoxGamepadState)state connected:(BOOL)connected;

/// Returns localized connected controller status summary (e.g. `DualSense (P1)` / `Joy-Con (单只) (P1)`).
- (NSString *)connectedControllersSummary;
- (NSUInteger)connectedPhysicalControllerCount;

/// Engine-agnostic NS2 BLE accessors (routes to `ShimNS2*` in ARM or dynamically loaded `libMachBoxNS2.dylib` in x86).
- (BOOL)ns2Enabled;
- (void)setNs2Enabled:(BOOL)enabled;
- (BOOL)ns2Connected;
- (void)ns2ScanNow;
- (NSString *)ns2StatusSummary;
- (BOOL)ns2SplitPlayers;
- (void)setNs2SplitPlayers:(BOOL)splitPlayers;
- (BOOL)ns2OpticalMouseEnabled;
- (void)setNs2OpticalMouseEnabled:(BOOL)enabled;
- (BOOL)ns2SwapABXY;
- (void)setNs2SwapABXY:(BOOL)swapABXY;

@end

NS_ASSUME_NONNULL_END
