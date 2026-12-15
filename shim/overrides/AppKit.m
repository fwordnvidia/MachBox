// Minimal AppKit implemented on UIKit. A converted macOS binary binds its AppKit
// symbols (classes, NSApp, NSApplicationMain) to this library instead of AppKit.
// Unknown selectors on shim classes are logged once and return 0, so we can see
// what a real app needs next.
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import <sys/mman.h>
#import <QuartzCore/QuartzCore.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <crt_externs.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>

@class NSWindow, NSView, NSViewController;

extern BOOL ShimBgGateIsBlocked(void);
extern double ShimEnhancerRenderScale(void);
extern void ShimBgGateEnter(const char *reason);
extern void ShimBgGateLeave(const char *reason);
extern void ShimBgGateSetAppKitManaged(BOOL managed);
extern void ShimNS2BootIfEnabled(void);
extern void ShimRefreshScreenSnapshotNow(void);
extern void ShimRegisterExternalAccessoryOnVC(UIViewController *vc);
extern void ShimSetActiveGameScreen(UIScreen *screen);

__attribute__((visibility("default"))) id NSApp = nil;
__attribute__((visibility("default"))) const double NSAppKitVersionNumber = 2487.0;
__attribute__((visibility("default"))) NSString *const NSApplicationDidFinishLaunchingNotification = @"NSApplicationDidFinishLaunchingNotification";
__attribute__((visibility("default"))) NSString *const NSApplicationWillFinishLaunchingNotification = @"NSApplicationWillFinishLaunchingNotification";
__attribute__((visibility("default"))) NSString *const NSApplicationDidBecomeActiveNotification = @"NSApplicationDidBecomeActiveNotification";
__attribute__((visibility("default"))) NSString *const NSApplicationWillResignActiveNotification = @"NSApplicationWillResignActiveNotification";
__attribute__((visibility("default"))) NSString *const NSApplicationWillTerminateNotification = @"NSApplicationWillTerminateNotification";
__attribute__((visibility("default"))) NSString *const NSBackingPropertyOldScaleFactorKey = @"NSBackingPropertyOldScaleFactorKey";
__attribute__((visibility("default"))) NSString *const NSDeviceRGBColorSpace = @"NSDeviceRGBColorSpace";
__attribute__((visibility("default"))) NSString *const NSEventTrackingRunLoopMode = @"NSEventTrackingRunLoopMode";
__attribute__((visibility("default"))) NSString *const NSModalPanelRunLoopMode = @"NSModalPanelRunLoopMode";
__attribute__((visibility("default"))) NSString *const NSFilenamesPboardType = @"NSFilenamesPboardType";
__attribute__((visibility("default"))) NSString *const NSPasteboardTypeString = @"public.utf8-plain-text";
__attribute__((visibility("default"))) NSString *const NSCalibratedRGBColorSpace = @"NSCalibratedRGBColorSpace";
__attribute__((visibility("default"))) NSString *const NSWindowDidBecomeKeyNotification = @"NSWindowDidBecomeKeyNotification";
__attribute__((visibility("default"))) NSString *const NSWindowDidBecomeMainNotification = @"NSWindowDidBecomeMainNotification";
__attribute__((visibility("default"))) NSString *const NSWindowDidChangeBackingPropertiesNotification = @"NSWindowDidChangeBackingPropertiesNotification";
__attribute__((visibility("default"))) NSString *const NSWindowDidChangeScreenNotification = @"NSWindowDidChangeScreenNotification";
__attribute__((visibility("default"))) NSString *const NSWindowDidChangeScreenProfileNotification = @"NSWindowDidChangeScreenProfileNotification";
__attribute__((visibility("default"))) NSString *const NSWindowDidDeminiaturizeNotification = @"NSWindowDidDeminiaturizeNotification";
__attribute__((visibility("default"))) NSString *const NSWindowDidEndLiveResizeNotification = @"NSWindowDidEndLiveResizeNotification";
__attribute__((visibility("default"))) NSString *const NSWindowDidEnterFullScreenNotification = @"NSWindowDidEnterFullScreenNotification";
__attribute__((visibility("default"))) NSString *const NSWindowDidExitFullScreenNotification = @"NSWindowDidExitFullScreenNotification";
__attribute__((visibility("default"))) NSString *const NSWindowDidExposeNotification = @"NSWindowDidExposeNotification";
__attribute__((visibility("default"))) NSString *const NSWindowDidMiniaturizeNotification = @"NSWindowDidMiniaturizeNotification";
__attribute__((visibility("default"))) NSString *const NSWindowDidMoveNotification = @"NSWindowDidMoveNotification";
__attribute__((visibility("default"))) NSString *const NSWindowDidResignKeyNotification = @"NSWindowDidResignKeyNotification";
__attribute__((visibility("default"))) NSString *const NSWindowDidResignMainNotification = @"NSWindowDidResignMainNotification";
__attribute__((visibility("default"))) NSString *const NSWindowDidResizeNotification = @"NSWindowDidResizeNotification";
__attribute__((visibility("default"))) NSString *const NSWindowWillCloseNotification = @"NSWindowWillCloseNotification";
__attribute__((visibility("default"))) NSString *const NSWindowWillEnterFullScreenNotification = @"NSWindowWillEnterFullScreenNotification";
__attribute__((visibility("default"))) NSString *const NSWindowWillExitFullScreenNotification = @"NSWindowWillExitFullScreenNotification";
__attribute__((visibility("default"))) NSString *const NSWindowWillStartLiveResizeNotification = @"NSWindowWillStartLiveResizeNotification";

static NSMutableArray<NSWindow *> *gWindows;
static UIViewController *gRootVC;

static id ShimMissing(id self, SEL _cmd, ...) { return nil; }
static id ShimMissingInit(id self, SEL _cmd, ...) { return self; }  // a nil init would drop the object

static BOOL ShimResolve(Class cls, SEL sel, BOOL isClass) {
    NSString *name = NSStringFromSelector(sel);
    if (sel == @selector(encodeWithOSLogCoder:options:maxLength:) ||
        sel == @selector(_dynamicContextEvaluation:patternString:) ||
        sel == @selector(_classShouldAlwaysRegisterSelectorNamed:) ||
        sel == @selector(__NS_swiftOverlay_isInternalObservationHelper) ||
        [name hasPrefix:@"keyPathsForValuesAffecting"] ||
        [name hasPrefix:@"automaticallyNotifiesObserversOf"] ||
        [name hasPrefix:@"insertObject:in"] ||
        [name hasPrefix:@"removeObjectFrom"] ||
        [name hasPrefix:@"replaceObjectIn"] ||
        [name isEqualToString:@"getVisible"] ||
        [name hasPrefix:@"insertVisible:"] ||
        [name hasPrefix:@"removeVisible"] ||
        [name hasPrefix:@"replaceVisible:"] ||
        [name hasPrefix:@"addVisible"] ||
        [name hasPrefix:@"intersectVisible:"]) return NO;
    NSLog(@"SHIM MISSING %c[%@ %@]", isClass ? '+' : '-', NSStringFromClass(cls), name);
    BOOL init = !isClass && [name hasPrefix:@"init"];
    class_addMethod(isClass ? object_getClass(cls) : cls, sel, (IMP)(init ? ShimMissingInit : ShimMissing), "@@:");
    return YES;
}

#define SHIM_RESOLVE \
    + (BOOL)resolveInstanceMethod:(SEL)sel { return [super resolveInstanceMethod:sel] || ShimResolve(self, sel, NO); } \
    + (BOOL)resolveClassMethod:(SEL)sel { return [super resolveClassMethod:sel] || ShimResolve(self, sel, YES); }

// MARK: NSEvent

typedef NS_ENUM(NSUInteger, NSEventType) {
    NSEventTypeLeftMouseDown = 1, NSEventTypeLeftMouseUp = 2,
    NSEventTypeRightMouseDown = 3, NSEventTypeRightMouseUp = 4,
    NSEventTypeMouseMoved = 5, NSEventTypeLeftMouseDragged = 6,
    NSEventTypeRightMouseDragged = 7,
    NSEventTypeKeyDown = 10, NSEventTypeKeyUp = 11, NSEventTypeFlagsChanged = 12, NSEventTypeScrollWheel = 22,
};

@interface NSEvent : NSObject
@property NSEventType type;
@property CGPoint locationInWindow;
@property NSTimeInterval timestamp;
@property (weak) NSWindow *window;
@property NSInteger clickCount, buttonNumber;
@property NSUInteger modifierFlags;
@property unsigned short keyCode;
@property (copy) NSString *characters, *charactersIgnoringModifiers;
@property BOOL isARepeat, hasPreciseScrollingDeltas;
@property CGFloat scrollingDeltaX, scrollingDeltaY, deltaX, deltaY;
@property NSUInteger phase, momentumPhase;
@end

static NSMutableArray *gMonitors;  // {mask, handler}
static NSUInteger gModifiers;
static NSUInteger gStickyModifiers;
static BOOL gRightClickMode;
static CGPoint gMouse;
static NSUInteger gPressedMouseButtons = 0;

@implementation NSEvent
SHIM_RESOLVE
+ (id)addLocalMonitorForEventsMatchingMask:(uint64_t)mask handler:(NSEvent *(^)(NSEvent *))handler {
    if (!gMonitors) gMonitors = [NSMutableArray new];
    id token = @[@(mask), [handler copy]];
    [gMonitors addObject:token];
    return token;
}
+ (id)addGlobalMonitorForEventsMatchingMask:(uint64_t)mask handler:(id)handler { return [NSObject new]; }
+ (void)removeMonitor:(id)token { [gMonitors removeObject:token]; }
+ (void)setMouseCoalescingEnabled:(BOOL)flag {}
+ (BOOL)isMouseCoalescingEnabled { return YES; }
+ (NSUInteger)modifierFlags { return gModifiers; }
+ (CGPoint)mouseLocation { return gMouse; }
+ (NSUInteger)pressedMouseButtons { return gPressedMouseButtons; }
- (CGFloat)deltaZ { return 0; }
- (id)subtype { return nil; }
- (NSUInteger)subtype_ { return 0; }
- (BOOL)isDirectionInvertedFromDevice { return NO; }
@end

// MARK: NSWorkspace / NSRunningApplication
// No Man's Sky listens on the workspace notification center for its own activation and
// ignores input until it hears it. Activation is posted from the scene lifecycle below.

__attribute__((visibility("default"))) NSString *const NSWorkspaceDidActivateApplicationNotification = @"NSWorkspaceDidActivateApplicationNotification";
__attribute__((visibility("default"))) NSString *const NSWorkspaceDidDeactivateApplicationNotification = @"NSWorkspaceDidDeactivateApplicationNotification";
__attribute__((visibility("default"))) NSString *const NSWorkspaceApplicationKey = @"NSWorkspaceApplicationKey";

@interface NSRunningApplication : NSObject
@end
@implementation NSRunningApplication
SHIM_RESOLVE
+ (instancetype)currentApplication { static id app; static dispatch_once_t once; dispatch_once(&once, ^{ app = [self new]; }); return app; }
- (pid_t)processIdentifier { return getpid(); }
- (NSString *)bundleIdentifier { return NSBundle.mainBundle.bundleIdentifier; }
- (NSString *)localizedName { return NSProcessInfo.processInfo.processName; }
- (BOOL)isActive { return UIApplication.sharedApplication.applicationState == UIApplicationStateActive; }
- (BOOL)isHidden { return UIApplication.sharedApplication.applicationState == UIApplicationStateBackground; }
- (BOOL)activateWithOptions:(NSUInteger)options { return YES; }
@end

@interface NSWorkspace : NSObject
@end
@implementation NSWorkspace
SHIM_RESOLVE
+ (instancetype)sharedWorkspace { static id ws; static dispatch_once_t once; dispatch_once(&once, ^{ ws = [self new]; }); return ws; }
- (NSNotificationCenter *)notificationCenter { static NSNotificationCenter *c; static dispatch_once_t once; dispatch_once(&once, ^{ c = [NSNotificationCenter new]; }); return c; }
- (NSRunningApplication *)frontmostApplication { return NSRunningApplication.currentApplication; }
- (NSArray *)runningApplications { return @[NSRunningApplication.currentApplication]; }
@end

static void ShimWorkspaceActivation(BOOL active) {
    [NSWorkspace.sharedWorkspace.notificationCenter
        postNotificationName:active ? NSWorkspaceDidActivateApplicationNotification : NSWorkspaceDidDeactivateApplicationNotification
                      object:NSWorkspace.sharedWorkspace
                    userInfo:@{NSWorkspaceApplicationKey: NSRunningApplication.currentApplication}];
}

// MARK: late observers
// Mac games often register for window-key / app-active notifications in their own frame loop,
// after the window already became key (on macOS that happens later). Tell such late observers
// the current state once, as if it had just happened (No Man's Sky: focus flag from DidBecomeKey).
static IMP gAddObserver;
static void ShimAddObserver(NSNotificationCenter *self, SEL _cmd, id observer, SEL sel, NSString *name, id object) {
    ((void (*)(id, SEL, id, SEL, id, id))gAddObserver)(self, _cmd, observer, sel, name, object);
    if (self != NSNotificationCenter.defaultCenter || !name || !gWindows.count) return;
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) return;
    NSWindow *w = gWindows.lastObject;
    id sender = nil;
    if ([name isEqualToString:@"NSWindowDidBecomeKeyNotification"] || [name isEqualToString:@"NSWindowDidBecomeMainNotification"]) sender = w;
    else if ([name isEqualToString:@"NSApplicationDidBecomeActiveNotification"]) sender = NSApp;
    if (!sender || (object && object != sender)) return;
    NSLog(@"SHIM late observer for %@: delivering current state", name);
    __weak id weakObserver = observer;
    dispatch_async(dispatch_get_main_queue(), ^{
        id o = weakObserver;
        if (o) ((void (*)(id, SEL, id))objc_msgSend)(o, sel, [NSNotification notificationWithName:name object:sender]);
    });
}
__attribute__((constructor)) static void HookLateObservers(void) {
    gAddObserver = method_setImplementation(class_getInstanceMethod(NSNotificationCenter.class, @selector(addObserver:selector:name:object:)), (IMP)ShimAddObserver);
}

