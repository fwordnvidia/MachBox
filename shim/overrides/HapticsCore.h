#ifndef SHIM_HAPTICS_CORE_H
#define SHIM_HAPTICS_CORE_H

#include <math.h>
#include <stdint.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

#define SHIM_HAPTICS_MAX_FINGERPRINTS 32u

typedef enum {
    SHIM_HAPTICS_OFF = 0,
    SHIM_HAPTICS_NATIVE_ONLY = 1,
    SHIM_HAPTICS_AUDIO_ASSIST = 2,
    SHIM_HAPTICS_AUTO = 3
} ShimHapticsMode;

typedef enum {
    SHIM_HAPTICS_STRENGTH_LOW = 0,
    SHIM_HAPTICS_STRENGTH_MEDIUM = 1,
    SHIM_HAPTICS_STRENGTH_HIGH = 2
} ShimHapticsStrength;

typedef enum {
    SHIM_HBTN_FACE = 0,
    SHIM_HBTN_DPAD = 1,
    SHIM_HBTN_SHOULDER = 2,
    SHIM_HBTN_TRIGGER = 3,
    SHIM_HBTN_STICK = 4,
    SHIM_HBTN_MENU = 5
} ShimHapticsButtonKind;

typedef struct {
    float leftMotor;
    uint64_t leftUntilMs;
    float rightMotor;
    uint64_t rightUntilMs;
    float triggerMotor;
    uint64_t triggerUntilMs;

    float prevLeftMotor;
    float prevRightMotor;
    float prevTriggerMotor;
    uint64_t lastTexturePulseMs;
} ShimDualMotorState;

typedef struct {
    float contIntensity;
    float contSharpness;
    int emitTransient;
    float transientIntensity;
    float transientSharpness;
    int anyActive;
} ShimDualLayerCmd;

typedef struct {
    float minLeft;
    float maxLeft;
    float minRight;
    float maxRight;
    uint64_t cooldownMs;
    uint64_t lastFiredMs;
} ShimHapticFingerprintRule;

typedef struct {
    float lpState;
    float baselineRms;
    uint64_t lastButtonMs;
    uint64_t lastFireMs;
    uint64_t pendingFireMs;
    float pendingIntensity;
    float pendingSharpness;
    int hasPending;
} ShimAudioTransientGate;

static inline float shim_haptics_clamp01(float v) {
    if (v < 0.0f) return 0.0f;
    if (v > 1.0f) return 1.0f;
    return v;
}

static inline float shim_haptics_strength_scale(ShimHapticsStrength strength) {
    switch (strength) {
        case SHIM_HAPTICS_STRENGTH_LOW:    return 0.55f;
        case SHIM_HAPTICS_STRENGTH_HIGH:   return 1.00f;
        case SHIM_HAPTICS_STRENGTH_MEDIUM:
        default:                           return 0.85f;
    }
}

/* Non-linear perceptual boost for slim Taptic Engine actuators:
 * lifts subtle 0.15..0.45 console rumble into clear tactile feedback while staying strictly monotonic. */
static inline float shim_haptics_perceptual_boost(float raw, ShimHapticsStrength strength) {
    float x = shim_haptics_clamp01(raw);
    if (x <= 0.01f) return 0.0f;
    switch (strength) {
        case SHIM_HAPTICS_STRENGTH_LOW:
            return shim_haptics_clamp01(powf(x, 0.80f) * 0.65f);
        case SHIM_HAPTICS_STRENGTH_HIGH:
            return shim_haptics_clamp01(powf(x, 0.50f) * 1.15f);
        case SHIM_HAPTICS_STRENGTH_MEDIUM:
        default:
            return shim_haptics_clamp01(powf(x, 0.62f));
    }
}

static inline void shim_dual_motor_reset(ShimDualMotorState *s) {
    if (!s) return;
    memset(s, 0, sizeof(*s));
}

