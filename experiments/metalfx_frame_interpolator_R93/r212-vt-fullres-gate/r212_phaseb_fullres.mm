// r212_phaseb_fullres.mm
// Clean-room arm64 Phase B evaluator for FG-Metal R212:
// Compares R189, CONV_ONLY (BGRA -> 420v -> BGRA), and VT_FULLRES (1.0x 1472x960 / 512x512)
// across Suite 1 (R176), Suite 2 (R205 Slow-Pan), Suite 3 (R178/R179), and Suite 4 (Static A==B, R184 Souls, R114 compass_top).
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <IOSurface/IOSurface.h>
#import <VideoToolbox/VideoToolbox.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import "/Users/nima/Documents/Code/FG-Metal-R189/r178-evidence/offline/r178_r108_kernels.h"
#include "r212_vt_probe.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

static const char* kR176Dir =
    "/Users/nima/Documents/Code/FG-Metal-R176/experiments/metalfx_frame_interpolator_R93/"
    "r176-evidence/candidate/live-r176-20261118T0754Z/evidence/"
    "r175-player-amb-0271a670-a356-4866-82b8-d2b8fbbf9824";

static const char* kR184Dir =
    "/Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/"
    "r184-evidence/live-r184/evidence/"
    "r175-player-amb-8694eef3-501d-471b-a2ba-9575b6689e46";

static const char* kR114Dir =
    "/Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/"
    "evidence/r114-inprocess-latch/post-success";

enum { PROD_W = 1470, PROD_H = 956, VT_PROD_W = 1472, VT_PROD_H = 960, R176_W = 512, R176_H = 512, NUM_FRAMES = 4 };

static inline int clampi(int v, int lo, int hi) { return v < lo ? lo : (v > hi ? hi : v); }
static inline float clamp01(float v) { return v < 0.0f ? 0.0f : (v > 1.0f ? 1.0f : v); }

static inline float rgbToY(float r, float g, float b) {
    return 0.2126f * r + 0.7152f * g + 0.0722f * b;
}
static inline void rgbToCbCr(float r, float g, float b, float& cb, float& cr) {
    float y = rgbToY(r, g, b);
    cb = (b - y) / 1.8556f;
    cr = (r - y) / 1.5748f;
}

static uint16_t floatToHalf(float f) {
    uint32_t x;
    memcpy(&x, &f, sizeof(x));
    uint16_t sign = (uint16_t)((x >> 16) & 0x8000);
    int32_t exp = (int32_t)((x >> 23) & 0xFF) - 127 + 15;
    uint32_t mant = x & 0x7FFFFF;
    if (exp <= 0) return sign;
    if (exp >= 31) return (uint16_t)(sign | 0x7C00);
    return (uint16_t)(sign | ((uint16_t)exp << 10) | (uint16_t)(mant >> 13));
}
static float halfToFloat(uint16_t h) {
    uint32_t sign = (uint32_t)(h & 0x8000) << 16;
    uint32_t exp  = (h >> 10) & 0x1F;
    uint32_t mant = h & 0x3FF;
    uint32_t x;
    if (exp == 0) {
        if (mant == 0) x = sign;
        else {
            int e = 127 - 14;
            while ((mant & 0x400) == 0) { mant <<= 1; e--; }
            mant &= 0x3FF;
            x = sign | ((uint32_t)e << 23) | (mant << 13);
        }
    } else if (exp == 31) {
        x = sign | 0x7F800000 | (mant << 13);
    } else {
        x = sign | ((exp + 127 - 15) << 23) | (mant << 13);
    }
    float f;
    memcpy(&f, &x, sizeof(f));
    return f;
}

static bool loadPNGAsBGRA8(const char* path, uint32_t expW, uint32_t expH, std::vector<uint8_t>& outBGRA) {
    NSString* p = [NSString stringWithUTF8String:path];
    NSURL* url = [NSURL fileURLWithPath:p];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return false;
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    if (!img) return false;
    size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
    if (w != expW || h != expH) { CGImageRelease(img); return false; }
    outBGRA.resize((size_t)w * h * 4);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(outBGRA.data(), w, h, 8, w * 4, cs,
                                             kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), img);
    CGContextRelease(ctx);
    CGImageRelease(img);
    return true;
}

static id<MTLLibrary> loadConvShaderLibrary(id<MTLDevice> dev, const char* argv0, NSError** err) {
    NSString* dir = [[NSString stringWithUTF8String:argv0] stringByDeletingLastPathComponent];
    if (dir.length == 0) dir = @".";
    NSString* metalSrcPath = [dir stringByAppendingPathComponent:@"r212_color_conv.metal"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:metalSrcPath]) metalSrcPath = @"r212_color_conv.metal";
    NSString* src = [NSString stringWithContentsOfFile:metalSrcPath encoding:NSUTF8StringEncoding error:err];
    if (!src) return nil;
    return [dev newLibraryWithSource:src options:nil error:err];
}

static id<MTLTexture> makeTex(id<MTLDevice> dev, MTLPixelFormat fmt, NSUInteger w, NSUInteger h,
                              MTLStorageMode sm, MTLTextureUsage u) {
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    d.storageMode = sm;
    d.usage = u;
    return [dev newTextureWithDescriptor:d];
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
    if (rc != kCVReturnSuccess || !pb) return NULL;
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Center, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferChromaLocationBottomFieldKey, kCVImageBufferChromaLocation_Center, kCVAttachmentMode_ShouldPropagate);
    return pb;
}

static void makePlaneTextures(id<MTLDevice> dev, CVPixelBufferRef pb,
                              id<MTLTexture> __strong *outY, id<MTLTexture> __strong *outUV) {
    IOSurfaceRef surf = CVPixelBufferGetIOSurface(pb);
    size_t w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb);
    MTLTextureDescriptor* dy = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:w height:h mipmapped:NO];
    dy.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    dy.storageMode = MTLStorageModeShared;
    *outY = [dev newTextureWithDescriptor:dy iosurface:surf plane:0];

    MTLTextureDescriptor* duv = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm width:w/2 height:h/2 mipmapped:NO];
    duv.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    duv.storageMode = MTLStorageModeShared;
    *outUV = [dev newTextureWithDescriptor:duv iosurface:surf plane:1];
}

// ---- R189 Session ----
struct R189Pipelines {
    id<MTLComputePipelineState> down, coarse, fine, prop, up, prep;
};
struct R189Session {
    uint32_t w, h;
    id<MTLFXFrameInterpolator> fx = nil;
    id<MTLTexture> qA, qB, g0, g1, g2, colA, colB, dep, mot, outFX, readback;
};

static bool initR189Session(id<MTLDevice> dev, uint32_t w, uint32_t h, R189Session& s) {
    s.w = w; s.h = h;
    MTLFXFrameInterpolatorDescriptor* d = [MTLFXFrameInterpolatorDescriptor new];
    d.colorTextureFormat = MTLPixelFormatRGBA16Float;
    d.outputTextureFormat = MTLPixelFormatRGBA16Float;
    d.depthTextureFormat = MTLPixelFormatR32Float;
    d.motionTextureFormat = MTLPixelFormatRG16Float;
    d.requiresPrevColorTexture = YES;
    d.inputWidth = w; d.inputHeight = h; d.outputWidth = w; d.outputHeight = h;
    s.fx = [d newFrameInterpolatorWithDevice:dev];
    if (!s.fx) return false;
    MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    NSUInteger qW = (w + 3) / 4, qH = (h + 3) / 4;
    NSUInteger gW = (w + 39) / 40, gH = (h + 39) / 40;
    s.qA = makeTex(dev, MTLPixelFormatRGBA16Float, qW, qH, MTLStorageModePrivate, rw);
    s.qB = makeTex(dev, MTLPixelFormatRGBA16Float, qW, qH, MTLStorageModePrivate, rw);
    s.g0 = makeTex(dev, MTLPixelFormatRGBA32Float, gW, gH, MTLStorageModePrivate, rw);
    s.g1 = makeTex(dev, MTLPixelFormatRGBA32Float, gW, gH, MTLStorageModePrivate, rw);
    s.g2 = makeTex(dev, MTLPixelFormatRGBA32Float, gW, gH, MTLStorageModePrivate, rw);
    s.colA = makeTex(dev, MTLPixelFormatRGBA16Float, w, h, MTLStorageModePrivate, s.fx.colorTextureUsage | rw);
    s.colB = makeTex(dev, MTLPixelFormatRGBA16Float, w, h, MTLStorageModePrivate, s.fx.colorTextureUsage | rw);
    s.dep  = makeTex(dev, MTLPixelFormatR32Float, w, h, MTLStorageModePrivate, s.fx.depthTextureUsage | rw);
    s.mot  = makeTex(dev, MTLPixelFormatRG16Float, w, h, MTLStorageModePrivate, s.fx.motionTextureUsage | rw);
    s.outFX = makeTex(dev, MTLPixelFormatRGBA16Float, w, h, MTLStorageModePrivate, s.fx.outputTextureUsage | MTLTextureUsageShaderRead);
    s.readback = makeTex(dev, MTLPixelFormatRGBA16Float, w, h, MTLStorageModeShared, MTLTextureUsageShaderRead);
    return true;
}

static void primeR189Session(id<MTLCommandQueue> q, const R189Pipelines& p, R189Session& s, id<MTLTexture> src0) {
    uint32_t w = s.w, h = s.h;
    MTLSize tg = MTLSizeMake(16, 16, 1);
    MTLSize imgT = MTLSizeMake((w + 15) / 16, (h + 15) / 16, 1);
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:p.prep]; [e setTexture:src0 atIndex:0]; [e setTexture:s.colA atIndex:1]; [e setTexture:s.dep atIndex:2]; [e dispatchThreadgroups:imgT threadsPerThreadgroup:tg]; [e endEncoding];
    [cb commit]; [cb waitUntilCompleted];

    s.fx.deltaTime = 1.0f / 60.0f; s.fx.nearPlane = 0.1f; s.fx.farPlane = 100.0f; s.fx.fieldOfView = 60.0f;
    s.fx.aspectRatio = (float)w / (float)h; s.fx.motionVectorScaleX = 1.0f; s.fx.motionVectorScaleY = 1.0f; s.fx.depthReversed = NO;
    s.fx.colorTexture = s.colA; s.fx.prevColorTexture = s.colA; s.fx.depthTexture = s.dep; s.fx.motionTexture = s.mot; s.fx.outputTexture = s.outFX;
    s.fx.shouldResetHistory = YES;
    id<MTLCommandBuffer> cb1 = [q commandBuffer]; [s.fx encodeToCommandBuffer:cb1]; [cb1 commit]; [cb1 waitUntilCompleted];
    s.fx.shouldResetHistory = NO;
    id<MTLCommandBuffer> cb2 = [q commandBuffer]; [s.fx encodeToCommandBuffer:cb2]; [cb2 commit]; [cb2 waitUntilCompleted];
}

