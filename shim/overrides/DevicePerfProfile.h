#ifndef SHIM_DEVICE_PERF_PROFILE_H
#define SHIM_DEVICE_PERF_PROFILE_H

#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    const char *socName;
    const char *gpuEquiv;
    int gpuScore;           /* Coarse synthetic scale ~20..100 */
    double sustainedFactor; /* Chassis thermal headroom: 0.80 thin Air .. 1.00 iPad Pro */
    int hasProMotion;
} ShimDevicePerfProfile;

/* Approximate sustained Metal GPU tier table mapped to desktop GPU equivalents. */
static inline ShimDevicePerfProfile shim_lookup_device_perf(const char *hwMachine, double screenHz) {
    ShimDevicePerfProfile p = {"Apple Silicon", "GTX 1050", 42, 0.85, (screenHz >= 100.0) ? 1 : 0};
    if (!hwMachine || !hwMachine[0]) return p;

    /* iPhone models */
    if (strncmp(hwMachine, "iPhone18,4", 10) == 0) {
        /* iPhone Air (A19 Pro 5-core GPU, ultra-thin chassis) */
        p = (ShimDevicePerfProfile){"A19 Pro (5c)", "GTX 1060 / 1650S", 66, 0.80, 1};
    } else if (strncmp(hwMachine, "iPhone18,1", 10) == 0 ||
               strncmp(hwMachine, "iPhone18,2", 10) == 0) {
        /* iPhone 17 Pro / Pro Max (A19 Pro 6-core GPU + vapor chamber) */
        p = (ShimDevicePerfProfile){"A19 Pro", "GTX 1660 Ti / RTX 2060", 74, 0.95, 1};
    } else if (strncmp(hwMachine, "iPhone18,3", 10) == 0) {
        /* iPhone 17 (A19) */
        p = (ShimDevicePerfProfile){"A19", "GTX 1060", 64, 0.88, 1};
    } else if (strncmp(hwMachine, "iPhone17,1", 10) == 0 ||
               strncmp(hwMachine, "iPhone17,2", 10) == 0) {
        /* iPhone 16 Pro / Pro Max (A18 Pro) */
        p = (ShimDevicePerfProfile){"A18 Pro", "GTX 1060", 62, 0.90, 1};
    } else if (strncmp(hwMachine, "iPhone17,3", 10) == 0 ||
               strncmp(hwMachine, "iPhone17,4", 10) == 0) {
        /* iPhone 16 / 16 Plus (A18) */
        p = (ShimDevicePerfProfile){"A18", "GTX 1050 Ti", 52, 0.85, 0};
    } else if (strncmp(hwMachine, "iPhone17,5", 10) == 0) {
        /* iPhone 16e (A18 4-core GPU) */
        p = (ShimDevicePerfProfile){"A18 (4c)", "GTX 1050", 44, 0.85, 0};
    } else if (strncmp(hwMachine, "iPhone16,1", 10) == 0 ||
               strncmp(hwMachine, "iPhone16,2", 10) == 0) {
        /* iPhone 15 Pro / Pro Max (A17 Pro) */
        p = (ShimDevicePerfProfile){"A17 Pro", "GTX 1050 Ti / 1060", 54, 0.84, 1};
    } else if (strncmp(hwMachine, "iPhone15,2", 10) == 0 ||
               strncmp(hwMachine, "iPhone15,3", 10) == 0) {
        /* iPhone 14 Pro / Pro Max (A16) */
        p = (ShimDevicePerfProfile){"A16 Bionic", "GTX 1050", 44, 0.85, 1};
    } else if (strncmp(hwMachine, "iPhone15,", 9) == 0) {
        /* iPhone 15 / 15 Plus (A16) */
        p = (ShimDevicePerfProfile){"A16 Bionic", "GTX 1050", 44, 0.85, 0};
    } else if (strncmp(hwMachine, "iPhone14,2", 10) == 0 ||
               strncmp(hwMachine, "iPhone14,3", 10) == 0) {
        /* iPhone 13 Pro / Pro Max (A15 5-core GPU) */
        p = (ShimDevicePerfProfile){"A15 (5c)", "GTX 960 / 1050", 38, 0.85, 1};
    } else if (strncmp(hwMachine, "iPhone14,", 9) == 0) {
        /* iPhone 13 / 14 / SE3 */
        p = (ShimDevicePerfProfile){"A15 Bionic", "GTX 960", 35, 0.85, 0};
    } else if (strncmp(hwMachine, "iPhone12,", 9) == 0 ||
               strncmp(hwMachine, "iPhone13,", 9) == 0) {
        /* iPhone 11 / 12 (A13 / A14) */
        p = (ShimDevicePerfProfile){"A13 / A14", "GTX 750 Ti", 26, 0.82, 0};
    } else if (strncmp(hwMachine, "iPhone", 6) == 0) {
        /* Future / unrecognized iPhone models (e.g. iPhone19+) */
        p = (ShimDevicePerfProfile){"Apple A-Series", "RTX 2060", 78, 0.92, (screenHz >= 100.0) ? 1 : 0};
    } else if (strncmp(hwMachine, "iPad17,", 7) == 0) {
        /* iPad Pro M5+ */
        p = (ShimDevicePerfProfile){"Apple M5", "RTX 3060 Ti / 4060", 96, 1.00, 1};
    } else if (strncmp(hwMachine, "iPad16,3", 8) == 0 ||
               strncmp(hwMachine, "iPad16,4", 8) == 0 ||
               strncmp(hwMachine, "iPad16,5", 8) == 0 ||
               strncmp(hwMachine, "iPad16,6", 8) == 0) {
        /* iPad Pro M4 */
        p = (ShimDevicePerfProfile){"Apple M4", "RTX 3060 / RX 6600 XT", 88, 1.00, 1};
    } else if (strncmp(hwMachine, "iPad16,1", 8) == 0 ||
               strncmp(hwMachine, "iPad16,2", 8) == 0) {
        /* iPad mini 7 (A17 Pro) */
        p = (ShimDevicePerfProfile){"A17 Pro", "GTX 1050 Ti", 48, 0.92, 0};
    } else if (strncmp(hwMachine, "iPad15,3", 8) == 0 ||
               strncmp(hwMachine, "iPad15,4", 8) == 0 ||
               strncmp(hwMachine, "iPad15,5", 8) == 0 ||
               strncmp(hwMachine, "iPad15,6", 8) == 0) {
        /* iPad Air M3 */
        p = (ShimDevicePerfProfile){"Apple M3", "RTX 2060 / GTX 1660 Ti", 78, 0.96, 0};
    } else if (strncmp(hwMachine, "iPad15,7", 8) == 0 ||
               strncmp(hwMachine, "iPad15,8", 8) == 0) {
        /* iPad (A16) */
        p = (ShimDevicePerfProfile){"A16", "GTX 1050", 42, 0.95, 0};
    } else if (strncmp(hwMachine, "iPad14,8", 8) == 0 ||
               strncmp(hwMachine, "iPad14,9", 8) == 0 ||
               strncmp(hwMachine, "iPad14,10", 9) == 0 ||
               strncmp(hwMachine, "iPad14,11", 9) == 0) {
        /* iPad Air M2 */
        p = (ShimDevicePerfProfile){"Apple M2", "GTX 1660 / RTX 2060", 72, 0.96, 0};
    } else if (strncmp(hwMachine, "iPad14,3", 8) == 0 ||
               strncmp(hwMachine, "iPad14,4", 8) == 0 ||
               strncmp(hwMachine, "iPad14,5", 8) == 0 ||
               strncmp(hwMachine, "iPad14,6", 8) == 0) {
        /* iPad Pro M2 */
        p = (ShimDevicePerfProfile){"Apple M2", "GTX 1660 Ti / RTX 2060", 75, 1.00, 1};
    } else if (strncmp(hwMachine, "iPad14,1", 8) == 0 ||
               strncmp(hwMachine, "iPad14,2", 8) == 0) {
        /* iPad mini 6 (A15) */
        p = (ShimDevicePerfProfile){"A15", "GTX 960", 38, 0.92, 0};
    } else if (strncmp(hwMachine, "iPad13,4", 8) == 0 ||
               strncmp(hwMachine, "iPad13,5", 8) == 0 ||
               strncmp(hwMachine, "iPad13,6", 8) == 0 ||
               strncmp(hwMachine, "iPad13,7", 8) == 0 ||
               strncmp(hwMachine, "iPad13,8", 8) == 0 ||
               strncmp(hwMachine, "iPad13,9", 8) == 0 ||
               strncmp(hwMachine, "iPad13,10", 9) == 0 ||
               strncmp(hwMachine, "iPad13,11", 9) == 0) {
        /* iPad Pro M1 */
        p = (ShimDevicePerfProfile){"Apple M1", "GTX 1060 / 1650S", 64, 1.00, 1};
    } else if (strncmp(hwMachine, "iPad13,16", 9) == 0 ||
               strncmp(hwMachine, "iPad13,17", 9) == 0) {
        /* iPad Air M1 */
        p = (ShimDevicePerfProfile){"Apple M1", "GTX 1060", 62, 0.96, 0};
    } else if (strncmp(hwMachine, "iPad13,", 7) == 0) {
        /* iPad Air 4 (A14) */
        p = (ShimDevicePerfProfile){"A14", "GTX 750 Ti", 30, 0.95, 0};
    } else if (strncmp(hwMachine, "iPad8,", 6) == 0) {
        /* iPad Pro 2018/2020 (A12X/A12Z) */
        p = (ShimDevicePerfProfile){"A12X / A12Z", "GTX 750 Ti / 950", 34, 0.95, 1};
    } else if (strncmp(hwMachine, "iPad", 4) == 0) {
        p = (ShimDevicePerfProfile){"Apple M-Series", "RTX 3060", 85, 0.98, (screenHz >= 100.0) ? 1 : 0};
    } else if (strncmp(hwMachine, "arm64", 5) == 0 || strncmp(hwMachine, "x86_64", 6) == 0) {
        /* iOS Simulator on Apple Silicon Mac */
        p = (ShimDevicePerfProfile){"Apple Silicon (Sim)", "RTX 2060", 72, 1.00, (screenHz >= 100.0) ? 1 : 0};
    }
    return p;
}

