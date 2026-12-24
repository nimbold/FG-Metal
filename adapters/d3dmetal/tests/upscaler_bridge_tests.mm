// SPDX-License-Identifier: Apache-2.0
// Automated verification of Tier 1 Chained Upscaler + FG, Tier 1 Native-Res
// Game Motion + Depth, and Tier 2 Optical Flow Fallback in UpscalerBridge.
#import "upscaler_bridge.hpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <cmath>
#include <cstdint>
#include <iostream>
#include <limits>
#include <vector>

using namespace framegen::adapters::d3dmetal;

namespace {

id<MTLTexture> make_test_tex(id<MTLDevice> dev, MTLPixelFormat fmt, std::uint32_t w, std::uint32_t h) {
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                 width:w
                                                                                height:h
                                                                             mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    return [dev newTextureWithDescriptor:d];
}

void fill_moving_rgba8(id<MTLTexture> tex, float shift_x) {
    const std::uint32_t w = static_cast<std::uint32_t>(tex.width);
    const std::uint32_t h = static_cast<std::uint32_t>(tex.height);
    std::vector<std::uint8_t> px(w * h * 4u);
    for (std::uint32_t y = 0; y < h; ++y) {
        for (std::uint32_t x = 0; x < w; ++x) {
            const float fx = static_cast<float>(x) - shift_x;
            const float v = 0.5f + 0.45f * std::sin(fx * 0.08f) * std::cos(static_cast<float>(y) * 0.07f);
            const std::uint8_t c = static_cast<std::uint8_t>(std::clamp(v * 255.0f, 0.0f, 255.0f));
            const std::size_t idx = (y * w + x) * 4u;
            px[idx + 0] = c;
            px[idx + 1] = static_cast<std::uint8_t>(c / 2u + 40u);
            px[idx + 2] = static_cast<std::uint8_t>(255u - c / 2u);
            px[idx + 3] = 255u;
        }
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:px.data() bytesPerRow:w * 4u];
}

void fill_constant_mv_rg16f(id<MTLTexture> tex, float vx, float vy) {
    const std::uint32_t w = static_cast<std::uint32_t>(tex.width);
    const std::uint32_t h = static_cast<std::uint32_t>(tex.height);
    std::vector<__fp16> mv(w * h * 2u);
    for (std::size_t i = 0; i < w * h; ++i) {
        mv[i * 2u + 0] = static_cast<__fp16>(vx);
        mv[i * 2u + 1] = static_cast<__fp16>(vy);
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:mv.data() bytesPerRow:w * 4u];
}

void fill_constant_depth_r32f(id<MTLTexture> tex, float z) {
    const std::uint32_t w = static_cast<std::uint32_t>(tex.width);
    const std::uint32_t h = static_cast<std::uint32_t>(tex.height);
    std::vector<float> d(w * h, z);
    [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:d.data() bytesPerRow:w * 4u];
}

} // namespace

