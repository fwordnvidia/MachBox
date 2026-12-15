// Floating real-time Performance Monitoring HUD card + global toggle API.
// Displays live FPS + frame time, 36-sample FPS sparkline, CPU%, RAM footprint bar,
// thermal state badge, and MetalFX / Optical-Flow 2x enhancer status.
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

typedef struct {
    double fps;
    double frameMs;
    double cpuPercent;
    double memMB;
    double availMB;
    double limitMB;
    int threads;
    int thermalState;
    int controllers;
} ShimStatsSnapshot;

typedef struct {
    int upscaleMode;
    int frameGenMode;
    int frameCap;
    int scalerKind;
    unsigned inW, inH;
    unsigned outW, outH;
    double renderFps;
    double outFps;
    int midActive;
    int autoHdrMode;
    int autoHdrState;
    double effectiveHeadroom;
    double currentEDR;
    double potentialEDR;
    int isExternalScreen;
    int sharpnessMode;
    int nativeTemporalActive;
} ShimEnhancerMetrics;

extern void ShimGetStatsSnapshot(ShimStatsSnapshot *outSnap) __attribute__((weak_import));
extern void ShimGetEnhancerMetrics(ShimEnhancerMetrics *outMetrics) __attribute__((weak_import));
extern int ShimEnhancerPollFpsUpgradeSuggestion(int *outPrimaryCap, int *outSecondaryCap, double *outGpuMs, char *outHintBuf, size_t hintBufLen) __attribute__((weak_import));
extern void ShimEnhancerSetGameFrameCap(int cap) __attribute__((weak_import));
extern void ShimEnhancerDismissFpsSuggestion(void) __attribute__((weak_import));

static NSString *const kShimPerfHUDKey = @"MCPerfHUDEnabled";
static NSString *const kShimPerfHUDChangedNotification = @"SHIMPerfHUDChangedNotification";

static inline BOOL ShimHUDIsChineseUI(void) {
    NSString *mode = [[NSUserDefaults standardUserDefaults] stringForKey:@"MCAppLanguage"].lowercaseString;
    if ([mode isEqualToString:@"zh"]) return YES;
    if ([mode isEqualToString:@"en"]) return NO;
    NSString *pref = [NSLocale preferredLanguages].firstObject.lowercaseString ?: @"en";
    return [pref hasPrefix:@"zh"];
}

static inline NSString *ShimHUDLoc(NSString *zh, NSString *en) {
    return ShimHUDIsChineseUI() ? zh : en;
}

__attribute__((visibility("default")))
BOOL ShimPerfHUDIsEnabled(void) {
    const char *env = getenv("SHIM_PERF_HUD");
    if (env && env[0]) {
        NSString *s = @(env).lowercaseString;
        if ([s isEqualToString:@"0"] || [s isEqualToString:@"off"] || [s isEqualToString:@"false"] || [s isEqualToString:@"no"]) {
            return NO;
        }
        return YES;
    }
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([ud objectForKey:kShimPerfHUDKey] == nil) {
        return YES; // Default enabled on first launch
    }
    return [ud boolForKey:kShimPerfHUDKey];
}

// MARK: Sparkline View

enum { kSparkCapacity = 36 };

@interface ShimPerfSparklineView : UIView {
    double _samples[kSparkCapacity];
    int _count;
    int _head;
}
@property (nonatomic, strong) CAShapeLayer *refLayer;
@property (nonatomic, strong) CAShapeLayer *fillLayer;
@property (nonatomic, strong) CAShapeLayer *lineLayer;
@end

@implementation ShimPerfSparklineView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
        self.layer.cornerRadius = 5;
        self.clipsToBounds = YES;

        _refLayer = [CAShapeLayer layer];
        _refLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
        _refLayer.lineWidth = 0.75;
        _refLayer.lineDashPattern = @[@3, @3];
        [self.layer addSublayer:_refLayer];

        _fillLayer = [CAShapeLayer layer];
        _fillLayer.strokeColor = nil;
        [self.layer addSublayer:_fillLayer];

        _lineLayer = [CAShapeLayer layer];
        _lineLayer.fillColor = nil;
        _lineLayer.lineWidth = 1.6;
        _lineLayer.lineJoin = kCALineJoinRound;
        _lineLayer.lineCap = kCALineCapRound;
        [self.layer addSublayer:_lineLayer];
    }
    return self;
}

