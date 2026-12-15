// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#if defined(MACHBOX_QA_BUILD) && MACHBOX_QA_BUILD

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dirent.h>
#import <dlfcn.h>
#import <math.h>
#import <pthread.h>
#import <unistd.h>

#import "touch_mouse_controller.h"
#import "unified_hud.h"
#import "builtin_soft_kbd.h"
#import "steam_store_ui.h"

extern char *machbox_qa_run_mock_steam_download_cycles_json(const char *out_dir, int cycles, int files_per_cycle);
extern void machbox_free_string(char *ptr);

@interface MCTouchMouseController (MachBoxQA)
- (void)qaSetInjectCallback:(int32_t (*)(uint32_t kind, int32_t x, int32_t y, uint32_t flags))fn;
- (BOOL)qaIsLeftDown;
- (BOOL)qaIsRightDown;
@end

@interface MCQATouch : NSObject
@property (nonatomic, assign) UITouchPhase phase;
@property (nonatomic, assign) NSTimeInterval timestamp;
@property (nonatomic, assign) CGPoint windowPoint;
@property (nonatomic, weak) UIView *targetView;
@end

@implementation MCQATouch
- (CGPoint)locationInView:(UIView *)view {
    if (!view || !self.targetView) return self.windowPoint;
    if (view == self.targetView) return self.windowPoint;
    return [self.targetView convertPoint:self.windowPoint toView:view];
}
@end

@interface MCQAEvent : NSObject
@property (nonatomic, assign) UIEventType type;
@property (nonatomic, strong) NSSet<MCQATouch *> *allQATouches;
@end

@implementation MCQAEvent
- (NSSet *)allTouches {
    return self.allQATouches;
}
- (NSSet *)touchesForView:(__unused UIView *)view {
    return self.allQATouches;
}
@end

#if TARGET_OS_SIMULATOR
typedef struct {
    uint32_t kind;
    int32_t x;
    int32_t y;
} MCQAInjectEvent;

static pthread_mutex_t gQAInjectMu = PTHREAD_MUTEX_INITIALIZER;
static MCQAInjectEvent gQAInjectLog[4096];
static int gQAInjectCount = 0;

static void mc_qa_reset_inject_log(void) {
    pthread_mutex_lock(&gQAInjectMu);
    gQAInjectCount = 0;
    pthread_mutex_unlock(&gQAInjectMu);
}

static int32_t mc_qa_inject_recorder(uint32_t kind, int32_t x, int32_t y, __unused uint32_t flags) {
    pthread_mutex_lock(&gQAInjectMu);
    if (gQAInjectCount < 4096) {
        gQAInjectLog[gQAInjectCount++] = (MCQAInjectEvent){kind, x, y};
    }
    pthread_mutex_unlock(&gQAInjectMu);
    return 0;
}

static int mc_qa_inject_count(void) {
    pthread_mutex_lock(&gQAInjectMu);
    int c = gQAInjectCount;
    pthread_mutex_unlock(&gQAInjectMu);
    return c;
}

static void mc_qa_count_buttons(int *leftDowns, int *leftUps, int *rightDowns, int *rightUps) {
    int ld = 0, lu = 0, rd = 0, ru = 0;
    pthread_mutex_lock(&gQAInjectMu);
    for (int i = 0; i < gQAInjectCount; i++) {
        uint32_t k = gQAInjectLog[i].kind;
        if (k == MACHBOX_MOUSE_EV_LEFT_DOWN) ld++;
        else if (k == MACHBOX_MOUSE_EV_LEFT_UP) lu++;
        else if (k == MACHBOX_MOUSE_EV_RIGHT_DOWN) rd++;
        else if (k == MACHBOX_MOUSE_EV_RIGHT_UP) ru++;
    }
    pthread_mutex_unlock(&gQAInjectMu);
    if (leftDowns) *leftDowns = ld;
    if (leftUps) *leftUps = lu;
    if (rightDowns) *rightDowns = rd;
    if (rightUps) *rightUps = ru;
}

static int mc_qa_count_open_fds(void) {
    DIR *d = opendir("/dev/fd");
    if (!d) return -1;
    int count = 0;
    struct dirent *ent = NULL;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.') continue;
        count++;
    }
    closedir(d);
    return count;
}
#endif

static void mc_qa_spin_runloop(NSTimeInterval seconds) {
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while ([until timeIntervalSinceNow] > 0) {
        @autoreleasepool {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.015]];
        }
    }
}

