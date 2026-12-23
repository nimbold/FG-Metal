#import "metal_backend.hpp"

#import <Foundation/Foundation.h>
#import <MetalFX/MetalFX.h>
#import <mach-o/dyld.h>
#import <simd/simd.h>

#include "framegen/api.h"
#include "framegen/metal.hpp"
#include "ffx_optical_flow.hpp"
#include "fused_postprocess_shader.hpp"
#include "postprocess_shader.hpp"
#include "rife_model.hpp"
#include "rife_model_shader.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <condition_variable>
#include <cstddef>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <limits>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace framegen::metal {
namespace {

constexpr std::string_view kBackendId = "org.framegen.metal";
std::atomic<std::uint64_t> g_next_device_id{1};

std::optional<std::uint64_t> allocate_device_id() noexcept {
    auto next = g_next_device_id.load(std::memory_order_relaxed);
    while (next != std::numeric_limits<std::uint64_t>::max()) {
        if (g_next_device_id.compare_exchange_weak(next, next + 1, std::memory_order_relaxed)) return next;
    }
    return std::nullopt;
}

Error make_error(ErrorCode code, std::string message) { return Error{code, std::move(message)}; }

std::string error_message(NSError* error, const char* fallback) {
    const char* utf8 = error && error.localizedDescription ? error.localizedDescription.UTF8String : nullptr;
    return utf8 ? utf8 : fallback;
}

std::filesystem::path model_weights_path() {
    if (const char* env = std::getenv("FRAMEGEN_MODEL_WEIGHTS"); env && env[0] != '\0') return env;
    const std::filesystem::path rel("models/local/rife-v4.26/rife-v4.26.fgweights");
    auto search_parents = [&](std::filesystem::path base) -> std::optional<std::filesystem::path> {
        std::error_code ec;
        base = std::filesystem::weakly_canonical(base, ec);
        if (ec) return std::nullopt;
        for (std::size_t depth = 0; depth < 16; ++depth) {
            if (auto c = base / rel; std::filesystem::is_regular_file(c, ec) && !ec) return c;
            ec.clear();
            auto parent = base.parent_path();
            if (parent == base || parent.empty()) break;
            base = parent;
        }
        return std::nullopt;
    };
    std::error_code ec;
    if (auto p = search_parents(std::filesystem::current_path(ec))) return *p;
    std::array<char, 4096> exe{};
    auto size = static_cast<std::uint32_t>(exe.size());
    if (_NSGetExecutablePath(exe.data(), &size) == 0) {
        if (auto p = search_parents(std::filesystem::path(exe.data()).parent_path())) return *p;
    }
    return rel;
}

std::optional<detail::RifeMode> internal_model_mode(std::string& error) {
    const char* env = std::getenv("FRAMEGEN_METAL_MODEL_VARIANT");
    if (!env || env[0] == '\0' || std::string_view(env) == "QUALITY") {
        error.clear();
        return detail::RifeMode::quality;
    }
    if (std::string_view(env) == "BALANCED") {
        error.clear();
        return detail::RifeMode::balanced;
    }
    error = "FRAMEGEN_METAL_MODEL_VARIANT must be QUALITY or BALANCED";
    return std::nullopt;
}

std::optional<detail::MetalEngineKind> internal_engine_kind(std::string& error) {
    const char* env = std::getenv("FRAMEGEN_METAL_BACKEND");
    if (!env || env[0] == '\0') {
        error.clear();
        // Prefer FFX_METALFX by default on supported Apple Silicon Macs
        // (zero external weights, native MetalFX hardware path).
        if (@available(macOS 26.0, *)) {
            id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
            if (dev && [MTLFXFrameInterpolatorDescriptor class] != nil &&
                [MTLFXFrameInterpolatorDescriptor supportsDevice:dev]) {
                return detail::MetalEngineKind::ffx_metalfx;
            }
        }
        return detail::MetalEngineKind::rife;
    }
    if (std::string_view(env) == "RIFE") {
        error.clear();
        return detail::MetalEngineKind::rife;
    }
    if (std::string_view(env) == "FFX_METALFX" || std::string_view(env) == "FFX") {
        error.clear();
        return detail::MetalEngineKind::ffx_metalfx;
    }
    error = "FRAMEGEN_METAL_BACKEND must be RIFE or FFX_METALFX";
    return std::nullopt;
}

constexpr std::array<std::pair<PixelFormat, MTLPixelFormat>, 17> kFormatMap{{
    {PixelFormat::r8_unorm, MTLPixelFormatR8Unorm},
    {PixelFormat::rg8_unorm, MTLPixelFormatRG8Unorm},
    {PixelFormat::rgba8_unorm, MTLPixelFormatRGBA8Unorm},
    {PixelFormat::rgba8_unorm_srgb, MTLPixelFormatRGBA8Unorm_sRGB},
    {PixelFormat::bgra8_unorm, MTLPixelFormatBGRA8Unorm},
    {PixelFormat::bgra8_unorm_srgb, MTLPixelFormatBGRA8Unorm_sRGB},
    {PixelFormat::rgb10a2_unorm, MTLPixelFormatRGB10A2Unorm},
    {PixelFormat::bgr10a2_unorm, MTLPixelFormatBGR10A2Unorm},
    {PixelFormat::rg11b10_float, MTLPixelFormatRG11B10Float},
    {PixelFormat::rgba16_float, MTLPixelFormatRGBA16Float},
    {PixelFormat::rgba32_float, MTLPixelFormatRGBA32Float},
    {PixelFormat::r16_float, MTLPixelFormatR16Float},
    {PixelFormat::rg16_float, MTLPixelFormatRG16Float},
    {PixelFormat::rg32_float, MTLPixelFormatRG32Float},
    {PixelFormat::r32_float, MTLPixelFormatR32Float},
    {PixelFormat::d16_unorm, MTLPixelFormatDepth16Unorm},
    {PixelFormat::d32_float, MTLPixelFormatDepth32Float},
}};

std::optional<MTLPixelFormat> to_metal_format(PixelFormat format) {
    for (const auto& [fg, mtl] : kFormatMap) if (fg == format) return mtl;
    return std::nullopt;
}

std::optional<PixelFormat> from_metal_format(MTLPixelFormat format) {
    for (const auto& [fg, mtl] : kFormatMap) if (mtl == format) return fg;
    return std::nullopt;
}

id<MTLTexture> make_private_texture(id<MTLDevice> device, MTLPixelFormat fmt,
                                    std::uint32_t width, std::uint32_t height,
                                    MTLTextureUsage extra_usage = 0) {
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
        width:width height:height mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | extra_usage;
    return [device newTextureWithDescriptor:d];
}

struct PooledAcquireResult {
    __strong id<MTLTexture> texture;
    detail::OutputPoolSlot* slot{nullptr};
};

PooledAcquireResult acquire_pooled_output_texture(
    id<MTLDevice> device, detail::OutputTexturePool& pool,
    id<MTLSharedEvent> completion_event, MTLPixelFormat fmt,
    std::uint32_t width, std::uint32_t height,
    id<MTLTexture> prev_native, id<MTLTexture> curr_native) {
    const MTLTextureUsage usage =
        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite |
        MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
    if (pool.width != width || pool.height != height || pool.format != fmt || !pool.heap) {
        pool.slots = {};
        pool.heap = nil;
        pool.width = 0;
        pool.height = 0;
        pool.format = MTLPixelFormatInvalid;

        MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
            width:width height:height mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = usage;
        const MTLSizeAndAlign sa = [device heapTextureSizeAndAlignWithDescriptor:td];
        const NSUInteger stride = (sa.size + sa.align - 1u) & ~(sa.align - 1u);

        MTLHeapDescriptor* hd = [[MTLHeapDescriptor alloc] init];
        hd.type = MTLHeapTypeAutomatic;
        hd.storageMode = MTLStorageModePrivate;
        hd.size = stride * detail::OutputTexturePool::kCapacity + sa.align * 2u;
        id<MTLHeap> heap = [device newHeapWithDescriptor:hd];
        if (heap) {
            bool all_ok = true;
            for (auto& slot : pool.slots) {
                slot.texture = [heap newTextureWithDescriptor:td];
                slot.in_use.reset();
                slot.signaled_value = 0;
                if (!slot.texture) { all_ok = false; break; }
            }
            if (all_ok) {
                pool.heap = heap;
                pool.width = width;
                pool.height = height;
                pool.format = fmt;
                pool.cursor = 0;
                pool.allocations += detail::OutputTexturePool::kCapacity;
                if (@available(macOS 26.0, *)) {
                    // Allocate a fresh residency set so any still-in-flight Metal 4
                    // CB keeps the previous pool's allocations resident until done.
                    MTLResidencySetDescriptor* rsd = [[MTLResidencySetDescriptor alloc] init];
                    rsd.initialCapacity = 8;
                    id<MTLResidencySet> fresh_rs = [device newResidencySetWithDescriptor:rsd error:nil];
                    if (fresh_rs) {
                        [fresh_rs addAllocation:heap];
                        for (const auto& slot : pool.slots) {
                            if (slot.texture) [fresh_rs addAllocation:slot.texture];
                        }
                        [fresh_rs commit];
                        pool.residency_set = fresh_rs;
                    }
                }
            } else {
                pool.slots = {};
            }
        }
    }

    const std::uint64_t signaled = completion_event ? completion_event.signaledValue : 0;
    if (pool.heap) {
        for (std::size_t step = 0; step < detail::OutputTexturePool::kCapacity; ++step) {
            const std::size_t idx = (pool.cursor + step) % detail::OutputTexturePool::kCapacity;
            auto& slot = pool.slots[idx];
            if (slot.texture && slot.in_use.expired() && signaled >= slot.signaled_value &&
                slot.texture != prev_native && slot.texture != curr_native) {
                pool.cursor = (idx + 1u) % detail::OutputTexturePool::kCapacity;
                ++pool.reuses;
                return PooledAcquireResult{slot.texture, &slot};
            }
        }
    }
    ++pool.allocations;
    return PooledAcquireResult{make_private_texture(device, fmt, width, height, MTLTextureUsageRenderTarget), nullptr};
}

struct alignas(16) FusedPostprocessParamsGpu {
    std::uint32_t enableHudStability;
    std::uint32_t enableAutoHud;
    std::uint32_t recoverMotion;
    std::uint32_t hasMaskHistory;
    std::uint32_t hasSourceMask;
    std::uint32_t useCurrentUi;
    std::uint32_t resetHistory;
    std::uint32_t hasFfxCut;
    std::uint32_t hasCoarseMv;
    std::uint32_t coarseMvIsFullres;
    float engageAlpha;
    float releaseAlpha;
    float thinDeltaMax;
    float thinEdgeMin;
    float contrastFloor;
    float ratioLow;
    float ratioHigh;
    float absDeltaMax;
};
static_assert(sizeof(FusedPostprocessParamsGpu) == 80);

simd_float4x4 to_simd_mat4(const std::array<float, 16>& m) {
    return simd_matrix(
        simd_make_float4(m[0], m[1], m[2], m[3]),
        simd_make_float4(m[4], m[5], m[6], m[7]),
        simd_make_float4(m[8], m[9], m[10], m[11]),
        simd_make_float4(m[12], m[13], m[14], m[15]));
}

std::shared_ptr<detail::MetalTextureResource> make_private_resource(
    id<MTLDevice> device, MTLPixelFormat mtl_fmt, PixelFormat fg_fmt, ColorSpace cs,
    std::uint32_t width, std::uint32_t height, std::uint64_t device_id) {
    id<MTLTexture> tex = make_private_texture(device, mtl_fmt, width, height);
    if (tex == nil) return {};
    return std::make_shared<detail::MetalTextureResource>(
        device, tex, TextureDescriptor{width, height, fg_fmt, cs, AlphaMode::opaque}, device_id);
}

struct TemporalCutTileStats {
    std::uint32_t histogram_a[16], histogram_b[16];
    float difference_sum, generated_residual_sum;
    std::uint32_t changed_count, sample_count;
};
struct TemporalCutSummary {
    float histogram_difference, downsampled_difference, generated_residual, changed_fraction;
    std::uint32_t scene_cut;
};
static_assert(sizeof(TemporalCutTileStats) == 144);
static_assert(sizeof(TemporalCutSummary) == 20);
static_assert(offsetof(TemporalCutSummary, scene_cut) == 16);

struct TemporalCutTileParameters { std::uint32_t groups_x, width, height; float interpolation; };
struct TemporalCutReduceParameters { std::uint32_t tile_count, force_reset; };
struct TemporalQualityParameters {
    float interpolation, history_time_scale;
    std::uint32_t policy, debug_visualization, force_reset, force_real_fallback;
    std::uint32_t advance_history, reuse_cached_output, current_source, scene_is_srgb, has_hud_mask, recover_motion;
};
struct ExplicitUiParameters {
    float interpolation;
    std::uint32_t current_ui, alpha_mode, scene_is_srgb, ui_is_srgb, debug_visualization;
};
struct AutomaticHudParameters {
    float interpolation, engagement_alpha, release_alpha;
    std::uint32_t current_ui, has_history, debug_visualization, reset_history, has_cut_summary;
    std::uint32_t has_source_mask, has_ffx_cut, release_moving;
};

std::shared_ptr<detail::MetalTextureResource> as_metal_resource(const Texture& texture) {
    return std::dynamic_pointer_cast<detail::MetalTextureResource>(texture.resource());
}

std::uint64_t abs_distance(std::int64_t left, std::int64_t right) noexcept {
    const auto a = static_cast<std::uint64_t>(left), b = static_cast<std::uint64_t>(right);
    return left <= right ? b - a : a - b;
}

bool select_current_ui(const FrameSubmission& s) {
    if (s.hud_options.ui_source == UiTemporalSource::previous_frame) return false;
    if (s.hud_options.ui_source == UiTemporalSource::current_frame) return true;
    const auto ep = [](const FrameTiming& t) {
        return t.desired_presentation_timestamp_ns != unknown_timestamp_ns ? t.desired_presentation_timestamp_ns : t.timestamp_ns;
    };
    std::int64_t target{};
    if (s.desired_presentation_timestamp_ns != unknown_timestamp_ns) target = s.desired_presentation_timestamp_ns;
    else if (s.interpolation_timestamp_ns != unknown_timestamp_ns) target = s.interpolation_timestamp_ns;
    else return s.interpolation >= 0.5F;
    return abs_distance(target, ep(s.current.timing)) <= abs_distance(target, ep(s.previous.timing));
}

bool select_temporal_current_source(const FrameSubmission& s) {
    if (s.interpolation_timestamp_ns == unknown_timestamp_ns) return s.interpolation >= 0.5F;
    const auto cur_d = abs_distance(s.interpolation_timestamp_ns, s.current.timing.timestamp_ns);
    const auto prev_d = abs_distance(s.interpolation_timestamp_ns, s.previous.timing.timestamp_ns);
    return cur_d <= prev_d || cur_d - prev_d <= 1;
}

std::optional<bool> transfer_is_srgb(const TextureDescriptor& d, const FrameColorMetadata& m) {
    if (m.transfer_function == TransferFunction::srgb && d.color_space == ColorSpace::srgb) return true;
    if (m.transfer_function == TransferFunction::linear && d.color_space == ColorSpace::linear_srgb) return false;
    if (m.transfer_function != TransferFunction::unknown) return std::nullopt;
    if (d.color_space == ColorSpace::srgb) return true;
    if (d.color_space == ColorSpace::linear_srgb) return false;
    return std::nullopt;
}

bool is_sdr_or_unspecified(const FrameColorMetadata& m) {
    return m.dynamic_range == DynamicRange::unknown || m.dynamic_range == DynamicRange::sdr;
}

bool same_texture_descriptor(const TextureDescriptor& a, const TextureDescriptor& b) {
    return a.width == b.width && a.height == b.height && a.format == b.format &&
           a.color_space == b.color_space && a.alpha_mode == b.alpha_mode;
}

bool same_color_metadata(const FrameColorMetadata& a, const FrameColorMetadata& b) {
    return a.transfer_function == b.transfer_function && a.dynamic_range == b.dynamic_range;
}

bool ordered_timing(const FrameSubmission& s) {
    const auto& p = s.previous.timing;
    const auto& c = s.current.timing;
    return p.sequence < c.sequence && p.timestamp_ns != unknown_timestamp_ns &&
           c.timestamp_ns != unknown_timestamp_ns && p.timestamp_ns < c.timestamp_ns &&
           p.clock_domain != 0 && p.clock_domain == c.clock_domain;
}

bool interpolation_matches_timestamp(const FrameSubmission& s) {
    if (s.interpolation_timestamp_ns == unknown_timestamp_ns) return true;
    const auto prev = s.previous.timing.timestamp_ns, curr = s.current.timing.timestamp_ns, tgt = s.interpolation_timestamp_ns;
    if (prev == unknown_timestamp_ns || curr == unknown_timestamp_ns || tgt <= prev || tgt >= curr) return false;
    const auto interval = static_cast<std::uint64_t>(curr) - static_cast<std::uint64_t>(prev);
    const auto offset = static_cast<std::uint64_t>(tgt) - static_cast<std::uint64_t>(prev);
    return std::abs(static_cast<long double>(offset) / static_cast<long double>(interval) -
                    static_cast<long double>(s.interpolation)) <= 1.0e-6L;
}

void dispatch_2d(id<MTLComputeCommandEncoder> enc, id<MTLComputePipelineState> pso,
                 std::uint32_t width, std::uint32_t height) {
    [enc setComputePipelineState:pso];
    const NSUInteger tw = pso.threadExecutionWidth;
    const NSUInteger th = std::max<NSUInteger>(1, std::min<NSUInteger>(8, pso.maxTotalThreadsPerThreadgroup / tw));
    [enc dispatchThreads:MTLSizeMake(width, height, 1) threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
}

class MetalEventSyncPoint {
public:
    virtual ~MetalEventSyncPoint() = default;
    [[nodiscard]] virtual id<MTLSharedEvent> event() const noexcept = 0;
    [[nodiscard]] virtual std::uint64_t value() const noexcept = 0;
};

class MetalEventDependency final : public GpuSyncPoint, public MetalEventSyncPoint {
public:
    MetalEventDependency(id<MTLSharedEvent> event, std::uint64_t value, std::uint64_t device_id)
        : event_(event), value_(value), device_id_(device_id) {}
    [[nodiscard]] std::string_view backend_id() const noexcept override { return kBackendId; }
    [[nodiscard]] std::uint64_t device_id() const noexcept override { return device_id_; }
    [[nodiscard]] std::optional<bool> is_signaled() const noexcept override { return event_.signaledValue >= value_; }
    [[nodiscard]] id<MTLSharedEvent> event() const noexcept override { return event_; }
    [[nodiscard]] std::uint64_t value() const noexcept override { return value_; }
private:
    __strong id<MTLSharedEvent> event_;
    std::uint64_t value_, device_id_;
};

class MetalCompletion final : public GpuCompletion, public MetalEventSyncPoint {
public:
    MetalCompletion(id<MTLCommandBuffer> first_cb, id<MTLCommandBuffer> cb, id<MTLSharedEvent> event,
                    std::uint64_t value, std::uint64_t device_id,
                    std::shared_ptr<TextureResource> prev, std::shared_ptr<TextureResource> curr,
                    std::shared_ptr<TextureResource> out, std::vector<std::shared_ptr<TextureResource>> aux,
                    std::vector<std::shared_ptr<const GpuSyncPoint>> deps)
        : first_cb_(first_cb), cb_(cb), event_(event), value_(value), device_id_(device_id),
          prev_(std::move(prev)), curr_(std::move(curr)), out_(std::move(out)),
          aux_(std::move(aux)), deps_(std::move(deps)) {}

    [[nodiscard]] std::string_view backend_id() const noexcept override { return kBackendId; }
    [[nodiscard]] std::uint64_t device_id() const noexcept override { return device_id_; }
    [[nodiscard]] id<MTLSharedEvent> event() const noexcept override { return event_; }
    [[nodiscard]] std::uint64_t value() const noexcept override { return value_; }
    [[nodiscard]] bool is_complete() const noexcept override { return poll_status() != GpuCompletionStatus::pending; }

    [[nodiscard]] GpuCompletionStatus poll_status() const noexcept override {
        if (first_cb_.status == MTLCommandBufferStatusError || cb_.status == MTLCommandBufferStatusError) {
            return GpuCompletionStatus::failed;
        }
        return cb_.status == MTLCommandBufferStatusCompleted ? GpuCompletionStatus::complete : GpuCompletionStatus::pending;
    }

    [[nodiscard]] std::optional<std::uint64_t> gpu_execution_time_ns() const noexcept override {
        const auto range = gpu_time_range_ns();
        if (!range || range->second < range->first) return std::nullopt;
        const __int128 elapsed = static_cast<__int128>(range->second) - static_cast<__int128>(range->first);
        if (elapsed > static_cast<__int128>(std::numeric_limits<std::uint64_t>::max())) return std::nullopt;
        return static_cast<std::uint64_t>(elapsed);
    }

    [[nodiscard]] std::optional<std::pair<std::int64_t, std::int64_t>> gpu_time_range_ns() const noexcept override {
        const NSTimeInterval s = first_cb_.GPUStartTime, e = cb_.GPUEndTime;
        if (!std::isfinite(s) || !std::isfinite(e) || s <= 0.0 || e < s) return std::nullopt;
        const long double sns = static_cast<long double>(s) * 1'000'000'000.0L;
        const long double ens = static_cast<long double>(e) * 1'000'000'000.0L;
        if (sns < static_cast<long double>(std::numeric_limits<std::int64_t>::min() + 1) ||
            ens > static_cast<long double>(std::numeric_limits<std::int64_t>::max())) return std::nullopt;
        return std::pair{static_cast<std::int64_t>(sns), static_cast<std::int64_t>(ens)};
    }

    [[nodiscard]] Result<void> wait() override {
        [cb_ waitUntilCompleted];
        if (first_cb_.status == MTLCommandBufferStatusError) {
            return std::unexpected(make_error(ErrorCode::backend_failure, error_message(first_cb_.error, "Metal command buffer failed")));
        }
        if (cb_.status == MTLCommandBufferStatusError) {
            return std::unexpected(make_error(ErrorCode::backend_failure, error_message(cb_.error, "Metal command buffer failed")));
        }
        return {};
    }

private:
    __strong id<MTLCommandBuffer> first_cb_, cb_;
    __strong id<MTLSharedEvent> event_;
    std::uint64_t value_, device_id_;
    std::shared_ptr<TextureResource> prev_, curr_, out_;
    std::vector<std::shared_ptr<TextureResource>> aux_;
    std::vector<std::shared_ptr<const GpuSyncPoint>> deps_;
};

struct Metal4CompletionState final {
    std::mutex mutex;
    std::condition_variable cv;
    std::atomic<std::uint8_t> status{0}; // 0=pending, 1=complete, 2=failed
    double gpu_start_s{0.0};
    double gpu_end_s{0.0};
    std::string error_msg;
};

class Metal4Completion final : public GpuCompletion, public MetalEventSyncPoint {
public:
    Metal4Completion(std::shared_ptr<Metal4CompletionState> state, id<MTLSharedEvent> event,
                     std::uint64_t value, std::uint64_t device_id,
                     std::shared_ptr<TextureResource> prev, std::shared_ptr<TextureResource> curr,
                     std::shared_ptr<TextureResource> out, std::vector<std::shared_ptr<TextureResource>> aux,
                     std::vector<std::shared_ptr<const GpuSyncPoint>> deps)
        : state_(std::move(state)), event_(event), value_(value), device_id_(device_id),
          prev_(std::move(prev)), curr_(std::move(curr)), out_(std::move(out)),
          aux_(std::move(aux)), deps_(std::move(deps)) {}

    [[nodiscard]] std::string_view backend_id() const noexcept override { return kBackendId; }
    [[nodiscard]] std::uint64_t device_id() const noexcept override { return device_id_; }
    [[nodiscard]] id<MTLSharedEvent> event() const noexcept override { return event_; }
    [[nodiscard]] std::uint64_t value() const noexcept override { return value_; }
    [[nodiscard]] bool is_complete() const noexcept override { return poll_status() != GpuCompletionStatus::pending; }

    [[nodiscard]] GpuCompletionStatus poll_status() const noexcept override {
        const auto s = state_->status.load(std::memory_order_acquire);
        if (s == 2u) return GpuCompletionStatus::failed;
        if (s == 1u) return GpuCompletionStatus::complete;
        return GpuCompletionStatus::pending;
    }

    [[nodiscard]] std::optional<std::uint64_t> gpu_execution_time_ns() const noexcept override {
        const auto range = gpu_time_range_ns();
        if (!range || range->second < range->first) return std::nullopt;
        const __int128 elapsed = static_cast<__int128>(range->second) - static_cast<__int128>(range->first);
        if (elapsed > static_cast<__int128>(std::numeric_limits<std::uint64_t>::max())) return std::nullopt;
        return static_cast<std::uint64_t>(elapsed);
    }

    [[nodiscard]] std::optional<std::pair<std::int64_t, std::int64_t>> gpu_time_range_ns() const noexcept override {
        if (state_->status.load(std::memory_order_acquire) == 0u) return std::nullopt;
        std::scoped_lock lock(state_->mutex);
        const double s = state_->gpu_start_s, e = state_->gpu_end_s;
        if (!std::isfinite(s) || !std::isfinite(e) || s <= 0.0 || e < s) return std::nullopt;
        const long double sns = static_cast<long double>(s) * 1'000'000'000.0L;
        const long double ens = static_cast<long double>(e) * 1'000'000'000.0L;
        if (sns < static_cast<long double>(std::numeric_limits<std::int64_t>::min() + 1) ||
            ens > static_cast<long double>(std::numeric_limits<std::int64_t>::max())) return std::nullopt;
        return std::pair{static_cast<std::int64_t>(sns), static_cast<std::int64_t>(ens)};
    }

    [[nodiscard]] Result<void> wait() override {
        std::unique_lock lock(state_->mutex);
        state_->cv.wait(lock, [&] { return state_->status.load(std::memory_order_acquire) != 0u; });
        if (state_->status.load(std::memory_order_acquire) == 2u) {
            return std::unexpected(make_error(ErrorCode::backend_failure,
                state_->error_msg.empty() ? "Metal 4 command buffer failed" : state_->error_msg));
        }
        return {};
    }

private:
    std::shared_ptr<Metal4CompletionState> state_;
    __strong id<MTLSharedEvent> event_;
    std::uint64_t value_, device_id_;
    std::shared_ptr<TextureResource> prev_, curr_, out_;
    std::vector<std::shared_ptr<TextureResource>> aux_;
    std::vector<std::shared_ptr<const GpuSyncPoint>> deps_;
};

} // namespace

namespace detail {

std::filesystem::path rife_model_weights_path() { return model_weights_path(); }

bool rife_runtime_available() noexcept {
    try {
        std::string err;
        auto kind = internal_engine_kind(err);
        if (!kind) return false;
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) return false;
        if (*kind == detail::MetalEngineKind::ffx_metalfx) {
            if (@available(macOS 26.0, *)) {
                return [MTLFXFrameInterpolatorDescriptor class] != nil &&
                       [MTLFXFrameInterpolatorDescriptor supportsDevice:dev];
            }
            return false;
        }
        std::error_code ec;
        return std::filesystem::is_regular_file(rife_model_weights_path(), ec) && !ec &&
               internal_model_mode(err).has_value();
    } catch (...) {
        return false;
    }
}

bool ffx_metalfx_active() noexcept {
    try {
        std::string err;
        auto kind = internal_engine_kind(err);
        return kind && *kind == detail::MetalEngineKind::ffx_metalfx;
    } catch (...) {
        return false;
    }
}

MetalTextureResource::MetalTextureResource(id<MTLDevice> device, id<MTLTexture> texture,
                                           TextureDescriptor descriptor, std::uint64_t device_id,
                                           const void* resource_identity)
    : device_(device), texture_(texture), descriptor_(descriptor), device_id_(device_id),
      resource_identity_(resource_identity) {}

TextureDescriptor MetalTextureResource::descriptor() const noexcept { return descriptor_; }
std::string_view MetalTextureResource::backend_id() const noexcept { return kBackendId; }
std::uint64_t MetalTextureResource::device_id() const noexcept { return device_id_; }
id<MTLTexture> MetalTextureResource::native_texture() const noexcept { return texture_; }
bool MetalTextureResource::belongs_to(id<MTLDevice> device) const noexcept { return device_ == device; }
const void* MetalTextureResource::resource_identity() const noexcept {
    return resource_identity_ ? resource_identity_ : (__bridge const void*)texture_;
}

MetalBackend::MetalBackend(id<MTLDevice> device, id<MTLCommandQueue> queue,
                           id<MTLComputePipelineState> explicit_ui_pipeline,
                           id<MTLComputePipelineState> automatic_hud_pipeline,
                           id<MTLComputePipelineState> temporal_cut_tiles_pipeline,
                           id<MTLComputePipelineState> temporal_cut_reduce_pipeline,
                           id<MTLComputePipelineState> temporal_quality_pipeline,
                           id<MTLComputePipelineState> temporal_history_commit_pipeline,
                           id<MTLComputePipelineState> fused_postprocess_pipeline,
                           id<MTLSharedEvent> completion_event,
                           std::shared_ptr<MetalRifeModel> rife_model,
                           RifeMode rife_mode,
                           std::shared_ptr<const FfxKernels> ffx_kernels,
                           std::uint64_t device_id, FfxOptions options)
    : device_(device), queue_(queue), explicit_ui_pipeline_(explicit_ui_pipeline),
      automatic_hud_pipeline_(automatic_hud_pipeline),
      temporal_cut_tiles_pipeline_(temporal_cut_tiles_pipeline),
      temporal_cut_reduce_pipeline_(temporal_cut_reduce_pipeline),
      temporal_quality_pipeline_(temporal_quality_pipeline),
      temporal_history_commit_pipeline_(temporal_history_commit_pipeline),
      fused_postprocess_pipeline_(fused_postprocess_pipeline),
      completion_event_(completion_event), rife_model_(std::move(rife_model)),
      rife_mode_(rife_mode), ffx_kernels_(std::move(ffx_kernels)), ffx_options_(options), device_id_(device_id),
      backend_identity_(std::make_shared<const std::uint8_t>(0)) {
    if (ffx_kernels_ && ffx_options_.use_metal4) {
        if (@available(macOS 26.0, *)) {
            if ([MTLFXFrameInterpolatorDescriptor supportsMetal4FX:device_]) {
                id<MTL4CommandQueue> q4 = [device_ newMTL4CommandQueue];
                bool slots_ok = (q4 != nil);
                for (auto& slot : mtl4_slots_) {
                    if (!slots_ok) break;
                    slot.allocator = [device_ newCommandAllocator];
                    slot.command_buffer = [device_ newCommandBuffer];
                    slot.signaled_value = 0;
                    if (!slot.allocator || !slot.command_buffer) slots_ok = false;
                }
                if (slots_ok) {
                    mtl4_queue_ = q4;
                } else {
                    mtl4_slots_ = {};
                }
            }
        }
    }
}

std::string_view MetalBackend::backend_id() const noexcept { return kBackendId; }
std::uint64_t MetalBackend::device_id() const noexcept { return device_id_; }
id<MTLDevice> MetalBackend::native_device() const noexcept { return device_; }
bool MetalBackend::uses_metal4_queue() const noexcept {
    if (@available(macOS 26.0, *)) {
        return mtl4_queue_ != nil;
    }
    return false;
}

std::shared_ptr<BackendStreamState> MetalBackend::create_stream_state() {
    auto s = std::make_shared<MetalBackendStreamState>();
    s->device_id = device_id_;
    s->backend_identity = backend_identity_;
    return s;
}

Result<GeneratedFrame> MetalBackend::submit(const FrameSubmission& submission) {
    const auto& previous = submission.previous.texture;
    const auto& current = submission.current.texture;
    if (!previous || !current) return std::unexpected(make_error(ErrorCode::invalid_argument, "both Metal input textures must be valid"));
    if (!std::isfinite(submission.interpolation) || submission.interpolation < 0.0F || submission.interpolation > 1.0F) {
        return std::unexpected(make_error(ErrorCode::invalid_argument, "interpolation must be finite and in [0, 1]"));
    }
    if (previous.backend_id() != kBackendId || current.backend_id() != kBackendId ||
        previous.device_id() != device_id_ || current.device_id() != device_id_) {
        return std::unexpected(make_error(ErrorCode::incompatible_resource, "Metal textures belong to another backend device"));
    }
    auto prev_res = as_metal_resource(previous), curr_res = as_metal_resource(current);
    if (!prev_res || !curr_res || !prev_res->belongs_to(device_) || !curr_res->belongs_to(device_)) {
        return std::unexpected(make_error(ErrorCode::incompatible_resource, "Metal texture resources are not owned by this device"));
    }

    auto stream = std::dynamic_pointer_cast<MetalBackendStreamState>(submission.backend_stream_state);
    const bool temporal_requested = submission.temporal_quality.policy != TemporalQualityPolicy::disabled ||
        submission.temporal_quality.debug_visualization != TemporalQualityDebugVisualization::disabled;
    if ((submission.hud_options.mode == HudMode::automatic_protection || temporal_requested) && !stream) {
        return std::unexpected(make_error(ErrorCode::invalid_argument,
            "temporal Metal quality features require a backend stream state; submit through FrameGenerator or provide one"));
    }
    if (!stream) {
        stream = std::make_shared<MetalBackendStreamState>();
        stream->device_id = device_id_;
        stream->backend_identity = backend_identity_;
    } else if (stream->device_id != device_id_ || stream->backend_identity != backend_identity_) {
        return std::unexpected(make_error(ErrorCode::incompatible_resource,
            "Metal backend stream state belongs to another backend instance or device"));
    }

    auto reject_temporal = [&](Error err) -> Result<GeneratedFrame> {
        if (temporal_requested) stream->temporal_async_reset_epoch.fetch_add(1, std::memory_order_release);
        return std::unexpected(std::move(err));
    };
    if (temporal_requested && !ordered_timing(submission)) {
        return reject_temporal(make_error(ErrorCode::invalid_argument, "temporal quality requires ordered source timing in one known clock domain"));
    }
    if (!interpolation_matches_timestamp(submission)) {
        return reject_temporal(make_error(ErrorCode::invalid_argument, "interpolation timestamp must be strictly bracketed and match the interpolation fraction"));
    }

    const auto prev_desc = previous.descriptor(), curr_desc = current.descriptor();
    if (!same_texture_descriptor(prev_desc, curr_desc)) {
        return reject_temporal(make_error(ErrorCode::incompatible_resource, "Metal input texture descriptions must match"));
    }
    const auto prev_srgb = transfer_is_srgb(prev_desc, submission.previous.color_metadata);
    const auto curr_srgb = transfer_is_srgb(curr_desc, submission.current.color_metadata);
    if (!ffx_kernels_) {
        if (prev_desc.format != PixelFormat::rgba8_unorm ||
            (prev_desc.color_space != ColorSpace::srgb && prev_desc.color_space != ColorSpace::linear_srgb) ||
            prev_desc.alpha_mode != AlphaMode::opaque || !prev_srgb || !curr_srgb || *prev_srgb != *curr_srgb ||
            !is_sdr_or_unspecified(submission.previous.color_metadata) || !is_sdr_or_unspecified(submission.current.color_metadata)) {
            return reject_temporal(make_error(ErrorCode::unsupported_format, "RIFE requires matching RGBA8 opaque sRGB or linear-sRGB SDR textures"));
        }
        if (auto v = MetalRifeModel::validate_dimensions(prev_desc.width, prev_desc.height, rife_mode_); !v) {
            return reject_temporal(v.error());
        }
    } else {
        const bool fmt_ok = (prev_desc.format == PixelFormat::rgba8_unorm ||
                             prev_desc.format == PixelFormat::bgra8_unorm ||
                             prev_desc.format == PixelFormat::rgb10a2_unorm ||
                             prev_desc.format == PixelFormat::bgr10a2_unorm ||
                             prev_desc.format == PixelFormat::rgba16_float);
        if (!fmt_ok || !prev_srgb || !curr_srgb || *prev_srgb != *curr_srgb) {
            return reject_temporal(make_error(ErrorCode::unsupported_format,
                "FFX_METALFX requires matching RGBA8/BGRA8/RGB10A2/RGBA16F textures"));
        }
        if (prev_desc.width < 64U || prev_desc.height < 64U) {
            return reject_temporal(make_error(ErrorCode::invalid_argument,
                "FFX_METALFX requires dimensions >= 64x64"));
        }
    }
    id<MTLTexture> prev_native = prev_res->native_texture(), curr_native = curr_res->native_texture();
    if ((prev_native.usage & MTLTextureUsageShaderRead) == 0 || (curr_native.usage & MTLTextureUsageShaderRead) == 0) {
        return reject_temporal(make_error(ErrorCode::unsupported_format, "Metal input textures must allow shader reads"));
    }

    const auto scene_format = prev_native.pixelFormat;
    std::unique_lock history_lock(stream->automatic_history_mutex);
    const auto seen_reset_epoch = stream->temporal_async_reset_epoch.load(std::memory_order_acquire);
    const bool async_reset = seen_reset_epoch != stream->temporal_handled_reset_epoch;
    auto temporal_plan = stream->temporal_controller.begin(submission, prev_desc, async_reset);
    if (temporal_plan.stale_submission) {
        // Even a fallback dispatch writes GPU scratch and can resize history
        // before commit. Keep those writes off the active stream entirely.
        stream = std::make_shared<MetalBackendStreamState>();
        stream->device_id = device_id_;
        stream->backend_identity = backend_identity_;
    }

    bool temporal_needs_init = false;
    std::uint32_t temporal_write_idx = 1U - stream->temporal_history_index;
    if (temporal_plan.enabled) {
        const bool desc_changed = stream->temporal_history[0] &&
            (!same_texture_descriptor(prev_desc, stream->temporal_history_descriptor) ||
             !same_color_metadata(submission.current.color_metadata, stream->temporal_history_color_metadata));
        const bool dim_changed = stream->temporal_history_width != prev_desc.width || stream->temporal_history_height != prev_desc.height;
        const std::uint32_t gx = (prev_desc.width + 63U) / 64U, gy = (prev_desc.height + 63U) / 64U;
        const std::uint64_t tiles = static_cast<std::uint64_t>(gx) * gy;
        if (tiles == 0 || tiles > std::numeric_limits<std::uint32_t>::max() ||
            tiles > std::numeric_limits<NSUInteger>::max() / sizeof(TemporalCutTileStats)) {
            return std::unexpected(make_error(ErrorCode::allocation_failure, "temporal scene-cut statistics exceed Metal buffer limits"));
        }
        const bool bufs_changed = !stream->temporal_cut_tile_buffer || !stream->temporal_cut_summary_buffer ||
            !stream->temporal_history_valid_buffer || stream->temporal_cut_group_count_x != gx ||
            stream->temporal_cut_group_count_y != gy;
        if (!stream->temporal_history[0] || !stream->temporal_history[1] || desc_changed || dim_changed || bufs_changed) {
            auto h0 = make_private_resource(device_, scene_format, prev_desc.format, prev_desc.color_space, prev_desc.width, prev_desc.height, device_id_);
            auto h1 = make_private_resource(device_, scene_format, prev_desc.format, prev_desc.color_space, prev_desc.width, prev_desc.height, device_id_);
            id<MTLBuffer> tb = [device_ newBufferWithLength:static_cast<NSUInteger>(tiles * sizeof(TemporalCutTileStats)) options:MTLResourceStorageModePrivate];
            id<MTLBuffer> sb = [device_ newBufferWithLength:sizeof(TemporalCutSummary) options:MTLResourceStorageModePrivate];
            id<MTLBuffer> vb = [device_ newBufferWithLength:sizeof(std::uint32_t) options:MTLResourceStorageModePrivate];
            if (!h0 || !h1 || !tb || !sb || !vb) {
                return std::unexpected(make_error(ErrorCode::allocation_failure, "Metal could not allocate temporal quality history or scene-cut buffers"));
            }
            stream->temporal_history[0] = std::move(h0);
            stream->temporal_history[1] = std::move(h1);
            stream->temporal_history_descriptor = prev_desc;
            stream->temporal_history_color_metadata = submission.current.color_metadata;
            stream->temporal_history_width = prev_desc.width;
            stream->temporal_history_height = prev_desc.height;
            stream->temporal_history_index = 0;
            stream->temporal_cut_tile_buffer = tb;
            stream->temporal_cut_summary_buffer = sb;
            stream->temporal_history_valid_buffer = vb;
            stream->temporal_cut_group_count_x = gx;
            stream->temporal_cut_group_count_y = gy;
            stream->temporal_history_initialized = false;
            temporal_write_idx = 1;
        }
        temporal_needs_init = !stream->temporal_history_initialized;
    }
    const bool temporal_gpu_reset = temporal_plan.enabled &&
        (temporal_plan.force_reset || temporal_needs_init || (!temporal_plan.use_history && !temporal_plan.reuse_cached_output));

    const bool current_ui = select_current_ui(submission);
    std::shared_ptr<MetalTextureResource> selected_ui_res, temporal_hud_mask_res;
    id<MTLTexture> prev_ui_native = nil, curr_ui_native = nil, temporal_hud_mask_native = nil;
    std::vector<std::shared_ptr<TextureResource>> aux_resources;

    if (submission.hud_options.mode == HudMode::explicit_ui_plane) {
        const auto& prev_ui = submission.previous.optional_inputs.ui_texture;
        const auto& curr_ui_tex = submission.current.optional_inputs.ui_texture;
        if (!prev_ui || !curr_ui_tex) {
            return std::unexpected(make_error(ErrorCode::invalid_argument, "explicit UI-plane mode requires a UI texture on both source frames"));
        }
        const auto p_ui_d = prev_ui.descriptor(), c_ui_d = curr_ui_tex.descriptor();
        auto valid_ui = [&](const TextureDescriptor& d) {
            return d.width == prev_desc.width && d.height == prev_desc.height && d.format == PixelFormat::rgba8_unorm &&
                   (d.color_space == ColorSpace::srgb || d.color_space == ColorSpace::linear_srgb) && d.alpha_mode != AlphaMode::unknown;
        };
        const auto p_ui_srgb = transfer_is_srgb(p_ui_d, submission.previous.optional_inputs.ui_color_metadata);
        const auto c_ui_srgb = transfer_is_srgb(c_ui_d, submission.current.optional_inputs.ui_color_metadata);
        if (!valid_ui(p_ui_d) || !valid_ui(c_ui_d) || p_ui_d.alpha_mode != c_ui_d.alpha_mode ||
            !p_ui_srgb || !c_ui_srgb ||
            !is_sdr_or_unspecified(submission.previous.optional_inputs.ui_color_metadata) ||
            !is_sdr_or_unspecified(submission.current.optional_inputs.ui_color_metadata)) {
            return std::unexpected(make_error(ErrorCode::unsupported_format,
                "explicit UI composition requires opaque sRGB/linear-sRGB scene color and matching RGBA8 SDR UI planes with declared alpha"));
        }
        if (prev_ui.resource_identity() == previous.resource_identity() || prev_ui.resource_identity() == current.resource_identity() ||
            curr_ui_tex.resource_identity() == previous.resource_identity() || curr_ui_tex.resource_identity() == current.resource_identity()) {
            return std::unexpected(make_error(ErrorCode::incompatible_resource, "scene color and explicit UI plane must use distinct texture storage"));
        }
        auto p_ui_res = as_metal_resource(prev_ui), c_ui_res = as_metal_resource(curr_ui_tex);
        if (!p_ui_res || !c_ui_res || !p_ui_res->belongs_to(device_) || !c_ui_res->belongs_to(device_)) {
            return std::unexpected(make_error(ErrorCode::incompatible_resource, "explicit UI plane is not owned by this Metal device"));
        }
        prev_ui_native = p_ui_res->native_texture();
        curr_ui_native = c_ui_res->native_texture();
        if ((prev_ui_native.usage & MTLTextureUsageShaderRead) == 0 || (curr_ui_native.usage & MTLTextureUsageShaderRead) == 0) {
            return std::unexpected(make_error(ErrorCode::unsupported_format, "Metal UI textures must allow shader reads"));
        }
        if (prev_ui_native == prev_native || prev_ui_native == curr_native || curr_ui_native == prev_native || curr_ui_native == curr_native) {
            return std::unexpected(make_error(ErrorCode::incompatible_resource, "scene color and explicit UI plane must not alias the same Metal texture"));
        }
        selected_ui_res = current_ui ? c_ui_res : p_ui_res;
        aux_resources.push_back(p_ui_res);
        aux_resources.push_back(c_ui_res);
    }

    // A source mask describes only its own endpoint. Temporal rejection
    // may conservatively use the other endpoint, but compositing must not.
    const bool source_mask = submission.hud_options.mode == HudMode::automatic_protection &&
        (current_ui ? submission.current : submission.previous).optional_inputs.ui_mask;
    if (source_mask || (temporal_plan.enabled &&
                        (submission.previous.optional_inputs.ui_mask || submission.current.optional_inputs.ui_mask))) {
        const auto& pm = submission.previous.optional_inputs.ui_mask;
        const auto& cm = submission.current.optional_inputs.ui_mask;
        const Texture* sel = current_ui ? (cm ? &cm : &pm) : (pm ? &pm : &cm);
        const auto md = sel->descriptor();
        if (md.width != prev_desc.width || md.height != prev_desc.height || md.format != PixelFormat::r8_unorm) {
            return std::unexpected(make_error(ErrorCode::unsupported_format, "HUD masks must be matching single-channel R8 textures"));
        }
        temporal_hud_mask_res = as_metal_resource(*sel);
        if (!temporal_hud_mask_res || !temporal_hud_mask_res->belongs_to(device_)) {
            return std::unexpected(make_error(ErrorCode::incompatible_resource, "HUD mask is not owned by this Metal device"));
        }
        temporal_hud_mask_native = temporal_hud_mask_res->native_texture();
        if (temporal_hud_mask_native.usage != MTLTextureUsageUnknown &&
            (temporal_hud_mask_native.usage & MTLTextureUsageShaderRead) == 0) {
            return std::unexpected(make_error(ErrorCode::unsupported_format, "Metal HUD masks must allow shader reads"));
        }
        aux_resources.push_back(temporal_hud_mask_res);
    }

    auto& hud = stream->hud;
    bool has_mask_history{}, advance_mask_history{};
    std::uint32_t history_write_idx{};
    std::shared_ptr<MetalTextureResource> history_read_res, history_write_res;
    float mask_engage{1.0F}, mask_release{1.0F};
    const bool auto_hud_reset = submission.reset_history || async_reset || temporal_gpu_reset;
    if (submission.hud_options.mode == HudMode::automatic_protection) {
        if (!ordered_timing(submission)) {
            return std::unexpected(make_error(ErrorCode::invalid_argument, "automatic HUD protection requires ordered source timing in one clock domain"));
        }
        if (!same_color_metadata(submission.previous.color_metadata, submission.current.color_metadata)) {
            return std::unexpected(make_error(ErrorCode::unsupported_format, "automatic HUD protection requires matching source color metadata"));
        }
        const bool dim_changed = hud.width != prev_desc.width || hud.height != prev_desc.height;
        if (dim_changed || !hud.mask_history[0] || !hud.mask_history[1] || !hud.mask_history[2]) {
            decltype(hud.mask_history) masks;
            for (auto& slot : masks) {
                slot = make_private_resource(device_, MTLPixelFormatR8Unorm, PixelFormat::r8_unorm, ColorSpace::unknown, prev_desc.width, prev_desc.height, device_id_);
                if (!slot) return std::unexpected(make_error(ErrorCode::allocation_failure, "Metal could not allocate automatic HUD mask history"));
            }
            hud.mask_history = std::move(masks);
            hud.width = prev_desc.width;
            hud.height = prev_desc.height;
            hud.history_index = 0;
            hud.history_valid = false;
            hud.pair_has_prior_history = false;
        }
        if (!stream->dummy_cut_buffer) {
            stream->dummy_cut_buffer = [device_ newBufferWithLength:32 options:MTLResourceStorageModePrivate];
            if (!stream->dummy_cut_buffer) return std::unexpected(make_error(ErrorCode::allocation_failure, "Metal could not allocate HUD cut buffer"));
        }

        const auto p_seq = submission.previous.timing.sequence, c_seq = submission.current.timing.sequence;
        const auto p_ts = submission.previous.timing.timestamp_ns, c_ts = submission.current.timing.timestamp_ns;
        const auto dom = submission.current.timing.clock_domain;
        const bool prev_valid = hud.history_valid && stream->last_hud_mode == HudMode::automatic_protection && !dim_changed;
        const bool same_pair = prev_valid && dom == hud.pair_clock_domain && p_seq == hud.pair_prev_seq && c_seq == hud.pair_curr_seq &&
                               p_ts == hud.pair_prev_ts_ns && c_ts == hud.pair_curr_ts_ns &&
                               same_texture_descriptor(prev_desc, hud.pair_descriptor) &&
                               same_color_metadata(submission.previous.color_metadata, hud.pair_prev_color) &&
                               same_color_metadata(submission.current.color_metadata, hud.pair_curr_color);
        const bool follows_pair = prev_valid && dom == hud.pair_clock_domain && p_seq == hud.pair_curr_seq &&
                                  p_ts == hud.pair_curr_ts_ns && same_texture_descriptor(prev_desc, hud.pair_descriptor) &&
                                  same_color_metadata(submission.previous.color_metadata, hud.pair_curr_color) &&
                                  c_seq > hud.pair_curr_seq && c_ts > hud.pair_curr_ts_ns;
        const bool same_basis = prev_valid && dom == hud.pair_clock_domain && same_texture_descriptor(prev_desc, hud.pair_descriptor) &&
                                same_color_metadata(submission.previous.color_metadata, hud.pair_curr_color);
        const bool older = same_basis && !same_pair && (c_seq <= hud.pair_curr_seq || c_ts <= hud.pair_curr_ts_ns);

        if (same_pair && !auto_hud_reset) {
            has_mask_history = hud.pair_has_prior_history;
            history_write_idx = hud.history_index;
            history_read_res = hud.mask_history[1U - history_write_idx];
            mask_engage = hud.pair_engagement_alpha;
            mask_release = hud.pair_release_alpha;
        } else if (follows_pair && !auto_hud_reset) {
            has_mask_history = true;
            advance_mask_history = true;
            history_write_idx = 1U - hud.history_index;
            history_read_res = hud.mask_history[hud.history_index];
            const auto span = static_cast<std::uint64_t>(c_ts) - static_cast<std::uint64_t>(hud.pair_prev_ts_ns);
            const double cadence = static_cast<double>(span) * 0.5 / 33'333'333.0;
            mask_engage = static_cast<float>(1.0 - std::pow(0.36, cadence));
            mask_release = static_cast<float>(1.0 - std::pow(0.79, cadence));
        } else if (!older || auto_hud_reset) {
            advance_mask_history = true;
            history_write_idx = 1U - hud.history_index;
            history_read_res = hud.mask_history[hud.history_index];
        } else {
            history_write_idx = 2U;
            history_read_res = hud.mask_history[hud.history_index];
        }
        history_write_res = hud.mask_history[history_write_idx];
        aux_resources.push_back(history_read_res);
        aux_resources.push_back(history_write_res);
    }

    // Optional Tier 1 game motion vectors + depth + UI/camera metadata forwarding.
    std::optional<FfxOpticalFlowPipeline::GameMotionInputs> tier1_game_inputs;
    if (ffx_kernels_ && submission.current.optional_inputs.motion_vectors &&
        submission.current.optional_inputs.depth) {
        auto mv_res = as_metal_resource(submission.current.optional_inputs.motion_vectors);
        auto dp_res = as_metal_resource(submission.current.optional_inputs.depth);
        if (!mv_res || !dp_res || !mv_res->belongs_to(device_) || !dp_res->belongs_to(device_)) {
            return std::unexpected(make_error(ErrorCode::incompatible_resource,
                "game motion/depth textures are not owned by this Metal device"));
        }
        id<MTLTexture> mv_tex = mv_res->native_texture();
        id<MTLTexture> dp_tex = dp_res->native_texture();
        if (mv_tex.pixelFormat == MTLPixelFormatRG16Float && dp_tex.pixelFormat == MTLPixelFormatR32Float &&
            mv_tex.width == dp_tex.width && mv_tex.height == dp_tex.height) {
            FfxOpticalFlowPipeline::GameMotionInputs gm{};
            gm.motion_texture = mv_tex;
            gm.depth_texture = dp_tex;
            const auto& opt = submission.current.optional_inputs;
            float sx = (opt.motion_vector_units == FRAMEGEN_MOTION_VECTOR_UNITS_NORMALIZED_VIEWPORT)
                ? static_cast<float>(mv_tex.width) : 1.0f;
            float sy = (opt.motion_vector_units == FRAMEGEN_MOTION_VECTOR_UNITS_NORMALIZED_VIEWPORT)
                ? static_cast<float>(mv_tex.height) : 1.0f;
            if (opt.motion_vector_direction == FRAMEGEN_MOTION_VECTOR_DIRECTION_PREVIOUS_TO_CURRENT) {
                sx = -sx; sy = -sy;
            }
            gm.motion_vector_scale_x = sx;
            gm.motion_vector_scale_y = sy;
            gm.depth_reversed = (opt.depth_encoding == FRAMEGEN_DEPTH_ENCODING_REVERSE_DEVICE_Z);
            if (opt.jitter_xy) {
                gm.jitter_offset_x = (*opt.jitter_xy)[0];
                gm.jitter_offset_y = (*opt.jitter_xy)[1];
            }
            if (opt.camera_to_world && opt.projection) {
                gm.has_camera_matrices = true;
                gm.world_to_view_matrix = simd_inverse(to_simd_mat4(*opt.camera_to_world));
                gm.view_to_clip_matrix = to_simd_mat4(*opt.projection);
            }
            if (opt.ui_texture && submission.hud_options.mode != HudMode::explicit_ui_plane) {
                auto ui_res = as_metal_resource(opt.ui_texture);
                if (ui_res && ui_res->belongs_to(device_)) {
                    gm.ui_texture = ui_res->native_texture();
                    aux_resources.push_back(ui_res);
                }
            }
            aux_resources.push_back(mv_res);
            aux_resources.push_back(dp_res);
            tier1_game_inputs = gm;
        }
    }

    auto acquired_out = acquire_pooled_output_texture(
        device_, stream->output_pool, completion_event_, scene_format,
        prev_desc.width, prev_desc.height, prev_native, curr_native);
    id<MTLTexture> output_native = acquired_out.texture;
    if (!output_native) return std::unexpected(make_error(ErrorCode::allocation_failure, "Metal could not allocate the output texture"));

    const bool temporal_debug = submission.temporal_quality.debug_visualization != TemporalQualityDebugVisualization::disabled;
    const bool hud_debug = submission.hud_options.debug_visualization != HudDebugVisualization::disabled;
    const bool compose_hud = submission.hud_options.mode != HudMode::no_hud_knowledge && !temporal_debug;
    const bool use_fused_post = ffx_kernels_ != nullptr && ffx_options_.use_fused_postprocess &&
        !temporal_debug && !hud_debug && !temporal_plan.stale_submission &&
        submission.hud_options.mode != HudMode::explicit_ui_plane &&
        (compose_hud || temporal_plan.enabled);

    if ((compose_hud || temporal_plan.enabled) &&
        (!stream->pooled_rife_scene || !stream->pooled_temporal_scene ||
         stream->pooled_rife_scene.pixelFormat != scene_format ||
         stream->pooled_scene_width != prev_desc.width || stream->pooled_scene_height != prev_desc.height)) {
        id<MTLTexture> new_rife = make_private_texture(device_, scene_format, prev_desc.width, prev_desc.height, MTLTextureUsageRenderTarget);
        id<MTLTexture> new_temporal = make_private_texture(device_, scene_format, prev_desc.width, prev_desc.height, MTLTextureUsageRenderTarget);
        if (!new_rife || !new_temporal) {
            return std::unexpected(make_error(ErrorCode::allocation_failure, "Metal could not allocate pooled intermediate textures"));
        }
        stream->pooled_rife_scene = new_rife;
        stream->pooled_temporal_scene = new_temporal;
        stream->pooled_scene_width = prev_desc.width;
        stream->pooled_scene_height = prev_desc.height;
    }
    id<MTLTexture> rife_scene_native = (compose_hud || temporal_plan.enabled) ? stream->pooled_rife_scene : output_native;
    id<MTLTexture> temporal_scene_native = (temporal_plan.enabled && compose_hud && !use_fused_post) ? stream->pooled_temporal_scene
                                         : (temporal_plan.enabled ? output_native : rife_scene_native);

    auto output_res = std::make_shared<MetalTextureResource>(device_, output_native, prev_desc, device_id_);
    if (acquired_out.slot) {
        acquired_out.slot->in_use = output_res;
    }
    auto output_tex = Texture::from_resource(output_res);
    if (!output_tex) return std::unexpected(output_tex.error());

    // Validate GPU dependencies before acquiring submission lock or touching command queues.
    for (const auto& dep : submission.gpu_dependencies) {
        if (!dep || dep->backend_id() != kBackendId || dep->device_id() != device_id_) {
            return std::unexpected(make_error(ErrorCode::incompatible_resource, "GPU dependency belongs to another backend device"));
        }
        const auto* mdep = dynamic_cast<const MetalEventSyncPoint*>(dep.get());
        if (!mdep || !mdep->event() || mdep->value() == 0) {
            return std::unexpected(make_error(ErrorCode::invalid_argument, "GPU dependency is not a valid Metal event point"));
        }
    }

    // Prepare FFX stream state and options once (shared by Metal 3 and Metal 4 paths).
    bool reset_ffx = false;
    float dt_sec = 1.0F / 60.0F;
    bool ffx_timed = false;
    std::uint64_t ffx_prev_tag = 0;
    std::uint64_t ffx_curr_tag = 0;
    FfxOpticalFlowPipeline::Options ffx_opts{};
    if (ffx_kernels_ && !(temporal_plan.stale_submission && !temporal_debug)) {
        if (!stream->ffx_of_pipeline || async_reset) {
            auto ffx_create = FfxOpticalFlowPipeline::create_stream(ffx_kernels_);
            if (!ffx_create) {
                return std::unexpected(ffx_create.error());
            }
            stream->ffx_of_pipeline = std::move(*ffx_create);
            stream->ffx_last_timing = {};
        }
        const auto& last = stream->ffx_last_timing;
        const auto& start = submission.previous.timing;
        ffx_timed = ordered_timing(submission);
        reset_ffx = submission.reset_history || temporal_plan.force_reset || !ffx_timed ||
            last.clock_domain != start.clock_domain || last.sequence != start.sequence ||
            last.timestamp_ns != start.timestamp_ns ||
            !same_texture_descriptor(prev_desc, stream->ffx_last_descriptor) ||
            !same_color_metadata(submission.previous.color_metadata, stream->ffx_last_color);
        if (ffx_timed && !reset_ffx) {
            ffx_prev_tag = start.sequence;
            ffx_curr_tag = submission.current.timing.sequence;
        } else if (ffx_timed) {
            ffx_curr_tag = submission.current.timing.sequence;
        }
        if (submission.previous.timing.timestamp_ns != unknown_timestamp_ns &&
            submission.current.timing.timestamp_ns != unknown_timestamp_ns &&
            submission.current.timing.timestamp_ns > submission.previous.timing.timestamp_ns) {
            const double raw_dt = static_cast<double>(
                static_cast<std::uint64_t>(submission.current.timing.timestamp_ns) -
                static_cast<std::uint64_t>(submission.previous.timing.timestamp_ns)) * 1e-9;
            dt_sec = static_cast<float>(std::clamp(raw_dt, 1.0 / 240.0, 1.0 / 10.0));
        }
        ffx_opts.enable_scd = true;
        ffx_opts.use_zsad = ffx_options_.use_zsad;
        ffx_opts.content_rect = {ffx_options_.content_offset_x, ffx_options_.content_offset_y,
                                 ffx_options_.content_width, ffx_options_.content_height};
        // When fused postprocess runs, it handles HUD stability in the same pass!
        ffx_opts.enable_hud_stability = !use_fused_post && (!compose_hud ||
            (ffx_options_.stabilize_before_automatic_hud &&
             submission.hud_options.mode == HudMode::automatic_protection && !source_mask));
    }

    const auto make_fused_params = [&]() -> FusedPostprocessParamsGpu {
        const bool want_stab = !compose_hud ||
            (ffx_options_.stabilize_before_automatic_hud &&
             submission.hud_options.mode == HudMode::automatic_protection && !source_mask) ||
            (submission.hud_options.mode == HudMode::automatic_protection && !source_mask);
        const bool recover_motion = ffx_options_.recover_moving_midpoints &&
            stream->ffx_of_pipeline && !temporal_plan.stale_submission && !source_mask &&
            submission.interpolation == 0.5f && prev_native != curr_native;
        return FusedPostprocessParamsGpu{
            want_stab ? 1u : 0u,
            (compose_hud && submission.hud_options.mode == HudMode::automatic_protection) ? 1u : 0u,
            recover_motion ? 1u : 0u,
            has_mask_history ? 1u : 0u,
            source_mask ? 1u : 0u,
            current_ui ? 1u : 0u,
            auto_hud_reset ? 1u : 0u,
            (!tier1_game_inputs && stream->ffx_of_pipeline) ? 1u : 0u,
            (stream->ffx_of_pipeline && (tier1_game_inputs || stream->ffx_of_pipeline->coarse_motion_texture())) ? 1u : 0u,
            tier1_game_inputs ? 1u : 0u,
            mask_engage, mask_release,
            ffx_opts.hud_thin_delta_max, ffx_opts.hud_thin_edge_min,
            ffx_opts.hud_contrast_floor, ffx_opts.hud_ratio_low,
            ffx_opts.hud_ratio_high, ffx_opts.hud_abs_delta_max};
    };

    auto commit_stream_cpu_state = [&] {
        if (ffx_kernels_ && !(temporal_plan.stale_submission && !temporal_debug)) {
            stream->ffx_last_timing = ffx_timed ? submission.current.timing : FrameTiming{};
            stream->ffx_last_descriptor = curr_desc;
            stream->ffx_last_color = submission.current.color_metadata;
        }
        if (async_reset && !temporal_plan.stale_submission) {
            stream->temporal_handled_reset_epoch = seen_reset_epoch;
        }
        if (temporal_plan.enabled) stream->temporal_history_initialized = true;
        stream->temporal_controller.commit(submission, prev_desc, temporal_plan);
        if (temporal_plan.enabled && temporal_plan.advance_history) stream->temporal_history_index = temporal_write_idx;
        stream->last_hud_mode = compose_hud ? submission.hud_options.mode : HudMode::no_hud_knowledge;
        if (compose_hud && submission.hud_options.mode == HudMode::automatic_protection) {
            if (advance_mask_history) {
                hud.history_index = history_write_idx;
                hud.history_valid = !source_mask;
                hud.pair_has_prior_history = has_mask_history;
                hud.pair_clock_domain = submission.current.timing.clock_domain;
                hud.pair_prev_seq = submission.previous.timing.sequence;
                hud.pair_curr_seq = submission.current.timing.sequence;
                hud.pair_prev_ts_ns = submission.previous.timing.timestamp_ns;
                hud.pair_curr_ts_ns = submission.current.timing.timestamp_ns;
                hud.pair_descriptor = prev_desc;
                hud.pair_prev_color = submission.previous.color_metadata;
                hud.pair_curr_color = submission.current.color_metadata;
                hud.pair_engagement_alpha = mask_engage;
                hud.pair_release_alpha = mask_release;
            }
        } else {
            hud.history_valid = false;
            hud.pair_has_prior_history = false;
        }
    };

    // ---- Native Metal 4 Fast Path (macOS 26.0+) ----
    if (@available(macOS 26.0, *)) {
        const bool can_use_mtl4 = mtl4_queue_ != nil && ffx_kernels_ != nullptr &&
            ffx_options_.use_metal4 && ffx_options_.encode_output == nil &&
            !temporal_debug && !hud_debug && !temporal_plan.stale_submission &&
            submission.hud_options.mode != HudMode::explicit_ui_plane &&
            (!compose_hud && !temporal_plan.enabled ? true : use_fused_post) &&
            stream->ffx_of_pipeline && stream->ffx_of_pipeline->supports_metal4_fx();
        if (can_use_mtl4) {
            if (!stream->dummy_r8_texture) {
                stream->dummy_r8_texture = make_private_texture(device_, MTLPixelFormatR8Unorm, 1, 1);
            }
            if (!stream->dummy_cut_buffer) {
                stream->dummy_cut_buffer = [device_ newBufferWithLength:32 options:MTLResourceStorageModePrivate];
            }
            if (!stream->mtl4_post_args) {
                MTL4ArgumentTableDescriptor* atd = [[MTL4ArgumentTableDescriptor alloc] init];
                atd.maxBufferBindCount = 4;
                atd.maxTextureBindCount = 8;
                stream->mtl4_post_args = [device_ newArgumentTableWithDescriptor:atd error:nil];
            }
            if (!stream->mtl4_post_const) {
                stream->mtl4_post_const = [device_ newBufferWithLength:kMtl4AllocatorSlots * 256u
                                                               options:MTLResourceStorageModeShared];
            }
            if (stream->dummy_r8_texture && stream->dummy_cut_buffer &&
                stream->mtl4_post_args && stream->mtl4_post_const) {
                std::unique_lock submission_lock(submission_mutex_);
                if (next_event_value_ == std::numeric_limits<std::uint64_t>::max()) {
                    return std::unexpected(make_error(ErrorCode::backend_failure, "Metal completion event sequence was exhausted"));
                }
                // Find a free command allocator slot whose prior GPU submit has completed.
                Mtl4Slot* slot4 = nullptr;
                std::size_t slot4_idx = 0;
                const std::uint64_t signaled = completion_event_.signaledValue;
                for (std::size_t i = 0; i < kMtl4AllocatorSlots; ++i) {
                    const std::size_t idx = (mtl4_slot_cursor_ + i) % kMtl4AllocatorSlots;
                    auto& cand = mtl4_slots_[idx];
                    if (signaled >= cand.signaled_value) {
                        slot4 = &cand;
                        slot4_idx = idx;
                        mtl4_slot_cursor_ = (idx + 1u) % kMtl4AllocatorSlots;
                        break;
                    }
                }
                if (slot4) {
                    [slot4->allocator reset];
                    id<MTL4CommandBuffer> cb4 = slot4->command_buffer;
                    [cb4 beginCommandBufferWithAllocator:slot4->allocator];

                    // Ensure external input/output resources are resident for this Metal 4 CB.
                    MTLResidencySetDescriptor* iorsd = [[MTLResidencySetDescriptor alloc] init];
                    iorsd.initialCapacity = 16;
                    id<MTLResidencySet> io_rs = [device_ newResidencySetWithDescriptor:iorsd error:nil];
                    if (io_rs) {
                        auto add_a = [&](id<MTLAllocation> a) { if (a) [io_rs addAllocation:a]; };
                        add_a(prev_native); add_a(curr_native); add_a(output_native);
                        add_a(rife_scene_native); add_a(stream->dummy_r8_texture);
                        add_a(stream->dummy_cut_buffer); add_a(stream->mtl4_post_const);
                        if (history_read_res) add_a(history_read_res->native_texture());
                        if (history_write_res) add_a(history_write_res->native_texture());
                        if (temporal_hud_mask_native) add_a(temporal_hud_mask_native);
                        if (tier1_game_inputs) {
                            add_a(tier1_game_inputs->motion_texture);
                            add_a(tier1_game_inputs->depth_texture);
                            add_a(tier1_game_inputs->ui_texture);
                        }
                        [io_rs commit];
                        [cb4 useResidencySet:io_rs];
                    }
                    if (stream->output_pool.residency_set) {
                        [cb4 useResidencySet:stream->output_pool.residency_set];
                    }

                    Result<void> m4_res = tier1_game_inputs
                        ? stream->ffx_of_pipeline->encode_interpolate_with_game_motion_mtl4(
                              cb4, prev_native, curr_native, *tier1_game_inputs,
                              rife_scene_native, dt_sec, reset_ffx, ffx_opts)
                        : stream->ffx_of_pipeline->encode_interpolate_mtl4(
                              cb4, prev_native, curr_native, rife_scene_native,
                              dt_sec, reset_ffx, ffx_opts, ffx_prev_tag, ffx_curr_tag);
                    if (!m4_res) {
                        [cb4 endCommandBuffer];
                        stream->ffx_of_pipeline.reset();
                        return std::unexpected(m4_res.error());
                    }

                    if (use_fused_post) {
                        const FusedPostprocessParamsGpu fp = make_fused_params();
                        const std::size_t const_off = slot4_idx * 256u;
                        std::memcpy(static_cast<std::uint8_t*>(stream->mtl4_post_const.contents) + const_off,
                                    &fp, sizeof(fp));
                        id<MTLTexture> mv_for_post = tier1_game_inputs
                            ? tier1_game_inputs->motion_texture
                            : stream->ffx_of_pipeline->coarse_motion_texture();
                        id<MTLTexture> h_read = history_read_res ? history_read_res->native_texture() : stream->dummy_r8_texture;
                        id<MTLTexture> h_write = history_write_res ? history_write_res->native_texture() : stream->dummy_r8_texture;
                        id<MTLTexture> s_mask = temporal_hud_mask_native ? temporal_hud_mask_native : stream->dummy_r8_texture;
                        id<MTLBuffer> scd_buf = stream->ffx_of_pipeline->scd_output_buffer()
                            ? stream->ffx_of_pipeline->scd_output_buffer() : stream->dummy_cut_buffer;

                        id<MTL4ComputeCommandEncoder> enc4 = [cb4 computeCommandEncoder];
                        if (!enc4) {
                            [cb4 endCommandBuffer];
                            return std::unexpected(make_error(ErrorCode::backend_failure, "Failed to create Metal 4 postprocess encoder"));
                        }
                        [enc4 barrierAfterQueueStages:(MTLStageDispatch | MTLStageBlit | MTLStageFragment)
                                         beforeStages:MTLStageDispatch
                                    visibilityOptions:MTL4VisibilityOptionDevice];
                        [enc4 setComputePipelineState:fused_postprocess_pipeline_];
                        [stream->mtl4_post_args setTexture:prev_native.gpuResourceID atIndex:0];
                        [stream->mtl4_post_args setTexture:curr_native.gpuResourceID atIndex:1];
                        [stream->mtl4_post_args setTexture:rife_scene_native.gpuResourceID atIndex:2];
                        [stream->mtl4_post_args setTexture:h_read.gpuResourceID atIndex:3];
                        [stream->mtl4_post_args setTexture:(mv_for_post ? mv_for_post.gpuResourceID : stream->dummy_r8_texture.gpuResourceID) atIndex:4];
                        [stream->mtl4_post_args setTexture:s_mask.gpuResourceID atIndex:5];
                        [stream->mtl4_post_args setTexture:output_native.gpuResourceID atIndex:6];
                        [stream->mtl4_post_args setTexture:h_write.gpuResourceID atIndex:7];
                        [stream->mtl4_post_args setAddress:(stream->mtl4_post_const.gpuAddress + const_off) atIndex:0];
                        [stream->mtl4_post_args setAddress:scd_buf.gpuAddress atIndex:1];
                        [enc4 setArgumentTable:stream->mtl4_post_args];
                        [enc4 dispatchThreadgroups:MTLSizeMake((output_native.width + 15u) / 16u,
                                                               (output_native.height + 15u) / 16u, 1u)
                             threadsPerThreadgroup:MTLSizeMake(16u, 16u, 1u)];
                        [enc4 endEncoding];
                    }
                    [cb4 endCommandBuffer];

                    for (const auto& dep : submission.gpu_dependencies) {
                        const auto* mdep = dynamic_cast<const MetalEventSyncPoint*>(dep.get());
                        [mtl4_queue_ waitForEvent:mdep->event() value:mdep->value()];
                    }
                    const std::uint64_t event_value = next_event_value_++;
                    slot4->signaled_value = event_value;
                    if (acquired_out.slot) acquired_out.slot->signaled_value = event_value;

                    auto cstate = std::make_shared<Metal4CompletionState>();
                    const std::weak_ptr<MetalBackendStreamState> weak_stream = stream;
                    id<MTLResidencySet> keep_rs = io_rs;
                    id<MTLResidencySet> keep_pool_rs = stream->output_pool.residency_set;
                    id<MTLResidencySet> keep_ffx_rs = stream->ffx_of_pipeline->residency_set();
                    id<MTLTexture> keep_scene = rife_scene_native;
                    MTL4CommitOptions* commit_opts = [[MTL4CommitOptions alloc] init];
                    [commit_opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
                        (void)keep_rs;
                        (void)keep_pool_rs;
                        (void)keep_ffx_rs;
                        (void)keep_scene;
                        const bool failed = (fb.error != nil);
                        if (failed) {
                            if (auto s = weak_stream.lock()) s->temporal_async_reset_epoch.fetch_add(1, std::memory_order_release);
                        }
                        {
                            std::scoped_lock lk(cstate->mutex);
                            cstate->gpu_start_s = fb.GPUStartTime;
                            cstate->gpu_end_s = fb.GPUEndTime;
                            if (failed) cstate->error_msg = error_message(fb.error, "Metal 4 command buffer failed");
                            cstate->status.store(failed ? 2u : 1u, std::memory_order_release);
                        }
                        cstate->cv.notify_all();
                    }];
                    [mtl4_queue_ commit:&cb4 count:1 options:commit_opts];
                    [mtl4_queue_ signalEvent:completion_event_ value:event_value];
                    submission_lock.unlock();

                    ++stream->mtl4_submissions;
                    commit_stream_cpu_state();
                    history_lock.unlock();

                    auto completion = std::make_shared<Metal4Completion>(
                        std::move(cstate), completion_event_, event_value, device_id_,
                        previous.resource(), current.resource(), output_tex->resource(),
                        std::move(aux_resources), submission.gpu_dependencies);
                    return GeneratedFrame{std::move(*output_tex), std::move(completion)};
                }
            }
        }
    }