- (void)pushSample:(double)fps tint:(UIColor *)tint {
    if (fps < 0) fps = 0;
    if (fps > 140) fps = 140;
    _samples[_head] = fps;
    _head = (_head + 1) % kSparkCapacity;
    if (_count < kSparkCapacity) _count++;

    _lineLayer.strokeColor = tint.CGColor;
    _fillLayer.fillColor = [tint colorWithAlphaComponent:0.20].CGColor;
    [self redrawPaths];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _refLayer.frame = self.bounds;
    _fillLayer.frame = self.bounds;
    _lineLayer.frame = self.bounds;
    [self redrawPaths];
}

- (void)redrawPaths {
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    if (w < 8 || h < 8) return;

    double peak = 60.0;
    for (int i = 0; i < _count; i++) {
        int idx = (_head - _count + i + kSparkCapacity) % kSparkCapacity;
        if (_samples[idx] > peak) peak = _samples[idx];
    }
    double maxVal = (peak > 68.0) ? 125.0 : 65.0;

    // 60 FPS dashed reference hairline
    CGFloat y60 = h - (CGFloat)(MIN(1.0, 60.0 / maxVal)) * (h - 4.0) - 2.0;
    UIBezierPath *ref = [UIBezierPath bezierPath];
    [ref moveToPoint:CGPointMake(0, y60)];
    [ref addLineToPoint:CGPointMake(w, y60)];
    _refLayer.path = ref.CGPath;

    if (_count < 2) {
        _lineLayer.path = nil;
        _fillLayer.path = nil;
        return;
    }

    UIBezierPath *line = [UIBezierPath bezierPath];
    UIBezierPath *fill = [UIBezierPath bezierPath];
    CGFloat stepX = w / (CGFloat)(kSparkCapacity - 1);
    CGFloat startX = w - (CGFloat)(_count - 1) * stepX;

    for (int i = 0; i < _count; i++) {
        int idx = (_head - _count + i + kSparkCapacity) % kSparkCapacity;
        double norm = MIN(1.0, MAX(0.0, _samples[idx] / maxVal));
        CGFloat x = startX + (CGFloat)i * stepX;
        CGFloat y = h - (CGFloat)norm * (h - 4.0) - 2.0;
        if (i == 0) {
            [line moveToPoint:CGPointMake(x, y)];
            [fill moveToPoint:CGPointMake(x, h)];
            [fill addLineToPoint:CGPointMake(x, y)];
        } else {
            [line addLineToPoint:CGPointMake(x, y)];
            [fill addLineToPoint:CGPointMake(x, y)];
        }
        if (i == _count - 1) {
            [fill addLineToPoint:CGPointMake(x, h)];
            [fill closePath];
        }
    }
    _lineLayer.path = line.CGPath;
    _fillLayer.path = fill.CGPath;
}

@end

// MARK: HUD Card

@interface ShimPerfHUDView : UIView
@property (nonatomic, strong) UILabel *fpsLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UILabel *thermalBadge;
@property (nonatomic, strong) ShimPerfSparklineView *sparkline;
@property (nonatomic, strong) UILabel *cpuMemLabel;
@property (nonatomic, strong) UIView *memTrack;
@property (nonatomic, strong) UIView *memFill;
@property (nonatomic, strong) NSLayoutConstraint *memFillWidth;
@property (nonatomic, strong) UILabel *gfxLabel;
@property (nonatomic, strong) NSLayoutConstraint *leadingConstraint;
@property (nonatomic, strong) NSLayoutConstraint *topConstraint;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic) CGPoint panStartOffset;
@end

@implementation ShimPerfHUDView

