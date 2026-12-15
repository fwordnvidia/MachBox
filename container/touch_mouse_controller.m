// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "touch_mouse_controller.h"
#import "thermal_guard.h"

#import <dlfcn.h>
#import <time.h>

NSString *const MCTouchMouseModeDidChangeNotification = @"MCTouchMouseModeDidChangeNotification";
NSString *const MCTouchMouseCrosshairNotification = @"MCTouchMouseCrosshairNotification";

static NSString *const kMCPerGameTouchModesKey = @"MCPerGameTouchMouseModes";
static NSString *const kMCShowTouchPillKey = @"MCShowTouchMousePill";
static NSString *const kMCShowTouchCrosshairKey = @"MCShowTouchCrosshair";

typedef int32_t (*MBSetTouchMouseModeFn)(uint32_t mode);
typedef int32_t (*MBInjectMouseEventFn)(uint32_t kind, int32_t x, int32_t y, uint32_t flags);
typedef bool (*MBIsCursorLockedFn)(void);
typedef void (*MBGetGuestSizeFn)(int32_t *w, int32_t *h);
typedef bool (*MBGetCursorPosFn)(int32_t *x, int32_t *y, int32_t *w, int32_t *h);

static uint64_t mc_touch_now_ms(void) {
    struct timespec ts = {0};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static MachBoxTouchMouseMode mc_sanitize_touch_mode(NSInteger raw) {
    if (raw < 0 || raw > (NSInteger)MB_TOUCH_MOUSE_AUTO) {
        return MB_TOUCH_MOUSE_DIRECT_TAP;
    }
    return (MachBoxTouchMouseMode)raw;
}

@interface MCTouchMouseController () {
    MachBoxTouchMouseState _state;
    void *_madeiraHandle;
    MBSetTouchMouseModeFn _setModeFn;
    MBInjectMouseEventFn _injectMouseFn;
    MBIsCursorLockedFn _isLockedFn;
    MBGetGuestSizeFn _guestSizeFn;
    MBGetCursorPosFn _getCursorPosFn;
    uint64_t _lastAutoProbeMs;
}
@property (nonatomic, copy, nullable, readwrite) NSString *activeGameId;
@property (nonatomic, copy, nullable, readwrite) NSString *activeWorkingDir;
@property (nonatomic, assign, readwrite) CGPoint lastTouchWindowPoint;
@property (nonatomic, strong, nullable) NSTimer *tickTimer;
@property (nonatomic, strong) NSMutableArray<UITouch *> *activeTouches;
@property (nonatomic, strong, nullable) UIImpactFeedbackGenerator *haptic;
@end

@implementation MCTouchMouseController

+ (instancetype)shared {
    static MCTouchMouseController *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[MCTouchMouseController alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        machbox_touch_mouse_init(&_state, MB_TOUCH_MOUSE_DIRECT_TAP);
        _activeTouches = [NSMutableArray array];
    }
    return self;
}

- (void)dealloc {
    [_tickTimer invalidate];
}

- (MachBoxTouchMouseMode)mode {
    return _state.configured_mode;
}

- (MachBoxTouchMouseMode)effectiveMode {
    return machbox_touch_mouse_effective_mode(&_state);
}

- (BOOL)showTouchPill {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([ud objectForKey:kMCShowTouchPillKey] == nil) {
        return YES;
    }
    return [ud boolForKey:kMCShowTouchPillKey];
}

- (void)setShowTouchPill:(BOOL)showTouchPill {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setBool:showTouchPill forKey:kMCShowTouchPillKey];
    [ud synchronize];
    [MCThermalGuard.shared syncControlBlockNow];
    [NSNotificationCenter.defaultCenter postNotificationName:MCTouchMouseModeDidChangeNotification object:self];
}

- (BOOL)showTouchCrosshair {
    return [NSUserDefaults.standardUserDefaults boolForKey:kMCShowTouchCrosshairKey];
}

- (void)setShowTouchCrosshair:(BOOL)showTouchCrosshair {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setBool:showTouchCrosshair forKey:kMCShowTouchCrosshairKey];
    [ud synchronize];
}