static void runR189Pair(id<MTLCommandQueue> q, const R189Pipelines& p, R189Session& s,
                        id<MTLTexture> texA, id<MTLTexture> texB, bool resetHistory,
                        std::vector<float>& outRgbFloat, std::vector<uint8_t>* outBgra8 = nullptr) {
    uint32_t w = s.w, h = s.h;
    MTLSize tg = MTLSizeMake(16, 16, 1);
    MTLSize imgT = MTLSizeMake((w + 15) / 16, (h + 15) / 16, 1);
    NSUInteger qW = (w + 3) / 4, qH = (h + 3) / 4;
    MTLSize qT = MTLSizeMake((qW + 15) / 16, (qH + 15) / 16, 1);
    NSUInteger gW = (w + 39) / 40, gH = (h + 39) / 40;
    MTLSize grG = MTLSizeMake(4, 4, 1), grT = MTLSizeMake((gW + 3) / 4, (gH + 3) / 4, 1);

    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:p.prep]; [e setTexture:texA atIndex:0]; [e setTexture:s.colA atIndex:1]; [e setTexture:s.dep atIndex:2]; [e dispatchThreadgroups:imgT threadsPerThreadgroup:tg]; [e endEncoding];
    e = [cb computeCommandEncoder];
    [e setComputePipelineState:p.down]; [e setTexture:texA atIndex:0]; [e setTexture:texB atIndex:1]; [e setTexture:s.qA atIndex:2]; [e setTexture:s.qB atIndex:3]; [e dispatchThreadgroups:qT threadsPerThreadgroup:tg]; [e endEncoding];
    e = [cb computeCommandEncoder];
    [e setComputePipelineState:p.coarse]; [e setTexture:s.qA atIndex:0]; [e setTexture:s.qB atIndex:1]; [e setTexture:s.g0 atIndex:2]; [e dispatchThreadgroups:grT threadsPerThreadgroup:grG]; [e endEncoding];
    e = [cb computeCommandEncoder];
    [e setComputePipelineState:p.fine]; [e setTexture:texA atIndex:0]; [e setTexture:texB atIndex:1]; [e setTexture:s.g0 atIndex:2]; [e setTexture:s.g1 atIndex:3]; [e dispatchThreadgroups:grT threadsPerThreadgroup:grG]; [e endEncoding];
    e = [cb computeCommandEncoder];
    [e setComputePipelineState:p.prop]; [e setTexture:texB atIndex:0]; [e setTexture:s.g1 atIndex:1]; [e setTexture:s.g2 atIndex:2]; [e dispatchThreadgroups:grT threadsPerThreadgroup:grG]; [e endEncoding];
    e = [cb computeCommandEncoder];
    [e setComputePipelineState:p.up]; [e setTexture:s.g2 atIndex:0]; [e setTexture:s.mot atIndex:1]; [e dispatchThreadgroups:imgT threadsPerThreadgroup:tg]; [e endEncoding];
    e = [cb computeCommandEncoder];
    [e setComputePipelineState:p.prep]; [e setTexture:texB atIndex:0]; [e setTexture:s.colB atIndex:1]; [e setTexture:s.dep atIndex:2]; [e dispatchThreadgroups:imgT threadsPerThreadgroup:tg]; [e endEncoding];

    s.fx.colorTexture = s.colB; s.fx.prevColorTexture = s.colA;
    s.fx.depthTexture = s.dep;  s.fx.motionTexture = s.mot;
    s.fx.outputTexture = s.outFX;
    s.fx.deltaTime = 1.0f / 60.0f; s.fx.nearPlane = 0.1f; s.fx.farPlane = 100.0f; s.fx.fieldOfView = 60.0f;
    s.fx.aspectRatio = (float)w / (float)h;
    s.fx.motionVectorScaleX = 1.0f; s.fx.motionVectorScaleY = 1.0f;
    s.fx.depthReversed = NO; s.fx.shouldResetHistory = resetHistory ? YES : NO;
    [s.fx encodeToCommandBuffer:cb];

    id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
    [bl copyFromTexture:s.outFX sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(w,h,1)
              toTexture:s.readback destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
    [bl endEncoding];
    [cb commit];
    [cb waitUntilCompleted];

    size_t nPx = (size_t)w * h;
    std::vector<uint16_t> raw(nPx * 4);
    [s.readback getBytes:raw.data() bytesPerRow:w * 8 fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0];
    outRgbFloat.resize(nPx * 3);
    if (outBgra8) outBgra8->resize(nPx * 4);
    for (size_t i = 0; i < nPx; ++i) {
        float r = clamp01(halfToFloat(raw[i*4 + 0]));
        float g = clamp01(halfToFloat(raw[i*4 + 1]));
        float b = clamp01(halfToFloat(raw[i*4 + 2]));
        outRgbFloat[i*3 + 0] = r; outRgbFloat[i*3 + 1] = g; outRgbFloat[i*3 + 2] = b;
        if (outBgra8) {
            (*outBgra8)[i*4 + 0] = (uint8_t)lrintf(b * 255.0f);
            (*outBgra8)[i*4 + 1] = (uint8_t)lrintf(g * 255.0f);
            (*outBgra8)[i*4 + 2] = (uint8_t)lrintf(r * 255.0f);
            (*outBgra8)[i*4 + 3] = 255;
        }
    }
}

// ---- VT_FULLRES & CONV_ONLY Session ----
struct VTSession {
    uint32_t srcW, srcH, padW, padH;
    VTFrameProcessor* proc = nil;
    CVPixelBufferRef pbPrev = NULL, pbCurr = NULL, pbOut = NULL;
    id<MTLTexture> yPrev, uvPrev, yCurr, uvCurr, yOut, uvOut;
    id<MTLTexture> outBGRA = nil;
};

static bool initVTSession(id<MTLDevice> dev, uint32_t srcW, uint32_t srcH, uint32_t padW, uint32_t padH, VTSession& s) {
    s.srcW = srcW; s.srcH = srcH; s.padW = padW; s.padH = padH;
    VTLowLatencyFrameInterpolationConfiguration* cfg =
        [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:padW frameHeight:padH numberOfInterpolatedFrames:1];
    if (!cfg) return false;
    s.proc = [VTFrameProcessor new];
    NSError* err = nil;
    if (![s.proc startSessionWithConfiguration:cfg error:&err]) {
        fprintf(stderr, "VT startSession(%ux%u) failed: %s\n", padW, padH, err.localizedDescription.UTF8String);
        return false;
    }
    s.pbPrev = make420vPixelBuffer(padW, padH, cfg.sourcePixelBufferAttributes);
    s.pbCurr = make420vPixelBuffer(padW, padH, cfg.sourcePixelBufferAttributes);
    s.pbOut  = make420vPixelBuffer(padW, padH, cfg.destinationPixelBufferAttributes);
    makePlaneTextures(dev, s.pbPrev, &s.yPrev, &s.uvPrev);
    makePlaneTextures(dev, s.pbCurr, &s.yCurr, &s.uvCurr);
    makePlaneTextures(dev, s.pbOut,  &s.yOut,  &s.uvOut);
    s.outBGRA = makeTex(dev, MTLPixelFormatBGRA8Unorm, srcW, srcH, MTLStorageModeShared, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    return true;
}

static void endVTSession(VTSession& s) {
    if (s.proc) { [s.proc endSession]; s.proc = nil; }
    if (s.pbPrev) { CFRelease(s.pbPrev); s.pbPrev = NULL; }
    if (s.pbCurr) { CFRelease(s.pbCurr); s.pbCurr = NULL; }
    if (s.pbOut)  { CFRelease(s.pbOut);  s.pbOut  = NULL; }
}

static void bgraBytesToFloatRgb(const uint8_t* bgra, uint32_t w, uint32_t h, std::vector<float>& outRgb) {
    size_t nPx = (size_t)w * h;
    outRgb.resize(nPx * 3);
    for (size_t i = 0; i < nPx; ++i) {
        outRgb[i*3 + 0] = bgra[i*4 + 2] / 255.0f;
        outRgb[i*3 + 1] = bgra[i*4 + 1] / 255.0f;
        outRgb[i*3 + 2] = bgra[i*4 + 0] / 255.0f;
    }
}

static void runConvOnly(id<MTLCommandQueue> q, id<MTLComputePipelineState> pTo420, id<MTLComputePipelineState> pToBGRA,
                        VTSession& s, id<MTLTexture> srcTex,
                        std::vector<uint8_t>& outBgra8, std::vector<float>& outRgbFloat) {
    R212ConvParams cp = {s.srcW, s.srcH, s.padW, s.padH};
    MTLSize tg = MTLSizeMake(16, 16, 1);
    MTLSize uvT = MTLSizeMake((s.padW / 2 + 15) / 16, (s.padH / 2 + 15) / 16, 1);
    MTLSize imgT = MTLSizeMake((s.srcW + 15) / 16, (s.srcH + 15) / 16, 1);

    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:pTo420];
    [e setTexture:srcTex atIndex:0]; [e setTexture:s.yPrev atIndex:1]; [e setTexture:s.uvPrev atIndex:2];
    [e setBytes:&cp length:sizeof(cp) atIndex:0];
    [e dispatchThreadgroups:uvT threadsPerThreadgroup:tg];
    [e endEncoding];

    e = [cb computeCommandEncoder];
    [e setComputePipelineState:pToBGRA];
    [e setTexture:s.yPrev atIndex:0]; [e setTexture:s.uvPrev atIndex:1]; [e setTexture:s.outBGRA atIndex:2];
    [e setBytes:&cp length:sizeof(cp) atIndex:0];
    [e dispatchThreadgroups:imgT threadsPerThreadgroup:tg];
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];

    size_t nPx = (size_t)s.srcW * s.srcH;
    outBgra8.resize(nPx * 4);
    [s.outBGRA getBytes:outBgra8.data() bytesPerRow:s.srcW * 4 fromRegion:MTLRegionMake2D(0,0,s.srcW,s.srcH) mipmapLevel:0];
    bgraBytesToFloatRgb(outBgra8.data(), s.srcW, s.srcH, outRgbFloat);
}

