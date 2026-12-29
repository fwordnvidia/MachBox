// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "include/madeira_bridge.h"

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>
#import <AudioToolbox/AudioToolbox.h>
#import <GameController/GameController.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <dlfcn.h>
#include <math.h>
#include <stdatomic.h>
#include <time.h>
#import <errno.h>
#import <mach/mach.h>
#import <pthread.h>
#import <stdbool.h>
#import <stdint.h>
#import <stdarg.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/mman.h>
#import <sys/stat.h>
#import <unistd.h>

#import "FEXBridge.h"
#ifdef __cplusplus
extern "C" {
#endif
#import "IOSDisplayShim.h"
#ifdef __cplusplus
}
#endif
#import "JITAllocator.h"
#import "WineProcessBridge.h"
#import "WineServerBridge.h"
#import "Winios/Winios.h"
#import "madeira_font_reg.h"
#import "madeira_text_input.h"
#include "madeira_va_policy.h"

#ifdef __cplusplus
extern "C" {
#endif

#import "Winios/WiniosCursor.h"
#import "Winios/WiniosGamepad.h"
#import <objc/message.h>
#import <objc/runtime.h>

static char g_active_prefix_dir[1024] = {0};
static char g_active_vault_token_dir[1024] = {0};
static char g_active_work_dir[1024] = {0};
static char g_active_exe_dir[1024] = {0};
static char g_active_ticket_out_path[1024] = {0};
static _Atomic(int) g_active_denuvo_backup_done = 1;
static _Atomic(int) g_wine_seen_running = 0;
static _Atomic(uint32_t) g_active_steam_appid = 0;
static dispatch_source_t g_ticket_bridge_timer = nil;
static dispatch_queue_t g_ticket_bridge_queue = nil;

static void mc_madeira_stop_ticket_bridge(void) {
    if (g_ticket_bridge_timer) {
        dispatch_source_cancel(g_ticket_bridge_timer);
        g_ticket_bridge_timer = nil;
    }
}

static void mc_madeira_backup_denuvo_vault_once(void) {
    if (atomic_exchange(&g_active_denuvo_backup_done, 1) != 0) {
        return;
    }
    if (!g_active_prefix_dir[0] || !g_active_vault_token_dir[0]) {
        return;
    }
    typedef void (*mb_free_fn_t)(char *);
    typedef char *(*mb_2str_fn_t)(const char *, const char *);
    mb_free_fn_t mbFree = (mb_free_fn_t)dlsym(RTLD_DEFAULT, "machbox_free_string");
    mb_2str_fn_t mbBackup = (mb_2str_fn_t)dlsym(RTLD_DEFAULT, "machbox_denuvo_vault_backup_json");
    if (!mbBackup || !mbFree) {
        fprintf(stderr, "[DenuvoTokenVault][FATAL] dlsym failed for FFI symbol! backup=%p free=%p\n",
                (void *)mbBackup, (void *)mbFree);
        fflush(stderr);
        return;
    }
    char *res = mbBackup(g_active_prefix_dir, g_active_vault_token_dir);
    if (res) {
        fprintf(stderr, "[DenuvoTokenVault] exit backup: %.240s\n", res);
        fflush(stderr);
        mbFree(res);
    }
}

static NSString *mc_madeira_active_steam_session_json(void) {
    Class mgrCls = NSClassFromString(@"MCSteamCloudManager");
    SEL sharedSel = NSSelectorFromString(@"shared");
    SEL sessSel = NSSelectorFromString(@"activeSteamSessionJSON");
    if (mgrCls && [mgrCls respondsToSelector:sharedSel]) {
        id mgr = ((id (*)(id, SEL))objc_msgSend)(mgrCls, sharedSel);
        if (mgr && [mgr respondsToSelector:sessSel]) {
            id raw = ((id (*)(id, SEL))objc_msgSend)(mgr, sessSel);
            if ([raw isKindOfClass:NSString.class] && [(NSString *)raw length] > 0) {
                return (NSString *)raw;
            }
        }
    }
    typedef NSString *(*mc_kc_load_fn_t)(void);
    mc_kc_load_fn_t kcLoad = (mc_kc_load_fn_t)dlsym(RTLD_DEFAULT, "MCKeychainLoadSteamSessionJSON");
    if (kcLoad) {
        NSString *kc = kcLoad();
        if ([kc isKindOfClass:NSString.class] && kc.length > 0) {
            return kc;
        }
    }
    return nil;
}

static void mc_madeira_write_atomic_file(NSString *path, NSData *data) {
    if (!path.length || !data.length) return;
    NSString *tmp = [path stringByAppendingString:@".tmp"];
    if ([data writeToFile:tmp atomically:NO]) {
        rename(tmp.fileSystemRepresentation, path.fileSystemRepresentation);
    }
}

static void mc_madeira_write_ticket_response_atomic(NSString *reqDir,
                                                    uint32_t reqSeq,
                                                    int32_t eresult,
                                                    NSData *ticketData) {
    if (!reqDir.length) return;
    const uint32_t magic = 0x5054424Du; /* "MBTP" LE */
    uint32_t ticketLen = (ticketData && ticketData.length <= 8192) ? (uint32_t)ticketData.length : 0;
    NSMutableData *pkt = [NSMutableData dataWithCapacity:16 + ticketLen];
    [pkt appendBytes:&magic length:4];
    [pkt appendBytes:&reqSeq length:4];
    [pkt appendBytes:&eresult length:4];
    [pkt appendBytes:&ticketLen length:4];
    if (ticketLen > 0) {
        [pkt appendBytes:ticketData.bytes length:ticketLen];
    }
    NSString *respPath = [reqDir stringByAppendingPathComponent:@".machbox_enc_ticket_resp.bin"];
    mc_madeira_write_atomic_file(respPath, pkt);
}

static void mc_madeira_handle_ticket_request_file(NSString *reqPath) {
    NSData *reqData = [NSData dataWithContentsOfFile:reqPath];
    if (!reqData.length) return;
    unlink(reqPath.fileSystemRepresentation);
    fprintf(stderr, "[DenuvoTicketBridge] picked up req path=%s bytes=%lu\n",
            reqPath.lastPathComponent.UTF8String, (unsigned long)reqData.length);
    fflush(stderr);

    NSString *reqDir = [reqPath stringByDeletingLastPathComponent];
    if (reqData.length < 8) return;
    const uint8_t *bytes = (const uint8_t *)reqData.bytes;
    uint32_t magic = 0, appId = 0, cbUserdata = 0, reqSeq = 0;
    size_t hdrLen = 8;
    memcpy(&magic, bytes, 4);
    if (magic == 0x5254424Du && reqData.length >= 16) {
        /* New atomic MBTR protocol: magic, req_seq, app_id, cb_userdata, userdata[] */
        memcpy(&reqSeq, bytes + 4, 4);
        memcpy(&appId, bytes + 8, 4);
        memcpy(&cbUserdata, bytes + 12, 4);
        hdrLen = 16;
        if ((size_t)cbUserdata != reqData.length - 16) return;
    } else {
        /* Legacy header compatibility: app_id, cb_userdata[, req_seq], userdata[] */
        memcpy(&appId, bytes, 4);
        memcpy(&cbUserdata, bytes + 4, 4);
        if (reqData.length >= 12 && (size_t)cbUserdata == reqData.length - 12) {
            memcpy(&reqSeq, bytes + 8, 4);
            hdrLen = 12;
        } else if ((size_t)cbUserdata != reqData.length - 8) {
            return;
        }
    }
    if (cbUserdata > 1024) return;
    if (appId == 0) {
        appId = atomic_load(&g_active_steam_appid);
    }
    NSData *userdata = (cbUserdata > 0)
        ? [NSData dataWithBytes:(bytes + hdrLen) length:cbUserdata]
        : [NSData data];
    NSString *userdataB64 = [userdata base64EncodedStringWithOptions:0] ?: @"";
    NSString *outPath = g_active_ticket_out_path[0]
        ? [NSString stringWithUTF8String:g_active_ticket_out_path]
        : [reqDir stringByAppendingPathComponent:@".machbox_enc_ticket.bin"];

    typedef void (*mb_free_fn_t)(char *);
    typedef char *(*mb_ticket_fn_t)(uint32_t, const char *, const char *, const char *);
    mb_free_fn_t mbFree = (mb_free_fn_t)dlsym(RTLD_DEFAULT, "machbox_free_string");
    mb_ticket_fn_t mbReqTicket = (mb_ticket_fn_t)dlsym(RTLD_DEFAULT, "machbox_steam_request_encrypted_app_ticket_json");
    if (!mbReqTicket || !mbFree) {
        fprintf(stderr, "[MCSteamTicketBridge][FATAL] dlsym failed for FFI symbol! req=%p free=%p\n",
                (void *)mbReqTicket, (void *)mbFree);
        fflush(stderr);
        mc_madeira_write_ticket_response_atomic(reqDir, reqSeq, 2 /* k_EResultFail */, nil);
        return;
    }

    NSString *sessJSON = mc_madeira_active_steam_session_json() ?: @"";
    int32_t eresult = 3; /* k_EResultNoConnection / AUTH_REQUIRED */
    BOOL ok = NO;
    NSData *ticketData = nil;
    char *res = mbReqTicket(appId, userdataB64.UTF8String, sessJSON.UTF8String, outPath.fileSystemRepresentation);
    if (res) {
        NSData *rd = [NSData dataWithBytes:res length:strlen(res)];
        id ro = [NSJSONSerialization JSONObjectWithData:rd options:0 error:nil];
        if ([ro isKindOfClass:NSDictionary.class]) {
            NSDictionary *dict = (NSDictionary *)ro;
            ok = [dict[@"ok"] boolValue];
            if ([dict[@"eresult"] isKindOfClass:NSNumber.class]) {
                eresult = [dict[@"eresult"] intValue];
            } else {
                NSString *errCode = [dict[@"error_code"] description] ?: @"";
                eresult = ok ? 1 : ([errCode containsString:@"AUTH_REQUIRED"] ? 3 : 2);
            }
            if (ok) {
                NSString *tb64 = [dict[@"ticket_b64"] isKindOfClass:NSString.class] ? dict[@"ticket_b64"] : nil;
                if (tb64.length) {
                    ticketData = [[NSData alloc] initWithBase64EncodedString:tb64 options:0];
                }
                if (!ticketData.length && outPath.length) {
                    ticketData = [NSData dataWithContentsOfFile:outPath];
                }
            }
        }
        fprintf(stderr, "[DenuvoTicketBridge] appid=%u seq=%u ok=%d eresult=%d tlen=%lu res=%.180s\n",
                (unsigned)appId, (unsigned)reqSeq, ok ? 1 : 0, (int)eresult,
                (unsigned long)ticketData.length, res);
        fflush(stderr);
        mbFree(res);
    } else {
        fprintf(stderr, "[MCSteamTicketBridge][FATAL] FFI returned NULL for appid=%u seq=%u\n",
                (unsigned)appId, (unsigned)reqSeq);
        fflush(stderr);
        eresult = 2;
    }

    if (ok && ticketData.length > 0) {
        mc_madeira_write_atomic_file(outPath, ticketData);
        mc_madeira_write_ticket_response_atomic(reqDir, reqSeq, 1 /* k_EResultOK */, ticketData);
    } else {
        mc_madeira_write_ticket_response_atomic(reqDir, reqSeq, eresult > 0 ? eresult : 2, nil);
    }
}

static _Atomic(int) g_gamepad_text_alert_active = 0;

static void mc_madeira_write_gamepad_text_response(NSString *reqDir,
                                                   uint32_t reqSeq,
                                                   BOOL submitted,
                                                   NSString *text) {
    if (!reqDir.length) return;
    const uint32_t magic = 0x4F54424Du; /* "MBTO" LE */
    uint32_t sub = submitted ? 1u : 0u;
    NSData *utf8 = (submitted && text.length)
        ? [text dataUsingEncoding:NSUTF8StringEncoding]
        : [NSData data];
    if (utf8.length > 4096) {
        utf8 = [utf8 subdataWithRange:NSMakeRange(0, 4096)];
    }
    uint32_t textLen = (uint32_t)utf8.length;
    NSMutableData *pkt = [NSMutableData dataWithCapacity:16 + textLen];
    [pkt appendBytes:&magic length:4];
    [pkt appendBytes:&reqSeq length:4];
    [pkt appendBytes:&sub length:4];
    [pkt appendBytes:&textLen length:4];
    if (textLen > 0) {
        [pkt appendData:utf8];
    }
    NSString *respPath = [reqDir stringByAppendingPathComponent:@".machbox_gamepad_text_resp.bin"];
    mc_madeira_write_atomic_file(respPath, pkt);
}

static UIViewController *mc_madeira_top_view_controller(void) {
    UIWindow *win = nil;
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
        if ([sc isKindOfClass:UIWindowScene.class]) {
            UIWindowScene *ws = (UIWindowScene *)sc;
            for (UIWindow *w in ws.windows) {
                if (w.isKeyWindow) { win = w; break; }
            }
            if (!win && ws.windows.count) win = ws.windows.firstObject;
        }
        if (win) break;
    }
    if (!win) return nil;
    UIViewController *vc = win.rootViewController;
    while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) {
        vc = vc.presentedViewController;
    }
    return vc;
}

static void mc_madeira_handle_gamepad_text_request_file(NSString *reqPath) {
    NSData *reqData = [NSData dataWithContentsOfFile:reqPath];
    if (!reqData.length) return;
    unlink(reqPath.fileSystemRepresentation);
    NSString *reqDir = [reqPath stringByDeletingLastPathComponent];
    if (reqData.length < 20) return;
    const uint8_t *b = (const uint8_t *)reqData.bytes;
    uint32_t magic = 0, reqSeq = 0, charMax = 0, descLen = 0, existingLen = 0;
    memcpy(&magic, b, 4);
    memcpy(&reqSeq, b + 4, 4);
    memcpy(&charMax, b + 8, 4);
    memcpy(&descLen, b + 12, 4);
    memcpy(&existingLen, b + 16, 4);
    if (magic != 0x4954424Du /* "MBTI" */) return;
    if (20u + (size_t)descLen + (size_t)existingLen > reqData.length) return;
    NSString *desc = (descLen > 0)
        ? [[NSString alloc] initWithBytes:(b + 20) length:descLen encoding:NSUTF8StringEncoding]
        : nil;
    NSString *existing = (existingLen > 0)
        ? [[NSString alloc] initWithBytes:(b + 20 + descLen) length:existingLen encoding:NSUTF8StringEncoding]
        : @"";
    if (atomic_exchange(&g_gamepad_text_alert_active, 1) != 0) {
        mc_madeira_write_gamepad_text_response(reqDir, reqSeq, NO, nil);
        return;
    }
    fprintf(stderr, "[SteamGamepadText] presenting reqSeq=%u max=%u desc=\"%s\"\n",
            (unsigned)reqSeq, (unsigned)charMax, desc.UTF8String ?: "");
    fflush(stderr);
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *vc = mc_madeira_top_view_controller();
        if (!vc || [vc isKindOfClass:UIAlertController.class]) {
            atomic_store(&g_gamepad_text_alert_active, 0);
            mc_madeira_write_gamepad_text_response(reqDir, reqSeq, NO, nil);
            return;
        }
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:(desc.length ? desc : @"输入文本")
                                                                    message:nil
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.text = existing ?: @"";
            tf.clearButtonMode = UITextFieldViewModeWhileEditing;
            tf.returnKeyType = UIReturnKeyDone;
            if (charMax > 0) {
                [tf addAction:[UIAction actionWithHandler:^(__unused UIAction *a) {
                    if (tf.markedTextRange == nil && tf.text.length > charMax) {
                        tf.text = [tf.text substringToIndex:charMax];
                    }
                }] forControlEvents:UIControlEventEditingChanged];
            }
        }];
        [ac addAction:[UIAlertAction actionWithTitle:@"取消"
                                               style:UIAlertActionStyleCancel
                                             handler:^(__unused UIAlertAction *act) {
            atomic_store(&g_gamepad_text_alert_active, 0);
            mc_madeira_write_gamepad_text_response(reqDir, reqSeq, NO, nil);
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:@"确定"
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *act) {
            NSString *val = ac.textFields.firstObject.text ?: @"";
            if (charMax > 0 && val.length > charMax) {
                val = [val substringToIndex:charMax];
            }
            atomic_store(&g_gamepad_text_alert_active, 0);
            mc_madeira_write_gamepad_text_response(reqDir, reqSeq, YES, val);
        }]];
        [vc presentViewController:ac animated:YES completion:nil];
    });
}

static void mc_madeira_start_ticket_bridge(void) {
    mc_madeira_stop_ticket_bridge();
    if (!g_ticket_bridge_queue) {
        g_ticket_bridge_queue = dispatch_queue_create("com.machbox.denuvo.ticket_bridge", DISPATCH_QUEUE_SERIAL);
    }

    // Async warmup for default ticket when a signed-in Steam session is present.
    NSString *initSess = mc_madeira_active_steam_session_json();
    fprintf(stderr, "[DenuvoTicketBridge] start has_session=%d len=%lu appid=%u\n",
            initSess.length > 0 ? 1 : 0,
            (unsigned long)initSess.length,
            (unsigned)atomic_load(&g_active_steam_appid));
    fflush(stderr);
    uint32_t warmAppId = atomic_load(&g_active_steam_appid);
    NSString *warmOut = g_active_ticket_out_path[0] ? [NSString stringWithUTF8String:g_active_ticket_out_path] : nil;
    if (warmAppId > 0 && warmOut.length > 0 && !getenv("MACHBOX_DENUVO_COMPAT")) {
        // Skip unrequested empty-userdata warmup under DenuvoCompat so it never contends
        // with the game's own RequestEncryptedAppTicket(userdata) on the shared CM lock.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *sessJSON = mc_madeira_active_steam_session_json();
            if (!sessJSON.length) return;
            typedef void (*mb_free_fn_t)(char *);
            typedef char *(*mb_ticket_fn_t)(uint32_t, const char *, const char *, const char *);
            mb_free_fn_t mbFree = (mb_free_fn_t)dlsym(RTLD_DEFAULT, "machbox_free_string");
            mb_ticket_fn_t mbReqTicket = (mb_ticket_fn_t)dlsym(RTLD_DEFAULT, "machbox_steam_request_encrypted_app_ticket_json");
            if (mbReqTicket && mbFree) {
                char *wr = mbReqTicket(warmAppId, "", sessJSON.UTF8String, warmOut.fileSystemRepresentation);
                if (wr) {
                    fprintf(stderr, "[DenuvoTicketBridge] warmup appid=%u res=%.220s\n", (unsigned)warmAppId, wr);
                    fflush(stderr);
                    mbFree(wr);
                }
            } else {
                fprintf(stderr, "[MCSteamTicketBridge][FATAL] warmup dlsym failed! req=%p free=%p\n",
                        (void *)mbReqTicket, (void *)mbFree);
                fflush(stderr);
            }
        });
    }

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, g_ticket_bridge_queue);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), 20 * NSEC_PER_MSEC, 5 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *workReq = g_active_work_dir[0]
            ? [[NSString stringWithUTF8String:g_active_work_dir] stringByAppendingPathComponent:@".machbox_enc_ticket_req.bin"]
            : nil;
        NSString *exeReq = g_active_exe_dir[0]
            ? [[NSString stringWithUTF8String:g_active_exe_dir] stringByAppendingPathComponent:@".machbox_enc_ticket_req.bin"]
            : nil;
        if (workReq.length && [fm fileExistsAtPath:workReq]) {
            mc_madeira_handle_ticket_request_file(workReq);
        }
        if (exeReq.length && ![exeReq isEqualToString:workReq] && [fm fileExistsAtPath:exeReq]) {
            mc_madeira_handle_ticket_request_file(exeReq);
        }
        NSString *workGpt = g_active_work_dir[0]
            ? [[NSString stringWithUTF8String:g_active_work_dir] stringByAppendingPathComponent:@".machbox_gamepad_text_req.bin"]
            : nil;
        NSString *exeGpt = g_active_exe_dir[0]
            ? [[NSString stringWithUTF8String:g_active_exe_dir] stringByAppendingPathComponent:@".machbox_gamepad_text_req.bin"]
            : nil;
        if (workGpt.length && [fm fileExistsAtPath:workGpt]) {
            mc_madeira_handle_gamepad_text_request_file(workGpt);
        }
        if (exeGpt.length && ![exeGpt isEqualToString:workGpt] && [fm fileExistsAtPath:exeGpt]) {
            mc_madeira_handle_gamepad_text_request_file(exeGpt);
        }

        if (wine_process_is_running() != 0) {
            atomic_store(&g_wine_seen_running, 1);
        } else if (atomic_load(&g_wine_seen_running) != 0) {
            mc_madeira_stop_ticket_bridge();
            mc_madeira_backup_denuvo_vault_once();
        }
    });
    g_ticket_bridge_timer = timer;
    dispatch_resume(timer);
}

typedef struct {
    uint32_t cbSize;
    uint32_t flags;
    void *hwndActive;
    void *hwndFocus;
    void *hwndCapture;
    void *hwndMenuOwner;
    void *hwndMoveSize;
    void *hwndCaret;
    int32_t rcCaret[4];
} MBWineGuiThreadInfo;

typedef struct {
    uint16_t Length;
    uint16_t MaximumLength;
    uint16_t *Buffer;
} MBWineUnicodeString;

int32_t NtUserGetGUIThreadInfo(uint32_t id, MBWineGuiThreadInfo *info);
int32_t NtUserGetClassName(void *hwnd, int32_t real, MBWineUnicodeString *name);
int32_t NtUserGetClipCursor(int32_t *rect4);
int32_t NtUserGetCaretPos(int32_t *pt2);
void *get_window_input_context(void *hwnd);
uintptr_t NtUserQueryInputContext(void *himc, uint32_t attr);
void winios_screen_size(int *w, int *h);

void wine_log_set_file(const char *path);
uint64_t madeira_frame_count(void);
void madeira_pad_output_configure(int xinput, int hid);
void madeira_pad_output_set_slot(int slot, GCController *controller);
void madeira_pad_output_set_active(int active);

extern "C" uint64_t machbox_madeira_frame_count(void) {
    return madeira_frame_count();
}

static pthread_mutex_t g_perf_sample_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_perf_last_frames = 0;
static double g_perf_last_time = 0.0;
static double g_perf_last_advance_time = 0.0;
static float g_perf_smoothed_fps = 0.0f;

extern "C" void machbox_madeira_get_live_perf(float *fps_out, float *frame_ms_out) {
    uint64_t frames = madeira_frame_count();
    double now = CACurrentMediaTime();
    float outFps = 0.0f;
    pthread_mutex_lock(&g_perf_sample_lock);
    if (g_perf_last_time <= 0.0) {
        g_perf_last_time = now;
        g_perf_last_advance_time = now;
        g_perf_last_frames = frames;
    } else {
        double dt = now - g_perf_last_time;
        if (dt >= 0.20) {
            uint64_t delta = (frames >= g_perf_last_frames) ? (frames - g_perf_last_frames) : frames;
            if (delta > 0) {
                float inst = (float)((double)delta / dt);
                if (inst > 240.0f) inst = 240.0f;
                g_perf_smoothed_fps = (g_perf_smoothed_fps > 0.5f)
                    ? (0.65f * inst + 0.35f * g_perf_smoothed_fps)
                    : inst;
                g_perf_last_advance_time = now;
            } else if ((now - g_perf_last_advance_time) > 1.8) {
                g_perf_smoothed_fps = 0.0f;
            }
            g_perf_last_frames = frames;
            g_perf_last_time = now;
        }
        outFps = g_perf_smoothed_fps;
    }
    pthread_mutex_unlock(&g_perf_sample_lock);
    if (fps_out) *fps_out = outFps;
    if (frame_ms_out) *frame_ms_out = (outFps > 0.5f) ? (1000.0f / outFps) : 0.0f;
}

