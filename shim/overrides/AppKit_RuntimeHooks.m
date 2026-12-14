// Process-level fixes for Mac binaries on iOS, installed before main() runs.
// - Bundle path: Info.plist SHIMMacRoot = "Mac" means the Mac app tree lives in
//   <app>/Mac/Contents; -[NSBundle bundlePath]/executablePath/resourcePath on the main bundle
//   report <app>/Mac, <app>/Mac/Contents/MacOS/<exe> and <app>/Mac/Contents/Resources as on macOS.
// - Mono: iOS forbids JIT, so the moment libmonobdwgc / libmonosgen / libcoreclr loads
//   we switch it to interpreter-only (MONO_AOT_MODE_INTERP_ONLY). Override with SHIM_MONO_AOT_MODE.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <TargetConditionals.h>
#import <dlfcn.h>
#import <stdatomic.h>
#import <mach-o/dyld.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>

enum { MONO_AOT_MODE_INTERP_ONLY = 8 };

static void ImageAdded(const struct mach_header *mh, intptr_t slide) {
    Dl_info info;
    if (!dladdr(mh, &info) || !info.dli_fname) return;
    if (!strstr(info.dli_fname, "libmonobdwgc") &&
        !strstr(info.dli_fname, "libmonosgen") &&
        !strstr(info.dli_fname, "libcoreclr")) {
        return;
    }
    if (getenv("MC_HOST_CONTROLS_MONO_AOT")) return;
    static atomic_bool sMonoAotConfigured = false;
    if (atomic_exchange(&sMonoAotConfigured, true)) return;
    void *h = dlopen(info.dli_fname, RTLD_NOLOAD | RTLD_LAZY);
    void (*setMode)(int) = h ? dlsym(h, "mono_jit_set_aot_mode") : NULL;
    if (!setMode) {
        NSLog(@"SHIM mono runtime (%s) loaded without mono_jit_set_aot_mode", info.dli_fname);
        return;
    }
    const char *env = getenv("SHIM_MONO_AOT_MODE");
    int mode = env ? atoi(env) : MONO_AOT_MODE_INTERP_ONLY;
    NSLog(@"SHIM mono loaded (%s), aot mode -> %d (set)", info.dli_fname, mode);
    setMode(mode);
    setenv("MC_SHIM_MONO_AOT_SET", "1", 1);
}

static NSString *gMacRoot;
static NSString *gMacExeName;
static BOOL gBundleSwizzled;
static IMP gBundlePath, gExecutablePath, gResourcePath;

static NSString *ShimResourcePath(NSBundle *self, SEL _cmd) {
    return self == NSBundle.mainBundle && gMacRoot ? [gMacRoot stringByAppendingPathComponent:@"Contents/Resources"]
                                                   : ((NSString *(*)(id, SEL))gResourcePath)(self, _cmd);
}

static NSString *ShimBundlePath(NSBundle *self, SEL _cmd) {
    return self == NSBundle.mainBundle && gMacRoot ? gMacRoot : ((NSString *(*)(id, SEL))gBundlePath)(self, _cmd);
}

static NSString *ShimExecutablePath(NSBundle *self, SEL _cmd) {
    NSString *real = ((NSString *(*)(id, SEL))gExecutablePath)(self, _cmd);
    if (self != NSBundle.mainBundle || !gMacRoot) return real;
    return [gMacRoot stringByAppendingFormat:@"/Contents/MacOS/%@", gMacExeName ?: real.lastPathComponent];
}

// URL variants report the same Mac paths (No Man's Sky: resourceURL.path + "/GAMEDATA").
static IMP gBundleURL, gExecutableURL, gResourceURL;
static NSURL *ShimBundleURL(NSBundle *self, SEL _cmd) {
    return self == NSBundle.mainBundle && gMacRoot ? [NSURL fileURLWithPath:ShimBundlePath(self, @selector(bundlePath)) isDirectory:YES]
                                                   : ((NSURL *(*)(id, SEL))gBundleURL)(self, _cmd);
}
static NSURL *ShimResourceURL(NSBundle *self, SEL _cmd) {
    return self == NSBundle.mainBundle && gMacRoot ? [NSURL fileURLWithPath:ShimResourcePath(self, @selector(resourcePath)) isDirectory:YES]
                                                   : ((NSURL *(*)(id, SEL))gResourceURL)(self, _cmd);
}
static NSURL *ShimExecutableURL(NSBundle *self, SEL _cmd) {
    return self == NSBundle.mainBundle && gMacRoot ? [NSURL fileURLWithPath:ShimExecutablePath(self, @selector(executablePath))]
                                                   : ((NSURL *(*)(id, SEL))gExecutableURL)(self, _cmd);
}

// Main-bundle resource lookups fall back to the Mac tree's Contents/Resources.
static IMP gPathForResource, gURLForResource, gInfoDict;
static NSDictionary *gMergedInfoDict;
static NSDictionary *ShimInfoDictionary(NSBundle *self, SEL _cmd) {
    NSDictionary *base = ((NSDictionary *(*)(id, SEL))gInfoDict)(self, _cmd);
    if (self != NSBundle.mainBundle || !gMacRoot) return base;
    if (gMergedInfoDict) return gMergedInfoDict;
    NSString *macPlistPath = [gMacRoot stringByAppendingPathComponent:@"Contents/Info.plist"];
    NSDictionary *macDict = [NSDictionary dictionaryWithContentsOfFile:macPlistPath];
    if (!macDict.count) {
        gMergedInfoDict = base;
        return base;
    }
    NSMutableDictionary *merged = [base mutableCopy];
    for (NSString *k in @[@"CFBundleExecutable", @"NSMainNibFile", @"NSPrincipalClass",
                          @"CFBundleName", @"CFBundleDisplayName",
                          @"CFBundleShortVersionString", @"CFBundleVersion",
                          @"NSHumanReadableCopyright"]) {
        id v = macDict[k];
        if (v) merged[k] = v;
    }
    gMergedInfoDict = [merged copy];
    return gMergedInfoDict;
}
static NSString *ShimMacResource(NSString *name, NSString *ext) {
    if (!gMacRoot) return nil;
    NSString *resDir = [gMacRoot stringByAppendingPathComponent:@"Contents/Resources"];
    if (!name.length) {
        if (!ext.length) return nil;
        NSArray<NSString *> *items = [[NSFileManager.defaultManager contentsOfDirectoryAtPath:resDir error:nil]
                                      sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *item in items) {
            if ([item.pathExtension caseInsensitiveCompare:ext] == NSOrderedSame) {
                return [resDir stringByAppendingPathComponent:item];
            }
        }
        return nil;
    }
    NSString *file = ext.length ? [name stringByAppendingPathExtension:ext] : name;
    NSString *p = [resDir stringByAppendingPathComponent:file];
    return [NSFileManager.defaultManager fileExistsAtPath:p] ? p : nil;
}
static NSString *ShimPathForResource(NSBundle *self, SEL _cmd, NSString *name, NSString *ext) {
    NSString *r = ((NSString *(*)(id, SEL, id, id))gPathForResource)(self, _cmd, name, ext);
    if (r || self != NSBundle.mainBundle || (!name.length && !ext.length)) return r;
    return ShimMacResource(name, ext);
}
static NSURL *ShimURLForResource(NSBundle *self, SEL _cmd, NSString *name, NSString *ext) {
    NSURL *r = ((NSURL *(*)(id, SEL, id, id))gURLForResource)(self, _cmd, name, ext);
    if (r || self != NSBundle.mainBundle || (!name.length && !ext.length)) return r;
    NSString *p = ShimMacResource(name, ext);
    return p ? [NSURL fileURLWithPath:p] : nil;
}

static void ShimInstallBundleSwizzles(void) {
    if (gBundleSwizzled) return;
    gBundleSwizzled = YES;
    Method bp = class_getInstanceMethod(NSBundle.class, @selector(bundlePath));
    Method ep = class_getInstanceMethod(NSBundle.class, @selector(executablePath));
    gBundlePath = method_setImplementation(bp, (IMP)ShimBundlePath);
    gExecutablePath = method_setImplementation(ep, (IMP)ShimExecutablePath);
    gResourcePath = method_setImplementation(class_getInstanceMethod(NSBundle.class, @selector(resourcePath)), (IMP)ShimResourcePath);
    gBundleURL = method_setImplementation(class_getInstanceMethod(NSBundle.class, @selector(bundleURL)), (IMP)ShimBundleURL);
    gResourceURL = method_setImplementation(class_getInstanceMethod(NSBundle.class, @selector(resourceURL)), (IMP)ShimResourceURL);
    gExecutableURL = method_setImplementation(class_getInstanceMethod(NSBundle.class, @selector(executableURL)), (IMP)ShimExecutableURL);
    gPathForResource = method_setImplementation(class_getInstanceMethod(NSBundle.class, @selector(pathForResource:ofType:)), (IMP)ShimPathForResource);
    gURLForResource = method_setImplementation(class_getInstanceMethod(NSBundle.class, @selector(URLForResource:withExtension:)), (IMP)ShimURLForResource);
    gInfoDict = method_setImplementation(class_getInstanceMethod(NSBundle.class, @selector(infoDictionary)), (IMP)ShimInfoDictionary);
}

__attribute__((constructor)) static void ShimRuntimeInit(void) {
    _dyld_register_func_for_add_image(ImageAdded);
    NSBundle *main = NSBundle.mainBundle;
    NSString *root = main.infoDictionary[@"SHIMMacRoot"];
    if (root) {
        gMacRoot = [main.bundlePath stringByAppendingPathComponent:root];
        ShimInstallBundleSwizzles();
        NSLog(@"SHIM bundle path -> %@", gMacRoot);
        // Diagnostic: games often dlopen their own libraries and hide the loader error.
        NSString *fw = [gMacRoot stringByAppendingPathComponent:@"Contents/Frameworks"];
        for (NSString *f in [NSFileManager.defaultManager contentsOfDirectoryAtPath:fw error:nil]) {
            if (![f.pathExtension isEqualToString:@"dylib"]) continue;
            void *h = dlopen([fw stringByAppendingPathComponent:f].fileSystemRepresentation, RTLD_LAZY);
            NSLog(@"SHIM preload %@: %s", f, h ? "ok" : dlerror());
        }
    }
}

// MARK: Network block (Info.plist SHIMBlockNetwork) — test builds must not phone home
// (crash reporters like Sentry, telemetry). Fails every URL-loading request.

@interface ShimBlockProtocol : NSURLProtocol
@end
@implementation ShimBlockProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)r {
    if ([r.URL.scheme isEqualToString:@"rpgm"] || [r.URL.scheme isEqualToString:@"file"]) return NO;
    NSLog(@"SHIM blocked %@", r.URL.host);
    return YES;
}
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)r { return r; }
- (void)startLoading {
    [self.client URLProtocol:self didFailWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil]];
}
- (void)stopLoading {}
@end

static IMP gProtocolClasses;
static BOOL gNetworkBlocked;
static NSArray *ShimProtocolClasses(NSURLSessionConfiguration *self, SEL _cmd) {
    NSArray *real = ((NSArray *(*)(id, SEL))gProtocolClasses)(self, _cmd);
    return [@[ShimBlockProtocol.class] arrayByAddingObjectsFromArray:real ?: @[]];
}

static void ShimInstallNetworkBlock(void) {
    if (gNetworkBlocked) return;
    gNetworkBlocked = YES;
    [NSURLProtocol registerClass:ShimBlockProtocol.class];
    Method m = class_getInstanceMethod(NSURLSessionConfiguration.class, @selector(protocolClasses));
    gProtocolClasses = method_setImplementation(m, (IMP)ShimProtocolClasses);
    NSLog(@"SHIM network blocked");
}

__attribute__((constructor)) static void ShimNetworkInit(void) {
    if (![NSBundle.mainBundle.infoDictionary[@"SHIMBlockNetwork"] boolValue]) return;
    ShimInstallNetworkBlock();
}

// MARK: Mac-only methods on real iOS objects (e.g. -[MTLDevice setShouldMaximizeConcurrentCompilation:])
// Unknown messages to these classes are forwarded to a sink that logs them once and returns 0.
// respondsToSelector: is unaffected, so a game's own availability checks stay truthful.

@interface ShimSink : NSProxy
@end
@implementation ShimSink
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    NSUInteger args = [[NSStringFromSelector(sel) componentsSeparatedByString:@":"] count] - 1;
    return [NSMethodSignature signatureWithObjCTypes:[@"Q@:" stringByPaddingToLength:3 + args withString:@"Q" startingAtIndex:0].UTF8String];
}
- (void)forwardInvocation:(NSInvocation *)inv {
    static NSMutableSet *seen;
    @synchronized (ShimSink.class) {
        if (!seen) seen = [NSMutableSet new];
        NSString *name = NSStringFromSelector(inv.selector);
        if (![seen containsObject:name]) { [seen addObject:name]; NSLog(@"SHIM absorbed Mac-only -%@", name); }
    }
    uint64_t zero = 0;
    [inv setReturnValue:&zero];
}
@end

static id ShimForwardToSink(id self, SEL _cmd, SEL sel) {
    static ShimSink *sink;
    if (!sink) sink = [ShimSink alloc];
    return sink;
}

static void ShimAbsorbMissing(Class c) {
    if (c) class_addMethod(c, @selector(forwardingTargetForSelector:), (IMP)ShimForwardToSink, "@@::");
}

