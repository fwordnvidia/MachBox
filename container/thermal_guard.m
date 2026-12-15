// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "thermal_guard.h"
#import "shim_loader.h"
#import "touch_mouse_controller.h"
#import <time.h>

NSString *const MCThermalGuardDidUpdateNotification = @"MCThermalGuardDidUpdateNotification";

static uint64_t mc_monotonic_ms(void) {
    struct timespec ts = {0};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static MachBoxThermalLevel mc_from_os_thermal(NSProcessInfoThermalState st) {
    switch (st) {
        case NSProcessInfoThermalStateFair:     return MB_THERMAL_FAIR;
        case NSProcessInfoThermalStateSerious:  return MB_THERMAL_SERIOUS;
        case NSProcessInfoThermalStateCritical: return MB_THERMAL_CRITICAL;
        case NSProcessInfoThermalStateNominal:
        default:                                return MB_THERMAL_NOMINAL;
    }
}

@interface MCThermalGuard () {
    MachBoxThermalGuardState _state;
}
@property (nonatomic, copy, nullable) NSString *activeGameId;
@property (nonatomic, strong, nullable) NSTimer *tickTimer;
@property (nonatomic) BOOL started;
@end

@implementation MCThermalGuard

+ (instancetype)shared {
    static MCThermalGuard *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[MCThermalGuard alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        BOOL enabled = ([ud objectForKey:@"MCThermalGuardEnabled"] != nil)
            ? [ud boolForKey:@"MCThermalGuardEnabled"]
            : YES;
        uint32_t fps = [self readSavedFpsCapForGameId:nil];
        machbox_thermal_guard_init(&_state, MB_ENGINE_LAUNCHER, fps, 1.0f, enabled);
    }
    return self;
}

- (uint32_t)readSavedFpsCapForGameId:(nullable NSString *)gameId {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *s = nil;
    if (gameId.length) {
        NSDictionary *map = [ud dictionaryForKey:@"MCPerGameFrameCaps"];
        id v = map[gameId];
        if ([v isKindOfClass:NSString.class]) s = v;
    }
    if (!s.length) s = [ud stringForKey:@"MCFrameCap"] ?: @"60";
    NSInteger v = [s integerValue];
    if (v == 30 || v == 60 || v == 80 || v == 120) return (uint32_t)v;
    return 60;
}

- (void)startForEngine:(MachBoxEngineKind)engineKind gameId:(nullable NSString *)gameId {
    self.activeGameId = gameId;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    BOOL enabled = ([ud objectForKey:@"MCThermalGuardEnabled"] != nil)
        ? [ud boolForKey:@"MCThermalGuardEnabled"]
        : YES;
    uint32_t fps = [self readSavedFpsCapForGameId:gameId];
    machbox_thermal_guard_init(&_state, engineKind, fps, 1.0f, enabled);

    if (!self.started) {
        self.started = YES;
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(onThermalChanged:)
                                                   name:NSProcessInfoThermalStateDidChangeNotification
                                                 object:nil];
    }
    [self.tickTimer invalidate];
    dispatch_async(dispatch_get_main_queue(), ^{
        __weak typeof(self) weakSelf = self;
        self.tickTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(__unused NSTimer *t) {
            [weakSelf pollCurrentThermal];
        }];
    });
    [self pollCurrentThermal];
}

- (void)stop {
    [self.tickTimer invalidate];
    self.tickTimer = nil;
    if (self.started) {
        [NSNotificationCenter.defaultCenter removeObserver:self
                                                      name:NSProcessInfoThermalStateDidChangeNotification
                                                    object:nil];
        self.started = NO;
    }
}

- (void)onThermalChanged:(NSNotification *)n {
    (void)n;
    [self pollCurrentThermal];
}

- (void)pollCurrentThermal {
    MachBoxThermalLevel lvl = mc_from_os_thermal(NSProcessInfo.processInfo.thermalState);
    [self evaluateThermalLevel:lvl atMs:mc_monotonic_ms()];
}

