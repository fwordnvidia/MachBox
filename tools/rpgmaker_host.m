// Native arm64 macOS host for RPG Maker MV / MZ HTML5 games.
// Replaces x86 NW.js / Chromium with system WKWebView + custom WKURLSchemeHandler
// serving Contents/Resources/www/ over rpgm://app/ (zero CORS issues, zero JIT).
// Works seamlessly both natively on macOS and inside MachBox iOS container (where
// WKWebView is a UIView attached to NSView.hostView).
#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#import <dlfcn.h>
#import <objc/message.h>

int main(int argc, const char *argv[]);

@interface RpgMakerSchemeHandler : NSObject <WKURLSchemeHandler>
@property (nonatomic, copy) NSString *wwwRoot;
@end

@implementation RpgMakerSchemeHandler

+ (NSString *)mimeTypeForPath:(NSString *)path {
    NSString *ext = path.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"html"] || [ext isEqualToString:@"htm"]) return @"text/html; charset=utf-8";
    if ([ext isEqualToString:@"js"] || [ext isEqualToString:@"mjs"]) return @"application/javascript; charset=utf-8";
    if ([ext isEqualToString:@"css"]) return @"text/css; charset=utf-8";
    if ([ext isEqualToString:@"json"]) return @"application/json; charset=utf-8";
    if ([ext isEqualToString:@"wasm"]) return @"application/wasm";
    if ([ext isEqualToString:@"png"]) return @"image/png";
    if ([ext isEqualToString:@"jpg"] || [ext isEqualToString:@"jpeg"]) return @"image/jpeg";
    if ([ext isEqualToString:@"webp"]) return @"image/webp";
    if ([ext isEqualToString:@"svg"]) return @"image/svg+xml";
    if ([ext isEqualToString:@"ogg"]) return @"audio/ogg";
    if ([ext isEqualToString:@"m4a"]) return @"audio/mp4";
    if ([ext isEqualToString:@"mp3"]) return @"audio/mpeg";
    if ([ext isEqualToString:@"wav"]) return @"audio/wav";
    if ([ext isEqualToString:@"webm"]) return @"video/webm";
    if ([ext isEqualToString:@"mp4"]) return @"video/mp4";
    if ([ext isEqualToString:@"woff2"]) return @"font/woff2";
    if ([ext isEqualToString:@"woff"]) return @"font/woff";
    if ([ext isEqualToString:@"ttf"] || [ext isEqualToString:@"otf"]) return @"font/ttf";
    return @"application/octet-stream";
}

- (void)webView:(WKWebView *)webView startURLSchemeTask:(id<WKURLSchemeTask>)urlSchemeTask {
    NSURL *url = urlSchemeTask.request.URL;
    NSString *rel = url.path ?: @"/index.html";
    while ([rel hasPrefix:@"/"]) rel = [rel substringFromIndex:1];
    if (rel.length == 0) rel = @"index.html";
    rel = [rel stringByRemovingPercentEncoding] ?: rel;

    NSString *rootStd = [self.wwwRoot stringByStandardizingPath] ?: @"";
    NSString *rootPrefix = [rootStd hasSuffix:@"/"] ? rootStd : [rootStd stringByAppendingString:@"/"];
    NSString *full = [[rootStd stringByAppendingPathComponent:rel] stringByStandardizingPath];
    if (!rootStd.length || (![full isEqualToString:rootStd] && ![full hasPrefix:rootPrefix])) {
        [urlSchemeTask didFailWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNoPermissionsToReadFile userInfo:nil]];
        return;
    }

    NSData *data = [NSData dataWithContentsOfFile:full];
    if (!data) {
        // Case-insensitive fallback (Windows RPG Maker projects often mix filename casing)
        NSString *dir = [full stringByDeletingLastPathComponent];
        NSString *want = [[full lastPathComponent] lowercaseString];
        NSArray<NSString *> *entries = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
        for (NSString *e in entries) {
            if ([e.lowercaseString isEqualToString:want]) {
                full = [dir stringByAppendingPathComponent:e];
                data = [NSData dataWithContentsOfFile:full];
                break;
            }
        }
    }

    if (!data) {
        NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:404 HTTPVersion:@"HTTP/1.1" headerFields:@{
            @"Access-Control-Allow-Origin": @"*",
        }];
        [urlSchemeTask didReceiveResponse:resp];
        [urlSchemeTask didFinish];
        return;
    }

    NSString *mime = [RpgMakerSchemeHandler mimeTypeForPath:full];
    NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:200 HTTPVersion:@"HTTP/1.1" headerFields:@{
        @"Content-Type": mime,
        @"Content-Length": [NSString stringWithFormat:@"%lu", (unsigned long)data.length],
        @"Access-Control-Allow-Origin": @"*",
        @"Cache-Control": @"no-cache",
    }];
    [urlSchemeTask didReceiveResponse:resp];
    [urlSchemeTask didReceiveData:data];
    [urlSchemeTask didFinish];
}

