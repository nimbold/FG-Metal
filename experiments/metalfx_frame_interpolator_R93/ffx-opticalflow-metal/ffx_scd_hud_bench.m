// SPDX-License-Identifier: Apache-2.0
// 4-gate verification & benchmark harness for MIT ffx_opticalflow_scd + Apache-2.0 hud_stability + full pipeline.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint32_t level;
    uint32_t numLevels;
    uint32_t sceneChanged;
    uint32_t reserved;
} FfxOpticalFlowParams;

typedef struct {
    float threshold;
    uint32_t reserved0;
    uint32_t reserved1;
    uint32_t reserved2;
} FfxScdParams;

typedef struct {
    float thinDeltaMax;
    float thinEdgeMin;
    float contrastFloor;
    float ratioLow;
    float ratioHigh;
    float absDeltaMax;
    uint32_t reserved0;
    uint32_t reserved1;
} HudStabilityParams;

static const char *R176_DIR =
    "/Users/nima/Documents/Code/FG-Metal-R176/experiments/metalfx_frame_interpolator_R93/"
    "r176-evidence/candidate/live-r176-20261118T0754Z/evidence/"
    "r175-player-amb-0271a670-a356-4866-82b8-d2b8fbbf9824";

static int cmp_double(const void *a, const void *b) {
    double da = *(const double *)a;
    double db = *(const double *)b;
    return (da > db) - (da < db);
}

static double percentile_sorted(const double *sorted, int n, double p) {
    if (n <= 0) return 0.0;
    double idx = p * (double)(n - 1);
    int lo = (int)floor(idx);
    int hi = (int)ceil(idx);
    if (lo == hi) return sorted[lo];
    double frac = idx - (double)lo;
    return sorted[lo] * (1.0 - frac) + sorted[hi] * frac;
}

static float halfToFloat(uint16_t value) {
    uint32_t sign = (uint32_t)(value & 0x8000u) << 16;
    uint32_t exponent = (value >> 10) & 0x1fu;
    uint32_t mantissa = value & 0x03ffu;
    uint32_t bits = 0;
    if (exponent == 0) {
        if (!mantissa) bits = sign;
        else {
            int shift = 0;
            while ((mantissa & 0x0400u) == 0) { mantissa <<= 1; ++shift; }
            mantissa &= 0x03ffu;
            bits = sign | ((uint32_t)(127 - 15 - shift + 1) << 23) | (mantissa << 13);
        }
    } else if (exponent == 0x1fu) {
        bits = sign | 0x7f800000u | (mantissa << 13);
    } else {
        bits = sign | ((exponent + 112u) << 23) | (mantissa << 13);
    }
    float result = 0.0f;
    memcpy(&result, &bits, sizeof(result));
    return result;
}

static id<MTLTexture> make_tex(id<MTLDevice> dev, MTLPixelFormat fmt, int w, int h,
                               MTLTextureUsage usage, MTLStorageMode storage) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                 width:(NSUInteger)w
                                                                                height:(NSUInteger)h
                                                                             mipmapped:NO];
    d.usage = usage;
    d.storageMode = storage;
    return [dev newTextureWithDescriptor:d];
}

static NSString *load_shader_file(const char *argv0, const char *filename) {
    NSString *exeDir = [[NSString stringWithUTF8String:argv0] stringByDeletingLastPathComponent];
    NSString *p = [exeDir stringByAppendingPathComponent:[NSString stringWithUTF8String:filename]];
    NSError *err = nil;
    NSString *s = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:&err];
    if (!s) {
        p = [NSString stringWithFormat:@"/Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/ffx-opticalflow-metal/%s", filename];
        s = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:&err];
    }
    if (!s) {
        fprintf(stderr, "Failed to read %s: %s\n", filename, err.localizedDescription.UTF8String);
    }
    return s;
}

static uint8_t eval_scene_luma(int x, int y, int mode) {
    double fx = (double)x, fy = (double)y;
    if (mode == 0) {
        // Rich textured scene
        double v = 128.0 + 42.0 * sin(fx * 0.047 + fy * 0.031)
                         + 30.0 * cos(fx * 0.13 - fy * 0.09)
                         + 24.0 * sin((fx + fy) * 0.27);
        int gx = ((x % 37) + 37) % 37;
        int gy = ((y % 43) + 43) % 43;
        if (gx < 10 && gy < 10) v += 45.0;
        if (v < 16.0) v = 16.0;
        if (v > 235.0) v = 235.0;
        return (uint8_t)lrint(v);
    } else if (mode == 1) {
        // Completely different dark/high-contrast scene (cut)
        double v = 36.0 + 18.0 * sin(fx * 0.011) * cos(fy * 0.013);
        if ((x / 128 + y / 128) % 2 == 0) v += 160.0;
        if (v < 16.0) v = 16.0;
        if (v > 235.0) v = 235.0;
        return (uint8_t)lrint(v);
    } else if (mode == 2) {
        // Inverted
        return (uint8_t)(255 - eval_scene_luma(x, y, 0));
    } else {
        // Black
        return 16;
    }
}

static void upload_bgra_scene(id<MTLTexture> tex, int shiftX, int shiftY, int mode, int brightDelta) {
    int w = (int)tex.width, h = (int)tex.height;
    uint8_t *buf = (uint8_t *)malloc((size_t)w * (size_t)h * 4);
    for (int y = 0; y < h; y++) {
        uint8_t *row = buf + (size_t)y * (size_t)w * 4;
        for (int x = 0; x < w; x++) {
            int l = (int)eval_scene_luma(x - shiftX, y - shiftY, mode) + brightDelta;
            if (l < 0) l = 0; if (l > 255) l = 255;
            row[x * 4 + 0] = (uint8_t)l;
            row[x * 4 + 1] = (uint8_t)l;
            row[x * 4 + 2] = (uint8_t)l;
            row[x * 4 + 3] = 255;
        }
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger)w, (NSUInteger)h)
           mipmapLevel:0 withBytes:buf bytesPerRow:(NSUInteger)w * 4];
    free(buf);
}