extern "C" void machbox_madeira_set_gamepad_state(int32_t slot, const MachBoxGamepadState *state) {
    if (slot < 0 || slot >= WINIOS_GAMEPAD_MAX) return;
    if (!state || !state->connected) {
        winios_gamepad_set_state(slot, NULL);
        return;
    }
    struct winios_gamepad gp;
    memset(&gp, 0, sizeof(gp));
    gp.buttons = (uint16_t)(state->buttons & 0xFFFFu);
    gp.left_trigger = state->left_trigger;
    gp.right_trigger = state->right_trigger;
    gp.lx = state->lx;
    gp.ly = state->ly;
    gp.rx = state->rx;
    gp.ry = state->ry;
    gp.connected = 1;
    winios_gamepad_set_state(slot, &gp);
}

extern "C" void machbox_madeira_set_gamepad_enabled(bool enabled, bool dinput_enabled) {
    setenv("MADEIRA_XINPUT", enabled ? "1" : "0", 1);
    setenv("MADEIRA_DINPUT_PAD", (enabled && dinput_enabled) ? "1" : "0", 1);
    if (!enabled) {
        for (int i = 0; i < WINIOS_GAMEPAD_MAX; i++) {
            winios_gamepad_set_state(i, NULL);
        }
        madeira_pad_output_set_active(0);
    } else {
        madeira_pad_output_set_active(1);
    }
}

static int g_rumble_cb_active = 0;
static pthread_mutex_t g_rumble_cb_lock = PTHREAD_MUTEX_INITIALIZER;
static MachBoxMadeiraRumbleCallback g_rumble_cb = NULL;
static void *g_rumble_cb_ctx = NULL;

static void mc_madeira_pad_notify_bridge(void) {
    MachBoxMadeiraRumbleCallback cb = NULL;
    void *ctx = NULL;
    pthread_mutex_lock(&g_rumble_cb_lock);
    cb = g_rumble_cb;
    ctx = g_rumble_cb_ctx;
    pthread_mutex_unlock(&g_rumble_cb_lock);
    if (!cb) return;

    struct winios_gamepad_vibration motors;
    memset(&motors, 0, sizeof(motors));
    if (winios_gamepad_get_vibration(0, &motors) != 0) {
        cb(0, motors.left, motors.right, ctx);
        return;
    }
    struct winios_hidpad_output out;
    memset(&out, 0, sizeof(out));
    if (winios_hidpad_get_output(0, &out) && out.rumble_valid) {
        cb(0, (uint16_t)out.rumble_left * 257u, (uint16_t)out.rumble_right * 257u, ctx);
    }
}

extern "C" void machbox_madeira_set_rumble_enabled(bool enabled) {
    if (g_rumble_cb_active) {
        winios_gamepad_set_rumble_caps(enabled ? 1 : 0);
        winios_pad_output_set_notify(enabled ? mc_madeira_pad_notify_bridge : NULL);
        if (!enabled) {
            MachBoxMadeiraRumbleCallback cb = NULL;
            void *ctx = NULL;
            pthread_mutex_lock(&g_rumble_cb_lock);
            cb = g_rumble_cb;
            ctx = g_rumble_cb_ctx;
            pthread_mutex_unlock(&g_rumble_cb_lock);
            if (cb) cb(0, 0, 0, ctx);
        }
        return;
    }
    madeira_pad_output_configure(enabled ? 1 : 0, 0);
    madeira_pad_output_set_active(enabled ? 1 : 0);
}

extern "C" void machbox_madeira_set_rumble_callback(MachBoxMadeiraRumbleCallback cb, void *ctx) {
    pthread_mutex_lock(&g_rumble_cb_lock);
    g_rumble_cb = cb;
    g_rumble_cb_ctx = ctx;
    pthread_mutex_unlock(&g_rumble_cb_lock);
    g_rumble_cb_active = (cb != NULL) ? 1 : 0;
    if (cb) {
        // Route XInput/HID rumble cleanly through host MCControllerHaptics without duplicate Madeira engines
        madeira_pad_output_configure(0, 0);
        madeira_pad_output_set_active(0);
        winios_gamepad_set_rumble_caps(1);
        winios_pad_output_set_notify(mc_madeira_pad_notify_bridge);
    } else {
        winios_pad_output_set_notify(NULL);
    }
}

extern "C" void machbox_madeira_bind_gamepad_slot(int32_t slot, void *gc_controller_ptr) {
    if (slot < 0 || slot >= WINIOS_GAMEPAD_MAX) return;
    if (g_rumble_cb_active) {
        madeira_pad_output_set_slot((int)slot, nil);
        return;
    }
    GCController *ctrl = gc_controller_ptr ? (__bridge GCController *)gc_controller_ptr : nil;
    madeira_pad_output_set_slot((int)slot, ctrl);
}

// Audio-to-Haptics tap wrapping AudioToolbox AudioUnitSetProperty inside libMadeiraEngine
typedef struct {
    AudioUnit unit;
    AURenderCallback orig_cb;
    void *orig_ref;
    bool is_float;
    bool is_interleaved;
    uint32_t channels;
    uint32_t bits;
    uint32_t sample_rate;
} MCMadeiraAuSlot;

static pthread_mutex_t g_au_lock = PTHREAD_MUTEX_INITIALIZER;
static MCMadeiraAuSlot g_au_slots[16];
typedef void (*mc_au_pcm_f32_fn)(const float *, int, int, int);
typedef void (*mc_au_pcm_s16_fn)(const int16_t *, int, int, int);
static mc_au_pcm_f32_fn g_au_f32 = NULL;
static mc_au_pcm_s16_fn g_au_s16 = NULL;
static int g_au_fns_resolved = 0;

static void mc_resolve_host_haptics_pcm_fns(void) {
    if (__atomic_load_n(&g_au_fns_resolved, __ATOMIC_ACQUIRE) == 0) {
        g_au_f32 = (mc_au_pcm_f32_fn)dlsym(RTLD_DEFAULT, "machbox_haptics_submit_audio_pcm_f32");
        g_au_s16 = (mc_au_pcm_s16_fn)dlsym(RTLD_DEFAULT, "machbox_haptics_submit_audio_pcm_s16");
        __atomic_store_n(&g_au_fns_resolved, 1, __ATOMIC_RELEASE);
    }
}

static int mc_au_find_or_alloc_slot_locked(AudioUnit unit) {
    int free_idx = -1;
    for (int i = 0; i < 16; ++i) {
        if (g_au_slots[i].unit == unit) return i;
        if (free_idx < 0 && g_au_slots[i].unit == NULL) free_idx = i;
    }
    if (free_idx >= 0) {
        memset(&g_au_slots[free_idx], 0, sizeof(g_au_slots[free_idx]));
        g_au_slots[free_idx].unit = unit;
        g_au_slots[free_idx].is_float = true;
        g_au_slots[free_idx].is_interleaved = true;
        g_au_slots[free_idx].channels = 2;
        g_au_slots[free_idx].bits = 32;
        g_au_slots[free_idx].sample_rate = 48000;
    }
    return free_idx;
}

static OSStatus mc_au_render_proxy(void *inRefCon,
                                   AudioUnitRenderActionFlags *ioActionFlags,
                                   const AudioTimeStamp *inTimeStamp,
                                   UInt32 inBusNumber,
                                   UInt32 inNumberFrames,
                                   AudioBufferList *ioData) {
    int idx = (int)(intptr_t)inRefCon;
    if (idx < 0 || idx >= 16) return noErr;
    MCMadeiraAuSlot snap = g_au_slots[idx];
    OSStatus st = noErr;
    if (snap.orig_cb) {
        st = snap.orig_cb(snap.orig_ref, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, ioData);
    }
    if (st == noErr && ioData && ioData->mNumberBuffers > 0 && inNumberFrames > 0) {
        mc_resolve_host_haptics_pcm_fns();
        const void *buf0 = ioData->mBuffers[0].mData;
        if (buf0) {
            int ch = snap.is_interleaved ? (int)(snap.channels ?: ioData->mBuffers[0].mNumberChannels ?: 2) : 1;
            int sr = (int)(snap.sample_rate ?: 48000);
            if (snap.is_float && g_au_f32) {
                g_au_f32((const float *)buf0, (int)inNumberFrames, ch, sr);
            } else if (!snap.is_float && snap.bits == 16 && g_au_s16) {
                g_au_s16((const int16_t *)buf0, (int)inNumberFrames, ch, sr);
            }
        }
    }
    return st;
}

extern "C" OSStatus AudioUnitSetProperty(AudioUnit inUnit,
                                         AudioUnitPropertyID inID,
                                         AudioUnitScope inScope,
                                         AudioUnitElement inElement,
                                         const void *inData,
                                         UInt32 inDataSize) {
    typedef OSStatus (*RealAudioUnitSetPropertyFn)(AudioUnit, AudioUnitPropertyID, AudioUnitScope,
                                                   AudioUnitElement, const void *, UInt32);
    static RealAudioUnitSetPropertyFn s_real = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_LAZY | RTLD_LOCAL);
        if (h) s_real = (RealAudioUnitSetPropertyFn)dlsym(h, "AudioUnitSetProperty");
    });
    if (!s_real) return -1;

    if (inID == kAudioUnitProperty_StreamFormat && inData && inDataSize >= sizeof(AudioStreamBasicDescription)) {
        const AudioStreamBasicDescription *asbd = (const AudioStreamBasicDescription *)inData;
        pthread_mutex_lock(&g_au_lock);
        int idx = mc_au_find_or_alloc_slot_locked(inUnit);
        if (idx >= 0) {
            g_au_slots[idx].is_float = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
            g_au_slots[idx].is_interleaved = (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0;
            g_au_slots[idx].channels = asbd->mChannelsPerFrame ? asbd->mChannelsPerFrame : 2;
            g_au_slots[idx].bits = asbd->mBitsPerChannel ? asbd->mBitsPerChannel : 32;
            g_au_slots[idx].sample_rate = (uint32_t)(asbd->mSampleRate > 1000.0 ? asbd->mSampleRate : 48000.0);
        }
        pthread_mutex_unlock(&g_au_lock);
    } else if (inID == kAudioUnitProperty_SetRenderCallback && inData && inDataSize >= sizeof(AURenderCallbackStruct)) {
        const AURenderCallbackStruct *rc = (const AURenderCallbackStruct *)inData;
        if (rc->inputProc && (void *)rc->inputProc != (void *)mc_au_render_proxy) {
            pthread_mutex_lock(&g_au_lock);
            int idx = mc_au_find_or_alloc_slot_locked(inUnit);
            if (idx >= 0) {
                g_au_slots[idx].orig_cb = rc->inputProc;
                g_au_slots[idx].orig_ref = rc->inputProcRefCon;
                pthread_mutex_unlock(&g_au_lock);
                AURenderCallbackStruct wrapped = { (AURenderCallback)(void *)mc_au_render_proxy, (void *)(intptr_t)idx };
                return s_real(inUnit, inID, inScope, inElement, &wrapped, sizeof(wrapped));
            }
            pthread_mutex_unlock(&g_au_lock);
        }
    }
    return s_real(inUnit, inID, inScope, inElement, inData, inDataSize);
}

int winios_mouse_routing_enabled(void) {
    return 0;
}

void wine_ui_log(const char *message) {
    if (message && message[0]) {
        NSLog(@"[MadeiraWine] %s", message);
    }
}

static uint16_t mc_be16(const uint8_t *p) {
    return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static uint32_t mc_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static BOOL mc_extract_ascii_family_from_name_table(int fd, uint32_t name_off, uint32_t name_len,
                                                    char *out_family, size_t fam_cap) {
    if (!out_family || fam_cap < 2 || name_len < 6 || name_len > 2 * 1024 * 1024) return NO;
    uint8_t *buf = (uint8_t *)malloc(name_len);
    if (!buf) return NO;
    if (pread(fd, buf, name_len, (off_t)name_off) != (ssize_t)name_len) {
        free(buf);
        return NO;
    }
    uint16_t count = mc_be16(buf + 2);
    uint16_t str_off = mc_be16(buf + 4);
    if (6u + (uint32_t)count * 12u > name_len || str_off >= name_len) {
        free(buf);
        return NO;
    }
    char best_any[128] = {0};
    char best_en[128] = {0};
    for (uint16_t i = 0; i < count; i++) {
        const uint8_t *rec = buf + 6u + (uint32_t)i * 12u;
        uint16_t pid = mc_be16(rec + 0);
        uint16_t lid = mc_be16(rec + 4);
        uint16_t nid = mc_be16(rec + 6);
        uint16_t slen = mc_be16(rec + 8);
        uint16_t soff = mc_be16(rec + 10);
        if (nid != 1) continue;
        if ((uint32_t)str_off + (uint32_t)soff + (uint32_t)slen > name_len) continue;
        const uint8_t *sptr = buf + str_off + soff;
        char decoded[128] = {0};
        size_t dn = 0;
        BOOL ascii_ok = YES;
        if (pid == 3 || pid == 0) {
            if (slen < 2 || (slen & 1u) != 0) continue;
            for (uint16_t k = 0; k < slen && dn + 1 < sizeof(decoded); k += 2) {
                uint16_t ch = mc_be16(sptr + k);
                if (ch < 0x20 || ch >= 0x7f) { ascii_ok = NO; break; }
                decoded[dn++] = (char)ch;
            }
            decoded[dn] = '\0';
        } else if (pid == 1) {
            for (uint16_t k = 0; k < slen && dn + 1 < sizeof(decoded); k++) {
                uint8_t ch = sptr[k];
                if (ch < 0x20 || ch >= 0x7f) { ascii_ok = NO; break; }
                decoded[dn++] = (char)ch;
            }
            decoded[dn] = '\0';
        } else {
            continue;
        }
        if (!ascii_ok || dn == 0 || decoded[0] == '.') continue;
        if (pid == 3 && lid == 0x0409 && !best_en[0]) {
            strlcpy(best_en, decoded, sizeof(best_en));
        } else if (!best_any[0]) {
            strlcpy(best_any, decoded, sizeof(best_any));
        }
    }
    free(buf);
    const char *pick = best_en[0] ? best_en : best_any;
    if (!pick[0]) return NO;
    strlcpy(out_family, pick, fam_cap);
    return YES;
}

static BOOL mc_font_file_has_ft_outlines(const char *path, char *out_family, size_t fam_cap,
                                         char *reason_buf, size_t reason_cap) {
    if (out_family && fam_cap > 0) out_family[0] = '\0';
    if (reason_buf && reason_cap > 0) reason_buf[0] = '\0';
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        if (reason_buf && reason_cap > 0) strlcpy(reason_buf, "open_failed", reason_cap);
        return NO;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 16) {
        close(fd);
        if (reason_buf && reason_cap > 0) strlcpy(reason_buf, "stat_too_small", reason_cap);
        return NO;
    }
    uint8_t hdr[12];
    if (pread(fd, hdr, sizeof(hdr), 0) != (ssize_t)sizeof(hdr)) {
        close(fd);
        if (reason_buf && reason_cap > 0) strlcpy(reason_buf, "read_hdr_failed", reason_cap);
        return NO;
    }
    uint32_t num_faces = 1;
    uint32_t offsets[64];
    offsets[0] = 0;
    if (memcmp(hdr, "ttcf", 4) == 0) {
        num_faces = mc_be32(hdr + 8);
        if (num_faces == 0) {
            close(fd);
            if (reason_buf && reason_cap > 0) strlcpy(reason_buf, "empty_ttc", reason_cap);
            return NO;
        }
        if (num_faces > 64) num_faces = 64;
        uint8_t obuf[64 * 4];
        if (pread(fd, obuf, num_faces * 4u, 12) != (ssize_t)(num_faces * 4u)) {
            close(fd);
            if (reason_buf && reason_cap > 0) strlcpy(reason_buf, "read_ttc_offsets_failed", reason_cap);
            return NO;
        }
        for (uint32_t i = 0; i < num_faces; i++) {
            offsets[i] = mc_be32(obuf + i * 4u);
        }
    } else if (!((hdr[0] == 0x00 && hdr[1] == 0x01 && hdr[2] == 0x00 && hdr[3] == 0x00) ||
                 memcmp(hdr, "OTTO", 4) == 0 || memcmp(hdr, "true", 4) == 0)) {
        close(fd);
        if (reason_buf && reason_cap > 0) strlcpy(reason_buf, "unsupported_sfnt_magic", reason_cap);
        return NO;
    }

    BOOL saw_outline = NO;
    BOOL saw_nondot_face = NO;
    char fallback_fam[128] = {0};
    for (uint32_t i = 0; i < num_faces; i++) {
        uint8_t fh[12];
        if ((off_t)offsets[i] + 12 > st.st_size) continue;
        if (pread(fd, fh, 12, (off_t)offsets[i]) != 12) continue;
        uint16_t num_tables = mc_be16(fh + 4);
        if (num_tables == 0 || num_tables > 256) continue;
        if ((off_t)offsets[i] + 12 + (off_t)num_tables * 16 > st.st_size) continue;
        uint8_t tbuf[256 * 16];
        if (pread(fd, tbuf, (size_t)num_tables * 16u, (off_t)offsets[i] + 12) != (ssize_t)((size_t)num_tables * 16u)) {
            continue;
        }
        BOOL has_glyf_or_cff = NO;
        uint32_t name_off = 0, name_len = 0;
        for (uint16_t t = 0; t < num_tables; t++) {
            const uint8_t *tr = tbuf + (size_t)t * 16u;
            if (memcmp(tr, "glyf", 4) == 0 || memcmp(tr, "CFF ", 4) == 0 ||
                memcmp(tr, "CFF2", 4) == 0 || memcmp(tr, "hvgl", 4) == 0) {
                has_glyf_or_cff = YES;
            } else if (memcmp(tr, "name", 4) == 0) {
                name_off = mc_be32(tr + 8);
                name_len = mc_be32(tr + 12);
            }
        }
        if (!has_glyf_or_cff) continue;
        saw_outline = YES;
        char fam[128] = {0};
        if (name_len > 0 && mc_extract_ascii_family_from_name_table(fd, name_off, name_len, fam, sizeof(fam))) {
            saw_nondot_face = YES;
            // Prefer Simplified Chinese family names if present in multi-face TTCs.
            if (strstr(fam, "SC") || strstr(fam, "GB") || strstr(fam, "Hans") || strstr(fam, "Song")) {
                if (out_family && fam_cap > 0) strlcpy(out_family, fam, fam_cap);
                close(fd);
                return YES;
            }
            if (!fallback_fam[0]) strlcpy(fallback_fam, fam, sizeof(fallback_fam));
        }
    }
    close(fd);
    if (!saw_outline) {
        if (reason_buf && reason_cap > 0) strlcpy(reason_buf, "no_glyf_cff", reason_cap);
        return NO;
    }
    if (!saw_nondot_face) {
        if (reason_buf && reason_cap > 0) strlcpy(reason_buf, "dot_only_family", reason_cap);
        return NO;
    }
    if (out_family && fam_cap > 0 && fallback_fam[0]) {
        strlcpy(out_family, fallback_fam, fam_cap);
    }
    return YES;
}

static int mc_ctfont_sc_score(CTFontRef font) {
    if (!font) return 0;
    const UniChar sample[10] = {
        0x5E94, 0x9519, 0x8BEF, 0x7F51, 0x7EDC,
        0x8FDE, 0x96E8, 0x5BAB, 0x83B2, 0x786E,
    }; /* 应错误网络连接雨宫莲确 */
    CGGlyph glyphs[10] = {0};
    CTFontGetGlyphsForCharacters(font, sample, glyphs, 10);
    int hits = 0;
    for (int i = 0; i < 10; i++) {
        if (glyphs[i] != 0) hits++;
    }
    return hits;
}

static BOOL mc_ctfont_covers_cjk(CTFontRef font) {
    return mc_ctfont_sc_score(font) == 10;
}

static void mc_log_cjk_font(NSString *msg) {
    NSLog(@"%@", msg);
    fprintf(stderr, "%s\n", msg.UTF8String ?: "");
    fflush(stderr);
}

static void mc_append_cjk_probe(NSMutableString *report, NSString *line) {
    if (report && line) {
        [report appendString:line];
        [report appendString:@"\n"];
    }
    mc_log_cjk_font(line);
}

