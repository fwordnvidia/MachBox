// Global MetalFX Spatial Upscaling + Optical-Flow 2x Frame Generation + VSync Pacing.
// Passthrough with near-zero overhead when MCUpscaleMode, MCFrameGenMode, and MCFrameCap are off.
// When enabled, uses a debt-free monotonic CPU limiter, single-owner serial Metal presenter,
// ProMotion 120Hz CADisplayLink anchor, and hardware presentDrawable:afterMinimumDuration: pacing.
#import <Foundation/Foundation.h>
#import <mach/mach_time.h>
#import <math.h>
#import <pthread.h>
#import <sched.h>
#import <stdatomic.h>
#import <stdint.h>
#import <string.h>
#import <sys/utsname.h>
#import <time.h>

#import "DevicePerfProfile.h"

#if !defined(SHIM_PACING_UNIT_TEST)
#import <TargetConditionals.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <Metal/Metal.h>
#if !TARGET_OS_SIMULATOR
#import <MetalFX/MetalFX.h>
#endif
#import <QuartzCore/CADisplayLink.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CATransaction.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include "../../container/include/runtime_control.h"

extern BOOL ShimBgGateIsBlocked(void);
extern BOOL ShimBgGateWait(const char *where, BOOL allowMainNilSkip);
#endif

// MARK: Shared Pure Pacing & Rolling Telemetry Helpers (unit-tested on host)

static mach_timebase_info_data_t ShimMachTimebase(void) {
    static mach_timebase_info_data_t tb;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&tb); });
    return tb;
}

static uint64_t ShimSecToMachTicks(double sec) {
    if (sec <= 0.0) return 0;
    mach_timebase_info_data_t tb = ShimMachTimebase();
    double ns = sec * 1e9;
    double ticks = ns * ((double)tb.denom / (double)tb.numer);
    return (uint64_t)llround(ticks);
}

__attribute__((unused)) static double ShimMachTicksToSec(uint64_t ticks) {
    if (ticks == 0) return 0.0;
    mach_timebase_info_data_t tb = ShimMachTimebase();
    return ((double)ticks * (double)tb.numer / (double)tb.denom) * 1e-9;
}

__attribute__((unused)) static double ShimOutputMinDuration(int cap, BOOL emitMid, double emaFrameDt, double maxHz) {
    double hz = (maxHz >= 30.0) ? maxHz : 60.0;
    double vsync = 1.0 / hz;
    if (cap > 0) {
        if (cap == 80 && !emitMid && hz >= 100.0) {
            return 2.5 / 240.0; /* ~10.417ms: snaps onto 3/240s = 80Hz LTPO ProMotion bin */
        }
        double targetOutHz = emitMid ? fmin((double)(cap * 2), hz) : fmin((double)cap, hz);
        int vsyncsPerOut = (int)llround(hz / fmax(targetOutHz, 1.0));
        if (vsyncsPerOut < 1) vsyncsPerOut = 1;
        return ((double)vsyncsPerOut - 0.5) * vsync;
    }
    if (emitMid) {
        double halfDt = emaFrameDt * 0.5;
        if (halfDt < vsync) halfDt = vsync;
        if (halfDt > 0.05) halfDt = 0.05;
        double d = halfDt - 0.45 * vsync;
        double minD = 0.45 * vsync;
        return (d > minD) ? d : minD;
    }
    return 0.0;
}

// Debt-free monotonic frame limiter (MangoHud / Special K pattern):
// absorbs <= 1/6 frame of jitter without accumulating multi-frame catch-up debt.
__attribute__((unused)) static uint64_t ShimComputeCapTargetTicks(uint64_t *ioNextFrameMach,
                                          uint64_t nowTicks,
                                          int cap,
                                          double maxHz) {
    if (cap <= 0 || !ioNextFrameMach) return nowTicks;
    double hz = (maxHz >= 30.0) ? maxHz : 60.0;
    double vsync = 1.0 / hz;
    double interval;
    if (cap == 80 && hz >= 100.0) {
        interval = 1.0 / 80.0;
    } else {
        int capDiv = (int)llround(hz / (double)cap);
        if (capDiv < 1) capDiv = 1;
        interval = (double)capDiv * vsync;
    }
    uint64_t intervalTicks = ShimSecToMachTicks(interval);
    uint64_t maxSlackTicks = intervalTicks / 6;
    uint64_t next = *ioNextFrameMach;
    if (next == 0 || nowTicks > next + maxSlackTicks) {
        next = nowTicks;
    }
    uint64_t targetTicks = next;
    *ioNextFrameMach = targetTicks + intervalTicks;
    return targetTicks;
}

enum { kShimTsRingCap = 256 };

typedef struct {
    double ts[kShimTsRingCap];
    int head;
    int count;
} ShimTsRing;

__attribute__((unused)) static void ShimTsRingPush(ShimTsRing *r, double t) {
    if (!r || t <= 0.0) return;
    r->ts[r->head] = t;
    r->head = (r->head + 1) % kShimTsRingCap;
    if (r->count < kShimTsRingCap) r->count++;
}

__attribute__((unused)) static double ShimTsRingFPS(const ShimTsRing *r, double now, double windowSec, int *outCount, double *outP95Ms) {
    if (!r || r->count < 2) {
        if (outCount) *outCount = r ? r->count : 0;
        if (outP95Ms) *outP95Ms = 0.0;
        return 0.0;
    }
    double cutoff = now - windowSec;
    double first = 0.0, last = 0.0, prev = 0.0;
    int n = 0, dn = 0;
    double deltas[kShimTsRingCap];
    for (int i = 0; i < r->count; i++) {
        int idx = (r->head - r->count + i + kShimTsRingCap) % kShimTsRingCap;
        double t = r->ts[idx];
        if (t >= cutoff) {
            if (n == 0) first = t;
            else if (t > prev) deltas[dn++] = (t - prev) * 1000.0;
            last = t;
            prev = t;
            n++;
        }
    }
    if (outCount) *outCount = n;
    if (outP95Ms) {
        if (dn > 0) {
            for (int i = 1; i < dn; i++) {
                double v = deltas[i];
                int j = i - 1;
                while (j >= 0 && deltas[j] > v) { deltas[j + 1] = deltas[j]; j--; }
                deltas[j + 1] = v;
            }
            int p95Idx = (int)((dn - 1) * 0.95);
            *outP95Ms = deltas[p95Idx];
        } else {
            *outP95Ms = 0.0;
        }
    }
    if (n < 2) return 0.0;
    double span = last - first;
    if (now - last > 0.5) span = now - first;
    return (span > 0.05) ? ((double)(n - 1) / span) : 0.0;
}

__attribute__((unused)) static double ShimTsRingJitterMs(const ShimTsRing *r, double now, double windowSec) {
    if (!r || r->count < 3) return 0.0;
    double cutoff = now - windowSec;
    double prev = 0.0, sum = 0.0;
    int n = 0, dn = 0;
    double deltas[kShimTsRingCap];
    for (int i = 0; i < r->count; i++) {
        int idx = (r->head - r->count + i + kShimTsRingCap) % kShimTsRingCap;
        double t = r->ts[idx];
        if (t >= cutoff) {
            if (n > 0 && t > prev) {
                double dMs = (t - prev) * 1000.0;
                deltas[dn++] = dMs;
                sum += dMs;
            }
            prev = t;
            n++;
        }
    }
    if (dn < 2) return 0.0;
    double mean = sum / (double)dn;
    double sqSum = 0.0;
    for (int i = 0; i < dn; i++) {
        double diff = deltas[i] - mean;
        sqSum += diff * diff;
    }
    return sqrt(sqSum / (double)dn);
}

// MARK: Shared Pure Auto HDR Math & Device Profile Helpers (unit-tested on host)

enum {
    ShimAutoHDROff = 0,
    ShimAutoHDRSoft = 1,
    ShimAutoHDRNHDR = 1,
    ShimAutoHDRStandard = 2,
    ShimAutoHDRPumbo = 2,
    ShimAutoHDRVivid = 3,
    ShimAutoHDRBT2446A = 3,
};

enum {
    ShimAutoHDRAlgoNHDR = 0,
    ShimAutoHDRAlgoPumbo = 1,
    ShimAutoHDRAlgoBT2446A = 2,
};

enum {
    ShimAutoHDRStateOff = 0,
    ShimAutoHDRStateActive = 1,
    ShimAutoHDRStateNativeBypass = 2,
    ShimAutoHDRStateSDRBypass = 3,
};

enum {
    ShimPanelUnknown = 0,
    ShimPanelLCD = 1,
    ShimPanelMiniLEDXDR = 2,
    ShimPanelOLEDXDR = 3,
    ShimPanelExternalHDR = 4,
    ShimPanelLCDSoftEDR = 5,
};

enum {
    ShimSharpnessOff = 0,
    ShimSharpnessMedium = 1,
    ShimSharpnessHigh = 2,
};

enum {
    ShimDebandOff = 0,
    ShimDebandLow = 1,
    ShimDebandMedium = 2,
};

typedef struct {
    int engaged;
    int algo;
    float k1;
    float k2;
    float k3;
    float p;
    float headroom;
    float shoulder;
    float satBoost;
} ShimAutoHDRParams;

__attribute__((unused)) static int ShimDetectPanelProfile(const char *hwMachine, BOOL isExternal, double potentialEDR) {
    if (isExternal && potentialEDR > 1.05) return ShimPanelExternalHDR;
    if (potentialEDR <= 1.05) return ShimPanelLCD;
    if (hwMachine) {
        if (strncmp(hwMachine, "iPad13,8", 8) == 0 ||
            strncmp(hwMachine, "iPad13,9", 8) == 0 ||
            strncmp(hwMachine, "iPad13,10", 9) == 0 ||
            strncmp(hwMachine, "iPad13,11", 9) == 0 ||
            strncmp(hwMachine, "iPad14,5", 8) == 0 ||
            strncmp(hwMachine, "iPad14,6", 8) == 0) {
            return ShimPanelMiniLEDXDR;
        }
        if (strncmp(hwMachine, "iPad16,", 7) == 0 ||
            strncmp(hwMachine, "iPhone", 6) == 0) {
            return ShimPanelOLEDXDR;
        }
        if (strncmp(hwMachine, "iPad14,3", 8) == 0 ||
            strncmp(hwMachine, "iPad14,4", 8) == 0 ||
            strncmp(hwMachine, "iPad13,4", 8) == 0 ||
            strncmp(hwMachine, "iPad13,5", 8) == 0 ||
            strncmp(hwMachine, "iPad13,6", 8) == 0 ||
            strncmp(hwMachine, "iPad13,7", 8) == 0 ||
            strncmp(hwMachine, "iPad13,16", 9) == 0 ||
            strncmp(hwMachine, "iPad13,17", 9) == 0 ||
            strncmp(hwMachine, "iPad14,8", 8) == 0 ||
            strncmp(hwMachine, "iPad14,9", 8) == 0 ||
            strncmp(hwMachine, "iPad14,10", 9) == 0 ||
            strncmp(hwMachine, "iPad14,11", 9) == 0 ||
            strncmp(hwMachine, "iPad8,", 6) == 0) {
            return ShimPanelLCDSoftEDR;
        }
    }
    return ShimPanelUnknown;
}

__attribute__((unused)) static int ShimRecommendAutoHDRForPanel(int panelProfile, double potentialEDR) {
    if (panelProfile == ShimPanelLCD || potentialEDR <= 1.15) return ShimAutoHDROff;
    if (panelProfile == ShimPanelOLEDXDR || panelProfile == ShimPanelExternalHDR) return ShimAutoHDRNHDR;
    if (panelProfile == ShimPanelMiniLEDXDR) return ShimAutoHDRPumbo;
    return ShimAutoHDRBT2446A; // ShimPanelLCDSoftEDR / ShimPanelUnknown
}

__attribute__((unused)) static ShimAutoHDRParams ShimComputeAutoHDRParams(int mode,
                                                  int panelProfile,
                                                  double potentialEDR,
                                                  double currentEDR) {
    ShimAutoHDRParams out = {0, ShimAutoHDRAlgoNHDR, 1.0f, 0.0f, 0.0f, 1.0f, 1.0f, 0.0f, 0.0f};
    if (mode <= ShimAutoHDROff || mode > ShimAutoHDRBT2446A) return out;
    if (potentialEDR <= 1.05 || currentEDR <= 1.15 || panelProfile == ShimPanelLCD) return out;

    int algo = ShimAutoHDRAlgoNHDR;
    double presetCap = 2.50;
    float shoulder = 0.0f;
    float satBoost = 0.0f;

    if (mode == ShimAutoHDRNHDR) {
        algo = ShimAutoHDRAlgoNHDR;
        if (panelProfile == ShimPanelOLEDXDR) presetCap = 4.1516;
        else if (panelProfile == ShimPanelExternalHDR) presetCap = 3.60;
        else if (panelProfile == ShimPanelMiniLEDXDR) { presetCap = 3.40; shoulder = 0.12f; }
        else presetCap = 2.50;
    } else if (mode == ShimAutoHDRPumbo) {
        algo = ShimAutoHDRAlgoPumbo;
        satBoost = 0.08f;
        if (panelProfile == ShimPanelOLEDXDR) presetCap = 4.00;
        else if (panelProfile == ShimPanelExternalHDR) presetCap = 3.60;
        else if (panelProfile == ShimPanelMiniLEDXDR) presetCap = 3.40;
        else presetCap = 2.50;
    } else {
        algo = ShimAutoHDRAlgoBT2446A;
        satBoost = 0.14f;
        if (panelProfile == ShimPanelOLEDXDR) presetCap = 4.20;
        else if (panelProfile == ShimPanelExternalHDR) presetCap = 3.80;
        else if (panelProfile == ShimPanelMiniLEDXDR) presetCap = 3.60;
        else presetCap = 2.50;
    }

    double H = fmin(presetCap, fmax(1.0, currentEDR));
    if (H <= 1.15) return out;

    float k1 = 0.9339f, k2 = 0.1208f, pExp = 1.8364f;
    float k3 = (float)(((double)k1 + (double)k2) / H - 1.0);
    if (k3 < -0.95f) k3 = -0.95f;

    out.engaged = 1;
    out.algo = algo;
    out.k1 = k1;
    out.k2 = k2;
    out.k3 = k3;
    out.p = pExp;
    out.headroom = (float)H;
    out.shoulder = shoulder;
    out.satBoost = satBoost;
    return out;
}

__attribute__((unused)) static double ShimEffectiveEDRHeadroomForEval(int panelProfile,
                                                                      double potentialEDR,
                                                                      double currentEDR,
                                                                      int usingPQ10Bit) {
    if (panelProfile == ShimPanelLCD || potentialEDR <= 1.05) {
        return currentEDR;
    }
    if (usingPQ10Bit && potentialEDR >= 2.0 &&
        (panelProfile == ShimPanelOLEDXDR ||
         panelProfile == ShimPanelMiniLEDXDR ||
         panelProfile == ShimPanelExternalHDR)) {
        double floorH = fmin(potentialEDR, 2.8);
        return fmax(currentEDR, floorH);
    }
    return currentEDR;
}

typedef struct {
    unsigned inW;
    unsigned inH;
} ShimInputSizeResult;

__attribute__((unused)) static ShimInputSizeResult ShimComputeEnhancerInputSize(
    double gameW, double gameH,
    double nativeW, double nativeH,
    double curRawW, double curRawH,
    double scale,
    int upOrFg,
    int tempPassthrough) {
    unsigned inW = 0, inH = 0;
    if (!tempPassthrough && gameW >= 64.0 && gameH >= 64.0) {
        inW = (unsigned)llround(gameW);
        inH = (unsigned)llround(gameH);
    } else if (upOrFg && !tempPassthrough) {
        double sc = (scale >= 0.25 && scale <= 1.0) ? scale : 1.0;
        inW = (unsigned)(llround(nativeW * sc) & ~1LL);
        inH = (unsigned)(llround(nativeH * sc) & ~1LL);
    } else {
        inW = (curRawW >= 64.0) ? (unsigned)llround(curRawW) : (unsigned)llround(nativeW);
        inH = (curRawH >= 64.0) ? (unsigned)llround(curRawH) : (unsigned)llround(nativeH);
    }
    if (inW < 64u) inW = 64u;
    if (inH < 64u) inH = 64u;
    if (inW > 8192u) inW = 8192u;
    if (inH > 8192u) inH = 8192u;
    ShimInputSizeResult r = {inW, inH};
    return r;
}

__attribute__((unused)) static float ShimAutoHDREvalGain(float yLin, const ShimAutoHDRParams *p) {
    if (!p || !p->engaged) return 1.0f;
    if (yLin <= 1e-6f) return 0.0f;
    float y = (yLin < 0.0f) ? 0.0f : (yLin > 1.0f ? 1.0f : yLin);
    float gain = 1.0f;
    if (p->algo == ShimAutoHDRAlgoPumbo) {
        float yp = powf(y, 0.72f);
        float u = (yp - 0.04f) / 0.96f;
        if (u < 0.0f) u = 0.0f;
        if (u > 1.0f) u = 1.0f;
        float t = u * u * (3.0f - 2.0f * u);
        gain = 1.0f + (p->headroom - 1.0f) * powf(t, 1.45f);
    } else if (p->algo == ShimAutoHDRAlgoBT2446A) {
        float yp = powf(y, 1.0f / 2.4f);
        float u = (y - 0.015f) / 0.125f;
        if (u < 0.0f) u = 0.0f;
        if (u > 1.0f) u = 1.0f;
        float bf = u * u * (3.0f - 2.0f * u);
        float logScale = logf(1.0f + (p->headroom - 1.0f) * yp) / fmaxf(1e-4f, logf(p->headroom));
        gain = 1.0f + (p->headroom - 1.0f) * bf * powf(fmaxf(0.0f, logScale), 1.25f);
    } else {
        float xp = powf(y, p->p);
        float denom = 1.0f + p->k3 * xp;
        if (denom < 0.05f) denom = 0.05f;
        gain = (p->k1 + p->k2 * xp) / denom;
        if (p->shoulder > 0.0f && y > 0.88f) {
            float t = (y - 0.88f) / 0.12f;
            float s = t * t * (3.0f - 2.0f * t);
            gain *= (1.0f - p->shoulder * 0.25f * s);
        }
    }
    float maxGain = p->headroom / fmaxf(y, 1e-4f);
    return (gain > maxGain) ? maxGain : gain;
}

enum {
    ShimUpscaleOff = 0,
    ShimUpscaleQuality = 1,     // 75%
    ShimUpscaleBalanced = 2,    // 67%
    ShimUpscalePerformance = 3, // 50%
    ShimUpscaleAuto = 4,        // Adaptive to target display
};

enum {
    ShimFrameGenOff = 0,
    ShimFrameGenAuto2x = 1,
    ShimFrameGenForce2x = 2,
};

typedef struct {
    int upscaleMode;
    double scale;
    unsigned renderW;
    unsigned renderH;
    int frameGenMode;
} ShimDisplayRecommendation;

__attribute__((unused)) static ShimDisplayRecommendation ShimRecommendForDisplay(unsigned pxW, unsigned pxH, double hz) {
    unsigned longW = (pxW >= pxH) ? pxW : pxH;
    unsigned shortH = (pxW >= pxH) ? pxH : pxW;
    uint64_t pixels = (uint64_t)longW * (uint64_t)shortH;
    ShimDisplayRecommendation rec = {0};
    if (longW >= 3200 || pixels >= 6000000ULL) {
        rec.upscaleMode = ShimUpscalePerformance;
        rec.scale = 0.50;
    } else if (pixels >= 4500000ULL) {
        rec.upscaleMode = ShimUpscaleBalanced;
        rec.scale = 0.67;
    } else if (longW >= 2300 || pixels >= 2700000ULL) {
        rec.upscaleMode = ShimUpscaleQuality;
        rec.scale = 0.75;
    } else {
        rec.upscaleMode = ShimUpscaleOff;
        rec.scale = 1.0;
    }
    unsigned rw = (unsigned)(((double)longW * rec.scale) + 0.5);
    unsigned rh = (unsigned)(((double)shortH * rec.scale) + 0.5);
    rec.renderW = (rw + 1u) & ~1u;
    rec.renderH = (rh + 1u) & ~1u;
    rec.frameGenMode = (hz >= 100.0) ? ShimFrameGenAuto2x : ShimFrameGenOff;
    return rec;
}

