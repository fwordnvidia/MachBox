// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "builtin_jit.h"
#import "diag_ring.h"
#import "jit_probe.h"
#import "keychain_vault.h"
#import "machbox_core.h"
#import "mc_i18n.h"

#import <UIKit/UIKit.h>
#import <arpa/inet.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <netinet/in.h>
#import <poll.h>
#import <stdatomic.h>
#import <sys/socket.h>
#import <sys/sysctl.h>
#import <unistd.h>

#if defined(MACHBOX_HAS_RPPAIRING) && MACHBOX_HAS_RPPAIRING && !TARGET_OS_SIMULATOR
#define MC_RPPAIRING_ACTIVE 1
#import "MadeiraRPPairing.h"
#import <BackgroundTasks/BackgroundTasks.h>
#import <UserNotifications/UserNotifications.h>
#import <dns_sd.h>
#else
#define MC_RPPAIRING_ACTIVE 0
#endif

static NSString *const kMCJitReqKey = @"machbox-jit-request";
static NSString *const kMCJitRespKey = @"machbox-jit-response";
static NSString *const kMCHelperDirName = @"MachBoxJITHelper.appex";
static NSString *const kMCLocalWgEnabledKey = @"mc_local_wg_enabled";

static BOOL mc_jit_error_is_retryable(NSString * _Nullable message) {
    if (!message.length) return NO;
    NSString *lower = message.lowercaseString;
    NSArray<NSString *> *nonRetryable = @[
        @"[wg_key_mismatch]",
        @"[wg_no_traffic]",
        @"bind 127.0.0.1",
        @"address already in use",
        @"配对",
        @"pairing",
        @"invalidhostid",
        @"pairingrejected",
        @"developermode",
        @"开发者模式",
        @"超时",
        @"timed out",
        @"missing",
        @"未找到",
        @"ddi",
    ];
    for (NSString *marker in nonRetryable) {
        if ([lower containsString:marker]) {
            return NO;
        }
    }
    return YES;
}

static NSString * _Nullable mc_resolve_app_group_id(void) {
    NSString *bid = NSBundle.mainBundle.bundleIdentifier;
    if (!bid.length) return nil;
    NSString *groupId = [NSString stringWithFormat:@"group.%@", bid];
    NSURL *u = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:groupId];
    return u ? groupId : nil;
}

static void mc_persist_local_wg_app_group(NSDictionary *dict) {
    NSString *groupId = mc_resolve_app_group_id();
    if (!groupId.length) return;
    NSURL *groupURL = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:groupId];
    if (!groupURL) return;
    NSURL *dirURL = [groupURL URLByAppendingPathComponent:@"MachBoxLocalWG" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:dirURL withIntermediateDirectories:YES attributes:nil error:nil];
    NSURL *cfgURL = [dirURL URLByAppendingPathComponent:@"server_config.json"];
    NSDictionary *helperDict = @{
        @"serverPrivateKey": dict[@"serverPrivKey"] ?: @"",
        @"clientPublicKey": dict[@"clientPubKey"] ?: @"",
        @"port": @(MCLocalWireGuardPort),
        @"clientIP": @"10.7.0.2",
        @"loopbackIP": @"10.7.0.1",
    };
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:helperDict options:0 error:nil];
    if (jsonData.length) {
        [jsonData writeToURL:cfgURL options:NSDataWritingAtomic error:nil];
    }
}

@interface NSObject (MCNSExtensionPrivateSPI)
+ (nullable id)extensionWithIdentifier:(NSString *)identifier error:(NSError **)error;
- (void)beginExtensionRequestWithInputItems:(NSArray *)inputItems
                                 completion:(void (^ _Nullable)(NSUUID * _Nullable requestIdentifier))completion;
- (int32_t)pidForRequestIdentifier:(NSUUID *)requestIdentifier;
- (void)cancelExtensionRequestWithIdentifier:(NSUUID *)requestIdentifier;
- (void)setRequestCompletionBlock:(void (^ _Nullable)(NSUUID * _Nullable requestIdentifier,
                                                      NSArray * _Nullable extensionItems))block;
- (void)setRequestCancellationBlock:(void (^ _Nullable)(NSUUID * _Nullable requestIdentifier,
                                                        NSError * _Nullable error))block;
- (void)setRequestInterruptionBlock:(void (^ _Nullable)(NSUUID * _Nullable requestIdentifier))block;
@end

#if MC_RPPAIRING_ACTIVE
typedef struct {
    bool loaded;
    void *handle;
    MadeiraRPPairing *(*new_fn)(const char *, char **);
    uint16_t (*port_fn)(const MadeiraRPPairing *);
    const char *(*service_name_fn)(const MadeiraRPPairing *);
    size_t (*txt_count_fn)(const MadeiraRPPairing *);
    const char *(*txt_key_fn)(const MadeiraRPPairing *, size_t);
    const char *(*txt_value_fn)(const MadeiraRPPairing *, size_t);
    int32_t (*accept_fn)(const MadeiraRPPairing *, MadeiraRPPairingPinCallback, void *,
                         uint8_t **, size_t *, char **, char **);
    void (*cancel_fn)(const MadeiraRPPairing *);
    void (*free_fn)(MadeiraRPPairing *);
    void (*bytes_free_fn)(uint8_t *, size_t);
    void (*string_free_fn)(char *);
} MCRPPairingAPI;

static const MCRPPairingAPI *mc_rppairing_api(NSString * _Nullable * _Nullable outErr) {
    static MCRPPairingAPI gApi;
    static dispatch_once_t onceToken;
    static NSString *gLoadErr = nil;
    dispatch_once(&onceToken, ^{
        NSString *dylibPath = [NSBundle.mainBundle.bundlePath
            stringByAppendingPathComponent:@"Frameworks/libMadeiraRPPairing.dylib"];
        void *h = dlopen(dylibPath.fileSystemRepresentation, RTLD_LAZY | RTLD_LOCAL);
        if (!h) {
            h = dlopen("@rpath/libMadeiraRPPairing.dylib", RTLD_LAZY | RTLD_LOCAL);
        }
        if (!h) {
            const char *de = dlerror();
            gLoadErr = [NSString stringWithFormat:@"dlopen libMadeiraRPPairing.dylib failed: %s", de ? de : "unknown"];
            return;
        }
        gApi.handle = h;
        gApi.new_fn = dlsym(h, "madeira_rppairing_new");
        gApi.port_fn = dlsym(h, "madeira_rppairing_port");
        gApi.service_name_fn = dlsym(h, "madeira_rppairing_service_name");
        gApi.txt_count_fn = dlsym(h, "madeira_rppairing_txt_count");
        gApi.txt_key_fn = dlsym(h, "madeira_rppairing_txt_key");
        gApi.txt_value_fn = dlsym(h, "madeira_rppairing_txt_value");
        gApi.accept_fn = dlsym(h, "madeira_rppairing_accept");
        gApi.cancel_fn = dlsym(h, "madeira_rppairing_cancel");
        gApi.free_fn = dlsym(h, "madeira_rppairing_free");
        gApi.bytes_free_fn = dlsym(h, "madeira_rppairing_bytes_free");
        gApi.string_free_fn = dlsym(h, "madeira_rppairing_string_free");
        if (!gApi.new_fn || !gApi.port_fn || !gApi.service_name_fn ||
            !gApi.txt_count_fn || !gApi.txt_key_fn || !gApi.txt_value_fn ||
            !gApi.accept_fn || !gApi.cancel_fn || !gApi.free_fn ||
            !gApi.bytes_free_fn || !gApi.string_free_fn) {
            gLoadErr = @"libMadeiraRPPairing.dylib missing required symbols";
            return;
        }
        gApi.loaded = true;
    });
    if (!gApi.loaded) {
        if (outErr) *outErr = gLoadErr ?: @"libMadeiraRPPairing.dylib unavailable";
        return NULL;
    }
    return &gApi;
}

@interface NSObject (MCBGContinuedPrivateSPI)
- (instancetype)initWithIdentifier:(NSString *)identifier
                          title:(NSString *)title
                       subtitle:(NSString *)subtitle;
- (void)setStrategy:(NSInteger)strategy;
- (void)mc_updateProgress:(id)sender;
@end

@interface NSObject (MCBGContinuedTaskMethods)
- (void)updateTitle:(NSString *)title subtitle:(NSString *)subtitle;
@end
#endif

static NSString * _Nullable mc_helper_bundle_identifier(void) {
    NSURL *plugInsURL = NSBundle.mainBundle.builtInPlugInsURL;
    if (!plugInsURL) return nil;
    NSURL *appexURL = [plugInsURL URLByAppendingPathComponent:kMCHelperDirName isDirectory:YES];
    NSBundle *extBundle = [NSBundle bundleWithURL:appexURL];
    return extBundle.bundleIdentifier;
}

BOOL MCBuiltinJITHelperIsEmbedded(void) {
    return mc_helper_bundle_identifier().length > 0;
}

BOOL MCBuiltinJITOnDevicePairingSupported(void) {
#if MC_RPPAIRING_ACTIVE
    NSOperatingSystemVersion v = NSProcessInfo.processInfo.operatingSystemVersion;
    if (v.majorVersion < 27) return NO;
    NSString *dylibPath = [NSBundle.mainBundle.bundlePath
        stringByAppendingPathComponent:@"Frameworks/libMadeiraRPPairing.dylib"];
    return [NSFileManager.defaultManager fileExistsAtPath:dylibPath];
#else
    return NO;
#endif
}

static BOOL MCProcessIsTraced(void) {
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    struct kinfo_proc kp;
    size_t sz = sizeof(kp);
    memset(&kp, 0, sizeof(kp));
    if (sysctl(mib, 4, &kp, &sz, NULL, 0) != 0 || sz < sizeof(kp)) return NO;
    return (kp.kp_proc.p_flag & P_TRACED) != 0;
}

@interface MCJITRequestState : NSObject {
    atomic_bool _settled;
}
@property (nonatomic, assign) BOOL mainDelivered; // accessed strictly on main queue
- (BOOL)trySettle;
- (BOOL)isSettled;
@end

@implementation MCJITRequestState
- (instancetype)init {
    self = [super init];
    if (self) {
        atomic_init(&_settled, false);
        _mainDelivered = NO;
    }
    return self;
}

- (BOOL)trySettle {
    return !atomic_exchange_explicit(&_settled, true, memory_order_acq_rel);
}

- (BOOL)isSettled {
    return atomic_load_explicit(&_settled, memory_order_acquire) ? YES : NO;
}
@end

@interface MCActiveHelperCall : NSObject
@property (nonatomic, strong) id extensionObj;
@property (nonatomic, strong, nullable) NSUUID *requestIdentifier;
@property (nonatomic, copy) NSString *operation;
@property (nonatomic, strong, nullable) dispatch_source_t jitPollTimer;
@property (nonatomic, copy, nullable) void (^completion)(BOOL ok, NSString *message);
@property (nonatomic, strong, nullable) MCJITRequestState *requestState;
@property (nonatomic, assign) NSUInteger generation;
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, assign) BOOL detached;
@end

@implementation MCActiveHelperCall
@end

@interface MCBuiltinJITManager ()
@property (nonatomic, strong) dispatch_queue_t handshakeQueue;
@property (nonatomic, strong) NSMutableArray<MCActiveHelperCall *> *activeCalls;
@property (nonatomic, assign) NSUInteger handshakeGeneration;
@property (nonatomic, strong, nullable) dispatch_source_t handshakeTimeoutTimer;
@property (nonatomic, copy, nullable) void (^activeHandshakeAbortHandler)(NSString *reason);
@property (nonatomic, readwrite) MCPairingState pairingState;
@property (nonatomic, readwrite, copy, nullable) NSString *currentPairingPin;
@property (nonatomic, copy, nullable) void (^pairingHandler)(MCPairingState state,
                                                           NSString * _Nullable pin,
                                                           NSString * _Nullable detail);
