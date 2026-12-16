// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, MCPairingState) {
    MCPairingStateIdle = 0,
    MCPairingStateWaiting,
    MCPairingStatePin,
    MCPairingStatePaired,
    MCPairingStateFailed,
};

typedef NS_ENUM(NSInteger, MCLoopbackStatus) {
    MCLoopbackStatusUnknown = 0,
    MCLoopbackStatusConnected,
    MCLoopbackStatusOtherVPN,
    MCLoopbackStatusNotConnected,
    MCLoopbackStatusUnreachable,
};

FOUNDATION_EXPORT NSString * const MCBuiltinJITDisabledOnDemandVPNsKey;

@protocol MCVPNManagerLike <NSObject>
@property (nonatomic, getter=isOnDemandEnabled) BOOL onDemandEnabled;
@property (nonatomic, readonly, copy, nullable) NSArray *onDemandRules;
@property (nonatomic, readonly, copy, nullable) NSString *localizedDescription;
@property (nonatomic, readonly) NSInteger vpnConnectionStatus;
- (void)mc_loadFromPreferencesWithCompletionHandler:(void (^)(NSError * _Nullable error))completionHandler;
- (void)mc_saveToPreferencesWithCompletionHandler:(void (^)(NSError * _Nullable error))completionHandler;
- (void)mc_stopVPNTunnel;
- (BOOL)mc_startVPNTunnelAndReturnError:(NSError * _Nullable * _Nullable)error;
@end

FOUNDATION_EXPORT void MCStopVPNManagerDisablingOnDemand(id<MCVPNManagerLike> mgr,
                                                         NSString *mgrKey,
                                                         void (^ _Nullable completion)(BOOL stopped, BOOL disabledOnDemand));
FOUNDATION_EXPORT void MCPrepareVPNManagerForJITActivation(id<MCVPNManagerLike> mgr,
                                                           NSString *mgrKey,
                                                           void (^ _Nullable completion)(BOOL prepared));

/// Returns YES if Built-in StikJIT helper extension is bundled inside the main app.
BOOL MCBuiltinJITHelperIsEmbedded(void);

/// Verifies `CS_DEBUGGED` remains active after stopping the loopback VPN tunnel.
BOOL MCBuiltinJITVerifyCSDebuggedPersistsAfterVpnStop(BOOL (*jitProbeFn)(void), void (*stopVpnFn)(void));

/// Returns YES if on-device pairing (libmadeira_rppairing + iOS 26/27+) is supported on this build/device.
BOOL MCBuiltinJITOnDevicePairingSupported(void);

/// Returns YES if LocalDevVPN (`localdevvpn://`) is installed on this device.
BOOL MCLocalDevVPNIsInstalled(void);

/// Returns `localdevvpn://enable?scheme=machbox` so LocalDevVPN connects and returns to MachBox.
NSURL *MCLocalDevVPNConnectURL(void);

/// Returns the App Store URL for LocalDevVPN (`id6755608044`).
NSURL *MCLocalDevVPNAppStoreURL(void);

/// Returns a minimal sing-box 1.12+ JSON profile routing 10.7.0.1/32 loopback.
NSString *MCSingBoxLoopbackProfileJSON(void);

/// Writes `machbox-singbox-loopback.json` in temp directory for iOS Share Sheet / sing-box import.
NSURL * _Nullable MCWriteSingBoxLoopbackProfileTempFile(void);

/// Returns YES if official WireGuard (`wireguard://`) is installed on this device.
BOOL MCWireGuardIsInstalled(void);

/// Returns the App Store URL for official WireGuard (`id1441195209`).
NSURL *MCWireGuardAppStoreURL(void);

/// Writes `machbox-jit-loopback.conf` in temp directory for Share Sheet / WireGuard import.
NSURL * _Nullable MCWriteWireGuardConfTempFile(NSString *confText);

@interface MCBuiltinJITManager : NSObject

+ (instancetype)shared;

/// Validates the loopback VPN tunnel and mounts the Developer Disk Image via MachBoxJITHelper.
- (void)prepareDeviceWithCompletion:(void (^)(BOOL ok, NSString *message))completion;

/// Validates reachability and mounts DDI for a remote peer device over LAN / Hotspot (Scheme 3).
- (void)prepareRemoteDeviceAtAddress:(NSString *)ipAddress
                             rsdPort:(uint16_t)rsdPort
                         pairingData:(NSData *)pairingData
                          completion:(void (^)(BOOL ok, NSString *message))completion;

