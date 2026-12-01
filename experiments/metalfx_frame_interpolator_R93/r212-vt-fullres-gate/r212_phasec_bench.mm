// r212_phasec_bench.mm
// Clean-room arm64 Phase C apples-to-apples sync-boundary & contention benchmark for FG-Metal R212.
// Strict boundary equivalence: BGRA8Unorm A, B (1470x956) -> BGRA8Unorm M (1470x956) waitUntilCompleted.
#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <IOSurface/IOSurface.h>
#import <VideoToolbox/VideoToolbox.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import "/Users/nima/Documents/Code/FG-Metal-R189/r178-evidence/offline/r178_r108_kernels.h"
#include "r212_vt_probe.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <pthread.h>
#include <time.h>
#include <unistd.h>
#include <vector>

enum { PROD_W = 1470, PROD_H = 956, VT_W = 1472, VT_H = 960, WARM_FRAMES = 15, TIMED_FRAMES = 60 };

static uint64_t nowMonotonicNs(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC);
}

static NSString* const kPhaseCExtraMetal = @R"(
#include <metal_stdlib>
using namespace metal;

kernel void rgba16fToBgra8(texture2d<half, access::read>  src [[texture(0)]],
                           texture2d<half, access::write> dst [[texture(1)]],
                           uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    half4 c = src.read(gid);
    dst.write(half4(clamp(c.rgb, 0.0h, 1.0h), 1.0h), gid);
}

struct HudBox {
    uint x;
    uint y;
    uint w;
    uint h;
};

// Copies static/letterbox RGB boxes from 0.5*(A+B) into dstBGRA
kernel void copyHudAndLetterboxBoxes(texture2d<half, access::read>  srcA [[texture(0)]],
                                     texture2d<half, access::read>  srcB [[texture(1)]],
                                     texture2d<half, access::write> dstM [[texture(2)]],
                                     uint2 gid [[thread_position_in_grid]]) {
    uint W = dstM.get_width();
    uint H = dstM.get_height();
    if (gid.x >= W || gid.y >= H) return;
    bool inTopLbox = (gid.y < 64u);
    bool inBotLbox = (gid.y >= 892u);
    bool inR164Bars = (gid.x >= 85u && gid.x < 395u && gid.y >= 80u && gid.y < 145u);
    bool inR184Souls = (gid.x >= 1273u && gid.x < 1437u && gid.y >= 838u && gid.y < 876u);
    if (inTopLbox || inBotLbox || inR164Bars || inR184Souls) {
        half4 a = srcA.read(gid);
        half4 b = srcB.read(gid);
        dstM.write(half4(0.5h * (a.rgb + b.rgb), 1.0h), gid);
    }
}

kernel void gpuContentionSlice(device float4* buf [[buffer(0)]],
                               constant uint& iters [[buffer(1)]],
                               uint tid [[thread_position_in_grid]]) {
    float4 v = buf[tid];
    for (uint i = 0; i < iters; ++i) {
        v = fma(v, float4(1.0001f, 0.9999f, 1.0002f, 0.9998f), float4(0.0001f));
    }
    buf[tid] = v;
}
)";