    // ---- Metal 3 Path (RIFE, Debug Views, Explicit UI, Custom encode_output, or fallback) ----
    std::unique_lock submission_lock(submission_mutex_);
    if (next_event_value_ == std::numeric_limits<std::uint64_t>::max()) {
        return std::unexpected(make_error(ErrorCode::backend_failure, "Metal completion event sequence was exhausted"));
    }
    id<MTLCommandBuffer> cb = [queue_ commandBuffer];
    if (!cb) return std::unexpected(make_error(ErrorCode::backend_failure, "Metal could not allocate a command buffer"));

    for (const auto& dep : submission.gpu_dependencies) {
        const auto* mdep = dynamic_cast<const MetalEventSyncPoint*>(dep.get());
        [cb encodeWaitForEvent:mdep->event() value:mdep->value()];
    }

    id<MTLCommandBuffer> first_cb = cb;
    std::shared_ptr<MetalRifeInvocation> retained_rife;
    auto commit_failed = [&] {
        stream->temporal_async_reset_epoch.fetch_add(1, std::memory_order_release);
        const auto keep = retained_rife;
        [cb addCompletedHandler:^(id<MTLCommandBuffer>) { (void)keep; }];
        [cb commit];
        submission_lock.unlock();
    };
    if (temporal_plan.stale_submission && !temporal_debug) {
        rife_scene_native = select_temporal_current_source(submission) ? curr_native : prev_native;
    } else if (!ffx_kernels_) {
        std::string rife_error;
        MPSCommandBuffer* graph_cb = rife_model_->encode(cb, prev_native, curr_native, rife_scene_native,
            submission.interpolation, rife_mode_, !*prev_srgb, !*prev_srgb, retained_rife, rife_error);
        if (!graph_cb || !retained_rife) {
            return std::unexpected(make_error(ErrorCode::backend_failure, "RIFE inference could not be encoded: " + rife_error));
        }
        cb = graph_cb.rootCommandBuffer;
        if (!rife_error.empty()) {
            commit_failed();
            return std::unexpected(make_error(ErrorCode::backend_failure, "RIFE inference could not be encoded: " + rife_error));
        }
    } else {
        Result<void> ffx_res = tier1_game_inputs
            ? stream->ffx_of_pipeline->encode_interpolate_with_game_motion(
                  cb, prev_native, curr_native, *tier1_game_inputs,
                  rife_scene_native, dt_sec, reset_ffx, ffx_opts)
            : stream->ffx_of_pipeline->encode_interpolate(
                  cb, prev_native, curr_native, rife_scene_native,
                  dt_sec, reset_ffx, ffx_opts, ffx_prev_tag, ffx_curr_tag);
        if (!ffx_res) {
            stream->ffx_of_pipeline.reset();
            return std::unexpected(ffx_res.error());
        }
    }

