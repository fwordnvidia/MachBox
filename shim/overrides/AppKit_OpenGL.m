// OpenGL -> OpenGL ES 3.0 hardware bridge for macOS AppKit OpenGL classes.
// Implements NSOpenGLPixelFormat, NSOpenGLContext (subclassable by SDL2's SDLOpenGLContext),
// and NSOpenGLView backed by iOS EAGLContext + CAEAGLLayer + default FBO #1.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <OpenGLES/EAGL.h>
#import <OpenGLES/EAGLDrawable.h>
#import <OpenGLES/ES3/gl.h>
#import <OpenGLES/ES3/glext.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <pthread.h>

#define SHIM_GL_EXPORT __attribute__((visibility("default")))

extern CGFloat ShimDisplayScale(void) __attribute__((weak_import));
extern double ShimEnhancerRenderScale(void) __attribute__((weak_import));
extern void ShimStatsRecordPresent(void) __attribute__((weak_import));
extern BOOL ShimBgGateIsBlocked(void);
extern BOOL ShimBgGateWait(const char *where, BOOL allowMainNilSkip);

static id ShimGLMissing(id self, SEL _cmd, ...) { return nil; }
static id ShimGLMissingInit(id self, SEL _cmd, ...) { return self; }

static BOOL ShimGLResolve(Class cls, SEL sel, BOOL isClass) {
    NSString *name = NSStringFromSelector(sel);
    if ([name hasPrefix:@"keyPathsForValuesAffecting"] ||
        [name hasPrefix:@"automaticallyNotifiesObserversOf"] ||
        sel == @selector(encodeWithOSLogCoder:options:maxLength:)) {
        return NO;
    }
    NSLog(@"SHIM_GL MISSING %c[%@ %@]", isClass ? '+' : '-', NSStringFromClass(cls), name);
    BOOL init = !isClass && [name hasPrefix:@"init"];
    class_addMethod(isClass ? object_getClass(cls) : cls, sel,
                    (IMP)(init ? ShimGLMissingInit : ShimGLMissing), "@@:");
    return YES;
}

#define SHIM_GL_RESOLVE \
    + (BOOL)resolveInstanceMethod:(SEL)sel { return [super resolveInstanceMethod:sel] || ShimGLResolve(self, sel, NO); } \
    + (BOOL)resolveClassMethod:(SEL)sel { return [super resolveClassMethod:sel] || ShimGLResolve(self, sel, YES); }

// Forward declarations of AppKit classes defined in AppKit.m
@interface NSResponder : NSObject
@end

@interface NSView : NSResponder
@property (nonatomic) CGRect frame;
@property (nonatomic) BOOL wantsLayer;
@property (nonatomic, strong) CALayer *layer;
@property (nonatomic, readonly) UIView *hostView;
- (instancetype)initWithFrame:(CGRect)frame;
- (CGRect)bounds;
@end

// macOS NSOpenGLPixelFormatAttribute constants
enum {
    kShimNSOpenGLPFADoubleBuffer = 5,
    kShimNSOpenGLPFAStereo = 6,
    kShimNSOpenGLPFAColorSize = 8,
    kShimNSOpenGLPFAAlphaSize = 11,
    kShimNSOpenGLPFADepthSize = 12,
    kShimNSOpenGLPFAStencilSize = 13,
    kShimNSOpenGLPFAAccumSize = 14,
    kShimNSOpenGLPFASampleBuffers = 55,
    kShimNSOpenGLPFASamples = 56,
    kShimNSOpenGLPFANoRecovery = 72,
    kShimNSOpenGLPFAAccelerated = 73,
    kShimNSOpenGLPFAOpenGLProfile = 99,
};

// MARK: NSOpenGLPixelFormat

SHIM_GL_EXPORT
@interface NSOpenGLPixelFormat : NSObject {
    int _colorSize;
    int _alphaSize;
    int _depthSize;
    int _stencilSize;
    int _sampleBuffers;
    int _samples;
    int _doubleBuffer;
    int _profile;
}
- (instancetype)initWithAttributes:(const uint32_t *)attribs;
- (instancetype)initWithData:(NSData *)attribs;
- (void)getValues:(int32_t *)vals forAttribute:(uint32_t)attrib forVirtualScreen:(int32_t)screen;
- (int32_t)numberOfVirtualScreens;
- (void *)CGLPixelFormatObj;
@end

@implementation NSOpenGLPixelFormat
SHIM_GL_RESOLVE

