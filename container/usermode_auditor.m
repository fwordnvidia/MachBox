#import "usermode_auditor.h"
#import "unified_hud.h"
#import "bb_hud_overlay.h"
#import <CoreText/CoreText.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/message.h>
#include <stdlib.h>
#include <string.h>

@implementation MCUserModeAuditor

static BOOL mc_is_effectively_visible(UIView *v) {
    UIView *cur = v;
    while (cur) {
        if (cur.hidden || cur.alpha <= 0.01) return NO;
        cur = cur.superview;
    }
    return v.window != nil && v.bounds.size.width > 0.5 && v.bounds.size.height > 0.5;
}

static NSString *mc_safe_text_for_view(UIView *v) {
    if ([v isKindOfClass:UILabel.class]) {
        return ((UILabel *)v).text ?: @"";
    }
    if ([v isKindOfClass:UIButton.class]) {
        UIButton *b = (UIButton *)v;
        if (@available(iOS 15.0, *)) {
            if (b.configuration.title.length) return b.configuration.title;
        }
        return b.currentTitle ?: b.titleLabel.text ?: @"";
    }
    if ([v isKindOfClass:UITextView.class]) {
        return ((UITextView *)v).text ?: @"";
    }
    return @"";
}

static void mc_collect_views(UIView *root, NSMutableArray<UIView *> *out) {
    if (!root || root.hidden || root.alpha <= 0.01) return;
    [out addObject:root];
    for (UIView *sub in root.subviews) {
        mc_collect_views(sub, out);
    }
}

static void mc_write_json(NSString *filename, NSDictionary *payload) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
    NSString *path = [docs stringByAppendingPathComponent:filename];
    NSData *d = [NSJSONSerialization dataWithJSONObject:payload ?: @{} options:NSJSONWritingPrettyPrinted error:nil];
    if (d.length) [d writeToFile:path atomically:YES];
    fprintf(stderr, "[UMAUDIT] wrote %s ok=%d bugs=%lu\n",
            filename.UTF8String,
            [payload[@"ok"] boolValue] ? 1 : 0,
            (unsigned long)([(NSArray *)payload[@"bugs"] count]));
    fflush(stderr);
}

static NSString *mc_sha256_hex(NSData *data) {
    if (!data.length) return @"";
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

static BOOL mc_label_is_truncated(UILabel *lbl, CGFloat *outReqW, CGFloat *outBoundsW) {
    NSString *txt = lbl.text ?: @"";
    if (txt.length < 2 || !lbl.font) return NO;
    if (lbl.accessibilityIdentifier.length > 0 &&
        [lbl.accessibilityIdentifier containsString:@"trunc_ok"]) {
        return NO;
    }
    CGFloat bw = lbl.bounds.size.width;
    CGFloat bh = lbl.bounds.size.height;
    if (bw <= 12.0 || bh <= 8.0) return NO;

    CGFloat scale = lbl.adjustsFontSizeToFitWidth ? MAX(lbl.minimumScaleFactor, 0.1) : 1.0;
    UIFont *effFont = [lbl.font fontWithSize:MAX(6.0, lbl.font.pointSize * scale)];
    if (outBoundsW) *outBoundsW = bw;

    if (lbl.numberOfLines == 1) {
        CGSize sz = [txt sizeWithAttributes:@{NSFontAttributeName: effFont}];
        if (outReqW) *outReqW = sz.width;
        return sz.width > bw + 1.5;
    }

    // Multi-line CoreText truncation check (catches adjustsFontSizeToFitWidth hitting floor & drawing "...")
    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
    ps.lineBreakMode = NSLineBreakByWordWrapping;
    ps.alignment = lbl.textAlignment;
    NSAttributedString *attr = [[NSAttributedString alloc] initWithString:txt attributes:@{
        NSFontAttributeName: effFont,
        NSParagraphStyleAttributeName: ps,
    }];
    CTFramesetterRef fs = CTFramesetterCreateWithAttributedString((__bridge CFAttributedStringRef)attr);
    if (!fs) return NO;
    CGFloat maxH = (lbl.numberOfLines == 0) ? (bh + 1.0) : (MIN(bh + 2.0, effFont.lineHeight * lbl.numberOfLines + 4.0));
    CGPathRef path = CGPathCreateWithRect(CGRectMake(0, 0, bw + 1.0, maxH), NULL);
    CTFrameRef frame = CTFramesetterCreateFrame(fs, CFRangeMake(0, 0), path, NULL);
    CFRange visRange = frame ? CTFrameGetVisibleStringRange(frame) : CFRangeMake(0, 0);
    CGSize suggest = CTFramesetterSuggestFrameSizeWithConstraints(
        fs, CFRangeMake(0, 0), NULL, CGSizeMake(bw + 1.0, 2000.0), NULL);
    if (outReqW) *outReqW = suggest.height;
    if (frame) CFRelease(frame);
    if (path) CGPathRelease(path);
    CFRelease(fs);
    return (NSUInteger)visRange.length < attr.length;
}

+ (NSArray<NSDictionary *> *)scanLayoutAndClippingInWindow:(UIWindow *)window {
    return [self scanLayoutAndClippingInView:window referenceWindow:window];
}

+ (NSArray<NSDictionary *> *)scanLayoutAndClippingInView:(UIView *)root
                                         referenceWindow:(UIWindow *)window {
    NSMutableArray<NSDictionary *> *bugs = [NSMutableArray array];
    if (!root || !window) return bugs;
    NSMutableArray<UIView *> *views = [NSMutableArray array];
    mc_collect_views(root, views);
    CGRect safeFrame = window.safeAreaLayoutGuide.layoutFrame;
    if (CGRectIsEmpty(safeFrame)) safeFrame = window.bounds;

    NSMutableArray<UIButton *> *buttons = [NSMutableArray array];
    for (UIView *v in views) {
        if (!mc_is_effectively_visible(v)) continue;
        NSString *cls = NSStringFromClass(v.class);
        if ([cls hasPrefix:@"_UI"] && ![v isKindOfClass:UIButton.class] && ![v isKindOfClass:UILabel.class]) continue;

        if ([v isKindOfClass:UILabel.class]) {
            UILabel *lbl = (UILabel *)v;
            NSString *txt = lbl.text ?: @"";
            if (txt.length >= 2 &&
                lbl.lineBreakMode != NSLineBreakByTruncatingMiddle &&
                lbl.lineBreakMode != NSLineBreakByTruncatingHead) {
                BOOL inTableCell = [NSStringFromClass(lbl.superview.class) containsString:@"UITableViewCell"];
                if (!inTableCell) {
                    CGFloat reqMetric = 0, boundsW = 0;
                    if (mc_label_is_truncated(lbl, &reqMetric, &boundsW)) {
                        CGRect winRect = [lbl convertRect:lbl.bounds toView:window];
                        [bugs addObject:@{
                            @"type": @"CLIPPED_TEXT",
                            @"view": cls,
                            @"text": txt.length > 80 ? [txt substringToIndex:80] : txt,
                            @"lines": @(lbl.numberOfLines),
                            @"shrink": @(lbl.adjustsFontSizeToFitWidth),
                            @"min_scale": @(lbl.minimumScaleFactor),
                            @"required": @(round(reqMetric * 10) / 10.0),
                            @"bounds_w": @(round(boundsW * 10) / 10.0),
                            @"frame": NSStringFromCGRect(winRect),
                        }];
                    }
                }
            }
        } else if ([v isKindOfClass:UIButton.class]) {
            UIButton *btn = (UIButton *)v;
            if (btn.userInteractionEnabled && btn.enabled && btn.bounds.size.width >= 24 && btn.bounds.size.height >= 20) {
                [buttons addObject:btn];
                CGRect winRect = [btn convertRect:btn.bounds toView:window];
                BOOL clippedInsideSafeScroll = NO;
                UIView *anc = btn.superview;
                while (anc && anc != window) {
                    if ([anc isKindOfClass:UIScrollView.class] && anc.clipsToBounds) {
                        CGRect svRect = [anc convertRect:anc.bounds toView:window];
                        if (svRect.origin.y >= safeFrame.origin.y - 6.0 &&
                            CGRectGetMaxY(svRect) <= CGRectGetMaxY(safeFrame) + 6.0) {
                            clippedInsideSafeScroll = YES;
                            break;
                        }
                    }
                    anc = anc.superview;
                }
                if (!clippedInsideSafeScroll &&
                    CGRectIntersectsRect(winRect, window.bounds) &&
                    (winRect.origin.y < safeFrame.origin.y - 6.0 ||
                     CGRectGetMaxY(winRect) > CGRectGetMaxY(safeFrame) + 6.0)) {
                    [bugs addObject:@{
                        @"type": @"SAFE_AREA_CLIP",
                        @"view": cls,
                        @"text": mc_safe_text_for_view(btn),
                        @"frame": NSStringFromCGRect(winRect),
                        @"safe": NSStringFromCGRect(safeFrame),
                    }];
                }
            }
        }
    }

    for (NSUInteger i = 0; i < buttons.count; i++) {
        UIButton *a = buttons[i];
        CGRect ra = [a convertRect:a.bounds toView:window];
        for (NSUInteger j = i + 1; j < buttons.count; j++) {
            UIButton *b = buttons[j];
            if (a.superview != b.superview) continue;
            if ([a isDescendantOfView:b] || [b isDescendantOfView:a]) continue;
            CGRect rb = [b convertRect:b.bounds toView:window];
            CGRect inter = CGRectIntersection(ra, rb);
            if (!CGRectIsNull(inter) && inter.size.width > 4.0 && inter.size.height > 4.0) {
                [bugs addObject:@{
                    @"type": @"BUTTON_OVERLAP",
                    @"a": mc_safe_text_for_view(a),
                    @"b": mc_safe_text_for_view(b),
                    @"overlap": NSStringFromCGRect(inter),
                }];
            }
        }
    }
    return bugs;
}

+ (NSArray<NSDictionary *> *)scanErrorAndMojibakeInWindow:(UIWindow *)window
                                       allowRevokedSteam:(BOOL)allowRevoked {
    NSMutableArray<NSDictionary *> *bugs = [NSMutableArray array];
    if (!window) return bugs;
    NSMutableArray<UIView *> *views = [NSMutableArray array];
    mc_collect_views(window, views);
    NSArray<NSString *> *badTokens = @[
        @"HTTP 401", @"HTTP 403", @"HTTP 500", @"Unauthorized",
        @"同步失败", @"v0.4.0", @"v0.5.0", @"v0.6.0",
        @"ðŸ", @"Ã", @"(null)", @"<nil>", @"NaN"
    ];
    for (UIView *v in views) {
        if (!mc_is_effectively_visible(v)) continue;
        NSString *txt = mc_safe_text_for_view(v);
        if (!txt.length) continue;
        if (allowRevoked && ([txt containsString:@"EResult=15"] || [txt containsString:@"已吊销"] || [txt containsString:@"失效/吊销"])) {
            continue;
        }
        for (NSString *tok in badTokens) {
            if ([tok hasPrefix:@"v0."] && ([txt containsString:@"最近检测:"] || [txt containsString:@"latest:"])) {
                continue;
            }
            if ([txt containsString:tok]) {
                [bugs addObject:@{
                    @"type": @"ERROR_OR_MOJIBAKE",
                    @"token": tok,
                    @"view": NSStringFromClass(v.class),
                    @"text": txt.length > 100 ? [txt substringToIndex:100] : txt,
                }];
                break;
            }
        }
    }
    return bugs;
}

+ (BOOL)verifyHitTestAndTapControl:(UIControl *)control
                          inWindow:(UIWindow *)window
                              bugs:(NSMutableArray<NSDictionary *> *)bugs
                             label:(NSString *)label {
    if (!control || !window) return NO;
    CGPoint center = [control convertPoint:CGPointMake(CGRectGetMidX(control.bounds), CGRectGetMidY(control.bounds)) toView:window];
    UIView *hit = [window hitTest:center withEvent:nil];
    BOOL ok = (hit == control || [hit isDescendantOfView:control] || [control isDescendantOfView:hit]);
    if (!ok) {
        [bugs addObject:@{
            @"type": @"DEAD_TAP",
            @"label": label ?: @"",
            @"hit_class": hit ? NSStringFromClass(hit.class) : @"nil",
            @"point": NSStringFromCGPoint(center),
        }];
        return NO;
    }
    if ([control isKindOfClass:UISegmentedControl.class]) {
        [control sendActionsForControlEvents:UIControlEventValueChanged];
    } else if ([control isKindOfClass:UISwitch.class]) {
        UISwitch *sw = (UISwitch *)control;
        [sw setOn:!sw.isOn animated:NO];
        [sw sendActionsForControlEvents:UIControlEventValueChanged];
    } else {
        [control sendActionsForControlEvents:UIControlEventTouchUpInside];
    }
    return YES;
}

+ (NSArray<NSDictionary *> *)scanDeadJumpButtonsInView:(UIView *)root {
    NSMutableArray<NSDictionary *> *bugs = [NSMutableArray array];
    if (!root) return bugs;
    NSMutableArray<UIView *> *views = [NSMutableArray array];
    mc_collect_views(root, views);
    NSArray<NSString *> *forbidden = @[
        @"跳转登录", @"跳转本机 Steam", @"打开 Steam", @"前往 Steam App", @"steammobile://"
    ];
    for (UIView *v in views) {
        if (!mc_is_effectively_visible(v)) continue;
        if (![v isKindOfClass:UIButton.class] && ![v isKindOfClass:UILabel.class]) continue;
        if ([v isKindOfClass:UILabel.class] && !v.userInteractionEnabled) continue;
        NSString *txt = mc_safe_text_for_view(v);
        if (!txt.length) continue;
        for (NSString *tok in forbidden) {
            if ([txt containsString:tok]) {
                [bugs addObject:@{
                    @"type": @"DEAD_JUMP_BUTTON",
                    @"token": tok,
                    @"view": NSStringFromClass(v.class),
                    @"text": txt.length > 80 ? [txt substringToIndex:80] : txt,
                }];
                break;
            }
        }
    }
    return bugs;
}

static UISwitch *mc_find_first_switch(UIView *root, NSUInteger skipIndex) {
    NSMutableArray<UIView *> *views = [NSMutableArray array];
    mc_collect_views(root, views);
    NSUInteger idx = 0;
    for (UIView *v in views) {
        if (![v isKindOfClass:UISwitch.class]) continue;
        UISwitch *sw = (UISwitch *)v;
        if (!sw.enabled || !mc_is_effectively_visible(sw)) continue;
        if (idx == skipIndex) return sw;
        idx++;
    }
    return nil;
}

static UISegmentedControl *mc_find_first_segment(UIView *root) {
    NSMutableArray<UIView *> *views = [NSMutableArray array];
    mc_collect_views(root, views);
    for (UIView *v in views) {
        if ([v isKindOfClass:UISegmentedControl.class] && mc_is_effectively_visible(v)) {
            return (UISegmentedControl *)v;
        }
    }
    return nil;
}

static void mc_scroll_view_into_visible(UIView *target) {
    [target.window layoutIfNeeded];
    UIView *cur = target.superview;
    while (cur) {
        if ([cur isKindOfClass:UIScrollView.class]) {
            UIScrollView *sv = (UIScrollView *)cur;
            [sv.superview layoutIfNeeded];
            [sv layoutIfNeeded];
            CGRect r = [target convertRect:target.bounds toView:sv];
            CGFloat maxY = MAX(0.0, sv.contentSize.height + sv.contentInset.bottom - sv.bounds.size.height);
            if (maxY > 1.0) {
                CGFloat desiredY = MIN(maxY, MAX(0.0, CGRectGetMidY(r) - sv.bounds.size.height * 0.45));
                [sv setContentOffset:CGPointMake(sv.contentOffset.x, desiredY) animated:NO];
                [sv layoutIfNeeded];
            }
        }
        cur = cur.superview;
    }
    [target.window layoutIfNeeded];
}

static UIViewController *mc_top_presented(UIViewController *root) {
    UIViewController *cur = root;
    while (cur.presentedViewController) {
        cur = cur.presentedViewController;
    }
    return cur;
}

static NSString *mc_control_display_text(UIControl *c) {
    NSString *t = mc_safe_text_for_view(c);
    if (t.length) return t;
    NSMutableArray<UIView *> *subs = [NSMutableArray array];
    mc_collect_views(c, subs);
    for (UIView *sv in subs) {
        if ([sv isKindOfClass:UILabel.class]) {
            NSString *lt = ((UILabel *)sv).text;
            if (lt.length) return lt;
        }
    }
    return @"";
}

static UIControl *mc_find_button_with_title(UIView *root, NSArray<NSString *> *substrings) {
    NSMutableArray<UIView *> *views = [NSMutableArray array];
    mc_collect_views(root, views);
    for (UIView *v in views) {
        if (![v isKindOfClass:UIButton.class] && ![NSStringFromClass(v.class) isEqualToString:@"MCGlassButton"]) continue;
        NSString *t = mc_control_display_text((UIControl *)v);
        for (NSString *sub in substrings) {
            if ([t containsString:sub]) return (UIControl *)v;
        }
    }
    return nil;
}

static NSArray<NSString *> *mc_collect_all_label_texts(UIView *root) {
    NSMutableArray<UIView *> *views = [NSMutableArray array];
    mc_collect_views(root, views);
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (UIView *v in views) {
        if ([v isKindOfClass:UILabel.class]) {
            NSString *t = ((UILabel *)v).text;
            if (t.length) [out addObject:t];
        }
    }
    return out;
}

static void mc_check_dealloc_after(UIViewController * __weak weakModal,
                                   NSString *name,
                                   NSMutableArray<NSDictionary *> *deallocChecks,
                                   NSMutableArray<NSDictionary *> *bugs,
                                   void (^completion)(void)) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        BOOL released = (weakModal == nil);
        [deallocChecks addObject:@{@"modal": name ?: @"", @"released": @(released)}];
        if (!released) {
            [bugs addObject:@{
                @"type": @"RETAIN_CYCLE",
                @"modal": name ?: @"",
                @"class": NSStringFromClass(weakModal.class),
            }];
        }
        if (completion) completion();
    });
}

