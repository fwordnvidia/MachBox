#import "gamepad_nav.h"
#import "mc_i18n.h"
#import <GameController/GameController.h>
#import <QuartzCore/QuartzCore.h>

#if TARGET_OS_SIMULATOR
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

extern GCController *ShimCreateProgrammaticGCController(NSString *vendorName, NSString *productCategory, NSInteger playerIndex);
extern void ShimSetProgrammaticGCControllerConnected(GCController *gc, BOOL connected);
extern void ShimDispatchProgrammaticButton(GCController *gc, GCControllerButtonInput *btn, float value);
extern void ShimDispatchProgrammaticPad(GCController *gc, GCControllerDirectionPad *pad, float x, float y);
extern void ShimZeroProgrammaticController(GCController *gc);
extern void ShimPreviewOverlayInView(UIView *host) __attribute__((weak_import));
extern void ShimDetachOverlayPreview(void) __attribute__((weak_import));
extern NSDictionary *ShimOverlayDebugSnapshot(void) __attribute__((weak_import));
#endif

NSString *const MCInputDeviceStateDidChangeNotification = @"MCInputDeviceStateDidChangeNotification";

@interface MCGamepadWeakBox : NSObject
@property (nonatomic, weak) id<MCGamepadNavTarget> target;
@end
@implementation MCGamepadWeakBox
@end

@interface MCGamepadNavigator ()
@property (nonatomic, strong) NSMutableArray<MCGamepadWeakBox *> *targetStack;
@property (nonatomic, strong) NSMutableDictionary<NSValue *, NSNumber *> *heldButtonsByController;
@property (nonatomic) BOOL started;
@property (nonatomic) BOOL suspended;
@property (nonatomic) BOOL usedHardwareInput;
@property (nonatomic, strong) NSTimer *repeatTimer;
@property (nonatomic) NSInteger heldDir; // -1=none, otherwise MCGamepadActionUp..Right
@property (nonatomic) NSInteger dpadDir;
@property (nonatomic) NSInteger stickDir;
@property (nonatomic) BOOL repeatPhaseActive;
@property (nonatomic) NSInteger lastKeyboardAction;
@property (nonatomic) CFTimeInterval lastKeyboardTime;
@property (nonatomic) NSUInteger dispatchedActionCount;
@property (nonatomic) NSInteger lastDispatchedAction;
@end

@implementation MCGamepadNavigator

+ (instancetype)shared {
    static MCGamepadNavigator *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [[MCGamepadNavigator alloc] init];
    });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        _targetStack = [NSMutableArray new];
        _heldButtonsByController = [NSMutableDictionary new];
        _heldDir = -1;
        _dpadDir = -1;
        _stickDir = -1;
        _lastKeyboardAction = -1;
        _lastDispatchedAction = -1;
    }
    return self;
}

- (void)start {
    self.suspended = NO;
    if (!self.started) {
        self.started = YES;
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserver:self selector:@selector(onControllerConnect:) name:GCControllerDidConnectNotification object:nil];
        [nc addObserver:self selector:@selector(onControllerDisconnect:) name:GCControllerDidDisconnectNotification object:nil];
        [nc addObserver:self selector:@selector(onKeyboardConnect:) name:GCKeyboardDidConnectNotification object:nil];
        [nc addObserver:self selector:@selector(onKeyboardDisconnect:) name:GCKeyboardDidDisconnectNotification object:nil];
        [nc addObserver:self selector:@selector(onAppWillResignActive:) name:UIApplicationWillResignActiveNotification object:nil];
        [nc addObserver:self selector:@selector(onAppWillResignActive:) name:UIApplicationDidEnterBackgroundNotification object:nil];
#if TARGET_OS_SIMULATOR
        [self startSimulatorTestServerIfRequested];
#endif
    }
    for (GCController *c in GCController.controllers) {
        [self attachController:c];
    }
    [self attachKeyboardIfPresent];
    [GCController startWirelessControllerDiscoveryWithCompletionHandler:nil];
    [self notifyInputStateChanged];
}

- (void)resetInputAndTimers {
    [self stopRepeatTimer];
    [self.heldButtonsByController removeAllObjects];
}

- (void)onAppWillResignActive:(NSNotification *)n {
    (void)n;
    [self resetInputAndTimers];
}