- (instancetype)init {
    if ((self = [super init])) {
        _colorSize = 32;
        _alphaSize = 8;
        _depthSize = 24;
        _stencilSize = 8;
        _doubleBuffer = 1;
        _profile = 0x3200; // NSOpenGLProfileVersion3_2Core
    }
    return self;
}

- (instancetype)initWithAttributes:(const uint32_t *)attribs {
    if ((self = [self init])) {
        if (attribs) {
            for (int i = 0; i < 128 && attribs[i] != 0; i++) {
                uint32_t a = attribs[i];
                switch (a) {
                    case kShimNSOpenGLPFADoubleBuffer:
                        _doubleBuffer = 1;
                        break;
                    case kShimNSOpenGLPFAColorSize:
                        if (attribs[i + 1]) _colorSize = (int)attribs[++i];
                        break;
                    case kShimNSOpenGLPFAAlphaSize:
                        if (attribs[i + 1]) _alphaSize = (int)attribs[++i];
                        break;
                    case kShimNSOpenGLPFADepthSize:
                        if (attribs[i + 1]) _depthSize = (int)attribs[++i];
                        break;
                    case kShimNSOpenGLPFAStencilSize:
                        if (attribs[i + 1]) _stencilSize = (int)attribs[++i];
                        break;
                    case kShimNSOpenGLPFASampleBuffers:
                        if (attribs[i + 1]) _sampleBuffers = (int)attribs[++i];
                        break;
                    case kShimNSOpenGLPFASamples:
                        if (attribs[i + 1]) _samples = (int)attribs[++i];
                        break;
                    case kShimNSOpenGLPFAOpenGLProfile:
                        if (attribs[i + 1]) _profile = (int)attribs[++i];
                        break;
                    // Attributes that take a numeric argument
                    case 7: case 9: case 10: case 14: case 51: case 52:
                    case 53: case 54: case 70: case 74: case 83: case 84:
                        if (attribs[i + 1]) i++;
                        break;
                    default:
                        break;
                }
            }
        }
    }
    return self;
}

- (instancetype)initWithData:(NSData *)attribs {
    return [self init];
}

- (instancetype)initWithCGLPixelFormatObj:(void *)format {
    return [self init];
}

- (void)getValues:(int32_t *)vals forAttribute:(uint32_t)attrib forVirtualScreen:(int32_t)screen {
    if (!vals) return;
    switch (attrib) {
        case kShimNSOpenGLPFADoubleBuffer: *vals = _doubleBuffer; break;
        case kShimNSOpenGLPFAStereo: *vals = 0; break;
        case kShimNSOpenGLPFAColorSize: *vals = _colorSize; break;
        case kShimNSOpenGLPFAAlphaSize: *vals = _alphaSize; break;
        case kShimNSOpenGLPFADepthSize: *vals = _depthSize; break;
        case kShimNSOpenGLPFAStencilSize: *vals = _stencilSize; break;
        case kShimNSOpenGLPFAAccumSize: *vals = 0; break;
        case kShimNSOpenGLPFASampleBuffers: *vals = _sampleBuffers; break;
        case kShimNSOpenGLPFASamples: *vals = _samples; break;
        case kShimNSOpenGLPFAAccelerated: *vals = 1; break;
        case kShimNSOpenGLPFANoRecovery: *vals = 1; break;
        case kShimNSOpenGLPFAOpenGLProfile: *vals = _profile; break;
        default: *vals = 0; break;
    }
}

- (int32_t)numberOfVirtualScreens { return 1; }
- (void *)CGLPixelFormatObj { return (__bridge void *)self; }
@end

// MARK: NSOpenGLContext

@class NSOpenGLContext;

@interface ShimGLWeakBox : NSObject
@property (nonatomic, weak) NSOpenGLContext *ctx;
@end
@implementation ShimGLWeakBox
@end

static NSString *const kShimCurrentGLThreadKey = @"ShimCurrentNSOpenGLContextBox";

static inline NSOpenGLContext *ShimGLGetThreadCurrent(void) {
    ShimGLWeakBox *box = NSThread.currentThread.threadDictionary[kShimCurrentGLThreadKey];
    return box.ctx;
}

static inline void ShimGLSetThreadCurrent(NSOpenGLContext *ctx) {
    if (!ctx) {
        [NSThread.currentThread.threadDictionary removeObjectForKey:kShimCurrentGLThreadKey];
        return;
    }
    ShimGLWeakBox *box = [ShimGLWeakBox new];
    box.ctx = ctx;
    NSThread.currentThread.threadDictionary[kShimCurrentGLThreadKey] = box;
}

