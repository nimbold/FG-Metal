// SPDX-License-Identifier: Apache-2.0
#import "ffx_optical_flow.hpp"

#import <Foundation/Foundation.h>
#import <MetalFX/MetalFX.h>

#include "ffx_optical_flow_shader.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstring>
#include <string>

namespace framegen::metal::detail {
namespace {

struct alignas(16) FfxOpticalFlowParamsGpu { std::uint32_t level, numLevels, sceneChanged, useGpuScd; };
struct alignas(16) FfxScdParamsGpu { float threshold; std::uint32_t reset_history, r1, r2; };
struct alignas(16) FfxPyramidParamsGpu { std::uint32_t write_next, r0, r1, r2; };
struct alignas(16) HudStabilityParamsGpu {
    float thinDeltaMax, thinEdgeMin, contrastFloor, ratioLow, ratioHigh, absDeltaMax;
    std::uint32_t r0, r1;
};

Result<void> fail(ErrorCode code, std::string msg) { return std::unexpected(Error{code, std::move(msg)}); }

bool matches_texture(id<MTLTexture> t, id<MTLTexture> ref, MTLPixelFormat fmt) {
    return t && t.device == ref.device && t.textureType == MTLTextureType2D && t.sampleCount == 1 &&
           t.width == ref.width && t.height == ref.height && t.pixelFormat == fmt;
}
bool is_valid_motion_format(MTLPixelFormat f) noexcept { return f == MTLPixelFormatRG16Float || f == MTLPixelFormatRG32Float; }
bool is_valid_depth_format(MTLPixelFormat f) noexcept {
    return f == MTLPixelFormatR32Float || f == MTLPixelFormatR16Float ||
           f == MTLPixelFormatDepth32Float || f == MTLPixelFormatDepth16Unorm;
}
bool valid_2d_texture(id<MTLTexture> t, id<MTLDevice> dev, MTLPixelFormat fmt) {
    return t && t.device == dev && t.textureType == MTLTextureType2D && t.sampleCount == 1 &&
           t.width >= 1u && t.height >= 1u && t.pixelFormat == fmt;
}
bool readable(id<MTLTexture> t) { return t.usage == MTLTextureUsageUnknown || (t.usage & MTLTextureUsageShaderRead); }
bool valid_pair(id<MTLDevice> cb_dev, id<MTLDevice> dev, id<MTLTexture> prev, id<MTLTexture> curr) {
    return cb_dev == dev && curr.device == dev && readable(prev) && readable(curr) &&
           matches_texture(prev, curr, curr.pixelFormat) && matches_texture(curr, prev, prev.pixelFormat);
}
std::string ns_error_msg(NSError* err, const char* fallback) {
    const char* s = (err && err.localizedDescription) ? err.localizedDescription.UTF8String : nullptr;
    return s ? std::string(s) : std::string(fallback);
}
id<MTLTexture> make_private_tex(id<MTLDevice> dev, MTLPixelFormat fmt, std::uint32_t w, std::uint32_t h, MTLTextureUsage usage) {
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = usage;
    return [dev newTextureWithDescriptor:d];
}
std::uint32_t compute_num_levels(std::uint32_t w, std::uint32_t h) noexcept {
    std::uint32_t levels = 1;
    while (levels < 5u && w > 96u && h > 64u) { w = (w + 1u) / 2u; h = (h + 1u) / 2u; ++levels; }
    return levels;
}

void apply_common_mfx_properties(
    id<MTLFXFrameInterpolatorBase> fi, id<MTLTexture> prev_color, id<MTLTexture> curr_color,
    id<MTLTexture> depth_tex, id<MTLTexture> motion_tex, id<MTLTexture> out_tex,
    float delta_time, float mv_scale_x, float mv_scale_y,
    const FfxOpticalFlowPipeline::GameMotionInputs* supplied,
    const FfxOpticalFlowPipeline::Options& opts, bool reset_history,
    std::uint32_t w, std::uint32_t h) API_AVAILABLE(macos(26.0)) {
    fi.prevColorTexture = prev_color;
    fi.colorTexture = curr_color;
    fi.depthTexture = depth_tex;
    fi.motionTexture = motion_tex;
    fi.outputTexture = out_tex;
    fi.deltaTime = delta_time;
    fi.nearPlane = supplied ? supplied->near_plane : 0.1f;
    fi.farPlane = supplied ? supplied->far_plane : 100.0f;
    fi.fieldOfView = supplied ? supplied->field_of_view : 60.0f;
    fi.aspectRatio = static_cast<float>(w) / static_cast<float>(h);
    fi.motionVectorScaleX = mv_scale_x;
    fi.motionVectorScaleY = mv_scale_y;
    fi.depthReversed = (supplied && supplied->depth_reversed) ? YES : NO;
    fi.jitterOffsetX = supplied ? supplied->jitter_offset_x : 0.0f;
    fi.jitterOffsetY = supplied ? supplied->jitter_offset_y : 0.0f;
    fi.uiTexture = (supplied && supplied->ui_texture) ? supplied->ui_texture : nil;
    fi.uiTextureComposited = (supplied && supplied->ui_texture && supplied->ui_texture_composited) ? YES : NO;
    fi.shouldResetHistory = reset_history ? YES : NO;

    if (@available(macOS 27.0, *)) {
        const auto& r = opts.content_rect;
        if (r.width > 0u && r.height > 0u &&
            r.offset_x <= w && r.width <= w - r.offset_x &&
            r.offset_y <= h && r.height <= h - r.offset_y) {
            const auto iw = static_cast<std::uint32_t>(fi.inputWidth), ih = static_cast<std::uint32_t>(fi.inputHeight);
            const std::uint32_t ox = static_cast<std::uint32_t>((static_cast<std::uint64_t>(r.offset_x) * iw) / w);
            const std::uint32_t oy = static_cast<std::uint32_t>((static_cast<std::uint64_t>(r.offset_y) * ih) / h);
            const std::uint32_t cw = static_cast<std::uint32_t>((static_cast<std::uint64_t>(r.width) * iw) / w);
            const std::uint32_t ch = static_cast<std::uint32_t>((static_cast<std::uint64_t>(r.height) * ih) / h);
            fi.contentWidth = std::min(std::max<std::uint32_t>(1u, cw), iw - ox);
            fi.contentHeight = std::min(std::max<std::uint32_t>(1u, ch), ih - oy);
            fi.depthContentOffsetX = fi.motionContentOffsetX = ox;
            fi.depthContentOffsetY = fi.motionContentOffsetY = oy;
            fi.outputOffsetX = r.offset_x;
            fi.outputOffsetY = r.offset_y;
        } else {
            fi.contentWidth = fi.inputWidth;
            fi.contentHeight = fi.inputHeight;
            fi.depthContentOffsetX = fi.depthContentOffsetY = 0u;
            fi.motionContentOffsetX = fi.motionContentOffsetY = 0u;
            fi.outputOffsetX = fi.outputOffsetY = 0u;
        }
        if (supplied && supplied->has_camera_matrices) {
            fi.worldToViewMatrix = supplied->world_to_view_matrix;
            fi.viewToClipMatrix = supplied->view_to_clip_matrix;
        }
    }
}

struct GameInterpolatorKey {
    std::uint32_t in_w{}, in_h{}, out_w{}, out_h{};
    MTLPixelFormat color_fmt{MTLPixelFormatInvalid}, depth_fmt{MTLPixelFormatInvalid};
    MTLPixelFormat motion_fmt{MTLPixelFormatInvalid}, ui_fmt{MTLPixelFormatInvalid};
    __weak id<MTLFXFrameInterpolatableScaler> scaler{nil};
    bool has_scaler{false};
    bool matches(const GameInterpolatorKey& o) const noexcept {
        return in_w == o.in_w && in_h == o.in_h && out_w == o.out_w && out_h == o.out_h &&
               color_fmt == o.color_fmt && depth_fmt == o.depth_fmt &&
               motion_fmt == o.motion_fmt && ui_fmt == o.ui_fmt &&
               has_scaler == o.has_scaler && (!has_scaler || scaler == o.scaler);
    }
};

} // namespace

struct FfxKernels {
    bool mfx_supported{false}, mfx4_supported{false};
    id<MTLDevice> device{nil};
    id<MTL4Compiler> mtl4_compiler API_AVAILABLE(macos(26.0)) {nil};
    id<MTLComputePipelineState> pso_prepare_luma{nil}, pso_downsample_2x{nil};
    id<MTLComputePipelineState> pso_scd_hist{nil}, pso_scd_div{nil}, pso_scd_commit{nil};
    id<MTLComputePipelineState> pso_fill_depth{nil}, pso_compute_v5{nil}, pso_compute_v5_zsad{nil};
    id<MTLComputePipelineState> pso_filter_v5{nil}, pso_scale_v5{nil};
    id<MTLComputePipelineState> pso_export_rg16f{nil}, pso_upsample_mv{nil}, pso_hud_blend{nil};
};

struct FfxOpticalFlowPipeline::Impl {
    std::shared_ptr<const FfxKernels> kernels;
    std::uint32_t width{0}, height{0}, num_levels{0};
    MTLPixelFormat color_format{MTLPixelFormatInvalid};

