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
#include <vector>

namespace framegen::metal::detail {
namespace {

struct alignas(16) FfxOpticalFlowParamsGpu {
    std::uint32_t level;
    std::uint32_t numLevels;
    std::uint32_t sceneChanged;
    std::uint32_t useGpuScd;
};

struct alignas(16) FfxScdParamsGpu {
    float threshold;
    std::uint32_t reset_history;
    std::uint32_t reserved1;
    std::uint32_t reserved2;
};

struct alignas(16) HudStabilityParamsGpu {
    float thinDeltaMax;
    float thinEdgeMin;
    float contrastFloor;
    float ratioLow;
    float ratioHigh;
    float absDeltaMax;
    std::uint32_t reserved0;
    std::uint32_t reserved1;
};

Result<void> fail(ErrorCode code, std::string msg) {
    return std::unexpected(Error{code, std::move(msg)});
}

bool matches_texture(id<MTLTexture> texture, id<MTLTexture> reference, MTLPixelFormat format) {
    return texture && texture.device == reference.device && texture.textureType == MTLTextureType2D &&
           texture.sampleCount == 1 && texture.width == reference.width && texture.height == reference.height &&
           texture.pixelFormat == format;
}

bool is_valid_motion_format(MTLPixelFormat fmt) noexcept {
    return fmt == MTLPixelFormatRG16Float || fmt == MTLPixelFormatRG32Float;
}

bool is_valid_depth_format(MTLPixelFormat fmt) noexcept {
    return fmt == MTLPixelFormatR32Float || fmt == MTLPixelFormatR16Float ||
           fmt == MTLPixelFormatDepth32Float || fmt == MTLPixelFormatDepth16Unorm;
}

bool valid_2d_texture(id<MTLTexture> texture, id<MTLDevice> device, MTLPixelFormat format) {
    return texture && texture.device == device && texture.textureType == MTLTextureType2D &&
           texture.sampleCount == 1 && texture.width >= 1u && texture.height >= 1u &&
           texture.pixelFormat == format;
}

bool readable(id<MTLTexture> texture) {
    return texture.usage == MTLTextureUsageUnknown || (texture.usage & MTLTextureUsageShaderRead);
}

bool valid_pair(id<MTLDevice> cb_device, id<MTLDevice> device, id<MTLTexture> prev, id<MTLTexture> curr) {
    return cb_device == device && curr.device == device && readable(prev) && readable(curr) &&
           matches_texture(prev, curr, curr.pixelFormat) && matches_texture(curr, prev, prev.pixelFormat);
}

std::string ns_error_msg(NSError* err, const char* fallback) {
    const char* s = (err && err.localizedDescription) ? err.localizedDescription.UTF8String : nullptr;
    return s ? std::string(s) : std::string(fallback);
}

id<MTLTexture> make_private_tex(id<MTLDevice> dev, MTLPixelFormat fmt,
                                std::uint32_t w, std::uint32_t h,
                                MTLTextureUsage usage) {
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                 width:w
                                                                                height:h
                                                                             mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = usage;
    return [dev newTextureWithDescriptor:d];
}

std::uint32_t compute_num_levels(std::uint32_t width, std::uint32_t height) noexcept {
    std::uint32_t levels = 1;
    std::uint32_t w = width;
    std::uint32_t h = height;
    while (levels < 5u && w > 96u && h > 64u) {
        w = (w + 1u) / 2u;
        h = (h + 1u) / 2u;
        ++levels;
    }
    return std::max<std::uint32_t>(levels, 1u);
}

void apply_common_mfx_properties(
    id<MTLFXFrameInterpolatorBase> fi,
    id<MTLTexture> prev_color,
    id<MTLTexture> curr_color,
    id<MTLTexture> depth_tex,
    id<MTLTexture> motion_tex,
    id<MTLTexture> out_tex,
    float delta_time,
    float mv_scale_x,
    float mv_scale_y,
    const FfxOpticalFlowPipeline::GameMotionInputs* supplied,
    const FfxOpticalFlowPipeline::Options& opts,
    bool reset_history,
    std::uint32_t w,
    std::uint32_t h) API_AVAILABLE(macos(26.0)) {
    fi.prevColorTexture   = prev_color;
    fi.colorTexture       = curr_color;
    fi.depthTexture       = depth_tex;
    fi.motionTexture      = motion_tex;
    fi.outputTexture      = out_tex;
    fi.deltaTime          = delta_time;
    fi.nearPlane          = supplied ? supplied->near_plane : 0.1f;
    fi.farPlane           = supplied ? supplied->far_plane : 100.0f;
    fi.fieldOfView        = supplied ? supplied->field_of_view : 60.0f;
    fi.aspectRatio        = static_cast<float>(w) / static_cast<float>(h);
    fi.motionVectorScaleX = mv_scale_x;
    fi.motionVectorScaleY = mv_scale_y;
    fi.depthReversed      = (supplied && supplied->depth_reversed) ? YES : NO;
    fi.jitterOffsetX      = supplied ? supplied->jitter_offset_x : 0.0f;
    fi.jitterOffsetY      = supplied ? supplied->jitter_offset_y : 0.0f;
    fi.uiTexture          = (supplied && supplied->ui_texture) ? supplied->ui_texture : nil;
    fi.uiTextureComposited = (supplied && supplied->ui_texture && supplied->ui_texture_composited) ? YES : NO;
    fi.shouldResetHistory = reset_history ? YES : NO;

    if (@available(macOS 27.0, *)) {
        if (opts.content_rect.width > 0u && opts.content_rect.height > 0u &&
            opts.content_rect.offset_x + opts.content_rect.width <= w &&
            opts.content_rect.offset_y + opts.content_rect.height <= h) {
            // contentWidth/Height operate in input texture coordinates; outputOffset
            // operates in output texture coordinates.
            const std::uint32_t iw = static_cast<std::uint32_t>(fi.inputWidth);
            const std::uint32_t ih = static_cast<std::uint32_t>(fi.inputHeight);
            const std::uint32_t cw = std::max<std::uint32_t>(1u, (opts.content_rect.width * iw) / w);
            const std::uint32_t ch = std::max<std::uint32_t>(1u, (opts.content_rect.height * ih) / h);
            const std::uint32_t ox = (opts.content_rect.offset_x * iw) / w;
            const std::uint32_t oy = (opts.content_rect.offset_y * ih) / h;
            fi.contentWidth = std::min(cw, iw - ox);
            fi.contentHeight = std::min(ch, ih - oy);
            fi.depthContentOffsetX = ox;
            fi.depthContentOffsetY = oy;
            fi.motionContentOffsetX = ox;
            fi.motionContentOffsetY = oy;
            fi.outputOffsetX = opts.content_rect.offset_x;
            fi.outputOffsetY = opts.content_rect.offset_y;
        } else {
            // Explicitly reset stateful macOS 27 content rect properties so
            // clearing a previously set crop never leaves stale offsets behind.
            fi.contentWidth = fi.inputWidth;
            fi.contentHeight = fi.inputHeight;
            fi.depthContentOffsetX = 0u;
            fi.depthContentOffsetY = 0u;
            fi.motionContentOffsetX = 0u;
            fi.motionContentOffsetY = 0u;
            fi.outputOffsetX = 0u;
            fi.outputOffsetY = 0u;
        }
        if (supplied && supplied->has_camera_matrices) {
            fi.worldToViewMatrix = supplied->world_to_view_matrix;
            fi.viewToClipMatrix  = supplied->view_to_clip_matrix;
        }
    }
}

struct GameInterpolatorKey {
    std::uint32_t in_w{};
    std::uint32_t in_h{};
    std::uint32_t out_w{};
    std::uint32_t out_h{};
    MTLPixelFormat color_fmt{MTLPixelFormatInvalid};
    MTLPixelFormat depth_fmt{MTLPixelFormatInvalid};
    MTLPixelFormat motion_fmt{MTLPixelFormatInvalid};
    MTLPixelFormat ui_fmt{MTLPixelFormatInvalid};
    const void* scaler_ptr{nullptr};

    bool operator==(const GameInterpolatorKey&) const = default;
};

} // namespace

struct FfxKernels {
    bool mfx_supported{false};
    bool mfx4_supported{false};
    id<MTLDevice> device{nil};
    id<MTL4Compiler> mtl4_compiler API_AVAILABLE(macos(26.0)) {nil};
    id<MTLComputePipelineState> pso_prepare_luma{nil};
    id<MTLComputePipelineState> pso_downsample_2x{nil};
    id<MTLComputePipelineState> pso_scd_hist{nil};
    id<MTLComputePipelineState> pso_scd_div{nil};
    id<MTLComputePipelineState> pso_scd_commit{nil};
    id<MTLComputePipelineState> pso_fill_depth{nil};
    id<MTLComputePipelineState> pso_compute_v5{nil};
    id<MTLComputePipelineState> pso_compute_v5_zsad{nil};
    id<MTLComputePipelineState> pso_filter_v5{nil};
    id<MTLComputePipelineState> pso_scale_v5{nil};
    id<MTLComputePipelineState> pso_export_rg16f{nil};
    id<MTLComputePipelineState> pso_upsample_mv{nil};
    id<MTLComputePipelineState> pso_hud_blend{nil};
};

struct FfxOpticalFlowPipeline::Impl {
    std::shared_ptr<const FfxKernels> kernels;
    std::uint32_t width{0};
    std::uint32_t height{0};
    std::uint32_t num_levels{0};
    MTLPixelFormat color_format{MTLPixelFormatInvalid};