static const char *const kEnhancerMSLSource =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"constexpr sampler kLinClamp(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"\n"
"struct AutoHDRUniforms {\n"
"    float k1;\n"
"    float k2;\n"
"    float k3;\n"
"    float p;\n"
"    float headroom;\n"
"    float shoulder;\n"
"    uint inputIsLinear;\n"
"    uint engaged;\n"
"    uint algo;\n"
"    float satBoost;\n"
"    uint debandMode;\n"
"    uint outputPQ;\n"
"};\n"
"\n"
"struct RCASUniforms {\n"
"    float sharpness;\n"
"    uint isHDR;\n"
"};\n"
"\n"
"static inline float enh_srgb_to_linear_ch(float c) {\n"
"    c = clamp(c, 0.0f, 1.0f);\n"
"    return (c <= 0.04045f) ? (c / 12.92f) : pow((c + 0.055f) / 1.055f, 2.4f);\n"
"}\n"
"\n"
"static inline float3 enh_srgb_to_linear(float3 c) {\n"
"    return float3(enh_srgb_to_linear_ch(c.r),\n"
"                  enh_srgb_to_linear_ch(c.g),\n"
"                  enh_srgb_to_linear_ch(c.b));\n"
"}\n"
"\n"
"static inline float enh_linear_to_srgb_ch(float c) {\n"
"    c = clamp(c, 0.0f, 1.0f);\n"
"    return (c <= 0.0031308f) ? (c * 12.92f) : (1.055f * pow(c, 1.0f / 2.4f) - 0.055f);\n"
"}\n"
"\n"
"static inline float3 enh_linear_to_srgb(float3 c) {\n"
"    return float3(enh_linear_to_srgb_ch(c.r),\n"
"                  enh_linear_to_srgb_ch(c.g),\n"
"                  enh_linear_to_srgb_ch(c.b));\n"
"}\n"
"\n"
"static inline float enh_ign(float2 p) {\n"
"    return fract(52.9829189f * fract(dot(p, float2(0.06711056f, 0.00583715f))));\n"
"}\n"
"\n"
"static inline float3 enh_sample_percep(texture2d<half, access::sample> tex, float2 uv, uint inputIsLinear) {\n"
"    float3 c = float3(tex.sample(kLinClamp, clamp(uv, 0.0f, 1.0f)).rgb);\n"
"    return (inputIsLinear != 0u) ? sqrt(clamp(c, 0.0f, 1.0f)) : clamp(c, 0.0f, 1.0f);\n"
"}\n"
"\n"
"static inline float3 enh_deband_perceptual(\n"
"    texture2d<half, access::sample> tex,\n"
"    float2 uv,\n"
"    uint2 gid,\n"
"    float3 origPercep,\n"
"    uint debandMode,\n"
"    uint inputIsLinear) {\n"
"    float blackKeep = smoothstep(0.0f, 1.5f / 255.0f, max(origPercep.r, max(origPercep.g, origPercep.b)));\n"
"    if (blackKeep <= 1e-4f) return origPercep;\n"
"    float2 invTex = 1.0f / float2(max(1u, tex.get_width()), max(1u, tex.get_height()));\n"
"    uint nIter = (debandMode >= 2u) ? 2u : 1u;\n"
"    float thresh = (debandMode >= 2u) ? 0.032f : 0.018f;\n"
"    float ditherAmp = (debandMode >= 2u) ? (0.65f / 255.0f) : (0.45f / 255.0f);\n"
"    float3 cur = origPercep;\n"
"    for (uint it = 0u; it < nIter; it++) {\n"
"        float rPx = (debandMode >= 2u) ? ((it == 0u) ? 10.0f : 18.0f) : 12.0f;\n"
"        float h1 = enh_ign(float2(gid) + float2(float(it) * 17.0f, float(it) * 31.0f));\n"
"        float h2 = enh_ign(float2(gid.yx) + float2(float(it) * 29.0f + 5.0f, 13.0f));\n"
"        float ang = h1 * 6.2831853f;\n"
"        float dist = (0.35f + 0.65f * h2) * rPx;\n"
"        float2 pxDir = float2(cos(ang), sin(ang)) * dist;\n"
"        float2 d1 = pxDir * invTex;\n"
"        float2 d2 = float2(-pxDir.y, pxDir.x) * invTex;\n"
"        float3 s0 = enh_sample_percep(tex, uv + d1, inputIsLinear);\n"
"        float3 s1 = enh_sample_percep(tex, uv - d1, inputIsLinear);\n"
"        float3 s2 = enh_sample_percep(tex, uv + d2, inputIsLinear);\n"
"        float3 s3 = enh_sample_percep(tex, uv - d2, inputIsLinear);\n"
"        float3 avg = 0.25f * (s0 + s1 + s2 + s3);\n"
"        float3 dAvg = abs(cur - avg);\n"
"        float3 dMax = max(max(abs(cur - s0), abs(cur - s1)), max(abs(cur - s2), abs(cur - s3)));\n"
"        float3 midDiff = 0.5f * max(abs(s0 + s1 - 2.0f * avg), abs(s2 + s3 - 2.0f * avg));\n"
"        float diffScore = max(max(dAvg.r, max(dAvg.g, dAvg.b)),\n"
"                              max(max(dMax.r, max(dMax.g, dMax.b)) * 0.65f,\n"
"                                  max(midDiff.r, max(midDiff.g, midDiff.b)) * 0.80f));\n"
"        float w = (1.0f - smoothstep(thresh * 0.65f, thresh * 1.15f, diffScore)) * blackKeep;\n"
"        cur = mix(cur, avg, w);\n"
"    }\n"
"    float n = enh_ign(float2(gid) + float2(7.0f, 19.0f));\n"
"    cur = clamp(cur + (n - 0.5f) * ditherAmp * blackKeep, 0.0f, 1.0f);\n"
"    return cur;\n"
"}\n"
"\n"
"static inline float3 enh_apply_autohdr(float3 rgb, constant AutoHDRUniforms &u) {\n"
"    float y = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));\n"
"    if (y <= 1e-6f) return float3(0.0f);\n"
"    float yc = clamp(y, 0.0f, 1.0f);\n"
"    float gain = 1.0f;\n"
"    if (u.algo == 1u) {\n"
"        float yp = pow(yc, 0.72f);\n"
"        float s = clamp((yp - 0.04f) / 0.96f, 0.0f, 1.0f);\n"
"        float t = s * s * (3.0f - 2.0f * s);\n"
"        gain = 1.0f + (u.headroom - 1.0f) * pow(t, 1.45f);\n"
"    } else if (u.algo == 2u) {\n"
"        float yp = pow(yc, 1.0f / 2.4f);\n"
"        float s = clamp((yc - 0.015f) / 0.125f, 0.0f, 1.0f);\n"
"        float bf = s * s * (3.0f - 2.0f * s);\n"
"        float logScale = log(1.0f + (u.headroom - 1.0f) * yp) / max(1e-4f, log(u.headroom));\n"
"        gain = 1.0f + (u.headroom - 1.0f) * bf * pow(max(0.0f, logScale), 1.25f);\n"
"    } else {\n"
"        float xp = pow(yc, u.p);\n"
"        float denom = max(0.05f, 1.0f + u.k3 * xp);\n"
"        gain = (u.k1 + u.k2 * xp) / denom;\n"
"        if (u.shoulder > 0.0f && yc > 0.88f) {\n"
"            float t = (yc - 0.88f) / 0.12f;\n"
"            float s = t * t * (3.0f - 2.0f * t);\n"
"            gain *= (1.0f - u.shoulder * 0.25f * s);\n"
"        }\n"
"    }\n"
"    gain = min(gain, u.headroom / max(yc, 1e-4f));\n"
"    float3 outRGB = rgb * gain;\n"
"    if (u.satBoost > 0.0f) {\n"
"        float lOut = y * gain;\n"
"        float satW = smoothstep(0.05f, 0.45f, yc) * (1.0f - 0.6f * smoothstep(0.75f, 1.0f, yc));\n"
"        outRGB = mix(float3(lOut), outRGB, 1.0f + u.satBoost * satW);\n"
"    }\n"
"    return clamp(outRGB, float3(0.0f), float3(u.headroom));\n"
"}\n"
"\n"
"static inline float3 enh_linear709_to_pq2020(float3 lin709) {\n"
"    float3 lin = max(lin709, float3(0.0f));\n"
"    float3 lin2020 = float3(\n"
"        dot(lin, float3(0.6274040f, 0.3292820f, 0.0433136f)),\n"
"        dot(lin, float3(0.0690970f, 0.9195400f, 0.0113612f)),\n"
"        dot(lin, float3(0.0163916f, 0.0880132f, 0.8955950f))\n"
"    );\n"
"    float3 y = clamp(lin2020 * (203.0f / 10000.0f), 0.0f, 1.0f);\n"
"    const float m1 = 2610.0f / 16384.0f;\n"
"    const float m2 = 2523.0f / 32.0f;\n"
"    const float c1 = 3424.0f / 4096.0f;\n"
"    const float c2 = 2413.0f / 128.0f;\n"
"    const float c3 = 2392.0f / 128.0f;\n"
"    float3 ym1 = pow(max(y, 1e-7f), m1);\n"
"    float3 pq = pow((c1 + c2 * ym1) / (1.0f + c3 * ym1), m2);\n"
"    return select(float3(0.0f), pq, y > 1e-7f);\n"
"}\n"
"\n"
"kernel void enh_autohdr_present(\n"
"    texture2d<half, access::sample> inTex [[texture(0)]],\n"
"    texture2d<half, access::write> outTex [[texture(1)]],\n"
"    constant AutoHDRUniforms &u [[buffer(0)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    uint ow = outTex.get_width(), oh = outTex.get_height();\n"
"    if (gid.x >= ow || gid.y >= oh) return;\n"
"    float2 uv = (float2(gid) + 0.5f) / float2(ow, oh);\n"
"    float3 rgb = float3(inTex.sample(kLinClamp, uv).rgb);\n"
"    rgb = select(float3(0.0f), rgb, isfinite(rgb));\n"
"    if (u.debandMode != 0u && u.engaged != 0u) {\n"
"        float3 percep = (u.inputIsLinear != 0u) ? enh_linear_to_srgb(rgb) : clamp(rgb, 0.0f, 1.0f);\n"
"        percep = enh_deband_perceptual(inTex, uv, gid, percep, u.debandMode, u.inputIsLinear);\n"
"        rgb = enh_srgb_to_linear(percep);\n"
"    } else if (u.inputIsLinear == 0u) {\n"
"        rgb = enh_srgb_to_linear(rgb);\n"
"    }\n"
"    if (u.engaged == 0) {\n"
"        float3 outLin = max(rgb, float3(0.0f));\n"
"        float3 outC = (u.outputPQ == 1u) ? enh_linear709_to_pq2020(outLin) : ((u.outputPQ == 2u) ? enh_linear_to_srgb(outLin) : outLin);\n"
"        outTex.write(half4(half3(outC), 1.0h), gid);\n"
"        return;\n"
"    }\n"
"    float3 hdrLin = enh_apply_autohdr(rgb, u);\n"
"    float3 outC = (u.outputPQ == 1u) ? enh_linear709_to_pq2020(hdrLin) : ((u.outputPQ == 2u) ? enh_linear_to_srgb(hdrLin) : hdrLin);\n"
"    outTex.write(half4(half3(outC), 1.0h), gid);\n"
"}\n"
"\n"
"kernel void enh_autohdr_mirror_fit(\n"
"    texture2d<half, access::sample> inTex [[texture(0)]],\n"
"    texture2d<half, access::write> outTex [[texture(1)]],\n"
"    constant AutoHDRUniforms &u [[buffer(0)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    uint ow = outTex.get_width(), oh = outTex.get_height();\n"
"    if (gid.x >= ow || gid.y >= oh) return;\n"
"    float inAsp = float(inTex.get_width()) / max(1.0f, float(inTex.get_height()));\n"
"    float outAsp = float(ow) / max(1.0f, float(oh));\n"
"    float fitW = 1.0f, fitH = 1.0f;\n"
"    if (outAsp > inAsp) {\n"
"        fitW = inAsp / outAsp;\n"
"    } else {\n"
"        fitH = outAsp / inAsp;\n"
"    }\n"
"    float2 norm = (float2(gid) + 0.5f) / float2(ow, oh);\n"
"    float2 uv = (norm - 0.5f) / float2(fitW, fitH) + 0.5f;\n"
"    if (uv.x < 0.0f || uv.x > 1.0f || uv.y < 0.0f || uv.y > 1.0f) {\n"
"        outTex.write(half4(0.0h, 0.0h, 0.0h, 1.0h), gid);\n"
"        return;\n"
"    }\n"
"    float3 rgb = float3(inTex.sample(kLinClamp, uv).rgb);\n"
"    rgb = select(float3(0.0f), rgb, isfinite(rgb));\n"
"    if (inTex.get_width() != ow || inTex.get_height() != oh) {\n"
"        float2 px = 1.0f / float2(inTex.get_width(), inTex.get_height());\n"
"        float3 n = float3(inTex.sample(kLinClamp, clamp(uv + float2(0.0f, -px.y), 0.0f, 1.0f)).rgb);\n"
"        float3 s = float3(inTex.sample(kLinClamp, clamp(uv + float2(0.0f,  px.y), 0.0f, 1.0f)).rgb);\n"
"        float3 e = float3(inTex.sample(kLinClamp, clamp(uv + float2( px.x, 0.0f), 0.0f, 1.0f)).rgb);\n"
"        float3 w = float3(inTex.sample(kLinClamp, clamp(uv + float2(-px.x, 0.0f), 0.0f, 1.0f)).rgb);\n"
"        n = select(float3(0.0f), n, isfinite(n));\n"
"        s = select(float3(0.0f), s, isfinite(s));\n"
"        e = select(float3(0.0f), e, isfinite(e));\n"
"        w = select(float3(0.0f), w, isfinite(w));\n"
"        float3 blur = (n + s + e + w) * 0.25f;\n"
"        rgb = max(rgb + (rgb - blur) * 0.22f, float3(0.0f));\n"
"    }\n"
"    if (u.debandMode != 0u && u.engaged != 0u) {\n"
"        float3 percep = (u.inputIsLinear != 0u) ? enh_linear_to_srgb(rgb) : clamp(rgb, 0.0f, 1.0f);\n"
"        percep = enh_deband_perceptual(inTex, uv, gid, percep, u.debandMode, u.inputIsLinear);\n"
"        rgb = enh_srgb_to_linear(percep);\n"
"    } else if (u.inputIsLinear == 0u) {\n"
"        rgb = enh_srgb_to_linear(rgb);\n"
"    }\n"
"    if (u.engaged == 0) {\n"
"        float3 outLin = max(rgb, float3(0.0f));\n"
"        float3 outC = (u.outputPQ == 1u) ? enh_linear709_to_pq2020(outLin) : ((u.outputPQ == 2u) ? enh_linear_to_srgb(outLin) : outLin);\n"
"        outTex.write(half4(half3(outC), 1.0h), gid);\n"
"        return;\n"
"    }\n"
"    float3 hdrLin = enh_apply_autohdr(rgb, u);\n"
"    float3 outC = (u.outputPQ == 1u) ? enh_linear709_to_pq2020(hdrLin) : ((u.outputPQ == 2u) ? enh_linear_to_srgb(hdrLin) : hdrLin);\n"
"    outTex.write(half4(half3(outC), 1.0h), gid);\n"
"}\n"
"\n"
"kernel void enh_rcas_sharpen(\n"
"    texture2d<half, access::read> inTex [[texture(0)]],\n"
"    texture2d<half, access::write> outTex [[texture(1)]],\n"
"    constant RCASUniforms &u [[buffer(0)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = outTex.get_width(), h = outTex.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    int maxX = int(inTex.get_width()) - 1;\n"
"    int maxY = int(inTex.get_height()) - 1;\n"
"    int2 p = int2(gid);\n"
"    half4 c4 = inTex.read(uint2(clamp(p, int2(0), int2(maxX, maxY))));\n"
"    float3 c = float3(c4.rgb);\n"
"    c = select(float3(0.0f), c, isfinite(c));\n"
"    float ca = isfinite(float(c4.a)) ? float(c4.a) : 1.0f;\n"
"    c4 = half4(half3(c), half(ca));\n"
"    if (u.sharpness <= 1e-4f) {\n"
"        outTex.write(c4, gid);\n"
"        return;\n"
"    }\n"
"    float3 n   = float3(inTex.read(uint2(clamp(p + int2( 0, -1), int2(0), int2(maxX, maxY)))).rgb);\n"
"    float3 s   = float3(inTex.read(uint2(clamp(p + int2( 0,  1), int2(0), int2(maxX, maxY)))).rgb);\n"
"    float3 e   = float3(inTex.read(uint2(clamp(p + int2( 1,  0), int2(0), int2(maxX, maxY)))).rgb);\n"
"    float3 wpx = float3(inTex.read(uint2(clamp(p + int2(-1,  0), int2(0), int2(maxX, maxY)))).rgb);\n"
"    n   = select(c, n,   isfinite(n));\n"
"    s   = select(c, s,   isfinite(s));\n"
"    e   = select(c, e,   isfinite(e));\n"
"    wpx = select(c, wpx, isfinite(wpx));\n"
"    const float3 lumaW = float3(0.2126f, 0.7152f, 0.0722f);\n"
"    float cL = dot(c, lumaW), nL = dot(n, lumaW), sL = dot(s, lumaW), eL = dot(e, lumaW), wL = dot(wpx, lumaW);\n"
"    float minL = min(min(nL, sL), min(eL, min(wL, cL)));\n"
"    float maxL = max(max(nL, sL), max(eL, max(wL, cL)));\n"
"    float lRange = maxL - minL;\n"
"    float edgeGate = smoothstep(0.030f, 0.115f, lRange);\n"
"    if (edgeGate <= 1e-4f) {\n"
"        outTex.write(c4, gid);\n"
"        return;\n"
"    }\n"
"    float nz = clamp(abs(0.25f * (nL + sL + eL + wL) - cL) / max(lRange, 1e-4f), 0.0f, 1.0f);\n"
"    float denoise = 1.0f - 0.55f * nz;\n"
"    float3 min4 = min(min(n, s), min(e, wpx));\n"
"    float3 max4 = max(max(n, s), max(e, wpx));\n"
"    float3 mn = min(min4, c);\n"
"    float3 mx = max(max4, c);\n"
"    float3 topVal = (u.isHDR != 0) ? max(mx, float3(1.0f)) : float3(1.0f);\n"
"    mn = clamp(mn, float3(0.0f), topVal);\n"
"    mx = clamp(mx, float3(0.0f), topVal);\n"
"    min4 = clamp(min4, float3(0.0f), topVal);\n"
"    max4 = clamp(max4, float3(0.0f), topVal);\n"
"    float3 lobeMin = -mn / max(4.0f * max4, float3(1e-5f));\n"
"    float3 lobeMax = -(topVal - mx) / max(4.0f * max(topVal - min4, float3(1e-5f)), float3(1e-5f));\n"
"    float3 lobe3 = max(lobeMin, lobeMax);\n"
"    float rawLobe = clamp(max(lobe3.r, max(lobe3.g, lobe3.b)), -0.1875f, 0.0f);\n"
"    float lobe = rawLobe * clamp(u.sharpness, 0.0f, 1.0f) * edgeGate * denoise;\n"
"    float3 res = (lobe * (n + s + e + wpx) + c) / (4.0f * lobe + 1.0f);\n"
"    res = (u.isHDR != 0) ? max(res, float3(0.0f)) : clamp(res, float3(0.0f), float3(1.0f));\n"
"    outTex.write(half4(half3(res), c4.a), gid);\n"
"}\n"
"\n"
"kernel void enh_upscale_fallback(\n"
"    texture2d<half, access::sample> inTex [[texture(0)]],\n"
"    texture2d<half, access::write> outTex [[texture(1)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    uint ow = outTex.get_width(), oh = outTex.get_height();\n"
"    if (gid.x >= ow || gid.y >= oh) return;\n"
"    float2 uv = (float2(gid) + 0.5f) / float2(ow, oh);\n"
"    float2 px = 1.0f / float2(inTex.get_width(), inTex.get_height());\n"
"    half4 c = inTex.sample(kLinClamp, uv);\n"
"    half4 n = inTex.sample(kLinClamp, uv + float2(0.0f, -px.y));\n"
"    half4 s = inTex.sample(kLinClamp, uv + float2(0.0f,  px.y));\n"
"    half4 e = inTex.sample(kLinClamp, uv + float2( px.x, 0.0f));\n"
"    half4 w = inTex.sample(kLinClamp, uv + float2(-px.x, 0.0f));\n"
"    half3 blur = (n.rgb + s.rgb + e.rgb + w.rgb) * 0.25h;\n"
"    half3 sharp = clamp(c.rgb + (c.rgb - blur) * 0.35h, 0.0h, 1.0h);\n"
"    outTex.write(half4(sharp, c.a), gid);\n"
"}\n"
"\n"
"kernel void enh_luma_down4(\n"
"    texture2d<half, access::read> inTex [[texture(0)]],\n"
"    texture2d<half, access::write> outLuma [[texture(1)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    uint lw = outLuma.get_width(), lh = outLuma.get_height();\n"
"    if (gid.x >= lw || gid.y >= lh) return;\n"
"    uint iw = inTex.get_width(), ih = inTex.get_height();\n"
"    uint2 base = gid * 4;\n"
"    half sum = 0.0h;\n"
"    for (uint dy = 0; dy < 4; dy++) {\n"
"        uint y = min(base.y + dy, ih - 1);\n"
"        for (uint dx = 0; dx < 4; dx++) {\n"
"            uint x = min(base.x + dx, iw - 1);\n"
"            half3 rgb = inTex.read(uint2(x, y)).rgb;\n"
"            sum += dot(rgb, half3(0.299h, 0.587h, 0.114h));\n"
"        }\n"
"    }\n"
"    outLuma.write(half4(sum * (1.0h / 16.0h), 0.0h, 0.0h, 1.0h), gid);\n"
"}\n"
"\n"
"static inline half enh_patch_sad(\n"
"    texture2d<half, access::read> prevLuma,\n"
"    texture2d<half, access::read> currLuma,\n"
"    int2 blockBase, int2 disp, int2 lsize) {\n"
"    half sad = 0.0h;\n"
"    for (int py = 0; py < 8; py += 2) {\n"
"        for (int px = 0; px < 8; px += 2) {\n"
"            int2 p = blockBase + int2(px, py);\n"
"            int2 p0 = clamp(p - disp, int2(0), lsize - 1);\n"
"            int2 p1 = clamp(p + disp, int2(0), lsize - 1);\n"
"            sad += abs(prevLuma.read(uint2(p0)).r - currLuma.read(uint2(p1)).r);\n"
"        }\n"
"    }\n"
"    return sad;\n"
"}\n"
"\n"
"kernel void enh_flow_estimate(\n"
"    texture2d<half, access::read> prevLuma [[texture(0)]],\n"
"    texture2d<half, access::read> currLuma [[texture(1)]],\n"
"    texture2d<half, access::write> flowRaw [[texture(2)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    uint fw = flowRaw.get_width(), fh = flowRaw.get_height();\n"
"    if (gid.x >= fw || gid.y >= fh) return;\n"
"    int2 lsize = int2(prevLuma.get_width(), prevLuma.get_height());\n"
"    int2 blockBase = int2(gid) * 8;\n"
"    int2 best = int2(0);\n"
"    half bestScore = enh_patch_sad(prevLuma, currLuma, blockBase, int2(0), lsize);\n"
"    for (int dy = -6; dy <= 6; dy += 2) {\n"
"        for (int dx = -6; dx <= 6; dx += 2) {\n"
"            if (dx == 0 && dy == 0) continue;\n"
"            half s = enh_patch_sad(prevLuma, currLuma, blockBase, int2(dx, dy), lsize) + 0.08h;\n"
"            if (s < bestScore) { bestScore = s; best = int2(dx, dy); }\n"
"        }\n"
"    }\n"
"    int2 center = best;\n"
"    for (int dy = -1; dy <= 1; dy++) {\n"
"        for (int dx = -1; dx <= 1; dx++) {\n"
"            int2 cand = center + int2(dx, dy);\n"
"            half bias = (cand.x == 0 && cand.y == 0) ? 0.0h : 0.08h;\n"
"            half s = enh_patch_sad(prevLuma, currLuma, blockBase, cand, lsize) + bias;\n"
"            if (s < bestScore) { bestScore = s; best = cand; }\n"
"        }\n"
"    }\n"
"    half2 mv = half2(clamp(float2(best) * 4.0f, float2(-24.0f), float2(24.0f)));\n"
"    flowRaw.write(half4(mv, 0.0h, 0.0h), gid);\n"
"}\n"
"\n"
"kernel void enh_flow_smooth(\n"
"    texture2d<half, access::read> flowRaw [[texture(0)]],\n"
"    texture2d<half, access::write> flowSmooth [[texture(1)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    int fw = int(flowSmooth.get_width()), fh = int(flowSmooth.get_height());\n"
"    if (int(gid.x) >= fw || int(gid.y) >= fh) return;\n"
"    half2 acc = half2(0.0h);\n"
"    half wsum = 0.0h;\n"
"    for (int dy = -1; dy <= 1; dy++) {\n"
"        for (int dx = -1; dx <= 1; dx++) {\n"
"            int2 p = clamp(int2(gid) + int2(dx, dy), int2(0), int2(fw - 1, fh - 1));\n"
"            half w = (dx == 0 && dy == 0) ? 4.0h : ((dx == 0 || dy == 0) ? 2.0h : 1.0h);\n"
"            acc += flowRaw.read(uint2(p)).xy * w;\n"
"            wsum += w;\n"
"        }\n"
"    }\n"
"    flowSmooth.write(half4(acc / wsum, 0.0h, 0.0h), gid);\n"
"}\n"
"\n"
"kernel void enh_synthesize_mid(\n"
"    texture2d<half, access::sample> prevTex [[texture(0)]],\n"
"    texture2d<half, access::sample> currTex [[texture(1)]],\n"
"    texture2d<half, access::sample> flowTex [[texture(2)]],\n"
"    texture2d<half, access::write> outTex [[texture(3)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    uint ow = outTex.get_width(), oh = outTex.get_height();\n"
"    if (gid.x >= ow || gid.y >= oh) return;\n"
"    float2 inv = 1.0f / float2(ow, oh);\n"
"    float2 uv = (float2(gid) + 0.5f) * inv;\n"
"    half4 cPrev = prevTex.sample(kLinClamp, uv);\n"
"    half4 cCurr = currTex.sample(kLinClamp, uv);\n"
"    half staticDiff = dot(abs(cCurr.rgb - cPrev.rgb), half3(0.3333h));\n"
"    if (staticDiff < 0.012h) {\n"
"        outTex.write((cPrev + cCurr) * 0.5h, gid);\n"
"        return;\n"
"    }\n"
"    float2 mv = float2(flowTex.sample(kLinClamp, uv).xy);\n"
"    float2 uvP = uv - mv * inv;\n"
"    float2 uvC = uv + mv * inv;\n"
"    half4 mPrev = prevTex.sample(kLinClamp, uvP);\n"
"    half4 mCurr = currTex.sample(kLinClamp, uvC);\n"
"    half diff = dot(abs(mPrev.rgb - mCurr.rgb), half3(0.3333h));\n"
"    half conf = clamp(1.0h - smoothstep(0.08h, 0.35h, diff), 0.0h, 1.0h);\n"
"    half4 warped = (mPrev + mCurr) * 0.5h;\n"
"    half4 blend = mix(cCurr, warped, conf);\n"
"    outTex.write(blend, gid);\n"
"}\n";

#if defined(SHIM_PACING_UNIT_TEST)
__attribute__((unused)) static const char *ShimGetEnhancerMSLSource(void) { return kEnhancerMSLSource; }
#endif

#if !defined(SHIM_PACING_UNIT_TEST)

typedef NS_ENUM(int, ShimPresentKind) {
    ShimPresentPlain = 0,
    ShimPresentAtTime = 1,
    ShimPresentAfterMinDuration = 2,
};

typedef NS_ENUM(int, ShimExtDisplayMode) {
    ShimExtDisplayOff = 0,
    ShimExtDisplayMirror = 1,
    ShimExtDisplayTVOnly = 2,
};

static atomic_int gUpscaleMode = ShimUpscaleAuto;
static atomic_int gSharpnessMode = ShimSharpnessMedium;
static atomic_int gNativeMetalFXPassthrough = 1;
static atomic_int gFrameGenMode = ShimFrameGenOff;
static atomic_int gFrameCap = 60;
static atomic_int gFrameCapRawSetting = -1; /* -1=auto, 0=unlim, 30/60/80/120 */
static atomic_int gAutoHDRMode = ShimAutoHDROff;
static atomic_int gDebandMode = ShimDebandLow;
static atomic_int gExtDisplayMode = ShimExtDisplayTVOnly;
static atomic_bool gSettingsLoaded = false;
static atomic_int gThermalScalePermille = 1000;
static atomic_bool gThermalSuppressSharp = false;

static NSString *gActivePerfGameId = nil;
static atomic_int gSteamDemandScore = 0;
static char gSteamRecGpu[144] = "";
static atomic_uint gGpuSampleCounter = 0;
static atomic_uint gLastGuestGpuUs = 0;
static atomic_uint gLastPostGpuUs = 0;
static double gGpuMsEma = 0.0;
static pthread_mutex_t gPerfAdvMu = PTHREAD_MUTEX_INITIALIZER;
static CFAbsoluteTime gSessionStartAbsTime = 0;
static int gQualifyingBoostSamples = 0;
static BOOL gBoostPromptHandled = NO;
static CFAbsoluteTime gLastAdvisorPollAbsTime = 0;

typedef struct {
    double fps;
    double frameMs;
    double cpuPercent;
    double memMB;
    double availMB;
    double limitMB;
    int threads;
    int thermalState;
    int controllers;
} ShimEnhStatsSnap;

extern void ShimGetStatsSnapshot(ShimEnhStatsSnap *outSnap) __attribute__((weak_import));

static void ShimRecordGpuSampleTimes(double guestMs, double postMs) {
    double total = guestMs + postMs;
    if (total <= 0.01 || total >= 250.0) return;
    pthread_mutex_lock(&gPerfAdvMu);
    gGpuMsEma = (gGpuMsEma <= 0.0) ? total : (gGpuMsEma * 0.75 + total * 0.25);
    pthread_mutex_unlock(&gPerfAdvMu);
}

static IMP gOrigNewTemporalScaler = NULL;
static IMP gOrigTemporalEncode = NULL;
static Class gSwizzledTemporalCls = Nil;
static pthread_mutex_t gTemporalMu = PTHREAD_MUTEX_INITIALIZER;
static atomic_int gGuestTemporalActive = 0;
static atomic_uint gGuestTemporalInW = 0;
static atomic_uint gGuestTemporalInH = 0;
static atomic_uint gGuestTemporalOutW = 0;
static atomic_uint gGuestTemporalOutH = 0;
static double gGuestTemporalLastTime = 0.0;

static atomic_int gLastAutoHDRState = ShimAutoHDRStateOff;
static atomic_int gLastPanelProfile = ShimPanelUnknown;
static atomic_uint gLastGuestFmt = 0;
static atomic_uint gLastOutFmt = 0;

static pthread_mutex_t gHDRMetaMu = PTHREAD_MUTEX_INITIALIZER;
static double gLastEffHeadroom = 1.0;
static double gLastExtEffHeadroom = 1.0;

static atomic_uint gRenderFrames = 0;
static atomic_uint gOutputFrames = 0;
static atomic_uint gMidFrames = 0;
static atomic_uint gHudMidFrames = 0;
static atomic_uint_fast64_t gViewportMismatchCount = 0;
static atomic_uint_fast64_t gDroppedMidFrames = 0;
static atomic_uint_fast64_t gDroppedRealFrames = 0;

static pthread_mutex_t gRingMu = PTHREAD_MUTEX_INITIALIZER;
static ShimTsRing gRenderRing;
static ShimTsRing gOutRing;
static ShimTsRing gHwPresentRing;

static void ShimRecordRenderSampleAt(double t) {
    pthread_mutex_lock(&gRingMu);
    ShimTsRingPush(&gRenderRing, t);
    pthread_mutex_unlock(&gRingMu);
}

static void ShimRecordOutSampleAt(double t) {
    pthread_mutex_lock(&gRingMu);
    ShimTsRingPush(&gOutRing, t);
    pthread_mutex_unlock(&gRingMu);
}

static void ShimRecordHwPresentTime(double pt) {
    pthread_mutex_lock(&gRingMu);
    ShimTsRingPush(&gHwPresentRing, pt);
    pthread_mutex_unlock(&gRingMu);
}

static IMP gOrigNextDrawable = NULL;
static IMP gOrigSetDrawableSize = NULL;
static IMP gOrigGetDrawableSize = NULL;
static IMP gOrigDrawablePresent = NULL;
static IMP gOrigDrawablePresentMinDur = NULL;
static IMP gOrigSetPixelFormat = NULL;
static IMP gOrigGetPixelFormat = NULL;
static IMP gOrigSetWantsEDR = NULL;
static IMP gOrigGetWantsEDR = NULL;
static IMP gOrigSetColorspace = NULL;
static IMP gOrigSetFramebufferOnly = NULL;
static IMP gOrigGetFramebufferOnly = NULL;

typedef struct {
    BOOL initialized;
    char hwMachine[64];
    BOOL activeIsExternal;
    double activePotentialEDR;
    double activeCurrentEDR;
    double activeMaxHz;
    CGSize activeNativeBounds;
    CGFloat activeNativeScale;
    BOOL hasExternalScreen;
    double extPotentialEDR;
    double extCurrentEDR;
    double extMaxHz;
    CGSize extNativeBounds;
} ShimScreenSnapshot;

static pthread_mutex_t gScreenMu = PTHREAD_MUTEX_INITIALIZER;
static ShimScreenSnapshot gScreenSnap;
static double gMaxHz = 120.0;
static double gVsync = 1.0 / 120.0;

static pthread_mutex_t gExtMirrorMu = PTHREAD_MUTEX_INITIALIZER;
static __weak CAMetalLayer *gExtMirrorLayer = nil;
static __weak UIScreen *gExtMirrorScreen = nil;
static __weak UIScreen *gGameHostScreen = nil;
static __weak UIWindow *gExtDisplayWindow = nil;
static __weak UIScreen *gExtDisplayHostScreen = nil;
static void (^gExtMirrorActivityBlock)(BOOL active) = nil;
static BOOL gExtMirrorLastActiveNotified = NO;
static dispatch_queue_t gExtMirrorQueue = NULL;
static id<MTLCommandQueue> gExtMirrorCmdQueue = nil;
static id<MTLTexture> gExtMirrorStageTex = nil;
static id<MTLEvent> gExtMirrorSyncEvent = nil;
static atomic_uint_fast64_t gExtMirrorSyncSeq = 0;
static atomic_bool gExtMirrorBusy = false;
static double gLastMirrorPresentTime = 0.0;
static atomic_uint gMirrorFrames = 0;
static const void *kExtAccessoryRegKey = &kExtAccessoryRegKey;
static __weak id gActiveExtAccessoryReg = nil;

static void ShimSyncExternalAccessoryEnabledOnMain(BOOL enabled) {
#if defined(__IPHONE_27_0) || __IPHONE_OS_VERSION_MAX_ALLOWED >= 270000
    if (@available(iOS 27.0, *)) {
        UISceneAccessoryRegistration *reg = (UISceneAccessoryRegistration *)gActiveExtAccessoryReg;
        if (reg) {
            reg.enabled = enabled;
        }
    }
#else
    (void)enabled;
#endif
}

__attribute__((visibility("default")))
int ShimGetExternalDisplayMode(void) {
    return atomic_load_explicit(&gExtDisplayMode, memory_order_acquire);
}

__attribute__((visibility("default")))
void ShimRegisterExternalAccessoryOnVC(UIViewController *vc) {
    if (!vc) return;
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ ShimRegisterExternalAccessoryOnVC(vc); });
        return;
    }
#if defined(__IPHONE_27_0) || __IPHONE_OS_VERSION_MAX_ALLOWED >= 270000
    if (@available(iOS 27.0, *)) {
        Class delCls = NSClassFromString(@"MCExternalMirrorSceneDelegate");
        if (!delCls) return;
        BOOL wantOn = (atomic_load_explicit(&gExtDisplayMode, memory_order_acquire) != ShimExtDisplayOff);
        UISceneAccessoryRegistration *existing = objc_getAssociatedObject(vc, kExtAccessoryRegKey);
        if (existing) {
            existing.enabled = wantOn;
            gActiveExtAccessoryReg = existing;
            return;
        }
        UISceneConfiguration *cfg = [[UISceneConfiguration alloc]
            initWithName:nil
             sessionRole:UIWindowSceneSessionRoleExternalDisplayNonInteractive];
        cfg.delegateClass = delCls;
        UISceneAccessory *acc = [UISceneAccessory
            externalNonInteractiveSceneAccessoryWithConfiguration:cfg];
        UISceneAccessoryRegistration *reg = [vc registerSceneAccessory:acc];
        reg.enabled = wantOn;
        objc_setAssociatedObject(vc, kExtAccessoryRegKey, reg, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        gActiveExtAccessoryReg = reg;
        NSLog(@"SHIM EXT ACCESSORY registered on %@ (available=%d enabled=%d)",
              NSStringFromClass(vc.class), (int)reg.isAvailable, (int)reg.isEnabled);
    }
#endif
}

static BOOL ShimIsExternalMirrorLayer(CAMetalLayer *layer) {
    if (!layer) return NO;
    pthread_mutex_lock(&gExtMirrorMu);
    BOOL match = (gExtMirrorLayer != nil && layer == gExtMirrorLayer);
    pthread_mutex_unlock(&gExtMirrorMu);
    return match;
}

static BOOL ShimIsExternalMirrorOutputReady(void) {
    if (atomic_load_explicit(&gExtDisplayMode, memory_order_acquire) != ShimExtDisplayMirror) return NO;
    pthread_mutex_lock(&gExtMirrorMu);
    BOOL ready = (gExtMirrorLayer != nil);
    pthread_mutex_unlock(&gExtMirrorMu);
    return ready;
}

