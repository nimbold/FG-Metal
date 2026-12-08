// SPDX-License-Identifier: Apache-2.0
// Authentic R176 512x512 Elden Ring ROI evaluation of ffx_opticalflow_v5.metal + MTLFXFrameInterpolator.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { ROI_W = 512, ROI_H = 512, NUM_LEVELS = 4 };

static const char *R176_DIR =
    "/Users/nima/Documents/Code/FG-Metal-R176/experiments/metalfx_frame_interpolator_R93/"
    "r176-evidence/candidate/live-r176-20261118T0754Z/evidence/"
    "r175-player-amb-0271a670-a356-4866-82b8-d2b8fbbf9824";

typedef struct {
    uint32_t level;
    uint32_t numLevels;
    uint32_t sceneChanged;
    uint32_t reserved;
} FfxOpticalFlowParams;

typedef struct {
    const char *name;
    int x, y, w, h;
    BOOL isFG;
    float trueDx, trueDy; // B -> A ground truth from R194-OFFLINE-VALIDATION.md
} R176ROI;

static const R176ROI kROIs[] = {
    {"tarnished_helmet",       195, 170,  75,  70, YES, +24.0f, +3.0f},
    {"tarnished_shoulders",    155, 235, 165,  95, YES, +16.0f, +7.0f},
    {"tarnished_torso_tabard", 165, 325, 130, 135, YES, +12.0f, +3.0f},
    {"sword_upper_blade",      265,  25, 115, 150, YES, -18.0f, +3.0f},
    {"bg_upper_left_flowers",   20,  10, 150, 130, NO,   -2.0f, -1.0f},
    {"bg_upper_right_rock",    340,  10, 150, 110, NO,   -2.0f, -1.0f},
    {"bg_right_ground",        350, 220, 140, 140, NO,   -4.0f, -2.0f},
};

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

static id<MTLTexture> makeTex(id<MTLDevice> dev, MTLPixelFormat fmt,
                              NSUInteger w, NSUInteger h,
                              MTLTextureUsage usage, MTLStorageMode storage) {
    MTLTextureDescriptor *d =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    d.usage = usage;
    d.storageMode = storage;
    return [dev newTextureWithDescriptor:d];
}

static BOOL waitCB(id<MTLCommandBuffer> cb, const char *label) {
    if (!cb) return NO;
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        fprintf(stderr, "ERROR %s status=%ld err=%s\n", label, (long)cb.status,
                cb.error.localizedDescription.UTF8String ?: "none");
        return NO;
    }
    return YES;
}

static double roiEdgeEnergy(const float *rgb, R176ROI r) {
    double sum = 0.0; size_t cnt = 0;
    for (int y = r.y + 1; y < r.y + r.h - 1; ++y) {
        for (int x = r.x + 1; x < r.x + r.w - 1; ++x) {
            for (int c = 0; c < 3; ++c) {
                float gx = rgb[((size_t)y * ROI_W + x + 1) * 3 + c] - rgb[((size_t)y * ROI_W + x - 1) * 3 + c];
                float gy = rgb[((size_t)(y + 1) * ROI_W + x) * 3 + c] - rgb[((size_t)(y - 1) * ROI_W + x) * 3 + c];
                sum += sqrt((double)gx * gx + (double)gy * gy);
            }
            ++cnt;
        }
    }
    return sum / (double)(cnt * 3);
}

static double roiMad(const float *xImg, const float *yImg, R176ROI r) {
    double sum = 0.0; size_t cnt = 0;
    for (int y = r.y; y < r.y + r.h; ++y) {
        for (int x = r.x; x < r.x + r.w; ++x) {
            size_t p = ((size_t)y * ROI_W + x) * 3;
            for (int c = 0; c < 3; ++c) sum += fabs((double)xImg[p + c] - (double)yImg[p + c]);
            ++cnt;
        }
    }
    return sum / (double)(cnt * 3);
}