// MARK: Metal default library lives in the Mac tree (Mac/Contents/Resources/default.metallib)

typedef __attribute__((ns_returns_retained)) id (*ShimNew0IMP)(id, SEL);
typedef __attribute__((ns_returns_retained)) id (*ShimNew1IMP)(id, SEL, id);
typedef __attribute__((ns_returns_retained)) id (*ShimNew1ErrIMP)(id, SEL, id, NSError **);
typedef __attribute__((ns_returns_retained)) id (*ShimNew2ErrIMP)(id, SEL, id, id, NSError **);

static id<MTLLibrary> ShimMacDefaultLibrary(id<MTLDevice> device) NS_RETURNS_RETAINED;
static id<MTLLibrary> ShimMacDefaultLibrary(id<MTLDevice> device) {
    NSString *path = [gMacRoot stringByAppendingPathComponent:@"Contents/Resources/default.metallib"];
    NSError *err = nil;
    id<MTLLibrary> lib = [device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&err];
    NSLog(@"SHIM Metal default library %@ -> %@ %@", path.lastPathComponent, lib ? @"loaded" : @"FAILED", err ?: @"");
    return lib;
}
static IMP gOrigDefaultLib, gOrigDefaultLibBundle;
static id ShimNewDefaultLibrary(id self, SEL _cmd) NS_RETURNS_RETAINED;
static id ShimNewDefaultLibrary(id self, SEL _cmd) {
    if (!gMacRoot && gOrigDefaultLib) return ((ShimNew0IMP)gOrigDefaultLib)(self, _cmd);
    return ShimMacDefaultLibrary(self);
}
static id ShimNewDefaultLibraryWithBundle(id self, SEL _cmd, NSBundle *bundle, NSError **error) NS_RETURNS_RETAINED;
static id ShimNewDefaultLibraryWithBundle(id self, SEL _cmd, NSBundle *bundle, NSError **error) {
    if (!gMacRoot && gOrigDefaultLibBundle) return ((ShimNew1ErrIMP)gOrigDefaultLibBundle)(self, _cmd, bundle, error);
    return ShimMacDefaultLibrary(self);
}

static IMP gNewFunction;
static id ShimNewFunctionWithName(id self, SEL _cmd, NSString *name) NS_RETURNS_RETAINED;
static id ShimNewFunctionWithName(id self, SEL _cmd, NSString *name) {
    id f = ((ShimNew1IMP)gNewFunction)(self, _cmd, name);
    if (!f) NSLog(@"SHIM Metal function not found: %@ in %@", name, [self label] ?: self);
    return f;
}

