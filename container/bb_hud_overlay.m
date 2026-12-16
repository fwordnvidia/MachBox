// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "bb_hud_overlay.h"
#import "bb_haptics.h"
#import "mc_i18n.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>

static uint32_t bb_round_even(double v) {
    uint32_t r = (uint32_t)(llround(v / 2.0) * 2LL);
    return r >= 2u ? r : 2u;
}

static uint32_t bb_round_mult4(double v) {
    uint32_t r = (uint32_t)(llround(v / 4.0) * 4LL);
    return r >= 4u ? r : 4u;
}

static uint32_t bb_ceil_mult4(double v) {
    uint32_t r = (uint32_t)(ceil(v / 4.0) * 4.0);
    return r >= 4u ? r : 4u;
}

static void BBQueryLandscapeNativePixels(uint32_t *outW, uint32_t *outH) {
    CGSize nativeSize = CGSizeZero;
    for (UIScene *cand in UIApplication.sharedApplication.connectedScenes) {
        if ([cand isKindOfClass:UIWindowScene.class]) {
            UIWindowScene *ws = (UIWindowScene *)cand;
            if (ws.screen) {
                nativeSize = ws.screen.nativeBounds.size;
                if (cand.activationState == UISceneActivationStateForegroundActive) break;
            }
        }
    }
    if (nativeSize.width <= 0 || nativeSize.height <= 0) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        nativeSize = UIScreen.mainScreen.nativeBounds.size;
#pragma clang diagnostic pop
    }
    if (nativeSize.width <= 0 || nativeSize.height <= 0) {
        *outW = 2736u;
        *outH = 1260u;
        return;
    }
    double big = fmax(nativeSize.width, nativeSize.height);
    double small = fmin(nativeSize.width, nativeSize.height);
    *outW = bb_round_even(big);
    *outH = bb_round_even(small);
}

static NSString *BBPresetKey(BBProfilePreset preset) {
    switch (preset) {
        case BBProfilePresetLow1080: return @"low_1080";
        case BBProfilePresetBal1080: return @"bal_1080";
        case BBProfilePresetRet1260: return @"ret_1260";
        case BBProfilePresetCompat540: return @"compat_540";
    }
    return @"bal_1080";
}

static BBProfilePreset BBPresetFromString(NSString *s, BOOL highMem) {
    if ([s isEqualToString:@"low_1080"]) return highMem ? BBProfilePresetLow1080 : BBProfilePresetCompat540;
    if ([s isEqualToString:@"bal_1080"]) return highMem ? BBProfilePresetBal1080 : BBProfilePresetCompat540;
    if ([s isEqualToString:@"ret_1260"]) return highMem ? BBProfilePresetRet1260 : BBProfilePresetCompat540;
    if ([s isEqualToString:@"compat_540"]) return BBProfilePresetCompat540;
    return highMem ? BBProfilePresetBal1080 : BBProfilePresetCompat540;
}

void BBMachBoxComputeDimensions(BBProfilePreset preset,
                                uint32_t aspectMode,
                                uint32_t *outRenderW,
                                uint32_t *outRenderH,
                                uint32_t *outOutputW,
                                uint32_t *outOutputH) {
    uint32_t rw = 960, rh = 540, ow = 1920, oh = 1080;
    switch (preset) {
        case BBProfilePresetLow1080:
            rw = 640; rh = 360; ow = 1920; oh = 1080;
            break;
        case BBProfilePresetBal1080:
            rw = 960; rh = 540; ow = 1920; oh = 1080;
            break;
        case BBProfilePresetRet1260:
            /* 1124x632 aligns height to multiple of 4 (matches MetalFX / Gnm alignment). */
            rw = 1124; rh = 632; ow = 2240; oh = 1260;
            break;
        case BBProfilePresetCompat540:
            rw = 640; rh = 360; ow = 960; oh = 540;
            break;
    }
    if (aspectMode == BB_MACHBOX_ASPECT_AUTO) {
        uint32_t scrW = 2736u, scrH = 1260u;
        BBQueryLandscapeNativePixels(&scrW, &scrH);
        const double ratio = (double)scrW / (double)scrH;
        if (preset == BBProfilePresetCompat540) {
            oh = 540u;
            ow = bb_round_mult4((double)oh * ratio);
        } else {
            ow = scrW;
            oh = scrH;
        }
        rw = bb_round_mult4((double)rh * ((double)ow / (double)oh));
        /* Clamp BOTH axes so MetalFX upscale ratio never exceeds hardware 3.0x limit. */
        const uint32_t minRH = bb_ceil_mult4((double)oh / 3.0);
        const uint32_t minRW = bb_ceil_mult4((double)ow / 3.0);
        if (rh < minRH) {
            rh = minRH;
            rw = bb_round_mult4((double)rh * ((double)ow / (double)oh));
        }
        if (rw < minRW) {
            rw = minRW;
            rh = bb_round_mult4((double)rw * ((double)oh / (double)ow));
        }
    }
    if (rw == 1920u && rh == 1080u) {
        rw = 1916u;
        rh = 1076u;
    }
    if (outRenderW) *outRenderW = rw;
    if (outRenderH) *outRenderH = rh;
    if (outOutputW) *outOutputW = ow;
    if (outOutputH) *outOutputH = oh;
}

static NSString *BBProfilePath(NSString *dataDir) {
    return [dataDir stringByAppendingPathComponent:@"machbox_bb_profile.json"];
}

void BBMachBoxQueryScreenEDR(UIWindowScene * _Nullable scene, float * _Nullable outCurrent, float * _Nullable outPotential) {
    UIScreen *scr = scene.screen;
    if (!scr) {
        for (UIScene *cand in UIApplication.sharedApplication.connectedScenes) {
            if ([cand isKindOfClass:UIWindowScene.class]) {
                UIWindowScene *ws = (UIWindowScene *)cand;
                if (ws.screen) {
                    scr = ws.screen;
                    if (cand.activationState == UISceneActivationStateForegroundActive) break;
                }
            }
        }
    }
    if (!scr) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        scr = UIScreen.mainScreen;
#pragma clang diagnostic pop
    }
    float cur = 1.0f;
    float pot = 1.0f;
    if (scr) {
        if (@available(iOS 16.0, *)) {
            cur = (float)scr.currentEDRHeadroom;
            pot = (float)scr.potentialEDRHeadroom;
        }
    }
    if (!(cur >= 1.0f)) cur = 1.0f;
    if (!(pot >= cur)) pot = cur;
    if (outCurrent) *outCurrent = cur;
    if (outPotential) *outPotential = pot;
}

static uint32_t BBHdrModeFromObject(id obj) {
    if ([obj isKindOfClass:NSNumber.class]) {
        uint32_t v = [obj unsignedIntValue];
        return v <= BB_MACHBOX_HDR_BT2446A ? v : BB_MACHBOX_HDR_OFF;
    }
    if ([obj isKindOfClass:NSString.class]) {
        NSString *s = [(NSString *)obj lowercaseString];
        if ([s isEqualToString:@"nhdr"] || [s isEqualToString:@"1"]) return BB_MACHBOX_HDR_NHDR;
        if ([s isEqualToString:@"pumbo"] || [s isEqualToString:@"2"]) return BB_MACHBOX_HDR_PUMBO;
        if ([s isEqualToString:@"bt2446a"] || [s isEqualToString:@"3"]) return BB_MACHBOX_HDR_BT2446A;
    }
    return BB_MACHBOX_HDR_OFF;
}

static NSString *BBHdrModeKey(uint32_t mode) {
    switch (mode) {
        case BB_MACHBOX_HDR_NHDR: return @"nhdr";
        case BB_MACHBOX_HDR_PUMBO: return @"pumbo";
        case BB_MACHBOX_HDR_BT2446A: return @"bt2446a";
        default: return @"off";
    }
}

static const char *BBHdrModeLabel(uint32_t mode) {
    switch (mode) {
        case BB_MACHBOX_HDR_NHDR: return "NHDR";
        case BB_MACHBOX_HDR_PUMBO: return "Pumbo";
        case BB_MACHBOX_HDR_BT2446A: return "BT.2446A";
        default: return "SDR";
    }
}