+ (instancetype)shared {
    static ShimPerfHUDView *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [[ShimPerfHUDView alloc] initWithFrame:CGRectZero]; });
    return inst;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.translatesAutoresizingMaskIntoConstraints = NO;
        self.clipsToBounds = YES;
        self.layer.cornerRadius = 14;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.layer.borderWidth = 0.5;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.20].CGColor;

        self.backgroundColor = [UIColor colorWithRed:0.05 green:0.07 blue:0.11 alpha:(UIAccessibilityIsReduceTransparencyEnabled() ? 0.94 : 0.76)];

        _fpsLabel = [UILabel new];
        _fpsLabel.font = [UIFont monospacedDigitSystemFontOfSize:17 weight:UIFontWeightBold];
        _fpsLabel.textColor = [UIColor colorWithRed:0.35 green:0.92 blue:0.55 alpha:1.0];
        _fpsLabel.text = @"-- FPS";

        _detailLabel = [UILabel new];
        _detailLabel.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightMedium];
        _detailLabel.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
        _detailLabel.text = @"-- ms";

        _thermalBadge = [UILabel new];
        _thermalBadge.font = [UIFont systemFontOfSize:10 weight:UIFontWeightSemibold];
        _thermalBadge.textAlignment = NSTextAlignmentCenter;
        _thermalBadge.layer.cornerRadius = 5;
        _thermalBadge.layer.masksToBounds = YES;
        _thermalBadge.text = ShimHUDLoc(@" 正常 ", @" OK ");
        [_thermalBadge setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

        UIView *topSpacer = [UIView new];
        UIStackView *topRow = [[UIStackView alloc] initWithArrangedSubviews:@[_fpsLabel, _detailLabel, topSpacer, _thermalBadge]];
        topRow.axis = UILayoutConstraintAxisHorizontal;
        topRow.alignment = UIStackViewAlignmentCenter;
        topRow.spacing = 6;

        _sparkline = [[ShimPerfSparklineView alloc] initWithFrame:CGRectZero];
        [_sparkline.heightAnchor constraintEqualToConstant:26].active = YES;

        _cpuMemLabel = [UILabel new];
        _cpuMemLabel.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightRegular];
        _cpuMemLabel.textColor = [UIColor colorWithWhite:0.90 alpha:1.0];
        _cpuMemLabel.text = @"CPU --%  RAM --/--M";

        _memTrack = [UIView new];
        _memTrack.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
        _memTrack.layer.cornerRadius = 2;
        _memTrack.clipsToBounds = YES;
        [_memTrack.heightAnchor constraintEqualToConstant:4].active = YES;

        _memFill = [UIView new];
        _memFill.translatesAutoresizingMaskIntoConstraints = NO;
        _memFill.backgroundColor = [UIColor systemTealColor];
        [_memTrack addSubview:_memFill];
        _memFillWidth = [_memFill.widthAnchor constraintEqualToConstant:0];
        [NSLayoutConstraint activateConstraints:@[
            [_memFill.leadingAnchor constraintEqualToAnchor:_memTrack.leadingAnchor],
            [_memFill.topAnchor constraintEqualToAnchor:_memTrack.topAnchor],
            [_memFill.bottomAnchor constraintEqualToAnchor:_memTrack.bottomAnchor],
            _memFillWidth,
        ]];

        _gfxLabel = [UILabel new];
        _gfxLabel.font = [UIFont monospacedDigitSystemFontOfSize:10 weight:UIFontWeightRegular];
        _gfxLabel.textColor = [UIColor colorWithRed:0.56 green:0.86 blue:0.96 alpha:1.0];
        _gfxLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        _gfxLabel.text = ShimHUDLoc(@"原生输出 · 超分/插帧关闭", @"Native · Upscale/FG Off");

        UIStackView *col = [[UIStackView alloc] initWithArrangedSubviews:@[
            topRow, _sparkline, _cpuMemLabel, _memTrack, _gfxLabel
        ]];
        col.axis = UILayoutConstraintAxisVertical;
        col.spacing = 5;
        col.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:col];

        [NSLayoutConstraint activateConstraints:@[
            [self.widthAnchor constraintEqualToConstant:240],
            [col.topAnchor constraintEqualToAnchor:self.topAnchor constant:8],
            [col.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-8],
            [col.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:10],
            [col.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-10],
            [_thermalBadge.heightAnchor constraintEqualToConstant:17],
            [_thermalBadge.widthAnchor constraintGreaterThanOrEqualToConstant:38],
        ]];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        [self addGestureRecognizer:pan];
    }
    return self;
}

