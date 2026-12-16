#include "selfsign.h"
#include "wwdr_certs.h"

#include <CommonCrypto/CommonDigest.h>
#include <CommonCrypto/CommonHMAC.h>
#include <TargetConditionals.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <time.h>
#include <unistd.h>

enum {
    MC_MH_MAGIC_64 = 0xfeedfacf,
    MC_MH_EXECUTE = 0x2,
    MC_CPU_TYPE_ARM64 = 0x0100000c,
    MC_LC_SEGMENT_64 = 0x19,
    MC_LC_CODE_SIGNATURE = 0x1d,
};

struct mc_mach_header_64 {
    uint32_t magic;
    int32_t cputype;
    int32_t cpusubtype;
    uint32_t filetype;
    uint32_t ncmds;
    uint32_t sizeofcmds;
    uint32_t flags;
    uint32_t reserved;
};

struct mc_load_command {
    uint32_t cmd;
    uint32_t cmdsize;
};

struct mc_segment_command_64 {
    uint32_t cmd;
    uint32_t cmdsize;
    char segname[16];
    uint64_t vmaddr;
    uint64_t vmsize;
    uint64_t fileoff;
    uint64_t filesize;
    int32_t maxprot;
    int32_t initprot;
    uint32_t nsects;
    uint32_t flags;
};

struct mc_section_64 {
    char sectname[16];
    char segname[16];
    uint64_t addr;
    uint64_t size;
    uint32_t offset;
    uint32_t align;
    uint32_t reloff;
    uint32_t nreloc;
    uint32_t flags;
    uint32_t reserved1;
    uint32_t reserved2;
    uint32_t reserved3;
};

struct mc_linkedit_data_command {
    uint32_t cmd;
    uint32_t cmdsize;
    uint32_t dataoff;
    uint32_t datasize;
};

_Static_assert(sizeof(struct mc_mach_header_64) == 32, "mach_header_64 size");
_Static_assert(sizeof(struct mc_segment_command_64) == 72, "segment_command_64 size");
_Static_assert(sizeof(struct mc_section_64) == 80, "section_64 size");
_Static_assert(sizeof(struct mc_linkedit_data_command) == 16, "linkedit_data_command size");

#define CS_PAGE_SHIFT 14
#define CS_PAGE (1u << CS_PAGE_SHIFT)
#define MC_KC_PREFIX "com.macoson-ios.selfsign."

#ifdef MC_UNIT_TEST
static SecKeyRef g_mc_test_key = NULL;
static char g_mc_test_label[96] = "";
#endif

typedef struct {
    uint8_t *p;
    size_t n;
    size_t cap;
} mc_buf;

static int bput(mc_buf *b, const void *d, size_t n) {
    if (!b) return -1;
    if (n > SIZE_MAX - b->n) return -1;
    size_t need = b->n + n;
    if (need > b->cap || !b->p) {
        size_t c = b->cap ? b->cap : 256;
        while (c < need) {
            if (c > SIZE_MAX / 2) {
                c = need;
                break;
            }
            c *= 2;
        }
        uint8_t *q = realloc(b->p, c);
        if (!q) return -1;
        b->p = q;
        b->cap = c;
    }
    if (n > 0) {
        if (d) memcpy(b->p + b->n, d, n);
        else memset(b->p + b->n, 0, n);
        b->n += n;
    }
    return 0;
}

static void be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)v;
}

static void be64(uint8_t *p, uint64_t v) {
    be32(p, (uint32_t)(v >> 32));
    be32(p + 4, (uint32_t)v);
}

static int pread_full(int fd, void *buf, size_t n, off_t off) {
    uint8_t *dst = (uint8_t *)buf;
    size_t got = 0;
    while (got < n) {
        ssize_t r = pread(fd, dst + got, n - got, off + (off_t)got);
        if (r < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (r == 0) return -1;
        got += (size_t)r;
    }
    return 0;
}

static int write_full_fd(int fd, const void *buf, size_t n) {
    const uint8_t *src = (const uint8_t *)buf;
    size_t sent = 0;
    while (sent < n) {
        ssize_t w = write(fd, src + sent, n - sent);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (w == 0) return -1;
        sent += (size_t)w;
    }
    return 0;
}

static int pwrite_full_fd(int fd, const void *buf, size_t n, off_t off) {
    const uint8_t *src = (const uint8_t *)buf;
    size_t sent = 0;
    while (sent < n) {
        ssize_t w = pwrite(fd, src + sent, n - sent, off + (off_t)sent);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (w == 0) return -1;
        sent += (size_t)w;
    }
    return 0;
}

static uint32_t rd32be(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

static uint8_t *slurp_file(const char *path, size_t *out_n) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return NULL; }
    long len = ftell(f);
    if (len < 0 || fseek(f, 0, SEEK_SET) != 0) { fclose(f); return NULL; }
    uint8_t *buf = malloc((size_t)len + 1);
    if (!buf) { fclose(f); return NULL; }
    if (len > 0 && fread(buf, 1, (size_t)len, f) != (size_t)len) {
        free(buf);
        fclose(f);
        return NULL;
    }
    buf[len] = 0;
    fclose(f);
    *out_n = (size_t)len;
    return buf;
}

static int ensure_dir(const char *path) {
    char tmp[1024];
    snprintf(tmp, sizeof tmp, "%s", path);
    for (char *q = tmp + 1; *q; q++) {
        if (*q == '/') {
            *q = 0;
            mkdir(tmp, 0755);
            *q = '/';
        }
    }
    if (mkdir(tmp, 0755) != 0 && errno != EEXIST) return -1;
    return 0;
}

static int der_len(mc_buf *b, size_t n) {
    uint8_t h[5];
    int k = 0;
    if (n < 0x80) { h[0] = (uint8_t)n; k = 1; }
    else if (n < 0x100) { h[0] = 0x81; h[1] = (uint8_t)n; k = 2; }
    else if (n < 0x10000) { h[0] = 0x82; h[1] = (uint8_t)(n >> 8); h[2] = (uint8_t)n; k = 3; }
    else { h[0] = 0x83; h[1] = (uint8_t)(n >> 16); h[2] = (uint8_t)(n >> 8); h[3] = (uint8_t)n; k = 4; }
    return bput(b, h, (size_t)k);
}

static int der_tlv(mc_buf *b, uint8_t tag, const void *v, size_t n) {
    return bput(b, &tag, 1) || der_len(b, n) || bput(b, v, n);
}

static int der_wrap(mc_buf *out, uint8_t tag, const mc_buf *in) {
    return der_tlv(out, tag, in->p, in->n);
}

static int der_oid(mc_buf *b, const uint8_t *oid, size_t n) {
    return der_tlv(b, 0x06, oid, n);
}

static const uint8_t *der_read(const uint8_t *p, const uint8_t *end, uint8_t *tag, size_t *len, const uint8_t **next) {
    if (p + 2 > end) return NULL;
    *tag = p[0];
    size_t l = p[1];
    const uint8_t *q = p + 2;
    if (l & 0x80) {
        int k = (int)(l & 0x7f);
        if (k < 1 || k > 3 || q + k > end) return NULL;
        l = 0;
        for (int i = 0; i < k; i++) l = (l << 8) | q[i];
        q += k;
    }
    if (q + l > end) return NULL;
    *len = l;
    *next = q + l;
    return q;
}

static const uint8_t MC_OID_DATA[] = {0x2a,0x86,0x48,0x86,0xf7,0x0d,0x01,0x07,0x01};
static const uint8_t MC_OID_SIGNED_DATA[] = {0x2a,0x86,0x48,0x86,0xf7,0x0d,0x01,0x07,0x02};
static const uint8_t MC_OID_SHA256[] = {0x60,0x86,0x48,0x01,0x65,0x03,0x04,0x02,0x01};
static const uint8_t MC_OID_RSA[] = {0x2a,0x86,0x48,0x86,0xf7,0x0d,0x01,0x01,0x01};
static const uint8_t MC_OID_CONTENT_TYPE[] = {0x2a,0x86,0x48,0x86,0xf7,0x0d,0x01,0x09,0x03};
static const uint8_t MC_OID_MESSAGE_DIGEST[] = {0x2a,0x86,0x48,0x86,0xf7,0x0d,0x01,0x09,0x04};
static const uint8_t MC_OID_SIGNING_TIME[] = {0x2a,0x86,0x48,0x86,0xf7,0x0d,0x01,0x09,0x05};
static const uint8_t MC_OID_APPLE_CDHASHES[] = {0x2a,0x86,0x48,0x86,0xf7,0x63,0x64,0x09,0x01};
static const uint8_t MC_OID_APPLE_CDHASHES2[] = {0x2a,0x86,0x48,0x86,0xf7,0x63,0x64,0x09,0x02};
static const uint8_t MC_OID_OU[] = {0x55, 0x04, 0x0b};
static const uint8_t MC_OID_KEYBAG[] = {0x2a,0x86,0x48,0x86,0xf7,0x0d,0x01,0x0c,0x0a,0x01,0x01};
static const uint8_t MC_OID_CERTBAG[] = {0x2a,0x86,0x48,0x86,0xf7,0x0d,0x01,0x0c,0x0a,0x01,0x03};

static int alg_sha256(mc_buf *b) {
    mc_buf s = {0};
    int r = der_oid(&s, MC_OID_SHA256, sizeof MC_OID_SHA256) || der_tlv(&s, 0x05, NULL, 0) || der_wrap(b, 0x30, &s);
    free(s.p);
    return r;
}

static int cert_issuer_serial(const uint8_t *der, size_t n, mc_buf *out) {
    const uint8_t *end = der + n, *nx, *c;
    uint8_t t;
    size_t l;
    if (!(c = der_read(der, end, &t, &l, &nx)) || t != 0x30) return -1;
    const uint8_t *tend;
    if (!(c = der_read(c, c + l, &t, &l, &tend)) || t != 0x30) return -1;
    const uint8_t *p = c, *pend = c + l;
    if (p < pend && *p == 0xa0) {
        if (!der_read(p, pend, &t, &l, &nx)) return -1;
        p = nx;
    }
    const uint8_t *serial = p;
    if (!der_read(p, pend, &t, &l, &nx) || t != 0x02) return -1;
    size_t serial_n = (size_t)(nx - serial);
    p = nx;
    if (!der_read(p, pend, &t, &l, &nx) || t != 0x30) return -1;
    p = nx;
    const uint8_t *issuer = p;
    if (!der_read(p, pend, &t, &l, &nx) || t != 0x30) return -1;
    size_t issuer_n = (size_t)(nx - issuer);
    mc_buf s = {0};
    int r = bput(&s, issuer, issuer_n) || bput(&s, serial, serial_n) || der_wrap(out, 0x30, &s);
    free(s.p);
    return r;
}

