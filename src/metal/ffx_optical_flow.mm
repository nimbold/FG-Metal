// SPDX-License-Identifier: Apache-2.0
#import "ffx_optical_flow.hpp"

#import <Foundation/Foundation.h>
#import <MetalFX/MetalFX.h>

#include "ffx_optical_flow_shader.hpp"

#include <algorithm>
#include <array>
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
    std::uint32_t reserved0;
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

} // namespace

struct FfxOpticalFlowPipeline::Impl {
    id<MTLDevice> device{nil};
    id<MTLComputePipelineState> pso_prepare_luma{nil};
    id<MTLComputePipelineState> pso_downsample_2x{nil};
    id<MTLComputePipelineState> pso_scd_hist{nil};
    id<MTLComputePipelineState> pso_scd_div{nil};
    id<MTLComputePipelineState> pso_scd_reset_prev{nil};
    id<MTLComputePipelineState> pso_fill_depth{nil};
    id<MTLComputePipelineState> pso_compute_v5{nil};
    id<MTLComputePipelineState> pso_filter_v5{nil};
    id<MTLComputePipelineState> pso_scale_v5{nil};
    id<MTLComputePipelineState> pso_export_rg16f{nil};
    id<MTLComputePipelineState> pso_upsample_mv{nil};
    id<MTLComputePipelineState> pso_hud_blend{nil};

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
    id<MTLTexture> dummy_depth{nil};
    id<MTLTexture> mfx_intermediate{nil};

    id<MTLBuffer> scd_global_hist{nil};
    id<MTLBuffer> scd_prev_hist{nil};
    id<MTLBuffer> scd_temp{nil};
    id<MTLBuffer> scd_output{nil};

    bool mfx_supported{false};
    bool scd_initialized{false};
    bool dummy_depth_initialized{false};
    id<MTLFXFrameInterpolator> mfx_interpolator API_AVAILABLE(macos(26.0)) {nil};

    void encode_scd_reset(id<MTLCommandBuffer> cb) {
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit fillBuffer:scd_global_hist range:NSMakeRange(0, scd_global_hist.length) value:0];
        [blit fillBuffer:scd_temp        range:NSMakeRange(0, scd_temp.length)        value:0];
        [blit fillBuffer:scd_output      range:NSMakeRange(0, scd_output.length)      value:0];
        [blit endEncoding];

        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setComputePipelineState:pso_scd_reset_prev];
        [enc setBuffer:scd_prev_hist offset:0 atIndex:0];
        [enc dispatchThreadgroups:MTLSizeMake((9u * 256u + 63u) / 64u, 1u, 1u)
            threadsPerThreadgroup:MTLSizeMake(64u, 1u, 1u)];
        [enc endEncoding];
        scd_initialized = true;
    }

    void encode_dummy_depth_if_needed(id<MTLCommandBuffer> cb) {
        if (dummy_depth_initialized || !dummy_depth) return;
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setComputePipelineState:pso_fill_depth];
        [enc setTexture:dummy_depth atIndex:0];
        [enc dispatchThreadgroups:MTLSizeMake((width + 7u) / 8u, (height + 7u) / 8u, 1u)
            threadsPerThreadgroup:MTLSizeMake(8u, 8u, 1u)];
        [enc endEncoding];
        dummy_depth_initialized = true;
    }

    void encode_pyramid(id<MTLCommandBuffer> cb, id<MTLTexture> color,
                        const std::array<id<MTLTexture>, 5>& levels) {
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setComputePipelineState:pso_prepare_luma];
        [enc setTexture:color atIndex:0];
        [enc setTexture:levels[0] atIndex:1];
        [enc dispatchThreadgroups:MTLSizeMake((width + 15u) / 16u, (height + 15u) / 16u, 1u)
            threadsPerThreadgroup:MTLSizeMake(8u, 8u, 1u)];

        [enc setComputePipelineState:pso_downsample_2x];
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

    void encode_scd(id<MTLCommandBuffer> cb, id<MTLTexture> luma0, float threshold) {
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit fillBuffer:scd_global_hist range:NSMakeRange(0, scd_global_hist.length) value:0];
        [blit endEncoding];

        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        const std::uint32_t div_x = std::max<std::uint32_t>(width / 3u, 1u);
        const std::uint32_t gx = std::max<std::uint32_t>(((div_x / 4u) + 15u) / 16u, 1u);

        [enc setComputePipelineState:pso_scd_hist];
        [enc setTexture:luma0 atIndex:0];
        [enc setBuffer:scd_global_hist offset:0 atIndex:0];
        [enc dispatchThreadgroups:MTLSizeMake(gx, 1u, 9u)
            threadsPerThreadgroup:MTLSizeMake(16u, 16u, 1u)];

        const FfxScdParamsGpu sp{threshold, 0u, 0u, 0u};
        [enc setComputePipelineState:pso_scd_div];
        [enc setBuffer:scd_global_hist offset:0 atIndex:0];
        [enc setBuffer:scd_prev_hist   offset:0 atIndex:1];
        [enc setBuffer:scd_temp        offset:0 atIndex:2];
        [enc setBuffer:scd_output      offset:0 atIndex:3];
        [enc setBytes:&sp length:sizeof(sp) atIndex:4];
        [enc dispatchThreadgroups:MTLSizeMake(9u, 3u, 1u)
            threadsPerThreadgroup:MTLSizeMake(256u, 1u, 1u)];
        [enc endEncoding];
    }
};