- (void)handlePan:(UIPanGestureRecognizer *)g {
    if (!self.superview || !self.leadingConstraint || !self.topConstraint) return;
    CGRect safe = self.superview.safeAreaLayoutGuide.layoutFrame;
    CGFloat minX = 10.0, minY = 8.0;
    CGFloat maxX = MAX(12.0, safe.size.width - self.bounds.size.width - 10.0);
    CGFloat maxY = MAX(10.0, safe.size.height - self.bounds.size.height - 8.0);

    if (g.state == UIGestureRecognizerStateBegan) {
        self.panStartOffset = CGPointMake(self.leadingConstraint.constant, self.topConstraint.constant);
    } else if (g.state == UIGestureRecognizerStateChanged) {
        CGPoint t = [g translationInView:self.superview];
        self.leadingConstraint.constant = MIN(maxX, MAX(minX, self.panStartOffset.x + t.x));
        self.topConstraint.constant = MIN(maxY, MAX(minY, self.panStartOffset.y + t.y));
    } else if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        // Project momentum (d = 0.996 -> factor ~0.25) and snap cleanly to nearest safe corner.
        CGPoint vel = [g velocityInView:self.superview];
        CGFloat decel = 0.996;
        CGFloat factor = (decel / (1.0 - decel)) / 1000.0;
        CGFloat projX = self.leadingConstraint.constant + vel.x * factor;
        CGFloat projY = self.topConstraint.constant + vel.y * factor;
        CGFloat snapX = (fabs(projX - minX) <= fabs(projX - maxX)) ? minX : maxX;
        CGFloat snapY = (fabs(projY - minY) <= fabs(projY - maxY)) ? minY : maxY;
        self.leadingConstraint.constant = snapX;
        self.topConstraint.constant = snapY;

        if (UIAccessibilityIsReduceMotionEnabled()) {
            [UIView animateWithDuration:0.15 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
                [self.superview layoutIfNeeded];
            } completion:nil];
        } else {
            [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.88 initialSpringVelocity:0
                                options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                             animations:^{
                [self.superview layoutIfNeeded];
            } completion:nil];
        }
    }
}

static inline BOOL ShimPerfHUDIsUnifiedHosted(void) {
    const char *uh = getenv("MACHBOX_UNIFIED_HUD");
    if (uh && uh[0] && strcmp(uh, "0") == 0) {
        return NO;
    }
    return YES;
}

- (void)attachToContainer:(UIView *)container {
    if (!container) return;
    if (ShimPerfHUDIsUnifiedHosted()) {
        [self removeFromSuperview];
        self.hidden = YES;
        [self.timer invalidate];
        self.timer = nil;
        return;
    }
    if (self.superview != container) {
        [self removeFromSuperview];
        [container addSubview:self];
        UILayoutGuide *safe = container.safeAreaLayoutGuide;
        self.leadingConstraint = [self.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12];
        self.topConstraint = [self.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8];
        [NSLayoutConstraint activateConstraints:@[self.leadingConstraint, self.topConstraint]];
    } else {
        [container bringSubviewToFront:self];
    }
    [self syncVisibilityAndTimer];
}

- (void)syncVisibilityAndTimer {
    if (ShimPerfHUDIsUnifiedHosted()) {
        [self removeFromSuperview];
        self.hidden = YES;
        [self.timer invalidate];
        self.timer = nil;
        return;
    }
    BOOL on = ShimPerfHUDIsEnabled();
    self.hidden = !on;
    if (on && self.superview) {
        if (!self.timer) {
            __weak typeof(self) weakSelf = self;
            self.timer = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(__unused NSTimer *t) {
                [weakSelf refreshNow];
            }];
            [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
        }
        [self refreshNow];
    } else {
        [self.timer invalidate];
        self.timer = nil;
    }
}

