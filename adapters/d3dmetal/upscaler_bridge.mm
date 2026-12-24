// SPDX-License-Identifier: Apache-2.0
#import "upscaler_bridge.hpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <dispatch/dispatch.h>
#import <simd/simd.h>

#include "framegen/api.h"
#include "framegen/frame_generator.hpp"
#include "framegen/metal.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <limits>
#include <mutex>
#include <vector>

namespace framegen::adapters::d3dmetal {
namespace {

simd_float4x4 load_mat4(const std::array<float, 16>& m) noexcept {
    return simd_matrix(
        simd_make_float4(m[0], m[1], m[2], m[3]), simd_make_float4(m[4], m[5], m[6], m[7]),
        simd_make_float4(m[8], m[9], m[10], m[11]), simd_make_float4(m[12], m[13], m[14], m[15]));
}

std::array<float, 16> store_mat4(const simd_float4x4& m) noexcept {
    return {m.columns[0].x, m.columns[0].y, m.columns[0].z, m.columns[0].w,
            m.columns[1].x, m.columns[1].y, m.columns[1].z, m.columns[1].w,
            m.columns[2].x, m.columns[2].y, m.columns[2].z, m.columns[2].w,
            m.columns[3].x, m.columns[3].y, m.columns[3].z, m.columns[3].w};
}

bool all_finite(const std::array<float, 16>& m) noexcept {
    return std::all_of(m.begin(), m.end(), [](float v) { return std::isfinite(v); });
}

float finite_or(float v, float fallback) noexcept { return std::isfinite(v) ? v : fallback; }

ColorSpace color_space_for(MTLPixelFormat fmt) noexcept {
    return (fmt == MTLPixelFormatBGRA8Unorm_sRGB || fmt == MTLPixelFormatRGBA8Unorm_sRGB)
               ? ColorSpace::srgb : ColorSpace::linear_srgb;
}

FrameColorMetadata color_meta_for(MTLPixelFormat fmt) noexcept {
    if (fmt == MTLPixelFormatBGRA8Unorm_sRGB || fmt == MTLPixelFormatRGBA8Unorm_sRGB) {
        return {TransferFunction::srgb, DynamicRange::sdr};
    }
    const bool hdr = fmt == MTLPixelFormatRGBA16Float || fmt == MTLPixelFormatRGB10A2Unorm ||
                     fmt == MTLPixelFormatBGR10A2Unorm;
    return {TransferFunction::linear, hdr ? DynamicRange::hdr : DynamicRange::sdr};
}

void configure_scaler(id<MTLFXTemporalScalerBase> scaler, const UpscalerFramePacket& pkt,
                      id<MTLTexture> curr_tex, id<MTLTexture> depth_tex, id<MTLTexture> mv_tex,
                      id<MTLTexture> out_tex, bool do_reset) API_AVAILABLE(macos(13.0)) {
    scaler.colorTexture = curr_tex;
    scaler.depthTexture = depth_tex;
    scaler.motionTexture = mv_tex;
    scaler.outputTexture = out_tex;
    scaler.motionVectorScaleX = finite_or(pkt.motion_vector_scale_x, 1.0f);
    scaler.motionVectorScaleY = finite_or(pkt.motion_vector_scale_y, 1.0f);
    scaler.jitterOffsetX = finite_or(pkt.jitter_offset_x, 0.0f);
    scaler.jitterOffsetY = finite_or(pkt.jitter_offset_y, 0.0f);
    scaler.depthReversed = pkt.depth_reversed ? YES : NO;
    scaler.reset = do_reset ? YES : NO;
}

void configure_interpolator(id<MTLFXFrameInterpolatorBase> fi, const UpscalerFramePacket& pkt,
                            id<MTLTexture> prev_tex, id<MTLTexture> curr_tex, id<MTLTexture> depth_tex,
                            id<MTLTexture> mv_tex, id<MTLTexture> ui_tex, id<MTLTexture> out_tex,
                            bool do_reset) API_AVAILABLE(macos(26.0)) {
    fi.prevColorTexture = prev_tex;
    fi.colorTexture = curr_tex;
    fi.depthTexture = depth_tex;
    fi.motionTexture = mv_tex;
    fi.outputTexture = out_tex;
    fi.motionVectorScaleX = finite_or(pkt.motion_vector_scale_x, 1.0f);
    fi.motionVectorScaleY = finite_or(pkt.motion_vector_scale_y, 1.0f);
    fi.jitterOffsetX = finite_or(pkt.jitter_offset_x, 0.0f);
    fi.jitterOffsetY = finite_or(pkt.jitter_offset_y, 0.0f);
    fi.deltaTime = std::clamp(finite_or(pkt.delta_time_sec, 1.0f / 60.0f), 0.001f, 0.25f);
    fi.nearPlane = std::max(1e-5f, finite_or(pkt.near_plane, 0.1f));
    fi.farPlane = std::max(fi.nearPlane + 1e-3f, finite_or(pkt.far_plane, 100.0f));
    fi.fieldOfView = std::clamp(finite_or(pkt.field_of_view, 60.0f), 1.0f, 179.0f);
    fi.aspectRatio = static_cast<float>(pkt.output_width) /
                     static_cast<float>(std::max<std::uint32_t>(1u, pkt.output_height));
    fi.depthReversed = pkt.depth_reversed ? YES : NO;
    fi.shouldResetHistory = do_reset ? YES : NO;
    fi.uiTexture = ui_tex;
    fi.uiTextureComposited = NO;
    if (@available(macOS 27.0, *)) {
        if (pkt.has_camera_matrices && all_finite(pkt.world_to_view) && all_finite(pkt.view_to_clip)) {
            fi.worldToViewMatrix = load_mat4(pkt.world_to_view);
            fi.viewToClipMatrix = load_mat4(pkt.view_to_clip);
        } else {
            fi.worldToViewMatrix = matrix_identity_float4x4;
            fi.viewToClipMatrix = matrix_identity_float4x4;
        }
    }
}

struct ChainKey {
    std::uint32_t iw{}, ih{}, ow{}, oh{};
    MTLPixelFormat cfmt{MTLPixelFormatInvalid}, dfmt{MTLPixelFormatInvalid};
    MTLPixelFormat mfmt{MTLPixelFormatInvalid}, ufmt{MTLPixelFormatInvalid};
    bool has_ui{false};
    bool operator==(const ChainKey&) const = default;
};

} // namespace

struct UpscalerBridge::Impl {
    // 4-slot ring matches the 4 Metal 4 command slots so an unwaited 4-frame burst
    // can never overwrite textures still referenced by an in-flight GPU submission.
    static constexpr std::uint32_t kRingSize = 4;

