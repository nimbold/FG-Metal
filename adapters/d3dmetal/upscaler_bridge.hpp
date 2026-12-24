// SPDX-License-Identifier: Apache-2.0
#pragma once

#include <array>
#include <cstdint>
#include <memory>
#include <string>

namespace framegen::adapters::d3dmetal {

enum class UpscalerSourceKind : std::uint8_t {
    unknown = 0,
    fsr2,
    fsr3,
    dlss,
    metalfx_temporal,
};

enum class UpscalerExecutionTier : std::uint8_t {
    tier1_chained_upscale_fg = 0, // MTL[4]FXTemporalScaler -> MTL[4]FXFrameInterpolator
    tier1_game_motion_fg = 1,     // Native-res game MVs + depth + optional UI -> MTL[4]FXFrameInterpolator
    tier2_optical_flow_fallback = 2, // FFX Optical Flow + MetalFX + Fused Postprocess
};

/// Adapter-side handoff contract for games that already expose engine motion
/// vectors, depth, and optional HUD-less/UI color through FSR 2 / DLSS /
/// Streamline proxies (avoiding optical flow and eliminating HUD ghosting).
/// Pure C++ header with zero Objective-C or Metal framework imports.
struct UpscalerFramePacket {
    UpscalerSourceKind source_kind{UpscalerSourceKind::unknown};
    std::uint64_t frame_sequence{};
    std::int64_t timestamp_ns{};
    float delta_time_sec{1.0f / 60.0f};

    std::uint32_t render_width{};
    std::uint32_t render_height{};
    std::uint32_t output_width{};
    std::uint32_t output_height{};

    // Opaque GPU texture handles (id<MTLTexture>) owned by the caller (zero CPU readback).
    void* prev_color_texture{nullptr};
    void* curr_color_texture{nullptr};
    void* hudless_color_texture{nullptr};
    void* motion_vectors_texture{nullptr};
    void* depth_texture{nullptr};
    void* ui_texture{nullptr};

    // Optional producer GPU sync event (id<MTLSharedEvent>) and signal value.
    void* dependency_event{nullptr};
    std::uint64_t dependency_event_value{0};

    float motion_vector_scale_x{1.0f};
    float motion_vector_scale_y{1.0f};
    float jitter_offset_x{0.0f};
    float jitter_offset_y{0.0f};
    float near_plane{0.1f};
    float far_plane{100.0f};
    float field_of_view{60.0f};
    bool depth_reversed{false};
    bool reset_history{false};

    // Optional column-major 4x4 camera matrices (macOS 27+ MetalFX native inputs).
    bool has_camera_matrices{false};
    std::array<float, 16> world_to_view{};
    std::array<float, 16> view_to_clip{};

    [[nodiscard]] bool has_valid_game_motion() const noexcept {
        return (curr_color_texture != nullptr || hudless_color_texture != nullptr) &&
               motion_vectors_texture != nullptr &&
               depth_texture != nullptr &&
               render_width >= 64u &&
               render_height >= 64u;
    }

    [[nodiscard]] bool requires_upscaling() const noexcept {
        return output_width > render_width || output_height > render_height;
    }
};

struct UpscalerBridgeConfig {
    bool use_metal4{true};
    bool prefer_chained_temporal_scaler{true};
    bool fallback_to_optical_flow{true};
    bool hud_protection{true};
    bool use_zsad{false};
};

struct UpscalerSubmitOutput {
    // Borrowed GPU-resident textures valid until the next ring wrap.
    void* upscaled_color_texture{nullptr};
    void* interpolated_texture{nullptr};
    // Borrowed id<MTLSharedEvent> + value signaled upon GPU completion.
    void* completion_event{nullptr};
    std::uint64_t completion_value{0};

    UpscalerExecutionTier tier{UpscalerExecutionTier::tier2_optical_flow_fallback};
    bool ok{false};
    std::string error;
};

struct UpscalerBridgeStats {
    std::uint64_t total_submitted{0};
    std::uint64_t tier1_chained_frames{0};
    std::uint64_t tier1_game_mv_frames{0};
    std::uint64_t tier2_fallback_frames{0};
    bool metal4_active{false};
};

/// Tier 1 / Tier 2 upscaling + frame-generation bridge for D3DMetal, Streamline
/// (`DuolaD/MetalStream`), and FSR/DLSS proxy layers on Apple Silicon.
class UpscalerBridge final {
public:
    ~UpscalerBridge();

    UpscalerBridge(const UpscalerBridge&) = delete;
    UpscalerBridge& operator=(const UpscalerBridge&) = delete;
    UpscalerBridge(UpscalerBridge&&) noexcept;
    UpscalerBridge& operator=(UpscalerBridge&&) noexcept;

    /// Creates a bridge bound to an opaque native `id<MTLDevice>`.
    [[nodiscard]] static std::unique_ptr<UpscalerBridge> create(
        void* native_mtl_device,
        UpscalerBridgeConfig config = {});

    /// Submits a frame packet asynchronously on the GPU (zero CPU readback).
    /// Selects Tier 1 chained `MTL[4]FXTemporalScaler -> MTL[4]FXFrameInterpolator`
    /// when `render_width < output_width` and game MVs/depth are supplied,
    /// Tier 1 native-res game motion when `render == output`, or Tier 2 FFX
    /// Optical Flow fallback when motion/depth inputs are absent.
    [[nodiscard]] UpscalerSubmitOutput submit(const UpscalerFramePacket& packet);

    /// Explicitly waits for an asynchronous submission's completion event
    /// (diagnostic/test helper; production callers compose GPU waits instead).
    bool wait_for_output(const UpscalerSubmitOutput& output, std::uint64_t timeout_ms = 2000) const;

    [[nodiscard]] UpscalerBridgeStats stats() const noexcept;

private:
    struct Impl;
    explicit UpscalerBridge(std::unique_ptr<Impl> impl);
    std::unique_ptr<Impl> impl_;
};

} // namespace framegen::adapters::d3dmetal
