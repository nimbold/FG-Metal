// SPDX-License-Identifier: Apache-2.0
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "ffx_optical_flow.hpp"
#include "metal_backend.hpp"
#include "metal_display_pacer.hpp"
#include "framegen/api.h"
#include "framegen/frame_generator.hpp"
#include "framegen/metal.hpp"
#include "framegen/metal_api.h"
#include "../adapters/d3dmetal/upscaler_bridge.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <thread>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <vector>

namespace {

using framegen::metal::detail::FfxOpticalFlowPipeline;

std::uint8_t eval_bg_luma(int x, int y) {
    const double fx = static_cast<double>(x);
    const double fy = static_cast<double>(y);
    double v = 128.0
             + 42.0 * std::sin(fx * 0.047 + fy * 0.031)
             + 30.0 * std::cos(fx * 0.13 - fy * 0.09)
             + 24.0 * std::sin((fx + fy) * 0.27);
    const int gx = ((x % 37) + 37) % 37;
    const int gy = ((y % 43) + 43) % 43;
    if (gx < 10 && gy < 10) v += 45.0;
    else if (gx >= 20 && gx < 28 && gy >= 18 && gy < 28) v -= 45.0;
    if ((((x * 3 + y * 5) % 29) + 29) % 29 < 6) v += 22.0;
    if (v < 16.0) v = 16.0;
    if (v > 235.0) v = 235.0;
    return static_cast<std::uint8_t>(std::lrint(v));
}

std::uint8_t eval_fg_luma(int x, int y) {
    const double fx = static_cast<double>(x);
    const double fy = static_cast<double>(y);
    double v = 135.0
             + 50.0 * std::cos(fx * 0.19 - fy * 0.11)
             + 35.0 * std::sin(fx * 0.31 + fy * 0.23);
    const int gx = ((x % 19) + 19) % 19;
    const int gy = ((y % 23) + 23) % 23;
    if (gx < 7 && gy < 7) v += 50.0;
    if (v < 16.0) v = 16.0;
    if (v > 235.0) v = 235.0;
    return static_cast<std::uint8_t>(std::lrint(v));
}

id<MTLTexture> make_shared_tex(id<MTLDevice> dev, MTLPixelFormat fmt, int w, int h, MTLTextureUsage usage) {
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                 width:static_cast<NSUInteger>(w)
                                                                                height:static_cast<NSUInteger>(h)
                                                                             mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = usage;
    return [dev newTextureWithDescriptor:d];
}

void upload_scene(id<MTLTexture> tex, int dx, int dy, bool has_fg, int fg_dx, int fg_dy, bool black = false) {
    const int w = static_cast<int>(tex.width);
    const int h = static_cast<int>(tex.height);
    std::vector<std::uint8_t> buf(static_cast<std::size_t>(w) * static_cast<std::size_t>(h) * 4u);
    for (int y = 0; y < h; ++y) {
        for (int x = 0; x < w; ++x) {
            std::uint8_t l = 16;
            if (!black) {
                if (has_fg && x >= 192 + fg_dx && x < 320 + fg_dx && y >= 192 + fg_dy && y < 320 + fg_dy) {
                    l = eval_fg_luma(x - fg_dx, y - fg_dy);
                } else {
                    l = eval_bg_luma(x - dx, y - dy);
                }
            }
            const std::size_t p = (static_cast<std::size_t>(y) * static_cast<std::size_t>(w) + static_cast<std::size_t>(x)) * 4u;
            buf[p + 0] = l;
            buf[p + 1] = l;
            buf[p + 2] = l;
            buf[p + 3] = 255;
        }
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, static_cast<NSUInteger>(w), static_cast<NSUInteger>(h))
           mipmapLevel:0
             withBytes:buf.data()
           bytesPerRow:static_cast<NSUInteger>(w) * 4u];
}

float half_to_float(std::uint16_t value) {
    const std::uint32_t sign = static_cast<std::uint32_t>(value & 0x8000u) << 16;
    std::uint32_t exponent = (value >> 10) & 0x1fu;
    std::uint32_t mantissa = value & 0x03ffu;
    std::uint32_t bits = 0;
    if (exponent == 0) {
        if (!mantissa) bits = sign;
        else {
            int shift = 0;
            while ((mantissa & 0x0400u) == 0) { mantissa <<= 1; ++shift; }
            mantissa &= 0x03ffu;
            bits = sign | ((127u - 15u - static_cast<std::uint32_t>(shift) + 1u) << 23) | (mantissa << 13);
        }
    } else if (exponent == 0x1fu) {
        bits = sign | 0x7f800000u | (mantissa << 13);
    } else {
        bits = sign | ((exponent + 112u) << 23) | (mantissa << 13);
    }
    float res = 0.0f;
    std::memcpy(&res, &bits, sizeof(res));
    return res;
}

double compute_interior_epe(id<MTLTexture> mv, float exp_vx, float exp_vy,
                            bool fg_only = false, bool bg_only = false) {
    const int w = static_cast<int>(mv.width);
    const int h = static_cast<int>(mv.height);
    std::vector<std::uint16_t> raw(static_cast<std::size_t>(w) * static_cast<std::size_t>(h) * 2u);
    [mv getBytes:raw.data()
     bytesPerRow:static_cast<NSUInteger>(w) * 4u
      fromRegion:MTLRegionMake2D(0, 0, static_cast<NSUInteger>(w), static_cast<NSUInteger>(h))
     mipmapLevel:0];

    double sum = 0.0;
    std::size_t cnt = 0;
    for (int y = 32; y < h - 32; ++y) {
        for (int x = 32; x < w - 32; ++x) {
            const bool in_fg = (x >= 208 && x < 304 && y >= 208 && y < 304);
            const bool near_fg = (x >= 160 && x < 352 && y >= 160 && y < 352);
            if (fg_only && !in_fg) continue;
            if (bg_only && near_fg) continue;
            const std::size_t p = (static_cast<std::size_t>(y) * static_cast<std::size_t>(w) + static_cast<std::size_t>(x)) * 2u;
            const float vx = half_to_float(raw[p + 0]);
            const float vy = half_to_float(raw[p + 1]);
            sum += std::hypot(vx - exp_vx, vy - exp_vy);
            ++cnt;
        }
    }
    return cnt > 0 ? (sum / static_cast<double>(cnt)) : -1.0;
}

} // namespace

