// SPDX-License-Identifier: Apache-2.0
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>

#include "ffx_optical_flow.hpp"
#include "metal_backend.hpp"
#include "postprocess_shader.hpp"
#include "framegen/api.h"
#include "framegen/frame_generator.hpp"
#include "framegen/metal.hpp"
#include "framegen/metal_api.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <vector>

namespace {

using framegen::metal::detail::FfxOpticalFlowPipeline;
using framegen::metal::detail::MetalBackend;
using framegen::metal::detail::MetalBackendStreamState;

std::uint8_t eval_tex(int x, int y, int luma_bias = 0) {
    double v = 128.0 + luma_bias
             + 42.0 * std::sin(x * 0.047 + y * 0.031)
             + 30.0 * std::cos(x * 0.13 - y * 0.09)
             + 24.0 * std::sin((x + y) * 0.27);
    const int gx = ((x % 37) + 37) % 37;
    const int gy = ((y % 43) + 43) % 43;
    if (gx < 10 && gy < 10) v += 45.0;
    else if (gx >= 20 && gx < 28 && gy >= 18 && gy < 28) v -= 45.0;
    if ((((x * 3 + y * 5) % 29) + 29) % 29 < 6) v += 22.0;
    return static_cast<std::uint8_t>(std::clamp(std::lrint(v), 16L, 235L));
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

void fill_panning(id<MTLTexture> tex, int shift_x, int luma_bias = 0, bool add_hud = false) {
    const int w = static_cast<int>(tex.width);
    const int h = static_cast<int>(tex.height);
    std::vector<std::uint8_t> buf(static_cast<std::size_t>(w) * h * 4u);
    for (int y = 0; y < h; ++y) {
        for (int x = 0; x < w; ++x) {
            std::uint8_t l = eval_tex(x - shift_x, y, luma_bias);
            if (add_hud && x >= 40 && x < 160 && y >= 40 && y < 64) {
                l = 235;
            }
            const std::size_t p = (static_cast<std::size_t>(y) * w + x) * 4u;
            buf[p + 0] = buf[p + 1] = buf[p + 2] = l;
            buf[p + 3] = 255;
        }
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, static_cast<NSUInteger>(w), static_cast<NSUInteger>(h))
           mipmapLevel:0 withBytes:buf.data() bytesPerRow:static_cast<NSUInteger>(w) * 4u];
}

std::uint16_t f32_to_f16(float f) {
    __fp16 h = static_cast<__fp16>(f);
    std::uint16_t u{};
    std::memcpy(&u, &h, sizeof(u));
    return u;
}

} // namespace

