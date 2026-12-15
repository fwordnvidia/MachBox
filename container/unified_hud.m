// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "unified_hud.h"
#import "builtin_soft_kbd.h"
#import "cloud_saves.h"
#import "crash_blackbox.h"
#import "diag_ring.h"
#import "gamepad_bus.h"
#import "include/machbox_core.h"
#import "mc_i18n.h"
#import "runtime_doctor.h"
#import "shim_loader.h"
#import "thermal_guard.h"
#import "touch_mouse_controller.h"
#import "touch_mouse_core.h"

#import <GameController/GameController.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#if __has_include(<os/proc.h>)
#import <os/proc.h>
#endif

NSString *const MCUnifiedHUDToggleNotification = @"MCUnifiedHUDToggleNotification";
NSString *const MCGameKeyboardToggleNotification = @"MCGameKeyboardToggleNotification";
NSString *const MCGameKeyboardSetVisibleNotification = @"MCGameKeyboardSetVisibleNotification";

static NSString *const kMCShowMiniPerfBarKey = @"MCShowMiniPerfBar";
static NSString *const kMCPerGameArmTouchModesKey = @"MCPerGameArmTouchModes";

typedef NS_ENUM(NSInteger, MCArmTouchMode) {
    MCArmTouchModeNativePassthrough = 0,
    MCArmTouchModeDirectTap = 1,
    MCArmTouchModeTrackpadDrag = 2,
};

@class MCUnifiedHUDViewController;

@interface MCHudPassthroughWindow : UIWindow
@property (nonatomic, weak, nullable) UIView *touchPillView;
@property (nonatomic, weak, nullable) UIView *touchStripView;
@property (nonatomic, weak, nullable) UIView *edgeHandleView;
@property (nonatomic, weak, nullable) UIView *builtinKeyboardView;
@property (nonatomic, weak, nullable) UIView *x86VirtualPadView;
@property (nonatomic) BOOL hudExpanded;
@property (nonatomic) BOOL fullHidden;
@property (nonatomic) BOOL modalPresented;
@end

@implementation MCHudPassthroughWindow
- (BOOL)canBecomeKeyWindow {
    return NO;
}

- (MachBoxOverlayRect)overlayRectForView:(nullable UIView *)v {
    MachBoxOverlayRect r = {0.0f, 0.0f, 0.0f, 0.0f, false};
    if (!v || v.hidden || v.alpha <= 0.01 || !v.userInteractionEnabled) {
        return r;
    }
    CGRect frameInWin = [v convertRect:v.bounds toView:self];
    r.x = (float)frameInWin.origin.x;
    r.y = (float)frameInWin.origin.y;
    r.w = (float)frameInWin.size.width;
    r.h = (float)frameInWin.size.height;
    r.visible = (r.w > 0.0f && r.h > 0.0f);
    return r;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.modalPresented || self.rootViewController.presentedViewController != nil) {
        return [super hitTest:point withEvent:event];
    }
    if (self.fullHidden && (!self.builtinKeyboardView || self.builtinKeyboardView.hidden)) {
        if (self.x86VirtualPadView && !self.x86VirtualPadView.hidden) {
            UIView *vpadHit = [self.x86VirtualPadView hitTest:[self convertPoint:point toView:self.x86VirtualPadView] withEvent:event];
            if (vpadHit) return vpadHit;
        }
        return nil;
    }
    if (!self.hudExpanded && self.x86VirtualPadView && !self.x86VirtualPadView.hidden) {
        // Check capsule/strip/kbd/edge first, then active virtual pad buttons/sticks.
        MachBoxOverlayRect rects[4] = {
            [self overlayRectForView:self.edgeHandleView],
            [self overlayRectForView:self.touchStripView],
            [self overlayRectForView:self.touchPillView],
            [self overlayRectForView:self.builtinKeyboardView],
        };
        if (!machbox_hud_passthrough_should_intercept(false, (float)point.x, (float)point.y, rects, 4)) {
            UIView *vpadHit = [self.x86VirtualPadView hitTest:[self convertPoint:point toView:self.x86VirtualPadView] withEvent:event];
            return vpadHit;
        }
    }
    MachBoxOverlayRect rects[4] = {
        [self overlayRectForView:self.edgeHandleView],
        [self overlayRectForView:self.touchStripView],
        [self overlayRectForView:self.touchPillView],
        [self overlayRectForView:self.builtinKeyboardView],
    };
    if (!machbox_hud_passthrough_should_intercept(self.hudExpanded ? true : false,
                                                  (float)point.x,
                                                  (float)point.y,
                                                  rects,
                                                  4)) {
        return nil;
    }
    UIView *hit = [super hitTest:point withEvent:event];
    if (self.hudExpanded) return hit;
    if (self.edgeHandleView && !self.edgeHandleView.hidden && hit &&
        ([hit isEqual:self.edgeHandleView] || [hit isDescendantOfView:self.edgeHandleView])) {
        return hit;
    }
    if (self.touchStripView && !self.touchStripView.hidden && hit &&
        ([hit isEqual:self.touchStripView] || [hit isDescendantOfView:self.touchStripView])) {
        return hit;
    }
    if (self.touchPillView && !self.touchPillView.hidden && hit &&
        ([hit isEqual:self.touchPillView] || [hit isDescendantOfView:self.touchPillView])) {
        return hit;
    }
    if (self.builtinKeyboardView && !self.builtinKeyboardView.hidden && hit &&
        ([hit isEqual:self.builtinKeyboardView] || [hit isDescendantOfView:self.builtinKeyboardView])) {
        return hit;
    }
    return nil;
}
@end

@interface MCX86StickPadView : UIView
@property (nonatomic, strong) UIView *knobView;
@property (nonatomic, assign) float normX;
@property (nonatomic, assign) float normY;
@property (nonatomic, strong, nullable) UITouch *trackingTouch;
@property (nonatomic, copy, nullable) void (^onAxisChanged)(float x, float y);
@end

@implementation MCX86StickPadView
- (instancetype)initWithLabel:(NSString *)label {
    self = [super initWithFrame:CGRectMake(0, 0, 108, 108)];
    if (self) {
        self.multipleTouchEnabled = YES;
        self.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.42];
        self.layer.cornerRadius = 54;
        self.layer.borderWidth = 1.25;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
        UIView *knob = [[UIView alloc] initWithFrame:CGRectMake(33, 33, 42, 42)];
        knob.userInteractionEnabled = NO;
        knob.backgroundColor = [UIColor colorWithRed:0.35 green:0.85 blue:1.0 alpha:0.55];
        knob.layer.cornerRadius = 21;
        knob.layer.borderWidth = 1.0;
        knob.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.65].CGColor;
        UILabel *l = [[UILabel alloc] initWithFrame:knob.bounds];
        l.text = label;
        l.textAlignment = NSTextAlignmentCenter;
        l.font = [UIFont systemFontOfSize:11 weight:UIFontWeightBold];
        l.textColor = UIColor.whiteColor;
        [knob addSubview:l];
        [self addSubview:knob];
        _knobView = knob;
    }
    return self;
}
- (void)updateForPoint:(CGPoint)pt {
    CGFloat cx = self.bounds.size.width * 0.5;
    CGFloat cy = self.bounds.size.height * 0.5;
    CGFloat r = MAX(20.0, MIN(cx, cy) - 21.0);
    CGFloat dx = pt.x - cx;
    CGFloat dy = pt.y - cy;
    CGFloat dist = hypot(dx, dy);
    if (dist > r && dist > 0.001) {
        dx = dx * r / dist;
        dy = dy * r / dist;
    }
    self.knobView.center = CGPointMake(cx + dx, cy + dy);
    self.normX = (float)(dx / r);
    self.normY = (float)(-dy / r);
    if (self.onAxisChanged) self.onAxisChanged(self.normX, self.normY);
}
- (void)resetStick {
    self.trackingTouch = nil;
    self.normX = 0.0f;
    self.normY = 0.0f;
    self.knobView.center = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    if (self.onAxisChanged) self.onAxisChanged(0.0f, 0.0f);
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (!self.trackingTouch) {
        self.trackingTouch = touches.anyObject;
        [self updateForPoint:[self.trackingTouch locationInView:self]];
    }
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.trackingTouch && [touches containsObject:self.trackingTouch]) {
        [self updateForPoint:[self.trackingTouch locationInView:self]];
    }
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.trackingTouch && [touches containsObject:self.trackingTouch]) [self resetStick];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.trackingTouch && [touches containsObject:self.trackingTouch]) [self resetStick];
}
@end

@interface MCX86VirtualPadView : UIView
@property (nonatomic, assign) uint16_t buttonMask;
@property (nonatomic, assign) BOOL ltDown;
@property (nonatomic, assign) BOOL rtDown;
@property (nonatomic, strong) MCX86StickPadView *leftStick;
@property (nonatomic, strong) MCX86StickPadView *rightStick;
@property (nonatomic, strong) UIButton *btnA;
@property (nonatomic, strong) UIButton *btnB;
@property (nonatomic, strong) UIButton *btnX;
@property (nonatomic, strong) UIButton *btnY;
- (void)reloadLabelsForLayout:(NSString *)layout;
@end

@implementation MCX86VirtualPadView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.multipleTouchEnabled = YES;
        self.backgroundColor = UIColor.clearColor;
        [self buildControls];
    }
    return self;
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self) ? nil : v;
}
- (void)emitCurrentState {
    if (self.hidden) {
        MachBoxGamepadState empty = {0};
        [[MCGamepadBus shared] setVirtualPadState:empty connected:NO];
        return;
    }
    MachBoxGamepadState st;
    memset(&st, 0, sizeof(st));
    st.buttons = self.buttonMask;
    st.left_trigger = self.ltDown ? 255 : 0;
    st.right_trigger = self.rtDown ? 255 : 0;
    st.lx = (int16_t)lroundf(fmaxf(-1.0f, fminf(1.0f, self.leftStick.normX)) * 32767.0f);
    st.ly = (int16_t)lroundf(fmaxf(-1.0f, fminf(1.0f, self.leftStick.normY)) * 32767.0f);
    st.rx = (int16_t)lroundf(fmaxf(-1.0f, fminf(1.0f, self.rightStick.normX)) * 32767.0f);
    st.ry = (int16_t)lroundf(fmaxf(-1.0f, fminf(1.0f, self.rightStick.normY)) * 32767.0f);
    st.connected = 1;
    [[MCGamepadBus shared] setVirtualPadState:st connected:YES];
}
- (void)setHidden:(BOOL)hidden {
    [super setHidden:hidden];
    if (hidden) {
        self.buttonMask = 0;
        self.ltDown = NO;
        self.rtDown = NO;
        [self.leftStick resetStick];
        [self.rightStick resetStick];
    }
    [self emitCurrentState];
}
- (UIButton *)makePadButton:(NSString *)title size:(CGSize)sz tag:(NSInteger)tag {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    b.tag = tag;
    b.backgroundColor = [UIColor colorWithRed:0.08 green:0.12 blue:0.18 alpha:0.58];
    b.layer.cornerRadius = MIN(sz.width, sz.height) * 0.5;
    b.layer.borderWidth = 1.2;
    b.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.32].CGColor;
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
    b.titleLabel.numberOfLines = 1;
    b.titleLabel.lineBreakMode = NSLineBreakByClipping;
    [b.widthAnchor constraintEqualToConstant:sz.width].active = YES;
    [b.heightAnchor constraintEqualToConstant:sz.height].active = YES;
    [b addTarget:self action:@selector(padBtnDown:) forControlEvents:UIControlEventTouchDown];
    [b addTarget:self action:@selector(padBtnUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    return b;
}
- (void)padBtnDown:(UIButton *)b {
    b.backgroundColor = [UIColor colorWithRed:0.20 green:0.65 blue:0.85 alpha:0.78];
    if (b.tag == -2) self.ltDown = YES;
    else if (b.tag == -3) self.rtDown = YES;
    else self.buttonMask |= (uint16_t)b.tag;
    [self emitCurrentState];
}
- (void)padBtnUp:(UIButton *)b {
    b.backgroundColor = [UIColor colorWithRed:0.08 green:0.12 blue:0.18 alpha:0.58];
    if (b.tag == -2) self.ltDown = NO;
    else if (b.tag == -3) self.rtDown = NO;
    else self.buttonMask &= (uint16_t)(~((uint16_t)b.tag));
    [self emitCurrentState];
}
- (void)buildControls {
    __weak typeof(self) weakSelf = self;
    MCX86StickPadView *ls = [[MCX86StickPadView alloc] initWithLabel:@"LS"];
    ls.translatesAutoresizingMaskIntoConstraints = NO;
    ls.onAxisChanged = ^(__unused float x, __unused float y) { [weakSelf emitCurrentState]; };
    [self addSubview:ls];
    self.leftStick = ls;

    MCX86StickPadView *rs = [[MCX86StickPadView alloc] initWithLabel:@"RS"];
    rs.translatesAutoresizingMaskIntoConstraints = NO;
    rs.onAxisChanged = ^(__unused float x, __unused float y) { [weakSelf emitCurrentState]; };
    [self addSubview:rs];
    self.rightStick = rs;

    UIButton *l2 = [self makePadButton:@"L2" size:CGSizeMake(48, 32) tag:-2];
    UIButton *l1 = [self makePadButton:@"L1" size:CGSizeMake(48, 32) tag:0x0100];
    UIButton *r1 = [self makePadButton:@"R1" size:CGSizeMake(48, 32) tag:0x0200];
    UIButton *r2 = [self makePadButton:@"R2" size:CGSizeMake(48, 32) tag:-3];
    UIButton *sel = [self makePadButton:@"Select" size:CGSizeMake(62, 28) tag:0x0020];
    UIButton *sta = [self makePadButton:@"Start" size:CGSizeMake(62, 28) tag:0x0010];

    UIButton *du = [self makePadButton:@"▲" size:CGSizeMake(38, 38) tag:0x0001];
    UIButton *dd = [self makePadButton:@"▼" size:CGSizeMake(38, 38) tag:0x0002];
    UIButton *dl = [self makePadButton:@"◀" size:CGSizeMake(38, 38) tag:0x0004];
    UIButton *dr = [self makePadButton:@"▶" size:CGSizeMake(38, 38) tag:0x0008];

    UIButton *ba = [self makePadButton:@"A" size:CGSizeMake(44, 44) tag:0x1000];
    UIButton *bb = [self makePadButton:@"B" size:CGSizeMake(44, 44) tag:0x2000];
    UIButton *bx = [self makePadButton:@"X" size:CGSizeMake(44, 44) tag:0x4000];
    UIButton *by = [self makePadButton:@"Y" size:CGSizeMake(44, 44) tag:0x8000];
    self.btnA = ba; self.btnB = bb; self.btnX = bx; self.btnY = by;

    for (UIView *v in @[l2, l1, r1, r2, sel, sta, du, dd, dl, dr, ba, bb, bx, by]) {
        [self addSubview:v];
    }

    UILayoutGuide *sg = self.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [l2.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:16],
        [l2.bottomAnchor constraintEqualToAnchor:du.topAnchor constant:-18],
        [l1.leadingAnchor constraintEqualToAnchor:l2.trailingAnchor constant:10],
        [l1.centerYAnchor constraintEqualToAnchor:l2.centerYAnchor],

        [r2.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-16],
        [r2.bottomAnchor constraintEqualToAnchor:by.topAnchor constant:-18],
        [r1.trailingAnchor constraintEqualToAnchor:r2.leadingAnchor constant:-10],
        [r1.centerYAnchor constraintEqualToAnchor:r2.centerYAnchor],

        [ls.widthAnchor constraintEqualToConstant:108],
        [ls.heightAnchor constraintEqualToConstant:108],
        [ls.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:140],
        [ls.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor constant:-16],

        [rs.widthAnchor constraintEqualToConstant:108],
        [rs.heightAnchor constraintEqualToConstant:108],
        [rs.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-148],
        [rs.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor constant:-16],

        [dl.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:16],
        [dl.bottomAnchor constraintEqualToAnchor:dd.topAnchor constant:-2],
        [du.leadingAnchor constraintEqualToAnchor:dl.trailingAnchor constant:2],
        [du.bottomAnchor constraintEqualToAnchor:dl.topAnchor constant:-2],
        [dd.leadingAnchor constraintEqualToAnchor:du.leadingAnchor],
        [dd.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor constant:-20],
        [dr.leadingAnchor constraintEqualToAnchor:du.trailingAnchor constant:2],
        [dr.centerYAnchor constraintEqualToAnchor:dl.centerYAnchor],

        [bb.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-16],
        [bb.bottomAnchor constraintEqualToAnchor:ba.topAnchor constant:-2],
        [by.trailingAnchor constraintEqualToAnchor:bb.leadingAnchor constant:-2],
        [by.bottomAnchor constraintEqualToAnchor:bb.topAnchor constant:-2],
        [ba.centerXAnchor constraintEqualToAnchor:by.centerXAnchor],
        [ba.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor constant:-20],
        [bx.trailingAnchor constraintEqualToAnchor:by.leadingAnchor constant:-2],
        [bx.centerYAnchor constraintEqualToAnchor:bb.centerYAnchor],

        [sel.centerXAnchor constraintEqualToAnchor:sg.centerXAnchor constant:-42],
        [sel.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor constant:-14],
        [sta.centerXAnchor constraintEqualToAnchor:sg.centerXAnchor constant:42],
        [sta.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor constant:-14],
    ]];
    [self reloadLabelsForLayout:ShimVirtualPadGetGlobalLayout()];
}
- (void)reloadLabelsForLayout:(NSString *)layout {
    NSString *low = layout.lowercaseString;
    if ([low isEqualToString:@"ps"] || [low isEqualToString:@"playstation"]) {
        [self.btnA setTitle:@"✕" forState:UIControlStateNormal];
        [self.btnB setTitle:@"○" forState:UIControlStateNormal];
        [self.btnX setTitle:@"□" forState:UIControlStateNormal];
        [self.btnY setTitle:@"△" forState:UIControlStateNormal];
    } else if ([low isEqualToString:@"ns"] || [low isEqualToString:@"switch"]) {
        [self.btnA setTitle:@"B" forState:UIControlStateNormal];
        [self.btnB setTitle:@"A" forState:UIControlStateNormal];
        [self.btnX setTitle:@"Y" forState:UIControlStateNormal];
        [self.btnY setTitle:@"X" forState:UIControlStateNormal];
    } else {
        [self.btnA setTitle:@"A" forState:UIControlStateNormal];
        [self.btnB setTitle:@"B" forState:UIControlStateNormal];
        [self.btnX setTitle:@"X" forState:UIControlStateNormal];
        [self.btnY setTitle:@"Y" forState:UIControlStateNormal];
    }
}
@end