// MARK: NSResponder / NSView

@interface NSResponder : NSObject
@property (nonatomic, weak) NSResponder *nextResponder;
@end
@implementation NSResponder
SHIM_RESOLVE
// Unhandled events go up the responder chain (view -> superview -> window), as in AppKit.
#define SHIM_FORWARD(sel) - (void)sel(NSEvent *)e { [self.nextResponder sel e]; }
SHIM_FORWARD(mouseDown:) SHIM_FORWARD(mouseUp:) SHIM_FORWARD(mouseDragged:) SHIM_FORWARD(mouseMoved:)
SHIM_FORWARD(scrollWheel:) SHIM_FORWARD(keyDown:) SHIM_FORWARD(keyUp:) SHIM_FORWARD(flagsChanged:)
SHIM_FORWARD(rightMouseDown:) SHIM_FORWARD(rightMouseUp:) SHIM_FORWARD(rightMouseDragged:)
- (BOOL)acceptsFirstResponder { return NO; }
- (BOOL)becomeFirstResponder { return YES; }
- (BOOL)resignFirstResponder { return YES; }
- (void)interpretKeyEvents:(NSArray<NSEvent *> *)eventArray {
    for (NSEvent *e in eventArray) {
        NSString *chars = e.characters;
        if (!chars || chars.length == 0) continue;
        unichar c = [chars characterAtIndex:0];
        if (c == '\r' || c == '\n' || c == '\t' || c == 0x1b || c == 0x7f || c == 0x08 || c < 0x20) {
            SEL cmd = (c == 0x7f || c == 0x08) ? @selector(deleteBackward:)
                    : (c == '\r' || c == '\n') ? @selector(insertNewline:)
                    : (c == '\t') ? @selector(insertTab:)
                    : @selector(cancelOperation:);
            if ([self respondsToSelector:@selector(doCommandBySelector:)]) {
                ((void (*)(id, SEL, SEL))objc_msgSend)(self, @selector(doCommandBySelector:), cmd);
            }
            continue;
        }
        if ([self respondsToSelector:@selector(insertText:replacementRange:)]) {
            ((void (*)(id, SEL, id, NSRange))objc_msgSend)(self, @selector(insertText:replacementRange:), chars, NSMakeRange(NSNotFound, 0));
        } else if ([self respondsToSelector:@selector(insertText:)]) {
            ((void (*)(id, SEL, id))objc_msgSend)(self, @selector(insertText:), chars);
        }
    }
}
@end

static void ShimDispatch(NSEvent *e);

@interface ShimHostView : UIView
@property (weak) NSView *nsView;
@property BOOL pointerInside;
@property BOOL mouseDownActive;
@property BOOL mouseUpPending;
@property NSInteger downButton;
@property NSTimeInterval downTime;
@property CGPoint downPoint;
@property NSUInteger tapCount;
@property NSUInteger pendingUpSeq;
@end

@interface NSView : NSResponder
@property (nonatomic) CGRect frame;
@property (nonatomic) BOOL wantsLayer;
@property (nonatomic) BOOL wantsBestResolutionOpenGLSurface;
@property (nonatomic, strong) CALayer *layer;
@property (nonatomic, weak) NSWindow *window;
@property (nonatomic, readonly) ShimHostView *hostView;
@property (nonatomic, weak) NSView *superview;
@property (nonatomic, readonly) NSMutableArray<NSView *> *shimSubviews;
@end

static void ShimComputeVirtualDisplay(CGSize *outLogicalSize, CGFloat *outMacScale) {
    CGRect b;
    if (gRootVC) {
        b = gRootVC.view.bounds;
    } else {
        CGRect sb = UIScreen.mainScreen.bounds;
        b = (sb.size.width >= 1.0 && sb.size.height >= 1.0)
            ? CGRectMake(0, 0, MAX(sb.size.width, sb.size.height), MIN(sb.size.width, sb.size.height))
            : CGRectMake(0, 0, 1376, 1032);
    }
    UIScreen *scr = gRootVC.view.window.windowScene.screen ?: UIScreen.mainScreen;
    CGFloat physScale = gRootVC ? gRootVC.view.traitCollection.displayScale : 0.0;
    if (physScale <= 0.1 && scr) physScale = scr.scale;
    if (physScale <= 0.1 && scr) physScale = scr.nativeScale;
    if (physScale <= 0.1) physScale = 2.0;

    if (scr && scr.nativeBounds.size.width >= 64.0 && scr.nativeBounds.size.height >= 64.0) {
        CGSize nb = scr.nativeBounds.size;
        CGFloat natW = (b.size.width >= b.size.height) ? MAX(nb.width, nb.height) : MIN(nb.width, nb.height);
        CGFloat natH = (b.size.width >= b.size.height) ? MIN(nb.width, nb.height) : MAX(nb.width, nb.height);
        if (b.size.width * physScale > natW + 1.0 || b.size.height * physScale > natH + 1.0) {
            CGFloat k = MIN(natW / (b.size.width * physScale), natH / (b.size.height * physScale));
            b.size.width = floor(b.size.width * k + 0.5);
            b.size.height = floor(b.size.height * k + 0.5);
        }
    }
    double basePxW = b.size.width * physScale;
    double basePxH = b.size.height * physScale;
    double s = ShimEnhancerRenderScale();
    size_t pw, ph;
    if (s < 0.99) {
        pw = ((size_t)llround(basePxW * s) + 2) & ~3ULL;
        ph = ((size_t)llround(basePxH * s) + 2) & ~3ULL;
        if (pw < 256) pw = 256;
        if (ph < 256) ph = 256;
    } else {
        pw = (size_t)llround(basePxW);
        ph = (size_t)llround(basePxH);
        if (pw < 256) pw = 256;
        if (ph < 256) ph = 256;
    }
    CGFloat macScale = (physScale >= 1.5 && ph >= 1440) ? 2.0 : 1.0;
    if (outMacScale) *outMacScale = macScale;
    if (outLogicalSize) *outLogicalSize = CGSizeMake((CGFloat)pw / macScale, (CGFloat)ph / macScale);
}

__attribute__((visibility("default"))) CGFloat ShimDisplayScale(void) {
    CGFloat macScale = 1.0;
    ShimComputeVirtualDisplay(NULL, &macScale);
    return macScale;
}

__attribute__((visibility("default"))) CGRect ShimLogicalScreenBounds(void) {
    CGSize logicalSize = CGSizeZero;
    ShimComputeVirtualDisplay(&logicalSize, NULL);
    return CGRectMake(0, 0, logicalSize.width, logicalSize.height);
}

@implementation NSView
SHIM_RESOLVE
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super init])) {
        _frame = frame;
        _wantsBestResolutionOpenGLSurface = YES;
        _hostView = [[ShimHostView alloc] initWithFrame:frame];
        _hostView.nsView = self;
    }
    return self;
}
- (instancetype)init { return [self initWithFrame:CGRectZero]; }
static void ShimSyncRootLayerGeometry(BOOL isRootHost, CGRect viewFrame, CALayer *layer, UIView *hostView) {
    if (!layer || [layer isKindOfClass:NSClassFromString(@"CAEAGLLayer")]) return;
    CGFloat ds = ShimDisplayScale();
    if (isRootHost && [layer isKindOfClass:CAMetalLayer.class] &&
        viewFrame.size.width >= 64.0 && viewFrame.size.height >= 64.0) {
        CGRect hb = gRootVC.view.bounds;
        CGSize vf = viewFrame.size;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        layer.contentsScale = ds;
        if (fabs(hb.size.width - vf.width) > 1.0 || fabs(hb.size.height - vf.height) > 1.0) {
            layer.transform = CATransform3DIdentity;
            layer.bounds = CGRectMake(0, 0, vf.width, vf.height);
            layer.position = CGPointMake(hb.size.width * 0.5, hb.size.height * 0.5);
            layer.transform = CATransform3DMakeScale(hb.size.width / vf.width, hb.size.height / vf.height, 1.0);
        } else {
            layer.transform = CATransform3DIdentity;
            layer.frame = hb;
        }
        [CATransaction commit];
        return;
    }
    CGRect target = isRootHost ? gRootVC.view.bounds : hostView.bounds;
    if (!CGRectEqualToRect(layer.frame, target)) {
        layer.frame = target;
    }
    if (fabs(layer.contentsScale - ds) > 0.01) {
        layer.contentsScale = ds;
    }
}

- (void)setFrame:(CGRect)frame {
    _frame = frame;
    BOOL isRootHost = gRootVC && (_hostView.superview == gRootVC.view || (!_superview && _window != nil));
    CGRect hostFrame = isRootHost ? gRootVC.view.bounds : frame;
    if (!CGRectEqualToRect(_hostView.frame, hostFrame)) _hostView.frame = hostFrame;
    if (_layer) {
        ShimSyncRootLayerGeometry(isRootHost, _frame, _layer, _hostView);
    }
}
- (CGRect)bounds { return CGRectMake(0, 0, _frame.size.width, _frame.size.height); }
- (void)setLayer:(CALayer *)layer {
    [_layer removeFromSuperlayer];
    _layer = layer;
    BOOL isRootHost = gRootVC && (_hostView.superview == gRootVC.view || (!_superview && _window != nil));
    ShimSyncRootLayerGeometry(isRootHost, _frame, layer, _hostView);
    if ([layer isKindOfClass:CAMetalLayer.class]) {
        layer.opaque = YES;  // lets iOS skip blending the game's frames
        // Metal HUD follows one layer; pin it to each layer that actually goes on screen.
        if ([NSBundle.mainBundle.infoDictionary[@"MetalHudEnabled"] boolValue])
            ((CAMetalLayer *)layer).developerHUDProperties = @{@"mode": @"default"};
    }
    [_hostView.layer addSublayer:layer];
}
- (void)setWantsLayer:(BOOL)flag {
    _wantsLayer = flag;
    if (flag && !_layer)  // AppKit asks the view for its backing layer (Unity returns a CAMetalLayer)
        self.layer = [self respondsToSelector:@selector(makeBackingLayer)]
            ? ((CALayer *(*)(id, SEL))objc_msgSend)(self, @selector(makeBackingLayer)) : [CALayer layer];
}
- (CGPoint)convertPoint:(CGPoint)p fromView:(NSView *)view { return p; }  // single full-window content view
- (CGPoint)convertPoint:(CGPoint)p toView:(NSView *)view { return p; }
// View hierarchy (No Man's Sky adds its Gainput input view on top of the Metal view).
- (NSArray<NSView *> *)subviews { return _shimSubviews ? [_shimSubviews copy] : @[]; }
- (void)addSubview:(NSView *)v {
    if (!_shimSubviews) _shimSubviews = [NSMutableArray new];
    [v removeFromSuperview];
    [_shimSubviews addObject:v];
    v.superview = self;
    v.hostView.userInteractionEnabled = NO;  // touches stay with the window's host view
    [_hostView addSubview:v.hostView];
}
- (void)removeFromSuperview {
    [_superview.shimSubviews removeObject:self];
    _superview = nil;
    [_hostView removeFromSuperview];
}
- (NSWindow *)window { return _window ?: _superview.window; }
- (NSResponder *)nextResponder { return [super nextResponder] ?: (_superview ?: (NSResponder *)self.window); }
- (void)setAutoresizesSubviews:(BOOL)flag {}
- (BOOL)isHidden { return _hostView.hidden; }
- (void)setHidden:(BOOL)h { _hostView.hidden = h; }
// Deepest visible subview containing p (in this view's coordinates), topmost first.
- (NSView *)hitTest:(CGPoint)p {
    if (!CGRectContainsPoint(self.bounds, p) || self.isHidden) return nil;
    for (NSView *v in _shimSubviews.reverseObjectEnumerator) {
        NSView *h = [v hitTest:CGPointMake(p.x - v.frame.origin.x, p.y - v.frame.origin.y)];
        if (h) return h;
    }
    return self;
}
- (void)setNeedsDisplay:(BOOL)flag {}
- (void)setLayerContentsRedrawPolicy:(NSInteger)policy {}
- (void)setLayerContentsPlacement:(NSInteger)placement {}
- (void)registerForDraggedTypes:(NSArray *)types {}
- (void)updateTrackingAreas {}
- (CALayer *)makeBackingLayer { return [CALayer layer]; }
- (void)setAutoresizingMask:(NSUInteger)mask {}
- (void)addTrackingArea:(id)area {}
- (void)removeTrackingArea:(id)area {}
- (NSArray *)trackingAreas { return @[]; }
- (BOOL)isFlipped { return NO; }
- (void)setAcceptsTouchEvents:(BOOL)flag {}
- (CGFloat)_shimBackingScale {
    if (!_wantsBestResolutionOpenGLSurface && ![_layer isKindOfClass:CAMetalLayer.class]) {
        return 1.0;
    }
    return ShimDisplayScale();
}
- (CGRect)convertRectToBacking:(CGRect)r {
    CGFloat s = [self _shimBackingScale];
    return CGRectMake(r.origin.x * s, r.origin.y * s, r.size.width * s, r.size.height * s);
}
- (CGRect)convertRectFromBacking:(CGRect)r {
    CGFloat s = [self _shimBackingScale];
    return s > 0 ? CGRectMake(r.origin.x / s, r.origin.y / s, r.size.width / s, r.size.height / s) : r;
}
- (id)inputContext {
    Class cls = NSClassFromString(@"NSTextInputContext");
    return cls ? [cls performSelector:@selector(currentInputContext)] : nil;
}
@end

@interface NSViewController : NSResponder
@property (nonatomic, strong) NSView *view;
@end

@implementation NSViewController
SHIM_RESOLVE
- (NSView *)view {
    if (!_view) {
        [self loadView];
        if (!_view) _view = [NSView new];
        if ([self respondsToSelector:@selector(viewDidLoad)]) [self performSelector:@selector(viewDidLoad)];
    }
    return _view;
}
- (void)loadView {}
@end

static void ShimNotify(NSWindow *w, NSString *name);
static NSTimeInterval gLastTouchClickTime;
static BOOL gTouchMouseDown;
static BOOL gCurrentCursorIsIBeam;