- (void)suspendForGameLaunch {
    if (self.suspended) return;
    self.suspended = YES;
    [self resetInputAndTimers];
    [GCController stopWirelessControllerDiscovery];
    for (GCController *c in GCController.controllers) {
        GCExtendedGamepad *gp = c.extendedGamepad;
        if (gp) {
            gp.dpad.valueChangedHandler = nil;
            gp.leftThumbstick.valueChangedHandler = nil;
            gp.buttonA.pressedChangedHandler = nil;
            gp.buttonB.pressedChangedHandler = nil;
            gp.buttonX.pressedChangedHandler = nil;
            gp.buttonY.pressedChangedHandler = nil;
            gp.leftShoulder.pressedChangedHandler = nil;
            gp.rightShoulder.pressedChangedHandler = nil;
            gp.buttonMenu.pressedChangedHandler = nil;
            gp.buttonOptions.pressedChangedHandler = nil;
        }
        GCMicroGamepad *mg = c.microGamepad;
        if (mg) {
            mg.dpad.valueChangedHandler = nil;
            mg.buttonA.pressedChangedHandler = nil;
            mg.buttonX.pressedChangedHandler = nil;
            mg.buttonMenu.pressedChangedHandler = nil;
        }
    }
    if (GCKeyboard.coalescedKeyboard.keyboardInput) {
        GCKeyboard.coalescedKeyboard.keyboardInput.keyChangedHandler = nil;
    }
    NSLog(@"MCGamepadNavigator suspended for game launch");
}

- (BOOL)isSuspended {
    return self.suspended;
}

- (void)notifyInputStateChanged {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:MCInputDeviceStateDidChangeNotification object:nil];
    });
}

- (void)onControllerConnect:(NSNotification *)n {
    if (self.suspended) return;
    if ([n.object isKindOfClass:GCController.class]) {
        [self attachController:(GCController *)n.object];
    }
    [self notifyInputStateChanged];
}

- (void)onControllerDisconnect:(NSNotification *)n {
    if (n.object) {
        NSValue *k = [NSValue valueWithPointer:(__bridge const void *)n.object];
        [self.heldButtonsByController removeObjectForKey:k];
    }
    [self stopRepeatTimer];
    [self notifyInputStateChanged];
}

- (void)onKeyboardConnect:(NSNotification *)n {
    (void)n;
    if (self.suspended) return;
    [self attachKeyboardIfPresent];
    [self notifyInputStateChanged];
}

- (void)onKeyboardDisconnect:(NSNotification *)n {
    (void)n;
    [self notifyInputStateChanged];
}

- (BOOL)hasConnectedController {
    for (GCController *c in GCController.controllers) {
        if (c.extendedGamepad != nil || c.microGamepad != nil) return YES;
    }
    return NO;
}

- (BOOL)hasConnectedKeyboard {
    return (GCKeyboard.coalescedKeyboard != nil);
}

- (BOOL)isHardwareNavigationActive {
    return [self hasConnectedController] || [self hasConnectedKeyboard] || self.usedHardwareInput;
}

- (NSString *)statusBadgeText {
    GCController *first = nil;
    for (GCController *c in GCController.controllers) {
        if (c.extendedGamepad || c.microGamepad) { first = c; break; }
    }
    BOOL hasKB = [self hasConnectedKeyboard];
    if (first && hasKB) {
        return [NSString stringWithFormat:@"%@ + %@",
                first.vendorName ?: MCLoc(@"手柄", @"Gamepad"),
                MCLoc(@"键盘", @"Keyboard")];
    }
    if (first) {
        return first.vendorName ?: MCLoc(@"手柄已连接", @"Gamepad");
    }
    if (hasKB || self.usedHardwareInput) {
        return MCLoc(@"键盘导航", @"Keyboard Nav");
    }
    return MCLoc(@"触控模式", @"Touch Mode");
}

- (void)pushTarget:(id<MCGamepadNavTarget>)target {
    if (!target) return;
    [self stopRepeatTimer];
    [self pruneTargets];
    for (MCGamepadWeakBox *b in [self.targetStack copy]) {
        if (b.target == target) {
            [self.targetStack removeObject:b];
            break;
        }
    }
    MCGamepadWeakBox *box = [MCGamepadWeakBox new];
    box.target = target;
    [self.targetStack addObject:box];
}

- (void)popTarget:(id<MCGamepadNavTarget>)target {
    if (!target) return;
    [self stopRepeatTimer];
    for (NSInteger i = (NSInteger)self.targetStack.count - 1; i >= 0; i--) {
        id<MCGamepadNavTarget> t = self.targetStack[(NSUInteger)i].target;
        if (!t || t == target) [self.targetStack removeObjectAtIndex:(NSUInteger)i];
    }
}

- (void)pruneTargets {
    for (NSInteger i = (NSInteger)self.targetStack.count - 1; i >= 0; i--) {
        if (!self.targetStack[(NSUInteger)i].target) {
            [self.targetStack removeObjectAtIndex:(NSUInteger)i];
        }
    }
}

- (nullable UIViewController *)topmostPresentedViewController {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        for (UIWindow *w in ws.windows) {
            if (w.hidden || w.alpha < 0.01) continue;
            UIViewController *top = w.rootViewController;
            while (top.presentedViewController) top = top.presentedViewController;
            if (top) return top;
        }
    }
    return nil;
}

