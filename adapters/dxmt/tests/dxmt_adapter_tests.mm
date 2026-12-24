// SPDX-License-Identifier: Apache-2.0
// Automated verification of the clean C-ABI DXMT Metal adapter.
#import "fgmetal_dxmt_adapter.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <chrono>
#include <cstdint>
#include <iostream>
#include <thread>
#include <vector>

namespace {

id<MTLTexture> make_backbuffer(id<MTLDevice> dev, std::uint32_t w, std::uint32_t h, std::uint8_t val) {
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                 width:w
                                                                                height:h
                                                                             mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:d];
    std::vector<std::uint8_t> px(w * h * 4u, val);
    [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:px.data() bytesPerRow:w * 4u];
    return tex;
}

} // namespace

int main() {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            std::cerr << "[FAIL] No Metal device\n";
            return 2;
        }

        fgmetal_dxmt_config_t cfg{};
        cfg.enabled = true;
        cfg.use_metal4 = true;
        cfg.hud_protection = true;
        cfg.low_latency_mode = 1;
        cfg.display_refresh_hz = 120.0;

        fgmetal_dxmt_session_t* sess = fgmetal_dxmt_create((__bridge void*)dev, &cfg);
        if (!sess) {
            std::cerr << "[FAIL] fgmetal_dxmt_create failed\n";
            return 1;
        }

        // Submit 6 frames at 512x288, then resize to 640x360 for 4 more frames
        for (int f = 1; f <= 10; ++f) {
            const std::uint32_t w = (f <= 6) ? 512u : 640u;
            const std::uint32_t h = (f <= 6) ? 288u : 360u;
            id<MTLTexture> bb = make_backbuffer(dev, w, h, static_cast<std::uint8_t>(20 + f * 20));

            fgmetal_dxmt_begin_frame(sess, static_cast<std::uint64_t>(f));

            fgmetal_dxmt_frame_submit_t sub{};
            sub.backbuffer_texture = (__bridge void*)bb;
            sub.frame_sequence = static_cast<std::uint64_t>(f);
            sub.timestamp_ns = static_cast<std::int64_t>(f) * 16'666'667LL;

            fgmetal_dxmt_frame_result_t res{};
            if (!fgmetal_dxmt_submit_present(sess, &sub, &res)) {
                std::cerr << "[FAIL] submit_present failed on frame " << f << "\n";
                fgmetal_dxmt_destroy(sess);
                return 1;
            }
            if (f == 1 || f == 7) {
                // Frame 1 seeds A; Frame 7 resizes and re-seeds A.
                if (res.generated) {
                    std::cerr << "[FAIL] Expected passthrough seed on frame " << f << "\n";
                    fgmetal_dxmt_destroy(sess);
                    return 1;
                }
            } else {
                if (!res.generated || !res.interpolated_texture || !res.completion_event) {
                    std::cerr << "[FAIL] Expected generated frame on frame " << f << "\n";
                    fgmetal_dxmt_destroy(sess);
                    return 1;
                }
                id<MTLSharedEvent> ev = (__bridge id<MTLSharedEvent>)res.completion_event;
                auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
                while (ev.signaledValue < res.completion_value &&
                       std::chrono::steady_clock::now() < deadline) {
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                }
                if (ev.signaledValue < res.completion_value) {
                    std::cerr << "[FAIL] Completion event did not signal on frame " << f << "\n";
                    fgmetal_dxmt_destroy(sess);
                    return 1;
                }
            }
            fgmetal_dxmt_note_gpu_complete(sess, static_cast<std::uint64_t>(f),
                                           sub.timestamp_ns, sub.timestamp_ns + 7'000'000LL);
        }

        // Also verify sRGB swapchain backbuffer (`MTLPixelFormatBGRA8Unorm_sRGB`)!
        {
            MTLTextureDescriptor* sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB
                                                                                          width:512
                                                                                         height:288
                                                                                      mipmapped:NO];
            sd.storageMode = MTLStorageModeShared;
            sd.usage = MTLTextureUsageShaderRead;
            id<MTLTexture> srgb_a = [dev newTextureWithDescriptor:sd];
            id<MTLTexture> srgb_b = [dev newTextureWithDescriptor:sd];
            std::vector<std::uint8_t> pa(512 * 288 * 4u, 80);
            std::vector<std::uint8_t> pb(512 * 288 * 4u, 160);
            [srgb_a replaceRegion:MTLRegionMake2D(0, 0, 512, 288) mipmapLevel:0 withBytes:pa.data() bytesPerRow:512 * 4u];
            [srgb_b replaceRegion:MTLRegionMake2D(0, 0, 512, 288) mipmapLevel:0 withBytes:pb.data() bytesPerRow:512 * 4u];

            fgmetal_dxmt_frame_submit_t s1{(__bridge void*)srgb_a, nullptr, 0, 20, 400'000'000LL, false};
            fgmetal_dxmt_frame_submit_t s2{(__bridge void*)srgb_b, nullptr, 0, 21, 416'666'667LL, false};
            fgmetal_dxmt_frame_result_t r1{}, r2{};
            if (!fgmetal_dxmt_submit_present(sess, &s1, &r1) ||
                !fgmetal_dxmt_submit_present(sess, &s2, &r2) ||
                !r2.generated || !r2.interpolated_texture) {
                std::cerr << "[FAIL] sRGB DXMT backbuffer submission failed\n";
                fgmetal_dxmt_destroy(sess);
                return 1;
            }
            id<MTLSharedEvent> ev = (__bridge id<MTLSharedEvent>)r2.completion_event;
            auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
            while (ev.signaledValue < r2.completion_value &&
                   std::chrono::steady_clock::now() < deadline) {
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
            }
            if (ev.signaledValue < r2.completion_value) {
                std::cerr << "[FAIL] sRGB DXMT completion timed out\n";
                fgmetal_dxmt_destroy(sess);
                return 1;
            }
        }

        fgmetal_dxmt_stats_t st{};
        fgmetal_dxmt_get_stats(sess, &st);

        // Regression: disabled mode performs zero GPU blit and preserves producer sync point,
        // and config changes to use_zsad / use_metal4 rebuild cleanly.
        {
            fgmetal_dxmt_config_t off_cfg = cfg;
            off_cfg.enabled = false;
            fgmetal_dxmt_update_config(sess, &off_cfg);
            id<MTLTexture> bb = make_backbuffer(dev, 512, 288, 128);
            id<MTLSharedEvent> prod = [dev newSharedEvent];
            fgmetal_dxmt_frame_submit_t sub{(__bridge void*)bb, (__bridge void*)prod, 77, 30, 600'000'000LL, false};
            fgmetal_dxmt_frame_result_t res{};
            if (!fgmetal_dxmt_submit_present(sess, &sub, &res) || res.generated ||
                res.completion_event != (__bridge void*)prod || res.completion_value != 77) {
                std::cerr << "[FAIL] DXMT disabled zero-blit passthrough failed\n";
                fgmetal_dxmt_destroy(sess);
                return 1;
            }
            fgmetal_dxmt_config_t zsad_cfg = cfg;
            zsad_cfg.use_zsad = true;
            fgmetal_dxmt_update_config(sess, &zsad_cfg);
            // Regression: reset clears last_ts_ns and in_flight_gens so restarted timestamps from small values work.
            fgmetal_dxmt_reset(sess);
            fgmetal_dxmt_frame_submit_t rsub1{(__bridge void*)bb, nullptr, 0, 1, 10'000'000LL, false};
            fgmetal_dxmt_frame_submit_t rsub2{(__bridge void*)bb, nullptr, 0, 2, 26'666'667LL, false};
            fgmetal_dxmt_frame_result_t rr1{}, rr2{};
            if (!fgmetal_dxmt_submit_present(sess, &rsub1, &rr1) || rr1.generated ||
                !fgmetal_dxmt_submit_present(sess, &rsub2, &rr2) || !rr2.generated) {
                std::cerr << "[FAIL] DXMT post-reset generation failed\n";
                fgmetal_dxmt_destroy(sess);
                return 1;
            }
        }
        fgmetal_dxmt_destroy(sess);

        if (st.frames_submitted != 12 || st.frames_generated != 9 ||
            st.passthrough_frames != 3 || st.resize_resets != 2) {
            std::cerr << "[FAIL] DXMT adapter stats mismatch: sub=" << st.frames_submitted
                      << " gen=" << st.frames_generated
                      << " pt=" << st.passthrough_frames
                      << " resizes=" << st.resize_resets << "\n";
            return 1;
        }
        std::cout << "[PASS] DXMT C-ABI Adapter (sub=" << st.frames_submitted
                  << " gen=" << st.frames_generated
                  << " pt=" << st.passthrough_frames
                  << " resizes=" << st.resize_resets
                  << " cap_hz=" << st.effective_source_cap_hz << ")\n";
    }
    return 0;
}
