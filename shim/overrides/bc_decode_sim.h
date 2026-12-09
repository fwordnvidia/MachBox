// Software BC1-BC5 & BC7 block decoder for iOS Simulator (Apple MTLSimDevice
// lacks native MTLPixelFormatBC* support, whereas real iOS hardware supports BCn).
#pragma once

#include <dispatch/dispatch.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>

static const uint8_t kBC7Part2[64][16] = {
    {0,0,1,1,0,0,1,1,0,0,1,1,0,0,1,1}, {0,0,0,1,0,0,0,1,0,0,0,1,0,0,0,1},
    {0,1,1,1,0,1,1,1,0,1,1,1,0,1,1,1}, {0,0,0,1,0,0,1,1,0,0,1,1,0,1,1,1},
    {0,0,0,0,0,0,0,1,0,0,0,1,0,0,1,1}, {0,0,1,1,0,1,1,1,0,1,1,1,1,1,1,1},
    {0,0,0,1,0,0,1,1,0,1,1,1,1,1,1,1}, {0,0,0,0,0,0,0,1,0,0,1,1,0,1,1,1},
    {0,0,0,0,0,0,0,0,0,0,0,1,0,0,1,1}, {0,0,1,1,0,1,1,1,1,1,1,1,1,1,1,1},
    {0,0,0,0,0,0,0,1,0,1,1,1,1,1,1,1}, {0,0,0,0,0,0,0,0,0,0,0,1,0,1,1,1},
    {0,0,0,1,0,1,1,1,1,1,1,1,1,1,1,1}, {0,0,0,0,0,0,0,0,1,1,1,1,1,1,1,1},
    {0,0,0,0,1,1,1,1,1,1,1,1,1,1,1,1}, {0,0,0,0,0,0,0,0,0,0,0,0,1,1,1,1},
    {0,0,0,0,1,0,0,0,1,1,1,0,1,1,1,1}, {0,1,1,1,0,0,0,1,0,0,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,1,0,0,0,1,1,1,0}, {0,1,1,1,0,0,1,1,0,0,0,1,0,0,0,0},
    {0,0,1,1,0,0,0,1,0,0,0,0,0,0,0,0}, {0,0,0,0,1,0,0,0,1,1,0,0,1,1,1,0},
    {0,0,0,0,0,0,0,0,1,0,0,0,1,1,0,0}, {0,1,1,1,0,0,1,1,0,0,1,1,0,0,0,1},
    {0,0,1,1,0,0,0,1,0,0,0,1,0,0,0,0}, {0,0,0,0,1,0,0,0,1,0,0,0,1,1,0,0},
    {0,1,1,0,0,1,1,0,0,1,1,0,0,1,1,0}, {0,0,1,1,0,1,1,0,0,1,1,0,1,1,0,0},
    {0,0,0,1,0,1,1,1,1,1,1,0,1,0,0,0}, {0,0,0,0,1,1,1,1,1,1,1,1,0,0,0,0},
    {0,1,1,1,0,0,0,1,1,0,0,0,1,1,1,0}, {0,0,1,1,1,0,0,1,1,0,0,1,1,1,0,0},
    {0,1,0,1,0,1,0,1,0,1,0,1,0,1,0,1}, {0,0,0,0,1,1,1,1,0,0,0,0,1,1,1,1},
    {0,1,0,1,1,0,1,0,0,1,0,1,1,0,1,0}, {0,0,1,1,0,0,1,1,1,1,0,0,1,1,0,0},
    {0,0,1,1,1,1,0,0,0,0,1,1,1,1,0,0}, {0,1,0,1,0,1,0,1,1,0,1,0,1,0,1,0},
    {0,1,1,0,1,0,0,1,0,1,1,0,1,0,0,1}, {0,1,0,1,1,0,1,0,1,0,1,0,0,1,0,1},
    {0,1,1,1,0,0,1,1,1,1,0,0,1,1,1,0}, {0,0,0,1,0,0,1,1,1,1,0,0,1,0,0,0},
    {0,0,1,1,0,0,1,0,0,1,0,0,1,1,0,0}, {0,0,1,1,1,0,1,1,1,1,0,1,1,1,0,0},
    {0,1,1,0,1,0,0,1,1,0,0,1,0,1,1,0}, {0,0,1,1,1,1,0,0,1,1,0,0,0,0,1,1},
    {0,1,1,0,0,1,1,0,1,0,0,1,1,0,0,1}, {0,0,0,0,0,1,1,0,0,1,1,0,0,0,0,0},
    {0,1,0,0,1,1,1,0,0,1,0,0,0,0,0,0}, {0,0,1,0,0,1,1,1,0,0,1,0,0,0,0,0},
    {0,0,0,0,0,0,1,0,0,1,1,1,0,0,1,0}, {0,0,0,0,0,1,0,0,1,1,1,0,0,1,0,0},
    {0,1,1,0,1,1,0,0,1,0,0,1,0,0,1,1}, {0,0,1,1,0,1,1,0,1,1,0,0,1,0,0,1},
    {0,1,1,0,0,0,1,1,1,0,0,1,1,1,0,0}, {0,0,1,1,1,0,0,1,1,1,0,0,0,1,1,0},
    {0,1,1,0,1,1,0,0,1,1,0,0,1,0,0,1}, {0,1,1,0,0,0,1,1,0,0,1,1,1,0,0,1},
    {0,1,1,1,1,1,1,0,1,0,0,0,0,0,0,1}, {0,0,0,1,1,0,0,0,1,1,1,0,0,1,1,1},
    {0,0,0,0,1,1,1,1,0,0,1,1,0,0,1,1}, {0,0,1,1,0,0,1,1,1,1,1,1,0,0,0,0},
    {0,0,1,0,0,0,1,0,1,1,1,0,1,1,1,0}, {0,1,0,0,0,1,0,0,0,1,1,1,0,1,1,1}
};

