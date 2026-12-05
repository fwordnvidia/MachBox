#include "selfsign.h"

#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int load_p12_memory(const char *p12_path, const char *password,
                           SecKeyRef *key_out, CFArrayRef *chain_out) {
    *key_out = NULL;
    *chain_out = NULL;
    FILE *f = fopen(p12_path, "rb");
    if (!f) {
        fprintf(stderr, "mc_sign_mac: cannot open %s\n", p12_path);
        return -1;
    }
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return -1; }
    long n = ftell(f);
    if (n <= 0 || fseek(f, 0, SEEK_SET) != 0) { fclose(f); return -1; }
    uint8_t *buf = malloc((size_t)n);
    if (!buf) { fclose(f); return -1; }
    if (fread(buf, 1, (size_t)n, f) != (size_t)n) {
        free(buf);
        fclose(f);
        return -1;
    }
    fclose(f);

    CFDataRef d = CFDataCreate(NULL, buf, (CFIndex)n);
    free(buf);
    CFStringRef pw = CFStringCreateWithCString(NULL, password ? password : "", kCFStringEncodingUTF8);
    const void *k[2] = {kSecImportExportPassphrase, NULL};
    const void *v[2] = {pw, kCFBooleanTrue};
    CFIndex nk = 1;
    if (__builtin_available(macOS 15.0, iOS 18.0, *)) {
        k[1] = kSecImportToMemoryOnly;
        nk = 2;
    }
    CFDictionaryRef opt = CFDictionaryCreate(NULL, k, v, nk,
                                             &kCFTypeDictionaryKeyCallBacks,
                                             &kCFTypeDictionaryValueCallBacks);
    CFArrayRef items = NULL;
    OSStatus st = SecPKCS12Import(d, opt, &items);
    CFRelease(d);
    CFRelease(pw);
    CFRelease(opt);
    if (st != errSecSuccess || !items || CFArrayGetCount(items) < 1) {
        if (items) CFRelease(items);
        fprintf(stderr, "mc_sign_mac: SecPKCS12Import failed (%d)\n", (int)st);
        return -1;
    }

    CFDictionaryRef it = CFArrayGetValueAtIndex(items, 0);
    SecIdentityRef id = (SecIdentityRef)CFDictionaryGetValue(it, kSecImportItemIdentity);
    CFArrayRef ch = CFDictionaryGetValue(it, kSecImportItemCertChain);
    SecKeyRef key = NULL;
    if (!id || SecIdentityCopyPrivateKey(id, &key) != errSecSuccess || !key) {
        CFRelease(items);
        fprintf(stderr, "mc_sign_mac: failed copying private key from .p12\n");
        return -1;
    }

    CFMutableArrayRef mut = CFArrayCreateMutable(NULL, 4, &kCFTypeArrayCallBacks);
    if (ch && CFArrayGetCount(ch) > 0) {
        for (CFIndex i = 0; i < CFArrayGetCount(ch); i++) {
            CFArrayAppendValue(mut, CFArrayGetValueAtIndex(ch, i));
        }
    } else {
        SecCertificateRef c = NULL;
        if (SecIdentityCopyCertificate(id, &c) == errSecSuccess && c) {
            CFArrayAppendValue(mut, c);
            CFRelease(c);
        }
    }
    CFRelease(items);
    if (CFArrayGetCount(mut) < 1) {
        CFRelease(mut);
        CFRelease(key);
        return -1;
    }
    mc_append_apple_chain_if_needed(mut);
    *key_out = key;
    *chain_out = mut;
    return 0;
}

