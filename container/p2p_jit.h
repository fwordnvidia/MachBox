// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Persistent per-install identifier used to key P2P peer pairing files in Keychain.
NSString *MCP2PLocalDeviceId(void);

/// Best active LAN or Personal Hotspot IPv4 address on this device (`en0`, `bridge100`, etc.), or nil.
NSString * _Nullable MCP2PLocalLanIPv4(void);

@interface MCP2PJitPeer : NSObject
@property (nonatomic, copy) NSString *deviceId;
@property (nonatomic, copy) NSString *deviceName;
@property (nonatomic, copy) NSString *ipAddress;
@property (nonatomic, copy) NSString *bundleId;
@property (nonatomic, assign) int32_t pid;
@property (nonatomic, assign) NSInteger iosMajor;
@property (nonatomic, assign) BOOL jitReady;
@property (nonatomic, assign) BOOL manualEntry;
@end

/// Advertises the current MachBox process over `_machbox-jit-peer._tcp.` while waiting for JIT,
/// so a second iPhone/iPad running MachBox on the same Wi-Fi/Hotspot can discover and attach it.
@interface MCP2PJitTargetAdvertiser : NSObject
+ (instancetype)shared;
- (void)startAdvertising;
- (void)stopAdvertising;
- (void)updateJitReady:(BOOL)ready;
@end

/// Helper UI for Scheme 3 (Dual-Device P2P JIT without VPN or PC).
@interface MCP2PJitHelperViewController : UIViewController
@end

NS_ASSUME_NONNULL_END
