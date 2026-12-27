// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#ifndef MC_CONTROLLER_HAPTICS_CORE_H
#define MC_CONTROLLER_HAPTICS_CORE_H

#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <time.h>

#define MC_HAPTICS_TIER_COUNT 5

static const float kMCHapticsTierIntensities[MC_HAPTICS_TIER_COUNT] = {
    0.28f, 0.45f, 0.65f, 0.85f, 1.00f
};

static inline float mc_haptics_clamp01(float v) {
    if (!isfinite(v) || v <= 0.0f) return 0.0f;
    return (v >= 1.0f) ? 1.0f : v;
}

static inline bool mc_haptics_should_use_device_fallback(bool externalHapticActive,
                                                        bool hasExternalController,
                                                        bool deviceSupportsHaptics) {
    return !externalHapticActive && hasExternalController && deviceSupportsHaptics;
}

static inline int mc_haptics_quantize_tier(float intensity) {
    float c = mc_haptics_clamp01(intensity);
    if (c <= 0.365f) return 0;
    if (c <= 0.550f) return 1;
    if (c <= 0.750f) return 2;
    if (c <= 0.925f) return 3;
    return 4;
}

static inline uint64_t mc_haptics_now_ms(void) {
    struct timespec ts = {0};
    clock_gettime(CLOCK_UPTIME_RAW, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static inline uint64_t mc_haptics_now_ns(void) {
    struct timespec ts = {0};
    clock_gettime(CLOCK_UPTIME_RAW, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

typedef struct {
    _Atomic uint32_t low_q16;
    _Atomic uint32_t high_q16;
    _Atomic uint64_t low_ms;
    _Atomic uint64_t high_ms;
    _Atomic uint64_t last_dsp_low_fire_ms;
    _Atomic uint64_t last_dsp_high_fire_ms;
    _Atomic int32_t audio_enabled;
    _Atomic int32_t in_background;
    _Atomic bool app_active;
    _Atomic bool engine_running;
    _Atomic int32_t worker_armed;
    // Sequential audio-callback DSP state (touched only on the single audio producer thread,
    // reset atomically via generation bump if needed)
    float lp_state;
    float hp_prev_in;
    float hp_state;
    float low_ema;
    float high_ema;
} MCHapticsLockFreeAudioState;

static inline void mc_haptics_lf_init(MCHapticsLockFreeAudioState *st) {
    atomic_store_explicit(&st->low_q16, 0, memory_order_relaxed);
    atomic_store_explicit(&st->high_q16, 0, memory_order_relaxed);
    atomic_store_explicit(&st->low_ms, 0, memory_order_relaxed);
    atomic_store_explicit(&st->high_ms, 0, memory_order_relaxed);
    atomic_store_explicit(&st->last_dsp_low_fire_ms, 0, memory_order_relaxed);
    atomic_store_explicit(&st->last_dsp_high_fire_ms, 0, memory_order_relaxed);
    atomic_store_explicit(&st->audio_enabled, 1, memory_order_relaxed);
    atomic_store_explicit(&st->in_background, 0, memory_order_relaxed);
    atomic_store_explicit(&st->app_active, true, memory_order_relaxed);
    atomic_store_explicit(&st->engine_running, true, memory_order_relaxed);
    atomic_store_explicit(&st->worker_armed, 0, memory_order_relaxed);
    st->lp_state = 0.0f;
    st->hp_prev_in = 0.0f;
    st->hp_state = 0.0f;
    st->low_ema = 0.015f;
    st->high_ema = 0.012f;
}

static inline void mc_haptics_lf_set_engine_running(MCHapticsLockFreeAudioState *st, bool running) {
    atomic_store_explicit(&st->engine_running, running, memory_order_release);
}

static inline bool mc_haptics_lf_is_engine_running(const MCHapticsLockFreeAudioState *st) {
    return atomic_load_explicit(&st->engine_running, memory_order_acquire);
}

static inline void mc_haptics_atomic_fetch_max_u32(_Atomic uint32_t *slot, uint32_t val) {
    uint32_t cur = atomic_load_explicit(slot, memory_order_relaxed);
    while (val > cur && !atomic_compare_exchange_weak_explicit(slot, &cur, val, memory_order_release, memory_order_relaxed)) {
    }
}

// Returns true iff worker_armed transitioned 0 -> 1 and caller should wake consumer timer once.
static inline bool mc_haptics_lf_publish_impulse(MCHapticsLockFreeAudioState *st,
                                                 float low,
                                                 float high,
                                                 uint64_t nowMs) {
    float l = mc_haptics_clamp01(low);
    float h = mc_haptics_clamp01(high);
    if (l <= 0.02f && h <= 0.02f) return false;
    if (!atomic_load_explicit(&st->audio_enabled, memory_order_relaxed) ||
        atomic_load_explicit(&st->in_background, memory_order_relaxed) ||
        !atomic_load_explicit(&st->engine_running, memory_order_acquire)) {
        return false;
    }
    if (l > 0.02f) {
        uint32_t q = (uint32_t)(l * 65535.0f + 0.5f);
        mc_haptics_atomic_fetch_max_u32(&st->low_q16, q);
        atomic_store_explicit(&st->low_ms, nowMs, memory_order_release);
    }
    if (h > 0.02f) {
        uint32_t q = (uint32_t)(h * 65535.0f + 0.5f);
        mc_haptics_atomic_fetch_max_u32(&st->high_q16, q);
        atomic_store_explicit(&st->high_ms, nowMs, memory_order_release);
    }
    return atomic_exchange_explicit(&st->worker_armed, 1, memory_order_acq_rel) == 0;
}

static inline bool mc_haptics_lf_process_rms(MCHapticsLockFreeAudioState *st,
                                             float lowRms,
                                             float highRms,
                                             uint64_t nowMs) {
    st->low_ema = st->low_ema * 0.92f + lowRms * 0.08f;
    st->high_ema = st->high_ema * 0.90f + highRms * 0.10f;
    if (st->low_ema < 0.012f) st->low_ema = 0.012f;
    if (st->high_ema < 0.010f) st->high_ema = 0.010f;

    float fireL = 0.0f, fireH = 0.0f;
    uint64_t lastL = atomic_load_explicit(&st->last_dsp_low_fire_ms, memory_order_relaxed);
    if (lowRms > st->low_ema * 1.9f && lowRms > 0.045f && nowMs > lastL + 55ULL) {
        atomic_store_explicit(&st->last_dsp_low_fire_ms, nowMs, memory_order_relaxed);
        fireL = mc_haptics_clamp01((lowRms - st->low_ema) * 3.2f);
    }
    uint64_t lastH = atomic_load_explicit(&st->last_dsp_high_fire_ms, memory_order_relaxed);
    if (highRms > st->high_ema * 2.1f && highRms > 0.030f && nowMs > lastH + 45ULL) {
        atomic_store_explicit(&st->last_dsp_high_fire_ms, nowMs, memory_order_relaxed);
        fireH = mc_haptics_clamp01((highRms - st->high_ema) * 4.2f);
    }
    if (fireL > 0.04f || fireH > 0.04f) {
        return mc_haptics_lf_publish_impulse(st, fireL, fireH, nowMs);
    }
    return false;
}

static inline bool mc_haptics_lf_submit_pcm_f32(MCHapticsLockFreeAudioState *st,
                                                const float *pcm,
                                                int frames,
                                                int channels,
                                                uint64_t nowMs) {
    if (!pcm || frames <= 0 || channels <= 0) return false;
    if (!atomic_load_explicit(&st->audio_enabled, memory_order_relaxed) ||
        atomic_load_explicit(&st->in_background, memory_order_relaxed) ||
        !atomic_load_explicit(&st->engine_running, memory_order_acquire)) {
        return false;
    }
    const float lpAlpha = 0.022f;
    float lp = st->lp_state;
    float hpPrev = st->hp_prev_in;
    float hp = st->hp_state;
    double lowSq = 0.0, highSq = 0.0;
    for (int i = 0; i < frames; ++i) {
        const float *row = pcm + (size_t)i * (size_t)channels;
        float mono = (channels >= 2) ? (0.5f * (row[0] + row[1])) : row[0];
        lp += lpAlpha * (mono - lp);
        hp = 0.88f * (hp + mono - hpPrev);
        hpPrev = mono;
        lowSq += (double)lp * (double)lp;
        highSq += (double)hp * (double)hp;
    }
    st->lp_state = lp;
    st->hp_prev_in = hpPrev;
    st->hp_state = hp;
    float lowRms = sqrtf((float)(lowSq / (double)frames));
    float highRms = sqrtf((float)(highSq / (double)frames));
    return mc_haptics_lf_process_rms(st, lowRms, highRms, nowMs);
}

static inline bool mc_haptics_lf_submit_pcm_s16(MCHapticsLockFreeAudioState *st,
                                                const int16_t *pcm,
                                                int frames,
                                                int channels,
                                                uint64_t nowMs) {
    if (!pcm || frames <= 0 || channels <= 0) return false;
    if (!atomic_load_explicit(&st->audio_enabled, memory_order_relaxed) ||
        atomic_load_explicit(&st->in_background, memory_order_relaxed) ||
        !atomic_load_explicit(&st->engine_running, memory_order_acquire)) {
        return false;
    }
    const float lpAlpha = 0.022f;
    float lp = st->lp_state;
    float hpPrev = st->hp_prev_in;
    float hp = st->hp_state;
    double lowSq = 0.0, highSq = 0.0;
    const float inv32768 = 1.0f / 32768.0f;
    for (int i = 0; i < frames; ++i) {
        const int16_t *row = pcm + (size_t)i * (size_t)channels;
        float mono = (channels >= 2) ? (0.5f * ((float)row[0] + (float)row[1]) * inv32768)
                                     : ((float)row[0] * inv32768);
        lp += lpAlpha * (mono - lp);
        hp = 0.88f * (hp + mono - hpPrev);
        hpPrev = mono;
        lowSq += (double)lp * (double)lp;
        highSq += (double)hp * (double)hp;
    }
    st->lp_state = lp;
    st->hp_prev_in = hpPrev;
    st->hp_state = hp;
    float lowRms = sqrtf((float)(lowSq / (double)frames));
    float highRms = sqrtf((float)(highSq / (double)frames));
    return mc_haptics_lf_process_rms(st, lowRms, highRms, nowMs);
}

static inline void mc_haptics_lf_consume_peaks(MCHapticsLockFreeAudioState *st,
                                               uint64_t nowMs,
                                               float *out_low,
                                               float *out_high) {
    uint32_t lq = atomic_exchange_explicit(&st->low_q16, 0, memory_order_acq_rel);
    uint32_t hq = atomic_exchange_explicit(&st->high_q16, 0, memory_order_acq_rel);
    uint64_t lms = atomic_load_explicit(&st->low_ms, memory_order_acquire);
    uint64_t hms = atomic_load_explicit(&st->high_ms, memory_order_acquire);
    float l = (lq > 0 && nowMs <= lms + 120ULL) ? ((float)lq / 65535.0f) : 0.0f;
    float h = (hq > 0 && nowMs <= hms + 110ULL) ? ((float)hq / 65535.0f) : 0.0f;
    if (out_low) *out_low = l;
    if (out_high) *out_high = h;
}

#endif /* MC_CONTROLLER_HAPTICS_CORE_H */