static void runVTPair(id<MTLCommandQueue> q, id<MTLComputePipelineState> pTo420, id<MTLComputePipelineState> pToBGRA,
                      VTSession& s, id<MTLTexture> texPrev, id<MTLTexture> texCurr, int64_t ptsIdx,
                      std::vector<uint8_t>& outBgra8, std::vector<float>& outRgbFloat) {
    R212ConvParams cp = {s.srcW, s.srcH, s.padW, s.padH};
    MTLSize tg = MTLSizeMake(16, 16, 1);
    MTLSize uvT = MTLSizeMake((s.padW / 2 + 15) / 16, (s.padH / 2 + 15) / 16, 1);
    MTLSize imgT = MTLSizeMake((s.srcW + 15) / 16, (s.srcH + 15) / 16, 1);

    id<MTLCommandBuffer> cb1 = [q commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb1 computeCommandEncoder];
    [e setComputePipelineState:pTo420];
    [e setTexture:texPrev atIndex:0]; [e setTexture:s.yPrev atIndex:1]; [e setTexture:s.uvPrev atIndex:2];
    [e setBytes:&cp length:sizeof(cp) atIndex:0];
    [e dispatchThreadgroups:uvT threadsPerThreadgroup:tg];
    [e endEncoding];

    e = [cb1 computeCommandEncoder];
    [e setComputePipelineState:pTo420];
    [e setTexture:texCurr atIndex:0]; [e setTexture:s.yCurr atIndex:1]; [e setTexture:s.uvCurr atIndex:2];
    [e setBytes:&cp length:sizeof(cp) atIndex:0];
    [e dispatchThreadgroups:uvT threadsPerThreadgroup:tg];
    [e endEncoding];
    [cb1 commit];
    [cb1 waitUntilCompleted];

    VTFrameProcessorFrame* fPrev = [[VTFrameProcessorFrame alloc] initWithBuffer:s.pbPrev presentationTimeStamp:CMTimeMake(ptsIdx, 60)];
    VTFrameProcessorFrame* fCurr = [[VTFrameProcessorFrame alloc] initWithBuffer:s.pbCurr presentationTimeStamp:CMTimeMake(ptsIdx + 1, 60)];
    VTFrameProcessorFrame* fOut  = [[VTFrameProcessorFrame alloc] initWithBuffer:s.pbOut  presentationTimeStamp:CMTimeMake(ptsIdx * 2 + 1, 120)];
    VTLowLatencyFrameInterpolationParameters* pr =
        [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:fCurr previousFrame:fPrev
                                                           interpolationPhase:@[@0.5f] destinationFrames:@[fOut]];
    NSError* err = nil;
    if (![s.proc processWithParameters:pr error:&err]) {
        fprintf(stderr, "VT processWithParameters failed: %s\n", err.localizedDescription.UTF8String);
        exit(1);
    }

    id<MTLCommandBuffer> cb2 = [q commandBuffer];
    e = [cb2 computeCommandEncoder];
    [e setComputePipelineState:pToBGRA];
    [e setTexture:s.yOut atIndex:0]; [e setTexture:s.uvOut atIndex:1]; [e setTexture:s.outBGRA atIndex:2];
    [e setBytes:&cp length:sizeof(cp) atIndex:0];
    [e dispatchThreadgroups:imgT threadsPerThreadgroup:tg];
    [e endEncoding];
    [cb2 commit];
    [cb2 waitUntilCompleted];

    size_t nPx = (size_t)s.srcW * s.srcH;
    outBgra8.resize(nPx * 4);
    [s.outBGRA getBytes:outBgra8.data() bytesPerRow:s.srcW * 4 fromRegion:MTLRegionMake2D(0,0,s.srcW,s.srcH) mipmapLevel:0];
    bgraBytesToFloatRgb(outBgra8.data(), s.srcW, s.srcH, outRgbFloat);
}

// ---- Suite 1 & 2 Metrics (512x512) ----
struct R176ROI { const char* name; int x, y, w, h; };
static const R176ROI kR176ROIs[] = {
    {"tarnished_helmet",       195, 170,  75,  70},
    {"tarnished_shoulders",    155, 235, 165,  95},
    {"tarnished_torso_tabard", 165, 325, 130, 135},
    {"sword_upper_blade",      265,  25, 115, 150},
    {"bg_upper_left_flowers",   20,  10, 150, 130},
    {"bg_upper_right_rock",    340,  10, 150, 110},
    {"bg_right_ground",        350, 220, 140, 140},
};

static void roiMetrics512(const float* cand, const float* refA, const float* blendAB, const float* r189Ref,
                          int x0, int y0, int x1, int y1,
                          double& eCandRgb, double& eCandY, double& eARgb, double& eAY,
                          double& madBlendRgb, double& madBlendY, double& madR189Rgb, double& madR189Y) {
    double sEC = 0, sECY = 0, sEA = 0, sEAY = 0; size_t cE = 0;
    double sMB = 0, sMBY = 0, sMR = 0, sMRY = 0; size_t cM = 0;
    for (int y = std::max(1, y0); y < std::min(R176_H - 1, y1); ++y) {
        for (int x = std::max(1, x0); x < std::min(R176_W - 1, x1); ++x) {
            size_t p = (size_t)y * R176_W + x;
            size_t pxp = (size_t)y * R176_W + (x + 1), pxm = (size_t)y * R176_W + (x - 1);
            size_t pyp = (size_t)(y + 1) * R176_W + x, pym = (size_t)(y - 1) * R176_W + x;
            for (int c = 0; c < 3; ++c) {
                float gx = cand[pxp*3 + c] - cand[pxm*3 + c];
                float gy = cand[pyp*3 + c] - cand[pym*3 + c];
                sEC += sqrt((double)gx*gx + (double)gy*gy);
                float ax = refA[pxp*3 + c] - refA[pxm*3 + c];
                float ay = refA[pyp*3 + c] - refA[pym*3 + c];
                sEA += sqrt((double)ax*ax + (double)ay*ay);
            }
            float ycx = rgbToY(cand[pxp*3], cand[pxp*3+1], cand[pxp*3+2]) - rgbToY(cand[pxm*3], cand[pxm*3+1], cand[pxm*3+2]);
            float ycy = rgbToY(cand[pyp*3], cand[pyp*3+1], cand[pyp*3+2]) - rgbToY(cand[pym*3], cand[pym*3+1], cand[pym*3+2]);
            sECY += sqrt((double)ycx*ycx + (double)ycy*ycy);
            float yax = rgbToY(refA[pxp*3], refA[pxp*3+1], refA[pxp*3+2]) - rgbToY(refA[pxm*3], refA[pxm*3+1], refA[pxm*3+2]);
            float yay = rgbToY(refA[pyp*3], refA[pyp*3+1], refA[pyp*3+2]) - rgbToY(refA[pym*3], refA[pym*3+1], refA[pym*3+2]);
            sEAY += sqrt((double)yax*yax + (double)yay*yay);
            ++cE;
        }
    }
    for (int y = y0; y < y1; ++y) {
        for (int x = x0; x < x1; ++x) {
            size_t p = ((size_t)y * R176_W + x) * 3;
            for (int c = 0; c < 3; ++c) {
                sMB += fabs((double)cand[p + c] - (double)blendAB[p + c]);
                if (r189Ref) sMR += fabs((double)cand[p + c] - (double)r189Ref[p + c]);
            }
            double yC = rgbToY(cand[p], cand[p+1], cand[p+2]);
            double yB = rgbToY(blendAB[p], blendAB[p+1], blendAB[p+2]);
            sMBY += fabs(yC - yB);
            if (r189Ref) {
                double yR = rgbToY(r189Ref[p], r189Ref[p+1], r189Ref[p+2]);
                sMRY += fabs(yC - yR);
            }
            ++cM;
        }
    }
    eCandRgb = cE ? sEC / (double)(cE * 3) : 0.0;
    eCandY   = cE ? sECY / (double)cE : 0.0;
    eARgb    = cE ? sEA / (double)(cE * 3) : 0.0;
    eAY      = cE ? sEAY / (double)cE : 0.0;
    madBlendRgb = cM ? sMB / (double)(cM * 3) : 0.0;
    madBlendY   = cM ? sMBY / (double)cM : 0.0;
    madR189Rgb  = (r189Ref && cM) ? sMR / (double)(cM * 3) : 0.0;
    madR189Y    = (r189Ref && cM) ? sMRY / (double)cM : 0.0;
}