#if TARGET_OS_SIMULATOR
static void mc_qa_seed_mock_games_if_needed(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *gamesDir = [docs stringByAppendingPathComponent:@"Games"];
    [NSFileManager.defaultManager createDirectoryAtPath:gamesDir withIntermediateDirectories:YES attributes:nil error:nil];
    for (int i = 1; i <= 6; i++) {
        NSString *gdir = [gamesDir stringByAppendingPathComponent:[NSString stringWithFormat:@"qa_game_%d", i]];
        NSString *mp = [gdir stringByAppendingPathComponent:@"game_manifest.json"];
        if (![NSFileManager.defaultManager fileExistsAtPath:mp]) {
            [NSFileManager.defaultManager createDirectoryAtPath:gdir withIntermediateDirectories:YES attributes:nil error:nil];
            NSDictionary *man = @{
                @"id": [NSString stringWithFormat:@"qa_game_%d", i],
                @"name": [NSString stringWithFormat:@"QA Mock Game %d", i],
                @"tier": (i % 2 == 0) ? @"L1" : @"L4",
                @"execution_mode": (i % 2 == 0) ? @"arm_native" : @"x86_madeira",
                @"requires_p12_signing": @(NO),
            };
            NSData *d = [NSJSONSerialization dataWithJSONObject:man options:NSJSONWritingPrettyPrinted error:nil];
            [d writeToFile:mp atomically:YES];
        }
    }
}
#endif

#if TARGET_OS_SIMULATOR
static BOOL mc_qa_verify_kbd_buttons_layout(MCBuiltinFloatingKeyboardView *kb, UIView *hostView, NSString **outErr) {
    if (!kb || !hostView) {
        if (outErr) *outErr = @"kb or hostView nil";
        return NO;
    }
    CGRect safe = hostView.safeAreaLayoutGuide.layoutFrame;
    CGRect kf = [kb convertRect:kb.bounds toView:hostView];
    if (!CGRectContainsRect(CGRectInset(safe, -2.0, -2.0), kf)) {
        if (outErr) *outErr = [NSString stringWithFormat:@"kb frame %@ outside safe %@", NSStringFromCGRect(kf), NSStringFromCGRect(safe)];
        return NO;
    }
    NSMutableArray<UIButton *> *buttons = [NSMutableArray array];
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:kb];
    while (queue.count) {
        UIView *cur = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if ([cur isKindOfClass:UIButton.class]) {
            [buttons addObject:(UIButton *)cur];
        }
        [queue addObjectsFromArray:cur.subviews];
    }
    if (buttons.count < 30) {
        if (outErr) *outErr = [NSString stringWithFormat:@"unexpected button count %lu", (unsigned long)buttons.count];
        return NO;
    }
    for (UIButton *b in buttons) {
        if (b.bounds.size.width < 18.0 || b.bounds.size.height < 18.0) {
            if (outErr) *outErr = [NSString stringWithFormat:@"clipped button '%@' bounds=%@", b.configuration.title ?: b.currentTitle, NSStringFromCGRect(b.bounds)];
            return NO;
        }
        if (b.titleLabel && b.titleLabel.text.length && b.titleLabel.numberOfLines != 1) {
            if (outErr) *outErr = [NSString stringWithFormat:@"button '%@' numberOfLines=%ld", b.titleLabel.text, (long)b.titleLabel.numberOfLines];
            return NO;
        }
    }
    return YES;
}
#endif

static void mc_qa_write_result_json(NSDictionary *report) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *outPath = [docs stringByAppendingPathComponent:@"machbox_qa_result.json"];
    NSData *d = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:nil];
    [d writeToFile:outPath atomically:YES];
    NSLog(@"[MCQA] RESULT_PATH=%@ ok=%@", outPath, report[@"ok"]);
}