static inline void ShimGLRunMainSync(dispatch_block_t block) {
    if (NSThread.isMainThread) {
        block();
    } else {
        dispatch_sync(dispatch_get_main_queue(), block);
    }
}

static pthread_mutex_t gCGLPoolLock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableSet<NSOpenGLContext *> *gCGLRetainedPool;

static void ShimGLPoolStore(NSOpenGLContext *ctx) {
    if (!ctx) return;
    pthread_mutex_lock(&gCGLPoolLock);
    if (!gCGLRetainedPool) gCGLRetainedPool = [NSMutableSet new];
    [gCGLRetainedPool addObject:ctx];
    pthread_mutex_unlock(&gCGLPoolLock);
}

static BOOL ShimGLPoolContains(void *raw) {
    if (!raw) return NO;
    BOOL found = NO;
    pthread_mutex_lock(&gCGLPoolLock);
    for (NSOpenGLContext *c in gCGLRetainedPool) {
        if ((__bridge void *)c == raw) { found = YES; break; }
    }
    pthread_mutex_unlock(&gCGLPoolLock);
    return found;
}

static void ShimGLPoolRemove(void *raw) {
    if (!raw) return;
    pthread_mutex_lock(&gCGLPoolLock);
    NSOpenGLContext *victim = nil;
    for (NSOpenGLContext *c in gCGLRetainedPool) {
        if ((__bridge void *)c == raw) { victim = c; break; }
    }
    if (victim) [gCGLRetainedPool removeObject:victim];
    pthread_mutex_unlock(&gCGLPoolLock);
}

SHIM_GL_EXPORT
@interface NSOpenGLContext : NSObject {
    EAGLContext *_eaglContext;
    NSOpenGLPixelFormat *_pixelFormat;
    __weak NSView *_view;
    __weak UIView *_cachedHostView;
    CGRect _cachedHostBounds;
    CGRect _cachedViewFrame;
    CGFloat _cachedLayerScale;
    CAEAGLLayer *_glLayer;
    GLuint _defaultFBO;
    GLuint _colorRBO;
    GLuint _depthStencilRBO;
    GLint _backingWidth;
    GLint _backingHeight;
    int32_t _swapInterval;
    CFTimeInterval _lastPresentTime;
    BOOL _storageReady;
    BOOL _cachedBestRes;
}
+ (instancetype)currentContext;
+ (void)clearCurrentContext;
- (instancetype)initWithFormat:(NSOpenGLPixelFormat *)format shareContext:(NSOpenGLContext *)share;
- (instancetype)initWithCGLContextObj:(void *)context;
- (void)setView:(NSView *)view;
- (NSView *)view;
- (void)clearDrawable;
- (void)update;
- (void)flushBuffer;
- (void)makeCurrentContext;
- (void)setValues:(const int32_t *)vals forParameter:(NSInteger)param;
- (void)getValues:(int32_t *)vals forParameter:(NSInteger)param;
- (void *)CGLContextObj;
- (NSOpenGLPixelFormat *)pixelFormat;
@end

@implementation NSOpenGLContext
SHIM_GL_RESOLVE

+ (instancetype)currentContext {
    return ShimGLGetThreadCurrent();
}

+ (void)clearCurrentContext {
    ShimGLSetThreadCurrent(nil);
    [EAGLContext setCurrentContext:nil];
}

- (instancetype)init {
    return [self initWithFormat:[[NSOpenGLPixelFormat alloc] init] shareContext:nil];
}

- (instancetype)initWithFormat:(NSOpenGLPixelFormat *)format shareContext:(NSOpenGLContext *)share {
    if ((self = [super init])) {
        _pixelFormat = format ?: [[NSOpenGLPixelFormat alloc] init];
        EAGLSharegroup *sg = (share && share->_eaglContext) ? share->_eaglContext.sharegroup : nil;
        if (sg) {
            _eaglContext = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES3 sharegroup:sg];
            if (!_eaglContext) {
                _eaglContext = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2 sharegroup:sg];
            }
        } else {
            _eaglContext = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES3];
            if (!_eaglContext) {
                _eaglContext = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2];
            }
        }
        if (!_eaglContext) {
            NSLog(@"SHIM_GL ERROR: failed to create EAGLContext");
            return nil;
        }
        _swapInterval = 1;
        _cachedBestRes = YES;
        NSLog(@"SHIM_GL created NSOpenGLContext %p -> EAGLContext %p (ES %lu)",
              self, _eaglContext, (unsigned long)_eaglContext.API);
    }
    return self;
}

