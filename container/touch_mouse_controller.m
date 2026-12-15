// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "touch_mouse_controller.h"
#import "moonlight_absolute_touch_handler.h"
#import "moonlight_input_bridge.h"
#import "moonlight_relative_touch_handler.h"
#import "thermal_guard.h"

#import <dlfcn.h>
#import <math.h>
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

@interface MCTouchMouseController () <MCMoonlightTouchSink> {
    MachBoxTouchMouseState _state;
    void *_madeiraHandle;
    MBSetTouchMouseModeFn _setModeFn;
    MBInjectMouseEventFn _injectMouseFn;
    MBIsCursorLockedFn _isLockedFn;
    MBGetGuestSizeFn _guestSizeFn;
    MBGetCursorPosFn _getCursorPosFn;
    uint64_t _lastAutoProbeMs;
    __weak UIView *_activeRenderView;
    CGSize _activeGuestSize;
    BOOL _leftDown;
    BOOL _rightDown;
}
@property (nonatomic, copy, nullable, readwrite) NSString *activeGameId;
@property (nonatomic, copy, nullable, readwrite) NSString *activeWorkingDir;
@property (nonatomic, assign, readwrite) CGPoint lastTouchWindowPoint;
@property (nonatomic, strong, nullable) NSTimer *tickTimer;
@property (nonatomic, strong) NSMutableArray<UITouch *> *activeTouches;
@property (nonatomic, strong, nullable) UIImpactFeedbackGenerator *haptic;
@property (nonatomic, strong) NSLock *sinkLock;
@property (nonatomic, strong) MCMoonlightAbsoluteTouchHandler *absoluteHandler;
@property (nonatomic, strong) MCMoonlightRelativeTouchHandler *relativeHandler;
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
        _sinkLock = [NSLock new];
        _absoluteHandler = [[MCMoonlightAbsoluteTouchHandler alloc] initWithSink:self];
        _relativeHandler = [[MCMoonlightRelativeTouchHandler alloc] initWithSink:self];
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
    [_absoluteHandler reset];
    [_relativeHandler reset];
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
        [_absoluteHandler reset];
        [_relativeHandler reset];
        if (_setModeFn) {
            _setModeFn((uint32_t)sanitized);
        }
        [MCThermalGuard.shared syncControlBlockNow];
        [NSNotificationCenter.defaultCenter postNotificationName:MCTouchMouseModeDidChangeNotification object:self];
    }
}

- (void)cancelActiveTouchesAndReleaseButtons {
    [_absoluteHandler reset];
    [_relativeHandler reset];
    [_sinkLock lock];
    int32_t x = _state.cursor_x_norm;
    int32_t y = _state.cursor_y_norm;
    MBInjectMouseEventFn fn = _injectMouseFn;
    BOOL relLeft = _leftDown;
    BOOL relRight = _rightDown;
    _leftDown = NO;
    _rightDown = NO;
    [_sinkLock unlock];

    if (fn) {
        if (relLeft) fn(MACHBOX_MOUSE_EV_LEFT_UP, x, y, 0);
        if (relRight) fn(MACHBOX_MOUSE_EV_RIGHT_UP, x, y, 0);
    }
}

- (void)detachSession {
    [self.tickTimer invalidate];
    self.tickTimer = nil;
    [self.activeTouches removeAllObjects];
    [self cancelActiveTouchesAndReleaseButtons];
    [_sinkLock lock];
    _activeRenderView = nil;
    _madeiraHandle = NULL;
    _setModeFn = NULL;
    _injectMouseFn = NULL;
    _isLockedFn = NULL;
    _guestSizeFn = NULL;
    _getCursorPosFn = NULL;
    [_sinkLock unlock];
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
            [_absoluteHandler reset];
            [_relativeHandler reset];
            [NSNotificationCenter.defaultCenter postNotificationName:MCTouchMouseModeDidChangeNotification object:self];
        }
    }
}

#pragma mark - MCMoonlightTouchSink