static void ShimCallSetSoftKeyboardVisible(BOOL visible, BOOL isAuto) {
    typedef void (*fn_t)(BOOL, BOOL);
    static fn_t fn = NULL;
    if (!fn) fn = (fn_t)dlsym(RTLD_DEFAULT, "ShimSetSoftKeyboardVisible");
    if (fn) {
        fn(visible, isAuto);
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:@"MCGameKeyboardSetVisibleNotification"
                                                              object:nil
                                                            userInfo:@{@"visible": @(visible), @"auto": @(isAuto)}];
        });
    }
}

static const NSTimeInterval kShimMinClickHoldSeconds = 0.055;

@implementation ShimHostView
- (BOOL)canBecomeFirstResponder { return YES; }
- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    if (gRootVC) [gRootVC pressesBegan:presses withEvent:event];
    else [super pressesBegan:presses withEvent:event];
}
- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    if (gRootVC) [gRootVC pressesEnded:presses withEvent:event];
    else [super pressesEnded:presses withEvent:event];
}
- (void)pressesCancelled:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    if (gRootVC) [gRootVC pressesCancelled:presses withEvent:event];
    else [super pressesCancelled:presses withEvent:event];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect logicalBounds = ShimLogicalScreenBounds();
    BOOL resized = !CGSizeEqualToSize(self.nsView.frame.size, logicalBounds.size);
    if (!CGRectEqualToRect(self.nsView.frame, logicalBounds)) self.nsView.frame = logicalBounds;
    BOOL isRootHost = (gRootVC && self.superview == gRootVC.view);
    CGFloat ds = ShimDisplayScale();
    for (CALayer *l in self.layer.sublayers) {
        if ([l isKindOfClass:NSClassFromString(@"CAEAGLLayer")]) continue;
        if ([l isKindOfClass:CAMetalLayer.class] || l == self.nsView.layer) {
            ShimSyncRootLayerGeometry(isRootHost, logicalBounds, l, self);
        } else {
            l.frame = self.bounds;
            l.contentsScale = ds;
        }
    }
    if (resized && self.nsView.window && !self.nsView.superview)
        ShimNotify(self.nsView.window, @"DidResize");
}
- (NSEvent *)eventOfType:(NSEventType)type at:(CGPoint)p {
    NSEvent *e = [NSEvent new];
    e.type = type;
    CGFloat hostW = self.bounds.size.width, hostH = self.bounds.size.height;
    CGSize viewSize = self.nsView ? self.nsView.bounds.size : self.bounds.size;
    CGFloat lx = (hostW > 0 && viewSize.width > 0) ? (p.x * (viewSize.width / hostW)) : p.x;
    CGFloat ly = (hostH > 0 && viewSize.height > 0) ? ((hostH - p.y) * (viewSize.height / hostH)) : (hostH - p.y);
    e.locationInWindow = CGPointMake(lx, ly);  // AppKit origin is bottom-left
    gMouse = e.locationInWindow;
    e.timestamp = NSProcessInfo.processInfo.systemUptime;
    e.window = self.nsView.window;
    e.modifierFlags = gModifiers | gStickyModifiers;
    return e;
}
- (void)dispatchMouseUpAt:(CGPoint)p button:(NSInteger)button tapCount:(NSUInteger)tapCount {
    NSEventType type = (button == 1) ? NSEventTypeRightMouseUp : NSEventTypeLeftMouseUp;
    NSEvent *e = [self eventOfType:type at:p];
    e.clickCount = MAX(1, (NSInteger)tapCount);
    e.buttonNumber = button;
    _mouseDownActive = NO;
    _mouseUpPending = NO;
    gTouchMouseDown = NO;
    ShimDispatch(e);
    if (button == 0 && gCurrentCursorIsIBeam) {
        ShimCallSetSoftKeyboardVisible(YES, YES);
    }
}
- (void)flushPendingMouseUpIfNeeded {
    if (_mouseUpPending) {
        _pendingUpSeq++;
        [self dispatchMouseUpAt:_downPoint button:_downButton tapCount:_tapCount];
    }
}
- (void)touchesBegan:(NSSet<UITouch *> *)t withEvent:(UIEvent *)ev {
    static int n; if (n++ < 3) NSLog(@"SHIM touch began (%d)", n);
    [self flushPendingMouseUpIfNeeded];
    UITouch *touch = t.anyObject;
    CGPoint p = [touch locationInView:self];
    BOOL secondary = (ev && (ev.buttonMask & UIEventButtonMaskSecondary) != 0);
    NSInteger button = (gRightClickMode || secondary) ? 1 : 0;
    _downButton = button;
    _downPoint = p;
    _tapCount = MAX(1, (NSUInteger)touch.tapCount);
    _downTime = CACurrentMediaTime();
    _mouseDownActive = YES;
    _mouseUpPending = NO;
    _pendingUpSeq++;
    gLastTouchClickTime = _downTime;
    gTouchMouseDown = YES;

    if (!self.pointerInside) {  // Mac views learn the pointer is over them from their tracking area
        self.pointerInside = YES;
        NSEvent *enter = [self eventOfType:8 /* NSEventTypeMouseEntered */ at:p];
        if ([self.nsView respondsToSelector:@selector(mouseEntered:)]) [self.nsView performSelector:@selector(mouseEntered:) withObject:enter];
    }
    ShimDispatch([self eventOfType:NSEventTypeMouseMoved at:p]);  // hover first

    NSEvent *e = [self eventOfType:(button == 1 ? NSEventTypeRightMouseDown : NSEventTypeLeftMouseDown) at:p];
    e.clickCount = (NSInteger)_tapCount;
    e.buttonNumber = button;
    ShimDispatch(e);
}
- (void)touchesMoved:(NSSet<UITouch *> *)t withEvent:(UIEvent *)ev {
    UITouch *touch = t.anyObject;
    CGPoint p = [touch locationInView:self];
    _downPoint = p;
    NSEventType type = (_downButton == 1) ? NSEventTypeRightMouseDragged : NSEventTypeLeftMouseDragged;
    NSEvent *e = [self eventOfType:type at:p];
    e.clickCount = MAX(1, touch.tapCount);
    e.buttonNumber = _downButton;
    ShimDispatch(e);
}
- (void)finishTouches:(NSSet<UITouch *> *)t {
    UITouch *touch = t.anyObject;
    CGPoint p = touch ? [touch locationInView:self] : _downPoint;
    _downPoint = p;
    if (!_mouseDownActive && !_mouseUpPending) return;
    NSTimeInterval elapsed = CACurrentMediaTime() - _downTime;
    if (elapsed >= kShimMinClickHoldSeconds) {
        [self dispatchMouseUpAt:p button:_downButton tapCount:_tapCount];
        return;
    }
    _mouseUpPending = YES;
    NSUInteger seq = ++_pendingUpSeq;
    NSTimeInterval delay = kShimMinClickHoldSeconds - elapsed;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        ShimHostView *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.mouseUpPending || strongSelf.pendingUpSeq != seq) return;
        [strongSelf dispatchMouseUpAt:strongSelf.downPoint button:strongSelf.downButton tapCount:strongSelf.tapCount];
    });
}
- (void)touchesEnded:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { [self finishTouches:t]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { [self finishTouches:t]; }

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.gestureRecognizers.count) return;
    // two-finger drag, trackpad and mouse wheel -> scroll wheel
    UIPanGestureRecognizer *scroll = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(scroll:)];
    scroll.minimumNumberOfTouches = 2;
    scroll.allowedScrollTypesMask = UIScrollTypeMaskAll;
    scroll.cancelsTouchesInView = NO;
    [self addGestureRecognizer:scroll];
    // mouse/trackpad pointer hover -> mouseMoved
    [self addGestureRecognizer:[[UIHoverGestureRecognizer alloc] initWithTarget:self action:@selector(hover:)]];
}
- (void)scroll:(UIPanGestureRecognizer *)g {
    CGPoint d = [g translationInView:self];
    [g setTranslation:CGPointZero inView:self];
    NSEvent *e = [self eventOfType:NSEventTypeScrollWheel at:[g locationInView:self]];
    e.scrollingDeltaX = e.deltaX = d.x / 4;
    e.scrollingDeltaY = e.deltaY = d.y / 4;
    e.hasPreciseScrollingDeltas = YES;
    ShimDispatch(e);
}
- (void)hover:(UIHoverGestureRecognizer *)g {
    ShimDispatch([self eventOfType:NSEventTypeMouseMoved at:[g locationInView:self]]);
}
@end

// MARK: NSWindowController (declared after NSWindow below)
@class NSWindowController;

// MARK: NSWindow / NSScreen

typedef struct { CGFloat top, left, bottom, right; } NSEdgeInsets_;  // AppKit's NSEdgeInsets layout

@interface NSScreen : NSObject
+ (instancetype)mainScreen;
@end

@interface NSWindow : NSResponder
@property (nonatomic, strong) NSView *contentView;
@property (nonatomic, strong) NSViewController *contentViewController;
@property (nonatomic, weak) id windowController;
@property (nonatomic, weak) id delegate;
@property (nonatomic, copy) NSString *title;
@property (nonatomic) CGRect frame;
@property (nonatomic) BOOL acceptsMouseMovedEvents;
@property (nonatomic) NSUInteger collectionBehavior, styleMask;
@property (nonatomic) NSInteger level;
@property (nonatomic) BOOL miniaturized;
@property (nonatomic, weak) id shimFirstResponder;
@end

static void ShimNotify(NSWindow *w, NSString *name) {
    SEL sel = NSSelectorFromString([NSString stringWithFormat:@"window%@:", name]);
    NSNotification *n = [NSNotification notificationWithName:[NSString stringWithFormat:@"NSWindow%@Notification", name] object:w];
    id del = w.delegate;
    if (del && class_getInstanceMethod(object_getClass(del), sel) != NULL)
        ((void (*)(id, SEL, id))objc_msgSend)(del, sel, n);
    [NSNotificationCenter.defaultCenter postNotification:n];
}

static void ShimAttach(NSWindow *w) {
    if (!gRootVC || !w.contentView || ![gWindows containsObject:w]) return;
    UIView *v = w.contentView.hostView;
    CGRect uikitBounds = gRootVC.view.bounds;
    CGRect logicalBounds = ShimLogicalScreenBounds();
    BOOL wasAttached = (v.superview == gRootVC.view);
    if (!wasAttached) {
        v.frame = uikitBounds;
        v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [gRootVC.view addSubview:v];
    }
    w.frame = logicalBounds;  // a Mac window becomes the logical scaled screen
    w.contentView.frame = logicalBounds;
    if (w.contentView.layer) {
        ShimSyncRootLayerGeometry(YES, logicalBounds, w.contentView.layer, v);
    }
    if (wasAttached) return;
    ShimNotify(w, @"DidResize");
    ShimNotify(w, @"DidBecomeMain");
    ShimNotify(w, @"DidBecomeKey");
    [NSNotificationCenter.defaultCenter postNotificationName:@"SHIMOverlayBringToFrontNotification" object:nil];
}