// Log Metal shader-library and function creation failures (Mac-built shaders on iOS).
static IMP gLibData, gLibURL, gFnConst, gFnDesc;
static id ShimRetryMacMetallibData(id device, NSData *bytes, NSError **errOut) NS_RETURNS_RETAINED;
static id ShimRetryMacMetallibData(id device, NSData *bytes, NSError **errOut) {
    if (bytes.length <= 8 || memcmp(bytes.bytes, "MTLB", 4) != 0 || !(((const uint8_t *)bytes.bytes)[5] & 0x80)) return nil;
    NSMutableData *ios = [bytes mutableCopy];
    ((uint8_t *)ios.mutableBytes)[5] &= 0x7f;
    dispatch_data_t d = dispatch_data_create(ios.bytes, ios.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *e2 = nil;
    id lib = ((ShimNew1ErrIMP)gLibData)(device, @selector(newLibraryWithData:error:), d, &e2);
    static int retried;
    if (!retried++) NSLog(@"SHIM Metal Mac metallib retried as iOS -> %@ %@", lib ? @"ok" : @"FAILED", e2 ?: @"");
    if (lib && errOut) *errOut = nil;
    return lib;
}
static id ShimLibData(id self, SEL _cmd, dispatch_data_t data, NSError **error) NS_RETURNS_RETAINED;
static id ShimLibData(id self, SEL _cmd, dispatch_data_t data, NSError **error) {
    NSError *e = nil;
    id lib = ((ShimNew1ErrIMP)gLibData)(self, _cmd, data, &e);
    // Older Mac metallibs (format v4, e.g. No Man's Sky) are refused on iOS while newer ones load.
    // Header byte 5 bit 0x80 marks macOS; retry once with it cleared.
    if (!lib) lib = ShimRetryMacMetallibData(self, (NSData *)data, &e);
    static int ok;
    static int failed;
    if (!lib) {
        NSLog(@"SHIM Metal newLibraryWithData (%zu bytes) FAILED: %@", dispatch_data_get_size(data), e);
        if (failed++ < 3) {  // keep a few for inspection: Documents/shimdump/lib<N>.bin
            NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/shimdump"];
            [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            [(NSData *)data writeToFile:[dir stringByAppendingFormat:@"/lib%d.bin", failed] atomically:NO];
        }
    }
    else if (!ok++) NSLog(@"SHIM Metal newLibraryWithData ok (first), functions: %@", [[lib functionNames] subarrayWithRange:NSMakeRange(0, MIN(3, [lib functionNames].count))]);
    if (error) *error = e;
    return lib;
}
static id ShimLibURL(id self, SEL _cmd, NSURL *url, NSError **error) NS_RETURNS_RETAINED;
static id ShimLibURL(id self, SEL _cmd, NSURL *url, NSError **error) {
    NSError *e = nil;
    id lib = ((ShimNew1ErrIMP)gLibURL)(self, _cmd, url, &e);
    if (!lib && url) lib = ShimRetryMacMetallibData(self, [NSData dataWithContentsOfURL:url], &e);
    NSLog(@"SHIM Metal newLibraryWithURL %@ -> %@ %@", url.lastPathComponent, lib ? @"ok" : @"FAILED", e ?: @"");
    if (error) *error = e;
    return lib;
}
static id ShimFnConst(id self, SEL _cmd, NSString *name, id values, NSError **error) NS_RETURNS_RETAINED;
static id ShimFnConst(id self, SEL _cmd, NSString *name, id values, NSError **error) {
    NSError *e = nil;
    id f = ((ShimNew2ErrIMP)gFnConst)(self, _cmd, name, values, &e);
    if (!f) NSLog(@"SHIM Metal newFunctionWithName:%@ constantValues FAILED: %@", name, e);
    if (error) *error = e;
    return f;
}
static id ShimFnDesc(id self, SEL _cmd, id desc, NSError **error) NS_RETURNS_RETAINED;
static id ShimFnDesc(id self, SEL _cmd, id desc, NSError **error) {
    NSError *e = nil;
    id f = ((ShimNew1ErrIMP)gFnDesc)(self, _cmd, desc, &e);
    if (!f) NSLog(@"SHIM Metal newFunctionWithDescriptor:%@ FAILED: %@", [desc name], e);
    if (error) *error = e;
    return f;
}

// Mac games pick shader sets by Mac GPU family; on iPadOS an Apple-silicon GPU reports only
// Apple/Common/Metal families. Same hardware (Apple7+ = M1/M2/A14+), so report Mac1/Mac2/Catalyst.
static IMP gSupportsFamily, gSupportsFeatureSet;
static BOOL gIsApple7GPU;

static BOOL ShimSupportsFamily(id self, SEL _cmd, MTLGPUFamily family) {
    NSInteger raw = (NSInteger)family;
    if (gIsApple7GPU && (raw == 2001 || raw == 2002 || raw == 4001 || raw == 4002)) return YES;
    return ((BOOL (*)(id, SEL, MTLGPUFamily))gSupportsFamily)(self, _cmd, family);
}

static BOOL ShimSupportsFeatureSet(id self, SEL _cmd, NSUInteger featureSet) {
    if (gIsApple7GPU && featureSet >= 10000 && featureSet <= 10005) return YES;
    return ((BOOL (*)(id, SEL, NSUInteger))gSupportsFeatureSet)(self, _cmd, featureSet);
}

static void ShimBufDidModifyRange(id self, SEL _cmd, NSRange range) {
    (void)range;
    static int logged;
    if (!logged++) NSLog(@"SHIM Metal absorbed managed buffer didModifyRange:");
}

static void ShimBlitSyncResource(id self, SEL _cmd, id resource) {
    (void)resource;
    static int logged;
    if (!logged++) NSLog(@"SHIM Metal absorbed managed blit synchronizeResource:");
}

static void ShimBlitSyncTexture(id self, SEL _cmd, id texture, NSUInteger slice, NSUInteger level) {
    (void)texture; (void)slice; (void)level;
    static int logged;
    if (!logged++) NSLog(@"SHIM Metal absorbed managed blit synchronizeTexture:slice:level:");
}

static IMP gLibFile, gLibSource, gC4Lib;
static id ShimLibFile(id self, SEL _cmd, NSString *path, NSError **error) NS_RETURNS_RETAINED;
static id ShimLibFile(id self, SEL _cmd, NSString *path, NSError **error) {
    NSError *e = nil;
    id lib = ((ShimNew1ErrIMP)gLibFile)(self, _cmd, path, &e);
    if (!lib && path) lib = ShimRetryMacMetallibData(self, [NSData dataWithContentsOfFile:path], &e);
    NSLog(@"SHIM Metal newLibraryWithFile %@ -> %@ %@", path, lib ? @"ok" : @"FAILED", e ?: @"");
    if (error) *error = e;
    return lib;
}
static id ShimLibSource(id self, SEL _cmd, NSString *src, id opts, NSError **error) NS_RETURNS_RETAINED;
static id ShimLibSource(id self, SEL _cmd, NSString *src, id opts, NSError **error) {
    NSError *e = nil;
    id lib = ((ShimNew2ErrIMP)gLibSource)(self, _cmd, src, opts, &e);
    NSLog(@"SHIM Metal newLibraryWithSource (%lu chars) -> %@ %@", (unsigned long)src.length, lib ? @"ok" : @"FAILED", e ?: @"");
    if (error) *error = e;
    return lib;
}
static id ShimC4Lib(id self, SEL _cmd, id desc, NSError **error) NS_RETURNS_RETAINED;
static id ShimC4Lib(id self, SEL _cmd, id desc, NSError **error) {
    NSError *e = nil;
    id lib = ((ShimNew1ErrIMP)gC4Lib)(self, _cmd, desc, &e);
    NSLog(@"SHIM Metal MTL4Compiler newLibraryWithDescriptor %@ -> %@ %@", [desc name], lib ? @"ok" : @"FAILED", e ?: @"");
    if (error) *error = e;
    return lib;
}

// MTLStorageModeManaged (macOS-only, value 1) is invalid on iOS; on Apple silicon it behaves
// like Shared, so convert it wherever resources are described.
static const NSUInteger kManagedOption = 1 << MTLResourceStorageModeShift;  // MTLResourceStorageModeManaged
static NSUInteger ShimFixOptions(NSUInteger options, const char *where) {
    if ((options & MTLResourceStorageModeMask) != kManagedOption) return options;
    static int n;
    if (!n++) NSLog(@"SHIM Metal managed storage -> shared (first at %s)", where);
    return (options & ~MTLResourceStorageModeMask) | MTLResourceStorageModeShared;
}
static IMP gBufLen, gBufBytes, gBufNoCopy, gTexSetMode, gTexSetOpts, gHeapSetMode, gHeapSetOpts;
static IMP gTexSetSampleCount, gTexSetPixelFmt, gRPDSetSampleCount, gRPDSetRasterSampleCount;
static IMP gSupportsSampleCount;

static inline BOOL ShimRealSupportsSampleCount(id<MTLDevice> dev, NSUInteger sc) {
    if (!dev) return NO;
    if (gSupportsSampleCount) {
        return ((BOOL (*)(id, SEL, NSUInteger))gSupportsSampleCount)(dev, @selector(supportsTextureSampleCount:), sc);
    }
    return [dev supportsTextureSampleCount:sc];
}

static NSUInteger ShimMaxDeviceSampleCount(id<MTLDevice> dev) {
    static NSUInteger cachedMax = 0;
    if (cachedMax > 0) return cachedMax;
    id<MTLDevice> d = dev ?: MTLCreateSystemDefaultDevice();
    NSUInteger best = 1;
    if (d) {
        const NSUInteger candidates[] = {8, 4, 2, 1};
        for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
            if (ShimRealSupportsSampleCount(d, candidates[i])) {
                best = candidates[i];
                break;
            }
        }
        cachedMax = best;
    }
    return best;
}

static BOOL ShimSupportsTextureSampleCount(id self, SEL _cmd, NSUInteger sc) {
    (void)_cmd;
    if (ShimRealSupportsSampleCount((id<MTLDevice>)self, sc)) return YES;
    // macOS games (e.g. Unity QualitySettings.antiAliasing = 8) query supportsTextureSampleCount:8
    // to populate format MSAA capability tables (including R8_UInt stencil). Advertise 8x when the
    // iOS GPU supports 4x; descriptor/PSO hooks transparently clamp sampleCount 8 -> 4.
    if (sc == 8 && ShimMaxDeviceSampleCount((id<MTLDevice>)self) >= 4) {
        return YES;
    }
    return NO;
}

static inline NSUInteger ShimClampSampleCount(id<MTLDevice> dev, NSUInteger sc, const char *where) {
    if (sc <= 1) return sc;
    NSUInteger maxSC = ShimMaxDeviceSampleCount(dev);
    if (sc > maxSC) {
        static int logged = 0;
        if (logged < 6) {
            logged++;
            NSLog(@"SHIM Metal clamped MSAA sampleCount %lu -> %lu (%s)",
                  (unsigned long)sc, (unsigned long)maxSC, where);
        }
        return maxSC;
    }
    if (dev && !ShimRealSupportsSampleCount(dev, sc)) {
        return (maxSC >= 2) ? MIN(sc, maxSC) : 1;
    }
    return sc;
}

static inline BOOL ShimIsDepthOrStencilFormat(MTLPixelFormat fmt) {
    NSUInteger f = (NSUInteger)fmt;
    return f == 250 || f == 252 || f == 253 || f == 255 || f == 260 || f == 261;
}

static void ShimTexSetSampleCountHook(id self, SEL _cmd, NSUInteger sc) {
    sc = ShimClampSampleCount(nil, sc, "MTLTextureDescriptor.setSampleCount");
    if (gTexSetSampleCount) ((void (*)(id, SEL, NSUInteger))gTexSetSampleCount)(self, _cmd, sc);
    if (sc > 1) {
        MTLTextureDescriptor *td = (MTLTextureDescriptor *)self;
        if (td.storageMode != MTLStorageModePrivate && gTexSetMode) {
            ((void (*)(id, SEL, NSUInteger))gTexSetMode)(self, @selector(setStorageMode:), MTLStorageModePrivate);
        }
    }
}
static void ShimTexSetPixelFormatHook(id self, SEL _cmd, MTLPixelFormat fmt) {
    if ((NSUInteger)fmt == 255) fmt = MTLPixelFormatDepth32Float_Stencil8;
    if (gTexSetPixelFmt) ((void (*)(id, SEL, MTLPixelFormat))gTexSetPixelFmt)(self, _cmd, fmt);
    if (ShimIsDepthOrStencilFormat(fmt)) {
        MTLTextureDescriptor *td = (MTLTextureDescriptor *)self;
        NSUInteger sm = (NSUInteger)td.storageMode;
#if TARGET_OS_SIMULATOR
        if (sm != MTLStorageModePrivate && gTexSetMode) {
            ((void (*)(id, SEL, NSUInteger))gTexSetMode)(self, @selector(setStorageMode:), MTLStorageModePrivate);
        }
#else
        if ((sm == 1 || sm == MTLStorageModeShared) && gTexSetMode) {
            ((void (*)(id, SEL, NSUInteger))gTexSetMode)(self, @selector(setStorageMode:), MTLStorageModePrivate);
        }
#endif
    }
}
static void ShimRPDSetSampleCountHook(id self, SEL _cmd, NSUInteger sc) {
    sc = ShimClampSampleCount(nil, sc, "MTLRenderPipelineDescriptor.setSampleCount");
    if (gRPDSetSampleCount) ((void (*)(id, SEL, NSUInteger))gRPDSetSampleCount)(self, _cmd, sc);
}
static void ShimRPDSetRasterSampleCountHook(id self, SEL _cmd, NSUInteger sc) {
    sc = ShimClampSampleCount(nil, sc, "MTLRenderPipelineDescriptor.setRasterSampleCount");
    if (gRPDSetRasterSampleCount) ((void (*)(id, SEL, NSUInteger))gRPDSetRasterSampleCount)(self, _cmd, sc);
}

static MTLTextureDescriptor *ShimSanitizeTextureDescCopy(id<MTLDevice> dev,
                                                         MTLTextureDescriptor *desc,
                                                         const char *where) NS_RETURNS_RETAINED;
static MTLTextureDescriptor *ShimSanitizeTextureDescCopy(id<MTLDevice> dev,
                                                         MTLTextureDescriptor *desc,
                                                         const char *where) {
    if (!desc) return nil;
    MTLTextureDescriptor *out = [desc copy];
    if ((NSUInteger)out.pixelFormat == 255) { // MTLPixelFormatDepth24Unorm_Stencil8 (macOS-only)
        out.pixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    }
    if (out.sampleCount > 1) {
        NSUInteger clamped = ShimClampSampleCount(dev, out.sampleCount, where);
        if (clamped != out.sampleCount) out.sampleCount = clamped;
    }
    if (out.sampleCount > 1 && out.textureType == MTLTextureType2D) {
        out.textureType = MTLTextureType2DMultisample;
    } else if (out.sampleCount <= 1 && out.textureType == MTLTextureType2DMultisample) {
        out.sampleCount = 2;
    }
    BOOL isMSAA = (out.sampleCount > 1 ||
                   out.textureType == MTLTextureType2DMultisample ||
                   (NSUInteger)out.textureType == 8);
    if (isMSAA && out.mipmapLevelCount > 1) {
        out.mipmapLevelCount = 1;
    }
    BOOL isDepthStencil = ShimIsDepthOrStencilFormat(out.pixelFormat);
    NSUInteger sm = (NSUInteger)out.storageMode;
#if TARGET_OS_SIMULATOR
    if (isMSAA || isDepthStencil || sm == MTLStorageModeMemoryless) {
        out.storageMode = MTLStorageModePrivate;
    } else if (sm == 1) {
        ShimFixOptions(kManagedOption, where);
        out.storageMode = MTLStorageModeShared;
    }
#else
    if (isMSAA || isDepthStencil) {
        if (sm == 1 || sm == MTLStorageModeShared ||
            (sm == MTLStorageModeMemoryless && (isMSAA || (out.usage & MTLTextureUsageShaderRead) != 0))) {
            out.storageMode = MTLStorageModePrivate;
        }
    } else if (sm == 1) {
        ShimFixOptions(kManagedOption, where);
        out.storageMode = MTLStorageModeShared;
    }
#endif
    return out;
}

#if TARGET_OS_SIMULATOR
static atomic_uint_fast64_t gSimDevBufCount, gSimDevBufBytes;
#endif
static void *ShimBufLen(id self, SEL _cmd, NSUInteger len, NSUInteger opts) {
#if TARGET_OS_SIMULATOR
    atomic_fetch_add_explicit(&gSimDevBufCount, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&gSimDevBufBytes, (uint64_t)len, memory_order_relaxed);
#endif
    return ((void *(*)(id, SEL, NSUInteger, NSUInteger))gBufLen)(self, _cmd, len, ShimFixOptions(opts, "newBufferWithLength"));
}
static void *ShimBufBytes(id self, SEL _cmd, const void *p, NSUInteger len, NSUInteger opts) {
#if TARGET_OS_SIMULATOR
    atomic_fetch_add_explicit(&gSimDevBufCount, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&gSimDevBufBytes, (uint64_t)len, memory_order_relaxed);
#endif
    return ((void *(*)(id, SEL, const void *, NSUInteger, NSUInteger))gBufBytes)(self, _cmd, p, len, ShimFixOptions(opts, "newBufferWithBytes"));
}
static void *ShimBufNoCopy(id self, SEL _cmd, void *p, NSUInteger len, NSUInteger opts, id dealloc) {
    return ((void *(*)(id, SEL, void *, NSUInteger, NSUInteger, id))gBufNoCopy)(self, _cmd, p, len, ShimFixOptions(opts, "newBufferWithBytesNoCopy"), dealloc);
}
static void ShimTexSetMode(id self, SEL _cmd, NSUInteger mode) {
    if (mode == 1) {
        MTLTextureDescriptor *td = (MTLTextureDescriptor *)self;
        BOOL mustBePrivate = (td.sampleCount > 1 ||
                              td.textureType == MTLTextureType2DMultisample ||
                              (NSUInteger)td.textureType == 8 ||
                              ShimIsDepthOrStencilFormat(td.pixelFormat));
        ShimFixOptions(kManagedOption, "texture storageMode");
        mode = mustBePrivate ? MTLStorageModePrivate : MTLStorageModeShared;
    }
    if (gTexSetMode) ((void (*)(id, SEL, NSUInteger))gTexSetMode)(self, _cmd, mode);
}
static void ShimTexSetOpts(id self, SEL _cmd, NSUInteger opts) {
    if ((opts & MTLResourceStorageModeMask) == kManagedOption) {
        MTLTextureDescriptor *td = (MTLTextureDescriptor *)self;
        BOOL mustBePrivate = (td.sampleCount > 1 ||
                              td.textureType == MTLTextureType2DMultisample ||
                              (NSUInteger)td.textureType == 8 ||
                              ShimIsDepthOrStencilFormat(td.pixelFormat));
        ShimFixOptions(kManagedOption, "texture resourceOptions");
        opts = (opts & ~MTLResourceStorageModeMask) |
               (mustBePrivate ? MTLResourceStorageModePrivate : MTLResourceStorageModeShared);
    }
    if (gTexSetOpts) ((void (*)(id, SEL, NSUInteger))gTexSetOpts)(self, _cmd, opts);
}
static void ShimHeapSetMode(id self, SEL _cmd, NSUInteger mode) {
    if (mode == 1) { ShimFixOptions(kManagedOption, "heap storageMode"); mode = MTLStorageModeShared; }
    if (gHeapSetMode) ((void (*)(id, SEL, NSUInteger))gHeapSetMode)(self, _cmd, mode);
}
static void ShimHeapSetOpts(id self, SEL _cmd, NSUInteger opts) {
    if (gHeapSetOpts) ((void (*)(id, SEL, NSUInteger))gHeapSetOpts)(self, _cmd, ShimFixOptions(opts, "heap resourceOptions"));
}
#if !TARGET_OS_SIMULATOR
static IMP gDevNewTexDesc, gDevNewHeapDesc, gDevHeapTexSizeAlign, gDevRealHeapNewTex, gDevRealHeapNewTexOff;
static void *ShimDevNewTexWithDesc(id self, SEL _cmd, MTLTextureDescriptor *desc) {
    void *tex = NULL;
    @autoreleasepool {
        MTLTextureDescriptor *useDesc = ShimSanitizeTextureDescCopy((id<MTLDevice>)self, desc, "newTextureWithDescriptor");
        tex = ((void *(*)(id, SEL, id))gDevNewTexDesc)(self, _cmd, useDesc);
        if (!tex && useDesc) {
            static int nilLogged = 0;
            if (nilLogged < 8) {
                nilLogged++;
                NSLog(@"SHIM Metal newTextureWithDescriptor returned nil (type=%lu fmt=%lu %lux%lu sc=%lu mode=%lu usage=0x%lx)",
                      (unsigned long)useDesc.textureType, (unsigned long)useDesc.pixelFormat,
                      (unsigned long)useDesc.width, (unsigned long)useDesc.height,
                      (unsigned long)useDesc.sampleCount, (unsigned long)useDesc.storageMode,
                      (unsigned long)useDesc.usage);
            }
        }
        useDesc = nil;
    }
    return tex;
}
static MTLSizeAndAlign ShimDevHeapTexSizeAlign(id self, SEL _cmd, MTLTextureDescriptor *desc) {
    MTLSizeAndAlign sa = {0, 0};
    @autoreleasepool {
        MTLTextureDescriptor *useDesc = ShimSanitizeTextureDescCopy((id<MTLDevice>)self, desc, "heapTextureSizeAndAlign");
        sa = ((MTLSizeAndAlign (*)(id, SEL, id))gDevHeapTexSizeAlign)(self, _cmd, useDesc);
        useDesc = nil;
    }
    return sa;
}
static id ShimDevRealHeapNewTex(id self, SEL _cmd, MTLTextureDescriptor *desc) NS_RETURNS_RETAINED;
static id ShimDevRealHeapNewTex(id self, SEL _cmd, MTLTextureDescriptor *desc) {
    id tex = nil;
    @autoreleasepool {
        id<MTLHeap> heap = (id<MTLHeap>)self;
        MTLTextureDescriptor *useDesc = ShimSanitizeTextureDescCopy(heap.device, desc, "MTLHeap.newTexture");
        if (useDesc && useDesc.storageMode != heap.storageMode) {
            tex = [heap.device newTextureWithDescriptor:useDesc];
        } else {
            tex = ((id (*)(id, SEL, id))gDevRealHeapNewTex)(self, _cmd, useDesc);
            if (!tex && useDesc) {
                tex = [heap.device newTextureWithDescriptor:useDesc];
            }
        }
        useDesc = nil;
    }
    return tex;
}
static id ShimDevRealHeapNewTexOff(id self, SEL _cmd, MTLTextureDescriptor *desc, NSUInteger off) NS_RETURNS_RETAINED;
static id ShimDevRealHeapNewTexOff(id self, SEL _cmd, MTLTextureDescriptor *desc, NSUInteger off) {
    id tex = nil;
    @autoreleasepool {
        id<MTLHeap> heap = (id<MTLHeap>)self;
        MTLTextureDescriptor *useDesc = ShimSanitizeTextureDescCopy(heap.device, desc, "MTLHeap.newTextureOffset");
        if (useDesc && useDesc.storageMode != heap.storageMode) {
            tex = [heap.device newTextureWithDescriptor:useDesc];
        } else {
            tex = ((id (*)(id, SEL, id, NSUInteger))gDevRealHeapNewTexOff)(self, _cmd, useDesc, off);
            if (!tex && useDesc) {
                tex = [heap.device newTextureWithDescriptor:useDesc];
            }
        }
        useDesc = nil;
    }
    return tex;
}
static void *ShimDevNewHeapWithDesc(id self, SEL _cmd, MTLHeapDescriptor *desc) {
    if (desc && (NSUInteger)desc.storageMode == 1) {
        ShimFixOptions(kManagedOption, "newHeapWithDescriptor");
        desc.storageMode = MTLStorageModeShared;
    }
    return ((void *(*)(id, SEL, id))gDevNewHeapDesc)(self, _cmd, desc);
}
#endif
#if TARGET_OS_SIMULATOR
#import "bc_decode_sim.h"
static IMP gSimTexSetType, gSimTexSetArrayLen, gSimTexViewSlices, gSimTexViewFmt, gSimNewHeap;
static IMP gSimNewTexDesc, gSimHeapTexSizeAlign, gSimRealHeapNewTex, gSimRealHeapNewTexOff;
static IMP gSimBlitCopyBufToTex, gSimBlitCopyBufToTexOpts, gSimTexReplaceSlice, gSimTexReplace;
static char kShimSimOrigBCPixelFmtKey;

static inline BOOL ShimSimIsBCFormat(MTLPixelFormat fmt) {
    NSUInteger f = (NSUInteger)fmt;
    return (f >= 130 && f <= 135) || (f >= 140 && f <= 143) || (f >= 150 && f <= 153);
}

static inline MTLPixelFormat ShimSimMappedFormatForBC(MTLPixelFormat fmt) {
    switch ((NSUInteger)fmt) {
        case 131: case 133: case 135: case 153: return MTLPixelFormatRGBA8Unorm_sRGB;
        case 140: return MTLPixelFormatR8Unorm;
        case 141: return MTLPixelFormatR8Snorm;
        case 142: return MTLPixelFormatRG8Unorm;
        case 143: return MTLPixelFormatRG8Snorm;
        case 150: case 151: return MTLPixelFormatRGBA16Float;
        default: return MTLPixelFormatRGBA8Unorm;
    }
}

static inline NSUInteger ShimSimMappedBPPForBC(MTLPixelFormat fmt) {
    switch ((NSUInteger)fmt) {
        case 140: case 141: return 1;
        case 142: case 143: return 2;
        case 150: case 151: return 8;
        default: return 4;
    }
}

static inline int ShimSimBCShiftForDesc(MTLTextureDescriptor *desc) {
    if (!desc || desc.textureType != MTLTextureType2D) return 0;
    if (desc.width >= 2048 && desc.height >= 2048) return 2;
    if (desc.width >= 512 && desc.height >= 512) return 1;
    return 0;
}

static inline void ShimSimTagBCInfo(id tex, MTLPixelFormat origFmt, int shift) {
    if (tex && ShimSimIsBCFormat(origFmt)) {
        NSUInteger packed = ((NSUInteger)origFmt & 0xFFFFu) | (((NSUInteger)MAX(0, shift) & 0xFu) << 16);
        objc_setAssociatedObject(tex, &kShimSimOrigBCPixelFmtKey, @(packed), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static inline MTLPixelFormat ShimSimGetBCInfo(id tex, int *outShift) {
    if (!tex) { if (outShift) *outShift = 0; return MTLPixelFormatInvalid; }
    NSNumber *n = (NSNumber *)objc_getAssociatedObject(tex, &kShimSimOrigBCPixelFmtKey);
    if (!n) { if (outShift) *outShift = 0; return MTLPixelFormatInvalid; }
    NSUInteger packed = n.unsignedIntegerValue;
    if (outShift) *outShift = (int)((packed >> 16) & 0xFu);
    return (MTLPixelFormat)(packed & 0xFFFFu);
}

static inline MTLPixelFormat ShimSimGetBCFormat(id tex) {
    return ShimSimGetBCInfo(tex, NULL);
}

static inline NSUInteger ShimSimMaxMipLevels(NSUInteger w, NSUInteger h) {
    NSUInteger m = MAX(1ULL, MAX(w, h));
    NSUInteger levels = 1;
    while (m > 1) { m >>= 1; levels++; }
    return levels;
}

static MTLTextureDescriptor *ShimSimRewriteBCDesc(MTLTextureDescriptor *desc, MTLPixelFormat *outOrig, int *outShift) NS_RETURNS_RETAINED;
static MTLTextureDescriptor *ShimSimRewriteBCDesc(MTLTextureDescriptor *desc, MTLPixelFormat *outOrig, int *outShift) {
    if (desc && ShimSimIsBCFormat(desc.pixelFormat)) {
        int shift = ShimSimBCShiftForDesc(desc);
        if (outOrig) *outOrig = desc.pixelFormat;
        if (outShift) *outShift = shift;
        MTLTextureDescriptor *alt = [desc copy];
        alt.pixelFormat = ShimSimMappedFormatForBC(desc.pixelFormat);
        if (shift > 0) {
            alt.width = MAX(1ULL, desc.width >> shift);
            alt.height = MAX(1ULL, desc.height >> shift);
            NSUInteger maxMips = ShimSimMaxMipLevels(alt.width, alt.height);
            if (alt.mipmapLevelCount > maxMips) alt.mipmapLevelCount = maxMips;
        }
        static int logged;
        if (!logged++) {
            NSLog(@"SHIM Metal Sim: mapping BC pixelFormat %lu -> %lu (CPU decode bridge + downscale shift=%d active)",
                  (unsigned long)desc.pixelFormat, (unsigned long)alt.pixelFormat, shift);
        }
        return alt;
    }
    if (outOrig) *outOrig = MTLPixelFormatInvalid;
    if (outShift) *outShift = 0;
    return desc ? [desc copy] : nil;
}

static atomic_uint_fast64_t gSimBCBlitCount, gSimBCBlitBytes;
static atomic_uint_fast64_t gSimBCTexCount, gSimBCTexBytes;
static atomic_uint_fast64_t gSimNonBCTexCount, gSimNonBCTexBytes;
static atomic_uint_fast64_t gSimFallbackBufCount, gSimFallbackBufBytes;
static atomic_uint_fast64_t gSimRealHeapCount, gSimRealHeapBytes;
static atomic_uint_fast64_t gSimFallbackHeapCount, gSimFallbackHeapBytes;

static inline uint64_t ShimSimEstimateTexBytes(MTLTextureDescriptor *desc, MTLPixelFormat origBCFmt) {
    if (!desc) return 0;
    NSUInteger w = MAX(1ULL, desc.width);
    NSUInteger h = MAX(1ULL, desc.height);
    NSUInteger d = MAX(1ULL, desc.depth) * MAX(1ULL, desc.arrayLength);
    if (desc.textureType == MTLTextureTypeCube || desc.textureType == MTLTextureTypeCubeArray) d *= 6;
    NSUInteger bpp = ShimSimIsBCFormat(origBCFmt) ? ShimSimMappedBPPForBC(origBCFmt) : 4;
    uint64_t base = (uint64_t)w * (uint64_t)h * (uint64_t)d * (uint64_t)bpp;
    return (desc.mipmapLevelCount > 1) ? (base * 4ULL) / 3ULL : base;
}

static inline void ShimSimRecordTex(id tex, MTLTextureDescriptor *desc, MTLPixelFormat origBCFmt) {
    if (!tex || !desc) return;
    uint64_t est = ShimSimEstimateTexBytes(desc, origBCFmt);
    if (ShimSimIsBCFormat(origBCFmt)) {
        atomic_fetch_add_explicit(&gSimBCTexCount, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&gSimBCTexBytes, est, memory_order_relaxed);
    } else {
        atomic_fetch_add_explicit(&gSimNonBCTexCount, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&gSimNonBCTexBytes, est, memory_order_relaxed);
    }
}

__attribute__((visibility("default")))
void ShimSimDumpAllocStats(const char *tag) {
    NSLog(@"SHIM Metal Sim ALLOC[%s] bcTex=%llu(%.1fMB) nonBcTex=%llu(%.1fMB) bcBlit=%llu(%.1fMB) devBuf=%llu(%.1fMB) fbBuf=%llu(%.1fMB) realHeap=%llu(%.1fMB) fbHeap=%llu(%.1fMB)",
          tag ?: "?",
          atomic_load_explicit(&gSimBCTexCount, memory_order_relaxed),
          (double)atomic_load_explicit(&gSimBCTexBytes, memory_order_relaxed) / 1048576.0,
          atomic_load_explicit(&gSimNonBCTexCount, memory_order_relaxed),
          (double)atomic_load_explicit(&gSimNonBCTexBytes, memory_order_relaxed) / 1048576.0,
          atomic_load_explicit(&gSimBCBlitCount, memory_order_relaxed),
          (double)atomic_load_explicit(&gSimBCBlitBytes, memory_order_relaxed) / 1048576.0,
          atomic_load_explicit(&gSimDevBufCount, memory_order_relaxed),
          (double)atomic_load_explicit(&gSimDevBufBytes, memory_order_relaxed) / 1048576.0,
          atomic_load_explicit(&gSimFallbackBufCount, memory_order_relaxed),
          (double)atomic_load_explicit(&gSimFallbackBufBytes, memory_order_relaxed) / 1048576.0,
          atomic_load_explicit(&gSimRealHeapCount, memory_order_relaxed),
          (double)atomic_load_explicit(&gSimRealHeapBytes, memory_order_relaxed) / 1048576.0,
          atomic_load_explicit(&gSimFallbackHeapCount, memory_order_relaxed),
          (double)atomic_load_explicit(&gSimFallbackHeapBytes, memory_order_relaxed) / 1048576.0);
}

static void ShimSimLogBCCountersIfDue(void) {
    static _Atomic CFAbsoluteTime lastLog = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    CFAbsoluteTime prev = atomic_load_explicit(&lastLog, memory_order_relaxed);
    if (now - prev >= 5.0 && atomic_compare_exchange_strong(&lastLog, &prev, now)) {
        uint64_t cnt = atomic_load_explicit(&gSimBCBlitCount, memory_order_relaxed);
        uint64_t bytes = atomic_load_explicit(&gSimBCBlitBytes, memory_order_relaxed);
        if (cnt > 0) {
            NSLog(@"SHIM Metal Sim BC stats: blits=%llu decoded=%.1f MB", cnt, (double)bytes / (1024.0 * 1024.0));
        }
    }
}

static id ShimSimNewTexWithDesc(id self, SEL _cmd, MTLTextureDescriptor *desc) NS_RETURNS_RETAINED;
static id ShimSimNewTexWithDesc(id self, SEL _cmd, MTLTextureDescriptor *desc) {
    id tex = nil;
    @autoreleasepool {
        MTLPixelFormat orig = MTLPixelFormatInvalid;
        int shift = 0;
        MTLTextureDescriptor *bcDesc = ShimSimRewriteBCDesc(desc, &orig, &shift);
        MTLTextureDescriptor *useDesc = ShimSanitizeTextureDescCopy((id<MTLDevice>)self, bcDesc, "Sim.newTextureWithDescriptor");
        tex = ((id (*)(id, SEL, id))gSimNewTexDesc)(self, _cmd, useDesc);
        ShimSimTagBCInfo(tex, orig, shift);
        ShimSimRecordTex(tex, useDesc, orig);
        bcDesc = nil;
        useDesc = nil;
    }
    return tex;
}

static MTLSizeAndAlign ShimSimHeapTexSizeAlign(id self, SEL _cmd, MTLTextureDescriptor *desc) {
    MTLSizeAndAlign sa = {0, 0};
    @autoreleasepool {
        MTLTextureDescriptor *bcDesc = ShimSimRewriteBCDesc(desc, NULL, NULL);
        MTLTextureDescriptor *useDesc = ShimSanitizeTextureDescCopy((id<MTLDevice>)self, bcDesc, "Sim.heapTextureSizeAndAlign");
        sa = ((MTLSizeAndAlign (*)(id, SEL, id))gSimHeapTexSizeAlign)(self, _cmd, useDesc);
        bcDesc = nil;
        useDesc = nil;
    }
    return sa;
}

static id ShimSimRealHeapNewTex(id self, SEL _cmd, MTLTextureDescriptor *desc) NS_RETURNS_RETAINED;
static id ShimSimRealHeapNewTex(id self, SEL _cmd, MTLTextureDescriptor *desc) {
    id tex = nil;
    @autoreleasepool {
        id<MTLHeap> heap = (id<MTLHeap>)self;
        MTLPixelFormat orig = MTLPixelFormatInvalid;
        int shift = 0;
        MTLTextureDescriptor *bcDesc = ShimSimRewriteBCDesc(desc, &orig, &shift);
        MTLTextureDescriptor *useDesc = ShimSanitizeTextureDescCopy(heap.device, bcDesc, "Sim.MTLHeap.newTexture");
        if (useDesc && useDesc.storageMode != heap.storageMode) {
            tex = [heap.device newTextureWithDescriptor:desc];
        } else {
            tex = ((id (*)(id, SEL, id))gSimRealHeapNewTex)(self, _cmd, useDesc);
            if (!tex && (ShimSimIsBCFormat(orig) || useDesc != nil)) {
                tex = [heap.device newTextureWithDescriptor:desc];
            } else {
                ShimSimRecordTex(tex, useDesc, orig);
            }
        }
        ShimSimTagBCInfo(tex, orig, shift);
        bcDesc = nil;
        useDesc = nil;
    }
    return tex;
}

static id ShimSimRealHeapNewTexOff(id self, SEL _cmd, MTLTextureDescriptor *desc, NSUInteger off) NS_RETURNS_RETAINED;
static id ShimSimRealHeapNewTexOff(id self, SEL _cmd, MTLTextureDescriptor *desc, NSUInteger off) {
    id tex = nil;
    @autoreleasepool {
        id<MTLHeap> heap = (id<MTLHeap>)self;
        MTLPixelFormat orig = MTLPixelFormatInvalid;
        int shift = 0;
        MTLTextureDescriptor *bcDesc = ShimSimRewriteBCDesc(desc, &orig, &shift);
        MTLTextureDescriptor *useDesc = ShimSanitizeTextureDescCopy(heap.device, bcDesc, "Sim.MTLHeap.newTextureOffset");
        if (useDesc && useDesc.storageMode != heap.storageMode) {
            tex = [heap.device newTextureWithDescriptor:desc];
        } else {
            tex = ((id (*)(id, SEL, id, NSUInteger))gSimRealHeapNewTexOff)(self, _cmd, useDesc, off);
            if (!tex && (ShimSimIsBCFormat(orig) || useDesc != nil)) {
                tex = [heap.device newTextureWithDescriptor:desc];
            } else {
                ShimSimRecordTex(tex, useDesc, orig);
            }
        }
        ShimSimTagBCInfo(tex, orig, shift);
        bcDesc = nil;
        useDesc = nil;
    }
    return tex;
}

static id ShimSimTexNewViewFmt(id self, SEL _cmd, MTLPixelFormat fmt) NS_RETURNS_RETAINED;
static id ShimSimTexNewViewFmt(id self, SEL _cmd, MTLPixelFormat fmt) {
    id view = nil;
    @autoreleasepool {
        int shift = 0;
        MTLPixelFormat parentBC = ShimSimGetBCInfo(self, &shift);
        MTLPixelFormat orig = ShimSimIsBCFormat(fmt) ? fmt : parentBC;
        MTLPixelFormat useFmt = ShimSimIsBCFormat(fmt) ? ShimSimMappedFormatForBC(fmt) : fmt;
        view = ((id (*)(id, SEL, MTLPixelFormat))gSimTexViewFmt)(self, _cmd, useFmt);
        ShimSimTagBCInfo(view, orig, shift);
    }
    return view;
}

static id<MTLBuffer> ShimSimDecodeBCToSharedBuffer(id<MTLTexture> tex,
                                                   MTLPixelFormat bcFmt,
                                                   int shift,
                                                   const uint8_t *srcBytes,
                                                   NSUInteger srcBytesPerRow,
                                                   NSUInteger srcBytesPerImage,
                                                   MTLSize srcSize,
                                                   NSUInteger dstW,
                                                   NSUInteger dstH,
                                                   NSUInteger *outDstRowBytes,
                                                   NSUInteger *outDstImageBytes) NS_RETURNS_RETAINED;
static id<MTLBuffer> ShimSimDecodeBCToSharedBuffer(id<MTLTexture> tex,
                                                   MTLPixelFormat bcFmt,
                                                   int shift,
                                                   const uint8_t *srcBytes,
                                                   NSUInteger srcBytesPerRow,
                                                   NSUInteger srcBytesPerImage,
                                                   MTLSize srcSize,
                                                   NSUInteger dstW,
                                                   NSUInteger dstH,
                                                   NSUInteger *outDstRowBytes,
                                                   NSUInteger *outDstImageBytes) {
    NSUInteger bpp = ShimSimMappedBPPForBC(bcFmt);
    NSUInteger w = MAX(1ULL, srcSize.width);
    NSUInteger h = MAX(1ULL, srcSize.height);
    NSUInteger d = MAX(1ULL, srcSize.depth);
    NSUInteger outW = MAX(1ULL, dstW);
    NSUInteger outH = MAX(1ULL, dstH);
    NSUInteger dstRow = outW * bpp;
    NSUInteger dstImg = dstRow * outH;
    NSUInteger totalBytes = dstImg * d;
    if (srcBytesPerRow == 0) {
        NSUInteger blkBytes = (bcFmt == 130 || bcFmt == 131 || bcFmt == 140 || bcFmt == 141) ? 8 : 16;
        srcBytesPerRow = ((w + 3) >> 2) * blkBytes;
    }
    if (srcBytesPerImage == 0) {
        srcBytesPerImage = ((h + 3) >> 2) * srcBytesPerRow;
    }
    atomic_fetch_add_explicit(&gSimBCBlitCount, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&gSimBCBlitBytes, (uint64_t)totalBytes, memory_order_relaxed);
    ShimSimLogBCCountersIfDue();
    id<MTLBuffer> tmp = [tex.device newBufferWithLength:totalBytes options:MTLResourceStorageModeShared];
    uint8_t *dst = (uint8_t *)tmp.contents;
    if (dst && srcBytes) {
        for (NSUInteger z = 0; z < d; z++) {
            shim_sim_decode_bc_slice_scaled((int)bcFmt,
                                            srcBytes + z * srcBytesPerImage,
                                            srcBytesPerRow,
                                            w, h,
                                            dst + z * dstImg,
                                            dstRow,
                                            outW, outH,
                                            shift);
        }
    } else if (dst) {
        memset(dst, 0, totalBytes);
    }
    *outDstRowBytes = dstRow;
    *outDstImageBytes = dstImg;
    return tmp;
}

static BOOL ShimSimComputeScaledBlitRect(id<MTLTexture> dstTex, NSUInteger dstLevel,
                                         MTLSize srcSize, MTLOrigin dstOrigin, int shift,
                                         MTLSize *outScaledSize, MTLOrigin *outScaledOrigin) {
    if (shift <= 0) {
        *outScaledSize = srcSize;
        *outScaledOrigin = dstOrigin;
        return YES;
    }
    if (dstLevel >= dstTex.mipmapLevelCount) return NO;
    NSUInteger mipW = MAX(1ULL, dstTex.width >> dstLevel);
    NSUInteger mipH = MAX(1ULL, dstTex.height >> dstLevel);
    MTLOrigin so = MTLOriginMake(dstOrigin.x >> shift, dstOrigin.y >> shift, dstOrigin.z);
    if (so.x >= mipW || so.y >= mipH) return NO;
    NSUInteger sw = MIN(MAX(1ULL, srcSize.width >> shift), mipW - so.x);
    NSUInteger sh = MIN(MAX(1ULL, srcSize.height >> shift), mipH - so.y);
    if (sw == 0 || sh == 0) return NO;
    *outScaledSize = MTLSizeMake(sw, sh, MAX(1ULL, srcSize.depth));
    *outScaledOrigin = so;
    return YES;
}

static void ShimSimBlitCopyBufToTex(id self, SEL _cmd, id<MTLBuffer> srcBuf, NSUInteger srcOff,
                                    NSUInteger srcBPR, NSUInteger srcBPI, MTLSize srcSize,
                                    id<MTLTexture> dstTex, NSUInteger dstSlice, NSUInteger dstLevel,
                                    MTLOrigin dstOrigin) {
    @autoreleasepool {
        int shift = 0;
        MTLPixelFormat bcFmt = ShimSimGetBCInfo(dstTex, &shift);
        if (ShimSimIsBCFormat(bcFmt) && srcBuf.contents) {
            MTLSize scaledSize;
            MTLOrigin scaledOrigin;
            if (!ShimSimComputeScaledBlitRect(dstTex, dstLevel, srcSize, dstOrigin, shift, &scaledSize, &scaledOrigin)) {
                return;
            }
            NSUInteger dstBPR = 0, dstBPI = 0;
            id<MTLBuffer> tmp = ShimSimDecodeBCToSharedBuffer(
                dstTex, bcFmt, shift, (const uint8_t *)srcBuf.contents + srcOff, srcBPR, srcBPI, srcSize,
                scaledSize.width, scaledSize.height, &dstBPR, &dstBPI);
            ((void (*)(id, SEL, id, NSUInteger, NSUInteger, NSUInteger, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin))
                gSimBlitCopyBufToTex)(self, _cmd, tmp, 0, dstBPR, dstBPI, scaledSize, dstTex, dstSlice, dstLevel, scaledOrigin);
            tmp = nil;
            return;
        }
        ((void (*)(id, SEL, id, NSUInteger, NSUInteger, NSUInteger, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin))
            gSimBlitCopyBufToTex)(self, _cmd, srcBuf, srcOff, srcBPR, srcBPI, srcSize, dstTex, dstSlice, dstLevel, dstOrigin);
    }
}

static void ShimSimBlitCopyBufToTexOpts(id self, SEL _cmd, id<MTLBuffer> srcBuf, NSUInteger srcOff,
                                        NSUInteger srcBPR, NSUInteger srcBPI, MTLSize srcSize,
                                        id<MTLTexture> dstTex, NSUInteger dstSlice, NSUInteger dstLevel,
                                        MTLOrigin dstOrigin, MTLBlitOption opts) {
    @autoreleasepool {
        int shift = 0;
        MTLPixelFormat bcFmt = ShimSimGetBCInfo(dstTex, &shift);
        if (ShimSimIsBCFormat(bcFmt) && srcBuf.contents) {
            MTLSize scaledSize;
            MTLOrigin scaledOrigin;
            if (!ShimSimComputeScaledBlitRect(dstTex, dstLevel, srcSize, dstOrigin, shift, &scaledSize, &scaledOrigin)) {
                return;
            }
            NSUInteger dstBPR = 0, dstBPI = 0;
            id<MTLBuffer> tmp = ShimSimDecodeBCToSharedBuffer(
                dstTex, bcFmt, shift, (const uint8_t *)srcBuf.contents + srcOff, srcBPR, srcBPI, srcSize,
                scaledSize.width, scaledSize.height, &dstBPR, &dstBPI);
            ((void (*)(id, SEL, id, NSUInteger, NSUInteger, NSUInteger, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin, MTLBlitOption))
                gSimBlitCopyBufToTexOpts)(self, _cmd, tmp, 0, dstBPR, dstBPI, scaledSize, dstTex, dstSlice, dstLevel, scaledOrigin, opts);
            tmp = nil;
            return;
        }
        ((void (*)(id, SEL, id, NSUInteger, NSUInteger, NSUInteger, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin, MTLBlitOption))
            gSimBlitCopyBufToTexOpts)(self, _cmd, srcBuf, srcOff, srcBPR, srcBPI, srcSize, dstTex, dstSlice, dstLevel, dstOrigin, opts);
    }
}

static void ShimSimTexReplaceSlice(id self, SEL _cmd, MTLRegion region, NSUInteger level, NSUInteger slice,
                                   const void *bytes, NSUInteger bpr, NSUInteger bpi) {
    @autoreleasepool {
        int shift = 0;
        MTLPixelFormat bcFmt = ShimSimGetBCInfo(self, &shift);
        if (ShimSimIsBCFormat(bcFmt) && bytes) {
            MTLSize scaledSize;
            MTLOrigin scaledOrigin;
            if (!ShimSimComputeScaledBlitRect((id<MTLTexture>)self, level, region.size, region.origin, shift, &scaledSize, &scaledOrigin)) {
                return;
            }
            NSUInteger bpp = ShimSimMappedBPPForBC(bcFmt);
            NSUInteger w = MAX(1ULL, region.size.width), h = MAX(1ULL, region.size.height), d = MAX(1ULL, region.size.depth);
            NSUInteger dstBPR = scaledSize.width * bpp, dstBPI = dstBPR * scaledSize.height;
            uint8_t *tmp = (uint8_t *)malloc(dstBPI * d);
            if (bpi == 0) bpi = ((h + 3) >> 2) * bpr;
            for (NSUInteger z = 0; z < d; z++) {
                shim_sim_decode_bc_slice_scaled((int)bcFmt, (const uint8_t *)bytes + z * bpi, bpr, w, h,
                                                tmp + z * dstBPI, dstBPR, scaledSize.width, scaledSize.height, shift);
            }
            MTLRegion dstReg = { scaledOrigin, scaledSize };
            ((void (*)(id, SEL, MTLRegion, NSUInteger, NSUInteger, const void *, NSUInteger, NSUInteger))
                gSimTexReplaceSlice)(self, _cmd, dstReg, level, slice, tmp, dstBPR, dstBPI);
            free(tmp);
            return;
        }
        ((void (*)(id, SEL, MTLRegion, NSUInteger, NSUInteger, const void *, NSUInteger, NSUInteger))
            gSimTexReplaceSlice)(self, _cmd, region, level, slice, bytes, bpr, bpi);
    }
}

static void ShimSimTexReplace(id self, SEL _cmd, MTLRegion region, NSUInteger level,
                              const void *bytes, NSUInteger bpr) {
    @autoreleasepool {
        int shift = 0;
        MTLPixelFormat bcFmt = ShimSimGetBCInfo(self, &shift);
        if (ShimSimIsBCFormat(bcFmt) && bytes) {
            MTLSize scaledSize;
            MTLOrigin scaledOrigin;
            if (!ShimSimComputeScaledBlitRect((id<MTLTexture>)self, level, region.size, region.origin, shift, &scaledSize, &scaledOrigin)) {
                return;
            }
            NSUInteger bpp = ShimSimMappedBPPForBC(bcFmt);
            NSUInteger w = MAX(1ULL, region.size.width), h = MAX(1ULL, region.size.height);
            NSUInteger dstBPR = scaledSize.width * bpp;
            uint8_t *tmp = (uint8_t *)malloc(dstBPR * scaledSize.height);
            shim_sim_decode_bc_slice_scaled((int)bcFmt, (const uint8_t *)bytes, bpr, w, h,
                                            tmp, dstBPR, scaledSize.width, scaledSize.height, shift);
            MTLRegion dstReg = { scaledOrigin, scaledSize };
            ((void (*)(id, SEL, MTLRegion, NSUInteger, const void *, NSUInteger))
                gSimTexReplace)(self, _cmd, dstReg, level, tmp, dstBPR);
            free(tmp);
            return;
        }
        ((void (*)(id, SEL, MTLRegion, NSUInteger, const void *, NSUInteger))
            gSimTexReplace)(self, _cmd, region, level, bytes, bpr);
    }
}

@interface ShimSimFallbackHeap : NSObject <MTLHeap>
@property (nonatomic, strong) id<MTLDevice> simDevice;
@property (nonatomic, assign) NSUInteger heapSize;
@property (nonatomic, assign) MTLStorageMode heapStorageMode;
@property (nonatomic, assign) MTLCPUCacheMode heapCpuCacheMode;
@property (nonatomic, assign) MTLHazardTrackingMode heapHazardTrackingMode;
@property (nonatomic, assign) MTLResourceOptions heapResourceOptions;
@property (nonatomic, assign) MTLHeapType heapType;
@property (copy) NSString *label;
@property (nonatomic, assign) NSUInteger allocatedBytes;
@end

@implementation ShimSimFallbackHeap
- (id<MTLDevice>)device { return _simDevice; }
- (MTLStorageMode)storageMode { return _heapStorageMode; }
- (MTLCPUCacheMode)cpuCacheMode { return _heapCpuCacheMode; }
- (MTLHazardTrackingMode)hazardTrackingMode { return _heapHazardTrackingMode; }
- (MTLResourceOptions)resourceOptions { return _heapResourceOptions; }
- (MTLHeapType)type { return _heapType; }
- (NSUInteger)size { return _heapSize; }
- (NSUInteger)usedSize { return _allocatedBytes; }
- (NSUInteger)currentAllocatedSize { return _heapSize; }
- (NSUInteger)maxAvailableSizeWithAlignment:(NSUInteger)alignment {
    (void)alignment;
    return _heapSize;
}
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state {
    (void)state;
    return MTLPurgeableStateNonVolatile;
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options {
    _allocatedBytes += length;
    atomic_fetch_add_explicit(&gSimFallbackBufCount, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&gSimFallbackBufBytes, (uint64_t)length, memory_order_relaxed);
    return [_simDevice newBufferWithLength:length options:ShimFixOptions(options, "simFallbackHeapBuf")];
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options offset:(NSUInteger)offset {
    (void)offset;
    return [self newBufferWithLength:length options:options];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc {
    return [_simDevice newTextureWithDescriptor:desc];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc offset:(NSUInteger)offset {
    (void)offset;
    return [self newTextureWithDescriptor:desc];
}
- (nullable id<MTLAccelerationStructure>)newAccelerationStructureWithSize:(NSUInteger)size {
    (void)size; return nil;
}
- (nullable id<MTLAccelerationStructure>)newAccelerationStructureWithDescriptor:(MTLAccelerationStructureDescriptor *)descriptor {
    (void)descriptor; return nil;
}
- (nullable id<MTLAccelerationStructure>)newAccelerationStructureWithSize:(NSUInteger)size offset:(NSUInteger)offset {
    (void)size; (void)offset; return nil;
}
- (nullable id<MTLAccelerationStructure>)newAccelerationStructureWithDescriptor:(MTLAccelerationStructureDescriptor *)descriptor offset:(NSUInteger)offset {
    (void)descriptor; (void)offset; return nil;
}
@end

static id ShimSimNewHeapWithDescriptor(id self, SEL _cmd, MTLHeapDescriptor *desc) NS_RETURNS_RETAINED;
static id ShimSimNewHeapWithDescriptor(id self, SEL _cmd, MTLHeapDescriptor *desc) {
    if (desc && desc.storageMode != MTLStorageModePrivate) {
        static int logged;
        if (!logged++) {
            NSLog(@"SHIM Metal Sim: wrapping non-Private MTLHeap (mode=%lu size=%lu) via device fallback",
                  (unsigned long)desc.storageMode, (unsigned long)desc.size);
        }
        ShimSimFallbackHeap *h = [ShimSimFallbackHeap new];
        h.simDevice = (id<MTLDevice>)self;
        h.heapSize = desc.size;
        MTLStorageMode mode = (desc.storageMode == 1) ? MTLStorageModeShared : desc.storageMode;
        h.heapStorageMode = mode;
        h.heapCpuCacheMode = desc.cpuCacheMode;
        h.heapHazardTrackingMode = desc.hazardTrackingMode;
        h.heapResourceOptions = ShimFixOptions(desc.resourceOptions, "simFallbackHeapDesc");
        h.heapType = desc.type;
        atomic_fetch_add_explicit(&gSimFallbackHeapCount, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&gSimFallbackHeapBytes, (uint64_t)desc.size, memory_order_relaxed);
        return h;
    }
    id rh = ((id (*)(id, SEL, id))gSimNewHeap)(self, _cmd, desc);
    if (rh && desc) {
        atomic_fetch_add_explicit(&gSimRealHeapCount, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&gSimRealHeapBytes, (uint64_t)desc.size, memory_order_relaxed);
    }
    return rh;
}

static IMP gSimRenderUseHeap, gSimRenderUseHeapStages, gSimComputeUseHeap;
static IMP gSimUseHeaps, gSimUseHeapsStages;
static void ShimSimRenderUseHeap(id self, SEL _cmd, id heap) {
    if ([heap isKindOfClass:ShimSimFallbackHeap.class]) return;
    ((void (*)(id, SEL, id))gSimRenderUseHeap)(self, _cmd, heap);
}
static void ShimSimRenderUseHeapStages(id self, SEL _cmd, id heap, MTLRenderStages stages) {
    if ([heap isKindOfClass:ShimSimFallbackHeap.class]) return;
    ((void (*)(id, SEL, id, MTLRenderStages))gSimRenderUseHeapStages)(self, _cmd, heap, stages);
}
static void ShimSimComputeUseHeap(id self, SEL _cmd, id heap) {
    if ([heap isKindOfClass:ShimSimFallbackHeap.class]) return;
    ((void (*)(id, SEL, id))gSimComputeUseHeap)(self, _cmd, heap);
}
static void ShimSimUseHeapsCount(id self, SEL _cmd, const id __unsafe_unretained *heaps, NSUInteger count) {
    if (!heaps || count == 0) return;
    id __unsafe_unretained stack[64];
    id __unsafe_unretained *filtered = (count <= 64) ? stack : (id __unsafe_unretained *)malloc(sizeof(id) * count);
    NSUInteger outN = 0;
    for (NSUInteger i = 0; i < count; i++) {
        if (heaps[i] && ![heaps[i] isKindOfClass:ShimSimFallbackHeap.class]) {
            filtered[outN++] = heaps[i];
        }
    }
    if (outN > 0) {
        ((void (*)(id, SEL, const id __unsafe_unretained *, NSUInteger))gSimUseHeaps)(self, _cmd, filtered, outN);
    }
    if (filtered != stack) free(filtered);
}
static void ShimSimUseHeapsCountStages(id self, SEL _cmd, const id __unsafe_unretained *heaps, NSUInteger count, MTLRenderStages stages) {
    if (!heaps || count == 0) return;
    id __unsafe_unretained stack[64];
    id __unsafe_unretained *filtered = (count <= 64) ? stack : (id __unsafe_unretained *)malloc(sizeof(id) * count);
    NSUInteger outN = 0;
    for (NSUInteger i = 0; i < count; i++) {
        if (heaps[i] && ![heaps[i] isKindOfClass:ShimSimFallbackHeap.class]) {
            filtered[outN++] = heaps[i];
        }
    }
    if (outN > 0) {
        ((void (*)(id, SEL, const id __unsafe_unretained *, NSUInteger, MTLRenderStages))gSimUseHeapsStages)(self, _cmd, filtered, outN, stages);
    }
    if (filtered != stack) free(filtered);
}
static IMP SwapOnce(Class c, SEL s, IMP imp) {
    Method m = class_getInstanceMethod(c, s);
    if (!m || method_getImplementation(m) == imp) return NULL;
    return method_setImplementation(m, imp);
}

static void ShimSimTexSetType(MTLTextureDescriptor *self, SEL _cmd, MTLTextureType t) {
    if (t == MTLTextureTypeCubeArray) {
        static int logged;
        if (!logged++) NSLog(@"SHIM Metal Sim: downgrading MTLTextureTypeCubeArray -> MTLTextureTypeCube");
        t = MTLTextureTypeCube;
        if (self.arrayLength != 1 && gSimTexSetArrayLen) {
            ((void (*)(id, SEL, NSUInteger))gSimTexSetArrayLen)(self, @selector(setArrayLength:), 1);
        }
    }
    ((void (*)(id, SEL, MTLTextureType))gSimTexSetType)(self, _cmd, t);
}
static void ShimSimTexSetArrayLen(MTLTextureDescriptor *self, SEL _cmd, NSUInteger len) {
    if (self.textureType == MTLTextureTypeCube && len != 1) {
        len = 1;
    }
    ((void (*)(id, SEL, NSUInteger))gSimTexSetArrayLen)(self, _cmd, len);
}
static IMP gSimQueueCmdBuf, gSimQueueCmdBufUnret, gSimCBBlitEnc, gSimCBCompEnc, gSimCBRenderEnc;
static id ShimSimQueueCmdBuf(id self, SEL _cmd) {
    id obj = nil;
    @autoreleasepool {
        obj = ((id (*)(id, SEL))gSimQueueCmdBuf)(self, _cmd);
    }
    return obj;
}
static id ShimSimQueueCmdBufUnret(id self, SEL _cmd) {
    id obj = nil;
    @autoreleasepool {
        obj = ((id (*)(id, SEL))gSimQueueCmdBufUnret)(self, _cmd);
    }
    return obj;
}
static id ShimSimCBBlitEnc(id self, SEL _cmd) {
    id obj = nil;
    @autoreleasepool {
        obj = ((id (*)(id, SEL))gSimCBBlitEnc)(self, _cmd);
    }
    return obj;
}
static id ShimSimCBCompEnc(id self, SEL _cmd) {
    id obj = nil;
    @autoreleasepool {
        obj = ((id (*)(id, SEL))gSimCBCompEnc)(self, _cmd);
    }
    return obj;
}
static id ShimSimCBRenderEnc(id self, SEL _cmd, MTLRenderPassDescriptor *desc) {
    id obj = nil;
    @autoreleasepool {
        obj = ((id (*)(id, SEL, id))gSimCBRenderEnc)(self, _cmd, desc);
    }
    return obj;
}

static id ShimSimTexNewViewSlices(id self, SEL _cmd, MTLPixelFormat fmt, MTLTextureType t, NSRange levels, NSRange slices) NS_RETURNS_RETAINED;
static id ShimSimTexNewViewSlices(id self, SEL _cmd, MTLPixelFormat fmt, MTLTextureType t, NSRange levels, NSRange slices) {
    id<MTLTexture> tex = (id<MTLTexture>)self;
    int shift = 0;
    MTLPixelFormat parentBC = ShimSimGetBCInfo(tex, &shift);
    MTLPixelFormat orig = ShimSimIsBCFormat(fmt) ? fmt : parentBC;
    if (ShimSimIsBCFormat(fmt)) {
        fmt = ShimSimMappedFormatForBC(fmt);
    }
    NSUInteger maxMips = MAX(1ULL, tex.mipmapLevelCount);
    if (levels.location >= maxMips) {
        levels.location = maxMips - 1;
    }
    if (levels.location + levels.length > maxMips) {
        levels.length = MAX(1ULL, maxMips - levels.location);
    }
    NSUInteger maxSlices = MAX(1ULL, tex.arrayLength) * ((tex.textureType == MTLTextureTypeCube || tex.textureType == MTLTextureTypeCubeArray) ? 6ULL : 1ULL);
    if (t == MTLTextureTypeCubeArray) {
        t = MTLTextureTypeCube;
    }
    if (slices.location + slices.length > maxSlices) {
        slices.location = 0;
        slices.length = MIN(MAX(1ULL, slices.length), maxSlices);
    }
    if (t == MTLTextureTypeCube && slices.length != 6ULL && maxSlices >= 6ULL) {
        slices.location = 0;
        slices.length = 6ULL;
    }
    id view = ((id (*)(id, SEL, MTLPixelFormat, MTLTextureType, NSRange, NSRange))gSimTexViewSlices)(self, _cmd, fmt, t, levels, slices);
    ShimSimTagBCInfo(view, orig, shift);
    return view;
}
#endif
static IMP Swap(Class c, SEL s, IMP imp) {
    Method m = class_getInstanceMethod(c, s);
    return m ? method_setImplementation(m, imp) : NULL;
}

static BOOL gDefaultLibSwizzled;

static void ShimInstallDefaultLibraryHooks(Class dc) {
    if (gDefaultLibSwizzled || !dc) return;
    gDefaultLibSwizzled = YES;
    gOrigDefaultLib = method_setImplementation(class_getInstanceMethod(dc, @selector(newDefaultLibrary)), (IMP)ShimNewDefaultLibrary);
    gOrigDefaultLibBundle = method_setImplementation(class_getInstanceMethod(dc, @selector(newDefaultLibraryWithBundle:error:)), (IMP)ShimNewDefaultLibraryWithBundle);
}

__attribute__((visibility("default")))
void ShimRuntimeConfigureGame(NSString *macRoot, NSString *exeName, BOOL blockNetwork) {
    gMacRoot = [macRoot copy];
    gMacExeName = [exeName copy];
    gMergedInfoDict = nil;
    ShimInstallBundleSwizzles();
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (device) ShimInstallDefaultLibraryHooks(object_getClass(device));
    if (blockNetwork) ShimInstallNetworkBlock();
    NSLog(@"SHIM container bundle path -> %@ (exe %@)", gMacRoot, gMacExeName);
}

__attribute__((constructor)) static void ShimAbsorbInit(void) {
    if ([NSBundle.mainBundle.infoDictionary[@"SHIMNoEarlyMetal"] boolValue]) { NSLog(@"SHIM early Metal setup skipped"); return; }
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    Class dc = object_getClass(device);
    ShimAbsorbMissing(dc);
    ShimAbsorbMissing(CAMetalLayer.class);
    if (gMacRoot) {
        ShimInstallDefaultLibraryHooks(dc);
    }
    // library class: compile a trivial library to find it
    id<MTLLibrary> probe = [device newLibraryWithSource:@"kernel void k(){}" options:nil error:nil];
    Method nf = class_getInstanceMethod(object_getClass(probe), @selector(newFunctionWithName:));
    if (nf) gNewFunction = method_setImplementation(nf, (IMP)ShimNewFunctionWithName);
    gIsApple7GPU = [device supportsFamily:MTLGPUFamilyApple7];
    gSupportsFamily = method_setImplementation(class_getInstanceMethod(dc, @selector(supportsFamily:)), (IMP)ShimSupportsFamily);
    Method scMethod = class_getInstanceMethod(dc, @selector(supportsTextureSampleCount:));
    if (scMethod) gSupportsSampleCount = method_setImplementation(scMethod, (IMP)ShimSupportsTextureSampleCount);
    Method fsMethod = class_getInstanceMethod(dc, @selector(supportsFeatureSet:));
    if (fsMethod) gSupportsFeatureSet = method_setImplementation(fsMethod, (IMP)ShimSupportsFeatureSet);
    gLibFile = method_setImplementation(class_getInstanceMethod(dc, @selector(newLibraryWithFile:error:)), (IMP)ShimLibFile);
    gLibSource = method_setImplementation(class_getInstanceMethod(dc, @selector(newLibraryWithSource:options:error:)), (IMP)ShimLibSource);
    if (@available(iOS 26.0, *)) {
        Class descCls = NSClassFromString(@"MTL4CompilerDescriptor");
        SEL newCompSel = NSSelectorFromString(@"newCompilerWithDescriptor:error:");
        if (descCls && [device respondsToSelector:newCompSel]) {
            id desc = [descCls new];
            NSError *cErr = nil;
            id compiler = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(device, newCompSel, desc, &cErr);
            Method cm = compiler ? class_getInstanceMethod(object_getClass(compiler), NSSelectorFromString(@"newLibraryWithDescriptor:error:")) : NULL;
            if (cm) gC4Lib = method_setImplementation(cm, (IMP)ShimC4Lib);
        }
    }
    gBufLen = Swap(dc, @selector(newBufferWithLength:options:), (IMP)ShimBufLen);
    gBufBytes = Swap(dc, @selector(newBufferWithBytes:length:options:), (IMP)ShimBufBytes);
    gBufNoCopy = Swap(dc, @selector(newBufferWithBytesNoCopy:length:options:deallocator:), (IMP)ShimBufNoCopy);
    MTLTextureDescriptor *tmpTD = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:4 height:4 mipmapped:NO];
    Class tdCls = tmpTD ? object_getClass(tmpTD) : MTLTextureDescriptor.class;
    MTLHeapDescriptor *probeHD = [MTLHeapDescriptor new];
    Class hdCls = probeHD ? object_getClass(probeHD) : MTLHeapDescriptor.class;
    gTexSetMode = Swap(tdCls, @selector(setStorageMode:), (IMP)ShimTexSetMode);
    gTexSetOpts = Swap(tdCls, @selector(setResourceOptions:), (IMP)ShimTexSetOpts);
    gTexSetSampleCount = Swap(tdCls, @selector(setSampleCount:), (IMP)ShimTexSetSampleCountHook);
    gTexSetPixelFmt = Swap(tdCls, @selector(setPixelFormat:), (IMP)ShimTexSetPixelFormatHook);
    MTLRenderPipelineDescriptor *probeRPD = [MTLRenderPipelineDescriptor new];
    Class rpdCls = probeRPD ? object_getClass(probeRPD) : MTLRenderPipelineDescriptor.class;
    gRPDSetSampleCount = Swap(rpdCls, @selector(setSampleCount:), (IMP)ShimRPDSetSampleCountHook);
    gRPDSetRasterSampleCount = Swap(rpdCls, @selector(setRasterSampleCount:), (IMP)ShimRPDSetRasterSampleCountHook);
    gHeapSetMode = Swap(hdCls, @selector(setStorageMode:), (IMP)ShimHeapSetMode);
    gHeapSetOpts = Swap(hdCls, @selector(setResourceOptions:), (IMP)ShimHeapSetOpts);
#if TARGET_OS_SIMULATOR
    gSimNewHeap = Swap(dc, @selector(newHeapWithDescriptor:), (IMP)ShimSimNewHeapWithDescriptor);
    gSimNewTexDesc = Swap(dc, @selector(newTextureWithDescriptor:), (IMP)ShimSimNewTexWithDesc);
    gSimHeapTexSizeAlign = Swap(dc, @selector(heapTextureSizeAndAlignWithDescriptor:), (IMP)ShimSimHeapTexSizeAlign);
    probeHD.size = 65536;
    probeHD.storageMode = MTLStorageModePrivate;
    id<MTLHeap> probeHeap = ((id (*)(id, SEL, id))gSimNewHeap)(device, @selector(newHeapWithDescriptor:), probeHD);
    if (probeHeap) {
        Class heapCls = object_getClass(probeHeap);
        gSimRealHeapNewTex = Swap(heapCls, @selector(newTextureWithDescriptor:), (IMP)ShimSimRealHeapNewTex);
        gSimRealHeapNewTexOff = Swap(heapCls, @selector(newTextureWithDescriptor:offset:), (IMP)ShimSimRealHeapNewTexOff);
    }
    gSimTexSetType = Swap(tdCls, @selector(setTextureType:), (IMP)ShimSimTexSetType);
    gSimTexSetArrayLen = Swap(tdCls, @selector(setArrayLength:), (IMP)ShimSimTexSetArrayLen);
    id<MTLTexture> tmpTex = tmpTD ? [device newTextureWithDescriptor:tmpTD] : nil;
    if (tmpTex) {
        Class texCls = object_getClass(tmpTex);
        gSimTexViewSlices = Swap(texCls, @selector(newTextureViewWithPixelFormat:textureType:levels:slices:), (IMP)ShimSimTexNewViewSlices);
        gSimTexViewFmt = Swap(texCls, @selector(newTextureViewWithPixelFormat:), (IMP)ShimSimTexNewViewFmt);
        gSimTexReplaceSlice = Swap(texCls, @selector(replaceRegion:mipmapLevel:slice:withBytes:bytesPerRow:bytesPerImage:), (IMP)ShimSimTexReplaceSlice);
        gSimTexReplace = Swap(texCls, @selector(replaceRegion:mipmapLevel:withBytes:bytesPerRow:), (IMP)ShimSimTexReplace);
    }
    id<MTLCommandQueue> simQ = [device newCommandQueue];
    id<MTLCommandBuffer> simCB = [simQ commandBuffer];
    id<MTLBlitCommandEncoder> simBE = [simCB blitCommandEncoder];
    if (simBE) {
        Class beCls = object_getClass(simBE);
        gSimBlitCopyBufToTex = Swap(beCls, @selector(copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:), (IMP)ShimSimBlitCopyBufToTex);
        gSimBlitCopyBufToTexOpts = Swap(beCls, @selector(copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:options:), (IMP)ShimSimBlitCopyBufToTexOpts);
        [simBE endEncoding];
    }
    id<MTLComputeCommandEncoder> simCE = [simCB computeCommandEncoder];
    if (simCE) {
        Class ceCls = object_getClass(simCE);
        gSimComputeUseHeap = Swap(ceCls, @selector(useHeap:), (IMP)ShimSimComputeUseHeap);
        IMP prevH = SwapOnce(ceCls, @selector(useHeaps:count:), (IMP)ShimSimUseHeapsCount);
        if (prevH) gSimUseHeaps = prevH;
        [simCE endEncoding];
    }
    if (tmpTex) {
        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture = tmpTex;
        id<MTLRenderCommandEncoder> simRE = [simCB renderCommandEncoderWithDescriptor:rpd];
        if (simRE) {
            Class reCls = object_getClass(simRE);
            gSimRenderUseHeap = Swap(reCls, @selector(useHeap:), (IMP)ShimSimRenderUseHeap);
            gSimRenderUseHeapStages = Swap(reCls, @selector(useHeap:stages:), (IMP)ShimSimRenderUseHeapStages);
            IMP prevH = SwapOnce(reCls, @selector(useHeaps:count:), (IMP)ShimSimUseHeapsCount);
            if (prevH && !gSimUseHeaps) gSimUseHeaps = prevH;
            IMP prevHS = SwapOnce(reCls, @selector(useHeaps:count:stages:), (IMP)ShimSimUseHeapsCountStages);
            if (prevHS) gSimUseHeapsStages = prevHS;
            [simRE endEncoding];
        }
    }
    if (simQ) {
        Class qCls = object_getClass(simQ);
        gSimQueueCmdBuf = Swap(qCls, @selector(commandBuffer), (IMP)ShimSimQueueCmdBuf);
        gSimQueueCmdBufUnret = Swap(qCls, @selector(commandBufferWithUnretainedReferences), (IMP)ShimSimQueueCmdBufUnret);
    }
    if (simCB) {
        Class cbCls = object_getClass(simCB);
        gSimCBBlitEnc = Swap(cbCls, @selector(blitCommandEncoder), (IMP)ShimSimCBBlitEnc);
        gSimCBCompEnc = Swap(cbCls, @selector(computeCommandEncoder), (IMP)ShimSimCBCompEnc);
        gSimCBRenderEnc = Swap(cbCls, @selector(renderCommandEncoderWithDescriptor:), (IMP)ShimSimCBRenderEnc);
    }
#else
    gDevNewTexDesc = Swap(dc, @selector(newTextureWithDescriptor:), (IMP)ShimDevNewTexWithDesc);
    gDevNewHeapDesc = Swap(dc, @selector(newHeapWithDescriptor:), (IMP)ShimDevNewHeapWithDesc);
    gDevHeapTexSizeAlign = Swap(dc, @selector(heapTextureSizeAndAlignWithDescriptor:), (IMP)ShimDevHeapTexSizeAlign);
    probeHD.size = 65536;
    probeHD.storageMode = MTLStorageModePrivate;
    id<MTLHeap> devProbeHeap = ((id (*)(id, SEL, id))gDevNewHeapDesc)(device, @selector(newHeapWithDescriptor:), probeHD);
    if (devProbeHeap) {
        Class heapCls = object_getClass(devProbeHeap);
        gDevRealHeapNewTex = Swap(heapCls, @selector(newTextureWithDescriptor:), (IMP)ShimDevRealHeapNewTex);
        gDevRealHeapNewTexOff = Swap(heapCls, @selector(newTextureWithDescriptor:offset:), (IMP)ShimDevRealHeapNewTexOff);
    }
#endif
    id<MTLBuffer> tmpBuf = [device newBufferWithLength:16 options:MTLResourceStorageModeShared];
    if (tmpBuf) {
        Class bc = object_getClass(tmpBuf);
        class_addMethod(bc, sel_registerName("didModifyRange:"), (IMP)ShimBufDidModifyRange, "v@:{_NSRange=QQ}");
    }
    id<MTLCommandQueue> tmpQueue = [device newCommandQueue];
    id<MTLCommandBuffer> tmpCB = [tmpQueue commandBuffer];
    id<MTLBlitCommandEncoder> tmpBlit = [tmpCB blitCommandEncoder];
    if (tmpBlit) {
        Class ec = object_getClass(tmpBlit);
        class_addMethod(ec, sel_registerName("synchronizeResource:"), (IMP)ShimBlitSyncResource, "v@:@");
        class_addMethod(ec, sel_registerName("synchronizeTexture:slice:level:"), (IMP)ShimBlitSyncTexture, "v@:@QQ");
        [tmpBlit endEncoding];
    }
    Class lc = object_getClass(probe);
    gLibData = method_setImplementation(class_getInstanceMethod(dc, @selector(newLibraryWithData:error:)), (IMP)ShimLibData);
    gLibURL = method_setImplementation(class_getInstanceMethod(dc, @selector(newLibraryWithURL:error:)), (IMP)ShimLibURL);
    gFnConst = method_setImplementation(class_getInstanceMethod(lc, @selector(newFunctionWithName:constantValues:error:)), (IMP)ShimFnConst);
    gFnDesc = method_setImplementation(class_getInstanceMethod(lc, @selector(newFunctionWithDescriptor:error:)), (IMP)ShimFnDesc);
}

// MARK: reported RAM for NSProcessInfo (sysctl side is in libSystem.m)
static unsigned long long gReportedMemory;
static unsigned long long ShimPhysicalMemory(id self, SEL _cmd) { return gReportedMemory; }

__attribute__((constructor)) static void ShimMemoryInit(void) {
    NSNumber *gb = NSBundle.mainBundle.infoDictionary[@"SHIMReportedMemoryGB"];
    if (!gb) return;
    gReportedMemory = (unsigned long long)(gb.doubleValue * 1073741824.0);
    method_setImplementation(class_getInstanceMethod(NSProcessInfo.class, @selector(physicalMemory)), (IMP)ShimPhysicalMemory);
    NSLog(@"SHIM reporting %.0f GB of RAM", gb.doubleValue);
}

// MARK: run-loop modes. On macOS, AppKit's modes (NSEventTrackingRunLoopMode, NSModalPanelRunLoopMode)
// are common modes, so input sources keep firing while a game pumps in them. On iOS they are
// unknown custom modes and UIKit/GameController input never arrives. Any non-default mode a game
// runs gets added to the common modes (logged once per mode).
static IMP gRunModeIMP;
static BOOL ShimRunMode(NSRunLoop *self, SEL _cmd, NSRunLoopMode mode, NSDate *limit) {
    static NSMutableSet *seen;
    if (mode && ![mode isEqualToString:NSDefaultRunLoopMode] && ![mode isEqualToString:NSRunLoopCommonModes]) {
        @synchronized (NSRunLoop.class) {
            if (!seen) seen = [NSMutableSet new];
            if (![seen containsObject:mode]) {
                [seen addObject:mode];
                CFRunLoopAddCommonMode(self.getCFRunLoop, (__bridge CFStringRef)mode);
                NSLog(@"SHIM run loop mode %@ added to common modes", mode);
            }
        }
    }
    return ((BOOL (*)(id, SEL, id, id))gRunModeIMP)(self, _cmd, mode, limit);
}

__attribute__((constructor)) static void ShimRunLoopModesInit(void) {
    for (NSString *m in @[@"NSEventTrackingRunLoopMode", @"NSModalPanelRunLoopMode"])
        CFRunLoopAddCommonMode(CFRunLoopGetMain(), (__bridge CFStringRef)m);
    gRunModeIMP = method_setImplementation(class_getInstanceMethod(NSRunLoop.class, @selector(runMode:beforeDate:)), (IMP)ShimRunMode);
}

// MARK: method tracing (Info.plist SHIMTrace: ["Class.selector", ...]): logs the first 20 calls of
// each listed method, then calls the original. For void methods with up to 4 pointer-sized args.
static NSMutableDictionary<NSString *, NSValue *> *gTraced;
static void ShimTraceIMP(id self, SEL _cmd, void *a, void *b, void *c, void *d) {
    IMP orig = NULL; NSString *key = nil;
    for (Class k = object_getClass(self); k && !orig; k = class_getSuperclass(k)) {
        key = [NSString stringWithFormat:@"%s %s", class_getName(k), sel_getName(_cmd)];
        orig = gTraced[key].pointerValue;
    }
    static NSMutableDictionary *counts;
    @synchronized (NSNull.null) {
        if (!counts) counts = [NSMutableDictionary new];
        int n = [counts[key] intValue] + 1; counts[key] = @(n);
        if (n <= 20) NSLog(@"SHIM trace -[%@] #%d arg=%p", key, n, a);
    }
    if (orig) ((void (*)(id, SEL, void *, void *, void *, void *))orig)(self, _cmd, a, b, c, d);
}

static void ShimInstallTraces(void) {
    gTraced = [NSMutableDictionary new];
    for (NSString *entry in NSBundle.mainBundle.infoDictionary[@"SHIMTrace"]) {
        NSArray *p = [entry componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" ."]];
        Class c = NSClassFromString(p.firstObject);
        Method m = c ? class_getInstanceMethod(c, NSSelectorFromString(p.lastObject)) : NULL;
        if (!m) { NSLog(@"SHIM trace: %@ not found", entry); continue; }
        NSString *key = [NSString stringWithFormat:@"%@ %@", p.firstObject, p.lastObject];
        gTraced[key] = [NSValue valueWithPointer:method_setImplementation(m, (IMP)ShimTraceIMP)];
        NSLog(@"SHIM trace on %@", entry);
    }
}

__attribute__((constructor)) static void ShimTraceInit(void) {
    if (!NSBundle.mainBundle.infoDictionary[@"SHIMTrace"]) return;
    // game classes come from the main executable, which is initialized after this library
    dispatch_async(dispatch_get_main_queue(), ^{ ShimInstallTraces(); });
}

// MARK: frame pacing log: what the game asks the display for (logged when the value changes)
static IMP gSetRange, gPresentMin, gDrawablePresentMin;
static void ShimLogPacing(NSString *what, double a, double b, double c) {
    static NSMutableDictionary *last;
    @synchronized (NSNull.null) {
        if (!last) last = [NSMutableDictionary new];
        NSString *v = [NSString stringWithFormat:@"%.4f %.4f %.4f", a, b, c];
        if ([last[what] isEqualToString:v]) return;
        last[what] = v;
    }
    NSLog(@"SHIM pacing %@: %.4f %.4f %.4f", what, a, b, c);
}
static void ShimSetRange(id self, SEL _cmd, CAFrameRateRange r) {
    ShimLogPacing(@"displayLink preferredFrameRateRange min/max/preferred", r.minimum, r.maximum, r.preferred);
    ((void (*)(id, SEL, CAFrameRateRange))gSetRange)(self, _cmd, r);
}
static void ShimPresentMin(id self, SEL _cmd, id drawable, CFTimeInterval d) {
    ShimLogPacing(@"commandBuffer presentDrawable afterMinimumDuration (ms)", d * 1000, 0, 0);
    ((void (*)(id, SEL, id, CFTimeInterval))gPresentMin)(self, _cmd, drawable, d);
}
static void ShimDrawablePresentMin(id self, SEL _cmd, CFTimeInterval d) {
    ShimLogPacing(@"drawable presentAfterMinimumDuration (ms)", d * 1000, 0, 0);
    ((void (*)(id, SEL, CFTimeInterval))gDrawablePresentMin)(self, _cmd, d);
}

__attribute__((constructor)) static void ShimPacingLogInit(void) {
    if (@available(iOS 17.0, *)) {
        Method m = class_getInstanceMethod(CAMetalDisplayLink.class, @selector(setPreferredFrameRateRange:));
        if (m) gSetRange = method_setImplementation(m, (IMP)ShimSetRange);
    }
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    Method pm = cb ? class_getInstanceMethod(object_getClass(cb), @selector(presentDrawable:afterMinimumDuration:)) : NULL;
    if (pm) gPresentMin = method_setImplementation(pm, (IMP)ShimPresentMin);
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = dev; layer.drawableSize = CGSizeMake(16, 16);
    id<CAMetalDrawable> d = [layer nextDrawable];
    Method dm = d ? class_getInstanceMethod(object_getClass(d), @selector(presentAfterMinimumDuration:)) : NULL;
    if (dm) gDrawablePresentMin = method_setImplementation(dm, (IMP)ShimDrawablePresentMin);
}

// MARK: GameController diagnostics: does the game install input handlers, and do they fire?
#import <GameController/GameController.h>
static IMP gSetButtonHandler, gSetDpadHandler, gSetPadHandler;
static _Atomic int gGCHandlersSet, gGCFired;
static void ShimSetButtonHandler(id self, SEL _cmd, GCControllerButtonValueChangedHandler h) {
    if (atomic_fetch_add(&gGCHandlersSet, 1) < 3) NSLog(@"SHIM GC game set button handler on %@", [self localizedName] ?: NSStringFromClass([self class]));
    GCControllerButtonValueChangedHandler w = h ? ^(GCControllerButtonInput *b, float v, BOOL p) {
        if (atomic_fetch_add(&gGCFired, 1) < 5) NSLog(@"SHIM GC button handler fired %@ %.2f", b.localizedName, v);
        h(b, v, p);
    } : nil;
    ((void (*)(id, SEL, id))gSetButtonHandler)(self, _cmd, w);
}
static void ShimSetDpadHandler(id self, SEL _cmd, GCControllerDirectionPadValueChangedHandler h) {
    if (atomic_fetch_add(&gGCHandlersSet, 1) < 3) NSLog(@"SHIM GC game set dpad handler");
    GCControllerDirectionPadValueChangedHandler w = h ? ^(GCControllerDirectionPad *d, float x, float y) {
        if (atomic_fetch_add(&gGCFired, 1) < 5) NSLog(@"SHIM GC dpad handler fired %.2f %.2f", x, y);
        h(d, x, y);
    } : nil;
    ((void (*)(id, SEL, id))gSetDpadHandler)(self, _cmd, w);
}
static void ShimSetPadHandler(id self, SEL _cmd, GCExtendedGamepadValueChangedHandler h) {
    NSLog(@"SHIM GC game set extendedGamepad handler");
    GCExtendedGamepadValueChangedHandler w = h ? ^(GCExtendedGamepad *g, GCControllerElement *e) {
        if (atomic_fetch_add(&gGCFired, 1) < 5) NSLog(@"SHIM GC gamepad handler fired");
        h(g, e);
    } : nil;
    ((void (*)(id, SEL, id))gSetPadHandler)(self, _cmd, w);
}
__attribute__((constructor)) static void HookGCHandlers(void) {
    gSetButtonHandler = method_setImplementation(class_getInstanceMethod(GCControllerButtonInput.class, @selector(setValueChangedHandler:)), (IMP)ShimSetButtonHandler);
    gSetDpadHandler = method_setImplementation(class_getInstanceMethod(GCControllerDirectionPad.class, @selector(setValueChangedHandler:)), (IMP)ShimSetDpadHandler);
    gSetPadHandler = method_setImplementation(class_getInstanceMethod(GCExtendedGamepad.class, @selector(setValueChangedHandler:)), (IMP)ShimSetPadHandler);
}

static id ShimNSColorBlack(id self, SEL _cmd) { return [UIColor blackColor]; }
static id ShimNSColorAccent(id self, SEL _cmd) { return [UIColor systemBlueColor]; }
static id ShimNSColorRGBA(id self, SEL _cmd, CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    return [UIColor colorWithRed:r green:g blue:b alpha:a];
}
static id ShimNSColorWhite(id self, SEL _cmd, CGFloat w, CGFloat a) {
    return [UIColor colorWithWhite:w alpha:a];
}
static id ShimNSColorSelf(id self, SEL _cmd, id arg) { return self; }
static CGFloat ShimNSColorRed(id self, SEL _cmd) {
    CGFloat r = 0, g = 0, b = 0, a = 1;
    [(UIColor *)self getRed:&r green:&g blue:&b alpha:&a];
    return r;
}
static CGFloat ShimNSColorGreen(id self, SEL _cmd) {
    CGFloat r = 0, g = 0, b = 0, a = 1;
    [(UIColor *)self getRed:&r green:&g blue:&b alpha:&a];
    return g;
}
static CGFloat ShimNSColorBlue(id self, SEL _cmd) {
    CGFloat r = 0, g = 0, b = 0, a = 1;
    [(UIColor *)self getRed:&r green:&g blue:&b alpha:&a];
    return b;
}
static CGFloat ShimNSColorAlpha(id self, SEL _cmd) {
    CGFloat r = 0, g = 0, b = 0, a = 1;
    [(UIColor *)self getRed:&r green:&g blue:&b alpha:&a];
    return a;
}

__attribute__((constructor)) static void ShimNSColorInit(void) {
    Class nsColor = NSClassFromString(@"NSColor");
    Class uiColor = UIColor.class;
    if (nsColor) {
        Class meta = object_getClass(nsColor);
        class_addMethod(meta, sel_registerName("windowBackgroundColor"), (IMP)ShimNSColorBlack, "@@:");
        class_addMethod(meta, sel_registerName("controlBackgroundColor"), (IMP)ShimNSColorBlack, "@@:");
        class_addMethod(meta, sel_registerName("textBackgroundColor"), (IMP)ShimNSColorBlack, "@@:");
        class_addMethod(meta, sel_registerName("controlAccentColor"), (IMP)ShimNSColorAccent, "@@:");
        class_addMethod(meta, sel_registerName("colorWithCalibratedRed:green:blue:alpha:"), (IMP)ShimNSColorRGBA, "@@:dddd");
        class_addMethod(meta, sel_registerName("colorWithSRGBRed:green:blue:alpha:"), (IMP)ShimNSColorRGBA, "@@:dddd");
        class_addMethod(meta, sel_registerName("colorWithDeviceRed:green:blue:alpha:"), (IMP)ShimNSColorRGBA, "@@:dddd");
        class_addMethod(meta, sel_registerName("colorWithGenericGamma22White:alpha:"), (IMP)ShimNSColorWhite, "@@:dd");
    }
    Class targets[2] = { nsColor, uiColor };
    for (int i = 0; i < 2; i++) {
        Class c = targets[i];
        if (!c) continue;
        class_addMethod(c, sel_registerName("colorUsingColorSpace:"), (IMP)ShimNSColorSelf, "@@:@");
        class_addMethod(c, sel_registerName("colorUsingColorSpaceName:"), (IMP)ShimNSColorSelf, "@@:@");
        class_addMethod(c, sel_registerName("redComponent"), (IMP)ShimNSColorRed, "d@:");
        class_addMethod(c, sel_registerName("greenComponent"), (IMP)ShimNSColorGreen, "d@:");
        class_addMethod(c, sel_registerName("blueComponent"), (IMP)ShimNSColorBlue, "d@:");
        class_addMethod(c, sel_registerName("alphaComponent"), (IMP)ShimNSColorAlpha, "d@:");
    }
}