    std::array<id<MTLTexture>, 5> luma_prev{}, luma_curr{}, of_ping{}, of_pong{};
    id<MTLTexture> mv_coarse{nil}, mv_fullres{nil}, dummy_depth_coarse{nil}, mfx_intermediate{nil};

    std::uint64_t last_curr_tag{0}, last_scd_tag{0}, pyramid_cache_hits{0};
    __weak id<MTLTexture> last_curr_tex{nil}, last_scd_tex{nil};
    bool pyramid_cache_valid{false}, scd_tag_valid{false};

    struct ScdScratch {
        std::uint32_t histogram[9 * 256];
        float previous[9 * 256], next[9 * 256];
        std::uint32_t scores[3 * 9];
    };
    id<MTLBuffer> scd_scratch{nil}, scd_output{nil};
    bool scd_initialized{false}, reset_interpolator{true}, reset_game_interpolator{true}, dummy_depth_initialized{false};

    id<MTLFXFrameInterpolator> mfx_interpolator API_AVAILABLE(macos(26.0)) {nil};
    id<MTL4FXFrameInterpolator> mfx4_interpolator API_AVAILABLE(macos(26.0)) {nil};
    GameInterpolatorKey game_key{};
    id<MTLFXFrameInterpolator> mfx_game_interpolator API_AVAILABLE(macos(26.0)) {nil};
    id<MTL4FXFrameInterpolator> mfx4_game_interpolator API_AVAILABLE(macos(26.0)) {nil};

    static constexpr std::size_t kConstRingSize = 65536u;
    id<MTL4ArgumentTable> mtl4_arg_table API_AVAILABLE(macos(26.0)) {nil};
    id<MTLBuffer> mtl4_const_buf{nil};
    std::size_t mtl4_const_offset{0};
    id<MTLResidencySet> residency_set API_AVAILABLE(macos(26.0)) {nil};

    // Unified Metal 3 / Metal 4 compute + blit encoder helper (eliminates M3/M4 code duplication).
    struct FlowEnc {
        Impl* self{nullptr};
        id<MTLCommandBuffer> cb3{nil};
        id<MTLComputeCommandEncoder> enc3{nil};
        id<MTL4ComputeCommandEncoder> enc4 API_AVAILABLE(macos(26.0)) {nil};
        bool is_m4{false};
        bool failed{false};

        bool ensure_enc3() {
            if (is_m4) return !failed && enc4 != nil;
            if (!enc3) {
                enc3 = [cb3 computeCommandEncoder];
                if (!enc3) failed = true;
            }
            return enc3 != nil;
        }
        void end_enc3() {
            if (!is_m4 && enc3) { [enc3 endEncoding]; enc3 = nil; }
        }
        void barrier() {
            if (is_m4) {
                if (@available(macOS 26.0, *)) {
                    [enc4 barrierAfterEncoderStages:(MTLStageDispatch | MTLStageBlit)
                                beforeEncoderStages:(MTLStageDispatch | MTLStageBlit)
                                  visibilityOptions:MTL4VisibilityOptionDevice];
                }
            }
        }
        void fill_buffer(id<MTLBuffer> buf, std::size_t len) {
            if (failed) return;
            if (is_m4) {
                if (@available(macOS 26.0, *)) {
                    [enc4 fillBuffer:buf range:NSMakeRange(0, len) value:0];
                    barrier();
                }
            } else {
                end_enc3();
                id<MTLBlitCommandEncoder> blit = [cb3 blitCommandEncoder];
                if (!blit) { failed = true; return; }
                [blit fillBuffer:buf range:NSMakeRange(0, len) value:0];
                [blit endEncoding];
            }
        }
        bool copy_tex(id<MTLTexture> src, id<MTLTexture> dst) {
            if (failed) return false;
            if (is_m4) {
                if (@available(macOS 26.0, *)) {
                    if (!enc4) { failed = true; return false; }
                    [enc4 copyFromTexture:src toTexture:dst];
                    return true;
                }
                failed = true;
                return false;
            }
            end_enc3();
            id<MTLBlitCommandEncoder> blit = [cb3 blitCommandEncoder];
            if (!blit) { failed = true; return false; }
            [blit copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(src.width, src.height, 1) toTexture:dst
                 destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
            return true;
        }
        void set_pso(id<MTLComputePipelineState> pso) {
            if (failed) return;
            if (is_m4) { if (@available(macOS 26.0, *)) [enc4 setComputePipelineState:pso]; }
            else if (ensure_enc3()) { [enc3 setComputePipelineState:pso]; }
        }
        void set_tex(id<MTLTexture> t, NSUInteger idx) {
            if (failed) return;
            if (is_m4) { if (@available(macOS 26.0, *)) [self->mtl4_arg_table setTexture:t.gpuResourceID atIndex:idx]; }
            else if (enc3) { [enc3 setTexture:t atIndex:idx]; }
        }
        void set_buf(id<MTLBuffer> b, std::size_t off, NSUInteger idx) {
            if (failed) return;
            if (is_m4) { if (@available(macOS 26.0, *)) [self->mtl4_arg_table setAddress:(b.gpuAddress + off) atIndex:idx]; }
            else if (enc3) { [enc3 setBuffer:b offset:off atIndex:idx]; }
        }
        template <typename T>
        void set_bytes(const T& val, NSUInteger idx) {
            if (failed) return;
            if (is_m4) {
                if (@available(macOS 26.0, *)) [self->mtl4_arg_table setAddress:self->write_mtl4_const(val) atIndex:idx];
            } else if (enc3) {
                [enc3 setBytes:&val length:sizeof(T) atIndex:idx];
            }
        }
        void dispatch(MTLSize groups, MTLSize tpg) {
            if (failed) return;
            if (is_m4) {
                if (@available(macOS 26.0, *)) {
                    [enc4 setArgumentTable:self->mtl4_arg_table];
                    [enc4 dispatchThreadgroups:groups threadsPerThreadgroup:tpg];
                    barrier();
                }
            } else if (enc3) {
                [enc3 dispatchThreadgroups:groups threadsPerThreadgroup:tpg];
            }
        }
    };