FfxOpticalFlowPipeline::FfxOpticalFlowPipeline(std::unique_ptr<Impl> impl)
    : impl_(std::move(impl)) {}

FfxOpticalFlowPipeline::~FfxOpticalFlowPipeline() = default;

Result<std::unique_ptr<FfxOpticalFlowPipeline>> FfxOpticalFlowPipeline::create(id<MTLDevice> device) {
    if (!device) {
        return std::unexpected(Error{ErrorCode::invalid_argument, "MTLDevice is null"});
    }

    auto impl = std::make_unique<Impl>();
    impl->device = device;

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

    if (auto r = make_pso("ffx_of_prepare_luma", impl->pso_prepare_luma); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_downsample_luma_2x", impl->pso_downsample_2x); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_scd_histogram", impl->pso_scd_hist); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_scd_divergence", impl->pso_scd_div); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_scd_reset_prev_hist", impl->pso_scd_reset_prev); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_fill_depth", impl->pso_fill_depth); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_compute_v5", impl->pso_compute_v5); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_filter_v5", impl->pso_filter_v5); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_scale_v5", impl->pso_scale_v5); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_export_rg16f", impl->pso_export_rg16f); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_upsample_mv_bilinear", impl->pso_upsample_mv); !r) return std::unexpected(r.error());
    if (auto r = make_pso("fg_hud_stability_blend", impl->pso_hud_blend); !r) return std::unexpected(r.error());

    impl->scd_global_hist = [device newBufferWithLength:9u * 256u * sizeof(std::uint32_t)
                                                options:MTLResourceStorageModeShared];
    impl->scd_prev_hist   = [device newBufferWithLength:9u * 256u * sizeof(float)
                                                options:MTLResourceStorageModeShared];
    impl->scd_temp        = [device newBufferWithLength:3u * sizeof(std::uint32_t)
                                                options:MTLResourceStorageModeShared];
    impl->scd_output      = [device newBufferWithLength:4u * sizeof(std::uint32_t)
                                                options:MTLResourceStorageModeShared];
    if (!impl->scd_global_hist || !impl->scd_prev_hist || !impl->scd_temp || !impl->scd_output) {
        return std::unexpected(Error{ErrorCode::allocation_failure, "Failed to allocate SCD buffers"});
    }

    if (@available(macOS 26.0, *)) {
        if ([MTLFXFrameInterpolatorDescriptor class] != nil) {
            impl->mfx_supported = [MTLFXFrameInterpolatorDescriptor supportsDevice:device];
        }
    }

    return std::unique_ptr<FfxOpticalFlowPipeline>(new FfxOpticalFlowPipeline(std::move(impl)));
}

