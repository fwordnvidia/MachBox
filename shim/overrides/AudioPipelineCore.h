#ifndef SHIM_AUDIO_PIPELINE_CORE_H
#define SHIM_AUDIO_PIPELINE_CORE_H

#include <math.h>
#include <stdint.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

#define SHIM_AUDIO_MAX_CHANNELS 8u
#define SHIM_AUDIO_MAX_FRAMES   4096u
#define SHIM_AUDIO_SURROUND_THRESHOLD 1e-3f /* -60 dBFS */

typedef enum {
    SHIM_SPATIAL_OFF = 0,
    SHIM_SPATIAL_NATIVE = 1,
    SHIM_SPATIAL_AUTO = 2
} ShimSpatialMode;

typedef enum {
    SHIM_ROUTE_BUILT_IN = 0,
    SHIM_ROUTE_HEADPHONES = 1,
    SHIM_ROUTE_EXT_STEREO = 2,
    SHIM_ROUTE_EXT_MULTICHANNEL = 3
} ShimAudioRouteKind;

typedef enum {
    SHIM_ACT_PASSTHROUGH_STEREO = 0,
    SHIM_ACT_PASSTHROUGH_LPCM_5_1 = 1,
    SHIM_ACT_PASSTHROUGH_LPCM_7_1 = 2,
    SHIM_ACT_SPATIAL_BED_STEREO = 3,
    SHIM_ACT_SPATIAL_BED_5_1 = 4,
    SHIM_ACT_SPATIAL_BED_7_1 = 5,
    SHIM_ACT_DOWNMIX_TO_STEREO = 6
} ShimAudioAction;

typedef struct {
    uint32_t activeFrames;
    uint32_t silentFrames;
    uint8_t isTrueMultichannel;
    float lastSurroundPeak;
} ShimSurroundDetector;

typedef struct {
    double sumSq[SHIM_AUDIO_MAX_CHANNELS];
    float peak[SHIM_AUDIO_MAX_CHANNELS];
    uint32_t frames;
    float lastDbfs[SHIM_AUDIO_MAX_CHANNELS];
    uint8_t lastActiveMask;
} ShimAudioChannelMeter;

static inline void shim_audio_meter_reset(ShimAudioChannelMeter *m) {
    if (!m) return;
    for (uint32_t c = 0u; c < SHIM_AUDIO_MAX_CHANNELS; c++) {
        m->sumSq[c] = 0.0;
        m->peak[c] = 0.0f;
        m->lastDbfs[c] = -96.0f;
    }
    m->frames = 0u;
    m->lastActiveMask = 0u;
}

static inline void shim_audio_meter_accumulate(ShimAudioChannelMeter *m,
                                               float *const *planes,
                                               uint32_t numChannels,
                                               uint32_t numFrames) {
    if (!m || !planes || numFrames == 0u) return;
    uint32_t chCount = (numChannels > SHIM_AUDIO_MAX_CHANNELS) ? SHIM_AUDIO_MAX_CHANNELS : numChannels;
    for (uint32_t c = 0u; c < chCount; c++) {
        const float *p = planes[c];
        if (!p) continue;
        double sq = 0.0;
        float pk = m->peak[c];
        for (uint32_t i = 0u; i < numFrames; i++) {
            float v = p[i];
            float av = fabsf(v);
            if (av > pk) pk = av;
            sq += (double)v * (double)v;
        }
        m->sumSq[c] += sq;
        m->peak[c] = pk;
    }
    if (UINT32_MAX - m->frames >= numFrames) {
        m->frames += numFrames;
    } else {
        m->frames = UINT32_MAX;
    }
}