static void evalR176Candidate(const char* label, const float* cand, const float* imgA,
                              const float* blendAB, const float* r189Ref) {
    printf("=== SUITE1_R176 candidate=%s ===\n", label);
    double fgVsARgb = 0, bgVsARgb = 0, fgVsAY = 0, bgVsAY = 0;
    double fgMbRgb = 0, bgMbRgb = 0, fgMbY = 0, bgMbY = 0;
    double fgMrRgb = 0, bgMrRgb = 0, fgMrY = 0, bgMrY = 0;
    for (int i = 0; i < 7; ++i) {
        R176ROI r = kR176ROIs[i];
        double eCR, eCY, eAR, eAY, mbR, mbY, mrR, mrY;
        roiMetrics512(cand, imgA, blendAB, r189Ref, r.x, r.y, r.x + r.w, r.y + r.h,
                      eCR, eCY, eAR, eAY, mbR, mbY, mrR, mrY);
        double vsAR = eCR / fmax(eAR, 1e-9);
        double vsAY = eCY / fmax(eAY, 1e-9);
        printf("R176_ROI cfg=%-16s roi=%-24s vsA_RGB=%.3f vsA_Y=%.3f madBlend_RGB=%.5f madBlend_Y=%.5f madR189_RGB=%.5f madR189_Y=%.5f\n",
               label, r.name, vsAR, vsAY, mbR, mbY, mrR, mrY);
        if (i < 4) { fgVsARgb += vsAR; fgVsAY += vsAY; fgMbRgb += mbR; fgMbY += mbY; fgMrRgb += mrR; fgMrY += mrY; }
        else       { bgVsARgb += vsAR; bgVsAY += vsAY; bgMbRgb += mbR; bgMbY += mbY; bgMrRgb += mrR; bgMrY += mrY; }
    }
    // Helmet peaks
    float prof[51] = {0};
    for (int x = 195; x <= 245; ++x) {
        double s = 0.0;
        for (int y = 185; y <= 220; ++y) {
            size_t idx = ((size_t)y * R176_W + x) * 3;
            s += rgbToY(cand[idx], cand[idx+1], cand[idx+2]);
        }
        prof[x - 195] = (float)(s / 36.0);
    }
    float maxL = 0; int maxX = 195, peaks = 0;
    for (int i = 0; i <= 50; ++i) if (prof[i] > maxL) { maxL = prof[i]; maxX = 195 + i; }
    for (int i = 1; i < 50; ++i) if (prof[i] >= prof[i - 1] && prof[i] >= prof[i + 1] && prof[i] >= 0.80f * maxL) ++peaks;

    // Sword upper blade horizontal profile peaks (x=265..379, y=25..174)
    float bProf[115] = {0};
    for (int x = 265; x < 380; ++x) {
        double s = 0.0;
        for (int y = 25; y < 175; ++y) {
            size_t idx = ((size_t)y * R176_W + x) * 3;
            s += rgbToY(cand[idx], cand[idx+1], cand[idx+2]);
        }
        bProf[x - 265] = (float)(s / 150.0);
    }
    float bMaxL = 0, bMinL = 1.0f; int bMaxX = 265, bPeaks = 0;
    for (int i = 0; i < 115; ++i) {
        if (bProf[i] > bMaxL) { bMaxL = bProf[i]; bMaxX = 265 + i; }
        if (bProf[i] < bMinL) bMinL = bProf[i];
    }
    float bThresh = bMinL + 0.80f * (bMaxL - bMinL);
    for (int i = 1; i < 114; ++i) if (bProf[i] >= bProf[i-1] && bProf[i] >= bProf[i+1] && bProf[i] >= bThresh) ++bPeaks;

    bool noBlur = (fgVsARgb / 4.0 >= 0.80 && bgVsARgb / 3.0 >= 0.80 && fgMbRgb / 4.0 > 0.005);
    printf("R176_SUMMARY cfg=%-16s fgEdgeRatio_RGB=%.4f bgEdgeRatio_RGB=%.4f fgEdgeRatio_Y=%.4f bgEdgeRatio_Y=%.4f fgMadBlend_RGB=%.5f fgMadBlend_Y=%.5f peakX=%d peakLuma=%.4f peaks=%d bladePeakX=%d bladeContrast=%.4f bladePeaks=%d antiBlur=%s\n",
           label, fgVsARgb/4.0, bgVsARgb/3.0, fgVsAY/4.0, bgVsAY/3.0,
           fgMbRgb/4.0, fgMbY/4.0, maxX, maxL, peaks, bMaxX, (double)(bMaxL - bMinL), bPeaks,
           noBlur ? "PASS_NO_BLUR_MASKING" : "BLUR_DETECTED");
}

static void shiftBGRA(const uint8_t* src, uint8_t* dst, float* rgbOut, int w, int h, int dx, int dy) {
    for (int y = 0; y < h; ++y) {
        int sy = clampi(y - dy, 0, h - 1);
        for (int x = 0; x < w; ++x) {
            int sx = clampi(x - dx, 0, w - 1);
            size_t sp = ((size_t)sy * w + sx) * 4, dp = ((size_t)y * w + x) * 4;
            dst[dp+0] = src[sp+0]; dst[dp+1] = src[sp+1]; dst[dp+2] = src[sp+2]; dst[dp+3] = 255;
            if (rgbOut) {
                size_t rp = ((size_t)y * w + x) * 3;
                rgbOut[rp+0] = src[sp+2]/255.0f; rgbOut[rp+1] = src[sp+1]/255.0f; rgbOut[rp+2] = src[sp+0]/255.0f;
            }
        }
    }
}

static void evalSlowPan(const char* cfg, int dx, int dy, const float* cand, const float* gt) {
    double sRgb = 0, sY = 0, sCbCr = 0; size_t cnt = 0;
    double eCR = 0, eGR = 0, eCY = 0, eGY = 0; size_t cE = 0;
    for (int y = 24; y < 488; ++y) {
        for (int x = 24; x < 488; ++x) {
            size_t p = ((size_t)y * R176_W + x) * 3;
            for (int c = 0; c < 3; ++c) sRgb += fabs((double)cand[p+c] - (double)gt[p+c]);
            float yC = rgbToY(cand[p], cand[p+1], cand[p+2]), yG = rgbToY(gt[p], gt[p+1], gt[p+2]);
            sY += fabs((double)yC - (double)yG);
            float cbC, crC, cbG, crG;
            rgbToCbCr(cand[p], cand[p+1], cand[p+2], cbC, crC);
            rgbToCbCr(gt[p], gt[p+1], gt[p+2], cbG, crG);
            sCbCr += 0.5 * (fabs((double)cbC - (double)cbG) + fabs((double)crC - (double)crG));
            ++cnt;

            size_t pxp = (size_t)y*R176_W + x + 1, pxm = (size_t)y*R176_W + x - 1;
            size_t pyp = (size_t)(y+1)*R176_W + x, pym = (size_t)(y-1)*R176_W + x;
            for (int c = 0; c < 3; ++c) {
                float gx = cand[pxp*3+c]-cand[pxm*3+c], gy = cand[pyp*3+c]-cand[pym*3+c];
                eCR += sqrt((double)gx*gx + (double)gy*gy);
                float ax = gt[pxp*3+c]-gt[pxm*3+c], ay = gt[pyp*3+c]-gt[pym*3+c];
                eGR += sqrt((double)ax*ax + (double)ay*ay);
            }
            float ycx = rgbToY(cand[pxp*3],cand[pxp*3+1],cand[pxp*3+2]) - rgbToY(cand[pxm*3],cand[pxm*3+1],cand[pxm*3+2]);
            float ycy = rgbToY(cand[pyp*3],cand[pyp*3+1],cand[pyp*3+2]) - rgbToY(cand[pym*3],cand[pym*3+1],cand[pym*3+2]);
            eCY += sqrt((double)ycx*ycx + (double)ycy*ycy);
            float ygx = rgbToY(gt[pxp*3],gt[pxp*3+1],gt[pxp*3+2]) - rgbToY(gt[pxm*3],gt[pxm*3+1],gt[pxm*3+2]);
            float ygy = rgbToY(gt[pyp*3],gt[pyp*3+1],gt[pyp*3+2]) - rgbToY(gt[pym*3],gt[pym*3+1],gt[pym*3+2]);
            eGY += sqrt((double)ygx*ygx + (double)ygy*ygy);
            ++cE;
        }
    }
    printf("SLOWPAN cfg=%-22s shift=(+%d,+%d) maeRGB=%.6f maeY=%.6f maeCbCr=%.6f edgeRatio_RGB=%.4f edgeRatio_Y=%.4f\n",
           cfg, dx, dy, sRgb/(double)(cnt*3), sY/(double)cnt, sCbCr/(double)cnt, eCR/fmax(eGR,1e-9), eCY/fmax(eGY,1e-9));
}

// ---- Suite 3 (R178/R179) ----
typedef enum { SEQ_BG_ONLY = 0, SEQ_THIN_FG_FAST = 1, SEQ_MIXED_BOUNDARY = 2 } SeqKind;
static void buildSyntheticFrame(SeqKind kind, float tFrame, float bgDx, float bgDy, float fgDx, float fgDy,
                                uint8_t* bgra8Out, float* rgbFloatOut, uint8_t* fgMaskOut) {
    const float bgOffX = tFrame * bgDx, bgOffY = tFrame * bgDy;
    const float fgX = 740.0f + tFrame * fgDx, fgY = 420.0f + tFrame * fgDy;
    const int fgW = (kind == SEQ_THIN_FG_FAST) ? 14 : 56;
    const int fgH = (kind == SEQ_THIN_FG_FAST) ? 140 : 88;
    for (int y = 0; y < PROD_H; ++y) {
        for (int x = 0; x < PROD_W; ++x) {
            size_t p = (size_t)y * PROD_W + x;
            float bx = (float)x - bgOffX, by = (float)y - bgOffY;
            float bgr = clamp01(0.14f + 0.08f * sinf(bx * 0.09f) * cosf(by * 0.07f) + 0.04f * sinf((bx + by) * 0.15f));
            float bgg = clamp01(0.17f + 0.08f * cosf(by * 0.08f) + 0.05f * sinf((bx - by) * 0.12f));
            float bgb = clamp01(0.20f + 0.07f * sinf((bx + by) * 0.06f) + 0.03f * cosf(bx * 0.19f));
            bool inFg = false;
            float r = bgr, g = bgg, b = bgb;
            if (kind != SEQ_BG_ONLY) {
                float lx = (float)x - fgX, ly = (float)y - fgY;
                if (lx >= 0.0f && lx < (float)fgW && ly >= 0.0f && ly < (float)fgH) {
                    inFg = true;
                    if (kind == SEQ_THIN_FG_FAST) {
                        float ridge = 1.0f - fabsf(lx - 0.5f * fgW) / (0.5f * fgW);
                        float sheen = 0.5f + 0.5f * sinf(ly * 0.18f + lx * 0.45f);
                        r = clamp01(0.42f + 0.38f * ridge + 0.12f * sheen);
                        g = clamp01(0.45f + 0.36f * ridge + 0.10f * sheen);
                        b = clamp01(0.50f + 0.35f * ridge + 0.08f * sheen);
                    } else {
                        bool isTrim = (lx < 5.0f || lx >= fgW - 5.0f || ly < 8.0f || (ly > 36.0f && ly < 46.0f));
                        float tex = 0.5f + 0.5f * sinf(lx * 0.35f) * cosf(ly * 0.25f);
                        if (isTrim) { r = clamp01(0.48f + 0.18f * tex); g = clamp01(0.46f + 0.16f * tex); b = clamp01(0.40f + 0.12f * tex); }
                        else        { r = clamp01(0.08f + 0.05f * tex); g = clamp01(0.09f + 0.05f * tex); b = clamp01(0.11f + 0.05f * tex); }
                    }
                }
            }
            uint8_t r8 = (uint8_t)lrintf(r * 255.0f), g8 = (uint8_t)lrintf(g * 255.0f), b8 = (uint8_t)lrintf(b * 255.0f);
            if (bgra8Out) { bgra8Out[p*4+0]=b8; bgra8Out[p*4+1]=g8; bgra8Out[p*4+2]=r8; bgra8Out[p*4+3]=255; }
            if (rgbFloatOut) { rgbFloatOut[p*3+0]=r8/255.0f; rgbFloatOut[p*3+1]=g8/255.0f; rgbFloatOut[p*3+2]=b8/255.0f; }
            if (fgMaskOut) fgMaskOut[p] = inFg ? 1 : 0;
        }
    }
}

struct ROIRect { int x0, y0, x1, y1; };
struct R178Metrics {
    double fullMae, fgMae, bgMae, disoccMae;
    double fullMaeY, fgMaeY, bgMaeY, disoccMaeY;
    double fullMaeCbCr, bgMaeCbCr;
    double edgeRatio, edgeRatioY;
};