static int cert_team_from_der(const uint8_t *der, size_t n, char *out, size_t on) {
    const uint8_t *end = der + n, *nx, *c;
    uint8_t t;
    size_t l;
    if (out && on) out[0] = 0;
    if (!(c = der_read(der, end, &t, &l, &nx)) || t != 0x30) return -1;
    const uint8_t *tend;
    if (!(c = der_read(c, c + l, &t, &l, &tend)) || t != 0x30) return -1;
    const uint8_t *p = c, *pend = c + l;
    if (p < pend && *p == 0xa0) {
        if (!der_read(p, pend, &t, &l, &nx)) return -1;
        p = nx;
    }
    for (int i = 0; i < 4; i++) {
        if (!der_read(p, pend, &t, &l, &nx)) return -1;
        p = nx;
    }
    const uint8_t *sub = der_read(p, pend, &t, &l, &nx);
    if (!sub || t != 0x30) return -1;
    for (const uint8_t *q = sub, *qend = sub + l; q < qend; ) {
        const uint8_t *set = der_read(q, qend, &t, &l, &nx);
        if (!set || t != 0x31) return -1;
        q = nx;
        for (const uint8_t *r = set, *rend = set + l; r < rend; ) {
            const uint8_t *nx2, *av = der_read(r, rend, &t, &l, &nx2);
            if (!av || t != 0x30) return -1;
            r = nx2;
            const uint8_t *nx3, *oid = der_read(av, av + l, &t, &l, &nx3);
            if (!oid || t != 0x06) continue;
            if (l != sizeof MC_OID_OU || memcmp(oid, MC_OID_OU, l) != 0) continue;
            const uint8_t *nx4, *v = der_read(nx3, nx2, &t, &l, &nx4);
            if (!v || l + 1 > on) continue;
            memcpy(out, v, l);
            out[l] = 0;
            return 0;
        }
    }
    return -1;
}

static int der_str(mc_buf *b, const char *s) {
    return der_tlv(b, 0x0c, s, strlen(s));
}

static int build_ents(const char *appid, const char *team, mc_buf *xml, mc_buf *der) {
    static const char head[] =
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
        "<plist version=\"1.0\">\n<dict>\n";
    char body[1024];
    int bn = snprintf(body, sizeof body,
                      "\t<key>application-identifier</key>\n\t<string>%s</string>\n"
                      "\t<key>com.apple.developer.team-identifier</key>\n\t<string>%s</string>\n"
                      "</dict>\n</plist>\n",
                      appid, team);
    if (bn <= 0 || bn >= (int)sizeof body) return -1;
    uint8_t h[8];
    size_t xn = 8 + sizeof head - 1 + (size_t)bn;
    be32(h, 0xfade7171);
    be32(h + 4, (uint32_t)xn);
    if (bput(xml, h, 8) || bput(xml, head, sizeof head - 1) || bput(xml, body, (size_t)bn)) return -1;

    mc_buf kv = {0}, d = {0}, e1 = {0}, e2 = {0}, top = {0};
    uint8_t one = 1;
    int r = 0;
    r |= der_str(&e1, "application-identifier") || der_str(&e1, appid) || der_wrap(&kv, 0x30, &e1);
    r |= der_str(&e2, "com.apple.developer.team-identifier") || der_str(&e2, team) || der_wrap(&kv, 0x30, &e2);
    r |= der_tlv(&top, 0x02, &one, 1) || der_wrap(&top, 0xb0, &kv) || der_wrap(&d, 0x70, &top);
    if (!r) {
        be32(h, 0xfade7172);
        be32(h + 4, (uint32_t)(8 + d.n));
        r |= bput(der, h, 8) || bput(der, d.p, d.n);
    }
    free(kv.p); free(d.p); free(e1.p); free(e2.p); free(top.p);
    return r ? -1 : 0;
}

static int build_cd_from_hashes(uint32_t limit,
                                const uint8_t *page_hashes, uint32_t nslots,
                                const char *ident, const char *team,
                                uint32_t cd_flags,
                                const uint8_t req_hash[32],
                                const uint8_t *ent_hash, const uint8_t *ent_der_hash,
                                uint64_t exec_base, uint64_t exec_limit, uint64_t exec_flags,
                                mc_buf *cd) {
    uint32_t nspecial = (ent_hash && ent_der_hash) ? 7 : 2;
    size_t hdr = 88;
    size_t ident_n = strlen(ident) + 1;
    size_t team_n = (team && team[0]) ? strlen(team) + 1 : 0;
    size_t ident_off = hdr;
    size_t team_off = team_n ? ident_off + ident_n : 0;
    size_t hash_off = hdr + ident_n + team_n + nspecial * 32;
    size_t total = hash_off + (size_t)nslots * 32;
    if (bput(cd, NULL, total)) return -1;
    uint8_t *h = cd->p;
    be32(h + 0, 0xfade0c02);
    be32(h + 4, (uint32_t)total);
    be32(h + 8, 0x20400);
    be32(h + 12, cd_flags);
    be32(h + 16, (uint32_t)hash_off);
    be32(h + 20, (uint32_t)ident_off);
    be32(h + 24, nspecial);
    be32(h + 28, nslots);
    be32(h + 32, limit);
    h[36] = 32;
    h[37] = 2;  // SHA-256
    h[38] = 0;
    h[39] = CS_PAGE_SHIFT;
    be32(h + 40, 0);
    be32(h + 44, 0);
    be32(h + 48, (uint32_t)team_off);
    be32(h + 52, 0);
    be64(h + 56, 0);
    be64(h + 64, exec_base);
    be64(h + 72, exec_limit);
    be64(h + 80, exec_flags);
    memcpy(h + ident_off, ident, ident_n);
    if (team_n) memcpy(h + team_off, team, team_n);
    memcpy(h + hash_off - 2 * 32, req_hash, 32);
    if (ent_hash && ent_der_hash) {
        memcpy(h + hash_off - 5 * 32, ent_hash, 32);
        memcpy(h + hash_off - 7 * 32, ent_der_hash, 32);
    }
    if (nslots > 0) {
        memcpy(h + hash_off, page_hashes, (size_t)nslots * 32);
    }
    return 0;
}

