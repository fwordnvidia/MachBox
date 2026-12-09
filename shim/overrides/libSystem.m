// libSystem on iOS: path redirects, case-insensitive paths, crash-site logging.
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <pthread.h>
#import <dirent.h>
#import <fcntl.h>
#import <stdarg.h>
#import <stdio.h>
#import <sys/stat.h>
#import <signal.h>
#import <objc/runtime.h>
#import <sys/ucontext.h>
#import <unistd.h>

// MARK: Path redirects (Info.plist SHIMPathRedirects: {"/Resources/Packages": "Documents/packages"})
// Big game data lives in the app's Documents (pushed once, survives reinstalls) instead of
// the bundle. Any path containing a key (case-insensitive) is rewritten from that point to
// <home>/<value>. Covers the libc file calls Mac games use.

static NSDictionary<NSString *, NSString *> *gDynRedirects;
static char gDynMacRoot[PATH_MAX];
static char gDynExeName[NAME_MAX + 1];
static char gDynAppParentTarget[PATH_MAX];
static char gDynAppParent[PATH_MAX], gDynAppParentPriv[PATH_MAX];
static size_t gDynAppParentLen, gDynAppParentPrivLen;
static pthread_mutex_t gMissingDlopenLock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableSet<NSString *> *gMissingBareDlopenNames;

__attribute__((visibility("default")))
void ShimLibSystemConfigureGame(const char *macRoot, const char *exeName,
                                NSDictionary<NSString *, NSString *> *redirects,
                                const char *appParentRedirect) {
    pthread_mutex_lock(&gMissingDlopenLock);
    [gMissingBareDlopenNames removeAllObjects];
    pthread_mutex_unlock(&gMissingDlopenLock);
    gDynMacRoot[0] = 0;
    gDynExeName[0] = 0;
    gDynAppParentTarget[0] = 0;
    gDynAppParent[0] = 0;
    gDynAppParentPriv[0] = 0;
    gDynAppParentLen = 0;
    gDynAppParentPrivLen = 0;
    if (macRoot && macRoot[0]) strlcpy(gDynMacRoot, macRoot, sizeof gDynMacRoot);
    if (exeName && exeName[0]) strlcpy(gDynExeName, exeName, sizeof gDynExeName);
    gDynRedirects = redirects ? [redirects copy] : @{};
    if (appParentRedirect && appParentRedirect[0] && gDynMacRoot[0]) {
        strlcpy(gDynAppParentTarget, appParentRedirect, sizeof gDynAppParentTarget);
        const char *slash = strrchr(gDynMacRoot, '/');
        if (slash && slash > gDynMacRoot) {
            size_t len = (size_t)(slash - gDynMacRoot);
            if (len >= sizeof gDynAppParent) len = sizeof gDynAppParent - 1;
            memcpy(gDynAppParent, gDynMacRoot, len);
            gDynAppParent[len] = 0;
            if (!strncmp(gDynAppParent, "/private/", 9)) strlcpy(gDynAppParentPriv, gDynAppParent + 8, sizeof gDynAppParentPriv);
            else snprintf(gDynAppParentPriv, sizeof gDynAppParentPriv, "/private%s", gDynAppParent);
            gDynAppParentLen = strlen(gDynAppParent);
            gDynAppParentPrivLen = strlen(gDynAppParentPriv);
        }
    }
}

static NSDictionary<NSString *, NSString *> *Redirects(void) {
    if (gDynRedirects) return gDynRedirects;
    static NSDictionary *r;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ r = NSBundle.mainBundle.infoDictionary[@"SHIMPathRedirects"] ?: @{}; });
    return r;
}

static const char *FixCase(const char *path, char *buf, size_t size);

// Returns path itself, or a rewritten copy in buf (redirects, then case-insensitive matching).
static _Thread_local int tInRedirect = 0;
static const char *RedirectOnly(const char *path, char *buf, size_t size);
static const char *Redirect(const char *path, char *buf, size_t size) {
    if (!path || tInRedirect) return path;
    tInRedirect++;
    char tmp[PATH_MAX];
    const char *p = RedirectOnly(path, tmp, sizeof tmp);
    const char *f = FixCase(p, buf, size);
    tInRedirect--;
    if (f == p && p == tmp) { strlcpy(buf, tmp, size); return buf; }
    return f;
}
// Info.plist SHIMAppParentRedirect = "Documents/<game>": games that keep data next to their .app
// (Cyberpunk: archive/, engine/, r6/) see the iOS install folder there, which is read-only and
// changes per install. Paths in the app's parent folder (other than the app) go to <home>/<value>.
static const char *AppParentRedirect(const char *path, char *buf, size_t size) {
    if (gDynAppParentTarget[0] && gDynAppParentLen && path) {
        const char *rest = NULL;
        if (!strncmp(path, gDynAppParent, gDynAppParentLen) && path[gDynAppParentLen] == '/') rest = path + gDynAppParentLen + 1;
        else if (!strncmp(path, gDynAppParentPriv, gDynAppParentPrivLen) && path[gDynAppParentPrivLen] == '/') rest = path + gDynAppParentPrivLen + 1;
        if (rest && strncmp(rest, "Mac/", 4) != 0 && strcmp(rest, "Mac") != 0) {
            snprintf(buf, size, "%s/%s/%s", NSHomeDirectory().fileSystemRepresentation, gDynAppParentTarget, rest);
            return buf;
        }
        return path;
    }
    static char parent[PATH_MAX], privParent[PATH_MAX], app[NAME_MAX + 1];
    static size_t parentLen, privLen;
    static NSString *target;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        target = NSBundle.mainBundle.infoDictionary[@"SHIMAppParentRedirect"];
        char exe[PATH_MAX]; uint32_t n = sizeof exe;
        if (!target || _NSGetExecutablePath(exe, &n)) return;
        NSString *appPath = @(exe).stringByDeletingLastPathComponent;            // .../<UUID>/X.app
        strlcpy(app, appPath.lastPathComponent.fileSystemRepresentation, sizeof app);
        strlcpy(parent, appPath.stringByDeletingLastPathComponent.fileSystemRepresentation, sizeof parent);
        if (!strncmp(parent, "/private/", 9)) strlcpy(privParent, parent + 8, sizeof privParent);
        else snprintf(privParent, sizeof privParent, "/private%s", parent);
        parentLen = strlen(parent); privLen = strlen(privParent);
    });
    if (!target || !parentLen || !path) return path;
    const char *rest = NULL;
    if (!strncmp(path, parent, parentLen) && path[parentLen] == '/') rest = path + parentLen + 1;
    else if (!strncmp(path, privParent, privLen) && path[privLen] == '/') rest = path + privLen + 1;
    if (!rest || (!strncmp(rest, app, strlen(app)) && (rest[strlen(app)] == '/' || !rest[strlen(app)]))) return path;
    snprintf(buf, size, "%s/%s/%s", NSHomeDirectory().fileSystemRepresentation, target.UTF8String, rest);
    return buf;
}