    void refresh_residency_set() {
        if (@available(macOS 26.0, *)) {
            residency_set = nil;
            if (!kernels || !kernels->mfx4_supported) return;
            MTLResidencySetDescriptor* rsd = [[MTLResidencySetDescriptor alloc] init];
            rsd.initialCapacity = 32;
            id<MTLResidencySet> fresh = [kernels->device newResidencySetWithDescriptor:rsd error:nil];
            if (!fresh) return;
            auto add = [&](id<MTLAllocation> a) { if (a) [fresh addAllocation:a]; };
            for (std::uint32_t l = 0; l < num_levels; ++l) {
                add(luma_prev[l]); add(luma_curr[l]); add(of_ping[l]); add(of_pong[l]);
            }
            add(mv_coarse); add(mv_fullres); add(dummy_depth_coarse); add(mfx_intermediate);
            add(scd_scratch); add(scd_output); add(mtl4_const_buf);
            [fresh commit];
            residency_set = fresh;
        }
    }

    template <typename T>
    MTLGPUAddress write_mtl4_const(const T& val) {
        const std::size_t aligned = (sizeof(T) + 255u) & ~std::size_t{255u};
        if (mtl4_const_offset + aligned > kConstRingSize) mtl4_const_offset = 0u;
        std::memcpy(static_cast<std::uint8_t*>(mtl4_const_buf.contents) + mtl4_const_offset, &val, sizeof(T));
        const MTLGPUAddress addr = mtl4_const_buf.gpuAddress + mtl4_const_offset;
        mtl4_const_offset += aligned;
        return addr;
    }

    bool ensure_game_interpolator(const GameInterpolatorKey& key, bool need_mtl4) API_AVAILABLE(macos(26.0)) {
        const bool same = game_key.matches(key);
        if (same && (!need_mtl4 ? (mfx_game_interpolator != nil) : (mfx4_game_interpolator != nil))) return true;
        MTLFXFrameInterpolatorDescriptor* desc = [[MTLFXFrameInterpolatorDescriptor alloc] init];
        desc.colorTextureFormat = desc.outputTextureFormat = key.color_fmt;
        desc.depthTextureFormat = key.depth_fmt;
        desc.motionTextureFormat = key.motion_fmt;
        if (key.ui_fmt != MTLPixelFormatInvalid) desc.uiTextureFormat = key.ui_fmt;
        desc.inputWidth = key.in_w; desc.inputHeight = key.in_h;
        desc.outputWidth = key.out_w; desc.outputHeight = key.out_h;
        if (id<MTLFXFrameInterpolatableScaler> sc = key.scaler) desc.scaler = sc;
        if (!same) {
            mfx_game_interpolator = nil;
            mfx4_game_interpolator = nil;
            game_key = key;
            reset_game_interpolator = true;
        }
        if (need_mtl4) {
            if (!kernels->mfx4_supported || !kernels->mtl4_compiler) return false;
            mfx4_game_interpolator = [desc newFrameInterpolatorWithDevice:kernels->device compiler:kernels->mtl4_compiler];
            return mfx4_game_interpolator != nil;
        }
        mfx_game_interpolator = [desc newFrameInterpolatorWithDevice:kernels->device];
        return mfx_game_interpolator != nil;
    }

    void encode_dummy_depth(FlowEnc& e) {
        if (dummy_depth_initialized || !dummy_depth_coarse) return;
        e.set_pso(kernels->pso_fill_depth);
        e.set_tex(dummy_depth_coarse, 0);
        e.dispatch(MTLSizeMake((dummy_depth_coarse.width + 7u) / 8u, (dummy_depth_coarse.height + 7u) / 8u, 1u),
                   MTLSizeMake(8u, 8u, 1u));
        dummy_depth_initialized = true;
    }

    void encode_pyramid(FlowEnc& e, id<MTLTexture> color, const std::array<id<MTLTexture>, 5>& lvls,
                        bool level0_only = false) {
        const bool fuse_l1 = !level0_only && num_levels > 1u;
        const FfxPyramidParamsGpu pp{fuse_l1 ? 1u : 0u, 0u, 0u, 0u};
        e.set_pso(kernels->pso_prepare_luma);
        e.set_tex(color, 0);
        e.set_tex(lvls[0], 1);
        e.set_tex(fuse_l1 ? lvls[1] : lvls[0], 2);
        e.set_bytes(pp, 0);
        e.dispatch(MTLSizeMake((width + 15u) / 16u, (height + 15u) / 16u, 1u), MTLSizeMake(8u, 8u, 1u));
        if (level0_only) return;

        for (std::uint32_t l = 1u; l + 1u < num_levels;) {
            const bool fuse_pair = (l + 2u < num_levels);
            const FfxPyramidParamsGpu dp{fuse_pair ? 1u : 0u, 0u, 0u, 0u};
            e.set_pso(kernels->pso_downsample_2x);
            e.set_tex(lvls[l], 0);
            e.set_tex(lvls[l + 1u], 1);
            e.set_tex(fuse_pair ? lvls[l + 2u] : lvls[l + 1u], 2);
            e.set_bytes(dp, 0);
            id<MTLTexture> ref = fuse_pair ? lvls[l + 2u] : lvls[l + 1u];
            e.dispatch(MTLSizeMake((ref.width + 7u) / 8u, (ref.height + 7u) / 8u, 1u), MTLSizeMake(8u, 8u, 1u));
            l += fuse_pair ? 2u : 1u;
        }
    }

    void encode_scd(FlowEnc& e, id<MTLTexture> luma0, float threshold, bool reset) {
        e.fill_buffer(scd_scratch, sizeof(ScdScratch::histogram));
        const std::uint32_t gx = (width - 2u * (width / 3u) + 63u) / 64u;
        e.set_pso(kernels->pso_scd_hist);
        e.set_tex(luma0, 0);
        e.set_buf(scd_scratch, 0, 0);
        e.dispatch(MTLSizeMake(gx, 1u, 9u), MTLSizeMake(16u, 16u, 1u));

        const FfxScdParamsGpu sp{threshold, reset ? 1u : 0u, 0u, 0u};
        e.set_pso(kernels->pso_scd_div);
        e.set_buf(scd_scratch, 0, 0);
        e.set_buf(scd_scratch, offsetof(ScdScratch, previous), 1);
        e.set_buf(scd_scratch, offsetof(ScdScratch, next), 2);
        e.set_buf(scd_scratch, offsetof(ScdScratch, scores), 3);
        e.set_bytes(sp, 4);
        e.dispatch(MTLSizeMake(9u, 3u, 1u), MTLSizeMake(256u, 1u, 1u));

        e.set_pso(kernels->pso_scd_commit);
        e.set_buf(scd_scratch, offsetof(ScdScratch, previous), 0);
        e.set_buf(scd_scratch, offsetof(ScdScratch, next), 1);
        e.set_buf(scd_scratch, offsetof(ScdScratch, scores), 2);
        e.set_buf(scd_output, 0, 3);
        e.set_bytes(sp, 4);
        e.dispatch(MTLSizeMake(9u, 1u, 1u), MTLSizeMake(256u, 1u, 1u));
    }