static void evalCandidate(const char *label, const float *cand,
                          const float *imgA, const float *imgB, const float *blendAB) {
    printf("\n=== R176_ROI_EVAL candidate=%s ===\n", label);
    double fgEdgeSum = 0.0, fgMadSum = 0.0; int fgCnt = 0;
    double bgEdgeSum = 0.0, bgMadSum = 0.0; int bgCnt = 0;

    for (size_t i = 0; i < sizeof(kROIs) / sizeof(kROIs[0]); ++i) {
        R176ROI r = kROIs[i];
        double eA = roiEdgeEnergy(imgA, r);
        double eC = roiEdgeEnergy(cand, r);
        double vsA = eC / fmax(eA, 1e-9);
        double madBlend = roiMad(cand, blendAB, r);
        double madA = roiMad(cand, imgA, r);
        double madB = roiMad(cand, imgB, r);
        printf("ROI %-24s edgeEnergy=%.5f (vsA=%.3f) madBlend=%.5f madA=%.5f madB=%.5f\n",
               r.name, eC, vsA, madBlend, madA, madB);
        if (r.isFG) { fgEdgeSum += vsA; fgMadSum += madBlend; fgCnt++; }
        else        { bgEdgeSum += vsA; bgMadSum += madBlend; bgCnt++; }
    }
    printf("SUMMARY %-20s FG_edgeRatio=%.4f FG_madBlend=%.5f | BG_edgeRatio=%.4f BG_madBlend=%.5f\n",
           label, fgEdgeSum / fgCnt, fgMadSum / fgCnt, bgEdgeSum / bgCnt, bgMadSum / bgCnt);

    float prof[51] = {0};
    for (int x = 195; x <= 245; ++x) {
        double s = 0.0;
        for (int y = 185; y <= 220; ++y) {
            size_t p = ((size_t)y * ROI_W + x) * 3;
            s += 0.2126 * cand[p] + 0.7152 * cand[p + 1] + 0.0722 * cand[p + 2];
        }
        prof[x - 195] = (float)(s / 36.0);
    }
    float maxL = 0.0f; int maxX = 195;
    for (int i = 0; i <= 50; ++i) {
        if (prof[i] > maxL) { maxL = prof[i]; maxX = 195 + i; }
    }
    printf("HELMET_PROFILE peakX=%d peakLuma=%.4f localPeaks(>0.80*max):", maxX, maxL);
    for (int i = 1; i < 50; ++i) {
        if (prof[i] >= prof[i - 1] && prof[i] >= prof[i + 1] && prof[i] >= 0.80f * maxL) {
            printf(" (x=%d,%.4f)", 195 + i, prof[i]);
        }
    }
    printf("\n");
}

