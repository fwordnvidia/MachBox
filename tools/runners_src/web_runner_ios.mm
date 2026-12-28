// SPDX-License-Identifier: MIT
// MachBox L1 Zero-JIT Web / RPG Maker MV & MZ / NW.js iOS ARM64 Runner (libMachBoxWebRunner.dylib)
// Uses WKWebView + custom WKURLSchemeHandler (`machbox-game://local/...`) with:
//   - strict game_dir sandboxing & path traversal protection
//   - MIME table covering RPG Maker encrypted media & HTTP Range (206) support
//   - synchronous localStorage / StorageManager hydration + atomic persistence to <save_dir>/web_storage.json
//   - GCController + optional virtual gamepad overlay -> HTML5 navigator.getGamepads() bridge
//   - landscape full-screen viewport-fit=cover & non-destructive Exit button

#import <Foundation/Foundation.h>
#import <GameController/GameController.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>

#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "machbox_l1_runner.h"

static NSString *const kMBWebScheme = @"machbox-game";
static NSString *const kMBWebHost = @"local";

static BOOL g_mc_web_running = NO;

static NSString *mc_web_mime_for_path(NSString *path) {
    NSString *ext = path.pathExtension.lowercaseString ?: @"";
    static NSDictionary<NSString *, NSString *> *s_mimes = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_mimes = @{
            @"html": @"text/html; charset=utf-8",
            @"htm": @"text/html; charset=utf-8",
            @"js": @"application/javascript; charset=utf-8",
            @"mjs": @"application/javascript; charset=utf-8",
            @"json": @"application/json; charset=utf-8",
            @"css": @"text/css; charset=utf-8",
            @"txt": @"text/plain; charset=utf-8",
            @"xml": @"application/xml; charset=utf-8",
            @"png": @"image/png",
            @"jpg": @"image/jpeg",
            @"jpeg": @"image/jpeg",
            @"webp": @"image/webp",
            @"gif": @"image/gif",
            @"svg": @"image/svg+xml",
            @"ogg": @"audio/ogg",
            @"m4a": @"audio/mp4",
            @"mp3": @"audio/mpeg",
            @"wav": @"audio/wav",
            @"webm": @"video/webm",
            @"mp4": @"video/mp4",
            @"wasm": @"application/wasm",
            @"woff": @"font/woff",
            @"woff2": @"font/woff2",
            @"ttf": @"font/ttf",
            @"otf": @"font/otf",
            @"rpgmvp": @"application/octet-stream",
            @"rpgmvo": @"application/octet-stream",
            @"rpgmvm": @"application/octet-stream",
            @"png_": @"application/octet-stream",
            @"ogg_": @"application/octet-stream",
            @"m4a_": @"application/octet-stream",
        };
    });
    return s_mimes[ext] ?: @"application/octet-stream";
}

static NSString *mc_web_canonical_dir(NSString *dir) {
    if (!dir.length) return nil;
    char resolved[PATH_MAX];
    if (realpath(dir.fileSystemRepresentation, resolved)) {
        return @(resolved);
    }
    return dir.stringByStandardizingPath;
}

static BOOL mc_web_is_safe_rel_path(NSString *rel) {
    if (!rel) return NO;
    const char *utf8 = rel.UTF8String;
    if (!utf8 || strlen(utf8) != [rel lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) {
        return NO;
    }
    NSArray<NSString *> *parts = [rel componentsSeparatedByString:@"/"];
    for (NSString *part in parts) {
        if ([part isEqualToString:@".."] || [part containsString:@"\\"]) {
            return NO;
        }
    }
    return YES;
}

static NSString *mc_web_resolve_entry_rel(NSString *gameDir, NSString *payloadPath) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *canonRoot = mc_web_canonical_dir(gameDir);
    if (payloadPath.length && canonRoot.length) {
        NSString *canonPayload = mc_web_canonical_dir(payloadPath);
        if (canonPayload.length && [canonPayload.lowercaseString hasSuffix:@".html"]) {
            NSString *prefix = [canonRoot hasSuffix:@"/"] ? canonRoot : [canonRoot stringByAppendingString:@"/"];
            if ([canonPayload hasPrefix:prefix]) {
                return [canonPayload substringFromIndex:prefix.length];
            }
        }
    }
    if ([fm fileExistsAtPath:[gameDir stringByAppendingPathComponent:@"www/index.html"]]) {
        return @"www/index.html";
    }
    if ([fm fileExistsAtPath:[gameDir stringByAppendingPathComponent:@"index.html"]]) {
        return @"index.html";
    }
    return @"index.html";
}