    void encode_of_core(FlowEnc& e, id<MTLTexture> prev_color, id<MTLTexture> curr_color,
                        bool reset_history, const Options& opts,
                        std::uint64_t prev_tag, std::uint64_t curr_tag) {
        const bool do_reset = reset_history || !scd_initialized;
        if (!opts.enable_scd) e.fill_buffer(scd_output, scd_output.length);

        const bool repeated = (prev_color == curr_color);
        id<MTLTexture> cached_tex = last_curr_tex;
        const bool cache_hit = !repeated && !reset_history && pyramid_cache_valid &&
                               prev_tag != 0u && prev_tag == last_curr_tag &&
                               cached_tex != nil && cached_tex == prev_color;
        if (cache_hit) { std::swap(luma_prev, luma_curr); ++pyramid_cache_hits; }
        const auto& previous = repeated ? luma_curr : luma_prev;
        if (!cache_hit) encode_pyramid(e, prev_color, previous);
        if (do_reset && opts.enable_scd) encode_scd(e, previous[0], opts.scd_threshold, true);
        if (!repeated) encode_pyramid(e, curr_color, luma_curr);
        if (opts.enable_scd) encode_scd(e, luma_curr[0], opts.scd_threshold, false);
        scd_initialized = opts.enable_scd;
        pyramid_cache_valid = (curr_tag != 0u);
        scd_tag_valid = opts.enable_scd && (curr_tag != 0u);
        last_curr_tag = last_scd_tag = curr_tag;
        last_curr_tex = last_scd_tex = curr_color;

        id<MTLComputePipelineState> compute_pso = opts.use_zsad ? kernels->pso_compute_v5_zsad : kernels->pso_compute_v5;
        const std::uint32_t use_gpu_scd = opts.enable_scd ? 1u : 0u;
        for (int lvl = static_cast<int>(num_levels) - 1; lvl >= 0; --lvl) {
            const auto u = static_cast<std::size_t>(lvl);
            const FfxOpticalFlowParamsGpu params{static_cast<std::uint32_t>(lvl), num_levels, 0u, use_gpu_scd};
            const NSUInteger ofw = of_ping[u].width, ofh = of_ping[u].height;

            e.set_pso(compute_pso);
            e.set_tex(luma_curr[u], 0); e.set_tex(previous[u], 1);
            e.set_tex(of_pong[u], 2);   e.set_tex(of_ping[u], 3);
            e.set_bytes(params, 0);     e.set_buf(scd_output, 0, 1);
            e.dispatch(MTLSizeMake(ofw, ofh, 1u), MTLSizeMake(32u, 1u, 1u));

            e.set_pso(kernels->pso_filter_v5);
            e.set_tex(of_ping[u], 0); e.set_tex(of_pong[u], 1);
            e.dispatch(MTLSizeMake((ofw + 7u) / 8u, (ofh + 7u) / 8u, 1u), MTLSizeMake(8u, 8u, 1u));

            if (lvl > 0) {
                const NSUInteger fw = of_pong[u - 1u].width, fh = of_pong[u - 1u].height;
                e.set_pso(kernels->pso_scale_v5);
                e.set_tex(luma_curr[u], 0); e.set_tex(previous[u], 1);
                e.set_tex(of_pong[u], 2);   e.set_tex(of_pong[u - 1u], 3);
                e.set_bytes(params, 0);     e.set_buf(scd_output, 0, 1);
                e.dispatch(MTLSizeMake((fw + 3u) / 4u, (fh + 3u) / 4u, 1u), MTLSizeMake(4u, 4u, 4u));
            }
        }

        e.set_pso(kernels->pso_export_rg16f);
        e.set_tex(of_pong[0], 0); e.set_tex(mv_coarse, 1);
        e.dispatch(MTLSizeMake((mv_coarse.width + 7u) / 8u, (mv_coarse.height + 7u) / 8u, 1u), MTLSizeMake(8u, 8u, 1u));
    }

    void encode_hud_stab(FlowEnc& e, id<MTLTexture> prev_c, id<MTLTexture> curr_c,
                         id<MTLTexture> interp_c, id<MTLTexture> out_c, const Options& opts) {
        const HudStabilityParamsGpu hp{opts.hud_thin_delta_max, opts.hud_thin_edge_min,
            opts.hud_contrast_floor, opts.hud_ratio_low, opts.hud_ratio_high, opts.hud_abs_delta_max, 0u, 0u};
        e.set_pso(kernels->pso_hud_blend);
        e.set_tex(prev_c, 0); e.set_tex(curr_c, 1); e.set_tex(interp_c, 2); e.set_tex(out_c, 3);
        e.set_bytes(hp, 0);
        e.dispatch(MTLSizeMake((out_c.width + 15u) / 16u, (out_c.height + 15u) / 16u, 1u), MTLSizeMake(16u, 16u, 1u));
    }

    Result<void> validate_common(id<MTLDevice> cb_dev, id<MTLTexture> prev, id<MTLTexture> curr,
                                 id<MTLTexture> out, float dt, const Options& opts,
                                 const GameMotionInputs* supplied) const {
        if (!prev || !curr || !out) return fail(ErrorCode::invalid_argument, "Invalid interpolation argument");
        if (!valid_pair(cb_dev, kernels->device, prev, curr) ||
            !matches_texture(out, curr, curr.pixelFormat) || out == prev || out == curr ||
            (!supplied && opts.enable_scd && !std::isfinite(opts.scd_threshold)) ||
            (opts.enable_hud_stability &&
             (!(out.usage & MTLTextureUsageShaderWrite) ||
              !std::isfinite(opts.hud_contrast_floor) || opts.hud_contrast_floor <= 0.0f ||
              !std::isfinite(opts.hud_ratio_low) || !std::isfinite(opts.hud_ratio_high) ||
              opts.hud_ratio_low >= opts.hud_ratio_high)) ||
            !std::isfinite(dt) || dt <= 0.0f) {
            return fail(ErrorCode::invalid_argument, "Invalid interpolation textures or frame interval");
        }
        if (supplied) {
            const bool mv_ok = supplied->motion_texture && is_valid_motion_format(supplied->motion_texture.pixelFormat) &&
                               valid_2d_texture(supplied->motion_texture, kernels->device, supplied->motion_texture.pixelFormat) &&
                               readable(supplied->motion_texture) && supplied->motion_texture != out;
            const bool dp_ok = supplied->depth_texture && is_valid_depth_format(supplied->depth_texture.pixelFormat) &&
                               valid_2d_texture(supplied->depth_texture, kernels->device, supplied->depth_texture.pixelFormat) &&
                               readable(supplied->depth_texture) && supplied->depth_texture != out &&
                               supplied->depth_texture.width == supplied->motion_texture.width &&
                               supplied->depth_texture.height == supplied->motion_texture.height;
            const bool ui_ok = !supplied->ui_texture ||
                               (matches_texture(supplied->ui_texture, curr, supplied->ui_texture.pixelFormat) &&
                                readable(supplied->ui_texture) && supplied->ui_texture != out);
            if (!mv_ok || !dp_ok || !ui_ok ||
                !std::isfinite(supplied->motion_vector_scale_x) || !std::isfinite(supplied->motion_vector_scale_y) ||
                !std::isfinite(supplied->jitter_offset_x) || !std::isfinite(supplied->jitter_offset_y) ||
                !std::isfinite(supplied->near_plane) || !std::isfinite(supplied->far_plane) ||
                !std::isfinite(supplied->field_of_view)) {
                return fail(ErrorCode::invalid_argument, "Expected matching game motion, depth and finite camera parameters");
            }
        }
        return {};
    }