#if MC_RPPAIRING_ACTIVE
@property (nonatomic, assign, nullable) MadeiraRPPairing *rpSession;
@property (nonatomic, assign, nullable) DNSServiceRef rpDnsRef;
@property (nonatomic, assign) UIBackgroundTaskIdentifier rpBgGrace;
@property (nonatomic, strong, nullable) id rpContinuedTask;
@property (nonatomic, copy, nullable) NSString *rpRegisteredId;
@property (nonatomic, strong, nullable) dispatch_source_t rpDeadlineTimer;
@property (nonatomic, assign) BOOL rpBgLimited;
@property (nonatomic, copy, nullable) NSString *rpSavePeerId;
#endif
@end

@implementation MCBuiltinJITManager

+ (instancetype)shared {
    static MCBuiltinJITManager *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[MCBuiltinJITManager alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _handshakeQueue = dispatch_queue_create("com.machbox.jit.handshake", DISPATCH_QUEUE_SERIAL);
        _activeCalls = [NSMutableArray array];
        _pairingState = MCPairingStateIdle;
#if MC_RPPAIRING_ACTIVE
        _rpBgGrace = UIBackgroundTaskInvalid;
#endif
    }
    return self;
}

- (BOOL)isPairingActive {
    return self.pairingState == MCPairingStateWaiting || self.pairingState == MCPairingStatePin;
}

BOOL MCBuiltinJITHasLocalWireGuardConfig(void) {
    NSString *saved = MCKeychainLoadLocalWgConfigJSON();
    if (saved.length > 0) {
        NSData *raw = [saved dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *obj = raw ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
        if ([obj isKindOfClass:NSDictionary.class] &&
            [obj[@"serverPrivKey"] isKindOfClass:NSString.class] && [obj[@"serverPrivKey"] length] > 0 &&
            [obj[@"clientPubKey"] isKindOfClass:NSString.class] && [obj[@"clientPubKey"] length] > 0) {
            return YES;
        }
    }
    NSString *gid = mc_resolve_app_group_id();
    if (gid.length) {
        NSURL *groupURL = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:gid];
        NSURL *cfgURL = [groupURL URLByAppendingPathComponent:@"MachBoxLocalWG/server_config.json"];
        NSData *data = cfgURL ? [NSData dataWithContentsOfURL:cfgURL] : nil;
        NSDictionary *obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if ([obj isKindOfClass:NSDictionary.class] &&
            [obj[@"serverPrivateKey"] isKindOfClass:NSString.class] && [obj[@"serverPrivateKey"] length] > 0 &&
            [obj[@"clientPublicKey"] isKindOfClass:NSString.class] && [obj[@"clientPublicKey"] length] > 0) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)isLocalWireGuardEnabled {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([ud objectForKey:kMCLocalWgEnabledKey] != nil) {
        return [ud boolForKey:kMCLocalWgEnabledKey];
    }
    if (MCBuiltinJITHasLocalWireGuardConfig() && MCBuiltinJITHasActiveLoopbackUtun(NULL)) {
        return YES;
    }
    return NO;
}

- (void)setLocalWireGuardEnabled:(BOOL)enabled {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:kMCLocalWgEnabledKey];
    [NSUserDefaults.standardUserDefaults synchronize];
}

- (nullable NSDictionary *)loadOrCreateLocalWgDictCreating:(BOOL)forceRegen error:(NSError **)outError {
    if (!forceRegen) {
        NSString *saved = MCKeychainLoadLocalWgConfigJSON();
        if (saved.length) {
            NSData *raw = [saved dataUsingEncoding:NSUTF8StringEncoding];
            NSDictionary *obj = raw ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
            if ([obj isKindOfClass:NSDictionary.class] &&
                [obj[@"serverPrivKey"] isKindOfClass:NSString.class] && [obj[@"serverPrivKey"] length] > 0 &&
                [obj[@"serverPubKey"] isKindOfClass:NSString.class] && [obj[@"serverPubKey"] length] > 0 &&
                [obj[@"clientPrivKey"] isKindOfClass:NSString.class] && [obj[@"clientPrivKey"] length] > 0 &&
                [obj[@"clientPubKey"] isKindOfClass:NSString.class] && [obj[@"clientPubKey"] length] > 0) {
                mc_persist_local_wg_app_group(obj);
                return obj;
            }
        }
    }

    char srvPriv[96] = "", srvPub[96] = "";
    char cliPriv[96] = "", cliPub[96] = "";
    if (machbox_core_x25519_generate_keypair(srvPriv, sizeof(srvPriv), srvPub, sizeof(srvPub)) != 0 ||
        machbox_core_x25519_generate_keypair(cliPriv, sizeof(cliPriv), cliPub, sizeof(cliPub)) != 0) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"MCBuiltinJIT"
                                            code:201
                                        userInfo:@{NSLocalizedDescriptionKey: MCLoc(@"生成 X25519 密钥对失败。", @"Failed to generate X25519 keypair.")}];
        }
        return nil;
    }

    NSDictionary *dict = @{
        @"serverPrivKey": [NSString stringWithUTF8String:srvPriv],
        @"serverPubKey": [NSString stringWithUTF8String:srvPub],
        @"clientPrivKey": [NSString stringWithUTF8String:cliPriv],
        @"clientPubKey": [NSString stringWithUTF8String:cliPub],
        @"port": @(MCLocalWireGuardPort),
        @"clientIP": @"10.7.0.2",
        @"loopbackIP": @"10.7.0.1",
    };
    memset(srvPriv, 0, sizeof(srvPriv));
    memset(cliPriv, 0, sizeof(cliPriv));

    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:dict options:0 error:outError];
    NSString *jsonStr = jsonData ? [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding] : nil;
    if (!jsonStr.length || !MCKeychainSaveLocalWgConfigJSON(jsonStr)) {
        if (outError && !*outError) {
            *outError = [NSError errorWithDomain:@"MCBuiltinJIT"
                                            code:202
                                        userInfo:@{NSLocalizedDescriptionKey: MCLoc(@"保存本机 WireGuard 密钥失败。", @"Failed to store local WireGuard keys.")}];
        }
        return nil;
    }
    mc_persist_local_wg_app_group(dict);
    return dict;
}

- (nullable NSString *)renderLocalWireGuardConfForcingRegen:(BOOL)forceRegen error:(NSError **)outError {
    NSDictionary *dict = [self loadOrCreateLocalWgDictCreating:forceRegen error:outError];
    if (!dict) return nil;
    NSString *clientPriv = dict[@"clientPrivKey"];
    NSString *serverPub = dict[@"serverPubKey"];
    char confBuf[1024] = "";
    if (machbox_core_render_local_wg_conf(clientPriv.UTF8String, serverPub.UTF8String,
                                          (uint16_t)MCLocalWireGuardPort, confBuf, sizeof(confBuf)) != 0) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"MCBuiltinJIT"
                                            code:203
                                        userInfo:@{NSLocalizedDescriptionKey: MCLoc(@"生成本地 WireGuard 配置文本失败。", @"Failed to render local WireGuard configuration.")}];
        }
        return nil;
    }
    return [NSString stringWithUTF8String:confBuf];
}

- (nullable NSString *)generateOrLoadLocalWireGuardConf:(NSError **)outError {
    return [self renderLocalWireGuardConfForcingRegen:NO error:outError];
}

- (nullable NSString *)regenerateLocalWireGuardConf:(NSError **)outError {
    return [self renderLocalWireGuardConfForcingRegen:YES error:outError];
}

- (void)attachLocalWireGuardFieldsToRequest:(NSMutableDictionary *)req {
    if (!self.isLocalWireGuardEnabled) return;
    NSDictionary *dict = [self loadOrCreateLocalWgDictCreating:NO error:nil];
    if (!dict) return;
    req[@"localWgEnabled"] = @YES;
    req[@"localWgServerPrivateKey"] = dict[@"serverPrivKey"];
    req[@"localWgClientPublicKey"] = dict[@"clientPubKey"];
    req[@"localWgPort"] = @(MCLocalWireGuardPort);
    req[@"localWgClientIP"] = @"10.7.0.2";
    req[@"localWgLoopbackIP"] = @"10.7.0.1";
    NSString *gid = mc_resolve_app_group_id();
    if (gid.length) {
        req[@"appGroupID"] = gid;
    }
}

#pragma mark - Helper Extension IPC

/// Must be called on self.handshakeQueue. Drops late status updates once the request has settled.
- (void)dispatchStatus:(void (^ _Nullable)(NSString *status))onStatus
               message:(NSString *)message
          requestState:(nullable MCJITRequestState *)state {
    if (!onStatus || !message) return;
    if (state && [state isSettled]) return;
    NSString *msgCopy = [message copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (state && state.mainDelivered) return;
        onStatus(msgCopy);
    });
}

/// Must be called on self.handshakeQueue. Enforces monotonic atomic settled barrier and main-thread completion.
- (void)settleRequestState:(nullable MCJITRequestState *)state
                        ok:(BOOL)ok
                   message:(NSString *)message
                completion:(void (^ _Nullable)(BOOL ok, NSString *message))completion {
    if (state && ![state trySettle]) {
        return;
    }
    if (!state && !completion) {
        return;
    }
    NSString *msgCopy = [message copy] ?: (ok ? @"OK" : @"Failed");
    dispatch_async(dispatch_get_main_queue(), ^{
        if (state) {
            state.mainDelivered = YES;
        }
        if (completion) {
            completion(ok, msgCopy);
        }
    });
}