static inline void shim_audio_meter_snapshot(ShimAudioChannelMeter *m,
                                             float *outDbfs,
                                             uint8_t *outActiveMask) {
    if (!m) return;
    uint32_t n = m->frames;
    uint8_t mask = 0u;
    for (uint32_t c = 0u; c < SHIM_AUDIO_MAX_CHANNELS; c++) {
        float db = -96.0f;
        if (n > 0u) {
            double rms = sqrt(m->sumSq[c] / (double)n);
            if (rms > 1.584893e-5) { /* -96 dBFS */
                db = (float)(20.0 * log10(rms));
                if (db > 0.0f) db = 0.0f;
                if (db < -96.0f) db = -96.0f;
            }
            if (m->peak[c] >= SHIM_AUDIO_SURROUND_THRESHOLD) {
                mask |= (uint8_t)(1u << c);
            }
        }
        m->lastDbfs[c] = db;
        if (outDbfs) outDbfs[c] = db;
        m->sumSq[c] = 0.0;
        m->peak[c] = 0.0f;
    }
    m->frames = 0u;
    m->lastActiveMask = mask;
    if (outActiveMask) *outActiveMask = mask;
}

static inline float shim_audio_soft_clamp(float x) {
    if (x > 1.0f) return 1.0f - 0.1f / (1.0f + (x - 1.0f) * 10.0f);
    if (x < -1.0f) return -1.0f + 0.1f / (1.0f + (-x - 1.0f) * 10.0f);
    return x;
}

static inline void shim_surround_detector_reset(ShimSurroundDetector *d) {
    if (!d) return;
    d->activeFrames = 0u;
    d->silentFrames = 0u;
    d->isTrueMultichannel = 0u;
    d->lastSurroundPeak = 0.0f;
}

static inline uint8_t shim_surround_detector_update(ShimSurroundDetector *d,
                                                    float *const *planes,
                                                    uint32_t numChannels,
                                                    uint32_t numFrames,
                                                    double sampleRate) {
    if (!d) return 0u;
    if (numChannels <= 2u || !planes || numFrames == 0u) {
        shim_surround_detector_reset(d);
        return 0u;
    }

    double sr = (sampleRate > 1000.0) ? sampleRate : 48000.0;
    uint32_t latchFrames = (uint32_t)(0.10 * sr);  /* ~100 ms */
    uint32_t dropFrames = (uint32_t)(4.00 * sr);   /* ~4.0 s */
    if (latchFrames < 1u) latchFrames = 1u;
    if (dropFrames < 1u) dropFrames = 1u;

    uint32_t chCount = (numChannels > SHIM_AUDIO_MAX_CHANNELS) ? SHIM_AUDIO_MAX_CHANNELS : numChannels;
    float peak = 0.0f;
    for (uint32_t ch = 2u; ch < chCount; ch++) {
        const float *p = planes[ch];
        if (!p) continue;
        for (uint32_t i = 0u; i < numFrames; i++) {
            float v = fabsf(p[i]);
            if (v > peak) peak = v;
        }
    }
    d->lastSurroundPeak = peak;

    if (peak >= SHIM_AUDIO_SURROUND_THRESHOLD) {
        d->silentFrames = 0u;
        if (!d->isTrueMultichannel) {
            if (UINT32_MAX - d->activeFrames >= numFrames) {
                d->activeFrames += numFrames;
            } else {
                d->activeFrames = UINT32_MAX;
            }
            if (d->activeFrames >= latchFrames) {
                d->isTrueMultichannel = 1u;
            }
        }
    } else {
        d->activeFrames = 0u;
        if (d->isTrueMultichannel) {
            if (UINT32_MAX - d->silentFrames >= numFrames) {
                d->silentFrames += numFrames;
            } else {
                d->silentFrames = UINT32_MAX;
            }
            if (d->silentFrames >= dropFrames) {
                d->isTrueMultichannel = 0u;
                d->silentFrames = 0u;
            }
        }
    }

    return d->isTrueMultichannel;
}