static const char *RedirectOnly(const char *path, char *buf, size_t size) {
    const char *a = AppParentRedirect(path, buf, size);
    if (a != path) return a;
    if (!path || !Redirects().count) return path;
    NSString *bestKey = nil;
    const char *bestHit = NULL;
    size_t bestRem = SIZE_MAX;
    size_t bestKeyLen = 0;
    for (NSString *key in Redirects()) {
        const char *kutf = key.UTF8String;
        size_t klen = strlen(kutf);
        const char *hit = strcasestr(path, kutf);
        if (!hit) continue;
        size_t rem = strlen(hit + klen);
        if (!bestKey || rem < bestRem || (rem == bestRem && klen > bestKeyLen)) {
            bestKey = key;
            bestHit = hit;
            bestRem = rem;
            bestKeyLen = klen;
        }
    }
    if (bestKey) {
        snprintf(buf, size, "%s/%s%s", NSHomeDirectory().fileSystemRepresentation, Redirects()[bestKey].UTF8String, bestHit + bestKeyLen);
        return buf;
    }
    return path;
}

static void *RealLibc(const char *name);

// Mac file systems ignore case and Mac games rely on it (Crimson Desert lowercases its whole
// save path). For paths inside the app container, match each component case-insensitively
// against the disk, like macOS. Only runs when the exact path doesn't exist.
static const char *FixCase(const char *path, char *buf, size_t size) {
    static char home[PATH_MAX], privHome[PATH_MAX];
    static size_t homeLen, privLen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        strlcpy(home, NSHomeDirectory().fileSystemRepresentation, sizeof home);  // /private/var/mobile/... or /var/...
        if (!strncmp(home, "/private/", 9)) strlcpy(privHome, home + 8, sizeof privHome);       // /var/...
        else snprintf(privHome, sizeof privHome, "/private%s", home);
        homeLen = strlen(home); privLen = strlen(privHome);
    });
    size_t prefix = 0;
    if (!strncasecmp(path, home, homeLen)) prefix = homeLen;
    else if (!strncasecmp(path, privHome, privLen)) prefix = privLen;
    else return path;
    static int (*realAccess)(const char *, int);
    if (!realAccess) realAccess = RealLibc("access");
    if (realAccess(path, F_OK) == 0) return path;
    static DIR *(*realOpendir)(const char *);
    if (!realOpendir) realOpendir = RealLibc("opendir");
    char out[PATH_MAX];
    strlcpy(out, home, sizeof out);
    const char *rest = path + prefix;
    while (*rest == '/') rest++;
    while (*rest) {
        const char *slash = strchr(rest, '/');
        size_t len = slash ? (size_t)(slash - rest) : strlen(rest);
        char comp[NAME_MAX + 1];
        snprintf(comp, sizeof comp, "%.*s", (int)len, rest);
        char probe[PATH_MAX];
        snprintf(probe, sizeof probe, "%s/%s", out, comp);
        if (realAccess(probe, F_OK) != 0) {
            DIR *d = realOpendir(out);
            struct dirent *e;
            while (d && (e = readdir(d))) if (!strcasecmp(e->d_name, comp)) { strlcpy(comp, e->d_name, sizeof comp); break; }
            if (d) closedir(d);
        }
        strlcat(out, "/", sizeof out);
        strlcat(out, comp, sizeof out);
        rest += len;
        while (*rest == '/') rest++;
    }
    strlcpy(buf, out, size);
    return buf;
}

static void *RealLibc(const char *name) {
    static void *(*real_dlopen)(const char *, int) = NULL;
    static void *h = NULL;
    if (!real_dlopen) real_dlopen = (void *(*)(const char *, int))dlsym(RTLD_NEXT, "dlopen");
    if (!h && real_dlopen) h = real_dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY);
    return h ? dlsym(h, name) : dlsym(RTLD_NEXT, name);
}

#define REAL(ret, name, ...) static ret (*real)(__VA_ARGS__); if (!real) real = RealLibc(name)

// First 40 distinct paths the app looks for and doesn't find (where does it expect its data?).
static void LogMissing(const char *call, const char *path, int r) {
    if (r != -1 || errno != ENOENT || !path) return;
    static NSMutableSet *seen; static int n;
    @synchronized (NSNull.null) {
        if (n >= 40) return;
        if (!seen) seen = [NSMutableSet new];
        NSString *k = @(path);
        if ([seen containsObject:k]) return;
        [seen addObject:k]; n++;
    }
    int e = errno;
    NSLog(@"SHIM missing file (%s): %s", call, path);
    errno = e;
}
#define EXPORT __attribute__((visibility("default")))