- (CGSize)videoAreaSize {
    UIView *v = _activeRenderView;
    CGSize b = v ? v.bounds.size : CGSizeMake(1280.0, 720.0);
    if (b.width <= 0.0 || b.height <= 0.0) {
        return CGSizeMake(1280.0, 720.0);
    }
    return b;
}

- (CGPoint)adjustCoordinatesForVideoArea:(CGPoint)point {
    CGSize sz = [self videoAreaSize];
    CGFloat cx = MAX(0.0, MIN(sz.width, point.x));
    CGFloat cy = MAX(0.0, MIN(sz.height, point.y));
    return CGPointMake(cx, cy);
}

- (void)updateCursorLocation:(CGPoint)location isMouse:(BOOL)isMouse {
    (void)isMouse;
    UIView *v = _activeRenderView;
    MachBoxViewportRect vp = [self viewportForView:v guestSize:_activeGuestSize];
    CGPoint clamped = [self adjustCoordinatesForVideoArea:location];
    int32_t nx = 0, ny = 0;
    machbox_touch_map_to_norm65535(&vp, (float)clamped.x, (float)clamped.y, &nx, &ny, NULL, NULL);

    [_sinkLock lock];
    _state.cursor_x_norm = nx;
    _state.cursor_y_norm = ny;
    MBInjectMouseEventFn fn = _injectMouseFn;
    [_sinkLock unlock];

    if (fn) {
        fn(MACHBOX_MOUSE_EV_MOVE_ABS, nx, ny, 0);
    }
}

- (void)sendMouseButtonAction:(int)action button:(int)button {
    [_sinkLock lock];
    int32_t x = _state.cursor_x_norm;
    int32_t y = _state.cursor_y_norm;
    MBInjectMouseEventFn fn = _injectMouseFn;
    BOOL emit = NO;
    uint32_t kind = MACHBOX_MOUSE_EV_MOVE_ABS;
    BOOL haptic = NO;
    if (button == MC_LI_BUTTON_LEFT) {
        if (action == MC_LI_BUTTON_ACTION_PRESS && !_leftDown) {
            _leftDown = YES;
            kind = MACHBOX_MOUSE_EV_LEFT_DOWN;
            emit = YES;
        } else if (action == MC_LI_BUTTON_ACTION_RELEASE && _leftDown) {
            _leftDown = NO;
            kind = MACHBOX_MOUSE_EV_LEFT_UP;
            emit = YES;
        }
    } else if (button == MC_LI_BUTTON_RIGHT) {
        if (action == MC_LI_BUTTON_ACTION_PRESS && !_rightDown) {
            _rightDown = YES;
            kind = MACHBOX_MOUSE_EV_RIGHT_DOWN;
            emit = YES;
            haptic = YES;
        } else if (action == MC_LI_BUTTON_ACTION_RELEASE && _rightDown) {
            _rightDown = NO;
            kind = MACHBOX_MOUSE_EV_RIGHT_UP;
            emit = YES;
        }
    }
    [_sinkLock unlock];

    if (emit && fn) {
        fn(kind, x, y, 0);
    }
    if (haptic) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self.haptic) {
                self.haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
            }
            [self.haptic impactOccurred];
        });
    }
}

- (void)sendMouseMoveDeltaX:(short)deltaX deltaY:(short)deltaY {
    [_sinkLock lock];
    MachBoxTouchMouseMode eff = machbox_touch_mouse_effective_mode(&_state);
    MBInjectMouseEventFn fn = _injectMouseFn;
    if (eff == MB_TOUCH_MOUSE_CAMERA_3D) {
        int32_t relX = (int32_t)llround((double)deltaX * 1.4);
        int32_t relY = (int32_t)llround((double)deltaY * 1.4);
        [_sinkLock unlock];
        if (fn && (relX != 0 || relY != 0)) {
            fn(MACHBOX_MOUSE_EV_MOVE_REL, relX, relY, 0);
        }
        return;
    }

    int32_t dxNorm = (int32_t)llround(((double)deltaX / 1280.0) * 65535.0);
    int32_t dyNorm = (int32_t)llround(((double)deltaY / 720.0) * 65535.0);
    int32_t nx = _state.cursor_x_norm + dxNorm;
    int32_t ny = _state.cursor_y_norm + dyNorm;
    if (nx < 0) nx = 0; else if (nx > 65535) nx = 65535;
    if (ny < 0) ny = 0; else if (ny > 65535) ny = 65535;
    _state.cursor_x_norm = nx;
    _state.cursor_y_norm = ny;
    [_sinkLock unlock];

    if (fn) {
        fn(MACHBOX_MOUSE_EV_MOVE_ABS, nx, ny, 0);
    }
}

