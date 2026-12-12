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

bool readable(id<MTLTexture> texture) {
    return texture.usage == MTLTextureUsageUnknown || (texture.usage & MTLTextureUsageShaderRead);
}

bool valid_pair(id<MTLCommandBuffer> cb, id<MTLDevice> device, id<MTLTexture> prev, id<MTLTexture> curr) {
    return cb.device == device && curr.device == device && readable(prev) && readable(curr) &&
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

} // namespace

struct FfxKernels {
    bool mfx_supported{false};
    id<MTLDevice> device{nil};
    id<MTLComputePipelineState> pso_prepare_luma{nil};
    id<MTLComputePipelineState> pso_downsample_2x{nil};
    id<MTLComputePipelineState> pso_scd_hist{nil};
    id<MTLComputePipelineState> pso_scd_div{nil};
    id<MTLComputePipelineState> pso_scd_commit{nil};
    id<MTLComputePipelineState> pso_fill_depth{nil};
    id<MTLComputePipelineState> pso_compute_v5{nil};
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
    id<MTLTexture> dummy_depth{nil};
    id<MTLTexture> mfx_intermediate{nil};

    // Disjoint, aligned regions of one stream-local allocation. The public
    // four-word output remains independent of the private histogram history.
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
    bool dummy_depth_initialized{false};
    id<MTLFXFrameInterpolator> mfx_interpolator API_AVAILABLE(macos(26.0)) {nil};

    void encode_dummy_depth_if_needed(id<MTLCommandBuffer> cb) {
        if (dummy_depth_initialized || !dummy_depth) return;
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setComputePipelineState:kernels->pso_fill_depth];
        [enc setTexture:dummy_depth atIndex:0];
        [enc dispatchThreadgroups:MTLSizeMake((width + 7u) / 8u, (height + 7u) / 8u, 1u)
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
        // The last tile also owns the remainder columns. Each group covers 64.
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
        [enc dispatchThreadgroups:MTLSizeMake(9u, 1u, 1u)
            threadsPerThreadgroup:MTLSizeMake(256u, 1u, 1u)];
        [enc endEncoding];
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
    if (kernels->pso_compute_v5.threadExecutionWidth != 32u) {
        return std::unexpected(Error{ErrorCode::backend_failure, "FFX block search requires 32-lane SIMD groups"});
    }
    if (auto r = make_pso("ffx_of_filter_v5", kernels->pso_filter_v5); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_scale_v5", kernels->pso_scale_v5); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_export_rg16f", kernels->pso_export_rg16f); !r) return std::unexpected(r.error());
    if (auto r = make_pso("ffx_of_upsample_mv_bilinear", kernels->pso_upsample_mv); !r) return std::unexpected(r.error());
    if (auto r = make_pso("fg_hud_stability_blend", kernels->pso_hud_blend); !r) return std::unexpected(r.error());

