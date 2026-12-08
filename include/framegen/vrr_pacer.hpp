// SPDX-License-Identifier: Apache-2.0
#pragma once

#include <cstdint>

namespace framegen::pacing {

enum class VSyncPolicy : std::uint8_t {
    passthrough,
    force_on,
    force_off,
};

enum class FpsCapMode : std::uint8_t {
    off,
    auto_vrr,
    explicit_fps,
};

struct VrrPacerConfig {
    VSyncPolicy vsync{VSyncPolicy::passthrough};
    FpsCapMode cap_mode{FpsCapMode::off};
    double explicit_fps{0.0};
    std::int64_t spin_margin_ns{1'200'000};
};

/// Computes a VRR-safe FPS cap just below `display_refresh_hz`
/// (e.g., 60 -> 58, 120 -> 116, 144 -> 139, 240 -> 232).
[[nodiscard]] double compute_auto_vrr_cap_hz(double display_refresh_hz) noexcept;

/// Returns the effective FPS cap (> 0) or 0.0 when uncapped.
[[nodiscard]] double effective_fps_cap(const VrrPacerConfig& cfg, double display_refresh_hz) noexcept;

/// Resolves the effective VSync policy (Auto-VRR engages VSync when capped).
[[nodiscard]] VSyncPolicy effective_vsync_policy(const VrrPacerConfig& cfg) noexcept;

/// Pure C++23 frame pacer with hitch-safe deadline re-anchoring, hybrid
/// sleep/yield tail, and EMA present-rate tracking.
class VrrFramePacer final {
public:
    void reset() noexcept;

    /// Computes the next wait deadline in nanoseconds given `now_ns`.
    /// Returns 0 when no wait is needed (uncapped, first frame, or hitch recovery).
    [[nodiscard]] std::int64_t compute_wait_deadline_ns(
        std::int64_t now_ns, double target_fps, double multiplier_scale = 1.0) noexcept;

    /// Blocks using std::this_thread::sleep_for + std::this_thread::yield until
    /// the computed deadline for `target_fps` / `multiplier_scale`.
    void pace_now(double target_fps, double multiplier_scale = 1.0,
                  std::int64_t spin_margin_ns = 1'200'000);

    /// Records a presentation timestamp and updates the EMA measured FPS.
    double record_present_and_get_ema_fps(std::int64_t now_ns, double multiplier_scale = 1.0) noexcept;

    [[nodiscard]] double measured_fps() const noexcept;

private:
    bool has_deadline_{false};
    bool has_last_present_{false};
    std::int64_t next_deadline_ns_{0};
    std::int64_t last_present_ns_{0};
    double ema_period_sec_{0.0};
    double measured_fps_{0.0};
};

} // namespace framegen::pacing