- (BOOL)isTextInputCurrentlyActive {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        for (UIWindow *w in ws.windows) {
            UIViewController *top = w.rootViewController;
            while (top.presentedViewController) top = top.presentedViewController;
            if ([top isKindOfClass:UIAlertController.class] || [top isKindOfClass:UIDocumentPickerViewController.class]) {
                return YES;
            }
            UIView *fr = [self findFirstResponderInView:w];
            if ([fr isKindOfClass:UITextField.class] || [fr isKindOfClass:UITextView.class]) {
                return YES;
            }
        }
    }
    return NO;
}

// S2Arm-style InputGate: prevents gamepad inputs from bleeding into underlying sheets while a system
// UIAlertController or UIDocumentPickerViewController is active, while allowing B (or A on 1-button info alerts)
// to cleanly dismiss alerts without needing touch.
- (BOOL)consumeIfSystemModalActiveForAction:(MCGamepadAction)action isDirectional:(BOOL)isDirectional {
    UIViewController *top = [self topmostPresentedViewController];
    if ([top isKindOfClass:UIDocumentPickerViewController.class]) {
        [self stopRepeatTimer];
        if (!isDirectional && action == MCGamepadActionBack) {
            [top dismissViewControllerAnimated:YES completion:nil];
        }
        return YES;
    }
    if ([top isKindOfClass:UIAlertController.class]) {
        [self stopRepeatTimer];
        UIAlertController *ac = (UIAlertController *)top;
        if (!isDirectional && action == MCGamepadActionBack) {
            BOOL hasCancelOrSingle = (ac.actions.count <= 1);
            for (UIAlertAction *a in ac.actions) {
                if (a.style == UIAlertActionStyleCancel) { hasCancelOrSingle = YES; break; }
            }
            if (hasCancelOrSingle) {
                [ac dismissViewControllerAnimated:YES completion:nil];
            }
        } else if (!isDirectional && action == MCGamepadActionConfirm &&
                   ac.textFields.count == 0 && ac.actions.count == 1) {
            [ac dismissViewControllerAnimated:YES completion:nil];
        }
        return YES;
    }
    return NO;
}

- (UIView *)findFirstResponderInView:(UIView *)v {
    if (v.isFirstResponder) return v;
    for (UIView *sub in v.subviews) {
        UIView *r = [self findFirstResponderInView:sub];
        if (r) return r;
    }
    return nil;
}

- (void)deliverActionToTopTargetOnMain:(MCGamepadAction)action isDirectional:(BOOL)isDirectional {
    if (self.suspended) return;
    if ([self consumeIfSystemModalActiveForAction:action isDirectional:isDirectional]) {
        return;
    }
    if (!self.usedHardwareInput) {
        self.usedHardwareInput = YES;
        [NSNotificationCenter.defaultCenter postNotificationName:MCInputDeviceStateDidChangeNotification object:nil];
    }
    [self pruneTargets];
    id<MCGamepadNavTarget> top = self.targetStack.lastObject.target;
    if (top && [top respondsToSelector:@selector(handleGamepadAction:)]) {
        self.dispatchedActionCount += 1;
        self.lastDispatchedAction = (NSInteger)action;
        [top handleGamepadAction:action];
    }
}

- (void)emitKeyboardActionOnMain:(MCGamepadAction)action allowRepeat:(BOOL)allowRepeat {
    if (self.suspended) return;
    CFTimeInterval now = CACurrentMediaTime();
    // Deduplicate dual GCKeyboard + UIPress delivery for the same physical keyboard keydown within 35ms.
    if (!allowRepeat && self.lastKeyboardAction == (NSInteger)action && (now - self.lastKeyboardTime) < 0.035) {
        return;
    }
    self.lastKeyboardAction = (NSInteger)action;
    self.lastKeyboardTime = now;
    BOOL isDir = (action >= MCGamepadActionUp && action <= MCGamepadActionRight);
    [self deliverActionToTopTargetOnMain:action isDirectional:isDir];
}

