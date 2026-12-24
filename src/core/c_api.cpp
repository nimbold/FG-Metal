#include "framegen/api.h"

#include "backend_registry.hpp"
#include "framegen/frame_generator.hpp"

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstddef>
#include <cstring>
#include <deque>
#include <limits>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <unordered_map>
#include <utility>
#include <vector>

namespace {

using namespace framegen;

constexpr framegen_capability_flags_t kOptionalInputMask =
    FRAMEGEN_CAP_MOTION_VECTORS | FRAMEGEN_CAP_DEPTH | FRAMEGEN_CAP_UI_PLANE |
    FRAMEGEN_CAP_UI_MASK | FRAMEGEN_CAP_REACTIVE_MASK |
    FRAMEGEN_CAP_CAMERA_MATRICES | FRAMEGEN_CAP_JITTER | FRAMEGEN_CAP_EXPOSURE;
constexpr framegen_capability_flags_t kKnownCapabilityMask =
    FRAMEGEN_CAP_COLOR_ONLY | kOptionalInputMask | FRAMEGEN_CAP_HDR |
    FRAMEGEN_CAP_ARBITRARY_INTERPOLATION_TIME |
    FRAMEGEN_CAP_AUTOMATIC_HUD_PROTECTION |
    FRAMEGEN_CAP_HUD_DEBUG_VISUALIZATION |
    FRAMEGEN_CAP_TEMPORAL_QUALITY_CONTROLLER;
constexpr framegen_capability_flags_t kKnownInputMask = kOptionalInputMask;

thread_local std::array<char, 1024> g_last_error{};
thread_local std::size_t g_last_error_length{};

framegen_status_t fail(framegen_status_t status, std::string_view message) noexcept {
    g_last_error_length = std::min(message.size(), g_last_error.size() - 1);
    if (g_last_error_length != 0) std::memcpy(g_last_error.data(), message.data(), g_last_error_length);
    g_last_error[g_last_error_length] = '\0';
    return status;
}

framegen_status_t succeed() noexcept { g_last_error_length = 0; g_last_error[0] = '\0'; return FRAMEGEN_STATUS_OK; }

template <typename T>
bool valid_struct(const T* v) { return v != nullptr && v->struct_size >= sizeof(T) && v->struct_version == FRAMEGEN_ABI_VERSION; }

template <typename F>
framegen_status_t guarded(F&& fn) noexcept {
    try { return fn(); }
    catch (const std::bad_alloc&) { return fail(FRAMEGEN_STATUS_INTERNAL_ERROR, "allocation failed in Framegen API"); }
    catch (const std::exception& e) { return fail(FRAMEGEN_STATUS_INTERNAL_ERROR, e.what()); }
    catch (...) { return fail(FRAMEGEN_STATUS_INTERNAL_ERROR, "unknown exception in Framegen API"); }
}

template <typename T>
void initialize_output(T& v) {
    const std::uint32_t size = v.struct_size;
    std::memset(&v, 0, std::min<std::size_t>(size, sizeof(T)));
    v.struct_size = size;
    v.struct_version = FRAMEGEN_ABI_VERSION;
}

bool has_paired_callbacks(framegen_handle_retain_fn r, framegen_handle_release_fn rel) { return (r == nullptr) == (rel == nullptr); }

class NativeLease final {
public:
    NativeLease(void* h, void* ud, framegen_handle_retain_fn r, framegen_handle_release_fn rel)
        : handle_(h), user_data_(ud), release_(rel) { if (r) r(ud, h); }
    ~NativeLease() { if (release_) try { release_(user_data_, handle_); } catch (...) {} }
    NativeLease(const NativeLease&) = delete;
    NativeLease& operator=(const NativeLease&) = delete;
private:
    void* handle_{};
    void* user_data_{};
    framegen_handle_release_fn release_{};
};

std::optional<PixelFormat> to_pixel_format(std::uint32_t format) {
    constexpr std::array<std::pair<std::uint32_t, PixelFormat>, 18> kTable{{
        {FRAMEGEN_PIXEL_FORMAT_R8_UNORM, PixelFormat::r8_unorm}, {FRAMEGEN_PIXEL_FORMAT_RG8_UNORM, PixelFormat::rg8_unorm},
        {FRAMEGEN_PIXEL_FORMAT_RGBA8_UNORM, PixelFormat::rgba8_unorm}, {FRAMEGEN_PIXEL_FORMAT_RGBA8_UNORM_SRGB, PixelFormat::rgba8_unorm_srgb},
        {FRAMEGEN_PIXEL_FORMAT_BGRA8_UNORM, PixelFormat::bgra8_unorm}, {FRAMEGEN_PIXEL_FORMAT_BGRA8_UNORM_SRGB, PixelFormat::bgra8_unorm_srgb},
        {FRAMEGEN_PIXEL_FORMAT_RGB10A2_UNORM, PixelFormat::rgb10a2_unorm}, {FRAMEGEN_PIXEL_FORMAT_BGR10A2_UNORM, PixelFormat::bgr10a2_unorm},
        {FRAMEGEN_PIXEL_FORMAT_RG11B10_FLOAT, PixelFormat::rg11b10_float}, {FRAMEGEN_PIXEL_FORMAT_RGBA16_FLOAT, PixelFormat::rgba16_float},
        {FRAMEGEN_PIXEL_FORMAT_RGBA32_FLOAT, PixelFormat::rgba32_float}, {FRAMEGEN_PIXEL_FORMAT_R16_FLOAT, PixelFormat::r16_float},
        {FRAMEGEN_PIXEL_FORMAT_RG16_FLOAT, PixelFormat::rg16_float}, {FRAMEGEN_PIXEL_FORMAT_RG32_FLOAT, PixelFormat::rg32_float},
        {FRAMEGEN_PIXEL_FORMAT_R32_FLOAT, PixelFormat::r32_float}, {FRAMEGEN_PIXEL_FORMAT_D16_UNORM, PixelFormat::d16_unorm},
        {FRAMEGEN_PIXEL_FORMAT_D32_FLOAT, PixelFormat::d32_float}, {FRAMEGEN_PIXEL_FORMAT_D24_UNORM_S8_UINT, PixelFormat::d24_unorm_s8_uint},
    }};
    for (const auto& [k, v] : kTable) if (k == format) return v;
    return std::nullopt;
}

std::optional<ColorSpace> to_color_space(const framegen_image_t& img) {
    if (img.color_space == FRAMEGEN_COLOR_SPACE_SRGB)
        return img.transfer_function == FRAMEGEN_TRANSFER_LINEAR ? ColorSpace::linear_srgb : ColorSpace::srgb;
    if (img.color_space == FRAMEGEN_COLOR_SPACE_DISPLAY_P3) return ColorSpace::display_p3;
    if (img.color_space == FRAMEGEN_COLOR_SPACE_REC2020) {
        if (img.transfer_function == FRAMEGEN_TRANSFER_PQ) return ColorSpace::rec2020_pq;
        if (img.transfer_function == FRAMEGEN_TRANSFER_HLG) return ColorSpace::rec2020_hlg;
        return ColorSpace::rec2020;
    }
    return std::nullopt;
}

std::optional<AlphaMode> to_alpha_mode(std::uint32_t m) {
    constexpr std::array<AlphaMode, 4> kM{AlphaMode::unknown, AlphaMode::opaque, AlphaMode::straight, AlphaMode::premultiplied};
    return (m >= 1 && m < kM.size()) ? std::optional{kM[m]} : std::nullopt;
}

TransferFunction to_transfer_function(std::uint32_t t) {
    constexpr std::array<TransferFunction, 5> kT{
        TransferFunction::unknown, TransferFunction::linear, TransferFunction::srgb, TransferFunction::pq, TransferFunction::hlg};
    return t < kT.size() ? kT[t] : TransferFunction::unknown;
}

DynamicRange to_dynamic_range(std::uint32_t r) {
    return r == FRAMEGEN_DYNAMIC_RANGE_SDR ? DynamicRange::sdr : (r == FRAMEGEN_DYNAMIC_RANGE_HDR ? DynamicRange::hdr : DynamicRange::unknown);
}

std::uint64_t timestamp_distance(std::int64_t lo, std::int64_t hi) { return static_cast<std::uint64_t>(hi) - static_cast<std::uint64_t>(lo); }
bool is_known_timestamp(std::int64_t ts) noexcept { return ts != FRAMEGEN_TIMESTAMP_UNKNOWN; }

bool valid_sync_none_ready(const framegen_sync_point_t& s) {
    return !s.native_handle && !s.user_data && !s.retain && !s.release && s.value == 0;
}

bool valid_image_metadata(const framegen_image_t& img, const framegen_backend_info_t& bi, bool color) {
    if (!valid_struct(&img) || !valid_struct(&img.resource) || img.width == 0 || img.height == 0 ||
        img.width > bi.max_width || img.height > bi.max_height || !to_pixel_format(img.pixel_format) ||
        img.resource.backend_type != bi.backend_type || img.resource.resource_type != FRAMEGEN_RESOURCE_TEXTURE_2D ||
        !img.resource.native_handle || img.resource.device_id == 0 ||
        !has_paired_callbacks(img.resource.retain, img.resource.release)) return false;
    if (!color) {
        return img.color_space <= FRAMEGEN_COLOR_SPACE_REC2020 && img.transfer_function <= FRAMEGEN_TRANSFER_HLG &&
               img.dynamic_range <= FRAMEGEN_DYNAMIC_RANGE_HDR && img.alpha_mode <= FRAMEGEN_ALPHA_PREMULTIPLIED;
    }
    return to_color_space(img) && img.transfer_function != FRAMEGEN_TRANSFER_UNKNOWN &&
           (img.dynamic_range == FRAMEGEN_DYNAMIC_RANGE_SDR || img.dynamic_range == FRAMEGEN_DYNAMIC_RANGE_HDR) &&
           to_alpha_mode(img.alpha_mode);
}

bool backend_supports_format(const framegen_backend_info_t& bi, std::uint32_t f) {
    return f < 64 && (bi.supported_pixel_formats & FRAMEGEN_PIXEL_FORMAT_BIT(f)) != 0;
}

bool valid_auxiliary_format(framegen_capability_flags_t role, std::uint32_t f) {
    if (role == FRAMEGEN_INPUT_MOTION_VECTORS)
        return f == FRAMEGEN_PIXEL_FORMAT_RG8_UNORM || f == FRAMEGEN_PIXEL_FORMAT_RG16_FLOAT || f == FRAMEGEN_PIXEL_FORMAT_RG32_FLOAT;
    if (role == FRAMEGEN_INPUT_DEPTH)
        return f == FRAMEGEN_PIXEL_FORMAT_R16_FLOAT || f == FRAMEGEN_PIXEL_FORMAT_R32_FLOAT ||
               f == FRAMEGEN_PIXEL_FORMAT_D16_UNORM || f == FRAMEGEN_PIXEL_FORMAT_D32_FLOAT || f == FRAMEGEN_PIXEL_FORMAT_D24_UNORM_S8_UINT;
    if (role == FRAMEGEN_INPUT_UI_PLANE)
        return f == FRAMEGEN_PIXEL_FORMAT_RGBA8_UNORM || f == FRAMEGEN_PIXEL_FORMAT_RGBA8_UNORM_SRGB ||
               f == FRAMEGEN_PIXEL_FORMAT_BGRA8_UNORM || f == FRAMEGEN_PIXEL_FORMAT_BGRA8_UNORM_SRGB ||
               f == FRAMEGEN_PIXEL_FORMAT_RGB10A2_UNORM || f == FRAMEGEN_PIXEL_FORMAT_BGR10A2_UNORM ||
               f == FRAMEGEN_PIXEL_FORMAT_RG11B10_FLOAT || f == FRAMEGEN_PIXEL_FORMAT_RGBA16_FLOAT || f == FRAMEGEN_PIXEL_FORMAT_RGBA32_FLOAT;
    if (role == FRAMEGEN_INPUT_UI_MASK || role == FRAMEGEN_INPUT_REACTIVE_MASK)
        return f == FRAMEGEN_PIXEL_FORMAT_R8_UNORM || f == FRAMEGEN_PIXEL_FORMAT_R16_FLOAT || f == FRAMEGEN_PIXEL_FORMAT_R32_FLOAT;
    return false;
}

bool same_image_metadata(const framegen_image_t& a, const framegen_image_t& b) {
    return a.width == b.width && a.height == b.height && a.pixel_format == b.pixel_format &&
           a.color_space == b.color_space && a.transfer_function == b.transfer_function &&
           a.dynamic_range == b.dynamic_range && a.alpha_mode == b.alpha_mode;
}

struct FrameRecord {
    std::vector<std::shared_ptr<NativeLease>> leases;
    framegen_source_frame_t source{};
    FrameInput input;
    std::shared_ptr<const GpuSyncPoint> render_dependency;
    std::uint64_t history_generation{};
};

struct ContextImpl;

struct TicketImpl {
    std::weak_ptr<ContextImpl> context;
    std::uint64_t id{}, previous_frame_id{}, current_frame_id{}, history_generation{}, clock_domain{};
    std::int64_t interpolation_ns{}, desired_presentation_ns{}, deadline_ns{};
    std::shared_ptr<FrameRecord> previous_source, current_source;
    GeneratedFrame generated;
    std::uint32_t status{FRAMEGEN_TICKET_PENDING};
    framegen_status_t error_status{FRAMEGEN_STATUS_OK};
    bool gpu_completed{}, gpu_counted_in_flight{true}, client_released{}, presentation_notified{}, consumer_finished{true};
    std::shared_ptr<NativeLease> consumer_lease;
    std::shared_ptr<const GpuSyncPoint> consumer_completion;
};

struct ContextImpl : std::enable_shared_from_this<ContextImpl> {
    std::mutex backend_operation_mutex, mutex;
    // Destroyed last so backend/generator teardown runs while the native device lease is still held.
    std::shared_ptr<NativeLease> device_lease;
    std::shared_ptr<detail::BackendProvider> provider;
    detail::BackendInstance backend;
    framegen_backend_info_t backend_info{};
    std::unique_ptr<FrameGenerator> generator;
    framegen_capability_result_t capabilities{};
    framegen_context_config_t config{};
    framegen_hud_options_t hud_options{};
    framegen_temporal_quality_options_t temporal_quality_options{};
    std::deque<std::shared_ptr<FrameRecord>> frames;
    std::unordered_map<std::uint64_t, std::shared_ptr<TicketImpl>> tickets;
    framegen_statistics_t statistics{};
    std::uint64_t device_id{}, history_generation{1}, last_source_frame_id{}, next_ticket_id{1};
    std::uint64_t last_backend_history_generation{}, stream_id{}, clock_domain{};
    std::shared_ptr<ContextImpl> emergency_retirement_hold;
    std::uint32_t max_in_flight{2}, history_capacity{4}, active_in_flight{}, pending_submissions{};
    bool configured{}, device_lost{}, destroyed{};
};

void refresh_ticket_locked(ContextImpl& state, TicketImpl& ticket) {
    if (!ticket.gpu_completed && ticket.generated.completion) {
        const auto c = ticket.generated.completion->poll_status();
        if (c == GpuCompletionStatus::complete || c == GpuCompletionStatus::failed) {
            ticket.gpu_completed = true;
            if (ticket.gpu_counted_in_flight) {
                ticket.gpu_counted_in_flight = false;
                if (state.active_in_flight != 0) --state.active_in_flight;
            }
            if (c == GpuCompletionStatus::failed && ticket.status == FRAMEGEN_TICKET_PENDING) {
                ticket.status = FRAMEGEN_TICKET_FAILED;
                ticket.error_status = FRAMEGEN_STATUS_BACKEND_ERROR;
                ++state.statistics.failed_requests;
            } else if (c == GpuCompletionStatus::complete) {
                if (auto elapsed = ticket.generated.completion->gpu_execution_time_ns()) {
                    state.statistics.gpu_execution_time_ns += *elapsed;
                    ++state.statistics.gpu_execution_time_samples;
                }
            }
        }
    }
    if (!ticket.consumer_finished && ticket.consumer_completion) {
        ticket.consumer_finished = ticket.consumer_completion->is_signaled().value_or(false);
    }
}

framegen_status_t validate_generated_presentation_locked(
    ContextImpl& state, TicketImpl& ticket, std::int64_t presentation_timestamp_ns) {
    refresh_ticket_locked(state, ticket);
    if (ticket.status == FRAMEGEN_TICKET_PENDING || ticket.status == FRAMEGEN_TICKET_READY) {
        if (presentation_timestamp_ns >= ticket.deadline_ns) {
            ticket.status = FRAMEGEN_TICKET_DEADLINE_MISSED;
            ++state.statistics.deadline_misses;
            return fail(FRAMEGEN_STATUS_INVALID_STATE, "generated output cannot be presented at or after its deadline");
        }
        return FRAMEGEN_STATUS_OK;
    }
    if (ticket.status == FRAMEGEN_TICKET_DEADLINE_MISSED) return fail(FRAMEGEN_STATUS_INVALID_STATE, "a deadline-missed generated output cannot be presented");
    if (ticket.status == FRAMEGEN_TICKET_INVALIDATED) return fail(FRAMEGEN_STATUS_STALE_FRAME, "an output from invalidated history cannot be presented");
    if (ticket.status == FRAMEGEN_TICKET_FAILED) return fail(FRAMEGEN_STATUS_INVALID_STATE, "a failed generated frame cannot be presented");
    return fail(FRAMEGEN_STATUS_INVALID_STATE, "ticket is no longer eligible for generated presentation");
}

void retire_released_tickets_locked(ContextImpl& state) {
    for (auto it = state.tickets.begin(); it != state.tickets.end();) {
        auto& t = *it->second;
        refresh_ticket_locked(state, t);
        it = (t.client_released && t.presentation_notified && t.gpu_completed && t.consumer_finished)
            ? state.tickets.erase(it) : std::next(it);
    }
}

class DeferredRetirement final {
public:
    static DeferredRetirement& instance() { static auto* v = new DeferredRetirement(); return *v; }
    void enqueue(const std::shared_ptr<ContextImpl>& state) noexcept {
        try {
            {
                std::scoped_lock lock(mutex_);
                if (std::none_of(states_.begin(), states_.end(), [&](const auto& q) { return q.get() == state.get(); }))
                    states_.push_back(state);
            }
            condition_.notify_one();
        } catch (...) {
            try { std::scoped_lock lock(state->mutex); state->emergency_retirement_hold = state; } catch (...) {}
        }
    }
private:
    DeferredRetirement() { std::thread([this] { run(); }).detach(); }
    void run() {
        for (;;) {
            std::unique_lock queue_lock(mutex_);
            condition_.wait(queue_lock, [&] { return !states_.empty(); });
            std::vector<std::shared_ptr<ContextImpl>> ready_to_release;
            for (auto it = states_.begin(); it != states_.end();) {
                const auto& state = *it;
                bool empty{};
                {
                    std::scoped_lock state_lock(state->mutex);
                    retire_released_tickets_locked(*state);
                    empty = std::none_of(state->tickets.begin(), state->tickets.end(), [](const auto& e) {
                        const auto& t = *e.second;
                        return t.client_released && t.presentation_notified && (!t.gpu_completed || !t.consumer_finished);
                    });
                }
                if (empty) {
                    ready_to_release.push_back(std::move(*it));
                    it = states_.erase(it);
                } else {
                    ++it;
                }
            }
            if (!ready_to_release.empty()) {
                queue_lock.unlock();
                ready_to_release.clear();
                queue_lock.lock();
            }
            if (!states_.empty()) condition_.wait_for(queue_lock, std::chrono::milliseconds(5));
        }
    }
    std::mutex mutex_;
    std::condition_variable condition_;
    std::vector<std::shared_ptr<ContextImpl>> states_;
};

void enqueue_for_retirement(const std::shared_ptr<ContextImpl>& state) noexcept {
    try { DeferredRetirement::instance().enqueue(state); }
    catch (...) { try { std::scoped_lock lock(state->mutex); state->emergency_retirement_hold = state; } catch (...) {} }
}

void fill_capability_result(const ContextImpl& ctx, framegen_capability_result_t& out) {
    const auto size = out.struct_size;
    initialize_output(out);
    out.supported_capabilities = ctx.backend_info.supported_capabilities;
    out.backend_required_capabilities = ctx.backend_info.required_capabilities;
    out.backend_required_input_capabilities = ctx.backend_info.required_input_capabilities;
    out.negotiated_capabilities = ctx.configured ? ctx.capabilities.negotiated_capabilities : 0;
    out.unmet_capabilities = ctx.configured ? ctx.capabilities.unmet_capabilities
        : ctx.backend_info.required_capabilities | ctx.backend_info.required_input_capabilities;
    out.max_in_flight_requests = ctx.max_in_flight;
    out.struct_size = size;
}

std::shared_ptr<FrameRecord> find_frame(const ContextImpl& ctx, std::uint64_t id) {
    auto it = std::find_if(ctx.frames.begin(), ctx.frames.end(), [id](const auto& f) { return f->source.source_frame_id == id; });
    return it == ctx.frames.end() ? nullptr : *it;
}

framegen_status_t map_cpp_error(const Error& e) {
    switch (e.code) {
    case ErrorCode::invalid_argument: return FRAMEGEN_STATUS_INVALID_ARGUMENT;
    case ErrorCode::incompatible_resource: return FRAMEGEN_STATUS_INVALID_FRAME;
    case ErrorCode::unsupported_format: return FRAMEGEN_STATUS_UNSUPPORTED_RESOURCE;
    case ErrorCode::allocation_failure:
    case ErrorCode::backend_failure: return FRAMEGEN_STATUS_BACKEND_ERROR;
    case ErrorCode::internal_error: return FRAMEGEN_STATUS_INTERNAL_ERROR;
    }
    return FRAMEGEN_STATUS_INTERNAL_ERROR;
}

framegen_status_t check_context(const std::shared_ptr<ContextImpl>& ctx, bool require_configured = false, const char* msg = nullptr) {
    if (!ctx) return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "context must not be null");
    if (ctx->destroyed) return fail(FRAMEGEN_STATUS_INVALID_STATE, "context has been destroyed");
    if (ctx->device_lost) return fail(FRAMEGEN_STATUS_DEVICE_LOST, "context device has been lost");
    if (require_configured && !ctx->configured) return fail(FRAMEGEN_STATUS_INVALID_STATE, msg);
    return FRAMEGEN_STATUS_OK;
}