- (void)sendHelperRequestDict:(NSDictionary *)reqDict
                     operation:(NSString *)operation
                  requestState:(nullable MCJITRequestState *)reqState
                      onStatus:(void (^ _Nullable)(NSString *status))onStatus
               watchJitBecome1:(BOOL)watchJit
                deadlineUptime:(double)deadlineUptime
             completionOnQueue:(BOOL)completionOnQueue
                    completion:(void (^)(BOOL ok, NSString *message))completion {
    MCJITRequestState *effectiveState = reqState ?: [MCJITRequestState new];
    NSString *opCopy = [operation copy] ?: @"";
    __weak typeof(self) weakSelf = self;
    dispatch_block_t work = ^{
        MCBuiltinJITManager *selfStrong = weakSelf;
        if (!selfStrong) return;
        void (^deliverEarly)(BOOL, NSString *) = ^(BOOL ok, NSString *msg) {
            if (completionOnQueue) {
                if (completion) completion(ok, msg);
            } else {
                [selfStrong settleRequestState:effectiveState ok:ok message:msg completion:completion];
            }
        };

        NSString *identifier = mc_helper_bundle_identifier();
        if (!identifier.length) {
            deliverEarly(NO, MCLoc(@"未在当前安装包中检测到内置 JIT 助手扩展 (MachBoxJITHelper.appex)。若使用外部工具重签，请确认未移除 App Extensions，或改用外部 StikDebug。",
                                   @"Built-in JIT helper extension (MachBoxJITHelper.appex) is missing from this bundle. Reinstall keeping extensions or use external StikDebug."));
            return;
        }

        if (!NSClassFromString(@"NSExtension")) {
            dlopen("/System/Library/Frameworks/ExtensionFoundation.framework/ExtensionFoundation", RTLD_NOW);
        }
        Class extClass = NSClassFromString(@"NSExtension");
        if (!extClass || ![extClass respondsToSelector:@selector(extensionWithIdentifier:error:)]) {
            deliverEarly(NO, MCLoc(@"当前 iOS 运行时未提供 NSExtension 扩展接口。",
                                   @"NSExtension API is unavailable in this iOS runtime."));
            return;
        }

        NSError *lookupErr = nil;
        id extObj = [extClass extensionWithIdentifier:identifier error:&lookupErr];
        if (!extObj) {
            NSString *msg = [NSString stringWithFormat:
                MCLoc(@"无法加载内置 JIT 扩展 (%@): %@", @"Failed to load built-in JIT helper (%@): %@"),
                identifier, lookupErr.localizedDescription ?: @"unknown error"];
            deliverEarly(NO, msg);
            return;
        }

        NSError *jsonErr = nil;
        NSData *reqData = [NSJSONSerialization dataWithJSONObject:reqDict options:0 error:&jsonErr];
        if (!reqData) {
            deliverEarly(NO, jsonErr.localizedDescription ?: @"JSON encoding failed.");
            return;
        }

        MCActiveHelperCall *call = [MCActiveHelperCall new];
        call.extensionObj = extObj;
        call.operation = operation;
        call.completion = completion;
        call.requestState = effectiveState;
        call.generation = selfStrong.handshakeGeneration;
        [selfStrong.activeCalls addObject:call];

        __weak typeof(call) weakCall = call;

        void (^finishCall)(BOOL, NSString *, BOOL, BOOL) = ^(BOOL ok, NSString *msg, BOOL releaseCall, BOOL markDetached) {
            dispatch_async(selfStrong.handshakeQueue, ^{
                MCBuiltinJITManager *strongSelf = weakSelf;
                MCActiveHelperCall *strongCall = weakCall;
                if (!strongCall) return;
                if (strongCall.jitPollTimer) {
                    dispatch_source_cancel(strongCall.jitPollTimer);
                    strongCall.jitPollTimer = nil;
                }
                if (markDetached) {
                    strongCall.detached = YES;
                }
                if (!strongCall.finished) {
                    strongCall.finished = YES;
                    void (^cb)(BOOL, NSString *) = strongCall.completion;
                    strongCall.completion = nil;
                    if (cb) {
                        if (completionOnQueue) {
                            cb(ok, msg);
                        } else if (strongSelf) {
                            [strongSelf settleRequestState:strongCall.requestState ok:ok message:msg completion:cb];
                        } else {
                            dispatch_async(dispatch_get_main_queue(), ^{
                                cb(ok, msg);
                            });
                        }
                    }
                }
                if (releaseCall) {
                    strongCall.detached = YES;
                    if (strongSelf) {
                        [strongSelf.activeCalls removeObject:strongCall];
                    }
                }
            });
        };

        [extObj setRequestCompletionBlock:^(__unused NSUUID *reqId, NSArray *items) {
            NSExtensionItem *first = ([items.firstObject isKindOfClass:NSExtensionItem.class]) ? items.firstObject : nil;
            NSData *respData = [first.userInfo objectForKey:kMCJitRespKey];
            NSDictionary *resp = nil;
            if ([respData isKindOfClass:NSData.class]) {
                resp = [NSJSONSerialization JSONObjectWithData:respData options:0 error:nil];
            }
            if (![resp isKindOfClass:NSDictionary.class]) {
                finishCall(NO, MCLoc(@"内置 JIT 助手返回了无效响应。", @"Built-in JIT helper returned an invalid response."), YES, YES);
                return;
            }
            BOOL ok = [resp[@"success"] boolValue];
            NSString *msg = [resp[@"message"] isKindOfClass:NSString.class] ? resp[@"message"] : (ok ? @"OK" : @"Failed");
            NSLog(@"[builtin-jit] %@ completed ok=%d msg=%@", opCopy, ok ? 1 : 0, msg);
            fprintf(stderr, "[builtin-jit] %s completed ok=%d msg=%s\n",
                    opCopy.UTF8String ?: "", ok ? 1 : 0, msg.UTF8String ?: "");
            fflush(stderr);
            finishCall(ok, msg, YES, ok);
        }];

        [extObj setRequestCancellationBlock:^(__unused NSUUID *reqId, NSError *err) {
            NSString *msg = err.localizedDescription.length
                ? err.localizedDescription
                : MCLoc(@"内置 JIT 助手请求被系统取消。", @"Built-in JIT helper request was cancelled.");
            NSLog(@"[builtin-jit] %@ cancelled msg=%@", opCopy, msg);
            fprintf(stderr, "[builtin-jit] %s cancelled msg=%s\n",
                    opCopy.UTF8String ?: "", msg.UTF8String ?: "");
            fflush(stderr);
            finishCall(NO, msg, YES, YES);
        }];

        [extObj setRequestInterruptionBlock:^(__unused NSUUID *reqId) {
            NSString *msg = MCLoc(@"内置 JIT 助手扩展意外中断，请重试。", @"Built-in JIT helper extension was interrupted.");
            NSLog(@"[builtin-jit] %@ interrupted", opCopy);
            fprintf(stderr, "[builtin-jit] %s interrupted\n", opCopy.UTF8String ?: "");
            fflush(stderr);
            finishCall(NO, msg, YES, YES);
        }];

        NSExtensionItem *item = [[NSExtensionItem alloc] init];
        if (deadlineUptime > 0.0) {
            item.userInfo = @{
                kMCJitReqKey: reqData,
                @"deadlineUptime": @(deadlineUptime),
            };
        } else {
            item.userInfo = @{kMCJitReqKey: reqData};
        }

        if (watchJit) {
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:25.0];
            dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, selfStrong.handshakeQueue);
            call.jitPollTimer = timer;
            dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(150 * NSEC_PER_MSEC)),
                                      (uint64_t)(150 * NSEC_PER_MSEC), (uint64_t)(20 * NSEC_PER_MSEC));
            dispatch_source_set_event_handler(timer, ^{
                MCActiveHelperCall *sc = weakCall;
                if (!sc || sc.finished) {
                    dispatch_source_cancel(timer);
                    if (sc && sc.jitPollTimer == timer) sc.jitPollTimer = nil;
                    return;
                }
                if (machbox_is_jit_enabled()) {
                    dispatch_source_cancel(timer);
                    sc.jitPollTimer = nil;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)),
                                   selfStrong.handshakeQueue, ^{
                        MCBuiltinJITManager *ss = weakSelf;
                        MCActiveHelperCall *callRef = weakCall;
                        if (ss && callRef) {
                            [ss.activeCalls removeObject:callRef];
                        }
                    });
                    finishCall(YES, MCLoc(@"内置 StikJIT 已成功激活 (CS_DEBUGGED=1)！",
                                          @"Built-in StikJIT activated (CS_DEBUGGED=1)!"), NO, NO);
                    return;
                }
                if ([NSDate.date compare:deadline] == NSOrderedDescending) {
                    dispatch_source_cancel(timer);
                    sc.jitPollTimer = nil;
                    NSLog(@"[builtin-jit] %@ watchJit timed out after 25s (deadlineUptime=%.3f)", opCopy, deadlineUptime);
                    fprintf(stderr, "[builtin-jit] %s watchJit timed out after 25s (deadlineUptime=%.3f)\n",
                            opCopy.UTF8String ?: "", deadlineUptime);
                    fflush(stderr);
                    if (deadlineUptime <= 0.0 && !MCProcessIsTraced() &&
                        sc.requestIdentifier &&
                        [extObj respondsToSelector:@selector(cancelExtensionRequestWithIdentifier:)]) {
                        NSLog(@"[builtin-jit] cancelling hung interactive helper request %@ to release 127.0.0.1:51821",
                              sc.requestIdentifier);
                        [extObj cancelExtensionRequestWithIdentifier:sc.requestIdentifier];
                    }
                    finishCall(NO, MCLoc(@"激活 JIT 超时（25秒）。请检查：1) 是否已开启 LocalDevVPN 回环通道；2) 系统「开发者模式」是否已打开；3) 配对文件是否与本机当前系统匹配。",
                                         @"JIT activation timed out (25s). Verify LocalDevVPN loopback is ON, Developer Mode is enabled, and the pairing file matches this device."), YES, YES);
                }
            });
            dispatch_resume(timer);
        }

        [extObj beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID * _Nullable requestIdentifier) {
            dispatch_async(selfStrong.handshakeQueue, ^{
                MCBuiltinJITManager *ss = weakSelf;
                MCActiveHelperCall *sc = weakCall;
                if (!requestIdentifier) {
                    if (sc && !sc.finished) {
                        finishCall(NO, MCLoc(@"无法启动 MachBoxJITHelper 扩展进程。请确认未使用禁止多扩展的重签工具，或改用外部 StikDebug。",
                                             @"Failed to start MachBoxJITHelper extension process."), YES, YES);
                    }
                    return;
                }
                if (sc) {
                    sc.requestIdentifier = requestIdentifier;
                }
                if (!sc || sc.finished) {
                    if ([opCopy isEqualToString:@"enable"]) {
                        MCActiveHelperCall *retainedCall = sc;
                        NSLog(@"[builtin-jit] late requestIdentifier after enable finished; deferring fallback cancel (+3.0s)");
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                                       selfStrong.handshakeQueue, ^{
                            if (retainedCall && retainedCall.detached) return;
                            if (!MCProcessIsTraced() &&
                                [extObj respondsToSelector:@selector(cancelExtensionRequestWithIdentifier:)]) {
                                NSLog(@"[builtin-jit] delayed +3.0s cancel for late enable requestIdentifier");
                                [extObj cancelExtensionRequestWithIdentifier:requestIdentifier];
                            }
                        });
                    } else if (!MCProcessIsTraced() &&
                               [extObj respondsToSelector:@selector(cancelExtensionRequestWithIdentifier:)]) {
                        [extObj cancelExtensionRequestWithIdentifier:requestIdentifier];
                    }
                    return;
                }
                int32_t extPid = [extObj pidForRequestIdentifier:requestIdentifier];
                NSLog(@"[builtin-jit] %@ started %@ (pid=%d)", operation, identifier, extPid);
                if (ss && onStatus) {
                    NSString *statusMsg = [NSString stringWithFormat:
                        MCLoc(@"内置 StikJIT 助手运行中 (PID %d)，正在连接回环 VPN 并挂载 DDI...",
                              @"Built-in StikJIT helper running (PID %d), connecting via loopback VPN..."),
                        extPid];
                    [ss dispatchStatus:onStatus message:statusMsg requestState:sc.requestState];
                }
            });
        }];
    };

    dispatch_async(self.handshakeQueue, work);
}

- (void)sendHelperRequestDict:(NSDictionary *)reqDict
                     operation:(NSString *)operation
                      onStatus:(void (^ _Nullable)(NSString *status))onStatus
               watchJitBecome1:(BOOL)watchJit
                deadlineUptime:(double)deadlineUptime
                    completion:(void (^)(BOOL ok, NSString *message))completion {
    [self sendHelperRequestDict:reqDict
                      operation:operation
                   requestState:nil
                       onStatus:onStatus
                watchJitBecome1:watchJit
                 deadlineUptime:deadlineUptime
              completionOnQueue:NO
                     completion:completion];
}

- (void)sendHelperRequestDict:(NSDictionary *)reqDict
                     operation:(NSString *)operation
                      onStatus:(void (^ _Nullable)(NSString *status))onStatus
               watchJitBecome1:(BOOL)watchJit
                    completion:(void (^)(BOOL ok, NSString *message))completion {
    [self sendHelperRequestDict:reqDict
                      operation:operation
                   requestState:nil
                       onStatus:onStatus
                watchJitBecome1:watchJit
                 deadlineUptime:0.0
              completionOnQueue:NO
                     completion:completion];
}

- (void)prepareDeviceWithCompletion:(void (^)(BOOL ok, NSString *message))completion {
    MCJITRequestState *reqState = [MCJITRequestState new];
    dispatch_async(self.handshakeQueue, ^{
        NSData *pairingData = MCKeychainLoadJitPairingData();
        if (!pairingData.length) {
            [self settleRequestState:reqState
                                  ok:NO
                             message:MCLoc(@"尚未保存配对文件，请先完成「iOS 27 本机配对」或「导入配对文件」。",
                                           @"No pairing file saved in Keychain. Pair on-device (iOS 27) or import pairingFile.plist first.")
                          completion:completion];
            return;
        }
        NSMutableDictionary *req = [@{
            @"operation": @"prepare",
            @"pairingData": [pairingData base64EncodedStringWithOptions:0],
        } mutableCopy];
        [self attachLocalWireGuardFieldsToRequest:req];
        [self sendHelperRequestDict:req
                          operation:@"prepare"
                       requestState:reqState
                           onStatus:nil
                    watchJitBecome1:NO
                     deadlineUptime:0.0
                  completionOnQueue:NO
                         completion:completion];
    });
}

- (void)resetCachedDDIWithCompletion:(void (^)(BOOL ok, NSString *message))completion {
    MCJITRequestState *reqState = [MCJITRequestState new];
    NSDictionary *req = @{
        @"operation": @"resetDDI",
    };
    [self sendHelperRequestDict:req
                      operation:@"resetDDI"
                   requestState:reqState
                       onStatus:nil
                watchJitBecome1:NO
                 deadlineUptime:0.0
              completionOnQueue:NO
                     completion:completion];
}