@implementation NSWindow
SHIM_RESOLVE
- (instancetype)initWithContentRect:(CGRect)rect styleMask:(NSUInteger)style backing:(NSUInteger)backing defer:(BOOL)defer {
    if ((self = [super init])) {
        _frame = gRootVC ? ShimLogicalScreenBounds() : rect;
        self.contentView = [[NSView alloc] initWithFrame:_frame];
    }
    return self;
}
- (void)setContentView:(NSView *)v {
    if (_contentView && _contentView != v && _contentView.hostView.superview == gRootVC.view) {
        [_contentView.hostView removeFromSuperview];
    }
    _contentView = v;
    v.window = self;
    if (gRootVC && v) v.frame = ShimLogicalScreenBounds();
    ShimAttach(self);
}
- (void)setContentViewController:(NSViewController *)vc { _contentViewController = vc; self.contentView = vc.view; }
- (instancetype)initWithContentRect:(CGRect)rect styleMask:(NSUInteger)style backing:(NSUInteger)backing defer:(BOOL)defer screen:(id)screen {
    return [self initWithContentRect:rect styleMask:style backing:backing defer:defer];
}
- (CGRect)contentLayoutRect { return CGRectMake(0, 0, _frame.size.width, _frame.size.height); }
- (void)setContentAspectRatio:(CGSize)ratio {}
- (void)setContentMinSize:(CGSize)size {}
- (void)setContentMaxSize:(CGSize)size {}
- (void)setMinSize:(CGSize)size {}
- (void)setFrameOrigin:(CGPoint)origin {}
- (void)center {}
// iPad windows are always full screen; games that request it wait for these notifications
// (Cyberpunk spins until its m_isFullscreenMode flips).
- (void)toggleFullScreen:(id)sender {
    dispatch_async(dispatch_get_main_queue(), ^{
        ShimNotify(self, @"WillEnterFullScreen");
        ShimNotify(self, @"DidEnterFullScreen");
    });
}
- (void)setIsVisible:(BOOL)v { if (v) [self makeKeyAndOrderFront:nil]; else [self orderOut:nil]; }
- (void)makeMainWindow { [self makeKeyAndOrderFront:nil]; }
- (CGPoint)convertPointToScreen:(CGPoint)p { return p; }      // one full-screen window
- (CGPoint)convertPointFromScreen:(CGPoint)p { return p; }
- (CGRect)convertRectToScreen:(CGRect)r { return r; }
- (CGRect)convertRectFromScreen:(CGRect)r { return r; }
- (void)invalidateCursorRectsForView:(id)view {}
- (NSUInteger)styleMask { return _styleMask | (1 << 14); }  // report NSWindowStyleMaskFullScreen
- (CGFloat)titlebarHeight { return 0; }
- (void)setFrame:(CGRect)frame display:(BOOL)display { if (!gRootVC) _frame = frame; }
- (void)setFrame:(CGRect)frame display:(BOOL)display animate:(BOOL)animate { [self setFrame:frame display:display]; }
- (void)setContentSize:(CGSize)size {
    CGRect logicalBounds = ShimLogicalScreenBounds();
    CGSize target = gRootVC ? logicalBounds.size : size;
    _frame.size = target;
    if (_contentView) {
        _contentView.frame = CGRectMake(0, 0, target.width, target.height);
        if (_contentView.layer && gRootVC) {
            ShimSyncRootLayerGeometry(YES, CGRectMake(0, 0, target.width, target.height), _contentView.layer, _contentView.hostView);
        }
    }
    ShimNotify(self, @"DidResize");
}
+ (CGRect)frameRectForContentRect:(CGRect)cRect styleMask:(NSUInteger)mask { return cRect; }
+ (CGRect)contentRectForFrameRect:(CGRect)fRect styleMask:(NSUInteger)mask { return fRect; }
- (CGRect)contentRectForFrameRect:(CGRect)r { return r; }
- (CGRect)frameRectForContentRect:(CGRect)r { return r; }
- (id)standardWindowButton:(NSUInteger)b { return nil; }
- (void)setOpaque:(BOOL)flag {}
- (BOOL)isOpaque { return YES; }
- (void)setRestorable:(BOOL)flag {}
- (BOOL)isRestorable { return NO; }
- (void)invalidateRestorableState {}
- (BOOL)inLiveResize { return NO; }
- (BOOL)isZoomed { return NO; }
- (void)setReleasedWhenClosed:(BOOL)flag {}
- (BOOL)isReleasedWhenClosed { return NO; }
- (BOOL)isKeyWindow { return [gWindows containsObject:self]; }
- (void)setDelegate:(id)d {
    _delegate = d;
    if (d && gRootVC && self.contentView.hostView.superview) {  // already on screen: tell the new delegate
        ShimNotify(self, @"DidBecomeMain");
        ShimNotify(self, @"DidBecomeKey");
    }
}
- (BOOL)isVisible { return [gWindows containsObject:self]; }
- (NSScreen *)screen { return [NSScreen mainScreen]; }
- (void)makeKeyWindow { [self makeKeyAndOrderFront:nil]; }
- (BOOL)makeFirstResponder:(id)r { _shimFirstResponder = r; return YES; }
- (id)firstResponder { return _shimFirstResponder ?: self.contentView; }
- (void)sendEvent:(NSEvent *)e {
    id target = (e.type == NSEventTypeKeyDown || e.type == NSEventTypeKeyUp || e.type == NSEventTypeFlagsChanged)
        ? [self firstResponder] : ([self.contentView hitTest:e.locationInWindow] ?: self.contentView);
    SEL sel = NULL;
    switch (e.type) {
        case NSEventTypeLeftMouseDown: sel = @selector(mouseDown:); break;
        case NSEventTypeLeftMouseUp: sel = @selector(mouseUp:); break;
        case NSEventTypeLeftMouseDragged: sel = @selector(mouseDragged:); break;
        case NSEventTypeRightMouseDown: sel = @selector(rightMouseDown:); break;
        case NSEventTypeRightMouseUp: sel = @selector(rightMouseUp:); break;
        case NSEventTypeRightMouseDragged: sel = @selector(rightMouseDragged:); break;
        case NSEventTypeMouseMoved: sel = @selector(mouseMoved:); break;
        case NSEventTypeScrollWheel: sel = @selector(scrollWheel:); break;
        case NSEventTypeKeyDown: sel = @selector(keyDown:); break;
        case NSEventTypeKeyUp: sel = @selector(keyUp:); break;
        case NSEventTypeFlagsChanged: sel = @selector(flagsChanged:); break;
    }
    if (sel && [target respondsToSelector:sel]) ((void (*)(id, SEL, id))objc_msgSend)(target, sel, e);
}
- (void)makeKeyAndOrderFront:(id)sender {
    if (![gWindows containsObject:self]) [gWindows addObject:self];
    ShimAttach(self);
}
- (void)orderFront:(id)sender { [self makeKeyAndOrderFront:sender]; }
- (CGFloat)backingScaleFactor {
    return ShimDisplayScale();
}
- (CGRect)convertRectToBacking:(CGRect)r {
    CGFloat s = [self backingScaleFactor];
    return CGRectMake(r.origin.x * s, r.origin.y * s, r.size.width * s, r.size.height * s);
}
- (CGRect)convertRectFromBacking:(CGRect)r {
    CGFloat s = [self backingScaleFactor];
    return s > 0 ? CGRectMake(r.origin.x / s, r.origin.y / s, r.size.width / s, r.size.height / s) : r;
}
- (CGPoint)convertPointToBacking:(CGPoint)p { CGFloat s = [self backingScaleFactor]; return CGPointMake(p.x * s, p.y * s); }
- (CGPoint)convertPointFromBacking:(CGPoint)p { CGFloat s = [self backingScaleFactor]; return s > 0 ? CGPointMake(p.x / s, p.y / s) : p; }
- (NSInteger)windowNumber { return 1; }
- (void)setVisible:(BOOL)v { [self setIsVisible:v]; }
- (BOOL)visible { return [self isVisible]; }
- (BOOL)isMiniaturized { return _miniaturized; }
- (void)setOneShot:(BOOL)flag {}
- (void)registerForDraggedTypes:(NSArray *)types {}
- (void)setColorSpace:(id)cs {}
- (void)setTabbingMode:(NSInteger)mode {}
- (void)setHidesOnDeactivate:(BOOL)flag {}
- (BOOL)ignoresMouseEvents { return NO; }
- (CGPoint)mouseLocationOutsideOfEventStream { return gMouse; }
- (void)close { [self orderOut:nil]; }
- (void)orderOut:(id)sender { [self.contentView.hostView removeFromSuperview]; [gWindows removeObject:self]; }
@end

@implementation NSScreen
SHIM_RESOLVE
+ (instancetype)mainScreen { static NSScreen *s; if (!s) s = [NSScreen new]; return s; }
+ (NSArray *)screens { return @[[self mainScreen]]; }
- (CGRect)frame { return ShimLogicalScreenBounds(); }
- (CGRect)visibleFrame { return [self frame]; }
- (NSDictionary *)deviceDescription { return @{@"NSScreenNumber": @1, @"NSDeviceSize": [NSValue valueWithCGSize:[self frame].size]}; }
- (NSString *)localizedName { return @"iPad"; }
- (NSInteger)maximumFramesPerSecond {
    UIScreen *s = gRootVC.view.window.windowScene.screen ?: UIScreen.mainScreen;
    return s.maximumFramesPerSecond > 0 ? s.maximumFramesPerSecond : 60;
}
- (CGFloat)maximumExtendedDynamicRangeColorComponentValue { return 1.0; }
- (CGFloat)maximumPotentialExtendedDynamicRangeColorComponentValue { return 1.0; }
- (NSTimeInterval)minimumRefreshInterval { return 1.0 / MAX(24, [self maximumFramesPerSecond]); }
- (NSTimeInterval)maximumRefreshInterval { return 1.0 / 24; }  // ProMotion lower bound
- (NSTimeInterval)displayUpdateGranularity { return 0; }
- (CGFloat)maximumReferenceExtendedDynamicRangeColorComponentValue { return 0; }
- (NSEdgeInsets_)safeAreaInsets { return (NSEdgeInsets_){0, 0, 0, 0}; }
- (CGFloat)backingScaleFactor {
    return ShimDisplayScale();
}
- (CGRect)convertRectToBacking:(CGRect)r {
    CGFloat s = [self backingScaleFactor];
    return CGRectMake(r.origin.x * s, r.origin.y * s, r.size.width * s, r.size.height * s);
}
- (CGRect)convertRectFromBacking:(CGRect)r {
    CGFloat s = [self backingScaleFactor];
    return s > 0 ? CGRectMake(r.origin.x / s, r.origin.y / s, r.size.width / s, r.size.height / s) : r;
}
@end

// MARK: NSApplication

@interface NSWindowController : NSResponder
@property (nonatomic, strong) NSWindow *window;
@end

@implementation NSWindowController
SHIM_RESOLVE
- (instancetype)initWithWindow:(NSWindow *)w { if ((self = [super init])) { _window = w; w.windowController = self; } return self; }
- (instancetype)init { return [self initWithWindow:nil]; }
- (void)setWindow:(NSWindow *)w { _window = w; w.windowController = self; }
- (void)showWindow:(id)sender { [_window makeKeyAndOrderFront:sender]; }
- (void)close { [_window close]; }
- (BOOL)isWindowLoaded { return _window != nil; }
- (void)loadWindow {}
- (void)windowDidLoad {}
- (void)windowWillLoad {}
@end

@interface NSApplication : NSResponder
@property (nonatomic, weak) id delegate;
@end

// MARK: games with their own main loop (Cyberpunk): UIKit on its own stack
// UIApplicationMain never returns, but such games call nextEventMatchingMask: from deep inside
// their loop. On the first poll we start UIKit on a separate 8 MB stack; once its scene is up we
// switch back to the game's stack. UIKit's stack stays parked for good (as UIApplicationMain would);
// later polls pump the main run loop, which is per thread, so UIKit keeps working.

typedef struct { uint64_t x19_x30[12], sp, d8_d15[8]; } ShimContext;
void ShimContextSwitch(ShimContext *save, const ShimContext *load);
__asm__(".text\n.p2align 2\n.private_extern _ShimContextSwitch\n_ShimContextSwitch:\n"
        "stp x19, x20, [x0, #0]\n stp x21, x22, [x0, #16]\n stp x23, x24, [x0, #32]\n"
        "stp x25, x26, [x0, #48]\n stp x27, x28, [x0, #64]\n stp x29, x30, [x0, #80]\n"
        "mov x9, sp\n str x9, [x0, #96]\n"
        "stp d8, d9, [x0, #104]\n stp d10, d11, [x0, #120]\n stp d12, d13, [x0, #136]\n stp d14, d15, [x0, #152]\n"
        "ldp x19, x20, [x1, #0]\n ldp x21, x22, [x1, #16]\n ldp x23, x24, [x1, #32]\n"
        "ldp x25, x26, [x1, #48]\n ldp x27, x28, [x1, #64]\n ldp x29, x30, [x1, #80]\n"
        "ldr x9, [x1, #96]\n mov sp, x9\n"
        "ldp d8, d9, [x1, #104]\n ldp d10, d11, [x1, #120]\n ldp d12, d13, [x1, #136]\n ldp d14, d15, [x1, #152]\n"
        "ret\n");

static ShimContext gGameContext, gUIKitContext;
static BOOL gPolling;                           // a game polls: input is queued, not dispatched
static NSMutableArray<NSEvent *> *gEventQueue;
static BOOL gUIKitStarted, gUIKitOnFiber, gMacLaunchTriggered, gAppStopped;
static char gGuestImagePath[PATH_MAX];
static NSEvent *gCurrentEvent;
static NSUInteger gPresentationOptions;
static void ShimRunMacLaunchSequence(void);

static void ShimUIKitFiberMain(void) {
    UIApplicationMain(*_NSGetArgc(), *_NSGetArgv(), @"UIApplication", @"ShimAppDelegate");
    abort();  // UIApplicationMain never returns
}

static void ShimStartUIKitOnFiber(void) {
    if (gUIKitStarted || UIApplication.sharedApplication != nil) {
        gUIKitStarted = YES;
        gPolling = YES;
        if (!gEventQueue) gEventQueue = [NSMutableArray new];
        return;
    }
    NSLog(@"SHIM game polls for events: starting UIKit on its own stack");
    gUIKitStarted = gUIKitOnFiber = gPolling = YES;
    if (!gEventQueue) gEventQueue = [NSMutableArray new];
    size_t size = 8 << 20, guard = 16 << 10;
    char *stack = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (stack == MAP_FAILED) abort();
    mprotect(stack, guard, PROT_NONE);  // overflow guard at the bottom
    memset(&gUIKitContext, 0, sizeof gUIKitContext);
    gUIKitContext.x19_x30[11] = (uint64_t)ShimUIKitFiberMain;  // x30: "return" into the fiber
    gUIKitContext.sp = ((uint64_t)stack + size) & ~15ULL;
    ShimContextSwitch(&gGameContext, &gUIKitContext);  // back here once the scene is up
}

// Called on UIKit's stack once launch work is done: park it and resume the game.
static void ShimYieldToGame(void) {
    static BOOL yielded;
    if (!gUIKitOnFiber || yielded) return;
    yielded = YES;
    NSLog(@"SHIM UIKit up: resuming the game's loop");
    ShimContextSwitch(&gUIKitContext, &gGameContext);
}

static NSEvent *ShimTakeEvent(uint64_t mask, BOOL dequeue) {
    for (NSUInteger i = 0; i < gEventQueue.count; i++) {
        NSEvent *e = gEventQueue[i];
        if (!(mask & (1ULL << e.type))) continue;
        if (!dequeue) return e;
        [gEventQueue removeObjectAtIndex:i--];
        for (NSArray *m in [gMonitors copy]) {  // local monitors see events as they are dequeued
            if (!([m[0] unsignedLongLongValue] & (1ULL << e.type))) continue;
            e = ((NSEvent *(^)(NSEvent *))m[1])(e);
            if (!e) break;
        }
        if (e) return e;
    }
    return nil;
}