@interface MCUnifiedHUDViewController : UIViewController
@property (nonatomic) MachBoxEngineKind engineKind;
@property (nonatomic, copy) NSString *gameId;
@property (nonatomic, copy) NSString *gameTitle;
@property (nonatomic, copy) NSString *workingDir;
@property (nonatomic, copy) NSString *modeStr;
@property (nonatomic, copy) void (^onVisibilityChanged)(BOOL expanded);
@property (nonatomic, copy) void (^onFullHiddenChanged)(BOOL fullHidden);

// Unified floating capsule & edge-docked semi-hidden handle
@property (nonatomic, strong) UIView *unifiedCapsuleView;
@property (nonatomic, strong) UILabel *compactFpsLabel;
@property (nonatomic, strong) UIView *fpsSepView;
@property (nonatomic, strong) UIButton *touchPillButton;
@property (nonatomic, strong) UIView *touchSepView;
@property (nonatomic, strong) UIButton *touchKbdButton;
@property (nonatomic, strong) UIView *padSepView;
@property (nonatomic, strong) UIButton *virtualPadCapsuleBtn;
@property (nonatomic, strong) UIButton *hudButton;
@property (nonatomic, strong) UIView *thermalDotView;
@property (nonatomic, strong) UIButton *edgeHandleView;
@property (nonatomic, strong) UIView *miniPerfBarView;
@property (nonatomic, strong) UILabel *miniPerfBarLabel;
@property (nonatomic, strong) UIView *touchStripView;
@property (nonatomic, strong) NSArray<UIButton *> *touchStripButtons;

@property (nonatomic, strong) NSLayoutConstraint *capsuleTrailingConstraint;
@property (nonatomic, strong) NSLayoutConstraint *capsuleTopConstraint;
@property (nonatomic, strong) NSLayoutConstraint *edgeHandleLeadingConstraint;
@property (nonatomic, strong) NSLayoutConstraint *edgeHandleTrailingConstraint;
@property (nonatomic, strong) NSLayoutConstraint *edgeHandleTopConstraint;

@property (nonatomic, strong) NSTimer *touchPillIdleTimer;
@property (nonatomic) BOOL touchStripExpanded;
@property (nonatomic) BOOL edgeDocked;
@property (nonatomic) BOOL edgeDockedLeft;
@property (nonatomic) BOOL fullHidden;

// Expanded adaptive HUD panel
@property (nonatomic, strong) UIView *backdropView;
@property (nonatomic, strong) UIView *panelView;
@property (nonatomic, strong) UIScrollView *panelScrollView;
@property (nonatomic, strong) UILabel *metricsLabel;
@property (nonatomic, strong) UILabel *pipelineStatusLabel;
@property (nonatomic, strong) UILabel *thermalBadge;
@property (nonatomic, strong) UISwitch *miniPerfSwitch;
@property (nonatomic, strong) UISegmentedControl *touchMouseSeg;
@property (nonatomic, strong) UIButton *hudTopKbdBtn;
@property (nonatomic, strong) UIButton *hudVirtualPadBtn;
@property (nonatomic, strong) UILabel *touchMouseHintLabel;
@property (nonatomic, strong) UISwitch *gamepadControlSwitch;
@property (nonatomic, strong) UISegmentedControl *gamepadModeSeg;
@property (nonatomic, strong) UILabel *connectedPadLabel;
@property (nonatomic, strong) UISwitch *ns2Switch;
@property (nonatomic, strong) UIButton *ns2ScanBtn;
@property (nonatomic, strong) UILabel *ns2StatusLabel;
@property (nonatomic, strong) UISwitch *ns2MouseSwitch;
@property (nonatomic, strong) UISwitch *ns2SwapSwitch;
@property (nonatomic, strong) UISegmentedControl *vpadLayoutSeg;
@property (nonatomic, strong) UIButton *vpadEditBtn;
@property (nonatomic, strong) UIView *x86TouchTogglesContainer;
@property (nonatomic, strong) UISwitch *showTouchPillSwitch;
@property (nonatomic, strong) UISwitch *crosshairSwitch;
@property (nonatomic, strong) UISegmentedControl *fpsSeg;
@property (nonatomic, strong) UISwitch *thermalSwitch;
@property (nonatomic, strong) UIView *armGraphicsContainer;
@property (nonatomic, strong) UIView *x86GraphicsContainer;
@property (nonatomic, strong) UILabel *x86GraphicsLabel;
@property (nonatomic, strong) UISegmentedControl *armUpscaleSeg;
@property (nonatomic, strong) UISegmentedControl *hdrModeSeg;
@property (nonatomic, strong) UISegmentedControl *debandSeg;
@property (nonatomic, strong) UISegmentedControl *rcasSeg;
@property (nonatomic, strong) UISwitch *frameGenSwitch;
@property (nonatomic, strong) UISwitch *hapticsSwitch;
@property (nonatomic, strong) UIButton *hideHudBtn;
@property (nonatomic, strong) UIButton *snapshotBtn;
@property (nonatomic, strong) UIButton *exitBtn;
@property (nonatomic, strong) UIButton *doctorBtn;
@property (nonatomic, strong) MCBuiltinFloatingKeyboardView *builtinKbdView;
@property (nonatomic, strong, nullable) MCX86VirtualPadView *x86VirtualPadView;
@property (nonatomic, assign) uint64_t x86PrevFrames;
@property (nonatomic, assign) CFTimeInterval x86PrevTime;
@property (nonatomic, assign) float x86SmoothedFps;
@property (nonatomic, strong) UILabel *toastLabel;
@property (nonatomic, strong) NSTimer *perfTimer;
@property (nonatomic) NSInteger focusRow;
@property (nonatomic, strong) NSArray<UIView *> *focusableRows;
@property (nonatomic) BOOL expanded;
@end

@implementation MCUnifiedHUDViewController

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_touchPillIdleTimer invalidate];
    _touchPillIdleTimer = nil;
    [_perfTimer invalidate];
    _perfTimer = nil;
}

- (BOOL)isX86Engine {
    return self.engineKind == MB_ENGINE_X86_MADEIRA;
}

- (MCArmTouchMode)currentArmTouchMode {
    NSDictionary *map = [NSUserDefaults.standardUserDefaults dictionaryForKey:kMCPerGameArmTouchModesKey];
    NSString *gid = self.gameId.length ? self.gameId : @"default";
    id raw = map[gid];
    if ([raw isKindOfClass:NSNumber.class]) {
        NSInteger v = [raw integerValue];
        if (v >= 0 && v <= 2) return (MCArmTouchMode)v;
    }
    return MCArmTouchModeNativePassthrough;
}

