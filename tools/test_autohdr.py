#!/usr/bin/env python3
"""Host CPU + macOS Metal GPU verification for AppKit_MetalEnhancer.m Auto HDR pipeline."""
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import csv
import math
import os
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
ENHANCER_M = os.path.join(ROOT, "shim", "overrides", "AppKit_MetalEnhancer.m")
NHDR_DETAIL_CSV = os.environ.get("NHDR_DETAIL_CSV", "")

HARNESS_OBJC = r"""
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <math.h>
#include <stdio.h>
#define SHIM_PACING_UNIT_TEST 1
#import "AppKit_MetalEnhancer.m"

typedef struct {
    float k1, k2, k3, p, headroom, shoulder;
    uint32_t inputIsLinear;
    uint32_t engaged;
    uint32_t algo;
    float satBoost;
    uint32_t debandMode;
    uint32_t outputPQ;
} TestUniforms;

typedef struct {
    float sharpness;
    uint32_t isHDR;
} TestRCASUniforms;

static float f16_to_f32(uint16_t h) {
    uint32_t s = (h & 0x8000u) << 16;
    uint32_t e = (h >> 10) & 0x1Fu;
    uint32_t m = h & 0x03FFu;
    uint32_t out;
    if (e == 0) {
        if (m == 0) {
            out = s;
        } else {
            e = 1;
            while ((m & 0x0400u) == 0) { m <<= 1; e--; }
            m &= 0x03FFu;
            out = s | ((e + (127 - 15)) << 23) | (m << 13);
        }
    } else if (e == 31) {
        out = s | 0x7F800000u | (m << 13);
    } else {
        out = s | ((e + (127 - 15)) << 23) | (m << 13);
    }
    float f = 0.0f;
    memcpy(&f, &out, 4);
    return f;
}

static double srgb_lin(int c) {
    double u = c / 255.0;
    return (u <= 0.04045) ? (u / 12.92) : pow((u + 0.055) / 1.055, 2.4);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        // 1. Device profile mapping & recommendation checks
        assert(ShimDetectPanelProfile("iPad14,3", NO, 1.0) == ShimPanelLCD);
        assert(ShimDetectPanelProfile("iPad14,3", NO, 2.0) == ShimPanelLCDSoftEDR);
        assert(ShimDetectPanelProfile("iPad14,3", YES, 4.0) == ShimPanelExternalHDR);
        assert(ShimDetectPanelProfile("iPad14,5", NO, 4.0) == ShimPanelMiniLEDXDR);
        assert(ShimDetectPanelProfile("iPad13,8", NO, 4.0) == ShimPanelMiniLEDXDR);
        assert(ShimDetectPanelProfile("iPad16,3", NO, 4.0) == ShimPanelOLEDXDR);
        assert(ShimDetectPanelProfile("iPhone17,1", NO, 3.0) == ShimPanelOLEDXDR);

        assert(ShimRecommendAutoHDRForPanel(ShimPanelLCD, 1.0) == ShimAutoHDROff);
        assert(ShimRecommendAutoHDRForPanel(ShimPanelOLEDXDR, 4.0) == ShimAutoHDRNHDR);
        assert(ShimRecommendAutoHDRForPanel(ShimPanelExternalHDR, 3.6) == ShimAutoHDRNHDR);
        assert(ShimRecommendAutoHDRForPanel(ShimPanelMiniLEDXDR, 3.5) == ShimAutoHDRPumbo);
        assert(ShimRecommendAutoHDRForPanel(ShimPanelLCDSoftEDR, 2.0) == ShimAutoHDRBT2446A);

        // 2. Engage/bypass gates
        ShimAutoHDRParams pOff = ShimComputeAutoHDRParams(ShimAutoHDROff, ShimPanelOLEDXDR, 4.2, 4.2);
        assert(pOff.engaged == 0);
        ShimAutoHDRParams pLcd = ShimComputeAutoHDRParams(ShimAutoHDRStandard, ShimPanelLCD, 1.0, 1.0);
        assert(pLcd.engaged == 0);
        ShimAutoHDRParams pLowHeadroom = ShimComputeAutoHDRParams(ShimAutoHDRStandard, ShimPanelExternalHDR, 4.0, 1.05);
        assert(pLowHeadroom.engaged == 0);

        // 3. Standard NHDR curve math at H=4.1516 (240 * 4.1516 = 996.38 nit)
        ShimAutoHDRParams pStd = ShimComputeAutoHDRParams(ShimAutoHDRNHDR, ShimPanelOLEDXDR, 5.0, 4.1516);
        assert(pStd.engaged == 1);
        assert(fabsf(pStd.headroom - 4.1516f) < 1e-4f);
        assert(ShimAutoHDREvalGain(0.0f, &pStd) == 0.0f);
        float gMid = ShimAutoHDREvalGain((float)srgb_lin(128), &pStd);
        assert(gMid > 0.95f && gMid < 1.03f); // neutral midtone preservation
        float gWhite = ShimAutoHDREvalGain(1.0f, &pStd);
        assert(fabsf(gWhite - 4.1516f) < 1e-3f);

        // Mini-LED XDR with NHDR has gentle shoulder at top
        ShimAutoHDRParams pMini = ShimComputeAutoHDRParams(ShimAutoHDRNHDR, ShimPanelMiniLEDXDR, 4.0, 3.5);
        assert(pMini.engaged == 1 && pMini.shoulder > 0.05f);

        // 4. Actual Mac Metal GPU execution of production enh_autohdr_present MSL
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev || [dev.name localizedCaseInsensitiveContainsString:@"Paravirt"]) {
            printf("SKIP_NO_METAL_DEVICE\n");
            return 77;
        }
        NSError *err = nil;
        NSString *src = [NSString stringWithUTF8String:ShimGetEnhancerMSLSource()];
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
        if (!lib) { fprintf(stderr, "MSL compile error: %s\n", err.localizedDescription.UTF8String); return 2; }
        id<MTLFunction> fn = [lib newFunctionWithName:@"enh_autohdr_present"];
        assert(fn != nil);
        id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&err];
        assert(pso != nil);

        MTLTextureDescriptor *tdIn = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:256 height:1 mipmapped:NO];
        tdIn.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> inTex = [dev newTextureWithDescriptor:tdIn];
        uint8_t bgra[256 * 4];
        for (int c = 0; c < 256; c++) {
            bgra[c * 4 + 0] = (uint8_t)c;
            bgra[c * 4 + 1] = (uint8_t)c;
            bgra[c * 4 + 2] = (uint8_t)c;
            bgra[c * 4 + 3] = 255;
        }
        [inTex replaceRegion:MTLRegionMake2D(0, 0, 256, 1) mipmapLevel:0 withBytes:bgra bytesPerRow:256 * 4];

        MTLTextureDescriptor *tdOut = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:256 height:1 mipmapped:NO];
        tdOut.usage = MTLTextureUsageShaderWrite;
        tdOut.storageMode = MTLStorageModeShared;
        id<MTLTexture> outTex = [dev newTextureWithDescriptor:tdOut];

        TestUniforms u = { pStd.k1, pStd.k2, pStd.k3, pStd.p, pStd.headroom, pStd.shoulder, 0u, 1u, (uint32_t)pStd.algo, pStd.satBoost, 0u, 0u };
        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:pso];
        [ce setTexture:inTex atIndex:0];
        [ce setTexture:outTex atIndex:1];
        [ce setBytes:&u length:sizeof(u) atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(16, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
        [ce endEncoding];
        [cb commit];
        [cb waitUntilCompleted];

        uint16_t rawOut[256 * 4];
        [outTex getBytes:rawOut bytesPerRow:256 * 8 fromRegion:MTLRegionMake2D(0, 0, 256, 1) mipmapLevel:0];

        FILE *fp = (argc > 1) ? fopen(argv[1], "w") : NULL;
        for (int c = 0; c < 256; c++) {
            float r = f16_to_f32(rawOut[c * 4 + 0]);
            float g = f16_to_f32(rawOut[c * 4 + 1]);
            float b = f16_to_f32(rawOut[c * 4 + 2]);
            float a = f16_to_f32(rawOut[c * 4 + 3]);
            // D65 neutral check & opacity
            assert(fabsf(r - g) < 1e-3f && fabsf(b - g) < 1e-3f);
            assert(fabsf(a - 1.0f) < 1e-3f);
            double yl = srgb_lin(c);
            double cpuVal = yl * (double)ShimAutoHDREvalGain((float)yl, &pStd);
            assert(fabs((double)g - cpuVal) < 0.015);
            if (fp) fprintf(fp, "%d,%.6f,%.6f\n", c, g * 240.0, cpuVal * 240.0);
        }
        if (fp) fclose(fp);

        // 5. Metal GPU enh_autohdr_mirror_fit 4:3 (160x120) -> 16:9 (320x180) aspect-fit + HDR peak test
        id<MTLFunction> fnMir = [lib newFunctionWithName:@"enh_autohdr_mirror_fit"];
        assert(fnMir != nil);
        id<MTLComputePipelineState> psoMir = [dev newComputePipelineStateWithFunction:fnMir error:&err];
        assert(psoMir != nil);

        const int mw = 160, mh = 120;
        const int ow = 320, oh = 180;
        MTLTextureDescriptor *tdMirIn = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:mw height:mh mipmapped:NO];
        tdMirIn.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> mirIn = [dev newTextureWithDescriptor:tdMirIn];
        uint8_t *whiteBuf = (uint8_t *)malloc((size_t)mw * mh * 4);
        memset(whiteBuf, 255, (size_t)mw * mh * 4);
        [mirIn replaceRegion:MTLRegionMake2D(0, 0, mw, mh) mipmapLevel:0 withBytes:whiteBuf bytesPerRow:mw * 4];
        free(whiteBuf);

        MTLTextureDescriptor *tdMirOut = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:ow height:oh mipmapped:NO];
        tdMirOut.usage = MTLTextureUsageShaderWrite;
        tdMirOut.storageMode = MTLStorageModeShared;
        id<MTLTexture> mirOut = [dev newTextureWithDescriptor:tdMirOut];

        id<MTLCommandBuffer> cbM = [q commandBuffer];
        id<MTLComputeCommandEncoder> ceM = [cbM computeCommandEncoder];
        [ceM setComputePipelineState:psoMir];
        [ceM setTexture:mirIn atIndex:0];
        [ceM setTexture:mirOut atIndex:1];
        [ceM setBytes:&u length:sizeof(u) atIndex:0];
        [ceM dispatchThreadgroups:MTLSizeMake((ow + 15) / 16, (oh + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [ceM endEncoding];
        [cbM commit];
        [cbM waitUntilCompleted];

        uint16_t *mirRaw = (uint16_t *)malloc((size_t)ow * oh * 8);
        [mirOut getBytes:mirRaw bytesPerRow:ow * 8 fromRegion:MTLRegionMake2D(0, 0, ow, oh) mipmapLevel:0];
        int midY = 90;
        // Left & right pillarbox bars must be pure black (0.0)
        assert(fabsf(f16_to_f32(mirRaw[(midY * ow + 0) * 4 + 0])) < 1e-4f);
        assert(fabsf(f16_to_f32(mirRaw[(midY * ow + (ow - 1)) * 4 + 0])) < 1e-4f);
        // Center pixel must hit H=4.1516 peak
        float cR = f16_to_f32(mirRaw[(midY * ow + 160) * 4 + 0]);
        float cG = f16_to_f32(mirRaw[(midY * ow + 160) * 4 + 1]);
        float cB = f16_to_f32(mirRaw[(midY * ow + 160) * 4 + 2]);
        assert(fabsf(cR - 4.1516f) < 0.02f && fabsf(cG - 4.1516f) < 0.02f && fabsf(cB - 4.1516f) < 0.02f);
        free(mirRaw);

        // 6. Target display smart upscale + FrameGen recommendation test
        ShimDisplayRecommendation rTV = ShimRecommendForDisplay(3840, 2160, 60.0);
        assert(rTV.upscaleMode == ShimUpscalePerformance);
        assert(fabs(rTV.scale - 0.50) < 1e-6);
        assert(rTV.renderW == 1920 && rTV.renderH == 1080);
        assert(rTV.frameGenMode == ShimFrameGenOff);

        ShimDisplayRecommendation riPad13 = ShimRecommendForDisplay(2752, 2064, 120.0);
        assert(riPad13.upscaleMode == ShimUpscaleBalanced);
        assert(fabs(riPad13.scale - 0.67) < 1e-6);
        assert(riPad13.renderW == 1844 && riPad13.renderH == 1384);
        assert(riPad13.frameGenMode == ShimFrameGenAuto2x);

        ShimDisplayRecommendation rAir = ShimRecommendForDisplay(2736, 1260, 120.0);
        assert(rAir.upscaleMode == ShimUpscaleQuality);
        assert(fabs(rAir.scale - 0.75) < 1e-6);
        assert(rAir.renderW == 2052 && rAir.renderH == 946);
        assert(rAir.frameGenMode == ShimFrameGenAuto2x);

        ShimDisplayRecommendation rPad = ShimRecommendForDisplay(2388, 1668, 120.0);
        assert(rPad.upscaleMode == ShimUpscaleQuality);
        assert(fabs(rPad.scale - 0.75) < 1e-6);
        assert(rPad.renderW == 1792 && rPad.renderH == 1252);
        assert(rPad.frameGenMode == ShimFrameGenAuto2x);

        ShimDisplayRecommendation rFHD = ShimRecommendForDisplay(1920, 1080, 60.0);
        assert(rFHD.upscaleMode == ShimUpscaleOff);
        assert(fabs(rFHD.scale - 1.0) < 1e-6);
        assert(rFHD.renderW == 1920 && rFHD.renderH == 1080);
        assert(rFHD.frameGenMode == ShimFrameGenOff);

        // 7. Metal GPU 3-algorithm comparison at H=2.0 (LCD Soft EDR)
        int algos[3] = { ShimAutoHDRNHDR, ShimAutoHDRPumbo, ShimAutoHDRBT2446A };
        float midGains[3] = {0};
        for (int ai = 0; ai < 3; ai++) {
            ShimAutoHDRParams pa = ShimComputeAutoHDRParams(algos[ai], ShimPanelLCDSoftEDR, 2.0, 2.0);
            assert(pa.engaged == 1);
            TestUniforms ua = { pa.k1, pa.k2, pa.k3, pa.p, pa.headroom, pa.shoulder, 0u, 1u, (uint32_t)pa.algo, pa.satBoost, 0u, 0u };
            id<MTLCommandBuffer> cbA = [q commandBuffer];
            id<MTLComputeCommandEncoder> ceA = [cbA computeCommandEncoder];
            [ceA setComputePipelineState:pso];
            [ceA setTexture:inTex atIndex:0];
            [ceA setTexture:outTex atIndex:1];
            [ceA setBytes:&ua length:sizeof(ua) atIndex:0];
            [ceA dispatchThreadgroups:MTLSizeMake(16, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
            [ceA endEncoding];
            [cbA commit];
            [cbA waitUntilCompleted];

            uint16_t algoRaw[256 * 4];
            [outTex getBytes:algoRaw bytesPerRow:256 * 8 fromRegion:MTLRegionMake2D(0, 0, 256, 1) mipmapLevel:0];
            assert(fabsf(f16_to_f32(algoRaw[0 * 4 + 1])) < 1e-4f);
            float prevG = -1.0f;
            for (int c = 0; c < 256; c++) {
                float gv = f16_to_f32(algoRaw[c * 4 + 1]);
                assert(gv >= prevG - 1e-3f);
                prevG = gv;
            }
            float peakG = f16_to_f32(algoRaw[255 * 4 + 1]);
            assert(fabsf(peakG - 2.0f) < 0.02f);
            midGains[ai] = f16_to_f32(algoRaw[128 * 4 + 1]) / (float)srgb_lin(128);
        }
        assert(midGains[0] < 1.05f);
        assert(midGains[1] > 1.08f && midGains[1] > midGains[0]);
        assert(midGains[2] > 1.40f && midGains[2] > midGains[1]);

        // 8. Metal GPU enh_rcas_sharpen flat invariance + step-edge sharpen without [0,1] overshoot
        id<MTLFunction> fnRCAS = [lib newFunctionWithName:@"enh_rcas_sharpen"];
        assert(fnRCAS != nil);
        id<MTLComputePipelineState> psoRCAS = [dev newComputePipelineStateWithFunction:fnRCAS error:&err];
        assert(psoRCAS != nil);

        MTLTextureDescriptor *tdRIn = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:16 height:16 mipmapped:NO];
        tdRIn.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> rIn = [dev newTextureWithDescriptor:tdRIn];
        MTLTextureDescriptor *tdROut = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:16 height:16 mipmapped:NO];
        tdROut.usage = MTLTextureUsageShaderWrite;
        tdROut.storageMode = MTLStorageModeShared;
        id<MTLTexture> rOut = [dev newTextureWithDescriptor:tdROut];

        uint8_t rBuf[16 * 16 * 4];
        memset(rBuf, 128, sizeof(rBuf));
        [rIn replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:rBuf bytesPerRow:16 * 4];
        TestRCASUniforms ru = { 0.65f, 0u };
        id<MTLCommandBuffer> cbR1 = [q commandBuffer];
        id<MTLComputeCommandEncoder> ceR1 = [cbR1 computeCommandEncoder];
        [ceR1 setComputePipelineState:psoRCAS];
        [ceR1 setTexture:rIn atIndex:0];
        [ceR1 setTexture:rOut atIndex:1];
        [ceR1 setBytes:&ru length:sizeof(ru) atIndex:0];
        [ceR1 dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [ceR1 endEncoding];
        [cbR1 commit];
        [cbR1 waitUntilCompleted];

        uint16_t rOutRaw[16 * 16 * 4];
        [rOut getBytes:rOutRaw bytesPerRow:16 * 8 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0];
        float flatC = f16_to_f32(rOutRaw[(8 * 16 + 8) * 4 + 1]);
        assert(fabsf(flatC - (128.0f / 255.0f)) < 1e-3f);

        for (int y = 0; y < 16; y++) {
            for (int x = 0; x < 16; x++) {
                uint8_t v = (x < 8) ? 64 : 192;
                int idx = (y * 16 + x) * 4;
                rBuf[idx + 0] = v;
                rBuf[idx + 1] = v;
                rBuf[idx + 2] = v;
                rBuf[idx + 3] = 255;
            }
        }
        [rIn replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:rBuf bytesPerRow:16 * 4];
        id<MTLCommandBuffer> cbR2 = [q commandBuffer];
        id<MTLComputeCommandEncoder> ceR2 = [cbR2 computeCommandEncoder];
        [ceR2 setComputePipelineState:psoRCAS];
        [ceR2 setTexture:rIn atIndex:0];
        [ceR2 setTexture:rOut atIndex:1];
        [ceR2 setBytes:&ru length:sizeof(ru) atIndex:0];
        [ceR2 dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [ceR2 endEncoding];
        [cbR2 commit];
        [cbR2 waitUntilCompleted];

        [rOut getBytes:rOutRaw bytesPerRow:16 * 8 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0];
        float edgeDark = f16_to_f32(rOutRaw[(8 * 16 + 7) * 4 + 1]);
        float edgeBright = f16_to_f32(rOutRaw[(8 * 16 + 8) * 4 + 1]);
        assert(edgeDark < (64.0f / 255.0f) - 0.008f);
        assert(edgeBright > (192.0f / 255.0f) + 0.008f);
        for (int i = 0; i < 16 * 16; i++) {
            float gval = f16_to_f32(rOutRaw[i * 4 + 1]);
            assert(gval >= 0.0f && gval <= 1.0f);
        }

        // Low-contrast micro-noise suppression: +-3 checkerboard must NOT be amplified
        for (int y = 0; y < 16; y++) {
            for (int x = 0; x < 16; x++) {
                uint8_t v = ((x + y) & 1) ? 131 : 125;
                int idx = (y * 16 + x) * 4;
                rBuf[idx + 0] = v;
                rBuf[idx + 1] = v;
                rBuf[idx + 2] = v;
                rBuf[idx + 3] = 255;
            }
        }
        [rIn replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:rBuf bytesPerRow:16 * 4];
        id<MTLCommandBuffer> cbR3 = [q commandBuffer];
        id<MTLComputeCommandEncoder> ceR3 = [cbR3 computeCommandEncoder];
        [ceR3 setComputePipelineState:psoRCAS];
        [ceR3 setTexture:rIn atIndex:0];
        [ceR3 setTexture:rOut atIndex:1];
        [ceR3 setBytes:&ru length:sizeof(ru) atIndex:0];
        [ceR3 dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [ceR3 endEncoding];
        [cbR3 commit];
        [cbR3 waitUntilCompleted];

        [rOut getBytes:rOutRaw bytesPerRow:16 * 8 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0];
        for (int y = 0; y < 16; y++) {
            for (int x = 0; x < 16; x++) {
                float expected = (((x + y) & 1) ? 131.0f : 125.0f) / 255.0f;
                float actual = f16_to_f32(rOutRaw[(y * 16 + x) * 4 + 1]);
                assert(fabsf(actual - expected) < 0.003f);
            }
        }

        // 9. Metal GPU fused Auto HDR Debanding: staircase smoothing + OLED black keep + hard edge preservation
        const int dw = 256, dh = 64;
        MTLTextureDescriptor *tdDbIn = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:dw height:dh mipmapped:NO];
        tdDbIn.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> dbIn = [dev newTextureWithDescriptor:tdDbIn];
        MTLTextureDescriptor *tdDbOut = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:dw height:dh mipmapped:NO];
        tdDbOut.usage = MTLTextureUsageShaderWrite;
        tdDbOut.storageMode = MTLStorageModeShared;
        id<MTLTexture> dbOut = [dev newTextureWithDescriptor:tdDbOut];

        uint8_t *dbBuf = (uint8_t *)malloc((size_t)dw * dh * 4);
        for (int y = 0; y < dh; y++) {
            for (int x = 0; x < dw; x++) {
                uint8_t v = 0;
                if (x < 16) {
                    v = 0; // pure OLED black zone
                } else if (x < 208) {
                    // 12-px wide 8-bit dark staircase (levels 8, 10, 12, ... 38)
                    int band = (x - 16) / 12;
                    v = (uint8_t)(8 + band * 2);
                } else if (x < 224) {
                    v = 10; // sharp edge dark side
                } else {
                    v = 220; // sharp edge bright side
                }
                int idx = (y * dw + x) * 4;
                dbBuf[idx + 0] = v;
                dbBuf[idx + 1] = v;
                dbBuf[idx + 2] = v;
                dbBuf[idx + 3] = 255;
            }
        }
        [dbIn replaceRegion:MTLRegionMake2D(0, 0, dw, dh) mipmapLevel:0 withBytes:dbBuf bytesPerRow:dw * 4];
        free(dbBuf);

        ShimAutoHDRParams pDb = ShimComputeAutoHDRParams(ShimAutoHDRBT2446A, ShimPanelOLEDXDR, 4.2, 4.2);
        assert(pDb.engaged == 1);
        uint16_t *dbRaw = (uint16_t *)malloc((size_t)dw * dh * 8);
        float maxStep[3] = {0}, edgeDiff[3] = {0};
        for (uint32_t m = 0; m < 3; m++) {
            TestUniforms ud = { pDb.k1, pDb.k2, pDb.k3, pDb.p, pDb.headroom, pDb.shoulder, 0u, 1u, (uint32_t)pDb.algo, pDb.satBoost, m, 0u };
            id<MTLCommandBuffer> cbD = [q commandBuffer];
            id<MTLComputeCommandEncoder> ceD = [cbD computeCommandEncoder];
            [ceD setComputePipelineState:pso];
            [ceD setTexture:dbIn atIndex:0];
            [ceD setTexture:dbOut atIndex:1];
            [ceD setBytes:&ud length:sizeof(ud) atIndex:0];
            [ceD dispatchThreadgroups:MTLSizeMake(dw / 16, dh / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [ceD endEncoding];
            [cbD commit];
            [cbD waitUntilCompleted];

            [dbOut getBytes:dbRaw bytesPerRow:dw * 8 fromRegion:MTLRegionMake2D(0, 0, dw, dh) mipmapLevel:0];
            int yMid = dh / 2;
            // Pure black stays exact 0.0
            assert(fabsf(f16_to_f32(dbRaw[(yMid * dw + 4) * 4 + 1])) < 1e-5f);
            float ms = 0.0f;
            for (int x = 32; x < 190; x++) {
                float g0 = f16_to_f32(dbRaw[(yMid * dw + x) * 4 + 1]);
                float g1 = f16_to_f32(dbRaw[(yMid * dw + x + 1) * 4 + 1]);
                float d = fabsf(g1 - g0);
                if (d > ms) ms = d;
            }
            maxStep[m] = ms;
            float eLo = f16_to_f32(dbRaw[(yMid * dw + 222) * 4 + 1]);
            float eHi = f16_to_f32(dbRaw[(yMid * dw + 225) * 4 + 1]);
            edgeDiff[m] = eHi - eLo;
        }
        free(dbRaw);
        printf("[test_autohdr] Deband maxStep Off=%.5f Low=%.5f Med=%.5f edgeRatioLow=%.3f edgeRatioMed=%.3f\n",
               maxStep[0], maxStep[1], maxStep[2],
               edgeDiff[1] / edgeDiff[0], edgeDiff[2] / edgeDiff[0]);
        assert(maxStep[1] < maxStep[0] * 0.65f);
        assert(maxStep[2] < maxStep[0] * 0.50f);
        assert(edgeDiff[1] > edgeDiff[0] * 0.95f);
        assert(edgeDiff[2] > edgeDiff[0] * 0.95f);

        // 10. Metal GPU 10-bit BGR10A2Unorm + ITU-R BT.2100 PQ output encoding verification
        MTLTextureDescriptor *tdPqOut = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGR10A2Unorm width:256 height:1 mipmapped:NO];
        tdPqOut.usage = MTLTextureUsageShaderWrite;
        tdPqOut.storageMode = MTLStorageModeShared;
        id<MTLTexture> pqOut = [dev newTextureWithDescriptor:tdPqOut];
        TestUniforms uPQ = { pStd.k1, pStd.k2, pStd.k3, pStd.p, pStd.headroom, pStd.shoulder, 0u, 1u, (uint32_t)pStd.algo, pStd.satBoost, 0u, 1u };
        id<MTLCommandBuffer> cbPQ = [q commandBuffer];
        id<MTLComputeCommandEncoder> cePQ = [cbPQ computeCommandEncoder];
        [cePQ setComputePipelineState:pso];
        [cePQ setTexture:inTex atIndex:0];
        [cePQ setTexture:pqOut atIndex:1];
        [cePQ setBytes:&uPQ length:sizeof(uPQ) atIndex:0];
        [cePQ dispatchThreadgroups:MTLSizeMake(16, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
        [cePQ endEncoding];
        [cbPQ commit];
        [cbPQ waitUntilCompleted];

        uint32_t pqRaw[256] = {0};
        [pqOut getBytes:pqRaw bytesPerRow:256 * 4 fromRegion:MTLRegionMake2D(0, 0, 256, 1) mipmapLevel:0];
        double prevPqG = -1.0;
        for (int c = 0; c < 256; c++) {
            uint32_t px = pqRaw[c];
            double pb = (double)(px & 0x3FFu) / 1023.0;
            double pg = (double)((px >> 10) & 0x3FFu) / 1023.0;
            double pr = (double)((px >> 20) & 0x3FFu) / 1023.0;
            assert(fabs(pr - pg) < 0.003 && fabs(pb - pg) < 0.003);
            assert(pg >= prevPqG - 1e-6);
            prevPqG = pg;
        }
        double pq0 = (double)((pqRaw[0] >> 10) & 0x3FFu) / 1023.0;
        double pq255 = (double)((pqRaw[255] >> 10) & 0x3FFu) / 1023.0;
        double y255 = 4.1516 * (203.0 / 10000.0);
        double m1 = 2610.0 / 16384.0, m2 = 2523.0 / 32.0;
        double c1 = 3424.0 / 4096.0, c2 = 2413.0 / 128.0, c3 = 2392.0 / 128.0;
        double ym1 = pow(y255, m1);
        double expPq255 = pow((c1 + c2 * ym1) / (1.0 + c3 * ym1), m2);
        assert(pq0 == 0.0);
        assert(fabs(pq255 - expPq255) < 0.01);
        printf("[test_autohdr] 10-bit BGR10A2Unorm PQ output: pq0=%.4f pq255=%.4f (expected %.4f)\n",
               pq0, pq255, expPq255);
    }
    return 0;
}
"""