    mutable std::mutex mutex;
    UpscalerBridgeConfig config{};
    __strong id<MTLDevice> device{nil};
    __strong id<MTLCommandQueue> queue3{nil};
    __strong id<MTLSharedEvent> chained_event{nil};
    __strong MTLSharedEventListener* event_listener{nil};
    std::uint64_t next_chained_val{1};

    struct Mtl4ChainSlot {
        __strong id<MTL4CommandBuffer> cb API_AVAILABLE(macos(26.0)) {nil};
        __strong id<MTL4CommandAllocator> alloc API_AVAILABLE(macos(26.0)) {nil};
        __strong id<MTLResidencySet> residency_set API_AVAILABLE(macos(26.0)) {nil};
        std::vector<__strong id<MTLAllocation>> cached_allocs;
        std::uint64_t signaled_value{0};
    };

    bool use_metal4{false};
    __strong id<MTL4CommandQueue> queue4 API_AVAILABLE(macos(26.0)) {nil};
    __strong id<MTL4Compiler> compiler4 API_AVAILABLE(macos(26.0)) {nil};
    std::array<Mtl4ChainSlot, kRingSize> chain_slots4{};
    std::uint32_t alloc_cursor{0};

    __strong id<MTL4FXTemporalScaler> scaler4 API_AVAILABLE(macos(26.0)) {nil};
    __strong id<MTL4FXFrameInterpolator> fi4 API_AVAILABLE(macos(26.0)) {nil};
    __strong id<MTLFXTemporalScaler> scaler3 API_AVAILABLE(macos(13.0)) {nil};
    __strong id<MTLFXFrameInterpolator> fi3 API_AVAILABLE(macos(26.0)) {nil};

    ChainKey chain_key{};
    std::array<__strong id<MTLTexture>, kRingSize> upscaled_ring{}, interp_ring{};
    std::uint32_t ring_cursor{0}, prev_upscaled_slot{0};
    bool has_prev_upscaled{false};

    metal::Device fg_device;
    std::unique_ptr<FrameGenerator> generator;
    std::array<std::shared_ptr<GeneratedFrame>, kRingSize> in_flight_gens{};
    std::uint32_t gen_cursor{0};
    std::uint64_t last_seq{0};
    std::int64_t last_ts_ns{0};
    bool has_last_core{false};