int main() {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            std::cerr << "[FAIL] No Metal device\n";
            return 2;
        }

        UpscalerBridgeConfig cfg{};
        cfg.use_metal4 = true;
        cfg.prefer_chained_temporal_scaler = true;
        cfg.fallback_to_optical_flow = true;

        auto bridge = UpscalerBridge::create((__bridge void*)dev, cfg);
        if (!bridge) {
            std::cerr << "[FAIL] UpscalerBridge::create returned null\n";
            return 1;
        }

        // Test 1: Tier 1A — Chained TemporalScaler (320x180 -> 640x360) + FrameInterpolator
        id<MTLTexture> low_curr = make_test_tex(dev, MTLPixelFormatBGRA8Unorm, 320, 180);
        id<MTLTexture> low_mv = make_test_tex(dev, MTLPixelFormatRG16Float, 320, 180);
        id<MTLTexture> low_depth = make_test_tex(dev, MTLPixelFormatR32Float, 320, 180);
        id<MTLTexture> hi_ui = make_test_tex(dev, MTLPixelFormatBGRA8Unorm, 640, 360);
        fill_constant_mv_rg16f(low_mv, -4.0f, 0.0f);
        fill_constant_depth_r32f(low_depth, 0.5f);

        for (int f = 0; f < 4; ++f) {
            fill_moving_rgba8(low_curr, static_cast<float>(f) * 4.0f);
            UpscalerFramePacket pkt{};
            pkt.source_kind = UpscalerSourceKind::dlss;
            pkt.frame_sequence = static_cast<std::uint64_t>(f + 1);
            pkt.timestamp_ns = static_cast<std::int64_t>(f + 1) * 16'666'667LL;
            pkt.render_width = 320;
            pkt.render_height = 180;
            pkt.output_width = 640;
            pkt.output_height = 360;
            pkt.curr_color_texture = (__bridge void*)low_curr;
            pkt.motion_vectors_texture = (__bridge void*)low_mv;
            pkt.depth_texture = (__bridge void*)low_depth;
            pkt.ui_texture = (__bridge void*)hi_ui;
            pkt.reset_history = (f == 0);

            auto res = bridge->submit(pkt);
            if (!res.ok || res.tier != UpscalerExecutionTier::tier1_chained_upscale_fg ||
                !res.upscaled_color_texture || !res.interpolated_texture) {
                std::cerr << "[FAIL] Tier 1A chained submit failed on frame " << f << ": " << res.error << "\n";
                return 1;
            }
            if (!bridge->wait_for_output(res, 2000)) {
                std::cerr << "[FAIL] Tier 1A chained wait timed out on frame " << f << "\n";
                return 1;
            }
            id<MTLTexture> interp = (__bridge id<MTLTexture>)res.interpolated_texture;
            if (interp.width != 640 || interp.height != 360) {
                std::cerr << "[FAIL] Tier 1A output dims mismatch\n";
                return 1;
            }
        }
        std::cout << "[PASS] Tier 1A Chained TemporalScaler (320x180 -> 640x360) + FrameInterpolator\n";

        // Test 2: Tier 1B — Native-resolution Game MVs + Depth (512x288)
        id<MTLTexture> nat_prev = make_test_tex(dev, MTLPixelFormatBGRA8Unorm, 512, 288);
        id<MTLTexture> nat_curr = make_test_tex(dev, MTLPixelFormatBGRA8Unorm, 512, 288);
        id<MTLTexture> nat_mv = make_test_tex(dev, MTLPixelFormatRG16Float, 512, 288);
        id<MTLTexture> nat_depth = make_test_tex(dev, MTLPixelFormatR32Float, 512, 288);
        fill_moving_rgba8(nat_prev, 0.0f);
        fill_moving_rgba8(nat_curr, 6.0f);
        fill_constant_mv_rg16f(nat_mv, -6.0f, 0.0f);
        fill_constant_depth_r32f(nat_depth, 0.5f);

        {
            UpscalerFramePacket pkt{};
            pkt.source_kind = UpscalerSourceKind::fsr3;
            pkt.frame_sequence = 10;
            pkt.timestamp_ns = 200'000'000LL;
            pkt.render_width = 512;
            pkt.render_height = 288;
            pkt.output_width = 512;
            pkt.output_height = 288;
            pkt.prev_color_texture = (__bridge void*)nat_prev;
            pkt.curr_color_texture = (__bridge void*)nat_curr;
            pkt.motion_vectors_texture = (__bridge void*)nat_mv;
            pkt.depth_texture = (__bridge void*)nat_depth;
            pkt.reset_history = true;

            auto res = bridge->submit(pkt);
            if (!res.ok || res.tier != UpscalerExecutionTier::tier1_game_motion_fg ||
                !bridge->wait_for_output(res, 2000)) {
                std::cerr << "[FAIL] Tier 1B native-res game MV failed: " << res.error << "\n";
                return 1;
            }
        }
        std::cout << "[PASS] Tier 1B Native-Res Game MVs + Depth -> MetalFX\n";

        // Test 3: Tier 2 — Optical-Flow Fallback (no MVs / depth provided)
        {
            UpscalerFramePacket pkt{};
            pkt.source_kind = UpscalerSourceKind::unknown;
            pkt.frame_sequence = 11;
            pkt.timestamp_ns = 216'666'667LL;
            pkt.render_width = 512;
            pkt.render_height = 288;
            pkt.output_width = 512;
            pkt.output_height = 288;
            pkt.prev_color_texture = (__bridge void*)nat_prev;
            pkt.curr_color_texture = (__bridge void*)nat_curr;
            pkt.reset_history = true;

            auto res = bridge->submit(pkt);
            if (!res.ok || res.tier != UpscalerExecutionTier::tier2_optical_flow_fallback ||
                !bridge->wait_for_output(res, 2000)) {
                std::cerr << "[FAIL] Tier 2 optical-flow fallback failed: " << res.error << "\n";
                return 1;
            }
        }
        std::cout << "[PASS] Tier 2 Optical-Flow + MetalFX + Fused Postprocess Fallback\n";

        // Test 4: Burst 8 unwaited chained Metal 4 frames (stresses 4-slot allocator
        // completion fencing, residency retention, and inter-CB barriers).
        {
            std::vector<UpscalerSubmitOutput> burst;
            for (int f = 0; f < 8; ++f) {
                UpscalerFramePacket pkt{};
                pkt.source_kind = UpscalerSourceKind::dlss;
                pkt.frame_sequence = static_cast<std::uint64_t>(20 + f);
                pkt.timestamp_ns = static_cast<std::int64_t>(20 + f) * 16'666'667LL;
                pkt.render_width = 320;
                pkt.render_height = 180;
                pkt.output_width = 640;
                pkt.output_height = 360;
                pkt.curr_color_texture = (__bridge void*)low_curr;
                pkt.motion_vectors_texture = (__bridge void*)low_mv;
                pkt.depth_texture = (__bridge void*)low_depth;
                pkt.ui_texture = (__bridge void*)hi_ui;
                pkt.reset_history = (f == 0);
                auto res = bridge->submit(pkt);
                if (!res.ok) {
                    std::cerr << "[FAIL] Burst frame " << f << " failed: " << res.error << "\n";
                    return 1;
                }
                burst.push_back(std::move(res));
            }
            if (!bridge->wait_for_output(burst.back(), 4000)) {
                std::cerr << "[FAIL] Burst final wait timed out\n";
                return 1;
            }
            std::cout << "[PASS] Tier 1A Unwaited 8-Frame Chained Metal 4 Burst\n";
        }

        const auto st = bridge->stats();
        if (st.tier1_chained_frames != 12 || st.tier1_game_mv_frames != 1 ||
            st.tier2_fallback_frames != 1 || st.total_submitted != 14) {
            std::cerr << "[FAIL] Stats mismatch: total=" << st.total_submitted << "\n";
            return 1;
        }

        // Test 5: Tier 1B with world_to_view camera matrix, depth_reversed, NaN dt, and UINT64_MAX wait
        {
            UpscalerFramePacket pkt{};
            pkt.source_kind = UpscalerSourceKind::fsr3;
            pkt.frame_sequence = 30;
            pkt.timestamp_ns = 600'000'000LL;
            pkt.delta_time_sec = std::numeric_limits<float>::quiet_NaN();
            pkt.render_width = 512; pkt.render_height = 288;
            pkt.output_width = 512; pkt.output_height = 288;
            pkt.prev_color_texture = (__bridge void*)nat_prev;
            pkt.curr_color_texture = (__bridge void*)nat_curr;
            pkt.motion_vectors_texture = (__bridge void*)nat_mv;
            pkt.depth_texture = (__bridge void*)nat_depth;
            pkt.motion_vector_scale_x = -1.0f;
            pkt.depth_reversed = true;
            pkt.has_camera_matrices = true;
            pkt.world_to_view = {1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  2, -3, 5, 1};
            pkt.view_to_clip  = {1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  0,  0, 0, 1};
            pkt.reset_history = true;
            auto res = bridge->submit(pkt);
            if (!res.ok || res.tier != UpscalerExecutionTier::tier1_game_motion_fg ||
                !bridge->wait_for_output(res, std::numeric_limits<std::uint64_t>::max())) {
                std::cerr << "[FAIL] Test 5 Tier 1B camera+NaN+timeout_max failed: " << res.error << "\n";
                return 1;
            }
            std::cout << "[PASS] Tier 1B Camera Matrix + NaN dt + UINT64_MAX timeout guard\n";
        }

        // Test 6: +inf determinant matrix guard, invalid 0-height upscale rejection, and hudless-only Tier 1B
        {
            UpscalerFramePacket bad_out{};
            bad_out.render_width = 320; bad_out.render_height = 180;
            bad_out.output_width = 640; bad_out.output_height = 0;
            bad_out.curr_color_texture = (__bridge void*)nat_curr;
            bad_out.motion_vectors_texture = (__bridge void*)nat_mv;
            bad_out.depth_texture = (__bridge void*)nat_depth;
            if (bridge->submit(bad_out).ok) {
                std::cerr << "[FAIL] Test 6 accepted output_height=0 upscaling\n";
                return 1;
            }

            UpscalerFramePacket inf_det{};
            inf_det.source_kind = UpscalerSourceKind::fsr3;
            inf_det.frame_sequence = 31;
            inf_det.timestamp_ns = 616'666'667LL;
            inf_det.render_width = 512; inf_det.render_height = 288;
            inf_det.output_width = 512; inf_det.output_height = 288;
            inf_det.prev_color_texture = (__bridge void*)nat_prev;
            inf_det.hudless_color_texture = (__bridge void*)nat_curr; // curr_color_texture intentionally null!
            inf_det.motion_vectors_texture = (__bridge void*)nat_mv;
            inf_det.depth_texture = (__bridge void*)nat_depth;
            inf_det.has_camera_matrices = true;
            // det = 1e39 overflows float32 to +inf -> must NOT invert into zero->NaN!
            inf_det.world_to_view = {1e13f, 0, 0, 0,  0, 1e13f, 0, 0,  0, 0, 1e13f, 0,  0, 0, 0, 1};
            inf_det.view_to_clip  = {1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  0, 0, 0, 1};
            auto res = bridge->submit(inf_det);
            if (!res.ok || res.tier != UpscalerExecutionTier::tier1_game_motion_fg ||
                !bridge->wait_for_output(res, 2000)) {
                std::cerr << "[FAIL] Test 6 hudless-only + +inf det guard failed: " << res.error << "\n";
                return 1;
            }
            std::cout << "[PASS] Tier 1B +inf Determinant Guard + Invalid Dim Rejection + Hudless-Only Packet\n";
        }

        std::cout << "[PASS] UpscalerBridge Stats (metal4=" << st.metal4_active
                  << " chained=" << st.tier1_chained_frames
                  << " game_mv=" << st.tier1_game_mv_frames
                  << " tier2=" << st.tier2_fallback_frames << ")\n";
    }
    return 0;
}
