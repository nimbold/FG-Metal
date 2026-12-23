// SPDX-License-Identifier: Apache-2.0
#include "framegen/low_latency.hpp"
#include "framegen/vrr_pacer.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <thread>
#include <vector>

namespace framegen::pacing {
namespace {

constexpr std::int64_t kMaxSleepNs = 100'000'000LL; // 100 ms hard safety cap
constexpr std::int64_t kMinDrainThresholdNs = 1'000'000LL; // 1.0 ms queue backlog triggers drain

std::int64_t steady_now_ns() noexcept {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

double update_ema(double current, double sample, double rise_alpha, double fall_alpha) noexcept {
    if (current <= 0.0) return sample;
    const double alpha = (sample > current) ? rise_alpha : fall_alpha;
    return current * (1.0 - alpha) + sample * alpha;
}

} // namespace

LowLatencyController::LowLatencyController(LowLatencyConfig config) noexcept
    : config_(config) {}

void LowLatencyController::set_config(const LowLatencyConfig& config) noexcept {
    {
        std::scoped_lock lock(mutex_);
        config_ = config;
        ++config_generation_;
    }
    wake_cv_.notify_all();
}

LowLatencyConfig LowLatencyController::config() const noexcept {
    std::scoped_lock lock(mutex_);
    return config_;
}

void LowLatencyController::reset() noexcept {
    {
        std::scoped_lock lock(mutex_);
        ring_ = {};
        gpu_exec_ema_ns_ = 0.0;
        fg_gpu_ema_ns_ = 0.0;
        gpu_queue_wait_ema_ns_ = 0.0;
        cpu_prep_ema_ns_ = 0.0;
        last_frame_anchor_ns_ = 0;
        last_gpu_end_ns_ = 0;
        last_sleep_ns_ = 0;
        frames_paced_ = 0;
        queue_drain_events_ = 0;
        sample_head_ = 0;
        sample_count_ = 0;
        ++config_generation_;
    }
    wake_cv_.notify_all();
}

LowLatencyController::FrameSlot& LowLatencyController::slot_for_locked(std::uint64_t frame_id) noexcept {
    FrameSlot& slot = ring_[frame_id % kFrameRingSize];
    if (slot.frame_id != frame_id) {
        slot = FrameSlot{};
        slot.frame_id = frame_id;
    }
    return slot;
}

void LowLatencyController::note_marker(std::uint64_t frame_id, LatencyMarkerKind kind,
                                       std::int64_t timestamp_ns) noexcept {
    if (frame_id == 0 || timestamp_ns <= 0) return;
    std::scoped_lock lock(mutex_);
    FrameSlot& slot = slot_for_locked(frame_id);
    switch (kind) {
    case LatencyMarkerKind::simulation_start:
    case LatencyMarkerKind::input_sample:
        if (!slot.has_sim_start) {
            slot.sim_start_ns = timestamp_ns;
            slot.has_sim_start = true;
        }
        break;
    case LatencyMarkerKind::render_submit_end:
        slot.submit_ns = timestamp_ns;
        slot.has_submit = true;
        if (slot.has_sim_start && timestamp_ns > slot.sim_start_ns) {
            const double prep = static_cast<double>(timestamp_ns - slot.sim_start_ns);
            if (prep < 200e6) {
                cpu_prep_ema_ns_ = update_ema(cpu_prep_ema_ns_, prep, 0.35, 0.15);
            }
        }
        break;
    case LatencyMarkerKind::present_end:
        if (slot.has_sim_start && timestamp_ns >= slot.sim_start_ns) {
            const std::int64_t e2e = timestamp_ns - slot.sim_start_ns;
            if (e2e >= 0 && e2e < 500'000'000LL) {
                sim_to_present_samples_[sample_head_] = e2e;
                sample_head_ = (sample_head_ + 1u) % kLatencyHistorySize;
                if (sample_count_ < kLatencyHistorySize) ++sample_count_;
            }
        }
        break;
    case LatencyMarkerKind::simulation_end:
    case LatencyMarkerKind::render_submit_start:
    case LatencyMarkerKind::present_start:
    case LatencyMarkerKind::fg_interpolated_present:
        break;
    }
}

void LowLatencyController::note_frame_submitted(std::uint64_t frame_id, std::int64_t submit_ns) noexcept {
    note_marker(frame_id, LatencyMarkerKind::render_submit_end, submit_ns);
}

void LowLatencyController::note_gpu_completed(std::uint64_t frame_id,
                                              std::int64_t gpu_start_ns,
                                              std::int64_t gpu_end_ns,
                                              std::int64_t fg_gpu_ns) noexcept {
    if (frame_id == 0 || gpu_start_ns <= 0 || gpu_end_ns < gpu_start_ns) return;
    std::scoped_lock lock(mutex_);
    FrameSlot& slot = slot_for_locked(frame_id);
    slot.gpu_start_ns = gpu_start_ns;
    slot.gpu_end_ns = gpu_end_ns;
    slot.has_gpu = true;

    const double exec = static_cast<double>(gpu_end_ns - gpu_start_ns);
    if (exec > 0.0 && exec < 250e6) {
        // Fast rise (~0.45) to react immediately to GPU spikes (~0.2s convergence),
        // smoother decay (~0.18) to avoid oscillating back into GPU saturation.
        gpu_exec_ema_ns_ = update_ema(gpu_exec_ema_ns_, exec, 0.45, 0.18);
    }
    if (fg_gpu_ns > 0 && fg_gpu_ns < 100'000'000LL) {
        fg_gpu_ema_ns_ = update_ema(fg_gpu_ema_ns_, static_cast<double>(fg_gpu_ns), 0.40, 0.15);
    }
    if (slot.has_submit) {
        const std::int64_t diff = gpu_start_ns - slot.submit_ns;
        // Allow up to 5 ms of minor host/GPU clock skew to count as 0 queue wait
        // so the queue-wait EMA decays cleanly instead of freezing at an old peak.
        if (diff >= -5'000'000LL && diff < 250'000'000LL) {
            const double qwait = static_cast<double>(std::max<std::int64_t>(0, diff));
            gpu_queue_wait_ema_ns_ = update_ema(gpu_queue_wait_ema_ns_, qwait, 0.50, 0.25);
        }
    }
    if (gpu_end_ns > last_gpu_end_ns_) {
        last_gpu_end_ns_ = gpu_end_ns;
    }
}

void LowLatencyController::note_fg_gpu_completed(std::int64_t fg_gpu_ns) noexcept {
    if (fg_gpu_ns <= 0 || fg_gpu_ns >= 100'000'000LL) return;
    std::scoped_lock lock(mutex_);
    fg_gpu_ema_ns_ = update_ema(fg_gpu_ema_ns_, static_cast<double>(fg_gpu_ns), 0.40, 0.15);
}

void LowLatencyController::note_frame_presented(std::uint64_t frame_id, std::int64_t presented_ns) noexcept {
    note_marker(frame_id, LatencyMarkerKind::present_end, presented_ns);
}

std::int64_t LowLatencyController::compute_target_period_locked() const noexcept {
    double cap_hz = 0.0;
    if (std::isfinite(config_.explicit_fps_cap) && config_.explicit_fps_cap > 0.0) {
        cap_hz = std::clamp(config_.explicit_fps_cap, 10.0, 1000.0);
    } else if (config_.fg_active) {
        const double mult = (std::isfinite(config_.fg_multiplier) && config_.fg_multiplier >= 1.0)
                                ? std::clamp(config_.fg_multiplier, 1.0, 4.0)
                                : 2.0;
        const double refresh = (std::isfinite(config_.display_refresh_hz) && config_.display_refresh_hz > 0.0)
                                   ? std::clamp(config_.display_refresh_hz, 24.0, 480.0)
                                   : 60.0;
        const double vrr_out = compute_auto_vrr_cap_hz(refresh);
        cap_hz = vrr_out / mult;
    }
    std::int64_t cap_period_ns = 0;
    if (cap_hz > 0.0) {
        cap_period_ns = static_cast<std::int64_t>(std::llround(1e9 / cap_hz));
    }

    // Reserve exact GPU budget for game + MetalFX interpolation so the GPU
    // stays just below 100% saturation (eliminating multi-frame GPU backlog).
    double fg_headroom_mult = (config_.mode == LowLatencyMode::on_plus_boost) ? 1.05 : 1.15;
    double gpu_budget_ns = gpu_exec_ema_ns_ + (config_.fg_active ? fg_gpu_ema_ns_ * fg_headroom_mult : 0.0);
    if (gpu_budget_ns > 0.0) {
        // Small anti-saturation margin (LatencyFleX principle: run ~2-3% below
        // full GPU saturation to keep render queue depth <= 1).
        const double margin = (config_.mode == LowLatencyMode::on_plus_boost) ? 1.02 : 1.035;
        gpu_budget_ns *= margin;
    }

    const auto gpu_period_ns = static_cast<std::int64_t>(std::llround(gpu_budget_ns));
    return std::max(cap_period_ns, gpu_period_ns);
}

std::int64_t LowLatencyController::compute_sleep_locked(std::int64_t now_ns) noexcept {
    if (config_.mode == LowLatencyMode::off || now_ns <= 0) {
        last_sleep_ns_ = 0;
        return 0;
    }

    const std::int64_t target_period = compute_target_period_locked();
    if (target_period <= 0) {
        last_frame_anchor_ns_ = now_ns;
        last_sleep_ns_ = 0;
        return 0;
    }

    if (last_frame_anchor_ns_ <= 0 || now_ns < last_frame_anchor_ns_) {
        last_frame_anchor_ns_ = now_ns;
        last_sleep_ns_ = 0;
        ++frames_paced_;
        return 0;
    }

    // Adaptive queue-drain bias: if GPU queueing wait exceeds 1 ms, stretch the
    // inter-frame start interval slightly so queued frames drain quickly.
    std::int64_t drain_bias = 0;
    if (gpu_queue_wait_ema_ns_ > static_cast<double>(kMinDrainThresholdNs)) {
        const double gain = (config_.mode == LowLatencyMode::on_plus_boost) ? 0.65 : 0.50;
        drain_bias = std::min<std::int64_t>(
            static_cast<std::int64_t>(std::llround(gpu_queue_wait_ema_ns_ * gain)),
            4'000'000LL);
        ++queue_drain_events_;
    }

    // Just-in-time target: finish CPU prep right as previous GPU work finishes,
    // never waking earlier than the cadence target + drain bias.
    const std::int64_t desired_start = last_frame_anchor_ns_ + target_period + drain_bias;
    std::int64_t sleep_ns = (desired_start > now_ns) ? (desired_start - now_ns) : 0;

    // Hitch recovery: if we are already > half a period late, re-anchor immediately.
    if (now_ns > desired_start + target_period / 2) {
        last_frame_anchor_ns_ = now_ns;
        sleep_ns = 0;
    } else {
        sleep_ns = std::min(sleep_ns, kMaxSleepNs);
        last_frame_anchor_ns_ = now_ns + sleep_ns;
    }

    last_sleep_ns_ = sleep_ns;
    ++frames_paced_;
    return sleep_ns;
}

std::int64_t LowLatencyController::compute_pre_frame_sleep_ns(std::int64_t now_ns) noexcept {
    std::scoped_lock lock(mutex_);
    return compute_sleep_locked(now_ns);
}

std::int64_t LowLatencyController::sleep_before_frame_start() {
    std::int64_t sleep_ns = 0;
    std::int64_t spin_margin = 200'000;
    std::uint64_t gen = 0;
    const std::int64_t start = steady_now_ns();
    {
        std::scoped_lock lock(mutex_);
        sleep_ns = compute_sleep_locked(start);
        spin_margin = std::clamp<std::int64_t>(config_.spin_margin_ns, 50'000, 1'000'000);
        if (config_.mode == LowLatencyMode::on_plus_boost) {
            spin_margin = std::min<std::int64_t>(spin_margin, 150'000);
        }
        gen = config_generation_;
    }
    if (sleep_ns <= 0) return 0;

    const std::int64_t deadline = start + sleep_ns;
    if (sleep_ns > spin_margin) {
        std::unique_lock lock(mutex_);
        wake_cv_.wait_for(lock, std::chrono::nanoseconds(sleep_ns - spin_margin),
                          [&] { return config_generation_ != gen; });
        if (config_generation_ != gen) {
            return steady_now_ns() - start;
        }
    }
    while (steady_now_ns() < deadline) {
        std::this_thread::yield();
    }
    return steady_now_ns() - start;
}

LowLatencyTelemetry LowLatencyController::telemetry() const noexcept {
    std::scoped_lock lock(mutex_);
    LowLatencyTelemetry t{};
    t.frames_paced = frames_paced_;
    t.queue_drain_events = queue_drain_events_;
    t.estimated_render_queue_ns = static_cast<std::int64_t>(std::llround(gpu_queue_wait_ema_ns_));
    t.last_sleep_ns = last_sleep_ns_;
    t.gpu_frame_time_ema_ns = static_cast<std::int64_t>(std::llround(gpu_exec_ema_ns_));
    t.fg_gpu_time_ema_ns = static_cast<std::int64_t>(std::llround(fg_gpu_ema_ns_));
    t.cpu_prep_time_ema_ns = static_cast<std::int64_t>(std::llround(cpu_prep_ema_ns_));
    t.target_frame_period_ns = compute_target_period_locked();
    if (t.target_frame_period_ns > 0) {
        t.effective_source_cap_hz = 1e9 / static_cast<double>(t.target_frame_period_ns);
    }
    if (sample_count_ > 0) {
        std::vector<std::int64_t> vals(sim_to_present_samples_.begin(),
                                       sim_to_present_samples_.begin() + static_cast<std::ptrdiff_t>(sample_count_));
        std::sort(vals.begin(), vals.end());
        t.sim_to_present_p50_ns = vals[vals.size() / 2];
        t.sim_to_present_p95_ns = vals[std::min(vals.size() - 1, (vals.size() * 95) / 100)];
    }
    return t;
}

} // namespace framegen::pacing