    std::atomic<std::uint64_t> total_submitted{0}, tier1_chained{0}, tier1_game_mv{0}, tier2_fallback{0};

    bool init(id<MTLDevice> dev, UpscalerBridgeConfig cfg) {
        if (!dev) return false;
        device = dev; config = cfg;
        queue3 = [dev newCommandQueue];
        chained_event = [dev newSharedEvent];
        dispatch_queue_t dq = dispatch_queue_create("org.framegen.upscaler_bridge.ev", DISPATCH_QUEUE_SERIAL);
        event_listener = [[MTLSharedEventListener alloc] initWithDispatchQueue:dq];

        if (cfg.use_metal4) {
            if (@available(macOS 26.0, *)) {
                if ([dev respondsToSelector:@selector(newMTL4CommandQueue)] &&
                    [MTLFXFrameInterpolatorDescriptor supportsMetal4FX:dev] &&
                    [MTLFXTemporalScalerDescriptor supportsMetal4FX:dev]) {
                    queue4 = [dev newMTL4CommandQueue];
                    compiler4 = [dev newCompilerWithDescriptor:[[MTL4CompilerDescriptor alloc] init] error:nil];
                    bool ok = (queue4 && compiler4);
                    for (auto& s : chain_slots4) {
                        if (!ok) break;
                        s.cb = [dev newCommandBuffer];
                        s.alloc = [dev newCommandAllocator];
                        s.signaled_value = 0;
                        if (!s.cb || !s.alloc) ok = false;
                    }
                    use_metal4 = ok;
                }
            }
        }

        metal::FfxOptions opts{};
        opts.use_fused_postprocess = true;
        opts.use_metal4 = cfg.use_metal4;
        opts.use_zsad = cfg.use_zsad;
        auto dev_res = metal::Device::create_ffx(dev, opts);
        if (!dev_res) return false;
        auto gen_res = FrameGenerator::create(dev_res->backend());
        if (!gen_res) return false;
        fg_device = std::move(*dev_res);
        generator = std::make_unique<FrameGenerator>(std::move(*gen_res));
        return queue3 != nil && chained_event != nil && event_listener != nil;
    }