static void MCMadeiraSetupSystemCJKFont(NSString *prefixDir) {
    if (!prefixDir.length) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *resolvedPath = nil;
    NSString *resolvedFamily = nil;
    NSMutableString *probeReport = [NSMutableString string];
    NSMutableSet<NSString *> *seenPaths = [NSMutableSet set];
    [probeReport appendFormat:@"prefix=%@\n", prefixDir];

    NSArray<NSString *> *ctNames = @[
        @"PingFangSC-Regular",
        @"STHeitiSC-Light",
        @"STHeitiSC-Medium",
        @"HiraginoSansGB-W3",
        @"STSongti-SC-Regular",
        @"STSong",
        @"STKaitiSC-Regular",
        @"HiraginoSans-W3",
        @"AppleSDGothicNeo-Regular",
    ];
    for (NSString *psName in ctNames) {
        CTFontRef font = CTFontCreateWithName((__bridge CFStringRef)psName, 14.0, NULL);
        if (!font) {
            mc_append_cjk_probe(probeReport, [NSString stringWithFormat:@"[cjk-font] skip %@ reason=create_failed", psName]);
            continue;
        }
        int scScore = mc_ctfont_sc_score(font);
        CFURLRef url = (CFURLRef)CTFontCopyAttribute(font, kCTFontURLAttribute);
        NSString *p = nil;
        if (url) {
            p = [(__bridge NSURL *)url path];
            CFRelease(url);
        }
        if (p.length) [seenPaths addObject:p];
        if (!p.length || access(p.fileSystemRepresentation, R_OK) != 0) {
            mc_append_cjk_probe(probeReport, [NSString stringWithFormat:@"[cjk-font] skip %@ (%@) sc=%d/10 reason=unreadable", psName, p ?: @"(nil)", scScore]);
            CFRelease(font);
            continue;
        }
        char parsedFam[128] = {0};
        char reason[64] = {0};
        BOOL hasOutlines = mc_font_file_has_ft_outlines(p.fileSystemRepresentation, parsedFam, sizeof(parsedFam), reason, sizeof(reason));
        mc_append_cjk_probe(probeReport, [NSString stringWithFormat:@"[cjk-font] cand %@ path=%@ sc=%d/10 ft=%d fam=\"%s\" reason=%s",
                                          psName, p, scScore, hasOutlines ? 1 : 0, parsedFam, reason[0] ? reason : "ok"]);
        if (scScore == 10 && hasOutlines && !resolvedPath.length) {
            resolvedPath = p;
            if (parsedFam[0]) {
                resolvedFamily = [NSString stringWithUTF8String:parsedFam];
            } else {
                CFStringRef fam = CTFontCopyName(font, kCTFontFamilyNameKey);
                if (fam) {
                    NSString *fs = (__bridge NSString *)fam;
                    if ([fs canBeConvertedToEncoding:NSASCIIStringEncoding] && fs.length > 0 && ![fs hasPrefix:@"."]) {
                        resolvedFamily = fs;
                    }
                    CFRelease(fam);
                }
            }
        }
        CFRelease(font);
    }

    // Fallback 1: dynamically scan ALL available CoreText system fonts covering all 10 SC chars.
    if (!resolvedPath.length) {
        CTFontCollectionRef col = CTFontCollectionCreateFromAvailableFonts(NULL);
        if (col) {
            CFArrayRef descs = CTFontCollectionCreateMatchingFontDescriptors(col);
            if (descs) {
                CFIndex cnt = CFArrayGetCount(descs);
                [probeReport appendFormat:@"collection_count=%ld\n", (long)cnt];
                for (CFIndex i = 0; i < cnt; i++) {
                    CTFontDescriptorRef desc = (CTFontDescriptorRef)CFArrayGetValueAtIndex(descs, i);
                    CFURLRef url = (CFURLRef)CTFontDescriptorCopyAttribute(desc, kCTFontURLAttribute);
                    if (!url) continue;
                    NSString *p = [(__bridge NSURL *)url path];
                    CFRelease(url);
                    if (!p.length || [seenPaths containsObject:p]) continue;
                    [seenPaths addObject:p];
                    if (access(p.fileSystemRepresentation, R_OK) != 0) continue;
                    CTFontRef font = CTFontCreateWithFontDescriptor(desc, 14.0, NULL);
                    if (!font) continue;
                    int scScore = mc_ctfont_sc_score(font);
                    CFRelease(font);
                    if (scScore < 6) continue;
                    char parsedFam[128] = {0};
                    char reason[64] = {0};
                    BOOL hasOutlines = mc_font_file_has_ft_outlines(p.fileSystemRepresentation, parsedFam, sizeof(parsedFam), reason, sizeof(reason));
                    mc_append_cjk_probe(probeReport, [NSString stringWithFormat:@"[cjk-font] col path=%@ sc=%d/10 ft=%d fam=\"%s\" reason=%s",
                                                      p, scScore, hasOutlines ? 1 : 0, parsedFam, reason[0] ? reason : "ok"]);
                    if (scScore == 10 && hasOutlines && !resolvedPath.length) {
                        resolvedPath = p;
                        if (parsedFam[0]) resolvedFamily = [NSString stringWithUTF8String:parsedFam];
                    }
                }
                CFRelease(descs);
            }
            CFRelease(col);
        }
    }

    // Fallback 2: enumerate standard iOS font directories directly.
    if (!resolvedPath.length) {
        NSArray<NSString *> *dirs = @[
            @"/System/Library/Fonts/Core",
            @"/System/Library/Fonts/CoreAddition",
            @"/System/Library/Fonts/LanguageSupport",
            @"/System/Library/Fonts",
        ];
        for (NSString *dir in dirs) {
            NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:dir error:nil];
            for (NSString *name in entries) {
                NSString *low = name.lowercaseString;
                if (!([low hasSuffix:@".ttc"] || [low hasSuffix:@".ttf"] || [low hasSuffix:@".otf"])) continue;
                NSString *full = [dir stringByAppendingPathComponent:name];
                if ([seenPaths containsObject:full]) continue;
                if (access(full.fileSystemRepresentation, R_OK) != 0) continue;
                struct stat fst;
                if (stat(full.fileSystemRepresentation, &fst) != 0 || fst.st_size < 4 * 1024 * 1024) continue;
                char parsedFam[128] = {0};
                char reason[64] = {0};
                BOOL hasOutlines = mc_font_file_has_ft_outlines(full.fileSystemRepresentation, parsedFam, sizeof(parsedFam), reason, sizeof(reason));
                mc_append_cjk_probe(probeReport, [NSString stringWithFormat:@"[cjk-font] dir path=%@ size=%lld ft=%d fam=\"%s\" reason=%s",
                                                  full, (long long)fst.st_size, hasOutlines ? 1 : 0, parsedFam, reason[0] ? reason : "ok"]);
                if (hasOutlines && !resolvedPath.length &&
                    ([low containsString:@"heiti"] || [low containsString:@"song"] ||
                     [low containsString:@"kaiti"] || [low containsString:@"hans"] ||
                     [low containsString:@"gb"] || [low containsString:@"sc"] ||
                     [low containsString:@"cjk"])) {
                    resolvedPath = full;
                    if (parsedFam[0]) resolvedFamily = [NSString stringWithUTF8String:parsedFam];
                }
            }
        }
    }

    if (!resolvedPath.length) {
        mc_log_cjk_font(@"[cjk-font] WARN: no readable FreeType-compatible (glyf/CFF/CFF2/hvgl) full-SC font found in sandbox");
        return;
    }
    if (!resolvedFamily.length) {
        resolvedFamily = @"Heiti SC";
    }

    NSString *fontsDir = [prefixDir stringByAppendingPathComponent:@"drive_c/windows/Fonts"];
    [fm createDirectoryAtPath:fontsDir withIntermediateDirectories:YES attributes:nil error:nil];

    // Pick an ASCII-safe symlink filename without spaces so Wine FontLink & registry stay clean.
    NSString *rawName = resolvedPath.lastPathComponent;
    NSString *ext = rawName.pathExtension.lowercaseString;
    if (!ext.length) ext = @"ttc";
    NSString *fileName = rawName;
    BOOL asciiClean = [rawName canBeConvertedToEncoding:NSASCIIStringEncoding] && rawName.length > 0 && ![rawName containsString:@"/"];
    if (!asciiClean) {
        fileName = [NSString stringWithFormat:@"MachBoxCJK.%@", ext];
    } else if ([rawName containsString:@" "]) {
        fileName = [rawName stringByReplacingOccurrencesOfString:@" " withString:@"_"];
    }

    // Remove stale CJK font symlinks if we switched to a different system font.
    NSArray<NSString *> *staleNames = @[@"PingFangUI.ttc", @"HiraginoKakuGothic.ttc"];
    for (NSString *sn in staleNames) {
        if (![fileName isEqualToString:sn]) {
            NSString *staleLink = [fontsDir stringByAppendingPathComponent:sn];
            NSDictionary *attrs = [fm attributesOfItemAtPath:staleLink error:nil];
            if ([attrs[NSFileType] isEqualToString:NSFileTypeSymbolicLink]) {
                [fm removeItemAtPath:staleLink error:nil];
                mc_log_cjk_font([NSString stringWithFormat:@"[cjk-font] removed stale %@ symlink", sn]);
            }
        }
    }

    NSString *linkPath = [fontsDir stringByAppendingPathComponent:fileName];
    NSString *curDest = [fm destinationOfSymbolicLinkAtPath:linkPath error:nil];
    if (![curDest isEqualToString:resolvedPath]) {
        [fm removeItemAtPath:linkPath error:nil];
        NSError *lnkErr = nil;
        if (![fm createSymbolicLinkAtPath:linkPath withDestinationPath:resolvedPath error:&lnkErr]) {
            mc_log_cjk_font([NSString stringWithFormat:@"[cjk-font] WARN: symlink %@ -> %@ failed: %@",
                             linkPath, resolvedPath, lnkErr.localizedDescription ?: @"unknown"]);
            return;
        }
    }

    NSString *sysRegPath = [prefixDir stringByAppendingPathComponent:@"system.reg"];
    NSString *regContent = [NSString stringWithContentsOfFile:sysRegPath encoding:NSUTF8StringEncoding error:nil];
    BOOL regUpdated = NO;
    if (regContent.length > 0) {
        bool changed = false;
        char *patched = mb_reg_patch_cjk_fonts(regContent.UTF8String,
                                               fileName.UTF8String,
                                               resolvedFamily.UTF8String,
                                               &changed);
        if (patched && changed) {
            NSData *pd = [NSData dataWithBytes:patched length:strlen(patched)];
            mc_madeira_write_atomic_file(sysRegPath, pd);
            regUpdated = YES;
        }
        if (patched) free(patched);
    }

    mc_log_cjk_font([NSString stringWithFormat:@"[cjk-font] mounted %@ -> %@ (family=\"%@\", reg_updated=%d)",
                     linkPath.lastPathComponent, resolvedPath, resolvedFamily, regUpdated ? 1 : 0]);
}

#ifdef __cplusplus
}
#endif

static bool g_early_pool_released = false;
static vm_address_t g_madeira_exe_window_size = MADEIRA_VA_MIN_WINDOW_BYTES;
static bool g_jit_pool_ready = false;
static void *g_pool_rx = NULL;
static void *g_pool_rw = NULL;
static size_t g_pool_size = 0;
static void *g_fallback_probe = NULL;
static size_t g_fallback_probe_len = 0;

static pthread_mutex_t g_text_cb_lock = PTHREAD_MUTEX_INITIALIZER;
static MachBoxMadeiraTextInputCallback g_text_input_cb = NULL;
static void *g_text_input_ctx = NULL;
static int g_in_text_probe = 0;
static unsigned int g_last_cursor_serial = 0;
static bool g_cursor_is_ibeam = false;
static bool g_last_text_active = false;
static double g_last_probe_time = 0.0;
static double g_last_retrigger_time = 0.0;
static double g_last_touch_up_time = -10.0;
static int32_t g_last_touch_x = 0;
static int32_t g_last_touch_y = 0;
static uint32_t g_touch_mouse_mode = 0;
static int g_cursor_locked_for_3d = 0;
static int32_t g_prev_cursor_px = -1;
static int32_t g_prev_cursor_py = -1;
static uint32_t g_center_snap_count = 0;
static double g_center_snap_window_start = 0.0;
static int32_t g_last_caret_x = -1;
static int32_t g_last_caret_y = -1;
static void *g_last_ime_hwnd = NULL;
static void *g_last_ime_himc = NULL;
static uintptr_t g_last_ime_client_ptr = 0;
static uint32_t g_cursor_bgra_buf[WINIOS_CURSOR_MAX * WINIOS_CURSOR_MAX];
static pthread_mutex_t g_client_rect_lock = PTHREAD_MUTEX_INITIALIZER;
static int g_cached_cx = 0, g_cached_cy = 0, g_cached_cw = 0, g_cached_ch = 0;
static bool g_has_cached_client = false;

static bool mc_query_game_rect(int *cx_out, int *cy_out, int *cw_out, int *ch_out) {
    int cx = 0, cy = 0, cw = 0, ch = 0;
    bool gotClient = false;
    if ([NSThread isMainThread]) {
        if (winios_game_client_rect(&cx, &cy, &cw, &ch) != 0 && cw > 0 && ch > 0) {
            gotClient = true;
            pthread_mutex_lock(&g_client_rect_lock);
            g_cached_cx = cx;
            g_cached_cy = cy;
            g_cached_cw = cw;
            g_cached_ch = ch;
            g_has_cached_client = true;
            pthread_mutex_unlock(&g_client_rect_lock);
        } else {
            pthread_mutex_lock(&g_client_rect_lock);
            g_has_cached_client = false;
            pthread_mutex_unlock(&g_client_rect_lock);
        }
    } else {
        pthread_mutex_lock(&g_client_rect_lock);
        if (g_has_cached_client && g_cached_cw > 0 && g_cached_ch > 0) {
            cx = g_cached_cx;
            cy = g_cached_cy;
            cw = g_cached_cw;
            ch = g_cached_ch;
            gotClient = true;
        }
        pthread_mutex_unlock(&g_client_rect_lock);
    }
    if (!gotClient) {
        cx = 0;
        cy = 0;
        winios_screen_size(&cw, &ch);
        if (cw <= 0 || ch <= 0) {
            const char *envW = getenv("MADEIRA_SCREEN_W");
            const char *envH = getenv("MADEIRA_SCREEN_H");
            cw = (envW && atoi(envW) > 0) ? atoi(envW) : 1280;
            ch = (envH && atoi(envH) > 0) ? atoi(envH) : 720;
        }
    }
    if (cx_out) *cx_out = cx;
    if (cy_out) *cy_out = cy;
    if (cw_out) *cw_out = cw;
    if (ch_out) *ch_out = ch;
    return gotClient;
}

static void mc_madeira_cursor_notify(void) {
    if (__atomic_exchange_n(&g_in_text_probe, 1, __ATOMIC_ACQ_REL) != 0) {
        return;
    }

    struct winios_direct_cursor_state st;
    memset(&st, 0, sizeof(st));
    winios_direct_cursor_get(&st);

    if (wine_process_is_running() == 0) {
        __atomic_store_n(&g_in_text_probe, 0, __ATOMIC_RELEASE);
        return;
    }

    double now = CACurrentMediaTime();

    // Anti-2D-custom-cursor 3D lock detector:
    // NEVER infer 3D camera lock from st.shown == 0 (2D games call ShowCursor(FALSE) and draw their own cursor).
    // Only mark locked if NtUserGetClipCursor pins cursor to a tiny rect (<= 64x64) OR the game repeatedly
    // warps/recenters the cursor back to screen center within a 0.5s window.
    int32_t clipRect[4] = {0, 0, 0, 0};
    bool tightClip = false;
    if (NtUserGetClipCursor(clipRect) != 0) {
        int32_t cw = clipRect[2] - clipRect[0];
        int32_t ch = clipRect[3] - clipRect[1];
        if (cw > 0 && ch > 0 && cw <= 64 && ch <= 64) {
            tightClip = true;
        }
    }

    int gw = 1280, gh = 720;
    winios_screen_size(&gw, &gh);
    if (gw <= 0) gw = 1280;
    if (gh <= 0) gh = 720;
    int32_t midX = gw / 2;
    int32_t midY = gh / 2;
    bool nearCenter = (abs(st.x - midX) <= 4 && abs(st.y - midY) <= 4);
    bool wasAway = (g_prev_cursor_px >= 0 && (abs(g_prev_cursor_px - midX) > 10 || abs(g_prev_cursor_py - midY) > 10));
    if (nearCenter && wasAway) {
        if (g_center_snap_window_start <= 0.0 || (now - g_center_snap_window_start) > 0.6) {
            g_center_snap_window_start = now;
            g_center_snap_count = 1;
        } else {
            g_center_snap_count++;
        }
    } else if ((now - g_center_snap_window_start) > 0.9) {
        g_center_snap_count = 0;
    }
    g_prev_cursor_px = st.x;
    g_prev_cursor_py = st.y;
    bool recentered = (g_center_snap_count >= 3);
    __atomic_store_n(&g_cursor_locked_for_3d, (tightClip || recentered) ? 1 : 0, __ATOMIC_RELEASE);

    double touchTime = g_last_touch_up_time;
    double dtTap = now - touchTime;
    bool serialChanged = (st.image_serial != 0 && st.image_serial != g_last_cursor_serial);
    if (!serialChanged && !(dtTap >= 0.0 && dtTap < 1.2) && (now - g_last_probe_time) < 0.08) {
        __atomic_store_n(&g_in_text_probe, 0, __ATOMIC_RELEASE);
        return;
    }
    g_last_probe_time = now;

    if (serialChanged) {
        struct winios_direct_cursor_state img;
        memset(&img, 0, sizeof(img));
        unsigned int copied = winios_direct_cursor_copy_image(g_cursor_bgra_buf, sizeof(g_cursor_bgra_buf), &img);
        if (copied != 0) {
            g_cursor_is_ibeam = mc_is_ibeam_cursor_bgra(g_cursor_bgra_buf, img.w, img.h, img.hot_x, img.hot_y);
            g_last_cursor_serial = copied;
        }
    }

    MBWineGuiThreadInfo gui;
    memset(&gui, 0, sizeof(gui));
    gui.cbSize = sizeof(gui);
    bool haveGui = (NtUserGetGUIThreadInfo(0, &gui) != 0);
    bool hasCaret = haveGui && ((gui.hwndCaret != NULL) || ((gui.flags & 0x1u) != 0));
    int32_t caretPt[2] = {0, 0};
    if (NtUserGetCaretPos(caretPt) != 0) {
        bool caretMoved = (caretPt[0] != g_last_caret_x || caretPt[1] != g_last_caret_y);
        if ((caretPt[0] > 0 || caretPt[1] > 0) && dtTap >= 0.0 && dtTap < 1.2 && caretMoved) {
            hasCaret = true;
            g_last_caret_x = caretPt[0];
            g_last_caret_y = caretPt[1];
        }
    }
    bool isEditClass = false;

    if (haveGui && gui.hwndFocus != NULL) {
        uint16_t wbuf[64];
        memset(wbuf, 0, sizeof(wbuf));
        MBWineUnicodeString ustr;
        ustr.Length = 0;
        ustr.MaximumLength = (uint16_t)sizeof(wbuf);
        ustr.Buffer = wbuf;
        int32_t nchars = NtUserGetClassName(gui.hwndFocus, 0, &ustr);
        if (nchars > 0) {
            if (nchars > 63) nchars = 63;
            char cls[64];
            for (int32_t i = 0; i < nchars; i++) {
                uint16_t ch = wbuf[i];
                cls[i] = (ch > 0 && ch < 0x80) ? (char)ch : '?';
            }
            cls[nchars] = '\0';
            isEditClass = mc_is_win32_text_input_class(cls);
        }
    }

    bool hasImeFocus = false;
    if (haveGui && gui.hwndFocus != NULL) {
        void *himc = get_window_input_context(gui.hwndFocus);
        uintptr_t clientPtr = himc ? NtUserQueryInputContext(himc, 0 /* NtUserInputContextClientPtr */) : 0;
        bool imeChanged = (gui.hwndFocus != g_last_ime_hwnd) ||
                          (himc != g_last_ime_himc) ||
                          (clientPtr != g_last_ime_client_ptr);
        if (himc != NULL && clientPtr != 0 && imeChanged && dtTap >= 0.0 && dtTap < 1.2) {
            hasImeFocus = true;
        }
        g_last_ime_hwnd = gui.hwndFocus;
        g_last_ime_himc = himc;
        g_last_ime_client_ptr = clientPtr;
    } else {
        g_last_ime_hwnd = NULL;
        g_last_ime_himc = NULL;
        g_last_ime_client_ptr = 0;
    }

    bool active = hasCaret || isEditClass || hasImeFocus || (g_cursor_is_ibeam && dtTap >= 0.0 && dtTap < 1.2);
    const char *reason = hasCaret ? "win32_caret"
                                  : (isEditClass ? "win32_edit"
                                                 : (hasImeFocus ? "win32_ime"
                                                                : (active ? "ibeam_cursor" : "none")));
    bool changed = (active != g_last_text_active);
    bool retrigger = (active && dtTap >= 0.0 && dtTap < 0.8 && (now - g_last_retrigger_time) > 0.5);

    if (changed || retrigger) {
        g_last_text_active = active;
        if (retrigger) g_last_retrigger_time = now;

        MachBoxMadeiraTextInputCallback cb = NULL;
        void *ctx = NULL;
        pthread_mutex_lock(&g_text_cb_lock);
        cb = g_text_input_cb;
        ctx = g_text_input_ctx;
        pthread_mutex_unlock(&g_text_cb_lock);

        if (cb) {
            dispatch_async(dispatch_get_main_queue(), ^{
                cb(active, reason, ctx);
            });
        }
    }

    __atomic_store_n(&g_in_text_probe, 0, __ATOMIC_RELEASE);
}

static void write_err(char *buf, size_t len, const char *msg) {
    if (!buf || len == 0 || !msg) return;
    snprintf(buf, len, "%s", msg);
}

static bool is_all_digits(const char *s) {
    if (!s || !s[0]) return false;
    for (const char *p = s; *p; p++) {
        if (*p < '0' || *p > '9') return false;
    }
    return true;
}

static bool is_pe64_executable(const char *path) {
    if (!path || !path[0]) return false;
    FILE *fp = fopen(path, "rb");
    if (!fp) return false;
    uint8_t dos[0x40];
    if (fread(dos, 1, sizeof(dos), fp) != sizeof(dos) || dos[0] != 'M' || dos[1] != 'Z') {
        fclose(fp);
        return false;
    }
    uint32_t pe_off = (uint32_t)dos[0x3c] | ((uint32_t)dos[0x3d] << 8) |
                      ((uint32_t)dos[0x3e] << 16) | ((uint32_t)dos[0x3f] << 24);
    if (fseeko(fp, (off_t)pe_off, SEEK_SET) != 0) {
        fclose(fp);
        return false;
    }
    uint8_t pe_hdr[6];
    if (fread(pe_hdr, 1, sizeof(pe_hdr), fp) != sizeof(pe_hdr)) {
        fclose(fp);
        return false;
    }
    fclose(fp);
    if (pe_hdr[0] != 'P' || pe_hdr[1] != 'E' || pe_hdr[2] != 0 || pe_hdr[3] != 0) {
        return false;
    }
    uint16_t machine = (uint16_t)pe_hdr[4] | ((uint16_t)pe_hdr[5] << 8);
    return machine == 0x8664;
}