static const uint8_t kBC7Part3[64][16] = {
    {0,0,1,1,0,0,1,1,0,2,2,1,2,2,2,2}, {0,0,0,1,0,0,1,1,2,2,1,1,2,2,2,1},
    {0,0,0,0,2,0,0,1,2,2,1,1,2,2,1,1}, {0,2,2,2,0,0,2,2,0,0,1,1,0,1,1,1},
    {0,0,0,0,0,0,0,0,1,1,2,2,1,1,2,2}, {0,0,1,1,0,0,1,1,0,0,2,2,0,0,2,2},
    {0,0,2,2,0,0,2,2,1,1,1,1,1,1,1,1}, {0,0,1,1,0,0,1,1,2,2,1,1,2,2,1,1},
    {0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2}, {0,0,0,0,1,1,1,1,1,1,1,1,2,2,2,2},
    {0,0,0,0,1,1,1,1,2,2,2,2,2,2,2,2}, {0,0,1,2,0,0,1,2,0,0,1,2,0,0,1,2},
    {0,1,1,2,0,1,1,2,0,1,1,2,0,1,1,2}, {0,1,2,2,0,1,2,2,0,1,2,2,0,1,2,2},
    {0,0,1,1,0,1,1,2,1,1,2,2,1,2,2,2}, {0,0,1,1,2,0,0,1,2,2,0,0,2,2,2,0},
    {0,0,0,1,0,0,1,1,0,1,1,2,1,1,2,2}, {0,1,1,1,0,0,1,1,2,0,0,1,2,2,0,0},
    {0,0,0,0,1,1,2,2,1,1,2,2,1,1,2,2}, {0,0,2,2,0,0,2,2,0,0,2,2,1,1,1,1},
    {0,1,1,1,0,1,1,1,0,2,2,2,0,2,2,2}, {0,0,0,1,0,0,0,1,2,2,2,1,2,2,2,1},
    {0,0,0,0,0,0,1,1,0,1,2,2,0,1,2,2}, {0,0,0,0,1,1,0,0,2,2,1,0,2,2,1,0},
    {0,1,2,2,0,1,2,2,0,0,1,1,0,0,0,0}, {0,0,1,2,0,0,1,2,1,1,2,2,2,2,2,2},
    {0,1,1,0,1,2,2,1,1,2,2,1,0,1,1,0}, {0,0,0,0,0,1,1,0,1,2,2,1,1,2,2,1},
    {0,0,2,2,1,1,0,2,1,1,0,2,0,0,2,2}, {0,1,1,0,0,1,1,0,2,0,0,2,2,2,2,2},
    {0,0,1,1,0,1,2,2,0,1,2,2,0,0,1,1}, {0,0,0,0,2,0,0,0,2,2,1,1,2,2,2,1},
    {0,0,0,0,0,0,0,2,1,1,2,2,1,2,2,2}, {0,2,2,2,0,0,2,2,0,0,1,2,0,0,1,1},
    {0,0,1,1,0,0,1,2,0,0,2,2,0,2,2,2}, {0,1,2,0,0,1,2,0,0,1,2,0,0,1,2,0},
    {0,0,0,0,1,1,1,1,2,2,2,2,0,0,0,0}, {0,1,2,0,1,2,0,1,2,0,1,2,0,1,2,0},
    {0,1,2,0,2,0,1,2,1,2,0,1,0,1,2,0}, {0,0,1,1,2,2,0,0,1,1,2,2,0,0,1,1},
    {0,0,1,1,1,1,2,2,2,2,0,0,0,0,1,1}, {0,1,0,1,0,1,0,1,2,2,2,2,2,2,2,2},
    {0,0,0,0,0,0,0,0,2,1,2,1,2,1,2,1}, {0,0,2,2,1,1,2,2,0,0,2,2,1,1,2,2},
    {0,0,2,2,0,0,1,1,0,0,2,2,0,0,1,1}, {0,2,2,0,1,2,2,1,0,2,2,0,1,2,2,1},
    {0,1,0,1,2,2,2,2,2,2,2,2,0,1,0,1}, {0,0,0,0,2,1,2,1,2,1,2,1,2,1,2,1},
    {0,1,0,1,0,1,0,1,0,1,0,1,2,2,2,2}, {0,2,2,2,0,1,1,1,0,2,2,2,0,1,1,1},
    {0,0,0,2,1,1,1,2,0,0,0,2,1,1,1,2}, {0,0,0,0,2,1,1,2,2,1,1,2,2,1,1,2},
    {0,2,2,2,0,1,1,1,0,1,1,1,0,2,2,2}, {0,0,0,2,1,1,1,2,1,1,1,2,0,0,0,2},
    {0,1,1,0,0,1,1,0,0,1,1,0,2,2,2,2}, {0,0,0,0,0,0,0,0,2,1,1,2,2,1,1,2},
    {0,1,1,0,0,1,1,0,2,2,2,2,2,2,2,2}, {0,0,2,2,0,0,1,1,0,0,1,1,0,0,2,2},
    {0,0,2,2,1,1,2,2,1,1,2,2,0,0,2,2}, {0,0,0,0,0,0,0,0,0,0,0,0,2,1,1,2},
    {0,0,0,2,0,0,0,1,0,0,0,2,0,0,0,1}, {0,2,2,2,1,2,2,2,0,2,2,2,1,2,2,2},
    {0,1,0,1,2,2,2,2,2,2,2,2,2,2,2,2}, {0,1,1,1,2,0,1,1,2,2,0,1,2,2,2,0}
};

