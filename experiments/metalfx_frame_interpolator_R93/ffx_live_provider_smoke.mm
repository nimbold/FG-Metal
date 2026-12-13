// SPDX-License-Identifier: Apache-2.0
#import "FfxMetalFXLiveProvider.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>

namespace {

id<MTLTexture> make_test_tex(id<MTLDevice> dev, NSUInteger w, NSUInteger h, int shift_x) {
    MTLTextureDescriptor *d =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                           width:w
                                                          height:h
                                                       mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:d];
    std::vector<std::uint8_t> buf(w * h * 4u);
    for (NSUInteger y = 0; y < h; ++y) {
        for (NSUInteger x = 0; x < w; ++x) {
            const double fx = static_cast<double>(static_cast<int>(x) - shift_x);
            const double fy = static_cast<double>(y);
            double v = 128.0 + 48.0 * std::sin(fx * 0.05 + fy * 0.03)
                             + 32.0 * std::cos(fx * 0.14 - fy * 0.08);
            if (v < 16.0) v = 16.0;
            if (v > 235.0) v = 235.0;
            const auto l = static_cast<std::uint8_t>(std::lrint(v));
            const std::size_t p = (y * w + x) * 4u;
            buf[p + 0] = l; buf[p + 1] = l; buf[p + 2] = l; buf[p + 3] = 255;
        }
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:buf.data() bytesPerRow:w * 4u];
    return tex;
}

} // namespace

