// r212_vt_probe_cli.mm
// Clean-room arm64 CLI probe for FG-Metal R212: CONV_ONLY vs VT_FULLRES (1.0x 420v).
#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <IOSurface/IOSurface.h>
#import <VideoToolbox/VideoToolbox.h>
#import <Metal/Metal.h>
#include "r212_vt_probe.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static uint64_t nowMonotonicNs(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static id<MTLTexture> makeBGRA8IOSurfaceTex(id<MTLDevice> dev, NSUInteger w, NSUInteger h) {
    NSUInteger bpr = (w * 4 + 63) & ~(NSUInteger)63;
    NSDictionary* props = @{
        (id)kIOSurfaceWidth: @(w),
        (id)kIOSurfaceHeight: @(h),
        (id)kIOSurfaceBytesPerElement: @4,
        (id)kIOSurfaceBytesPerRow: @(bpr),
        (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA'),
    };
    IOSurfaceRef surf = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                 width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    d.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:d iosurface:surf plane:0];
    CFRelease(surf);
    return tex;
}

static CVPixelBufferRef make420vPixelBuffer(NSUInteger w, NSUInteger h, NSDictionary<NSString*, id>* reqAttrs) {
    NSDictionary* baseAttrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        (id)kCVPixelBufferWidthKey: @(w),
        (id)kCVPixelBufferHeightKey: @(h),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    CFDictionaryRef resolved = NULL;
    if (reqAttrs) {
        CVPixelBufferCreateResolvedAttributesDictionary(
            kCFAllocatorDefault, (__bridge CFArrayRef)@[baseAttrs, reqAttrs], &resolved);
    }
    CVPixelBufferRef pb = NULL;
    CVReturn rc = CVPixelBufferCreate(
        kCFAllocatorDefault, (size_t)w, (size_t)h,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        resolved ? resolved : (__bridge CFDictionaryRef)baseAttrs, &pb);
    if (resolved) CFRelease(resolved);
    if (rc != kCVReturnSuccess || !pb) {
        fprintf(stderr, "CVPixelBufferCreate failed rc=%d\n", rc);
        return NULL;
    }
    // Strictly matched BT.709 + centered 4:2:0 chroma siting attachments
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey,
                          kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey,
                          kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey,
                          kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferChromaLocationTopFieldKey,
                          kCVImageBufferChromaLocation_Center, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferChromaLocationBottomFieldKey,
                          kCVImageBufferChromaLocation_Center, kCVAttachmentMode_ShouldPropagate);
    return pb;
}

static void makePlaneTextures(id<MTLDevice> dev, CVPixelBufferRef pb,
                              id<MTLTexture> __strong *outY, id<MTLTexture> __strong *outUV) {
    IOSurfaceRef surf = CVPixelBufferGetIOSurface(pb);
    size_t w = CVPixelBufferGetWidth(pb);
    size_t h = CVPixelBufferGetHeight(pb);

    MTLTextureDescriptor* dy = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                  width:w height:h mipmapped:NO];
    dy.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    dy.storageMode = MTLStorageModeShared;
    *outY = [dev newTextureWithDescriptor:dy iosurface:surf plane:0];

    MTLTextureDescriptor* duv = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm
                                                                                   width:w / 2 height:h / 2 mipmapped:NO];
    duv.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    duv.storageMode = MTLStorageModeShared;
    *outUV = [dev newTextureWithDescriptor:duv iosurface:surf plane:1];
}

static void fillStaticIdentityPattern(uint8_t* img, uint32_t W, uint32_t H) {
    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            size_t p = ((size_t)y * W + x) * 4;
            if (y < 60 || y >= H - 60) {
                // Pure-black letterbox rows
                img[p+0] = 0; img[p+1] = 0; img[p+2] = 0; img[p+3] = 255;
            } else if (y >= 100 && y < 130 && x >= 100 && x < (W < 500 ? W - 20 : 500)) {
                // Bright/dark HUD-like vertical stripes & gold/red/white bars
                if ((x / 8) % 2 == 0) {
                    img[p+0] = 20; img[p+1] = 20; img[p+2] = 20; img[p+3] = 255;
                } else if (x < 230) {
                    img[p+0] = 40; img[p+1] = 200; img[p+2] = 240; img[p+3] = 255; // gold
                } else if (x < 360) {
                    img[p+0] = 30; img[p+1] = 30; img[p+2] = 220; img[p+3] = 255; // red
                } else {
                    img[p+0] = 235; img[p+1] = 235; img[p+2] = 235; img[p+3] = 255; // near-white
                }
            } else {
                // Smooth gradient + midtones
                uint8_t r = (uint8_t)((x * 255) / W);
                uint8_t g = (uint8_t)((y * 255) / H);
                uint8_t b = (uint8_t)(((x + y) * 127) / (W + H));
                img[p+0] = b; img[p+1] = g; img[p+2] = r; img[p+3] = 255;
            }
        }
    }
}