static const uint8_t kBC7Anchor2[64] = {
    15,15,15,15,15,15,15,15,15,15,15,15,15,15,15,15,
    15, 2, 8, 2, 2, 8, 8,15, 2, 8, 2, 2, 8, 8, 2, 2,
    15,15, 6, 8, 2, 8,15,15, 2, 8, 2, 2, 2,15,15, 6,
     6, 2, 6, 8,15,15, 2, 2,15,15,15,15,15, 2, 2,15
};
static const uint8_t kBC7Anchor3_2[64] = {
     3, 3,15,15, 8, 3,15,15, 8, 8, 6, 6, 6, 5, 3, 3,
     3, 3, 8,15, 3, 3, 6,10, 5, 8, 8, 6, 8, 5,15,15,
     8,13, 8, 3, 3, 3,12, 9, 6, 6, 8, 7, 3, 6, 3, 3,
     6,15, 3,12, 6,15, 4,15, 4, 4, 8, 6, 3, 6,15, 3
};
static const uint8_t kBC7Anchor3_3[64] = {
    15, 8, 8, 3,15,15, 3, 8,15,15,15,15,15,15,15, 8,
    15, 8,15, 3,15, 8,15, 8, 3,15, 6,10,15,15,10, 8,
    15, 3,15,10,10, 8, 9,10, 6,15, 8,15, 3, 6, 6, 8,
    15, 3,15,15,15,15,15,15,15,15,15,15, 3,15,15, 8
};