static inline uint16_t mb_pe_rd_u16(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static inline uint32_t mb_pe_rd_u32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

struct MBPeSection {
    uint32_t virtual_address;
    uint32_t virtual_size;
    uint32_t raw_offset;
    uint32_t raw_size;
};

static bool mb_pe_rva_to_off(uint32_t rva, const struct MBPeSection *secs, uint16_t nsec, uint64_t fsize, uint64_t *out_off) {
    for (uint16_t i = 0; i < nsec; i++) {
        uint64_t va = secs[i].virtual_address;
        uint64_t span = secs[i].virtual_size > secs[i].raw_size ? secs[i].virtual_size : secs[i].raw_size;
        if (span == 0) continue;
        if ((uint64_t)rva >= va && (uint64_t)rva < va + span) {
            uint64_t delta = (uint64_t)rva - va;
            if (delta >= secs[i].raw_size) return false;
            uint64_t off = (uint64_t)secs[i].raw_offset + delta;
            if (off >= fsize) return false;
            *out_off = off;
            return true;
        }
    }
    return false;
}

static NSSet<NSString *> *MCMadeiraCollectPeImports(const char *path) {
    NSMutableSet<NSString *> *imports = [NSMutableSet set];
    if (!path || !path[0]) return imports;
    FILE *fp = fopen(path, "rb");
    if (!fp) return imports;
    if (fseeko(fp, 0, SEEK_END) != 0) { fclose(fp); return imports; }
    off_t endPos = ftello(fp);
    if (endPos <= 0) { fclose(fp); return imports; }
    uint64_t fsize = (uint64_t)endPos;
    if (fsize < 0x40 || fseeko(fp, 0, SEEK_SET) != 0) { fclose(fp); return imports; }

    uint8_t dos[0x40];
    if (fread(dos, 1, sizeof(dos), fp) != sizeof(dos) || dos[0] != 'M' || dos[1] != 'Z') {
        fclose(fp);
        return imports;
    }
    uint64_t peOff = mb_pe_rd_u32(dos + 0x3c);
    if (peOff < 0x40 || peOff + 24 > fsize || fseeko(fp, (off_t)peOff, SEEK_SET) != 0) {
        fclose(fp);
        return imports;
    }
    uint8_t peHdr[24];
    if (fread(peHdr, 1, sizeof(peHdr), fp) != sizeof(peHdr) ||
        peHdr[0] != 'P' || peHdr[1] != 'E' || peHdr[2] != 0 || peHdr[3] != 0) {
        fclose(fp);
        return imports;
    }
    uint16_t numSections = mb_pe_rd_u16(peHdr + 6);
    uint16_t optSize = mb_pe_rd_u16(peHdr + 20);
    if (numSections == 0 || numSections > 96 || optSize < 112 || peOff + 24 + optSize > fsize) {
        fclose(fp);
        return imports;
    }
    uint8_t optBuf[240];
    size_t optRead = optSize < sizeof(optBuf) ? optSize : sizeof(optBuf);
    if (fread(optBuf, 1, optRead, fp) != optRead) {
        fclose(fp);
        return imports;
    }
    uint16_t magic = mb_pe_rd_u16(optBuf);
    size_t dirBase = 0;
    size_t numRvaOff = 0;
    if (magic == 0x20B) { numRvaOff = 108; dirBase = 112; }
    else if (magic == 0x10B) { numRvaOff = 92; dirBase = 96; }
    else { fclose(fp); return imports; }
    if (optRead < dirBase + 16) { fclose(fp); return imports; }
    uint32_t numRvas = mb_pe_rd_u32(optBuf + numRvaOff);
    if (numRvas < 2) { fclose(fp); return imports; }
    uint32_t importRva = mb_pe_rd_u32(optBuf + dirBase + 8);
    uint32_t importSize = mb_pe_rd_u32(optBuf + dirBase + 12);
    if (importRva == 0 || importSize == 0) { fclose(fp); return imports; }

    uint64_t secOff = peOff + 24 + optSize;
    uint64_t secBytes = (uint64_t)numSections * 40ULL;
    if (secOff + secBytes > fsize || fseeko(fp, (off_t)secOff, SEEK_SET) != 0) {
        fclose(fp);
        return imports;
    }
    struct MBPeSection secs[96];
    memset(secs, 0, sizeof(secs));
    for (uint16_t i = 0; i < numSections; i++) {
        uint8_t sbuf[40];
        if (fread(sbuf, 1, sizeof(sbuf), fp) != sizeof(sbuf)) { fclose(fp); return imports; }
        secs[i].virtual_size = mb_pe_rd_u32(sbuf + 8);
        secs[i].virtual_address = mb_pe_rd_u32(sbuf + 12);
        secs[i].raw_size = mb_pe_rd_u32(sbuf + 16);
        secs[i].raw_offset = mb_pe_rd_u32(sbuf + 20);
    }

    uint64_t descOff = 0;
    if (!mb_pe_rva_to_off(importRva, secs, numSections, fsize, &descOff)) {
        fclose(fp);
        return imports;
    }
    for (uint32_t i = 0; i < 256; i++) {
        uint64_t cur = descOff + (uint64_t)i * 20ULL;
        if (cur + 20 > fsize || fseeko(fp, (off_t)cur, SEEK_SET) != 0) break;
        uint8_t desc[20];
        if (fread(desc, 1, sizeof(desc), fp) != sizeof(desc)) break;
        uint32_t origThunk = mb_pe_rd_u32(desc);
        uint32_t nameRva = mb_pe_rd_u32(desc + 12);
        uint32_t firstThunk = mb_pe_rd_u32(desc + 16);
        if (origThunk == 0 && nameRva == 0 && firstThunk == 0) break;
        if (nameRva == 0) continue;
        uint64_t nameOff = 0;
        if (!mb_pe_rva_to_off(nameRva, secs, numSections, fsize, &nameOff)) continue;
        if (fseeko(fp, (off_t)nameOff, SEEK_SET) != 0) continue;
        char nameBuf[64];
        size_t maxRead = (fsize - nameOff < 63) ? (size_t)(fsize - nameOff) : 63;
        size_t got = fread(nameBuf, 1, maxRead, fp);
        nameBuf[got] = '\0';
        for (size_t k = 0; k < got && nameBuf[k] != '\0'; k++) {
            if (nameBuf[k] >= 'A' && nameBuf[k] <= 'Z') nameBuf[k] = (char)(nameBuf[k] + ('a' - 'A'));
            else if ((unsigned char)nameBuf[k] < 0x20 || (unsigned char)nameBuf[k] > 0x7e) { nameBuf[k] = '\0'; break; }
        }
        if (nameBuf[0] != '\0') {
            [imports addObject:@(nameBuf)];
        }
    }
    fclose(fp);
    return imports;
}

/* BEGIN_MC_REG_CLEAN_AUDIO_NAMES */
static bool mc_ascii_ieq_n(const char *a, const char *b, size_t n) {
    for (size_t i = 0; i < n; i++) {
        unsigned char ca = (unsigned char)a[i];
        unsigned char cb = (unsigned char)b[i];
        if (ca >= 'A' && ca <= 'Z') ca = (unsigned char)(ca + ('a' - 'A'));
        if (cb >= 'A' && cb <= 'Z') cb = (unsigned char)(cb + ('a' - 'A'));
        if (ca != cb) return false;
    }
    return true;
}

static bool mc_ascii_icontains_n(const char *hay, size_t hay_len, const char *needle) {
    size_t nlen = strlen(needle);
    if (nlen == 0) return true;
    if (hay_len < nlen) return false;
    for (size_t i = 0; i + nlen <= hay_len; i++) {
        if (mc_ascii_ieq_n(hay + i, needle, nlen)) return true;
    }
    return false;
}

static bool mc_unwrap_audio_prefix_once(const char *s, size_t len, const char *prefix,
                                        const char **out_s, size_t *out_len) {
    size_t plen = strlen(prefix);
    if (len <= plen + 3) return false;
    if (memcmp(s, prefix, plen) != 0 || s[plen] != ' ' || s[plen + 1] != '(' || s[len - 1] != ')') {
        return false;
    }
    int depth = 1;
    for (size_t i = plen + 2; i < len - 1; i++) {
        if (s[i] == '(') depth++;
        else if (s[i] == ')' && --depth == 0) return false;
    }
    *out_s = s + plen + 2;
    *out_len = len - (plen + 3);
    return true;
}

static char *mc_reg_clean_audio_names(const char *input, size_t input_len,
                                      size_t *out_len, bool *out_changed,
                                      unsigned *out_fixed) {
    static const char kAudioRoot[] =
        "[Software\\\\Microsoft\\\\Windows\\\\CurrentVersion\\\\MMDevices\\\\Audio\\\\";
    static const char kIfaceFriendlyKey[] =
        "\"{026E516E-B814-414B-83CD-856D6FEF4822},2\"=\"";
    static const char kDeviceFriendlyKey[] =
        "\"{A45C254E-DF1C-4EFD-8020-67D146A850E0},14\"=\"";
    static const char kTargetBase[] = "iOS Null";

    const size_t kAudioRootLen = sizeof(kAudioRoot) - 1;
    const size_t kIfaceKeyLen = sizeof(kIfaceFriendlyKey) - 1;
    const size_t kDeviceKeyLen = sizeof(kDeviceFriendlyKey) - 1;
    const size_t kTargetBaseLen = sizeof(kTargetBase) - 1;

    if (out_len) *out_len = 0;
    if (out_changed) *out_changed = false;
    if (out_fixed) *out_fixed = 0;
    if (!input || input_len == 0) return NULL;

    bool in_audio_section = false;
    bool is_capture_section = false;
    bool changed = false;
    unsigned fixed = 0;

    char *out = NULL;
    size_t out_used = 0;
    size_t out_cap = 0;

    size_t pos = 0;
    while (pos < input_len) {
        const char *line = input + pos;
        const char *nl = (const char *)memchr(line, '\n', input_len - pos);
        size_t full_len = nl ? (size_t)((nl - line) + 1) : (input_len - pos);
        size_t content_len = nl ? (size_t)(nl - line) : (input_len - pos);
        bool has_cr = (content_len > 0 && line[content_len - 1] == '\r');
        size_t text_len = has_cr ? (content_len - 1) : content_len;

        const char *repl_val = NULL;
        size_t repl_val_len = 0;
        size_t key_prefix_len = 0;

        if (text_len > 0 && line[0] == '[') {
            in_audio_section = (text_len >= kAudioRootLen &&
                                mc_ascii_ieq_n(line, kAudioRoot, kAudioRootLen));
            is_capture_section = (in_audio_section &&
                                  mc_ascii_icontains_n(line + kAudioRootLen,
                                                       text_len - kAudioRootLen,
                                                       "Capture\\\\"));
        } else if (in_audio_section) {
            bool is_iface = false;
            if (text_len > kIfaceKeyLen && mc_ascii_ieq_n(line, kIfaceFriendlyKey, kIfaceKeyLen)) {
                key_prefix_len = kIfaceKeyLen;
                is_iface = true;
            } else if (text_len > kDeviceKeyLen && mc_ascii_ieq_n(line, kDeviceFriendlyKey, kDeviceKeyLen)) {
                key_prefix_len = kDeviceKeyLen;
            }
            if (key_prefix_len > 0 && line[text_len - 1] == '"') {
                const char *val = line + key_prefix_len;
                size_t val_len = text_len - key_prefix_len - 1;
                const char *cur = val;
                size_t cur_len = val_len;
                unsigned layers = 0;
                const char *inner_kind = NULL;
                for (;;) {
                    const char *next = NULL;
                    size_t next_len = 0;
                    if (mc_unwrap_audio_prefix_once(cur, cur_len, "Speakers", &next, &next_len)) {
                        cur = next;
                        cur_len = next_len;
                        inner_kind = "Speakers";
                        layers++;
                        continue;
                    }
                    if (mc_unwrap_audio_prefix_once(cur, cur_len, "Microphone", &next, &next_len)) {
                        cur = next;
                        cur_len = next_len;
                        inner_kind = "Microphone";
                        layers++;
                        continue;
                    }
                    break;
                }
                if (layers > 0 && cur_len == kTargetBaseLen && memcmp(cur, kTargetBase, kTargetBaseLen) == 0) {
                    if (is_iface) {
                        repl_val = "iOS Null";
                        repl_val_len = sizeof("iOS Null") - 1;
                    } else if (layers >= 2) {
                        if (is_capture_section || (inner_kind && strcmp(inner_kind, "Microphone") == 0)) {
                            repl_val = "Microphone (iOS Null)";
                            repl_val_len = sizeof("Microphone (iOS Null)") - 1;
                        } else {
                            repl_val = "Speakers (iOS Null)";
                            repl_val_len = sizeof("Speakers (iOS Null)") - 1;
                        }
                    }
                    if (repl_val && (repl_val_len != val_len || memcmp(val, repl_val, val_len) != 0)) {
                        changed = true;
                        fixed++;
                    } else {
                        repl_val = NULL;
                    }
                }
            }
        }

        if (repl_val) {
            size_t tail_len = full_len - (text_len - 1); /* closing quote + optional \r + optional \n */
            size_t new_line_len = key_prefix_len + repl_val_len + tail_len;
            if (!out) {
                out_cap = input_len + 64;
                out = (char *)malloc(out_cap);
                if (!out) return NULL;
                if (pos > 0) {
                    memcpy(out, input, pos);
                    out_used = pos;
                }
            }
            if (out_used + new_line_len + 1 > out_cap) {
                size_t new_cap = (out_cap * 2 > out_used + new_line_len + 1)
                    ? out_cap * 2 : (out_used + new_line_len + 65);
                char *tmp = (char *)realloc(out, new_cap);
                if (!tmp) {
                    free(out);
                    return NULL;
                }
                out = tmp;
                out_cap = new_cap;
            }
            memcpy(out + out_used, line, key_prefix_len);
            out_used += key_prefix_len;
            memcpy(out + out_used, repl_val, repl_val_len);
            out_used += repl_val_len;
            memcpy(out + out_used, line + (text_len - 1), tail_len);
            out_used += tail_len;
        } else if (out) {
            if (out_used + full_len + 1 > out_cap) {
                size_t new_cap = (out_cap * 2 > out_used + full_len + 1)
                    ? out_cap * 2 : (out_used + full_len + 65);
                char *tmp = (char *)realloc(out, new_cap);
                if (!tmp) {
                    free(out);
                    return NULL;
                }
                out = tmp;
                out_cap = new_cap;
            }
            memcpy(out + out_used, line, full_len);
            out_used += full_len;
        }

        pos += full_len;
    }

    if (!changed) {
        free(out);
        return NULL;
    }
    out[out_used] = '\0';
    if (out_len) *out_len = out_used;
    if (out_changed) *out_changed = true;
    if (out_fixed) *out_fixed = fixed;
    return out;
}
/* END_MC_REG_CLEAN_AUDIO_NAMES */

static void MCMadeiraCleanAudioRegNames(NSString *prefixDir) {
    if (!prefixDir.length) return;
    NSString *sysRegPath = [prefixDir stringByAppendingPathComponent:@"system.reg"];
    NSData *raw = [NSData dataWithContentsOfFile:sysRegPath options:NSDataReadingMappedIfSafe error:nil];
    if (!raw || raw.length == 0) return;
    size_t cleanedLen = 0;
    bool changed = false;
    unsigned fixed = 0;
    char *cleaned = mc_reg_clean_audio_names((const char *)raw.bytes, (size_t)raw.length,
                                             &cleanedLen, &changed, &fixed);
    if (cleaned && changed && cleanedLen > 0) {
        NSData *outData = [NSData dataWithBytes:cleaned length:cleanedLen];
        mc_madeira_write_atomic_file(sysRegPath, outData);
        fprintf(stderr, "[x86-preflight] cleaned %u nested MMDevices audio name(s) in system.reg (%lu -> %lu B)\n",
                fixed, (unsigned long)raw.length, (unsigned long)cleanedLen);
        fflush(stderr);
    }
    if (cleaned) free(cleaned);
}

static void MCMadeiraRunX86Preflight(NSFileManager *fm, NSString *prefixDir, NSString *exePath) {
    if (!fm || !prefixDir.length) return;
    MCMadeiraCleanAudioRegNames(prefixDir);
    // Remove stale trace flag on x86 launch unless explicitly kept by env.
    const char *traceEnv = getenv("MACHBOX_STEAM_BRIDGE_TRACE");
    if (!(traceEnv && strcmp(traceEnv, "1") == 0)) {
        const char *homeDir = getenv("HOME");
        if (homeDir && homeDir[0]) {
            NSString *staleFlag = [NSString stringWithFormat:@"%s/Documents/machbox_steam_trace.flag", homeDir];
            if (unlink(staleFlag.fileSystemRepresentation) == 0) {
                fprintf(stderr, "[x86-preflight] removed stale machbox_steam_trace.flag\n");
                fflush(stderr);
            }
        }
    }

    static NSArray<NSString *> *kWatchedDlls = nil;
    static NSDictionary<NSString *, NSString *> *kSiblingAliases = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kWatchedDlls = @[
            @"vcruntime140.dll",
            @"vcruntime140_1.dll",
            @"msvcp140.dll",
            @"d3dcompiler_47.dll",
            @"xinput1_3.dll",
            @"xinput1_4.dll",
            @"xaudio2_7.dll",
            @"xaudio2_9.dll",
            @"mfplat.dll",
        ];
        kSiblingAliases = @{
            @"xinput1_4.dll": @"xinput1_3.dll",
            @"xinput1_3.dll": @"xinput1_4.dll",
            @"xaudio2_9.dll": @"xaudio2_7.dll",
            @"xaudio2_7.dll": @"xaudio2_9.dll",
        };
    });

    NSSet<NSString *> *peImports = MCMadeiraCollectPeImports(exePath.fileSystemRepresentation);
    NSString *sys32Dir = [prefixDir stringByAppendingPathComponent:@"drive_c/windows/system32"];
    NSMutableDictionary<NSString *, NSString *> *sys32LowerMap = [NSMutableDictionary dictionary];
    NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:sys32Dir error:nil];
    for (NSString *entry in entries) {
        sys32LowerMap[entry.lowercaseString] = entry;
    }

    NSUInteger presentCount = 0;
    NSUInteger linkedCount = 0;
    NSMutableArray<NSString *> *missing = [NSMutableArray array];

    for (NSString *dll in kWatchedDlls) {
        if (sys32LowerMap[dll]) {
            presentCount++;
            continue;
        }
        NSString *siblingKey = kSiblingAliases[dll];
        NSString *siblingActual = siblingKey ? sys32LowerMap[siblingKey] : nil;
        if (siblingActual.length) {
            NSString *dstPath = [sys32Dir stringByAppendingPathComponent:dll];
            struct stat st;
            if (lstat(dstPath.fileSystemRepresentation, &st) != 0 &&
                symlink(siblingActual.UTF8String, dstPath.fileSystemRepresentation) == 0) {
                sys32LowerMap[dll] = dll;
                linkedCount++;
                presentCount++;
                fprintf(stderr, "[x86-preflight] linked %s -> %s\n",
                        dll.UTF8String, siblingActual.UTF8String);
                fflush(stderr);
                continue;
            }
        }
        [missing addObject:dll];
    }

    NSString *missingStr = [missing componentsJoinedByString:@","];
    fprintf(stderr, "[x86-preflight] checked=%lu present=%lu linked=%lu missing=[%s] pe_imports=%lu\n",
            (unsigned long)kWatchedDlls.count,
            (unsigned long)presentCount,
            (unsigned long)linkedCount,
            missingStr.UTF8String ?: "",
            (unsigned long)peImports.count);
    fflush(stderr);
}


/* CP3 follow-up: same-process Steam identity deployment.
 * iOS Madeira is single-process; the game executable keeps the reserved low
 * image window, so we never spawn a boot EXE. The game's stock steam_api64.dll
 * is renamed to steam_api64_orig.dll once, and our proxy (which forwards every
 * export to the original) is installed atomically in its place. The proxy's
 * DllMain publishes GetCurrentProcessId() as HKCU\...\ActiveProcess\pid. */
static void MCMadeiraBridgeLog(NSString *prefixDir, NSString *fmt, ...) {
    if (!prefixDir.length) return;
    NSString *path = [prefixDir stringByAppendingPathComponent:@"steam_bridge_host.log"];
    va_list ap;
    va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *entry = [NSString stringWithFormat:@"[%ld] %@\n", (long)time(NULL), line];
    NSData *data = [entry dataUsingEncoding:NSUTF8StringEncoding];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) {
        [fm createFileAtPath:path contents:nil attributes:nil];
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) return;
    @try {
        [fh seekToEndOfFile];
        [fh writeData:data];
    } @catch (__unused NSException *e) {
    }
    [fh closeFile];
}

static BOOL MCMadeiraFileContainsMarker(NSString *path, const char *marker) {
    if (!path.length || !marker || !marker[0]) return NO;
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (!data || data.length == 0) return NO;
    NSData *needle = [NSData dataWithBytes:marker length:strlen(marker)];
    return [data rangeOfData:needle options:0 range:NSMakeRange(0, data.length)].location != NSNotFound;
}

static BOOL MCMadeiraAtomicReplaceFile(NSString *src, NSString *dst) {
    if (!src.length || !dst.length) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *tmp = [dst stringByAppendingString:@".machbox-new"];
    [fm removeItemAtPath:tmp error:nil];
    if (![fm copyItemAtPath:src toPath:tmp error:nil]) return NO;
    chmod(tmp.fileSystemRepresentation, 0755);
    if (rename(tmp.fileSystemRepresentation, dst.fileSystemRepresentation) != 0) {
        unlink(tmp.fileSystemRepresentation);
        return NO;
    }
    return YES;
}

static void MCMadeiraCollectSteamApiDlls(NSString *root, NSMutableArray<NSString *> *out) {
    if (!root.length) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:root];
    NSUInteger visited = 0;
    for (NSString *rel in en) {
        if (++visited > 20000) break;
        if ([[rel lastPathComponent] caseInsensitiveCompare:@"steam_api64.dll"] == NSOrderedSame) {
            [out addObject:[root stringByAppendingPathComponent:rel]];
        }
    }
}

static NSString *MCMadeiraReadSteamAppIdFile(NSString *path) {
    if (!path.length) return nil;
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!text.length) return nil;
    NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0 || trimmed.length > 16) return nil;
    if (!is_all_digits(trimmed.UTF8String)) return nil;
    return [trimmed copy];
}

static NSString *MCMadeiraAppIdFromManifestDir(NSString *dir) {
    if (!dir.length) return nil;
    NSData *manifestData = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"game_manifest.json"]];
    if (!manifestData) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:manifestData options:0 error:nil];
    if (![obj isKindOfClass:NSDictionary.class]) return nil;
    id sid = ((NSDictionary *)obj)[@"steam_app_id"];
    NSString *value = nil;
    if ([sid isKindOfClass:NSString.class]) value = (NSString *)sid;
    else if ([sid isKindOfClass:NSNumber.class]) value = [(NSNumber *)sid stringValue];
    if (!value.length || !is_all_digits(value.UTF8String) || [value isEqualToString:@"0"]) return nil;
    return [value copy];
}

static bool overlaps_exe_window(vm_address_t base, vm_address_t len) {
    const vm_address_t winBase = MADEIRA_VA_EXE_BASE;
    const vm_address_t winSize = g_madeira_exe_window_size > 0
                                     ? g_madeira_exe_window_size
                                     : (vm_address_t)MADEIRA_VA_MIN_WINDOW_BYTES;
    return madeira_va_overlaps(base, len, winBase, winSize);
}

