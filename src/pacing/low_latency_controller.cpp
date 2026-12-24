// SPDX-License-Identifier: Apache-2.0
#include "framegen/low_latency.hpp"
#include "framegen/vrr_pacer.hpp"

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <limits>
#include <thread>

namespace framegen::pacing {
namespace {

constexpr std::int64_t kMaxSleepNs = 100'000'000LL;
constexpr std::int64_t kMinDrainThresholdNs = 1'000'000LL;

std::int64_t steady_now_ns() noexcept {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

std::int64_t sat_add(std::int64_t a, std::int64_t b) noexcept {
    const __int128 s = static_cast<__int128>(a) + static_cast<__int128>(b);
    return static_cast<std::int64_t>(std::clamp<__int128>(
        s, std::numeric_limits<std::int64_t>::min(), std::numeric_limits<std::int64_t>::max()));
}

double update_ema(double cur, double sample, double rise, double fall) noexcept {
    if (cur <= 0.0) return sample;
    const double alpha = (sample > cur) ? rise : fall;
    return cur * (1.0 - alpha) + sample * alpha;
}

} // namespace

LowLatencyController::LowLatencyController(LowLatencyConfig config) noexcept : config_(config) {}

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
        gpu_exec_ema_ns_ = fg_gpu_ema_ns_ = gpu_queue_wait_ema_ns_ = cpu_prep_ema_ns_ = 0.0;
        last_frame_anchor_ns_ = last_sleep_ns_ = 0;
        frames_paced_ = queue_drain_events_ = 0;
        sample_head_ = sample_count_ = 0;
        cached_p50_ns_ = cached_p95_ns_ = 0;
        latency_stats_dirty_ = false;
        ++config_generation_;
    }
    wake_cv_.notify_all();
}

LowLatencyController::FrameSlot* LowLatencyController::slot_for_locked(std::uint64_t frame_id) noexcept {
    FrameSlot& slot = ring_[frame_id % kFrameRingSize];
    if (slot.frame_id == frame_id) return &slot;
    // Never let a stale/late callback from an older frame evict a newer in-flight slot.
    if (slot.frame_id > frame_id) return nullptr;
    slot = FrameSlot{.frame_id = frame_id};
    return &slot;
}

const LowLatencyController::FrameSlot* LowLatencyController::find_slot_locked(std::uint64_t frame_id) const noexcept {
    const FrameSlot& slot = ring_[frame_id % kFrameRingSize];
    return (slot.frame_id == frame_id) ? &slot : nullptr;
}

void LowLatencyController::note_marker(std::uint64_t frame_id, LatencyMarkerKind kind,
                                       std::int64_t timestamp_ns) noexcept {
    if (frame_id == 0 || timestamp_ns <= 0) return;
    if (kind == LatencyMarkerKind::present_end) {
        std::scoped_lock lock(mutex_);
        const FrameSlot* slot = find_slot_locked(frame_id);
        if (!slot || !slot->has_sim_start || timestamp_ns < slot->sim_start_ns) return;
        const std::int64_t e2e = timestamp_ns - slot->sim_start_ns;
        if (e2e >= 0 && e2e < 500'000'000LL) {
            sim_to_present_samples_[sample_head_] = e2e;
            sample_head_ = (sample_head_ + 1u) % kLatencyHistorySize;
            if (sample_count_ < kLatencyHistorySize) ++sample_count_;
            latency_stats_dirty_ = true;
        }
        return;
    }
    if (kind != LatencyMarkerKind::simulation_start &&
        kind != LatencyMarkerKind::input_sample &&
        kind != LatencyMarkerKind::render_submit_end) {
        return;
    }
    std::scoped_lock lock(mutex_);
    FrameSlot* slot = slot_for_locked(frame_id);
    if (!slot) return;
    if (kind == LatencyMarkerKind::simulation_start || kind == LatencyMarkerKind::input_sample) {
        if (!slot->has_sim_start) {
            slot->sim_start_ns = timestamp_ns;
            slot->has_sim_start = true;
        }
    } else {
        slot->submit_ns = timestamp_ns;
        slot->has_submit = true;
        if (slot->has_sim_start && timestamp_ns > slot->sim_start_ns) {
            const double prep = static_cast<double>(timestamp_ns - slot->sim_start_ns);
            if (prep < 200e6) cpu_prep_ema_ns_ = update_ema(cpu_prep_ema_ns_, prep, 0.35, 0.15);
        }
    }
}