__attribute__((visibility("default")))
BOOL ShimIsExternalMirrorAttached(void) {
    pthread_mutex_lock(&gExtMirrorMu);
    BOOL attached = (gExtMirrorLayer != nil || gExtDisplayWindow != nil);
    pthread_mutex_unlock(&gExtMirrorMu);
    return attached;
}

__attribute__((visibility("default")))
void ShimSetExternalMirrorActivityHandler(void (^handler)(BOOL active)) {
    pthread_mutex_lock(&gExtMirrorMu);
    gExtMirrorActivityBlock = handler ? [handler copy] : nil;
    pthread_mutex_unlock(&gExtMirrorMu);
}

static void ShimRefreshScreenSnapshotOnMain(void);

__attribute__((visibility("default")))
void ShimRefreshScreenSnapshotNow(void) {
    if (NSThread.isMainThread) {
        ShimRefreshScreenSnapshotOnMain();
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ ShimRefreshScreenSnapshotOnMain(); });
    }
}

__attribute__((visibility("default")))
void ShimSetActiveGameScreen(UIScreen *screen) {
    pthread_mutex_lock(&gExtMirrorMu);
    gGameHostScreen = screen;
    pthread_mutex_unlock(&gExtMirrorMu);
    ShimRefreshScreenSnapshotNow();
}

__attribute__((visibility("default")))
UIWindow *ShimGetExternalDisplayWindow(void) {
    pthread_mutex_lock(&gExtMirrorMu);
    UIWindow *w = gExtDisplayWindow;
    pthread_mutex_unlock(&gExtMirrorMu);
    return w;
}

__attribute__((visibility("default")))
void ShimRegisterExternalDisplayHost(UIWindow *window, UIScreen *screen) {
    pthread_mutex_lock(&gExtMirrorMu);
    gExtDisplayWindow = window;
    gExtDisplayHostScreen = screen;
    pthread_mutex_unlock(&gExtMirrorMu);
    ShimRefreshScreenSnapshotNow();
}

__attribute__((visibility("default")))
void ShimRegisterExternalMirrorLayer(CAMetalLayer *layer, UIScreen *screen) {
    pthread_mutex_lock(&gExtMirrorMu);
    gExtMirrorLayer = layer;
    gExtMirrorScreen = screen;
    gExtMirrorLastActiveNotified = NO;
    pthread_mutex_unlock(&gExtMirrorMu);
    ShimRefreshScreenSnapshotNow();
}

static const char *ShimMachineName(void) {
    static char buf[64] = {0};
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        struct utsname u;
        if (uname(&u) == 0 && u.machine[0]) {
            strlcpy(buf, u.machine, sizeof(buf));
        }
    });
    return buf;
}

static double ShimEffectiveDisplayHz(double reportedHz) {
    double hz = (reportedHz >= 30.0) ? reportedHz : 60.0;
    NSProcessInfo *pi = NSProcessInfo.processInfo;
    if (pi.isLowPowerModeEnabled || pi.thermalState >= NSProcessInfoThermalStateSerious) {
        hz = fmin(hz, 60.0);
    }
    if (strncmp(ShimMachineName(), "iPhone", 6) == 0) {
        id flag = NSBundle.mainBundle.infoDictionary[@"CADisableMinimumFrameDurationOnPhone"];
        if (![flag respondsToSelector:@selector(boolValue)] || ![flag boolValue]) {
            hz = fmin(hz, 60.0);
        }
    }
    return hz;
}

static void ShimRefreshScreenSnapshotOnMain(void) {
    UIScreen *mainScr = UIScreen.mainScreen;
    UIScreen *activeScr = mainScr;
    UIScreen *extScr = nil;

    pthread_mutex_lock(&gExtMirrorMu);
    CAMetalLayer *mLayer = gExtMirrorLayer;
    UIScreen *mScreen = gExtMirrorScreen;
    UIScreen *hostScr = gGameHostScreen;
    UIScreen *extHostScr = gExtDisplayHostScreen;
    pthread_mutex_unlock(&gExtMirrorMu);
    if (hostScr) {
        activeScr = hostScr;
    }
    if (extHostScr && extHostScr != mainScr) {
        extScr = extHostScr;
    } else if (mScreen && mScreen != mainScr) {
        extScr = mScreen;
    }

    NSMutableString *diag = [NSMutableString stringWithFormat:@"machine=%s", ShimMachineName()];

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSArray<UIScreen *> *screens = UIScreen.screens;
    [diag appendFormat:@" screens=%lu", (unsigned long)screens.count];
    for (NSUInteger i = 0; i < screens.count; i++) {
        UIScreen *s = screens[i];
        BOOL isMain = (s == mainScr);
        BOOL isMirror = (s.mirroredScreen != nil);
        CGSize nb = s.nativeBounds.size;
        CGSize cm = s.currentMode ? s.currentMode.size : CGSizeZero;
        NSUInteger modeCnt = s.availableModes.count;
        [diag appendFormat:@" [S%lu main=%d mirror=%d native=%.0fx%.0f curMode=%.0fx%.0f modes=%lu fps=%ld bright=%.2f curEDR=%.2f potEDR=%.2f refMode=%ld]",
                           (unsigned long)i, (int)isMain, (int)isMirror,
                           nb.width, nb.height, cm.width, cm.height, (unsigned long)modeCnt,
                           (long)s.maximumFramesPerSecond,
                           (double)s.brightness, (double)s.currentEDRHeadroom,
                           (double)s.potentialEDRHeadroom, (long)s.referenceDisplayModeStatus];
        if (!isMain && !extScr) {
            extScr = s;
        }
    }
    if (!extScr && mainScr && mainScr.mirroredScreen) {
        extScr = mainScr.mirroredScreen;
    }
#pragma clang diagnostic pop

    UIApplication *app = UIApplication.sharedApplication;
    if (app) {
        NSSet<UIScene *> *scenes = app.connectedScenes;
        [diag appendFormat:@" scenes=%lu", (unsigned long)scenes.count];
        for (UIScene *sc in scenes) {
            if (![sc isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *ws = (UIWindowScene *)sc;
            UIScreen *wscr = ws.screen;
            CGRect wb = ws.coordinateSpace.bounds;
            BOOL wsIsMain = (wscr == mainScr);
            BOOL hostsMirror = NO;
            if (mLayer) {
                for (UIWindow *w in ws.windows) {
                    if (w.rootViewController.view.layer == mLayer) {
                        hostsMirror = YES;
                        break;
                    }
                }
            }
            [diag appendFormat:@" [SC role=%@ state=%ld isMain=%d mir=%d bounds=%.0fx%.0f gamut=%ld dynRange=%ld curEDR=%.2f potEDR=%.2f]",
                               ws.session.role ?: @"-", (long)ws.activationState, (int)wsIsMain, (int)hostsMirror,
                               wb.size.width, wb.size.height,
                               (long)ws.traitCollection.displayGamut,
                               (long)ws.traitCollection.imageDynamicRange,
                               wscr ? (double)wscr.currentEDRHeadroom : 0.0,
                               wscr ? (double)wscr.potentialEDRHeadroom : 0.0];
            if (wscr && !wsIsMain && !extScr) {
                extScr = wscr;
            }
            if (!hostScr &&
                [ws.session.role isEqualToString:UIWindowSceneSessionRoleApplication] &&
                !hostsMirror &&
                ws.activationState == UISceneActivationStateForegroundActive &&
                wscr) {
                activeScr = wscr;
                if (activeScr != mainScr) break;
            }
        }
    }

    BOOL diagChanged = NO;
    static NSString *sLastDiag = nil;
    if (!sLastDiag || ![sLastDiag isEqualToString:diag]) {
        sLastDiag = [diag copy];
        diagChanged = YES;
        NSLog(@"SHIM SCREEN %@", sLastDiag);
    }

    ShimScreenSnapshot next = {0};
    next.initialized = YES;
    strlcpy(next.hwMachine, ShimMachineName(), sizeof(next.hwMachine));
    if (activeScr) {
        next.activeIsExternal = (activeScr != mainScr);
        next.activePotentialEDR = activeScr.potentialEDRHeadroom;
        next.activeCurrentEDR = activeScr.currentEDRHeadroom;
        next.activeMaxHz = ShimEffectiveDisplayHz((double)activeScr.maximumFramesPerSecond);
        next.activeNativeBounds = activeScr.nativeBounds.size;
        next.activeNativeScale = (activeScr.nativeScale > 0.1) ? activeScr.nativeScale : 2.0;
    } else {
        next.activePotentialEDR = 1.0;
        next.activeCurrentEDR = 1.0;
        next.activeMaxHz = 60.0;
        next.activeNativeScale = 2.0;
    }
    if (extScr) {
        next.hasExternalScreen = YES;
        next.extPotentialEDR = extScr.potentialEDRHeadroom;
        next.extCurrentEDR = extScr.currentEDRHeadroom;
        next.extMaxHz = MAX(30.0, (double)extScr.maximumFramesPerSecond);
        next.extNativeBounds = extScr.nativeBounds.size;
    }

    pthread_mutex_lock(&gScreenMu);
    gScreenSnap = next;
    pthread_mutex_unlock(&gScreenMu);
    if (next.activeMaxHz >= 30.0) {
        gMaxHz = next.activeMaxHz;
        gVsync = 1.0 / gMaxHz;
    }
    int dMode = atomic_load_explicit(&gExtDisplayMode, memory_order_acquire);
    CGSize cgSize = (dMode == ShimExtDisplayTVOnly && next.hasExternalScreen && next.extNativeBounds.width >= 64.0)
        ? next.extNativeBounds : next.activeNativeBounds;
    double cgHz = (dMode == ShimExtDisplayTVOnly && next.hasExternalScreen && next.extMaxHz >= 30.0)
        ? next.extMaxHz : next.activeMaxHz;
    typedef void (*CGUpdateFn)(CGSize, double);
    static CGUpdateFn sCGUpdate = NULL;
    static dispatch_once_t cgOnce;
    dispatch_once(&cgOnce, ^{
        sCGUpdate = (CGUpdateFn)dlsym(RTLD_DEFAULT, "ShimCoreGraphicsUpdateDisplay");
    });
    if (sCGUpdate) {
        sCGUpdate(cgSize, cgHz);
    }
    if (diagChanged) {
        [NSNotificationCenter.defaultCenter postNotificationName:@"SHIMDisplaySnapshotDidChangeNotification" object:nil];
    }
}

static ShimScreenSnapshot ShimGetScreenSnapshot(void) {
    pthread_mutex_lock(&gScreenMu);
    ShimScreenSnapshot snap = gScreenSnap;
    pthread_mutex_unlock(&gScreenMu);
    if (!snap.initialized) {
        if (NSThread.isMainThread) {
            ShimRefreshScreenSnapshotOnMain();
        } else {
            dispatch_sync(dispatch_get_main_queue(), ^{ ShimRefreshScreenSnapshotOnMain(); });
        }
        pthread_mutex_lock(&gScreenMu);
        snap = gScreenSnap;
        pthread_mutex_unlock(&gScreenMu);
    }
    return snap;
}

static CGColorSpaceRef ShimExtendedLinearSRGBColorspace(void) {
    static CGColorSpaceRef cs = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cs = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearSRGB);
    });
    return cs;
}

static CGColorSpaceRef ShimITUR2100PQColorspace(void) {
    static CGColorSpaceRef cs = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cs = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_PQ);
    });
    return cs;
}

static inline BOOL ShimIsHDRDrawableFormat(MTLPixelFormat fmt) {
    return fmt == MTLPixelFormatRGBA16Float || fmt == MTLPixelFormatBGR10A2Unorm;
}

typedef struct {
    Class cls;
    IMP present;
    IMP presentAtTime;
    IMP presentMinDur;
    IMP commit;
} ShimCBHook;

static ShimCBHook gCBHooks[4];
static int gCBHookCount = 0;

static ShimCBHook *ShimHookForCB(id cb) {
    Class c = object_getClass(cb);
    for (int i = 0; i < gCBHookCount; i++) {
        if (gCBHooks[i].cls == c) return &gCBHooks[i];
    }
    return gCBHookCount > 0 ? &gCBHooks[0] : NULL;
}

static dispatch_queue_t gEnhancePresentQueue = NULL;
static pthread_mutex_t gSyncMu = PTHREAD_MUTEX_INITIALIZER;
static id<MTLEvent> gSyncEvent = nil;
static atomic_uint_fast64_t gSyncSeq = 0;
static atomic_int gActiveProxyCount = 0;
static atomic_int gPendingPresentJobs = 0;

static const void *kLayerStateKey = &kLayerStateKey;
static const void *kPendingPresentKey = &kPendingPresentKey;
static const void *kTelemetryAttachedKey = &kTelemetryAttachedKey;
static const void *kCapCountedKey = &kCapCountedKey;

// MARK: ProMotion Dynamic Hz Anchor

@interface ShimProMotionAnchor : NSObject
@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic) BOOL shouldRun;
@property (nonatomic) BOOL backgrounded;
@property (nonatomic) float targetHz;
@end

@implementation ShimProMotionAnchor
+ (instancetype)shared {
    static ShimProMotionAnchor *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [ShimProMotionAnchor new]; inst.targetHz = 120.0f; });
    return inst;
}
- (void)tick:(__unused CADisplayLink *)link {}
- (void)syncOnMainThread {
    if (self.shouldRun && !self.backgrounded) {
        if (!self.displayLink) {
            self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
            [self.displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        }
        float hz = (self.targetHz >= 100.0f) ? 120.0f
                 : ((self.targetHz >= 70.0f) ? 80.0f
                 : ((self.targetHz <= 35.0f && self.targetHz > 0.0f) ? 30.0f : 60.0f));
        float minHz = (hz >= 60.0f) ? 60.0f : hz;
        self.displayLink.preferredFrameRateRange = CAFrameRateRangeMake(minHz, hz, hz);
        self.displayLink.paused = NO;
    } else if (self.displayLink) {
        self.displayLink.paused = YES;
    }
}
@end

static void ShimUpdateProMotionAnchor(void) {
    int cap = atomic_load_explicit(&gFrameCap, memory_order_acquire);
    int fg = atomic_load_explicit(&gFrameGenMode, memory_order_acquire);
    BOOL want = (gMaxHz >= 100.0) && (cap > 0 || fg != ShimFrameGenOff);
    float hz = 120.0f;
    if (fg == ShimFrameGenOff) {
        if (cap == 80) hz = 80.0f;
        else if (cap == 60) hz = 60.0f;
        else if (cap == 30) hz = 30.0f;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        ShimProMotionAnchor *a = [ShimProMotionAnchor shared];
        a.shouldRun = want;
        a.targetHz = hz;
        [a syncOnMainThread];
    });
}

static int ShimParseUpscale(NSString *s) {
    NSString *m = s.lowercaseString;
    if ([m isEqualToString:@"auto"]) return ShimUpscaleAuto;
    if ([m isEqualToString:@"quality"]) return ShimUpscaleQuality;
    if ([m isEqualToString:@"balanced"]) return ShimUpscaleBalanced;
    if ([m isEqualToString:@"performance"]) return ShimUpscalePerformance;
    if ([m isEqualToString:@"off"] || [m isEqualToString:@"0"]) return ShimUpscaleOff;
    return ShimUpscaleAuto;
}

static int ShimParseFrameGen(NSString *s) {
    NSString *m = s.lowercaseString;
    if ([m isEqualToString:@"2x"]) return ShimFrameGenAuto2x;
    if ([m isEqualToString:@"2x_force"] || [m isEqualToString:@"force"]) return ShimFrameGenForce2x;
    return ShimFrameGenOff;
}

/* Returns: -1 = auto (device/Steam smart default), 0 = unlimited, or 30/60/80/120. */
static int ShimParseFrameCap(NSString *s) {
    if (!s || !s.length) return -1;
    NSString *m = s.lowercaseString;
    if ([m isEqualToString:@"auto"]) return -1;
    if ([m isEqualToString:@"0"] || [m isEqualToString:@"off"] || [m isEqualToString:@"unlim"] || [m isEqualToString:@"unlimited"]) return 0;
    int v = s.intValue;
    if (v == 30 || v == 60 || v == 80 || v == 120) return v;
    return -1;
}

static const char *ShimFrameCapRawName(int rawCap) {
    if (rawCap < 0) return "auto";
    switch (rawCap) {
        case 30: return "30";
        case 60: return "60";
        case 80: return "80";
        case 120: return "120";
        default: return "0";
    }
}

static int ShimResolveEffectiveFrameCap(int rawCap, const char *hwMachine, double screenHz, int steamDemand) {
    if (rawCap >= 0) {
        if (screenHz > 24.0 && screenHz < 100.0 && rawCap > 60) return 60;
        return rawCap;
    }
    ShimDevicePerfProfile prof = shim_lookup_device_perf(hwMachine, screenHz);
    return shim_recommend_initial_fps_cap(&prof, screenHz, steamDemand);
}

static int ShimParseAutoHDR(NSString *s) {
    NSString *m = s.lowercaseString;
    if ([m isEqualToString:@"nhdr"] || [m isEqualToString:@"soft"]) return ShimAutoHDRNHDR;
    if ([m isEqualToString:@"pumbo"] || [m isEqualToString:@"standard"] || [m isEqualToString:@"on"] || [m isEqualToString:@"1"]) return ShimAutoHDRPumbo;
    if ([m isEqualToString:@"bt2446a"] || [m isEqualToString:@"bt2446"] || [m isEqualToString:@"vivid"]) return ShimAutoHDRBT2446A;
    return ShimAutoHDROff;
}

static const char *ShimAutoHDRModeName(int mode) {
    switch (mode) {
        case ShimAutoHDRNHDR: return "nhdr";
        case ShimAutoHDRPumbo: return "pumbo";
        case ShimAutoHDRBT2446A: return "bt2446a";
        default: return "off";
    }
}

static int ShimParseSharpness(NSString *s) {
    NSString *m = s.lowercaseString;
    if ([m isEqualToString:@"off"] || [m isEqualToString:@"0"]) return ShimSharpnessOff;
    if ([m isEqualToString:@"high"] || [m isEqualToString:@"2"]) return ShimSharpnessHigh;
    return ShimSharpnessMedium;
}

static const char *ShimSharpnessModeName(int mode) {
    switch (mode) {
        case ShimSharpnessHigh: return "high";
        case ShimSharpnessMedium: return "medium";
        default: return "off";
    }
}

static int ShimParseDeband(NSString *s) {
    NSString *m = s.lowercaseString;
    if ([m isEqualToString:@"off"] || [m isEqualToString:@"0"] || [m isEqualToString:@"false"]) return ShimDebandOff;
    if ([m isEqualToString:@"medium"] || [m isEqualToString:@"med"] || [m isEqualToString:@"high"] || [m isEqualToString:@"2"]) return ShimDebandMedium;
    return ShimDebandLow;
}

static const char *ShimDebandModeName(int mode) {
    switch (mode) {
        case ShimDebandMedium: return "medium";
        case ShimDebandLow: return "low";
        default: return "off";
    }
}

static BOOL ShimIs8BitColorFormat(MTLPixelFormat fmt) {
    return fmt == MTLPixelFormatBGRA8Unorm ||
           fmt == MTLPixelFormatBGRA8Unorm_sRGB ||
           fmt == MTLPixelFormatRGBA8Unorm ||
           fmt == MTLPixelFormatRGBA8Unorm_sRGB;
}

static BOOL ShimIsGuestTemporalPassthroughActive(void) {
    if (atomic_load_explicit(&gNativeMetalFXPassthrough, memory_order_acquire) == 0) return NO;
    if (atomic_load_explicit(&gGuestTemporalActive, memory_order_acquire) == 0) return NO;
    pthread_mutex_lock(&gTemporalMu);
    double lastT = gGuestTemporalLastTime;
    pthread_mutex_unlock(&gTemporalMu);
    return (lastT > 0.0 && (CACurrentMediaTime() - lastT) < 3.0);
}

static int ShimParseExtDisplayMode(NSString *s) {
    NSString *m = s.lowercaseString;
    if ([m isEqualToString:@"off"] || [m isEqualToString:@"0"]) return ShimExtDisplayOff;
    if ([m isEqualToString:@"mirror"] || [m isEqualToString:@"on"] || [m isEqualToString:@"1"]) return ShimExtDisplayMirror;
    return ShimExtDisplayTVOnly;
}

static void ShimEffectiveTargetScreen(ShimScreenSnapshot snap,
                                      unsigned *outW,
                                      unsigned *outH,
                                      double *outHz,
                                      BOOL *outIsExternal) {
    int dMode = atomic_load_explicit(&gExtDisplayMode, memory_order_acquire);
    BOOL targetExt = snap.activeIsExternal || (dMode == ShimExtDisplayTVOnly && snap.hasExternalScreen);
    CGSize raw = (targetExt && snap.extNativeBounds.width >= 64.0)
        ? snap.extNativeBounds : snap.activeNativeBounds;
    double hz = (targetExt && snap.extMaxHz >= 30.0) ? snap.extMaxHz : snap.activeMaxHz;
    if (raw.width < 64.0 || raw.height < 64.0) {
        raw = targetExt ? CGSizeMake(3840, 2160) : CGSizeMake(2388, 1668);
    }
    if (hz < 24.0) hz = targetExt ? 60.0 : 120.0;
    unsigned w = (unsigned)llround(MAX(raw.width, raw.height));
    unsigned h = (unsigned)llround(MIN(raw.width, raw.height));
    if (outW) *outW = w;
    if (outH) *outH = h;
    if (outHz) *outHz = hz;
    if (outIsExternal) *outIsExternal = targetExt;
}

static const char *ShimUpscaleModeName(int mode) {
    switch (mode) {
        case ShimUpscaleQuality: return "quality";
        case ShimUpscaleBalanced: return "balanced";
        case ShimUpscalePerformance: return "performance";
        case ShimUpscaleAuto: return "auto";
        default: return "off";
    }
}

static int ShimResolveUpscaleMode(int mode, ShimDisplayRecommendation *outRec) {
    ShimScreenSnapshot snap = ShimGetScreenSnapshot();
    unsigned tw = 2388, th = 1668;
    double thz = 120.0;
    ShimEffectiveTargetScreen(snap, &tw, &th, &thz, NULL);
    ShimDisplayRecommendation rec = ShimRecommendForDisplay(tw, th, thz);
    if (outRec) *outRec = rec;
    if (ShimIsGuestTemporalPassthroughActive()) return ShimUpscaleOff;
    if (mode == ShimUpscaleAuto) return rec.upscaleMode;
    return mode;
}

static double ShimScaleForUpscaleMode(int mode) {
    int resolved = ShimResolveUpscaleMode(mode, NULL);
    switch (resolved) {
        case ShimUpscaleQuality: return 0.75;
        case ShimUpscaleBalanced: return 0.67;
        case ShimUpscalePerformance: return 0.50;
        default: return 1.0;
    }
}

__attribute__((visibility("default")))
void ShimEnhancerReloadSettings(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    const char *uEnv = getenv("SHIM_UPSCALE_MODE");
    NSString *uStr = (uEnv && uEnv[0]) ? @(uEnv) :
        ([ud objectForKey:@"MCUpscaleMode"] != nil ? [ud stringForKey:@"MCUpscaleMode"] : @"auto");
    int uMode = ShimParseUpscale(uStr);

    const char *sEnv = getenv("SHIM_SHARPNESS");
    NSString *sStr = (sEnv && sEnv[0]) ? @(sEnv) :
        ([ud objectForKey:@"MCSharpnessMode"] != nil ? [ud stringForKey:@"MCSharpnessMode"] : @"medium");
    int sharpMode = ShimParseSharpness(sStr);

    const char *tEnv = getenv("SHIM_TEMPORAL_PASSTHROUGH");
    int tPass = 1;
    if (tEnv && tEnv[0]) {
        NSString *ts = @(tEnv).lowercaseString;
        tPass = !([ts isEqualToString:@"0"] || [ts isEqualToString:@"off"] || [ts isEqualToString:@"false"]);
    } else if ([ud objectForKey:@"MCNativeMetalFXPassthrough"] != nil) {
        tPass = [ud boolForKey:@"MCNativeMetalFXPassthrough"] ? 1 : 0;
    }

    const char *fEnv = getenv("SHIM_FRAMEGEN_MODE");
    int fMode = ShimFrameGenOff;
    if (fEnv && fEnv[0]) {
        fMode = ShimParseFrameGen(@(fEnv));
    } else if ([ud objectForKey:@"MCFrameGenMode"] != nil) {
        fMode = ShimParseFrameGen([ud stringForKey:@"MCFrameGenMode"]);
    }

    ShimScreenSnapshot snap = ShimGetScreenSnapshot();
    unsigned twCap = 2388, thCap = 1668;
    double thzCap = 120.0;
    ShimEffectiveTargetScreen(snap, &twCap, &thCap, &thzCap, NULL);

    NSString *gameCapOverride = nil;
    pthread_mutex_lock(&gPerfAdvMu);
    NSString *gid = gActivePerfGameId;
    pthread_mutex_unlock(&gPerfAdvMu);
    if (gid.length > 0) {
        NSDictionary *perGameCaps = [ud dictionaryForKey:@"MCPerGameFrameCaps"];
        id gVal = perGameCaps[gid];
        if ([gVal isKindOfClass:NSString.class] && [gVal length] > 0) {
            gameCapOverride = (NSString *)gVal;
        }
    }

    const char *cEnv = getenv("SHIM_FRAME_CAP");
    NSString *cStr = (cEnv && cEnv[0]) ? @(cEnv)
        : (gameCapOverride ? gameCapOverride
        : ([ud objectForKey:@"MCFrameCap"] != nil ? [ud stringForKey:@"MCFrameCap"] : @"auto"));
    int rawCap = ShimParseFrameCap(cStr);
    int steamDemand = atomic_load_explicit(&gSteamDemandScore, memory_order_acquire);
    int cMode = ShimResolveEffectiveFrameCap(rawCap, snap.hwMachine, thzCap, steamDemand);
    int pProf = ShimDetectPanelProfile(snap.hwMachine, snap.activeIsExternal, snap.activePotentialEDR);
    int recHdr = ShimRecommendAutoHDRForPanel(pProf, snap.activePotentialEDR);
    const char *hEnv = getenv("SHIM_AUTO_HDR");
    int hMode = (hEnv && hEnv[0]) ? ShimParseAutoHDR(@(hEnv)) :
        ([ud objectForKey:@"MCAutoHDRMode"] != nil ? ShimParseAutoHDR([ud stringForKey:@"MCAutoHDRMode"]) : recHdr);

    const char *dbEnv = getenv("SHIM_DEBAND_MODE");
    NSString *defaultDb = @"off";
    NSString *dbStr = (dbEnv && dbEnv[0]) ? @(dbEnv) :
        ([ud objectForKey:@"MCDebandMode"] != nil ? [ud stringForKey:@"MCDebandMode"] : defaultDb);
    int dbMode = ShimParseDeband(dbStr);

    const char *mEnv = getenv("SHIM_EXT_MIRROR");
    NSString *mStr = (mEnv && mEnv[0]) ? @(mEnv) :
        ([ud objectForKey:@"MCExternalMirrorMode"] != nil ? [ud stringForKey:@"MCExternalMirrorMode"] : @"tv_only");
    int mMode = ShimParseExtDisplayMode(mStr);

    atomic_store_explicit(&gUpscaleMode, uMode, memory_order_release);
    atomic_store_explicit(&gSharpnessMode, sharpMode, memory_order_release);
    atomic_store_explicit(&gNativeMetalFXPassthrough, tPass, memory_order_release);
    atomic_store_explicit(&gFrameGenMode, fMode, memory_order_release);
    atomic_store_explicit(&gFrameCapRawSetting, rawCap, memory_order_release);
    atomic_store_explicit(&gFrameCap, cMode, memory_order_release);
    atomic_store_explicit(&gAutoHDRMode, hMode, memory_order_release);
    atomic_store_explicit(&gDebandMode, dbMode, memory_order_release);
    atomic_store_explicit(&gExtDisplayMode, mMode, memory_order_release);
    atomic_store_explicit(&gSettingsLoaded, true, memory_order_release);
    BOOL wantAccessory = (mMode != ShimExtDisplayOff);
    if (NSThread.isMainThread) {
        ShimSyncExternalAccessoryEnabledOnMain(wantAccessory);
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ ShimSyncExternalAccessoryEnabledOnMain(wantAccessory); });
    }
    ShimRefreshScreenSnapshotNow();
    ShimUpdateProMotionAnchor();
}

__attribute__((visibility("default")))
double ShimEnhancerRenderScale(void) {
    if (!atomic_load_explicit(&gSettingsLoaded, memory_order_acquire)) {
        ShimEnhancerReloadSettings();
    }
    int mode = atomic_load_explicit(&gUpscaleMode, memory_order_acquire);
    double s = ShimScaleForUpscaleMode(mode);
    int thPermille = atomic_load_explicit(&gThermalScalePermille, memory_order_acquire);
    if (thPermille >= 500 && thPermille < 1000) {
        double thScale = (double)thPermille / 1000.0;
        if (thScale < s) s = thScale;
    }
    return s;
}