- (void)refreshNow {
    if (self.hidden) return;
    ShimStatsSnapshot snap = {0};
    if (ShimGetStatsSnapshot) ShimGetStatsSnapshot(&snap);

    ShimEnhancerMetrics em = {0};
    if (ShimGetEnhancerMetrics) ShimGetEnhancerMetrics(&em);

    BOOL enhanceOrCap = (em.upscaleMode != 0 || em.frameGenMode != 0 || em.frameCap > 0 || em.autoHdrState == 1);
    BOOL fgShowing2x = (em.midActive && em.renderFps > 1.0 && em.outFps > em.renderFps + 1.5);
    double dispFps = (enhanceOrCap && em.outFps > 0.5) ? em.outFps : snap.fps;
    double dispMs = (dispFps > 0.1) ? (1000.0 / dispFps) : snap.frameMs;

    UIColor *fpsColor = [UIColor colorWithRed:0.35 green:0.92 blue:0.55 alpha:1.0];
    if (dispFps < 30.0) {
        fpsColor = [UIColor colorWithRed:0.98 green:0.38 blue:0.38 alpha:1.0];
    } else if (dispFps < 55.0) {
        fpsColor = [UIColor colorWithRed:0.98 green:0.78 blue:0.28 alpha:1.0];
    }

    self.fpsLabel.textColor = fpsColor;
    self.fpsLabel.text = [NSString stringWithFormat:@"%.0f FPS", dispFps];
    if (fgShowing2x) {
        self.detailLabel.text = [NSString stringWithFormat:@"%.0f→%.0f 2×", em.renderFps, em.outFps];
    } else if (dispMs > 0.1) {
        self.detailLabel.text = [NSString stringWithFormat:@"%.1f ms", dispMs];
    } else {
        self.detailLabel.text = @"-- ms";
    }

    [self.sparkline pushSample:dispFps tint:fpsColor];

    // Thermal badge
    NSString *thText = ShimHUDLoc(@"正常", @"OK");
    UIColor *thBg = [UIColor colorWithRed:0.16 green:0.58 blue:0.34 alpha:0.85];
    if (snap.thermalState == 1) {
        thText = ShimHUDLoc(@"温热", @"Warm");
        thBg = [UIColor colorWithRed:0.76 green:0.58 blue:0.14 alpha:0.88];
    } else if (snap.thermalState == 2) {
        thText = ShimHUDLoc(@"较热", @"Hot");
        thBg = [UIColor colorWithRed:0.84 green:0.42 blue:0.12 alpha:0.90];
    } else if (snap.thermalState >= 3) {
        thText = ShimHUDLoc(@"过热", @"Crit");
        thBg = [UIColor colorWithRed:0.82 green:0.20 blue:0.22 alpha:0.92];
    }
    self.thermalBadge.text = [NSString stringWithFormat:@" %@ ", thText];
    self.thermalBadge.backgroundColor = thBg;
    self.thermalBadge.textColor = UIColor.whiteColor;

    // CPU + RAM footprint
    double limit = snap.limitMB > 1.0 ? snap.limitMB : (snap.memMB + snap.availMB);
    self.cpuMemLabel.text = [NSString stringWithFormat:@"CPU %.0f%%·%dT   RAM %.0f/%.0fM",
                             MAX(0.0, snap.cpuPercent), snap.threads,
                             MAX(0.0, snap.memMB), MAX(0.0, limit)];
    double ratio = (limit > 1.0) ? MIN(1.0, MAX(0.0, snap.memMB / limit)) : 0.0;
    CGFloat trackW = self.memTrack.bounds.size.width > 10.0 ? self.memTrack.bounds.size.width : 220.0;
    self.memFillWidth.constant = trackW * (CGFloat)ratio;
    self.memFill.backgroundColor = (ratio > 0.85) ? [UIColor systemRedColor]
                                 : (ratio > 0.70) ? [UIColor systemOrangeColor]
                                                  : [UIColor systemTealColor];

    // Graphics pipeline line
    BOOL active = (em.upscaleMode != 0 || em.frameGenMode != 0 || em.sharpnessMode == 2 || em.nativeTemporalActive != 0);
    NSString *capPart = (em.frameCap > 0) ? [NSString stringWithFormat:ShimHUDLoc(@" · 锁%d", @" · Cap %d"), em.frameCap] : @"";
    NSString *hdrAlgo = (em.autoHdrMode == 1) ? @"NHDR" : (em.autoHdrMode == 2 ? @"Pumbo" : (em.autoHdrMode == 3 ? @"BT2446A" : @"HDR"));
    NSString *hdrPart = @"";
    if (em.autoHdrState == 1) {
        hdrPart = [NSString stringWithFormat:@" · %@ %.1f×", hdrAlgo, em.effectiveHeadroom];
    } else if (em.autoHdrState == 2) {
        hdrPart = ShimHUDLoc(@" · 原生HDR", @" · Native HDR");
    }
    if (!active) {
        self.gfxLabel.text = [NSString stringWithFormat:@"%@%@%@%@",
                              ShimHUDLoc(@"原生输出", @"Native"),
                              capPart,
                              hdrPart,
                              (capPart.length || hdrPart.length) ? @"" : ShimHUDLoc(@" · 超分/插帧关闭", @" · Upscale/FG Off")];
        self.gfxLabel.textColor = (em.frameCap > 0 || em.autoHdrState == 1 || em.autoHdrState == 2)
            ? [UIColor colorWithRed:0.56 green:0.86 blue:0.96 alpha:1.0]
            : [UIColor colorWithWhite:0.70 alpha:1.0];
    } else {
        NSString *scName = em.nativeTemporalActive ? ShimHUDLoc(@"MFX-T透传", @"MFX-T Pass")
            : (em.scalerKind == 3 ? @"MetalFX+RCAS"
            : (em.scalerKind == 4 ? @"Compute+RCAS"
            : (em.scalerKind == 5 ? @"RCAS"
            : (em.scalerKind == 1 ? @"MetalFX"
            : (em.scalerKind == 2 ? @"Compute" : ShimHUDLoc(@"原生", @"Native"))))));
        NSString *resPart = (em.inW > 0 && em.outW > 0 && (em.inW != em.outW || em.inH != em.outH))
            ? [NSString stringWithFormat:@"%@ %ux%u→%ux%u", scName, em.inW, em.inH, em.outW, em.outH]
            : (em.outW > 0 ? [NSString stringWithFormat:@"%@ %ux%u", scName, em.outW, em.outH] : scName);
        NSString *fgPart = (em.frameGenMode == 0) ? ShimHUDLoc(@"插帧关", @"FG Off")
            : (em.midActive ? ShimHUDLoc(@"2× 运行", @"2× Active") : ShimHUDLoc(@"2× 待机", @"2× Ready"));
        self.gfxLabel.text = [NSString stringWithFormat:@"%@%@%@ · %@", resPart, capPart, hdrPart, fgPart];
        self.gfxLabel.textColor = [UIColor colorWithRed:0.56 green:0.86 blue:0.96 alpha:1.0];
    }
}