- (void)cancelHandshakeLockedWithDelayedExtensionCancel:(BOOL)deferCancel {
    self.handshakeGeneration++;
    void (^abortHandler)(NSString *) = self.activeHandshakeAbortHandler;
    self.activeHandshakeAbortHandler = nil;
    if (abortHandler) {
        abortHandler(@"Cancelled");
    }
    if (self.handshakeTimeoutTimer) {
        dispatch_source_cancel(self.handshakeTimeoutTimer);
        self.handshakeTimeoutTimer = nil;
    }
    NSMutableArray<MCActiveHelperCall *> *toRemove = [NSMutableArray array];
    NSMutableArray<MCActiveHelperCall *> *deferredCalls = [NSMutableArray array];
    for (MCActiveHelperCall *c in [self.activeCalls copy]) {
        if (![c.operation isEqualToString:@"enable"]) continue;
        if (c.jitPollTimer) {
            dispatch_source_cancel(c.jitPollTimer);
            c.jitPollTimer = nil;
        }
        c.finished = YES;
        c.completion = nil;
        if (deferCancel) {
            [deferredCalls addObject:c];
        } else if (!MCProcessIsTraced() &&
                   c.extensionObj && c.requestIdentifier &&
                   [c.extensionObj respondsToSelector:@selector(cancelExtensionRequestWithIdentifier:)]) {
            [c.extensionObj cancelExtensionRequestWithIdentifier:c.requestIdentifier];
        }
        [toRemove addObject:c];
    }
    if (toRemove.count) {
        [self.activeCalls removeObjectsInArray:toRemove];
    }
    if (deferCancel && deferredCalls.count) {
        NSLog(@"[builtin-jit] soft-timeout deferred extension cancel (+3.0s) count=%lu",
              (unsigned long)deferredCalls.count);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       self.handshakeQueue, ^{
            for (MCActiveHelperCall *c in deferredCalls) {
                if (c.detached) continue;
                if (!MCProcessIsTraced() &&
                    c.extensionObj && c.requestIdentifier &&
                    [c.extensionObj respondsToSelector:@selector(cancelExtensionRequestWithIdentifier:)]) {
                    NSLog(@"[builtin-jit] delayed +3.0s fallback cancel for unfinished helper request");
                    [c.extensionObj cancelExtensionRequestWithIdentifier:c.requestIdentifier];
                }
            }
        });
    }
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        MCBuiltinJITManager *ss = weakSelf;
        if (ss && ss.isPairingActive) {
            [ss cancelOnDevicePairing];
        }
    });
}

- (void)cancelHandshakeLocked {
    [self cancelHandshakeLockedWithDelayedExtensionCancel:NO];
}

- (void)cancelCurrentProcessJITHandshake {
    dispatch_async(self.handshakeQueue, ^{
        [self cancelHandshakeLocked];
    });
}

- (void)enableJITForCurrentProcessAttempt:(NSInteger)attempt
                              maxAttempts:(NSInteger)maxAttempts
                               allowRetry:(BOOL)allowRetry
                               generation:(NSUInteger)gen
                           deadlineUptime:(double)deadlineUptime
                             requestState:(MCJITRequestState *)reqState
                               withStatus:(void (^ _Nullable)(NSString *status))onStatus
                        completionOnQueue:(BOOL)completionOnQueue
                               completion:(void (^)(BOOL ok, NSString *message))completion {
    void (^deliverResult)(BOOL, NSString *) = ^(BOOL ok, NSString *msg) {
        if (completionOnQueue) {
            if (completion) completion(ok, msg);
        } else {
            [self settleRequestState:reqState ok:ok message:msg completion:completion];
        }
    };

    if (self.handshakeGeneration != gen || (reqState && [reqState isSettled])) {
        deliverResult(NO, @"Cancelled");
        return;
    }
    if (machbox_is_jit_enabled()) {
        deliverResult(YES, MCLoc(@"当前进程已处于 JIT 就绪状态 (CS_DEBUGGED=1)。",
                                 @"JIT is already active on this process (CS_DEBUGGED=1)."));
        return;
    }
    NSData *pairingData = MCKeychainLoadJitPairingData();
    if (!pairingData.length) {
        deliverResult(NO, MCLoc(@"尚未保存配对文件，请先完成本机配对或导入 pairingFile.plist。",
                                @"Missing pairing file. Please pair on-device or import pairingFile.plist first."));
        return;
    }

    NSMutableDictionary *req = [@{
        @"operation": @"enable",
        @"targetPID": @((int32_t)getpid()),
        @"pairingData": [pairingData base64EncodedStringWithOptions:0],
    } mutableCopy];
    [self attachLocalWireGuardFieldsToRequest:req];

    NSString *jsPath = [NSBundle.mainBundle pathForResource:@"madeira-jit" ofType:@"js"];
    if (jsPath.length) {
        NSData *jsData = [NSData dataWithContentsOfFile:jsPath];
        if (jsData.length) {
            req[@"scriptBase64"] = [jsData base64EncodedStringWithOptions:0];
        }
    }

    [self dispatchStatus:onStatus
                 message:[NSString stringWithFormat:
                     MCLoc(@"正在拉起内置 StikJIT 扩展 (尝试 %ld/%ld)...", @"Launching built-in StikJIT extension (attempt %ld/%ld)..."),
                     (long)attempt, (long)maxAttempts]
            requestState:reqState];

    __weak typeof(self) weakSelf = self;
    [self sendHelperRequestDict:req
                      operation:@"enable"
                   requestState:reqState
                       onStatus:onStatus
                watchJitBecome1:YES
                 deadlineUptime:deadlineUptime
              completionOnQueue:YES
                     completion:^(BOOL ok, NSString *message) {
        MCBuiltinJITManager *ss2 = weakSelf;
        if (!ss2 || ss2.handshakeGeneration != gen || (reqState && [reqState isSettled])) {
            if (completionOnQueue) {
                if (completion) completion(NO, @"Cancelled");
            } else if (ss2) {
                [ss2 settleRequestState:reqState ok:NO message:@"Cancelled" completion:completion];
            } else if (completion) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(NO, @"Cancelled");
                });
            }
            return;
        }
        void (^finishAttempt)(BOOL, NSString *) = ^(BOOL fOk, NSString *fMsg) {
            if (completionOnQueue) {
                if (completion) completion(fOk, fMsg);
            } else {
                [ss2 settleRequestState:reqState ok:fOk message:fMsg completion:completion];
            }
        };
        if (ok || machbox_is_jit_enabled()) {
            finishAttempt(YES, message);
            return;
        }
        if (allowRetry && attempt < maxAttempts && mc_jit_error_is_retryable(message)) {
            double delaySec = 0.6 * (double)(1 << (attempt - 1));
            [ss2 dispatchStatus:onStatus
                        message:[NSString stringWithFormat:
                            MCLoc(@"内置 JIT 隧道重试中 (%.1fs 后第 %ld/%ld 次)...", @"Retrying JIT tunnel in %.1fs (attempt %ld/%ld)..."),
                            delaySec, (long)(attempt + 1), (long)maxAttempts]
                   requestState:reqState];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)),
                           ss2.handshakeQueue, ^{
                MCBuiltinJITManager *ss3 = weakSelf;
                if (!ss3) {
                    if (completion) {
                        if (completionOnQueue) {
                            completion(NO, @"Cancelled");
                        } else {
                            dispatch_async(dispatch_get_main_queue(), ^{
                                completion(NO, @"Cancelled");
                            });
                        }
                    }
                    return;
                }
                if (ss3.handshakeGeneration != gen || (reqState && [reqState isSettled])) {
                    if (completionOnQueue) {
                        if (completion) completion(NO, @"Cancelled");
                    } else {
                        [ss3 settleRequestState:reqState ok:NO message:@"Cancelled" completion:completion];
                    }
                    return;
                }
                [ss3 enableJITForCurrentProcessAttempt:(attempt + 1)
                                           maxAttempts:maxAttempts
                                            allowRetry:allowRetry
                                            generation:gen
                                        deadlineUptime:deadlineUptime
                                          requestState:reqState
                                            withStatus:onStatus
                                     completionOnQueue:completionOnQueue
                                            completion:completion];
            });
            return;
        }
        finishAttempt(NO, message);
    }];
}

- (void)enableJITForCurrentProcessAllowRetry:(BOOL)allowRetry
                                  withStatus:(void (^ _Nullable)(NSString *status))onStatus
                                  completion:(void (^)(BOOL ok, NSString *message))completion {
    MCJITRequestState *reqState = [MCJITRequestState new];
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.handshakeQueue, ^{
        MCBuiltinJITManager *strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf cancelHandshakeLockedWithDelayedExtensionCancel:YES];
        const NSUInteger gen = strongSelf.handshakeGeneration;
        strongSelf.activeHandshakeAbortHandler = ^(NSString *reason) {
            MCBuiltinJITManager *ss = weakSelf;
            if (ss) {
                [ss settleRequestState:reqState ok:NO message:(reason ?: @"Cancelled") completion:completion];
            } else if (completion) {
                NSString *reasonCopy = [reason copy] ?: @"Cancelled";
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(NO, reasonCopy);
                });
            }
        };
        void (^finishAllowRetry)(BOOL, NSString *) = ^(BOOL ok, NSString *message) {
            MCBuiltinJITManager *ss = weakSelf;
            if (ss && ss.handshakeGeneration == gen) {
                ss.activeHandshakeAbortHandler = nil;
            }
            if (ss) {
                [ss settleRequestState:reqState ok:ok message:message completion:completion];
            } else if (completion) {
                NSString *msgCopy = [message copy] ?: (ok ? @"OK" : @"Failed");
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(ok, msgCopy);
                });
            }
        };
        if (allowRetry) {
            [strongSelf enableJITForCurrentProcessAttempt:1
                                               maxAttempts:2
                                                allowRetry:YES
                                                generation:gen
                                            deadlineUptime:0.0
                                              requestState:reqState
                                                withStatus:onStatus
                                         completionOnQueue:YES
                                                completion:finishAllowRetry];
        } else {
            [strongSelf enableJITForCurrentProcessAttempt:1
                                               maxAttempts:1
                                                allowRetry:NO
                                                generation:gen
                                            deadlineUptime:0.0
                                              requestState:reqState
                                                withStatus:onStatus
                                         completionOnQueue:YES
                                                completion:finishAllowRetry];
        }
    });
}

- (void)enableJITForCurrentProcessWithTimeoutMs:(int)timeoutMs
                               latchStaticBlock:(void (^ _Nullable)(void))latchStatic
                                     completion:(void (^)(BOOL ok, NSString *reason))completion {
    if (timeoutMs <= 0) timeoutMs = 3500;
    if (timeoutMs > 10000) timeoutMs = 10000;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.handshakeQueue, ^{
        MCBuiltinJITManager *strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf cancelHandshakeLockedWithDelayedExtensionCancel:YES];
        const NSUInteger gen = strongSelf.handshakeGeneration;
        const double nowUptime = NSProcessInfo.processInfo.systemUptime;
        const double leadSec = (timeoutMs > 400)
            ? (((double)timeoutMs - 250.0) / 1000.0)
            : MAX(0.04, ((double)timeoutMs * 0.5) / 1000.0);
        const double deadlineUptime = nowUptime + leadSec;
        NSLog(@"[builtin-jit] arming handshake timeout=%dms lead=%.3fs deadlineUptime=%.3f (now=%.3f)",
              timeoutMs, leadSec, deadlineUptime, nowUptime);

        __block BOOL handshakeResolved = NO;
        __block BOOL allowLateJitRescue = YES;
        void (^resolveHandshake)(BOOL, NSString *, BOOL) = ^(BOOL ok, NSString *reason, BOOL fromAbort) {
            MCBuiltinJITManager *ss = weakSelf;
            if (!ss || handshakeResolved) return;
            if (!fromAbort && ss.handshakeGeneration != gen) return;
            handshakeResolved = YES;
            if (ss.handshakeGeneration == gen) {
                ss.activeHandshakeAbortHandler = nil;
            }
            if (ss.handshakeTimeoutTimer) {
                dispatch_source_cancel(ss.handshakeTimeoutTimer);
                ss.handshakeTimeoutTimer = nil;
            }
            if (!ok && !fromAbort && allowLateJitRescue && machbox_is_jit_enabled()) {
                ok = YES;
                reason = @"CS_DEBUGGED=1";
            }
            if (!ok && latchStatic) {
                latchStatic();
            }
            if (!fromAbort) {
                // Soft-timeout decoupling: never cancel the extension synchronously on handshake completion/timeout
                // to prevent pkd SIGKILL while ptrace is attached; defer fallback cleanup by +3.0s.
                [ss cancelHandshakeLockedWithDelayedExtensionCancel:YES];
            }
            NSLog(@"[builtin-jit] handshake resolved ok=%d reason=%@ gen=%lu fromAbort=%d",
                  ok ? 1 : 0, reason ?: @"", (unsigned long)gen, fromAbort ? 1 : 0);
            if (completion) {
                NSString *reasonCopy = [reason copy] ?: @"done";
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(ok, reasonCopy);
                });
            }
        };

        strongSelf.activeHandshakeAbortHandler = ^(NSString *reason) {
            resolveHandshake(NO, reason ?: @"Cancelled", YES);
        };

        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, strongSelf.handshakeQueue);
        strongSelf.handshakeTimeoutTimer = timer;
        dispatch_source_set_timer(timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)timeoutMs * NSEC_PER_MSEC),
                                  DISPATCH_TIME_FOREVER,
                                  (uint64_t)(10 * NSEC_PER_MSEC));
        dispatch_source_set_event_handler(timer, ^{
            resolveHandshake(NO, @"timeout", NO);
        });
        dispatch_resume(timer);