__attribute__((visibility("default")))
void ShimApplyRuntimeControlBlock(const MachBoxRuntimeControlBlock *ctrl) {
    if (!ctrl || ctrl->abi_version != MACHBOX_RUNTIME_CTRL_ABI_VERSION ||
        ctrl->struct_size < sizeof(MachBoxRuntimeControlBlock)) {
        return;
    }
    if (ctrl->effective_fps_cap > 0) {
        int rawSetting = atomic_load_explicit(&gFrameCapRawSetting, memory_order_acquire);
        if (rawSetting != 0 || ctrl->thermal_level >= MB_THERMAL_SERIOUS) {
            atomic_store_explicit(&gFrameCap, (int)ctrl->effective_fps_cap, memory_order_release);
        }
    }
    int permille = (int)ctrl->render_scale_permille;
    if (permille < 500 || permille > 1000) permille = 1000;
    atomic_store_explicit(&gThermalScalePermille, permille, memory_order_release);
    atomic_store_explicit(&gThermalSuppressSharp, ctrl->suppress_heavy_sharpening, memory_order_release);
    ShimUpdateProMotionAnchor();
}

static inline BOOL ShimEnhIsChineseUI(void) {
    NSString *mode = [[NSUserDefaults standardUserDefaults] stringForKey:@"MCAppLanguage"].lowercaseString;
    if ([mode isEqualToString:@"zh"]) return YES;
    if ([mode isEqualToString:@"en"]) return NO;
    NSString *pref = [NSLocale preferredLanguages].firstObject.lowercaseString ?: @"en";
    return [pref hasPrefix:@"zh"];
}

static inline NSString *ShimEnhLoc(NSString *zh, NSString *en) {
    return ShimEnhIsChineseUI() ? zh : en;
}

__attribute__((visibility("default")))
NSString *ShimEnhancerSummary(void) {
    ShimEnhancerReloadSettings();
    int u = atomic_load_explicit(&gUpscaleMode, memory_order_acquire);
    int resolved = ShimResolveUpscaleMode(u, NULL);
    int sh = atomic_load_explicit(&gSharpnessMode, memory_order_acquire);
    int f = atomic_load_explicit(&gFrameGenMode, memory_order_acquire);
    int c = atomic_load_explicit(&gFrameCap, memory_order_acquire);
    int h = atomic_load_explicit(&gAutoHDRMode, memory_order_acquire);
    int db = atomic_load_explicit(&gDebandMode, memory_order_acquire);
    int m = atomic_load_explicit(&gExtDisplayMode, memory_order_acquire);
    NSString *resText = ShimEnhLoc(@"原生", @"Native");
    if (ShimIsGuestTemporalPassthroughActive()) resText = ShimEnhLoc(@"原生时间超分透传", @"Native MFX-T Pass");
    else if (resolved == ShimUpscaleQuality) resText = ShimEnhLoc(@"质量75%", @"Quality 75%");
    else if (resolved == ShimUpscaleBalanced) resText = ShimEnhLoc(@"平衡67%", @"Balanced 67%");
    else if (resolved == ShimUpscalePerformance) resText = ShimEnhLoc(@"性能50%", @"Perf 50%");
    NSString *uText = (u == ShimUpscaleAuto && !ShimIsGuestTemporalPassthroughActive())
        ? [NSString stringWithFormat:@"%@(%@)", ShimEnhLoc(@"智能", @"Auto"), resText]
        : resText;
    NSString *shText = (sh == ShimSharpnessHigh) ? ShimEnhLoc(@"·RCAS高", @"·RCAS Hi")
        : (sh == ShimSharpnessMedium ? ShimEnhLoc(@"·RCAS中", @"·RCAS Med") : @"");
    NSString *capText = (c > 0) ? [NSString stringWithFormat:@"%d", c] : ShimEnhLoc(@"不限", @"Unlim");
    NSString *fText = (f == ShimFrameGenOff) ? ShimEnhLoc(@"关闭", @"Off")
        : (f == ShimFrameGenForce2x ? ShimEnhLoc(@"强制2×", @"Force 2×") : ShimEnhLoc(@"开启2×", @"On 2×"));
    NSString *dbText = (h != ShimAutoHDROff && db != ShimDebandOff)
        ? ((db == ShimDebandMedium) ? ShimEnhLoc(@"·去色带中", @"·Deband Med") : ShimEnhLoc(@"·去色带低", @"·Deband Low"))
        : @"";
    NSString *hText = (h == ShimAutoHDRNHDR) ? @"NHDR" : (h == ShimAutoHDRPumbo ? @"Pumbo" : (h == ShimAutoHDRBT2446A ? @"BT2446A" : ShimEnhLoc(@"关闭", @"Off")));
    NSString *mText = (m == ShimExtDisplayTVOnly) ? ShimEnhLoc(@"电视独占", @"TV-Only")
        : (m == ShimExtDisplayMirror ? ShimEnhLoc(@"镜像外屏", @"Mirror") : ShimEnhLoc(@"关闭", @"Off"));
    return [NSString stringWithFormat:ShimEnhLoc(@"超分:%@%@ | 锁帧:%@ | 插帧:%@ | HDR:%@%@ | 外屏:%@",
                                                 @"Scale:%@%@ | Cap:%@ | FG:%@ | HDR:%@%@ | Ext:%@"),
                                      uText, shText, capText, fText, hText, dbText, mText];
}

static BOOL ShimEnhancerIsActive(void) {
    return ShimResolveUpscaleMode(atomic_load_explicit(&gUpscaleMode, memory_order_acquire), NULL) != ShimUpscaleOff ||
           atomic_load_explicit(&gSharpnessMode, memory_order_acquire) == ShimSharpnessHigh ||
           atomic_load_explicit(&gFrameGenMode, memory_order_acquire) != ShimFrameGenOff ||
           atomic_load_explicit(&gAutoHDRMode, memory_order_acquire) != ShimAutoHDROff ||
           ShimIsExternalMirrorOutputReady();
}

static id<MTLComputePipelineState> gPSO_AutoHDR;
static id<MTLComputePipelineState> gPSO_AutoHDRMirror;
static id<MTLComputePipelineState> gPSO_RCAS;
static id<MTLComputePipelineState> gPSO_Upscale;
static id<MTLComputePipelineState> gPSO_LumaDown4;
static id<MTLComputePipelineState> gPSO_FlowEst;
static id<MTLComputePipelineState> gPSO_FlowSmooth;
static id<MTLComputePipelineState> gPSO_SynthMid;

static BOOL ShimEnsureEnhancerPipelines(id<MTLDevice> dev) {
    static BOOL compiled = NO;
    static BOOL ok = NO;
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&mu);
    if (!compiled) {
        compiled = YES;
        NSError *err = nil;
        NSString *src = [NSString stringWithUTF8String:kEnhancerMSLSource];
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
        if (!lib) {
            NSLog(@"SHIM ENHANCE MSL compile FAILED: %@", err);
        } else {
            gPSO_AutoHDR = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"enh_autohdr_present"] error:&err];
            gPSO_AutoHDRMirror = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"enh_autohdr_mirror_fit"] error:&err];
            gPSO_RCAS = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"enh_rcas_sharpen"] error:&err];
            gPSO_Upscale = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"enh_upscale_fallback"] error:&err];
            gPSO_LumaDown4 = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"enh_luma_down4"] error:&err];
            gPSO_FlowEst = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"enh_flow_estimate"] error:&err];
            gPSO_FlowSmooth = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"enh_flow_smooth"] error:&err];
            gPSO_SynthMid = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"enh_synthesize_mid"] error:&err];
            ok = (gPSO_AutoHDR && gPSO_AutoHDRMirror && gPSO_RCAS && gPSO_Upscale && gPSO_LumaDown4 && gPSO_FlowEst && gPSO_FlowSmooth && gPSO_SynthMid);
            if (!ok) NSLog(@"SHIM ENHANCE PSO creation FAILED: %@", err);
        }
    }
    pthread_mutex_unlock(&mu);
    return ok;
}

// MARK: Proxy Drawable & Layer State

@class ShimLayerState;

@interface ShimProxyDrawable : NSObject <CAMetalDrawable> {
@public
    atomic_bool _consumed;
    atomic_bool _counted;
    atomic_bool _hasSlotPermit;
    atomic_bool _presentedAtomic;
    ShimLayerState *_ownerState;
}
@property (nonatomic, strong, readwrite) id<MTLTexture> texture;
@property (nonatomic, strong, readwrite) id<MTLTexture> rawTexture;
@property (nonatomic, weak, readwrite) CAMetalLayer *layer;
@property (nonatomic, readwrite) NSUInteger drawableID;
@property (nonatomic, readwrite) CFTimeInterval presentedTime;
@property (nonatomic, strong) NSMutableArray *presentedHandlers;
@property (nonatomic) BOOL presented;
- (void)markConsumed;
@end

@interface ShimPendingPresent : NSObject
@property (nonatomic, strong) ShimProxyDrawable *proxy;
@property (nonatomic) ShimPresentKind kind;
@property (nonatomic) CFTimeInterval value;
@property (nonatomic) CFTimeInterval submitTime;
@end

@implementation ShimPendingPresent
@end

@interface ShimLayerState : NSObject {
@public
    pthread_mutex_t mu;
    dispatch_semaphore_t poolSem;
    id<MTLTexture> renderPoolRaw[3];
    id<MTLTexture> renderPoolView[3];
    NSUInteger poolIdx;
    NSUInteger poolW, poolH;
    MTLPixelFormat poolFmt;

#if !TARGET_OS_SIMULATOR
    id<MTLFXSpatialScaler> spatialScaler;
#else
    id spatialScaler;
#endif
    BOOL scalerAttempted;
    NSUInteger scInW, scInH, scOutW, scOutH;
    MTLPixelFormat scInFmt, scOutFmt;

    id<MTLTexture> currColor;
    id<MTLTexture> currColorView;
    id<MTLTexture> upscaleTmp;
    id<MTLTexture> prevColor;
    id<MTLTexture> prevColorView;
    id<MTLTexture> spareColor;
    id<MTLTexture> spareColorView;
    id<MTLTexture> midColor;
    id<MTLTexture> midColorView;
    id<MTLTexture> currLuma;
    id<MTLTexture> prevLuma;
    id<MTLTexture> flowRaw;
    id<MTLTexture> flowSmooth;
    NSUInteger fullW, fullH;
    MTLPixelFormat fullFmt;

    BOOL hasPrevFrame;
    CFTimeInterval lastPresentTime;
    CFTimeInterval firstFrameTime;
    uint64_t nextFrameMach;
    double emaFrameDt;
    NSUInteger stableSlowFrames;
    NSUInteger probeCountdown;
    NSUInteger probeRemaining;
    BOOL autoActive;

    id<MTLCommandQueue> presentQueue;
    CGSize gameDrawableSize;
    NSUInteger nextDrawableId;

    MTLPixelFormat guestPixelFormat;
    BOOL guestPixelFormatSet;
    BOOL guestWantsEDR;
    BOOL guestWantsEDRSet;
    CGColorSpaceRef guestColorspace;
    BOOL guestColorspaceSet;
    BOOL guestFramebufferOnly;
    BOOL guestFramebufferOnlySet;
    BOOL proxyFramebufferOnlyApplied;
    BOOL hdrAppliedToLayer;
}
@end

@implementation ShimLayerState
- (instancetype)init {
    if ((self = [super init])) {
        pthread_mutex_init(&mu, NULL);
        poolSem = dispatch_semaphore_create(3);
        emaFrameDt = gVsync;
    }
    return self;
}
- (void)dealloc {
    if (guestColorspace) {
        CGColorSpaceRelease(guestColorspace);
        guestColorspace = NULL;
    }
    pthread_mutex_destroy(&mu);
}
@end