static inline uint32_t bc_read_bits(const uint8_t blk[16], int *pos, int count) {
    uint32_t v = 0;
    for (int i = 0; i < count; i++) {
        int b = (*pos)++;
        v |= (uint32_t)((blk[b >> 3] >> (b & 7)) & 1) << i;
    }
    return v;
}

static inline uint8_t bc_unquantize(uint32_t v, int bits) {
    if (bits >= 8) return (uint8_t)v;
    return (uint8_t)((v << (8 - bits)) | (v >> (2 * bits - 8)));
}

static inline void bc7_decode_block(const uint8_t blk[16], uint8_t outRGBA[16 * 4]) {
    static const uint8_t w2[4] = {0, 21, 43, 64};
    static const uint8_t w3[8] = {0, 9, 18, 27, 37, 46, 55, 64};
    static const uint8_t w4[16] = {0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64};
    struct ModeInfo { uint8_t ns, pb, rb, isb, cb, ab, epb, spb, ib, ib2; };
    static const struct ModeInfo kModes[8] = {
        {3, 4, 0, 0, 4, 0, 1, 0, 3, 0},
        {2, 6, 0, 0, 6, 0, 0, 1, 3, 0},
        {3, 6, 0, 0, 5, 0, 0, 0, 2, 0},
        {2, 6, 0, 0, 7, 0, 1, 0, 2, 0},
        {1, 0, 2, 1, 5, 6, 0, 0, 2, 3},
        {1, 0, 2, 0, 7, 8, 0, 0, 2, 2},
        {1, 0, 0, 0, 7, 7, 1, 0, 4, 0},
        {2, 6, 0, 0, 5, 5, 1, 0, 2, 0},
    };

    uint8_t b0 = blk[0];
    if (b0 == 0) {
        memset(outRGBA, 0, 64);
        return;
    }
    int mode = __builtin_ctz((unsigned)b0);
    const struct ModeInfo m = kModes[mode];
    int pos = mode + 1;
    uint32_t part = m.pb ? bc_read_bits(blk, &pos, m.pb) : 0;
    uint32_t rot = m.rb ? bc_read_bits(blk, &pos, m.rb) : 0;
    uint32_t isb = m.isb ? bc_read_bits(blk, &pos, m.isb) : 0;

    uint8_t ep[6][4];
    int nEP = m.ns * 2;
    for (int ch = 0; ch < 3; ch++) {
        for (int i = 0; i < nEP; i++) ep[i][ch] = (uint8_t)bc_read_bits(blk, &pos, m.cb);
    }
    if (m.ab) {
        for (int i = 0; i < nEP; i++) ep[i][3] = (uint8_t)bc_read_bits(blk, &pos, m.ab);
    } else {
        for (int i = 0; i < nEP; i++) ep[i][3] = 255;
    }

    int pbit = (m.epb || m.spb) ? 1 : 0;
    if (m.epb) {
        for (int i = 0; i < nEP; i++) {
            uint8_t p = (uint8_t)bc_read_bits(blk, &pos, 1);
            for (int ch = 0; ch < (m.ab ? 4 : 3); ch++) ep[i][ch] = (uint8_t)((ep[i][ch] << 1) | p);
        }
    } else if (m.spb) {
        for (int s = 0; s < m.ns; s++) {
            uint8_t p = (uint8_t)bc_read_bits(blk, &pos, 1);
            for (int c = 0; c < 2; c++) {
                int i = s * 2 + c;
                for (int ch = 0; ch < 3; ch++) ep[i][ch] = (uint8_t)((ep[i][ch] << 1) | p);
            }
        }
    }

    int cbits = m.cb + pbit;
    int abits = m.ab + pbit;
    for (int i = 0; i < nEP; i++) {
        ep[i][0] = bc_unquantize(ep[i][0], cbits);
        ep[i][1] = bc_unquantize(ep[i][1], cbits);
        ep[i][2] = bc_unquantize(ep[i][2], cbits);
        if (m.ab) ep[i][3] = bc_unquantize(ep[i][3], abits);
    }

    uint8_t idx1[16], idx2[16];
    for (int t = 0; t < 16; t++) {
        int anchor = (t == 0) ||
                     (m.ns == 2 && t == kBC7Anchor2[part]) ||
                     (m.ns == 3 && (t == kBC7Anchor3_2[part] || t == kBC7Anchor3_3[part]));
        idx1[t] = (uint8_t)bc_read_bits(blk, &pos, anchor ? (m.ib - 1) : m.ib);
    }
    if (m.ib2) {
        for (int t = 0; t < 16; t++) {
            idx2[t] = (uint8_t)bc_read_bits(blk, &pos, (t == 0) ? (m.ib2 - 1) : m.ib2);
        }
    }

    const uint8_t *wTab1 = (m.ib == 2) ? w2 : (m.ib == 3 ? w3 : w4);
    const uint8_t *wTab2 = (m.ib2 == 2) ? w2 : w3;

    for (int t = 0; t < 16; t++) {
        int sub = (m.ns == 1) ? 0 : (m.ns == 2 ? kBC7Part2[part][t] : kBC7Part3[part][t]);
        const uint8_t *e0 = ep[sub * 2];
        const uint8_t *e1 = ep[sub * 2 + 1];
        uint8_t wc, wa;
        if (m.ib2 == 0) {
            wc = wa = wTab1[idx1[t]];
        } else if (isb) {
            wc = wTab2[idx2[t]];
            wa = wTab1[idx1[t]];
        } else {
            wc = wTab1[idx1[t]];
            wa = wTab2[idx2[t]];
        }
        uint8_t rgba[4] = {
            (uint8_t)(((64 - wc) * e0[0] + wc * e1[0] + 32) >> 6),
            (uint8_t)(((64 - wc) * e0[1] + wc * e1[1] + 32) >> 6),
            (uint8_t)(((64 - wc) * e0[2] + wc * e1[2] + 32) >> 6),
            (uint8_t)(((64 - wa) * e0[3] + wa * e1[3] + 32) >> 6),
        };
        if (rot == 1) { uint8_t tmp = rgba[0]; rgba[0] = rgba[3]; rgba[3] = tmp; }
        else if (rot == 2) { uint8_t tmp = rgba[1]; rgba[1] = rgba[3]; rgba[3] = tmp; }
        else if (rot == 3) { uint8_t tmp = rgba[2]; rgba[2] = rgba[3]; rgba[3] = tmp; }
        outRGBA[t * 4 + 0] = rgba[0];
        outRGBA[t * 4 + 1] = rgba[1];
        outRGBA[t * 4 + 2] = rgba[2];
        outRGBA[t * 4 + 3] = rgba[3];
    }
}

