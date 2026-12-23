// SPDX-License-Identifier: Apache-2.0
#import "upscaler_bridge.hpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <dispatch/dispatch.h>
#import <simd/simd.h>

#include "framegen/frame_generator.hpp"
#include "framegen/metal.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <cstring>
#include <mutex>

namespace framegen::adapters::d3dmetal {
namespace {

simd_float4x4 load_mat4(const std::array<float, 16>& m) noexcept {
    simd_float4x4 out;
    out.columns[0] = simd_make_float4(m[0], m[1], m[2], m[3]);
    out.columns[1] = simd_make_float4(m[4], m[5], m[6], m[7]);
    out.columns[2] = simd_make_float4(m[8], m[9], m[10], m[11]);
    out.columns[3] = simd_make_float4(m[12], m[13], m[14], m[15]);
    return out;
}

ColorSpace color_space_for(MTLPixelFormat fmt) noexcept {
    switch (fmt) {
        case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Unorm_sRGB:
            return ColorSpace::srgb;
        default:
            return ColorSpace::linear_srgb;
    }
}

FrameColorMetadata color_meta_for(MTLPixelFormat fmt) noexcept {
    switch (fmt) {
        case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Unorm_sRGB:
            return {TransferFunction::srgb, DynamicRange::sdr};
        case MTLPixelFormatRGBA16Float:
        case MTLPixelFormatRGB10A2Unorm:
        case MTLPixelFormatBGR10A2Unorm:
            return {TransferFunction::linear, DynamicRange::hdr};
        default:
            return {TransferFunction::linear, DynamicRange::sdr};
    }
}

} // namespace

struct UpscalerBridge::Impl {
    static constexpr std::uint32_t kRingSize = 3;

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
        std::uint64_t signaled_value{0};
    };

    // Metal 4 chained upscaler -> frame interpolator state (macOS 26+/27+)
    bool use_metal4{false};
    __strong id<MTL4CommandQueue> queue4 API_AVAILABLE(macos(26.0)) {nil};
    __strong id<MTL4Compiler> compiler4 API_AVAILABLE(macos(26.0)) {nil};
    std::array<Mtl4ChainSlot, 4> chain_slots4{};
    std::uint32_t alloc_cursor{0};

    __strong id<MTL4FXTemporalScaler> scaler4 API_AVAILABLE(macos(26.0)) {nil};
    __strong id<MTL4FXFrameInterpolator> fi4 API_AVAILABLE(macos(26.0)) {nil};
    __strong id<MTLFXTemporalScaler> scaler3 API_AVAILABLE(macos(13.0)) {nil};
    __strong id<MTLFXFrameInterpolator> fi3 API_AVAILABLE(macos(26.0)) {nil};

    std::uint32_t chain_in_w{0}, chain_in_h{0}, chain_out_w{0}, chain_out_h{0};
    MTLPixelFormat chain_color_fmt{MTLPixelFormatInvalid};
    MTLPixelFormat chain_depth_fmt{MTLPixelFormatInvalid};
    MTLPixelFormat chain_mv_fmt{MTLPixelFormatInvalid};
    MTLPixelFormat chain_ui_fmt{MTLPixelFormatInvalid};
    bool chain_has_ui{false};

    std::array<__strong id<MTLTexture>, kRingSize> upscaled_ring{};
    std::array<__strong id<MTLTexture>, kRingSize> interp_ring{};
    std::uint32_t ring_cursor{0};
    std::uint32_t prev_upscaled_slot{0};
    bool has_prev_upscaled{false};

    // Core FG-Metal backend for Tier 1 native-res and Tier 2 optical-flow fallback
    metal::Device fg_device;
    std::unique_ptr<FrameGenerator> generator;
    std::shared_ptr<GeneratedFrame> last_generated_frame;
    std::uint64_t last_seq{0};
    std::int64_t last_ts_ns{0};

    // Telemetry
    std::atomic<std::uint64_t> total_submitted{0};
    std::atomic<std::uint64_t> tier1_chained{0};
    std::atomic<std::uint64_t> tier1_game_mv{0};
    std::atomic<std::uint64_t> tier2_fallback{0};