static inline ShimAudioAction shim_audio_decide_route(ShimSpatialMode mode,
                                                      ShimAudioRouteKind route,
                                                      uint32_t hwMaxChannels,
                                                      uint32_t gameChannels,
                                                      int isTrueMultichannel) {
    if (mode == SHIM_SPATIAL_OFF) {
        return (gameChannels > 2u) ? SHIM_ACT_DOWNMIX_TO_STEREO : SHIM_ACT_PASSTHROUGH_STEREO;
    }

    if (route == SHIM_ROUTE_EXT_MULTICHANNEL && hwMaxChannels >= 6u) {
        if (gameChannels >= 6u && isTrueMultichannel) {
            if (gameChannels >= 8u && hwMaxChannels >= 8u) {
                return SHIM_ACT_PASSTHROUGH_LPCM_7_1;
            }
            return SHIM_ACT_PASSTHROUGH_LPCM_5_1;
        }
        return SHIM_ACT_PASSTHROUGH_STEREO;
    }

    if (route == SHIM_ROUTE_EXT_STEREO) {
        return (gameChannels > 2u && isTrueMultichannel)
            ? SHIM_ACT_DOWNMIX_TO_STEREO
            : SHIM_ACT_PASSTHROUGH_STEREO;
    }

    if (route == SHIM_ROUTE_HEADPHONES) {
        if (gameChannels >= 8u && isTrueMultichannel) {
            return SHIM_ACT_SPATIAL_BED_7_1;
        }
        if (gameChannels >= 6u && isTrueMultichannel) {
            return SHIM_ACT_SPATIAL_BED_5_1;
        }
        if (mode == SHIM_SPATIAL_AUTO) {
            return SHIM_ACT_SPATIAL_BED_STEREO;
        }
        return SHIM_ACT_PASSTHROUGH_STEREO;
    }

    /* SHIM_ROUTE_BUILT_IN */
    if (gameChannels >= 8u && isTrueMultichannel) {
        return SHIM_ACT_SPATIAL_BED_7_1;
    }
    if (gameChannels >= 6u && isTrueMultichannel) {
        return SHIM_ACT_SPATIAL_BED_5_1;
    }
    return SHIM_ACT_PASSTHROUGH_STEREO;
}

/* Normalize interleaved or non-interleaved Float32 / Int16 PCM (1..8 ch) into planar float32 outPlanes[0..7].
 * When inChannels == 1, duplicates mono into both L (0) and R (1). Zeroes unused planes. */
static inline void shim_audio_normalize_to_planar_f32(const void *const *srcBuffers,
                                                      uint32_t numSrcBuffers,
                                                      uint32_t inChannels,
                                                      uint32_t numFrames,
                                                      int isFloat,
                                                      int isNonInterleaved,
                                                      int bitsPerChannel,
                                                      float *const *outPlanes) {
    if (!outPlanes || numFrames == 0u) return;
    if (numFrames > SHIM_AUDIO_MAX_FRAMES) numFrames = SHIM_AUDIO_MAX_FRAMES;

    uint32_t chCount = inChannels;
    if (chCount > SHIM_AUDIO_MAX_CHANNELS) chCount = SHIM_AUDIO_MAX_CHANNELS;

    for (uint32_t ch = 0u; ch < SHIM_AUDIO_MAX_CHANNELS; ch++) {
        if (outPlanes[ch]) {
            memset(outPlanes[ch], 0, (size_t)numFrames * sizeof(float));
        }
    }
    if (!srcBuffers || numSrcBuffers == 0u || chCount == 0u) return;

    const float inv16 = 1.0f / 32768.0f;

    if (isNonInterleaved) {
        uint32_t avail = (numSrcBuffers < chCount) ? numSrcBuffers : chCount;
        for (uint32_t ch = 0u; ch < avail; ch++) {
            float *dst = outPlanes[ch];
            const void *src = srcBuffers[ch];
            if (!dst || !src) continue;
            if (isFloat && bitsPerChannel == 32) {
                memcpy(dst, src, (size_t)numFrames * sizeof(float));
            } else if (!isFloat && bitsPerChannel == 16) {
                const int16_t *s16 = (const int16_t *)src;
                for (uint32_t i = 0u; i < numFrames; i++) {
                    dst[i] = (float)s16[i] * inv16;
                }
            }
        }
    } else {
        const void *src = srcBuffers[0];
        if (src) {
            if (isFloat && bitsPerChannel == 32) {
                const float *sf = (const float *)src;
                for (uint32_t i = 0u; i < numFrames; i++) {
                    const float *frame = sf + (size_t)i * inChannels;
                    for (uint32_t ch = 0u; ch < chCount; ch++) {
                        if (outPlanes[ch]) outPlanes[ch][i] = frame[ch];
                    }
                }
            } else if (!isFloat && bitsPerChannel == 16) {
                const int16_t *s16 = (const int16_t *)src;
                for (uint32_t i = 0u; i < numFrames; i++) {
                    const int16_t *frame = s16 + (size_t)i * inChannels;
                    for (uint32_t ch = 0u; ch < chCount; ch++) {
                        if (outPlanes[ch]) outPlanes[ch][i] = (float)frame[ch] * inv16;
                    }
                }
            }
        }
    }

    if (chCount == 1u && outPlanes[0] && outPlanes[1]) {
        memcpy(outPlanes[1], outPlanes[0], (size_t)numFrames * sizeof(float));
    }
}