static BOOL mc_web_parse_byte_range(NSString *header, unsigned long long totalLen,
                                    unsigned long long *outStart, unsigned long long *outEnd) {
    if (!header.length || totalLen == 0) return NO;
    NSString *low = [header.lowercaseString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (![low hasPrefix:@"bytes="]) return NO;
    NSString *spec = [low substringFromIndex:6];
    NSRange comma = [spec rangeOfString:@","];
    if (comma.location != NSNotFound) spec = [spec substringToIndex:comma.location];
    NSRange dash = [spec rangeOfString:@"-"];
    if (dash.location == NSNotFound) return NO;

    NSString *sStart = [[spec substringToIndex:dash.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSString *sEnd = [[spec substringFromIndex:dash.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    unsigned long long start = 0;
    unsigned long long end = totalLen - 1;

    if (!sStart.length && sEnd.length) {
        unsigned long long suffix = strtoull(sEnd.UTF8String, NULL, 10);
        if (suffix == 0) return NO;
        start = (suffix >= totalLen) ? 0 : (totalLen - suffix);
    } else if (sStart.length) {
        start = strtoull(sStart.UTF8String, NULL, 10);
        if (start >= totalLen) return NO;
        if (sEnd.length) {
            end = strtoull(sEnd.UTF8String, NULL, 10);
            if (end < start) return NO;
            if (end >= totalLen) end = totalLen - 1;
        }
    } else {
        return NO;
    }
    *outStart = start;
    *outEnd = end;
    return YES;
}

/* ---- WKURLSchemeHandler ---- */
@interface MBWebSchemeHandler : NSObject <WKURLSchemeHandler>
@property (nonatomic, copy) NSString *rootDir;
@property (nonatomic, copy) NSString *rootPrefix;
@property (nonatomic, strong) NSHashTable<id<WKURLSchemeTask>> *stoppedTasks;
@end

@implementation MBWebSchemeHandler

- (instancetype)initWithRootDir:(NSString *)rootDir {
    if ((self = [super init])) {
        _rootDir = mc_web_canonical_dir(rootDir) ?: rootDir;
        _rootPrefix = [_rootDir hasSuffix:@"/"] ? _rootDir : [_rootDir stringByAppendingString:@"/"];
        _stoppedTasks = [NSHashTable weakObjectsHashTable];
    }
    return self;
}

- (void)webView:(WKWebView *)webView startURLSchemeTask:(id<WKURLSchemeTask>)urlSchemeTask {
    (void)webView;
    NSURLRequest *req = urlSchemeTask.request;
    NSURL *url = req.URL;
    if (!url || ![[url.scheme lowercaseString] isEqualToString:kMBWebScheme]) {
        [urlSchemeTask didFailWithError:[NSError errorWithDomain:@"MBWebRunner" code:400 userInfo:nil]];
        return;
    }

    NSString *rawPath = url.path ?: @"/";
    NSString *decoded = [rawPath stringByRemovingPercentEncoding] ?: rawPath;
    while ([decoded hasPrefix:@"/"]) {
        decoded = [decoded substringFromIndex:1];
    }
    if (!decoded.length) decoded = @"index.html";

    if (!mc_web_is_safe_rel_path(decoded)) {
        NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:403 HTTPVersion:@"HTTP/1.1" headerFields:@{}];
        [urlSchemeTask didReceiveResponse:resp];
        [urlSchemeTask didFinish];
        return;
    }

    NSString *cand = [self.rootDir stringByAppendingPathComponent:decoded];
    char resolvedBuf[PATH_MAX];
    const char *resC = realpath(cand.fileSystemRepresentation, resolvedBuf);
    NSString *resolved = resC ? @(resC) : nil;
    if (!resolved || (![resolved isEqualToString:self.rootDir] && ![resolved hasPrefix:self.rootPrefix])) {
        NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:404 HTTPVersion:@"HTTP/1.1" headerFields:@{}];
        [urlSchemeTask didReceiveResponse:resp];
        [urlSchemeTask didFinish];
        return;
    }

    BOOL isDir = NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:resolved isDirectory:&isDir] || isDir) {
        NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:404 HTTPVersion:@"HTTP/1.1" headerFields:@{}];
        [urlSchemeTask didReceiveResponse:resp];
        [urlSchemeTask didFinish];
        return;
    }

    NSDictionary *attrs = [fm attributesOfItemAtPath:resolved error:nil];
    unsigned long long fileSize = [attrs[NSFileSize] unsignedLongLongValue];
    NSString *mime = mc_web_mime_for_path(resolved);
    NSString *rangeHeader = [req valueForHTTPHeaderField:@"Range"];

    unsigned long long start = 0, end = (fileSize > 0) ? (fileSize - 1) : 0;
    BOOL isRange = (fileSize > 0) && mc_web_parse_byte_range(rangeHeader, fileSize, &start, &end);

    if ([self.stoppedTasks containsObject:urlSchemeTask]) return;

    NSData *body = nil;
    if (fileSize > 0) {
        NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:resolved];
        if (!fh) {
            NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:500 HTTPVersion:@"HTTP/1.1" headerFields:@{}];
            [urlSchemeTask didReceiveResponse:resp];
            [urlSchemeTask didFinish];
            return;
        }
        [fh seekToFileOffset:start];
        unsigned long long want = end - start + 1;
        body = [fh readDataOfLength:(NSUInteger)want];
        [fh closeFile];
    } else {
        body = [NSData data];
    }

    NSMutableDictionary<NSString *, NSString *> *headers = [@{
        @"Content-Type": mime,
        @"Accept-Ranges": @"bytes",
        @"Content-Length": [NSString stringWithFormat:@"%llu", (unsigned long long)body.length],
        @"Access-Control-Allow-Origin": @"*",
        @"Cache-Control": @"no-cache",
    } mutableCopy];

    NSInteger status = 200;
    if (isRange) {
        status = 206;
        headers[@"Content-Range"] = [NSString stringWithFormat:@"bytes %llu-%llu/%llu", start, end, fileSize];
    }

    if ([self.stoppedTasks containsObject:urlSchemeTask]) return;
    NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:status HTTPVersion:@"HTTP/1.1" headerFields:headers];
    [urlSchemeTask didReceiveResponse:resp];
    if (body.length > 0 && ![self.stoppedTasks containsObject:urlSchemeTask]) {
        [urlSchemeTask didReceiveData:body];
    }
    if (![self.stoppedTasks containsObject:urlSchemeTask]) {
        [urlSchemeTask didFinish];
    }
}