@end

// MARK: Non-Intrusive Top-Center FPS Boost Toast

@interface ShimFpsAdviceToastView : UIView
@property (nonatomic, weak) UIView *containerView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIButton *primaryBtn;
@property (nonatomic, strong) UIButton *secondaryBtn;
@property (nonatomic, strong) UIButton *closeBtn;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic) NSInteger primaryCap;
@property (nonatomic) NSInteger secondaryCap;
@property (nonatomic) NSUInteger showToken;
+ (instancetype)shared;
- (void)attachToContainer:(UIView *)container;
@end

@implementation ShimFpsAdviceToastView

+ (instancetype)shared {
    static ShimFpsAdviceToastView *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [ShimFpsAdviceToastView new]; });
    return inst;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.translatesAutoresizingMaskIntoConstraints = NO;
        self.userInteractionEnabled = YES;
        self.backgroundColor = [UIColor colorWithRed:0.06 green:0.09 blue:0.12 alpha:0.90];
        self.layer.cornerRadius = 18.0;
        self.layer.borderWidth = 1.0;
        self.layer.borderColor = [UIColor colorWithRed:0.28 green:0.86 blue:0.78 alpha:0.42].CGColor;
        self.hidden = YES;
        self.alpha = 0.0;

        _titleLabel = [UILabel new];
        _titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
        _titleLabel.textColor = [UIColor colorWithWhite:0.95 alpha:1.0];
        _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;

        _primaryBtn = [self makeChipButtonWithBg:[UIColor colorWithRed:0.22 green:0.84 blue:0.75 alpha:0.95]
                                              fg:[UIColor colorWithWhite:0.06 alpha:1.0]];
        [_primaryBtn addTarget:self action:@selector(primaryTapped) forControlEvents:UIControlEventTouchUpInside];

        _secondaryBtn = [self makeChipButtonWithBg:[UIColor colorWithWhite:1.0 alpha:0.14]
                                                fg:UIColor.whiteColor];
        [_secondaryBtn addTarget:self action:@selector(secondaryTapped) forControlEvents:UIControlEventTouchUpInside];

        _closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        UIButtonConfiguration *closeCfg = [UIButtonConfiguration plainButtonConfiguration];
        closeCfg.title = @"✕";
        closeCfg.baseForegroundColor = [UIColor colorWithWhite:0.65 alpha:1.0];
        closeCfg.contentInsets = NSDirectionalEdgeInsetsMake(4.0, 6.0, 4.0, 6.0);
        closeCfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *inAttrs) {
            NSMutableDictionary *m = [inAttrs mutableCopy];
            m[NSFontAttributeName] = [UIFont systemFontOfSize:12.0 weight:UIFontWeightBold];
            return m;
        };
        _closeBtn.configuration = closeCfg;
        [_closeBtn addTarget:self action:@selector(dismissTapped) forControlEvents:UIControlEventTouchUpInside];

        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _primaryBtn, _secondaryBtn, _closeBtn]];
        row.translatesAutoresizingMaskIntoConstraints = NO;
        row.axis = UILayoutConstraintAxisHorizontal;
        row.alignment = UIStackViewAlignmentCenter;
        row.spacing = 6.0;
        [self addSubview:row];

        [NSLayoutConstraint activateConstraints:@[
            [row.topAnchor constraintEqualToAnchor:self.topAnchor constant:7.0],
            [row.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-7.0],
            [row.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:12.0],
            [row.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-8.0],
            [self.heightAnchor constraintGreaterThanOrEqualToConstant:36.0],
        ]];
    }
    return self;
}