std::shared_ptr<NativeLease> lease_handle(void* h, void* ud, framegen_handle_retain_fn r, framegen_handle_release_fn rel) {
    return (r && rel) ? std::make_shared<NativeLease>(h, ud, r, rel) : nullptr;
}

std::uint32_t expected_cpp_format(std::uint32_t f) { auto c = to_pixel_format(f); return c ? static_cast<std::uint32_t>(*c) : 0; }

bool valid_exported_image(const framegen_image_t& img, const framegen_backend_info_t& bi, std::uint64_t dev_id, const TextureDescriptor& exp) {
    return valid_struct(&img) && valid_struct(&img.resource) && img.resource.backend_type == bi.backend_type &&
           img.resource.resource_type == FRAMEGEN_RESOURCE_TEXTURE_2D && img.resource.device_id == dev_id &&
           img.resource.native_handle && !img.resource.user_data && !img.resource.retain && !img.resource.release &&
           img.width == exp.width && img.height == exp.height && expected_cpp_format(img.pixel_format) == static_cast<std::uint32_t>(exp.format);
}

bool valid_exported_sync(const framegen_sync_point_t& s, const framegen_backend_info_t& bi, std::uint64_t dev_id, GpuCompletionStatus cs) {
    if (!valid_struct(&s) || s.backend_type != bi.backend_type || s.device_id != dev_id || s.user_data || s.retain || s.release) return false;
    return s.sync_type == FRAMEGEN_SYNC_NONE_READY ? (cs == GpuCompletionStatus::complete && !s.native_handle && s.value == 0) : (s.native_handle != nullptr);
}

