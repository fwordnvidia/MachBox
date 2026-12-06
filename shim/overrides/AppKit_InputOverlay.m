// Floating mobile input overlay: custom multi-touch virtual gamepad (Xbox / PlayStation / Switch
// with L1/L2/R1/R2/L3/R3/Menu/Options + dual sticks + D-pad) backed by GCController,
// plus compact KB/Mouse bar and live layout switcher.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import <objc/runtime.h>
#include <math.h>
#include <string.h>
#include "HapticsCore.h"

extern UIViewController *ShimGetRootVC(void);
extern void ShimSetRightClickMode(BOOL on);
extern BOOL ShimGetRightClickMode(void);
extern void ShimSetStickyModifiers(NSUInteger mask);
extern NSUInteger ShimGetStickyModifiers(void);
extern void ShimInjectKey(unsigned short keyCode, NSString *chars, BOOL down);
extern void ShimIMLSummary(char *buf, size_t n) __attribute__((weak_import));
extern BOOL ShimPerfHUDIsEnabled(void);
extern void ShimPerfHUDToggle(void);
extern void ShimPerfHUDAttachToContainer(UIView *container);
extern id ShimHapticsCreateVirtualDeviceHaptics(void);
extern void ShimHapticsPlayButtonPress(int buttonKind, float value);

typedef NS_ENUM(NSInteger, ShimPadLayoutKind) {
    ShimPadLayoutXbox = 0,
    ShimPadLayoutPS = 1,
    ShimPadLayoutSwitch = 2,
};

static NSString *const kShimPadLayoutKey = @"MCVirtualPadLayout";
static NSString *const kShimPadLayoutNotif = @"SHIMVirtualPadLayoutChangedNotification";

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
NSString *ShimVirtualPadGetLayout(void) {
    const char *env = getenv("SHIM_VIRTUAL_PAD");
    if (env && env[0]) {
        return ShimPadLayoutKeyName(ShimParsePadLayout(@(env)));
    }
    NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:kShimPadLayoutKey];
    return ShimPadLayoutKeyName(ShimParsePadLayout(saved.length ? saved : @"xbox"));
}