    bool ensure_chained_pipeline_locked(const UpscalerFramePacket& pkt, id<MTLTexture> curr_tex,
                                        id<MTLTexture> depth_tex, id<MTLTexture> mv_tex, id<MTLTexture> ui_tex) {
        if (pkt.render_width < 64u || pkt.render_height < 64u ||
            pkt.output_width < pkt.render_width || pkt.output_height < pkt.render_height ||
            pkt.output_width > 16384u || pkt.output_height > 16384u) {
            return false;
        }
        auto valid_tex = [&](id<MTLTexture> t, std::uint32_t ew, std::uint32_t eh) {
            return t && t.device == device && t.textureType == MTLTextureType2D &&
                   t.sampleCount == 1 && t.width == ew && t.height == eh;
        };
        if (!valid_tex(curr_tex, pkt.render_width, pkt.render_height) ||
            !valid_tex(depth_tex, pkt.render_width, pkt.render_height) ||
            !valid_tex(mv_tex, pkt.render_width, pkt.render_height) ||
            (ui_tex && !valid_tex(ui_tex, pkt.output_width, pkt.output_height))) {
            return false;
        }
        const ChainKey key{pkt.render_width, pkt.render_height, pkt.output_width, pkt.output_height,
                           curr_tex.pixelFormat, depth_tex.pixelFormat, mv_tex.pixelFormat,
                           ui_tex ? ui_tex.pixelFormat : MTLPixelFormatInvalid, ui_tex != nil};
        if (chain_key == key && upscaled_ring[0] != nil && interp_ring[0] != nil) return true;

        // Allocate all replacement resources transactionally before mutating member state.
        MTLTextureDescriptor* out_td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:key.cfmt
                                                                                          width:key.ow height:key.oh mipmapped:NO];
        out_td.storageMode = MTLStorageModePrivate;
        out_td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        std::array<__strong id<MTLTexture>, kRingSize> new_up{}, new_interp{};
        for (std::uint32_t i = 0; i < kRingSize; ++i) {
            new_up[i] = [device newTextureWithDescriptor:out_td];
            new_interp[i] = [device newTextureWithDescriptor:out_td];
            if (!new_up[i] || !new_interp[i]) return false;
        }
        if (@available(macOS 26.0, *)) {
            MTLFXTemporalScalerDescriptor* tsd = [[MTLFXTemporalScalerDescriptor alloc] init];
            tsd.inputWidth = key.iw; tsd.inputHeight = key.ih;
            tsd.outputWidth = key.ow; tsd.outputHeight = key.oh;
            tsd.colorTextureFormat = tsd.outputTextureFormat = key.cfmt;
            tsd.depthTextureFormat = key.dfmt; tsd.motionTextureFormat = key.mfmt;

            MTLFXFrameInterpolatorDescriptor* fid = [[MTLFXFrameInterpolatorDescriptor alloc] init];
            fid.inputWidth = key.iw; fid.inputHeight = key.ih;
            fid.outputWidth = key.ow; fid.outputHeight = key.oh;
            fid.colorTextureFormat = fid.outputTextureFormat = key.cfmt;
            fid.depthTextureFormat = key.dfmt; fid.motionTextureFormat = key.mfmt;
            if (key.has_ui) fid.uiTextureFormat = key.ufmt;

            if (use_metal4 && compiler4) {
                id<MTL4FXTemporalScaler> ns4 = [tsd newTemporalScalerWithDevice:device compiler:compiler4];
                if (@available(macOS 27.0, *)) if (ns4 && [fid respondsToSelector:@selector(setScaler:)]) [fid setValue:ns4 forKey:@"scaler"];
                id<MTL4FXFrameInterpolator> nfi4 = [fid newFrameInterpolatorWithDevice:device compiler:compiler4];
                if (!ns4 || !nfi4) return false;
                scaler4 = ns4; fi4 = nfi4;
            } else {
                id<MTLFXTemporalScaler> ns3 = [tsd newTemporalScalerWithDevice:device];
                if (@available(macOS 27.0, *)) if (ns3 && [fid respondsToSelector:@selector(setScaler:)]) [fid setValue:ns3 forKey:@"scaler"];
                id<MTLFXFrameInterpolator> nfi3 = [fid newFrameInterpolatorWithDevice:device];
                if (!ns3 || !nfi3) return false;
                scaler3 = ns3; fi3 = nfi3;
            }
        } else {
            return false;
        }
        upscaled_ring = std::move(new_up);
        interp_ring = std::move(new_interp);
        chain_key = key;
        has_prev_upscaled = false;
        return true;
    }

