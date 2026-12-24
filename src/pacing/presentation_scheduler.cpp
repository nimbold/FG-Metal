#include "framegen/pacing.hpp"

#include <algorithm>
#include <bit>
#include <cmath>
#include <limits>
#include <string>
#include <utility>

namespace framegen::pacing {
namespace {

constexpr auto kUnknownTimestamp = std::numeric_limits<std::int64_t>::min();
constexpr std::size_t kSourceHistoryLimit = 64;

std::int64_t saturating_add(std::int64_t a, std::int64_t b) noexcept {
    const __int128 sum = static_cast<__int128>(a) + static_cast<__int128>(b);
    if (sum > std::numeric_limits<std::int64_t>::max()) return std::numeric_limits<std::int64_t>::max();
    if (sum < std::numeric_limits<std::int64_t>::min() + 1) return std::numeric_limits<std::int64_t>::min() + 1;
    return static_cast<std::int64_t>(sum);
}

std::optional<std::int64_t> positive_difference(std::int64_t end, std::int64_t start) noexcept {
    const __int128 delta = static_cast<__int128>(end) - static_cast<__int128>(start);
    if (delta <= 0 || delta > std::numeric_limits<std::int64_t>::max()) return std::nullopt;
    return static_cast<std::int64_t>(delta);
}

std::int64_t interpolate_timestamp(std::int64_t start, std::int64_t end, float fraction) noexcept {
    if (end <= start) return start;
    if (!std::isfinite(fraction) || fraction <= 0.0F) return start;
    if (fraction >= 1.0F) return end;
    const auto delta = static_cast<__uint128_t>(static_cast<std::uint64_t>(end) - static_cast<std::uint64_t>(start));
    const std::uint32_t bits = std::bit_cast<std::uint32_t>(fraction);
    const std::uint32_t exp_bits = (bits >> 23) & 0xFFu;
    const std::uint32_t mant = exp_bits == 0 ? (bits & 0x7FFFFFu) : ((bits & 0x7FFFFFu) | 0x800000u);
    const int exp = exp_bits == 0 ? -149 : static_cast<int>(exp_bits) - 150;
    __uint128_t offset = 0;
    if (exp >= 0) {
        offset = delta;
    } else {
        const unsigned shift = static_cast<unsigned>(-exp);
        if (shift < 128u) {
            offset = (delta * static_cast<__uint128_t>(mant) + (static_cast<__uint128_t>(1) << (shift - 1u))) >> shift;
        }
    }
    if (offset > delta) offset = delta;
    const __int128 result = static_cast<__int128>(start) + static_cast<__int128>(offset);
    return static_cast<std::int64_t>(std::clamp<__int128>(
        result,
        static_cast<__int128>(std::numeric_limits<std::int64_t>::min() + 1),
        static_cast<__int128>(std::numeric_limits<std::int64_t>::max())));
}

std::pair<std::int64_t, std::int64_t> percentiles_50_95(std::vector<std::int64_t> values) {
    if (values.empty()) return {0, 0};
    const auto n = values.size();
    const auto idx50 = std::min<std::size_t>(
        static_cast<std::size_t>(std::ceil(0.50 * static_cast<double>(n))) - 1, n - 1);
    const auto idx95 = std::min<std::size_t>(
        static_cast<std::size_t>(std::ceil(0.95 * static_cast<double>(n))) - 1, n - 1);
    std::nth_element(values.begin(), values.begin() + static_cast<std::ptrdiff_t>(idx50), values.end());
    const auto p50 = values[idx50];
    if (idx95 > idx50) {
        std::nth_element(values.begin() + static_cast<std::ptrdiff_t>(idx50 + 1),
                         values.begin() + static_cast<std::ptrdiff_t>(idx95), values.end());
    }
    return {p50, values[idx95]};
}

Error invalid(std::string message) {
    return Error{ErrorCode::invalid_argument, std::move(message)};
}

void assign_request_fields(FrameTrace& trace, const GenerationRequest& req) noexcept {
    trace.generation_request_id = req.request_id;
    trace.previous_source_frame_id = req.previous.frame_id;
    trace.current_source_frame_id = req.current.frame_id;
    trace.previous_source_timestamp_ns = req.previous.timestamp_ns;
    trace.current_source_timestamp_ns = req.current.timestamp_ns;
    trace.interpolation_timestamp_ns = req.interpolation_timestamp_ns;
    trace.target_presentation_ns = req.desired_presentation_ns;
    trace.generation_deadline_ns = req.generation_deadline_ns;
    trace.presentation_deadline_ns = req.presentation_deadline_ns;
}

} // namespace

PresentationScheduler::PresentationScheduler(SchedulerConfig config) : config_(config) {
    if (!std::isfinite(config_.interpolation_fraction) ||
        config_.interpolation_fraction <= 0.0F || config_.interpolation_fraction >= 1.0F) {
        config_.interpolation_fraction = 0.5F;
    }
    config_.consecutive_misses_to_disable = std::max<std::uint32_t>(1, config_.consecutive_misses_to_disable);
    config_.recovery_cooldown_ns = std::max<std::int64_t>(1, config_.recovery_cooldown_ns);
    config_.diagnostics_capacity = std::clamp<std::size_t>(config_.diagnostics_capacity, 1, 4096);
    traces_.resize(config_.diagnostics_capacity);
    request_trace_slots_.assign(config_.diagnostics_capacity, 0);
    decision_trace_slots_.assign(config_.diagnostics_capacity, 0);
    terminal_decisions_.resize(config_.diagnostics_capacity);
    added_latencies_.reserve(config_.diagnostics_capacity);
}

Result<std::optional<GenerationRequest>> PresentationScheduler::submit_source_frame(
    SourceFrameStamp frame, std::int64_t now_ns) {
    if (frame.frame_id == 0 || frame.clock_domain == 0 ||
        frame.timestamp_ns == kUnknownTimestamp || now_ns == kUnknownTimestamp) {
        return std::unexpected(invalid("source frame requires an ID, a clock domain, and known timestamps"));
    }

    std::scoped_lock lock(mutex_);
    if (!sources_.empty()) {
        const auto& previous = sources_.back().stamp;
        if (frame.clock_domain != clock_domain_) {
            return std::unexpected(invalid("source clock domain changed; create a fresh presentation scheduler"));
        }
        const auto interval = positive_difference(frame.timestamp_ns, previous.timestamp_ns);
        if (frame.frame_id <= previous.frame_id || !interval) {
            return std::unexpected(invalid("source frame IDs must increase and timestamp intervals must be valid"));
        }
        source_period_ns_ = *interval;
    } else {
        clock_domain_ = frame.clock_domain;
    }

    ++submitted_frames_;
    last_source_timestamp_ns_ = frame.timestamp_ns;
    sources_.push_back(SourceRecord{frame});
    if (sources_.size() > kSourceHistoryLimit) sources_.pop_front();
    if (sources_.size() < 2) return std::optional<GenerationRequest>{};

    const auto& previous = sources_[sources_.size() - 2].stamp;
    const auto pair_period = source_period_ns_;
    const auto sample = interpolate_timestamp(previous.timestamp_ns, frame.timestamp_ns, config_.interpolation_fraction);
    const auto target = saturating_add(sample, output_latency_locked(pair_period));
    const auto refresh = refresh_period_ns_ > 0 ? refresh_period_ns_ : std::max<std::int64_t>(1, pair_period / 2);
    const auto guard_scale =
        config_.policy == LatencyPolicy::quality ? 0.05 :
        config_.policy == LatencyPolicy::ultra_low_latency ? 0.08 : 0.20;
    const auto guard = std::max<std::int64_t>(1, static_cast<std::int64_t>(std::llround(
        static_cast<long double>(refresh) * guard_scale)));
    const auto generation_deadline = saturating_add(target, -guard);
    const auto presentation_deadline = saturating_add(target, std::max<std::int64_t>(refresh, 1));

    if (latest_opportunity_ && latest_opportunity_->desired_presentation_ns <= now_ns) {
        if (active_ && active_->request.request_id == latest_opportunity_->request_id) {
            mark_missed_locked(*active_, true, now_ns);
        }
        if (ready_ && ready_->request.request_id == latest_opportunity_->request_id) {
            mark_missed_locked(*ready_, true, now_ns);
            ready_.reset();
        }
    }

    GenerationRequest request{
        .request_id = 0,
        .previous = previous,
        .current = frame,
        .interpolation_fraction = config_.interpolation_fraction,
        .interpolation_timestamp_ns = sample,
        .desired_presentation_ns = target,
        .generation_deadline_ns = generation_deadline,
        .presentation_deadline_ns = presentation_deadline,
        .timing_generation = timing_generation_,
    };
    // Never clobber an active or ready pending opportunity when a later source arrives early.
    if (!active_ && !ready_) latest_opportunity_ = request;

    if (now_ns >= request.generation_deadline_ns) {
        ++dropped_generated_frames_;
        note_unscheduled_miss_locked(request, now_ns);
        return std::optional<GenerationRequest>{};
    }
    const bool recovery_due = disabled_until_ns_ && now_ns >= *disabled_until_ns_;
    if (disabled_until_ns_ && !recovery_due) {
        ++dropped_generated_frames_;
        return std::optional<GenerationRequest>{};
    }
    if (active_ || ready_ || queue_depth_locked() >= queue_capacity_locked()) {
        ++dropped_generated_frames_;
        note_unscheduled_miss_locked(request, now_ns);
        return std::optional<GenerationRequest>{};
    }
    if (recovery_due) {
        disabled_until_ns_.reset();
        consecutive_misses_ = 0;
        ++recovery_count_;
    }
    if (next_request_id_ == 0 || next_request_id_ == UINT64_MAX) {
        return std::unexpected(Error{ErrorCode::internal_error, "generation request identifier sequence is exhausted"});
    }

    request.request_id = next_request_id_++;
    latest_opportunity_ = request;
    active_ = GenerationRecord{.request = request};
    ++interpolation_submissions_;
    refresh_queue_peak_locked();

    FrameTrace trace;
    assign_request_fields(trace, request);
    trace.source_timestamp_ns = request.current.timestamp_ns;
    trace.queue_depth = queue_depth_locked();
    (void)append_trace_locked(std::move(trace));
    return std::optional<GenerationRequest>{request};
}

Result<void> PresentationScheduler::note_interpolation_submitted(
    std::uint64_t request_id, std::int64_t submitted_ns) {
    std::scoped_lock lock(mutex_);
    if (!active_ || active_->request.request_id != request_id || submitted_ns == kUnknownTimestamp ||
        submitted_ns < active_->request.current.timestamp_ns || active_->submitted_ns != kUnknownTimestamp) {
        return std::unexpected(invalid("submission timestamp does not match active generation"));
    }
    active_->submitted_ns = submitted_ns;
    last_interpolation_submission_ns_ = submitted_ns;
    if (auto* trace = find_trace_by_request_locked(request_id)) trace->interpolation_submission_ns = submitted_ns;
    return {};
}

Result<void> PresentationScheduler::note_gpu_started(
    std::uint64_t request_id, std::int64_t gpu_start_ns) {
    std::scoped_lock lock(mutex_);
    auto* record = (active_ && active_->request.request_id == request_id) ? &*active_
                 : (ready_ && ready_->request.request_id == request_id) ? &*ready_ : nullptr;
    if (!record || gpu_start_ns == kUnknownTimestamp || record->submitted_ns == kUnknownTimestamp ||
        record->ready_ns != kUnknownTimestamp || record->gpu_start_ns != kUnknownTimestamp ||
        record->gpu_end_ns != kUnknownTimestamp || gpu_start_ns < record->submitted_ns) {
        return std::unexpected(invalid("GPU start timestamp does not match a retained generation"));
    }
    record->gpu_start_ns = gpu_start_ns;
    last_gpu_start_ns_ = gpu_start_ns;
    if (auto* trace = find_trace_by_request_locked(request_id)) trace->gpu_start_ns = gpu_start_ns;
    return {};
}

Result<void> PresentationScheduler::note_gpu_ended(
    std::uint64_t request_id, std::int64_t gpu_end_ns) {
    std::scoped_lock lock(mutex_);
    auto* record = (active_ && active_->request.request_id == request_id) ? &*active_
                 : (ready_ && ready_->request.request_id == request_id) ? &*ready_ : nullptr;
    if (!record || gpu_end_ns == kUnknownTimestamp || record->gpu_start_ns == kUnknownTimestamp ||
        record->ready_ns != kUnknownTimestamp || record->gpu_end_ns != kUnknownTimestamp ||
        gpu_end_ns < record->gpu_start_ns) {
        return std::unexpected(invalid("GPU end timestamp does not match a retained generation"));
    }
    record->gpu_end_ns = gpu_end_ns;
    last_gpu_end_ns_ = gpu_end_ns;
    if (auto* trace = find_trace_by_request_locked(request_id)) trace->gpu_end_ns = gpu_end_ns;
    return {};
}

Result<bool> PresentationScheduler::note_generated_ready(
    std::uint64_t request_id, std::int64_t ready_ns) {
    std::scoped_lock lock(mutex_);
    if (!active_ || active_->request.request_id != request_id || ready_ns == kUnknownTimestamp ||
        active_->submitted_ns == kUnknownTimestamp || ready_ns < active_->submitted_ns ||
        (active_->gpu_end_ns != kUnknownTimestamp && ready_ns < active_->gpu_end_ns)) {
        return std::unexpected(invalid("ready timestamp does not match active generation"));
    }
    active_->ready_ns = ready_ns;
    last_generated_ready_ns_ = ready_ns;
    ++generated_ready_count_;
    auto* trace = find_trace_by_request_locked(request_id);
    if (trace) trace->generated_ready_ns = ready_ns;

    auto completed = std::move(*active_);
    active_.reset();
    if (completed.stale || completed.missed || ready_ns > completed.request.generation_deadline_ns || ready_) {
        if (!completed.stale) mark_missed_locked(completed, true, ready_ns);
        if (trace) {
            trace->disposition = PresentationDisposition::no_frame;
            trace->queue_depth = queue_depth_locked();
        }
        refresh_queue_peak_locked();
        return false;
    }

    ready_ = std::move(completed);
    refresh_queue_peak_locked();
    return true;
}

PresentationDecision PresentationScheduler::on_display_opportunity(const DisplayOpportunity& opportunity) {
    std::scoped_lock lock(mutex_);
    if (opportunity.callback_timestamp_ns == kUnknownTimestamp ||
        opportunity.target_presentation_ns == kUnknownTimestamp) {
        return PresentationDecision{
            .decision_id = next_decision_id_ == UINT64_MAX ? 0 : next_decision_id_++,
            .disposition = PresentationDisposition::no_frame,
            .target_presentation_ns = opportunity.target_presentation_ns,
            .render_submit_deadline_ns = opportunity.render_deadline_ns,
        };
    }
    std::vector<std::uint64_t> retired_request_ids;
    if (display_timing_seen_ && timing_generation_ != opportunity.timing_generation) {
        if (active_) retired_request_ids.push_back(active_->request.request_id);
        if (ready_) retired_request_ids.push_back(ready_->request.request_id);
    }
    update_display_generation_locked(opportunity);
    refresh_period_ns_ = std::max<std::int64_t>(1, opportunity.refresh_period_ns);
    ++target_presentations_;
    last_target_presentation_ns_ = opportunity.target_presentation_ns;

    const auto tolerance = std::max<std::int64_t>(1, refresh_period_ns_ / 2);
    const auto matches_target = [&](const GenerationRequest& request) {
        const auto delta = static_cast<__int128>(opportunity.target_presentation_ns) -
                           static_cast<__int128>(request.desired_presentation_ns);
        return delta >= -static_cast<__int128>(tolerance) && delta <= static_cast<__int128>(tolerance);
    };

    PresentationDecision decision{
        .decision_id = next_decision_id_ == UINT64_MAX ? 0 : next_decision_id_++,
        .retired_generation_request_ids = std::move(retired_request_ids),
        .target_presentation_ns = opportunity.target_presentation_ns,
        .render_submit_deadline_ns = opportunity.render_deadline_ns,
    };
    FrameTrace trace;
    trace.decision_id = decision.decision_id;
    trace.target_presentation_ns = opportunity.target_presentation_ns;
    trace.render_submit_deadline_ns = opportunity.render_deadline_ns;

    if (ready_ && opportunity.target_presentation_ns > saturating_add(ready_->request.desired_presentation_ns, tolerance)) {
        const auto expired_id = ready_->request.request_id;
        mark_missed_locked(*ready_, true, opportunity.callback_timestamp_ns);
        ready_.reset();
        decision.retired_generation_request_ids.push_back(expired_id);
    }
    if (active_ && !active_->stale &&
        opportunity.target_presentation_ns > saturating_add(active_->request.desired_presentation_ns, tolerance)) {
        mark_missed_locked(*active_, true, opportunity.callback_timestamp_ns);
    }

    if (ready_ && !ready_->missed && matches_target(ready_->request) &&
        ready_->request.timing_generation == opportunity.timing_generation &&
        ready_->ready_ns <= ready_->request.generation_deadline_ns &&
        opportunity.callback_timestamp_ns <= opportunity.render_deadline_ns &&
        opportunity.target_presentation_ns < ready_->request.presentation_deadline_ns) {
        decision.disposition = PresentationDisposition::generated_frame;
        decision.source_frame_id = ready_->request.current.frame_id;
        decision.source_timestamp_ns = ready_->request.interpolation_timestamp_ns;
        decision.generation_request_id = ready_->request.request_id;
        decision.generation_deadline_ns = ready_->request.generation_deadline_ns;
        decision.presentation_deadline_ns = ready_->request.presentation_deadline_ns;
        trace = trace_for_generation_locked(*ready_, decision);
        trace.queue_depth = queue_depth_locked();
        ready_.reset();
        latest_opportunity_.reset();
    } else if (latest_opportunity_ && matches_target(*latest_opportunity_)) {
        bool trace_copied = false;
        if (active_ && active_->request.request_id == latest_opportunity_->request_id) {
            mark_missed_locked(*active_, true, opportunity.callback_timestamp_ns);
            trace = trace_for_generation_locked(*active_, decision);
            trace_copied = true;
        }
        if (ready_ && ready_->request.request_id == latest_opportunity_->request_id) {
            mark_missed_locked(*ready_, true, opportunity.callback_timestamp_ns);
            decision.retired_generation_request_ids.push_back(ready_->request.request_id);
            trace = trace_for_generation_locked(*ready_, decision);
            trace_copied = true;
            ready_.reset();
        }
        decision.disposition = PresentationDisposition::real_frame_fallback;
        decision.generation_request_id = latest_opportunity_->request_id;
        decision.generation_deadline_ns = latest_opportunity_->generation_deadline_ns;
        decision.presentation_deadline_ns = latest_opportunity_->presentation_deadline_ns;
        decision.source_frame_id = latest_opportunity_->previous.frame_id;
        decision.source_timestamp_ns = latest_opportunity_->previous.timestamp_ns;
        if (!trace_copied) {
            assign_request_fields(trace, *latest_opportunity_);
            trace.deadline_missed = false;
        }
        trace.decision_id = decision.decision_id;
        trace.disposition = decision.disposition;
        trace.source_timestamp_ns = decision.source_timestamp_ns;
        trace.target_presentation_ns = decision.target_presentation_ns;
        trace.render_submit_deadline_ns = opportunity.render_deadline_ns;
        trace.queue_depth = queue_depth_locked();
        ++real_frame_fallbacks_;
        latest_opportunity_.reset();
    } else if (const auto source = fallback_source_locked(
                   opportunity.target_presentation_ns, output_latency_locked(source_period_ns_))) {
        decision.disposition = PresentationDisposition::real_frame;
        decision.source_frame_id = source->stamp.frame_id;
        decision.source_timestamp_ns = source->stamp.timestamp_ns;
        trace.source_timestamp_ns = source->stamp.timestamp_ns;
        trace.current_source_frame_id = source->stamp.frame_id;
        trace.current_source_timestamp_ns = source->stamp.timestamp_ns;
        trace.disposition = decision.disposition;
        trace.queue_depth = queue_depth_locked();
    }

    if (decision.disposition == PresentationDisposition::no_frame) {
        trace.disposition = decision.disposition;
        trace.queue_depth = queue_depth_locked();
    }
    trace.decision_id = decision.decision_id;
    trace.target_presentation_ns = opportunity.target_presentation_ns;
    if (trace.generation_deadline_ns == kUnknownTimestamp) trace.generation_deadline_ns = decision.generation_deadline_ns;
    if (trace.presentation_deadline_ns == kUnknownTimestamp) trace.presentation_deadline_ns = decision.presentation_deadline_ns;

    std::size_t slot{};
    if (decision.generation_request_id != 0) {
        if (auto* generation_trace = find_trace_by_request_locked(decision.generation_request_id, &slot)) {
            generation_trace->decision_id = decision.decision_id;
            generation_trace->source_timestamp_ns = decision.source_timestamp_ns;
            generation_trace->target_presentation_ns = decision.target_presentation_ns;
            generation_trace->render_submit_deadline_ns = decision.render_submit_deadline_ns;
            generation_trace->generation_deadline_ns = decision.generation_deadline_ns;
            generation_trace->presentation_deadline_ns = decision.presentation_deadline_ns;
            generation_trace->disposition = decision.disposition;
            generation_trace->queue_depth = trace.queue_depth;
            generation_trace->deadline_missed = generation_trace->deadline_missed || trace.deadline_missed;
            if (decision.decision_id != 0) {
                decision_trace_slots_[decision.decision_id % traces_.size()] = slot;
            }
            return decision;
        }
    }
    (void)append_trace_locked(std::move(trace));
    return decision;
}

void PresentationScheduler::note_actual_presentation(
    const PresentationDecision& decision, std::int64_t actual_timestamp_ns) {
    if (actual_timestamp_ns == kUnknownTimestamp || decision.decision_id == 0 ||
        decision.disposition == PresentationDisposition::no_frame) {
        return;
    }
    std::scoped_lock lock(mutex_);
    if (!remember_terminal_decision_locked(decision.decision_id)) return;

    auto* trace = find_trace_by_decision_locked(decision.decision_id);
    if (decision.disposition == PresentationDisposition::generated_frame &&
        decision.presentation_deadline_ns != kUnknownTimestamp &&
        actual_timestamp_ns >= decision.presentation_deadline_ns) {
        if (!trace || !trace->deadline_missed) register_deadline_miss_locked(actual_timestamp_ns);
        if (trace) trace->deadline_missed = true;
    } else if (decision.disposition == PresentationDisposition::generated_frame) {
        consecutive_misses_ = 0;
    }

    ++actual_presentations_;
    last_actual_presentation_ns_ = actual_timestamp_ns;
    if (decision.disposition == PresentationDisposition::generated_frame) {
        ++generated_frames_presented_;
    } else {
        ++real_frames_presented_;
    }
    if (actual_timestamp_ns >= decision.source_timestamp_ns) {
        const auto latency = positive_difference(actual_timestamp_ns, decision.source_timestamp_ns);
        if (latency || actual_timestamp_ns == decision.source_timestamp_ns) {
            const std::int64_t sample = latency ? *latency : 0;
            if (added_latencies_.size() < config_.diagnostics_capacity) {
                added_latencies_.push_back(sample);
            } else {
                added_latencies_[latency_head_] = sample;
                latency_head_ = (latency_head_ + 1) % config_.diagnostics_capacity;
            }
            latency_stats_dirty_ = true;
        }
    }
    if (trace) {
        trace->actual_presentation_ns = actual_timestamp_ns;
        trace->disposition = decision.disposition;
    }
}

void PresentationScheduler::note_dropped_drawable(
    const PresentationDecision& decision, std::int64_t drop_timestamp_ns) {
    if (decision.decision_id == 0 || drop_timestamp_ns == kUnknownTimestamp ||
        decision.disposition == PresentationDisposition::no_frame) {
        return;
    }
    std::scoped_lock lock(mutex_);
    if (!remember_terminal_decision_locked(decision.decision_id)) return;

    auto* trace = find_trace_by_decision_locked(decision.decision_id);
    if (decision.disposition == PresentationDisposition::generated_frame) {
        ++dropped_generated_frames_;
        if (!trace || !trace->deadline_missed) register_deadline_miss_locked(drop_timestamp_ns);
        if (trace) trace->deadline_missed = true;
    } else {
        ++dropped_real_frames_;
    }
    if (trace) {
        trace->drop_timestamp_ns = drop_timestamp_ns;
        trace->disposition = PresentationDisposition::no_frame;
    }
}

DiagnosticsSnapshot PresentationScheduler::diagnostics() const {
    std::scoped_lock lock(mutex_);
    if (latency_stats_dirty_) {
        std::tie(cached_p50_ns_, cached_p95_ns_) = percentiles_50_95(added_latencies_);
        latency_stats_dirty_ = false;
    }
    std::vector<FrameTrace> recent;
    recent.reserve(trace_count_);
    const auto cap = traces_.size();
    if (trace_count_ < cap) {
        recent.insert(recent.end(), traces_.begin(), traces_.begin() + static_cast<std::ptrdiff_t>(trace_count_));
    } else if (cap > 0) {
        recent.insert(recent.end(), traces_.begin() + static_cast<std::ptrdiff_t>(trace_head_), traces_.end());
        recent.insert(recent.end(), traces_.begin(), traces_.begin() + static_cast<std::ptrdiff_t>(trace_head_));
    }
    return DiagnosticsSnapshot{
        .source_frames = submitted_frames_,
        .interpolation_submissions = interpolation_submissions_,
        .generated_frames_ready = generated_ready_count_,
        .target_presentations = target_presentations_,
        .actual_presentations = actual_presentations_,
        .deadline_misses = deadline_misses_,
        .dropped_generated_frames = dropped_generated_frames_,
        .dropped_real_frames = dropped_real_frames_,
        .real_frame_fallbacks = real_frame_fallbacks_,
        .real_frames_presented = real_frames_presented_,
        .generated_frames_presented = generated_frames_presented_,
        .recovery_count = recovery_count_,
        .queue_depth = queue_depth_locked(),
        .peak_queue_depth = peak_queue_depth_,
        .queue_capacity = queue_capacity_locked(),
        .last_source_timestamp_ns = last_source_timestamp_ns_,
        .last_interpolation_submission_ns = last_interpolation_submission_ns_,
        .last_gpu_start_ns = last_gpu_start_ns_,
        .last_gpu_end_ns = last_gpu_end_ns_,
        .last_generated_ready_ns = last_generated_ready_ns_,
        .last_target_presentation_ns = last_target_presentation_ns_,
        .last_actual_presentation_ns = last_actual_presentation_ns_,
        .p50_added_latency_ns = cached_p50_ns_,
        .p95_added_latency_ns = cached_p95_ns_,
        .recent_frames = std::move(recent),
    };
}

std::uint32_t PresentationScheduler::maximum_queue_depth() const noexcept { return queue_capacity_locked(); }

std::int64_t PresentationScheduler::output_latency_locked(std::int64_t source_period_ns) const {
    const auto period = source_period_ns > 0 ? source_period_ns : source_period_ns_;
    if (period <= 0) return 0;
    const long double factor =
        config_.policy == LatencyPolicy::quality ? 1.5L :
        config_.policy == LatencyPolicy::ultra_low_latency ? 0.75L : 1.0L;
    const auto value = static_cast<long double>(period) * factor;
    if (value >= static_cast<long double>(std::numeric_limits<std::int64_t>::max())) {
        return std::numeric_limits<std::int64_t>::max();
    }
    return static_cast<std::int64_t>(std::llround(value));
}

std::uint32_t PresentationScheduler::queue_depth_locked() const noexcept {
    return static_cast<std::uint32_t>(active_.has_value()) + static_cast<std::uint32_t>(ready_.has_value());
}

std::uint32_t PresentationScheduler::queue_capacity_locked() const noexcept { return 1; }

std::size_t PresentationScheduler::append_trace_locked(FrameTrace trace) {
    const auto cap = traces_.size();
    const std::size_t slot = trace_count_ < cap ? trace_count_++ : std::exchange(trace_head_, (trace_head_ + 1) % cap);
    if (trace.generation_request_id != 0) request_trace_slots_[trace.generation_request_id % cap] = slot;
    if (trace.decision_id != 0) decision_trace_slots_[trace.decision_id % cap] = slot;
    traces_[slot] = std::move(trace);
    return slot;
}

void PresentationScheduler::refresh_queue_peak_locked() {
    peak_queue_depth_ = std::max(peak_queue_depth_, queue_depth_locked());
}

void PresentationScheduler::mark_missed_locked(GenerationRecord& record, bool count_drop, std::int64_t observed_ns) {
    if (!record.missed) {
        record.missed = true;
        register_deadline_miss_locked(observed_ns);
        if (auto* trace = find_trace_by_request_locked(record.request.request_id)) trace->deadline_missed = true;
    }
    if (count_drop && !record.dropped) {
        record.dropped = true;
        ++dropped_generated_frames_;
    }
}

void PresentationScheduler::note_unscheduled_miss_locked(const GenerationRequest& request, std::int64_t now_ns) {
    if (now_ns >= request.generation_deadline_ns || active_ || ready_) register_deadline_miss_locked(now_ns);
}

bool PresentationScheduler::remember_terminal_decision_locked(std::uint64_t decision_id) {
    if (decision_id == 0 || decision_id >= next_decision_id_ ||
        next_decision_id_ - decision_id > terminal_decisions_.size()) {
        return false;
    }
    auto& terminal_id = terminal_decisions_[decision_id % terminal_decisions_.size()];
    if (terminal_id == decision_id) return false;
    terminal_id = decision_id;
    return true;
}

void PresentationScheduler::register_deadline_miss_locked(std::int64_t observed_ns) {
    ++deadline_misses_;
    if (consecutive_misses_ != std::numeric_limits<std::uint32_t>::max()) ++consecutive_misses_;
    if (consecutive_misses_ >= config_.consecutive_misses_to_disable) {
        const auto base = sources_.empty() ? observed_ns : std::max(observed_ns, last_source_timestamp_ns_);
        disabled_until_ns_ = saturating_add(base, config_.recovery_cooldown_ns);
    }
}

void PresentationScheduler::update_display_generation_locked(const DisplayOpportunity& opportunity) {
    if (!display_timing_seen_) {
        display_timing_seen_ = true;
        timing_generation_ = opportunity.timing_generation;
        refresh_period_ns_ = std::max<std::int64_t>(1, opportunity.refresh_period_ns);
        // Adopt initial display generation for pre-vsync queued work tagged with generation 0.
        if (active_ && active_->request.timing_generation == 0) active_->request.timing_generation = timing_generation_;
        if (ready_ && ready_->request.timing_generation == 0) ready_->request.timing_generation = timing_generation_;
        if (latest_opportunity_ && latest_opportunity_->timing_generation == 0) {
            latest_opportunity_->timing_generation = timing_generation_;
        }
        return;
    }
    if (timing_generation_ == opportunity.timing_generation) return;

    timing_generation_ = opportunity.timing_generation;
    auto retire_record = [&](std::optional<GenerationRecord>& rec, bool clear) {
        if (!rec) return;
        rec->stale = true;
        if (!rec->dropped) {
            rec->dropped = true;
            ++dropped_generated_frames_;
        }
        if (auto* trace = find_trace_by_request_locked(rec->request.request_id)) {
            trace->disposition = PresentationDisposition::no_frame;
        }
        if (clear) rec.reset();
    };
    retire_record(active_, false);
    retire_record(ready_, true);
    latest_opportunity_.reset();
    refresh_period_ns_ = std::max<std::int64_t>(1, opportunity.refresh_period_ns);
}

FrameTrace* PresentationScheduler::find_trace_by_request_locked(
    std::uint64_t request_id, std::size_t* out_slot) noexcept {
    if (request_id == 0 || trace_count_ == 0) return nullptr;
    const auto slot = request_trace_slots_[request_id % traces_.size()];
    if (slot >= trace_count_ || traces_[slot].generation_request_id != request_id) return nullptr;
    if (out_slot) *out_slot = slot;
    return &traces_[slot];
}

FrameTrace* PresentationScheduler::find_trace_by_decision_locked(std::uint64_t decision_id) noexcept {
    if (decision_id == 0 || trace_count_ == 0) return nullptr;
    // Both callers first admit only the last capacity decisions. Their IDs
    // have distinct residues, so a mismatch means the trace was recycled.
    const auto slot = decision_trace_slots_[decision_id % traces_.size()];
    return slot < trace_count_ && traces_[slot].decision_id == decision_id ? &traces_[slot] : nullptr;
}

FrameTrace PresentationScheduler::trace_for_generation_locked(
    const GenerationRecord& record, const PresentationDecision& decision) const {
    FrameTrace trace;
    assign_request_fields(trace, record.request);
    trace.decision_id = decision.decision_id;
    trace.source_timestamp_ns = decision.source_timestamp_ns;
    trace.interpolation_submission_ns = record.submitted_ns;
    trace.gpu_start_ns = record.gpu_start_ns;
    trace.gpu_end_ns = record.gpu_end_ns;
    trace.generated_ready_ns = record.ready_ns;
    trace.target_presentation_ns = decision.target_presentation_ns;
    trace.disposition = decision.disposition;
    trace.queue_depth = queue_depth_locked();
    trace.deadline_missed = record.missed;
    return trace;
}

std::optional<PresentationScheduler::SourceRecord> PresentationScheduler::fallback_source_locked(
    std::int64_t target_presentation_ns, std::int64_t latency_ns) const {
    const auto content_timestamp = saturating_add(target_presentation_ns, -latency_ns);
    for (auto it = sources_.rbegin(); it != sources_.rend(); ++it) {
        if (it->stamp.timestamp_ns <= content_timestamp) return *it;
    }
    return sources_.empty() ? std::nullopt : std::optional<SourceRecord>{sources_.front()};
}

} // namespace framegen::pacing