static id<MTLTexture> makeTex(id<MTLDevice> dev, MTLPixelFormat fmt, NSUInteger w, NSUInteger h,
                              MTLStorageMode sm, MTLTextureUsage u) {
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    d.storageMode = sm; d.usage = u;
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

static void printStats(const char* label, const std::vector<double>& vals) {
    std::vector<double> s = vals;
    std::sort(s.begin(), s.end());
    size_t n = s.size();
    auto pct = [&](double p) -> double {
        size_t idx = (size_t)ceil(p * (double)n) - 1;
        if (idx >= n) idx = n - 1;
        return s[idx];
    };
    double p50 = (n % 2 == 0) ? 0.5 * (s[n/2 - 1] + s[n/2]) : s[n/2];
    printf("%-36s min=%.3f p50=%.3f p90=%.3f p95=%.3f p99=%.3f max=%.3f ms\n",
           label, s.front(), p50, pct(0.90), pct(0.95), pct(0.99), s.back());
}

// Fragmented GPU contention worker (matching R208)
typedef struct {
    id<MTLCommandQueue> q;
    id<MTLComputePipelineState> pso;
    id<MTLBuffer> buf;
    uint32_t iters;
    NSUInteger count;
    std::atomic<bool> running;
    std::atomic<int> dispatches;
} GpuLoadCtx;

static void* gpuLoadThread(void* arg) {
    GpuLoadCtx* ctx = (GpuLoadCtx*)arg;
    while (ctx->running.load()) {
        @autoreleasepool {
            id<MTLCommandBuffer> cb1 = [ctx->q commandBuffer];
            id<MTLComputeCommandEncoder> e1 = [cb1 computeCommandEncoder];
            [e1 setComputePipelineState:ctx->pso];
            [e1 setBuffer:ctx->buf offset:0 atIndex:0];
            [e1 setBytes:&ctx->iters length:sizeof(ctx->iters) atIndex:1];
            [e1 dispatchThreads:MTLSizeMake(ctx->count, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
            [e1 endEncoding];
            [cb1 commit];

            id<MTLCommandBuffer> cb2 = [ctx->q commandBuffer];
            id<MTLComputeCommandEncoder> e2 = [cb2 computeCommandEncoder];
            [e2 setComputePipelineState:ctx->pso];
            [e2 setBuffer:ctx->buf offset:0 atIndex:0];
            [e2 setBytes:&ctx->iters length:sizeof(ctx->iters) atIndex:1];
            [e2 dispatchThreads:MTLSizeMake(ctx->count, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
            [e2 endEncoding];
            [cb2 commit];

            [cb1 waitUntilCompleted];
            [cb2 waitUntilCompleted];
            ctx->dispatches.fetch_add(2);
        }
    }
    return NULL;
}

int main(int argc, const char* argv[]) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> q = [dev newCommandQueue];
        NSError* err = nil;

        NSString* dir = [[NSString stringWithUTF8String:argv[0]] stringByDeletingLastPathComponent];
        if (dir.length == 0) dir = @".";
        NSString* convSrcPath = [dir stringByAppendingPathComponent:@"r212_color_conv.metal"];
        if (![[NSFileManager defaultManager] fileExistsAtPath:convSrcPath]) convSrcPath = @"r212_color_conv.metal";
        NSString* convSrc = [NSString stringWithContentsOfFile:convSrcPath encoding:NSUTF8StringEncoding error:&err];
        id<MTLLibrary> convLib = [dev newLibraryWithSource:convSrc options:nil error:&err];
        id<MTLComputePipelineState> pTo420  = [dev newComputePipelineStateWithFunction:[convLib newFunctionWithName:@"bgra8To420v"] error:&err];
        id<MTLComputePipelineState> pToBGRA = [dev newComputePipelineStateWithFunction:[convLib newFunctionWithName:@"ycbcr420vToBgra8"] error:&err];

        id<MTLLibrary> extraLib = [dev newLibraryWithSource:kPhaseCExtraMetal options:nil error:&err];
        id<MTLComputePipelineState> pToOutBGRA = [dev newComputePipelineStateWithFunction:[extraLib newFunctionWithName:@"rgba16fToBgra8"] error:&err];
        id<MTLComputePipelineState> pHudCopy   = [dev newComputePipelineStateWithFunction:[extraLib newFunctionWithName:@"copyHudAndLetterboxBoxes"] error:&err];
        id<MTLComputePipelineState> pSlice     = [dev newComputePipelineStateWithFunction:[extraLib newFunctionWithName:@"gpuContentionSlice"] error:&err];

        id<MTLLibrary> r189Lib = [dev newLibraryWithSource:kR189OptimizedKernelSource options:nil error:&err];
        id<MTLComputePipelineState> pDown   = [dev newComputePipelineStateWithFunction:[r189Lib newFunctionWithName:@"r110Downsample"] error:&err];
        id<MTLComputePipelineState> pCoarse = [dev newComputePipelineStateWithFunction:[r189Lib newFunctionWithName:@"r110CoarseMatch"] error:&err];
        id<MTLComputePipelineState> pFine   = [dev newComputePipelineStateWithFunction:[r189Lib newFunctionWithName:@"r110FineRefine"] error:&err];
        id<MTLComputePipelineState> pProp   = [dev newComputePipelineStateWithFunction:[r189Lib newFunctionWithName:@"r110Propagate"] error:&err];
        id<MTLComputePipelineState> pUp     = [dev newComputePipelineStateWithFunction:[r189Lib newFunctionWithName:@"r110Upsample"] error:&err];
        id<MTLComputePipelineState> pPrep   = [dev newComputePipelineStateWithFunction:[r189Lib newFunctionWithName:@"r108Prepare"] error:&err];

        // Shared input BGRA8Unorm A, B (1470x956)
        id<MTLTexture> sA = makeTex(dev, MTLPixelFormatBGRA8Unorm, PROD_W, PROD_H, MTLStorageModeShared, MTLTextureUsageShaderRead);
        id<MTLTexture> sB = makeTex(dev, MTLPixelFormatBGRA8Unorm, PROD_W, PROD_H, MTLStorageModeShared, MTLTextureUsageShaderRead);
        {
            std::vector<uint8_t> bufA((size_t)PROD_W * PROD_H * 4), bufB((size_t)PROD_W * PROD_H * 4);
            for (int y = 0; y < PROD_H; ++y) {
                for (int x = 0; x < PROD_W; ++x) {
                    size_t idx = ((size_t)y * PROD_W + x) * 4;
                    bufA[idx+0] = (uint8_t)(x & 0xFF); bufA[idx+1] = (uint8_t)(y & 0xFF); bufA[idx+2] = (uint8_t)((x+y)&0xFF); bufA[idx+3] = 255;
                    bufB[idx+0] = (uint8_t)((x+4) & 0xFF); bufB[idx+1] = (uint8_t)((y+2) & 0xFF); bufB[idx+2] = (uint8_t)((x+y+6)&0xFF); bufB[idx+3] = 255;
                }
            }
            [sA replaceRegion:MTLRegionMake2D(0,0,PROD_W,PROD_H) mipmapLevel:0 withBytes:bufA.data() bytesPerRow:PROD_W*4];
            [sB replaceRegion:MTLRegionMake2D(0,0,PROD_W,PROD_H) mipmapLevel:0 withBytes:bufB.data() bytesPerRow:PROD_W*4];
        }

        NSUInteger baseMemBytes = [dev currentAllocatedSize];
        printf("BASE_GPU_ALLOC_BYTES=%lu\n", (unsigned long)baseMemBytes);

        // Setup R189
        MTLFXFrameInterpolatorDescriptor* d = [MTLFXFrameInterpolatorDescriptor new];
        d.colorTextureFormat = MTLPixelFormatRGBA16Float; d.outputTextureFormat = MTLPixelFormatRGBA16Float;
        d.depthTextureFormat = MTLPixelFormatR32Float; d.motionTextureFormat = MTLPixelFormatRG16Float;
        d.requiresPrevColorTexture = YES; d.inputWidth = PROD_W; d.inputHeight = PROD_H; d.outputWidth = PROD_W; d.outputHeight = PROD_H;
        id<MTLFXFrameInterpolator> fx = [d newFrameInterpolatorWithDevice:dev];

        MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        NSUInteger qW = (PROD_W + 3) / 4, qH = (PROD_H + 3) / 4;
        NSUInteger gW = (PROD_W + 39) / 40, gH = (PROD_H + 39) / 40;
        id<MTLTexture> qA = makeTex(dev, MTLPixelFormatRGBA16Float, qW, qH, MTLStorageModePrivate, rw);
        id<MTLTexture> qB = makeTex(dev, MTLPixelFormatRGBA16Float, qW, qH, MTLStorageModePrivate, rw);
        id<MTLTexture> g0 = makeTex(dev, MTLPixelFormatRGBA32Float, gW, gH, MTLStorageModePrivate, rw);
        id<MTLTexture> g1 = makeTex(dev, MTLPixelFormatRGBA32Float, gW, gH, MTLStorageModePrivate, rw);
        id<MTLTexture> g2 = makeTex(dev, MTLPixelFormatRGBA32Float, gW, gH, MTLStorageModePrivate, rw);
        id<MTLTexture> colA = makeTex(dev, MTLPixelFormatRGBA16Float, PROD_W, PROD_H, MTLStorageModePrivate, fx.colorTextureUsage | rw);
        id<MTLTexture> colB = makeTex(dev, MTLPixelFormatRGBA16Float, PROD_W, PROD_H, MTLStorageModePrivate, fx.colorTextureUsage | rw);
        id<MTLTexture> dep  = makeTex(dev, MTLPixelFormatR32Float, PROD_W, PROD_H, MTLStorageModePrivate, fx.depthTextureUsage | rw);
        id<MTLTexture> mot  = makeTex(dev, MTLPixelFormatRG16Float, PROD_W, PROD_H, MTLStorageModePrivate, fx.motionTextureUsage | rw);
        id<MTLTexture> mfxOut = makeTex(dev, MTLPixelFormatRGBA16Float, PROD_W, PROD_H, MTLStorageModePrivate, fx.outputTextureUsage | MTLTextureUsageShaderRead);
        id<MTLTexture> r189OutBGRA = makeTex(dev, MTLPixelFormatBGRA8Unorm, PROD_W, PROD_H, MTLStorageModeShared, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

        MTLSize tg = MTLSizeMake(16, 16, 1);
        MTLSize imgT = MTLSizeMake((PROD_W + 15) / 16, (PROD_H + 15) / 16, 1);
        MTLSize qT = MTLSizeMake((qW + 15) / 16, (qH + 15) / 16, 1);
        MTLSize grG = MTLSizeMake(4, 4, 1), grT = MTLSizeMake((gW + 3) / 4, (gH + 3) / 4, 1);
        {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e setComputePipelineState:pPrep]; [e setTexture:sA atIndex:0]; [e setTexture:colA atIndex:1]; [e setTexture:dep atIndex:2]; [e dispatchThreadgroups:imgT threadsPerThreadgroup:tg]; [e endEncoding];
            [cb commit]; [cb waitUntilCompleted];
        }
        NSUInteger r189MemBytes = [dev currentAllocatedSize];
        printf("R189_GPU_ALLOC_DELTA_BYTES=%lu (%.2f MB)\n",
               (unsigned long)(r189MemBytes - baseMemBytes), (double)(r189MemBytes - baseMemBytes) / (1024.0 * 1024.0));

        // Setup VT_FULLRES (1472x960)
        VTLowLatencyFrameInterpolationConfiguration* vtCfg =
            [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:VT_W frameHeight:VT_H numberOfInterpolatedFrames:1];
        VTFrameProcessor* vtProc = [VTFrameProcessor new];
        [vtProc startSessionWithConfiguration:vtCfg error:&err];
        CVPixelBufferRef pbA = make420vPixelBuffer(VT_W, VT_H, vtCfg.sourcePixelBufferAttributes);
        CVPixelBufferRef pbB = make420vPixelBuffer(VT_W, VT_H, vtCfg.sourcePixelBufferAttributes);
        CVPixelBufferRef pbOut = make420vPixelBuffer(VT_W, VT_H, vtCfg.destinationPixelBufferAttributes);
        id<MTLTexture> yA, uvA, yB, uvB, yOut, uvOut;
        makePlaneTextures(dev, pbA, &yA, &uvA);
        makePlaneTextures(dev, pbB, &yB, &uvB);
        makePlaneTextures(dev, pbOut, &yOut, &uvOut);
        id<MTLTexture> vtOutBGRA = makeTex(dev, MTLPixelFormatBGRA8Unorm, PROD_W, PROD_H, MTLStorageModeShared, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

        R212ConvParams cp = {PROD_W, PROD_H, VT_W, VT_H};
        MTLSize uvT = MTLSizeMake((VT_W / 2 + 15) / 16, (VT_H / 2 + 15) / 16, 1);
        {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e setComputePipelineState:pTo420]; [e setTexture:sA atIndex:0]; [e setTexture:yA atIndex:1]; [e setTexture:uvA atIndex:2]; [e setBytes:&cp length:sizeof(cp) atIndex:0];
            [e dispatchThreadgroups:uvT threadsPerThreadgroup:tg]; [e endEncoding];
            [cb commit]; [cb waitUntilCompleted];
        }
        NSUInteger vtMemBytes = [dev currentAllocatedSize];
        printf("VT_FULLRES_GPU_ALLOC_DELTA_BYTES=%lu (%.2f MB)\n",
               (unsigned long)(vtMemBytes - r189MemBytes), (double)(vtMemBytes - r189MemBytes) / (1024.0 * 1024.0));

        auto runR189 = [&](const char* tag) {
            std::vector<double> estGpu(TIMED_FRAMES), mfxGpu(TIMED_FRAMES), outGpu(TIMED_FRAMES), combGpu(TIMED_FRAMES), wallE2E(TIMED_FRAMES);
            for (int k = 0; k < WARM_FRAMES + TIMED_FRAMES; ++k) {
                id<MTLTexture> prevS = (k % 2 == 0) ? sA : sB;
                id<MTLTexture> curS  = (k % 2 == 0) ? sB : sA;
                id<MTLTexture> prevC = (k % 2 == 0) ? colA : colB;
                id<MTLTexture> curC  = (k % 2 == 0) ? colB : colA;

                uint64_t t0 = nowMonotonicNs();
                id<MTLCommandBuffer> ecb = [q commandBuffer];
                id<MTLComputeCommandEncoder> e = [ecb computeCommandEncoder];
                [e setComputePipelineState:pDown]; [e setTexture:prevS atIndex:0]; [e setTexture:curS atIndex:1]; [e setTexture:qA atIndex:2]; [e setTexture:qB atIndex:3]; [e dispatchThreadgroups:qT threadsPerThreadgroup:tg]; [e endEncoding];
                e = [ecb computeCommandEncoder]; [e setComputePipelineState:pCoarse]; [e setTexture:qA atIndex:0]; [e setTexture:qB atIndex:1]; [e setTexture:g0 atIndex:2]; [e dispatchThreadgroups:grT threadsPerThreadgroup:grG]; [e endEncoding];
                e = [ecb computeCommandEncoder]; [e setComputePipelineState:pFine]; [e setTexture:prevS atIndex:0]; [e setTexture:curS atIndex:1]; [e setTexture:g0 atIndex:2]; [e setTexture:g1 atIndex:3]; [e dispatchThreadgroups:grT threadsPerThreadgroup:grG]; [e endEncoding];
                e = [ecb computeCommandEncoder]; [e setComputePipelineState:pProp]; [e setTexture:curS atIndex:0]; [e setTexture:g1 atIndex:1]; [e setTexture:g2 atIndex:2]; [e dispatchThreadgroups:grT threadsPerThreadgroup:grG]; [e endEncoding];
                e = [ecb computeCommandEncoder]; [e setComputePipelineState:pUp]; [e setTexture:g2 atIndex:0]; [e setTexture:mot atIndex:1]; [e dispatchThreadgroups:imgT threadsPerThreadgroup:tg]; [e endEncoding];
                e = [ecb computeCommandEncoder]; [e setComputePipelineState:pPrep]; [e setTexture:curS atIndex:0]; [e setTexture:curC atIndex:1]; [e setTexture:dep atIndex:2]; [e dispatchThreadgroups:imgT threadsPerThreadgroup:tg]; [e endEncoding];
                [ecb commit]; [ecb waitUntilCompleted];

                fx.colorTexture = curC; fx.prevColorTexture = prevC; fx.depthTexture = dep; fx.motionTexture = mot; fx.outputTexture = mfxOut;
                fx.deltaTime = 1.0f/60.0f; fx.nearPlane = 0.1f; fx.farPlane = 100.0f; fx.fieldOfView = 60.0f;
                fx.aspectRatio = (float)PROD_W / (float)PROD_H; fx.motionVectorScaleX = 1.0f; fx.motionVectorScaleY = 1.0f;
                fx.depthReversed = NO; fx.shouldResetHistory = (k == 0) ? YES : NO;
                id<MTLCommandBuffer> mcb = [q commandBuffer];
                [fx encodeToCommandBuffer:mcb];
                [mcb commit]; [mcb waitUntilCompleted];

                id<MTLCommandBuffer> fcb = [q commandBuffer];
                e = [fcb computeCommandEncoder];
                [e setComputePipelineState:pToOutBGRA]; [e setTexture:mfxOut atIndex:0]; [e setTexture:r189OutBGRA atIndex:1];
                [e dispatchThreadgroups:imgT threadsPerThreadgroup:tg]; [e endEncoding];
                [fcb commit]; [fcb waitUntilCompleted];
                uint64_t t1 = nowMonotonicNs();

                if (k >= WARM_FRAMES) {
                    int idx = k - WARM_FRAMES;
                    double eg = (ecb.GPUEndTime - ecb.GPUStartTime) * 1000.0;
                    double mg = (mcb.GPUEndTime - mcb.GPUStartTime) * 1000.0;
                    double og = (fcb.GPUEndTime - fcb.GPUStartTime) * 1000.0;
                    estGpu[idx]  = eg;
                    mfxGpu[idx]  = mg;
                    outGpu[idx]  = og;
                    combGpu[idx] = eg + mg + og;
                    wallE2E[idx] = (double)(t1 - t0) / 1e6;
                }
            }
            char lbl[96];
            snprintf(lbl, sizeof(lbl), "R189_%s_est_gpu", tag);       printStats(lbl, estGpu);
            snprintf(lbl, sizeof(lbl), "R189_%s_mfx_gpu", tag);       printStats(lbl, mfxGpu);
            snprintf(lbl, sizeof(lbl), "R189_%s_outBGRA_gpu", tag);   printStats(lbl, outGpu);
            snprintf(lbl, sizeof(lbl), "R189_%s_combined_gpu", tag);  printStats(lbl, combGpu);
            snprintf(lbl, sizeof(lbl), "R189_%s_wall_e2e", tag);      printStats(lbl, wallE2E);
        };

        auto runVT = [&](const char* tag, bool withHudCopy) {
            std::vector<double> convInGpu(TIMED_FRAMES), convOutGpu(TIMED_FRAMES), hudGpu(TIMED_FRAMES), convTotGpu(TIMED_FRAMES), vtWall(TIMED_FRAMES), wallE2E(TIMED_FRAMES);
            for (int k = 0; k < WARM_FRAMES + TIMED_FRAMES; ++k) {
                id<MTLTexture> prevS = (k % 2 == 0) ? sA : sB;
                id<MTLTexture> curS  = (k % 2 == 0) ? sB : sA;
                CVPixelBufferRef prevPB = (k % 2 == 0) ? pbA : pbB;
                CVPixelBufferRef curPB  = (k % 2 == 0) ? pbB : pbA;
                id<MTLTexture> curY  = (k % 2 == 0) ? yB : yA;
                id<MTLTexture> curUV = (k % 2 == 0) ? uvB : uvA;

                uint64_t t0 = nowMonotonicNs();
                id<MTLCommandBuffer> cbIn = [q commandBuffer];
                id<MTLComputeCommandEncoder> e = [cbIn computeCommandEncoder];
                [e setComputePipelineState:pTo420];
                [e setTexture:curS atIndex:0]; [e setTexture:curY atIndex:1]; [e setTexture:curUV atIndex:2];
                [e setBytes:&cp length:sizeof(cp) atIndex:0];
                [e dispatchThreadgroups:uvT threadsPerThreadgroup:tg];
                [e endEncoding];
                [cbIn commit]; [cbIn waitUntilCompleted];

                VTFrameProcessorFrame* fPrev = [[VTFrameProcessorFrame alloc] initWithBuffer:prevPB presentationTimeStamp:CMTimeMake(k, 60)];
                VTFrameProcessorFrame* fCurr = [[VTFrameProcessorFrame alloc] initWithBuffer:curPB  presentationTimeStamp:CMTimeMake(k + 1, 60)];
                VTFrameProcessorFrame* fOut  = [[VTFrameProcessorFrame alloc] initWithBuffer:pbOut  presentationTimeStamp:CMTimeMake(k * 2 + 1, 120)];
                VTLowLatencyFrameInterpolationParameters* pr =
                    [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:fCurr previousFrame:fPrev interpolationPhase:@[@0.5f] destinationFrames:@[fOut]];

                uint64_t tv0 = nowMonotonicNs();
                if (![vtProc processWithParameters:pr error:&err]) {
                    fprintf(stderr, "VT process failed: %s\n", err.localizedDescription.UTF8String);
                    exit(1);
                }
                uint64_t tv1 = nowMonotonicNs();

                id<MTLCommandBuffer> cbOut = [q commandBuffer];
                e = [cbOut computeCommandEncoder];
                [e setComputePipelineState:pToBGRA];
                [e setTexture:yOut atIndex:0]; [e setTexture:uvOut atIndex:1]; [e setTexture:vtOutBGRA atIndex:2];
                [e setBytes:&cp length:sizeof(cp) atIndex:0];
                [e dispatchThreadgroups:imgT threadsPerThreadgroup:tg];
                [e endEncoding];
                if (withHudCopy) {
                    e = [cbOut computeCommandEncoder];
                    [e setComputePipelineState:pHudCopy];
                    [e setTexture:prevS atIndex:0]; [e setTexture:curS atIndex:1]; [e setTexture:vtOutBGRA atIndex:2];
                    [e dispatchThreadgroups:imgT threadsPerThreadgroup:tg];
                    [e endEncoding];
                }
                [cbOut commit]; [cbOut waitUntilCompleted];
                uint64_t t1 = nowMonotonicNs();

                if (k >= WARM_FRAMES) {
                    int idx = k - WARM_FRAMES;
                    double gi = (cbIn.GPUEndTime - cbIn.GPUStartTime) * 1000.0;
                    double go = (cbOut.GPUEndTime - cbOut.GPUStartTime) * 1000.0;
                    convInGpu[idx]  = gi;
                    convOutGpu[idx] = go;
                    convTotGpu[idx] = gi + go;
                    vtWall[idx]     = (double)(tv1 - tv0) / 1e6;
                    wallE2E[idx]    = (double)(t1 - t0) / 1e6;
                }
            }
            char lbl[96];
            snprintf(lbl, sizeof(lbl), "%s_convIn_gpu", tag);     printStats(lbl, convInGpu);
            snprintf(lbl, sizeof(lbl), "%s_convOut_gpu", tag);    printStats(lbl, convOutGpu);
            snprintf(lbl, sizeof(lbl), "%s_convTotal_gpu", tag);  printStats(lbl, convTotGpu);
            snprintf(lbl, sizeof(lbl), "%s_vtOnly_wall", tag);    printStats(lbl, vtWall);
            snprintf(lbl, sizeof(lbl), "%s_wall_e2e", tag);       printStats(lbl, wallE2E);
        };

        printf("\n=== PHASE_C_IDLE (15 warm + 60 timed, 1470x956 BGRA->BGRA) ===\n");
        runR189("idle");
        runVT("VT_FULLRES_idle", false);
        runVT("VT_FULLRES_HUDCOPY_idle", true);

        // Calibrate fragmented GPU contention to ~2.50x MTLFXFrameInterpolator (~8.8-9.1 ms)
        GpuLoadCtx loadCtx = {};
        loadCtx.q = [dev newCommandQueue];
        loadCtx.pso = pSlice;
        loadCtx.count = 512 * 1024;
        loadCtx.buf = [dev newBufferWithLength:loadCtx.count * 16 options:MTLResourceStorageModePrivate];
        loadCtx.iters = 120;
        for (int c = 0; c < 4; ++c) {
            id<MTLCommandBuffer> lcb = [loadCtx.q commandBuffer];
            id<MTLComputeCommandEncoder> e = [lcb computeCommandEncoder];
            [e setComputePipelineState:loadCtx.pso];
            [e setBuffer:loadCtx.buf offset:0 atIndex:0];
            [e setBytes:&loadCtx.iters length:sizeof(loadCtx.iters) atIndex:1];
            [e dispatchThreads:MTLSizeMake(loadCtx.count, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
            [e endEncoding];
            [lcb commit]; [lcb waitUntilCompleted];
            double gMs = (lcb.GPUEndTime - lcb.GPUStartTime) * 1000.0;
            if (c == 3) printf("\nCALIBRATED_FRAGMENTED_SLICE iters=%u sliceGpuTime=%.3f ms (2 worker threads)\n", loadCtx.iters, gMs);
        }

        loadCtx.running.store(true);
        loadCtx.dispatches.store(0);
        pthread_t th1, th2;
        pthread_create(&th1, NULL, gpuLoadThread, &loadCtx);
        pthread_create(&th2, NULL, gpuLoadThread, &loadCtx);
        usleep(50000);

        printf("\n=== PHASE_C_CONTENTION (15 warm + 60 timed, 1470x956 BGRA->BGRA) ===\n");
        runR189("cont");
        runVT("VT_FULLRES_cont", false);
        runVT("VT_FULLRES_HUDCOPY_cont", true);

        loadCtx.running.store(false);
        pthread_join(th1, NULL);
        pthread_join(th2, NULL);
        printf("CALIBRATED_CONTENTION_DISPATCHES=%d\n", loadCtx.dispatches.load());

        [vtProc endSession];
        CFRelease(pbA); CFRelease(pbB); CFRelease(pbOut);
    }
    return 0;
}