static ShimLayerState *ShimStateForLayer(CAMetalLayer *layer) {
    if (!layer) return nil;
    @synchronized (layer) {
        ShimLayerState *st = objc_getAssociatedObject(layer, kLayerStateKey);
        if (!st) {
            st = [ShimLayerState new];
            objc_setAssociatedObject(layer, kLayerStateKey, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return st;
    }
}

static CGSize ShimNativeSizeForLayer(CAMetalLayer *layer, CGSize fallbackGameSize) {
    ShimScreenSnapshot snap = ShimGetScreenSnapshot();
    CGSize b = layer.frame.size;
    if (b.width < 32.0 || b.height < 32.0) b = layer.bounds.size;
    CGFloat cs = (snap.activeNativeScale > 0.1) ? snap.activeNativeScale :
                 ((layer.contentsScale > 0.1) ? layer.contentsScale : 2.0);
    CGSize nb = snap.activeNativeBounds;
    if (b.width >= 32.0 && b.height >= 32.0) {
        NSUInteger nw = (NSUInteger)llround(b.width * cs) & ~1ULL;
        NSUInteger nh = (NSUInteger)llround(b.height * cs) & ~1ULL;
        if (nb.width >= 64.0 && nb.height >= 64.0) {
            NSUInteger natW = (NSUInteger)llround((b.width >= b.height) ? MAX(nb.width, nb.height) : MIN(nb.width, nb.height));
            NSUInteger natH = (NSUInteger)llround((b.width >= b.height) ? MIN(nb.width, nb.height) : MAX(nb.width, nb.height));
            if (nw > natW || nh > natH) {
                double k = MIN((double)natW / (double)nw, (double)natH / (double)nh);
                nw = ((NSUInteger)llround((double)nw * k)) & ~1ULL;
                nh = ((NSUInteger)llround((double)nh * k)) & ~1ULL;
            }
        }
        if (nw >= 64 && nh >= 64) return CGSizeMake(nw, nh);
    }
    double scale = ShimEnhancerRenderScale();
    if (fallbackGameSize.width >= 64.0 && fallbackGameSize.height >= 64.0) {
        NSUInteger fw = (NSUInteger)llround(fallbackGameSize.width / MAX(scale, 0.25)) & ~1ULL;
        NSUInteger fh = (NSUInteger)llround(fallbackGameSize.height / MAX(scale, 0.25)) & ~1ULL;
        return CGSizeMake(fw, fh);
    }
    CGFloat w = MAX(nb.width, nb.height), h = MIN(nb.width, nb.height);
    return w >= 64.0 ? CGSizeMake(w, h) : CGSizeMake(2388, 1668);
}

static MTLPixelFormat ShimNonSRGBFormat(MTLPixelFormat fmt) {
    if (fmt == MTLPixelFormatBGRA8Unorm_sRGB) return MTLPixelFormatBGRA8Unorm;
    if (fmt == MTLPixelFormatRGBA8Unorm_sRGB) return MTLPixelFormatRGBA8Unorm;
    return fmt;
}

static id<MTLTexture> ShimMakePrivateTex(id<MTLDevice> dev, MTLPixelFormat fmt, NSUInteger w, NSUInteger h, MTLTextureUsage usage);
static void ShimEnqueuePresent(ShimPendingPresent *pending, uint64_t waitVal);

@implementation ShimProxyDrawable
- (instancetype)init {
    if ((self = [super init])) {
        _presentedHandlers = [NSMutableArray new];
    }
    return self;
}
- (void)markConsumed {
    if (!atomic_exchange(&_consumed, true)) {
        if (atomic_exchange(&_counted, false)) {
            atomic_fetch_sub(&gActiveProxyCount, 1);
        }
        if (atomic_exchange(&_hasSlotPermit, false)) {
            ShimLayerState *st = _ownerState;
            _ownerState = nil;
            if (st && st->poolSem) {
                dispatch_semaphore_signal(st->poolSem);
            }
        }
    }
}
- (void)dealloc {
    [self markConsumed];
}
- (void)addPresentedHandler:(MTLDrawablePresentedHandler)block {
    if (block) [_presentedHandlers addObject:[block copy]];
}
- (void)presentAtTime:(CFTimeInterval)val withKind:(ShimPresentKind)kind {
    if (atomic_exchange(&_presentedAtomic, true)) return;
    _presented = YES;
    uint64_t waitVal = atomic_load_explicit(&gSyncSeq, memory_order_acquire);
    ShimPendingPresent *p = [ShimPendingPresent new];
    p.proxy = self;
    p.kind = kind;
    p.value = val;
    p.submitTime = CACurrentMediaTime();
    ShimEnqueuePresent(p, waitVal);
}
- (void)present {
    [self presentAtTime:0 withKind:ShimPresentPlain];
}
- (void)presentAtTime:(CFTimeInterval)presentationTime {
    [self presentAtTime:presentationTime withKind:ShimPresentAtTime];
}
- (void)presentAfterMinimumDuration:(CFTimeInterval)duration {
    [self presentAtTime:duration withKind:ShimPresentAfterMinDuration];
}
@end

// MARK: Helpers for private texture, scaler, and hardware telemetry

static id<MTLTexture> ShimMakePrivateTex(id<MTLDevice> dev, MTLPixelFormat fmt, NSUInteger w, NSUInteger h, MTLTextureUsage usage) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = usage;
    return [dev newTextureWithDescriptor:td];
}

#if !TARGET_OS_SIMULATOR
static MTLFXSpatialScalerColorProcessingMode ShimColorModeForFormat(MTLPixelFormat workFmt) {
    if (workFmt == MTLPixelFormatRGBA16Float) return MTLFXSpatialScalerColorProcessingModeHDR;
    return MTLFXSpatialScalerColorProcessingModePerceptual;
}
#endif

static void ShimCallOriginalPresent(id<MTLCommandBuffer> cb, id<CAMetalDrawable> drawable,
                                    ShimPresentKind kind, CFTimeInterval val) {
    if (!drawable) return;
    ShimCBHook *hk = ShimHookForCB(cb);
    if (!hk) return;
    if (kind == ShimPresentAtTime && hk->presentAtTime) {
        ((void (*)(id, SEL, id, CFTimeInterval))hk->presentAtTime)(cb, @selector(presentDrawable:atTime:), drawable, val);
    } else if (kind == ShimPresentAfterMinDuration && hk->presentMinDur) {
        ((void (*)(id, SEL, id, CFTimeInterval))hk->presentMinDur)(cb, @selector(presentDrawable:afterMinimumDuration:), drawable, val);
    } else if (hk->present) {
        ((void (*)(id, SEL, id))hk->present)(cb, @selector(presentDrawable:), drawable);
    }
}

static void ShimForwardHandlers(ShimProxyDrawable *proxy, id<CAMetalDrawable> realDrawable) {
#if !TARGET_OS_SIMULATOR
    for (MTLDrawablePresentedHandler h in proxy.presentedHandlers) {
        [realDrawable addPresentedHandler:h];
    }
#else
    (void)proxy;
    (void)realDrawable;
#endif
}

static void ShimAttachPresentTelemetry(id<CAMetalDrawable> drawable) {
    if (!drawable) return;
    @synchronized (drawable) {
        if (objc_getAssociatedObject(drawable, kTelemetryAttachedKey)) return;
        objc_setAssociatedObject(drawable, kTelemetryAttachedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
#if !TARGET_OS_SIMULATOR
    [drawable addPresentedHandler:^(id<MTLDrawable> d) {
        CFTimeInterval pt = d.presentedTime;
        if (pt <= 0.0) pt = CACurrentMediaTime();
        ShimRecordHwPresentTime(pt);
    }];
#endif
}

static void ShimMarkCapOutCountedOnce(id drawable) {
    if (!drawable) return;
    @synchronized (drawable) {
        if (objc_getAssociatedObject(drawable, kCapCountedKey)) return;
        objc_setAssociatedObject(drawable, kCapCountedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    ShimRecordOutSampleAt(CACurrentMediaTime());
    atomic_fetch_add(&gOutputFrames, 1);
}

static void ShimDispatch2D(id<MTLComputeCommandEncoder> enc, id<MTLComputePipelineState> pso, NSUInteger w, NSUInteger h) {
    [enc setComputePipelineState:pso];
    MTLSize tg = MTLSizeMake(16, 16, 1);
    MTLSize grid = MTLSizeMake((w + tg.width - 1) / tg.width, (h + tg.height - 1) / tg.height, 1);
    [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
}

// MARK: Core Enhance + FrameGen Pipeline

static atomic_int gUsedMetalFX = 0; // 0=none, 1=metalfx, 2=fallback
static NSUInteger gLastInW, gLastInH, gLastOutW, gLastOutH;
static double gLastMidTimestamp = 0.0;

typedef struct {
    float k1;
    float k2;
    float k3;
    float p;
    float headroom;
    float shoulder;
    uint32_t inputIsLinear;
    uint32_t engaged;
    uint32_t algo;
    float satBoost;
    uint32_t debandMode;
    uint32_t outputPQ;
} ShimAutoHDRUniforms;

typedef struct {
    float sharpness;
    uint32_t isHDR;
} ShimRCASUniforms;

static BOOL ShimLayerGuestIsNativeHDR(ShimLayerState *st, CAMetalLayer *layer) {
    MTLPixelFormat gFmt = MTLPixelFormatBGRA8Unorm;
    BOOL gEDR = NO;
    if (st) {
        pthread_mutex_lock(&st->mu);
        if (st->guestPixelFormatSet) gFmt = st->guestPixelFormat;
        else if (layer && gOrigGetPixelFormat) gFmt = ((MTLPixelFormat (*)(id, SEL))gOrigGetPixelFormat)(layer, @selector(pixelFormat));
        if (st->guestWantsEDRSet) gEDR = st->guestWantsEDR;
        else if (layer && gOrigGetWantsEDR) gEDR = ((BOOL (*)(id, SEL))gOrigGetWantsEDR)(layer, @selector(wantsExtendedDynamicRangeContent));
        pthread_mutex_unlock(&st->mu);
    }
    return (gFmt == MTLPixelFormatRGBA16Float ||
            gFmt == MTLPixelFormatBGR10A2Unorm ||
            gFmt == MTLPixelFormatRGB10A2Unorm ||
            gEDR);
}

static ShimAutoHDRParams ShimEvaluateAutoHDRForLayer(ShimLayerState *st,
                                                     CAMetalLayer *layer,
                                                     BOOL usingPQ10Bit,
                                                     ShimScreenSnapshot *outSnap,
                                                     int *outProfile,
                                                     BOOL *outNativeHDR,
                                                     int *outState) {
    int hMode = atomic_load_explicit(&gAutoHDRMode, memory_order_acquire);
    ShimScreenSnapshot snap = ShimGetScreenSnapshot();
    int profile = ShimDetectPanelProfile(snap.hwMachine, snap.activeIsExternal, snap.activePotentialEDR);
    BOOL nativeHDR = ShimLayerGuestIsNativeHDR(st, layer);
    ShimAutoHDRParams params = {0, ShimAutoHDRAlgoNHDR, 1.0f, 0.0f, 0.0f, 1.0f, 1.0f, 0.0f, 0.0f};
    int state = ShimAutoHDRStateOff;
    if (hMode != ShimAutoHDROff) {
        if (nativeHDR) {
            state = ShimAutoHDRStateNativeBypass;
        } else {
            double evalCurrentEDR = ShimEffectiveEDRHeadroomForEval(profile,
                                                                    snap.activePotentialEDR,
                                                                    snap.activeCurrentEDR,
                                                                    usingPQ10Bit ? 1 : 0);
            params = ShimComputeAutoHDRParams(hMode, profile, snap.activePotentialEDR, evalCurrentEDR);
            state = params.engaged ? ShimAutoHDRStateActive : ShimAutoHDRStateSDRBypass;
        }
    }
    if (outSnap) *outSnap = snap;
    if (outProfile) *outProfile = profile;
    if (outNativeHDR) *outNativeHDR = nativeHDR;
    if (outState) *outState = state;
    return params;
}

static void ShimEncodeOutputToDrawable(id<MTLCommandBuffer> cb,
                                       id<MTLTexture> srcTex,
                                       id<MTLTexture> dstTex,
                                       const ShimAutoHDRParams *hdr) {
    if (!cb || !srcTex || !dstTex) return;
    MTLPixelFormat sf = srcTex.pixelFormat;
    MTLPixelFormat df = dstTex.pixelFormat;
    BOOL useShader = (hdr && hdr->engaged && ShimIsHDRDrawableFormat(df) && gPSO_AutoHDR != nil) ||
                     (sf != df ||
                      srcTex.width != dstTex.width ||
                      srcTex.height != dstTex.height);
    if (useShader && gPSO_AutoHDR) {
        ShimAutoHDRUniforms u;
        u.k1 = hdr ? hdr->k1 : 1.0f;
        u.k2 = hdr ? hdr->k2 : 0.0f;
        u.k3 = hdr ? hdr->k3 : 0.0f;
        u.p = hdr ? hdr->p : 1.0f;
        u.headroom = hdr ? hdr->headroom : 1.0f;
        u.shoulder = hdr ? hdr->shoulder : 0.0f;
        // Metal hardware sampler automatically converts *_sRGB formats to linear on sample().
        u.inputIsLinear = (sf == MTLPixelFormatBGRA8Unorm_sRGB ||
                           sf == MTLPixelFormatRGBA8Unorm_sRGB ||
                           sf == MTLPixelFormatRGBA16Float) ? 1u : 0u;
        u.engaged = (hdr && hdr->engaged) ? 1u : 0u;
        u.algo = (hdr && hdr->engaged) ? (uint32_t)hdr->algo : 0u;
        u.satBoost = (hdr && hdr->engaged) ? hdr->satBoost : 0.0f;
        int dbMode = atomic_load_explicit(&gDebandMode, memory_order_acquire);
        u.debandMode = (u.engaged && ShimIs8BitColorFormat(sf)) ? (uint32_t)dbMode : 0u;
        u.outputPQ = (df == MTLPixelFormatBGR10A2Unorm) ? 1u
            : ((df == MTLPixelFormatBGRA8Unorm || df == MTLPixelFormatRGBA8Unorm) ? 2u : 0u);

        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:gPSO_AutoHDR];
        [ce setTexture:srcTex atIndex:0];
        [ce setTexture:dstTex atIndex:1];
        [ce setBytes:&u length:sizeof(u) atIndex:0];
        MTLSize tg = MTLSizeMake(16, 16, 1);
        MTLSize grid = MTLSizeMake((dstTex.width + tg.width - 1) / tg.width,
                                   (dstTex.height + tg.height - 1) / tg.height, 1);
        [ce dispatchThreadgroups:grid threadsPerThreadgroup:tg];
        [ce endEncoding];
    } else {
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:srcTex toTexture:dstTex];
        [blit endEncoding];
    }
}

static const char *ShimAutoHDRStateName(int state) {
    switch (state) {
        case ShimAutoHDRStateActive: return "active";
        case ShimAutoHDRStateNativeBypass: return "native_hdr_bypass";
        case ShimAutoHDRStateSDRBypass: return "sdr_display_bypass";
        default: return "off";
    }
}

static const char *ShimPanelProfileName(int profile) {
    switch (profile) {
        case ShimPanelLCD: return "lcd";
        case ShimPanelLCDSoftEDR: return "lcd_soft_edr";
        case ShimPanelMiniLEDXDR: return "mini_led_xdr";
        case ShimPanelOLEDXDR: return "oled_xdr";
        case ShimPanelExternalHDR: return "external_hdr";
        default: return "unknown";
    }
}

typedef struct {
    int upscaleMode;
    int frameGenMode;
    int frameCap;
    int scalerKind;
    unsigned inW, inH;
    unsigned outW, outH;
    double renderFps;
    double outFps;
    int midActive;
    int autoHdrMode;
    int autoHdrState;
    double effectiveHeadroom;
    double currentEDR;
    double potentialEDR;
    int isExternalScreen;
    int sharpnessMode;
    int nativeTemporalActive;
} ShimEnhancerMetrics;

__attribute__((visibility("default")))
void ShimGetEnhancerMetrics(ShimEnhancerMetrics *outMetrics) {
    if (!outMetrics) return;
    int uMode = atomic_load_explicit(&gUpscaleMode, memory_order_acquire);
    int resolvedU = ShimResolveUpscaleMode(uMode, NULL);
    int sharpMode = atomic_load_explicit(&gSharpnessMode, memory_order_acquire);
    int tempAct = ShimIsGuestTemporalPassthroughActive() ? 1 : 0;
    int fMode = atomic_load_explicit(&gFrameGenMode, memory_order_acquire);
    int cMode = atomic_load_explicit(&gFrameCap, memory_order_acquire);
    int hMode = atomic_load_explicit(&gAutoHDRMode, memory_order_acquire);
    int hState = atomic_load_explicit(&gLastAutoHDRState, memory_order_acquire);
    BOOL fxOrFg = (resolvedU != ShimUpscaleOff || fMode != ShimFrameGenOff ||
                   sharpMode == ShimSharpnessHigh || tempAct != 0);
    BOOL showMetrics = fxOrFg || (cMode > 0) || (hMode != ShimAutoHDROff);

    ShimScreenSnapshot snap = ShimGetScreenSnapshot();
    int profile = ShimDetectPanelProfile(snap.hwMachine, snap.activeIsExternal, snap.activePotentialEDR);
    int pqHint = 0;
#if !TARGET_OS_SIMULATOR
    unsigned lastOutFmt = atomic_load_explicit(&gLastOutFmt, memory_order_acquire);
    if (lastOutFmt == MTLPixelFormatBGR10A2Unorm || (lastOutFmt == 0 && snap.activePotentialEDR >= 2.0)) {
        pqHint = 1;
    }
#endif
    double evalCur = ShimEffectiveEDRHeadroomForEval(profile, snap.activePotentialEDR, snap.activeCurrentEDR, pqHint);
    if (hMode == ShimAutoHDROff) {
        hState = ShimAutoHDRStateOff;
    } else if (hState == ShimAutoHDRStateOff) {
        ShimAutoHDRParams p = ShimComputeAutoHDRParams(hMode, profile, snap.activePotentialEDR, evalCur);
        hState = p.engaged ? ShimAutoHDRStateActive : ShimAutoHDRStateSDRBypass;
    }

    pthread_mutex_lock(&gHDRMetaMu);
    double effH = gLastEffHeadroom;
    pthread_mutex_unlock(&gHDRMetaMu);
    if (hState != ShimAutoHDRStateActive) effH = 1.0;
    else if (effH <= 1.01) {
        ShimAutoHDRParams p = ShimComputeAutoHDRParams(hMode, profile, snap.activePotentialEDR, evalCur);
        if (p.engaged) effH = (double)p.headroom;
    }

    double rFps = 0.0, oFps = 0.0, hwFps = 0.0;
    int midAct = 0;
    if (showMetrics) {
        double now = CACurrentMediaTime();
        pthread_mutex_lock(&gRingMu);
        rFps = ShimTsRingFPS(&gRenderRing, now, 1.0, NULL, NULL);
        oFps = ShimTsRingFPS(&gOutRing, now, 1.0, NULL, NULL);
        hwFps = ShimTsRingFPS(&gHwPresentRing, now, 1.0, NULL, NULL);
        BOOL midRecent = (gLastMidTimestamp > 0.0 && (now - gLastMidTimestamp) < 1.2);
        pthread_mutex_unlock(&gRingMu);
        if (oFps < 0.5 && hwFps > 0.5) oFps = hwFps;
        if (fxOrFg && (midRecent || atomic_exchange(&gHudMidFrames, 0) > 0)) {
            midAct = 1;
        }
    }

    outMetrics->upscaleMode = uMode;
    outMetrics->frameGenMode = fMode;
    outMetrics->frameCap = cMode;
    outMetrics->scalerKind = fxOrFg ? atomic_load_explicit(&gUsedMetalFX, memory_order_acquire) : 0;
    outMetrics->inW = fxOrFg ? (unsigned)gLastInW : 0;
    outMetrics->inH = fxOrFg ? (unsigned)gLastInH : 0;
    outMetrics->outW = fxOrFg ? (unsigned)gLastOutW : 0;
    outMetrics->outH = fxOrFg ? (unsigned)gLastOutH : 0;
    outMetrics->renderFps = showMetrics ? rFps : 0.0;
    outMetrics->outFps = showMetrics ? oFps : 0.0;
    outMetrics->midActive = fxOrFg ? midAct : 0;
    outMetrics->autoHdrMode = hMode;
    outMetrics->autoHdrState = hState;
    outMetrics->effectiveHeadroom = effH;
    outMetrics->currentEDR = snap.activeCurrentEDR;
    outMetrics->potentialEDR = snap.activePotentialEDR;
    outMetrics->isExternalScreen = snap.activeIsExternal ? 1 : 0;
    outMetrics->sharpnessMode = sharpMode;
    outMetrics->nativeTemporalActive = tempAct;
}

__attribute__((visibility("default")))
void ShimQueryLivePerf(float *outFps, float *outFrameMs) {
    ShimEnhancerMetrics m;
    memset(&m, 0, sizeof(m));
    ShimGetEnhancerMetrics(&m);
    double fps = (m.outFps > 0.5) ? m.outFps : m.renderFps;
    if (outFps) *outFps = (float)fps;
    if (outFrameMs) *outFrameMs = (fps > 0.5) ? (float)(1000.0 / fps) : 0.0f;
}

__attribute__((visibility("default")))
void ShimQueryTelemetrySummary(float *outFps,
                               float *outFrameMs,
                               uint32_t *outThreads,
                               uint32_t *outFpsCap,
                               int *outHdrMode,
                               int *outRcasMode,
                               int *outFrameGenMode,
                               char *outPipelineBuf,
                               size_t bufLen) {
    ShimEnhancerMetrics m;
    memset(&m, 0, sizeof(m));
    ShimGetEnhancerMetrics(&m);
    double fps = (m.outFps > 0.5) ? m.outFps : m.renderFps;
    if (outFps) *outFps = (float)fps;
    if (outFrameMs) *outFrameMs = (fps > 0.5) ? (float)(1000.0 / fps) : 0.0f;

    if (outThreads) {
        thread_act_array_t list = NULL;
        mach_msg_type_number_t count = 0;
        if (task_threads(mach_task_self(), &list, &count) == KERN_SUCCESS) {
            *outThreads = (uint32_t)count;
            vm_deallocate(mach_task_self(), (vm_address_t)list, (vm_size_t)count * sizeof(thread_t));
        } else {
            *outThreads = 0;
        }
    }

    int rawCap = atomic_load_explicit(&gFrameCapRawSetting, memory_order_acquire);
    int effCap = atomic_load_explicit(&gFrameCap, memory_order_acquire);
    if (outFpsCap) *outFpsCap = (uint32_t)(rawCap == 0 ? 0 : (effCap >= 0 ? effCap : 60));
    if (outHdrMode) *outHdrMode = atomic_load_explicit(&gAutoHDRMode, memory_order_acquire);
    if (outRcasMode) *outRcasMode = atomic_load_explicit(&gSharpnessMode, memory_order_acquire);
    if (outFrameGenMode) *outFrameGenMode = atomic_load_explicit(&gFrameGenMode, memory_order_acquire);

    if (outPipelineBuf && bufLen > 0) {
        const char *hdr = ShimAutoHDRModeName(atomic_load_explicit(&gAutoHDRMode, memory_order_acquire));
        const char *rcas = ShimSharpnessModeName(atomic_load_explicit(&gSharpnessMode, memory_order_acquire));
        const char *fg = (atomic_load_explicit(&gFrameGenMode, memory_order_acquire) != ShimFrameGenOff) ? "2x" : "off";
        snprintf(outPipelineBuf, bufLen, "HDR:%s · RCAS:%s · FG:%s · %s",
                 hdr, rcas, fg, m.nativeTemporalActive ? "MFX-T" : ShimUpscaleModeName(ShimResolveUpscaleMode(m.upscaleMode, NULL)));
    }
}

__attribute__((visibility("default")))
void ShimSetGraphicsControls(int32_t fpsCap, int hdrMode, int rcasMode, int frameGenMode) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if (fpsCap >= 0) {
        unsetenv("SHIM_FRAME_CAP");
        NSString *capStr = (fpsCap == 0) ? @"0" : @(fpsCap).stringValue;
        pthread_mutex_lock(&gPerfAdvMu);
        NSString *gid = gActivePerfGameId;
        pthread_mutex_unlock(&gPerfAdvMu);
        if (gid.length > 0) {
            NSMutableDictionary *map = [[ud dictionaryForKey:@"MCPerGameFrameCaps"] mutableCopy] ?: [NSMutableDictionary new];
            map[gid] = capStr;
            [ud setObject:map forKey:@"MCPerGameFrameCaps"];
        }
        [ud setObject:capStr forKey:@"MCFrameCap"];
    }
    if (hdrMode >= 0) {
        unsetenv("SHIM_AUTO_HDR");
        NSString *hStr = @"off";
        if (hdrMode == ShimAutoHDRNHDR) hStr = @"nhdr";
        else if (hdrMode == ShimAutoHDRPumbo) hStr = @"pumbo";
        else if (hdrMode == ShimAutoHDRBT2446A) hStr = @"bt2446a";
        [ud setObject:hStr forKey:@"MCAutoHDRMode"];
    }
    if (rcasMode >= 0) {
        unsetenv("SHIM_SHARPNESS");
        NSString *sStr = (rcasMode == ShimSharpnessOff) ? @"off"
            : ((rcasMode == ShimSharpnessHigh) ? @"high" : @"medium");
        [ud setObject:sStr forKey:@"MCSharpnessMode"];
    }
    if (frameGenMode >= 0) {
        unsetenv("SHIM_FRAMEGEN_MODE");
        NSString *fgStr = (frameGenMode == ShimFrameGenForce2x) ? @"2x_force"
            : ((frameGenMode == ShimFrameGenAuto2x) ? @"2x" : @"off");
        [ud setObject:fgStr forKey:@"MCFrameGenMode"];
    }
    [ud synchronize];
    ShimEnhancerReloadSettings();
}

__attribute__((visibility("default")))
NSDictionary *ShimGetAutoHDRTelemetry(void) {
    if (NSThread.isMainThread) {
        ShimRefreshScreenSnapshotOnMain();
    }
    ShimScreenSnapshot snap = ShimGetScreenSnapshot();
    int uMode = atomic_load_explicit(&gUpscaleMode, memory_order_acquire);
    int sharpMode = atomic_load_explicit(&gSharpnessMode, memory_order_acquire);
    BOOL tempPassthrough = (atomic_load_explicit(&gNativeMetalFXPassthrough, memory_order_acquire) != 0);
    BOOL tempActive = ShimIsGuestTemporalPassthroughActive();
    ShimDisplayRecommendation rec = {0};
    int resolvedU = ShimResolveUpscaleMode(uMode, &rec);
    unsigned targetW = 0, targetH = 0;
    double targetHz = 0.0;
    BOOL targetIsExt = NO;
    ShimEffectiveTargetScreen(snap, &targetW, &targetH, &targetHz, &targetIsExt);
    int dMode = atomic_load_explicit(&gExtDisplayMode, memory_order_acquire);
    const char *dName = (dMode == ShimExtDisplayTVOnly) ? "tv_only" :
                        (dMode == ShimExtDisplayMirror) ? "mirror" : "off";

    int hMode = atomic_load_explicit(&gAutoHDRMode, memory_order_acquire);
    int profile = ShimDetectPanelProfile(snap.hwMachine, snap.activeIsExternal, snap.activePotentialEDR);
    int recHdr = ShimRecommendAutoHDRForPanel(profile, snap.activePotentialEDR);
    const char *recSharp = (rec.upscaleMode != ShimUpscaleOff) ? "medium" : "off";
    int hState = atomic_load_explicit(&gLastAutoHDRState, memory_order_acquire);
    int pqHint = 0;
#if !TARGET_OS_SIMULATOR
    unsigned lastOutFmt = atomic_load_explicit(&gLastOutFmt, memory_order_acquire);
    if (lastOutFmt == MTLPixelFormatBGR10A2Unorm || (lastOutFmt == 0 && snap.activePotentialEDR >= 2.0)) {
        pqHint = 1;
    }
#endif
    double evalCur = ShimEffectiveEDRHeadroomForEval(profile, snap.activePotentialEDR, snap.activeCurrentEDR, pqHint);
    if (hMode == ShimAutoHDROff) {
        hState = ShimAutoHDRStateOff;
    } else if (hState == ShimAutoHDRStateOff) {
        ShimAutoHDRParams p = ShimComputeAutoHDRParams(hMode, profile, snap.activePotentialEDR, evalCur);
        hState = p.engaged ? ShimAutoHDRStateActive : ShimAutoHDRStateSDRBypass;
    }
    pthread_mutex_lock(&gHDRMetaMu);
    double effH = gLastEffHeadroom;
    double extEffH = gLastExtEffHeadroom;
    pthread_mutex_unlock(&gHDRMetaMu);
    if (hState != ShimAutoHDRStateActive) {
        ShimAutoHDRParams p = ShimComputeAutoHDRParams(hMode, profile, snap.activePotentialEDR, evalCur);
        effH = p.engaged ? (double)p.headroom : 1.0;
    } else if (effH <= 1.01) {
        ShimAutoHDRParams p = ShimComputeAutoHDRParams(hMode, profile, snap.activePotentialEDR, evalCur);
        if (p.engaged) effH = (double)p.headroom;
    }
    if (!ShimIsExternalMirrorOutputReady()) {
        ShimAutoHDRParams ep = ShimComputeAutoHDRParams(hMode, ShimPanelExternalHDR, snap.extPotentialEDR, snap.extCurrentEDR);
        extEffH = ep.engaged ? (double)ep.headroom : 1.0;
    }
    const char *mName = ShimAutoHDRModeName(hMode);
    int dbMode = atomic_load_explicit(&gDebandMode, memory_order_acquire);
    const char *fgRec = (rec.frameGenMode == ShimFrameGenAuto2x) ? "2x" : "off";
    ShimDevicePerfProfile devPerf = shim_lookup_device_perf(snap.hwMachine, targetHz);
    int effCap = atomic_load_explicit(&gFrameCap, memory_order_acquire);
    int rawCap = atomic_load_explicit(&gFrameCapRawSetting, memory_order_acquire);
    int steamDem = atomic_load_explicit(&gSteamDemandScore, memory_order_acquire);
    pthread_mutex_lock(&gPerfAdvMu);
    double gpuMs = gGpuMsEma;
    pthread_mutex_unlock(&gPerfAdvMu);
    int fMode = atomic_load_explicit(&gFrameGenMode, memory_order_acquire);
    const char *fModeName = (fMode == ShimFrameGenForce2x) ? "2x_force" :
                            (fMode == ShimFrameGenAuto2x) ? "2x" : "off";
    ShimEnhancerMetrics em = {0};
    ShimGetEnhancerMetrics(&em);
    return @{
        @"mode": @(mName),
        @"deband": @(ShimDebandModeName(dbMode)),
        @"state": @(hState),
        @"state_name": @(ShimAutoHDRStateName(hState)),
        @"panel_profile": @(ShimPanelProfileName(profile)),
        @"hw_machine": @(snap.hwMachine),
        @"soc_name": @(devPerf.socName),
        @"gpu_equiv": @(devPerf.gpuEquiv),
        @"effective_frame_cap": @(effCap),
        @"frame_cap_mode": @(ShimFrameCapRawName(rawCap)),
        @"frame_gen_mode": @(fModeName),
        @"scaler_kind": @(em.scalerKind),
        @"in_w": @(em.inW),
        @"in_h": @(em.inH),
        @"out_w": @(em.outW),
        @"out_h": @(em.outH),
        @"render_fps": @(em.renderFps),
        @"out_fps": @(em.outFps),
        @"mid_active": @(em.midActive != 0),
        @"viewport_mismatches": @(atomic_load_explicit(&gViewportMismatchCount, memory_order_acquire)),
        @"dropped_mid_frames": @(atomic_load_explicit(&gDroppedMidFrames, memory_order_acquire)),
        @"dropped_real_frames": @(atomic_load_explicit(&gDroppedRealFrames, memory_order_acquire)),
        @"gpu_ms": @(gpuMs),
        @"steam_demand_score": @(steamDem),
        @"is_external": @(snap.activeIsExternal),
        @"has_external": @(snap.hasExternalScreen),
        @"screen_w": @(llround(snap.activeNativeBounds.width)),
        @"screen_h": @(llround(snap.activeNativeBounds.height)),
        @"screen_hz": @(llround(snap.activeMaxHz)),
        @"potential_edr": @(snap.activePotentialEDR),
        @"current_edr": @(snap.activeCurrentEDR),
        @"ext_potential_edr": @(snap.extPotentialEDR),
        @"ext_current_edr": @(snap.extCurrentEDR),
        @"ext_w": @(llround(snap.extNativeBounds.width)),
        @"ext_h": @(llround(snap.extNativeBounds.height)),
        @"ext_hz": @(llround(snap.extMaxHz)),
        @"ext_display_mode": @(dName),
        @"ext_mirror_enabled": @(dMode != ShimExtDisplayOff),
        @"ext_mirror_attached": @(ShimIsExternalMirrorAttached()),
        @"target_w": @(targetW),
        @"target_h": @(targetH),
        @"target_hz": @(llround(targetHz)),
        @"target_is_external": @(targetIsExt),
        @"upscale_mode": @(ShimUpscaleModeName(uMode)),
        @"resolved_upscale": @(ShimUpscaleModeName(resolvedU)),
        @"sharpness_mode": @(ShimSharpnessModeName(sharpMode)),
        @"native_metalfx_passthrough": @(tempPassthrough),
        @"native_metalfx_active": @(tempActive),
        @"native_metalfx_in_w": @(atomic_load_explicit(&gGuestTemporalInW, memory_order_acquire)),
        @"native_metalfx_in_h": @(atomic_load_explicit(&gGuestTemporalInH, memory_order_acquire)),
        @"native_metalfx_out_w": @(atomic_load_explicit(&gGuestTemporalOutW, memory_order_acquire)),
        @"native_metalfx_out_h": @(atomic_load_explicit(&gGuestTemporalOutH, memory_order_acquire)),
        @"rec_upscale": @(ShimUpscaleModeName(rec.upscaleMode)),
        @"rec_render_w": @(rec.renderW),
        @"rec_render_h": @(rec.renderH),
        @"rec_frame_gen": @(fgRec),
        @"rec_auto_hdr": @(ShimAutoHDRModeName(recHdr)),
        @"rec_sharpness": @(recSharp),
        @"ext_effective_headroom": @(extEffH),
        @"effective_headroom": @(effH),
        @"guest_pixel_format": @(atomic_load_explicit(&gLastGuestFmt, memory_order_acquire)),
        @"output_pixel_format": @(atomic_load_explicit(&gLastOutFmt, memory_order_acquire)),
    };
}

static void ShimLogEnhanceTelemetryIfDue(void) {
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    static CFAbsoluteTime lastLog = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    double elapsed = 0;
    pthread_mutex_lock(&mu);
    if (lastLog == 0) {
        lastLog = now;
        pthread_mutex_unlock(&mu);
        return;
    }
    if (now - lastLog < 5.0) {
        pthread_mutex_unlock(&mu);
        return;
    }
    elapsed = now - lastLog;
    lastLog = now;
    pthread_mutex_unlock(&mu);

    ShimRefreshScreenSnapshotNow();

    unsigned rf = atomic_exchange(&gRenderFrames, 0);
    unsigned of = atomic_exchange(&gOutputFrames, 0);
    unsigned mf = atomic_exchange(&gMidFrames, 0);
    unsigned mfMir = atomic_exchange(&gMirrorFrames, 0);
    double hwFps = 0.0, p95Ms = 0.0, jitterMs = 0.0;
    double mediaNow = CACurrentMediaTime();
    pthread_mutex_lock(&gRingMu);
    hwFps = ShimTsRingFPS(&gHwPresentRing, mediaNow, 2.0, NULL, &p95Ms);
    jitterMs = ShimTsRingJitterMs(&gHwPresentRing, mediaNow, 2.0);
    pthread_mutex_unlock(&gRingMu);

    int uMode = atomic_load_explicit(&gUpscaleMode, memory_order_acquire);
    int resolvedU = ShimResolveUpscaleMode(uMode, NULL);
    int sharpMode = atomic_load_explicit(&gSharpnessMode, memory_order_acquire);
    int tempPass = atomic_load_explicit(&gNativeMetalFXPassthrough, memory_order_acquire);
    BOOL tempAct = ShimIsGuestTemporalPassthroughActive();
    int dMode = atomic_load_explicit(&gExtDisplayMode, memory_order_acquire);
    int fMode = atomic_load_explicit(&gFrameGenMode, memory_order_acquire);
    int cMode = atomic_load_explicit(&gFrameCap, memory_order_acquire);
    int scKind = atomic_load_explicit(&gUsedMetalFX, memory_order_acquire);
    int hMode = atomic_load_explicit(&gAutoHDRMode, memory_order_acquire);
    int hState = atomic_load_explicit(&gLastAutoHDRState, memory_order_acquire);
    int profile = atomic_load_explicit(&gLastPanelProfile, memory_order_acquire);
    BOOL mirReady = ShimIsExternalMirrorOutputReady();
    ShimScreenSnapshot snap = ShimGetScreenSnapshot();
    pthread_mutex_lock(&gHDRMetaMu);
    double effH = gLastEffHeadroom;
    double extEffH = gLastExtEffHeadroom;
    pthread_mutex_unlock(&gHDRMetaMu);

    char uBuf[48];
    if (tempAct) {
        snprintf(uBuf, sizeof(uBuf), "temporal_pt");
    } else if (uMode == ShimUpscaleAuto) {
        snprintf(uBuf, sizeof(uBuf), "auto->%s", ShimUpscaleModeName(resolvedU));
    } else {
        snprintf(uBuf, sizeof(uBuf), "%s", ShimUpscaleModeName(uMode));
    }
    const char *dName = (dMode == ShimExtDisplayTVOnly) ? "tv_only" :
                        (dMode == ShimExtDisplayMirror) ? "mirror" : "off";
    const char *fName = (fMode == ShimFrameGenForce2x) ? "2x_force" :
                        (fMode == ShimFrameGenAuto2x) ? "2x" : "off";
    const char *sName = tempAct ? "guest_temporal"
        : (scKind == 3 ? "metalfx+rcas"
        : (scKind == 4 ? "fallback+rcas"
        : (scKind == 5 ? "native+rcas"
        : (scKind == 1 ? "metalfx"
        : (scKind == 2 ? "fallback" : "none")))));
    const char *hName = ShimAutoHDRModeName(hMode);
    const char *tState = tempAct ? "active" : (tempPass ? "on" : "off");

    pthread_mutex_lock(&gPerfAdvMu);
    double gpuMsNow = gGpuMsEma;
    pthread_mutex_unlock(&gPerfAdvMu);
    int thermalNow = (int)NSProcessInfo.processInfo.thermalState;
    NSLog(@"SHIM ENHANCE upscale=%s(%lux%lu->%lux%lu scaler=%s rcas=%s temporal=%s) cap=%d fg=%s hdr=%s(%s profile=%s eff=%.2fx curEDR=%.2f potEDR=%.2f ext=%d mode=%s extEDR=%.2f/%.2f) mirror=%d(%uf extEff=%.2fx) render_fps=%.1f out_fps=%.1f hw_fps=%.1f p95=%.1fms gpu=%.1fms mid=%u fps_cap=%d p95_ms=%.2f jitter_ms=%.2f thermal=%d",
          uBuf, (unsigned long)gLastInW, (unsigned long)gLastInH,
          (unsigned long)gLastOutW, (unsigned long)gLastOutH,
          sName, ShimSharpnessModeName(sharpMode), tState,
          cMode, fName, hName, ShimAutoHDRStateName(hState), ShimPanelProfileName(profile),
          effH, snap.activeCurrentEDR, snap.activePotentialEDR, snap.activeIsExternal ? 1 : 0,
          dName, snap.extCurrentEDR, snap.extPotentialEDR,
          mirReady ? 1 : 0, mfMir, extEffH,
          rf / elapsed, of / elapsed, hwFps, p95Ms, gpuMsNow, mf,
          cMode, p95Ms, jitterMs, thermalNow);
}

__attribute__((visibility("default")))
void ShimEnhancerGetTelemetrySnapshot(int *outFpsCap, double *outP95Ms, double *outJitterMs) {
    if (outFpsCap) *outFpsCap = atomic_load_explicit(&gFrameCap, memory_order_acquire);
    double p95 = 0.0, jit = 0.0;
    double mediaNow = CACurrentMediaTime();
    pthread_mutex_lock(&gRingMu);
    (void)ShimTsRingFPS(&gHwPresentRing, mediaNow, 2.0, NULL, &p95);
    jit = ShimTsRingJitterMs(&gHwPresentRing, mediaNow, 2.0);
    pthread_mutex_unlock(&gRingMu);
    if (outP95Ms) *outP95Ms = p95;
    if (outJitterMs) *outJitterMs = jit;
}

// MARK: Per-Game Performance Profile & Non-Intrusive FPS Boost Advisor

__attribute__((visibility("default")))
void ShimEnhancerConfigureGame(NSString *gameId, NSString * _Nullable gameName, NSDictionary * _Nullable hardwareProfile) {
    int dem = 0;
    NSString *recGpu = @"";
    if ([hardwareProfile isKindOfClass:NSDictionary.class]) {
        id ds = hardwareProfile[@"demand_score"];
        if ([ds respondsToSelector:@selector(intValue)]) dem = [ds intValue];
        id rg = hardwareProfile[@"recommended_gpu"];
        if ([rg isKindOfClass:NSString.class]) recGpu = (NSString *)rg;
    }
    pthread_mutex_lock(&gPerfAdvMu);
    gActivePerfGameId = gameId.length ? [gameId copy] : nil;
    gSessionStartAbsTime = CFAbsoluteTimeGetCurrent();
    gLastAdvisorPollAbsTime = 0.0;
    gQualifyingBoostSamples = 0;
    gBoostPromptHandled = NO;
    gGpuMsEma = 0.0;
    snprintf(gSteamRecGpu, sizeof(gSteamRecGpu), "%s", recGpu.UTF8String ?: "");
    pthread_mutex_unlock(&gPerfAdvMu);
    atomic_store_explicit(&gSteamDemandScore, dem, memory_order_release);
    atomic_store_explicit(&gLastPostGpuUs, 0u, memory_order_relaxed);
    ShimEnhancerReloadSettings();

    ShimScreenSnapshot snap = ShimGetScreenSnapshot();
    unsigned tw = 2388, th = 1668;
    double thz = 120.0;
    ShimEffectiveTargetScreen(snap, &tw, &th, &thz, NULL);
    ShimDevicePerfProfile dev = shim_lookup_device_perf(snap.hwMachine, thz);
    int rawCap = atomic_load_explicit(&gFrameCapRawSetting, memory_order_acquire);
    int effCap = atomic_load_explicit(&gFrameCap, memory_order_acquire);
    NSLog(@"SHIM PERF PROFILE game=%@(%@) hw=%s soc=%s equiv=%s sustained=%.2f hz=%.0f steam_demand=%d(%s) cap_setting=%s effective_cap=%d",
          gameId ?: @"-", gameName ?: @"-", snap.hwMachine, dev.socName, dev.gpuEquiv,
          dev.sustainedFactor, thz, dem, gSteamRecGpu[0] ? gSteamRecGpu : "unknown",
          ShimFrameCapRawName(rawCap), effCap);
}

__attribute__((visibility("default")))
void ShimEnhancerSetGameFrameCap(int cap) {
    NSString *capStr = @(cap).stringValue;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    pthread_mutex_lock(&gPerfAdvMu);
    NSString *gid = gActivePerfGameId;
    gBoostPromptHandled = YES;
    pthread_mutex_unlock(&gPerfAdvMu);

    if (gid.length > 0) {
        NSMutableDictionary *map = [[ud dictionaryForKey:@"MCPerGameFrameCaps"] mutableCopy] ?: [NSMutableDictionary new];
        map[gid] = capStr;
        [ud setObject:map forKey:@"MCPerGameFrameCaps"];
    } else {
        [ud setObject:capStr forKey:@"MCFrameCap"];
    }
    [ud synchronize];
    ShimEnhancerReloadSettings();
    NSLog(@"SHIM PERF ADVISOR switched cap -> %d FPS (game=%@)", cap, gid ?: @"global");
}

__attribute__((visibility("default")))
void ShimEnhancerDismissFpsSuggestion(void) {
    pthread_mutex_lock(&gPerfAdvMu);
    gBoostPromptHandled = YES;
    pthread_mutex_unlock(&gPerfAdvMu);
}

__attribute__((visibility("default")))
int ShimEnhancerPollFpsUpgradeSuggestion(int *outPrimaryCap,
                                         int *outSecondaryCap,
                                         double *outGpuMs,
                                         char *outHintBuf,
                                         size_t hintBufLen) {
    if (outPrimaryCap) *outPrimaryCap = 0;
    if (outSecondaryCap) *outSecondaryCap = 0;
    if (outGpuMs) *outGpuMs = 0.0;
    if (outHintBuf && hintBufLen > 0) outHintBuf[0] = '\0';

    int rawCap = atomic_load_explicit(&gFrameCapRawSetting, memory_order_acquire);
    int effCap = atomic_load_explicit(&gFrameCap, memory_order_acquire);
    if (rawCap != -1 || (effCap != 60 && effCap != 80)) {
        return 0;
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    pthread_mutex_lock(&gPerfAdvMu);
    if (gSessionStartAbsTime <= 0.0) {
        gSessionStartAbsTime = now;
        pthread_mutex_unlock(&gPerfAdvMu);
        return 0;
    }
    if (gBoostPromptHandled || (now - gSessionStartAbsTime) < 22.0) {
        pthread_mutex_unlock(&gPerfAdvMu);
        return 0;
    }
    if (gLastAdvisorPollAbsTime > 0.0 && (now - gLastAdvisorPollAbsTime) < 0.85) {
        pthread_mutex_unlock(&gPerfAdvMu);
        return 0;
    }
    gLastAdvisorPollAbsTime = now;
    double gpuMs = gGpuMsEma;
    pthread_mutex_unlock(&gPerfAdvMu);

    double mediaNow = CACurrentMediaTime();
    double rFps = 0.0, p95Ms = 0.0;
    pthread_mutex_lock(&gRingMu);
    rFps = ShimTsRingFPS(&gRenderRing, mediaNow, 2.0, NULL, NULL);
    (void)ShimTsRingFPS(&gHwPresentRing, mediaNow, 2.0, NULL, &p95Ms);
    pthread_mutex_unlock(&gRingMu);

    ShimEnhStatsSnap st = {0};
    if (ShimGetStatsSnapshot) ShimGetStatsSnapshot(&st);
    int thermal = (int)NSProcessInfo.processInfo.thermalState;
    int lowPower = NSProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0;

    ShimScreenSnapshot snap = ShimGetScreenSnapshot();
    unsigned tw = 2388, th = 1668;
    double thz = 120.0;
    ShimEffectiveTargetScreen(snap, &tw, &th, &thz, NULL);
    ShimDevicePerfProfile dev = shim_lookup_device_perf(snap.hwMachine, thz);
    int steamDem = atomic_load_explicit(&gSteamDemandScore, memory_order_acquire);

    int priCap = 0, secCap = 0;
    int ok = shim_evaluate_runtime_fps_upgrade(&dev, thz, effCap, steamDem,
                                               rFps, gpuMs, p95Ms, st.cpuPercent,
                                               thermal, lowPower, &priCap, &secCap);
    pthread_mutex_lock(&gPerfAdvMu);
    if (gBoostPromptHandled) {
        pthread_mutex_unlock(&gPerfAdvMu);
        return 0;
    }
    if (ok) {
        gQualifyingBoostSamples++;
        if (gQualifyingBoostSamples >= 8 && priCap > effCap) {
            gBoostPromptHandled = YES;
            pthread_mutex_unlock(&gPerfAdvMu);
            if (outPrimaryCap) *outPrimaryCap = priCap;
            if (outSecondaryCap) *outSecondaryCap = secCap;
            if (outGpuMs) *outGpuMs = gpuMs;
            if (outHintBuf && hintBufLen > 0) {
                if (gpuMs > 0.05) {
                    snprintf(outHintBuf, hintBufLen, "GPU %.1fms · %.0f FPS", gpuMs, rFps);
                } else {
                    snprintf(outHintBuf, hintBufLen, "CPU %.0f%% · %.0f FPS", st.cpuPercent, rFps);
                }
            }
            NSLog(@"SHIM PERF ADVISOR triggered upgrade prompt: current=%d -> primary=%d secondary=%d (gpu=%.1fms cpu=%.0f%% fps=%.1f p95=%.1fms)",
                  effCap, priCap, secCap, gpuMs, st.cpuPercent, rFps, p95Ms);
            return 1;
        }
    } else if (gQualifyingBoostSamples > 0) {
        gQualifyingBoostSamples--;
    }
    pthread_mutex_unlock(&gPerfAdvMu);
    return 0;
}

typedef struct {
    BOOL dispatch;
    id<MTLDevice> dev;
    id<MTLTexture> stageTex;
    uint64_t waitSeq;
    BOOL guestNativeHDR;
    double reqTime;
} ShimMirrorStageTicket;

static void ShimRunMirrorQueueJob(id<MTLDevice> dev,
                                  id<MTLTexture> stageTex,
                                  uint64_t waitSeq,
                                  BOOL guestNativeHDR,
                                  double reqTime) {
    if (!dev || !stageTex || ShimBgGateIsBlocked() || !gPSO_AutoHDRMirror) {
        atomic_store_explicit(&gExtMirrorBusy, false, memory_order_release);
        return;
    }
    if (atomic_load_explicit(&gExtDisplayMode, memory_order_acquire) != ShimExtDisplayMirror) {
        atomic_store_explicit(&gExtMirrorBusy, false, memory_order_release);
        return;
    }
    pthread_mutex_lock(&gExtMirrorMu);
    CAMetalLayer *mLayer = gExtMirrorLayer;
    pthread_mutex_unlock(&gExtMirrorMu);
    if (!mLayer) {
        atomic_store_explicit(&gExtMirrorBusy, false, memory_order_release);
        return;
    }

    CGSize mSize = ((CGSize (*)(id, SEL))gOrigGetDrawableSize)(mLayer, @selector(drawableSize));
    if (mSize.width < 64.0 || mSize.height < 64.0) {
        atomic_store_explicit(&gExtMirrorBusy, false, memory_order_release);
        return;
    }

    ShimScreenSnapshot snap = ShimGetScreenSnapshot();
    int hMode = atomic_load_explicit(&gAutoHDRMode, memory_order_acquire);
    double extPot = snap.extPotentialEDR;
    double extCur = snap.extCurrentEDR;
    const char *fExt = getenv("SHIM_FORCE_EXT_EDR");
    BOOL forceExtEDR = (fExt && fExt[0] && fExt[0] != '0');
    ShimAutoHDRParams extHdrParams = {0, ShimAutoHDRAlgoNHDR, 1.0f, 0.0f, 0.0f, 1.0f, 1.0f, 0.0f, 0.0f};
    if (hMode != ShimAutoHDROff && !guestNativeHDR) {
        if (extPot > 1.05) {
            extHdrParams = ShimComputeAutoHDRParams(hMode, ShimPanelExternalHDR, extPot, extCur);
        } else if (forceExtEDR) {
            extHdrParams = ShimComputeAutoHDRParams(hMode, ShimPanelExternalHDR, 3.5, 3.5);
        }
    }
    BOOL wantExtEDR = ((extPot > 1.05) || forceExtEDR) && (hMode != ShimAutoHDROff || guestNativeHDR);
    MTLPixelFormat targetFmt = wantExtEDR ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm;

    static __weak CAMetalLayer *sLastMirrorLayer = nil;
    static MTLPixelFormat sLastMirrorFmt = MTLPixelFormatInvalid;
    static BOOL sLastMirrorEDR = NO;
    if (sLastMirrorLayer != mLayer || sLastMirrorFmt != targetFmt || sLastMirrorEDR != wantExtEDR) {
        sLastMirrorLayer = mLayer;
        sLastMirrorFmt = targetFmt;
        sLastMirrorEDR = wantExtEDR;
        if (gOrigSetPixelFormat) {
            ((void (*)(id, SEL, MTLPixelFormat))gOrigSetPixelFormat)(mLayer, @selector(setPixelFormat:), targetFmt);
        }
        if (gOrigSetWantsEDR) {
            ((void (*)(id, SEL, BOOL))gOrigSetWantsEDR)(mLayer, @selector(setWantsExtendedDynamicRangeContent:), wantExtEDR);
        }
        if (gOrigSetColorspace) {
            CGColorSpaceRef cs = wantExtEDR ? ShimExtendedLinearSRGBColorspace() : NULL;
            ((void (*)(id, SEL, CGColorSpaceRef))gOrigSetColorspace)(mLayer, @selector(setColorspace:), cs);
        }
    }

    id<CAMetalDrawable> dMir = ((id (*)(id, SEL))gOrigNextDrawable)(mLayer, @selector(nextDrawable));
    if (!dMir || !dMir.texture) {
        atomic_store_explicit(&gExtMirrorBusy, false, memory_order_release);
        return;
    }

    if (!gExtMirrorCmdQueue || gExtMirrorCmdQueue.device != dev) {
        gExtMirrorCmdQueue = [dev newCommandQueue];
    }
    id<MTLCommandBuffer> cbM = [gExtMirrorCmdQueue commandBuffer];
    if (!cbM) {
        atomic_store_explicit(&gExtMirrorBusy, false, memory_order_release);
        return;
    }
    if (gExtMirrorSyncEvent && waitSeq > 0 && cbM.device == gExtMirrorSyncEvent.device) {
        [cbM encodeWaitForEvent:gExtMirrorSyncEvent value:waitSeq];
    }

    BOOL dstIsLinear = ShimIsHDRDrawableFormat(dMir.texture.pixelFormat);
    BOOL engaged = (extHdrParams.engaged && dstIsLinear);
    pthread_mutex_lock(&gHDRMetaMu);
    gLastExtEffHeadroom = engaged ? (double)extHdrParams.headroom : 1.0;
    pthread_mutex_unlock(&gHDRMetaMu);
    ShimAutoHDRUniforms u;
    u.k1 = engaged ? extHdrParams.k1 : 1.0f;
    u.k2 = engaged ? extHdrParams.k2 : 0.0f;
    u.k3 = engaged ? extHdrParams.k3 : 0.0f;
    u.p = engaged ? extHdrParams.p : 1.0f;
    u.headroom = engaged ? extHdrParams.headroom : 1.0f;
    u.shoulder = engaged ? extHdrParams.shoulder : 0.0f;
    MTLPixelFormat sf = stageTex.pixelFormat;
    u.inputIsLinear = dstIsLinear
        ? ((sf == MTLPixelFormatBGRA8Unorm_sRGB || sf == MTLPixelFormatRGBA8Unorm_sRGB || sf == MTLPixelFormatRGBA16Float) ? 1u : 0u)
        : 1u;
    u.engaged = engaged ? 1u : 0u;
    u.algo = engaged ? (uint32_t)extHdrParams.algo : 0u;
    u.satBoost = engaged ? extHdrParams.satBoost : 0.0f;
    int dbMode = atomic_load_explicit(&gDebandMode, memory_order_acquire);
    u.debandMode = (engaged && ShimIs8BitColorFormat(sf)) ? (uint32_t)dbMode : 0u;
    MTLPixelFormat dfMir = dMir.texture.pixelFormat;
    u.outputPQ = (dfMir == MTLPixelFormatBGR10A2Unorm) ? 1u
        : ((dfMir == MTLPixelFormatBGRA8Unorm || dfMir == MTLPixelFormatRGBA8Unorm) ? 2u : 0u);

    id<MTLComputeCommandEncoder> ceM = [cbM computeCommandEncoder];
    [ceM setComputePipelineState:gPSO_AutoHDRMirror];
    [ceM setTexture:stageTex atIndex:0];
    [ceM setTexture:dMir.texture atIndex:1];
    [ceM setBytes:&u length:sizeof(u) atIndex:0];
    ShimDispatch2D(ceM, gPSO_AutoHDRMirror, dMir.texture.width, dMir.texture.height);
    [ceM endEncoding];

    [cbM addCompletedHandler:^(__unused id<MTLCommandBuffer> b) {
        atomic_store_explicit(&gExtMirrorBusy, false, memory_order_release);
    }];

    ShimCBHook *hkM = ShimHookForCB(cbM);
    if (hkM && hkM->present) {
        ((void (*)(id, SEL, id))hkM->present)(cbM, @selector(presentDrawable:), dMir);
    } else {
        [cbM presentDrawable:dMir];
    }
    if (hkM && hkM->commit) ((void (*)(id, SEL))hkM->commit)(cbM, @selector(commit));
    else [cbM commit];

    gLastMirrorPresentTime = reqTime;
    atomic_fetch_add(&gMirrorFrames, 1);

    void (^notifyBlk)(BOOL) = nil;
    pthread_mutex_lock(&gExtMirrorMu);
    if (!gExtMirrorLastActiveNotified) {
        gExtMirrorLastActiveNotified = YES;
        notifyBlk = gExtMirrorActivityBlock;
    }
    pthread_mutex_unlock(&gExtMirrorMu);
    if (notifyBlk) {
        dispatch_async(dispatch_get_main_queue(), ^{ notifyBlk(YES); });
    }
}

static ShimMirrorStageTicket ShimEncodeExternalMirrorStage(id<MTLDevice> dev,
                                                           id<MTLCommandBuffer> srcCB,
                                                           id<MTLTexture> srcTex,
                                                           BOOL guestNativeHDR) {
    ShimMirrorStageTicket ticket = {NO, nil, nil, 0, NO, 0.0};
    if (!dev || !srcCB || !srcTex || ShimBgGateIsBlocked() || !gPSO_AutoHDRMirror || !gExtMirrorQueue) {
        return ticket;
    }
    if (!ShimIsExternalMirrorOutputReady()) return ticket;

    ShimScreenSnapshot snap = ShimGetScreenSnapshot();
    double extHz = (snap.extMaxHz >= 24.0) ? snap.extMaxHz : 60.0;
    double now = CACurrentMediaTime();
    double minDt = (1.0 / extHz) * 0.85;
    if (gLastMirrorPresentTime > 0.0 && (now - gLastMirrorPresentTime) < minDt) {
        return ticket;
    }

    bool expected = false;
    if (!atomic_compare_exchange_strong_explicit(&gExtMirrorBusy, &expected, true,
                                                 memory_order_acq_rel, memory_order_acquire)) {
        return ticket;
    }

    if (!gExtMirrorSyncEvent || gExtMirrorSyncEvent.device != dev) {
        gExtMirrorSyncEvent = [dev newEvent];
    }
    if (!gExtMirrorStageTex ||
        gExtMirrorStageTex.device != dev ||
        gExtMirrorStageTex.width != srcTex.width ||
        gExtMirrorStageTex.height != srcTex.height ||
        gExtMirrorStageTex.pixelFormat != srcTex.pixelFormat) {
        MTLTextureUsage u = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        gExtMirrorStageTex = ShimMakePrivateTex(dev, srcTex.pixelFormat, srcTex.width, srcTex.height, u);
    }
    if (!gExtMirrorSyncEvent || !gExtMirrorStageTex) {
        atomic_store_explicit(&gExtMirrorBusy, false, memory_order_release);
        return ticket;
    }

    id<MTLBlitCommandEncoder> blit = [srcCB blitCommandEncoder];
    if (!blit) {
        atomic_store_explicit(&gExtMirrorBusy, false, memory_order_release);
        return ticket;
    }
    [blit copyFromTexture:srcTex toTexture:gExtMirrorStageTex];
    [blit endEncoding];

    uint64_t seq = atomic_fetch_add_explicit(&gExtMirrorSyncSeq, 1, memory_order_relaxed) + 1;
    [srcCB encodeSignalEvent:gExtMirrorSyncEvent value:seq];

    ticket.dispatch = YES;
    ticket.dev = dev;
    ticket.stageTex = gExtMirrorStageTex;
    ticket.waitSeq = seq;
    ticket.guestNativeHDR = guestNativeHDR;
    ticket.reqTime = now;
    return ticket;
}

static void ShimDispatchExternalMirrorTicket(ShimMirrorStageTicket ticket) {
    if (!ticket.dispatch) return;
    id<MTLDevice> dev = ticket.dev;
    id<MTLTexture> stageTex = ticket.stageTex;
    uint64_t waitSeq = ticket.waitSeq;
    BOOL guestHDR = ticket.guestNativeHDR;
    double reqTime = ticket.reqTime;
    dispatch_async(gExtMirrorQueue, ^{
        ShimRunMirrorQueueJob(dev, stageTex, waitSeq, guestHDR, reqTime);
    });
}

static void ShimRunPresentJob(ShimPendingPresent *pending, uint64_t waitVal) {
    ShimProxyDrawable *proxy = pending.proxy;
    CAMetalLayer *layer = proxy.layer;
    id<MTLTexture> inTex = proxy.texture;
    id<MTLTexture> inRaw = proxy.rawTexture ?: inTex;
    if (!layer || !inTex || ShimBgGateIsBlocked()) {
        [proxy markConsumed];
        return;
    }

    id<MTLDevice> dev = layer.device ?: inTex.device;
    ShimLayerState *st = ShimStateForLayer(layer);
    if (!dev || !st) {
        [proxy markConsumed];
        return;
    }

    id<MTLCommandQueue> pq = nil;
    pthread_mutex_lock(&st->mu);
    if (!st->presentQueue) st->presentQueue = [dev newCommandQueue];
    pq = st->presentQueue;
    pthread_mutex_unlock(&st->mu);

    id<MTLCommandBuffer> cb1 = [pq commandBuffer];
    if (!cb1) {
        [proxy markConsumed];
        return;
    }

    id<MTLEvent> ev = nil;
    pthread_mutex_lock(&gSyncMu);
    ev = gSyncEvent;
    pthread_mutex_unlock(&gSyncMu);
    if (ev && waitVal > 0 && cb1.device == ev.device) {
        [cb1 encodeWaitForEvent:ev value:waitVal];
    }

    // Single-owner serialized acquisition of CAMetalDrawable d1.
    id<CAMetalDrawable> d1 = ((id (*)(id, SEL))gOrigNextDrawable)(layer, @selector(nextDrawable));
    if (!d1 || !d1.texture || ShimBgGateIsBlocked()) {
        if (!ShimBgGateIsBlocked()) {
            atomic_fetch_add_explicit(&gDroppedRealFrames, 1ULL, memory_order_relaxed);
        }
        [proxy markConsumed];
        return;
    }

    NSUInteger inW = inTex.width, inH = inTex.height;
    NSUInteger outW = d1.texture.width, outH = d1.texture.height;
    MTLPixelFormat inFmt = inTex.pixelFormat;
    MTLPixelFormat stageFmt = inFmt;
    MTLPixelFormat inWorkFmt = ShimNonSRGBFormat(inFmt);
    MTLPixelFormat stageWorkFmt = inWorkFmt;
    gLastInW = inW; gLastInH = inH; gLastOutW = outW; gLastOutH = outH;

    int fgMode = atomic_load_explicit(&gFrameGenMode, memory_order_acquire);
    int cap = atomic_load_explicit(&gFrameCap, memory_order_acquire);
    BOOL needUpscale = (inW != outW || inH != outH);

    int hdrProfile = ShimPanelUnknown;
    BOOL guestNativeHDR = NO;
    int hdrState = ShimAutoHDRStateOff;
    BOOL usingPQ10Bit = (d1.texture.pixelFormat == MTLPixelFormatBGR10A2Unorm);
    ShimAutoHDRParams hdrParams = ShimEvaluateAutoHDRForLayer(st, layer, usingPQ10Bit, NULL, &hdrProfile, &guestNativeHDR, &hdrState);
    if (hdrParams.engaged && !ShimIsHDRDrawableFormat(d1.texture.pixelFormat)) {
        hdrParams.engaged = 0;
        hdrState = ShimAutoHDRStateSDRBypass;
    }
    atomic_store_explicit(&gLastAutoHDRState, hdrState, memory_order_relaxed);
    atomic_store_explicit(&gLastPanelProfile, hdrProfile, memory_order_relaxed);
    atomic_store_explicit(&gLastGuestFmt, (unsigned int)inFmt, memory_order_relaxed);
    atomic_store_explicit(&gLastOutFmt, (unsigned int)d1.texture.pixelFormat, memory_order_relaxed);
    pthread_mutex_lock(&gHDRMetaMu);
    gLastEffHeadroom = hdrParams.engaged ? (double)hdrParams.headroom : 1.0;
    pthread_mutex_unlock(&gHDRMetaMu);

    ShimEnsureEnhancerPipelines(dev);

    pthread_mutex_lock(&st->mu);

    // Stage 2 decision & Auto-2x warmup / exit probe using render submission timestamp.
    CFTimeInterval now = (pending.submitTime > 0.0) ? pending.submitTime : CACurrentMediaTime();
    double dt = (st->lastPresentTime > 0) ? (now - st->lastPresentTime) : gVsync;
    if (st->firstFrameTime == 0 || dt > 0.25) {
        st->firstFrameTime = now;
        st->hasPrevFrame = NO;
        st->stableSlowFrames = 0;
        st->probeCountdown = 0;
        st->probeRemaining = 0;
        st->autoActive = NO;
        st->emaFrameDt = (cap > 0) ? (1.0 / (double)cap) : gVsync;
    } else if (dt > 0.002 && dt < 0.12) {
        st->emaFrameDt = st->emaFrameDt * 0.85 + dt * 0.15;
        double effHz = ShimEffectiveDisplayHz(gMaxHz);
        BOOL thermalOrPowerCap = NSProcessInfo.processInfo.isLowPowerModeEnabled ||
                                 (NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateSerious);
        if (cap == 0 && fgMode == ShimFrameGenAuto2x) {
            if (thermalOrPowerCap) {
                if (st->autoActive) {
                    st->autoActive = NO;
                    st->stableSlowFrames = 0;
                    st->probeCountdown = 0;
                    st->probeRemaining = 0;
                    NSLog(@"SHIM ENHANCE auto-2x paused (thermal/low-power guard)");
                }
            } else {
                double slowThresh = (effHz >= 100.0) ? 0.0138 : 0.028; // <= ~72.5 FPS on 120Hz, <= ~35 FPS on 60Hz
                if (now - st->firstFrameTime >= 5.0) {
                    if (st->emaFrameDt >= slowThresh) {
                        if (st->stableSlowFrames < 1000) st->stableSlowFrames++;
                        if (st->stableSlowFrames >= 45 && !st->autoActive) {
                            st->autoActive = YES;
                            st->probeCountdown = 180;
                        }
                    } else {
                        st->stableSlowFrames = 0;
                        if (st->emaFrameDt < (effHz >= 100.0 ? 0.0112 : 0.024)) st->autoActive = NO;
                    }
                }
            }
            if (st->autoActive) {
                double rFpsNow = 0.0, hwFpsNow = 0.0;
                pthread_mutex_lock(&gRingMu);
                rFpsNow = ShimTsRingFPS(&gRenderRing, now, 1.5, NULL, NULL);
                hwFpsNow = ShimTsRingFPS(&gHwPresentRing, now, 1.5, NULL, NULL);
                pthread_mutex_unlock(&gRingMu);
                if (hwFpsNow > 10.0 && hwFpsNow <= 65.0 && rFpsNow > 5.0 && rFpsNow < 38.0) {
                    st->autoActive = NO;
                    st->stableSlowFrames = 0;
                    st->probeCountdown = 0;
                    st->probeRemaining = 0;
                    NSLog(@"SHIM ENHANCE auto-2x paused (60Hz ceiling guard: render=%.1f hw=%.1f)", rFpsNow, hwFpsNow);
                } else if (hwFpsNow >= 68.0 && hwFpsNow <= 85.0) {
                    st->autoActive = NO;
                    st->stableSlowFrames = 0;
                    st->probeCountdown = 0;
                    st->probeRemaining = 0;
                    NSLog(@"SHIM ENHANCE auto-2x paused (80Hz ceiling guard: render=%.1f hw=%.1f)", rFpsNow, hwFpsNow);
                } else if (st->probeRemaining > 0) {
                    st->probeRemaining--;
                } else if (st->probeCountdown > 0) {
                    st->probeCountdown--;
                    if (st->probeCountdown == 0) {
                        st->probeRemaining = 8;
                        st->probeCountdown = 180;
                    }
                }
            }
        }
    }
    st->lastPresentTime = now;

    BOOL computeOk = (gPSO_LumaDown4 && gPSO_FlowEst && gPSO_FlowSmooth && gPSO_SynthMid);
    // Load-shed intermediate frame only when >= 3 jobs are queued (all proxy slots saturated);
    // >= 2 caused steady 30 FPS + 2x FG VSync backpressure to drop every second mid-frame (locking to 45 FPS).
    BOOL queueBusy = atomic_load_explicit(&gPendingPresentJobs, memory_order_relaxed) >= 3;
    BOOL probing = (cap == 0 && fgMode == ShimFrameGenAuto2x && st->probeRemaining > 0);
    double ceilingFpsNow = 0.0;
    double renderFpsNow = 0.0;
    if (fgMode != ShimFrameGenOff && cap != 80) {
        pthread_mutex_lock(&gRingMu);
        ceilingFpsNow = ShimTsRingFPS(&gHwPresentRing, now, 1.5, NULL, NULL);
        renderFpsNow = ShimTsRingFPS(&gRenderRing, now, 1.5, NULL, NULL);
        pthread_mutex_unlock(&gRingMu);
    }
    BOOL ceiling80Hit = (cap == 80) ||
                        (cap == 0 && ceilingFpsNow >= 68.0 && ceilingFpsNow <= 85.0) ||
                        (cap == 60 && ceilingFpsNow >= 68.0 && ceilingFpsNow <= 85.0 && renderFpsNow <= 52.0);
    BOOL capMatchesRefresh = (cap > 0 && (double)cap >= gMaxHz - 2.0) || ceiling80Hit;
    BOOL wantMid = !capMatchesRefresh && (fgMode != ShimFrameGenOff) && !probing &&
                   (fgMode == ShimFrameGenForce2x || cap > 0 || st->autoActive);
    BOOL needLuma = (fgMode != ShimFrameGenOff) && computeOk &&
                    (wantMid || st->stableSlowFrames >= 35);

    // Prepare MetalFX spatial scaler once per resolution/format configuration.
    int sharpMode = atomic_load_explicit(&gSharpnessMode, memory_order_acquire);
    BOOL tempAct = ShimIsGuestTemporalPassthroughActive();
    BOOL wantRCAS = (gPSO_RCAS != nil) &&
                    ((needUpscale && sharpMode != ShimSharpnessOff) ||
                     (!needUpscale && sharpMode == ShimSharpnessHigh && !tempAct));
#if !TARGET_OS_SIMULATOR
    id<MTLFXSpatialScaler> scaler = nil;
    if (needUpscale) {
        if (st->scInW != inW || st->scInH != inH || st->scOutW != outW ||
            st->scOutH != outH || st->scInFmt != inWorkFmt || st->scOutFmt != stageWorkFmt) {
            st->spatialScaler = nil;
            st->scalerAttempted = NO;
            st->scInW = inW; st->scInH = inH; st->scOutW = outW; st->scOutH = outH;
            st->scInFmt = inWorkFmt; st->scOutFmt = stageWorkFmt;
        }
        if (!st->scalerAttempted) {
            st->scalerAttempted = YES;
            if ([MTLFXSpatialScalerDescriptor supportsDevice:dev]) {
                MTLFXSpatialScalerDescriptor *desc = [MTLFXSpatialScalerDescriptor new];
                desc.colorTextureFormat = inWorkFmt;
                desc.outputTextureFormat = stageWorkFmt;
                desc.inputWidth = inW;
                desc.inputHeight = inH;
                desc.outputWidth = outW;
                desc.outputHeight = outH;
                desc.colorProcessingMode = ShimColorModeForFormat(inWorkFmt);
                st->spatialScaler = [desc newSpatialScalerWithDevice:dev];
                if (!st->spatialScaler) {
                    NSLog(@"SHIM ENHANCE MetalFX Spatial returned nil for %lux%lu fmt=%lu->%lu; using compute fallback",
                          (unsigned long)inW, (unsigned long)inH, (unsigned long)inWorkFmt, (unsigned long)stageWorkFmt);
                }
            }
        }
        scaler = st->spatialScaler;
    }
#else
    id scaler = nil;
    (void)scaler;
#endif

    // Prepare 3-color working ring + mid + luma/flow textures when needed (in guest SDR format).
    BOOL needCurrColor = needUpscale || needLuma || wantRCAS;
    NSUInteger lw = MAX(16, outW / 4), lh = MAX(16, outH / 4);
    NSUInteger fw = MAX(4, lw / 8), fh = MAX(4, lh / 8);

    MTLTextureUsage fullUsage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
#if !TARGET_OS_SIMULATOR
    if (scaler) fullUsage |= scaler.outputTextureUsage;
#endif

    if (needCurrColor && (!st->currColor || st->fullW != outW || st->fullH != outH || st->fullFmt != stageFmt)) {
        st->currColor = ShimMakePrivateTex(dev, stageWorkFmt, outW, outH, fullUsage);
        st->currColorView = (stageWorkFmt == stageFmt) ? st->currColor : [st->currColor newTextureViewWithPixelFormat:stageFmt];
        st->upscaleTmp = nil;
        if (fgMode != ShimFrameGenOff) {
            st->prevColor = ShimMakePrivateTex(dev, stageWorkFmt, outW, outH, fullUsage);
            st->prevColorView = (stageWorkFmt == stageFmt) ? st->prevColor : [st->prevColor newTextureViewWithPixelFormat:stageFmt];
            st->spareColor = ShimMakePrivateTex(dev, stageWorkFmt, outW, outH, fullUsage);
            st->spareColorView = (stageWorkFmt == stageFmt) ? st->spareColor : [st->spareColor newTextureViewWithPixelFormat:stageFmt];
            st->midColor = ShimMakePrivateTex(dev, stageWorkFmt, outW, outH, fullUsage);
            st->midColorView = (stageWorkFmt == stageFmt) ? st->midColor : [st->midColor newTextureViewWithPixelFormat:stageFmt];
            MTLTextureUsage lumaUsage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            st->currLuma = ShimMakePrivateTex(dev, MTLPixelFormatR16Float, lw, lh, lumaUsage);
            st->prevLuma = ShimMakePrivateTex(dev, MTLPixelFormatR16Float, lw, lh, lumaUsage);
            st->flowRaw = ShimMakePrivateTex(dev, MTLPixelFormatRG16Float, fw, fh, lumaUsage);
            st->flowSmooth = ShimMakePrivateTex(dev, MTLPixelFormatRG16Float, fw, fh, lumaUsage);
        } else {
            st->prevColor = nil; st->prevColorView = nil;
            st->spareColor = nil; st->spareColorView = nil;
            st->midColor = nil; st->midColorView = nil;
        }
        st->fullW = outW; st->fullH = outH; st->fullFmt = stageFmt;
        st->hasPrevFrame = NO;
    } else if (fgMode != ShimFrameGenOff && (!st->prevColor || !st->spareColor || !st->midColor)) {
        MTLTextureUsage lumaUsage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        st->prevColor = ShimMakePrivateTex(dev, stageWorkFmt, outW, outH, fullUsage);
        st->prevColorView = (stageWorkFmt == stageFmt) ? st->prevColor : [st->prevColor newTextureViewWithPixelFormat:stageFmt];
        st->spareColor = ShimMakePrivateTex(dev, stageWorkFmt, outW, outH, fullUsage);
        st->spareColorView = (stageWorkFmt == stageFmt) ? st->spareColor : [st->spareColor newTextureViewWithPixelFormat:stageFmt];
        st->midColor = ShimMakePrivateTex(dev, stageWorkFmt, outW, outH, fullUsage);
        st->midColorView = (stageWorkFmt == stageFmt) ? st->midColor : [st->midColor newTextureViewWithPixelFormat:stageFmt];
        st->currLuma = ShimMakePrivateTex(dev, MTLPixelFormatR16Float, lw, lh, lumaUsage);
        st->prevLuma = ShimMakePrivateTex(dev, MTLPixelFormatR16Float, lw, lh, lumaUsage);
        st->flowRaw = ShimMakePrivateTex(dev, MTLPixelFormatRG16Float, fw, fh, lumaUsage);
        st->flowSmooth = ShimMakePrivateTex(dev, MTLPixelFormatRG16Float, fw, fh, lumaUsage);
        st->hasPrevFrame = NO;
    }
    if (needUpscale && wantRCAS &&
        (!st->upscaleTmp || st->upscaleTmp.width != outW || st->upscaleTmp.height != outH ||
         st->upscaleTmp.pixelFormat != stageWorkFmt)) {
        st->upscaleTmp = ShimMakePrivateTex(dev, stageWorkFmt, outW, outH, fullUsage);
    }

    // Stage 1: Produce native-resolution st->currColor from inRaw (+ optional AMD RCAS pass).
    id<MTLTexture> dstTex = needCurrColor ? st->currColor : nil;
    BOOL rcasAllocated = (needUpscale && wantRCAS && st->upscaleTmp != nil);
    if (needUpscale && dstTex) {
        id<MTLTexture> scaleOut = rcasAllocated ? st->upscaleTmp : dstTex;
        int scKindUsed = 0;
#if !TARGET_OS_SIMULATOR
        if (scaler) {
            scaler.colorTexture = inRaw;
            scaler.inputContentWidth = inW;
            scaler.inputContentHeight = inH;
            scaler.outputTexture = scaleOut;
            [scaler encodeToCommandBuffer:cb1];
            scKindUsed = 1;
        } else if (gPSO_Upscale) {
            id<MTLComputeCommandEncoder> ce = [cb1 computeCommandEncoder];
            [ce setTexture:inRaw atIndex:0];
            [ce setTexture:scaleOut atIndex:1];
            ShimDispatch2D(ce, gPSO_Upscale, outW, outH);
            [ce endEncoding];
            scKindUsed = 2;
        }
#else
        if (gPSO_Upscale) {
            id<MTLComputeCommandEncoder> ce = [cb1 computeCommandEncoder];
            [ce setTexture:inRaw atIndex:0];
            [ce setTexture:scaleOut atIndex:1];
            ShimDispatch2D(ce, gPSO_Upscale, outW, outH);
            [ce endEncoding];
            scKindUsed = 2;
        }
#endif
        if (rcasAllocated && scKindUsed > 0) {
            ShimRCASUniforms ru = {
                (sharpMode == ShimSharpnessHigh) ? 0.65f : 0.40f,
                (stageWorkFmt == MTLPixelFormatRGBA16Float) ? 1u : 0u
            };
            id<MTLComputeCommandEncoder> ceR = [cb1 computeCommandEncoder];
            [ceR setComputePipelineState:gPSO_RCAS];
            [ceR setTexture:scaleOut atIndex:0];
            [ceR setTexture:dstTex atIndex:1];
            [ceR setBytes:&ru length:sizeof(ru) atIndex:0];
            ShimDispatch2D(ceR, gPSO_RCAS, outW, outH);
            [ceR endEncoding];
            scKindUsed = (scKindUsed == 1) ? 3 : 4;
        }
        atomic_store_explicit(&gUsedMetalFX, scKindUsed, memory_order_relaxed);
    } else if (wantRCAS && dstTex) {
        ShimRCASUniforms ru = {
            0.45f,
            (stageWorkFmt == MTLPixelFormatRGBA16Float) ? 1u : 0u
        };
        id<MTLComputeCommandEncoder> ceR = [cb1 computeCommandEncoder];
        [ceR setComputePipelineState:gPSO_RCAS];
        [ceR setTexture:inRaw atIndex:0];
        [ceR setTexture:dstTex atIndex:1];
        [ceR setBytes:&ru length:sizeof(ru) atIndex:0];
        ShimDispatch2D(ceR, gPSO_RCAS, outW, outH);
        [ceR endEncoding];
        atomic_store_explicit(&gUsedMetalFX, 5, memory_order_relaxed);
    } else if (needLuma && dstTex) {
        id<MTLBlitCommandEncoder> blit = [cb1 blitCommandEncoder];
        [blit copyFromTexture:inRaw toTexture:dstTex];
        [blit endEncoding];
        atomic_store_explicit(&gUsedMetalFX, 0, memory_order_relaxed);
    } else {
        atomic_store_explicit(&gUsedMetalFX, 0, memory_order_relaxed);
    }

    id<MTLTexture> realSrcCheck = st->currColorView ?: st->currColor;
    BOOL canConvertFmt = (realSrcCheck && d1.texture.pixelFormat == realSrcCheck.pixelFormat) || (gPSO_AutoHDR != nil);
    BOOL emitMid = wantMid && !queueBusy && computeOk && canConvertFmt && st->hasPrevFrame &&
                   st->prevColor && st->midColor && st->currLuma && st->prevLuma;
    double outMinDur = ShimOutputMinDuration(cap, emitMid, st->emaFrameDt, gMaxHz);

    if (needLuma && st->currColor && st->currLuma) {
        id<MTLComputeCommandEncoder> ce = [cb1 computeCommandEncoder];
        [ce setTexture:st->currColor atIndex:0];
        [ce setTexture:st->currLuma atIndex:1];
        ShimDispatch2D(ce, gPSO_LumaDown4, lw, lh);
        if (emitMid) {
            [ce setTexture:st->prevLuma atIndex:0];
            [ce setTexture:st->currLuma atIndex:1];
            [ce setTexture:st->flowRaw atIndex:2];
            ShimDispatch2D(ce, gPSO_FlowEst, fw, fh);

            [ce setTexture:st->flowRaw atIndex:0];
            [ce setTexture:st->flowSmooth atIndex:1];
            ShimDispatch2D(ce, gPSO_FlowSmooth, fw, fh);
        }
        [ce endEncoding];
    }

    // Release proxy renderPool slot only after cb1 completes reading inRaw/inTex on the GPU.
    if (emitMid) {
        [cb1 addCompletedHandler:^(id<MTLCommandBuffer> b) {
            double gs = b.GPUStartTime, ge = b.GPUEndTime;
            if (ge > gs && (ge - gs) < 0.25) {
                atomic_store_explicit(&gLastPostGpuUs, (unsigned int)llround((ge - gs) * 1e6), memory_order_relaxed);
            }
            [proxy markConsumed];
        }];
        // Synthesize interpolated mid frame on cb1 -> present d1 with outMinDur.
        id<MTLComputeCommandEncoder> ceMid = [cb1 computeCommandEncoder];
        [ceMid setTexture:st->prevColor atIndex:0];
        [ceMid setTexture:st->currColor atIndex:1];
        [ceMid setTexture:st->flowSmooth atIndex:2];
        [ceMid setTexture:st->midColor atIndex:3];
        ShimDispatch2D(ceMid, gPSO_SynthMid, outW, outH);
        [ceMid endEncoding];

        ShimEncodeOutputToDrawable(cb1, (st->midColorView ?: st->midColor), d1.texture, &hdrParams);

        ShimForwardHandlers(proxy, d1);
        ShimAttachPresentTelemetry(d1);
        if (ShimBgGateIsBlocked()) {
            [proxy markConsumed];
            pthread_mutex_unlock(&st->mu);
            return;
        }
        ShimCBHook *hk1 = ShimHookForCB(cb1);
        if (hk1 && hk1->presentMinDur && outMinDur > 0.0) {
            ((void (*)(id, SEL, id, CFTimeInterval))hk1->presentMinDur)(cb1, @selector(presentDrawable:afterMinimumDuration:), d1, outMinDur);
        } else {
            ShimCallOriginalPresent(cb1, d1, ShimPresentPlain, 0.0);
        }
        if (hk1 && hk1->commit) ((void (*)(id, SEL))hk1->commit)(cb1, @selector(commit));
        else [cb1 commit];

        ShimRecordOutSampleAt(CACurrentMediaTime());
        atomic_fetch_add(&gOutputFrames, 1);

        // Sequentially acquire d2 on the SAME serial queue and present real frame on the same GPU queue.
        id<MTLTexture> realSrcView = st->currColorView ?: st->currColor;
        id<CAMetalDrawable> d2 = ShimBgGateIsBlocked() ? nil : ((id (*)(id, SEL))gOrigNextDrawable)(layer, @selector(nextDrawable));
        BOOL d2FmtOk = d2 && d2.texture &&
                       (d2.texture.pixelFormat == realSrcView.pixelFormat || gPSO_AutoHDR != nil);
        if (d2FmtOk && !ShimBgGateIsBlocked() &&
            d2.texture.width == realSrcView.width &&
            d2.texture.height == realSrcView.height) {
            id<MTLCommandBuffer> cb2 = [pq commandBuffer];
            if (cb2 && !ShimBgGateIsBlocked()) {
                ShimEncodeOutputToDrawable(cb2, realSrcView, d2.texture, &hdrParams);
                ShimMirrorStageTicket mirTicket = ShimEncodeExternalMirrorStage(dev, cb2, realSrcView, guestNativeHDR);
                ShimAttachPresentTelemetry(d2);
                ShimCBHook *hk2 = ShimHookForCB(cb2);
                if (hk2 && hk2->presentMinDur && outMinDur > 0.0) {
                    ((void (*)(id, SEL, id, CFTimeInterval))hk2->presentMinDur)(cb2, @selector(presentDrawable:afterMinimumDuration:), d2, outMinDur);
                } else if (hk2 && hk2->present) {
                    ((void (*)(id, SEL, id))hk2->present)(cb2, @selector(presentDrawable:), d2);
                } else {
                    [cb2 presentDrawable:d2];
                }
                if (!ShimBgGateIsBlocked()) {
                    if (hk2 && hk2->commit) ((void (*)(id, SEL))hk2->commit)(cb2, @selector(commit));
                    else [cb2 commit];
                    ShimDispatchExternalMirrorTicket(mirTicket);
                }

                double tOut = CACurrentMediaTime();
                ShimRecordOutSampleAt(tOut);
                pthread_mutex_lock(&gRingMu);
                gLastMidTimestamp = tOut;
                pthread_mutex_unlock(&gRingMu);
                atomic_fetch_add(&gOutputFrames, 1);
                atomic_fetch_add(&gMidFrames, 1);
                atomic_fetch_add(&gHudMidFrames, 1);
            } else {
                atomic_fetch_add_explicit(&gDroppedMidFrames, 1ULL, memory_order_relaxed);
            }
        } else if (!ShimBgGateIsBlocked()) {
            atomic_fetch_add_explicit(&gDroppedMidFrames, 1ULL, memory_order_relaxed);
        }
    } else {
        if (wantMid && queueBusy && !ShimBgGateIsBlocked()) {
            atomic_fetch_add_explicit(&gDroppedMidFrames, 1ULL, memory_order_relaxed);
        }
        if (ShimBgGateIsBlocked()) {
            [proxy markConsumed];
            pthread_mutex_unlock(&st->mu);
            return;
        }
        id<MTLTexture> srcTex = needCurrColor ? (st->currColorView ?: st->currColor) : inTex;
        id<MTLTexture> realTex = srcTex ?: inTex;
        ShimEncodeOutputToDrawable(cb1, realTex, d1.texture, &hdrParams);
        ShimMirrorStageTicket mirTicket = ShimEncodeExternalMirrorStage(dev, cb1, realTex, guestNativeHDR);
        ShimForwardHandlers(proxy, d1);
        ShimAttachPresentTelemetry(d1);
        ShimCBHook *hk1 = ShimHookForCB(cb1);
        double effMinDur = outMinDur;
        if (pending.kind == ShimPresentAfterMinDuration && pending.value > effMinDur) {
            effMinDur = pending.value;
        }
        if (effMinDur > 0.0 && hk1 && hk1->presentMinDur) {
            ((void (*)(id, SEL, id, CFTimeInterval))hk1->presentMinDur)(cb1, @selector(presentDrawable:afterMinimumDuration:), d1, effMinDur);
        } else {
            ShimCallOriginalPresent(cb1, d1, pending.kind, pending.value);
        }
        [cb1 addCompletedHandler:^(id<MTLCommandBuffer> b) {
            double gs = b.GPUStartTime, ge = b.GPUEndTime;
            if (ge > gs && (ge - gs) < 0.25) {
                atomic_store_explicit(&gLastPostGpuUs, (unsigned int)llround((ge - gs) * 1e6), memory_order_relaxed);
            }
            [proxy markConsumed];
        }];
        if (!ShimBgGateIsBlocked()) {
            if (hk1 && hk1->commit) ((void (*)(id, SEL))hk1->commit)(cb1, @selector(commit));
            else [cb1 commit];
            ShimDispatchExternalMirrorTicket(mirTicket);
        } else {
            [proxy markConsumed];
        }

        ShimRecordOutSampleAt(CACurrentMediaTime());
        atomic_fetch_add(&gOutputFrames, 1);
    }

    if (needLuma && st->currColor && st->prevColor && st->currLuma && st->prevLuma) {
        id<MTLTexture> oldPrev = st->prevColor;
        id<MTLTexture> oldPrevV = st->prevColorView;
        st->prevColor = st->currColor;
        st->prevColorView = st->currColorView;
        st->currColor = st->spareColor ?: oldPrev;
        st->currColorView = st->spareColorView ?: oldPrevV;
        st->spareColor = oldPrev;
        st->spareColorView = oldPrevV;
        id<MTLTexture> tmpL = st->prevLuma; st->prevLuma = st->currLuma; st->currLuma = tmpL;
        st->hasPrevFrame = YES;
    } else if (!needLuma) {
        st->hasPrevFrame = NO;
    }

    pthread_mutex_unlock(&st->mu);
    ShimLogEnhanceTelemetryIfDue();
}

static void ShimEnqueuePresent(ShimPendingPresent *pending, uint64_t waitVal) {
    if (!pending || !pending.proxy) return;
    double subT = (pending.submitTime > 0.0) ? pending.submitTime : CACurrentMediaTime();
    ShimRecordRenderSampleAt(subT);
    atomic_fetch_add(&gRenderFrames, 1);

    atomic_fetch_add(&gPendingPresentJobs, 1);
    dispatch_async(gEnhancePresentQueue, ^{
        ShimRunPresentJob(pending, waitVal);
        atomic_fetch_sub(&gPendingPresentJobs, 1);
    });
}

// MARK: CAMetalLayer, CAMetalDrawable & MTLCommandBuffer Swizzles

static void ShimEnhancerSetPixelFormat(CAMetalLayer *self, SEL _cmd, MTLPixelFormat fmt) {
    if (ShimIsExternalMirrorLayer(self)) {
        if (gOrigSetPixelFormat) ((void (*)(id, SEL, MTLPixelFormat))gOrigSetPixelFormat)(self, _cmd, fmt);
        return;
    }
    ShimLayerState *st = ShimStateForLayer(self);
    BOOL applied = NO;
    if (st) {
        pthread_mutex_lock(&st->mu);
        st->guestPixelFormat = fmt;
        st->guestPixelFormatSet = YES;
        applied = st->hdrAppliedToLayer;
        pthread_mutex_unlock(&st->mu);
    }
    if (!applied && gOrigSetPixelFormat) {
        ((void (*)(id, SEL, MTLPixelFormat))gOrigSetPixelFormat)(self, _cmd, fmt);
    }
}

static MTLPixelFormat ShimEnhancerGetPixelFormat(CAMetalLayer *self, SEL _cmd) {
    if (ShimIsExternalMirrorLayer(self)) {
        return gOrigGetPixelFormat ? ((MTLPixelFormat (*)(id, SEL))gOrigGetPixelFormat)(self, _cmd) : MTLPixelFormatBGRA8Unorm;
    }
    ShimLayerState *st = objc_getAssociatedObject(self, kLayerStateKey);
    if (st) {
        pthread_mutex_lock(&st->mu);
        BOOL has = st->guestPixelFormatSet;
        MTLPixelFormat gf = st->guestPixelFormat;
        pthread_mutex_unlock(&st->mu);
        if (has && gf != MTLPixelFormatInvalid) return gf;
    }
    return gOrigGetPixelFormat ? ((MTLPixelFormat (*)(id, SEL))gOrigGetPixelFormat)(self, _cmd) : MTLPixelFormatBGRA8Unorm;
}

static void ShimEnhancerSetWantsEDR(CAMetalLayer *self, SEL _cmd, BOOL wants) {
    if (ShimIsExternalMirrorLayer(self)) {
        if (gOrigSetWantsEDR) ((void (*)(id, SEL, BOOL))gOrigSetWantsEDR)(self, _cmd, wants);
        return;
    }
    ShimLayerState *st = ShimStateForLayer(self);
    BOOL applied = NO;
    if (st) {
        pthread_mutex_lock(&st->mu);
        st->guestWantsEDR = wants;
        st->guestWantsEDRSet = YES;
        applied = st->hdrAppliedToLayer;
        pthread_mutex_unlock(&st->mu);
    }
    if (!applied && gOrigSetWantsEDR) {
        ((void (*)(id, SEL, BOOL))gOrigSetWantsEDR)(self, _cmd, wants);
    }
}

static void ShimEnhancerSetColorspace(CAMetalLayer *self, SEL _cmd, CGColorSpaceRef cs) {
    if (ShimIsExternalMirrorLayer(self)) {
        if (gOrigSetColorspace) ((void (*)(id, SEL, CGColorSpaceRef))gOrigSetColorspace)(self, _cmd, cs);
        return;
    }
    ShimLayerState *st = ShimStateForLayer(self);
    BOOL applied = NO;
    if (st) {
        pthread_mutex_lock(&st->mu);
        if (st->guestColorspace) CGColorSpaceRelease(st->guestColorspace);
        st->guestColorspace = cs ? CGColorSpaceRetain(cs) : NULL;
        st->guestColorspaceSet = YES;
        applied = st->hdrAppliedToLayer;
        pthread_mutex_unlock(&st->mu);
    }
    if (!applied && gOrigSetColorspace) {
        ((void (*)(id, SEL, CGColorSpaceRef))gOrigSetColorspace)(self, _cmd, cs);
    }
}

static void ShimEnhancerSetFramebufferOnly(CAMetalLayer *self, SEL _cmd, BOOL fbOnly) {
    if (ShimIsExternalMirrorLayer(self)) {
        if (gOrigSetFramebufferOnly) ((void (*)(id, SEL, BOOL))gOrigSetFramebufferOnly)(self, _cmd, fbOnly);
        return;
    }
    ShimLayerState *st = ShimStateForLayer(self);
    BOOL overridden = NO;
    if (st) {
        pthread_mutex_lock(&st->mu);
        st->guestFramebufferOnly = fbOnly;
        st->guestFramebufferOnlySet = YES;
        overridden = (st->proxyFramebufferOnlyApplied || st->hdrAppliedToLayer);
        pthread_mutex_unlock(&st->mu);
    }
    if (!overridden && gOrigSetFramebufferOnly) {
        ((void (*)(id, SEL, BOOL))gOrigSetFramebufferOnly)(self, _cmd, fbOnly);
    }
}

static BOOL ShimEnhancerGetFramebufferOnly(CAMetalLayer *self, SEL _cmd) {
    if (ShimIsExternalMirrorLayer(self)) {
        return gOrigGetFramebufferOnly ? ((BOOL (*)(id, SEL))gOrigGetFramebufferOnly)(self, _cmd) : YES;
    }
    ShimLayerState *st = objc_getAssociatedObject(self, kLayerStateKey);
    if (st) {
        pthread_mutex_lock(&st->mu);
        BOOL has = st->guestFramebufferOnlySet;
        BOOL gfb = st->guestFramebufferOnly;
        pthread_mutex_unlock(&st->mu);
        if (has) return gfb;
    }
    return gOrigGetFramebufferOnly ? ((BOOL (*)(id, SEL))gOrigGetFramebufferOnly)(self, _cmd) : YES;
}

static void ShimApplyProxyFramebufferOnly(CAMetalLayer *layer, ShimLayerState *st, BOOL proxyActive) {
    if (!layer || !st) return;
    pthread_mutex_lock(&st->mu);
    if (!st->guestFramebufferOnlySet && gOrigGetFramebufferOnly) {
        st->guestFramebufferOnly = ((BOOL (*)(id, SEL))gOrigGetFramebufferOnly)(layer, @selector(framebufferOnly));
        st->guestFramebufferOnlySet = YES;
    }
    BOOL wasProxy = st->proxyFramebufferOnlyApplied;
    BOOL hdrActive = st->hdrAppliedToLayer;
    BOOL restoreFb = st->guestFramebufferOnlySet ? st->guestFramebufferOnly : YES;
    st->proxyFramebufferOnlyApplied = proxyActive;
    pthread_mutex_unlock(&st->mu);

    if (proxyActive) {
        if (gOrigGetFramebufferOnly && gOrigSetFramebufferOnly &&
            ((BOOL (*)(id, SEL))gOrigGetFramebufferOnly)(layer, @selector(framebufferOnly))) {
            ((void (*)(id, SEL, BOOL))gOrigSetFramebufferOnly)(layer, @selector(setFramebufferOnly:), NO);
        }
    } else if (wasProxy && !hdrActive) {
        if (gOrigGetFramebufferOnly && gOrigSetFramebufferOnly &&
            ((BOOL (*)(id, SEL))gOrigGetFramebufferOnly)(layer, @selector(framebufferOnly)) != restoreFb) {
            ((void (*)(id, SEL, BOOL))gOrigSetFramebufferOnly)(layer, @selector(setFramebufferOnly:), restoreFb);
        }
    }
}

static void ShimApplyLayerAutoHDRConfig(CAMetalLayer *layer, ShimLayerState *st, BOOL enableEDR) {
    if (!layer || !st) return;
    pthread_mutex_lock(&st->mu);
    BOOL currentlyApplied = st->hdrAppliedToLayer;
    if (currentlyApplied == enableEDR) {
        if (!enableEDR) {
            pthread_mutex_unlock(&st->mu);
            return;
        }
        MTLPixelFormat curRealFmt = gOrigGetPixelFormat
            ? ((MTLPixelFormat (*)(id, SEL))gOrigGetPixelFormat)(layer, @selector(pixelFormat))
            : MTLPixelFormatInvalid;
        BOOL curRealEDR = gOrigGetWantsEDR
            ? ((BOOL (*)(id, SEL))gOrigGetWantsEDR)(layer, @selector(wantsExtendedDynamicRangeContent))
            : NO;
        BOOL curRealFbOnly = gOrigGetFramebufferOnly
            ? ((BOOL (*)(id, SEL))gOrigGetFramebufferOnly)(layer, @selector(framebufferOnly))
            : NO;
        if (ShimIsHDRDrawableFormat(curRealFmt) && curRealEDR && !curRealFbOnly) {
            pthread_mutex_unlock(&st->mu);
            return;
        }
    }
    if (!currentlyApplied && enableEDR) {
        if (!st->guestPixelFormatSet && gOrigGetPixelFormat) {
            st->guestPixelFormat = ((MTLPixelFormat (*)(id, SEL))gOrigGetPixelFormat)(layer, @selector(pixelFormat));
            st->guestPixelFormatSet = YES;
        }
        if (!st->guestWantsEDRSet && gOrigGetWantsEDR) {
            st->guestWantsEDR = ((BOOL (*)(id, SEL))gOrigGetWantsEDR)(layer, @selector(wantsExtendedDynamicRangeContent));
            st->guestWantsEDRSet = YES;
        }
        if (!st->guestColorspaceSet) {
            CGColorSpaceRef curCS = layer.colorspace;
            st->guestColorspace = curCS ? CGColorSpaceRetain(curCS) : NULL;
            st->guestColorspaceSet = YES;
        }
        if (!st->guestFramebufferOnlySet && gOrigGetFramebufferOnly) {
            st->guestFramebufferOnly = ((BOOL (*)(id, SEL))gOrigGetFramebufferOnly)(layer, @selector(framebufferOnly));
            st->guestFramebufferOnlySet = YES;
        }
    }
    MTLPixelFormat restoreFmt = st->guestPixelFormatSet ? st->guestPixelFormat : MTLPixelFormatBGRA8Unorm;
    BOOL restoreEDR = st->guestWantsEDRSet ? st->guestWantsEDR : NO;
    CGColorSpaceRef restoreCS = st->guestColorspaceSet ? st->guestColorspace : NULL;
    BOOL restoreFb = (!st->proxyFramebufferOnlyApplied && st->guestFramebufferOnlySet) ? st->guestFramebufferOnly : NO;
    st->hdrAppliedToLayer = enableEDR;
    pthread_mutex_unlock(&st->mu);

    if (enableEDR) {
        BOOL usePQ = NO;
        MTLPixelFormat finalFmt = MTLPixelFormatRGBA16Float;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
#if !TARGET_OS_SIMULATOR
        CGColorSpaceRef pqCS = ShimITUR2100PQColorspace();
        if (pqCS && gOrigGetPixelFormat && gOrigSetPixelFormat) {
            MTLPixelFormat curFmt = ((MTLPixelFormat (*)(id, SEL))gOrigGetPixelFormat)(layer, @selector(pixelFormat));
            if (curFmt != MTLPixelFormatBGR10A2Unorm) {
                @try {
                    ((void (*)(id, SEL, MTLPixelFormat))gOrigSetPixelFormat)(layer, @selector(setPixelFormat:), MTLPixelFormatBGR10A2Unorm);
                    curFmt = ((MTLPixelFormat (*)(id, SEL))gOrigGetPixelFormat)(layer, @selector(pixelFormat));
                } @catch (__unused NSException *e) {
                    curFmt = MTLPixelFormatInvalid;
                }
            }
            if (curFmt == MTLPixelFormatBGR10A2Unorm) {
                usePQ = YES;
                finalFmt = MTLPixelFormatBGR10A2Unorm;
            }
        }
#endif
        if (!usePQ) {
            if (gOrigGetPixelFormat && ((MTLPixelFormat (*)(id, SEL))gOrigGetPixelFormat)(layer, @selector(pixelFormat)) != MTLPixelFormatRGBA16Float) {
                if (gOrigSetPixelFormat) ((void (*)(id, SEL, MTLPixelFormat))gOrigSetPixelFormat)(layer, @selector(setPixelFormat:), MTLPixelFormatRGBA16Float);
            }
            finalFmt = MTLPixelFormatRGBA16Float;
        }
        if (gOrigGetWantsEDR && !((BOOL (*)(id, SEL))gOrigGetWantsEDR)(layer, @selector(wantsExtendedDynamicRangeContent))) {
            if (gOrigSetWantsEDR) ((void (*)(id, SEL, BOOL))gOrigSetWantsEDR)(layer, @selector(setWantsExtendedDynamicRangeContent:), YES);
        }
        CGColorSpaceRef targetCS = usePQ ? ShimITUR2100PQColorspace() : ShimExtendedLinearSRGBColorspace();
        if (targetCS && gOrigSetColorspace && layer.colorspace != targetCS) {
            ((void (*)(id, SEL, CGColorSpaceRef))gOrigSetColorspace)(layer, @selector(setColorspace:), targetCS);
        }
        if (gOrigGetFramebufferOnly && gOrigSetFramebufferOnly &&
            ((BOOL (*)(id, SEL))gOrigGetFramebufferOnly)(layer, @selector(framebufferOnly))) {
            ((void (*)(id, SEL, BOOL))gOrigSetFramebufferOnly)(layer, @selector(setFramebufferOnly:), NO);
        }
        [CATransaction commit];

        if (!currentlyApplied) {
            static const double kRefDelays[3] = {0.15, 0.55, 1.40};
            for (int ri = 0; ri < 3; ri++) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kRefDelays[ri] * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    ShimRefreshScreenSnapshotOnMain();
                });
            }
        }

        static __weak CAMetalLayer *sLastHdrLogLayer = nil;
        static MTLPixelFormat sLastHdrLogFmt = MTLPixelFormatInvalid;
        static BOOL sLastHdrLogPQ = NO;
        if (sLastHdrLogLayer != layer || sLastHdrLogFmt != finalFmt || sLastHdrLogPQ != usePQ) {
            sLastHdrLogLayer = layer;
            sLastHdrLogFmt = finalFmt;
            sLastHdrLogPQ = usePQ;
            NSLog(@"SHIM HDR layer configured fmt=%lu pq=%d", (unsigned long)finalFmt, (int)usePQ);
        }
    } else if (currentlyApplied) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (gOrigSetPixelFormat) ((void (*)(id, SEL, MTLPixelFormat))gOrigSetPixelFormat)(layer, @selector(setPixelFormat:), restoreFmt);
        if (gOrigSetWantsEDR) ((void (*)(id, SEL, BOOL))gOrigSetWantsEDR)(layer, @selector(setWantsExtendedDynamicRangeContent:), restoreEDR);
        if (gOrigSetColorspace) ((void (*)(id, SEL, CGColorSpaceRef))gOrigSetColorspace)(layer, @selector(setColorspace:), restoreCS);
        if (gOrigGetFramebufferOnly && gOrigSetFramebufferOnly &&
            ((BOOL (*)(id, SEL))gOrigGetFramebufferOnly)(layer, @selector(framebufferOnly)) != restoreFb) {
            ((void (*)(id, SEL, BOOL))gOrigSetFramebufferOnly)(layer, @selector(setFramebufferOnly:), restoreFb);
        }
        [CATransaction commit];
    }
}

