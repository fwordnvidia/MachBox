#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Securely persists serialized SteamSession JSON (including refresh_token) in iOS Keychain.
BOOL MCKeychainSaveSteamSessionJSON(NSString *sessionJSON);
/// Loads previously persisted SteamSession JSON from iOS Keychain (or nil if absent).
NSString * _Nullable MCKeychainLoadSteamSessionJSON(void);
/// Deletes stored SteamSession from iOS Keychain.
void MCKeychainClearSteamSession(void);

/// Securely persists imported `.p12` PKCS#12 bytes and passphrase in iOS Keychain.
BOOL MCKeychainSaveP12Data(NSData *p12Data, NSString * _Nullable password);
/// Loads stored `.p12` PKCS#12 bytes and optional passphrase from iOS Keychain.
BOOL MCKeychainLoadP12Data(NSData * _Nullable * _Nullable outData, NSString * _Nullable * _Nullable outPassword);
/// Returns YES if a `.p12` payload is present in Keychain or selfsign identity store.
BOOL MCKeychainHasP12Credentials(void);
/// Clears stored `.p12` bytes and passphrase from iOS Keychain.
void MCKeychainClearP12(void);

/// Securely persists StikJIT / RPPairing plist bytes in iOS Keychain (WhenUnlockedThisDeviceOnly).
BOOL MCKeychainSaveJitPairingData(NSData *plistData);
/// Loads previously persisted pairing plist bytes from iOS Keychain (or nil if absent).
NSData * _Nullable MCKeychainLoadJitPairingData(void);
/// Returns YES if a pairing plist is stored in Keychain.
BOOL MCKeychainHasJitPairingData(void);
/// Clears stored pairing plist bytes from iOS Keychain.
void MCKeychainClearJitPairingData(void);

/// Securely persists a remote peer device's pairing plist in iOS Keychain (Scheme 3 P2P JIT).
BOOL MCKeychainSavePeerJitPairingData(NSString *peerId, NSData *plistData);
/// Loads a remote peer device's pairing plist from iOS Keychain.
NSData * _Nullable MCKeychainLoadPeerJitPairingData(NSString *peerId);
/// Returns YES if a remote peer device's pairing plist is saved in iOS Keychain.
BOOL MCKeychainHasPeerJitPairingData(NSString *peerId);
/// Deletes a remote peer device's pairing plist from iOS Keychain.
void MCKeychainClearPeerJitPairingData(NSString *peerId);

/// Securely persists single-device local WireGuard keypair config JSON in iOS Keychain.
BOOL MCKeychainSaveLocalWgConfigJSON(NSString *configJSON);
/// Loads previously persisted single-device local WireGuard keypair config JSON (or nil if absent).
NSString * _Nullable MCKeychainLoadLocalWgConfigJSON(void);
/// Clears stored single-device local WireGuard keypair config from iOS Keychain.
void MCKeychainClearLocalWgConfig(void);

NS_ASSUME_NONNULL_END
