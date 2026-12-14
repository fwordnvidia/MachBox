#import "keychain_vault.h"
#import <Security/Security.h>

static NSString *const kMCVaultService = @"com.macosgametoios.maccontainer.vault";
static NSString *const kMCAcctSteamSession = @"steam_session_json";
static NSString *const kMCAcctP12Blob = @"p12_pkcs12_blob";
static NSString *const kMCAcctP12Pass = @"p12_pkcs12_pass";

static BOOL mc_kc_set_data(NSString *account, NSData *data) {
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
        (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    };
    OSStatus st = SecItemAdd((__bridge CFDictionaryRef)addQuery, NULL);
    return (st == errSecSuccess);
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
    if (st != errSecSuccess || !result) {
        if (result) CFRelease(result);
        return nil;
    }
    return (__bridge_transfer NSData *)result;
}

static void mc_kc_delete(NSString *account) {
    if (!account.length) return;
    NSDictionary *delQuery = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kMCVaultService,
        (__bridge id)kSecAttrAccount: account,
    };
    SecItemDelete((__bridge CFDictionaryRef)delQuery);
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