- (void)handleController:(GCController *)controller buttonAction:(MCGamepadAction)action pressed:(BOOL)pressed {
    void (^work)(void) = ^{
        if (self.suspended) return;
        NSValue *key = [NSValue valueWithPointer:(__bridge const void *)controller];
        uint64_t mask = [self.heldButtonsByController[key] unsignedLongLongValue];
        uint64_t bit = (1ULL << (NSUInteger)action);
        if (pressed) {
            if ((mask & bit) != 0) {
                return; // Edge guard: button already held on this controller; ignore duplicate press
            }
            mask |= bit;
            self.heldButtonsByController[key] = @(mask);
            [self deliverActionToTopTargetOnMain:action isDirectional:NO];
        } else {
            if ((mask & bit) != 0) {
                mask &= ~bit;
                self.heldButtonsByController[key] = @(mask);
            }
        }
    };
    if (NSThread.isMainThread) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

- (void)updateDirectionFromSource:(BOOL)isStick x:(float)x y:(float)y {
    void (^work)(void) = ^{
        if (self.suspended) return;
        if ([self consumeIfSystemModalActiveForAction:MCGamepadActionUp isDirectional:YES]) {
            return;
        }

        NSInteger prevSourceDir = isStick ? self.stickDir : self.dpadDir;
        const float enterDead = isStick ? 0.55f : 0.50f;
        const float releaseDead = isStick ? 0.30f : 0.25f;

        MCGamepadAction strongDir = (MCGamepadAction)-1;
        if (fabsf(x) >= fabsf(y)) {
            if (x > enterDead) strongDir = MCGamepadActionRight;
            else if (x < -enterDead) strongDir = MCGamepadActionLeft;
        } else {
            if (y > enterDead) strongDir = MCGamepadActionUp;
            else if (y < -enterDead) strongDir = MCGamepadActionDown;
        }

        MCGamepadAction sourceDir = strongDir;
        if ((NSInteger)sourceDir < 0 && prevSourceDir >= 0) {
            BOOL keep = NO;
            switch ((MCGamepadAction)prevSourceDir) {
                case MCGamepadActionRight: keep = (x > releaseDead); break;
                case MCGamepadActionLeft:  keep = (x < -releaseDead); break;
                case MCGamepadActionUp:    keep = (y > releaseDead); break;
                case MCGamepadActionDown:  keep = (y < -releaseDead); break;
                default: break;
            }
            if (keep) sourceDir = (MCGamepadAction)prevSourceDir;
        }

        if (isStick) {
            self.stickDir = (NSInteger)sourceDir;
        } else {
            self.dpadDir = (NSInteger)sourceDir;
        }

        NSInteger nextDir = (self.dpadDir >= 0) ? self.dpadDir : self.stickDir;
        if (nextDir < 0) {
            [self stopRepeatTimer];
            return;
        }
        if (self.heldDir != nextDir) {
            self.heldDir = nextDir;
            [self deliverActionToTopTargetOnMain:(MCGamepadAction)nextDir isDirectional:YES];
            [self startRepeatWithInitialDelay];
        }
    };
    if (NSThread.isMainThread) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

- (void)startRepeatWithInitialDelay {
    [self.repeatTimer invalidate];
    self.repeatTimer = nil;
    self.repeatPhaseActive = NO;

    NSInteger expectedDir = self.heldDir;
    if (expectedDir < 0) return;

    __weak typeof(self) weakSelf = self;
    self.repeatTimer = [NSTimer scheduledTimerWithTimeInterval:0.40 repeats:NO block:^(__unused NSTimer *t) {
        MCGamepadNavigator *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.suspended || strongSelf.heldDir != expectedDir || strongSelf.heldDir < 0) {
            return;
        }
        strongSelf.repeatPhaseActive = YES;
        [strongSelf deliverActionToTopTargetOnMain:(MCGamepadAction)expectedDir isDirectional:YES];
        strongSelf.repeatTimer = [NSTimer scheduledTimerWithTimeInterval:0.12 repeats:YES block:^(__unused NSTimer *rt) {
            MCGamepadNavigator *s = weakSelf;
            if (!s || s.suspended || s.heldDir != expectedDir || s.heldDir < 0) {
                [s stopRepeatTimer];
                return;
            }
            [s deliverActionToTopTargetOnMain:(MCGamepadAction)expectedDir isDirectional:YES];
        }];
    }];
}

- (void)stopRepeatTimer {
    self.heldDir = -1;
    self.dpadDir = -1;
    self.stickDir = -1;
    self.repeatPhaseActive = NO;
    [self.repeatTimer invalidate];
    self.repeatTimer = nil;
}

- (void)attachController:(GCController *)c {
    if (!c || self.suspended) return;
    c.handlerQueue = dispatch_get_main_queue();

    __weak typeof(self) weakSelf = self;
    __weak GCController *weakCtrl = c;
    GCExtendedGamepad *gp = c.extendedGamepad;
    if (gp) {
        gp.dpad.valueChangedHandler = ^(GCControllerDirectionPad *dpad, float xValue, float yValue) {
            (void)dpad;
            [weakSelf updateDirectionFromSource:NO x:xValue y:yValue];
        };
        gp.leftThumbstick.valueChangedHandler = ^(GCControllerDirectionPad *dpad, float xValue, float yValue) {
            (void)dpad;
            [weakSelf updateDirectionFromSource:YES x:xValue y:yValue];
        };

        void (^bindBtn)(GCControllerButtonInput *, MCGamepadAction) = ^(GCControllerButtonInput *btn, MCGamepadAction act) {
            if (!btn) return;
            btn.pressedChangedHandler = ^(GCControllerButtonInput *b, float val, BOOL pressed) {
                (void)b; (void)val;
                GCController *sc = weakCtrl;
                if (sc) [weakSelf handleController:sc buttonAction:act pressed:pressed];
            };
        };
        bindBtn(gp.buttonA, MCGamepadActionConfirm);
        bindBtn(gp.buttonB, MCGamepadActionBack);
        bindBtn(gp.buttonX, MCGamepadActionX);
        bindBtn(gp.buttonY, MCGamepadActionY);
        bindBtn(gp.leftShoulder, MCGamepadActionLB);
        bindBtn(gp.rightShoulder, MCGamepadActionRB);
        bindBtn(gp.buttonMenu, MCGamepadActionMenu);
        bindBtn(gp.buttonOptions, MCGamepadActionMenu);
        return;
    }

    GCMicroGamepad *mg = c.microGamepad;
    if (mg) {
        mg.dpad.valueChangedHandler = ^(GCControllerDirectionPad *dpad, float xValue, float yValue) {
            (void)dpad;
            [weakSelf updateDirectionFromSource:NO x:xValue y:yValue];
        };
        mg.buttonA.pressedChangedHandler = ^(GCControllerButtonInput *b, float val, BOOL pressed) {
            (void)b; (void)val;
            GCController *sc = weakCtrl;
            if (sc) [weakSelf handleController:sc buttonAction:MCGamepadActionConfirm pressed:pressed];
        };
        mg.buttonX.pressedChangedHandler = ^(GCControllerButtonInput *b, float val, BOOL pressed) {
            (void)b; (void)val;
            GCController *sc = weakCtrl;
            if (sc) [weakSelf handleController:sc buttonAction:MCGamepadActionBack pressed:pressed];
        };
        mg.buttonMenu.pressedChangedHandler = ^(GCControllerButtonInput *b, float val, BOOL pressed) {
            (void)b; (void)val;
            GCController *sc = weakCtrl;
            if (sc) [weakSelf handleController:sc buttonAction:MCGamepadActionMenu pressed:pressed];
        };
    }
}

+ (BOOL)mapKeyCode:(GCKeyCode)code toAction:(MCGamepadAction *)outAction {
    if (!outAction) return NO;
    if (code == GCKeyCodeUpArrow || code == GCKeyCodeKeyW)    { *outAction = MCGamepadActionUp; return YES; }
    if (code == GCKeyCodeDownArrow || code == GCKeyCodeKeyS)  { *outAction = MCGamepadActionDown; return YES; }
    if (code == GCKeyCodeLeftArrow || code == GCKeyCodeKeyA)  { *outAction = MCGamepadActionLeft; return YES; }
    if (code == GCKeyCodeRightArrow || code == GCKeyCodeKeyD) { *outAction = MCGamepadActionRight; return YES; }
    if (code == GCKeyCodeReturnOrEnter || code == GCKeyCodeKeypadEnter || code == GCKeyCodeSpacebar) {
        *outAction = MCGamepadActionConfirm; return YES;
    }
    if (code == GCKeyCodeEscape || code == GCKeyCodeDeleteOrBackspace) {
        *outAction = MCGamepadActionBack; return YES;
    }
    if (code == GCKeyCodeKeyM) { *outAction = MCGamepadActionMenu; return YES; }
    if (code == GCKeyCodeKeyX) { *outAction = MCGamepadActionX; return YES; }
    if (code == GCKeyCodeKeyY || code == GCKeyCodeKeyG) { *outAction = MCGamepadActionY; return YES; }
    if (code == GCKeyCodeTab)  { *outAction = MCGamepadActionLB; return YES; }
    if (code == GCKeyCodeKeyH) { *outAction = MCGamepadActionRB; return YES; }
    if (code == GCKeyCodeKeyL) { *outAction = MCGamepadActionShortcutLAN; return YES; }
    if (code == GCKeyCodeKeyC) { *outAction = MCGamepadActionShortcutCloud; return YES; }
    if (code == GCKeyCodeKeyI) { *outAction = MCGamepadActionShortcutImport; return YES; }
    return NO;
}

- (void)attachKeyboardIfPresent {
    GCKeyboard *kb = GCKeyboard.coalescedKeyboard;
    if (!kb || !kb.keyboardInput || self.suspended) return;
    __weak typeof(self) weakSelf = self;
    kb.keyboardInput.keyChangedHandler = ^(GCKeyboardInput *keyboard, GCControllerButtonInput *key, GCKeyCode keyCode, BOOL pressed) {
        (void)keyboard; (void)key;
        if (!pressed) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            MCGamepadNavigator *s = weakSelf;
            if (!s || s.suspended || [s isTextInputCurrentlyActive]) return;
            MCGamepadAction act = MCGamepadActionUp;
            if ([MCGamepadNavigator mapKeyCode:keyCode toAction:&act]) {
                BOOL isDir = (act >= MCGamepadActionUp && act <= MCGamepadActionRight);
                [s emitKeyboardActionOnMain:act allowRepeat:isDir];
            }
        });
    };
}