    UpscalerSubmitOutput submit_chained_locked(const UpscalerFramePacket& pkt, id<MTLTexture> curr_tex,
                                               id<MTLTexture> depth_tex, id<MTLTexture> mv_tex,
                                               id<MTLTexture> ui_tex, id<MTLSharedEvent> dep_ev) {
        UpscalerSubmitOutput out{};
        out.tier = UpscalerExecutionTier::tier1_chained_upscale_fg;
        if (curr_tex.device != device || depth_tex.device != device || mv_tex.device != device ||
            (ui_tex && ui_tex.device != device)) {
            out.error = "Input textures belong to a different Metal device";
            return out;
        }
        if (!ensure_chained_pipeline_locked(pkt, curr_tex, depth_tex, mv_tex, ui_tex)) {
            out.error = "Failed to initialize chained MetalFX temporal scaler + frame interpolator";
            return out;
        }

        const std::uint32_t curr_slot = ring_cursor % kRingSize;
        id<MTLTexture> curr_upscaled = upscaled_ring[curr_slot];
        id<MTLTexture> prev_upscaled = has_prev_upscaled ? upscaled_ring[prev_upscaled_slot] : curr_upscaled;
        id<MTLTexture> interp_out = interp_ring[curr_slot];
        const bool do_reset = pkt.reset_history || !has_prev_upscaled;
        const std::uint64_t ev_val = next_chained_val++;

        if (@available(macOS 26.0, *)) {
            if (use_metal4 && queue4 && chain_slots4[0].cb && scaler4 && fi4) {
                Mtl4ChainSlot* chosen = nullptr;
                std::size_t chosen_idx = 0;
                const std::uint64_t signaled = chained_event.signaledValue;
                for (std::size_t step = 0; step < chain_slots4.size(); ++step) {
                    const std::size_t idx = (alloc_cursor + step) % chain_slots4.size();
                    if (signaled >= chain_slots4[idx].signaled_value) {
                        chosen = &chain_slots4[idx];
                        chosen_idx = idx;
                        break;
                    }
                }
                if (!chosen) {
                    chosen_idx = alloc_cursor % chain_slots4.size();
                    chosen = &chain_slots4[chosen_idx];
                    if (chained_event.signaledValue < chosen->signaled_value) {
                        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                        [chained_event notifyListener:event_listener atValue:chosen->signaled_value
                                                block:^(id<MTLSharedEvent>, uint64_t) { dispatch_semaphore_signal(sem); }];
                        if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2'000'000'000LL)) != 0) {
                            out.error = "Timed out waiting for Metal 4 command slot completion";
                            return out;
                        }
                    }
                }

                // Cache slot-local MTLResidencySet when allocations match.
                std::vector<__strong id<MTLAllocation>> req{curr_tex, depth_tex, mv_tex, prev_upscaled, curr_upscaled, interp_out};
                if (ui_tex) req.push_back(ui_tex);
                bool match = chosen->residency_set != nil && chosen->cached_allocs.size() == req.size();
                if (match) {
                    for (std::size_t i = 0; i < req.size(); ++i) if (chosen->cached_allocs[i] != req[i]) { match = false; break; }
                }
                if (!match) {
                    MTLResidencySetDescriptor* rsd = [[MTLResidencySetDescriptor alloc] init];
                    rsd.initialCapacity = std::max<NSUInteger>(10, req.size());
                    id<MTLResidencySet> fresh = [device newResidencySetWithDescriptor:rsd error:nil];
                    if (!fresh) { out.error = "Failed to allocate Metal 4 residency set"; return out; }
                    for (id<MTLAllocation> a : req) [fresh addAllocation:a];
                    [fresh commit];
                    chosen->residency_set = fresh;
                    chosen->cached_allocs = std::move(req);
                }

                id<MTL4CommandBuffer> cb4 = chosen->cb;
                [chosen->alloc reset];
                [cb4 beginCommandBufferWithAllocator:chosen->alloc];
                [cb4 useResidencySet:chosen->residency_set];

                auto encode_barrier = [&] {
                    id<MTL4ComputeCommandEncoder> b = [cb4 computeCommandEncoder];
                    [b barrierAfterQueueStages:MTLStageAll
                                  beforeStages:MTLStageAll
                             visibilityOptions:MTL4VisibilityOptionDevice];
                    [b endEncoding];
                };
                encode_barrier();
                configure_scaler(scaler4, pkt, curr_tex, depth_tex, mv_tex, curr_upscaled, do_reset);
                [scaler4 encodeToCommandBuffer:cb4];
                encode_barrier();
                configure_interpolator(fi4, pkt, prev_upscaled, curr_upscaled, depth_tex, mv_tex, ui_tex, interp_out, do_reset);
                [fi4 encodeToCommandBuffer:cb4];
                [cb4 endCommandBuffer];

                if (dep_ev && pkt.dependency_event_value > 0) [queue4 waitForEvent:dep_ev value:pkt.dependency_event_value];
                alloc_cursor = static_cast<std::uint32_t>((chosen_idx + 1u) % chain_slots4.size());
                chosen->signaled_value = ev_val;
                MTL4CommitOptions* opts = [[MTL4CommitOptions alloc] init];
                id<MTL4CommandAllocator> keep_alloc = chosen->alloc;
                id<MTL4CommandBuffer> keep_cb = cb4;
                id<MTL4FXTemporalScaler> keep_scaler = scaler4;
                id<MTL4FXFrameInterpolator> keep_fi = fi4;
                id<MTLResidencySet> keep_rs = chosen->residency_set;
                id<MTLTexture> keep_u = curr_upscaled, keep_p = prev_upscaled, keep_i = interp_out;
                [opts addFeedbackHandler:^(id<MTL4CommitFeedback>) {
                    (void)keep_alloc; (void)keep_cb; (void)keep_scaler; (void)keep_fi;
                    (void)keep_rs; (void)keep_u; (void)keep_p; (void)keep_i;
                }];
                [queue4 commit:&cb4 count:1 options:opts];
                [queue4 signalEvent:chained_event value:ev_val];
            } else if (scaler3 && fi3) {
                id<MTLCommandBuffer> cb = [queue3 commandBuffer];
                if (!cb) { out.error = "Failed to allocate Metal 3 command buffer"; return out; }
                if (dep_ev && pkt.dependency_event_value > 0) [cb encodeWaitForEvent:dep_ev value:pkt.dependency_event_value];
                configure_scaler(scaler3, pkt, curr_tex, depth_tex, mv_tex, curr_upscaled, do_reset);
                [scaler3 encodeToCommandBuffer:cb];
                configure_interpolator(fi3, pkt, prev_upscaled, curr_upscaled, depth_tex, mv_tex, ui_tex, interp_out, do_reset);
                [fi3 encodeToCommandBuffer:cb];
                [cb encodeSignalEvent:chained_event value:ev_val];
                [cb commit];
            } else {
                out.error = "MetalFX temporal scaler / interpolator unavailable";
                return out;
            }
        } else {
            out.error = "macOS 26+ required for MetalFX frame interpolation";
            return out;
        }