void invalidate_history_locked(ContextImpl& state, framegen_invalidation_reason_t reason, std::deque<std::shared_ptr<FrameRecord>>& old_frames) {
    ++state.history_generation;
    old_frames.swap(state.frames);
    state.stream_id = 0;
    state.clock_domain = 0;
    const bool dev_loss = reason == FRAMEGEN_INVALIDATE_DEVICE_LOSS;
    if (dev_loss) state.device_lost = true;
    for (auto& [id, ticket] : state.tickets) {
        (void)id;
        if (ticket->history_generation < state.history_generation && !ticket->presentation_notified &&
            (ticket->status == FRAMEGEN_TICKET_PENDING || ticket->status == FRAMEGEN_TICKET_READY)) {
            ticket->status = dev_loss ? FRAMEGEN_TICKET_FAILED : FRAMEGEN_TICKET_INVALIDATED;
            ticket->error_status = dev_loss ? FRAMEGEN_STATUS_DEVICE_LOST : FRAMEGEN_STATUS_STALE_FRAME;
        }
    }
}

void notify_backend_invalidate(ContextImpl& state, framegen_invalidation_reason_t reason) noexcept {
    if (state.backend.invalidate) try { state.backend.invalidate(reason); } catch (...) {}
}

HudOptions to_cpp_hud_options(const framegen_hud_options_t& o) noexcept {
    constexpr std::array<HudMode, 3> kM{HudMode::no_hud_knowledge, HudMode::explicit_ui_plane, HudMode::automatic_protection};
    constexpr std::array<UiTemporalSource, 3> kS{UiTemporalSource::previous_frame, UiTemporalSource::current_frame, UiTemporalSource::nearest_presentation};
    constexpr std::array<HudDebugVisualization, 6> kD{HudDebugVisualization::disabled, HudDebugVisualization::raw_mask,
        HudDebugVisualization::stabilized_mask, HudDebugVisualization::protected_regions,
        HudDebugVisualization::interpolation_confidence, HudDebugVisualization::final_composite};
    return {o.mode < kM.size() ? kM[o.mode] : HudMode::no_hud_knowledge,
            o.ui_temporal_source < kS.size() ? kS[o.ui_temporal_source] : UiTemporalSource::nearest_presentation,
            o.debug_visualization < kD.size() ? kD[o.debug_visualization] : HudDebugVisualization::disabled};
}

TemporalQualityOptions to_cpp_temporal_options(const framegen_temporal_quality_options_t& o) noexcept {
    constexpr std::array<TemporalQualityPolicy, 4> kP{TemporalQualityPolicy::disabled, TemporalQualityPolicy::continuous_endpoint_blend,
        TemporalQualityPolicy::continuous_source_blend, TemporalQualityPolicy::nearest_endpoint_fallback};
    constexpr std::array<TemporalQualityDebugVisualization, 8> kD{TemporalQualityDebugVisualization::disabled,
        TemporalQualityDebugVisualization::confidence, TemporalQualityDebugVisualization::disocclusion,
        TemporalQualityDebugVisualization::unstable_thin_features, TemporalQualityDebugVisualization::high_frequency_texture,
        TemporalQualityDebugVisualization::specular_or_particles, TemporalQualityDebugVisualization::scene_cut,
        TemporalQualityDebugVisualization::confidence_classes};
    return {o.policy < kP.size() ? kP[o.policy] : TemporalQualityPolicy::disabled,
            o.debug_visualization < kD.size() ? kD[o.debug_visualization] : TemporalQualityDebugVisualization::disabled};
}

} // namespace

struct framegen_context { std::shared_ptr<ContextImpl> impl; };
struct framegen_ticket { std::shared_ptr<TicketImpl> impl; };
namespace framegen::detail { void register_backend_provider(std::shared_ptr<BackendProvider> provider); }

extern "C" {

framegen_status_t framegen_get_abi_info(framegen_abi_info_t* out_info) {
    return guarded([&] {
        if (!valid_struct(out_info)) return fail(FRAMEGEN_STATUS_ABI_MISMATCH, "ABI info output has an unsupported size or version");
        initialize_output(*out_info);
        out_info->abi_version = FRAMEGEN_ABI_VERSION;
        out_info->stability = FRAMEGEN_ABI_PROVISIONAL;
        return succeed();
    });
}

framegen_status_t framegen_enumerate_backends(std::uint32_t capacity, std::uint32_t output_stride, void* backends, std::uint32_t* out_count) {
    return guarded([&] {
        if (!out_count || (capacity != 0 && (!backends || output_stride < sizeof(framegen_backend_info_t) ||
            capacity > std::numeric_limits<std::size_t>::max() / output_stride))) {
            return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "backend enumeration requires a count and a sufficiently-strided output array");
        }
        const auto providers = detail::backend_providers();
        *out_count = static_cast<std::uint32_t>(providers.size());
        for (std::size_t i = 0, n = std::min<std::size_t>(capacity, providers.size()); i < n; ++i) {
            auto info = providers[i]->info();
            info.struct_size = sizeof(framegen_backend_info_t);
            info.struct_version = FRAMEGEN_ABI_VERSION;
            std::memcpy(static_cast<std::byte*>(backends) + i * output_stride, &info, sizeof(info));
        }
        return succeed();
    });
}

framegen_status_t framegen_query_backend(const char* backend_id, framegen_backend_info_t* out_info) {
    return guarded([&] {
        if (!backend_id || !backend_id[0] || !valid_struct(out_info))
            return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "backend query requires an identifier and a valid output structure");
        auto provider = detail::find_backend_provider(backend_id);
        if (!provider) return fail(FRAMEGEN_STATUS_BACKEND_UNAVAILABLE, "requested backend is not registered");
        const auto info = provider->info();
        const auto size = out_info->struct_size;
        initialize_output(*out_info);
        std::memcpy(out_info, &info, std::min<std::size_t>(size, sizeof(info)));
        out_info->struct_size = size;
        out_info->struct_version = FRAMEGEN_ABI_VERSION;
        return succeed();
    });
}

framegen_status_t framegen_context_create(const framegen_context_desc_t* desc, framegen_context_t** out_context) {
    return guarded([&] {
        if (out_context) *out_context = nullptr;
        if (!valid_struct(desc) || !out_context || !desc->backend_id || !desc->backend_id[0] ||
            !valid_struct(&desc->device) || !desc->device.native_handle || !has_paired_callbacks(desc->device.retain, desc->device.release)) {
            return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "context creation descriptor is invalid");
        }
        auto provider = detail::find_backend_provider(desc->backend_id);
        if (!provider) return fail(FRAMEGEN_STATUS_BACKEND_UNAVAILABLE, "requested backend is not registered");
        const auto info = provider->info();
        if (info.available == 0) return fail(FRAMEGEN_STATUS_BACKEND_UNAVAILABLE, "requested backend is registered but unavailable");
        if (desc->device.backend_type != info.backend_type || desc->device.resource_type != FRAMEGEN_RESOURCE_DEVICE)
            return fail(FRAMEGEN_STATUS_UNSUPPORTED_RESOURCE, "device resource type does not match the selected backend");
        auto instance = provider->create(desc->device);
        if (!instance) return fail(map_cpp_error(instance.error()), instance.error().message);
        if (!instance->backend || instance->backend->backend_id() != desc->backend_id || instance->backend->device_id() == 0 ||
            !instance->import_image || !instance->import_sync || !instance->export_image || !instance->export_sync)
            return fail(FRAMEGEN_STATUS_BACKEND_ERROR, "backend provider returned an incomplete context");
        auto generator = FrameGenerator::create(instance->backend);
        if (!generator) return fail(map_cpp_error(generator.error()), generator.error().message);

        (void)DeferredRetirement::instance();
        auto state = std::make_shared<ContextImpl>();
        state->provider = std::move(provider);
        state->backend = std::move(*instance);
        state->backend_info = info;
        state->generator = std::make_unique<FrameGenerator>(std::move(*generator));
        state->device_id = state->backend.backend->device_id();
        state->max_in_flight = info.max_in_flight_requests ? info.max_in_flight_requests : 2;
        state->config = {.struct_size = sizeof(framegen_context_config_t), .struct_version = FRAMEGEN_ABI_VERSION,
                         .max_in_flight_requests = state->max_in_flight, .history_capacity = 4};
        state->device_lease = lease_handle(desc->device.native_handle, desc->device.user_data, desc->device.retain, desc->device.release);
        *out_context = new framegen_context{std::move(state)};
        return succeed();
    });
}