static uint32_t BBAudioModeFromObject(id obj) {
    if ([obj isKindOfClass:NSNumber.class]) {
        return [obj unsignedIntValue] ? BB_MACHBOX_AUDIO_SPATIAL_7_1 : BB_MACHBOX_AUDIO_STEREO;
    }
    if ([obj isKindOfClass:NSString.class]) {
        NSString *s = [(NSString *)obj lowercaseString];
        if ([s isEqualToString:@"stereo"] || [s isEqualToString:@"2.0"] || [s isEqualToString:@"0"]) {
            return BB_MACHBOX_AUDIO_STEREO;
        }
        return BB_MACHBOX_AUDIO_SPATIAL_7_1;
    }
    return BB_MACHBOX_AUDIO_SPATIAL_7_1;
}

void BBMachBoxLoadProfile(NSString *dataDir, BOOL highMemoryAvailable, BBMachBoxProfile *outProfile) {
    if (!outProfile) return;
    memset(outProfile, 0, sizeof(*outProfile));
    outProfile->preset = highMemoryAvailable ? BBProfilePresetBal1080 : BBProfilePresetCompat540;
    outProfile->cpu_mode = BBProfileCpuModeAutoJIT;
    outProfile->aspect_mode = BB_MACHBOX_ASPECT_16_9;
    outProfile->effects_mask = BB_MACHBOX_FX_CA | BB_MACHBOX_FX_MOTION_BLUR | BB_MACHBOX_FX_DOF |
                               BB_MACHBOX_FX_SSAO | BB_MACHBOX_FX_DYNAMIC_SHADOWS | BB_MACHBOX_FX_SHARPEN;
    outProfile->touch_controls = 1;
    outProfile->hdr_mode = BB_MACHBOX_HDR_OFF;
    outProfile->audio_mode = BB_MACHBOX_AUDIO_SPATIAL_7_1;
    outProfile->haptics_enabled = 1;
    outProfile->swap_ox = 0;

    NSData *raw = dataDir.length ? [NSData dataWithContentsOfFile:BBProfilePath(dataDir)] : nil;
    NSDictionary *dict = raw ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
    BOOL isCustom = NO;
    if ([dict isKindOfClass:NSDictionary.class]) {
        if ([dict[@"preset"] isKindOfClass:NSString.class]) {
            NSString *ps = dict[@"preset"];
            if ([ps isEqualToString:@"custom"] && highMemoryAvailable) {
                isCustom = YES;
            } else {
                outProfile->preset = BBPresetFromString(ps, highMemoryAvailable);
            }
        }
        if ([dict[@"cpu_mode"] isKindOfClass:NSString.class]) {
            NSString *cm = dict[@"cpu_mode"];
            outProfile->cpu_mode = [cm isEqualToString:@"pure_static"]
                ? BBProfileCpuModePureStatic
                : BBProfileCpuModeAutoJIT;
        }
        if ([dict[@"aspect_mode"] isKindOfClass:NSString.class]) {
            NSString *am = dict[@"aspect_mode"];
            outProfile->aspect_mode = [am isEqualToString:@"auto"] ? BB_MACHBOX_ASPECT_AUTO : BB_MACHBOX_ASPECT_16_9;
        }
        if ([dict[@"effects_mask"] isKindOfClass:NSNumber.class]) {
            outProfile->effects_mask = [dict[@"effects_mask"] unsignedIntValue] & 0x3FU;
        }
        if ([dict[@"touch_controls"] isKindOfClass:NSNumber.class]) {
            outProfile->touch_controls = [dict[@"touch_controls"] intValue] ? 1 : 0;
        }
        if (dict[@"hdr_mode"]) {
            outProfile->hdr_mode = BBHdrModeFromObject(dict[@"hdr_mode"]);
        }
        if (dict[@"audio_mode"]) {
            outProfile->audio_mode = BBAudioModeFromObject(dict[@"audio_mode"]);
        }
        if ([dict[@"haptics_enabled"] isKindOfClass:NSNumber.class]) {
            outProfile->haptics_enabled = [dict[@"haptics_enabled"] intValue] ? 1 : 0;
        }
        if ([dict[@"swap_ox"] isKindOfClass:NSNumber.class]) {
            outProfile->swap_ox = [dict[@"swap_ox"] intValue] ? 1 : 0;
        }
    }
    BBMachBoxComputeDimensions(outProfile->preset, outProfile->aspect_mode,
                               &outProfile->render_width, &outProfile->render_height,
                               &outProfile->output_width, &outProfile->output_height);
    if (isCustom) {
        uint32_t rw = [dict[@"render_width"] unsignedIntValue];
        uint32_t rh = [dict[@"render_height"] unsignedIntValue];
        uint32_t ow = [dict[@"output_width"] unsignedIntValue];
        uint32_t oh = [dict[@"output_height"] unsignedIntValue];
        if (rw >= 320 && rh >= 180 && ow >= 320 && oh >= 180) {
            outProfile->render_width = rw;
            outProfile->render_height = rh;
            outProfile->output_width = ow;
            outProfile->output_height = oh;
        }
    }
}

BOOL BBMachBoxSaveProfile(NSString *dataDir, const BBMachBoxProfile *profile) {
    if (!dataDir.length || !profile) return NO;
    uint32_t rw = 0, rh = 0, ow = 0, oh = 0;
    BBMachBoxComputeDimensions(profile->preset, profile->aspect_mode, &rw, &rh, &ow, &oh);
    NSDictionary *dict = @{
        @"schema_version": @3,
        @"preset": BBPresetKey(profile->preset),
        @"cpu_mode": (profile->cpu_mode == BBProfileCpuModePureStatic ? @"pure_static" : @"auto_jit"),
        @"aspect_mode": (profile->aspect_mode == BB_MACHBOX_ASPECT_AUTO ? @"auto" : @"16:9"),
        @"render_width": @(rw),
        @"render_height": @(rh),
        @"output_width": @(ow),
        @"output_height": @(oh),
        @"effects_mask": @(profile->effects_mask),
        @"touch_controls": @(profile->touch_controls ? 1 : 0),
        @"hdr_mode": BBHdrModeKey(profile->hdr_mode),
        @"audio_mode": (profile->audio_mode == BB_MACHBOX_AUDIO_STEREO ? @"stereo" : @"spatial_7_1"),
        @"haptics_enabled": @(profile->haptics_enabled ? 1 : 0),
        @"swap_ox": @(profile->swap_ox ? 1 : 0),
    };
    NSData *json = [NSJSONSerialization dataWithJSONObject:dict options:NSJSONWritingPrettyPrinted error:nil];
    if (!json) return NO;
    return [json writeToFile:BBProfilePath(dataDir) atomically:YES];
}

/* ============================================================================
 * Pass-Through Overlay Window (never steals keyWindow from SDL3)
 * ============================================================================ */

@interface BBMachBoxOverlayWindow : UIWindow
@property (nonatomic, weak, nullable) UIView *capsuleView;
@property (nonatomic, weak, nullable) UIView *edgeStripView;
@property (nonatomic, weak, nullable) UIView *panelBackdropView;
@property (nonatomic, assign) BOOL panelExpanded;
@end

@implementation BBMachBoxOverlayWindow
- (BOOL)canBecomeKeyWindow {
    return NO;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.panelExpanded && self.panelBackdropView) {
        return [super hitTest:point withEvent:event];
    }
    if (self.capsuleView && !self.capsuleView.hidden) {
        CGPoint pt = [self convertPoint:point toView:self.capsuleView];
        if (CGRectContainsPoint(self.capsuleView.bounds, pt)) {
            return [super hitTest:point withEvent:event];
        }
    }
    if (self.edgeStripView && !self.edgeStripView.hidden) {
        CGPoint pt = [self convertPoint:point toView:self.edgeStripView];
        if (CGRectContainsPoint(CGRectInset(self.edgeStripView.bounds, -10.0, -8.0), pt)) {
            return [super hitTest:point withEvent:event];
        }
    }
    return nil;
}
@end

/* ============================================================================
 * Bloodborne HUD & Retina Control Center View Controller
 * ============================================================================ */

@interface BBMachBoxOverlayViewController : UIViewController
@property (nonatomic, weak, nullable) BBMachBoxOverlayWindow *overlayWindow;
@property (nonatomic, copy) NSString *dataDir;
@property (nonatomic, assign) BOOL highMemory;
@property (nonatomic, assign) BBMachBoxProfile activeProfile;
@property (nonatomic, assign) BBMachBoxProfile editedProfile;
@property (nonatomic, assign) bb_machbox_get_telemetry_fn telemetryFn;
@property (nonatomic, assign) bb_machbox_set_live_effects_fn setEffectsFn;
@property (nonatomic, assign) bb_machbox_send_action_fn sendActionFn;
@property (nonatomic, assign) bb_machbox_set_hdr_config_fn setHdrFn;
@property (nonatomic, assign) bb_machbox_set_audio_mode_fn setAudioModeFn;
@property (nonatomic, assign) bb_machbox_set_swap_ox_fn setSwapOxFn;
@property (nonatomic, assign) uint32_t audioRouteMaxCh;
@property (nonatomic, copy, nullable) void (^audioModeChangedHandler)(uint32_t audioMode);
@property (nonatomic, copy, nullable) void (^hapticsToggledHandler)(BOOL enabled);
@property (nonatomic, copy) dispatch_block_t restartHandler;
@property (nonatomic, copy) dispatch_block_t exitHandler;