__attribute__((visibility("default")))
void ShimVirtualPadSetLayout(NSString *layout) {
    NSString *canon = ShimPadLayoutKeyName(ShimParsePadLayout(layout));
    [NSUserDefaults.standardUserDefaults setObject:canon forKey:kShimPadLayoutKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    [NSNotificationCenter.defaultCenter postNotificationName:kShimPadLayoutNotif object:canon];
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
static IMP gOrigGCControllers = NULL;
static IMP gOrigGCCurrent = NULL;
static IMP gOrigGCVendorName = NULL;
static IMP gOrigGCProductCategory = NULL;
static IMP gOrigGCHaptics = NULL;

static NSArray<GCController *> *ShimGCControllers(Class self, SEL _cmd) {
    NSArray<GCController *> *orig = gOrigGCControllers
        ? ((NSArray<GCController *> *(*)(Class, SEL))gOrigGCControllers)(self, _cmd)
        : @[];
    if (gVirtualGC && gVirtualConnected) {
        if (!orig) return @[gVirtualGC];
        if (![orig containsObject:gVirtualGC]) {
            return [orig arrayByAddingObject:gVirtualGC];
        }
    }
    return orig ?: @[];
}

static GCController *ShimGCCurrent(Class self, SEL _cmd) {
    GCController *orig = gOrigGCCurrent
        ? ((GCController *(*)(Class, SEL))gOrigGCCurrent)(self, _cmd)
        : nil;
    if (orig) return orig;
    return (gVirtualGC && gVirtualConnected) ? gVirtualGC : nil;
}

static NSString *ShimGCVendorName(id self, SEL _cmd) {
    if (self == gVirtualGC) {
        if (gVirtualProfileLayout == ShimPadLayoutPS) return @"DualSense Wireless Controller";
        if (gVirtualProfileLayout == ShimPadLayoutSwitch) return @"Pro Controller";
        return @"Xbox Wireless Controller";
    }
    return gOrigGCVendorName ? ((NSString *(*)(id, SEL))gOrigGCVendorName)(self, _cmd) : nil;
}

static NSString *ShimGCProductCategory(id self, SEL _cmd) {
    if (self == gVirtualGC) {
        if (gVirtualProfileLayout == ShimPadLayoutPS) return @"DualSense";
        if (gVirtualProfileLayout == ShimPadLayoutSwitch) return @"Nintendo Switch Pro Controller";
        return @"Xbox One";
    }
    return gOrigGCProductCategory ? ((NSString *(*)(id, SEL))gOrigGCProductCategory)(self, _cmd) : nil;
}

static GCDeviceHaptics *ShimGCHaptics(id self, SEL _cmd) {
    if (self == gVirtualGC) {
        id vh = ShimHapticsCreateVirtualDeviceHaptics();
        if (vh) return (GCDeviceHaptics *)vh;
    }
    return gOrigGCHaptics ? ((GCDeviceHaptics *(*)(id, SEL))gOrigGCHaptics)(self, _cmd) : nil;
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

static void ShimDispatchVirtualButton(GCControllerButtonInput *btn, float value) {
    if (!gVirtualGC || !gVirtualConnected || !btn) return;
    GCExtendedGamepad *gp = gVirtualGC.extendedGamepad;
    BOOL wasPressed = btn.isPressed;
    [btn setValue:value];
    BOOL nowPressed = btn.isPressed;
    if (btn.valueChangedHandler) btn.valueChangedHandler(btn, value, nowPressed);
    if (btn.pressedChangedHandler && (nowPressed != wasPressed)) {
        btn.pressedChangedHandler(btn, value, nowPressed);
    }
    if (gp && gp.valueChangedHandler) gp.valueChangedHandler(gp, btn);
}

static void ShimDispatchVirtualPad(GCControllerDirectionPad *pad, float x, float y) {
    if (!gVirtualGC || !gVirtualConnected || !pad) return;
    GCExtendedGamepad *gp = gVirtualGC.extendedGamepad;
    [pad setValueForXAxis:x yAxis:y];
    if (pad.valueChangedHandler) pad.valueChangedHandler(pad, x, y);
    if (gp && gp.valueChangedHandler) gp.valueChangedHandler(gp, pad);
}

static void ShimConnectVirtualGC(ShimPadLayoutKind kind) {
    ShimEnsureGCControllerHooks();
    if (!gVirtualGC) {
        gVirtualGC = [GCController controllerWithExtendedGamepad];
        gVirtualGC.handlerQueue = dispatch_get_main_queue();
    }
    if (gVirtualConnected && gVirtualProfileLayout == kind) return;
    if (gVirtualConnected) {
        gVirtualConnected = NO;
        [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidDisconnectNotification object:gVirtualGC];
    }
    gVirtualProfileLayout = kind;
    gVirtualConnected = YES;
    [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidConnectNotification object:gVirtualGC];
    [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidBecomeCurrentNotification object:gVirtualGC];
}

static void ShimDisconnectVirtualGC(void) {
    if (!gVirtualGC || !gVirtualConnected) return;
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
        if (gp.leftThumbstickButton) ShimDispatchVirtualButton(gp.leftThumbstickButton, 0.0f);
        if (gp.rightThumbstickButton) ShimDispatchVirtualButton(gp.rightThumbstickButton, 0.0f);
        if (gp.buttonOptions) ShimDispatchVirtualButton(gp.buttonOptions, 0.0f);
    }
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

@interface ShimVirtualButtonView : UIView
@property (nonatomic) ShimPadControlID controlID;
@property (nonatomic, strong) UILabel *label;
@property (nonatomic, strong) UIColor *accentColor;
@property (nonatomic) BOOL isCircular;
@property (nonatomic) BOOL isDown;
@property (nonatomic, strong) UITouch *trackedTouch;
@end

@implementation ShimVirtualButtonView
- (instancetype)initWithControlID:(ShimPadControlID)cid circular:(BOOL)circular {
    if ((self = [super initWithFrame:CGRectZero])) {
        _controlID = cid;
        _isCircular = circular;
        _accentColor = [UIColor colorWithRed:0.24 green:0.86 blue:0.82 alpha:1.0];
        self.multipleTouchEnabled = NO;
        self.exclusiveTouch = NO;
        self.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.62];
        self.layer.borderWidth = 1.2;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
        _label = [UILabel new];
        _label.translatesAutoresizingMaskIntoConstraints = NO;
        _label.textAlignment = NSTextAlignmentCenter;
        _label.textColor = [UIColor colorWithWhite:0.96 alpha:0.95];
        _label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
        _label.adjustsFontSizeToFitWidth = YES;
        _label.minimumScaleFactor = 0.7;
        [self addSubview:_label];
        [NSLayoutConstraint activateConstraints:@[
            [_label.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [_label.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_label.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.leadingAnchor constant:3],
            [_label.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-3],
        ]];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    self.layer.cornerRadius = self.isCircular ? MIN(self.bounds.size.width, self.bounds.size.height) * 0.5 : 10.0;
}
- (void)setPressedState:(BOOL)down {
    if (_isDown == down) return;
    _isDown = down;
    UIColor *ac = self.accentColor ?: [UIColor colorWithRed:0.24 green:0.86 blue:0.82 alpha:1.0];
    self.backgroundColor = down ? [ac colorWithAlphaComponent:0.55] : [UIColor colorWithWhite:0.08 alpha:0.62];
    self.layer.borderColor = down ? ac.CGColor : [ac colorWithAlphaComponent:0.42].CGColor;
    self.transform = down ? CGAffineTransformMakeScale(0.93, 0.93) : CGAffineTransformIdentity;
    if (down) ShimPadHapticForControl(self.controlID);
    GCControllerButtonInput *btn = ShimResolveButton(gVirtualGC.extendedGamepad, self.controlID);
    ShimDispatchVirtualButton(btn, down ? 1.0f : 0.0f);
}
- (void)setAccentColor:(UIColor *)accentColor {
    _accentColor = accentColor;
    if (!_isDown) {
        self.layer.borderColor = [accentColor colorWithAlphaComponent:0.42].CGColor;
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
@property (nonatomic, strong) UIView *knob;
@property (nonatomic, strong) UILabel *tagLabel;
@property (nonatomic, strong) UITouch *trackedTouch;
@property (nonatomic) CGPoint offset;
@end

@implementation ShimVirtualStickView
- (instancetype)initWithRightStick:(BOOL)rightStick {
    if ((self = [super initWithFrame:CGRectZero])) {
        _isRightStick = rightStick;
        self.backgroundColor = [UIColor colorWithWhite:0.07 alpha:0.46];
        self.layer.borderWidth = 1.25;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;

        _tagLabel = [UILabel new];
        _tagLabel.text = rightStick ? @"R" : @"L";
        _tagLabel.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightBold];
        _tagLabel.textColor = [UIColor colorWithWhite:0.75 alpha:0.50];
        _tagLabel.textAlignment = NSTextAlignmentCenter;
        _tagLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:_tagLabel];

        _knob = [UIView new];
        _knob.backgroundColor = [UIColor colorWithWhite:0.86 alpha:0.38];
        _knob.layer.borderWidth = 1.2;
        _knob.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.55].CGColor;
        _knob.userInteractionEnabled = NO;
        [self addSubview:_knob];

        [NSLayoutConstraint activateConstraints:@[
            [_tagLabel.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [_tagLabel.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-5],
        ]];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    self.layer.cornerRadius = w * 0.5;
    CGFloat kw = round(w * 0.44);
    _knob.frame = CGRectMake((w - kw) * 0.5 + self.offset.x, (w - kw) * 0.5 + self.offset.y, kw, kw);
    _knob.layer.cornerRadius = kw * 0.5;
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
- (void)resetStick {
    self.trackedTouch = nil;
    self.offset = CGPointZero;
    _knob.backgroundColor = [UIColor colorWithWhite:0.86 alpha:0.38];
    [self setNeedsLayout];
    GCExtendedGamepad *gp = gVirtualGC.extendedGamepad;
    ShimDispatchVirtualPad(self.isRightStick ? gp.rightThumbstick : gp.leftThumbstick, 0.0f, 0.0f);
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (!self.trackedTouch) {
        self.trackedTouch = touches.anyObject;
        _knob.backgroundColor = [UIColor colorWithRed:0.26 green:0.88 blue:0.84 alpha:0.65];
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
@property (nonatomic, strong) UILabel *upLbl;
@property (nonatomic, strong) UILabel *downLbl;
@property (nonatomic, strong) UILabel *leftLbl;
@property (nonatomic, strong) UILabel *rightLbl;
@property (nonatomic, strong) UITouch *trackedTouch;
@property (nonatomic) float lastX;
@property (nonatomic) float lastY;
@end

@implementation ShimVirtualDPadView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor colorWithWhite:0.07 alpha:0.54];
        self.layer.borderWidth = 1.2;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;
        _upLbl = [self makeArrow:@"▲"];
        _downLbl = [self makeArrow:@"▼"];
        _leftLbl = [self makeArrow:@"◀"];
        _rightLbl = [self makeArrow:@"▶"];
        [self addSubview:_upLbl];
        [self addSubview:_downLbl];
        [self addSubview:_leftLbl];
        [self addSubview:_rightLbl];
        [NSLayoutConstraint activateConstraints:@[
            [_upLbl.topAnchor constraintEqualToAnchor:self.topAnchor constant:4],
            [_upLbl.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [_downLbl.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-4],
            [_downLbl.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [_leftLbl.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:6],
            [_leftLbl.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_rightLbl.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-6],
            [_rightLbl.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        ]];
    }
    return self;
}
- (UILabel *)makeArrow:(NSString *)txt {
    UILabel *l = [UILabel new];
    l.translatesAutoresizingMaskIntoConstraints = NO;
    l.text = txt;
    l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
    l.textColor = [UIColor colorWithWhite:0.86 alpha:0.75];
    return l;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    self.layer.cornerRadius = MIN(self.bounds.size.width, self.bounds.size.height) * 0.5;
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
        UIColor *hi = [UIColor colorWithRed:0.26 green:0.88 blue:0.84 alpha:1.0];
        UIColor *dim = [UIColor colorWithWhite:0.86 alpha:0.75];
        _upLbl.textColor = (ny > 0) ? hi : dim;
        _downLbl.textColor = (ny < 0) ? hi : dim;
        _leftLbl.textColor = (nx < 0) ? hi : dim;
        _rightLbl.textColor = (nx > 0) ? hi : dim;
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
        UIColor *dim = [UIColor colorWithWhite:0.86 alpha:0.75];
        _upLbl.textColor = dim; _downLbl.textColor = dim;
        _leftLbl.textColor = dim; _rightLbl.textColor = dim;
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
@end

@implementation ShimVirtualPadView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.multipleTouchEnabled = YES;
        self.backgroundColor = UIColor.clearColor;
        _ltBtn = [[ShimVirtualButtonView alloc] initWithControlID:ShimPadCtrlL2 circular:NO];
        _lbBtn = [[ShimVirtualButtonView alloc] initWithControlID:ShimPadCtrlL1 circular:NO];
        _l3Btn = [[ShimVirtualButtonView alloc] initWithControlID:ShimPadCtrlL3 circular:NO];
        _r3Btn = [[ShimVirtualButtonView alloc] initWithControlID:ShimPadCtrlR3 circular:NO];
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
        [self applyLayoutKind:ShimParsePadLayout(ShimVirtualPadGetLayout())];
    }
    return self;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return (hit == self) ? nil : hit;
}

- (void)applyLayoutKind:(ShimPadLayoutKind)kind {
    UIColor *teal = [UIColor colorWithRed:0.24 green:0.86 blue:0.82 alpha:1.0];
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
    CGFloat safeL = ins.left + 8.0;
    CGFloat safeR = W - ins.right - 8.0;
    CGFloat safeB = H - MAX(ins.bottom, 6.0) - 6.0;
    BOOL compact = (W < 980.0 || H < 500.0);

    CGFloat trigW = compact ? 56.0 : 72.0;
    CGFloat trigH = compact ? 34.0 : 40.0;
    CGFloat l3W   = compact ? 38.0 : 46.0;
    CGFloat lsSz  = compact ? 98.0 : 124.0;
    CGFloat dpSz  = compact ? 86.0 : 110.0;
    CGFloat rsSz  = compact ? 86.0 : 108.0;
    CGFloat btnSz = compact ? 42.0 : 52.0;
    CGFloat diaSz = compact ? 124.0 : 154.0;

    // Left shoulders/triggers (well below top-left PerfHUD)
    CGFloat shY = safeB - (compact ? 202.0 : 254.0);
    _ltBtn.frame = CGRectMake(safeL, shY, trigW, trigH);
    _lbBtn.frame = CGRectMake(safeL + trigW + 6.0, shY, trigW, trigH);
    _l3Btn.frame = CGRectMake(safeL + (trigW + 6.0) * 2.0, shY + 2.0, l3W, trigH - 4.0);

    // Bottom-left Left Stick + D-Pad
    _leftStick.frame = CGRectMake(safeL + 2.0, safeB - lsSz - (compact ? 42.0 : 56.0), lsSz, lsSz);
    _dpad.frame = CGRectMake(safeL + lsSz + 8.0, safeB - dpSz - 2.0, dpSz, dpSz);

    // Right shoulders/triggers
    CGFloat rtX = safeR - trigW;
    CGFloat rbX = rtX - 6.0 - trigW;
    CGFloat r3X = rbX - 6.0 - l3W;
    _rtBtn.frame = CGRectMake(rtX, shY, trigW, trigH);
    _rbBtn.frame = CGRectMake(rbX, shY, trigW, trigH);
    _r3Btn.frame = CGRectMake(r3X, shY + 2.0, l3W, trigH - 4.0);

    // Bottom-right ABXY diamond + Right Stick
    CGFloat diaX = safeR - diaSz - 2.0;
    CGFloat diaY = safeB - diaSz - (compact ? 28.0 : 38.0);
    CGFloat halfD = (diaSz - btnSz) * 0.5;
    _btnY.frame = CGRectMake(diaX + halfD, diaY, btnSz, btnSz);
    _btnA.frame = CGRectMake(diaX + halfD, diaY + diaSz - btnSz, btnSz, btnSz);
    _btnX.frame = CGRectMake(diaX, diaY + halfD, btnSz, btnSz);
    _btnB.frame = CGRectMake(diaX + diaSz - btnSz, diaY + halfD, btnSz, btnSz);

    _rightStick.frame = CGRectMake(diaX - rsSz - 8.0, safeB - rsSz - 2.0, rsSz, rsSz);

    // Bottom-center Options / Menu
    CGFloat sysW = compact ? 58.0 : 72.0;
    CGFloat sysH = compact ? 28.0 : 32.0;
    CGFloat midX = (safeL + safeR) * 0.5;
    CGFloat sysY = safeB - sysH;
    _optBtn.frame  = CGRectMake(midX - sysW - 6.0, sysY, sysW, sysH);
    _menuBtn.frame = CGRectMake(midX + 6.0, sysY, sysW, sysH);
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
@end
@implementation ShimSoftKeyField
- (void)insertText:(NSString *)text {
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar ch = [text characterAtIndex:i];
        NSString *s = [text substringWithRange:NSMakeRange(i, 1)];
        unsigned short code = ShimAsciiToKeyCode(ch);
        ShimInjectKey(code, s, YES);
        ShimInjectKey(code, s, NO);
    }
}
- (void)deleteBackward {
    ShimInjectKey(51, @"\x7f", YES);
    ShimInjectKey(51, @"\x7f", NO);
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
@end

@implementation ShimInputOverlayController

+ (instancetype)shared {
    static ShimInputOverlayController *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [ShimInputOverlayController new]; });
    return inst;
}

- (UIButton *)makeChip:(NSString *)title action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = title;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(5, 9, 5, 9);
    cfg.baseForegroundColor = UIColor.whiteColor;
    cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *inAttrs) {
        NSMutableDictionary *m = [inAttrs mutableCopy];
        m[NSFontAttributeName] = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightSemibold];
        return m;
    };
    b.configuration = cfg;
    b.backgroundColor = [UIColor colorWithWhite:0.16 alpha:0.88];
    b.layer.cornerRadius = 8;
    b.layer.borderWidth = 1;
    b.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    if (sel) [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (UIButton *)makeHoldKey:(NSString *)title tag:(NSInteger)keyCode {
    UIButton *b = [self makeChip:title action:nil];
    b.tag = keyCode;
    [b addTarget:self action:@selector(keyDown:) forControlEvents:UIControlEventTouchDown];
    [b addTarget:self action:@selector(keyUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    return b;
}

- (void)attachIfReady {
    UIViewController *root = ShimGetRootVC();
    if (!root || !root.view) return;
    if (self.container && self.container.superview == root.view) {
        [root.view bringSubviewToFront:self.container];
        ShimPerfHUDAttachToContainer(self.container);
        [self refreshPerfButtons];
        [self refreshPadLayoutButtons];
        return;
    }

    ShimOverlayContainerView *c = [[ShimOverlayContainerView alloc] initWithFrame:root.view.bounds];
    c.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    c.backgroundColor = UIColor.clearColor;
    [root.view addSubview:c];
    self.container = c;

    // Virtual Gamepad overlay (hidden until Pad: On or SHIM_VIRTUAL_PAD env)
    ShimVirtualPadView *pv = [[ShimVirtualPadView alloc] initWithFrame:c.bounds];
    pv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    pv.hidden = YES;
    [c addSubview:pv];
    self.padView = pv;

    // Collapsed pill buttons (top-right inside safe area: 📊 HUD toggle + 🎮 input menu)
    UIButton *pill = [UIButton buttonWithType:UIButtonTypeSystem];
    [pill setTitle:@"🎮" forState:UIControlStateNormal];
    pill.titleLabel.font = [UIFont systemFontOfSize:17];
    pill.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.78];
    pill.layer.cornerRadius = 17;
    pill.layer.borderWidth = 1;
    pill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    pill.translatesAutoresizingMaskIntoConstraints = NO;
    [pill addTarget:self action:@selector(togglePanel) forControlEvents:UIControlEventTouchUpInside];
    [c addSubview:pill];
    self.pillButton = pill;

    UIButton *perfPill = [UIButton buttonWithType:UIButtonTypeSystem];
    [perfPill setTitle:@"📊" forState:UIControlStateNormal];
    perfPill.titleLabel.font = [UIFont systemFontOfSize:15];
    perfPill.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.78];
    perfPill.layer.cornerRadius = 17;
    perfPill.layer.borderWidth = 1;
    perfPill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    perfPill.translatesAutoresizingMaskIntoConstraints = NO;
    [perfPill addTarget:self action:@selector(togglePerfHud) forControlEvents:UIControlEventTouchUpInside];
    [c addSubview:perfPill];
    self.perfPillButton = perfPill;

    // Expanded panel
    UIView *panel = [UIView new];
    panel.backgroundColor = [UIColor colorWithWhite:0.07 alpha:0.90];
    panel.layer.cornerRadius = 12;
    panel.layer.borderWidth = 1;
    panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.2].CGColor;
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
    layoutLbl.textColor = [UIColor colorWithWhite:0.76 alpha:1.0];
    self.xboxBtn = [self makeChip:@"Xbox" action:@selector(selectXboxLayout)];
    self.psBtn = [self makeChip:@"PS" action:@selector(selectPSLayout)];
    self.nsBtn = [self makeChip:@"Switch" action:@selector(selectSwitchLayout)];
    UIStackView *layoutRow = [[UIStackView alloc] initWithArrangedSubviews:@[layoutLbl, self.xboxBtn, self.psBtn, self.nsBtn]];
    layoutRow.axis = UILayoutConstraintAxisHorizontal;
    layoutRow.alignment = UIStackViewAlignmentCenter;
    layoutRow.spacing = 6;

    UILabel *status = [UILabel new];
    status.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightRegular];
    status.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    char sum[192] = "IML:unknown";
    if (ShimIMLSummary) ShimIMLSummary(sum, sizeof(sum));
    status.text = @(sum);
    self.statusLabel = status;

    UIStackView *col = [[UIStackView alloc] initWithArrangedSubviews:@[row, layoutRow, status]];
    col.axis = UILayoutConstraintAxisVertical;
    col.spacing = 6;
    col.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:col];

    // Strategy KB/Mouse bottom bar
    UIView *bar = [UIView new];
    bar.backgroundColor = [UIColor colorWithWhite:0.07 alpha:0.82];
    bar.layer.cornerRadius = 12;
    bar.layer.borderWidth = 1;
    bar.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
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
    self.kbdBtn = [self makeChip:@"⌨️" action:@selector(toggleSoftKbd)];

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
    [c addSubview:tf];
    self.softKeyField = tf;

    UILayoutGuide *safe = c.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [pill.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [pill.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-10],
        [pill.widthAnchor constraintEqualToConstant:34],
        [pill.heightAnchor constraintEqualToConstant:34],

        [perfPill.centerYAnchor constraintEqualToAnchor:pill.centerYAnchor],
        [perfPill.trailingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:-8],
        [perfPill.widthAnchor constraintEqualToConstant:34],
        [perfPill.heightAnchor constraintEqualToConstant:34],

        [panel.topAnchor constraintEqualToAnchor:pill.bottomAnchor constant:6],
        [panel.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor],
        [col.topAnchor constraintEqualToAnchor:panel.topAnchor constant:8],
        [col.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor constant:-8],
        [col.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:10],
        [col.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-10],

        [bar.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-10],
        [bar.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [barRow.topAnchor constraintEqualToAnchor:bar.topAnchor constant:6],
        [barRow.bottomAnchor constraintEqualToAnchor:bar.bottomAnchor constant:-6],
        [barRow.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor constant:8],
        [barRow.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:-8],
    ]];

    ShimPerfHUDAttachToContainer(c);
    [self refreshPerfButtons];
    [self refreshPadLayoutButtons];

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
    }

    const char *padEnv = getenv("SHIM_VIRTUAL_PAD");
    if (padEnv && padEnv[0] && strcmp(padEnv, "off") != 0 && strcmp(padEnv, "0") != 0) {
        if (!self.padOn) [self togglePad];
    }

    NSLog(@"SHIM OVERLAY attached (%s)", sum);
}

- (void)togglePanel {
    self.panelOpen = !self.panelOpen;
    self.panel.hidden = !self.panelOpen;
}

- (void)togglePerfHud {
    ShimPerfHUDToggle();
}

- (void)refreshPerfButtons {
    BOOL on = ShimPerfHUDIsEnabled();
    if (self.perfPillButton) {
        self.perfPillButton.backgroundColor = on
            ? [UIColor colorWithRed:0.14 green:0.56 blue:0.68 alpha:0.90]
            : [UIColor colorWithWhite:0.08 alpha:0.78];
    }
    if (self.perfToggle) {
        [self refreshChip:self.perfToggle active:on title:on ? @"HUD: On" : @"HUD: Off"];
    }
}

- (void)refreshPadLayoutButtons {
    ShimPadLayoutKind k = ShimParsePadLayout(ShimVirtualPadGetLayout());
    if (self.xboxBtn) [self refreshChip:self.xboxBtn active:(k == ShimPadLayoutXbox) title:@"Xbox"];
    if (self.psBtn) [self refreshChip:self.psBtn active:(k == ShimPadLayoutPS) title:@"PS"];
    if (self.nsBtn) [self refreshChip:self.nsBtn active:(k == ShimPadLayoutSwitch) title:@"Switch"];
}

- (void)applyPadLayoutChange {
    ShimPadLayoutKind k = ShimParsePadLayout(ShimVirtualPadGetLayout());
    [self.padView applyLayoutKind:k];
    [self refreshPadLayoutButtons];
    if (self.padOn) {
        ShimConnectVirtualGC(k);
    }
}

- (void)selectXboxLayout { ShimVirtualPadSetLayout(@"xbox"); }
- (void)selectPSLayout { ShimVirtualPadSetLayout(@"ps"); }
- (void)selectSwitchLayout { ShimVirtualPadSetLayout(@"ns"); }

- (void)refreshChip:(UIButton *)b active:(BOOL)on title:(NSString *)t {
    UIButtonConfiguration *cfg = b.configuration;
    if (cfg) {
        cfg.title = t;
        b.configuration = cfg;
    } else {
        [b setTitle:t forState:UIControlStateNormal];
    }
    b.backgroundColor = on ? [UIColor colorWithRed:0.18 green:0.48 blue:0.88 alpha:0.9]
                           : [UIColor colorWithWhite:0.16 alpha:0.88];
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

- (void)toggleSoftKbd {
    if ([self.softKeyField isFirstResponder]) {
        [self.softKeyField resignFirstResponder];
        [self refreshChip:self.kbdBtn active:NO title:@"⌨️"];
    } else {
        [self.softKeyField becomeFirstResponder];
        [self refreshChip:self.kbdBtn active:YES title:@"⌨️"];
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

__attribute__((constructor)) static void ShimInputOverlayInit(void) {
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
}
