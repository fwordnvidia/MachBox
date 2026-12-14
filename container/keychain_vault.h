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

NS_ASSUME_NONNULL_END