    if (use_fused_post) {
        if (!stream->dummy_r8_texture) {
            stream->dummy_r8_texture = make_private_texture(device_, MTLPixelFormatR8Unorm, 1, 1);
        }
        if (!stream->dummy_cut_buffer) {
            stream->dummy_cut_buffer = [device_ newBufferWithLength:32 options:MTLResourceStorageModePrivate];
        }
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        if (!enc) { commit_failed(); return std::unexpected(make_error(ErrorCode::backend_failure, "Metal could not create fused postprocess encoder")); }
        const FusedPostprocessParamsGpu fp = make_fused_params();
        id<MTLTexture> mv_for_post = tier1_game_inputs
            ? tier1_game_inputs->motion_texture
            : stream->ffx_of_pipeline->coarse_motion_texture();
        id<MTLTexture> h_read = history_read_res ? history_read_res->native_texture() : stream->dummy_r8_texture;
        id<MTLTexture> h_write = history_write_res ? history_write_res->native_texture() : stream->dummy_r8_texture;
        id<MTLTexture> s_mask = temporal_hud_mask_native ? temporal_hud_mask_native : stream->dummy_r8_texture;
        id<MTLBuffer> scd_buf = stream->ffx_of_pipeline->scd_output_buffer()
            ? stream->ffx_of_pipeline->scd_output_buffer() : stream->dummy_cut_buffer;

        [enc setComputePipelineState:fused_postprocess_pipeline_];
        [enc setTexture:prev_native atIndex:0];
        [enc setTexture:curr_native atIndex:1];
        [enc setTexture:rife_scene_native atIndex:2];
        [enc setTexture:h_read atIndex:3];
        [enc setTexture:(mv_for_post ? mv_for_post : stream->dummy_r8_texture) atIndex:4];
        [enc setTexture:s_mask atIndex:5];
        [enc setTexture:output_native atIndex:6];
        [enc setTexture:h_write atIndex:7];
        [enc setBytes:&fp length:sizeof(fp) atIndex:0];
        [enc setBuffer:scd_buf offset:0 atIndex:1];
        [enc dispatchThreadgroups:MTLSizeMake((output_native.width + 15u) / 16u,
                                              (output_native.height + 15u) / 16u, 1u)
            threadsPerThreadgroup:MTLSizeMake(16u, 16u, 1u)];
        [enc endEncoding];
    } else {
        if (temporal_plan.enabled && temporal_needs_init) {
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            if (!blit) { commit_failed(); return std::unexpected(make_error(ErrorCode::backend_failure, "Metal could not initialize temporal history state")); }
            [blit fillBuffer:stream->temporal_history_valid_buffer range:NSMakeRange(0, sizeof(std::uint32_t)) value:0];
            [blit endEncoding];
        }

        if (temporal_plan.enabled || compose_hud) {
            id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
            if (!enc) { commit_failed(); return std::unexpected(make_error(ErrorCode::backend_failure, "Metal could not create postprocess compute encoder")); }

            if (temporal_plan.enabled) {
                const std::uint32_t gx = stream->temporal_cut_group_count_x, gy = stream->temporal_cut_group_count_y;
                const TemporalCutTileParameters tp{gx, prev_desc.width, prev_desc.height, submission.interpolation};
                [enc setComputePipelineState:temporal_cut_tiles_pipeline_];
                [enc setTexture:prev_native atIndex:0];
                [enc setTexture:curr_native atIndex:1];
                [enc setTexture:rife_scene_native atIndex:2];
                [enc setBuffer:stream->temporal_cut_tile_buffer offset:0 atIndex:0];
                [enc setBytes:&tp length:sizeof(tp) atIndex:1];
                [enc dispatchThreadgroups:MTLSizeMake(gx, gy, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

                const TemporalCutReduceParameters rp{gx * gy, temporal_gpu_reset ? 1U : 0U};
                [enc setComputePipelineState:temporal_cut_reduce_pipeline_];
                [enc setBuffer:stream->temporal_cut_tile_buffer offset:0 atIndex:0];
                [enc setBuffer:stream->temporal_cut_summary_buffer offset:0 atIndex:1];
                [enc setBytes:&rp length:sizeof(rp) atIndex:2];
                [enc dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];

                const bool recover_motion = ffx_options_.recover_moving_midpoints &&
                    stream->ffx_of_pipeline && !temporal_plan.stale_submission && !source_mask &&
                    submission.interpolation == 0.5f && prev_native != curr_native &&
                    submission.temporal_quality.policy == TemporalQualityPolicy::continuous_source_blend;
                const TemporalQualityParameters qp{
                    submission.interpolation, temporal_plan.history_time_scale,
                    static_cast<std::uint32_t>(submission.temporal_quality.policy),
                    static_cast<std::uint32_t>(submission.temporal_quality.debug_visualization),
                    temporal_gpu_reset ? 1U : 0U, temporal_plan.force_real_fallback ? 1U : 0U,
                    temporal_plan.advance_history ? 1U : 0U, temporal_plan.reuse_cached_output ? 1U : 0U,
                    select_temporal_current_source(submission) ? 1U : 0U, *prev_srgb ? 1U : 0U,
                    temporal_hud_mask_native ? 1U : 0U, recover_motion ? 1U : 0U};
                [enc setTexture:prev_native atIndex:0];
                [enc setTexture:curr_native atIndex:1];
                [enc setTexture:rife_scene_native atIndex:2];
                [enc setTexture:stream->temporal_history[stream->temporal_history_index]->native_texture() atIndex:3];
                [enc setTexture:temporal_scene_native atIndex:4];
                [enc setTexture:stream->temporal_history[temporal_write_idx]->native_texture() atIndex:5];
                [enc setTexture:temporal_hud_mask_native atIndex:6];
                [enc setTexture:recover_motion ? stream->ffx_of_pipeline->fullres_motion_texture() : nil atIndex:7];
                [enc setBuffer:stream->temporal_cut_summary_buffer offset:0 atIndex:0];
                [enc setBuffer:stream->temporal_history_valid_buffer offset:0 atIndex:1];
                [enc setBytes:&qp length:sizeof(qp) atIndex:2];
                dispatch_2d(enc, temporal_quality_pipeline_, output_native.width, output_native.height);

                [enc setComputePipelineState:temporal_history_commit_pipeline_];
                [enc dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                aux_resources.push_back(stream->temporal_history[stream->temporal_history_index]);
                aux_resources.push_back(stream->temporal_history[temporal_write_idx]);
            }

            if (compose_hud && submission.hud_options.mode == HudMode::explicit_ui_plane) {
                const ExplicitUiParameters ep{
                    submission.interpolation, current_ui ? 1U : 0U,
                    static_cast<std::uint32_t>(selected_ui_res->descriptor().alpha_mode), *prev_srgb ? 1U : 0U,
                    *transfer_is_srgb(selected_ui_res->descriptor(),
                        current_ui ? submission.current.optional_inputs.ui_color_metadata
                                   : submission.previous.optional_inputs.ui_color_metadata) ? 1U : 0U,
                    static_cast<std::uint32_t>(submission.hud_options.debug_visualization)};
                [enc setTexture:prev_native atIndex:0];
                [enc setTexture:curr_native atIndex:1];
                [enc setTexture:prev_ui_native atIndex:2];
                [enc setTexture:curr_ui_native atIndex:3];
                [enc setTexture:temporal_scene_native atIndex:4];
                [enc setTexture:output_native atIndex:5];
                [enc setBytes:&ep length:sizeof(ep) atIndex:0];
                dispatch_2d(enc, explicit_ui_pipeline_, output_native.width, output_native.height);
            } else if (compose_hud && submission.hud_options.mode == HudMode::automatic_protection) {
                const AutomaticHudParameters ap{
                    submission.interpolation, mask_engage, mask_release, current_ui ? 1U : 0U,
                    has_mask_history ? 1U : 0U, static_cast<std::uint32_t>(submission.hud_options.debug_visualization),
                    auto_hud_reset ? 1U : 0U, temporal_plan.enabled ? 1U : 0U,
                    source_mask ? 1U : 0U, stream->ffx_of_pipeline ? 1U : 0U,
                    ffx_options_.recover_moving_midpoints ? 1U : 0U};
                [enc setTexture:prev_native atIndex:0];
                [enc setTexture:curr_native atIndex:1];
                [enc setTexture:history_read_res->native_texture() atIndex:2];
                [enc setTexture:temporal_scene_native atIndex:3];
                [enc setTexture:output_native atIndex:4];
                [enc setTexture:history_write_res->native_texture() atIndex:5];
                [enc setBuffer:(temporal_plan.enabled ? stream->temporal_cut_summary_buffer : stream->dummy_cut_buffer) offset:0 atIndex:1];
                [enc setTexture:temporal_hud_mask_native atIndex:6];
                [enc setBuffer:(stream->ffx_of_pipeline ? stream->ffx_of_pipeline->scd_output_buffer() : stream->dummy_cut_buffer)
                        offset:0 atIndex:2];
                [enc setBytes:&ap length:sizeof(ap) atIndex:0];
                dispatch_2d(enc, automatic_hud_pipeline_, output_native.width, output_native.height);
            }
            [enc endEncoding];
        }
    }

    if (ffx_options_.encode_output && !temporal_plan.stale_submission) {
        ffx_options_.encode_output(cb, output_native);
    }
    const std::uint64_t event_value = next_event_value_++;
    if (acquired_out.slot) acquired_out.slot->signaled_value = event_value;
    [cb encodeSignalEvent:completion_event_ value:event_value];
    const auto keep_rife = retained_rife;
    const std::weak_ptr<MetalBackendStreamState> weak_stream = stream;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done_cb) {
        if (first_cb.status == MTLCommandBufferStatusError || done_cb.status == MTLCommandBufferStatusError) {
            if (auto s = weak_stream.lock()) s->temporal_async_reset_epoch.fetch_add(1, std::memory_order_release);
        }
        (void)keep_rife;
    }];
    [cb commit];
    submission_lock.unlock();

    commit_stream_cpu_state();
    history_lock.unlock();

    auto completion = std::make_shared<MetalCompletion>(first_cb, cb, completion_event_, event_value, device_id_,
        previous.resource(), current.resource(), output_tex->resource(), std::move(aux_resources), submission.gpu_dependencies);
    return GeneratedFrame{std::move(*output_tex), std::move(completion)};
}

} // namespace detail

