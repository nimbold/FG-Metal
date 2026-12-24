#include "temporal_quality_controller.hpp"
#include "timestamp_math.hpp"

#include <algorithm>
#include <cstdint>

namespace framegen::quality {
namespace {

using time_math::distance;

std::int64_t interpolate_timestamp(const FrameSubmission& submission) noexcept {
    if (submission.interpolation_timestamp_ns != unknown_timestamp_ns) {
        return submission.interpolation_timestamp_ns;
    }
    return time_math::interpolate(submission.previous.timing.timestamp_ns,
                                  submission.current.timing.timestamp_ns, submission.interpolation);
}

long double source_cadence(const FrameSubmission& submission) noexcept {
    const auto seq_delta = submission.current.timing.sequence - submission.previous.timing.sequence;
    if (seq_delta == 0) return 0.0L;
    return static_cast<long double>(distance(submission.previous.timing.timestamp_ns,
                                             submission.current.timing.timestamp_ns)) /
           static_cast<long double>(seq_delta);
}

bool enabled(const TemporalQualityOptions& options) noexcept {
    return options.policy != TemporalQualityPolicy::disabled ||
           options.debug_visualization != TemporalQualityDebugVisualization::disabled;
}

} // namespace

TemporalQualityPlan TemporalQualityController::begin(
    const FrameSubmission& submission, const TextureDescriptor& descriptor,
    bool asynchronous_reset_requested) const noexcept {
    TemporalQualityPlan plan;
    plan.enabled = enabled(submission.temporal_quality);
    plan.target_timestamp_ns = interpolate_timestamp(submission);
    if (!plan.enabled) return plan;

    const auto& previous = submission.previous.timing;
    const auto& current = submission.current.timing;
    const auto metadata = submission.current.color_metadata;
    const auto new_cadence = source_cadence(submission);

    const bool same_pair = has_state_ && previous.clock_domain == clock_domain_ &&
        previous.sequence == previous_sequence_ && current.sequence == current_sequence_ &&
        previous.timestamp_ns == previous_timestamp_ns_ && current.timestamp_ns == current_timestamp_ns_;
    const bool follows_pair = has_state_ && previous.clock_domain == clock_domain_ &&
        previous.sequence == current_sequence_ && previous.timestamp_ns == current_timestamp_ns_ &&
        current.sequence > current_sequence_ && current.timestamp_ns > current_timestamp_ns_;
    const bool target_is_new = !has_state_ || plan.target_timestamp_ns > last_target_timestamp_ns_;
    const bool duplicate_target = has_state_ && same_pair && plan.target_timestamp_ns == last_target_timestamp_ns_;
    // Sequence numbers and timestamp epochs are local to a clock domain.
    const bool stale_submission = has_state_ && previous.clock_domain == clock_domain_ &&
        !submission.reset_history &&
        (plan.target_timestamp_ns < last_target_timestamp_ns_ ||
         current.sequence < current_sequence_ || current.timestamp_ns < current_timestamp_ns_);

    const bool descriptor_changed = has_state_ &&
        (descriptor.width != descriptor_.width || descriptor.height != descriptor_.height ||
         descriptor.format != descriptor_.format || descriptor.color_space != descriptor_.color_space ||
         descriptor.alpha_mode != descriptor_.alpha_mode);
    const bool color_changed = has_state_ &&
        (metadata.transfer_function != color_metadata_.transfer_function ||
         metadata.dynamic_range != color_metadata_.dynamic_range);
    const bool clock_changed = has_state_ && previous.clock_domain != clock_domain_;
    const bool policy_changed = has_state_ &&
        (policy_ != submission.temporal_quality.policy || active_ != plan.enabled || hud_mode_ != submission.hud_options.mode);
    const bool timeline_discontinuity = has_state_ && !same_pair && !follows_pair;
    const bool severe_timestamp_discontinuity = has_state_ && source_cadence_ns_ > 0.0L && new_cadence > 0.0L &&
        (new_cadence > source_cadence_ns_ * 4.0L || new_cadence * 4.0L < source_cadence_ns_);

    plan.stale_submission = stale_submission;
    plan.force_real_fallback = stale_submission || submission.reset_history ||
        asynchronous_reset_requested || descriptor_changed || color_changed || clock_changed ||
        (!submission.reset_history && (policy_changed || timeline_discontinuity || severe_timestamp_discontinuity));
    plan.force_reset = stale_submission || submission.reset_history || asynchronous_reset_requested ||
        !has_state_ || descriptor_changed || color_changed || clock_changed ||
        policy_changed || timeline_discontinuity || severe_timestamp_discontinuity;
    plan.use_history = has_state_ && active_ && !plan.force_reset &&
        plan.target_timestamp_ns > last_target_timestamp_ns_ && (same_pair || follows_pair);
    plan.reuse_cached_output = has_state_ && active_ && duplicate_target && !plan.force_reset;
    plan.advance_history = !stale_submission && (target_is_new || plan.force_reset);
    if (has_state_ && target_is_new) {
        const auto source_span = distance(previous.timestamp_ns, current.timestamp_ns);
        if (source_span != 0) {
            const auto target_delta = static_cast<long double>(distance(last_target_timestamp_ns_, plan.target_timestamp_ns));
            plan.history_time_scale = static_cast<float>(std::clamp(target_delta / static_cast<long double>(source_span), 0.0L, 2.0L));
        }
    }
    return plan;
}

void TemporalQualityController::commit(const FrameSubmission& submission, const TextureDescriptor& descriptor,
                                       const TemporalQualityPlan& plan) noexcept {
    if (!plan.enabled) { reset(); return; }
    if (!plan.advance_history) return;
    has_state_ = true;
    active_ = true;
    policy_ = submission.temporal_quality.policy;
    hud_mode_ = submission.hud_options.mode;
    descriptor_ = descriptor;
    color_metadata_ = submission.current.color_metadata;
    clock_domain_ = submission.current.timing.clock_domain;
    previous_sequence_ = submission.previous.timing.sequence;
    current_sequence_ = submission.current.timing.sequence;
    previous_timestamp_ns_ = submission.previous.timing.timestamp_ns;
    current_timestamp_ns_ = submission.current.timing.timestamp_ns;
    last_target_timestamp_ns_ = plan.target_timestamp_ns;
    source_cadence_ns_ = source_cadence(submission);
}

void TemporalQualityController::reset() noexcept { *this = TemporalQualityController{}; }

} // namespace framegen::quality
