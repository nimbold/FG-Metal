// SPDX-License-Identifier: Apache-2.0
// Standalone VTMotionEstimationSession feasibility, accuracy, and performance probe.
// Uses only public Apple VideoToolbox, CoreVideo, Metal, and MetalFX APIs.

#import <CoreFoundation/CoreFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <VideoToolbox/VideoToolbox.h>
#import <VideoToolbox/VTMotionEstimationSession.h>
#import <VideoToolbox/VTMotionEstimationSessionProperties.h>
#import <mach/mach_time.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static double now_ms(void) {
    static mach_timebase_info_data_t tb = {0, 0};
    if (tb.denom == 0) {
        mach_timebase_info(&tb);
    }
    uint64_t t = mach_absolute_time();
    return ((double)t * (double)tb.numer / (double)tb.denom) / 1e6;
}

static void fourcc_to_str(OSType fmt, char out[5]) {
    out[0] = (char)((fmt >> 24) & 0xFF);
    out[1] = (char)((fmt >> 16) & 0xFF);
    out[2] = (char)((fmt >> 8) & 0xFF);
    out[3] = (char)(fmt & 0xFF);
    out[4] = '\0';
}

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

// Rich deterministic synthetic texture (multi-frequency + grid + sharp edges)
// evaluated at floating/integer coordinates (x, y) so shifted frames have exact ground truth.
static uint8_t eval_bg_luma(int x, int y) {
    // Wrap periodically or clamp cleanly so texture extends everywhere
    double fx = (double)x;
    double fy = (double)y;
    double v = 128.0
             + 42.0 * sin(fx * 0.047 + fy * 0.031)
             + 30.0 * cos(fx * 0.13 - fy * 0.09)
             + 24.0 * sin((fx + fy) * 0.27);
    // Sharp checkerboard / edge landmarks every 37x43 pixels
    int gx = ((x % 37) + 37) % 37;
    int gy = ((y % 43) + 43) % 43;
    if (gx < 10 && gy < 10) {
        v += 45.0;
    } else if (gx >= 20 && gx < 28 && gy >= 18 && gy < 28) {
        v -= 45.0;
    }
    // Fine diagonal ridges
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

static CVPixelBufferRef create_luma_buffer(int width, int height, CFDictionaryRef sessionAttrs) {
    NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
    if (sessionAttrs) {
        [attrs addEntriesFromDictionary:(__bridge NSDictionary *)sessionAttrs];
    }
    if (!attrs[(id)kCVPixelBufferIOSurfacePropertiesKey]) {
        attrs[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    }
    if (!attrs[(id)kCVPixelBufferMetalCompatibilityKey]) {
        attrs[(id)kCVPixelBufferMetalCompatibilityKey] = @YES;
    }
    OSType fmt = kCVPixelFormatType_OneComponent8;
    id fmtObj = attrs[(id)kCVPixelBufferPixelFormatTypeKey];
    if ([fmtObj isKindOfClass:[NSNumber class]]) {
        fmt = (OSType)[fmtObj unsignedIntValue];
    } else if ([fmtObj isKindOfClass:[NSArray class]] && [fmtObj count] > 0) {
        fmt = (OSType)[[fmtObj firstObject] unsignedIntValue];
    }
    attrs[(id)kCVPixelBufferPixelFormatTypeKey] = @(fmt);

    CVPixelBufferRef pb = NULL;
    CVReturn rc = CVPixelBufferCreate(kCFAllocatorDefault, (size_t)width, (size_t)height,
                                      fmt, (__bridge CFDictionaryRef)attrs, &pb);
    if (rc != kCVReturnSuccess || !pb) {
        fprintf(stderr, "CVPixelBufferCreate failed: %d (fmt=0x%08x)\n", rc, (unsigned)fmt);
        return NULL;
    }
    return pb;
}

static void fill_scene_luma(CVPixelBufferRef pb, int shift_x, int shift_y,
                            BOOL has_fg, int fg_x0, int fg_y0, int fg_w, int fg_h,
                            int fg_shift_x, int fg_shift_y) {
    CVPixelBufferLockBaseAddress(pb, 0);
    int w = (int)CVPixelBufferGetWidth(pb);
    int h = (int)CVPixelBufferGetHeight(pb);
    uint8_t *base = NULL;
    size_t stride = 0;
    if (CVPixelBufferIsPlanar(pb)) {
        base = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
        stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
        size_t planes = CVPixelBufferGetPlaneCount(pb);
        if (planes > 1) {
            uint8_t *uv = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
            size_t uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
            size_t uv_h = CVPixelBufferGetHeightOfPlane(pb, 1);
            if (uv) {
                memset(uv, 128, uv_stride * uv_h);
            }
        }
    } else {
        base = (uint8_t *)CVPixelBufferGetBaseAddress(pb);
        stride = CVPixelBufferGetBytesPerRow(pb);
    }

    for (int y = 0; y < h; y++) {
        uint8_t *row = base + (size_t)y * stride;
        for (int x = 0; x < w; x++) {
            // Current frame at (x, y) samples scene at (x - shift_x, y - shift_y)
            // so a feature at (x0, y0) in reference appears at (x0 + shift_x, y0 + shift_y) in current.
            if (has_fg &&
                x >= fg_x0 + fg_shift_x && x < fg_x0 + fg_shift_x + fg_w &&
                y >= fg_y0 + fg_shift_y && y < fg_y0 + fg_shift_y + fg_h) {
                row[x] = eval_fg_luma(x - fg_shift_x, y - fg_shift_y);
            } else {
                row[x] = eval_bg_luma(x - shift_x, y - shift_y);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
}

static VTMotionEstimationSessionRef create_me_session(int width, int height, int mvSize, BOOL multiPass,
                                                     OSStatus *outStatus, double *outCreateMs) {
    NSDictionary *opts = @{
        (__bridge NSString *)kVTMotionEstimationSessionCreationOption_MotionVectorSize: @(mvSize),
        (__bridge NSString *)kVTMotionEstimationSessionCreationOption_UseMultiPassSearch: @(multiPass),
        (__bridge NSString *)kVTMotionEstimationSessionCreationOption_Label: @"fgmetal.vt_motion_probe"
    };
    VTMotionEstimationSessionRef session = NULL;
    double t0 = now_ms();
    OSStatus st = VTMotionEstimationSessionCreate(kCFAllocatorDefault,
                                                  (__bridge CFDictionaryRef)opts,
                                                  (uint32_t)width, (uint32_t)height,
                                                  &session);
    double dt = now_ms() - t0;
    if (outStatus) *outStatus = st;
    if (outCreateMs) *outCreateMs = dt;
    return session;
}

static void decode_mv_sample(OSType fmt, const uint8_t *row, int x, float *vx, float *vy) {
    char fcc[5];
    fourcc_to_str(fmt, fcc);
    if (fmt == kCVPixelFormatType_TwoComponent16Half || strcmp(fcc, "2C0h") == 0) {
        const __fp16 *p = (const __fp16 *)row;
        *vx = (float)p[x * 2 + 0];
        *vy = (float)p[x * 2 + 1];
    } else if (fmt == kCVPixelFormatType_TwoComponent32Float || strcmp(fcc, "2C0f") == 0) {
        const float *p = (const float *)row;
        *vx = p[x * 2 + 0];
        *vy = p[x * 2 + 1];
    } else if (strcmp(fcc, "2C16") == 0) {
        const int16_t *p = (const int16_t *)row;
        *vx = (float)p[x * 2 + 0];
        *vy = (float)p[x * 2 + 1];
    } else {
        // Fallback: interpret as __fp16 pair if 4 bytes/pixel
        const __fp16 *p = (const __fp16 *)row;
        *vx = (float)p[x * 2 + 0];
        *vy = (float)p[x * 2 + 1];
    }
}

static void inspect_and_score_mv(id<MTLDevice> device, CVPixelBufferRef mvPB, int blockSize,
                                 int imgW, int imgH, const char *caseName,
                                 float trueDx, float trueDy,
                                 BOOL hasFg, int fgX0, int fgY0, int fgW, int fgH,
                                 float fgTrueDx, float fgTrueDy,
                                 BOOL printHeader) {
    CVPixelBufferLockBaseAddress(mvPB, kCVPixelBufferLock_ReadOnly);
    size_t mvW = CVPixelBufferGetWidth(mvPB);
    size_t mvH = CVPixelBufferGetHeight(mvPB);
    OSType fmt = CVPixelBufferGetPixelFormatType(mvPB);
    size_t stride = CVPixelBufferGetBytesPerRow(mvPB);
    IOSurfaceRef ioSurf = CVPixelBufferGetIOSurface(mvPB);
    char fcc[5];
    fourcc_to_str(fmt, fcc);

    if (printHeader) {
        printf("  MV Buffer: %zux%zu, fmt='%s' (0x%08x), bytesPerRow=%zu, IOSurface=%s\n",
               mvW, mvH, fcc, (unsigned)fmt, stride, ioSurf ? "YES" : "NO");
        if (ioSurf && device) {
            MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float
                                                                                            width:mvW
                                                                                           height:mvH
                                                                                        mipmapped:NO];
            desc.usage = MTLTextureUsageShaderRead;
            id<MTLTexture> tex = [device newTextureWithDescriptor:desc iosurface:ioSurf plane:0];
            printf("  MTLTexture (RG16Float) zero-copy wrap: %s\n", tex ? "SUCCESS" : "FAILED");
        }
    }

    const uint8_t *base = (const uint8_t *)CVPixelBufferGetBaseAddress(mvPB);
    // Margin of 32 pixels from frame border to avoid boundary effects
    int marginBlocks = (32 + blockSize - 1) / blockSize;
    if (marginBlocks < 2) marginBlocks = 2;

    double sumEpeForward = 0.0;   // assuming MV = (dx, dy) ref->cur
    double sumEpeBackward = 0.0;  // assuming MV = (-dx, -dy) cur->ref
    double sumVx = 0.0, sumVy = 0.0;
    int count = 0;

    double fgEpeFwd = 0.0, fgEpeBwd = 0.0;
    double fgSumVx = 0.0, fgSumVy = 0.0;
    int fgCount = 0;

    float *valsX = (float *)malloc(mvW * mvH * sizeof(float));
    float *valsY = (float *)malloc(mvW * mvH * sizeof(float));

    for (size_t by = (size_t)marginBlocks; by + (size_t)marginBlocks < mvH; by++) {
        const uint8_t *row = base + by * stride;
        int py = (int)(by * (size_t)blockSize + (size_t)blockSize / 2);
        for (size_t bx = (size_t)marginBlocks; bx + (size_t)marginBlocks < mvW; bx++) {
            int px = (int)(bx * (size_t)blockSize + (size_t)blockSize / 2);
            float vx = 0.0f, vy = 0.0f;
            decode_mv_sample(fmt, row, (int)bx, &vx, &vy);

            if (hasFg &&
                px >= fgX0 + 16 && px < fgX0 + fgW - 16 &&
                py >= fgY0 + 16 && py < fgY0 + fgH - 16) {
                float ef = hypotf(vx - fgTrueDx, vy - fgTrueDy);
                float eb = hypotf(vx + fgTrueDx, vy + fgTrueDy);
                fgEpeFwd += ef;
                fgEpeBwd += eb;
                fgSumVx += vx;
                fgSumVy += vy;
                fgCount++;
            } else if (!hasFg ||
                       px < fgX0 - 32 || px > fgX0 + fgW + 32 ||
                       py < fgY0 - 32 || py > fgY0 + fgH + 32) {
                float ef = hypotf(vx - trueDx, vy - trueDy);
                float eb = hypotf(vx + trueDx, vy + trueDy);
                sumEpeForward += ef;
                sumEpeBackward += eb;
                sumVx += vx;
                sumVy += vy;
                valsX[count] = vx;
                valsY[count] = vy;
                count++;
            }
        }
    }

    // Compute simple median of interior background
    double medVx = 0.0, medVy = 0.0;
    if (count > 0) {
        double *sx = (double *)malloc((size_t)count * sizeof(double));
        double *sy = (double *)malloc((size_t)count * sizeof(double));
        for (int i = 0; i < count; i++) { sx[i] = valsX[i]; sy[i] = valsY[i]; }
        qsort(sx, (size_t)count, sizeof(double), cmp_double);
        qsort(sy, (size_t)count, sizeof(double), cmp_double);
        medVx = sx[count / 2];
        medVy = sy[count / 2];
        free(sx);
        free(sy);
    }
    free(valsX);
    free(valsY);

    double meanEpeFwd = count > 0 ? sumEpeForward / count : -1.0;
    double meanEpeBwd = count > 0 ? sumEpeBackward / count : -1.0;
    const char *dir = (meanEpeBwd < meanEpeFwd) ? "backward(cur->ref)" : "forward(ref->cur)";
    double bestEpe = fmin(meanEpeFwd, meanEpeBwd);

    if (!hasFg) {
        printf("  Case %-24s true=(%+.1f,%+.1f) | mean=(%+.3f,%+.3f) med=(%+.3f,%+.3f) | %s EPE=%.4f px\n",
               caseName, trueDx, trueDy,
               count > 0 ? sumVx / count : 0.0, count > 0 ? sumVy / count : 0.0,
               medVx, medVy, dir, bestEpe);
    } else {
        double fgBestEpe = fgCount > 0 ? fmin(fgEpeFwd / fgCount, fgEpeBwd / fgCount) : -1.0;
        printf("  Case %-24s BG true=(%+.1f,%+.1f) mean=(%+.3f,%+.3f) EPE=%.4f | FG true=(%+.1f,%+.1f) mean=(%+.3f,%+.3f) EPE=%.4f\n",
               caseName,
               trueDx, trueDy, count > 0 ? sumVx / count : 0.0, count > 0 ? sumVy / count : 0.0, bestEpe,
               fgTrueDx, fgTrueDy, fgCount > 0 ? fgSumVx / fgCount : 0.0, fgCount > 0 ? fgSumVy / fgCount : 0.0, fgBestEpe);
    }

    CVPixelBufferUnlockBaseAddress(mvPB, kCVPixelBufferLock_ReadOnly);
    (void)imgW;
    (void)imgH;
}

static void benchmark_gpu_luma_convert(id<MTLDevice> device, int width, int height, CVPixelBufferRef lumaPB) {
    if (!device || !lumaPB) return;
    IOSurfaceRef ioSurf = CVPixelBufferGetIOSurface(lumaPB);
    if (!ioSurf) {
        printf("  GPU Luma Convert: skipped (no IOSurface)\n");
        return;
    }

    NSString *src = @"#include <metal_stdlib>\n"
                     "using namespace metal;\n"
                     "kernel void bgra_to_luma(texture2d<half, access::read> inTex [[texture(0)]],\n"
                     "                         texture2d<half, access::write> outY [[texture(1)]],\n"
                     "                         uint2 gid [[thread_position_in_grid]]) {\n"
                     "  if (gid.x >= outY.get_width() || gid.y >= outY.get_height()) return;\n"
                     "  half3 c = inTex.read(gid).rgb;\n"
                     "  half y = dot(c, half3(0.2126h, 0.7152h, 0.0722h));\n"
                     "  outY.write(half4(y, 0.0h, 0.0h, 1.0h), gid);\n"
                     "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil error:&err];
    if (!lib) {
        printf("  GPU Luma Convert: shader compile failed: %s\n", err.localizedDescription.UTF8String);
        return;
    }
    id<MTLFunction> fn = [lib newFunctionWithName:@"bgra_to_luma"];
    id<MTLComputePipelineState> pso = [device newComputePipelineStateWithFunction:fn error:&err];
    if (!pso) {
        printf("  GPU Luma Convert: PSO failed: %s\n", err.localizedDescription.UTF8String);
        return;
    }

    MTLTextureDescriptor *inDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:(NSUInteger)width
                                                                                     height:(NSUInteger)height
                                                                                  mipmapped:NO];
    inDesc.usage = MTLTextureUsageShaderRead;
    inDesc.storageMode = MTLStorageModePrivate;
    id<MTLTexture> inTex = [device newTextureWithDescriptor:inDesc];

    size_t lumaW = CVPixelBufferIsPlanar(lumaPB) ? CVPixelBufferGetWidthOfPlane(lumaPB, 0) : CVPixelBufferGetWidth(lumaPB);
    size_t lumaH = CVPixelBufferIsPlanar(lumaPB) ? CVPixelBufferGetHeightOfPlane(lumaPB, 0) : CVPixelBufferGetHeight(lumaPB);
    MTLTextureDescriptor *outDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                       width:lumaW
                                                                                      height:lumaH
                                                                                   mipmapped:NO];
    outDesc.usage = MTLTextureUsageShaderWrite;
    id<MTLTexture> outTex = [device newTextureWithDescriptor:outDesc iosurface:ioSurf plane:0];
    if (!outTex) {
        printf("  GPU Luma Convert: failed to wrap luma IOSurface as R8Unorm\n");
        return;
    }

    id<MTLCommandQueue> q = [device newCommandQueue];
    MTLSize tg = MTLSizeMake(16, 16, 1);
    MTLSize grid = MTLSizeMake((lumaW + 15) / 16, (lumaH + 15) / 16, 1);

    const int warmup = 5;
    const int iters = 60;
    double times[60];

    for (int i = 0; i < warmup + iters; i++) {
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setComputePipelineState:pso];
        [enc setTexture:inTex atIndex:0];
        [enc setTexture:outTex atIndex:1];
        [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (i >= warmup) {
            times[i - warmup] = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
        }
    }
    qsort(times, iters, sizeof(double), cmp_double);
    printf("  GPU BGRA->Luma(R8Unorm) (%dx%d): p50=%.4f ms, p95=%.4f ms, max=%.4f ms\n",
           width, height,
           percentile_sorted(times, iters, 0.50),
           percentile_sorted(times, iters, 0.95),
           times[iters - 1]);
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
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        NSString *osVer = [[NSProcessInfo processInfo] operatingSystemVersionString];
        printf("=== VTMotionEstimationSession Probe ===\n");
        printf("ARCH=%s\n", arch);
        printf("OS=%s\n", osVer.UTF8String);
        printf("MTLDevice=%s\n", device ? device.name.UTF8String : "NULL");

        // Gate 1: Test creation across 1472x960 and 1470x956, 4 option pairs
        const int resolutions[2][2] = {{1472, 960}, {1470, 956}};
        const int mvSizes[2] = {16, 4};
        const BOOL multiPasses[2] = {NO, YES};

        printf("\n--- Gate 1: VTMotionEstimationSessionCreate ---\n");
        int supportedCount = 0;
        CFDictionaryRef savedAttrs1472 = NULL;

        for (int r = 0; r < 2; r++) {
            int w = resolutions[r][0], h = resolutions[r][1];
            for (int m = 0; m < 2; m++) {
                int mvSize = mvSizes[m];
                for (int p = 0; p < 2; p++) {
                    BOOL mp = multiPasses[p];
                    OSStatus st = noErr;
                    double createMs = 0.0;
                    VTMotionEstimationSessionRef sess = create_me_session(w, h, mvSize, mp, &st, &createMs);
                    printf("  %dx%d mv=%2dx%2d multiPass=%d -> status=%d (create=%.3f ms)\n",
                           w, h, mvSize, mvSize, mp ? 1 : 0, (int)st, createMs);
                    if (st == noErr && sess) {
                        supportedCount++;
                        if (r == 0 && !savedAttrs1472) {
                            VTMotionEstimationSessionCopySourcePixelBufferAttributes(sess, &savedAttrs1472);
                            NSLog(@"SourcePixelBufferAttributes (%dx%d): %@", w, h, (__bridge NSDictionary *)savedAttrs1472);
                        }
                        VTMotionEstimationSessionInvalidate(sess);
                        CFRelease(sess);
                    }
                }
            }
        }

        if (supportedCount == 0) {
            printf("GATE1_RESULT=UNSUPPORTED\n");
            return 0;
        }
        printf("GATE1_RESULT=SUPPORTED (%d configs)\n", supportedCount);

        // Gate 2: Ground-truth accuracy & output inspection at 1472x960
        printf("\n--- Gate 2: Accuracy & Output Inspection (1472x960) ---\n");
        const int W = 1472, H = 960;
        CVPixelBufferRef refPB = create_luma_buffer(W, H, savedAttrs1472);
        CVPixelBufferRef curPB = create_luma_buffer(W, H, savedAttrs1472);
        if (!refPB || !curPB) {
            fprintf(stderr, "Failed to allocate luma buffers\n");
            return 1;
        }

        for (int m = 0; m < 2; m++) {
            int mvSize = mvSizes[m];
            for (int p = 0; p < 2; p++) {
                BOOL mp = multiPasses[p];
                OSStatus st = noErr;
                double createMs = 0.0;
                VTMotionEstimationSessionRef sess = create_me_session(W, H, mvSize, mp, &st, &createMs);
                if (st != noErr || !sess) continue;

                printf("\n[Mode: mv=%dx%d, multiPass=%s]\n", mvSize, mvSize, mp ? "YES" : "NO");

                struct TestCase {
                    const char *name;
                    int dx, dy;
                    BOOL hasFg;
                    int fgDx, fgDy;
                } cases[4] = {
                    {"slow_pan_2px", 2, 0, NO, 0, 0},
                    {"slow_pan_3px_diag", 3, -2, NO, 0, 0},
                    {"fast_pan_24px", 24, -8, NO, 0, 0},
                    {"fast_fg_20px_static_bg", 0, 0, YES, 20, 0}
                };

                for (int c = 0; c < 4; c++) {
                    fill_scene_luma(refPB, 0, 0, cases[c].hasFg, 608, 352, 256, 256, 0, 0);
                    fill_scene_luma(curPB, cases[c].dx, cases[c].dy, cases[c].hasFg, 608, 352, 256, 256, cases[c].fgDx, cases[c].fgDy);

                    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                    __block OSStatus cbStatus = -1;
                    __block CVPixelBufferRef outMV = NULL;
                    OSStatus est = VTMotionEstimationSessionEstimateMotionVectors(
                        sess, refPB, curPB, 0, NULL,
                        ^(OSStatus status, VTMotionEstimationInfoFlags infoFlags, CFDictionaryRef additionalInfo, CVPixelBufferRef motionVectors) {
                            (void)infoFlags; (void)additionalInfo;
                            cbStatus = status;
                            if (motionVectors) {
                                outMV = (CVPixelBufferRef)CFRetain(motionVectors);
                            }
                            dispatch_semaphore_signal(sem);
                        });
                    if (est != noErr) {
                        printf("  Case %s: EstimateMotionVectors returned %d\n", cases[c].name, (int)est);
                        continue;
                    }
                    VTMotionEstimationSessionCompleteFrames(sess);
                    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);

                    if (cbStatus == noErr && outMV) {
                        inspect_and_score_mv(device, outMV, mvSize, W, H, cases[c].name,
                                             (float)cases[c].dx, (float)cases[c].dy,
                                             cases[c].hasFg, 608, 352, 256, 256,
                                             (float)cases[c].fgDx, (float)cases[c].fgDy,
                                             c == 0);
                    } else {
                        printf("  Case %s: callback status=%d\n", cases[c].name, (int)cbStatus);
                    }
                    if (outMV) CFRelease(outMV);
                }

                VTMotionEstimationSessionInvalidate(sess);
                CFRelease(sess);
            }
        }

        // Gate 3: Latency Benchmark (1472x960, 4-buffer luma ring)
        printf("\n--- Gate 3: Media Engine & GPU Luma Latency Benchmark (1472x960) ---\n");
        benchmark_gpu_luma_convert(device, W, H, refPB);

        CVPixelBufferRef ring[4];
        for (int i = 0; i < 4; i++) {
            ring[i] = create_luma_buffer(W, H, savedAttrs1472);
            fill_scene_luma(ring[i], i * 3, i, NO, 0, 0, 0, 0, 0, 0);
        }

        for (int m = 0; m < 2; m++) {
            int mvSize = mvSizes[m];
            for (int p = 0; p < 2; p++) {
                BOOL mp = multiPasses[p];
                OSStatus st = noErr;
                double createMs = 0.0;
                VTMotionEstimationSessionRef sess = create_me_session(W, H, mvSize, mp, &st, &createMs);
                if (st != noErr || !sess) continue;

                const int warmup = 5;
                const int iters = 60;
                double times[60];
                int ok = 0;

                for (int i = 0; i < warmup + iters; i++) {
                    CVPixelBufferRef rBuf = ring[i % 4];
                    CVPixelBufferRef cBuf = ring[(i + 1) % 4];
                    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                    __block double cbMs = 0.0;
                    __block OSStatus cbSt = -1;
                    double t0 = now_ms();
                    OSStatus est = VTMotionEstimationSessionEstimateMotionVectors(
                        sess, rBuf, cBuf,
                        kVTMotionEstimationFrameFlags_CurrentBufferWillBeNextReferenceBuffer,
                        NULL,
                        ^(OSStatus status, VTMotionEstimationInfoFlags infoFlags, CFDictionaryRef additionalInfo, CVPixelBufferRef motionVectors) {
                            (void)infoFlags; (void)additionalInfo; (void)motionVectors;
                            cbMs = now_ms() - t0;
                            cbSt = status;
                            dispatch_semaphore_signal(sem);
                        });
                    if (est == noErr) {
                        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
                        if (cbSt == noErr && i >= warmup) {
                            times[ok++] = cbMs;
                        }
                    }
                }
                VTMotionEstimationSessionCompleteFrames(sess);
                VTMotionEstimationSessionInvalidate(sess);
                CFRelease(sess);

                if (ok > 0) {
                    qsort(times, (size_t)ok, sizeof(double), cmp_double);
                    printf("  MediaEngine mv=%2dx%2d multiPass=%d (n=%d): p50=%.4f ms, p95=%.4f ms, max=%.4f ms\n",
                           mvSize, mvSize, mp ? 1 : 0, ok,
                           percentile_sorted(times, ok, 0.50),
                           percentile_sorted(times, ok, 0.95),
                           times[ok - 1]);
                } else {
                    printf("  MediaEngine mv=%2dx%2d multiPass=%d: 0 successful iterations\n",
                           mvSize, mvSize, mp ? 1 : 0);
                }
            }
        }

        for (int i = 0; i < 4; i++) {
            if (ring[i]) CFRelease(ring[i]);
        }
        CFRelease(refPB);
        CFRelease(curPB);
        if (savedAttrs1472) CFRelease(savedAttrs1472);
    }
    return 0;
}