- (void)setArmTouchMode:(MCArmTouchMode)mode {
    NSMutableDictionary *map = [[NSUserDefaults.standardUserDefaults dictionaryForKey:kMCPerGameArmTouchModesKey] mutableCopy]
        ?: [NSMutableDictionary dictionary];
    NSString *gid = self.gameId.length ? self.gameId : @"default";
    map[gid] = @((NSInteger)mode);
    [NSUserDefaults.standardUserDefaults setObject:map forKey:kMCPerGameArmTouchModesKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    const char *envVal = (mode == MCArmTouchModeTrackpadDrag) ? "trackpad"
        : ((mode == MCArmTouchModeDirectTap) ? "direct" : "passthrough");
    setenv("MACHBOX_ARM_TOUCH_MODE", envVal, 1);
}

- (NSString *)armTouchTitleForMode:(MCArmTouchMode)mode {
    switch (mode) {
        case MCArmTouchModeDirectTap:  return MCLoc(@"点哪点哪", @"Direct");
        case MCArmTouchModeTrackpadDrag: return MCLoc(@"拖动光标", @"Trackpad");
        case MCArmTouchModeNativePassthrough:
        default:                       return MCLoc(@"原生直通", @"Native");
    }
}

- (NSString *)armTouchHintForMode:(MCArmTouchMode)mode {
    switch (mode) {
        case MCArmTouchModeDirectTap:
            return MCLoc(@"模拟桌面点击模式 · 单指映射鼠标左键，双指滚轮", @"Simulated click mode · maps single-finger taps to mouse clicks");
        case MCArmTouchModeTrackpadDrag:
            return MCLoc(@"触控板光标模式 · 滑动移动光标，适合策略/桌面移植", @"Trackpad cursor mode · relative movement for desktop ports");
        case MCArmTouchModeNativePassthrough:
        default:
            return MCLoc(@"默认推荐：UIKit / SDL 多点触控直通游戏，零拦截不抢手势", @"Recommended: direct multi-touch passthrough for UIKit/SDL games");
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onTouchMouseModeChangedNotification:)
                                               name:MCTouchMouseModeDidChangeNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onTouchCrosshairNotification:)
                                               name:MCTouchMouseCrosshairNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onBuiltinKeyboardSetVisibleNotification:)
                                               name:MCBuiltinKeyboardSetVisibleNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onGamepadBusChangedNotification:)
                                               name:MCGamepadBusDidChangeNotification
                                             object:nil];

    BOOL isX86 = [self isX86Engine];
    if (!isX86) {
        [self setArmTouchMode:[self currentArmTouchMode]];
    }

    // Unified single floating capsule: [ FPS | Mode ▾ | ⌨️ | 🎮(ARM) | ⚙ HUD ]
    UIView *capsule = [UIView new];
    capsule.translatesAutoresizingMaskIntoConstraints = NO;
    capsule.backgroundColor = [UIColor colorWithRed:0.06 green:0.10 blue:0.16 alpha:0.86];
    capsule.layer.cornerRadius = 15;
    capsule.layer.cornerCurve = kCACornerCurveContinuous;
    capsule.layer.borderWidth = 1.0;
    capsule.layer.borderColor = [UIColor colorWithRed:0.35 green:0.85 blue:1.0 alpha:0.42].CGColor;
    UIPanGestureRecognizer *pillPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPanTouchPill:)];
    pillPan.cancelsTouchesInView = NO;
    pillPan.delaysTouchesBegan = NO;
    [capsule addGestureRecognizer:pillPan];
    [self.view addSubview:capsule];
    self.unifiedCapsuleView = capsule;

    UIStackView *capsuleStack = [UIStackView new];
    capsuleStack.translatesAutoresizingMaskIntoConstraints = NO;
    capsuleStack.axis = UILayoutConstraintAxisHorizontal;
    capsuleStack.spacing = 0;
    capsuleStack.alignment = UIStackViewAlignmentCenter;
    [capsule addSubview:capsuleStack];
    [NSLayoutConstraint activateConstraints:@[
        [capsuleStack.topAnchor constraintEqualToAnchor:capsule.topAnchor],
        [capsuleStack.bottomAnchor constraintEqualToAnchor:capsule.bottomAnchor],
        [capsuleStack.leadingAnchor constraintEqualToAnchor:capsule.leadingAnchor],
        [capsuleStack.trailingAnchor constraintEqualToAnchor:capsule.trailingAnchor],
        [capsuleStack.heightAnchor constraintEqualToConstant:30],
    ]];

    UILabel *compactFps = [UILabel new];
    compactFps.translatesAutoresizingMaskIntoConstraints = NO;
    compactFps.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightBold];
    compactFps.textColor = [UIColor colorWithRed:0.45 green:0.95 blue:0.75 alpha:1.0];
    compactFps.textAlignment = NSTextAlignmentCenter;
    compactFps.text = @" -- ";
    [compactFps.widthAnchor constraintGreaterThanOrEqualToConstant:36].active = YES;
    self.compactFpsLabel = compactFps;

    UIView *vSep0 = [UIView new];
    vSep0.translatesAutoresizingMaskIntoConstraints = NO;
    vSep0.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.22];
    [vSep0.widthAnchor constraintEqualToConstant:1.0].active = YES;
    [vSep0.heightAnchor constraintEqualToConstant:16.0].active = YES;
    self.fpsSepView = vSep0;

    UIButton *tPill = [UIButton buttonWithType:UIButtonTypeSystem];
    tPill.translatesAutoresizingMaskIntoConstraints = NO;
    if (@available(iOS 15.0, *)) {
        UIButtonConfiguration *tcfg = [UIButtonConfiguration plainButtonConfiguration];
        tcfg.contentInsets = NSDirectionalEdgeInsetsMake(4, 9, 4, 8);
        tcfg.baseForegroundColor = UIColor.whiteColor;
        tcfg.titleLineBreakMode = NSLineBreakByClipping;
        tPill.configuration = tcfg;
    }
    tPill.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    tPill.titleLabel.lineBreakMode = NSLineBreakByClipping;
    [tPill setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [tPill setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [tPill setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [tPill addTarget:self action:@selector(onTapTouchPill) forControlEvents:UIControlEventTouchUpInside];
    self.touchPillButton = tPill;

    UIView *vSep1 = [UIView new];
    vSep1.translatesAutoresizingMaskIntoConstraints = NO;
    vSep1.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.22];
    [vSep1.widthAnchor constraintEqualToConstant:1.0].active = YES;
    [vSep1.heightAnchor constraintEqualToConstant:16.0].active = YES;
    self.touchSepView = vSep1;

    UIButton *tKbd = [UIButton buttonWithType:UIButtonTypeSystem];
    tKbd.translatesAutoresizingMaskIntoConstraints = NO;
    if (@available(iOS 15.0, *)) {
        UIButtonConfiguration *kcfg = [UIButtonConfiguration plainButtonConfiguration];
        kcfg.contentInsets = NSDirectionalEdgeInsetsMake(4, 5, 4, 5);
        kcfg.baseForegroundColor = UIColor.whiteColor;
        kcfg.titleLineBreakMode = NSLineBreakByClipping;
        tKbd.configuration = kcfg;
    }
    [tKbd setTitle:@"⌨️" forState:UIControlStateNormal];
    tKbd.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [tKbd.widthAnchor constraintEqualToConstant:34.0].active = YES;
    [tKbd.heightAnchor constraintEqualToConstant:30.0].active = YES;
    [tKbd addTarget:self action:@selector(onTapKeyboardPill) forControlEvents:UIControlEventTouchUpInside];
    self.touchKbdButton = tKbd;

    UIView *vSepPad = [UIView new];
    vSepPad.translatesAutoresizingMaskIntoConstraints = NO;
    vSepPad.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.22];
    [vSepPad.widthAnchor constraintEqualToConstant:1.0].active = YES;
    [vSepPad.heightAnchor constraintEqualToConstant:16.0].active = YES;
    vSepPad.hidden = NO;
    self.padSepView = vSepPad;

    UIButton *padCapsuleBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    padCapsuleBtn.translatesAutoresizingMaskIntoConstraints = NO;
    if (@available(iOS 15.0, *)) {
        UIButtonConfiguration *pcfg = [UIButtonConfiguration plainButtonConfiguration];
        pcfg.contentInsets = NSDirectionalEdgeInsetsMake(4, 5, 4, 5);
        pcfg.baseForegroundColor = UIColor.whiteColor;
        pcfg.titleLineBreakMode = NSLineBreakByClipping;
        padCapsuleBtn.configuration = pcfg;
    }
    [padCapsuleBtn setTitle:@"🎮" forState:UIControlStateNormal];
    padCapsuleBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [padCapsuleBtn.widthAnchor constraintEqualToConstant:34.0].active = YES;
    [padCapsuleBtn.heightAnchor constraintEqualToConstant:30.0].active = YES;
    padCapsuleBtn.hidden = NO;
    [padCapsuleBtn addTarget:self action:@selector(onTapVirtualPadToggle) forControlEvents:UIControlEventTouchUpInside];
    self.virtualPadCapsuleBtn = padCapsuleBtn;

    UIView *vSep2 = [UIView new];
    vSep2.translatesAutoresizingMaskIntoConstraints = NO;
    vSep2.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.22];
    [vSep2.widthAnchor constraintEqualToConstant:1.0].active = YES;
    [vSep2.heightAnchor constraintEqualToConstant:16.0].active = YES;

    UIButton *hudBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    hudBtn.translatesAutoresizingMaskIntoConstraints = NO;
    if (@available(iOS 15.0, *)) {
        UIButtonConfiguration *hcfg = [UIButtonConfiguration plainButtonConfiguration];
        hcfg.contentInsets = NSDirectionalEdgeInsetsMake(4, 18, 4, 10);
        hcfg.baseForegroundColor = [UIColor colorWithWhite:0.95 alpha:0.95];
        hcfg.titleLineBreakMode = NSLineBreakByClipping;
        hudBtn.configuration = hcfg;
    }
    [hudBtn setTitle:@"⚙︎ HUD" forState:UIControlStateNormal];
    hudBtn.titleLabel.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightBold];
    hudBtn.titleLabel.lineBreakMode = NSLineBreakByClipping;
    [hudBtn setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [hudBtn setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [hudBtn addTarget:self action:@selector(toggleExpanded) forControlEvents:UIControlEventTouchUpInside];
    self.hudButton = hudBtn;

    UIView *dot = [UIView new];
    dot.translatesAutoresizingMaskIntoConstraints = NO;
    dot.layer.cornerRadius = 3.5;
    dot.backgroundColor = [UIColor colorWithRed:0.20 green:0.82 blue:0.45 alpha:1.0];
    dot.userInteractionEnabled = NO;
    [hudBtn addSubview:dot];
    [NSLayoutConstraint activateConstraints:@[
        [dot.leadingAnchor constraintEqualToAnchor:hudBtn.leadingAnchor constant:7],
        [dot.centerYAnchor constraintEqualToAnchor:hudBtn.centerYAnchor],
        [dot.widthAnchor constraintEqualToConstant:7.0],
        [dot.heightAnchor constraintEqualToConstant:7.0],
    ]];
    self.thermalDotView = dot;

    [capsuleStack addArrangedSubview:compactFps];
    [capsuleStack addArrangedSubview:vSep0];
    [capsuleStack addArrangedSubview:tPill];
    [capsuleStack addArrangedSubview:vSep1];
    [capsuleStack addArrangedSubview:tKbd];
    [capsuleStack addArrangedSubview:vSepPad];
    [capsuleStack addArrangedSubview:padCapsuleBtn];
    [capsuleStack addArrangedSubview:vSep2];
    [capsuleStack addArrangedSubview:hudBtn];

    // Semi-hidden edge-dock handle (<= 24pt edge snap -> 10x48pt @ 0.18 alpha)
    UIButton *edgeHandle = [UIButton buttonWithType:UIButtonTypeCustom];
    edgeHandle.translatesAutoresizingMaskIntoConstraints = NO;
    edgeHandle.backgroundColor = [UIColor colorWithRed:0.35 green:0.85 blue:1.0 alpha:0.95];
    edgeHandle.alpha = 0.18;
    edgeHandle.layer.cornerRadius = 5.0;
    edgeHandle.layer.borderWidth = 0.75;
    edgeHandle.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.65].CGColor;
    edgeHandle.hidden = YES;
    [edgeHandle addTarget:self action:@selector(onTapEdgeHandle) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:edgeHandle];
    self.edgeHandleView = edgeHandle;

    // Optional top-left minimal performance strip (off by default, unified across ARM & x86)
    UIView *miniPerf = [UIView new];
    miniPerf.translatesAutoresizingMaskIntoConstraints = NO;
    miniPerf.userInteractionEnabled = NO;
    miniPerf.backgroundColor = [UIColor colorWithRed:0.05 green:0.08 blue:0.13 alpha:0.74];
    miniPerf.layer.cornerRadius = 10.0;
    miniPerf.layer.cornerCurve = kCACornerCurveContinuous;
    miniPerf.layer.borderWidth = 0.75;
    miniPerf.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    miniPerf.hidden = YES;
    [self.view addSubview:miniPerf];
    self.miniPerfBarView = miniPerf;

    UILabel *miniLbl = [UILabel new];
    miniLbl.translatesAutoresizingMaskIntoConstraints = NO;
    miniLbl.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightSemibold];
    miniLbl.textColor = [UIColor colorWithWhite:0.94 alpha:1.0];
    miniLbl.text = @"-- FPS · -- ms · -- MB";
    [miniPerf addSubview:miniLbl];
    self.miniPerfBarLabel = miniLbl;
    [NSLayoutConstraint activateConstraints:@[
        [miniLbl.topAnchor constraintEqualToAnchor:miniPerf.topAnchor constant:4],
        [miniLbl.bottomAnchor constraintEqualToAnchor:miniPerf.bottomAnchor constant:-4],
        [miniLbl.leadingAnchor constraintEqualToAnchor:miniPerf.leadingAnchor constant:8],
        [miniLbl.trailingAnchor constraintEqualToAnchor:miniPerf.trailingAnchor constant:-8],
    ]];

    // Mode strip dropdown below capsule
    UIView *strip = [UIView new];
    strip.translatesAutoresizingMaskIntoConstraints = NO;
    strip.backgroundColor = [UIColor colorWithRed:0.07 green:0.09 blue:0.14 alpha:0.94];
    strip.layer.cornerRadius = 14;
    strip.layer.cornerCurve = kCACornerCurveContinuous;
    strip.layer.borderWidth = 1.0;
    strip.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.20].CGColor;
    strip.hidden = YES;
    [self.view addSubview:strip];
    self.touchStripView = strip;

    UIStackView *stripStack = [UIStackView new];
    stripStack.translatesAutoresizingMaskIntoConstraints = NO;
    stripStack.axis = UILayoutConstraintAxisHorizontal;
    stripStack.spacing = 6;
    stripStack.distribution = UIStackViewDistributionFillEqually;
    [strip addSubview:stripStack];
    [NSLayoutConstraint activateConstraints:@[
        [stripStack.topAnchor constraintEqualToAnchor:strip.topAnchor constant:5],
        [stripStack.bottomAnchor constraintEqualToAnchor:strip.bottomAnchor constant:-5],
        [stripStack.leadingAnchor constraintEqualToAnchor:strip.leadingAnchor constant:6],
        [stripStack.trailingAnchor constraintEqualToAnchor:strip.trailingAnchor constant:-6],
    ]];

    NSArray<NSString *> *touchTitles = isX86
        ? @[@"点哪点哪", @"拖动光标", @"3D转视角", @"自动"]
        : @[MCLoc(@"原生直通", @"Native"), MCLoc(@"点哪点哪", @"Direct"), MCLoc(@"拖动光标", @"Trackpad")];
    NSMutableArray<UIButton *> *sBtns = [NSMutableArray arrayWithCapacity:touchTitles.count];
    for (NSInteger idx = 0; idx < (NSInteger)touchTitles.count; idx++) {
        UIButton *sb = [UIButton buttonWithType:UIButtonTypeSystem];
        sb.tag = idx;
        sb.layer.cornerRadius = 10;
        if (@available(iOS 15.0, *)) {
            UIButtonConfiguration *bcfg = [UIButtonConfiguration plainButtonConfiguration];
            bcfg.contentInsets = NSDirectionalEdgeInsetsMake(6, 10, 6, 10);
            bcfg.baseForegroundColor = UIColor.whiteColor;
            sb.configuration = bcfg;
        }
        [sb setTitle:touchTitles[(NSUInteger)idx] forState:UIControlStateNormal];
        [sb setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        sb.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        [sb addTarget:self action:@selector(onTapTouchStripOption:) forControlEvents:UIControlEventTouchUpInside];
        [stripStack addArrangedSubview:sb];
        [sBtns addObject:sb];
    }
    self.touchStripButtons = sBtns;

    // 2-finger downward swipe trigger from top edge
    UISwipeGestureRecognizer *swipe = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(onTwoFingerSwipe:)];
    swipe.numberOfTouchesRequired = 2;
    swipe.direction = UISwipeGestureRecognizerDirectionDown;
    [self.view addGestureRecognizer:swipe];

    UIView *backdrop = [UIView new];
    backdrop.translatesAutoresizingMaskIntoConstraints = NO;
    backdrop.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    backdrop.hidden = YES;
    UITapGestureRecognizer *tapBg = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(collapseHUD)];
    [backdrop addGestureRecognizer:tapBg];
    [self.view addSubview:backdrop];
    self.backdropView = backdrop;

    UIView *panel = [UIView new];
    panel.translatesAutoresizingMaskIntoConstraints = NO;
    panel.backgroundColor = [UIColor colorWithRed:0.07 green:0.09 blue:0.14 alpha:0.96];
    panel.layer.cornerRadius = 22;
    panel.layer.cornerCurve = kCACornerCurveContinuous;
    panel.layer.borderWidth = 1.0;
    panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    panel.hidden = YES;
    [self.view addSubview:panel];
    self.panelView = panel;

    UIScrollView *panelScroll = [UIScrollView new];
    panelScroll.translatesAutoresizingMaskIntoConstraints = NO;
    panelScroll.showsVerticalScrollIndicator = YES;
    panelScroll.alwaysBounceVertical = NO;
    [panel addSubview:panelScroll];
    self.panelScrollView = panelScroll;

    UIStackView *rootStack = [UIStackView new];
    rootStack.translatesAutoresizingMaskIntoConstraints = NO;
    rootStack.axis = UILayoutConstraintAxisVertical;
    rootStack.spacing = 10;
    [panelScroll addSubview:rootStack];

    // Header
    UIStackView *hdrRow = [UIStackView new];
    hdrRow.axis = UILayoutConstraintAxisHorizontal;
    hdrRow.spacing = 10;
    hdrRow.alignment = UIStackViewAlignmentCenter;

    UILabel *titleLbl = [UILabel new];
    titleLbl.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    titleLbl.textColor = UIColor.whiteColor;
    titleLbl.text = [NSString stringWithFormat:@"MachBox HUD · %@ (%@)",
        self.gameTitle ?: @"Game", isX86 ? @"x86" : @"ARM"];
    [titleLbl setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *badge = [UILabel new];
    badge.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightBold];
    badge.textAlignment = NSTextAlignmentCenter;
    badge.layer.cornerRadius = 8;
    badge.clipsToBounds = YES;
    [badge.widthAnchor constraintGreaterThanOrEqualToConstant:92].active = YES;
    [badge.heightAnchor constraintEqualToConstant:24].active = YES;
    self.thermalBadge = badge;

    [hdrRow addArrangedSubview:titleLbl];
    [hdrRow addArrangedSubview:badge];
    [rootStack addArrangedSubview:hdrRow];

    // Section A: Real-time Telemetry & Mini Top-Left Bar toggle
    UILabel *secALbl = [self makeSectionLabel:MCLoc(@"A · 实时性能监控", @"A · Live Telemetry")];
    [rootStack addArrangedSubview:secALbl];

    UILabel *metLbl = [UILabel new];
    metLbl.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightMedium];
    metLbl.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    metLbl.text = @"FPS: -- · Mem: -- MB";
    self.metricsLabel = metLbl;
    [rootStack addArrangedSubview:metLbl];

    UILabel *pipeLbl = [UILabel new];
    pipeLbl.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    pipeLbl.textColor = [UIColor colorWithRed:0.65 green:0.86 blue:0.95 alpha:0.92];
    pipeLbl.numberOfLines = 0;
    self.pipelineStatusLabel = pipeLbl;
    [rootStack addArrangedSubview:pipeLbl];

    UISwitch *miniSw = [UISwitch new];
    self.miniPerfSwitch = miniSw;
    [miniSw addTarget:self action:@selector(onMiniPerfChanged:) forControlEvents:UIControlEventValueChanged];
    [rootStack addArrangedSubview:[self rowLabeled:MCLoc(@"左上角常驻极简性能条", @"Pin Top-Left Perf Strip") control:miniSw]];

    // Section B: Controls & Input (Universal)
    UILabel *secBLbl = [self makeSectionLabel:MCLoc(@"B · 操控与输入", @"B · Controls & Input")];
    [rootStack addArrangedSubview:secBLbl];

    UISegmentedControl *touchSeg = [[UISegmentedControl alloc] initWithItems:touchTitles];
    [touchSeg setTitleTextAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold]}
                            forState:UIControlStateNormal];
    self.touchMouseSeg = touchSeg;
    [touchSeg addTarget:self action:@selector(onTouchMouseSegChanged:) forControlEvents:UIControlEventValueChanged];
    [rootStack addArrangedSubview:touchSeg];

    UILabel *touchHintLbl = [UILabel new];
    touchHintLbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    touchHintLbl.textColor = [UIColor colorWithRed:0.65 green:0.86 blue:0.95 alpha:0.95];
    touchHintLbl.numberOfLines = 0;
    touchHintLbl.text = isX86
        ? [MCTouchMouseController hintForMode:MB_TOUCH_MOUSE_DIRECT_TAP]
        : [self armTouchHintForMode:[self currentArmTouchMode]];
    self.touchMouseHintLabel = touchHintLbl;
    [rootStack addArrangedSubview:touchHintLbl];

    UIStackView *quickToolsRow = [UIStackView new];
    quickToolsRow.axis = UILayoutConstraintAxisHorizontal;
    quickToolsRow.spacing = 10;
    quickToolsRow.distribution = UIStackViewDistributionFillEqually;

    UIButton *topKbdBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    topKbdBtn.backgroundColor = [UIColor colorWithRed:0.14 green:0.30 blue:0.46 alpha:1.0];
    topKbdBtn.layer.cornerRadius = 10;
    [topKbdBtn.heightAnchor constraintEqualToConstant:36].active = YES;
    [topKbdBtn setTitle:MCLoc(@"⌨️ 弹出键盘", @"⌨️ Keyboard") forState:UIControlStateNormal];
    [topKbdBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    topKbdBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [topKbdBtn addTarget:self action:@selector(onTapKeyboardFromPanel) forControlEvents:UIControlEventTouchUpInside];
    self.hudTopKbdBtn = topKbdBtn;
    [quickToolsRow addArrangedSubview:topKbdBtn];

    UIButton *padPanelBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    padPanelBtn.backgroundColor = [UIColor colorWithRed:0.18 green:0.24 blue:0.36 alpha:1.0];
    padPanelBtn.layer.cornerRadius = 10;
    [padPanelBtn.heightAnchor constraintEqualToConstant:36].active = YES;
    [padPanelBtn setTitle:MCLoc(@"🎮 虚拟手柄: 关", @"🎮 Virtual Pad: Off") forState:UIControlStateNormal];
    [padPanelBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    padPanelBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [padPanelBtn addTarget:self action:@selector(onTapVirtualPadToggle) forControlEvents:UIControlEventTouchUpInside];
    padPanelBtn.hidden = NO;
    self.hudVirtualPadBtn = padPanelBtn;
    [quickToolsRow addArrangedSubview:padPanelBtn];
    [rootStack addArrangedSubview:quickToolsRow];

    UISwitch *gpCtrlSw = [UISwitch new];
    self.gamepadControlSwitch = gpCtrlSw;
    [gpCtrlSw addTarget:self action:@selector(onGamepadControlChanged:) forControlEvents:UIControlEventValueChanged];
    [rootStack addArrangedSubview:[self rowLabeled:MCLoc(@"手柄控制模式 (物理 / 虚拟)", @"Gamepad Control Mode") control:gpCtrlSw]];

    UISegmentedControl *gpModeSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"原生手柄 (XInput+DInput)", @"Native (XInput+DInput)"),
        MCLoc(@"手柄映射键鼠", @"Map to KBM"),
    ]];
    [gpModeSeg setTitleTextAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold]}
                             forState:UIControlStateNormal];
    self.gamepadModeSeg = gpModeSeg;
    [gpModeSeg addTarget:self action:@selector(onGamepadModeChanged:) forControlEvents:UIControlEventValueChanged];
    [rootStack addArrangedSubview:gpModeSeg];

    UILabel *padStatLbl = [UILabel new];
    padStatLbl.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightMedium];
    padStatLbl.textColor = [UIColor colorWithRed:0.65 green:0.92 blue:0.78 alpha:0.95];
    padStatLbl.numberOfLines = 0;
    self.connectedPadLabel = padStatLbl;
    [rootStack addArrangedSubview:padStatLbl];

    UIView *ns2Card = [UIView new];
    ns2Card.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
    ns2Card.layer.cornerRadius = 10;
    UIStackView *ns2Col = [UIStackView new];
    ns2Col.translatesAutoresizingMaskIntoConstraints = NO;
    ns2Col.axis = UILayoutConstraintAxisVertical;
    ns2Col.spacing = 6;
    [ns2Card addSubview:ns2Col];
    [NSLayoutConstraint activateConstraints:@[
        [ns2Col.topAnchor constraintEqualToAnchor:ns2Card.topAnchor constant:8],
        [ns2Col.bottomAnchor constraintEqualToAnchor:ns2Card.bottomAnchor constant:-8],
        [ns2Col.leadingAnchor constraintEqualToAnchor:ns2Card.leadingAnchor constant:10],
        [ns2Col.trailingAnchor constraintEqualToAnchor:ns2Card.trailingAnchor constant:-10],
    ]];

    UISwitch *ns2Sw = [UISwitch new];
    self.ns2Switch = ns2Sw;
    [ns2Sw addTarget:self action:@selector(onNs2SwitchChanged:) forControlEvents:UIControlEventValueChanged];
    [ns2Col addArrangedSubview:[self rowLabeled:MCLoc(@"Switch 2 手柄直连 (BLE)", @"Switch 2 BLE (Joy-Con 2)") control:ns2Sw]];

    UIStackView *ns2ActRow = [UIStackView new];
    ns2ActRow.axis = UILayoutConstraintAxisHorizontal;
    ns2ActRow.spacing = 8;
    ns2ActRow.alignment = UIStackViewAlignmentCenter;
    UILabel *ns2Stat = [UILabel new];
    ns2Stat.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    ns2Stat.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    ns2Stat.numberOfLines = 0;
    [ns2Stat setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    self.ns2StatusLabel = ns2Stat;
    UIButton *ns2Scan = [UIButton buttonWithType:UIButtonTypeSystem];
    ns2Scan.backgroundColor = [UIColor colorWithRed:0.16 green:0.36 blue:0.52 alpha:1.0];
    ns2Scan.layer.cornerRadius = 8;
    if (@available(iOS 15.0, *)) {
        UIButtonConfiguration *scfg = [UIButtonConfiguration plainButtonConfiguration];
        scfg.contentInsets = NSDirectionalEdgeInsetsMake(5, 10, 5, 10);
        scfg.baseForegroundColor = UIColor.whiteColor;
        scfg.titleLineBreakMode = NSLineBreakByClipping;
        ns2Scan.configuration = scfg;
    }
    [ns2Scan setTitle:MCLoc(@"扫描配对", @"Pair BLE") forState:UIControlStateNormal];
    [ns2Scan setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    ns2Scan.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [ns2Scan addTarget:self action:@selector(onTapNs2Scan) forControlEvents:UIControlEventTouchUpInside];
    self.ns2ScanBtn = ns2Scan;
    [ns2ActRow addArrangedSubview:ns2Stat];
    [ns2ActRow addArrangedSubview:ns2Scan];
    [ns2Col addArrangedSubview:ns2ActRow];

    UISwitch *ns2MouseSw = [UISwitch new];
    self.ns2MouseSwitch = ns2MouseSw;
    [ns2MouseSw addTarget:self action:@selector(onNs2MouseChanged:) forControlEvents:UIControlEventValueChanged];
    [ns2Col addArrangedSubview:[self rowLabeled:MCLoc(@"JC2 光学桌面鼠标", @"JC2 Optical Mouse") control:ns2MouseSw]];

    UISwitch *ns2SwapSw = [UISwitch new];
    self.ns2SwapSwitch = ns2SwapSw;
    [ns2SwapSw addTarget:self action:@selector(onNs2SwapChanged:) forControlEvents:UIControlEventValueChanged];
    [ns2Col addArrangedSubview:[self rowLabeled:MCLoc(@"任天堂 ABXY 转 Xbox 键位", @"Swap Nintendo ABXY -> Xbox") control:ns2SwapSw]];
    [rootStack addArrangedSubview:ns2Card];

    UISegmentedControl *vpSeg = [[UISegmentedControl alloc] initWithItems:@[@"Xbox", @"PS", @"Switch"]];
    self.vpadLayoutSeg = vpSeg;
    [vpSeg addTarget:self action:@selector(onVPadLayoutChanged:) forControlEvents:UIControlEventValueChanged];
    [rootStack addArrangedSubview:[self rowLabeled:MCLoc(@"虚拟手柄按键布局", @"Virtual Pad Layout") control:vpSeg]];

    if (!isX86) {
        UIButton *vpEditBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        vpEditBtn.backgroundColor = [UIColor colorWithRed:0.18 green:0.28 blue:0.42 alpha:1.0];
        vpEditBtn.layer.cornerRadius = 10;
        [vpEditBtn.heightAnchor constraintEqualToConstant:34].active = YES;
        [vpEditBtn setTitle:MCLoc(@"🎛 编辑虚拟手柄按键布局与透明度", @"🎛 Edit Virtual Pad Layout") forState:UIControlStateNormal];
        [vpEditBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        vpEditBtn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
        [vpEditBtn addTarget:self action:@selector(onTapEditVPadLayout) forControlEvents:UIControlEventTouchUpInside];
        self.vpadEditBtn = vpEditBtn;
        [rootStack addArrangedSubview:vpEditBtn];
    }

    UIStackView *x86TouchStack = [UIStackView new];
    x86TouchStack.axis = UILayoutConstraintAxisVertical;
    x86TouchStack.spacing = 8;
    x86TouchStack.hidden = !isX86;
    UISwitch *showPillSw = [UISwitch new];
    self.showTouchPillSwitch = showPillSw;
    [showPillSw addTarget:self action:@selector(onShowTouchPillChanged:) forControlEvents:UIControlEventValueChanged];
    [x86TouchStack addArrangedSubview:[self rowLabeled:MCLoc(@"显示顶部触屏快捷胶囊", @"Show Top Touch Mode Pill") control:showPillSw]];

    UISwitch *crosshairSw = [UISwitch new];
    self.crosshairSwitch = crosshairSw;
    [crosshairSw addTarget:self action:@selector(onCrosshairChanged:) forControlEvents:UIControlEventValueChanged];
    [x86TouchStack addArrangedSubview:[self rowLabeled:MCLoc(@"显示触点准星", @"Show Touch Crosshair") control:crosshairSw]];
    self.x86TouchTogglesContainer = x86TouchStack;
    [rootStack addArrangedSubview:x86TouchStack];

    // Section C: Graphics & Runtime Tuning (Adaptive per Engine)
    UILabel *secCLbl = [self makeSectionLabel:MCLoc(@"C · 画面与运行调节", @"C · Graphics & Pacing")];
    [rootStack addArrangedSubview:secCLbl];

    UISegmentedControl *fpsSeg = [[UISegmentedControl alloc] initWithItems:@[@"60 Hz", @"80 Hz", @"120 Hz", MCLoc(@"不限", @"Unlim")]];
    self.fpsSeg = fpsSeg;
    [fpsSeg addTarget:self action:@selector(onFpsSegChanged:) forControlEvents:UIControlEventValueChanged];
    [rootStack addArrangedSubview:[self rowLabeled:MCLoc(@"帧率上限", @"FPS Cap") control:fpsSeg]];

    UISwitch *thSw = [UISwitch new];
    self.thermalSwitch = thSw;
    [thSw addTarget:self action:@selector(onThermalSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    [rootStack addArrangedSubview:[self rowLabeled:MCLoc(@"过热自动降帧护栏", @"Thermal LTPO Guard") control:thSw]];

    UIStackView *armGfx = [UIStackView new];
    armGfx.axis = UILayoutConstraintAxisVertical;
    armGfx.spacing = 8;
    armGfx.hidden = isX86;
    self.armGraphicsContainer = armGfx;

    UISegmentedControl *upSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"自动", @"Auto"), MCLoc(@"原生", @"Nat"), @"75%", @"67%", @"50%"
    ]];
    self.armUpscaleSeg = upSeg;
    [upSeg addTarget:self action:@selector(onArmUpscaleChanged:) forControlEvents:UIControlEventValueChanged];
    [armGfx addArrangedSubview:[self rowLabeled:MCLoc(@"MetalFX 超分", @"MetalFX Scale") control:upSeg]];

    UISegmentedControl *hdrSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"关", @"Off"), @"NHDR", @"Pumbo", @"BT2446A"
    ]];
    self.hdrModeSeg = hdrSeg;
    [hdrSeg addTarget:self action:@selector(onHdrModeSegChanged:) forControlEvents:UIControlEventValueChanged];
    [armGfx addArrangedSubview:[self rowLabeled:MCLoc(@"Auto HDR", @"Auto HDR") control:hdrSeg]];

    UISegmentedControl *debSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"关", @"Off"), MCLoc(@"低", @"Low"), MCLoc(@"中", @"Med")
    ]];
    self.debandSeg = debSeg;
    [debSeg addTarget:self action:@selector(onDebandChanged:) forControlEvents:UIControlEventValueChanged];
    [armGfx addArrangedSubview:[self rowLabeled:MCLoc(@"暗场去色带", @"Debanding") control:debSeg]];

    UISegmentedControl *rcasSeg = [[UISegmentedControl alloc] initWithItems:@[@"Off", @"Med", @"High"]];
    self.rcasSeg = rcasSeg;
    [rcasSeg addTarget:self action:@selector(onRcasChanged:) forControlEvents:UIControlEventValueChanged];
    [armGfx addArrangedSubview:[self rowLabeled:MCLoc(@"RCAS 锐化强度", @"RCAS Sharpness") control:rcasSeg]];

    UISwitch *fgSw = [UISwitch new];
    self.frameGenSwitch = fgSw;
    [fgSw addTarget:self action:@selector(onFrameGenChanged:) forControlEvents:UIControlEventValueChanged];
    [armGfx addArrangedSubview:[self rowLabeled:MCLoc(@"MetalFX 2x 插帧", @"MetalFX 2x Frame Gen") control:fgSw]];

    UISwitch *hapSw = [UISwitch new];
    self.hapticsSwitch = hapSw;
    [hapSw addTarget:self action:@selector(onHapticsChanged:) forControlEvents:UIControlEventValueChanged];
    [armGfx addArrangedSubview:[self rowLabeled:MCLoc(@"低频自适应音频触感", @"Adaptive Audio Haptics") control:hapSw]];
    [rootStack addArrangedSubview:armGfx];

    UIView *x86Gfx = [UIView new];
    x86Gfx.hidden = !isX86;
    x86Gfx.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    x86Gfx.layer.cornerRadius = 10;
    UILabel *x86GfxLbl = [UILabel new];
    x86GfxLbl.translatesAutoresizingMaskIntoConstraints = NO;
    x86GfxLbl.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    x86GfxLbl.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    x86GfxLbl.numberOfLines = 0;
    x86GfxLbl.text = MCLoc(@"DXMT / Wine 渲染管线 · Win32 客户区触控对齐已启用（AutoHDR/锐化由游戏内直接渲染）",
                           @"DXMT / Wine rendering pipeline · Win32 client-rect touch alignment active");
    [x86Gfx addSubview:x86GfxLbl];
    [NSLayoutConstraint activateConstraints:@[
        [x86GfxLbl.topAnchor constraintEqualToAnchor:x86Gfx.topAnchor constant:8],
        [x86GfxLbl.bottomAnchor constraintEqualToAnchor:x86Gfx.bottomAnchor constant:-8],
        [x86GfxLbl.leadingAnchor constraintEqualToAnchor:x86Gfx.leadingAnchor constant:10],
        [x86GfxLbl.trailingAnchor constraintEqualToAnchor:x86Gfx.trailingAnchor constant:-10],
    ]];
    self.x86GraphicsContainer = x86Gfx;
    self.x86GraphicsLabel = x86GfxLbl;
    [rootStack addArrangedSubview:x86Gfx];

    // Section D: Session & Visibility
    UILabel *secDLbl = [self makeSectionLabel:MCLoc(@"D · 会话与界面显隐", @"D · Session & Visibility")];
    [rootStack addArrangedSubview:secDLbl];

    UIStackView *btnRow1 = [UIStackView new];
    btnRow1.axis = UILayoutConstraintAxisHorizontal;
    btnRow1.spacing = 10;
    btnRow1.distribution = UIStackViewDistributionFillEqually;

    UIButton *hideHudBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    hideHudBtn.backgroundColor = [UIColor colorWithRed:0.20 green:0.26 blue:0.36 alpha:1.0];
    hideHudBtn.layer.cornerRadius = 12;
    [hideHudBtn.heightAnchor constraintEqualToConstant:40].active = YES;
    [hideHudBtn setTitle:MCLoc(@"👁 隐藏 HUD（无遮挡）", @"👁 Hide HUD (Clean)") forState:UIControlStateNormal];
    [hideHudBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    hideHudBtn.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    [hideHudBtn addTarget:self action:@selector(onTapHideHudCompletely) forControlEvents:UIControlEventTouchUpInside];
    self.hideHudBtn = hideHudBtn;

    UIButton *snapBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    snapBtn.backgroundColor = [UIColor colorWithRed:0.14 green:0.32 blue:0.56 alpha:1.0];
    snapBtn.layer.cornerRadius = 12;
    [snapBtn.heightAnchor constraintEqualToConstant:40].active = YES;
    [snapBtn setTitle:MCLoc(@"立即同步存档", @"Quick Save Sync") forState:UIControlStateNormal];
    [snapBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    snapBtn.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    [snapBtn addTarget:self action:@selector(onTapSnapshot) forControlEvents:UIControlEventTouchUpInside];
    self.snapshotBtn = snapBtn;

    [btnRow1 addArrangedSubview:hideHudBtn];
    [btnRow1 addArrangedSubview:snapBtn];
    [rootStack addArrangedSubview:btnRow1];

    UIStackView *btnRow2 = [UIStackView new];
    btnRow2.axis = UILayoutConstraintAxisHorizontal;
    btnRow2.spacing = 10;
    btnRow2.distribution = UIStackViewDistributionFillEqually;

    UIButton *exitBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    exitBtn.backgroundColor = [UIColor colorWithRed:0.56 green:0.16 blue:0.18 alpha:1.0];
    exitBtn.layer.cornerRadius = 12;
    [exitBtn.heightAnchor constraintEqualToConstant:40].active = YES;
    [exitBtn setTitle:MCLoc(@"退出游戏", @"Exit Game") forState:UIControlStateNormal];
    [exitBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    exitBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    [exitBtn addTarget:self action:@selector(onTapCleanExit) forControlEvents:UIControlEventTouchUpInside];
    self.exitBtn = exitBtn;

    UIButton *doctorBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    doctorBtn.backgroundColor = [UIColor colorWithRed:0.13 green:0.36 blue:0.44 alpha:1.0];
    doctorBtn.layer.cornerRadius = 12;
    [doctorBtn.heightAnchor constraintEqualToConstant:40].active = YES;
    [doctorBtn setTitle:MCLoc(@"🛠 一键自检 (Doctor)", @"🛠 Diagnostics") forState:UIControlStateNormal];
    [doctorBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    doctorBtn.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    [doctorBtn addTarget:self action:@selector(onTapRuntimeDoctor) forControlEvents:UIControlEventTouchUpInside];
    self.doctorBtn = doctorBtn;

    [btnRow2 addArrangedSubview:exitBtn];
    [btnRow2 addArrangedSubview:doctorBtn];
    [rootStack addArrangedSubview:btnRow2];

    NSMutableArray *focusList = [NSMutableArray arrayWithObjects:
        miniSw, touchSeg, topKbdBtn, padPanelBtn, gpCtrlSw, gpModeSeg, ns2Sw, vpSeg, nil];
    if (!isX86) {
        [focusList addObjectsFromArray:@[upSeg, hdrSeg, debSeg, rcasSeg, fgSw, hapSw]];
    } else {
        [focusList addObjectsFromArray:@[showPillSw, crosshairSw]];
    }
    [focusList addObjectsFromArray:@[fpsSeg, thSw, hideHudBtn, snapBtn, exitBtn, doctorBtn]];
    self.focusableRows = focusList;

    if (isX86) {
        MCX86VirtualPadView *xpad = [[MCX86VirtualPadView alloc] initWithFrame:self.view.bounds];
        xpad.translatesAutoresizingMaskIntoConstraints = NO;
        xpad.hidden = YES;
        [self.view insertSubview:xpad belowSubview:backdrop];
        [NSLayoutConstraint activateConstraints:@[
            [xpad.topAnchor constraintEqualToAnchor:self.view.topAnchor],
            [xpad.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
            [xpad.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
            [xpad.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        ]];
        self.x86VirtualPadView = xpad;
    }

    MCBuiltinFloatingKeyboardView *bkbd = [[MCBuiltinFloatingKeyboardView alloc] initWithFrame:CGRectZero];
    bkbd.hidden = YES;
    __weak typeof(self) weakHudSelf = self;
    bkbd.onRequestHide = ^{
        weakHudSelf.builtinKbdView.hidden = YES;
        machbox_diag_log(MB_DIAG_INFO, "KBD", "builtin floating keyboard hidden");
    };
    bkbd.onRequestSystemKeyboard = ^{
        weakHudSelf.builtinKbdView.hidden = YES;
        [NSNotificationCenter.defaultCenter postNotificationName:MCGameKeyboardForceSystemNotification object:nil];
    };
    [self.view insertSubview:bkbd belowSubview:backdrop];
    self.builtinKbdView = bkbd;

    UILabel *toast = [UILabel new];
    toast.translatesAutoresizingMaskIntoConstraints = NO;
    toast.userInteractionEnabled = NO;
    toast.backgroundColor = [UIColor colorWithRed:0.08 green:0.16 blue:0.24 alpha:0.94];
    toast.textColor = UIColor.whiteColor;
    toast.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    toast.textAlignment = NSTextAlignmentCenter;
    toast.numberOfLines = 2;
    toast.layer.cornerRadius = 14;
    toast.layer.borderWidth = 0.75;
    toast.layer.borderColor = [UIColor colorWithRed:0.35 green:0.85 blue:1.0 alpha:0.4].CGColor;
    toast.clipsToBounds = YES;
    toast.hidden = YES;
    [self.view addSubview:toast];
    self.toastLabel = toast;

    self.capsuleTrailingConstraint = [capsule.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-12];
    self.capsuleTopConstraint = [capsule.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8];
    self.edgeHandleLeadingConstraint = [edgeHandle.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:2];
    self.edgeHandleTrailingConstraint = [edgeHandle.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-2];
    self.edgeHandleTopConstraint = [edgeHandle.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8];
    self.edgeHandleLeadingConstraint.active = NO;

    NSLayoutConstraint *panelHeightFit = [panel.heightAnchor constraintEqualToAnchor:panelScroll.contentLayoutGuide.heightAnchor constant:32];
    panelHeightFit.priority = UILayoutPriorityDefaultHigh;
    NSLayoutConstraint *stripTrailAlign = [strip.trailingAnchor constraintEqualToAnchor:capsule.trailingAnchor];
    stripTrailAlign.priority = UILayoutPriorityDefaultHigh;

    [NSLayoutConstraint activateConstraints:@[
        self.capsuleTrailingConstraint,
        self.capsuleTopConstraint,
        [capsule.heightAnchor constraintEqualToConstant:30],
        [capsule.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:12],

        self.edgeHandleTrailingConstraint,
        self.edgeHandleTopConstraint,
        [edgeHandle.widthAnchor constraintEqualToConstant:10],
        [edgeHandle.heightAnchor constraintEqualToConstant:48],

        [miniPerf.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
        [miniPerf.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:12],

        [strip.topAnchor constraintEqualToAnchor:capsule.bottomAnchor constant:6],
        stripTrailAlign,
        [strip.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-12],
        [strip.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:12],

        [backdrop.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [backdrop.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [backdrop.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [backdrop.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [panel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [panel.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [panel.widthAnchor constraintLessThanOrEqualToConstant:520],
        [panel.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:16],
        [panel.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-16],
        [panel.heightAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.heightAnchor constant:-20],
        panelHeightFit,

        [panelScroll.topAnchor constraintEqualToAnchor:panel.topAnchor constant:16],
        [panelScroll.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor constant:-16],
        [panelScroll.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:16],
        [panelScroll.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-16],

        [rootStack.topAnchor constraintEqualToAnchor:panelScroll.contentLayoutGuide.topAnchor],
        [rootStack.bottomAnchor constraintEqualToAnchor:panelScroll.contentLayoutGuide.bottomAnchor],
        [rootStack.leadingAnchor constraintEqualToAnchor:panelScroll.contentLayoutGuide.leadingAnchor],
        [rootStack.trailingAnchor constraintEqualToAnchor:panelScroll.contentLayoutGuide.trailingAnchor],
        [rootStack.widthAnchor constraintEqualToAnchor:panelScroll.frameLayoutGuide.widthAnchor],

        [toast.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12],
        [toast.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [toast.widthAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.widthAnchor constant:-32],
        [toast.widthAnchor constraintGreaterThanOrEqualToConstant:220],
        [toast.heightAnchor constraintGreaterThanOrEqualToConstant:34],

        [bkbd.centerXAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.centerXAnchor],
        [bkbd.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-8],
        [bkbd.widthAnchor constraintLessThanOrEqualToConstant:520],
        [bkbd.widthAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.widthAnchor constant:-16],
        [bkbd.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:8],
        [bkbd.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-8],
    ]];

    [self reloadControlsFromState];
    [self refreshOverlayVisibilityState];
    [self scheduleTouchPillIdleFade];
    [self restartPerfTimer];
}

- (void)clampOverlayPositionsToSafeArea {
    CGRect safe = self.view.safeAreaLayoutGuide.layoutFrame;
    if (safe.size.width <= 0.0 || safe.size.height <= 0.0) return;

    CGFloat capW = MAX(100.0, self.unifiedCapsuleView.bounds.size.width);
    CGFloat minTrailing = -(MAX(2.0, safe.size.width - capW - 2.0));
    CGFloat maxTopCap = MAX(4.0, safe.size.height - 34.0);
    self.capsuleTrailingConstraint.constant = MAX(minTrailing, MIN(-2.0, self.capsuleTrailingConstraint.constant));
    self.capsuleTopConstraint.constant = MAX(4.0, MIN(maxTopCap, self.capsuleTopConstraint.constant));

    CGFloat maxTopEdge = MAX(4.0, safe.size.height - 52.0);
    self.edgeHandleTopConstraint.constant = MAX(4.0, MIN(maxTopEdge, self.edgeHandleTopConstraint.constant));

    if (self.builtinKbdView && !self.builtinKbdView.hidden) {
        [self.builtinKbdView clampToSuperviewSafeArea];
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self clampOverlayPositionsToSafeArea];
}

- (void)viewSafeAreaInsetsDidChange {
    [super viewSafeAreaInsetsDidChange];
    [self clampOverlayPositionsToSafeArea];
}

- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    __weak typeof(self) weakSelf = self;
    [coordinator animateAlongsideTransition:^(__unused id<UIViewControllerTransitionCoordinatorContext> ctx) {
        [weakSelf clampOverlayPositionsToSafeArea];
        [weakSelf.view layoutIfNeeded];
    } completion:^(__unused id<UIViewControllerTransitionCoordinatorContext> ctx) {
        [weakSelf clampOverlayPositionsToSafeArea];
        [weakSelf.view layoutIfNeeded];
    }];
}

- (UILabel *)makeSectionLabel:(NSString *)title {
    UILabel *l = [UILabel new];
    l.text = title;
    l.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    l.textColor = [UIColor colorWithRed:0.45 green:0.86 blue:0.98 alpha:0.95];
    return l;
}

- (UIView *)rowLabeled:(NSString *)title control:(UIView *)ctrl {
    UIStackView *row = [UIStackView new];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 12;
    row.alignment = UIStackViewAlignmentCenter;
    UILabel *lbl = [UILabel new];
    lbl.text = title;
    lbl.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightMedium];
    lbl.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    [lbl setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [row addArrangedSubview:lbl];
    [row addArrangedSubview:ctrl];
    return row;
}

- (void)restartPerfTimer {
    [self.perfTimer invalidate];
    self.perfTimer = nil;
    NSTimeInterval interval = self.expanded ? 0.5 : 1.0;
    __weak typeof(self) weakSelf = self;
    self.perfTimer = [NSTimer scheduledTimerWithTimeInterval:interval repeats:YES block:^(__unused NSTimer *t) {
        [weakSelf refreshLiveMetrics];
    }];
}

- (void)refreshOverlayVisibilityState {
    BOOL showMini = [NSUserDefaults.standardUserDefaults boolForKey:kMCShowMiniPerfBarKey];
    self.miniPerfSwitch.on = showMini;

    if (self.fullHidden) {
        self.unifiedCapsuleView.hidden = YES;
        self.edgeHandleView.hidden = YES;
        self.touchStripView.hidden = YES;
        self.touchStripExpanded = NO;
        self.miniPerfBarView.hidden = YES;
        self.backdropView.hidden = YES;
        self.panelView.hidden = YES;
        return;
    }

    self.miniPerfBarView.hidden = !showMini;
    if (self.expanded) {
        self.unifiedCapsuleView.hidden = YES;
        self.edgeHandleView.hidden = YES;
        self.touchStripView.hidden = YES;
        self.touchStripExpanded = NO;
        self.backdropView.hidden = NO;
        self.panelView.hidden = NO;
    } else if (self.edgeDocked) {
        self.unifiedCapsuleView.hidden = YES;
        self.touchStripView.hidden = YES;
        self.touchStripExpanded = NO;
        self.edgeHandleLeadingConstraint.active = self.edgeDockedLeft;
        self.edgeHandleTrailingConstraint.active = !self.edgeDockedLeft;
        self.edgeHandleView.hidden = NO;
        self.backdropView.hidden = YES;
        self.panelView.hidden = YES;
    } else {
        self.edgeHandleView.hidden = YES;
        self.unifiedCapsuleView.hidden = NO;
        self.backdropView.hidden = YES;
        self.panelView.hidden = YES;
    }
}

- (void)reloadControlsFromState {
    [self refreshTouchMouseControls];

    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    self.miniPerfSwitch.on = [ud boolForKey:kMCShowMiniPerfBarKey];

    MCGamepadBus *gpb = [MCGamepadBus shared];
    self.gamepadControlSwitch.on = gpb.isControlEnabled;
    self.gamepadModeSeg.selectedSegmentIndex = (gpb.workMode == MCGamepadWorkModeKBM) ? 1 : 0;
    self.connectedPadLabel.text = [gpb connectedControllersSummary];
    self.ns2Switch.on = [gpb ns2Enabled];
    self.ns2MouseSwitch.on = [gpb ns2OpticalMouseEnabled];
    self.ns2SwapSwitch.on = [gpb ns2SwapABXY];
    self.ns2StatusLabel.text = [NSString stringWithFormat:@"NS2 BLE: %@", [gpb ns2StatusSummary]];

    NSString *vpCur = [[ShimVirtualPadGetLayout() ?: @"xbox" lowercaseString] copy];
    self.vpadLayoutSeg.selectedSegmentIndex = [vpCur isEqualToString:@"ps"] ? 1 : ([vpCur isEqualToString:@"ns"] ? 2 : 0);

    NSString *rawCapStr = nil;
    if (self.gameId.length) {
        NSDictionary *perGame = [ud dictionaryForKey:@"MCPerGameFrameCaps"];
        id v = perGame[self.gameId];
        if ([v isKindOfClass:NSString.class]) rawCapStr = v;
    }
    if (!rawCapStr.length) rawCapStr = [ud stringForKey:@"MCFrameCap"] ?: @"60";
    if ([rawCapStr isEqualToString:@"0"] || [rawCapStr.lowercaseString isEqualToString:@"unlimited"]) {
        self.fpsSeg.selectedSegmentIndex = 3;
    } else {
        NSInteger iv = [rawCapStr integerValue];
        self.fpsSeg.selectedSegmentIndex = (iv == 120) ? 2 : ((iv == 80) ? 1 : 0);
    }

    self.thermalSwitch.on = MCThermalGuard.shared.guardEnabled;

    if (![self isX86Engine]) {
        BOOL padOn = ShimOverlayIsVirtualPadEnabled();
        [self refreshVirtualPadIndicators:padOn];

        float fps = 0.0f, ms = 0.0f;
        uint32_t thr = 0, cap = 60;
        int hdr = 0, rcas = 1, fg = 0;
        char pipe[192] = "";
        ShimQueryTelemetrySummary(&fps, &ms, &thr, &cap, &hdr, &rcas, &fg, pipe, sizeof(pipe));

        NSString *upStr = ([ud stringForKey:@"MCUpscaleMode"] ?: @"auto").lowercaseString;
        NSInteger upIdx = [upStr isEqualToString:@"off"] ? 1 : ([upStr isEqualToString:@"quality"] ? 2 : ([upStr isEqualToString:@"balanced"] ? 3 : ([upStr isEqualToString:@"performance"] ? 4 : 0)));
        self.armUpscaleSeg.selectedSegmentIndex = upIdx;

        NSString *hdrStr = ([ud stringForKey:@"MCAutoHDRMode"] ?: @"pumbo").lowercaseString;
        NSInteger hdrIdx = ([hdrStr isEqualToString:@"off"] || [hdrStr isEqualToString:@"0"]) ? 0 : ([hdrStr isEqualToString:@"nhdr"] ? 1 : ([hdrStr isEqualToString:@"bt2446a"] ? 3 : 2));
        self.hdrModeSeg.selectedSegmentIndex = hdrIdx;

        NSString *dbStr = ([ud stringForKey:@"MCDebandMode"] ?: @"low").lowercaseString;
        self.debandSeg.selectedSegmentIndex = [dbStr isEqualToString:@"off"] ? 0 : ([dbStr isEqualToString:@"medium"] ? 2 : 1);

        NSString *sharp = ([ud stringForKey:@"MCSharpnessMode"] ?: @"medium").lowercaseString;
        self.rcasSeg.selectedSegmentIndex = [sharp isEqualToString:@"off"] ? 0 : ([sharp isEqualToString:@"high"] ? 2 : 1);

        NSString *fgStr = ([ud stringForKey:@"MCFrameGenMode"] ?: @"off").lowercaseString;
        self.frameGenSwitch.on = ([fgStr isEqualToString:@"2x"] || [fgStr isEqualToString:@"2x_force"] || [fgStr isEqualToString:@"force"] || fg != 0);

        NSString *hap = ([ud stringForKey:@"MCHapticsMode"] ?: @"auto").lowercaseString;
        self.hapticsSwitch.on = !([hap isEqualToString:@"off"] || [hap isEqualToString:@"0"]);
    } else {
        BOOL xpadOn = (self.x86VirtualPadView != nil && !self.x86VirtualPadView.hidden);
        [self refreshVirtualPadIndicators:xpadOn];
    }
    [self refreshLiveMetrics];
}

- (void)refreshVirtualPadIndicators:(BOOL)padOn {
    self.virtualPadCapsuleBtn.alpha = padOn ? 1.0 : 0.72;
    self.virtualPadCapsuleBtn.backgroundColor = padOn
        ? [UIColor colorWithRed:0.14 green:0.55 blue:0.46 alpha:0.9]
        : UIColor.clearColor;
    if (self.hudVirtualPadBtn) {
        [self.hudVirtualPadBtn setTitle:(padOn
            ? MCLoc(@"🎮 虚拟手柄: 开", @"🎮 Virtual Pad: On")
            : MCLoc(@"🎮 虚拟手柄: 关", @"🎮 Virtual Pad: Off")) forState:UIControlStateNormal];
        self.hudVirtualPadBtn.backgroundColor = padOn
            ? [UIColor colorWithRed:0.14 green:0.52 blue:0.42 alpha:1.0]
            : [UIColor colorWithRed:0.18 green:0.24 blue:0.36 alpha:1.0];
    }
}

- (void)refreshTouchMouseControls {
    BOOL isX86 = [self isX86Engine];
    if (isX86) {
        MachBoxTouchMouseMode mode = [MCTouchMouseController shared].mode;
        NSInteger segIdx = (NSInteger)mode;
        if (segIdx < 0 || segIdx > 3) segIdx = 0;
        if (self.touchMouseSeg.selectedSegmentIndex != segIdx) {
            self.touchMouseSeg.selectedSegmentIndex = segIdx;
        }
        self.touchMouseHintLabel.text = [MCTouchMouseController hintForMode:mode];
        BOOL showPillSetting = [MCTouchMouseController shared].showTouchPill;
        self.showTouchPillSwitch.on = showPillSetting;
        self.crosshairSwitch.on = [MCTouchMouseController shared].showTouchCrosshair;

        NSString *pillTitle = [NSString stringWithFormat:@"👆 %@ ▾", [MCTouchMouseController titleForMode:mode]];
        [self.touchPillButton setTitle:pillTitle forState:UIControlStateNormal];
        self.touchPillButton.hidden = !showPillSetting;
        self.touchSepView.hidden = !showPillSetting;
        if (!showPillSetting || self.expanded) {
            self.touchStripExpanded = NO;
            self.touchStripView.hidden = YES;
        }
        for (UIButton *sb in self.touchStripButtons) {
            BOOL active = (sb.tag == segIdx);
            sb.backgroundColor = active
                ? [UIColor colorWithRed:0.12 green:0.50 blue:0.48 alpha:1.0]
                : [UIColor colorWithWhite:1.0 alpha:0.08];
        }
    } else {
        MCArmTouchMode amode = [self currentArmTouchMode];
        NSInteger segIdx = (NSInteger)amode;
        if (self.touchMouseSeg.selectedSegmentIndex != segIdx) {
            self.touchMouseSeg.selectedSegmentIndex = segIdx;
        }
        self.touchMouseHintLabel.text = [self armTouchHintForMode:amode];
        NSString *pillTitle = [NSString stringWithFormat:@"👆 %@ ▾", [self armTouchTitleForMode:amode]];
        [self.touchPillButton setTitle:pillTitle forState:UIControlStateNormal];
        self.touchPillButton.hidden = NO;
        self.touchSepView.hidden = NO;
        for (UIButton *sb in self.touchStripButtons) {
            BOOL active = (sb.tag == segIdx);
            sb.backgroundColor = active
                ? [UIColor colorWithRed:0.12 green:0.50 blue:0.48 alpha:1.0]
                : [UIColor colorWithWhite:1.0 alpha:0.08];
        }
    }
    [self refreshOverlayVisibilityState];
}

- (void)scheduleTouchPillIdleFade {
    [self.touchPillIdleTimer invalidate];
    self.touchPillIdleTimer = nil;
    if (self.fullHidden || self.edgeDocked || self.unifiedCapsuleView.hidden || self.touchStripExpanded) {
        self.unifiedCapsuleView.alpha = 1.0;
        return;
    }
    self.unifiedCapsuleView.alpha = 1.0;
    __weak typeof(self) weakSelf = self;
    self.touchPillIdleTimer = [NSTimer scheduledTimerWithTimeInterval:3.0 repeats:NO block:^(__unused NSTimer *t) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s.unifiedCapsuleView.hidden || s.touchStripExpanded || s.edgeDocked || s.fullHidden) return;
        [UIView animateWithDuration:0.35 animations:^{
            s.unifiedCapsuleView.alpha = 0.25;
        }];
    }];
}

- (void)onTouchMouseModeChangedNotification:(NSNotification *)n {
    (void)n;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self refreshTouchMouseControls];
    });
}

- (void)onTouchCrosshairNotification:(NSNotification *)n {
    NSDictionary *info = n.userInfo;
    NSValue *tVal = info[@"touchWindowPoint"];
    NSValue *gVal = info[@"targetWindowPoint"];
    if (!tVal || !gVal) return;
    CGPoint touchWinPt = tVal.CGPointValue;
    CGPoint targetWinPt = gVal.CGPointValue;
    dispatch_async(dispatch_get_main_queue(), ^{
        CGPoint tp = [self.view convertPoint:touchWinPt fromView:nil];
        CGPoint gp = [self.view convertPoint:targetWinPt fromView:nil];

        UIView *redDot = [[UIView alloc] initWithFrame:CGRectMake(tp.x - 7.0, tp.y - 7.0, 14.0, 14.0)];
        redDot.layer.cornerRadius = 7.0;
        redDot.layer.borderWidth = 2.0;
        redDot.layer.borderColor = UIColor.systemRedColor.CGColor;
        redDot.backgroundColor = [UIColor colorWithRed:1.0 green:0.2 blue:0.2 alpha:0.25];
        redDot.userInteractionEnabled = NO;
        [self.view addSubview:redDot];

        UIView *greenCross = [[UIView alloc] initWithFrame:CGRectMake(gp.x - 9.0, gp.y - 9.0, 18.0, 18.0)];
        greenCross.userInteractionEnabled = NO;
        UIView *hLine = [[UIView alloc] initWithFrame:CGRectMake(0.0, 8.0, 18.0, 2.0)];
        hLine.backgroundColor = UIColor.systemGreenColor;
        UIView *vLine = [[UIView alloc] initWithFrame:CGRectMake(8.0, 0.0, 2.0, 18.0)];
        vLine.backgroundColor = UIColor.systemGreenColor;
        [greenCross addSubview:hLine];
        [greenCross addSubview:vLine];
        [self.view addSubview:greenCross];

        [UIView animateWithDuration:0.60 animations:^{
            redDot.alpha = 0.0;
            greenCross.alpha = 0.0;
        } completion:^(__unused BOOL finished) {
            [redDot removeFromSuperview];
            [greenCross removeFromSuperview];
        }];
    });
}

- (void)onTapTouchPill {
    self.touchStripExpanded = !self.touchStripExpanded;
    self.touchStripView.hidden = !self.touchStripExpanded;
    [self scheduleTouchPillIdleFade];
}

- (void)onTapEdgeHandle {
    self.edgeDocked = NO;
    CGRect safe = self.view.safeAreaLayoutGuide.layoutFrame;
    CGFloat capW = MAX(120.0, self.unifiedCapsuleView.bounds.size.width);
    if (self.edgeDockedLeft) {
        self.capsuleTrailingConstraint.constant = -(MAX(12.0, safe.size.width - capW - 12.0));
    } else {
        self.capsuleTrailingConstraint.constant = -12.0;
    }
    [self refreshOverlayVisibilityState];
    [self.view layoutIfNeeded];
    [self scheduleTouchPillIdleFade];
}

- (void)onPanTouchPill:(UIPanGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateBegan) {
        [self.touchPillIdleTimer invalidate];
        self.touchPillIdleTimer = nil;
        self.unifiedCapsuleView.alpha = 1.0;
    } else if (gr.state == UIGestureRecognizerStateChanged) {
        CGPoint tr = [gr translationInView:self.view];
        [gr setTranslation:CGPointZero inView:self.view];
        CGRect safe = self.view.safeAreaLayoutGuide.layoutFrame;
        CGFloat capW = MAX(100.0, self.unifiedCapsuleView.bounds.size.width);
        CGFloat minTrailing = -(MAX(0.0, safe.size.width - capW - 2.0));
        CGFloat maxTop = MAX(8.0, safe.size.height - 64.0);
        self.capsuleTrailingConstraint.constant = MAX(minTrailing, MIN(-2.0, self.capsuleTrailingConstraint.constant + tr.x));
        self.capsuleTopConstraint.constant = MAX(4.0, MIN(maxTop, self.capsuleTopConstraint.constant + tr.y));
        [self.view layoutIfNeeded];
    } else if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
        [self.view layoutIfNeeded];
        CGRect safe = self.view.safeAreaLayoutGuide.layoutFrame;
        CGRect capFrame = self.unifiedCapsuleView.frame;
        CGFloat distLeft = CGRectGetMinX(capFrame) - CGRectGetMinX(safe);
        CGFloat distRight = CGRectGetMaxX(safe) - CGRectGetMaxX(capFrame);
        if (distLeft <= 24.0 || distRight <= 24.0) {
            self.edgeDocked = YES;
            self.edgeDockedLeft = (distLeft < distRight);
            CGFloat maxEdgeTop = MAX(4.0, safe.size.height - 52.0);
            self.edgeHandleTopConstraint.constant = MAX(4.0, MIN(maxEdgeTop, self.capsuleTopConstraint.constant - 6.0));
            [self refreshOverlayVisibilityState];
            [self clampOverlayPositionsToSafeArea];
        } else {
            [self clampOverlayPositionsToSafeArea];
            [self scheduleTouchPillIdleFade];
        }
    }
}

- (void)onTapTouchStripOption:(UIButton *)sender {
    if ([self isX86Engine]) {
        MachBoxTouchMouseMode mode = (MachBoxTouchMouseMode)sender.tag;
        [[MCTouchMouseController shared] setMode:mode
                                  persistForGameId:self.gameId
                                        workingDir:self.workingDir];
        self.touchStripExpanded = NO;
        self.touchStripView.hidden = YES;
        [self refreshTouchMouseControls];
        [self scheduleTouchPillIdleFade];
        [self showToast:[MCTouchMouseController hintForMode:mode]];
    } else {
        MCArmTouchMode amode = (MCArmTouchMode)MAX(0, MIN(2, (NSInteger)sender.tag));
        [self setArmTouchMode:amode];
        self.touchStripExpanded = NO;
        self.touchStripView.hidden = YES;
        [self refreshTouchMouseControls];
        [self scheduleTouchPillIdleFade];
        [self showToast:[self armTouchHintForMode:amode]];
    }
}

- (void)onTouchMouseSegChanged:(UISegmentedControl *)seg {
    NSInteger idx = seg.selectedSegmentIndex;
    if ([self isX86Engine]) {
        if (idx < 0 || idx > 3) idx = 0;
        MachBoxTouchMouseMode mode = (MachBoxTouchMouseMode)idx;
        [[MCTouchMouseController shared] setMode:mode
                                  persistForGameId:self.gameId
                                        workingDir:self.workingDir];
    } else {
        if (idx < 0 || idx > 2) idx = 0;
        [self setArmTouchMode:(MCArmTouchMode)idx];
    }
    [self refreshTouchMouseControls];
    [self scheduleTouchPillIdleFade];
}

- (void)onTapVirtualPadToggle {
    if ([self isX86Engine]) {
        BOOL nextShow = (self.x86VirtualPadView != nil && self.x86VirtualPadView.hidden);
        self.x86VirtualPadView.hidden = !nextShow;
        if (nextShow) {
            [self.x86VirtualPadView reloadLabelsForLayout:ShimVirtualPadGetGlobalLayout()];
            if (![MCGamepadBus shared].isControlEnabled) {
                [MCGamepadBus shared].controlEnabled = YES;
                self.gamepadControlSwitch.on = YES;
            }
        }
        [self refreshVirtualPadIndicators:nextShow];
        [self scheduleTouchPillIdleFade];
        return;
    }
    ShimOverlayToggleVirtualPad();
    BOOL padOn = ShimOverlayIsVirtualPadEnabled();
    [self refreshVirtualPadIndicators:padOn];
    [self scheduleTouchPillIdleFade];
}

- (void)onGamepadBusChangedNotification:(NSNotification *)n {
    (void)n;
    dispatch_async(dispatch_get_main_queue(), ^{
        MCGamepadBus *gpb = [MCGamepadBus shared];
        self.gamepadControlSwitch.on = gpb.isControlEnabled;
        self.gamepadModeSeg.selectedSegmentIndex = (gpb.workMode == MCGamepadWorkModeKBM) ? 1 : 0;
        self.connectedPadLabel.text = [gpb connectedControllersSummary];
        self.ns2StatusLabel.text = [NSString stringWithFormat:@"NS2 BLE: %@", [gpb ns2StatusSummary]];
    });
}

- (void)onGamepadControlChanged:(UISwitch *)sw {
    [MCGamepadBus shared].controlEnabled = sw.on;
    self.connectedPadLabel.text = [[MCGamepadBus shared] connectedControllersSummary];
}

- (void)onGamepadModeChanged:(UISegmentedControl *)seg {
    MCGamepadWorkMode mode = (seg.selectedSegmentIndex == 1) ? MCGamepadWorkModeKBM : MCGamepadWorkModeNative;
    [MCGamepadBus shared].workMode = mode;
    [self showToast:(mode == MCGamepadWorkModeKBM)
        ? MCLoc(@"已切换：手柄映射键盘鼠标", @"Gamepad -> Keyboard & Mouse")
        : MCLoc(@"已切换：原生手柄 (XInput + DirectInput)", @"Native Gamepad (XInput + DirectInput)")];
    [self refreshLiveMetrics];
}

- (void)onNs2SwitchChanged:(UISwitch *)sw {
    [[MCGamepadBus shared] setNs2Enabled:sw.on];
    self.ns2StatusLabel.text = [NSString stringWithFormat:@"NS2 BLE: %@", [[MCGamepadBus shared] ns2StatusSummary]];
}

- (void)onTapNs2Scan {
    [[MCGamepadBus shared] ns2ScanNow];
    self.ns2Switch.on = YES;
    self.ns2StatusLabel.text = [NSString stringWithFormat:@"NS2 BLE: %@", [[MCGamepadBus shared] ns2StatusSummary]];
    [self showToast:MCLoc(@"正在扫描 Joy-Con 2 / Pro 2（请长按手柄 SYNC 键）", @"Scanning for Switch 2 controller (hold SYNC)...")];
}

- (void)onNs2MouseChanged:(UISwitch *)sw {
    [[MCGamepadBus shared] setNs2OpticalMouseEnabled:sw.on];
}

- (void)onNs2SwapChanged:(UISwitch *)sw {
    [[MCGamepadBus shared] setNs2SwapABXY:sw.on];
}

- (void)onVPadLayoutChanged:(UISegmentedControl *)seg {
    static NSString *const keys[] = {@"xbox", @"ps", @"ns"};
    NSInteger idx = MAX(0, MIN(2, seg.selectedSegmentIndex));
    NSString *layout = keys[(NSUInteger)idx];
    ShimVirtualPadSetGlobalLayout(layout);
    if (self.x86VirtualPadView) {
        [self.x86VirtualPadView reloadLabelsForLayout:layout];
    }
}

- (void)onTapEditVPadLayout {
    if ([self isX86Engine]) return;
    [self collapseHUD];
    ShimOverlayEnterPadEditMode();
}

- (void)onShowTouchPillChanged:(UISwitch *)sw {
    [MCTouchMouseController shared].showTouchPill = sw.on;
    [MCThermalGuard.shared syncControlBlockNow];
    [self refreshTouchMouseControls];
    [self scheduleTouchPillIdleFade];
}

- (void)onCrosshairChanged:(UISwitch *)sw {
    [MCTouchMouseController shared].showTouchCrosshair = sw.on;
}

- (void)onMiniPerfChanged:(UISwitch *)sw {
    [NSUserDefaults.standardUserDefaults setBool:sw.on forKey:kMCShowMiniPerfBarKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    ShimPerfHUDSetEnabled(sw.on);
    [self refreshOverlayVisibilityState];
    [self refreshLiveMetrics];
}

- (void)refreshLiveMetrics {
    float fps = 0.0f, ms = 0.0f;
    uint32_t threads = 0, effCap = MCThermalGuard.shared.effectiveFpsCap;
    int hdrMode = 0, rcasMode = 1, fgMode = 0;
    char pipe[192] = "";

    if (![self isX86Engine]) {
        ShimQueryTelemetrySummary(&fps, &ms, &threads, &effCap, &hdrMode, &rcasMode, &fgMode, pipe, sizeof(pipe));
        [self refreshVirtualPadIndicators:ShimOverlayIsVirtualPadEnabled()];
    } else {
        typedef void (*madeira_perf_fn_t)(float *, float *);
        typedef uint64_t (*madeira_fc_fn_t)(void);
        typedef void (*madeira_size_fn_t)(int32_t *, int32_t *);
        static madeira_perf_fn_t perfFn = NULL;
        static madeira_fc_fn_t fcFn = NULL;
        static madeira_size_fn_t sizeFn = NULL;
        static dispatch_once_t symOnce;
        dispatch_once(&symOnce, ^{
            perfFn = (madeira_perf_fn_t)dlsym(RTLD_DEFAULT, "machbox_madeira_get_live_perf");
            fcFn = (madeira_fc_fn_t)dlsym(RTLD_DEFAULT, "machbox_madeira_frame_count");
            sizeFn = (madeira_size_fn_t)dlsym(RTLD_DEFAULT, "machbox_madeira_get_guest_size");
        });
        if (perfFn) {
            perfFn(&fps, &ms);
        } else if (fcFn) {
            uint64_t cur = fcFn();
            CFTimeInterval now = CACurrentMediaTime();
            if (self.x86PrevTime > 0.0 && (now - self.x86PrevTime) >= 0.20) {
                uint64_t df = (cur >= self.x86PrevFrames) ? (cur - self.x86PrevFrames) : cur;
                if (df > 0) {
                    float inst = (float)((double)df / (now - self.x86PrevTime));
                    self.x86SmoothedFps = (self.x86SmoothedFps > 0.5f)
                        ? (0.65f * inst + 0.35f * self.x86SmoothedFps)
                        : inst;
                }
                self.x86PrevFrames = cur;
                self.x86PrevTime = now;
            } else if (self.x86PrevTime <= 0.0) {
                self.x86PrevFrames = cur;
                self.x86PrevTime = now;
            }
            fps = self.x86SmoothedFps;
            ms = (fps > 0.5f) ? (1000.0f / fps) : 0.0f;
        }
        int32_t gw = 1280, gh = 720;
        if (sizeFn) sizeFn(&gw, &gh);
        thread_act_array_t list = NULL;
        mach_msg_type_number_t count = 0;
        if (task_threads(mach_task_self(), &list, &count) == KERN_SUCCESS) {
            threads = (uint32_t)count;
            vm_deallocate(mach_task_self(), (vm_address_t)list, (vm_size_t)count * sizeof(thread_t));
        }
        MCGamepadBus *gpb = [MCGamepadBus shared];
        NSString *padModeTxt = !gpb.isControlEnabled
            ? @"Pad Off"
            : (gpb.workMode == MCGamepadWorkModeKBM ? @"Pad->KBM" : @"XInput+DInput");
        snprintf(pipe, sizeof(pipe), "DXMT %dx%d · %s · Cap %u Hz", gw, gh, padModeTxt.UTF8String ?: "XInput+DInput", effCap);
        self.x86GraphicsLabel.text = [NSString stringWithFormat:
            MCLoc(@"DXMT / Wine 渲染 (%dx%d) · 手柄桥接：%@ · Win32 客户区触控对齐",
                  @"DXMT / Wine (%dx%d) · Controller: %@ · Win32 client-rect touch"),
            gw, gh, padModeTxt];
        [self refreshVirtualPadIndicators:(self.x86VirtualPadView != nil && !self.x86VirtualPadView.hidden)];
    }

    if (self.expanded) {
        MCGamepadBus *gpb = [MCGamepadBus shared];
        self.connectedPadLabel.text = [gpb connectedControllersSummary];
        self.ns2StatusLabel.text = [NSString stringWithFormat:@"NS2 BLE: %@", [gpb ns2StatusSummary]];
    }

    uint64_t availMB = 0;
#if __has_include(<os/proc.h>) && TARGET_OS_IPHONE
    availMB = (uint64_t)(os_proc_available_memory() / (1024ULL * 1024ULL));
#endif
    MachBoxThermalLevel lvl = MCThermalGuard.shared.currentThermalLevel;
    NSString *lvlStr = @"Nominal";
    UIColor *bg = [UIColor colorWithRed:0.12 green:0.42 blue:0.22 alpha:1.0];
    UIColor *dotColor = [UIColor colorWithRed:0.20 green:0.82 blue:0.45 alpha:1.0];
    if (lvl == MB_THERMAL_FAIR) {
        lvlStr = @"Fair";
        bg = [UIColor colorWithRed:0.45 green:0.40 blue:0.10 alpha:1.0];
        dotColor = [UIColor colorWithRed:0.95 green:0.78 blue:0.18 alpha:1.0];
    } else if (lvl == MB_THERMAL_SERIOUS) {
        lvlStr = @"Serious";
        bg = [UIColor colorWithRed:0.65 green:0.32 blue:0.08 alpha:1.0];
        dotColor = [UIColor colorWithRed:0.98 green:0.52 blue:0.14 alpha:1.0];
    } else if (lvl >= MB_THERMAL_CRITICAL) {
        lvlStr = @"Critical";
        bg = [UIColor colorWithRed:0.62 green:0.12 blue:0.14 alpha:1.0];
        dotColor = [UIColor colorWithRed:0.95 green:0.25 blue:0.25 alpha:1.0];
    }
    self.thermalBadge.text = lvlStr;
    self.thermalBadge.backgroundColor = bg;
    self.thermalBadge.textColor = UIColor.whiteColor;
    self.thermalDotView.backgroundColor = dotColor;

    NSString *fpsCompact = (fps > 0.5f) ? [NSString stringWithFormat:@"%.0f", fps] : @"--";
    self.compactFpsLabel.text = [NSString stringWithFormat:@"%@ FPS", fpsCompact];
    self.miniPerfBarLabel.text = [NSString stringWithFormat:
        @"%@ FPS · %.1fms · %u th · Free %llu MB · %@",
        fpsCompact, ms, threads, (unsigned long long)availMB, lvlStr];
    self.metricsLabel.text = [NSString stringWithFormat:
        @"FPS: %.1f (%.1f ms) · Threads: %u · Cap: %@ · Free: %llu MB",
        fps, ms, threads, effCap == 0 ? @"Unlim" : [NSString stringWithFormat:@"%uHz", effCap],
        (unsigned long long)availMB];
    NSString *pipeStr = pipe[0] ? ([NSString stringWithUTF8String:pipe] ?: @"") : @"";
    self.pipelineStatusLabel.text = pipeStr.length
        ? [NSString stringWithFormat:@"%@ · %@", [self isX86Engine] ? @"x86" : @"ARM", pipeStr]
        : @"Pipeline Active";
}

- (void)setExpanded:(BOOL)expanded {
    if (expanded && self.fullHidden) {
        self.fullHidden = NO;
        if (self.onFullHiddenChanged) self.onFullHiddenChanged(NO);
    }
    _expanded = expanded;
    [self refreshOverlayVisibilityState];
    [self scheduleTouchPillIdleFade];
    [self restartPerfTimer];
    if (expanded) {
        [self reloadControlsFromState];
        [self highlightFocusRow];
    }
    if (self.onVisibilityChanged) self.onVisibilityChanged(expanded);
}

- (void)toggleExpanded { self.expanded = !self.expanded; }
- (void)collapseHUD { self.expanded = NO; }

- (void)enterFullHiddenMode {
    self.expanded = NO;
    self.fullHidden = YES;
    [self refreshOverlayVisibilityState];
    if (self.onVisibilityChanged) self.onVisibilityChanged(NO);
    if (self.onFullHiddenChanged) self.onFullHiddenChanged(YES);
    [self showToast:MCLoc(@"HUD 已隐藏 · 三指同时轻点屏幕（或实体手柄 L3+R3）恢复",
                          @"HUD hidden · 3-finger tap (or L3+R3) to restore")
           duration:1.8];
}

- (void)revealFromFullHideIfNeeded {
    if (!self.fullHidden) return;
    self.fullHidden = NO;
    [self refreshOverlayVisibilityState];
    if (self.onFullHiddenChanged) self.onFullHiddenChanged(NO);
    [self scheduleTouchPillIdleFade];
    [self showToast:MCLoc(@"HUD 已恢复", @"HUD restored") duration:1.2];
}

- (void)onTapHideHudCompletely {
    [self enterFullHiddenMode];
}

- (void)onTwoFingerSwipe:(UISwipeGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateEnded) {
        self.expanded = YES;
    }
}

- (void)onFpsSegChanged:(UISegmentedControl *)seg {
    static const int32_t caps[] = {60, 80, 120, 0};
    NSInteger idx = seg.selectedSegmentIndex;
    if (idx < 0 || idx > 3) idx = 0;
    int32_t cap = caps[idx];
    if (cap > 0) {
        [MCThermalGuard.shared setUserTargetFps:(uint32_t)cap persistForGameId:self.gameId];
    }
    if (![self isX86Engine]) {
        ShimSetGraphicsControls(cap, -1, -1, -1);
    }
    [self refreshLiveMetrics];
}

- (void)onThermalSwitchChanged:(UISwitch *)sw {
    MCThermalGuard.shared.guardEnabled = sw.on;
    [self refreshLiveMetrics];
}

- (void)onArmUpscaleChanged:(UISegmentedControl *)seg {
    if ([self isX86Engine]) return;
    static NSString *const keys[] = {@"auto", @"off", @"quality", @"balanced", @"performance"};
    NSInteger idx = MAX(0, MIN(4, seg.selectedSegmentIndex));
    unsetenv("SHIM_UPSCALE_MODE");
    [NSUserDefaults.standardUserDefaults setObject:keys[(NSUInteger)idx] forKey:@"MCUpscaleMode"];
    [NSUserDefaults.standardUserDefaults synchronize];
    ShimEnhancerReloadSettings();
    [self refreshLiveMetrics];
}

- (void)onHdrModeSegChanged:(UISegmentedControl *)seg {
    if ([self isX86Engine]) return;
    static NSString *const keys[] = {@"off", @"nhdr", @"pumbo", @"bt2446a"};
    NSInteger idx = MAX(0, MIN(3, seg.selectedSegmentIndex));
    unsetenv("SHIM_AUTO_HDR");
    [NSUserDefaults.standardUserDefaults setObject:keys[(NSUInteger)idx] forKey:@"MCAutoHDRMode"];
    [NSUserDefaults.standardUserDefaults synchronize];
    ShimSetGraphicsControls(-1, (int)idx, -1, -1);
    ShimEnhancerReloadSettings();
    [MCThermalGuard.shared syncControlBlockNow];
    [self refreshLiveMetrics];
}

- (void)onDebandChanged:(UISegmentedControl *)seg {
    if ([self isX86Engine]) return;
    static NSString *const keys[] = {@"off", @"low", @"medium"};
    NSInteger idx = MAX(0, MIN(2, seg.selectedSegmentIndex));
    unsetenv("SHIM_DEBAND_MODE");
    [NSUserDefaults.standardUserDefaults setObject:keys[(NSUInteger)idx] forKey:@"MCDebandMode"];
    [NSUserDefaults.standardUserDefaults synchronize];
    ShimEnhancerReloadSettings();
    [self refreshLiveMetrics];
}

- (void)onRcasChanged:(UISegmentedControl *)seg {
    if ([self isX86Engine]) return;
    int rcas = (seg.selectedSegmentIndex == 0) ? 0 : ((seg.selectedSegmentIndex == 2) ? 2 : 1);
    ShimSetGraphicsControls(-1, -1, rcas, -1);
    [MCThermalGuard.shared syncControlBlockNow];
    [self refreshLiveMetrics];
}

- (void)onFrameGenChanged:(UISwitch *)sw {
    if ([self isX86Engine]) return;
    ShimSetGraphicsControls(-1, -1, -1, sw.on ? 1 : 0);
    [MCThermalGuard.shared syncControlBlockNow];
    [self refreshLiveMetrics];
}

- (void)onHapticsChanged:(UISwitch *)sw {
    [NSUserDefaults.standardUserDefaults setObject:(sw.on ? @"audio_assist" : @"off") forKey:@"MCHapticsMode"];
    [NSUserDefaults.standardUserDefaults synchronize];
    ShimHapticsReloadSettings();
    [MCThermalGuard.shared syncControlBlockNow];
}

- (void)showToast:(NSString *)text duration:(NSTimeInterval)secs {
    self.toastLabel.text = [NSString stringWithFormat:@"  %@  ", text];
    self.toastLabel.hidden = NO;
    NSString *captured = [text copy];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(secs * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if ([self.toastLabel.text containsString:captured]) {
            self.toastLabel.hidden = YES;
        }
    });
}

- (void)showToast:(NSString *)text {
    [self showToast:text duration:1.5];
}

- (void)onTapSnapshot {
    self.snapshotBtn.enabled = NO;
    NSString *appSup = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MacContainer"];
    NSString *vaultRoot = [appSup stringByAppendingPathComponent:@"SaveVault"];
    NSString *savesCand = [self.workingDir stringByAppendingPathComponent:@"Saves"];
    NSString *saveDir = [NSFileManager.defaultManager fileExistsAtPath:savesCand] ? savesCand : self.workingDir;
    NSString *gid = self.gameId.length ? self.gameId : @"game";

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        char *jsonPtr = machbox_save_vault_snapshot_json(vaultRoot.fileSystemRepresentation,
                                                         gid.UTF8String,
                                                         saveDir.fileSystemRepresentation,
                                                         "hud_quick_snapshot",
                                                         "iOS",
                                                         false,
                                                         "HUD Quick Snapshot");
        NSString *msg = MCLoc(@"快照已创建", @"Snapshot Saved");
        if (jsonPtr) {
            NSData *d = [NSData dataWithBytes:jsonPtr length:strlen(jsonPtr)];
            machbox_free_string(jsonPtr);
            NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            if ([obj isKindOfClass:NSDictionary.class]) {
                NSString *sha = [obj[@"sha256"] description] ?: [obj[@"snapshot_id"] description] ?: @"";
                if ([obj[@"ok"] boolValue] && sha.length) {
                    NSString *shortHash = sha.length > 8 ? [sha substringToIndex:8] : sha;
                    msg = [NSString stringWithFormat:MCLoc(@"快照已保存 · #%@", @"Snapshot Saved · #%@"), shortHash];
                } else if (obj[@"error"]) {
                    msg = [obj[@"error"] description];
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.snapshotBtn.enabled = YES;
            [self showToast:msg];
        });
    });
}

- (void)onBuiltinKeyboardSetVisibleNotification:(NSNotification *)n {
    NSDictionary *info = n.userInfo;
    BOOL visible = [info[@"visible"] boolValue];
    NSString *reason = [info[@"reason"] description] ?: @"notify";
    dispatch_async(dispatch_get_main_queue(), ^{
        self.builtinKbdView.hidden = !visible;
        if (visible) {
            self.builtinKbdView.alpha = 1.0;
            self.builtinKbdView.transform = CGAffineTransformIdentity;
            [self.view bringSubviewToFront:self.builtinKbdView];
            [self.view bringSubviewToFront:self.unifiedCapsuleView];
            [self.view bringSubviewToFront:self.backdropView];
            [self.view bringSubviewToFront:self.panelView];
            [self.view bringSubviewToFront:self.toastLabel];
            [self.view layoutIfNeeded];
            [self.builtinKbdView clampToSuperviewSafeArea];
        }
        machbox_diag_log(MB_DIAG_INFO, "KBD", "builtinKbd visible=%d reason=%s", (int)visible, reason.UTF8String ?: "");
    });
}

- (void)onTapKeyboardPill {
    [self scheduleTouchPillIdleFade];
    machbox_diag_log(MB_DIAG_INFO, "KBD", "HUD pill ⌨️ tapped (engine=%d builtinVisible=%d)",
                     (int)self.engineKind, (int)(!self.builtinKbdView.hidden));
    if (self.builtinKbdView && !self.builtinKbdView.hidden) {
        self.builtinKbdView.hidden = YES;
        return;
    }
    if (self.engineKind != MB_ENGINE_X86_MADEIRA) {
        self.builtinKbdView.hidden = NO;
        [self.view bringSubviewToFront:self.builtinKbdView];
        [self.view bringSubviewToFront:self.unifiedCapsuleView];
        return;
    }
    [NSNotificationCenter.defaultCenter postNotificationName:MCGameKeyboardToggleNotification object:nil];
}

- (void)onTapKeyboardFromPanel {
    machbox_diag_log(MB_DIAG_INFO, "KBD", "HUD panel keyboard tapped (engine=%d builtinVisible=%d)",
                     (int)self.engineKind, (int)(!self.builtinKbdView.hidden));
    [self collapseHUD];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.builtinKbdView && !self.builtinKbdView.hidden) {
            self.builtinKbdView.hidden = YES;
            return;
        }
        if (self.engineKind != MB_ENGINE_X86_MADEIRA) {
            self.builtinKbdView.hidden = NO;
            [self.view bringSubviewToFront:self.builtinKbdView];
            [self.view bringSubviewToFront:self.unifiedCapsuleView];
            return;
        }
        [NSNotificationCenter.defaultCenter postNotificationName:MCGameKeyboardToggleNotification object:nil];
    });
}

- (void)onTapRuntimeDoctor {
    MCHudPassthroughWindow *hudWin = [self.view.window isKindOfClass:MCHudPassthroughWindow.class]
        ? (MCHudPassthroughWindow *)self.view.window
        : nil;
    hudWin.modalPresented = YES;
    MCRuntimeDoctorViewController *doc = [MCRuntimeDoctorViewController new];
    doc.modalPresentationStyle = UIModalPresentationFormSheet;
    __weak typeof(hudWin) weakWin = hudWin;
    doc.onDismissRequested = ^{
        weakWin.modalPresented = NO;
    };
    [self presentViewController:doc animated:YES completion:nil];
}

- (void)onTapCleanExit {
    if (self.exitBtn) {
        self.exitBtn.enabled = NO;
        self.exitBtn.alpha = 0.55;
    }
    MCHardExitWithCleanFlush(YES, self.gameId, self.gameTitle, self.modeStr);
}

- (void)highlightFocusRow {
    for (NSInteger i = 0; i < (NSInteger)self.focusableRows.count; i++) {
        UIView *v = self.focusableRows[(NSUInteger)i];
        v.layer.borderWidth = (self.expanded && i == self.focusRow) ? 2.0 : 0.0;
        v.layer.borderColor = [UIColor colorWithRed:0.35 green:0.85 blue:1.0 alpha:0.95].CGColor;
    }
}

- (void)handleHudPadUp {
    if (self.focusRow > 0) self.focusRow--;
    [self highlightFocusRow];
}

- (void)handleHudPadDown {
    if (self.focusRow + 1 < (NSInteger)self.focusableRows.count) self.focusRow++;
    [self highlightFocusRow];
}

- (void)handleHudPadStep:(int)delta {
    UIView *v = self.focusableRows[(NSUInteger)self.focusRow];
    if ([v isKindOfClass:UISegmentedControl.class]) {
        UISegmentedControl *seg = (UISegmentedControl *)v;
        if (!seg.enabled) return;
        NSInteger next = MAX(0, MIN((NSInteger)seg.numberOfSegments - 1, seg.selectedSegmentIndex + delta));
        if (next != seg.selectedSegmentIndex) {
            seg.selectedSegmentIndex = next;
            [seg sendActionsForControlEvents:UIControlEventValueChanged];
        }
    } else if ([v isKindOfClass:UISwitch.class]) {
        UISwitch *sw = (UISwitch *)v;
        if (!sw.enabled) return;
        [sw setOn:!sw.on animated:YES];
        [sw sendActionsForControlEvents:UIControlEventValueChanged];
    }
}

- (void)handleHudPadConfirm {
    UIView *v = self.focusableRows[(NSUInteger)self.focusRow];
    if ([v isKindOfClass:UIButton.class]) {
        [(UIButton *)v sendActionsForControlEvents:UIControlEventTouchUpInside];
    } else {
        [self handleHudPadStep:1];
    }
}

@end

@interface MCUnifiedHUDController ()
@property (nonatomic, strong, nullable) MCHudPassthroughWindow *window;
@property (nonatomic, strong, nullable) MCUnifiedHUDViewController *hudVC;
@property (nonatomic, strong, nullable) NSTimer *comboPollTimer;
@property (nonatomic) NSTimeInterval bothSticksHeldStart;
@property (nonatomic) BOOL comboTriggered;
@property (nonatomic) BOOL prevHomePressed;
@property (nonatomic) BOOL prevUpPressed;
@property (nonatomic) BOOL prevDownPressed;
@property (nonatomic) BOOL prevLeftPressed;
@property (nonatomic) BOOL prevRightPressed;
@property (nonatomic) BOOL prevAPressed;
@property (nonatomic) BOOL prevBPressed;
@property (nonatomic, readwrite) CFTimeInterval lastFullHideRevealMediaTime;
@end

@implementation MCUnifiedHUDController

+ (instancetype)shared {
    static MCUnifiedHUDController *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[MCUnifiedHUDController alloc] init];
    });
    return inst;
}