- (BOOL)handleUIKitPress:(UIPress *)press {
    if (self.suspended || [self isTextInputCurrentlyActive]) return NO;
    UIKey *key = press.key;
    if (!key) return NO;
    if (key.modifierFlags & UIKeyModifierCommand) return NO;
    MCGamepadAction act = MCGamepadActionUp;
    if ([MCGamepadNavigator mapKeyCode:(GCKeyCode)key.keyCode toAction:&act]) {
        BOOL isDir = (act >= MCGamepadActionUp && act <= MCGamepadActionRight);
        [self emitKeyboardActionOnMain:act allowRepeat:isDir];
        return YES;
    }
    return NO;
}

#if TARGET_OS_SIMULATOR
static GCController *gSimTestController = nil;

static void MCSimSendJSON(int fd, int status, NSDictionary *obj) {
    NSData *body = [NSJSONSerialization dataWithJSONObject:(obj ?: @{}) options:0 error:nil] ?: [NSData data];
    NSString *hdr = [NSString stringWithFormat:
        @"HTTP/1.1 %d OK\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
        status, (unsigned long)body.length];
    NSData *hd = [hdr dataUsingEncoding:NSUTF8StringEncoding];
    (void)send(fd, hd.bytes, hd.length, 0);
    if (body.length) (void)send(fd, body.bytes, body.length, 0);
}