@property (nonatomic, strong) UIView *capsuleView;
@property (nonatomic, strong) UIView *thermalDot;
@property (nonatomic, strong) UILabel *capsuleLabel;
@property (nonatomic, strong) UIButton *collapseBtn;
@property (nonatomic, strong) UIButton *edgeStripView;
@property (nonatomic, strong) UIView *panelBackdrop;
@property (nonatomic, strong) UIView *panelCard;
@property (nonatomic, strong) UIView *dirtyBanner;
@property (nonatomic, strong) UILabel *statsHeaderLabel;
@property (nonatomic, strong) UILabel *cpuFallbackLabel;
@property (nonatomic, strong) NSMutableArray<UIButton *> *presetButtons;
@property (nonatomic, strong) UISegmentedControl *cpuSeg;
@property (nonatomic, strong) UISegmentedControl *aspectSeg;
@property (nonatomic, strong) UISegmentedControl *hdrSeg;
@property (nonatomic, strong) UISegmentedControl *audioSeg;
@property (nonatomic, strong) UISwitch *hapticsSwitch;
@property (nonatomic, strong) UISwitch *swapOxSwitch;
@property (nonatomic, strong) NSMutableArray<UISwitch *> *fxSwitches;
@property (nonatomic, strong) UISwitch *touchSwitch;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, assign) BOOL smokeTriggered;
@property (nonatomic, assign) NSInteger smokeTicks;
@end

@implementation BBMachBoxOverlayViewController

- (BOOL)prefersStatusBarHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    self.presetButtons = [NSMutableArray array];
    self.fxSwitches = [NSMutableArray array];
    [self buildCapsule];
    [self buildEdgeStrip];
    [self buildControlPanel];
    [self syncPanelUI];

    __weak typeof(self) weakSelf = self;
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(__unused NSTimer *t) {
        [weakSelf onTelemetryTick];
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.pollTimer forMode:NSRunLoopCommonModes];
}

- (void)dealloc {
    [self.pollTimer invalidate];
}

- (void)buildCapsule {
    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
    UIVisualEffectView *blurView = [[UIVisualEffectView alloc] initWithEffect:blur];
    blurView.layer.cornerRadius = 17.0;
    blurView.layer.masksToBounds = YES;
    blurView.layer.borderWidth = 0.75;
    blurView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    self.capsuleView = blurView;

    CGFloat w = MAX(self.view.bounds.size.width, 400.0);
    blurView.frame = CGRectMake(w - 286.0, 14.0, 272.0, 34.0);
    blurView.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleBottomMargin;
    [self.view addSubview:blurView];
    self.overlayWindow.capsuleView = blurView;

    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(11, 13, 8, 8)];
    dot.layer.cornerRadius = 4.0;
    dot.backgroundColor = [UIColor colorWithRed:0.20 green:0.86 blue:0.48 alpha:1.0];
    [blurView.contentView addSubview:dot];
    self.thermalDot = dot;

    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(25, 0, 210, 34)];
    lbl.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightSemibold];
    lbl.textColor = [UIColor colorWithWhite:0.96 alpha:1.0];
    lbl.adjustsFontSizeToFitWidth = YES;
    lbl.minimumScaleFactor = 0.85;
    lbl.text = @"-- FPS · -- ms · STATIC";
    [blurView.contentView addSubview:lbl];
    self.capsuleLabel = lbl;

    UIButton *hideBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    hideBtn.frame = CGRectMake(238, 2, 30, 30);
    [hideBtn setImage:[UIImage systemImageNamed:@"chevron.right.2"] forState:UIControlStateNormal];
    hideBtn.tintColor = [UIColor colorWithWhite:0.75 alpha:0.9];
    [hideBtn addTarget:self action:@selector(collapseCapsule) forControlEvents:UIControlEventTouchUpInside];
    [blurView.contentView addSubview:hideBtn];
    self.collapseBtn = hideBtn;

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(openPanel)];
    [blurView addGestureRecognizer:tap];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPanCapsule:)];
    [blurView addGestureRecognizer:pan];
}

- (void)buildEdgeStrip {
    UIButton *strip = [UIButton buttonWithType:UIButtonTypeCustom];
    CGFloat w = MAX(self.view.bounds.size.width, 400.0);
    strip.frame = CGRectMake(w - 10.0, 60.0, 10.0, 56.0);
    strip.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.55];
    strip.layer.cornerRadius = 5.0;
    strip.layer.borderWidth = 0.5;
    strip.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;
    strip.hidden = YES;
    strip.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [strip addTarget:self action:@selector(restoreCapsule) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:strip];
    self.edgeStripView = strip;
    self.overlayWindow.edgeStripView = strip;
}

- (void)onPanCapsule:(UIPanGestureRecognizer *)pan {
    CGPoint delta = [pan translationInView:self.view];
    [pan setTranslation:CGPointZero inView:self.view];
    CGRect f = self.capsuleView.frame;
    CGRect b = self.view.bounds;
    UIEdgeInsets ins = self.view.safeAreaInsets;
    f.origin.x = MIN(MAX(ins.left + 8.0, f.origin.x + delta.x), b.size.width - f.size.width - ins.right - 8.0);
    f.origin.y = MIN(MAX(ins.top + 8.0, f.origin.y + delta.y), b.size.height - f.size.height - ins.bottom - 8.0);
    self.capsuleView.frame = f;
    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        CGFloat leftEdge = ins.left + 12.0;
        CGFloat rightEdge = b.size.width - f.size.width - ins.right - 12.0;
        f.origin.x = (CGRectGetMidX(f) < b.size.width * 0.5) ? leftEdge : rightEdge;
        [UIView animateWithDuration:0.22 animations:^{
            self.capsuleView.frame = f;
        }];
    }
}

- (void)collapseCapsule {
    CGRect cf = self.capsuleView.frame;
    CGFloat w = self.view.bounds.size.width;
    BOOL onLeft = CGRectGetMidX(cf) < w * 0.5;
    self.edgeStripView.frame = CGRectMake(onLeft ? 0.0 : (w - 10.0), cf.origin.y, 10.0, 52.0);
    self.capsuleView.hidden = YES;
    self.edgeStripView.hidden = NO;
}

- (void)restoreCapsule {
    self.edgeStripView.hidden = YES;
    self.capsuleView.hidden = NO;
}

