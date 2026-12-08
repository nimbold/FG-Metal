// SPDX-License-Identifier: Apache-2.0
// Standalone benchmark & accuracy harness for ffx_opticalflow_v5.metal + MTLFXFrameInterpolator.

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

static uint8_t eval_bg_luma(int x, int y) {
    double fx = (double)x;
    double fy = (double)y;
    double v = 128.0
             + 42.0 * sin(fx * 0.047 + fy * 0.031)
             + 30.0 * cos(fx * 0.13 - fy * 0.09)
             + 24.0 * sin((fx + fy) * 0.27);
    int gx = ((x % 37) + 37) % 37;
    int gy = ((y % 43) + 43) % 43;
    if (gx < 10 && gy < 10) {
        v += 45.0;
    } else if (gx >= 20 && gx < 28 && gy >= 18 && gy < 28) {
        v -= 45.0;
    }
    if ((((x * 3 + y * 5) % 29) + 29) % 29 < 6) {
        v += 22.0;
    }
    if (v < 16.0) v = 16.0;
    if (v > 235.0) v = 235.0;
    return (uint8_t)lrint(v);
}

static uint8_t eval_fg_luma(int x, int y) {
    double fx = (double)x;
    double fy = (double)y;
    double v = 135.0
             + 50.0 * cos(fx * 0.19 - fy * 0.11)
             + 35.0 * sin(fx * 0.31 + fy * 0.23);
    int gx = ((x % 19) + 19) % 19;
    int gy = ((y % 23) + 23) % 23;
    if (gx < 7 && gy < 7) v += 50.0;
    if (v < 16.0) v = 16.0;
    if (v > 235.0) v = 235.0;
    return (uint8_t)lrint(v);
}

static void upload_scene_bgra(id<MTLTexture> tex, int shift_x, int shift_y,
                              BOOL has_fg, int fg_x0, int fg_y0, int fg_w, int fg_h,
                              int fg_shift_x, int fg_shift_y) {
    int w = (int)tex.width;
    int h = (int)tex.height;
    uint8_t *buf = (uint8_t *)malloc((size_t)w * (size_t)h * 4);
    for (int y = 0; y < h; y++) {
        uint8_t *row = buf + (size_t)y * (size_t)w * 4;
        for (int x = 0; x < w; x++) {
            uint8_t luma;
            if (has_fg &&
                x >= fg_x0 + fg_shift_x && x < fg_x0 + fg_shift_x + fg_w &&
                y >= fg_y0 + fg_shift_y && y < fg_y0 + fg_shift_y + fg_h) {
                luma = eval_fg_luma(x - fg_shift_x, y - fg_shift_y);
            } else {
                luma = eval_bg_luma(x - shift_x, y - shift_y);
            }
            row[x * 4 + 0] = luma; // B
            row[x * 4 + 1] = luma; // G
            row[x * 4 + 2] = luma; // R
            row[x * 4 + 3] = 255;  // A
        }
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger)w, (NSUInteger)h)
           mipmapLevel:0
             withBytes:buf
           bytesPerRow:(NSUInteger)w * 4];
    free(buf);
}

static id<MTLTexture> make_tex(id<MTLDevice> dev, MTLPixelFormat fmt, int w, int h,
                               MTLTextureUsage usage, MTLStorageMode storage) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                    width:(NSUInteger)w
                                                                                   height:(NSUInteger)h
                                                                                mipmapped:NO];
    desc.usage = usage;
    desc.storageMode = storage;
    return [dev newTextureWithDescriptor:desc];
}

typedef struct {
    id<MTLComputePipelineState> prepareLuma;
    id<MTLComputePipelineState> downsample2x;
    id<MTLComputePipelineState> computeV5;
    id<MTLComputePipelineState> filterV5;
    id<MTLComputePipelineState> scaleV5;
    id<MTLComputePipelineState> exportRG16F;

    id<MTLTexture> lumaA[5];
    id<MTLTexture> lumaB[5];
    id<MTLTexture> ofPing[5];
    id<MTLTexture> ofPong[5];
    id<MTLTexture> mvRG16F;
} FfxOFContext;