static void scoreMotionField512(id<MTLTexture> mv512) {
    uint16_t *raw = (uint16_t *)malloc((size_t)ROI_W * ROI_H * 2 * sizeof(uint16_t));
    [mv512 getBytes:raw bytesPerRow:ROI_W * 4 fromRegion:MTLRegionMake2D(0, 0, ROI_W, ROI_H) mipmapLevel:0];

    printf("\n=== R176_MV_ACCURACY (ffx_opticalflow_v5, 512x512 upsampled, B->A) ===\n");
    double fgEpeSum = 0.0; int fgCnt = 0;
    double bgEpeSum = 0.0; int bgCnt = 0;

    for (size_t i = 0; i < sizeof(kROIs) / sizeof(kROIs[0]); ++i) {
        R176ROI r = kROIs[i];
        double sumVx = 0.0, sumVy = 0.0, sumEpe = 0.0;
        double sumVx2 = 0.0, sumVy2 = 0.0;
        int zeroCnt = 0, cnt = 0;

        for (int y = r.y; y < r.y + r.h; y++) {
            for (int x = r.x; x < r.x + r.w; x++) {
                size_t idx = ((size_t)y * ROI_W + (size_t)x) * 2;
                float vx = halfToFloat(raw[idx + 0]);
                float vy = halfToFloat(raw[idx + 1]);
                sumVx += vx;
                sumVy += vy;
                sumVx2 += (double)vx * vx;
                sumVy2 += (double)vy * vy;
                sumEpe += hypotf(vx - r.trueDx, vy - r.trueDy);
                if (hypotf(vx, vy) < 0.25f) zeroCnt++;
                cnt++;
            }
        }
        double mx = sumVx / cnt;
        double my = sumVy / cnt;
        double var = fmax(0.0, (sumVx2 / cnt - mx * mx) + (sumVy2 / cnt - my * my));
        double stdCoh = sqrt(var);
        double epe = sumEpe / cnt;
        double zeroFrac = (double)zeroCnt / cnt;

        printf("ROI %-24s (%s) true=(%+5.1f,%+5.1f) | mean=(%+6.2f,%+6.2f) | EPE=%6.2f stdCoh=%5.2f zeroFrac=%.2f\n",
               r.name, r.isFG ? "FG" : "BG", r.trueDx, r.trueDy, mx, my, epe, stdCoh, zeroFrac);
        if (r.isFG) { fgEpeSum += epe; fgCnt++; }
        else        { bgEpeSum += epe; bgCnt++; }
    }
    printf("SUMMARY_EPE FG_Mean_EPE=%.3f | BG_Mean_EPE=%.3f\n",
           fgEpeSum / fgCnt, bgEpeSum / bgCnt);
    free(raw);
}

static void runMetalFXStep2(id<MTLDevice> dev, id<MTLCommandQueue> q,
                            const char *label,
                            id<MTLTexture> colA, id<MTLTexture> colB,
                            id<MTLTexture> dep, id<MTLTexture> mot,
                            const float *imgA, const float *imgB, const float *blendAB) {
    MTLFXFrameInterpolatorDescriptor *d = [[MTLFXFrameInterpolatorDescriptor alloc] init];
    d.colorTextureFormat = MTLPixelFormatRGBA16Float;
    d.outputTextureFormat = MTLPixelFormatRGBA16Float;
    d.depthTextureFormat = MTLPixelFormatR32Float;
    d.motionTextureFormat = MTLPixelFormatRG16Float;
    d.inputWidth = ROI_W;
    d.inputHeight = ROI_H;
    d.outputWidth = ROI_W;
    d.outputHeight = ROI_H;

    id<MTLFXFrameInterpolator> fx = [d newFrameInterpolatorWithDevice:dev];
    if (!fx) {
        printf("\n=== R176_ROI_EVAL candidate=%s: MTLFXFrameInterpolator creation FAILED ===\n", label);
        return;
    }

    id<MTLTexture> out = makeTex(dev, MTLPixelFormatRGBA16Float, ROI_W, ROI_H,
                                 fx.outputTextureUsage | MTLTextureUsageShaderRead, MTLStorageModePrivate);
    id<MTLTexture> rb = makeTex(dev, MTLPixelFormatRGBA16Float, ROI_W, ROI_H,
                                MTLTextureUsageShaderRead, MTLStorageModeShared);

    // Step 0: A -> A (shouldResetHistory = YES)
    fx.colorTexture = colA; fx.prevColorTexture = colA; fx.depthTexture = dep; fx.motionTexture = mot; fx.outputTexture = out;
    fx.deltaTime = 1.0f / 60.0f; fx.nearPlane = 0.1f; fx.farPlane = 100.0f; fx.fieldOfView = 60.0f;
    fx.aspectRatio = 1.0f; fx.motionVectorScaleX = 1.0f; fx.motionVectorScaleY = 1.0f; fx.depthReversed = NO;
    fx.shouldResetHistory = YES;
    id<MTLCommandBuffer> cb = [q commandBuffer];
    [fx encodeToCommandBuffer:cb];
    if (!waitCB(cb, "mfxReset")) return;

    // Step 1: A -> A (shouldResetHistory = NO)
    fx.colorTexture = colA; fx.prevColorTexture = colA; fx.depthTexture = dep; fx.motionTexture = mot; fx.outputTexture = out;
    fx.shouldResetHistory = NO;
    cb = [q commandBuffer];
    [fx encodeToCommandBuffer:cb];
    if (!waitCB(cb, "mfxStep1")) return;

    // Step 2: A -> B (shouldResetHistory = NO)
    fx.colorTexture = colB; fx.prevColorTexture = colA; fx.depthTexture = dep; fx.motionTexture = mot; fx.outputTexture = out;
    fx.shouldResetHistory = NO;
    cb = [q commandBuffer];
    [fx encodeToCommandBuffer:cb];
    if (!waitCB(cb, "mfxStep2")) return;

    cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:out toTexture:rb];
    [blit endEncoding];
    if (!waitCB(cb, "readback")) return;

    uint16_t *halfBuf = (uint16_t *)malloc((size_t)ROI_W * ROI_H * 4 * sizeof(uint16_t));
    [rb getBytes:halfBuf bytesPerRow:ROI_W * 8 fromRegion:MTLRegionMake2D(0, 0, ROI_W, ROI_H) mipmapLevel:0];
    float *outRgb = (float *)malloc((size_t)ROI_W * ROI_H * 3 * sizeof(float));
    for (size_t i = 0; i < (size_t)ROI_W * ROI_H; ++i) {
        for (int c = 0; c < 3; ++c) outRgb[i * 3 + c] = halfToFloat(halfBuf[i * 4 + c]);
    }
    evalCandidate(label, outRgb, imgA, imgB, blendAB);
    free(halfBuf);
    free(outRgb);
}