- (instancetype)initWithCGLContextObj:(void *)context {
    if (context && ShimGLPoolContains(context)) {
        return (__bridge NSOpenGLContext *)context;
    }
    NSOpenGLContext *cur = ShimGLGetThreadCurrent();
    if (context && cur && (__bridge void *)cur == context) {
        return cur;
    }
    return [self init];
}

- (void)dealloc {
    if (_eaglContext && (_defaultFBO || _colorRBO || _depthStencilRBO)) {
        EAGLContext *prev = [EAGLContext currentContext];
        [EAGLContext setCurrentContext:_eaglContext];
        if (_defaultFBO) glDeleteFramebuffers(1, &_defaultFBO);
        if (_colorRBO) glDeleteRenderbuffers(1, &_colorRBO);
        if (_depthStencilRBO) glDeleteRenderbuffers(1, &_depthStencilRBO);
        [EAGLContext setCurrentContext:(prev == _eaglContext ? nil : prev)];
    }
    CAEAGLLayer *layer = _glLayer;
    if (layer) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [layer removeFromSuperlayer];
        });
    }
}

- (CGFloat)_expectedLayerScaleForView:(NSView *)v host:(UIView *)host targetBounds:(CGRect)targetBounds bestRes:(BOOL)bestRes {
    CGFloat guestBackingScale = 1.0;
    if (bestRes) {
        if (ShimDisplayScale && ShimDisplayScale() > 0.1) {
            guestBackingScale = ShimDisplayScale();
        } else if (host && host.window && host.window.screen.scale > 0.1) {
            guestBackingScale = MIN(host.window.screen.scale, 2.0);
        } else {
            guestBackingScale = 2.0;
        }
    }
    if (v && v.frame.size.width >= 64.0 && targetBounds.size.width >= 64.0) {
        return (v.frame.size.width * guestBackingScale) / targetBounds.size.width;
    }
    if (v && v.frame.size.width < 1.0 && ShimEnhancerRenderScale) {
        double rs = ShimEnhancerRenderScale();
        if (rs > 0.2 && rs < 0.99) guestBackingScale *= rs;
    }
    return guestBackingScale;
}

- (void)_ensureLayerOnView {
    NSView *v = _view;
    if (!v) return;
    ShimGLRunMainSync(^{
        UIView *host = [v respondsToSelector:@selector(hostView)] ? v.hostView : nil;
        if (!host) return;
        CGRect targetBounds = host.bounds;
        if (targetBounds.size.width < 1.0 || targetBounds.size.height < 1.0) {
            CGRect vf = v.frame;
            if (vf.size.width >= 1.0 && vf.size.height >= 1.0) {
                targetBounds = CGRectMake(0, 0, vf.size.width, vf.size.height);
            } else {
                CGRect sb = UIScreen.mainScreen.bounds;
                targetBounds = CGRectMake(0, 0, MAX(sb.size.width, sb.size.height), MIN(sb.size.width, sb.size.height));
            }
        }
        BOOL bestRes = YES;
        if ([v respondsToSelector:@selector(wantsBestResolutionOpenGLSurface)]) {
            bestRes = ((BOOL (*)(id, SEL))objc_msgSend)(v, @selector(wantsBestResolutionOpenGLSurface));
        }
        CGFloat scale = [self _expectedLayerScaleForView:v host:host targetBounds:targetBounds bestRes:bestRes];

        BOOL layerChanged = NO;
        if (!self->_glLayer) {
            for (CALayer *sub in [host.layer.sublayers copy]) {
                if ([sub isKindOfClass:CAEAGLLayer.class]) {
                    [sub removeFromSuperlayer];
                }
            }
            CAEAGLLayer *gl = [CAEAGLLayer layer];
            gl.opaque = YES;
            gl.zPosition = 0.0;
            gl.drawableProperties = @{
                kEAGLDrawablePropertyRetainedBacking: @NO,
                kEAGLDrawablePropertyColorFormat: kEAGLColorFormatRGBA8,
            };
            gl.contentsScale = scale;
            gl.frame = targetBounds;
            [host.layer addSublayer:gl];
            self->_glLayer = gl;
            layerChanged = YES;
        } else {
            for (CALayer *sub in [host.layer.sublayers copy]) {
                if ([sub isKindOfClass:CAEAGLLayer.class] && sub != self->_glLayer) {
                    [sub removeFromSuperlayer];
                }
            }
            if (self->_glLayer.zPosition != 0.0) {
                self->_glLayer.zPosition = 0.0;
            }
            if (self->_glLayer.superlayer != host.layer) {
                [self->_glLayer removeFromSuperlayer];
                [host.layer addSublayer:self->_glLayer];
                layerChanged = YES;
            }
            if (fabs(self->_glLayer.contentsScale - scale) > 0.01) {
                self->_glLayer.contentsScale = scale;
                layerChanged = YES;
            }
            if (!CGRectEqualToRect(self->_glLayer.frame, targetBounds)) {
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                self->_glLayer.frame = targetBounds;
                [CATransaction commit];
                layerChanged = YES;
            }
        }
        self->_cachedHostView = host;
        self->_cachedHostBounds = targetBounds;
        self->_cachedViewFrame = v.frame;
        self->_cachedLayerScale = scale;
        self->_cachedBestRes = bestRes;
        if (layerChanged) {
            // Mutating CAEAGLLayer frame/contentsScale/superlayer invalidates its IOSurface drawable;
            // force renderbufferStorage:fromDrawable: to rebind before presenting!
            self->_storageReady = NO;
            [CATransaction flush];
        }
    });
}