- (void)buildControlPanel {
    UIView *backdrop = [[UIView alloc] initWithFrame:self.view.bounds];
    backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    backdrop.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    backdrop.hidden = YES;
    [self.view addSubview:backdrop];
    self.panelBackdrop = backdrop;
    self.overlayWindow.panelBackdropView = backdrop;

    UITapGestureRecognizer *dismissTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(closePanel)];
    dismissTap.cancelsTouchesInView = NO;
    UIView *scrim = [[UIView alloc] initWithFrame:backdrop.bounds];
    scrim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [scrim addGestureRecognizer:dismissTap];
    [backdrop addSubview:scrim];

    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
    UIVisualEffectView *card = [[UIVisualEffectView alloc] initWithEffect:blur];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.layer.cornerRadius = 18.0;
    card.layer.masksToBounds = YES;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    [backdrop addSubview:card];
    self.panelCard = card;

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:backdrop.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:backdrop.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:436.0],
        [card.heightAnchor constraintLessThanOrEqualToAnchor:backdrop.heightAnchor multiplier:0.88],
    ]];

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [card.contentView addSubview:scroll];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:card.contentView.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:card.contentView.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:card.contentView.trailingAnchor],
    ]];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.layoutMargins = UIEdgeInsetsMake(14, 16, 16, 16);
    stack.layoutMarginsRelativeArrangement = YES;
    [scroll addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
    ]];

    /* Header */
    UIStackView *hdr = [[UIStackView alloc] init];
    hdr.axis = UILayoutConstraintAxisHorizontal;
    hdr.alignment = UIStackViewAlignmentCenter;
    UILabel *titleLbl = [[UILabel alloc] init];
    titleLbl.text = MCLoc(@"血源诅咒 · 视网膜控制中心", @"Bloodborne · Retina Control Center");
    titleLbl.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightBold];
    titleLbl.textColor = UIColor.whiteColor;
    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [closeBtn setImage:[UIImage systemImageNamed:@"xmark.circle.fill"] forState:UIControlStateNormal];
    closeBtn.tintColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    [closeBtn addTarget:self action:@selector(closePanel) forControlEvents:UIControlEventTouchUpInside];
    [hdr addArrangedSubview:titleLbl];
    [hdr addArrangedSubview:closeBtn];
    [stack addArrangedSubview:hdr];

    UILabel *stats = [[UILabel alloc] init];
    stats.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightMedium];
    stats.textColor = [UIColor colorWithRed:0.55 green:0.86 blue:0.95 alpha:1.0];
    stats.numberOfLines = 0;
    [stack addArrangedSubview:stats];
    self.statsHeaderLabel = stats;

    /* Dirty soft-restart banner */
    UIView *banner = [[UIView alloc] init];
    banner.backgroundColor = [UIColor colorWithRed:0.65 green:0.18 blue:0.14 alpha:0.92];
    banner.layer.cornerRadius = 10.0;
    banner.hidden = YES;
    UIStackView *bStack = [[UIStackView alloc] init];
    bStack.axis = UILayoutConstraintAxisHorizontal;
    bStack.alignment = UIStackViewAlignmentCenter;
    bStack.spacing = 8.0;
    bStack.layoutMargins = UIEdgeInsetsMake(8, 10, 8, 10);
    bStack.layoutMarginsRelativeArrangement = YES;
    bStack.translatesAutoresizingMaskIntoConstraints = NO;
    [banner addSubview:bStack];
    [NSLayoutConstraint activateConstraints:@[
        [bStack.topAnchor constraintEqualToAnchor:banner.topAnchor],
        [bStack.bottomAnchor constraintEqualToAnchor:banner.bottomAnchor],
        [bStack.leadingAnchor constraintEqualToAnchor:banner.leadingAnchor],
        [bStack.trailingAnchor constraintEqualToAnchor:banner.trailingAnchor],
    ]];
    UILabel *bLbl = [[UILabel alloc] init];
    bLbl.text = MCLoc(@"分辨率/比例/CPU模式需重启生效", @"Settings change needs restart");
    bLbl.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    bLbl.textColor = UIColor.whiteColor;
    UIButton *bBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [bBtn addTarget:self action:@selector(applyAndRestart) forControlEvents:UIControlEventTouchUpInside];
    {
        UIButtonConfiguration *bCfg = [UIButtonConfiguration plainButtonConfiguration];
        bCfg.title = MCLoc(@"保存并立即软重启生效", @"Save & Soft Restart");
        bCfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *inAttr) {
            NSMutableDictionary *m = [inAttr mutableCopy];
            m[NSFontAttributeName] = [UIFont systemFontOfSize:12.0 weight:UIFontWeightBold];
            return m;
        };
        bCfg.baseForegroundColor = UIColor.whiteColor;
        bCfg.contentInsets = NSDirectionalEdgeInsetsMake(5, 8, 5, 8);
        bCfg.background.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.2];
        bCfg.background.cornerRadius = 6.0;
        bBtn.configuration = bCfg;
    }
    [bStack addArrangedSubview:bLbl];
    [bStack addArrangedSubview:bBtn];
    [stack addArrangedSubview:banner];
    self.dirtyBanner = banner;

    /* Section A: Resolution Presets */
    [stack addArrangedSubview:[self sectionLabel:MCLoc(@"A. 视网膜分辨率与 MetalFX 超分档位", @"A. Retina Resolution & MetalFX Presets")]];
    NSString *compatTitle = self.highMemory
        ? MCLoc(@"高帧竞技档 · 640×360 → MetalFX 960×540", @"High-FPS 540p · 640×360 → MetalFX 960×540")
        : MCLoc(@"兼容基准档 · 640×360 → MetalFX 960×540", @"Compat Baseline · 640×360 → MetalFX 960×540");
    NSArray<NSDictionary *> *presets = @[
        @{@"id": @(BBProfilePresetLow1080), @"title": MCLoc(@"低温省电档 · 640×360 → MetalFX 1920×1080", @"Eco 1080p · 640×360 → MetalFX 1920×1080"), @"hi": @YES},
        @{@"id": @(BBProfilePresetBal1080), @"title": MCLoc(@"高清均衡档 · 960×540 → MetalFX 1920×1080 (推荐)", @"Balanced 1080p · 960×540 → MetalFX 1920×1080 (Default)"), @"hi": @YES},
        @{@"id": @(BBProfilePresetRet1260), @"title": MCLoc(@"视网膜点对点 · 1124×632 → MetalFX 2240×1260", @"Retina 1:1 · 1124×632 → MetalFX 2240×1260"), @"hi": @YES},
        @{@"id": @(BBProfilePresetCompat540), @"title": compatTitle, @"hi": @NO},
    ];
    for (NSDictionary *p in presets) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.tag = [p[@"id"] integerValue];
        btn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        UIButtonConfiguration *pCfg = [UIButtonConfiguration plainButtonConfiguration];
        pCfg.title = p[@"title"];
        pCfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *inAttr) {
            NSMutableDictionary *m = [inAttr mutableCopy];
            m[NSFontAttributeName] = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
            return m;
        };
        pCfg.baseForegroundColor = UIColor.whiteColor;
        pCfg.contentInsets = NSDirectionalEdgeInsetsMake(8, 10, 8, 10);
        pCfg.background.cornerRadius = 8.0;
        pCfg.background.strokeWidth = 1.0;
        btn.configuration = pCfg;
        BOOL needsHi = [p[@"hi"] boolValue];
        if (needsHi && !self.highMemory) {
            btn.enabled = NO;
            btn.alpha = 0.42;
        }
        [btn addTarget:self action:@selector(selectPreset:) forControlEvents:UIControlEventTouchUpInside];
        [stack addArrangedSubview:btn];
        [self.presetButtons addObject:btn];
    }
    if (!self.highMemory) {
        UILabel *warn = [[UILabel alloc] init];
        warn.text = MCLoc(@"当前设备未解锁 8GiB 高内存配额，已锁定兼容档防 Jetsam", @"High-memory entitlement inactive; high-res presets locked");
        warn.font = [UIFont systemFontOfSize:11.0];
        warn.textColor = [UIColor colorWithRed:1.0 green:0.75 blue:0.35 alpha:1.0];
        [stack addArrangedSubview:warn];
    }

    /* Section B: Aspect Ratio & CPU Acceleration */
    [stack addArrangedSubview:[self sectionLabel:MCLoc(@"B. 画面比例与 CPU 加速模式", @"B. Aspect Ratio & CPU Acceleration")]];
    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"16:9 标准（居中黑边）", @"16:9 Standard"),
        MCLoc(@"全屏超宽（适配屏幕）", @"Full Ultrawide"),
    ]];
    [seg addTarget:self action:@selector(onAspectChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:seg];
    self.aspectSeg = seg;

    UISegmentedControl *cpuSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"自动无感混合 JIT（推荐）", @"Auto Hybrid JIT"),
        MCLoc(@"强制纯静态免 JIT", @"Force Pure Static"),
    ]];
    [cpuSeg addTarget:self action:@selector(onCpuModeChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:cpuSeg];
    self.cpuSeg = cpuSeg;

    UILabel *fbLbl = [[UILabel alloc] init];
    fbLbl.text = MCLoc(@"未检测到调试挂载，已自动静默回退纯静态运行", @"No JIT debugger attachment detected; running silently in Pure Static mode");
    fbLbl.font = [UIFont systemFontOfSize:11.0];
    fbLbl.textColor = [UIColor colorWithRed:0.96 green:0.78 blue:0.32 alpha:1.0];
    fbLbl.numberOfLines = 0;
    fbLbl.hidden = YES;
    [stack addArrangedSubview:fbLbl];
    self.cpuFallbackLabel = fbLbl;

    /* Section C: Live Effects */
    [stack addArrangedSubview:[self sectionLabel:MCLoc(@"C. 画面特效实时热开关（免重启）", @"C. Live Post-Processing Effects (Instant)")]];
    NSArray<NSDictionary *> *fxList = @[
        @{@"bit": @(BB_MACHBOX_FX_CA), @"name": MCLoc(@"色差 (Chromatic Aberration)", @"Chromatic Aberration")},
        @{@"bit": @(BB_MACHBOX_FX_MOTION_BLUR), @"name": MCLoc(@"动态模糊 (Motion Blur)", @"Motion Blur")},
        @{@"bit": @(BB_MACHBOX_FX_DOF), @"name": MCLoc(@"景深 (Depth of Field)", @"Depth of Field")},
        @{@"bit": @(BB_MACHBOX_FX_SSAO), @"name": MCLoc(@"环境光遮蔽 (SSAO)", @"SSAO")},
        @{@"bit": @(BB_MACHBOX_FX_DYNAMIC_SHADOWS), @"name": MCLoc(@"动态阴影 (Dynamic Shadows)", @"Dynamic Shadows")},
        @{@"bit": @(BB_MACHBOX_FX_SHARPEN), @"name": MCLoc(@"MetalFX 锐化 (Sharpen)", @"MetalFX Sharpen")},
    ];
    for (NSDictionary *fx in fxList) {
        UIStackView *row = [[UIStackView alloc] init];
        row.axis = UILayoutConstraintAxisHorizontal;
        row.alignment = UIStackViewAlignmentCenter;
        UILabel *l = [[UILabel alloc] init];
        l.text = fx[@"name"];
        l.font = [UIFont systemFontOfSize:13.0];
        l.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
        UISwitch *sw = [[UISwitch alloc] init];
        sw.tag = [fx[@"bit"] integerValue];
        sw.transform = CGAffineTransformMakeScale(0.82, 0.82);
        [sw addTarget:self action:@selector(onEffectToggled:) forControlEvents:UIControlEventValueChanged];
        [row addArrangedSubview:l];
        [row addArrangedSubview:sw];
        [stack addArrangedSubview:row];
        [self.fxSwitches addObject:sw];
    }

    /* Section D: Immersion (Auto HDR, 7.1 Spatial Audio, CoreHaptics, O/X Swap) */
    [stack addArrangedSubview:[self sectionLabel:MCLoc(@"D. 沉浸增强 · HDR / 空间音频 / 触感 / 按键（免重启）", @"D. Immersion · Auto HDR / Spatial Audio / Haptics (Instant)")]];

    UISegmentedControl *hdrSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"关闭 (SDR)", @"Off (SDR)"),
        @"NHDR",
        @"Pumbo",
        @"BT.2446A",
    ]];
    [hdrSeg addTarget:self action:@selector(onHdrChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:hdrSeg];
    self.hdrSeg = hdrSeg;

    UISegmentedControl *audioSeg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"立体声 (2.0)", @"Stereo (2.0)"),
        MCLoc(@"原生 7.1 空间音频", @"Native 7.1 Spatial"),
    ]];
    [audioSeg addTarget:self action:@selector(onAudioModeChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:audioSeg];
    self.audioSeg = audioSeg;

    UIStackView *hapRow = [[UIStackView alloc] init];
    hapRow.axis = UILayoutConstraintAxisHorizontal;
    hapRow.alignment = UIStackViewAlignmentCenter;
    UILabel *hapLbl = [[UILabel alloc] init];
    hapLbl.text = MCLoc(@"触感震动 (双马达 / Taptic)", @"Dual-Motor Haptics");
    hapLbl.font = [UIFont systemFontOfSize:13.0];
    hapLbl.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    UISwitch *hapSw = [[UISwitch alloc] init];
    hapSw.transform = CGAffineTransformMakeScale(0.82, 0.82);
    [hapSw addTarget:self action:@selector(onHapticsToggled:) forControlEvents:UIControlEventValueChanged];
    [hapRow addArrangedSubview:hapLbl];
    [hapRow addArrangedSubview:hapSw];
    [stack addArrangedSubview:hapRow];
    self.hapticsSwitch = hapSw;

    UIStackView *oxRow = [[UIStackView alloc] init];
    oxRow.axis = UILayoutConstraintAxisHorizontal;
    oxRow.alignment = UIStackViewAlignmentCenter;
    UILabel *oxLbl = [[UILabel alloc] init];
    oxLbl.text = MCLoc(@"O / X 确认键互换 (PS 日版 ↔ 欧美)", @"Swap O / X Confirm Buttons");
    oxLbl.font = [UIFont systemFontOfSize:13.0];
    oxLbl.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    UISwitch *oxSw = [[UISwitch alloc] init];
    oxSw.transform = CGAffineTransformMakeScale(0.82, 0.82);
    [oxSw addTarget:self action:@selector(onSwapOxToggled:) forControlEvents:UIControlEventValueChanged];
    [oxRow addArrangedSubview:oxLbl];
    [oxRow addArrangedSubview:oxSw];
    [stack addArrangedSubview:oxRow];
    self.swapOxSwitch = oxSw;

    /* Section E: Quick Controls */
    [stack addArrangedSubview:[self sectionLabel:MCLoc(@"E. 快捷控制", @"E. Quick Controls")]];
    UIStackView *tRow = [[UIStackView alloc] init];
    tRow.axis = UILayoutConstraintAxisHorizontal;
    tRow.alignment = UIStackViewAlignmentCenter;
    UILabel *tLbl = [[UILabel alloc] init];
    tLbl.text = MCLoc(@"虚拟触控按键显示", @"On-Screen Touch Controls");
    tLbl.font = [UIFont systemFontOfSize:13.0];
    tLbl.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    UISwitch *tSw = [[UISwitch alloc] init];
    tSw.transform = CGAffineTransformMakeScale(0.82, 0.82);
    [tSw addTarget:self action:@selector(onTouchToggled:) forControlEvents:UIControlEventValueChanged];
    [tRow addArrangedSubview:tLbl];
    [tRow addArrangedSubview:tSw];
    [stack addArrangedSubview:tRow];
    self.touchSwitch = tSw;

    UIStackView *btnRow = [[UIStackView alloc] init];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.distribution = UIStackViewDistributionFillEqually;
    btnRow.spacing = 8.0;

    UIButton *f1Btn = [UIButton buttonWithType:UIButtonTypeSystem];
    {
        UIButtonConfiguration *fCfg = [UIButtonConfiguration plainButtonConfiguration];
        fCfg.title = MCLoc(@"底层引擎菜单 (F1)", @"Engine Menu (F1)");
        fCfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *inAttr) {
            NSMutableDictionary *m = [inAttr mutableCopy];
            m[NSFontAttributeName] = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
            return m;
        };
        fCfg.baseForegroundColor = UIColor.whiteColor;
        fCfg.contentInsets = NSDirectionalEdgeInsetsMake(9, 8, 9, 8);
        fCfg.background.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
        fCfg.background.cornerRadius = 8.0;
        f1Btn.configuration = fCfg;
    }
    [f1Btn addTarget:self action:@selector(onToggleEngineMenu) forControlEvents:UIControlEventTouchUpInside];

    UIButton *exitBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    {
        UIButtonConfiguration *eCfg = [UIButtonConfiguration plainButtonConfiguration];
        eCfg.title = MCLoc(@"退出回启动器", @"Exit to Launcher");
        eCfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *inAttr) {
            NSMutableDictionary *m = [inAttr mutableCopy];
            m[NSFontAttributeName] = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
            return m;
        };
        eCfg.baseForegroundColor = UIColor.whiteColor;
        eCfg.contentInsets = NSDirectionalEdgeInsetsMake(9, 8, 9, 8);
        eCfg.background.backgroundColor = [UIColor colorWithRed:0.65 green:0.16 blue:0.16 alpha:0.85];
        eCfg.background.cornerRadius = 8.0;
        exitBtn.configuration = eCfg;
    }
    [exitBtn addTarget:self action:@selector(onExitGame) forControlEvents:UIControlEventTouchUpInside];

    [btnRow addArrangedSubview:f1Btn];
    [btnRow addArrangedSubview:exitBtn];
    [stack addArrangedSubview:btnRow];
}