EXPORT int open(const char *path, int flags, ...) {
    REAL(int, "open", const char *, int, ...);
    int mode = 0;
    if (flags & O_CREAT) { va_list ap; va_start(ap, flags); mode = va_arg(ap, int); va_end(ap); }
    char buf[PATH_MAX]; int r = real(Redirect(path, buf, sizeof buf), flags, mode);
    LogMissing("open", path, r); return r;
}
EXPORT FILE *fopen(const char *path, const char *m) { REAL(FILE *, "fopen", const char *, const char *); char buf[PATH_MAX]; return real(Redirect(path, buf, sizeof buf), m); }
EXPORT int stat(const char *path, struct stat *st) {
    REAL(int, "stat", const char *, struct stat *); char buf[PATH_MAX];
    int r = real(Redirect(path, buf, sizeof buf), st); LogMissing("stat", path, r); return r;
}
EXPORT int access(const char *path, int m) {
    REAL(int, "access", const char *, int); char buf[PATH_MAX];
    int r = real(Redirect(path, buf, sizeof buf), m); LogMissing("access", path, r); return r;
}
EXPORT DIR *opendir(const char *path) { REAL(DIR *, "opendir", const char *); char buf[PATH_MAX]; return real(Redirect(path, buf, sizeof buf)); }
EXPORT int mkdir(const char *path, mode_t m) { REAL(int, "mkdir", const char *, mode_t); char buf[PATH_MAX]; return real(Redirect(path, buf, sizeof buf), m); }
EXPORT int rmdir(const char *path) { REAL(int, "rmdir", const char *); char buf[PATH_MAX]; return real(Redirect(path, buf, sizeof buf)); }
EXPORT int unlink(const char *path) { REAL(int, "unlink", const char *); char buf[PATH_MAX]; return real(Redirect(path, buf, sizeof buf)); }
EXPORT int remove(const char *path) { REAL(int, "remove", const char *); char buf[PATH_MAX]; return real(Redirect(path, buf, sizeof buf)); }
EXPORT int chdir(const char *path) {
    REAL(int, "chdir", const char *);
    char buf[PATH_MAX];
    const char *p = Redirect(path, buf, sizeof buf);
    if (gDynMacRoot[0] && path) {
        size_t len = strlen(path);
        const char *sfx = "/MacContainer.app";
        size_t slen = strlen(sfx);
        if ((len >= slen && !strcmp(path + len - slen, sfx)) ||
            (len >= slen + 1 && !strcmp(path + len - slen - 1, "/MacContainer.app/"))) {
            p = gDynMacRoot;
        }
    }
    int r = real(p);
    NSLog(@"SHIM chdir \"%s\" (as %s) -> %d", path, p, r);
    return r;
}
// Mac games derive their folders from the executable path; report the Mac layout like
// -[NSBundle executablePath] does (the real binary sits at the bundle root, see convert_app.py).
EXPORT int _NSGetExecutablePath(char *out, uint32_t *size) {
    REAL(int, "_NSGetExecutablePath", char *, uint32_t *);
    if (gDynMacRoot[0] && gDynExeName[0] && size) {
        char dynPath[PATH_MAX];
        snprintf(dynPath, sizeof dynPath, "%s/Contents/MacOS/%s", gDynMacRoot, gDynExeName);
        if (strlen(dynPath) + 1 > *size) { *size = (uint32_t)strlen(dynPath) + 1; return -1; }
        if (out) strlcpy(out, dynPath, *size);
        return 0;
    }
    char exe[PATH_MAX]; uint32_t n = sizeof exe;
    if (real(exe, &n) != 0) return real(out, size);
    NSString *root = NSBundle.mainBundle.infoDictionary[@"SHIMMacRoot"];
    NSString *path = @(exe);
    if (root) path = [NSString stringWithFormat:@"%@/%@/Contents/MacOS/%@",
                      path.stringByDeletingLastPathComponent, root, path.lastPathComponent];
    const char *c = path.fileSystemRepresentation;
    if (strlen(c) + 1 > *size) { *size = (uint32_t)strlen(c) + 1; return -1; }
    strlcpy(out, c, *size);
    return 0;
}
EXPORT int proc_pidpath(int pid, void *buffer, uint32_t buffersize) {
    REAL(int, "proc_pidpath", int, void *, uint32_t);
    if (pid == getpid() && buffer && buffersize > 0 && gDynMacRoot[0] && gDynExeName[0]) {
        char dynPath[PATH_MAX];
        int n = snprintf(dynPath, sizeof dynPath, "%s/Contents/MacOS/%s", gDynMacRoot, gDynExeName);
        if (n > 0 && (uint32_t)n < buffersize) {
            memcpy(buffer, dynPath, (size_t)n + 1);
            return n;
        }
    }
    return real ? real(pid, buffer, buffersize) : 0;
}
// Foundation's chdir doesn't come through the export above (No Man's Sky: changeCurrentDirectoryPath:
// <bundle>/Contents/Resources/GAMEDATA, then opens gpu.cfg relative to it).
static BOOL ShimChangeDir(id self, SEL _cmd, NSString *path) { return chdir(path.fileSystemRepresentation) == 0; }
// Same for existence checks (No Man's Sky tests Contents/Resources/GAMEDATA before changing into it).
static BOOL ShimExistsDir(id self, SEL _cmd, NSString *path, BOOL *isDir) {
    struct stat st;
    if (!path || stat(path.fileSystemRepresentation, &st) != 0) return NO;  // our stat redirects
    if (isDir) *isDir = S_ISDIR(st.st_mode);
    return YES;
}
static BOOL ShimExists(id self, SEL _cmd, NSString *path) { return ShimExistsDir(self, _cmd, path, NULL); }
static NSString *ShimRedirectPath(NSString *path) {
    if (!path.length) return path;
    char buf[PATH_MAX];
    const char *orig = path.fileSystemRepresentation;
    const char *rew = Redirect(orig, buf, sizeof buf);
    return (rew && rew != orig) ? @(rew) : path;
}
static NSURL *ShimRedirectURL(NSURL *url) {
    if (!url || !url.isFileURL) return url;
    char buf[PATH_MAX];
    const char *orig = url.path.fileSystemRepresentation;
    const char *rew = Redirect(orig, buf, sizeof buf);
    if (!rew || rew == orig) return url;
    return [NSURL fileURLWithPath:@(rew) isDirectory:url.hasDirectoryPath];
}
static IMP gOrigContentsAtPath, gOrigContentsAtURL, gOrigEnumAtPath, gOrigEnumAtURL, gOrigAttrsAtPath;
static id ShimContentsAtPath(id self, SEL _cmd, NSString *path, NSError **err) {
    return ((id (*)(id, SEL, id, NSError **))gOrigContentsAtPath)(self, _cmd, ShimRedirectPath(path), err);
}
static id ShimContentsAtURL(id self, SEL _cmd, NSURL *url, NSArray *keys, NSDirectoryEnumerationOptions mask, NSError **err) {
    return ((id (*)(id, SEL, id, id, NSDirectoryEnumerationOptions, NSError **))gOrigContentsAtURL)(self, _cmd, ShimRedirectURL(url), keys, mask, err);
}
static id ShimEnumAtPath(id self, SEL _cmd, NSString *path) {
    return ((id (*)(id, SEL, id))gOrigEnumAtPath)(self, _cmd, ShimRedirectPath(path));
}
static id ShimEnumAtURL(id self, SEL _cmd, NSURL *url, NSArray *keys, NSDirectoryEnumerationOptions mask, id handler) {
    return ((id (*)(id, SEL, id, id, NSDirectoryEnumerationOptions, id))gOrigEnumAtURL)(self, _cmd, ShimRedirectURL(url), keys, mask, handler);
}
static id ShimAttrsAtPath(id self, SEL _cmd, NSString *path, NSError **err) {
    return ((id (*)(id, SEL, id, NSError **))gOrigAttrsAtPath)(self, _cmd, ShimRedirectPath(path), err);
}
static IMP SwapFM(SEL s, IMP imp) {
    Method m = class_getInstanceMethod(NSFileManager.class, s);
    return m ? method_setImplementation(m, imp) : NULL;
}
__attribute__((constructor)) static void HookChangeDir(void) {
    class_replaceMethod(NSFileManager.class, @selector(changeCurrentDirectoryPath:), (IMP)ShimChangeDir, "c@:@");
    class_replaceMethod(NSFileManager.class, @selector(fileExistsAtPath:), (IMP)ShimExists, "c@:@");
    class_replaceMethod(NSFileManager.class, @selector(fileExistsAtPath:isDirectory:), (IMP)ShimExistsDir, "c@:@^c");
    gOrigContentsAtPath = SwapFM(@selector(contentsOfDirectoryAtPath:error:), (IMP)ShimContentsAtPath);
    gOrigContentsAtURL = SwapFM(@selector(contentsOfDirectoryAtURL:includingPropertiesForKeys:options:error:), (IMP)ShimContentsAtURL);
    gOrigEnumAtPath = SwapFM(@selector(enumeratorAtPath:), (IMP)ShimEnumAtPath);
    gOrigEnumAtURL = SwapFM(@selector(enumeratorAtURL:includingPropertiesForKeys:options:errorHandler:), (IMP)ShimEnumAtURL);
    gOrigAttrsAtPath = SwapFM(@selector(attributesOfItemAtPath:error:), (IMP)ShimAttrsAtPath);
}
EXPORT int rename(const char *a, const char *b) {
    REAL(int, "rename", const char *, const char *);
    char b1[PATH_MAX], b2[PATH_MAX]; return real(Redirect(a, b1, sizeof b1), Redirect(b, b2, sizeof b2));
}
EXPORT char *shim_realpath(const char *path, char *out) __asm__("_realpath$DARWIN_EXTSN");
char *shim_realpath(const char *path, char *out) {
    REAL(char *, "realpath$DARWIN_EXTSN", const char *, char *); char buf[PATH_MAX]; return real(Redirect(path, buf, sizeof buf), out);
}