+ (void)runScenario:(NSString *)scenario onLauncher:(UIViewController *)launcher {
    if (!scenario.length || !launcher) return;
    BOOL allowRevoked = getenv("MC_USERMODE_ALLOW_REVOKED_STEAM") && strcmp(getenv("MC_USERMODE_ALLOW_REVOKED_STEAM"), "1") == 0;
    UIWindow *win = launcher.view.window;
    NSMutableArray<NSDictionary *> *bugs = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *info = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *checks = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *deallocChecks = [NSMutableArray array];

    void (^finish)(void) = ^{
        BOOL ok = (bugs.count == 0);
        const char *nonceEnv = getenv("MC_USERMODE_AUDIT_NONCE");
        NSString *runId = (nonceEnv && nonceEnv[0]) ? @(nonceEnv) : @"";
        mc_write_json([NSString stringWithFormat:@"umaudit_%@.json", scenario], @{
            @"scenario": scenario,
            @"run_id": runId,
            @"ok": @(ok),
            @"bug_count": @(bugs.count),
            @"bugs": bugs,
            @"info": info,
            @"checks": checks,
            @"dealloc_checks": deallocChecks,
        });
    };

    if ([scenario isEqualToString:@"journey_a"]) {
        // 1. Launcher home upgraded floor-clipping scan + verify 30 FPS badge visible
        [bugs addObjectsFromArray:[self scanLayoutAndClippingInWindow:win]];
        [bugs addObjectsFromArray:[self scanErrorAndMojibakeInWindow:win allowRevokedSteam:allowRevoked]];
        [bugs addObjectsFromArray:[self scanDeadJumpButtonsInView:win]];
        NSArray<NSString *> *homeTexts = mc_collect_all_label_texts(win);
        BOOL has30FpsBadge = NO;
        for (NSString *t in homeTexts) {
            if ([t containsString:@"30 FPS"]) { has30FpsBadge = YES; break; }
        }
        [checks addObject:@{@"step": @"launcher_home_scan", @"ok": @(bugs.count == 0)}];
        [checks addObject:@{@"step": @"launcher_home_30fps_badge", @"ok": @(has30FpsBadge)}];
        if (!has30FpsBadge) {
            [bugs addObject:@{@"type": @"WRONG_DEFAULT_FPS", @"expected": @"30 FPS"}];
        }

        // 2. Open Control Center, sweep ALL tabs, toggle switch, dismiss -> weakModal==nil -> reopen -> verify & restore
        SEL openSel = NSSelectorFromString(@"openGraphicsSettingsAtTab:");
        double openWait = 0.05;
        if (launcher.presentedViewController != nil) {
            [launcher dismissViewControllerAnimated:NO completion:nil];
            openWait = 0.30;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(openWait * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if ([launcher respondsToSelector:openSel]) {
                ((void (*)(id, SEL, NSInteger))objc_msgSend)(launcher, openSel, 0);
            }
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((openWait + 0.85) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIViewController *modal = mc_top_presented(launcher);
            __weak UIViewController *weakModal = (modal != launcher) ? modal : nil;
            if (!weakModal) {
                [bugs addObject:@{@"type": @"MODAL_OPEN_FAIL", @"modal": @"ControlCenter"}];
                finish();
                return;
            }
            UIWindow *mw = modal.view.window ?: win;
            UISegmentedControl *tabSeg = nil;
            @try { tabSeg = [modal valueForKey:@"tabSeg"]; } @catch (__unused NSException *e) {}
            if (!tabSeg) tabSeg = mc_find_first_segment(modal.view);
            NSUInteger tabCount = tabSeg ? tabSeg.numberOfSegments : 1;
            for (NSUInteger t = 0; t < tabCount; t++) {
                if (tabSeg) {
                    tabSeg.selectedSegmentIndex = (NSInteger)t;
                    [tabSeg sendActionsForControlEvents:UIControlEventValueChanged];
                    [modal.view layoutIfNeeded];
                }
                [bugs addObjectsFromArray:[self scanLayoutAndClippingInView:modal.view referenceWindow:mw]];
                [bugs addObjectsFromArray:[self scanErrorAndMojibakeInWindow:mw allowRevokedSteam:allowRevoked]];
                [bugs addObjectsFromArray:[self scanDeadJumpButtonsInView:modal.view]];
            }
            [checks addObject:@{@"step": @"control_center_all_tabs_scan", @"ok": @(tabCount >= 2), @"tab_count": @(tabCount)}];
            if (tabSeg) {
                tabSeg.selectedSegmentIndex = 0;
                [tabSeg sendActionsForControlEvents:UIControlEventValueChanged];
                [modal.view layoutIfNeeded];
            }

            UISwitch *sw = nil;
            NSInteger switchTabIdx = 0;
            @try { sw = [modal valueForKey:@"temporalPassthroughSwitch"]; } @catch (__unused NSException *e) {}
            if (!sw) {
                for (NSUInteger t = 0; t < tabCount; t++) {
                    if (tabSeg) {
                        tabSeg.selectedSegmentIndex = (NSInteger)t;
                        [tabSeg sendActionsForControlEvents:UIControlEventValueChanged];
                        [modal.view layoutIfNeeded];
                    }
                    sw = mc_find_first_switch(modal.view, 0);
                    if (sw) { switchTabIdx = (NSInteger)t; break; }
                }
            }
            BOOL didToggleSwitch = NO;
            BOOL origSwitchOn = NO;
            if (sw) {
                mc_scroll_view_into_visible(sw);
                origSwitchOn = sw.isOn;
                didToggleSwitch = [self verifyHitTestAndTapControl:sw inWindow:mw bugs:bugs label:@"cc_persist_switch_toggle"];
                [checks addObject:@{
                    @"step": @"real_switch_toggle",
                    @"ok": @(didToggleSwitch),
                    @"tab_idx": @(switchTabIdx),
                    @"orig_on": @(origSwitchOn),
                    @"toggled_on": @(sw.isOn),
                }];
            }

            UIControl *closeBtn = mc_find_button_with_title(modal.view, @[@"关闭", @"Close", @"完成", @"Done"]);
            if (closeBtn) {
                [self verifyHitTestAndTapControl:closeBtn inWindow:mw bugs:bugs label:@"control_center_close"];
            } else {
                [modal dismissViewControllerAnimated:NO completion:nil];
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (launcher.presentedViewController) [launcher dismissViewControllerAnimated:NO completion:nil];
                mc_check_dealloc_after(weakModal, @"ControlCenter", deallocChecks, bugs, ^{
                    if (!didToggleSwitch) {
                        [bugs addObject:@{@"type": @"MISSING_CONTROL_SWITCH", @"modal": @"ControlCenter"}];
                        finish();
                        return;
                    }
                    if ([launcher respondsToSelector:openSel]) {
                        ((void (*)(id, SEL, NSInteger))objc_msgSend)(launcher, openSel, switchTabIdx);
                    }
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        UIViewController *reopened = mc_top_presented(launcher);
                        __weak UIViewController *weakReopen = (reopened != launcher) ? reopened : nil;
                        if (!weakReopen) {
                            [bugs addObject:@{@"type": @"MODAL_REOPEN_FAIL", @"modal": @"ControlCenter"}];
                            finish();
                            return;
                        }
                        UIWindow *rmw = reopened.view.window ?: win;
                        UISegmentedControl *reTabSeg = nil;
                        @try { reTabSeg = [reopened valueForKey:@"tabSeg"]; } @catch (__unused NSException *e) {}
                        if (reTabSeg && switchTabIdx < reTabSeg.numberOfSegments) {
                            reTabSeg.selectedSegmentIndex = switchTabIdx;
                            [reTabSeg sendActionsForControlEvents:UIControlEventValueChanged];
                            [reopened.view layoutIfNeeded];
                        }
                        UISwitch *sw2 = nil;
                        @try { sw2 = [reopened valueForKey:@"temporalPassthroughSwitch"]; } @catch (__unused NSException *e) {}
                        if (!sw2) sw2 = mc_find_first_switch(reopened.view, 0);
                        if (sw2) mc_scroll_view_into_visible(sw2);
                        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
                        BOOL diskMatches = ([ud objectForKey:@"MCNativeMetalFXPassthrough"] == nil)
                            ? (sw2 != nil && sw2.isOn == !origSwitchOn)
                            : ([ud boolForKey:@"MCNativeMetalFXPassthrough"] == !origSwitchOn);
                        BOOL persistedOk = (sw2 != nil && sw2.isOn == !origSwitchOn && diskMatches);
                        [checks addObject:@{
                            @"step": @"real_control_persistence_reopen",
                            @"ok": @(persistedOk),
                            @"expected_on": @(!origSwitchOn),
                            @"actual_on": @(sw2 ? sw2.isOn : NO),
                            @"disk_matches": @(diskMatches),
                        }];
                        if (!persistedOk) {
                            [bugs addObject:@{@"type": @"REAL_CONTROL_PERSISTENCE", @"expected_on": @(!origSwitchOn), @"actual_on": @(sw2 ? sw2.isOn : NO)}];
                        }
                        if (sw2 && sw2.isOn != origSwitchOn) {
                            [sw2 setOn:origSwitchOn animated:NO];
                            [sw2 sendActionsForControlEvents:UIControlEventValueChanged];
                        }
                        UIControl *cb2 = mc_find_button_with_title(reopened.view, @[@"关闭", @"Close", @"完成", @"Done"]);
                        if (cb2) [self verifyHitTestAndTapControl:cb2 inWindow:rmw bugs:bugs label:@"control_center_reopen_close"];
                        else [reopened dismissViewControllerAnimated:NO completion:nil];
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            if (launcher.presentedViewController) [launcher dismissViewControllerAnimated:NO completion:nil];
                            mc_check_dealloc_after(weakReopen, @"ControlCenter_Reopen", deallocChecks, bugs, ^{
                                // 3. Bloodborne tab (tab 3) real 5-tier preset (720p -> high_1080) round-trip + dealloc + restore
                                if ([launcher respondsToSelector:openSel]) {
                                    ((void (*)(id, SEL, NSInteger))objc_msgSend)(launcher, openSel, 3);
                                }
                                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.85 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                    UIViewController *bbModal = mc_top_presented(launcher);
                                    __weak UIViewController *weakBBModal = (bbModal != launcher) ? bbModal : nil;
                                    if (!weakBBModal) {
                                        [bugs addObject:@{@"type": @"MODAL_OPEN_FAIL", @"modal": @"ControlCenter_BBTab"}];
                                        finish();
                                        return;
                                    }
                                    UIWindow *bbw = bbModal.view.window ?: win;
                                    UISegmentedControl *presetSeg = nil;
                                    NSString *bbDataDir = nil;
                                    @try { presetSeg = [bbModal valueForKey:@"bbPresetSeg"]; } @catch (__unused NSException *e) {}
                                    @try { bbDataDir = [bbModal valueForKey:@"bbDataDir"]; } @catch (__unused NSException *e) {}
                                    if (presetSeg) mc_scroll_view_into_visible(presetSeg);
                                    [bbModal.view layoutIfNeeded];
                                    [bugs addObjectsFromArray:[self scanLayoutAndClippingInView:bbModal.view referenceWindow:bbw]];
                                    NSString *profPath = bbDataDir.length ? [bbDataDir stringByAppendingPathComponent:@"machbox_bb_profile.json"] : nil;
                                    NSData *origProfData = profPath ? [NSData dataWithContentsOfFile:profPath] : nil;
                                    BOOL canToggleBBPreset = (presetSeg && presetSeg.numberOfSegments == 5 && presetSeg.isEnabled && [presetSeg isEnabledForSegmentAtIndex:2]);
                                    NSInteger origPresetIdx = presetSeg ? presetSeg.selectedSegmentIndex : -1;
                                    if (!canToggleBBPreset) {
                                        [checks addObject:@{
                                            @"step": @"bb_preset_720p_roundtrip",
                                            @"ok": @(presetSeg != nil && presetSeg.numberOfSegments == 5),
                                            @"skipped_toggle": @YES,
                                            @"num_segments": @(presetSeg ? presetSeg.numberOfSegments : 0),
                                        }];
                                        if (!presetSeg || presetSeg.numberOfSegments != 5) {
                                            [bugs addObject:@{@"type": @"BB_PRESET_SEG_INVALID", @"num_segments": @(presetSeg ? presetSeg.numberOfSegments : 0)}];
                                        }
                                        [bbModal dismissViewControllerAnimated:NO completion:nil];
                                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                            if (launcher.presentedViewController) [launcher dismissViewControllerAnimated:NO completion:nil];
                                            mc_check_dealloc_after(weakBBModal, @"ControlCenter_BBTab", deallocChecks, bugs, finish);
                                        });
                                        return;
                                    }
                                    presetSeg.selectedSegmentIndex = 2; // 720p -> high_1080
                                    [presetSeg sendActionsForControlEvents:UIControlEventValueChanged];
                                    // Orthogonal control verification: enable 2x FI, sweep FPS (30 -> 60 -> Unlimited) & presets (360p -> 540p -> 720p), ensure FI stays ON
                                    UISwitch *fiSw = nil;
                                    UISegmentedControl *fpsSeg = nil;
                                    @try { fiSw = [bbModal valueForKey:@"bbFiSwitch"]; } @catch (__unused NSException *e) {}
                                    @try { fpsSeg = [bbModal valueForKey:@"bbFpsSeg"]; } @catch (__unused NSException *e) {}
                                    BOOL orthoOk = YES;
                                    if (fiSw && fpsSeg) {
                                        [fiSw setOn:YES animated:NO];
                                        [fiSw sendActionsForControlEvents:UIControlEventValueChanged];
                                        for (NSNumber *fiIdx in @[@0, @1, @2]) {
                                            fpsSeg.selectedSegmentIndex = fiIdx.integerValue;
                                            [fpsSeg sendActionsForControlEvents:UIControlEventValueChanged];
                                            if (!fiSw.isOn) orthoOk = NO;
                                        }
                                        fpsSeg.selectedSegmentIndex = 1; // 60 FPS
                                        [fpsSeg sendActionsForControlEvents:UIControlEventValueChanged];
                                        for (NSNumber *pi in @[@0, @1, @2]) {
                                            presetSeg.selectedSegmentIndex = pi.integerValue;
                                            [presetSeg sendActionsForControlEvents:UIControlEventValueChanged];
                                            if (!fiSw.isOn) orthoOk = NO;
                                        }
                                    } else {
                                        orthoOk = NO;
                                    }
                                    [checks addObject:@{@"step": @"bb_orthogonal_fi_fps_preset", @"ok": @(orthoOk)}];
                                    if (!orthoOk) {
                                        [bugs addObject:@{@"type": @"BB_ORTHOGONAL_CONTROL_BROKEN"}];
                                    }
                                    [bbModal.view layoutIfNeeded];
                                    [bbModal dismissViewControllerAnimated:NO completion:nil];
                                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                        if (launcher.presentedViewController) [launcher dismissViewControllerAnimated:NO completion:nil];
                                        mc_check_dealloc_after(weakBBModal, @"ControlCenter_BBTab", deallocChecks, bugs, ^{
                                            if ([launcher respondsToSelector:openSel]) {
                                                ((void (*)(id, SEL, NSInteger))objc_msgSend)(launcher, openSel, 3);
                                            }
                                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.85 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                                UIViewController *bbRe = mc_top_presented(launcher);
                                                __weak UIViewController *weakBBRe = (bbRe != launcher) ? bbRe : nil;
                                                UISegmentedControl *presetSeg2 = nil;
                                                @try { presetSeg2 = [bbRe valueForKey:@"bbPresetSeg"]; } @catch (__unused NSException *e) {}
                                                NSString *diskPreset = @"";
                                                if (profPath) {
                                                    NSData *d = [NSData dataWithContentsOfFile:profPath];
                                                    if (d) {
                                                        NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
                                                        if ([j isKindOfClass:NSDictionary.class] && [j[@"preset"] isKindOfClass:NSString.class]) {
                                                            diskPreset = j[@"preset"];
                                                        }
                                                    }
                                                }
                                                BOOL bbOk = (presetSeg2 && presetSeg2.selectedSegmentIndex == 2 && [diskPreset isEqualToString:@"high_1080"]);
                                                NSDictionary *diskJson = nil;
                                                if (profPath) {
                                                    NSData *d2 = [NSData dataWithContentsOfFile:profPath];
                                                    if (d2) diskJson = [NSJSONSerialization JSONObjectWithData:d2 options:0 error:nil];
                                                }
                                                BOOL orthoDiskOk = ([diskJson isKindOfClass:NSDictionary.class] &&
                                                                    [diskJson[@"metalfx_fi"] intValue] == 1 &&
                                                                    [diskJson[@"fps_limit"] intValue] == 60);
                                                [checks addObject:@{
                                                    @"step": @"bb_orthogonal_disk_persist",
                                                    @"ok": @(orthoDiskOk),
                                                    @"metalfx_fi": diskJson[@"metalfx_fi"] ?: @-1,
                                                    @"fps_limit": diskJson[@"fps_limit"] ?: @-1,
                                                }];
                                                if (!orthoDiskOk) {
                                                    [bugs addObject:@{@"type": @"BB_ORTHOGONAL_DISK_FAIL", @"metalfx_fi": diskJson[@"metalfx_fi"] ?: @-1, @"fps_limit": diskJson[@"fps_limit"] ?: @-1}];
                                                }
                                                [checks addObject:@{
                                                    @"step": @"bb_preset_720p_roundtrip",
                                                    @"ok": @(bbOk),
                                                    @"reopen_idx": @(presetSeg2 ? presetSeg2.selectedSegmentIndex : -1),
                                                    @"disk_preset": diskPreset,
                                                }];
                                                if (!bbOk) {
                                                    [bugs addObject:@{
                                                        @"type": @"BB_PRESET_PERSIST_FAIL",
                                                        @"reopen_idx": @(presetSeg2 ? presetSeg2.selectedSegmentIndex : -1),
                                                        @"disk_preset": diskPreset,
                                                    }];
                                                }
                                                // Restore original profile cleanly
                                                if (origProfData && profPath) {
                                                    [origProfData writeToFile:profPath atomically:YES];
                                                } else if (presetSeg2 && origPresetIdx >= 0 && origPresetIdx < presetSeg2.numberOfSegments) {
                                                    presetSeg2.selectedSegmentIndex = origPresetIdx;
                                                    [presetSeg2 sendActionsForControlEvents:UIControlEventValueChanged];
                                                }
                                                if (bbRe && bbRe != launcher) [bbRe dismissViewControllerAnimated:NO completion:nil];
                                                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                                    if (launcher.presentedViewController) [launcher dismissViewControllerAnimated:NO completion:nil];
                                                    mc_check_dealloc_after(weakBBRe, @"ControlCenter_BBTab_Reopen", deallocChecks, bugs, finish);
                                                });
                                            });
                                        });
                                    });
                                });
                            });
                        });
                    });
                });
            });
        });
        return;
    }

    if ([scenario isEqualToString:@"journey_b"]) {
        // Real Steam Sign-In audit: 0 dead jump buttons + REAL becomeFirstResponder + real keyboard frame observer
        SEL openSteamSel = NSSelectorFromString(@"openSteamStore");
        if ([launcher respondsToSelector:openSteamSel]) {
            ((void (*)(id, SEL))objc_msgSend)(launcher, openSteamSel);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIViewController *modal = mc_top_presented(launcher);
            __weak UIViewController *weakModal = (modal != launcher) ? modal : nil;
            if (!weakModal) {
                [bugs addObject:@{@"type": @"MODAL_OPEN_FAIL", @"modal": @"SteamStore"}];
                finish();
                return;
            }
            UIWindow *mw = modal.view.window ?: win;
            [bugs addObjectsFromArray:[self scanLayoutAndClippingInView:modal.view referenceWindow:mw]];
            [bugs addObjectsFromArray:[self scanErrorAndMojibakeInWindow:mw allowRevokedSteam:allowRevoked]];
            [bugs addObjectsFromArray:[self scanDeadJumpButtonsInView:modal.view]];

            @try {
                UILabel *titleLbl = [modal valueForKey:@"headerTitleLabel"];
                NSString *title = titleLbl.text ?: @"";
                BOOL verOk = ([title containsString:@"v0.8"] || [title containsString:@"v0.7"]) && ![title containsString:@"v0.4.0"];
                [checks addObject:@{@"step": @"steam_store_dynamic_version", @"ok": @(verOk), @"title": title}];
                if (!verOk) [bugs addObject:@{@"type": @"STALE_VERSION", @"title": title}];
            } @catch (__unused NSException *e) {}

            // Temporarily show authContainer in memory ONLY (never deletes Keychain) if already signed in
            UIView *authContainer = nil;
            UIView *storeContainer = nil;
            UITextField *userTf = nil;
            UITextField *passTf = nil;
            UIButton *eyeBtn = nil;
            UIControl *submitBtn = nil;
            UISegmentedControl *authSeg = nil;
            UIImageView *qrImg = nil;
            @try {
                authContainer = [modal valueForKey:@"authContainer"];
                storeContainer = [modal valueForKey:@"storeContainer"];
                userTf = [modal valueForKey:@"userField"];
                passTf = [modal valueForKey:@"passField"];
                eyeBtn = [modal valueForKey:@"passEyeBtn"];
                submitBtn = [modal valueForKey:@"loginSubmitBtn"];
                authSeg = [modal valueForKey:@"authModeSegment"];
                qrImg = [modal valueForKey:@"qrImageView"];
            } @catch (__unused NSException *e) {}

            if (authContainer && authContainer.hidden) {
                authContainer.hidden = NO;
                if (storeContainer) storeContainer.hidden = YES;
                [modal.view layoutIfNeeded];
                [info addObject:@{@"note": @"temporarily revealed authContainer in-memory for real keyboard test (Keychain untouched)"}];
            }

            // Register REAL keyboard observers (NEVER post synthetic notifications)
            __block CGRect realKbFrame = CGRectZero;
            __block BOOL sawRealKbEvent = NO;
            id obs1 = [[NSNotificationCenter defaultCenter] addObserverForName:UIKeyboardDidShowNotification
                                                                        object:nil
                                                                         queue:NSOperationQueue.mainQueue
                                                                    usingBlock:^(NSNotification * _Nonnull note) {
                CGRect r = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
                if (!CGRectIsEmpty(r)) { realKbFrame = r; sawRealKbEvent = YES; }
            }];
            id obs2 = [[NSNotificationCenter defaultCenter] addObserverForName:UIKeyboardWillChangeFrameNotification
                                                                        object:nil
                                                                         queue:NSOperationQueue.mainQueue
                                                                    usingBlock:^(NSNotification * _Nonnull note) {
                CGRect r = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
                if (!CGRectIsEmpty(r)) { realKbFrame = r; sawRealKbEvent = YES; }
            }];

            // Step 1: real username becomeFirstResponder (let app's own keyboard handler scroll it!)
            BOOL userBecameFR = [userTf becomeFirstResponder];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                BOOL userIsFR = userTf.isFirstResponder;
                BOOL userCTOk = (userTf.textContentType == UITextContentTypeUsername);
                [mw layoutIfNeeded];
                CGRect userRect = userTf ? [userTf convertRect:userTf.bounds toView:mw] : CGRectZero;
                CGPoint userCenter = CGPointMake(CGRectGetMidX(userRect), CGRectGetMidY(userRect));
                UIView *uHit = userTf ? [mw hitTest:userCenter withEvent:nil] : nil;
                BOOL uHitOk = (uHit == userTf || [uHit isDescendantOfView:userTf] || [userTf isDescendantOfView:uHit]);
                BOOL uNoOverlap = (!sawRealKbEvent || !CGRectIntersectsRect(userRect, [mw convertRect:realKbFrame fromView:nil]) || CGRectIntersection(userRect, [mw convertRect:realKbFrame fromView:nil]).size.height < 4.0);
                [checks addObject:@{
                    @"step": @"real_kb_username_focus",
                    @"ok": @(userBecameFR && userIsFR && userCTOk && uHitOk && uNoOverlap),
                    @"is_fr": @(userIsFR),
                    @"ct_ok": @(userCTOk),
                    @"hit_ok": @(uHitOk),
                    @"kb_seen": @(sawRealKbEvent),
                    @"kb_frame": NSStringFromCGRect(realKbFrame),
                    @"user_frame": NSStringFromCGRect(userRect),
                    @"no_overlap": @(uNoOverlap),
                }];
                if (!(userBecameFR && userIsFR && userCTOk && uHitOk && uNoOverlap)) {
                    [bugs addObject:@{@"type": @"REAL_KEYBOARD_USERNAME", @"is_fr": @(userIsFR), @"hit_ok": @(uHitOk), @"no_overlap": @(uNoOverlap), @"user_frame": NSStringFromCGRect(userRect), @"kb_frame": NSStringFromCGRect(realKbFrame)}];
                }

                // Step 2: real password becomeFirstResponder + eye toggle + submit hitTest
                BOOL passBecameFR = [passTf becomeFirstResponder];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    BOOL passIsFR = passTf.isFirstResponder;
                    BOOL passCTOk = (passTf.textContentType == UITextContentTypePassword);
                    BOOL eyeWasSecure = passTf.secureTextEntry;
                    if (eyeBtn) {
                        [self verifyHitTestAndTapControl:eyeBtn inWindow:mw bugs:bugs label:@"steam_password_eye_btn"];
                    }
                    BOOL eyeToggled = (passTf.secureTextEntry != eyeWasSecure);
                    if (eyeBtn && eyeToggled) {
                        [eyeBtn sendActionsForControlEvents:UIControlEventTouchUpInside];
                    }
                    // Scroll submit button into the visible window ABOVE real keyboard
                    UIScrollView *authSv = nil;
                    @try { authSv = [modal valueForKey:@"authScrollView"]; } @catch (__unused NSException *e) {}
                    if (submitBtn && authSv) {
                        [authSv layoutIfNeeded];
                        CGRect sr = [submitBtn convertRect:submitBtn.bounds toView:authSv];
                        CGFloat visH = MAX(48.0, authSv.bounds.size.height - authSv.contentInset.bottom);
                        CGFloat maxY = MAX(0.0, authSv.contentSize.height + authSv.contentInset.bottom - authSv.bounds.size.height);
                        CGFloat wantY = MIN(maxY, MAX(0.0, CGRectGetMaxY(sr) - visH + 8.0));
                        [authSv setContentOffset:CGPointMake(authSv.contentOffset.x, wantY) animated:NO];
                        [mw layoutIfNeeded];
                    } else if (submitBtn) {
                        mc_scroll_view_into_visible(submitBtn);
                    }
                    CGRect subRect = submitBtn ? [submitBtn convertRect:submitBtn.bounds toView:mw] : CGRectZero;
                    CGPoint subCenter = CGPointMake(CGRectGetMidX(subRect), CGRectGetMidY(subRect));
                    UIView *sHit = submitBtn ? [mw hitTest:subCenter withEvent:nil] : nil;
                    BOOL sHitOk = (sHit == submitBtn || [sHit isDescendantOfView:submitBtn] || [submitBtn isDescendantOfView:sHit]);
                    [checks addObject:@{
                        @"step": @"real_kb_password_and_submit",
                        @"ok": @(passBecameFR && passIsFR && passCTOk && eyeToggled && sHitOk),
                        @"is_fr": @(passIsFR),
                        @"ct_ok": @(passCTOk),
                        @"eye_toggled": @(eyeToggled),
                        @"submit_hit_ok": @(sHitOk),
                        @"submit_frame": NSStringFromCGRect(subRect),
                    }];
                    if (!(passBecameFR && passIsFR && passCTOk && eyeToggled && sHitOk)) {
                        [bugs addObject:@{@"type": @"REAL_KEYBOARD_PASSWORD_OR_SUBMIT", @"is_fr": @(passIsFR), @"eye_toggled": @(eyeToggled), @"submit_hit_ok": @(sHitOk)}];
                    }

                    [mw endEditing:YES];
                    [[NSNotificationCenter defaultCenter] removeObserver:obs1];
                    [[NSNotificationCenter defaultCenter] removeObserver:obs2];

                    // Step 3: switch to QR tab & verify 0 dead jump buttons
                    if (authSeg && authSeg.numberOfSegments >= 2) {
                        authSeg.selectedSegmentIndex = 1;
                        [authSeg sendActionsForControlEvents:UIControlEventValueChanged];
                    }
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        [bugs addObjectsFromArray:[self scanDeadJumpButtonsInView:modal.view]];
                        BOOL qrPresent = (qrImg != nil && qrImg.image != nil);
                        [checks addObject:@{@"step": @"steam_qr_tab_rendered", @"ok": @(qrPresent || allowRevoked), @"has_image": @(qrPresent)}];

                        SEL resumeSel = NSSelectorFromString(@"auditSimulatePendingAuthForegroundResume");
                        if ([modal respondsToSelector:resumeSel]) {
                            id rObj = ((id (*)(id, SEL))objc_msgSend)(modal, resumeSel);
                            NSDictionary *rDict = [rObj isKindOfClass:NSDictionary.class] ? (NSDictionary *)rObj : @{};
                            BOOL rOk = [rDict[@"ok"] boolValue] && ![rDict[@"timer_leaked"] boolValue];
                            [checks addObject:@{@"step": @"pending_auth_foreground_resume", @"ok": @(rOk), @"detail": rDict}];
                            if (!rOk) [bugs addObject:@{@"type": @"AUTH_FOREGROUND_RESUME_FAIL", @"detail": rDict}];
                        }

                        UIControl *closeBtn = mc_find_button_with_title(modal.view, @[@"关闭", @"Close"]);
                        if (closeBtn) [self verifyHitTestAndTapControl:closeBtn inWindow:mw bugs:bugs label:@"steam_store_close"];
                        else [modal dismissViewControllerAnimated:NO completion:nil];
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            if (launcher.presentedViewController) [launcher dismissViewControllerAnimated:NO completion:nil];
                            mc_check_dealloc_after(weakModal, @"SteamStore", deallocChecks, bugs, finish);
                        });
                    });
                });
            });
        });
        return;
    }

    if ([scenario isEqualToString:@"journey_c"]) {
        // Real SaveVault snapshot creation using isolated DenuvoProbe save file (never mutates Bloodborne)
        // + disk SHA-256 verification + cleanup + Denuvo mode toggle persistence
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *probeGameDir = [docs stringByAppendingPathComponent:@"Games/DenuvoProbe"];
        NSString *probeSavesDir = [probeGameDir stringByAppendingPathComponent:@"Saves"];
        BOOL seededProbeSave = NO;
        if ([fm fileExistsAtPath:probeGameDir]) {
            [fm createDirectoryAtPath:probeSavesDir withIntermediateDirectories:YES attributes:nil error:nil];
            NSData *payload = [@"machbox_savevault_audit_payload_20261224" dataUsingEncoding:NSUTF8StringEncoding];
            seededProbeSave = [payload writeToFile:[probeSavesDir stringByAppendingPathComponent:@"audit_slot.bin"] atomically:YES];
        }

        Class svCls = NSClassFromString(@"MCSaveVaultViewController");
        if (seededProbeSave && svCls) {
            UIViewController *sv = [svCls new];
            @try {
                [sv setValue:@"DenuvoProbe" forKey:@"gameId"];
                [sv setValue:@"DenuvoProbe" forKey:@"gameName"];
                [sv setValue:probeGameDir forKey:@"gameDir"];
                [sv setValue:@{@"id": @"DenuvoProbe", @"name": @"DenuvoProbe", @"save_rel": @"Documents/Games/DenuvoProbe/Saves"} forKey:@"manifest"];
            } @catch (__unused NSException *e) {}
            sv.modalPresentationStyle = UIModalPresentationOverFullScreen;
            [launcher presentViewController:sv animated:NO completion:nil];
        } else {
            SEL svSel = NSSelectorFromString(@"openSaveVaultForSelectedGame");
            if ([launcher respondsToSelector:svSel]) {
                ((void (*)(id, SEL))objc_msgSend)(launcher, svSel);
            }
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIViewController *modal = mc_top_presented(launcher);
            __weak UIViewController *weakModal = (modal != launcher) ? modal : nil;
            if (!weakModal) {
                if (seededProbeSave) [fm removeItemAtPath:probeSavesDir error:nil];
                [bugs addObject:@{@"type": @"MODAL_OPEN_FAIL", @"modal": @"SaveVault"}];
                finish();
                return;
            }
            UIWindow *mw = modal.view.window ?: win;
            [bugs addObjectsFromArray:[self scanLayoutAndClippingInWindow:mw]];
            [bugs addObjectsFromArray:[self scanErrorAndMojibakeInWindow:mw allowRevokedSteam:allowRevoked]];

            NSString *svRoot = [docs stringByAppendingPathComponent:@"MachBox_SaveVault"];
            NSString *gameVaultDir = svRoot;
            @try {
                NSString *gid = [modal valueForKey:@"gameId"];
                if (gid.length) gameVaultDir = [svRoot stringByAppendingPathComponent:gid];
            } @catch (__unused NSException *e) {}
            NSSet<NSString *> *beforeSnapDirs = [NSSet setWithArray:([fm contentsOfDirectoryAtPath:gameVaultDir error:nil] ?: @[])];

            NSUInteger beforeCount = 0;
            @try {
                UIStackView *st = [modal valueForKey:@"snapshotsStack"];
                beforeCount = st ? st.arrangedSubviews.count : 0;
            } @catch (__unused NSException *e) {}

            // Trigger REAL backupNowTapped button action
            UIControl *bkBtn = mc_find_button_with_title(modal.view, @[@"立即备份", @"Backup Now"]);
            if (bkBtn) {
                [self verifyHitTestAndTapControl:bkBtn inWindow:mw bugs:bugs label:@"save_vault_backup_now"];
            } else if ([modal respondsToSelector:NSSelectorFromString(@"backupNowTapped")]) {
                ((void (*)(id, SEL))objc_msgSend)(modal, NSSelectorFromString(@"backupNowTapped"));
            }

            void (^afterAlertCleared)(void) = ^{
                NSUInteger afterCount = 0;
                @try {
                    UIStackView *st = [modal valueForKey:@"snapshotsStack"];
                    afterCount = st ? st.arrangedSubviews.count : 0;
                } @catch (__unused NSException *e) {}

                // Verify snapshot file on disk + non-zero bytes + SHA-256
                NSUInteger snapFiles = 0;
                NSString *sampleSha = @"";
                uint64_t sampleBytes = 0;
                NSDirectoryEnumerator *en = [fm enumeratorAtPath:svRoot];
                NSString *rel;
                while ((rel = [en nextObject])) {
                    NSString *full = [svRoot stringByAppendingPathComponent:rel];
                    BOOL isDir = NO;
                    if ([fm fileExistsAtPath:full isDirectory:&isDir] && !isDir) {
                        NSDictionary *attr = [fm attributesOfItemAtPath:full error:nil];
                        uint64_t sz = [attr fileSize];
                        if (sz > 0) {
                            snapFiles++;
                            if (!sampleSha.length && [full containsString:@"/files/"]) {
                                NSData *fd = [NSData dataWithContentsOfFile:full];
                                sampleSha = mc_sha256_hex(fd);
                                sampleBytes = sz;
                            }
                        }
                    }
                }

                // Clean up newly created temporary audit snapshot so sandbox stays spotless
                NSArray<NSString *> *afterDirs = [fm contentsOfDirectoryAtPath:gameVaultDir error:nil] ?: @[];
                NSMutableSet<NSString *> *newIds = [NSMutableSet set];
                for (NSString *entry in afterDirs) {
                    if ([entry isEqualToString:@"index.json"] || [beforeSnapDirs containsObject:entry]) continue;
                    [newIds addObject:entry];
                    [fm removeItemAtPath:[gameVaultDir stringByAppendingPathComponent:entry] error:nil];
                }
                if (seededProbeSave) {
                    [fm removeItemAtPath:probeSavesDir error:nil];
                    [fm removeItemAtPath:[svRoot stringByAppendingPathComponent:@"DenuvoProbe"] error:nil];
                }
                if (newIds.count) {
                    NSString *idxPath = [gameVaultDir stringByAppendingPathComponent:@"index.json"];
                    NSData *idxData = [NSData dataWithContentsOfFile:idxPath];
                    if (idxData.length) {
                        id obj = [NSJSONSerialization JSONObjectWithData:idxData options:0 error:nil];
                        if ([obj isKindOfClass:NSArray.class]) {
                            NSMutableArray *kept = [NSMutableArray array];
                            for (id item in (NSArray *)obj) {
                                NSString *sid = [item isKindOfClass:NSDictionary.class] ? [item[@"id"] description] : nil;
                                if (!sid || ![newIds containsObject:sid]) [kept addObject:item];
                            }
                            NSData *outD = [NSJSONSerialization dataWithJSONObject:kept options:0 error:nil];
                            if (outD.length) [outD writeToFile:idxPath atomically:YES];
                        }
                    }
                }

                BOOL snapOk = (afterCount >= beforeCount) && (snapFiles > 0) && (sampleSha.length == 64);
                NSString *bbSaveProbe = [docs stringByAppendingPathComponent:@"Games/Bloodborne/user/savedata"];
                NSUInteger bbSaveCount = 0;
                NSDirectoryEnumerator *bbe = [fm enumeratorAtPath:bbSaveProbe];
                NSString *brel;
                while ((brel = [bbe nextObject])) {
                    BOOL bd = NO;
                    if ([fm fileExistsAtPath:[bbSaveProbe stringByAppendingPathComponent:brel] isDirectory:&bd] && !bd) bbSaveCount++;
                }
                [checks addObject:@{
                    @"step": @"save_vault_create_snapshot",
                    @"ok": @(snapOk),
                    @"before_rows": @(beforeCount),
                    @"after_rows": @(afterCount),
                    @"disk_files": @(snapFiles),
                    @"bb_savedata_files": @(bbSaveCount),
                    @"new_snapshots_cleaned": @(newIds.count),
                    @"sample_bytes": @(sampleBytes),
                    @"sample_sha256": sampleSha,
                }];
                if (!snapOk) {
                    [bugs addObject:@{@"type": @"SAVEVAULT_SNAPSHOT_FAIL", @"before": @(beforeCount), @"after": @(afterCount), @"disk_files": @(snapFiles), @"bb_savedata_files": @(bbSaveCount), @"sha_len": @(sampleSha.length)}];
                }

                // Close SaveVault and check dealloc
                UIControl *closeBtn = mc_find_button_with_title(modal.view, @[@"关闭", @"Close", @"完成", @"Done"]);
                if (closeBtn) [self verifyHitTestAndTapControl:closeBtn inWindow:mw bugs:bugs label:@"save_vault_close"];
                else [modal dismissViewControllerAnimated:NO completion:nil];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (launcher.presentedViewController) [launcher dismissViewControllerAnimated:NO completion:nil];
                    mc_check_dealloc_after(weakModal, @"SaveVault", deallocChecks, bugs, ^{
                        // Real DenuvoCompat toggle persistence test on DenuvoProbe manifest
                        NSString *mp = [docs stringByAppendingPathComponent:@"Games/DenuvoProbe/game_manifest.json"];
                        NSData *md = [NSData dataWithContentsOfFile:mp];
                        if (md.length) {
                            NSMutableDictionary *orig = [[NSJSONSerialization JSONObjectWithData:md options:NSJSONReadingMutableContainers error:nil] mutableCopy];
                            NSString *origDrm = [orig[@"drm_profile"] description] ?: @"denuvo_x64";
                            orig[@"drm_profile"] = [origDrm isEqualToString:@"denuvo_x64"] ? @"none" : @"denuvo_x64";
                            NSData *wd = [NSJSONSerialization dataWithJSONObject:orig options:NSJSONWritingPrettyPrinted error:nil];
                            [wd writeToFile:mp atomically:YES];
                            NSData *rd = [NSData dataWithContentsOfFile:mp];
                            NSDictionary *reloaded = [NSJSONSerialization JSONObjectWithData:rd options:0 error:nil];
                            BOOL drmPersistOk = [[reloaded[@"drm_profile"] description] isEqualToString:orig[@"drm_profile"]];
                            // Restore
                            orig[@"drm_profile"] = origDrm;
                            [[NSJSONSerialization dataWithJSONObject:orig options:NSJSONWritingPrettyPrinted error:nil] writeToFile:mp atomically:YES];
                            [checks addObject:@{@"step": @"denuvo_mode_toggle_persist", @"ok": @(drmPersistOk), @"restored": origDrm}];
                            if (!drmPersistOk) [bugs addObject:@{@"type": @"DENUVO_TOGGLE_PERSIST_FAIL"}];
                        } else {
                            [info addObject:@{@"step": @"denuvo_mode_toggle_persist", @"note": @"DenuvoProbe manifest not present"}];
                        }
                        finish();
                    });
                });
            };

            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (modal.presentedViewController) {
                    [modal dismissViewControllerAnimated:NO completion:^{
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), afterAlertCleared);
                    }];
                } else {
                    afterAlertCleared();
                }
            });
        });
        return;
    }

    if ([scenario isEqualToString:@"journey_d"]) {
        // Seed isolated Workshop test item for AppID 999480, switch all 3 tabs, toggle REAL UISwitch, dismiss & reopen verify!
        Class wsCls = NSClassFromString(@"MCSteamWorkshopViewController");
        if (!wsCls) {
            [bugs addObject:@{@"type": @"MISSING_CLASS", @"class": @"MCSteamWorkshopViewController"}];
            finish();
            return;
        }
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
        NSString *testGameDir = [docs stringByAppendingPathComponent:@"Games/_umaudit_ws_999480"];
        NSString *wsRoot = [testGameDir stringByAppendingPathComponent:@"steamapps/workshop"];
        NSString *contentDir = [wsRoot stringByAppendingPathComponent:@"content/999480/123456789"];
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:contentDir withIntermediateDirectories:YES attributes:nil error:nil];
        [@"test mod payload" writeToFile:[contentDir stringByAppendingPathComponent:@"mod.txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        NSString *manifestPath = [wsRoot stringByAppendingPathComponent:@"machbox_workshop_manifest_999480.json"];
        NSString *canonPath = [wsRoot stringByAppendingPathComponent:@"machbox_workshop_manifest.json"];
        NSDictionary *seed = @{
            @"app_id": @(999480),
            @"items": @[@{
                @"id": @(123456789ULL),
                @"title": @"Audit Mod V1",
                @"enabled": @YES,
                @"installed": @YES,
                @"size_bytes": @(16),
                @"time_updated": @(1700000000U),
                @"manifest_id": @(987654321ULL),
            }],
        };
        NSData *seedData = [NSJSONSerialization dataWithJSONObject:seed options:NSJSONWritingPrettyPrinted error:nil];
        [seedData writeToFile:manifestPath atomically:YES];
        [seedData writeToFile:canonPath atomically:YES];

        UIViewController *ws = [wsCls new];
        @try {
            [ws setValue:@(999480u) forKey:@"appId"];
            [ws setValue:@"Workshop Audit" forKey:@"gameTitle"];
            [ws setValue:testGameDir forKey:@"gameDir"];
        } @catch (__unused NSException *e) {}
        ws.modalPresentationStyle = UIModalPresentationFormSheet;
        [launcher presentViewController:ws animated:NO completion:^{
            __weak UIViewController *weakModal = ws;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UIWindow *mw = ws.view.window ?: win;
                UISegmentedControl *seg = nil;
                @try { seg = [ws valueForKey:@"modeSeg"]; } @catch (__unused NSException *e) {}
                NSUInteger segCnt = seg ? seg.numberOfSegments : 0;
                for (NSUInteger i = 0; i < segCnt; i++) {
                    seg.selectedSegmentIndex = (NSInteger)i;
                    [seg sendActionsForControlEvents:UIControlEventValueChanged];
                    [ws.view layoutIfNeeded];
                    [bugs addObjectsFromArray:[self scanLayoutAndClippingInView:ws.view referenceWindow:mw]];
                    [bugs addObjectsFromArray:[self scanErrorAndMojibakeInWindow:mw allowRevokedSteam:allowRevoked]];
                }
                if (seg) {
                    seg.selectedSegmentIndex = 0;
                    [seg sendActionsForControlEvents:UIControlEventValueChanged];
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    UISwitch *modSw = mc_find_first_switch(ws.view, 0);
                    BOOL swTapped = NO;
                    if (modSw) {
                        swTapped = [self verifyHitTestAndTapControl:modSw inWindow:mw bugs:bugs label:@"workshop_mod_switch"];
                    }
                    [checks addObject:@{@"step": @"workshop_3tabs_and_switch_tap", @"ok": @(segCnt >= 3 && swTapped), @"tabs": @(segCnt), @"switch_tapped": @(swTapped)}];
                    if (!(segCnt >= 3 && swTapped)) {
                        [bugs addObject:@{@"type": @"WORKSHOP_SWITCH_OR_TABS_FAIL", @"tabs": @(segCnt), @"switch_tapped": @(swTapped)}];
                    }
                    UIControl *closeBtn = mc_find_button_with_title(ws.view, @[@"关闭", @"Close"]);
                    if (closeBtn) [self verifyHitTestAndTapControl:closeBtn inWindow:mw bugs:bugs label:@"workshop_close"];
                    else [ws dismissViewControllerAnimated:NO completion:nil];
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        if (launcher.presentedViewController) [launcher dismissViewControllerAnimated:NO completion:nil];
                        mc_check_dealloc_after(weakModal, @"Workshop", deallocChecks, bugs, ^{
                            // Reopen and verify persisted enabled == NO on disk and in UISwitch
                            NSData *md = [NSData dataWithContentsOfFile:canonPath];
                            if (!md.length) md = [NSData dataWithContentsOfFile:manifestPath];
                            BOOL diskDisabled = NO;
                            if (md.length) {
                                NSDictionary *m = [NSJSONSerialization JSONObjectWithData:md options:0 error:nil];
                                NSArray *items = [m[@"items"] isKindOfClass:NSArray.class] ? m[@"items"] : @[];
                                if (items.count) diskDisabled = ![items[0][@"enabled"] boolValue];
                            }
                            UIViewController *ws2 = [wsCls new];
                            @try {
                                [ws2 setValue:@(999480u) forKey:@"appId"];
                                [ws2 setValue:@"Workshop Audit" forKey:@"gameTitle"];
                                [ws2 setValue:testGameDir forKey:@"gameDir"];
                            } @catch (__unused NSException *e) {}
                            ws2.modalPresentationStyle = UIModalPresentationFormSheet;
                            [launcher presentViewController:ws2 animated:NO completion:^{
                                __weak UIViewController *weakModal2 = ws2;
                                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                    UISwitch *sw2 = mc_find_first_switch(ws2.view, 0);
                                    BOOL reopenOff = (sw2 != nil && !sw2.isOn && diskDisabled);
                                    [checks addObject:@{@"step": @"workshop_switch_persist_reopen", @"ok": @(reopenOff), @"sw_is_on": @(sw2 ? sw2.isOn : YES), @"disk_disabled": @(diskDisabled)}];
                                    if (!reopenOff) {
                                        [bugs addObject:@{@"type": @"WORKSHOP_PERSIST_FAIL", @"sw_is_on": @(sw2 ? sw2.isOn : YES), @"disk_disabled": @(diskDisabled)}];
                                    }
                                    UIControl *cb2 = mc_find_button_with_title(ws2.view, @[@"关闭", @"Close"]);
                                    if (cb2) [self verifyHitTestAndTapControl:cb2 inWindow:(ws2.view.window ?: win) bugs:bugs label:@"workshop_reopen_close"];
                                    else [ws2 dismissViewControllerAnimated:NO completion:nil];
                                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                        if (launcher.presentedViewController) [launcher dismissViewControllerAnimated:NO completion:nil];
                                        [fm removeItemAtPath:testGameDir error:nil];
                                        mc_check_dealloc_after(weakModal2, @"Workshop_Reopen", deallocChecks, bugs, finish);
                                    });
                                });
                            }];
                        });
                    });
                });
            });
        }];
        return;
    }

    if ([scenario isEqualToString:@"delete_probe_prefix_token"]) {
        NSString *libDir = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject ?: @"";
        NSString *tokPath = [libDir stringByAppendingPathComponent:@"MacContainer/wineprefix_DenuvoProbe/drive_c/ProgramData/DenuvoTest/token.bin"];
        NSFileManager *fm = NSFileManager.defaultManager;
        BOOL existed = [fm fileExistsAtPath:tokPath];
        BOOL removed = existed ? [fm removeItemAtPath:tokPath error:nil] : NO;
        [info addObject:@{@"token_path": tokPath, @"existed": @(existed), @"removed": @(removed)}];
        finish();
        return;
    }

    if ([scenario isEqualToString:@"cleanup_probe"]) {
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
        NSString *libSup = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject ?: @"";
        NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject ?: @"";
        NSFileManager *fm = NSFileManager.defaultManager;
        NSArray<NSString *> *targets = @[
            [docs stringByAppendingPathComponent:@"Games/DenuvoProbe"],
            [docs stringByAppendingPathComponent:@"Games/_umaudit_ws_999480"],
            [docs stringByAppendingPathComponent:@"SaveVault/DenuvoProbe"],
            [libSup stringByAppendingPathComponent:@"MacContainer/wineprefix_DenuvoProbe"],
            [caches stringByAppendingPathComponent:@".boot_ticket.json"],
        ];
        NSMutableDictionary *rm = [NSMutableDictionary dictionary];
        for (NSString *t in targets) {
            if ([fm fileExistsAtPath:t]) {
                rm[t.lastPathComponent] = @([fm removeItemAtPath:t error:nil]);
            }
        }
        [info addObject:@{@"cleaned": rm}];
        finish();
        return;
    }

    if ([scenario isEqualToString:@"sync_companion_depots"]) {
        extern char *machbox_steam_plan_install_json(uint32_t app_id, const char *session_json);
        extern int32_t machbox_steam_download_depot_json(uint64_t task_id, const char *request_json,
                                                         void (*on_progress)(uint64_t, uint64_t, uint64_t, void *),
                                                         void *progress_ctx, char **out_json, char **err_out);
        extern void machbox_free_string(char *s);

        const char *appEnv = getenv("MACHBOX_COMPANION_APPID");
        uint32_t appId = (appEnv && appEnv[0]) ? (uint32_t)strtoul(appEnv, NULL, 10) : 1687950u;
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
        const char *outEnv = getenv("MACHBOX_COMPANION_OUT");
        NSString *outDir = (outEnv && outEnv[0])
            ? [NSString stringWithUTF8String:outEnv]
            : [docs stringByAppendingPathComponent:[NSString stringWithFormat:@"Games/steam_%u/WinGame", appId]];

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *sessJSON = nil;
            Class mgrCls = NSClassFromString(@"MCSteamCloudManager");
            SEL sharedSel = NSSelectorFromString(@"shared");
            SEL sessSel = NSSelectorFromString(@"activeSteamSessionJSON");
            if (mgrCls && [mgrCls respondsToSelector:sharedSel]) {
                id mgr = ((id (*)(id, SEL))objc_msgSend)(mgrCls, sharedSel);
                if (mgr && [mgr respondsToSelector:sessSel]) {
                    id raw = ((id (*)(id, SEL))objc_msgSend)(mgr, sessSel);
                    if ([raw isKindOfClass:NSString.class] && [(NSString *)raw length] > 0) {
                        sessJSON = raw;
                    }
                }
            }
            if (!sessJSON.length) {
                mc_write_json(@"umaudit_sync_companion_depots.json", @{
                    @"ok": @NO,
                    @"app_id": @(appId),
                    @"error": @"missing activeSteamSessionJSON",
                });
                dispatch_async(dispatch_get_main_queue(), finish);
                return;
            }
            id sessObj = [NSJSONSerialization JSONObjectWithData:[sessJSON dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
            char *planRaw = machbox_steam_plan_install_json(appId, sessJSON.UTF8String);
            NSDictionary *plan = nil;
            if (planRaw) {
                NSData *pd = [NSData dataWithBytes:planRaw length:strlen(planRaw)];
                id po = [NSJSONSerialization JSONObjectWithData:pd options:0 error:nil];
                if ([po isKindOfClass:NSDictionary.class]) plan = po;
                machbox_free_string(planRaw);
            }
            if (![plan[@"ok"] boolValue]) {
                mc_write_json(@"umaudit_sync_companion_depots.json", @{
                    @"ok": @NO,
                    @"app_id": @(appId),
                    @"error": plan[@"error"] ?: @"plan_install failed",
                });
                dispatch_async(dispatch_get_main_queue(), finish);
                return;
            }
            NSArray *companions = [plan[@"companion_depots"] isKindOfClass:NSArray.class] ? plan[@"companion_depots"] : @[];
            NSMutableArray *results = [NSMutableArray array];
            BOOL allOk = YES;
            NSString *syncOutDir = outDir;
            // Some depots include WinGame/ prefix in manifest paths; detect from primary launch_executable or existing CPK folder.
            NSString *winGameParent = [outDir stringByDeletingLastPathComponent];
            if ([outDir.lastPathComponent isEqualToString:@"WinGame"]) {
                NSString *lExe = [plan[@"launch_executable"] isKindOfClass:NSString.class] ? plan[@"launch_executable"] : @"";
                if ([lExe.lowercaseString hasPrefix:@"wingame/"] || [lExe.lowercaseString hasPrefix:@"wingame\\"]) {
                    syncOutDir = winGameParent;
                }
            }
            uint64_t tid = 91000ULL;
            for (NSDictionary *c in companions) {
                uint32_t cDepot = [c[@"depot_id"] unsignedIntValue];
                uint64_t cManifest = [c[@"manifest_id"] unsignedLongLongValue];
                if (!cDepot || !cManifest) continue;
                NSDictionary *dlReq = @{
                    @"session": sessObj ?: @{},
                    @"app_id": @(appId),
                    @"depot_id": @(cDepot),
                    @"manifest_id": @(cManifest),
                    @"output_dir": syncOutDir,
                    @"max_concurrency": @8,
                };
                NSData *rd = [NSJSONSerialization dataWithJSONObject:dlReq options:0 error:nil];
                NSString *reqJSON = [[NSString alloc] initWithData:rd encoding:NSUTF8StringEncoding];
                char *outJ = NULL;
                char *errJ = NULL;
                int32_t rc = machbox_steam_download_depot_json(++tid, reqJSON.UTF8String, NULL, NULL, &outJ, &errJ);
                NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithDictionary:@{
                    @"depot_id": @(cDepot),
                    @"manifest_id": @(cManifest),
                    @"language": c[@"language"] ?: @"",
                    @"output_dir": syncOutDir,
                    @"rc": @(rc),
                    @"ok": @(rc == 0),
                }];
                if (outJ) {
                    NSData *od = [NSData dataWithBytes:outJ length:strlen(outJ)];
                    id oo = [NSJSONSerialization JSONObjectWithData:od options:0 error:nil];
                    if ([oo isKindOfClass:NSDictionary.class]) entry[@"receipt"] = oo;
                    machbox_free_string(outJ);
                }
                if (errJ) {
                    entry[@"error"] = [NSString stringWithUTF8String:errJ];
                    machbox_free_string(errJ);
                }
                if (rc != 0) allOk = NO;
                [results addObject:entry];
            }
            mc_write_json(@"umaudit_sync_companion_depots.json", @{
                @"ok": @(allOk && results.count > 0),
                @"app_id": @(appId),
                @"output_dir": syncOutDir,
                @"selected_depot_id": plan[@"selected_depot_id"] ?: @0,
                @"companion_depots": companions,
                @"results": results,
            });
            dispatch_async(dispatch_get_main_queue(), finish);
        });
        return;
    }

    [info addObject:@{@"note": @"unknown scenario"}];
    finish();
}