void framegen_context_destroy(framegen_context_t* context) {
    try {
        if (!context) return;
        if (auto state = context->impl) {
            bool defer{};
            {
                std::scoped_lock lock(state->backend_operation_mutex, state->mutex);
                state->destroyed = true;
                state->configured = false;
                state->frames.clear();
                for (auto& [id, ticket] : state->tickets) {
                    (void)id;
                    ticket->client_released = true;
                    if (!ticket->presentation_notified) { ticket->presentation_notified = true; ticket->consumer_finished = true; }
                    ticket->status = FRAMEGEN_TICKET_INVALIDATED;
                    ticket->error_status = FRAMEGEN_STATUS_INVALID_STATE;
                }
                retire_released_tickets_locked(*state);
                defer = !state->tickets.empty();
            }
            if (defer) enqueue_for_retirement(state);
        }
        delete context;
    } catch (...) { delete context; }
}

framegen_status_t framegen_context_get_info(framegen_context_t* context, framegen_context_info_t* out_info) {
    return guarded([&] {
        if (!context || !valid_struct(out_info)) return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "context info query requires a context and valid output");
        std::scoped_lock lock(context->impl->mutex);
        if (context->impl->destroyed) return fail(FRAMEGEN_STATUS_INVALID_STATE, "context has been destroyed");
        initialize_output(*out_info);
        out_info->device_id = context->impl->device_id;
        out_info->history_generation = context->impl->history_generation;
        out_info->configured = context->impl->configured ? 1u : 0u;
        out_info->device_lost = context->impl->device_lost ? 1u : 0u;
        return succeed();
    });
}

framegen_status_t framegen_context_query_capabilities(framegen_context_t* context, framegen_capability_result_t* out_result) {
    return guarded([&] {
        if (!context || !valid_struct(out_result)) return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "capability query requires a context and valid output");
        std::scoped_lock lock(context->impl->mutex);
        if (context->impl->destroyed) return fail(FRAMEGEN_STATUS_INVALID_STATE, "context has been destroyed");
        fill_capability_result(*context->impl, *out_result);
        return succeed();
    });
}

framegen_status_t framegen_context_configure(
    framegen_context_t* context, const framegen_context_config_t* config, framegen_capability_result_t* out_result) {
    return guarded([&] {
        if (!context || !valid_struct(config) || !valid_struct(out_result))
            return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "configuration requires a context and valid structures");
        auto state = context->impl;
        std::unique_lock backend_lock(state->backend_operation_mutex);
        std::deque<std::shared_ptr<FrameRecord>> old_frames;
        {
            std::scoped_lock lock(state->mutex);
            if (const auto s = check_context(state); s != FRAMEGEN_STATUS_OK) return s;
            const auto supported = state->backend_info.supported_capabilities;
            const auto req_inputs = state->backend_info.required_input_capabilities |
                (state->backend_info.required_capabilities & kOptionalInputMask) | (config->required_capabilities & kOptionalInputMask);
            const auto required = config->required_capabilities | state->backend_info.required_capabilities | req_inputs;
            if ((config->required_capabilities & ~kKnownCapabilityMask) || (config->preferred_capabilities & ~kKnownCapabilityMask) ||
                (config->available_input_capabilities & ~kKnownInputMask))
                return fail(FRAMEGEN_STATUS_CAPABILITY_UNAVAILABLE, "configuration contains unknown capability or input bits");
            if ((required & ~supported) || (req_inputs & ~config->available_input_capabilities))
                return fail(FRAMEGEN_STATUS_CAPABILITY_UNAVAILABLE, "backend requirements are not satisfied by configuration");
            std::uint32_t max_in_flight = config->max_in_flight_requests ? config->max_in_flight_requests : state->backend_info.max_in_flight_requests;
            if (max_in_flight == 0) max_in_flight = 2;
            if (state->backend_info.max_in_flight_requests != 0 && max_in_flight > state->backend_info.max_in_flight_requests)
                return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "requested in-flight limit exceeds backend capacity");
            const std::uint32_t hist_cap = config->history_capacity ? config->history_capacity : 4;
            if (hist_cap < 2 || hist_cap > 64) return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "history capacity must be in [2, 64]");
            if (state->history_generation == UINT64_MAX) return fail(FRAMEGEN_STATUS_INTERNAL_ERROR, "history generation sequence is exhausted");

            const auto preferred = config->preferred_capabilities & supported;
            state->capabilities = {
                .struct_size = sizeof(framegen_capability_result_t), .struct_version = FRAMEGEN_ABI_VERSION,
                .supported_capabilities = supported, .backend_required_capabilities = state->backend_info.required_capabilities,
                .backend_required_input_capabilities = state->backend_info.required_input_capabilities,
                .negotiated_capabilities = (preferred & ~kOptionalInputMask) | (preferred & kOptionalInputMask & config->available_input_capabilities) | required,
                .max_in_flight_requests = max_in_flight,
            };
            state->config = *config;
            state->hud_options = {.struct_size = sizeof(framegen_hud_options_t), .struct_version = FRAMEGEN_ABI_VERSION,
                                  .mode = FRAMEGEN_HUD_MODE_NO_KNOWLEDGE, .ui_temporal_source = FRAMEGEN_UI_SOURCE_NEAREST_PRESENTATION,
                                  .debug_visualization = FRAMEGEN_HUD_DEBUG_DISABLED};
            state->temporal_quality_options = {.struct_size = sizeof(framegen_temporal_quality_options_t),
                                               .struct_version = FRAMEGEN_ABI_VERSION,
                                               .policy = FRAMEGEN_TEMPORAL_QUALITY_DISABLED,
                                               .debug_visualization = FRAMEGEN_TEMPORAL_QUALITY_DEBUG_DISABLED};
            state->max_in_flight = max_in_flight;
            state->history_capacity = hist_cap;
            state->configured = true;
            state->last_backend_history_generation = 0;
            invalidate_history_locked(*state, FRAMEGEN_INVALIDATE_HISTORY_RESET, old_frames);
            fill_capability_result(*state, *out_result);
        }
        notify_backend_invalidate(*state, FRAMEGEN_INVALIDATE_HISTORY_RESET);
        return succeed();
    });
}

framegen_status_t framegen_context_set_hud_options(framegen_context_t* context, const framegen_hud_options_t* options) {
    return guarded([&] {
        if (!context || !valid_struct(options)) return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "HUD configuration requires a context and valid options");
        if (options->mode > FRAMEGEN_HUD_MODE_AUTOMATIC_PROTECTION ||
            options->ui_temporal_source > FRAMEGEN_UI_SOURCE_NEAREST_PRESENTATION ||
            options->debug_visualization > FRAMEGEN_HUD_DEBUG_FINAL_COMPOSITE ||
            (options->mode == FRAMEGEN_HUD_MODE_NO_KNOWLEDGE &&
             options->debug_visualization != FRAMEGEN_HUD_DEBUG_DISABLED &&
             options->debug_visualization != FRAMEGEN_HUD_DEBUG_FINAL_COMPOSITE)) {
            return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "HUD mode, UI source, or debug visualization is invalid");
        }
        auto state = context->impl;
        std::unique_lock backend_lock(state->backend_operation_mutex);
        std::deque<std::shared_ptr<FrameRecord>> old_frames;
        {
            std::scoped_lock lock(state->mutex);
            if (const auto s = check_context(state, true, "context must be configured before HUD options are set"); s != FRAMEGEN_STATUS_OK) return s;
            const auto sup = state->backend_info.supported_capabilities, neg = state->capabilities.negotiated_capabilities;
            if (options->mode == FRAMEGEN_HUD_MODE_EXPLICIT_UI_PLANE &&
                (!(sup & FRAMEGEN_CAP_UI_PLANE) || !(state->config.available_input_capabilities & FRAMEGEN_INPUT_UI_PLANE) || !(neg & FRAMEGEN_CAP_UI_PLANE)))
                return fail(FRAMEGEN_STATUS_CAPABILITY_UNAVAILABLE, "explicit UI-plane mode requires negotiated UI-plane input support");
            if (options->mode == FRAMEGEN_HUD_MODE_AUTOMATIC_PROTECTION && (!(sup & FRAMEGEN_CAP_AUTOMATIC_HUD_PROTECTION) || !(neg & FRAMEGEN_CAP_AUTOMATIC_HUD_PROTECTION)))
                return fail(FRAMEGEN_STATUS_CAPABILITY_UNAVAILABLE, "automatic HUD protection must be supported and negotiated");
            if (options->debug_visualization != FRAMEGEN_HUD_DEBUG_DISABLED && options->debug_visualization != FRAMEGEN_HUD_DEBUG_FINAL_COMPOSITE &&
                (!(sup & FRAMEGEN_CAP_HUD_DEBUG_VISUALIZATION) || !(neg & FRAMEGEN_CAP_HUD_DEBUG_VISUALIZATION)))
                return fail(FRAMEGEN_STATUS_CAPABILITY_UNAVAILABLE, "HUD debug visualization must be supported and negotiated");
            if (state->hud_options.mode == options->mode &&
                state->hud_options.ui_temporal_source == options->ui_temporal_source &&
                state->hud_options.debug_visualization == options->debug_visualization) return succeed();
            if (state->history_generation == UINT64_MAX) return fail(FRAMEGEN_STATUS_INTERNAL_ERROR, "history generation sequence is exhausted");
            state->hud_options = {.struct_size = sizeof(framegen_hud_options_t), .struct_version = FRAMEGEN_ABI_VERSION,
                                  .mode = options->mode, .ui_temporal_source = options->ui_temporal_source,
                                  .debug_visualization = options->debug_visualization};
            state->last_backend_history_generation = 0;
            invalidate_history_locked(*state, FRAMEGEN_INVALIDATE_HISTORY_RESET, old_frames);
        }
        notify_backend_invalidate(*state, FRAMEGEN_INVALIDATE_HISTORY_RESET);
        return succeed();
    });
}