#if TARGET_OS_SIMULATOR
static void mc_qa_run_full_suite(UIWindow *mainWindow) {
    UINavigationController *nav = (UINavigationController *)mainWindow.rootViewController;
    UIViewController *libVC = [nav isKindOfClass:UINavigationController.class] ? nav.viewControllers.firstObject : nil;
    NSMutableDictionary *report = [NSMutableDictionary dictionary];
    report[@"model"] = UIDevice.currentDevice.model ?: @"iOS";
    report[@"bounds"] = NSStringFromCGRect(mainWindow.bounds);
    report[@"safe_area"] = NSStringFromCGRect(mainWindow.safeAreaLayoutGuide.layoutFrame);

    // Wait for cold-boot async library scan
    mc_qa_spin_runloop(0.9);
    UICollectionView *cv = nil;
    @try { cv = [libVC valueForKey:@"collectionView"]; } @catch (__unused NSException *e) {}
    NSInteger initialItems = cv ? [cv numberOfItemsInSection:0] : -1;
    report[@"cold_lobby_items"] = @(initialItems);

    int fdBaseline = mc_qa_count_open_fds();
    report[@"fd_baseline"] = @(fdBaseline);

    // --- Hold stage support for host visual screenshot inspection ---
    const char *holdStageC = getenv("MACHBOX_QA_HOLD_STAGE");
    NSString *holdStage = holdStageC ? @(holdStageC) : @"";
    if ([holdStage isEqualToString:@"lobby"]) {
        report[@"ok"] = @(initialItems > 0);
        mc_qa_write_result_json(report);
        return;
    }

    // --- Scenario A: Touch Cancel & Stuck Button Stress ---
    BOOL touchOk = YES;
    NSString *touchErr = @"";
    Class hostCls = NSClassFromString(@"MCMadeiraHostViewController");
    UIViewController *hostVC = [hostCls new];
    hostVC.view.frame = mainWindow.bounds;
    [hostVC.view setNeedsLayout];
    [hostVC.view layoutIfNeeded];
    ((void (*)(id, SEL))objc_msgSend)(hostVC, NSSelectorFromString(@"layoutMetalViewForCurrentSurface"));
    UIView *metalView = [hostVC valueForKey:@"metalView"];

    MCTouchMouseController *tm = [MCTouchMouseController shared];
    [tm qaSetInjectCallback:mc_qa_inject_recorder];
    [tm configureForGameId:@"qa_touch" workingDir:nil defaultMode:MB_TOUCH_MOUSE_DIRECT_TAP madeiraHandle:NULL];
    [tm setMode:MB_TOUCH_MOUSE_DIRECT_TAP persistForGameId:nil workingDir:nil];
    [tm qaSetInjectCallback:mc_qa_inject_recorder];
    CGSize guestSz = CGSizeMake(1280, 720);

    // A1: Direct tap -> drag -> touchesCancelled
    mc_qa_reset_inject_log();
    MCQATouch *t1 = [MCQATouch new];
    t1.targetView = metalView; t1.windowPoint = CGPointMake(220, 180); t1.phase = UITouchPhaseBegan; t1.timestamp = 10.0;
    MCQAEvent *ev1 = [MCQAEvent new]; ev1.type = UIEventTypeTouches; ev1.allQATouches = [NSSet setWithObject:t1];
    [tm handleTouchesBegan:(NSSet *)[NSSet setWithObject:t1] withEvent:(UIEvent *)ev1 inView:metalView guestSize:guestSz madeiraHandle:NULL];
    t1.windowPoint = CGPointMake(280, 210); t1.phase = UITouchPhaseMoved; t1.timestamp = 10.05;
    [tm handleTouchesMoved:(NSSet *)[NSSet setWithObject:t1] withEvent:(UIEvent *)ev1 inView:metalView guestSize:guestSz madeiraHandle:NULL];
    t1.phase = UITouchPhaseCancelled; t1.timestamp = 10.08;
    [tm handleTouchesCancelled:(NSSet *)[NSSet setWithObject:t1] withEvent:(UIEvent *)ev1 inView:metalView guestSize:guestSz madeiraHandle:NULL];
    int ld = 0, lu = 0, rd = 0, ru = 0;
    mc_qa_count_buttons(&ld, &lu, &rd, &ru);
    if (ld != lu || [tm qaIsLeftDown] || [tm qaIsRightDown]) {
        touchOk = NO; touchErr = [NSString stringWithFormat:@"A1 stuck left: ld=%d lu=%d", ld, lu];
    }

    // A2: Long press 650ms right click -> touchesCancelled
    if (touchOk) {
        mc_qa_reset_inject_log();
        MCQATouch *t2 = [MCQATouch new];
        t2.targetView = metalView; t2.windowPoint = CGPointMake(240, 190); t2.phase = UITouchPhaseBegan; t2.timestamp = 11.0;
        MCQAEvent *ev2 = [MCQAEvent new]; ev2.type = UIEventTypeTouches; ev2.allQATouches = [NSSet setWithObject:t2];
        [tm handleTouchesBegan:(NSSet *)[NSSet setWithObject:t2] withEvent:(UIEvent *)ev2 inView:metalView guestSize:guestSz madeiraHandle:NULL];
        mc_qa_spin_runloop(0.72);
        t2.phase = UITouchPhaseCancelled; t2.timestamp = 11.72;
        [tm handleTouchesCancelled:(NSSet *)[NSSet setWithObject:t2] withEvent:(UIEvent *)ev2 inView:metalView guestSize:guestSz madeiraHandle:NULL];
        mc_qa_count_buttons(&ld, &lu, &rd, &ru);
        if (rd != 1 || ru != 1 || [tm qaIsLeftDown] || [tm qaIsRightDown]) {
            touchOk = NO; touchErr = [NSString stringWithFormat:@"A2 longpress cancel failed: ld=%d lu=%d rd=%d ru=%d", ld, lu, rd, ru];
        }
    }

    // A3: 10x <8ms rapid taps + A4: 2-finger scroll partial lift + A5: 3-finger interruption
    if (touchOk) {
        mc_qa_reset_inject_log();
        for (int k = 0; k < 10; k++) {
            MCQATouch *tk = [MCQATouch new];
            tk.targetView = metalView; tk.windowPoint = CGPointMake(200 + k * 25, 160);
            tk.phase = UITouchPhaseBegan; tk.timestamp = 12.0 + k * 0.30;
            MCQAEvent *evk = [MCQAEvent new]; evk.allQATouches = [NSSet setWithObject:tk];
            [tm handleTouchesBegan:(NSSet *)[NSSet setWithObject:tk] withEvent:(UIEvent *)evk inView:metalView guestSize:guestSz madeiraHandle:NULL];
            tk.phase = UITouchPhaseEnded; tk.timestamp += 0.005;
            [tm handleTouchesEnded:(NSSet *)[NSSet setWithObject:tk] withEvent:(UIEvent *)evk inView:metalView guestSize:guestSz madeiraHandle:NULL];
        }
        mc_qa_count_buttons(&ld, &lu, &rd, &ru);
        if (ld != 10 || lu != 10 || [tm qaIsLeftDown]) {
            touchOk = NO; touchErr = [NSString stringWithFormat:@"A3 rapid taps mismatch: ld=%d lu=%d", ld, lu];
        }
    }
    if (touchOk) {
        mc_qa_reset_inject_log();
        MCQATouch *f1 = [MCQATouch new]; f1.targetView = metalView; f1.windowPoint = CGPointMake(240, 180); f1.phase = UITouchPhaseBegan; f1.timestamp = 20.0;
        MCQATouch *f2 = [MCQATouch new]; f2.targetView = metalView; f2.windowPoint = CGPointMake(280, 180); f2.phase = UITouchPhaseBegan; f2.timestamp = 20.0;
        MCQATouch *f3 = [MCQATouch new]; f3.targetView = metalView; f3.windowPoint = CGPointMake(320, 180); f3.phase = UITouchPhaseBegan; f3.timestamp = 20.01;
        MCQAEvent *ev1 = [MCQAEvent new]; ev1.type = UIEventTypeTouches; ev1.allQATouches = [NSSet setWithObject:f1];
        [tm handleTouchesBegan:(NSSet *)[NSSet setWithObject:f1] withEvent:(UIEvent *)ev1 inView:metalView guestSize:guestSz madeiraHandle:NULL];
        MCQAEvent *ev3 = [MCQAEvent new]; ev3.type = UIEventTypeTouches; ev3.allQATouches = [NSSet setWithObjects:f1, f2, f3, nil];
        ((void (*)(id, SEL, id))objc_msgSend)(mainWindow, NSSelectorFromString(@"mc_handleTouchEventForWakeAndCancel:"), ev3);
        [tm handleTouchesBegan:(NSSet *)[NSSet setWithObjects:f2, f3, nil] withEvent:(UIEvent *)ev3 inView:metalView guestSize:guestSz madeiraHandle:NULL];
        f1.phase = UITouchPhaseEnded; f2.phase = UITouchPhaseEnded; f3.phase = UITouchPhaseEnded;
        ((void (*)(id, SEL, id))objc_msgSend)(mainWindow, NSSelectorFromString(@"mc_handleTouchEventForWakeAndCancel:"), ev3);
        [tm handleTouchesEnded:(NSSet *)[NSSet setWithObjects:f1, f2, f3, nil] withEvent:(UIEvent *)ev3 inView:metalView guestSize:guestSz madeiraHandle:NULL];
        if ([tm qaIsLeftDown] || [tm qaIsRightDown]) {
            touchOk = NO; touchErr = @"A5 3-finger wake left button down";
        }
    }

    // A6: Relative touch handler cancel suppresses delayed 100ms click
    if (touchOk) {
        [tm setMode:MB_TOUCH_MOUSE_TRACKPAD_DRAG persistForGameId:nil workingDir:nil];
        mc_qa_reset_inject_log();
        MCQATouch *tr = [MCQATouch new]; tr.targetView = metalView; tr.windowPoint = CGPointMake(240, 180); tr.phase = UITouchPhaseBegan; tr.timestamp = 21.0;
        MCQAEvent *evr = [MCQAEvent new]; evr.allQATouches = [NSSet setWithObject:tr];
        [tm handleTouchesBegan:(NSSet *)[NSSet setWithObject:tr] withEvent:(UIEvent *)evr inView:metalView guestSize:guestSz madeiraHandle:NULL];
        tr.phase = UITouchPhaseEnded; tr.timestamp = 21.02;
        [tm handleTouchesEnded:(NSSet *)[NSSet setWithObject:tr] withEvent:(UIEvent *)evr inView:metalView guestSize:guestSz madeiraHandle:NULL];
        tr.phase = UITouchPhaseCancelled;
        [tm handleTouchesCancelled:(NSSet *)[NSSet setWithObject:tr] withEvent:(UIEvent *)evr inView:metalView guestSize:guestSz madeiraHandle:NULL];
        mc_qa_spin_runloop(0.18);
        mc_qa_count_buttons(&ld, &lu, &rd, &ru);
        if (ld != 0 || rd != 0 || [tm qaIsLeftDown]) {
            touchOk = NO; touchErr = [NSString stringWithFormat:@"A6 cancelled relative fired delayed click: ld=%d rd=%d", ld, rd];
        }
        [tm setMode:MB_TOUCH_MOUSE_DIRECT_TAP persistForGameId:nil workingDir:nil];
    }
    report[@"scenario_a_touch_ok"] = @(touchOk);
    report[@"scenario_a_touch_err"] = touchErr;

    // --- Attach HUD onto windowScene for Scenario B & C ---
    [[MCUnifiedHUDController shared] attachToWindowScene:mainWindow.windowScene
                                              engineKind:MB_ENGINE_X86_MADEIRA
                                                  gameId:@"qa_touch"
                                               gameTitle:@"QA Mock"
                                              workingDir:@""
                                                 modeStr:@"x86_madeira"];
    mc_qa_spin_runloop(0.1);
    UIViewController *hudVC = [[MCUnifiedHUDController shared] valueForKey:@"hudVC"];
    MCBuiltinFloatingKeyboardView *bkbd = [hudVC valueForKey:@"builtinKbdView"];

    if ([holdStage isEqualToString:@"hud_expanded"]) {
        [[MCUnifiedHUDController shared] showHUD];
        mc_qa_spin_runloop(0.15);
        report[@"ok"] = @(YES);
        mc_qa_write_result_json(report);
        return;
    }

    // --- Scenario B: 20x Keyboard Toggle + Rotation + Builtin Floating KBD Zero-Drift ---
    CGRect baseMetalFrame = metalView.frame;
    BOOL kbdOk = YES;
    NSString *kbdErr = @"";
    for (int iter = 0; iter < 20; iter++) {
        CGRect kbEnd = CGRectMake(0, mainWindow.bounds.size.height - 200.0, mainWindow.bounds.size.width, 200.0);
        [NSNotificationCenter.defaultCenter postNotificationName:UIKeyboardWillShowNotification object:nil userInfo:@{}];
        [NSNotificationCenter.defaultCenter postNotificationName:UIKeyboardWillChangeFrameNotification
                                                          object:nil
                                                        userInfo:@{UIKeyboardFrameEndUserInfoKey: [NSValue valueWithCGRect:kbEnd], UIKeyboardAnimationDurationUserInfoKey: @(0.0)}];
        mc_qa_spin_runloop(0.015);
        [NSNotificationCenter.defaultCenter postNotificationName:MCBuiltinKeyboardSetVisibleNotification
                                                          object:nil
                                                        userInfo:@{@"visible": @(YES), @"reason": @"qa_cycle"}];
        mc_qa_spin_runloop(0.02);
        if (iter == 0) {
            NSString *bErr = nil;
            if (!mc_qa_verify_kbd_buttons_layout(bkbd, hudVC.view, &bErr)) {
                kbdOk = NO; kbdErr = bErr ?: @"kb layout invalid";
            }
        }
        [NSNotificationCenter.defaultCenter postNotificationName:UIKeyboardWillHideNotification
                                                          object:nil
                                                        userInfo:@{UIKeyboardAnimationDurationUserInfoKey: @(0.0)}];
        [NSNotificationCenter.defaultCenter postNotificationName:MCBuiltinKeyboardSetVisibleNotification
                                                          object:nil
                                                        userInfo:@{@"visible": @(NO), @"reason": @"qa_hide"}];
        ((void (*)(id, SEL))objc_msgSend)(hostVC, NSSelectorFromString(@"layoutMetalViewForCurrentSurface"));
        mc_qa_spin_runloop(0.015);
    }
    double driftX = fabs(metalView.frame.origin.x - baseMetalFrame.origin.x);
    double driftY = fabs(metalView.frame.origin.y - baseMetalFrame.origin.y);
    double driftW = fabs(metalView.frame.size.width - baseMetalFrame.size.width);
    double driftH = fabs(metalView.frame.size.height - baseMetalFrame.size.height);
    if (!CGAffineTransformIsIdentity(metalView.transform) || driftX > 0.01 || driftY > 0.01 || driftW > 0.01 || driftH > 0.01) {
        kbdOk = NO;
        kbdErr = [NSString stringWithFormat:@"metalView drift=(%.2f,%.2f,%.2f,%.2f) identity=%d",
                  driftX, driftY, driftW, driftH, (int)CGAffineTransformIsIdentity(metalView.transform)];
    }
    report[@"scenario_b_kbd_ok"] = @(kbdOk);
    report[@"scenario_b_kbd_err"] = kbdErr;
    report[@"scenario_b_drift_max_pt"] = @(MAX(MAX(driftX, driftY), MAX(driftW, driftH)));

    if ([holdStage isEqualToString:@"kbd_floating"]) {
        [NSNotificationCenter.defaultCenter postNotificationName:MCBuiltinKeyboardSetVisibleNotification
                                                          object:nil
                                                        userInfo:@{@"visible": @(YES), @"reason": @"qa_shot"}];
        mc_qa_spin_runloop(0.15);
        report[@"ok"] = @(YES);
        mc_qa_write_result_json(report);
        return;
    }

    // --- Scenario C: HUD Safe-Area Edge-Docking & 3-Finger Wake ---
    BOOL hudOk = YES;
    NSString *hudErr = @"";
    UIView *capsule = [hudVC valueForKey:@"unifiedCapsuleView"];
    UIView *edgeHandle = [hudVC valueForKey:@"edgeHandleView"];
    NSLayoutConstraint *capTrail = [hudVC valueForKey:@"capsuleTrailingConstraint"];
    NSLayoutConstraint *capTop = [hudVC valueForKey:@"capsuleTopConstraint"];
    CGFloat corners[4][2] = {{-9999, -9999}, {9999, -9999}, {-9999, 9999}, {9999, 9999}};
    for (int ci = 0; ci < 4; ci++) {
        capTrail.constant = corners[ci][0];
        capTop.constant = corners[ci][1];
        [hudVC.view setNeedsLayout];
        [hudVC.view layoutIfNeeded];
        CGRect safe = hudVC.view.safeAreaLayoutGuide.layoutFrame;
        if (!CGRectContainsRect(CGRectInset(safe, -2.0, -2.0), capsule.frame)) {
            hudOk = NO; hudErr = [NSString stringWithFormat:@"corner %d capsule %@ outside %@", ci, NSStringFromCGRect(capsule.frame), NSStringFromCGRect(safe)];
            break;
        }
    }
    // Dock to right edge & check edgeHandle inside safe area
    [hudVC setValue:@(YES) forKey:@"edgeDocked"];
    [hudVC setValue:@(NO) forKey:@"edgeDockedLeft"];
    ((void (*)(id, SEL))objc_msgSend)(hudVC, NSSelectorFromString(@"refreshOverlayVisibilityState"));
    [hudVC.view setNeedsLayout];
    [hudVC.view layoutIfNeeded];
    if (!CGRectContainsRect(CGRectInset(hudVC.view.safeAreaLayoutGuide.layoutFrame, -2.0, -2.0), edgeHandle.frame)) {
        hudOk = NO; hudErr = @"edgeHandle outside safeArea";
    }
    if ([holdStage isEqualToString:@"hud_docked"]) {
        report[@"ok"] = @(YES);
        mc_qa_write_result_json(report);
        return;
    }

    // Full hide -> verify 1/2-finger passthrough -> 3-finger wake without stray clicks or kbd toggle
    [[MCUnifiedHUDController shared] setFullHidden:YES];
    mc_qa_spin_runloop(0.05);
    UIWindow *hudWin = [[MCUnifiedHUDController shared] valueForKey:@"window"];
    UIView *hitCenter = [hudWin hitTest:CGPointMake(mainWindow.bounds.size.width * 0.5, mainWindow.bounds.size.height * 0.5) withEvent:nil];
    if (hitCenter != nil) {
        hudOk = NO; hudErr = @"fullHidden passthrough hitTest non-nil";
    }
    mc_qa_reset_inject_log();
    MCQATouch *w1 = [MCQATouch new]; w1.targetView = mainWindow; w1.windowPoint = CGPointMake(200, 180); w1.phase = UITouchPhaseBegan; w1.timestamp = 30.0;
    MCQATouch *w2 = [MCQATouch new]; w2.targetView = mainWindow; w2.windowPoint = CGPointMake(240, 180); w2.phase = UITouchPhaseBegan; w2.timestamp = 30.0;
    MCQATouch *w3 = [MCQATouch new]; w3.targetView = mainWindow; w3.windowPoint = CGPointMake(280, 180); w3.phase = UITouchPhaseBegan; w3.timestamp = 30.0;
    MCQAEvent *wev = [MCQAEvent new]; wev.type = UIEventTypeTouches; wev.allQATouches = [NSSet setWithObjects:w1, w2, w3, nil];
    ((void (*)(id, SEL, id))objc_msgSend)(mainWindow, NSSelectorFromString(@"mc_handleTouchEventForWakeAndCancel:"), wev);
    w1.phase = UITouchPhaseEnded; w2.phase = UITouchPhaseEnded; w3.phase = UITouchPhaseEnded;
    ((void (*)(id, SEL, id))objc_msgSend)(mainWindow, NSSelectorFromString(@"mc_handleTouchEventForWakeAndCancel:"), wev);
    mc_qa_spin_runloop(0.05);
    if ([MCUnifiedHUDController shared].isFullHidden || [[MCUnifiedHUDController shared] isBuiltinKeyboardVisible] || mc_qa_inject_count() != 0) {
        hudOk = NO; hudErr = [NSString stringWithFormat:@"3-finger wake mismatch: hidden=%d bkbd=%d injects=%d",
                              (int)[MCUnifiedHUDController shared].isFullHidden,
                              (int)[[MCUnifiedHUDController shared] isBuiltinKeyboardVisible],
                              mc_qa_inject_count()];
    }
    report[@"scenario_c_hud_ok"] = @(hudOk);
    report[@"scenario_c_hud_err"] = hudErr;

    [[MCUnifiedHUDController shared] detachHUD];
    [tm detachSession];

    // --- Scenario D: 15x Lobby Rescan + Weak-Ref Steam VC + 3x500 Loopback Mock Download/Cancel ---
    __block BOOL steamOk = YES;
    __block NSString *steamErr = @"";
    for (int r = 0; r < 15; r++) {
        if (libVC) ((void (*)(id, SEL))objc_msgSend)(libVC, NSSelectorFromString(@"reloadLibrary"));
        mc_qa_spin_runloop(0.02);
    }

    __block __weak MCSteamStoreViewController *weakStore = nil;
    __block BOOL dismissedDone = NO;
    @autoreleasepool {
        MCSteamStoreViewController *sv = [MCSteamStoreViewController new];
        weakStore = sv;
        UINavigationController *topNav = (UINavigationController *)mainWindow.rootViewController;
        [topNav presentViewController:sv animated:NO completion:nil];
        mc_qa_spin_runloop(0.15);
        if ([holdStage isEqualToString:@"steam_modal"]) {
            report[@"ok"] = @(YES);
            mc_qa_write_result_json(report);
            return;
        }
        UITextField *sf = [sv valueForKey:@"searchField"];
        [sf becomeFirstResponder];
        [sv.view endEditing:YES];
        [sv dismissViewControllerAnimated:NO completion:^{
            dismissedDone = YES;
        }];
        sv = nil;
    }
    for (int waitIdx = 0; waitIdx < 40 && !dismissedDone; waitIdx++) {
        mc_qa_spin_runloop(0.05);
    }
    // Check weakStore on a fresh main-queue turn after UIKit drains presentation contexts
    __block BOOL weakCheckDone = NO;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (weakStore != nil) {
            steamOk = NO;
            steamErr = [NSString stringWithFormat:@"MCSteamStoreViewController leaked (strong retain cycle; rc=%ld)",
                        (long)CFGetRetainCount((__bridge CFTypeRef)weakStore)];
        }
        weakCheckDone = YES;
    });
    for (int waitIdx = 0; waitIdx < 40 && !weakCheckDone; waitIdx++) {
        mc_qa_spin_runloop(0.05);
    }

    NSString *benchDir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"machbox_qa_mock_dl"];
    [NSFileManager.defaultManager removeItemAtPath:benchDir error:nil];
    // Warm up Tokio runtime singleton once, then measure FD invariance across 3x500 scatter-file cycles
    char *warmJsonC = machbox_qa_run_mock_steam_download_cycles_json(benchDir.UTF8String, 1, 20);
    if (warmJsonC) machbox_free_string(warmJsonC);
    [NSFileManager.defaultManager removeItemAtPath:benchDir error:nil];
    mc_qa_spin_runloop(0.15);
    int fdWarmup = mc_qa_count_open_fds();
    report[@"fd_after_warmup"] = @(fdWarmup);

    char *dlJsonC = machbox_qa_run_mock_steam_download_cycles_json(benchDir.UTF8String, 3, 500);
    NSString *dlJson = dlJsonC ? @(dlJsonC) : @"{}";
    if (dlJsonC) machbox_free_string(dlJsonC);
    [NSFileManager.defaultManager removeItemAtPath:benchDir error:nil];
    NSDictionary *dlDict = [NSJSONSerialization JSONObjectWithData:[dlJson dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if (![dlDict[@"ok"] boolValue]) {
        steamOk = NO;
        steamErr = dlDict[@"error"] ?: @"mock steam 3x500 failed";
    }
    report[@"scenario_d_steam_ok"] = @(steamOk);
    report[@"scenario_d_steam_err"] = steamErr;
    report[@"scenario_d_mock_bytes"] = dlDict[@"total_written_bytes"] ?: @(0);

    mc_qa_spin_runloop(0.35);
    int fdAfter = mc_qa_count_open_fds();
    report[@"fd_after"] = @(fdAfter);
    report[@"fd_delta"] = @(fdAfter - fdBaseline);
    report[@"fd_stress_delta"] = @(fdAfter - fdWarmup);

    BOOL allOk = touchOk && kbdOk && hudOk && steamOk && (initialItems > 0);
    report[@"ok"] = @(allOk);
    mc_qa_write_result_json(report);
}
#endif

static void mc_qa_run_device_smoke(UIWindow *mainWindow) {
    UIApplication.sharedApplication.idleTimerDisabled = YES;
    NSMutableDictionary *report = [NSMutableDictionary dictionary];
    report[@"mode"] = @"device_smoke";

    // Read-only count of disk games
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *gamesDir = [docs stringByAppendingPathComponent:@"Games"];
    NSArray *subs = [NSFileManager.defaultManager contentsOfDirectoryAtPath:gamesDir error:nil] ?: @[];
    NSInteger diskCount = 0;
    for (NSString *sub in subs) {
        NSString *mp = [[gamesDir stringByAppendingPathComponent:sub] stringByAppendingPathComponent:@"game_manifest.json"];
        if ([NSFileManager.defaultManager fileExistsAtPath:mp]) diskCount++;
    }
    mc_qa_spin_runloop(1.2);
    UINavigationController *nav = (UINavigationController *)mainWindow.rootViewController;
    UIViewController *libVC = [nav isKindOfClass:UINavigationController.class] ? nav.viewControllers.firstObject : nil;
    UICollectionView *cv = nil;
    @try { cv = [libVC valueForKey:@"collectionView"]; } @catch (__unused NSException *e) {}
    NSInteger items = cv ? [cv numberOfItemsInSection:0] : -1;
    report[@"disk_games"] = @(diskCount);
    report[@"cold_lobby_items"] = @(items);
    report[@"lobby_match"] = @(items == diskCount + 1);

    __block __weak MCSteamStoreViewController *weakStore = nil;
    __block BOOL dismissedDone = NO;
    __block BOOL frCleared = NO;
    @autoreleasepool {
        MCSteamStoreViewController *sv = [MCSteamStoreViewController new];
        weakStore = sv;
        [nav presentViewController:sv animated:NO completion:nil];
        mc_qa_spin_runloop(0.35);
        UITextField *sf = [sv valueForKey:@"searchField"];
        [sf becomeFirstResponder];
        mc_qa_spin_runloop(0.08);
        [sv.view endEditing:YES];
        frCleared = !sf.isFirstResponder;
        [sv dismissViewControllerAnimated:NO completion:^{
            dismissedDone = YES;
        }];
        sv = nil;
    }
    report[@"steam_first_responder_cleared"] = @(frCleared);
    for (int i = 0; i < 40 && !dismissedDone; i++) {
        mc_qa_spin_runloop(0.05);
    }
    __block BOOL weakChecked = NO;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.95 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        report[@"steam_vc_dealloc"] = @(weakStore == nil);
        report[@"steam_vc_rc"] = @(weakStore ? (long)CFGetRetainCount((__bridge CFTypeRef)weakStore) : 0L);
        report[@"ok"] = @((items == diskCount + 1) && frCleared && (weakStore == nil));
        mc_qa_write_result_json(report);
        weakChecked = YES;
    });
    for (int i = 0; i < 50 && !weakChecked; i++) {
        mc_qa_spin_runloop(0.05);
    }
}

void MCQAStartIfRequested(UIWindow *mainWindow) {
    const char *sc = getenv("MACHBOX_AUTOTEST_SCENARIO");
    if (!sc || !sc[0] || !mainWindow) return;
    NSString *scenario = @(sc);
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
#if TARGET_OS_SIMULATOR
            if (![scenario isEqualToString:@"device_smoke"]) {
                mc_qa_seed_mock_games_if_needed();
                mc_qa_run_full_suite(mainWindow);
                return;
            }
#endif
            if ([scenario isEqualToString:@"device_smoke"]) {
                mc_qa_run_device_smoke(mainWindow);
            }
        });
    });
}

#endif /* MACHBOX_QA_BUILD */