    bool init(id<MTLDevice> dev, UpscalerBridgeConfig cfg) {
        if (!dev) return false;
        device = dev;
        config = cfg;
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
                    MTL4CompilerDescriptor* cd = [[MTL4CompilerDescriptor alloc] init];
                    NSError* err = nil;
                    compiler4 = [dev newCompilerWithDescriptor:cd error:&err];
                    bool all_slots = (queue4 && compiler4);
                    for (auto& s : chain_slots4) {
                        if (!all_slots) break;
                        s.cb = [dev newCommandBuffer];
                        s.alloc = [dev newCommandAllocator];
                        s.signaled_value = 0;
                        if (!s.cb || !s.alloc) all_slots = false;
                    }
                    use_metal4 = all_slots;
                }
            }
        }

        metal::FfxOptions opts{};
        opts.use_fused_postprocess = true;
        opts.use_metal4 = cfg.use_metal4;
        opts.use_zsad = cfg.use_zsad;
        auto dev_res = metal::Device::create_ffx(dev, opts);
        if (!dev_res.has_value()) return false;
        auto gen_res = FrameGenerator::create(dev_res.value().backend());
        if (!gen_res.has_value()) return false;
        fg_device = std::move(dev_res.value());
        generator = std::make_unique<FrameGenerator>(std::move(gen_res.value()));
        return queue3 != nil && chained_event != nil;
    }

    bool ensure_chained_pipeline_locked(const UpscalerFramePacket& pkt,
                                        id<MTLTexture> curr_tex,
                                        id<MTLTexture> depth_tex,
                                        id<MTLTexture> mv_tex,
                                        id<MTLTexture> ui_tex) {
        const std::uint32_t iw = pkt.render_width;
        const std::uint32_t ih = pkt.render_height;
        const std::uint32_t ow = pkt.output_width;
        const std::uint32_t oh = pkt.output_height;
        const MTLPixelFormat cfmt = curr_tex.pixelFormat;
        const MTLPixelFormat dfmt = depth_tex.pixelFormat;
        const MTLPixelFormat mfmt = mv_tex.pixelFormat;
        const bool has_ui = (ui_tex != nil);
        const MTLPixelFormat ufmt = has_ui ? ui_tex.pixelFormat : MTLPixelFormatInvalid;

        const bool unchanged =
            chain_in_w == iw && chain_in_h == ih &&
            chain_out_w == ow && chain_out_h == oh &&
            chain_color_fmt == cfmt && chain_depth_fmt == dfmt &&
            chain_mv_fmt == mfmt && chain_has_ui == has_ui &&
            chain_ui_fmt == ufmt &&
            upscaled_ring[0] != nil && interp_ring[0] != nil;
        if (unchanged) return true;

        MTLTextureDescriptor* out_td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:cfmt
                                                                                          width:ow
                                                                                         height:oh
                                                                                      mipmapped:NO];
        out_td.storageMode = MTLStorageModePrivate;
        out_td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;

        for (std::uint32_t i = 0; i < kRingSize; ++i) {
            upscaled_ring[i] = [device newTextureWithDescriptor:out_td];
            interp_ring[i] = [device newTextureWithDescriptor:out_td];
            if (!upscaled_ring[i] || !interp_ring[i]) return false;
        }

        if (@available(macOS 26.0, *)) {
            MTLFXTemporalScalerDescriptor* tsd = [[MTLFXTemporalScalerDescriptor alloc] init];
            tsd.inputWidth = iw;
            tsd.inputHeight = ih;
            tsd.outputWidth = ow;
            tsd.outputHeight = oh;
            tsd.colorTextureFormat = cfmt;
            tsd.depthTextureFormat = dfmt;
            tsd.motionTextureFormat = mfmt;
            tsd.outputTextureFormat = cfmt;

            MTLFXFrameInterpolatorDescriptor* fid = [[MTLFXFrameInterpolatorDescriptor alloc] init];
            fid.inputWidth = iw;
            fid.inputHeight = ih;
            fid.outputWidth = ow;
            fid.outputHeight = oh;
            fid.colorTextureFormat = cfmt;
            fid.depthTextureFormat = dfmt;
            fid.motionTextureFormat = mfmt;
            fid.outputTextureFormat = cfmt;
            if (has_ui) {
                fid.uiTextureFormat = ufmt;
            }
            if (@available(macOS 27.0, *)) {
                if ([fid respondsToSelector:@selector(setScaler:)]) {
                    // Scaler is attached right after creation below.
                }
            }

            if (use_metal4 && compiler4) {
                scaler4 = [tsd newTemporalScalerWithDevice:device compiler:compiler4];
                if (@available(macOS 27.0, *)) {
                    if (scaler4 && [fid respondsToSelector:@selector(setScaler:)]) {
                        [fid setValue:scaler4 forKey:@"scaler"];
                    }
                }
                fi4 = [fid newFrameInterpolatorWithDevice:device compiler:compiler4];
                if (!scaler4 || !fi4) return false;
            } else {
                scaler3 = [tsd newTemporalScalerWithDevice:device];
                if (@available(macOS 27.0, *)) {
                    if (scaler3 && [fid respondsToSelector:@selector(setScaler:)]) {
                        [fid setValue:scaler3 forKey:@"scaler"];
                    }
                }
                fi3 = [fid newFrameInterpolatorWithDevice:device];
                if (!scaler3 || !fi3) return false;
            }
        } else {
            return false;
        }

        chain_in_w = iw;
        chain_in_h = ih;
        chain_out_w = ow;
        chain_out_h = oh;
        chain_color_fmt = cfmt;
        chain_depth_fmt = dfmt;
        chain_mv_fmt = mfmt;
        chain_has_ui = has_ui;
        chain_ui_fmt = ufmt;
        has_prev_upscaled = false;
        return true;
    }

    UpscalerSubmitOutput submit_chained_locked(const UpscalerFramePacket& pkt,
                                               id<MTLTexture> curr_tex,
                                               id<MTLTexture> depth_tex,
                                               id<MTLTexture> mv_tex,
                                               id<MTLTexture> ui_tex,
                                               id<MTLSharedEvent> dep_ev) {
        UpscalerSubmitOutput out{};
        out.tier = UpscalerExecutionTier::tier1_chained_upscale_fg;

        if (!ensure_chained_pipeline_locked(pkt, curr_tex, depth_tex, mv_tex, ui_tex)) {
            out.error = "Failed to initialize chained MetalFX temporal scaler + frame interpolator";
            return out;
        }

        const std::uint32_t curr_slot = ring_cursor % kRingSize;
        ring_cursor++;
        id<MTLTexture> curr_upscaled = upscaled_ring[curr_slot];
        id<MTLTexture> prev_upscaled = has_prev_upscaled ? upscaled_ring[prev_upscaled_slot] : curr_upscaled;
        id<MTLTexture> interp_out = interp_ring[curr_slot];
        const bool do_reset = pkt.reset_history || !has_prev_upscaled;
        const std::uint64_t ev_val = next_chained_val++;

        if (@available(macOS 26.0, *)) {
            if (use_metal4 && queue4 && chain_slots4[0].cb && scaler4 && fi4) {
                // Choose a Metal 4 command slot whose prior GPU commit has completed;
                // if all 4 slots are still in flight under burst load, wait on the
                // oldest slot so we never reset a live GPU allocator.
                Mtl4ChainSlot* chosen = nullptr;
                const std::uint64_t signaled = chained_event.signaledValue;
                for (std::size_t step = 0; step < chain_slots4.size(); ++step) {
                    const std::size_t idx = (alloc_cursor + step) % chain_slots4.size();
                    if (signaled >= chain_slots4[idx].signaled_value) {
                        chosen = &chain_slots4[idx];
                        alloc_cursor = static_cast<std::uint32_t>((idx + 1u) % chain_slots4.size());
                        break;
                    }
                }
                if (!chosen) {
                    chosen = &chain_slots4[alloc_cursor % chain_slots4.size()];
                    alloc_cursor = static_cast<std::uint32_t>((alloc_cursor + 1u) % chain_slots4.size());
                    if (chained_event.signaledValue < chosen->signaled_value) {
                        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                        [chained_event notifyListener:event_listener
                                              atValue:chosen->signaled_value
                                                block:^(id<MTLSharedEvent> e, uint64_t v) {
                                                    (void)e;
                                                    (void)v;
                                                    dispatch_semaphore_signal(sem);
                                                }];
                        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2'000'000'000LL));
                    }
                }

                id<MTL4CommandBuffer> cb4 = chosen->cb;
                [chosen->alloc reset];
                [cb4 beginCommandBufferWithAllocator:chosen->alloc];

                MTLResidencySetDescriptor* rsd = [[MTLResidencySetDescriptor alloc] init];
                rsd.initialCapacity = 10;
                id<MTLResidencySet> rs = [device newResidencySetWithDescriptor:rsd error:nil];
                [rs addAllocation:curr_tex];
                [rs addAllocation:depth_tex];
                [rs addAllocation:mv_tex];
                [rs addAllocation:prev_upscaled];
                [rs addAllocation:curr_upscaled];
                [rs addAllocation:interp_out];
                if (ui_tex) [rs addAllocation:ui_tex];
                [rs commit];
                [cb4 useResidencySet:rs];

                // Inter-CB consumer barrier: order this frame after prior MetalFX
                // passes committed to `queue4` before reusing internal scaler history.
                {
                    id<MTL4ComputeCommandEncoder> pre = [cb4 computeCommandEncoder];
                    [pre barrierAfterQueueStages:(MTLStageDispatch | MTLStageBlit | MTLStageFragment)
                                    beforeStages:(MTLStageDispatch | MTLStageBlit | MTLStageFragment)
                               visibilityOptions:MTL4VisibilityOptionDevice];
                    [pre endEncoding];
                }

                // Step 1: MTL4FXTemporalScaler (render_res -> output_res)
                scaler4.colorTexture = curr_tex;
                scaler4.depthTexture = depth_tex;
                scaler4.motionTexture = mv_tex;
                scaler4.outputTexture = curr_upscaled;
                scaler4.motionVectorScaleX = pkt.motion_vector_scale_x;
                scaler4.motionVectorScaleY = pkt.motion_vector_scale_y;
                scaler4.jitterOffsetX = pkt.jitter_offset_x;
                scaler4.jitterOffsetY = pkt.jitter_offset_y;
                scaler4.depthReversed = pkt.depth_reversed ? YES : NO;
                scaler4.reset = do_reset ? YES : NO;
                [scaler4 encodeToCommandBuffer:cb4];

                // Intra-CB barrier: ensure temporal scaler finishes writing
                // `curr_upscaled` before frame interpolator reads it.
                {
                    id<MTL4ComputeCommandEncoder> mid = [cb4 computeCommandEncoder];
                    [mid barrierAfterQueueStages:(MTLStageDispatch | MTLStageBlit | MTLStageFragment)
                                    beforeStages:(MTLStageDispatch | MTLStageBlit | MTLStageFragment)
                               visibilityOptions:MTL4VisibilityOptionDevice];
                    [mid endEncoding];
                }

                // Step 2: MTL4FXFrameInterpolator chained directly on same MTL4CommandBuffer
                fi4.prevColorTexture = prev_upscaled;
                fi4.colorTexture = curr_upscaled;
                fi4.depthTexture = depth_tex;
                fi4.motionTexture = mv_tex;
                fi4.outputTexture = interp_out;
                fi4.motionVectorScaleX = pkt.motion_vector_scale_x;
                fi4.motionVectorScaleY = pkt.motion_vector_scale_y;
                fi4.jitterOffsetX = pkt.jitter_offset_x;
                fi4.jitterOffsetY = pkt.jitter_offset_y;
                fi4.deltaTime = std::clamp(pkt.delta_time_sec, 0.001f, 0.25f);
                fi4.nearPlane = pkt.near_plane;
                fi4.farPlane = pkt.far_plane;
                fi4.fieldOfView = pkt.field_of_view;
                fi4.aspectRatio = static_cast<float>(pkt.output_width) /
                                  static_cast<float>(std::max<std::uint32_t>(1u, pkt.output_height));
                fi4.depthReversed = pkt.depth_reversed ? YES : NO;
                fi4.shouldResetHistory = do_reset ? YES : NO;
                if (ui_tex) {
                    fi4.uiTexture = ui_tex;
                    fi4.isUITextureComposited = NO;
                }
                if (@available(macOS 27.0, *)) {
                    if (pkt.has_camera_matrices) {
                        fi4.worldToViewMatrix = load_mat4(pkt.world_to_view);
                        fi4.viewToClipMatrix = load_mat4(pkt.view_to_clip);
                    }
                }
                [fi4 encodeToCommandBuffer:cb4];
                [cb4 endCommandBuffer];

                if (dep_ev && pkt.dependency_event_value > 0) {
                    [queue4 waitForEvent:dep_ev value:pkt.dependency_event_value];
                }
                chosen->signaled_value = ev_val;
                // Retain residency set and textures through GPU completion so ARC
                // never deallocates them while `cb4` is still executing on GPU.
                MTL4CommitOptions* opts = [[MTL4CommitOptions alloc] init];
                id<MTLResidencySet> keep_rs = rs;
                id<MTLTexture> keep_u = curr_upscaled;
                id<MTLTexture> keep_p = prev_upscaled;
                id<MTLTexture> keep_i = interp_out;
                [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
                    (void)fb;
                    (void)keep_rs;
                    (void)keep_u;
                    (void)keep_p;
                    (void)keep_i;
                }];
                id<MTL4CommandBuffer> cbs[1] = {cb4};
                [queue4 commit:cbs count:1 options:opts];
                [queue4 signalEvent:chained_event value:ev_val];
            } else if (scaler3 && fi3) {
                id<MTLCommandBuffer> cb = [queue3 commandBuffer];
                if (dep_ev && pkt.dependency_event_value > 0) {
                    [cb encodeWaitForEvent:dep_ev value:pkt.dependency_event_value];
                }
                scaler3.colorTexture = curr_tex;
                scaler3.depthTexture = depth_tex;
                scaler3.motionTexture = mv_tex;
                scaler3.outputTexture = curr_upscaled;
                scaler3.motionVectorScaleX = pkt.motion_vector_scale_x;
                scaler3.motionVectorScaleY = pkt.motion_vector_scale_y;
                scaler3.jitterOffsetX = pkt.jitter_offset_x;
                scaler3.jitterOffsetY = pkt.jitter_offset_y;
                scaler3.depthReversed = pkt.depth_reversed ? YES : NO;
                scaler3.reset = do_reset ? YES : NO;
                [scaler3 encodeToCommandBuffer:cb];

                fi3.prevColorTexture = prev_upscaled;
                fi3.colorTexture = curr_upscaled;
                fi3.depthTexture = depth_tex;
                fi3.motionTexture = mv_tex;
                fi3.outputTexture = interp_out;
                fi3.motionVectorScaleX = pkt.motion_vector_scale_x;
                fi3.motionVectorScaleY = pkt.motion_vector_scale_y;
                fi3.jitterOffsetX = pkt.jitter_offset_x;
                fi3.jitterOffsetY = pkt.jitter_offset_y;
                fi3.deltaTime = std::clamp(pkt.delta_time_sec, 0.001f, 0.25f);
                fi3.nearPlane = pkt.near_plane;
                fi3.farPlane = pkt.far_plane;
                fi3.fieldOfView = pkt.field_of_view;
                fi3.aspectRatio = static_cast<float>(pkt.output_width) /
                                  static_cast<float>(std::max<std::uint32_t>(1u, pkt.output_height));
                fi3.depthReversed = pkt.depth_reversed ? YES : NO;
                fi3.shouldResetHistory = do_reset ? YES : NO;
                if (ui_tex) {
                    fi3.uiTexture = ui_tex;
                    fi3.isUITextureComposited = NO;
                }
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

    UpscalerSubmitOutput submit_via_core_locked(const UpscalerFramePacket& pkt,
                                                id<MTLTexture> prev_tex,
                                                id<MTLTexture> curr_tex,
                                                id<MTLTexture> depth_tex,
                                                id<MTLTexture> mv_tex,
                                                id<MTLTexture> ui_tex,
                                                id<MTLSharedEvent> dep_ev,
                                                bool use_game_motion) {
        UpscalerSubmitOutput out{};
        out.tier = use_game_motion ? UpscalerExecutionTier::tier1_game_motion_fg
                                   : UpscalerExecutionTier::tier2_optical_flow_fallback;

        if (!prev_tex || !curr_tex) {
            out.error = "prev_color_texture and curr_color_texture are required";
            return out;
        }

        const ColorSpace cs = color_space_for(curr_tex.pixelFormat);
        const FrameColorMetadata meta = color_meta_for(curr_tex.pixelFormat);
        auto wrap_prev = fg_device.wrap_texture(prev_tex, cs, AlphaMode::opaque, (__bridge const void*)prev_tex);
        auto wrap_curr = fg_device.wrap_texture(curr_tex, cs, AlphaMode::opaque, (__bridge const void*)curr_tex);
        if (!wrap_prev || !wrap_curr) {
            out.error = "Failed to wrap prev/curr Metal textures";
            return out;
        }

        const std::uint64_t seq = (pkt.frame_sequence > last_seq) ? pkt.frame_sequence : (last_seq + 1u);
        const std::int64_t dur = std::clamp<std::int64_t>(
            static_cast<std::int64_t>(pkt.delta_time_sec * 1e9), 1'000'000, 250'000'000);
        const std::int64_t curr_ts = (pkt.timestamp_ns > last_ts_ns) ? pkt.timestamp_ns : (last_ts_ns + dur);
        const std::int64_t prev_ts = curr_ts - dur;

        FrameSubmission sub{};
        sub.previous.texture = std::move(*wrap_prev);
        sub.previous.timing.sequence = seq > 0 ? seq - 1u : 0u;
        sub.previous.timing.timestamp_ns = prev_ts;
        sub.previous.timing.clock_domain = 1;
        sub.previous.timing.duration_ns = dur;
        sub.previous.color_metadata = meta;

        sub.current.texture = std::move(*wrap_curr);
        sub.current.timing.sequence = seq;
        sub.current.timing.timestamp_ns = curr_ts;
        sub.current.timing.clock_domain = 1;
        sub.current.timing.duration_ns = dur;
        sub.current.color_metadata = meta;

        sub.interpolation = 0.5f;
        sub.reset_history = pkt.reset_history || (last_seq == 0);
        sub.hud_options.mode = (!use_game_motion && config.hud_protection)
                                   ? HudMode::automatic_protection
                                   : HudMode::no_hud_knowledge;

        if (use_game_motion && mv_tex && depth_tex) {
            if (auto w_mv = fg_device.wrap_texture(mv_tex, ColorSpace::unknown, AlphaMode::unknown, (__bridge const void*)mv_tex)) {
                sub.current.optional_inputs.motion_vectors = std::move(*w_mv);
            }
            if (auto w_d = fg_device.wrap_texture(depth_tex, ColorSpace::unknown, AlphaMode::unknown, (__bridge const void*)depth_tex)) {
                sub.current.optional_inputs.depth = std::move(*w_d);
            }
            sub.current.optional_inputs.jitter_xy = std::array<float, 2>{pkt.jitter_offset_x, pkt.jitter_offset_y};
            if (pkt.has_camera_matrices) {
                sub.current.optional_inputs.camera_to_world = pkt.world_to_view;
                sub.current.optional_inputs.projection = pkt.view_to_clip;
            }
            if (ui_tex) {
                if (auto w_ui = fg_device.wrap_texture(ui_tex, color_space_for(ui_tex.pixelFormat),
                                                       AlphaMode::premultiplied, (__bridge const void*)ui_tex)) {
                    sub.current.optional_inputs.ui_texture = std::move(*w_ui);
                }
            }
        }

        if (dep_ev && pkt.dependency_event_value > 0) {
            if (auto dep = fg_device.make_event_dependency(metal::EventPoint{dep_ev, pkt.dependency_event_value})) {
                sub.gpu_dependencies.push_back(std::move(*dep));
            }
        }

        auto gen_res = generator->submit(sub);
        if (!gen_res) {
            out.error = gen_res.error().message;
            return out;
        }

        last_seq = seq;
        last_ts_ns = curr_ts;

        auto ev_res = fg_device.event_point(*gen_res->completion);
        id<MTLTexture> out_native = fg_device.native_texture(gen_res->texture);
        last_generated_frame = std::make_shared<GeneratedFrame>(std::move(*gen_res));

        if (use_game_motion) {
            tier1_game_mv.fetch_add(1, std::memory_order_relaxed);
        } else {
            tier2_fallback.fetch_add(1, std::memory_order_relaxed);
        }
        total_submitted.fetch_add(1, std::memory_order_relaxed);

        out.upscaled_color_texture = (__bridge void*)curr_tex;
        out.interpolated_texture = (__bridge void*)out_native;
        if (ev_res) {
            out.completion_event = (__bridge void*)ev_res->event;
            out.completion_value = ev_res->value;
        }
        out.ok = (out_native != nil);
        return out;
    }
};

UpscalerBridge::UpscalerBridge(std::unique_ptr<Impl> impl) : impl_(std::move(impl)) {}
UpscalerBridge::~UpscalerBridge() = default;
UpscalerBridge::UpscalerBridge(UpscalerBridge&&) noexcept = default;
UpscalerBridge& UpscalerBridge::operator=(UpscalerBridge&&) noexcept = default;

std::unique_ptr<UpscalerBridge> UpscalerBridge::create(void* native_mtl_device,
                                                       UpscalerBridgeConfig config) {
    if (!native_mtl_device) return nullptr;
    auto impl = std::make_unique<Impl>();
    id<MTLDevice> dev = (__bridge id<MTLDevice>)native_mtl_device;
    if (!impl->init(dev, config)) return nullptr;
    return std::unique_ptr<UpscalerBridge>(new UpscalerBridge(std::move(impl)));
}

UpscalerSubmitOutput UpscalerBridge::submit(const UpscalerFramePacket& packet) {
    UpscalerSubmitOutput out{};
    if (!impl_) {
        out.error = "UpscalerBridge is not initialized";
        return out;
    }

    std::lock_guard<std::mutex> lock(impl_->mutex);
    id<MTLTexture> prev_tex = (__bridge id<MTLTexture>)packet.prev_color_texture;
    id<MTLTexture> curr_tex = (__bridge id<MTLTexture>)packet.curr_color_texture;
    id<MTLTexture> hudless_tex = (__bridge id<MTLTexture>)packet.hudless_color_texture;
    id<MTLTexture> mv_tex = (__bridge id<MTLTexture>)packet.motion_vectors_texture;
    id<MTLTexture> depth_tex = (__bridge id<MTLTexture>)packet.depth_texture;
    id<MTLTexture> ui_tex = (__bridge id<MTLTexture>)packet.ui_texture;
    id<MTLSharedEvent> dep_ev = (__bridge id<MTLSharedEvent>)packet.dependency_event;

    id<MTLTexture> effective_curr = hudless_tex ? hudless_tex : curr_tex;

    // Tier 1A: Chained Temporal Scaler + Frame Interpolator (render_res < output_res)
    if (impl_->config.prefer_chained_temporal_scaler &&
        packet.has_valid_game_motion() &&
        packet.requires_upscaling() &&
        effective_curr && depth_tex && mv_tex) {
        return impl_->submit_chained_locked(packet, effective_curr, depth_tex, mv_tex, ui_tex, dep_ev);
    }

    // Tier 1B: Native-resolution Game MVs + Depth (+ optional UI)
    if (packet.has_valid_game_motion() && prev_tex && effective_curr && depth_tex && mv_tex) {
        return impl_->submit_via_core_locked(packet, prev_tex, effective_curr, depth_tex, mv_tex, ui_tex, dep_ev, true);
    }

    // Tier 2: Optical-Flow + MetalFX + Fused HUD Protection Fallback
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
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [ev notifyListener:impl_->event_listener atValue:output.completion_value block:^(id<MTLSharedEvent> e, uint64_t v) {
        (void)e;
        (void)v;
        dispatch_semaphore_signal(sem);
    }];
    const dispatch_time_t dl = dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(timeout_ms) * 1'000'000LL);
    return dispatch_semaphore_wait(sem, dl) == 0;
}

UpscalerBridgeStats UpscalerBridge::stats() const noexcept {
    UpscalerBridgeStats s{};
    if (!impl_) return s;
    s.total_submitted = impl_->total_submitted.load(std::memory_order_relaxed);
    s.tier1_chained_frames = impl_->tier1_chained.load(std::memory_order_relaxed);
    s.tier1_game_mv_frames = impl_->tier1_game_mv.load(std::memory_order_relaxed);
    s.tier2_fallback_frames = impl_->tier2_fallback.load(std::memory_order_relaxed);
    s.metal4_active = impl_->use_metal4;
    return s;
}

} // namespace framegen::adapters::d3dmetal