static BOOL ShimUpscaleOrFrameGenActive(void) {
    return ShimResolveUpscaleMode(atomic_load_explicit(&gUpscaleMode, memory_order_acquire), NULL) != ShimUpscaleOff ||
           atomic_load_explicit(&gFrameGenMode, memory_order_acquire) != ShimFrameGenOff;
}

static void ShimEnhancerSetDrawableSize(CAMetalLayer *self, SEL _cmd, CGSize size) {
    if (ShimIsExternalMirrorLayer(self)) {
        ((void (*)(id, SEL, CGSize))gOrigSetDrawableSize)(self, _cmd, size);
        return;
    }
    ShimLayerState *st = ShimStateForLayer(self);
    if (st && size.width >= 64.0 && size.height >= 64.0) {
        pthread_mutex_lock(&st->mu);
        st->gameDrawableSize = size;
        pthread_mutex_unlock(&st->mu);
    }
    if (!ShimUpscaleOrFrameGenActive() || ShimIsGuestTemporalPassthroughActive()) {
        ((void (*)(id, SEL, CGSize))gOrigSetDrawableSize)(self, _cmd, size);
        return;
    }
    ShimApplyProxyFramebufferOnly(self, st, YES);
    CGSize native = ShimNativeSizeForLayer(self, size);
    ((void (*)(id, SEL, CGSize))gOrigSetDrawableSize)(self, _cmd, native);
}