int main() {
    @autoreleasepool {
#if defined(__x86_64__)
        const char *arch = "x86_64";
#elif defined(__arm64__)
        const char *arch = "arm64";
#else
        const char *arch = "unknown";
#endif
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (![FfxMetalFXLiveProvider supportsDevice:dev]) {
            std::printf("SKIP (%s): MTLFXFrameInterpolator unsupported\n", arch);
            return 0;
        }

        NSError *err = nil;
        FfxMetalFXLiveProvider *provider = [[FfxMetalFXLiveProvider alloc] initWithDevice:dev
                                                                                    width:512
                                                                                   height:512
                                                                                    error:&err];
        if (!provider) {
            std::fprintf(stderr, "FAIL (%s): init: %s\n", arch, err.localizedDescription.UTF8String);
            return 1;
        }
        if ([provider historyValid]) {
            std::fprintf(stderr, "FAIL (%s): expected historyValid == NO initially\n", arch);
            return 1;
        }

        [provider configureAutoVrrPacing:YES];

        id<MTLTexture> texA = make_test_tex(dev, 512, 512, 0);
        id<MTLTexture> texB = make_test_tex(dev, 512, 512, 4);

        id<MTLTexture> out1 = [provider interpolatePreviousColor:texA currentColor:texA deltaTime:1.0f / 60.0f error:&err];
        if (!out1 || ![provider historyValid]) {
            std::fprintf(stderr, "FAIL (%s): frame 1 seed: %s\n", arch, err.localizedDescription.UTF8String);
            return 1;
        }

        id<MTLTexture> out2 = [provider interpolatePreviousColor:texA currentColor:texB deltaTime:1.0f / 60.0f error:&err];
        if (!out2 || ![provider historyValid]) {
            std::fprintf(stderr, "FAIL (%s): frame 2 steady: %s\n", arch, err.localizedDescription.UTF8String);
            return 1;
        }

        if (out1 == out2) {
            std::fprintf(stderr, "FAIL (%s): a retained frame was overwritten\n", arch);
            return 1;
        }
        [provider invalidateHistory];
        if ([provider historyValid]) {
            std::fprintf(stderr, "FAIL (%s): expected historyValid == NO after invalidateHistory\n", arch);
            return 1;
        }

        id<MTLTexture> out3 = [provider interpolatePreviousColor:texA currentColor:texB deltaTime:1.0f / 60.0f error:&err];
        if (!out3 || ![provider historyValid]) {
            std::fprintf(stderr, "FAIL (%s): frame 3 re-seed: %s\n", arch, err.localizedDescription.UTF8String);
            return 1;
        }

        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.device = dev;
        layer.drawableSize = CGSizeMake(512, 512);
        [provider paceSourceBeforeNextDrawable:layer];
        [provider paceSourceBeforeNextDrawable:layer];
        if (provider.outputCap <= 0 || provider.measuredOutputFps <= 0 ||
            provider.measuredOutputFps > provider.outputCap * 1.1) {
            std::fprintf(stderr, "FAIL (%s): invalid 2x acquisition pacing\n", arch);
            return 1;
        }
        const FGMetalSourceTime start{1, 100000000, 8}, end{2, 134000000, 8};
        uint64_t gpuNs = 0;
        __block int passes = 0;
        FGMetalOutputPass pass = ^(id<MTLCommandBuffer> cb, id<MTLTexture> out) {
            if (cb.status == MTLCommandBufferStatusNotEnqueued && out) ++passes;
        };
        auto timed = [provider generateFrom:texA to:texB startTime:start endTime:end
                               encodeOutput:pass gpuNs:&gpuNs error:&err];
        if (!timed || passes != 1 || !provider.historyValid ||
            [provider generateFrom:texA to:texB startTime:start endTime:end
                      encodeOutput:pass gpuNs:nullptr error:&err] ||
            !provider.historyValid || passes != 1) {
            std::fprintf(stderr, "FAIL (%s): timed pair or duplicate rejection\n", arch);
            return 1;
        }

        // Hold a real submission at a GPU event, then verify bounded return,
        // rejection during quarantine and recovery after the event is signaled.
        id<MTLSharedEvent> gate = [dev newSharedEvent];
        if (!gate) return 1;
        const FGMetalSourceTime next{3, 168000000, 8};
        dispatch_semaphore_t released = dispatch_semaphore_create(0);
        auto blocked = [provider generateFrom:texB to:texA startTime:end endTime:next
            encodeOutput:^(id<MTLCommandBuffer> pending, id<MTLTexture>) {
                [pending encodeWaitForEvent:gate value:1];
                [pending addCompletedHandler:^(id<MTLCommandBuffer>) {
                    dispatch_semaphore_signal(released);
                }];
            } gpuNs:nullptr error:&err];
        bool timedOut = !blocked && err.code == FGMetalLiveGpuTimeout && !provider.historyValid;
        err = nil;
        auto retry = [provider generateFrom:texB to:texA startTime:end endTime:next
                               encodeOutput:pass gpuNs:nullptr error:&err];
        gate.signaledValue = 1;
        if (!timedOut || retry || err.code != FGMetalLiveGpuTimeout || passes != 1 ||
            dispatch_semaphore_wait(released, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) ||
            ![provider generateFrom:texB to:texA startTime:end endTime:next
                      encodeOutput:pass gpuNs:nullptr error:&err] || passes != 2) {
            std::fprintf(stderr, "FAIL (%s): Metal timeout quarantine or recovery\n", arch);
            return 1;
        }

        // Read back center pixel via blit to confirm valid non-zero output
        MTLTextureDescriptor *rbDesc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                               width:512
                                                              height:512
                                                           mipmapped:NO];
        rbDesc.storageMode = MTLStorageModeShared;
        id<MTLTexture> rb = [dev newTextureWithDescriptor:rbDesc];
        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:out3 toTexture:rb];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];

        std::uint8_t px[4]{};
        [rb getBytes:px bytesPerRow:512 * 4 fromRegion:MTLRegionMake2D(256, 256, 1, 1) mipmapLevel:0];
        if (px[3] == 0) {
            std::fprintf(stderr, "FAIL (%s): center pixel alpha is 0\n", arch);
            return 1;
        }

        std::printf("PASS (%s): FfxMetalFXLiveProvider smoke (center=(%u,%u,%u,%u))\n",
                    arch, px[0], px[1], px[2], px[3]);
        return 0;
    }
}
