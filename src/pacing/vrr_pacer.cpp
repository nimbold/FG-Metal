// SPDX-License-Identifier: Apache-2.0
#include "framegen/vrr_pacer.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <thread>

namespace framegen::pacing {
namespace {

double sanitize_refresh_hz(double hz) noexcept {
    if (!std::isfinite(hz) || hz < 30.0 || hz > 480.0) {
        return 60.0;
    }
    return hz;
}

std::int64_t steady_now_ns() noexcept {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

} // namespace

double compute_auto_vrr_cap_hz(double display_refresh_hz) noexcept {
    const double hz = sanitize_refresh_hz(display_refresh_hz);
    const double margin = std::max(2.0, std::round(hz * 0.035));
    return std::max(30.0, hz - margin);
}

double effective_fps_cap(const VrrPacerConfig& cfg, double display_refresh_hz) noexcept {
    switch (cfg.cap_mode) {
    case FpsCapMode::off:
        return 0.0;
    case FpsCapMode::auto_vrr:
        return compute_auto_vrr_cap_hz(display_refresh_hz);
    case FpsCapMode::explicit_fps:
        return (std::isfinite(cfg.explicit_fps) && cfg.explicit_fps > 0.0) ? cfg.explicit_fps : 0.0;
    }
    return 0.0;
}

VSyncPolicy effective_vsync_policy(const VrrPacerConfig& cfg) noexcept {
    if (cfg.vsync != VSyncPolicy::passthrough) {
        return cfg.vsync;
    }
    if (cfg.cap_mode == FpsCapMode::auto_vrr) {
        return VSyncPolicy::force_on;
    }
    return VSyncPolicy::passthrough;
}

void VrrFramePacer::reset() noexcept {
    has_deadline_ = false;
    has_last_present_ = false;
    next_deadline_ns_ = 0;
    last_present_ns_ = 0;
    ema_period_sec_ = 0.0;
    measured_fps_ = 0.0;
}

std::int64_t VrrFramePacer::compute_wait_deadline_ns(
    std::int64_t now_ns, double target_fps, double multiplier_scale) noexcept {
    if (!std::isfinite(target_fps) || target_fps <= 0.0 ||
        !std::isfinite(multiplier_scale) || multiplier_scale <= 0.0) {
        has_deadline_ = false;
        next_deadline_ns_ = 0;
        return 0;
    }

    const double period_d = (1e9 / target_fps) * multiplier_scale;
    const auto period_ns = static_cast<std::int64_t>(period_d);
    if (period_ns <= 0) {
        has_deadline_ = false;
        next_deadline_ns_ = 0;
        return 0;
    }

    if (!has_deadline_ || now_ns >= next_deadline_ns_ + period_ns) {
        // First frame or hitch recovery: re-anchor cleanly without bursting.
        next_deadline_ns_ = now_ns + period_ns;
        has_deadline_ = true;
        return 0;
    }

    const std::int64_t deadline = next_deadline_ns_;
    next_deadline_ns_ = deadline + period_ns;
    if (now_ns > next_deadline_ns_) {
        next_deadline_ns_ = now_ns + period_ns;
    }
    return (now_ns < deadline) ? deadline : 0;
}

void VrrFramePacer::pace_now(double target_fps, double multiplier_scale,
                              std::int64_t spin_margin_ns) {
    std::int64_t now = steady_now_ns();
    const std::int64_t deadline = compute_wait_deadline_ns(now, target_fps, multiplier_scale);
    if (deadline <= 0 || now >= deadline) {
        return;
    }

    const std::int64_t margin = std::max<std::int64_t>(0, spin_margin_ns);
    while (now + margin < deadline) {
        const std::int64_t sleep_ns = std::min<std::int64_t>((deadline - now) - margin, 50'000'000LL);
        if (sleep_ns >= 200'000LL) {
            std::this_thread::sleep_for(std::chrono::nanoseconds(sleep_ns));
        } else {
            break;
        }
        now = steady_now_ns();
    }
    while (now < deadline) {
        std::this_thread::yield();
        now = steady_now_ns();
    }
}

double VrrFramePacer::record_present_and_get_ema_fps(
    std::int64_t now_ns, double multiplier_scale) noexcept {
    if (has_last_present_ && now_ns > last_present_ns_ &&
        std::isfinite(multiplier_scale) && multiplier_scale > 0.0) {
        const double dt = static_cast<double>(now_ns - last_present_ns_) * 1e-9;
        if (dt >= (1.0 / 500.0) && dt <= 0.5) {
            const double effective_dt = dt / multiplier_scale;
            if (ema_period_sec_ <= 0.0) {
                ema_period_sec_ = effective_dt;
            } else {
                ema_period_sec_ = ema_period_sec_ * 0.85 + effective_dt * 0.15;
            }
            if (ema_period_sec_ > 0.0) {
                measured_fps_ = 1.0 / ema_period_sec_;
            }
        }
    }
    last_present_ns_ = now_ns;
    has_last_present_ = true;
    return measured_fps_;
}

double VrrFramePacer::measured_fps() const noexcept {
    return measured_fps_;
}

} // namespace framegen::pacing