- (void)webView:(WKWebView *)webView stopURLSchemeTask:(id<WKURLSchemeTask>)urlSchemeTask {
    (void)webView;
    [self.stoppedTasks addObject:urlSchemeTask];
}

@end

/* ---- Weak script message proxy to avoid retain cycle ---- */
@interface MBWeakMessageProxy : NSObject <WKScriptMessageHandler>
@property (nonatomic, weak) id<WKScriptMessageHandler> target;
- (instancetype)initWithTarget:(id<WKScriptMessageHandler>)target;
@end

@implementation MBWeakMessageProxy
- (instancetype)initWithTarget:(id<WKScriptMessageHandler>)target {
    if ((self = [super init])) { _target = target; }
    return self;
}
- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    [self.target userContentController:userContentController didReceiveScriptMessage:message];
}
@end

/* ---- Web Runner View Controller ---- */
@interface MBWebRunnerViewController : UIViewController <WKScriptMessageHandler, WKNavigationDelegate>
@property (nonatomic, copy) NSString *gameDir;
@property (nonatomic, copy) NSString *entryRelPath;
@property (nonatomic, copy) NSString *saveFilePath;
@property (nonatomic, weak) UIWindow *hostWindow;
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, strong) MBWebSchemeHandler *schemeHandler;
@property (nonatomic, strong) CADisplayLink *gamepadLink;
@property (nonatomic, copy) NSString *lastGamepadStateJSON;
@property (nonatomic, strong) UIView *virtualPadView;
@property (nonatomic, strong) UIButton *exitButton;
@property (nonatomic, strong) UIButton *padToggleButton;
@property (nonatomic, assign) uint32_t vpadMask;
@property (nonatomic, assign) BOOL tornDown;
@end

enum {
    MB_VPAD_UP    = 1u << 0,
    MB_VPAD_DOWN  = 1u << 1,
    MB_VPAD_LEFT  = 1u << 2,
    MB_VPAD_RIGHT = 1u << 3,
    MB_VPAD_A     = 1u << 4,
    MB_VPAD_B     = 1u << 5,
    MB_VPAD_MENU  = 1u << 6,
};

static NSString *mc_web_escape_json_for_js(NSString *raw) {
    if (!raw.length) return @"{}";
    NSString *s = [raw stringByReplacingOccurrencesOfString:@"</" withString:@"<\\/"];
    s = [s stringByReplacingOccurrencesOfString:@"\u2028" withString:@"\\u2028"];
    s = [s stringByReplacingOccurrencesOfString:@"\u2029" withString:@"\\u2029"];
    return s;
}

@implementation MBWebRunnerViewController

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }

- (NSString *)loadSavedStorageJSON {
    if (!self.saveFilePath.length) return @"{}";
    NSData *d = [NSData dataWithContentsOfFile:self.saveFilePath];
    if (!d.length) return @"{}";
    id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (![obj isKindOfClass:NSDictionary.class]) return @"{}";
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    return mc_web_escape_json_for_js(s);
}