// MARK: reported RAM (Info.plist SHIMReportedMemoryGB). Some engines size their address-space
// reservations from RAM; a constrained device may need to report less.
// NSProcessInfo.physicalMemory is handled in RuntimeHooks.
#import <sys/sysctl.h>
uint64_t ShimReportedMemory(void) {
    static uint64_t v = UINT64_MAX;
    if (v == UINT64_MAX) {
        NSNumber *gb = NSBundle.mainBundle.infoDictionary[@"SHIMReportedMemoryGB"];
        v = gb ? (uint64_t)(gb.doubleValue * 1073741824.0) : 0;
    }
    return v;
}
EXPORT int sysctlbyname(const char *name, void *old, size_t *oldlen, void *newp, size_t newlen) {
    REAL(int, "sysctlbyname", const char *, void *, size_t *, void *, size_t);
    int r = real(name, old, oldlen, newp, newlen);
    if (r == 0 && name && ShimReportedMemory() && (!strcmp(name, "hw.memsize") || !strcmp(name, "hw.physmem"))
        && old && oldlen && *oldlen >= sizeof(uint64_t)) {
        *(uint64_t *)old = ShimReportedMemory();
        NSLog(@"SHIM sysctl %s -> %.0f GB", name, ShimReportedMemory() / 1073741824.0);
    }
    return r;
}
EXPORT int sysctl(int *mib, u_int n, void *old, size_t *oldlen, void *newp, size_t newlen) {
    REAL(int, "sysctl", int *, u_int, void *, size_t *, void *, size_t);
    int r = real(mib, n, old, oldlen, newp, newlen);
    if (r == 0 && n >= 2 && mib[0] == CTL_HW && mib[1] == HW_MEMSIZE && ShimReportedMemory() && old && oldlen && *oldlen >= 8) {
        *(uint64_t *)old = ShimReportedMemory();
        NSLog(@"SHIM sysctl hw.memsize (mib) -> %.0f GB", ShimReportedMemory() / 1073741824.0);
    }
    return r;
}