framegen_status_t framegen_context_set_temporal_quality_options(framegen_context_t* context, const framegen_temporal_quality_options_t* options) {
    return guarded([&] {
        if (!context || !valid_struct(options)) return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "temporal quality configuration requires a context and valid options");
        if (options->policy > FRAMEGEN_TEMPORAL_QUALITY_NEAREST_ENDPOINT_FALLBACK || options->debug_visualization > FRAMEGEN_TEMPORAL_QUALITY_DEBUG_CLASSES)
            return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "temporal quality policy or debug visualization is invalid");
        auto state = context->impl;
        std::unique_lock backend_lock(state->backend_operation_mutex);
        std::deque<std::shared_ptr<FrameRecord>> old_frames;
        {
            std::scoped_lock lock(state->mutex);
            if (const auto s = check_context(state, true, "context must be configured before temporal quality options are set"); s != FRAMEGEN_STATUS_OK) return s;
            const bool req = options->policy != FRAMEGEN_TEMPORAL_QUALITY_DISABLED || options->debug_visualization != FRAMEGEN_TEMPORAL_QUALITY_DEBUG_DISABLED;
            if (req && (!(state->backend_info.supported_capabilities & FRAMEGEN_CAP_TEMPORAL_QUALITY_CONTROLLER) ||
                        !(state->capabilities.negotiated_capabilities & FRAMEGEN_CAP_TEMPORAL_QUALITY_CONTROLLER)))
                return fail(FRAMEGEN_STATUS_CAPABILITY_UNAVAILABLE, "temporal quality control must be supported and negotiated");
            if (state->temporal_quality_options.policy == options->policy &&
                state->temporal_quality_options.debug_visualization == options->debug_visualization) return succeed();
            if (state->history_generation == UINT64_MAX) return fail(FRAMEGEN_STATUS_INTERNAL_ERROR, "history generation sequence is exhausted");
            state->temporal_quality_options = {.struct_size = sizeof(framegen_temporal_quality_options_t),
                                               .struct_version = FRAMEGEN_ABI_VERSION,
                                               .policy = options->policy,
                                               .debug_visualization = options->debug_visualization};
            state->last_backend_history_generation = 0;
            invalidate_history_locked(*state, FRAMEGEN_INVALIDATE_HISTORY_RESET, old_frames);
        }
        notify_backend_invalidate(*state, FRAMEGEN_INVALIDATE_HISTORY_RESET);
        return succeed();
    });
}

framegen_status_t framegen_submit_source_frame(
    framegen_context_t* context, const framegen_source_frame_t* frame, framegen_frame_receipt_t* out_receipt) {
    return guarded([&] {
        if (!context || !valid_struct(frame) || !valid_struct(out_receipt) || !valid_struct(&frame->optional_inputs))
            return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "source submission requires valid context, frame, and receipt");
        auto state = context->impl;
        framegen_backend_info_t backend_info{};
        framegen_context_config_t config{};
        framegen_capability_flags_t negotiated{};
        std::uint64_t current_gen{}, expected_dev{};
        framegen_hud_mode_t hud_mode{};
        {
            std::scoped_lock lock(state->mutex);
            if (const auto s = check_context(state, true, "context must be configured before source submission"); s != FRAMEGEN_STATUS_OK) return s;
            backend_info = state->backend_info;
            config = state->config;
            negotiated = state->capabilities.negotiated_capabilities;
            current_gen = state->history_generation;
            expected_dev = state->device_id;
            hud_mode = state->hud_options.mode;
        }

        const auto opt_mask = frame->optional_inputs.present_mask;
        if ((opt_mask & ~kKnownInputMask) || frame->stream_id == 0 || frame->source_frame_id == 0 ||
            frame->clock_domain == 0 || frame->source_duration_ns <= 0 ||
            !is_known_timestamp(frame->source_timestamp_ns) || !is_known_timestamp(frame->desired_presentation_timestamp_ns) ||
            !valid_image_metadata(frame->color, backend_info, true) || frame->color.resource.device_id != expected_dev ||
            !valid_struct(&frame->render_completion) ||
            !has_paired_callbacks(frame->render_completion.retain, frame->render_completion.release)) {
            return fail(FRAMEGEN_STATUS_INVALID_FRAME, "source frame metadata or color resource is invalid");
        }
        if (!backend_supports_format(backend_info, frame->color.pixel_format))
            return fail(FRAMEGEN_STATUS_UNSUPPORTED_RESOURCE, "backend does not support the source color pixel format");
        const auto req_inputs = backend_info.required_input_capabilities |
            (backend_info.required_capabilities & kOptionalInputMask) | (config.required_capabilities & kOptionalInputMask);
        if ((opt_mask & req_inputs) != req_inputs)
            return fail(FRAMEGEN_STATUS_CAPABILITY_UNAVAILABLE, "source frame is missing a backend-required optional input");
        if (opt_mask & ~config.available_input_capabilities)
            return fail(FRAMEGEN_STATUS_INVALID_FRAME, "source frame contains an input absent from the negotiated configuration");
        if (hud_mode == FRAMEGEN_HUD_MODE_EXPLICIT_UI_PLANE && !(opt_mask & FRAMEGEN_INPUT_UI_PLANE))
            return fail(FRAMEGEN_STATUS_CAPABILITY_UNAVAILABLE, "explicit UI-plane mode requires a UI texture on every source frame");
        if (frame->color.dynamic_range == FRAMEGEN_DYNAMIC_RANGE_HDR &&
            (!(backend_info.supported_capabilities & FRAMEGEN_CAP_HDR) || !(negotiated & FRAMEGEN_CAP_HDR)))
            return fail(FRAMEGEN_STATUS_CAPABILITY_UNAVAILABLE, "HDR source frames require HDR support and successful negotiation");
        if (((config.required_capabilities | backend_info.required_capabilities) & FRAMEGEN_CAP_HDR) &&
            frame->color.dynamic_range != FRAMEGEN_DYNAMIC_RANGE_HDR)
            return fail(FRAMEGEN_STATUS_CAPABILITY_UNAVAILABLE, "required HDR capability requires HDR source frames");
        if (frame->render_completion.sync_type == FRAMEGEN_SYNC_NONE_READY) {
            if (!valid_sync_none_ready(frame->render_completion))
                return fail(FRAMEGEN_STATUS_INVALID_FRAME, "ready synchronization points must not contain a native handle or value");
        } else if (!frame->render_completion.native_handle || frame->render_completion.backend_type != backend_info.backend_type ||
                   frame->render_completion.device_id == 0 || frame->render_completion.device_id != frame->color.resource.device_id) {
            return fail(FRAMEGEN_STATUS_INVALID_FRAME, "render completion point does not match the source resource device");
        }

        std::unique_lock backend_lock(state->backend_operation_mutex);
        {
            std::scoped_lock lock(state->mutex);
            if (const auto s = check_context(state); s != FRAMEGEN_STATUS_OK) return s;
            if (!state->configured || state->history_generation != current_gen)
                return fail(FRAMEGEN_STATUS_STALE_FRAME, "history changed before source resource import");
        }

        auto record = std::make_shared<FrameRecord>();
        record->source = *frame;
        record->history_generation = current_gen;
        record->input.timing = {frame->source_frame_id, frame->source_timestamp_ns, frame->clock_domain,
            frame->source_duration_ns, frame->render_completion_timestamp_ns, frame->desired_presentation_timestamp_ns};
        record->input.color_metadata = {to_transfer_function(frame->color.transfer_function), to_dynamic_range(frame->color.dynamic_range)};

        auto retain_image = [&](const framegen_image_t& img, Texture* dst, bool color_img, bool import_tex) -> framegen_status_t {
            if (!valid_image_metadata(img, backend_info, color_img) || img.resource.device_id != frame->color.resource.device_id)
                return fail(FRAMEGEN_STATUS_INVALID_FRAME, "optional image resource metadata is invalid or from another device");
            if (color_img && (img.width != frame->color.width || img.height != frame->color.height))
                return fail(FRAMEGEN_STATUS_INVALID_FRAME, "UI plane dimensions must match the source color image");
            if (import_tex) {
                if (!backend_supports_format(backend_info, img.pixel_format))
                    return fail(FRAMEGEN_STATUS_UNSUPPORTED_RESOURCE, "backend does not support the supplied pixel format");
                auto tex = state->backend.import_image(img);
                if (!tex) return fail(map_cpp_error(tex.error()), tex.error().message);
                const auto d = tex->descriptor();
                if (tex->backend_id() != state->backend.backend->backend_id() || tex->device_id() != state->device_id ||
                    d.width != img.width || d.height != img.height ||
                    static_cast<std::uint32_t>(d.format) != expected_cpp_format(img.pixel_format) ||
                    (color_img && (d.color_space != *to_color_space(img) || d.alpha_mode != *to_alpha_mode(img.alpha_mode)))) {
                    return fail(FRAMEGEN_STATUS_UNSUPPORTED_RESOURCE, "backend imported an image with mismatched device or metadata");
                }
                *dst = std::move(*tex);
            }
            if (auto lease = lease_handle(img.resource.native_handle, img.resource.user_data, img.resource.retain, img.resource.release))
                record->leases.push_back(std::move(lease));
            return FRAMEGEN_STATUS_OK;
        };

        if (const auto s = retain_image(frame->color, &record->input.texture, true, true); s != FRAMEGEN_STATUS_OK) return s;

        const auto& opt = frame->optional_inputs;
        auto& tgt = record->input.optional_inputs;
        struct Slot { framegen_capability_flags_t cap; const framegen_image_t* img; Texture* tex; bool color; };
        const std::array<Slot, 5> slots{{
            {FRAMEGEN_INPUT_MOTION_VECTORS, &opt.motion_vectors, &tgt.motion_vectors, false},
            {FRAMEGEN_INPUT_DEPTH, &opt.depth, &tgt.depth, false},
            {FRAMEGEN_INPUT_UI_PLANE, &opt.ui_texture, &tgt.ui_texture, true},
            {FRAMEGEN_INPUT_UI_MASK, &opt.ui_mask, &tgt.ui_mask, false},
            {FRAMEGEN_INPUT_REACTIVE_MASK, &opt.reactive_mask, &tgt.reactive_mask, false},
        }};
        for (const auto& slot : slots) {
            if (!(opt_mask & slot.cap)) continue;
            if (!valid_auxiliary_format(slot.cap, slot.img->pixel_format))
                return fail(FRAMEGEN_STATUS_INVALID_FRAME, "optional image pixel format does not match its semantic role");
            if (slot.cap == FRAMEGEN_INPUT_MOTION_VECTORS) {
                const bool ok_enc = (opt.motion_vector_encoding == FRAMEGEN_MOTION_VECTOR_ENCODING_SIGNED_XY ||
                                     opt.motion_vector_encoding == FRAMEGEN_MOTION_VECTOR_ENCODING_UNORM_XY) &&
                                    (opt.motion_vector_units == FRAMEGEN_MOTION_VECTOR_UNITS_PIXELS ||
                                     opt.motion_vector_units == FRAMEGEN_MOTION_VECTOR_UNITS_NORMALIZED_VIEWPORT) &&
                                    (opt.motion_vector_direction == FRAMEGEN_MOTION_VECTOR_DIRECTION_PREVIOUS_TO_CURRENT ||
                                     opt.motion_vector_direction == FRAMEGEN_MOTION_VECTOR_DIRECTION_CURRENT_TO_PREVIOUS);
                const bool match_fmt = slot.img->pixel_format == FRAMEGEN_PIXEL_FORMAT_RG8_UNORM
                    ? opt.motion_vector_encoding == FRAMEGEN_MOTION_VECTOR_ENCODING_UNORM_XY
                    : opt.motion_vector_encoding == FRAMEGEN_MOTION_VECTOR_ENCODING_SIGNED_XY;
                if (!ok_enc || !match_fmt)
                    return fail(FRAMEGEN_STATUS_INVALID_FRAME, "motion-vector encoding must match its pixel format and declare units and direction");
            }
            if (slot.cap == FRAMEGEN_INPUT_DEPTH && opt.depth_encoding != FRAMEGEN_DEPTH_ENCODING_DEVICE_Z &&
                opt.depth_encoding != FRAMEGEN_DEPTH_ENCODING_REVERSE_DEVICE_Z &&
                opt.depth_encoding != FRAMEGEN_DEPTH_ENCODING_LINEAR_VIEW_DISTANCE)
                return fail(FRAMEGEN_STATUS_INVALID_FRAME, "depth encoding must be specified for a depth input");
            const bool fwd = (negotiated & slot.cap) != 0;
            if (fwd && slot.cap == FRAMEGEN_INPUT_UI_PLANE && slot.img->dynamic_range == FRAMEGEN_DYNAMIC_RANGE_HDR &&
                (!(backend_info.supported_capabilities & FRAMEGEN_CAP_HDR) || !(negotiated & FRAMEGEN_CAP_HDR)))
                return fail(FRAMEGEN_STATUS_CAPABILITY_UNAVAILABLE, "HDR UI input requires negotiated HDR support");
            if (const auto s = retain_image(*slot.img, fwd ? slot.tex : nullptr, slot.color, fwd); s != FRAMEGEN_STATUS_OK) return s;
            if (fwd && slot.cap == FRAMEGEN_INPUT_UI_PLANE)
                tgt.ui_color_metadata = {to_transfer_function(slot.img->transfer_function), to_dynamic_range(slot.img->dynamic_range)};
        }
        if (tgt.ui_texture && tgt.ui_texture.resource_identity() == record->input.texture.resource_identity())
            return fail(FRAMEGEN_STATUS_INVALID_FRAME, "scene color and explicit UI plane must use distinct texture storage");
        if (opt_mask & FRAMEGEN_INPUT_CAMERA_MATRICES) {
            std::array<float, 16> cam{}, proj{};
            std::copy_n(opt.camera_to_world, 16, cam.begin());
            std::copy_n(opt.projection, 16, proj.begin());
            auto fin = [](float v) { return std::isfinite(v); };
            if (!std::all_of(cam.begin(), cam.end(), fin) || !std::all_of(proj.begin(), proj.end(), fin))
                return fail(FRAMEGEN_STATUS_INVALID_FRAME, "camera and projection matrices must be finite");
            if (negotiated & FRAMEGEN_INPUT_CAMERA_MATRICES) { tgt.camera_to_world = cam; tgt.projection = proj; }
        }
        if (opt_mask & FRAMEGEN_INPUT_JITTER) {
            if (!std::isfinite(opt.jitter_xy[0]) || !std::isfinite(opt.jitter_xy[1]))
                return fail(FRAMEGEN_STATUS_INVALID_FRAME, "jitter values must be finite");
            if (negotiated & FRAMEGEN_INPUT_JITTER) tgt.jitter_xy = std::array<float, 2>{opt.jitter_xy[0], opt.jitter_xy[1]};
        }
        if (opt_mask & FRAMEGEN_INPUT_EXPOSURE) {
            if (!std::isfinite(opt.exposure)) return fail(FRAMEGEN_STATUS_INVALID_FRAME, "exposure must be finite");
            if (negotiated & FRAMEGEN_INPUT_EXPOSURE) tgt.exposure = opt.exposure;
        }
        if ((opt_mask & FRAMEGEN_INPUT_MOTION_VECTORS) && (negotiated & FRAMEGEN_INPUT_MOTION_VECTORS)) {
            tgt.motion_vector_encoding = opt.motion_vector_encoding;
            tgt.motion_vector_units = opt.motion_vector_units;
            tgt.motion_vector_direction = opt.motion_vector_direction;
        }
        if ((opt_mask & FRAMEGEN_INPUT_DEPTH) && (negotiated & FRAMEGEN_INPUT_DEPTH)) tgt.depth_encoding = opt.depth_encoding;

        if (frame->render_completion.sync_type != FRAMEGEN_SYNC_NONE_READY) {
            auto dep = state->backend.import_sync(frame->render_completion);
            if (!dep) return fail(map_cpp_error(dep.error()), dep.error().message);
            if (!*dep || (*dep)->backend_id() != state->backend.backend->backend_id() || (*dep)->device_id() != state->device_id)
                return fail(FRAMEGEN_STATUS_UNSUPPORTED_RESOURCE, "backend imported a render dependency for another device");
            record->render_dependency = std::move(*dep);
            if (auto lease = lease_handle(frame->render_completion.native_handle, frame->render_completion.user_data,
                                          frame->render_completion.retain, frame->render_completion.release))
                record->leases.push_back(std::move(lease));
        }

        std::scoped_lock lock(state->mutex);
        if (const auto s = check_context(state); s != FRAMEGEN_STATUS_OK) return s;
        if (!state->configured || current_gen != state->history_generation)
            return fail(FRAMEGEN_STATUS_STALE_FRAME, "history changed while the source frame was imported");
        if (frame->source_frame_id <= state->last_source_frame_id)
            return fail(FRAMEGEN_STATUS_INVALID_FRAME, "source frame IDs must increase monotonically for the context lifetime");
        if (!state->frames.empty()) {
            const auto& prev = state->frames.back()->source;
            if (frame->stream_id != prev.stream_id || frame->clock_domain != prev.clock_domain)
                return fail(FRAMEGEN_STATUS_STALE_FRAME, "stream or clock changes require an explicit history reset");
            if (frame->source_timestamp_ns <= prev.source_timestamp_ns ||
                frame->desired_presentation_timestamp_ns <= prev.desired_presentation_timestamp_ns)
                return fail(FRAMEGEN_STATUS_INVALID_FRAME, "source and desired presentation timestamps must increase");
            if (!same_image_metadata(frame->color, prev.color))
                return fail(FRAMEGEN_STATUS_INVALID_FRAME, "resize, format, and color changes require explicit invalidation");
        } else if (state->stream_id != 0 && (frame->stream_id != state->stream_id || frame->clock_domain != state->clock_domain)) {
            return fail(FRAMEGEN_STATUS_STALE_FRAME, "stream or clock changes require an explicit history reset");
        }
        state->stream_id = frame->stream_id;
        state->clock_domain = frame->clock_domain;
        state->last_source_frame_id = frame->source_frame_id;
        state->frames.push_back(record);
        while (state->frames.size() > state->history_capacity) state->frames.pop_front();
        ++state->statistics.source_frames_submitted;
        initialize_output(*out_receipt);
        out_receipt->source_frame_id = frame->source_frame_id;
        out_receipt->history_generation = state->history_generation;
        out_receipt->available_input_capabilities = FRAMEGEN_CAP_COLOR_ONLY | (opt_mask & kKnownInputMask) |
            (frame->color.dynamic_range == FRAMEGEN_DYNAMIC_RANGE_HDR ? FRAMEGEN_CAP_HDR : 0);
        return succeed();
    });
}