/* Safe default FPS cap per device + Steam demand_score:
 * Keeps almost all titles at 60 FPS initially to prevent thermal throttling. */
static inline int shim_recommend_initial_fps_cap(const ShimDevicePerfProfile *dev,
                                                  double screenHz,
                                                  int steamDemandScore) {
    if (!dev) return 60;
    double effectivePower = (double)dev->gpuScore * dev->sustainedFactor;
    if (screenHz < 100.0) {
        return (steamDemandScore >= 75 && effectivePower < 40.0) ? 30 : 60;
    }
    if (steamDemandScore > 0 && steamDemandScore <= 18 && effectivePower >= 76.0 && dev->sustainedFactor >= 0.94) {
        return 120;
    }
    if (steamDemandScore > 0 && steamDemandScore <= 22 && effectivePower >= 65.0 && dev->sustainedFactor >= 0.90) {
        return 80;
    }
    return 60;
}

/* Adjusts GPU frame-time upgrade threshold to compensate for iOS GPU DVFS low-clock
 * states on thin-chassis devices (e.g. iPhone Air sustainedFactor <= 0.85) where a 60 FPS
 * cap runs at lower GPU frequency and inflates gpu_ms slightly without saturating p95. */
static inline double shim_compute_dvfs_adjusted_gpu_limit(const ShimDevicePerfProfile *dev,
                                                          double baseLimitMs,
                                                          double p95Ms,
                                                          double targetBudgetMs) {
    if (!dev || baseLimitMs <= 0.0 || targetBudgetMs <= 0.0) return baseLimitMs;
    double currentLikeLimit = targetBudgetMs * 1.55;
    if (p95Ms > 0.0 && p95Ms > currentLikeLimit) return baseLimitMs;
    double scale = (dev->sustainedFactor <= 0.85) ? 1.12 : 1.0;
    double adjusted = baseLimitMs * scale;
    double budgetCeiling = targetBudgetMs * 0.82;
    if (adjusted > budgetCeiling) {
        adjusted = (budgetCeiling > baseLimitMs) ? budgetCeiling : baseLimitMs;
    }
    return adjusted;
}