static inline void shim_dual_motor_set(ShimDualMotorState *s,
                                       int isRight,
                                       int isTrigger,
                                       float intensity,
                                       uint64_t durationMs,
                                       uint64_t nowMs) {
    if (!s) return;
    float amp = shim_haptics_clamp01(intensity);
    uint64_t dur = (amp < 0.01f) ? 0ULL : ((durationMs == 0ULL) ? 180ULL : durationMs);
    if (dur > 5000ULL) dur = 5000ULL;
    uint64_t until = (amp < 0.01f) ? nowMs : (nowMs + dur);

    if (isTrigger) {
        s->triggerMotor = (amp < 0.01f) ? 0.0f : amp;
        s->triggerUntilMs = until;
    } else if (isRight) {
        s->rightMotor = (amp < 0.01f) ? 0.0f : amp;
        s->rightUntilMs = until;
    } else {
        s->leftMotor = (amp < 0.01f) ? 0.0f : amp;
        s->leftUntilMs = until;
    }
}

static inline void shim_dual_motor_step(ShimDualMotorState *s,
                                        ShimHapticsStrength strength,
                                        uint64_t nowMs,
                                        ShimDualLayerCmd *outCmd) {
    if (!outCmd) return;
    memset(outCmd, 0, sizeof(*outCmd));
    if (!s) return;

    if (s->leftMotor > 0.0f && nowMs >= s->leftUntilMs) s->leftMotor = 0.0f;
    if (s->rightMotor > 0.0f && nowMs >= s->rightUntilMs) s->rightMotor = 0.0f;
    if (s->triggerMotor > 0.0f && nowMs >= s->triggerUntilMs) s->triggerMotor = 0.0f;

    float L = (s->leftMotor >= 0.01f) ? s->leftMotor : 0.0f;
    float R = (s->rightMotor >= 0.01f) ? s->rightMotor : 0.0f;
    float T = (s->triggerMotor >= 0.01f) ? s->triggerMotor : 0.0f;
    float hiFreq = (R > T) ? R : T;

    /* Layer 1: Low-frequency continuous bed (heavy left motor dominant + richer right motor carry) */
    float hiCarry = hiFreq * 0.65f;
    float rawBed = (L > hiCarry) ? L : hiCarry;
    if (rawBed > 0.01f) {
        float ratioHi = hiFreq / (L + hiFreq + 1e-4f);
        float sharp = 0.22f + ratioHi * 0.28f;
        outCmd->contIntensity = shim_haptics_perceptual_boost(rawBed, strength);
        outCmd->contSharpness = shim_haptics_clamp01(sharp);
        outCmd->anyActive = 1;
    }

    /* Layer 2: Rising-edge thump on heavy left motor + high-sharpness texture on right/trigger motors */
    float leftDelta = L - s->prevLeftMotor;
    float rightDelta = R - s->prevRightMotor;
    float trigDelta = T - s->prevTriggerMotor;
    int risingRight = (rightDelta >= 0.12f) || (trigDelta >= 0.12f);
    int sustainedHi = (hiFreq >= 0.15f) && (s->lastTexturePulseMs == 0ULL || (nowMs >= s->lastTexturePulseMs + 36ULL));
    int risingLeft = (leftDelta >= 0.16f) && (L >= 0.18f);

    if (risingRight || sustainedHi) {
        float pulseAmp = shim_haptics_perceptual_boost(hiFreq, strength);
        if (risingRight) {
            pulseAmp = shim_haptics_clamp01(pulseAmp * 1.12f);
        }
        if (pulseAmp >= 0.05f) {
            outCmd->emitTransient = 1;
            outCmd->transientIntensity = pulseAmp;
            outCmd->transientSharpness = risingRight ? 0.94f : 0.84f;
            s->lastTexturePulseMs = nowMs;
            outCmd->anyActive = 1;
        }
    } else if (risingLeft) {
        float thumpAmp = shim_haptics_clamp01(shim_haptics_perceptual_boost(L, strength) * 1.05f);
        if (thumpAmp >= 0.05f) {
            outCmd->emitTransient = 1;
            outCmd->transientIntensity = thumpAmp;
            outCmd->transientSharpness = 0.35f;
            s->lastTexturePulseMs = nowMs;
            outCmd->anyActive = 1;
        }
    }

    s->prevLeftMotor = L;
    s->prevRightMotor = R;
    s->prevTriggerMotor = T;
}

