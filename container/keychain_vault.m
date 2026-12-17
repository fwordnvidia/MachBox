#import "keychain_vault.h"
#import <Security/Security.h>
#include <sys/stat.h>

static NSString *const kMCVaultService = @"com.macosgametoios.maccontainer.vault";
static NSString *const kMCAcctSteamSession = @"steam_session_json";
static NSString *const kMCAcctP12Blob = @"p12_pkcs12_blob";
static NSString *const kMCAcctP12Pass = @"p12_pkcs12_pass";
static NSString *const kMCAcctJitPairingPlist = @"jit_pairing_plist_blob";

static NSString * _Nullable mc_vault_fallback_path(NSString *account) {
    if (!account.length) return nil;
    NSString *appSup = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MacContainer/.vault_fallback"];
    [NSFileManager.defaultManager createDirectoryAtPath:appSup
                            withIntermediateDirectories:YES
                                             attributes:@{NSFilePosixPermissions: @0700}
                                                  error:nil];
    return [appSup stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.bin", account]];
}

static BOOL mc_kc_set_data_attr(NSString *account, NSData *data, CFStringRef accessible) {
    if (!account.length || !data.length) return NO;
    NSDictionary *delQuery = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kMCVaultService,
        (__bridge id)kSecAttrAccount: account,
    };
    SecItemDelete((__bridge CFDictionaryRef)delQuery);

    NSDictionary *addQuery = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kMCVaultService,
        (__bridge id)kSecAttrAccount: account,
        (__bridge id)kSecValueData: data,
        (__bridge id)kSecAttrAccessible: (__bridge id)(accessible ?: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly),
    };
    OSStatus st = SecItemAdd((__bridge CFDictionaryRef)addQuery, NULL);
    if (st == errSecSuccess) {
        NSString *fb = mc_vault_fallback_path(account);
        if (fb) [NSFileManager.defaultManager removeItemAtPath:fb error:nil];
        return YES;
    }
    if (st == errSecMissingEntitlement) {
        NSString *fb = mc_vault_fallback_path(account);
        if (fb && [data writeToFile:fb
                            options:(NSDataWritingAtomic | NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication)
                              error:nil]) {
            chmod(fb.fileSystemRepresentation, 0600);
            return YES;
        }
    }
    return NO;
}

static BOOL mc_kc_set_data(NSString *account, NSData *data) {
    return mc_kc_set_data_attr(account, data, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly);
}

static NSData * _Nullable mc_kc_get_data(NSString *account) {
    if (!account.length) return nil;
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kMCVaultService,
        (__bridge id)kSecAttrAccount: account,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef result = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (st == errSecSuccess && result) {
        return (__bridge_transfer NSData *)result;
    }
    if (result) CFRelease(result);
    if (st == errSecMissingEntitlement || st == errSecItemNotFound) {
        NSString *fb = mc_vault_fallback_path(account);
        if (fb && [NSFileManager.defaultManager fileExistsAtPath:fb]) {
            return [NSData dataWithContentsOfFile:fb];
        }
    }
    return nil;
}

static void mc_kc_delete(NSString *account) {
    if (!account.length) return;
    NSDictionary *delQuery = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kMCVaultService,
        (__bridge id)kSecAttrAccount: account,
    };
    SecItemDelete((__bridge CFDictionaryRef)delQuery);
    NSString *fb = mc_vault_fallback_path(account);
    if (fb) [NSFileManager.defaultManager removeItemAtPath:fb error:nil];
}

BOOL MCKeychainSaveSteamSessionJSON(NSString *sessionJSON) {
    NSData *d = [sessionJSON dataUsingEncoding:NSUTF8StringEncoding];
    return d.length ? mc_kc_set_data(kMCAcctSteamSession, d) : NO;
}

NSString * _Nullable MCKeychainLoadSteamSessionJSON(void) {
    NSData *d = mc_kc_get_data(kMCAcctSteamSession);
    if (!d.length) return nil;
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}

void MCKeychainClearSteamSession(void) {
    mc_kc_delete(kMCAcctSteamSession);
}