        ring_cursor++;
        prev_upscaled_slot = curr_slot;
        has_prev_upscaled = true;
        tier1_chained.fetch_add(1, std::memory_order_relaxed);
        total_submitted.fetch_add(1, std::memory_order_relaxed);

        out.upscaled_color_texture = (__bridge void*)curr_upscaled;
        out.interpolated_texture = (__bridge void*)interp_out;
        out.completion_event = (__bridge void*)chained_event;
        out.completion_value = ev_val;
        out.ok = true;
        return out;
    }

    UpscalerSubmitOutput submit_via_core_locked(const UpscalerFramePacket& pkt, id<MTLTexture> prev_tex,
                                                id<MTLTexture> curr_tex, id<MTLTexture> depth_tex,
                                                id<MTLTexture> mv_tex, id<MTLTexture> ui_tex,
                                                id<MTLSharedEvent> dep_ev, bool use_game_motion) {
        UpscalerSubmitOutput out{};
        out.tier = use_game_motion ? UpscalerExecutionTier::tier1_game_motion_fg
                                   : UpscalerExecutionTier::tier2_optical_flow_fallback;
        if (!prev_tex || !curr_tex) { out.error = "prev_color_texture and curr_color_texture are required"; return out; }

        const ColorSpace cs = color_space_for(curr_tex.pixelFormat);
        const FrameColorMetadata meta = color_meta_for(curr_tex.pixelFormat);
        auto wrap_prev = fg_device.wrap_texture(prev_tex, cs, AlphaMode::opaque, (__bridge const void*)prev_tex);
        auto wrap_curr = fg_device.wrap_texture(curr_tex, cs, AlphaMode::opaque, (__bridge const void*)curr_tex);
        if (!wrap_prev || !wrap_curr) { out.error = "Failed to wrap prev/curr Metal textures"; return out; }

        const float dt_sec = std::clamp(finite_or(pkt.delta_time_sec, 1.0f / 60.0f), 0.001f, 0.25f);
        const std::int64_t dur = static_cast<std::int64_t>(dt_sec * 1e9);
        const std::uint64_t seq = (has_last_core && pkt.frame_sequence <= last_seq)
                                      ? ((last_seq < std::numeric_limits<std::uint64_t>::max()) ? (last_seq + 1u) : last_seq)
                                      : std::max<std::uint64_t>(pkt.frame_sequence, 1u);
        auto sat_add_i64 = [](std::int64_t a, std::int64_t b) noexcept -> std::int64_t {
            const __int128 s = static_cast<__int128>(a) + static_cast<__int128>(b);
            return static_cast<std::int64_t>(std::clamp<__int128>(
                s, std::numeric_limits<std::int64_t>::min() + 1, std::numeric_limits<std::int64_t>::max()));
        };
        const std::int64_t raw_ts = (pkt.timestamp_ns == unknown_timestamp_ns) ? dur : pkt.timestamp_ns;
        const std::int64_t curr_ts = (has_last_core && raw_ts <= last_ts_ns)
                                         ? sat_add_i64(last_ts_ns, dur) : raw_ts;
        const std::uint64_t prev_seq = (has_last_core && !pkt.reset_history) ? last_seq : (seq - 1u);
        const std::int64_t prev_ts = (has_last_core && !pkt.reset_history) ? last_ts_ns : sat_add_i64(curr_ts, -dur);

        FrameSubmission sub{};
        sub.previous.texture = std::move(*wrap_prev);
        sub.previous.timing = {prev_seq, prev_ts, 1, dur, unknown_timestamp_ns, unknown_timestamp_ns};
        sub.previous.color_metadata = meta;
        sub.current.texture = std::move(*wrap_curr);
        sub.current.timing = {seq, curr_ts, 1, dur, unknown_timestamp_ns, unknown_timestamp_ns};
        sub.current.color_metadata = meta;
        sub.interpolation = 0.5f;
        sub.reset_history = pkt.reset_history || !has_last_core;
        sub.hud_options.mode = (!use_game_motion && config.hud_protection)
                                   ? HudMode::automatic_protection : HudMode::no_hud_knowledge;

        if (use_game_motion && mv_tex && depth_tex) {
            auto& opt = sub.current.optional_inputs;
            auto w_mv = fg_device.wrap_texture(mv_tex, ColorSpace::unknown, AlphaMode::unknown, (__bridge const void*)mv_tex);
            auto w_dp = fg_device.wrap_texture(depth_tex, ColorSpace::unknown, AlphaMode::unknown, (__bridge const void*)depth_tex);
            if (!w_mv || !w_dp) { out.error = "Failed to wrap game motion vector or depth texture"; return out; }
            opt.motion_vectors = std::move(*w_mv);
            opt.depth = std::move(*w_dp);
            opt.motion_vector_encoding = FRAMEGEN_MOTION_VECTOR_ENCODING_SIGNED_XY;
            opt.motion_vector_units = FRAMEGEN_MOTION_VECTOR_UNITS_PIXELS;
            opt.motion_vector_direction = (finite_or(pkt.motion_vector_scale_x, 1.0f) < 0.0f)
                ? FRAMEGEN_MOTION_VECTOR_DIRECTION_PREVIOUS_TO_CURRENT
                : FRAMEGEN_MOTION_VECTOR_DIRECTION_CURRENT_TO_PREVIOUS;
            opt.depth_encoding = pkt.depth_reversed ? FRAMEGEN_DEPTH_ENCODING_REVERSE_DEVICE_Z : FRAMEGEN_DEPTH_ENCODING_DEVICE_Z;
            opt.jitter_xy = std::array<float, 2>{finite_or(pkt.jitter_offset_x, 0.0f), finite_or(pkt.jitter_offset_y, 0.0f)};
            if (pkt.has_camera_matrices && all_finite(pkt.world_to_view) && all_finite(pkt.view_to_clip)) {
                // Core API expects camera_to_world (inverted back to world_to_view by MetalBackend).
                const simd_float4x4 w2v = load_mat4(pkt.world_to_view);
                const float det = simd_determinant(w2v);
                if (std::isfinite(det) && std::fabs(det) > 1e-12f) {
                    const auto c2w = store_mat4(simd_inverse(w2v));
                    if (all_finite(c2w)) {
                        opt.camera_to_world = c2w;
                        opt.projection = pkt.view_to_clip;
                    }
                }
            }
            if (ui_tex) {
                auto w_ui = fg_device.wrap_texture(ui_tex, color_space_for(ui_tex.pixelFormat),
                                                   AlphaMode::premultiplied, (__bridge const void*)ui_tex);
                if (!w_ui) { out.error = "Failed to wrap game UI texture"; return out; }
                opt.ui_texture = std::move(*w_ui);
            }
        }
        if (dep_ev && pkt.dependency_event_value > 0) {
            auto dep = fg_device.make_event_dependency(metal::EventPoint{dep_ev, pkt.dependency_event_value});
            if (!dep) { out.error = "Invalid producer dependency event"; return out; }
            sub.gpu_dependencies.push_back(std::move(*dep));
        }

        auto gen_res = generator->submit(sub);
        if (!gen_res) { out.error = gen_res.error().message; return out; }

        auto ev_res = fg_device.event_point(*gen_res->completion);
        id<MTLTexture> out_native = fg_device.native_texture(gen_res->texture);
        if (!out_native || !ev_res) { out.error = "Failed to export generated texture or completion event"; return out; }

        last_seq = seq; last_ts_ns = curr_ts; has_last_core = true;
        in_flight_gens[gen_cursor++ % kRingSize] = std::make_shared<GeneratedFrame>(std::move(*gen_res));

        (use_game_motion ? tier1_game_mv : tier2_fallback).fetch_add(1, std::memory_order_relaxed);
        total_submitted.fetch_add(1, std::memory_order_relaxed);

        out.upscaled_color_texture = (__bridge void*)curr_tex;
        out.interpolated_texture = (__bridge void*)out_native;
        out.completion_event = (__bridge void*)ev_res->event;
        out.completion_value = ev_res->value;
        out.ok = true;
        return out;
    }
};