int main(int argc, const char *argv[]) {
    (void)argc;
    @autoreleasepool {
        printf("NO_GROUND_TRUTH_M_EXISTS: R176 512x512 ROI-derived local evaluation (ffx_opticalflow_v5 vs R189).\n");
        char pathA[1024], pathB[1024], pathM[1024];
        snprintf(pathA, sizeof(pathA), "%s/A.BGRA8Unorm.raw", R176_DIR);
        snprintf(pathB, sizeof(pathB), "%s/B.BGRA8Unorm.raw", R176_DIR);
        snprintf(pathM, sizeof(pathM), "%s/M.RGBA16Float.raw", R176_DIR);

        size_t nPx = (size_t)ROI_W * ROI_H;
        uint8_t *rawA = (uint8_t *)malloc(nPx * 4);
        uint8_t *rawB = (uint8_t *)malloc(nPx * 4);
        uint16_t *rawM = (uint16_t *)malloc(nPx * 8);
        FILE *fa = fopen(pathA, "rb"), *fb = fopen(pathB, "rb"), *fm = fopen(pathM, "rb");
        if (!fa || !fb || !fm) { fprintf(stderr, "Failed to open R176 raw files in %s\n", R176_DIR); return 1; }
        fread(rawA, 1, nPx * 4, fa); fread(rawB, 1, nPx * 4, fb); fread(rawM, 1, nPx * 8, fm);
        fclose(fa); fclose(fb); fclose(fm);

        float *imgA = (float *)malloc(nPx * 3 * sizeof(float));
        float *imgB = (float *)malloc(nPx * 3 * sizeof(float));
        float *imgM = (float *)malloc(nPx * 3 * sizeof(float));
        float *blendAB = (float *)malloc(nPx * 3 * sizeof(float));
        for (size_t i = 0; i < nPx; ++i) {
            imgA[i * 3 + 0] = rawA[i * 4 + 2] / 255.0f;
            imgA[i * 3 + 1] = rawA[i * 4 + 1] / 255.0f;
            imgA[i * 3 + 2] = rawA[i * 4 + 0] / 255.0f;
            imgB[i * 3 + 0] = rawB[i * 4 + 2] / 255.0f;
            imgB[i * 3 + 1] = rawB[i * 4 + 1] / 255.0f;
            imgB[i * 3 + 2] = rawB[i * 4 + 0] / 255.0f;
            imgM[i * 3 + 0] = halfToFloat(rawM[i * 4 + 0]);
            imgM[i * 3 + 1] = halfToFloat(rawM[i * 4 + 1]);
            imgM[i * 3 + 2] = halfToFloat(rawM[i * 4 + 2]);
            for (int c = 0; c < 3; ++c) blendAB[i * 3 + c] = 0.5f * (imgA[i * 3 + c] + imgB[i * 3 + c]);
        }

        evalCandidate("live_r176_M", imgM, imgA, imgB, blendAB);
        evalCandidate("ctrl_linear_blend", blendAB, imgA, imgB, blendAB);

        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> q = [dev newCommandQueue];

        NSError *err = nil;
        NSString *exeDir = [[NSString stringWithUTF8String:argv[0]] stringByDeletingLastPathComponent];
        NSString *metalPath = [exeDir stringByAppendingPathComponent:@"ffx_opticalflow_v5.metal"];
        NSString *ofSrc = [NSString stringWithContentsOfFile:metalPath encoding:NSUTF8StringEncoding error:&err];
        if (!ofSrc) {
            metalPath = @"/Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/ffx-opticalflow-metal/ffx_opticalflow_v5.metal";
            ofSrc = [NSString stringWithContentsOfFile:metalPath encoding:NSUTF8StringEncoding error:&err];
        }
        id<MTLLibrary> ofLib = [dev newLibraryWithSource:ofSrc options:nil error:&err];
        if (!ofLib) { fprintf(stderr, "OF Metal compile failed: %s\n", err.localizedDescription.UTF8String); return 1; }

        NSString *helperSrc =
            @"#include <metal_stdlib>\nusing namespace metal;\n"
             "kernel void bgra_to_rgba16f_and_depth(\n"
             "    texture2d<half, access::read>  inBGRA  [[texture(0)]],\n"
             "    texture2d<half, access::write> outRGBA [[texture(1)]],\n"
             "    texture2d<float, access::write> outDepth [[texture(2)]],\n"
             "    uint2 gid [[thread_position_in_grid]]) {\n"
             "  if (gid.x >= outRGBA.get_width() || gid.y >= outRGBA.get_height()) return;\n"
             "  half4 c = inBGRA.read(gid);\n"
             "  outRGBA.write(c, gid);\n"
             "  outDepth.write(float4(0.5f, 0.0f, 0.0f, 1.0f), gid);\n"
             "}\n"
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
        if (!helperLib) { fprintf(stderr, "Helper compile failed: %s\n", err.localizedDescription.UTF8String); return 1; }

        id<MTLComputePipelineState> pPrepare = [dev newComputePipelineStateWithFunction:[ofLib newFunctionWithName:@"ffx_of_prepare_luma"] error:&err];
        id<MTLComputePipelineState> pDown    = [dev newComputePipelineStateWithFunction:[ofLib newFunctionWithName:@"ffx_of_downsample_luma_2x"] error:&err];
        id<MTLComputePipelineState> pCompute = [dev newComputePipelineStateWithFunction:[ofLib newFunctionWithName:@"ffx_of_compute_v5"] error:&err];
        id<MTLComputePipelineState> pFilter  = [dev newComputePipelineStateWithFunction:[ofLib newFunctionWithName:@"ffx_of_filter_v5"] error:&err];
        id<MTLComputePipelineState> pScale   = [dev newComputePipelineStateWithFunction:[ofLib newFunctionWithName:@"ffx_of_scale_v5"] error:&err];
        id<MTLComputePipelineState> pExport  = [dev newComputePipelineStateWithFunction:[ofLib newFunctionWithName:@"ffx_of_export_rg16f"] error:&err];
        id<MTLComputePipelineState> pPrepFX  = [dev newComputePipelineStateWithFunction:[helperLib newFunctionWithName:@"bgra_to_rgba16f_and_depth"] error:&err];
        id<MTLComputePipelineState> pUpMV    = [dev newComputePipelineStateWithFunction:[helperLib newFunctionWithName:@"upsample_mv_bilinear"] error:&err];

        id<MTLTexture> srcA = makeTex(dev, MTLPixelFormatBGRA8Unorm, ROI_W, ROI_H, MTLTextureUsageShaderRead, MTLStorageModeShared);
        id<MTLTexture> srcB = makeTex(dev, MTLPixelFormatBGRA8Unorm, ROI_W, ROI_H, MTLTextureUsageShaderRead, MTLStorageModeShared);
        [srcA replaceRegion:MTLRegionMake2D(0, 0, ROI_W, ROI_H) mipmapLevel:0 withBytes:rawA bytesPerRow:ROI_W * 4];
        [srcB replaceRegion:MTLRegionMake2D(0, 0, ROI_W, ROI_H) mipmapLevel:0 withBytes:rawB bytesPerRow:ROI_W * 4];

        id<MTLTexture> colA = makeTex(dev, MTLPixelFormatRGBA16Float, ROI_W, ROI_H, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModePrivate);
        id<MTLTexture> colB = makeTex(dev, MTLPixelFormatRGBA16Float, ROI_W, ROI_H, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModePrivate);
        id<MTLTexture> dep  = makeTex(dev, MTLPixelFormatR32Float,    ROI_W, ROI_H, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModePrivate);

        id<MTLTexture> lumaA[NUM_LEVELS], lumaB[NUM_LEVELS], ofPing[NUM_LEVELS], ofPong[NUM_LEVELS];
        int lw = ROI_W, lh = ROI_H;
        for (int lvl = 0; lvl < NUM_LEVELS; lvl++) {
            MTLTextureUsage lu = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            lumaA[lvl]  = makeTex(dev, MTLPixelFormatR8Uint,   lw, lh, lu, MTLStorageModePrivate);
            lumaB[lvl]  = makeTex(dev, MTLPixelFormatR8Uint,   lw, lh, lu, MTLStorageModePrivate);
            ofPing[lvl] = makeTex(dev, MTLPixelFormatRG16Sint, (lw + 7) / 8, (lh + 7) / 8, lu, MTLStorageModePrivate);
            ofPong[lvl] = makeTex(dev, MTLPixelFormatRG16Sint, (lw + 7) / 8, (lh + 7) / 8, lu, MTLStorageModePrivate);
            lw = (lw + 1) / 2; lh = (lh + 1) / 2;
        }
        id<MTLTexture> mv64  = makeTex(dev, MTLPixelFormatRG16Float, ROI_W / 8, ROI_H / 8, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModePrivate);
        id<MTLTexture> mv512 = makeTex(dev, MTLPixelFormatRG16Float, ROI_W, ROI_H, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModeShared);

        // Build luma pyramids + RGBA16F/depth + Optical Flow (B -> A)
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];

        [enc setComputePipelineState:pPrepFX];
        [enc setTexture:srcA atIndex:0]; [enc setTexture:colA atIndex:1]; [enc setTexture:dep atIndex:2];
        [enc dispatchThreadgroups:MTLSizeMake(ROI_W / 8, ROI_H / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [enc setTexture:srcB atIndex:0]; [enc setTexture:colB atIndex:1]; [enc setTexture:dep atIndex:2];
        [enc dispatchThreadgroups:MTLSizeMake(ROI_W / 8, ROI_H / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

        // Pyramids for A and B
        [enc setComputePipelineState:pPrepare];
        [enc setTexture:srcA atIndex:0]; [enc setTexture:lumaA[0] atIndex:1];
        [enc dispatchThreadgroups:MTLSizeMake((ROI_W + 15) / 16, (ROI_H + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [enc setTexture:srcB atIndex:0]; [enc setTexture:lumaB[0] atIndex:1];
        [enc dispatchThreadgroups:MTLSizeMake((ROI_W + 15) / 16, (ROI_H + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

        [enc setComputePipelineState:pDown];
        for (int lvl = 0; lvl < NUM_LEVELS - 1; lvl++) {
            NSUInteger dw = lumaA[lvl + 1].width, dh = lumaA[lvl + 1].height;
            [enc setTexture:lumaA[lvl] atIndex:0]; [enc setTexture:lumaA[lvl + 1] atIndex:1];
            [enc dispatchThreadgroups:MTLSizeMake((dw + 7) / 8, (dh + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [enc setTexture:lumaB[lvl] atIndex:0]; [enc setTexture:lumaB[lvl + 1] atIndex:1];
            [enc dispatchThreadgroups:MTLSizeMake((dw + 7) / 8, (dh + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        }

        // Coarse-to-fine OF (firstLuma = lumaB, secondLuma = lumaA -> MVs B -> A)
        for (int lvl = NUM_LEVELS - 1; lvl >= 0; lvl--) {
            FfxOpticalFlowParams params = {(uint32_t)lvl, (uint32_t)NUM_LEVELS, 0u, 0u};
            [enc setComputePipelineState:pCompute];
            [enc setTexture:lumaB[lvl] atIndex:0];
            [enc setTexture:lumaA[lvl] atIndex:1];
            [enc setTexture:ofPing[lvl] atIndex:2];
            [enc setTexture:ofPing[lvl] atIndex:3];
            [enc setBytes:&params length:sizeof(params) atIndex:0];
            [enc dispatchThreadgroups:MTLSizeMake((lumaB[lvl].width + 15) / 16, (lumaB[lvl].height + 15) / 16, 1)
                threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];

            [enc setComputePipelineState:pFilter];
            [enc setTexture:ofPing[lvl] atIndex:0];
            [enc setTexture:ofPong[lvl] atIndex:1];
            [enc dispatchThreadgroups:MTLSizeMake((ofPong[lvl].width + 7) / 8, (ofPong[lvl].height + 7) / 8, 1)
                threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

            if (lvl > 0) {
                [enc setComputePipelineState:pScale];
                [enc setTexture:lumaB[lvl] atIndex:0];
                [enc setTexture:lumaA[lvl] atIndex:1];
                [enc setTexture:ofPong[lvl] atIndex:2];
                [enc setTexture:ofPing[lvl - 1] atIndex:3];
                [enc setBytes:&params length:sizeof(params) atIndex:0];
                [enc dispatchThreadgroups:MTLSizeMake((ofPing[lvl - 1].width + 3) / 4, (ofPing[lvl - 1].height + 3) / 4, 1)
                    threadsPerThreadgroup:MTLSizeMake(4, 4, 4)];
            }
        }

        [enc setComputePipelineState:pExport];
        [enc setTexture:ofPong[0] atIndex:0]; [enc setTexture:mv64 atIndex:1];
        [enc dispatchThreadgroups:MTLSizeMake((mv64.width + 7) / 8, (mv64.height + 7) / 8, 1)
            threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

        [enc setComputePipelineState:pUpMV];
        [enc setTexture:mv64 atIndex:0]; [enc setTexture:mv512 atIndex:1];
        [enc dispatchThreadgroups:MTLSizeMake(ROI_W / 8, ROI_H / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

        [enc endEncoding];
        if (!waitCB(cb, "of_v5")) return 1;

        scoreMotionField512(mv512);
        runMetalFXStep2(dev, q, "ffx_of_v5_upsampled_512_step2", colA, colB, dep, mv512, imgA, imgB, blendAB);
        runMetalFXStep2(dev, q, "ffx_of_v5_native_64_step2", colA, colB, dep, mv64, imgA, imgB, blendAB);

        free(rawA); free(rawB); free(rawM);
        free(imgA); free(imgB); free(imgM); free(blendAB);
    }
    return 0;
}
