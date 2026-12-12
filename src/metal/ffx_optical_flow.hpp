// SPDX-License-Identifier: Apache-2.0
#pragma once

#ifndef __OBJC__
#error "ffx_optical_flow.hpp must be included from Objective-C++"
#endif

#import <Metal/Metal.h>

#include "framegen/result.hpp"

#include <cstdint>
#include <memory>

namespace framegen::metal::detail {

struct FfxKernels;

/// GPU-native coarse-to-fine Optical Flow v5 + Scene Change Detection (MIT FidelityFX)
/// paired with a clean-room separable static HUD stability pass (Apache-2.0) and
/// optional MTLFXFrameInterpolator encoding.
class FfxOpticalFlowPipeline final {
public:
    struct Options {
        bool  enable_scd{true};
        float scd_threshold{0.45f};
        bool  enable_hud_stability{true};
        float hud_thin_delta_max{1.5f / 255.0f};
        float hud_thin_edge_min{0.08f};
        float hud_contrast_floor{0.02f};
        float hud_ratio_low{0.08f};
        float hud_ratio_high{0.25f};
        float hud_abs_delta_max{0.03f};
    };

    [[nodiscard]] static Result<std::unique_ptr<FfxOpticalFlowPipeline>> create(id<MTLDevice> device);

    // Pipeline states are immutable and device-specific. Each stream owns
    // separate SCD buffers, textures and MetalFX interpolation history.
    [[nodiscard]] static Result<std::shared_ptr<const FfxKernels>> compile(id<MTLDevice> device);
    [[nodiscard]] static Result<std::unique_ptr<FfxOpticalFlowPipeline>> create_stream(
        std::shared_ptr<const FfxKernels> kernels);

    ~FfxOpticalFlowPipeline();
    FfxOpticalFlowPipeline(const FfxOpticalFlowPipeline&) = delete;
    FfxOpticalFlowPipeline& operator=(const FfxOpticalFlowPipeline&) = delete;

    [[nodiscard]] Result<void> ensure_resources(
        std::uint32_t width, std::uint32_t height, MTLPixelFormat color_format);

    /// Computes backward motion vectors (curr_color -> prev_color) and writes
    /// upsampled RG16Float full-resolution vectors to `out_mv_fullres` (or the
    /// internal `fullres_motion_texture()` if `out_mv_fullres` is nil).
    [[nodiscard]] Result<void> encode_optical_flow(
        id<MTLCommandBuffer> command_buffer,
        id<MTLTexture> prev_color,
        id<MTLTexture> curr_color,
        id<MTLTexture> out_mv_fullres,
        bool reset_history,
        const Options& opts);

    /// Applies the separable 1x5 + 5x1 static HUD & thin-stroke protection blend.
    [[nodiscard]] Result<void> encode_hud_stability(
        id<MTLCommandBuffer> command_buffer,
        id<MTLTexture> prev_color,
        id<MTLTexture> curr_color,
        id<MTLTexture> interp_color,
        id<MTLTexture> out_color,
        const Options& opts);

    struct GameMotionInputs {
        id<MTLTexture> motion_texture{nil};
        id<MTLTexture> depth_texture{nil};
        float motion_vector_scale_x{1.0f};
        float motion_vector_scale_y{1.0f};
        float near_plane{0.1f};
        float far_plane{100.0f};
        float field_of_view{60.0f};
        bool  depth_reversed{false};
    };

    /// End-to-end GPU interpolation: Optical Flow (+ SCD) -> MTLFXFrameInterpolator -> HUD stability.
    [[nodiscard]] Result<void> encode_interpolate(
        id<MTLCommandBuffer> command_buffer,
        id<MTLTexture> prev_color,
        id<MTLTexture> curr_color,
        id<MTLTexture> out_color,
        float delta_time,
        bool reset_history,
        const Options& opts);

    /// GPU interpolation using game/upscaler-supplied motion vectors and depth
    /// (skips optical flow completely), with optional HUD stability blend.
    [[nodiscard]] Result<void> encode_interpolate_with_game_motion(
        id<MTLCommandBuffer> command_buffer,
        id<MTLTexture> prev_color,
        id<MTLTexture> curr_color,
        const GameMotionInputs& game_inputs,
        id<MTLTexture> out_color,
        float delta_time,
        bool reset_history,
        const Options& opts);

    [[nodiscard]] bool supports_metalfx_interpolator() const noexcept;
    [[nodiscard]] id<MTLBuffer> scd_output_buffer() const noexcept;
    [[nodiscard]] id<MTLTexture> fullres_motion_texture() const noexcept;

private:
    Result<void> interpolate(id<MTLCommandBuffer> command_buffer, id<MTLTexture> prev_color,
                             id<MTLTexture> curr_color, id<MTLTexture> out_color,
                             float delta_time, bool reset_history, const Options& opts,
                             const GameMotionInputs* supplied);

    struct Impl;
    explicit FfxOpticalFlowPipeline(std::unique_ptr<Impl> impl);
    std::unique_ptr<Impl> impl_;
};

} // namespace framegen::metal::detail