framegen_status_t framegen_request_interpolation(
    framegen_context_t* context, const framegen_interpolation_request_t* request, framegen_ticket_t** out_ticket) {
    return guarded([&] {
        if (out_ticket) *out_ticket = nullptr;
        if (!context || !valid_struct(request) || !out_ticket)
            return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "interpolation request requires a context and valid structures");
        auto state = context->impl;
        auto ticket_state = std::make_shared<TicketImpl>();
        std::unique_ptr<framegen_ticket> public_ticket(new framegen_ticket{ticket_state});
        FrameSubmission submission;
        const auto enqueue_started = std::chrono::steady_clock::now();
        {
            std::scoped_lock lock(state->mutex);
            if (const auto s = check_context(state, true, "context must be configured before interpolation requests"); s != FRAMEGEN_STATUS_OK) return s;
            if (request->history_generation != state->history_generation || request->clock_domain == 0 || request->clock_domain != state->clock_domain)
                return fail(FRAMEGEN_STATUS_STALE_FRAME, "interpolation request belongs to a different frame history");
            auto prev = find_frame(*state, request->previous_source_frame_id);
            auto curr = find_frame(*state, request->current_source_frame_id);
            if (!prev || !curr || prev->history_generation != state->history_generation || curr->history_generation != state->history_generation ||
                prev->source.stream_id != curr->source.stream_id || prev->source.clock_domain != curr->source.clock_domain ||
                prev->source.source_frame_id >= curr->source.source_frame_id || prev->source.source_timestamp_ns >= curr->source.source_timestamp_ns) {
                return fail(FRAMEGEN_STATUS_STALE_FRAME, "interpolation frames are missing, stale, or from mismatched history");
            }
            if (!same_image_metadata(prev->source.color, curr->source.color))
                return fail(FRAMEGEN_STATUS_INVALID_FRAME, "interpolation frame descriptions do not match");
            if (request->interpolation_timestamp_ns <= prev->source.source_timestamp_ns ||
                request->interpolation_timestamp_ns >= curr->source.source_timestamp_ns ||
                !is_known_timestamp(request->interpolation_timestamp_ns) || !is_known_timestamp(request->desired_presentation_timestamp_ns) ||
                !is_known_timestamp(request->presentation_deadline_ns) || request->presentation_deadline_ns < request->desired_presentation_timestamp_ns) {
                return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "interpolation time must be bracketed and deadline must not precede desired presentation");
            }
            const auto interval = timestamp_distance(prev->source.source_timestamp_ns, curr->source.source_timestamp_ns);
            const auto left = timestamp_distance(prev->source.source_timestamp_ns, request->interpolation_timestamp_ns);
            if (!(state->capabilities.negotiated_capabilities & FRAMEGEN_CAP_ARBITRARY_INTERPOLATION_TIME)) {
                const auto right = timestamp_distance(request->interpolation_timestamp_ns, curr->source.source_timestamp_ns);
                if (left != right && left + 1 != right && right + 1 != left)
                    return fail(FRAMEGEN_STATUS_CAPABILITY_UNAVAILABLE, "arbitrary interpolation time requires capability negotiation");
            }
            const auto pi = prev->source.optional_inputs.present_mask, ci = curr->source.optional_inputs.present_mask;
            const auto ri = state->backend_info.required_input_capabilities |
                (state->backend_info.required_capabilities & kOptionalInputMask) | (state->config.required_capabilities & kOptionalInputMask);
            if ((pi & ri) != ri || (ci & ri) != ri)
                return fail(FRAMEGEN_STATUS_CAPABILITY_UNAVAILABLE, "source frames are missing required optional inputs");
            if (state->hud_options.mode == FRAMEGEN_HUD_MODE_EXPLICIT_UI_PLANE && (!(pi & FRAMEGEN_INPUT_UI_PLANE) || !(ci & FRAMEGEN_INPUT_UI_PLANE)))
                return fail(FRAMEGEN_STATUS_CAPABILITY_UNAVAILABLE, "explicit UI-plane mode requires both source UI textures");
            retire_released_tickets_locked(*state);
            if (state->active_in_flight >= state->max_in_flight ||
                state->tickets.size() + state->pending_submissions >= state->max_in_flight)
                return fail(FRAMEGEN_STATUS_BACKPRESSURE, "GPU work or retained-ticket capacity is currently full");
            if (state->next_ticket_id == 0 || state->next_ticket_id == UINT64_MAX)
                return fail(FRAMEGEN_STATUS_INTERNAL_ERROR, "interpolation ticket identifier sequence is exhausted");

            ticket_state->context = state;
            ticket_state->id = state->next_ticket_id++;
            ticket_state->previous_frame_id = request->previous_source_frame_id;
            ticket_state->current_frame_id = request->current_source_frame_id;
            ticket_state->history_generation = request->history_generation;
            ticket_state->clock_domain = request->clock_domain;
            ticket_state->interpolation_ns = request->interpolation_timestamp_ns;
            ticket_state->desired_presentation_ns = request->desired_presentation_timestamp_ns;
            ticket_state->deadline_ns = request->presentation_deadline_ns;
            ticket_state->previous_source = prev;
            ticket_state->current_source = curr;

            submission.previous = prev->input;
            submission.current = curr->input;
            submission.interpolation = static_cast<float>(static_cast<long double>(left) / static_cast<long double>(interval));
            submission.interpolation_timestamp_ns = request->interpolation_timestamp_ns;
            submission.desired_presentation_timestamp_ns = request->desired_presentation_timestamp_ns;
            submission.presentation_deadline_ns = request->presentation_deadline_ns;
            submission.hud_options = to_cpp_hud_options(state->hud_options);
            submission.temporal_quality = to_cpp_temporal_options(state->temporal_quality_options);
            if (prev->render_dependency) submission.gpu_dependencies.push_back(prev->render_dependency);
            if (curr->render_dependency) submission.gpu_dependencies.push_back(curr->render_dependency);
            ++state->active_in_flight;
            ++state->pending_submissions;
            ticket_state->gpu_counted_in_flight = true;
            ++state->statistics.interpolation_requests;
        }

        // Pre-allocate the map node before submitting live GPU work so insertion is noexcept.
        decltype(state->tickets) staging;
        staging.emplace(ticket_state->id, ticket_state);
        auto ticket_node = staging.extract(ticket_state->id);

        {
            std::unique_lock backend_lock(state->backend_operation_mutex);
            {
                std::scoped_lock lock(state->mutex);
                if (state->destroyed || state->device_lost || !state->configured ||
                    state->history_generation != request->history_generation) {
                    if (ticket_state->gpu_counted_in_flight && state->active_in_flight != 0) {
                        --state->active_in_flight;
                        ticket_state->gpu_counted_in_flight = false;
                    }
                    if (state->pending_submissions != 0) --state->pending_submissions;
                    ticket_state->gpu_completed = ticket_state->presentation_notified = ticket_state->consumer_finished = true;
                    return state->device_lost ? fail(FRAMEGEN_STATUS_DEVICE_LOST, "device was lost before backend submission")
                        : fail(state->destroyed ? FRAMEGEN_STATUS_INVALID_STATE : FRAMEGEN_STATUS_STALE_FRAME, "history changed before backend submission");
                }
                submission.reset_history = state->last_backend_history_generation != request->history_generation;
            }
            Result<GeneratedFrame> generated = std::unexpected(Error{ErrorCode::internal_error, "backend submission did not complete"});
            try { generated = state->generator->submit(submission); }
            catch (const std::exception& e) { generated = std::unexpected(Error{ErrorCode::backend_failure, e.what()}); }
            catch (...) { generated = std::unexpected(Error{ErrorCode::backend_failure, "backend submission threw an unknown exception"}); }
            const auto enqueue_ns = std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - enqueue_started).count();
            bool need_defer = false;
            framegen_status_t post_fail_status = FRAMEGEN_STATUS_OK;
            const char* post_fail_msg = nullptr;
            {
                std::scoped_lock lock(state->mutex);
                if (state->pending_submissions != 0) --state->pending_submissions;
                state->statistics.total_cpu_enqueue_time_ns += static_cast<std::uint64_t>(std::max<std::int64_t>(0, enqueue_ns));
                if (!generated) {
                    if (ticket_state->gpu_counted_in_flight && state->active_in_flight != 0) {
                        --state->active_in_flight;
                        ticket_state->gpu_counted_in_flight = false;
                    }
                    ticket_state->gpu_completed = true;
                    ++state->statistics.failed_requests;
                    return fail(map_cpp_error(generated.error()), generated.error().message);
                }
                ticket_state->generated = std::move(*generated);
                // Re-check lifecycle/history after submit() in case invalidation or destroy raced with backend submit.
                if (state->destroyed || state->device_lost || !state->configured ||
                    state->history_generation != request->history_generation) {
                    ticket_state->status = state->device_lost ? FRAMEGEN_TICKET_FAILED : FRAMEGEN_TICKET_INVALIDATED;
                    ticket_state->error_status = state->device_lost ? FRAMEGEN_STATUS_DEVICE_LOST : FRAMEGEN_STATUS_STALE_FRAME;
                    ticket_state->client_released = true;
                    ticket_state->presentation_notified = true;
                    ticket_state->consumer_finished = true;
                    refresh_ticket_locked(*state, *ticket_state);
                    if (!ticket_state->gpu_completed) {
                        state->tickets.insert(std::move(ticket_node));
                        need_defer = true;
                    }
                    post_fail_status = state->device_lost ? FRAMEGEN_STATUS_DEVICE_LOST
                        : (state->destroyed ? FRAMEGEN_STATUS_INVALID_STATE : FRAMEGEN_STATUS_STALE_FRAME);
                    post_fail_msg = state->device_lost ? "device was lost during backend submission"
                        : "history changed during backend submission";
                } else {
                    state->tickets.insert(std::move(ticket_node));
                    state->last_backend_history_generation = request->history_generation;
                }
            }
            if (need_defer) DeferredRetirement::instance().enqueue(state);
            if (post_fail_status != FRAMEGEN_STATUS_OK) return fail(post_fail_status, post_fail_msg);
        }
        *out_ticket = public_ticket.release();
        return succeed();
    });
}