@implementation NSApplication
SHIM_RESOLVE
+ (instancetype)sharedApplication {
    if (!NSApp) { NSApp = [self new]; gWindows = [NSMutableArray new]; }
    return NSApp;
}
- (BOOL)setActivationPolicy:(NSInteger)policy { return YES; }
- (void)activateIgnoringOtherApps:(BOOL)flag {}
- (void)finishLaunching {}
- (NSArray *)windows { return gWindows; }
- (void)terminate:(id)sender { exit(0); }
- (void)sendEvent:(NSEvent *)e { [e.window sendEvent:e]; }
- (NSWindow *)keyWindow { return gWindows.lastObject; }
- (NSWindow *)mainWindow { return gWindows.lastObject; }
- (void)run {
    if (gUIKitStarted || UIApplication.sharedApplication != nil) {
        gUIKitStarted = YES;
        gAppStopped = NO;
        if (!gMacLaunchTriggered) {
            CFRunLoopTimerRef t = CFRunLoopTimerCreateWithHandler(NULL, CFAbsoluteTimeGetCurrent(), 0, 0, 0,
                                                                  ^(__unused CFRunLoopTimerRef timer) {
                ShimRunMacLaunchSequence();
            });
            CFRunLoopAddTimer(CFRunLoopGetMain(), t, kCFRunLoopCommonModes);
            CFRelease(t);
        }
        while (!gAppStopped) {  // UIKit already up (game polled first or container host)
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.25, false);
        }
        return;
    }
    NSLog(@"SHIM -[NSApplication run] -> UIApplicationMain");
    UIApplicationMain(*_NSGetArgc(), *_NSGetArgv(), @"UIApplication", @"ShimAppDelegate");  // Info.plist NSPrincipalClass is the Mac app class
}
- (BOOL)isRunning { return gUIKitStarted; }
- (NSUInteger)presentationOptions { return gPresentationOptions; }
- (void)setPresentationOptions:(NSUInteger)o { gPresentationOptions = o; }
- (BOOL)isActive { return YES; }
- (void)stop:(id)sender {
    (void)sender;
    gAppStopped = YES;
    CFRunLoopStop(CFRunLoopGetMain());
}
- (void)updateWindows {}
- (NSEvent *)currentEvent { return gCurrentEvent; }
- (void)postEvent:(NSEvent *)e atStart:(BOOL)atStart {
    if (!gEventQueue) gEventQueue = [NSMutableArray new];
    if (atStart) [gEventQueue insertObject:e atIndex:0]; else [gEventQueue addObject:e];
}
- (void)discardEventsMatchingMask:(uint64_t)mask beforeEvent:(NSEvent *)last {
    NSIndexSet *drop = [gEventQueue indexesOfObjectsPassingTest:^BOOL(NSEvent *e, NSUInteger i, BOOL *stop) {
        if (e == last) { *stop = YES; return NO; }
        return (mask & (1ULL << e.type)) != 0;
    }];
    [gEventQueue removeObjectsAtIndexes:drop];
}
- (NSEvent *)nextEventMatchingMask:(uint64_t)mask untilDate:(NSDate *)date inMode:(NSString *)mode dequeue:(BOOL)dequeue {
    if (!gUIKitStarted) ShimStartUIKitOnFiber();
    if (!gPolling) { gPolling = YES; if (!gEventQueue) gEventQueue = [NSMutableArray new]; }
    NSEvent *e = ShimTakeEvent(mask, dequeue);
    NSTimeInterval wait = date ? date.timeIntervalSinceNow : 0;
    while (!e || ShimBgGateIsBlocked()) {  // let iOS deliver input and suspend the frame loop cleanly when backgrounded
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, MAX(0, MIN(ShimBgGateIsBlocked() ? 0.05 : wait, 0.25)), true);
        if (ShimBgGateIsBlocked()) continue;
        e = ShimTakeEvent(mask, dequeue);
        wait = date ? date.timeIntervalSinceNow : 0;
        if (wait <= 0) break;
    }
    if (e && dequeue) gCurrentEvent = e;
    static unsigned polls, delivered; static CFAbsoluteTime last;
    polls++; if (e && dequeue) delivered++;
    if (CFAbsoluteTimeGetCurrent() - last > 5) {  // is input reaching a polling game?
        NSLog(@"SHIM polls=%u delivered=%u queued=%lu (last 5 s)", polls, delivered, (unsigned long)gEventQueue.count);
        polls = delivered = 0; last = CFAbsoluteTimeGetCurrent();
    }
    return e;
}
@end

// Delegate class from the main nib's source XML (designable.nib), e.g. Unity's PlayerAppDelegate.
// The class in the main executable that adopts NSApplicationDelegate (matched by protocol name).
static NSString *ExeDelegateClass(void) {
    unsigned n = 0;
    const char *img = gGuestImagePath[0] ? gGuestImagePath : _dyld_get_image_name(0);
    const char **names = objc_copyClassNamesForImage(img, &n);
    if ((!names || n == 0) && gGuestImagePath[0]) {
        free(names);
        names = NULL;
        n = 0;
        const char *slash = strrchr(gGuestImagePath, '/');
        size_t slen = slash ? strlen(slash) : 0;
        uint32_t count = _dyld_image_count();
        for (uint32_t k = 0; k < count; k++) {
            const char *cand = _dyld_get_image_name(k);
            if (!cand) continue;
            size_t clen = strlen(cand);
            if (!strcmp(cand, gGuestImagePath) || (slash && clen >= slen && !strcmp(cand + clen - slen, slash))) {
                names = objc_copyClassNamesForImage(cand, &n);
                if (names && n > 0) break;
                free(names);
                names = NULL;
                n = 0;
            }
        }
    }
    NSString *found = nil;
    for (unsigned i = 0; i < n && !found; i++) {
        unsigned pc = 0;
        Protocol * __unsafe_unretained *ps = class_copyProtocolList(objc_getClass(names[i]), &pc);
        for (unsigned j = 0; j < pc; j++)
            if (!strcmp(protocol_getName(ps[j]), "NSApplicationDelegate")) found = @(names[i]);
        free(ps);
    }
    free(names);
    if (!found) {
        const char *bundlePath = NSBundle.mainBundle.bundlePath.fileSystemRepresentation;
        size_t blen = bundlePath ? strlen(bundlePath) : 0;
        uint32_t count = _dyld_image_count();
        for (uint32_t k = 0; k < count && !found; k++) {
            const char *cand = _dyld_get_image_name(k);
            if (!cand || !blen || !strstr(cand, bundlePath)) continue;
            unsigned cn = 0;
            const char **cnames = objc_copyClassNamesForImage(cand, &cn);
            for (unsigned i = 0; i < cn && !found; i++) {
                unsigned pc = 0;
                Protocol * __unsafe_unretained *ps = class_copyProtocolList(objc_getClass(cnames[i]), &pc);
                for (unsigned j = 0; j < pc; j++)
                    if (!strcmp(protocol_getName(ps[j]), "NSApplicationDelegate")) found = @(cnames[i]);
                free(ps);
            }
            free(cnames);
        }
    }
    return found;
}

static NSString *NibDelegateClass(NSString *nibName) {
    // bundlePath is the Mac root (see RuntimeHooks.m), so this is the Mac app's own nib
    NSString *path = [NSBundle.mainBundle.bundlePath stringByAppendingFormat:@"/Contents/Resources/%@.nib/designable.nib", nibName];
    NSString *xml = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!xml) return ExeDelegateClass();  // compiled nib (a single NIBArchive file, e.g. No Man's Sky)
    NSRegularExpression *outlet = [NSRegularExpression regularExpressionWithPattern:@"<outlet property=\"delegate\" destination=\"([^\"]+)\"" options:0 error:nil];
    NSTextCheckingResult *m = xml ? [outlet firstMatchInString:xml options:0 range:NSMakeRange(0, xml.length)] : nil;
    if (!m) return nil;
    NSString *dest = [xml substringWithRange:[m rangeAtIndex:1]];
    NSString *pattern = [NSString stringWithFormat:@"id=\"%@\"[^>]*customClass=\"([^\"]+)\"", dest];
    NSRegularExpression *obj = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
    NSTextCheckingResult *c = [obj firstMatchInString:xml options:0 range:NSMakeRange(0, xml.length)];
    return c ? [xml substringWithRange:[c rangeAtIndex:1]] : nil;
}

// AppKit's event path: local monitors (may swallow/replace), then -[NSApp sendEvent:].
// Once a game polls (see ShimStartUIKitOnFiber), input is queued for its loop instead.
static void ShimDispatch(NSEvent *e) {
    if (!e.window) e.window = gWindows.lastObject;
    switch (e.type) {
        case NSEventTypeLeftMouseDown:  gPressedMouseButtons |= (1UL << 0); break;
        case NSEventTypeLeftMouseUp:    gPressedMouseButtons &= ~(1UL << 0); break;
        case NSEventTypeRightMouseDown: gPressedMouseButtons |= (1UL << 1); break;
        case NSEventTypeRightMouseUp:   gPressedMouseButtons &= ~(1UL << 1); break;
        case 25 /* NSEventTypeOtherMouseDown */:
            gPressedMouseButtons |= (1UL << MIN(MAX((NSInteger)0, e.buttonNumber), (NSInteger)31)); break;
        case 26 /* NSEventTypeOtherMouseUp */:
            gPressedMouseButtons &= ~(1UL << MIN(MAX((NSInteger)0, e.buttonNumber), (NSInteger)31)); break;
        default: break;
    }
    if (gPolling) { [gEventQueue addObject:e]; return; }
    for (NSArray *m in [gMonitors copy]) {
        if (!([m[0] unsignedLongLongValue] & (1ULL << e.type))) continue;
        e = ((NSEvent *(^)(NSEvent *))m[1])(e);
        if (!e) return;
    }
    [(NSApplication *)NSApp sendEvent:e];
}

__attribute__((visibility("default"))) int NSApplicationMain(int argc, const char *argv[]) {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    Class principal = NSClassFromString(info[@"NSPrincipalClass"]) ?: [NSApplication class];
    NSApplication *app = [principal sharedApplication];
    NSString *delegateName = info[@"SHIMAppDelegate"] ?: NibDelegateClass(info[@"NSMainNibFile"]);
    static id delegate;  // nib top-level objects are retained by the nib owner; keep it alive
    delegate = [NSClassFromString(delegateName) new];
    NSLog(@"SHIM NSApplicationMain principal=%@ delegate=%@ (%@)", NSStringFromClass(principal), delegateName, delegate);
    app.delegate = delegate;
    [app run];
    return 0;
}

// MARK: UIKit side

@interface ShimViewController : GCEventViewController
@end
// USB HID keyboard usage -> macOS virtual key code (kVK_*).
static int ShimMacKeyCode(long hid) {
    static const short letters[26] = {0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6};
    static const short digits[10] = {18, 19, 20, 21, 23, 22, 26, 28, 25, 29};  // 1..9, 0
    static const short fkeys[12] = {122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111};
    if (hid >= 4 && hid <= 29) return letters[hid - 4];
    if (hid >= 30 && hid <= 39) return digits[hid - 30];
    if (hid >= 58 && hid <= 69) return fkeys[hid - 58];
    switch (hid) {
        case 40: return 36;  case 41: return 53;  case 42: return 51;  case 43: return 48;  case 44: return 49;
        case 45: return 27;  case 46: return 24;  case 47: return 33;  case 48: return 30;  case 49: return 42;
        case 50: return 42;  // ISO # / ~
        case 51: return 41;  case 52: return 39;  case 53: return 50;  case 54: return 43;  case 55: return 47;
        case 56: return 44;  case 57: return 57;
        case 70: return 105; // PrintScreen / F13
        case 71: return 107; // ScrollLock / F14
        case 72: return 113; // Pause / F15
        case 73: return 114; // Insert / Help
        case 74: return 115; case 75: return 116; case 76: return 117;
        case 77: return 119; case 78: return 121; case 79: return 124; case 80: return 123; case 81: return 125;
        case 82: return 126;
        case 83: return 71;  // NumLock / Clear
        case 84: return 75;  case 85: return 67;  case 86: return 78;  case 87: return 69;  case 88: return 76;
        case 89: return 83;  case 90: return 84;  case 91: return 85;  case 92: return 86;  case 93: return 87;
        case 94: return 88;  case 95: return 89;  case 96: return 91;  case 97: return 92;  case 98: return 82;
        case 99: return 65;
        case 100: return 10; // ISO Non-US backslash
        case 101: return 110;// Menu / Application
        case 103: return 81; // Keypad =
        case 104: return 105; case 105: return 107; case 106: return 113; case 107: return 106;
        case 108: return 64;  case 109: return 79;  case 110: return 80;  case 111: return 90;
        case 224: return 59; case 225: return 56; case 226: return 58; case 227: return 55;
        case 228: return 62; case 229: return 60; case 230: return 61; case 231: return 54;
    }
    return -1;
}

static NSUInteger ShimMacModifiers(UIKeyModifierFlags f) {
    NSUInteger m = 0;
    if (f & UIKeyModifierAlphaShift) m |= 1 << 16;
    if (f & UIKeyModifierShift) m |= 1 << 17;
    if (f & UIKeyModifierControl) m |= 1 << 18;
    if (f & UIKeyModifierAlternate) m |= 1 << 19;
    if (f & UIKeyModifierCommand) m |= 1 << 20;
    return m;
}

@implementation ShimViewController
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (BOOL)canBecomeFirstResponder { return YES; }
- (void)viewDidLoad {
    [super viewDidLoad];
    self.controllerUserInteractionEnabled = NO;
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    self.controllerUserInteractionEnabled = NO;
    [self becomeFirstResponder];
}
- (void)sendPresses:(NSSet<UIPress *> *)presses down:(BOOL)down {
    for (UIPress *press in presses) {
        UIKey *key = press.key;
        if (!key) continue;
        int code = ShimMacKeyCode(key.keyCode);
        if (code < 0) continue;
        NSUInteger before = gModifiers;
        gModifiers = ShimMacModifiers(key.modifierFlags);
        BOOL modifierKey = key.keyCode >= 224 && key.keyCode <= 231;
        NSEvent *e = [NSEvent new];
        e.type = modifierKey ? NSEventTypeFlagsChanged : (down ? NSEventTypeKeyDown : NSEventTypeKeyUp);
        if (modifierKey && before == gModifiers) continue;
        e.keyCode = code;
        e.characters = key.characters;
        e.charactersIgnoringModifiers = key.charactersIgnoringModifiers;
        e.modifierFlags = gModifiers;
        e.timestamp = press.timestamp;
        e.locationInWindow = gMouse;
        ShimDispatch(e);
    }
}
- (void)pressesBegan:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { [self sendPresses:p down:YES]; }
- (void)pressesEnded:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { [self sendPresses:p down:NO]; }
- (void)pressesCancelled:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { [self sendPresses:p down:NO]; }
@end

@interface ShimAppDelegate : UIResponder <UIApplicationDelegate>
@end
@interface ShimSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end
@implementation ShimAppDelegate
- (UISceneConfiguration *)application:(UIApplication *)application
configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession
                             options:(UISceneConnectionOptions *)options {
    UISceneConfiguration *cfg = [[UISceneConfiguration alloc] initWithName:nil sessionRole:connectingSceneSession.role];
    cfg.delegateClass = ShimSceneDelegate.class;
    return cfg;
}
@end