static inline void bc1_rgb565(uint16_t c, uint8_t *r, uint8_t *g, uint8_t *b) {
    uint8_t r5 = (c >> 11) & 31, g6 = (c >> 5) & 63, b5 = c & 31;
    *r = (uint8_t)((r5 << 3) | (r5 >> 2));
    *g = (uint8_t)((g6 << 2) | (g6 >> 4));
    *b = (uint8_t)((b5 << 3) | (b5 >> 2));
}

static inline void bc1_decode_block(const uint8_t blk[8], uint8_t outRGBA[64], int forceOpaque) {
    uint16_t c0 = (uint16_t)(blk[0] | (blk[1] << 8));
    uint16_t c1 = (uint16_t)(blk[2] | (blk[3] << 8));
    uint8_t pal[4][4];
    bc1_rgb565(c0, &pal[0][0], &pal[0][1], &pal[0][2]); pal[0][3] = 255;
    bc1_rgb565(c1, &pal[1][0], &pal[1][1], &pal[1][2]); pal[1][3] = 255;
    if (c0 > c1 || forceOpaque) {
        for (int i = 0; i < 3; i++) {
            pal[2][i] = (uint8_t)((2 * pal[0][i] + pal[1][i] + 1) / 3);
            pal[3][i] = (uint8_t)((pal[0][i] + 2 * pal[1][i] + 1) / 3);
        }
        pal[2][3] = 255;
        pal[3][3] = 255;
    } else {
        for (int i = 0; i < 3; i++) {
            pal[2][i] = (uint8_t)((pal[0][i] + pal[1][i]) >> 1);
            pal[3][i] = 0;
        }
        pal[2][3] = 255;
        pal[3][3] = 0;
    }
    uint32_t idx = (uint32_t)blk[4] | ((uint32_t)blk[5] << 8) | ((uint32_t)blk[6] << 16) | ((uint32_t)blk[7] << 24);
    for (int t = 0; t < 16; t++) {
        const uint8_t *p = pal[(idx >> (2 * t)) & 3];
        outRGBA[t * 4 + 0] = p[0];
        outRGBA[t * 4 + 1] = p[1];
        outRGBA[t * 4 + 2] = p[2];
        outRGBA[t * 4 + 3] = p[3];
    }
}

