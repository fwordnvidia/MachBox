#import "gamepad_nav.h"
#import "mc_i18n.h"
#import <GameController/GameController.h>
#import <QuartzCore/QuartzCore.h>

NSString *const MCInputDeviceStateDidChangeNotification = @"MCInputDeviceStateDidChangeNotification";

@interface MCGamepadWeakBox : NSObject
@property (nonatomic, weak) id<MCGamepadNavTarget> target;
@end
@implementation MCGamepadWeakBox
@end

@interface MCGamepadNavigator ()
@property (nonatomic, strong) NSMutableArray<MCGamepadWeakBox *> *targetStack;
@property (nonatomic) BOOL started;
@property (nonatomic) BOOL suspended;
@property (nonatomic) BOOL usedHardwareInput;
@property (nonatomic, strong) NSTimer *repeatTimer;
@property (nonatomic) NSInteger heldDir; // -1=none, otherwise MCGamepadActionUp..Right
@property (nonatomic) NSUInteger repeatTicks;
@property (nonatomic) NSInteger lastEmittedAction;
@property (nonatomic) CFTimeInterval lastEmittedTime;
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
        _heldDir = -1;
        _lastEmittedAction = -1;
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
    }
    for (GCController *c in GCController.controllers) {
        [self attachController:c];
    }
    [self attachKeyboardIfPresent];
    [GCController startWirelessControllerDiscoveryWithCompletionHandler:nil];
    [self notifyInputStateChanged];
}

- (void)suspendForGameLaunch {
    if (self.suspended) return;
    self.suspended = YES;
    [self stopRepeatTimer];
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
    (void)n;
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
    [self pruneTargets];
    for (MCGamepadWeakBox *b in self.targetStack) {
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

- (UIView *)findFirstResponderInView:(UIView *)v {
    if (v.isFirstResponder) return v;
    for (UIView *sub in v.subviews) {
        UIView *r = [self findFirstResponderInView:sub];
        if (r) return r;
    }
    return nil;
}

- (void)emitActionOnMain:(MCGamepadAction)action allowRepeat:(BOOL)allowRepeat {
    if (self.suspended) return;
    CFTimeInterval now = CACurrentMediaTime();
    // Deduplicate dual GCKeyboard + UIPress delivery for the same keydown within 35ms.
    if (!allowRepeat && self.lastEmittedAction == (NSInteger)action && (now - self.lastEmittedTime) < 0.035) {
        return;
    }
    self.lastEmittedAction = (NSInteger)action;
    self.lastEmittedTime = now;

    if (!self.usedHardwareInput) {
        self.usedHardwareInput = YES;
        [NSNotificationCenter.defaultCenter postNotificationName:MCInputDeviceStateDidChangeNotification object:nil];
    }
    [self pruneTargets];
    id<MCGamepadNavTarget> top = self.targetStack.lastObject.target;
    if (top && [top respondsToSelector:@selector(handleGamepadAction:)]) {
        [top handleGamepadAction:action];
    }
}

- (void)emitAction:(MCGamepadAction)action {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self emitActionOnMain:action allowRepeat:NO];
    });
}

- (void)updateDirectionFromX:(float)x y:(float)y {
    MCGamepadAction nextDir = (MCGamepadAction)-1;
    const float dead = 0.50f;
    if (fabsf(x) > fabsf(y)) {
        if (x > dead) nextDir = MCGamepadActionRight;
        else if (x < -dead) nextDir = MCGamepadActionLeft;
    } else {
        if (y > dead) nextDir = MCGamepadActionUp;
        else if (y < -dead) nextDir = MCGamepadActionDown;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.suspended) return;
        if ((NSInteger)nextDir < 0) {
            [self stopRepeatTimer];
            return;
        }
        if (self.heldDir != (NSInteger)nextDir) {
            self.heldDir = (NSInteger)nextDir;
            self.repeatTicks = 0;
            [self emitActionOnMain:nextDir allowRepeat:YES];
            [self ensureRepeatTimer];
        }
    });
}

- (void)ensureRepeatTimer {
    if (self.repeatTimer) return;
    __weak typeof(self) weakSelf = self;
    self.repeatTimer = [NSTimer scheduledTimerWithTimeInterval:0.06 repeats:YES block:^(__unused NSTimer *t) {
        MCGamepadNavigator *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.suspended || strongSelf.heldDir < 0) {
            [strongSelf stopRepeatTimer];
            return;
        }
        strongSelf.repeatTicks++;
        if (strongSelf.repeatTicks >= 6 && (strongSelf.repeatTicks % 2) == 0) {
            [strongSelf emitActionOnMain:(MCGamepadAction)strongSelf.heldDir allowRepeat:YES];
        }
    }];
}

- (void)stopRepeatTimer {
    self.heldDir = -1;
    self.repeatTicks = 0;
    [self.repeatTimer invalidate];
    self.repeatTimer = nil;
}

- (void)attachController:(GCController *)c {
    if (!c || self.suspended) return;
    c.handlerQueue = dispatch_get_main_queue();

    __weak typeof(self) weakSelf = self;
    GCExtendedGamepad *gp = c.extendedGamepad;
    if (gp) {
        gp.dpad.valueChangedHandler = ^(GCControllerDirectionPad *dpad, float xValue, float yValue) {
            (void)dpad;
            [weakSelf updateDirectionFromX:xValue y:yValue];
        };
        gp.leftThumbstick.valueChangedHandler = ^(GCControllerDirectionPad *dpad, float xValue, float yValue) {
            (void)dpad;
            [weakSelf updateDirectionFromX:xValue y:yValue];
        };

        void (^bindBtn)(GCControllerButtonInput *, MCGamepadAction) = ^(GCControllerButtonInput *btn, MCGamepadAction act) {
            if (!btn) return;
            btn.pressedChangedHandler = ^(GCControllerButtonInput *b, float val, BOOL pressed) {
                (void)b; (void)val;
                if (pressed) [weakSelf emitActionOnMain:act allowRepeat:NO];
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
            [weakSelf updateDirectionFromX:xValue y:yValue];
        };
        mg.buttonA.pressedChangedHandler = ^(GCControllerButtonInput *b, float val, BOOL pressed) {
            (void)b; (void)val;
            if (pressed) [weakSelf emitActionOnMain:MCGamepadActionConfirm allowRepeat:NO];
        };
        mg.buttonX.pressedChangedHandler = ^(GCControllerButtonInput *b, float val, BOOL pressed) {
            (void)b; (void)val;
            if (pressed) [weakSelf emitActionOnMain:MCGamepadActionBack allowRepeat:NO];
        };
        mg.buttonMenu.pressedChangedHandler = ^(GCControllerButtonInput *b, float val, BOOL pressed) {
            (void)b; (void)val;
            if (pressed) [weakSelf emitActionOnMain:MCGamepadActionMenu allowRepeat:NO];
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
                [s emitActionOnMain:act allowRepeat:YES];
            }
        });
    };
}

- (BOOL)handleUIKitPress:(UIPress *)press {
    if (self.suspended || [self isTextInputCurrentlyActive]) return NO;
    UIKey *key = press.key;
    if (!key) return NO;
    // Allow system Cmd+... shortcuts except our handled UI keys without Command modifier
    if (key.modifierFlags & UIKeyModifierCommand) return NO;
    MCGamepadAction act = MCGamepadActionUp;
    if ([MCGamepadNavigator mapKeyCode:(GCKeyCode)key.keyCode toAction:&act]) {
        [self emitActionOnMain:act allowRepeat:YES];
        return YES;
    }
    return NO;
}

@end