static bool ensure_jit_pool(bool low_mem, const char *exe_path, char *err_buf, size_t err_buf_len) {
    if (g_jit_pool_ready && g_pool_rx && g_pool_rw && g_pool_size > 0) {
        return true;
    }

    if (!jit_check_debugged()) {
        write_err(err_buf, err_buf_len,
                  "JIT not active (CS_DEBUGGED == 0); attach StikDebug or wireless debugger before launching Madeira x86 games.");
        return false;
    }

    jit_arm_trap_fallback();

    const vm_address_t exeWinBase = MADEIRA_VA_EXE_BASE;
    vm_size_t exeWinSize = (vm_size_t)madeira_window_bytes_from_mb(getenv("MADEIRA_EXE_WINDOW_MB"));
    if (exeWinSize == 0) {
        exeWinSize = (vm_size_t)MADEIRA_VA_MIN_WINDOW_BYTES;
    }
    const uint64_t pe_need = madeira_pe_required_window_bytes(exe_path);
    if (pe_need > exeWinSize) {
        exeWinSize = (vm_size_t)pe_need;
    }
    if (exeWinSize < (vm_size_t)MADEIRA_VA_MIN_WINDOW_BYTES) {
        exeWinSize = (vm_size_t)MADEIRA_VA_MIN_WINDOW_BYTES;
    }
    if (exeWinSize > (vm_size_t)MADEIRA_VA_MAX_WINDOW_BYTES) {
        exeWinSize = (vm_size_t)MADEIRA_VA_MAX_WINDOW_BYTES;
    }

    // Release the early pool placeholder first: the window may need to grow across the old
    // 128 MB boundary. The scan below will find the remaining hole after the larger window.
    vm_address_t earlyPoolBase = (vm_address_t)madeira_early_pool_base;
    vm_size_t earlyPoolSize = (vm_size_t)madeira_early_pool_size;
    if (earlyPoolBase != 0 && !g_early_pool_released) {
        vm_deallocate(mach_task_self(), earlyPoolBase, earlyPoolSize);
        g_early_pool_released = true;
    }

    bool windowHeld = (madeira_early_window_base == exeWinBase &&
                       madeira_early_window_size == exeWinSize);
    if (!windowHeld) {
        if (madeira_early_window_base == exeWinBase && madeira_early_window_size > 0) {
            vm_deallocate(mach_task_self(), exeWinBase, (vm_size_t)madeira_early_window_size);
            madeira_early_window_base = 0;
            madeira_early_window_size = 0;
        }
        for (vm_size_t trySize = exeWinSize; trySize >= (vm_size_t)MADEIRA_VA_MIN_WINDOW_BYTES;
             trySize -= (vm_size_t)MADEIRA_VA_WINDOW_ALIGN) {
            vm_address_t winAddr = exeWinBase;
            if (vm_allocate(mach_task_self(), &winAddr, trySize, 0 /* VM_FLAGS_FIXED */) == KERN_SUCCESS &&
                winAddr == exeWinBase) {
                vm_protect(mach_task_self(), winAddr, trySize, 0, VM_PROT_NONE);
                madeira_early_window_base = exeWinBase;
                madeira_early_window_size = trySize;
                exeWinSize = trySize;
                windowHeld = true;
                break;
            }
            if (trySize <= (vm_size_t)MADEIRA_VA_MIN_WINDOW_BYTES) {
                break;
            }
        }
    }
    g_madeira_exe_window_size = windowHeld ? (vm_address_t)exeWinSize
                                           : (vm_address_t)MADEIRA_VA_MIN_WINDOW_BYTES;
    if (windowHeld) {
        char winStr[64];
        snprintf(winStr, sizeof(winStr), "%lx:%lx", (unsigned long)exeWinBase,
                 (unsigned long)exeWinSize);
        setenv("WINE_IOS_EXE_WINDOW", winStr, 1);
        if (pe_need > exeWinSize) {
            NSLog(@"[Madeira] fixed-base image needs %lluMB window, largest contiguous free window is %lluMB; freeing the JIT pool for the image",
                  (unsigned long long)(pe_need >> 20), (unsigned long long)(exeWinSize >> 20));
        }
    } else {
        unsetenv("WINE_IOS_EXE_WINDOW");
        NSLog(@"[Madeira] executable window reservation failed (requested %lluMB)",
              (unsigned long long)(exeWinSize >> 20));
    }

    const vm_address_t goodLow = 0x119000000ULL;
    // Pin any free gaps below 0x119000000 so first-fit debugger allocation lands >= goodLow.
    {
        const vm_size_t pinChunk = 16ULL << 20;
        int pinned = 0;
        for (int i = 0; i < 32; i++) {
            vm_address_t paddr = 0;
            if (vm_allocate(mach_task_self(), &paddr, pinChunk, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
                break;
            }
            if (paddr >= goodLow) {
                vm_deallocate(mach_task_self(), paddr, pinChunk);
                break;
            }
            vm_protect(mach_task_self(), paddr, pinChunk, FALSE, VM_PROT_NONE);
            pinned++;
            if (paddr + pinChunk >= goodLow) {
                break;
            }
        }
        if (pinned > 0) {
            NSLog(@"[Madeira] Pinned %d x 16MB chunks below 0x119000000", pinned);
        }
    }
    const vm_address_t guestLo = 0x7000000000ULL;
    const vm_address_t guestHi = 0x8000000000ULL;

    typedef struct {
        vm_address_t base;
        vm_address_t size;
    } VAHole;
    VAHole holes[256];
    size_t holeCount = 0;

    vm_address_t scanAddr = goodLow;
    vm_address_t prevEnd = goodLow;
    vm_address_t maxHole = 0;
    bool aboveFits = false;

    while (scanAddr < guestLo) {
        vm_size_t rsize = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj = MACH_PORT_NULL;
        kern_return_t kr = vm_region_64(mach_task_self(), &scanAddr, &rsize,
                                        VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &cnt, &obj);
        if (obj != MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self(), obj);
        }
        if (kr != KERN_SUCCESS) {
            vm_address_t endGap = guestLo - prevEnd;
            if (endGap >= (64ULL << 20) && holeCount < 256) {
                holes[holeCount++] = (VAHole){prevEnd, endGap};
                if (endGap > maxHole) maxHole = endGap;
            }
            break;
        }
        if (scanAddr > prevEnd) {
            vm_address_t gap = (scanAddr < guestLo ? scanAddr : guestLo) - prevEnd;
            if (gap >= (64ULL << 20) && holeCount < 256) {
                holes[holeCount++] = (VAHole){prevEnd, gap};
                if (gap > maxHole) maxHole = gap;
            }
        }
        if (rsize == 0) break;
        prevEnd = scanAddr + rsize;
        scanAddr = prevEnd;
    }

    size_t desiredMax = low_mem ? (256ULL << 20) : (512ULL << 20);
    const char *poolMbEnv = getenv("MADEIRA_JIT_POOL_MB");
    if (poolMbEnv && poolMbEnv[0]) {
        long mb = strtol(poolMbEnv, NULL, 10);
        if (mb >= 64 && mb <= 512) {
            desiredMax = ((size_t)mb) << 20;
        }
    }
    size_t poolSize = desiredMax;
    if (maxHole > 0) {
        vm_address_t alignedHole = (maxHole / (16ULL << 20)) * (16ULL << 20);
        if (alignedHole >= (64ULL << 20) && alignedHole < poolSize) {
            poolSize = (size_t)alignedHole;
        }
    }

    size_t candidates[4] = {
        poolSize,
        poolSize > (256ULL << 20) ? (256ULL << 20) : (128ULL << 20),
        (128ULL << 20),
        (64ULL << 20),
    };

    void *rxPtr = NULL;
    size_t chosenSize = 0;

    for (size_t c = 0; c < 4 && !rxPtr; c++) {
        size_t reqSize = candidates[c];
        if (reqSize == 0) continue;
        if (c > 0 && reqSize == candidates[c - 1]) continue;

        aboveFits = false;
        for (size_t i = 0; i < holeCount; i++) {
            if ((holes[i].base + holes[i].size) > earlyPoolBase && holes[i].size >= reqSize) {
                aboveFits = true;
                break;
            }
        }

        VAHole plugs[128];
        size_t plugCount = 0;
        if (earlyPoolBase != 0 && windowHeld && aboveFits) {
            for (size_t i = 0; i < holeCount && plugCount < 128; i++) {
                if ((holes[i].base + holes[i].size) <= earlyPoolBase && holes[i].size >= reqSize) {
                    vm_address_t a = holes[i].base;
                    if (vm_allocate(mach_task_self(), &a, (vm_size_t)holes[i].size, 0 /* FIXED */) == KERN_SUCCESS &&
                        a == holes[i].base) {
                        plugs[plugCount++] = holes[i];
                    } else if (a != holes[i].base) {
                        vm_deallocate(mach_task_self(), a, (vm_size_t)holes[i].size);
                    }
                }
            }
        }

        for (int attempt = 0; attempt < 3; attempt++) {
            void *p = jit26_prepare_region(NULL, reqSize);
            if (!p) break;
            vm_address_t a = (vm_address_t)p;
            bool inGuestWindow = (a + reqSize) > guestLo && a < guestHi;
            bool hitsExe = overlaps_exe_window(a, reqSize);
            if (a >= goodLow && !inGuestWindow && !hitsExe) {
                rxPtr = p;
                chosenSize = reqSize;
                break;
            }
            vm_deallocate(mach_task_self(), a, (vm_size_t)reqSize);
        }

        for (size_t i = 0; i < plugCount; i++) {
            vm_deallocate(mach_task_self(), plugs[i].base, (vm_size_t)plugs[i].size);
        }
    }

    if (!rxPtr || chosenSize == 0) {
        write_err(err_buf, err_buf_len,
                  "Failed to allocate TXM dual-mapped JIT pool in valid virtual address window.");
        return false;
    }

    vm_address_t rwAddr = 0;
    vm_prot_t curProt = 0, maxProt = 0;
    kern_return_t kr = vm_remap(mach_task_self(), &rwAddr, (vm_size_t)chosenSize, 0,
                                VM_FLAGS_ANYWHERE, mach_task_self(),
                                (vm_address_t)rxPtr, FALSE, &curProt, &maxProt, VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS) {
        vm_deallocate(mach_task_self(), (vm_address_t)rxPtr, (vm_size_t)chosenSize);
        write_err(err_buf, err_buf_len, "vm_remap RW mirror for JIT pool failed");
        return false;
    }
    kr = vm_protect(mach_task_self(), rwAddr, (vm_size_t)chosenSize, FALSE, VM_PROT_READ | VM_PROT_WRITE);
    if (kr != KERN_SUCCESS) {
        vm_deallocate(mach_task_self(), rwAddr, (vm_size_t)chosenSize);
        vm_deallocate(mach_task_self(), (vm_address_t)rxPtr, (vm_size_t)chosenSize);
        write_err(err_buf, err_buf_len, "vm_protect RW mirror for JIT pool failed");
        return false;
    }

    (void)jit_make_region_no_footprint((void *)rwAddr, chosenSize, "pool-RW-alias");

    char buf[64];
    snprintf(buf, sizeof(buf), "%lx", (unsigned long)(uintptr_t)rxPtr);
    setenv("WINE_IOS_JIT_RX", buf, 1);
    snprintf(buf, sizeof(buf), "%lx", (unsigned long)rwAddr);
    setenv("WINE_IOS_JIT_RW", buf, 1);
    snprintf(buf, sizeof(buf), "%lx", (unsigned long)chosenSize);
    setenv("WINE_IOS_JIT_SIZE", buf, 1);
    unsetenv("WINE_IOS_JIT_HOLE");
    unsetenv("WINE_IOS_JIT_HOLE2");
    unsetenv("WINE_IOS_JIT_TAIL_REGION");

    g_pool_rx = rxPtr;
    g_pool_rw = (void *)rwAddr;
    g_pool_size = chosenSize;
    g_jit_pool_ready = true;

    const char *pdEnv = getenv("MADEIRA_JIT_PREALLOC_DETACH");
    const int preallocDetach = (pdEnv && pdEnv[0]) ? (atoi(pdEnv) != 0 ? 1 : 0) : (low_mem ? 0 : 1);
    const char *daEnv = getenv("MADEIRA_JIT_DETACH_AFTER_SECS");
    const int detachAfterSec = (daEnv && daEnv[0]) ? MAX(0, (int)strtol(daEnv, NULL, 10)) : 0;

    NSLog(@"[Madeira] TXM JIT pool ready: RX=%p RW=%p size=%zu MB prealloc_detach=%d detach_after=%ds",
          g_pool_rx, g_pool_rw, g_pool_size >> 20, preallocDetach, detachAfterSec);

    if (preallocDetach && detachAfterSec == 0) {
        // Detach immediately after full pool preallocation so runtime SIGSEGV/PAGE_GUARD never bounce via debugserver.
        jit26_detach();
        setenv("MADEIRA_DETACHED", "1", 1);
    } else if (preallocDetach && detachAfterSec > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)detachAfterSec * NSEC_PER_SEC),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSLog(@"[Madeira] delayed detach after %ds firing jit26_detach()", detachAfterSec);
            jit26_detach();
            setenv("MADEIRA_DETACHED", "1", 1);
        });
    } else {
        // Legacy path: detach early while VM map is small.
        jit26_detach();
        setenv("MADEIRA_DETACHED", "1", 1);
    }

    return true;
}

uint32_t machbox_madeira_abi_version(void) {
    return MACHBOX_MADEIRA_ABI_VERSION;
}

bool machbox_madeira_is_full_runtime(void) {
    return true;
}

static bool mc_verify_prot_none_range(vm_address_t start, vm_size_t len) {
    if (start == 0 || len == 0) return false;
    vm_address_t cur = start;
    vm_address_t end = start + len;
    if (end < start) return false;
    while (cur < end) {
        vm_address_t raddr = cur;
        vm_size_t rsize = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj = MACH_PORT_NULL;
        kern_return_t kr = vm_region_64(mach_task_self(), &raddr, &rsize,
                                        VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &cnt, &obj);
        if (obj != MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self(), obj);
        }
        if (kr != KERN_SUCCESS || raddr > cur || rsize == 0) {
            return false;
        }
        if (info.protection != VM_PROT_NONE) {
            return false;
        }
        vm_address_t next = raddr + rsize;
        if (next <= cur) return false;
        cur = next;
    }
    return true;
}

int32_t machbox_madeira_adopt_early_va(uint64_t win_base,
                                       uint64_t win_size,
                                       uint64_t pool_base,
                                       uint64_t pool_size,
                                       uint64_t *reserved_bytes_out,
                                       char *err_buf,
                                       size_t err_buf_len) {
    const uint64_t expectedWinBase = MADEIRA_VA_EXE_BASE;
    const uint64_t expectedPoolBase = win_base + win_size;

    if (madeira_early_window_base == 0 &&
        win_base == expectedWinBase &&
        win_size >= MADEIRA_VA_MIN_WINDOW_BYTES &&
        win_size <= MADEIRA_VA_MAX_WINDOW_BYTES &&
        (win_size % MADEIRA_VA_WINDOW_ALIGN) == 0 &&
        mc_verify_prot_none_range((vm_address_t)win_base, (vm_size_t)win_size)) {
        madeira_early_window_base = (unsigned long)win_base;
        madeira_early_window_size = (unsigned long)win_size;
        g_madeira_exe_window_size = (vm_address_t)win_size;
    }
    if (madeira_early_pool_base == 0 &&
        pool_base == expectedPoolBase &&
        pool_size >= (64ULL << 20) &&
        mc_verify_prot_none_range((vm_address_t)pool_base, (vm_size_t)pool_size)) {
        madeira_early_pool_base = (unsigned long)pool_base;
        madeira_early_pool_size = (unsigned long)pool_size;
        g_early_pool_released = false;
    }

    return machbox_madeira_reserve_early_va(reserved_bytes_out, err_buf, err_buf_len);
}