BOOL MCKeychainSaveP12Data(NSData *p12Data, NSString * _Nullable password) {
    if (!p12Data.length) return NO;
    BOOL ok = mc_kc_set_data(kMCAcctP12Blob, p12Data);
    if (!ok) return NO;
    if (password.length) {
        NSData *pd = [password dataUsingEncoding:NSUTF8StringEncoding];
        mc_kc_set_data(kMCAcctP12Pass, pd);
    } else {
        mc_kc_delete(kMCAcctP12Pass);
    }
    return YES;
}

BOOL MCKeychainLoadP12Data(NSData * _Nullable * _Nullable outData, NSString * _Nullable * _Nullable outPassword) {
    NSData *d = mc_kc_get_data(kMCAcctP12Blob);
    if (!d.length) return NO;
    if (outData) *outData = d;
    if (outPassword) {
        NSData *pd = mc_kc_get_data(kMCAcctP12Pass);
        *outPassword = pd.length ? [[NSString alloc] initWithData:pd encoding:NSUTF8StringEncoding] : @"";
    }
    return YES;
}

BOOL MCKeychainHasP12Credentials(void) {
    return mc_kc_get_data(kMCAcctP12Blob).length > 0;
}

void MCKeychainClearP12(void) {
    mc_kc_delete(kMCAcctP12Blob);
    mc_kc_delete(kMCAcctP12Pass);
}

BOOL MCKeychainSaveJitPairingData(NSData *plistData) {
    if (!plistData.length) return NO;
    return mc_kc_set_data_attr(kMCAcctJitPairingPlist, plistData, kSecAttrAccessibleWhenUnlockedThisDeviceOnly);
}

NSData * _Nullable MCKeychainLoadJitPairingData(void) {
    NSData *d = mc_kc_get_data(kMCAcctJitPairingPlist);
    return d.length ? d : nil;
}

BOOL MCKeychainHasJitPairingData(void) {
    return mc_kc_get_data(kMCAcctJitPairingPlist).length > 0;
}

void MCKeychainClearJitPairingData(void) {
    mc_kc_delete(kMCAcctJitPairingPlist);
}

static NSString * _Nullable mc_peer_pairing_account(NSString *peerId) {
    if (!peerId.length) return nil;
    NSMutableString *clean = [NSMutableString stringWithCapacity:peerId.length];
    for (NSUInteger i = 0; i < peerId.length; i++) {
        unichar ch = [peerId characterAtIndex:i];
        if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_') {
            [clean appendFormat:@"%C", ch];
        }
    }
    if (!clean.length) return nil;
    return [NSString stringWithFormat:@"jit_peer_pairing_%@", clean];
}

BOOL MCKeychainSavePeerJitPairingData(NSString *peerId, NSData *plistData) {
    NSString *acct = mc_peer_pairing_account(peerId);
    if (!acct.length || !plistData.length) return NO;
    return mc_kc_set_data_attr(acct, plistData, kSecAttrAccessibleWhenUnlockedThisDeviceOnly);
}

NSData * _Nullable MCKeychainLoadPeerJitPairingData(NSString *peerId) {
    NSString *acct = mc_peer_pairing_account(peerId);
    if (!acct.length) return nil;
    NSData *d = mc_kc_get_data(acct);
    return d.length ? d : nil;
}

BOOL MCKeychainHasPeerJitPairingData(NSString *peerId) {
    return MCKeychainLoadPeerJitPairingData(peerId).length > 0;
}

void MCKeychainClearPeerJitPairingData(NSString *peerId) {
    NSString *acct = mc_peer_pairing_account(peerId);
    if (acct.length) mc_kc_delete(acct);
}

static NSString *const kMCAcctLocalWgConfig = @"jit_local_wg_config_json";

BOOL MCKeychainSaveLocalWgConfigJSON(NSString *configJSON) {
    NSData *d = [configJSON dataUsingEncoding:NSUTF8StringEncoding];
    return d.length ? mc_kc_set_data_attr(kMCAcctLocalWgConfig, d, kSecAttrAccessibleWhenUnlockedThisDeviceOnly) : NO;
}

NSString * _Nullable MCKeychainLoadLocalWgConfigJSON(void) {
    NSData *d = mc_kc_get_data(kMCAcctLocalWgConfig);
    if (!d.length) return nil;
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}

void MCKeychainClearLocalWgConfig(void) {
    mc_kc_delete(kMCAcctLocalWgConfig);
}