- (UIButton *)makeChipButtonWithBg:(UIColor *)bg fg:(UIColor *)fg {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.backgroundColor = bg;
    b.layer.cornerRadius = 11.0;
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.baseForegroundColor = fg;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(4.0, 9.0, 4.0, 9.0);
    cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *inAttrs) {
        NSMutableDictionary *m = [inAttrs mutableCopy];
        m[NSFontAttributeName] = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightBold];
        return m;
    };
    b.configuration = cfg;
    [b setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    return b;
}

- (void)setChipButton:(UIButton *)btn title:(NSString *)title {
    UIButtonConfiguration *cfg = [btn.configuration copy] ?: [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = title;
    btn.configuration = cfg;
}

- (void)mountIntoContainerIfNeeded:(UIView *)container {
    if (!container) return;
    if (self.superview != container) {
        [self removeFromSuperview];
        [container addSubview:self];
        UILayoutGuide *safe = container.safeAreaLayoutGuide;
        [NSLayoutConstraint activateConstraints:@[
            [self.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
            [self.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8.0],
            [self.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-24.0],
        ]];
    } else {
        [container bringSubviewToFront:self];
    }
}

- (void)attachToContainer:(UIView *)container {
    if (!container) return;
    self.containerView = container;
    if (!self.hidden) {
        [self mountIntoContainerIfNeeded:container];
    }
    if (!self.pollTimer) {
        __weak typeof(self) weakSelf = self;
        self.pollTimer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(__unused NSTimer *t) {
            [weakSelf pollAdvisor];
        }];
        [NSRunLoop.mainRunLoop addTimer:self.pollTimer forMode:NSRunLoopCommonModes];
    }
}

- (void)pollAdvisor {
    if (!ShimEnhancerPollFpsUpgradeSuggestion) return;
    int pri = 0, sec = 0;
    double gpuMs = 0.0;
    char hintBuf[96] = "";
    if (ShimEnhancerPollFpsUpgradeSuggestion(&pri, &sec, &gpuMs, hintBuf, sizeof(hintBuf)) == 1 && pri > 0) {
        NSString *hint = hintBuf[0] ? [NSString stringWithUTF8String:hintBuf] : @"";
        [self presentWithPrimaryCap:pri secondaryCap:sec hint:hint];
    }
}

- (void)presentWithPrimaryCap:(int)pri secondaryCap:(int)sec hint:(NSString *)hint {
    if (self.containerView) {
        [self mountIntoContainerIfNeeded:self.containerView];
    }
    self.primaryCap = pri;
    self.secondaryCap = sec;
    self.primaryBtn.hidden = NO;
    [self setChipButton:self.primaryBtn title:[NSString stringWithFormat:@"%d FPS", pri]];
    if (sec > 0) {
        self.secondaryBtn.hidden = NO;
        [self setChipButton:self.secondaryBtn title:[NSString stringWithFormat:@"%d FPS", sec]];
    } else {
        self.secondaryBtn.hidden = YES;
    }
    self.closeBtn.hidden = NO;
    if (hint.length > 0) {
        self.titleLabel.text = [NSString stringWithFormat:ShimHUDLoc(@"负载宽松 (%@) · 建议升档", @"Headroom OK (%@) · Boost?"), hint];
    } else {
        self.titleLabel.text = ShimHUDLoc(@"负载宽松 · 可升更高帧率", @"Headroom OK · Higher FPS Ready");
    }

    NSUInteger tok = ++self.showToken;
    self.hidden = NO;
    self.alpha = 0.0;
    if (!UIAccessibilityIsReduceMotionEnabled()) {
        self.transform = CGAffineTransformMakeTranslation(0.0, -10.0);
    }
    [UIView animateWithDuration:(UIAccessibilityIsReduceMotionEnabled() ? 0.15 : 0.25)
                          delay:0.0
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionCurveEaseOut
                     animations:^{
        self.alpha = 1.0;
        self.transform = CGAffineTransformIdentity;
    } completion:nil];

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (weakSelf && weakSelf.showToken == tok && !weakSelf.hidden) {
            [weakSelf hideAnimated];
        }
    });
}

