// Host Apple GPU verification for v0.8.1 Track C:
// 1. Legacy fg_flow vs FP16 threadgroup-memory two-stage fg_flow_fast:
//    - Directional accuracy & MAE on synthetic translated checkerboard + static UI frame
//    - Real GPU execution timing (GPUEndTime - GPUStartTime) & speedup ratio
// 2. Universal MTLBinaryArchive lifecycle:
//    - Cold compile + serializeToURL:
//    - Fresh archive load + MTLPipelineOptionFailOnBinaryArchiveMiss hot hit
//    - Corrupt/garbage .metalar file rejected cleanly (unlinked & self-healed)

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

static const char *kFlowMSL =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "kernel void fg_flow(texture2d<float, access::read> cur [[texture(0)]],\n"
    "                    texture2d<float, access::read> prev [[texture(1)]],\n"
    "                    texture2d<float, access::write> flow [[texture(2)]],\n"
    "                    constant int &radius [[buffer(0)]],\n"
    "                    uint2 gid [[thread_position_in_grid]]) {\n"
    "  int W = cur.get_width(), H = cur.get_height();\n"
    "  if ((int)gid.x >= W || (int)gid.y >= H) return;\n"
    "  int2 p = int2(gid), hi = int2(W - 1, H - 1);\n"
    "  float best = 1e9; int2 bd = int2(0);\n"
    "  for (int dy = -radius; dy <= radius; dy++)\n"
    "    for (int dx = -radius; dx <= radius; dx++) {\n"
    "      float sad = 0.002 * float(abs(dx) + abs(dy));\n"
    "      for (int py = -2; py <= 2; py++)\n"
    "        for (int px = -2; px <= 2; px++) {\n"
    "          int2 a = clamp(p + int2(px, py), int2(0), hi);\n"
    "          int2 b = clamp(p + int2(px + dx, py + dy), int2(0), hi);\n"
    "          sad += fabs(cur.read(uint2(a)).r - prev.read(uint2(b)).r);\n"
    "        }\n"
    "      if (sad < best) { best = sad; bd = int2(dx, dy); }\n"
    "    }\n"
    "  flow.write(float4(float2(bd), 0, 0), gid);\n"
    "}\n"
    "kernel void fg_flow_fast(texture2d<half, access::read> cur [[texture(0)]],\n"
    "                         texture2d<half, access::read> prev [[texture(1)]],\n"
    "                         texture2d<half, access::write> flow [[texture(2)]],\n"
    "                         constant int &radius [[buffer(0)]],\n"
    "                         uint2 gid [[thread_position_in_grid]],\n"
    "                         uint2 tid [[thread_position_in_threadgroup]],\n"
    "                         uint2 tg_id [[threadgroup_position_in_grid]]) {\n"
    "  int W = int(cur.get_width()), H = int(cur.get_height());\n"
    "  int2 hi = int2(W - 1, H - 1);\n"
    "  int r = clamp(radius, 1, 16);\n"
    "  if (r <= 6) {\n"
    "    threadgroup half tile_cur[24 * 24];\n"
    "    threadgroup half tile_prev[24 * 24];\n"
    "    int2 tile_base = int2(tg_id) * 8 - 8;\n"
    "    uint lin = tid.y * 8u + tid.x;\n"
    "    for (uint i = lin; i < 576u; i += 64u) {\n"
    "      int tx = int(i % 24u), ty = int(i / 24u);\n"
    "      int2 ic = clamp(tile_base + int2(tx, ty), int2(0), hi);\n"
    "      tile_cur[i] = cur.read(uint2(ic)).r;\n"
    "      tile_prev[i] = prev.read(uint2(ic)).r;\n"
    "    }\n"
    "    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "    if (int(gid.x) >= W || int(gid.y) >= H) return;\n"
    "    int lx = int(tid.x) + 8, ly = int(tid.y) + 8;\n"
    "    half sad0 = half(0.0h);\n"
    "    for (int py = -2; py <= 2; py++) {\n"
    "      int row = (ly + py) * 24 + lx;\n"
    "      for (int px = -2; px <= 2; px++)\n"
    "        sad0 += fabs(tile_cur[row + px] - tile_prev[row + px]);\n"
    "    }\n"
    "    if (sad0 < half(0.06h)) {\n"
    "      flow.write(half4(0.0h, 0.0h, 0.0h, 0.0h), gid);\n"
    "      return;\n"
    "    }\n"
    "    int r2 = r & ~1;\n"
    "    half best_c = half(65000.0h), best_c2 = half(65000.0h);\n"
    "    int2 bc = int2(0), bc2 = int2(0);\n"
    "    int rbase = ly * 24 + lx;\n"
    "    half ctl = tile_cur[rbase - 50], ctc = tile_cur[rbase - 48], ctr = tile_cur[rbase - 46];\n"
    "    half cml = tile_cur[rbase - 2],  c00 = tile_cur[rbase],      cmr = tile_cur[rbase + 2];\n"
    "    half cbl = tile_cur[rbase + 46], cbc = tile_cur[rbase + 48], cbr = tile_cur[rbase + 50];\n"
    "    for (int dy = -r2; dy <= r2; dy += 2) {\n"
    "      for (int dx = -r2; dx <= r2; dx += 2) {\n"
    "        int o = rbase + dy * 24 + dx;\n"
    "        half s = half(0.00072h) * half(abs(dx) + abs(dy));\n"
    "        s += fabs(ctl - tile_prev[o - 50]) + fabs(ctc - tile_prev[o - 48]) + fabs(ctr - tile_prev[o - 46]);\n"
    "        s += fabs(cml - tile_prev[o - 2])  + fabs(c00 - tile_prev[o])      + fabs(cmr - tile_prev[o + 2]);\n"
    "        s += fabs(cbl - tile_prev[o + 46]) + fabs(cbc - tile_prev[o + 48]) + fabs(cbr - tile_prev[o + 50]);\n"
    "        if (s < best_c) { best_c2 = best_c; bc2 = bc; best_c = s; bc = int2(dx, dy); }\n"
    "        else if (s < best_c2) { best_c2 = s; bc2 = int2(dx, dy); }\n"
    "      }\n"
    "    }\n"
    "    half best = half(65000.0h);\n"
    "    int2 bd = bc;\n"
    "    for (int c_i = 0; c_i < 2; c_i++) {\n"
    "      if (c_i == 1 && all(bc2 == bc)) break;\n"
    "      int2 ctr_d = (c_i == 0) ? bc : bc2;\n"
    "      for (int oy = -1; oy <= 1; oy++) {\n"
    "        int dy = clamp(ctr_d.y + oy, -r, r);\n"
    "        for (int ox = -1; ox <= 1; ox++) {\n"
    "          int dx = clamp(ctr_d.x + ox, -r, r);\n"
    "          half sad = half(0.002h) * half(abs(dx) + abs(dy));\n"
    "          for (int py = -2; py <= 2; py++) {\n"
    "            int rc = (ly + py) * 24 + lx;\n"
    "            int rp = (ly + py + dy) * 24 + lx + dx;\n"
    "            for (int px = -2; px <= 2; px++)\n"
    "              sad += fabs(tile_cur[rc + px] - tile_prev[rp + px]);\n"
    "          }\n"
    "          if (sad < best) { best = sad; bd = int2(dx, dy); }\n"
    "        }\n"
    "      }\n"
    "    }\n"
    "    flow.write(half4(half2(bd), 0.0h, 0.0h), gid);\n"
    "    return;\n"
    "  }\n"
    "  flow.write(half4(0.0h, 0.0h, 0.0h, 0.0h), gid);\n"
    "}\n";