- (void)webView:(WKWebView *)webView stopURLSchemeTask:(id<WKURLSchemeTask>)urlSchemeTask {}
@end

@interface RpgMakerAppDelegate : NSObject <NSApplicationDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, strong) RpgMakerSchemeHandler *schemeHandler;
@end

@implementation RpgMakerAppDelegate

+ (NSString *)resolveWwwDirectory {
    NSFileManager *fm = [NSFileManager defaultManager];
    // 1. Resolve relative to guest binary path (works inside MachBox iOS container & standalone macOS)
    Dl_info dlInfo = {0};
    if (dladdr((const void *)&main, &dlInfo) && dlInfo.dli_fname) {
        NSString *binPath = [NSString stringWithUTF8String:dlInfo.dli_fname];
        NSString *contentsDir = [[binPath stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
        NSString *resWww = [[contentsDir stringByAppendingPathComponent:@"Resources/www"] stringByStandardizingPath];
        if ([fm fileExistsAtPath:[resWww stringByAppendingPathComponent:@"index.html"]]) {
            return resWww;
        }
        NSString *resDir = [[contentsDir stringByAppendingPathComponent:@"Resources"] stringByStandardizingPath];
        if ([fm fileExistsAtPath:[resDir stringByAppendingPathComponent:@"index.html"]]) {
            return resDir;
        }
    }
    // 2. Fallback to NSBundle mainBundle
    NSString *resDir = [[NSBundle mainBundle] resourcePath] ?: @".";
    NSString *wwwDir = [[resDir stringByAppendingPathComponent:@"www"] stringByStandardizingPath];
    if ([fm fileExistsAtPath:wwwDir]) return wwwDir;
    return [resDir stringByStandardizingPath];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSString *wwwDir = [RpgMakerAppDelegate resolveWwwDirectory];
    CGRect frame = NSMakeRect(0, 0, 1280, 720);
    self.window = [[NSWindow alloc] initWithContentRect:frame
                                              styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable)
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    NSString *title = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleDisplayName"]
                   ?: [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleName"]
                   ?: @"RPG Maker";
    [self.window setTitle:title];

    NSView *rootView = [[NSView alloc] initWithFrame:frame];
    [self.window setContentView:rootView];
    [self.window makeKeyAndOrderFront:nil];

    WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
    if ([cfg respondsToSelector:NSSelectorFromString(@"setAllowsInlineMediaPlayback:")]) {
        [cfg setValue:@YES forKey:@"allowsInlineMediaPlayback"];
    }
    if ([cfg respondsToSelector:@selector(setMediaTypesRequiringUserActionForPlayback:)]) {
        cfg.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
    }
    self.schemeHandler = [[RpgMakerSchemeHandler alloc] init];
    self.schemeHandler.wwwRoot = wwwDir;
    [cfg setURLSchemeHandler:self.schemeHandler forURLScheme:@"rpgm"];

    SEL hostSel = NSSelectorFromString(@"hostView");
    if ([rootView respondsToSelector:hostSel]) {
        // Running inside MachBox iOS container: WKWebView is a UIView, attach directly to ShimHostView
        id hostUIView = ((id (*)(id, SEL))objc_msgSend)(rootView, hostSel);
        CGRect hostBounds = ((CGRect (*)(id, SEL))objc_msgSend)(hostUIView, @selector(bounds));
        if (hostBounds.size.width < 1.0 || hostBounds.size.height < 1.0) {
            hostBounds = frame;
        }
        self.webView = [[WKWebView alloc] initWithFrame:hostBounds configuration:cfg];
        // UIViewAutoresizingFlexibleWidth (1<<1) | UIViewAutoresizingFlexibleHeight (1<<4) = 18
        ((void (*)(id, SEL, NSUInteger))objc_msgSend)(self.webView, @selector(setAutoresizingMask:), 18u);
        ((void (*)(id, SEL, id))objc_msgSend)(hostUIView, @selector(addSubview:), self.webView);
    } else {
        // Native macOS
        self.webView = [[WKWebView alloc] initWithFrame:rootView.bounds configuration:cfg];
        [self.webView setAutoresizingMask:(NSViewWidthSizable | NSViewHeightSizable)];
        [rootView addSubview:self.webView];
    }

    NSURL *entry = [NSURL URLWithString:@"rpgm://app/index.html"];
    NSLog(@"RpgMakerHost: loading %@ from %@", entry, wwwDir);
    [self.webView loadRequest:[NSURLRequest requestWithURL:entry]];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    return YES;
}
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        RpgMakerAppDelegate *delegate = [[RpgMakerAppDelegate alloc] init];
        [app setDelegate:delegate];
        [app run];
    }
    return 0;
}
