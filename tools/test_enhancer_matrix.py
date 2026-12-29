#!/usr/bin/env python3
"""Exhaustive permutation tests for AppKit_MetalEnhancer.m:
- Input size / viewport crop invariants (including 30->60 with gameDrawableSize < native)
- AutoHDR headroom evaluation (LCD bypass, OLED/MiniLED 10-bit PQ immediate engage)
- End-to-end Mac Metal GPU pipeline across Upscale x RCAS x FrameGen x AutoHDR x Deband x Format
"""
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import os
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
ENHANCER_M = os.path.join(ROOT, "shim", "overrides", "AppKit_MetalEnhancer.m")

HARNESS_OBJC = r"""
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#define SHIM_PACING_UNIT_TEST 1
#import "AppKit_MetalEnhancer.m"

static inline float pq_to_lin_nits203(float pq) {
    if (pq <= 0.0f) return 0.0f;
    const float m1 = 2610.0f / 16384.0f;
    const float m2 = 2523.0f / 32.0f;
    const float c1 = 3424.0f / 4096.0f;
    const float c2 = 2413.0f / 128.0f;
    const float c3 = 2392.0f / 128.0f;
    float p = powf(fmaxf(0.0f, fminf(1.0f, pq)), 1.0f / m2);
    float num = fmaxf(0.0f, p - c1);
    float den = fmaxf(1e-7f, c2 - c3 * p);
    float y = powf(num / den, 1.0f / m1);
    return y * (10000.0f / 203.0f);
}

static inline float half_to_float(uint16_t h) {
    uint32_t s = (uint32_t)(h & 0x8000u) << 16;
    uint32_t e = (uint32_t)(h & 0x7C00u) >> 10;
    uint32_t f = (uint32_t)(h & 0x03FFu);
    uint32_t bits;
    if (e == 0) {
        if (f == 0) {
            bits = s;
        } else {
            e = 113;
            while ((f & 0x0400u) == 0) { f <<= 1; e--; }
            f &= 0x03FFu;
            bits = s | (e << 23) | (f << 13);
        }
    } else if (e == 31) {
        bits = s | 0x7F800000u | (f << 13);
    } else {
        bits = s | ((e + 112u) << 23) | (f << 13);
    }
    float out;
    memcpy(&out, &bits, sizeof(out));
    return out;
}

static id<MTLTexture> make_tex(id<MTLDevice> dev, MTLPixelFormat fmt, NSUInteger w, NSUInteger h, MTLTextureUsage u, BOOL shared) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.storageMode = shared ? MTLStorageModeShared : MTLStorageModePrivate;
    td.usage = u;
    return [dev newTextureWithDescriptor:td];
}

static void dispatch2d(id<MTLComputeCommandEncoder> ce, id<MTLComputePipelineState> pso, NSUInteger w, NSUInteger h) {
    [ce setComputePipelineState:pso];
    MTLSize tg = MTLSizeMake(16, 16, 1);
    MTLSize grid = MTLSizeMake((w + 15) / 16, (h + 15) / 16, 1);
    [ce dispatchThreadgroups:grid threadsPerThreadgroup:tg];
}

int main(void) {
    @autoreleasepool {
        // 1. Exhaustive Input-Size & Viewport Crop Matrix
        const double scales[] = {1.0, 0.75, 0.67, 0.50};
        const double gameSizes[][2] = {
            {0.0, 0.0},
            {2736.0, 1260.0},
            {2052.0, 946.0},
            {1832.0, 844.0},
            {1368.0, 630.0},
            {1920.0, 1080.0},
        };
        int sizeCases = 0;
        for (int si = 0; si < 4; si++) {
            for (int gi = 0; gi < 6; gi++) {
                for (int upOrFg = 0; upOrFg <= 1; upOrFg++) {
                    for (int tp = 0; tp <= 1; tp++) {
                        double gw = gameSizes[gi][0], gh = gameSizes[gi][1];
                        ShimInputSizeResult r = ShimComputeEnhancerInputSize(
                            gw, gh, 2736.0, 1260.0, 2736.0, 1260.0, scales[si], upOrFg, tp);
                        assert(r.inW >= 64 && r.inH >= 64);
                        if (!tp && gw >= 64.0 && gh >= 64.0) {
                            assert(r.inW == (unsigned)llround(gw));
                            assert(r.inH == (unsigned)llround(gh));
                        }
                        sizeCases++;
                    }
                }
            }
        }
        // Specific Bug B regression: Native (scale=1.0) + 30->60 FG (upOrFg=1) + gameDrawableSize 2052x946
        ShimInputSizeResult bugB = ShimComputeEnhancerInputSize(2052.0, 946.0, 2736.0, 1260.0, 2736.0, 1260.0, 1.0, 1, 0);
        assert(bugB.inW == 2052 && bugB.inH == 946);
        // Specific Bug C regression (P6 mid-game upscale=off with HDR/RCAS active): upOrFg=0 + gameDrawableSize 1830x843
        ShimInputSizeResult bugC = ShimComputeEnhancerInputSize(1830.0, 843.0, 2736.0, 1260.0, 2736.0, 1260.0, 1.0, 0, 0);
        assert(bugC.inW == 1830 && bugC.inH == 843);

        // 1b. FrameCap x FrameGen x DisplayHz Pacing Matrix
        const int caps[] = {0, 30, 60, 80, 120};
        const double hzs[] = {60.0, 120.0};
        for (int hi = 0; hi < 2; hi++) {
            for (int ci = 0; ci < 5; ci++) {
                for (int mid = 0; mid <= 1; mid++) {
                    double dur = ShimOutputMinDuration(caps[ci], mid ? YES : NO, 0.020, hzs[hi]);
                    assert(isfinite(dur) && dur >= 0.0);
                    if (caps[ci] > 0) assert(dur > 0.0);
                }
            }
        }
        assert(fabs(ShimOutputMinDuration(30, YES, 1.0/30.0, 60.0) - (0.5 / 60.0)) < 1e-5);
        assert(fabs(ShimOutputMinDuration(60, YES, 1.0/60.0, 120.0) - (0.5 / 120.0)) < 1e-5);
        assert(fabs(ShimOutputMinDuration(80, NO, 1.0/80.0, 120.0) - (2.5 / 240.0)) < 1e-5);

        // 2. AutoHDR Headroom & Panel Profile Permutation Matrix
        const int profiles[] = {ShimPanelLCD, ShimPanelLCDSoftEDR, ShimPanelMiniLEDXDR, ShimPanelOLEDXDR, ShimPanelExternalHDR};
        const double pots[] = {1.0, 2.0, 4.0, 8.0, 4.0};
        const int modes[] = {ShimAutoHDROff, ShimAutoHDRNHDR, ShimAutoHDRPumbo, ShimAutoHDRBT2446A};
        for (int pi = 0; pi < 5; pi++) {
            for (int mi = 0; mi < 4; mi++) {
                for (int pq = 0; pq <= 1; pq++) {
                    double effCur = ShimEffectiveEDRHeadroomForEval(profiles[pi], pots[pi], 1.0, pq);
                    ShimAutoHDRParams p = ShimComputeAutoHDRParams(modes[mi], profiles[pi], pots[pi], effCur);
                    if (mi == 0 || profiles[pi] == ShimPanelLCD) {
                        assert(p.engaged == 0);
                    }
                    if (pq == 1 && mi > 0 && (profiles[pi] == ShimPanelOLEDXDR || profiles[pi] == ShimPanelMiniLEDXDR || profiles[pi] == ShimPanelExternalHDR)) {
                        // Bug C fix: 10-bit PQ on XDR/HDR engages immediately even if currentEDR starts at 1.00
                        assert(p.engaged == 1);
                        assert(p.headroom >= 2.79f);
                    }
                }
            }
        }

        // 3. Full Metal GPU End-to-End Shader Pipeline Permutation Matrix
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev || [dev.name localizedCaseInsensitiveContainsString:@"Paravirt"]) {
            printf("SKIP_NO_METAL_DEVICE\n");
            return 77;
        }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        assert(q != nil);

        NSError *err = nil;
        NSString *src = [NSString stringWithUTF8String:ShimGetEnhancerMSLSource()];
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
        if (!lib) {
            fprintf(stderr, "MSL compile error: %s\n", err.localizedDescription.UTF8String);
            return 2;
        }
        id<MTLComputePipelineState> psoUp = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"enh_upscale_fallback"] error:&err];
        id<MTLComputePipelineState> psoRcas = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"enh_rcas_sharpen"] error:&err];
        id<MTLComputePipelineState> psoLuma = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"enh_luma_down4"] error:&err];
        id<MTLComputePipelineState> psoFlow = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"enh_flow_estimate"] error:&err];
        id<MTLComputePipelineState> psoSmooth = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"enh_flow_smooth"] error:&err];
        id<MTLComputePipelineState> psoMid = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"enh_synthesize_mid"] error:&err];
        id<MTLComputePipelineState> psoHdr = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"enh_autohdr_present"] error:&err];
        assert(psoUp && psoRcas && psoLuma && psoFlow && psoSmooth && psoMid && psoHdr);

        const NSUInteger outW = 256, outH = 128;
        const NSUInteger inDims[][2] = {
            {256, 128}, // 100% Native
            {192, 96},  // 75% Quality / Bug B 2052x946 aspect inside 2736x1260
            {172, 86},  // 67% Balanced
            {128, 64},  // 50% Performance
        };
        const float rcasVals[] = {0.0f, 0.40f, 0.65f};
        const MTLPixelFormat dstFmts[] = {MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGBA16Float, MTLPixelFormatBGR10A2Unorm};

        MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        id<MTLTexture> stageA = make_tex(dev, MTLPixelFormatBGRA8Unorm, outW, outH, rw, NO);
        id<MTLTexture> stageB = make_tex(dev, MTLPixelFormatBGRA8Unorm, outW, outH, rw, NO);
        id<MTLTexture> prevTex = make_tex(dev, MTLPixelFormatBGRA8Unorm, outW, outH, rw, NO);
        id<MTLTexture> midTex = make_tex(dev, MTLPixelFormatBGRA8Unorm, outW, outH, rw, NO);
        id<MTLTexture> lumaCurr = make_tex(dev, MTLPixelFormatR16Float, outW / 4, outH / 4, rw, NO);
        id<MTLTexture> lumaPrev = make_tex(dev, MTLPixelFormatR16Float, outW / 4, outH / 4, rw, NO);
        id<MTLTexture> flowRaw = make_tex(dev, MTLPixelFormatRG16Float, outW / 32, outH / 32, rw, NO);
        id<MTLTexture> flowSmooth = make_tex(dev, MTLPixelFormatRG16Float, outW / 32, outH / 32, rw, NO);

        int gpuRuns = 0;
        double pqHighlightMeans[4][3]; // [hdrMode][dstIdx] across Off/NHDR/Pumbo/BT2446A
        memset(pqHighlightMeans, 0, sizeof(pqHighlightMeans));

        for (int ii = 0; ii < 4; ii++) {
            NSUInteger inW = inDims[ii][0], inH = inDims[ii][1];
            id<MTLTexture> inTex = make_tex(dev, MTLPixelFormatBGRA8Unorm, inW, inH, MTLTextureUsageShaderRead, YES);
            id<MTLTexture> inPrev = make_tex(dev, MTLPixelFormatBGRA8Unorm, inW, inH, MTLTextureUsageShaderRead, YES);
            uint8_t *px = (uint8_t *)malloc(inW * inH * 4);
            uint8_t *pxPrev = (uint8_t *)malloc(inW * inH * 4);
            for (NSUInteger y = 0; y < inH; y++) {
                for (NSUInteger x = 0; x < inW; x++) {
                    // Uniform bright-enough checkerboard + gradient spanning mid-gray (~128) to bright (~240)
                    // Bottom-right quadrant intentionally bright (>160) so any viewport L-crop bug shows black immediately!
                    double u = (double)x / (double)(inW - 1);
                    double v = (double)y / (double)(inH - 1);
                    uint8_t val = (uint8_t)llround(90.0 + 150.0 * (0.5 * u + 0.5 * v));
                    if (x > inW / 4 && x < inW / 2 && y > inH / 4 && y < inH / 2) val = 128; // exact mid-gray patch
                    NSUInteger idx = (y * inW + x) * 4;
                    px[idx + 0] = val; px[idx + 1] = (uint8_t)(val > 20 ? val - 10 : val); px[idx + 2] = val; px[idx + 3] = 255;
                    NSUInteger idxP = (y * inW + ((x + 2) % inW)) * 4;
                    pxPrev[idxP + 0] = val; pxPrev[idxP + 1] = val; pxPrev[idxP + 2] = val; pxPrev[idxP + 3] = 255;
                }
            }
            [inTex replaceRegion:MTLRegionMake2D(0, 0, inW, inH) mipmapLevel:0 withBytes:px bytesPerRow:inW * 4];
            [inPrev replaceRegion:MTLRegionMake2D(0, 0, inW, inH) mipmapLevel:0 withBytes:pxPrev bytesPerRow:inW * 4];
            free(px);
            free(pxPrev);

            // Prepare prevTex at outW x outH once
            {
                id<MTLCommandBuffer> cb0 = [q commandBuffer];
                if (inW != outW || inH != outH) {
                    id<MTLComputeCommandEncoder> ce = [cb0 computeCommandEncoder];
                    [ce setTexture:inPrev atIndex:0];
                    [ce setTexture:prevTex atIndex:1];
                    dispatch2d(ce, psoUp, outW, outH);
                    [ce endEncoding];
                } else {
                    id<MTLBlitCommandEncoder> bl = [cb0 blitCommandEncoder];
                    [bl copyFromTexture:inPrev toTexture:prevTex];
                    [bl endEncoding];
                }
                id<MTLComputeCommandEncoder> ceL = [cb0 computeCommandEncoder];
                [ceL setTexture:prevTex atIndex:0];
                [ceL setTexture:lumaPrev atIndex:1];
                dispatch2d(ceL, psoLuma, outW / 4, outH / 4);
                [ceL endEncoding];
                [cb0 commit];
                [cb0 waitUntilCompleted];
            }

            for (int ri = 0; ri < 3; ri++) {
                for (int fgi = 0; fgi <= 1; fgi++) {
                    for (int hi = 0; hi < 4; hi++) {
                        for (int di = 0; di < 3; di++) {
                            // Test Deband Off/Low/Medium subset across combinations
                            int db = (ri + fgi + hi + di) % 3;
                            MTLPixelFormat df = dstFmts[di];
                            id<MTLTexture> dstTex = make_tex(dev, df, outW, outH, rw, YES);

                            id<MTLCommandBuffer> cb = [q commandBuffer];
                            id<MTLTexture> curr = inTex;
                            if (inW != outW || inH != outH) {
                                id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                                [ce setTexture:inTex atIndex:0];
                                [ce setTexture:stageA atIndex:1];
                                dispatch2d(ce, psoUp, outW, outH);
                                [ce endEncoding];
                                curr = stageA;
                            } else {
                                id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
                                [bl copyFromTexture:inTex toTexture:stageA];
                                [bl endEncoding];
                                curr = stageA;
                            }
                            if (rcasVals[ri] > 0.0f) {
                                struct { float s; uint32_t h; } ru = {rcasVals[ri], 0u};
                                id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                                [ce setComputePipelineState:psoRcas];
                                [ce setTexture:curr atIndex:0];
                                [ce setTexture:stageB atIndex:1];
                                [ce setBytes:&ru length:sizeof(ru) atIndex:0];
                                dispatch2d(ce, psoRcas, outW, outH);
                                [ce endEncoding];
                                curr = stageB;
                            }
                            id<MTLTexture> presentSrc = curr;
                            if (fgi == 1) {
                                id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                                [ce setTexture:curr atIndex:0];
                                [ce setTexture:lumaCurr atIndex:1];
                                dispatch2d(ce, psoLuma, outW / 4, outH / 4);

                                [ce setTexture:lumaPrev atIndex:0];
                                [ce setTexture:lumaCurr atIndex:1];
                                [ce setTexture:flowRaw atIndex:2];
                                dispatch2d(ce, psoFlow, outW / 32, outH / 32);

                                [ce setTexture:flowRaw atIndex:0];
                                [ce setTexture:flowSmooth atIndex:1];
                                dispatch2d(ce, psoSmooth, outW / 32, outH / 32);

                                [ce setTexture:prevTex atIndex:0];
                                [ce setTexture:curr atIndex:1];
                                [ce setTexture:flowSmooth atIndex:2];
                                [ce setTexture:midTex atIndex:3];
                                dispatch2d(ce, psoMid, outW, outH);
                                [ce endEncoding];
                                presentSrc = midTex;
                            }

                            int pqFlag = (df == MTLPixelFormatBGR10A2Unorm) ? 1 : 0;
                            double effCur = ShimEffectiveEDRHeadroomForEval(ShimPanelOLEDXDR, 8.0, pqFlag ? 1.0 : 4.0, pqFlag);
                            ShimAutoHDRParams hp = ShimComputeAutoHDRParams(modes[hi], ShimPanelOLEDXDR, 8.0, effCur);
                            if (df == MTLPixelFormatBGRA8Unorm) hp.engaged = 0;

                            struct {
                                float k1, k2, k3, p, headroom, shoulder;
                                uint32_t inputIsLinear, engaged, algo;
                                float satBoost;
                                uint32_t debandMode, outputPQ;
                            } hu = {
                                hp.k1, hp.k2, hp.k3, hp.p, hp.headroom, hp.shoulder,
                                0u, (uint32_t)hp.engaged, (uint32_t)hp.algo,
                                hp.satBoost, (uint32_t)(hp.engaged ? db : 0),
                                (df == MTLPixelFormatBGR10A2Unorm) ? 1u : ((df == MTLPixelFormatBGRA8Unorm) ? 2u : 0u)
                            };
                            id<MTLComputeCommandEncoder> ceH = [cb computeCommandEncoder];
                            [ceH setComputePipelineState:psoHdr];
                            [ceH setTexture:presentSrc atIndex:0];
                            [ceH setTexture:dstTex atIndex:1];
                            [ceH setBytes:&hu length:sizeof(hu) atIndex:0];
                            dispatch2d(ceH, psoHdr, outW, outH);
                            [ceH endEncoding];

                            [cb commit];
                            [cb waitUntilCompleted];
                            assert(cb.status == MTLCommandBufferStatusCompleted);

                            // Verify corner & mid-gray pixels for every run:
                            if (df == MTLPixelFormatBGRA8Unorm) {
                                uint8_t *outB = (uint8_t *)malloc(outW * outH * 4);
                                [dstTex getBytes:outB bytesPerRow:outW * 4 fromRegion:MTLRegionMake2D(0, 0, outW, outH) mipmapLevel:0];
                                // Bottom-right pixel (outW-10, outH-10) must be bright (>190) — ZERO black L-crop!
                                NSUInteger brIdx = ((outH - 10) * outW + (outW - 10)) * 4;
                                assert(outB[brIdx + 2] > 180);
                                // Mid-gray patch at ~(outW*3/8, outH*3/8) MUST stay ~128 (no gamma crush when outputPQ==2!)
                                if (fgi == 0 && rcasVals[ri] == 0.0f) {
                                    NSUInteger midIdx = ((outH * 3 / 8) * outW + (outW * 3 / 8)) * 4;
                                    assert(outB[midIdx + 2] >= 122 && outB[midIdx + 2] <= 134);
                                }
                                free(outB);
                            } else if (df == MTLPixelFormatRGBA16Float) {
                                uint16_t *outH16 = (uint16_t *)malloc(outW * outH * 8);
                                [dstTex getBytes:outH16 bytesPerRow:outW * 8 fromRegion:MTLRegionMake2D(0, 0, outW, outH) mipmapLevel:0];
                                NSUInteger brIdx = ((outH - 10) * outW + (outW - 10)) * 4;
                                float brR = half_to_float(outH16[brIdx + 0]);
                                assert(isfinite(brR) && brR > 0.45f);
                                if (ii == 0 && ri == 0 && fgi == 0) {
                                    // Record mid-bright pixel (~190/255) for algorithm differentiation check
                                    NSUInteger sampIdx = ((outH * 7 / 10) * outW + (outW * 7 / 10)) * 4;
                                    pqHighlightMeans[hi][di] = half_to_float(outH16[sampIdx + 0]);
                                }
                                free(outH16);
                            } else if (df == MTLPixelFormatBGR10A2Unorm) {
                                uint32_t *out32 = (uint32_t *)malloc(outW * outH * 4);
                                [dstTex getBytes:out32 bytesPerRow:outW * 4 fromRegion:MTLRegionMake2D(0, 0, outW, outH) mipmapLevel:0];
                                NSUInteger brIdx = ((outH - 10) * outW + (outW - 10));
                                uint32_t r10 = (out32[brIdx] >> 20) & 0x3FFu;
                                float pqR = (float)r10 / 1023.0f;
                                assert(pqR > 0.35f);
                                if (ii == 0 && ri == 0 && fgi == 0) {
                                    NSUInteger sampIdx = ((outH * 7 / 10) * outW + (outW * 7 / 10));
                                    uint32_t sr10 = (out32[sampIdx] >> 20) & 0x3FFu;
                                    pqHighlightMeans[hi][di] = pq_to_lin_nits203((float)sr10 / 1023.0f);
                                }
                                free(out32);
                            }
                            gpuRuns++;
                        }
                    }
                }
            }
        }

        // Verify HDR modes produce measurably distinct outputs in both FP16 (di=1) and 10-bit PQ (di=2)
        for (int di = 1; di <= 2; di++) {
            double offVal = pqHighlightMeans[0][di];
            double nhdrVal = pqHighlightMeans[1][di];
            double pumboVal = pqHighlightMeans[2][di];
            double btVal = pqHighlightMeans[3][di];
            assert(nhdrVal > offVal * 1.15);
            assert(pumboVal > offVal * 1.15);
            assert(btVal > offVal * 1.15);
            assert(fabs(nhdrVal - pumboVal) > 0.02);
            assert(fabs(pumboVal - btVal) > 0.02);
        }

        printf("MATRIX OK: sizeCases=%d gpuRuns=%d fp16=(%.3f,%.3f,%.3f,%.3f) pq10=(%.3f,%.3f,%.3f,%.3f)\n",
               sizeCases, gpuRuns,
               pqHighlightMeans[0][1], pqHighlightMeans[1][1], pqHighlightMeans[2][1], pqHighlightMeans[3][1],
               pqHighlightMeans[0][2], pqHighlightMeans[1][2], pqHighlightMeans[2][2], pqHighlightMeans[3][2]);
    }
    return 0;
}
"""


class EnhancerMatrixTests(unittest.TestCase):
    def test_full_permutation_matrix(self):
        with tempfile.TemporaryDirectory() as td:
            mm = os.path.join(td, "harness.m")
            binp = os.path.join(td, "harness")
            with open(mm, "w") as f:
                f.write(HARNESS_OBJC)
            res = subprocess.run(
                [
                    "clang", "-fobjc-arc", "-Wall", "-Werror",
                    "-I", os.path.dirname(ENHANCER_M),
                    mm, "-framework", "Foundation", "-framework", "Metal",
                    "-o", binp,
                ],
                capture_output=True, text=True,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            run = subprocess.run([binp], capture_output=True, text=True)
            if run.returncode == 77 and "SKIP_NO_METAL_DEVICE" in run.stdout:
                self.skipTest("no Metal GPU available on headless runner")
            self.assertEqual(run.returncode, 0, f"enhancer_matrix failed:\n{run.stdout}\n{run.stderr}")
            self.assertIn("MATRIX OK:", run.stdout)


if __name__ == "__main__":
    unittest.main()