UpscalerBridge::UpscalerBridge(std::unique_ptr<Impl> impl) : impl_(std::move(impl)) {}
UpscalerBridge::~UpscalerBridge() = default;
UpscalerBridge::UpscalerBridge(UpscalerBridge&&) noexcept = default;
UpscalerBridge& UpscalerBridge::operator=(UpscalerBridge&&) noexcept = default;

std::unique_ptr<UpscalerBridge> UpscalerBridge::create(void* native_mtl_device, UpscalerBridgeConfig config) {
    if (!native_mtl_device) return nullptr;
    auto impl = std::make_unique<Impl>();
    if (!impl->init((__bridge id<MTLDevice>)native_mtl_device, config)) return nullptr;
    return std::unique_ptr<UpscalerBridge>(new UpscalerBridge(std::move(impl)));
}

UpscalerSubmitOutput UpscalerBridge::submit(const UpscalerFramePacket& packet) {
    UpscalerSubmitOutput out{};
    if (!impl_) { out.error = "UpscalerBridge is not initialized"; return out; }

    std::lock_guard<std::mutex> lock(impl_->mutex);
    id<MTLTexture> prev_tex = (__bridge id<MTLTexture>)packet.prev_color_texture;
    id<MTLTexture> curr_tex = (__bridge id<MTLTexture>)packet.curr_color_texture;
    id<MTLTexture> hudless_tex = (__bridge id<MTLTexture>)packet.hudless_color_texture;
    id<MTLTexture> mv_tex = (__bridge id<MTLTexture>)packet.motion_vectors_texture;
    id<MTLTexture> depth_tex = (__bridge id<MTLTexture>)packet.depth_texture;
    id<MTLTexture> ui_tex = (__bridge id<MTLTexture>)packet.ui_texture;
    id<MTLSharedEvent> dep_ev = (__bridge id<MTLSharedEvent>)packet.dependency_event;
    id<MTLTexture> effective_curr = hudless_tex ? hudless_tex : curr_tex;

    if (impl_->config.prefer_chained_temporal_scaler && packet.has_valid_game_motion() &&
        packet.requires_upscaling() && effective_curr && depth_tex && mv_tex) {
        return impl_->submit_chained_locked(packet, effective_curr, depth_tex, mv_tex, ui_tex, dep_ev);
    }
    if (packet.has_valid_game_motion() && prev_tex && effective_curr && depth_tex && mv_tex) {
        return impl_->submit_via_core_locked(packet, prev_tex, effective_curr, depth_tex, mv_tex, ui_tex, dep_ev, true);
    }
    if (impl_->config.fallback_to_optical_flow && prev_tex && effective_curr) {
        return impl_->submit_via_core_locked(packet, prev_tex, effective_curr, nil, nil, nil, dep_ev, false);
    }
    out.error = "Packet lacked game motion vectors and Tier 2 fallback was disabled";
    return out;
}