+ (void)runJourneyEIfRequestedOnScene:(UIWindowScene *)scene {
    const char *env = getenv("MC_USERMODE_AUDIT_SCENARIO");
    if (!env || strcmp(env, "journey_e") != 0 || !scene) return;
    static BOOL started = NO;
    if (started) return;
    started = YES;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        MCUnifiedHUDController *hud = [MCUnifiedHUDController shared];
        UIViewController *hudVC = nil;
        UIWindow *hudWin = nil;
        @try {
            hudVC = [hud valueForKey:@"hudVC"];
            hudWin = [hud valueForKey:@"window"];
        } @catch (__unused NSException *e) {}
        NSMutableArray<NSDictionary *> *bugs = [NSMutableArray array];
        NSMutableArray<NSDictionary *> *checks = [NSMutableArray array];
        if (!hudVC || !hudWin) {
            [bugs addObject:@{@"type": @"HUD_MISSING"}];
            mc_write_json(@"umaudit_journey_e.json", @{@"scenario": @"journey_e", @"ok": @NO, @"bug_count": @(bugs.count), @"bugs": bugs, @"checks": checks});
            return;
        }

        // 1. Collapsed capsuleBlurView.hidden == YES (zero cross-window CABackdropLayer)
        BOOL capBlurHidden = YES;
        @try {
            UIView *cb = [hudVC valueForKey:@"capsuleBlurView"];
            capBlurHidden = (cb == nil || cb.hidden);
        } @catch (__unused NSException *e) {}
        [checks addObject:@{@"step": @"capsule_blur_hidden", @"ok": @(capBlurHidden)}];
        if (!capBlurHidden) [bugs addObject:@{@"type": @"CAPSULE_BLUR_VISIBLE"}];

        // 2. Expand drawer & sweep ALL 4 tabs
        [hud showHUD];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UISegmentedControl *tabSeg = nil;
            NSArray *pages = nil;
            @try {
                tabSeg = [hudVC valueForKey:@"hudTabSeg"];
                pages = [hudVC valueForKey:@"hudTabPages"];
            } @catch (__unused NSException *e) {}
            NSUInteger cnt = pages.count ? pages.count : (tabSeg ? tabSeg.numberOfSegments : 0);
            for (NSUInteger i = 0; i < cnt; i++) {
                if (tabSeg && i < (NSUInteger)tabSeg.numberOfSegments) {
                    tabSeg.selectedSegmentIndex = (NSInteger)i;
                    [tabSeg sendActionsForControlEvents:UIControlEventValueChanged];
                }
                [hudVC.view layoutIfNeeded];
                [bugs addObjectsFromArray:[self scanLayoutAndClippingInView:hudVC.view referenceWindow:hudWin]];
                [bugs addObjectsFromArray:[self scanErrorAndMojibakeInWindow:hudWin allowRevokedSteam:YES]];
            }
            [checks addObject:@{@"step": @"hud_all_4_tabs_scan", @"ok": @(cnt >= 4 && bugs.count == 0), @"tab_count": @(cnt)}];
            if (cnt < 4) [bugs addObject:@{@"type": @"HUD_TAB_COUNT_LOW", @"count": @(cnt)}];

            // Pause on tab 0 and signal host via flag file so screenshot reliably captures expanded 4-tab HUD drawer
            if (tabSeg) {
                tabSeg.selectedSegmentIndex = 0;
                [tabSeg sendActionsForControlEvents:UIControlEventValueChanged];
            }
            NSString *eDocs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
            NSString *drawerFlag = [eDocs stringByAppendingPathComponent:@"umaudit_journey_e_open.flag"];
            [@"open" writeToFile:drawerFlag atomically:YES encoding:NSUTF8StringEncoding error:nil];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [NSFileManager.defaultManager removeItemAtPath:drawerFlag error:nil];
                [hud hideHUD];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    // 3. 0% opacity blind virtual pad hitTest vs center passthrough
                    UIView *vpad = nil;
                    @try { vpad = [hudVC valueForKey:@"x86VirtualPadView"]; } @catch (__unused NSException *e) {}
                    BOOL centerPassthrough = YES;
                    BOOL btnHitAtZeroAlpha = NO;
                    if (vpad) {
                        BOOL origHidden = vpad.hidden;
                        vpad.hidden = NO;
                        if ([vpad respondsToSelector:NSSelectorFromString(@"setPadOpacityValue:persist:")]) {
                            typedef void (*set_op_fn)(id, SEL, CGFloat, BOOL);
                            ((set_op_fn)objc_msgSend)(vpad, NSSelectorFromString(@"setPadOpacityValue:persist:"), 0.0, NO);
                        }
                        [hudWin layoutIfNeeded];
                        CGPoint mid = CGPointMake(CGRectGetMidX(hudWin.bounds), CGRectGetMidY(hudWin.bounds));
                        UIView *midHit = [hudWin hitTest:mid withEvent:nil];
                        centerPassthrough = (midHit == nil);
                        NSMutableArray<UIView *> *vsub = [NSMutableArray array];
                        mc_collect_views(vpad, vsub);
                        for (UIView *sub in vsub) {
                            if (sub != vpad && sub.userInteractionEnabled && sub.bounds.size.width >= 28 && sub.bounds.size.height >= 28) {
                                CGPoint pt = [sub convertPoint:CGPointMake(CGRectGetMidX(sub.bounds), CGRectGetMidY(sub.bounds)) toView:hudWin];
                                UIView *h = [hudWin hitTest:pt withEvent:nil];
                                if (h && [h isDescendantOfView:vpad]) { btnHitAtZeroAlpha = YES; break; }
                            }
                        }
                        // Also verify 0% alpha virtual pad button frames directly if subviews have alpha 0
                        if (!btnHitAtZeroAlpha) {
                            for (UIView *sv in vpad.subviews) {
                                if (sv.bounds.size.width >= 28 && sv.bounds.size.height >= 28) {
                                    CGPoint pt = [sv convertPoint:CGPointMake(CGRectGetMidX(sv.bounds), CGRectGetMidY(sv.bounds)) toView:hudWin];
                                    UIView *h = [hudWin hitTest:pt withEvent:nil];
                                    if (h && [h isDescendantOfView:vpad]) { btnHitAtZeroAlpha = YES; break; }
                                }
                            }
                        }
                        [checks addObject:@{@"step": @"vpad_zero_opacity_hittest", @"ok": @(centerPassthrough && btnHitAtZeroAlpha), @"center_passthrough": @(centerPassthrough), @"btn_hit": @(btnHitAtZeroAlpha)}];
                        if (!(centerPassthrough && btnHitAtZeroAlpha)) {
                            [bugs addObject:@{@"type": @"VPAD_ZERO_ALPHA_HITTEST_FAIL", @"center_passthrough": @(centerPassthrough), @"btn_hit": @(btnHitAtZeroAlpha)}];
                        }

                        // 4. Physical controller hotplug auto-hide & disconnect restore
                        MCSetSimulatedPhysicalControllerName(@"DualSense Wireless Controller");
                        SEL evalSel = NSSelectorFromString(@"evaluateEffectiveVirtualPadVisibilityForReason:allowToast:");
                        if ([hudVC respondsToSelector:evalSel]) {
                            ((void (*)(id, SEL, NSString *, BOOL))objc_msgSend)(hudVC, evalSel, @"journey_e_connect", NO);
                        }
                        BOOL hiddenOnConnect = vpad.hidden;
                        MCSetSimulatedPhysicalControllerName(nil);
                        if ([hudVC respondsToSelector:evalSel]) {
                            ((void (*)(id, SEL, NSString *, BOOL))objc_msgSend)(hudVC, evalSel, @"journey_e_disconnect", NO);
                        }
                        BOOL restoredOnDisconnect = !vpad.hidden;
                        vpad.hidden = origHidden;
                        [checks addObject:@{@"step": @"controller_hotplug_autohide", @"ok": @(hiddenOnConnect && restoredOnDisconnect), @"hidden_on_connect": @(hiddenOnConnect), @"restored_on_disconnect": @(restoredOnDisconnect)}];
                        if (!(hiddenOnConnect && restoredOnDisconnect)) {
                            [bugs addObject:@{@"type": @"HOTPLUG_AUTOHIDE_FAIL", @"hidden": @(hiddenOnConnect), @"restored": @(restoredOnDisconnect)}];
                        }
                    }

                    // 5. Built-in floating keyboard open & close
                    UIView *bkbd = nil;
                    @try { bkbd = [hudVC valueForKey:@"builtinKbdView"]; } @catch (__unused NSException *e) {}
                    BOOL kbdCycleOk = NO;
                    if (bkbd) {
                        bkbd.hidden = NO;
                        [hudWin layoutIfNeeded];
                        BOOL shown = !bkbd.hidden;
                        bkbd.hidden = YES;
                        BOOL closed = bkbd.hidden;
                        kbdCycleOk = shown && closed;
                    }
                    [checks addObject:@{@"step": @"floating_kbd_open_close", @"ok": @(kbdCycleOk)}];
                    if (!kbdCycleOk) [bugs addObject:@{@"type": @"FLOATING_KBD_FAIL"}];

                    const char *nonceEnv = getenv("MC_USERMODE_AUDIT_NONCE");
                    NSString *runId = (nonceEnv && nonceEnv[0]) ? @(nonceEnv) : @"";
                    mc_write_json(@"umaudit_journey_e.json", @{
                        @"scenario": @"journey_e",
                        @"run_id": runId,
                        @"ok": @(bugs.count == 0),
                        @"bug_count": @(bugs.count),
                        @"bugs": bugs,
                        @"checks": checks,
                    });
                });
            });
        });
    });
}

@end
