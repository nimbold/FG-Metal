// SPDX-License-Identifier: Apache-2.0
#pragma once

#ifndef __OBJC__
#error "ffx_optical_flow.hpp must be included from Objective-C++"
#endif

#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <simd/simd.h>

#include "framegen/result.hpp"

#include <cstdint>
#include <memory>

namespace framegen::metal::detail {

struct FfxKernels;

/// GPU-native coarse-to-fine Optical Flow v5 (+ optional ZSAD) & Scene Change
/// Detection (MIT FidelityFX) paired with clean-room Apache-2.0 HUD stability
/// and Apple MetalFX (Metal 3 & Metal 4) frame interpolation.
class FfxOpticalFlowPipeline final {
public:
    struct ContentRect {
        std::uint32_t offset_x{0};
        std::uint32_t offset_y{0};
        std::uint32_t width{0};   // 0 = full texture width
        std::uint32_t height{0};  // 0 = full texture height
    };

    struct Options {
        bool  enable_scd{true};
        float scd_threshold{0.45f};
        bool  enable_hud_stability{true};
        bool  use_zsad{false};
        float hud_thin_delta_max{1.5f / 255.0f};
        float hud_thin_edge_min{0.08f};
        float hud_contrast_floor{0.02f};
        float hud_ratio_low{0.08f};
        float hud_ratio_high{0.25f};
        float hud_abs_delta_max{0.03f};
        ContentRect content_rect{};
    };

    struct GameMotionInputs {
        id<MTLTexture> motion_texture{nil};
        id<MTLTexture> depth_texture{nil};
        id<MTLTexture> ui_texture{nil};
        bool  ui_texture_composited{false};
        float motion_vector_scale_x{1.0f};
        float motion_vector_scale_y{1.0f};
        float jitter_offset_x{0.0f};
        float jitter_offset_y{0.0f};
        float near_plane{0.1f};
        float far_plane{100.0f};
        float field_of_view{60.0f};
        bool  depth_reversed{false};
        bool  has_camera_matrices{false};
        simd_float4x4 world_to_view_matrix{matrix_identity_float4x4};
        simd_float4x4 view_to_clip_matrix{matrix_identity_float4x4};
        // Optional MetalFX temporal/denoised scaler chained into interpolation.
        id<MTLFXFrameInterpolatableScaler> scaler{nil};
    };

    [[nodiscard]] static Result<std::unique_ptr<FfxOpticalFlowPipeline>> create(id<MTLDevice> device);

    // Pipeline states are immutable and device-specific. Each stream owns
    // separate SCD buffers, textures, residency sets, and MetalFX history.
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
    /// Passing monotonic `prev_tag` / `curr_tag` enables temporal luma-pyramid
    /// reuse across consecutive pairs (halving pyramid GPU cost).
    [[nodiscard]] Result<void> encode_optical_flow(
        id<MTLCommandBuffer> command_buffer,
        id<MTLTexture> prev_color,
        id<MTLTexture> curr_color,
        id<MTLTexture> out_mv_fullres,
        bool reset_history,
        const Options& opts,
        std::uint64_t prev_tag = 0,
        std::uint64_t curr_tag = 0);

    /// Applies the separable 1x5 + 5x1 static HUD & thin-stroke protection blend.
    [[nodiscard]] Result<void> encode_hud_stability(
        id<MTLCommandBuffer> command_buffer,
        id<MTLTexture> prev_color,
        id<MTLTexture> curr_color,
        id<MTLTexture> interp_color,
        id<MTLTexture> out_color,
        const Options& opts);

    /// End-to-end Metal 3 GPU interpolation:
    ///   Cached-pyramid Optical Flow (+ SCD) -> native 1/8-res MV MTLFXFrameInterpolator -> optional HUD stability.
    [[nodiscard]] Result<void> encode_interpolate(
        id<MTLCommandBuffer> command_buffer,
        id<MTLTexture> prev_color,
        id<MTLTexture> curr_color,
        id<MTLTexture> out_color,
        float delta_time,
        bool reset_history,
        const Options& opts,
        std::uint64_t prev_tag = 0,
        std::uint64_t curr_tag = 0);