+ (BOOL)isAttached {
    return [self shared].window != nil && [self shared].hudVC != nil;
}

- (BOOL)isBuiltinKeyboardVisible {
    return self.hudVC.builtinKbdView != nil && !self.hudVC.builtinKbdView.hidden;
}

- (BOOL)isFullHidden {
    return self.hudVC.fullHidden;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(onControllerConnected:)
                                                   name:GCControllerDidConnectNotification
                                                 object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(onToggleNotification:)
                                                   name:MCUnifiedHUDToggleNotification
                                                 object:nil];
    }
    return self;
}

- (BOOL)isVisible {
    return self.hudVC.expanded;
}

- (void)onToggleNotification:(NSNotification *)n {
    (void)n;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self revealFromFullHideIfNeeded];
        [self toggleHUD];
    });
}

- (void)onControllerConnected:(NSNotification *)n {
    (void)n;
    // Never overwrite GCController element pressedChangedHandlers; comboPollTimer reads passively.
}

- (void)pollGamepadMenuAndComboTick {
    BOOL bothHeld = NO;
    BOOL homeNow = NO;
    BOOL upNow = NO, downNow = NO, leftNow = NO, rightNow = NO, aNow = NO, bNow = NO;

    for (GCController *c in GCController.controllers) {
        GCExtendedGamepad *gp = c.extendedGamepad;
        if (gp) {
            if (gp.leftThumbstickButton.isPressed && gp.rightThumbstickButton.isPressed) {
                bothHeld = YES;
            }
            if (@available(iOS 14.0, *)) {
                if (gp.buttonHome && gp.buttonHome.isPressed) homeNow = YES;
            }
            if (self.hudVC.expanded) {
                upNow = upNow || gp.dpad.up.isPressed || (gp.leftThumbstick.yAxis.value > 0.65f);
                downNow = downNow || gp.dpad.down.isPressed || (gp.leftThumbstick.yAxis.value < -0.65f);
                leftNow = leftNow || gp.dpad.left.isPressed || (gp.leftThumbstick.xAxis.value < -0.65f);
                rightNow = rightNow || gp.dpad.right.isPressed || (gp.leftThumbstick.xAxis.value > 0.65f);
                aNow = aNow || gp.buttonA.isPressed;
                bNow = bNow || gp.buttonB.isPressed;
            }
        }
    }

    if (homeNow && !self.prevHomePressed) {
        [self revealFromFullHideIfNeeded];
        [self toggleHUD];
    }
    self.prevHomePressed = homeNow;

    NSTimeInterval now = CACurrentMediaTime();
    if (bothHeld) {
        if (self.bothSticksHeldStart == 0) {
            self.bothSticksHeldStart = now;
        } else if (!self.comboTriggered && (now - self.bothSticksHeldStart) >= 0.35) {
            self.comboTriggered = YES;
            if (self.hudVC.fullHidden) {
                [self revealFromFullHideIfNeeded];
            } else {
                [self toggleHUD];
            }
        }
    } else {
        self.bothSticksHeldStart = 0;
        self.comboTriggered = NO;
    }

    if (self.hudVC.expanded) {
        if (upNow && !self.prevUpPressed) [self.hudVC handleHudPadUp];
        if (downNow && !self.prevDownPressed) [self.hudVC handleHudPadDown];
        if (leftNow && !self.prevLeftPressed) [self.hudVC handleHudPadStep:-1];
        if (rightNow && !self.prevRightPressed) [self.hudVC handleHudPadStep:1];
        if (aNow && !self.prevAPressed) [self.hudVC handleHudPadConfirm];
        if (bNow && !self.prevBPressed) [self hideHUD];
    }
    self.prevUpPressed = upNow;
    self.prevDownPressed = downNow;
    self.prevLeftPressed = leftNow;
    self.prevRightPressed = rightNow;
    self.prevAPressed = aNow;
    self.prevBPressed = bNow;
}

