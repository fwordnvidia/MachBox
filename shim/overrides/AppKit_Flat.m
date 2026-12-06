// Symbols that flat-namespace Mac libraries (e.g. Mono's libmonobdwgc) look up in "any
// loaded image" but iOS lacks. The AppKit shim is always loaded, so they live here.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <stdarg.h>
#import <syslog.h>

// Universal Objective-C stub superclass exported by libShim_AppKit.dylib so pure-Python
// generated game shim dylibs (without compiling Objective-C) can inherit full dynamic stubbing.
static id MCStubIMP(id self, SEL _cmd, ...) { return nil; }
static id MCStubInitIMP(id self, SEL _cmd, ...) { return self; }

static BOOL MCStubResolve(Class c, SEL s, BOOL meta) {
    if (s == @selector(encodeWithOSLogCoder:options:maxLength:) ||
        s == @selector(_dynamicContextEvaluation:patternString:)) {
        return NO;
    }
    NSLog(@"SHIM MISSING %c[%@ %@]", meta ? '+' : '-', NSStringFromClass(c), NSStringFromSelector(s));
    BOOL isInit = !meta && [NSStringFromSelector(s) hasPrefix:@"init"];
    class_addMethod(meta ? object_getClass(c) : c, s, (IMP)(isInit ? MCStubInitIMP : MCStubIMP), "@@:");
    return YES;
}

__attribute__((visibility("default")))
@interface MCStubObject : NSObject
@end

@implementation MCStubObject
+ (BOOL)resolveInstanceMethod:(SEL)sel {
    return [super resolveInstanceMethod:sel] || MCStubResolve(self, sel, NO);
}
+ (BOOL)resolveClassMethod:(SEL)sel {
    return [super resolveClassMethod:sel] || MCStubResolve(self, sel, YES);
}
@end

// macOS-only JIT page toggle. iOS apps can't have JIT pages; Mono runs interpreter-only.
__attribute__((visibility("default"))) void pthread_jit_write_protect_np(int enabled) {}

// macOS spelling of syslog for the UNIX03/Darwin-extension variant.
__attribute__((visibility("default"))) void shim_syslog_darwin(int pri, const char *fmt, ...) __asm__("_syslog$DARWIN_EXTSN");
void shim_syslog_darwin(int pri, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vsyslog(pri, fmt, ap);
    va_end(ap);
}
