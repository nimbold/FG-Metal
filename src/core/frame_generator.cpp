#include "framegen/frame_generator.hpp"

#include <array>
#include <cmath>
#include <cstdint>
#include <new>
#include <utility>

namespace framegen {
namespace {

Error error(ErrorCode code, const char* message) { return Error{code, message}; }

std::uint64_t timestamp_distance(std::int64_t lower, std::int64_t upper) noexcept {
    return static_cast<std::uint64_t>(upper) - static_cast<std::uint64_t>(lower);
}

template <typename T>
bool same_device(const T& resource, const FrameGenerationBackend& backend) {
    return resource.backend_id() == backend.backend_id() &&
           resource.device_id() == backend.device_id();
}

bool compatible_frame_descriptions(const TextureDescriptor& a, const TextureDescriptor& b) {
    return a.width == b.width && a.height == b.height && a.format == b.format &&
           a.color_space == b.color_space && a.alpha_mode == b.alpha_mode;
}

bool valid_hud_options(const HudOptions& o) {
    const auto mode = static_cast<std::uint8_t>(o.mode);
    const auto src = static_cast<std::uint8_t>(o.ui_source);
    const auto dbg = static_cast<std::uint8_t>(o.debug_visualization);
    return mode <= static_cast<std::uint8_t>(HudMode::automatic_protection) &&
           src <= static_cast<std::uint8_t>(UiTemporalSource::nearest_presentation) &&
           dbg <= static_cast<std::uint8_t>(HudDebugVisualization::final_composite) &&
           (o.mode != HudMode::no_hud_knowledge ||
            o.debug_visualization == HudDebugVisualization::disabled ||
            o.debug_visualization == HudDebugVisualization::final_composite);
}

bool valid_temporal_quality_options(const TemporalQualityOptions& o) {
    return static_cast<std::uint8_t>(o.policy) <= static_cast<std::uint8_t>(TemporalQualityPolicy::nearest_endpoint_fallback) &&
           static_cast<std::uint8_t>(o.debug_visualization) <= static_cast<std::uint8_t>(TemporalQualityDebugVisualization::confidence_classes);
}

} // namespace

Result<FrameGenerator> FrameGenerator::create(std::shared_ptr<FrameGenerationBackend> backend) {
    if (!backend) return std::unexpected(error(ErrorCode::invalid_argument, "frame generation backend must not be null"));
    if (backend->backend_id().empty()) return std::unexpected(error(ErrorCode::invalid_argument, "backend identifier must not be empty"));
    if (backend->device_id() == 0) return std::unexpected(error(ErrorCode::invalid_argument, "backend device identifier must be non-zero"));
    try {
        auto stream_state = backend->create_stream_state();
        return FrameGenerator(std::move(backend), std::move(stream_state));
    } catch (const std::bad_alloc&) {
        return std::unexpected(error(ErrorCode::allocation_failure, "backend stream state allocation failed"));
    }
}

FrameGenerator::FrameGenerator(const FrameGenerator& other)
    : backend_(other.backend_),
      stream_state_(backend_ ? backend_->create_stream_state() : nullptr) {}

FrameGenerator& FrameGenerator::operator=(const FrameGenerator& other) {
    if (this == &other) return *this;
    auto stream_state = other.backend_ ? other.backend_->create_stream_state() : std::shared_ptr<BackendStreamState>{};
    backend_ = other.backend_;
    stream_state_ = std::move(stream_state);
    return *this;
}

Result<GeneratedFrame> FrameGenerator::submit(const FrameSubmission& submission) {
    if (!backend_) {
        return std::unexpected(error(ErrorCode::invalid_argument, "frame generator has no active backend"));
    }
    const auto& previous = submission.previous.texture;
    const auto& current = submission.current.texture;
    if (!previous || !current) {
        return std::unexpected(error(ErrorCode::invalid_argument, "both input textures must be valid"));
    }
    if (!std::isfinite(submission.interpolation) || submission.interpolation < 0.0F || submission.interpolation > 1.0F) {
        return std::unexpected(error(ErrorCode::invalid_argument, "interpolation must be finite and in [0, 1]"));
    }
    if (!valid_hud_options(submission.hud_options)) {
        return std::unexpected(error(ErrorCode::invalid_argument, "HUD mode, UI source, or debug visualization is invalid"));
    }
    if (!valid_temporal_quality_options(submission.temporal_quality)) {
        return std::unexpected(error(ErrorCode::invalid_argument, "temporal quality policy or debug visualization is invalid"));
    }
    const auto& prev_t = submission.previous.timing;
    const auto& curr_t = submission.current.timing;
    if (prev_t.clock_domain == 0 || curr_t.clock_domain == 0 || prev_t.clock_domain != curr_t.clock_domain) {
        return std::unexpected(error(ErrorCode::invalid_argument, "input timestamps must share a non-zero clock domain"));
    }
    if (curr_t.sequence <= prev_t.sequence || curr_t.timestamp_ns == unknown_timestamp_ns ||
        prev_t.timestamp_ns == unknown_timestamp_ns || curr_t.timestamp_ns <= prev_t.timestamp_ns) {
        return std::unexpected(error(ErrorCode::invalid_argument, "source sequence and timestamps must be known and increase"));
    }
    if (submission.interpolation_timestamp_ns != unknown_timestamp_ns) {
        if (submission.interpolation_timestamp_ns <= prev_t.timestamp_ns ||
            submission.interpolation_timestamp_ns >= curr_t.timestamp_ns) {
            return std::unexpected(error(ErrorCode::invalid_argument, "interpolation timestamp must be strictly between the source timestamps"));
        }
        const auto interval = timestamp_distance(prev_t.timestamp_ns, curr_t.timestamp_ns);
        const auto offset = timestamp_distance(prev_t.timestamp_ns, submission.interpolation_timestamp_ns);
        if (std::abs(static_cast<long double>(offset) / static_cast<long double>(interval) -
                     static_cast<long double>(submission.interpolation)) > 1.0e-6L) {
            return std::unexpected(error(ErrorCode::invalid_argument, "interpolation fraction must match the supplied interpolation timestamp"));
        }
    }
    if (previous.backend_id() != current.backend_id() || previous.device_id() != current.device_id()) {
        return std::unexpected(error(ErrorCode::incompatible_resource, "input textures belong to different backend devices"));
    }
    if (!same_device(previous, *backend_)) {
        return std::unexpected(error(ErrorCode::incompatible_resource, "input textures do not belong to this generator device"));
    }
    if (!compatible_frame_descriptions(previous.descriptor(), current.descriptor())) {
        return std::unexpected(error(ErrorCode::incompatible_resource, "input texture descriptions must match"));
    }

    const std::array<const Texture*, 10> optional_textures{
        &submission.previous.optional_inputs.motion_vectors, &submission.previous.optional_inputs.depth,
        &submission.previous.optional_inputs.ui_texture, &submission.previous.optional_inputs.ui_mask,
        &submission.previous.optional_inputs.reactive_mask, &submission.current.optional_inputs.motion_vectors,
        &submission.current.optional_inputs.depth, &submission.current.optional_inputs.ui_texture,
        &submission.current.optional_inputs.ui_mask, &submission.current.optional_inputs.reactive_mask,
    };
    for (const auto* tex : optional_textures) {
        if (*tex && !same_device(*tex, *backend_)) {
            return std::unexpected(error(ErrorCode::incompatible_resource, "optional input texture belongs to another backend device"));
        }
    }
    if (submission.hud_options.mode == HudMode::explicit_ui_plane) {
        const auto& prev_ui = submission.previous.optional_inputs.ui_texture;
        const auto& curr_ui = submission.current.optional_inputs.ui_texture;
        if (!prev_ui || !curr_ui) {
            return std::unexpected(error(ErrorCode::invalid_argument, "explicit UI-plane mode requires a UI texture on both source frames"));
        }
        const auto scene_desc = previous.descriptor();
        const auto p_desc = prev_ui.descriptor();
        const auto c_desc = curr_ui.descriptor();
        if (p_desc.width != scene_desc.width || p_desc.height != scene_desc.height ||
            c_desc.width != scene_desc.width || c_desc.height != scene_desc.height ||
            p_desc.format != c_desc.format || p_desc.color_space != c_desc.color_space ||
            p_desc.alpha_mode != c_desc.alpha_mode) {
            return std::unexpected(error(ErrorCode::incompatible_resource, "explicit UI planes must match scene dimensions and each other"));
        }
    }
    for (const auto& dep : submission.gpu_dependencies) {
        if (!dep) return std::unexpected(error(ErrorCode::invalid_argument, "GPU dependencies must not contain null points"));
        if (!same_device(*dep, *backend_)) {
            return std::unexpected(error(ErrorCode::incompatible_resource, "GPU dependency belongs to another backend device"));
        }
    }

    FrameSubmission backend_submission;
    try {
        backend_submission = submission;
    } catch (const std::bad_alloc&) {
        return std::unexpected(error(ErrorCode::allocation_failure, "backend submission copy allocation failed"));
    }
    backend_submission.backend_stream_state = stream_state_;
    auto generated = backend_->submit(backend_submission);
    if (!generated) return std::unexpected(generated.error());

    auto& frame = *generated;
    if (!frame.texture) return std::unexpected(error(ErrorCode::backend_failure, "backend returned an invalid output texture"));
    if (!same_device(frame.texture, *backend_)) {
        return std::unexpected(error(ErrorCode::backend_failure, "backend returned a texture from another device"));
    }
    if (!compatible_frame_descriptions(previous.descriptor(), frame.texture.descriptor())) {
        return std::unexpected(error(ErrorCode::backend_failure, "backend output description does not match the input frames"));
    }
    if (frame.texture.resource_identity() == previous.resource_identity() ||
        frame.texture.resource_identity() == current.resource_identity()) {
        return std::unexpected(error(ErrorCode::backend_failure, "backend output must not alias either input texture"));
    }
    if (!frame.completion) return std::unexpected(error(ErrorCode::backend_failure, "backend must return a GPU completion handle"));
    if (!same_device(*frame.completion, *backend_)) {
        return std::unexpected(error(ErrorCode::backend_failure, "backend returned a completion point from another device"));
    }
    return std::move(frame);
}

std::string_view FrameGenerator::backend_id() const noexcept { return backend_ ? backend_->backend_id() : std::string_view{}; }
std::uint64_t FrameGenerator::device_id() const noexcept { return backend_ ? backend_->device_id() : 0; }

} // namespace framegen