// MARK: Crash handlers
// Games install their own SIGSEGV/SIGBUS handlers, which swallow crashes (no iOS crash report;
// No Man's Sky prints "Caught SIGSEGV" and spins). Log where the fault is, then run theirs.
static struct sigaction gGameAction[NSIG];

static void ShimLogAddr(const char *what, uintptr_t a) {
    Dl_info d = {0};
    char line[400];
    if (dladdr((void *)a, &d) && d.dli_fname) {
        const char *base = strrchr(d.dli_fname, '/');
        snprintf(line, sizeof line, "SHIM FAULT %s 0x%lx = %s+0x%lx (%s)\n", what, (unsigned long)a,
                 base ? base + 1 : d.dli_fname, (unsigned long)(a - (uintptr_t)d.dli_fbase), d.dli_sname ?: "?");
    } else {
        snprintf(line, sizeof line, "SHIM FAULT %s 0x%lx\n", what, (unsigned long)a);
    }
    write(2, line, strlen(line));
}

static void ShimFault(int sig, siginfo_t *si, void *ctx) {
    static int logged;
    if (logged++ < 3) {
        ucontext_t *uc = ctx;
        char line[120];
        snprintf(line, sizeof line, "SHIM FAULT signal %d address 0x%lx\n", sig, (unsigned long)si->si_addr);
        write(2, line, strlen(line));
        ShimLogAddr("pc", (uintptr_t)arm_thread_state64_get_pc(uc->uc_mcontext->__ss));
        ShimLogAddr("lr", (uintptr_t)arm_thread_state64_get_lr(uc->uc_mcontext->__ss));
    }
    struct sigaction *g = &gGameAction[sig];
    if (g->sa_flags & SA_SIGINFO) g->sa_sigaction(sig, si, ctx);
    else if (g->sa_handler != SIG_DFL && g->sa_handler != SIG_IGN) g->sa_handler(sig);
    else signal(sig, SIG_DFL);  // returns and re-faults with the default action
}

EXPORT int sigaction(int sig, const struct sigaction *act, struct sigaction *old) {
    REAL(int, "sigaction", int, const struct sigaction *, struct sigaction *);
    BOOL fault = sig == SIGSEGV || sig == SIGBUS || sig == SIGILL || sig == SIGABRT;
    if (!fault || !act || act->sa_handler == SIG_DFL || act->sa_handler == SIG_IGN) return real(sig, act, old);
    struct sigaction prev = gGameAction[sig], mine = *act;
    mine.sa_sigaction = ShimFault;
    mine.sa_flags |= SA_SIGINFO;
    int r = real(sig, &mine, old);
    if (r == 0) {
        if (old && old->sa_sigaction == ShimFault) *old = prev;
        gGameAction[sig] = *act;
    }
    return r;
}

EXPORT void (*signal(int sig, void (*h)(int)))(int) {
    struct sigaction act = {0}, old = {0};
    act.sa_handler = h;
    sigemptyset(&act.sa_mask);
    return sigaction(sig, &act, &old) == 0 ? old.sa_handler : SIG_ERR;
}

typedef struct {
    uint32_t platform;
    uint32_t version;
} shim_dyld_build_version_t;

// macOS guest frameworks (e.g. SDL2 SDL_mfijoystick.m @available(macOS 11.0, *))
// call __isPlatformVersionAtLeast -> _availability_version_check(1, {PLATFORM_MACOS=1, ver}).
// iOS's libSystem returns false for PLATFORM_MACOS, silently disabling GCController.haptics
// (SDL_RumbleMotor) and modern Xbox/DualSense profiles. Map current iOS to equivalent macOS.
EXPORT bool _availability_version_check(uint32_t count, const shim_dyld_build_version_t versions[]) {
    if (count == 0 || !versions) return false;
    static bool (*real_check)(uint32_t, const shim_dyld_build_version_t *) = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        real_check = (bool (*)(uint32_t, const shim_dyld_build_version_t *))dlsym(RTLD_NEXT, "_availability_version_check");
    });
    NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;
    uint32_t macMaj = (os.majorVersion >= 26)
        ? (uint32_t)os.majorVersion
        : (uint32_t)((os.majorVersion > 3) ? (os.majorVersion - 3) : 15);
    uint32_t macMin = (uint32_t)(os.minorVersion >= 0 ? os.minorVersion : 0);
    uint32_t macPat = (uint32_t)(os.patchVersion >= 0 ? os.patchVersion : 0);
    uint32_t curMacVer = (macMaj << 16) | ((macMin & 0xFFu) << 8) | (macPat & 0xFFu);

    for (uint32_t i = 0; i < count; i++) {
        if (versions[i].platform == 1u) {
            if (curMacVer >= versions[i].version) return true;
        } else if (real_check) {
            if (real_check(1u, &versions[i])) return true;
        }
    }
    return false;
}

static BOOL ShimExpandDyldTokens(const char *raw, const char *callerDir, const char *exeDir, char *out, size_t outSize) {
    if (!raw || !out || outSize == 0) return NO;
    if (strncmp(raw, "@loader_path", 12) == 0 && (raw[12] == '/' || raw[12] == '\0')) {
        if (!callerDir || !callerDir[0]) return NO;
        int n = snprintf(out, outSize, "%s%s", callerDir, raw + 12);
        return n > 0 && (size_t)n < outSize;
    }
    if (strncmp(raw, "@executable_path", 16) == 0 && (raw[16] == '/' || raw[16] == '\0')) {
        if (!exeDir || !exeDir[0]) return NO;
        int n = snprintf(out, outSize, "%s%s", exeDir, raw + 16);
        return n > 0 && (size_t)n < outSize;
    }
    strlcpy(out, raw, outSize);
    return out[0] != '\0';
}