    // Fast path for identical endpoints (`prev == curr`): avoids running the
    // 5-level pyramid, 5-level optical flow search, and MetalFX interpolation.
    bool encode_repeated_fast_path(FlowEnc& e, id<MTLTexture> curr_color, id<MTLTexture> out_color,
                                   bool reset_history, const Options& opts,
                                   std::uint64_t prev_tag, std::uint64_t curr_tag) {
        const bool do_reset = reset_history || !scd_initialized;
        id<MTLTexture> cached_scd = last_scd_tex;
        const bool same_cached = !do_reset && scd_tag_valid && prev_tag != 0u &&
                                 prev_tag == last_scd_tag && cached_scd != nil && cached_scd == curr_color;
        if (!opts.enable_scd || same_cached) {
            e.fill_buffer(scd_output, scd_output.length);
            if (!opts.enable_scd) { scd_initialized = false; scd_tag_valid = false; last_scd_tex = nil; }
            else { scd_tag_valid = (curr_tag != 0u); last_scd_tag = curr_tag; last_scd_tex = curr_color; }
        } else {
            encode_pyramid(e, curr_color, luma_curr, /*level0_only=*/true);
            encode_scd(e, luma_curr[0], opts.scd_threshold, do_reset);
            if (do_reset) e.fill_buffer(scd_output, scd_output.length);
            scd_initialized = true;
            scd_tag_valid = (curr_tag != 0u);
            last_scd_tag = curr_tag;
            last_scd_tex = curr_color;
        }
        pyramid_cache_valid = false;
        last_curr_tag = curr_tag;
        last_curr_tex = curr_color;
        reset_interpolator = true;
        return !e.failed && e.copy_tex(curr_color, out_color);
    }
};

FfxOpticalFlowPipeline::FfxOpticalFlowPipeline(std::unique_ptr<Impl> impl) : impl_(std::move(impl)) {}
FfxOpticalFlowPipeline::~FfxOpticalFlowPipeline() = default;

Result<std::unique_ptr<FfxOpticalFlowPipeline>> FfxOpticalFlowPipeline::create(id<MTLDevice> device) {
    auto k = compile(device);
    return k ? create_stream(std::move(*k)) : std::unexpected(k.error());
}

Result<std::shared_ptr<const FfxKernels>> FfxOpticalFlowPipeline::compile(id<MTLDevice> device) {
    if (!device) return std::unexpected(Error{ErrorCode::invalid_argument, "MTLDevice is null"});
    auto k = std::make_shared<FfxKernels>();
    k->device = device;
    NSError* err = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:[NSString stringWithUTF8String:kFfxOpticalFlowMetalShaderSource]
                                              options:nil error:&err];
    if (!lib) return std::unexpected(Error{ErrorCode::backend_failure, "Failed to compile ffx_optical_flow.metal: " + ns_error_msg(err, "unknown")});

