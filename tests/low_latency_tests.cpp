// SPDX-License-Identifier: Apache-2.0
#include "framegen/low_latency.hpp"
#include "framegen/pacing.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <thread>
#include <vector>

namespace {

using namespace framegen::pacing;

struct SimResult {
    double avg_queue_wait_ms{0.0};
    double final_queue_wait_ms{0.0};
    double p50_e2e_ms{0.0};
    double p95_e2e_ms{0.0};
    int drain_frame{-1};
};

// Simulates a GPU-bound game loop where CPU takes `cpu_ms` and GPU takes
// `gpu_ms` (+ optional `fg_ms`), starting with a 3-frame render-queue backlog.
SimResult run_gpu_bound_sim(LowLatencyMode mode, bool fg_active, double gpu_ms, double fg_ms,
                            double cpu_ms, double refresh_hz, int frames, int initial_backlog_frames) {
    LowLatencyConfig cfg{};
    cfg.mode = mode;
    cfg.fg_active = fg_active;
    cfg.fg_multiplier = 2.0;
    cfg.display_refresh_hz = refresh_hz;
    LowLatencyController ctrl(cfg);

    const std::int64_t gpu_ns = static_cast<std::int64_t>(gpu_ms * 1e6);
    const std::int64_t fg_ns = static_cast<std::int64_t>(fg_ms * 1e6);
    const std::int64_t cpu_ns = static_cast<std::int64_t>(cpu_ms * 1e6);

    std::int64_t cpu_clock = 1'000'000'000LL;
    std::int64_t gpu_free_at = cpu_clock + initial_backlog_frames * gpu_ns;

    std::vector<double> q_waits_ms;
    std::vector<double> e2e_ms;
    int drain_frame = -1;

    for (int i = 1; i <= frames; ++i) {
        const std::int64_t sleep_ns = ctrl.compute_pre_frame_sleep_ns(cpu_clock);
        cpu_clock += sleep_ns;

        const std::int64_t sim_start = cpu_clock;
        ctrl.note_marker(static_cast<std::uint64_t>(i), LatencyMarkerKind::simulation_start, sim_start);
        cpu_clock += cpu_ns;
        const std::int64_t submit = cpu_clock;
        ctrl.note_frame_submitted(static_cast<std::uint64_t>(i), submit);

        // GPU starts when both submitted and previous GPU work completed.
        const std::int64_t gpu_start = std::max(submit, gpu_free_at);
        const std::int64_t gpu_end = gpu_start + gpu_ns;
        gpu_free_at = gpu_end + (fg_active ? fg_ns : 0);

        // Real frames are limited by swapchain depth (3 frames max in flight).
        if (gpu_start - submit > 3 * gpu_ns) {
            cpu_clock = gpu_start - 2 * gpu_ns;
        }

        ctrl.note_gpu_completed(static_cast<std::uint64_t>(i), gpu_start, gpu_end, fg_active ? fg_ns : 0);
        ctrl.note_frame_presented(static_cast<std::uint64_t>(i), gpu_end);

        const double qw = static_cast<double>(gpu_start - submit) * 1e-6;
        const double e2e = static_cast<double>(gpu_end - sim_start) * 1e-6;
        q_waits_ms.push_back(qw);
        e2e_ms.push_back(e2e);
        if (drain_frame < 0 && qw <= gpu_ms * 0.5) {
            drain_frame = i;
        }
    }

    std::vector<double> tail_e2e(e2e_ms.begin() + frames / 3, e2e_ms.end());
    std::sort(tail_e2e.begin(), tail_e2e.end());
    double sum_qw = 0.0;
    for (int i = frames / 3; i < frames; ++i) sum_qw += q_waits_ms[i];

    SimResult r{};
    r.avg_queue_wait_ms = sum_qw / static_cast<double>(frames - frames / 3);
    r.final_queue_wait_ms = q_waits_ms.back();
    r.p50_e2e_ms = tail_e2e[tail_e2e.size() / 2];
    r.p95_e2e_ms = tail_e2e[std::min(tail_e2e.size() - 1, (tail_e2e.size() * 95) / 100)];
    r.drain_frame = drain_frame;
    return r;
}

} // namespace