static inline int shim_haptics_match_fingerprint(ShimHapticFingerprintRule *rules,
                                                 uint32_t count,
                                                 float left,
                                                 float right,
                                                 uint64_t nowMs) {
    if (!rules || count == 0u) return -1;
    if (count > SHIM_HAPTICS_MAX_FINGERPRINTS) count = SHIM_HAPTICS_MAX_FINGERPRINTS;
    for (uint32_t i = 0u; i < count; i++) {
        ShimHapticFingerprintRule *r = &rules[i];
        if (left + 1e-4f >= r->minLeft && left - 1e-4f <= r->maxLeft &&
            right + 1e-4f >= r->minRight && right - 1e-4f <= r->maxRight) {
            uint64_t cd = r->cooldownMs ? r->cooldownMs : 80ULL;
            if (r->lastFiredMs == 0ULL || (nowMs >= r->lastFiredMs + cd)) {
                r->lastFiredMs = nowMs;
                return (int)i;
            }
            return -1;
        }
    }
    return -1;
}

static inline void shim_audio_transient_reset(ShimAudioTransientGate *g) {
    if (!g) return;
    memset(g, 0, sizeof(*g));
    g->baselineRms = 0.015f;
}

static inline void shim_audio_transient_notify_button(ShimAudioTransientGate *g, uint64_t nowMs) {
    if (!g) return;
    g->lastButtonMs = nowMs;
}

static inline int shim_audio_transient_process(ShimAudioTransientGate *g,
                                               const float *leftPlane,
                                               const float *rightPlane,
                                               uint32_t numFrames,
                                               double sampleRate,
                                               uint64_t nowMs,
                                               float *outIntensity,
                                               float *outSharpness) {
    if (!g || !leftPlane || numFrames == 0u) return 0;
    double sr = (sampleRate > 1000.0) ? sampleRate : 48000.0;
    /* 1-pole lowpass around ~450 Hz for impact thump isolation */
    float lpAlpha = (float)(2.0 * 3.14159265 * 450.0 / (2.0 * 3.14159265 * 450.0 + sr));

    double sumSqAll = 0.0;
    double sumSqLp = 0.0;
    float peak = 0.0f;
    float lp = g->lpState;

    for (uint32_t i = 0u; i < numFrames; i++) {
        float l = leftPlane[i];
        float r = rightPlane ? rightPlane[i] : l;
        float m = 0.5f * (l + r);
        float am = fabsf(m);
        if (am > peak) peak = am;
        lp += lpAlpha * (m - lp);
        sumSqAll += (double)m * (double)m;
        sumSqLp += (double)lp * (double)lp;
    }
    g->lpState = lp;

    float blockRms = sqrtf((float)(sumSqAll / (double)numFrames));
    float lpRms = sqrtf((float)(sumSqLp / (double)numFrames));

    /* Moving ~500 ms RMS baseline so continuous loud BGM raises threshold automatically */
    float baseAlpha = (float)numFrames / (float)(0.50 * sr);
    if (baseAlpha > 0.25f) baseAlpha = 0.25f;
    if (baseAlpha < 0.002f) baseAlpha = 0.002f;
    float prevBase = g->baselineRms;
    g->baselineRms = prevBase + baseAlpha * (blockRms - prevBase);

    if (g->lastButtonMs == 0ULL || nowMs < g->lastButtonMs) return 0;
    uint64_t dtBtn = nowMs - g->lastButtonMs;
    if (dtBtn < 25ULL || dtBtn > 230ULL) return 0;
    if (g->lastFireMs != 0ULL && nowMs < g->lastFireMs + 95ULL) return 0;

    float thresh = prevBase * 2.15f;
    if (thresh < 0.03f) thresh = 0.03f;
    if (peak < 0.04f || blockRms < thresh) return 0;

    float snr = blockRms / (prevBase + 0.008f);
    float amp = shim_haptics_clamp01(0.28f + (snr - 2.0f) * 0.16f + peak * 0.28f);
    if (amp < 0.30f) amp = 0.30f;

    float lowRatio = lpRms / (blockRms + 1e-4f);
    float sharp = shim_haptics_clamp01(0.88f - lowRatio * 0.42f);
    if (sharp < 0.42f) sharp = 0.42f;
    if (sharp > 0.90f) sharp = 0.90f;

    g->lastFireMs = nowMs;
    g->pendingFireMs = nowMs;
    g->pendingIntensity = amp;
    g->pendingSharpness = sharp;
    g->hasPending = 1;

    if (outIntensity) *outIntensity = amp;
    if (outSharpness) *outSharpness = sharp;
    return 1;
}

#ifdef __cplusplus
}
#endif

#endif /* SHIM_HAPTICS_CORE_H */