- (UILabel *)sectionLabel:(NSString *)text {
    UILabel *l = [[UILabel alloc] init];
    l.text = text;
    l.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightBold];
    l.textColor = [UIColor colorWithWhite:0.62 alpha:1.0];
    return l;
}

- (void)syncPanelUI {
    for (UIButton *b in self.presetButtons) {
        BOOL sel = (b.tag == self.editedProfile.preset);
        UIButtonConfiguration *cfg = [b.configuration copy];
        cfg.background.backgroundColor = sel
            ? [UIColor colorWithRed:0.16 green:0.46 blue:0.82 alpha:0.55]
            : [UIColor colorWithWhite:1.0 alpha:0.06];
        cfg.background.strokeColor = sel
            ? [UIColor colorWithRed:0.35 green:0.72 blue:1.0 alpha:0.95]
            : [UIColor colorWithWhite:1.0 alpha:0.12];
        b.configuration = cfg;
    }
    self.aspectSeg.selectedSegmentIndex = (self.editedProfile.aspect_mode == BB_MACHBOX_ASPECT_AUTO) ? 1 : 0;
    self.cpuSeg.selectedSegmentIndex = (self.editedProfile.cpu_mode == BBProfileCpuModePureStatic) ? 1 : 0;
    self.hdrSeg.selectedSegmentIndex = (self.editedProfile.hdr_mode <= BB_MACHBOX_HDR_BT2446A)
        ? (NSInteger)self.editedProfile.hdr_mode : 0;
    self.audioSeg.selectedSegmentIndex = (self.editedProfile.audio_mode == BB_MACHBOX_AUDIO_STEREO) ? 0 : 1;
    self.hapticsSwitch.on = (self.editedProfile.haptics_enabled != 0);
    self.swapOxSwitch.on = (self.editedProfile.swap_ox != 0);
    for (UISwitch *sw in self.fxSwitches) {
        sw.on = ((self.editedProfile.effects_mask & (uint32_t)sw.tag) != 0);
    }
    self.touchSwitch.on = (self.editedProfile.touch_controls != 0);

    BOOL dirty = (self.editedProfile.preset != self.activeProfile.preset ||
                  self.editedProfile.aspect_mode != self.activeProfile.aspect_mode ||
                  self.editedProfile.cpu_mode != self.activeProfile.cpu_mode);
    self.dirtyBanner.hidden = !dirty;
}