#if TARGET_OS_SIMULATOR
        const char *simDiag = getenv("BB_SIM_STAGE2C_DIAG");
        if (simDiag && simDiag[0] == '1') {
            /* Simulator diagnostic path: simulate an unresponsive helper so the full timeoutMs
             * (default 3500 ms) dispatch_source_t timer fires cleanly, latches STATIC, defers cancel (+3.0s),
             * and rejects a late response. */
            allowLateJitRescue = NO;
            MCActiveHelperCall *simCall = [MCActiveHelperCall new];
            simCall.operation = @"enable";
            [strongSelf.activeCalls addObject:simCall];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeoutMs + 250) * NSEC_PER_MSEC),
                           strongSelf.handshakeQueue, ^{
                BOOL rejected = (weakSelf.handshakeGeneration != gen || handshakeResolved);
                simCall.detached = YES;
                NSLog(@"[builtin-jit] late response after timeout rejected=%d detached=%d",
                      rejected ? 1 : 0, simCall.detached ? 1 : 0);
                resolveHandshake(YES, @"late-response-should-be-ignored", NO);
            });
            return;
        }
#endif

        [strongSelf enableJITForCurrentProcessAttempt:1
                                          maxAttempts:1
                                           allowRetry:NO
                                           generation:gen
                                       deadlineUptime:deadlineUptime
                                         requestState:nil
                                           withStatus:nil
                                    completionOnQueue:YES
                                           completion:^(BOOL ok, NSString *message) {
            resolveHandshake(ok || machbox_is_jit_enabled(), message ?: @"done", NO);
        }];
    });
}

- (void)enableJITForCurrentProcessWithStatus:(void (^ _Nullable)(NSString *status))onStatus
                                  completion:(void (^)(BOOL ok, NSString *message))completion {
    [self enableJITForCurrentProcessAllowRetry:YES withStatus:onStatus completion:completion];
}

- (void)prepareRemoteDeviceAtAddress:(NSString *)ipAddress
                             rsdPort:(uint16_t)rsdPort
                         pairingData:(NSData *)pairingData
                          completion:(void (^)(BOOL ok, NSString *message))completion {
    MCJITRequestState *reqState = [MCJITRequestState new];
    NSString *ipCopy = [ipAddress copy];
    NSData *pairCopy = [pairingData copy];
    dispatch_async(self.handshakeQueue, ^{
        if (!ipCopy.length || !pairCopy.length) {
            [self settleRequestState:reqState
                                  ok:NO
                             message:MCLoc(@"缺少对端设备 IP 或配对文件。", @"Missing peer IP address or pairing data.")
                          completion:completion];
            return;
        }
        NSDictionary *req = @{
            @"operation": @"prepare",
            @"pairingData": [pairCopy base64EncodedStringWithOptions:0],
            @"deviceAddress": ipCopy,
            @"rsdPort": @(rsdPort ?: 49152),
        };
        [self sendHelperRequestDict:req
                          operation:@"prepare_peer"
                       requestState:reqState
                           onStatus:nil
                    watchJitBecome1:NO
                     deadlineUptime:0.0
                  completionOnQueue:NO
                         completion:completion];
    });
}

- (void)enableJITForRemotePID:(int32_t)pid
                      address:(NSString *)ipAddress
                      rsdPort:(uint16_t)rsdPort
                  pairingData:(NSData *)pairingData
                     onStatus:(void (^ _Nullable)(NSString *status))onStatus
                   completion:(void (^)(BOOL ok, NSString *message))completion {
    MCJITRequestState *reqState = [MCJITRequestState new];
    NSString *ipCopy = [ipAddress copy];
    NSData *pairCopy = [pairingData copy];
    dispatch_async(self.handshakeQueue, ^{
        if (pid <= 0 || !ipCopy.length || !pairCopy.length) {
            [self settleRequestState:reqState
                                  ok:NO
                             message:MCLoc(@"对端 PID、IP 或配对文件无效。", @"Invalid peer PID, IP address, or pairing file.")
                          completion:completion];
            return;
        }
        NSMutableDictionary *req = [@{
            @"operation": @"enable",
            @"targetPID": @(pid),
            @"pairingData": [pairCopy base64EncodedStringWithOptions:0],
            @"deviceAddress": ipCopy,
            @"rsdPort": @(rsdPort ?: 49152),
        } mutableCopy];
        NSString *jsPath = [NSBundle.mainBundle pathForResource:@"madeira-jit" ofType:@"js"];
        if (jsPath.length) {
            NSData *jsData = [NSData dataWithContentsOfFile:jsPath];
            if (jsData.length) {
                req[@"scriptBase64"] = [jsData base64EncodedStringWithOptions:0];
            }
        }
        [self dispatchStatus:onStatus
                     message:[NSString stringWithFormat:
                         MCLoc(@"正在通过局域网 (%@) 拉起内置 StikJIT 助手 (目标 PID %d)...",
                               @"Attaching remote PID %d over LAN (%@)..."),
                         ipCopy, pid]
                requestState:reqState];
        [self sendHelperRequestDict:req
                          operation:@"enable_peer"
                       requestState:reqState
                           onStatus:onStatus
                    watchJitBecome1:NO
                     deadlineUptime:0.0
                  completionOnQueue:NO
                         completion:completion];
    });
}

static BOOL mc_is_legacy_lockdown_plist(NSData *data) {
    if (!data.length) return NO;
    id parsed = [NSPropertyListSerialization propertyListWithData:data
                                                          options:NSPropertyListImmutable
                                                           format:NULL
                                                            error:nil];
    if (![parsed isKindOfClass:NSDictionary.class]) return NO;
    NSDictionary *dict = (NSDictionary *)parsed;
    BOOL hasLockdown = (dict[@"DeviceCertificate"] != nil || dict[@"HostCertificate"] != nil);
    BOOL hasPublicKey = (dict[@"public_key"] != nil);
    return hasLockdown && !hasPublicKey;
}

- (nullable NSData *)readValidatedPairingDataFromURL:(NSURL *)url error:(NSError * _Nullable * _Nullable)outError {
    if (!url) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"MCBuiltinJIT" code:1 userInfo:@{
                NSLocalizedDescriptionKey: MCLoc(@"无效的文件路径。", @"Invalid file URL.")
            }];
        }
        return nil;
    }
    BOOL accessed = [url startAccessingSecurityScopedResource];
    NSError *readErr = nil;
    NSData *data = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:&readErr];
    if (accessed) {
        [url stopAccessingSecurityScopedResource];
    }
    if (!data.length) {
        if (outError) *outError = readErr ?: [NSError errorWithDomain:@"MCBuiltinJIT" code:2 userInfo:@{
            NSLocalizedDescriptionKey: MCLoc(@"无法读取配对文件内容。", @"Could not read pairing file.")
        }];
        return nil;
    }
    NSError *plistErr = nil;
    id parsed = [NSPropertyListSerialization propertyListWithData:data
                                                          options:NSPropertyListImmutable
                                                           format:NULL
                                                            error:&plistErr];
    if (![parsed isKindOfClass:NSDictionary.class]) {
        if (outError) {
            *outError = plistErr ?: [NSError errorWithDomain:@"MCBuiltinJIT" code:3 userInfo:@{
                NSLocalizedDescriptionKey: MCLoc(@"所选文件不是合法的 Apple 配对文件 (.plist / .mobiledevicepairing)。",
                                                 @"Selected file is not a valid Apple pairing property list.")
            }];
        }
        return nil;
    }
    if (mc_is_legacy_lockdown_plist(data)) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"MCBuiltinJIT" code:5 userInfo:@{
                NSLocalizedDescriptionKey: MCLoc(@"所选文件为旧版 Lockdown 配对文件（缺少 public_key），与 iOS 27 内置 StikJIT 不兼容。请改用「📱 iOS 27 本机配对」生成新版配对文件。",
                                                 @"Legacy Lockdown pairing file (missing public_key) is incompatible with iOS 27 Built-in StikJIT. Use On-Device Pairing instead.")
            }];
        }
        return nil;
    }
    return data;
}

- (BOOL)importPairingFileFromURL:(NSURL *)url error:(NSError * _Nullable * _Nullable)outError {
    NSData *data = [self readValidatedPairingDataFromURL:url error:outError];
    if (!data.length) return NO;
    if (!MCKeychainSaveJitPairingData(data)) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"MCBuiltinJIT" code:4 userInfo:@{
                NSLocalizedDescriptionKey: MCLoc(@"无法将配对文件保存到系统钥匙串。",
                                                 @"Failed to save pairing file in Keychain.")
            }];
        }
        return NO;
    }
    return YES;
}

BOOL MCBuiltinJITImportStagedPairingIfPresent(void) {
    NSData *existing = MCKeychainLoadJitPairingData();
    if (mc_is_legacy_lockdown_plist(existing)) {
        MCKeychainClearJitPairingData();
        fprintf(stderr, "[JITDIAG] purged incompatible legacy Lockdown pairing from Keychain (missing public_key)\n");
        fflush(stderr);
    }
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!docs.length) return NO;
    NSString *stagedPath = [docs stringByAppendingPathComponent:@"pairingFile.plist"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:stagedPath]) return NO;
    NSData *raw = [NSData dataWithContentsOfFile:stagedPath];
    if (mc_is_legacy_lockdown_plist(raw)) {
        [fm removeItemAtPath:stagedPath error:nil];
        fprintf(stderr, "[JITDIAG] rejected legacy Lockdown Documents/pairingFile.plist (missing public_key, unlinked)\n");
        fflush(stderr);
        return NO;
    }
    NSURL *url = [NSURL fileURLWithPath:stagedPath];
    NSError *err = nil;
    BOOL ok = [[MCBuiltinJITManager shared] importPairingFileFromURL:url error:&err];
    [fm removeItemAtPath:stagedPath error:nil];
    if (ok) {
        fprintf(stderr, "[JITDIAG] imported staged Documents/pairingFile.plist into Keychain (unlinked)\n");
        fflush(stderr);
    } else {
        fprintf(stderr, "[JITDIAG] staged Documents/pairingFile.plist import failed (%s) (unlinked)\n",
                err ? err.localizedDescription.UTF8String : "unknown");
        fflush(stderr);
    }
    return ok;
}

#pragma mark - iOS 27 On-Device Pairing

#if MC_RPPAIRING_ACTIVE

static void mc_rppairing_pin_cb(const char *pin, void *ctx) {
    (void)ctx;
    if (!pin) return;
    NSString *code = [NSString stringWithUTF8String:pin];
    if (!code.length) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [[MCBuiltinJITManager shared] handlePairingPin:code];
    });
}