static R178Metrics evaluateR178(const float* outImg, const float* truthImg, const uint8_t* maskA,
                                const uint8_t* maskB, const uint8_t* maskTruth, ROIRect roi) {
    R178Metrics m{};
    double fullSum = 0, fgSum = 0, bgSum = 0, disoccSum = 0;
    double fullYS = 0, fgYS = 0, bgYS = 0, disoccYS = 0;
    double fullCCS = 0, bgCCS = 0;
    size_t fullCnt = 0, fgCnt = 0, bgCnt = 0, disoccCnt = 0, bgPxCnt = 0;
    for (int y = 0; y < PROD_H; ++y) {
        for (int x = 0; x < PROD_W; ++x) {
            size_t idx = (size_t)y * PROD_W + x;
            bool inRoi = (x >= roi.x0 && x < roi.x1 && y >= roi.y0 && y < roi.y1);
            bool isFg = (maskTruth[idx] != 0) || (maskA[idx] != 0) || (maskB[idx] != 0);
            bool isDisocc = (maskTruth[idx] != 0) && (maskA[idx] == 0 || maskB[idx] == 0);
            for (int c = 0; c < 3; ++c) {
                double e = fabs((double)outImg[idx*3+c] - (double)truthImg[idx*3+c]);
                fullSum += e; ++fullCnt;
                if (inRoi) {
                    if (isFg) { fgSum += e; ++fgCnt; }
                    else      { bgSum += e; ++bgCnt; }
                    if (isDisocc) { disoccSum += e; ++disoccCnt; }
                }
            }
            float yO = rgbToY(outImg[idx*3], outImg[idx*3+1], outImg[idx*3+2]);
            float yT = rgbToY(truthImg[idx*3], truthImg[idx*3+1], truthImg[idx*3+2]);
            double eY = fabs((double)yO - (double)yT);
            float cbO, crO, cbT, crT;
            rgbToCbCr(outImg[idx*3], outImg[idx*3+1], outImg[idx*3+2], cbO, crO);
            rgbToCbCr(truthImg[idx*3], truthImg[idx*3+1], truthImg[idx*3+2], cbT, crT);
            double eCC = 0.5 * (fabs((double)cbO - (double)cbT) + fabs((double)crO - (double)crT));
            fullYS += eY; fullCCS += eCC;
            if (inRoi) {
                if (isFg) fgYS += eY;
                else { bgYS += eY; bgCCS += eCC; ++bgPxCnt; }
                if (isDisocc) disoccYS += eY;
            }
        }
    }
    m.fullMae = fullSum / (double)fullCnt;
    m.fgMae   = fgCnt ? (fgSum / (double)fgCnt) : 0.0;
    m.bgMae   = bgCnt ? (bgSum / (double)bgCnt) : 0.0;
    m.disoccMae = disoccCnt ? (disoccSum / (double)disoccCnt) : m.fgMae;
    size_t nPx = (size_t)PROD_W * PROD_H;
    m.fullMaeY = fullYS / (double)nPx;
    m.fgMaeY   = fgCnt ? (fgYS / (double)(fgCnt / 3)) : 0.0;
    m.bgMaeY   = bgPxCnt ? (bgYS / (double)bgPxCnt) : 0.0;
    m.disoccMaeY = disoccCnt ? (disoccYS / (double)(disoccCnt / 3)) : m.fgMaeY;
    m.fullMaeCbCr = fullCCS / (double)nPx;
    m.bgMaeCbCr   = bgPxCnt ? (bgCCS / (double)bgPxCnt) : 0.0;

    double eOR = 0, eTR = 0, eOY = 0, eTY = 0; size_t cE = 0;
    for (int y = std::max(1, roi.y0); y < std::min(PROD_H - 1, roi.y1); ++y) {
        for (int x = std::max(1, roi.x0); x < std::min(PROD_W - 1, roi.x1); ++x) {
            size_t pxp = (size_t)y*PROD_W + x + 1, pxm = (size_t)y*PROD_W + x - 1;
            size_t pyp = (size_t)(y+1)*PROD_W + x, pym = (size_t)(y-1)*PROD_W + x;
            for (int c = 0; c < 3; ++c) {
                float gx = outImg[pxp*3+c]-outImg[pxm*3+c], gy = outImg[pyp*3+c]-outImg[pym*3+c];
                eOR += sqrt((double)gx*gx + (double)gy*gy);
                float tx = truthImg[pxp*3+c]-truthImg[pxm*3+c], ty = truthImg[pyp*3+c]-truthImg[pym*3+c];
                eTR += sqrt((double)tx*tx + (double)ty*ty);
            }
            float yox = rgbToY(outImg[pxp*3],outImg[pxp*3+1],outImg[pxp*3+2]) - rgbToY(outImg[pxm*3],outImg[pxm*3+1],outImg[pxm*3+2]);
            float yoy = rgbToY(outImg[pyp*3],outImg[pyp*3+1],outImg[pyp*3+2]) - rgbToY(outImg[pym*3],outImg[pym*3+1],outImg[pym*3+2]);
            eOY += sqrt((double)yox*yox + (double)yoy*yoy);
            float ytx = rgbToY(truthImg[pxp*3],truthImg[pxp*3+1],truthImg[pxp*3+2]) - rgbToY(truthImg[pxm*3],truthImg[pxm*3+1],truthImg[pxm*3+2]);
            float yty = rgbToY(truthImg[pyp*3],truthImg[pyp*3+1],truthImg[pyp*3+2]) - rgbToY(truthImg[pym*3],truthImg[pym*3+1],truthImg[pym*3+2]);
            eTY += sqrt((double)ytx*ytx + (double)yty*yty);
            ++cE;
        }
    }
    m.edgeRatio  = eOR / fmax(eTR, 1e-9);
    m.edgeRatioY = eOY / fmax(eTY, 1e-9);
    return m;
}

// ---- Suite 4 Helpers ----
static void evalIdentityR204(const char* cfg, const std::vector<float>& outRgb, const std::vector<float>& gtRgb) {
    size_t nPx = (size_t)PROD_W * PROD_H;
    double fullSum = 0, fullYSum = 0, maxErr = 0, lbSum = 0, lbMax = 0, hudSum = 0;
    size_t lbCnt = 0, hudCnt = 0;
    for (int y = 0; y < PROD_H; ++y) {
        bool isLb = (y < 96 || y >= PROD_H - 96);
        for (int x = 0; x < PROD_W; ++x) {
            bool isHud = ((x >= 78 && x <= 382 && y >= 128 && y <= 214) ||
                          (x >= 705 && x <= 765 && y >= 448 && y <= 508) ||
                          (x >= 1098 && x <= 1382 && y >= 808 && y <= 832));
            size_t idx = ((size_t)y * PROD_W + x) * 3;
            for (int ch = 0; ch < 3; ++ch) {
                double e = fabs((double)outRgb[idx + ch] - (double)gtRgb[idx + ch]);
                fullSum += e; maxErr = std::max(maxErr, e);
                if (isLb) { double av = fabs((double)outRgb[idx + ch]); lbSum += av; lbMax = std::max(lbMax, av); ++lbCnt; }
                if (isHud) { hudSum += e; ++hudCnt; }
            }
            fullYSum += fabs((double)rgbToY(outRgb[idx], outRgb[idx+1], outRgb[idx+2]) -
                             (double)rgbToY(gtRgb[idx], gtRgb[idx+1], gtRgb[idx+2]));
        }
    }
    printf("IDENTITY_R204 cfg=%-22s fullRGB_MAE=%.6f lumaY_MAE=%.6f maxChErr=%.6f (%.2f/255) lboxLift_mean=%.6f lboxLift_max=%.6f hud_MAE=%.6f\n",
           cfg, fullSum / (double)(nPx * 3), fullYSum / (double)nPx, maxErr, maxErr * 255.0,
           lbSum / (double)lbCnt, lbMax, hudSum / (double)hudCnt);
}

static void evalIdentityR197(const char* cfg, const std::vector<uint8_t>& out8, const std::vector<uint8_t>& gt8) {
    size_t nPx = (size_t)PROD_W * PROD_H;
    double maeSum = 0, lumaYSum = 0, lboxSum = 0, hudSum = 0, gradSum = 0;
    int maxChErr = 0, lboxMax = 0, gradMax = 0;
    size_t lboxCnt = 0, hudCnt = 0, gradCnt = 0;
    for (int y = 0; y < PROD_H; ++y) {
        for (int x = 0; x < PROD_W; ++x) {
            size_t pIdx = ((size_t)y * PROD_W + x) * 4;
            for (int ch = 0; ch < 3; ++ch) {
                int d = abs((int)out8[pIdx + ch] - (int)gt8[pIdx + ch]);
                if (d > maxChErr) maxChErr = d;
                maeSum += d / 255.0;
                if (y < 60 || y >= PROD_H - 60) { lboxSum += d / 255.0; if (out8[pIdx + ch] > lboxMax) lboxMax = out8[pIdx + ch]; ++lboxCnt; }
                if (y >= 100 && y < 130 && x >= 100 && x < 500) { hudSum += d / 255.0; ++hudCnt; }
                if (y >= 150 && y < PROD_H - 64) { gradSum += d / 255.0; if (d > gradMax) gradMax = d; ++gradCnt; }
            }
            float yO = rgbToY(out8[pIdx+2]/255.0f, out8[pIdx+1]/255.0f, out8[pIdx]/255.0f);
            float yG = rgbToY(gt8[pIdx+2]/255.0f,  gt8[pIdx+1]/255.0f,  gt8[pIdx]/255.0f);
            lumaYSum += fabs((double)yO - (double)yG);
        }
    }
    printf("IDENTITY_R197 cfg=%-22s fullRGB_MAE=%.6f lumaY_MAE=%.6f maxChErr=%d/255 lboxAllMax=%d/255 lboxAllMAE=%.6f hudEdgeMAE=%.6f gradMAE=%.6f gradMaxErr=%d/255\n",
           cfg, maeSum / (double)(nPx * 3), lumaYSum / (double)nPx, maxChErr, lboxMax,
           lboxSum / (double)lboxCnt, hudSum / (double)hudCnt, gradSum / (double)gradCnt, gradMax);
}