- (void)openPanel {
    self.panelBackdrop.hidden = NO;
    self.overlayWindow.panelExpanded = YES;
    [self syncPanelUI];
}

- (void)closePanel {
    self.panelBackdrop.hidden = YES;
    self.overlayWindow.panelExpanded = NO;
}

- (void)selectPreset:(UIButton *)sender {
    BBProfilePreset preset = (BBProfilePreset)sender.tag;
    BBMachBoxProfile next = self.editedProfile;
    next.preset = preset;
    BBMachBoxComputeDimensions(next.preset, next.aspect_mode,
                               &next.render_width, &next.render_height,
                               &next.output_width, &next.output_height);
    self.editedProfile = next;
    [self syncPanelUI];
}

- (void)onAspectChanged:(UISegmentedControl *)seg {
    BBMachBoxProfile next = self.editedProfile;
    next.aspect_mode = (seg.selectedSegmentIndex == 1) ? BB_MACHBOX_ASPECT_AUTO : BB_MACHBOX_ASPECT_16_9;
    BBMachBoxComputeDimensions(next.preset, next.aspect_mode,
                               &next.render_width, &next.render_height,
                               &next.output_width, &next.output_height);
    self.editedProfile = next;
    [self syncPanelUI];
}

- (void)onCpuModeChanged:(UISegmentedControl *)seg {
    BBMachBoxProfile next = self.editedProfile;
    next.cpu_mode = (seg.selectedSegmentIndex == 1) ? BBProfileCpuModePureStatic : BBProfileCpuModeAutoJIT;
    self.editedProfile = next;
    [self syncPanelUI];
}

- (void)applyHdrMode:(uint32_t)hdrMode {
    BBMachBoxProfile next = self.editedProfile;
    next.hdr_mode = (hdrMode <= BB_MACHBOX_HDR_BT2446A) ? hdrMode : BB_MACHBOX_HDR_OFF;
    self.editedProfile = next;
    self->_activeProfile.hdr_mode = next.hdr_mode;
    BBMachBoxSaveProfile(self.dataDir, &next);
    if (self.setHdrFn) {
        float curEDR = 1.0f, potEDR = 1.0f;
        BBMachBoxQueryScreenEDR(self.view.window.windowScene, &curEDR, &potEDR);
        self.setHdrFn(next.hdr_mode, curEDR, potEDR);
    }
}

- (void)onHdrChanged:(UISegmentedControl *)seg {
    [self applyHdrMode:(uint32_t)MAX(0, seg.selectedSegmentIndex)];
    [self syncPanelUI];
}

- (void)applyAudioMode:(uint32_t)audioMode {
    BBMachBoxProfile next = self.editedProfile;
    next.audio_mode = (audioMode == BB_MACHBOX_AUDIO_STEREO) ? BB_MACHBOX_AUDIO_STEREO : BB_MACHBOX_AUDIO_SPATIAL_7_1;
    self.editedProfile = next;
    self->_activeProfile.audio_mode = next.audio_mode;
    BBMachBoxSaveProfile(self.dataDir, &next);
    if (self.audioModeChangedHandler) {
        self.audioModeChangedHandler(next.audio_mode);
    }
    if (self.setAudioModeFn) {
        self.setAudioModeFn(next.audio_mode, self.audioRouteMaxCh ?: 2u);
    }
}

- (void)onAudioModeChanged:(UISegmentedControl *)seg {
    uint32_t m = (seg.selectedSegmentIndex == 0) ? BB_MACHBOX_AUDIO_STEREO : BB_MACHBOX_AUDIO_SPATIAL_7_1;
    [self applyAudioMode:m];
    [self syncPanelUI];
}

- (void)onHapticsToggled:(UISwitch *)sw {
    BBMachBoxProfile next = self.editedProfile;
    next.haptics_enabled = sw.isOn ? 1 : 0;
    self.editedProfile = next;
    self->_activeProfile.haptics_enabled = next.haptics_enabled;
    BBMachBoxSaveProfile(self.dataDir, &next);
    [[BBHapticsManager shared] setEnabled:(next.haptics_enabled != 0)];
    if (next.haptics_enabled) {
        [[BBHapticsManager shared] playTestPulse];
    }
    if (self.hapticsToggledHandler) {
        self.hapticsToggledHandler(next.haptics_enabled != 0);
    }
}

- (void)applySwapOx:(int)enabled {
    BBMachBoxProfile next = self.editedProfile;
    next.swap_ox = enabled ? 1 : 0;
    self.editedProfile = next;
    self->_activeProfile.swap_ox = next.swap_ox;
    BBMachBoxSaveProfile(self.dataDir, &next);
    if (self.setSwapOxFn) {
        self.setSwapOxFn(next.swap_ox);
    }
}

- (void)onSwapOxToggled:(UISwitch *)sw {
    [self applySwapOx:(sw.isOn ? 1 : 0)];
    [self syncPanelUI];
}

- (void)pushLiveEffects:(uint32_t)mask {
    BBMachBoxProfile next = self.editedProfile;
    next.effects_mask = mask;
    self.editedProfile = next;
    self->_activeProfile.effects_mask = mask;
    BBMachBoxSaveProfile(self.dataDir, &next);
    if (self.setEffectsFn) {
        struct bb_machbox_effects_config fx;
        memset(&fx, 0, sizeof(fx));
        fx.struct_size = sizeof(fx);
        fx.chromatic_aberration = (mask & BB_MACHBOX_FX_CA) ? 1 : 0;
        fx.motion_blur = (mask & BB_MACHBOX_FX_MOTION_BLUR) ? 1 : 0;
        fx.dof = (mask & BB_MACHBOX_FX_DOF) ? 1 : 0;
        fx.ssao = (mask & BB_MACHBOX_FX_SSAO) ? 1 : 0;
        fx.dynamic_shadows = (mask & BB_MACHBOX_FX_DYNAMIC_SHADOWS) ? 1 : 0;
        fx.sharpen = (mask & BB_MACHBOX_FX_SHARPEN) ? 1 : 0;
        self.setEffectsFn(&fx);
    }
}

- (void)onEffectToggled:(UISwitch *)sw {
    uint32_t mask = self.editedProfile.effects_mask;
    uint32_t bit = (uint32_t)sw.tag;
    if (sw.isOn) mask |= bit;
    else mask &= ~bit;
    [self pushLiveEffects:mask];
}

- (void)onTouchToggled:(UISwitch *)sw {
    BBMachBoxProfile next = self.editedProfile;
    next.touch_controls = sw.isOn ? 1 : 0;
    self.editedProfile = next;
    self->_activeProfile.touch_controls = next.touch_controls;
    BBMachBoxSaveProfile(self.dataDir, &next);
    if (self.sendActionFn) {
        self.sendActionFn(next.touch_controls ? BB_MACHBOX_ACTION_TOUCH_SHOW : BB_MACHBOX_ACTION_TOUCH_HIDE);
    }
}