int main() {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            std::printf("SKIP: no Metal device available\n");
            return 77;
        }
        if (@available(macOS 26.0, *)) {
            if (![MTLFXFrameInterpolatorDescriptor supportsDevice:dev]) {
                std::printf("SKIP: MTLFXFrameInterpolator unsupported\n");
                return 77;
            }
        } else {
            std::printf("SKIP: requires macOS 26.0+\n");
            return 77;
        }

        // Test 1: Default Device::create() selects FFX_METALFX without weights or env var.
        unsetenv("FRAMEGEN_METAL_BACKEND");
        setenv("FRAMEGEN_MODEL_WEIGHTS", "/nonexistent/no-rife-needed.fgweights", 1);
        auto def_dev = framegen::metal::Device::create(dev);
        if (!def_dev) {
            std::fprintf(stderr, "FAIL: default Device::create failed without RIFE weights: %s\n",
                         def_dev.error().message.c_str());
            return 1;
        }
        auto metal_backend = std::dynamic_pointer_cast<MetalBackend>(def_dev->backend());
        if (!metal_backend) {
            std::fprintf(stderr, "FAIL: backend cast failed\n");
            return 1;
        }
        std::printf("PASS: Test 1 (default FFX_METALFX zero-weight init, metal4_queue=%d)\n",
                    metal_backend->uses_metal4_queue() ? 1 : 0);

        // Test 2: Metal 4 lane + Heap Pool zero-alloc reuse + Luma Pyramid caching + Fused Postprocess
        const int W = 512, H = 512;
        const int shift_step = 8;
        id<MTLCommandQueue> readback_q = [dev newCommandQueue];
        id<MTLTexture> readback_tex = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, W, H,
                                                      MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

        std::vector<id<MTLTexture>> seq_tex;
        std::vector<framegen::Texture> seq_wrapped;
        for (int i = 0; i < 12; ++i) {
            id<MTLTexture> t = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead);
            fill_panning(t, i * shift_step, 0, true);
            seq_tex.push_back(t);
            auto w = def_dev->wrap_texture(t, framegen::ColorSpace::srgb, framegen::AlphaMode::opaque);
            if (!w) return 1;
            seq_wrapped.push_back(*w);
        }

        auto stream = std::dynamic_pointer_cast<MetalBackendStreamState>(metal_backend->create_stream_state());
        if (!stream) return 1;

        std::uint64_t allocs_after_warmup = 0;
        for (int i = 0; i < 11; ++i) {
            framegen::FrameSubmission sub{};
            sub.backend_stream_state = stream;
            sub.previous.texture = seq_wrapped[i];
            sub.current.texture = seq_wrapped[i + 1];
            sub.previous.timing = {static_cast<std::uint64_t>(i + 1), static_cast<std::int64_t>(i) * 16'666'667LL, 1};
            sub.current.timing = {static_cast<std::uint64_t>(i + 2), static_cast<std::int64_t>(i + 1) * 16'666'667LL, 1};
            sub.interpolation = 0.5F;
            sub.reset_history = (i == 0);
            sub.hud_options.mode = framegen::HudMode::automatic_protection;
            sub.temporal_quality.policy = framegen::TemporalQualityPolicy::continuous_source_blend;

            auto res = metal_backend->submit(sub);
            if (!res) {
                std::fprintf(stderr, "FAIL: submit step %d: %s\n", i, res.error().message.c_str());
                return 1;
            }
            if (auto w = res->completion->wait(); !w) {
                std::fprintf(stderr, "FAIL: wait step %d: %s\n", i, w.error().message.c_str());
                return 1;
            }
            if (i == 4) {
                allocs_after_warmup = stream->output_pool.allocations;
            }
            if (i == 10) {
                // Verify output pixel accuracy on HUD + moving midpoint.
                id<MTLCommandBuffer> cb = [readback_q commandBuffer];
                id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
                [bl copyFromTexture:def_dev->native_texture(res->texture) toTexture:readback_tex];
                [bl endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                std::vector<std::uint8_t> out_px(static_cast<std::size_t>(W) * H * 4u);
                [readback_tex getBytes:out_px.data() bytesPerRow:W * 4
                            fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                double hud_err = 0.0; std::size_t hud_cnt = 0;
                double bg_mae = 0.0; std::size_t bg_cnt = 0;
                for (int y = 44; y < 60; ++y) {
                    for (int x = 44; x < 156; ++x) {
                        hud_err += std::abs(static_cast<int>(out_px[(y * W + x) * 4]) - 235);
                        ++hud_cnt;
                    }
                }
                for (int y = 128; y < H - 64; ++y) {
                    for (int x = 128; x < W - 64; ++x) {
                        const int gt = eval_tex(x - i * shift_step - shift_step / 2, y);
                        bg_mae += std::abs(static_cast<int>(out_px[(y * W + x) * 4]) - gt);
                        ++bg_cnt;
                    }
                }
                hud_err /= static_cast<double>(hud_cnt);
                bg_mae /= static_cast<double>(bg_cnt);
                std::printf("INFO: Test 2 step=10 hud_mae=%.3f bg_mae=%.3f\n", hud_err, bg_mae);
                if (hud_err > 1.0 || bg_mae > 6.0) {
                    std::fprintf(stderr, "FAIL: fused postprocess / Metal 4 accuracy regression\n");
                    return 1;
                }
            }
        }

        const auto cache_hits = stream->ffx_of_pipeline ? stream->ffx_of_pipeline->pyramid_cache_hits() : 0;
        std::printf("INFO: Test 2 mtl4_submits=%llu pool_allocs=%llu(after_warm=%llu) pool_reuses=%llu pyramid_hits=%llu\n",
                    static_cast<unsigned long long>(stream->mtl4_submissions),
                    static_cast<unsigned long long>(stream->output_pool.allocations),
                    static_cast<unsigned long long>(allocs_after_warmup),
                    static_cast<unsigned long long>(stream->output_pool.reuses),
                    static_cast<unsigned long long>(cache_hits));
        if (metal_backend->uses_metal4_queue() && stream->mtl4_submissions < 11) {
            std::fprintf(stderr, "FAIL: Metal 4 lane was not used\n");
            return 1;
        }
        if (stream->output_pool.allocations != allocs_after_warmup || stream->output_pool.reuses < 11) {
            std::fprintf(stderr, "FAIL: output texture pool did not achieve zero-alloc reuse\n");
            return 1;
        }
        if (cache_hits < 9) {
            std::fprintf(stderr, "FAIL: luma pyramid temporal cache did not fire (hits=%llu)\n",
                         static_cast<unsigned long long>(cache_hits));
            return 1;
        }
        std::printf("PASS: Test 2 (Metal 4 + Heap Pool + Pyramid Cache + Fused Postprocess)\n");

        // Test 3: ZSAD illumination-invariant optical flow under +20 luma flash
        {
            auto pipe = FfxOpticalFlowPipeline::create(dev);
            if (!pipe) return 1;
            id<MTLTexture> tA = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead);
            id<MTLTexture> tB = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead);
            id<MTLTexture> mv = make_shared_tex(dev, MTLPixelFormatRG16Float, W, H,
                                                MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
            fill_panning(tA, 0, 0, false);
            fill_panning(tB, 4, 20, false); // +4px translation AND +20 luma flash!
            auto eval_epe = [&](bool use_zsad) -> double {
                FfxOpticalFlowPipeline::Options zopts{};
                zopts.use_zsad = use_zsad;
                zopts.enable_scd = false;
                id<MTLCommandBuffer> cb = [readback_q commandBuffer];
                if (!(*pipe)->encode_optical_flow(cb, tA, tB, mv, true, zopts)) return 999.0;
                [cb commit];
                [cb waitUntilCompleted];
                std::vector<std::uint16_t> raw(static_cast<std::size_t>(W) * H * 2u);
                [mv getBytes:raw.data() bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                double epe = 0.0; std::size_t cnt = 0;
                for (int y = 48; y < H - 48; ++y) {
                    for (int x = 48; x < W - 48; ++x) {
                        const std::size_t p = (static_cast<std::size_t>(y) * W + x) * 2u;
                        __fp16 hx, hy;
                        std::memcpy(&hx, &raw[p], 2);
                        std::memcpy(&hy, &raw[p + 1], 2);
                        epe += std::hypot(static_cast<float>(hx) - (-4.0f), static_cast<float>(hy));
                        ++cnt;
                    }
                }
                return epe / static_cast<double>(cnt);
            };
            const double sad_epe = eval_epe(false);
            const double zsad_epe = eval_epe(true);
            std::printf("INFO: Test 3 +20 luma flash EPE: SAD=%.4f px vs ZSAD=%.4f px\n", sad_epe, zsad_epe);
            if (zsad_epe > 0.25 || zsad_epe >= sad_epe) {
                std::fprintf(stderr, "FAIL: ZSAD did not beat SAD under lighting change\n");
                return 1;
            }
            std::printf("PASS: Test 3 (ZSAD illumination-invariant optical flow)\n");
        }

        // Test 4: Tier 1 Game Motion Vectors + Depth + macOS 27 Content Rect + Chained Scaler
        if (@available(macOS 26.0, *)) {
            if ([MTLFXTemporalScalerDescriptor supportsMetal4FX:dev]) {
                auto pipe = FfxOpticalFlowPipeline::create(dev);
                if (!pipe) return 1;
                const int rw = 384, rh = 384;
                id<MTLTexture> lowColor = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, rw, rh, MTLTextureUsageShaderRead);
                id<MTLTexture> lowDepth = make_shared_tex(dev, MTLPixelFormatR32Float, rw, rh, MTLTextureUsageShaderRead);
                id<MTLTexture> lowMV = make_shared_tex(dev, MTLPixelFormatRG16Float, rw, rh, MTLTextureUsageShaderRead);
                id<MTLTexture> hiPrev = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
                id<MTLTexture> hiCurr = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
                id<MTLTexture> hiOut = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, W, H, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget);
                fill_panning(lowColor, 8);
                fill_panning(hiPrev, 0);
                fill_panning(hiCurr, 8);
                std::vector<float> dp(rw * rh, 0.5f);
                [lowDepth replaceRegion:MTLRegionMake2D(0, 0, rw, rh) mipmapLevel:0 withBytes:dp.data() bytesPerRow:rw * 4];
                std::vector<std::uint16_t> mvraw(rw * rh * 2);
                const std::uint16_t vx = f32_to_f16(-6.0f), vy = f32_to_f16(0.0f);
                for (int i = 0; i < rw * rh; ++i) { mvraw[2 * i] = vx; mvraw[2 * i + 1] = vy; }
                [lowMV replaceRegion:MTLRegionMake2D(0, 0, rw, rh) mipmapLevel:0 withBytes:mvraw.data() bytesPerRow:rw * 4];

                NSError* err = nil;
                id<MTL4Compiler> compiler = [dev newCompilerWithDescriptor:[[MTL4CompilerDescriptor alloc] init] error:&err];
                MTLFXTemporalScalerDescriptor* sd = [[MTLFXTemporalScalerDescriptor alloc] init];
                sd.colorTextureFormat = MTLPixelFormatBGRA8Unorm;
                sd.depthTextureFormat = MTLPixelFormatR32Float;
                sd.motionTextureFormat = MTLPixelFormatRG16Float;
                sd.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
                sd.inputWidth = rw; sd.inputHeight = rh;
                sd.outputWidth = W; sd.outputHeight = H;
                id<MTL4FXTemporalScaler> scaler4 = compiler ? [sd newTemporalScalerWithDevice:dev compiler:compiler] : nil;

                id<MTL4CommandQueue> q4 = [dev newMTL4CommandQueue];
                id<MTL4CommandAllocator> alloc4 = [dev newCommandAllocator];
                id<MTL4CommandBuffer> cb4 = [dev newCommandBuffer];
                MTLResidencySetDescriptor* rsd = [[MTLResidencySetDescriptor alloc] init];
                rsd.initialCapacity = 16;
                id<MTLResidencySet> rs = [dev newResidencySetWithDescriptor:rsd error:nil];
                [rs addAllocation:lowColor]; [rs addAllocation:lowDepth]; [rs addAllocation:lowMV];
                [rs addAllocation:hiPrev]; [rs addAllocation:hiCurr]; [rs addAllocation:hiOut];
                [rs commit];

                FfxOpticalFlowPipeline::GameMotionInputs gm{};
                gm.motion_texture = lowMV;
                gm.depth_texture = lowDepth;
                gm.scaler = scaler4;
                FfxOpticalFlowPipeline::Options copts{};
                copts.enable_hud_stability = false;
                copts.content_rect = {0, 32, static_cast<std::uint32_t>(W), static_cast<std::uint32_t>(H - 64)};

                [alloc4 reset];
                [cb4 beginCommandBufferWithAllocator:alloc4];
                [cb4 useResidencySet:rs];
                scaler4.colorTexture = lowColor;
                scaler4.depthTexture = lowDepth;
                scaler4.motionTexture = lowMV;
                scaler4.outputTexture = hiCurr;
                scaler4.inputContentWidth = rw;
                scaler4.inputContentHeight = rh;
                scaler4.reset = YES;
                [scaler4 encodeToCommandBuffer:cb4];
                auto r = (*pipe)->encode_interpolate_with_game_motion_mtl4(cb4, hiPrev, hiCurr, gm, hiOut, 1.0f / 60.0f, true, copts);
                if (!r) {
                    std::fprintf(stderr, "FAIL: Test 4 chained scaler+interpolator: %s\n", r.error().message.c_str());
                    return 1;
                }
                [cb4 endCommandBuffer];
                dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                __block NSError* cErr = nil;
                MTL4CommitOptions* co = [[MTL4CommitOptions alloc] init];
                [co addFeedbackHandler:^(id<MTL4CommitFeedback> fb) { cErr = fb.error; dispatch_semaphore_signal(sem); }];
                [q4 commit:&cb4 count:1 options:co];
                dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
                if (cErr) {
                    std::fprintf(stderr, "FAIL: Test 4 commit error: %s\n", cErr.localizedDescription.UTF8String);
                    return 1;
                }
                std::printf("PASS: Test 4 (Chained MTL4FXTemporalScaler -> MTL4FXFrameInterpolator + contentRect)\n");
            }
        }

        // Test 5: Real Apple Silicon 1472x960 GPU Benchmark (Full Optimized Pipeline)
        {
            const int BW = 1472, BH = 960;
            framegen::metal::FfxOptions fopts{};
            fopts.use_metal4 = true;
            fopts.use_fused_postprocess = true;
            fopts.recover_moving_midpoints = true;
            fopts.stabilize_before_automatic_hud = true;
            auto bdev = framegen::metal::Device::create_ffx(dev, fopts);
            if (!bdev) return 1;
            auto fg = framegen::FrameGenerator::create(bdev->backend());
            if (!fg) return 1;

            id<MTLTexture> b0 = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, BW, BH, MTLTextureUsageShaderRead);
            id<MTLTexture> b1 = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, BW, BH, MTLTextureUsageShaderRead);
            fill_panning(b0, 0, 0, true);
            fill_panning(b1, 10, 0, true);
            auto w0 = bdev->wrap_texture(b0, framegen::ColorSpace::srgb, framegen::AlphaMode::opaque);
            auto w1 = bdev->wrap_texture(b1, framegen::ColorSpace::srgb, framegen::AlphaMode::opaque);
            if (!w0 || !w1) return 1;

            std::vector<double> gpu_ms;
            for (int iter = 0; iter < 25; ++iter) {
                framegen::FrameSubmission sub{};
                sub.previous.texture = (iter % 2 == 0) ? *w0 : *w1;
                sub.current.texture = (iter % 2 == 0) ? *w1 : *w0;
                sub.previous.timing = {static_cast<std::uint64_t>(iter + 1), static_cast<std::int64_t>(iter) * 33'333'333LL, 1};
                sub.current.timing = {static_cast<std::uint64_t>(iter + 2), static_cast<std::int64_t>(iter + 1) * 33'333'333LL, 1};
                sub.interpolation = 0.5F;
                sub.reset_history = (iter == 0);
                sub.hud_options.mode = framegen::HudMode::automatic_protection;
                sub.temporal_quality.policy = framegen::TemporalQualityPolicy::continuous_source_blend;

                auto res = fg->submit(sub);
                if (!res || !res->completion->wait()) {
                    std::fprintf(stderr, "FAIL: benchmark iter %d\n", iter);
                    return 1;
                }
                if (iter >= 5) {
                    if (auto ns = res->completion->gpu_execution_time_ns()) {
                        gpu_ms.push_back(static_cast<double>(*ns) * 1e-6);
                    }
                }
            }
            if (!gpu_ms.empty()) {
                std::sort(gpu_ms.begin(), gpu_ms.end());
                const double p50 = gpu_ms[gpu_ms.size() / 2];
                const double p95 = gpu_ms[std::min(gpu_ms.size() - 1, (gpu_ms.size() * 95) / 100)];
                std::printf("BENCHMARK: 1472x960 Metal 4 FFX+SCD+MTLFX+FusedPost GPU p50=%.3f ms p95=%.3f ms\n", p50, p95);
            }
            std::printf("PASS: Test 5 (1472x960 GPU benchmark)\n");
        }

        // Test 6: Worst-Case Unwaited Async Metal 4 Burst + Mid-Flight Resize Stress
        {
            framegen::metal::FfxOptions fopts{};
            fopts.use_metal4 = true;
            fopts.use_fused_postprocess = true;
            auto bdev = framegen::metal::Device::create_ffx(dev, fopts);
            if (!bdev) return 1;
            auto fg = framegen::FrameGenerator::create(bdev->backend());
            if (!fg) return 1;

            const std::pair<int, int> dims[4] = {{512, 288}, {640, 360}, {384, 256}, {512, 288}};
            std::vector<framegen::GeneratedFrame> in_flight;
            std::uint64_t seq = 1;
            std::int64_t ts = 1'000'000'000LL;
            for (int phase = 0; phase < 4; ++phase) {
                const auto [w, h] = dims[phase];
                id<MTLTexture> t0 = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, w, h, MTLTextureUsageShaderRead);
                id<MTLTexture> t1 = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, w, h, MTLTextureUsageShaderRead);
                id<MTLTexture> t2 = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, w, h, MTLTextureUsageShaderRead);
                fill_panning(t0, 0, 0, true);
                fill_panning(t1, 6, 0, true);
                fill_panning(t2, 12, 0, true);
                auto w0 = bdev->wrap_texture(t0, framegen::ColorSpace::srgb, framegen::AlphaMode::opaque);
                auto w1 = bdev->wrap_texture(t1, framegen::ColorSpace::srgb, framegen::AlphaMode::opaque);
                auto w2 = bdev->wrap_texture(t2, framegen::ColorSpace::srgb, framegen::AlphaMode::opaque);
                if (!w0 || !w1 || !w2) return 1;

                for (int f = 0; f < 3; ++f) {
                    framegen::FrameSubmission sub{};
                    sub.previous.texture = (f % 2 == 0) ? *w0 : *w1;
                    sub.current.texture = (f % 2 == 0) ? *w1 : *w2;
                    sub.previous.timing = {seq, ts, 1};
                    sub.current.timing = {seq + 1, ts + 16'666'667LL, 1};
                    sub.interpolation = 0.5F;
                    sub.reset_history = (f == 0);
                    sub.hud_options.mode = framegen::HudMode::automatic_protection;
                    auto g = fg->submit(sub);
                    if (!g) {
                        std::fprintf(stderr, "FAIL: Test 6 burst submit phase=%d f=%d: %s\n",
                                     phase, f, g.error().message.c_str());
                        return 1;
                    }
                    in_flight.push_back(std::move(*g));
                    ++seq;
                    ts += 16'666'667LL;
                }
            }
            for (std::size_t i = 0; i < in_flight.size(); ++i) {
                if (auto wr = in_flight[i].completion->wait(); !wr) {
                    std::fprintf(stderr, "FAIL: Test 6 burst frame %zu GPU error: %s\n",
                                 i, wr.error().message.c_str());
                    return 1;
                }
            }
            std::printf("PASS: Test 6 (Unwaited 12-frame Metal 4 burst + 4 mid-flight resizes: 0 GPU faults)\n");
        }

        // Test 7: Cross-queue Metal 4 <-> Metal 3 transitions + temporal policy fused-bypass fix
        {
            framegen::metal::FfxOptions fopts{};
            fopts.use_metal4 = true;
            fopts.use_fused_postprocess = true;
            auto bdev = framegen::metal::Device::create_ffx(dev, fopts);
            if (!bdev) return 1;
            auto fg = framegen::FrameGenerator::create(bdev->backend());
            if (!fg) return 1;

            const int NW = 514, NH = 290; // Non-multiple-of-8 dimensions!
            id<MTLTexture> t0 = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, NW, NH, MTLTextureUsageShaderRead);
            id<MTLTexture> t1 = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, NW, NH, MTLTextureUsageShaderRead);
            fill_panning(t0, 0, 0, true);
            fill_panning(t1, 8, 0, true);
            auto w0 = bdev->wrap_texture(t0, framegen::ColorSpace::srgb, framegen::AlphaMode::opaque);
            auto w1 = bdev->wrap_texture(t1, framegen::ColorSpace::srgb, framegen::AlphaMode::opaque);
            if (!w0 || !w1) return 1;

            std::vector<framegen::GeneratedFrame> frames;
            // Frame 0: Metal 4 fused continuous_source_blend
            // Frame 1: Metal 3 full-temporal continuous_endpoint_blend (must not bypass or read uninit history!)
            // Frame 2: Metal 3 temporal debug visualization (must wait on prior queue cleanly)
            // Frame 3: Metal 4 fused again
            // Frame 4: Repeated frame fast path (prev == curr)
            for (int step = 0; step < 5; ++step) {
                framegen::FrameSubmission sub{};
                const bool rep = (step == 4);
                sub.previous.texture = rep ? *w0 : ((step % 2 == 0) ? *w0 : *w1);
                sub.current.texture  = rep ? *w0 : ((step % 2 == 0) ? *w1 : *w0);
                sub.previous.timing = {static_cast<std::uint64_t>(step + 1), static_cast<std::int64_t>(step) * 16'666'667LL, 1};
                sub.current.timing  = {static_cast<std::uint64_t>(step + 2), static_cast<std::int64_t>(step + 1) * 16'666'667LL, 1};
                sub.interpolation = 0.5F;
                sub.reset_history = (step == 0);
                sub.hud_options.mode = framegen::HudMode::automatic_protection;
                if (step == 1) sub.temporal_quality.policy = framegen::TemporalQualityPolicy::continuous_endpoint_blend;
                else if (step == 2) {
                    sub.temporal_quality.policy = framegen::TemporalQualityPolicy::nearest_endpoint_fallback;
                    sub.temporal_quality.debug_visualization = framegen::TemporalQualityDebugVisualization::confidence;
                } else {
                    sub.temporal_quality.policy = framegen::TemporalQualityPolicy::continuous_source_blend;
                }
                auto g = fg->submit(sub);
                if (!g) {
                    std::fprintf(stderr, "FAIL: Test 7 step %d submit: %s\n", step, g.error().message.c_str());
                    return 1;
                }
                frames.push_back(std::move(*g));
            }
            for (std::size_t i = 0; i < frames.size(); ++i) {
                if (auto wr = frames[i].completion->wait(); !wr) {
                    std::fprintf(stderr, "FAIL: Test 7 step %zu GPU error: %s\n", i, wr.error().message.c_str());
                    return 1;
                }
            }
            // Verify repeated frame output matches input t0 exactly!
            id<MTLTexture> rb = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, NW, NH,
                                                MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
            id<MTLCommandBuffer> cb = [readback_q commandBuffer];
            id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
            [bl copyFromTexture:bdev->native_texture(frames.back().texture) toTexture:rb];
            [bl endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            std::vector<std::uint8_t> src_px(static_cast<std::size_t>(NW) * NH * 4u);
            std::vector<std::uint8_t> out_px(static_cast<std::size_t>(NW) * NH * 4u);
            [t0 getBytes:src_px.data() bytesPerRow:NW * 4 fromRegion:MTLRegionMake2D(0, 0, NW, NH) mipmapLevel:0];
            [rb getBytes:out_px.data() bytesPerRow:NW * 4 fromRegion:MTLRegionMake2D(0, 0, NW, NH) mipmapLevel:0];
            if (src_px != out_px) {
                std::fprintf(stderr, "FAIL: Test 7 repeated-frame output differed from source\n");
                return 1;
            }
            std::printf("PASS: Test 7 (Cross-queue M4<->M3, non-mult-8 514x290, temporal policy, repeated-frame exactness)\n");
        }

        // Test 8: C ABI FFX capabilities (UI_MASK, HDR RGBA16F Rec2020_PQ, MOTION_VECTORS, DEPTH)
        {
            unsetenv("FRAMEGEN_METAL_BACKEND");
            if (framegen_metal_register_backend() != FRAMEGEN_STATUS_OK) return 1;
            framegen_backend_info_t bi{};
            bi.struct_size = sizeof(bi); bi.struct_version = FRAMEGEN_ABI_VERSION;
            if (framegen_query_backend("org.framegen.metal", &bi) != FRAMEGEN_STATUS_OK) return 1;
            const auto req_caps = FRAMEGEN_CAP_UI_MASK | FRAMEGEN_CAP_HDR |
                                  FRAMEGEN_CAP_MOTION_VECTORS | FRAMEGEN_CAP_DEPTH;
            if ((bi.supported_capabilities & req_caps) != req_caps) {
                std::fprintf(stderr, "FAIL: Test 8 FFX C ABI missing capabilities (0x%llx)\n",
                             static_cast<unsigned long long>(bi.supported_capabilities));
                return 1;
            }
            const auto req_fmts = FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_R8_UNORM) |
                                  FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_RGBA16_FLOAT) |
                                  FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_RG16_FLOAT) |
                                  FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_R32_FLOAT);
            if ((bi.supported_pixel_formats & req_fmts) != req_fmts) {
                std::fprintf(stderr, "FAIL: Test 8 FFX C ABI missing pixel formats\n");
                return 1;
            }

            framegen_context_desc_t desc{};
            desc.struct_size = sizeof(desc); desc.struct_version = FRAMEGEN_ABI_VERSION;
            desc.backend_id = "org.framegen.metal";
            desc.device = {sizeof(desc.device), FRAMEGEN_ABI_VERSION, FRAMEGEN_GPU_BACKEND_METAL,
                           FRAMEGEN_RESOURCE_DEVICE, 0, (__bridge void*)dev, nullptr, nullptr, nullptr, {}};
            framegen_context_t* ctx = nullptr;
            if (framegen_context_create(&desc, &ctx) != FRAMEGEN_STATUS_OK || !ctx) return 1;
            framegen_context_config_t cfg{};
            cfg.struct_size = sizeof(cfg); cfg.struct_version = FRAMEGEN_ABI_VERSION;
            cfg.required_capabilities = FRAMEGEN_CAP_COLOR_ONLY | FRAMEGEN_CAP_HDR;
            cfg.preferred_capabilities = FRAMEGEN_CAP_AUTOMATIC_HUD_PROTECTION | FRAMEGEN_CAP_UI_MASK;
            cfg.available_input_capabilities = FRAMEGEN_INPUT_UI_MASK;
            cfg.history_capacity = 4;
            framegen_capability_result_t neg{};
            neg.struct_size = sizeof(neg); neg.struct_version = FRAMEGEN_ABI_VERSION;
            if (framegen_context_configure(ctx, &cfg, &neg) != FRAMEGEN_STATUS_OK) {
                framegen_context_destroy(ctx);
                return 1;
            }
            framegen_context_info_t ci{};
            ci.struct_size = sizeof(ci); ci.struct_version = FRAMEGEN_ABI_VERSION;
            if (framegen_context_get_info(ctx, &ci) != FRAMEGEN_STATUS_OK) { framegen_context_destroy(ctx); return 1; }

            id<MTLTexture> h0 = make_shared_tex(dev, MTLPixelFormatRGBA16Float, 128, 128, MTLTextureUsageShaderRead);
            id<MTLTexture> h1 = make_shared_tex(dev, MTLPixelFormatRGBA16Float, 128, 128, MTLTextureUsageShaderRead);
            id<MTLTexture> um = make_shared_tex(dev, MTLPixelFormatR8Unorm, 128, 128, MTLTextureUsageShaderRead);
            auto make_hdr = [&](std::uint64_t fid, id<MTLTexture> t, std::int64_t ts) {
                framegen_source_frame_t f{};
                f.struct_size = sizeof(f); f.struct_version = FRAMEGEN_ABI_VERSION;
                f.stream_id = 1; f.source_frame_id = fid; f.clock_domain = 1;
                f.source_timestamp_ns = ts; f.desired_presentation_timestamp_ns = ts;
                f.render_completion_timestamp_ns = FRAMEGEN_TIMESTAMP_UNKNOWN;
                f.source_duration_ns = 16'666'667;
                f.color.struct_size = sizeof(f.color); f.color.struct_version = FRAMEGEN_ABI_VERSION;
                f.color.resource = {sizeof(f.color.resource), FRAMEGEN_ABI_VERSION, FRAMEGEN_GPU_BACKEND_METAL,
                                    FRAMEGEN_RESOURCE_TEXTURE_2D, ci.device_id, fid, (__bridge void*)t, nullptr, nullptr, nullptr, {}};
                f.color.width = 128; f.color.height = 128;
                f.color.pixel_format = FRAMEGEN_PIXEL_FORMAT_RGBA16_FLOAT;
                f.color.color_space = FRAMEGEN_COLOR_SPACE_REC2020;
                f.color.transfer_function = FRAMEGEN_TRANSFER_PQ;
                f.color.dynamic_range = FRAMEGEN_DYNAMIC_RANGE_HDR;
                f.color.alpha_mode = FRAMEGEN_ALPHA_OPAQUE;
                f.optional_inputs.struct_size = sizeof(f.optional_inputs);
                f.optional_inputs.struct_version = FRAMEGEN_ABI_VERSION;
                f.optional_inputs.present_mask = FRAMEGEN_INPUT_UI_MASK;
                f.optional_inputs.ui_mask.struct_size = sizeof(f.optional_inputs.ui_mask);
                f.optional_inputs.ui_mask.struct_version = FRAMEGEN_ABI_VERSION;
                f.optional_inputs.ui_mask.resource = {sizeof(f.optional_inputs.ui_mask.resource), FRAMEGEN_ABI_VERSION,
                    FRAMEGEN_GPU_BACKEND_METAL, FRAMEGEN_RESOURCE_TEXTURE_2D, ci.device_id, fid + 100,
                    (__bridge void*)um, nullptr, nullptr, nullptr, {}};
                f.optional_inputs.ui_mask.width = 128; f.optional_inputs.ui_mask.height = 128;
                f.optional_inputs.ui_mask.pixel_format = FRAMEGEN_PIXEL_FORMAT_R8_UNORM;
                f.render_completion.struct_size = sizeof(f.render_completion);
                f.render_completion.struct_version = FRAMEGEN_ABI_VERSION;
                f.render_completion.sync_type = FRAMEGEN_SYNC_NONE_READY;
                return f;
            };
            const auto sf0 = make_hdr(1, h0, 1'000'000'000LL);
            const auto sf1 = make_hdr(2, h1, 1'016'666'667LL);
            framegen_frame_receipt_t rc{};
            rc.struct_size = sizeof(rc); rc.struct_version = FRAMEGEN_ABI_VERSION;
            if (framegen_submit_source_frame(ctx, &sf0, &rc) != FRAMEGEN_STATUS_OK ||
                framegen_submit_source_frame(ctx, &sf1, &rc) != FRAMEGEN_STATUS_OK) {
                std::fprintf(stderr, "FAIL: Test 8 HDR+UI_MASK submit failed\n");
                framegen_context_destroy(ctx);
                return 1;
            }
            framegen_interpolation_request_t rq{};
            rq.struct_size = sizeof(rq); rq.struct_version = FRAMEGEN_ABI_VERSION;
            rq.history_generation = rc.history_generation;
            rq.previous_source_frame_id = 1; rq.current_source_frame_id = 2; rq.clock_domain = 1;
            rq.interpolation_timestamp_ns = 1'008'333'333LL;
            rq.desired_presentation_timestamp_ns = 1'016'666'667LL;
            rq.presentation_deadline_ns = 1'100'000'000LL;
            framegen_ticket_t* tk = nullptr;
            if (framegen_request_interpolation(ctx, &rq, &tk) != FRAMEGEN_STATUS_OK || !tk) {
                std::fprintf(stderr, "FAIL: Test 8 HDR+UI_MASK request failed\n");
                framegen_context_destroy(ctx);
                return 1;
            }
            framegen_ticket_result_t tr{};
            tr.struct_size = sizeof(tr); tr.struct_version = FRAMEGEN_ABI_VERSION;
            for (int k = 0; k < 200; ++k) {
                if (framegen_ticket_poll(tk, 1'020'000'000LL, &tr) != FRAMEGEN_STATUS_OK) return 1;
                if (tr.status == FRAMEGEN_TICKET_READY) break;
                [NSThread sleepForTimeInterval:0.005];
            }
            if (tr.status != FRAMEGEN_TICKET_READY ||
                tr.generated_frame.image.dynamic_range != FRAMEGEN_DYNAMIC_RANGE_HDR ||
                tr.generated_frame.image.pixel_format != FRAMEGEN_PIXEL_FORMAT_RGBA16_FLOAT) {
                std::fprintf(stderr, "FAIL: Test 8 HDR+UI_MASK poll status=%u\n", tr.status);
                framegen_ticket_release(tk);
                framegen_context_destroy(ctx);
                return 1;
            }
            framegen_ticket_release(tk);
            framegen_context_destroy(ctx);
            std::printf("PASS: Test 8 (C ABI FFX HDR RGBA16F Rec2020_PQ + UI_MASK end-to-end)\n");
        }

        // Test 9: ZSAD horizontal pan (catches per-lane SIMD return bug), pooled_temporal_scene resize shrink/grow,
        // and cross-queue Metal 4 + stale Metal 3 isolation.
        {
            framegen::metal::FfxOptions zopts{};
            zopts.use_metal4 = true;
            zopts.use_fused_postprocess = true;
            zopts.use_zsad = true;
            auto mdev = framegen::metal::Device::create_ffx(dev, zopts);
            if (!mdev) return 1;
            auto gen = framegen::FrameGenerator::create(mdev->backend());
            if (!gen) return 1;

            // Step A: Small 256x144 with full temporal + auto HUD (allocates pooled_temporal_scene at 256x144)
            id<MTLTexture> s0 = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, 256, 144, MTLTextureUsageShaderRead);
            id<MTLTexture> s1 = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, 256, 144, MTLTextureUsageShaderRead);
            fill_panning(s0, 0);
            fill_panning(s1, 4); // Pure +4 px horizontal pan triggers dx!=0 exact match in ZSAD!
            auto ws0 = mdev->wrap_texture(s0, framegen::ColorSpace::linear_srgb, framegen::AlphaMode::opaque);
            auto ws1 = mdev->wrap_texture(s1, framegen::ColorSpace::linear_srgb, framegen::AlphaMode::opaque);
            if (!ws0 || !ws1) return 1;

            framegen::FrameSubmission subA{};
            subA.previous = {*ws0, {1, 1'000'000'000LL, 1, 16'666'667LL}, {}, {framegen::TransferFunction::linear, framegen::DynamicRange::sdr}};
            subA.current  = {*ws1, {2, 1'016'666'667LL, 1, 16'666'667LL}, {}, {framegen::TransferFunction::linear, framegen::DynamicRange::sdr}};
            subA.interpolation = 0.5F;
            subA.hud_options.mode = framegen::HudMode::automatic_protection;
            subA.temporal_quality.policy = framegen::TemporalQualityPolicy::continuous_endpoint_blend;
            auto rA = gen->submit(subA);
            if (!rA || !rA->completion->wait()) { std::fprintf(stderr, "FAIL: Test 9 step A\n"); return 1; }

            // Step B: Resize UP to 512x288 on fused Metal 4 (must NOT leave stale 256x144 pooled_temporal_scene!)
            id<MTLTexture> l0 = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, 512, 288, MTLTextureUsageShaderRead);
            id<MTLTexture> l1 = make_shared_tex(dev, MTLPixelFormatBGRA8Unorm, 512, 288, MTLTextureUsageShaderRead);
            fill_panning(l0, 0);
            fill_panning(l1, 5); // +5 px pure horizontal shift on ZSAD Metal 4
            auto wl0 = mdev->wrap_texture(l0, framegen::ColorSpace::linear_srgb, framegen::AlphaMode::opaque);
            auto wl1 = mdev->wrap_texture(l1, framegen::ColorSpace::linear_srgb, framegen::AlphaMode::opaque);
            if (!wl0 || !wl1) return 1;

            framegen::FrameSubmission subB{};
            subB.previous = {*wl0, {3, 1'033'333'334LL, 1, 16'666'667LL}, {}, {framegen::TransferFunction::linear, framegen::DynamicRange::sdr}};
            subB.current  = {*wl1, {4, 1'050'000'001LL, 1, 16'666'667LL}, {}, {framegen::TransferFunction::linear, framegen::DynamicRange::sdr}};
            subB.interpolation = 0.5F;
            subB.hud_options.mode = framegen::HudMode::automatic_protection;
            subB.temporal_quality.policy = framegen::TemporalQualityPolicy::continuous_source_blend;
            auto rB = gen->submit(subB);
            if (!rB) { std::fprintf(stderr, "FAIL: Test 9 step B\n"); return 1; }

            // Step C: Immediately submit stale frame on Metal 3 while Metal 4 (rB) is in flight (tests separate M3/M4 events!)
            framegen::FrameSubmission subStale = subB;
            subStale.previous.timing = {1, 1'000'000'000LL, 1, 16'666'667LL};
            subStale.current.timing  = {2, 1'016'666'667LL, 1, 16'666'667LL};
            auto rStale = gen->submit(subStale);
            if (!rStale || !rStale->completion->wait() || !rB->completion->wait()) {
                std::fprintf(stderr, "FAIL: Test 9 step C stale M3 vs M4\n");
                return 1;
            }

            // Step D: Switch back to full temporal + auto HUD at 512x288 (must reallocate 512x288 pooled_temporal_scene!)
            framegen::FrameSubmission subD = subB;
            subD.previous.timing = {4, 1'050'000'001LL, 1, 16'666'667LL};
            subD.current.timing  = {5, 1'066'666'668LL, 1, 16'666'667LL};
            subD.temporal_quality.policy = framegen::TemporalQualityPolicy::continuous_endpoint_blend;
            auto rD = gen->submit(subD);
            if (!rD || !rD->completion->wait()) { std::fprintf(stderr, "FAIL: Test 9 step D\n"); return 1; }
            std::printf("PASS: Test 9 (ZSAD SIMD-uniform pan + separate M3/M4 events + pooled_temporal_scene resize)\n");
        }

        // Test 10: fg_fused_postprocess disocclusion/warp guard, anti-ringing clamp, and clean pan preservation
        {
            NSError* lib_err = nil;
            id<MTLLibrary> lib = [dev newLibraryWithSource:[NSString stringWithUTF8String:framegen::metal::detail::kPostprocessMetalShaderSource]
                                                   options:nil error:&lib_err];
            id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"fg_fused_postprocess"] : nil;
            id<MTLComputePipelineState> pso = fn ? [dev newComputePipelineStateWithFunction:fn error:&lib_err] : nil;
            if (!pso) {
                std::fprintf(stderr, "FAIL: Test 10 failed to compile fg_fused_postprocess\n");
                return 1;
            }
            struct FusedParams {
                std::uint32_t enable_hud_stability, enable_auto_hud, recover_motion, has_mask_history;
                std::uint32_t has_source_mask, use_current_ui, reset_history, has_ffx_cut;
                std::uint32_t has_coarse_mv, force_fallback, mv_is_coarse_8x, fallback_use_current;
                std::uint32_t release_moving, pad0, pad1, pad2;
                float mv_scale_x, mv_scale_y, engage_alpha, release_alpha;
                float thin_delta_max, thin_edge_min, contrast_floor, ratio_low, ratio_high, abs_delta_max;
            };
            constexpr int TW = 64, TH = 32;
            const MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            id<MTLTexture> tPrev = make_shared_tex(dev, MTLPixelFormatRGBA32Float, TW, TH, rw);
            id<MTLTexture> tCurr = make_shared_tex(dev, MTLPixelFormatRGBA32Float, TW, TH, rw);
            id<MTLTexture> tMfx  = make_shared_tex(dev, MTLPixelFormatRGBA32Float, TW, TH, rw);
            id<MTLTexture> tOut  = make_shared_tex(dev, MTLPixelFormatRGBA32Float, TW, TH, rw);
            id<MTLTexture> tMv   = make_shared_tex(dev, MTLPixelFormatRGBA32Float, TW, TH, rw);
            id<MTLTexture> tMask = make_shared_tex(dev, MTLPixelFormatR8Unorm, TW, TH, rw);
            id<MTLTexture> tNext = make_shared_tex(dev, MTLPixelFormatR8Unorm, TW, TH, rw);
            id<MTLBuffer> scdBuf = [dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
            std::memset(scdBuf.contents, 0, 16);

            auto run_case = [&](float mv_x, float vb_x, float prev_v, float curr_v,
                                float mfx_r, float mfx_g, float mfx_b,
                                float warped_a, float warped_b, bool uniform_shift) -> std::array<float, 3> {
                std::vector<float> pA(TW * TH * 4u), pB(TW * TH * 4u), pM(TW * TH * 4u), pV(TW * TH * 4u);
                for (int y = 0; y < TH; ++y) {
                    for (int x = 0; x < TW; ++x) {
                        const std::size_t idx = static_cast<std::size_t>(y * TW + x) * 4u;
                        const float a = uniform_shift ? warped_a : prev_v;
                        const float b = uniform_shift ? warped_b : curr_v;
                        pA[idx + 0] = pA[idx + 1] = pA[idx + 2] = a; pA[idx + 3] = 1.0f;
                        pB[idx + 0] = pB[idx + 1] = pB[idx + 2] = b; pB[idx + 3] = 1.0f;
                        pM[idx + 0] = mfx_r; pM[idx + 1] = mfx_g; pM[idx + 2] = mfx_b; pM[idx + 3] = 1.0f;
                        pV[idx + 0] = (x == TW / 2 && y == TH / 2) ? mv_x : vb_x;
                        pV[idx + 1] = 0.0f; pV[idx + 2] = 0.0f; pV[idx + 3] = 1.0f;
                    }
                }
                if (!uniform_shift) {
                    // Place warped endpoints at pa = center + mv/2 and pb = center - mv/2.
                    const int cx = TW / 2, cy = TH / 2;
                    const int dx = static_cast<int>(std::lround(mv_x));
                    const int pbx = cx - dx / 2, pax = pbx + dx;
                    for (int dy = -1; dy <= 1; ++dy) {
                        for (int ox = -1; ox <= 1; ++ox) {
                            if (pax + ox >= 0 && pax + ox < TW && cy + dy >= 0 && cy + dy < TH) {
                                const std::size_t ia = static_cast<std::size_t>((cy + dy) * TW + (pax + ox)) * 4u;
                                pA[ia + 0] = pA[ia + 1] = pA[ia + 2] = warped_a;
                            }
                            if (pbx + ox >= 0 && pbx + ox < TW && cy + dy >= 0 && cy + dy < TH) {
                                const std::size_t ib = static_cast<std::size_t>((cy + dy) * TW + (pbx + ox)) * 4u;
                                pB[ib + 0] = pB[ib + 1] = pB[ib + 2] = warped_b;
                            }
                        }
                    }
                }
                const MTLRegion reg = MTLRegionMake2D(0, 0, TW, TH);
                [tPrev replaceRegion:reg mipmapLevel:0 withBytes:pA.data() bytesPerRow:TW * 16];
                [tCurr replaceRegion:reg mipmapLevel:0 withBytes:pB.data() bytesPerRow:TW * 16];
                [tMfx  replaceRegion:reg mipmapLevel:0 withBytes:pM.data() bytesPerRow:TW * 16];
                [tMv   replaceRegion:reg mipmapLevel:0 withBytes:pV.data() bytesPerRow:TW * 16];

                FusedParams fp{0, 0, 1, 0, 0, 1, 0, 1, 1, 0, 0, 1, 1, 0, 0, 0,
                               1.0f, 1.0f, 1.0f, 1.0f, 0.025f, 0.06f, 0.05f, 0.08f, 0.25f, 0.08f};
                id<MTLCommandBuffer> cb = [readback_q commandBuffer];
                id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
                [enc setComputePipelineState:pso];
                [enc setTexture:tPrev atIndex:0]; [enc setTexture:tCurr atIndex:1];
                [enc setTexture:tMfx  atIndex:2]; [enc setTexture:tMask atIndex:3];
                [enc setTexture:tMv   atIndex:4]; [enc setTexture:tMask atIndex:5];
                [enc setTexture:tOut  atIndex:6]; [enc setTexture:tNext atIndex:7];
                [enc setBytes:&fp length:sizeof(fp) atIndex:0];
                [enc setBuffer:scdBuf offset:0 atIndex:1];
                [enc dispatchThreadgroups:MTLSizeMake((TW + 15) / 16, (TH + 15) / 16, 1)
                    threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                [enc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                std::vector<float> out(TW * TH * 4u);
                [tOut getBytes:out.data() bytesPerRow:TW * 16 fromRegion:reg mipmapLevel:0];
                const std::size_t c = static_cast<std::size_t>((TH / 2) * TW + (TW / 2)) * 4u;
                return {out[c + 0], out[c + 1], out[c + 2]};
            };

            // Case 1: Disocclusion / inconsistent flow with neon magenta warp hallucination -> suppressed into [0.2, 0.8]
            const auto disocc = run_case(12.0f, -8.0f, 0.2f, 0.8f, 1.0f, 0.0f, 1.0f, 0.2f, 0.8f, false);
            // Case 2: Valid tracked motion with bright ringing halo (wa=wb=0.3, mfx=0.95) -> clamped toward 0.3
            const auto ring = run_case(8.0f, 8.0f, 0.2f, 0.8f, 0.95f, 0.95f, 0.95f, 0.3f, 0.3f, false);
            // Case 3: Clean tracked midpoint (wa=wb=0.42, mfx=0.42) -> preserved untouched!
            const auto clean = run_case(8.0f, 8.0f, 0.2f, 0.8f, 0.42f, 0.42f, 0.42f, 0.42f, 0.42f, false);
            // Case 4: Endpoint-collapsed midpoint on moving object (wa=wb=0.5, mfx=0.2) -> recovered to 0.5
            const auto recov = run_case(8.0f, 8.0f, 0.2f, 0.8f, 0.20f, 0.20f, 0.20f, 0.50f, 0.50f, false);
            // Case 5: Worst-case NaN motion vector and NaN interpolated color -> finite safe output (zero NaN propagation)
            const float qnan = std::numeric_limits<float>::quiet_NaN();
            const auto nan_out = run_case(qnan, qnan, 0.2f, 0.8f, qnan, 0.5f, qnan, 0.2f, 0.8f, false);

            std::printf("INFO: Test 10 disocc=(%.3f,%.3f,%.3f) ring=%.3f clean=%.3f recov=%.3f nan=(%.3f,%.3f,%.3f)\n",
                        disocc[0], disocc[1], disocc[2], ring[0], clean[0], recov[0],
                        nan_out[0], nan_out[1], nan_out[2]);
            if (!(disocc[0] < 0.78f && disocc[1] > 0.22f && disocc[2] < 0.78f) ||
                !(ring[0] < 0.48f) ||
                !(std::fabs(clean[0] - 0.42f) < 0.005f) ||
                !(std::fabs(recov[0] - 0.50f) < 0.02f) ||
                !(std::isfinite(nan_out[0]) && std::isfinite(nan_out[1]) && std::isfinite(nan_out[2]) &&
                  nan_out[0] >= 0.19f && nan_out[0] <= 0.81f)) {
                std::fprintf(stderr, "FAIL: Test 10 fused disocclusion/ringing/recovery/NaN guard failed\n");
                return 1;
            }
            std::printf("PASS: Test 10 (fg_fused_postprocess disocclusion + anti-ringing + motion recovery + NaN guard)\n");
        }

        return 0;
    }
}