static GCControllerButtonInput *MCSimResolveButton(GCExtendedGamepad *gp, NSString *name) {
    NSString *n = [name lowercaseString];
    if ([n isEqualToString:@"a"]) return gp.buttonA;
    if ([n isEqualToString:@"b"]) return gp.buttonB;
    if ([n isEqualToString:@"x"]) return gp.buttonX;
    if ([n isEqualToString:@"y"]) return gp.buttonY;
    if ([n isEqualToString:@"lb"] || [n isEqualToString:@"l1"]) return gp.leftShoulder;
    if ([n isEqualToString:@"rb"] || [n isEqualToString:@"r1"]) return gp.rightShoulder;
    if ([n isEqualToString:@"lt"] || [n isEqualToString:@"l2"]) return gp.leftTrigger;
    if ([n isEqualToString:@"rt"] || [n isEqualToString:@"r2"]) return gp.rightTrigger;
    if ([n isEqualToString:@"l3"] || [n isEqualToString:@"ls_click"]) return gp.leftThumbstickButton;
    if ([n isEqualToString:@"r3"] || [n isEqualToString:@"rs_click"]) return gp.rightThumbstickButton;
    if ([n isEqualToString:@"menu"] || [n isEqualToString:@"start"]) return gp.buttonMenu;
    if ([n isEqualToString:@"options"] || [n isEqualToString:@"select"]) return gp.buttonOptions;
    return nil;
}