- (void)startComboMonitor {
    [self.comboPollTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.comboPollTimer = [NSTimer scheduledTimerWithTimeInterval:0.05 repeats:YES block:^(__unused NSTimer *t) {
        [weakSelf pollGamepadMenuAndComboTick];
    }];
}

- (void)attachToWindowScene:(UIWindowScene *)scene
                 engineKind:(MachBoxEngineKind)engineKind
                     gameId:(NSString *)gameId
                  gameTitle:(NSString *)gameTitle
                 workingDir:(NSString *)workingDir
                    modeStr:(NSString *)modeStr {
    dispatch_block_t attachBlock = ^{
        UIWindowScene *targetScene = scene;
        if (!targetScene) {
            UIWindowScene *fallbackScene = nil;
            for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
                if (![s isKindOfClass:UIWindowScene.class]) continue;
                UIWindowScene *ws = (UIWindowScene *)s;
                if (ws.activationState == UISceneActivationStateForegroundActive) {
                    targetScene = ws;
                    break;
                }
                if (!fallbackScene) fallbackScene = ws;
            }
            if (!targetScene) targetScene = fallbackScene;
        }
        if (!targetScene) return;

        if (self.window) {
            [self.comboPollTimer invalidate];
            self.comboPollTimer = nil;
            [self.hudVC.perfTimer invalidate];
            self.hudVC.perfTimer = nil;
            [self.hudVC.touchPillIdleTimer invalidate];
            self.hudVC.touchPillIdleTimer = nil;
            self.window.hidden = YES;
            self.window = nil;
            self.hudVC = nil;
        }
        MCUnifiedHUDViewController *vc = [MCUnifiedHUDViewController new];
        vc.engineKind = engineKind;
        vc.gameId = gameId ?: @"game";
        vc.gameTitle = gameTitle ?: gameId ?: @"Game";
        vc.workingDir = workingDir ?: @"";
        vc.modeStr = modeStr ?: @"arm_native";

        MCHudPassthroughWindow *win = [[MCHudPassthroughWindow alloc] initWithWindowScene:targetScene];
        win.windowLevel = UIWindowLevelStatusBar + 50.0;
        win.backgroundColor = UIColor.clearColor;
        win.rootViewController = vc;
        win.hidden = NO;

        __weak typeof(win) weakWin = win;
        vc.onVisibilityChanged = ^(BOOL expanded) {
            weakWin.hudExpanded = expanded;
        };
        vc.onFullHiddenChanged = ^(BOOL hidden) {
            weakWin.fullHidden = hidden;
        };
        [vc loadViewIfNeeded];
        win.touchPillView = vc.unifiedCapsuleView;
        win.touchStripView = vc.touchStripView;
        win.edgeHandleView = vc.edgeHandleView;
        win.builtinKeyboardView = vc.builtinKbdView;
        win.x86VirtualPadView = vc.x86VirtualPadView;

        self.window = win;
        self.hudVC = vc;
        [self startComboMonitor];
    };
    if ([NSThread isMainThread]) {
        attachBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), attachBlock);
    }
}