int main() {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            std::printf("SKIP: no Metal device available\n");
            return 77;
        }
        id<MTLCommandQueue> q = [dev newCommandQueue];

        // An uncapped update must wake an outstanding low-FPS wait.
        // A second drawable caller shares the same pacer and EMA.
        {
            using namespace std::chrono_literals;
            framegen::metal::MetalDisplayPacer display;
            CAMetalLayer* layer = [CAMetalLayer layer];
            layer.drawableSize = CGSizeMake(512, 512);
            framegen::pacing::VrrPacerConfig config{};
            config.cap_mode = framegen::pacing::FpsCapMode::explicit_fps;
            config.explicit_fps = 0.5;
            display.set_config(config);
            display.pace_before_next_drawable(layer);
            const auto start = std::chrono::steady_clock::now();
            auto request = [&] { @autoreleasepool { display.pace_before_next_drawable(layer); } };
            std::thread first(request), second(request);
            std::this_thread::sleep_for(30ms);
            display.set_config({});
            first.join();
            second.join();
            if (std::chrono::steady_clock::now() - start > 1s || !std::isfinite(display.measured_fps())) {
                std::fprintf(stderr, "FAIL: display pacer ignored cap change\n");
                return 1;
            }
        }

        auto kernels = FfxOpticalFlowPipeline::compile(dev);
        if (!kernels) {
            std::fprintf(stderr, "FAIL: compile kernels: %s\n", kernels.error().message.c_str());
            return 1;
        }
        auto pipe_res = FfxOpticalFlowPipeline::create_stream(*kernels);
        auto other = FfxOpticalFlowPipeline::create_stream(*kernels);
        if (!pipe_res || !other || (*pipe_res)->scd_output_buffer() == (*other)->scd_output_buffer()) {
            std::fprintf(stderr, "FAIL: streams require separate scene history\n");
            return 1;
        }
        auto& pipe = *pipe_res;

        // Test 1: Resource allocation and resize
        if (auto r = pipe->ensure_resources(512, 512, MTLPixelFormatBGRA8Unorm); !r) {
            std::fprintf(stderr, "FAIL: ensure_resources 512x512: %s\n", r.error().message.c_str());
            return 1;
        }
        if (auto r = pipe->ensure_resources(640, 360, MTLPixelFormatBGRA8Unorm); !r) {
            std::fprintf(stderr, "FAIL: ensure_resources 640x360: %s\n", r.error().message.c_str());
            return 1;
        }
        std::printf("PASS: Test 1 (create + resize)\n");

        // Test 2: Optical flow accuracy on 512x512
        const int W = 512, H = 512;
        id<MTLTexture> texA = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead);
        id<MTLTexture> texB = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead);
        id<MTLTexture> mv   = make_shared_tex(dev, MTLPixelFormatRG16Float, W, H, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

        FfxOpticalFlowPipeline::Options opts{};
        auto run_of = [&](bool reset) -> bool {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            auto r = pipe->encode_optical_flow(cb, texA, texB, mv, reset, opts);
            if (!r) {
                std::fprintf(stderr, "FAIL: encode_optical_flow: %s\n", r.error().message.c_str());
                return false;
            }
            [cb commit];
            [cb waitUntilCompleted];
            return cb.status == MTLCommandBufferStatusCompleted;
        };

        upload_scene(texA, 0, 0, false, 0, 0);
        upload_scene(texB, 0, 0, false, 0, 0);
        if (!run_of(true)) return 1;
        const double epe_static = compute_interior_epe(mv, 0.0f, 0.0f);

        upload_scene(texB, 2, 0, false, 0, 0);
        if (!run_of(true)) return 1;
        const double epe_slow = compute_interior_epe(mv, -2.0f, 0.0f);

        upload_scene(texB, 24, -8, false, 0, 0);
        if (!run_of(true)) return 1;
        const double epe_fast = compute_interior_epe(mv, -24.0f, 8.0f);

        upload_scene(texA, 0, 0, true, 0, 0);
        upload_scene(texB, 0, 0, true, 20, 0);
        if (!run_of(true)) return 1;
        const double epe_bg = compute_interior_epe(mv, 0.0f, 0.0f, false, true);
        const double epe_fg = compute_interior_epe(mv, -20.0f, 0.0f, true, false);

        std::printf("INFO: Test 2 EPE static=%.4f slow2=%.4f fast24=%.4f bg=%.4f fg=%.4f\n",
                    epe_static, epe_slow, epe_fast, epe_bg, epe_fg);
        if (epe_static > 0.1 || epe_slow > 0.25 || epe_fast > 1.0 || epe_bg > 0.1 || epe_fg > 1.0) {
            std::fprintf(stderr, "FAIL: Test 2 EPE exceeded threshold\n");
            return 1;
        }
        std::printf("PASS: Test 2 (optical flow accuracy)\n");

        // Test 3: GPU SCD detection & automatic MV zeroing
        upload_scene(texA, 0, 0, false, 0, 0);
        upload_scene(texB, 24, -8, false, 0, 0);
        if (!run_of(true)) return 1;
        const auto* scd = static_cast<const std::uint32_t*>(pipe->scd_output_buffer().contents);
        if (scd[3] != 0u) {
            std::fprintf(stderr, "FAIL: Test 3 false positive SCD on fast_pan_24px\n");
            return 1;
        }

        upload_scene(texB, 0, 0, false, 0, 0, true); // hard cut to black
        // Seed another stream with black between the pan and cut. Sharing
        // histogram storage would hide the cut on the first stream.
        id<MTLCommandBuffer> black = [q commandBuffer];
        if (!(*other)->encode_optical_flow(black, texB, texB, nil, true, opts)) return 1;
        [black commit];
        [black waitUntilCompleted];
        if (black.status != MTLCommandBufferStatusCompleted ||
            (*other)->fullres_motion_texture() == pipe->fullres_motion_texture()) return 1;
        if (!run_of(false)) return 1;
        if (scd[3] != 1u) {
            std::fprintf(stderr, "FAIL: Test 3 missed SCD on hard cut to black\n");
            return 1;
        }
        const double epe_cut_zero = compute_interior_epe(mv, 0.0f, 0.0f);
        if (epe_cut_zero > 0.001) {
            std::fprintf(stderr, "FAIL: Test 3 MV not zeroed on scene cut (epe=%.4f)\n", epe_cut_zero);
            return 1;
        }
        std::printf("PASS: Test 3 (GPU SCD + automatic MV zeroing)\n");

        // Re-enabling detection must seed from the supplied previous frame,
        // even if the last enabled pair ended on a completely black frame.
        opts.enable_scd = false;
        upload_scene(texB, 0, 0, false, 0, 0);
        if (!run_of(false)) return 1;
        opts.enable_scd = true;
        if (!run_of(false) || scd[3] != 0u) {
            std::fprintf(stderr, "FAIL: stale histogram after re-enabling SCD\n");
            return 1;
        }

        // 194 = 3 * 64 + 2. Only the remainder columns change.
        {
            constexpr int w = 194, h = 192;
            auto first = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, w, h, MTLTextureUsageShaderRead);
            auto last = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, w, h, MTLTextureUsageShaderRead);
            std::vector<std::uint32_t> pixels(w * h, 0xff000000u);
            const auto region = MTLRegionMake2D(0, 0, w, h);
            [first replaceRegion:region mipmapLevel:0 withBytes:pixels.data() bytesPerRow:w * 4];
            for (int y = 0; y < h; ++y) pixels[y * w + w - 1] = 0xffffffffu;
            [last replaceRegion:region mipmapLevel:0 withBytes:pixels.data() bytesPerRow:w * 4];
            auto sensitive = opts;
            sensitive.scd_threshold = 0.001f;
            for (int pass = 0; pass < 8; ++pass) {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                if (!pipe->encode_optical_flow(cb, first, last, nil, true, sensitive)) return 1;
                [cb commit];
                [cb waitUntilCompleted];
                if (cb.status != MTLCommandBufferStatusCompleted || scd[3] != 1u) {
                    std::fprintf(stderr, "FAIL: SCD missed right edge on pass %d\n", pass);
                    return 1;
                }
            }
        }

        // Test 4: Separable HUD stability pass
        id<MTLTexture> hudM   = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead);
        id<MTLTexture> hudOut = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
        const std::size_t nPx = static_cast<std::size_t>(W) * static_cast<std::size_t>(H);
        std::vector<std::uint8_t> bA(nPx * 4u), bB(nPx * 4u), bM(nPx * 4u), bGT(nPx * 4u), bOut(nPx * 4u);
        for (int y = 0; y < H; ++y) {
            for (int x = 0; x < W; ++x) {
                const std::size_t p = (static_cast<std::size_t>(y) * W + x) * 4u;
                std::uint8_t bgA, bgB, bgM;
                if (x >= 50 && x < 200 && y >= 50 && y < 200) {
                    bgA = static_cast<std::uint8_t>(std::lrint(120.0 + 10.0 * std::sin(x * 0.08 + y * 0.05)));
                    bgB = static_cast<std::uint8_t>(std::lrint(120.0 + 10.0 * std::sin((x - 12) * 0.08 + y * 0.05)));
                    bgM = static_cast<std::uint8_t>(std::lrint(120.0 + 10.0 * std::sin((x - 6) * 0.08 + y * 0.05)));
                } else {
                    bgA = eval_bg_luma(x, y);
                    bgB = eval_bg_luma(x - 16, y);
                    bgM = eval_bg_luma(x - 8, y);
                }
                const bool isSolid = (x >= 50 && x < 250 && y >= 400 && y < 430);
                const bool isThin  = ((x == 350 && std::abs(y - 250) <= 25) || (y == 250 && std::abs(x - 350) <= 25));
                std::uint8_t vA = bgA, vB = bgB, vGT = bgM, vM = bgM;
                if (isSolid) { vA = vB = vGT = 220; vM = 156; }
                else if (isThin) { vA = vB = vGT = 245; vM = 181; }
                for (int c = 0; c < 3; ++c) {
                    bA[p + c] = vA; bB[p + c] = vB; bM[p + c] = vM; bGT[p + c] = vGT;
                }
                bA[p + 3] = bB[p + 3] = bM[p + 3] = bGT[p + 3] = 255;
            }
        }
        [texA replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:bA.data() bytesPerRow:W * 4];
        [texB replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:bB.data() bytesPerRow:W * 4];
        [hudM replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:bM.data() bytesPerRow:W * 4];

        id<MTLCommandBuffer> cbH = [q commandBuffer];
        if (auto r = pipe->encode_hud_stability(cbH, texA, texB, hudM, hudOut, opts); !r) {
            std::fprintf(stderr, "FAIL: encode_hud_stability: %s\n", r.error().message.c_str());
            return 1;
        }
        [cbH commit];
        [cbH waitUntilCompleted];
        [hudOut getBytes:bOut.data() bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];

        double mae_thin = 0.0, mae_solid = 0.0, mae_lowc = 0.0;
        std::size_t c_thin = 0, c_solid = 0, c_lowc = 0;
        for (int y = 0; y < H; ++y) {
            for (int x = 0; x < W; ++x) {
                const std::size_t p = (static_cast<std::size_t>(y) * W + x) * 4u;
                const double err = std::fabs(static_cast<double>(bOut[p]) - static_cast<double>(bGT[p])) / 255.0;
                if ((x == 350 && std::abs(y - 250) <= 25) || (y == 250 && std::abs(x - 350) <= 25)) {
                    mae_thin += err; ++c_thin;
                } else if (x >= 50 && x < 250 && y >= 400 && y < 430) {
                    mae_solid += err; ++c_solid;
                } else if (x >= 66 && x < 184 && y >= 66 && y < 184) {
                    mae_lowc += err; ++c_lowc;
                }
            }
        }
        mae_thin /= static_cast<double>(c_thin);
        mae_solid /= static_cast<double>(c_solid);
        mae_lowc /= static_cast<double>(c_lowc);
        std::printf("INFO: Test 4 HUD MAE thin=%.5f solid=%.5f lowContrastMoving=%.5f\n",
                    mae_thin, mae_solid, mae_lowc);
        if (mae_thin != 0.0 || mae_solid != 0.0 || mae_lowc > 0.001) {
            std::fprintf(stderr, "FAIL: Test 4 HUD MAE exceeded threshold\n");
            return 1;
        }
        std::printf("PASS: Test 4 (separable HUD stability)\n");

        // An isolated HDR reticle at a partial tile, surrounded by motion.
        // Neither its extended-range color nor its alpha may be quantized.
        {
            constexpr int width = 67, height = 65;
            auto make = [&] {
                return make_shared_tex(dev, MTLPixelFormatRGBA16Float, width, height,
                                       MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
            };
            auto a = make(), b = make(), mid = make(), out = make();
            constexpr std::uint16_t dot[] = {0x4000, 0x3801, 0x3400, 0x3a00};
            const MTLRegion point = MTLRegionMake2D(width - 2, height - 2, 1, 1);
            std::vector<std::uint16_t> pixels(width * height * 4);
            for (auto tex : {a, mid, b}) {
                if (tex == b) std::fill(pixels.begin(), pixels.end(), 0x3800);
                [tex replaceRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0
                         withBytes:pixels.data() bytesPerRow:width * 8];
                if (tex != mid) [tex replaceRegion:point mipmapLevel:0 withBytes:dot bytesPerRow:8];
            }
            // A second reticle fades out with constant RGB. Preserve its
            // intermediate alpha rather than pinning the invisible endpoint.
            const MTLRegion fade = MTLRegionMake2D(16, 16, 1, 1);
            constexpr std::uint16_t invisible[] = {0x4000, 0x3801, 0x3400, 0};
            constexpr std::uint16_t fading[] = {0x4000, 0x3801, 0x3400, 0x3600};
            [a replaceRegion:fade mipmapLevel:0 withBytes:dot bytesPerRow:8];
            [b replaceRegion:fade mipmapLevel:0 withBytes:invisible bytesPerRow:8];
            [mid replaceRegion:fade mipmapLevel:0 withBytes:fading bytesPerRow:8];
            auto cb = [q commandBuffer];
            if (!pipe->encode_hud_stability(cb, a, b, mid, out, opts)) return 1;
            [cb commit];
            [cb waitUntilCompleted];
            std::uint16_t value[4]{};
            [out getBytes:value bytesPerRow:8 fromRegion:point mipmapLevel:0];
            if (cb.status != MTLCommandBufferStatusCompleted || std::memcmp(dot, value, sizeof(dot))) {
                std::fprintf(stderr, "FAIL: HDR reticle changed\n");
                return 1;
            }
            [out getBytes:value bytesPerRow:8 fromRegion:fade mipmapLevel:0];
            if (std::memcmp(fading, value, sizeof(fading))) {
                std::fprintf(stderr, "FAIL: HUD fade snapped to endpoint\n");
                return 1;
            }
        }

        // Test 5: End-to-end encode_interpolate (when MTLFXFrameInterpolator is supported)
        if (pipe->supports_metalfx_interpolator()) {
            upload_scene(texA, 0, 0, false, 0, 0);
            upload_scene(texB, 4, 0, false, 0, 0);
            id<MTLTexture> interpOut = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, W, H,
                                                       MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
            for (int step = 0; step < 3; ++step) {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                auto r = pipe->encode_interpolate(cb, texA, step == 0 ? texA : texB, interpOut,
                                                  1.0f / 60.0f, step == 0, opts);
                if (!r) {
                    std::fprintf(stderr, "FAIL: encode_interpolate step %d: %s\n", step, r.error().message.c_str());
                    return 1;
                }
                [cb commit];
                [cb waitUntilCompleted];
                if (cb.status != MTLCommandBufferStatusCompleted) {
                    std::fprintf(stderr, "FAIL: encode_interpolate CB status=%ld\n", static_cast<long>(cb.status));
                    return 1;
                }
                if (step == 0) {
                    [interpOut getBytes:bOut.data() bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                    [texA getBytes:bA.data() bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                    if (bOut != bA) {
                        std::fprintf(stderr, "FAIL: repeated frame changed\n");
                        return 1;
                    }
                }
            }
            std::uint8_t px[4]{};
            [interpOut getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(256, 256, 1, 1) mipmapLevel:0];
            if (px[3] == 0) {
                std::fprintf(stderr, "FAIL: Test 5 center pixel alpha is 0\n");
                return 1;
            }
            std::printf("PASS: Test 5 (end-to-end encode_interpolate, center=(%u,%u,%u,%u))\n",
                        px[0], px[1], px[2], px[3]);
        } else {
            std::printf("INFO: Test 5 skipped (MTLFXFrameInterpolator unsupported on this OS)\n");
        }

        // Test 6: MetalBackend via Device::create + FrameGenerator (FRAMEGEN_METAL_BACKEND=FFX_METALFX)
        if (pipe->supports_metalfx_interpolator()) {
            const char* old_backend = std::getenv("FRAMEGEN_METAL_BACKEND");
            const char* old_weights = std::getenv("FRAMEGEN_MODEL_WEIGHTS");
            std::string saved_backend = old_backend ? old_backend : "";
            std::string saved_weights = old_weights ? old_weights : "";

            setenv("FRAMEGEN_METAL_BACKEND", "FFX_METALFX", 1);
            setenv("FRAMEGEN_MODEL_WEIGHTS", "/nonexistent/rife.fgweights", 1);

            auto dev_res = framegen::metal::Device::create(dev);
            if (!dev_res) {
                std::fprintf(stderr, "FAIL: Test 6 Device::create(FFX_METALFX): %s\n",
                             dev_res.error().message.c_str());
                return 1;
            }
            auto fg_res = framegen::FrameGenerator::create(dev_res->backend());
            if (!fg_res) {
                std::fprintf(stderr, "FAIL: Test 6 FrameGenerator::create: %s\n",
                             fg_res.error().message.c_str());
                return 1;
            }

            upload_scene(texA, 0, 0, false, 0, 0);
            upload_scene(texB, 4, 0, false, 0, 0);
            auto wrapA = dev_res->wrap_texture(texA, framegen::ColorSpace::srgb, framegen::AlphaMode::opaque);
            auto wrapB = dev_res->wrap_texture(texB, framegen::ColorSpace::srgb, framegen::AlphaMode::opaque);
            if (!wrapA || !wrapB) {
                std::fprintf(stderr, "FAIL: Test 6 wrap_texture\n");
                return 1;
            }

            for (int step = 0; step < 3; ++step) {
                framegen::FrameSubmission sub{};
                sub.previous.texture = *wrapA;
                sub.previous.timing.clock_domain = 1;
                sub.previous.timing.sequence = static_cast<std::uint64_t>(step * 2 + 1);
                sub.previous.timing.timestamp_ns = static_cast<std::int64_t>(step) * 16666667LL;
                sub.current.texture = (step == 0) ? *wrapA : *wrapB;
                sub.current.timing.clock_domain = 1;
                sub.current.timing.sequence = static_cast<std::uint64_t>(step * 2 + 2);
                sub.current.timing.timestamp_ns = static_cast<std::int64_t>(step + 1) * 16666667LL;
                sub.interpolation = 0.5F;
                sub.reset_history = (step == 0);

                auto gen_res = fg_res->submit(sub);
                if (!gen_res) {
                    std::fprintf(stderr, "FAIL: Test 6 submit step %d: %s\n",
                                 step, gen_res.error().message.c_str());
                    return 1;
                }
                if (auto w = gen_res->completion->wait(); !w) {
                    std::fprintf(stderr, "FAIL: Test 6 wait step %d: %s\n",
                                 step, w.error().message.c_str());
                    return 1;
                }
                id<MTLTexture> out_mtl = dev_res->native_texture(gen_res->texture);
                if (!out_mtl || out_mtl.width != static_cast<NSUInteger>(W) ||
                    out_mtl.pixelFormat != texA.pixelFormat) {
                    std::fprintf(stderr, "FAIL: Test 6 invalid output texture\n");
                    return 1;
                }
            }

            // Opposite masks for the same pair must follow the chosen UI
            // endpoint even with temporal processing disabled.
            auto mask = [&](std::uint8_t coverage) {
                auto tex = make_shared_tex(dev, MTLPixelFormatR8Unorm, W, H, MTLTextureUsageShaderRead);
                std::vector<std::uint8_t> data(W * H, coverage);
                [tex replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:data.data() bytesPerRow:W];
                return dev_res->wrap_texture(tex, framegen::ColorSpace::unknown, framegen::AlphaMode::opaque);
            };
            auto full = mask(255), empty = mask(0);
            if (!full || !empty) return 1;
            framegen::FrameSubmission masked{};
            masked.previous.texture = *wrapA;
            masked.current.texture = *wrapB;
            masked.previous.timing = {11, 100000000, 1};
            masked.current.timing = {12, 116666667, 1};
            masked.previous.optional_inputs.ui_mask = *full;
            masked.current.optional_inputs.ui_mask = *empty;
            masked.hud_options.mode = framegen::HudMode::automatic_protection;
            masked.interpolation = 0.5F;
            for (int pass = 0; pass < 3; ++pass) {
                masked.hud_options.ui_source = pass == 1 ? framegen::UiTemporalSource::current_frame
                                                        : framegen::UiTemporalSource::previous_frame;
                masked.hud_options.debug_visualization = pass == 2 ? framegen::HudDebugVisualization::disabled
                    : framegen::HudDebugVisualization::stabilized_mask;
                auto result = fg_res->submit(masked);
                if (!result || !result->completion->wait()) return 1;
                auto copy = [q commandBuffer];
                auto blit = [copy blitCommandEncoder];
                [blit copyFromTexture:dev_res->native_texture(result->texture) toTexture:hudOut];
                [blit endEncoding];
                [copy commit];
                [copy waitUntilCompleted];
                [hudOut getBytes:bOut.data() bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                [texA getBytes:bA.data() bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                if (copy.status != MTLCommandBufferStatusCompleted ||
                    (pass == 2 ? bOut != bA : bOut[0] != (pass == 0 ? 255 : 0))) {
                    std::fprintf(stderr, "FAIL: selected HUD mask pass %d\n", pass);
                    return 1;
                }
            }

            // A replay must compare the submitted endpoints again. Using
            // the last current histogram compares black to itself instead.
            auto black_tex = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead);
            std::vector<std::uint32_t> black_pixels(W * H, 0xff000000u);
            [black_tex replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0
                           withBytes:black_pixels.data() bytesPerRow:W * 4];
            auto dark = dev_res->wrap_texture(black_tex, framegen::ColorSpace::srgb, framegen::AlphaMode::opaque);
            if (!dark) return 1;
            auto backend = dev_res->backend();
            auto stream = std::dynamic_pointer_cast<framegen::metal::detail::MetalBackendStreamState>(
                backend->create_stream_state());
            if (!stream) return 1;
            framegen::FrameSubmission cut{};
            cut.backend_stream_state = stream;
            cut.previous.texture = *wrapA;
            cut.previous.timing = {1, 0, 1};
            cut.current.texture = *dark;
            cut.current.timing = {2, 16666667, 1};
            cut.hud_options.mode = framegen::HudMode::automatic_protection;
            for (int pass = 0; pass < 3; ++pass) {
                if (pass == 2) {
                    cut.previous.timing = {3, 33333334, 1};
                    cut.current.timing = {4, 50000001, 1};
                }
                auto result = backend->submit(cut);
                if (!result || !result->completion->wait()) return 1;
                auto flags = static_cast<const std::uint32_t*>(stream->ffx_of_pipeline->scd_output_buffer().contents);
                if (!flags || flags[3] != 1u) {
                    std::fprintf(stderr, "FAIL: scene cut lost on pass %d\n", pass);
                    return 1;
                }
            }

            // Stale temporal fallback may render, but must never move the
            // live HUD cursor backwards or replace the current histogram.
            cut.temporal_quality.policy = framegen::TemporalQualityPolicy::continuous_source_blend;
            auto latest = backend->submit(cut);
            if (!latest || !latest->completion->wait()) return 1;
            auto stale = cut;
            stale.previous.timing = {1, 0, 1};
            stale.current.timing = {2, 16666667, 1};
            auto fallback = backend->submit(stale);
            if (!fallback || !fallback->completion->wait() || stream->hud.pair_curr_seq != 4 ||
                stream->ffx_last_timing.sequence != 4) {
                std::fprintf(stderr, "FAIL: stale request replaced active stream history\n");
                return 1;
            }

            // Reuse one stream at fixed dimensions while changing the native
            // pixel format. Exercise both intermediate pools and history.
            for (auto format : {MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA8Unorm}) {
                auto tex = make_shared_tex(dev, format, W, H, MTLTextureUsageShaderRead);
                const int pitch = W * (format == MTLPixelFormatRGBA16Float ? 8 : 4);
                std::vector<std::uint8_t> pixels(pitch * H);
                [tex replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:pixels.data() bytesPerRow:pitch];
                auto wrapped = dev_res->wrap_texture(tex, framegen::ColorSpace::srgb, framegen::AlphaMode::opaque);
                if (!wrapped) return 1;
                framegen::FrameSubmission sub{};
                sub.previous.texture = sub.current.texture = *wrapped;
                sub.previous.timing = {1, std::numeric_limits<std::int64_t>::min() + 1, 1};
                sub.current.timing = {2, std::numeric_limits<std::int64_t>::max(), 1};
                sub.reset_history = true;
                sub.hud_options.mode = framegen::HudMode::automatic_protection;
                sub.temporal_quality.policy = framegen::TemporalQualityPolicy::continuous_source_blend;
                auto result = fg_res->submit(sub);
                if (!result || !result->completion->wait() ||
                    dev_res->native_texture(result->texture).pixelFormat != format) {
                    std::fprintf(stderr, "FAIL: wrong pooled output format %lu\n", static_cast<unsigned long>(format));
                    return 1;
                }
            }

            if (old_backend) setenv("FRAMEGEN_METAL_BACKEND", saved_backend.c_str(), 1);
            else unsetenv("FRAMEGEN_METAL_BACKEND");
            if (old_weights) setenv("FRAMEGEN_MODEL_WEIGHTS", saved_weights.c_str(), 1);
            else unsetenv("FRAMEGEN_MODEL_WEIGHTS");
            std::printf("PASS: Test 6 (MetalBackend FFX_METALFX via FrameGenerator)\n");
        }

        // Test 7: Game-supplied MV + Depth interpolation (encode_interpolate_with_game_motion)
        if (pipe->supports_metalfx_interpolator()) {
            upload_scene(texA, 0, 0, false, 0, 0);
            upload_scene(texB, 4, 0, false, 0, 0);

            id<MTLTexture> gameMV = make_shared_tex(dev, MTLPixelFormatRG16Float, W, H, MTLTextureUsageShaderRead);
            id<MTLTexture> gameDepth = make_shared_tex(dev, MTLPixelFormatR32Float, W, H, MTLTextureUsageShaderRead);
            id<MTLTexture> gameOut = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, W, H,
                                                     MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

            // Fill RG16Float with (-4.0, 0.0) and R32Float with 0.5
            std::vector<std::uint16_t> mv_raw(static_cast<std::size_t>(W) * H * 2u);
            // -4.0 in IEEE 754 binary16 = 0xC400, 0.0 = 0x0000
            for (std::size_t i = 0; i < static_cast<std::size_t>(W) * H; ++i) {
                mv_raw[i * 2u + 0u] = 0xC400u;
                mv_raw[i * 2u + 1u] = 0x0000u;
            }
            [gameMV replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:mv_raw.data() bytesPerRow:W * 4];

            std::vector<float> depth_raw(static_cast<std::size_t>(W) * H, 0.5f);
            [gameDepth replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:depth_raw.data() bytesPerRow:W * sizeof(float)];

            framegen::adapters::d3dmetal::UpscalerFramePacket pkt{};
            pkt.source_kind = framegen::adapters::d3dmetal::UpscalerSourceKind::fsr2;
            pkt.render_width = W;
            pkt.render_height = H;
            pkt.output_width = W;
            pkt.output_height = H;
            pkt.prev_color_texture = (__bridge void*)texA;
            pkt.curr_color_texture = (__bridge void*)texB;
            pkt.motion_vectors_texture = (__bridge void*)gameMV;
            pkt.depth_texture = (__bridge void*)gameDepth;
            if (!pkt.has_valid_game_motion()) {
                std::fprintf(stderr, "FAIL: Test 7 UpscalerFramePacket validation\n");
                return 1;
            }

            FfxOpticalFlowPipeline::GameMotionInputs gm{};
            gm.motion_texture = gameMV;
            gm.depth_texture = gameDepth;
            gm.motion_vector_scale_x = 1.0f;
            gm.motion_vector_scale_y = 1.0f;

            auto invalid = gm;
            invalid.motion_texture = gameDepth;
            auto probe = [q commandBuffer];
            if (pipe->encode_interpolate_with_game_motion(probe, texA, texB, invalid, gameOut, 0.016f, true, opts) ||
                pipe->encode_interpolate(probe, texA, texB, gameOut, NAN, true, opts) ||
                pipe->encode_interpolate(probe, texA, texB, texA, 0.016f, true, opts)) {
                std::fprintf(stderr, "FAIL: invalid interpolation inputs accepted\n");
                return 1;
            }

            for (int step = 0; step < 3; ++step) {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                auto r = pipe->encode_interpolate_with_game_motion(
                    cb, texA, step == 0 ? texA : texB, gm, gameOut,
                    1.0f / 60.0f, step == 0, opts);
                if (!r) {
                    std::fprintf(stderr, "FAIL: Test 7 step %d: %s\n", step, r.error().message.c_str());
                    return 1;
                }
                [cb commit];
                [cb waitUntilCompleted];
                if (cb.status != MTLCommandBufferStatusCompleted) {
                    std::fprintf(stderr, "FAIL: Test 7 CB status=%ld\n", static_cast<long>(cb.status));
                    return 1;
                }
            }
            std::uint8_t px[4]{};
            [gameOut getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(256, 256, 1, 1) mipmapLevel:0];
            if (px[3] == 0) {
                std::fprintf(stderr, "FAIL: Test 7 center pixel alpha is 0\n");
                return 1;
            }
            std::printf("PASS: Test 7 (Game-MV + Depth MetalFX interpolation, center=(%u,%u,%u,%u))\n",
                        px[0], px[1], px[2], px[3]);
        }

        // Test 8: Public C ABI availability & context creation under FFX_METALFX (zero weights)
        if (pipe->supports_metalfx_interpolator()) {
            const char* old_backend = std::getenv("FRAMEGEN_METAL_BACKEND");
            const char* old_weights = std::getenv("FRAMEGEN_MODEL_WEIGHTS");
            std::string saved_backend = old_backend ? old_backend : "";
            std::string saved_weights = old_weights ? old_weights : "";

            setenv("FRAMEGEN_METAL_BACKEND", "FFX_METALFX", 1);
            setenv("FRAMEGEN_MODEL_WEIGHTS", "/nonexistent/rife.fgweights", 1);

            if (framegen_metal_register_backend() != FRAMEGEN_STATUS_OK) {
                std::fprintf(stderr, "FAIL: Test 8 framegen_metal_register_backend\n");
                return 1;
            }
            framegen_backend_info_t binfo{};
            binfo.struct_size = sizeof(binfo);
            binfo.struct_version = FRAMEGEN_ABI_VERSION;
            if (framegen_query_backend("org.framegen.metal", &binfo) != FRAMEGEN_STATUS_OK || binfo.available == 0) {
                std::fprintf(stderr, "FAIL: Test 8 framegen_query_backend available=%u\n", binfo.available);
                return 1;
            }
            framegen_context_desc_t cdesc{};
            cdesc.struct_size = sizeof(cdesc);
            cdesc.struct_version = FRAMEGEN_ABI_VERSION;
            cdesc.backend_id = "org.framegen.metal";
            cdesc.device.struct_size = sizeof(cdesc.device);
            cdesc.device.struct_version = FRAMEGEN_ABI_VERSION;
            cdesc.device.backend_type = FRAMEGEN_GPU_BACKEND_METAL;
            cdesc.device.resource_type = FRAMEGEN_RESOURCE_DEVICE;
            cdesc.device.native_handle = (__bridge void*)dev;
            framegen_context_t* ctx = nullptr;
            if (framegen_context_create(&cdesc, &ctx) != FRAMEGEN_STATUS_OK || !ctx) {
                std::fprintf(stderr, "FAIL: Test 8 framegen_context_create\n");
                return 1;
            }
            framegen_context_destroy(ctx);

            if (old_backend) setenv("FRAMEGEN_METAL_BACKEND", saved_backend.c_str(), 1);
            else unsetenv("FRAMEGEN_METAL_BACKEND");
            if (old_weights) setenv("FRAMEGEN_MODEL_WEIGHTS", saved_weights.c_str(), 1);
            else unsetenv("FRAMEGEN_MODEL_WEIGHTS");
            std::printf("PASS: Test 8 (Public C ABI FFX_METALFX availability & context)\n");
        }

        // Test 9: Multi-stream isolation (512x512 stream A + 640x360 stream B interleaved)
        if (pipe->supports_metalfx_interpolator()) {
            const char* old_backend = std::getenv("FRAMEGEN_METAL_BACKEND");
            const char* old_weights = std::getenv("FRAMEGEN_MODEL_WEIGHTS");
            std::string saved_backend = old_backend ? old_backend : "";
            std::string saved_weights = old_weights ? old_weights : "";

            setenv("FRAMEGEN_METAL_BACKEND", "FFX_METALFX", 1);
            setenv("FRAMEGEN_MODEL_WEIGHTS", "/nonexistent/rife.fgweights", 1);

            auto dev_res = framegen::metal::Device::create(dev);
            if (!dev_res) return 1;
            auto fgA = framegen::FrameGenerator::create(dev_res->backend());
            if (!fgA) return 1;
            framegen::FrameGenerator fgB = *fgA; // independent stream copy

            id<MTLTexture> texB_640_prev = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, 640, 360, MTLTextureUsageShaderRead);
            id<MTLTexture> texB_640_curr = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, 640, 360, MTLTextureUsageShaderRead);
            upload_scene(texB_640_prev, 0, 0, false, 0, 0);
            upload_scene(texB_640_curr, 4, 0, false, 0, 0);

            auto wA0 = dev_res->wrap_texture(texA, framegen::ColorSpace::srgb, framegen::AlphaMode::opaque);
            auto wA1 = dev_res->wrap_texture(texB, framegen::ColorSpace::srgb, framegen::AlphaMode::opaque);
            auto wB0 = dev_res->wrap_texture(texB_640_prev, framegen::ColorSpace::srgb, framegen::AlphaMode::opaque);
            auto wB1 = dev_res->wrap_texture(texB_640_curr, framegen::ColorSpace::srgb, framegen::AlphaMode::opaque);
            if (!wA0 || !wA1 || !wB0 || !wB1) return 1;

            for (int step = 0; step < 3; ++step) {
                framegen::FrameSubmission subA{};
                subA.previous.texture = *wA0;
                subA.previous.timing = {static_cast<std::uint64_t>(step * 2 + 1), static_cast<std::int64_t>(step) * 16666667LL, 1, 0, 0, 0};
                subA.current.texture = (step == 0) ? *wA0 : *wA1;
                subA.current.timing = {static_cast<std::uint64_t>(step * 2 + 2), static_cast<std::int64_t>(step + 1) * 16666667LL, 1, 0, 0, 0};
                subA.interpolation = 0.5F;
                subA.reset_history = (step == 0 || step == 2);
                auto gA = fgA->submit(subA);
                if (!gA || !gA->completion->wait()) {
                    std::fprintf(stderr, "FAIL: Test 9 stream A step %d\n", step);
                    return 1;
                }

                framegen::FrameSubmission subB{};
                subB.previous.texture = *wB0;
                subB.previous.timing = {static_cast<std::uint64_t>(step * 2 + 1), static_cast<std::int64_t>(step) * 16666667LL, 2, 0, 0, 0};
                subB.current.texture = (step == 0) ? *wB0 : *wB1;
                subB.current.timing = {static_cast<std::uint64_t>(step * 2 + 2), static_cast<std::int64_t>(step + 1) * 16666667LL, 2, 0, 0, 0};
                subB.interpolation = 0.5F;
                subB.reset_history = (step == 0);
                auto gB = fgB.submit(subB);
                if (!gB || !gB->completion->wait()) {
                    std::fprintf(stderr, "FAIL: Test 9 stream B step %d\n", step);
                    return 1;
                }
            }

            if (old_backend) setenv("FRAMEGEN_METAL_BACKEND", saved_backend.c_str(), 1);
            else unsetenv("FRAMEGEN_METAL_BACKEND");
            if (old_weights) setenv("FRAMEGEN_MODEL_WEIGHTS", saved_weights.c_str(), 1);
            else unsetenv("FRAMEGEN_MODEL_WEIGHTS");
            std::printf("PASS: Test 9 (multi-stream isolation & reset_history)\n");
        }

        // Test 10: Dimension-mismatch rejection & non-HUD direct/blit path
        {
            id<MTLTexture> tex640 = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, 640, 360, MTLTextureUsageShaderRead);
            id<MTLCommandBuffer> cb = [q commandBuffer];
            auto r_mis = pipe->encode_optical_flow(cb, texA, tex640, mv, true, opts);
            if (r_mis || r_mis.error().code != framegen::ErrorCode::invalid_argument) {
                std::fprintf(stderr, "FAIL: Test 10 expected invalid_argument on dimension mismatch\n");
                return 1;
            }
            if (pipe->supports_metalfx_interpolator()) {
                id<MTLTexture> blitOnlyOut = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead);
                FfxOpticalFlowPipeline::Options no_hud = opts;
                no_hud.enable_hud_stability = false;
                auto r_ok = pipe->encode_interpolate(cb, texA, texB, blitOnlyOut, 1.0f / 60.0f, true, no_hud);
                if (!r_ok) {
                    std::fprintf(stderr, "FAIL: Test 10 blit fallback: %s\n", r_ok.error().message.c_str());
                    return 1;
                }
                [cb commit];
                [cb waitUntilCompleted];
                if (cb.status != MTLCommandBufferStatusCompleted) {
                    std::fprintf(stderr, "FAIL: Test 10 blit fallback CB failed\n");
                    return 1;
                }
            }
            std::printf("PASS: Test 10 (dimension-mismatch rejection & blit fallback)\n");
        }

        return 0;
    }
}