/* ITU-R BS.775 downmix for 3..8ch (MPEG_7_1_C / MPEG_5_1_A order: L, R, C, LFE, Ls, Rs, Rls, Rrs) */
static inline void shim_audio_downmix_to_stereo(float *const *inPlanes,
                                                uint32_t inCh,
                                                float *outL,
                                                float *outR,
                                                uint32_t numFrames) {
    if (!inPlanes || !outL || !outR || numFrames == 0u) return;
    if (inCh <= 1u) {
        const float *m = inPlanes[0];
        if (m) {
            memcpy(outL, m, (size_t)numFrames * sizeof(float));
            memcpy(outR, m, (size_t)numFrames * sizeof(float));
        } else {
            memset(outL, 0, (size_t)numFrames * sizeof(float));
            memset(outR, 0, (size_t)numFrames * sizeof(float));
        }
        return;
    }
    if (inCh == 2u) {
        if (inPlanes[0]) memcpy(outL, inPlanes[0], (size_t)numFrames * sizeof(float));
        else memset(outL, 0, (size_t)numFrames * sizeof(float));
        if (inPlanes[1]) memcpy(outR, inPlanes[1], (size_t)numFrames * sizeof(float));
        else memset(outR, 0, (size_t)numFrames * sizeof(float));
        return;
    }

    const float kInvSqrt2 = 0.70710678f;
    const float kLfeWeight = 0.5f;

    const float *L   = inPlanes[0];
    const float *R   = inPlanes[1];
    const float *C   = (inCh >= 3u) ? inPlanes[2] : NULL;
    const float *LFE = (inCh >= 4u) ? inPlanes[3] : NULL;
    const float *Ls  = (inCh >= 5u) ? inPlanes[4] : NULL;
    const float *Rs  = (inCh >= 6u) ? inPlanes[5] : NULL;
    const float *Rls = (inCh >= 7u) ? inPlanes[6] : NULL;
    const float *Rrs = (inCh >= 8u) ? inPlanes[7] : NULL;

    for (uint32_t i = 0u; i < numFrames; i++) {
        float l = L ? L[i] : 0.0f;
        float r = R ? R[i] : 0.0f;
        float c = C ? C[i] * kInvSqrt2 : 0.0f;
        float lfe = LFE ? LFE[i] * kLfeWeight : 0.0f;
        float ls = Ls ? Ls[i] * kInvSqrt2 : 0.0f;
        float rs = Rs ? Rs[i] * kInvSqrt2 : 0.0f;
        float rls = Rls ? Rls[i] * kInvSqrt2 : 0.0f;
        float rrs = Rrs ? Rrs[i] * kInvSqrt2 : 0.0f;

        outL[i] = shim_audio_soft_clamp(l + c + lfe + ls + rls);
        outR[i] = shim_audio_soft_clamp(r + c + lfe + rs + rrs);
    }
}