static void evalAuthenticROI(const char* tag, const char* cfg, const std::vector<float>& cand,
                             const std::vector<float>& imgA, const std::vector<float>& imgB,
                             const std::vector<float>* r189Ref, int rx, int ry, int rw, int rh) {
    size_t ovCnt = 0, tot = (size_t)rw * rh;
    double maxChErr = 0, maeBlend = 0, maeR189 = 0;
    double eC = 0, eA = 0; size_t cE = 0;
    for (int y = ry; y < ry + rh; ++y) {
        for (int x = rx; x < rx + rw; ++x) {
            size_t idx = ((size_t)y * PROD_W + x) * 3;
            double maxOvPx = 0;
            for (int c = 0; c < 3; ++c) {
                float a = imgA[idx+c], b = imgB[idx+c], m = cand[idx+c];
                float lo = fminf(a, b), hi = fmaxf(a, b);
                double ov = fmax(0.0, fmax((double)m - hi, (double)lo - m));
                maxOvPx = fmax(maxOvPx, ov);
                double diffBlend = fabs((double)m - 0.5 * ((double)a + (double)b));
                maxChErr = fmax(maxChErr, diffBlend);
                maeBlend += diffBlend;
                if (r189Ref) maeR189 += fabs((double)m - (double)(*r189Ref)[idx+c]);
            }
            if (maxOvPx > 0.02) ++ovCnt;
            if (x > rx && x < rx + rw - 1 && y > ry && y < ry + rh - 1) {
                size_t pxp = (size_t)y*PROD_W + x + 1, pxm = (size_t)y*PROD_W + x - 1;
                size_t pyp = (size_t)(y+1)*PROD_W + x, pym = (size_t)(y-1)*PROD_W + x;
                for (int c = 0; c < 3; ++c) {
                    float gx = cand[pxp*3+c]-cand[pxm*3+c], gy = cand[pyp*3+c]-cand[pym*3+c];
                    eC += sqrt((double)gx*gx + (double)gy*gy);
                    float ax = imgA[pxp*3+c]-imgA[pxm*3+c], ay = imgA[pyp*3+c]-imgA[pym*3+c];
                    eA += sqrt((double)ax*ax + (double)ay*ay);
                }
                ++cE;
            }
        }
    }
    printf("%s cfg=%-22s ov_gt_0.02=%.2f%% edgeRatio=%.4f maxChErr_vsBlend=%.4f (%.1f/255) maeVsBlend=%.6f maeVsR189=%.6f\n",
           tag, cfg, 100.0 * (double)ovCnt / (double)tot, eC / fmax(eA, 1e-9),
           maxChErr, maxChErr * 255.0, maeBlend / (double)(tot * 3),
           r189Ref ? (maeR189 / (double)(tot * 3)) : 0.0);
}