- (void)showHUD { self.hudVC.expanded = YES; }
- (void)hideHUD { self.hudVC.expanded = NO; }
- (void)toggleHUD { [self.hudVC toggleExpanded]; }

- (void)setFullHidden:(BOOL)fullHidden {
    dispatch_block_t blk = ^{
        if (fullHidden) {
            [self.hudVC enterFullHiddenMode];
        } else {
            [self.hudVC revealFromFullHideIfNeeded];
        }
    };
    if ([NSThread isMainThread]) {
        blk();
    } else {
        dispatch_async(dispatch_get_main_queue(), blk);
    }
}

- (void)revealFromFullHideIfNeeded {
    dispatch_block_t blk = ^{
        if (self.hudVC.fullHidden) {
            self.lastFullHideRevealMediaTime = CACurrentMediaTime();
        }
        [self.hudVC revealFromFullHideIfNeeded];
    };
    if ([NSThread isMainThread]) {
        blk();
    } else {
        dispatch_async(dispatch_get_main_queue(), blk);
    }
}

- (void)detachHUD {
    dispatch_async(dispatch_get_main_queue(), ^{
        MachBoxGamepadState empty = {0};
        [[MCGamepadBus shared] setVirtualPadState:empty connected:NO];
        [self.comboPollTimer invalidate];
        self.comboPollTimer = nil;
        [self.hudVC.perfTimer invalidate];
        self.hudVC.perfTimer = nil;
        [self.hudVC.touchPillIdleTimer invalidate];
        self.hudVC.touchPillIdleTimer = nil;
        self.window.hidden = YES;
        self.window = nil;
        self.hudVC = nil;
    });
}