framegen_status_t framegen_ticket_poll(framegen_ticket_t* ticket, std::int64_t now_ns, framegen_ticket_result_t* out_result) {
    return guarded([&] {
        if (!ticket || !ticket->impl || !valid_struct(out_result) || !is_known_timestamp(now_ns))
            return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "ticket poll requires a ticket, valid output, and known time");
        auto state = ticket->impl->context.lock();
        if (!state) {
            initialize_output(*out_result);
            out_result->status = FRAMEGEN_TICKET_FAILED;
            out_result->error_status = FRAMEGEN_STATUS_INVALID_STATE;
            out_result->ticket_id = ticket->impl->id;
            return succeed();
        }
        auto t = ticket->impl;
        std::scoped_lock lock(state->backend_operation_mutex, state->mutex);
        refresh_ticket_locked(*state, *t);
        if (t->status == FRAMEGEN_TICKET_PENDING || t->status == FRAMEGEN_TICKET_READY) {
            if (!t->presentation_notified && now_ns >= t->deadline_ns) {
                t->status = FRAMEGEN_TICKET_DEADLINE_MISSED;
                ++state->statistics.deadline_misses;
            } else if (t->gpu_completed && t->status == FRAMEGEN_TICKET_PENDING) {
                t->status = FRAMEGEN_TICKET_READY;
                ++state->statistics.generated_frames_ready;
            }
        }
        initialize_output(*out_result);
        out_result->status = t->status;
        out_result->error_status = t->error_status;
        out_result->ticket_id = t->id;
        if (t->status == FRAMEGEN_TICKET_PENDING || t->status == FRAMEGEN_TICKET_READY) {
            auto* gen = &out_result->generated_frame;
            gen->struct_size = sizeof(*gen);
            gen->struct_version = FRAMEGEN_ABI_VERSION;
            gen->ticket_id = t->id;
            gen->previous_source_frame_id = t->previous_frame_id;
            gen->current_source_frame_id = t->current_frame_id;
            gen->interpolation_timestamp_ns = t->interpolation_ns;
            gen->desired_presentation_timestamp_ns = t->desired_presentation_ns;
            gen->presentation_deadline_ns = t->deadline_ns;
            auto fail_export = [&](framegen_status_t err) {
                if (!t->presentation_notified) { t->status = FRAMEGEN_TICKET_FAILED; t->error_status = err; ++state->statistics.failed_requests; }
                out_result->status = FRAMEGEN_TICKET_FAILED;
                out_result->error_status = err;
                initialize_output(*gen);
            };
            auto image = state->backend.export_image(t->generated.texture);
            if (!image || !valid_exported_image(*image, state->backend_info, state->device_id, t->generated.texture.descriptor())) {
                fail_export(image ? FRAMEGEN_STATUS_BACKEND_ERROR : map_cpp_error(image.error()));
            } else {
                const auto& sc = t->previous_source->source.color;
                gen->image = std::move(*image);
                gen->image.width = sc.width; gen->image.height = sc.height; gen->image.pixel_format = sc.pixel_format;
                gen->image.color_space = sc.color_space; gen->image.transfer_function = sc.transfer_function;
                gen->image.dynamic_range = sc.dynamic_range; gen->image.alpha_mode = sc.alpha_mode;
                auto sync = state->backend.export_sync(*t->generated.completion);
                if (!sync || !valid_exported_sync(*sync, state->backend_info, state->device_id, t->generated.completion->poll_status()))
                    fail_export(sync ? FRAMEGEN_STATUS_BACKEND_ERROR : map_cpp_error(sync.error()));
                else gen->completion = std::move(*sync);
            }
        }
        retire_released_tickets_locked(*state);
        return succeed();
    });
}

void framegen_ticket_release(framegen_ticket_t* ticket) {
    try {
        if (!ticket) return;
        if (ticket->impl) {
            if (auto state = ticket->impl->context.lock()) {
                bool defer{};
                {
                    std::scoped_lock lock(state->mutex);
                    ticket->impl->client_released = true;
                    retire_released_tickets_locked(*state);
                    auto it = state->tickets.find(ticket->impl->id);
                    defer = it != state->tickets.end() && it->second->presentation_notified;
                }
                if (defer) enqueue_for_retirement(state);
            }
        }
        delete ticket;
    } catch (...) { delete ticket; }
}