- (void)bindHandle:(nullable void *)handle {
    if (!handle || handle == _madeiraHandle) return;
    _madeiraHandle = handle;
    _setModeFn = (MBSetTouchMouseModeFn)dlsym(handle, "machbox_madeira_set_touch_mouse_mode");
    _injectMouseFn = (MBInjectMouseEventFn)dlsym(handle, "machbox_madeira_inject_mouse_event");
    _isLockedFn = (MBIsCursorLockedFn)dlsym(handle, "machbox_madeira_is_cursor_locked_for_3d");
    _guestSizeFn = (MBGetGuestSizeFn)dlsym(handle, "machbox_madeira_get_guest_size");
    _getCursorPosFn = (MBGetCursorPosFn)dlsym(handle, "machbox_madeira_get_cursor_pos");
}

- (MachBoxTouchMouseMode)persistedModeForGameId:(nullable NSString *)gameId
                                     workingDir:(nullable NSString *)workingDir {
    if (workingDir.length) {
        NSString *manifestPath = [workingDir stringByAppendingPathComponent:@"game_manifest.json"];
        NSData *data = [NSData dataWithContentsOfFile:manifestPath];
        if (data) {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:NSDictionary.class]) {
                id raw = ((NSDictionary *)obj)[@"touch_mouse_mode"];
                if ([raw isKindOfClass:NSNumber.class]) {
                    return mc_sanitize_touch_mode([raw integerValue]);
                }
            }
        }
    }
    if (gameId.length) {
        NSDictionary *map = [NSUserDefaults.standardUserDefaults dictionaryForKey:kMCPerGameTouchModesKey];
        id raw = map[gameId];
        if ([raw isKindOfClass:NSNumber.class]) {
            return mc_sanitize_touch_mode([raw integerValue]);
        }
    }
    return MB_TOUCH_MOUSE_DIRECT_TAP;
}

- (void)persistMode:(MachBoxTouchMouseMode)mode
          forGameId:(nullable NSString *)gameId
         workingDir:(nullable NSString *)workingDir {
    MachBoxTouchMouseMode sanitized = mc_sanitize_touch_mode((NSInteger)mode);
    if (gameId.length) {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        NSMutableDictionary *map = [[ud dictionaryForKey:kMCPerGameTouchModesKey] mutableCopy] ?: [NSMutableDictionary dictionary];
        map[gameId] = @((NSInteger)sanitized);
        [ud setObject:map forKey:kMCPerGameTouchModesKey];
        [ud synchronize];
    }
    if (workingDir.length) {
        NSString *manifestPath = [workingDir stringByAppendingPathComponent:@"game_manifest.json"];
        NSData *data = [NSData dataWithContentsOfFile:manifestPath];
        if (data) {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
            if ([obj isKindOfClass:NSMutableDictionary.class]) {
                ((NSMutableDictionary *)obj)[@"touch_mouse_mode"] = @((NSInteger)sanitized);
                NSData *outData = [NSJSONSerialization dataWithJSONObject:obj options:NSJSONWritingPrettyPrinted error:nil];
                if (outData) {
                    [outData writeToFile:manifestPath atomically:YES];
                }
            }
        }
    }
}

- (void)startTickTimerIfNeeded {
    if (self.tickTimer) return;
    __weak typeof(self) weakSelf = self;
    NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:0.008 repeats:YES block:^(__unused NSTimer *t) {
        [weakSelf onTimerTick];
    }];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    self.tickTimer = timer;
}

- (void)configureForGameId:(nullable NSString *)gameId
                workingDir:(nullable NSString *)workingDir
               defaultMode:(MachBoxTouchMouseMode)mode
             madeiraHandle:(nullable void *)handle {
    self.activeGameId = gameId;
    self.activeWorkingDir = workingDir;
    [self bindHandle:handle];

    MachBoxTouchMouseMode resolved = mc_sanitize_touch_mode((NSInteger)mode);
    if (gameId.length || workingDir.length) {
        MachBoxTouchMouseMode stored = [self persistedModeForGameId:gameId workingDir:workingDir];
        if (stored != MB_TOUCH_MOUSE_DIRECT_TAP || resolved == MB_TOUCH_MOUSE_DIRECT_TAP) {
            resolved = stored;
        }
    }
    machbox_touch_mouse_init(&_state, resolved);
    [self.activeTouches removeAllObjects];
    if (_setModeFn) {
        _setModeFn((uint32_t)resolved);
    }
    if (!self.haptic) {
        self.haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    }
    [self startTickTimerIfNeeded];
    [MCThermalGuard.shared syncControlBlockNow];
    [NSNotificationCenter.defaultCenter postNotificationName:MCTouchMouseModeDidChangeNotification object:self];
}