static inline void bc4_unorm_block(const uint8_t blk[8], uint8_t out[16]) {
    uint8_t a[8];
    a[0] = blk[0];
    a[1] = blk[1];
    if (a[0] > a[1]) {
        for (int i = 1; i <= 6; i++) a[i + 1] = (uint8_t)(((7 - i) * a[0] + i * a[1] + 3) / 7);
    } else {
        for (int i = 1; i <= 4; i++) a[i + 1] = (uint8_t)(((5 - i) * a[0] + i * a[1] + 2) / 5);
        a[6] = 0;
        a[7] = 255;
    }
    uint64_t bits = 0;
    for (int i = 0; i < 6; i++) bits |= (uint64_t)blk[2 + i] << (8 * i);
    for (int t = 0; t < 16; t++) out[t] = a[(bits >> (3 * t)) & 7];
}

static inline void bc4_snorm_block(const uint8_t blk[8], int8_t out[16]) {
    int8_t a[8];
    a[0] = (int8_t)blk[0];
    a[1] = (int8_t)blk[1];
    if (a[0] == -128) a[0] = -127;
    if (a[1] == -128) a[1] = -127;
    if (a[0] > a[1]) {
        for (int i = 1; i <= 6; i++) a[i + 1] = (int8_t)(((7 - i) * (int)a[0] + i * (int)a[1]) / 7);
    } else {
        for (int i = 1; i <= 4; i++) a[i + 1] = (int8_t)(((5 - i) * (int)a[0] + i * (int)a[1]) / 5);
        a[6] = -127;
        a[7] = 127;
    }
    uint64_t bits = 0;
    for (int i = 0; i < 6; i++) bits |= (uint64_t)blk[2 + i] << (8 * i);
    for (int t = 0; t < 16; t++) out[t] = a[(bits >> (3 * t)) & 7];
}