- (void)onToggleEngineMenu {
    if (self.sendActionFn) {
        self.sendActionFn(BB_MACHBOX_ACTION_TOGGLE_ENGINE_MENU);
    }
    [self closePanel];
}

- (void)applyAndRestart {
    BBMachBoxProfile next = self.editedProfile;
    BBMachBoxSaveProfile(self.dataDir, &next);
    if (self.restartHandler) {
        self.restartHandler();
    }
}

- (void)onExitGame {
    if (self.exitHandler) {
        self.exitHandler();
    }
}

- (void)onTelemetryTick {
    float curEDR = 1.0f, potEDR = 1.0f;
    BBMachBoxQueryScreenEDR(self.view.window.windowScene, &curEDR, &potEDR);
    if (self.setHdrFn && self.editedProfile.hdr_mode > BB_MACHBOX_HDR_OFF) {
        self.setHdrFn(self.editedProfile.hdr_mode, curEDR, potEDR);
    }

    struct bb_machbox_telemetry tel;
    memset(&tel, 0, sizeof(tel));
    tel.struct_size = sizeof(tel);
    int rc = self.telemetryFn ? self.telemetryFn(&tel) : -1;
    const char *cpuTag = (rc == 0 && tel.cpu_jit_active) ? "JIT" : "STATIC";
    NSString *hdrTag = (rc == 0 && tel.hdr_mode_active > 0u) ? @" · HDR" : @"";
    if (rc == 0 && tel.fps > 0.01f) {
        self.capsuleLabel.text = [NSString stringWithFormat:@"%.1f FPS · %.0f ms · %s%@", tel.fps, tel.frame_ms_p50, cpuTag, hdrTag];
    } else {
        self.capsuleLabel.text = [NSString stringWithFormat:@"%ux%u · %s%@",
                                  self.activeProfile.output_width, self.activeProfile.output_height, cpuTag, hdrTag];
    }

    NSProcessInfoThermalState ts = NSProcessInfo.processInfo.thermalState;
    const char *tsStr = "Nominal";
    UIColor *dotColor = [UIColor colorWithRed:0.20 green:0.86 blue:0.48 alpha:1.0];
    if (ts == NSProcessInfoThermalStateFair) {
        tsStr = "Fair";
        dotColor = [UIColor colorWithRed:0.96 green:0.78 blue:0.22 alpha:1.0];
    } else if (ts == NSProcessInfoThermalStateSerious) {
        tsStr = "Serious";
        dotColor = [UIColor colorWithRed:0.98 green:0.48 blue:0.18 alpha:1.0];
    } else if (ts == NSProcessInfoThermalStateCritical) {
        tsStr = "Critical";
        dotColor = [UIColor colorWithRed:0.95 green:0.22 blue:0.24 alpha:1.0];
    }
    self.thermalDot.backgroundColor = dotColor;

    uint32_t rw = tel.render_width ? tel.render_width : self.activeProfile.render_width;
    uint32_t rh = tel.render_height ? tel.render_height : self.activeProfile.render_height;
    uint32_t ow = tel.output_width ? tel.output_width : self.activeProfile.output_width;
    uint32_t oh = tel.output_height ? tel.output_height : self.activeProfile.output_height;
    NSString *cpuLine = (rc == 0 && tel.cpu_jit_active)
        ? [NSString stringWithFormat:@"CPU: HYBRID JIT (%u blks, %u KiB) | Trans %u/s",
           tel.jit_blocks, tel.jit_pool_used_kb, tel.translator_calls_per_sec]
        : [NSString stringWithFormat:@"CPU: STATIC | Trans %u/s", tel.translator_calls_per_sec];
    uint32_t activeCh = (rc == 0 && tel.audio_channels_active) ? tel.audio_channels_active : 2u;
    const char *hdrName = BBHdrModeLabel(tel.hdr_mode_active);
    self.statsHeaderLabel.text = [NSString stringWithFormat:
        @"Render %ux%u → MetalFX %ux%u | Metal %u MiB\n"
        @"FPS %.1f | p50 %.1f ms | p95 %.1f ms | Thermal %s\n"
        @"HDR %s (EDR %.2f/%.2f) | Audio %s (%uch)\n%@",
        rw, rh, ow, oh, tel.metal_allocated_mb, tel.fps, tel.frame_ms_p50, tel.frame_ms_p95, tsStr,
        hdrName, curEDR, potEDR,
        (activeCh >= 6u) ? "7.1 Spatial" : "2.0 Stereo", (unsigned)activeCh,
        cpuLine];

    BOOL autoJitFellBack = (self.activeProfile.cpu_mode == BBProfileCpuModeAutoJIT && rc == 0 && !tel.cpu_jit_active);
    self.cpuFallbackLabel.hidden = !autoJitFellBack;

    /* Automated HUD & fallback verification under BB_HUD_SMOKE=1 */
    const char *smoke = getenv("BB_HUD_SMOKE");
    if (smoke && smoke[0] == '1' && !self.smokeTriggered) {
        self.smokeTicks++;
        if ((rc == 0 && tel.fps > 1.0f && self.smokeTicks >= 6) || self.smokeTicks >= 20) {
            self.smokeTriggered = YES;
            fprintf(stderr, "[BB_HUD_SMOKE] capsule fps=%.1f p50=%.2f p95=%.2f metal=%uMiB res=%ux%u->%ux%u cpu=%s fallbackNotice=%d hdr=%s edr=%.2f audioCh=%u\n",
                    tel.fps, tel.frame_ms_p50, tel.frame_ms_p95, tel.metal_allocated_mb,
                    rw, rh, ow, oh, cpuTag, autoJitFellBack ? 1 : 0, hdrName, curEDR, (unsigned)activeCh);
            fflush(stderr);
            [self runSmokeSequence];
        }
    }
}

- (void)runSmokeSequence {
    __weak typeof(self) weakSelf = self;
    [self collapseCapsule];
    BOOL hiddenOk = self.capsuleView.hidden && !self.edgeStripView.hidden;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf restoreCapsule];
        BOOL restoredOk = !weakSelf.capsuleView.hidden && weakSelf.edgeStripView.hidden;
        fprintf(stderr, "[BB_HUD_SMOKE] collapse_restore hiddenOk=%d restoredOk=%d\n", hiddenOk ? 1 : 0, restoredOk ? 1 : 0);
        fflush(stderr);
        [weakSelf openPanel];
        uint32_t origMask = weakSelf.editedProfile.effects_mask;
        uint32_t origHdr = weakSelf.editedProfile.hdr_mode;
        uint32_t origAudio = weakSelf.editedProfile.audio_mode;
        int32_t origSwap = weakSelf.editedProfile.swap_ox;
        uint32_t offMask = origMask & ~(BB_MACHBOX_FX_CA | BB_MACHBOX_FX_MOTION_BLUR);
        [weakSelf pushLiveEffects:offMask];
        [weakSelf applyHdrMode:BB_MACHBOX_HDR_PUMBO];
        [weakSelf applyAudioMode:BB_MACHBOX_AUDIO_STEREO];
        [weakSelf applySwapOx:1];
        [[BBHapticsManager shared] applyMotorLarge:180 small:220];
        [weakSelf syncPanelUI];
        fprintf(stderr, "[BB_HUD_SMOKE] live_stage2c_on mask=0x%x hdr=2 audio=0 swap_ox=1 haptics=180/220\n", offMask);
        fflush(stderr);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [[BBHapticsManager shared] applyMotorLarge:0 small:0];
            [weakSelf pushLiveEffects:origMask];
            [weakSelf applyHdrMode:origHdr];
            [weakSelf applyAudioMode:origAudio];
            [weakSelf applySwapOx:origSwap];
            [weakSelf syncPanelUI];
            fprintf(stderr, "[BB_HUD_SMOKE] live_stage2c_restored mask=0x%x hdr=%u audio=%u swap_ox=%d\n",
                    origMask, origHdr, origAudio, origSwap);
            fflush(stderr);
            int mrc = weakSelf.sendActionFn ? weakSelf.sendActionFn(BB_MACHBOX_ACTION_TOGGLE_ENGINE_MENU) : -1;
            fprintf(stderr, "[BB_HUD_SMOKE] f1_menu_toggled rc=%d\n", mrc);
            fflush(stderr);
            [weakSelf closePanel];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                fprintf(stderr, "[BB_HUD_SMOKE] triggering_clean_exit\n");
                fflush(stderr);
                if (weakSelf.exitHandler) weakSelf.exitHandler();
            });
        });
    });
}

@end