    std::array<id<MTLTexture>, 5> luma_prev{};
    std::array<id<MTLTexture>, 5> luma_curr{};
    std::array<id<MTLTexture>, 5> of_ping{};
    std::array<id<MTLTexture>, 5> of_pong{};
    id<MTLTexture> mv_coarse{nil};
    id<MTLTexture> mv_fullres{nil};
    id<MTLTexture> dummy_depth_coarse{nil};
    id<MTLTexture> mfx_intermediate{nil};

    // Temporal luma-pyramid cache: when frame N's `curr` becomes frame N+1's
    // `prev` (matched by caller monotonic frame tag), we swap pointers in O(1)
    // and skip recomputing all 5 pyramid levels for `prev`.
    std::uint64_t last_curr_tag{0};
    bool pyramid_cache_valid{false};
    std::uint64_t pyramid_cache_hits{0};

    // Disjoint, aligned regions of one stream-local allocation.
    struct ScdScratch {
        std::uint32_t histogram[9 * 256];
        float previous[9 * 256];
        float next[9 * 256];
        std::uint32_t scores[3 * 9];
    };
    id<MTLBuffer> scd_scratch{nil};
    id<MTLBuffer> scd_output{nil};
    bool scd_initialized{false};
    bool reset_interpolator{true};
    bool reset_game_interpolator{true};
    bool dummy_depth_initialized{false};

    // Coarse 1/8-resolution optical-flow interpolators (Metal 3 & Metal 4).
    id<MTLFXFrameInterpolator> mfx_interpolator API_AVAILABLE(macos(26.0)) {nil};
    id<MTL4FXFrameInterpolator> mfx4_interpolator API_AVAILABLE(macos(26.0)) {nil};

    // Tier 1 game-motion interpolators (supports arbitrary render-res MVs, UI, scaler).
    GameInterpolatorKey game_key{};
    id<MTLFXFrameInterpolator> mfx_game_interpolator API_AVAILABLE(macos(26.0)) {nil};
    id<MTL4FXFrameInterpolator> mfx4_game_interpolator API_AVAILABLE(macos(26.0)) {nil};

    // Metal 4 stream-local argument table, 64 KB constant ring buffer (~32 frames
    // in flight with 256-byte alignment), and residency set.
    static constexpr std::size_t kConstRingSize = 65536u;
    id<MTL4ArgumentTable> mtl4_arg_table API_AVAILABLE(macos(26.0)) {nil};
    id<MTLBuffer> mtl4_const_buf{nil};
    std::size_t mtl4_const_offset{0};
    id<MTLResidencySet> residency_set API_AVAILABLE(macos(26.0)) {nil};

    void refresh_residency_set() {
        if (@available(macOS 26.0, *)) {
            if (!kernels || !kernels->mfx4_supported) return;
            // Allocate a FRESH residency set on every resource reallocation so
            // any still-in-flight Metal 4 command buffer retains its prior set
            // without having live allocations evicted mid-execution.
            MTLResidencySetDescriptor* rsd = [[MTLResidencySetDescriptor alloc] init];
            rsd.initialCapacity = 32;
            NSError* rerr = nil;
            id<MTLResidencySet> fresh_rs = [kernels->device newResidencySetWithDescriptor:rsd error:&rerr];
            if (!fresh_rs) return;
            auto add_alloc = [&](id<MTLAllocation> a) {
                if (a) [fresh_rs addAllocation:a];
            };
            for (std::uint32_t l = 0; l < num_levels; ++l) {
                add_alloc(luma_prev[l]);
                add_alloc(luma_curr[l]);
                add_alloc(of_ping[l]);
                add_alloc(of_pong[l]);
            }
            add_alloc(mv_coarse);
            add_alloc(mv_fullres);
            add_alloc(dummy_depth_coarse);
            add_alloc(mfx_intermediate);
            add_alloc(scd_scratch);
            add_alloc(scd_output);
            add_alloc(mtl4_const_buf);
            [fresh_rs commit];
            residency_set = fresh_rs;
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
        const bool same = (game_key == key);
        if (same && (!need_mtl4 ? (mfx_game_interpolator != nil) : (mfx4_game_interpolator != nil))) {
            return true;
        }
        MTLFXFrameInterpolatorDescriptor* desc = [[MTLFXFrameInterpolatorDescriptor alloc] init];
        desc.colorTextureFormat  = key.color_fmt;
        desc.outputTextureFormat = key.color_fmt;
        desc.depthTextureFormat  = key.depth_fmt;
        desc.motionTextureFormat = key.motion_fmt;
        if (key.ui_fmt != MTLPixelFormatInvalid) {
            desc.uiTextureFormat = key.ui_fmt;
        }
        desc.inputWidth   = key.in_w;
        desc.inputHeight  = key.in_h;
        desc.outputWidth  = key.out_w;
        desc.outputHeight = key.out_h;
        if (key.scaler_ptr) {
            desc.scaler = (__bridge id<MTLFXFrameInterpolatableScaler>)key.scaler_ptr;
        }
        if (!same) {
            mfx_game_interpolator = nil;
            mfx4_game_interpolator = nil;
            game_key = key;
            reset_game_interpolator = true;
        }
        if (need_mtl4) {
            if (!kernels->mfx4_supported || !kernels->mtl4_compiler) return false;
            mfx4_game_interpolator = [desc newFrameInterpolatorWithDevice:kernels->device
                                                                compiler:kernels->mtl4_compiler];
            return mfx4_game_interpolator != nil;
        }
        mfx_game_interpolator = [desc newFrameInterpolatorWithDevice:kernels->device];
        return mfx_game_interpolator != nil;
    }

    // ---- Metal 3 encoding helpers ----
    void encode_dummy_depth_if_needed(id<MTLCommandBuffer> cb) {
        if (dummy_depth_initialized || !dummy_depth_coarse) return;
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setComputePipelineState:kernels->pso_fill_depth];
        [enc setTexture:dummy_depth_coarse atIndex:0];
        const NSUInteger dw = dummy_depth_coarse.width;
        const NSUInteger dh = dummy_depth_coarse.height;
        [enc dispatchThreadgroups:MTLSizeMake((dw + 7u) / 8u, (dh + 7u) / 8u, 1u)
            threadsPerThreadgroup:MTLSizeMake(8u, 8u, 1u)];
        [enc endEncoding];
        dummy_depth_initialized = true;
    }

    void encode_pyramid(id<MTLCommandBuffer> cb, id<MTLTexture> color,
                        const std::array<id<MTLTexture>, 5>& levels) {
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setComputePipelineState:kernels->pso_prepare_luma];
        [enc setTexture:color atIndex:0];
        [enc setTexture:levels[0] atIndex:1];
        [enc dispatchThreadgroups:MTLSizeMake((width + 15u) / 16u, (height + 15u) / 16u, 1u)
            threadsPerThreadgroup:MTLSizeMake(8u, 8u, 1u)];

        [enc setComputePipelineState:kernels->pso_downsample_2x];
        for (std::uint32_t l = 0; l + 1u < num_levels; ++l) {
            const NSUInteger dw = levels[l + 1u].width;
            const NSUInteger dh = levels[l + 1u].height;
            [enc setTexture:levels[l] atIndex:0];
            [enc setTexture:levels[l + 1u] atIndex:1];
            [enc dispatchThreadgroups:MTLSizeMake((dw + 7u) / 8u, (dh + 7u) / 8u, 1u)
                threadsPerThreadgroup:MTLSizeMake(8u, 8u, 1u)];
        }
        [enc endEncoding];
    }

    void encode_scd(id<MTLCommandBuffer> cb, id<MTLTexture> luma0, float threshold, bool reset) {
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit fillBuffer:scd_scratch range:NSMakeRange(0, sizeof(ScdScratch::histogram)) value:0];
        [blit endEncoding];

        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        const std::uint32_t gx = (width - 2u * (width / 3u) + 63u) / 64u;

        [enc setComputePipelineState:kernels->pso_scd_hist];
        [enc setTexture:luma0 atIndex:0];
        [enc setBuffer:scd_scratch offset:0 atIndex:0];
        [enc dispatchThreadgroups:MTLSizeMake(gx, 1u, 9u)
            threadsPerThreadgroup:MTLSizeMake(16u, 16u, 1u)];

        const FfxScdParamsGpu sp{threshold, reset ? 1u : 0u, 0u, 0u};
        [enc setComputePipelineState:kernels->pso_scd_div];
        [enc setBuffer:scd_scratch offset:0 atIndex:0];
        [enc setBuffer:scd_scratch offset:offsetof(ScdScratch, previous) atIndex:1];
        [enc setBuffer:scd_scratch offset:offsetof(ScdScratch, next) atIndex:2];
        [enc setBuffer:scd_scratch offset:offsetof(ScdScratch, scores) atIndex:3];
        [enc setBytes:&sp length:sizeof(sp) atIndex:4];
        [enc dispatchThreadgroups:MTLSizeMake(9u, 3u, 1u)
            threadsPerThreadgroup:MTLSizeMake(256u, 1u, 1u)];

