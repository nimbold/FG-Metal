// SPDX-License-Identifier: Apache-2.0
#include "framegen/vrr_pacer.hpp"

#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <limits>

namespace {

using framegen::pacing::FpsCapMode;
using framegen::pacing::VrrFramePacer;
using framegen::pacing::VrrPacerConfig;
using framegen::pacing::VSyncPolicy;
using framegen::pacing::compute_auto_vrr_cap_hz;
using framegen::pacing::effective_fps_cap;
using framegen::pacing::effective_vsync_policy;

bool approx(double a, double b, double tol = 1e-6) {
    return std::fabs(a - b) <= tol;
}

} // namespace

int main() {
    // Test 1: Auto-VRR cap calculations
    if (!approx(compute_auto_vrr_cap_hz(60.0), 58.0) ||
        !approx(compute_auto_vrr_cap_hz(120.0), 116.0) ||
        !approx(compute_auto_vrr_cap_hz(144.0), 139.0) ||
        !approx(compute_auto_vrr_cap_hz(240.0), 232.0) ||
        !approx(compute_auto_vrr_cap_hz(0.0), 58.0) ||
        !approx(compute_auto_vrr_cap_hz(-10.0), 58.0) ||
        !approx(compute_auto_vrr_cap_hz(1000.0), 58.0)) {
        std::fprintf(stderr, "FAIL: Test 1 compute_auto_vrr_cap_hz\n");
        return 1;
    }
    std::printf("PASS: Test 1 (compute_auto_vrr_cap_hz)\n");

    // Test 2: Policy & cap resolution
    {
        VrrPacerConfig off{};
        if (!approx(effective_fps_cap(off, 120.0), 0.0) ||
            effective_vsync_policy(off) != VSyncPolicy::passthrough) {
            std::fprintf(stderr, "FAIL: Test 2 off\n");
            return 1;
        }
        VrrPacerConfig vrr{VSyncPolicy::passthrough, FpsCapMode::auto_vrr, 0.0};
        if (!approx(effective_fps_cap(vrr, 120.0), 116.0) ||
            effective_vsync_policy(vrr) != VSyncPolicy::force_on) {
            std::fprintf(stderr, "FAIL: Test 2 auto_vrr\n");
            return 1;
        }
        VrrPacerConfig vrr_force_off{VSyncPolicy::force_off, FpsCapMode::auto_vrr, 0.0};
        if (effective_vsync_policy(vrr_force_off) != VSyncPolicy::force_off) {
            std::fprintf(stderr, "FAIL: Test 2 force_off override\n");
            return 1;
        }
        VrrPacerConfig exp_cfg{VSyncPolicy::force_on, FpsCapMode::explicit_fps, 90.0};
        if (!approx(effective_fps_cap(exp_cfg, 120.0), 90.0) ||
            effective_vsync_policy(exp_cfg) != VSyncPolicy::force_on) {
            std::fprintf(stderr, "FAIL: Test 2 explicit_fps\n");
            return 1;
        }
    }
    std::printf("PASS: Test 2 (effective_fps_cap & effective_vsync_policy)\n");

    // Test 3: Deterministic compute_wait_deadline_ns (steady, hitch recovery, reset, multiplier_scale)
    {
        VrrFramePacer pacer;
        const std::int64_t period_60 = 16'666'666LL;
        std::int64_t t = 1'000'000'000LL;

        // First frame anchors cleanly, returns 0
        if (pacer.compute_wait_deadline_ns(t, 60.0) != 0) {
            std::fprintf(stderr, "FAIL: Test 3 first frame\n");
            return 1;
        }
        // Second frame arrives 5 ms later -> waits until t + period_60
        const std::int64_t d1 = pacer.compute_wait_deadline_ns(t + 5'000'000LL, 60.0);
        if (d1 != t + period_60) {
            std::fprintf(stderr, "FAIL: Test 3 steady deadline\n");
            return 1;
        }
        // 200 ms hitch -> must re-anchor cleanly (return 0, no burst)
        if (pacer.compute_wait_deadline_ns(t + 200'000'000LL, 60.0) != 0) {
            std::fprintf(stderr, "FAIL: Test 3 hitch recovery\n");
            return 1;
        }
        pacer.reset();
        (void)pacer.compute_wait_deadline_ns(t, 60.0);
        const auto stalled = t + 2 * period_60 - 1;
        if (pacer.compute_wait_deadline_ns(stalled, 60.0) != 0 ||
            pacer.compute_wait_deadline_ns(stalled + 1, 60.0) != stalled + period_60 ||
            pacer.compute_wait_deadline_ns(stalled + period_60, 120.0) != stalled + period_60 + period_60 / 2 ||
            pacer.compute_wait_deadline_ns(stalled + period_60 + period_60 / 2, 60.0) !=
                stalled + 2 * period_60 + period_60 / 2 ||
            pacer.compute_wait_deadline_ns(t, 120.0) != 0 ||
            pacer.compute_wait_deadline_ns(t, std::numeric_limits<double>::min()) != 0 ||
            pacer.compute_wait_deadline_ns(INT64_MAX - 1, 60.0) != 0 ||
            pacer.compute_wait_deadline_ns(INT64_MIN, 60.0) != 0) {
            std::fprintf(stderr, "FAIL: Test 3 deadline recovery or cap transition\n");
            return 1;
        }
        // Multiplier scale 1.5 at 60 fps -> 25 ms period
        pacer.reset();
        (void)pacer.compute_wait_deadline_ns(t, 60.0, 1.5);
        const std::int64_t d_scaled = pacer.compute_wait_deadline_ns(t + 5'000'000LL, 60.0, 1.5);
        if (d_scaled != t + 25'000'000LL) {
            std::fprintf(stderr, "FAIL: Test 3 multiplier_scale=1.5\n");
            return 1;
        }
        // target_fps=0 resets
        if (pacer.compute_wait_deadline_ns(t + 10'000'000LL, 0.0) != 0) {
            std::fprintf(stderr, "FAIL: Test 3 uncapped reset\n");
            return 1;
        }
        // Negative / zero timestamps work cleanly without sentinel collision
        pacer.reset();
        if (pacer.compute_wait_deadline_ns(-16'666'666LL, 60.0) != 0) {
            std::fprintf(stderr, "FAIL: Test 3 negative first timestamp\n");
            return 1;
        }
        if (pacer.compute_wait_deadline_ns(-10'000'000LL, 60.0) != 0) {
            std::fprintf(stderr, "FAIL: Test 3 negative->zero deadline\n");
            return 1;
        }
        if (pacer.compute_wait_deadline_ns(5'000'000LL, 60.0) != 16'666'666LL) {
            std::fprintf(stderr, "FAIL: Test 3 post-zero deadline\n");
            return 1;
        }
    }
    std::printf("PASS: Test 3 (deterministic deadlines & hitch recovery)\n");

    // Test 4: EMA FPS convergence
    {
        VrrFramePacer pacer;
        std::int64_t t = 1'000'000'000LL;
        for (int i = 0; i < 40; ++i) {
            pacer.record_present_and_get_ema_fps(t + static_cast<std::int64_t>(i) * 16'666'667LL);
        }
        if (std::fabs(pacer.measured_fps() - 60.0) > 0.5) {
            std::fprintf(stderr, "FAIL: Test 4 60Hz EMA=%.3f\n", pacer.measured_fps());
            return 1;
        }
        pacer.reset();
        for (int i = 0; i < 40; ++i) {
            pacer.record_present_and_get_ema_fps(t + static_cast<std::int64_t>(i) * 8'333'333LL);
        }
        if (std::fabs(pacer.measured_fps() - 120.0) > 1.0) {
            std::fprintf(stderr, "FAIL: Test 4 120Hz EMA=%.3f\n", pacer.measured_fps());
            return 1;
        }
        pacer.reset();
        pacer.record_present_and_get_ema_fps(INT64_MIN);
        pacer.record_present_and_get_ema_fps(0);
        pacer.record_present_and_get_ema_fps(500'000'000, 0x1p1023);
        pacer.record_present_and_get_ema_fps(516'666'667);
        if (!std::isfinite(pacer.measured_fps()) || std::fabs(pacer.measured_fps() - 60.0) > 0.5) {
            std::fprintf(stderr, "FAIL: Test 4 extreme scale poisoned EMA\n");
            return 1;
        }
    }
    std::printf("PASS: Test 4 (EMA FPS tracking)\n");

    // Test 5: Wall-clock pace_now(120.0) over 6 frames (5 intervals ~ 41.67 ms)
    {
        VrrFramePacer pacer;
        const auto t0 = std::chrono::steady_clock::now();
        for (int i = 0; i < 6; ++i) {
            pacer.pace_now(120.0, 1.0, 1'200'000LL);
        }
        const auto elapsed_ms = std::chrono::duration<double, std::milli>(
            std::chrono::steady_clock::now() - t0).count();
        std::printf("INFO: Test 5 6-frame 120Hz pace elapsed=%.2f ms (ideal ~41.67 ms)\n", elapsed_ms);
        if (elapsed_ms < 30.0 || elapsed_ms > 75.0) {
            std::fprintf(stderr, "FAIL: Test 5 wall-clock pacing out of bounds\n");
            return 1;
        }
    }
    std::printf("PASS: Test 5 (wall-clock pace_now)\n");

    return 0;
}