static int build_signed_attrs(const uint8_t cd_sha256[32], mc_buf *set_der) {
    mc_buf all = {0};
    int r = 0;
    {
        mc_buf v = {0}, s = {0}, at = {0};
        r |= der_oid(&v, MC_OID_DATA, sizeof MC_OID_DATA) || der_wrap(&s, 0x31, &v);
        r |= der_oid(&at, MC_OID_CONTENT_TYPE, sizeof MC_OID_CONTENT_TYPE) || bput(&at, s.p, s.n) || der_wrap(&all, 0x30, &at);
        free(v.p); free(s.p); free(at.p);
    }
    {
        char ts[16];
        time_t now = time(NULL);
        struct tm g;
        gmtime_r(&now, &g);
        strftime(ts, sizeof ts, "%y%m%d%H%M%SZ", &g);
        mc_buf v = {0}, s = {0}, at = {0};
        r |= der_tlv(&v, 0x17, ts, strlen(ts)) || der_wrap(&s, 0x31, &v);
        r |= der_oid(&at, MC_OID_SIGNING_TIME, sizeof MC_OID_SIGNING_TIME) || bput(&at, s.p, s.n) || der_wrap(&all, 0x30, &at);
        free(v.p); free(s.p); free(at.p);
    }
    {
        mc_buf v = {0}, s = {0}, at = {0};
        r |= der_tlv(&v, 0x04, cd_sha256, 32) || der_wrap(&s, 0x31, &v);
        r |= der_oid(&at, MC_OID_MESSAGE_DIGEST, sizeof MC_OID_MESSAGE_DIGEST) || bput(&at, s.p, s.n) || der_wrap(&all, 0x30, &at);
        free(v.p); free(s.p); free(at.p);
    }
    {
        mc_buf seq = {0}, v = {0}, s = {0}, at = {0};
        r |= der_oid(&seq, MC_OID_SHA256, sizeof MC_OID_SHA256) || der_tlv(&seq, 0x04, cd_sha256, 32);
        r |= der_wrap(&v, 0x30, &seq) || der_wrap(&s, 0x31, &v);
        r |= der_oid(&at, MC_OID_APPLE_CDHASHES2, sizeof MC_OID_APPLE_CDHASHES2) || bput(&at, s.p, s.n) || der_wrap(&all, 0x30, &at);
        free(seq.p); free(v.p); free(s.p); free(at.p);
    }
    {
        static const char head[] =
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
            "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
            "<plist version=\"1.0\">\n<dict>\n\t<key>cdhashes</key>\n\t<array>\n\t\t<data>\n\t\t";
        static const char tail[] = "\n\t\t</data>\n\t</array>\n</dict>\n</plist>\n";
        static const char b64t[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        char b64[32];
        int k = 0;
        for (int i = 0; i < 20; i += 3) {
            uint32_t v = ((uint32_t)cd_sha256[i] << 16) |
                         (i + 1 < 20 ? ((uint32_t)cd_sha256[i + 1] << 8) : 0) |
                         (i + 2 < 20 ? cd_sha256[i + 2] : 0);
            b64[k++] = b64t[(v >> 18) & 63];
            b64[k++] = b64t[(v >> 12) & 63];
            b64[k++] = i + 1 < 20 ? b64t[(v >> 6) & 63] : '=';
            b64[k++] = i + 2 < 20 ? b64t[v & 63] : '=';
        }
        b64[k] = 0;
        mc_buf pl = {0}, v = {0}, s = {0}, at = {0};
        r |= bput(&pl, head, sizeof head - 1) || bput(&pl, b64, strlen(b64)) || bput(&pl, tail, sizeof tail - 1);
        r |= der_tlv(&v, 0x04, pl.p, pl.n) || der_wrap(&s, 0x31, &v);
        r |= der_oid(&at, MC_OID_APPLE_CDHASHES, sizeof MC_OID_APPLE_CDHASHES) || bput(&at, s.p, s.n) || der_wrap(&all, 0x30, &at);
        free(pl.p); free(v.p); free(s.p); free(at.p);
    }
    r |= der_wrap(set_der, 0x31, &all);
    free(all.p);
    return r ? -1 : 0;
}

static int build_cms(const uint8_t cd_sha256[32], SecKeyRef key, CFArrayRef chain, mc_buf *out) {
    CFIndex nc = chain ? CFArrayGetCount(chain) : 0;
    if (nc < 1) return -1;
    SecCertificateRef leaf = (SecCertificateRef)CFArrayGetValueAtIndex(chain, 0);
    CFDataRef leaf_der = SecCertificateCopyData(leaf);
    if (!leaf_der) return -1;

    mc_buf attrs = {0};
    if (build_signed_attrs(cd_sha256, &attrs)) {
        CFRelease(leaf_der);
        return -1;
    }
    CFDataRef tbs = CFDataCreate(NULL, attrs.p, (CFIndex)attrs.n);
    CFErrorRef err = NULL;
    CFDataRef sig = SecKeyCreateSignature(key, kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA256, tbs, &err);
    CFRelease(tbs);
    if (!sig) {
        if (err) CFRelease(err);
        CFRelease(leaf_der);
        free(attrs.p);
        return -1;
    }

    int r = 0;
    mc_buf si = {0}, sd = {0}, sdseq = {0}, ex = {0}, ci = {0};
    uint8_t one = 1;
    r |= der_tlv(&si, 0x02, &one, 1);
    r |= cert_issuer_serial(CFDataGetBytePtr(leaf_der), (size_t)CFDataGetLength(leaf_der), &si);
    r |= alg_sha256(&si);
    attrs.p[0] = 0xa0;
    r |= bput(&si, attrs.p, attrs.n);
    {
        mc_buf ra = {0};
        r |= der_oid(&ra, MC_OID_RSA, sizeof MC_OID_RSA) || der_tlv(&ra, 0x05, NULL, 0) || der_wrap(&si, 0x30, &ra);
        free(ra.p);
    }
    r |= der_tlv(&si, 0x04, CFDataGetBytePtr(sig), (size_t)CFDataGetLength(sig));

    r |= der_tlv(&sd, 0x02, &one, 1);
    {
        mc_buf algs = {0};
        r |= alg_sha256(&algs) || der_wrap(&sd, 0x31, &algs);
        free(algs.p);
    }
    {
        mc_buf eci = {0};
        r |= der_oid(&eci, MC_OID_DATA, sizeof MC_OID_DATA) || der_wrap(&sd, 0x30, &eci);
        free(eci.p);
    }
    {
        mc_buf certs = {0};
        for (CFIndex i = 0; i < nc; i++) {
            CFDataRef d = SecCertificateCopyData((SecCertificateRef)CFArrayGetValueAtIndex(chain, i));
            if (!d) { r = -1; continue; }
            r |= bput(&certs, CFDataGetBytePtr(d), (size_t)CFDataGetLength(d));
            CFRelease(d);
        }
        r |= der_wrap(&sd, 0xa0, &certs);
        free(certs.p);
    }
    {
        mc_buf sis = {0}, w = {0};
        r |= der_wrap(&w, 0x30, &si) || bput(&sis, w.p, w.n) || der_wrap(&sd, 0x31, &sis);
        free(w.p); free(sis.p);
    }
    r |= der_wrap(&sdseq, 0x30, &sd) || der_wrap(&ex, 0xa0, &sdseq);
    r |= der_oid(&ci, MC_OID_SIGNED_DATA, sizeof MC_OID_SIGNED_DATA) || bput(&ci, ex.p, ex.n) || der_wrap(out, 0x30, &ci);

    free(si.p); free(sd.p); free(sdseq.p); free(ex.p); free(ci.p); free(attrs.p);
    CFRelease(sig);
    CFRelease(leaf_der);
    return r ? -1 : 0;
}

static int oid_is(const uint8_t *p, const uint8_t *end, const uint8_t *oid, size_t on, const uint8_t **next) {
    uint8_t t;
    size_t l;
    const uint8_t *v = der_read(p, end, &t, &l, next);
    return v && t == 0x06 && l == on && memcmp(v, oid, on) == 0;
}

static const uint8_t *data_content(const uint8_t *ci, size_t n, size_t *out_n) {
    const uint8_t *end = ci + n, *nx;
    uint8_t t;
    size_t l;
    if (!oid_is(ci, end, MC_OID_DATA, sizeof MC_OID_DATA, &nx)) return NULL;
    const uint8_t *e0 = der_read(nx, end, &t, &l, &nx);
    if (!e0 || t != 0xa0) return NULL;
    const uint8_t *nx2, *oc = der_read(e0, e0 + l, &t, out_n, &nx2);
    return oc && t == 0x04 ? oc : NULL;
}

static int p12_with_mac(const uint8_t *p, size_t n, const char *password, mc_buf *out) {
    const uint8_t *end = p + n, *nx, *nx2;
    uint8_t t;
    size_t l, cl;
    const uint8_t *pfx = der_read(p, end, &t, &l, &nx);
    if (!pfx || t != 0x30) return -1;
    const uint8_t *pend = pfx + l;
    if (!der_read(pfx, pend, &t, &cl, &nx) || t != 0x02) return -1;
    const uint8_t *ci = der_read(nx, pend, &t, &cl, &nx2);
    if (!ci || t != 0x30 || nx2 != pend) return -1;
    size_t an;
    const uint8_t *auth = data_content(ci, cl, &an);
    if (!auth) return -1;

    CFStringRef ps = CFStringCreateWithCString(NULL, password ? password : "", kCFStringEncodingUTF8);
    if (!ps) return -1;
    CFIndex ul = CFStringGetLength(ps);
    CFIndex pl = (ul + 1) * 2;
    uint8_t *pw = calloc(1, (size_t)pl);
    if (!pw) { CFRelease(ps); return -1; }
    CFIndex got = 0;
    CFStringGetBytes(ps, CFRangeMake(0, ul), kCFStringEncodingUTF16BE, 0, false, pw, pl - 2, &got);
    CFRelease(ps);
    pl = got ? got + 2 : 0;

    enum { V = 64, IT = 2048 };
    uint8_t salt[8];
    arc4random_buf(salt, sizeof salt);
    size_t sl = V;
    size_t plen = pl ? (size_t)((pl + V - 1) / V) * V : 0;
    size_t il = sl + plen;
    uint8_t *di = malloc(V + il);
    uint8_t a[CC_SHA1_DIGEST_LENGTH];
    if (!di) { free(pw); return -1; }
    memset(di, 3, V);
    for (size_t i = 0; i < sl; i++) di[V + i] = salt[i % sizeof salt];
    for (size_t i = 0; i < plen; i++) di[V + sl + i] = pw[i % (size_t)pl];
    CC_SHA1(di, (CC_LONG)(V + il), a);
    for (int r = 1; r < IT; r++) CC_SHA1(a, sizeof a, a);
    free(di);
    free(pw);

    uint8_t mac[CC_SHA1_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA1, a, sizeof a, auth, an, mac);
    static const uint8_t OID_SHA1[] = {0x2b, 0x0e, 0x03, 0x02, 0x1a};
    const uint8_t iters[] = {0x08, 0x00};
    mc_buf alg = {0}, dg = {0}, md = {0}, body = {0};
    int r = 0;
    r |= der_oid(&alg, OID_SHA1, sizeof OID_SHA1) || der_tlv(&alg, 0x05, NULL, 0);
    r |= der_wrap(&dg, 0x30, &alg) || der_tlv(&dg, 0x04, mac, sizeof mac);
    r |= der_wrap(&md, 0x30, &dg) || der_tlv(&md, 0x04, salt, sizeof salt) || der_tlv(&md, 0x02, iters, sizeof iters);
    r |= bput(&body, pfx, (size_t)(pend - pfx)) || der_wrap(&body, 0x30, &md) || der_wrap(out, 0x30, &body);
    free(alg.p); free(dg.p); free(md.p); free(body.p);
    return r ? -1 : 0;
}

static int p12_plain(const uint8_t *p, size_t n, const uint8_t **key, size_t *key_n, const uint8_t **cert, size_t *cert_n) {
    const uint8_t *end = p + n, *nx, *c;
    uint8_t t;
    size_t l;
    *key = *cert = NULL;
    if (!(c = der_read(p, end, &t, &l, &nx)) || t != 0x30) return -1;
    const uint8_t *pend = c + l, *v = der_read(c, pend, &t, &l, &nx);
    if (!v || t != 0x02 || l != 1 || *v != 3) return -1;
    const uint8_t *ci = der_read(nx, pend, &t, &l, &nx);
    if (!ci || t != 0x30) return -1;
    size_t an;
    const uint8_t *as = data_content(ci, l, &an);
    if (!as) return -1;
    const uint8_t *asq = der_read(as, as + an, &t, &l, &nx);
    if (!asq || t != 0x30) return -1;
    for (const uint8_t *q = asq, *qend = asq + l; q < qend; ) {
        const uint8_t *ci2 = der_read(q, qend, &t, &l, &nx);
        if (!ci2 || t != 0x30) return -1;
        q = nx;
        size_t sn;
        const uint8_t *sc = data_content(ci2, l, &sn);
        if (!sc) continue;
        const uint8_t *scq = der_read(sc, sc + sn, &t, &l, &nx);
        if (!scq || t != 0x30) continue;
        for (const uint8_t *b = scq, *bend = scq + l; b < bend; ) {
            const uint8_t *bnx, *bag = der_read(b, bend, &t, &l, &bnx);
            if (!bag || t != 0x30) break;
            b = bnx;
            const uint8_t *bagend = bag + l, *vnx;
            int is_key = oid_is(bag, bagend, MC_OID_KEYBAG, sizeof MC_OID_KEYBAG, &vnx);
            int is_cert = !is_key && oid_is(bag, bagend, MC_OID_CERTBAG, sizeof MC_OID_CERTBAG, &vnx);
            if (!is_key && !is_cert) continue;
            const uint8_t *e0 = der_read(vnx, bagend, &t, &l, &vnx);
            if (!e0 || t != 0xa0) continue;
            const uint8_t *inner = der_read(e0, e0 + l, &t, &l, &vnx);
            if (!inner || t != 0x30) continue;
            const uint8_t *iend = inner + l, *x;
            if (is_key) {
                if (!der_read(inner, iend, &t, &l, &x) || t != 0x02) continue;
                if (!der_read(x, iend, &t, &l, &x) || t != 0x30) continue;
                const uint8_t *k = der_read(x, iend, &t, &l, &x);
                if (!k || t != 0x04) continue;
                *key = k;
                *key_n = l;
            } else {
                if (!der_read(inner, iend, &t, &l, &x) || t != 0x06) continue;
                const uint8_t *ce0 = der_read(x, iend, &t, &l, &x);
                if (!ce0 || t != 0xa0) continue;
                const uint8_t *cd = der_read(ce0, ce0 + l, &t, &l, &x);
                if (!cd || t != 0x04) continue;
                if (!*cert) { *cert = cd; *cert_n = l; }
            }
        }
    }
    return *key && *cert ? 0 : -1;
}

static int pfx_shaped(const uint8_t *p, size_t n) {
    if (n < 8 || p[0] != 0x30) return 0;
    size_t i = 2;
    if (p[1] & 0x80) {
        size_t k = p[1] & 0x7f;
        if (k < 1 || k > 3) return 0;
        i = 2 + k;
    }
    return i + 3 <= n && p[i] == 0x02 && p[i + 1] == 0x01 && p[i + 2] == 0x03;
}

static int p12_extract_identity(const void *p12, size_t n, const char *password, SecKeyRef *key, CFArrayRef *chain) {
    *key = NULL;
    *chain = NULL;
    CFDataRef d = CFDataCreate(NULL, p12, (CFIndex)n);
    CFStringRef pw = CFStringCreateWithCString(NULL, password ? password : "", kCFStringEncodingUTF8);
    const void *k[2] = {kSecImportExportPassphrase, NULL};
    const void *v[2] = {pw, kCFBooleanTrue};
    CFIndex nk = 1;
    if (__builtin_available(iOS 18.0, macOS 15.0, *)) {
        k[1] = kSecImportToMemoryOnly;
        nk = 2;
    }
    CFDictionaryRef opt = CFDictionaryCreate(NULL, k, v, nk, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFArrayRef items = NULL;
    OSStatus st = SecPKCS12Import(d, opt, &items);
    if (st == errSecDecode) {
        mc_buf m = {0};
        if (!p12_with_mac(p12, n, password, &m)) {
            CFDataRef d2 = CFDataCreate(NULL, m.p, (CFIndex)m.n);
            if (items) CFRelease(items);
            items = NULL;
            st = SecPKCS12Import(d2, opt, &items);
            CFRelease(d2);
            if (st == errSecDecode) st = errSecAuthFailed;
        }
        free(m.p);
    }
    CFRelease(d);
    CFRelease(pw);
    CFRelease(opt);
    if (st == errSecSuccess && items && CFArrayGetCount(items) > 0) {
        CFDictionaryRef it = CFArrayGetValueAtIndex(items, 0);
        SecIdentityRef id = (SecIdentityRef)CFDictionaryGetValue(it, kSecImportItemIdentity);
        CFArrayRef ch = CFDictionaryGetValue(it, kSecImportItemCertChain);
        if (id && SecIdentityCopyPrivateKey(id, key) == errSecSuccess) {
            if (ch && CFArrayGetCount(ch) > 0) {
                *chain = CFRetain(ch);
            } else {
                SecCertificateRef c = NULL;
                SecIdentityCopyCertificate(id, &c);
                if (c) {
                    const void *cv[] = {c};
                    *chain = CFArrayCreate(NULL, cv, 1, &kCFTypeArrayCallBacks);
                    CFRelease(c);
                }
            }
        }
        CFRelease(items);
        if (*key && *chain) return 0;
        if (*key) CFRelease(*key);
        if (*chain) CFRelease(*chain);
        *key = NULL;
        *chain = NULL;
        return -2;
    }
    if (items) CFRelease(items);

    const uint8_t *kd = NULL, *cd = NULL;
    size_t kn = 0, cn = 0;
    if (p12_plain(p12, n, &kd, &kn, &cd, &cn) == 0) {
        CFDataRef kdat = CFDataCreate(NULL, kd, (CFIndex)kn);
        CFDataRef cdat = CFDataCreate(NULL, cd, (CFIndex)cn);
        const void *ak[] = {kSecAttrKeyType, kSecAttrKeyClass};
        const void *av[] = {kSecAttrKeyTypeRSA, kSecAttrKeyClassPrivate};
        CFDictionaryRef ka = CFDictionaryCreate(NULL, ak, av, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        *key = SecKeyCreateWithData(kdat, ka, NULL);
        SecCertificateRef c = SecCertificateCreateWithData(NULL, cdat);
        CFRelease(ka);
        CFRelease(kdat);
        CFRelease(cdat);
        if (*key && c) {
            const void *cv[] = {c};
            *chain = CFArrayCreate(NULL, cv, 1, &kCFTypeArrayCallBacks);
            CFRelease(c);
            return 0;
        }
        if (c) CFRelease(c);
        if (*key) CFRelease(*key);
        *key = NULL;
    }
    return (int)(st ? st : -1);
}

static void json_str(const char *j, const char *key, char *out, size_t n) {
    if (out && n) out[0] = 0;
    if (!j || !key || !out || !n) return;
    char pat[64];
    snprintf(pat, sizeof pat, "\"%s\"", key);
    const char *p = strstr(j, pat);
    if (!p) return;
    p = strchr(p + strlen(pat), ':');
    if (!p) return;
    p++;
    while (*p == ' ' || *p == '\t') p++;
    if (*p != '"') return;
    p++;
    size_t i = 0;
    while (*p && *p != '"' && i + 1 < n) out[i++] = *p++;
    out[i] = 0;
}

static int write_text_atomic(const char *path, const char *text) {
    char tmp[1100];
    snprintf(tmp, sizeof tmp, "%s.tmp", path);
    FILE *f = fopen(tmp, "wb");
    if (!f) return -1;
    int ok = fputs(text, f) >= 0;
    if (fclose(f) != 0) ok = 0;
    if (!ok || rename(tmp, path) != 0) {
        unlink(tmp);
        return -1;
    }
    return 0;
}

int mc_read_profile_team(const char *app_bundle_path, char *team_out, size_t team_n) {
    if (team_out && team_n) team_out[0] = 0;
    if (!app_bundle_path || !team_out || !team_n) return -1;
    char p[1024];
    snprintf(p, sizeof p, "%s/embedded.mobileprovision", app_bundle_path);
    size_t n = 0;
    uint8_t *raw = slurp_file(p, &n);
    if (!raw) return -1;

    int rc = -1;
    const char *xml_start = NULL;
    const char *xml_end = NULL;
    for (size_t i = 0; i + 6 < n; i++) {
        if (!xml_start && memcmp(raw + i, "<plist", 6) == 0) xml_start = (const char *)(raw + i);
        if (xml_start && i + 8 <= n && memcmp(raw + i, "</plist>", 8) == 0) {
            xml_end = (const char *)(raw + i + 8);
            break;
        }
    }
    if (xml_start && xml_end && xml_end > xml_start) {
        CFDataRef xd = CFDataCreate(NULL, (const UInt8 *)xml_start, (CFIndex)(xml_end - xml_start));
        if (xd) {
            CFPropertyListRef pl = CFPropertyListCreateWithData(NULL, xd, kCFPropertyListImmutable, NULL, NULL);
            if (pl && CFGetTypeID(pl) == CFDictionaryGetTypeID()) {
                CFArrayRef arr = CFDictionaryGetValue((CFDictionaryRef)pl, CFSTR("TeamIdentifier"));
                if (arr && CFGetTypeID(arr) == CFArrayGetTypeID() && CFArrayGetCount(arr) > 0) {
                    CFStringRef ts = CFArrayGetValueAtIndex(arr, 0);
                    if (ts && CFGetTypeID(ts) == CFStringGetTypeID() &&
                        CFStringGetCString(ts, team_out, (CFIndex)team_n, kCFStringEncodingUTF8)) {
                        rc = 0;
                    }
                }
            }
            if (pl) CFRelease(pl);
            CFRelease(xd);
        }
    }
    free(raw);
    return rc;
}

int mc_read_profile_appid(const char *app_bundle_path, char *appid_out, size_t appid_n) {
    if (appid_out && appid_n) appid_out[0] = 0;
    if (!app_bundle_path || !appid_out || !appid_n) return -1;
    char p[1024];
    snprintf(p, sizeof p, "%s/embedded.mobileprovision", app_bundle_path);
    size_t n = 0;
    uint8_t *raw = slurp_file(p, &n);
    if (!raw) return -1;

    int rc = -1;
    const char *xml_start = NULL;
    const char *xml_end = NULL;
    for (size_t i = 0; i + 6 < n; i++) {
        if (!xml_start && memcmp(raw + i, "<plist", 6) == 0) xml_start = (const char *)(raw + i);
        if (xml_start && i + 8 <= n && memcmp(raw + i, "</plist>", 8) == 0) {
            xml_end = (const char *)(raw + i + 8);
            break;
        }
    }
    if (xml_start && xml_end && xml_end > xml_start) {
        CFDataRef xd = CFDataCreate(NULL, (const UInt8 *)xml_start, (CFIndex)(xml_end - xml_start));
        if (xd) {
            CFPropertyListRef pl = CFPropertyListCreateWithData(NULL, xd, kCFPropertyListImmutable, NULL, NULL);
            if (pl && CFGetTypeID(pl) == CFDictionaryGetTypeID()) {
                CFDictionaryRef ents = CFDictionaryGetValue((CFDictionaryRef)pl, CFSTR("Entitlements"));
                if (ents && CFGetTypeID(ents) == CFDictionaryGetTypeID()) {
                    CFStringRef appid = CFDictionaryGetValue(ents, CFSTR("application-identifier"));
                    if (appid && CFGetTypeID(appid) == CFStringGetTypeID() &&
                        CFStringGetCString(appid, appid_out, (CFIndex)appid_n, kCFStringEncodingUTF8)) {
                        rc = 0;
                    }
                }
            }
            if (pl) CFRelease(pl);
            CFRelease(xd);
        }
    }
    free(raw);
    return rc;
}

int mc_profile_trusts_cert(const char *app_bundle_path, const char *app_support_dir) {
    if (!app_bundle_path || !app_support_dir) return -1;
    char cp[1100], pp[1100];
    int n_cp = snprintf(cp, sizeof cp, "%s/cert_0.der", app_support_dir);
    int n_pp = snprintf(pp, sizeof pp, "%s/embedded.mobileprovision", app_bundle_path);
    if (n_cp <= 0 || (size_t)n_cp >= sizeof cp || n_pp <= 0 || (size_t)n_pp >= sizeof pp) return -1;
    size_t cert_n = 0, raw_n = 0;
    uint8_t *cert_der = slurp_file(cp, &cert_n);
    if (!cert_der || cert_n == 0) { free(cert_der); return -1; }
    uint8_t *raw = slurp_file(pp, &raw_n);
    if (!raw || raw_n == 0) { free(cert_der); free(raw); return -1; }

    int rc = -1;
    const char *xml_start = NULL, *xml_end = NULL;
    for (size_t i = 0; i + 6 < raw_n; i++) {
        if (!xml_start && memcmp(raw + i, "<plist", 6) == 0) xml_start = (const char *)(raw + i);
        if (xml_start && i + 8 <= raw_n && memcmp(raw + i, "</plist>", 8) == 0) {
            xml_end = (const char *)(raw + i + 8);
            break;
        }
    }
    if (xml_start && xml_end && xml_end > xml_start) {
        CFDataRef xd = CFDataCreate(NULL, (const UInt8 *)xml_start, (CFIndex)(xml_end - xml_start));
        if (xd) {
            CFPropertyListRef pl = CFPropertyListCreateWithData(NULL, xd, kCFPropertyListImmutable, NULL, NULL);
            if (pl && CFGetTypeID(pl) == CFDictionaryGetTypeID()) {
                CFArrayRef arr = CFDictionaryGetValue((CFDictionaryRef)pl, CFSTR("DeveloperCertificates"));
                if (arr && CFGetTypeID(arr) == CFArrayGetTypeID()) {
                    rc = 0;
                    CFIndex n = CFArrayGetCount(arr);
                    for (CFIndex i = 0; i < n; i++) {
                        CFDataRef d = CFArrayGetValueAtIndex(arr, i);
                        if (d && CFGetTypeID(d) == CFDataGetTypeID() &&
                            (size_t)CFDataGetLength(d) == cert_n &&
                            memcmp(CFDataGetBytePtr(d), cert_der, cert_n) == 0) {
                            rc = 1;
                            break;
                        }
                    }
                }
            }
            if (pl) CFRelease(pl);
            CFRelease(xd);
        }
    }
    free(raw);
    free(cert_der);
    return rc;
}

int mc_read_macho_team(const char *path, char *team_out, size_t team_n) {
    if (team_out && team_n) team_out[0] = 0;
    if (!path || !team_out || !team_n) return -1;
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    struct stat st;
    if (fstat(fileno(f), &st) != 0 || st.st_size < (off_t)sizeof(struct mc_mach_header_64)) {
        fclose(f);
        return -1;
    }
    uint64_t file_size = (uint64_t)st.st_size;
    struct mc_mach_header_64 mh;
    if (fread(&mh, sizeof mh, 1, f) != 1 || mh.magic != MC_MH_MAGIC_64 || mh.cputype != MC_CPU_TYPE_ARM64) {
        fclose(f);
        return -1;
    }
    if (mh.sizeofcmds == 0 || mh.sizeofcmds > (64u * 1024u * 1024u) ||
        (uint64_t)mh.sizeofcmds > file_size - sizeof(mh)) {
        fclose(f);
        return -1;
    }
    uint8_t *cmds = malloc(mh.sizeofcmds);
    if (!cmds) { fclose(f); return -1; }
    if (fread(cmds, 1, mh.sizeofcmds, f) != mh.sizeofcmds) {
        free(cmds);
        fclose(f);
        return -1;
    }
    uint32_t sig_off = 0, sig_size = 0;
    size_t off = 0;
    for (uint32_t i = 0; i < mh.ncmds && off <= (size_t)mh.sizeofcmds &&
                         (size_t)mh.sizeofcmds - off >= sizeof(struct mc_load_command); i++) {
        struct mc_load_command lc;
        memcpy(&lc, cmds + off, sizeof lc);
        if (lc.cmdsize < 8 || (lc.cmdsize % 4u) != 0 || lc.cmdsize > (size_t)mh.sizeofcmds - off) break;
        if (lc.cmd == MC_LC_CODE_SIGNATURE && lc.cmdsize >= sizeof(struct mc_linkedit_data_command)) {
            struct mc_linkedit_data_command sc;
            memcpy(&sc, cmds + off, sizeof sc);
            sig_off = sc.dataoff;
            sig_size = sc.datasize;
            break;
        }
        off += lc.cmdsize;
    }
    free(cmds);
    if (!sig_off || sig_size < 12 || (uint64_t)sig_off >= file_size ||
        (uint64_t)sig_size > file_size - (uint64_t)sig_off) {
        fclose(f);
        return -1;
    }

    uint8_t *sb = malloc(sig_size);
    if (!sb) { fclose(f); return -1; }
    int rc = -1;
    if (fseeko(f, (off_t)sig_off, SEEK_SET) == 0 && fread(sb, 1, sig_size, f) == sig_size) {
        if (rd32be(sb) == 0xfade0cc0) {
            uint32_t cnt = rd32be(sb + 8);
            size_t max_entries = ((size_t)sig_size - 12u) / 8u;
            for (uint32_t i = 0; i < cnt && (size_t)i < max_entries; i++) {
                uint32_t type = rd32be(sb + 12 + (size_t)i * 8u);
                uint32_t boff = rd32be(sb + 16 + (size_t)i * 8u);
                if (type == 0 && sig_size >= 52u && boff <= sig_size - 52u && rd32be(sb + boff) == 0xfade0c02) {
                    uint32_t toff = rd32be(sb + boff + 48);
                    if (toff > 0 && toff < sig_size - boff) {
                        size_t maxl = (size_t)sig_size - (size_t)boff - (size_t)toff;
                        const char *tstr = (const char *)(sb + boff + toff);
                        size_t sl = strnlen(tstr, maxl);
                        if (sl > 0 && sl < maxl) {
                            snprintf(team_out, team_n, "%.*s", (int)sl, tstr);
                            rc = 0;
                        }
                    }
                    break;
                }
            }
        }
    }
    free(sb);
    fclose(f);
    return rc;
}

int mc_p12_import(const char *app_support_dir,
                  const uint8_t *p12, size_t len,
                  const char *password,
                  char *team_out, size_t team_n,
                  char *cn_out, size_t cn_n,
                  char *why, size_t why_n) {
    if (team_out && team_n) team_out[0] = 0;
    if (cn_out && cn_n) cn_out[0] = 0;
    if (why && why_n) why[0] = 0;
    if (!app_support_dir || !p12 || !len) {
        if (why && why_n) snprintf(why, why_n, "No certificate bytes");
        return -1;
    }

    SecKeyRef key = NULL;
    CFArrayRef chain = NULL;
    int rc = p12_extract_identity(p12, len, password, &key, &chain);
    if (rc != 0 || !key || !chain || CFArrayGetCount(chain) < 1) {
        if (key) CFRelease(key);
        if (chain) CFRelease(chain);
        if (rc == errSecAuthFailed) return 1;
        if (rc == errSecDecode && pfx_shaped(p12, len) && (!password || !password[0])) return 1;
        if (why && why_n) snprintf(why, why_n, "Failed to parse .p12 (status %d)", rc);
        return -1;
    }

    SecCertificateRef leaf = (SecCertificateRef)CFArrayGetValueAtIndex(chain, 0);
    CFDataRef leaf_der = SecCertificateCopyData(leaf);
    if (!leaf_der) {
        CFRelease(key);
        CFRelease(chain);
        if (why && why_n) snprintf(why, why_n, "Missing leaf certificate DER");
        return -1;
    }

    char team[64] = "";
    cert_team_from_der(CFDataGetBytePtr(leaf_der), (size_t)CFDataGetLength(leaf_der), team, sizeof team);
    char cn[256] = "";
    CFStringRef summary = SecCertificateCopySubjectSummary(leaf);
    if (summary) {
        CFStringGetCString(summary, cn, sizeof cn, kCFStringEncodingUTF8);
        CFRelease(summary);
    }

    uint8_t sha1[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(CFDataGetBytePtr(leaf_der), (CC_LONG)CFDataGetLength(leaf_der), sha1);
    CFRelease(leaf_der);
    char sha_hex[41];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) snprintf(sha_hex + i * 2, 3, "%02x", sha1[i]);

    char label[96];
    snprintf(label, sizeof label, MC_KC_PREFIX "%s", sha_hex);

#ifdef MC_UNIT_TEST
    if (g_mc_test_key) CFRelease(g_mc_test_key);
    g_mc_test_key = (SecKeyRef)CFRetain(key);
    snprintf(g_mc_test_label, sizeof g_mc_test_label, "%s", label);
#else
    CFStringRef kc_label = CFStringCreateWithCString(NULL, label, kCFStringEncodingUTF8);
    const void *dk[] = {kSecClass, kSecAttrLabel};
    const void *dv1[] = {kSecClassKey, kc_label};
    const void *dv2[] = {kSecClassCertificate, kc_label};
    CFDictionaryRef d1 = CFDictionaryCreate(NULL, dk, dv1, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionaryRef d2 = CFDictionaryCreate(NULL, dk, dv2, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    SecItemDelete(d1);
    SecItemDelete(d2);
    CFRelease(d1);
    CFRelease(d2);

    const void *ak[] = {kSecClass, kSecValueRef, kSecAttrLabel, kSecAttrAccessible};
    const void *av1[] = {kSecClassKey, key, kc_label, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly};
    const void *av2[] = {kSecClassCertificate, leaf, kc_label, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly};
    CFDictionaryRef q1 = CFDictionaryCreate(NULL, ak, av1, 4, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionaryRef q2 = CFDictionaryCreate(NULL, ak, av2, 4, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    OSStatus s1 = SecItemAdd(q1, NULL);
    OSStatus s2 = SecItemAdd(q2, NULL);
    CFRelease(q1);
    CFRelease(q2);
    CFRelease(kc_label);
    if (s1 == errSecDuplicateItem) s1 = 0;
    if (s2 == errSecDuplicateItem) s2 = 0;
    if (s1 || s2) {
        CFRelease(key);
        CFRelease(chain);
        if (why && why_n) snprintf(why, why_n, "Keychain store failed (%d / %d)", (int)s1, (int)s2);
        return -1;
    }
#endif

    if (ensure_dir(app_support_dir) != 0) {
        CFRelease(key);
        CFRelease(chain);
        if (why && why_n) snprintf(why, why_n, "Cannot create app support dir");
        return -1;
    }
    CFIndex nc = CFArrayGetCount(chain);
    for (CFIndex i = 0; i < nc; i++) {
        CFDataRef cd = SecCertificateCopyData((SecCertificateRef)CFArrayGetValueAtIndex(chain, i));
        if (!cd) continue;
        char cp[1100];
        snprintf(cp, sizeof cp, "%s/cert_%ld.der", app_support_dir, (long)i);
        FILE *f = fopen(cp, "wb");
        if (f) {
            fwrite(CFDataGetBytePtr(cd), 1, (size_t)CFDataGetLength(cd), f);
            fclose(f);
        }
        CFRelease(cd);
    }

    char jp[1100], jtxt[768];
    snprintf(jp, sizeof jp, "%s/identity.json", app_support_dir);
    snprintf(jtxt, sizeof jtxt,
             "{\"team\":\"%s\",\"cn\":\"%s\",\"cert_sha1\":\"%s\",\"n_certs\":%ld}\n",
             team, cn, sha_hex, (long)nc);
    int wr = write_text_atomic(jp, jtxt);
    CFRelease(key);
    CFRelease(chain);
    if (wr != 0) {
        if (why && why_n) snprintf(why, why_n, "Failed writing identity.json");
        return -1;
    }
    if (team_out && team_n) snprintf(team_out, team_n, "%s", team);
    if (cn_out && cn_n) snprintf(cn_out, cn_n, "%s", cn);
    return 0;
}

static int contains_ascii_ci(const uint8_t *hay, size_t hay_n, const char *needle) {
    size_t nn = strlen(needle);
    if (!hay || hay_n < nn || nn == 0) return 0;
    for (size_t i = 0; i + nn <= hay_n; i++) {
        if (strncasecmp((const char *)(hay + i), needle, nn) == 0) return 1;
    }
    return 0;
}

void mc_append_apple_chain_if_needed(CFMutableArrayRef chain) {
    if (!chain || CFArrayGetCount(chain) != 1) return;
    SecCertificateRef leaf = (SecCertificateRef)CFArrayGetValueAtIndex(chain, 0);
    CFStringRef summary = leaf ? SecCertificateCopySubjectSummary(leaf) : NULL;
    char sbuf[256] = "";
    if (summary) {
        CFStringGetCString(summary, sbuf, sizeof sbuf, kCFStringEncodingUTF8);
        CFRelease(summary);
    }
    int is_apple = (strstr(sbuf, "Apple Development") != NULL ||
                    strstr(sbuf, "Apple Distribution") != NULL ||
                    strstr(sbuf, "iPhone Developer") != NULL ||
                    strstr(sbuf, "iPhone Distribution") != NULL ||
                    strstr(sbuf, "Mac Developer") != NULL ||
                    strstr(sbuf, "3rd Party Mac Developer") != NULL);
    if (!is_apple && leaf) {
        CFDataRef leaf_der = SecCertificateCopyData(leaf);
        if (leaf_der) {
            is_apple = contains_ascii_ci(CFDataGetBytePtr(leaf_der),
                                         (size_t)CFDataGetLength(leaf_der),
                                         "Apple Worldwide Developer Relations");
            CFRelease(leaf_der);
        }
    }
    if (!is_apple) {
        return;
    }
    const struct { const uint8_t *p; size_t n; } extra[2] = {
        {MC_WWDR_G3, sizeof MC_WWDR_G3},
        {MC_APPLE_ROOT, sizeof MC_APPLE_ROOT},
    };
    for (size_t i = 0; i < 2; i++) {
        CFDataRef d = CFDataCreate(NULL, extra[i].p, (CFIndex)extra[i].n);
        SecCertificateRef c = d ? SecCertificateCreateWithData(NULL, d) : NULL;
        if (d) CFRelease(d);
        if (c) {
            CFArrayAppendValue(chain, c);
            CFRelease(c);
        }
    }
}

int mc_load_saved_identity(const char *app_support_dir,
                           SecKeyRef *key_out, CFArrayRef *chain_out,
                           char *team_out, size_t team_n,
                           char *cn_out, size_t cn_n) {
    if (key_out) *key_out = NULL;
    if (chain_out) *chain_out = NULL;
    if (team_out && team_n) team_out[0] = 0;
    if (cn_out && cn_n) cn_out[0] = 0;
    if (!app_support_dir || !key_out || !chain_out) return -1;

    char jp[1100];
    snprintf(jp, sizeof jp, "%s/identity.json", app_support_dir);
    size_t jn = 0;
    uint8_t *jb = slurp_file(jp, &jn);
    if (!jb) return -1;

    char sha[64] = "", team[64] = "", cn[256] = "";
    json_str((const char *)jb, "cert_sha1", sha, sizeof sha);
    json_str((const char *)jb, "team", team, sizeof team);
    json_str((const char *)jb, "cn", cn, sizeof cn);
    int n_certs = 1;
    const char *ncp = strstr((const char *)jb, "\"n_certs\"");
    if (ncp) {
        const char *col = strchr(ncp, ':');
        if (col) n_certs = atoi(col + 1);
    }
    if (n_certs < 1) n_certs = 1;
    if (n_certs > 16) n_certs = 16;
    free(jb);
    if (!sha[0]) return -1;

    char label[96];
    snprintf(label, sizeof label, MC_KC_PREFIX "%s", sha);
    CFTypeRef key_ref = NULL;

#ifdef MC_UNIT_TEST
    if (!g_mc_test_key || strcmp(g_mc_test_label, label) != 0) return -1;
    key_ref = CFRetain(g_mc_test_key);
#else
    CFStringRef kc_label = CFStringCreateWithCString(NULL, label, kCFStringEncodingUTF8);
    const void *qk[] = {kSecClass, kSecAttrLabel, kSecReturnRef, kSecMatchLimit};
    const void *qv[] = {kSecClassKey, kc_label, kCFBooleanTrue, kSecMatchLimitOne};
    CFDictionaryRef q = CFDictionaryCreate(NULL, qk, qv, 4, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    OSStatus st = SecItemCopyMatching(q, &key_ref);
    CFRelease(q);
    CFRelease(kc_label);
    if (st != errSecSuccess || !key_ref) return -1;
#endif

    CFMutableArrayRef arr = CFArrayCreateMutable(NULL, n_certs, &kCFTypeArrayCallBacks);
    for (int i = 0; i < n_certs; i++) {
        char cp[1100];
        snprintf(cp, sizeof cp, "%s/cert_%d.der", app_support_dir, i);
        size_t dn = 0;
        uint8_t *db = slurp_file(cp, &dn);
        if (!db) continue;
        CFDataRef cd = CFDataCreate(NULL, db, (CFIndex)dn);
        free(db);
        if (cd) {
            SecCertificateRef cert = SecCertificateCreateWithData(NULL, cd);
            CFRelease(cd);
            if (cert) {
                CFArrayAppendValue(arr, cert);
                CFRelease(cert);
            }
        }
    }
    if (CFArrayGetCount(arr) < 1) {
        CFRelease(arr);
        CFRelease(key_ref);
        return -1;
    }
    mc_append_apple_chain_if_needed(arr);

    *key_out = (SecKeyRef)key_ref;
    *chain_out = arr;
    if (team_out && team_n) snprintf(team_out, team_n, "%s", team);
    if (cn_out && cn_n) snprintf(cn_out, cn_n, "%s", cn);
    return 0;
}

int mc_resign_macho_file(const char *path,
                         const char *ident, const char *team, const char *appid,
                         SecKeyRef key, CFArrayRef chain,
                         char *why, size_t why_n) {
#define FAIL(...) do { \
    if (why && why_n) snprintf(why, why_n, __VA_ARGS__); \
    if (in_fd >= 0) close(in_fd); \
    if (out_fd >= 0) close(out_fd); \
    if (tmp_created) unlink(tmp); \
    free(cmds); free(hdr_buf); free(page_hashes); free(io_buf); \
    free(cd.p); free(cms.p); free(req.p); free(sb.p); free(ex.p); free(ed.p); \
    return -1; \
} while (0)

    static atomic_uint_fast64_t s_sign_seq = 0;
    int in_fd = -1, out_fd = -1;
    int tmp_created = 0;
    char tmp[1280] = "";
    uint8_t *cmds = NULL, *hdr_buf = NULL, *page_hashes = NULL, *io_buf = NULL;
    mc_buf cd = {0}, cms = {0}, req = {0}, sb = {0}, ex = {0}, ed = {0};
    if (why && why_n) why[0] = 0;
    int is_adhoc = 0;
#if TARGET_OS_SIMULATOR
    if (!key || !chain || CFArrayGetCount(chain) < 1) {
        is_adhoc = 1;
        team = NULL;
    }
#endif
    if (!path || (!is_adhoc && (!key || !chain || CFArrayGetCount(chain) < 1))) FAIL("Invalid signing arguments");

    in_fd = open(path, O_RDONLY);
    if (in_fd < 0) FAIL("Cannot open Mach-O %s (%s)", path, strerror(errno));
    struct stat st_in;
    if (fstat(in_fd, &st_in) != 0 || !S_ISREG(st_in.st_mode) || st_in.st_size < (off_t)sizeof(struct mc_mach_header_64)) {
        FAIL("Cannot read Mach-O %s", path);
    }
    uint64_t n = (uint64_t)st_in.st_size;

    struct mc_mach_header_64 mh_val;
    if (pread_full(in_fd, &mh_val, sizeof mh_val, 0) != 0) FAIL("Cannot read Mach-O header %s", path);
    const struct mc_mach_header_64 *mh = &mh_val;
    if (mh->magic != MC_MH_MAGIC_64 || mh->cputype != MC_CPU_TYPE_ARM64) {
        FAIL("Not a thin arm64 Mach-O");
    }
    if (mh->sizeofcmds == 0 || mh->sizeofcmds > (64u * 1024u * 1024u) ||
        (uint64_t)mh->sizeofcmds > n - sizeof *mh) {
        FAIL("Truncated Mach-O load commands");
    }

    cmds = malloc(mh->sizeofcmds);
    if (!cmds) FAIL("Out of memory");
    if (pread_full(in_fd, cmds, mh->sizeofcmds, (off_t)sizeof *mh) != 0) {
        FAIL("Cannot read Mach-O load commands %s", path);
    }

    const uint8_t *lc = cmds;
    const uint8_t *lc_end = lc + mh->sizeofcmds;
    ptrdiff_t sig_off_in_hdr = -1;
    ptrdiff_t le_off_in_hdr = -1;
    uint64_t text_off = 0, text_size = 0, le_fileoff = 0;
    uint64_t min_data_off = n;
    uint32_t existing_limit = 0, existing_sig_size = 0;

    for (uint32_t i = 0; i < mh->ncmds && (size_t)(lc_end - lc) >= sizeof(struct mc_load_command); i++) {
        struct mc_load_command c;
        memcpy(&c, lc, sizeof c);
        if (c.cmdsize < 8 || (c.cmdsize % 4u) != 0 || c.cmdsize > (size_t)(lc_end - lc)) FAIL("Bad load command size");
        if (c.cmd == MC_LC_CODE_SIGNATURE && c.cmdsize >= sizeof(struct mc_linkedit_data_command)) {
            sig_off_in_hdr = (ptrdiff_t)sizeof *mh + (lc - cmds);
            struct mc_linkedit_data_command sc;
            memcpy(&sc, lc, sizeof sc);
            existing_limit = sc.dataoff;
            existing_sig_size = sc.datasize;
        } else if (c.cmd == MC_LC_SEGMENT_64 && c.cmdsize >= sizeof(struct mc_segment_command_64)) {
            struct mc_segment_command_64 s;
            memcpy(&s, lc, sizeof s);
            if (strncmp(s.segname, "__LINKEDIT", 16) == 0) {
                le_off_in_hdr = (ptrdiff_t)sizeof *mh + (lc - cmds);
                le_fileoff = s.fileoff;
            } else if (strncmp(s.segname, "__TEXT", 16) == 0) {
                text_off = s.fileoff;
                text_size = s.filesize;
            }
            if (strncmp(s.segname, "__PAGEZERO", 16) != 0 && s.fileoff > 0 && s.filesize > 0 && s.fileoff < min_data_off) {
                min_data_off = s.fileoff;
            }
            const uint8_t *sp = lc + sizeof(struct mc_segment_command_64);
            const uint8_t *cmd_end = lc + c.cmdsize;
            for (uint32_t j = 0; j < s.nsects && (size_t)(cmd_end - sp) >= sizeof(struct mc_section_64); j++) {
                struct mc_section_64 sec;
                memcpy(&sec, sp, sizeof sec);
                if (sec.offset > 0 && sec.offset < min_data_off) min_data_off = sec.offset;
                sp += sizeof(struct mc_section_64);
            }
        }
        lc += c.cmdsize;
    }
    free(cmds);
    cmds = NULL;
    if (le_off_in_hdr < 0) FAIL("Missing __LINKEDIT segment");

    if ((!ident || !ident[0]) && appid && appid[0]) {
        const char *dot = strchr(appid, '.');
        if (dot && dot[1]) ident = dot + 1;
    }

    char ident_buf[512] = "";
    if (!ident || !ident[0]) {
        if (sig_off_in_hdr >= 0 && existing_limit <= n && existing_sig_size <= n - existing_limit && existing_sig_size >= 12) {
            size_t peek_n = existing_sig_size < 65536u ? existing_sig_size : 65536u;
            uint8_t *sbp = malloc(peek_n);
            if (sbp && pread_full(in_fd, sbp, peek_n, (off_t)existing_limit) == 0) {
                uint32_t cnt = rd32be(sbp) == 0xfade0cc0 ? rd32be(sbp + 8) : 0;
                size_t max_entries = (peek_n - 12u) / 8u;
                for (uint32_t i = 0; i < cnt && (size_t)i < max_entries; i++) {
                    uint32_t type = rd32be(sbp + 12 + (size_t)i * 8u);
                    uint32_t boff = rd32be(sbp + 16 + (size_t)i * 8u);
                    if (type == 0 && boff <= peek_n - 24u && rd32be(sbp + boff) == 0xfade0c02) {
                        uint32_t io = rd32be(sbp + boff + 20);
                        if (io < peek_n - boff) {
                            size_t maxl = peek_n - (size_t)boff - (size_t)io;
                            const char *istr = (const char *)(sbp + boff + io);
                            size_t sl = strnlen(istr, maxl);
                            if (sl > 0 && sl < maxl) {
                                snprintf(ident_buf, sizeof ident_buf, "%.*s", (int)sl, istr);
                            }
                        }
                        break;
                    }
                }
            }
            free(sbp);
        }
        if (!ident_buf[0]) {
            const char *base = strrchr(path, '/');
            snprintf(ident_buf, sizeof ident_buf, "%s", base ? base + 1 : path);
        }
        ident = ident_buf;
    }

    uint32_t limit = 0;
    int appended_lc = 0;
    size_t new_hdr_end = sizeof *mh + (size_t)mh->sizeofcmds;
    if (sig_off_in_hdr >= 0) {
        limit = existing_limit;
        if (limit < new_hdr_end || (uint64_t)limit > n || le_fileoff > (uint64_t)limit) {
            FAIL("Invalid LC_CODE_SIGNATURE offset");
        }
    } else {
        if (mh->ncmds == UINT32_MAX ||
            mh->sizeofcmds > UINT32_MAX - (uint32_t)sizeof(struct mc_linkedit_data_command) ||
            n > (uint64_t)UINT32_MAX - 15u) {
            FAIL("Mach-O header size overflow");
        }
        new_hdr_end = sizeof *mh + (size_t)mh->sizeofcmds + sizeof(struct mc_linkedit_data_command);
        if (new_hdr_end > min_data_off || new_hdr_end > n) {
            FAIL("Insufficient header padding to insert LC_CODE_SIGNATURE");
        }
        limit = (uint32_t)((n + 15u) & ~(uint64_t)15u);
        if (le_fileoff > (uint64_t)limit) FAIL("Invalid __LINKEDIT offset");
        sig_off_in_hdr = (ptrdiff_t)(sizeof *mh + mh->sizeofcmds);
        appended_lc = 1;
    }

    uint32_t nslots = (uint32_t)(((uint64_t)limit + CS_PAGE - 1u) >> CS_PAGE_SHIFT);
    uint32_t hdr_pages = (uint32_t)((new_hdr_end + CS_PAGE - 1u) >> CS_PAGE_SHIFT);
    if (hdr_pages == 0) hdr_pages = 1;
    if (hdr_pages > nslots) hdr_pages = nslots;
    size_t hdr_bytes = (size_t)(((uint64_t)hdr_pages << CS_PAGE_SHIFT) < (uint64_t)limit
                                    ? ((uint64_t)hdr_pages << CS_PAGE_SHIFT)
                                    : (uint64_t)limit);
    if (hdr_bytes < new_hdr_end) FAIL("Header region smaller than load commands");

    hdr_buf = calloc(1, hdr_bytes);
    page_hashes = calloc(nslots ? nslots : 1, 32);
    enum { MC_STREAM_BUF_SZ = 65536 }; // 4 * CS_PAGE
    io_buf = malloc(MC_STREAM_BUF_SZ);
    if (!hdr_buf || !page_hashes || !io_buf) FAIL("Out of memory");

    uint64_t seq = atomic_fetch_add(&s_sign_seq, 1) + 1;
    if (snprintf(tmp, sizeof tmp, "%s.signing.%ld.%llu.tmp", path, (long)getpid(), (unsigned long long)seq) >= (int)sizeof tmp) {
        FAIL("Temporary path too long");
    }
    out_fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (out_fd < 0) FAIL("Cannot create temp file %s (%s)", tmp, strerror(errno));
    tmp_created = 1;

    // Single-pass stream [0, limit): write bytes to temp file, retain hdr_bytes in RAM,
    // and hash pages >= hdr_pages on the fly without retaining the full Mach-O in RAM.
    uint64_t cur = 0;
    while (cur < (uint64_t)limit) {
        uint64_t rem = (uint64_t)limit - cur;
        size_t chunk = rem < (uint64_t)MC_STREAM_BUF_SZ ? (size_t)rem : (size_t)MC_STREAM_BUF_SZ;
        size_t file_avail = (cur < n) ? (size_t)((n - cur) < (uint64_t)chunk ? (n - cur) : (uint64_t)chunk) : 0;
        if (file_avail > 0) {
            if (pread_full(in_fd, io_buf, file_avail, (off_t)cur) != 0) {
                FAIL("Failed reading Mach-O stream at %llu", (unsigned long long)cur);
            }
        }
        if (chunk > file_avail) {
            memset(io_buf + file_avail, 0, chunk - file_avail);
        }
        if (write_full_fd(out_fd, io_buf, chunk) != 0) {
            FAIL("Failed writing Mach-O stream at %llu (%s)", (unsigned long long)cur, strerror(errno));
        }

        if (cur < (uint64_t)hdr_bytes) {
            size_t copy_hdr = ((uint64_t)hdr_bytes - cur) < (uint64_t)chunk ? (size_t)((uint64_t)hdr_bytes - cur) : chunk;
            memcpy(hdr_buf + cur, io_buf, copy_hdr);
        }

        size_t pos_in_chunk = 0;
        while (pos_in_chunk < chunk) {
            uint64_t abs_off = cur + pos_in_chunk;
            uint32_t page_idx = (uint32_t)(abs_off >> CS_PAGE_SHIFT);
            size_t page_rem = (size_t)CS_PAGE < (chunk - pos_in_chunk) ? (size_t)CS_PAGE : (chunk - pos_in_chunk);
            if (page_idx >= hdr_pages && page_idx < nslots) {
                CC_SHA256(io_buf + pos_in_chunk, (CC_LONG)page_rem, page_hashes + (size_t)page_idx * 32);
            }
            pos_in_chunk += page_rem;
        }
        cur += chunk;
    }
    free(io_buf);
    io_buf = NULL;
    close(in_fd);
    in_fd = -1;

    if (appended_lc) {
        struct mc_mach_header_64 *mh2 = (void *)hdr_buf;
        mh2->ncmds += 1;
        mh2->sizeofcmds += (uint32_t)sizeof(struct mc_linkedit_data_command);
    }

    uint8_t rq[12];
    be32(rq, 0xfade0c01);
    be32(rq + 4, 12);
    be32(rq + 8, 0);
    if (bput(&req, rq, 12)) FAIL("Out of memory");
    uint8_t req_hash[32];
    CC_SHA256(rq, 12, req_hash);

    int has_ents = (!is_adhoc && appid && appid[0]);
    uint8_t ent_hash[32], ent_der_hash[32];
    if (has_ents) {
        if (!team || !team[0]) FAIL("Team ID required when embedding entitlements");
        if (build_ents(appid, team, &ex, &ed) != 0) FAIL("Failed building entitlements");
        CC_SHA256(ex.p, (CC_LONG)ex.n, ent_hash);
        CC_SHA256(ed.p, (CC_LONG)ed.n, ent_der_hash);
    }
    uint32_t nblob = has_ents ? 5 : 3;
    uint32_t ents_n = has_ents ? (uint32_t)(ex.n + ed.n) : 0;
    uint32_t est = 0;
    for (int pass = 0; pass < 2; pass++) {
        free(cd.p); cd = (mc_buf){0};
        free(cms.p); cms = (mc_buf){0};
        if (pass == 1 || appended_lc) {
            struct mc_linkedit_data_command *s2 = (void *)(hdr_buf + sig_off_in_hdr);
            struct mc_segment_command_64 *l2 = (void *)(hdr_buf + le_off_in_hdr);
            s2->cmd = MC_LC_CODE_SIGNATURE;
            s2->cmdsize = sizeof(struct mc_linkedit_data_command);
            s2->dataoff = limit;
            s2->datasize = est;
            l2->filesize = (uint64_t)limit + est - l2->fileoff;
            l2->vmsize = (l2->filesize + CS_PAGE - 1) & ~(uint64_t)(CS_PAGE - 1);
        }
        for (uint32_t p = 0; p < hdr_pages && p < nslots; p++) {
            size_t poff = (size_t)p << CS_PAGE_SHIFT;
            size_t plen = (hdr_bytes - poff) < CS_PAGE ? (hdr_bytes - poff) : CS_PAGE;
            CC_SHA256(hdr_buf + poff, (CC_LONG)plen, page_hashes + (size_t)p * 32);
        }
        if (build_cd_from_hashes(limit, page_hashes, nslots, ident, team, is_adhoc ? 0x2u : 0u, req_hash,
                                 has_ents ? ent_hash : NULL, has_ents ? ent_der_hash : NULL,
                                 text_off, text_size, mh->filetype == MC_MH_EXECUTE ? 1 : 0, &cd)) {
            FAIL("Failed building CodeDirectory");
        }
        if (!is_adhoc) {
            uint8_t h[32];
            CC_SHA256(cd.p, (CC_LONG)cd.n, h);
            if (build_cms(h, key, chain, &cms)) FAIL("Failed building CMS signature");
        }
        uint32_t need = (uint32_t)(12 + nblob * 8 + cd.n + req.n + ents_n + cms.n + 8);
        if (pass == 0) est = (need + 1024 + 15) & ~15u;
        else if (need > est) FAIL("Signature exceeded reserved size (%u > %u)", need, est);
    }

    uint32_t off0 = 12 + nblob * 8;
    uint32_t off1 = off0 + (uint32_t)cd.n;
    uint32_t offx = off1 + (uint32_t)req.n;
    uint32_t offd = offx + (uint32_t)ex.n;
    uint32_t off2 = off1 + (uint32_t)req.n + ents_n;
    if (bput(&sb, NULL, off0)) FAIL("Out of memory");
    be32(sb.p, 0xfade0cc0);
    be32(sb.p + 8, nblob);
    {
        uint8_t *ix = sb.p + 12;
        be32(ix, 0); be32(ix + 4, off0);
        be32(ix + 8, 2); be32(ix + 12, off1);
        ix += 16;
        if (has_ents) {
            be32(ix, 5); be32(ix + 4, offx);
            be32(ix + 8, 7); be32(ix + 12, offd);
            ix += 16;
        }
        be32(ix, 0x10000); be32(ix + 4, off2);
    }
    if (bput(&sb, cd.p, cd.n) || bput(&sb, req.p, req.n)) FAIL("Out of memory");
    if (has_ents && (bput(&sb, ex.p, ex.n) || bput(&sb, ed.p, ed.n))) FAIL("Out of memory");
    {
        uint8_t wh[8];
        be32(wh, 0xfade0b01);
        be32(wh + 4, (uint32_t)cms.n + 8);
        if (bput(&sb, wh, 8) || bput(&sb, cms.p, cms.n)) FAIL("Out of memory");
    }
    if (sb.n > est) FAIL("SuperBlob overflow");
    be32(sb.p + 4, (uint32_t)sb.n);

    if (pwrite_full_fd(out_fd, hdr_buf, hdr_bytes, 0) != 0) {
        FAIL("Failed patching Mach-O header %s", path);
    }
    if (write_full_fd(out_fd, sb.p, sb.n) != 0) {
        FAIL("Failed writing CodeSignature %s", path);
    }
    if (est > sb.n) {
        uint8_t zeros[4096] = {0};
        size_t rem_pad = est - sb.n;
        while (rem_pad > 0) {
            size_t w = rem_pad < sizeof zeros ? rem_pad : sizeof zeros;
            if (write_full_fd(out_fd, zeros, w) != 0) FAIL("Failed padding CodeSignature %s", path);
            rem_pad -= w;
        }
    }
    (void)fchmod(out_fd, st_in.st_mode & 0777);
    if (fsync(out_fd) != 0) FAIL("fsync failed on %s (%s)", tmp, strerror(errno));
    if (close(out_fd) != 0) {
        out_fd = -1;
        FAIL("close failed on %s (%s)", tmp, strerror(errno));
    }
    out_fd = -1;
    if (rename(tmp, path) != 0) FAIL("atomic rename failed (%s)", strerror(errno));
    tmp_created = 0;

    free(hdr_buf); free(page_hashes);
    free(cd.p); free(cms.p); free(req.p); free(sb.p); free(ex.p); free(ed.p);
    return 0;
#undef FAIL
}

static int resign_dir_walk(const char *dir_path,
                           const char *host_team,
                           const char *host_appid,
                           int force,
                           SecKeyRef key,
                           CFArrayRef chain,
                           const char *cert_team,
                           int *signed_count,
                           char *why, size_t why_n) {
    DIR *d = opendir(dir_path);
    if (!d) return 0;  // optional subdir (e.g. Shims) may not exist
    struct dirent *e;
    while ((e = readdir(d)) != NULL) {
        if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0) continue;
        char full[1024];
        snprintf(full, sizeof full, "%s/%s", dir_path, e->d_name);
        struct stat st;
        if (lstat(full, &st) != 0) continue;
        if (S_ISLNK(st.st_mode)) continue;
        if (S_ISDIR(st.st_mode)) {
            if (resign_dir_walk(full, host_team, host_appid, force, key, chain, cert_team, signed_count, why, why_n) != 0) {
                closedir(d);
                return -1;
            }
            continue;
        }
        if (!S_ISREG(st.st_mode) || st.st_size < (off_t)sizeof(struct mc_mach_header_64)) continue;
        FILE *f = fopen(full, "rb");
        if (!f) continue;
        struct mc_mach_header_64 mh = {0};
        size_t nr = fread(&mh, sizeof mh, 1, f);
        fclose(f);
        if (nr != 1 || mh.magic != MC_MH_MAGIC_64 || mh.cputype != MC_CPU_TYPE_ARM64) continue;

        char cur_team[64] = "";
        int has_team = (mc_read_macho_team(full, cur_team, sizeof cur_team) == 0);
        if (!force && host_team && host_team[0] && has_team && strcmp(cur_team, host_team) == 0) {
            continue;
        }
        const char *sign_team = (host_team && host_team[0]) ? host_team : cert_team;
        const char *ident = (host_appid && host_appid[0]) ? NULL : e->d_name;
        if (mc_resign_macho_file(full, ident, sign_team, host_appid, key, chain, why, why_n) != 0) {
            closedir(d);
            return -1;
        }
        if (signed_count) (*signed_count)++;
    }
    closedir(d);
    return 0;
}

static int g_selfsign_zh = 0;

void mc_selfsign_set_zh(int zh) {
    g_selfsign_zh = zh ? 1 : 0;
}

int mc_resign_game_dir(const char *game_dir,
                       const char *app_support_dir,
                       const char *host_team,
                       const char *host_appid,
                       int force,
                       int *signed_count_out,
                       char *why, size_t why_n) {
    if (signed_count_out) *signed_count_out = 0;
    if (why && why_n) why[0] = 0;
    if (!game_dir || !app_support_dir) {
        if (why && why_n) snprintf(why, why_n, "Missing game_dir or app_support_dir");
        return -1;
    }

    SecKeyRef key = NULL;
    CFArrayRef chain = NULL;
    char cert_team[64] = "", cn[256] = "";
    if (mc_load_saved_identity(app_support_dir, &key, &chain, cert_team, sizeof cert_team, cn, sizeof cn) != 0) {
        if (why && why_n) {
            snprintf(why, why_n, "%s",
                     g_selfsign_zh
                         ? "未导入 .p12 签名证书，请先在右上角导入或通过 Mac 端签名后推送"
                         : "No .p12 signing certificate imported. Import one first or push pre-signed from the Mac Companion.");
        }
        return -1;
    }
    if (host_team && host_team[0] && cert_team[0] && strcmp(cert_team, host_team) != 0) {
        CFRelease(key);
        CFRelease(chain);
        if (why && why_n) {
            snprintf(why, why_n,
                     g_selfsign_zh
                         ? "导入证书团队 (%s) 与当前容器签名团队 (%s) 不一致"
                         : "Imported certificate team (%s) does not match container signing team (%s).",
                     cert_team, host_team);
        }
        return -1;
    }

    int count = 0;
    char sub[1024];
    snprintf(sub, sizeof sub, "%s/Mac", game_dir);
    int r = resign_dir_walk(sub, host_team, host_appid, force, key, chain, cert_team, &count, why, why_n);
    if (r == 0) {
        snprintf(sub, sizeof sub, "%s/Shims", game_dir);
        r = resign_dir_walk(sub, host_team, host_appid, force, key, chain, cert_team, &count, why, why_n);
    }
    CFRelease(key);
    CFRelease(chain);
    if (signed_count_out) *signed_count_out = count;
    return r;
}

int mc_resign_bb_runners(const char *engine_path,
                         const char *recomp_path,
                         const char *app_support_dir,
                         const char *host_team,
                         const char *host_appid,
                         int force,
                         int *signed_count_out,
                         char *why, size_t why_n) {
    if (signed_count_out) *signed_count_out = 0;
    if (why && why_n) why[0] = 0;
    if (!engine_path || !engine_path[0] || !recomp_path || !recomp_path[0] || !app_support_dir) {
        if (why && why_n) snprintf(why, why_n, "Missing runner or app_support path");
        return -1;
    }

    char parent_dir[1024];
    snprintf(parent_dir, sizeof parent_dir, "%s", recomp_path);
    char *slash = strrchr(parent_dir, '/');
    if (slash && slash != parent_dir) *slash = '\0';
    struct statvfs vfs = {0};
    if (statvfs(parent_dir, &vfs) == 0) {
        uint64_t avail = (uint64_t)vfs.f_bavail * (uint64_t)(vfs.f_frsize ? vfs.f_frsize : vfs.f_bsize);
        if (avail < (350ULL << 20)) {
            if (why && why_n) {
                snprintf(why, why_n,
                         g_selfsign_zh
                             ? "磁盘可用空间不足 350 MiB（%.1f MiB），无法流式自签 294 MB librecomp.dylib"
                             : "Insufficient free storage (< 350 MiB, %.1f MiB available) for streaming librecomp.dylib self-sign.",
                         (double)avail / (1024.0 * 1024.0));
            }
            return -1;
        }
    }

    SecKeyRef key = NULL;
    CFArrayRef chain = NULL;
    char cert_team[64] = "", cn[256] = "";
    if (mc_load_saved_identity(app_support_dir, &key, &chain, cert_team, sizeof cert_team, cn, sizeof cn) != 0) {
        if (why && why_n) {
            snprintf(why, why_n, "%s",
                     g_selfsign_zh
                         ? "未导入 .p12 签名证书，请先在右上角导入或通过 Mac 端 tools/presign_bb_runner.sh 预签"
                         : "No .p12 signing certificate imported. Import one or pre-sign on Mac via tools/presign_bb_runner.sh.");
        }
        return -1;
    }
    if (host_team && host_team[0] && cert_team[0] && strcmp(cert_team, host_team) != 0) {
        CFRelease(key);
        CFRelease(chain);
        if (why && why_n) {
            snprintf(why, why_n,
                     g_selfsign_zh
                         ? "导入证书团队 (%s) 与当前容器签名团队 (%s) 不一致"
                         : "Imported certificate team (%s) does not match container signing team (%s).",
                     cert_team, host_team);
        }
        return -1;
    }

    const char *sign_team = (host_team && host_team[0]) ? host_team : cert_team;
    const char *targets[2] = {engine_path, recomp_path};
    int count = 0;
    int rc = 0;
    for (int i = 0; i < 2; i++) {
        char cur_team[64] = "";
        int has_team = (mc_read_macho_team(targets[i], cur_team, sizeof cur_team) == 0);
        if (!force && host_team && host_team[0] && has_team && strcmp(cur_team, host_team) == 0) {
            continue;
        }
        if (mc_resign_macho_file(targets[i], NULL, sign_team, host_appid, key, chain, why, why_n) != 0) {
            rc = -1;
            break;
        }
        count++;
    }
    CFRelease(key);
    CFRelease(chain);
    if (signed_count_out) *signed_count_out = count;
    return rc;
}

int mc_sign_new_inode_atomic(const char *tmp_unsigned_path,
                             const char *final_target_path,
                             const char *ident,
                             const char *team,
                             SecKeyRef key,
                             CFArrayRef chain,
                             uint64_t *old_ino_out,
                             uint64_t *new_ino_out,
                             char *why, size_t why_n) {
    if (old_ino_out) *old_ino_out = 0;
    if (new_ino_out) *new_ino_out = 0;
    if (why && why_n) why[0] = 0;

    if (!tmp_unsigned_path || !tmp_unsigned_path[0] || !final_target_path || !final_target_path[0]) {
        if (why && why_n) snprintf(why, why_n, "Missing tmp_unsigned_path or final_target_path");
        return -1;
    }
    if (strcmp(tmp_unsigned_path, final_target_path) == 0) {
        if (why && why_n) snprintf(why, why_n, "In-place overwrite forbidden (src == dst)");
        return -1;
    }

    struct stat st_tmp = {0};
    if (lstat(tmp_unsigned_path, &st_tmp) != 0 || !S_ISREG(st_tmp.st_mode)) {
        if (why && why_n) snprintf(why, why_n, "Staged temporary Mach-O missing: %s", tmp_unsigned_path);
        return -1;
    }

    // Step 1: capture old st_ino if final_target_path exists and verify distinct vnode/inode.
    struct stat st_old = {0};
    int had_old = (lstat(final_target_path, &st_old) == 0);
    if (had_old) {
        if (old_ino_out) *old_ino_out = (uint64_t)st_old.st_ino;
        if (st_old.st_dev == st_tmp.st_dev && st_old.st_ino == st_tmp.st_ino) {
            if (why && why_n) snprintf(why, why_n, "In-place vnode overwrite forbidden (same inode %llu)", (unsigned long long)st_tmp.st_ino);
            return -1;
        }
    }

    // Ensure parent directory exists for final_target_path
    char dir_buf[1024];
    snprintf(dir_buf, sizeof dir_buf, "%s", final_target_path);
    char *slash = strrchr(dir_buf, '/');
    if (slash && slash != dir_buf) {
        *slash = '\0';
        ensure_dir(dir_buf);
    }

    // Derive default identifier from final_target_path basename when NULL
    const char *eff_ident = ident;
    char ident_buf[512] = "";
    if (!eff_ident || !eff_ident[0]) {
        const char *base = strrchr(final_target_path, '/');
        snprintf(ident_buf, sizeof ident_buf, "%s", base ? base + 1 : final_target_path);
        eff_ident = ident_buf;
    }

    // Step 2: sign tmp_unsigned_path with appid=NULL so NO restricted host entitlements are injected into dlopen binaries.
    if (mc_resign_macho_file(tmp_unsigned_path, eff_ident, team, NULL, key, chain, why, why_n) != 0) {
        unlink(tmp_unsigned_path);
        return -1;
    }

    // Step 3: fsync(fd) to flush signed code pages + CMS blob to APFS storage.
    int fd = open(tmp_unsigned_path, O_RDONLY);
    if (fd < 0) {
        if (why && why_n) snprintf(why, why_n, "Failed opening signed file for fsync (%s)", strerror(errno));
        unlink(tmp_unsigned_path);
        return -1;
    }
    int fsync_rc = fsync(fd);
    close(fd);
    if (fsync_rc != 0) {
        if (why && why_n) snprintf(why, why_n, "fsync failed before atomic rename (%s)", strerror(errno));
        unlink(tmp_unsigned_path);
        return -1;
    }

    // Step 4: chmod(0755)
    if (chmod(tmp_unsigned_path, 0755) != 0) {
        if (why && why_n) snprintf(why, why_n, "chmod 0755 failed (%s)", strerror(errno));
        unlink(tmp_unsigned_path);
        return -1;
    }

    // Step 5: atomic rename(tmp, final) directly without premature unlink so original file stays intact on error.
    if (rename(tmp_unsigned_path, final_target_path) != 0) {
        if (why && why_n) snprintf(why, why_n, "atomic rename failed (%s)", strerror(errno));
        unlink(tmp_unsigned_path);
        return -1;
    }

    // Step 6: verify non-empty and fresh st_ino
    struct stat st_after = {0};
    if (stat(final_target_path, &st_after) != 0 || st_after.st_size <= 0) {
        if (why && why_n) snprintf(why, why_n, "Post-rename verification failed (missing or empty target)");
        return -1;
    }
    if (new_ino_out) *new_ino_out = (uint64_t)st_after.st_ino;
    if (had_old && st_after.st_ino == st_old.st_ino) {
        if (why && why_n) snprintf(why, why_n, "Safety invariant violated: st_ino unchanged after replace (%llu)", (unsigned long long)st_after.st_ino);
        return -1;
    }
    return 0;
}