- (void)applyCapAndConfirm:(int)cap {
    if (cap <= 0) return;
    if (ShimEnhancerSetGameFrameCap) ShimEnhancerSetGameFrameCap(cap);
    NSUInteger tok = ++self.showToken;
    self.primaryBtn.hidden = YES;
    self.secondaryBtn.hidden = YES;
    self.closeBtn.hidden = YES;
    self.titleLabel.text = [NSString stringWithFormat:ShimHUDLoc(@"已切换至 %d FPS（可在控制中心随时改回）", @"Switched to %d FPS (change anytime in Control Center)"), cap];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (weakSelf && weakSelf.showToken == tok) {
            [weakSelf hideAnimated];
        }
    });
}

- (void)primaryTapped { [self applyCapAndConfirm:(int)self.primaryCap]; }
- (void)secondaryTapped { [self applyCapAndConfirm:(int)self.secondaryCap]; }

- (void)dismissTapped {
    ++self.showToken;
    if (ShimEnhancerDismissFpsSuggestion) ShimEnhancerDismissFpsSuggestion();
    [self hideAnimated];
}

- (void)hideAnimated {
    if (self.hidden) return;
    NSUInteger tok = self.showToken;
    [UIView animateWithDuration:0.18 delay:0.0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.alpha = 0.0;
    } completion:^(__unused BOOL finished) {
        if (self.showToken == tok) {
            self.hidden = YES;
            self.transform = CGAffineTransformIdentity;
            [self removeFromSuperview];
        }
    }];
}

@end

__attribute__((visibility("default")))
void ShimPerfHUDSetEnabled(BOOL enabled) {
    unsetenv("SHIM_PERF_HUD");
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setBool:enabled forKey:kShimPerfHUDKey];
    [ud synchronize];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[ShimPerfHUDView shared] syncVisibilityAndTimer];
        [NSNotificationCenter.defaultCenter postNotificationName:kShimPerfHUDChangedNotification object:nil];
    });
}

__attribute__((visibility("default")))
void ShimPerfHUDToggle(void) {
    ShimPerfHUDSetEnabled(!ShimPerfHUDIsEnabled());
}

__attribute__((visibility("default")))
void ShimPerfHUDAttachToContainer(UIView *container) {
    if (!container) return;
    if (ShimPerfHUDIsUnifiedHosted()) {
        return;
    }
    [[ShimPerfHUDView shared] attachToContainer:container];
    [[ShimFpsAdviceToastView shared] attachToContainer:container];
    NSLog(@"SHIM PERFHUD attached (enabled=%d)", ShimPerfHUDIsEnabled() ? 1 : 0);
}