    auto make_pso = [&](const char* name, id<MTLComputePipelineState> __strong& out) -> Result<void> {
        id<MTLFunction> fn = [lib newFunctionWithName:[NSString stringWithUTF8String:name]];
        if (!fn) return fail(ErrorCode::backend_failure, std::string("Missing Metal kernel: ") + name);
        NSError* pe = nil;
        out = [device newComputePipelineStateWithFunction:fn error:&pe];
        return out ? Result<void>{} : fail(ErrorCode::backend_failure, std::string("Failed PSO ") + name + ": " + ns_error_msg(pe, "unknown"));
    };
    const std::pair<const char*, id<MTLComputePipelineState> __strong*> specs[] = {
        {"ffx_of_prepare_luma", &k->pso_prepare_luma}, {"ffx_of_downsample_luma_2x", &k->pso_downsample_2x},
        {"ffx_of_scd_histogram", &k->pso_scd_hist}, {"ffx_of_scd_divergence", &k->pso_scd_div},
        {"ffx_of_scd_commit", &k->pso_scd_commit}, {"ffx_of_fill_depth", &k->pso_fill_depth},
        {"ffx_of_compute_v5", &k->pso_compute_v5}, {"ffx_of_compute_v5_zsad", &k->pso_compute_v5_zsad},
        {"ffx_of_filter_v5", &k->pso_filter_v5}, {"ffx_of_scale_v5", &k->pso_scale_v5},
        {"ffx_of_export_rg16f", &k->pso_export_rg16f}, {"ffx_of_upsample_mv_bilinear", &k->pso_upsample_mv},
        {"fg_hud_stability_blend", &k->pso_hud_blend},
    };
    for (const auto& [name, dst] : specs) if (auto r = make_pso(name, *dst); !r) return std::unexpected(r.error());
    if (k->pso_compute_v5.threadExecutionWidth != 32u || k->pso_compute_v5_zsad.threadExecutionWidth != 32u) {
        return std::unexpected(Error{ErrorCode::backend_failure, "FFX block search requires 32-lane SIMD groups"});
    }
    if (@available(macOS 26.0, *)) {
        k->mfx_supported = [MTLFXFrameInterpolatorDescriptor supportsDevice:device];
        k->mfx4_supported = [MTLFXFrameInterpolatorDescriptor supportsMetal4FX:device];
        if (k->mfx4_supported) {
            k->mtl4_compiler = [device newCompilerWithDescriptor:[[MTL4CompilerDescriptor alloc] init] error:nil];
            if (!k->mtl4_compiler) k->mfx4_supported = false;
        }
    }
    return k;
}

Result<std::unique_ptr<FfxOpticalFlowPipeline>> FfxOpticalFlowPipeline::create_stream(std::shared_ptr<const FfxKernels> kernels) {
    if (!kernels) return std::unexpected(Error{ErrorCode::invalid_argument, "Missing optical flow kernels"});
    id<MTLDevice> dev = kernels->device;
    auto impl = std::make_unique<Impl>();
    impl->kernels = std::move(kernels);
    impl->scd_scratch = [dev newBufferWithLength:sizeof(Impl::ScdScratch) options:MTLResourceStorageModePrivate];
    impl->scd_output = [dev newBufferWithLength:4u * sizeof(std::uint32_t) options:MTLResourceStorageModeShared];
    if (!impl->scd_scratch || !impl->scd_output) {
        return std::unexpected(Error{ErrorCode::allocation_failure, "Failed to allocate SCD buffers"});
    }
    if (@available(macOS 26.0, *)) {
        if (impl->kernels->mfx4_supported) {
            MTL4ArgumentTableDescriptor* atd = [[MTL4ArgumentTableDescriptor alloc] init];
            atd.maxBufferBindCount = 8; atd.maxTextureBindCount = 8; atd.maxSamplerStateBindCount = 2;
            impl->mtl4_arg_table = [dev newArgumentTableWithDescriptor:atd error:nil];
            impl->mtl4_const_buf = [dev newBufferWithLength:Impl::kConstRingSize options:MTLResourceStorageModeShared];
            MTLResidencySetDescriptor* rsd = [[MTLResidencySetDescriptor alloc] init];
            rsd.initialCapacity = 32;
            impl->residency_set = [dev newResidencySetWithDescriptor:rsd error:nil];
        }
    }
    return std::unique_ptr<FfxOpticalFlowPipeline>(new FfxOpticalFlowPipeline(std::move(impl)));
}

Result<void> FfxOpticalFlowPipeline::ensure_resources(std::uint32_t width, std::uint32_t height, MTLPixelFormat color_format) {
    if (width < 64u || height < 64u || width > 16384u || height > 16384u) {
        return fail(ErrorCode::invalid_argument, "Optical flow dimensions must be between 64 and 16384");
    }
    if (color_format == MTLPixelFormatInvalid) return fail(ErrorCode::invalid_argument, "Missing optical flow input format");
    if (impl_->width == width && impl_->height == height && impl_->color_format == color_format) return {};

    impl_->width = 0;
    impl_->luma_prev = {}; impl_->luma_curr = {}; impl_->of_ping = {}; impl_->of_pong = {};
    impl_->pyramid_cache_valid = impl_->scd_tag_valid = false;
    impl_->last_curr_tag = impl_->last_scd_tag = 0;
    impl_->last_curr_tex = impl_->last_scd_tex = nil;
    impl_->num_levels = compute_num_levels(width, height);

    const MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    std::uint32_t lw = width, lh = height;
    for (std::uint32_t l = 0; l < impl_->num_levels; ++l) {
        const std::uint32_t ofw = std::max<std::uint32_t>((lw + 7u) / 8u, 1u);
        const std::uint32_t ofh = std::max<std::uint32_t>((lh + 7u) / 8u, 1u);
        impl_->luma_prev[l] = make_private_tex(impl_->kernels->device, MTLPixelFormatR8Uint, lw, lh, rw);
        impl_->luma_curr[l] = make_private_tex(impl_->kernels->device, MTLPixelFormatR8Uint, lw, lh, rw);
        impl_->of_ping[l]   = make_private_tex(impl_->kernels->device, MTLPixelFormatRG16Sint, ofw, ofh, rw);
        impl_->of_pong[l]   = make_private_tex(impl_->kernels->device, MTLPixelFormatRG16Sint, ofw, ofh, rw);
        if (!impl_->luma_prev[l] || !impl_->luma_curr[l] || !impl_->of_ping[l] || !impl_->of_pong[l]) {
            return fail(ErrorCode::allocation_failure, "Failed to allocate optical flow pyramid textures");
        }
        lw = (lw + 1u) / 2u; lh = (lh + 1u) / 2u;
    }

    const std::uint32_t mv_w = std::max<std::uint32_t>((width + 7u) / 8u, 1u);
    const std::uint32_t mv_h = std::max<std::uint32_t>((height + 7u) / 8u, 1u);
    impl_->mv_coarse = make_private_tex(impl_->kernels->device, MTLPixelFormatRG16Float, mv_w, mv_h, rw);
    impl_->mv_fullres = nil;
    if (!impl_->mv_coarse) return fail(ErrorCode::allocation_failure, "Failed to allocate coarse motion vector texture");

    if (impl_->kernels->mfx_supported) {
        if (@available(macOS 26.0, *)) {
            MTLFXFrameInterpolatorDescriptor* desc = [[MTLFXFrameInterpolatorDescriptor alloc] init];
            desc.colorTextureFormat = desc.outputTextureFormat = color_format;
            desc.depthTextureFormat = MTLPixelFormatR32Float;
            desc.motionTextureFormat = MTLPixelFormatRG16Float;
            desc.inputWidth = mv_w; desc.inputHeight = mv_h;
            desc.outputWidth = width; desc.outputHeight = height;

            impl_->mfx_interpolator = [desc newFrameInterpolatorWithDevice:impl_->kernels->device];
            impl_->mfx4_interpolator = (impl_->kernels->mfx4_supported && impl_->kernels->mtl4_compiler)
                ? [desc newFrameInterpolatorWithDevice:impl_->kernels->device compiler:impl_->kernels->mtl4_compiler] : nil;
            id<MTLFXFrameInterpolatorBase> active_fi = impl_->mfx_interpolator
                ? static_cast<id<MTLFXFrameInterpolatorBase>>(impl_->mfx_interpolator)
                : static_cast<id<MTLFXFrameInterpolatorBase>>(impl_->mfx4_interpolator);
            if (active_fi) {
                impl_->dummy_depth_coarse = make_private_tex(
                    impl_->kernels->device, MTLPixelFormatR32Float, mv_w, mv_h,
                    active_fi.depthTextureUsage | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
                impl_->dummy_depth_initialized = false;
                impl_->mfx_intermediate = make_private_tex(
                    impl_->kernels->device, color_format, width, height,
                    active_fi.outputTextureUsage | MTLTextureUsageShaderRead);
                if (!impl_->dummy_depth_coarse || !impl_->mfx_intermediate) {
                    return fail(ErrorCode::allocation_failure, "Failed to allocate MetalFX auxiliary textures");
                }
            }
        }
    }
    impl_->width = width; impl_->height = height; impl_->color_format = color_format;
    impl_->scd_initialized = false;
    impl_->reset_interpolator = impl_->reset_game_interpolator = true;
    impl_->refresh_residency_set();
    return {};
}

Result<void> FfxOpticalFlowPipeline::encode_optical_flow(
    id<MTLCommandBuffer> cb, id<MTLTexture> prev_color, id<MTLTexture> curr_color,
    id<MTLTexture> out_mv_fullres, bool reset_history, const Options& opts,
    std::uint64_t prev_tag, std::uint64_t curr_tag) {
    if (!cb || !prev_color || !curr_color ||
        !valid_pair(cb.device, impl_->kernels->device, prev_color, curr_color) ||
        (opts.enable_scd && !std::isfinite(opts.scd_threshold))) {
        return fail(ErrorCode::invalid_argument, "Optical flow requires matching readable input textures on this device");
    }
    const auto w = static_cast<std::uint32_t>(curr_color.width), h = static_cast<std::uint32_t>(curr_color.height);
    if (out_mv_fullres && !matches_texture(out_mv_fullres, curr_color, MTLPixelFormatRG16Float)) {
        return fail(ErrorCode::invalid_argument, "Expected a matching RG16Float motion texture");
    }
    if (auto r = ensure_resources(w, h, curr_color.pixelFormat); !r) return r;

    id<MTLTexture> dst_mv = out_mv_fullres;
    if (!dst_mv) {
        if (!impl_->mv_fullres || impl_->mv_fullres.width != w || impl_->mv_fullres.height != h) {
            impl_->mv_fullres = make_private_tex(impl_->kernels->device, MTLPixelFormatRG16Float, w, h,
                                                 MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
            if (!impl_->mv_fullres) return fail(ErrorCode::allocation_failure, "Failed to allocate fullres motion texture");
            impl_->refresh_residency_set();
        }
        dst_mv = impl_->mv_fullres;
    }
    if ((dst_mv.usage & MTLTextureUsageShaderWrite) == 0) {
        return fail(ErrorCode::invalid_argument, "Output motion texture must allow ShaderWrite");
    }

    Impl::FlowEnc e{impl_.get(), cb, nil, nil, false};
    impl_->encode_of_core(e, prev_color, curr_color, reset_history, opts, prev_tag, curr_tag);
    e.set_pso(impl_->kernels->pso_upsample_mv);
    e.set_tex(impl_->mv_coarse, 0);
    e.set_tex(dst_mv, 1);
    e.dispatch(MTLSizeMake((dst_mv.width + 7u) / 8u, (dst_mv.height + 7u) / 8u, 1u), MTLSizeMake(8u, 8u, 1u));
    e.end_enc3();
    return e.failed ? fail(ErrorCode::backend_failure, "Failed to encode optical flow pass") : Result<void>{};
}

Result<void> FfxOpticalFlowPipeline::encode_hud_stability(
    id<MTLCommandBuffer> cb, id<MTLTexture> prev_c, id<MTLTexture> curr_c,
    id<MTLTexture> interp_c, id<MTLTexture> out_c, const Options& opts) {
    if (!cb || !prev_c || !curr_c || !interp_c || !out_c ||
        !valid_pair(cb.device, impl_->kernels->device, prev_c, curr_c) ||
        !matches_texture(interp_c, curr_c, curr_c.pixelFormat) || !readable(interp_c) ||
        !matches_texture(out_c, curr_c, curr_c.pixelFormat) ||
        out_c == prev_c || out_c == curr_c || out_c == interp_c || !(out_c.usage & MTLTextureUsageShaderWrite)) {
        return fail(ErrorCode::invalid_argument, "HUD stability requires matching inputs and a distinct writable output");
    }
    Impl::FlowEnc e{impl_.get(), cb, nil, nil, false};
    impl_->encode_hud_stab(e, prev_c, curr_c, interp_c, out_c, opts);
    e.end_enc3();
    return e.failed ? fail(ErrorCode::backend_failure, "Failed to encode HUD stability pass") : Result<void>{};
}

Result<void> FfxOpticalFlowPipeline::encode_interpolate(
    id<MTLCommandBuffer> cb, id<MTLTexture> prev, id<MTLTexture> curr, id<MTLTexture> out,
    float dt, bool reset, const Options& opts, std::uint64_t prev_tag, std::uint64_t curr_tag) {
    return interpolate(cb, prev, curr, out, dt, reset, opts, nullptr, prev_tag, curr_tag);
}

Result<void> FfxOpticalFlowPipeline::encode_interpolate_with_game_motion(
    id<MTLCommandBuffer> cb, id<MTLTexture> prev, id<MTLTexture> curr, const GameMotionInputs& gm,
    id<MTLTexture> out, float dt, bool reset, const Options& opts) {
    return interpolate(cb, prev, curr, out, dt, reset, opts, &gm, 0, 0);
}

Result<void> FfxOpticalFlowPipeline::interpolate(
    id<MTLCommandBuffer> cb, id<MTLTexture> prev_color, id<MTLTexture> curr_color,
    id<MTLTexture> out_color, float delta_time, bool reset_history, const Options& opts,
    const GameMotionInputs* supplied, std::uint64_t prev_tag, std::uint64_t curr_tag) {
    if (!cb) return fail(ErrorCode::invalid_argument, "Invalid command buffer");
    if (auto v = impl_->validate_common(cb.device, prev_color, curr_color, out_color, delta_time, opts, supplied); !v) return v;
    const auto w = static_cast<std::uint32_t>(curr_color.width), h = static_cast<std::uint32_t>(curr_color.height);
    if (auto r = ensure_resources(w, h, curr_color.pixelFormat); !r) return r;
    if (!impl_->kernels->mfx_supported) return fail(ErrorCode::backend_failure, "MTLFXFrameInterpolator unsupported");

    if (@available(macOS 26.0, *)) {
        id<MTLFXFrameInterpolator> fi = nil;
        id<MTLTexture> motion_tex = nil, depth_tex = nil;
        float mv_sx = 1.0f, mv_sy = 1.0f;
        bool do_reset = reset_history;
        Impl::FlowEnc e{impl_.get(), cb, nil, nil, false};

        if (supplied) {
            impl_->scd_initialized = false; impl_->pyramid_cache_valid = impl_->scd_tag_valid = false;
            impl_->last_curr_tex = impl_->last_scd_tex = nil;
            GameInterpolatorKey key{static_cast<std::uint32_t>(supplied->motion_texture.width),
                static_cast<std::uint32_t>(supplied->motion_texture.height), w, h, curr_color.pixelFormat,
                supplied->depth_texture.pixelFormat, supplied->motion_texture.pixelFormat,
                supplied->ui_texture ? supplied->ui_texture.pixelFormat : MTLPixelFormatInvalid,
                supplied->scaler, supplied->scaler != nil};
            if (!impl_->ensure_game_interpolator(key, false)) return fail(ErrorCode::backend_failure, "MTLFX game-motion init failed");
            fi = impl_->mfx_game_interpolator;
            motion_tex = supplied->motion_texture; depth_tex = supplied->depth_texture;
            mv_sx = supplied->motion_vector_scale_x; mv_sy = supplied->motion_vector_scale_y;
            do_reset = reset_history || impl_->reset_game_interpolator;
        } else {
            if (!impl_->mfx_interpolator) { impl_->width = 0; return fail(ErrorCode::backend_failure, "MTLFX init failed"); }
            if (prev_color == curr_color && opts.content_rect.width == 0u && opts.content_rect.height == 0u) {
                return impl_->encode_repeated_fast_path(e, curr_color, out_color, reset_history, opts, prev_tag, curr_tag)
                    ? Result<void>{} : fail(ErrorCode::backend_failure, "Cannot copy repeated frame");
            }
            if (reset_history) impl_->dummy_depth_initialized = false;
            impl_->encode_dummy_depth(e);
            impl_->encode_of_core(e, prev_color, curr_color, reset_history, opts, prev_tag, curr_tag);
            e.end_enc3();
            if (e.failed) return fail(ErrorCode::backend_failure, "Failed to encode Metal 3 optical flow pass");
            fi = impl_->mfx_interpolator;
            motion_tex = impl_->mv_coarse; depth_tex = impl_->dummy_depth_coarse;
            mv_sx = static_cast<float>(impl_->mv_coarse.width) / static_cast<float>(w);
            mv_sy = static_cast<float>(impl_->mv_coarse.height) / static_cast<float>(h);
            do_reset = reset_history || impl_->reset_interpolator;
        }

        const bool direct_out = !opts.enable_hud_stability && ((out_color.usage & fi.outputTextureUsage) == fi.outputTextureUsage);
        apply_common_mfx_properties(fi, prev_color, curr_color, depth_tex, motion_tex,
                                    direct_out ? out_color : impl_->mfx_intermediate,
                                    delta_time, mv_sx, mv_sy, supplied, opts, do_reset, w, h);
        [fi encodeToCommandBuffer:cb];
        (supplied ? impl_->reset_game_interpolator : impl_->reset_interpolator) = false;
        if (opts.enable_hud_stability) return encode_hud_stability(cb, prev_color, curr_color, impl_->mfx_intermediate, out_color, opts);
        if (!direct_out && !e.copy_tex(impl_->mfx_intermediate, out_color)) {
            return fail(ErrorCode::backend_failure, "Failed to copy MetalFX output texture");
        }
        return {};
    }
    return fail(ErrorCode::backend_failure, "MTLFXFrameInterpolator requires macOS 26.0+");
}

Result<void> FfxOpticalFlowPipeline::encode_interpolate_mtl4(
    id<MTL4CommandBuffer> cb, id<MTLTexture> prev, id<MTLTexture> curr, id<MTLTexture> out,
    float dt, bool reset, const Options& opts, std::uint64_t prev_tag, std::uint64_t curr_tag) {
    return interpolate_mtl4(cb, prev, curr, out, dt, reset, opts, nullptr, prev_tag, curr_tag);
}

Result<void> FfxOpticalFlowPipeline::encode_interpolate_with_game_motion_mtl4(
    id<MTL4CommandBuffer> cb, id<MTLTexture> prev, id<MTLTexture> curr, const GameMotionInputs& gm,
    id<MTLTexture> out, float dt, bool reset, const Options& opts) {
    return interpolate_mtl4(cb, prev, curr, out, dt, reset, opts, &gm, 0, 0);
}

Result<void> FfxOpticalFlowPipeline::interpolate_mtl4(
    id<MTL4CommandBuffer> cb, id<MTLTexture> prev_color, id<MTLTexture> curr_color,
    id<MTLTexture> out_color, float delta_time, bool reset_history, const Options& opts,
    const GameMotionInputs* supplied, std::uint64_t prev_tag, std::uint64_t curr_tag) {
    if (@available(macOS 26.0, *)) {
        if (!cb) return fail(ErrorCode::invalid_argument, "Invalid Metal 4 command buffer");
        if (auto v = impl_->validate_common(cb.device, prev_color, curr_color, out_color, delta_time, opts, supplied); !v) return v;
        if (!impl_->kernels->mfx4_supported || !impl_->mtl4_arg_table || !impl_->mtl4_const_buf) {
            return fail(ErrorCode::backend_failure, "Metal 4 MetalFX interpolation is not supported on this device");
        }
        const auto w = static_cast<std::uint32_t>(curr_color.width), h = static_cast<std::uint32_t>(curr_color.height);
        if (auto r = ensure_resources(w, h, curr_color.pixelFormat); !r) return r;
        if (!impl_->residency_set) return fail(ErrorCode::allocation_failure, "Failed to allocate Metal 4 optical flow residency set");
        [cb useResidencySet:impl_->residency_set];

        id<MTL4FXFrameInterpolator> fi4 = nil;
        id<MTLTexture> motion_tex = nil, depth_tex = nil;
        float mv_sx = 1.0f, mv_sy = 1.0f;
        bool do_reset = reset_history;

        if (supplied) {
            impl_->scd_initialized = false; impl_->pyramid_cache_valid = impl_->scd_tag_valid = false;
            impl_->last_curr_tex = impl_->last_scd_tex = nil;
            GameInterpolatorKey key{static_cast<std::uint32_t>(supplied->motion_texture.width),
                static_cast<std::uint32_t>(supplied->motion_texture.height), w, h, curr_color.pixelFormat,
                supplied->depth_texture.pixelFormat, supplied->motion_texture.pixelFormat,
                supplied->ui_texture ? supplied->ui_texture.pixelFormat : MTLPixelFormatInvalid,
                supplied->scaler, supplied->scaler != nil};
            if (!impl_->ensure_game_interpolator(key, true)) return fail(ErrorCode::backend_failure, "MTL4FX game-motion init failed");
            // Prevent WAR hazards on pooled output/intermediate textures when chaining consecutive Tier 1 frames.
            id<MTL4ComputeCommandEncoder> pre = [cb computeCommandEncoder];
            if (!pre) return fail(ErrorCode::backend_failure, "Failed to create Metal 4 barrier encoder");
            [pre barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
            [pre endEncoding];
            fi4 = impl_->mfx4_game_interpolator;
            motion_tex = supplied->motion_texture; depth_tex = supplied->depth_texture;
            mv_sx = supplied->motion_vector_scale_x; mv_sy = supplied->motion_vector_scale_y;
            do_reset = reset_history || impl_->reset_game_interpolator;
        } else {
            if (!impl_->mfx4_interpolator) { impl_->width = 0; return fail(ErrorCode::backend_failure, "MTL4FX init failed"); }
            id<MTL4ComputeCommandEncoder> enc = [cb computeCommandEncoder];
            if (!enc) return fail(ErrorCode::backend_failure, "Failed to create MTL4ComputeCommandEncoder");
            [enc barrierAfterQueueStages:MTLStageAll
                            beforeStages:(MTLStageDispatch | MTLStageBlit)
                       visibilityOptions:MTL4VisibilityOptionDevice];
            Impl::FlowEnc e{impl_.get(), nil, nil, enc, true};
            if (prev_color == curr_color && opts.content_rect.width == 0u && opts.content_rect.height == 0u) {
                const bool copied = impl_->encode_repeated_fast_path(e, curr_color, out_color, reset_history, opts, prev_tag, curr_tag);
                [enc barrierAfterStages:(MTLStageDispatch | MTLStageBlit)
                      beforeQueueStages:MTLStageAll
                      visibilityOptions:MTL4VisibilityOptionDevice];
                [enc endEncoding];
                return copied ? Result<void>{} : fail(ErrorCode::backend_failure, "Cannot copy repeated frame on Metal 4");
            }
            if (reset_history) impl_->dummy_depth_initialized = false;
            impl_->encode_dummy_depth(e);
            impl_->encode_of_core(e, prev_color, curr_color, reset_history, opts, prev_tag, curr_tag);
            [enc barrierAfterStages:(MTLStageDispatch | MTLStageBlit)
                  beforeQueueStages:MTLStageAll
                  visibilityOptions:MTL4VisibilityOptionDevice];
            [enc endEncoding];
            if (e.failed) return fail(ErrorCode::backend_failure, "Failed to encode Metal 4 optical flow pass");
            fi4 = impl_->mfx4_interpolator;
            motion_tex = impl_->mv_coarse; depth_tex = impl_->dummy_depth_coarse;
            mv_sx = static_cast<float>(impl_->mv_coarse.width) / static_cast<float>(w);
            mv_sy = static_cast<float>(impl_->mv_coarse.height) / static_cast<float>(h);
            do_reset = reset_history || impl_->reset_interpolator;
        }

        const bool direct_out = !opts.enable_hud_stability && ((out_color.usage & fi4.outputTextureUsage) == fi4.outputTextureUsage);
        apply_common_mfx_properties(fi4, prev_color, curr_color, depth_tex, motion_tex,
                                    direct_out ? out_color : impl_->mfx_intermediate,
                                    delta_time, mv_sx, mv_sy, supplied, opts, do_reset, w, h);
        [fi4 encodeToCommandBuffer:cb];
        (supplied ? impl_->reset_game_interpolator : impl_->reset_interpolator) = false;

        if (opts.enable_hud_stability || !direct_out) {
            id<MTL4ComputeCommandEncoder> post = [cb computeCommandEncoder];
            if (!post) return fail(ErrorCode::backend_failure, "Failed to create MTL4 post encoder");
            [post barrierAfterQueueStages:MTLStageAll
                             beforeStages:(MTLStageDispatch | MTLStageBlit)
                        visibilityOptions:MTL4VisibilityOptionDevice];
            Impl::FlowEnc pe{impl_.get(), nil, nil, post, true};
            bool ok = true;
            if (opts.enable_hud_stability) impl_->encode_hud_stab(pe, prev_color, curr_color, impl_->mfx_intermediate, out_color, opts);
            else ok = pe.copy_tex(impl_->mfx_intermediate, out_color);
            [post endEncoding];
            if (!ok || pe.failed) return fail(ErrorCode::backend_failure, "Failed to encode Metal 4 postpass");
        }
        return {};
    }
    return fail(ErrorCode::backend_failure, "MTL4FXFrameInterpolator requires macOS 26.0+");
}

bool FfxOpticalFlowPipeline::supports_metalfx_interpolator() const noexcept {
    if (@available(macOS 26.0, *)) return impl_->kernels->mfx_supported && (impl_->mfx_interpolator != nil || impl_->width == 0u);
    return false;
}
bool FfxOpticalFlowPipeline::supports_metal4_fx() const noexcept {
    if (@available(macOS 26.0, *)) {
        return impl_->kernels->mfx4_supported && impl_->mtl4_arg_table != nil &&
               impl_->mtl4_const_buf != nil && (impl_->mfx4_interpolator != nil || impl_->width == 0u);
    }
    return false;
}
id<MTLBuffer> FfxOpticalFlowPipeline::scd_output_buffer() const noexcept { return impl_->scd_output; }
id<MTLTexture> FfxOpticalFlowPipeline::coarse_motion_texture() const noexcept { return impl_->width ? impl_->mv_coarse : nil; }
id<MTLTexture> FfxOpticalFlowPipeline::fullres_motion_texture() const noexcept { return impl_->width ? (impl_->mv_fullres ? impl_->mv_fullres : impl_->mv_coarse) : nil; }
id<MTLResidencySet> FfxOpticalFlowPipeline::residency_set() const noexcept {
    if (@available(macOS 26.0, *)) return impl_->residency_set;
    return nil;
}
id<MTL4FXFrameInterpolator> FfxOpticalFlowPipeline::active_mfx4_interpolator(bool game_motion) const noexcept {
    if (@available(macOS 26.0, *)) return game_motion ? impl_->mfx4_game_interpolator : impl_->mfx4_interpolator;
    return nil;
}
std::uint64_t FfxOpticalFlowPipeline::pyramid_cache_hits() const noexcept { return impl_->pyramid_cache_hits; }

} // namespace framegen::metal::detail