    if (@available(macOS 26.0, *)) {
        kernels->mfx_supported = [MTLFXFrameInterpolatorDescriptor supportsDevice:device];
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
    impl->scd_output      = [device newBufferWithLength:4u * sizeof(std::uint32_t)
                                                options:MTLResourceStorageModeShared];
    if (!impl->scd_scratch || !impl->scd_output) {
        return std::unexpected(Error{ErrorCode::allocation_failure, "Failed to allocate SCD buffers"});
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

    // Never publish a partial resize as a reusable set of textures.
    impl_->width = 0;
    impl_->luma_prev = {};
    impl_->luma_curr = {};
    impl_->of_ping = {};
    impl_->of_pong = {};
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
    impl_->mv_fullres = make_private_tex(impl_->kernels->device, MTLPixelFormatRG16Float, width, height, rw);
    if (!impl_->mv_coarse || !impl_->mv_fullres) {
        return fail(ErrorCode::allocation_failure, "Failed to allocate motion vector textures");
    }

    if (impl_->kernels->mfx_supported) {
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
            impl_->mfx_interpolator = [desc newFrameInterpolatorWithDevice:impl_->kernels->device];
            if (impl_->mfx_interpolator) {
                impl_->dummy_depth = make_private_tex(
                    impl_->kernels->device, MTLPixelFormatR32Float, width, height,
                    impl_->mfx_interpolator.depthTextureUsage | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
                impl_->dummy_depth_initialized = false;
                impl_->mfx_intermediate = make_private_tex(
                    impl_->kernels->device, color_format, width, height,
                    impl_->mfx_interpolator.outputTextureUsage | MTLTextureUsageShaderRead);
                if (!impl_->dummy_depth || !impl_->mfx_intermediate) {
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
    if (!valid_pair(command_buffer, impl_->kernels->device, prev_color, curr_color) ||
        (opts.enable_scd && !std::isfinite(opts.scd_threshold))) {
        return fail(ErrorCode::invalid_argument, "Optical flow requires matching readable input textures on this device");
    }
    const auto w = static_cast<std::uint32_t>(curr_color.width);
    const auto h = static_cast<std::uint32_t>(curr_color.height);
    if (out_mv_fullres && !matches_texture(out_mv_fullres, curr_color, MTLPixelFormatRG16Float)) {
        return fail(ErrorCode::invalid_argument, "Expected a matching RG16Float motion texture");
    }
    if (auto r = ensure_resources(w, h, curr_color.pixelFormat); !r) return r;

    id<MTLTexture> dst_mv = out_mv_fullres ? out_mv_fullres : impl_->mv_fullres;
    if ((dst_mv.usage & MTLTextureUsageShaderWrite) == 0) {
        return fail(ErrorCode::invalid_argument, "Output motion texture must allow ShaderWrite");
    }
    const bool do_reset = reset_history || !impl_->scd_initialized;
    if (!opts.enable_scd) {
        id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
        [blit fillBuffer:impl_->scd_output range:NSMakeRange(0, impl_->scd_output.length) value:0];
        [blit endEncoding];
    }

    // Alias the pyramid only within this encoding. A recycled texture
    // pointer across submissions says nothing about its current pixels.
    const bool repeated = prev_color == curr_color;
    const auto& previous = repeated ? impl_->luma_curr : impl_->luma_prev;
    impl_->encode_pyramid(command_buffer, prev_color, previous);
    if (do_reset && opts.enable_scd) {
        impl_->encode_scd(command_buffer, previous[0], opts.scd_threshold, true);
    }

    if (!repeated) impl_->encode_pyramid(command_buffer, curr_color, impl_->luma_curr);
    if (opts.enable_scd) {
        impl_->encode_scd(command_buffer, impl_->luma_curr[0], opts.scd_threshold, false);
    }
    impl_->scd_initialized = opts.enable_scd;

    id<MTLComputeCommandEncoder> enc = [command_buffer computeCommandEncoder];
    const std::uint32_t use_gpu_scd = opts.enable_scd ? 1u : 0u;
    for (int lvl = static_cast<int>(impl_->num_levels) - 1; lvl >= 0; --lvl) {
        const auto ulvl = static_cast<std::size_t>(lvl);
        const FfxOpticalFlowParamsGpu params{
            static_cast<std::uint32_t>(lvl), impl_->num_levels, 0u, use_gpu_scd};

        [enc setComputePipelineState:impl_->kernels->pso_compute_v5];
        [enc setTexture:impl_->luma_curr[ulvl] atIndex:0];
        [enc setTexture:previous[ulvl] atIndex:1];
        // Read predictions from the scaled level. The filter writes back
        // only after this dispatch has finished consuming those predictions.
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
            [enc setTexture:previous[ulvl]                   atIndex:1];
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
    if (!valid_pair(command_buffer, impl_->kernels->device, prev_color, curr_color) ||
        !matches_texture(interp_color, curr_color, curr_color.pixelFormat) || !readable(interp_color) ||
        !matches_texture(out_color, curr_color, curr_color.pixelFormat) ||
        out_color == prev_color || out_color == curr_color || out_color == interp_color ||
        !(out_color.usage & MTLTextureUsageShaderWrite)) {
        return fail(ErrorCode::invalid_argument, "HUD stability requires matching inputs and a distinct writable output");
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
    const Options& opts) {
    return interpolate(command_buffer, prev_color, curr_color, out_color, delta_time, reset_history, opts, nullptr);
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
    return interpolate(command_buffer, prev_color, curr_color, out_color, delta_time, reset_history, opts, &game_inputs);
}

Result<void> FfxOpticalFlowPipeline::interpolate(
    id<MTLCommandBuffer> command_buffer, id<MTLTexture> prev_color, id<MTLTexture> curr_color,
    id<MTLTexture> out_color, float delta_time, bool reset_history, const Options& opts,
    const GameMotionInputs* supplied) {
    if (!command_buffer || !prev_color || !curr_color || !out_color) {
        return fail(ErrorCode::invalid_argument, supplied
            ? "Invalid argument to encode_interpolate_with_game_motion"
            : "Invalid argument to encode_interpolate");
    }
    if (!valid_pair(command_buffer, impl_->kernels->device, prev_color, curr_color) ||
        !matches_texture(out_color, curr_color, curr_color.pixelFormat) ||
        out_color == prev_color || out_color == curr_color ||
        (!supplied && opts.enable_scd && !std::isfinite(opts.scd_threshold)) ||
        (opts.enable_hud_stability && !(out_color.usage & MTLTextureUsageShaderWrite)) ||
        !std::isfinite(delta_time) || delta_time <= 0.0f) {
        return fail(ErrorCode::invalid_argument, "Invalid interpolation textures or frame interval");
    }
    if (supplied && (!matches_texture(supplied->motion_texture, curr_color, MTLPixelFormatRG16Float) ||
                     !matches_texture(supplied->depth_texture, curr_color, MTLPixelFormatR32Float) ||
                     !readable(supplied->motion_texture) || !readable(supplied->depth_texture) ||
                     !std::isfinite(supplied->motion_vector_scale_x) || !std::isfinite(supplied->motion_vector_scale_y) ||
                     !std::isfinite(supplied->near_plane) || !std::isfinite(supplied->far_plane) ||
                     !std::isfinite(supplied->field_of_view))) {
        return fail(ErrorCode::invalid_argument, "Expected matching game motion, depth and finite camera parameters");
    }
    const auto w = static_cast<std::uint32_t>(curr_color.width);
    const auto h = static_cast<std::uint32_t>(curr_color.height);
    if (auto r = ensure_resources(w, h, curr_color.pixelFormat); !r) return r;

    if (!impl_->kernels->mfx_supported) {
        return fail(ErrorCode::backend_failure, "MTLFXFrameInterpolator is not supported on this device/OS");
    }
    if (@available(macOS 26.0, *)) {
        if (!impl_->mfx_interpolator) {
            impl_->width = 0; // Retry allocation for the same dimensions on the next call.
            return fail(ErrorCode::backend_failure, "MTLFXFrameInterpolator failed to initialize");
        }
        GameMotionInputs estimated;
        if (supplied) {
            impl_->scd_initialized = false;
        } else {
            if (reset_history) impl_->dummy_depth_initialized = false;
            impl_->encode_dummy_depth_if_needed(command_buffer);
            if (auto r = encode_optical_flow(command_buffer, prev_color, curr_color, nil, reset_history, opts); !r)
                return r;
            // Keep SCD and the public motion field current, but bypass
            // synthesis for a repeated source. MetalFX did not consume this
            // pair, so its temporal state must restart on the next real pair.
            if (prev_color == curr_color) {
                impl_->reset_interpolator = true;
                id<MTLBlitCommandEncoder> copy = [command_buffer blitCommandEncoder];
                if (!copy) return fail(ErrorCode::backend_failure, "Cannot copy repeated frame");
                [copy copyFromTexture:curr_color sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                           sourceSize:MTLSizeMake(w, h, 1) toTexture:out_color destinationSlice:0
                     destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [copy endEncoding];
                return {};
            }
            estimated.motion_texture = impl_->mv_fullres;
            estimated.depth_texture = impl_->dummy_depth;
        }
        const auto& game_inputs = supplied ? *supplied : estimated;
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
        impl_->mfx_interpolator.shouldResetHistory = (reset_history || impl_->reset_interpolator) ? YES : NO;
        [impl_->mfx_interpolator encodeToCommandBuffer:command_buffer];
        impl_->reset_interpolator = false;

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
        return impl_->kernels->mfx_supported && (impl_->mfx_interpolator != nil || impl_->width == 0u);
    }
    return false;
}

id<MTLBuffer> FfxOpticalFlowPipeline::scd_output_buffer() const noexcept {
    return impl_->scd_output;
}

id<MTLTexture> FfxOpticalFlowPipeline::fullres_motion_texture() const noexcept {
    return impl_->width ? impl_->mv_fullres : nil;
}

} // namespace framegen::metal::detail