static R212QualityMetrics computeMetrics(const uint8_t* refBGRA, const uint8_t* candBGRA,
                                         uint32_t W, uint32_t H, double elapsedMs) {
    double mseRgb = 0.0, mseY = 0.0, sumAbsRgb = 0.0, maxAbsRgb = 0.0;
    double lbAbs = 0.0; size_t lbCount = 0;
    double hudAbs = 0.0, hudMax = 0.0; size_t hudCount = 0;

    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            size_t p = ((size_t)y * W + x) * 4;
            double db = fabs((double)refBGRA[p+0] - (double)candBGRA[p+0]);
            double dg = fabs((double)refBGRA[p+1] - (double)candBGRA[p+1]);
            double dr = fabs((double)refBGRA[p+2] - (double)candBGRA[p+2]);
            mseRgb += (db*db + dg*dg + dr*dr) / 3.0;
            double maePx = (db + dg + dr) / 3.0;
            sumAbsRgb += maePx;
            double mx = fmax(db, fmax(dg, dr));
            if (mx > maxAbsRgb) maxAbsRgb = mx;

            double yRef  = 0.2126 * refBGRA[p+2]  + 0.7152 * refBGRA[p+1]  + 0.0722 * refBGRA[p+0];
            double yCand = 0.2126 * candBGRA[p+2] + 0.7152 * candBGRA[p+1] + 0.0722 * candBGRA[p+0];
            double dy = yRef - yCand;
            mseY += dy * dy;

            if (y < 60 || y >= H - 60) {
                lbAbs += maePx;
                lbCount++;
            }
            if (y >= 100 && y < 130 && x >= 100 && x < (W < 500 ? W - 20 : 500)) {
                hudAbs += maePx;
                if (mx > hudMax) hudMax = mx;
                hudCount++;
            }
        }
    }
    size_t n = (size_t)W * H;
    mseRgb /= (double)n;
    mseY   /= (double)n;

    R212QualityMetrics m = {};
    m.psnrRgbDb    = (mseRgb > 1e-12) ? (10.0 * log10((255.0 * 255.0) / mseRgb)) : 99.99;
    m.psnrYDb      = (mseY   > 1e-12) ? (10.0 * log10((255.0 * 255.0) / mseY))   : 99.99;
    m.maeRgb       = sumAbsRgb / (double)n;
    m.maxAbsRgb    = maxAbsRgb;
    m.letterboxMae = lbCount ? (lbAbs / (double)lbCount) : 0.0;
    m.hudMae       = hudCount ? (hudAbs / (double)hudCount) : 0.0;
    m.hudMaxAbs    = hudMax;
    m.elapsedMs    = elapsedMs;
    return m;
}

static void printMetrics(const char* tag, uint32_t srcW, uint32_t srcH, uint32_t vtW, uint32_t vtH,
                         const R212QualityMetrics* m) {
    printf("[%s] %ux%u -> %ux%u | PSNR_RGB=%.2f dB | PSNR_Y=%.2f dB | MAE_RGB=%.4f | MAX_ABS=%.1f | LB_MAE=%.4f | HUD_MAE=%.4f HUD_MAX=%.1f | ms=%.3f\n",
           tag, srcW, srcH, vtW, vtH,
           m->psnrRgbDb, m->psnrYDb, m->maeRgb, m->maxAbsRgb,
           m->letterboxMae, m->hudMae, m->hudMaxAbs, m->elapsedMs);
}

static id<MTLLibrary> loadShaderLibrary(id<MTLDevice> dev, const char* argv0, NSError** err) {
    NSString* exePath = [NSString stringWithUTF8String:argv0];
    NSString* dir = [exePath stringByDeletingLastPathComponent];
    if (dir.length == 0) dir = @".";
    NSString* metalLibPath = [dir stringByAppendingPathComponent:@"r212_color_conv.metallib"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:metalLibPath]) {
        NSURL* url = [NSURL fileURLWithPath:metalLibPath];
        id<MTLLibrary> lib = [dev newLibraryWithURL:url error:err];
        if (lib) return lib;
    }
    NSString* metalSrcPath = [dir stringByAppendingPathComponent:@"r212_color_conv.metal"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:metalSrcPath]) {
        metalSrcPath = @"r212_color_conv.metal";
    }
    NSString* src = [NSString stringWithContentsOfFile:metalSrcPath encoding:NSUTF8StringEncoding error:err];
    if (!src) return nil;
    return [dev newLibraryWithSource:src options:nil error:err];
}

