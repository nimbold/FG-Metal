// SPDX-License-Identifier: Apache-2.0
// Synthetic Metal 3 + Metal 4 CAMetalLayer rendering host used to test
// libfgmetal_inject.dylib end-to-end via DYLD_INSERT_LIBRARIES.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <thread>
#include <unistd.h>

namespace {

enum class HostMode {
    metal3_cb_present,
    metal3_drawable_present,
    metal4_signal_drawable,
};

} // namespace

int main(int argc, char** argv) {
    HostMode mode = HostMode::metal3_cb_present;
    int total_frames = 20;
    int delay_ms = 20;
    int resize_frame = 10;
    int hold_ms = 350;
    bool use_srgb = false;
    bool recreate_layer_midway = false;
    bool redundant_set_size = false;
    double present_min_dur = 0.0;

    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--mode") == 0 && i + 1 < argc) {
            std::string m = argv[++i];
            if (m == "metal3") mode = HostMode::metal3_cb_present;
            else if (m == "metal3-drawable") mode = HostMode::metal3_drawable_present;
            else if (m == "metal4") mode = HostMode::metal4_signal_drawable;
        } else if (std::strcmp(argv[i], "--frames") == 0 && i + 1 < argc) {
            total_frames = std::atoi(argv[++i]);
        } else if (std::strcmp(argv[i], "--delay-ms") == 0 && i + 1 < argc) {
            delay_ms = std::atoi(argv[++i]);
        } else if (std::strcmp(argv[i], "--resize-frame") == 0 && i + 1 < argc) {
            resize_frame = std::atoi(argv[++i]);
        } else if (std::strcmp(argv[i], "--hold-ms") == 0 && i + 1 < argc) {
            hold_ms = std::atoi(argv[++i]);
        } else if (std::strcmp(argv[i], "--srgb") == 0) {
            use_srgb = true;
        } else if (std::strcmp(argv[i], "--recreate-layer") == 0) {
            recreate_layer_midway = true;
        } else if (std::strcmp(argv[i], "--redundant-set-size") == 0) {
            redundant_set_size = true;
        } else if (std::strcmp(argv[i], "--present-min-dur") == 0 && i + 1 < argc) {
            present_min_dur = std::atof(argv[++i]);
        }
    }

    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            std::fprintf(stderr, "No Metal device available\n");
            return 2;
        }

        auto make_layer = [&](CGSize sz) -> CAMetalLayer* {
            CAMetalLayer* l = [CAMetalLayer layer];
            l.device = dev;
            l.pixelFormat = use_srgb ? MTLPixelFormatBGRA8Unorm_sRGB : MTLPixelFormatBGRA8Unorm;
            l.framebufferOnly = YES; // Intentionally YES to verify hook overrides to NO
            l.maximumDrawableCount = 2; // Intentionally 2 to verify hook raises to >= 3
            l.displaySyncEnabled = NO;
            l.drawableSize = sz;
            return l;
        };

        CAMetalLayer* layer = make_layer(CGSizeMake(512, 320));

        id<MTLCommandQueue> q3 = [dev newCommandQueue];

        id<MTL4CommandQueue> q4 = nil;
        id<MTL4CommandBuffer> cb4 = nil;
        id<MTL4CommandAllocator> alloc4[4] = {nil, nil, nil, nil};
        if (mode == HostMode::metal4_signal_drawable) {
            if (@available(macOS 26.0, *)) {
                if ([dev respondsToSelector:@selector(newMTL4CommandQueue)]) {
                    q4 = [dev newMTL4CommandQueue];
                    cb4 = [dev newCommandBuffer];
                    for (int k = 0; k < 4; ++k) alloc4[k] = [dev newCommandAllocator];
                }
            }
            if (!q4 || !cb4) {
                std::fprintf(stderr, "Metal 4 unavailable on this device\n");
                return 3;
            }
        }

        std::printf("READY pid=%d\n", static_cast<int>(getpid()));
        std::fflush(stdout);

        for (int f = 0; f < total_frames; ++f) {
            if (recreate_layer_midway && f == total_frames / 2) {
                // Worst-case: destroy old CAMetalLayer completely and create a fresh one!
                layer = nil;
                layer = make_layer(CGSizeMake(640, 384));
            } else if (resize_frame > 0 && f == resize_frame) {
                layer.drawableSize = CGSizeMake(640, 384);
            } else if (redundant_set_size) {
                // Simulate engines (e.g. DXMT/SDL/MoltenVK) calling setDrawableSize every frame with unchanged size!
                layer.drawableSize = layer.drawableSize;
            }

            @autoreleasepool {
                id<CAMetalDrawable> drawable = [layer nextDrawable];
                if (!drawable) {
                    std::this_thread::sleep_for(std::chrono::milliseconds(5));
                    continue;
                }

                const double t = static_cast<double>(f) / static_cast<double>(std::max(1, total_frames));
                const MTLClearColor clear = MTLClearColorMake(
                    0.15 + 0.7 * std::fabs(std::sin(t * 3.14159)),
                    0.25 + 0.5 * std::fabs(std::cos(t * 2.0)),
                    0.35 + 0.4 * t,
                    1.0);

                if (mode == HostMode::metal3_cb_present || mode == HostMode::metal3_drawable_present) {
                    id<MTLCommandBuffer> cb = [q3 commandBuffer];
                    MTLRenderPassDescriptor* rpd = [MTLRenderPassDescriptor renderPassDescriptor];
                    rpd.colorAttachments[0].texture = drawable.texture;
                    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
                    rpd.colorAttachments[0].clearColor = clear;
                    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
                    [enc endEncoding];

                    if (mode == HostMode::metal3_cb_present) {
                        [cb presentDrawable:drawable];
                        [cb commit];
                    } else {
                        [cb commit];
                        if (present_min_dur > 0.0) [drawable presentAfterMinimumDuration:present_min_dur];
                        else [drawable present];
                    }
                } else if (@available(macOS 26.0, *)) {
                    id<MTL4CommandAllocator> a = alloc4[f % 4];
                    [a reset];
                    [cb4 beginCommandBufferWithAllocator:a];

                    MTLResidencySetDescriptor* rsd = [[MTLResidencySetDescriptor alloc] init];
                    rsd.initialCapacity = 2;
                    id<MTLResidencySet> rs = [dev newResidencySetWithDescriptor:rsd error:nil];
                    [rs addAllocation:drawable.texture];
                    [rs commit];
                    [cb4 useResidencySet:rs];

                    MTL4RenderPassDescriptor* rpd4 = [[MTL4RenderPassDescriptor alloc] init];
                    rpd4.colorAttachments[0].texture = drawable.texture;
                    rpd4.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rpd4.colorAttachments[0].storeAction = MTLStoreActionStore;
                    rpd4.colorAttachments[0].clearColor = clear;
                    id<MTL4RenderCommandEncoder> enc4 = [cb4 renderCommandEncoderWithDescriptor:rpd4];
                    [enc4 endEncoding];
                    [cb4 endCommandBuffer];

                    [q4 waitForDrawable:drawable];
                    id<MTL4CommandBuffer> list[1] = {cb4};
                    [q4 commit:list count:1];
                    [q4 signalDrawable:drawable];
                    [drawable present];
                }
            }

            if (delay_ms > 0) {
                std::this_thread::sleep_for(std::chrono::milliseconds(delay_ms));
            }
        }

        // Wait briefly for in-flight async GPU work + final IPC STATS query.
        std::printf("DONE_FRAMES pid=%d\n", static_cast<int>(getpid()));
        std::fflush(stdout);
        if (hold_ms > 0) {
            std::this_thread::sleep_for(std::chrono::milliseconds(hold_ms));
        }
    }
    return 0;
}