- (NSString *)buildBootstrapUserScript {
    NSString *hydrated = [self loadSavedStorageJSON];
    return [NSString stringWithFormat:
        @"(function(){"
        @"  if (window.__machboxWebBootstrapped) return;"
        @"  window.__machboxWebBootstrapped = true;"
        // 1. Viewport + safe area + touch polish
        @"  function ensureMeta(){"
        @"    var head = document.head || document.getElementsByTagName('head')[0];"
        @"    if (!head) return;"
        @"    var m = document.querySelector('meta[name=viewport]');"
        @"    if (!m){ m = document.createElement('meta'); m.name='viewport'; head.appendChild(m); }"
        @"    m.content = 'width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover';"
        @"    var st = document.getElementById('__mb_safe_css');"
        @"    if (!st){"
        @"      st = document.createElement('style'); st.id='__mb_safe_css';"
        @"      st.textContent = 'html,body{margin:0;padding:0;background:#000;overflow:hidden;width:100%%;height:100%%;-webkit-user-select:none;user-select:none;-webkit-touch-callout:none;touch-action:manipulation;}canvas{max-width:100vw;max-height:100vh;}';"
        @"      head.appendChild(st);"
        @"    }"
        @"  }"
        @"  ensureMeta();"
        @"  document.addEventListener('DOMContentLoaded', ensureMeta, {once:true});"
        @"  document.addEventListener('contextmenu', function(e){ e.preventDefault(); });"
        // 2. Synchronous localStorage hydration & write-back mirror
        @"  var saved = %@;"
        @"  try {"
        @"    if (saved && typeof saved === 'object') {"
        @"      Object.keys(saved).forEach(function(k){"
        @"        try { window.localStorage.setItem(k, String(saved[k])); } catch(_){}"
        @"      });"
        @"    }"
        @"  } catch(_){}"
        @"  var syncTimer = null;"
        @"  window.__mbFlushStorage = function(){"
        @"    if (syncTimer) { clearTimeout(syncTimer); syncTimer = null; }"
        @"    try {"
        @"      var snap = {};"
        @"      for (var i = 0; i < window.localStorage.length; i++) {"
        @"        var k = window.localStorage.key(i);"
        @"        if (k !== null) snap[k] = window.localStorage.getItem(k);"
        @"      }"
        @"      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.machboxStorage) {"
        @"        window.webkit.messageHandlers.machboxStorage.postMessage(snap);"
        @"      }"
        @"      return JSON.stringify(snap);"
        @"    } catch(_){ return null; }"
        @"  };"
        @"  function flushStorage(){ return window.__mbFlushStorage(); }"
        @"  function scheduleFlush(){ if (!syncTimer) syncTimer = setTimeout(flushStorage, 150); }"
        @"  try {"
        @"    var sp = Storage.prototype;"
        @"    var oSet = sp.setItem, oRem = sp.removeItem, oClr = sp.clear;"
        @"    sp.setItem = function(k,v){ var r = oSet.call(this,k,v); if (this === window.localStorage) scheduleFlush(); return r; };"
        @"    sp.removeItem = function(k){ var r = oRem.call(this,k); if (this === window.localStorage) scheduleFlush(); return r; };"
        @"    sp.clear = function(){ var r = oClr.call(this); if (this === window.localStorage) scheduleFlush(); return r; };"
        @"  } catch(_){}"
        @"  window.addEventListener('pagehide', flushStorage);"
        @"  document.addEventListener('visibilitychange', function(){ if (document.hidden) flushStorage(); });"
        // Hook RPG Maker MV/MZ StorageManager if it appears later
        @"  window.__mbHookStorageManager = function(){"
        @"    var sm = window.StorageManager;"
        @"    if (!sm || sm.__mbHooked) return;"
        @"    sm.__mbHooked = true;"
        @"    ['save','saveToLocalStorage','saveToWebStorage','saveObject'].forEach(function(fn){"
        @"      if (typeof sm[fn] === 'function') {"
        @"        var orig = sm[fn];"
        @"        sm[fn] = function(){ var res = orig.apply(this, arguments); scheduleFlush(); return res; };"
        @"      }"
        @"    });"
        @"  };"
        @"  var smTries = 0; var smInt = setInterval(function(){ window.__mbHookStorageManager(); if (++smTries > 40) clearInterval(smInt); }, 250);"
        // 3. GCController -> HTML5 navigator.getGamepads() bridge
        @"  window.__machboxGamepads = [];"
        @"  window.__machboxUpdateGamepad = function(gp){"
        @"    var prev = window.__machboxGamepads[0] || null;"
        @"    if (!gp) {"
        @"      window.__machboxGamepads = [];"
        @"      if (prev) {"
        @"        try { window.dispatchEvent(new CustomEvent('gamepaddisconnected', {detail:{gamepad:prev}})); } catch(_){}"
        @"      }"
        @"      return;"
        @"    }"
        @"    var obj = {"
        @"      id: gp.id || 'MachBox Controller',"
        @"      index: 0,"
        @"      connected: true,"
        @"      timestamp: performance.now(),"
        @"      mapping: 'standard',"
        @"      axes: gp.axes || [0,0,0,0],"
        @"      buttons: (gp.buttons || []).map(function(v){ return {pressed: v > 0.5, touched: v > 0.1, value: v}; })"
        @"    };"
        @"    window.__machboxGamepads = [obj];"
        @"    if (!prev) {"
        @"      try {"
        @"        var ev = new Event('gamepadconnected'); ev.gamepad = obj; window.dispatchEvent(ev);"
        @"      } catch(_){}"
        @"    }"
        @"  };"
        @"  window.__machboxKeyEvent = function(code, key, keyCode, down){"
        @"    try {"
        @"      var ev = new KeyboardEvent(down ? 'keydown' : 'keyup', {code:code, key:key, keyCode:keyCode, which:keyCode, bubbles:true, cancelable:true});"
        @"      window.dispatchEvent(ev); document.dispatchEvent(ev);"
        @"    } catch(_){}"
        @"  };"
        @"  if (navigator) {"
        @"    navigator.getGamepads = function(){ return window.__machboxGamepads.slice(); };"
        @"  }"
        @"})();",
        hydrated];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];

    WKWebViewConfiguration *conf = [[WKWebViewConfiguration alloc] init];
    conf.websiteDataStore = [WKWebsiteDataStore nonPersistentDataStore];
    conf.allowsInlineMediaPlayback = YES;
    if (@available(iOS 10.0, *)) {
        conf.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
    }
    WKUserContentController *ucc = [[WKUserContentController alloc] init];
    [ucc addScriptMessageHandler:[[MBWeakMessageProxy alloc] initWithTarget:self] name:@"machboxStorage"];
    WKUserScript *boot = [[WKUserScript alloc] initWithSource:[self buildBootstrapUserScript]
                                                injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                             forMainFrameOnly:NO];
    [ucc addUserScript:boot];
    conf.userContentController = ucc;

    self.schemeHandler = [[MBWebSchemeHandler alloc] initWithRootDir:self.gameDir];
    [conf setURLSchemeHandler:self.schemeHandler forURLScheme:kMBWebScheme];

    self.webView = [[WKWebView alloc] initWithFrame:self.view.bounds configuration:conf];
    self.webView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.webView.backgroundColor = [UIColor blackColor];
    self.webView.opaque = YES;
    self.webView.scrollView.scrollEnabled = NO;
    self.webView.scrollView.bounces = NO;
    if (@available(iOS 11.0, *)) {
        self.webView.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    }
    self.webView.navigationDelegate = self;
    [self.view addSubview:self.webView];

    [self setupOverlayControls];
    [self setupGamepadPolling];

    NSString *entry = self.entryRelPath.length ? self.entryRelPath : @"index.html";
    NSString *urlStr = [NSString stringWithFormat:@"%@://%@/%@", kMBWebScheme, kMBWebHost, entry];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (url) {
        [self.webView loadRequest:[NSURLRequest requestWithURL:url]];
    }
}