static void *ShimTryDlopenBundleDir(void *(*real_dlopen)(const char *, int), const char *bundleDir, int mode) {
    if (!bundleDir || !bundleDir[0]) return NULL;
    char redirBuf[PATH_MAX];
    const char *eff = Redirect(bundleDir, redirBuf, sizeof(redirBuf));
    const char *dir = (eff && eff[0]) ? eff : bundleDir;
    struct stat st;
    if (stat(dir, &st) != 0 || !S_ISDIR(st.st_mode)) return NULL;

    // Read CFBundleExecutable from Contents/Info.plist (macOS bundle) or Info.plist
    char exePath[PATH_MAX] = {0};
    tInRedirect++;
    @autoreleasepool {
        NSString *nsDir = [NSString stringWithUTF8String:dir];
        NSString *plistPath = [nsDir stringByAppendingPathComponent:@"Contents/Info.plist"];
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plistPath];
        BOOL inContents = (info != nil);
        if (!info) {
            plistPath = [nsDir stringByAppendingPathComponent:@"Info.plist"];
            info = [NSDictionary dictionaryWithContentsOfFile:plistPath];
        }
        NSString *execName = [info[@"CFBundleExecutable"] isKindOfClass:NSString.class] ? info[@"CFBundleExecutable"] : nil;
        if (execName.length) {
            NSString *full = inContents
                ? [[nsDir stringByAppendingPathComponent:@"Contents/MacOS"] stringByAppendingPathComponent:execName]
                : [nsDir stringByAppendingPathComponent:execName];
            if (full.length) strlcpy(exePath, full.fileSystemRepresentation, sizeof(exePath));
        }
    }
    tInRedirect--;

    if (exePath[0] && stat(exePath, &st) == 0 && S_ISREG(st.st_mode)) {
        void *h = real_dlopen(exePath, mode);
        if (h) return h;
        const char *err = dlerror();
        NSLog(@"SHIM dlopen bundle %s failed: %s", exePath, err ? err : "unknown");
    }
    return NULL;
}

static void *ShimTryDlopenCandidate(void *(*real_dlopen)(const char *, int), const char *cand, int mode) {
    if (!cand || !cand[0]) return NULL;
    static int gCandFailLogged = 0;
    char redirBuf[PATH_MAX];
    const char *rew = Redirect(cand, redirBuf, sizeof(redirBuf));
    BOOL samePath = (rew && strcmp(rew, cand) == 0);
    struct stat st;
    if (rew && stat(rew, &st) == 0) {
        if (S_ISDIR(st.st_mode)) {
            void *h = ShimTryDlopenBundleDir(real_dlopen, rew, mode);
            if (h) return h;
        } else {
            void *h = real_dlopen(rew, mode);
            if (h) return h;
            if (!(mode & RTLD_NOLOAD) && __atomic_fetch_add(&gCandFailLogged, 1, __ATOMIC_RELAXED) < 32) {
                const char *err = dlerror();
                NSLog(@"SHIM dlopen %s failed: %s", rew, err ? err : "unknown");
            }
        }
    }
    if (!samePath && stat(cand, &st) == 0) {
        if (S_ISDIR(st.st_mode)) {
            return ShimTryDlopenBundleDir(real_dlopen, cand, mode);
        }
        void *h = real_dlopen(cand, mode);
        if (h) return h;
        if (!(mode & RTLD_NOLOAD) && __atomic_fetch_add(&gCandFailLogged, 1, __ATOMIC_RELAXED) < 32) {
            const char *err = dlerror();
            NSLog(@"SHIM dlopen %s failed: %s", cand, err ? err : "unknown");
        }
    }
    return NULL;
}