        [enc setComputePipelineState:kernels->pso_scd_commit];
        [enc setBuffer:scd_scratch offset:offsetof(ScdScratch, previous) atIndex:0];
        [enc setBuffer:scd_scratch offset:offsetof(ScdScratch, next) atIndex:1];
        [enc setBuffer:scd_scratch offset:offsetof(ScdScratch, scores) atIndex:2];
        [enc setBuffer:scd_output offset:0 atIndex:3];
        [enc setBytes:&sp length:sizeof(sp) atIndex:4];
        [enc dispatchThreadgroups:MTLSizeMake(9u, 1u, 1u)
            threadsPerThreadgroup:MTLSizeMake(256u, 1u, 1u)];
        [enc endEncoding];
    }

    // ---- Metal 4 unified compute/blit encoding helpers ----
    void m4_barrier(id<MTL4ComputeCommandEncoder> enc) API_AVAILABLE(macos(26.0)) {
        [enc barrierAfterEncoderStages:(MTLStageDispatch | MTLStageBlit)
                   beforeEncoderStages:(MTLStageDispatch | MTLStageBlit)
                     visibilityOptions:MTL4VisibilityOptionDevice];
    }

    void encode_dummy_depth_mtl4(id<MTL4ComputeCommandEncoder> enc) API_AVAILABLE(macos(26.0)) {
        if (dummy_depth_initialized || !dummy_depth_coarse) return;
        [enc setComputePipelineState:kernels->pso_fill_depth];
        [mtl4_arg_table setTexture:dummy_depth_coarse.gpuResourceID atIndex:0];
        [enc setArgumentTable:mtl4_arg_table];
        const NSUInteger dw = dummy_depth_coarse.width;
        const NSUInteger dh = dummy_depth_coarse.height;
        [enc dispatchThreadgroups:MTLSizeMake((dw + 7u) / 8u, (dh + 7u) / 8u, 1u)
            threadsPerThreadgroup:MTLSizeMake(8u, 8u, 1u)];
        m4_barrier(enc);
        dummy_depth_initialized = true;
    }

    void encode_pyramid_mtl4(id<MTL4ComputeCommandEncoder> enc, id<MTLTexture> color,
                             const std::array<id<MTLTexture>, 5>& levels) API_AVAILABLE(macos(26.0)) {
        [enc setComputePipelineState:kernels->pso_prepare_luma];
        [mtl4_arg_table setTexture:color.gpuResourceID atIndex:0];
        [mtl4_arg_table setTexture:levels[0].gpuResourceID atIndex:1];
        [enc setArgumentTable:mtl4_arg_table];
        [enc dispatchThreadgroups:MTLSizeMake((width + 15u) / 16u, (height + 15u) / 16u, 1u)
            threadsPerThreadgroup:MTLSizeMake(8u, 8u, 1u)];
        m4_barrier(enc);

        [enc setComputePipelineState:kernels->pso_downsample_2x];
        for (std::uint32_t l = 0; l + 1u < num_levels; ++l) {
            const NSUInteger dw = levels[l + 1u].width;
            const NSUInteger dh = levels[l + 1u].height;
            [mtl4_arg_table setTexture:levels[l].gpuResourceID atIndex:0];
            [mtl4_arg_table setTexture:levels[l + 1u].gpuResourceID atIndex:1];
            [enc setArgumentTable:mtl4_arg_table];
            [enc dispatchThreadgroups:MTLSizeMake((dw + 7u) / 8u, (dh + 7u) / 8u, 1u)
                threadsPerThreadgroup:MTLSizeMake(8u, 8u, 1u)];
            m4_barrier(enc);
        }
    }

    void encode_scd_mtl4(id<MTL4ComputeCommandEncoder> enc, id<MTLTexture> luma0,
                         float threshold, bool reset) API_AVAILABLE(macos(26.0)) {
        [enc fillBuffer:scd_scratch range:NSMakeRange(0, sizeof(ScdScratch::histogram)) value:0];
        m4_barrier(enc);

        const std::uint32_t gx = (width - 2u * (width / 3u) + 63u) / 64u;
        [enc setComputePipelineState:kernels->pso_scd_hist];
        [mtl4_arg_table setTexture:luma0.gpuResourceID atIndex:0];
        [mtl4_arg_table setAddress:scd_scratch.gpuAddress atIndex:0];
        [enc setArgumentTable:mtl4_arg_table];
        [enc dispatchThreadgroups:MTLSizeMake(gx, 1u, 9u)
            threadsPerThreadgroup:MTLSizeMake(16u, 16u, 1u)];
        m4_barrier(enc);

        const FfxScdParamsGpu sp{threshold, reset ? 1u : 0u, 0u, 0u};
        const MTLGPUAddress sp_addr = write_mtl4_const(sp);
        [enc setComputePipelineState:kernels->pso_scd_div];
        [mtl4_arg_table setAddress:scd_scratch.gpuAddress atIndex:0];
        [mtl4_arg_table setAddress:scd_scratch.gpuAddress + offsetof(ScdScratch, previous) atIndex:1];
        [mtl4_arg_table setAddress:scd_scratch.gpuAddress + offsetof(ScdScratch, next) atIndex:2];
        [mtl4_arg_table setAddress:scd_scratch.gpuAddress + offsetof(ScdScratch, scores) atIndex:3];
        [mtl4_arg_table setAddress:sp_addr atIndex:4];
        [enc setArgumentTable:mtl4_arg_table];
        [enc dispatchThreadgroups:MTLSizeMake(9u, 3u, 1u)
            threadsPerThreadgroup:MTLSizeMake(256u, 1u, 1u)];
        m4_barrier(enc);

        [enc setComputePipelineState:kernels->pso_scd_commit];
        [mtl4_arg_table setAddress:scd_scratch.gpuAddress + offsetof(ScdScratch, previous) atIndex:0];
        [mtl4_arg_table setAddress:scd_scratch.gpuAddress + offsetof(ScdScratch, next) atIndex:1];
        [mtl4_arg_table setAddress:scd_scratch.gpuAddress + offsetof(ScdScratch, scores) atIndex:2];
        [mtl4_arg_table setAddress:scd_output.gpuAddress atIndex:3];
        [mtl4_arg_table setAddress:sp_addr atIndex:4];
        [enc setArgumentTable:mtl4_arg_table];
        [enc dispatchThreadgroups:MTLSizeMake(9u, 1u, 1u)
            threadsPerThreadgroup:MTLSizeMake(256u, 1u, 1u)];
        m4_barrier(enc);
    }

    void encode_optical_flow_core_mtl4(
        id<MTL4ComputeCommandEncoder> enc,
        id<MTLTexture> prev_color,
        id<MTLTexture> curr_color,
        bool reset_history,
        const Options& opts,
        std::uint64_t prev_tag,
        std::uint64_t curr_tag) API_AVAILABLE(macos(26.0)) {
        const bool do_reset = reset_history || !scd_initialized;
        if (!opts.enable_scd) {
            [enc fillBuffer:scd_output range:NSMakeRange(0, scd_output.length) value:0];
            m4_barrier(enc);
        }

        const bool repeated = (prev_color == curr_color);
        const bool cache_hit = !repeated && !reset_history && pyramid_cache_valid &&
                               prev_tag != 0u && prev_tag == last_curr_tag;
        if (cache_hit) {
            std::swap(luma_prev, luma_curr);
            ++pyramid_cache_hits;
        }
        const auto& previous = repeated ? luma_curr : luma_prev;
        if (!cache_hit) {
            encode_pyramid_mtl4(enc, prev_color, previous);
            if (do_reset && opts.enable_scd) {
                encode_scd_mtl4(enc, previous[0], opts.scd_threshold, true);
            }
        } else if (do_reset && opts.enable_scd) {
            encode_scd_mtl4(enc, previous[0], opts.scd_threshold, true);
        }

        if (!repeated) {
            encode_pyramid_mtl4(enc, curr_color, luma_curr);
        }
        if (opts.enable_scd) {
            encode_scd_mtl4(enc, luma_curr[0], opts.scd_threshold, false);
        }
        scd_initialized = opts.enable_scd;
        pyramid_cache_valid = (curr_tag != 0u);
        last_curr_tag = curr_tag;

        id<MTLComputePipelineState> compute_pso =
            opts.use_zsad ? kernels->pso_compute_v5_zsad : kernels->pso_compute_v5;
        const std::uint32_t use_gpu_scd = opts.enable_scd ? 1u : 0u;
        for (int lvl = static_cast<int>(num_levels) - 1; lvl >= 0; --lvl) {
            const auto ulvl = static_cast<std::size_t>(lvl);
            const FfxOpticalFlowParamsGpu params{
                static_cast<std::uint32_t>(lvl), num_levels, 0u, use_gpu_scd};
            const MTLGPUAddress p_addr = write_mtl4_const(params);

            [enc setComputePipelineState:compute_pso];
            [mtl4_arg_table setTexture:luma_curr[ulvl].gpuResourceID atIndex:0];
            [mtl4_arg_table setTexture:previous[ulvl].gpuResourceID atIndex:1];
            [mtl4_arg_table setTexture:of_pong[ulvl].gpuResourceID atIndex:2];
            [mtl4_arg_table setTexture:of_ping[ulvl].gpuResourceID atIndex:3];
            [mtl4_arg_table setAddress:p_addr atIndex:0];
            [mtl4_arg_table setAddress:scd_output.gpuAddress atIndex:1];
            [enc setArgumentTable:mtl4_arg_table];
            const NSUInteger ofw = of_ping[ulvl].width;
            const NSUInteger ofh = of_ping[ulvl].height;
            [enc dispatchThreadgroups:MTLSizeMake(ofw, ofh, 1u)
                threadsPerThreadgroup:MTLSizeMake(32u, 1u, 1u)];
            m4_barrier(enc);

            [enc setComputePipelineState:kernels->pso_filter_v5];
            [mtl4_arg_table setTexture:of_ping[ulvl].gpuResourceID atIndex:0];
            [mtl4_arg_table setTexture:of_pong[ulvl].gpuResourceID atIndex:1];
            [enc setArgumentTable:mtl4_arg_table];
            [enc dispatchThreadgroups:MTLSizeMake((ofw + 7u) / 8u, (ofh + 7u) / 8u, 1u)
                threadsPerThreadgroup:MTLSizeMake(8u, 8u, 1u)];
            m4_barrier(enc);

            if (lvl > 0) {
                [enc setComputePipelineState:kernels->pso_scale_v5];
                [mtl4_arg_table setTexture:luma_curr[ulvl].gpuResourceID atIndex:0];
                [mtl4_arg_table setTexture:previous[ulvl].gpuResourceID atIndex:1];
                [mtl4_arg_table setTexture:of_pong[ulvl].gpuResourceID atIndex:2];
                [mtl4_arg_table setTexture:of_pong[ulvl - 1u].gpuResourceID atIndex:3];
                [mtl4_arg_table setAddress:p_addr atIndex:0];
                [mtl4_arg_table setAddress:scd_output.gpuAddress atIndex:1];
                [enc setArgumentTable:mtl4_arg_table];
                const NSUInteger fw = of_pong[ulvl - 1u].width;
                const NSUInteger fh = of_pong[ulvl - 1u].height;
                [enc dispatchThreadgroups:MTLSizeMake((fw + 3u) / 4u, (fh + 3u) / 4u, 1u)
                    threadsPerThreadgroup:MTLSizeMake(4u, 4u, 4u)];
                m4_barrier(enc);
            }
        }

        [enc setComputePipelineState:kernels->pso_export_rg16f];
        [mtl4_arg_table setTexture:of_pong[0].gpuResourceID atIndex:0];
        [mtl4_arg_table setTexture:mv_coarse.gpuResourceID atIndex:1];
        [enc setArgumentTable:mtl4_arg_table];
        [enc dispatchThreadgroups:MTLSizeMake((mv_coarse.width + 7u) / 8u,
                                              (mv_coarse.height + 7u) / 8u, 1u)
            threadsPerThreadgroup:MTLSizeMake(8u, 8u, 1u)];
        m4_barrier(enc);
    }

    void encode_hud_stability_mtl4(id<MTL4ComputeCommandEncoder> enc,
                                   id<MTLTexture> prev_color,
                                   id<MTLTexture> curr_color,
                                   id<MTLTexture> interp_color,
                                   id<MTLTexture> out_color,
                                   const Options& opts) API_AVAILABLE(macos(26.0)) {
        const HudStabilityParamsGpu hp{
            opts.hud_thin_delta_max, opts.hud_thin_edge_min,
            opts.hud_contrast_floor, opts.hud_ratio_low,
            opts.hud_ratio_high, opts.hud_abs_delta_max, 0u, 0u};
        const MTLGPUAddress hp_addr = write_mtl4_const(hp);
        [enc setComputePipelineState:kernels->pso_hud_blend];
        [mtl4_arg_table setTexture:prev_color.gpuResourceID atIndex:0];
        [mtl4_arg_table setTexture:curr_color.gpuResourceID atIndex:1];
        [mtl4_arg_table setTexture:interp_color.gpuResourceID atIndex:2];
        [mtl4_arg_table setTexture:out_color.gpuResourceID atIndex:3];
        [mtl4_arg_table setAddress:hp_addr atIndex:0];
        [enc setArgumentTable:mtl4_arg_table];
        [enc dispatchThreadgroups:MTLSizeMake((out_color.width + 15u) / 16u,
                                              (out_color.height + 15u) / 16u, 1u)
            threadsPerThreadgroup:MTLSizeMake(16u, 16u, 1u)];
    }
};