- (void)setMode:(MachBoxTouchMouseMode)mode
    persistForGameId:(nullable NSString *)gameId
          workingDir:(nullable NSString *)workingDir {
    MachBoxTouchMouseMode sanitized = mc_sanitize_touch_mode((NSInteger)mode);
    NSString *gid = gameId.length ? gameId : self.activeGameId;
    NSString *wdir = workingDir.length ? workingDir : self.activeWorkingDir;
    [self persistMode:sanitized forGameId:gid workingDir:wdir];

    if (!self.activeGameId.length || !gid.length || [self.activeGameId isEqualToString:gid]) {
        machbox_touch_mouse_set_mode(&_state, sanitized);
        if (_setModeFn) {
            _setModeFn((uint32_t)sanitized);
        }
        [MCThermalGuard.shared syncControlBlockNow];
        [NSNotificationCenter.defaultCenter postNotificationName:MCTouchMouseModeDidChangeNotification object:self];
    }
}

- (void)detachSession {
    [self.tickTimer invalidate];
    self.tickTimer = nil;
    [self.activeTouches removeAllObjects];
    _madeiraHandle = NULL;
    _setModeFn = NULL;
    _injectMouseFn = NULL;
    _isLockedFn = NULL;
    _guestSizeFn = NULL;
    _getCursorPosFn = NULL;
    self.activeGameId = nil;
    self.activeWorkingDir = nil;
}

- (void)dispatchOut:(const MachBoxTouchMouseOut *)out handle:(nullable void *)handle {
    if (!out) return;
    [self bindHandle:handle];
    if (_injectMouseFn) {
        for (uint32_t i = 0; i < out->count; i++) {
            const MachBoxTouchMouseEvent *ev = &out->events[i];
            _injectMouseFn(ev->kind, ev->x, ev->y, ev->flags);
        }
    }
    if (out->trigger_haptic_right_click) {
        if (!self.haptic) {
            self.haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
        }
        [self.haptic impactOccurred];
    }
}

- (void)onTimerTick {
    uint64_t nowMs = mc_touch_now_ms();
    if (_state.configured_mode == MB_TOUCH_MOUSE_AUTO && _isLockedFn && (nowMs - _lastAutoProbeMs) >= 60ULL) {
        _lastAutoProbeMs = nowMs;
        bool locked = _isLockedFn();
        MachBoxTouchMouseMode prevEff = _state.effective_mode;
        MachBoxTouchMouseMode nextEff = machbox_touch_mouse_update_cursor_state(&_state, true, locked);
        if (prevEff != nextEff) {
            [NSNotificationCenter.defaultCenter postNotificationName:MCTouchMouseModeDidChangeNotification object:self];
        }
    }
    MachBoxTouchMouseOut out;
    machbox_touch_mouse_tick(&_state, nowMs, &out);
    if (out.count > 0 || out.trigger_haptic_right_click) {
        [self dispatchOut:&out handle:_madeiraHandle];
    }
}

- (MachBoxViewportRect)viewportForView:(UIView *)view guestSize:(CGSize)guestSize {
    CGSize b = view ? view.bounds.size : CGSizeMake(1280.0, 720.0);
    CGRect cr = CGRectMake(0.0, 0.0, 1.0, 1.0);
    if (view.layer) {
        CGRect layerCR = view.layer.contentsRect;
        if (layerCR.size.width > 0.01 && layerCR.size.height > 0.01) {
            cr = layerCR;
        }
    }
    float gw = (float)(guestSize.width > 0 ? guestSize.width : 1280.0);
    float gh = (float)(guestSize.height > 0 ? guestSize.height : 720.0);
    if (_guestSizeFn) {
        int32_t rw = 0, rh = 0;
        _guestSizeFn(&rw, &rh);
        if (rw > 0 && rh > 0) {
            gw = (float)rw;
            gh = (float)rh;
        }
    }
    MachBoxViewportRect vp;
    machbox_touch_viewport_for_render_view((float)b.width, (float)b.height,
                                           (float)cr.origin.x, (float)cr.origin.y,
                                           (float)cr.size.width, (float)cr.size.height,
                                           gw, gh, &vp);
    return vp;
}