struct Device::State {
    __strong id<MTLDevice> native_device;
    std::uint64_t device_id{};
    std::shared_ptr<FrameGenerationBackend> backend;
};

Result<Device> Device::create(id<MTLDevice> native_device) {
    return create_impl(native_device, nullptr);
}

Result<Device> Device::create_ffx(id<MTLDevice> native_device, FfxOptions options) {
    return create_impl(native_device, &options);
}

Result<Device> Device::create_impl(id<MTLDevice> native_device, const FfxOptions* options) {
    if (!native_device) return std::unexpected(make_error(ErrorCode::invalid_argument, "Metal device must not be nil"));
    std::string model_error;
    auto engine_kind = options ? std::optional{detail::MetalEngineKind::ffx_metalfx} : internal_engine_kind(model_error);
    if (!engine_kind) return std::unexpected(make_error(ErrorCode::invalid_argument, model_error));
    auto model_mode = options ? std::optional{detail::RifeMode::quality} : internal_model_mode(model_error);
    if (!model_mode) return std::unexpected(make_error(ErrorCode::invalid_argument, model_error));

    id<MTLCommandQueue> queue = [native_device newCommandQueue];
    if (!queue) return std::unexpected(make_error(ErrorCode::allocation_failure, "Metal could not create a command queue"));

    auto compile_lib = [&](const char* src, const char* err_prefix) -> Result<id<MTLLibrary>> {
        NSError* err = nil;
        id<MTLLibrary> lib = [native_device newLibraryWithSource:[NSString stringWithUTF8String:src] options:nil error:&err];
        if (!lib) return std::unexpected(make_error(ErrorCode::backend_failure, std::string(err_prefix) + error_message(err, "Metal shader compilation failed")));
        return lib;
    };

    std::shared_ptr<detail::MetalRifeModel> model;
    std::shared_ptr<const detail::FfxKernels> kernels;
    if (*engine_kind == detail::MetalEngineKind::rife) {
        const auto model_path = detail::rife_model_weights_path();
        std::error_code ec;
        if (!std::filesystem::is_regular_file(model_path, ec) || ec) {
            return std::unexpected(make_error(ErrorCode::backend_failure,
                "RIFE weights are unavailable at " + model_path.string() +
                ". Convert the external checkpoint with tools/rife/convert_checkpoint.py or set FRAMEGEN_MODEL_WEIGHTS to a converted .fgweights file."));
        }
        auto rife_lib = compile_lib(detail::kRifeMetalShaderSource, "RIFE Metal kernels failed to compile: ");
        if (!rife_lib) return std::unexpected(rife_lib.error());
        model = detail::MetalRifeModel::load(native_device, *rife_lib, model_path, model_error);
        if (!model) {
            return std::unexpected(make_error(ErrorCode::backend_failure,
                "RIFE model could not be loaded: " + model_error +
                ". Convert the external checkpoint with tools/rife/convert_checkpoint.py or set FRAMEGEN_MODEL_WEIGHTS to a converted .fgweights file."));
        }
    } else {
        if (@available(macOS 26.0, *)) {
            if ([MTLFXFrameInterpolatorDescriptor supportsDevice:native_device]) {
                auto compiled = detail::FfxOpticalFlowPipeline::compile(native_device);
                if (!compiled) return std::unexpected(compiled.error());
                kernels = std::move(*compiled);
            }
        }
        if (!kernels) return std::unexpected(make_error(ErrorCode::backend_failure,
            "FFX_METALFX requires MTLFXFrameInterpolator support (macOS 26.0+)"));
    }

    auto post_lib = compile_lib(detail::kPostprocessMetalShaderSource, "Metal postprocess shaders failed to compile: ");
    if (!post_lib) return std::unexpected(post_lib.error());

    auto fused_lib = compile_lib(detail::kFusedPostprocessMetalShaderSource, "Metal fused postprocess shader failed to compile: ");
    if (!fused_lib) return std::unexpected(fused_lib.error());

    constexpr std::array<const char*, 6> kKernelNames{
        "framegen_explicit_ui", "framegen_automatic_hud", "framegen_temporal_cut_tiles",
        "framegen_temporal_cut_reduce", "framegen_temporal_quality", "framegen_temporal_history_commit"};
    std::array<__strong id<MTLComputePipelineState>, 6> psos;
    for (std::size_t i = 0; i < 6; ++i) {
        NSError* err = nil;
        id<MTLFunction> fn = [*post_lib newFunctionWithName:[NSString stringWithUTF8String:kKernelNames[i]]];
        if (!fn) return std::unexpected(make_error(ErrorCode::backend_failure, std::string("Metal function not found: ") + kKernelNames[i]));
        psos[i] = [native_device newComputePipelineStateWithFunction:fn error:&err];
        if (!psos[i]) return std::unexpected(make_error(ErrorCode::backend_failure, error_message(err, "Metal pipeline creation failed")));
    }
    id<MTLComputePipelineState> fused_pso = nil;
    {
        NSError* err = nil;
        id<MTLFunction> fn = [*fused_lib newFunctionWithName:@"fg_fused_postprocess"];
        if (!fn) return std::unexpected(make_error(ErrorCode::backend_failure, "Metal function not found: fg_fused_postprocess"));
        fused_pso = [native_device newComputePipelineStateWithFunction:fn error:&err];
        if (!fused_pso) return std::unexpected(make_error(ErrorCode::backend_failure, error_message(err, "Fused postprocess pipeline creation failed")));
    }

    id<MTLSharedEvent> event = [native_device newSharedEvent];
    if (!event) return std::unexpected(make_error(ErrorCode::allocation_failure, "Metal could not create a shared completion event"));
    const auto dev_id = allocate_device_id();
    if (!dev_id) return std::unexpected(make_error(ErrorCode::backend_failure, "Metal device identifier sequence was exhausted"));

    auto state = std::make_shared<State>();
    state->native_device = native_device;
    state->device_id = *dev_id;
    state->backend = std::make_shared<detail::MetalBackend>(
        native_device, queue, psos[0], psos[1], psos[2], psos[3], psos[4], psos[5], fused_pso,
        event, std::move(model), *model_mode, std::move(kernels), *dev_id, options ? *options : FfxOptions{});
    return Device(std::move(state));
}