FfxOpticalFlowPipeline::FfxOpticalFlowPipeline(std::unique_ptr<Impl> impl)
    : impl_(std::move(impl)) {}

FfxOpticalFlowPipeline::~FfxOpticalFlowPipeline() = default;

Result<std::unique_ptr<FfxOpticalFlowPipeline>> FfxOpticalFlowPipeline::create(id<MTLDevice> device) {
    auto kernels = compile(device);
    if (!kernels) return std::unexpected(kernels.error());
    return create_stream(std::move(*kernels));
}

Result<std::shared_ptr<const FfxKernels>> FfxOpticalFlowPipeline::compile(id<MTLDevice> device) {
    if (!device) {
        return std::unexpected(Error{ErrorCode::invalid_argument, "MTLDevice is null"});
    }

    auto kernels = std::make_shared<FfxKernels>();
    kernels->device = device;

    NSError* err = nil;
    NSString* src = [NSString stringWithUTF8String:kFfxOpticalFlowMetalShaderSource];
    id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil error:&err];
    if (!lib) {
        return std::unexpected(Error{
            ErrorCode::backend_failure,
            "Failed to compile ffx_optical_flow.metal: " + ns_error_msg(err, "unknown error")});
    }

    auto make_pso = [&](const char* name, id<MTLComputePipelineState> __strong& out) -> Result<void> {
        id<MTLFunction> fn = [lib newFunctionWithName:[NSString stringWithUTF8String:name]];
        if (!fn) {
            return fail(ErrorCode::backend_failure, std::string("Missing Metal kernel: ") + name);
        }
        NSError* pso_err = nil;
        out = [device newComputePipelineStateWithFunction:fn error:&pso_err];
        if (!out) {
            return fail(ErrorCode::backend_failure,
                        std::string("Failed to create PSO ") + name + ": " + ns_error_msg(pso_err, "unknown"));
        }
        return {};
    };

    if (auto r = make_pso("ffx_of_prepare_luma", kernels->pso_prepare_luma); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_downsample_luma_2x", kernels->pso_downsample_2x); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_scd_histogram", kernels->pso_scd_hist); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_scd_divergence", kernels->pso_scd_div); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_scd_commit", kernels->pso_scd_commit); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_fill_depth", kernels->pso_fill_depth); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_compute_v5", kernels->pso_compute_v5); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_compute_v5_zsad", kernels->pso_compute_v5_zsad); !r) return std::unexpected(r.error());
    if (kernels->pso_compute_v5.threadExecutionWidth != 32u ||
        kernels->pso_compute_v5_zsad.threadExecutionWidth != 32u) {
        return std::unexpected(Error{ErrorCode::backend_failure, "FFX block search requires 32-lane SIMD groups"});
    }
    if (auto r = make_pso("ffx_of_filter_v5", kernels->pso_filter_v5); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_scale_v5", kernels->pso_scale_v5); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_export_rg16f", kernels->pso_export_rg16f); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_upsample_mv_bilinear", kernels->pso_upsample_mv); !r) return std::unexpected(r.error());
    if (auto r = make_pso("fg_hud_stability_blend", kernels->pso_hud_blend); !r) return std::unexpected(r.error());

    if (@available(macOS 26.0, *)) {
        kernels->mfx_supported = [MTLFXFrameInterpolatorDescriptor supportsDevice:device];
        kernels->mfx4_supported = [MTLFXFrameInterpolatorDescriptor supportsMetal4FX:device];
        if (kernels->mfx4_supported) {
            NSError* cerr = nil;
            MTL4CompilerDescriptor* cdesc = [[MTL4CompilerDescriptor alloc] init];
            kernels->mtl4_compiler = [device newCompilerWithDescriptor:cdesc error:&cerr];
            if (!kernels->mtl4_compiler) kernels->mfx4_supported = false;
        }
    }
    return kernels;
}

Result<std::unique_ptr<FfxOpticalFlowPipeline>> FfxOpticalFlowPipeline::create_stream(
    std::shared_ptr<const FfxKernels> kernels) {
    if (!kernels) return std::unexpected(Error{ErrorCode::invalid_argument, "Missing optical flow kernels"});
    id<MTLDevice> device = kernels->device;
    auto impl = std::make_unique<Impl>();
    impl->kernels = std::move(kernels);
    impl->scd_scratch = [device newBufferWithLength:sizeof(Impl::ScdScratch)
                                            options:MTLResourceStorageModePrivate];
    impl->scd_output  = [device newBufferWithLength:4u * sizeof(std::uint32_t)
                                            options:MTLResourceStorageModeShared];
    if (!impl->scd_scratch || !impl->scd_output) {
        return std::unexpected(Error{ErrorCode::allocation_failure, "Failed to allocate SCD buffers"});
    }

    if (@available(macOS 26.0, *)) {
        if (impl->kernels->mfx4_supported) {
            MTL4ArgumentTableDescriptor* atd = [[MTL4ArgumentTableDescriptor alloc] init];
            atd.maxBufferBindCount = 8;
            atd.maxTextureBindCount = 8;
            atd.maxSamplerStateBindCount = 2;
            NSError* aerr = nil;
            impl->mtl4_arg_table = [device newArgumentTableWithDescriptor:atd error:&aerr];
            impl->mtl4_const_buf = [device newBufferWithLength:Impl::kConstRingSize
                                                       options:MTLResourceStorageModeShared];
            MTLResidencySetDescriptor* rsd = [[MTLResidencySetDescriptor alloc] init];
            rsd.initialCapacity = 32;
            NSError* rerr = nil;
            impl->residency_set = [device newResidencySetWithDescriptor:rsd error:&rerr];
        }
    }

    return std::unique_ptr<FfxOpticalFlowPipeline>(new FfxOpticalFlowPipeline(std::move(impl)));
}