- (BOOL)_ensureBackingStorage {
    [self _ensureLayerOnView];
    if (!_glLayer || !_eaglContext) return NO;

    CGSize layerPts = _glLayer.bounds.size;
    CGFloat scale = _glLayer.contentsScale > 0.1 ? _glLayer.contentsScale : 2.0;
    GLint wantW = (GLint)llround(layerPts.width * scale);
    GLint wantH = (GLint)llround(layerPts.height * scale);
    if (wantW < 1 || wantH < 1) return NO;
    if (_storageReady && _defaultFBO && abs(_backingWidth - wantW) <= 2 && abs(_backingHeight - wantH) <= 2) {
        return YES;
    }

    EAGLContext *prevCtx = [EAGLContext currentContext];
    BOOL switched = (prevCtx != _eaglContext);
    if (switched) [EAGLContext setCurrentContext:_eaglContext];

    GLint prevFBO = 0, prevRBO = 0;
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &prevFBO);
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &prevRBO);

    if (!_defaultFBO) glGenFramebuffers(1, &_defaultFBO);
    if (!_colorRBO) glGenRenderbuffers(1, &_colorRBO);
    if (!_depthStencilRBO) glGenRenderbuffers(1, &_depthStencilRBO);

    glBindFramebuffer(GL_FRAMEBUFFER, _defaultFBO);
    glBindRenderbuffer(GL_RENDERBUFFER, _colorRBO);

    // CoreAnimation requires renderbufferStorage:fromDrawable: to bind CAEAGLLayer storage
    BOOL ok = [_eaglContext renderbufferStorage:GL_RENDERBUFFER fromDrawable:_glLayer];
    GLint rw = 0, rh = 0;
    glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &rw);
    glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &rh);
    if (!ok || rw <= 0 || rh <= 0) {
        NSLog(@"SHIM_GL WARNING: renderbufferStorage failed (ok=%d rw=%d rh=%d)", ok, rw, rh);
        if (prevRBO) glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)prevRBO);
        if (prevFBO) glBindFramebuffer(GL_FRAMEBUFFER, (GLuint)prevFBO);
        if (switched) [EAGLContext setCurrentContext:prevCtx];
        return NO;
    }

    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, _colorRBO);

    glBindRenderbuffer(GL_RENDERBUFFER, _depthStencilRBO);
    glRenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH24_STENCIL8, rw, rh);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_STENCIL_ATTACHMENT, GL_RENDERBUFFER, _depthStencilRBO);

    GLenum status = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    if (status != GL_FRAMEBUFFER_COMPLETE) {
        NSLog(@"SHIM_GL ERROR: default FBO incomplete: 0x%x", status);
    }

    _backingWidth = rw;
    _backingHeight = rh;
    _storageReady = (status == GL_FRAMEBUFFER_COMPLETE);

    NSLog(@"SHIM_GL backing ready: FBO=%u colorRBO=%u dsRBO=%u size=%dx%d",
          _defaultFBO, _colorRBO, _depthStencilRBO, _backingWidth, _backingHeight);

    if (prevRBO && (GLuint)prevRBO != _colorRBO && (GLuint)prevRBO != _depthStencilRBO) {
        glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)prevRBO);
    }
    if (prevFBO != 0 && (GLuint)prevFBO != _defaultFBO) {
        glBindFramebuffer(GL_FRAMEBUFFER, (GLuint)prevFBO);
    } else {
        glBindFramebuffer(GL_FRAMEBUFFER, _defaultFBO);
    }
    if (switched) [EAGLContext setCurrentContext:prevCtx];
    return _storageReady;
}