/* Fold MPEG_7_1_C (L, R, C, LFE, Ls, Rs, Rls, Rrs) -> MPEG_5_1_A (L, R, C, LFE, Ls + 0.7071*Rls, Rs + 0.7071*Rrs) */
static inline void shim_audio_fold_71_to_51(float *const *in8,
                                            float *const *out6,
                                            uint32_t numFrames) {
    if (!in8 || !out6 || numFrames == 0u) return;
    const float kInvSqrt2 = 0.70710678f;

    for (uint32_t ch = 0u; ch < 4u; ch++) {
        if (!out6[ch]) continue;
        if (in8[ch]) memcpy(out6[ch], in8[ch], (size_t)numFrames * sizeof(float));
        else memset(out6[ch], 0, (size_t)numFrames * sizeof(float));
    }
    const float *Ls = in8[4];
    const float *Rs = in8[5];
    const float *Rls = in8[6];
    const float *Rrs = in8[7];
    if (out6[4]) {
        for (uint32_t i = 0u; i < numFrames; i++) {
            float v = (Ls ? Ls[i] : 0.0f) + (Rls ? Rls[i] * kInvSqrt2 : 0.0f);
            out6[4][i] = shim_audio_soft_clamp(v);
        }
    }
    if (out6[5]) {
        for (uint32_t i = 0u; i < numFrames; i++) {
            float v = (Rs ? Rs[i] : 0.0f) + (Rrs ? Rrs[i] * kInvSqrt2 : 0.0f);
            out6[5][i] = shim_audio_soft_clamp(v);
        }
    }
}

static inline const char *shim_audio_action_name(ShimAudioAction act) {
    switch (act) {
        case SHIM_ACT_PASSTHROUGH_STEREO:   return "stereo_passthrough";
        case SHIM_ACT_PASSTHROUGH_LPCM_5_1: return "lpcm_5_1";
        case SHIM_ACT_PASSTHROUGH_LPCM_7_1: return "lpcm_7_1";
        case SHIM_ACT_SPATIAL_BED_STEREO:   return "spatial_bed_2_0";
        case SHIM_ACT_SPATIAL_BED_5_1:      return "spatial_bed_5_1";
        case SHIM_ACT_SPATIAL_BED_7_1:      return "spatial_bed_7_1";
        case SHIM_ACT_DOWNMIX_TO_STEREO:    return "downmix_2_0";
        default:                            return "unknown";
    }
}

static inline const char *shim_audio_route_name(ShimAudioRouteKind r) {
    switch (r) {
        case SHIM_ROUTE_BUILT_IN:         return "built_in";
        case SHIM_ROUTE_HEADPHONES:       return "headphones";
        case SHIM_ROUTE_EXT_STEREO:       return "ext_stereo";
        case SHIM_ROUTE_EXT_MULTICHANNEL: return "ext_multichannel";
        default:                          return "unknown";
    }
}

/* 10-slice AUSpatialMixer silence detector & direct-stereo fallback guard.
 * Returns 1 when spatial mixer output should be bypassed to direct stereo downmix. */
static inline int shim_spatial_silence_guard_step(uint32_t *ioSilentStreak,
                                                  uint8_t *ioBypassed,
                                                  float inputMaxAbs,
                                                  float outputPeak) {
    if (!ioSilentStreak || !ioBypassed) return 0;
    if (*ioBypassed) return 1;
    if (inputMaxAbs > 1e-4f && outputPeak <= 1e-6f) {
        (*ioSilentStreak)++;
        if (*ioSilentStreak >= 10u) {
            *ioBypassed = 1u;
            return 1;
        }
    } else if (outputPeak > 1e-6f) {
        *ioSilentStreak = 0u;
    }
    return 0;
}

static inline void shim_spatial_silence_guard_reset(uint32_t *ioSilentStreak,
                                                    uint8_t *ioBypassed) {
    if (ioSilentStreak) *ioSilentStreak = 0u;
    if (ioBypassed) *ioBypassed = 0u;
}

#ifdef __cplusplus
}
#endif

#endif /* SHIM_AUDIO_PIPELINE_CORE_H */