static void reset_scd_buffers(id<MTLBuffer> globalHist, id<MTLBuffer> prevHist,
                              id<MTLBuffer> scdTemp, id<MTLBuffer> scdOutput) {
    memset(globalHist.contents, 0, globalHist.length);
    float *ph = (float *)prevHist.contents;
    for (size_t i = 0; i < 9 * 256; i++) ph[i] = 1.0f / 256.0f;
    memset(scdTemp.contents, 0, scdTemp.length);
    memset(scdOutput.contents, 0, scdOutput.length);
}

static void encode_scd(id<MTLCommandBuffer> cb,
                       id<MTLComputePipelineState> pHist,
                       id<MTLComputePipelineState> pDiv,
                       id<MTLTexture> luma0,
                       id<MTLBuffer> globalHist, id<MTLBuffer> prevHist,
                       id<MTLBuffer> scdTemp, id<MTLBuffer> scdOutput,
                       float threshold) {
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    int divX = (int)luma0.width / 3;
    int gx = ((divX / 4) + 15) / 16;

    [enc setComputePipelineState:pHist];
    [enc setTexture:luma0 atIndex:0];
    [enc setBuffer:globalHist offset:0 atIndex:0];
    [enc dispatchThreadgroups:MTLSizeMake((NSUInteger)gx, 1, 9)
        threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

    FfxScdParams sp = {threshold, 0, 0, 0};
    [enc setComputePipelineState:pDiv];
    [enc setBuffer:globalHist offset:0 atIndex:0];
    [enc setBuffer:prevHist   offset:0 atIndex:1];
    [enc setBuffer:scdTemp    offset:0 atIndex:2];
    [enc setBuffer:scdOutput  offset:0 atIndex:3];
    [enc setBytes:&sp length:sizeof(sp) atIndex:4];
    [enc dispatchThreadgroups:MTLSizeMake(9, 3, 1)
        threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];

    [enc endEncoding];
}

// Gate 3 R176 helpers
typedef struct { const char *name; int x, y, w, h; BOOL isFG; } R176ROI;
static const R176ROI kROIs[] = {
    {"tarnished_helmet",       195, 170,  75,  70, YES},
    {"tarnished_shoulders",    155, 235, 165,  95, YES},
    {"tarnished_torso_tabard", 165, 325, 130, 135, YES},
    {"sword_upper_blade",      265,  25, 115, 150, YES},
    {"bg_upper_left_flowers",   20,  10, 150, 130, NO},
    {"bg_upper_right_rock",    340,  10, 150, 110, NO},
    {"bg_right_ground",        350, 220, 140, 140, NO},
};

static double roiEdgeEnergy512(const float *rgb, R176ROI r) {
    double sum = 0.0; size_t cnt = 0;
    for (int y = r.y + 1; y < r.y + r.h - 1; ++y) {
        for (int x = r.x + 1; x < r.x + r.w - 1; ++x) {
            for (int c = 0; c < 3; ++c) {
                float gx = rgb[((size_t)y * 512 + x + 1) * 3 + c] - rgb[((size_t)y * 512 + x - 1) * 3 + c];
                float gy = rgb[((size_t)(y + 1) * 512 + x) * 3 + c] - rgb[((size_t)(y - 1) * 512 + x) * 3 + c];
                sum += sqrt((double)gx * gx + (double)gy * gy);
            }
            ++cnt;
        }
    }
    return sum / (double)(cnt * 3);
}

static void print_r176_summary(const char *label, const float *cand, const float *imgA) {
    double fgEdgeSum = 0.0; int fgCnt = 0;
    double bgEdgeSum = 0.0; int bgCnt = 0;
    for (size_t i = 0; i < sizeof(kROIs) / sizeof(kROIs[0]); i++) {
        double vsA = roiEdgeEnergy512(cand, kROIs[i]) / fmax(roiEdgeEnergy512(imgA, kROIs[i]), 1e-9);
        if (kROIs[i].isFG) { fgEdgeSum += vsA; fgCnt++; }
        else               { bgEdgeSum += vsA; bgCnt++; }
    }
    float prof[51] = {0};
    for (int x = 195; x <= 245; ++x) {
        double s = 0.0;
        for (int y = 185; y <= 220; ++y) {
            size_t p = ((size_t)y * 512 + x) * 3;
            s += 0.2126 * cand[p] + 0.7152 * cand[p + 1] + 0.0722 * cand[p + 2];
        }
        prof[x - 195] = (float)(s / 36.0);
    }
    float maxL = 0.0f; int maxX = 195;
    for (int i = 0; i <= 50; ++i) if (prof[i] > maxL) { maxL = prof[i]; maxX = 195 + i; }
    printf("  %-34s FG_edgeRatio=%.4f BG_edgeRatio=%.4f | HELMET peakX=%d peaks:",
           label, fgEdgeSum / fgCnt, bgEdgeSum / bgCnt, maxX);
    for (int i = 1; i < 50; ++i) {
        if (prof[i] >= prof[i - 1] && prof[i] >= prof[i + 1] && prof[i] >= 0.80f * maxL) {
            printf(" (x=%d,%.4f)", 195 + i, prof[i]);
        }
    }
    printf("\n");
}

int main(int argc, const char *argv[]) {
    (void)argc;
    @autoreleasepool {
#if defined(__x86_64__)
        const char *arch = "x86_64";
#elif defined(__arm64__)
        const char *arch = "arm64";
#else
        const char *arch = "unknown";
#endif
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> q = [dev newCommandQueue];
        printf("=== SCD + HUD Stability + Full Pipeline Probe ===\n");
        printf("ARCH=%s | MTLDevice=%s\n", arch, dev.name.UTF8String);

        NSError *err = nil;
        NSString *ofSrc  = load_shader_file(argv[0], "ffx_opticalflow_v5.metal");
        NSString *scdSrc = load_shader_file(argv[0], "ffx_opticalflow_scd.metal");
        NSString *hudSrc = load_shader_file(argv[0], "hud_stability.metal");
        if (!ofSrc || !scdSrc || !hudSrc) return 1;

        id<MTLLibrary> ofLib  = [dev newLibraryWithSource:ofSrc  options:nil error:&err];
        if (!ofLib)  { fprintf(stderr, "ofLib compile err: %s\n",  err.localizedDescription.UTF8String); return 1; }
        id<MTLLibrary> scdLib = [dev newLibraryWithSource:scdSrc options:nil error:&err];
        if (!scdLib) { fprintf(stderr, "scdLib compile err: %s\n", err.localizedDescription.UTF8String); return 1; }
        id<MTLLibrary> hudLib = [dev newLibraryWithSource:hudSrc options:nil error:&err];
        if (!hudLib) { fprintf(stderr, "hudLib compile err: %s\n", err.localizedDescription.UTF8String); return 1; }

        NSString *helperSrc =
            @"#include <metal_stdlib>\nusing namespace metal;\n"
             "kernel void upsample_mv_bilinear(\n"
             "    texture2d<half, access::sample> inMV  [[texture(0)]],\n"
             "    texture2d<half, access::write>  outMV [[texture(1)]],\n"
             "    uint2 gid [[thread_position_in_grid]]) {\n"
             "  if (gid.x >= outMV.get_width() || gid.y >= outMV.get_height()) return;\n"
             "  constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);\n"
             "  float2 uv = (float2(gid) + 0.5f) / float2(outMV.get_width(), outMV.get_height());\n"
             "  half2 v = inMV.sample(s, uv).xy;\n"
             "  outMV.write(half4(v.x, v.y, 0.0h, 1.0h), gid);\n"
             "}\n";
        id<MTLLibrary> helperLib = [dev newLibraryWithSource:helperSrc options:nil error:&err];

        id<MTLComputePipelineState> pPrepLuma = [dev newComputePipelineStateWithFunction:[ofLib newFunctionWithName:@"ffx_of_prepare_luma"] error:&err];
        id<MTLComputePipelineState> pDown2x   = [dev newComputePipelineStateWithFunction:[ofLib newFunctionWithName:@"ffx_of_downsample_luma_2x"] error:&err];
        id<MTLComputePipelineState> pCompute  = [dev newComputePipelineStateWithFunction:[ofLib newFunctionWithName:@"ffx_of_compute_v5"] error:&err];
        id<MTLComputePipelineState> pFilter   = [dev newComputePipelineStateWithFunction:[ofLib newFunctionWithName:@"ffx_of_filter_v5"] error:&err];
        id<MTLComputePipelineState> pScale    = [dev newComputePipelineStateWithFunction:[ofLib newFunctionWithName:@"ffx_of_scale_v5"] error:&err];
        id<MTLComputePipelineState> pExport   = [dev newComputePipelineStateWithFunction:[ofLib newFunctionWithName:@"ffx_of_export_rg16f"] error:&err];
        id<MTLComputePipelineState> pScdHist  = [dev newComputePipelineStateWithFunction:[scdLib newFunctionWithName:@"ffx_of_scd_histogram"] error:&err];
        id<MTLComputePipelineState> pScdDiv   = [dev newComputePipelineStateWithFunction:[scdLib newFunctionWithName:@"ffx_of_scd_divergence"] error:&err];
        id<MTLComputePipelineState> pHudBlend = [dev newComputePipelineStateWithFunction:[hudLib newFunctionWithName:@"fg_hud_stability_blend"] error:&err];
        id<MTLComputePipelineState> pUpMV     = [dev newComputePipelineStateWithFunction:[helperLib newFunctionWithName:@"upsample_mv_bilinear"] error:&err];

        const int W = 1472, H = 960;
        id<MTLBuffer> globalHist = [dev newBufferWithLength:9 * 256 * sizeof(uint32_t) options:MTLResourceStorageModeShared];
        id<MTLBuffer> prevHist   = [dev newBufferWithLength:9 * 256 * sizeof(float)    options:MTLResourceStorageModeShared];
        id<MTLBuffer> scdTemp    = [dev newBufferWithLength:3 * sizeof(uint32_t)       options:MTLResourceStorageModeShared];
        id<MTLBuffer> scdOutput  = [dev newBufferWithLength:4 * sizeof(uint32_t)       options:MTLResourceStorageModeShared];

        id<MTLTexture> texA = make_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead, MTLStorageModeShared);
        id<MTLTexture> texB = make_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead, MTLStorageModeShared);
        id<MTLTexture> lumaA0 = make_tex(dev, MTLPixelFormatR8Uint, W, H, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModePrivate);
        id<MTLTexture> lumaB0 = make_tex(dev, MTLPixelFormatR8Uint, W, H, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModePrivate);

        // ---------------------------------------------------------------------
        // Gate 1: SCD Accuracy
        // ---------------------------------------------------------------------
        printf("\n--- Gate 1: SCD Accuracy (%dx%d, threshold=0.45) ---\n", W, H);
        struct ScdCase { const char *name; int sx, sy, mode, bdelta; int expectedCut; } scdCases[8] = {
            {"static_0px",          0,  0, 0, 0, 0},
            {"slow_pan_2px",        2,  0, 0, 0, 0},
            {"fast_pan_24px",      24, -8, 0, 0, 0},
            {"fast_pan_64px",      64,-16, 0, 0, 0},
            {"brightness_shift_+2", 0,  0, 0, 2, 0},
            {"hard_cut_new_scene",  0,  0, 1, 0, 1},
            {"hard_cut_invert",     0,  0, 2, 0, 1},
            {"hard_cut_to_black",   0,  0, 3, 0, 1},
        };
        upload_bgra_scene(texA, 0, 0, 0, 0);

        for (int c = 0; c < 8; c++) {
            reset_scd_buffers(globalHist, prevHist, scdTemp, scdOutput);
            upload_bgra_scene(texB, scdCases[c].sx, scdCases[c].sy, scdCases[c].mode, scdCases[c].bdelta);

            // Frame 0: prime prevHist with texA
            id<MTLCommandBuffer> cb0 = [q commandBuffer];
            id<MTLComputeCommandEncoder> e0 = [cb0 computeCommandEncoder];
            [e0 setComputePipelineState:pPrepLuma];
            [e0 setTexture:texA atIndex:0]; [e0 setTexture:lumaA0 atIndex:1];
            [e0 dispatchThreadgroups:MTLSizeMake((W + 15) / 16, (H + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [e0 endEncoding];
            encode_scd(cb0, pScdHist, pScdDiv, lumaA0, globalHist, prevHist, scdTemp, scdOutput, 0.45f);
            [cb0 commit]; [cb0 waitUntilCompleted];

            // Frame 1: test texB against texA's prevHist
            id<MTLCommandBuffer> cb1 = [q commandBuffer];
            id<MTLComputeCommandEncoder> e1 = [cb1 computeCommandEncoder];
            [e1 setComputePipelineState:pPrepLuma];
            [e1 setTexture:texB atIndex:0]; [e1 setTexture:lumaB0 atIndex:1];
            [e1 dispatchThreadgroups:MTLSizeMake((W + 15) / 16, (H + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [e1 endEncoding];
            encode_scd(cb1, pScdHist, pScdDiv, lumaB0, globalHist, prevHist, scdTemp, scdOutput, 0.45f);
            [cb1 commit]; [cb1 waitUntilCompleted];

            uint32_t *outPtr = (uint32_t *)scdOutput.contents;
            float divVal = 0.0f;
            memcpy(&divVal, &outPtr[0], sizeof(float));
            uint32_t isCut = outPtr[3];
            printf("  Case %-22s div=%.5f sceneChanged=%u (expected=%d) %s\n",
                   scdCases[c].name, divVal, isCut, scdCases[c].expectedCut,
                   ((int)isCut == scdCases[c].expectedCut) ? "PASS" : "FAIL");
        }

        // ---------------------------------------------------------------------
        // Gate 2: HUD Stability Accuracy
        // ---------------------------------------------------------------------
        printf("\n--- Gate 2: HUD Stability Accuracy (%dx%d) ---\n", W, H);
        id<MTLTexture> hudA    = make_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead, MTLStorageModeShared);
        id<MTLTexture> hudB    = make_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead, MTLStorageModeShared);
        id<MTLTexture> hudM    = make_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead, MTLStorageModeShared);
        id<MTLTexture> hudGT   = make_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead, MTLStorageModeShared);
        id<MTLTexture> hudOut  = make_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModeShared);

        size_t nPx = (size_t)W * (size_t)H;
        uint8_t *bA  = (uint8_t *)malloc(nPx * 4);
        uint8_t *bB  = (uint8_t *)malloc(nPx * 4);
        uint8_t *bM  = (uint8_t *)malloc(nPx * 4);
        uint8_t *bGT = (uint8_t *)malloc(nPx * 4);

        for (int y = 0; y < H; y++) {
            for (int x = 0; x < W; x++) {
                size_t p = ((size_t)y * (size_t)W + (size_t)x) * 4;
                uint8_t bgA, bgB, bgM;
                // Low-contrast moving region: x in [100..400), y in [400..700)
                if (x >= 100 && x < 400 && y >= 400 && y < 700) {
                    bgA = (uint8_t)lrint(120.0 + 10.0 * sin(x * 0.08 + y * 0.05));
                    bgB = (uint8_t)lrint(120.0 + 10.0 * sin((x - 12) * 0.08 + y * 0.05));
                    bgM = (uint8_t)lrint(120.0 + 10.0 * sin((x - 6) * 0.08 + y * 0.05));
                } else {
                    bgA = eval_scene_luma(x, y, 0);
                    bgB = eval_scene_luma(x - 16, y, 0);
                    bgM = eval_scene_luma(x - 8, y, 0);
                }

                // Static solid HUD bar: x in [100..500), y in [800..840)
                BOOL isSolidHud = (x >= 100 && x < 500 && y >= 800 && y < 840);
                // Static 1-px thin HUD crosshair: center (736, 480) arm=30
                BOOL isThinHud = ((x == 736 && abs(y - 480) <= 30) || (y == 480 && abs(x - 736) <= 30));

                uint8_t vA = bgA, vB = bgB, vGT = bgM, vM = bgM;
                if (isSolidHud) {
                    vA = vB = vGT = 220;
                    // Inject 0.25 (~64/255) ghosting corruption into M
                    vM = (uint8_t)(220 - 64);
                } else if (isThinHud) {
                    vA = vB = vGT = 245;
                    vM = (uint8_t)(245 - 64);
                }

                for (int c = 0; c < 3; c++) {
                    bA[p + c] = vA; bB[p + c] = vB; bM[p + c] = vM; bGT[p + c] = vGT;
                }
                bA[p + 3] = bB[p + 3] = bM[p + 3] = bGT[p + 3] = 255;
            }
        }
        [hudA  replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:bA  bytesPerRow:W * 4];
        [hudB  replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:bB  bytesPerRow:W * 4];
        [hudM  replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:bM  bytesPerRow:W * 4];
        [hudGT replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:bGT bytesPerRow:W * 4];

        HudStabilityParams hp = {1.5f / 255.0f, 0.08f, 0.02f, 0.08f, 0.25f, 0.03f, 0u, 0u};
        {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e setComputePipelineState:pHudBlend];
            [e setTexture:hudA atIndex:0]; [e setTexture:hudB atIndex:1];
            [e setTexture:hudM atIndex:2]; [e setTexture:hudOut atIndex:3];
            [e setBytes:&hp length:sizeof(hp) atIndex:0];
            [e dispatchThreadgroups:MTLSizeMake((W + 15) / 16, (H + 15) / 16, 1)
                threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [e endEncoding];
            [cb commit]; [cb waitUntilCompleted];
        }

        uint8_t *bOut = (uint8_t *)malloc(nPx * 4);
        [hudOut getBytes:bOut bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];

        double beforeMae[4] = {0}, afterMae[4] = {0};
        size_t cnt[4] = {0};
        for (int y = 0; y < H; y++) {
            for (int x = 0; x < W; x++) {
                size_t p = ((size_t)y * (size_t)W + (size_t)x) * 4;
                int reg = -1;
                if ((x == 736 && abs(y - 480) <= 30) || (y == 480 && abs(x - 736) <= 30)) reg = 0; // thin_static_hud
                else if (x >= 100 && x < 500 && y >= 800 && y < 840) reg = 1; // solid_static_hud
                else if (x >= 116 && x < 384 && y >= 416 && y < 684) reg = 3; // moving_low_contrast
                else if (x >= 600 && x < 1200 && y >= 100 && y < 400) reg = 2; // moving_textured_bg
                if (reg >= 0) {
                    beforeMae[reg] += fabs((double)bM[p] - (double)bGT[p]) / 255.0;
                    afterMae[reg]  += fabs((double)bOut[p] - (double)bGT[p]) / 255.0;
                    cnt[reg]++;
                }
            }
        }
        const char *regNames[4] = {"thin_static_hud", "solid_static_hud", "moving_textured_bg", "moving_low_contrast"};
        for (int r = 0; r < 4; r++) {
            printf("  Region %-20s MAE before=%.5f -> after=%.5f\n",
                   regNames[r], beforeMae[r] / cnt[r], afterMae[r] / cnt[r]);
        }
        free(bA); free(bB); free(bM); free(bGT); free(bOut);

        // ---------------------------------------------------------------------
        // Gate 3: Authentic R176 Elden Ring Safety Check (512x512)
        // ---------------------------------------------------------------------
        printf("\n--- Gate 3: Authentic R176 Elden Ring Safety Check (512x512) ---\n");
        char pathA[1024], pathB[1024];
        snprintf(pathA, sizeof(pathA), "%s/A.BGRA8Unorm.raw", R176_DIR);
        snprintf(pathB, sizeof(pathB), "%s/B.BGRA8Unorm.raw", R176_DIR);
        FILE *fa = fopen(pathA, "rb"), *fb = fopen(pathB, "rb");
        if (fa && fb) {
            size_t rPx = 512 * 512;
            uint8_t *rA = (uint8_t *)malloc(rPx * 4), *rB = (uint8_t *)malloc(rPx * 4);
            fread(rA, 1, rPx * 4, fa); fread(rB, 1, rPx * 4, fb);
            fclose(fa); fclose(fb);

            float *imgA = (float *)malloc(rPx * 3 * sizeof(float));
            for (size_t i = 0; i < rPx; i++) {
                imgA[i * 3 + 0] = rA[i * 4 + 2] / 255.0f;
                imgA[i * 3 + 1] = rA[i * 4 + 1] / 255.0f;
                imgA[i * 3 + 2] = rA[i * 4 + 0] / 255.0f;
            }

            id<MTLTexture> sA = make_tex(dev, MTLPixelFormatBGRA8Unorm, 512, 512, MTLTextureUsageShaderRead, MTLStorageModeShared);
            id<MTLTexture> sB = make_tex(dev, MTLPixelFormatBGRA8Unorm, 512, 512, MTLTextureUsageShaderRead, MTLStorageModeShared);
            [sA replaceRegion:MTLRegionMake2D(0, 0, 512, 512) mipmapLevel:0 withBytes:rA bytesPerRow:512 * 4];
            [sB replaceRegion:MTLRegionMake2D(0, 0, 512, 512) mipmapLevel:0 withBytes:rB bytesPerRow:512 * 4];

            // Build 4-level pyramids + OF v5
            id<MTLTexture> lA[4], lB[4], oPi[4], oPo[4];
            int lw = 512, lh = 512;
            for (int l = 0; l < 4; l++) {
                MTLTextureUsage lu = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                lA[l]  = make_tex(dev, MTLPixelFormatR8Uint,   lw, lh, lu, MTLStorageModePrivate);
                lB[l]  = make_tex(dev, MTLPixelFormatR8Uint,   lw, lh, lu, MTLStorageModePrivate);
                oPi[l] = make_tex(dev, MTLPixelFormatRG16Sint, (lw + 7) / 8, (lh + 7) / 8, lu, MTLStorageModePrivate);
                oPo[l] = make_tex(dev, MTLPixelFormatRG16Sint, (lw + 7) / 8, (lh + 7) / 8, lu, MTLStorageModePrivate);
                lw = (lw + 1) / 2; lh = (lh + 1) / 2;
            }
            id<MTLTexture> mv64  = make_tex(dev, MTLPixelFormatRG16Float, 64, 64, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModePrivate);
            id<MTLTexture> mv512 = make_tex(dev, MTLPixelFormatRG16Float, 512, 512, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModePrivate);

            MTLFXFrameInterpolatorDescriptor *d512 = [[MTLFXFrameInterpolatorDescriptor alloc] init];
            d512.colorTextureFormat = MTLPixelFormatBGRA8Unorm;
            d512.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
            d512.depthTextureFormat = MTLPixelFormatR32Float;
            d512.motionTextureFormat = MTLPixelFormatRG16Float;
            d512.inputWidth = 512; d512.inputHeight = 512;
            d512.outputWidth = 512; d512.outputHeight = 512;
            id<MTLFXFrameInterpolator> fx512 = [d512 newFrameInterpolatorWithDevice:dev];

            id<MTLTexture> dep512 = make_tex(dev, MTLPixelFormatR32Float, 512, 512, fx512.depthTextureUsage | MTLTextureUsageShaderRead, MTLStorageModeShared);
            float *db = (float *)malloc(rPx * sizeof(float));
            for (size_t i = 0; i < rPx; i++) db[i] = 0.5f;
            [dep512 replaceRegion:MTLRegionMake2D(0, 0, 512, 512) mipmapLevel:0 withBytes:db bytesPerRow:512 * sizeof(float)];
            free(db);

            id<MTLTexture> mfxOut512 = make_tex(dev, MTLPixelFormatBGRA8Unorm, 512, 512, fx512.outputTextureUsage | MTLTextureUsageShaderRead, MTLStorageModeShared);
            id<MTLTexture> hudOut512 = make_tex(dev, MTLPixelFormatBGRA8Unorm, 512, 512, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModeShared);

            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e setComputePipelineState:pPrepLuma];
            [e setTexture:sA atIndex:0]; [e setTexture:lA[0] atIndex:1];
            [e dispatchThreadgroups:MTLSizeMake(32, 32, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [e setTexture:sB atIndex:0]; [e setTexture:lB[0] atIndex:1];
            [e dispatchThreadgroups:MTLSizeMake(32, 32, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [e setComputePipelineState:pDown2x];
            for (int l = 0; l < 3; l++) {
                NSUInteger dw = lA[l + 1].width, dh = lA[l + 1].height;
                [e setTexture:lA[l] atIndex:0]; [e setTexture:lA[l + 1] atIndex:1];
                [e dispatchThreadgroups:MTLSizeMake((dw + 7) / 8, (dh + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                [e setTexture:lB[l] atIndex:0]; [e setTexture:lB[l + 1] atIndex:1];
                [e dispatchThreadgroups:MTLSizeMake((dw + 7) / 8, (dh + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            for (int l = 3; l >= 0; l--) {
                FfxOpticalFlowParams params = {(uint32_t)l, 4u, 0u, 0u};
                [e setComputePipelineState:pCompute];
                [e setTexture:lB[l] atIndex:0]; [e setTexture:lA[l] atIndex:1];
                [e setTexture:oPi[l] atIndex:2]; [e setTexture:oPi[l] atIndex:3];
                [e setBytes:&params length:sizeof(params) atIndex:0];
                [e dispatchThreadgroups:MTLSizeMake((lB[l].width + 15) / 16, (lB[l].height + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
                [e setComputePipelineState:pFilter];
                [e setTexture:oPi[l] atIndex:0]; [e setTexture:oPo[l] atIndex:1];
                [e dispatchThreadgroups:MTLSizeMake((oPo[l].width + 7) / 8, (oPo[l].height + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                if (l > 0) {
                    [e setComputePipelineState:pScale];
                    [e setTexture:lB[l] atIndex:0]; [e setTexture:lA[l] atIndex:1];
                    [e setTexture:oPo[l] atIndex:2]; [e setTexture:oPi[l - 1] atIndex:3];
                    [e setBytes:&params length:sizeof(params) atIndex:0];
                    [e dispatchThreadgroups:MTLSizeMake((oPi[l - 1].width + 3) / 4, (oPi[l - 1].height + 3) / 4, 1) threadsPerThreadgroup:MTLSizeMake(4, 4, 4)];
                }
            }
            [e setComputePipelineState:pExport];
            [e setTexture:oPo[0] atIndex:0]; [e setTexture:mv64 atIndex:1];
            [e dispatchThreadgroups:MTLSizeMake(8, 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [e setComputePipelineState:pUpMV];
            [e setTexture:mv64 atIndex:0]; [e setTexture:mv512 atIndex:1];
            [e dispatchThreadgroups:MTLSizeMake(64, 64, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [e endEncoding];
            [cb commit]; [cb waitUntilCompleted];

            fx512.deltaTime = 1.0f / 60.0f; fx512.nearPlane = 0.1f; fx512.farPlane = 100.0f;
            fx512.fieldOfView = 60.0f; fx512.aspectRatio = 1.0f;
            fx512.motionVectorScaleX = 1.0f; fx512.motionVectorScaleY = 1.0f; fx512.depthReversed = NO;

            for (int step = 0; step < 3; step++) {
                fx512.prevColorTexture = sA;
                fx512.colorTexture = (step < 2) ? sA : sB;
                fx512.depthTexture = dep512; fx512.motionTexture = mv512; fx512.outputTexture = mfxOut512;
                fx512.shouldResetHistory = (step == 0);
                id<MTLCommandBuffer> cbf = [q commandBuffer];
                [fx512 encodeToCommandBuffer:cbf];
                [cbf commit]; [cbf waitUntilCompleted];
            }

            id<MTLCommandBuffer> cbh = [q commandBuffer];
            id<MTLComputeCommandEncoder> eh = [cbh computeCommandEncoder];
            [eh setComputePipelineState:pHudBlend];
            [eh setTexture:sA atIndex:0]; [eh setTexture:sB atIndex:1];
            [eh setTexture:mfxOut512 atIndex:2]; [eh setTexture:hudOut512 atIndex:3];
            [eh setBytes:&hp length:sizeof(hp) atIndex:0];
            [eh dispatchThreadgroups:MTLSizeMake(32, 32, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [eh endEncoding];
            [cbh commit]; [cbh waitUntilCompleted];

            uint8_t *rawMfx = (uint8_t *)malloc(rPx * 4), *rawHud = (uint8_t *)malloc(rPx * 4);
            [mfxOut512 getBytes:rawMfx bytesPerRow:512 * 4 fromRegion:MTLRegionMake2D(0, 0, 512, 512) mipmapLevel:0];
            [hudOut512 getBytes:rawHud bytesPerRow:512 * 4 fromRegion:MTLRegionMake2D(0, 0, 512, 512) mipmapLevel:0];
            float *fMfx = (float *)malloc(rPx * 3 * sizeof(float)), *fHud = (float *)malloc(rPx * 3 * sizeof(float));
            for (size_t i = 0; i < rPx; i++) {
                fMfx[i * 3 + 0] = rawMfx[i * 4 + 2] / 255.0f; fMfx[i * 3 + 1] = rawMfx[i * 4 + 1] / 255.0f; fMfx[i * 3 + 2] = rawMfx[i * 4 + 0] / 255.0f;
                fHud[i * 3 + 0] = rawHud[i * 4 + 2] / 255.0f; fHud[i * 3 + 1] = rawHud[i * 4 + 1] / 255.0f; fHud[i * 3 + 2] = rawHud[i * 4 + 0] / 255.0f;
            }
            print_r176_summary("ffx_of_v5_step2 (no HUD pass)", fMfx, imgA);
            print_r176_summary("ffx_of_v5_step2 + hud_stability", fHud, imgA);
            free(rawMfx); free(rawHud); free(fMfx); free(fHud); free(rA); free(rB); free(imgA);
        } else {
            printf("  R176 raw files not found, skipping Gate 3.\n");
        }

        // ---------------------------------------------------------------------
        // Gate 4: Full Pipeline GPU Latency Benchmark (1472x960)
        // ---------------------------------------------------------------------
        printf("\n--- Gate 4: Full Pipeline GPU Latency Benchmark (%dx%d, 100 iters) ---\n", W, H);
        id<MTLTexture> lA5[5], lB5[5], oPi5[5], oPo5[5];
        int lw5 = W, lh5 = H;
        for (int l = 0; l < 5; l++) {
            MTLTextureUsage lu = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            lA5[l]  = make_tex(dev, MTLPixelFormatR8Uint,   lw5, lh5, lu, MTLStorageModePrivate);
            lB5[l]  = make_tex(dev, MTLPixelFormatR8Uint,   lw5, lh5, lu, MTLStorageModePrivate);
            oPi5[l] = make_tex(dev, MTLPixelFormatRG16Sint, (lw5 + 7) / 8, (lh5 + 7) / 8, lu, MTLStorageModePrivate);
            oPo5[l] = make_tex(dev, MTLPixelFormatRG16Sint, (lw5 + 7) / 8, (lh5 + 7) / 8, lu, MTLStorageModePrivate);
            lw5 = (lw5 + 1) / 2; lh5 = (lh5 + 1) / 2;
        }
        id<MTLTexture> mv184  = make_tex(dev, MTLPixelFormatRG16Float, (W + 7) / 8, (H + 7) / 8, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModePrivate);
        id<MTLTexture> mv1472 = make_tex(dev, MTLPixelFormatRG16Float, W, H, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModePrivate);

        MTLFXFrameInterpolatorDescriptor *d1472 = [[MTLFXFrameInterpolatorDescriptor alloc] init];
        d1472.colorTextureFormat = MTLPixelFormatBGRA8Unorm;
        d1472.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
        d1472.depthTextureFormat = MTLPixelFormatR32Float;
        d1472.motionTextureFormat = MTLPixelFormatRG16Float;
        d1472.inputWidth = W; d1472.inputHeight = H;
        d1472.outputWidth = W; d1472.outputHeight = H;
        id<MTLFXFrameInterpolator> fx1472 = [d1472 newFrameInterpolatorWithDevice:dev];
        id<MTLTexture> dep1472 = make_tex(dev, MTLPixelFormatR32Float, W, H, fx1472.depthTextureUsage | MTLTextureUsageShaderRead, MTLStorageModePrivate);
        id<MTLTexture> mfxOut  = make_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, fx1472.outputTextureUsage | MTLTextureUsageShaderRead, MTLStorageModePrivate);
        id<MTLTexture> finalOut = make_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModePrivate);

        // Prime lA5
        {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e setComputePipelineState:pPrepLuma];
            [e setTexture:texA atIndex:0]; [e setTexture:lA5[0] atIndex:1];
            [e dispatchThreadgroups:MTLSizeMake((W + 15) / 16, (H + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [e setComputePipelineState:pDown2x];
            for (int l = 0; l < 4; l++) {
                NSUInteger dw = lA5[l + 1].width, dh = lA5[l + 1].height;
                [e setTexture:lA5[l] atIndex:0]; [e setTexture:lA5[l + 1] atIndex:1];
                [e dispatchThreadgroups:MTLSizeMake((dw + 7) / 8, (dh + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            [e endEncoding];
            [cb commit]; [cb waitUntilCompleted];
        }

        const int warmup = 10, iters = 100;
        double scdT[100], hudT[100], fullT[100];
        reset_scd_buffers(globalHist, prevHist, scdTemp, scdOutput);

        for (int i = 0; i < warmup + iters; i++) {
            // 1. SCD only
            id<MTLCommandBuffer> cbS = [q commandBuffer];
            encode_scd(cbS, pScdHist, pScdDiv, lA5[0], globalHist, prevHist, scdTemp, scdOutput, 0.45f);
            [cbS commit];
            [cbS waitUntilCompleted];

            // 2. HUD only
            id<MTLCommandBuffer> cbH = [q commandBuffer];
            id<MTLComputeCommandEncoder> eh = [cbH computeCommandEncoder];
            [eh setComputePipelineState:pHudBlend];
            [eh setTexture:texA atIndex:0]; [eh setTexture:texB atIndex:1];
            [eh setTexture:mfxOut atIndex:2]; [eh setTexture:finalOut atIndex:3];
            [eh setBytes:&hp length:sizeof(hp) atIndex:0];
            [eh dispatchThreadgroups:MTLSizeMake((W + 15) / 16, (H + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [eh endEncoding];
            [cbH commit];
            [cbH waitUntilCompleted];

            // 3. Full pipeline in 1 command buffer
            id<MTLCommandBuffer> cbF = [q commandBuffer];
            id<MTLComputeCommandEncoder> e = [cbF computeCommandEncoder];
            [e setComputePipelineState:pPrepLuma];
            [e setTexture:texB atIndex:0]; [e setTexture:lB5[0] atIndex:1];
            [e dispatchThreadgroups:MTLSizeMake((W + 15) / 16, (H + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [e setComputePipelineState:pDown2x];
            for (int l = 0; l < 4; l++) {
                NSUInteger dw = lB5[l + 1].width, dh = lB5[l + 1].height;
                [e setTexture:lB5[l] atIndex:0]; [e setTexture:lB5[l + 1] atIndex:1];
                [e dispatchThreadgroups:MTLSizeMake((dw + 7) / 8, (dh + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            [e endEncoding];

            encode_scd(cbF, pScdHist, pScdDiv, lB5[0], globalHist, prevHist, scdTemp, scdOutput, 0.45f);

            id<MTLComputeCommandEncoder> eof = [cbF computeCommandEncoder];
            for (int l = 4; l >= 0; l--) {
                FfxOpticalFlowParams params = {(uint32_t)l, 5u, 0u, 0u};
                [eof setComputePipelineState:pCompute];
                [eof setTexture:lB5[l] atIndex:0]; [eof setTexture:lA5[l] atIndex:1];
                [eof setTexture:oPi5[l] atIndex:2]; [eof setTexture:oPi5[l] atIndex:3];
                [eof setBytes:&params length:sizeof(params) atIndex:0];
                [eof dispatchThreadgroups:MTLSizeMake((lB5[l].width + 15) / 16, (lB5[l].height + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
                [eof setComputePipelineState:pFilter];
                [eof setTexture:oPi5[l] atIndex:0]; [eof setTexture:oPo5[l] atIndex:1];
                [eof dispatchThreadgroups:MTLSizeMake((oPo5[l].width + 7) / 8, (oPo5[l].height + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                if (l > 0) {
                    [eof setComputePipelineState:pScale];
                    [eof setTexture:lB5[l] atIndex:0]; [eof setTexture:lA5[l] atIndex:1];
                    [eof setTexture:oPo5[l] atIndex:2]; [eof setTexture:oPi5[l - 1] atIndex:3];
                    [eof setBytes:&params length:sizeof(params) atIndex:0];
                    [eof dispatchThreadgroups:MTLSizeMake((oPi5[l - 1].width + 3) / 4, (oPi5[l - 1].height + 3) / 4, 1) threadsPerThreadgroup:MTLSizeMake(4, 4, 4)];
                }
            }
            [eof setComputePipelineState:pExport];
            [eof setTexture:oPo5[0] atIndex:0]; [eof setTexture:mv184 atIndex:1];
            [eof dispatchThreadgroups:MTLSizeMake((mv184.width + 7) / 8, (mv184.height + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [eof setComputePipelineState:pUpMV];
            [eof setTexture:mv184 atIndex:0]; [eof setTexture:mv1472 atIndex:1];
            [eof dispatchThreadgroups:MTLSizeMake((W + 7) / 8, (H + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [eof endEncoding];

            fx1472.prevColorTexture = texA; fx1472.colorTexture = texB;
            fx1472.depthTexture = dep1472; fx1472.motionTexture = mv1472; fx1472.outputTexture = mfxOut;
            fx1472.deltaTime = 1.0f / 30.0f; fx1472.nearPlane = 0.1f; fx1472.farPlane = 100.0f;
            fx1472.fieldOfView = 60.0f; fx1472.aspectRatio = (float)W / (float)H;
            fx1472.motionVectorScaleX = 1.0f; fx1472.motionVectorScaleY = 1.0f; fx1472.depthReversed = NO;
            fx1472.shouldResetHistory = (i == 0);
            [fx1472 encodeToCommandBuffer:cbF];

            id<MTLComputeCommandEncoder> e2 = [cbF computeCommandEncoder];
            [e2 setComputePipelineState:pHudBlend];
            [e2 setTexture:texA atIndex:0]; [e2 setTexture:texB atIndex:1];
            [e2 setTexture:mfxOut atIndex:2]; [e2 setTexture:finalOut atIndex:3];
            [e2 setBytes:&hp length:sizeof(hp) atIndex:0];
            [e2 dispatchThreadgroups:MTLSizeMake((W + 15) / 16, (H + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [e2 endEncoding];
            [cbF commit];
            [cbF waitUntilCompleted];

            if (i >= warmup) {
                scdT[i - warmup]  = (cbS.GPUEndTime - cbS.GPUStartTime) * 1000.0;
                hudT[i - warmup]  = (cbH.GPUEndTime - cbH.GPUStartTime) * 1000.0;
                fullT[i - warmup] = (cbF.GPUEndTime - cbF.GPUStartTime) * 1000.0;
            }
        }
        qsort(scdT, iters, sizeof(double), cmp_double);
        qsort(hudT, iters, sizeof(double), cmp_double);
        qsort(fullT, iters, sizeof(double), cmp_double);
        printf("  SCD (hist+div)      : p50=%.4f ms, p95=%.4f ms, max=%.4f ms\n",
               percentile_sorted(scdT, iters, 0.50), percentile_sorted(scdT, iters, 0.95), scdT[iters - 1]);
        printf("  HUD Stability Blend : p50=%.4f ms, p95=%.4f ms, max=%.4f ms\n",
               percentile_sorted(hudT, iters, 0.50), percentile_sorted(hudT, iters, 0.95), hudT[iters - 1]);
        printf("  FULL PIPELINE (1 CB): p50=%.4f ms, p95=%.4f ms, max=%.4f ms\n",
               percentile_sorted(fullT, iters, 0.50), percentile_sorted(fullT, iters, 0.95), fullT[iters - 1]);
    }
    return 0;
}