// Foreground/background -> the Mac app-activation notifications games pause/resume on.
static void ShimPostApp(NSString *name, SEL delegateSel) {
    NSApplication *app = NSApp;
    NSNotification *n = [NSNotification notificationWithName:name object:app];
    id del = app.delegate;
    if (del && class_getInstanceMethod(object_getClass(del), delegateSel) != NULL)
        ((void (*)(id, SEL, id))objc_msgSend)(del, delegateSel, n);
    [NSNotificationCenter.defaultCenter postNotification:n];
}

static void ShimCallAppDelegate(NSString *name, SEL delegateSel) {
    NSApplication *app = NSApp;
    id del = app.delegate;
    if (del && class_getInstanceMethod(object_getClass(del), delegateSel) != NULL)
        ((void (*)(id, SEL, id))objc_msgSend)(del, delegateSel, [NSNotification notificationWithName:name object:app]);
}

static void ShimNotifyAllWindows(NSString *suffix) {
    for (NSWindow *w in [gWindows copy]) ShimNotify(w, suffix);
}

static void ShimRunMacLaunchSequence(void) {
    if (gMacLaunchTriggered) return;
    gMacLaunchTriggered = YES;
    NSApplication *app = NSApp;
    NSNotification *will = [NSNotification notificationWithName:NSApplicationWillFinishLaunchingNotification object:app];
    NSNotification *did = [NSNotification notificationWithName:NSApplicationDidFinishLaunchingNotification object:app];
    if ([app.delegate respondsToSelector:@selector(applicationWillFinishLaunching:)])
        [app.delegate performSelector:@selector(applicationWillFinishLaunching:) withObject:will];
    [NSNotificationCenter.defaultCenter postNotification:will];
    if ([app.delegate respondsToSelector:@selector(applicationDidFinishLaunching:)])
        [app.delegate performSelector:@selector(applicationDidFinishLaunching:) withObject:did];
    [NSNotificationCenter.defaultCenter postNotification:did];
    // macOS activates the app after launch; the scene became active before the game's launch code
    // registered for it (No Man's Sky ignores input until it hears this).
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
        ShimPostApp(@"NSApplicationWillBecomeActiveNotification", @selector(applicationWillBecomeActive:));
        ShimPostApp(@"NSApplicationDidBecomeActiveNotification", @selector(applicationDidBecomeActive:));
        ShimWorkspaceActivation(YES);
        for (NSWindow *w in gWindows) {  // likewise window focus (No Man's Sky: NSWindowDidBecomeKeyNotification)
            ShimNotify(w, @"DidBecomeMain");
            ShimNotify(w, @"DidBecomeKey");
        }
    }
    // iOS announces already-paired controllers early in launch, before games that register in
    // applicationDidFinishLaunching (Cyberpunk) are listening. Replay them a few seconds later,
    // once the game's loop (and its input system) is running, as a Mac would deliver them.
    NSNumber *replay = NSBundle.mainBundle.infoDictionary[@"SHIMControllerReplay"];
    if (!replay || replay.boolValue) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        for (GCController *c in GCController.controllers) {
            NSLog(@"SHIM replaying controller connect for %@", c.vendorName);
            [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidConnectNotification object:c];
        }
        for (GCMouse *m in GCMouse.mice)
            [NSNotificationCenter.defaultCenter postNotificationName:GCMouseDidConnectNotification object:m];
    });
    // Games with their own loop: hand the thread back (no-op otherwise). Not from here: this runs
    // inside a main-queue block, and parking the stack mid-block would wedge the main queue for
    // good (GameController and other main-queue deliveries would never arrive). A run-loop timer
    // callout doesn't hold the queue.
    CFRunLoopTimerRef t = CFRunLoopTimerCreateWithHandler(NULL, CFAbsoluteTimeGetCurrent(), 0, 0, 0,
                                                          ^(CFRunLoopTimerRef timer) { ShimYieldToGame(); });
    CFRunLoopAddTimer(CFRunLoopGetMain(), t, kCFRunLoopCommonModes);
    CFRelease(t);
}

static CGPoint gRelativePointerUIKitPt = {-1.0, -1.0};
static __weak id gRelativeLastHost = nil;
static BOOL gRelativeLeftDown = NO;
static BOOL gRelativeRightDown = NO;

static UIWindow *ShimFindActiveUIKitWindow(void) {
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

static void ShimInjectUIKitClickAt(UIWindow *win, CGPoint pt) {
    if (!win) return;
    UIView *hit = [win hitTest:pt withEvent:nil];
    for (UIView *v = hit; v; v = v.superview) {
        if ([v isKindOfClass:[UISwitch class]]) {
            UISwitch *sw = (UISwitch *)v;
            if (sw.enabled) {
                [sw setOn:!sw.isOn animated:YES];
                [sw sendActionsForControlEvents:UIControlEventValueChanged];
            }
            return;
        }
        if ([v isKindOfClass:[UISegmentedControl class]]) {
            UISegmentedControl *seg = (UISegmentedControl *)v;
            if (seg.enabled && seg.numberOfSegments > 0 && seg.bounds.size.width > 1.0) {
                CGPoint local = [win convertPoint:pt toView:seg];
                NSInteger idx = (NSInteger)floor((local.x / seg.bounds.size.width) * (CGFloat)seg.numberOfSegments);
                if (idx < 0) idx = 0;
                if (idx >= (NSInteger)seg.numberOfSegments) idx = (NSInteger)seg.numberOfSegments - 1;
                if ([seg isEnabledForSegmentAtIndex:(NSUInteger)idx]) {
                    seg.selectedSegmentIndex = idx;
                    [seg sendActionsForControlEvents:UIControlEventValueChanged];
                }
            }
            return;
        }
        if ([v isKindOfClass:[UIControl class]]) {
            UIControl *ctrl = (UIControl *)v;
            if (ctrl.enabled) {
                [ctrl sendActionsForControlEvents:UIControlEventTouchUpInside];
            }
            return;
        }
        if ([v isKindOfClass:[UICollectionViewCell class]]) {
            UICollectionViewCell *cell = (UICollectionViewCell *)v;
            for (UIView *sv = v.superview; sv; sv = sv.superview) {
                if ([sv isKindOfClass:[UICollectionView class]]) {
                    UICollectionView *cv = (UICollectionView *)sv;
                    NSIndexPath *ip = [cv indexPathForCell:cell];
                    if (ip) {
                        [cv selectItemAtIndexPath:ip animated:YES scrollPosition:UICollectionViewScrollPositionNone];
                        if ([cv.delegate respondsToSelector:@selector(collectionView:didSelectItemAtIndexPath:)]) {
                            [cv.delegate collectionView:cv didSelectItemAtIndexPath:ip];
                        }
                    }
                    return;
                }
            }
        }
    }
}

static void ShimInjectUIKitScrollAt(UIWindow *win, CGPoint pt, CGFloat scrollDeltaY) {
    if (!win || fabs(scrollDeltaY) < 0.01) return;
    UIView *hit = [win hitTest:pt withEvent:nil];
    for (UIView *v = hit; v; v = v.superview) {
        if ([v isKindOfClass:[UIScrollView class]]) {
            UIScrollView *sv = (UIScrollView *)v;
            if (sv.scrollEnabled && sv.contentSize.height > sv.bounds.size.height + 1.0) {
                UIEdgeInsets ins = sv.adjustedContentInset;
                CGFloat minY = -ins.top;
                CGFloat maxY = fmax(minY, sv.contentSize.height + ins.bottom - sv.bounds.size.height);
                CGFloat nextY = fmin(maxY, fmax(minY, sv.contentOffset.y - scrollDeltaY * 6.0));
                [sv setContentOffset:CGPointMake(sv.contentOffset.x, nextY) animated:NO];
                return;
            }
        }
    }
}

// action: 0 = move/drag, 1 = left down, 2 = left up, 3 = right down, 4 = right up, 5 = scroll
__attribute__((visibility("default")))
void ShimInjectRelativePointerEvent(CGFloat dxPts, CGFloat dyPts, int action, CGFloat scrollDeltaY, CGPoint *outUIKitPoint) {
    NSWindow *w = gWindows.lastObject;
    ShimHostView *host = w ? w.contentView.hostView : nil;
    if (!host) {
        UIWindow *keyWin = ShimFindActiveUIKitWindow();
        if (!keyWin || keyWin.bounds.size.width <= 1.0 || keyWin.bounds.size.height <= 1.0) {
            if (outUIKitPoint) *outUIKitPoint = CGPointZero;
            return;
        }
        CGSize winSize = keyWin.bounds.size;
        if (gRelativeLastHost != keyWin || gRelativePointerUIKitPt.x < 0.0 || gRelativePointerUIKitPt.y < 0.0 ||
            gRelativePointerUIKitPt.x >= winSize.width || gRelativePointerUIKitPt.y >= winSize.height) {
            gRelativeLastHost = keyWin;
            gRelativePointerUIKitPt = CGPointMake(winSize.width * 0.5, winSize.height * 0.5);
        }
        CGFloat nx = fmin(winSize.width - 1.0, fmax(0.0, gRelativePointerUIKitPt.x + dxPts));
        CGFloat ny = fmin(winSize.height - 1.0, fmax(0.0, gRelativePointerUIKitPt.y + dyPts));
        gRelativePointerUIKitPt = CGPointMake(nx, ny);
        if (outUIKitPoint) *outUIKitPoint = gRelativePointerUIKitPt;
        if (action == 1) {
            gRelativeLeftDown = YES;
        } else if (action == 2) {
            if (gRelativeLeftDown) {
                gRelativeLeftDown = NO;
                ShimInjectUIKitClickAt(keyWin, gRelativePointerUIKitPt);
            }
        } else if (action == 3) {
            gRelativeRightDown = YES;
        } else if (action == 4) {
            gRelativeRightDown = NO;
        } else if (action == 5) {
            ShimInjectUIKitScrollAt(keyWin, gRelativePointerUIKitPt, scrollDeltaY);
        }
        return;
    }
    CGSize hostSize = host.bounds.size;
    if (hostSize.width <= 1.0 || hostSize.height <= 1.0) {
        if (outUIKitPoint) *outUIKitPoint = CGPointZero;
        return;
    }

    if (gRelativeLastHost != host || gRelativePointerUIKitPt.x < 0.0 || gRelativePointerUIKitPt.y < 0.0) {
        gRelativeLastHost = host;
        gRelativePointerUIKitPt = CGPointMake(hostSize.width * 0.5, hostSize.height * 0.5);
    }

    CGFloat nx = gRelativePointerUIKitPt.x + dxPts;
    CGFloat ny = gRelativePointerUIKitPt.y + dyPts;
    if (nx < 0.0) nx = 0.0;
    if (nx > hostSize.width - 1.0) nx = hostSize.width - 1.0;
    if (ny < 0.0) ny = 0.0;
    if (ny > hostSize.height - 1.0) ny = hostSize.height - 1.0;
    gRelativePointerUIKitPt = CGPointMake(nx, ny);
    if (outUIKitPoint) *outUIKitPoint = gRelativePointerUIKitPt;

    if (!host.pointerInside) {
        host.pointerInside = YES;
        NSEvent *enter = [host eventOfType:8 /* NSEventTypeMouseEntered */ at:gRelativePointerUIKitPt];
        if ([host.nsView respondsToSelector:@selector(mouseEntered:)]) {
            [host.nsView performSelector:@selector(mouseEntered:) withObject:enter];
        }
    }

    NSEvent *e = nil;
    switch (action) {
        case 1:
            gRelativeLeftDown = YES;
            e = [host eventOfType:NSEventTypeLeftMouseDown at:gRelativePointerUIKitPt];
            e.clickCount = 1;
            e.buttonNumber = 0;
            break;
        case 2:
            if (!gRelativeLeftDown) return;
            gRelativeLeftDown = NO;
            e = [host eventOfType:NSEventTypeLeftMouseUp at:gRelativePointerUIKitPt];
            e.clickCount = 1;
            e.buttonNumber = 0;
            break;
        case 3:
            gRelativeRightDown = YES;
            e = [host eventOfType:NSEventTypeRightMouseDown at:gRelativePointerUIKitPt];
            e.clickCount = 1;
            e.buttonNumber = 1;
            break;
        case 4:
            if (!gRelativeRightDown) return;
            gRelativeRightDown = NO;
            e = [host eventOfType:NSEventTypeRightMouseUp at:gRelativePointerUIKitPt];
            e.clickCount = 1;
            e.buttonNumber = 1;
            break;
        case 5:
            e = [host eventOfType:NSEventTypeScrollWheel at:gRelativePointerUIKitPt];
            e.scrollingDeltaX = e.deltaX = 0.0;
            e.scrollingDeltaY = e.deltaY = scrollDeltaY;
            e.hasPreciseScrollingDeltas = YES;
            break;
        default: {
            NSEventType moveType = NSEventTypeMouseMoved;
            NSInteger btn = 0;
            if (gRelativeLeftDown) {
                moveType = NSEventTypeLeftMouseDragged;
                btn = 0;
            } else if (gRelativeRightDown) {
                moveType = NSEventTypeRightMouseDragged;
                btn = 1;
            }
            e = [host eventOfType:moveType at:gRelativePointerUIKitPt];
            e.buttonNumber = btn;
            e.deltaX = dxPts;
            e.deltaY = dyPts;
            break;
        }
    }
    if (e) ShimDispatch(e);
}

__attribute__((visibility("default")))
void ShimSetGuestImagePath(const char *guestImagePath) {
    if (guestImagePath && guestImagePath[0]) {
        char resolved[PATH_MAX];
        const char *use = realpath(guestImagePath, resolved) ? resolved : guestImagePath;
        strlcpy(gGuestImagePath, use, sizeof gGuestImagePath);
    } else {
        gGuestImagePath[0] = 0;
    }
}

static void ShimWireGCMouseFallback(GCMouse *mouse) {
    GCMouseInput *mi = mouse.mouseInput;
    if (!mi) return;
    static NSTimeInterval gGcDownTime[2];
    static BOOL gGcDownActive[2];
    static void (^const emitBtn)(NSInteger, BOOL) = ^(NSInteger btn, BOOL pressed) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSTimeInterval now = CACurrentMediaTime();
            // Dedup when UIKit indirect touch already handled the same click.
            if (pressed && (gTouchMouseDown || (now - gLastTouchClickTime) < 0.025)) return;
            if (!pressed && !gGcDownActive[btn]) return;
            NSEvent *e = [NSEvent new];
            e.window = gWindows.lastObject;
            e.locationInWindow = gMouse;
            e.timestamp = NSProcessInfo.processInfo.systemUptime;
            e.modifierFlags = gModifiers | gStickyModifiers;
            e.clickCount = 1;
            e.buttonNumber = btn;
            if (pressed) {
                gGcDownActive[btn] = YES;
                gGcDownTime[btn] = now;
                e.type = (btn == 1) ? NSEventTypeRightMouseDown : NSEventTypeLeftMouseDown;
                ShimDispatch(e);
            } else {
                NSTimeInterval elapsed = now - gGcDownTime[btn];
                NSTimeInterval delay = elapsed < kShimMinClickHoldSeconds ? (kShimMinClickHoldSeconds - elapsed) : 0;
                void (^sendUp)(void) = ^{
                    if (!gGcDownActive[btn]) return;
                    gGcDownActive[btn] = NO;
                    NSEvent *up = [NSEvent new];
                    up.window = gWindows.lastObject;
                    up.locationInWindow = gMouse;
                    up.timestamp = NSProcessInfo.processInfo.systemUptime;
                    up.modifierFlags = gModifiers | gStickyModifiers;
                    up.clickCount = 1;
                    up.buttonNumber = btn;
                    up.type = (btn == 1) ? NSEventTypeRightMouseUp : NSEventTypeLeftMouseUp;
                    ShimDispatch(up);
                };
                if (delay > 0) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), sendUp);
                else sendUp();
            }
        });
    };
    if (mi.leftButton) {
        mi.leftButton.pressedChangedHandler = ^(GCControllerButtonInput *b, float value, BOOL pressed) {
            (void)b; (void)value;
            emitBtn(gRightClickMode ? 1 : 0, pressed);
        };
    }
    if (mi.rightButton) {
        mi.rightButton.pressedChangedHandler = ^(GCControllerButtonInput *b, float value, BOOL pressed) {
            (void)b; (void)value;
            emitBtn(1, pressed);
        };
    }
}