- (void)setView:(NSView *)view {
    if (view && view == _view && _storageReady) {
        return;
    }
    _view = view;
    _storageReady = NO;
    if (view) {
        [self _ensureBackingStorage];
    }
}

- (NSView *)view { return _view; }

- (void)clearDrawable {
    _view = nil;
    _storageReady = NO;
}

- (void)update {
    [self _ensureBackingStorage];
}

- (void)makeCurrentContext {
    ShimGLSetThreadCurrent(self);
    [EAGLContext setCurrentContext:_eaglContext];
    if (_view && !_storageReady) {
        [self _ensureBackingStorage];
    }
    if (_defaultFBO) {
        GLint cur = 0;
        glGetIntegerv(GL_FRAMEBUFFER_BINDING, &cur);
        if (cur == 0) {
            glBindFramebuffer(GL_FRAMEBUFFER, _defaultFBO);
        }
    }
}

- (void)flushBuffer {
    if (!_eaglContext) return;
    if (ShimBgGateIsBlocked()) {
        if (!ShimBgGateWait("EAGL.flushBuffer", YES)) return;
    }
    if (!_storageReady && _view) {
        [self _ensureBackingStorage];
    }
    if (!_storageReady || !_colorRBO) return;

    // Keep backing size synced if host view rotated/resized or moved onto a screen with a different scale
    if (_view) {
        UIView *host = [_view respondsToSelector:@selector(hostView)] ? _view.hostView : _cachedHostView;
        BOOL bestRes = YES;
        if ([_view respondsToSelector:@selector(wantsBestResolutionOpenGLSurface)]) {
            bestRes = ((BOOL (*)(id, SEL))objc_msgSend)(_view, @selector(wantsBestResolutionOpenGLSurface));
        }
        CGRect targetBounds = (host && host.bounds.size.width >= 1.0 && host.bounds.size.height >= 1.0)
            ? host.bounds
            : _cachedHostBounds;
        CGFloat expectedScale = [self _expectedLayerScaleForView:_view host:host targetBounds:targetBounds bestRes:bestRes];
        BOOL geometryDirty = (!_glLayer || !host || host != _cachedHostView || _glLayer.superlayer != host.layer ||
                              bestRes != _cachedBestRes ||
                              !CGRectEqualToRect(_view.frame, _cachedViewFrame) ||
                              (host.bounds.size.width >= 1.0 && !CGRectEqualToRect(host.bounds, _cachedHostBounds)) ||
                              fabs(expectedScale - _cachedLayerScale) > 0.01 ||
                              (_glLayer && fabs(_glLayer.contentsScale - expectedScale) > 0.01));
        if (geometryDirty) {
            [self _ensureLayerOnView];
        }
        if (!_storageReady) {
            [self _ensureBackingStorage];
        } else if (_glLayer) {
            CGSize pts = _glLayer.bounds.size;
            CGFloat scale = _glLayer.contentsScale > 0.1 ? _glLayer.contentsScale : 2.0;
            GLint wantW = (GLint)llround(pts.width * scale);
            GLint wantH = (GLint)llround(pts.height * scale);
            if (wantW > 0 && wantH > 0 && (abs(wantW - _backingWidth) > 2 || abs(wantH - _backingHeight) > 2)) {
                [self _ensureBackingStorage];
            }
        }
    }

    EAGLContext *prevCtx = [EAGLContext currentContext];
    BOOL switched = (prevCtx != _eaglContext);
    if (switched) [EAGLContext setCurrentContext:_eaglContext];

    GLint prevRBO = 0;
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &prevRBO);
    glBindRenderbuffer(GL_RENDERBUFFER, _colorRBO);

    // Pace VSync when _swapInterval > 0 so engines without CVDisplayLink (e.g. Godot 3) cannot
    // flood CAEAGLLayer's IOSurface queue at 10,000+ FPS and stall backboardd.
    if (_swapInterval > 0) {
        static int sCachedCap = 60;
        static CFTimeInterval sLastCapCheck = 0.0;
        CFTimeInterval now = CACurrentMediaTime();
        if (now - sLastCapCheck > 1.0) {
            sLastCapCheck = now;
            NSInteger maxHz = UIScreen.mainScreen.maximumFramesPerSecond;
            int hwMax = (maxHz > 0) ? (int)maxHz : 60;
            NSString *fc = [NSUserDefaults.standardUserDefaults stringForKey:@"MCFrameCap"];
            int parsed = fc.length ? [fc intValue] : 0;
            sCachedCap = (parsed >= 24 && parsed <= 240) ? MIN(parsed, hwMax) : hwMax;
        }
        double period = (double)_swapInterval / (double)MAX(sCachedCap, 15);
        if (_lastPresentTime > 0.0) {
            double elapsed = now - _lastPresentTime;
            if (elapsed > 0.0 && elapsed < period) {
                double remain = period - elapsed;
                if (remain > 0.0004 && remain < 0.1) {
                    usleep((useconds_t)(remain * 1e6));
                }
            }
        }
        _lastPresentTime = CACurrentMediaTime();
    }

    BOOL presented = NO;
    if (ShimBgGateIsBlocked()) {
        if (!ShimBgGateWait("EAGL.presentRenderbuffer", YES)) {
            if (prevRBO) glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)prevRBO);
            if (switched) [EAGLContext setCurrentContext:prevCtx];
            return;
        }
    }
    presented = [_eaglContext presentRenderbuffer:GL_RENDERBUFFER];
    if (presented && ShimStatsRecordPresent) {
        ShimStatsRecordPresent();
    }
    static int sFlushCount = 0;
    if (sFlushCount < 5 || sFlushCount == 60) {
        NSLog(@"SHIM_GL flushBuffer #%d presented=%d size=%dx%d fbo=%u rbo=%u err=0x%x",
              sFlushCount + 1, presented, _backingWidth, _backingHeight, _defaultFBO, _colorRBO, glGetError());
    }
    sFlushCount++;
    if (prevRBO) glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)prevRBO);

    if (switched) [EAGLContext setCurrentContext:prevCtx];
}