- (void)sendHighResScrollDelta:(short)delta {
    [_sinkLock lock];
    MBInjectMouseEventFn fn = _injectMouseFn;
    [_sinkLock unlock];
    if (fn && delta != 0) {
        fn(MACHBOX_MOUSE_EV_WHEEL, 0, (int32_t)delta, 0);
    }
}

- (MachBoxViewportRect)viewportForView:(UIView *)view guestSize:(CGSize)guestSize {
    CGSize b = view ? view.bounds.size : CGSizeMake(1280.0, 720.0);
    if (b.width <= 0.0) b.width = 1.0;
    if (b.height <= 0.0) b.height = 1.0;
    CGRect cr = CGRectMake(0.0, 0.0, 1.0, 1.0);
    CALayerContentsGravity gravity = kCAGravityResize;
    if (view.layer) {
        CGRect layerCR = view.layer.contentsRect;
        if (layerCR.size.width > 0.01 && layerCR.size.height > 0.01) {
            cr = layerCR;
        }
        if (view.layer.contentsGravity) {
            gravity = view.layer.contentsGravity;
        }
    }
    if (!view.layer || [gravity isEqualToString:kCAGravityResize]) {
        MachBoxViewportRect vp;
        vp.x = (float)(b.width * cr.origin.x);
        vp.y = (float)(b.height * cr.origin.y);
        vp.w = (float)fmax(1.0, b.width * cr.size.width);
        vp.h = (float)fmax(1.0, b.height * cr.size.height);
        return vp;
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

- (id)activeMoonlightHandler {
    MachBoxTouchMouseMode eff = machbox_touch_mouse_effective_mode(&_state);
    if (eff == MB_TOUCH_MOUSE_DIRECT_TAP) {
        return _absoluteHandler;
    }
    return _relativeHandler;
}

- (void)handleTouchesBegan:(NSSet<UITouch *> *)touches
                 withEvent:(nullable UIEvent *)event
                    inView:(UIView *)view
                 guestSize:(CGSize)guestSize
             madeiraHandle:(nullable void *)handle {
    if (!view || !touches.count) return;
    [self bindHandle:handle];
    [self startTickTimerIfNeeded];
    _activeRenderView = view;
    _activeGuestSize = guestSize;

    UITouch *any = touches.anyObject;
    if (any) {
        self.lastTouchWindowPoint = [any locationInView:view.window];
    }
    id handler = [self activeMoonlightHandler];
    if (handler == _absoluteHandler) {
        [_absoluteHandler touchesBegan:touches withEvent:event inView:view];
        if (any && self.showTouchCrosshair) {
            MachBoxViewportRect vp = [self viewportForView:view guestSize:guestSize];
            [self emitCrosshairForTouchPoint:[any locationInView:view] inView:view viewport:&vp];
        }
    } else {
        [_relativeHandler touchesBegan:touches withEvent:event inView:view];
    }
}

- (void)handleTouchesMoved:(NSSet<UITouch *> *)touches
                 withEvent:(nullable UIEvent *)event
                    inView:(UIView *)view
                 guestSize:(CGSize)guestSize
             madeiraHandle:(nullable void *)handle {
    if (!view || !touches.count) return;
    [self bindHandle:handle];
    _activeRenderView = view;
    _activeGuestSize = guestSize;
    id handler = [self activeMoonlightHandler];
    if (handler == _absoluteHandler) {
        [_absoluteHandler touchesMoved:touches withEvent:event inView:view];
    } else {
        [_relativeHandler touchesMoved:touches withEvent:event inView:view];
    }
}

- (void)handleTouchesEnded:(NSSet<UITouch *> *)touches
                 withEvent:(nullable UIEvent *)event
                    inView:(UIView *)view
                 guestSize:(CGSize)guestSize
             madeiraHandle:(nullable void *)handle {
    if (!view || !touches.count) return;
    [self bindHandle:handle];
    _activeRenderView = view;
    _activeGuestSize = guestSize;
    UITouch *any = touches.anyObject;
    if (any) {
        self.lastTouchWindowPoint = [any locationInView:view.window];
    }
    id handler = [self activeMoonlightHandler];
    if (handler == _absoluteHandler) {
        [_absoluteHandler touchesEnded:touches withEvent:event inView:view];
        if (any && self.showTouchCrosshair) {
            CGPoint pt = [any locationInView:view];
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                MachBoxViewportRect freshVp = [weakSelf viewportForView:view guestSize:guestSize];
                [weakSelf emitCrosshairForTouchPoint:pt inView:view viewport:&freshVp];
            });
        }
    } else {
        [_relativeHandler touchesEnded:touches withEvent:event inView:view];
    }
}