int main() {
    // Test 1: Queue-drain effectiveness (3-frame GPU backlog -> <= 1 frame quickly)
    const auto uncapped = run_gpu_bound_sim(LowLatencyMode::off, false, 16.0, 0.0, 5.0, 120.0, 90, 3);
    const auto reflex_on = run_gpu_bound_sim(LowLatencyMode::on, false, 16.0, 0.0, 5.0, 120.0, 90, 3);
    const auto reflex_boost = run_gpu_bound_sim(LowLatencyMode::on_plus_boost, false, 16.0, 0.0, 5.0, 120.0, 90, 3);

    std::printf("INFO: Test 1 Uncapped     qWait=%.2fms p50=%.2fms p95=%.2fms\n",
                uncapped.avg_queue_wait_ms, uncapped.p50_e2e_ms, uncapped.p95_e2e_ms);
    std::printf("INFO: Test 1 LowLat ON    qWait=%.2fms p50=%.2fms p95=%.2fms drainFrame=%d\n",
                reflex_on.avg_queue_wait_ms, reflex_on.p50_e2e_ms, reflex_on.p95_e2e_ms, reflex_on.drain_frame);
    std::printf("INFO: Test 1 LowLat BOOST qWait=%.2fms p50=%.2fms p95=%.2fms drainFrame=%d\n",
                reflex_boost.avg_queue_wait_ms, reflex_boost.p50_e2e_ms, reflex_boost.p95_e2e_ms, reflex_boost.drain_frame);

    if (reflex_on.drain_frame < 0 || reflex_on.drain_frame > 18) {
        std::fprintf(stderr, "FAIL: Test 1 failed to drain 3-frame backlog promptly (frame=%d)\n", reflex_on.drain_frame);
        return 1;
    }
    if (reflex_on.p50_e2e_ms >= uncapped.p50_e2e_ms * 0.60) {
        std::fprintf(stderr, "FAIL: Test 1 did not reduce p50 latency by >=40%% (%.2f vs %.2f)\n",
                     reflex_on.p50_e2e_ms, uncapped.p50_e2e_ms);
        return 1;
    }
    if (reflex_boost.final_queue_wait_ms > 2.0) {
        std::fprintf(stderr, "FAIL: Test 1 boost residual queue wait too high (%.2f ms)\n", reflex_boost.final_queue_wait_ms);
        return 1;
    }
    std::printf("PASS: Test 1 (LatencyFleX-style render-queue drain & latency cut)\n");

    // Test 2: FG headroom reservation & VRR-safe source cap (60 Hz -> 29 FPS source, 120 Hz -> 58 FPS source)
    {
        LowLatencyConfig cfg{};
        cfg.mode = LowLatencyMode::on;
        cfg.fg_active = true;
        cfg.fg_multiplier = 2.0;
        cfg.display_refresh_hz = 60.0;
        LowLatencyController ctrl(cfg);
        // Simulate light GPU (12 ms) + 5.8 ms MetalFX FG
        ctrl.note_frame_submitted(1, 1'000'000'000LL);
        ctrl.note_gpu_completed(1, 1'000'000'000LL, 1'012'000'000LL, 5'800'000LL);
        const auto tel60 = ctrl.telemetry();
        // Auto-VRR on 60 Hz = 58 Hz output -> 29 Hz source (34.48 ms)
        if (std::fabs(tel60.effective_source_cap_hz - 29.0) > 0.5) {
            std::fprintf(stderr, "FAIL: Test 2 60Hz FG source cap expected ~29 Hz, got %.2f Hz\n",
                         tel60.effective_source_cap_hz);
            return 1;
        }
        // Switch to 120 Hz ProMotion -> 116 Hz output -> 58 Hz source (17.24 ms),
        // but 12 ms game + 5.8 ms * 1.15 FG = 18.67 ms * 1.035 = 19.32 ms (~51.8 Hz) GPU budget wins!
        cfg.display_refresh_hz = 120.0;
        ctrl.set_config(cfg);
        const auto tel120 = ctrl.telemetry();
        if (tel120.effective_source_cap_hz > 58.5 || tel120.effective_source_cap_hz < 45.0) {
            std::fprintf(stderr, "FAIL: Test 2 120Hz FG headroom cap out of range (%.2f Hz)\n",
                         tel120.effective_source_cap_hz);
            return 1;
        }
        std::printf("PASS: Test 2 (FG headroom & VRR cap: 60Hz->%.2fHz src, 120Hz->%.2fHz src)\n",
                    tel60.effective_source_cap_hz, tel120.effective_source_cap_hz);
    }

    // Test 3: Interruptible sleep on config change
    {
        using namespace std::chrono_literals;
        LowLatencyConfig cfg{};
        cfg.mode = LowLatencyMode::on;
        cfg.explicit_fps_cap = 1.0; // 1000 ms period
        LowLatencyController ctrl(cfg);
        (void)ctrl.sleep_before_frame_start(); // anchor
        const auto t0 = std::chrono::steady_clock::now();
        std::thread waiter([&] { (void)ctrl.sleep_before_frame_start(); });
        std::this_thread::sleep_for(25ms);
        cfg.mode = LowLatencyMode::off;
        ctrl.set_config(cfg);
        waiter.join();
        const auto elapsed_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - t0).count();
        if (elapsed_ms > 200) {
            std::fprintf(stderr, "FAIL: Test 3 sleep was not interrupted promptly (%lld ms)\n",
                         static_cast<long long>(elapsed_ms));
            return 1;
        }
        std::printf("PASS: Test 3 (interruptible pre-frame sleep woke in %lld ms)\n",
                    static_cast<long long>(elapsed_ms));
    }

    // Test 4: PresentationScheduler LatencyPolicy::ultra_low_latency vs balanced vs quality
    // Tested on a 120 Hz ProMotion / VRR display (8.33 ms slot granularity) at 30 Hz source.
    {
        auto run_sched = [](LatencyPolicy policy) -> std::int64_t {
            SchedulerConfig sc{};
            sc.policy = policy;
            sc.interpolation_fraction = 0.5F;
            PresentationScheduler sched(sc);
            constexpr std::int64_t src_period = 33'333'333LL; // 30 Hz source
            constexpr std::int64_t ref_period = 8'333'333LL;  // 120 Hz ProMotion / VRR
            constexpr std::int64_t gen_cost = 5'800'000LL;    // Measured Phase 1 M3 GPU cost

            (void)sched.on_display_opportunity(DisplayOpportunity{1, 0, ref_period - 1'000'000, ref_period, ref_period});
            std::uint64_t next_fid = 1;
            std::int64_t last_src_t = -src_period;
            for (int tick = 1; tick <= 120; ++tick) {
                const std::int64_t now = tick * ref_period;
                if (now - last_src_t >= src_period) {
                    last_src_t = now;
                    auto req = sched.submit_source_frame(SourceFrameStamp{next_fid++, 1, now}, now);
                    if (req && *req) {
                        (void)sched.note_interpolation_submitted((*req)->request_id, now + 200'000);
                        (void)sched.note_gpu_started((*req)->request_id, now + 400'000);
                        (void)sched.note_gpu_ended((*req)->request_id, now + 400'000 + gen_cost);
                        (void)sched.note_generated_ready((*req)->request_id, now + 500'000 + gen_cost);
                    }
                }
                const auto target = now + ref_period;
                const auto dec = sched.on_display_opportunity(DisplayOpportunity{
                    1, now, target - 1'000'000, target, ref_period});
                if (dec.disposition != PresentationDisposition::no_frame) {
                    sched.note_actual_presentation(dec, target);
                }
            }
            const auto d = sched.diagnostics();
            if (d.generated_frames_presented == 0 || d.peak_queue_depth > 1) return -1;
            return d.p50_added_latency_ns;
        };

        const auto lat_ull = run_sched(LatencyPolicy::ultra_low_latency);
        const auto lat_bal = run_sched(LatencyPolicy::balanced);
        const auto lat_qual = run_sched(LatencyPolicy::quality);
        std::printf("INFO: Test 4 Scheduler p50 added latency: ultra_low=%.2fms balanced=%.2fms quality=%.2fms\n",
                    static_cast<double>(lat_ull) * 1e-6,
                    static_cast<double>(lat_bal) * 1e-6,
                    static_cast<double>(lat_qual) * 1e-6);
        if (lat_ull <= 0 || lat_bal <= 0 || lat_qual <= 0 ||
            !(lat_ull < lat_bal && lat_bal < lat_qual)) {
            std::fprintf(stderr, "FAIL: Test 4 ultra_low_latency did not strictly beat balanced & quality\n");
            return 1;
        }
        std::printf("PASS: Test 4 (PresentationScheduler ultra_low_latency verified)\n");
    }

    // Test 5: Worst-case clock skew, independent FG timing, and extreme config bounds.
    {
        LowLatencyConfig cfg{};
        cfg.mode = LowLatencyMode::on;
        cfg.fg_active = true;
        cfg.display_refresh_hz = 1e9;     // Extreme refresh must clamp safely
        cfg.explicit_fps_cap = 0.0001;    // Extreme tiny cap must clamp >= 10 Hz
        LowLatencyController ll(cfg);

        // Seed high queue wait, then feed minor negative clock skew (-1 ms)
        // and verify queue wait decays cleanly instead of sticking at the old peak.
        ll.note_frame_submitted(1, 100'000'000LL);
        ll.note_gpu_completed(1, 130'000'000LL, 142'000'000LL, 0); // 30 ms queue wait, 12 ms GPU
        const auto peak_q = ll.telemetry().estimated_render_queue_ns;
        for (std::uint64_t f = 2; f <= 16; ++f) {
            const std::int64_t sub = static_cast<std::int64_t>(f) * 100'000'000LL;
            ll.note_frame_submitted(f, sub);
            ll.note_gpu_completed(f, sub - 1'000'000LL, sub + 11'000'000LL, 0); // -1 ms skew, 12 ms GPU
            ll.note_fg_gpu_completed(5'500'000LL); // Independent 5.5 ms FG GPU time
        }
        const auto tel = ll.telemetry();
        if (!(tel.estimated_render_queue_ns < peak_q / 5)) {
            std::fprintf(stderr, "FAIL: Test 5 queue wait stuck under minor clock skew (peak=%.2fms now=%.2fms)\n",
                         peak_q * 1e-6, tel.estimated_render_queue_ns * 1e-6);
            return 1;
        }
        if (tel.gpu_frame_time_ema_ns < 10'000'000LL || tel.fg_gpu_time_ema_ns < 4'000'000LL) {
            std::fprintf(stderr, "FAIL: Test 5 game/FG GPU EMA polluted (gpu=%.2fms fg=%.2fms)\n",
                         tel.gpu_frame_time_ema_ns * 1e-6, tel.fg_gpu_time_ema_ns * 1e-6);
            return 1;
        }
        if (tel.effective_source_cap_hz < 9.5 || tel.effective_source_cap_hz > 1000.0) {
            std::fprintf(stderr, "FAIL: Test 5 extreme cap not clamped (cap=%.4f Hz)\n", tel.effective_source_cap_hz);
            return 1;
        }
        std::printf("PASS: Test 5 (clock-skew decay=%.2fms->%.2fms, game=%.2fms, fg=%.2fms, clamped_cap=%.1fHz)\n",
                    peak_q * 1e-6, tel.estimated_render_queue_ns * 1e-6,
                    tel.gpu_frame_time_ema_ns * 1e-6, tel.fg_gpu_time_ema_ns * 1e-6,
                    tel.effective_source_cap_hz);
    }

    return 0;
}