@end

static atomic_int gMCHardExitInitiated = 0;

typedef struct {
    BOOL clearBootTicket;
    char home[1024];
    char gameId[256];
    char gameTitle[256];
    char modeStr[64];
    char saveVaultRoot[1024];
} MCHardExitCtx;

static void *mc_hard_exit_watchdog_thread(void *arg) {
    (void)arg;
    usleep(300000);
    _exit(0);
    return NULL;
}

static void *mc_hard_exit_worker_thread(void *arg) {
    MCHardExitCtx *ctx = (MCHardExitCtx *)arg;
    if (ctx) {
        if (ctx->clearBootTicket) {
            machbox_blackbox_mark_clean_exit(ctx->home[0] ? ctx->home : ".",
                                             ctx->gameId,
                                             ctx->gameTitle,
                                             ctx->modeStr);
        }
        int svFd = open(ctx->saveVaultRoot, O_RDONLY);
        if (svFd >= 0) {
            (void)fsync(svFd);
            close(svFd);
        }
        free(ctx);
    }
    _exit(0);
    return NULL;
}

void MCHardExitWithCleanFlush(BOOL clearBootTicket,
                                NSString * _Nullable gameId,
                                NSString * _Nullable gameTitle,
                                NSString * _Nullable modeStr) {
    if (atomic_exchange(&gMCHardExitInitiated, 1) != 0) {
        return;
    }

    if (clearBootTicket) {
        MCSaveMarkGameSessionCleanExit(gameId);
    } else {
        [[NSUserDefaults standardUserDefaults] synchronize];
    }

    MCHardExitCtx *ctx = (MCHardExitCtx *)calloc(1, sizeof(MCHardExitCtx));
    if (ctx) {
        ctx->clearBootTicket = clearBootTicket;
        const char *home = getenv("HOME");
        snprintf(ctx->home, sizeof(ctx->home), "%s", (home && home[0]) ? home : ".");
        snprintf(ctx->gameId, sizeof(ctx->gameId), "%s", gameId.UTF8String ?: "");
        snprintf(ctx->gameTitle, sizeof(ctx->gameTitle), "%s", gameTitle.UTF8String ?: "");
        snprintf(ctx->modeStr, sizeof(ctx->modeStr), "%s", modeStr.UTF8String ?: "");
        snprintf(ctx->saveVaultRoot, sizeof(ctx->saveVaultRoot), "%s", MCSaveVaultRootPath().fileSystemRepresentation ?: "");
    }

    pthread_attr_t attr;
    if (pthread_attr_init(&attr) == 0) {
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        pthread_t watchdog = 0;
        pthread_create(&watchdog, &attr, mc_hard_exit_watchdog_thread, NULL);
        pthread_t worker = 0;
        if (pthread_create(&worker, &attr, mc_hard_exit_worker_thread, ctx) != 0) {
            free(ctx);
            _exit(0);
        }
        pthread_attr_destroy(&attr);
    } else {
        free(ctx);
        _exit(0);
    }
}
