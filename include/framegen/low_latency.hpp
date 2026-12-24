// SPDX-License-Identifier: Apache-2.0
// Low-Latency Queue-Drain & Reflex/Anti-Lag-2 Equivalent Pacing Controller.
//
// Incorporates vendor-agnostic render-queue draining concepts from Apache-2.0
// LatencyFleX (ishitatsuyuki/LatencyFleX) and frame-generation-aware marker
// semantics from MIT AMD Anti-Lag 2 SDK (GPUOpen-LibrariesAndSDKs/AntiLag2-SDK).
#pragma once

#include <array>
#include <condition_variable>
#include <cstdint>
#include <mutex>

namespace framegen::pacing {

enum class LowLatencyMode : std::uint8_t {
    off = 0,
    on = 1,            // Keep CPU-to-GPU render queue depth <= 1
    on_plus_boost = 2, // Tighter queue drain + minimal wake tail for lowest input lag
};

enum class LatencyMarkerKind : std::uint8_t {
    simulation_start = 0,
    simulation_end = 1,
    render_submit_start = 2,
    render_submit_end = 3,
    present_start = 4,
    present_end = 5,
    input_sample = 6,
    fg_interpolated_present = 7,
};

struct LowLatencyConfig {
    LowLatencyMode mode{LowLatencyMode::on};
    bool fg_active{false};
    double fg_multiplier{2.0};
    double display_refresh_hz{60.0};
    double explicit_fps_cap{0.0}; // 0 = auto VRR cap when FG active, uncapped otherwise
    std::int64_t spin_margin_ns{200'000};
};

struct LowLatencyTelemetry {
    std::uint64_t frames_paced{0};
    std::uint64_t queue_drain_events{0};
    std::int64_t estimated_render_queue_ns{0};
    std::int64_t last_sleep_ns{0};
    std::int64_t gpu_frame_time_ema_ns{0};
    std::int64_t fg_gpu_time_ema_ns{0};
    std::int64_t cpu_prep_time_ema_ns{0};
    std::int64_t target_frame_period_ns{0};
    std::int64_t sim_to_present_p50_ns{0};
    std::int64_t sim_to_present_p95_ns{0};
    double effective_source_cap_hz{0.0};
};

/// Thread-safe, renderer-independent low-latency render-queue drain controller.
///
/// Works in two modes seamlessly:
///   1. Automatic (no game cooperation): driven by Metal/DXGI submit + GPU
///      completion timestamps (GPUStartTime / GPUEndTime / FG GPU time).
///   2. Cooperative (Tier 1 Reflex / Anti-Lag 2 / LatencyFleX Wine shim):
///      driven by explicit game `simulation_start` / `render_submit` / `present`
///      markers and `sleep_before_frame_start()` invoked before input sampling.
class LowLatencyController final {
public:
    explicit LowLatencyController(LowLatencyConfig config = {}) noexcept;

    void set_config(const LowLatencyConfig& config) noexcept;
    [[nodiscard]] LowLatencyConfig config() const noexcept;
    void reset() noexcept;

    /// Records a Reflex / Anti-Lag 2 lifecycle marker in monotonic nanoseconds.
    void note_marker(std::uint64_t frame_id, LatencyMarkerKind kind, std::int64_t timestamp_ns) noexcept;

    /// Records CPU submission of a game frame (convenience wrapper over markers).
    void note_frame_submitted(std::uint64_t frame_id, std::int64_t submit_ns) noexcept;

    /// Records actual hardware GPU start/end timestamps for a game frame and
    /// optional MetalFX frame-generation GPU execution duration.
    void note_gpu_completed(std::uint64_t frame_id,
                            std::int64_t gpu_start_ns,
                            std::int64_t gpu_end_ns,
                            std::int64_t fg_gpu_ns = 0) noexcept;

    /// Records hardware GPU execution duration for an interpolated frame
    /// independently of game-frame timestamps (avoids polluting game GPU/queue
    /// EMAs when FG completes asynchronously on a separate queue).
    void note_fg_gpu_completed(std::int64_t fg_gpu_ns) noexcept;

    /// Records the actual display-visible presentation timestamp for a game frame.
    void note_frame_presented(std::uint64_t frame_id, std::int64_t presented_ns) noexcept;

    /// Computes the optimal just-in-time pre-frame sleep duration (in ns)
    /// so the CPU starts the next frame just in time before GPU completion,
    /// keeping the render queue drained (depth <= 1) while preserving FPS and
    /// reserving MetalFX GPU headroom.
    [[nodiscard]] std::int64_t compute_pre_frame_sleep_ns(std::int64_t now_ns) noexcept;

    /// Performs an interruptible hybrid sleep + spin tail before frame start.
    /// Returns the actual duration waited in nanoseconds.
    std::int64_t sleep_before_frame_start();

    [[nodiscard]] LowLatencyTelemetry telemetry() const noexcept;

private:
    struct FrameSlot {
        std::uint64_t frame_id{0};
        std::int64_t sim_start_ns{0};
        std::int64_t submit_ns{0};
        bool has_sim_start{false};
        bool has_submit{false};
    };

    static constexpr std::size_t kFrameRingSize = 16;
    static constexpr std::size_t kLatencyHistorySize = 128;

    FrameSlot* slot_for_locked(std::uint64_t frame_id) noexcept;
    [[nodiscard]] const FrameSlot* find_slot_locked(std::uint64_t frame_id) const noexcept;
    [[nodiscard]] std::int64_t compute_target_period_locked() const noexcept;
    [[nodiscard]] std::int64_t compute_sleep_locked(std::int64_t now_ns) noexcept;

    mutable std::mutex mutex_;
    std::condition_variable wake_cv_;
    LowLatencyConfig config_{};
    std::array<FrameSlot, kFrameRingSize> ring_{};

    // Adaptive smoothing filter state (LatencyFleX-inspired ~0.2s convergence).
    double gpu_exec_ema_ns_{0.0};
    double fg_gpu_ema_ns_{0.0};
    double gpu_queue_wait_ema_ns_{0.0};
    double cpu_prep_ema_ns_{0.0};
    std::int64_t last_frame_anchor_ns_{0};
    std::int64_t last_sleep_ns_{0};
    std::uint64_t frames_paced_{0};
    std::uint64_t queue_drain_events_{0};
    std::uint64_t config_generation_{0};

    std::array<std::int64_t, kLatencyHistorySize> sim_to_present_samples_{};
    std::size_t sample_head_{0};
    std::size_t sample_count_{0};
    mutable std::int64_t cached_p50_ns_{0};
    mutable std::int64_t cached_p95_ns_{0};
    mutable bool latency_stats_dirty_{false};
};

} // namespace framegen::pacing