- (void)setValues:(const int32_t *)vals forParameter:(NSInteger)param {
    if (!vals) return;
    if (param == 222 /* NSOpenGLContextParameterSwapInterval */) {
        _swapInterval = *vals;
    }
}

- (void)getValues:(int32_t *)vals forParameter:(NSInteger)param {
    if (!vals) return;
    if (param == 222 /* NSOpenGLContextParameterSwapInterval */) {
        *vals = _swapInterval;
    } else {
        *vals = 0;
    }
}

- (void *)CGLContextObj { return (__bridge void *)self; }
- (NSOpenGLPixelFormat *)pixelFormat { return _pixelFormat; }
- (GLuint)_shimDefaultFBO { return _defaultFBO; }
- (GLint)_shimBackingWidth { return _backingWidth; }
- (GLint)_shimBackingHeight { return _backingHeight; }
@end

// MARK: NSOpenGLView

SHIM_GL_EXPORT
@interface NSOpenGLView : NSView {
    NSOpenGLPixelFormat *_pixelFormat;
    NSOpenGLContext *_openGLContext;
}
+ (NSOpenGLPixelFormat *)defaultPixelFormat;
- (instancetype)initWithFrame:(CGRect)frameRect pixelFormat:(NSOpenGLPixelFormat *)format;
- (void)setOpenGLContext:(NSOpenGLContext *)context;
- (NSOpenGLContext *)openGLContext;
- (void)clearGLContext;
- (void)update;
- (void)reshape;
- (void)prepareOpenGL;
- (void)setPixelFormat:(NSOpenGLPixelFormat *)pixelFormat;
- (NSOpenGLPixelFormat *)pixelFormat;
@end

@implementation NSOpenGLView

+ (NSOpenGLPixelFormat *)defaultPixelFormat {
    return [[NSOpenGLPixelFormat alloc] init];
}

- (instancetype)initWithFrame:(CGRect)frameRect pixelFormat:(NSOpenGLPixelFormat *)format {
    if ((self = [super initWithFrame:frameRect])) {
        _pixelFormat = format ?: [[NSOpenGLPixelFormat alloc] init];
    }
    return self;
}