- (void)setupOverlayControls {
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;

    // Compact Exit button (top-left safe area; keeps top-right clear for FPS HUD)
    UIButton *exitBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    exitBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [exitBtn setTitle:@"Exit" forState:UIControlStateNormal];
    exitBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [exitBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    exitBtn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
    exitBtn.layer.cornerRadius = 14.0;
    exitBtn.layer.borderWidth = 0.75;
    exitBtn.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.28].CGColor;
    [exitBtn addTarget:self action:@selector(onExitTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:exitBtn];
    self.exitButton = exitBtn;

    // Optional virtual gamepad toggle (to the right of Exit in top-left safe area)
    UIButton *padBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    padBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [padBtn setTitle:@"Pad" forState:UIControlStateNormal];
    padBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [padBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    padBtn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
    padBtn.layer.cornerRadius = 14.0;
    padBtn.layer.borderWidth = 0.75;
    padBtn.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.28].CGColor;
    [padBtn addTarget:self action:@selector(onToggleVirtualPad) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:padBtn];
    self.padToggleButton = padBtn;

    [NSLayoutConstraint activateConstraints:@[
        [exitBtn.topAnchor constraintEqualToAnchor:safe.topAnchor constant:10],
        [exitBtn.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:10],
        [exitBtn.widthAnchor constraintEqualToConstant:56],
        [exitBtn.heightAnchor constraintEqualToConstant:28],

        [padBtn.leadingAnchor constraintEqualToAnchor:exitBtn.trailingAnchor constant:8],
        [padBtn.centerYAnchor constraintEqualToAnchor:exitBtn.centerYAnchor],
        [padBtn.widthAnchor constraintEqualToConstant:52],
        [padBtn.heightAnchor constraintEqualToConstant:28],
    ]];

    // Virtual gamepad overlay (hidden by default; shown on demand)
    UIView *vpad = [[UIView alloc] initWithFrame:CGRectZero];
    vpad.translatesAutoresizingMaskIntoConstraints = NO;
    vpad.hidden = YES;
    vpad.userInteractionEnabled = YES;
    [self.view addSubview:vpad];
    self.virtualPadView = vpad;

    [NSLayoutConstraint activateConstraints:@[
        [vpad.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12],
        [vpad.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12],
        [vpad.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-12],
        [vpad.heightAnchor constraintEqualToConstant:132],
    ]];

    auto addPadBtn = ^(NSString *title, uint32_t mask, CGFloat x, CGFloat y, CGFloat w, CGFloat h, BOOL pinRight) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.translatesAutoresizingMaskIntoConstraints = NO;
        b.tag = (NSInteger)mask;
        [b setTitle:title forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
        [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        b.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.18];
        b.layer.cornerRadius = MIN(w, h) * 0.5;
        b.layer.borderWidth = 1.0;
        b.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.35].CGColor;
        [b addTarget:self action:@selector(onVpadDown:) forControlEvents:UIControlEventTouchDown];
        [b addTarget:self action:@selector(onVpadUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        [vpad addSubview:b];
        NSLayoutXAxisAnchor *anchor = pinRight ? vpad.trailingAnchor : vpad.leadingAnchor;
        [NSLayoutConstraint activateConstraints:@[
            pinRight ? [b.trailingAnchor constraintEqualToAnchor:anchor constant:-x]
                     : [b.leadingAnchor constraintEqualToAnchor:anchor constant:x],
            [b.bottomAnchor constraintEqualToAnchor:vpad.bottomAnchor constant:-y],
            [b.widthAnchor constraintEqualToConstant:w],
            [b.heightAnchor constraintEqualToConstant:h],
        ]];
    };
    addPadBtn(@"▲", MB_VPAD_UP,    44, 88, 42, 42, NO);
    addPadBtn(@"▼", MB_VPAD_DOWN,  44,  0, 42, 42, NO);
    addPadBtn(@"◀", MB_VPAD_LEFT,   0, 44, 42, 42, NO);
    addPadBtn(@"▶", MB_VPAD_RIGHT, 88, 44, 42, 42, NO);
    addPadBtn(@"A", MB_VPAD_A,     10, 48, 54, 54, YES);
    addPadBtn(@"B", MB_VPAD_B,     74, 12, 48, 48, YES);
    addPadBtn(@"≡", MB_VPAD_MENU, 134, 54, 42, 34, YES);
}

- (void)onToggleVirtualPad {
    self.virtualPadView.hidden = !self.virtualPadView.hidden;
    if (self.virtualPadView.hidden) {
        self.vpadMask = 0;
        [self pushGamepadStateNow];
    }
}

- (void)dispatchKeyForMask:(uint32_t)mask down:(BOOL)down {
    NSString *code = nil, *key = nil;
    int keyCode = 0;
    switch (mask) {
        case MB_VPAD_UP:    code = @"ArrowUp";    key = @"ArrowUp";    keyCode = 38; break;
        case MB_VPAD_DOWN:  code = @"ArrowDown";  key = @"ArrowDown";  keyCode = 40; break;
        case MB_VPAD_LEFT:  code = @"ArrowLeft";  key = @"ArrowLeft";  keyCode = 37; break;
        case MB_VPAD_RIGHT: code = @"ArrowRight"; key = @"ArrowRight"; keyCode = 39; break;
        case MB_VPAD_A:     code = @"Enter";      key = @"Enter";      keyCode = 13; break;
        case MB_VPAD_B:     code = @"Escape";     key = @"Escape";     keyCode = 27; break;
        case MB_VPAD_MENU:  code = @"KeyX";       key = @"x";          keyCode = 88; break;
        default: return;
    }
    NSString *js = [NSString stringWithFormat:@"window.__machboxKeyEvent && window.__machboxKeyEvent('%@','%@',%d,%@);",
                    code, key, keyCode, down ? @"true" : @"false"];
    [self.webView evaluateJavaScript:js completionHandler:nil];
}

- (void)onVpadDown:(UIButton *)sender {
    uint32_t mask = (uint32_t)sender.tag;
    self.vpadMask |= mask;
    [self dispatchKeyForMask:mask down:YES];
    [self pushGamepadStateNow];
}

- (void)onVpadUp:(UIButton *)sender {
    uint32_t mask = (uint32_t)sender.tag;
    self.vpadMask &= ~mask;
    [self dispatchKeyForMask:mask down:NO];
    [self pushGamepadStateNow];
}

- (void)setupGamepadPolling {
    self.gamepadLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(pushGamepadStateNow)];
    if (@available(iOS 15.0, *)) {
        self.gamepadLink.preferredFrameRateRange = CAFrameRateRangeMake(15, 30, 30);
    } else {
        self.gamepadLink.preferredFramesPerSecond = 30;
    }
    [self.gamepadLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)pushGamepadStateNow {
    if (self.tornDown || !self.webView) return;
    GCController *ctrl = GCController.controllers.firstObject;
    BOOL useVpad = !self.virtualPadView.hidden;

    if (!ctrl && !useVpad) {
        if (![self.lastGamepadStateJSON isEqualToString:@"null"]) {
            self.lastGamepadStateJSON = @"null";
            [self.webView evaluateJavaScript:@"window.__machboxUpdateGamepad && window.__machboxUpdateGamepad(null);" completionHandler:nil];
        }
        return;
    }

    float btns[16] = {0};
    float axes[4] = {0};
    NSString *ctrlId = @"MachBox Virtual Pad";

    if (ctrl && ctrl.extendedGamepad) {
        GCExtendedGamepad *gp = ctrl.extendedGamepad;
        ctrlId = ctrl.vendorName.length ? ctrl.vendorName : @"GCController";
        btns[0]  = gp.buttonA.value;
        btns[1]  = gp.buttonB.value;
        btns[2]  = gp.buttonX.value;
        btns[3]  = gp.buttonY.value;
        btns[4]  = gp.leftShoulder.value;
        btns[5]  = gp.rightShoulder.value;
        btns[6]  = gp.leftTrigger.value;
        btns[7]  = gp.rightTrigger.value;
        if (gp.buttonOptions) btns[8] = gp.buttonOptions.value;
        btns[9]  = gp.buttonMenu.value;
        if (gp.leftThumbstickButton)  btns[10] = gp.leftThumbstickButton.value;
        if (gp.rightThumbstickButton) btns[11] = gp.rightThumbstickButton.value;
        btns[12] = gp.dpad.up.value;
        btns[13] = gp.dpad.down.value;
        btns[14] = gp.dpad.left.value;
        btns[15] = gp.dpad.right.value;
        axes[0]  = gp.leftThumbstick.xAxis.value;
        axes[1]  = -gp.leftThumbstick.yAxis.value;
        axes[2]  = gp.rightThumbstick.xAxis.value;
        axes[3]  = -gp.rightThumbstick.yAxis.value;
    }

    if (self.vpadMask & MB_VPAD_A)     btns[0] = 1.0f;
    if (self.vpadMask & MB_VPAD_B)     btns[1] = 1.0f;
    if (self.vpadMask & MB_VPAD_MENU)  btns[9] = 1.0f;
    if (self.vpadMask & MB_VPAD_UP)    btns[12] = 1.0f;
    if (self.vpadMask & MB_VPAD_DOWN)  btns[13] = 1.0f;
    if (self.vpadMask & MB_VPAD_LEFT)  btns[14] = 1.0f;
    if (self.vpadMask & MB_VPAD_RIGHT) btns[15] = 1.0f;

    NSMutableArray<NSNumber *> *btnArr = [NSMutableArray arrayWithCapacity:16];
    for (int i = 0; i < 16; i++) [btnArr addObject:@(roundf(btns[i] * 100.0f) / 100.0f)];
    NSMutableArray<NSNumber *> *axArr = [NSMutableArray arrayWithCapacity:4];
    for (int i = 0; i < 4; i++) [axArr addObject:@(roundf(axes[i] * 100.0f) / 100.0f)];

    NSDictionary *payload = @{@"id": ctrlId, @"buttons": btnArr, @"axes": axArr};
    NSData *jd = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!jd) return;
    NSString *json = [[NSString alloc] initWithData:jd encoding:NSUTF8StringEncoding];
    if ([json isEqualToString:self.lastGamepadStateJSON]) return;
    self.lastGamepadStateJSON = json;
    NSString *js = [NSString stringWithFormat:@"window.__machboxUpdateGamepad && window.__machboxUpdateGamepad(%@);", json];
    [self.webView evaluateJavaScript:js completionHandler:nil];
}

- (void)persistStorageDictionary:(NSDictionary *)dict {
    if (![dict isKindOfClass:NSDictionary.class] || !self.saveFilePath.length) return;
    NSString *dir = [self.saveFilePath stringByDeletingLastPathComponent];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
    if (data) {
        [data writeToFile:self.saveFilePath atomically:YES];
    }
}

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    (void)userContentController;
    if (![message.name isEqualToString:@"machboxStorage"]) return;
    if (![message.body isKindOfClass:NSDictionary.class]) return;
    [self persistStorageDictionary:(NSDictionary *)message.body];
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    (void)navigation;
    [webView evaluateJavaScript:@"window.__mbHookStorageManager && window.__mbHookStorageManager();" completionHandler:nil];
}