class AutoHDRTests(unittest.TestCase):
    def test_cpu_math_and_metal_gpu_shader_match_nhdr_curve(self):
        with tempfile.TemporaryDirectory() as td:
            src = os.path.join(td, "autohdr_test.m")
            bin_path = os.path.join(td, "autohdr_test")
            gpu_csv = os.path.join(td, "gpu_out.csv")
            with open(src, "w", encoding="utf-8") as f:
                f.write(HARNESS_OBJC)
            subprocess.run(
                [
                    "xcrun", "clang", "-fobjc-arc", "-Wall", "-Werror",
                    "-I", os.path.dirname(ENHANCER_M),
                    src, "-framework", "Foundation", "-framework", "Metal",
                    "-o", bin_path,
                ],
                check=True,
            )
            run = subprocess.run([bin_path, gpu_csv], capture_output=True, text=True)
            if run.returncode == 77 and "SKIP_NO_METAL_DEVICE" in run.stdout:
                self.skipTest("no Metal GPU available on headless runner")
            self.assertEqual(run.returncode, 0, f"autohdr_test failed:\n{run.stdout}\n{run.stderr}")

            with open(gpu_csv, encoding="utf-8") as gf:
                gpu_rows = [tuple(map(float, ln.strip().split(","))) for ln in gf]
            self.assertEqual(len(gpu_rows), 256)
            self.assertAlmostEqual(gpu_rows[0][1], 0.0, places=3)
            self.assertAlmostEqual(gpu_rows[255][1], 996.38, delta=2.0)

            if os.path.exists(NHDR_DETAIL_CSV):
                det = list(csv.DictReader(open(NHDR_DETAIL_CSV, encoding="utf-8")))
                sq_err = sum((gpu_rows[c][1] - float(det[c]["out_nits"])) ** 2 for c in range(256))
                rmse = math.sqrt(sq_err / 256.0)
                print(f"\n[test_autohdr] Metal GPU enh_autohdr_present vs measured NHDR curve RMSE = {rmse:.2f} nit")
                self.assertLess(rmse, 4.0)


if __name__ == "__main__":
    unittest.main()