// Intercept dlopen() so macOS frameworks (e.g. SDL2 opening
// /System/Library/Frameworks/OpenGL.framework/Libraries/libGL.dylib) bind to
// our hardware OpenGL -> OpenGLES 3.0 bridge, while resolving @loader_path/,
// @executable_path/, @rpath/ (via caller Mach-O LC_RPATH + guest Frameworks/PlugIns),
// redirected paths, and bare Unity/IL2CPP P/Invoke plugin names.
EXPORT void *dlopen(const char *path, int mode) {
    static void *(*real_dlopen)(const char *, int) = NULL;
    if (!real_dlopen) real_dlopen = (void *(*)(const char *, int))dlsym(RTLD_NEXT, "dlopen");
    if (!real_dlopen) return NULL;
    if (!path) return real_dlopen(NULL, mode);

    if (strstr(path, "OpenGL.framework") != NULL ||
        strcmp(path, "libGL.dylib") == 0 ||
        (strlen(path) >= 12 && strcmp(path + strlen(path) - 12, "/libGL.dylib") == 0)) {
        char fwBuf[PATH_MAX] = {0};
        tInRedirect++;
        NSString *fwPath = [NSBundle.mainBundle.privateFrameworksPath
                            stringByAppendingPathComponent:@"libShim_OpenGL.dylib"];
        if (fwPath.length > 0) {
            strlcpy(fwBuf, fwPath.fileSystemRepresentation, sizeof(fwBuf));
        }
        tInRedirect--;
        if (fwBuf[0]) {
            void *h = real_dlopen(fwBuf, mode);
            if (h) return h;
        }
        return real_dlopen("@rpath/libShim_OpenGL.dylib", mode);
    }

    Dl_info info = {0};
    BOOL hasCaller = (dladdr(__builtin_return_address(0), &info) != 0);
    char callerDir[PATH_MAX] = {0};
    if (hasCaller && info.dli_fname) {
        const char *slash = strrchr(info.dli_fname, '/');
        if (slash && (size_t)(slash - info.dli_fname) < sizeof(callerDir)) {
            size_t dlen = (size_t)(slash - info.dli_fname);
            memcpy(callerDir, info.dli_fname, dlen);
            callerDir[dlen] = '\0';
        }
    }

    char guestMacRoot[PATH_MAX] = {0};
    if (gDynMacRoot[0]) {
        strlcpy(guestMacRoot, gDynMacRoot, sizeof(guestMacRoot));
    } else {
        tInRedirect++;
        NSString *mr = NSBundle.mainBundle.infoDictionary[@"SHIMMacRoot"];
        if ([mr isKindOfClass:NSString.class] && mr.length) {
            NSString *full = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:mr];
            strlcpy(guestMacRoot, full.fileSystemRepresentation, sizeof(guestMacRoot));
        }
        tInRedirect--;
    }
    char exeDir[PATH_MAX] = {0};
    if (guestMacRoot[0]) {
        snprintf(exeDir, sizeof(exeDir), "%s/Contents/MacOS", guestMacRoot);
    } else {
        tInRedirect++;
        strlcpy(exeDir, NSBundle.mainBundle.bundlePath.fileSystemRepresentation ?: "", sizeof(exeDir));
        tInRedirect--;
    }

    if (strncmp(path, "@loader_path/", 13) == 0 || strncmp(path, "@executable_path/", 17) == 0) {
        char expanded[PATH_MAX];
        if (ShimExpandDyldTokens(path, callerDir, exeDir, expanded, sizeof(expanded))) {
            void *h = ShimTryDlopenCandidate(real_dlopen, expanded, mode);
            if (h) return h;
            h = real_dlopen(expanded, mode);
            if (h) return h;
        }
        return real_dlopen(path, mode);
    }

    if (strncmp(path, "@rpath/", 7) == 0) {
        const char *rel = path + 7;
        // 1. Walk LC_RPATH load commands in caller's Mach-O header
        if (hasCaller && info.dli_fbase) {
            const struct mach_header_64 *mh = (const struct mach_header_64 *)info.dli_fbase;
            if (mh->magic == MH_MAGIC_64 && mh->ncmds <= 4096 && mh->sizeofcmds <= (1u << 20)) {
                const uint8_t *cmdPtr = (const uint8_t *)(mh + 1);
                const uint8_t *cmdEnd = cmdPtr + mh->sizeofcmds;
                for (uint32_t ci = 0; ci < mh->ncmds && cmdPtr + sizeof(struct load_command) <= cmdEnd; ci++) {
                    const struct load_command *lc = (const struct load_command *)cmdPtr;
                    if (lc->cmdsize < sizeof(struct load_command) || cmdPtr + lc->cmdsize > cmdEnd) break;
                    if (lc->cmd == LC_RPATH && lc->cmdsize >= sizeof(struct rpath_command)) {
                        const struct rpath_command *rc = (const struct rpath_command *)lc;
                        if (rc->path.offset < lc->cmdsize) {
                            size_t maxStr = lc->cmdsize - rc->path.offset;
                            char rawRp[PATH_MAX];
                            size_t copyLen = strnlen((const char *)lc + rc->path.offset, maxStr);
                            if (copyLen > 0 && copyLen < sizeof(rawRp)) {
                                memcpy(rawRp, (const char *)lc + rc->path.offset, copyLen);
                                rawRp[copyLen] = '\0';
                                char expRp[PATH_MAX];
                                if (ShimExpandDyldTokens(rawRp, callerDir, exeDir, expRp, sizeof(expRp))) {
                                    char cand[PATH_MAX];
                                    int n = snprintf(cand, sizeof(cand), "%s/%s", expRp, rel);
                                    if (n > 0 && (size_t)n < sizeof(cand)) {
                                        void *h = ShimTryDlopenCandidate(real_dlopen, cand, mode);
                                        if (h) return h;
                                    }
                                }
                            }
                        }
                    }
                    cmdPtr += lc->cmdsize;
                }
            }
        }
        // 2. Probe guest standard Frameworks / PlugIns / MacOS / Shims & host Frameworks
        char cand[PATH_MAX];
        if (guestMacRoot[0]) {
            const char *const subdirs[] = {"Contents/Frameworks", "Contents/PlugIns", "Contents/Plugins", "Contents/MacOS"};
            for (size_t i = 0; i < sizeof(subdirs) / sizeof(subdirs[0]); i++) {
                int n = snprintf(cand, sizeof(cand), "%s/%s/%s", guestMacRoot, subdirs[i], rel);
                if (n > 0 && (size_t)n < sizeof(cand)) {
                    void *h = ShimTryDlopenCandidate(real_dlopen, cand, mode);
                    if (h) return h;
                }
            }
        }
        if (gDynAppParent[0]) {
            int n = snprintf(cand, sizeof(cand), "%s/Shims/%s", gDynAppParent, rel);
            if (n > 0 && (size_t)n < sizeof(cand)) {
                void *h = ShimTryDlopenCandidate(real_dlopen, cand, mode);
                if (h) return h;
            }
        }
        char hostFwBuf[PATH_MAX] = {0};
        tInRedirect++;
        NSString *hostFw = NSBundle.mainBundle.privateFrameworksPath;
        if (hostFw.length) {
            strlcpy(hostFwBuf, hostFw.fileSystemRepresentation, sizeof(hostFwBuf));
        }
        tInRedirect--;
        if (hostFwBuf[0]) {
            int n = snprintf(cand, sizeof(cand), "%s/%s", hostFwBuf, rel);
            if (n > 0 && (size_t)n < sizeof(cand)) {
                void *h = ShimTryDlopenCandidate(real_dlopen, cand, mode);
                if (h) return h;
            }
        }
        return real_dlopen(path, mode);
    }

    if (path[0] == '/') {
        char redirBuf[PATH_MAX];
        const char *rew = Redirect(path, redirBuf, sizeof(redirBuf));
        if (rew && strcmp(rew, path) != 0) {
            void *h = real_dlopen(rew, mode);
            if (h) return h;
        }
        void *h = real_dlopen(path, mode);
        if (h) return h;
        const char *bpos = strstr(path, ".bundle");
        if (bpos && (bpos[7] == '\0' || bpos[7] == '/')) {
            size_t blen = (size_t)(bpos - path) + 7;
            if (blen < PATH_MAX) {
                char bdir[PATH_MAX];
                memcpy(bdir, path, blen);
                bdir[blen] = '\0';
                if ((h = ShimTryDlopenBundleDir(real_dlopen, bdir, mode)) != NULL) return h;
            }
        }
        return NULL;
    }

    // Bare library / Unity P/Invoke plugin name (no slash)
    if (strchr(path, '/') == NULL) {
        BOOL knownMissing = NO;
        @autoreleasepool {
            NSString *bareKey = [NSString stringWithUTF8String:path];
            if (bareKey) {
                pthread_mutex_lock(&gMissingDlopenLock);
                knownMissing = [gMissingBareDlopenNames containsObject:bareKey];
                pthread_mutex_unlock(&gMissingDlopenLock);
            }
        }
        if (knownMissing) return NULL;
        void *h = real_dlopen(path, mode);
        if (h) return h;

        if (guestMacRoot[0]) {
            BOOL hasExt = (strstr(path, ".dylib") != NULL || strstr(path, ".so") != NULL || strstr(path, ".bundle") != NULL);
            char stem[PATH_MAX];
            strlcpy(stem, path, sizeof(stem));
            size_t slen = strlen(stem);
            if (slen > 6 && strcmp(stem + slen - 6, ".dylib") == 0) {
                stem[slen - 6] = '\0';
                if (strncmp(stem, "lib", 3) == 0 && stem[3]) memmove(stem, stem + 3, strlen(stem + 3) + 1);
            } else if (slen > 3 && strcmp(stem + slen - 3, ".so") == 0) {
                stem[slen - 3] = '\0';
                if (strncmp(stem, "lib", 3) == 0 && stem[3]) memmove(stem, stem + 3, strlen(stem + 3) + 1);
            } else if (slen > 7 && strcmp(stem + slen - 7, ".bundle") == 0) {
                stem[slen - 7] = '\0';
            }

            char dirs[6][PATH_MAX];
            size_t dirCount = 0;
            snprintf(dirs[dirCount++], PATH_MAX, "%s/Contents/PlugIns", guestMacRoot);
            snprintf(dirs[dirCount++], PATH_MAX, "%s/Contents/Plugins", guestMacRoot);
            snprintf(dirs[dirCount++], PATH_MAX, "%s/Contents/Frameworks", guestMacRoot);
            snprintf(dirs[dirCount++], PATH_MAX, "%s/Contents/MacOS", guestMacRoot);
            if (callerDir[0]) strlcpy(dirs[dirCount++], callerDir, PATH_MAX);
            if (gDynAppParent[0]) snprintf(dirs[dirCount++], PATH_MAX, "%s/Shims", gDynAppParent);

            char cand[PATH_MAX];
            for (size_t di = 0; di < dirCount; di++) {
                snprintf(cand, sizeof(cand), "%s/%s", dirs[di], path);
                if ((h = ShimTryDlopenCandidate(real_dlopen, cand, mode)) != NULL) return h;
                if (!hasExt) {
                    snprintf(cand, sizeof(cand), "%s/lib%s.dylib", dirs[di], path);
                    if ((h = ShimTryDlopenCandidate(real_dlopen, cand, mode)) != NULL) return h;
                    snprintf(cand, sizeof(cand), "%s/%s.dylib", dirs[di], path);
                    if ((h = ShimTryDlopenCandidate(real_dlopen, cand, mode)) != NULL) return h;
                    snprintf(cand, sizeof(cand), "%s/%s.bundle/Contents/MacOS/%s", dirs[di], path, path);
                    if ((h = ShimTryDlopenCandidate(real_dlopen, cand, mode)) != NULL) return h;
                    snprintf(cand, sizeof(cand), "%s/%s.bundle/Contents/MacOS/lib%s.dylib", dirs[di], path, path);
                    if ((h = ShimTryDlopenCandidate(real_dlopen, cand, mode)) != NULL) return h;
                    snprintf(cand, sizeof(cand), "%s/%s.bundle/Contents/MacOS/%s.dylib", dirs[di], path, path);
                    if ((h = ShimTryDlopenCandidate(real_dlopen, cand, mode)) != NULL) return h;
                }
                snprintf(cand, sizeof(cand), "%s/%s.bundle", dirs[di], stem);
                if ((h = ShimTryDlopenBundleDir(real_dlopen, cand, mode)) != NULL) return h;
            }
        }
        @autoreleasepool {
            NSString *bareKey = [NSString stringWithUTF8String:path];
            if (bareKey) {
                pthread_mutex_lock(&gMissingDlopenLock);
                if (!gMissingBareDlopenNames) gMissingBareDlopenNames = [NSMutableSet new];
                if (gMissingBareDlopenNames.count < 128) [gMissingBareDlopenNames addObject:bareKey];
                pthread_mutex_unlock(&gMissingDlopenLock);
            }
        }
        return NULL;
    }

    char redirBuf[PATH_MAX];
    const char *rew = Redirect(path, redirBuf, sizeof(redirBuf));
    if (rew && strcmp(rew, path) != 0) {
        void *h = real_dlopen(rew, mode);
        if (h) return h;
    }
    return real_dlopen(path, mode);
}