static CGSize ShimEnhancerGetDrawableSize(CAMetalLayer *self, SEL _cmd) {
    if (ShimIsExternalMirrorLayer(self)) {
        return ((CGSize (*)(id, SEL))gOrigGetDrawableSize)(self, _cmd);
    }
    if (ShimUpscaleOrFrameGenActive() && !ShimIsGuestTemporalPassthroughActive()) {
        ShimLayerState *st = objc_getAssociatedObject(self, kLayerStateKey);
        if (st) {
            pthread_mutex_lock(&st->mu);
            CGSize gs = st->gameDrawableSize;
            pthread_mutex_unlock(&st->mu);
            if (gs.width >= 64.0 && gs.height >= 64.0) return gs;
        }
    }
    return ((CGSize (*)(id, SEL))gOrigGetDrawableSize)(self, _cmd);
}

static id ShimEnhancerNextDrawable(CAMetalLayer *self, SEL _cmd) {
    if (ShimIsExternalMirrorLayer(self)) {
        return ((id (*)(id, SEL))gOrigNextDrawable)(self, _cmd);
    }
    int cap = atomic_load_explicit(&gFrameCap, memory_order_acquire);
    if (cap > 0 && !ShimBgGateIsBlocked()) {
        ShimLayerState *capSt = ShimStateForLayer(self);
        uint64_t nowTicks = mach_absolute_time();
        pthread_mutex_lock(&capSt->mu);
        uint64_t targetTicks = ShimComputeCapTargetTicks(&capSt->nextFrameMach, nowTicks, cap, gMaxHz);
        pthread_mutex_unlock(&capSt->mu);
        if (nowTicks < targetTicks) {
            mach_wait_until(targetTicks);
        }
    }

    if (ShimBgGateIsBlocked()) {
        if (!ShimBgGateWait("Enhancer.nextDrawable", YES)) return nil;
    }

    // Pass through tiny off-screen probe layers (e.g. ShimPacingLogInit's 16x16 layer).
    CGSize curRaw = ((CGSize (*)(id, SEL))gOrigGetDrawableSize)(self, @selector(drawableSize));
    if (self.bounds.size.width <= 1.0 && curRaw.width <= 32.0 && curRaw.height <= 32.0) {
        return ((id (*)(id, SEL))gOrigNextDrawable)(self, _cmd);
    }

    ShimLayerState *st = ShimStateForLayer(self);
    ShimScreenSnapshot snap = ShimGetScreenSnapshot();
    BOOL wantPrimaryEDR = (atomic_load_explicit(&gAutoHDRMode, memory_order_acquire) != ShimAutoHDROff) &&
                          !ShimLayerGuestIsNativeHDR(st, self) && (snap.activePotentialEDR > 1.05);
    BOOL usingPQHint = NO;
#if !TARGET_OS_SIMULATOR
    if (wantPrimaryEDR && snap.activePotentialEDR >= 2.0) {
        usingPQHint = YES;
    }
#endif
    int hdrProfile = ShimPanelUnknown;
    BOOL guestNativeHDR = NO;
    int hdrState = ShimAutoHDRStateOff;
    ShimAutoHDRParams hdrParams = ShimEvaluateAutoHDRForLayer(st, self, usingPQHint, &snap, &hdrProfile, &guestNativeHDR, &hdrState);
    BOOL upOrFg = ShimUpscaleOrFrameGenActive();
    BOOL wantNativeRCAS = (atomic_load_explicit(&gSharpnessMode, memory_order_acquire) == ShimSharpnessHigh) &&
                          !atomic_load_explicit(&gThermalSuppressSharp, memory_order_acquire) &&
                          !ShimIsGuestTemporalPassthroughActive();

    if (!upOrFg && !wantNativeRCAS && !hdrParams.engaged && !wantPrimaryEDR && !ShimIsExternalMirrorOutputReady()) {
        ShimApplyProxyFramebufferOnly(self, st, NO);
        ShimApplyLayerAutoHDRConfig(self, st, NO);
        atomic_store_explicit(&gLastAutoHDRState, hdrState, memory_order_relaxed);
        atomic_store_explicit(&gLastPanelProfile, hdrProfile, memory_order_relaxed);
        pthread_mutex_lock(&gHDRMetaMu);
        gLastEffHeadroom = 1.0;
        pthread_mutex_unlock(&gHDRMetaMu);
        CGSize bypassGameSize = CGSizeZero;
        pthread_mutex_lock(&st->mu);
        bypassGameSize = st->gameDrawableSize;
        pthread_mutex_unlock(&st->mu);
        if (!ShimIsGuestTemporalPassthroughActive() &&
            bypassGameSize.width >= 64.0 && bypassGameSize.height >= 64.0 &&
            (fabs(curRaw.width - bypassGameSize.width) > 1.0 || fabs(curRaw.height - bypassGameSize.height) > 1.0)) {
            ((void (*)(id, SEL, CGSize))gOrigSetDrawableSize)(self, @selector(setDrawableSize:), bypassGameSize);
        }
        if (ShimBgGateIsBlocked()) {
            if (!ShimBgGateWait("Enhancer.nextDrawable", YES)) return nil;
        }
        id<CAMetalDrawable> realD = ((id (*)(id, SEL))gOrigNextDrawable)(self, _cmd);
        if (realD && (cap > 0 || atomic_load_explicit(&gAutoHDRMode, memory_order_acquire) != ShimAutoHDROff)) {
            if (realD.texture) {
                gLastInW = realD.texture.width; gLastInH = realD.texture.height;
                gLastOutW = realD.texture.width; gLastOutH = realD.texture.height;
                atomic_store_explicit(&gLastGuestFmt, (unsigned int)realD.texture.pixelFormat, memory_order_relaxed);
                atomic_store_explicit(&gLastOutFmt, (unsigned int)realD.texture.pixelFormat, memory_order_relaxed);
            }
            ShimRecordRenderSampleAt(CACurrentMediaTime());
            atomic_fetch_add(&gRenderFrames, 1);
            ShimAttachPresentTelemetry(realD);
            ShimLogEnhanceTelemetryIfDue();
        }
        return realD;
    }

    if ([NSBundle.mainBundle.infoDictionary[@"MetalHudEnabled"] boolValue] && !self.developerHUDProperties) {
        self.developerHUDProperties = @{@"mode": @"default"};
    }

    ShimApplyProxyFramebufferOnly(self, st, YES);
    ShimApplyLayerAutoHDRConfig(self, st, (hdrParams.engaged || wantPrimaryEDR) && !guestNativeHDR);
    if (self.maximumDrawableCount < 3) self.maximumDrawableCount = 3;

    CGSize gameSize;
    pthread_mutex_lock(&st->mu);
    gameSize = st->gameDrawableSize;
    pthread_mutex_unlock(&st->mu);

    BOOL tempPassthrough = ShimIsGuestTemporalPassthroughActive();
    CGSize native = ShimNativeSizeForLayer(self, gameSize);
    if (upOrFg && !tempPassthrough &&
        (fabs(curRaw.width - native.width) > 1.0 || fabs(curRaw.height - native.height) > 1.0)) {
        ((void (*)(id, SEL, CGSize))gOrigSetDrawableSize)(self, @selector(setDrawableSize:), native);
    }
    ShimInputSizeResult szRes = ShimComputeEnhancerInputSize(
        gameSize.width, gameSize.height,
        native.width, native.height,
        curRaw.width, curRaw.height,
        ShimEnhancerRenderScale(),
        upOrFg ? 1 : 0,
        tempPassthrough ? 1 : 0);
    NSUInteger inW = szRes.inW;
    NSUInteger inH = szRes.inH;
    if (upOrFg && !tempPassthrough && gameSize.width >= 64.0 && gameSize.height >= 64.0 &&
        (inW != (NSUInteger)llround(gameSize.width) || inH != (NSUInteger)llround(gameSize.height))) {
        atomic_fetch_add_explicit(&gViewportMismatchCount, 1ULL, memory_order_relaxed);
    }

    // Bound in-flight proxy slots to 3 so renderPoolRaw[slot] is never overwritten while GPU reads it.
    for (;;) {
        if (ShimBgGateIsBlocked()) {
            if (!ShimBgGateWait("Enhancer.nextDrawable", YES)) return nil;
        }
        if (dispatch_semaphore_wait(st->poolSem, dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC)) == 0) {
            if (ShimBgGateIsBlocked()) {
                dispatch_semaphore_signal(st->poolSem);
                if (!ShimBgGateWait("Enhancer.nextDrawable", YES)) return nil;
                continue;
            }
            break;
        }
    }

    MTLPixelFormat fmt = ShimEnhancerGetPixelFormat(self, @selector(pixelFormat));
    if (fmt == MTLPixelFormatInvalid) fmt = MTLPixelFormatBGRA8Unorm;
    MTLPixelFormat workFmt = ShimNonSRGBFormat(fmt);
    id<MTLDevice> dev = self.device ?: MTLCreateSystemDefaultDevice();

    id<MTLTexture> rawTex = nil;
    id<MTLTexture> viewTex = nil;
    NSUInteger did = 0;
    pthread_mutex_lock(&st->mu);
    if (st->poolW != inW || st->poolH != inH || st->poolFmt != fmt) {
        for (int i = 0; i < 3; i++) {
            st->renderPoolRaw[i] = nil;
            st->renderPoolView[i] = nil;
        }
        st->poolW = inW; st->poolH = inH; st->poolFmt = fmt;
        st->poolIdx = 0;
    }
    NSUInteger slot = (st->poolIdx++) % 3;
    if (!st->renderPoolRaw[slot]) {
        MTLTextureUsage u = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
        st->renderPoolRaw[slot] = ShimMakePrivateTex(dev, workFmt, inW, inH, u);
        st->renderPoolView[slot] = (workFmt == fmt)
            ? st->renderPoolRaw[slot]
            : [st->renderPoolRaw[slot] newTextureViewWithPixelFormat:fmt];
    }
    rawTex = st->renderPoolRaw[slot];
    viewTex = st->renderPoolView[slot];
    did = ++st->nextDrawableId;
    pthread_mutex_unlock(&st->mu);

    if (!rawTex || !viewTex) {
        dispatch_semaphore_signal(st->poolSem);
        return ((id (*)(id, SEL))gOrigNextDrawable)(self, _cmd);
    }

    ShimProxyDrawable *proxy = [ShimProxyDrawable new];
    proxy.texture = viewTex;
    proxy.rawTexture = rawTex;
    proxy.layer = self;
    proxy.drawableID = did;
    proxy->_ownerState = st;
    atomic_store(&proxy->_hasSlotPermit, true);
    atomic_store(&proxy->_counted, true);
    atomic_fetch_add(&gActiveProxyCount, 1);
    return proxy;
}