/* Returns 1 when boost prompts should be suppressed due to Serious/Critical thermal state
 * (thermalState >= 2) or sustained render FPS falling more than 8 FPS below targetCap.
 * Does not silently mutate a user-selected frame cap. */
static inline int shim_should_downgrade_or_suppress_boost(double renderFps,
                                                          int targetCap,
                                                          double p95Ms,
                                                          int thermalState) {
    (void)p95Ms;
    if (thermalState >= 2) return 1;
    if (targetCap > 0 && renderFps < (double)targetCap - 8.0) return 1;
    return 0;
}

/* Evaluates sustained runtime headroom to decide whether to show a gentle 80/120 FPS boost toast.
 * Returns 1 if an upgrade recommendation is warranted, 0 otherwise. */
static inline int shim_evaluate_runtime_fps_upgrade(const ShimDevicePerfProfile *dev,
                                                    double screenHz,
                                                    int currentCap,
                                                    int steamDemandScore,
                                                    double renderFps,
                                                    double gpuMs,
                                                    double p95Ms,
                                                    double cpuPercent,
                                                    int thermalState,
                                                    int lowPowerMode,
                                                    int *outPrimaryCap,
                                                    int *outSecondaryCap) {
    if (outPrimaryCap) *outPrimaryCap = 0;
    if (outSecondaryCap) *outSecondaryCap = 0;
    if (!dev || screenHz < 100.0 || thermalState != 0 || lowPowerMode != 0) return 0;
    if (shim_should_downgrade_or_suppress_boost(renderFps, currentCap, p95Ms, thermalState)) return 0;
    if (currentCap != 60 && currentCap != 80) return 0;

    if (renderFps < (double)currentCap - 2.5) return 0;
    double budgetLimit = (1000.0 / (double)currentCap) + 2.5;
    if (p95Ms > 0.0 && p95Ms > budgetLimit) return 0;

    int suppress120ForThermalEnvelope = (dev->sustainedFactor < 0.85 && steamDemandScore > 35);

    if (currentCap == 60) {
        double veryLightGpuLimit = shim_compute_dvfs_adjusted_gpu_limit(dev, 6.2, p95Ms, 1000.0 / 120.0);
        int veryLight = ((gpuMs > 0.05 && gpuMs <= veryLightGpuLimit) ||
                         (gpuMs <= 0.05 && cpuPercent > 0.1 && cpuPercent <= 185.0)) &&
                        (cpuPercent <= 280.0);
        if (veryLight) {
            if (dev->sustainedFactor >= 0.90 && (steamDemandScore == 0 || steamDemandScore <= 58)) {
                if (outPrimaryCap) *outPrimaryCap = 120;
                if (outSecondaryCap) *outSecondaryCap = 80;
            } else {
                if (outPrimaryCap) *outPrimaryCap = 80;
                if (outSecondaryCap) *outSecondaryCap = suppress120ForThermalEnvelope ? 0 : 120;
            }
            return 1;
        }
        double modLightGpuLimit = shim_compute_dvfs_adjusted_gpu_limit(dev, 9.6, p95Ms, 1000.0 / 80.0);
        int modLight = ((gpuMs > 0.05 && gpuMs <= modLightGpuLimit) ||
                        (gpuMs <= 0.05 && cpuPercent > 0.1 && cpuPercent <= 260.0)) &&
                       (cpuPercent <= 340.0);
        if (modLight) {
            if (outPrimaryCap) *outPrimaryCap = 80;
            if (outSecondaryCap) *outSecondaryCap = 0;
            return 1;
        }
        return 0;
    }

    /* currentCap == 80 */
    if (suppress120ForThermalEnvelope) return 0;
    double room120GpuLimit = shim_compute_dvfs_adjusted_gpu_limit(dev, 5.5, p95Ms, 1000.0 / 120.0);
    int roomFor120 = ((gpuMs > 0.05 && gpuMs <= room120GpuLimit) ||
                      (gpuMs <= 0.05 && cpuPercent > 0.1 && cpuPercent <= 170.0)) &&
                     (cpuPercent <= 250.0) &&
                     (steamDemandScore == 0 || steamDemandScore <= 58);
    if (roomFor120) {
        if (outPrimaryCap) *outPrimaryCap = 120;
        if (outSecondaryCap) *outSecondaryCap = 0;
        return 1;
    }
    return 0;
}

#ifdef __cplusplus
}
#endif

#endif /* SHIM_DEVICE_PERF_PROFILE_H */