bool UpscalerBridge::wait_for_output(const UpscalerSubmitOutput& output, std::uint64_t timeout_ms) const {
    if (!impl_ || !output.ok || !output.completion_event || output.completion_value == 0) return false;
    id<MTLSharedEvent> ev = (__bridge id<MTLSharedEvent>)output.completion_event;
    if (ev.signaledValue >= output.completion_value) return true;
    if (timeout_ms == 0) return false;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [ev notifyListener:impl_->event_listener atValue:output.completion_value
                 block:^(id<MTLSharedEvent>, uint64_t) { dispatch_semaphore_signal(sem); }];
    constexpr std::uint64_t kMaxMs = static_cast<std::uint64_t>(std::numeric_limits<std::int64_t>::max()) / 1'000'000ULL;
    const dispatch_time_t dl = (timeout_ms >= kMaxMs)
        ? DISPATCH_TIME_FOREVER
        : dispatch_time(DISPATCH_TIME_NOW, static_cast<std::int64_t>(timeout_ms) * 1'000'000LL);
    return dispatch_semaphore_wait(sem, dl) == 0;
}

UpscalerBridgeStats UpscalerBridge::stats() const noexcept {
    if (!impl_) return {};
    return {impl_->total_submitted.load(std::memory_order_relaxed),
            impl_->tier1_chained.load(std::memory_order_relaxed),
            impl_->tier1_game_mv.load(std::memory_order_relaxed),
            impl_->tier2_fallback.load(std::memory_order_relaxed),
            impl_->use_metal4};
}

} // namespace framegen::adapters::d3dmetal