static void ShimAttachGuestGpuTiming(id cbObj) {
    id<MTLCommandBuffer> mcb = (id<MTLCommandBuffer>)cbObj;
    if (!mcb) return;
    unsigned int seq = atomic_fetch_add_explicit(&gGpuSampleCounter, 1u, memory_order_relaxed);
    if ((seq & 3u) != 0u) return;
    [mcb addCompletedHandler:^(id<MTLCommandBuffer> b) {
        double gStart = b.GPUStartTime;
        double gEnd = b.GPUEndTime;
        if (gEnd > gStart && (gEnd - gStart) < 0.25) {
            double guestMs = (gEnd - gStart) * 1000.0;
            double postMs = ShimUpscaleOrFrameGenActive()
                ? ((double)atomic_load_explicit(&gLastPostGpuUs, memory_order_relaxed) / 1000.0)
                : 0.0;
            ShimRecordGpuSampleTimes(guestMs, postMs);
        }
    }];
}

static void ShimRecordPendingPresent(id cb, id drawable, ShimPresentKind kind, CFTimeInterval val) {
    if ([drawable isKindOfClass:ShimProxyDrawable.class]) {
        ShimPendingPresent *p = [ShimPendingPresent new];
        p.proxy = (ShimProxyDrawable *)drawable;
        p.kind = kind;
        p.value = val;
        objc_setAssociatedObject(cb, kPendingPresentKey, p, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else {
        ShimCallOriginalPresent(cb, drawable, kind, val);
    }
}

static void ShimEnhancerPresent(id self, SEL _cmd, id drawable) {
    if (!drawable) return;
    if (![drawable isKindOfClass:ShimProxyDrawable.class]) {
        ShimAttachGuestGpuTiming(self);
        ShimCBHook *hk = ShimHookForCB(self);
        int cap = atomic_load_explicit(&gFrameCap, memory_order_acquire);
        if (!ShimEnhancerIsActive() && cap > 0 && drawable && hk && hk->presentMinDur) {
            double capDur = ShimOutputMinDuration(cap, NO, 0.0, gMaxHz);
            ShimAttachPresentTelemetry(drawable);
            ShimMarkCapOutCountedOnce(drawable);
            ((void (*)(id, SEL, id, CFTimeInterval))hk->presentMinDur)(self, @selector(presentDrawable:afterMinimumDuration:), drawable, capDur);
            return;
        }
        if (hk && hk->present) ((void (*)(id, SEL, id))hk->present)(self, _cmd, drawable);
        return;
    }
    ShimRecordPendingPresent(self, drawable, ShimPresentPlain, 0);
}

static void ShimEnhancerPresentAtTime(id self, SEL _cmd, id drawable, CFTimeInterval t) {
    if (!drawable) return;
    if (![drawable isKindOfClass:ShimProxyDrawable.class]) {
        ShimAttachGuestGpuTiming(self);
        ShimCBHook *hk = ShimHookForCB(self);
        int cap = atomic_load_explicit(&gFrameCap, memory_order_acquire);
        if (!ShimEnhancerIsActive() && cap > 0 && drawable && hk && hk->presentMinDur) {
            double capDur = ShimOutputMinDuration(cap, NO, 0.0, gMaxHz);
            ShimAttachPresentTelemetry(drawable);
            ShimMarkCapOutCountedOnce(drawable);
            ((void (*)(id, SEL, id, CFTimeInterval))hk->presentMinDur)(self, @selector(presentDrawable:afterMinimumDuration:), drawable, capDur);
            return;
        }
        if (hk && hk->presentAtTime) ((void (*)(id, SEL, id, CFTimeInterval))hk->presentAtTime)(self, _cmd, drawable, t);
        return;
    }
    ShimRecordPendingPresent(self, drawable, ShimPresentAtTime, t);
}

static void ShimEnhancerPresentMinDur(id self, SEL _cmd, id drawable, CFTimeInterval d) {
    if (!drawable) return;
    if (![drawable isKindOfClass:ShimProxyDrawable.class]) {
        ShimAttachGuestGpuTiming(self);
        ShimCBHook *hk = ShimHookForCB(self);
        int cap = atomic_load_explicit(&gFrameCap, memory_order_acquire);
        if (!ShimEnhancerIsActive() && cap > 0 && drawable && hk && hk->presentMinDur) {
            double capDur = ShimOutputMinDuration(cap, NO, 0.0, gMaxHz);
            double useDur = MAX(d, capDur);
            ShimAttachPresentTelemetry(drawable);
            ShimMarkCapOutCountedOnce(drawable);
            ((void (*)(id, SEL, id, CFTimeInterval))hk->presentMinDur)(self, _cmd, drawable, useDur);
            return;
        }
        if (hk && hk->presentMinDur) ((void (*)(id, SEL, id, CFTimeInterval))hk->presentMinDur)(self, _cmd, drawable, d);
        return;
    }
    ShimRecordPendingPresent(self, drawable, ShimPresentAfterMinDuration, d);
}

static void ShimDrawablePresent(id self, SEL _cmd) {
    int cap = atomic_load_explicit(&gFrameCap, memory_order_acquire);
    if (![self isKindOfClass:ShimProxyDrawable.class] && !ShimEnhancerIsActive() && cap > 0 && gOrigDrawablePresentMinDur) {
        double capDur = ShimOutputMinDuration(cap, NO, 0.0, gMaxHz);
        ShimAttachPresentTelemetry(self);
        ShimMarkCapOutCountedOnce(self);
        ((void (*)(id, SEL, CFTimeInterval))gOrigDrawablePresentMinDur)(self, @selector(presentAfterMinimumDuration:), capDur);
        return;
    }
    if (gOrigDrawablePresent) ((void (*)(id, SEL))gOrigDrawablePresent)(self, _cmd);
}

static void ShimDrawablePresentMinDur(id self, SEL _cmd, CFTimeInterval d) {
    int cap = atomic_load_explicit(&gFrameCap, memory_order_acquire);
    if (![self isKindOfClass:ShimProxyDrawable.class] && !ShimEnhancerIsActive() && cap > 0 && gOrigDrawablePresentMinDur) {
        double capDur = ShimOutputMinDuration(cap, NO, 0.0, gMaxHz);
        ShimAttachPresentTelemetry(self);
        ShimMarkCapOutCountedOnce(self);
        ((void (*)(id, SEL, CFTimeInterval))gOrigDrawablePresentMinDur)(self, _cmd, MAX(d, capDur));
        return;
    }
    if (gOrigDrawablePresentMinDur) ((void (*)(id, SEL, CFTimeInterval))gOrigDrawablePresentMinDur)(self, _cmd, d);
}

static void ShimEnhancerCommit(id self, SEL _cmd) {
    @autoreleasepool {
        ShimCBHook *hk = ShimHookForCB(self);
        ShimPendingPresent *pending = objc_getAssociatedObject(self, kPendingPresentKey);
        if (pending) {
            objc_setAssociatedObject(self, kPendingPresentKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (ShimBgGateIsBlocked()) {
                [pending.proxy markConsumed];
                if (hk && hk->commit) ((void (*)(id, SEL))hk->commit)(self, _cmd);
                return;
            }
            uint64_t waitVal = 0;
            id<MTLCommandBuffer> mcb = (id<MTLCommandBuffer>)self;
            id<MTLDevice> dev = mcb.device;
            if (dev) {
                pthread_mutex_lock(&gSyncMu);
                if (!gSyncEvent || gSyncEvent.device != dev) gSyncEvent = [dev newEvent];
                waitVal = atomic_fetch_add(&gSyncSeq, 1) + 1;
                [mcb encodeSignalEvent:gSyncEvent value:waitVal];
                pthread_mutex_unlock(&gSyncMu);
            }
            ShimAttachGuestGpuTiming(self);
            if (hk && hk->commit) ((void (*)(id, SEL))hk->commit)(self, _cmd);
            pending.submitTime = CACurrentMediaTime();
            ShimEnqueuePresent(pending, waitVal);
            return;
        } else if (!ShimBgGateIsBlocked() && ShimEnhancerIsActive() && atomic_load_explicit(&gActiveProxyCount, memory_order_relaxed) > 0) {
            id<MTLCommandBuffer> mcb = (id<MTLCommandBuffer>)self;
            id<MTLDevice> dev = mcb.device;
            if (dev) {
                pthread_mutex_lock(&gSyncMu);
                if (!gSyncEvent || gSyncEvent.device != dev) gSyncEvent = [dev newEvent];
                uint64_t v = atomic_fetch_add(&gSyncSeq, 1) + 1;
                [mcb encodeSignalEvent:gSyncEvent value:v];
                pthread_mutex_unlock(&gSyncMu);
            }
        }
        if (hk && hk->commit) ((void (*)(id, SEL))hk->commit)(self, _cmd);
    }
}

static IMP SwapEnh(Class c, SEL s, IMP imp) {
    Method m = class_getInstanceMethod(c, s);
    if (!m || method_getImplementation(m) == imp) return NULL;
    return method_setImplementation(m, imp);
}

#if !TARGET_OS_SIMULATOR
static void ShimGuestTemporalEncode(id self, SEL _cmd, id<MTLCommandBuffer> cb) {
    id<MTLFXTemporalScaler> ts = (id<MTLFXTemporalScaler>)self;
    NSUInteger iw = ts.inputContentWidth;
    NSUInteger ih = ts.inputContentHeight;
    NSUInteger ow = ts.outputTexture ? ts.outputTexture.width : 0;
    NSUInteger oh = ts.outputTexture ? ts.outputTexture.height : 0;
    CFTimeInterval now = CACurrentMediaTime();
    pthread_mutex_lock(&gTemporalMu);
    gGuestTemporalLastTime = now;
    pthread_mutex_unlock(&gTemporalMu);
    atomic_store_explicit(&gGuestTemporalInW, (unsigned int)iw, memory_order_relaxed);
    atomic_store_explicit(&gGuestTemporalInH, (unsigned int)ih, memory_order_relaxed);
    atomic_store_explicit(&gGuestTemporalOutW, (unsigned int)ow, memory_order_relaxed);
    atomic_store_explicit(&gGuestTemporalOutH, (unsigned int)oh, memory_order_relaxed);
    atomic_store_explicit(&gGuestTemporalActive, 1, memory_order_release);
    if (gOrigTemporalEncode) {
        ((void (*)(id, SEL, id))gOrigTemporalEncode)(self, _cmd, cb);
    }
}

static id ShimNewTemporalScalerWithDevice(id self, SEL _cmd, id<MTLDevice> dev) NS_RETURNS_RETAINED;
static id ShimNewTemporalScalerWithDevice(id self, SEL _cmd, id<MTLDevice> dev) {
    id scaler = gOrigNewTemporalScaler
        ? ((id (*)(id, SEL, id))gOrigNewTemporalScaler)(self, _cmd, dev)
        : nil;
    if (scaler) {
        Class cls = object_getClass(scaler);
        pthread_mutex_lock(&gTemporalMu);
        if (cls && cls != gSwizzledTemporalCls) {
            IMP orig = SwapEnh(cls, @selector(encodeToCommandBuffer:), (IMP)ShimGuestTemporalEncode);
            if (orig) {
                gOrigTemporalEncode = orig;
                gSwizzledTemporalCls = cls;
                NSLog(@"SHIM ENHANCE hooked guest MTLFXTemporalScaler (%@)", NSStringFromClass(cls));
            }
        }
        pthread_mutex_unlock(&gTemporalMu);
    }
    return scaler;
}
#endif

static void ShimHookCBClass(Class cbc) {
    if (!cbc || gCBHookCount >= 4) return;
    for (int i = 0; i < gCBHookCount; i++) {
        if (gCBHooks[i].cls == cbc) return;
    }
    Method cm = class_getInstanceMethod(cbc, @selector(commit));
    if (cm && method_getImplementation(cm) == (IMP)ShimEnhancerCommit) return;
    ShimCBHook *hk = &gCBHooks[gCBHookCount++];
    hk->cls = cbc;
    hk->present = SwapEnh(cbc, @selector(presentDrawable:), (IMP)ShimEnhancerPresent);
    hk->presentAtTime = SwapEnh(cbc, @selector(presentDrawable:atTime:), (IMP)ShimEnhancerPresentAtTime);
    hk->presentMinDur = SwapEnh(cbc, @selector(presentDrawable:afterMinimumDuration:), (IMP)ShimEnhancerPresentMinDur);
    hk->commit = SwapEnh(cbc, @selector(commit), (IMP)ShimEnhancerCommit);
}

__attribute__((constructor)) static void ShimMetalEnhancerInit(void) {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    if ([info[@"SHIMNoEarlyMetal"] boolValue]) {
        ShimEnhancerReloadSettings();
        return;
    }

    double maxHz = ShimEffectiveDisplayHz(120);
    gMaxHz = maxHz;
    gVsync = 1.0 / maxHz;

    gEnhancePresentQueue = dispatch_queue_create(
        "com.macosgametoios.shim.enhance.present",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    gExtMirrorQueue = dispatch_queue_create(
        "com.macosgametoios.shim.enhance.mirror",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));

    gOrigNextDrawable = SwapEnh(CAMetalLayer.class, @selector(nextDrawable), (IMP)ShimEnhancerNextDrawable);
    gOrigSetDrawableSize = SwapEnh(CAMetalLayer.class, @selector(setDrawableSize:), (IMP)ShimEnhancerSetDrawableSize);
    gOrigGetDrawableSize = SwapEnh(CAMetalLayer.class, @selector(drawableSize), (IMP)ShimEnhancerGetDrawableSize);
    gOrigSetPixelFormat = SwapEnh(CAMetalLayer.class, @selector(setPixelFormat:), (IMP)ShimEnhancerSetPixelFormat);
    gOrigGetPixelFormat = SwapEnh(CAMetalLayer.class, @selector(pixelFormat), (IMP)ShimEnhancerGetPixelFormat);
    gOrigSetWantsEDR = SwapEnh(CAMetalLayer.class, @selector(setWantsExtendedDynamicRangeContent:), (IMP)ShimEnhancerSetWantsEDR);
    gOrigGetWantsEDR = method_getImplementation(class_getInstanceMethod(CAMetalLayer.class, @selector(wantsExtendedDynamicRangeContent)));
    gOrigSetColorspace = SwapEnh(CAMetalLayer.class, @selector(setColorspace:), (IMP)ShimEnhancerSetColorspace);
    gOrigSetFramebufferOnly = SwapEnh(CAMetalLayer.class, @selector(setFramebufferOnly:), (IMP)ShimEnhancerSetFramebufferOnly);
    gOrigGetFramebufferOnly = SwapEnh(CAMetalLayer.class, @selector(framebufferOnly), (IMP)ShimEnhancerGetFramebufferOnly);

#if !TARGET_OS_SIMULATOR
    Class tsDescCls = NSClassFromString(@"MTLFXTemporalScalerDescriptor");
    if (tsDescCls) {
        gOrigNewTemporalScaler = SwapEnh(tsDescCls, @selector(newTemporalScalerWithDevice:), (IMP)ShimNewTemporalScalerWithDevice);
    }
#endif

    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    if (cb) ShimHookCBClass(object_getClass(cb));
    id<MTLCommandBuffer> cbU = [q commandBufferWithUnretainedReferences];
    if (cbU) ShimHookCBClass(object_getClass(cbU));

    CAMetalLayer *tmpLayer = [CAMetalLayer layer];
    tmpLayer.device = dev;
    tmpLayer.drawableSize = CGSizeMake(16, 16);
    id<CAMetalDrawable> tmpDrawable = gOrigNextDrawable
        ? ((id (*)(id, SEL))gOrigNextDrawable)(tmpLayer, @selector(nextDrawable))
        : [tmpLayer nextDrawable];
    if (tmpDrawable) {
        Class dCls = object_getClass(tmpDrawable);
        gOrigDrawablePresent = SwapEnh(dCls, @selector(present), (IMP)ShimDrawablePresent);
        gOrigDrawablePresentMinDur = SwapEnh(dCls, @selector(presentAfterMinimumDuration:), (IMP)ShimDrawablePresentMinDur);
    }

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) {
        ShimProMotionAnchor *a = [ShimProMotionAnchor shared];
        a.backgrounded = YES;
        [a syncOnMainThread];
    }];
    [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) {
        ShimProMotionAnchor *a = [ShimProMotionAnchor shared];
        a.backgrounded = NO;
        [a syncOnMainThread];
    }];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) {
        ShimProMotionAnchor *a = [ShimProMotionAnchor shared];
        a.backgrounded = NO;
        [a syncOnMainThread];
        ShimRefreshScreenSnapshotOnMain();
    }];
    [nc addObserverForName:UISceneWillConnectNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) {
        ShimRefreshScreenSnapshotOnMain();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            ShimRefreshScreenSnapshotOnMain();
        });
    }];
    [nc addObserverForName:UISceneDidDisconnectNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) {
        ShimRefreshScreenSnapshotOnMain();
    }];
    [nc addObserverForName:UISceneDidActivateNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) {
        ShimRefreshScreenSnapshotOnMain();
    }];
    [nc addObserverForName:UIScreenModeDidChangeNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) {
        ShimRefreshScreenSnapshotOnMain();
    }];
    [nc addObserverForName:UIScreenBrightnessDidChangeNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *n) {
        ShimRefreshScreenSnapshotOnMain();
    }];

    dispatch_async(dispatch_get_main_queue(), ^{
        double liveHz = ShimEffectiveDisplayHz(UIScreen.mainScreen.maximumFramesPerSecond);
        gMaxHz = liveHz;
        gVsync = 1.0 / liveHz;
        ShimRefreshScreenSnapshotOnMain();
    });
    ShimEnhancerReloadSettings();
    NSLog(@"SHIM ENHANCE initialized (%@, maxHz=%.0f)", ShimEnhancerSummary(), gMaxHz);
}

#endif // !SHIM_PACING_UNIT_TEST