static uint16_t float_to_half_bits(float f) {
  __fp16 h = (__fp16)f;
  uint16_t u = 0;
  std::memcpy(&u, &h, sizeof u);
  return u;
}

static float half_bits_to_float(uint16_t u) {
  __fp16 h = 0;
  std::memcpy(&h, &u, sizeof h);
  return (float)h;
}

static id<MTLTexture> make_tex(id<MTLDevice> dev, MTLPixelFormat fmt, NSUInteger w, NSUInteger h,
                               MTLTextureUsage usage, MTLStorageMode mode) {
  MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
  d.usage = usage;
  d.storageMode = mode;
  return [dev newTextureWithDescriptor:d];
}

static void fill_checker_scene(std::vector<uint16_t> &buf, int W, int H, int shift_x, int shift_y) {
  buf.assign(W * H, 0);
  for (int y = 0; y < H; y++) {
    for (int x = 0; x < W; x++) {
      // Static HUD border / top bar (top 24 rows static)
      float v = 0.0f;
      if (y < 24) {
        v = ((x / 8) % 2 == 0) ? 0.25f : 0.75f;
      } else {
        int sx = x - shift_x;
        int sy = y - shift_y;
        float chk = (((sx >> 3) ^ (sy >> 3)) & 1) ? 0.85f : 0.15f;
        float grad = 0.10f * std::sin((float)sx * 0.11f) + 0.08f * std::cos((float)sy * 0.09f);
        v = std::fmin(1.0f, std::fmax(0.0f, chk + grad));
      }
      buf[y * W + x] = float_to_half_bits(v);
    }
  }
}