- (void)emitCrosshairForTouchPoint:(CGPoint)viewPt inView:(UIView *)view viewport:(const MachBoxViewportRect *)vp {
    if (!self.showTouchCrosshair || !view) return;
    float vx = (float)viewPt.x, vy = (float)viewPt.y;
    machbox_touch_norm65535_to_view_point(vp, _state.cursor_x_norm, _state.cursor_y_norm, &vx, &vy);
    if (_getCursorPosFn) {
        int32_t cx = 0, cy = 0, cw = 0, ch = 0;
        if (_getCursorPosFn(&cx, &cy, &cw, &ch) && cw > 1 && ch > 1 && cx >= 0 && cy >= 0) {
            int32_t gxNorm = (int32_t)llround(((double)cx / (double)(cw - 1)) * 65535.0);
            int32_t gyNorm = (int32_t)llround(((double)cy / (double)(ch - 1)) * 65535.0);
            machbox_touch_norm65535_to_view_point(vp, gxNorm, gyNorm, &vx, &vy);
        }
    }
    CGPoint touchWinPt = [view convertPoint:viewPt toView:nil];
    CGPoint targetWinPt = [view convertPoint:CGPointMake(vx, vy) toView:nil];
    [NSNotificationCenter.defaultCenter postNotificationName:MCTouchMouseCrosshairNotification
                                                        object:self
                                                      userInfo:@{
        @"touchWindowPoint": [NSValue valueWithCGPoint:touchWinPt],
        @"targetWindowPoint": [NSValue valueWithCGPoint:targetWinPt],
    }];
}

- (void)handleTouchesBegan:(NSSet<UITouch *> *)touches
                    inView:(UIView *)view
                 guestSize:(CGSize)guestSize
             madeiraHandle:(nullable void *)handle {
    if (!view || !touches.count) return;
    [self bindHandle:handle];
    [self startTickTimerIfNeeded];

    NSUInteger prevCount = self.activeTouches.count;
    for (UITouch *t in touches) {
        if (![self.activeTouches containsObject:t]) {
            [self.activeTouches addObject:t];
        }
    }

    MachBoxViewportRect vp = [self viewportForView:view guestSize:guestSize];
    uint64_t nowMs = mc_touch_now_ms();
    MachBoxTouchMouseOut out;

    if (self.activeTouches.count == 1 && prevCount == 0) {
        CGPoint pt = [self.activeTouches[0] locationInView:view];
        self.lastTouchWindowPoint = [self.activeTouches[0] locationInView:view.window];
        machbox_touch_mouse_touch_began(&_state, &vp, (float)pt.x, (float)pt.y, nowMs, &out);
        [self dispatchOut:&out handle:handle];
        [self emitCrosshairForTouchPoint:pt inView:view viewport:&vp];
    } else if (self.activeTouches.count >= 2 && prevCount < 2) {
        CGPoint p0 = [self.activeTouches[0] locationInView:view];
        CGPoint p1 = [self.activeTouches[1] locationInView:view];
        machbox_touch_mouse_two_finger_began(&_state, &vp,
                                             (float)p0.x, (float)p0.y,
                                             (float)p1.x, (float)p1.y,
                                             nowMs, &out);
        [self dispatchOut:&out handle:handle];
    }
}