- (instancetype)initWithFrame:(CGRect)frameRect {
    return [self initWithFrame:frameRect pixelFormat:nil];
}

- (NSOpenGLContext *)openGLContext {
    if (!_openGLContext) {
        _openGLContext = [[NSOpenGLContext alloc] initWithFormat:(_pixelFormat ?: [[NSOpenGLPixelFormat alloc] init]) shareContext:nil];
        [_openGLContext setView:self];
        [_openGLContext makeCurrentContext];
        [self prepareOpenGL];
    }
    return _openGLContext;
}

- (void)setOpenGLContext:(NSOpenGLContext *)context {
    _openGLContext = context;
    [_openGLContext setView:self];
}

- (void)clearGLContext {
    [_openGLContext clearDrawable];
    _openGLContext = nil;
}

- (void)update { [_openGLContext update]; }
- (void)reshape { [_openGLContext update]; }
- (void)prepareOpenGL {}
- (void)setPixelFormat:(NSOpenGLPixelFormat *)pixelFormat { _pixelFormat = pixelFormat; }
- (NSOpenGLPixelFormat *)pixelFormat { return _pixelFormat; }
@end

// MARK: C bridge helpers queried via dlsym(RTLD_DEFAULT, ...) from libShim_OpenGL.dylib

SHIM_GL_EXPORT unsigned int ShimGLGetDefaultFBO(void) {
    NSOpenGLContext *ctx = [NSOpenGLContext currentContext];
    return ctx ? (unsigned int)[ctx _shimDefaultFBO] : 0u;
}

SHIM_GL_EXPORT void ShimGLGetDrawableSize(int *w, int *h) {
    NSOpenGLContext *ctx = [NSOpenGLContext currentContext];
    if (w) *w = ctx ? (int)[ctx _shimBackingWidth] : 0;
    if (h) *h = ctx ? (int)[ctx _shimBackingHeight] : 0;
}

SHIM_GL_EXPORT void *ShimGLCreateCGL(void *pix, void *share) {
    NSOpenGLPixelFormat *fmt = (pix && [(__bridge id)pix isKindOfClass:NSOpenGLPixelFormat.class])
        ? (__bridge NSOpenGLPixelFormat *)pix
        : [[NSOpenGLPixelFormat alloc] init];
    NSOpenGLContext *shareCtx = nil;
    if (share && ShimGLPoolContains(share)) {
        shareCtx = (__bridge NSOpenGLContext *)share;
    } else if (share && ShimGLGetThreadCurrent() && (__bridge void *)ShimGLGetThreadCurrent() == share) {
        shareCtx = ShimGLGetThreadCurrent();
    }
    NSOpenGLContext *ctx = [[NSOpenGLContext alloc] initWithFormat:fmt shareContext:shareCtx];
    if (!ctx) return NULL;
    NSOpenGLContext *cur = ShimGLGetThreadCurrent();
    if (cur && cur.view && !ctx.view && !shareCtx) {
        [ctx setView:cur.view];
    }
    ShimGLPoolStore(ctx);
    return (__bridge void *)ctx;
}

SHIM_GL_EXPORT void *ShimGLRetainCGL(void *cglCtx) {
    if (cglCtx && ShimGLPoolContains(cglCtx)) {
        ShimGLPoolStore((__bridge NSOpenGLContext *)cglCtx);
    }
    return cglCtx;
}

SHIM_GL_EXPORT void ShimGLReleaseCGL(void *cglCtx) {
    ShimGLPoolRemove(cglCtx);
}

SHIM_GL_EXPORT void *ShimGLGetCurrentCGL(void) {
    NSOpenGLContext *ctx = [NSOpenGLContext currentContext];
    return ctx ? (__bridge void *)ctx : NULL;
}

SHIM_GL_EXPORT int ShimGLMakeCurrentCGL(void *cglCtx) {
    if (!cglCtx) {
        [NSOpenGLContext clearCurrentContext];
        return 0;
    }
    NSOpenGLContext *ctx = (__bridge NSOpenGLContext *)cglCtx;
    [ctx makeCurrentContext];
    return 0;
}

SHIM_GL_EXPORT int ShimGLFlushCurrent(void *cglCtx) {
    NSOpenGLContext *ctx = cglCtx ? (__bridge NSOpenGLContext *)cglCtx : [NSOpenGLContext currentContext];
    if (ctx) [ctx flushBuffer];
    return 0;
}