static BOOL gShimGuestIsActive = YES;
static BOOL gShimGuestIsBackgrounded = NO;

static void ShimDeliverGuestWillResignActive(void) {
    if (!gShimGuestIsActive) return;
    gShimGuestIsActive = NO;
    ShimPostApp(@"NSApplicationWillResignActiveNotification", @selector(applicationWillResignActive:));
    ShimPostApp(@"NSApplicationDidResignActiveNotification", @selector(applicationDidResignActive:));
    ShimWorkspaceActivation(NO);
    ShimNotifyAllWindows(@"DidResignKey");
    ShimNotifyAllWindows(@"DidResignMain");
}

static void ShimDeliverGuestDidEnterBackground(const char *reason) {
    if (gShimGuestIsBackgrounded) {
        ShimBgGateEnter(reason);
        return;
    }
    if (gShimGuestIsActive) {
        ShimDeliverGuestWillResignActive();
    }
    gShimGuestIsBackgrounded = YES;
    for (NSWindow *w in [gWindows copy]) w.miniaturized = YES;
    ShimNotifyAllWindows(@"DidMiniaturize");
    ShimPostApp(@"NSApplicationWillHideNotification", @selector(applicationWillHide:));
    ShimPostApp(@"NSApplicationDidHideNotification", @selector(applicationDidHide:));
    ShimCallAppDelegate(@"UIApplicationDidEnterBackgroundNotification", @selector(applicationDidEnterBackground:));
    ShimBgGateEnter(reason);
}

static void ShimDeliverGuestWillEnterForeground(const char *reason) {
    ShimBgGateLeave(reason);
    if (!gShimGuestIsBackgrounded) return;
    gShimGuestIsBackgrounded = NO;
    ShimPostApp(@"NSApplicationWillUnhideNotification", @selector(applicationWillUnhide:));
    ShimPostApp(@"NSApplicationDidUnhideNotification", @selector(applicationDidUnhide:));
    ShimCallAppDelegate(@"UIApplicationWillEnterForegroundNotification", @selector(applicationWillEnterForeground:));
    for (NSWindow *w in [gWindows copy]) w.miniaturized = NO;
    ShimNotifyAllWindows(@"DidDeminiaturize");
}

static void ShimDeliverGuestDidBecomeActive(const char *reason) {
    ShimBgGateLeave(reason);
    if (gShimGuestIsBackgrounded) {
        ShimDeliverGuestWillEnterForeground(reason);
    }
    if (gShimGuestIsActive) return;
    gShimGuestIsActive = YES;
    ShimPostApp(@"NSApplicationWillBecomeActiveNotification", @selector(applicationWillBecomeActive:));
    ShimPostApp(@"NSApplicationDidBecomeActiveNotification", @selector(applicationDidBecomeActive:));
    ShimWorkspaceActivation(YES);
    ShimNotifyAllWindows(@"DidBecomeMain");
    ShimNotifyAllWindows(@"DidBecomeKey");
}

__attribute__((visibility("default")))
void ShimAttachGameHostWindow(UIWindow *window, const char *guestImagePath) {
    ShimSetGuestImagePath(guestImagePath);
    gMacLaunchTriggered = NO;
    gAppStopped = NO;
    gPolling = NO;
    if (window.rootViewController.presentedViewController) {
        [window.rootViewController dismissViewControllerAnimated:NO completion:nil];
    }
    gRootVC = [ShimViewController new];
    gRootVC.view.backgroundColor = UIColor.blackColor;
    window.rootViewController = gRootVC;
    [window makeKeyAndVisible];
    ShimSetActiveGameScreen(window.windowScene.screen);
    if ([window.windowScene.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) {
        ShimRegisterExternalAccessoryOnVC(gRootVC);
    }
    ShimRefreshScreenSnapshotNow();
    ShimNS2BootIfEnabled();
    for (NSWindow *w in gWindows) ShimAttach(w);
    gUIKitStarted = YES;

    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ShimBgGateSetAppKitManaged(YES);
        for (GCMouse *m in GCMouse.mice) ShimWireGCMouseFallback(m);
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserverForName:GCMouseDidConnectNotification object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *n) {
            if ([n.object isKindOfClass:GCMouse.class]) ShimWireGCMouseFallback((GCMouse *)n.object);
        }];
        [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *n) {
            ShimDeliverGuestWillResignActive();
        }];
        [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *n) {
            ShimDeliverGuestDidEnterBackground("appkit-didEnterBackground");
        }];
        [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *n) {
            ShimDeliverGuestWillEnterForeground("appkit-willEnterForeground");
        }];
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *n) {
            ShimDeliverGuestDidBecomeActive("appkit-didBecomeActive");
        }];
        [nc addObserverForName:UIApplicationWillTerminateNotification object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *n) {
            if (ShimBgGateIsBlocked()) return;
            ShimPostApp(@"NSApplicationWillTerminateNotification", @selector(applicationWillTerminate:));
        }];
    });
    [NSNotificationCenter.defaultCenter postNotificationName:@"SHIMOverlayBringToFrontNotification" object:nil];
}

__attribute__((visibility("default")))
void ShimTriggerColdBootLaunchSequence(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        ShimRunMacLaunchSequence();
    });
}

@implementation ShimSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    gRootVC = [ShimViewController new];
    gRootVC.view.backgroundColor = UIColor.blackColor;
    self.window.rootViewController = gRootVC;
    [self.window makeKeyAndVisible];
    ShimRegisterExternalAccessoryOnVC(gRootVC);
    ShimBgGateSetAppKitManaged(YES);
    ShimNS2BootIfEnabled();
    for (NSWindow *w in gWindows) ShimAttach(w);

    static BOOL launched;
    if (launched) return;
    launched = YES;
    // Run the Mac app's launch code after the scene is up: iOS kills apps whose first scene
    // takes ~20 s to connect, and Mac games do heavy setup in applicationDidFinishLaunching.
    dispatch_async(dispatch_get_main_queue(), ^{ [self finishMacLaunch]; });
}

- (void)sceneWillResignActive:(UIScene *)scene {
    NSLog(@"SHIM scene sceneWillResignActive (app state %ld)", (long)UIApplication.sharedApplication.applicationState);
    ShimDeliverGuestWillResignActive();
}
- (void)sceneDidEnterBackground:(UIScene *)scene {
    NSLog(@"SHIM scene sceneDidEnterBackground (app state %ld)", (long)UIApplication.sharedApplication.applicationState);
    ShimDeliverGuestDidEnterBackground("scene-didEnterBackground");
}
- (void)sceneWillEnterForeground:(UIScene *)scene {
    NSLog(@"SHIM scene sceneWillEnterForeground (app state %ld)", (long)UIApplication.sharedApplication.applicationState);
    ShimDeliverGuestWillEnterForeground("scene-willEnterForeground");
}
- (void)sceneDidBecomeActive:(UIScene *)scene {
    NSLog(@"SHIM scene sceneDidBecomeActive (app state %ld)", (long)UIApplication.sharedApplication.applicationState);
    ShimDeliverGuestDidBecomeActive("scene-didBecomeActive");
}

- (void)finishMacLaunch {
    ShimRunMacLaunchSequence();
}
@end

// MARK: NSAlert (logged; no UI yet)

@interface NSAlert : NSObject
@property (nonatomic, copy) NSString *messageText;
@property (nonatomic, copy) NSString *informativeText;
@end

__attribute__((visibility("default"))) UIViewController *ShimGetRootVC(void) { return gRootVC; }
__attribute__((visibility("default"))) void ShimSetRightClickMode(BOOL on) { gRightClickMode = on; }
__attribute__((visibility("default"))) BOOL ShimGetRightClickMode(void) { return gRightClickMode; }
__attribute__((visibility("default"))) void ShimSetStickyModifiers(NSUInteger mask) { gStickyModifiers = mask; }
__attribute__((visibility("default"))) NSUInteger ShimGetStickyModifiers(void) { return gStickyModifiers; }

__attribute__((visibility("default")))
void ShimInjectKey(unsigned short keyCode, NSString *chars, BOOL down) {
    NSEvent *e = [NSEvent new];
    e.type = down ? NSEventTypeKeyDown : NSEventTypeKeyUp;
    e.keyCode = keyCode;
    e.characters = chars ?: @"";
    e.charactersIgnoringModifiers = chars ?: @"";
    e.modifierFlags = gModifiers | gStickyModifiers;
    e.timestamp = NSProcessInfo.processInfo.systemUptime;
    e.locationInWindow = gMouse;
    e.window = gWindows.lastObject;
    ShimDispatch(e);
}

static void ShimQADispatchPointer(double nx, double ny, NSEventType type, NSInteger button, CGFloat dx, CGFloat dy) {
    NSWindow *w = gWindows.lastObject;
    ShimHostView *host = w ? w.contentView.hostView : nil;
    UIView *rootView = gRootVC ? gRootVC.view : (UIView *)ShimFindActiveUIKitWindow();
    if (!host) {
        UIWindow *kw = ShimFindActiveUIKitWindow();
        if (kw && type == NSEventTypeLeftMouseUp) {
            CGSize rs = kw.bounds.size;
            ShimInjectUIKitClickAt(kw, CGPointMake(nx * rs.width, ny * rs.height));
        }
        return;
    }
    CGSize rs = rootView ? rootView.bounds.size : host.bounds.size;
    CGPoint screenPt = CGPointMake(nx * rs.width, ny * rs.height);
    CGPoint p = rootView ? [host convertPoint:screenPt fromView:rootView] : screenPt;
    if (!host.pointerInside) {
        host.pointerInside = YES;
        NSEvent *enter = [host eventOfType:8 /* NSEventTypeMouseEntered */ at:p];
        if ([host.nsView respondsToSelector:@selector(mouseEntered:)]) {
            [host.nsView performSelector:@selector(mouseEntered:) withObject:enter];
        }
    }
    NSEvent *e = [host eventOfType:type at:p];
    e.buttonNumber = button;
    e.clickCount = (type == NSEventTypeMouseMoved) ? 0 : 1;
    e.deltaX = dx;
    e.deltaY = dy;
    ShimDispatch(e);
}

