// SPDX-License-Identifier: Apache-2.0
#pragma once

#include <cstdint>

namespace framegen::adapters::d3dmetal {

enum class UpscalerSourceKind : std::uint8_t {
    unknown = 0,
    fsr2,
    fsr3,
    dlss,
    metalfx_temporal,
};

/// Adapter-side handoff contract for games that already expose engine motion
/// vectors, depth, and optional HUD-less color through FSR 2 / DLSS / Streamline
/// proxies (avoiding optical flow and eliminating HUD ghosting).
struct UpscalerFramePacket {
    UpscalerSourceKind source_kind{UpscalerSourceKind::unknown};
    std::uint64_t frame_sequence{};
    std::int64_t timestamp_ns{};
    float delta_time_sec{1.0f / 60.0f};

    std::uint32_t render_width{};
    std::uint32_t render_height{};
    std::uint32_t output_width{};
    std::uint32_t output_height{};

    // Opaque GPU texture handles owned by the caller/adapter (zero CPU readback).
    void* prev_color_texture{nullptr};
    void* curr_color_texture{nullptr};
    void* hudless_color_texture{nullptr};
    void* motion_vectors_texture{nullptr};
    void* depth_texture{nullptr};

    float motion_vector_scale_x{1.0f};
    float motion_vector_scale_y{1.0f};
    float jitter_offset_x{0.0f};
    float jitter_offset_y{0.0f};
    float near_plane{0.1f};
    float far_plane{100.0f};
    float field_of_view{60.0f};
    bool depth_reversed{false};
    bool reset_history{false};

    [[nodiscard]] bool has_valid_game_motion() const noexcept {
        return prev_color_texture != nullptr &&
               curr_color_texture != nullptr &&
               motion_vectors_texture != nullptr &&
               depth_texture != nullptr &&
               render_width >= 64u &&
               render_height >= 64u;
    }
};

} // namespace framegen::adapters::d3dmetal