std::uint64_t Device::device_id() const noexcept { return state_ ? state_->device_id : 0; }

Result<Texture> Device::create_texture(const TextureDescriptor& d) const {
    if (!state_) return std::unexpected(make_error(ErrorCode::invalid_argument, "Metal device adapter is not initialized"));
    if (d.width == 0 || d.height == 0) return std::unexpected(make_error(ErrorCode::invalid_argument, "Metal texture dimensions must be non-zero"));
    const auto fmt = to_metal_format(d.format);
    if (!fmt || d.format != PixelFormat::rgba8_unorm) {
        return std::unexpected(make_error(ErrorCode::unsupported_format, "Metal texture allocation currently supports rgba8_unorm"));
    }
    id<MTLTexture> tex = make_private_texture(state_->native_device, *fmt, d.width, d.height);
    if (!tex) return std::unexpected(make_error(ErrorCode::allocation_failure, "Metal could not allocate the requested texture"));
    return Texture::from_resource(std::make_shared<detail::MetalTextureResource>(state_->native_device, tex, d, state_->device_id));
}

Result<Texture> Device::wrap_texture(id<MTLTexture> native_texture, ColorSpace cs, AlphaMode alpha, const void* resource_identity) const {
    if (!state_) return std::unexpected(make_error(ErrorCode::invalid_argument, "Metal device adapter is not initialized"));
    if (!native_texture || native_texture.device != state_->native_device) {
        return std::unexpected(make_error(ErrorCode::incompatible_resource, "native Metal texture must belong to this device"));
    }
    if (native_texture.textureType != MTLTextureType2D || native_texture.sampleCount != 1 ||
        native_texture.width > std::numeric_limits<std::uint32_t>::max() ||
        native_texture.height > std::numeric_limits<std::uint32_t>::max()) {
        return std::unexpected(make_error(ErrorCode::unsupported_format, "only single-sample 2D Metal textures are supported"));
    }
    const auto fmt = from_metal_format(native_texture.pixelFormat);
    if (!fmt) return std::unexpected(make_error(ErrorCode::unsupported_format, "Metal texture format is not represented by framegen"));
    TextureDescriptor desc{static_cast<std::uint32_t>(native_texture.width), static_cast<std::uint32_t>(native_texture.height), *fmt, cs, alpha};
    return Texture::from_resource(std::make_shared<detail::MetalTextureResource>(
        state_->native_device, native_texture, desc, state_->device_id, resource_identity));
}