__attribute__((constructor)) static void ShimQAInputInit(void) {
    const char *en = getenv("SHIM_QA_INPUT");
    if (!en || strcmp(en, "1") != 0) return;
    NSLog(@"SHIM_QA input bridge enabled");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *cmdPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/.qa_cmd.json"];
        for (;;) {
            usleep(80000);
            NSData *data = [NSData dataWithContentsOfFile:cmdPath];
            if (!data) continue;
            unlink(cmdPath.fileSystemRepresentation);
            id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSArray *ops = [parsed isKindOfClass:NSArray.class] ? parsed
                         : ([parsed isKindOfClass:NSDictionary.class] ? @[parsed] : @[]);
            for (id item in ops) {
                if (![item isKindOfClass:NSDictionary.class]) continue;
                NSDictionary *d = item;
                NSString *op = [d[@"op"] isKindOfClass:NSString.class] ? d[@"op"] : @"";
                if ([op isEqualToString:@"sleep"]) {
                    int ms = [d[@"ms"] intValue];
                    if (ms > 0) usleep((useconds_t)(ms * 1000));
                } else if ([op isEqualToString:@"move"]) {
                    double nx = [d[@"nx"] doubleValue], ny = [d[@"ny"] doubleValue];
                    dispatch_sync(dispatch_get_main_queue(), ^{
                        ShimQADispatchPointer(nx, ny, NSEventTypeMouseMoved, 0, 0.0, 0.0);
                    });
                } else if ([op isEqualToString:@"click"]) {
                    double nx = [d[@"nx"] doubleValue], ny = [d[@"ny"] doubleValue];
                    NSInteger btn = d[@"button"] ? [d[@"button"] integerValue] : 0;
                    int holdMs = d[@"hold_ms"] ? [d[@"hold_ms"] intValue] : 90;
                    NSEventType downT = (btn == 1) ? NSEventTypeRightMouseDown : NSEventTypeLeftMouseDown;
                    NSEventType upT = (btn == 1) ? NSEventTypeRightMouseUp : NSEventTypeLeftMouseUp;
                    dispatch_sync(dispatch_get_main_queue(), ^{
                        ShimQADispatchPointer(nx, ny, NSEventTypeMouseMoved, 0, 0.0, 0.0);
                    });
                    usleep(25000);
                    dispatch_sync(dispatch_get_main_queue(), ^{
                        ShimQADispatchPointer(nx, ny, downT, btn, 0.0, 0.0);
                    });
                    if (holdMs > 0) usleep((useconds_t)(holdMs * 1000));
                    dispatch_sync(dispatch_get_main_queue(), ^{
                        ShimQADispatchPointer(nx, ny, upT, btn, 0.0, 0.0);
                    });
                } else if ([op isEqualToString:@"drag"]) {
                    double x1 = [d[@"nx1"] doubleValue], y1 = [d[@"ny1"] doubleValue];
                    double x2 = [d[@"nx2"] doubleValue], y2 = [d[@"ny2"] doubleValue];
                    int steps = d[@"steps"] ? MAX(1, [d[@"steps"] intValue]) : 12;
                    int stepMs = d[@"step_ms"] ? [d[@"step_ms"] intValue] : 20;
                    NSInteger btn = d[@"button"] ? [d[@"button"] integerValue] : 0;
                    NSEventType downT = (btn == 1) ? NSEventTypeRightMouseDown : NSEventTypeLeftMouseDown;
                    NSEventType dragT = (btn == 1) ? NSEventTypeRightMouseDragged : NSEventTypeLeftMouseDragged;
                    NSEventType upT = (btn == 1) ? NSEventTypeRightMouseUp : NSEventTypeLeftMouseUp;
                    dispatch_sync(dispatch_get_main_queue(), ^{
                        ShimQADispatchPointer(x1, y1, NSEventTypeMouseMoved, 0, 0.0, 0.0);
                        ShimQADispatchPointer(x1, y1, downT, btn, 0.0, 0.0);
                    });
                    double px = x1, py = y1;
                    for (int si = 1; si <= steps; si++) {
                        double t = (double)si / (double)steps;
                        double cx = x1 + (x2 - x1) * t;
                        double cy = y1 + (y2 - y1) * t;
                        double dx = (cx - px) * 1000.0, dy = (cy - py) * 1000.0;
                        px = cx; py = cy;
                        if (stepMs > 0) usleep((useconds_t)(stepMs * 1000));
                        dispatch_sync(dispatch_get_main_queue(), ^{
                            ShimQADispatchPointer(cx, cy, dragT, btn, dx, dy);
                        });
                    }
                    dispatch_sync(dispatch_get_main_queue(), ^{
                        ShimQADispatchPointer(x2, y2, upT, btn, 0.0, 0.0);
                    });
                } else if ([op isEqualToString:@"rmove"]) {
                    double dx = [d[@"dx"] doubleValue], dy = [d[@"dy"] doubleValue];
                    int steps = d[@"steps"] ? MAX(1, [d[@"steps"] intValue]) : 8;
                    int stepMs = d[@"step_ms"] ? [d[@"step_ms"] intValue] : 16;
                    for (int si = 0; si < steps; si++) {
                        dispatch_sync(dispatch_get_main_queue(), ^{
                            ShimInjectRelativePointerEvent(dx / steps, dy / steps, 0, 0.0, NULL);
                        });
                        if (stepMs > 0) usleep((useconds_t)(stepMs * 1000));
                    }
                } else if ([op isEqualToString:@"key"]) {
                    unsigned short code = (unsigned short)[d[@"code"] intValue];
                    NSString *ch = [d[@"chars"] isKindOfClass:NSString.class] ? d[@"chars"] : @"";
                    int holdMs = d[@"hold_ms"] ? [d[@"hold_ms"] intValue] : 120;
                    dispatch_sync(dispatch_get_main_queue(), ^{ ShimInjectKey(code, ch, YES); });
                    if (holdMs > 0) usleep((useconds_t)(holdMs * 1000));
                    dispatch_sync(dispatch_get_main_queue(), ^{ ShimInjectKey(code, ch, NO); });
                } else if ([op isEqualToString:@"key_down"]) {
                    unsigned short code = (unsigned short)[d[@"code"] intValue];
                    NSString *ch = [d[@"chars"] isKindOfClass:NSString.class] ? d[@"chars"] : @"";
                    dispatch_sync(dispatch_get_main_queue(), ^{ ShimInjectKey(code, ch, YES); });
                } else if ([op isEqualToString:@"key_up"]) {
                    unsigned short code = (unsigned short)[d[@"code"] intValue];
                    NSString *ch = [d[@"chars"] isKindOfClass:NSString.class] ? d[@"chars"] : @"";
                    dispatch_sync(dispatch_get_main_queue(), ^{ ShimInjectKey(code, ch, NO); });
                }
            }
            NSLog(@"SHIM_QA executed %lu ops", (unsigned long)ops.count);
        }
    });
}


@implementation NSAlert
SHIM_RESOLVE
- (id)addButtonWithTitle:(NSString *)title { NSLog(@"SHIM NSAlert button: %@", title); return nil; }
- (NSInteger)runModal {
    NSLog(@"SHIM NSAlert runModal: %@ | %@", self.messageText, self.informativeText);
    return 1000;  // NSAlertFirstButtonReturn
}
@end

@interface NSImageRep : NSObject
@property (nonatomic) CGSize size;
@property (nonatomic) NSInteger pixelsWide, pixelsHigh;
@property (nonatomic) BOOL hasAlpha;
@property (nonatomic) NSInteger bitsPerSample;
@property (nonatomic, copy) NSString *colorSpaceName;
@end
@implementation NSImageRep
SHIM_RESOLVE
@end

@interface NSBitmapImageRep : NSImageRep {
    NSMutableData *_bitmapStorage;
}
@property (nonatomic) NSInteger samplesPerPixel, bytesPerRow, bitsPerPixel;
@property (nonatomic) BOOL planar;
@property (nonatomic) NSUInteger bitmapFormat;
@end
@implementation NSBitmapImageRep
SHIM_RESOLVE
- (instancetype)initWithBitmapDataPlanes:(unsigned char **)planes
                              pixelsWide:(NSInteger)width
                              pixelsHigh:(NSInteger)height
                           bitsPerSample:(NSInteger)bps
                         samplesPerPixel:(NSInteger)spp
                                hasAlpha:(BOOL)alpha
                                isPlanar:(BOOL)isPlanar
                          colorSpaceName:(NSString *)colorSpaceName
                            bitmapFormat:(NSUInteger)bitmapFormat
                             bytesPerRow:(NSInteger)rBytes
                            bitsPerPixel:(NSInteger)pBits {
    if ((self = [super init])) {
        self.pixelsWide = MAX(0, width);
        self.pixelsHigh = MAX(0, height);
        self.bitsPerSample = bps > 0 ? bps : 8;
        self.hasAlpha = alpha;
        self.colorSpaceName = colorSpaceName;
        self.size = CGSizeMake(self.pixelsWide, self.pixelsHigh);
        _samplesPerPixel = spp > 0 ? spp : (alpha ? 4 : 3);
        _planar = isPlanar;
        _bitmapFormat = bitmapFormat;
        _bitsPerPixel = pBits > 0 ? pBits : self.bitsPerSample * (isPlanar ? 1 : _samplesPerPixel);
        _bytesPerRow = rBytes > 0 ? rBytes : (self.pixelsWide * _bitsPerPixel + 7) / 8;
        NSUInteger total = (NSUInteger)_bytesPerRow * (NSUInteger)self.pixelsHigh;
        _bitmapStorage = [NSMutableData dataWithLength:MAX(total, (NSUInteger)64)];
        if (planes && planes[0] && total > 0) {
            memcpy(_bitmapStorage.mutableBytes, planes[0], total);
        }
    }
    return self;
}
- (instancetype)initWithBitmapDataPlanes:(unsigned char **)planes
                              pixelsWide:(NSInteger)width
                              pixelsHigh:(NSInteger)height
                           bitsPerSample:(NSInteger)bps
                         samplesPerPixel:(NSInteger)spp
                                hasAlpha:(BOOL)alpha
                                isPlanar:(BOOL)isPlanar
                          colorSpaceName:(NSString *)colorSpaceName
                             bytesPerRow:(NSInteger)rBytes
                            bitsPerPixel:(NSInteger)pBits {
    return [self initWithBitmapDataPlanes:planes pixelsWide:width pixelsHigh:height
                            bitsPerSample:bps samplesPerPixel:spp hasAlpha:alpha
                                 isPlanar:isPlanar colorSpaceName:colorSpaceName
                             bitmapFormat:0 bytesPerRow:rBytes bitsPerPixel:pBits];
}
- (unsigned char *)bitmapData {
    if (!_bitmapStorage) _bitmapStorage = [NSMutableData dataWithLength:64];
    return (unsigned char *)_bitmapStorage.mutableBytes;
}
- (void)getBitmapDataPlanes:(unsigned char **)data {
    if (data) data[0] = [self bitmapData];
}
- (BOOL)isPlanar { return _planar; }
@end

@interface NSImage : NSObject {
    NSMutableArray *_reps;
}
@property (nonatomic) CGSize size;
@end
@implementation NSImage
SHIM_RESOLVE
+ (instancetype)imageNamed:(NSString *)name { return [self new]; }
- (instancetype)initByReferencingFile:(NSString *)fileName {
    if (!fileName || ![NSFileManager.defaultManager fileExistsAtPath:fileName]) return nil;
    return [super init];
}
- (instancetype)initWithContentsOfFile:(NSString *)fileName {
    if (!fileName || ![NSFileManager.defaultManager fileExistsAtPath:fileName]) return nil;
    return [super init];
}
- (instancetype)initWithSize:(CGSize)size {
    if ((self = [super init])) _size = size;
    return self;
}
- (void)addRepresentation:(NSImageRep *)rep {
    if (!rep) return;
    if (!_reps) _reps = [NSMutableArray new];
    [_reps addObject:rep];
}
- (NSArray *)representations {
    if (_reps.count) return [_reps copy];
    NSImageRep *rep = [NSImageRep new];
    rep.size = _size;
    return @[rep];
}
- (BOOL)isValid { return YES; }
@end

@interface NSTextInputContext : NSObject
+ (instancetype)currentInputContext;
- (void)activate;
- (void)deactivate;
- (void)invalidateCharacterCoordinates;
- (BOOL)handleEvent:(NSEvent *)event;
@end
@implementation NSTextInputContext
SHIM_RESOLVE
+ (instancetype)currentInputContext {
    static NSTextInputContext *ctx;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ ctx = [NSTextInputContext new]; });
    return ctx;
}
- (void)activate {
    ShimCallSetSoftKeyboardVisible(YES, YES);
}
- (void)deactivate {
    ShimCallSetSoftKeyboardVisible(NO, YES);
}
- (void)invalidateCharacterCoordinates {}
- (BOOL)handleEvent:(NSEvent *)event {
    (void)event;
    return NO;
}
@end

@interface NSCursor : NSObject
@property (nonatomic, strong) NSImage *image;
@property (nonatomic) CGPoint hotSpot;
@property (nonatomic) BOOL shimIsIBeam;
@end
@implementation NSCursor
SHIM_RESOLVE
+ (NSCursor *)arrowCursor { static NSCursor *c; if (!c) c = [NSCursor new]; return c; }
+ (NSCursor *)IBeamCursor {
    static NSCursor *c;
    if (!c) {
        c = [NSCursor new];
        c.shimIsIBeam = YES;
    }
    return c;
}
+ (void)hide {}
+ (void)unhide {}
+ (void)setHiddenUntilMouseMoves:(BOOL)flag {}
+ (void)pop { gCurrentCursorIsIBeam = NO; }
- (instancetype)initWithImage:(NSImage *)newImage hotSpot:(CGPoint)aPoint {
    if ((self = [super init])) { _image = newImage; _hotSpot = aPoint; }
    return self;
}
- (instancetype)initWithImage:(NSImage *)newImage foregroundColorHint:(id)fg backgroundColorHint:(id)bg hotSpot:(CGPoint)aPoint {
    return [self initWithImage:newImage hotSpot:aPoint];
}
- (void)set { gCurrentCursorIsIBeam = self.shimIsIBeam; }
- (void)push { gCurrentCursorIsIBeam = self.shimIsIBeam; }
@end

@interface NSTrackingArea : NSObject
@property (nonatomic, readonly) CGRect rect;
@property (nonatomic, readonly) NSUInteger options;
@property (nonatomic, readonly, weak) id owner;
@property (nonatomic, readonly, copy) NSDictionary *userInfo;
@end
@implementation NSTrackingArea
SHIM_RESOLVE
- (instancetype)initWithRect:(CGRect)rect options:(NSUInteger)options owner:(id)owner userInfo:(NSDictionary *)userInfo {
    if ((self = [super init])) { _rect = rect; _options = options; _owner = owner; _userInfo = [userInfo copy]; }
    return self;
}
@end

@interface NSPasteboard : NSObject
@end
@implementation NSPasteboard
SHIM_RESOLVE
+ (instancetype)generalPasteboard { static id pb; if (!pb) pb = [self new]; return pb; }
- (NSInteger)changeCount { return (NSInteger)UIPasteboard.generalPasteboard.changeCount; }
- (NSString *)stringForType:(NSString *)t { return UIPasteboard.generalPasteboard.string; }
- (BOOL)setString:(NSString *)s forType:(NSString *)t { UIPasteboard.generalPasteboard.string = s; return YES; }
- (NSInteger)clearContents { UIPasteboard.generalPasteboard.string = @""; return 1; }
- (NSArray *)types { return UIPasteboard.generalPasteboard.hasStrings ? @[NSPasteboardTypeString] : @[]; }
@end