int32_t machbox_madeira_reserve_early_va(uint64_t *reserved_bytes_out,
                                         char *err_buf,
                                         size_t err_buf_len) {
    if (reserved_bytes_out) *reserved_bytes_out = 0;

    if (madeira_early_window_base != 0 && madeira_early_window_size != 0) {
        char winStr[64];
        snprintf(winStr, sizeof(winStr), "%lx:%lx",
                 madeira_early_window_base, madeira_early_window_size);
        setenv("WINE_IOS_EXE_WINDOW", winStr, 1);
        g_madeira_exe_window_size = (vm_address_t)madeira_early_window_size;
    }

    uint64_t total = (uint64_t)madeira_early_window_size + (uint64_t)madeira_early_pool_size;
    if (total > 0) {
        if (reserved_bytes_out) *reserved_bytes_out = total;
        if (err_buf && err_buf_len > 0) err_buf[0] = '\0';
        return MACHBOX_MADEIRA_OK;
    }

    if (g_fallback_probe && g_fallback_probe_len > 0) {
        munmap(g_fallback_probe, g_fallback_probe_len);
        g_fallback_probe = NULL;
        g_fallback_probe_len = 0;
    }
    const size_t fallbackSz = (size_t)16ULL * 1024ULL * 1024ULL;
    void *p = mmap(NULL, fallbackSz, PROT_NONE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (p != MAP_FAILED) {
        g_fallback_probe = p;
        g_fallback_probe_len = fallbackSz;
        if (reserved_bytes_out) *reserved_bytes_out = (uint64_t)fallbackSz;
        if (err_buf && err_buf_len > 0) err_buf[0] = '\0';
        return MACHBOX_MADEIRA_OK;
    }

    write_err(err_buf, err_buf_len, "Early VA reservation failed in Madeira runtime");
    return MACHBOX_MADEIRA_ERR_VA_RESERVE;
}

void machbox_madeira_set_metal_layer(void *ca_metal_layer) {
    if (!ca_metal_layer) return;
    CAMetalLayer *layer = (__bridge CAMetalLayer *)ca_metal_layer;
    madeira_display_set_layer(layer);
}

void machbox_madeira_set_screen_size(int32_t width, int32_t height) {
    if (width <= 0 || height <= 0) return;
    char wbuf[16], hbuf[16];
    snprintf(wbuf, sizeof(wbuf), "%d", width);
    snprintf(hbuf, sizeof(hbuf), "%d", height);
    setenv("MADEIRA_SCREEN_W", wbuf, 1);
    setenv("MADEIRA_SCREEN_H", hbuf, 1);
    winios_display_mode_changed(width, height);
}

void machbox_madeira_set_surface_frame(double win_x,
                                       double win_y,
                                       double win_w,
                                       double win_h,
                                       double game_x,
                                       double game_y,
                                       double game_w,
                                       double game_h) {
    if (win_w > 0.0 && win_h > 0.0) {
        winios_set_compositor_frame(win_x, win_y, win_w, win_h);
    }
    if (game_w > 0.0 && game_h > 0.0) {
        winios_set_desktop_rect(game_x, game_y, game_w, game_h, 1);
    }
}

/* ---------------------------------------------------------------------------
 * MachBox x86 presentation services.
 *
 * DXMT renders the game at its own swapchain size (e.g. 1280x720) into a
 * backbuffer. The presenter asks this layer for a target drawable, then offers
 * the frame before its own present pass. We can MetalFX-spatial-upscale to the
 * native retina drawable, apply AMD RCAS sharpening and write either SDR BGRA8
 * or 32-bit BGR10_XR Auto-HDR, all in the same command buffer as the game.
 * Settings come from the same NSUserDefaults the x86 drawer writes; the frame
 * cap is enforced with an absolute-clock producer pacer in the present thunk.
 * ------------------------------------------------------------------------- */

static _Atomic int g_mc_x86_upscale = 1;
static _Atomic int g_mc_x86_rcas = 1;
static _Atomic int g_mc_x86_hdr = 0;
static _Atomic int g_mc_x86_framegen = 0;
static _Atomic int g_mc_x86_fg_active = 0;
static _Atomic uint64_t g_mc_x86_fg_generated = 0;
static _Atomic int g_mc_x86_cap = -1;   /* -1 auto, 0 unlimited, >0 FPS */
static _Atomic float g_mc_x86_edr = 1.0f;
static _Atomic int g_mc_x86_target_w = 0;
static _Atomic int g_mc_x86_target_h = 0;
static _Atomic int g_mc_x86_src_w = 0;
static _Atomic int g_mc_x86_src_h = 0;
static char g_mc_x86_active_game_id[128] = "";
static double g_mc_x86_settings_last = 0.0;
static pthread_mutex_t g_mc_x86_settings_lock = PTHREAD_MUTEX_INITIALIZER;

static void MCRefreshX86Settings(void) {
    double now = CACurrentMediaTime();
    pthread_mutex_lock(&g_mc_x86_settings_lock);
    if (now - g_mc_x86_settings_last < 0.20) {
        pthread_mutex_unlock(&g_mc_x86_settings_lock);
        return;
    }
    g_mc_x86_settings_last = now;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    id upObj = [ud objectForKey:@"MCX86MetalFxUpscale"];
    int up = upObj ? ([ud boolForKey:@"MCX86MetalFxUpscale"] ? 1 : 0) : 1;
    id rcasObj = [ud objectForKey:@"MCX86RcasMode"];
    int rcas = rcasObj ? (int)[ud integerForKey:@"MCX86RcasMode"] : 1;
    if (rcas < 0) rcas = 0;
    if (rcas > 2) rcas = 2;
    id hdrObj = [ud objectForKey:@"MCX86AutoHdr"];
    int hdr = hdrObj ? ([ud boolForKey:@"MCX86AutoHdr"] ? 1 : 0) : 0;
    int fg = 0;
    const char *forceFgEnv = getenv("MACHBOX_TEST_FORCE_FRAMEGEN");
    if (forceFgEnv && (forceFgEnv[0] == '0' || forceFgEnv[0] == '1')) {
        fg = (forceFgEnv[0] == '1') ? 1 : 0;
    } else {
        NSDictionary *fgMap = [ud dictionaryForKey:@"MCX86FrameGenPerGame"];
        id fgObj = g_mc_x86_active_game_id[0] ? fgMap[@(g_mc_x86_active_game_id)] : nil;
        if ([fgObj isKindOfClass:NSNumber.class]) {
            fg = [fgObj boolValue] ? 1 : 0;
        } else {
            const char *envFg = getenv("MADEIRA_FRAMEGEN");
            fg = (envFg && envFg[0] && strcmp(envFg, "0") != 0) ? 1 : 0;
        }
    }
    NSString *capStr = nil;
    if (g_mc_x86_active_game_id[0]) {
        NSDictionary *perGame = [ud dictionaryForKey:@"MCPerGameFrameCaps"];
        id v = perGame[@(g_mc_x86_active_game_id)];
        if ([v isKindOfClass:NSString.class]) capStr = (NSString *)v;
    }
    if (!capStr.length) capStr = [ud stringForKey:@"MCFrameCap"];
    int cap = -1;
    if (capStr.length && ![capStr isEqualToString:@"auto"]) {
        cap = [capStr intValue];
        if (cap < 0) cap = 0;
    }
    atomic_store_explicit(&g_mc_x86_upscale, up, memory_order_relaxed);
    atomic_store_explicit(&g_mc_x86_rcas, rcas, memory_order_relaxed);
    atomic_store_explicit(&g_mc_x86_hdr, hdr, memory_order_relaxed);
    atomic_store_explicit(&g_mc_x86_framegen, fg, memory_order_relaxed);
    atomic_store_explicit(&g_mc_x86_cap, cap, memory_order_relaxed);
    pthread_mutex_unlock(&g_mc_x86_settings_lock);
}

extern "C" int machbox_madeira_framegen_enabled(void) {
    MCRefreshX86Settings();
    return atomic_load_explicit(&g_mc_x86_framegen, memory_order_relaxed);
}

extern "C" int machbox_madeira_frame_cap_hz(void) {
    MCRefreshX86Settings();
    const int cap = atomic_load_explicit(&g_mc_x86_cap, memory_order_relaxed);
    return (cap > 0) ? cap : 30;
}

extern "C" void machbox_madeira_note_framegen_status(int active, uint64_t generated) {
    atomic_store_explicit(&g_mc_x86_fg_active, active ? 1 : 0, memory_order_relaxed);
    atomic_store_explicit(&g_mc_x86_fg_generated, generated, memory_order_relaxed);
}

extern "C" void machbox_madeira_get_x86_pipeline_status(
    int *upscale_on, int *fg_on, int *fg_active,
    int *src_w, int *src_h, int *dst_w, int *dst_h) {
    MCRefreshX86Settings();
    if (upscale_on) *upscale_on = atomic_load_explicit(&g_mc_x86_upscale, memory_order_relaxed);
    if (fg_on) *fg_on = atomic_load_explicit(&g_mc_x86_framegen, memory_order_relaxed);
    if (fg_active) *fg_active = atomic_load_explicit(&g_mc_x86_fg_active, memory_order_relaxed);
    if (src_w) *src_w = atomic_load_explicit(&g_mc_x86_src_w, memory_order_relaxed);
    if (src_h) *src_h = atomic_load_explicit(&g_mc_x86_src_h, memory_order_relaxed);
    if (dst_w) *dst_w = atomic_load_explicit(&g_mc_x86_target_w, memory_order_acquire);
    if (dst_h) *dst_h = atomic_load_explicit(&g_mc_x86_target_h, memory_order_acquire);
}

extern "C" void machbox_madeira_set_present_target(int32_t width, int32_t height) {
    if (width > 0 && height > 0) {
        atomic_store_explicit(&g_mc_x86_target_w, width, memory_order_release);
        atomic_store_explicit(&g_mc_x86_target_h, height, memory_order_release);
    }
}

extern "C" void machbox_madeira_set_hdr_headroom(float current, float potential) {
    float h = (current > 1.05f) ? current : potential;
    if (!isfinite(h) || h < 1.0f) h = 1.0f;
    if (h > 8.0f) h = 8.0f;
    atomic_store_explicit(&g_mc_x86_edr, h, memory_order_relaxed);
}

extern "C" int machbox_madeira_present_config(int *w, int *h, int *hdr, int *upscale, int *rcas) {
    MCRefreshX86Settings();
    if (w) *w = atomic_load_explicit(&g_mc_x86_target_w, memory_order_acquire);
    if (h) *h = atomic_load_explicit(&g_mc_x86_target_h, memory_order_acquire);
    if (hdr) *hdr = atomic_load_explicit(&g_mc_x86_hdr, memory_order_relaxed);
    if (upscale) *upscale = atomic_load_explicit(&g_mc_x86_upscale, memory_order_relaxed);
    if (rcas) *rcas = atomic_load_explicit(&g_mc_x86_rcas, memory_order_relaxed);
    return 1;
}

extern "C" int machbox_madeira_present_pace(void) {
    MCRefreshX86Settings();
    const int cap = atomic_load_explicit(&g_mc_x86_cap, memory_order_relaxed);
    if (cap < 0) return 0;   /* Auto: keep Madeira's default vsync mode. */
    if (cap == 0) return 1;  /* Unlimited: plain present, no display minimum. */
    static double deadline = 0.0;
    static int last_cap = -1;
    struct timespec ts = {0};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    const double now = (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
    const double period = 1.0 / (double)cap;
    if (cap != last_cap) { last_cap = cap; deadline = 0.0; }
    if (deadline == 0.0 || now > deadline + period * 2.0) deadline = now;
    if (deadline > now + 0.0002) {
        const double wait = deadline - now;
        struct timespec req = {(time_t)floor(wait), (long)((wait - floor(wait)) * 1e9)};
        nanosleep(&req, NULL);
    }
    deadline += period;
    return 1;
}

@interface MCX86PostProcessor : NSObject
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, strong) id<MTLFXSpatialScaler> scaler;
@property (nonatomic, strong) id<MTLTexture> intermediate;
@property (nonatomic, strong) id<MTLTexture> readable;
@property (nonatomic, strong) id<MTLRenderPipelineState> sdrPipeline;
@property (nonatomic, strong) id<MTLRenderPipelineState> hdrPipeline;
@property (nonatomic, strong) id<MTLSamplerState> sampler;
@property (nonatomic, strong) id<MTLLibrary> library;
@property (nonatomic, assign) uint32_t inW, inH, outW, outH;
@property (nonatomic, assign) MTLPixelFormat inFmt;
@property (nonatomic, assign) MTLPixelFormat outFmt;
@property (nonatomic, assign) BOOL spatialTried;
@end

@implementation MCX86PostProcessor

- (id<MTLRenderPipelineState>)pipelineForFormat:(MTLPixelFormat)format {
    if (format == MTLPixelFormatBGR10_XR || format == MTLPixelFormatBGR10_XR_sRGB || format == MTLPixelFormatRGBA16Float) {
        if (self.hdrPipeline) return self.hdrPipeline;
    } else if (self.sdrPipeline) {
        return self.sdrPipeline;
    }
    if (!self.library) {
        NSString *source = [NSString stringWithUTF8String:R"MSL(
#include <metal_stdlib>
using namespace metal;
struct V { float4 pos [[position]]; float2 uv; };
vertex V vs(uint id [[vertex_id]]) {
    float2 p = float2((id << 1) & 2, id & 2);
    V v; v.pos = float4(p * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0); v.uv = p; return v;
}
struct P { float2 texel; float sharp; uint native; uint hdr; uint inputLinear; float headroom; float pad; };
static inline float3 srgbToLinear(float3 c) {
    c = clamp(c, 0.0, 1.0);
    return select(c / 12.92, pow((c + 0.055) / 1.055, float3(2.4)), c > 0.04045);
}
static inline float3 linearToSrgb(float3 c) {
    c = clamp(c, 0.0, 1.0);
    return select(c * 12.92, 1.055 * pow(c, float3(1.0 / 2.4)) - 0.055, c > 0.0031308);
}
fragment float4 fs(V in [[stage_in]], texture2d<float> tex [[texture(0)]],
                   sampler samp [[sampler(0)]], constant P &p [[buffer(0)]]) {
    float2 ts = float2(tex.get_width(), tex.get_height());
    float2 uv = in.uv;
    if (p.native != 0u) uv = (floor(uv * ts) + 0.5) / ts;
    float3 c = tex.sample(samp, uv).rgb;
    if (p.sharp > 0.001) {
        float2 t = p.texel;
        float3 n = tex.sample(samp, uv + float2(0.0, -t.y)).rgb;
        float3 s = tex.sample(samp, uv + float2(0.0,  t.y)).rgb;
        float3 e = tex.sample(samp, uv + float2( t.x, 0.0)).rgb;
        float3 w = tex.sample(samp, uv + float2(-t.x, 0.0)).rgb;
        float3 mn = min(min(n, s), min(min(e, w), c));
        float3 mx = max(max(n, s), max(max(e, w), c));
        float3 amp = saturate(min(mn, 1.0 - mx) / max(mx, 1e-5));
        float peak = -1.0 / (8.0 * (0.5 * p.sharp + 0.5));
        float3 wgt = amp * peak;
        c = (n * wgt + s * wgt + e * wgt + w * wgt + c) / (1.0 + 4.0 * wgt);
    }
    if (p.hdr != 0u) {
        float3 lin = (p.inputLinear != 0u) ? c : srgbToLinear(c);
        float y = dot(lin, float3(0.2126, 0.7152, 0.0722));
        float yc = clamp(y, 1e-6, 1.0);
        float h = max(p.headroom, 1.0001);
        float yp = pow(yc, 0.72);
        float t = clamp((yp - 0.04) / 0.96, 0.0, 1.0);
        t = t * t * (3.0 - 2.0 * t);
        float gain = 1.0 + (h - 1.0) * pow(max(t, 1e-6), 1.45);
        c = clamp(lin * gain, 0.0, h);
    } else if (p.inputLinear != 0u) {
        c = linearToSrgb(c);
    }
    return float4(c, 1.0);
}
)MSL"];
        NSError *err = nil;
        self.library = [self.device newLibraryWithSource:source options:nil error:&err];
        if (!self.library) {
            fprintf(stderr, "[MCX86] Metal shader compile failed: %s\n", err.localizedDescription.UTF8String);
            return nil;
        }
    }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [self.library newFunctionWithName:@"vs"];
    pd.fragmentFunction = [self.library newFunctionWithName:@"fs"];
    pd.colorAttachments[0].pixelFormat = format;
    NSError *err = nil;
    id<MTLRenderPipelineState> pso = [self.device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!pso) {
        fprintf(stderr, "[MCX86] pipeline fmt=%lu failed: %s\n", (unsigned long)format,
                err.localizedDescription.UTF8String);
        return nil;
    }
    if (format == MTLPixelFormatBGR10_XR || format == MTLPixelFormatBGR10_XR_sRGB || format == MTLPixelFormatRGBA16Float) {
        self.hdrPipeline = pso;
    } else {
        self.sdrPipeline = pso;
    }
    return pso;
}

@end

static MCX86PostProcessor *MCX86PP(void) {
    static MCX86PostProcessor *pp = nil;
    if (!pp) pp = [MCX86PostProcessor new];
    return pp;
}

static BOOL MCX86IsHdrFormat(MTLPixelFormat f) {
    return f == MTLPixelFormatBGR10_XR || f == MTLPixelFormatBGR10_XR_sRGB ||
           f == MTLPixelFormatRGBA16Float;
}

static BOOL MCX86IsSrgbFormat(MTLPixelFormat f) {
    return f == MTLPixelFormatBGRA8Unorm_sRGB || f == MTLPixelFormatRGBA8Unorm_sRGB ||
           f == MTLPixelFormatBGR10_XR_sRGB;
}

static void MCX86MaybeCaptureFrameAndReplayTaps(id<MTLCommandBuffer> cmd, id<MTLTexture> src) {
    static int s_init = 0;
    static BOOL s_active = NO;
    static double s_first_ts = 0.0;
    static NSMutableArray<NSDictionary *> *s_captures = nil;
    static NSMutableArray<NSDictionary *> *s_taps = nil;
    if (!s_init) {
        s_init = 1;
        const char *capPath = getenv("MC_MADEIRA_CAPTURE_PATH");
        const char *capSched = getenv("MC_MADEIRA_CAPTURE_SCHEDULE");
        const char *tapSeq = getenv("MC_MADEIRA_TAP_SEQ");
        if (capSched && capSched[0]) {
            s_captures = [NSMutableArray array];
            for (NSString *part in [@(capSched) componentsSeparatedByString:@","]) {
                NSRange col = [part rangeOfString:@":"];
                if (col.location == NSNotFound) continue;
                double sec = [[part substringToIndex:col.location] doubleValue];
                NSString *p = [part substringFromIndex:col.location + 1];
                if (p.length) [s_captures addObject:[@{@"sec": @(sec), @"path": p, @"done": @NO} mutableCopy]];
            }
        } else if (capPath && capPath[0]) {
            const char *delayEnv = getenv("MC_MADEIRA_CAPTURE_DELAY_SEC");
            double sec = (delayEnv && delayEnv[0]) ? atof(delayEnv) : 15.0;
            s_captures = [NSMutableArray arrayWithObject:[@{@"sec": @(sec), @"path": @(capPath), @"done": @NO} mutableCopy]];
        }
        if (tapSeq && tapSeq[0]) {
            s_taps = [NSMutableArray array];
            for (NSString *part in [@(tapSeq) componentsSeparatedByString:@","]) {
                NSArray<NSString *> *toks = [part componentsSeparatedByString:@":"];
                if (toks.count == 3) {
                    [s_taps addObject:[@{
                        @"sec": @([toks[0] doubleValue]),
                        @"rx": @([toks[1] doubleValue]),
                        @"ry": @([toks[2] doubleValue]),
                        @"done": @NO,
                    } mutableCopy]];
                }
            }
        }
        s_active = (s_captures.count > 0 || s_taps.count > 0);
    }
    if (!s_active || !cmd || !src) return;
    double now = CACurrentMediaTime();
    if (s_first_ts == 0.0) {
        s_first_ts = now;
        fprintf(stderr, "[MC_MADEIRA_CAPTURE] armed first_frame=%lux%lu fmt=%lu\n",
                (unsigned long)src.width, (unsigned long)src.height, (unsigned long)src.pixelFormat);
        fflush(stderr);
    }
    double elapsed = now - s_first_ts;

    for (NSMutableDictionary *t in s_taps) {
        if (![t[@"done"] boolValue] && elapsed >= [t[@"sec"] doubleValue]) {
            t[@"done"] = @YES;
            int32_t xn = (int32_t)lround([t[@"rx"] doubleValue] * 65535.0);
            int32_t yn = (int32_t)lround([t[@"ry"] doubleValue] * 65535.0);
            fprintf(stderr, "[MC_MADEIRA_TAP] t=%.1fs norm=(%d,%d)\n", elapsed, xn, yn);
            fflush(stderr);
            machbox_madeira_inject_mouse_event(MACHBOX_MOUSE_EV_MOVE_ABS, xn, yn, 0);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(80 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                machbox_madeira_inject_mouse_event(MACHBOX_MOUSE_EV_LEFT_DOWN, xn, yn, 0);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    machbox_madeira_inject_mouse_event(MACHBOX_MOUSE_EV_LEFT_UP, xn, yn, 0);
                });
            });
        }
    }

    for (NSMutableDictionary *c in s_captures) {
        if ([c[@"done"] boolValue] || elapsed < [c[@"sec"] doubleValue]) continue;
        c[@"done"] = @YES;
        NSString *outPath = c[@"path"];
        MTLPixelFormat fmt = src.pixelFormat;
        BOOL isBgra = (fmt == MTLPixelFormatBGRA8Unorm || fmt == MTLPixelFormatBGRA8Unorm_sRGB);
        BOOL isRgba = (fmt == MTLPixelFormatRGBA8Unorm || fmt == MTLPixelFormatRGBA8Unorm_sRGB);
        if (!isBgra && !isRgba) {
            fprintf(stderr, "[MC_MADEIRA_CAPTURE] unsupported fmt=%lu for %s\n", (unsigned long)fmt, outPath.UTF8String);
            fflush(stderr);
            continue;
        }
        NSUInteger w = src.width, h = src.height;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> cpuTex = [src.device newTextureWithDescriptor:td];
        if (!cpuTex) continue;
        id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
        [blit copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                  sourceSize:MTLSizeMake(w, h, 1) toTexture:cpuTex destinationSlice:0 destinationLevel:0
           destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
        double capElapsed = elapsed;
        [cmd addCompletedHandler:^(__unused id<MTLCommandBuffer> cb) {
            NSUInteger bpr = w * 4;
            NSMutableData *buf = [NSMutableData dataWithLength:bpr * h];
            [cpuTex getBytes:buf.mutableBytes bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            CGBitmapInfo bi = isBgra
                ? (kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst)
                : (kCGBitmapByteOrder32Big | kCGImageAlphaNoneSkipLast);
            CGDataProviderRef dp = CGDataProviderCreateWithData(NULL, buf.bytes, buf.length, NULL);
            CGImageRef cg = CGImageCreate(w, h, 8, 32, bpr, cs, bi, dp, NULL, false, kCGRenderingIntentDefault);
            if (cg) {
                UIImage *ui = [UIImage imageWithCGImage:cg];
                NSData *png = UIImagePNGRepresentation(ui);
                if (png) {
                    [NSFileManager.defaultManager createDirectoryAtPath:[outPath stringByDeletingLastPathComponent]
                                            withIntermediateDirectories:YES attributes:nil error:nil];
                    [png writeToFile:outPath atomically:YES];
                    fprintf(stderr, "[MC_MADEIRA_CAPTURE] saved %s %lux%lu t=%.1fs bytes=%lu\n",
                            outPath.UTF8String, (unsigned long)w, (unsigned long)h, capElapsed, (unsigned long)png.length);
                    fflush(stderr);
                }
                CGImageRelease(cg);
            }
            CGDataProviderRelease(dp);
            CGColorSpaceRelease(cs);
        }];
        break;
    }
}

extern "C" int machbox_madeira_present_postprocess(
    void *cmdbuf, void *src_tex, void *drawable_obj, void *fence,
    double src_w, double src_h, double dst_w, double dst_h) {
    MCRefreshX86Settings();
    const int up = atomic_load_explicit(&g_mc_x86_upscale, memory_order_relaxed);
    const int rcas = atomic_load_explicit(&g_mc_x86_rcas, memory_order_relaxed);
    const int want_hdr = atomic_load_explicit(&g_mc_x86_hdr, memory_order_relaxed);
    if (!cmdbuf || !src_tex || !drawable_obj) return 0;
    MCX86MaybeCaptureFrameAndReplayTaps((__bridge id<MTLCommandBuffer>)cmdbuf, (__bridge id<MTLTexture>)src_tex);
    if (!up && rcas == 0 && !want_hdr) return 0;

    id<MTLCommandBuffer> cmd = (__bridge id<MTLCommandBuffer>)cmdbuf;
    id<MTLTexture> src = (__bridge id<MTLTexture>)src_tex;
    id<CAMetalDrawable> drawable = (__bridge id<CAMetalDrawable>)drawable_obj;
    id<MTLTexture> dst = drawable.texture;
    if (!cmd || !src || !dst) return 0;

    const MTLPixelFormat dstFmt = dst.pixelFormat;
    const BOOL outHdr = MCX86IsHdrFormat(dstFmt);
    if (want_hdr != (outHdr ? 1 : 0)) {
        /* The presenter changes the layer before nextDrawable; if this mismatches,
           trust the drawable so we never write linear EDR into an SDR target. */
    }
    MCX86PostProcessor *pp = MCX86PP();
    if (!pp.device) pp.device = src.device;
    if (!pp.device || pp.device != src.device) return 0;
    if (!pp.sampler) {
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = MTLSamplerMinMagFilterLinear;
        sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        pp.sampler = [pp.device newSamplerStateWithDescriptor:sd];
    }
    id<MTLRenderPipelineState> pso = [pp pipelineForFormat:dstFmt];
    if (!pso || !pp.sampler) return 0;

    if (fence) {
        id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
        [blit waitForFence:(__bridge id<MTLFence>)fence];
        [blit endEncoding];
    }

    /* A D3D11 game that did not ask for DXGI_USAGE_SHADER_INPUT gets a
       render-target-only backbuffer. MetalFX and our RCAS/HDR pass both need to
       sample it, so take one GPU blit copy into a shader-readable private texture.
       The copy is small (e.g. 1280x720) and only runs for D3D11 swapchains that
       really lack the flag. */
    id<MTLTexture> metalSrc = src;
    if (!(src.usage & MTLTextureUsageShaderRead)) {
        if (!pp.readable || pp.readable.width != src.width || pp.readable.height != src.height ||
            pp.readable.pixelFormat != src.pixelFormat) {
            MTLTextureDescriptor *td =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat
                                                                   width:src.width
                                                                  height:src.height
                                                               mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageShaderRead;
            pp.readable = [pp.device newTextureWithDescriptor:td];
            static int logged_copy = 0;
            if (!logged_copy && pp.readable) {
                logged_copy = 1;
                fprintf(stderr, "[MCX86] shader-readable copy for %lux%lu swapchain\n",
                        (unsigned long)src.width, (unsigned long)src.height);
            }
        }
        if (!pp.readable) return 0;
        id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
        [blit copyFromTexture:src
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(src.width, src.height, 1)
                    toTexture:pp.readable
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
        metalSrc = pp.readable;
    }

    const uint32_t targetW = (uint32_t)dst.width;
    const uint32_t targetH = (uint32_t)dst.height;
    atomic_store_explicit(&g_mc_x86_src_w, (int)metalSrc.width, memory_order_relaxed);
    atomic_store_explicit(&g_mc_x86_src_h, (int)metalSrc.height, memory_order_relaxed);
    id<MTLTexture> finalTex = metalSrc;
    BOOL nativeTex = NO;
    if (up && (metalSrc.width != targetW || metalSrc.height != targetH)) {
        const MTLPixelFormat outFmt = metalSrc.pixelFormat;
        if (!pp.spatialTried || pp.inW != (uint32_t)metalSrc.width || pp.inH != (uint32_t)metalSrc.height ||
            pp.outW != targetW || pp.outH != targetH || pp.inFmt != outFmt) {
            pp.scaler = nil;
            pp.intermediate = nil;
            pp.spatialTried = YES;
            if ([MTLFXSpatialScalerDescriptor supportsDevice:pp.device]) {
                MTLFXSpatialScalerDescriptor *sd = [MTLFXSpatialScalerDescriptor new];
                sd.colorTextureFormat = metalSrc.pixelFormat;
                sd.outputTextureFormat = outFmt;
                sd.inputWidth = metalSrc.width;
                sd.inputHeight = metalSrc.height;
                sd.outputWidth = targetW;
                sd.outputHeight = targetH;
                sd.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
                pp.scaler = [sd newSpatialScalerWithDevice:pp.device];
                if (pp.scaler) {
                    MTLTextureDescriptor *td =
                        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:outFmt
                                                                           width:targetW
                                                                          height:targetH
                                                                       mipmapped:NO];
                    td.storageMode = MTLStorageModePrivate;
                    td.usage = pp.scaler.outputTextureUsage | MTLTextureUsageShaderRead;
                    pp.intermediate = [pp.device newTextureWithDescriptor:td];
                    if (pp.intermediate) {
                        pp.scaler.colorTexture = src;
                        pp.scaler.outputTexture = pp.intermediate;
                        pp.inW = (uint32_t)metalSrc.width; pp.inH = (uint32_t)metalSrc.height;
                        pp.outW = targetW; pp.outH = targetH;
                        pp.inFmt = outFmt;
                    }
                }
                if (!pp.scaler || !pp.intermediate) {
                    fprintf(stderr, "[MCX86] MetalFX spatial unavailable for %lux%lu -> %ux%u; using bilinear\n",
                            (unsigned long)metalSrc.width, (unsigned long)metalSrc.height, targetW, targetH);
                } else {
                    fprintf(stderr, "[MCX86] MetalFX spatial %lux%lu -> %ux%u fmt=%lu\n",
                            (unsigned long)metalSrc.width, (unsigned long)metalSrc.height, targetW, targetH,
                            (unsigned long)outFmt);
                }
            }
        }
        if (pp.scaler && pp.intermediate) {
            pp.scaler.colorTexture = metalSrc;
            pp.scaler.outputTexture = pp.intermediate;
            [pp.scaler encodeToCommandBuffer:cmd];
            finalTex = pp.intermediate;
            nativeTex = YES;
        }
    } else if (up) {
        nativeTex = YES;
    } else {
        nativeTex = (metalSrc.width == targetW && metalSrc.height == targetH);
    }

    struct MCX86PostParams {
        float texelX, texelY;
        float sharp;
        uint32_t native;
        uint32_t hdr;
        uint32_t inputLinear;
        float headroom;
        float pad;
    } params;
    params.texelX = 1.0f / (float)MAX(1, (int)finalTex.width);
    params.texelY = 1.0f / (float)MAX(1, (int)finalTex.height);
    params.sharp = (rcas == 2) ? 0.75f : ((rcas == 1) ? 0.40f : 0.0f);
    params.native = nativeTex ? 1u : 0u;
    params.hdr = outHdr ? 1u : 0u;
    params.inputLinear = MCX86IsSrgbFormat(finalTex.pixelFormat) ? 1u : 0u;
    params.headroom = atomic_load_explicit(&g_mc_x86_edr, memory_order_relaxed);
    params.pad = 0.0f;

    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dst;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
    enc.label = @"MCX86 postprocess (MetalFX/RCAS/Auto-HDR)";
    [enc setRenderPipelineState:pso];
    [enc setFragmentTexture:finalTex atIndex:0];
    [enc setFragmentSamplerState:pp.sampler atIndex:0];
    [enc setFragmentBytes:&params length:sizeof(params) atIndex:0];
    [enc setViewport:(MTLViewport){0.0, 0.0, (double)targetW, (double)targetH, 0.0, 1.0}];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    return 1;
}

static void mc_schedule_post_tap_probe(int32_t tapX, int32_t tapY) {
    (void)tapX;
    (void)tapY;
    g_last_touch_up_time = CACurrentMediaTime();
}

void machbox_madeira_touch_event(int32_t kind, int32_t x, int32_t y) {
    g_last_touch_x = x;
    g_last_touch_y = y;
    if (kind == 0) {
        winios_post_touch_down(x, y);
    } else if (kind == 1) {
        winios_post_touch_move(x, y);
    } else if (kind == 2) {
        winios_post_touch_up(x, y);
        mc_schedule_post_tap_probe(x, y);
    }
}

void machbox_madeira_get_guest_size(int32_t *w_out, int32_t *h_out) {
    int cx = 0, cy = 0, cw = 0, ch = 0;
    mc_query_game_rect(&cx, &cy, &cw, &ch);
    if (w_out) *w_out = cw;
    if (h_out) *h_out = ch;
}

bool machbox_madeira_get_cursor_pos(int32_t *x_out, int32_t *y_out, int32_t *w_out, int32_t *h_out) {
    struct winios_direct_cursor_state st;
    memset(&st, 0, sizeof(st));
    winios_direct_cursor_get(&st);
    int cx = 0, cy = 0, cw = 0, ch = 0;
    mc_query_game_rect(&cx, &cy, &cw, &ch);
    if (st.reports > 0) {
        int32_t lx = st.x - cx;
        int32_t ly = st.y - cy;
        if (lx < 0) lx = 0;
        if (ly < 0) ly = 0;
        if (lx >= cw) lx = cw - 1;
        if (ly >= ch) ly = ch - 1;
        if (x_out) *x_out = lx;
        if (y_out) *y_out = ly;
    } else {
        if (x_out) *x_out = g_last_touch_x - cx;
        if (y_out) *y_out = g_last_touch_y - cy;
    }
    if (w_out) *w_out = cw;
    if (h_out) *h_out = ch;
    return st.reports > 0;
}

int32_t machbox_madeira_set_touch_mouse_mode(uint32_t mode) {
    if (mode > 3u) return -1;
    __atomic_store_n(&g_touch_mouse_mode, mode, __ATOMIC_RELEASE);
    setenv("MADEIRA_TOUCH_MOUSE", "1", 1);
    return MACHBOX_MADEIRA_OK;
}

bool machbox_madeira_is_cursor_locked_for_3d(void) {
    return __atomic_load_n(&g_cursor_locked_for_3d, __ATOMIC_ACQUIRE) != 0;
}

int32_t machbox_madeira_inject_mouse_event(uint32_t event_kind,
                                           int32_t x_norm_65535,
                                           int32_t y_norm_65535,
                                           uint32_t flags) {
    (void)flags;
    if (event_kind > MACHBOX_MOUSE_EV_WHEEL) return -1;

    if (event_kind == MACHBOX_MOUSE_EV_MOVE_REL) {
        winios_pointer(x_norm_65535, y_norm_65535, 0x0001u /* MOUSEEVENTF_MOVE */, 0);
        return MACHBOX_MADEIRA_OK;
    }
    if (event_kind == MACHBOX_MOUSE_EV_WHEEL) {
        winios_pointer(0, 0, 0x0800u /* MOUSEEVENTF_WHEEL */, (unsigned int)y_norm_65535);
        return MACHBOX_MADEIRA_OK;
    }

    int32_t nx = x_norm_65535 < 0 ? 0 : (x_norm_65535 > 65535 ? 65535 : x_norm_65535);
    int32_t ny = y_norm_65535 < 0 ? 0 : (y_norm_65535 > 65535 ? 65535 : y_norm_65535);

    int cx = 0, cy = 0, cw = 0, ch = 0;
    mc_query_game_rect(&cx, &cy, &cw, &ch);

    int px = cx + (int)llround(((double)nx * (double)(cw > 1 ? cw - 1 : 1)) / 65535.0);
    int py = cy + (int)llround(((double)ny * (double)(ch > 1 ? ch - 1 : 1)) / 65535.0);

    g_last_touch_x = px;
    g_last_touch_y = py;

    switch (event_kind) {
        case MACHBOX_MOUSE_EV_MOVE_ABS:
            winios_pointer(px, py, 0x8001u /* MOVE | ABSOLUTE */, 0);
            break;
        case MACHBOX_MOUSE_EV_LEFT_DOWN:
            winios_pointer(px, py, 0x8003u /* MOVE | LEFTDOWN | ABSOLUTE */, 0);
            break;
        case MACHBOX_MOUSE_EV_LEFT_UP:
            winios_pointer(px, py, 0x8004u /* LEFTUP | ABSOLUTE */, 0);
            mc_schedule_post_tap_probe(px, py);
            break;
        case MACHBOX_MOUSE_EV_RIGHT_DOWN:
            winios_pointer(px, py, 0x8009u /* MOVE | RIGHTDOWN | ABSOLUTE */, 0);
            break;
        case MACHBOX_MOUSE_EV_RIGHT_UP:
            winios_pointer(px, py, 0x8010u /* RIGHTUP | ABSOLUTE */, 0);
            break;
        default:
            return -1;
    }
    return MACHBOX_MADEIRA_OK;
}

void machbox_madeira_key_event(int32_t vk, bool down) {
    winios_post_key(vk, down ? 1 : 0);
}

void machbox_madeira_text_event(const char *utf8_text) {
    if (!utf8_text || !utf8_text[0]) return;
    @autoreleasepool {
        NSString *str = [NSString stringWithUTF8String:utf8_text];
        if (!str.length) return;
        NSUInteger maxBytes = str.length * 4;
        uint32_t *cps = (uint32_t *)malloc(maxBytes);
        if (!cps) return;
        NSUInteger usedBytes = 0;
        if ([str getBytes:cps
                maxLength:maxBytes
               usedLength:&usedBytes
                 encoding:NSUTF32LittleEndianStringEncoding
                  options:0
                    range:NSMakeRange(0, str.length)
           remainingRange:NULL]) {
            NSUInteger count = usedBytes / 4;
            for (NSUInteger i = 0; i < count; i++) {
                uint32_t cp = cps[i];
                uint16_t vk = 0;
                bool shift = false;
                if (cp == '\n' || cp == '\r' || cp == '\t' || cp == '\b' || cp == 0x7F || cp == 0x1B) {
                    if (mc_ascii_to_win_vk(cp, &vk, &shift)) {
                        winios_post_key(vk, 1);
                        winios_post_key(vk, 0);
                    }
                } else if (cp <= 0x7E && mc_ascii_to_win_vk(cp, &vk, &shift)) {
                    if (winios_try_post_text(cp, vk, shift ? 1 : 0, 4) == 0) {
                        if (shift) winios_post_key(0x10, 1);
                        winios_post_key(vk, 1);
                        winios_post_key(vk, 0);
                        if (shift) winios_post_key(0x10, 0);
                    }
                } else if (cp >= 0x20) {
                    winios_try_post_text(cp, 0, 0, 4);
                }
            }
        }
        free(cps);
    }
}

void machbox_madeira_inject_unicode_text(const uint16_t *utf16_chars, size_t count) {
    if (!utf16_chars || count == 0) return;
    winios_post_unicode_utf16(utf16_chars, (unsigned long)count);
}

void machbox_madeira_set_text_input_callback(MachBoxMadeiraTextInputCallback cb, void *ctx) {
    pthread_mutex_lock(&g_text_cb_lock);
    g_text_input_cb = cb;
    g_text_input_ctx = ctx;
    pthread_mutex_unlock(&g_text_cb_lock);
}

bool machbox_madeira_is_running(void) {
    bool running = (wine_process_is_running() != 0);
    if (running) {
        atomic_store(&g_wine_seen_running, 1);
    } else if (atomic_load(&g_wine_seen_running) != 0) {
        mc_madeira_stop_ticket_bridge();
        mc_madeira_backup_denuvo_vault_once();
    }
    return running;
}

static void MCMadeiraSetupSystemCJKFont(NSString *prefixDir);

int32_t machbox_madeira_launch_game(const MachBoxMadeiraLaunchConfig *cfg,
                                    char *err_buf,
                                    size_t err_buf_len) {
    uint32_t minCfgSize = (uint32_t)(offsetof(MachBoxMadeiraLaunchConfig, shift_jis_locale) + sizeof(bool));
    if (!cfg || cfg->struct_size < minCfgSize ||
        !cfg->exe_path || cfg->exe_path[0] == '\0' ||
        !cfg->wine_prefix_dir || cfg->wine_prefix_dir[0] == '\0') {
        write_err(err_buf, err_buf_len, "Invalid Madeira launch config: missing exe_path or wine_prefix_dir");
        return MACHBOX_MADEIRA_ERR_LAUNCH_FAILED;
    }

    uint32_t tmMode = (cfg->struct_size >= sizeof(MachBoxMadeiraLaunchConfig))
        ? cfg->touch_mouse_mode
        : 0u;
    machbox_madeira_set_touch_mouse_mode(tmMode <= 3u ? tmMode : 0u);

    if (access(cfg->exe_path, F_OK) != 0) {
        write_err(err_buf, err_buf_len, "Target Windows executable does not exist on disk");
        return MACHBOX_MADEIRA_ERR_LAUNCH_FAILED;
    }

    if (!jit_check_debugged()) {
        write_err(err_buf, err_buf_len,
                  "JIT not active (CS_DEBUGGED == 0); attach StikDebug or wireless debugger before launching Madeira x86 games.");
        return MACHBOX_MADEIRA_ERR_JIT_MISSING;
    }

    @autoreleasepool {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *exePath = [[NSString stringWithUTF8String:cfg->exe_path] stringByStandardizingPath];
        NSString *workDir = (cfg->working_dir && cfg->working_dir[0])
            ? [[NSString stringWithUTF8String:cfg->working_dir] stringByStandardizingPath]
            : [exePath stringByDeletingLastPathComponent];
        NSString *prefixDir = [[NSString stringWithUTF8String:cfg->wine_prefix_dir] stringByStandardizingPath];

        NSError *dirErr = nil;
        if (![fm createDirectoryAtPath:prefixDir withIntermediateDirectories:YES attributes:nil error:&dirErr]) {
            write_err(err_buf, err_buf_len, dirErr.localizedDescription.UTF8String);
            return MACHBOX_MADEIRA_ERR_LAUNCH_FAILED;
        }

        setenv("MADEIRA_NLS_EXTRA", "1", 1);
        if (!getenv("MADEIRA_CLICK_FOCUS")) {
            setenv("MADEIRA_CLICK_FOCUS", "1", 0);
        }
        if (cfg->shift_jis_locale) {
            setenv("MADEIRA_JAPANESE", "1", 1);
        } else {
            unsetenv("MADEIRA_JAPANESE");
            unsetenv("LC_ALL");
        }

        // Seed bundled Wine prefix template before configuring game symlink & launching wineserver.
        madeira_seed_prefix_if_needed(prefixDir.fileSystemRepresentation);

        // Allocate TXM dual-mapped JIT pool & detach debugger early.
        if (!ensure_jit_pool(cfg->low_memory_mode, cfg->exe_path, err_buf, err_buf_len)) {
            return MACHBOX_MADEIRA_ERR_JIT_MISSING;
        }

        // Map game folder into drive_c/MachBoxGame so Windows paths resolve cleanly.
        NSString *driveC = [prefixDir stringByAppendingPathComponent:@"drive_c"];
        [fm createDirectoryAtPath:driveC withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *gameLink = [driveC stringByAppendingPathComponent:@"MachBoxGame"];
        [fm removeItemAtPath:gameLink error:nil];
        NSError *linkErr = nil;
        if (![fm createSymbolicLinkAtPath:gameLink withDestinationPath:workDir error:&linkErr]) {
            write_err(err_buf, err_buf_len, linkErr.localizedDescription.UTF8String);
            return MACHBOX_MADEIRA_ERR_LAUNCH_FAILED;
        }

        NSString *relExe = nil;
        NSString *workSlash = [workDir hasSuffix:@"/"] ? workDir : [workDir stringByAppendingString:@"/"];
        if ([exePath hasPrefix:workSlash]) {
            relExe = [exePath substringFromIndex:workSlash.length];
        } else {
            relExe = [exePath lastPathComponent];
        }
        NSString *winRelExe = [relExe stringByReplacingOccurrencesOfString:@"/" withString:@"\\"];
        NSString *winExePath = [NSString stringWithFormat:@"C:\\MachBoxGame\\%@", winRelExe];
        NSRange lastBackslash = [winExePath rangeOfString:@"\\" options:NSBackwardsSearch];
        NSString *winExeDir = (lastBackslash.location != NSNotFound)
            ? [winExePath substringToIndex:lastBackslash.location]
            : @"C:\\MachBoxGame";

        setenv("MADEIRA_EXE", winExePath.UTF8String, 1);
        setenv("MADEIRA_WORKDIR", winExeDir.UTF8String, 1);
        setenv("MADEIRA_FAST_SERVER_START", "1", 1);
        setenv("DXMT_CENSUS_THROTTLE", "1", 1);
        if (is_pe64_executable(exePath.fileSystemRepresentation)) {
            setenv("MADEIRA_EC_HOOK_TRACE", "0", 0);
            setenv("MADEIRA_X64_IMAGE_NOCOPY", "1", 0);
        }

        // Resolve universal x86_64 compatibility & performance profile (Tier 1 heuristics + Tier 2 AppID + user tier).
        {
            typedef char *(*mb_resolve_prof_fn_t)(const char *, const char *);
            typedef void (*mb_free_prof_fn_t)(char *);
            mb_resolve_prof_fn_t resolveProf = (mb_resolve_prof_fn_t)dlsym(RTLD_DEFAULT, "machbox_x86_resolve_compat_profile_json");
            mb_free_prof_fn_t freeProf = (mb_free_prof_fn_t)dlsym(RTLD_DEFAULT, "machbox_free_string");
            if (!resolveProf || !freeProf) {
                fprintf(stderr, "[X86Profile][FATAL] dlsym failed for machbox_x86_resolve_compat_profile_json!\n");
                fflush(stderr);
            } else {
                NSString *mpProf = [workDir stringByAppendingPathComponent:@"game_manifest.json"];
                NSData *mdProf = [NSData dataWithContentsOfFile:mpProf];
                NSDictionary *manifestDict = nil;
                if (mdProf.length) {
                    id obj = [NSJSONSerialization JSONObjectWithData:mdProf options:0 error:nil];
                    if ([obj isKindOfClass:NSDictionary.class]) manifestDict = (NSDictionary *)obj;
                }
                NSString *appIdStr = [manifestDict[@"steam_app_id"] description] ?: @"";
                if (!appIdStr.length && is_all_digits(cfg->game_id)) appIdStr = @(cfg->game_id);
                NSString *drmStr = [manifestDict[@"drm_profile"] description] ?: @"";
                NSString *gfxStr = [manifestDict[@"gfx_api"] description] ?: @"d3d11";
                NSString *engStr = @"";
                NSString *exeDirP = [exePath stringByDeletingLastPathComponent];
                if ([fm fileExistsAtPath:[exeDirP stringByAppendingPathComponent:@"UnityPlayer.dll"]] ||
                    [fm fileExistsAtPath:[workDir stringByAppendingPathComponent:@"UnityPlayer.dll"]]) {
                    engStr = @"unity";
                } else if ([fm fileExistsAtPath:[workDir stringByAppendingPathComponent:@"Engine/Binaries"]] ||
                           [fm fileExistsAtPath:[exeDirP stringByAppendingPathComponent:@"../../Binaries"]]) {
                    engStr = @"unreal";
                }
                BOOL hasCpk = NO;
                NSArray<NSString *> *cpkDirs = @[
                    exeDirP ?: @"",
                    [exeDirP stringByAppendingPathComponent:@"CPK"] ?: @"",
                    [workDir stringByAppendingPathComponent:@"CPK"] ?: @"",
                ];
                for (NSString *cd in cpkDirs) {
                    if (!cd.length) continue;
                    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:cd error:nil];
                    for (NSString *fn in items) {
                        if ([fn.lowercaseString hasSuffix:@".cpk"]) { hasCpk = YES; break; }
                    }
                    if (hasCpk) break;
                }
                NSUserDefaults *udProf = NSUserDefaults.standardUserDefaults;
                NSDictionary *tierMap = [udProf dictionaryForKey:@"MCPerGameX86PerfTiers"];
                NSString *userTier = nil;
                if (cfg->game_id && cfg->game_id[0]) {
                    id tv = tierMap[@(cfg->game_id)];
                    if ([tv isKindOfClass:NSString.class]) userTier = (NSString *)tv;
                }
                if (!userTier.length) userTier = [udProf stringForKey:@"MCX86PerfTier"];
                if (!userTier.length) userTier = @"auto";
                uint64_t physMb = (uint64_t)([NSProcessInfo processInfo].physicalMemory >> 20);
                NSDictionary *inp = @{
                    @"steam_app_id": appIdStr,
                    @"drm_profile": drmStr,
                    @"gfx_api": gfxStr,
                    @"engine_hint": engStr,
                    @"has_criware_cpk": @(hasCpk),
                    @"phys_mem_mb": @(physMb),
                    @"user_tier": userTier,
                };
                NSData *inpData = [NSJSONSerialization dataWithJSONObject:inp options:0 error:nil];
                NSString *inpStr = inpData ? [[NSString alloc] initWithData:inpData encoding:NSUTF8StringEncoding] : nil;
                NSString *bundleProfilesPath = [NSBundle.mainBundle pathForResource:@"x86_compat_profiles" ofType:@"json"];
                if (inpStr.length) {
                    char *resC = resolveProf(inpStr.UTF8String, bundleProfilesPath.fileSystemRepresentation ?: "");
                    if (resC) {
                        NSData *rd = [NSData dataWithBytes:resC length:strlen(resC)];
                        freeProf(resC);
                        id robj = [NSJSONSerialization JSONObjectWithData:rd options:0 error:nil];
                        if ([robj isKindOfClass:NSDictionary.class]) {
                            NSDictionary *rdict = (NSDictionary *)robj;
                            NSDictionary *envDict = [rdict[@"env"] isKindOfClass:NSDictionary.class] ? rdict[@"env"] : nil;
                            NSUInteger applied = 0;
                            for (NSString *ek in envDict) {
                                NSString *ev = [envDict[ek] description];
                                if (ek.length && ev.length && !getenv(ek.UTF8String)) {
                                    setenv(ek.UTF8String, ev.UTF8String, 0);
                                    applied++;
                                }
                            }
                            if ([rdict[@"summary_zh"] isKindOfClass:NSString.class]) {
                                [udProf setObject:rdict[@"summary_zh"] forKey:@"MCX86ActiveProfileSummary"];
                            }
                            NSString *rulesStr = [rdict[@"matched_rules"] isKindOfClass:NSArray.class]
                                ? [rdict[@"matched_rules"] componentsJoinedByString:@","] : @"";
                            fprintf(stderr, "[X86Profile] id=%s tier=%s rules=%s applied=%lu total_env=%lu pool=%sMB res=%s\n",
                                    [[rdict[@"profile_id"] description] UTF8String] ?: "",
                                    [[rdict[@"tier"] description] UTF8String] ?: "",
                                    rulesStr.UTF8String ?: "",
                                    (unsigned long)applied,
                                    (unsigned long)envDict.count,
                                    [[rdict[@"jit_pool_mb"] description] UTF8String] ?: "",
                                    [[rdict[@"recommended_res"] description] UTF8String] ?: "");
                            fflush(stderr);
                        }
                    }
                }
            }
        }
        if (!getenv("DXMT_ASYNC_READBACK_OPT")) {
            setenv("DXMT_ASYNC_READBACK_OPT", "1", 0);
        }

        // Stage 2 DenuvoCompat runtime setup (legitimate Steam EncryptedAppTicket, constant HW fingerprint,
        // DenuvoTokenVault restore, strict FEX SMC tracking). Zero hard links via dlsym(RTLD_DEFAULT).
        BOOL denuvoCompat = NO;
        const char *dcEnv = getenv("MACHBOX_DENUVO_COMPAT");
        if (dcEnv && strcmp(dcEnv, "1") == 0) {
            denuvoCompat = YES;
        } else if (!dcEnv || strcmp(dcEnv, "auto") == 0) {
            NSString *mp = [workDir stringByAppendingPathComponent:@"game_manifest.json"];
            NSData *md = [NSData dataWithContentsOfFile:mp];
            if (md.length) {
                id mo = [NSJSONSerialization JSONObjectWithData:md options:0 error:nil];
                if ([mo isKindOfClass:NSDictionary.class] &&
                    [[((NSDictionary *)mo)[@"drm_profile"] description] isEqualToString:@"denuvo_x64"]) {
                    denuvoCompat = YES;
                }
            }
        }
        if (denuvoCompat) {
            setenv("MACHBOX_DENUVO_COMPAT", "1", 1);
            if (!getenv("FEX_SMCCHECKS")) {
                setenv("FEX_SMCCHECKS", "mtrack", 0);
            }
            if (!getenv("MADEIRA_FEX_AVX")) {
                setenv("MADEIRA_FEX_AVX", "1", 0);
            }
            if (!getenv("MADEIRA_JIT_POOL_MB")) {
                setenv("MADEIRA_JIT_POOL_MB", "256", 0);
            }
            if (!getenv("MADEIRA_EXE_WINDOW_MB")) {
                uint32_t peImageMb = 512;
                NSString *mpWin = [workDir stringByAppendingPathComponent:@"game_manifest.json"];
                NSData *mdWin = [NSData dataWithContentsOfFile:mpWin];
                if (mdWin.length) {
                    id moWin = [NSJSONSerialization JSONObjectWithData:mdWin options:0 error:nil];
                    if ([moWin isKindOfClass:NSDictionary.class] &&
                        [((NSDictionary *)moWin)[@"pe_size_of_image_mb"] isKindOfClass:NSNumber.class]) {
                        uint32_t v = [((NSDictionary *)moWin)[@"pe_size_of_image_mb"] unsignedIntValue];
                        if (v > 0) peImageMb = v;
                    }
                }
                uint64_t physMem = [NSProcessInfo processInfo].physicalMemory;
                uint32_t recWinMb = madeira_denuvo_recommended_window_mb(peImageMb, physMem);
                char winBuf[16];
                snprintf(winBuf, sizeof(winBuf), "%u", (unsigned)recWinMb);
                setenv("MADEIRA_EXE_WINDOW_MB", winBuf, 0);
                fprintf(stderr, "[DenuvoCompat] env defaults: MADEIRA_FEX_AVX=%s MADEIRA_JIT_POOL_MB=%s MADEIRA_EXE_WINDOW_MB=%s (pe_mb=%u phys_mb=%llu)\n",
                        getenv("MADEIRA_FEX_AVX") ?: "",
                        getenv("MADEIRA_JIT_POOL_MB") ?: "",
                        getenv("MADEIRA_EXE_WINDOW_MB") ?: "",
                        (unsigned)peImageMb,
                        (unsigned long long)(physMem >> 20));
                fflush(stderr);
            }
            typedef void (*mb_free_fn_t)(char *);
            typedef char *(*mb_2str_fn_t)(const char *, const char *);
            mb_free_fn_t mbFree = (mb_free_fn_t)dlsym(RTLD_DEFAULT, "machbox_free_string");
            mb_2str_fn_t mbRestore = (mb_2str_fn_t)dlsym(RTLD_DEFAULT, "machbox_denuvo_vault_restore_json");
            mb_2str_fn_t mbHwfp = (mb_2str_fn_t)dlsym(RTLD_DEFAULT, "machbox_denuvo_derive_hwfp_json");
            NSString *docsDir = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: prefixDir;
            NSString *vaultTokenDir = [[docsDir stringByAppendingPathComponent:@"SaveVault"]
                                       stringByAppendingPathComponent:[NSString stringWithFormat:@"%s/denuvo_tokens", cfg->game_id ?: "x86"]];
            if (mbRestore && mbFree) {
                char *rr = mbRestore(vaultTokenDir.fileSystemRepresentation, prefixDir.fileSystemRepresentation);
                if (rr) mbFree(rr);
            } else {
                fprintf(stderr, "[DenuvoTokenVault][FATAL] dlsym failed for restore FFI symbol! restore=%p free=%p\n",
                        (void *)mbRestore, (void *)mbFree);
                fflush(stderr);
            }
            if (mbHwfp && mbFree) {
                NSString *salt = [[UIDevice currentDevice].identifierForVendor UUIDString] ?: @"machbox-ios";
                NSString *aid = cfg->game_id && cfg->game_id[0] ? @(cfg->game_id) : @"denuvo";
                char *hr = mbHwfp(salt.UTF8String, aid.UTF8String);
                if (hr) {
                    NSData *hd = [NSData dataWithBytes:hr length:strlen(hr)];
                    mbFree(hr);
                    id ho = [NSJSONSerialization JSONObjectWithData:hd options:0 error:nil];
                    if ([ho isKindOfClass:NSDictionary.class]) {
                        NSDictionary *fp = (NSDictionary *)ho;
                        [hd writeToFile:[prefixDir stringByAppendingPathComponent:@".machbox_hw_fingerprint.json"] atomically:YES];
                        NSString *volSer = [fp[@"volume_serial"] description] ?: @"1A2B3C4D";
                        if (!volSer.length || [volSer isEqualToString:@"00000000"]) volSer = @"A74C91E2";
                        NSString *serialPath = [driveC stringByAppendingPathComponent:@".windows-serial"];
                        NSString *madeiraSerialPath = [prefixDir stringByAppendingPathComponent:@".madeira-volume-serial"];
                        [volSer writeToFile:serialPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
                        [[volSer stringByAppendingString:@"\n"] writeToFile:madeiraSerialPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
                        // Ensure constant MachineGuid, ProductId & ComputerName in system.reg (idempotent).
                        NSString *sysRegPath = [prefixDir stringByAppendingPathComponent:@"system.reg"];
                        NSMutableString *regTxt = [NSMutableString stringWithContentsOfFile:sysRegPath encoding:NSUTF8StringEncoding error:nil];
                        if (!regTxt) regTxt = [NSMutableString string];
                        NSString *mg = [fp[@"machine_guid"] description] ?: @"";
                        NSString *pid = [fp[@"product_id"] description] ?: @"";
                        NSString *compName = [fp[@"computer_name"] description] ?: @"";
                        if (mg.length && ![regTxt containsString:@"\"MachineGuid\"="]) {
                            [regTxt appendFormat:@"\n[Software\\\\Microsoft\\\\Cryptography]\n\"MachineGuid\"=\"%@\"\n", mg];
                        }
                        if (pid.length && ![regTxt containsString:@"\"ProductId\"="]) {
                            [regTxt appendFormat:@"\n[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion]\n\"ProductId\"=\"%@\"\n\"CurrentBuildNumber\"=\"19045\"\n", pid];
                        }
                        if (compName.length && ![regTxt containsString:@"\"ComputerName\"="]) {
                            [regTxt appendFormat:@"\n[System\\\\CurrentControlSet\\\\Control\\\\ComputerName\\\\ComputerName]\n\"ComputerName\"=\"%@\"\n\n[System\\\\CurrentControlSet\\\\Control\\\\ComputerName\\\\ActiveComputerName]\n\"ComputerName\"=\"%@\"\n", compName, compName];
                        }
                        [regTxt writeToFile:sysRegPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
                    }
                }
            }
            NSString *ticketOut = [workDir stringByAppendingPathComponent:
                [NSString stringWithFormat:@".machbox_enc_ticket_%s.bin", cfg->game_id ?: "0"]];
            setenv("MACHBOX_ENC_TICKET_PATH", ticketOut.fileSystemRepresentation, 1);
        }
        NSString *exeDir = [exePath stringByDeletingLastPathComponent];
        NSString *defaultDocsDir = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: prefixDir;
        NSString *activeVaultDir = [[defaultDocsDir stringByAppendingPathComponent:@"SaveVault"]
                                    stringByAppendingPathComponent:[NSString stringWithFormat:@"%s/denuvo_tokens", cfg->game_id ?: "x86"]];
        NSString *defaultTicketOut = [workDir stringByAppendingPathComponent:
            [NSString stringWithFormat:@".machbox_enc_ticket_%s.bin", cfg->game_id ?: "0"]];
        if (!getenv("MACHBOX_ENC_TICKET_PATH")) {
            setenv("MACHBOX_ENC_TICKET_PATH", defaultTicketOut.fileSystemRepresentation, 1);
        }
        mc_madeira_stop_ticket_bridge();
        snprintf(g_active_prefix_dir, sizeof(g_active_prefix_dir), "%s", prefixDir.fileSystemRepresentation ?: "");
        snprintf(g_active_vault_token_dir, sizeof(g_active_vault_token_dir), "%s", activeVaultDir.fileSystemRepresentation ?: "");
        snprintf(g_active_work_dir, sizeof(g_active_work_dir), "%s", workDir.fileSystemRepresentation ?: "");
        snprintf(g_active_exe_dir, sizeof(g_active_exe_dir), "%s", exeDir.fileSystemRepresentation ?: "");
        const char *envTicket = getenv("MACHBOX_ENC_TICKET_PATH");
        snprintf(g_active_ticket_out_path, sizeof(g_active_ticket_out_path), "%s",
                 (envTicket && envTicket[0]) ? envTicket : (defaultTicketOut.fileSystemRepresentation ?: ""));
        atomic_store(&g_active_denuvo_backup_done, 0);
        atomic_store(&g_wine_seen_running, 0);
        if ([fm fileExistsAtPath:[exeDir stringByAppendingPathComponent:@"jre/bin/server/jvm.dll"]] ||
            [fm fileExistsAtPath:[exeDir stringByAppendingPathComponent:@"jre/bin/java.exe"]]) {
            // Avoid HotSpot x86_64 C1/C2 SMC invalidation deadlocks under FEX while letting FEX JIT HotSpot.
            setenv("_JAVA_OPTIONS", "-Xint -XX:+UseSerialGC", 0);
        }
        snprintf(g_mc_x86_active_game_id, sizeof(g_mc_x86_active_game_id), "%s", cfg->game_id ?: "");
        NSString *resPref = ([NSUserDefaults.standardUserDefaults stringForKey:@"MCX86RenderRes"] ?: @"720p").lowercaseString;
        const char *defW = "1280";
        const char *defH = "720";
        if ([resPref isEqualToString:@"540p"]) { defW = "960"; defH = "540"; }
        else if ([resPref isEqualToString:@"900p"]) { defW = "1600"; defH = "900"; }
        else if ([resPref isEqualToString:@"1080p"]) { defW = "1920"; defH = "1080"; }
        if (!getenv("MADEIRA_SCREEN_W")) setenv("MADEIRA_SCREEN_W", defW, 1);
        if (!getenv("MADEIRA_SCREEN_H")) setenv("MADEIRA_SCREEN_H", defH, 1);
        MCRefreshX86Settings();
        setenv("MADEIRA_FRAMEGEN",
               atomic_load_explicit(&g_mc_x86_framegen, memory_order_relaxed) != 0 ? "1" : "0",
               1);
        MCMadeiraRunX86Preflight(fm, prefixDir, exePath);

        NSString *resolvedAppId = nil;
        if (is_all_digits(cfg->game_id)) {
            resolvedAppId = @(cfg->game_id);
        } else {
            NSString *manifestPath = [workDir stringByAppendingPathComponent:@"game_manifest.json"];
            NSData *manifestData = [NSData dataWithContentsOfFile:manifestPath];
            if (manifestData) {
                id obj = [NSJSONSerialization JSONObjectWithData:manifestData options:0 error:nil];
                if ([obj isKindOfClass:NSDictionary.class]) {
                    id sid = ((NSDictionary *)obj)[@"steam_app_id"];
                    if ([sid isKindOfClass:NSString.class] && is_all_digits([((NSString *)sid) UTF8String])) {
                        resolvedAppId = (NSString *)sid;
                    } else if ([sid isKindOfClass:NSNumber.class]) {
                        NSString *s = [((NSNumber *)sid) stringValue];
                        if (is_all_digits(s.UTF8String)) resolvedAppId = s;
                    }
                }
            }
            if (!resolvedAppId.length) {
                NSString *folderName = [workDir lastPathComponent];
                if ([folderName hasPrefix:@"steam_"]) {
                    NSString *suffix = [folderName substringFromIndex:6];
                    if (is_all_digits(suffix.UTF8String)) {
                        resolvedAppId = suffix;
                    }
                }
            }
            if (!resolvedAppId.length) {
                NSString *parentDir = [workDir stringByDeletingLastPathComponent];
                NSArray<NSString *> *probeDirs = @[ workDir ?: @"", exeDir ?: @"", parentDir ?: @"" ];
                for (NSString *d in probeDirs) {
                    if (!d.length) continue;
                    NSString *found = MCMadeiraReadSteamAppIdFile([d stringByAppendingPathComponent:@"steam_appid.txt"]);
                    if (found.length) {
                        resolvedAppId = found;
                        break;
                    }
                }
            }
            if (!resolvedAppId.length) {
                NSString *parentDir = [workDir stringByDeletingLastPathComponent];
                resolvedAppId = MCMadeiraAppIdFromManifestDir(workDir);
                if (!resolvedAppId.length) resolvedAppId = MCMadeiraAppIdFromManifestDir(parentDir);
                if (!resolvedAppId.length && [[parentDir lastPathComponent] hasPrefix:@"steam_"]) {
                    NSString *suffix = [[parentDir lastPathComponent] substringFromIndex:6];
                    if (is_all_digits(suffix.UTF8String)) resolvedAppId = [suffix copy];
                }
            }
        }

        if (resolvedAppId.length) {
            NSString *d3d11Path = [prefixDir stringByAppendingPathComponent:@"drive_c/windows/system32/d3d11.dll"];
            NSString *d3d11Target = [fm destinationOfSymbolicLinkAtPath:d3d11Path error:nil];
            NSString *resolvedD3d11 = d3d11Target.length ? d3d11Target : d3d11Path;
            NSDictionary *d3d11Attrs = [fm attributesOfItemAtPath:resolvedD3d11 error:nil];
            unsigned long long d3d11Size = d3d11Attrs ? [d3d11Attrs fileSize] : 0;
            fprintf(stderr, "[dxmt-dll] system32/d3d11.dll -> %s (size=%llu B, symlink=%d, rolling=%s, fi_pacer=%s)\n",
                    resolvedD3d11.UTF8String ?: "<missing>",
                    d3d11Size,
                    d3d11Target.length ? 1 : 0,
                    getenv("DXMT_ASYNC_READBACK_ROLLING") ?: "default(1)",
                    getenv("MADEIRA_FI_ASYNC_PACER") ?: "default(1)");
            fflush(stderr);
            atomic_store(&g_active_steam_appid, (uint32_t)strtoul(resolvedAppId.UTF8String, NULL, 10));
            setenv("MADEIRA_STEAM_APPID", resolvedAppId.UTF8String, 1);
            setenv("MADEIRA_STEAM_APPPATH", winExeDir.UTF8String, 1);
            unsetenv("MADEIRA_NO_STEAM_IDENTITY");
        } else {
            atomic_store(&g_active_steam_appid, 0);
            unsetenv("MADEIRA_STEAM_APPID");
            unsetenv("MADEIRA_STEAM_APPPATH");
            setenv("MADEIRA_NO_STEAM_IDENTITY", "1", 1);
        }

        /* CP3 follow-up: offline Steamworks identity, same-process (iOS Madeira has no fork).
         * Rename the game's stock steam_api64.dll to steam_api64_orig.dll once and install
         * our forwarding proxy atomically. The proxy's DllMain writes the live current PID
         * into HKCU\Software\Valve\Steam\ActiveProcess and points SteamClientDll64 at the
         * deployed offline steamclient64.dll. No boot EXE / second process is used. */
        if (resolvedAppId.length) {
            BOOL bypassBridge = NO;
            const char *disableEnv = getenv("MACHBOX_STEAM_BRIDGE_DISABLE");
            if (disableEnv && disableEnv[0] && strcmp(disableEnv, "0") != 0) bypassBridge = YES;
            if ([fm fileExistsAtPath:[prefixDir stringByAppendingPathComponent:@"machbox_steam_bypass"]]) bypassBridge = YES;
            NSString *bridgeSrcDir = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"steam_bridge"];
            NSString *bridgeDllSrc = [bridgeSrcDir stringByAppendingPathComponent:@"steamclient64.dll"];
            NSString *bridgeProxySrc = [bridgeSrcDir stringByAppendingPathComponent:@"steam_api64.dll"];
            if (!bypassBridge && [fm fileExistsAtPath:bridgeDllSrc] && [fm fileExistsAtPath:bridgeProxySrc]) {
                NSString *steamHostDir = [prefixDir stringByAppendingPathComponent:@"drive_c/Program Files (x86)/Steam"];
                [fm createDirectoryAtPath:steamHostDir withIntermediateDirectories:YES attributes:nil error:nil];
                NSString *dstDll = [steamHostDir stringByAppendingPathComponent:@"steamclient64.dll"];
                BOOL clientOk = MCMadeiraAtomicReplaceFile(bridgeDllSrc, dstDll);
                // Persist active SteamID64 to machbox_steam_id.txt because Wine iOS env allowlist
                // filters out MACHBOX_STEAM_ID before guest startup.
                NSString *syncedSidStr = nil;
                NSString *sessRaw = mc_madeira_active_steam_session_json();
                if (sessRaw.length > 0) {
                    id sessObj = [NSJSONSerialization JSONObjectWithData:[sessRaw dataUsingEncoding:NSUTF8StringEncoding]
                                                                 options:0 error:nil];
                    if ([sessObj isKindOfClass:NSDictionary.class]) {
                        id sidVal = sessObj[@"steam_id_str"] ?: sessObj[@"steam_id"];
                        NSString *cand = [sidVal isKindOfClass:NSString.class] ? sidVal : [sidVal description];
                        if (cand.length > 0) {
                            unsigned long long parsed = strtoull(cand.UTF8String, NULL, 10);
                            if (parsed > 0) syncedSidStr = [NSString stringWithFormat:@"%llu", parsed];
                        }
                    }
                }
                if (!syncedSidStr.length) {
                    const char *envSid = getenv("MACHBOX_STEAM_ID");
                    if (envSid && envSid[0]) {
                        unsigned long long parsed = strtoull(envSid, NULL, 10);
                        if (parsed > 0) syncedSidStr = [NSString stringWithFormat:@"%llu", parsed];
                    }
                }
                if (syncedSidStr.length > 0) {
                    NSString *sidFile = [steamHostDir stringByAppendingPathComponent:@"machbox_steam_id.txt"];
                    NSData *sidBytes = [[syncedSidStr stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
                    mc_madeira_write_atomic_file(sidFile, sidBytes);
                    NSString *tail = syncedSidStr.length >= 4
                        ? [syncedSidStr substringFromIndex:syncedSidStr.length - 4]
                        : syncedSidStr;
                    fprintf(stderr, "[DenuvoTicketBridge] synced steam_id_len=%lu tail=%s\n",
                            (unsigned long)syncedSidStr.length, tail.UTF8String);
                    fflush(stderr);
                }
                NSString *saveWin = [NSString stringWithFormat:
                    @"C:\\users\\steamuser\\AppData\\Roaming\\MachBoxSteamSaves\\%@\\remote\\", resolvedAppId];
                NSString *saveHost = [prefixDir stringByAppendingPathComponent:
                    [NSString stringWithFormat:@"drive_c/users/steamuser/AppData/Roaming/MachBoxSteamSaves/%@/remote", resolvedAppId]];
                NSString *remoteStoreHost = [[prefixDir stringByAppendingPathComponent:@"steam_remote_storage"]
                                             stringByAppendingPathComponent:resolvedAppId];
                NSString *remoteStoreWin = [NSString stringWithFormat:@"Z:%@",
                                            [remoteStoreHost stringByReplacingOccurrencesOfString:@"/" withString:@"\\"]];
                [fm createDirectoryAtPath:remoteStoreHost withIntermediateDirectories:YES attributes:nil error:nil];

                // Unify legacy MachBoxSteamSaves/<appid>/remote with steam_remote_storage/<appid> via symlink.
                NSDictionary *saveAttrs = [fm attributesOfItemAtPath:saveHost error:nil];
                if (![saveAttrs.fileType isEqualToString:NSFileTypeSymbolicLink]) {
                    if ([saveAttrs.fileType isEqualToString:NSFileTypeDirectory]) {
                        NSArray<NSString *> *legacyItems = [fm contentsOfDirectoryAtPath:saveHost error:nil];
                        for (NSString *item in legacyItems) {
                            NSString *srcItem = [saveHost stringByAppendingPathComponent:item];
                            NSString *dstItem = [remoteStoreHost stringByAppendingPathComponent:item];
                            if (![fm fileExistsAtPath:dstItem]) {
                                [fm moveItemAtPath:srcItem toPath:dstItem error:nil];
                            }
                        }
                        [fm removeItemAtPath:saveHost error:nil];
                    } else {
                        [fm createDirectoryAtPath:[saveHost stringByDeletingLastPathComponent]
                      withIntermediateDirectories:YES attributes:nil error:nil];
                    }
                    [fm createSymbolicLinkAtPath:saveHost withDestinationPath:remoteStoreHost error:nil];
                }

                // Mirror game's Workshop folder into Wine's Steam\steamapps\workshop for ISteamUGC direct-read.
                NSString *gameWsDir = [[workDir stringByAppendingPathComponent:@"steamapps"]
                                       stringByAppendingPathComponent:@"workshop"];
                [fm createDirectoryAtPath:gameWsDir withIntermediateDirectories:YES attributes:nil error:nil];
                NSString *wineSteamApps = [steamHostDir stringByAppendingPathComponent:@"steamapps"];
                [fm createDirectoryAtPath:wineSteamApps withIntermediateDirectories:YES attributes:nil error:nil];
                NSString *wineWsLink = [wineSteamApps stringByAppendingPathComponent:@"workshop"];
                [fm removeItemAtPath:wineWsLink error:nil];
                [fm createSymbolicLinkAtPath:wineWsLink withDestinationPath:gameWsDir error:nil];
                setenv("MACHBOX_STEAM_REMOTE_STORAGE_ROOT", remoteStoreWin.UTF8String, 1);
                setenv("MACHBOX_WORKSHOP_ROOT", "C:\\Program Files (x86)\\Steam\\steamapps\\workshop", 1);
                setenv("MACHBOX_WORKSHOP_CONTENT_DIR",
                       [[NSString stringWithFormat:@"C:\\Program Files (x86)\\Steam\\steamapps\\workshop\\content\\%@", resolvedAppId] UTF8String], 1);

                NSMutableArray<NSString *> *apiDlls = [NSMutableArray array];
                MCMadeiraCollectSteamApiDlls(workDir, apiDlls);
                NSUInteger proxyCount = 0;
                for (NSString *apiPath in apiDlls) {
                    NSString *dir = [apiPath stringByDeletingLastPathComponent];
                    NSString *origPath = [dir stringByAppendingPathComponent:@"steam_api64_orig.dll"];
                    BOOL alreadyProxy = MCMadeiraFileContainsMarker(apiPath, "MACHBOX_STEAM_API_PROXY");
                    if (!alreadyProxy) {
                        if ([fm fileExistsAtPath:apiPath]) {
                            if (rename(apiPath.fileSystemRepresentation, origPath.fileSystemRepresentation) != 0) {
                                MCMadeiraBridgeLog(prefixDir, @"original rename failed %@ errno=%d", apiPath, errno);
                                continue;
                            }
                        }
                    } else if (![fm fileExistsAtPath:origPath]) {
                        MCMadeiraBridgeLog(prefixDir, @"proxy already installed but original missing: %@", origPath);
                        continue;
                    }
                    if (MCMadeiraAtomicReplaceFile(bridgeProxySrc, apiPath)) {
                        proxyCount++;
                        MCMadeiraBridgeLog(prefixDir, @"installed proxy at %@ (original -> %@)", apiPath, origPath);
                    } else {
                        MCMadeiraBridgeLog(prefixDir, @"proxy atomic install failed at %@", apiPath);
                    }
                }

                setenv("MADEIRA_STEAM_APPID", resolvedAppId.UTF8String, 1);
                setenv("MADEIRA_STEAM_APPPATH", winExeDir.UTF8String, 1);
                unsetenv("MADEIRA_NO_STEAM_IDENTITY");
                setenv("MACHBOX_STEAM_APPID", resolvedAppId.UTF8String, 1);
                setenv("MACHBOX_STEAM_GAME_DIR", winExeDir.UTF8String, 1);
                setenv("MACHBOX_STEAM_SAVE_ROOT", saveWin.UTF8String, 1);
                setenv("MACHBOX_STEAM_STEAM_PATH", "C:\\Program Files (x86)\\Steam", 1);
                setenv("MACHBOX_STEAM_CLIENT_DLL", "C:\\Program Files (x86)\\Steam\\steamclient64.dll", 1);
                setenv("SteamAppId", resolvedAppId.UTF8String, 1);
                setenv("SteamGameId", resolvedAppId.UTF8String, 1);
                if (!getenv("MACHBOX_STEAM_LANG")) setenv("MACHBOX_STEAM_LANG", "schinese", 1);
                MCMadeiraBridgeLog(prefixDir, @"same-process bridge appid=%@ game=%s client=%d proxies=%lu bypass=%d",
                                   resolvedAppId, winExePath.UTF8String, clientOk ? 1 : 0,
                                   (unsigned long)proxyCount, bypassBridge ? 1 : 0);
                fprintf(stderr, "[steam-bridge] same-process proxy appid=%s client=%d proxies=%lu game=%s\n",
                        resolvedAppId.UTF8String, clientOk ? 1 : 0,
                        (unsigned long)proxyCount, winExePath.UTF8String);
                fflush(stderr);
            } else if (bypassBridge) {
                MCMadeiraBridgeLog(prefixDir, @"bypass requested; stock steam_api64.dll left untouched");
                fprintf(stderr, "[steam-bridge] bypass requested; launching original exe\n");
                fflush(stderr);
            } else {
                MCMadeiraBridgeLog(prefixDir, @"bundle files missing under %s", bridgeSrcDir.UTF8String);
                fprintf(stderr, "[steam-bridge] bundle missing at %s; launching original exe\n",
                        bridgeSrcDir.UTF8String);
                fflush(stderr);
            }
        }

        NSString *logPath = [prefixDir stringByAppendingPathComponent:@"madeira_wine.log"];
        wine_log_set_file(logPath.fileSystemRepresentation);

        winios_session_reset();
        wine_exit_status_reset();
        pthread_mutex_lock(&g_perf_sample_lock);
        g_perf_last_frames = 0;
        g_perf_last_time = 0.0;
        g_perf_last_advance_time = 0.0;
        g_perf_smoothed_fps = 0.0f;
        pthread_mutex_unlock(&g_perf_sample_lock);
        if (!getenv("MADEIRA_XINPUT")) {
            setenv("MADEIRA_XINPUT", "1", 0);
        }
        if (!getenv("MADEIRA_DINPUT_PAD")) {
            setenv("MADEIRA_DINPUT_PAD", "1", 0);
        }
        const char *xinputEnv = getenv("MADEIRA_XINPUT");
        if (!xinputEnv || strcmp(xinputEnv, "0") != 0) {
            struct winios_gamepad curPad;
            memset(&curPad, 0, sizeof(curPad));
            if (winios_gamepad_get_state(0, &curPad) == 0 || !curPad.connected) {
                struct winios_gamepad restPad;
                memset(&restPad, 0, sizeof(restPad));
                restPad.connected = 1;
                winios_gamepad_set_state(0, &restPad);
            }
        }
        g_last_cursor_serial = 0;
        g_cursor_is_ibeam = false;
        g_last_text_active = false;
        g_last_probe_time = 0.0;
        g_last_retrigger_time = 0.0;
        g_prev_cursor_px = -1;
        g_prev_cursor_py = -1;
        g_center_snap_count = 0;
        g_center_snap_window_start = 0.0;
        g_last_ime_hwnd = NULL;
        g_last_ime_himc = NULL;
        g_last_ime_client_ptr = 0;
        __atomic_store_n(&g_cursor_locked_for_3d, 0, __ATOMIC_RELEASE);
        winios_direct_cursor_enable(mc_madeira_cursor_notify);
        winios_direct_cursor_track(1);

        // Mount native iOS CoreText CJK font (zero IPA bloat) without touching Denuvo fingerprint keys.
        MCMadeiraSetupSystemCJKFont(prefixDir);

        if (wineserver_start(prefixDir.fileSystemRepresentation) != 0) {
            write_err(err_buf, err_buf_len, "wineserver_start failed");
            return MACHBOX_MADEIRA_ERR_LAUNCH_FAILED;
        }

        for (int i = 0; i < 500; i++) {
            if (wineserver_is_ready() != 0) break;
            if (wineserver_is_running() == 0) break;
            usleep(10000);
        }
        if (wineserver_is_ready() == 0) {
            write_err(err_buf, err_buf_len, "wineserver did not become ready within 5s");
            return MACHBOX_MADEIRA_ERR_LAUNCH_FAILED;
        }

        if (wine_process_start(prefixDir.fileSystemRepresentation) != 0) {
            write_err(err_buf, err_buf_len, "wine_process_start failed");
            return MACHBOX_MADEIRA_ERR_LAUNCH_FAILED;
        }
        atomic_store(&g_wine_seen_running, 1);
        if (denuvoCompat || resolvedAppId.length > 0) {
            mc_madeira_start_ticket_bridge();
        }
    }

    if (err_buf && err_buf_len > 0) err_buf[0] = '\0';
    return MACHBOX_MADEIRA_OK;
}