static int find_keychain_identity(const char *match, SecKeyRef *key_out, CFArrayRef *chain_out) {
    *key_out = NULL;
    *chain_out = NULL;
    const void *qk[] = {kSecClass, kSecReturnRef, kSecMatchLimit};
    const void *qv[] = {kSecClassIdentity, kCFBooleanTrue, kSecMatchLimitAll};
    CFDictionaryRef q = CFDictionaryCreate(NULL, qk, qv, 3,
                                           &kCFTypeDictionaryKeyCallBacks,
                                           &kCFTypeDictionaryValueCallBacks);
    CFTypeRef items = NULL;
    OSStatus st = SecItemCopyMatching(q, &items);
    CFRelease(q);
    if (st != errSecSuccess || !items || CFGetTypeID(items) != CFArrayGetTypeID()) {
        if (items) CFRelease(items);
        return -1;
    }

    SecCertificateRef leaf = NULL;
    SecKeyRef key = NULL;
    CFIndex n = CFArrayGetCount(items);
    for (CFIndex i = 0; i < n; i++) {
        SecIdentityRef id = (SecIdentityRef)CFArrayGetValueAtIndex(items, i);
        SecCertificateRef cert = NULL;
        if (SecIdentityCopyCertificate(id, &cert) != errSecSuccess || !cert) continue;

        CFStringRef summary = SecCertificateCopySubjectSummary(cert);
        char sbuf[512] = "";
        if (summary) {
            CFStringGetCString(summary, sbuf, sizeof sbuf, kCFStringEncodingUTF8);
            CFRelease(summary);
        }
        if (strcmp(sbuf, match) == 0 || strstr(sbuf, match) != NULL) {
            if (SecIdentityCopyPrivateKey(id, &key) == errSecSuccess && key) {
                leaf = cert;
                break;
            }
        }
        CFRelease(cert);
    }
    CFRelease(items);
    if (!leaf || !key) return -1;

    CFArrayRef chain = NULL;
    SecPolicyRef policy = SecPolicyCreateBasicX509();
    SecTrustRef trust = NULL;
    if (SecTrustCreateWithCertificates(leaf, policy, &trust) == errSecSuccess && trust) {
        (void)SecTrustEvaluateWithError(trust, NULL);
        CFArrayRef evaluated = SecTrustCopyCertificateChain(trust);
        if (evaluated && CFArrayGetCount(evaluated) >= 2) {
            chain = evaluated;
        } else if (evaluated) {
            CFRelease(evaluated);
        }
        CFRelease(trust);
    }
    if (policy) CFRelease(policy);

    if (!chain) {
        CFMutableArrayRef mut = CFArrayCreateMutable(NULL, 3, &kCFTypeArrayCallBacks);
        CFArrayAppendValue(mut, leaf);
        mc_append_apple_chain_if_needed(mut);
        chain = mut;
    }
    CFRelease(leaf);
    *key_out = key;
    *chain_out = chain;
    return 0;
}

int main(int argc, const char *argv[]) {
    const char *macho_path = NULL;
    const char *team = NULL;
    const char *appid = NULL;
    SecKeyRef key = NULL;
    CFArrayRef chain = NULL;

    if (argc == 7 && strcmp(argv[1], "--p12") == 0) {
        const char *p12_path = argv[2];
        const char *password = argv[3];
        macho_path = argv[4];
        team = argv[5];
        appid = argv[6];
        if (load_p12_memory(p12_path, password, &key, &chain) != 0) return 1;
    } else if (argc == 5) {
        macho_path = argv[1];
        const char *ident_match = argv[2];
        team = argv[3];
        appid = argv[4];
        if (find_keychain_identity(ident_match, &key, &chain) != 0) {
            fprintf(stderr, "mc_sign_mac: identity not found in macOS Keychain matching '%s'\n", ident_match);
            return 1;
        }
    } else {
        fprintf(stderr,
                "usage:\n"
                "  mc_sign_mac <macho_path> <identity_match> <team> <appid>\n"
                "  mc_sign_mac --p12 <p12_path> <password> <macho_path> <team> <appid>\n");
        return 2;
    }

    char why[512] = "";
    int rc = mc_resign_macho_file(macho_path, NULL, team, appid, key, chain, why, sizeof why);
    CFRelease(chain);
    CFRelease(key);
    if (rc != 0) {
        fprintf(stderr, "mc_sign_mac: failed signing %s: %s\n", macho_path, why);
        return 1;
    }
    return 0;
}