static void mc_rppairing_dns_cb(DNSServiceRef sdRef,
                                DNSServiceFlags flags,
                                DNSServiceErrorType errorCode,
                                const char *name,
                                const char *regtype,
                                const char *domain,
                                void *context) {
    (void)sdRef; (void)flags; (void)name; (void)regtype; (void)domain; (void)context;
    if (errorCode != kDNSServiceErr_NoError) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[MCBuiltinJITManager shared] handleDnsAdvertisingError:errorCode];
        });
    }
}

static NSString * _Nullable mc_take_rppairing_string(char *cstr) {
    if (!cstr) return nil;
    NSString *s = [NSString stringWithUTF8String:cstr];
    const MCRPPairingAPI *api = mc_rppairing_api(NULL);
    if (api && api->string_free_fn) {
        api->string_free_fn(cstr);
    }
    return s;
}

- (void)emitPairingState:(MCPairingState)state pin:(nullable NSString *)pin detail:(nullable NSString *)detail {
    self.pairingState = state;
    self.currentPairingPin = pin;
    if (self.pairingHandler) {
        self.pairingHandler(state, pin, detail);
    }
}

- (void)requestPairingNotifications {
    [[UNUserNotificationCenter currentNotificationCenter]
        requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound)
                      completionHandler:^(__unused BOOL granted, __unused NSError * _Nullable err) {}];
}

- (void)postPairingNotificationWithTitle:(NSString *)title body:(NSString *)body {
    UNMutableNotificationContent *content = [UNMutableNotificationContent new];
    content.title = title;
    content.body = body;
    content.sound = [UNNotificationSound defaultSound];
    NSString *ident = [NSString stringWithFormat:@"machbox.pairing.%@", NSUUID.UUID.UUIDString];
    UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:ident content:content trigger:nil];
    [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:req withCompletionHandler:nil];
}

- (NSString * _Nullable)bgPairingTaskIdentifier {
    NSArray *permitted = [NSBundle.mainBundle objectForInfoDictionaryKey:@"BGTaskSchedulerPermittedIdentifiers"];
    if (![permitted isKindOfClass:NSArray.class]) return nil;
    for (id item in permitted) {
        if ([item isKindOfClass:NSString.class] && [item hasSuffix:@".pairing.*"]) {
            NSString *prefix = [item substringToIndex:[item length] - 1];
            return [prefix stringByAppendingString:@"session"];
        }
    }
    return nil;
}

- (void)beginPairingBackground {
    __weak typeof(self) weakSelf = self;
    self.rpBgGrace = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"MachBox pairing"
                                                               expirationHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            MCBuiltinJITManager *ss = weakSelf;
            if (!ss) return;
            if (!ss.rpContinuedTask && ss.isPairingActive) {
                [ss cancelOnDevicePairingWithFailureReason:
                    MCLoc(@"后台配对等待时间耗尽。请点击本机配对后立即前往设置完成配对。",
                          @"Background pairing time expired. Open Settings promptly after starting pairing.")];
            }
            [ss endPairingGrace];
        });
    }];

    self.rpBgLimited = NO;
    Class reqCls = NSClassFromString(@"BGContinuedProcessingTaskRequest");
    NSString *ident = [self bgPairingTaskIdentifier];
    BOOL ios26Plus = NO;
    if (@available(iOS 26.0, *)) {
        ios26Plus = YES;
    }
    if (!reqCls || !ident.length || !ios26Plus) {
        self.rpBgLimited = YES;
        return;
    }

    if (![self.rpRegisteredId isEqualToString:ident]) {
        BOOL ok = [[BGTaskScheduler sharedScheduler] registerForTaskWithIdentifier:ident
                                                                        usingQueue:dispatch_get_main_queue()
                                                                     launchHandler:^(BGTask * _Nonnull task) {
            MCBuiltinJITManager *ss = weakSelf;
            if (!ss || !ss.isPairingActive) {
                [task setTaskCompletedWithSuccess:NO];
                return;
            }
            ss.rpContinuedTask = task;
            if ([task respondsToSelector:@selector(updateTitle:subtitle:)] && ss.currentPairingPin.length) {
                [task updateTitle:[NSString stringWithFormat:@"MachBox 配对码 %@", ss.currentPairingPin]
                         subtitle:@"请在「设置 › 开发者模式」中输入此配对码"];
            }
            task.expirationHandler = ^{
                dispatch_async(dispatch_get_main_queue(), ^{
                    ss.rpContinuedTask = nil;
                    [ss cancelOnDevicePairingWithFailureReason:
                        MCLoc(@"iOS 在后台结束了配对保活任务，请重试。",
                              @"iOS ended the background pairing task. Please try again.")];
                });
            };
        }];
        if (!ok) {
            self.rpBgLimited = YES;
            return;
        }
        self.rpRegisteredId = ident;
    }

    id request = [[reqCls alloc] initWithIdentifier:ident
                                              title:MCLoc(@"正在等待 MachBox 本机配对", @"Waiting for MachBox Pairing")
                                           subtitle:MCLoc(@"设置 › 隐私与安全性 › 开发者模式 › 与 MachBox 配对",
                                                          @"Settings › Privacy & Security › Developer Mode › Pair with MachBox")];
    if ([request respondsToSelector:@selector(setStrategy:)]) {
        [request setStrategy:1]; // fail strategy
    }
    NSError *submitErr = nil;
    if (![[BGTaskScheduler sharedScheduler] submitTaskRequest:request error:&submitErr]) {
        self.rpBgLimited = YES;
        NSLog(@"[jit-pairing] BGContinuedProcessingTask submit skipped: %@", submitErr.localizedDescription);
    }
}

- (void)endPairingBackgroundSuccess:(BOOL)success {
    if (self.rpContinuedTask) {
        if ([self.rpContinuedTask respondsToSelector:@selector(setTaskCompletedWithSuccess:)]) {
            [(BGTask *)self.rpContinuedTask setTaskCompletedWithSuccess:success];
        }
        self.rpContinuedTask = nil;
    }
    [self endPairingGrace];
}

- (void)endPairingGrace {
    if (self.rpBgGrace != UIBackgroundTaskInvalid) {
        [UIApplication.sharedApplication endBackgroundTask:self.rpBgGrace];
        self.rpBgGrace = UIBackgroundTaskInvalid;
    }
}

- (BOOL)publishPairingService:(MadeiraRPPairing *)session {
    const MCRPPairingAPI *api = mc_rppairing_api(NULL);
    if (!api) return NO;
    TXTRecordRef txt;
    TXTRecordCreate(&txt, 0, NULL);
    size_t count = api->txt_count_fn(session);
    for (size_t i = 0; i < count; i++) {
        const char *k = api->txt_key_fn(session, i);
        const char *v = api->txt_value_fn(session, i);
        if (k && v) {
            size_t len = strlen(v);
            uint8_t ulen = (len > 255) ? 255 : (uint8_t)len;
            TXTRecordSetValue(&txt, k, ulen, v);
        }
    }

    DNSServiceRef dnsRef = NULL;
    uint16_t netPort = htons(api->port_fn(session));
    DNSServiceErrorType err = DNSServiceRegister(
        &dnsRef,
        0,
        0,
        api->service_name_fn(session),
        "_remotepairing-pairable-host._tcp",
        NULL,
        NULL,
        netPort,
        TXTRecordGetLength(&txt),
        TXTRecordGetBytesPtr(&txt),
        mc_rppairing_dns_cb,
        NULL);
    TXTRecordDeallocate(&txt);

    if (err != kDNSServiceErr_NoError || !dnsRef) {
        [self handleDnsAdvertisingError:err];
        return NO;
    }
    DNSServiceSetDispatchQueue(dnsRef, dispatch_get_main_queue());
    self.rpDnsRef = dnsRef;
    return YES;
}

- (void)stopPairingAdvertising {
    if (self.rpDnsRef) {
        DNSServiceRefDeallocate(self.rpDnsRef);
        self.rpDnsRef = NULL;
    }
}

- (void)handleDnsAdvertisingError:(DNSServiceErrorType)err {
    if (!self.isPairingActive) return;
    NSString *msg = (err == kDNSServiceErr_PolicyDenied)
        ? MCLoc(@"需要授予「本地网络」权限以发布本机配对广播，请在系统设置 › App › MachBox 中开启后重试。",
                @"Local Network permission is required. Enable it in Settings › Apps › MachBox and retry.")
        : [NSString stringWithFormat:
            MCLoc(@"无法广播本机配对服务 (dns_sd=%d)。请确保已开启 Wi-Fi 后重试。",
                  @"Could not advertise pairing service (dns_sd=%d). Ensure Wi-Fi is ON and retry."), (int)err];
    [self cancelOnDevicePairingWithFailureReason:msg];
}

- (void)handlePairingPin:(NSString *)pin {
    if (!self.isPairingActive) return;
    NSString *detail = MCLoc(@"请在弹出的配对框或开发者模式中输入此 6 位 PIN 码",
                             @"Enter this 6-digit PIN code in Settings to finish pairing.");
    [self emitPairingState:MCPairingStatePin pin:pin detail:detail];

    if ([self.rpContinuedTask respondsToSelector:@selector(updateTitle:subtitle:)]) {
        [self.rpContinuedTask updateTitle:[NSString stringWithFormat:@"MachBox 配对码 %@", pin]
                                 subtitle:MCLoc(@"设置 › 隐私与安全性 › 开发者模式 › 与 MachBox 配对",
                                                @"Settings › Privacy & Security › Developer Mode › Pair with MachBox")];
    }
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        [self postPairingNotificationWithTitle:[NSString stringWithFormat:@"MachBox 配对码: %@", pin]
                                          body:MCLoc(@"回到系统设置输入该 6 位数字即可完成免电脑配对。",
                                                     @"Enter this 6-digit code in Settings to complete pairing.")];
    }
}

- (void)finishPairingWithStatus:(int32_t)status
                           data:(nullable NSData *)data
                     deviceName:(nullable NSString *)deviceName
                   errorMessage:(nullable NSString *)errMsg {
    const MCRPPairingAPI *api = mc_rppairing_api(NULL);
    if (self.rpSession) {
        if (api && api->free_fn) {
            api->free_fn(self.rpSession);
        }
        self.rpSession = NULL;
    }
    [self stopPairingAdvertising];
    if (self.rpDeadlineTimer) {
        dispatch_source_cancel(self.rpDeadlineTimer);
        self.rpDeadlineTimer = nil;
    }

    if (status == 0 && data.length) {
        NSString *peerId = self.rpSavePeerId;
        self.rpSavePeerId = nil;
        BOOL saved = peerId.length ? MCKeychainSavePeerJitPairingData(peerId, data) : MCKeychainSaveJitPairingData(data);
        if (saved) {
            NSString *dev = deviceName.length ? deviceName : MCLoc(@"目标设备", @"device");
            [self postPairingNotificationWithTitle:MCLoc(@"MachBox 无线配对成功", @"MachBox Paired")
                                              body:(peerId.length
                                                    ? MCLoc(@"已保存对端设备配对证书，现在可一键为对方开启 JIT。",
                                                            @"Saved peer pairing in Keychain. Ready to enable JIT for peer.")
                                                    : MCLoc(@"已保存配对证书到钥匙串，请切回 MachBox 开启 JIT。",
                                                            @"Pairing saved to Keychain. Return to MachBox to enable JIT."))];
            [self endPairingBackgroundSuccess:YES];
            [self emitPairingState:MCPairingStatePaired
                               pin:nil
                            detail:[NSString stringWithFormat:MCLoc(@"已完成配对 (%@)", @"Paired with %@"), dev]];
        } else {
            [self endPairingBackgroundSuccess:NO];
            [self emitPairingState:MCPairingStateFailed
                               pin:nil
                            detail:MCLoc(@"配对成功但写入钥匙串失败。", @"Pairing succeeded but saving to Keychain failed.")];
        }
    } else if (status == 2) {
        self.rpSavePeerId = nil;
        [self endPairingBackgroundSuccess:NO];
        if (self.pairingState != MCPairingStateFailed) {
            [self emitPairingState:MCPairingStateIdle pin:nil detail:MCLoc(@"已取消配对", @"Pairing cancelled")];
        }
    } else {
        self.rpSavePeerId = nil;
        [self endPairingBackgroundSuccess:NO];
        NSString *msg = errMsg.length
            ? [NSString stringWithFormat:MCLoc(@"配对失败：%@", @"Pairing failed: %@"), errMsg]
            : MCLoc(@"配对失败，请确认 Wi-Fi 开启并重试。", @"Pairing failed. Check Wi-Fi and try again.");
        [self emitPairingState:MCPairingStateFailed pin:nil detail:msg];
    }
}

