// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "unified_hud.h"
#import "builtin_soft_kbd.h"
#import "cloud_saves.h"
#import "controller_haptics.h"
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
#import "bb_haptics.h"
#import "steam_cloud_manager.h"
#import "steam_workshop_ui.h"
#import "steam_online_host.h"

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
static NSString *const kMCPerfOverlayModeKey = @"MCPerfOverlayMode";
static NSString *const kMCHudGamepadHotkeyKey = @"MCHudGamepadHotkey";
static NSString *const kMCX86VirtualPadAlphaKey = @"MCX86VirtualPadAlpha";
static NSString *const kMCX86VirtualPadOffsetsKey = @"MCX86VirtualPadOffsets";
static NSString *const kMCX86VirtualPadLayoutPadKey = @"MCX86VirtualPadLayout_iPad_v2";
static NSString *const kMCX86VirtualPadLayoutPhoneKey = @"MCX86VirtualPadLayout_iPhone_v2";
static NSString *const kMCX86VirtualPadChangedNotification = @"MCX86VirtualPadChangedNotification";

static inline NSString *MCX86VirtualPadIdiomKey(void) {
    return (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad)
        ? kMCX86VirtualPadLayoutPadKey
        : kMCX86VirtualPadLayoutPhoneKey;
}

static inline CGFloat MCX86ClampVPadOpacity(double v) {
    if (isnan(v)) return 0.75;
    if (v < 0.0) return 0.0;
    if (v > 1.0) return 1.0;
    return (CGFloat)v;
}

static inline CGFloat MCX86ClampVPadScale(double v, CGFloat minS, CGFloat maxS) {
    if (isnan(v) || v <= 0.0) return 1.0;
    if (v < minS) return minS;
    if (v > maxS) return maxS;
    return (CGFloat)v;
}
static NSString *const kMCPerGameArmTouchModesKey = @"MCPerGameArmTouchModes";

typedef NS_ENUM(NSInteger, MCArmTouchMode) {
    MCArmTouchModeNativePassthrough = 0,
    MCArmTouchModeDirectTap = 1,
    MCArmTouchModeTrackpadDrag = 2,
};

typedef NS_ENUM(NSInteger, MCPerfOverlayMode) {
    MCPerfOverlayModeOff = 0,
    MCPerfOverlayModeMini = 1,
    MCPerfOverlayModeFull = 2,
};

@interface MCX86VirtualPadView : UIView
@property (nonatomic, assign) BOOL editingLayout;
@property (nonatomic, assign) BOOL previewOnly;
@property (nonatomic, assign, readonly) BOOL bloodborneLayout;
@property (nonatomic, assign, readonly) CGFloat padOpacity;
@property (nonatomic, assign, readonly) CGFloat globalScale;
@property (nonatomic, copy, nullable) void (^onSettingsChanged)(void);
- (instancetype)initWithFrame:(CGRect)frame bloodborneLayout:(BOOL)bloodborne;
- (void)reloadLabelsForLayout:(NSString *)layout;
- (void)applySavedAlpha;
- (void)cyclePadAlpha;
- (void)setPadOpacityValue:(CGFloat)opacity persist:(BOOL)persist;
- (void)setGlobalScaleValue:(CGFloat)scale persist:(BOOL)persist;
- (void)resetAllLayoutAndPersist;
- (nullable UIView *)controlForKey:(NSString *)key;
- (NSArray<NSString *> *)allControlKeys;
/// Clears every button and returns both sticks to exact center, then emits a
/// neutral connected host pad through MCGamepadBus.
- (void)resetToNeutralAndEmit;
/// Drives the real MCX86StickPadView emission path for the zero-rotation selftest.
- (void)selftestPushRightStickX:(float)x y:(float)y;
@end

@interface MCHudPassthroughWindow : UIWindow
@property (nonatomic, weak, nullable) UIView *touchPillView;
@property (nonatomic, weak, nullable) UIView *touchStripView;
@property (nonatomic, weak, nullable) UIView *edgeHandleView;
@property (nonatomic, weak, nullable) UIView *builtinKeyboardView;
@property (nonatomic, weak, nullable) MCX86VirtualPadView *x86VirtualPadView;
@property (nonatomic) BOOL hudExpanded;
@property (nonatomic) BOOL fullHidden;
@property (nonatomic) BOOL modalPresented;
@property (nonatomic) BOOL allowsKeyForTextInput;
@end

@implementation MCHudPassthroughWindow
- (BOOL)canBecomeKeyWindow {
    return self.allowsKeyForTextInput;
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
        if (self.x86VirtualPadView.previewOnly) {
            return [super hitTest:point withEvent:event];
        }
        if (self.x86VirtualPadView.editingLayout) {
            UIView *vpadHit = [self.x86VirtualPadView hitTest:[self convertPoint:point toView:self.x86VirtualPadView] withEvent:event];
            if (vpadHit) return vpadHit;
        }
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

@interface MCPerfSparklineGraphView : UIView {
    float _samples[60];
    NSInteger _head;
    NSInteger _count;
}
@property (nonatomic, strong) UIColor *lineColor;
- (void)pushSample:(float)fps tint:(UIColor *)tint;
@end

@implementation MCPerfSparklineGraphView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.04];
        self.layer.cornerRadius = 6.0;
        self.clipsToBounds = YES;
        _lineColor = [UIColor colorWithRed:0.35 green:0.92 blue:0.55 alpha:1.0];
    }
    return self;
}
- (void)pushSample:(float)fps tint:(UIColor *)tint {
    _samples[_head] = fps;
    _head = (_head + 1) % 60;
    if (_count < 60) _count++;
    if (tint) _lineColor = tint;
    [self setNeedsDisplay];
}
- (void)drawRect:(CGRect)rect {
    [super drawRect:rect];
    if (_count < 2) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    CGFloat w = rect.size.width;
    CGFloat h = rect.size.height;
    float maxVal = 65.0f;
    for (NSInteger i = 0; i < _count; i++) {
        NSInteger idx = (_head - _count + i + 60) % 60;
        if (_samples[idx] > maxVal) maxVal = _samples[idx];
    }
    if (maxVal < 30.0f) maxVal = 30.0f;

    CGMutablePathRef path = CGPathCreateMutable();
    for (NSInteger i = 0; i < _count; i++) {
        NSInteger idx = (_head - _count + i + 60) % 60;
        CGFloat x = (CGFloat)i / 59.0 * MAX(1.0, w - 4.0) + 2.0;
        CGFloat norm = MIN(1.0, MAX(0.0, _samples[idx] / maxVal));
        CGFloat y = h - 3.0 - norm * MAX(4.0, h - 6.0);
        if (i == 0) CGPathMoveToPoint(path, NULL, x, y);
        else CGPathAddLineToPoint(path, NULL, x, y);
    }
    CGContextSetStrokeColorWithColor(ctx, (_lineColor ?: UIColor.systemGreenColor).CGColor);
    CGContextSetLineWidth(ctx, 1.5);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextAddPath(ctx, path);
    CGContextStrokePath(ctx);
    CGPathRelease(path);
}
@end

@interface MCPerfSparklineCardView : UIView
@property (nonatomic, strong) UILabel *fpsLabel;
@property (nonatomic, strong) UILabel *msLabel;
@property (nonatomic, strong) UILabel *thermalBadge;
@property (nonatomic, strong) MCPerfSparklineGraphView *sparkline;
@property (nonatomic, strong) UILabel *cpuMemLabel;
@property (nonatomic, strong) UIView *memTrack;
@property (nonatomic, strong) UIView *memFill;
@property (nonatomic, strong) NSLayoutConstraint *memFillWidth;
@property (nonatomic, strong) UILabel *gfxLabel;
- (void)updateWithFps:(float)fps
                   ms:(float)ms
           cpuPercent:(double)cpuPct
              threads:(uint32_t)threads
            usedMemMB:(double)usedMB
           totalMemMB:(double)totalMB
         thermalLevel:(MachBoxThermalLevel)thermal
         pipelineText:(NSString *)pipelineText;
@end

@implementation MCPerfSparklineCardView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor colorWithRed:0.05 green:0.08 blue:0.13 alpha:0.80];
        self.layer.cornerRadius = 14.0;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.layer.borderWidth = 0.85;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;

        UILabel *fpsLbl = [UILabel new];
        fpsLbl.font = [UIFont monospacedDigitSystemFontOfSize:14.0 weight:UIFontWeightBold];
        fpsLbl.text = @"-- FPS";
        _fpsLabel = fpsLbl;

        UILabel *msLbl = [UILabel new];
        msLbl.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightMedium];
        msLbl.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
        msLbl.text = @"-- ms";
        _msLabel = msLbl;

        UILabel *thLbl = [UILabel new];
        thLbl.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightBold];
        thLbl.layer.cornerRadius = 6.0;
        thLbl.clipsToBounds = YES;
        thLbl.textAlignment = NSTextAlignmentCenter;
        thLbl.text = @" 正常 ";
        _thermalBadge = thLbl;

        UIStackView *topRow = [[UIStackView alloc] initWithArrangedSubviews:@[fpsLbl, msLbl, thLbl]];
        topRow.axis = UILayoutConstraintAxisHorizontal;
        topRow.spacing = 6;
        topRow.alignment = UIStackViewAlignmentCenter;

        MCPerfSparklineGraphView *sp = [MCPerfSparklineGraphView new];
        [sp.heightAnchor constraintEqualToConstant:24.0].active = YES;
        _sparkline = sp;

        UILabel *cmLbl = [UILabel new];
        cmLbl.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightMedium];
        cmLbl.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
        cmLbl.text = @"CPU --% · --T  RAM --/--M";
        _cpuMemLabel = cmLbl;

        UIView *track = [UIView new];
        track.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
        track.layer.cornerRadius = 2.0;
        track.clipsToBounds = YES;
        [track.heightAnchor constraintEqualToConstant:4.0].active = YES;
        _memTrack = track;

        UIView *fill = [UIView new];
        fill.translatesAutoresizingMaskIntoConstraints = NO;
        fill.backgroundColor = [UIColor systemTealColor];
        [track addSubview:fill];
        _memFill = fill;
        _memFillWidth = [fill.widthAnchor constraintEqualToConstant:40.0];
        [NSLayoutConstraint activateConstraints:@[
            [fill.leadingAnchor constraintEqualToAnchor:track.leadingAnchor],
            [fill.topAnchor constraintEqualToAnchor:track.topAnchor],
            [fill.bottomAnchor constraintEqualToAnchor:track.bottomAnchor],
            _memFillWidth,
        ]];

        UILabel *gfx = [UILabel new];
        gfx.font = [UIFont monospacedSystemFontOfSize:10.0 weight:UIFontWeightMedium];
        gfx.textColor = [UIColor colorWithRed:0.56 green:0.86 blue:0.96 alpha:1.0];
        gfx.numberOfLines = 1;
        gfx.adjustsFontSizeToFitWidth = YES;
        gfx.minimumScaleFactor = 0.78;
        gfx.text = @"Pipeline Active";
        _gfxLabel = gfx;

        UIStackView *col = [[UIStackView alloc] initWithArrangedSubviews:@[topRow, sp, cmLbl, track, gfx]];
        col.translatesAutoresizingMaskIntoConstraints = NO;
        col.axis = UILayoutConstraintAxisVertical;
        col.spacing = 4;
        [self addSubview:col];
        [NSLayoutConstraint activateConstraints:@[
            [col.topAnchor constraintEqualToAnchor:self.topAnchor constant:7],
            [col.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-7],
            [col.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:9],
            [col.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-9],
            [self.widthAnchor constraintEqualToConstant:238.0],
        ]];
    }
    return self;
}

- (void)updateWithFps:(float)fps
                   ms:(float)ms
           cpuPercent:(double)cpuPct
              threads:(uint32_t)threads
            usedMemMB:(double)usedMB
           totalMemMB:(double)totalMB
         thermalLevel:(MachBoxThermalLevel)thermal
         pipelineText:(NSString *)pipelineText {
    UIColor *fpsColor = [UIColor colorWithRed:0.35 green:0.92 blue:0.55 alpha:1.0];
    if (fps > 0.5f && fps < 30.0f) {
        fpsColor = [UIColor colorWithRed:0.98 green:0.38 blue:0.38 alpha:1.0];
    } else if (fps >= 30.0f && fps < 55.0f) {
        fpsColor = [UIColor colorWithRed:0.98 green:0.78 blue:0.28 alpha:1.0];
    }
    self.fpsLabel.textColor = fpsColor;
    self.fpsLabel.text = (fps > 0.5f) ? [NSString stringWithFormat:@"%.0f FPS", fps] : @"-- FPS";
    self.msLabel.text = (ms > 0.1f) ? [NSString stringWithFormat:@"%.1f ms", ms] : @"-- ms";
    [self.sparkline pushSample:fps tint:fpsColor];

    NSString *thText = MCLoc(@"正常", @"OK");
    UIColor *thBg = [UIColor colorWithRed:0.16 green:0.58 blue:0.34 alpha:0.85];
    if (thermal == MB_THERMAL_FAIR) {
        thText = MCLoc(@"温热", @"Warm");
        thBg = [UIColor colorWithRed:0.76 green:0.58 blue:0.14 alpha:0.88];
    } else if (thermal == MB_THERMAL_SERIOUS) {
        thText = MCLoc(@"较热", @"Hot");
        thBg = [UIColor colorWithRed:0.84 green:0.42 blue:0.12 alpha:0.90];
    } else if (thermal >= MB_THERMAL_CRITICAL) {
        thText = MCLoc(@"过热", @"Crit");
        thBg = [UIColor colorWithRed:0.82 green:0.20 blue:0.22 alpha:0.92];
    }
    self.thermalBadge.text = [NSString stringWithFormat:@" %@ ", thText];
    self.thermalBadge.backgroundColor = thBg;
    self.thermalBadge.textColor = UIColor.whiteColor;

    double limit = totalMB > 1.0 ? totalMB : (usedMB + 1024.0);
    self.cpuMemLabel.text = [NSString stringWithFormat:@"CPU %.0f%%·%uT  RAM %.0f/%.0fM",
                             MAX(0.0, cpuPct), threads, MAX(0.0, usedMB), MAX(0.0, limit)];
    double ratio = (limit > 1.0) ? MIN(1.0, MAX(0.0, usedMB / limit)) : 0.0;
    CGFloat trackW = self.memTrack.bounds.size.width > 10.0 ? self.memTrack.bounds.size.width : 220.0;
    self.memFillWidth.constant = trackW * (CGFloat)ratio;
    self.memFill.backgroundColor = (ratio > 0.85) ? [UIColor systemRedColor]
                                 : (ratio > 0.70) ? [UIColor systemOrangeColor]
                                                  : [UIColor systemTealColor];
    self.gfxLabel.text = pipelineText.length ? pipelineText : @"Pipeline Active";
}
@end

@interface MCX86PadButton : UIButton
@property (nonatomic, strong) UIView *visualContainer;
@property (nonatomic, strong) UIView *bgView;
@property (nonatomic, strong) UILabel *glyphLabel;
@property (nonatomic, assign) CGFloat visualOpacity;
@property (nonatomic, assign) BOOL pressedHighlight;
@property (nonatomic, assign) NSInteger editHighlightState; /* 0=normal, 1=editing, 2=selected */
@property (nonatomic, assign) CGSize baseSize;
- (void)refreshVisualAppearance;
@end

@implementation MCX86PadButton
- (instancetype)initWithTitle:(NSString *)title size:(CGSize)sz tag:(NSInteger)tag {
    self = [super initWithFrame:CGRectMake(0, 0, sz.width, sz.height)];
    if (self) {
        self.translatesAutoresizingMaskIntoConstraints = NO;
        self.tag = tag;
        self.baseSize = sz;
        self.backgroundColor = UIColor.clearColor;
        self.alpha = 1.0;
        _visualOpacity = 0.75;

        UIView *vis = [[UIView alloc] initWithFrame:self.bounds];
        vis.translatesAutoresizingMaskIntoConstraints = NO;
        vis.userInteractionEnabled = NO;
        vis.backgroundColor = UIColor.clearColor;
        [self addSubview:vis];
        _visualContainer = vis;

        UIView *bg = [[UIView alloc] initWithFrame:self.bounds];
        bg.translatesAutoresizingMaskIntoConstraints = NO;
        bg.userInteractionEnabled = NO;
        bg.layer.cornerRadius = MIN(sz.width, sz.height) * 0.5;
        bg.layer.cornerCurve = kCACornerCurveContinuous;
        bg.layer.borderWidth = 1.2;
        [vis addSubview:bg];
        _bgView = bg;

        UILabel *lbl = [[UILabel alloc] initWithFrame:self.bounds];
        lbl.translatesAutoresizingMaskIntoConstraints = NO;
        lbl.userInteractionEnabled = NO;
        lbl.textAlignment = NSTextAlignmentCenter;
        lbl.textColor = UIColor.whiteColor;
        lbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
        lbl.numberOfLines = 1;
        lbl.lineBreakMode = NSLineBreakByClipping;
        lbl.adjustsFontSizeToFitWidth = YES;
        lbl.minimumScaleFactor = 0.7;
        lbl.text = title;
        [vis addSubview:lbl];
        _glyphLabel = lbl;

        [NSLayoutConstraint activateConstraints:@[
            [vis.topAnchor constraintEqualToAnchor:self.topAnchor],
            [vis.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [vis.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [vis.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [bg.topAnchor constraintEqualToAnchor:vis.topAnchor],
            [bg.bottomAnchor constraintEqualToAnchor:vis.bottomAnchor],
            [bg.leadingAnchor constraintEqualToAnchor:vis.leadingAnchor],
            [bg.trailingAnchor constraintEqualToAnchor:vis.trailingAnchor],
            [lbl.centerXAnchor constraintEqualToAnchor:vis.centerXAnchor],
            [lbl.centerYAnchor constraintEqualToAnchor:vis.centerYAnchor],
            [lbl.leadingAnchor constraintGreaterThanOrEqualToAnchor:vis.leadingAnchor constant:2],
            [lbl.trailingAnchor constraintLessThanOrEqualToAnchor:vis.trailingAnchor constant:-2],
            [self.widthAnchor constraintEqualToConstant:sz.width],
            [self.heightAnchor constraintEqualToConstant:sz.height],
        ]];
        [self refreshVisualAppearance];
    }
    return self;
}
- (void)setTitle:(NSString *)title forState:(UIControlState)state {
    if (state == UIControlStateNormal) {
        self.glyphLabel.text = title ?: @"";
        self.accessibilityLabel = title ?: @"";
    }
    // Keep UIButton's native title empty so UIKit never flashes text outside visualContainer at 0%.
    [super setTitle:@"" forState:state];
}
- (NSString *)titleForState:(UIControlState)state {
    if (state == UIControlStateNormal) return self.glyphLabel.text;
    return [super titleForState:state];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat r = MIN(self.bounds.size.width, self.bounds.size.height) * 0.5;
    self.bgView.layer.cornerRadius = r;
}
- (void)setVisualOpacity:(CGFloat)visualOpacity {
    _visualOpacity = MCX86ClampVPadOpacity(visualOpacity);
    [self refreshVisualAppearance];
}
- (void)setPressedHighlight:(BOOL)pressedHighlight {
    if (_pressedHighlight == pressedHighlight) return;
    _pressedHighlight = pressedHighlight;
    [self refreshVisualAppearance];
}
- (void)setEditHighlightState:(NSInteger)editHighlightState {
    if (_editHighlightState == editHighlightState) return;
    _editHighlightState = editHighlightState;
    [self refreshVisualAppearance];
}
- (void)refreshVisualAppearance {
    // True 0% blind-touch guarantee: control root stays alpha=1.0 & clearColor so hitTest
    // always succeeds, while visualContainer is hidden & alpha=0 even while pressed!
    self.alpha = 1.0;
    self.backgroundColor = UIColor.clearColor;
    CGFloat eff = self.visualOpacity;
    BOOL hiddenVis = (eff <= 0.001 && self.editHighlightState == 0);
    self.visualContainer.hidden = hiddenVis;
    self.visualContainer.alpha = hiddenVis ? 0.0 : eff;
    if (self.editHighlightState == 2) {
        self.bgView.backgroundColor = [UIColor colorWithRed:0.14 green:0.42 blue:0.62 alpha:0.80];
        self.bgView.layer.borderColor = [UIColor colorWithRed:0.35 green:0.90 blue:1.0 alpha:1.0].CGColor;
        self.bgView.layer.borderWidth = 2.5;
    } else if (self.editHighlightState == 1) {
        self.bgView.backgroundColor = [UIColor colorWithRed:0.08 green:0.14 blue:0.22 alpha:0.65];
        self.bgView.layer.borderColor = [UIColor colorWithRed:0.35 green:0.85 blue:1.0 alpha:0.85].CGColor;
        self.bgView.layer.borderWidth = 1.6;
    } else if (self.pressedHighlight && !hiddenVis) {
        self.bgView.backgroundColor = [UIColor colorWithRed:0.20 green:0.65 blue:0.85 alpha:0.78];
        self.bgView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.72].CGColor;
        self.bgView.layer.borderWidth = 1.6;
    } else {
        self.bgView.backgroundColor = [UIColor colorWithRed:0.08 green:0.12 blue:0.18 alpha:0.58];
        self.bgView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.32].CGColor;
        self.bgView.layer.borderWidth = 1.2;
    }
}
@end

@interface MCX86StickPadView : UIView
@property (nonatomic, strong) UIView *visualContainer;
@property (nonatomic, strong) UIView *ringView;
@property (nonatomic, strong) UIView *knobView;
@property (nonatomic, assign) CGFloat visualOpacity;
@property (nonatomic, assign) NSInteger editHighlightState; /* 0=normal, 1=editing, 2=selected */
@property (nonatomic, assign) BOOL engaged;
@property (nonatomic, assign) float normX;
@property (nonatomic, assign) float normY;
@property (nonatomic, strong, nullable) UITouch *trackingTouch;
@property (nonatomic, assign) CGPoint floatingOrigin;
@property (nonatomic, copy, nullable) void (^onAxisChanged)(float x, float y);
- (void)setNormalizedX:(float)x y:(float)y emit:(BOOL)emit;
- (void)refreshVisualAppearance;
@end

@implementation MCX86StickPadView
- (instancetype)initWithLabel:(NSString *)label {
    CGFloat initSz = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) ? 144.0 : 128.0;
    self = [super initWithFrame:CGRectMake(0, 0, initSz, initSz)];
    if (self) {
        self.multipleTouchEnabled = YES;
        self.backgroundColor = UIColor.clearColor;
        self.alpha = 1.0;
        _visualOpacity = 0.75;

        UIView *vis = [[UIView alloc] initWithFrame:self.bounds];
        vis.translatesAutoresizingMaskIntoConstraints = NO;
        vis.userInteractionEnabled = NO;
        vis.backgroundColor = UIColor.clearColor;
        [self addSubview:vis];
        _visualContainer = vis;

        UIView *ring = [[UIView alloc] initWithFrame:self.bounds];
        ring.translatesAutoresizingMaskIntoConstraints = NO;
        ring.userInteractionEnabled = NO;
        ring.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.42];
        ring.layer.cornerRadius = 54;
        ring.layer.borderWidth = 1.25;
        ring.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
        [vis addSubview:ring];
        _ringView = ring;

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
        l.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [knob addSubview:l];
        [vis addSubview:knob];
        _knobView = knob;

        [NSLayoutConstraint activateConstraints:@[
            [vis.topAnchor constraintEqualToAnchor:self.topAnchor],
            [vis.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [vis.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [vis.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [ring.topAnchor constraintEqualToAnchor:vis.topAnchor],
            [ring.bottomAnchor constraintEqualToAnchor:vis.bottomAnchor],
            [ring.leadingAnchor constraintEqualToAnchor:vis.leadingAnchor],
            [ring.trailingAnchor constraintEqualToAnchor:vis.trailingAnchor],
        ]];
        [self refreshVisualAppearance];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    self.ringView.layer.cornerRadius = MIN(w, h) * 0.5;
    CGFloat kw = MAX(28.0, MIN(w, h) * (42.0 / 108.0));
    self.knobView.bounds = CGRectMake(0, 0, kw, kw);
    self.knobView.layer.cornerRadius = kw * 0.5;
    CGFloat cx = w * 0.5;
    CGFloat cy = h * 0.5;
    CGFloat r = MAX(20.0, MIN(cx, cy) - kw * 0.5);
    self.knobView.center = CGPointMake(cx + (CGFloat)self.normX * r, cy - (CGFloat)self.normY * r);
}
- (void)setVisualOpacity:(CGFloat)visualOpacity {
    _visualOpacity = MCX86ClampVPadOpacity(visualOpacity);
    [self refreshVisualAppearance];
}
- (void)setEditHighlightState:(NSInteger)editHighlightState {
    if (_editHighlightState == editHighlightState) return;
    _editHighlightState = editHighlightState;
    [self refreshVisualAppearance];
}
- (void)setEngaged:(BOOL)engaged {
    if (_engaged == engaged) return;
    _engaged = engaged;
    [self refreshVisualAppearance];
}
- (void)refreshVisualAppearance {
    self.alpha = 1.0;
    self.backgroundColor = UIColor.clearColor;
    CGFloat eff = self.visualOpacity;
    BOOL hiddenVis = (eff <= 0.001 && self.editHighlightState == 0);
    self.visualContainer.hidden = hiddenVis;
    self.visualContainer.alpha = hiddenVis ? 0.0 : eff;
    if (self.editHighlightState == 2) {
        self.ringView.layer.borderColor = [UIColor colorWithRed:0.35 green:0.90 blue:1.0 alpha:1.0].CGColor;
        self.ringView.layer.borderWidth = 2.6;
        self.knobView.backgroundColor = [UIColor colorWithRed:0.25 green:0.78 blue:1.0 alpha:0.75];
    } else if (self.editHighlightState == 1) {
        self.ringView.layer.borderColor = [UIColor colorWithRed:0.35 green:0.85 blue:1.0 alpha:0.85].CGColor;
        self.ringView.layer.borderWidth = 1.8;
        self.knobView.backgroundColor = [UIColor colorWithRed:0.35 green:0.85 blue:1.0 alpha:0.55];
    } else if (self.engaged && !hiddenVis) {
        self.ringView.layer.borderColor = [UIColor colorWithRed:0.35 green:0.90 blue:1.0 alpha:0.75].CGColor;
        self.ringView.layer.borderWidth = 1.8;
        self.knobView.backgroundColor = [UIColor colorWithRed:0.20 green:0.72 blue:0.95 alpha:0.82];
    } else {
        self.ringView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
        self.ringView.layer.borderWidth = 1.25;
        self.knobView.backgroundColor = [UIColor colorWithRed:0.35 green:0.85 blue:1.0 alpha:0.55];
    }
}
- (void)updateForPoint:(CGPoint)pt {
    CGFloat cx = self.bounds.size.width * 0.5;
    CGFloat cy = self.bounds.size.height * 0.5;
    CGFloat kw = self.knobView.bounds.size.width > 1.0 ? self.knobView.bounds.size.width : 48.0;
    CGFloat visualR = MAX(24.0, MIN(cx, cy) - kw * 0.5);
    // Smooth outer-rim saturation (~88% travel hits 1.0) so players sprint without dragging off-screen.
    CGFloat effR = visualR * 0.88;
    CGFloat ocx = cx + self.floatingOrigin.x;
    CGFloat ocy = cy + self.floatingOrigin.y;
    CGFloat dx = pt.x - ocx;
    CGFloat dy = pt.y - ocy;
    CGFloat dist = hypot(dx, dy);
    CGFloat visDist = dist;
    if (dist > visualR && dist > 0.001) {
        visDist = visualR;
    }
    CGFloat vx = (dist > 0.001) ? (dx * visDist / dist) : 0.0;
    CGFloat vy = (dist > 0.001) ? (dy * visDist / dist) : 0.0;
    self.knobView.center = CGPointMake(cx + vx, cy + vy);
    float rawMag = (float)fmin(1.0, dist / fmax(1.0, effR));
    static const float kDeadzone = 0.08f;
    if (rawMag <= kDeadzone || dist <= 0.001) {
        self.normX = 0.0f;
        self.normY = 0.0f;
    } else {
        float scaled = (rawMag - kDeadzone) / (1.0f - kDeadzone);
        self.normX = (float)(dx / dist) * scaled;
        self.normY = (float)(-dy / dist) * scaled;
    }
    if (self.onAxisChanged) self.onAxisChanged(self.normX, self.normY);
}
- (void)setNormalizedX:(float)x y:(float)y emit:(BOOL)emit {
    x = fmaxf(-1.0f, fminf(1.0f, x));
    y = fmaxf(-1.0f, fminf(1.0f, y));
    CGFloat cx = self.bounds.size.width * 0.5;
    CGFloat cy = self.bounds.size.height * 0.5;
    CGFloat kw = self.knobView.bounds.size.width > 1.0 ? self.knobView.bounds.size.width : 48.0;
    CGFloat r = MAX(24.0, MIN(cx, cy) - kw * 0.5);
    self.knobView.center = CGPointMake(cx + (CGFloat)x * r, cy - (CGFloat)y * r);
    self.normX = x;
    self.normY = y;
    self.engaged = (fabsf(x) > 0.01f || fabsf(y) > 0.01f);
    if (emit && self.onAxisChanged) self.onAxisChanged(x, y);
}
- (void)resetStick {
    self.trackingTouch = nil;
    self.floatingOrigin = CGPointZero;
    self.engaged = NO;
    [self setNormalizedX:0.0f y:0.0f emit:YES];
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if ([self.superview isKindOfClass:MCX86VirtualPadView.class] &&
        (((MCX86VirtualPadView *)self.superview).editingLayout || ((MCX86VirtualPadView *)self.superview).previewOnly)) {
        return;
    }
    if (!self.trackingTouch) {
        self.trackingTouch = touches.anyObject;
        CGPoint p = [self.trackingTouch locationInView:self];
        CGFloat cx = self.bounds.size.width * 0.5;
        CGFloat cy = self.bounds.size.height * 0.5;
        CGFloat ox = p.x - cx, oy = p.y - cy;
        CGFloat od = hypot(ox, oy);
        if (od > 18.0 && od > 0.001) {
            ox = ox * 18.0 / od;
            oy = oy * 18.0 / od;
        }
        self.floatingOrigin = CGPointMake(ox, oy);
        self.engaged = YES;
        [self updateForPoint:p];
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
    if (self.trackingTouch && [touches containsObject:self.trackingTouch]) {
        // v0.7.0-fix1: only reset THIS stick so dual-stick dragging and held buttons keep working.
        [self resetStick];
    }
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.trackingTouch && [touches containsObject:self.trackingTouch]) {
        [self resetStick];
    }
}
@end

// v0.7.0-fix1: Sculpted 8-way slide D-Pad ported from BOOT_MODE_ARM AppKit_InputOverlay.m
// (ShimVirtualDPadView). Supports continuous thumb sliding across U/D/L/R + diagonals and
// full 0% blind-play opacity via visualContainer separation.
@interface MCX86DPadView : UIView
@property (nonatomic, strong) UIView *visualContainer;
@property (nonatomic, strong) UIView *basePlate;
@property (nonatomic, strong) UIView *crossGlassHost;
@property (nonatomic, strong) CAShapeLayer *crossMaskLayer;
@property (nonatomic, strong) CAShapeLayer *crossStrokeLayer;
@property (nonatomic, strong) UIView *centerDimple;
@property (nonatomic, strong) UIImageView *upIv;
@property (nonatomic, strong) UIImageView *downIv;
@property (nonatomic, strong) UIImageView *leftIv;
@property (nonatomic, strong) UIImageView *rightIv;
@property (nonatomic, strong, nullable) UITouch *trackedTouch;
@property (nonatomic, assign) CGFloat visualOpacity;
@property (nonatomic, assign) NSInteger editHighlightState;
@property (nonatomic, assign) uint32_t directionMask;
@property (nonatomic, copy, nullable) void (^onDirectionMaskChanged)(uint32_t mask);
- (void)resetDPad;
- (void)refreshVisualAppearance;
@end

@implementation MCX86DPadView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.multipleTouchEnabled = YES;
        _visualOpacity = 0.75;
        self.backgroundColor = UIColor.clearColor;
        self.alpha = 1.0;

        UIView *vis = [UIView new];
        vis.translatesAutoresizingMaskIntoConstraints = NO;
        vis.userInteractionEnabled = NO;
        vis.backgroundColor = UIColor.clearColor;
        [self addSubview:vis];
        _visualContainer = vis;

        UIView *plate = [UIView new];
        plate.translatesAutoresizingMaskIntoConstraints = NO;
        plate.userInteractionEnabled = NO;
        plate.backgroundColor = [UIColor colorWithRed:0.04 green:0.06 blue:0.10 alpha:0.32];
        plate.layer.borderWidth = 1.0;
        plate.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
        [vis addSubview:plate];
        _basePlate = plate;

        UIView *host = [UIView new];
        host.translatesAutoresizingMaskIntoConstraints = NO;
        host.userInteractionEnabled = NO;
        host.backgroundColor = [UIColor colorWithRed:0.06 green:0.09 blue:0.14 alpha:(UIAccessibilityIsReduceTransparencyEnabled() ? 0.88 : 0.62)];
        [vis addSubview:host];
        _crossGlassHost = host;

        CAShapeLayer *mask = [CAShapeLayer layer];
        host.layer.mask = mask;
        _crossMaskLayer = mask;

        CAShapeLayer *stroke = [CAShapeLayer layer];
        stroke.fillColor = UIColor.clearColor.CGColor;
        stroke.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
        stroke.lineWidth = 1.0;
        [vis.layer addSublayer:stroke];
        _crossStrokeLayer = stroke;

        UIView *dimple = [UIView new];
        dimple.translatesAutoresizingMaskIntoConstraints = NO;
        dimple.backgroundColor = [UIColor colorWithRed:0.03 green:0.04 blue:0.07 alpha:0.44];
        dimple.layer.cornerRadius = 6.0;
        dimple.layer.borderWidth = 0.75;
        dimple.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
        dimple.userInteractionEnabled = NO;
        [vis addSubview:dimple];
        _centerDimple = dimple;

        _upIv = [self makeChevron:@"chevron.up"];
        _downIv = [self makeChevron:@"chevron.down"];
        _leftIv = [self makeChevron:@"chevron.left"];
        _rightIv = [self makeChevron:@"chevron.right"];
        [vis addSubview:_upIv];
        [vis addSubview:_downIv];
        [vis addSubview:_leftIv];
        [vis addSubview:_rightIv];

        [NSLayoutConstraint activateConstraints:@[
            [vis.topAnchor constraintEqualToAnchor:self.topAnchor],
            [vis.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [vis.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [vis.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [plate.topAnchor constraintEqualToAnchor:vis.topAnchor],
            [plate.bottomAnchor constraintEqualToAnchor:vis.bottomAnchor],
            [plate.leadingAnchor constraintEqualToAnchor:vis.leadingAnchor],
            [plate.trailingAnchor constraintEqualToAnchor:vis.trailingAnchor],
            [host.topAnchor constraintEqualToAnchor:vis.topAnchor],
            [host.bottomAnchor constraintEqualToAnchor:vis.bottomAnchor],
            [host.leadingAnchor constraintEqualToAnchor:vis.leadingAnchor],
            [host.trailingAnchor constraintEqualToAnchor:vis.trailingAnchor],
            [dimple.centerXAnchor constraintEqualToAnchor:vis.centerXAnchor],
            [dimple.centerYAnchor constraintEqualToAnchor:vis.centerYAnchor],
            [dimple.widthAnchor constraintEqualToConstant:12],
            [dimple.heightAnchor constraintEqualToConstant:12],
            [_upIv.topAnchor constraintEqualToAnchor:vis.topAnchor constant:9],
            [_upIv.centerXAnchor constraintEqualToAnchor:vis.centerXAnchor],
            [_downIv.bottomAnchor constraintEqualToAnchor:vis.bottomAnchor constant:-9],
            [_downIv.centerXAnchor constraintEqualToAnchor:vis.centerXAnchor],
            [_leftIv.leadingAnchor constraintEqualToAnchor:vis.leadingAnchor constant:9],
            [_leftIv.centerYAnchor constraintEqualToAnchor:vis.centerYAnchor],
            [_rightIv.trailingAnchor constraintEqualToAnchor:vis.trailingAnchor constant:-9],
            [_rightIv.centerYAnchor constraintEqualToAnchor:vis.centerYAnchor],
        ]];
        [self refreshVisualAppearance];
    }
    return self;
}
- (UIImageView *)makeChevron:(NSString *)sym {
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:12.0 weight:UIImageSymbolWeightBold];
    UIImageView *iv = [[UIImageView alloc] initWithImage:[[UIImage systemImageNamed:sym withConfiguration:cfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    iv.translatesAutoresizingMaskIntoConstraints = NO;
    iv.tintColor = [UIColor colorWithWhite:0.92 alpha:0.80];
    iv.userInteractionEnabled = NO;
    return iv;
}
- (void)setVisualOpacity:(CGFloat)visualOpacity {
    _visualOpacity = MCX86ClampVPadOpacity(visualOpacity);
    [self refreshVisualAppearance];
}
- (void)setEditHighlightState:(NSInteger)editHighlightState {
    if (_editHighlightState == editHighlightState) return;
    _editHighlightState = editHighlightState;
    [self refreshVisualAppearance];
}
- (void)refreshVisualAppearance {
    self.alpha = 1.0;
    self.backgroundColor = UIColor.clearColor;
    BOOL hiddenVis = (self.visualOpacity <= 0.001 && self.editHighlightState == 0);
    self.visualContainer.hidden = hiddenVis;
    self.visualContainer.alpha = hiddenVis ? 0.0 : self.visualOpacity;
    if (self.editHighlightState == 2) {
        _basePlate.layer.borderColor = [UIColor colorWithRed:0.35 green:0.90 blue:1.0 alpha:1.0].CGColor;
        _basePlate.layer.borderWidth = 2.6;
    } else if (self.editHighlightState == 1) {
        _basePlate.layer.borderColor = [UIColor colorWithRed:0.35 green:0.85 blue:1.0 alpha:0.85].CGColor;
        _basePlate.layer.borderWidth = 1.8;
    } else {
        _basePlate.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
        _basePlate.layer.borderWidth = 1.0;
    }
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    self.layer.cornerRadius = MIN(w, h) * 0.5;
    _basePlate.layer.cornerRadius = MIN(w, h) * 0.5;
    _crossMaskLayer.frame = _crossGlassHost.bounds;
    _crossStrokeLayer.frame = self.visualContainer.bounds;
    CGFloat pad = 5.0;
    CGFloat arm = round(w * 0.34);
    CGFloat x0 = pad, x3 = w - pad;
    CGFloat x1 = (w - arm) * 0.5, x2 = (w + arm) * 0.5;
    CGFloat y0 = pad, y3 = h - pad;
    CGFloat y1 = (h - arm) * 0.5, y2 = (h + arm) * 0.5;
    CGFloat cr = 6.0;
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(x1 + cr, y0)];
    [p addLineToPoint:CGPointMake(x2 - cr, y0)];
    [p addQuadCurveToPoint:CGPointMake(x2, y0 + cr) controlPoint:CGPointMake(x2, y0)];
    [p addLineToPoint:CGPointMake(x2, y1)];
    [p addLineToPoint:CGPointMake(x3 - cr, y1)];
    [p addQuadCurveToPoint:CGPointMake(x3, y1 + cr) controlPoint:CGPointMake(x3, y1)];
    [p addLineToPoint:CGPointMake(x3, y2 - cr)];
    [p addQuadCurveToPoint:CGPointMake(x3 - cr, y2) controlPoint:CGPointMake(x3, y2)];
    [p addLineToPoint:CGPointMake(x2, y2)];
    [p addLineToPoint:CGPointMake(x2, y3 - cr)];
    [p addQuadCurveToPoint:CGPointMake(x2 - cr, y3) controlPoint:CGPointMake(x2, y3)];
    [p addLineToPoint:CGPointMake(x1 + cr, y3)];
    [p addQuadCurveToPoint:CGPointMake(x1, y3 - cr) controlPoint:CGPointMake(x1, y3)];
    [p addLineToPoint:CGPointMake(x1, y2)];
    [p addLineToPoint:CGPointMake(x0 + cr, y2)];
    [p addQuadCurveToPoint:CGPointMake(x0, y2 - cr) controlPoint:CGPointMake(x0, y2)];
    [p addLineToPoint:CGPointMake(x0, y1 + cr)];
    [p addQuadCurveToPoint:CGPointMake(x0 + cr, y1) controlPoint:CGPointMake(x0, y1)];
    [p addLineToPoint:CGPointMake(x1, y1)];
    [p addLineToPoint:CGPointMake(x1, y0 + cr)];
    [p addQuadCurveToPoint:CGPointMake(x1 + cr, y0) controlPoint:CGPointMake(x1, y0)];
    [p closePath];
    _crossMaskLayer.path = p.CGPath;
    _crossStrokeLayer.path = p.CGPath;
}
- (void)updateDirectionForPoint:(CGPoint)pt {
    CGPoint c = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    CGFloat dx = pt.x - c.x, dy = pt.y - c.y;
    CGFloat r = MAX(10.0, self.bounds.size.width * 0.14);
    uint32_t m = 0;
    if (dx > r) m |= 0x0008u;       /* Right */
    else if (dx < -r) m |= 0x0004u; /* Left */
    if (dy < -r) m |= 0x0001u;      /* Up */
    else if (dy > r) m |= 0x0002u;  /* Down */
    if (m == 0) {
        if (fabs(dx) >= fabs(dy)) m = (dx >= 0 ? 0x0008u : 0x0004u);
        else m = (dy <= 0 ? 0x0001u : 0x0002u);
    }
    if (m != self.directionMask) {
        self.directionMask = m;
        UIColor *hi = [UIColor colorWithRed:0.35 green:0.90 blue:1.0 alpha:1.0];
        UIColor *dim = [UIColor colorWithWhite:0.92 alpha:0.80];
        _upIv.tintColor = (m & 0x0001u) ? hi : dim;
        _downIv.tintColor = (m & 0x0002u) ? hi : dim;
        _leftIv.tintColor = (m & 0x0004u) ? hi : dim;
        _rightIv.tintColor = (m & 0x0008u) ? hi : dim;
        _crossStrokeLayer.strokeColor = [hi colorWithAlphaComponent:0.80].CGColor;
        if (self.onDirectionMaskChanged) self.onDirectionMaskChanged(m);
    }
}
- (void)resetDPad {
    self.trackedTouch = nil;
    if (self.directionMask != 0) {
        self.directionMask = 0;
        UIColor *dim = [UIColor colorWithWhite:0.92 alpha:0.80];
        _upIv.tintColor = dim; _downIv.tintColor = dim;
        _leftIv.tintColor = dim; _rightIv.tintColor = dim;
        _crossStrokeLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
        if (self.onDirectionMaskChanged) self.onDirectionMaskChanged(0);
    }
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if ([self.superview isKindOfClass:MCX86VirtualPadView.class] &&
        (((MCX86VirtualPadView *)self.superview).editingLayout || ((MCX86VirtualPadView *)self.superview).previewOnly)) {
        return;
    }
    if (!self.trackedTouch) {
        self.trackedTouch = touches.anyObject;
        [self updateDirectionForPoint:[self.trackedTouch locationInView:self]];
    }
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.trackedTouch && [touches containsObject:self.trackedTouch]) {
        [self updateDirectionForPoint:[self.trackedTouch locationInView:self]];
    }
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.trackedTouch && [touches containsObject:self.trackedTouch]) {
        [self resetDPad];
    }
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.trackedTouch && [touches containsObject:self.trackedTouch]) {
        [self resetDPad];
    }
}
@end

@interface MCX86VirtualPadGuideView : UIView
@end
@implementation MCX86VirtualPadGuideView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.12];
        self.userInteractionEnabled = NO;
        self.opaque = NO;
    }
    return self;
}
- (void)drawRect:(CGRect)rect {
    (void)rect;
    CGRect safe = self.safeAreaLayoutGuide.layoutFrame;
    if (CGRectIsEmpty(safe)) safe = self.bounds;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGContextSaveGState(ctx);
    CGFloat dash[] = {6.0, 6.0};
    CGContextSetLineDash(ctx, 0, dash, 2);
    CGContextSetLineWidth(ctx, 1.0);
    CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithRed:0.35 green:0.88 blue:1.0 alpha:0.42].CGColor);
    CGFloat midX = CGRectGetMidX(safe);
    CGFloat midY = CGRectGetMidY(safe);
    CGContextMoveToPoint(ctx, midX, CGRectGetMinY(safe));
    CGContextAddLineToPoint(ctx, midX, CGRectGetMaxY(safe));
    CGContextMoveToPoint(ctx, CGRectGetMinX(safe), midY);
    CGContextAddLineToPoint(ctx, CGRectGetMaxX(safe), midY);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}
@end

@interface MCX86VirtualPadView ()
@property (nonatomic, assign) BOOL bloodborneLayout;
@property (nonatomic, assign) uint32_t buttonMask;
@property (nonatomic, assign) uint32_t dpadMask;
@property (nonatomic, assign) BOOL ltDown;
@property (nonatomic, assign) BOOL rtDown;
@property (nonatomic, assign) CGFloat padOpacity;
@property (nonatomic, assign) CGFloat globalScale;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableDictionary *> *controlConfigs;
@property (nonatomic, strong, nullable) NSDictionary *editSnapshotDict;
@property (nonatomic, copy, nullable) NSString *selectedEditKey;
@property (nonatomic, strong) MCX86StickPadView *leftStick;
@property (nonatomic, strong) MCX86StickPadView *rightStick;
@property (nonatomic, strong) MCX86DPadView *dpadView;
@property (nonatomic, strong) UIButton *btnA;
@property (nonatomic, strong) UIButton *btnB;
@property (nonatomic, strong) UIButton *btnX;
@property (nonatomic, strong) UIButton *btnY;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIView *> *editableControls;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *controlDisplayNames;
@property (nonatomic, strong) NSMutableArray<UIGestureRecognizer *> *editGestureRecognizers;
@property (nonatomic, strong) MCX86VirtualPadGuideView *guideOverlayView;
@property (nonatomic, strong) UIView *editTopBar;
@property (nonatomic, strong) UILabel *editSelectedLabel;
@property (nonatomic, strong) UISlider *editScaleSlider;
@property (nonatomic, strong) UILabel *editScaleValueLabel;
@property (nonatomic, strong) UIButton *editAlphaBtn;
@property (nonatomic, assign) CGFloat pinchBaseScale;
@end

@implementation MCX86VirtualPadView
- (instancetype)initWithFrame:(CGRect)frame {
    return [self initWithFrame:frame bloodborneLayout:NO];
}
- (instancetype)initWithFrame:(CGRect)frame bloodborneLayout:(BOOL)bloodborne {
    self = [super initWithFrame:frame];
    if (self) {
        self.multipleTouchEnabled = YES;
        self.backgroundColor = UIColor.clearColor;
        _bloodborneLayout = bloodborne;
        _padOpacity = 0.75;
        _globalScale = 1.0;
        _controlConfigs = [NSMutableDictionary dictionary];
        _editableControls = [NSMutableDictionary dictionary];
        _controlDisplayNames = [NSMutableDictionary dictionary];
        _editGestureRecognizers = [NSMutableArray array];
        const char *resetEnv = getenv("MC_RESET_VPAD_LAYOUT");
        if (resetEnv && resetEnv[0] == '1') {
            NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
            [ud removeObjectForKey:MCX86VirtualPadIdiomKey()];
            [ud removeObjectForKey:kMCX86VirtualPadOffsetsKey];
            [ud setDouble:0.75 forKey:kMCX86VirtualPadAlphaKey];
            [ud synchronize];
        }
        [self loadSavedLayoutConfig];
        [self buildControls];
        UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(onEditPinch:)];
        pinch.enabled = NO;
        [self addGestureRecognizer:pinch];
        [_editGestureRecognizers addObject:pinch];
        [self applySavedOffsets];
        [self applySavedAlpha];
    }
    return self;
}
- (UIView *)controlForKey:(NSString *)key {
    return key.length ? self.editableControls[key] : nil;
}
- (NSArray<NSString *> *)allControlKeys {
    return self.editableControls.allKeys;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    [self applySavedOffsets];
    if (self.guideOverlayView && !self.guideOverlayView.hidden) {
        self.guideOverlayView.frame = self.bounds;
        [self.guideOverlayView setNeedsDisplay];
    }
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.previewOnly) return nil;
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
    st.buttons = (uint16_t)((self.buttonMask | self.dpadMask) & 0xFFFFu);
    st.host_buttons = 0;
    if (self.buttonMask & 0x40000000u) st.host_buttons |= MACHBOX_HOST_PAD_TOUCHPAD_LEFT;
    if (self.buttonMask & 0x20000000u) st.host_buttons |= MACHBOX_HOST_PAD_TOUCHPAD_RIGHT;
    st.left_trigger = self.ltDown ? 255 : 0;
    st.right_trigger = self.rtDown ? 255 : 0;
    st.lx = (int16_t)lroundf(fmaxf(-1.0f, fminf(1.0f, self.leftStick.normX)) * 32767.0f);
    st.ly = (int16_t)lroundf(fmaxf(-1.0f, fminf(1.0f, self.leftStick.normY)) * 32767.0f);
    st.rx = (int16_t)lroundf(fmaxf(-1.0f, fminf(1.0f, self.rightStick.normX)) * 32767.0f);
    st.ry = (int16_t)lroundf(fmaxf(-1.0f, fminf(1.0f, self.rightStick.normY)) * 32767.0f);
    st.connected = 1;
    [[MCGamepadBus shared] setVirtualPadState:st connected:YES];
}
- (void)resetToNeutralAndEmit {
    self.buttonMask = 0;
    self.dpadMask = 0;
    self.ltDown = NO;
    self.rtDown = NO;
    for (UIView *v in self.editableControls.allValues) {
        if ([v isKindOfClass:MCX86PadButton.class]) {
            ((MCX86PadButton *)v).pressedHighlight = NO;
        }
    }
    [self.dpadView resetDPad];
    [self.leftStick resetStick];
    [self.rightStick resetStick];
    MachBoxGamepadState neutral;
    memset(&neutral, 0, sizeof(neutral));
    neutral.lx = 0; neutral.ly = 0; neutral.rx = 0; neutral.ry = 0;
    neutral.connected = 1;
    [[MCGamepadBus shared] setVirtualPadState:neutral connected:YES];
}
- (void)selftestPushRightStickX:(float)x y:(float)y {
    [self.rightStick setNormalizedX:x y:y emit:YES];
}
- (void)setHidden:(BOOL)hidden {
    [super setHidden:hidden];
    if (hidden) {
        self.editingLayout = NO;
        // First publish an explicitly neutral connected pad so neither stick can
        // remain latched anywhere, then disconnect the hidden virtual device.
        [self resetToNeutralAndEmit];
        MachBoxGamepadState empty;
        memset(&empty, 0, sizeof(empty));
        [[MCGamepadBus shared] setVirtualPadState:empty connected:NO];
        return;
    }
    [self emitCurrentState];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches; (void)event;
    /* v0.7.0-fix1: never cancel active sticks/buttons when a stray touch ends on background. */
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches; (void)event;
}
- (NSDictionary *)serializedLayoutDict {
    NSMutableDictionary *ctrls = [NSMutableDictionary dictionary];
    for (NSString *k in self.controlConfigs) {
        NSDictionary *entry = self.controlConfigs[k];
        if ([entry isKindOfClass:NSDictionary.class] && entry.count > 0) {
            ctrls[k] = [entry copy];
        }
    }
    return @{
        @"version": @1,
        @"opacity": @(round((double)self.padOpacity * 1000.0) / 1000.0),
        @"globalScale": @(round((double)self.globalScale * 1000.0) / 1000.0),
        @"controls": ctrls,
    };
}
- (void)loadSavedLayoutConfig {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSDictionary *saved = [ud dictionaryForKey:MCX86VirtualPadIdiomKey()];
    [_controlConfigs removeAllObjects];
    if ([saved isKindOfClass:NSDictionary.class]) {
        if ([saved[@"opacity"] isKindOfClass:NSNumber.class]) {
            _padOpacity = MCX86ClampVPadOpacity([saved[@"opacity"] doubleValue]);
        } else if ([ud objectForKey:kMCX86VirtualPadAlphaKey] != nil) {
            _padOpacity = MCX86ClampVPadOpacity([ud doubleForKey:kMCX86VirtualPadAlphaKey]);
        } else {
            _padOpacity = 0.75;
        }
        if ([saved[@"globalScale"] isKindOfClass:NSNumber.class]) {
            _globalScale = MCX86ClampVPadScale([saved[@"globalScale"] doubleValue], 0.60, 1.50);
        } else {
            _globalScale = 1.0;
        }
        NSDictionary *ctrls = saved[@"controls"];
        if ([ctrls isKindOfClass:NSDictionary.class]) {
            [ctrls enumerateKeysAndObjectsUsingBlock:^(id k, id obj, __unused BOOL *stop) {
                if ([k isKindOfClass:NSString.class] && [obj isKindOfClass:NSDictionary.class]) {
                    NSMutableDictionary *m = [NSMutableDictionary dictionary];
                    NSDictionary *d = (NSDictionary *)obj;
                    if ([d[@"normX"] isKindOfClass:NSNumber.class] && [d[@"normY"] isKindOfClass:NSNumber.class]) {
                        m[@"normX"] = @(fmin(1.0, fmax(0.0, [d[@"normX"] doubleValue])));
                        m[@"normY"] = @(fmin(1.0, fmax(0.0, [d[@"normY"] doubleValue])));
                    }
                    if ([d[@"scale"] isKindOfClass:NSNumber.class]) {
                        m[@"scale"] = @(MCX86ClampVPadScale([d[@"scale"] doubleValue], 0.50, 1.80));
                    }
                    if (m.count > 0) _controlConfigs[(NSString *)k] = m;
                }
            }];
        }
    } else if ([ud objectForKey:kMCX86VirtualPadAlphaKey] != nil) {
        _padOpacity = MCX86ClampVPadOpacity([ud doubleForKey:kMCX86VirtualPadAlphaKey]);
        _globalScale = 1.0;
    } else {
        _padOpacity = 0.75;
        _globalScale = 1.0;
    }
}
- (void)persistLayoutConfig {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setObject:[self serializedLayoutDict] forKey:MCX86VirtualPadIdiomKey()];
    [ud setDouble:(double)self.padOpacity forKey:kMCX86VirtualPadAlphaKey];
    [ud synchronize];
    [NSNotificationCenter.defaultCenter postNotificationName:kMCX86VirtualPadChangedNotification object:self];
}
- (CGFloat)savedPadAlpha {
    return self.padOpacity;
}
- (CGFloat)effectiveVisualOpacity {
    if (self.editingLayout && self.padOpacity < 0.40) {
        return 0.70;
    }
    return self.padOpacity;
}
- (void)applySavedAlpha {
    CGFloat eff = [self effectiveVisualOpacity];
    for (NSString *key in self.editableControls) {
        UIView *v = self.editableControls[key];
        NSInteger hl = 0;
        if (self.editingLayout) {
            hl = [key isEqualToString:self.selectedEditKey] ? 2 : 1;
        }
        v.alpha = 1.0;
        if ([v isKindOfClass:MCX86PadButton.class]) {
            MCX86PadButton *btn = (MCX86PadButton *)v;
            btn.editHighlightState = hl;
            btn.visualOpacity = eff;
        } else if ([v isKindOfClass:MCX86StickPadView.class]) {
            MCX86StickPadView *stk = (MCX86StickPadView *)v;
            stk.editHighlightState = hl;
            stk.visualOpacity = eff;
        } else if ([v isKindOfClass:MCX86DPadView.class]) {
            MCX86DPadView *dp = (MCX86DPadView *)v;
            dp.editHighlightState = hl;
            dp.visualOpacity = eff;
        }
    }
    if (self.editAlphaBtn) {
        NSString *pctStr = (self.padOpacity <= 0.001)
            ? MCLoc(@"全透 0%", @"0%")
            : [NSString stringWithFormat:MCLoc(@"透明 %.0f%%", @"Alpha %.0f%%"), self.padOpacity * 100.0];
        [self.editAlphaBtn setTitle:pctStr forState:UIControlStateNormal];
    }
}
- (void)setPadOpacityValue:(CGFloat)opacity persist:(BOOL)persist {
    _padOpacity = MCX86ClampVPadOpacity(opacity);
    [self applySavedAlpha];
    if (persist) [self persistLayoutConfig];
    if (self.onSettingsChanged) self.onSettingsChanged();
}
- (void)setGlobalScaleValue:(CGFloat)scale persist:(BOOL)persist {
    _globalScale = MCX86ClampVPadScale(scale, 0.60, 1.50);
    [self applySavedOffsets];
    if (persist) [self persistLayoutConfig];
    if (self.onSettingsChanged) self.onSettingsChanged();
}
- (void)cyclePadAlpha {
    CGFloat cur = self.padOpacity;
    CGFloat next = 0.70;
    if (cur > 0.85) next = 0.70;
    else if (cur > 0.50) next = 0.35;
    else if (cur > 0.15) next = 0.0;
    else next = 1.0;
    [self setPadOpacityValue:next persist:YES];
}
- (CGFloat)scaleForControlKey:(NSString *)key {
    NSNumber *s = self.controlConfigs[key][@"scale"];
    return [s isKindOfClass:NSNumber.class] ? MCX86ClampVPadScale(s.doubleValue, 0.50, 1.80) : 1.0;
}
- (CGRect)safeLayoutBounds {
    CGRect safe = self.safeAreaLayoutGuide.layoutFrame;
    if (CGRectIsEmpty(safe) || safe.size.width < 100.0 || safe.size.height < 100.0) {
        safe = self.bounds;
    }
    return safe;
}
- (CGPoint)baseCenterForView:(UIView *)v {
    CGAffineTransform saved = v.transform;
    v.transform = CGAffineTransformIdentity;
    CGPoint c = v.center;
    v.transform = saved;
    return c;
}
- (void)applySavedOffsets {
    CGRect safe = [self safeLayoutBounds];
    if (CGRectIsEmpty(safe) || safe.size.width < 100.0 || safe.size.height < 100.0) return;
    NSDictionary *legacyOffsets = [NSUserDefaults.standardUserDefaults dictionaryForKey:kMCX86VirtualPadOffsetsKey];
    for (NSString *key in self.editableControls) {
        UIView *v = self.editableControls[key];
        NSDictionary *cfg = self.controlConfigs[key];
        CGFloat ctrlScale = [self scaleForControlKey:key];
        CGFloat effScale = MCX86ClampVPadScale((double)self.globalScale * (double)ctrlScale, 0.40, 2.20);
        CGSize baseSz = v.bounds.size;
        if (baseSz.width < 1.0 || baseSz.height < 1.0) continue;
        CGFloat halfW = baseSz.width * effScale * 0.5;
        CGFloat halfH = baseSz.height * effScale * 0.5;

        v.transform = CGAffineTransformIdentity;
        CGPoint baseC = v.center;
        CGPoint targetC = baseC;
        if ([cfg[@"normX"] isKindOfClass:NSNumber.class] && [cfg[@"normY"] isKindOfClass:NSNumber.class]) {
            targetC.x = safe.origin.x + [cfg[@"normX"] doubleValue] * safe.size.width;
            targetC.y = safe.origin.y + [cfg[@"normY"] doubleValue] * safe.size.height;
        } else {
            NSArray *arr = [legacyOffsets[key] isKindOfClass:NSArray.class] ? legacyOffsets[key] : nil;
            if (arr.count >= 2) {
                targetC.x = baseC.x + [arr[0] doubleValue];
                targetC.y = baseC.y + [arr[1] doubleValue];
            }
        }
        CGFloat minX = MIN(safe.origin.x + halfW, CGRectGetMidX(safe));
        CGFloat maxX = MAX(CGRectGetMaxX(safe) - halfW, CGRectGetMidX(safe));
        CGFloat minY = MIN(safe.origin.y + halfH, CGRectGetMidY(safe));
        CGFloat maxY = MAX(CGRectGetMaxY(safe) - halfH, CGRectGetMidY(safe));
        targetC.x = fmin(maxX, fmax(minX, targetC.x));
        targetC.y = fmin(maxY, fmax(minY, targetC.y));

        CGAffineTransform t = CGAffineTransformConcat(
            CGAffineTransformMakeScale(effScale, effScale),
            CGAffineTransformMakeTranslation(targetC.x - baseC.x, targetC.y - baseC.y)
        );
        v.transform = t;
    }
}
- (void)refreshEditToolbar {
    if (!self.editTopBar) return;
    NSString *key = self.selectedEditKey ?: @"rs";
    NSString *name = self.controlDisplayNames[key] ?: key.uppercaseString;
    CGFloat s = [self scaleForControlKey:key];
    self.editSelectedLabel.text = name;
    self.editScaleSlider.value = (float)s;
    self.editScaleValueLabel.text = [NSString stringWithFormat:@"%d%%", (int)llround(s * 100.0)];
}
- (void)selectEditControlKey:(NSString *)key {
    if (!key.length || !self.editableControls[key]) return;
    self.selectedEditKey = key;
    [self applySavedAlpha];
    [self refreshEditToolbar];
}
- (void)setEditingLayout:(BOOL)editingLayout {
    if (_editingLayout == editingLayout) return;
    _editingLayout = editingLayout;
    for (UIGestureRecognizer *gr in self.editGestureRecognizers) {
        gr.enabled = editingLayout;
    }
    if (editingLayout) {
        [self resetToNeutralAndEmit];
        self.editSnapshotDict = [self serializedLayoutDict];
        if (!self.selectedEditKey.length || !self.editableControls[self.selectedEditKey]) {
            self.selectedEditKey = self.editableControls[@"rs"] ? @"rs" : self.editableControls.allKeys.firstObject;
        }
        self.guideOverlayView.hidden = NO;
        self.guideOverlayView.frame = self.bounds;
        [self.guideOverlayView setNeedsDisplay];
        self.editTopBar.hidden = NO;
        [self bringSubviewToFront:self.guideOverlayView];
        for (NSString *k in [self.editableControls.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            [self bringSubviewToFront:self.editableControls[k]];
        }
        [self bringSubviewToFront:self.editTopBar];
        [self applySavedOffsets];
        [self applySavedAlpha];
        [self refreshEditToolbar];
    } else {
        self.guideOverlayView.hidden = YES;
        self.editTopBar.hidden = YES;
        self.editSnapshotDict = nil;
        [self applySavedOffsets];
        [self applySavedAlpha];
    }
    if (self.onSettingsChanged) self.onSettingsChanged();
}
- (void)registerEditable:(UIView *)v key:(NSString *)key displayName:(NSString *)name {
    self.editableControls[key] = v;
    self.controlDisplayNames[key] = name ?: key.uppercaseString;
    v.accessibilityIdentifier = key;
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onEditPan:)];
    pan.maximumNumberOfTouches = 1;
    pan.enabled = self.editingLayout;
    [v addGestureRecognizer:pan];
    [self.editGestureRecognizers addObject:pan];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onEditTap:)];
    tap.enabled = self.editingLayout;
    [v addGestureRecognizer:tap];
    [self.editGestureRecognizers addObject:tap];
}
- (void)onEditTap:(UITapGestureRecognizer *)gr {
    if (!self.editingLayout) return;
    NSString *key = gr.view.accessibilityIdentifier;
    if (key.length) [self selectEditControlKey:key];
}
- (void)onEditPan:(UIPanGestureRecognizer *)gr {
    if (!self.editingLayout) return;
    UIView *v = gr.view;
    NSString *key = v.accessibilityIdentifier;
    if (!v || !key.length) return;
    if (gr.state == UIGestureRecognizerStateBegan) {
        [self selectEditControlKey:key];
    }
    CGRect safe = [self safeLayoutBounds];
    if (CGRectIsEmpty(safe) || safe.size.width < 100.0 || safe.size.height < 100.0) return;
    CGPoint tr = [gr translationInView:self];
    [gr setTranslation:CGPointZero inView:self];

    CGFloat ctrlScale = [self scaleForControlKey:key];
    CGFloat effScale = MCX86ClampVPadScale((double)self.globalScale * (double)ctrlScale, 0.40, 2.20);
    CGFloat halfW = v.bounds.size.width * effScale * 0.5;
    CGFloat halfH = v.bounds.size.height * effScale * 0.5;
    CGPoint curC = CGPointMake(CGRectGetMidX(v.frame), CGRectGetMidY(v.frame));
    CGFloat nextX = curC.x + tr.x;
    CGFloat nextY = curC.y + tr.y;
    CGFloat minX = MIN(safe.origin.x + halfW, CGRectGetMidX(safe));
    CGFloat maxX = MAX(CGRectGetMaxX(safe) - halfW, CGRectGetMidX(safe));
    CGFloat minY = MIN(safe.origin.y + halfH, CGRectGetMidY(safe));
    CGFloat maxY = MAX(CGRectGetMaxY(safe) - halfH, CGRectGetMidY(safe));
    nextX = fmin(maxX, fmax(minX, nextX));
    nextY = fmin(maxY, fmax(minY, nextY));

    CGFloat normX = (safe.size.width > 1.0) ? ((nextX - safe.origin.x) / safe.size.width) : 0.5;
    CGFloat normY = (safe.size.height > 1.0) ? ((nextY - safe.origin.y) / safe.size.height) : 0.5;
    NSMutableDictionary *entry = self.controlConfigs[key] ?: [NSMutableDictionary dictionary];
    entry[@"normX"] = @(fmin(1.0, fmax(0.0, normX)));
    entry[@"normY"] = @(fmin(1.0, fmax(0.0, normY)));
    self.controlConfigs[key] = entry;
    [self applySavedOffsets];
}
- (void)onEditPinch:(UIPinchGestureRecognizer *)gr {
    if (!self.editingLayout) return;
    NSString *key = self.selectedEditKey;
    if (!key.length || !self.editableControls[key]) return;
    if (gr.state == UIGestureRecognizerStateBegan) {
        self.pinchBaseScale = [self scaleForControlKey:key];
    } else if (gr.state == UIGestureRecognizerStateChanged || gr.state == UIGestureRecognizerStateEnded) {
        CGFloat next = MCX86ClampVPadScale((double)self.pinchBaseScale * (double)gr.scale, 0.50, 1.80);
        NSMutableDictionary *entry = self.controlConfigs[key] ?: [NSMutableDictionary dictionary];
        entry[@"scale"] = @(round((double)next * 100.0) / 100.0);
        self.controlConfigs[key] = entry;
        [self applySavedOffsets];
        [self refreshEditToolbar];
    }
}
- (void)onEditScaleSliderChanged:(UISlider *)slider {
    if (!self.editingLayout) return;
    NSString *key = self.selectedEditKey;
    if (!key.length || !self.editableControls[key]) return;
    CGFloat next = MCX86ClampVPadScale((double)slider.value, 0.50, 1.80);
    NSMutableDictionary *entry = self.controlConfigs[key] ?: [NSMutableDictionary dictionary];
    entry[@"scale"] = @(round((double)next * 100.0) / 100.0);
    self.controlConfigs[key] = entry;
    self.editScaleValueLabel.text = [NSString stringWithFormat:@"%d%%", (int)llround(next * 100.0)];
    [self applySavedOffsets];
}
- (void)onCancelEditTapped {
    NSDictionary *snap = self.editSnapshotDict;
    if (snap) {
        [_controlConfigs removeAllObjects];
        if ([snap[@"opacity"] isKindOfClass:NSNumber.class]) {
            _padOpacity = MCX86ClampVPadOpacity([snap[@"opacity"] doubleValue]);
        }
        if ([snap[@"globalScale"] isKindOfClass:NSNumber.class]) {
            _globalScale = MCX86ClampVPadScale([snap[@"globalScale"] doubleValue], 0.60, 1.50);
        }
        NSDictionary *ctrls = snap[@"controls"];
        if ([ctrls isKindOfClass:NSDictionary.class]) {
            [ctrls enumerateKeysAndObjectsUsingBlock:^(id k, id obj, __unused BOOL *stop) {
                if ([k isKindOfClass:NSString.class] && [obj isKindOfClass:NSDictionary.class]) {
                    _controlConfigs[(NSString *)k] = [(NSDictionary *)obj mutableCopy];
                }
            }];
        }
    }
    self.editingLayout = NO;
}
- (void)resetAllLayoutAndPersist {
    [self.controlConfigs removeAllObjects];
    _globalScale = 1.0;
    _padOpacity = 0.75;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud removeObjectForKey:kMCX86VirtualPadOffsetsKey];
    [ud removeObjectForKey:MCX86VirtualPadIdiomKey()];
    [ud setDouble:0.75 forKey:kMCX86VirtualPadAlphaKey];
    [ud synchronize];
    [self applySavedOffsets];
    [self applySavedAlpha];
    [self refreshEditToolbar];
    [NSNotificationCenter.defaultCenter postNotificationName:kMCX86VirtualPadChangedNotification object:self];
    if (self.onSettingsChanged) self.onSettingsChanged();
}
- (void)onResetLayoutTapped {
    [self resetAllLayoutAndPersist];
}
- (void)onDoneEditTapped {
    [self persistLayoutConfig];
    self.editingLayout = NO;
}
- (UIButton *)makePadButton:(NSString *)title size:(CGSize)sz tag:(NSInteger)tag {
    MCX86PadButton *b = [[MCX86PadButton alloc] initWithTitle:title size:sz tag:tag];
    [b addTarget:self action:@selector(padBtnDown:) forControlEvents:UIControlEventTouchDown];
    [b addTarget:self action:@selector(padBtnUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    return b;
}
- (void)padBtnDown:(UIButton *)b {
    if (self.editingLayout || self.previewOnly) return;
    if ([b isKindOfClass:MCX86PadButton.class]) {
        ((MCX86PadButton *)b).pressedHighlight = YES;
    }
    if (b.tag == -2) self.ltDown = YES;
    else if (b.tag == -3) self.rtDown = YES;
    else self.buttonMask |= (uint32_t)b.tag;
    [self emitCurrentState];
}
- (void)padBtnUp:(UIButton *)b {
    if ([b isKindOfClass:MCX86PadButton.class]) {
        ((MCX86PadButton *)b).pressedHighlight = NO;
    }
    if (b.tag == -2) self.ltDown = NO;
    else if (b.tag == -3) self.rtDown = NO;
    else self.buttonMask &= ~((uint32_t)b.tag);
    [self emitCurrentState];
}
- (void)buildControls {
    __weak typeof(self) weakSelf = self;
    BOOL isBBPad = self.bloodborneLayout;
    BOOL isPad = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad);
    CGFloat stickSz = isPad ? 144.0 : 128.0;
    CGFloat dpadSz = isPad ? 132.0 : 116.0;
    CGFloat faceSz = isPad ? 58.0 : 52.0;
    CGFloat shW = isPad ? 72.0 : 64.0;
    CGFloat shH = isPad ? 40.0 : 36.0;

    MCX86VirtualPadGuideView *guide = [[MCX86VirtualPadGuideView alloc] initWithFrame:self.bounds];
    guide.hidden = YES;
    guide.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self addSubview:guide];
    self.guideOverlayView = guide;

    MCX86StickPadView *ls = [[MCX86StickPadView alloc] initWithLabel:@"LS"];
    ls.translatesAutoresizingMaskIntoConstraints = NO;
    ls.onAxisChanged = ^(__unused float x, __unused float y) {
        if (!weakSelf.editingLayout && !weakSelf.previewOnly) [weakSelf emitCurrentState];
    };
    [self addSubview:ls];
    self.leftStick = ls;
    [self registerEditable:ls key:@"ls" displayName:MCLoc(@"左摇杆 LS", @"Left Stick")];

    MCX86StickPadView *rs = [[MCX86StickPadView alloc] initWithLabel:@"RS"];
    rs.translatesAutoresizingMaskIntoConstraints = NO;
    rs.onAxisChanged = ^(__unused float x, __unused float y) {
        if (!weakSelf.editingLayout && !weakSelf.previewOnly) [weakSelf emitCurrentState];
    };
    [self addSubview:rs];
    self.rightStick = rs;
    [self registerEditable:rs key:@"rs" displayName:MCLoc(@"右摇杆 RS", @"Right Stick")];

    MCX86DPadView *dpad = [[MCX86DPadView alloc] initWithFrame:CGRectMake(0, 0, dpadSz, dpadSz)];
    dpad.translatesAutoresizingMaskIntoConstraints = NO;
    dpad.onDirectionMaskChanged = ^(uint32_t mask) {
        if (!weakSelf || weakSelf.editingLayout || weakSelf.previewOnly) return;
        weakSelf.dpadMask = mask;
        [weakSelf emitCurrentState];
    };
    [self addSubview:dpad];
    self.dpadView = dpad;
    [self registerEditable:dpad key:@"dpad" displayName:MCLoc(@"十字键 D-Pad", @"D-Pad")];

    UIButton *l2 = [self makePadButton:@"L2" size:CGSizeMake(shW, shH) tag:-2];
    UIButton *l1 = [self makePadButton:@"L1" size:CGSizeMake(shW, shH) tag:0x0100];
    UIButton *r1 = [self makePadButton:@"R1" size:CGSizeMake(shW, shH) tag:0x0200];
    UIButton *r2 = [self makePadButton:@"R2" size:CGSizeMake(shW, shH) tag:-3];
    UIButton *sel = isBBPad
        ? [self makePadButton:@"TP-L" size:CGSizeMake(60, 30) tag:0x40000000]
        : [self makePadButton:@"Select" size:CGSizeMake(62, 28) tag:0x0020];
    UIButton *sta = isBBPad
        ? [self makePadButton:@"TP-R" size:CGSizeMake(60, 30) tag:0x20000000]
        : [self makePadButton:@"Start" size:CGSizeMake(62, 28) tag:0x0010];

    UIButton *ba = [self makePadButton:@"A" size:CGSizeMake(faceSz, faceSz) tag:0x1000];
    UIButton *bb = [self makePadButton:@"B" size:CGSizeMake(faceSz, faceSz) tag:0x2000];
    UIButton *bx = [self makePadButton:@"X" size:CGSizeMake(faceSz, faceSz) tag:0x4000];
    UIButton *by = [self makePadButton:@"Y" size:CGSizeMake(faceSz, faceSz) tag:0x8000];
    self.btnA = ba; self.btnB = bb; self.btnX = bx; self.btnY = by;

    NSMutableDictionary<NSString *, UIView *> *named = [@{
        @"l2": l2, @"l1": l1, @"r1": r1, @"r2": r2, @"sel": sel, @"sta": sta,
        @"ba": ba, @"bb": bb, @"bx": bx, @"by": by,
    } mutableCopy];
    NSMutableDictionary<NSString *, NSString *> *names = [@{
        @"l2": @"L2", @"l1": @"L1", @"r1": @"R1", @"r2": @"R2",
        @"sel": isBBPad ? @"TP-L" : @"Select",
        @"sta": isBBPad ? @"TP-R" : @"Start",
        @"ba": isBBPad ? @"✕" : @"A", @"bb": isBBPad ? @"○" : @"B",
        @"bx": isBBPad ? @"□" : @"X", @"by": isBBPad ? @"△" : @"Y",
    } mutableCopy];
    UIButton *l3 = nil, *r3 = nil, *options = nil;
    if (isBBPad) {
        l3 = [self makePadButton:@"L3" size:CGSizeMake(44, 34) tag:0x0040];
        r3 = [self makePadButton:@"R3" size:CGSizeMake(44, 34) tag:0x0080];
        options = [self makePadButton:@"Options" size:CGSizeMake(68, 30) tag:0x0010];
        named[@"l3"] = l3;
        named[@"r3"] = r3;
        named[@"options"] = options;
        names[@"l3"] = @"L3";
        names[@"r3"] = @"R3";
        names[@"options"] = @"Options";
    }
    for (NSString *k in named) {
        UIView *v = named[k];
        [self addSubview:v];
        [self registerEditable:v key:k displayName:names[k]];
    }

    UIBlurEffect *ebBlur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    UIVisualEffectView *eb = [[UIVisualEffectView alloc] initWithEffect:ebBlur];
    eb.translatesAutoresizingMaskIntoConstraints = NO;
    eb.clipsToBounds = YES;
    eb.layer.cornerRadius = 16;
    eb.layer.cornerCurve = kCACornerCurveContinuous;
    eb.layer.borderWidth = 1.0;
    eb.layer.borderColor = [UIColor colorWithRed:0.35 green:0.88 blue:1.0 alpha:0.48].CGColor;
    eb.hidden = YES;
    [self addSubview:eb];
    self.editTopBar = eb;

    UILabel *selLbl = [UILabel new];
    selLbl.text = MCLoc(@"右摇杆 RS", @"Right Stick");
    selLbl.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    selLbl.textColor = [UIColor colorWithRed:0.55 green:0.92 blue:1.0 alpha:1.0];
    [selLbl setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [selLbl setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    self.editSelectedLabel = selLbl;

    UISlider *scaleSl = [UISlider new];
    scaleSl.minimumValue = 0.50f;
    scaleSl.maximumValue = 1.80f;
    scaleSl.value = 1.0f;
    scaleSl.minimumTrackTintColor = [UIColor colorWithRed:0.25 green:0.82 blue:1.0 alpha:1.0];
    [scaleSl.widthAnchor constraintEqualToConstant:118].active = YES;
    [scaleSl addTarget:self action:@selector(onEditScaleSliderChanged:) forControlEvents:UIControlEventValueChanged];
    self.editScaleSlider = scaleSl;

    UILabel *scaleVal = [UILabel new];
    scaleVal.text = @"100%";
    scaleVal.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightSemibold];
    scaleVal.textColor = UIColor.whiteColor;
    [scaleVal.widthAnchor constraintEqualToConstant:40].active = YES;
    scaleVal.textAlignment = NSTextAlignmentRight;
    self.editScaleValueLabel = scaleVal;

    UIButton *rBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [rBtn setTitle:MCLoc(@"重置全部", @"Reset All") forState:UIControlStateNormal];
    [rBtn setTitleColor:[UIColor colorWithRed:1.0 green:0.65 blue:0.45 alpha:1.0] forState:UIControlStateNormal];
    rBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [rBtn addTarget:self action:@selector(onResetLayoutTapped) forControlEvents:UIControlEventTouchUpInside];

    UIButton *cBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [cBtn setTitle:MCLoc(@"取消", @"Cancel") forState:UIControlStateNormal];
    [cBtn setTitleColor:[UIColor colorWithWhite:0.88 alpha:0.95] forState:UIControlStateNormal];
    cBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [cBtn addTarget:self action:@selector(onCancelEditTapped) forControlEvents:UIControlEventTouchUpInside];

    UIButton *dBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [dBtn setTitle:MCLoc(@"保存完成", @"Done") forState:UIControlStateNormal];
    [dBtn setTitleColor:[UIColor colorWithRed:0.35 green:0.95 blue:0.75 alpha:1.0] forState:UIControlStateNormal];
    dBtn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightBold];
    [dBtn addTarget:self action:@selector(onDoneEditTapped) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *ebRow = [[UIStackView alloc] initWithArrangedSubviews:@[selLbl, scaleSl, scaleVal, rBtn, cBtn, dBtn]];
    ebRow.translatesAutoresizingMaskIntoConstraints = NO;
    ebRow.axis = UILayoutConstraintAxisHorizontal;
    ebRow.spacing = 12;
    ebRow.alignment = UIStackViewAlignmentCenter;
    [eb.contentView addSubview:ebRow];

    UILayoutGuide *sg = self.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [eb.topAnchor constraintEqualToAnchor:sg.topAnchor constant:8],
        [eb.centerXAnchor constraintEqualToAnchor:sg.centerXAnchor],
        [ebRow.topAnchor constraintEqualToAnchor:eb.contentView.topAnchor constant:6],
        [ebRow.bottomAnchor constraintEqualToAnchor:eb.contentView.bottomAnchor constant:-6],
        [ebRow.leadingAnchor constraintEqualToAnchor:eb.contentView.leadingAnchor constant:12],
        [ebRow.trailingAnchor constraintEqualToAnchor:eb.contentView.trailingAnchor constant:-12],

        // Ergonomic DualShock stepped shoulders (L2 top / L1 inset below, mirrored R2/R1)
        [l2.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:(isPad ? 28 : 16)],
        [l2.topAnchor constraintEqualToAnchor:sg.topAnchor constant:(isPad ? 28 : 10)],
        [l1.leadingAnchor constraintEqualToAnchor:l2.leadingAnchor constant:16],
        [l1.topAnchor constraintEqualToAnchor:l2.bottomAnchor constant:10],

        [r2.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:(isPad ? -28 : -16)],
        [r2.topAnchor constraintEqualToAnchor:sg.topAnchor constant:(isPad ? 48 : 38)],
        [r1.trailingAnchor constraintEqualToAnchor:r2.trailingAnchor constant:-16],
        [r1.topAnchor constraintEqualToAnchor:r2.bottomAnchor constant:10],

        // Left thumb natural arc: sculpted D-pad mid-upper, larger LS lower-left inset
        [dpad.widthAnchor constraintEqualToConstant:dpadSz],
        [dpad.heightAnchor constraintEqualToConstant:dpadSz],
        [dpad.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:(isPad ? 32 : 16)],
        [dpad.centerYAnchor constraintEqualToAnchor:sg.centerYAnchor constant:(isPad ? 18 : 6)],

        [ls.widthAnchor constraintEqualToConstant:stickSz],
        [ls.heightAnchor constraintEqualToConstant:stickSz],
        [ls.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:(isPad ? 174 : 138)],
        [ls.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor constant:(isPad ? -36 : -22)],

        // Right thumb symmetric arc: generous diamond face buttons mid-upper, larger RS lower-right inset
        [rs.widthAnchor constraintEqualToConstant:stickSz],
        [rs.heightAnchor constraintEqualToConstant:stickSz],
        [rs.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:(isPad ? -174 : -138)],
        [rs.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor constant:(isPad ? -36 : -22)],

        [bb.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:(isPad ? -30 : -16)],
        [bb.centerYAnchor constraintEqualToAnchor:dpad.centerYAnchor],
        [by.trailingAnchor constraintEqualToAnchor:bb.leadingAnchor constant:(isPad ? -4 : -2)],
        [by.bottomAnchor constraintEqualToAnchor:bb.topAnchor constant:(isPad ? 4 : 4)],
        [ba.centerXAnchor constraintEqualToAnchor:by.centerXAnchor],
        [ba.topAnchor constraintEqualToAnchor:bb.bottomAnchor constant:(isPad ? -4 : -4)],
        [bx.trailingAnchor constraintEqualToAnchor:by.leadingAnchor constant:(isPad ? -4 : -2)],
        [bx.centerYAnchor constraintEqualToAnchor:bb.centerYAnchor],

    ]];
    if (isBBPad) {
        [NSLayoutConstraint activateConstraints:@[
            // Top safe-area aux bar (clear of Dynamic Island & top-right HUD capsule)
            [options.centerXAnchor constraintEqualToAnchor:sg.centerXAnchor],
            [options.topAnchor constraintEqualToAnchor:sg.topAnchor constant:8],
            [sel.trailingAnchor constraintEqualToAnchor:options.leadingAnchor constant:-10],
            [sel.centerYAnchor constraintEqualToAnchor:options.centerYAnchor],
            [sta.leadingAnchor constraintEqualToAnchor:options.trailingAnchor constant:10],
            [sta.centerYAnchor constraintEqualToAnchor:options.centerYAnchor],

            // L3 / R3 tucked along lower-inner edge of LS / RS (clear of thumb arc)
            [l3.leadingAnchor constraintEqualToAnchor:ls.trailingAnchor constant:8],
            [l3.bottomAnchor constraintEqualToAnchor:ls.bottomAnchor constant:-4],
            [r3.trailingAnchor constraintEqualToAnchor:rs.leadingAnchor constant:-8],
            [r3.bottomAnchor constraintEqualToAnchor:rs.bottomAnchor constant:-4],
        ]];
    } else {
        [NSLayoutConstraint activateConstraints:@[
            [sel.centerXAnchor constraintEqualToAnchor:sg.centerXAnchor constant:-42],
            [sel.topAnchor constraintEqualToAnchor:sg.topAnchor constant:8],
            [sta.centerXAnchor constraintEqualToAnchor:sg.centerXAnchor constant:42],
            [sta.topAnchor constraintEqualToAnchor:sg.topAnchor constant:8],
        ]];
    }
    [self reloadLabelsForLayout:(isBBPad ? @"ps" : ShimVirtualPadGetGlobalLayout())];
}
- (void)reloadLabelsForLayout:(NSString *)layout {
    NSString *low = self.bloodborneLayout ? @"ps" : layout.lowercaseString;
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
@property (nonatomic, strong) UIVisualEffectView *capsuleBlurView;
@property (nonatomic, strong) UIButton *edgeHandleView;
@property (nonatomic, strong) UIView *miniPerfBarView;
@property (nonatomic, strong) UILabel *miniPerfBarLabel;
@property (nonatomic, strong) MCPerfSparklineCardView *fullPerfCardView;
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

// Expanded adaptive HUD panel (4-tab 1:1 Control Center)
@property (nonatomic, strong) UIView *backdropView;
@property (nonatomic, strong) UIView *panelView;
@property (nonatomic, strong) UISegmentedControl *hudTabSeg;
@property (nonatomic, strong) UIScrollView *panelScrollView;
@property (nonatomic, strong) NSArray<UIStackView *> *hudTabPages;
@property (nonatomic, assign) NSInteger activeHudTab;
@property (nonatomic, strong) UILabel *metricsLabel;
@property (nonatomic, strong) UILabel *pipelineStatusLabel;
@property (nonatomic, strong) UILabel *hudTelemetryLabel;
@property (nonatomic, strong) UILabel *hudGameTitleLabel;
@property (nonatomic, strong) UIButton *hudCloseButton;
@property (nonatomic, strong) UIVisualEffectView *panelBlurView;
@property (nonatomic, strong) UILabel *thermalBadge;
@property (nonatomic, strong) UIView *thermalPillView;
@property (nonatomic, strong) UIView *thermalPillDotView;
@property (nonatomic, strong) UISegmentedControl *perfOverlaySeg;
@property (nonatomic, strong) UISwitch *miniPerfSwitch;
@property (nonatomic, strong) UISegmentedControl *touchMouseSeg;
@property (nonatomic, strong) UIButton *hudTopKbdBtn;
@property (nonatomic, strong) UIButton *hudVirtualPadBtn;
@property (nonatomic, strong) UILabel *touchMouseHintLabel;
@property (nonatomic, strong) UISwitch *gamepadControlSwitch;
@property (nonatomic, strong) UISwitch *autoHideVPadSwitch;
@property (nonatomic, strong) UISegmentedControl *gamepadModeSeg;
@property (nonatomic, strong) UISegmentedControl *hudHotkeySeg;
@property (nonatomic, strong) UILabel *connectedPadLabel;
@property (nonatomic, strong) UISegmentedControl *hapticsModeSeg;
@property (nonatomic, strong) UISegmentedControl *hapticsStrengthSeg;
@property (nonatomic, strong) UILabel *hapticsHwLabel;
@property (nonatomic, strong) UISwitch *ns2Switch;
@property (nonatomic, strong) UIButton *ns2ScanBtn;
@property (nonatomic, strong) UILabel *ns2StatusLabel;
@property (nonatomic, strong) UISegmentedControl *ns2SplitSeg;
@property (nonatomic, strong) UISwitch *ns2MouseSwitch;
@property (nonatomic, strong) UISwitch *ns2SwapSwitch;
@property (nonatomic, strong) UISegmentedControl *vpadLayoutSeg;
@property (nonatomic, strong) UIButton *vpadAlphaBtn;
@property (nonatomic, strong) UIButton *vpadEditBtn;
@property (nonatomic, strong) NSMutableArray<UISlider *> *vpadOpacitySliders;
@property (nonatomic, strong) NSMutableArray<UILabel *> *vpadOpacityValueLabels;
@property (nonatomic, strong) NSMutableArray<UISlider *> *vpadScaleSliders;
@property (nonatomic, strong) NSMutableArray<UILabel *> *vpadScaleValueLabels;
@property (nonatomic, strong) NSMutableArray<NSArray<UIButton *> *> *vpadOpacityPillGroups;
@property (nonatomic, strong) UIView *x86TouchTogglesContainer;
@property (nonatomic, strong) UISwitch *showTouchPillSwitch;
@property (nonatomic, strong) UISwitch *crosshairSwitch;
@property (nonatomic, strong) NSArray<UIButton *> *presetButtons;
@property (nonatomic, strong) UIButton *recApplyButton;
@property (nonatomic, strong) UISegmentedControl *fpsSeg;
@property (nonatomic, strong) UISwitch *thermalSwitch;
@property (nonatomic, strong) UIView *armGraphicsContainer;
@property (nonatomic, strong) UIView *x86GraphicsContainer;
@property (nonatomic, strong) UILabel *x86GraphicsLabel;
@property (nonatomic, strong) UISegmentedControl *armUpscaleSeg;
@property (nonatomic, strong) UISegmentedControl *hdrModeSeg;
@property (nonatomic, strong) UILabel *hdrTelemetryLabel;
@property (nonatomic, strong) UISegmentedControl *debandSeg;
@property (nonatomic, strong) UISegmentedControl *rcasSeg;
@property (nonatomic, strong) UISegmentedControl *x86ResSeg;
@property (nonatomic, strong) UISegmentedControl *x86UpscaleSeg;
@property (nonatomic, strong) UISwitch *x86FrameGenSwitch;
@property (nonatomic, strong) UISegmentedControl *x86RcasSeg;
@property (nonatomic, strong) UISegmentedControl *x86HdrSeg;
@property (nonatomic, strong) UISwitch *frameGenSwitch;
@property (nonatomic, strong) UISwitch *temporalPassthroughSwitch;
@property (nonatomic, strong) UISegmentedControl *extMirrorSeg;
@property (nonatomic, strong) UILabel *extMirrorStatusLabel;
@property (nonatomic, strong) UIButton *openMirrorWindowBtn;
@property (nonatomic, strong) UISegmentedControl *spatialAudioSeg;
@property (nonatomic, strong) UISwitch *headTrackingSwitch;
@property (nonatomic, strong) UIButton *dockEdgeBtn;
@property (nonatomic, strong) UIButton *hideHudBtn;
@property (nonatomic, strong) UIButton *snapshotBtn;
@property (nonatomic, strong) UIButton *workshopBtn;
@property (nonatomic, strong) UIButton *exitBtn;
@property (nonatomic, strong) UIButton *doctorBtn;
@property (nonatomic, strong) UILabel *steamModeBadgeLabel;
@property (nonatomic, strong) UIView *hudSteamCloudBar;
@property (nonatomic, strong) UILabel *hudSteamCloudLabel;
@property (nonatomic, strong) UIButton *hudSteamCloudSyncBtn;
@property (nonatomic, strong) UISegmentedControl *x86PerfTierSeg;
@property (nonatomic, strong) UILabel *x86ProfileBadgeLabel;
@property (nonatomic, strong) UIStackView *steamFriendsListStack;
@property (nonatomic, strong) UILabel *steamFriendsStatusLabel;
@property (nonatomic, strong) UITextField *steamChatReplyField;
@property (nonatomic, copy, nullable) NSString *pendingInviteLobbyId;
@property (nonatomic, copy, nullable) NSString *pendingInviteSender;
@property (nonatomic, strong) MCBuiltinFloatingKeyboardView *builtinKbdView;
@property (nonatomic, strong, nullable) MCX86VirtualPadView *x86VirtualPadView;
@property (nonatomic, assign) uint64_t x86PrevFrames;
@property (nonatomic, assign) CFTimeInterval x86PrevTime;
@property (nonatomic, assign) float x86SmoothedFps;
@property (nonatomic, strong) UILabel *toastLabel;
@property (nonatomic, strong) NSTimer *perfTimer;
@property (nonatomic) NSInteger focusRow;
@property (nonatomic, strong) NSArray<UIView *> *focusableRows;
@property (nonatomic, strong) NSArray<NSArray<UIView *> *> *tabFocusRows;
@property (nonatomic) BOOL expanded;
@property (nonatomic) BOOL virtualPadWasVisibleBeforePanel;

// Bloodborne tab state + pure engine adapter (only used for MB_ENGINE_BB).
@property (nonatomic, strong, nullable) MCBloodborneHUDContext *bbContext;
@property (nonatomic) BBMachBoxProfile bbActiveProfile;
@property (nonatomic) BBMachBoxProfile bbEditedProfile;
@property (nonatomic) BOOL bbProfileLoaded;
@property (nonatomic, strong) UILabel *bbStatusLabel;
@property (nonatomic, strong) UISwitch *bbFiSwitch;
@property (nonatomic, strong) UISegmentedControl *bbFpsSeg;
@property (nonatomic, strong) UISegmentedControl *bbHdrSeg;
@property (nonatomic, strong) NSMutableArray<UISwitch *> *bbFxSwitches;
@property (nonatomic, strong) UISegmentedControl *bbLodSeg;
@property (nonatomic, strong) UISwitch *bbTouchSwitch;
@property (nonatomic, strong) UISwitch *bbAutoHideVPadSwitch;
@property (nonatomic) BOOL vpadSuppressedByPhysicalController;
@property (nonatomic) BOOL vpadManualOverrideWhileControllerConnected;
@property (nonatomic) BOOL vpadDesiredByUser;
@property (nonatomic) BOOL lastObservedPhysicalPadConnected;
@property (nonatomic) BOOL selftestSuppressProfileDiskWrite;
@property (nonatomic, strong) UISegmentedControl *bbCpuSeg;
@property (nonatomic, strong) UISegmentedControl *bbAudioSeg;
@property (nonatomic, strong) UISwitch *bbSwapOxSwitch;
@property (nonatomic, strong) UISegmentedControl *bbHapticsSeg;
@property (nonatomic, strong) UILabel *bbGameInfoLabel;
@property (nonatomic, strong) UIButton *bbShareButton;
@property (nonatomic, strong) UISegmentedControl *bbPresetSeg;
@property (nonatomic, strong) UISegmentedControl *bbResSeg;
@property (nonatomic, strong) UISwitch *bbShowFpsSwitch;
@property (nonatomic, strong) UISwitch *bbLowPhysicsSwitch;
@property (nonatomic, strong) UILabel *bbPadStatusLabel;
@property (nonatomic, strong) UILabel *bbHapticsNoteLabel;
@property (nonatomic, copy) NSString *bbCompactMode;
@property (nonatomic) float bbLastTemp;
@property (nonatomic) uint32_t bbJitBlocks;
@property (nonatomic, strong, nullable) UIAlertController *activePromptAlert;
@property (nonatomic) float bbLastFPS;
@property (nonatomic) float bbLastSimFPS;
@property (nonatomic) float bbLastPresentFPS;
@property (nonatomic) BOOL bbFiOn;
@property (nonatomic) BOOL bbFiEffective;
@property (nonatomic) uint64_t bbFiEncoded;
- (void)applyBloodborneContext:(MCBloodborneHUDContext *)context;
- (void)updateBloodborneAudioRouteMaxChannels:(uint32_t)routeMaxCh;
- (void)presentNativeTextPromptWithActive:(BOOL)active
                                   prompt:(nullable NSString *)prompt
                              initialText:(nullable NSString *)initialText;
- (void)refreshVirtualPadIndicators:(BOOL)padOn;
- (void)buildBloodbornePageInto:(UIStackView *)page;
- (void)buildBloodborneControlsPageInto:(UIStackView *)page;
- (void)buildBloodborneSystemPageInto:(UIStackView *)page;
- (void)loadBloodborneProfileIfNeeded;
- (void)reloadBloodborneControls;
- (void)refreshBloodborneTelemetry;
- (void)updateThermalPillWithCelsius:(float)celsius;
- (void)saveBBProfile;
- (void)pushBBLiveEffects;
- (void)confirmBBRestart;
- (void)performBBRestart;
- (void)refreshArmPresetHighlight;
- (void)handleHudPadUp;
- (void)handleHudPadDown;
- (void)handleHudPadStep:(int)delta;
- (void)handleHudPadConfirm;
@end

@implementation MCBloodborneHUDContext
@end

static UIButton *MCBBHudActionButton(NSString *title, UIColor *bg) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.backgroundColor = bg;
    b.layer.cornerRadius = 10;
    [b.heightAnchor constraintEqualToConstant:36].active = YES;
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    b.titleLabel.adjustsFontSizeToFitWidth = YES;
    b.titleLabel.minimumScaleFactor = 0.75;
    return b;
}

/* ---- v0.5.0 drawer design system: one factory for every segmented control and section card. ---- */
static void MCHudStyleSegmented(UISegmentedControl *seg, BOOL isTopTabBar) {
    if (!seg) return;
    seg.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    seg.selectedSegmentTintColor = isTopTabBar
        ? [UIColor colorWithWhite:1.0 alpha:0.22]
        : [UIColor colorWithRed:0.04 green:0.52 blue:1.00 alpha:0.92];
    NSDictionary *normal = @{
        NSForegroundColorAttributeName: [UIColor colorWithRed:0.92 green:0.92 blue:0.96 alpha:0.80],
        NSFontAttributeName: [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium],
    };
    NSDictionary *selected = @{
        NSForegroundColorAttributeName: UIColor.whiteColor,
        NSFontAttributeName: [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold],
    };
    [seg setTitleTextAttributes:normal forState:UIControlStateNormal];
    [seg setTitleTextAttributes:selected forState:UIControlStateSelected];
    if (@available(iOS 15.0, *)) {
        seg.focusEffect = nil;
    }
    seg.layer.borderWidth = 0;
    seg.apportionsSegmentWidthsByContent = YES;
    seg.clipsToBounds = YES;
    seg.layer.cornerRadius = 8;
    seg.layer.cornerCurve = kCACornerCurveContinuous;
}

static UIView *MCHudMakeSectionCard(NSString *title, NSArray<UIView *> *rows) {
    UIStackView *outer = [UIStackView new];
    outer.translatesAutoresizingMaskIntoConstraints = NO;
    outer.axis = UILayoutConstraintAxisVertical;
    outer.spacing = 6;
    outer.alignment = UIStackViewAlignmentFill;
    if (title.length) {
        UILabel *heading = [UILabel new];
        heading.text = title;
        heading.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
        heading.textColor = [UIColor colorWithRed:235.0 / 255.0 green:235.0 / 255.0 blue:245.0 / 255.0 alpha:0.55];
        [outer addArrangedSubview:heading];
    }
    UIView *card = [UIView new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    card.layer.cornerRadius = 14.0;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.clipsToBounds = YES;
    UIStackView *stack = [UIStackView new];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 0;
    stack.alignment = UIStackViewAlignmentFill;
    [card addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:card.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12],
    ]];
    BOOL first = YES;
    for (UIView *row in rows) {
        if (!row) continue;
        if (!first) {
            UIView *divider = [UIView new];
            divider.translatesAutoresizingMaskIntoConstraints = NO;
            divider.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
            [divider.heightAnchor constraintEqualToConstant:0.5].active = YES;
            [stack addArrangedSubview:divider];
        }
        first = NO;
        row.translatesAutoresizingMaskIntoConstraints = NO;
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:42.0].active = YES;
        [stack addArrangedSubview:row];
    }
    [outer addArrangedSubview:card];
    return outer;
}

static void MCHudStyleControlTree(UIView *view, UISegmentedControl *topTabBar) {
    if (!view) return;
    if ([view isKindOfClass:UISegmentedControl.class]) {
        UISegmentedControl *seg = (UISegmentedControl *)view;
        MCHudStyleSegmented(seg, seg == topTabBar);
    } else if ([view isKindOfClass:UISwitch.class]) {
        UISwitch *sw = (UISwitch *)view;
        sw.onTintColor = [UIColor colorWithRed:0.19 green:0.82 blue:0.35 alpha:1.0]; /* #30D158 */
        sw.transform = CGAffineTransformMakeScale(0.88, 0.88);
    }
    for (UIView *child in view.subviews) MCHudStyleControlTree(child, topTabBar);
}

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
- (BOOL)isBloodborneEngine {
    return self.engineKind == MB_ENGINE_BB;
}
- (BOOL)usesHostVirtualPad {
    return self.isX86Engine || self.isBloodborneEngine;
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
                                           selector:@selector(onControllerHapticsChangedNotification:)
                                               name:MCControllerHapticsDidChangeNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onBuiltinKeyboardSetVisibleNotification:)
                                               name:MCBuiltinKeyboardSetVisibleNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onSteamOnlineIncomingNotification:)
                                               name:MCSteamOnlineIncomingNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onGamepadBusChangedNotification:)
                                               name:MCGamepadBusDidChangeNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onPhysicalControllerChangedNotification:)
                                               name:GCControllerDidConnectNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onPhysicalControllerChangedNotification:)
                                               name:GCControllerDidDisconnectNotification
                                             object:nil];

    BOOL isX86 = [self isX86Engine];
    BOOL isBB = [self isBloodborneEngine];
    if (isBB) {
        [self loadBloodborneProfileIfNeeded];
    }
    if (!isX86) {
        [self setArmTouchMode:[self currentArmTouchMode]];
    }

    // Collapsed state: one frosted-glass mini capsule (dot · FPS · gear). It is hidden
    // while the right-side drawer is expanded.
    // v0.7.0-fix5: solid translucent dark fill instead of UIVisualEffectView (CABackdropLayer)
    // to eliminate 60-120 Hz cross-window blur readback; drawer panelBlurView retains frosted glass.
    UIView *capsule = [UIView new];
    capsule.translatesAutoresizingMaskIntoConstraints = NO;
    capsule.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.10 alpha:0.82];
    capsule.layer.cornerRadius = 15;
    capsule.layer.cornerCurve = kCACornerCurveContinuous;
    capsule.layer.borderWidth = 1.0;
    capsule.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
    capsule.layer.masksToBounds = YES;
    UIPanGestureRecognizer *pillPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPanTouchPill:)];
    pillPan.cancelsTouchesInView = NO;
    pillPan.delaysTouchesBegan = NO;
    [capsule addGestureRecognizer:pillPan];
    UITapGestureRecognizer *pillTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleExpanded)];
    pillTap.cancelsTouchesInView = NO;
    [capsule addGestureRecognizer:pillTap];
    [self.view addSubview:capsule];
    self.unifiedCapsuleView = capsule;

    UIVisualEffectView *capBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]];
    capBlur.translatesAutoresizingMaskIntoConstraints = NO;
    capBlur.userInteractionEnabled = NO;
    capBlur.hidden = YES;
    [capsule addSubview:capBlur];
    self.capsuleBlurView = capBlur;
    [NSLayoutConstraint activateConstraints:@[
        [capBlur.topAnchor constraintEqualToAnchor:capsule.topAnchor],
        [capBlur.bottomAnchor constraintEqualToAnchor:capsule.bottomAnchor],
        [capBlur.leadingAnchor constraintEqualToAnchor:capsule.leadingAnchor],
        [capBlur.trailingAnchor constraintEqualToAnchor:capsule.trailingAnchor],
    ]];

    UIView *dot = [UIView new];
    dot.translatesAutoresizingMaskIntoConstraints = NO;
    dot.layer.cornerRadius = 3.0;
    dot.backgroundColor = [UIColor colorWithRed:0.19 green:0.82 blue:0.35 alpha:1.0];
    dot.userInteractionEnabled = NO;
    [capsule addSubview:dot];
    self.thermalDotView = dot;

    UILabel *compactFps = [UILabel new];
    compactFps.translatesAutoresizingMaskIntoConstraints = NO;
    compactFps.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightSemibold];
    compactFps.textColor = UIColor.whiteColor;
    compactFps.text = @"-- FPS · --";
    compactFps.textAlignment = NSTextAlignmentCenter;
    [capsule addSubview:compactFps];
    self.compactFpsLabel = compactFps;

    UIButton *hudBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    hudBtn.translatesAutoresizingMaskIntoConstraints = NO;
    if (@available(iOS 13.0, *)) {
        UIImageConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:12.0 weight:UIImageSymbolWeightSemibold];
        [hudBtn setImage:[UIImage systemImageNamed:@"gearshape.fill" withConfiguration:cfg] forState:UIControlStateNormal];
    } else {
        [hudBtn setTitle:@"⚙" forState:UIControlStateNormal];
    }
    hudBtn.tintColor = [UIColor colorWithWhite:1.0 alpha:0.88];
    [hudBtn addTarget:self action:@selector(toggleExpanded) forControlEvents:UIControlEventTouchUpInside];
    [capsule addSubview:hudBtn];
    self.hudButton = hudBtn;

    [NSLayoutConstraint activateConstraints:@[
        [dot.leadingAnchor constraintEqualToAnchor:capsule.leadingAnchor constant:10.0],
        [dot.centerYAnchor constraintEqualToAnchor:capsule.centerYAnchor],
        [dot.widthAnchor constraintEqualToConstant:6.0],
        [dot.heightAnchor constraintEqualToConstant:6.0],
        [compactFps.leadingAnchor constraintEqualToAnchor:dot.trailingAnchor constant:6.0],
        [compactFps.centerYAnchor constraintEqualToAnchor:capsule.centerYAnchor],
        [compactFps.heightAnchor constraintEqualToAnchor:capsule.heightAnchor],
        [hudBtn.leadingAnchor constraintEqualToAnchor:compactFps.trailingAnchor constant:6.0],
        [hudBtn.trailingAnchor constraintEqualToAnchor:capsule.trailingAnchor constant:-8.0],
        [hudBtn.centerYAnchor constraintEqualToAnchor:capsule.centerYAnchor],
        [hudBtn.widthAnchor constraintEqualToConstant:22.0],
        [hudBtn.heightAnchor constraintEqualToConstant:22.0],
    ]];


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

    // 2-finger downward swipe trigger from top edge
    UISwipeGestureRecognizer *swipe = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(onTwoFingerSwipe:)];
    swipe.numberOfTouchesRequired = 2;
    swipe.direction = UISwipeGestureRecognizerDirectionDown;
    [self.view addGestureRecognizer:swipe];

    UIView *backdrop = [UIView new];
    backdrop.translatesAutoresizingMaskIntoConstraints = NO;
    // Fully transparent: the left ~56% of the screen keeps showing the live 3D frame;
    // a tap on that empty area closes the drawer.
    backdrop.backgroundColor = UIColor.clearColor;
    backdrop.hidden = YES;
    UITapGestureRecognizer *tapBg = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(collapseHUD)];
    [backdrop addGestureRecognizer:tapBg];
    [self.view addSubview:backdrop];
    self.backdropView = backdrop;

    UIView *panel = [UIView new];
    panel.translatesAutoresizingMaskIntoConstraints = NO;
    panel.backgroundColor = UIColor.clearColor;
    panel.layer.cornerRadius = 22;
    panel.layer.cornerCurve = kCACornerCurveContinuous;
    panel.layer.borderWidth = 1.0;
    panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.12].CGColor;
    panel.layer.masksToBounds = YES;
    panel.hidden = YES;
    [self.view addSubview:panel];
    self.panelView = panel;

    // Right-side floating glass: SystemChromeMaterialDark blur + 68% dark scrim.
    UIVisualEffectView *panelBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
    panelBlur.translatesAutoresizingMaskIntoConstraints = NO;
    panelBlur.userInteractionEnabled = NO;
    [panel addSubview:panelBlur];
    self.panelBlurView = panelBlur;
    UIView *panelScrim = [UIView new];
    panelScrim.translatesAutoresizingMaskIntoConstraints = NO;
    panelScrim.backgroundColor = [UIColor colorWithRed:18.0 / 255.0 green:18.0 / 255.0 blue:22.0 / 255.0 alpha:0.68];
    panelScrim.userInteractionEnabled = NO;
    [panel addSubview:panelScrim];
    [NSLayoutConstraint activateConstraints:@[
        [panelBlur.topAnchor constraintEqualToAnchor:panel.topAnchor],
        [panelBlur.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor],
        [panelBlur.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor],
        [panelBlur.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor],
        [panelScrim.topAnchor constraintEqualToAnchor:panel.topAnchor],
        [panelScrim.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor],
        [panelScrim.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor],
        [panelScrim.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor],
    ]];

    UIScrollView *panelScroll = [UIScrollView new];
    panelScroll.translatesAutoresizingMaskIntoConstraints = NO;
    panelScroll.showsVerticalScrollIndicator = YES;
    panelScroll.alwaysBounceVertical = NO;
    [panel addSubview:panelScroll];
    self.panelScrollView = panelScroll;

    /* Sticky drawer chrome: the title row, the one live telemetry line and the three
       tabs live outside the scroll view. Scrolling a long page to the bottom can no
       longer push the tabs under the top edge or hide the close button. */
    UIStackView *fixedHeader = [UIStackView new];
    fixedHeader.translatesAutoresizingMaskIntoConstraints = NO;
    fixedHeader.axis = UILayoutConstraintAxisVertical;
    fixedHeader.spacing = 8;
    fixedHeader.alignment = UIStackViewAlignmentFill;
    [panel addSubview:fixedHeader];

    UIStackView *rootStack = [UIStackView new];
    rootStack.translatesAutoresizingMaskIntoConstraints = NO;
    rootStack.axis = UILayoutConstraintAxisVertical;
    rootStack.spacing = 10;
    [panelScroll addSubview:rootStack];

    // Compact header: clean game name · subtle thermal pill · round xmark close.
    UIStackView *hdrRow = [UIStackView new];
    hdrRow.axis = UILayoutConstraintAxisHorizontal;
    hdrRow.spacing = 8;
    hdrRow.alignment = UIStackViewAlignmentCenter;
    [hdrRow.heightAnchor constraintEqualToConstant:44.0].active = YES;

    UILabel *titleLbl = [UILabel new];
    titleLbl.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    titleLbl.textColor = UIColor.whiteColor;
    NSString *rawTitle = (self.gameTitle.length ? self.gameTitle : @"MachBox");
    NSRange shortSep = [rawTitle rangeOfString:@":"];
    NSString *displayTitle = (shortSep.location != NSNotFound && shortSep.location > 0)
        ? [rawTitle substringToIndex:shortSep.location]
        : rawTitle;
    titleLbl.text = displayTitle;
    titleLbl.adjustsFontSizeToFitWidth = YES;
    titleLbl.minimumScaleFactor = 0.80;
    titleLbl.lineBreakMode = NSLineBreakByTruncatingTail;
    [titleLbl setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    self.hudGameTitleLabel = titleLbl;

    UIView *tempPill = [UIView new];
    tempPill.translatesAutoresizingMaskIntoConstraints = NO;
    tempPill.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    tempPill.layer.cornerRadius = 12.0;
    tempPill.layer.cornerCurve = kCACornerCurveContinuous;
    [tempPill.heightAnchor constraintEqualToConstant:24.0].active = YES;
    UIView *tempDot = [UIView new];
    tempDot.translatesAutoresizingMaskIntoConstraints = NO;
    tempDot.layer.cornerRadius = 3.0;
    tempDot.backgroundColor = [UIColor colorWithRed:0.19 green:0.82 blue:0.35 alpha:1.0];
    [tempPill addSubview:tempDot];
    UILabel *badge = [UILabel new];
    badge.translatesAutoresizingMaskIntoConstraints = NO;
    badge.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];
    badge.textColor = [UIColor colorWithRed:235.0 / 255.0 green:235.0 / 255.0 blue:245.0 / 255.0 alpha:1.0];
    badge.text = MCLoc(@"--°C 正常", @"--°C OK");
    badge.textAlignment = NSTextAlignmentCenter;
    [tempPill addSubview:badge];
    [NSLayoutConstraint activateConstraints:@[
        [tempDot.leadingAnchor constraintEqualToAnchor:tempPill.leadingAnchor constant:8.0],
        [tempDot.centerYAnchor constraintEqualToAnchor:tempPill.centerYAnchor],
        [tempDot.widthAnchor constraintEqualToConstant:6.0],
        [tempDot.heightAnchor constraintEqualToConstant:6.0],
        [badge.leadingAnchor constraintEqualToAnchor:tempDot.trailingAnchor constant:5.0],
        [badge.trailingAnchor constraintEqualToAnchor:tempPill.trailingAnchor constant:-8.0],
        [badge.centerYAnchor constraintEqualToAnchor:tempPill.centerYAnchor],
    ]];
    self.thermalPillView = tempPill;
    self.thermalPillDotView = tempDot;
    self.thermalBadge = badge;
    [self.thermalBadge setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UIButton *doneBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    doneBtn.translatesAutoresizingMaskIntoConstraints = NO;
    doneBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    doneBtn.layer.cornerRadius = 14.0;
    doneBtn.tintColor = [UIColor colorWithRed:235.0 / 255.0 green:235.0 / 255.0 blue:245.0 / 255.0 alpha:1.0];
    if (@available(iOS 13.0, *)) {
        UIImageConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:13.0 weight:UIImageSymbolWeightBold];
        [doneBtn setImage:[UIImage systemImageNamed:@"xmark" withConfiguration:cfg] forState:UIControlStateNormal];
    } else {
        [doneBtn setTitle:@"✕" forState:UIControlStateNormal];
        [doneBtn setTitleColor:doneBtn.tintColor forState:UIControlStateNormal];
    }
    [doneBtn addTarget:self action:@selector(collapseHUD) forControlEvents:UIControlEventTouchUpInside];
    self.hudCloseButton = doneBtn;
    [NSLayoutConstraint activateConstraints:@[
        [doneBtn.widthAnchor constraintEqualToConstant:28.0],
        [doneBtn.heightAnchor constraintEqualToConstant:28.0],
    ]];

    [hdrRow addArrangedSubview:titleLbl];
    [hdrRow addArrangedSubview:tempPill];
    [hdrRow addArrangedSubview:doneBtn];
    [fixedHeader addArrangedSubview:hdrRow];

    // The one and only live telemetry line for the whole drawer.
    UILabel *telemetry = [UILabel new];
    telemetry.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightMedium];
    telemetry.textColor = [UIColor colorWithRed:174.0 / 255.0 green:174.0 / 255.0 blue:178.0 / 255.0 alpha:1.0];
    telemetry.numberOfLines = 1;
    telemetry.adjustsFontSizeToFitWidth = YES;
    telemetry.minimumScaleFactor = 0.72;
    telemetry.lineBreakMode = NSLineBreakByTruncatingTail;
    telemetry.accessibilityIdentifier = @"bb_hud_live_status";
    telemetry.text = MCLoc(@"FPS --  ·  ⚡ HYBRID JIT (--)  ·  --p→--p SDR",
                           @"FPS --  ·  ⚡ HYBRID JIT (--)  ·  --p→--p SDR");
    [telemetry.heightAnchor constraintEqualToConstant:28.0].active = YES;
    self.hudTelemetryLabel = telemetry;
    self.bbStatusLabel = telemetry;
    [fixedHeader addArrangedSubview:telemetry];

    // Exactly three live tabs, created from the engine's own feature set. No disabled or
    // placeholder fifth tab exists any more.
    NSArray<NSString *> *tabTitles = isBB
        ? @[MCLoc(@"画质与帧率", @"Graphics & FPS"), MCLoc(@"操控与触感", @"Controls & Haptics"), MCLoc(@"系统与特效", @"System & Effects")]
        : (isX86
            ? @[MCLoc(@"画质与插帧", @"Graphics & FG"), MCLoc(@"触控与键鼠", @"Touch & Input"), MCLoc(@"性能与会话", @"Performance & Session"), MCLoc(@"👥 好友与联机", @"👥 Friends")]
            : @[MCLoc(@"画质与插帧", @"Graphics & Frame Gen"), MCLoc(@"操控与触感", @"Controls & Haptics"), MCLoc(@"性能与会话", @"Performance & Session"), MCLoc(@"👥 好友与联机", @"👥 Friends")]);
    UISegmentedControl *tabSeg = [[UISegmentedControl alloc] initWithItems:tabTitles];
    [tabSeg.heightAnchor constraintEqualToConstant:32.0].active = YES;
    tabSeg.selectedSegmentIndex = 0;
    [tabSeg addTarget:self action:@selector(onHudTabChanged:) forControlEvents:UIControlEventValueChanged];
    self.hudTabSeg = tabSeg;
    [fixedHeader addArrangedSubview:tabSeg];

    UIView *headerSep = [UIView new];
    headerSep.translatesAutoresizingMaskIntoConstraints = NO;
    headerSep.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    [headerSep.heightAnchor constraintEqualToConstant:0.5].active = YES;
    [fixedHeader addArrangedSubview:headerSep];

    // Legacy builders still target these four scratch stacks; for non-BB engines their
    // sections are re-distributed into the final three pages right after construction.
    UIStackView *tab0 = [UIStackView new];
    tab0.axis = UILayoutConstraintAxisVertical;
    tab0.spacing = 8;
    UIStackView *tab1 = [UIStackView new];
    tab1.axis = UILayoutConstraintAxisVertical;
    tab1.spacing = 8;
    UIStackView *tab2 = [UIStackView new];
    tab2.axis = UILayoutConstraintAxisVertical;
    tab2.spacing = 8;
    UIStackView *tab3 = [UIStackView new];
    tab3.axis = UILayoutConstraintAxisVertical;
    tab3.spacing = 8;

    UIStackView *page0 = [UIStackView new];
    page0.axis = UILayoutConstraintAxisVertical;
    page0.spacing = 10;
    UIStackView *page1 = [UIStackView new];
    page1.axis = UILayoutConstraintAxisVertical;
    page1.spacing = 10;
    page1.hidden = YES;
    UIStackView *page2 = [UIStackView new];
    page2.axis = UILayoutConstraintAxisVertical;
    page2.spacing = 10;
    page2.hidden = YES;
    NSMutableArray<UIStackView *> *pagesMut = [NSMutableArray arrayWithObjects:page0, page1, page2, nil];
    UIStackView *page3 = nil;
    if (isBB) {
        [self buildBloodbornePageInto:page0];
        [self buildBloodborneControlsPageInto:page1];
        [self buildBloodborneSystemPageInto:page2];
    } else {
        page3 = [UIStackView new];
        page3.axis = UILayoutConstraintAxisVertical;
        page3.spacing = 10;
        page3.hidden = YES;
        [self buildSteamFriendsTabInto:page3];
        [pagesMut addObject:page3];
    }
    NSArray<UIStackView *> *pages = [pagesMut copy];
    self.hudTabPages = pages;
    for (UIStackView *tp in self.hudTabPages) {
        [rootStack addArrangedSubview:tp];
    }

    // === TAB 0: 操控手柄 (Touch + Keyboard + Virtual Pad + Gamepad + Haptics + NS2 BLE) ===
    [tab0 addArrangedSubview:[self makeSectionLabel:MCLoc(@"触控与键盘", @"Touch & Keyboard")]];

    NSArray<NSString *> *touchTitles = isX86
        ? @[@"点哪点哪", @"拖动光标", @"3D转视角", @"自动"]
        : @[MCLoc(@"原生直通", @"Native"), MCLoc(@"点哪点哪", @"Direct"), MCLoc(@"拖动光标", @"Trackpad")];
    UISegmentedControl *touchSeg = [[UISegmentedControl alloc] initWithItems:touchTitles];
    [touchSeg setTitleTextAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold]}
                            forState:UIControlStateNormal];
    self.touchMouseSeg = touchSeg;
    [touchSeg addTarget:self action:@selector(onTouchMouseSegChanged:) forControlEvents:UIControlEventValueChanged];
    [tab0 addArrangedSubview:touchSeg];

    UILabel *touchHintLbl = [UILabel new];
    touchHintLbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    touchHintLbl.textColor = [UIColor colorWithRed:0.65 green:0.86 blue:0.95 alpha:0.95];
    touchHintLbl.numberOfLines = 0;
    touchHintLbl.text = isX86
        ? [MCTouchMouseController hintForMode:MB_TOUCH_MOUSE_DIRECT_TAP]
        : [self armTouchHintForMode:[self currentArmTouchMode]];
    self.touchMouseHintLabel = touchHintLbl;
    [tab0 addArrangedSubview:touchHintLbl];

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
    self.hudVirtualPadBtn = padPanelBtn;
    [quickToolsRow addArrangedSubview:padPanelBtn];
    [tab0 addArrangedSubview:quickToolsRow];
    if (isBB) {
        // Bloodborne is host-input only; the legacy engine soft keyboard has no receiver.
        self.hudTopKbdBtn.hidden = YES;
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
    [tab0 addArrangedSubview:x86TouchStack];

    [tab0 addArrangedSubview:[self makeSectionLabel:MCLoc(@"物理手柄 / 震动 / 快捷键", @"Controllers / Haptics / Hotkey")]];

    UISwitch *gpCtrlSw = [UISwitch new];
    self.gamepadControlSwitch = gpCtrlSw;
    [gpCtrlSw addTarget:self action:@selector(onGamepadControlChanged:) forControlEvents:UIControlEventValueChanged];
    [tab0 addArrangedSubview:[self rowLabeled:MCLoc(@"手柄控制模式 (物理 / 虚拟)", @"Gamepad Control Mode") control:gpCtrlSw]];

    UISwitch *autoHideSw = [UISwitch new];
    autoHideSw.on = MCAutoHideVirtualPadEnabled();
    autoHideSw.accessibilityIdentifier = @"hud_auto_hide_vpad";
    self.autoHideVPadSwitch = autoHideSw;
    [autoHideSw addTarget:self action:@selector(onAutoHideVPadChanged:) forControlEvents:UIControlEventValueChanged];
    [tab0 addArrangedSubview:[self rowLabeled:MCLoc(@"连上手柄自动隐藏", @"Auto-Hide When Controller Connected") control:autoHideSw]];

    UISegmentedControl *gpModeSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"原生手柄 (XInput+DInput)", @"Native (XInput+DInput)"),
        MCLoc(@"手柄映射键鼠", @"Map to KBM"),
    ]];
    [gpModeSeg setTitleTextAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold]}
                             forState:UIControlStateNormal];
    self.gamepadModeSeg = gpModeSeg;
    [gpModeSeg addTarget:self action:@selector(onGamepadModeChanged:) forControlEvents:UIControlEventValueChanged];
    [tab0 addArrangedSubview:gpModeSeg];

    UILabel *padStatLbl = [UILabel new];
    padStatLbl.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightMedium];
    padStatLbl.textColor = [UIColor colorWithRed:0.65 green:0.92 blue:0.78 alpha:0.95];
    padStatLbl.numberOfLines = 0;
    self.connectedPadLabel = padStatLbl;
    [tab0 addArrangedSubview:padStatLbl];

    UISegmentedControl *hkSeg = [[UISegmentedControl alloc] initWithItems:@[
        @"L3+R3", @"RB", @"LB+RB", @"Home", MCLoc(@"关", @"Off")
    ]];
    [hkSeg setTitleTextAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold]}
                         forState:UIControlStateNormal];
    self.hudHotkeySeg = hkSeg;
    [hkSeg addTarget:self action:@selector(onHudHotkeyChanged:) forControlEvents:UIControlEventValueChanged];
    [tab0 addArrangedSubview:[self rowLabeled:MCLoc(@"手柄呼出快捷键", @"Gamepad HUD Hotkey") control:hkSeg]];

    UISegmentedControl *hapModeSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"自动", @"Auto"), MCLoc(@"原生", @"Native"), MCLoc(@"音频", @"Audio"), MCLoc(@"关", @"Off")
    ]];
    [hapModeSeg setTitleTextAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold]}
                              forState:UIControlStateNormal];
    self.hapticsModeSeg = hapModeSeg;
    [hapModeSeg addTarget:self action:@selector(onHapticsModeSegChanged:) forControlEvents:UIControlEventValueChanged];
    [tab0 addArrangedSubview:[self rowLabeled:MCLoc(@"手柄震动 / Taptic 模式", @"Rumble / Taptic Mode") control:hapModeSeg]];

    UISegmentedControl *hapStrSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"弱 55%", @"Low"), MCLoc(@"中 85%", @"Med"), MCLoc(@"强 100%", @"High")
    ]];
    self.hapticsStrengthSeg = hapStrSeg;
    [hapStrSeg addTarget:self action:@selector(onHapticsStrengthSegChanged:) forControlEvents:UIControlEventValueChanged];
    [tab0 addArrangedSubview:[self rowLabeled:MCLoc(@"震动反馈强度", @"Haptics Strength") control:hapStrSeg]];

    UIStackView *hapHwRow = [UIStackView new];
    hapHwRow.axis = UILayoutConstraintAxisHorizontal;
    hapHwRow.spacing = 8;
    hapHwRow.alignment = UIStackViewAlignmentCenter;
    UILabel *hapHwLbl = [UILabel new];
    hapHwLbl.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    hapHwLbl.textColor = [UIColor colorWithRed:0.65 green:0.92 blue:0.86 alpha:0.95];
    hapHwLbl.numberOfLines = 2;
    hapHwLbl.adjustsFontSizeToFitWidth = YES;
    hapHwLbl.minimumScaleFactor = 0.72;
    [hapHwLbl setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    self.hapticsHwLabel = hapHwLbl;
    UIButton *hapTestBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    hapTestBtn.backgroundColor = [UIColor colorWithRed:0.16 green:0.36 blue:0.52 alpha:1.0];
    hapTestBtn.layer.cornerRadius = 8;
    if (@available(iOS 15.0, *)) {
        UIButtonConfiguration *tcfg = [UIButtonConfiguration plainButtonConfiguration];
        tcfg.contentInsets = NSDirectionalEdgeInsetsMake(5, 10, 5, 10);
        tcfg.baseForegroundColor = UIColor.whiteColor;
        tcfg.titleLineBreakMode = NSLineBreakByClipping;
        hapTestBtn.configuration = tcfg;
    }
    [hapTestBtn setTitle:MCLoc(@"测试左右震动", @"Test L/R Rumble") forState:UIControlStateNormal];
    [hapTestBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    hapTestBtn.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    [hapTestBtn addTarget:self action:@selector(onTapTestHaptics) forControlEvents:UIControlEventTouchUpInside];
    [hapHwRow addArrangedSubview:hapHwLbl];
    [hapHwRow addArrangedSubview:hapTestBtn];
    [tab0 addArrangedSubview:hapHwRow];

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

    UISegmentedControl *ns2SplitSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"自动拼对 L+R", @"Pair L+R"),
        MCLoc(@"双人横握 1P/2P", @"Split 2P"),
    ]];
    self.ns2SplitSeg = ns2SplitSeg;
    [ns2SplitSeg addTarget:self action:@selector(onNs2SplitChanged:) forControlEvents:UIControlEventValueChanged];
    [ns2Col addArrangedSubview:[self rowLabeled:MCLoc(@"JC2 握持模式", @"JC2 Grip") control:ns2SplitSeg]];

    UISwitch *ns2MouseSw = [UISwitch new];
    self.ns2MouseSwitch = ns2MouseSw;
    [ns2MouseSw addTarget:self action:@selector(onNs2MouseChanged:) forControlEvents:UIControlEventValueChanged];
    [ns2Col addArrangedSubview:[self rowLabeled:MCLoc(@"JC2 光学桌面鼠标", @"JC2 Optical Mouse") control:ns2MouseSw]];

    UISwitch *ns2SwapSw = [UISwitch new];
    self.ns2SwapSwitch = ns2SwapSw;
    [ns2SwapSw addTarget:self action:@selector(onNs2SwapChanged:) forControlEvents:UIControlEventValueChanged];
    [ns2Col addArrangedSubview:[self rowLabeled:MCLoc(@"任天堂 ABXY 转 Xbox 键位", @"Swap Nintendo ABXY -> Xbox") control:ns2SwapSw]];
    [tab0 addArrangedSubview:ns2Card];

    UISegmentedControl *vpSeg = [[UISegmentedControl alloc] initWithItems:@[@"Xbox", @"PS", @"Switch"]];
    self.vpadLayoutSeg = vpSeg;
    [vpSeg addTarget:self action:@selector(onVPadLayoutChanged:) forControlEvents:UIControlEventValueChanged];
    [tab0 addArrangedSubview:[self rowLabeled:MCLoc(@"虚拟手柄按键布局", @"Virtual Pad Layout") control:vpSeg]];

    UIStackView *vpToolsRow = [UIStackView new];
    vpToolsRow.axis = UILayoutConstraintAxisHorizontal;
    vpToolsRow.spacing = 8;
    vpToolsRow.distribution = UIStackViewDistributionFillEqually;

    UIButton *vpEditBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    vpEditBtn.backgroundColor = [UIColor colorWithRed:0.18 green:0.28 blue:0.42 alpha:1.0];
    vpEditBtn.layer.cornerRadius = 10;
    [vpEditBtn.heightAnchor constraintEqualToConstant:34].active = YES;
    [vpEditBtn setTitle:MCLoc(@"🎛 编辑按键布局", @"🎛 Edit Pad Layout") forState:UIControlStateNormal];
    [vpEditBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    vpEditBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [vpEditBtn addTarget:self action:@selector(onTapEditVPadLayout) forControlEvents:UIControlEventTouchUpInside];
    self.vpadEditBtn = vpEditBtn;

    UIButton *vpAlphaBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    vpAlphaBtn.backgroundColor = [UIColor colorWithRed:0.14 green:0.24 blue:0.34 alpha:1.0];
    vpAlphaBtn.layer.cornerRadius = 10;
    [vpAlphaBtn.heightAnchor constraintEqualToConstant:34].active = YES;
    [vpAlphaBtn setTitle:MCLoc(@"透明: 100%", @"Alpha: 100%") forState:UIControlStateNormal];
    [vpAlphaBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    vpAlphaBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [vpAlphaBtn addTarget:self action:@selector(onTapCycleVPadAlpha) forControlEvents:UIControlEventTouchUpInside];
    vpAlphaBtn.hidden = !isX86;
    self.vpadAlphaBtn = vpAlphaBtn;

    [vpToolsRow addArrangedSubview:vpEditBtn];
    if (isX86) {
        [vpToolsRow addArrangedSubview:vpAlphaBtn];
    }
    [tab0 addArrangedSubview:vpToolsRow];
    [tab0 addArrangedSubview:[self buildVirtualPadTuningCardForBloodborne:NO]];

    // === TAB 1: 画质与 HDR ===
    UIView *fpsSectionLabel = [self makeSectionLabel:MCLoc(@"帧率、超分、锐化与 Auto HDR", @"Pacing, Upscale, RCAS & Auto HDR")];

    UISegmentedControl *fpsSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"自动", @"Auto"), @"30", @"60", @"80", @"120", MCLoc(@"不限", @"Unl")
    ]];
    [fpsSeg setTitleTextAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold]}
                          forState:UIControlStateNormal];
    self.fpsSeg = fpsSeg;
    [fpsSeg addTarget:self action:@selector(onFpsSegChanged:) forControlEvents:UIControlEventValueChanged];
    UIView *fpsCapRow = [self rowLabeled:MCLoc(@"全局锁帧", @"FPS Cap") control:fpsSeg];

    UISwitch *thSw = [UISwitch new];
    self.thermalSwitch = thSw;
    [thSw addTarget:self action:@selector(onThermalSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    UIView *thermalRow = [self rowLabeled:MCLoc(@"过热自动降帧护栏", @"Thermal LTPO Guard") control:thSw];
    /* x86 groups these rows into the dedicated card below; ARM keeps its legacy stack. */
    if (!isX86) {
        [tab1 addArrangedSubview:fpsSectionLabel];
        [tab1 addArrangedSubview:fpsCapRow];
        [tab1 addArrangedSubview:thermalRow];
    }

    UIStackView *armGfx = [UIStackView new];
    armGfx.axis = UILayoutConstraintAxisVertical;
    armGfx.spacing = 8;
    armGfx.hidden = isX86;
    self.armGraphicsContainer = armGfx;

    NSArray<NSString *> *presetTitles = @[
        MCLoc(@"原生120", @"Nat 120"),
        MCLoc(@"锁60插120", @"60->120"),
        MCLoc(@"锁30插60", @"30->60"),
        MCLoc(@"超分+120", @"Sc+120"),
    ];
    UIStackView *preRow = [UIStackView new];
    preRow.axis = UILayoutConstraintAxisHorizontal;
    preRow.spacing = 6;
    preRow.distribution = UIStackViewDistributionFillEqually;
    NSMutableArray<UIButton *> *pBtns = [NSMutableArray array];
    for (NSInteger i = 0; i < (NSInteger)presetTitles.count; i++) {
        UIButton *pb = [UIButton buttonWithType:UIButtonTypeSystem];
        pb.tag = i;
        pb.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
        pb.layer.cornerRadius = 8;
        [pb.heightAnchor constraintEqualToConstant:30].active = YES;
        [pb setTitle:presetTitles[(NSUInteger)i] forState:UIControlStateNormal];
        [pb setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        pb.titleLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
        pb.titleLabel.adjustsFontSizeToFitWidth = YES;
        pb.titleLabel.minimumScaleFactor = 0.75;
        [pb addTarget:self action:@selector(onArmPresetTapped:) forControlEvents:UIControlEventTouchUpInside];
        [preRow addArrangedSubview:pb];
        [pBtns addObject:pb];
    }
    self.presetButtons = pBtns;
    [armGfx addArrangedSubview:preRow];

    UIButton *recBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    recBtn.backgroundColor = [UIColor colorWithRed:0.14 green:0.36 blue:0.42 alpha:1.0];
    recBtn.layer.cornerRadius = 9;
    [recBtn.heightAnchor constraintEqualToConstant:32].active = YES;
    [recBtn setTitle:MCLoc(@"✨ 一键应用本机设备画像推荐", @"✨ Apply Device Recommendation") forState:UIControlStateNormal];
    [recBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    recBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [recBtn addTarget:self action:@selector(onTapApplyDeviceRecommendation) forControlEvents:UIControlEventTouchUpInside];
    self.recApplyButton = recBtn;
    [armGfx addArrangedSubview:recBtn];

    UISegmentedControl *upSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"自动", @"Auto"), MCLoc(@"原生", @"Nat"), @"75%", @"67%", @"50%"
    ]];
    self.armUpscaleSeg = upSeg;
    [upSeg addTarget:self action:@selector(onArmUpscaleChanged:) forControlEvents:UIControlEventValueChanged];
    [armGfx addArrangedSubview:[self rowLabeled:MCLoc(@"MetalFX 空间超分", @"MetalFX Spatial") control:upSeg]];

    UISwitch *fgSw = [UISwitch new];
    self.frameGenSwitch = fgSw;
    [fgSw addTarget:self action:@selector(onFrameGenChanged:) forControlEvents:UIControlEventValueChanged];
    [armGfx addArrangedSubview:[self rowLabeled:MCLoc(@"Metal 光流 2× 插帧", @"2× Frame Gen") control:fgSw]];

    UISegmentedControl *rcasSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"关", @"Off"), MCLoc(@"适中", @"Med"), MCLoc(@"清晰", @"High")
    ]];
    self.rcasSeg = rcasSeg;
    [rcasSeg addTarget:self action:@selector(onRcasChanged:) forControlEvents:UIControlEventValueChanged];
    [armGfx addArrangedSubview:[self rowLabeled:MCLoc(@"AMD RCAS 锐化", @"RCAS Sharpness") control:rcasSeg]];

    UISwitch *tmpPassSw = [UISwitch new];
    self.temporalPassthroughSwitch = tmpPassSw;
    [tmpPassSw addTarget:self action:@selector(onTemporalPassthroughChanged:) forControlEvents:UIControlEventValueChanged];
    [armGfx addArrangedSubview:[self rowLabeled:MCLoc(@"透传原生 MetalFX 时间超分", @"Native MetalFX Temporal") control:tmpPassSw]];

    UISegmentedControl *hdrSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"关", @"Off"), @"NHDR", @"Pumbo", @"BT2446A"
    ]];
    self.hdrModeSeg = hdrSeg;
    [hdrSeg addTarget:self action:@selector(onHdrModeSegChanged:) forControlEvents:UIControlEventValueChanged];
    [armGfx addArrangedSubview:[self rowLabeled:MCLoc(@"Auto HDR (三模式)", @"Auto HDR (3 Modes)") control:hdrSeg]];

    UILabel *hdrTel = [UILabel new];
    hdrTel.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular];
    hdrTel.textColor = [UIColor colorWithRed:0.65 green:0.92 blue:0.86 alpha:0.95];
    hdrTel.numberOfLines = 0;
    self.hdrTelemetryLabel = hdrTel;
    [armGfx addArrangedSubview:hdrTel];

    UISegmentedControl *debSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"关", @"Off"), MCLoc(@"低", @"Low"), MCLoc(@"中", @"Med")
    ]];
    self.debandSeg = debSeg;
    [debSeg addTarget:self action:@selector(onDebandChanged:) forControlEvents:UIControlEventValueChanged];
    [armGfx addArrangedSubview:[self rowLabeled:MCLoc(@"暗场去色带", @"Debanding") control:debSeg]];
    [tab1 addArrangedSubview:armGfx];

    UISegmentedControl *x86ResSeg = [[UISegmentedControl alloc] initWithItems:@[
        @"540p", @"720p", @"900p", @"1080p"
    ]];
    x86ResSeg.selectedSegmentIndex = 1;
    self.x86ResSeg = x86ResSeg;
    [x86ResSeg addTarget:self action:@selector(onX86ResChanged:) forControlEvents:UIControlEventValueChanged];
    UIView *x86ResRow = [self rowLabeled:MCLoc(@"渲染分辨率 (重进生效)", @"Render Res (Restart)") control:x86ResSeg];

    UISegmentedControl *x86UpSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"关", @"Off"), MCLoc(@"MetalFX", @"MetalFX")
    ]];
    x86UpSeg.selectedSegmentIndex = 1;
    self.x86UpscaleSeg = x86UpSeg;
    [x86UpSeg addTarget:self action:@selector(onX86UpscaleChanged:) forControlEvents:UIControlEventValueChanged];
    UIView *x86UpRow = [self rowLabeled:MCLoc(@"MetalFX 空间超分", @"MetalFX Spatial") control:x86UpSeg];

    UISwitch *x86FgSw = [UISwitch new];
    self.x86FrameGenSwitch = x86FgSw;
    [x86FgSw addTarget:self action:@selector(onX86FrameGenChanged:) forControlEvents:UIControlEventValueChanged];
    UIView *x86FgRow = [self rowLabeled:MCLoc(@"MetalFX 2× 光流插帧 (实时)", @"MetalFX 2× Frame Gen (Live)") control:x86FgSw];

    UISegmentedControl *x86Rcas = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"关", @"Off"), MCLoc(@"适中", @"Med"), MCLoc(@"清晰", @"High")
    ]];
    x86Rcas.selectedSegmentIndex = 1;
    self.x86RcasSeg = x86Rcas;
    [x86Rcas addTarget:self action:@selector(onX86RcasChanged:) forControlEvents:UIControlEventValueChanged];
    UIView *x86RcasRow = [self rowLabeled:MCLoc(@"AMD RCAS 锐化", @"RCAS Sharpness") control:x86Rcas];

    UISegmentedControl *x86Hdr = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"关", @"Off"), MCLoc(@"开启 (10-bit EDR)", @"On (10-bit EDR)")
    ]];
    x86Hdr.selectedSegmentIndex = 0;
    self.x86HdrSeg = x86Hdr;
    [x86Hdr addTarget:self action:@selector(onX86HdrChanged:) forControlEvents:UIControlEventValueChanged];
    UIView *x86HdrRow = [self rowLabeled:MCLoc(@"Auto-HDR", @"Auto-HDR") control:x86Hdr];

    UILabel *x86Note = [UILabel new];
    x86Note.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightRegular];
    x86Note.textColor = [UIColor colorWithWhite:1.0 alpha:0.65];
    x86Note.numberOfLines = 2;
    x86Note.adjustsFontSizeToFitWidth = YES;
    x86Note.minimumScaleFactor = 0.80;
    x86Note.text = MCLoc(@"MetalFX 超分 · 2×插帧默认关保原生30帧（异步单槽步进，实测 P5R 可达 30→60）",
                         @"MetalFX · 2× FG off by default for native 30 FPS (async pacer: P5R measured 30→60)");
    UIView *x86Gfx = nil;
    if (isX86) {
        x86Gfx = MCHudMakeSectionCard(MCLoc(@"帧率、超分与 2× 插帧", @"Pacing, Upscale & 2× FG"),
                                      @[fpsCapRow, x86ResRow, x86UpRow, x86FgRow, x86RcasRow, x86HdrRow, x86Note]);
    } else {
        x86Gfx = MCHudMakeSectionCard(nil, @[x86UpRow, x86RcasRow, x86HdrRow, x86Note]);
        x86Gfx.hidden = YES;
    }
    self.x86GraphicsContainer = x86Gfx;
    self.x86GraphicsLabel = x86Note;
    [tab1 addArrangedSubview:x86Gfx];

    // === TAB 2: 显像与音频 (External Display / TV Dock + Spatial Audio + Head Tracking) ===
    [tab2 addArrangedSubview:[self makeSectionLabel:MCLoc(@"外接显示与电视独占", @"External Display & TV Dock")]];

    UISegmentedControl *extSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"关闭", @"Off"), MCLoc(@"镜像外屏", @"Mirror"), MCLoc(@"电视独占", @"TV-Only")
    ]];
    self.extMirrorSeg = extSeg;
    [extSeg addTarget:self action:@selector(onExtMirrorChanged:) forControlEvents:UIControlEventValueChanged];
    [tab2 addArrangedSubview:[self rowLabeled:MCLoc(@"电视主机模式", @"External Mode") control:extSeg]];

    UILabel *extStatLbl = [UILabel new];
    extStatLbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    extStatLbl.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    extStatLbl.numberOfLines = 0;
    self.extMirrorStatusLabel = extStatLbl;
    [tab2 addArrangedSubview:extStatLbl];

    UIButton *openExtBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    openExtBtn.backgroundColor = [UIColor colorWithRed:0.16 green:0.32 blue:0.48 alpha:1.0];
    openExtBtn.layer.cornerRadius = 10;
    [openExtBtn.heightAnchor constraintEqualToConstant:34].active = YES;
    [openExtBtn setTitle:MCLoc(@"📺 打开外屏显示窗口", @"📺 Open External Display") forState:UIControlStateNormal];
    [openExtBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    openExtBtn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    [openExtBtn addTarget:self action:@selector(onTapOpenMirrorWindow) forControlEvents:UIControlEventTouchUpInside];
    openExtBtn.hidden = !UIApplication.sharedApplication.supportsMultipleScenes;
    self.openMirrorWindowBtn = openExtBtn;
    [tab2 addArrangedSubview:openExtBtn];

    [tab2 addArrangedSubview:[self makeSectionLabel:MCLoc(@"空间音频与头部追踪", @"Spatial Audio & AirPods")]];

    UISegmentedControl *saSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"自动 (推荐)", @"Auto"), MCLoc(@"仅原生", @"Native"), MCLoc(@"关闭 2.0", @"Off 2.0")
    ]];
    self.spatialAudioSeg = saSeg;
    [saSeg addTarget:self action:@selector(onSpatialAudioChanged:) forControlEvents:UIControlEventValueChanged];
    [tab2 addArrangedSubview:[self rowLabeled:MCLoc(@"自适应空间音频", @"Spatial Audio") control:saSeg]];

    UISwitch *htSw = [UISwitch new];
    self.headTrackingSwitch = htSw;
    [htSw addTarget:self action:@selector(onHeadTrackingChanged:) forControlEvents:UIControlEventValueChanged];
    [tab2 addArrangedSubview:[self rowLabeled:MCLoc(@"AirPods 头部追踪", @"AirPods Head Tracking") control:htSw]];

    // === TAB 3: 性能与会话 (Perf Overlay Mode + Telemetry + Dock / Hide / Save / Exit / Doctor) ===
    [tab3 addArrangedSubview:[self makeSectionLabel:MCLoc(@"实时性能监控与浮窗", @"Telemetry & Perf Overlay")]];

    UISegmentedControl *perfModeSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"关闭", @"Off"), MCLoc(@"极简条", @"Mini"), MCLoc(@"完整曲线", @"Full Curve")
    ]];
    self.perfOverlaySeg = perfModeSeg;
    // Legacy floating perf boxes are gone (single-box invariant); telemetry lives
    // inside the expanded panel and the Bloodborne tab.
    perfModeSeg.enabled = NO;
    [perfModeSeg addTarget:self action:@selector(onPerfOverlayModeChanged:) forControlEvents:UIControlEventValueChanged];
    [tab3 addArrangedSubview:[self rowLabeled:MCLoc(@"左上角性能浮窗", @"Top-Left Perf HUD") control:perfModeSeg]];

    UISwitch *miniSw = [UISwitch new];
    self.miniPerfSwitch = miniSw;
    miniSw.hidden = YES;

    UILabel *metLbl = [UILabel new];
    metLbl.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightMedium];
    metLbl.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    metLbl.adjustsFontSizeToFitWidth = YES;
    metLbl.minimumScaleFactor = 0.78;
    metLbl.lineBreakMode = NSLineBreakByTruncatingTail;
    metLbl.text = @"FPS: -- · Mem: -- MB";
    self.metricsLabel = metLbl;
    [tab3 addArrangedSubview:metLbl];

    UILabel *pipeLbl = [UILabel new];
    pipeLbl.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    pipeLbl.textColor = [UIColor colorWithRed:0.65 green:0.86 blue:0.95 alpha:0.92];
    pipeLbl.numberOfLines = 0;
    self.pipelineStatusLabel = pipeLbl;
    [tab3 addArrangedSubview:pipeLbl];

    [tab3 addArrangedSubview:[self makeSectionLabel:MCLoc(@"会话、收纳与存档", @"Session, Visibility & Saves")]];

    // Solid-dark persistent Steam Cloud status strip inside drawer (ZERO UIVisualEffectView/CABackdropLayer).
    UIView *hudCloudCard = [UIView new];
    hudCloudCard.accessibilityIdentifier = @"hud_steam_cloud_status_bar";
    hudCloudCard.backgroundColor = [UIColor colorWithRed:0.09 green:0.12 blue:0.17 alpha:0.96];
    hudCloudCard.layer.cornerRadius = 12;
    hudCloudCard.layer.borderWidth = 0.75;
    hudCloudCard.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
    hudCloudCard.hidden = YES;

    UILabel *hudCloudLbl = [UILabel new];
    hudCloudLbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    hudCloudLbl.textColor = [UIColor colorWithRed:0.74 green:0.90 blue:0.98 alpha:1.0];
    hudCloudLbl.numberOfLines = 2;
    hudCloudLbl.adjustsFontSizeToFitWidth = YES;
    hudCloudLbl.minimumScaleFactor = 0.72;
    hudCloudLbl.text = MCLoc(@"Steam 云存档：检查中...", @"Steam Cloud: Checking...");

    UIButton *hudCloudBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    hudCloudBtn.backgroundColor = [UIColor colorWithRed:0.16 green:0.38 blue:0.58 alpha:1.0];
    hudCloudBtn.layer.cornerRadius = 9;
    [hudCloudBtn.heightAnchor constraintEqualToConstant:30].active = YES;
    [hudCloudBtn.widthAnchor constraintEqualToConstant:92].active = YES;
    [hudCloudBtn setTitle:MCLoc(@"立即云同步", @"Sync Cloud") forState:UIControlStateNormal];
    [hudCloudBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    hudCloudBtn.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    [hudCloudBtn addTarget:self action:@selector(onTapHudSteamCloudSync) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *hudCloudRow = [[UIStackView alloc] initWithArrangedSubviews:@[hudCloudLbl, hudCloudBtn]];
    hudCloudRow.axis = UILayoutConstraintAxisHorizontal;
    hudCloudRow.alignment = UIStackViewAlignmentCenter;
    hudCloudRow.spacing = 8;
    hudCloudRow.translatesAutoresizingMaskIntoConstraints = NO;
    [hudCloudCard addSubview:hudCloudRow];
    [NSLayoutConstraint activateConstraints:@[
        [hudCloudRow.topAnchor constraintEqualToAnchor:hudCloudCard.topAnchor constant:8],
        [hudCloudRow.bottomAnchor constraintEqualToAnchor:hudCloudCard.bottomAnchor constant:-8],
        [hudCloudRow.leadingAnchor constraintEqualToAnchor:hudCloudCard.leadingAnchor constant:10],
        [hudCloudRow.trailingAnchor constraintEqualToAnchor:hudCloudCard.trailingAnchor constant:-10],
    ]];
    self.hudSteamCloudBar = hudCloudCard;
    self.hudSteamCloudLabel = hudCloudLbl;
    self.hudSteamCloudSyncBtn = hudCloudBtn;
    [tab3 addArrangedSubview:hudCloudCard];
    [self refreshHudSteamCloudBar];

    UIStackView *btnRow0 = [UIStackView new];
    btnRow0.axis = UILayoutConstraintAxisHorizontal;
    btnRow0.spacing = 10;
    btnRow0.distribution = UIStackViewDistributionFillEqually;

    UIButton *dockBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    dockBtn.backgroundColor = [UIColor colorWithRed:0.16 green:0.28 blue:0.40 alpha:1.0];
    dockBtn.layer.cornerRadius = 12;
    [dockBtn.heightAnchor constraintEqualToConstant:38].active = YES;
    [dockBtn setTitle:MCLoc(@"🧲 贴边半隐藏", @"🧲 Edge Dock") forState:UIControlStateNormal];
    [dockBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    dockBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [dockBtn addTarget:self action:@selector(onTapDockToEdge) forControlEvents:UIControlEventTouchUpInside];
    self.dockEdgeBtn = dockBtn;

    UIButton *hideHudBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    hideHudBtn.backgroundColor = [UIColor colorWithRed:0.20 green:0.26 blue:0.36 alpha:1.0];
    hideHudBtn.layer.cornerRadius = 12;
    [hideHudBtn.heightAnchor constraintEqualToConstant:38].active = YES;
    [hideHudBtn setTitle:MCLoc(@"👁 完全隐藏 HUD", @"👁 Hide HUD") forState:UIControlStateNormal];
    [hideHudBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    hideHudBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [hideHudBtn addTarget:self action:@selector(onTapHideHudCompletely) forControlEvents:UIControlEventTouchUpInside];
    self.hideHudBtn = hideHudBtn;

    [btnRow0 addArrangedSubview:dockBtn];
    [btnRow0 addArrangedSubview:hideHudBtn];
    [tab3 addArrangedSubview:btnRow0];

    UIStackView *btnRow1 = [UIStackView new];
    btnRow1.axis = UILayoutConstraintAxisHorizontal;
    btnRow1.spacing = 10;
    btnRow1.distribution = UIStackViewDistributionFillEqually;

    UIButton *snapBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    snapBtn.backgroundColor = [UIColor colorWithRed:0.14 green:0.32 blue:0.56 alpha:1.0];
    snapBtn.layer.cornerRadius = 12;
    [snapBtn.heightAnchor constraintEqualToConstant:38].active = YES;
    [snapBtn setTitle:MCLoc(@"立即同步存档", @"Quick Save Sync") forState:UIControlStateNormal];
    [snapBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    snapBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [snapBtn addTarget:self action:@selector(onTapSnapshot) forControlEvents:UIControlEventTouchUpInside];
    self.snapshotBtn = snapBtn;

    UIButton *doctorBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    doctorBtn.backgroundColor = [UIColor colorWithRed:0.13 green:0.36 blue:0.44 alpha:1.0];
    doctorBtn.layer.cornerRadius = 12;
    [doctorBtn.heightAnchor constraintEqualToConstant:38].active = YES;
    [doctorBtn setTitle:MCLoc(@"🛠 一键自检 (Doctor)", @"🛠 Diagnostics") forState:UIControlStateNormal];
    [doctorBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    doctorBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [doctorBtn addTarget:self action:@selector(onTapRuntimeDoctor) forControlEvents:UIControlEventTouchUpInside];
    self.doctorBtn = doctorBtn;

    [btnRow1 addArrangedSubview:snapBtn];
    [btnRow1 addArrangedSubview:doctorBtn];
    [tab3 addArrangedSubview:btnRow1];

    // Steam Workshop entry + active runtime mode badge (zero CABackdropLayer).
    UIButton *wsBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    wsBtn.backgroundColor = [UIColor colorWithRed:0.18 green:0.30 blue:0.46 alpha:1.0];
    wsBtn.layer.cornerRadius = 12;
    [wsBtn.heightAnchor constraintEqualToConstant:38].active = YES;
    [wsBtn setTitle:MCLoc(@"🧩 创意工坊 (Workshop)", @"🧩 Steam Workshop") forState:UIControlStateNormal];
    [wsBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    wsBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [wsBtn addTarget:self action:@selector(onTapOpenWorkshop) forControlEvents:UIControlEventTouchUpInside];
    self.workshopBtn = wsBtn;
    [tab3 addArrangedSubview:wsBtn];

    UILabel *modeBadge = [UILabel new];
    modeBadge.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightMedium];
    modeBadge.textColor = [UIColor colorWithRed:0.65 green:0.86 blue:0.95 alpha:0.92];
    MCSteamRuntimeMode rtMode = [[MCSteamOnlineHostManager shared] runtimeModeForGameId:self.gameId ?: @"default"];
    modeBadge.text = [NSString stringWithFormat:MCLoc(@"Steam 模式：%@", @"Steam Mode: %@"),
                      [[MCSteamOnlineHostManager shared] displayNameForMode:rtMode]];
    self.steamModeBadgeLabel = modeBadge;
    [tab3 addArrangedSubview:modeBadge];

    if (isX86) {
        UISegmentedControl *tierSeg = [[UISegmentedControl alloc] initWithItems:@[
            MCLoc(@"自动最优", @"Auto Optimal"),
            MCLoc(@"极速帧率", @"Max Speed"),
            MCLoc(@"严格兼容", @"Strict"),
        ]];
        tierSeg.accessibilityIdentifier = @"x86_perf_tier_seg";
        [tierSeg addTarget:self action:@selector(onX86PerfTierChanged:) forControlEvents:UIControlEventValueChanged];
        self.x86PerfTierSeg = tierSeg;
        [tab3 addArrangedSubview:[self rowLabeled:MCLoc(@"⚡ 转译性能档位 (重进生效)", @"⚡ Translation Tier (Restart)") control:tierSeg]];

        UILabel *profBadge = [UILabel new];
        profBadge.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular];
        profBadge.textColor = [UIColor colorWithRed:0.65 green:0.92 blue:0.86 alpha:0.95];
        profBadge.numberOfLines = 2;
        NSString *sum = [NSUserDefaults.standardUserDefaults stringForKey:@"MCX86ActiveProfileSummary"];
        profBadge.text = sum.length ? [NSString stringWithFormat:MCLoc(@"预设：%@", @"Profile: %@"), sum]
                                    : MCLoc(@"预设：自动匹配 (引擎/DRM 特征启发式)", @"Profile: Auto-matched");
        self.x86ProfileBadgeLabel = profBadge;
        [tab3 addArrangedSubview:profBadge];
    }

    UIButton *exitBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    exitBtn.backgroundColor = [UIColor colorWithRed:0.56 green:0.16 blue:0.18 alpha:1.0];
    exitBtn.layer.cornerRadius = 12;
    [exitBtn.heightAnchor constraintEqualToConstant:40].active = YES;
    [exitBtn setTitle:MCLoc(@"退出游戏", @"Exit Game") forState:UIControlStateNormal];
    [exitBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    exitBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    [exitBtn addTarget:self action:@selector(onTapCleanExit) forControlEvents:UIControlEventTouchUpInside];
    self.exitBtn = exitBtn;
    [tab3 addArrangedSubview:exitBtn];

    // Non-Bloodborne engines keep all legacy controls but expose them through the three
    // engine-specific tabs only. Sections are moved out of the scratch stacks in order.
    if (!isBB) {
        if (isX86) {
            /* The thermal guard is a session control, not part of the compact x86
               graphics card; put it at the top of the Performance & Session page so
               the entire FPS + MetalFX/RCAS/Auto-HDR group stays visible together. */
            [tab3 insertArrangedSubview:thermalRow atIndex:0];
        }
        if (isX86) {
            for (UIView *v in [tab1.arrangedSubviews copy]) {
                [tab1 removeArrangedSubview:v];
                [page0 addArrangedSubview:v];
            }
            for (UIView *v in [tab2.arrangedSubviews copy]) {
                [tab2 removeArrangedSubview:v];
                [page0 addArrangedSubview:v];
            }
            for (UIView *v in [tab0.arrangedSubviews copy]) {
                [tab0 removeArrangedSubview:v];
                [page1 addArrangedSubview:v];
            }
            for (UIView *v in [tab3.arrangedSubviews copy]) {
                [tab3 removeArrangedSubview:v];
                [page2 addArrangedSubview:v];
            }
        } else {
            for (UIView *v in [tab1.arrangedSubviews copy]) {
                [tab1 removeArrangedSubview:v];
                [page0 addArrangedSubview:v];
            }
            for (UIView *v in [tab0.arrangedSubviews copy]) {
                [tab0 removeArrangedSubview:v];
                [page1 addArrangedSubview:v];
            }
            for (UIView *v in [tab3.arrangedSubviews copy]) {
                [tab3 removeArrangedSubview:v];
                [page2 addArrangedSubview:v];
            }
            for (UIView *v in [tab2.arrangedSubviews copy]) {
                [tab2 removeArrangedSubview:v];
                [page2 addArrangedSubview:v];
            }
        }
    }

    NSMutableArray *t0Focus = [NSMutableArray arrayWithObjects:
        touchSeg, topKbdBtn, padPanelBtn, gpCtrlSw, gpModeSeg, hkSeg, hapModeSeg, hapStrSeg, ns2Sw, ns2SplitSeg, ns2MouseSw, ns2SwapSw, vpSeg, vpEditBtn, nil];
    if (isX86) {
        [t0Focus insertObject:showPillSw atIndex:3];
        [t0Focus insertObject:crosshairSw atIndex:4];
        [t0Focus addObject:vpAlphaBtn];
    }
    NSMutableArray *t1Focus = [NSMutableArray arrayWithObjects:fpsSeg, thSw, nil];
    if (!isX86) {
        [t1Focus addObjectsFromArray:@[recBtn, upSeg, fgSw, rcasSeg, tmpPassSw, hdrSeg, debSeg]];
    }
    NSArray *t2Focus = @[extSeg, openExtBtn, saSeg, htSw];
    NSArray *t3Focus = @[perfModeSeg, dockBtn, hideHudBtn, snapBtn, doctorBtn, exitBtn];
    NSArray *focus0 = nil, *focus1 = nil, *focus2 = nil;
    if (isBB) {
        NSMutableArray *b0 = [NSMutableArray array];
        for (id c in @[self.bbPresetSeg, self.bbResSeg, self.bbFpsSeg, self.bbFiSwitch, self.bbHdrSeg]) if (c) [b0 addObject:c];
        NSMutableArray *b1 = [NSMutableArray array];
        for (id c in @[self.bbTouchSwitch, self.bbAutoHideVPadSwitch, self.bbShowFpsSwitch, self.bbHapticsSeg]) if (c) [b1 addObject:c];
        NSMutableArray *b2 = [NSMutableArray array];
        if (self.bbLodSeg) [b2 addObject:self.bbLodSeg];
        [b2 addObjectsFromArray:self.bbFxSwitches ?: @[]];
        for (id c in @[self.bbLowPhysicsSwitch, self.bbCpuSeg]) if (c) [b2 addObject:c];
        focus0 = b0; focus1 = b1; focus2 = b2;
    } else if (isX86) {
        NSMutableArray *x86Focus0 = [NSMutableArray arrayWithObjects:fpsSeg, nil];
        for (id c in @[self.x86ResSeg, self.x86UpscaleSeg, self.x86FrameGenSwitch, self.x86RcasSeg, self.x86HdrSeg, extSeg, openExtBtn, saSeg, htSw]) {
            if (c) [x86Focus0 addObject:c];
        }
        focus0 = x86Focus0;
        focus1 = t0Focus;
        focus2 = [@[thSw] arrayByAddingObjectsFromArray:t3Focus];
    } else {
        focus0 = t1Focus;
        focus1 = t0Focus;
        focus2 = [t3Focus arrayByAddingObjectsFromArray:t2Focus];
    }
    self.tabFocusRows = isBB ? @[focus0, focus1, focus2] : @[focus0, focus1, focus2, @[]];
    self.focusableRows = focus0;
    self.activeHudTab = 0;
    [self switchToTabIndex:self.activeHudTab];

    if (isX86 || isBB) {
        MCX86VirtualPadView *xpad = [[MCX86VirtualPadView alloc] initWithFrame:self.view.bounds bloodborneLayout:isBB];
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
    bkbd.onRequestCJKInput = ^{
        [NSNotificationCenter.defaultCenter postNotificationName:MCGameKeyboardCJKPromptNotification object:nil];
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

    // Right-side floating drawer: width = MIN(372, screenWidth * 0.44), 10 pt margins.
    NSLayoutConstraint *panelWidthPref = [panel.widthAnchor constraintEqualToConstant:372.0];
    panelWidthPref.priority = 750;
    [NSLayoutConstraint activateConstraints:@[
        self.capsuleTrailingConstraint,
        self.capsuleTopConstraint,
        [capsule.heightAnchor constraintEqualToConstant:30],
        [capsule.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:12],

        self.edgeHandleTrailingConstraint,
        self.edgeHandleTopConstraint,
        [edgeHandle.widthAnchor constraintEqualToConstant:10],
        [edgeHandle.heightAnchor constraintEqualToConstant:48],

        [backdrop.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [backdrop.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [backdrop.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [backdrop.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [panel.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:10],
        [panel.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-10],
        [panel.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-10],
        [panel.widthAnchor constraintLessThanOrEqualToAnchor:self.view.widthAnchor multiplier:0.44],
        panelWidthPref,

        [fixedHeader.topAnchor constraintEqualToAnchor:panel.topAnchor constant:10],
        [fixedHeader.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:16],
        [fixedHeader.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-16],
        [panelScroll.topAnchor constraintEqualToAnchor:fixedHeader.bottomAnchor constant:8],
        [panelScroll.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor constant:-10],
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

    // Every segmented control / switch in the tree gets the same readable light-on-dark
    // styling and the top tab bar gets its translucent selection tint. Focus rings are cleared.
    MCHudStyleControlTree(self.view, self.hudTabSeg);
    if (isBB && self.bbProfileLoaded) {
        self.vpadDesiredByUser = (self.bbEditedProfile.touch_controls != 0);
    } else if ([self usesHostVirtualPad]) {
        self.vpadDesiredByUser = (self.x86VirtualPadView != nil && !self.x86VirtualPadView.hidden);
    } else {
        self.vpadDesiredByUser = ShimOverlayIsVirtualPadEnabled();
    }
    [self reloadControlsFromState];
    [self evaluateEffectiveVirtualPadVisibilityForReason:@"init" allowToast:NO];
    [self refreshOverlayVisibilityState];
    [self scheduleTouchPillIdleFade];
    [self restartPerfTimer];
}

- (void)applyBloodborneContext:(MCBloodborneHUDContext *)context {
    self.bbContext = context;
    if (!self.isViewLoaded) return;
    [self loadBloodborneProfileIfNeeded];
    if (self.x86VirtualPadView) {
        [self.x86VirtualPadView setPadOpacityValue:(CGFloat)self.bbEditedProfile.vpad_opacity persist:NO];
        [self.x86VirtualPadView setGlobalScaleValue:(CGFloat)self.bbEditedProfile.vpad_global_scale persist:NO];
        self.vpadDesiredByUser = (self.bbEditedProfile.touch_controls != 0);
        self.x86VirtualPadView.hidden = !self.vpadDesiredByUser;
        [self refreshVirtualPadIndicators:!self.x86VirtualPadView.hidden];
    }
    [self evaluateEffectiveVirtualPadVisibilityForReason:@"bb_context" allowToast:NO];
    [self reloadBloodborneControls];
    [self refreshVirtualPadIndicators:(self.x86VirtualPadView != nil && !self.x86VirtualPadView.hidden)];
}

- (void)updateBloodborneAudioRouteMaxChannels:(uint32_t)routeMaxCh {
    self.bbContext.audioRouteMaxChannels = routeMaxCh ?: 2u;
}

- (void)loadBloodborneProfileIfNeeded {
    if (!self.bbContext) return;
    BBMachBoxProfile loaded;
    BBMachBoxLoadProfile(self.bbContext.dataDir ?: @"", self.bbContext.highMemoryAvailable, &loaded);
    self.bbActiveProfile = loaded;
    self.bbEditedProfile = loaded;
    self.bbContext.profile = loaded;
    self.bbProfileLoaded = YES;
}

- (void)reloadBloodborneControls {
    if (!self.bbContext || !self.bbProfileLoaded) return;
    BBMachBoxProfile p = self.bbEditedProfile;
    if (self.bbFiSwitch) self.bbFiSwitch.on = (p.metalfx_fi != 0);
    if (self.bbFpsSeg) {
        if (p.fps_limit >= 1000) self.bbFpsSeg.selectedSegmentIndex = 3;
        else if (p.fps_limit >= 50) self.bbFpsSeg.selectedSegmentIndex = 2;
        else if (p.fps_limit >= 29) self.bbFpsSeg.selectedSegmentIndex = 1;
        else self.bbFpsSeg.selectedSegmentIndex = 0;
    }
    if (self.bbHdrSeg) self.bbHdrSeg.selectedSegmentIndex = (p.hdr_mode == BB_MACHBOX_HDR_OFF) ? 0 : 1;
    static const int kLodVals[] = {0, 1, 2, 3};
    NSInteger lodIdx = 1;
    for (NSInteger i = 0; i < 4; i++) {
        if (kLodVals[i] == p.model_lod) { lodIdx = i; break; }
    }
    if (self.bbLodSeg) self.bbLodSeg.selectedSegmentIndex = lodIdx;
    if (self.bbTouchSwitch) self.bbTouchSwitch.on = (p.touch_controls != 0);
    if (self.bbAutoHideVPadSwitch) self.bbAutoHideVPadSwitch.on = (p.auto_hide_vpad != 0);
    if (self.autoHideVPadSwitch) self.autoHideVPadSwitch.on = (p.auto_hide_vpad != 0);
    [self syncVirtualPadTuningControls];
    if (self.bbCpuSeg) self.bbCpuSeg.selectedSegmentIndex = (p.cpu_mode == BBProfileCpuModePureStatic) ? 1 : 0;
    if (self.bbAudioSeg) self.bbAudioSeg.selectedSegmentIndex = (p.audio_mode == BB_MACHBOX_AUDIO_STEREO) ? 0 : 1;
    if (self.bbSwapOxSwitch) self.bbSwapOxSwitch.on = (p.swap_ox != 0);
    if (self.bbHapticsSeg) {
        NSInteger hapIdx = (p.haptics_mode == BBHapticsModeOff) ? 0
            : ((p.haptics_mode == BBHapticsModeNative) ? 2
                : ((p.haptics_mode == BBHapticsModeAudio) ? 3 : 1));
        self.bbHapticsSeg.selectedSegmentIndex = hapIdx;
    }
    if (self.bbShowFpsSwitch) self.bbShowFpsSwitch.on = (p.show_fps_bar != 0);
    if (self.bbLowPhysicsSwitch) self.bbLowPhysicsSwitch.on = (p.low_physics != 0);
    if (self.bbResSeg) {
        NSInteger resIdx = UISegmentedControlNoSegment;
        switch (p.preset) {
            case BBProfilePresetCompat540: resIdx = UISegmentedControlNoSegment; break;
            case BBProfilePresetLow1080: resIdx = 0; break;
            case BBProfilePresetBal1080: resIdx = 1; break;
            case BBProfilePresetHigh1080: resIdx = 2; break;
            case BBProfilePresetNative1080: resIdx = 3; break;
            case BBProfilePresetRet1260: resIdx = 4; break;
        }
        self.bbResSeg.selectedSegmentIndex = resIdx;
    }
    if (self.bbPresetSeg) {
        NSInteger presetIdx = 0;
        if (p.preset == BBProfilePresetBal1080 && p.effects_mask == 892u) presetIdx = 2;
        else if (p.effects_mask == (BB_MACHBOX_FX_DYNAMIC_SHADOWS | BB_MACHBOX_FX_SHARPEN |
                                    BB_MACHBOX_FX_GAME_AA | BB_MACHBOX_FX_BLOOM | BB_MACHBOX_FX_SKIP_INTRO)) presetIdx = 1;
        self.bbPresetSeg.selectedSegmentIndex = presetIdx;
    }
    for (UISwitch *sw in self.bbFxSwitches) {
        sw.on = ((p.effects_mask & (uint32_t)sw.tag) != 0);
    }
    if (self.bbGameInfoLabel) self.bbGameInfoLabel.text = BBMachBoxGameInfoLine(self.bbContext.dataDir ?: @"") ?: @"Bloodborne";
    if (self.bbPadStatusLabel) {
        MCGamepadBus *gpb = [MCGamepadBus shared];
        NSString *padName = MCPrimaryPhysicalControllerName();
        if (self.vpadSuppressedByPhysicalController && padName.length) {
            self.bbPadStatusLabel.text = [NSString stringWithFormat:MCLoc(@"已连接 %@ · 虚拟按键已自动隐藏", @"Connected %@ · virtual pad auto-hidden"), padName];
        } else {
            NSString *summary = [gpb connectedControllersSummary] ?: @"";
            NSString *hw = [[MCControllerHaptics shared] activeHardwareSummary] ?: @"";
            if (hw.length) summary = summary.length ? [NSString stringWithFormat:@"%@ · %@", summary, hw] : hw;
            self.bbPadStatusLabel.text = summary.length ? summary : MCLoc(@"未连接外接手柄 · 使用屏幕虚拟手柄", @"No external controller · using on-screen pad");
        }
    }
    [self refreshBloodborneTelemetry];
}

- (void)saveBBProfile {
    if (!self.bbContext || self.selftestSuppressProfileDiskWrite) return;
    BBMachBoxProfile profile = self.bbEditedProfile;
    self.bbContext.profile = profile;
    BBMachBoxSaveProfile(self.bbContext.dataDir ?: @"", &profile);
}

- (void)pushBBLiveEffects {
    if (!self.bbContext) return;
    BBMachBoxProfile next = self.bbEditedProfile;
    next.effects_mask &= 0x7FFU;
    self.bbEditedProfile = next;
    [self saveBBProfile];
    uint32_t mask = next.effects_mask;
    MCBloodborneHUDContext *ctx = self.bbContext;
    if (ctx.setEffectsV5Fn) {
        bb_machbox_live_effects_v5_t fx;
        memset(&fx, 0, sizeof(fx));
        fx.struct_size = sizeof(fx);
        fx.chromatic_aberration = (mask & BB_MACHBOX_FX_CA) ? 1 : 0;
        fx.motion_blur = (mask & BB_MACHBOX_FX_MOTION_BLUR) ? 1 : 0;
        fx.dof = (mask & BB_MACHBOX_FX_DOF) ? 1 : 0;
        fx.ssao = (mask & BB_MACHBOX_FX_SSAO) ? 1 : 0;
        fx.dynamic_shadows = (mask & BB_MACHBOX_FX_DYNAMIC_SHADOWS) ? 1 : 0;
        fx.sharpen = (mask & BB_MACHBOX_FX_SHARPEN) ? 1 : 0;
        fx.game_aa = (mask & BB_MACHBOX_FX_GAME_AA) ? 1 : 0;
        fx.ssr = (mask & BB_MACHBOX_FX_SSR) ? 1 : 0;
        fx.bloom = (mask & BB_MACHBOX_FX_BLOOM) ? 1 : 0;
        fx.skip_intro = (mask & BB_MACHBOX_FX_SKIP_INTRO) ? 1 : 0;
        fx.model_lod = next.model_lod;
        fx.fps_limit = (next.fps_limit >= 1000) ? 0 : (next.fps_limit > 0 ? next.fps_limit : 30);
        ctx.setEffectsV5Fn(&fx);
    } else if (ctx.setEffectsFn) {
        struct bb_machbox_effects_config fx;
        memset(&fx, 0, sizeof(fx));
        fx.struct_size = sizeof(fx);
        fx.chromatic_aberration = (mask & BB_MACHBOX_FX_CA) ? 1 : 0;
        fx.motion_blur = (mask & BB_MACHBOX_FX_MOTION_BLUR) ? 1 : 0;
        fx.dof = (mask & BB_MACHBOX_FX_DOF) ? 1 : 0;
        fx.ssao = (mask & BB_MACHBOX_FX_SSAO) ? 1 : 0;
        fx.dynamic_shadows = (mask & BB_MACHBOX_FX_DYNAMIC_SHADOWS) ? 1 : 0;
        fx.sharpen = (mask & BB_MACHBOX_FX_SHARPEN) ? 1 : 0;
        ctx.setEffectsFn(&fx);
    }
    if (ctx.sendActionFn) {
        ctx.sendActionFn((mask & BB_MACHBOX_FX_FILM_GRAIN)
                         ? BB_MACHBOX_ACTION_FILM_GRAIN_ON
                         : BB_MACHBOX_ACTION_FILM_GRAIN_OFF);
    }
}

- (void)performBBRestart {
    [self saveBBProfile];
    if (self.bbContext.restartHandler) self.bbContext.restartHandler();
}

- (void)confirmBBRestart {
    if (!self.bbContext) return;
    UIAlertController *al = [UIAlertController alertControllerWithTitle:MCLoc(@"保存并热重启 Bloodborne？", @"Save & Restart Bloodborne?")
                                                                message:MCLoc(@"CPU/JIT 内存池与静态重编译调度需要冷启动初始化。当前这一局维持启动时模式，立即重进以应用已保存的预设。",
                                                                              @"The CPU/JIT pool and static recompilation schedule require a cold start. Restart now to apply the saved preset?")
                                                         preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [al addAction:[UIAlertAction actionWithTitle:MCLoc(@"稍后手动重进", @"Later") style:UIAlertActionStyleCancel handler:nil]];
    [al addAction:[UIAlertAction actionWithTitle:MCLoc(@"保存并立即热重启", @"Save & Restart Now") style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
        [weakSelf performBBRestart];
    }]];
    [self presentViewController:al animated:YES completion:nil];
}

- (void)refreshBloodborneTelemetry {
    MCBloodborneHUDContext *ctx = self.bbContext;
    if (!ctx || !self.bbStatusLabel) return;
    float curEDR = 1.0f, potEDR = 1.0f;
    BBMachBoxQueryScreenEDR(self.view.window.windowScene, &curEDR, &potEDR);
    if (ctx.setHdrFn && self.bbEditedProfile.hdr_mode != BB_MACHBOX_HDR_OFF) {
        ctx.setHdrFn(self.bbEditedProfile.hdr_mode, curEDR, potEDR);
    }
    bb_machbox_telemetry_v5_t t5;
    memset(&t5, 0, sizeof(t5));
    t5.struct_size = sizeof(t5);
    int rc5 = ctx.telemetryV5Fn ? ctx.telemetryV5Fn(&t5) : -1;
    struct bb_machbox_telemetry tel;
    memset(&tel, 0, sizeof(tel));
    tel.struct_size = sizeof(tel);
    int rc4 = (rc5 != 0 && ctx.telemetryFn) ? ctx.telemetryFn(&tel) : rc5;
    if (rc5 != 0 && rc4 != 0) {
        self.bbStatusLabel.text = MCLoc(@"FPS --  ·  ⚡ HYBRID JIT (--)  ·  --p→--p SDR",
                                        @"FPS --  ·  ⚡ HYBRID JIT (--)  ·  --p→--p SDR");
        return;
    }
    BOOL jitActive = (rc5 == 0) ? (t5.cpu_jit_active != 0) : (tel.cpu_jit_active != 0);
    uint32_t jitBlocks = (rc5 == 0) ? t5.jit_blocks : tel.jit_blocks;
    /* FI is a frame *presented* product: sim_fps can fall when interpolation is enabled while
       present_fps rises. The HUD must lead with the real presented cadence and only then show
       the native rate that fed it. */
    float simFps = (rc5 == 0) ? t5.sim_fps : tel.fps;
    float presentFps = (rc5 == 0) ? t5.present_fps : tel.fps;
    if (presentFps <= 0.5f) presentFps = simFps;
    BOOL fiOn = (rc5 == 0) && (t5.fi_active != 0);
    BOOL fiEncodedActive = (rc5 == 0) && (t5.fi_encoded_frames > 0);
    BOOL fiEffective = fiOn && fiEncodedActive && simFps > 1.0f && presentFps > simFps * 1.25f;
    self.bbLastSimFPS = simFps;
    self.bbLastPresentFPS = presentFps;
    self.bbLastFPS = presentFps;
    self.bbFiOn = fiOn;
    self.bbFiEffective = fiEffective;
    self.bbFiEncoded = (rc5 == 0) ? t5.fi_encoded_frames : 0;
    float temp = (rc5 == 0) ? t5.die_temp_c : tel.die_temp_c;
    uint32_t hdrActive = (rc5 == 0) ? t5.hdr_mode_active : tel.hdr_mode_active;
    self.bbLastTemp = temp;
    /* Report the runtime CPU/JIT mode, not the saved next-boot preset. A manual
     * CS_DEBUGGED launch can enter HYBRID JIT even when the preset says Pure Static.
     * In v0.7.0 M1 (BB_ZERO_JIT_BAKED=1), pure static runs full-speed Native AOT. */
    const char *envBakedHud = getenv("BB_ZERO_JIT_BAKED");
    const BOOL bakedAot = !(envBakedHud && envBakedHud[0] == '0' && envBakedHud[1] == '\0');
    NSString *cpuModeStr = jitActive
        ? [NSString stringWithFormat:MCLoc(@"⚡ HYBRID JIT (%u)", @"⚡ HYBRID JIT (%u)"), jitBlocks]
        : (bakedAot ? MCLoc(@"⚡ 纯原生 AOT", @"⚡ NATIVE AOT")
                    : MCLoc(@"🛡 PURE STATIC", @"🛡 PURE STATIC"));
    NSString *fiCpuModeStr = jitActive ? @"⚡ JIT" : (bakedAot ? @"⚡ AOT" : @"🛡 STATIC");
    self.bbCompactMode = jitActive ? @"JIT" : (bakedAot ? @"AOT" : @"STATIC");
    self.bbJitBlocks = jitBlocks;
    uint32_t rh = self.bbEditedProfile.render_height ?: 360u;
    uint32_t oh = self.bbEditedProfile.output_height ?: 1080u;
    NSString *hdrSuffix = (hdrActive > 0u) ? @"HDR" : @"SDR";
    NSString *status = nil;
    if (fiEffective) {
        NSString *fmt = MCLoc(@"FPS %.1f (原生 %.1f ×2)  ·  %@  ·  %up→%up %@",
                              @"FPS %.1f (native %.1f ×2) · %@ · %up→%up %@");
        status = [NSString stringWithFormat:fmt, presentFps, simFps, fiCpuModeStr, rh, oh, hdrSuffix];
    } else if (fiOn) {
        NSString *fmt = MCLoc(@"FPS %.1f (2× 待机)  ·  %@  ·  %up→%up %@",
                              @"FPS %.1f (2× standby) · %@ · %up→%up %@");
        status = [NSString stringWithFormat:fmt, presentFps, fiCpuModeStr, rh, oh, hdrSuffix];
    } else {
        status = [NSString stringWithFormat:@"FPS %.1f  ·  %@  ·  %up→%up %@",
                  presentFps, cpuModeStr, rh, oh, hdrSuffix];
    }
    if (![self.bbStatusLabel.text isEqualToString:status]) self.bbStatusLabel.text = status;
    [self updateThermalPillWithCelsius:(temp > 0.1f ? temp : -1.0f)];
}

- (void)updateThermalPillWithCelsius:(float)celsius {
    MachBoxThermalLevel lvl = MCThermalGuard.shared.currentThermalLevel;
    NSString *state = MCLoc(@"正常", @"OK");
    UIColor *color = [UIColor colorWithRed:0.19 green:0.82 blue:0.35 alpha:1.0];
    if (lvl == MB_THERMAL_FAIR) {
        state = MCLoc(@"偏高", @"Warm");
        color = [UIColor colorWithRed:1.0 green:0.84 blue:0.04 alpha:1.0]; /* #FFD60A */
    } else if (lvl == MB_THERMAL_SERIOUS) {
        state = MCLoc(@"过热", @"Hot");
        color = [UIColor colorWithRed:1.0 green:0.62 blue:0.04 alpha:1.0]; /* #FF9F0A */
    } else if (lvl >= MB_THERMAL_CRITICAL) {
        state = MCLoc(@"危急", @"Critical");
        color = [UIColor systemRedColor];
    }
    NSString *text = (celsius > 0.1f)
        ? [NSString stringWithFormat:@"%.0f°C %@", celsius, state]
        : [NSString stringWithFormat:@"%@ %@", state, MCLoc(@"状态", @"State")];
    self.thermalBadge.text = text;
    self.thermalPillDotView.backgroundColor = color;
    self.thermalDotView.backgroundColor = color;
}

- (void)buildBloodbornePageInto:(UIStackView *)page {
    /* Tab 0 画质与帧率: one-tap presets, resolution, frame cap, MetalFX 2x FI, colour space. */
    UISegmentedControl *preset = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"高帧优先", @"High FPS"), MCLoc(@"均衡", @"Balanced"), MCLoc(@"高画质", @"High Quality"),
    ]];
    preset.accessibilityIdentifier = @"bb_hud_preset";
    [preset addTarget:self action:@selector(onBBPresetChanged:) forControlEvents:UIControlEventValueChanged];
    self.bbPresetSeg = preset;
    [page addArrangedSubview:MCHudMakeSectionCard(MCLoc(@"一键画质预设", @"One-Tap Quality Preset"),
                                                  @[[self rowLabeled:MCLoc(@"性能 ↔ 画质", @"Performance ↔ Quality") control:preset]])];

    UISegmentedControl *res = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"360p", @"360p"), MCLoc(@"540p", @"540p"),
        MCLoc(@"720p", @"720p"), MCLoc(@"1080p", @"1080p"),
        MCLoc(@"视网膜", @"Retina"),
    ]];
    res.apportionsSegmentWidthsByContent = YES;
    UIFont *resFont = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
    [res setTitleTextAttributes:@{
        NSFontAttributeName: resFont,
        NSForegroundColorAttributeName: [UIColor colorWithWhite:0.90 alpha:1.0],
    } forState:UIControlStateNormal];
    [res setTitleTextAttributes:@{
        NSFontAttributeName: resFont,
        NSForegroundColorAttributeName: UIColor.blackColor,
    } forState:UIControlStateSelected];
    res.accessibilityIdentifier = @"bb_hud_resolution";
    [res addTarget:self action:@selector(onBBResChanged:) forControlEvents:UIControlEventValueChanged];
    self.bbResSeg = res;
    [page addArrangedSubview:MCHudMakeSectionCard(MCLoc(@"超分档位（重进生效）", @"Upscale Tier (restart to apply)"),
                                                  @[res])];

    /* ProMotion-friendly integer divisors: 24 (120/5), 30, 60 and unlimited. All run on the
       engine's uncap + Fake Flip pacer; the cap only sets the pacer's earliest-frame target. */
    UISegmentedControl *fps = [[UISegmentedControl alloc] initWithItems:@[@"24", @"30", @"60", MCLoc(@"无限制", @"Unlimited")]];
    self.bbFpsSeg = fps;
    [fps addTarget:self action:@selector(onBBFpsChanged:) forControlEvents:UIControlEventValueChanged];
    UISwitch *fi = [UISwitch new];
    self.bbFiSwitch = fi;
    fi.accessibilityIdentifier = @"bb_hud_frame_interp";
    [fi addTarget:self action:@selector(onBBFiChanged:) forControlEvents:UIControlEventValueChanged];
    [page addArrangedSubview:MCHudMakeSectionCard(MCLoc(@"帧率与插帧", @"Frame Rate & Interpolation"),
        @[[self rowLabeled:MCLoc(@"帧率上限", @"Frame Rate Limit") control:fps],
          [self rowLabeled:MCLoc(@"MetalFX 2× 智能插帧", @"MetalFX 2× Smart Interpolation") control:fi]])];

    UISegmentedControl *hdrSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"SDR 推荐", @"SDR (Recommended)"),
        MCLoc(@"Auto-HDR (10-bit EDR)", @"Auto-HDR (10-bit EDR)"),
    ]];
    self.bbHdrSeg = hdrSeg;
    [hdrSeg addTarget:self action:@selector(onBBHdrChanged:) forControlEvents:UIControlEventValueChanged];
    UILabel *hdrNote = [UILabel new];
    hdrNote.text = MCLoc(@"Auto-HDR 使用 32-bit BGR10_XR 10-bit EDR 输出，与 SDR 同带宽；高温时引擎自动回退。",
                          @"Auto-HDR uses 32-bit BGR10_XR 10-bit EDR output at SDR bandwidth; the engine falls back automatically when hot.");
    hdrNote.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightRegular];
    hdrNote.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    hdrNote.numberOfLines = 0;
    [page addArrangedSubview:MCHudMakeSectionCard(MCLoc(@"色彩空间", @"Colour Space"), @[hdrSeg, hdrNote])];
}

- (void)buildBloodborneControlsPageInto:(UIStackView *)page {
    /* Tab 1 操控与触感: virtual pad, capsule persistence, controller summary, haptics. */
    UISwitch *touch = [UISwitch new];
    self.bbTouchSwitch = touch;
    [touch addTarget:self action:@selector(onBBTouchChanged:) forControlEvents:UIControlEventValueChanged];
    UISwitch *autoHide = [UISwitch new];
    self.bbAutoHideVPadSwitch = autoHide;
    autoHide.accessibilityIdentifier = @"bb_hud_auto_hide_vpad";
    autoHide.on = self.bbProfileLoaded ? (self.bbEditedProfile.auto_hide_vpad != 0) : MCAutoHideVirtualPadEnabled();
    [autoHide addTarget:self action:@selector(onBBAutoHideVPadChanged:) forControlEvents:UIControlEventValueChanged];
    UISwitch *showFps = [UISwitch new];
    self.bbShowFpsSwitch = showFps;
    showFps.accessibilityIdentifier = @"bb_hud_show_fps";
    [showFps addTarget:self action:@selector(onBBShowFpsChanged:) forControlEvents:UIControlEventValueChanged];
    [page addArrangedSubview:MCHudMakeSectionCard(MCLoc(@"屏幕与胶囊", @"Screen & Capsule"),
        @[[self rowLabeled:MCLoc(@"屏幕虚拟手柄", @"On-Screen Virtual Pad") control:touch],
          [self rowLabeled:MCLoc(@"连上手柄自动隐藏", @"Auto-Hide When Controller Connected") control:autoHide],
          [self rowLabeled:MCLoc(@"顶部帧率胶囊常驻", @"Keep Top FPS Capsule") control:showFps]])];
    [page addArrangedSubview:[self buildVirtualPadTuningCardForBloodborne:YES]];

    UILabel *padStatus = [UILabel new];
    padStatus.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightRegular];
    padStatus.textColor = [UIColor colorWithWhite:1.0 alpha:0.62];
    padStatus.numberOfLines = 0;
    padStatus.text = MCLoc(@"外接手柄：检测中…", @"External controller: detecting…");
    self.bbPadStatusLabel = padStatus;
    [page addArrangedSubview:MCHudMakeSectionCard(MCLoc(@"当前外接手柄", @"Connected Controller"), @[padStatus])];

    UISegmentedControl *hap = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"关", @"Off"), MCLoc(@"自动", @"Auto"), MCLoc(@"原生", @"Native"), MCLoc(@"音频", @"Audio"),
    ]];
    self.bbHapticsSeg = hap;
    [hap addTarget:self action:@selector(onBBHapticsChanged:) forControlEvents:UIControlEventValueChanged];

    UILabel *hapNote = [UILabel new];
    hapNote.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightRegular];
    hapNote.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    hapNote.numberOfLines = 0;
    hapNote.text = MCLoc(@"无马达手柄自动回退机身 Taptic Engine。", @"Controllers without motors fall back to the device Taptic Engine.");
    self.bbHapticsNoteLabel = hapNote;

    UIStackView *hapTests = [[UIStackView alloc] initWithArrangedSubviews:@[
        MCBBHudActionButton(MCLoc(@"轻震", @"Light"), [UIColor colorWithRed:0.16 green:0.34 blue:0.50 alpha:1.0]),
        MCBBHudActionButton(MCLoc(@"重震", @"Heavy"), [UIColor colorWithRed:0.22 green:0.30 blue:0.52 alpha:1.0]),
        MCBBHudActionButton(MCLoc(@"音频脉冲", @"Audio Pulse"), [UIColor colorWithRed:0.30 green:0.24 blue:0.50 alpha:1.0]),
    ]];
    hapTests.axis = UILayoutConstraintAxisHorizontal;
    hapTests.spacing = 8;
    hapTests.distribution = UIStackViewDistributionFillEqually;
    [(UIButton *)hapTests.arrangedSubviews[0] addTarget:self action:@selector(onBBHapticLight) forControlEvents:UIControlEventTouchUpInside];
    [(UIButton *)hapTests.arrangedSubviews[1] addTarget:self action:@selector(onBBHapticHeavy) forControlEvents:UIControlEventTouchUpInside];
    [(UIButton *)hapTests.arrangedSubviews[2] addTarget:self action:@selector(onBBHapticAudio) forControlEvents:UIControlEventTouchUpInside];

    [page addArrangedSubview:MCHudMakeSectionCard(MCLoc(@"震动", @"Haptics"), @[hap, hapNote, hapTests])];
}

- (void)buildBloodborneSystemPageInto:(UIStackView *)page {
    /* Tab 2 系统与特效: live effect switches, LOD, CPU preset, restart, back to library. */
    self.bbFxSwitches = [NSMutableArray array];
    UISegmentedControl *lod = [[UISegmentedControl alloc] initWithItems:@[@"0", @"1", @"2", @"3"]];
    self.bbLodSeg = lod;
    [lod addTarget:self action:@selector(onBBLodChanged:) forControlEvents:UIControlEventValueChanged];

    NSMutableArray<UIView *> *detailRows = [NSMutableArray array];
    [detailRows addObject:[self rowLabeled:MCLoc(@"模型细节 LOD", @"Model Detail LOD") control:lod]];
    NSArray<NSDictionary *> *fxRows = @[
        @{@"bit": @(BB_MACHBOX_FX_DYNAMIC_SHADOWS), @"name": MCLoc(@"动态阴影", @"Dynamic Shadows")},
        @{@"bit": @(BB_MACHBOX_FX_SSAO), @"name": MCLoc(@"SSAO", @"SSAO")},
        @{@"bit": @(BB_MACHBOX_FX_DOF), @"name": MCLoc(@"景深", @"Depth of Field")},
        @{@"bit": @(BB_MACHBOX_FX_BLOOM), @"name": MCLoc(@"泛光", @"Bloom")},
        @{@"bit": @(BB_MACHBOX_FX_GAME_AA), @"name": MCLoc(@"游戏AA", @"Game AA")},
        @{@"bit": @(BB_MACHBOX_FX_CA), @"name": MCLoc(@"色差", @"Chromatic Aberration")},
        @{@"bit": @(BB_MACHBOX_FX_MOTION_BLUR), @"name": MCLoc(@"动态模糊", @"Motion Blur")},
        @{@"bit": @(BB_MACHBOX_FX_FILM_GRAIN), @"name": MCLoc(@"胶片颗粒", @"Film Grain")},
    ];
    for (NSDictionary *fx in fxRows) {
        UISwitch *sw = [UISwitch new];
        sw.tag = [fx[@"bit"] integerValue];
        sw.accessibilityIdentifier = [NSString stringWithFormat:@"bb_hud_fx_%ld", (long)sw.tag];
        [sw addTarget:self action:@selector(onBBEffectToggled:) forControlEvents:UIControlEventValueChanged];
        [self.bbFxSwitches addObject:sw];
        [detailRows addObject:[self rowLabeled:fx[@"name"] control:sw]];
    }
    UISwitch *lowPhysics = [UISwitch new];
    self.bbLowPhysicsSwitch = lowPhysics;
    lowPhysics.accessibilityIdentifier = @"bb_hud_low_physics";
    [lowPhysics addTarget:self action:@selector(onBBLowPhysicsChanged:) forControlEvents:UIControlEventValueChanged];
    [detailRows addObject:[self rowLabeled:MCLoc(@"物理减负（重进生效）", @"Lower Physics (restart)") control:lowPhysics]];
    [page addArrangedSubview:MCHudMakeSectionCard(MCLoc(@"画面细节与减负", @"Detail & Relief"), detailRows)];

    UISegmentedControl *cpu = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"自动混合 JIT", @"Auto Hybrid JIT"), MCLoc(@"纯静态", @"Pure Static"),
    ]];
    self.bbCpuSeg = cpu;
    [cpu addTarget:self action:@selector(onBBCpuModeChanged:) forControlEvents:UIControlEventValueChanged];
    UISwitch *fi = self.bbFiSwitch;
    UILabel *info = [UILabel new];
    info.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightMedium];
    info.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    info.numberOfLines = 0;
    info.text = self.bbContext ? (BBMachBoxGameInfoLine(self.bbContext.dataDir ?: @"") ?: @"Bloodborne") : @"Bloodborne";
    self.bbGameInfoLabel = info;
    UIButton *restart = MCBBHudActionButton(MCLoc(@"保存并热重启", @"Save & Restart"), [UIColor colorWithRed:0.20 green:0.32 blue:0.48 alpha:1.0]);
    [restart addTarget:self action:@selector(confirmBBRestart) forControlEvents:UIControlEventTouchUpInside];
    UIButton *share = MCBBHudActionButton(MCLoc(@"备份并分享血源存档", @"Backup & Share Saves"), [UIColor colorWithWhite:1.0 alpha:0.08]);
    self.bbShareButton = share;
    [share addTarget:self action:@selector(onBBShareSaves) forControlEvents:UIControlEventTouchUpInside];
    [page addArrangedSubview:MCHudMakeSectionCard(MCLoc(@"引擎与会话", @"Engine & Session"),
        @[[self rowLabeled:MCLoc(@"下次启动 CPU 策略", @"Next-Boot CPU Strategy") control:cpu], info, restart, share])];

    UIButton *back = [UIButton buttonWithType:UIButtonTypeSystem];
    back.backgroundColor = [UIColor colorWithRed:255.0 / 255.0 green:69.0 / 255.0 blue:58.0 / 255.0 alpha:0.18];
    back.layer.cornerRadius = 12.0;
    back.layer.cornerCurve = kCACornerCurveContinuous;
    [back.heightAnchor constraintEqualToConstant:40.0].active = YES;
    [back setTitle:MCLoc(@"返回游戏库", @"Back to Library") forState:UIControlStateNormal];
    [back setTitleColor:[UIColor colorWithRed:1.0 green:0.41 blue:0.38 alpha:1.0] forState:UIControlStateNormal];
    back.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    [back addTarget:self action:@selector(onBBBackToLibrary) forControlEvents:UIControlEventTouchUpInside];
    [page addArrangedSubview:back];
    (void)fi;
}

- (void)onBBFiChanged:(UISwitch *)sw {
    BBMachBoxProfile next = self.bbEditedProfile;
    next.metalfx_fi = sw.isOn ? 1 : 0;
    BBMachBoxProfile active = self.bbActiveProfile;
    active.metalfx_fi = next.metalfx_fi;
    self.bbEditedProfile = next;
    self.bbActiveProfile = active;
    [self saveBBProfile];
    if (self.bbContext.setMetalFxFiFn) self.bbContext.setMetalFxFiFn(next.metalfx_fi);
    [self pushBBLiveEffects];
    [self reloadBloodborneControls];
}

- (void)onBBPresetChanged:(UISegmentedControl *)seg {
    BBMachBoxProfile next = self.bbEditedProfile;
    BBMachBoxProfile before = next;
    BOOL lowPhysics = (next.effects_mask & BB_MACHBOX_FX_SKIP_INTRO) != 0; /* keep boot-only bit */
    (void)lowPhysics;
    switch (seg.selectedSegmentIndex) {
        case 0: /* high FPS: only bloom/sharpen/skip intro; keep full LOD 0 so the hunter's hat survives */
            next.preset = BBProfilePresetLow1080;
            next.effects_mask = BB_MACHBOX_FX_BLOOM | BB_MACHBOX_FX_SHARPEN | BB_MACHBOX_FX_SKIP_INTRO;
            next.model_lod = 0;
            break;
        case 1: /* balanced: shadows + AA + bloom + sharpen */
            next.preset = BBProfilePresetLow1080;
            next.effects_mask = BB_MACHBOX_FX_DYNAMIC_SHADOWS | BB_MACHBOX_FX_SHARPEN |
                                BB_MACHBOX_FX_GAME_AA | BB_MACHBOX_FX_BLOOM | BB_MACHBOX_FX_SKIP_INTRO;
            next.model_lod = 0;
            break;
        default: /* high quality: 960x540 -> 1080p, full 892 mask */
            next.preset = BBProfilePresetBal1080;
            next.effects_mask = 892u;
            next.model_lod = 0;
            break;
    }
    BBMachBoxComputeDimensions(next.preset, next.aspect_mode, &next.render_width, &next.render_height,
                               &next.output_width, &next.output_height);
    BOOL needRestart = (before.preset != next.preset) ||
                       (before.render_width != next.render_width) ||
                       (before.render_height != next.render_height);
    self.bbEditedProfile = next;
    BBMachBoxProfile active = self.bbActiveProfile;
    active.effects_mask = next.effects_mask;
    active.model_lod = next.model_lod;
    self.bbActiveProfile = active;
    [self saveBBProfile];
    [self pushBBLiveEffects];
    [self reloadBloodborneControls];
    if (needRestart) [self confirmBBRestart];
}

- (void)onBBResChanged:(UISegmentedControl *)seg {
    static const BBProfilePreset presets[5] = {
        BBProfilePresetLow1080,
        BBProfilePresetBal1080,
        BBProfilePresetHigh1080,
        BBProfilePresetNative1080,
        BBProfilePresetRet1260,
    };
    NSInteger idx = MAX(0, MIN(4, seg.selectedSegmentIndex));
    BBMachBoxProfile next = self.bbEditedProfile;
    BBMachBoxProfile before = next;
    next.preset = presets[idx];
    BBMachBoxComputeDimensions(next.preset, next.aspect_mode, &next.render_width, &next.render_height,
                               &next.output_width, &next.output_height);
    self.bbEditedProfile = next;
    [self saveBBProfile];
    BOOL needRestart = (before.preset != next.preset) ||
                       (before.render_width != next.render_width) ||
                       (before.render_height != next.render_height);
    [self reloadBloodborneControls];
    if (needRestart) [self confirmBBRestart];
}

- (void)onBBShowFpsChanged:(UISwitch *)sw {
    BBMachBoxProfile next = self.bbEditedProfile;
    next.show_fps_bar = sw.isOn ? 1 : 0;
    self.bbEditedProfile = next;
    [self saveBBProfile];
    [self refreshOverlayVisibilityState];
    [self scheduleTouchPillIdleFade];
}

- (void)onBBAutoHideVPadChanged:(UISwitch *)sw {
    BOOL on = sw.isOn;
    BBMachBoxProfile next = self.bbEditedProfile;
    next.auto_hide_vpad = on ? 1 : 0;
    self.bbEditedProfile = next;
    BBMachBoxProfile active = self.bbActiveProfile;
    active.auto_hide_vpad = next.auto_hide_vpad;
    self.bbActiveProfile = active;
    if (self.autoHideVPadSwitch) self.autoHideVPadSwitch.on = on;
    [self saveBBProfile];
    if (on) self.vpadManualOverrideWhileControllerConnected = NO;
    [self evaluateEffectiveVirtualPadVisibilityForReason:@"bb_auto_hide_toggle" allowToast:YES];
}

- (void)onAutoHideVPadChanged:(UISwitch *)sw {
    BOOL on = sw.isOn;
    MCSetAutoHideVirtualPadEnabled(on);
    if (self.isBloodborneEngine && self.bbProfileLoaded) {
        BBMachBoxProfile next = self.bbEditedProfile;
        next.auto_hide_vpad = on ? 1 : 0;
        self.bbEditedProfile = next;
        BBMachBoxProfile active = self.bbActiveProfile;
        active.auto_hide_vpad = next.auto_hide_vpad;
        self.bbActiveProfile = active;
        if (self.bbAutoHideVPadSwitch) self.bbAutoHideVPadSwitch.on = on;
        [self saveBBProfile];
    }
    if (on) self.vpadManualOverrideWhileControllerConnected = NO;
    [self evaluateEffectiveVirtualPadVisibilityForReason:@"auto_hide_toggle" allowToast:YES];
}

- (void)onBBLowPhysicsChanged:(UISwitch *)sw {
    BBMachBoxProfile next = self.bbEditedProfile;
    next.low_physics = sw.isOn ? 1 : 0;
    self.bbEditedProfile = next;
    [self saveBBProfile];
    [self showToast:MCLoc(@"物理减负已保存，重进 Bloodborne 后生效", @"Lower physics saved; restart Bloodborne to apply")
           duration:1.8];
}

- (void)onBBHapticLight {
    [[MCControllerHaptics shared] playLeftMotorTestPulse];
}

- (void)onBBHapticHeavy {
    [[MCControllerHaptics shared] playDualVisceralTestPulse];
}

- (void)onBBHapticAudio {
    [[MCControllerHaptics shared] submitAudioImpulseLow:0.85f high:0.65f];
}

- (void)onBBFpsChanged:(UISegmentedControl *)seg {
    static const int caps[] = {24, 30, 60, 1000};
    NSInteger idx = MAX(0, MIN(3, seg.selectedSegmentIndex));
    int lim = caps[idx];
    BBMachBoxProfile next = self.bbEditedProfile;
    next.fps_limit = lim;
    BBMachBoxProfile active = self.bbActiveProfile;
    active.fps_limit = lim;
    self.bbEditedProfile = next;
    self.bbActiveProfile = active;
    [self saveBBProfile];
    [self pushBBLiveEffects];
    [self reloadBloodborneControls];
}

- (void)onBBHdrChanged:(UISegmentedControl *)seg {
    BBMachBoxProfile next = self.bbEditedProfile;
    if (seg.selectedSegmentIndex == 0) {
        next.hdr_mode = BB_MACHBOX_HDR_OFF;
    } else {
        next.hdr_mode = (next.hdr_mode != BB_MACHBOX_HDR_OFF) ? next.hdr_mode : BB_MACHBOX_HDR_PUMBO;
    }
    self.bbEditedProfile = next;
    BBMachBoxProfile active = self.bbActiveProfile;
    active.hdr_mode = next.hdr_mode;
    self.bbActiveProfile = active;
    [self saveBBProfile];
    if (self.bbContext.setHdrFn) {
        float curEDR = 1.0f, potEDR = 1.0f;
        BBMachBoxQueryScreenEDR(self.view.window.windowScene, &curEDR, &potEDR);
        self.bbContext.setHdrFn(next.hdr_mode, curEDR, potEDR);
    }
    [self reloadBloodborneControls];
}

- (void)onBBEffectToggled:(UISwitch *)sw {
    uint32_t mask = self.bbEditedProfile.effects_mask;
    uint32_t bit = (uint32_t)sw.tag;
    if (sw.isOn) mask |= bit;
    else mask &= ~bit;
    BBMachBoxProfile next = self.bbEditedProfile;
    next.effects_mask = mask & 0x7FFU;
    self.bbEditedProfile = next;
    BBMachBoxProfile active = self.bbActiveProfile;
    active.effects_mask = next.effects_mask;
    self.bbActiveProfile = active;
    [self pushBBLiveEffects];
    [self reloadBloodborneControls];
}

- (void)onBBLodChanged:(UISegmentedControl *)seg {
    static const int kLodVals[] = {0, 1, 2, 3};
    NSInteger idx = MAX(0, MIN(3, seg.selectedSegmentIndex));
    BBMachBoxProfile next = self.bbEditedProfile;
    next.model_lod = kLodVals[idx];
    self.bbEditedProfile = next;
    BBMachBoxProfile active = self.bbActiveProfile;
    active.model_lod = kLodVals[idx];
    self.bbActiveProfile = active;
    [self pushBBLiveEffects];
}

- (void)onBBTouchChanged:(UISwitch *)sw {
    // The host owns all input now: this switch controls the UIKit virtual pad, not the
    // old ImGui touch overlay (which is compiled out in host-owned mode).
    BOOL wantOn = sw.isOn;
    self.vpadDesiredByUser = wantOn;
    if (wantOn && MCHasPhysicalControllerConnected()) {
        self.vpadManualOverrideWhileControllerConnected = YES;
        self.vpadSuppressedByPhysicalController = NO;
    } else if (!wantOn) {
        self.vpadManualOverrideWhileControllerConnected = NO;
        self.vpadSuppressedByPhysicalController = NO;
    }
    BBMachBoxProfile next = self.bbEditedProfile;
    next.touch_controls = wantOn ? 1 : 0;
    self.bbEditedProfile = next;
    BBMachBoxProfile active = self.bbActiveProfile;
    active.touch_controls = next.touch_controls;
    self.bbActiveProfile = active;
    [self saveBBProfile];
    if (self.x86VirtualPadView) {
        if (!wantOn) {
            self.virtualPadWasVisibleBeforePanel = NO;
            self.x86VirtualPadView.previewOnly = NO;
            self.x86VirtualPadView.editingLayout = NO;
            // setHidden:YES publishes an explicit neutral connected pad, then disconnects it.
            self.x86VirtualPadView.hidden = YES;
        } else {
            self.virtualPadWasVisibleBeforePanel = YES;
            self.x86VirtualPadView.previewOnly = NO;
            self.x86VirtualPadView.hidden = NO;
            [self.x86VirtualPadView reloadLabelsForLayout:@"ps"];
        }
        [self refreshVirtualPadIndicators:wantOn];
    }
    [self updatePassthroughWindowIdleVisibility];
}

- (void)onBBCpuModeChanged:(UISegmentedControl *)seg {
    BBMachBoxProfile next = self.bbEditedProfile;
    /* The drawer exposes the two measured modes: Auto Hybrid JIT (index 0) and Pure Static
       (index 1). The legacy three-way Force JIT value is still understood by the loader. */
    next.cpu_mode = (seg.selectedSegmentIndex == 1) ? BBProfileCpuModePureStatic : BBProfileCpuModeAutoJIT;
    self.bbEditedProfile = next;
    [self saveBBProfile];
    [self confirmBBRestart];
}

- (void)onBBAudioChanged:(UISegmentedControl *)seg {
    uint32_t mode = (seg.selectedSegmentIndex == 0) ? BB_MACHBOX_AUDIO_STEREO : BB_MACHBOX_AUDIO_SPATIAL_7_1;
    BBMachBoxProfile next = self.bbEditedProfile;
    next.audio_mode = mode;
    self.bbEditedProfile = next;
    BBMachBoxProfile active = self.bbActiveProfile;
    active.audio_mode = mode;
    self.bbActiveProfile = active;
    [self saveBBProfile];
    if (self.bbContext.audioModeChangedHandler) self.bbContext.audioModeChangedHandler(mode);
    if (self.bbContext.setAudioModeFn) self.bbContext.setAudioModeFn(mode, self.bbContext.audioRouteMaxChannels ?: 2u);
}

- (void)onBBSwapOxChanged:(UISwitch *)sw {
    BBMachBoxProfile next = self.bbEditedProfile;
    next.swap_ox = sw.isOn ? 1 : 0;
    self.bbEditedProfile = next;
    BBMachBoxProfile active = self.bbActiveProfile;
    active.swap_ox = next.swap_ox;
    self.bbActiveProfile = active;
    [self saveBBProfile];
    if (self.bbContext.setSwapOxFn) self.bbContext.setSwapOxFn(next.swap_ox);
}

- (void)onBBHapticsChanged:(UISegmentedControl *)seg {
    /* Segment order is 关 | 自动 | 原生 | 音频; the engine enum is Auto=0, Native=1, Audio=2, Off=3. */
    NSInteger idx = MAX(0, MIN(3, seg.selectedSegmentIndex));
    uint32_t mode = (idx == 0) ? (uint32_t)BBHapticsModeOff
        : ((idx == 1) ? (uint32_t)BBHapticsModeAuto
            : ((idx == 2) ? (uint32_t)BBHapticsModeNative : (uint32_t)BBHapticsModeAudio));
    BBMachBoxProfile next = self.bbEditedProfile;
    next.haptics_mode = mode;
    next.haptics_enabled = (mode != BBHapticsModeOff) ? 1 : 0;
    self.bbEditedProfile = next;
    BBMachBoxProfile active = self.bbActiveProfile;
    active.haptics_mode = mode;
    active.haptics_enabled = next.haptics_enabled;
    self.bbActiveProfile = active;
    [self saveBBProfile];
    [[BBHapticsManager shared] setHapticsMode:(BBHapticsMode)mode];
    if (self.bbEditedProfile.haptics_enabled) [[BBHapticsManager shared] playTestPulse];
    if (self.bbContext.hapticsToggledHandler) self.bbContext.hapticsToggledHandler(self.bbEditedProfile.haptics_enabled != 0);
}

- (void)onBBShareSaves {
    if (!self.bbContext) return;
    NSError *err = nil;
    if (!BBMachBoxShareSaves(self, self.bbContext.dataDir, self.bbShareButton, &err)) {
        UIAlertController *al = [UIAlertController alertControllerWithTitle:MCLoc(@"存档导出失败", @"Save Export Failed")
                                                                    message:err.localizedDescription ?: MCLoc(@"未找到可导出的血源存档。", @"No Bloodborne saves found.")
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [al addAction:[UIAlertAction actionWithTitle:MCLoc(@"好", @"OK") style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:al animated:YES completion:nil];
    }
}

- (void)onBBBackToLibrary {
    if (!self.bbContext) return;
    UIAlertController *al = [UIAlertController alertControllerWithTitle:MCLoc(@"返回游戏库？", @"Return to Library?")
                                                                message:MCLoc(@"将安全停止当前 Bloodborne 引擎并退出本局（存档由游戏写入）。下次打开 MachBox 会回到游戏库。",
                                                                              @"This safely stops the current Bloodborne engine and exits the session. Next MachBox launch opens the library.")
                                                         preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [al addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [al addAction:[UIAlertAction actionWithTitle:MCLoc(@"安全返回游戏库", @"Safely Return to Library") style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
        MCBloodborneHUDContext *ctx = weakSelf.bbContext;
        if (!ctx) return;
        [weakSelf saveBBProfile];
        if (ctx.exitHandler) ctx.exitHandler();
    }]];
    [self presentViewController:al animated:YES completion:nil];
}

- (void)presentNativeTextPromptWithActive:(BOOL)active
                                   prompt:(nullable NSString *)prompt
                              initialText:(nullable NSString *)initialText {
    if (!active) {
        if (self.activePromptAlert) {
            [self.activePromptAlert dismissViewControllerAnimated:YES completion:nil];
            self.activePromptAlert = nil;
        }
        if (self.view.window) ((MCHudPassthroughWindow *)self.view.window).allowsKeyForTextInput = NO;
        return;
    }
    if (self.activePromptAlert) return;
    NSString *title = prompt.length ? prompt : MCLoc(@"输入角色名称 / 文本", @"Enter Name / Text");
    UIAlertController *al = [UIAlertController alertControllerWithTitle:title message:nil preferredStyle:UIAlertControllerStyleAlert];
    [al addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = initialText ?: @"";
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
        tf.returnKeyType = UIReturnKeyDone;
    }];
    __weak typeof(self) weakSelf = self;
    [al addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:^(__unused UIAlertAction *a) {
        weakSelf.activePromptAlert = nil;
        if (weakSelf.view.window) ((MCHudPassthroughWindow *)weakSelf.view.window).allowsKeyForTextInput = NO;
        if (weakSelf.bbContext.submitTextPromptFn) weakSelf.bbContext.submitTextPromptFn(0, "");
    }]];
    [al addAction:[UIAlertAction actionWithTitle:MCLoc(@"确定", @"Confirm") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        weakSelf.activePromptAlert = nil;
        if (weakSelf.view.window) ((MCHudPassthroughWindow *)weakSelf.view.window).allowsKeyForTextInput = NO;
        NSString *val = al.textFields.firstObject.text ?: @"";
        if (weakSelf.bbContext.submitTextPromptFn) weakSelf.bbContext.submitTextPromptFn(1, val.UTF8String);
    }]];
    self.activePromptAlert = al;
    if (self.view.window) ((MCHudPassthroughWindow *)self.view.window).allowsKeyForTextInput = YES;
    [self presentViewController:al animated:YES completion:nil];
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
    l.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    l.textColor = [UIColor colorWithRed:235.0 / 255.0 green:235.0 / 255.0 blue:245.0 / 255.0 alpha:0.55];
    return l;
}

- (UIView *)rowLabeled:(NSString *)title control:(UIView *)ctrl {
    UIStackView *row = [UIStackView new];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 12;
    row.alignment = UIStackViewAlignmentCenter;
    UILabel *lbl = [UILabel new];
    lbl.text = title;
    lbl.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightRegular];
    lbl.textColor = [UIColor colorWithRed:242.0 / 255.0 green:242.0 / 255.0 blue:247.0 / 255.0 alpha:1.0];
    lbl.numberOfLines = 2;
    [lbl setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [row addArrangedSubview:lbl];
    if ([ctrl isKindOfClass:UISwitch.class]) {
        UISwitch *sw = (UISwitch *)ctrl;
        sw.onTintColor = [UIColor colorWithRed:0.19 green:0.82 blue:0.35 alpha:1.0];
        sw.transform = CGAffineTransformMakeScale(0.88, 0.88);
    }
    [row addArrangedSubview:ctrl];
    return row;
}

- (void)restartPerfTimer {
    [self.perfTimer invalidate];
    self.perfTimer = nil;
    /* Collapsed capsule needs only FPS/temperature once a second; the expanded drawer
       refreshes its CPU/memory/thread metrics at 4 Hz. */
    NSTimeInterval interval = self.expanded ? 0.25 : 1.0;
    __weak typeof(self) weakSelf = self;
    self.perfTimer = [NSTimer scheduledTimerWithTimeInterval:interval repeats:YES block:^(__unused NSTimer *t) {
        [weakSelf refreshLiveMetrics];
    }];
}

- (MCPerfOverlayMode)resolvedPerfOverlayMode {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *modeStr = [ud stringForKey:kMCPerfOverlayModeKey].lowercaseString;
    if ([modeStr isEqualToString:@"full"]) return MCPerfOverlayModeFull;
    if ([modeStr isEqualToString:@"mini"]) return MCPerfOverlayModeMini;
    if ([modeStr isEqualToString:@"off"]) return MCPerfOverlayModeOff;
    if ([ud boolForKey:kMCShowMiniPerfBarKey]) return MCPerfOverlayModeMini;
    return MCPerfOverlayModeOff;
}

- (BOOL)effectiveAutoHideVPadEnabled {
    if (self.isBloodborneEngine && self.bbProfileLoaded) {
        return self.bbEditedProfile.auto_hide_vpad != 0;
    }
    return MCAutoHideVirtualPadEnabled();
}

- (void)updatePassthroughWindowIdleVisibility {
    UIWindow *win = self.view.window;
    if (!win) return;
    BOOL toastVisible = (self.toastLabel != nil && !self.toastLabel.hidden);
    BOOL kbdVisible = (self.builtinKbdView != nil && !self.builtinKbdView.hidden);
    BOOL padVisible = (self.x86VirtualPadView != nil && !self.x86VirtualPadView.hidden);
    BOOL capsuleSuppressed = self.fullHidden ||
        (self.isBloodborneEngine && self.bbProfileLoaded && self.bbEditedProfile.show_fps_bar == 0);
    BOOL shouldHideWindow = (!self.expanded && !self.edgeDocked && !toastVisible &&
                             !kbdVisible && !padVisible && capsuleSuppressed);
    if (win.hidden != shouldHideWindow) {
        win.hidden = shouldHideWindow;
    }
}

- (void)evaluateEffectiveVirtualPadVisibilityForReason:(NSString *)reason allowToast:(BOOL)allowToast {
    (void)reason;
    NSString *padName = MCPrimaryPhysicalControllerName();
    BOOL hasPad = (padName.length > 0);
    BOOL autoHide = [self effectiveAutoHideVPadEnabled];
    BOOL wasConnected = self.lastObservedPhysicalPadConnected;
    self.lastObservedPhysicalPadConnected = hasPad;

    BOOL desired = (self.isBloodborneEngine && self.bbProfileLoaded)
        ? (self.bbEditedProfile.touch_controls != 0)
        : self.vpadDesiredByUser;

    // Respect layout editing and drawer left-side preview states.
    if ([self usesHostVirtualPad] && self.x86VirtualPadView &&
        (self.x86VirtualPadView.editingLayout || self.x86VirtualPadView.previewOnly)) {
        [self updatePassthroughWindowIdleVisibility];
        return;
    }

    if (autoHide && hasPad && !self.vpadManualOverrideWhileControllerConnected) {
        if ([self usesHostVirtualPad] && self.x86VirtualPadView) {
            BOOL wasVisibleOrDesired = (!self.x86VirtualPadView.hidden || desired);
            if (wasVisibleOrDesired) {
                [self.x86VirtualPadView resetToNeutralAndEmit];
                self.x86VirtualPadView.hidden = YES;
                self.virtualPadWasVisibleBeforePanel = NO;
                self.vpadSuppressedByPhysicalController = YES;
                [self refreshVirtualPadIndicators:NO];
                if (allowToast && !wasConnected && desired) {
                    [self showToast:[NSString stringWithFormat:MCLoc(@"已连接 %@ · 虚拟按键已自动隐藏", @"Connected %@ · virtual pad auto-hidden"), padName]
                           duration:1.4];
                }
            }
        } else {
            if (ShimOverlayIsVirtualPadEnabled() || desired) {
                if (ShimOverlayIsVirtualPadEnabled()) ShimOverlayToggleVirtualPad();
                self.vpadSuppressedByPhysicalController = YES;
                [self refreshVirtualPadIndicators:NO];
                if (allowToast && !wasConnected && desired) {
                    [self showToast:[NSString stringWithFormat:MCLoc(@"已连接 %@ · 虚拟按键已自动隐藏", @"Connected %@ · virtual pad auto-hidden"), padName]
                           duration:1.4];
                }
            }
        }
    } else if (!hasPad) {
        self.vpadManualOverrideWhileControllerConnected = NO;
        if (self.vpadSuppressedByPhysicalController || desired) {
            self.vpadSuppressedByPhysicalController = NO;
            if ([self usesHostVirtualPad] && self.x86VirtualPadView) {
                if (self.expanded) {
                    self.virtualPadWasVisibleBeforePanel = YES;
                } else {
                    self.x86VirtualPadView.hidden = NO;
                    [self refreshVirtualPadIndicators:YES];
                }
            } else if (!ShimOverlayIsVirtualPadEnabled()) {
                ShimOverlayToggleVirtualPad();
                [self refreshVirtualPadIndicators:YES];
            }
            if (allowToast && wasConnected) {
                [self showToast:MCLoc(@"物理手柄已断开 · 虚拟按键已恢复", @"Controller disconnected · virtual pad restored")
                       duration:1.4];
            }
        }
    } else {
        // Controller connected, auto-hide disabled OR user manually overrode while connected.
        self.vpadSuppressedByPhysicalController = NO;
        if ([self usesHostVirtualPad] && self.x86VirtualPadView && !self.expanded) {
            self.x86VirtualPadView.hidden = !desired;
            [self refreshVirtualPadIndicators:desired];
        }
    }

    if (self.bbPadStatusLabel) {
        if (self.vpadSuppressedByPhysicalController && hasPad) {
            self.bbPadStatusLabel.text = [NSString stringWithFormat:MCLoc(@"已连接 %@ · 虚拟按键已自动隐藏", @"Connected %@ · virtual pad auto-hidden"), padName];
        } else {
            MCGamepadBus *gpb = [MCGamepadBus shared];
            NSString *summary = [gpb connectedControllersSummary] ?: @"";
            NSString *hw = [[MCControllerHaptics shared] activeHardwareSummary] ?: @"";
            if (hw.length) summary = summary.length ? [NSString stringWithFormat:@"%@ · %@", summary, hw] : hw;
            self.bbPadStatusLabel.text = summary.length ? summary : MCLoc(@"未连接外接手柄 · 使用屏幕虚拟手柄", @"No external controller · using on-screen pad");
        }
    }
    if (self.connectedPadLabel) {
        if (self.vpadSuppressedByPhysicalController && hasPad) {
            self.connectedPadLabel.text = [NSString stringWithFormat:MCLoc(@"已连接 %@ · 虚拟按键已自动隐藏", @"Connected %@ · virtual pad auto-hidden"), padName];
        } else {
            self.connectedPadLabel.text = [[MCGamepadBus shared] connectedControllersSummary];
        }
    }
    [self updatePassthroughWindowIdleVisibility];
}

- (void)onPhysicalControllerChangedNotification:(NSNotification *)n {
    (void)n;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self evaluateEffectiveVirtualPadVisibilityForReason:@"gc_controller_change" allowToast:YES];
    });
}

- (void)refreshOverlayVisibilityState {
    // v0.5.0 single-box invariant: legacy mini/full perf boxes and the touch mode
    // strip are never attached to the view hierarchy. The only collapsed box is
    // unifiedCapsuleView; the only expanded box is panelView.
    self.miniPerfBarView = nil;
    self.miniPerfBarLabel = nil;
    self.fullPerfCardView = nil;
    self.touchStripView = nil;
    self.touchStripButtons = nil;
    self.touchStripExpanded = NO;

    if (self.fullHidden) {
        self.unifiedCapsuleView.hidden = YES;
        self.edgeHandleView.hidden = YES;
        self.touchStripView.hidden = YES;
        self.touchStripExpanded = NO;
        self.miniPerfBarView.hidden = YES;
        self.fullPerfCardView.hidden = YES;
        self.backdropView.hidden = YES;
        self.panelView.hidden = YES;
        [self updatePassthroughWindowIdleVisibility];
        return;
    }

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
        BOOL hideCapsule = (self.isBloodborneEngine && self.bbProfileLoaded &&
                            self.bbEditedProfile.show_fps_bar == 0);
        self.edgeHandleView.hidden = YES;
        self.unifiedCapsuleView.hidden = hideCapsule;
        self.backdropView.hidden = YES;
        self.panelView.hidden = YES;
    }
    [self updatePassthroughWindowIdleVisibility];
}

- (void)switchToTabIndex:(NSInteger)tabIndex {
    NSInteger count = (NSInteger)self.hudTabPages.count;
    if (count <= 0) return;
    NSInteger clamped = MAX(0, MIN(count - 1, tabIndex));
    self.activeHudTab = clamped;
    if (self.hudTabSeg.selectedSegmentIndex != clamped) {
        self.hudTabSeg.selectedSegmentIndex = clamped;
    }
    for (NSInteger i = 0; i < count; i++) {
        self.hudTabPages[(NSUInteger)i].hidden = (i != clamped);
    }
    if (clamped < (NSInteger)self.tabFocusRows.count) {
        self.focusableRows = self.tabFocusRows[(NSUInteger)clamped];
    }
    self.focusRow = 0;
    if (self.panelScrollView) {
        self.panelScrollView.contentOffset = CGPointZero;
    }
    [self highlightFocusRow];
    if (clamped == 3 && !self.steamFriendsListStack.hidden) {
        __weak typeof(self) weakSelf = self;
        [[MCSteamOnlineHostManager shared] refreshFriendsWithCompletion:^(__unused NSArray<NSDictionary *> *friends) {
            [weakSelf reloadSteamFriendsListRows];
        }];
    }
}

- (void)onHudTabChanged:(UISegmentedControl *)seg {
    [self switchToTabIndex:seg.selectedSegmentIndex];
}

- (void)reloadControlsFromState {
    [self refreshTouchMouseControls];

    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    MCPerfOverlayMode perfMode = [self resolvedPerfOverlayMode];
    self.perfOverlaySeg.selectedSegmentIndex = (NSInteger)perfMode;
    self.miniPerfSwitch.on = (perfMode == MCPerfOverlayModeMini);

    MCGamepadBus *gpb = [MCGamepadBus shared];
    self.gamepadControlSwitch.on = gpb.isControlEnabled;
    if (self.autoHideVPadSwitch) self.autoHideVPadSwitch.on = [self effectiveAutoHideVPadEnabled];
    self.gamepadModeSeg.selectedSegmentIndex = (gpb.workMode == MCGamepadWorkModeKBM) ? 1 : 0;
    self.connectedPadLabel.text = [gpb connectedControllersSummary];

    static NSString *const hkKeys[] = {@"l3r3", @"rb", @"lbrb", @"home", @"off"};
    NSString *curHk = ([ud stringForKey:kMCHudGamepadHotkeyKey] ?: @"l3r3").lowercaseString;
    NSInteger hkIdx = 0;
    for (NSInteger i = 0; i < 5; i++) {
        if ([hkKeys[(NSUInteger)i] isEqualToString:curHk]) { hkIdx = i; break; }
    }
    self.hudHotkeySeg.selectedSegmentIndex = hkIdx;

    NSString *curHap = ([ud stringForKey:@"MCHapticsMode"] ?: @"auto").lowercaseString;
    NSInteger hapIdx = 0;
    if ([curHap isEqualToString:@"native"] || [curHap isEqualToString:@"native_only"] ||
        [curHap isEqualToString:@"rumble"] || [curHap isEqualToString:@"rumble_only"]) {
        hapIdx = 1;
    } else if ([curHap isEqualToString:@"audio"] || [curHap isEqualToString:@"audio_assist"]) {
        hapIdx = 2;
    } else if ([curHap isEqualToString:@"off"] || [curHap isEqualToString:@"0"] || [curHap isEqualToString:@"false"]) {
        hapIdx = 3;
    }
    self.hapticsModeSeg.selectedSegmentIndex = hapIdx;

    static NSString *const hsKeys[] = {@"light", @"medium", @"strong"};
    NSString *curHs = ([ud stringForKey:@"MCHapticsStrength"] ?: @"medium").lowercaseString;
    NSInteger hsIdx = 1;
    for (NSInteger i = 0; i < 3; i++) {
        if ([hsKeys[(NSUInteger)i] isEqualToString:curHs]) { hsIdx = i; break; }
    }
    self.hapticsStrengthSeg.selectedSegmentIndex = hsIdx;
    if (self.hapticsHwLabel) {
        self.hapticsHwLabel.text = [NSString stringWithFormat:@"%@: %@",
                                    MCLoc(@"马达通道", @"Actuator"),
                                    [[MCControllerHaptics shared] activeHardwareSummary]];
    }

    self.ns2Switch.on = [gpb ns2Enabled];
    self.ns2SplitSeg.selectedSegmentIndex = [gpb ns2SplitPlayers] ? 1 : 0;
    self.ns2MouseSwitch.on = [gpb ns2OpticalMouseEnabled];
    self.ns2SwapSwitch.on = [gpb ns2SwapABXY];
    self.ns2StatusLabel.text = [NSString stringWithFormat:@"NS2 BLE: %@", [gpb ns2StatusSummary]];

    NSString *vpCur = [[(self.isBloodborneEngine ? @"ps" : (ShimVirtualPadGetLayout() ?: @"xbox")) lowercaseString] copy];
    self.vpadLayoutSeg.selectedSegmentIndex = [vpCur isEqualToString:@"ps"] ? 1 : ([vpCur isEqualToString:@"ns"] ? 2 : 0);
    if (self.x86VirtualPadView && self.vpadAlphaBtn) {
        double a = (double)self.x86VirtualPadView.padOpacity;
        NSString *t = (a <= 0.001)
            ? MCLoc(@"透明度 0% (全透)", @"Alpha 0%")
            : [NSString stringWithFormat:MCLoc(@"透明度 %d%%", @"Alpha %d%%"), (int)llround(a * 100.0)];
        [self.vpadAlphaBtn setTitle:t forState:UIControlStateNormal];
    }
    [self syncVirtualPadTuningControls];

    NSString *rawCapStr = nil;
    if (self.gameId.length) {
        NSDictionary *perGame = [ud dictionaryForKey:@"MCPerGameFrameCaps"];
        id v = perGame[self.gameId];
        if ([v isKindOfClass:NSString.class]) rawCapStr = v;
    }
    if (!rawCapStr.length) rawCapStr = [ud stringForKey:@"MCFrameCap"] ?: @"auto";
    NSString *lowCap = rawCapStr.lowercaseString;
    if ([lowCap isEqualToString:@"auto"]) {
        self.fpsSeg.selectedSegmentIndex = 0;
    } else if ([lowCap isEqualToString:@"0"] || [lowCap isEqualToString:@"unlimited"]) {
        self.fpsSeg.selectedSegmentIndex = 5;
    } else {
        NSInteger iv = [lowCap integerValue];
        self.fpsSeg.selectedSegmentIndex = (iv == 30) ? 1 : ((iv == 80) ? 3 : ((iv == 120) ? 4 : 2));
    }

    self.thermalSwitch.on = MCThermalGuard.shared.guardEnabled;

    static NSString *const extKeys[] = {@"off", @"mirror", @"tv_only"};
    NSString *curExt = ([ud stringForKey:@"MCExternalMirrorMode"] ?: @"tv_only").lowercaseString;
    NSInteger extIdx = 2;
    for (NSInteger i = 0; i < 3; i++) {
        if ([extKeys[(NSUInteger)i] isEqualToString:curExt]) { extIdx = i; break; }
    }
    self.extMirrorSeg.selectedSegmentIndex = extIdx;

    static NSString *const saKeys[] = {@"auto", @"native", @"off"};
    NSString *curSA = ([ud stringForKey:@"MCSpatialAudioMode"] ?: @"off").lowercaseString;
    NSInteger saIdx = 2;
    for (NSInteger i = 0; i < 3; i++) {
        if ([saKeys[(NSUInteger)i] isEqualToString:curSA]) { saIdx = i; break; }
    }
    self.spatialAudioSeg.selectedSegmentIndex = saIdx;
    self.headTrackingSwitch.on = ([ud objectForKey:@"MCHeadTrackingEnabled"] != nil) ? [ud boolForKey:@"MCHeadTrackingEnabled"] : NO;

    if ([self isBloodborneEngine]) {
        BOOL bbPadOn = (self.x86VirtualPadView != nil && !self.x86VirtualPadView.hidden);
        [self refreshVirtualPadIndicators:bbPadOn];
        [self reloadBloodborneControls];
    } else if (![self isX86Engine]) {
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

        self.temporalPassthroughSwitch.on = ([ud objectForKey:@"MCNativeMetalFXPassthrough"] != nil) ? [ud boolForKey:@"MCNativeMetalFXPassthrough"] : YES;
        [self refreshArmPresetHighlight];
    } else {
        BOOL xpadOn = (self.x86VirtualPadView != nil && !self.x86VirtualPadView.hidden);
        [self refreshVirtualPadIndicators:xpadOn];
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        NSString *resStr = ([ud stringForKey:@"MCX86RenderRes"] ?: @"720p").lowercaseString;
        NSInteger resIdx = [resStr isEqualToString:@"540p"] ? 0
            : ([resStr isEqualToString:@"900p"] ? 2
            : ([resStr isEqualToString:@"1080p"] ? 3 : 1));
        if (self.x86ResSeg) self.x86ResSeg.selectedSegmentIndex = resIdx;
        BOOL x86Up = ([ud objectForKey:@"MCX86MetalFxUpscale"] != nil)
            ? [ud boolForKey:@"MCX86MetalFxUpscale"] : YES;
        if (self.x86UpscaleSeg) self.x86UpscaleSeg.selectedSegmentIndex = x86Up ? 1 : 0;
        BOOL x86Fg = NO;
        NSDictionary *fgMap = [ud dictionaryForKey:@"MCX86FrameGenPerGame"];
        id fgVal = self.gameId.length ? fgMap[self.gameId] : nil;
        if ([fgVal isKindOfClass:NSNumber.class]) {
            x86Fg = [fgVal boolValue];
        }
        if (self.x86FrameGenSwitch) self.x86FrameGenSwitch.on = x86Fg;
        NSInteger x86Rcas = ([ud objectForKey:@"MCX86RcasMode"] != nil)
            ? [ud integerForKey:@"MCX86RcasMode"] : 1;
        if (self.x86RcasSeg) self.x86RcasSeg.selectedSegmentIndex = MAX(0, MIN(2, x86Rcas));
        BOOL x86Hdr = ([ud objectForKey:@"MCX86AutoHdr"] != nil) ? [ud boolForKey:@"MCX86AutoHdr"] : NO;
        if (self.x86HdrSeg) self.x86HdrSeg.selectedSegmentIndex = x86Hdr ? 1 : 0;
        if (self.x86PerfTierSeg) {
            NSDictionary *tierMap = [ud dictionaryForKey:@"MCPerGameX86PerfTiers"];
            NSString *tier = (self.gameId.length ? tierMap[self.gameId] : nil);
            if (![tier isKindOfClass:NSString.class] || !tier.length) {
                tier = [ud stringForKey:@"MCX86PerfTier"] ?: @"auto";
            }
            NSString *tl = tier.lowercaseString;
            self.x86PerfTierSeg.selectedSegmentIndex = [tl isEqualToString:@"fast"] ? 1 : ([tl isEqualToString:@"strict"] ? 2 : 0);
        }
        if (self.x86ProfileBadgeLabel) {
            NSString *sum = [ud stringForKey:@"MCX86ActiveProfileSummary"];
            if (sum.length) {
                self.x86ProfileBadgeLabel.text = [NSString stringWithFormat:MCLoc(@"预设：%@", @"Profile: %@"), sum];
            }
        }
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
    // The collapsed HUD has exactly one floating capsule. Cycle the touch mode
    // inside that capsule; the old dropdown strip is no longer a floating box.
    if ([self isX86Engine]) {
        MachBoxTouchMouseMode cur = [MCTouchMouseController shared].mode;
        MachBoxTouchMouseMode next = (MachBoxTouchMouseMode)(((NSInteger)cur + 1) % 4);
        [[MCTouchMouseController shared] setMode:next persistForGameId:self.gameId workingDir:self.workingDir];
        [self showToast:[MCTouchMouseController hintForMode:next]];
    } else {
        MCArmTouchMode cur = [self currentArmTouchMode];
        MCArmTouchMode next = (MCArmTouchMode)(((NSInteger)cur + 1) % 3);
        [self setArmTouchMode:next];
        [self showToast:[self armTouchHintForMode:next]];
    }
    self.touchStripExpanded = NO;
    [self refreshTouchMouseControls];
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
    if ([self usesHostVirtualPad]) {
        BOOL nextShow = (self.x86VirtualPadView != nil && self.x86VirtualPadView.hidden);
        self.vpadDesiredByUser = nextShow;
        if (nextShow && MCHasPhysicalControllerConnected()) {
            self.vpadManualOverrideWhileControllerConnected = YES;
            self.vpadSuppressedByPhysicalController = NO;
        } else if (!nextShow) {
            self.vpadManualOverrideWhileControllerConnected = NO;
            self.vpadSuppressedByPhysicalController = NO;
        }
        if (!nextShow) {
            self.virtualPadWasVisibleBeforePanel = NO;
            self.x86VirtualPadView.previewOnly = NO;
            self.x86VirtualPadView.editingLayout = NO;
        } else {
            self.virtualPadWasVisibleBeforePanel = YES;
        }
        self.x86VirtualPadView.hidden = !nextShow;
        if (self.isBloodborneEngine && self.bbProfileLoaded) {
            BBMachBoxProfile next = self.bbEditedProfile;
            next.touch_controls = nextShow ? 1 : 0;
            self.bbEditedProfile = next;
            BBMachBoxProfile active = self.bbActiveProfile;
            active.touch_controls = next.touch_controls;
            self.bbActiveProfile = active;
            [self saveBBProfile];
            if (self.bbTouchSwitch) self.bbTouchSwitch.on = nextShow;
        }
        if (nextShow) {
            [self.x86VirtualPadView reloadLabelsForLayout:(self.isBloodborneEngine ? @"ps" : ShimVirtualPadGetGlobalLayout())];
            if (![MCGamepadBus shared].isControlEnabled) {
                [MCGamepadBus shared].controlEnabled = YES;
                self.gamepadControlSwitch.on = YES;
            }
        }
        [self refreshVirtualPadIndicators:nextShow];
        [self updatePassthroughWindowIdleVisibility];
        [self scheduleTouchPillIdleFade];
        return;
    }
    ShimOverlayToggleVirtualPad();
    BOOL padOn = ShimOverlayIsVirtualPadEnabled();
    self.vpadDesiredByUser = padOn;
    if (padOn && MCHasPhysicalControllerConnected()) {
        self.vpadManualOverrideWhileControllerConnected = YES;
        self.vpadSuppressedByPhysicalController = NO;
    } else if (!padOn) {
        self.vpadManualOverrideWhileControllerConnected = NO;
        self.vpadSuppressedByPhysicalController = NO;
    }
    [self refreshVirtualPadIndicators:padOn];
    [self updatePassthroughWindowIdleVisibility];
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
        [self evaluateEffectiveVirtualPadVisibilityForReason:@"gamepad_bus_change" allowToast:YES];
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
    if (self.isBloodborneEngine) {
        layout = @"ps";
        seg.selectedSegmentIndex = 1;
    } else {
        ShimVirtualPadSetGlobalLayout(layout);
    }
    if (self.x86VirtualPadView) {
        [self.x86VirtualPadView reloadLabelsForLayout:layout];
    }
}

- (UIView *)buildVirtualPadTuningCardForBloodborne:(BOOL)isBB {
    if (!self.vpadOpacitySliders) self.vpadOpacitySliders = [NSMutableArray array];
    if (!self.vpadOpacityValueLabels) self.vpadOpacityValueLabels = [NSMutableArray array];
    if (!self.vpadScaleSliders) self.vpadScaleSliders = [NSMutableArray array];
    if (!self.vpadScaleValueLabels) self.vpadScaleValueLabels = [NSMutableArray array];
    if (!self.vpadOpacityPillGroups) self.vpadOpacityPillGroups = [NSMutableArray array];

    UILabel *opTitle = [UILabel new];
    opTitle.text = MCLoc(@"按键透明度", @"Pad Opacity");
    opTitle.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    opTitle.textColor = [UIColor colorWithWhite:1.0 alpha:0.90];
    UILabel *opVal = [UILabel new];
    opVal.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightSemibold];
    opVal.textColor = [UIColor colorWithRed:0.45 green:0.88 blue:1.0 alpha:1.0];
    opVal.textAlignment = NSTextAlignmentRight;
    opVal.text = @"75%";
    [self.vpadOpacityValueLabels addObject:opVal];
    UIStackView *opHeader = [[UIStackView alloc] initWithArrangedSubviews:@[opTitle, opVal]];
    opHeader.axis = UILayoutConstraintAxisHorizontal;
    opHeader.distribution = UIStackViewDistributionEqualSpacing;

    UISlider *opSlider = [UISlider new];
    opSlider.minimumValue = 0.0f;
    opSlider.maximumValue = 1.0f;
    opSlider.value = 0.75f;
    opSlider.accessibilityIdentifier = isBB ? @"bb_vpad_opacity_slider" : @"vpad_opacity_slider";
    opSlider.minimumTrackTintColor = [UIColor colorWithRed:0.12 green:0.62 blue:1.0 alpha:1.0];
    [opSlider addTarget:self action:@selector(onVPadOpacitySliderChanged:) forControlEvents:UIControlEventValueChanged];
    [opSlider addTarget:self action:@selector(onVPadOpacitySliderEnded:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [self.vpadOpacitySliders addObject:opSlider];

    static const NSInteger kPillPcts[] = {0, 35, 70, 100};
    NSMutableArray<UIButton *> *pills = [NSMutableArray array];
    for (NSInteger i = 0; i < 4; i++) {
        UIButton *p = [UIButton buttonWithType:UIButtonTypeSystem];
        p.tag = kPillPcts[i];
        NSString *lbl = (kPillPcts[i] == 0) ? MCLoc(@"0% 全透", @"0%") : [NSString stringWithFormat:@"%ld%%", (long)kPillPcts[i]];
        [p setTitle:lbl forState:UIControlStateNormal];
        [p setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        p.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
        p.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
        p.layer.cornerRadius = 8;
        p.layer.cornerCurve = kCACornerCurveContinuous;
        [p.heightAnchor constraintEqualToConstant:28].active = YES;
        [p addTarget:self action:@selector(onTapVPadOpacityPill:) forControlEvents:UIControlEventTouchUpInside];
        [pills addObject:p];
    }
    [self.vpadOpacityPillGroups addObject:pills];
    UIStackView *pillRow = [[UIStackView alloc] initWithArrangedSubviews:pills];
    pillRow.axis = UILayoutConstraintAxisHorizontal;
    pillRow.spacing = 6;
    pillRow.distribution = UIStackViewDistributionFillEqually;

    UILabel *scTitle = [UILabel new];
    scTitle.text = MCLoc(@"全局按键大小", @"Global Pad Size");
    scTitle.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    scTitle.textColor = [UIColor colorWithWhite:1.0 alpha:0.90];
    UILabel *scVal = [UILabel new];
    scVal.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightSemibold];
    scVal.textColor = [UIColor colorWithRed:0.45 green:0.88 blue:1.0 alpha:1.0];
    scVal.textAlignment = NSTextAlignmentRight;
    scVal.text = @"100%";
    [self.vpadScaleValueLabels addObject:scVal];
    UIStackView *scHeader = [[UIStackView alloc] initWithArrangedSubviews:@[scTitle, scVal]];
    scHeader.axis = UILayoutConstraintAxisHorizontal;
    scHeader.distribution = UIStackViewDistributionEqualSpacing;

    UISlider *scSlider = [UISlider new];
    scSlider.minimumValue = 0.60f;
    scSlider.maximumValue = 1.50f;
    scSlider.value = 1.0f;
    scSlider.accessibilityIdentifier = isBB ? @"bb_vpad_scale_slider" : @"vpad_scale_slider";
    scSlider.minimumTrackTintColor = [UIColor colorWithRed:0.12 green:0.62 blue:1.0 alpha:1.0];
    [scSlider addTarget:self action:@selector(onVPadScaleSliderChanged:) forControlEvents:UIControlEventValueChanged];
    [scSlider addTarget:self action:@selector(onVPadScaleSliderEnded:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [self.vpadScaleSliders addObject:scSlider];

    UIButton *editBtn = MCBBHudActionButton(MCLoc(@"自定义布局…", @"Custom Layout…"),
                                            [UIColor colorWithRed:0.14 green:0.36 blue:0.58 alpha:1.0]);
    editBtn.accessibilityIdentifier = isBB ? @"bb_vpad_edit_layout" : @"vpad_edit_layout";
    [editBtn addTarget:self action:@selector(onTapEditVPadLayout) forControlEvents:UIControlEventTouchUpInside];

    UIButton *resetBtn = MCBBHudActionButton(MCLoc(@"恢复默认布局", @"Reset Default Layout"),
                                             [UIColor colorWithWhite:1.0 alpha:0.12]);
    resetBtn.accessibilityIdentifier = isBB ? @"bb_vpad_reset_layout" : @"vpad_reset_layout";
    [resetBtn addTarget:self action:@selector(onTapResetVPadLayout) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *btnRow = [[UIStackView alloc] initWithArrangedSubviews:@[editBtn, resetBtn]];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.spacing = 8;
    btnRow.distribution = UIStackViewDistributionFillEqually;

    UILabel *hint = [UILabel new];
    hint.text = MCLoc(@"设为 0% 时按键与摇杆完全透明（按压零闪白），热区仍 100% 灵敏盲操。",
                      @"At 0% opacity, controls are invisible with zero flash while touch zones stay active.");
    hint.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightRegular];
    hint.textColor = [UIColor colorWithWhite:1.0 alpha:0.52];
    hint.numberOfLines = 0;

    return MCHudMakeSectionCard(MCLoc(@"虚拟手柄透明度与布局", @"Virtual Pad Opacity & Layout"),
                                @[opHeader, opSlider, pillRow, scHeader, scSlider, btnRow, hint]);
}

- (void)syncVirtualPadTuningControls {
    CGFloat op = 0.75;
    CGFloat gs = 1.0;
    if (self.x86VirtualPadView) {
        op = self.x86VirtualPadView.padOpacity;
        gs = self.x86VirtualPadView.globalScale;
    } else if (self.isBloodborneEngine && self.bbProfileLoaded) {
        op = (CGFloat)self.bbEditedProfile.vpad_opacity;
        gs = (CGFloat)self.bbEditedProfile.vpad_global_scale;
    } else {
        NSNumber *saved = [NSUserDefaults.standardUserDefaults objectForKey:kMCX86VirtualPadAlphaKey];
        if ([saved isKindOfClass:NSNumber.class]) op = MCX86ClampVPadOpacity(saved.doubleValue);
    }
    NSInteger opPct = (NSInteger)llround((double)op * 100.0);
    NSString *opText = (opPct == 0) ? MCLoc(@"0% (全透)", @"0% (Blind)") : [NSString stringWithFormat:@"%ld%%", (long)opPct];
    for (UISlider *sl in self.vpadOpacitySliders) sl.value = (float)op;
    for (UILabel *lbl in self.vpadOpacityValueLabels) lbl.text = opText;
    for (NSArray<UIButton *> *group in self.vpadOpacityPillGroups) {
        for (UIButton *b in group) {
            BOOL active = (labs(b.tag - opPct) <= 2);
            b.backgroundColor = active
                ? [UIColor colorWithRed:0.08 green:0.52 blue:1.0 alpha:0.92]
                : [UIColor colorWithWhite:1.0 alpha:0.10];
        }
    }
    NSInteger gsPct = (NSInteger)llround((double)gs * 100.0);
    NSString *gsText = [NSString stringWithFormat:@"%ld%%", (long)gsPct];
    for (UISlider *sl in self.vpadScaleSliders) sl.value = (float)gs;
    for (UILabel *lbl in self.vpadScaleValueLabels) lbl.text = gsText;
    if (self.vpadAlphaBtn) {
        [self.vpadAlphaBtn setTitle:[NSString stringWithFormat:MCLoc(@"透明度 %ld%%", @"Alpha %ld%%"), (long)opPct]
                           forState:UIControlStateNormal];
    }
}

- (void)applyVirtualPadOpacity:(CGFloat)op persist:(BOOL)persist {
    op = MCX86ClampVPadOpacity(op);
    if (self.x86VirtualPadView) {
        if (self.expanded && (self.virtualPadWasVisibleBeforePanel || (self.isBloodborneEngine && self.bbEditedProfile.touch_controls != 0))) {
            // Live preview on the left half of the screen while keeping game input blocked.
            self.x86VirtualPadView.previewOnly = YES;
            self.x86VirtualPadView.hidden = NO;
            [self.view sendSubviewToBack:self.x86VirtualPadView];
        }
        [self.x86VirtualPadView setPadOpacityValue:op persist:persist];
    } else {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        [ud setDouble:(double)op forKey:kMCX86VirtualPadAlphaKey];
        [ud synchronize];
        ShimOverlaySetPadAlpha(op);
    }
    if (self.isBloodborneEngine && self.bbProfileLoaded) {
        BBMachBoxProfile next = self.bbEditedProfile;
        next.vpad_opacity = (float)op;
        self.bbEditedProfile = next;
        BBMachBoxProfile active = self.bbActiveProfile;
        active.vpad_opacity = (float)op;
        self.bbActiveProfile = active;
        if (persist) [self saveBBProfile];
    }
    [self syncVirtualPadTuningControls];
}

- (void)applyVirtualPadGlobalScale:(CGFloat)gs persist:(BOOL)persist {
    gs = MCX86ClampVPadScale(gs, 0.60, 1.50);
    if (self.x86VirtualPadView) {
        if (self.expanded && (self.virtualPadWasVisibleBeforePanel || (self.isBloodborneEngine && self.bbEditedProfile.touch_controls != 0))) {
            self.x86VirtualPadView.previewOnly = YES;
            self.x86VirtualPadView.hidden = NO;
            [self.view sendSubviewToBack:self.x86VirtualPadView];
        }
        [self.x86VirtualPadView setGlobalScaleValue:gs persist:persist];
    } else {
        ShimOverlaySetPadGlobalScale(gs);
    }
    if (self.isBloodborneEngine && self.bbProfileLoaded) {
        BBMachBoxProfile next = self.bbEditedProfile;
        next.vpad_global_scale = (float)gs;
        self.bbEditedProfile = next;
        BBMachBoxProfile active = self.bbActiveProfile;
        active.vpad_global_scale = (float)gs;
        self.bbActiveProfile = active;
        if (persist) [self saveBBProfile];
    }
    [self syncVirtualPadTuningControls];
}

- (void)onVPadOpacitySliderChanged:(UISlider *)slider {
    [self applyVirtualPadOpacity:(CGFloat)slider.value persist:NO];
}
- (void)onVPadOpacitySliderEnded:(UISlider *)slider {
    [self applyVirtualPadOpacity:(CGFloat)slider.value persist:YES];
}
- (void)onTapVPadOpacityPill:(UIButton *)btn {
    [self applyVirtualPadOpacity:((CGFloat)btn.tag / 100.0) persist:YES];
}
- (void)onVPadScaleSliderChanged:(UISlider *)slider {
    [self applyVirtualPadGlobalScale:(CGFloat)slider.value persist:NO];
}
- (void)onVPadScaleSliderEnded:(UISlider *)slider {
    [self applyVirtualPadGlobalScale:(CGFloat)slider.value persist:YES];
}
- (void)onTapResetVPadLayout {
    if (self.x86VirtualPadView) {
        [self.x86VirtualPadView resetAllLayoutAndPersist];
    } else {
        ShimOverlayResetPadLayout();
    }
    if (self.isBloodborneEngine && self.bbProfileLoaded) {
        BBMachBoxProfile next = self.bbEditedProfile;
        next.vpad_opacity = 0.75f;
        next.vpad_global_scale = 1.0f;
        self.bbEditedProfile = next;
        BBMachBoxProfile active = self.bbActiveProfile;
        active.vpad_opacity = 0.75f;
        active.vpad_global_scale = 1.0f;
        self.bbActiveProfile = active;
        [self saveBBProfile];
    }
    [self syncVirtualPadTuningControls];
}

- (void)onTapEditVPadLayout {
    [self collapseHUD];
    if ([self usesHostVirtualPad]) {
        if (self.x86VirtualPadView) {
            self.x86VirtualPadView.previewOnly = NO;
            self.x86VirtualPadView.hidden = NO;
            self.x86VirtualPadView.editingLayout = YES;
            [self refreshVirtualPadIndicators:YES];
        }
        return;
    }
    ShimOverlayEnterPadEditMode();
}

- (void)onTapCycleVPadAlpha {
    if (!self.x86VirtualPadView) return;
    [self.x86VirtualPadView cyclePadAlpha];
    [self applyVirtualPadOpacity:self.x86VirtualPadView.padOpacity persist:YES];
}

- (void)onHudHotkeyChanged:(UISegmentedControl *)seg {
    static NSString *const keys[] = {@"l3r3", @"rb", @"lbrb", @"home", @"off"};
    NSInteger idx = MAX(0, MIN(4, seg.selectedSegmentIndex));
    [NSUserDefaults.standardUserDefaults setObject:keys[(NSUInteger)idx] forKey:kMCHudGamepadHotkeyKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    [MCThermalGuard.shared syncControlBlockNow];
}

- (void)onControllerHapticsChangedNotification:(NSNotification *)note {
    (void)note;
    if (self.hapticsHwLabel) {
        self.hapticsHwLabel.text = [NSString stringWithFormat:@"%@: %@",
                                    MCLoc(@"马达通道", @"Actuator"),
                                    [[MCControllerHaptics shared] activeHardwareSummary]];
    }
}

- (void)onTapTestHaptics {
    [[MCControllerHaptics shared] playStereoTestSequence];
}

- (void)onHapticsModeSegChanged:(UISegmentedControl *)seg {
    static NSString *const keys[] = {@"auto", @"native", @"audio", @"off"};
    NSInteger idx = MAX(0, MIN(3, seg.selectedSegmentIndex));
    [NSUserDefaults.standardUserDefaults setObject:keys[(NSUInteger)idx] forKey:@"MCHapticsMode"];
    [NSUserDefaults.standardUserDefaults synchronize];
    [[MCControllerHaptics shared] reloadPreferences];
    [[MCGamepadBus shared] reloadRumbleSettings];
    ShimHapticsReloadSettings();
    [MCThermalGuard.shared syncControlBlockNow];
}

- (void)onHapticsStrengthSegChanged:(UISegmentedControl *)seg {
    static NSString *const keys[] = {@"light", @"medium", @"strong"};
    NSInteger idx = MAX(0, MIN(2, seg.selectedSegmentIndex));
    [NSUserDefaults.standardUserDefaults setObject:keys[(NSUInteger)idx] forKey:@"MCHapticsStrength"];
    [NSUserDefaults.standardUserDefaults synchronize];
    [[MCControllerHaptics shared] reloadPreferences];
    [[MCGamepadBus shared] reloadRumbleSettings];
    ShimHapticsReloadSettings();
    [MCThermalGuard.shared syncControlBlockNow];
}

- (void)onNs2SplitChanged:(UISegmentedControl *)seg {
    BOOL split = (seg.selectedSegmentIndex == 1);
    [[MCGamepadBus shared] setNs2SplitPlayers:split];
    self.connectedPadLabel.text = [[MCGamepadBus shared] connectedControllersSummary];
    self.ns2StatusLabel.text = [NSString stringWithFormat:@"NS2 BLE: %@", [[MCGamepadBus shared] ns2StatusSummary]];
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

- (void)onPerfOverlayModeChanged:(UISegmentedControl *)seg {
    static NSString *const keys[] = {@"off", @"mini", @"full"};
    NSInteger idx = MAX(0, MIN(2, seg.selectedSegmentIndex));
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setObject:keys[(NSUInteger)idx] forKey:kMCPerfOverlayModeKey];
    [ud setBool:(idx == 1) forKey:kMCShowMiniPerfBarKey];
    [ud synchronize];
    ShimPerfHUDSetEnabled(NO);
    [self refreshOverlayVisibilityState];
    [self refreshLiveMetrics];
}

- (void)onTapDockToEdge {
    self.expanded = NO;
    self.edgeDocked = YES;
    self.edgeDockedLeft = (self.capsuleTrailingConstraint.constant < -([UIScreen mainScreen].bounds.size.width * 0.45));
    [self refreshOverlayVisibilityState];
    [self showToast:MCLoc(@"HUD 已贴边半隐藏 · 轻点侧边细条恢复", @"HUD docked to edge · Tap handle to restore")
           duration:1.4];
}

static void MCSampleProcessCpuAndMem(uint32_t *outThreads, double *outCpuPct, double *outUsedMB, double *outAvailMB) {
    uint32_t thCount = 0;
    double cpuSum = 0.0;
    thread_act_array_t list = NULL;
    mach_msg_type_number_t count = 0;
    if (task_threads(mach_task_self(), &list, &count) == KERN_SUCCESS && list) {
        thCount = (uint32_t)count;
        for (mach_msg_type_number_t i = 0; i < count; i++) {
            thread_basic_info_data_t tbi;
            mach_msg_type_number_t tbiCount = THREAD_BASIC_INFO_COUNT;
            if (thread_info(list[i], THREAD_BASIC_INFO, (thread_info_t)&tbi, &tbiCount) == KERN_SUCCESS) {
                if (!(tbi.flags & TH_FLAGS_IDLE)) {
                    cpuSum += ((double)tbi.cpu_usage / (double)TH_USAGE_SCALE) * 100.0;
                }
            }
            mach_port_deallocate(mach_task_self(), list[i]);
        }
        vm_deallocate(mach_task_self(), (vm_address_t)list, (vm_size_t)count * sizeof(thread_t));
    }
    double usedMB = 0.0;
    task_vm_info_data_t vmInfo;
    mach_msg_type_number_t vmCount = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &vmCount) == KERN_SUCCESS) {
        usedMB = (double)vmInfo.phys_footprint / (1024.0 * 1024.0);
    }
    double availMB = 0.0;
#if __has_include(<os/proc.h>) && TARGET_OS_IPHONE
    availMB = (double)os_proc_available_memory() / (1024.0 * 1024.0);
#endif
    if (outThreads) *outThreads = thCount;
    if (outCpuPct) *outCpuPct = cpuSum;
    if (outUsedMB) *outUsedMB = usedMB;
    if (outAvailMB) *outAvailMB = availMB;
}

- (void)refreshLiveMetrics {
    float fps = 0.0f, ms = 0.0f;
    uint32_t threads = 0, effCap = MCThermalGuard.shared.effectiveFpsCap;
    int hdrMode = 0, rcasMode = 1, fgMode = 0;
    char pipe[192] = "";
    double cpuPct = 0.0, usedMB = 0.0, availMB = 0.0;
    /* The v0.5.0 single-box HUD has no collapsed perf labels: the capsule shows FPS/mode only.
       Walking task_threads + THREAD_BASIC_INFO for every thread once a second while collapsed
       was pure background sampling. Sample CPU/threads/memory only while the drawer is open. */
    if (self.expanded) {
        MCSampleProcessCpuAndMem(&threads, &cpuPct, &usedMB, &availMB);
    }

    if ([self isBloodborneEngine]) {
        [self refreshVirtualPadIndicators:(self.x86VirtualPadView != nil && !self.x86VirtualPadView.hidden)];
        [self refreshBloodborneTelemetry];
        fps = self.bbLastFPS;
        ms = (fps > 0.5f) ? (1000.0f / fps) : 0.0f;
    } else if (![self isX86Engine]) {
        uint32_t shimThr = 0;
        ShimQueryTelemetrySummary(&fps, &ms, &shimThr, &effCap, &hdrMode, &rcasMode, &fgMode, pipe, sizeof(pipe));
        if (shimThr > 0) threads = shimThr;
        [self refreshVirtualPadIndicators:ShimOverlayIsVirtualPadEnabled()];
        if (self.hdrTelemetryLabel) {
            NSDictionary *ht = ShimGetAutoHDRTelemetry() ?: @{};
            NSString *stateName = ht[@"state_name"] ?: @"Auto";
            double hr = [ht[@"effective_headroom"] doubleValue];
            NSString *fmt = ht[@"output_pixel_format"] ?: @"BGRA8";
            NSString *tHz = ht[@"target_hz"] ? [NSString stringWithFormat:@"%ldHz", [ht[@"target_hz"] longValue]] : @"--Hz";
            self.hdrTelemetryLabel.text = [NSString stringWithFormat:
                MCLoc(@"实时 HDR: %@ · Headroom %.2fx · 像素 %@ · %@",
                      @"Live HDR: %@ · Headroom %.2fx · %@ · %@"),
                stateName, hr, fmt, tHz];
        }
    } else {
        typedef void (*madeira_perf_fn_t)(float *, float *);
        typedef uint64_t (*madeira_fc_fn_t)(void);
        typedef void (*madeira_size_fn_t)(int32_t *, int32_t *);
        typedef void (*madeira_x86_status_fn_t)(int *, int *, int *, int *, int *, int *, int *);
        static madeira_perf_fn_t perfFn = NULL;
        static madeira_fc_fn_t fcFn = NULL;
        static madeira_size_fn_t sizeFn = NULL;
        static madeira_x86_status_fn_t x86StatusFn = NULL;
        static dispatch_once_t symOnce;
        dispatch_once(&symOnce, ^{
            perfFn = (madeira_perf_fn_t)dlsym(RTLD_DEFAULT, "machbox_madeira_get_live_perf");
            fcFn = (madeira_fc_fn_t)dlsym(RTLD_DEFAULT, "machbox_madeira_frame_count");
            sizeFn = (madeira_size_fn_t)dlsym(RTLD_DEFAULT, "machbox_madeira_get_guest_size");
            x86StatusFn = (madeira_x86_status_fn_t)dlsym(RTLD_DEFAULT, "machbox_madeira_get_x86_pipeline_status");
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
        int upOn = 1, fgOn = 0, fgActive = 0, srcW = 0, srcH = 0, dstW = 0, dstH = 0;
        if (x86StatusFn) {
            x86StatusFn(&upOn, &fgOn, &fgActive, &srcW, &srcH, &dstW, &dstH);
        } else {
            upOn = (self.x86UpscaleSeg ? self.x86UpscaleSeg.selectedSegmentIndex == 1 : YES) ? 1 : 0;
            fgOn = (self.x86FrameGenSwitch ? self.x86FrameGenSwitch.on : NO) ? 1 : 0;
        }
        int showInW = (srcW > 0) ? srcW : gw;
        int showInH = (srcH > 0) ? srcH : gh;
        NSString *resSummary = (upOn && dstW > 0 && dstH > 0)
            ? [NSString stringWithFormat:@"MetalFX %dx%d→%dx%d", showInW, showInH, dstW, dstH]
            : [NSString stringWithFormat:MCLoc(@"原生 %dx%d", @"Native %dx%d"), showInW, showInH];
        NSString *fgSummary = fgActive
            ? MCLoc(@"2×插帧 运行中", @"2× FG ON")
            : (fgOn ? MCLoc(@"2×插帧 待机", @"2× FG Ready") : MCLoc(@"2×插帧 关", @"2× FG Off"));
        NSString *capHint = (effCap >= 60 && fps > 1.0f && fps <= 31.5f)
            ? MCLoc(@"\n（若游戏内仍锁30帧，可开启2×插帧或调高游戏内帧率设置）",
                    @"\n(Game may cap at 30 FPS; enable 2× FG or check in-game settings)")
            : @"";
        MCGamepadBus *gpb = [MCGamepadBus shared];
        NSString *padModeTxt = !gpb.isControlEnabled
            ? @"Pad Off"
            : (gpb.workMode == MCGamepadWorkModeKBM ? @"Pad->KBM" : @"XInput+DInput");
        snprintf(pipe, sizeof(pipe), "%s · %s · %s · Cap %u Hz",
                 resSummary.UTF8String ?: "DXMT",
                 fgSummary.UTF8String ?: "",
                 padModeTxt.UTF8String ?: "XInput+DInput",
                 effCap);
        self.x86GraphicsLabel.text = [NSString stringWithFormat:@"%@ · %@%@", resSummary, fgSummary, capHint];
        [self refreshVirtualPadIndicators:(self.x86VirtualPadView != nil && !self.x86VirtualPadView.hidden)];
    }

    if (self.extMirrorStatusLabel) {
        NSDictionary *ht = ShimGetAutoHDRTelemetry() ?: @{};
        BOOL hasExt = [ht[@"has_external"] boolValue];
        BOOL attached = [ht[@"ext_mirror_attached"] boolValue] || ShimIsExternalMirrorAttached();
        if (hasExt) {
            long ew = [ht[@"ext_w"] longValue];
            long eh = [ht[@"ext_h"] longValue];
            long ehz = [ht[@"ext_hz"] longValue];
            self.extMirrorStatusLabel.text = [NSString stringWithFormat:
                MCLoc(@"外屏已连接：%ld×%ld @ %ldHz · 通道：%@",
                      @"External Connected: %ld×%ld @ %ldHz · Link: %@"),
                ew, eh, ehz, attached ? MCLoc(@"已挂载", @"Active") : MCLoc(@"待挂载", @"Standby")];
        } else {
            self.extMirrorStatusLabel.text = MCLoc(@"外接显示：未检测到 HDMI / AirPlay 副屏（可先预设模式）",
                                                   @"External Display: None detected (mode preference saved)");
        }
    }

    if (self.expanded) {
        MCGamepadBus *gpb = [MCGamepadBus shared];
        self.connectedPadLabel.text = [gpb connectedControllersSummary];
        self.ns2StatusLabel.text = [NSString stringWithFormat:@"NS2 BLE: %@", [gpb ns2StatusSummary]];
    }

    MachBoxThermalLevel lvl = MCThermalGuard.shared.currentThermalLevel;
    NSString *lvlStr = @"OK";
    if (lvl == MB_THERMAL_FAIR) lvlStr = @"Fair";
    else if (lvl == MB_THERMAL_SERIOUS) lvlStr = @"Serious";
    else if (lvl >= MB_THERMAL_CRITICAL) lvlStr = @"Critical";
    [self updateThermalPillWithCelsius:([self isBloodborneEngine] && self.bbLastTemp > 0.1f) ? self.bbLastTemp : -1.0f];

    NSString *fpsCompact = (fps > 0.5f) ? [NSString stringWithFormat:@"%.1f", fps] : @"--";
    NSString *compactMode = [self isBloodborneEngine] ? (self.bbCompactMode ?: @"JIT")
        : ([self isX86Engine] ? @"x86" : @"ARM");
    if ([self isBloodborneEngine]) {
        if (self.bbFiEffective) compactMode = @"2×FI";
        else if (self.bbFiOn) compactMode = @"2×待机";
        else compactMode = self.bbCompactMode ?: @"JIT";
    }
    BOOL x86FgLive = NO;
    if ([self isX86Engine]) {
        typedef void (*madeira_x86_st_t)(int *, int *, int *, int *, int *, int *, int *);
        static madeira_x86_st_t stFn = NULL;
        static dispatch_once_t stOnce;
        dispatch_once(&stOnce, ^{
            stFn = (madeira_x86_st_t)dlsym(RTLD_DEFAULT, "machbox_madeira_get_x86_pipeline_status");
        });
        if (stFn) {
            int u = 0, fo = 0, fa = 0, sw = 0, sh = 0, dw = 0, dh = 0;
            stFn(&u, &fo, &fa, &sw, &sh, &dw, &dh);
            x86FgLive = (fa != 0 && fps > 0.5f);
        }
    }
    if (x86FgLive) {
        const char *pacerEnv = getenv("MADEIRA_FI_ASYNC_PACER");
        BOOL asyncPacer = (!pacerEnv || pacerEnv[0] == '\0' || pacerEnv[0] != '0');
        float nativeFps = asyncPacer ? (fps * 0.5f) : fps;
        float dispFps = asyncPacer ? fps : MIN(120.0f, fps * 2.0f);
        self.compactFpsLabel.text = [NSString stringWithFormat:@"%.0f→%.0f FPS · x86 2×", nativeFps, dispFps];
        self.hudTelemetryLabel.text = [NSString stringWithFormat:@"FPS %.0f→%.0f  ·  x86 2×", nativeFps, dispFps];
    } else {
        self.compactFpsLabel.text = [NSString stringWithFormat:@"%@ FPS · %@", fpsCompact, compactMode];
        if (![self isBloodborneEngine]) {
            self.hudTelemetryLabel.text = [NSString stringWithFormat:@"FPS %.1f  ·  %@", fps, compactMode];
        }
    }
    self.miniPerfBarLabel.text = [NSString stringWithFormat:
        @"%@ FPS · %.1fms · CPU %.0f%% · %.0f/%.0f MB · %@",
        fpsCompact, ms, cpuPct, usedMB, usedMB + availMB, lvlStr];
    self.metricsLabel.text = [NSString stringWithFormat:
        @"FPS: %.1f (%.1f ms) · CPU %.0f%% · %u th · %.0f/%.0f MB",
        fps, ms, cpuPct, threads, usedMB, usedMB + availMB];
    NSString *pipeStr = pipe[0] ? ([NSString stringWithUTF8String:pipe] ?: @"") : @"";
    NSString *fullPipe = pipeStr.length
        ? [NSString stringWithFormat:@"%@ · %@", [self isX86Engine] ? @"x86" : @"ARM", pipeStr]
        : @"Pipeline Active";
    self.pipelineStatusLabel.text = fullPipe;

    if (!self.fullHidden && [self resolvedPerfOverlayMode] == MCPerfOverlayModeFull) {
        [self.fullPerfCardView updateWithFps:fps
                                          ms:ms
                                  cpuPercent:cpuPct
                                     threads:threads
                                   usedMemMB:usedMB
                                  totalMemMB:(usedMB + availMB)
                                thermalLevel:lvl
                                pipelineText:fullPipe];
    }
}

- (void)setExpanded:(BOOL)expanded {
    if (expanded && self.fullHidden) {
        self.fullHidden = NO;
        if (self.onFullHiddenChanged) self.onFullHiddenChanged(NO);
    }
    if (expanded) {
        if (self.x86VirtualPadView && !self.x86VirtualPadView.hidden) {
            if (!self.x86VirtualPadView.previewOnly) {
                self.virtualPadWasVisibleBeforePanel = YES;
                [self.x86VirtualPadView resetToNeutralAndEmit];
                self.x86VirtualPadView.hidden = YES;
                [self refreshVirtualPadIndicators:NO];
            }
        }
    } else if (self.x86VirtualPadView) {
        self.x86VirtualPadView.previewOnly = NO;
        if (self.isBloodborneEngine && self.bbProfileLoaded && self.bbEditedProfile.touch_controls == 0) {
            self.virtualPadWasVisibleBeforePanel = NO;
            self.x86VirtualPadView.editingLayout = NO;
            self.x86VirtualPadView.hidden = YES;
            [self refreshVirtualPadIndicators:NO];
        } else if (self.virtualPadWasVisibleBeforePanel && !self.vpadSuppressedByPhysicalController) {
            self.x86VirtualPadView.hidden = NO;
            [self refreshVirtualPadIndicators:YES];
            self.virtualPadWasVisibleBeforePanel = NO;
        } else {
            self.virtualPadWasVisibleBeforePanel = NO;
        }
    }
    _expanded = expanded;
    [[MCGamepadBus shared] setHudModalOpen:expanded];
    if (expanded) {
        // Slide in from the right edge over 0.22 s with a gentle spring.
        CGFloat off = MAX(self.view.bounds.size.width * 0.5, 320.0);
        self.panelView.transform = CGAffineTransformMakeTranslation(off, 0.0);
    }
    [self refreshOverlayVisibilityState];
    if (expanded) {
        __weak typeof(self) weakSelf = self;
        [UIView animateWithDuration:0.22 delay:0.0 usingSpringWithDamping:0.88 initialSpringVelocity:0.2
                            options:UIViewAnimationOptionCurveEaseOut animations:^{
            weakSelf.panelView.transform = CGAffineTransformIdentity;
        } completion:nil];
    } else {
        self.panelView.transform = CGAffineTransformIdentity;
    }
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

- (void)refreshArmPresetHighlight {
    NSInteger u = self.armUpscaleSeg.selectedSegmentIndex;
    NSInteger c = self.fpsSeg.selectedSegmentIndex;
    BOOL f = self.frameGenSwitch.isOn;
    // fpsSeg: 0=Auto, 1=30, 2=60, 3=80, 4=120, 5=Unlimited
    NSInteger matchPreset = -1;
    if (u == 1 && c == 4 && !f) matchPreset = 0;
    else if (u == 3 && c == 2 && f) matchPreset = 3;
    else if (c == 2 && f) matchPreset = 1;
    else if (c == 1 && f) matchPreset = 2;
    for (NSInteger i = 0; i < (NSInteger)self.presetButtons.count; i++) {
        UIButton *pb = self.presetButtons[(NSUInteger)i];
        BOOL sel = (i == matchPreset);
        pb.backgroundColor = sel
            ? [UIColor colorWithRed:0.14 green:0.52 blue:0.48 alpha:0.95]
            : [UIColor colorWithWhite:1.0 alpha:0.10];
    }
}

- (void)onArmPresetTapped:(UIButton *)sender {
    if ([self isX86Engine]) return;
    NSInteger idx = sender.tag;
    if (idx == 0) {
        self.armUpscaleSeg.selectedSegmentIndex = 1; // off
        self.rcasSeg.selectedSegmentIndex = 0;
        self.fpsSeg.selectedSegmentIndex = 4; // 120
        self.frameGenSwitch.on = NO;
    } else if (idx == 1) {
        self.fpsSeg.selectedSegmentIndex = 2; // 60
        self.frameGenSwitch.on = YES;
    } else if (idx == 2) {
        self.fpsSeg.selectedSegmentIndex = 1; // 30
        self.frameGenSwitch.on = YES;
    } else if (idx == 3) {
        self.armUpscaleSeg.selectedSegmentIndex = 3; // balanced
        self.rcasSeg.selectedSegmentIndex = 1; // med
        self.fpsSeg.selectedSegmentIndex = 2; // 60
        self.frameGenSwitch.on = YES;
    }
    [self onArmUpscaleChanged:self.armUpscaleSeg];
    [self onRcasChanged:self.rcasSeg];
    [self onFpsSegChanged:self.fpsSeg];
    [self onFrameGenChanged:self.frameGenSwitch];
    [self refreshArmPresetHighlight];
}

- (void)onTapApplyDeviceRecommendation {
    if ([self isX86Engine] || [self isBloodborneEngine]) return;
    NSDictionary *ht = ShimGetAutoHDRTelemetry() ?: @{};
    self.armUpscaleSeg.selectedSegmentIndex = 0; // auto
    NSString *recSharp = [ht[@"rec_sharpness"] description] ?: @"off";
    self.rcasSeg.selectedSegmentIndex = [recSharp isEqualToString:@"high"] ? 2 : ([recSharp isEqualToString:@"medium"] ? 1 : 0);
    self.temporalPassthroughSwitch.on = YES;
    NSString *recHdr = [ht[@"rec_auto_hdr"] description] ?: @"pumbo";
    self.hdrModeSeg.selectedSegmentIndex = [recHdr isEqualToString:@"off"] ? 0 : ([recHdr isEqualToString:@"nhdr"] ? 1 : ([recHdr isEqualToString:@"bt2446a"] ? 3 : 2));
    self.debandSeg.selectedSegmentIndex = 1; // low
    self.spatialAudioSeg.selectedSegmentIndex = 0; // auto
    long tgtHz = [ht[@"target_hz"] longValue];
    self.fpsSeg.selectedSegmentIndex = (tgtHz >= 100) ? 0 : 2;
    self.frameGenSwitch.on = NO;

    [self onArmUpscaleChanged:self.armUpscaleSeg];
    [self onRcasChanged:self.rcasSeg];
    [self onTemporalPassthroughChanged:self.temporalPassthroughSwitch];
    [self onHdrModeSegChanged:self.hdrModeSeg];
    [self onDebandChanged:self.debandSeg];
    [self onSpatialAudioChanged:self.spatialAudioSeg];
    [self onFpsSegChanged:self.fpsSeg];
    [self onFrameGenChanged:self.frameGenSwitch];
    [self refreshArmPresetHighlight];
    [self showToast:MCLoc(@"已应用本机设备推荐画质方案", @"Applied device recommendation")];
}

- (void)onFpsSegChanged:(UISegmentedControl *)seg {
    /* BB owns frame pacing inside libBloodborneEngine (BB_FPS_LIMIT + native
       uncap/delta hooks + MetalFX FI). Never touch the host shim/thermal cap here. */
    if ([self isBloodborneEngine]) return;
    // 0=Auto, 1=30, 2=60, 3=80, 4=120, 5=Unlimited(0)
    static const int32_t caps[] = {-1, 30, 60, 80, 120, 0};
    NSInteger idx = MAX(0, MIN(5, seg.selectedSegmentIndex));
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if (idx == 0) {
        [ud setObject:@"auto" forKey:@"MCFrameCap"];
        if (self.gameId.length) {
            NSMutableDictionary *perGame = [[ud dictionaryForKey:@"MCPerGameFrameCaps"] mutableCopy] ?: [NSMutableDictionary dictionary];
            perGame[self.gameId] = @"auto";
            [ud setObject:perGame forKey:@"MCPerGameFrameCaps"];
        }
        [ud synchronize];
        if (![self isX86Engine]) {
            ShimSetGraphicsControls(60, -1, -1, -1);
            ShimEnhancerReloadSettings();
        }
        [MCThermalGuard.shared setUserTargetFps:60 persistForGameId:nil];
    } else {
        int32_t cap = caps[idx];
        [ud setObject:[NSString stringWithFormat:@"%d", cap] forKey:@"MCFrameCap"];
        [ud synchronize];
        if (cap > 0) {
            [MCThermalGuard.shared setUserTargetFps:(uint32_t)cap persistForGameId:self.gameId];
        } else if (self.gameId.length) {
            NSMutableDictionary *perGame = [[ud dictionaryForKey:@"MCPerGameFrameCaps"] mutableCopy] ?: [NSMutableDictionary dictionary];
            perGame[self.gameId] = @"0";
            [ud setObject:perGame forKey:@"MCPerGameFrameCaps"];
            [ud synchronize];
        }
        if (![self isX86Engine]) {
            ShimSetGraphicsControls(cap, -1, -1, -1);
            ShimEnhancerReloadSettings();
        }
    }
    [self refreshArmPresetHighlight];
    [self refreshLiveMetrics];
}

- (void)onX86ResChanged:(UISegmentedControl *)seg {
    static NSString *const keys[] = {@"540p", @"720p", @"900p", @"1080p"};
    NSInteger idx = MAX(0, MIN(3, seg.selectedSegmentIndex));
    NSString *val = keys[(NSUInteger)idx];
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setObject:val forKey:@"MCX86RenderRes"];
    [ud synchronize];
    [self showToast:[NSString stringWithFormat:MCLoc(@"渲染分辨率已设为 %@（下次启动生效）",
                                                     @"Render resolution set to %@ (next launch)"), val]];
    [self refreshLiveMetrics];
}

- (void)onX86UpscaleChanged:(UISegmentedControl *)seg {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setBool:(seg.selectedSegmentIndex == 1) forKey:@"MCX86MetalFxUpscale"];
    [ud synchronize];
    [self refreshLiveMetrics];
}

- (void)onX86FrameGenChanged:(UISwitch *)sw {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *fgMap = [[ud dictionaryForKey:@"MCX86FrameGenPerGame"] mutableCopy]
        ?: [NSMutableDictionary dictionary];
    NSString *gid = self.gameId.length ? self.gameId : @"__x86_default__";
    fgMap[gid] = @(sw.on);
    [ud setObject:fgMap forKey:@"MCX86FrameGenPerGame"];
    [ud removeObjectForKey:@"MCX86FrameGen"];
    [ud synchronize];
    [self showToast:(sw.on
        ? MCLoc(@"此游戏 2× 插帧已开启（实时生效）", @"Per-game 2× Frame Gen enabled (live)")
        : MCLoc(@"此游戏 2× 插帧已关闭（原生帧率直出）", @"Per-game 2× Frame Gen disabled (native FPS)"))];
    [self refreshLiveMetrics];
}

- (void)onX86RcasChanged:(UISegmentedControl *)seg {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setInteger:MAX(0, MIN(2, seg.selectedSegmentIndex)) forKey:@"MCX86RcasMode"];
    [ud synchronize];
    [self refreshLiveMetrics];
}

- (void)onX86HdrChanged:(UISegmentedControl *)seg {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setBool:(seg.selectedSegmentIndex == 1) forKey:@"MCX86AutoHdr"];
    [ud synchronize];
    [self refreshLiveMetrics];
}

- (void)onX86PerfTierChanged:(UISegmentedControl *)seg {
    static NSString *const keys[] = {@"auto", @"fast", @"strict"};
    static NSString *const labelsZh[] = {@"自动最优", @"极速帧率 (关TSO)", @"严格兼容 (开TSO+mtrack)"};
    static NSString *const labelsEn[] = {@"Auto Optimal", @"Max Speed (NoTSO)", @"Strict Compat (TSO+mtrack)"};
    NSInteger idx = MAX(0, MIN(2, seg.selectedSegmentIndex));
    NSString *val = keys[(NSUInteger)idx];
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setObject:val forKey:@"MCX86PerfTier"];
    if (self.gameId.length) {
        NSMutableDictionary *map = [[ud dictionaryForKey:@"MCPerGameX86PerfTiers"] mutableCopy] ?: [NSMutableDictionary dictionary];
        map[self.gameId] = val;
        [ud setObject:map forKey:@"MCPerGameX86PerfTiers"];
    }
    [ud synchronize];
    [self showToast:[NSString stringWithFormat:MCLoc(@"已切换转译档位：%@（下次启动生效）",
                                                     @"Translation tier: %@ (next launch)"),
                     MCLoc(labelsZh[(NSUInteger)idx], labelsEn[(NSUInteger)idx])]];
}

- (void)onThermalSwitchChanged:(UISwitch *)sw {
    MCThermalGuard.shared.guardEnabled = sw.on;
    [self refreshLiveMetrics];
}

- (void)onArmUpscaleChanged:(UISegmentedControl *)seg {
    if ([self isX86Engine] || [self isBloodborneEngine]) return;
    static NSString *const keys[] = {@"auto", @"off", @"quality", @"balanced", @"performance"};
    NSInteger idx = MAX(0, MIN(4, seg.selectedSegmentIndex));
    unsetenv("SHIM_UPSCALE_MODE");
    [NSUserDefaults.standardUserDefaults setObject:keys[(NSUInteger)idx] forKey:@"MCUpscaleMode"];
    [NSUserDefaults.standardUserDefaults synchronize];
    ShimEnhancerReloadSettings();
    [self refreshArmPresetHighlight];
    [self refreshLiveMetrics];
}

- (void)onTemporalPassthroughChanged:(UISwitch *)sw {
    if ([self isX86Engine] || [self isBloodborneEngine]) return;
    [NSUserDefaults.standardUserDefaults setBool:sw.on forKey:@"MCNativeMetalFXPassthrough"];
    [NSUserDefaults.standardUserDefaults synchronize];
    ShimEnhancerReloadSettings();
    [self refreshLiveMetrics];
}

- (void)onHdrModeSegChanged:(UISegmentedControl *)seg {
    if ([self isX86Engine] || [self isBloodborneEngine]) return;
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
    if ([self isX86Engine] || [self isBloodborneEngine]) return;
    static NSString *const keys[] = {@"off", @"low", @"medium"};
    NSInteger idx = MAX(0, MIN(2, seg.selectedSegmentIndex));
    unsetenv("SHIM_DEBAND_MODE");
    [NSUserDefaults.standardUserDefaults setObject:keys[(NSUInteger)idx] forKey:@"MCDebandMode"];
    [NSUserDefaults.standardUserDefaults synchronize];
    ShimEnhancerReloadSettings();
    [self refreshLiveMetrics];
}

- (void)onRcasChanged:(UISegmentedControl *)seg {
    if ([self isX86Engine] || [self isBloodborneEngine]) return;
    static NSString *const keys[] = {@"off", @"medium", @"high"};
    NSInteger idx = MAX(0, MIN(2, seg.selectedSegmentIndex));
    unsetenv("SHIM_SHARPNESS_MODE");
    [NSUserDefaults.standardUserDefaults setObject:keys[(NSUInteger)idx] forKey:@"MCSharpnessMode"];
    [NSUserDefaults.standardUserDefaults synchronize];
    ShimSetGraphicsControls(-1, -1, (int)idx, -1);
    ShimEnhancerReloadSettings();
    [MCThermalGuard.shared syncControlBlockNow];
    [self refreshLiveMetrics];
}

- (void)onFrameGenChanged:(UISwitch *)sw {
    if ([self isX86Engine] || [self isBloodborneEngine]) return;
    [NSUserDefaults.standardUserDefaults setObject:(sw.on ? @"2x" : @"off") forKey:@"MCFrameGenMode"];
    [NSUserDefaults.standardUserDefaults synchronize];
    ShimSetGraphicsControls(-1, -1, -1, sw.on ? 1 : 0);
    ShimEnhancerReloadSettings();
    [MCThermalGuard.shared syncControlBlockNow];
    [self refreshArmPresetHighlight];
    [self refreshLiveMetrics];
}

- (void)onExtMirrorChanged:(UISegmentedControl *)seg {
    static NSString *const keys[] = {@"off", @"mirror", @"tv_only"};
    NSInteger idx = MAX(0, MIN(2, seg.selectedSegmentIndex));
    [NSUserDefaults.standardUserDefaults setObject:keys[(NSUInteger)idx] forKey:@"MCExternalMirrorMode"];
    [NSUserDefaults.standardUserDefaults synchronize];
    ShimEnhancerReloadSettings();
    ShimRefreshScreenSnapshotNow();
    [self refreshLiveMetrics];
}

- (void)onTapOpenMirrorWindow {
    NSUserActivity *act = [[NSUserActivity alloc] initWithActivityType:@"com.macosgametoios.maccontainer.externalMirror"];
    act.title = MCLoc(@"MachBox 外屏 HDR 镜像", @"MachBox External HDR Mirror");
    UISceneSessionActivationRequest *req = [UISceneSessionActivationRequest request];
    req.userActivity = act;
    __weak typeof(self) weakSelf = self;
    [UIApplication.sharedApplication activateSceneSessionForRequest:req errorHandler:^(NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (err) {
                [weakSelf showToast:err.localizedDescription];
            } else {
                ShimRefreshScreenSnapshotNow();
                [weakSelf refreshLiveMetrics];
            }
        });
    }];
}

- (void)onSpatialAudioChanged:(UISegmentedControl *)seg {
    static NSString *const keys[] = {@"auto", @"native", @"off"};
    NSInteger idx = MAX(0, MIN(2, seg.selectedSegmentIndex));
    [NSUserDefaults.standardUserDefaults setObject:keys[(NSUInteger)idx] forKey:@"MCSpatialAudioMode"];
    [NSUserDefaults.standardUserDefaults synchronize];
    ShimAudioReloadSettings();
    [MCThermalGuard.shared syncControlBlockNow];
}

- (void)onHeadTrackingChanged:(UISwitch *)sw {
    [NSUserDefaults.standardUserDefaults setBool:sw.on forKey:@"MCHeadTrackingEnabled"];
    [NSUserDefaults.standardUserDefaults synchronize];
    ShimAudioReloadSettings();
    [MCThermalGuard.shared syncControlBlockNow];
}

- (void)showToast:(NSString *)text duration:(NSTimeInterval)secs {
    if (self.view.window) self.view.window.hidden = NO;
    self.toastLabel.text = [NSString stringWithFormat:@"  %@  ", text];
    self.toastLabel.hidden = NO;
    [self updatePassthroughWindowIdleVisibility];
    NSString *captured = [text copy];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(secs * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if ([self.toastLabel.text containsString:captured]) {
            self.toastLabel.hidden = YES;
            [self updatePassthroughWindowIdleVisibility];
        }
    });
}

- (void)showToast:(NSString *)text {
    [self showToast:text duration:1.5];
}

- (NSDictionary * _Nullable)loadCurrentGameManifest {
    if (!self.workingDir.length) return nil;
    NSData *md = [NSData dataWithContentsOfFile:[self.workingDir stringByAppendingPathComponent:@"game_manifest.json"]];
    if (!md.length) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:md options:0 error:nil];
    return [obj isKindOfClass:NSDictionary.class] ? (NSDictionary *)obj : nil;
}

- (void)refreshHudSteamCloudBar {
    if (!self.hudSteamCloudBar) return;
    NSDictionary *man = [self loadCurrentGameManifest];
    MCSteamCloudManager *mgr = [MCSteamCloudManager shared];
    NSString *appId = man ? [mgr steamAppIdFromManifest:man] : nil;
    if (!appId.length) {
        self.hudSteamCloudBar.hidden = YES;
        return;
    }
    self.hudSteamCloudBar.hidden = NO;
    NSDictionary *cached = [mgr cachedStatusForGameDir:self.workingDir manifest:man];
    BOOL signedIn = ([mgr activeSteamSessionJSON].length > 0 || [mgr hasMockGatewayConfigured]);
    self.hudSteamCloudLabel.text = [mgr formattedStatusBarTextForPayload:cached signedIn:signedIn];
}

- (void)onTapHudSteamCloudSync {
    NSDictionary *man = [self loadCurrentGameManifest];
    if (!man || !self.workingDir.length) return;
    self.hudSteamCloudSyncBtn.enabled = NO;
    self.hudSteamCloudLabel.text = MCLoc(@"Steam 云存档：同步中...", @"Steam Cloud: Syncing...");
    NSString *wDir = [self.workingDir copy];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        MCSteamCloudResolution pol = [[MCSteamCloudManager shared] envConflictPolicy];
        if (pol == MCSteamCloudResolutionPrompt) pol = MCSteamCloudResolutionPreferCloud;
        NSDictionary *res = [[MCSteamCloudManager shared] executeSyncForGameDir:wDir
                                                                       manifest:man
                                                                      direction:@"auto"
                                                                         policy:pol];
        BOOL ok = [res[@"ok"] boolValue];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ss = weakSelf;
            if (!ss) return;
            ss.hudSteamCloudSyncBtn.enabled = YES;
            [ss refreshHudSteamCloudBar];
            [ss showToast:ok ? MCLoc(@"Steam 云同步完成", @"Steam Cloud synced") : ([res[@"error"] description] ?: @"Sync failed") duration:2.2];
        });
    });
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
        if (self.workingDir.length > 0) {
            NSMutableDictionary *man = [@{@"id": self.gameId ?: @"steam_game", @"execution_mode": self.modeStr ?: @""} mutableCopy];
            NSData *md = [NSData dataWithContentsOfFile:[self.workingDir stringByAppendingPathComponent:@"game_manifest.json"]];
            if (md) {
                id obj = [NSJSONSerialization JSONObjectWithData:md options:0 error:nil];
                if ([obj isKindOfClass:NSDictionary.class]) [man addEntriesFromDictionary:obj];
            }
            [[MCSteamCloudManager shared] pushSyncForGameDir:self.workingDir
                                                    manifest:man
                                                      reason:@"hud_quick_sync"
                                                  completion:^(__unused BOOL ok, NSString *cloudMsg) {
                if (cloudMsg.length) [self showToast:cloudMsg duration:2.5];
            }];
        }
    });
}

- (void)buildSteamFriendsTabInto:(UIStackView *)page {
    [page addArrangedSubview:[self makeSectionLabel:MCLoc(@"👥 Steam 好友与联机（无毛玻璃抽屉）", @"👥 Steam Friends & Online")]];

    MCSteamRuntimeMode mode = [[MCSteamOnlineHostManager shared] runtimeModeForGameId:self.gameId ?: @"default"];
    UILabel *st = [UILabel new];
    st.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    st.textColor = [UIColor colorWithRed:0.62 green:0.86 blue:0.98 alpha:1.0];
    st.numberOfLines = 0;
    st.text = [NSString stringWithFormat:MCLoc(@"当前：%@ · 已阻断 steamwebhelper.exe & Overlay\n点击下方按钮可接受 +connect_lobby 房间邀请或回复聊天。",
                                               @"Mode: %@ · steamwebhelper.exe & Overlay blocked\nAccept +connect_lobby invites or reply to chat below."),
               [[MCSteamOnlineHostManager shared] displayNameForMode:mode]];
    self.steamFriendsStatusLabel = st;
    [page addArrangedSubview:st];

    UIStackView *list = [UIStackView new];
    list.axis = UILayoutConstraintAxisVertical;
    list.spacing = 6;
    self.steamFriendsListStack = list;
    [page addArrangedSubview:list];

    UIStackView *btnRow = [UIStackView new];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.spacing = 8;
    btnRow.distribution = UIStackViewDistributionFillEqually;

    UIButton *acceptBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    acceptBtn.backgroundColor = [UIColor colorWithRed:0.15 green:0.44 blue:0.32 alpha:1.0];
    acceptBtn.layer.cornerRadius = 10;
    [acceptBtn.heightAnchor constraintEqualToConstant:36].active = YES;
    [acceptBtn setTitle:MCLoc(@"接受房间邀请", @"Join Lobby") forState:UIControlStateNormal];
    [acceptBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    acceptBtn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    [acceptBtn addTarget:self action:@selector(onTapAcceptLobbyInvite) forControlEvents:UIControlEventTouchUpInside];

    UIButton *inviteBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    inviteBtn.backgroundColor = [UIColor colorWithRed:0.18 green:0.34 blue:0.56 alpha:1.0];
    inviteBtn.layer.cornerRadius = 10;
    [inviteBtn.heightAnchor constraintEqualToConstant:36].active = YES;
    [inviteBtn setTitle:MCLoc(@"发送邀请", @"Send Invite") forState:UIControlStateNormal];
    [inviteBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    inviteBtn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    [inviteBtn addTarget:self action:@selector(onTapSendLobbyInvite) forControlEvents:UIControlEventTouchUpInside];

    [btnRow addArrangedSubview:acceptBtn];
    [btnRow addArrangedSubview:inviteBtn];
    [page addArrangedSubview:btnRow];

    UIButton *replyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    replyBtn.backgroundColor = [UIColor colorWithRed:0.20 green:0.24 blue:0.34 alpha:1.0];
    replyBtn.layer.cornerRadius = 10;
    [replyBtn.heightAnchor constraintEqualToConstant:36].active = YES;
    [replyBtn setTitle:MCLoc(@"⌨️ 快捷聊天回复（内置悬浮键盘）", @"⌨️ Quick Chat (Floating Keyboard)") forState:UIControlStateNormal];
    [replyBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    replyBtn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    [replyBtn addTarget:self action:@selector(onTapSteamChatKeyboard) forControlEvents:UIControlEventTouchUpInside];
    [page addArrangedSubview:replyBtn];

    [self reloadSteamFriendsListRows];
}

- (void)reloadSteamFriendsListRows {
    if (!self.steamFriendsListStack) return;
    for (UIView *v in [self.steamFriendsListStack.arrangedSubviews copy]) {
        [self.steamFriendsListStack removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    NSArray<NSDictionary *> *friends = [[MCSteamOnlineHostManager shared] cachedFriends];
    if (friends.count == 0) {
        UILabel *empty = [UILabel new];
        empty.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
        empty.layer.cornerRadius = 10;
        empty.clipsToBounds = YES;
        empty.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
        empty.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
        empty.textAlignment = NSTextAlignmentCenter;
        empty.text = MCLoc(@"暂无在线好友 · 离线桥接 0 后台开销", @"No online friends · OfflineBridge 0 daemon overhead");
        [empty.heightAnchor constraintEqualToConstant:40].active = YES;
        [self.steamFriendsListStack addArrangedSubview:empty];
        return;
    }
    for (NSDictionary *f in friends) {
        UILabel *row = [UILabel new];
        row.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
        row.layer.cornerRadius = 10;
        row.clipsToBounds = YES;
        row.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
        row.textColor = UIColor.whiteColor;
        row.text = [NSString stringWithFormat:@"  ● %@  ·  %@", f[@"name"] ?: @"Friend", f[@"status"] ?: @"Online"];
        [row.heightAnchor constraintEqualToConstant:36].active = YES;
        [self.steamFriendsListStack addArrangedSubview:row];
    }
}

- (void)onTapAcceptLobbyInvite {
    NSString *lobby = self.pendingInviteLobbyId.length ? self.pendingInviteLobbyId : @"";
    if (!lobby.length) {
        [self showToast:MCLoc(@"当前无待处理房间邀请", @"No pending lobby invite")];
        return;
    }
    [[MCSteamOnlineHostManager shared] acceptLobbyInvite:lobby forFriend:self.pendingInviteSender];
    [self showToast:[NSString stringWithFormat:MCLoc(@"已投递 +connect_lobby %@", @"Dispatched +connect_lobby %@"), lobby] duration:2.5];
    self.pendingInviteLobbyId = nil;
}

- (void)onTapSendLobbyInvite {
    [[MCSteamOnlineHostManager shared] sendLobbyInviteToSteamId:@"0" lobbyId:@"local_lobby"];
    [self showToast:MCLoc(@"已向好友发送联机邀请", @"Lobby invite queued") duration:2.0];
}

- (void)onTapSteamChatKeyboard {
    if (!self.builtinKbdView) return;
    self.builtinKbdView.hidden = NO;
    self.builtinKbdView.alpha = 1.0;
    self.builtinKbdView.transform = CGAffineTransformIdentity;
    [self.view bringSubviewToFront:self.builtinKbdView];
    [self.view bringSubviewToFront:self.panelView];
    [self.view bringSubviewToFront:self.toastLabel];
    [self positionBuiltinKeyboardAvoidingCapsule];
    [self showToast:MCLoc(@"已唤起内置悬浮键盘进行聊天回复", @"Floating keyboard ready for chat reply") duration:2.0];
}

- (void)onTapOpenWorkshop {
    MCHudPassthroughWindow *hudWin = [self.view.window isKindOfClass:MCHudPassthroughWindow.class]
        ? (MCHudPassthroughWindow *)self.view.window
        : nil;
    hudWin.modalPresented = YES;
    MCSteamWorkshopViewController *ws = [MCSteamWorkshopViewController new];
    uint32_t wsAppId = (uint32_t)strtoul((self.gameId ?: @"0").UTF8String, NULL, 10);
    if (self.workingDir.length > 0) {
        NSData *md = [NSData dataWithContentsOfFile:[self.workingDir stringByAppendingPathComponent:@"game_manifest.json"]];
        if (md) {
            id obj = [NSJSONSerialization JSONObjectWithData:md options:0 error:nil];
            if ([obj isKindOfClass:NSDictionary.class]) {
                NSString *sid = [[MCSteamCloudManager shared] steamAppIdFromManifest:obj];
                if (sid.length) wsAppId = (uint32_t)strtoul(sid.UTF8String, NULL, 10);
            }
        }
    }
    ws.appId = wsAppId;
    ws.gameTitle = self.gameTitle ?: @"Steam Game";
    ws.gameDir = self.workingDir ?: NSTemporaryDirectory();
    ws.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:ws animated:YES completion:nil];
}

- (void)onSteamOnlineIncomingNotification:(NSNotification *)n {
    NSDictionary *info = n.userInfo ?: @{};
    NSString *type = [info[@"type"] description] ?: @"chat";
    NSString *sender = [info[@"sender"] description] ?: @"Friend";
    NSString *lobby = [info[@"lobby_id"] description] ?: @"";
    NSString *msg = [info[@"message"] description] ?: @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([type isEqualToString:@"invite"] && lobby.length) {
            self.pendingInviteLobbyId = lobby;
            self.pendingInviteSender = sender;
            [self showToast:[NSString stringWithFormat:MCLoc(@"🎮 %@ 邀请加入房间 (+connect_lobby %@)", @"🎮 %@ invited you (+connect_lobby %@)"), sender, lobby]
                   duration:3.5];
        } else {
            [self showToast:[NSString stringWithFormat:@"💬 %@: %@", sender, msg] duration:3.0];
        }
        [self reloadSteamFriendsListRows];
    });
}

- (void)positionBuiltinKeyboardAvoidingCapsule {
    if (!self.builtinKbdView || self.builtinKbdView.hidden) return;
    [self.view layoutIfNeeded];
    [self.builtinKbdView clampToSuperviewSafeArea];
    if (!self.unifiedCapsuleView || self.unifiedCapsuleView.hidden) return;

    CGRect capFrame = [self.unifiedCapsuleView convertRect:self.unifiedCapsuleView.bounds toView:self.view];
    CGRect kbdFrame = self.builtinKbdView.frame;
    CGRect expandedCap = CGRectInset(capFrame, -6.0, -6.0);
    if (!CGRectIntersectsRect(kbdFrame, expandedCap)) return;

    CGRect safe = self.view.safeAreaLayoutGuide.layoutFrame;
    if (safe.size.width <= 0.0 || safe.size.height <= 0.0) safe = self.view.bounds;
    CGFloat minY = CGRectGetMinY(safe) + 4.0;
    CGFloat maxY = MAX(minY, CGRectGetMaxY(safe) - kbdFrame.size.height - 4.0);
    CGFloat belowY = CGRectGetMaxY(capFrame) + 8.0;
    CGFloat aboveY = CGRectGetMinY(capFrame) - kbdFrame.size.height - 8.0;
    CGFloat targetY = kbdFrame.origin.y;
    if (belowY <= maxY) {
        targetY = belowY;
    } else if (aboveY >= minY) {
        targetY = aboveY;
    } else {
        targetY = maxY;
    }
    CGFloat dy = targetY - kbdFrame.origin.y;
    if (fabs(dy) > 0.5) {
        self.builtinKbdView.transform = CGAffineTransformTranslate(self.builtinKbdView.transform, 0.0, dy);
        [self.builtinKbdView clampToSuperviewSafeArea];
    }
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
            [self positionBuiltinKeyboardAvoidingCapsule];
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
        self.builtinKbdView.transform = CGAffineTransformIdentity;
        [self.view bringSubviewToFront:self.builtinKbdView];
        [self.view bringSubviewToFront:self.unifiedCapsuleView];
        [self positionBuiltinKeyboardAvoidingCapsule];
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
            self.builtinKbdView.transform = CGAffineTransformIdentity;
            [self.view bringSubviewToFront:self.builtinKbdView];
            [self.view bringSubviewToFront:self.unifiedCapsuleView];
            [self positionBuiltinKeyboardAvoidingCapsule];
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
    /* The old 2pt cyan row outline was the "focus frame" left over from the 5-tab panel.
       The redesigned drawer marks the active choice with the segment/switch state only;
       gamepad navigation still moves focusRow, but it no longer paints any outline. */
    for (UIView *v in self.focusableRows) {
        v.layer.borderWidth = 0.0;
        v.layer.borderColor = UIColor.clearColor.CGColor;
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
@property (nonatomic) BOOL prevHotkeyPressed;
@property (nonatomic) BOOL prevLbPressed;
@property (nonatomic) BOOL prevRbPressed;
@property (nonatomic) BOOL prevUpPressed;
@property (nonatomic) BOOL prevDownPressed;
@property (nonatomic) BOOL prevLeftPressed;
@property (nonatomic) BOOL prevRightPressed;
@property (nonatomic) BOOL prevAPressed;
@property (nonatomic) BOOL prevBPressed;
@property (nonatomic, readwrite) CFTimeInterval lastFullHideRevealMediaTime;
@property (nonatomic, strong, nullable) MCBloodborneHUDContext *pendingBBContext;
- (void)scheduleSelfTestForVC:(MCUnifiedHUDViewController *)vc;
- (void)scheduleUITestForVC:(MCUnifiedHUDViewController *)vc;
- (void)scheduleAutoConfirmForVC:(MCUnifiedHUDViewController *)vc;
- (void)scheduleFIToggleTestForVC:(MCUnifiedHUDViewController *)vc;
- (void)scheduleLodTestForVC:(MCUnifiedHUDViewController *)vc;
- (void)scheduleFpsTestForVC:(MCUnifiedHUDViewController *)vc;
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
    BOOL bothSticksNow = NO;
    BOOL lbNow = NO, rbNow = NO, homeNow = NO;
    BOOL upNow = NO, downNow = NO, leftNow = NO, rightNow = NO, aNow = NO, bNow = NO;

    for (GCController *c in GCController.controllers) {
        GCExtendedGamepad *gp = c.extendedGamepad;
        if (gp) {
            if (gp.leftThumbstickButton.isPressed && gp.rightThumbstickButton.isPressed) {
                bothSticksNow = YES;
            }
            if (gp.leftShoulder.isPressed) lbNow = YES;
            if (gp.rightShoulder.isPressed) rbNow = YES;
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

    NSString *hk = ([NSUserDefaults.standardUserDefaults stringForKey:kMCHudGamepadHotkeyKey] ?: @"l3r3").lowercaseString;
    BOOL isL3R3Mode = [hk isEqualToString:@"l3r3"];
    BOOL isRbMode = [hk isEqualToString:@"rb"];
    BOOL isLbRbMode = [hk isEqualToString:@"lbrb"];
    BOOL isHomeMode = [hk isEqualToString:@"home"];
    BOOL isOffMode = [hk isEqualToString:@"off"];

    if (!isOffMode) {
        if (isHomeMode) {
            if (homeNow && !self.prevHomePressed) {
                if (self.hudVC.fullHidden) [self revealFromFullHideIfNeeded];
                else [self toggleHUD];
            }
        } else {
            // Guide/Home always acts as secondary reveal/toggle unless hotkey is off.
            if (homeNow && !self.prevHomePressed) {
                if (self.hudVC.fullHidden) [self revealFromFullHideIfNeeded];
                else [self toggleHUD];
            }
            if (isRbMode) {
                if (rbNow && !self.prevRbPressed) {
                    if (self.hudVC.fullHidden) [self revealFromFullHideIfNeeded];
                    else [self toggleHUD];
                }
            } else if (isLbRbMode) {
                BOOL lbrbNow = lbNow && rbNow;
                if (lbrbNow && !self.prevHotkeyPressed) {
                    if (self.hudVC.fullHidden) [self revealFromFullHideIfNeeded];
                    else [self toggleHUD];
                }
                self.prevHotkeyPressed = lbrbNow;
            }
        }
    }
    self.prevHomePressed = homeNow;

    NSTimeInterval now = CACurrentMediaTime();
    // L3+R3 hold always wakes fullHidden HUD and acts as main toggle when l3r3 mode is active.
    if (bothSticksNow && (!isOffMode || self.hudVC.fullHidden)) {
        if (self.bothSticksHeldStart == 0) {
            self.bothSticksHeldStart = now;
        } else if (!self.comboTriggered && (now - self.bothSticksHeldStart) >= 0.35) {
            self.comboTriggered = YES;
            if (self.hudVC.fullHidden) {
                [self revealFromFullHideIfNeeded];
            } else if (isL3R3Mode) {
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
        if (!isRbMode && !isLbRbMode) {
            if (lbNow && !self.prevLbPressed) {
                [self.hudVC switchToTabIndex:self.hudVC.activeHudTab - 1];
            }
            if (rbNow && !self.prevRbPressed) {
                [self.hudVC switchToTabIndex:self.hudVC.activeHudTab + 1];
            }
        }
        if (aNow && !self.prevAPressed) [self.hudVC handleHudPadConfirm];
        if (bNow && !self.prevBPressed) [self hideHUD];
    }
    self.prevLbPressed = lbNow;
    self.prevRbPressed = rbNow;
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
    /* The HUD hotkey hold is 0.35 s; 10 Hz polling is enough for the combo and menu edges and
       halves the idle GCController.controllers scan while the game is running. */
    self.comboPollTimer = [NSTimer scheduledTimerWithTimeInterval:0.10 repeats:YES block:^(__unused NSTimer *t) {
        [weakSelf pollGamepadMenuAndComboTick];
    }];
}

- (void)configureBloodborneContext:(MCBloodborneHUDContext *)context {
    self.pendingBBContext = context;
    if ([NSThread isMainThread]) {
        if (self.hudVC) [self.hudVC applyBloodborneContext:context];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.hudVC) [self.hudVC applyBloodborneContext:context];
        });
    }
}

- (void)updateBloodborneAudioRouteMaxChannels:(uint32_t)routeMaxCh {
    self.pendingBBContext.audioRouteMaxChannels = routeMaxCh ?: 2u;
    if ([NSThread isMainThread]) {
        [self.hudVC updateBloodborneAudioRouteMaxChannels:routeMaxCh];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.hudVC updateBloodborneAudioRouteMaxChannels:routeMaxCh];
        });
    }
}

- (void)presentNativeTextPromptWithActive:(BOOL)active
                                   prompt:(nullable NSString *)prompt
                              initialText:(nullable NSString *)initialText {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.hudVC presentNativeTextPromptWithActive:active prompt:prompt initialText:initialText];
    });
}

/* Test-only cold-start FI toggle: MC_BB_FI_TEST_TOGGLES="35:1,80:0,85:1" drives the real
 * HUD switch callback -> MCBloodborneHUDContext.setMetalFxFiFn -> bridge -> engine. */
- (void)scheduleFIToggleTestForVC:(MCUnifiedHUDViewController *)vc {
    const char *env = getenv("MC_BB_FI_TEST_TOGGLES");
    if (!env || !env[0]) return;
    NSString *spec = [NSString stringWithUTF8String:env] ?: @"";
    __weak typeof(vc) weakVC = vc;
    for (NSString *item in [spec componentsSeparatedByString:@","]) {
        NSArray<NSString *> *parts = [item componentsSeparatedByString:@":"];
        if (parts.count != 2) continue;
        double delay = parts[0].doubleValue;
        int state = parts[1].intValue;
        if (delay < 0.0 || delay >= 3600.0) continue;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            MCUnifiedHUDViewController *v = weakVC;
            if (!v || !v.isBloodborneEngine || !v.bbFiSwitch) return;
            v.bbFiSwitch.on = (state != 0);
            [v onBBFiChanged:v.bbFiSwitch];
            fprintf(stderr,
                    "[MC_BB_FI_TOGGLE] t=%.1fs state=%d sim=%.1f present=%.1f effective=%d\n",
                    delay, state, v.bbLastSimFPS, v.bbLastPresentFPS, v.bbFiEffective ? 1 : 0);
            fflush(stderr);
        });
    }
}

/* Test-only cold-start FPS bin: MC_BB_FPS_TEST="12:24" drives the real HUD FPS segment
 * callback -> saveBBProfile -> pushBBLiveEffects -> engine SetLimit. */
- (void)scheduleFpsTestForVC:(MCUnifiedHUDViewController *)vc {
    const char *env = getenv("MC_BB_FPS_TEST");
    if (!env || !env[0]) return;
    NSArray<NSString *> *parts = [@(env) componentsSeparatedByString:@":"];
    if (parts.count != 2) return;
    double delay = parts[0].doubleValue;
    int fps = parts[1].intValue;
    if (delay < 0.0 || delay >= 3600.0) return;
    NSInteger idx = fps <= 24 ? 0 : (fps <= 30 ? 1 : (fps <= 60 ? 2 : 3));
    __weak typeof(vc) weakVC = vc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        MCUnifiedHUDViewController *v = weakVC;
        if (!v || !v.bbFpsSeg) return;
        v.bbFpsSeg.selectedSegmentIndex = idx;
        [v onBBFpsChanged:v.bbFpsSeg];
        fprintf(stderr, "[MC_BB_FPS_TEST] t=%.1fs fps=%d index=%ld\n", delay, fps, (long)idx);
        fflush(stderr);
    });
}

/* Test-only model-LOD bin: MC_BB_LOD_TEST="12:0" drives the real HUD LOD segment callback
 * -> pushBBLiveEffects -> saveBBProfile. Used to seed the device profile without hand taps. */
- (void)scheduleLodTestForVC:(MCUnifiedHUDViewController *)vc {
    const char *env = getenv("MC_BB_LOD_TEST");
    if (!env || !env[0]) return;
    NSArray<NSString *> *parts = [@(env) componentsSeparatedByString:@":"];
    if (parts.count != 2) return;
    double delay = parts[0].doubleValue;
    int lod = parts[1].intValue;
    if (delay < 0.0 || delay >= 3600.0 || lod < 0 || lod > 3) return;
    __weak typeof(vc) weakVC = vc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        MCUnifiedHUDViewController *v = weakVC;
        if (!v || !v.bbLodSeg) return;
        v.bbLodSeg.selectedSegmentIndex = lod;
        [v onBBLodChanged:v.bbLodSeg];
        fprintf(stderr, "[MC_BB_LOD_TEST] t=%.1fs lod=%d\n", delay, lod);
        fflush(stderr);
    });
}

- (void)scheduleSelfTestForVC:(MCUnifiedHUDViewController *)vc {
    const char *env = getenv("MC_UNIFIED_HUD_SELFTEST");
    if (!env || env[0] != '1') return;
    double delay = 55.0;
    const char *d = getenv("MC_UNIFIED_HUD_SELFTEST_DELAY");
    if (d && d[0]) {
        double v = atof(d);
        if (v >= 0.0 && v < 3600.0) delay = v;
    }
    __weak MCUnifiedHUDViewController *weakVC = vc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        MCUnifiedHUDViewController *strongVC = weakVC;
        MCX86VirtualPadView *pad = strongVC.x86VirtualPadView;
        if (!strongVC || !pad) {
            fprintf(stderr, "[MC_HUD_SELFTEST] skipped no_host_virtual_pad\n");
            fflush(stderr);
            return;
        }
        pad.hidden = NO;
        [strongVC refreshVirtualPadIndicators:YES];
        [pad selftestPushRightStickX:0.75f y:0.25f];
        fprintf(stderr, "[MC_HUD_SELFTEST] vpad_push x=0.75 y=0.25 (delay=%.2fs)\n", delay);
        fflush(stderr);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [pad resetToNeutralAndEmit];
            fprintf(stderr, "[MC_HUD_SELFTEST] vpad_release sticks=(128,128) buttons=0\n");
            fflush(stderr);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                strongVC.expanded = YES;
                fprintf(stderr, "[MC_HUD_SELFTEST] menu_open capsule_hidden=%d\n", strongVC.unifiedCapsuleView.hidden ? 1 : 0);
                fflush(stderr);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    strongVC.expanded = NO;
                    pad.hidden = YES;
                    [strongVC refreshVirtualPadIndicators:NO];
                    fprintf(stderr, "[MC_HUD_SELFTEST] vpad_push vpad_release menu_open menu_close done\n");
                    fflush(stderr);
                });
            });
        });
    });
}

- (void)scheduleUITestForVC:(MCUnifiedHUDViewController *)vc {
    const char *env = getenv("MC_UNIFIED_HUD_UI_TEST");
    if (!env || env[0] != '1') return;
    double delay = 45.0, closeAfter = 20.0, openAfter = 60.0;
    const char *d = getenv("MC_UNIFIED_HUD_UI_TEST_DELAY");
    if (d && d[0]) { double v = atof(d); if (v >= 0.0 && v < 3600.0) delay = v; }
    const char *c = getenv("MC_UNIFIED_HUD_UI_TEST_CLOSE");
    if (c && c[0]) { double v = atof(c); closeAfter = (v >= 0.0 && v < 3600.0) ? v : 0.0; }
    const char *oa = getenv("MC_UNIFIED_HUD_UI_TEST_OPEN_AFTER");
    if (oa && oa[0]) { double v = atof(oa); if (v >= 0.0 && v < 3600.0) openAfter = v; }
    const char *openEnv = getenv("MC_UNIFIED_HUD_UI_TEST_OPEN");
    BOOL openAtDelay = !(openEnv && openEnv[0] == '0');
    double openDelay = openAtDelay ? delay : openAfter;
    __weak MCUnifiedHUDViewController *weakVC = vc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(openDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        MCUnifiedHUDViewController *strongVC = weakVC;
        if (!strongVC) return;
        strongVC.expanded = YES;
        const char *tabEnv = getenv("MC_UNIFIED_HUD_UI_TEST_TAB");
        NSInteger wantTab = -1;
        if (tabEnv && tabEnv[0]) {
            if (strcmp(tabEnv, "bb") == 0 && strongVC.hudTabPages.count >= 3) wantTab = 0;
            else if (tabEnv[0] >= '0' && tabEnv[0] <= '9') wantTab = atoi(tabEnv);
        }
        if (wantTab >= 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                MCUnifiedHUDViewController *vct = weakVC;
                if (vct) [vct switchToTabIndex:wantTab];
            });
        }
        fprintf(stderr, "[MC_UNIFIED_HUD_UI_TEST] open delay=%.2fs close_after=%.2fs\n", openDelay, closeAfter);
        fflush(stderr);
        /* Screenshot hook: scroll the content view to the very bottom while the fixed
           header/tab bar stays pinned. Used to verify the sticky header on device. */
        const char *scrollEnv = getenv("MC_UNIFIED_HUD_UI_TEST_SCROLL_BOTTOM");
        if (scrollEnv && scrollEnv[0] == '1') {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                MCUnifiedHUDViewController *svc = weakVC;
                UIScrollView *sv = svc.panelScrollView;
                if (!sv) return;
                [sv layoutIfNeeded];
                CGFloat maxY = sv.contentSize.height - sv.bounds.size.height + sv.adjustedContentInset.bottom;
                if (maxY < 0.0) maxY = 0.0;
                sv.contentOffset = CGPointMake(0.0, maxY);
                fprintf(stderr, "[MC_UNIFIED_HUD_UI_TEST] scrolled_bottom y=%.1f content=%.1f\n",
                        (double)maxY, (double)sv.contentSize.height);
                fflush(stderr);
            });
        }
        /* Optional screenshot tour: after the drawer opens, step through the remaining
           tabs so one game session can capture Tab 0 / Tab 1 / Tab 2 in place. */
        const char *cycleEnv = getenv("MC_UNIFIED_HUD_UI_TEST_CYCLE");
        if (cycleEnv && cycleEnv[0] == '1' && strongVC.hudTabPages.count >= 3) {
            for (NSInteger step = 1; step <= 2; step++) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(step * 20.0 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    MCUnifiedHUDViewController *vct = weakVC;
                    if (vct) [vct switchToTabIndex:step];
                });
            }
        }
        if (closeAfter > 0.0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(closeAfter * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                MCUnifiedHUDViewController *vc2 = weakVC;
                if (vc2) vc2.expanded = NO;
                fprintf(stderr, "[MC_UNIFIED_HUD_UI_TEST] close\n");
                fflush(stderr);
            });
        }
    });
}

/* Test-only unattended confirmation: drives the real host -> gamepad-bus -> engine
 * external-pad path at MC_AUTO_CONFIRM_DELAYS seconds after HUD attach. The gamepad
 * bus is the same path the physical / on-screen virtual pad uses. */
- (void)scheduleVPadAcceptanceDemoForVC:(MCUnifiedHUDViewController *)vc {
    const char *env = getenv("MC_VPAD_ACCEPTANCE_DEMO");
    if (!env || env[0] != '1') return;
    double start = 58.0;
    const char *s = getenv("MC_VPAD_DEMO_START");
    if (s && s[0]) {
        double v = atof(s);
        if (v >= 0.0 && v < 3600.0) start = v;
    }
    __weak MCUnifiedHUDViewController *weakVC = vc;
    __weak UIWindow *weakWin = self.window;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(start * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        MCUnifiedHUDViewController *v = weakVC;
        MCX86VirtualPadView *pad = v.x86VirtualPadView;
        if (!v || !pad) {
            fprintf(stderr, "[MC_VPAD_VERIFY] FAIL reason=no_vpad\n");
            fflush(stderr);
            return;
        }
        // Stage 1: Drawer Tab 1 (Controls) open showing new vpad controls
        pad.previewOnly = NO;
        pad.hidden = NO;
        [v refreshVirtualPadIndicators:YES];
        v.expanded = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MCUnifiedHUDViewController *v1 = weakVC;
            if (!v1) return;
            [v1 switchToTabIndex:1];
            [v1 syncVirtualPadTuningControls];
            fprintf(stderr, "[MC_VPAD_DEMO] STAGE=1_DRAWER_OPEN opacity=%.2f scale=%.2f\n",
                    (double)v1.x86VirtualPadView.padOpacity, (double)v1.x86VirtualPadView.globalScale);
            fflush(stderr);
        });

        // Stage 2: Full-screen Layout Editor with RS moved & scaled 1.40, B/O scaled 1.30
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MCUnifiedHUDViewController *v2 = weakVC;
            MCX86VirtualPadView *p2 = v2.x86VirtualPadView;
            if (!v2 || !p2) return;
            [v2 collapseHUD];
            p2.previewOnly = NO;
            p2.hidden = NO;
            [p2 setPadOpacityValue:0.0 persist:NO]; // Verify editor auto-previews at 70%!
            p2.editingLayout = YES;
            CGRect safe = [p2 safeLayoutBounds];
            UIView *rs = [p2 controlForKey:@"rs"];
            UIView *bb = [p2 controlForKey:@"bb"];
            BOOL compactH = (safe.size.height < 520.0);
            if (rs && safe.size.width > 100.0) {
                NSMutableDictionary *entry = p2.controlConfigs[@"rs"] ?: [NSMutableDictionary dictionary];
                entry[@"normX"] = @(compactH ? 0.68 : 0.74);
                entry[@"normY"] = @(compactH ? 0.66 : 0.68);
                entry[@"scale"] = @(1.40);
                p2.controlConfigs[@"rs"] = entry;
            }
            if (bb && safe.size.width > 100.0) {
                NSMutableDictionary *entry = p2.controlConfigs[@"bb"] ?: [NSMutableDictionary dictionary];
                entry[@"normX"] = @(compactH ? 0.88 : 0.90);
                entry[@"normY"] = @(compactH ? 0.34 : 0.62);
                entry[@"scale"] = @(1.30);
                p2.controlConfigs[@"bb"] = entry;
            }
            [p2 applySavedOffsets];
            [p2 selectEditControlKey:@"rs"];
            CGFloat rsEffVis = rs && [rs isKindOfClass:MCX86StickPadView.class] ? ((MCX86StickPadView *)rs).visualContainer.alpha : -1.0;
            fprintf(stderr, "[MC_VPAD_DEMO] STAGE=2_EDITOR_OPEN rs_scale=1.40 bb_scale=1.30 editor_preview_alpha=%.2f user_opacity=%.2f\n",
                    (double)rsEffVis, (double)p2.padOpacity);
            fflush(stderr);
        });

        // Stage 3: Save layout & 0% blind-touch idle (pure 3D, zero artifacts, HUD capsule visible)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(11.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MCUnifiedHUDViewController *v3 = weakVC;
            MCX86VirtualPadView *p3 = v3.x86VirtualPadView;
            if (!v3 || !p3) return;
            [p3 onDoneEditTapped];
            [v3 applyVirtualPadOpacity:0.0 persist:YES];
            int visHiddenCount = 0;
            int totalCount = 0;
            CGFloat maxVisAlpha = 0.0;
            CGFloat minCtrlAlpha = 1.0;
            for (NSString *k in [p3 allControlKeys]) {
                UIView *c = [p3 controlForKey:k];
                totalCount++;
                if (c.alpha < minCtrlAlpha) minCtrlAlpha = c.alpha;
                UIView *vis = nil;
                if ([c isKindOfClass:MCX86PadButton.class]) vis = ((MCX86PadButton *)c).visualContainer;
                else if ([c isKindOfClass:MCX86StickPadView.class]) vis = ((MCX86StickPadView *)c).visualContainer;
                if (vis) {
                    if (vis.hidden) visHiddenCount++;
                    if (vis.alpha > maxVisAlpha) maxVisAlpha = vis.alpha;
                }
            }
            fprintf(stderr, "[MC_VPAD_DEMO] STAGE=3_ZERO_IDLE total=%d vis_hidden=%d max_vis_alpha=%.3f min_ctrl_alpha=%.2f capsule_hidden=%d\n",
                    totalCount, visHiddenCount, (double)maxVisAlpha, (double)minCtrlAlpha,
                    v3.unifiedCapsuleView.hidden ? 1 : 0);
            fflush(stderr);
        });

        // Stage 4: 0% blind-touch real window hitTest: + pressed state (0 white flash!)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(17.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MCUnifiedHUDViewController *v4 = weakVC;
            MCX86VirtualPadView *p4 = v4.x86VirtualPadView;
            UIWindow *win = weakWin ?: v4.view.window;
            if (!v4 || !p4 || !win) return;
            UIView *rs = [p4 controlForKey:@"rs"];
            UIView *bb = [p4 controlForKey:@"bb"];
            UIView *l1 = [p4 controlForKey:@"l1"];
            CGPoint ptRS = [p4 convertPoint:CGPointMake(CGRectGetMidX(rs.frame), CGRectGetMidY(rs.frame)) toView:win];
            CGPoint ptBB = [p4 convertPoint:CGPointMake(CGRectGetMidX(bb.frame), CGRectGetMidY(bb.frame)) toView:win];
            CGPoint ptL1 = [p4 convertPoint:CGPointMake(CGRectGetMidX(l1.frame), CGRectGetMidY(l1.frame)) toView:win];
            UIView *hitRS = [win hitTest:ptRS withEvent:nil];
            UIView *hitBB = [win hitTest:ptBB withEvent:nil];
            UIView *hitL1 = [win hitTest:ptL1 withEvent:nil];

            // Drive actual press + stick push at 0% opacity and verify visualContainer stays hidden!
            if ([bb isKindOfClass:MCX86PadButton.class]) {
                [p4 padBtnDown:(UIButton *)bb];
            }
            [p4 selftestPushRightStickX:0.85f y:0.0f];

            BOOL bbVisHidden = [bb isKindOfClass:MCX86PadButton.class] ? ((MCX86PadButton *)bb).visualContainer.hidden : NO;
            CGFloat bbVisAlpha = [bb isKindOfClass:MCX86PadButton.class] ? ((MCX86PadButton *)bb).visualContainer.alpha : 1.0;
            BOOL rsVisHidden = [rs isKindOfClass:MCX86StickPadView.class] ? ((MCX86StickPadView *)rs).visualContainer.hidden : NO;
            CGFloat rsVisAlpha = [rs isKindOfClass:MCX86StickPadView.class] ? ((MCX86StickPadView *)rs).visualContainer.alpha : 1.0;

            BOOL hitOk = (hitRS == rs) && (hitBB == bb) && (hitL1 == l1);
            BOOL zeroFlashOk = bbVisHidden && rsVisHidden && (bbVisAlpha <= 0.001) && (rsVisAlpha <= 0.001);
            BOOL stateOk = ((p4.buttonMask & 0x2000u) != 0) && (p4.rightStick.normX > 0.80f);
            fprintf(stderr, "[MC_VPAD_DEMO] STAGE=4_ZERO_PRESSED hit_rs=%d(%.0f,%.0f) hit_bb=%d(%.0f,%.0f) hit_l1=%d bb_vis_hidden=%d bb_vis_alpha=%.3f rs_vis_hidden=%d rs_vis_alpha=%.3f buttonMask=0x%x rx=%.2f\n",
                    (hitRS == rs), ptRS.x, ptRS.y, (hitBB == bb), ptBB.x, ptBB.y, (hitL1 == l1),
                    bbVisHidden, (double)bbVisAlpha, rsVisHidden, (double)rsVisAlpha,
                    p4.buttonMask, p4.rightStick.normX);
            fprintf(stderr, "[MC_VPAD_VERIFY] %s hit_ok=%d zero_flash_ok=%d state_ok=%d\n",
                    (hitOk && zeroFlashOk && stateOk) ? "PASS" : "FAIL",
                    hitOk, zeroFlashOk, stateOk);
            fflush(stderr);
        });

        // Clean release after screenshots
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(21.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MCUnifiedHUDViewController *v5 = weakVC;
            MCX86VirtualPadView *p5 = v5.x86VirtualPadView;
            if (!v5 || !p5) return;
            [p5 resetToNeutralAndEmit];
            [p5 resetAllLayoutAndPersist];
            fprintf(stderr, "[MC_VPAD_DEMO] DONE_CLEANUP\n");
            fflush(stderr);
        });
    });
}

- (void)scheduleAutoConfirmForVC:(MCUnifiedHUDViewController *)vc {
    /* v0.7.0-fix2: deterministic timed FX trigger script (MC_AUTO_FX_SCRIPT).
     * Semicolon-separated events: "at=82,btn=0x0001,r2=0,rx=0,ly=0,ms=220;..." */
    const char *fxEnv = getenv("MC_AUTO_FX_SCRIPT");
    if (fxEnv && fxEnv[0]) {
        __weak typeof(vc) weakFxVC = vc;
        NSString *spec = [NSString stringWithUTF8String:fxEnv];
        for (NSString *rawEv in [spec componentsSeparatedByString:@";"]) {
            NSString *ev = [rawEv stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (!ev.length) continue;
            double atSec = -1.0;
            uint32_t btn = 0;
            int r2 = 0, l2 = 0, rx = 0, ry = 0, lx = 0, ly = 0, holdMs = 220;
            for (NSString *kv in [ev componentsSeparatedByString:@","]) {
                NSArray<NSString *> *parts = [kv componentsSeparatedByString:@"="];
                if (parts.count != 2) continue;
                NSString *k = [parts[0] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                NSString *v = [parts[1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                if ([k isEqualToString:@"at"]) atSec = v.doubleValue;
                else if ([k isEqualToString:@"btn"]) btn = (uint32_t)strtoul(v.UTF8String, NULL, 0);
                else if ([k isEqualToString:@"r2"]) r2 = MAX(0, MIN(255, v.intValue));
                else if ([k isEqualToString:@"l2"]) l2 = MAX(0, MIN(255, v.intValue));
                else if ([k isEqualToString:@"rx"]) rx = MAX(-32767, MIN(32767, v.intValue));
                else if ([k isEqualToString:@"ry"]) ry = MAX(-32767, MIN(32767, v.intValue));
                else if ([k isEqualToString:@"lx"]) lx = MAX(-32767, MIN(32767, v.intValue));
                else if ([k isEqualToString:@"ly"]) ly = MAX(-32767, MIN(32767, v.intValue));
                else if ([k isEqualToString:@"ms"]) holdMs = MAX(20, MIN(10000, v.intValue));
            }
            if (atSec < 0.0 || atSec >= 3600.0) continue;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(atSec * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                MCUnifiedHUDViewController *strongVC = weakFxVC;
                if (!strongVC) return;
                MachBoxGamepadState st;
                memset(&st, 0, sizeof(st));
                st.buttons = (uint16_t)(btn & 0xFFFFu);
                st.left_trigger = (uint8_t)l2;
                st.right_trigger = (uint8_t)r2;
                st.lx = (int16_t)lx; st.ly = (int16_t)ly;
                st.rx = (int16_t)rx; st.ry = (int16_t)ry;
                st.connected = 1;
                [[MCGamepadBus shared] setVirtualPadState:st connected:YES];
                fprintf(stderr, "[MC_AUTO_FX] start at=%.2fs btn=0x%x r2=%d rx=%d ry=%d ly=%d ms=%d\n",
                        atSec, btn, r2, rx, ry, ly, holdMs);
                fflush(stderr);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(holdMs * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    MachBoxGamepadState neutral;
                    memset(&neutral, 0, sizeof(neutral));
                    neutral.connected = 1;
                    [[MCGamepadBus shared] setVirtualPadState:neutral connected:YES];
                    fprintf(stderr, "[MC_AUTO_FX] stop at=%.2fs\n", atSec + (double)holdMs / 1000.0);
                    fflush(stderr);
                });
            });
        }
    }
    const char *rotStartEnv = getenv("MC_AUTO_ROTATE_START");
    if (rotStartEnv && rotStartEnv[0]) {
        double rotStart = atof(rotStartEnv);
        const char *rotSecsEnv = getenv("MC_AUTO_ROTATE_SECS");
        double rotSecs = (rotSecsEnv && rotSecsEnv[0]) ? atof(rotSecsEnv) : 60.0;
        const char *rotRxEnv = getenv("MC_AUTO_ROTATE_RX");
        int rxRaw = (rotRxEnv && rotRxEnv[0]) ? atoi(rotRxEnv) : 12000;
        const char *rotLyEnv = getenv("MC_AUTO_ROTATE_LY");
        int lyRaw = (rotLyEnv && rotLyEnv[0]) ? atoi(rotLyEnv) : 0;
        if (rxRaw < -32767) rxRaw = -32767;
        if (rxRaw > 32767) rxRaw = 32767;
        if (lyRaw < -32767) lyRaw = -32767;
        if (lyRaw > 32767) lyRaw = 32767;
        if (rotStart >= 0.0 && rotStart < 3600.0 && rotSecs > 0.0 && rotSecs <= 600.0) {
            __weak typeof(vc) weakRotVC = vc;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(rotStart * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                MCUnifiedHUDViewController *strongVC = weakRotVC;
                if (!strongVC) return;
                MachBoxGamepadState st;
                memset(&st, 0, sizeof(st));
                st.rx = (int16_t)rxRaw;
                st.ly = (int16_t)lyRaw;
                st.connected = 1;
                [[MCGamepadBus shared] setVirtualPadState:st connected:YES];
                fprintf(stderr, "[MC_AUTO_ROTATE] start rx=%d ly=%d at=%.2fs dur=%.2fs\n", rxRaw, lyRaw, rotStart, rotSecs);
                fflush(stderr);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(rotSecs * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    MachBoxGamepadState neutral;
                    memset(&neutral, 0, sizeof(neutral));
                    neutral.connected = 1;
                    [[MCGamepadBus shared] setVirtualPadState:neutral connected:YES];
                    fprintf(stderr, "[MC_AUTO_ROTATE] stop at=%.2fs\n", rotStart + rotSecs);
                    fflush(stderr);
                });
            });
        }
    }
    const char *hudExpandEnv = getenv("MC_BB_HUD_EXPAND_AT");
    if (hudExpandEnv && hudExpandEnv[0]) {
        double expDelay = atof(hudExpandEnv);
        if (expDelay >= 0.0 && expDelay < 3600.0) {
            __weak typeof(vc) weakExpVC = vc;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(expDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                MCUnifiedHUDViewController *strongVC = weakExpVC;
                if (!strongVC) return;
                strongVC.expanded = YES;
                fprintf(stderr, "[MC_BB_HUD_EXPAND] at=%.2fs\n", expDelay);
                fflush(stderr);
            });
        }
    }
    const char *env = getenv("MC_AUTO_CONFIRM_PAD");
    if (!env || env[0] != '1') return;
    NSMutableArray<NSNumber *> *delays = [NSMutableArray array];
    const char *d = getenv("MC_AUTO_CONFIRM_DELAYS");
    if (d && d[0]) {
        for (NSString *item in [[NSString stringWithUTF8String:d] componentsSeparatedByString:@","]) {
            double v = item.doubleValue;
            if (v >= 0.0 && v < 3600.0) [delays addObject:@(v)];
        }
    }
    if (!delays.count) {
        [delays addObject:@(35.0)];
        [delays addObject:@(40.0)];
    }
    uint32_t buttons = 0x1000u; /* XInput A / PS4 Cross */
    const char *be = getenv("MC_AUTO_CONFIRM_BUTTONS");
    if (be && be[0]) buttons = (uint32_t)strtoul(be, NULL, 0);
    double holdMs = 180.0;
    const char *he = getenv("MC_AUTO_CONFIRM_HOLD_MS");
    if (he && he[0]) {
        double v = atof(he);
        if (v > 0.0 && v < 2000.0) holdMs = v;
    }
    __weak typeof(vc) weakVC = vc;
    for (NSNumber *num in delays) {
        double delay = num.doubleValue;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MCUnifiedHUDViewController *strongVC = weakVC;
            if (!strongVC) return;
            MachBoxGamepadState st;
            memset(&st, 0, sizeof(st));
            st.buttons = (uint16_t)buttons;
            st.connected = 1;
            [[MCGamepadBus shared] setVirtualPadState:st connected:YES];
            fprintf(stderr, "[MC_AUTO_CONFIRM] press buttons=0x%x at=%.2fs hud_expanded=%d\n",
                    buttons, delay, strongVC.expanded ? 1 : 0);
            fflush(stderr);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(holdMs * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                MachBoxGamepadState neutral;
                memset(&neutral, 0, sizeof(neutral));
                neutral.connected = 1;
                [[MCGamepadBus shared] setVirtualPadState:neutral connected:YES];
                fprintf(stderr, "[MC_AUTO_CONFIRM] release at=%.2fs\n", delay);
                fflush(stderr);
            });
        });
    }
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
        if (engineKind == MB_ENGINE_BB) vc.bbContext = self.pendingBBContext;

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
        if (engineKind == MB_ENGINE_BB && self.pendingBBContext) {
            [vc applyBloodborneContext:self.pendingBBContext];
        }

        self.window = win;
        self.hudVC = vc;
        [self startComboMonitor];
        [self scheduleSelfTestForVC:vc];
        [self scheduleUITestForVC:vc];
        [self scheduleVPadAcceptanceDemoForVC:vc];
        [self scheduleAutoConfirmForVC:vc];
        [self scheduleFIToggleTestForVC:vc];
        [self scheduleFpsTestForVC:vc];
        [self scheduleLodTestForVC:vc];
        [self scheduleVPadAutoHideSelfTestForVC:vc];
    };
    if ([NSThread isMainThread]) {
        attachBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), attachBlock);
    }
}

- (void)scheduleVPadAutoHideSelfTestForVC:(MCUnifiedHUDViewController *)vc {
    const char *env = getenv("MC_VPAD_AUTOHIDE_SELFTEST");
    if (!env || env[0] != '1') return;
    __weak MCUnifiedHUDViewController *weakVC = vc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        MCUnifiedHUDViewController *v = weakVC;
        if (!v || !v.x86VirtualPadView) return;

        // v0.7.0-fix6: Snapshot both disk and in-memory state so selftest is 100% deterministic
        // regardless of initial touch_controls (0 or 1), with zero disk mutation.
        int32_t diskOrigTouch = v.bbProfileLoaded ? v.bbEditedProfile.touch_controls : 1;
        if (v.isBloodborneEngine && v.bbContext.dataDir.length) {
            BBMachBoxProfile diskSnap;
            BBMachBoxLoadProfile(v.bbContext.dataDir, v.bbContext.highMemoryAvailable, &diskSnap);
            diskOrigTouch = diskSnap.touch_controls;
        }
        BBMachBoxProfile origEdited = v.bbEditedProfile;
        BBMachBoxProfile origActive = v.bbActiveProfile;
        BOOL origDesired = v.vpadDesiredByUser;
        BOOL origHidden = v.x86VirtualPadView.hidden;
        BOOL origSuppressed = v.vpadSuppressedByPhysicalController;
        BOOL origOverride = v.vpadManualOverrideWhileControllerConnected;
        BOOL origLastObs = v.lastObservedPhysicalPadConnected;
        BOOL origTouchSw = v.bbTouchSwitch ? v.bbTouchSwitch.on : NO;
        BOOL origBBAutoHideSw = v.bbAutoHideVPadSwitch ? v.bbAutoHideVPadSwitch.on : NO;
        BOOL origAutoHideSw = v.autoHideVPadSwitch ? v.autoHideVPadSwitch.on : NO;

        // Suppress disk writes and stage pure-in-memory preconditions.
        v.selftestSuppressProfileDiskWrite = YES;
        if (v.bbProfileLoaded) {
            BBMachBoxProfile preE = origEdited;
            preE.touch_controls = 1;
            preE.auto_hide_vpad = 1;
            v.bbEditedProfile = preE;
            BBMachBoxProfile preA = origActive;
            preA.touch_controls = 1;
            preA.auto_hide_vpad = 1;
            v.bbActiveProfile = preA;
        }
        v.vpadDesiredByUser = YES;
        v.vpadSuppressedByPhysicalController = NO;
        v.vpadManualOverrideWhileControllerConnected = NO;
        v.lastObservedPhysicalPadConnected = NO;
        v.x86VirtualPadView.hidden = NO;
        if (v.bbTouchSwitch) v.bbTouchSwitch.on = YES;
        if (v.bbAutoHideVPadSwitch) v.bbAutoHideVPadSwitch.on = YES;
        if (v.autoHideVPadSwitch) v.autoHideVPadSwitch.on = YES;

        // Step 1: connect physical controller -> auto-hide, disk untouched.
        MCSetSimulatedPhysicalControllerName(@"DualSense Wireless Controller");
        [v evaluateEffectiveVirtualPadVisibilityForReason:@"selftest_connect" allowToast:YES];
        BOOL step1Hidden = v.x86VirtualPadView.hidden;
        BOOL step1Suppressed = v.vpadSuppressedByPhysicalController;
        BOOL memTouchPreserved = (!v.bbProfileLoaded || v.bbEditedProfile.touch_controls == 1);
        BOOL diskPreserved = YES;
        if (v.isBloodborneEngine && v.bbContext.dataDir.length) {
            BBMachBoxProfile check;
            BBMachBoxLoadProfile(v.bbContext.dataDir, v.bbContext.highMemoryAvailable, &check);
            diskPreserved = (check.touch_controls == diskOrigTouch);
        }

        // Step 2: manual override ON while controller connected (disk write suppressed).
        if (v.bbTouchSwitch) {
            v.bbTouchSwitch.on = YES;
            [v onBBTouchChanged:v.bbTouchSwitch];
        } else {
            [v onTapVirtualPadToggle];
        }
        BOOL step2Visible = !v.x86VirtualPadView.hidden;
        BOOL step2Override = v.vpadManualOverrideWhileControllerConnected;

        // Step 3: disconnect physical controller -> override resets, vpad stays visible.
        MCSetSimulatedPhysicalControllerName(nil);
        [v evaluateEffectiveVirtualPadVisibilityForReason:@"selftest_disconnect" allowToast:YES];
        BOOL step3Visible = !v.x86VirtualPadView.hidden;
        BOOL step3OverrideCleared = !v.vpadManualOverrideWhileControllerConnected;

        // Step 4: reconnect physical controller -> auto-hides again.
        MCSetSimulatedPhysicalControllerName(@"DualSense Wireless Controller");
        [v evaluateEffectiveVirtualPadVisibilityForReason:@"selftest_reconnect" allowToast:YES];
        BOOL step4Hidden = v.x86VirtualPadView.hidden;

        // Restore 100% of original state cleanly.
        MCSetSimulatedPhysicalControllerName(nil);
        v.bbEditedProfile = origEdited;
        v.bbActiveProfile = origActive;
        v.vpadDesiredByUser = origDesired;
        v.vpadSuppressedByPhysicalController = origSuppressed;
        v.vpadManualOverrideWhileControllerConnected = origOverride;
        v.lastObservedPhysicalPadConnected = origLastObs;
        v.x86VirtualPadView.hidden = origHidden;
        if (v.bbTouchSwitch) v.bbTouchSwitch.on = origTouchSw;
        if (v.bbAutoHideVPadSwitch) v.bbAutoHideVPadSwitch.on = origBBAutoHideSw;
        if (v.autoHideVPadSwitch) v.autoHideVPadSwitch.on = origAutoHideSw;
        v.selftestSuppressProfileDiskWrite = NO;

        BOOL diskFinalPreserved = YES;
        if (v.isBloodborneEngine && v.bbContext.dataDir.length) {
            BBMachBoxProfile checkFinal;
            BBMachBoxLoadProfile(v.bbContext.dataDir, v.bbContext.highMemoryAvailable, &checkFinal);
            diskFinalPreserved = (checkFinal.touch_controls == diskOrigTouch);
        }
        [v evaluateEffectiveVirtualPadVisibilityForReason:@"selftest_restore" allowToast:NO];

        BOOL ok = (step1Hidden && step1Suppressed && memTouchPreserved && diskPreserved &&
                   diskFinalPreserved && step2Visible && step2Override &&
                   step3Visible && step3OverrideCleared && step4Hidden);
        fprintf(stderr, "[MC_VPAD_AUTOHIDE_SELFTEST] %s orig_disk_touch=%d s1_hidden=%d s1_supp=%d mem_touch=%d disk_preserved=%d disk_final=%d s2_vis=%d s2_ovr=%d s3_vis=%d s3_clr=%d s4_hidden=%d\n",
                ok ? "PASS" : "FAIL", diskOrigTouch, step1Hidden, step1Suppressed, memTouchPreserved,
                diskPreserved, diskFinalPreserved, step2Visible, step2Override, step3Visible,
                step3OverrideCleared, step4Hidden);
        fflush(stderr);
    });
}

- (void)showHUD {
    if (self.window) self.window.hidden = NO;
    self.hudVC.expanded = YES;
}
- (void)hideHUD { self.hudVC.expanded = NO; }
- (void)toggleHUD {
    if (self.window) self.window.hidden = NO;
    [self.hudVC toggleExpanded];
}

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
        if (self.window) self.window.hidden = NO;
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

- (void)presentSteamFriendsTabForSelftest {
    if (self.window) self.window.hidden = NO;
    self.hudVC.expanded = YES;
    if (self.hudVC.hudTabPages.count >= 4) {
        [self.hudVC switchToTabIndex:3];
    }
}

- (void)detachHUD {
    MCSteamOnlineHostTerminateSync();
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
        self.pendingBBContext = nil;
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
    NSString *modeLower = modeStr.lowercaseString ?: @"";
    if (gameId.length > 0 && ([modeLower containsString:@"x86"] || [modeLower containsString:@"madeira"])) {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *appSup = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MacContainer"];
        NSString *prefixDir = [appSup stringByAppendingPathComponent:[NSString stringWithFormat:@"wineprefix_%@", gameId]];
        if (![fm fileExistsAtPath:prefixDir]) {
            NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
            NSString *alt = [docs stringByAppendingPathComponent:[NSString stringWithFormat:@"wine_prefixes/%@", gameId]];
            if ([fm fileExistsAtPath:alt]) prefixDir = alt;
        }
        if ([fm fileExistsAtPath:prefixDir]) {
            NSString *vaultTokenDir = [[MCSaveVaultRootPath() stringByAppendingPathComponent:gameId]
                                       stringByAppendingPathComponent:@"denuvo_tokens"];
            char *bk = machbox_denuvo_vault_backup_json(prefixDir.fileSystemRepresentation,
                                                        vaultTokenDir.fileSystemRepresentation);
            if (bk) {
                fprintf(stderr, "[DenuvoTokenVault] hard-exit backup: %.200s\n", bk);
                fflush(stderr);
                machbox_free_string(bk);
            }
        }
    }
    MCSteamOnlineHostTerminateSync();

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