- (void)onExitTapped {
    if (self.tornDown) return;
    self.tornDown = YES;

    [self.gamepadLink invalidate];
    self.gamepadLink = nil;

    WKWebView *wv = self.webView;
    UIWindow *hw = self.hostWindow;
    __block BOOL finished = NO;

    void (^finishCleanup)(void) = ^{
        if (finished) return;
        finished = YES;
        [wv.configuration.userContentController removeScriptMessageHandlerForName:@"machboxStorage"];
        [wv stopLoading];
        [self dismissViewControllerAnimated:YES completion:^{
            if (hw) {
                hw.hidden = NO;
                if (hw.rootViewController && hw.rootViewController.view) {
                    hw.rootViewController.view.hidden = NO;
                }
                [hw makeKeyAndVisible];
            }
            g_mc_web_running = NO;
            [[NSNotificationCenter defaultCenter] postNotificationName:@"MCL1RunnerDidFinishNotification" object:nil];
        }];
    };

    if (!wv) {
        finishCleanup();
        return;
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(250 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(),
                   finishCleanup);

    NSString *flushJS =
        @"(function(){"
        @"  try {"
        @"    if (window.__mbFlushStorage) return window.__mbFlushStorage();"
        @"    var s = {};"
        @"    for (var i = 0; i < window.localStorage.length; i++) {"
        @"      var k = window.localStorage.key(i);"
        @"      if (k !== null) s[k] = window.localStorage.getItem(k);"
        @"    }"
        @"    return JSON.stringify(s);"
        @"  } catch(_) { return null; }"
        @"})();";
    [wv evaluateJavaScript:flushJS completionHandler:^(id result, NSError *error) {
        if (!error) {
            if ([result isKindOfClass:NSString.class]) {
                NSData *jd = [(NSString *)result dataUsingEncoding:NSUTF8StringEncoding];
                if (jd.length) {
                    id obj = [NSJSONSerialization JSONObjectWithData:jd options:0 error:nil];
                    if ([obj isKindOfClass:NSDictionary.class]) {
                        [self persistStorageDictionary:(NSDictionary *)obj];
                    }
                }
            } else if ([result isKindOfClass:NSDictionary.class]) {
                [self persistStorageDictionary:(NSDictionary *)result];
            }
        }
        finishCleanup();
    }];
}

- (void)dealloc {
    [self.gamepadLink invalidate];
    self.gamepadLink = nil;
}

@end

static UIViewController *mc_web_top_view_controller(UIWindow *hostWin) {
    UIViewController *vc = hostWin ? hostWin.rootViewController : nil;
    if (!vc) {
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
            if (![sc isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *ws = (UIWindowScene *)sc;
            for (UIWindow *w in ws.windows) {
                if (w.isKeyWindow && w.rootViewController) {
                    vc = w.rootViewController;
                    break;
                }
            }
            if (vc) break;
        }
    }
    while (vc.presentedViewController) {
        vc = vc.presentedViewController;
    }
    return vc;
}

extern "C" __attribute__((visibility("default")))
int32_t machbox_web_runner_launch(const MachBoxL1RunnerConfig *cfg) {
    if (!cfg || cfg->struct_size < sizeof(uint32_t) * 2 || cfg->abi_version != MACHBOX_L1_RUNNER_ABI_VERSION) {
        fprintf(stderr, "[MachBoxWebRunner] ERROR: invalid MachBoxL1RunnerConfig\n");
        fflush(stderr);
        return -1;
    }
    if (!cfg->game_dir || !cfg->game_dir[0]) {
        fprintf(stderr, "[MachBoxWebRunner] ERROR: empty game_dir\n");
        fflush(stderr);
        return -2;
    }
    if (g_mc_web_running) {
        fprintf(stderr, "[MachBoxWebRunner] ERROR: Web runner already active\n");
        fflush(stderr);
        return -3;
    }
    g_mc_web_running = YES;

    NSString *gameDir = @(cfg->game_dir);
    NSString *payload = (cfg->payload_path && cfg->payload_path[0]) ? @(cfg->payload_path) : @"";
    NSString *saveDir = (cfg->save_dir && cfg->save_dir[0]) ? @(cfg->save_dir) : @"";
    if (!saveDir.length) {
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        saveDir = [docs stringByAppendingPathComponent:@"Saves/WebRunner"];
    }
    [NSFileManager.defaultManager createDirectoryAtPath:saveDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *entryRel = mc_web_resolve_entry_rel(gameDir, payload);
    NSString *saveFile = [saveDir stringByAppendingPathComponent:@"web_storage.json"];
    UIWindow *hostWin = (__bridge UIWindow *)cfg->host_ui_window;

    fprintf(stderr, "[MachBoxWebRunner] launch game_dir=%s entry=%s save=%s zero_jit=1\n",
            gameDir.UTF8String, entryRel.UTF8String, saveFile.UTF8String);
    fflush(stderr);

    dispatch_async(dispatch_get_main_queue(), ^{
        MBWebRunnerViewController *vc = [[MBWebRunnerViewController alloc] init];
        vc.gameDir = gameDir;
        vc.entryRelPath = entryRel;
        vc.saveFilePath = saveFile;
        vc.hostWindow = hostWin;
        vc.modalPresentationStyle = UIModalPresentationFullScreen;

        UIViewController *presenter = mc_web_top_view_controller(hostWin);
        if (!presenter) {
            fprintf(stderr, "[MachBoxWebRunner] ERROR: no presenter UIViewController found\n");
            fflush(stderr);
            g_mc_web_running = NO;
            [[NSNotificationCenter defaultCenter] postNotificationName:@"MCL1RunnerDidFinishNotification" object:nil];
            return;
        }
        [presenter presentViewController:vc animated:YES completion:nil];
    });
    return 0;
}