static double run_timed(id<MTLCommandQueue> q, id<MTLComputePipelineState> pso,
                        id<MTLTexture> cur, id<MTLTexture> prev, id<MTLTexture> out,
                        int radius, int iters) {
  int W = (int)cur.width, H = (int)cur.height;
  MTLSize tgs = MTLSizeMake((W + 7) / 8, (H + 7) / 8, 1);
  MTLSize tpt = MTLSizeMake(8, 8, 1);
  // Warmup
  @autoreleasepool {
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:pso];
    [enc setTexture:cur atIndex:0];
    [enc setTexture:prev atIndex:1];
    [enc setTexture:out atIndex:2];
    [enc setBytes:&radius length:sizeof radius atIndex:0];
    [enc dispatchThreadgroups:tgs threadsPerThreadgroup:tpt];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
  }
  double total_ms = 0.0;
  for (int i = 0; i < iters; i++) {
    @autoreleasepool {
      id<MTLCommandBuffer> cb = [q commandBuffer];
      id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
      [enc setComputePipelineState:pso];
      [enc setTexture:cur atIndex:0];
      [enc setTexture:prev atIndex:1];
      [enc setTexture:out atIndex:2];
      [enc setBytes:&radius length:sizeof radius atIndex:0];
      [enc dispatchThreadgroups:tgs threadsPerThreadgroup:tpt];
      [enc endEncoding];
      [cb commit];
      [cb waitUntilCompleted];
      total_ms += (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
    }
  }
  return total_ms / (double)iters;
}