Result<void> FfxOpticalFlowPipeline::ensure_resources(
    std::uint32_t width, std::uint32_t height, MTLPixelFormat color_format) {
    if (width < 64u || height < 64u || width > 16384u || height > 16384u) {
        return fail(ErrorCode::invalid_argument, "Optical flow dimensions must be between 64 and 16384");
    }
    if (color_format == MTLPixelFormatInvalid) {
        return fail(ErrorCode::invalid_argument, "Missing optical flow input format");
    }
    if (impl_->width == width && impl_->height == height && impl_->color_format == color_format) {
        return {};
    }

    impl_->width = 0;
    impl_->luma_prev = {};
    impl_->luma_curr = {};
    impl_->of_ping = {};
    impl_->of_pong = {};
    impl_->pyramid_cache_valid = false;
    impl_->last_curr_tag = 0;
    impl_->num_levels = compute_num_levels(width, height);

    const MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    std::uint32_t lw = width;
    std::uint32_t lh = height;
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
        lw = (lw + 1u) / 2u;
        lh = (lh + 1u) / 2u;
    }

    const std::uint32_t mv_w = std::max<std::uint32_t>((width + 7u) / 8u, 1u);
    const std::uint32_t mv_h = std::max<std::uint32_t>((height + 7u) / 8u, 1u);
    impl_->mv_coarse  = make_private_tex(impl_->kernels->device, MTLPixelFormatRG16Float, mv_w, mv_h, rw);
    impl_->mv_fullres = nil; // Lazily allocated only if a caller explicitly asks for full-res MV.
    if (!impl_->mv_coarse) {
        return fail(ErrorCode::allocation_failure, "Failed to allocate coarse motion vector texture");
    }

    if (impl_->kernels->mfx_supported) {
        if (@available(macOS 26.0, *)) {
            // Native 1/8-resolution coarse motion & depth input (empirically verified
            // maeGT=0.00 bit-identical to full-res MV on Apple M3 with -23% GPU time
            // and 64x smaller auxiliary memory footprint).
            MTLFXFrameInterpolatorDescriptor* desc = [[MTLFXFrameInterpolatorDescriptor alloc] init];
            desc.colorTextureFormat  = color_format;
            desc.outputTextureFormat = color_format;
            desc.depthTextureFormat  = MTLPixelFormatR32Float;
            desc.motionTextureFormat = MTLPixelFormatRG16Float;
            desc.inputWidth   = mv_w;
            desc.inputHeight  = mv_h;
            desc.outputWidth  = width;
            desc.outputHeight = height;

            impl_->mfx_interpolator = [desc newFrameInterpolatorWithDevice:impl_->kernels->device];
            if (impl_->kernels->mfx4_supported && impl_->kernels->mtl4_compiler) {
                impl_->mfx4_interpolator = [desc newFrameInterpolatorWithDevice:impl_->kernels->device
                                                                       compiler:impl_->kernels->mtl4_compiler];
            } else {
                impl_->mfx4_interpolator = nil;
            }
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

    impl_->width = width;
    impl_->height = height;
    impl_->color_format = color_format;
    impl_->scd_initialized = false;
    impl_->reset_interpolator = true;
    impl_->reset_game_interpolator = true;
    impl_->refresh_residency_set();
    return {};
}

Result<void> FfxOpticalFlowPipeline::encode_optical_flow(
    id<MTLCommandBuffer> command_buffer,
    id<MTLTexture> prev_color,
    id<MTLTexture> curr_color,
    id<MTLTexture> out_mv_fullres,
    bool reset_history,
    const Options& opts,
    std::uint64_t prev_tag,
    std::uint64_t curr_tag) {
    if (!command_buffer || !prev_color || !curr_color) {
        return fail(ErrorCode::invalid_argument, "Invalid command buffer or input texture");
    }
    if (!valid_pair(command_buffer.device, impl_->kernels->device, prev_color, curr_color) ||
        (opts.enable_scd && !std::isfinite(opts.scd_threshold))) {
        return fail(ErrorCode::invalid_argument, "Optical flow requires matching readable input textures on this device");
    }
    const auto w = static_cast<std::uint32_t>(curr_color.width);
    const auto h = static_cast<std::uint32_t>(curr_color.height);
    if (out_mv_fullres && !matches_texture(out_mv_fullres, curr_color, MTLPixelFormatRG16Float)) {
        return fail(ErrorCode::invalid_argument, "Expected a matching RG16Float motion texture");
    }
    if (auto r = ensure_resources(w, h, curr_color.pixelFormat); !r) return r;

    id<MTLTexture> dst_mv = out_mv_fullres;
    if (!dst_mv) {
        if (!impl_->mv_fullres || impl_->mv_fullres.width != w || impl_->mv_fullres.height != h) {
            impl_->mv_fullres = make_private_tex(
                impl_->kernels->device, MTLPixelFormatRG16Float, w, h,
                MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
            if (!impl_->mv_fullres) {
                return fail(ErrorCode::allocation_failure, "Failed to allocate fullres motion texture");
            }
            impl_->refresh_residency_set();
        }
        dst_mv = impl_->mv_fullres;
    }
    if ((dst_mv.usage & MTLTextureUsageShaderWrite) == 0) {
        return fail(ErrorCode::invalid_argument, "Output motion texture must allow ShaderWrite");
    }
    const bool do_reset = reset_history || !impl_->scd_initialized;
    if (!opts.enable_scd) {
        id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
        [blit fillBuffer:impl_->scd_output range:NSMakeRange(0, impl_->scd_output.length) value:0];
        [blit endEncoding];
    }

    const bool repeated = (prev_color == curr_color);
    const bool cache_hit = !repeated && !reset_history && impl_->pyramid_cache_valid &&
                           prev_tag != 0u && prev_tag == impl_->last_curr_tag;
    if (cache_hit) {
        std::swap(impl_->luma_prev, impl_->luma_curr);
        ++impl_->pyramid_cache_hits;
    }
    const auto& previous = repeated ? impl_->luma_curr : impl_->luma_prev;
    if (!cache_hit) {
        impl_->encode_pyramid(command_buffer, prev_color, previous);
    }
    if (do_reset && opts.enable_scd) {
        impl_->encode_scd(command_buffer, previous[0], opts.scd_threshold, true);
    }
    if (!repeated) impl_->encode_pyramid(command_buffer, curr_color, impl_->luma_curr);
    if (opts.enable_scd) {
        impl_->encode_scd(command_buffer, impl_->luma_curr[0], opts.scd_threshold, false);
    }
    impl_->scd_initialized = opts.enable_scd;
    impl_->pyramid_cache_valid = (curr_tag != 0u);
    impl_->last_curr_tag = curr_tag;

    id<MTLComputeCommandEncoder> enc = [command_buffer computeCommandEncoder];
    id<MTLComputePipelineState> compute_pso =
        opts.use_zsad ? impl_->kernels->pso_compute_v5_zsad : impl_->kernels->pso_compute_v5;
    const std::uint32_t use_gpu_scd = opts.enable_scd ? 1u : 0u;
    for (int lvl = static_cast<int>(impl_->num_levels) - 1; lvl >= 0; --lvl) {
        const auto ulvl = static_cast<std::size_t>(lvl);
        const FfxOpticalFlowParamsGpu params{
            static_cast<std::uint32_t>(lvl), impl_->num_levels, 0u, use_gpu_scd};

        [enc setComputePipelineState:compute_pso];
        [enc setTexture:impl_->luma_curr[ulvl] atIndex:0];
        [enc setTexture:previous[ulvl] atIndex:1];
        [enc setTexture:impl_->of_pong[ulvl]   atIndex:2];
        [enc setTexture:impl_->of_ping[ulvl]   atIndex:3];
        [enc setBytes:&params length:sizeof(params) atIndex:0];
        [enc setBuffer:impl_->scd_output offset:0 atIndex:1];
        const NSUInteger ofw = impl_->of_ping[ulvl].width;
        const NSUInteger ofh = impl_->of_ping[ulvl].height;
        [enc dispatchThreadgroups:MTLSizeMake(ofw, ofh, 1u)
            threadsPerThreadgroup:MTLSizeMake(32u, 1u, 1u)];

        [enc setComputePipelineState:impl_->kernels->pso_filter_v5];
        [enc setTexture:impl_->of_ping[ulvl] atIndex:0];
        [enc setTexture:impl_->of_pong[ulvl] atIndex:1];
        [enc dispatchThreadgroups:MTLSizeMake((ofw + 7u) / 8u, (ofh + 7u) / 8u, 1u)
            threadsPerThreadgroup:MTLSizeMake(8u, 8u, 1u)];

        if (lvl > 0) {
            [enc setComputePipelineState:impl_->kernels->pso_scale_v5];
            [enc setTexture:impl_->luma_curr[ulvl]     atIndex:0];
            [enc setTexture:previous[ulvl]             atIndex:1];
            [enc setTexture:impl_->of_pong[ulvl]       atIndex:2];
            [enc setTexture:impl_->of_pong[ulvl - 1u]  atIndex:3];
            [enc setBytes:&params length:sizeof(params) atIndex:0];
            [enc setBuffer:impl_->scd_output offset:0 atIndex:1];
            const NSUInteger fw = impl_->of_pong[ulvl - 1u].width;
            const NSUInteger fh = impl_->of_pong[ulvl - 1u].height;
            [enc dispatchThreadgroups:MTLSizeMake((fw + 3u) / 4u, (fh + 3u) / 4u, 1u)
                threadsPerThreadgroup:MTLSizeMake(4u, 4u, 4u)];
        }
    }

    [enc setComputePipelineState:impl_->kernels->pso_export_rg16f];
    [enc setTexture:impl_->of_pong[0] atIndex:0];
    [enc setTexture:impl_->mv_coarse  atIndex:1];
    [enc dispatchThreadgroups:MTLSizeMake((impl_->mv_coarse.width + 7u) / 8u,
                                          (impl_->mv_coarse.height + 7u) / 8u, 1u)
        threadsPerThreadgroup:MTLSizeMake(8u, 8u, 1u)];

    [enc setComputePipelineState:impl_->kernels->pso_upsample_mv];
    [enc setTexture:impl_->mv_coarse atIndex:0];
    [enc setTexture:dst_mv           atIndex:1];
    [enc dispatchThreadgroups:MTLSizeMake((dst_mv.width + 7u) / 8u,
                                          (dst_mv.height + 7u) / 8u, 1u)
        threadsPerThreadgroup:MTLSizeMake(8u, 8u, 1u)];
    [enc endEncoding];

    return {};
}

Result<void> FfxOpticalFlowPipeline::encode_hud_stability(
    id<MTLCommandBuffer> command_buffer,
    id<MTLTexture> prev_color,
    id<MTLTexture> curr_color,
    id<MTLTexture> interp_color,
    id<MTLTexture> out_color,
    const Options& opts) {
    if (!command_buffer || !prev_color || !curr_color || !interp_color || !out_color) {
        return fail(ErrorCode::invalid_argument, "Invalid argument to encode_hud_stability");
    }
    if (!valid_pair(command_buffer.device, impl_->kernels->device, prev_color, curr_color) ||
        !matches_texture(interp_color, curr_color, curr_color.pixelFormat) || !readable(interp_color) ||
        !matches_texture(out_color, curr_color, curr_color.pixelFormat) ||
        out_color == prev_color || out_color == curr_color || out_color == interp_color ||
        !(out_color.usage & MTLTextureUsageShaderWrite)) {
        return fail(ErrorCode::invalid_argument, "HUD stability requires matching inputs and a distinct writable output");
    }

    const HudStabilityParamsGpu hp{
        opts.hud_thin_delta_max, opts.hud_thin_edge_min,
        opts.hud_contrast_floor, opts.hud_ratio_low,
        opts.hud_ratio_high, opts.hud_abs_delta_max, 0u, 0u};

    id<MTLComputeCommandEncoder> enc = [command_buffer computeCommandEncoder];
    [enc setComputePipelineState:impl_->kernels->pso_hud_blend];
    [enc setTexture:prev_color   atIndex:0];
    [enc setTexture:curr_color   atIndex:1];
    [enc setTexture:interp_color atIndex:2];
    [enc setTexture:out_color    atIndex:3];
    [enc setBytes:&hp length:sizeof(hp) atIndex:0];
    [enc dispatchThreadgroups:MTLSizeMake((out_color.width + 15u) / 16u,
                                          (out_color.height + 15u) / 16u, 1u)
        threadsPerThreadgroup:MTLSizeMake(16u, 16u, 1u)];
    [enc endEncoding];
    return {};
}

Result<void> FfxOpticalFlowPipeline::encode_interpolate(
    id<MTLCommandBuffer> command_buffer,
    id<MTLTexture> prev_color,
    id<MTLTexture> curr_color,
    id<MTLTexture> out_color,
    float delta_time,
    bool reset_history,
    const Options& opts,
    std::uint64_t prev_tag,
    std::uint64_t curr_tag) {
    return interpolate(command_buffer, prev_color, curr_color, out_color,
                       delta_time, reset_history, opts, nullptr, prev_tag, curr_tag);
}

Result<void> FfxOpticalFlowPipeline::encode_interpolate_with_game_motion(
    id<MTLCommandBuffer> command_buffer,
    id<MTLTexture> prev_color,
    id<MTLTexture> curr_color,
    const GameMotionInputs& game_inputs,
    id<MTLTexture> out_color,
    float delta_time,
    bool reset_history,
    const Options& opts) {
    return interpolate(command_buffer, prev_color, curr_color, out_color,
                       delta_time, reset_history, opts, &game_inputs, 0, 0);
}

Result<void> FfxOpticalFlowPipeline::interpolate(
    id<MTLCommandBuffer> command_buffer, id<MTLTexture> prev_color, id<MTLTexture> curr_color,
    id<MTLTexture> out_color, float delta_time, bool reset_history, const Options& opts,
    const GameMotionInputs* supplied, std::uint64_t prev_tag, std::uint64_t curr_tag) {
    if (!command_buffer || !prev_color || !curr_color || !out_color) {
        return fail(ErrorCode::invalid_argument, supplied
            ? "Invalid argument to encode_interpolate_with_game_motion"
            : "Invalid argument to encode_interpolate");
    }
    if (!valid_pair(command_buffer.device, impl_->kernels->device, prev_color, curr_color) ||
        !matches_texture(out_color, curr_color, curr_color.pixelFormat) ||
        out_color == prev_color || out_color == curr_color ||
        (!supplied && opts.enable_scd && !std::isfinite(opts.scd_threshold)) ||
        (opts.enable_hud_stability && !(out_color.usage & MTLTextureUsageShaderWrite)) ||
        !std::isfinite(delta_time) || delta_time <= 0.0f) {
        return fail(ErrorCode::invalid_argument, "Invalid interpolation textures or frame interval");
    }
    if (supplied) {
        const bool mv_ok = supplied->motion_texture &&
                           is_valid_motion_format(supplied->motion_texture.pixelFormat) &&
                           valid_2d_texture(supplied->motion_texture, impl_->kernels->device, supplied->motion_texture.pixelFormat) &&
                           readable(supplied->motion_texture);
        const bool dp_ok = supplied->depth_texture &&
                           is_valid_depth_format(supplied->depth_texture.pixelFormat) &&
                           valid_2d_texture(supplied->depth_texture, impl_->kernels->device, supplied->depth_texture.pixelFormat) &&
                           readable(supplied->depth_texture) &&
                           supplied->depth_texture.width == supplied->motion_texture.width &&
                           supplied->depth_texture.height == supplied->motion_texture.height;
        const bool ui_ok = !supplied->ui_texture ||
                           (matches_texture(supplied->ui_texture, curr_color, supplied->ui_texture.pixelFormat) &&
                            readable(supplied->ui_texture));
        if (!mv_ok || !dp_ok || !ui_ok ||
            !std::isfinite(supplied->motion_vector_scale_x) || !std::isfinite(supplied->motion_vector_scale_y) ||
            !std::isfinite(supplied->near_plane) || !std::isfinite(supplied->far_plane) ||
            !std::isfinite(supplied->field_of_view)) {
            return fail(ErrorCode::invalid_argument, "Expected matching game motion, depth and finite camera parameters");
        }
    }

    const auto w = static_cast<std::uint32_t>(curr_color.width);
    const auto h = static_cast<std::uint32_t>(curr_color.height);
    if (auto r = ensure_resources(w, h, curr_color.pixelFormat); !r) return r;

    if (!impl_->kernels->mfx_supported) {
        return fail(ErrorCode::backend_failure, "MTLFXFrameInterpolator is not supported on this device/OS");
    }
    if (@available(macOS 26.0, *)) {
        id<MTLFXFrameInterpolator> fi = nil;
        id<MTLTexture> motion_tex = nil;
        id<MTLTexture> depth_tex = nil;
        float mv_scale_x = 1.0f;
        float mv_scale_y = 1.0f;
        bool do_reset = reset_history;

        if (supplied) {
            impl_->scd_initialized = false;
            impl_->pyramid_cache_valid = false;
            GameInterpolatorKey key{
                static_cast<std::uint32_t>(supplied->motion_texture.width),
                static_cast<std::uint32_t>(supplied->motion_texture.height),
                w, h,
                curr_color.pixelFormat,
                supplied->depth_texture.pixelFormat,
                supplied->motion_texture.pixelFormat,
                supplied->ui_texture ? supplied->ui_texture.pixelFormat : MTLPixelFormatInvalid,
                (__bridge const void*)supplied->scaler};
            if (!impl_->ensure_game_interpolator(key, false)) {
                return fail(ErrorCode::backend_failure, "MTLFXFrameInterpolator failed to initialize for game motion");
            }
            fi = impl_->mfx_game_interpolator;
            motion_tex = supplied->motion_texture;
            depth_tex  = supplied->depth_texture;
            mv_scale_x = supplied->motion_vector_scale_x;
            mv_scale_y = supplied->motion_vector_scale_y;
            do_reset   = reset_history || impl_->reset_game_interpolator;
        } else {
            if (!impl_->mfx_interpolator) {
                impl_->width = 0;
                return fail(ErrorCode::backend_failure, "MTLFXFrameInterpolator failed to initialize");
            }
            if (reset_history) impl_->dummy_depth_initialized = false;
            impl_->encode_dummy_depth_if_needed(command_buffer);

            // Run optical flow up to mv_coarse (no full-res MV upsample needed!).
            const bool do_scd_reset = reset_history || !impl_->scd_initialized;
            if (!opts.enable_scd) {
                id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
                [blit fillBuffer:impl_->scd_output range:NSMakeRange(0, impl_->scd_output.length) value:0];
                [blit endEncoding];
            }
            const bool repeated = (prev_color == curr_color);
            const bool cache_hit = !repeated && !reset_history && impl_->pyramid_cache_valid &&
                                   prev_tag != 0u && prev_tag == impl_->last_curr_tag;
            if (cache_hit) {
                std::swap(impl_->luma_prev, impl_->luma_curr);
                ++impl_->pyramid_cache_hits;
            }
            const auto& previous = repeated ? impl_->luma_curr : impl_->luma_prev;
            if (!cache_hit) impl_->encode_pyramid(command_buffer, prev_color, previous);
            if (do_scd_reset && opts.enable_scd) {
                impl_->encode_scd(command_buffer, previous[0], opts.scd_threshold, true);
            }
            if (!repeated) impl_->encode_pyramid(command_buffer, curr_color, impl_->luma_curr);
            if (opts.enable_scd) {
                impl_->encode_scd(command_buffer, impl_->luma_curr[0], opts.scd_threshold, false);
            }
            impl_->scd_initialized = opts.enable_scd;
            impl_->pyramid_cache_valid = (curr_tag != 0u);
            impl_->last_curr_tag = curr_tag;

            id<MTLComputeCommandEncoder> enc = [command_buffer computeCommandEncoder];
            id<MTLComputePipelineState> compute_pso =
                opts.use_zsad ? impl_->kernels->pso_compute_v5_zsad : impl_->kernels->pso_compute_v5;
            const std::uint32_t use_gpu_scd = opts.enable_scd ? 1u : 0u;
            for (int lvl = static_cast<int>(impl_->num_levels) - 1; lvl >= 0; --lvl) {
                const auto ulvl = static_cast<std::size_t>(lvl);
                const FfxOpticalFlowParamsGpu params{
                    static_cast<std::uint32_t>(lvl), impl_->num_levels, 0u, use_gpu_scd};
                [enc setComputePipelineState:compute_pso];
                [enc setTexture:impl_->luma_curr[ulvl] atIndex:0];
                [enc setTexture:previous[ulvl] atIndex:1];
                [enc setTexture:impl_->of_pong[ulvl] atIndex:2];
                [enc setTexture:impl_->of_ping[ulvl] atIndex:3];
                [enc setBytes:&params length:sizeof(params) atIndex:0];
                [enc setBuffer:impl_->scd_output offset:0 atIndex:1];
                const NSUInteger ofw = impl_->of_ping[ulvl].width;
                const NSUInteger ofh = impl_->of_ping[ulvl].height;
                [enc dispatchThreadgroups:MTLSizeMake(ofw, ofh, 1u)
                    threadsPerThreadgroup:MTLSizeMake(32u, 1u, 1u)];

                [enc setComputePipelineState:impl_->kernels->pso_filter_v5];
                [enc setTexture:impl_->of_ping[ulvl] atIndex:0];
                [enc setTexture:impl_->of_pong[ulvl] atIndex:1];
                [enc dispatchThreadgroups:MTLSizeMake((ofw + 7u) / 8u, (ofh + 7u) / 8u, 1u)
                    threadsPerThreadgroup:MTLSizeMake(8u, 8u, 1u)];

                if (lvl > 0) {
                    [enc setComputePipelineState:impl_->kernels->pso_scale_v5];
                    [enc setTexture:impl_->luma_curr[ulvl] atIndex:0];
                    [enc setTexture:previous[ulvl] atIndex:1];
                    [enc setTexture:impl_->of_pong[ulvl] atIndex:2];
                    [enc setTexture:impl_->of_pong[ulvl - 1u] atIndex:3];
                    [enc setBytes:&params length:sizeof(params) atIndex:0];
                    [enc setBuffer:impl_->scd_output offset:0 atIndex:1];
                    const NSUInteger fw = impl_->of_pong[ulvl - 1u].width;
                    const NSUInteger fh = impl_->of_pong[ulvl - 1u].height;
                    [enc dispatchThreadgroups:MTLSizeMake((fw + 3u) / 4u, (fh + 3u) / 4u, 1u)
                        threadsPerThreadgroup:MTLSizeMake(4u, 4u, 4u)];
                }
            }
            [enc setComputePipelineState:impl_->kernels->pso_export_rg16f];
            [enc setTexture:impl_->of_pong[0] atIndex:0];
            [enc setTexture:impl_->mv_coarse  atIndex:1];
            [enc dispatchThreadgroups:MTLSizeMake((impl_->mv_coarse.width + 7u) / 8u,
                                                  (impl_->mv_coarse.height + 7u) / 8u, 1u)
                threadsPerThreadgroup:MTLSizeMake(8u, 8u, 1u)];
            [enc endEncoding];

            if (repeated) {
                impl_->reset_interpolator = true;
                id<MTLBlitCommandEncoder> copy = [command_buffer blitCommandEncoder];
                if (!copy) return fail(ErrorCode::backend_failure, "Cannot copy repeated frame");
                [copy copyFromTexture:curr_color sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                           sourceSize:MTLSizeMake(w, h, 1) toTexture:out_color destinationSlice:0
                     destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [copy endEncoding];
                return {};
            }

            fi = impl_->mfx_interpolator;
            motion_tex = impl_->mv_coarse;
            depth_tex  = impl_->dummy_depth_coarse;
            // Convert full-res output-pixel displacement to inputWidth/inputHeight units.
            mv_scale_x = static_cast<float>(impl_->mv_coarse.width) / static_cast<float>(w);
            mv_scale_y = static_cast<float>(impl_->mv_coarse.height) / static_cast<float>(h);
            do_reset   = reset_history || impl_->reset_interpolator;
        }

        const bool direct_out = !opts.enable_hud_stability &&
            ((out_color.usage & fi.outputTextureUsage) == fi.outputTextureUsage);
        id<MTLTexture> mfx_dst = direct_out ? out_color : impl_->mfx_intermediate;
        apply_common_mfx_properties(fi, prev_color, curr_color, depth_tex, motion_tex, mfx_dst,
                                    delta_time, mv_scale_x, mv_scale_y, supplied, opts, do_reset, w, h);
        [fi encodeToCommandBuffer:command_buffer];
        if (supplied) impl_->reset_game_interpolator = false;
        else impl_->reset_interpolator = false;

        if (opts.enable_hud_stability) {
            return encode_hud_stability(command_buffer, prev_color, curr_color,
                                        impl_->mfx_intermediate, out_color, opts);
        }
        if (!direct_out) {
            id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
            [blit copyFromTexture:impl_->mfx_intermediate
                      sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(w, h, 1)
                        toTexture:out_color
                 destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
        }
        return {};
    }
    return fail(ErrorCode::backend_failure, "MTLFXFrameInterpolator requires macOS 26.0+");
}

Result<void> FfxOpticalFlowPipeline::encode_interpolate_mtl4(
    id<MTL4CommandBuffer> command_buffer,
    id<MTLTexture> prev_color,
    id<MTLTexture> curr_color,
    id<MTLTexture> out_color,
    float delta_time,
    bool reset_history,
    const Options& opts,
    std::uint64_t prev_tag,
    std::uint64_t curr_tag) {
    return interpolate_mtl4(command_buffer, prev_color, curr_color, out_color,
                            delta_time, reset_history, opts, nullptr, prev_tag, curr_tag);
}

Result<void> FfxOpticalFlowPipeline::encode_interpolate_with_game_motion_mtl4(
    id<MTL4CommandBuffer> command_buffer,
    id<MTLTexture> prev_color,
    id<MTLTexture> curr_color,
    const GameMotionInputs& game_inputs,
    id<MTLTexture> out_color,
    float delta_time,
    bool reset_history,
    const Options& opts) {
    return interpolate_mtl4(command_buffer, prev_color, curr_color, out_color,
                            delta_time, reset_history, opts, &game_inputs, 0, 0);
}

Result<void> FfxOpticalFlowPipeline::interpolate_mtl4(
    id<MTL4CommandBuffer> command_buffer, id<MTLTexture> prev_color, id<MTLTexture> curr_color,
    id<MTLTexture> out_color, float delta_time, bool reset_history, const Options& opts,
    const GameMotionInputs* supplied, std::uint64_t prev_tag, std::uint64_t curr_tag) {
    if (@available(macOS 26.0, *)) {
        if (!command_buffer || !prev_color || !curr_color || !out_color) {
            return fail(ErrorCode::invalid_argument, "Invalid argument to Metal 4 interpolation");
        }
        if (!valid_pair(command_buffer.device, impl_->kernels->device, prev_color, curr_color) ||
            !matches_texture(out_color, curr_color, curr_color.pixelFormat) ||
            out_color == prev_color || out_color == curr_color ||
            (!supplied && opts.enable_scd && !std::isfinite(opts.scd_threshold)) ||
            (opts.enable_hud_stability && !(out_color.usage & MTLTextureUsageShaderWrite)) ||
            !std::isfinite(delta_time) || delta_time <= 0.0f) {
            return fail(ErrorCode::invalid_argument, "Invalid Metal 4 interpolation textures or frame interval");
        }
        if (!impl_->kernels->mfx4_supported || !impl_->mtl4_arg_table || !impl_->mtl4_const_buf) {
            return fail(ErrorCode::backend_failure, "Metal 4 MetalFX interpolation is not supported on this device");
        }
        const auto w = static_cast<std::uint32_t>(curr_color.width);
        const auto h = static_cast<std::uint32_t>(curr_color.height);
        if (auto r = ensure_resources(w, h, curr_color.pixelFormat); !r) return r;

        if (impl_->residency_set) {
            [command_buffer useResidencySet:impl_->residency_set];
        }

        id<MTL4FXFrameInterpolator> fi4 = nil;
        id<MTLTexture> motion_tex = nil;
        id<MTLTexture> depth_tex = nil;
        float mv_scale_x = 1.0f;
        float mv_scale_y = 1.0f;
        bool do_reset = reset_history;

        if (supplied) {
            const bool mv_ok = supplied->motion_texture &&
                               is_valid_motion_format(supplied->motion_texture.pixelFormat) &&
                               valid_2d_texture(supplied->motion_texture, impl_->kernels->device, supplied->motion_texture.pixelFormat) &&
                               readable(supplied->motion_texture);
            const bool dp_ok = supplied->depth_texture &&
                               is_valid_depth_format(supplied->depth_texture.pixelFormat) &&
                               valid_2d_texture(supplied->depth_texture, impl_->kernels->device, supplied->depth_texture.pixelFormat) &&
                               readable(supplied->depth_texture) &&
                               supplied->depth_texture.width == supplied->motion_texture.width &&
                               supplied->depth_texture.height == supplied->motion_texture.height;
            const bool ui_ok = !supplied->ui_texture ||
                               (matches_texture(supplied->ui_texture, curr_color, supplied->ui_texture.pixelFormat) &&
                                readable(supplied->ui_texture));
            if (!mv_ok || !dp_ok || !ui_ok ||
                !std::isfinite(supplied->motion_vector_scale_x) || !std::isfinite(supplied->motion_vector_scale_y) ||
                !std::isfinite(supplied->near_plane) || !std::isfinite(supplied->far_plane) ||
                !std::isfinite(supplied->field_of_view)) {
                return fail(ErrorCode::invalid_argument, "Invalid Metal 4 game motion, depth, UI, or camera parameters");
            }
            impl_->scd_initialized = false;
            impl_->pyramid_cache_valid = false;
            GameInterpolatorKey key{
                static_cast<std::uint32_t>(supplied->motion_texture.width),
                static_cast<std::uint32_t>(supplied->motion_texture.height),
                w, h,
                curr_color.pixelFormat,
                supplied->depth_texture.pixelFormat,
                supplied->motion_texture.pixelFormat,
                supplied->ui_texture ? supplied->ui_texture.pixelFormat : MTLPixelFormatInvalid,
                (__bridge const void*)supplied->scaler};
            if (!impl_->ensure_game_interpolator(key, true)) {
                return fail(ErrorCode::backend_failure, "MTL4FXFrameInterpolator failed to initialize for game motion");
            }
            fi4 = impl_->mfx4_game_interpolator;
            motion_tex = supplied->motion_texture;
            depth_tex  = supplied->depth_texture;
            mv_scale_x = supplied->motion_vector_scale_x;
            mv_scale_y = supplied->motion_vector_scale_y;
            do_reset   = reset_history || impl_->reset_game_interpolator;
        } else {
            if (!impl_->mfx4_interpolator) {
                impl_->width = 0;
                return fail(ErrorCode::backend_failure, "MTL4FXFrameInterpolator failed to initialize");
            }
            id<MTL4ComputeCommandEncoder> enc = [command_buffer computeCommandEncoder];
            if (!enc) return fail(ErrorCode::backend_failure, "Failed to create MTL4ComputeCommandEncoder");
            // Metal 4 inter-CB consumer barrier: guarantee prior committed frame's
            // MetalFX / fused postprocess finishes reading shared scratch textures
            // (`luma_curr`, `of_ping`, `of_pong`, `mv_coarse`, `scd_output`) before
            // this frame overwrites them on the same MTL4CommandQueue.
            [enc barrierAfterQueueStages:(MTLStageDispatch | MTLStageBlit | MTLStageFragment)
                            beforeStages:(MTLStageDispatch | MTLStageBlit)
                       visibilityOptions:MTL4VisibilityOptionDevice];
            if (reset_history) impl_->dummy_depth_initialized = false;
            impl_->encode_dummy_depth_mtl4(enc);
            impl_->encode_optical_flow_core_mtl4(enc, prev_color, curr_color, reset_history,
                                                 opts, prev_tag, curr_tag);
            if (prev_color == curr_color) {
                impl_->reset_interpolator = true;
                [enc copyFromTexture:curr_color toTexture:out_color];
                [enc endEncoding];
                return {};
            }
            // Producer barrier ensuring MetalFX sees finished coarse MVs and depth.
            [enc barrierAfterStages:(MTLStageDispatch | MTLStageBlit)
                  beforeQueueStages:(MTLStageDispatch | MTLStageBlit | MTLStageFragment)
                  visibilityOptions:MTL4VisibilityOptionDevice];
            [enc endEncoding];

            fi4 = impl_->mfx4_interpolator;
            motion_tex = impl_->mv_coarse;
            depth_tex  = impl_->dummy_depth_coarse;
            mv_scale_x = static_cast<float>(impl_->mv_coarse.width) / static_cast<float>(w);
            mv_scale_y = static_cast<float>(impl_->mv_coarse.height) / static_cast<float>(h);
            do_reset   = reset_history || impl_->reset_interpolator;
        }

        const bool direct_out = !opts.enable_hud_stability &&
            ((out_color.usage & fi4.outputTextureUsage) == fi4.outputTextureUsage);
        id<MTLTexture> mfx_dst = direct_out ? out_color : impl_->mfx_intermediate;
        apply_common_mfx_properties(fi4, prev_color, curr_color, depth_tex, motion_tex, mfx_dst,
                                    delta_time, mv_scale_x, mv_scale_y, supplied, opts, do_reset, w, h);
        [fi4 encodeToCommandBuffer:command_buffer];
        if (supplied) impl_->reset_game_interpolator = false;
        else impl_->reset_interpolator = false;

        if (opts.enable_hud_stability || !direct_out) {
            id<MTL4ComputeCommandEncoder> post = [command_buffer computeCommandEncoder];
            if (!post) return fail(ErrorCode::backend_failure, "Failed to create MTL4 post encoder");
            [post barrierAfterQueueStages:(MTLStageDispatch | MTLStageBlit | MTLStageFragment)
                             beforeStages:(MTLStageDispatch | MTLStageBlit)
                        visibilityOptions:MTL4VisibilityOptionDevice];
            if (opts.enable_hud_stability) {
                impl_->encode_hud_stability_mtl4(post, prev_color, curr_color,
                                                 impl_->mfx_intermediate, out_color, opts);
            } else {
                [post copyFromTexture:impl_->mfx_intermediate toTexture:out_color];
            }
            [post endEncoding];
        }
        return {};
    }
    return fail(ErrorCode::backend_failure, "MTL4FXFrameInterpolator requires macOS 26.0+");
}

bool FfxOpticalFlowPipeline::supports_metalfx_interpolator() const noexcept {
    if (@available(macOS 26.0, *)) {
        return impl_->kernels->mfx_supported && (impl_->mfx_interpolator != nil || impl_->width == 0u);
    }
    return false;
}

bool FfxOpticalFlowPipeline::supports_metal4_fx() const noexcept {
    if (@available(macOS 26.0, *)) {
        return impl_->kernels->mfx4_supported && impl_->mtl4_arg_table != nil && impl_->mtl4_const_buf != nil;
    }
    return false;
}

id<MTLBuffer> FfxOpticalFlowPipeline::scd_output_buffer() const noexcept {
    return impl_->scd_output;
}

id<MTLTexture> FfxOpticalFlowPipeline::coarse_motion_texture() const noexcept {
    return impl_->width ? impl_->mv_coarse : nil;
}

id<MTLTexture> FfxOpticalFlowPipeline::fullres_motion_texture() const noexcept {
    return impl_->width ? (impl_->mv_fullres ? impl_->mv_fullres : impl_->mv_coarse) : nil;
}

id<MTLResidencySet> FfxOpticalFlowPipeline::residency_set() const noexcept {
    if (@available(macOS 26.0, *)) {
        return impl_->residency_set;
    }
    return nil;
}

std::uint64_t FfxOpticalFlowPipeline::pyramid_cache_hits() const noexcept {
    return impl_->pyramid_cache_hits;
}

} // namespace framegen::metal::detail