framegen_status_t framegen_notify_presentation(framegen_context_t* context, const framegen_presentation_event_t* event) {
    return guarded([&] {
        if (!context || !valid_struct(event) || !is_known_timestamp(event->presentation_timestamp_ns) || !valid_struct(&event->consumer_completion))
            return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "presentation notification requires valid structures and a known timestamp");
        auto state = context->impl;
        std::unique_lock backend_lock(state->backend_operation_mutex);
        std::shared_ptr<TicketImpl> ticket_state;
        std::shared_ptr<NativeLease> consumer_lease;
        std::shared_ptr<const GpuSyncPoint> consumer_sync;
        bool defer{};
        const bool gen_disp = event->disposition == FRAMEGEN_PRESENTED_GENERATED_FRAME;
        const bool ticket_cap = gen_disp || event->disposition == FRAMEGEN_BYPASSED_GENERATED_FRAME || event->disposition == FRAMEGEN_DROPPED_FRAME;
        {
            std::scoped_lock lock(state->mutex);
            if (state->destroyed) return fail(FRAMEGEN_STATUS_INVALID_STATE, "context has been destroyed");
            if (event->clock_domain == 0) return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "presentation event requires a clock-domain token");
            if (!gen_disp && event->disposition != FRAMEGEN_PRESENTED_REAL_FRAME &&
                event->disposition != FRAMEGEN_BYPASSED_GENERATED_FRAME && event->disposition != FRAMEGEN_DROPPED_FRAME)
                return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "presentation disposition is unknown");
            if (event->disposition == FRAMEGEN_PRESENTED_REAL_FRAME && event->ticket_id != 0)
                return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "real-frame presentation must not reference a generated ticket");
            if (ticket_cap && event->ticket_id != 0) {
                auto it = state->tickets.find(event->ticket_id);
                if (it == state->tickets.end()) return fail(FRAMEGEN_STATUS_STALE_FRAME, "presentation notification references an unknown ticket");
                ticket_state = it->second;
                if (ticket_state->presentation_notified) return fail(FRAMEGEN_STATUS_INVALID_STATE, "ticket already has a presentation notification");
                if (event->source_frame_id != ticket_state->current_frame_id) return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "presentation source frame does not match the ticket");
                if (event->clock_domain != ticket_state->clock_domain) return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "presentation event uses a different ticket clock domain");
                if (gen_disp) {
                    if (const auto s = validate_generated_presentation_locked(*state, *ticket_state, event->presentation_timestamp_ns); s != FRAMEGEN_STATUS_OK) return s;
                }
            } else if (gen_disp || event->disposition == FRAMEGEN_BYPASSED_GENERATED_FRAME) {
                return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "generated presentation and bypass events require a ticket ID");
            }
            if (event->disposition == FRAMEGEN_PRESENTED_REAL_FRAME && (event->source_frame_id == 0 || event->clock_domain != state->clock_domain))
                return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "real-frame presentation requires a source ID in the active clock domain");
            if (!ticket_state && event->disposition == FRAMEGEN_DROPPED_FRAME) {
                if (event->source_frame_id == 0) return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "unticketed drop requires a source frame ID");
                if (event->clock_domain != state->clock_domain) return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "unticketed drop must use the active clock domain");
            }
            if (event->consumer_completion.sync_type == FRAMEGEN_SYNC_NONE_READY) {
                if (!valid_sync_none_ready(event->consumer_completion)) return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "completed-consumer marker must not include a native point");
            } else if (!ticket_state) {
                return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "consumer completion requires an associated generated ticket");
            }
        }
        if (event->consumer_completion.sync_type != FRAMEGEN_SYNC_NONE_READY) {
            if (!event->consumer_completion.native_handle || event->consumer_completion.backend_type != state->backend_info.backend_type ||
                event->consumer_completion.device_id != state->device_id ||
                !has_paired_callbacks(event->consumer_completion.retain, event->consumer_completion.release))
                return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "consumer completion point does not match the context device");
            auto imported = state->backend.import_sync(event->consumer_completion);
            if (!imported) return fail(map_cpp_error(imported.error()), imported.error().message);
            consumer_sync = std::move(*imported);
            if (!consumer_sync || consumer_sync->backend_id() != state->backend.backend->backend_id() ||
                consumer_sync->device_id() != state->device_id || !consumer_sync->is_signaled().has_value())
                return fail(FRAMEGEN_STATUS_UNSUPPORTED_RESOURCE, "consumer completion must support nonblocking signal queries");
            consumer_lease = lease_handle(event->consumer_completion.native_handle, event->consumer_completion.user_data,
                                          event->consumer_completion.retain, event->consumer_completion.release);
        }
        {
            std::scoped_lock lock(state->mutex);
            if (state->destroyed) return fail(FRAMEGEN_STATUS_INVALID_STATE, "context has been destroyed");
            if (ticket_state) {
                auto it = state->tickets.find(ticket_state->id);
                if (it == state->tickets.end() || it->second != ticket_state || ticket_state->presentation_notified)
                    return fail(FRAMEGEN_STATUS_STALE_FRAME, "ticket changed before presentation notification commit");
                if (event->clock_domain != ticket_state->clock_domain)
                    return fail(FRAMEGEN_STATUS_STALE_FRAME, "ticket clock domain changed before notification commit");
                if (gen_disp) {
                    if (const auto s = validate_generated_presentation_locked(*state, *ticket_state, event->presentation_timestamp_ns); s != FRAMEGEN_STATUS_OK) return s;
                }
                ticket_state->presentation_notified = true;
                ticket_state->consumer_lease = consumer_lease;
                ticket_state->consumer_completion = consumer_sync;
                ticket_state->consumer_finished = !consumer_sync || consumer_sync->is_signaled().value_or(false);
                if (gen_disp) {
                    ++state->statistics.generated_frames_presented;
                } else {
                    if (ticket_state->status == FRAMEGEN_TICKET_PENDING || ticket_state->status == FRAMEGEN_TICKET_READY) {
                        if (event->presentation_timestamp_ns >= ticket_state->deadline_ns) {
                            ticket_state->status = FRAMEGEN_TICKET_DEADLINE_MISSED;
                            ++state->statistics.deadline_misses;
                        } else {
                            ticket_state->status = FRAMEGEN_TICKET_BYPASSED;
                        }
                    }
                    if (event->disposition == FRAMEGEN_BYPASSED_GENERATED_FRAME) ++state->statistics.bypassed_frames;
                }
            } else if (event->clock_domain != state->clock_domain) {
                return fail(FRAMEGEN_STATUS_STALE_FRAME, "presentation history changed before notification commit");
            }
            if (event->disposition == FRAMEGEN_PRESENTED_REAL_FRAME) ++state->statistics.real_frames_presented;
            retire_released_tickets_locked(*state);
            if (ticket_state) {
                auto it = state->tickets.find(ticket_state->id);
                defer = it != state->tickets.end() && it->second->client_released && it->second->presentation_notified;
            }
        }
        if (state->backend.notify_presentation) try { state->backend.notify_presentation(*event); } catch (...) {}
        if (defer) enqueue_for_retirement(state);
        return succeed();
    });
}

framegen_status_t framegen_context_reset_history(framegen_context_t* context) {
    return guarded([&] {
        if (!context || !context->impl) return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "context must not be null");
        auto state = context->impl;
        std::unique_lock backend_lock(state->backend_operation_mutex);
        std::deque<std::shared_ptr<FrameRecord>> old_frames;
        {
            std::scoped_lock lock(state->mutex);
            if (const auto s = check_context(state); s != FRAMEGEN_STATUS_OK) return s;
            if (state->history_generation == UINT64_MAX) return fail(FRAMEGEN_STATUS_INTERNAL_ERROR, "history generation sequence is exhausted");
            invalidate_history_locked(*state, FRAMEGEN_INVALIDATE_HISTORY_RESET, old_frames);
        }
        notify_backend_invalidate(*state, FRAMEGEN_INVALIDATE_HISTORY_RESET);
        return succeed();
    });
}

framegen_status_t framegen_context_invalidate(
    framegen_context_t* context, framegen_invalidation_reason_t reason, std::uint64_t* out_history_generation) {
    return guarded([&] {
        if (!context || !context->impl || !out_history_generation || reason < FRAMEGEN_INVALIDATE_RESIZE ||
            (reason > FRAMEGEN_INVALIDATE_DEVICE_LOSS && reason != FRAMEGEN_INVALIDATE_HISTORY_RESET))
            return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "invalidation requires a context, known reason, and generation output");
        auto state = context->impl;
        std::unique_lock backend_lock(state->backend_operation_mutex);
        std::deque<std::shared_ptr<FrameRecord>> old_frames;
        {
            std::scoped_lock lock(state->mutex);
            if (state->destroyed) return fail(FRAMEGEN_STATUS_INVALID_STATE, "context has been destroyed");
            if (state->history_generation == UINT64_MAX) return fail(FRAMEGEN_STATUS_INTERNAL_ERROR, "history generation sequence is exhausted");
            invalidate_history_locked(*state, reason, old_frames);
            *out_history_generation = state->history_generation;
        }
        notify_backend_invalidate(*state, reason);
        return succeed();
    });
}

framegen_status_t framegen_context_collect_statistics(framegen_context_t* context, framegen_statistics_t* out_statistics) {
    return guarded([&] {
        if (!context || !valid_struct(out_statistics)) return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "statistics collection requires a context and valid output");
        auto state = context->impl;
        std::scoped_lock lock(state->mutex);
        if (state->destroyed) return fail(FRAMEGEN_STATUS_INVALID_STATE, "context has been destroyed");
        retire_released_tickets_locked(*state);
        const auto size = out_statistics->struct_size;
        *out_statistics = state->statistics;
        out_statistics->struct_size = size;
        out_statistics->struct_version = FRAMEGEN_ABI_VERSION;
        out_statistics->active_in_flight_requests = state->active_in_flight;
        return succeed();
    });
}

framegen_status_t framegen_get_last_error(std::uint32_t capacity, char* buffer, std::uint32_t* out_required_size) {
    if (!out_required_size || (capacity != 0 && !buffer))
        return fail(FRAMEGEN_STATUS_INVALID_ARGUMENT, "last-error query requires a size output and valid buffer");
    *out_required_size = static_cast<std::uint32_t>(g_last_error_length + 1);
    if (capacity != 0) {
        const auto copied = std::min<std::uint32_t>(capacity - 1, static_cast<std::uint32_t>(g_last_error_length));
        std::memcpy(buffer, g_last_error.data(), copied);
        buffer[copied] = '\0';
    }
    return FRAMEGEN_STATUS_OK;
}

} // extern "C"