/// Activates JIT (CS_DEBUGGED=1) on the current MachBox process via Built-in StikJIT.
- (void)enableJITForCurrentProcessWithStatus:(void (^ _Nullable)(NSString *status))onStatus
                                  completion:(void (^)(BOOL ok, NSString *message))completion;

/// Same-PID JIT activation with configurable retry policy (set allowRetry:NO for bounded cold-boot fallback).
- (void)enableJITForCurrentProcessAllowRetry:(BOOL)allowRetry
                                  withStatus:(void (^ _Nullable)(NSString *status))onStatus
                                  completion:(void (^)(BOOL ok, NSString *message))completion;

/// Same-PID JIT activation bounded by a serial dispatch_source_t timeout that latches STATIC immediately on timeout.
- (void)enableJITForCurrentProcessWithTimeoutMs:(int)timeoutMs
                               latchStaticBlock:(void (^ _Nullable)(void))latchStatic
                                     completion:(void (^)(BOOL ok, NSString *reason))completion;

/// Cancels any pending built-in JIT handshake timers, retries, and helper extension requests.
- (void)cancelCurrentProcessJITHandshake;

/// Activates JIT (CS_DEBUGGED=1) on a remote peer PID over LAN / Hotspot (Scheme 3, zero VPN).
- (void)enableJITForRemotePID:(int32_t)pid
                      address:(NSString *)ipAddress
                      rsdPort:(uint16_t)rsdPort
                  pairingData:(NSData *)pairingData
                     onStatus:(void (^ _Nullable)(NSString *status))onStatus
                   completion:(void (^)(BOOL ok, NSString *message))completion;

/// Clears StikJIT's cached Developer Disk Image inside the extension container.
- (void)resetCachedDDIWithCompletion:(void (^)(BOOL ok, NSString *message))completion;

/// Validates and stores a user-selected pairingFile.plist in Keychain.
- (BOOL)importPairingFileFromURL:(NSURL *)url error:(NSError * _Nullable * _Nullable)outError;

/// Validates a pairing file from URL without saving to local device Keychain (for P2P peer import).
- (nullable NSData *)readValidatedPairingDataFromURL:(NSURL *)url error:(NSError * _Nullable * _Nullable)outError;

/// Fetches an ephemeral zero-credential WireGuard `.conf` from a machbox-wg-relay HTTP URL.
- (void)provisionWireGuardRelayFromURL:(NSString *)baseURL
                            completion:(void (^)(BOOL ok, NSString * _Nullable confText, NSString *message))completion;

@property (nonatomic, readonly) MCPairingState pairingState;
@property (nonatomic, readonly, getter=isPairingActive) BOOL pairingActive;
@property (nonatomic, readonly, copy, nullable) NSString *currentPairingPin;

/// Starts iOS 27 on-device pairing via _remotepairing-pairable-host._tcp + libmadeira_rppairing.
- (void)startOnDevicePairingWithStateHandler:(void (^)(MCPairingState state,
                                                        NSString * _Nullable pin,
                                                        NSString * _Nullable detail))handler;

/// Starts iOS 27 pairing with a custom Bonjour host name, saving the resulting plist for `peerId` (or local device if nil).
- (void)startOnDevicePairingWithHostName:(NSString *)hostName
                            saveAsPeerId:(nullable NSString *)peerId
                            stateHandler:(void (^)(MCPairingState state,
                                                   NSString * _Nullable pin,
                                                   NSString * _Nullable detail))handler;

/// Cancels any active on-device pairing session.
- (void)cancelOnDevicePairing;

/// Probes LocalDevVPN's 10.7.0.1:62078 loopback route and lockdownd TCP reachability asynchronously.
- (void)probeLoopbackWithCompletion:(void (^)(MCLoopbackStatus status, NSString *detail))completion;

/// Stops any active loopback / WireGuard VPN tunnel once `CS_DEBUGGED` is enabled, freeing the VPN slot.
- (void)stopLoopbackVPNAfterJITActivationWithCompletion:(void (^ _Nullable)(BOOL vpnStopped,
                                                                           BOOL jitStillActive,
                                                                           NSString *detail))completion;

@end

NS_ASSUME_NONNULL_END