void LowLatencyController::note_frame_submitted(std::uint64_t frame_id, std::int64_t submit_ns) noexcept {
    note_marker(frame_id, LatencyMarkerKind::render_submit_end, submit_ns);
}

void LowLatencyController::note_gpu_completed(std::uint64_t frame_id, std::int64_t gpu_start_ns,
                                              std::int64_t gpu_end_ns, std::int64_t fg_gpu_ns) noexcept {
    if (frame_id == 0 || gpu_start_ns <= 0 || gpu_end_ns < gpu_start_ns) return;
    std::scoped_lock lock(mutex_);
    const double exec = static_cast<double>(gpu_end_ns - gpu_start_ns);
    if (exec > 0.0 && exec < 250e6) gpu_exec_ema_ns_ = update_ema(gpu_exec_ema_ns_, exec, 0.45, 0.18);
    if (fg_gpu_ns > 0 && fg_gpu_ns < 100'000'000LL) {
        fg_gpu_ema_ns_ = update_ema(fg_gpu_ema_ns_, static_cast<double>(fg_gpu_ns), 0.40, 0.15);
    }
    if (const FrameSlot* slot = find_slot_locked(frame_id); slot && slot->has_submit) {
        const std::int64_t diff = gpu_start_ns - slot->submit_ns;
        if (diff >= -5'000'000LL && diff < 250'000'000LL) {
            gpu_queue_wait_ema_ns_ = update_ema(
                gpu_queue_wait_ema_ns_, static_cast<double>(std::max<std::int64_t>(0, diff)), 0.50, 0.25);
        }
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
                                ? std::clamp(config_.fg_multiplier, 1.0, 4.0) : 2.0;
        const double refresh = (std::isfinite(config_.display_refresh_hz) && config_.display_refresh_hz > 0.0)
                                   ? std::clamp(config_.display_refresh_hz, 30.0, 480.0) : 60.0;
        cap_hz = compute_auto_vrr_cap_hz(refresh) / mult;
    }
    const std::int64_t cap_period_ns = cap_hz > 0.0 ? static_cast<std::int64_t>(std::llround(1e9 / cap_hz)) : 0;

    const bool boost = config_.mode == LowLatencyMode::on_plus_boost;
    double gpu_budget_ns = gpu_exec_ema_ns_ + (config_.fg_active ? fg_gpu_ema_ns_ * (boost ? 1.05 : 1.15) : 0.0);
    if (gpu_budget_ns > 0.0) gpu_budget_ns *= boost ? 1.02 : 1.035;
    return std::max(cap_period_ns, static_cast<std::int64_t>(std::llround(gpu_budget_ns)));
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
    if (last_frame_anchor_ns_ <= 0 ||
        (now_ns < last_frame_anchor_ns_ && (last_frame_anchor_ns_ - now_ns) > kMaxSleepNs)) {
        last_frame_anchor_ns_ = now_ns;
        last_sleep_ns_ = 0;
        ++frames_paced_;
        return 0;
    }

    std::int64_t drain_bias = 0;
    if (gpu_queue_wait_ema_ns_ > static_cast<double>(kMinDrainThresholdNs)) {
        const double gain = (config_.mode == LowLatencyMode::on_plus_boost) ? 0.65 : 0.50;
        drain_bias = std::min<std::int64_t>(
            static_cast<std::int64_t>(std::llround(gpu_queue_wait_ema_ns_ * gain)), 4'000'000LL);
    }

    const std::int64_t desired_start = sat_add(sat_add(last_frame_anchor_ns_, target_period), drain_bias);
    const std::int64_t sleep_ns =
        (desired_start > now_ns) ? std::min(desired_start - now_ns, kMaxSleepNs) : 0;
    last_frame_anchor_ns_ = sat_add(now_ns, sleep_ns);
    if (drain_bias > 0 && sleep_ns > 0) ++queue_drain_events_;
    last_sleep_ns_ = sleep_ns;
    ++frames_paced_;
    return sleep_ns;
}