- (void)handleTouchesMoved:(NSSet<UITouch *> *)touches
                    inView:(UIView *)view
                 guestSize:(CGSize)guestSize
             madeiraHandle:(nullable void *)handle {
    (void)touches;
    if (!view || !self.activeTouches.count) return;
    [self bindHandle:handle];

    MachBoxViewportRect vp = [self viewportForView:view guestSize:guestSize];
    uint64_t nowMs = mc_touch_now_ms();
    MachBoxTouchMouseOut out;

    if (self.activeTouches.count >= 2) {
        CGPoint p0 = [self.activeTouches[0] locationInView:view];
        CGPoint p1 = [self.activeTouches[1] locationInView:view];
        machbox_touch_mouse_two_finger_moved(&_state, &vp,
                                             (float)p0.x, (float)p0.y,
                                             (float)p1.x, (float)p1.y,
                                             nowMs, &out);
        [self dispatchOut:&out handle:handle];
    } else if (self.activeTouches.count == 1) {
        CGPoint pt = [self.activeTouches[0] locationInView:view];
        machbox_touch_mouse_touch_moved(&_state, &vp, (float)pt.x, (float)pt.y, nowMs, &out);
        [self dispatchOut:&out handle:handle];
    }
}

- (void)finishTouches:(NSSet<UITouch *> *)touches
               inView:(UIView *)view
            guestSize:(CGSize)guestSize
        madeiraHandle:(nullable void *)handle
            cancelled:(BOOL)cancelled {
    if (!view || !touches.count) return;
    [self bindHandle:handle];

    NSUInteger prevCount = self.activeTouches.count;
    CGPoint p0Before = (prevCount >= 1) ? [self.activeTouches[0] locationInView:view] : CGPointZero;
    CGPoint p1Before = (prevCount >= 2) ? [self.activeTouches[1] locationInView:view] : p0Before;

    for (UITouch *t in touches) {
        [self.activeTouches removeObject:t];
    }
    NSUInteger remaining = self.activeTouches.count;

    MachBoxViewportRect vp = [self viewportForView:view guestSize:guestSize];
    uint64_t nowMs = mc_touch_now_ms();
    MachBoxTouchMouseOut out;

    if (prevCount >= 2 && remaining < 2) {
        if (!cancelled) {
            machbox_touch_mouse_two_finger_ended(&_state, &vp,
                                                 (float)p0Before.x, (float)p0Before.y,
                                                 (float)p1Before.x, (float)p1Before.y,
                                                 nowMs, &out);
            [self dispatchOut:&out handle:handle];
        } else {
            _state.two_finger_active = false;
        }
    } else if (prevCount == 1 && remaining == 0) {
        if (!cancelled) {
            UITouch *t = touches.anyObject;
            CGPoint pt = t ? [t locationInView:view] : p0Before;
            if (t) {
                self.lastTouchWindowPoint = [t locationInView:view.window];
            }
            machbox_touch_mouse_touch_ended(&_state, &vp, (float)pt.x, (float)pt.y, nowMs, &out);
            [self dispatchOut:&out handle:handle];
            if (self.showTouchCrosshair) {
                __weak typeof(self) weakSelf = self;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    MachBoxViewportRect freshVp = [weakSelf viewportForView:view guestSize:guestSize];
                    [weakSelf emitCrosshairForTouchPoint:pt inView:view viewport:&freshVp];
                });
            }
        } else {
            machbox_touch_mouse_cancel_active(&_state, &out);
            [self dispatchOut:&out handle:handle];
        }
    } else if (cancelled) {
        machbox_touch_mouse_cancel_active(&_state, &out);
        [self dispatchOut:&out handle:handle];
    }
}

- (void)handleTouchesEnded:(NSSet<UITouch *> *)touches
                    inView:(UIView *)view
                 guestSize:(CGSize)guestSize
             madeiraHandle:(nullable void *)handle {
    [self finishTouches:touches inView:view guestSize:guestSize madeiraHandle:handle cancelled:NO];
}

- (void)handleTouchesCancelled:(NSSet<UITouch *> *)touches
                        inView:(UIView *)view
                     guestSize:(CGSize)guestSize
                 madeiraHandle:(nullable void *)handle {
    [self finishTouches:touches inView:view guestSize:guestSize madeiraHandle:handle cancelled:YES];
}

+ (NSString *)titleForMode:(MachBoxTouchMouseMode)mode {
    return @(machbox_touch_mouse_mode_title_zh(mode));
}

+ (NSString *)hintForMode:(MachBoxTouchMouseMode)mode {
    return @(machbox_touch_mouse_mode_hint_zh(mode));
}

@end
