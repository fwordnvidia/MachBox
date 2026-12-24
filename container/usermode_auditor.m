#import "usermode_auditor.h"
#import "unified_hud.h"
#import <objc/message.h>
#include <stdlib.h>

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
        // Skip internal UIKit scroll indicators and background decorations
        NSString *cls = NSStringFromClass(v.class);
        if ([cls hasPrefix:@"_UI"] && ![v isKindOfClass:UIButton.class] && ![v isKindOfClass:UILabel.class]) continue;

        if ([v isKindOfClass:UILabel.class]) {
            UILabel *lbl = (UILabel *)v;
            NSString *txt = lbl.text ?: @"";
            if (txt.length >= 2 && lbl.numberOfLines == 1 && !lbl.adjustsFontSizeToFitWidth &&
                lbl.lineBreakMode != NSLineBreakByTruncatingMiddle &&
                lbl.lineBreakMode != NSLineBreakByTruncatingHead) {
                CGSize intr = [lbl intrinsicContentSize];
                if (intr.width > 0 && lbl.bounds.size.width > 20 &&
                    intr.width > lbl.bounds.size.width + 4.0 &&
                    lbl.textAlignment != NSTextAlignmentCenter) {
                    // Ignore dynamic long status banners explicitly marked with tail truncation
                    if (![lbl.superview isKindOfClass:UIButton.class] &&
                        lbl.accessibilityIdentifier.length > 0 &&
                        [lbl.accessibilityIdentifier containsString:@"trunc_ok"]) {
                        continue;
                    }
                    // Ignore scrolling/cell titles wider than a compact cell only if superview is UITableViewCellContentView
                    BOOL inCell = [NSStringFromClass(lbl.superview.class) containsString:@"Cell"];
                    if (!inCell) {
                        CGRect winRect = [lbl convertRect:lbl.bounds toView:window];
                        [bugs addObject:@{
                            @"type": @"CLIPPED_TEXT",
                            @"view": cls,
                            @"text": txt.length > 60 ? [txt substringToIndex:60] : txt,
                            @"intrinsic_w": @(round(intr.width * 10) / 10.0),
                            @"bounds_w": @(round(lbl.bounds.size.width * 10) / 10.0),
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
                // Safe area overflow check (> 6pt outside safe frame while inside screen)
                if (CGRectIntersectsRect(winRect, window.bounds) &&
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

    // Sibling interactive button overlap check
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

static void mc_scroll_view_into_visible(UIView *target) {
    [target.window layoutIfNeeded];
    UIView *cur = target.superview;
    while (cur) {
        if ([cur isKindOfClass:UIScrollView.class]) {
            UIScrollView *sv = (UIScrollView *)cur;
            [sv.superview layoutIfNeeded];
            [sv layoutIfNeeded];
            CGRect r = [target convertRect:target.bounds toView:sv];
            CGFloat maxY = MAX(0.0, sv.contentSize.height - sv.bounds.size.height);
            if (maxY > 1.0) {
                CGFloat desiredY = MIN(maxY, MAX(0.0, CGRectGetMidY(r) - sv.bounds.size.height * 0.5));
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

static UIButton *mc_find_button_with_title(UIView *root, NSArray<NSString *> *substrings) {
    NSMutableArray<UIView *> *views = [NSMutableArray array];
    mc_collect_views(root, views);
    for (UIView *v in views) {
        if (![v isKindOfClass:UIButton.class]) continue;
        NSString *t = mc_safe_text_for_view(v);
        for (NSString *sub in substrings) {
            if ([t containsString:sub]) return (UIButton *)v;
        }
    }
    return nil;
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
        // Launcher home scan + Control Center real UISwitch toggle -> dismiss -> weakModal==nil -> reopen -> verify & restore
        [bugs addObjectsFromArray:[self scanLayoutAndClippingInWindow:win]];
        [bugs addObjectsFromArray:[self scanErrorAndMojibakeInWindow:win allowRevokedSteam:allowRevoked]];
        [bugs addObjectsFromArray:[self scanDeadJumpButtonsInView:win]];
        [checks addObject:@{@"step": @"launcher_home_scan", @"ok": @(bugs.count == 0)}];

        SEL openSel = NSSelectorFromString(@"openGraphicsSettingsAtTab:");
        if ([launcher respondsToSelector:openSel]) {
            ((void (*)(id, SEL, NSInteger))objc_msgSend)(launcher, openSel, 0);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIViewController *modal = mc_top_presented(launcher);
            __weak UIViewController *weakModal = (modal != launcher) ? modal : nil;
            if (!weakModal) {
                [bugs addObject:@{@"type": @"MODAL_OPEN_FAIL", @"modal": @"ControlCenter"}];
                finish();
                return;
            }
            UIWindow *mw = modal.view.window ?: win;
            [bugs addObjectsFromArray:[self scanLayoutAndClippingInView:modal.view referenceWindow:mw]];
            [bugs addObjectsFromArray:[self scanErrorAndMojibakeInWindow:mw allowRevokedSteam:allowRevoked]];
            [bugs addObjectsFromArray:[self scanDeadJumpButtonsInView:modal.view]];

            // Real UISwitch toggle persistence check across dismiss + dealloc + reopen
            UISwitch *sw = mc_find_first_switch(modal.view, 0);
            BOOL didToggleSwitch = NO;
            BOOL origSwitchOn = NO;
            if (sw) {
                mc_scroll_view_into_visible(sw);
                origSwitchOn = sw.isOn;
                didToggleSwitch = [self verifyHitTestAndTapControl:sw inWindow:mw bugs:bugs label:@"cc_persist_switch_toggle"];
                [checks addObject:@{
                    @"step": @"real_switch_toggle",
                    @"ok": @(didToggleSwitch),
                    @"orig_on": @(origSwitchOn),
                    @"toggled_on": @(sw.isOn),
                }];
            }

            // Close via real close button if present
            UIButton *closeBtn = mc_find_button_with_title(modal.view, @[@"关闭", @"Close", @"完成", @"Done"]);
            if (closeBtn) {
                [self verifyHitTestAndTapControl:closeBtn inWindow:mw bugs:bugs label:@"control_center_close"];
            } else {
                [modal dismissViewControllerAnimated:NO completion:nil];
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (launcher.presentedViewController) {
                    [launcher dismissViewControllerAnimated:NO completion:nil];
                }
                mc_check_dealloc_after(weakModal, @"ControlCenter", deallocChecks, bugs, ^{
                    if (!didToggleSwitch) {
                        [info addObject:@{@"note": @"no visible UISwitch in ControlCenter tab 0"}];
                        finish();
                        return;
                    }
                    // Reopen and assert persisted state matches toggled value, then restore cleanly
                    if ([launcher respondsToSelector:openSel]) {
                        ((void (*)(id, SEL, NSInteger))objc_msgSend)(launcher, openSel, 0);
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
                        UISwitch *sw2 = mc_find_first_switch(reopened.view, 0);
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
                            [bugs addObject:@{
                                @"type": @"REAL_CONTROL_PERSISTENCE",
                                @"expected_on": @(!origSwitchOn),
                                @"actual_on": @(sw2 ? sw2.isOn : NO),
                            }];
                        }
                        // Restore original switch value cleanly
                        if (sw2 && sw2.isOn != origSwitchOn) {
                            [sw2 setOn:origSwitchOn animated:NO];
                            [sw2 sendActionsForControlEvents:UIControlEventValueChanged];
                        }
                        UIButton *cb2 = mc_find_button_with_title(reopened.view, @[@"关闭", @"Close", @"完成", @"Done"]);
                        if (cb2) {
                            [self verifyHitTestAndTapControl:cb2 inWindow:rmw bugs:bugs label:@"control_center_reopen_close"];
                        } else {
                            [reopened dismissViewControllerAnimated:NO completion:nil];
                        }
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            if (launcher.presentedViewController) {
                                [launcher dismissViewControllerAnimated:NO completion:nil];
                            }
                            mc_check_dealloc_after(weakReopen, @"ControlCenter_Reopen", deallocChecks, bugs, finish);
                        });
                    });
                });
            });
        });
        return;
    }

    if ([scenario isEqualToString:@"journey_b"]) {
        SEL openSteamSel = NSSelectorFromString(@"openSteamStore");
        if ([launcher respondsToSelector:openSteamSel]) {
            ((void (*)(id, SEL))objc_msgSend)(launcher, openSteamSel);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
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
                BOOL verOk = [title containsString:@"v0.7"] && ![title containsString:@"v0.4.0"];
                [checks addObject:@{@"step": @"steam_store_dynamic_version", @"ok": @(verOk), @"title": title}];
                if (!verOk) [bugs addObject:@{@"type": @"STALE_VERSION", @"title": title}];
                NSString *lastErr = [modal valueForKey:@"ownedLastError"];
                if (lastErr.length && allowRevoked && [lastErr containsString:@"EResult=15"]) {
                    [info addObject:@{@"type": @"STEAM_REVOKED_SERVER_SIDE", @"detail": @"EResult=15"}];
                }
            } @catch (__unused NSException *e) {}

            // Deep check 1: stateless HTTPS pending auth foreground resume hook
            SEL resumeSel = NSSelectorFromString(@"auditSimulatePendingAuthForegroundResume");
            if ([modal respondsToSelector:resumeSel]) {
                id rObj = ((id (*)(id, SEL))objc_msgSend)(modal, resumeSel);
                NSDictionary *rDict = [rObj isKindOfClass:NSDictionary.class] ? (NSDictionary *)rObj : @{};
                BOOL rOk = [rDict[@"ok"] boolValue] && ![rDict[@"timer_leaked"] boolValue];
                [checks addObject:@{@"step": @"pending_auth_foreground_resume", @"ok": @(rOk), @"detail": rDict}];
                if (!rOk) {
                    [bugs addObject:@{@"type": @"AUTH_FOREGROUND_RESUME_FAIL", @"detail": rDict}];
                }
            }

            // Deep check 2: keyboard occlusion simulation in portrait/landscape on Steam Sign-In
            @try {
                UIView *authContainer = [modal valueForKey:@"authContainer"];
                UIScrollView *scroll = [modal valueForKey:@"authScrollView"];
                UITextField *passTf = [modal valueForKey:@"passField"];
                UIButton *submitBtn = [modal valueForKey:@"loginSubmitBtn"];
                if (scroll && authContainer && !authContainer.hidden) {
                    CGRect wb = mw.bounds;
                    BOOL isLandscape = wb.size.width > wb.size.height;
                    CGFloat kbFrac = isLandscape ? 0.42 : 0.32;
                    CGFloat kbH = round(wb.size.height * kbFrac);
                    CGRect kbFrame = CGRectMake(0, wb.size.height - kbH, wb.size.width, kbH);
                    NSDictionary *uInfo = @{UIKeyboardFrameEndUserInfoKey: [NSValue valueWithCGRect:kbFrame]};
                    [[NSNotificationCenter defaultCenter] postNotificationName:UIKeyboardWillChangeFrameNotification object:nil userInfo:uInfo];
                    [scroll layoutIfNeeded];
                    CGFloat insetBottom = scroll.contentInset.bottom;
                    BOOL scrollInsetOk = (insetBottom >= 40.0);
                    BOOL targetsExist = (passTf != nil && submitBtn != nil);
                    [checks addObject:@{
                        @"step": @"keyboard_occlusion_sim",
                        @"ok": @(scrollInsetOk && targetsExist),
                        @"landscape": @(isLandscape),
                        @"kb_height": @(kbH),
                        @"content_inset_bottom": @(insetBottom),
                    }];
                    if (!scrollInsetOk || !targetsExist) {
                        [bugs addObject:@{
                            @"type": @"KEYBOARD_OCCLUSION",
                            @"landscape": @(isLandscape),
                            @"kb_height": @(kbH),
                            @"content_inset_bottom": @(insetBottom),
                        }];
                    }
                    [[NSNotificationCenter defaultCenter] postNotificationName:UIKeyboardWillHideNotification object:nil userInfo:nil];
                } else {
                    [info addObject:@{@"step": @"keyboard_occlusion_sim", @"note": @"already signed in; authContainer hidden"}];
                }
            } @catch (__unused NSException *e) {}

            UIButton *closeBtn = mc_find_button_with_title(modal.view, @[@"关闭", @"Close"]);
            if (closeBtn) {
                [self verifyHitTestAndTapControl:closeBtn inWindow:mw bugs:bugs label:@"steam_store_close"];
            } else {
                [modal dismissViewControllerAnimated:NO completion:nil];
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (launcher.presentedViewController) {
                    [launcher dismissViewControllerAnimated:NO completion:nil];
                }
                mc_check_dealloc_after(weakModal, @"SteamStore", deallocChecks, bugs, finish);
            });
        });
        return;
    }

    if ([scenario isEqualToString:@"journey_c"]) {
        SEL svSel = NSSelectorFromString(@"openSaveVaultForSelectedGame");
        if ([launcher respondsToSelector:svSel]) {
            ((void (*)(id, SEL))objc_msgSend)(launcher, svSel);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIViewController *modal = mc_top_presented(launcher);
            __weak UIViewController *weakModal = (modal != launcher) ? modal : nil;
            if (weakModal) {
                UIWindow *mw = modal.view.window ?: win;
                [bugs addObjectsFromArray:[self scanLayoutAndClippingInWindow:mw]];
                [bugs addObjectsFromArray:[self scanErrorAndMojibakeInWindow:mw allowRevokedSteam:allowRevoked]];
                [checks addObject:@{@"step": @"save_vault_modal_scan", @"ok": @YES}];
                UIButton *closeBtn = mc_find_button_with_title(modal.view, @[@"关闭", @"Close", @"取消", @"Cancel"]);
                if (closeBtn) {
                    [self verifyHitTestAndTapControl:closeBtn inWindow:mw bugs:bugs label:@"save_vault_close"];
                } else {
                    [modal dismissViewControllerAnimated:NO completion:nil];
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (launcher.presentedViewController) [launcher dismissViewControllerAnimated:NO completion:nil];
                    mc_check_dealloc_after(weakModal, @"SaveVault", deallocChecks, bugs, finish);
                });
            } else {
                [info addObject:@{@"step": @"save_vault_open", @"note": @"no modal presented (alert/empty selection)"}];
                finish();
            }
        });
        return;
    }

    if ([scenario isEqualToString:@"journey_d"]) {
        // Workshop modal open/scan/dealloc
        Class wsCls = NSClassFromString(@"MCSteamWorkshopViewController");
        if (!wsCls) {
            [bugs addObject:@{@"type": @"MISSING_CLASS", @"class": @"MCSteamWorkshopViewController"}];
            finish();
            return;
        }
        UIViewController *ws = [wsCls new];
        @try {
            [ws setValue:@(646570u) forKey:@"appId"];
            [ws setValue:@"Slay the Spire (Audit)" forKey:@"gameTitle"];
        } @catch (__unused NSException *e) {}
        ws.modalPresentationStyle = UIModalPresentationFormSheet;
        [launcher presentViewController:ws animated:NO completion:^{
            __weak UIViewController *weakModal = ws;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UIWindow *mw = ws.view.window ?: win;
                [bugs addObjectsFromArray:[self scanLayoutAndClippingInView:ws.view referenceWindow:mw]];
                [bugs addObjectsFromArray:[self scanErrorAndMojibakeInWindow:mw allowRevokedSteam:allowRevoked]];
                [checks addObject:@{@"step": @"workshop_modal_scan", @"ok": @YES}];
                UIButton *closeBtn = mc_find_button_with_title(ws.view, @[@"关闭", @"Close"]);
                if (closeBtn) {
                    [self verifyHitTestAndTapControl:closeBtn inWindow:mw bugs:bugs label:@"workshop_close"];
                } else {
                    [ws dismissViewControllerAnimated:NO completion:nil];
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (launcher.presentedViewController) [launcher dismissViewControllerAnimated:NO completion:nil];
                    mc_check_dealloc_after(weakModal, @"Workshop", deallocChecks, bugs, finish);
                });
            });
        }];
        return;
    }

    if ([scenario isEqualToString:@"journey_e"]) {
        UIWindowScene *ws = win.windowScene;
        MCUnifiedHUDController *hud = [MCUnifiedHUDController shared];
        if (ws) {
            [hud attachToWindowScene:ws
                          engineKind:MB_ENGINE_X86_MADEIRA
                              gameId:@"umaudit_x86"
                           gameTitle:@"Audit x86"
                          workingDir:NSTemporaryDirectory()
                             modeStr:@"x86"];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [hud presentSteamFriendsTabForSelftest];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    for (UIWindow *w in ws.windows) {
                        if (w.hidden || w.alpha <= 0.01) continue;
                        [bugs addObjectsFromArray:[self scanLayoutAndClippingInWindow:w]];
                        [bugs addObjectsFromArray:[self scanErrorAndMojibakeInWindow:w allowRevokedSteam:allowRevoked]];
                    }
                    [checks addObject:@{@"step": @"hud_x86_friends_scan", @"ok": @(bugs.count == 0)}];
                    [hud detachHUD];
                    finish();
                });
            });
            return;
        }
        finish();
        return;
    }

    if ([scenario isEqualToString:@"journey_f"]) {
        [bugs addObjectsFromArray:[self scanLayoutAndClippingInWindow:win]];
        [bugs addObjectsFromArray:[self scanErrorAndMojibakeInWindow:win allowRevokedSteam:allowRevoked]];
        // Verify Bloodborne directory exists without disrupting launcher
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
        NSString *bbDir = [docs stringByAppendingPathComponent:@"Games/Bloodborne"];
        BOOL bbExists = [NSFileManager.defaultManager fileExistsAtPath:bbDir];
        [checks addObject:@{@"step": @"bloodborne_present", @"ok": @(bbExists)}];
        if (!bbExists) [bugs addObject:@{@"type": @"MISSING_GAME", @"game": @"Bloodborne"}];
        finish();
        return;
    }

    if ([scenario isEqualToString:@"cleanup_probe"]) {
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
        NSString *probeDir = [docs stringByAppendingPathComponent:@"Games/DenuvoProbe"];
        NSString *ticket = [docs stringByAppendingPathComponent:@".boot_ticket.json"];
        NSFileManager *fm = NSFileManager.defaultManager;
        BOOL removedProbe = NO;
        if ([fm fileExistsAtPath:probeDir]) {
            removedProbe = [fm removeItemAtPath:probeDir error:nil];
        }
        BOOL removedTicket = NO;
        if ([fm fileExistsAtPath:ticket]) {
            removedTicket = [fm removeItemAtPath:ticket error:nil];
        }
        [info addObject:@{@"removed_probe": @(removedProbe), @"removed_ticket": @(removedTicket)}];
        finish();
        return;
    }

    [info addObject:@{@"note": @"unknown scenario"}];
    finish();
}

@end