- (void)cancelOnDevicePairingWithFailureReason:(nullable NSString *)reason {
    if (self.rpDeadlineTimer) {
        dispatch_source_cancel(self.rpDeadlineTimer);
        self.rpDeadlineTimer = nil;
    }
    if (!self.rpSession) {
        self.rpSavePeerId = nil;
        if (reason.length) {
            [self emitPairingState:MCPairingStateFailed pin:nil detail:reason];
        } else {
            [self emitPairingState:MCPairingStateIdle pin:nil detail:nil];
        }
        return;
    }
    const MCRPPairingAPI *api = mc_rppairing_api(NULL);
    if (api && api->cancel_fn) {
        api->cancel_fn(self.rpSession);
    }
    [self stopPairingAdvertising];
    if (reason.length) {
        [self emitPairingState:MCPairingStateFailed pin:nil detail:reason];
    } else {
        [self emitPairingState:MCPairingStateIdle pin:nil detail:MCLoc(@"已取消配对", @"Pairing cancelled")];
    }
}

- (void)startOnDevicePairingWithStateHandler:(void (^)(MCPairingState state,
                                                        NSString * _Nullable pin,
                                                        NSString * _Nullable detail))handler {
    [self startOnDevicePairingWithHostName:@"MachBox" saveAsPeerId:nil stateHandler:handler];
}

- (void)startOnDevicePairingWithHostName:(NSString *)hostName
                            saveAsPeerId:(nullable NSString *)peerId
                            stateHandler:(void (^)(MCPairingState state,
                                                   NSString * _Nullable pin,
                                                   NSString * _Nullable detail))handler {
    self.pairingHandler = handler;
    if (!MCBuiltinJITOnDevicePairingSupported()) {
        [self emitPairingState:MCPairingStateFailed
                           pin:nil
                        detail:MCLoc(@"免电脑本机配对仅支持运行 iOS 27+ 的真机。iOS 26 及以下或无权限请使用「导入配对文件」。",
                                     @"On-device pairing requires iOS 27+. On earlier iOS versions, import pairingFile.plist.")];
        return;
    }
    if (self.isPairingActive || self.rpSession != NULL) {
        return;
    }

    NSString *rpLoadErr = nil;
    const MCRPPairingAPI *api = mc_rppairing_api(&rpLoadErr);
    if (!api) {
        [self emitPairingState:MCPairingStateFailed
                           pin:nil
                        detail:rpLoadErr ?: MCLoc(@"本机配对组件不可用。", @"On-device pairing library unavailable.")];
        return;
    }

    NSString *effectiveHost = hostName.length ? hostName : @"MachBox";
    char *newErr = NULL;
    MadeiraRPPairing *sess = api->new_fn(effectiveHost.UTF8String, &newErr);
    if (!sess) {
        NSString *errStr = mc_take_rppairing_string(newErr)
            ?: MCLoc(@"无法启动本机配对监听端口。", @"Failed to start on-device pairing listener.");
        [self emitPairingState:MCPairingStateFailed pin:nil detail:errStr];
        return;
    }

    self.rpSavePeerId = [peerId copy];
    self.rpSession = sess;
    [self requestPairingNotifications];
    if (![self publishPairingService:sess]) {
        api->free_fn(sess);
        self.rpSession = NULL;
        self.rpSavePeerId = nil;
        return;
    }

    [self beginPairingBackground];
    NSString *waitDetail = peerId.length
        ? [NSString stringWithFormat:
            MCLoc(@"请在【另一台目标手机】的「设置 › 隐私与安全性 › 开发者模式」下拉，点击「与 %@ 配对」，并输入本机显示的 6 位 PIN 码。",
                  @"On the TARGET device: open Settings › Privacy & Security › Developer Mode and tap Pair with %@, then enter the 6-digit PIN shown here."),
            effectiveHost]
        : (self.rpBgLimited
            ? [NSString stringWithFormat:
                MCLoc(@"⚠️ 不是去「通用 › VPN与设备管理」点信任！\n"
                      @"① 允许「本地网络」与「通知」（配对瞬间暂关 Shadowrocket 等全局代理，配完再开 WireGuard 回环）；\n"
                      @"② 保持本配对窗口广播开启（切勿上滑关闭 MachBox），切到「设置 › 隐私与安全性 › 拉到最底部『开发者模式』」（后台窗口约 30 秒，请立即前往）；\n"
                      @"③ 点击动态刷出的「与 %@ 配对 (Pair with %@)」并输入上方显示的 6 位 PIN 码。",
                      @"⚠️ NOT in General › VPN & Device Management › Trust!\n"
                      @"(1) Allow Local Network & Notifications; pause global proxy VPNs like Shadowrocket (re-enable WireGuard after pairing).\n"
                      @"(2) Keep this broadcast open (do NOT swipe MachBox closed) and go to Settings › Privacy & Security › Developer Mode (~30s background grace).\n"
                      @"(3) Tap 'Pair with %@' and enter the 6-digit PIN."),
                effectiveHost, effectiveHost]
            : [NSString stringWithFormat:
                MCLoc(@"⚠️ 不是去「通用 › VPN与设备管理」点信任！\n"
                      @"① 允许「本地网络」与「通知」（配对瞬间暂关 Shadowrocket 等全局代理，配完再开 WireGuard 回环）；\n"
                      @"② 保持本配对窗口广播开启（切勿上滑关闭 MachBox），切到「设置 › 隐私与安全性 › 拉到最底部『开发者模式』」；\n"
                      @"③ 点击动态刷出的「与 %@ 配对 (Pair with %@)」并输入上方显示的 6 位 PIN 码。",
                      @"⚠️ NOT in General › VPN & Device Management › Trust!\n"
                      @"(1) Allow Local Network & Notifications; pause global proxy VPNs like Shadowrocket (re-enable WireGuard after pairing).\n"
                      @"(2) Keep this broadcast open (do NOT swipe MachBox closed) and go to Settings › Privacy & Security › Developer Mode.\n"
                      @"(3) Tap 'Pair with %@' and enter the 6-digit PIN."),
                effectiveHost, effectiveHost]);
    [self emitPairingState:MCPairingStateWaiting pin:nil detail:waitDetail];

    __weak typeof(self) weakSelf = self;
    dispatch_source_t rpTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.handshakeQueue);
    self.rpDeadlineTimer = rpTimer;
    dispatch_source_set_timer(rpTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(300 * NSEC_PER_SEC)),
                              DISPATCH_TIME_FOREVER, (uint64_t)NSEC_PER_SEC);
    dispatch_source_set_event_handler(rpTimer, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            MCBuiltinJITManager *ss = weakSelf;
            if (!ss) return;
            if (ss.rpDeadlineTimer == rpTimer) {
                dispatch_source_cancel(rpTimer);
                ss.rpDeadlineTimer = nil;
            }
            [ss cancelOnDevicePairingWithFailureReason:
                MCLoc(@"本机配对超时（5 分钟）。请点击重试并立即打开设置完成配对。",
                      @"On-device pairing timed out after 5 minutes.")];
        });
    });
    dispatch_resume(rpTimer);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        uint8_t *bytes = NULL;
        size_t len = 0;
        char *devC = NULL;
        char *failC = NULL;
        int32_t status = api->accept_fn(sess, mc_rppairing_pin_cb, NULL,
                                        &bytes, &len, &devC, &failC);
        NSData *plistData = (bytes && len > 0) ? [NSData dataWithBytes:bytes length:len] : nil;
        if (bytes) {
            api->bytes_free_fn(bytes, len);
        }
        NSString *devName = mc_take_rppairing_string(devC);
        NSString *failStr = mc_take_rppairing_string(failC);
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf finishPairingWithStatus:status data:plistData deviceName:devName errorMessage:failStr];
        });
    });
}

- (void)cancelOnDevicePairing {
    [self cancelOnDevicePairingWithFailureReason:nil];
}

#else

- (void)startOnDevicePairingWithStateHandler:(void (^)(MCPairingState state,
                                                        NSString * _Nullable pin,
                                                        NSString * _Nullable detail))handler {
    [self startOnDevicePairingWithHostName:@"MachBox" saveAsPeerId:nil stateHandler:handler];
}

- (void)startOnDevicePairingWithHostName:(NSString *)hostName
                            saveAsPeerId:(nullable NSString *)peerId
                            stateHandler:(void (^)(MCPairingState state,
                                                   NSString * _Nullable pin,
                                                   NSString * _Nullable detail))handler {
    (void)hostName; (void)peerId;
    self.pairingHandler = handler;
    self.pairingState = MCPairingStateFailed;
    if (handler) {
        handler(MCPairingStateFailed, nil,
                MCLoc(@"iOS 27 本机免电脑配对仅支持真机（模拟器未链接 libmadeira_rppairing）。请使用真机或直接导入配对文件。",
                      @"On-device pairing is only available on physical devices (not Simulator). Import a pairing file instead."));
    }
}

- (void)cancelOnDevicePairing {
    self.pairingState = MCPairingStateIdle;
    self.currentPairingPin = nil;
    if (self.pairingHandler) {
        self.pairingHandler(MCPairingStateIdle, nil, nil);
    }
}

#endif

#pragma mark - LocalDevVPN Loopback Probe

BOOL MCLocalDevVPNIsInstalled(void) {
    NSURL *u = [NSURL URLWithString:@"localdevvpn://"];
    return u ? [[UIApplication sharedApplication] canOpenURL:u] : NO;
}

NSURL *MCLocalDevVPNConnectURL(void) {
    return [NSURL URLWithString:@"localdevvpn://enable?scheme=machbox"];
}

NSURL *MCLocalDevVPNAppStoreURL(void) {
    return [NSURL URLWithString:@"https://apps.apple.com/app/localdevvpn/id6755608044"];
}

NSString *MCSingBoxLoopbackProfileJSON(void) {
    return @"{\n"
            "  \"log\": {\n"
            "    \"level\": \"info\",\n"
            "    \"timestamp\": true\n"
            "  },\n"
            "  \"inbounds\": [\n"
            "    {\n"
            "      \"type\": \"tun\",\n"
            "      \"tag\": \"loopback-in\",\n"
            "      \"address\": [\n"
            "        \"10.7.0.1/24\"\n"
            "      ],\n"
            "      \"auto_route\": true,\n"
            "      \"strict_route\": false,\n"
            "      \"stack\": \"system\",\n"
            "      \"route_address\": [\n"
            "        \"10.7.0.1/32\"\n"
            "      ]\n"
            "    }\n"
            "  ],\n"
            "  \"outbounds\": [\n"
            "    {\n"
            "      \"type\": \"direct\",\n"
            "      \"tag\": \"direct\"\n"
            "    }\n"
            "  ],\n"
            "  \"route\": {\n"
            "    \"final\": \"direct\",\n"
            "    \"auto_detect_interface\": true\n"
            "  }\n"
            "}\n";
}

NSURL * _Nullable MCWriteSingBoxLoopbackProfileTempFile(void) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"machbox-singbox-loopback.json"];
    NSData *data = [MCSingBoxLoopbackProfileJSON() dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) return nil;
    if (![data writeToFile:path options:NSDataWritingAtomic error:nil]) return nil;
    return [NSURL fileURLWithPath:path];
}

BOOL MCWireGuardIsInstalled(void) {
    NSURL *u = [NSURL URLWithString:@"wireguard://"];
    return u ? [[UIApplication sharedApplication] canOpenURL:u] : NO;
}

NSURL *MCWireGuardAppStoreURL(void) {
    return [NSURL URLWithString:@"https://apps.apple.com/app/wireguard/id1441195209"];
}

NSURL * _Nullable MCWriteWireGuardConfTempFile(NSString *confText) {
    if (!confText.length) return nil;
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"machbox-jit-loopback.conf"];
    NSData *data = [confText dataUsingEncoding:NSUTF8StringEncoding];
    if (![data writeToFile:path options:NSDataWritingAtomic error:nil]) return nil;
    return [NSURL fileURLWithPath:path];
}