Result<void> FfxOpticalFlowPipeline::ensure_resources(
    std::uint32_t width, std::uint32_t height, MTLPixelFormat color_format) {
    if (width < 64u || height < 64u) {
        return fail(ErrorCode::invalid_argument, "Dimensions must be at least 64x64");
    }
    if (impl_->width == width && impl_->height == height && impl_->color_format == color_format) {
        return {};
    }

    impl_->width = width;
    impl_->height = height;
    impl_->color_format = color_format;
    impl_->num_levels = compute_num_levels(width, height);

    const MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    std::uint32_t lw = width;
    std::uint32_t lh = height;
    for (std::uint32_t l = 0; l < impl_->num_levels; ++l) {
        const std::uint32_t ofw = std::max<std::uint32_t>((lw + 7u) / 8u, 1u);
        const std::uint32_t ofh = std::max<std::uint32_t>((lh + 7u) / 8u, 1u);
        impl_->luma_prev[l] = make_private_tex(impl_->device, MTLPixelFormatR8Uint, lw, lh, rw);
        impl_->luma_curr[l] = make_private_tex(impl_->device, MTLPixelFormatR8Uint, lw, lh, rw);
        impl_->of_ping[l]   = make_private_tex(impl_->device, MTLPixelFormatRG16Sint, ofw, ofh, rw);
        impl_->of_pong[l]   = make_private_tex(impl_->device, MTLPixelFormatRG16Sint, ofw, ofh, rw);
        if (!impl_->luma_prev[l] || !impl_->luma_curr[l] || !impl_->of_ping[l] || !impl_->of_pong[l]) {
            return fail(ErrorCode::allocation_failure, "Failed to allocate optical flow pyramid textures");
        }
        lw = (lw + 1u) / 2u;
        lh = (lh + 1u) / 2u;
    }

    const std::uint32_t mv_w = std::max<std::uint32_t>((width + 7u) / 8u, 1u);
    const std::uint32_t mv_h = std::max<std::uint32_t>((height + 7u) / 8u, 1u);
    impl_->mv_coarse  = make_private_tex(impl_->device, MTLPixelFormatRG16Float, mv_w, mv_h, rw);
    impl_->mv_fullres = make_private_tex(impl_->device, MTLPixelFormatRG16Float, width, height, rw);
    if (!impl_->mv_coarse || !impl_->mv_fullres) {
        return fail(ErrorCode::allocation_failure, "Failed to allocate motion vector textures");
    }

    if (impl_->mfx_supported) {
        if (@available(macOS 26.0, *)) {
            MTLFXFrameInterpolatorDescriptor* desc = [[MTLFXFrameInterpolatorDescriptor alloc] init];
            desc.colorTextureFormat  = color_format;
            desc.outputTextureFormat = color_format;
            desc.depthTextureFormat  = MTLPixelFormatR32Float;
            desc.motionTextureFormat = MTLPixelFormatRG16Float;
            desc.inputWidth  = width;
            desc.inputHeight = height;
            desc.outputWidth  = width;
            desc.outputHeight = height;
            impl_->mfx_interpolator = [desc newFrameInterpolatorWithDevice:impl_->device];
            if (impl_->mfx_interpolator) {
                impl_->dummy_depth = make_private_tex(
                    impl_->device, MTLPixelFormatR32Float, width, height,
                    impl_->mfx_interpolator.depthTextureUsage | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
                impl_->dummy_depth_initialized = false;
                impl_->mfx_intermediate = make_private_tex(
                    impl_->device, color_format, width, height,
                    impl_->mfx_interpolator.outputTextureUsage | MTLTextureUsageShaderRead);
                if (!impl_->dummy_depth || !impl_->mfx_intermediate) {
                    return fail(ErrorCode::allocation_failure, "Failed to allocate MetalFX auxiliary textures");
                }
            }
        }
    }

    impl_->scd_initialized = false;
    return {};
}

Result<void> FfxOpticalFlowPipeline::encode_optical_flow(
    id<MTLCommandBuffer> command_buffer,
    id<MTLTexture> prev_color,
    id<MTLTexture> curr_color,
    id<MTLTexture> out_mv_fullres,
    bool reset_history,
    const Options& opts) {
    if (!command_buffer || !prev_color || !curr_color) {
        return fail(ErrorCode::invalid_argument, "Invalid command buffer or input texture");
    }
    if (prev_color.width != curr_color.width || prev_color.height != curr_color.height) {
        return fail(ErrorCode::invalid_argument, "Input texture dimensions must match");
    }
    const auto w = static_cast<std::uint32_t>(curr_color.width);
    const auto h = static_cast<std::uint32_t>(curr_color.height);
    if (out_mv_fullres && (out_mv_fullres.width != w || out_mv_fullres.height != h)) {
        return fail(ErrorCode::invalid_argument, "Output motion texture dimensions must match input");
    }
    if (auto r = ensure_resources(w, h, curr_color.pixelFormat); !r) return r;

    id<MTLTexture> dst_mv = out_mv_fullres ? out_mv_fullres : impl_->mv_fullres;
    if ((dst_mv.usage & MTLTextureUsageShaderWrite) == 0) {
        return fail(ErrorCode::invalid_argument, "Output motion texture must allow ShaderWrite");
    }
    const bool do_reset = reset_history || !impl_->scd_initialized;
    if (do_reset) {
        impl_->encode_scd_reset(command_buffer);
    }

    impl_->encode_pyramid(command_buffer, prev_color, impl_->luma_prev);
    if (do_reset && opts.enable_scd) {
        impl_->encode_scd(command_buffer, impl_->luma_prev[0], opts.scd_threshold);
    }

    impl_->encode_pyramid(command_buffer, curr_color, impl_->luma_curr);
    if (opts.enable_scd) {
        impl_->encode_scd(command_buffer, impl_->luma_curr[0], opts.scd_threshold);
    }

    id<MTLComputeCommandEncoder> enc = [command_buffer computeCommandEncoder];
    const std::uint32_t use_gpu_scd = opts.enable_scd ? 1u : 0u;
    for (int lvl = static_cast<int>(impl_->num_levels) - 1; lvl >= 0; --lvl) {
        const auto ulvl = static_cast<std::size_t>(lvl);
        const FfxOpticalFlowParamsGpu params{
            static_cast<std::uint32_t>(lvl), impl_->num_levels, 0u, use_gpu_scd};

        [enc setComputePipelineState:impl_->pso_compute_v5];
        [enc setTexture:impl_->luma_curr[ulvl] atIndex:0];
        [enc setTexture:impl_->luma_prev[ulvl] atIndex:1];
        [enc setTexture:impl_->of_ping[ulvl]   atIndex:2];
        [enc setTexture:impl_->of_ping[ulvl]   atIndex:3];
        [enc setBytes:&params length:sizeof(params) atIndex:0];
        [enc setBuffer:impl_->scd_output offset:0 atIndex:1];
        const NSUInteger lw = impl_->luma_curr[ulvl].width;
        const NSUInteger lh = impl_->luma_curr[ulvl].height;
        [enc dispatchThreadgroups:MTLSizeMake((lw + 15u) / 16u, (lh + 15u) / 16u, 1u)
            threadsPerThreadgroup:MTLSizeMake(64u, 1u, 1u)];

        [enc setComputePipelineState:impl_->pso_filter_v5];
        [enc setTexture:impl_->of_ping[ulvl] atIndex:0];
        [enc setTexture:impl_->of_pong[ulvl] atIndex:1];
        const NSUInteger ofw = impl_->of_pong[ulvl].width;
        const NSUInteger ofh = impl_->of_pong[ulvl].height;
        [enc dispatchThreadgroups:MTLSizeMake((ofw + 7u) / 8u, (ofh + 7u) / 8u, 1u)
            threadsPerThreadgroup:MTLSizeMake(8u, 8u, 1u)];

        if (lvl > 0) {
            [enc setComputePipelineState:impl_->pso_scale_v5];
            [enc setTexture:impl_->luma_curr[ulvl]     atIndex:0];
            [enc setTexture:impl_->luma_prev[ulvl]     atIndex:1];
            [enc setTexture:impl_->of_pong[ulvl]       atIndex:2];
            [enc setTexture:impl_->of_ping[ulvl - 1u]  atIndex:3];
            [enc setBytes:&params length:sizeof(params) atIndex:0];
            [enc setBuffer:impl_->scd_output offset:0 atIndex:1];
            const NSUInteger fw = impl_->of_ping[ulvl - 1u].width;
            const NSUInteger fh = impl_->of_ping[ulvl - 1u].height;
            [enc dispatchThreadgroups:MTLSizeMake((fw + 3u) / 4u, (fh + 3u) / 4u, 1u)
                threadsPerThreadgroup:MTLSizeMake(4u, 4u, 4u)];
        }
    }

    [enc setComputePipelineState:impl_->pso_export_rg16f];
    [enc setTexture:impl_->of_pong[0] atIndex:0];
    [enc setTexture:impl_->mv_coarse  atIndex:1];
    [enc dispatchThreadgroups:MTLSizeMake((impl_->mv_coarse.width + 7u) / 8u,
                                          (impl_->mv_coarse.height + 7u) / 8u, 1u)
        threadsPerThreadgroup:MTLSizeMake(8u, 8u, 1u)];

    [enc setComputePipelineState:impl_->pso_upsample_mv];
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
    if ((out_color.usage & MTLTextureUsageShaderWrite) == 0) {
        return fail(ErrorCode::invalid_argument, "Output texture must allow ShaderWrite for HUD stability");
    }

    const HudStabilityParamsGpu hp{
        opts.hud_thin_delta_max,
        opts.hud_thin_edge_min,
        opts.hud_contrast_floor,
        opts.hud_ratio_low,
        opts.hud_ratio_high,
        opts.hud_abs_delta_max,
        0u,
        0u};

    id<MTLComputeCommandEncoder> enc = [command_buffer computeCommandEncoder];
    [enc setComputePipelineState:impl_->pso_hud_blend];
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
    const Options& opts) {
    if (!command_buffer || !prev_color || !curr_color || !out_color) {
        return fail(ErrorCode::invalid_argument, "Invalid argument to encode_interpolate");
    }
    if (prev_color.width != curr_color.width || prev_color.height != curr_color.height ||
        out_color.width != curr_color.width || out_color.height != curr_color.height) {
        return fail(ErrorCode::invalid_argument, "Input and output texture dimensions must match");
    }
    const auto w = static_cast<std::uint32_t>(curr_color.width);
    const auto h = static_cast<std::uint32_t>(curr_color.height);
    if (auto r = ensure_resources(w, h, curr_color.pixelFormat); !r) return r;

    if (!impl_->mfx_supported) {
        return fail(ErrorCode::backend_failure, "MTLFXFrameInterpolator is not supported on this device/OS");
    }
    if (@available(macOS 26.0, *)) {
        if (!impl_->mfx_interpolator) {
            return fail(ErrorCode::backend_failure, "MTLFXFrameInterpolator failed to initialize");
        }
        impl_->encode_dummy_depth_if_needed(command_buffer);
        if (auto r = encode_optical_flow(
                command_buffer, prev_color, curr_color, impl_->mv_fullres, reset_history, opts);
            !r) {
            return r;
        }

        const bool direct_out = !opts.enable_hud_stability &&
            ((out_color.usage & impl_->mfx_interpolator.outputTextureUsage) == impl_->mfx_interpolator.outputTextureUsage);
        id<MTLTexture> mfx_dst = direct_out ? out_color : impl_->mfx_intermediate;
        impl_->mfx_interpolator.prevColorTexture   = prev_color;
        impl_->mfx_interpolator.colorTexture       = curr_color;
        impl_->mfx_interpolator.depthTexture       = impl_->dummy_depth;
        impl_->mfx_interpolator.motionTexture      = impl_->mv_fullres;
        impl_->mfx_interpolator.outputTexture      = mfx_dst;
        impl_->mfx_interpolator.deltaTime          = delta_time;
        impl_->mfx_interpolator.nearPlane          = 0.1f;
        impl_->mfx_interpolator.farPlane           = 100.0f;
        impl_->mfx_interpolator.fieldOfView        = 60.0f;
        impl_->mfx_interpolator.aspectRatio        = static_cast<float>(w) / static_cast<float>(h);
        impl_->mfx_interpolator.motionVectorScaleX = 1.0f;
        impl_->mfx_interpolator.motionVectorScaleY = 1.0f;
        impl_->mfx_interpolator.depthReversed      = NO;
        impl_->mfx_interpolator.shouldResetHistory = reset_history ? YES : NO;
        [impl_->mfx_interpolator encodeToCommandBuffer:command_buffer];

        if (opts.enable_hud_stability) {
            return encode_hud_stability(
                command_buffer, prev_color, curr_color, impl_->mfx_intermediate, out_color, opts);
        }
        if (!direct_out) {
            id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
            [blit copyFromTexture:impl_->mfx_intermediate
                      sourceSlice:0 sourceLevel:0
                     sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(w, h, 1)
                        toTexture:out_color
                 destinationSlice:0 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
        }
        return {};
    }
    return fail(ErrorCode::backend_failure, "MTLFXFrameInterpolator requires macOS 26.0+");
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
    if (!command_buffer || !prev_color || !curr_color || !out_color) {
        return fail(ErrorCode::invalid_argument, "Invalid argument to encode_interpolate_with_game_motion");
    }
    if (prev_color.width != curr_color.width || prev_color.height != curr_color.height ||
        out_color.width != curr_color.width || out_color.height != curr_color.height) {
        return fail(ErrorCode::invalid_argument, "Input and output texture dimensions must match");
    }
    if (!game_inputs.motion_texture || !game_inputs.depth_texture) {
        return fail(ErrorCode::invalid_argument, "GameMotionInputs requires valid motion_texture and depth_texture");
    }
    const auto w = static_cast<std::uint32_t>(curr_color.width);
    const auto h = static_cast<std::uint32_t>(curr_color.height);
    if (auto r = ensure_resources(w, h, curr_color.pixelFormat); !r) return r;

    if (!impl_->mfx_supported) {
        return fail(ErrorCode::backend_failure, "MTLFXFrameInterpolator is not supported on this device/OS");
    }
    if (@available(macOS 26.0, *)) {
        if (!impl_->mfx_interpolator) {
            return fail(ErrorCode::backend_failure, "MTLFXFrameInterpolator failed to initialize");
        }
        const bool direct_out = !opts.enable_hud_stability &&
            ((out_color.usage & impl_->mfx_interpolator.outputTextureUsage) == impl_->mfx_interpolator.outputTextureUsage);
        id<MTLTexture> mfx_dst = direct_out ? out_color : impl_->mfx_intermediate;
        impl_->mfx_interpolator.prevColorTexture   = prev_color;
        impl_->mfx_interpolator.colorTexture       = curr_color;
        impl_->mfx_interpolator.depthTexture       = game_inputs.depth_texture;
        impl_->mfx_interpolator.motionTexture      = game_inputs.motion_texture;
        impl_->mfx_interpolator.outputTexture      = mfx_dst;
        impl_->mfx_interpolator.deltaTime          = delta_time;
        impl_->mfx_interpolator.nearPlane          = game_inputs.near_plane;
        impl_->mfx_interpolator.farPlane           = game_inputs.far_plane;
        impl_->mfx_interpolator.fieldOfView        = game_inputs.field_of_view;
        impl_->mfx_interpolator.aspectRatio        = static_cast<float>(w) / static_cast<float>(h);
        impl_->mfx_interpolator.motionVectorScaleX = game_inputs.motion_vector_scale_x;
        impl_->mfx_interpolator.motionVectorScaleY = game_inputs.motion_vector_scale_y;
        impl_->mfx_interpolator.depthReversed      = game_inputs.depth_reversed ? YES : NO;
        impl_->mfx_interpolator.shouldResetHistory = reset_history ? YES : NO;
        [impl_->mfx_interpolator encodeToCommandBuffer:command_buffer];

        if (opts.enable_hud_stability) {
            return encode_hud_stability(
                command_buffer, prev_color, curr_color, impl_->mfx_intermediate, out_color, opts);
        }
        if (!direct_out) {
            id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
            [blit copyFromTexture:impl_->mfx_intermediate
                      sourceSlice:0 sourceLevel:0
                     sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(w, h, 1)
                        toTexture:out_color
                 destinationSlice:0 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
        }
        return {};
    }
    return fail(ErrorCode::backend_failure, "MTLFXFrameInterpolator requires macOS 26.0+");
}

bool FfxOpticalFlowPipeline::supports_metalfx_interpolator() const noexcept {
    if (@available(macOS 26.0, *)) {
        return impl_->mfx_supported && (impl_->mfx_interpolator != nil || impl_->width == 0u);
    }
    return false;
}

id<MTLBuffer> FfxOpticalFlowPipeline::scd_output_buffer() const noexcept {
    return impl_->scd_output;
}

id<MTLTexture> FfxOpticalFlowPipeline::fullres_motion_texture() const noexcept {
    return impl_->mv_fullres;
}

} // namespace framegen::metal::detail