- (NSDictionary *)buildSimulatorSnapshotOnMain {
    [self pruneTargets];
    id<MCGamepadNavTarget> topTarget = self.targetStack.lastObject.target;
    UIViewController *topVC = [self topmostPresentedViewController];
    NSDictionary *alertInfo = @{};
    if ([topVC isKindOfClass:UIAlertController.class]) {
        UIAlertController *ac = (UIAlertController *)topVC;
        NSMutableArray *acts = [NSMutableArray new];
        for (UIAlertAction *a in ac.actions) [acts addObject:(a.title ?: @"")];
        alertInfo = @{
            @"title": ac.title ?: @"",
            @"message": ac.message ?: @"",
            @"text_field_count": @(ac.textFields.count),
            @"actions": acts,
        };
    }
    NSDictionary *targetState = @{};
    if (topTarget && [topTarget respondsToSelector:@selector(debugGamepadFocusSnapshot)]) {
        targetState = [topTarget debugGamepadFocusSnapshot] ?: @{};
    }
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSDictionary *defaultsSnap = @{
        @"upscale": [ud stringForKey:@"MCUpscaleMode"] ?: @"auto",
        @"frame_cap": [ud stringForKey:@"MCFrameCap"] ?: @"auto",
        @"frame_gen": [ud stringForKey:@"MCFrameGenMode"] ?: @"off",
        @"sharpness": [ud stringForKey:@"MCSharpnessMode"] ?: @"medium",
        @"auto_hdr": [ud stringForKey:@"MCAutoHDRMode"] ?: @"pumbo",
        @"deband": [ud stringForKey:@"MCDebandMode"] ?: @"off",
        @"ext_mirror": [ud stringForKey:@"MCExternalMirrorMode"] ?: @"tv_only",
        @"spatial_audio": [ud stringForKey:@"MCSpatialAudioMode"] ?: @"off",
        @"head_tracking": @([ud boolForKey:@"MCHeadTrackingEnabled"]),
        @"temporal_passthrough": @([ud objectForKey:@"MCNativeMetalFXPassthrough"] ? [ud boolForKey:@"MCNativeMetalFXPassthrough"] : YES),
    };
    return @{
        @"ok": @YES,
        @"suspended": @(self.suspended),
        @"has_controller": @([self hasConnectedController]),
        @"hw_active": @([self isHardwareNavigationActive]),
        @"badge_text": [self statusBadgeText] ?: @"",
        @"action_count": @(self.dispatchedActionCount),
        @"last_action": @(self.lastDispatchedAction),
        @"held_dir": @(self.heldDir),
        @"repeat_active": @(self.repeatPhaseActive),
        @"stack_depth": @(self.targetStack.count),
        @"top_vc_class": topVC ? NSStringFromClass(topVC.class) : @"",
        @"nav_target_class": topTarget ? NSStringFromClass([(NSObject *)topTarget class]) : @"",
        @"alert_info": alertInfo,
        @"target_state": targetState,
        @"defaults": defaultsSnap,
        @"overlay_panel": (ShimOverlayDebugSnapshot ? (ShimOverlayDebugSnapshot() ?: @{}) : @{}),
    };
}