NSURL * _Nullable MCWriteLocalWireGuardConfTempFile(NSString *confText) {
    if (!confText.length) return nil;
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"MachBox-LocalJIT.conf"];
    NSData *data = [confText dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) return nil;
    if (![data writeToFile:path options:NSDataWritingAtomic error:nil]) return nil;
    return [NSURL fileURLWithPath:path];
}

- (void)provisionWireGuardRelayFromURL:(NSString *)baseURL
                            completion:(void (^)(BOOL ok, NSString * _Nullable confText, NSString *message))completion {
    NSString *trimmed = [baseURL stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    while ([trimmed hasSuffix:@"/"]) {
        trimmed = [trimmed substringToIndex:trimmed.length - 1];
    }
    if (!trimmed.length) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, nil, MCLoc(@"请输入有效的 WireGuard 中继 HTTP 地址。", @"Enter a valid WireGuard relay URL."));
            });
        }
        return;
    }
    if (![trimmed hasPrefix:@"http://"] && ![trimmed hasPrefix:@"https://"]) {
        trimmed = [@"http://" stringByAppendingString:trimmed];
    }
    NSString *endpointStr = [trimmed containsString:@"/api/"]
        ? trimmed
        : [trimmed stringByAppendingString:@"/api/v1/provision"];
    NSURL *url = [NSURL URLWithString:endpointStr];
    if (!url) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, nil, MCLoc(@"URL 格式无效。", @"Invalid URL format."));
            });
        }
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:8.0];
    req.HTTPMethod = @"GET";
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData * _Nullable data,
                                                                           NSURLResponse * _Nullable response,
                                                                           NSError * _Nullable error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error || !data.length) {
                if (completion) {
                    completion(NO, nil, error.localizedDescription ?: MCLoc(@"中继服务器无响应。", @"Relay server did not respond."));
                }
                return;
            }
            NSInteger status = [(NSHTTPURLResponse *)response statusCode];
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if (![json isKindOfClass:NSDictionary.class] || ![json[@"wg_conf"] isKindOfClass:NSString.class]) {
                NSString *err = [json isKindOfClass:NSDictionary.class] ? [json[@"error"] description] : nil;
                if (completion) {
                    completion(NO, nil, [NSString stringWithFormat:@"HTTP %ld: %@", (long)status, err ?: @"invalid JSON response"]);
                }
                return;
            }
            NSString *conf = json[@"wg_conf"];
            NSString *addr = [json[@"client_address"] isKindOfClass:NSString.class] ? json[@"client_address"] : @"10.7.x.x";
            NSString *ep = [json[@"endpoint"] isKindOfClass:NSString.class] ? json[@"endpoint"] : @"";
            if (completion) {
                completion(YES, conf, [NSString stringWithFormat:
                    MCLoc(@"已获取零凭据 WireGuard 配置 (%@ · %@)", @"Provisioned WireGuard config (%@ · %@)"), addr, ep]);
            }
        });
    }] resume];
}

static NSString * _Nullable mc_ifname_for_ipv4(in_addr_t ip) {
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0 || !list) return nil;
    NSString *found = nil;
    for (struct ifaddrs *cur = list; cur != NULL; cur = cur->ifa_next) {
        if (!cur->ifa_addr || cur->ifa_addr->sa_family != AF_INET || !cur->ifa_name) continue;
        const struct sockaddr_in *sin = (const struct sockaddr_in *)cur->ifa_addr;
        if (sin->sin_addr.s_addr == ip) {
            found = [NSString stringWithUTF8String:cur->ifa_name];
            break;
        }
    }
    freeifaddrs(list);
    return found;
}

#include "builtin_jit_utun.h"

static NSString * _Nullable mc_find_active_utun_with_ipv4(const char *ipStr) {
    struct in_addr target;
    BOOL haveExact = (ipStr && ipStr[0] && inet_pton(AF_INET, ipStr, &target) == 1);
    uint32_t exactHost = haveExact ? ntohl(target.s_addr) : 0u;
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0 || !list) return nil;

    MCUtunIfEntry entries[128];
    size_t count = 0;
    for (struct ifaddrs *cur = list; cur != NULL && count < 128; cur = cur->ifa_next) {
        if (!cur->ifa_name) continue;
        MCUtunIfEntry *e = &entries[count++];
        e->name = cur->ifa_name;
        e->flags = cur->ifa_flags;
        e->family = cur->ifa_addr ? cur->ifa_addr->sa_family : -1;
        e->ipv4_host = 0u;
        if (e->family == AF_INET) {
            const struct sockaddr_in *sin = (const struct sockaddr_in *)cur->ifa_addr;
            e->ipv4_host = ntohl(sin->sin_addr.s_addr);
        }
    }

    /* v0.7.0-fix4: strictly reject Shadowrocket/Clash 198.18.0.0/15 Fake-IP TUN,
     * Tailscale/CGNAT 100.64.0.0/10, pure IPv6 link-local utun, and indiscriminate
     * p2p/running/up blind fallbacks. Only exact configured IP or 10.7.0.0/24 /
     * 172.18.0.0/16 StikJIT/LocalDevVPN subnets qualify as active loopback. */
    MCUtunPickResult pick = mc_utun_pick_loopback_index(entries, count, haveExact ? 1 : 0, exactHost);
    NSString *exactMatch = (pick.exact_idx >= 0) ? [NSString stringWithUTF8String:entries[pick.exact_idx].name] : nil;
    NSString *subnetMatch = (pick.subnet_idx >= 0) ? [NSString stringWithUTF8String:entries[pick.subnet_idx].name] : nil;
    NSString *found = (pick.picked_idx >= 0) ? [NSString stringWithUTF8String:entries[pick.picked_idx].name] : nil;
    freeifaddrs(list);

    if (found.length || pick.skipped_proxy_count > 0 || pick.skipped_cgnat_count > 0) {
        fprintf(stderr,
                "[JITDIAG] utun candidate: exact=%s subnet=%s skipped_proxy=%d skipped_cgnat=%d skipped_nonv4=%d skipped_otherv4=%d -> picked=%s\n",
                exactMatch ? exactMatch.UTF8String : "-",
                subnetMatch ? subnetMatch.UTF8String : "-",
                pick.skipped_proxy_count,
                pick.skipped_cgnat_count,
                pick.skipped_non_v4_count,
                pick.skipped_other_v4_count,
                found ? found.UTF8String : "(none)");
        fflush(stderr);
    }
    return found;
}

BOOL MCBuiltinJITHasActiveLoopbackUtun(NSString * _Nullable * _Nullable outIfName) {
    NSString *ifname = mc_find_active_utun_with_ipv4("10.7.0.2");
    if (outIfName) {
        *outIfName = ifname;
    }
    return (ifname.length > 0);
}

- (void)probeLoopbackWithCompletion:(void (^)(MCLoopbackStatus status, NSString *detail))completion {
    BOOL localWgMode = self.isLocalWireGuardEnabled;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        MCLoopbackStatus outStatus = MCLoopbackStatusNotConnected;
        NSString *outDetail = MCLoc(@"回环 VPN 未连接", @"Loopback VPN not connected");

        if (localWgMode) {
            // Strictly zero-bind preflight: NEVER touch 10.7.0.1:62078 TCP before MachBoxJITHelper
            // binds 127.0.0.1:51821, or WireGuard triggers a 5.0s REKEY_TIMEOUT blackout.
            NSString *localUtun = nil;
            if (MCBuiltinJITHasActiveLoopbackUtun(&localUtun)) {
                outStatus = MCLoopbackStatusConnected;
                outDetail = [NSString stringWithFormat:
                    MCLoc(@"已就绪 (本机单机回环 %@ · 127.0.0.1:51821)", @"Ready (Offline Local WG %@ · 127.0.0.1:51821)"),
                    localUtun];
            } else {
                outStatus = MCLoopbackStatusNotConnected;
                outDetail = MCLoc(@"本机单机回环已开启，请先在 WireGuard App 中打开 MachBox-LocalJIT 隧道",
                                  @"Local WG mode enabled; switch ON MachBox-LocalJIT in WireGuard app");
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(outStatus, outDetail);
            });
            return;
        }

        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_len = (uint8_t)sizeof(addr);
        addr.sin_family = AF_INET;
        addr.sin_port = htons(62078);
        inet_pton(AF_INET, "10.7.0.1", &addr.sin_addr);

        int ufd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (ufd < 0) {
            outStatus = MCLoopbackStatusUnreachable;
            outDetail = MCLoc(@"无法探测本地路由", @"Route probe failed");
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(outStatus, outDetail);
            });
            return;
        }

        NSString *ifname = nil;
        NSString *localIP = nil;
        if (connect(ufd, (const struct sockaddr *)&addr, sizeof(addr)) == 0) {
            struct sockaddr_in local;
            socklen_t len = sizeof(local);
            if (getsockname(ufd, (struct sockaddr *)&local, &len) == 0) {
                char ipbuf[INET_ADDRSTRLEN] = "";
                inet_ntop(AF_INET, &local.sin_addr, ipbuf, sizeof(ipbuf));
                localIP = [NSString stringWithUTF8String:ipbuf];
                ifname = mc_ifname_for_ipv4(local.sin_addr.s_addr);
            }
        }
        close(ufd);

        BOOL isVPN = ([ifname hasPrefix:@"utun"] || [ifname hasPrefix:@"ipsec"] || [ifname hasPrefix:@"ppp"]);
        BOOL isLoopbackVPNSubnet = ([localIP hasPrefix:@"10.7."] || [localIP hasPrefix:@"172.18."]);
        if (!isVPN) {
            outStatus = MCLoopbackStatusNotConnected;
            outDetail = ifname.length
                ? [NSString stringWithFormat:MCLoc(@"当前经由 %@ 路由，回环 VPN 未连接",
                                                   @"Routed via %@, loopback VPN not connected"), ifname]
                : MCLoc(@"回环 VPN 未连接", @"Loopback VPN not connected");
        } else if (!isLoopbackVPNSubnet) {
            outStatus = MCLoopbackStatusOtherVPN;
            outDetail = [NSString stringWithFormat:
                MCLoc(@"检测到其他 VPN (%@ %@)，请切换为 sing-box 本地回环配置或 LocalDevVPN",
                      @"Other VPN active (%@ %@); switch to sing-box loopback profile or LocalDevVPN"),
                ifname ?: @"vpn", localIP ?: @""];
        } else {
            int tfd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
            if (tfd < 0) {
                outStatus = MCLoopbackStatusUnreachable;
                outDetail = MCLoc(@"TCP 探测初始化失败", @"TCP probe failed");
            } else {
                int one = 1;
                setsockopt(tfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
                int fl = fcntl(tfd, F_GETFL, 0);
                if (fl >= 0) fcntl(tfd, F_SETFL, fl | O_NONBLOCK);
                int rc = connect(tfd, (const struct sockaddr *)&addr, sizeof(addr));
                BOOL connected = NO;
                if (rc == 0) {
                    connected = YES;
                } else if (errno == EINPROGRESS) {
                    struct pollfd pfd;
                    pfd.fd = tfd;
                    pfd.events = POLLOUT;
                    pfd.revents = 0;
                    int ready = poll(&pfd, 1, 1200);
                    if (ready > 0) {
                        int soerr = 0;
                        socklen_t slen = sizeof(soerr);
                        if (getsockopt(tfd, SOL_SOCKET, SO_ERROR, &soerr, &slen) == 0 && soerr == 0) {
                            connected = YES;
                        }
                    }
                }
                close(tfd);
                if (connected) {
                    outStatus = MCLoopbackStatusConnected;
                    outDetail = [NSString stringWithFormat:MCLoc(@"已连通 (%@ %@)", @"Connected (%@ %@)"),
                                 ifname ?: @"utun", localIP ?: @"10.7.0.x"];
                } else {
                    outStatus = MCLoopbackStatusUnreachable;
                    outDetail = MCLoc(@"隧道未响应（请确认 WireGuard 中继服务已运行且手机已连 Wi-Fi）",
                                      @"Tunnel unreachable (verify WireGuard relay is running and Wi-Fi is ON)");
                }
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(outStatus, outDetail);
        });
    });
}

@end