std::int64_t LowLatencyController::compute_pre_frame_sleep_ns(std::int64_t now_ns) noexcept {
    std::scoped_lock lock(mutex_);
    return compute_sleep_locked(now_ns);
}

std::int64_t LowLatencyController::sleep_before_frame_start() {
    std::int64_t sleep_ns = 0, spin_margin = 200'000;
    std::uint64_t gen = 0;
    const std::int64_t start = steady_now_ns();
    {
        std::scoped_lock lock(mutex_);
        sleep_ns = compute_sleep_locked(start);
        spin_margin = std::clamp<std::int64_t>(config_.spin_margin_ns, 50'000, 1'000'000);
        if (config_.mode == LowLatencyMode::on_plus_boost) spin_margin = std::min<std::int64_t>(spin_margin, 150'000);
        gen = config_generation_;
    }
    if (sleep_ns <= 0) return 0;

    const std::int64_t deadline = sat_add(start, sleep_ns);
    if (sleep_ns > spin_margin) {
        const auto wake_tp = std::chrono::steady_clock::time_point(
            std::chrono::nanoseconds(deadline - spin_margin));
        std::unique_lock lock(mutex_);
        wake_cv_.wait_until(lock, wake_tp, [&] { return config_generation_ != gen; });
        if (config_generation_ != gen) {
            const std::int64_t wake_ns = steady_now_ns();
            if (last_frame_anchor_ns_ > wake_ns) last_frame_anchor_ns_ = wake_ns;
            return wake_ns - start;
        }
    }
    while (steady_now_ns() < deadline) std::this_thread::yield();
    return steady_now_ns() - start;
}

LowLatencyTelemetry LowLatencyController::telemetry() const noexcept {
    std::scoped_lock lock(mutex_);
    if (latency_stats_dirty_ && sample_count_ > 0) {
        std::array<std::int64_t, kLatencyHistorySize> scratch;
        std::copy_n(sim_to_present_samples_.begin(), sample_count_, scratch.begin());
        const auto p50_idx = sample_count_ / 2;
        const auto p95_idx = std::min(sample_count_ - 1, (sample_count_ * 95) / 100);
        std::nth_element(scratch.begin(), scratch.begin() + static_cast<std::ptrdiff_t>(p50_idx),
                         scratch.begin() + static_cast<std::ptrdiff_t>(sample_count_));
        cached_p50_ns_ = scratch[p50_idx];
        std::nth_element(scratch.begin() + static_cast<std::ptrdiff_t>(p50_idx),
                         scratch.begin() + static_cast<std::ptrdiff_t>(p95_idx),
                         scratch.begin() + static_cast<std::ptrdiff_t>(sample_count_));
        cached_p95_ns_ = scratch[p95_idx];
        latency_stats_dirty_ = false;
    }
    const std::int64_t period = compute_target_period_locked();
    return LowLatencyTelemetry{
        .frames_paced = frames_paced_,
        .queue_drain_events = queue_drain_events_,
        .estimated_render_queue_ns = static_cast<std::int64_t>(std::llround(gpu_queue_wait_ema_ns_)),
        .last_sleep_ns = last_sleep_ns_,
        .gpu_frame_time_ema_ns = static_cast<std::int64_t>(std::llround(gpu_exec_ema_ns_)),
        .fg_gpu_time_ema_ns = static_cast<std::int64_t>(std::llround(fg_gpu_ema_ns_)),
        .cpu_prep_time_ema_ns = static_cast<std::int64_t>(std::llround(cpu_prep_ema_ns_)),
        .target_frame_period_ns = period,
        .sim_to_present_p50_ns = cached_p50_ns_,
        .sim_to_present_p95_ns = cached_p95_ns_,
        .effective_source_cap_hz = period > 0 ? 1e9 / static_cast<double>(period) : 0.0,
    };
}

} // namespace framegen::pacing