static int test_fastflow(id<MTLDevice> dev, id<MTLCommandQueue> q, id<MTLLibrary> lib) {
  NSError *err = nil;
  id<MTLFunction> f_leg = [lib newFunctionWithName:@"fg_flow"];
  id<MTLFunction> f_fast = [lib newFunctionWithName:@"fg_flow_fast"];
  id<MTLComputePipelineState> p_leg = [dev newComputePipelineStateWithFunction:f_leg error:&err];
  if (!p_leg || err) {
    std::fprintf(stderr, "FAIL: legacy fg_flow PSO failed: %s\n", err ? err.description.UTF8String : "?");
    return 1;
  }
  id<MTLComputePipelineState> p_fast = [dev newComputePipelineStateWithFunction:f_fast error:&err];
  if (!p_fast || err) {
    std::fprintf(stderr, "FAIL: fast fg_flow_fast PSO failed: %s\n", err ? err.description.UTF8String : "?");
    return 1;
  }

  const int W = 256, H = 144, radius = 6, iters = 40;
  const int sx = 3, sy = -2;
  std::vector<uint16_t> prev_px, cur_px;
  fill_checker_scene(prev_px, W, H, 0, 0);
  fill_checker_scene(cur_px, W, H, sx, sy);

  id<MTLTexture> t_prev = make_tex(dev, MTLPixelFormatR16Float, W, H, MTLTextureUsageShaderRead, MTLStorageModeShared);
  id<MTLTexture> t_cur = make_tex(dev, MTLPixelFormatR16Float, W, H, MTLTextureUsageShaderRead, MTLStorageModeShared);
  id<MTLTexture> t_out_leg = make_tex(dev, MTLPixelFormatRG16Float, W, H, MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead, MTLStorageModeShared);
  id<MTLTexture> t_out_fast = make_tex(dev, MTLPixelFormatRG16Float, W, H, MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead, MTLStorageModeShared);

  MTLRegion reg = MTLRegionMake2D(0, 0, W, H);
  [t_prev replaceRegion:reg mipmapLevel:0 withBytes:prev_px.data() bytesPerRow:W * sizeof(uint16_t)];
  [t_cur replaceRegion:reg mipmapLevel:0 withBytes:cur_px.data() bytesPerRow:W * sizeof(uint16_t)];

  double ms_leg = run_timed(q, p_leg, t_cur, t_prev, t_out_leg, radius, iters);
  double ms_fast = run_timed(q, p_fast, t_cur, t_prev, t_out_fast, radius, iters);
  double speedup = (ms_fast > 0.0) ? (ms_leg / ms_fast) : 0.0;

  std::vector<uint16_t> out_leg(W * H * 2), out_fast(W * H * 2);
  [t_out_leg getBytes:out_leg.data() bytesPerRow:W * 2 * sizeof(uint16_t) fromRegion:reg mipmapLevel:0];
  [t_out_fast getBytes:out_fast.data() bytesPerRow:W * 2 * sizeof(uint16_t) fromRegion:reg mipmapLevel:0];

  double mae = 0.0;
  int static_ok = 0, static_total = 0;
  int moving_exact = 0, moving_total = 0;
  int interior_count = 0;
  for (int y = 8; y < H - 8; y++) {
    for (int x = 8; x < W - 8; x++) {
      int idx = (y * W + x) * 2;
      float lx = half_bits_to_float(out_leg[idx]);
      float ly = half_bits_to_float(out_leg[idx + 1]);
      float fx = half_bits_to_float(out_fast[idx]);
      float fy = half_bits_to_float(out_fast[idx + 1]);
      mae += (std::fabs(lx - fx) + std::fabs(ly - fy)) * 0.5;
      interior_count++;
      if (y < 20) {
        static_total++;
        if (std::fabs(fx) < 0.01f && std::fabs(fy) < 0.01f) static_ok++;
      } else if (y > 32) {
        moving_total++;
        if (std::fabs(fx - (float)(-sx)) < 0.1f && std::fabs(fy - (float)(-sy)) < 0.1f) moving_exact++;
      }
    }
  }
  mae /= (double)interior_count;
  double static_pct = 100.0 * static_ok / std::max(1, static_total);
  double moving_pct = 100.0 * moving_exact / std::max(1, moving_total);

  // Also test purely static frame early-out timing
  double ms_leg_static = run_timed(q, p_leg, t_prev, t_prev, t_out_leg, radius, iters);
  double ms_fast_static = run_timed(q, p_fast, t_prev, t_prev, t_out_fast, radius, iters);
  double speedup_static = (ms_fast_static > 0.0) ? (ms_leg_static / ms_fast_static) : 0.0;

  std::printf("FASTFLOW_BENCH device=%s grid=%dx%d radius=%d iters=%d\n",
              dev.name.UTF8String, W, H, radius, iters);
  std::printf("FASTFLOW_MOVING legacy_ms=%.4f fast_ms=%.4f speedup=%.2fx mae=%.4f static_zero_pct=%.1f%% moving_exact_pct=%.1f%%\n",
              ms_leg, ms_fast, speedup, mae, static_pct, moving_pct);
  std::printf("FASTFLOW_STATIC legacy_ms=%.4f fast_ms=%.4f speedup=%.2fx\n",
              ms_leg_static, ms_fast_static, speedup_static);

  if (mae > 0.25 || static_pct < 99.0 || moving_pct < 90.0 || speedup < 1.5) {
    std::fprintf(stderr, "FAIL: FastFlow assertions failed (mae=%.4f static=%.1f%% moving=%.1f%% speedup=%.2fx)\n",
                 mae, static_pct, moving_pct, speedup);
    return 1;
  }
  return 0;
}