static inline void shim_sim_decode_bc_slice(
    int mtlPixelFormat,
    const uint8_t *src,
    size_t srcBytesPerRow,
    size_t width,
    size_t height,
    uint8_t *dst,
    size_t dstBytesPerRow
) {
    if (!src || !dst || width == 0 || height == 0) return;
    size_t bxCount = (width + 3) >> 2;
    size_t byCount = (height + 3) >> 2;
    size_t blkBytes = (mtlPixelFormat == 130 || mtlPixelFormat == 131 ||
                       mtlPixelFormat == 140 || mtlPixelFormat == 141) ? 8 : 16;
    if (srcBytesPerRow == 0) srcBytesPerRow = bxCount * blkBytes;

    void (^decodeRow)(size_t by) = ^(size_t by) {
        const uint8_t *srow = src + by * srcBytesPerRow;
        size_t maxY = (by * 4 + 4 <= height) ? 4 : (height - by * 4);
        for (size_t bx = 0; bx < bxCount; bx++) {
            const uint8_t *sb = srow + bx * blkBytes;
            size_t maxX = (bx * 4 + 4 <= width) ? 4 : (width - bx * 4);
            if (mtlPixelFormat == 140 || mtlPixelFormat == 141) {
                uint8_t vals[16];
                if (mtlPixelFormat == 140) bc4_unorm_block(sb, vals);
                else bc4_snorm_block(sb, (int8_t *)vals);
                for (size_t py = 0; py < maxY; py++) {
                    uint8_t *dp = dst + (by * 4 + py) * dstBytesPerRow + bx * 4;
                    memcpy(dp, vals + py * 4, maxX);
                }
            } else if (mtlPixelFormat == 142 || mtlPixelFormat == 143) {
                uint8_t ch0[16], ch1[16];
                if (mtlPixelFormat == 142) {
                    bc4_unorm_block(sb, ch0);
                    bc4_unorm_block(sb + 8, ch1);
                } else {
                    bc4_snorm_block(sb, (int8_t *)ch0);
                    bc4_snorm_block(sb + 8, (int8_t *)ch1);
                }
                for (size_t py = 0; py < maxY; py++) {
                    uint8_t *dp = dst + (by * 4 + py) * dstBytesPerRow + (bx * 4) * 2;
                    for (size_t px = 0; px < maxX; px++) {
                        dp[px * 2 + 0] = ch0[py * 4 + px];
                        dp[px * 2 + 1] = ch1[py * 4 + px];
                    }
                }
            } else {
                uint8_t rgba[64];
                if (mtlPixelFormat == 152 || mtlPixelFormat == 153) {
                    bc7_decode_block(sb, rgba);
                } else if (mtlPixelFormat == 130 || mtlPixelFormat == 131) {
                    bc1_decode_block(sb, rgba, 0);
                } else if (mtlPixelFormat == 132 || mtlPixelFormat == 133) {
                    bc1_decode_block(sb + 8, rgba, 1);
                    for (int t = 0; t < 16; t++) {
                        uint8_t a4 = (sb[t >> 1] >> ((t & 1) * 4)) & 0xF;
                        rgba[t * 4 + 3] = (uint8_t)((a4 << 4) | a4);
                    }
                } else if (mtlPixelFormat == 134 || mtlPixelFormat == 135) {
                    uint8_t alpha[16];
                    bc4_unorm_block(sb, alpha);
                    bc1_decode_block(sb + 8, rgba, 1);
                    for (int t = 0; t < 16; t++) rgba[t * 4 + 3] = alpha[t];
                } else {
                    memset(rgba, 0, sizeof(rgba));
                }
                for (size_t py = 0; py < maxY; py++) {
                    uint8_t *dp = dst + (by * 4 + py) * dstBytesPerRow + (bx * 4) * 4;
                    memcpy(dp, rgba + (py * 4) * 4, maxX * 4);
                }
            }
        }
    };

    if (byCount >= 16) {
        dispatch_apply(byCount, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), decodeRow);
    } else {
        for (size_t by = 0; by < byCount; by++) decodeRow(by);
    }
}