Result<std::shared_ptr<const GpuSyncPoint>> Device::make_event_dependency(const EventPoint& point) const {
    if (!state_) return std::unexpected(make_error(ErrorCode::invalid_argument, "Metal device adapter is not initialized"));
    const id<MTLDevice> ev_dev = point.event.device;
    if (!point.event || point.value == 0 || (ev_dev && ev_dev != state_->native_device)) {
        return std::unexpected(make_error(ErrorCode::incompatible_resource, "Metal event must be non-nil and usable on this device"));
    }
    return std::shared_ptr<const GpuSyncPoint>(std::make_shared<MetalEventDependency>(point.event, point.value, state_->device_id));
}

id<MTLTexture> Device::native_texture(const Texture& texture) const noexcept {
    if (!state_ || !texture || texture.backend_id() != kBackendId || texture.device_id() != state_->device_id) return nil;
    const auto res = as_metal_resource(texture);
    return (res && res->belongs_to(state_->native_device)) ? res->native_texture() : nil;
}

Result<EventPoint> Device::event_point(const GpuSyncPoint& point) const {
    if (!state_) return std::unexpected(make_error(ErrorCode::invalid_argument, "Metal device adapter is not initialized"));
    if (point.backend_id() != kBackendId || point.device_id() != state_->device_id) {
        return std::unexpected(make_error(ErrorCode::incompatible_resource, "GPU synchronization point belongs to another device"));
    }
    const auto* mp = dynamic_cast<const MetalEventSyncPoint*>(&point);
    if (!mp || !mp->event() || mp->value() == 0) {
        return std::unexpected(make_error(ErrorCode::invalid_argument, "GPU synchronization point is not a valid Metal event"));
    }
    return EventPoint{mp->event(), mp->value()};
}

std::shared_ptr<FrameGenerationBackend> Device::backend() const noexcept { return state_ ? state_->backend : nullptr; }

} // namespace framegen::metal