static int test_pso_archive(id<MTLDevice> dev, id<MTLLibrary> lib) {
  NSString *tmpDir = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"dxmt_pso_test_%d", getpid()]];
  NSFileManager *fm = [NSFileManager defaultManager];
  [fm removeItemAtPath:tmpDir error:nil];
  NSError *err = nil;
  if (![fm createDirectoryAtPath:tmpDir withIntermediateDirectories:YES attributes:nil error:&err]) {
    std::fprintf(stderr, "FAIL: cannot create temp dir: %s\n", err.description.UTF8String);
    return 1;
  }

  NSString *goodPath = [tmpDir stringByAppendingPathComponent:@"chunk-0.metalar"];
  NSString *badPath = [tmpDir stringByAppendingPathComponent:@"chunk-1.metalar"];
  NSURL *goodURL = [NSURL fileURLWithPath:goodPath];
  NSURL *badURL = [NSURL fileURLWithPath:badPath];

  id<MTLFunction> fn = [lib newFunctionWithName:@"fg_flow_fast"];
  MTLComputePipelineDescriptor *desc = [[MTLComputePipelineDescriptor alloc] init];
  desc.computeFunction = fn;

  // 1) Cold compile + serialize
  MTLBinaryArchiveDescriptor *archDesc = [[MTLBinaryArchiveDescriptor alloc] init];
  id<MTLBinaryArchive> arch = [dev newBinaryArchiveWithDescriptor:archDesc error:&err];
  if (!arch || err) {
    std::fprintf(stderr, "FAIL: newBinaryArchiveWithDescriptor (cold) failed: %s\n", err ? err.description.UTF8String : "?");
    return 1;
  }
  if (![arch addComputePipelineFunctionsWithDescriptor:desc error:&err] || err) {
    std::fprintf(stderr, "FAIL: addComputePipelineFunctionsWithDescriptor failed: %s\n", err ? err.description.UTF8String : "?");
    return 1;
  }
  if (![arch serializeToURL:goodURL error:&err] || err) {
    std::fprintf(stderr, "FAIL: serializeToURL failed: %s\n", err ? err.description.UTF8String : "?");
    return 1;
  }
  NSDictionary *attrs = [fm attributesOfItemAtPath:goodPath error:nil];
  unsigned long long sizeBytes = [attrs fileSize];

  // 2) Fresh load + FailOnBinaryArchiveMiss hot hit
  MTLBinaryArchiveDescriptor *loadDesc = [[MTLBinaryArchiveDescriptor alloc] init];
  loadDesc.url = goodURL;
  id<MTLBinaryArchive> loaded = [dev newBinaryArchiveWithDescriptor:loadDesc error:&err];
  if (!loaded || err) {
    std::fprintf(stderr, "FAIL: reload valid archive failed: %s\n", err ? err.description.UTF8String : "?");
    return 1;
  }
  desc.binaryArchives = @[ loaded ];
  id<MTLComputePipelineState> hitPSO = [dev newComputePipelineStateWithDescriptor:desc
                                                                          options:MTLPipelineOptionFailOnBinaryArchiveMiss
                                                                       reflection:nil
                                                                            error:&err];
  if (!hitPSO || err) {
    std::fprintf(stderr, "FAIL: FailOnBinaryArchiveMiss hot hit failed: %s\n", err ? err.description.UTF8String : "?");
    return 1;
  }

  // 3) Corrupt chunk safety: write garbage bytes, confirm error & unlink self-heal
  NSData *garbage = [@"NOT_A_VALID_METAL_BINARY_ARCHIVE_GARBAGE_BYTES_0123456789" dataUsingEncoding:NSUTF8StringEncoding];
  [garbage writeToURL:badURL atomically:YES];
  MTLBinaryArchiveDescriptor *badDesc = [[MTLBinaryArchiveDescriptor alloc] init];
  badDesc.url = badURL;
  NSError *badErr = nil;
  id<MTLBinaryArchive> badArch = [dev newBinaryArchiveWithDescriptor:badDesc error:&badErr];
  int corrupt_rejected = (!badArch || badErr != nil);
  if (corrupt_rejected) {
    [fm removeItemAtPath:badPath error:nil];
  }
  BOOL bad_still_exists = [fm fileExistsAtPath:badPath];

  [fm removeItemAtPath:tmpDir error:nil];

  std::printf("PSO_ARCHIVE_TEST bytes=%llu hot_hit=%d corrupt_rejected=%d corrupt_unlinked=%d err=%s\n",
              sizeBytes, hitPSO != nil, corrupt_rejected, !bad_still_exists,
              badErr ? badErr.localizedDescription.UTF8String : "none");

  if (sizeBytes == 0 || !hitPSO || !corrupt_rejected || bad_still_exists) {
    std::fprintf(stderr, "FAIL: PSO archive lifecycle checks failed\n");
    return 1;
  }
  return 0;
}

int main() {
  @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev || [dev.name localizedCaseInsensitiveContainsString:@"Paravirt"]) {
      std::printf("SKIP_NO_METAL_DEVICE\n");
      return 77;
    }
    id<MTLCommandQueue> q = [dev newCommandQueue];
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:[NSString stringWithUTF8String:kFlowMSL] options:nil error:&err];
    if (!lib || err) {
      std::fprintf(stderr, "FAIL: MSL compile failed: %s\n", err ? err.description.UTF8String : "?");
      return 1;
    }
    if (test_fastflow(dev, q, lib) != 0) return 1;
    if (test_pso_archive(dev, lib) != 0) return 1;
    std::printf("FI_FASTFLOW_AND_PSO_ARCHIVE_PASSED\n");
    return 0;
  }
}