static inline void shim_sim_decode_bc_slice_scaled(
    int mtlPixelFormat,
    const uint8_t *src,
    size_t srcBytesPerRow,
    size_t srcWidth,
    size_t srcHeight,
    uint8_t *dst,
    size_t dstBytesPerRow,
    size_t dstWidth,
    size_t dstHeight,
    int shift
) {
    if (shift <= 0) {
        shim_sim_decode_bc_slice(mtlPixelFormat, src, srcBytesPerRow, srcWidth, srcHeight, dst, dstBytesPerRow);
        return;
    }
    if (!src || !dst || srcWidth == 0 || srcHeight == 0 || dstWidth == 0 || dstHeight == 0) return;
    if (shift > 2) shift = 2;

    size_t bxCount = (srcWidth + 3) >> 2;
    size_t byCount = (srcHeight + 3) >> 2;
    size_t blkBytes = (mtlPixelFormat == 130 || mtlPixelFormat == 131 ||
                       mtlPixelFormat == 140 || mtlPixelFormat == 141) ? 8 : 16;
    if (srcBytesPerRow == 0) srcBytesPerRow = bxCount * blkBytes;

    void (^decodeRow)(size_t by) = ^(size_t by) {
        const uint8_t *srow = src + by * srcBytesPerRow;
        size_t maxY = (by * 4 + 4 <= srcHeight) ? 4 : (srcHeight - by * 4);
        for (size_t bx = 0; bx < bxCount; bx++) {
            const uint8_t *sb = srow + bx * blkBytes;
            size_t maxX = (bx * 4 + 4 <= srcWidth) ? 4 : (srcWidth - bx * 4);

            uint8_t ch = 4;
            uint8_t blockBuf[64];
            if (mtlPixelFormat == 140 || mtlPixelFormat == 141) {
                ch = 1;
                if (mtlPixelFormat == 140) bc4_unorm_block(sb, blockBuf);
                else bc4_snorm_block(sb, (int8_t *)blockBuf);
            } else if (mtlPixelFormat == 142 || mtlPixelFormat == 143) {
                ch = 2;
                uint8_t c0[16], c1[16];
                if (mtlPixelFormat == 142) { bc4_unorm_block(sb, c0); bc4_unorm_block(sb + 8, c1); }
                else { bc4_snorm_block(sb, (int8_t *)c0); bc4_snorm_block(sb + 8, (int8_t *)c1); }
                for (int t = 0; t < 16; t++) { blockBuf[t * 2] = c0[t]; blockBuf[t * 2 + 1] = c1[t]; }
            } else if (mtlPixelFormat == 152 || mtlPixelFormat == 153) {
                bc7_decode_block(sb, blockBuf);
            } else if (mtlPixelFormat == 130 || mtlPixelFormat == 131) {
                bc1_decode_block(sb, blockBuf, 0);
            } else if (mtlPixelFormat == 132 || mtlPixelFormat == 133) {
                bc1_decode_block(sb + 8, blockBuf, 1);
                for (int t = 0; t < 16; t++) {
                    uint8_t a4 = (sb[t >> 1] >> ((t & 1) * 4)) & 0xF;
                    blockBuf[t * 4 + 3] = (uint8_t)((a4 << 4) | a4);
                }
            } else if (mtlPixelFormat == 134 || mtlPixelFormat == 135) {
                uint8_t alpha[16];
                bc4_unorm_block(sb, alpha);
                bc1_decode_block(sb + 8, blockBuf, 1);
                for (int t = 0; t < 16; t++) blockBuf[t * 4 + 3] = alpha[t];
            } else {
                memset(blockBuf, 0, sizeof(blockBuf));
            }

            if (shift == 1) {
                for (size_t qy = 0; qy < 2; qy++) {
                    size_t oy = by * 2 + qy;
                    if (oy >= dstHeight) continue;
                    size_t sy0 = qy * 2;
                    if (sy0 >= maxY) continue;
                    size_t sy1 = (sy0 + 1 < maxY) ? (sy0 + 1) : sy0;
                    uint8_t *drow = dst + oy * dstBytesPerRow;
                    for (size_t qx = 0; qx < 2; qx++) {
                        size_t ox = bx * 2 + qx;
                        if (ox >= dstWidth) continue;
                        size_t sx0 = qx * 2;
                        if (sx0 >= maxX) continue;
                        size_t sx1 = (sx0 + 1 < maxX) ? (sx0 + 1) : sx0;
                        for (uint8_t c = 0; c < ch; c++) {
                            uint32_t s = (uint32_t)blockBuf[(sy0 * 4 + sx0) * ch + c]
                                       + (uint32_t)blockBuf[(sy0 * 4 + sx1) * ch + c]
                                       + (uint32_t)blockBuf[(sy1 * 4 + sx0) * ch + c]
                                       + (uint32_t)blockBuf[(sy1 * 4 + sx1) * ch + c];
                            drow[ox * ch + c] = (uint8_t)((s + 2) >> 2);
                        }
                    }
                }
            } else {
                size_t ox = bx, oy = by;
                if (ox < dstWidth && oy < dstHeight) {
                    uint8_t *dp = dst + oy * dstBytesPerRow + ox * ch;
                    uint32_t sum[4] = {0, 0, 0, 0};
                    uint32_t cnt = (uint32_t)(maxX * maxY);
                    for (size_t py = 0; py < maxY; py++) {
                        for (size_t px = 0; px < maxX; px++) {
                            for (uint8_t c = 0; c < ch; c++) {
                                sum[c] += blockBuf[(py * 4 + px) * ch + c];
                            }
                        }
                    }
                    for (uint8_t c = 0; c < ch; c++) {
                        dp[c] = (uint8_t)((sum[c] + (cnt >> 1)) / cnt);
                    }
                }
            }
        }
    };

    if (byCount >= 16) {
        dispatch_apply(byCount, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), decodeRow);
    } else {
        for (size_t by = 0; by < byCount; by++) decodeRow(by);
    }
}