- (void)handleTouchesCancelled:(NSSet<UITouch *> *)touches
                     withEvent:(nullable UIEvent *)event
                        inView:(UIView *)view
                     guestSize:(CGSize)guestSize
                 madeiraHandle:(nullable void *)handle {
    if (!view) return;
    [self bindHandle:handle];
    _activeRenderView = view;
    _activeGuestSize = guestSize;
    NSSet<UITouch *> *eff = touches ?: [NSSet set];
    id handler = [self activeMoonlightHandler];
    if (handler == _absoluteHandler) {
        [_absoluteHandler touchesCancelled:eff withEvent:event inView:view];
    } else {
        [_relativeHandler touchesCancelled:eff withEvent:event inView:view];
    }
    [self cancelActiveTouchesAndReleaseButtons];
}

- (void)handleTouchesBegan:(NSSet<UITouch *> *)touches
                    inView:(UIView *)view
                 guestSize:(CGSize)guestSize
             madeiraHandle:(nullable void *)handle {
    [self handleTouchesBegan:touches withEvent:nil inView:view guestSize:guestSize madeiraHandle:handle];
}

- (void)handleTouchesMoved:(NSSet<UITouch *> *)touches
                    inView:(UIView *)view
                 guestSize:(CGSize)guestSize
             madeiraHandle:(nullable void *)handle {
    [self handleTouchesMoved:touches withEvent:nil inView:view guestSize:guestSize madeiraHandle:handle];
}

- (void)handleTouchesEnded:(NSSet<UITouch *> *)touches
                    inView:(UIView *)view
                 guestSize:(CGSize)guestSize
             madeiraHandle:(nullable void *)handle {
    [self handleTouchesEnded:touches withEvent:nil inView:view guestSize:guestSize madeiraHandle:handle];
}

- (void)handleTouchesCancelled:(NSSet<UITouch *> *)touches
                        inView:(UIView *)view
                     guestSize:(CGSize)guestSize
                 madeiraHandle:(nullable void *)handle {
    [self handleTouchesCancelled:touches withEvent:nil inView:view guestSize:guestSize madeiraHandle:handle];
}

+ (NSString *)titleForMode:(MachBoxTouchMouseMode)mode {
    return @(machbox_touch_mouse_mode_title_zh(mode));
}

+ (NSString *)hintForMode:(MachBoxTouchMouseMode)mode {
    return @(machbox_touch_mouse_mode_hint_zh(mode));
}

#if defined(MACHBOX_QA_BUILD) && MACHBOX_QA_BUILD
- (void)qaSetInjectCallback:(MBInjectMouseEventFn)fn {
    [_sinkLock lock];
    _injectMouseFn = fn;
    [_sinkLock unlock];
}
- (BOOL)qaIsLeftDown {
    [_sinkLock lock];
    BOOL v = _leftDown;
    [_sinkLock unlock];
    return v;
}
- (BOOL)qaIsRightDown {
    [_sinkLock lock];
    BOOL v = _rightDown;
    [_sinkLock unlock];
    return v;
}
#endif

@end
