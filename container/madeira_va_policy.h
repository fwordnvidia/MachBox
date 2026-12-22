#ifndef MADEIRA_VA_POLICY_H
#define MADEIRA_VA_POLICY_H

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Windows x64 fixed-base image window on iOS.
 *
 * The executable window and the TXM JIT RX pool share the only executable low band below the
 * dyld shared region / LayerKit reservation at 0x180000000. A pool placed directly at the end
 * of a 128 MB window (the old 0x148000000 layout) leaves no contiguous room for a larger
 * no-relocation exe. The policy here derives the window from the actual PE32+ header and
 * reserves the largest supported window first; the JIT allocator then takes the remaining
 * non-overlapping hole and shrinks the pool if necessary. */
#define MADEIRA_VA_EXE_BASE            0x140000000ULL
#define MADEIRA_VA_LOW_BAND_END        0x180000000ULL
#define MADEIRA_VA_MIN_WINDOW_BYTES    (128ULL << 20)
#define MADEIRA_VA_MAX_WINDOW_BYTES    (MADEIRA_VA_LOW_BAND_END - MADEIRA_VA_EXE_BASE)
#define MADEIRA_VA_WINDOW_ALIGN        (16ULL << 20)

static inline uint64_t madeira_va_align_up(uint64_t value, uint64_t align) {
    return (value + align - 1u) & ~(align - 1u);
}

static inline bool madeira_va_overlaps(uint64_t a_base, uint64_t a_len,
                                       uint64_t b_base, uint64_t b_len) {
    if (a_len == 0u || b_len == 0u) {
        return false;
    }
    return a_base < b_base + b_len && b_base < a_base + a_len;
}

static inline uint32_t madeira_pe_u16(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8);
}

static inline uint32_t madeira_pe_u32(const uint8_t* p) {
    return madeira_pe_u16(p) | (madeira_pe_u16(p + 2) << 16);
}

static inline uint64_t madeira_pe_u64(const uint8_t* p) {
    return (uint64_t)madeira_pe_u32(p) | ((uint64_t)madeira_pe_u32(p + 4) << 32);
}

/* Returns the 16 MB-aligned window size required by a PE32+ image whose ImageBase is in the
 * [0x140000000, 0x180000000) executable band. Relocatable images and images that fit the
 * default 128 MB window return 0. */
static inline uint64_t madeira_pe_required_window_bytes(const char* path) {
    if (!path || !path[0]) {
        return 0;
    }
    FILE* f = fopen(path, "rb");
    if (!f) {
        return 0;
    }
    uint8_t head[4096];
    const size_t n = fread(head, 1, sizeof(head), f);
    fclose(f);
    if (n < 0x40u || head[0] != 'M' || head[1] != 'Z') {
        return 0;
    }
    const uint32_t pe = madeira_pe_u32(head + 0x3c);
    if (pe < 0x40u || pe + 24u + 160u > n || madeira_pe_u32(head + pe) != 0x00004550u) {
        return 0;
    }
    const uint16_t characteristics = (uint16_t)madeira_pe_u16(head + pe + 22u);
    const uint8_t* opt = head + pe + 24u;
    if (madeira_pe_u16(opt) != 0x20bu) { /* PE32+ only */
        return 0;
    }
    const uint64_t image_base = madeira_pe_u64(opt + 24u);
    const uint64_t size_of_image = madeira_pe_u32(opt + 56u);
    const uint32_t rva_count = madeira_pe_u32(opt + 108u);
    const uint32_t reloc_rva = rva_count > 5u ? madeira_pe_u32(opt + 112u + 5u * 8u) : 0u;
    const uint32_t reloc_size = rva_count > 5u ? madeira_pe_u32(opt + 112u + 5u * 8u + 4u) : 0u;
    (void)reloc_rva;
    const bool fixed_base = (characteristics & 0x0001u) != 0u || reloc_size == 0u;
    if (!fixed_base || image_base < MADEIRA_VA_EXE_BASE ||
        image_base >= MADEIRA_VA_LOW_BAND_END || size_of_image == 0u) {
        return 0;
    }
    const uint64_t end = image_base + size_of_image;
    if (end <= MADEIRA_VA_EXE_BASE + MADEIRA_VA_MIN_WINDOW_BYTES) {
        return 0;
    }
    uint64_t needed = madeira_va_align_up(end - MADEIRA_VA_EXE_BASE, MADEIRA_VA_WINDOW_ALIGN);
    if (needed > MADEIRA_VA_MAX_WINDOW_BYTES) {
        needed = MADEIRA_VA_MAX_WINDOW_BYTES;
    }
    return needed;
}

/* MADEIRA_EXE_WINDOW_MB override, rounded up to 16 MB. Returns 0 for invalid/unset values. */
static inline uint64_t madeira_window_bytes_from_mb(const char* text) {
    if (!text || !text[0]) {
        return 0;
    }
    char* end = NULL;
    const long mb = strtol(text, &end, 10);
    if (end == text || mb < 64 || mb > 1536) {
        return 0;
    }
    uint64_t bytes = madeira_va_align_up((uint64_t)mb << 20, MADEIRA_VA_WINDOW_ALIGN);
    if (bytes < MADEIRA_VA_MIN_WINDOW_BYTES) {
        bytes = MADEIRA_VA_MIN_WINDOW_BYTES;
    }
    if (bytes > MADEIRA_VA_MAX_WINDOW_BYTES) {
        bytes = MADEIRA_VA_MAX_WINDOW_BYTES;
    }
    return bytes;
}

/* Recommended MADEIRA_EXE_WINDOW_MB for large legitimate Denuvo PE64 executables.
 * Caps safely against device available RAM (1536 MB on >= 10 GB devices, 768 MB on <= 8 GB). */
static inline uint32_t madeira_denuvo_recommended_window_mb(uint32_t size_of_image_mb,
                                                            uint64_t avail_mem_bytes) {
    uint64_t padded = (uint64_t)size_of_image_mb + 256ULL;
    uint64_t aligned = madeira_va_align_up(padded, 64ULL);
    uint64_t cap = (avail_mem_bytes >= (10ULL << 30)) ? 1536ULL : 768ULL;
    if (aligned < 256ULL) {
        aligned = 256ULL;
    }
    if (aligned > cap) {
        aligned = cap;
    }
    return (uint32_t)aligned;
}

#endif