static void encode_prepare_pyramid(id<MTLCommandBuffer> cb, FfxOFContext *ctx,
                                   id<MTLTexture> bgraTex, id<MTLTexture> __strong lumaLevels[5]) {
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];

    [enc setComputePipelineState:ctx->prepareLuma];
    [enc setTexture:bgraTex atIndex:0];
    [enc setTexture:lumaLevels[0] atIndex:1];
    NSUInteger w0 = lumaLevels[0].width;
    NSUInteger h0 = lumaLevels[0].height;
    // 2x2 pixels per thread, 8x8 threadgroup -> 16x16 pixels per group
    [enc dispatchThreadgroups:MTLSizeMake((w0 + 15) / 16, (h0 + 15) / 16, 1)
        threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

    [enc setComputePipelineState:ctx->downsample2x];
    for (int lvl = 0; lvl < 4; lvl++) {
        [enc setTexture:lumaLevels[lvl] atIndex:0];
        [enc setTexture:lumaLevels[lvl + 1] atIndex:1];
        NSUInteger dw = lumaLevels[lvl + 1].width;
        NSUInteger dh = lumaLevels[lvl + 1].height;
        [enc dispatchThreadgroups:MTLSizeMake((dw + 7) / 8, (dh + 7) / 8, 1)
            threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    }

    [enc endEncoding];
}

static void encode_optical_flow(id<MTLCommandBuffer> cb, FfxOFContext *ctx,
                                id<MTLTexture> __strong firstLuma[5], id<MTLTexture> __strong secondLuma[5]) {
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];

    for (int lvl = 4; lvl >= 0; lvl--) {
        FfxOpticalFlowParams params = {(uint32_t)lvl, 5u, 0u, 0u};

        // Compute at level `lvl`
        [enc setComputePipelineState:ctx->computeV5];
        [enc setTexture:firstLuma[lvl] atIndex:0];
        [enc setTexture:secondLuma[lvl] atIndex:1];
        [enc setTexture:ctx->ofPing[lvl] atIndex:2];
        [enc setTexture:ctx->ofPing[lvl] atIndex:3];
        [enc setBytes:&params length:sizeof(params) atIndex:0];
        NSUInteger lw = firstLuma[lvl].width;
        NSUInteger lh = firstLuma[lvl].height;
        // Each threadgroup covers 16x16 pixels (2x2 of 8x8 blocks)
        [enc dispatchThreadgroups:MTLSizeMake((lw + 15) / 16, (lh + 15) / 16, 1)
            threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];

        // Filter at level `lvl`: ping -> pong
        [enc setComputePipelineState:ctx->filterV5];
        [enc setTexture:ctx->ofPing[lvl] atIndex:0];
        [enc setTexture:ctx->ofPong[lvl] atIndex:1];
        NSUInteger ofW = ctx->ofPong[lvl].width;
        NSUInteger ofH = ctx->ofPong[lvl].height;
        [enc dispatchThreadgroups:MTLSizeMake((ofW + 7) / 8, (ofH + 7) / 8, 1)
            threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

        // Scale coarse level `lvl` -> fine level `lvl - 1`
        if (lvl > 0) {
            [enc setComputePipelineState:ctx->scaleV5];
            [enc setTexture:firstLuma[lvl] atIndex:0];
            [enc setTexture:secondLuma[lvl] atIndex:1];
            [enc setTexture:ctx->ofPong[lvl] atIndex:2];
            [enc setTexture:ctx->ofPing[lvl - 1] atIndex:3];
            [enc setBytes:&params length:sizeof(params) atIndex:0];
            NSUInteger fineW = ctx->ofPing[lvl - 1].width;
            NSUInteger fineH = ctx->ofPing[lvl - 1].height;
            [enc dispatchThreadgroups:MTLSizeMake((fineW + 3) / 4, (fineH + 3) / 4, 1)
                threadsPerThreadgroup:MTLSizeMake(4, 4, 4)];
        }
    }

    // Export L0 ofPong (RG16Sint) -> mvRG16F (RG16Float)
    [enc setComputePipelineState:ctx->exportRG16F];
    [enc setTexture:ctx->ofPong[0] atIndex:0];
    [enc setTexture:ctx->mvRG16F atIndex:1];
    NSUInteger mvW = ctx->mvRG16F.width;
    NSUInteger mvH = ctx->mvRG16F.height;
    [enc dispatchThreadgroups:MTLSizeMake((mvW + 7) / 8, (mvH + 7) / 8, 1)
        threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

    [enc endEncoding];
}

static void score_mv_texture(id<MTLTexture> mvTex, int blockSize, const char *caseName,
                             float trueDx, float trueDy,
                             BOOL hasFg, int fgX0, int fgY0, int fgW, int fgH,
                             float fgTrueDx, float fgTrueDy) {
    int mvW = (int)mvTex.width;
    int mvH = (int)mvTex.height;
    __fp16 *buf = (__fp16 *)malloc((size_t)mvW * (size_t)mvH * 2 * sizeof(__fp16));
    [mvTex getBytes:buf bytesPerRow:(NSUInteger)mvW * 4 fromRegion:MTLRegionMake2D(0, 0, (NSUInteger)mvW, (NSUInteger)mvH) mipmapLevel:0];

    // Backward motion vectors: cur -> ref = (-trueDx, -trueDy)
    float expBgX = -trueDx, expBgY = -trueDy;
    float expFgX = -fgTrueDx, expFgY = -fgTrueDy;

    int marginBlocks = 4;
    double sumEpe = 0.0, sumVx = 0.0, sumVy = 0.0;
    int count = 0;
    double fgEpe = 0.0, fgSumVx = 0.0, fgSumVy = 0.0;
    int fgCount = 0;

    double *sx = (double *)malloc((size_t)mvW * (size_t)mvH * sizeof(double));
    double *sy = (double *)malloc((size_t)mvW * (size_t)mvH * sizeof(double));

    for (int by = marginBlocks; by + marginBlocks < mvH; by++) {
        int py = by * blockSize + blockSize / 2;
        for (int bx = marginBlocks; bx + marginBlocks < mvW; bx++) {
            int px = bx * blockSize + blockSize / 2;
            float vx = (float)buf[(by * mvW + bx) * 2 + 0];
            float vy = (float)buf[(by * mvW + bx) * 2 + 1];

            if (hasFg &&
                px >= fgX0 + 16 && px < fgX0 + fgW - 16 &&
                py >= fgY0 + 16 && py < fgY0 + fgH - 16) {
                fgEpe += hypotf(vx - expFgX, vy - expFgY);
                fgSumVx += vx;
                fgSumVy += vy;
                fgCount++;
            } else if (!hasFg ||
                       px < fgX0 - 32 || px > fgX0 + fgW + 32 ||
                       py < fgY0 - 32 || py > fgY0 + fgH + 32) {
                sumEpe += hypotf(vx - expBgX, vy - expBgY);
                sumVx += vx;
                sumVy += vy;
                sx[count] = vx;
                sy[count] = vy;
                count++;
            }
        }
    }

    qsort(sx, (size_t)count, sizeof(double), cmp_double);
    qsort(sy, (size_t)count, sizeof(double), cmp_double);
    double medVx = count > 0 ? sx[count / 2] : 0.0;
    double medVy = count > 0 ? sy[count / 2] : 0.0;

    if (!hasFg) {
        printf("  Case %-24s exp=(%+.1f,%+.1f) | mean=(%+.3f,%+.3f) med=(%+.3f,%+.3f) | EPE=%.4f px\n",
               caseName, expBgX, expBgY,
               count > 0 ? sumVx / count : 0.0, count > 0 ? sumVy / count : 0.0,
               medVx, medVy, count > 0 ? sumEpe / count : -1.0);
    } else {
        printf("  Case %-24s BG exp=(%+.1f,%+.1f) mean=(%+.3f,%+.3f) EPE=%.4f | FG exp=(%+.1f,%+.1f) mean=(%+.3f,%+.3f) EPE=%.4f\n",
               caseName,
               expBgX, expBgY, count > 0 ? sumVx / count : 0.0, count > 0 ? sumVy / count : 0.0, count > 0 ? sumEpe / count : -1.0,
               expFgX, expFgY, fgCount > 0 ? fgSumVx / fgCount : 0.0, fgCount > 0 ? fgSumVy / fgCount : 0.0, fgCount > 0 ? fgEpe / fgCount : -1.0);
    }

    free(sx);
    free(sy);
    free(buf);
}

int main(int argc, const char *argv[]) {
    (void)argc; (void)argv;
    @autoreleasepool {
#if defined(__x86_64__)
        const char *arch = "x86_64";
#elif defined(__arm64__)
        const char *arch = "arm64";
#else
        const char *arch = "unknown";
#endif
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        NSString *osVer = [[NSProcessInfo processInfo] operatingSystemVersionString];
        printf("=== FidelityFX ffx_opticalflow v5 Metal Probe ===\n");
        printf("ARCH=%s\n", arch);
        printf("OS=%s\n", osVer.UTF8String);
        printf("MTLDevice=%s\n", dev ? dev.name.UTF8String : "NULL");

        NSString *exeDir = [[NSString stringWithUTF8String:argv[0]] stringByDeletingLastPathComponent];
        NSString *metalPath = [exeDir stringByAppendingPathComponent:@"ffx_opticalflow_v5.metal"];
        NSError *err = nil;
        NSString *src = [NSString stringWithContentsOfFile:metalPath encoding:NSUTF8StringEncoding error:&err];
        if (!src) {
            metalPath = @"/Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/ffx-opticalflow-metal/ffx_opticalflow_v5.metal";
            src = [NSString stringWithContentsOfFile:metalPath encoding:NSUTF8StringEncoding error:&err];
        }
        if (!src) {
            fprintf(stderr, "Failed to read Metal shader: %s\n", err.localizedDescription.UTF8String);
            return 1;
        }

        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
        if (!lib) {
            fprintf(stderr, "Metal compile failed: %s\n", err.localizedDescription.UTF8String);
            return 1;
        }

        FfxOFContext ctx = {0};
        const char *fnNames[6] = {
            "ffx_of_prepare_luma", "ffx_of_downsample_luma_2x",
            "ffx_of_compute_v5", "ffx_of_filter_v5",
            "ffx_of_scale_v5", "ffx_of_export_rg16f"
        };
        id<MTLComputePipelineState> __strong *psos[6] = {
            &ctx.prepareLuma, &ctx.downsample2x,
            &ctx.computeV5, &ctx.filterV5,
            &ctx.scaleV5, &ctx.exportRG16F
        };
        for (int i = 0; i < 6; i++) {
            id<MTLFunction> fn = [lib newFunctionWithName:[NSString stringWithUTF8String:fnNames[i]]];
            *psos[i] = [dev newComputePipelineStateWithFunction:fn error:&err];
            if (!*psos[i]) {
                fprintf(stderr, "PSO %s failed: %s\n", fnNames[i], err.localizedDescription.UTF8String);
                return 1;
            }
        }

        const int W = 1472, H = 960;
        id<MTLTexture> texPrev = make_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead, MTLStorageModeShared);
        id<MTLTexture> texCurr = make_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead, MTLStorageModeShared);

        int lw = W, lh = H;
        for (int lvl = 0; lvl < 5; lvl++) {
            MTLTextureUsage lu = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            ctx.lumaA[lvl] = make_tex(dev, MTLPixelFormatR8Uint, lw, lh, lu, MTLStorageModePrivate);
            ctx.lumaB[lvl] = make_tex(dev, MTLPixelFormatR8Uint, lw, lh, lu, MTLStorageModePrivate);
            int ofw = (lw + 7) / 8;
            int ofh = (lh + 7) / 8;
            ctx.ofPing[lvl] = make_tex(dev, MTLPixelFormatRG16Sint, ofw, ofh, lu, MTLStorageModePrivate);
            ctx.ofPong[lvl] = make_tex(dev, MTLPixelFormatRG16Sint, ofw, ofh, lu, MTLStorageModePrivate);
            lw = (lw + 1) / 2;
            lh = (lh + 1) / 2;
        }
        int mvW = (W + 7) / 8;
        int mvH = (H + 7) / 8;
        ctx.mvRG16F = make_tex(dev, MTLPixelFormatRG16Float, mvW, mvH,
                               MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                               MTLStorageModeShared);

        id<MTLCommandQueue> q = [dev newCommandQueue];

        // Gate 1: Accuracy
        printf("\n--- Gate 1: Ground-Truth Accuracy (%dx%d -> %dx%d MV, 8x8 blocks) ---\n", W, H, mvW, mvH);
        struct TestCase {
            const char *name;
            int dx, dy;
            BOOL hasFg;
            int fgDx, fgDy;
        } cases[6] = {
            {"static_0px", 0, 0, NO, 0, 0},
            {"slow_pan_2px", 2, 0, NO, 0, 0},
            {"slow_pan_3px_diag", 3, -2, NO, 0, 0},
            {"fast_pan_24px", 24, -8, NO, 0, 0},
            {"fast_pan_64px", 64, -16, NO, 0, 0},
            {"fast_fg_20px_static_bg", 0, 0, YES, 20, 0}
        };

        for (int c = 0; c < 6; c++) {
            upload_scene_bgra(texPrev, 0, 0, cases[c].hasFg, 608, 352, 256, 256, 0, 0);
            upload_scene_bgra(texCurr, cases[c].dx, cases[c].dy, cases[c].hasFg, 608, 352, 256, 256, cases[c].fgDx, cases[c].fgDy);

            id<MTLCommandBuffer> cb = [q commandBuffer];
            encode_prepare_pyramid(cb, &ctx, texPrev, ctx.lumaA);
            encode_prepare_pyramid(cb, &ctx, texCurr, ctx.lumaB);
            encode_optical_flow(cb, &ctx, ctx.lumaB, ctx.lumaA);
            [cb commit];
            [cb waitUntilCompleted];

            score_mv_texture(ctx.mvRG16F, 8, cases[c].name,
                             (float)cases[c].dx, (float)cases[c].dy,
                             cases[c].hasFg, 608, 352, 256, 256,
                             (float)cases[c].fgDx, (float)cases[c].fgDy);
        }

        // Gate 2: GPU Latency Benchmark
        printf("\n--- Gate 2: GPU Latency Benchmark (%dx%d, 100 iters) ---\n", W, H);
        const int warmup = 10;
        const int iters = 100;
        double pyrTimes[100], ofTimes[100], totTimes[100];

        // Prime prev pyramid once (steady state only builds 1 new frame pyramid per source frame)
        {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            encode_prepare_pyramid(cb, &ctx, texPrev, ctx.lumaA);
            [cb commit];
            [cb waitUntilCompleted];
        }

        for (int i = 0; i < warmup + iters; i++) {
            id<MTLCommandBuffer> cb1 = [q commandBuffer];
            encode_prepare_pyramid(cb1, &ctx, texCurr, ctx.lumaB);
            [cb1 commit];

            id<MTLCommandBuffer> cb2 = [q commandBuffer];
            encode_optical_flow(cb2, &ctx, ctx.lumaB, ctx.lumaA);
            [cb2 commit];

            [cb1 waitUntilCompleted];
            [cb2 waitUntilCompleted];

            if (i >= warmup) {
                double pMs = (cb1.GPUEndTime - cb1.GPUStartTime) * 1000.0;
                double oMs = (cb2.GPUEndTime - cb2.GPUStartTime) * 1000.0;
                pyrTimes[i - warmup] = pMs;
                ofTimes[i - warmup] = oMs;
                totTimes[i - warmup] = pMs + oMs;
            }
        }
        qsort(pyrTimes, iters, sizeof(double), cmp_double);
        qsort(ofTimes, iters, sizeof(double), cmp_double);
        qsort(totTimes, iters, sizeof(double), cmp_double);
        printf("  1-frame Luma Pyramid: p50=%.4f ms, p95=%.4f ms, max=%.4f ms\n",
               percentile_sorted(pyrTimes, iters, 0.50),
               percentile_sorted(pyrTimes, iters, 0.95),
               pyrTimes[iters - 1]);
        printf("  Coarse-to-Fine OF v5: p50=%.4f ms, p95=%.4f ms, max=%.4f ms\n",
               percentile_sorted(ofTimes, iters, 0.50),
               percentile_sorted(ofTimes, iters, 0.95),
               ofTimes[iters - 1]);
        printf("  Total OF GPU Cost   : p50=%.4f ms, p95=%.4f ms, max=%.4f ms\n",
               percentile_sorted(totTimes, iters, 0.50),
               percentile_sorted(totTimes, iters, 0.95),
               totTimes[iters - 1]);

        // Gate 3: MTLFXFrameInterpolator Integration Smoke
        printf("\n--- Gate 3: MTLFXFrameInterpolator Integration (%dx%d) ---\n", W, H);
        if (![MTLFXFrameInterpolatorDescriptor supportsDevice:dev]) {
            printf("  MTLFXFrameInterpolatorDescriptor supportsDevice: NO\n");
            return 0;
        }
        MTLFXFrameInterpolatorDescriptor *fiDesc = [[MTLFXFrameInterpolatorDescriptor alloc] init];
        fiDesc.colorTextureFormat = MTLPixelFormatBGRA8Unorm;
        fiDesc.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
        fiDesc.depthTextureFormat = MTLPixelFormatR32Float;
        fiDesc.motionTextureFormat = MTLPixelFormatRG16Float;
        fiDesc.inputWidth = (NSUInteger)W;
        fiDesc.inputHeight = (NSUInteger)H;
        fiDesc.outputWidth = (NSUInteger)W;
        fiDesc.outputHeight = (NSUInteger)H;

        id<MTLFXFrameInterpolator> interp = [fiDesc newFrameInterpolatorWithDevice:dev];
        if (!interp) {
            printf("  newFrameInterpolatorWithDevice: FAILED\n");
            return 1;
        }

        id<MTLTexture> fiPrev = make_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, interp.colorTextureUsage | MTLTextureUsageShaderRead, MTLStorageModeShared);
        id<MTLTexture> fiCurr = make_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, interp.colorTextureUsage | MTLTextureUsageShaderRead, MTLStorageModeShared);
        id<MTLTexture> fiDepth = make_tex(dev, MTLPixelFormatR32Float, W, H, interp.depthTextureUsage | MTLTextureUsageShaderRead, MTLStorageModeShared);
        id<MTLTexture> fiOut = make_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, interp.outputTextureUsage | MTLTextureUsageShaderRead, MTLStorageModeShared);

        upload_scene_bgra(fiPrev, 0, 0, NO, 0, 0, 0, 0, 0, 0);
        upload_scene_bgra(fiCurr, 4, 0, NO, 0, 0, 0, 0, 0, 0);
        {
            float *dBuf = (float *)malloc((size_t)W * (size_t)H * sizeof(float));
            for (size_t k = 0; k < (size_t)W * (size_t)H; k++) dBuf[k] = 1.0f;
            [fiDepth replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger)W, (NSUInteger)H)
                       mipmapLevel:0
                         withBytes:dBuf
                       bytesPerRow:(NSUInteger)W * sizeof(float)];
            free(dBuf);
        }

        const int fiWarmup = 5;
        const int fiIters = 30;
        double fiTot[30];
        for (int i = 0; i < fiWarmup + fiIters; i++) {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            encode_prepare_pyramid(cb, &ctx, fiCurr, ctx.lumaB);
            encode_optical_flow(cb, &ctx, ctx.lumaB, ctx.lumaA);

            interp.prevColorTexture = fiPrev;
            interp.colorTexture = fiCurr;
            interp.depthTexture = fiDepth;
            interp.motionTexture = ctx.mvRG16F;
            interp.outputTexture = fiOut;
            interp.deltaTime = 1.0f / 30.0f;
            interp.nearPlane = 0.1f;
            interp.farPlane = 100.0f;
            interp.fieldOfView = 60.0f;
            interp.aspectRatio = (float)W / (float)H;
            interp.motionVectorScaleX = 1.0f;
            interp.motionVectorScaleY = 1.0f;
            interp.depthReversed = NO;
            interp.shouldResetHistory = (i == 0);
            [interp encodeToCommandBuffer:cb];

            [cb commit];
            [cb waitUntilCompleted];
            if (i >= fiWarmup) {
                fiTot[i - fiWarmup] = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
            }
        }
        qsort(fiTot, fiIters, sizeof(double), cmp_double);

        // Verify output texture is non-zero / valid
        uint8_t sampleOut[4] = {0, 0, 0, 0};
        [fiOut getBytes:sampleOut bytesPerRow:(NSUInteger)W * 4 fromRegion:MTLRegionMake2D(W / 2, H / 2, 1, 1) mipmapLevel:0];
        printf("  Combined (OF v5 + MTLFXFrameInterpolator) GPU: p50=%.4f ms, p95=%.4f ms, max=%.4f ms | center BGRA=(%u,%u,%u,%u)\n",
               percentile_sorted(fiTot, fiIters, 0.50),
               percentile_sorted(fiTot, fiIters, 0.95),
               fiTot[fiIters - 1],
               sampleOut[0], sampleOut[1], sampleOut[2], sampleOut[3]);
    }
    return 0;
}