    /// Metal 3 GPU interpolation using game/upscaler-supplied motion vectors,
    /// depth, optional UI texture, camera matrices, and optional chained scaler
    /// (skips optical flow completely).
    [[nodiscard]] Result<void> encode_interpolate_with_game_motion(
        id<MTLCommandBuffer> command_buffer,
        id<MTLTexture> prev_color,
        id<MTLTexture> curr_color,
        const GameMotionInputs& game_inputs,
        id<MTLTexture> out_color,
        float delta_time,
        bool reset_history,
        const Options& opts);

    /// End-to-end Metal 4 GPU interpolation (macOS 26.0+):
    ///   Uses MTL4ComputeCommandEncoder, MTL4ArgumentTable, MTLResidencySet,
    ///   and MTL4FXFrameInterpolator directly on `command_buffer`.
    [[nodiscard]] Result<void> encode_interpolate_mtl4(
        id<MTL4CommandBuffer> command_buffer,
        id<MTLTexture> prev_color,
        id<MTLTexture> curr_color,
        id<MTLTexture> out_color,
        float delta_time,
        bool reset_history,
        const Options& opts,
        std::uint64_t prev_tag = 0,
        std::uint64_t curr_tag = 0) API_AVAILABLE(macos(26.0));

    /// Metal 4 GPU interpolation using Tier 1 game motion vectors / depth / UI / scaler.
    [[nodiscard]] Result<void> encode_interpolate_with_game_motion_mtl4(
        id<MTL4CommandBuffer> command_buffer,
        id<MTLTexture> prev_color,
        id<MTLTexture> curr_color,
        const GameMotionInputs& game_inputs,
        id<MTLTexture> out_color,
        float delta_time,
        bool reset_history,
        const Options& opts) API_AVAILABLE(macos(26.0));

    [[nodiscard]] bool supports_metalfx_interpolator() const noexcept;
    [[nodiscard]] bool supports_metal4_fx() const noexcept;
    [[nodiscard]] id<MTLBuffer> scd_output_buffer() const noexcept;
    [[nodiscard]] id<MTLTexture> coarse_motion_texture() const noexcept;
    [[nodiscard]] id<MTLTexture> fullres_motion_texture() const noexcept;
    [[nodiscard]] id<MTLResidencySet> residency_set() const noexcept API_AVAILABLE(macos(26.0));
    [[nodiscard]] id<MTL4FXFrameInterpolator> active_mfx4_interpolator(bool game_motion) const noexcept API_AVAILABLE(macos(26.0));
    [[nodiscard]] std::uint64_t pyramid_cache_hits() const noexcept;

private:
    Result<void> interpolate(id<MTLCommandBuffer> command_buffer, id<MTLTexture> prev_color,
                             id<MTLTexture> curr_color, id<MTLTexture> out_color,
                             float delta_time, bool reset_history, const Options& opts,
                             const GameMotionInputs* supplied,
                             std::uint64_t prev_tag, std::uint64_t curr_tag);

    Result<void> interpolate_mtl4(id<MTL4CommandBuffer> command_buffer, id<MTLTexture> prev_color,
                                  id<MTLTexture> curr_color, id<MTLTexture> out_color,
                                  float delta_time, bool reset_history, const Options& opts,
                                  const GameMotionInputs* supplied,
                                  std::uint64_t prev_tag, std::uint64_t curr_tag) API_AVAILABLE(macos(26.0));

    struct Impl;
    explicit FfxOpticalFlowPipeline(std::unique_ptr<Impl> impl);
    std::unique_ptr<Impl> impl_;
};

} // namespace framegen::metal::detail