int main(int argc, const char* argv[]) {
    @autoreleasepool {
        const char* mode = "both";
        uint32_t srcW = 1470, srcH = 956, vtW = 1472, vtH = 960;
        for (int i = 1; i < argc; ++i) {
            if (strcmp(argv[i], "--mode") == 0 && i + 1 < argc) mode = argv[++i];
            else if (strcmp(argv[i], "--src-w") == 0 && i + 1 < argc) srcW = (uint32_t)atoi(argv[++i]);
            else if (strcmp(argv[i], "--src-h") == 0 && i + 1 < argc) srcH = (uint32_t)atoi(argv[++i]);
            else if (strcmp(argv[i], "--vt-w") == 0 && i + 1 < argc) vtW = (uint32_t)atoi(argv[++i]);
            else if (strcmp(argv[i], "--vt-h") == 0 && i + 1 < argc) vtH = (uint32_t)atoi(argv[++i]);
        }

        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> q = [dev newCommandQueue];
        NSError* err = nil;
        id<MTLLibrary> lib = loadShaderLibrary(dev, argv[0], &err);
        if (!lib) {
            fprintf(stderr, "Failed to load shader library: %s\n", err.localizedDescription.UTF8String);
            return 1;
        }
        id<MTLComputePipelineState> pTo420 =
            [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"bgra8To420v"] error:&err];
        id<MTLComputePipelineState> pToBGRA =
            [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"ycbcr420vToBgra8"] error:&err];
        if (!pTo420 || !pToBGRA) {
            fprintf(stderr, "Pipeline creation failed: %s\n", err.localizedDescription.UTF8String);
            return 1;
        }

        id<MTLTexture> srcTex = makeBGRA8IOSurfaceTex(dev, srcW, srcH);
        id<MTLTexture> dstTex = makeBGRA8IOSurfaceTex(dev, srcW, srcH);

        uint8_t* refImg = (uint8_t*)calloc((size_t)srcW * srcH * 4, 1);
        uint8_t* outImg = (uint8_t*)calloc((size_t)srcW * srcH * 4, 1);
        fillStaticIdentityPattern(refImg, srcW, srcH);
        [srcTex replaceRegion:MTLRegionMake2D(0, 0, srcW, srcH) mipmapLevel:0 withBytes:refImg bytesPerRow:srcW * 4];

        VTLowLatencyFrameInterpolationConfiguration* cfg =
            [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:vtW
                                                                        frameHeight:vtH
                                                         numberOfInterpolatedFrames:1];
        if (!cfg) {
            fprintf(stderr, "VTLowLatencyFrameInterpolationConfiguration init failed for %ux%u\n", vtW, vtH);
            return 1;
        }

        CVPixelBufferRef pbA = make420vPixelBuffer(vtW, vtH, cfg.sourcePixelBufferAttributes);
        CVPixelBufferRef pbB = make420vPixelBuffer(vtW, vtH, cfg.sourcePixelBufferAttributes);
        CVPixelBufferRef pbOut = make420vPixelBuffer(vtW, vtH, cfg.destinationPixelBufferAttributes);

        id<MTLTexture> yA, uvA, yB, uvB, yOut, uvOut;
        makePlaneTextures(dev, pbA, &yA, &uvA);
        makePlaneTextures(dev, pbB, &yB, &uvB);
        makePlaneTextures(dev, pbOut, &yOut, &uvOut);

        R212ConvParams cp = {srcW, srcH, vtW, vtH};
        MTLSize uvT  = MTLSizeMake((vtW / 2 + 15) / 16, (vtH / 2 + 15) / 16, 1);
        MTLSize imgT = MTLSizeMake((srcW + 15) / 16, (srcH + 15) / 16, 1);
        MTLSize tg   = MTLSizeMake(16, 16, 1);

        BOOL runConvOnly  = (strcmp(mode, "conv_only") == 0 || strcmp(mode, "both") == 0);
        BOOL runVtFullres = (strcmp(mode, "vt_fullres") == 0 || strcmp(mode, "both") == 0);

        if (runConvOnly) {
            uint64_t t0 = nowMonotonicNs();
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e setComputePipelineState:pTo420];
            [e setTexture:srcTex atIndex:0]; [e setTexture:yA atIndex:1]; [e setTexture:uvA atIndex:2];
            [e setBytes:&cp length:sizeof(cp) atIndex:0];
            [e dispatchThreadgroups:uvT threadsPerThreadgroup:tg];
            [e endEncoding];

            e = [cb computeCommandEncoder];
            [e setComputePipelineState:pToBGRA];
            [e setTexture:yA atIndex:0]; [e setTexture:uvA atIndex:1]; [e setTexture:dstTex atIndex:2];
            [e setBytes:&cp length:sizeof(cp) atIndex:0];
            [e dispatchThreadgroups:imgT threadsPerThreadgroup:tg];
            [e endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            uint64_t t1 = nowMonotonicNs();

            [dstTex getBytes:outImg bytesPerRow:srcW * 4 fromRegion:MTLRegionMake2D(0, 0, srcW, srcH) mipmapLevel:0];
            R212QualityMetrics m = computeMetrics(refImg, outImg, srcW, srcH, (double)(t1 - t0) / 1e6);
            printMetrics("CONV_ONLY", srcW, srcH, vtW, vtH, &m);
        }

        if (runVtFullres) {
            VTFrameProcessor* proc = [VTFrameProcessor new];
            if (![proc startSessionWithConfiguration:cfg error:&err]) {
                fprintf(stderr, "VT startSession failed: %s\n", err.localizedDescription.UTF8String);
                return 1;
            }

            uint64_t t0 = nowMonotonicNs();
            id<MTLCommandBuffer> cb1 = [q commandBuffer];
            id<MTLComputeCommandEncoder> e = [cb1 computeCommandEncoder];
            [e setComputePipelineState:pTo420];
            [e setTexture:srcTex atIndex:0]; [e setTexture:yA atIndex:1]; [e setTexture:uvA atIndex:2];
            [e setBytes:&cp length:sizeof(cp) atIndex:0];
            [e dispatchThreadgroups:uvT threadsPerThreadgroup:tg];
            [e endEncoding];

            e = [cb1 computeCommandEncoder];
            [e setComputePipelineState:pTo420];
            [e setTexture:srcTex atIndex:0]; [e setTexture:yB atIndex:1]; [e setTexture:uvB atIndex:2];
            [e setBytes:&cp length:sizeof(cp) atIndex:0];
            [e dispatchThreadgroups:uvT threadsPerThreadgroup:tg];
            [e endEncoding];
            [cb1 commit];
            [cb1 waitUntilCompleted];

            VTFrameProcessorFrame* fPrev = [[VTFrameProcessorFrame alloc] initWithBuffer:pbA presentationTimeStamp:CMTimeMake(0, 60)];
            VTFrameProcessorFrame* fCurr = [[VTFrameProcessorFrame alloc] initWithBuffer:pbB presentationTimeStamp:CMTimeMake(1, 60)];
            VTFrameProcessorFrame* fOut  = [[VTFrameProcessorFrame alloc] initWithBuffer:pbOut presentationTimeStamp:CMTimeMake(1, 120)];
            VTLowLatencyFrameInterpolationParameters* pr =
                [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:fCurr
                                                                        previousFrame:fPrev
                                                                   interpolationPhase:@[@0.5f]
                                                                    destinationFrames:@[fOut]];
            if (![proc processWithParameters:pr error:&err]) {
                fprintf(stderr, "VT processWithParameters failed: %s\n", err.localizedDescription.UTF8String);
                [proc endSession];
                return 1;
            }

            id<MTLCommandBuffer> cb2 = [q commandBuffer];
            e = [cb2 computeCommandEncoder];
            [e setComputePipelineState:pToBGRA];
            [e setTexture:yOut atIndex:0]; [e setTexture:uvOut atIndex:1]; [e setTexture:dstTex atIndex:2];
            [e setBytes:&cp length:sizeof(cp) atIndex:0];
            [e dispatchThreadgroups:imgT threadsPerThreadgroup:tg];
            [e endEncoding];
            [cb2 commit];
            [cb2 waitUntilCompleted];
            uint64_t t1 = nowMonotonicNs();

            [dstTex getBytes:outImg bytesPerRow:srcW * 4 fromRegion:MTLRegionMake2D(0, 0, srcW, srcH) mipmapLevel:0];
            R212QualityMetrics m = computeMetrics(refImg, outImg, srcW, srcH, (double)(t1 - t0) / 1e6);
            printMetrics("VT_FULLRES_A_EQ_B", srcW, srcH, vtW, vtH, &m);
            [proc endSession];
        }

        CFRelease(pbA);
        CFRelease(pbB);
        CFRelease(pbOut);
        free(refImg);
        free(outImg);
    }
    return 0;
}