int main(int argc, const char* argv[]) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> q = [dev newCommandQueue];
        NSError* err = nil;

        id<MTLLibrary> convLib = loadConvShaderLibrary(dev, argv[0], &err);
        if (!convLib) { fprintf(stderr, "Failed to load r212_color_conv.metal: %s\n", err.localizedDescription.UTF8String); return 1; }
        id<MTLComputePipelineState> pTo420  = [dev newComputePipelineStateWithFunction:[convLib newFunctionWithName:@"bgra8To420v"] error:&err];
        id<MTLComputePipelineState> pToBGRA = [dev newComputePipelineStateWithFunction:[convLib newFunctionWithName:@"ycbcr420vToBgra8"] error:&err];

        id<MTLLibrary> r189Lib = [dev newLibraryWithSource:kR189OptimizedKernelSource options:nil error:&err];
        if (!r189Lib) { fprintf(stderr, "Failed to compile R189 kernels: %s\n", err.localizedDescription.UTF8String); return 1; }
        R189Pipelines r189P = {
            [dev newComputePipelineStateWithFunction:[r189Lib newFunctionWithName:@"r110Downsample"] error:&err],
            [dev newComputePipelineStateWithFunction:[r189Lib newFunctionWithName:@"r110CoarseMatch"] error:&err],
            [dev newComputePipelineStateWithFunction:[r189Lib newFunctionWithName:@"r110FineRefine"] error:&err],
            [dev newComputePipelineStateWithFunction:[r189Lib newFunctionWithName:@"r110Propagate"] error:&err],
            [dev newComputePipelineStateWithFunction:[r189Lib newFunctionWithName:@"r110Upsample"] error:&err],
            [dev newComputePipelineStateWithFunction:[r189Lib newFunctionWithName:@"r108Prepare"] error:&err],
        };

        // =========================================================================
        // SUITE 1: Authentic R176 (512x512 Native 1.0x)
        // =========================================================================
        const size_t sz512 = (size_t)R176_W * R176_H * 4;
        std::vector<uint8_t> bgraA(sz512), bgraB(sz512), out8_512;
        char pathA[512], pathB[512];
        snprintf(pathA, sizeof(pathA), "%s/A.BGRA8Unorm.raw", kR176Dir);
        snprintf(pathB, sizeof(pathB), "%s/B.BGRA8Unorm.raw", kR176Dir);
        FILE* fa = fopen(pathA, "rb"); FILE* fb = fopen(pathB, "rb");
        if (!fa || !fb) { fprintf(stderr, "Failed to open R176 raw files\n"); return 1; }
        fread(bgraA.data(), 1, sz512, fa); fclose(fa);
        fread(bgraB.data(), 1, sz512, fb); fclose(fb);

        std::vector<float> imgA512, imgB512, blendAB512(R176_W * R176_H * 3);
        bgraBytesToFloatRgb(bgraA.data(), R176_W, R176_H, imgA512);
        bgraBytesToFloatRgb(bgraB.data(), R176_W, R176_H, imgB512);
        for (size_t i = 0; i < blendAB512.size(); ++i) blendAB512[i] = 0.5f * (imgA512[i] + imgB512[i]);

        id<MTLTexture> srcA512 = makeTex(dev, MTLPixelFormatBGRA8Unorm, R176_W, R176_H, MTLStorageModeShared, MTLTextureUsageShaderRead);
        id<MTLTexture> srcB512 = makeTex(dev, MTLPixelFormatBGRA8Unorm, R176_W, R176_H, MTLStorageModeShared, MTLTextureUsageShaderRead);
        [srcA512 replaceRegion:MTLRegionMake2D(0,0,R176_W,R176_H) mipmapLevel:0 withBytes:bgraA.data() bytesPerRow:R176_W*4];
        [srcB512 replaceRegion:MTLRegionMake2D(0,0,R176_W,R176_H) mipmapLevel:0 withBytes:bgraB.data() bytesPerRow:R176_W*4];

        R189Session r189_512;
        initR189Session(dev, R176_W, R176_H, r189_512);
        primeR189Session(q, r189P, r189_512, srcA512);
        std::vector<float> r189R176; std::vector<uint8_t> r189R176_8;
        runR189Pair(q, r189P, r189_512, srcA512, srcB512, false, r189R176, &r189R176_8);

        VTSession vt512;
        initVTSession(dev, R176_W, R176_H, R176_W, R176_H, vt512);
        std::vector<float> convA512, convR189_512, vt512Rgb;
        runConvOnly(q, pTo420, pToBGRA, vt512, srcA512, out8_512, convA512);

        id<MTLTexture> r189Tex512 = makeTex(dev, MTLPixelFormatBGRA8Unorm, R176_W, R176_H, MTLStorageModeShared, MTLTextureUsageShaderRead);
        [r189Tex512 replaceRegion:MTLRegionMake2D(0,0,R176_W,R176_H) mipmapLevel:0 withBytes:r189R176_8.data() bytesPerRow:R176_W*4];
        runConvOnly(q, pTo420, pToBGRA, vt512, r189Tex512, out8_512, convR189_512);

        runVTPair(q, pTo420, pToBGRA, vt512, srcA512, srcB512, 0, out8_512, vt512Rgb);

        evalR176Candidate("linear_blend",   blendAB512.data(), imgA512.data(), blendAB512.data(), r189R176.data());
        evalR176Candidate("R189",           r189R176.data(),   imgA512.data(), blendAB512.data(), r189R176.data());
        evalR176Candidate("CONV_ONLY(A)",   convA512.data(),   imgA512.data(), blendAB512.data(), r189R176.data());
        evalR176Candidate("CONV_ONLY(R189)",convR189_512.data(),imgA512.data(), blendAB512.data(), r189R176.data());
        evalR176Candidate("VT_FULLRES",     vt512Rgb.data(),   imgA512.data(), blendAB512.data(), r189R176.data());

        // =========================================================================
        // SUITE 2: R205 Slow-Pan Sweep (512x512 Native 1.0x, ROI [24..488])
        // =========================================================================
        printf("\n=== SUITE2_R205_SLOWPAN ===\n");
        struct ShiftSpec { int dx, dy; };
        const ShiftSpec shifts[] = {{2, 0}, {2, 2}, {4, 0}, {4, 2}, {8, 4}};
        std::vector<uint8_t> shB_bgra(sz512), shM_bgra(sz512);
        std::vector<float> shB_rgb, shM_rgb, r189Sp, convMgtSp, vtSp;
        id<MTLTexture> srcMgt512 = makeTex(dev, MTLPixelFormatBGRA8Unorm, R176_W, R176_H, MTLStorageModeShared, MTLTextureUsageShaderRead);
        for (const auto& sp : shifts) {
            shiftBGRA(bgraA.data(), shB_bgra.data(), shB_rgb.data(), R176_W, R176_H, sp.dx, sp.dy);
            shiftBGRA(bgraA.data(), shM_bgra.data(), shM_rgb.data(), R176_W, R176_H, sp.dx / 2, sp.dy / 2);
            shM_rgb.resize(R176_W * R176_H * 3);
            bgraBytesToFloatRgb(shM_bgra.data(), R176_W, R176_H, shM_rgb);
            [srcB512 replaceRegion:MTLRegionMake2D(0,0,R176_W,R176_H) mipmapLevel:0 withBytes:shB_bgra.data() bytesPerRow:R176_W*4];
            [srcMgt512 replaceRegion:MTLRegionMake2D(0,0,R176_W,R176_H) mipmapLevel:0 withBytes:shM_bgra.data() bytesPerRow:R176_W*4];

            R189Session r189SpSess;
            initR189Session(dev, R176_W, R176_H, r189SpSess);
            primeR189Session(q, r189P, r189SpSess, srcA512);
            runR189Pair(q, r189P, r189SpSess, srcA512, srcB512, false, r189Sp);
            runConvOnly(q, pTo420, pToBGRA, vt512, srcMgt512, out8_512, convMgtSp);
            runVTPair(q, pTo420, pToBGRA, vt512, srcA512, srcB512, 0, out8_512, vtSp);

            evalSlowPan("R189",               sp.dx, sp.dy, r189Sp.data(),    shM_rgb.data());
            evalSlowPan("CONV_ONLY(M_gt)",    sp.dx, sp.dy, convMgtSp.data(), shM_rgb.data());
            evalSlowPan("VT_FULLRES",         sp.dx, sp.dy, vtSp.data(),      shM_rgb.data());
            evalSlowPan("VT_vs_CONV(M_gt)",   sp.dx, sp.dy, vtSp.data(),      convMgtSp.data());
        }
        endVTSession(vt512);

        // =========================================================================
        // SUITE 3: Controlled R178/R179 (1470x956 -> 1472x960, Step-2 & Step-3)
        // =========================================================================
        printf("\n=== SUITE3_R178_R179 ===\n");
        printf("R212_DARK_FG_SYNTHETIC_STATUS = NOT_IN_CORPUS\n");
        const size_t nPx = (size_t)PROD_W * PROD_H;
        std::vector<uint8_t> bgra(nPx * 4), truthBgra(nPx * 4), out8Prod;
        std::vector<float> frames[NUM_FRAMES], truthRgb(nPx * 3), outRgbProd, convMgtProd;
        std::vector<uint8_t> masks[NUM_FRAMES], truthMask(nPx);
        id<MTLTexture> srcTex[NUM_FRAMES];
        for (int i = 0; i < NUM_FRAMES; ++i) srcTex[i] = makeTex(dev, MTLPixelFormatBGRA8Unorm, PROD_W, PROD_H, MTLStorageModeShared, MTLTextureUsageShaderRead);
        id<MTLTexture> truthTex = makeTex(dev, MTLPixelFormatBGRA8Unorm, PROD_W, PROD_H, MTLStorageModeShared, MTLTextureUsageShaderRead);

        R189Session r189Prod;
        initR189Session(dev, PROD_W, PROD_H, r189Prod);

        struct SeqSpec { SeqKind kind; const char* name; float bgDx, bgDy, fgDx, fgDy; };
        const SeqSpec specs[] = {
            {SEQ_BG_ONLY,        "bg_only",        3.0f, 1.0f,   0.0f,  0.0f},
            {SEQ_THIN_FG_FAST,   "thin_fg_fast",   3.0f, 1.0f, -18.0f, -4.0f},
            {SEQ_MIXED_BOUNDARY, "mixed_boundary", 3.0f, 1.0f, -20.0f, -4.0f},
        };
        for (const auto& sp : specs) {
            for (int i = 0; i < NUM_FRAMES; ++i) {
                frames[i].resize(nPx * 3); masks[i].resize(nPx);
                buildSyntheticFrame(sp.kind, (float)i, sp.bgDx, sp.bgDy, sp.fgDx, sp.fgDy,
                                    bgra.data(), frames[i].data(), masks[i].data());
                [srcTex[i] replaceRegion:MTLRegionMake2D(0,0,PROD_W,PROD_H) mipmapLevel:0 withBytes:bgra.data() bytesPerRow:PROD_W*4];
            }

            VTSession vtProd;
            initVTSession(dev, PROD_W, PROD_H, VT_PROD_W, VT_PROD_H, vtProd);
            primeR189Session(q, r189P, r189Prod, srcTex[0]);
            R178Metrics mR189[2] = {}, mConv[2] = {}, mVT[2] = {}, mVTvsConv[2] = {};

            for (int i = 1; i < NUM_FRAMES; ++i) {
                std::vector<float> r189Out;
                runR189Pair(q, r189P, r189Prod, srcTex[i - 1], srcTex[i], false, r189Out);
                runVTPair(q, pTo420, pToBGRA, vtProd, srcTex[i - 1], srcTex[i], i - 1, out8Prod, outRgbProd);

                if (i == 2 || i == 3) {
                    int sIdx = i - 2;
                    float tMid = (float)i - 0.5f;
                    buildSyntheticFrame(sp.kind, tMid, sp.bgDx, sp.bgDy, sp.fgDx, sp.fgDy,
                                        truthBgra.data(), truthRgb.data(), truthMask.data());
                    [truthTex replaceRegion:MTLRegionMake2D(0,0,PROD_W,PROD_H) mipmapLevel:0 withBytes:truthBgra.data() bytesPerRow:PROD_W*4];
                    runConvOnly(q, pTo420, pToBGRA, vtProd, truthTex, out8Prod, convMgtProd);

                    int fgXMid = (int)roundf(740.0f + tMid * sp.fgDx);
                    int fgYMid = (int)roundf(420.0f + tMid * sp.fgDy);
                    ROIRect roi = {
                        sp.kind == SEQ_BG_ONLY ? 500 : fgXMid - 24,
                        sp.kind == SEQ_BG_ONLY ? 300 : fgYMid - 24,
                        sp.kind == SEQ_BG_ONLY ? 900 : fgXMid + 80,
                        sp.kind == SEQ_BG_ONLY ? 650 : fgYMid + 164,
                    };
                    mR189[sIdx]     = evaluateR178(r189Out.data(),   truthRgb.data(), masks[i-1].data(), masks[i].data(), truthMask.data(), roi);
                    mConv[sIdx]     = evaluateR178(convMgtProd.data(), truthRgb.data(), masks[i-1].data(), masks[i].data(), truthMask.data(), roi);
                    mVT[sIdx]       = evaluateR178(outRgbProd.data(), truthRgb.data(), masks[i-1].data(), masks[i].data(), truthMask.data(), roi);
                    mVTvsConv[sIdx] = evaluateR178(outRgbProd.data(), convMgtProd.data(), masks[i-1].data(), masks[i].data(), truthMask.data(), roi);

                    auto prn = [&](const char* cfg, const R178Metrics& m) {
                        printf("R178 seq=%-14s step=%d cfg=%-18s fullMAE=%.6f fgMAE=%.6f bgMAE=%.6f disoccMAE=%.6f fullY=%.6f fgY=%.6f bgY=%.6f disoccY=%.6f bgCbCr=%.6f edgeRatio=%.4f edgeRatioY=%.4f\n",
                               sp.name, i, cfg, m.fullMae, m.fgMae, m.bgMae, m.disoccMae,
                               m.fullMaeY, m.fgMaeY, m.bgMaeY, m.disoccMaeY, m.bgMaeCbCr, m.edgeRatio, m.edgeRatioY);
                    };
                    prn("R189", mR189[sIdx]);
                    prn("CONV_ONLY(M_gt)", mConv[sIdx]);
                    prn("VT_FULLRES", mVT[sIdx]);
                    prn("VT_vs_CONV(M_gt)", mVTvsConv[sIdx]);
                }
            }
            auto prnCont = [&](const char* cfg, const R178Metrics m[2]) {
                printf("R178_CONT seq=%-14s cfg=%-18s d_fgMAE=%.6f d_bgMAE=%.6f d_disoccMAE=%.6f d_edgeRatio=%.4f\n",
                       sp.name, cfg, fabs(m[1].fgMae - m[0].fgMae), fabs(m[1].bgMae - m[0].bgMae),
                       fabs(m[1].disoccMae - m[0].disoccMae), fabs(m[1].edgeRatio - m[0].edgeRatio));
            };
            prnCont("R189", mR189);
            prnCont("CONV_ONLY(M_gt)", mConv);
            prnCont("VT_FULLRES", mVT);
            endVTSession(vtProd);
        }

        // =========================================================================
        // SUITE 4A & 4B: Static A==B Identity & HUD/Letterbox RGB Box Copy (1470x956)
        // =========================================================================
        printf("\n=== SUITE4_STATIC_IDENTITY_AND_HUD ===\n");
        VTSession vtProd;
        initVTSession(dev, PROD_W, PROD_H, VT_PROD_W, VT_PROD_H, vtProd);

        // 4A: R204 Static A==B
        std::vector<float> gtRgb(nPx * 3, 0.0f);
        std::fill(bgra.begin(), bgra.end(), 0);
        for (int y = 0; y < PROD_H; ++y) {
            bool isLbox = (y < 96 || y >= PROD_H - 96);
            for (int x = 0; x < PROD_W; ++x) {
                float r = 0, g = 0, b = 0;
                if (!isLbox) {
                    float u = (float)x / (float)PROD_W, v = (float)(y - 96) / (float)(PROD_H - 192);
                    r = 0.10f + 0.65f * u; g = 0.08f + 0.60f * v;
                    b = 0.15f + 0.50f * (0.5f + 0.5f * sinf(u * 18.0f) * cosf(v * 14.0f));
                    bool hudBorder = ((x >= 80 && x <= 380 && (y == 130 || y == 131 || y == 210 || y == 211)) ||
                                      (y >= 130 && y <= 211 && (x == 80 || x == 81 || x == 379 || x == 380)));
                    bool hudBar = (x >= 96 && x < 300 && y >= 150 && y < 166);
                    bool hudBar2 = (x >= 96 && x < 240 && y >= 176 && y < 192);
                    bool hudCross = ((x == 735 && y >= 450 && y <= 506) || (y == 478 && x >= 707 && x <= 763));
                    bool hudTicks = (y >= 810 && y < 830 && (x >= 1100 && x < 1380) && ((x % 6) < 2));
                    if (hudBorder || hudCross) { r = 1.0f; g = 1.0f; b = 1.0f; }
                    else if (hudBar) { r = 0.92f; g = 0.18f; b = 0.14f; }
                    else if (hudBar2) { r = 0.12f; g = 0.88f; b = 0.62f; }
                    else if (hudTicks) { r = 0.98f; g = 0.92f; b = 0.45f; }
                }
                uint8_t r8 = (uint8_t)lrintf(clamp01(r)*255.0f), g8 = (uint8_t)lrintf(clamp01(g)*255.0f), b8 = (uint8_t)lrintf(clamp01(b)*255.0f);
                size_t idx = (size_t)y * PROD_W + x;
                bgra[idx*4+0]=b8; bgra[idx*4+1]=g8; bgra[idx*4+2]=r8; bgra[idx*4+3]=255;
                gtRgb[idx*3+0]=r8/255.0f; gtRgb[idx*3+1]=g8/255.0f; gtRgb[idx*3+2]=b8/255.0f;
            }
        }
        [srcTex[0] replaceRegion:MTLRegionMake2D(0,0,PROD_W,PROD_H) mipmapLevel:0 withBytes:bgra.data() bytesPerRow:PROD_W*4];
        {
            std::vector<float> r189Id, convId, vtId, vtBoxCopy;
            primeR189Session(q, r189P, r189Prod, srcTex[0]);
            runR189Pair(q, r189P, r189Prod, srcTex[0], srcTex[0], false, r189Id);
            runConvOnly(q, pTo420, pToBGRA, vtProd, srcTex[0], out8Prod, convId);
            runVTPair(q, pTo420, pToBGRA, vtProd, srcTex[0], srcTex[0], 0, out8Prod, vtId);
            vtBoxCopy = vtId;
            for (int y = 0; y < PROD_H; ++y) {
                bool isLb = (y < 96 || y >= PROD_H - 96);
                for (int x = 0; x < PROD_W; ++x) {
                    bool isHud = ((x >= 78 && x <= 382 && y >= 128 && y <= 214) ||
                                  (x >= 705 && x <= 765 && y >= 448 && y <= 508) ||
                                  (x >= 1098 && x <= 1382 && y >= 808 && y <= 832));
                    if (isLb || isHud) {
                        size_t idx = ((size_t)y * PROD_W + x) * 3;
                        vtBoxCopy[idx+0] = gtRgb[idx+0]; vtBoxCopy[idx+1] = gtRgb[idx+1]; vtBoxCopy[idx+2] = gtRgb[idx+2];
                    }
                }
            }
            evalIdentityR204("R189",                 r189Id,    gtRgb);
            evalIdentityR204("CONV_ONLY",            convId,    gtRgb);
            evalIdentityR204("VT_FULLRES",           vtId,      gtRgb);
            evalIdentityR204("VT_FULLRES+RGB_COPY",  vtBoxCopy, gtRgb);
        }

        // 4B: R197 Sharp 8px HUD-Edge Static A==B
        for (int y = 0; y < PROD_H; ++y) {
            for (int x = 0; x < PROD_W; ++x) {
                size_t pIdx = ((size_t)y * PROD_W + x) * 4;
                uint8_t b = 0, g = 0, r = 0;
                if (y < 60 || y >= PROD_H - 60) { r = g = b = 0; }
                else if (y >= 100 && y < 130 && x >= 100 && x < 500) {
                    if ((x / 8) % 2 == 0) { b = 20; g = 20; r = 20; }
                    else if (x < 230) { b = 40; g = 200; r = 240; }
                    else if (x < 360) { b = 30; g = 30; r = 220; }
                    else { b = 235; g = 235; r = 235; }
                } else {
                    r = (uint8_t)((x * 255) / PROD_W);
                    g = (uint8_t)((y * 255) / PROD_H);
                    b = (uint8_t)(((x + y) * 127) / (PROD_W + PROD_H));
                }
                bgra[pIdx+0]=b; bgra[pIdx+1]=g; bgra[pIdx+2]=r; bgra[pIdx+3]=255;
            }
        }
        [srcTex[0] replaceRegion:MTLRegionMake2D(0,0,PROD_W,PROD_H) mipmapLevel:0 withBytes:bgra.data() bytesPerRow:PROD_W*4];
        {
            std::vector<float> tmpRgb;
            std::vector<uint8_t> r189_8, conv_8, vt_8, vtCopy_8;
            primeR189Session(q, r189P, r189Prod, srcTex[0]);
            runR189Pair(q, r189P, r189Prod, srcTex[0], srcTex[0], false, tmpRgb, &r189_8);
            runConvOnly(q, pTo420, pToBGRA, vtProd, srcTex[0], conv_8, tmpRgb);
            runVTPair(q, pTo420, pToBGRA, vtProd, srcTex[0], srcTex[0], 0, vt_8, tmpRgb);
            vtCopy_8 = vt_8;
            for (int y = 0; y < PROD_H; ++y) {
                bool isLb = (y < 60 || y >= PROD_H - 60);
                for (int x = 0; x < PROD_W; ++x) {
                    bool isHud = (y >= 98 && y < 132 && x >= 98 && x < 502);
                    if (isLb || isHud) {
                        size_t pIdx = ((size_t)y * PROD_W + x) * 4;
                        vtCopy_8[pIdx+0]=bgra[pIdx+0]; vtCopy_8[pIdx+1]=bgra[pIdx+1]; vtCopy_8[pIdx+2]=bgra[pIdx+2];
                    }
                }
            }
            evalIdentityR197("R189",                r189_8,   bgra);
            evalIdentityR197("CONV_ONLY",           conv_8,   bgra);
            evalIdentityR197("VT_FULLRES",          vt_8,     bgra);
            evalIdentityR197("VT_FULLRES+RGB_COPY", vtCopy_8, bgra);
        }

        // =========================================================================
        // SUITE 4C: Authentic R184 Souls (164x38 @ 1273,838) & R114 compass_top (325x60 @ 575,135)
        // =========================================================================
        printf("\n=== SUITE4C_AUTHENTIC_R184_SOULS_AND_R114_COMPASS ===\n");
        std::vector<uint8_t> r114A_8, r114B_8;
        char r114PathA[512], r114PathB[512];
        snprintf(r114PathA, sizeof(r114PathA), "%s/A-2749.png", kR114Dir);
        snprintf(r114PathB, sizeof(r114PathB), "%s/B-2750.png", kR114Dir);
        if (!loadPNGAsBGRA8(r114PathA, PROD_W, PROD_H, r114A_8) ||
            !loadPNGAsBGRA8(r114PathB, PROD_W, PROD_H, r114B_8)) {
            fprintf(stderr, "Failed to load R114 PNGs\n"); return 1;
        }
        // Load R184 Souls 164x38 A & B and paste at (1273, 838)
        std::vector<uint8_t> r184A_8(164 * 38 * 4), r184B_8(164 * 38 * 4);
        char r184PathA[512], r184PathB[512];
        snprintf(r184PathA, sizeof(r184PathA), "%s/A.BGRA8Unorm.raw", kR184Dir);
        snprintf(r184PathB, sizeof(r184PathB), "%s/B.BGRA8Unorm.raw", kR184Dir);
        FILE* f184a = fopen(r184PathA, "rb"); FILE* f184b = fopen(r184PathB, "rb");
        if (!f184a || !f184b) { fprintf(stderr, "Failed to open R184 raw files\n"); return 1; }
        fread(r184A_8.data(), 1, r184A_8.size(), f184a); fclose(f184a);
        fread(r184B_8.data(), 1, r184B_8.size(), f184b); fclose(f184b);

        for (int y = 0; y < 38; ++y) {
            for (int x = 0; x < 164; ++x) {
                size_t srcP = ((size_t)y * 164 + x) * 4;
                size_t dstP = ((size_t)(838 + y) * PROD_W + (1273 + x)) * 4;
                for (int c = 0; c < 4; ++c) {
                    r114A_8[dstP + c] = r184A_8[srcP + c];
                    r114B_8[dstP + c] = r184B_8[srcP + c];
                }
            }
        }
        std::vector<float> realA, realB;
        bgraBytesToFloatRgb(r114A_8.data(), PROD_W, PROD_H, realA);
        bgraBytesToFloatRgb(r114B_8.data(), PROD_W, PROD_H, realB);

        [srcTex[0] replaceRegion:MTLRegionMake2D(0,0,PROD_W,PROD_H) mipmapLevel:0 withBytes:r114A_8.data() bytesPerRow:PROD_W*4];
        [srcTex[1] replaceRegion:MTLRegionMake2D(0,0,PROD_W,PROD_H) mipmapLevel:0 withBytes:r114B_8.data() bytesPerRow:PROD_W*4];

        std::vector<float> realR189, realConvA, realConvR189, realVT, realVTBoxCopy;
        std::vector<uint8_t> realR189_8;
        primeR189Session(q, r189P, r189Prod, srcTex[0]);
        runR189Pair(q, r189P, r189Prod, srcTex[0], srcTex[1], false, realR189, &realR189_8);
        runConvOnly(q, pTo420, pToBGRA, vtProd, srcTex[0], out8Prod, realConvA);

        id<MTLTexture> r189ProdTex = makeTex(dev, MTLPixelFormatBGRA8Unorm, PROD_W, PROD_H, MTLStorageModeShared, MTLTextureUsageShaderRead);
        [r189ProdTex replaceRegion:MTLRegionMake2D(0,0,PROD_W,PROD_H) mipmapLevel:0 withBytes:realR189_8.data() bytesPerRow:PROD_W*4];
        runConvOnly(q, pTo420, pToBGRA, vtProd, r189ProdTex, out8Prod, realConvR189);
        runVTPair(q, pTo420, pToBGRA, vtProd, srcTex[0], srcTex[1], 0, out8Prod, realVT);

        realVTBoxCopy = realVT;
        for (int y = 838; y < 838 + 38; ++y) {
            for (int x = 1273; x < 1273 + 164; ++x) {
                size_t idx = ((size_t)y * PROD_W + x) * 3;
                realVTBoxCopy[idx+0] = 0.5f * (realA[idx+0] + realB[idx+0]);
                realVTBoxCopy[idx+1] = 0.5f * (realA[idx+1] + realB[idx+1]);
                realVTBoxCopy[idx+2] = 0.5f * (realA[idx+2] + realB[idx+2]);
            }
        }

        // Evaluate R184 Souls (1273, 838, 164, 38)
        evalAuthenticROI("R184_SOULS", "R189",                realR189,      realA, realB, &realR189, 1273, 838, 164, 38);
        evalAuthenticROI("R184_SOULS", "CONV_ONLY(A)",        realConvA,     realA, realB, &realR189, 1273, 838, 164, 38);
        evalAuthenticROI("R184_SOULS", "CONV_ONLY(R189)",     realConvR189,  realA, realB, &realR189, 1273, 838, 164, 38);
        evalAuthenticROI("R184_SOULS", "VT_FULLRES",          realVT,        realA, realB, &realR189, 1273, 838, 164, 38);
        evalAuthenticROI("R184_SOULS", "VT_FULLRES+RGB_COPY", realVTBoxCopy, realA, realB, &realR189, 1273, 838, 164, 38);

        // Evaluate R114 compass_top (575, 135, 325, 60)
        evalAuthenticROI("R114_COMPASS", "R189",            realR189,     realA, realB, &realR189, 575, 135, 325, 60);
        evalAuthenticROI("R114_COMPASS", "CONV_ONLY(A)",    realConvA,    realA, realB, &realR189, 575, 135, 325, 60);
        evalAuthenticROI("R114_COMPASS", "CONV_ONLY(R189)", realConvR189, realA, realB, &realR189, 575, 135, 325, 60);
        evalAuthenticROI("R114_COMPASS", "VT_FULLRES",      realVT,       realA, realB, &realR189, 575, 135, 325, 60);

        endVTSession(vtProd);
    }
    return 0;
}