- (void)evaluateThermalLevel:(MachBoxThermalLevel)level atMs:(uint64_t)nowMs {
    machbox_thermal_guard_step(&_state, level, nowMs);
    [self syncControlBlockNow];
}

- (MachBoxThermalLevel)currentThermalLevel { return _state.last_level; }
- (uint32_t)effectiveFpsCap { return _state.effective_fps; }
- (float)effectiveRenderScale { return _state.effective_scale; }
- (BOOL)isThrottled { return _state.throttled ? YES : NO; }
- (BOOL)suppressHeavySharpening { return _state.suppress_heavy_sharpening ? YES : NO; }
- (BOOL)guardEnabled { return _state.guard_enabled ? YES : NO; }
- (uint32_t)userTargetFps { return _state.user_target_fps; }

- (void)setGuardEnabled:(BOOL)guardEnabled {
    [NSUserDefaults.standardUserDefaults setBool:guardEnabled forKey:@"MCThermalGuardEnabled"];
    [NSUserDefaults.standardUserDefaults synchronize];
    machbox_thermal_guard_set_user_target(&_state, _state.user_target_fps, _state.user_render_scale, guardEnabled ? true : false);
    [self pollCurrentThermal];
}

- (void)setUserTargetFps:(uint32_t)fps {
    [self setUserTargetFps:fps persistForGameId:self.activeGameId];
}

- (void)setUserTargetFps:(uint32_t)fps persistForGameId:(nullable NSString *)gameId {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *val = [NSString stringWithFormat:@"%u", fps];
    [ud setObject:val forKey:@"MCFrameCap"];
    if (gameId.length) {
        NSMutableDictionary *map = [[ud dictionaryForKey:@"MCPerGameFrameCaps"] mutableCopy] ?: [NSMutableDictionary dictionary];
        map[gameId] = val;
        [ud setObject:map forKey:@"MCPerGameFrameCaps"];
    }
    [ud synchronize];
    machbox_thermal_guard_set_user_target(&_state, fps, _state.user_render_scale, _state.guard_enabled);
    [self pollCurrentThermal];
}

- (MachBoxRuntimeControlBlock)currentControlBlock {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *hdr = ([ud stringForKey:@"MCAutoHDRMode"] ?: @"pumbo").lowercaseString;
    NSString *sharp = ([ud stringForKey:@"MCSharpnessMode"] ?: @"medium").lowercaseString;
    NSString *hap = ([ud stringForKey:@"MCHapticsMode"] ?: @"auto").lowercaseString;

    MachBoxRuntimeControlBlock ctrl;
    memset(&ctrl, 0, sizeof(ctrl));
    ctrl.abi_version = MACHBOX_RUNTIME_CTRL_ABI_VERSION;
    ctrl.struct_size = (uint32_t)sizeof(ctrl);
    ctrl.engine_kind = _state.engine_kind;
    ctrl.effective_fps_cap = _state.effective_fps;
    ctrl.render_scale_permille = (uint32_t)(_state.effective_scale * 1000.0f + 0.5f);
    ctrl.suppress_heavy_sharpening = _state.suppress_heavy_sharpening;
    ctrl.thermal_level = _state.last_level;
    ctrl.thermal_guard_enabled = _state.guard_enabled;
    ctrl.auto_hdr_enabled = !([hdr isEqualToString:@"off"] || [hdr isEqualToString:@"0"]);
    ctrl.rcas_level = [sharp isEqualToString:@"high"] ? 2u : ([sharp isEqualToString:@"off"] ? 0u : 1u);
    ctrl.audio_haptics_enabled = !([hap isEqualToString:@"off"] || [hap isEqualToString:@"0"]);
    ctrl.touch_mouse_mode = [MCTouchMouseController shared].mode;
    ctrl.show_touch_pill = [MCTouchMouseController shared].showTouchPill ? true : false;
    return ctrl;
}

- (void)syncControlBlockNow {
    MachBoxRuntimeControlBlock ctrl = [self currentControlBlock];
    ShimApplyRuntimeControlBlock(&ctrl);
    [NSNotificationCenter.defaultCenter postNotificationName:MCThermalGuardDidUpdateNotification object:self];
}

@end