/* ============================================================================
 * Singleton Controller
 * ============================================================================ */

@interface BBMachBoxHUDController ()
@property (nonatomic, strong, nullable) BBMachBoxOverlayWindow *window;
@property (nonatomic, strong, nullable) BBMachBoxOverlayViewController *vc;
@end

@implementation BBMachBoxHUDController

+ (instancetype)shared {
    static BBMachBoxHUDController *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [BBMachBoxHUDController new]; });
    return inst;
}

- (void)attachToWindowScene:(UIWindowScene *)scene
                    dataDir:(NSString *)dataDir
        highMemoryAvailable:(BOOL)highMem
              activeProfile:(const BBMachBoxProfile *)profile
                telemetryFn:(nullable bb_machbox_get_telemetry_fn)telemetryFn
               setEffectsFn:(nullable bb_machbox_set_live_effects_fn)setEffectsFn
               sendActionFn:(nullable bb_machbox_send_action_fn)sendActionFn
                   setHdrFn:(nullable bb_machbox_set_hdr_config_fn)setHdrFn
             setAudioModeFn:(nullable bb_machbox_set_audio_mode_fn)setAudioModeFn
                setSwapOxFn:(nullable bb_machbox_set_swap_ox_fn)setSwapOxFn
      audioRouteMaxChannels:(uint32_t)routeMaxCh
    audioModeChangedHandler:(nullable void (^)(uint32_t audioMode))audioHandler
      hapticsToggledHandler:(nullable void (^)(BOOL enabled))hapticsHandler
             restartHandler:(dispatch_block_t)restartHandler
                exitHandler:(dispatch_block_t)exitHandler {
    if (!scene || self.window) return;
    BBMachBoxOverlayWindow *win = [[BBMachBoxOverlayWindow alloc] initWithWindowScene:scene];
    win.backgroundColor = UIColor.clearColor;
    win.windowLevel = UIWindowLevelStatusBar + 50.0;

    BBMachBoxOverlayViewController *vc = [BBMachBoxOverlayViewController new];
    vc.overlayWindow = win;
    vc.dataDir = dataDir;
    vc.highMemory = highMem;
    vc.activeProfile = *profile;
    vc.editedProfile = *profile;
    vc.telemetryFn = telemetryFn;
    vc.setEffectsFn = setEffectsFn;
    vc.sendActionFn = sendActionFn;
    vc.setHdrFn = setHdrFn;
    vc.setAudioModeFn = setAudioModeFn;
    vc.setSwapOxFn = setSwapOxFn;
    vc.audioRouteMaxCh = routeMaxCh ?: 2u;
    vc.audioModeChangedHandler = audioHandler;
    vc.hapticsToggledHandler = hapticsHandler;
    vc.restartHandler = restartHandler;
    vc.exitHandler = exitHandler;

    win.rootViewController = vc;
    win.hidden = NO;
    self.vc = vc;
    self.window = win;
}

- (void)updateAudioRouteMaxChannels:(uint32_t)routeMaxCh {
    if (self.vc) {
        self.vc.audioRouteMaxCh = routeMaxCh ?: 2u;
    }
}

- (void)detach {
    [self.vc.pollTimer invalidate];
    self.window.hidden = YES;
    self.window.rootViewController = nil;
    self.vc = nil;
    self.window = nil;
}

@end

/* ============================================================================
 * Pre-Launch Bloodborne Profile Configuration Sheet
 * ============================================================================ */

void BBMachBoxPresentProfileSheet(UIViewController *presenter,
                                  NSString *dataDir,
                                  BOOL highMemoryAvailable,
                                  dispatch_block_t _Nullable onSaved) {
    if (!presenter || !dataDir.length) return;
    __block BBMachBoxProfile prof;
    BBMachBoxLoadProfile(dataDir, highMemoryAvailable, &prof);

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:MCLoc(@"《血源诅咒》视网膜与 CPU 预设", @"Bloodborne Retina & CPU Profile")
                                                                   message:[NSString stringWithFormat:@"%ux%u → MetalFX %ux%u (%@, %@, HDR %s, %@)",
                                                                            prof.render_width, prof.render_height,
                                                                            prof.output_width, prof.output_height,
                                                                            prof.aspect_mode == BB_MACHBOX_ASPECT_AUTO ? @"Ultrawide" : @"16:9",
                                                                            prof.cpu_mode == BBProfileCpuModePureStatic ? @"Pure Static" : @"Auto Hybrid JIT",
                                                                            BBHdrModeLabel(prof.hdr_mode),
                                                                            prof.audio_mode == BB_MACHBOX_AUDIO_STEREO ? @"Stereo" : @"7.1 Spatial"]
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    NSString *compatOpt = highMemoryAvailable
        ? MCLoc(@"高帧竞技 · 640×360 → 960×540", @"High-FPS · 640×360 → 960×540")
        : MCLoc(@"兼容基准 · 640×360 → 960×540", @"Compat · 640×360 → 960×540");
    NSArray<NSDictionary *> *opts = @[
        @{@"p": @(BBProfilePresetLow1080), @"t": MCLoc(@"低温省电 · 640×360 → 1920×1080", @"Eco · 640×360 → 1920×1080"), @"hi": @YES},
        @{@"p": @(BBProfilePresetBal1080), @"t": MCLoc(@"高清均衡 · 960×540 → 1920×1080", @"Balanced · 960×540 → 1920×1080"), @"hi": @YES},
        @{@"p": @(BBProfilePresetRet1260), @"t": MCLoc(@"视网膜 1:1 · 1124×632 → 2240×1260", @"Retina 1:1 · 1124×632 → 2240×1260"), @"hi": @YES},
        @{@"p": @(BBProfilePresetCompat540), @"t": compatOpt, @"hi": @NO},
    ];
    for (NSDictionary *o in opts) {
        if ([o[@"hi"] boolValue] && !highMemoryAvailable) continue;
        BBProfilePreset p = (BBProfilePreset)[o[@"p"] integerValue];
        NSString *mark = (p == prof.preset) ? @" ✓" : @"";
        [sheet addAction:[UIAlertAction actionWithTitle:[o[@"t"] stringByAppendingString:mark]
                                                  style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *a) {
            prof.preset = p;
            BBMachBoxComputeDimensions(prof.preset, prof.aspect_mode,
                                       &prof.render_width, &prof.render_height,
                                       &prof.output_width, &prof.output_height);
            BBMachBoxSaveProfile(dataDir, &prof);
            if (onSaved) onSaved();
        }]];
    }
    NSString *aspectTitle = (prof.aspect_mode == BB_MACHBOX_ASPECT_AUTO)
        ? MCLoc(@"切换画面比例 → 16:9 标准", @"Switch Aspect → 16:9 Standard")
        : MCLoc(@"切换画面比例 → 全屏超宽", @"Switch Aspect → Full Ultrawide");
    [sheet addAction:[UIAlertAction actionWithTitle:aspectTitle style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        prof.aspect_mode = (prof.aspect_mode == BB_MACHBOX_ASPECT_AUTO) ? BB_MACHBOX_ASPECT_16_9 : BB_MACHBOX_ASPECT_AUTO;
        BBMachBoxComputeDimensions(prof.preset, prof.aspect_mode,
                                   &prof.render_width, &prof.render_height,
                                   &prof.output_width, &prof.output_height);
        BBMachBoxSaveProfile(dataDir, &prof);
        if (onSaved) onSaved();
    }]];
    NSString *cpuTitle = (prof.cpu_mode == BBProfileCpuModePureStatic)
        ? MCLoc(@"切换 CPU 模式 → 自动无感混合 JIT", @"Switch CPU → Auto Hybrid JIT")
        : MCLoc(@"切换 CPU 模式 → 强制纯静态免 JIT", @"Switch CPU → Force Pure Static");
    [sheet addAction:[UIAlertAction actionWithTitle:cpuTitle style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        prof.cpu_mode = (prof.cpu_mode == BBProfileCpuModePureStatic)
            ? BBProfileCpuModeAutoJIT
            : BBProfileCpuModePureStatic;
        BBMachBoxSaveProfile(dataDir, &prof);
        if (onSaved) onSaved();
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:MCLoc(@"取消", @"Cancel") style:UIControlStateNormal == 0 ? UIAlertActionStyleCancel : UIAlertActionStyleCancel handler:nil]];
    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = presenter.view;
        sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(presenter.view.bounds), CGRectGetMidY(presenter.view.bounds), 1, 1);
    }
    [presenter presentViewController:sheet animated:YES completion:nil];
}