- (void)startSimulatorTestServerIfRequested {
    const char *portEnv = getenv("MC_SIM_GAMEPAD_PORT");
    if (!portEnv || !portEnv[0]) return;
    int port = atoi(portEnv);
    if (port <= 1024 || port > 65535) return;

    int sfd = socket(AF_INET, SOCK_STREAM, 0);
    if (sfd < 0) return;
    int yes = 1;
    setsockopt(sfd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(sfd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(sfd, 16) != 0) {
        close(sfd);
        return;
    }
    NSLog(@"MCGamepadNavigator simulator test bridge listening on 127.0.0.1:%d", port);

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        while (1) {
            int cfd = accept(sfd, NULL, NULL);
            if (cfd < 0) continue;
            struct timeval tv = { .tv_sec = 5, .tv_usec = 0 };
            setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

            NSMutableData *buf = [NSMutableData new];
            uint8_t chunk[4096];
            NSData *sep = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
            NSRange hdrEnd = NSMakeRange(NSNotFound, 0);
            while (buf.length < 32768) {
                ssize_t n = recv(cfd, chunk, sizeof(chunk), 0);
                if (n <= 0) break;
                [buf appendBytes:chunk length:(NSUInteger)n];
                hdrEnd = [buf rangeOfData:sep options:0 range:NSMakeRange(0, buf.length)];
                if (hdrEnd.location != NSNotFound) break;
            }
            if (hdrEnd.location == NSNotFound) { close(cfd); continue; }

            NSString *hdrStr = [[NSString alloc] initWithData:[buf subdataWithRange:NSMakeRange(0, hdrEnd.location)] encoding:NSUTF8StringEncoding] ?: @"";
            NSArray<NSString *> *lines = [hdrStr componentsSeparatedByString:@"\r\n"];
            NSArray<NSString *> *parts = [lines.firstObject componentsSeparatedByString:@" "];
            NSString *method = parts.count > 0 ? parts[0] : @"";
            NSString *path = parts.count > 1 ? parts[1] : @"";
            NSInteger cLen = 0;
            for (NSString *ln in lines) {
                if ([ln.lowercaseString hasPrefix:@"content-length:"]) {
                    cLen = [[ln substringFromIndex:15] integerValue];
                }
            }
            NSMutableData *bodyData = [[buf subdataWithRange:NSMakeRange(NSMaxRange(hdrEnd), buf.length - NSMaxRange(hdrEnd))] mutableCopy];
            while ((NSInteger)bodyData.length < cLen) {
                ssize_t n = recv(cfd, chunk, sizeof(chunk), 0);
                if (n <= 0) break;
                [bodyData appendBytes:chunk length:(NSUInteger)n];
            }
            NSDictionary *json = bodyData.length ? [NSJSONSerialization JSONObjectWithData:bodyData options:0 error:nil] : @{};
            if (![json isKindOfClass:NSDictionary.class]) json = @{};

            if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/sim/state"]) {
                __block NSDictionary *snap = nil;
                dispatch_sync(dispatch_get_main_queue(), ^{
                    snap = [weakSelf buildSimulatorSnapshotOnMain];
                });
                MCSimSendJSON(cfd, 200, snap);
            } else if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/sim/connect"]) {
                dispatch_sync(dispatch_get_main_queue(), ^{
                    if (!gSimTestController) {
                        gSimTestController = ShimCreateProgrammaticGCController(@"Nintendo Switch 2 Joy-Con 2", @"Switch 2 Controller", 0);
                    }
                    ShimSetProgrammaticGCControllerConnected(gSimTestController, YES);
                });
                MCSimSendJSON(cfd, 200, @{@"ok": @YES, @"connected": @YES});
            } else if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/sim/disconnect"]) {
                dispatch_sync(dispatch_get_main_queue(), ^{
                    if (gSimTestController) {
                        ShimSetProgrammaticGCControllerConnected(gSimTestController, NO);
                    }
                });
                MCSimSendJSON(cfd, 200, @{@"ok": @YES, @"connected": @NO});
            } else if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/sim/zero"]) {
                dispatch_sync(dispatch_get_main_queue(), ^{
                    if (gSimTestController) {
                        ShimZeroProgrammaticController(gSimTestController);
                    }
                });
                MCSimSendJSON(cfd, 200, @{@"ok": @YES});
            } else if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/sim/button"]) {
                NSString *btnName = [json[@"button"] isKindOfClass:NSString.class] ? json[@"button"] : @"";
                float val = [json[@"value"] respondsToSelector:@selector(floatValue)] ? [json[@"value"] floatValue] : 0.0f;
                __block BOOL found = NO;
                dispatch_sync(dispatch_get_main_queue(), ^{
                    if (!gSimTestController) {
                        gSimTestController = ShimCreateProgrammaticGCController(@"Nintendo Switch 2 Joy-Con 2", @"Switch 2 Controller", 0);
                        ShimSetProgrammaticGCControllerConnected(gSimTestController, YES);
                    }
                    GCControllerButtonInput *btn = MCSimResolveButton(gSimTestController.extendedGamepad, btnName);
                    if (btn) {
                        found = YES;
                        ShimDispatchProgrammaticButton(gSimTestController, btn, val);
                    }
                });
                MCSimSendJSON(cfd, found ? 200 : 400, @{@"ok": @(found), @"button": btnName, @"value": @(val)});
            } else if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/sim/pad"]) {
                NSString *padName = [json[@"pad"] isKindOfClass:NSString.class] ? [json[@"pad"] lowercaseString] : @"ls";
                float px = [json[@"x"] respondsToSelector:@selector(floatValue)] ? [json[@"x"] floatValue] : 0.0f;
                float py = [json[@"y"] respondsToSelector:@selector(floatValue)] ? [json[@"y"] floatValue] : 0.0f;
                dispatch_sync(dispatch_get_main_queue(), ^{
                    if (!gSimTestController) {
                        gSimTestController = ShimCreateProgrammaticGCController(@"Nintendo Switch 2 Joy-Con 2", @"Switch 2 Controller", 0);
                        ShimSetProgrammaticGCControllerConnected(gSimTestController, YES);
                    }
                    GCExtendedGamepad *gp = gSimTestController.extendedGamepad;
                    GCControllerDirectionPad *pad = [padName isEqualToString:@"dpad"] ? gp.dpad
                        : ([padName isEqualToString:@"rs"] ? gp.rightThumbstick : gp.leftThumbstick);
                    ShimDispatchProgrammaticPad(gSimTestController, pad, px, py);
                });
                MCSimSendJSON(cfd, 200, @{@"ok": @YES, @"pad": padName, @"x": @(px), @"y": @(py)});
            } else if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/sim/overlay"]) {
                BOOL attach = [json[@"attach"] boolValue];
                __block NSDictionary *ovSnap = @{};
                dispatch_sync(dispatch_get_main_queue(), ^{
                    if (attach) {
                        UIView *hostView = [weakSelf topmostPresentedViewController].view;
                        if (hostView && ShimPreviewOverlayInView) {
                            ShimPreviewOverlayInView(hostView);
                        }
                        [weakSelf suspendForGameLaunch];
                    } else {
                        if (ShimDetachOverlayPreview) {
                            ShimDetachOverlayPreview();
                        }
                        [weakSelf start];
                    }
                    if (ShimOverlayDebugSnapshot) {
                        ovSnap = ShimOverlayDebugSnapshot() ?: @{};
                    }
                });
                MCSimSendJSON(cfd, 200, @{@"ok": @YES, @"attached": @(attach), @"overlay_panel": ovSnap});
            } else {
                MCSimSendJSON(cfd, 404, @{@"ok": @NO, @"error": @"unknown route"});
            }
            close(cfd);
        }
    });
}
#endif

@end
