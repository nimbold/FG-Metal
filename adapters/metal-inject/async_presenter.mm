// SPDX-License-Identifier: Apache-2.0
#import "async_presenter.hpp"

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/QuartzCore.h>
#import <dispatch/dispatch.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include "framegen/frame_generator.hpp"
#include "framegen/low_latency.hpp"
#include "framegen/metal.hpp"
#include "reflex_shm.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <errno.h>
#include <fcntl.h>
#include <memory>
#include <mutex>
#include <sstream>
#include <string>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_map>
#include <vector>

namespace framegen::inject {
namespace {

thread_local bool t_in_internal_hook = false;

std::int64_t steady_now_ns() noexcept {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

std::int64_t media_sec_to_steady_ns(double sec) noexcept {
    static const std::int64_t offset =
        steady_now_ns() - static_cast<std::int64_t>(CACurrentMediaTime() * 1e9);
    return (sec > 0.0 && std::isfinite(sec)) ? (static_cast<std::int64_t>(sec * 1e9) + offset) : 0;
}

MTLPixelFormat storage_format_for_capture(MTLPixelFormat fmt) noexcept {
    if (fmt == MTLPixelFormatBGRA8Unorm_sRGB) return MTLPixelFormatBGRA8Unorm;
    if (fmt == MTLPixelFormatRGBA8Unorm_sRGB) return MTLPixelFormatRGBA8Unorm;
    return fmt;
}

struct FormatInfo { ColorSpace cs{ColorSpace::unknown}; AlphaMode alpha{AlphaMode::opaque}; FrameColorMetadata meta{}; bool supported{false}; };

FormatInfo classify_metal_format(MTLPixelFormat fmt) noexcept {
    switch (fmt) {
        case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Unorm_sRGB:
            return {ColorSpace::srgb, AlphaMode::opaque, {TransferFunction::srgb, DynamicRange::sdr}, true};
        case MTLPixelFormatRGB10A2Unorm:
        case MTLPixelFormatBGR10A2Unorm:
        case MTLPixelFormatRGBA16Float:
            return {ColorSpace::linear_srgb, AlphaMode::opaque, {TransferFunction::linear, DynamicRange::hdr}, true};
        default:
            return {};
    }
}

NSString* const kPresentBlitShaderSource = @R"(
#include <metal_stdlib>
using namespace metal;

struct PresentOverlayUniforms {
    uint overlay_enabled, is_interpolated, is_metal4, low_latency_mode;
};
struct VertexOut { float4 position [[position]]; float2 uv; };

vertex VertexOut fg_present_vs(uint vid [[vertex_id]]) {
    float2 pos[3] = {{-1.0, -1.0}, {3.0, -1.0}, {-1.0, 3.0}};
    float2 uv[3]  = {{ 0.0,  1.0}, {2.0,  1.0}, { 0.0, -1.0}};
    return {float4(pos[vid], 0.0, 1.0), uv[vid]};
}

inline float4 eval_pill(float2 px, constant PresentOverlayUniforms& u) {
    if (px.x < 14.0 || px.x > 156.0 || px.y < 14.0 || px.y > 34.0) return float4(0.0);
    float2 d0 = px - float2(26.0, 24.0);
    if (dot(d0, d0) <= 22.0) {
        return float4(u.is_metal4 ? float3(0.10, 0.88, 0.78) : float3(0.22, 0.68, 0.98), 0.92);
    }
    if (px.x >= 40.0 && px.x <= 92.0 && px.y >= 20.0 && px.y <= 28.0) {
        bool active_half = u.is_interpolated ? (px.x >= 66.0) : (px.x < 66.0);
        return float4(active_half ? float3(0.18, 0.92, 0.50) : float3(0.16, 0.24, 0.30), 0.90);
    }
    if (px.x >= 102.0 && px.x <= 146.0 && px.y >= 20.0 && px.y <= 28.0) {
        float3 ll = (u.low_latency_mode == 2u) ? float3(1.00, 0.78, 0.18)
                  : (u.low_latency_mode == 1u) ? float3(0.95, 0.58, 0.15)
                                               : float3(0.25, 0.28, 0.32);
        return float4(ll, 0.90);
    }
    return float4(float3(0.06, 0.08, 0.11), 0.76);
}

fragment float4 fg_present_fs(VertexOut in [[stage_in]], texture2d<float> srcTex [[texture(0)]],
                              constant PresentOverlayUniforms& u [[buffer(0)]]) {
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    float4 col = srcTex.sample(s, in.uv);
    if (u.overlay_enabled != 0u) {
        float4 p = eval_pill(in.position.xy, u);
        if (p.a > 0.0) col.rgb = mix(col.rgb, p.rgb, p.a);
    }
    return col;
}

fragment float4 fg_overlay_only_fs(VertexOut in [[stage_in]],
                                   constant PresentOverlayUniforms& u [[buffer(0)]]) {
    return eval_pill(in.position.xy, u);
}
)";

struct PresentOverlayUniforms { std::uint32_t overlay_enabled, is_interpolated, is_metal4, low_latency_mode; };

double query_layer_refresh_hz() noexcept {
    if ([NSThread isMainThread]) {
        if (Class cls = objc_getClass("NSScreen")) {
            id screen = ((id(*)(id, SEL))objc_msgSend)(cls, sel_registerName("mainScreen"));
            if (screen && [screen respondsToSelector:sel_registerName("maximumFramesPerSecond")]) {
                NSInteger fps = ((NSInteger(*)(id, SEL))objc_msgSend)(screen, sel_registerName("maximumFramesPerSecond"));
                if (fps >= 30 && fps <= 240) return static_cast<double>(fps);
            }
        }
    }
    const CGDirectDisplayID did = CGMainDisplayID();
    double best_hz = 0.0;
    if (CGDisplayModeRef mode = CGDisplayCopyDisplayMode(did)) {
        const double hz = CGDisplayModeGetRefreshRate(mode);
        if (std::isfinite(hz) && hz >= 30.0 && hz <= 240.0) best_hz = hz;
        CGDisplayModeRelease(mode);
    }
    if (best_hz <= 0.0) {
        if (CFArrayRef modes = CGDisplayCopyAllDisplayModes(did, nullptr)) {
            const CFIndex count = CFArrayGetCount(modes);
            for (CFIndex i = 0; i < count; ++i) {
                auto m = static_cast<CGDisplayModeRef>(const_cast<void*>(CFArrayGetValueAtIndex(modes, i)));
                const double hz = m ? CGDisplayModeGetRefreshRate(m) : 0.0;
                if (std::isfinite(hz) && hz >= 30.0 && hz <= 240.0) best_hz = std::max(best_hz, hz);
            }
            CFRelease(modes);
        }
    }
    return best_hz >= 30.0 ? best_hz : 60.0;
}

std::string json_escape(const std::string& s) {
    std::string out;
    out.reserve(s.size());
    for (unsigned char c : s) {
        if (c == '"' || c == '\\') { out.push_back('\\'); out.push_back(static_cast<char>(c)); }
        else if (c >= 0x20) out.push_back(static_cast<char>(c));
    }
    return out;
}

const std::string& cached_process_name_json() {
    static const std::string name = json_escape(current_process_name());
    return name;
}

void present_drawable_on_cb(id<MTLCommandBuffer> cb, id<CAMetalDrawable> drawable,
                            PresentMode mode, double val) {
    if (mode == PresentMode::at_time && val > 0.0) [cb presentDrawable:drawable atTime:val];
    else if (mode == PresentMode::after_minimum_duration && val > 0.0) [cb presentDrawable:drawable afterMinimumDuration:val];
    else [cb presentDrawable:drawable];
}

void present_drawable_direct(id<CAMetalDrawable> drawable, PresentMode mode, double val) {
    if (!drawable) return;
    InternalHookGuard guard;
    if (mode == PresentMode::at_time && val > 0.0) [drawable presentAtTime:val];
    else if (mode == PresentMode::after_minimum_duration && val > 0.0) [drawable presentAfterMinimumDuration:val];
    else [drawable present];
}

struct WeakLayerRef { __weak CAMetalLayer* layer{nil}; };
struct PendingDrawableRecord { __weak CAMetalLayer* layer{nil}; CapturedDrawableInfo info{}; std::uint64_t created_seq{0}; };

struct Mtl4CaptureSlot {
    __strong id<MTL4CommandBuffer> cb API_AVAILABLE(macos(26.0)) {nil};
    __strong id<MTL4CommandAllocator> alloc API_AVAILABLE(macos(26.0)) {nil};
    __strong id<MTLResidencySet> residency_set API_AVAILABLE(macos(26.0)) {nil};
    __strong id<MTLTexture> cached_src{nil}, cached_dst{nil};
    std::uint64_t signaled_value{0};
};

struct LayerSession {
    static constexpr std::uint32_t kCaptureRingSize = 6;
    static constexpr std::uint32_t kMtl4CaptureSlots = 8;
    static constexpr std::uint32_t kMaxQueuedPresentJobs = 2;

    mutable std::mutex mutex;
    mutable std::mutex wake_mutex;
    std::condition_variable wake_cv;

    __weak CAMetalLayer* owner_layer{nil};
    __strong id<MTLDevice> device{nil};
    __strong id<MTLCommandQueue> present_queue{nil};
    __strong id<MTLSharedEvent> capture_event{nil};
    dispatch_queue_t present_worker_queue{nil};
    dispatch_queue_t event_notify_queue{nil};
    __strong MTLSharedEventListener* event_listener{nil};
    std::uint64_t next_capture_value{1};

    std::array<__strong id<MTLTexture>, kCaptureRingSize> capture_ring{}, capture_ring_views{};
    std::array<std::uint64_t, kCaptureRingSize> slot_capture_val{}, slot_sequence{};
    std::array<std::int64_t, kCaptureRingSize> slot_timestamp_ns{};
    std::array<std::shared_ptr<GpuCompletion>, kCaptureRingSize> slot_fg_completion{};
    // Monotonic per-job ownership token (0 = free) prevents stale old-resolution completions
    // from clearing a newer frame's slot pin across mid-flight resizes (ABA-free).
    std::array<std::atomic<std::uint64_t>, kCaptureRingSize> slot_present_owner_token{};
    std::atomic<std::uint64_t> next_present_token{1};
    std::uint32_t width{0}, height{0}, next_slot{0}, prev_slot{0};
    MTLPixelFormat pixel_format{MTLPixelFormatInvalid};
    bool has_prev_frame{false}, needs_history_reset{true};
    std::atomic<std::uint64_t> sequence_counter{0};
    std::int64_t last_frame_ts_ns{0};
    double ema_source_period_sec{1.0 / 60.0};

    std::atomic<std::uint64_t> present_epoch{1};
    std::atomic<std::uint64_t> submitted_seq{0};
    std::atomic<std::uint32_t> queued_present_jobs{0};
    std::atomic<std::int64_t> last_frame_start_ns{0};
    std::atomic<std::int64_t> last_cb_gpu_end_ns{0};
    std::atomic<bool> wine_reflex_sleeping{false};

    std::array<Mtl4CaptureSlot, kMtl4CaptureSlots> mtl4_slots{};
    std::uint32_t mtl4_slot_cursor{0};

    __strong id<MTLLibrary> blit_library{nil};
    __strong id<MTLRenderPipelineState> blit_pso{nil}, overlay_only_pso{nil};
    MTLPixelFormat blit_pso_format{MTLPixelFormatInvalid};

    metal::Device fg_device;
    std::unique_ptr<FrameGenerator> generator;
    bool gen_m4{true}, gen_zsad{false};
    std::uint32_t gen_cx{0}, gen_cy{0}, gen_cw{0}, gen_ch{0};

    pacing::LowLatencyController low_latency;
    double refresh_hz{60.0};

    std::atomic<std::uint64_t> metal3_captures{0}, metal4_captures{0};
    std::atomic<std::uint64_t> generated_submitted{0}, generated_completed{0};
    std::atomic<std::uint64_t> source_presented{0}, passthrough_frames{0};
    std::atomic<std::uint64_t> fail_open_frames{0}, resize_resets{0};
    std::atomic<std::uint64_t> late_m_drops{0}, overload_skips{0};

    LayerSession() {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        present_worker_queue = dispatch_queue_create("org.framegen.inject.present", attr);
        event_notify_queue = dispatch_queue_create("org.framegen.inject.event", attr);
        event_listener = [[MTLSharedEventListener alloc] initWithDispatchQueue:event_notify_queue];
    }

    void cancel_pending_presents(bool bump_epoch) {
        if (bump_epoch) present_epoch.fetch_add(1, std::memory_order_acq_rel);
        std::lock_guard<std::mutex> lk(wake_mutex);
        wake_cv.notify_all();
    }

    bool ensure_device_locked(id<MTLDevice> dev, const RuntimeConfig& cfg) {
        if (!dev) return false;
        if (device != dev) {
            device = dev;
            present_queue = [dev newCommandQueue];
            capture_event = [dev newSharedEvent];
            blit_library = nil; blit_pso = nil; overlay_only_pso = nil;
            blit_pso_format = MTLPixelFormatInvalid;
            generator.reset(); fg_device = metal::Device{};
            mtl4_slots = {};
            reset_capture_ring_locked();
        }
        const bool rebuild = !generator || gen_m4 != cfg.use_metal4 || gen_zsad != cfg.use_zsad ||
                             gen_cx != cfg.content_offset_x || gen_cy != cfg.content_offset_y ||
                             gen_cw != cfg.content_width || gen_ch != cfg.content_height;
        if (rebuild) {
            metal::FfxOptions opts{};
            opts.use_fused_postprocess = true;
            opts.stabilize_before_automatic_hud = true;
            opts.recover_moving_midpoints = true;
            opts.use_metal4 = cfg.use_metal4; opts.use_zsad = cfg.use_zsad;
            opts.content_offset_x = cfg.content_offset_x; opts.content_offset_y = cfg.content_offset_y;
            opts.content_width = cfg.content_width; opts.content_height = cfg.content_height;
            auto dev_res = metal::Device::create_ffx(dev, opts);
            if (!dev_res) { log_message("Device::create_ffx failed: %s", dev_res.error().message.c_str()); return false; }
            auto gen_res = FrameGenerator::create(dev_res->backend());
            if (!gen_res) { log_message("FrameGenerator::create failed: %s", gen_res.error().message.c_str()); return false; }
            fg_device = std::move(*dev_res);
            generator = std::make_unique<FrameGenerator>(std::move(*gen_res));
            gen_m4 = cfg.use_metal4; gen_zsad = cfg.use_zsad;
            gen_cx = cfg.content_offset_x; gen_cy = cfg.content_offset_y;
            gen_cw = cfg.content_width; gen_ch = cfg.content_height;
            needs_history_reset = true;
        }
        return present_queue != nil && capture_event != nil && generator != nullptr;
    }

    void release_slot_present_token(std::uint32_t slot, std::uint64_t token) noexcept {
        if (slot >= kCaptureRingSize || token == 0u) return;
        std::uint64_t expected = token;
        (void)slot_present_owner_token[slot].compare_exchange_strong(
            expected, 0u, std::memory_order_acq_rel, std::memory_order_acquire);
    }

    void note_capture_gpu_completed(std::uint64_t seq, std::int64_t gs, std::int64_t ge) noexcept {
        if (!(ge > gs && gs > 0)) return;
        const std::int64_t prev_ge = last_cb_gpu_end_ns.exchange(ge, std::memory_order_acq_rel);
        std::int64_t eff_gs = gs;
        if ((ge - gs) < 2'000'000LL && prev_ge > 0 && ge > prev_ge && (ge - prev_ge) < 200'000'000LL) {
            // Multi-CB renderer (e.g. D3DMetal M3/M4): final drawable/capture CB covers only the
            // swapchain copy pass; estimate full frame GPU duration from prior completion/frame start.
            const std::int64_t fstart = last_frame_start_ns.load(std::memory_order_acquire);
            eff_gs = std::max(prev_ge, fstart);
            if (eff_gs >= ge) eff_gs = gs;
        }
        low_latency.note_gpu_completed(seq, eff_gs, ge, 0);
    }

    void reset_capture_ring_locked() {
        capture_ring = {}; capture_ring_views = {};
        slot_fg_completion = {};
        for (auto& tok : slot_present_owner_token) tok.store(0u, std::memory_order_release);
        width = height = next_slot = prev_slot = 0;
        pixel_format = MTLPixelFormatInvalid;
        has_prev_frame = false; needs_history_reset = true;
        if (@available(macOS 26.0, *)) {
            for (auto& s : mtl4_slots) { s.residency_set = nil; s.cached_src = nil; s.cached_dst = nil; }
        }
    }

    bool ensure_capture_ring_locked(id<MTLTexture> sample_tex) {
        if (!device || !sample_tex) return false;
        const auto w = static_cast<std::uint32_t>(sample_tex.width), h = static_cast<std::uint32_t>(sample_tex.height);
        const MTLPixelFormat fmt = sample_tex.pixelFormat;
        if (w < 64u || h < 64u) return false;
        if (width == w && height == h && pixel_format == fmt && capture_ring[0] != nil) return true;
        if (width != 0 || height != 0) resize_resets.fetch_add(1, std::memory_order_relaxed);
        reset_capture_ring_locked();

        const MTLPixelFormat storage_fmt = storage_format_for_capture(fmt);
        MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:storage_fmt
                                                                                      width:w height:h mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
        for (std::uint32_t i = 0; i < kCaptureRingSize; ++i) {
            capture_ring[i] = [device newTextureWithDescriptor:td];
            capture_ring_views[i] = capture_ring[i]
                ? ((storage_fmt == fmt) ? capture_ring[i] : [capture_ring[i] newTextureViewWithPixelFormat:fmt]) : nil;
            if (!capture_ring[i] || !capture_ring_views[i]) { reset_capture_ring_locked(); return false; }
        }
        width = w; height = h; pixel_format = fmt;
        log_message("Capture ring ready: %ux%u fmt=%lu (metal4=%d)",
                    w, h, static_cast<unsigned long>(fmt), gen_m4 ? 1 : 0);
        return true;
    }

    bool ensure_blit_pso_locked(MTLPixelFormat fmt) {
        if (!device) return false;
        if (blit_pso && overlay_only_pso && blit_pso_format == fmt) return true;
        NSError* err = nil;
        if (!blit_library) {
            blit_library = [device newLibraryWithSource:kPresentBlitShaderSource options:nil error:&err];
            if (!blit_library) return false;
        }
        id<MTLFunction> vs = [blit_library newFunctionWithName:@"fg_present_vs"];
        id<MTLFunction> fs = [blit_library newFunctionWithName:@"fg_present_fs"];
        id<MTLFunction> ofs = [blit_library newFunctionWithName:@"fg_overlay_only_fs"];
        MTLRenderPipelineDescriptor* p = [[MTLRenderPipelineDescriptor alloc] init];
        p.vertexFunction = vs; p.fragmentFunction = fs;
        p.colorAttachments[0].pixelFormat = fmt;
        blit_pso = [device newRenderPipelineStateWithDescriptor:p error:&err];
        p.fragmentFunction = ofs;
        p.colorAttachments[0].blendingEnabled = YES;
        p.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        p.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        p.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorZero;
        p.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
        overlay_only_pso = [device newRenderPipelineStateWithDescriptor:p error:&err];
        if (!blit_pso || !overlay_only_pso) { blit_pso = nil; overlay_only_pso = nil; return false; }
        blit_pso_format = fmt;
        return true;
    }

    bool ensure_mtl4_slots_locked() API_AVAILABLE(macos(26.0)) {
        if (!device) return false;
        if (mtl4_slots[0].cb) return true;
        if (![device respondsToSelector:@selector(newCommandBuffer)] ||
            ![device respondsToSelector:@selector(newCommandAllocator)]) return false;
        for (auto& s : mtl4_slots) {
            s.cb = [device newCommandBuffer];
            s.alloc = [device newCommandAllocator];
            s.signaled_value = 0;
            if (!s.cb || !s.alloc) { mtl4_slots = {}; return false; }
        }
        return true;
    }

    // Selects a capture slot avoiding `prev_slot` and any slot still being read by FG or presenter.
    std::uint32_t peek_capture_slot_locked() const noexcept {
        for (std::uint32_t step = 0; step < kCaptureRingSize; ++step) {
            const std::uint32_t cand = (next_slot + step) % kCaptureRingSize;
            if (has_prev_frame && cand == prev_slot) continue;
            if (slot_present_owner_token[cand].load(std::memory_order_acquire) != 0u) continue;
            if (!slot_fg_completion[cand] || slot_fg_completion[cand]->is_complete()) return cand;
        }
        for (std::uint32_t step = 0; step < kCaptureRingSize; ++step) {
            const std::uint32_t cand = (next_slot + step) % kCaptureRingSize;
            if (has_prev_frame && cand == prev_slot) continue;
            if (slot_present_owner_token[cand].load(std::memory_order_acquire) == 0u) return cand;
        }
        std::uint32_t slot = next_slot;
        if (has_prev_frame && slot == prev_slot) slot = (slot + 1u) % kCaptureRingSize;
        return slot;
    }

    void commit_capture_slot_locked(std::uint32_t slot, std::uint64_t cap_val,
                                    std::uint64_t seq, std::int64_t submit_ns) noexcept {
        next_slot = (slot + 1u) % kCaptureRingSize;
        std::int64_t ts_ns = (submit_ns <= last_frame_ts_ns) ? (last_frame_ts_ns + 1'000'000) : submit_ns;
        if (last_frame_ts_ns > 0) {
            const double dt = static_cast<double>(ts_ns - last_frame_ts_ns) * 1e-9;
            if (dt > 0.002 && dt < 0.25) ema_source_period_sec = 0.85 * ema_source_period_sec + 0.15 * dt;
        }
        last_frame_ts_ns = ts_ns;
        slot_capture_val[slot] = cap_val;
        slot_sequence[slot] = seq;
        slot_timestamp_ns[slot] = ts_ns;
    }

    void sync_low_latency_config_locked(const RuntimeConfig& cfg, bool fg_active_now) {
        low_latency.set_config({cfg.low_latency, fg_active_now, std::max(1.5, cfg.multiplier),
                                refresh_hz, cfg.explicit_fps_cap, 200'000});
    }
};

} // namespace

InternalHookGuard::InternalHookGuard() noexcept : previous(t_in_internal_hook) { t_in_internal_hook = true; }
InternalHookGuard::~InternalHookGuard() noexcept { t_in_internal_hook = previous; }
bool InternalHookGuard::active() noexcept { return t_in_internal_hook; }

struct InjectRuntime::Impl {
    mutable std::mutex config_mutex, state_mutex, shm_mutex;
    RuntimeConfig config{};

    std::unordered_map<const void*, std::shared_ptr<LayerSession>> sessions;
    std::unordered_map<const void*, WeakLayerRef> texture_to_layer, drawable_to_layer;
    std::unordered_map<const void*, PendingDrawableRecord> pending_captures;
    std::uint64_t pending_seq{0};

    int shm_fd{-1};
    bool owns_shm{false};
    std::string shm_name;
    FgMetalReflexShm* shm{nullptr};
    std::uint64_t shm_marker_read_seq{0}, shm_last_sleep_gen{0}, shm_last_sleep_requests{0};

    void prune_dead_entries_locked() {
        std::erase_if(sessions, [](const auto& kv) { return kv.second->owner_layer == nil; });
        std::erase_if(texture_to_layer, [](const auto& kv) { return kv.second.layer == nil; });
        std::erase_if(drawable_to_layer, [](const auto& kv) { return kv.second.layer == nil; });
        std::erase_if(pending_captures, [&](const auto& kv) {
            return kv.second.layer == nil || (pending_seq > 64 && kv.second.created_seq + 64 < pending_seq);
        });
    }

    void init_reflex_shm(const RuntimeConfig& initial_cfg) {
        std::lock_guard<std::mutex> lock(shm_mutex);
        if (shm) { munmap(shm, sizeof(FgMetalReflexShm)); shm = nullptr; }
        if (shm_fd >= 0) { close(shm_fd); shm_fd = -1; }
        if (owns_shm && !shm_name.empty()) shm_unlink(shm_name.c_str());
        owns_shm = false;

        char name_buf[64]{};
        fgmetal_reflex_shm_name(static_cast<int>(getpid()), name_buf, sizeof(name_buf));
        shm_name = name_buf;

        auto tiny_sleep = [] {
            struct timespec req{0, 200'000L};
            while (nanosleep(&req, &req) == -1 && errno == EINTR) {}
        };
        auto shm_open_retry = [](const char* n, int flags, mode_t m) {
            int fd;
            do { fd = shm_open(n, flags, m); } while (fd < 0 && errno == EINTR);
            return fd;
        };

        bool recovered_stale = false;
        for (int tries = 0; tries < 4; ++tries) {
            bool created = false;
            shm_fd = shm_open_retry(shm_name.c_str(), O_CREAT | O_EXCL | O_RDWR, 0600);
            if (shm_fd >= 0) {
                int rc;
                do { rc = ftruncate(shm_fd, static_cast<off_t>(sizeof(FgMetalReflexShm))); } while (rc != 0 && errno == EINTR);
                if (rc != 0) { close(shm_fd); shm_fd = -1; shm_unlink(shm_name.c_str()); return; }
                created = true;
            } else if (errno == EEXIST) {
                shm_fd = shm_open_retry(shm_name.c_str(), O_RDWR, 0600);
                if (shm_fd < 0 && errno == ENOENT) continue;
                if (shm_fd < 0) return;
                struct stat st{};
                bool sized_ok = false;
                for (int a = 0; a < 25; ++a) {
                    if (fstat(shm_fd, &st) == 0 && st.st_size >= static_cast<off_t>(sizeof(FgMetalReflexShm))) {
                        sized_ok = true; break;
                    }
                    tiny_sleep();
                }
                if (!sized_ok) {
                    close(shm_fd); shm_fd = -1;
                    if (!recovered_stale) { recovered_stale = true; shm_unlink(shm_name.c_str()); continue; }
                    return;
                }
            } else {
                return;
            }

            void* p = mmap(nullptr, sizeof(FgMetalReflexShm), PROT_READ | PROT_WRITE, MAP_SHARED, shm_fd, 0);
            if (p == MAP_FAILED) {
                close(shm_fd); shm_fd = -1;
                if (created) shm_unlink(shm_name.c_str());
                return;
            }
            shm = static_cast<FgMetalReflexShm*>(p);
            owns_shm = created;
            if (created) {
                std::memset(shm, 0, sizeof(FgMetalReflexShm));
                shm->version = FGMETAL_REFLEX_SHM_VERSION;
                shm->host_pid = static_cast<std::uint32_t>(getpid());
                shm->sleep_mode.store(static_cast<std::uint32_t>(initial_cfg.low_latency), std::memory_order_relaxed);
                shm->magic.store(FGMETAL_REFLEX_SHM_MAGIC, std::memory_order_release);
                return;
            }
            bool ready = false;
            for (int a = 0; a < 25; ++a) {
                if (shm->magic.load(std::memory_order_acquire) == FGMETAL_REFLEX_SHM_MAGIC &&
                    shm->version == FGMETAL_REFLEX_SHM_VERSION) {
                    ready = true; break;
                }
                tiny_sleep();
            }
            if (ready) return;
            munmap(shm, sizeof(FgMetalReflexShm)); shm = nullptr;
            close(shm_fd); shm_fd = -1;
            if (!recovered_stale) { recovered_stale = true; shm_unlink(shm_name.c_str()); continue; }
            return;
        }
    }

    void close_reflex_shm() {
        std::lock_guard<std::mutex> lock(shm_mutex);
        if (shm) { munmap(shm, sizeof(FgMetalReflexShm)); shm = nullptr; }
        if (shm_fd >= 0) { close(shm_fd); shm_fd = -1; }
        if (owns_shm && !shm_name.empty()) shm_unlink(shm_name.c_str());
        owns_shm = false;
        shm_name.clear();
    }

    // Returns true if the game's Wine Reflex shim is actively performing its own sleeps.
    bool poll_and_publish_reflex_shm(LayerSession& session, RuntimeConfig& cfg) {
        std::lock_guard<std::mutex> lock(shm_mutex);
        if (!shm || shm->magic.load(std::memory_order_acquire) != FGMETAL_REFLEX_SHM_MAGIC) return false;

        const std::uint64_t write_seq = shm->marker_write_seq.load(std::memory_order_acquire);
        if (write_seq > shm_marker_read_seq) {
            const std::uint64_t start = (write_seq - shm_marker_read_seq >= FGMETAL_REFLEX_MARKER_RING)
                                            ? (write_seq - (FGMETAL_REFLEX_MARKER_RING - 1u)) : shm_marker_read_seq;
            for (std::uint64_t seq = start; seq < write_seq; ++seq) {
                const auto& entry = shm->markers[seq % FGMETAL_REFLEX_MARKER_RING];
                const std::uint64_t fid = entry.frame_id.load(std::memory_order_relaxed);
                const std::int64_t ts = entry.timestamp_ns.load(std::memory_order_relaxed);
                const std::uint32_t kind = entry.kind.load(std::memory_order_relaxed);
                std::atomic_thread_fence(std::memory_order_acquire);
                if (shm->marker_write_seq.load(std::memory_order_acquire) - seq >= FGMETAL_REFLEX_MARKER_RING) continue;
                if (kind <= FGMETAL_MARKER_FG_INTERPOLATED_PRESENT) {
                    session.low_latency.note_marker(fid, static_cast<pacing::LatencyMarkerKind>(kind), ts);
                }
            }
            shm_marker_read_seq = write_seq;
        }

        const std::uint64_t gen = shm->sleep_mode_gen.load(std::memory_order_acquire);
        if (gen != shm_last_sleep_gen) {
            shm_last_sleep_gen = gen;
            cfg.low_latency = static_cast<pacing::LowLatencyMode>(
                std::min<std::uint32_t>(shm->sleep_mode.load(std::memory_order_relaxed), 2u));
            std::lock_guard<std::mutex> clock(config_mutex);
            config.low_latency = cfg.low_latency;
        }
        const std::uint32_t min_us = shm->min_interval_us.load(std::memory_order_relaxed);
        if (min_us > 0u && cfg.explicit_fps_cap <= 0.0) cfg.explicit_fps_cap = 1e6 / static_cast<double>(min_us);

        // Sync LowLatencyController config BEFORE computing the recommended Reflex sleep.
        {
            std::lock_guard<std::mutex> slock(session.mutex);
            session.sync_low_latency_config_locked(cfg, cfg.enabled && session.has_prev_frame);
        }

        const std::uint64_t sleep_reqs = shm->sleep_requests.load(std::memory_order_relaxed);
        const bool wine_reflex_sleeping = (sleep_reqs != shm_last_sleep_requests);
        shm_last_sleep_requests = sleep_reqs;

        const auto tel = session.low_latency.telemetry();
        std::int64_t rec_sleep_ns = tel.last_sleep_ns;
        if (wine_reflex_sleeping && cfg.low_latency != pacing::LowLatencyMode::off) {
            rec_sleep_ns = session.low_latency.compute_pre_frame_sleep_ns(steady_now_ns());
        }
        shm->fg_active.store(cfg.enabled ? 1u : 0u, std::memory_order_relaxed);
        shm->recommended_sleep_us.store(static_cast<std::uint32_t>(std::max<std::int64_t>(0, rec_sleep_ns / 1000)), std::memory_order_relaxed);
        shm->gpu_frame_time_us.store(static_cast<std::uint64_t>(std::max<std::int64_t>(0, tel.gpu_frame_time_ema_ns / 1000)), std::memory_order_relaxed);
        shm->fg_gpu_time_us.store(static_cast<std::uint64_t>(std::max<std::int64_t>(0, tel.fg_gpu_time_ema_ns / 1000)), std::memory_order_relaxed);
        shm->queue_wait_us.store(static_cast<std::uint64_t>(std::max<std::int64_t>(0, tel.estimated_render_queue_ns / 1000)), std::memory_order_relaxed);
        shm->sim_to_present_p50_us.store(static_cast<std::uint64_t>(std::max<std::int64_t>(0, tel.sim_to_present_p50_ns / 1000)), std::memory_order_relaxed);
        shm->frames_paced.store(tel.frames_paced, std::memory_order_relaxed);
        return wine_reflex_sleeping;
    }

    std::shared_ptr<LayerSession> get_or_create_session(CAMetalLayer* layer) {
        if (!layer) return nullptr;
        const void* key = (__bridge const void*)layer;
        std::lock_guard<std::mutex> lock(state_mutex);
        if (auto it = sessions.find(key); it != sessions.end()) {
            if (it->second->owner_layer == layer) return it->second;
            sessions.erase(it);
        }
        prune_dead_entries_locked();
        auto sess = std::make_shared<LayerSession>();
        sess->owner_layer = layer;
        sess->refresh_hz = query_layer_refresh_hz();
        sessions.emplace(key, sess);
        return sess;
    }

    std::shared_ptr<LayerSession> find_session(CAMetalLayer* layer) const {
        if (!layer) return nullptr;
        std::lock_guard<std::mutex> lock(state_mutex);
        auto it = sessions.find((__bridge const void*)layer);
        return (it != sessions.end() && it->second->owner_layer == layer) ? it->second : nullptr;
    }
};

std::shared_ptr<InjectRuntime::Impl> InjectRuntime::snapshot_impl() const noexcept {
    std::lock_guard<std::mutex> lock(impl_mutex_);
    return impl_;
}

// Immortal singleton prevents __cxa_atexit static-destruction UAF while swizzled hooks remain active.
InjectRuntime& InjectRuntime::shared() { static auto* instance = new InjectRuntime(); return *instance; }
InjectRuntime::~InjectRuntime() { shutdown(); }

void InjectRuntime::initialize(RuntimeConfig config) {
    std::shared_ptr<Impl> impl;
    {
        std::lock_guard<std::mutex> lock(impl_mutex_);
        if (!impl_) impl_ = std::make_shared<Impl>();
        impl = impl_;
    }
    RuntimeConfig cfg_copy;
    {
        std::lock_guard<std::mutex> lock(impl->config_mutex);
        impl->config = std::move(config);
        cfg_copy = impl->config;
    }
    impl->init_reflex_shm(cfg_copy);
}

void InjectRuntime::shutdown() {
    std::shared_ptr<Impl> impl;
    {
        std::lock_guard<std::mutex> lock(impl_mutex_);
        impl = std::move(impl_);
    }
    if (!impl) return;
    impl->close_reflex_shm();
    std::vector<std::shared_ptr<LayerSession>> live_sessions;
    {
        std::lock_guard<std::mutex> lock(impl->state_mutex);
        for (auto& [_, sess] : impl->sessions) live_sessions.push_back(sess);
        impl->pending_captures.clear();
        impl->texture_to_layer.clear();
        impl->drawable_to_layer.clear();
        impl->sessions.clear();
    }
    for (auto& sess : live_sessions) {
        sess->cancel_pending_presents(true);
        std::unique_lock<std::mutex> lk(sess->wake_mutex);
        sess->wake_cv.wait_for(lk, std::chrono::milliseconds(50),
                               [&] { return sess->queued_present_jobs.load(std::memory_order_acquire) == 0u; });
    }
}

RuntimeConfig InjectRuntime::config() const {
    auto impl = snapshot_impl();
    if (!impl) return {};
    std::lock_guard<std::mutex> lock(impl->config_mutex);
    return impl->config;
}

void InjectRuntime::set_enabled(bool enabled) {
    auto impl = snapshot_impl();
    if (!impl) return;
    { std::lock_guard<std::mutex> lock(impl->config_mutex); impl->config.enabled = enabled; }
    std::vector<std::shared_ptr<LayerSession>> live_sessions;
    {
        std::lock_guard<std::mutex> slock(impl->state_mutex);
        for (auto& [_, sess] : impl->sessions) live_sessions.push_back(sess);
    }
    for (auto& sess : live_sessions) {
        {
            std::lock_guard<std::mutex> l(sess->mutex);
            sess->needs_history_reset = true;
        }
        if (!enabled) sess->cancel_pending_presents(true);
    }
}

void InjectRuntime::set_low_latency_mode(pacing::LowLatencyMode mode) {
    auto impl = snapshot_impl();
    if (!impl) return;
    RuntimeConfig cfg;
    { std::lock_guard<std::mutex> lock(impl->config_mutex); impl->config.low_latency = mode; cfg = impl->config; }
    std::lock_guard<std::mutex> slock(impl->state_mutex);
    for (auto& [_, sess] : impl->sessions) {
        std::lock_guard<std::mutex> l(sess->mutex);
        sess->sync_low_latency_config_locked(cfg, cfg.enabled);
    }
}

void InjectRuntime::set_hud_overlay(bool enabled) {
    if (auto impl = snapshot_impl()) { std::lock_guard<std::mutex> lock(impl->config_mutex); impl->config.hud_overlay = enabled; }
}
void InjectRuntime::set_zsad(bool enabled) {
    if (auto impl = snapshot_impl()) { std::lock_guard<std::mutex> lock(impl->config_mutex); impl->config.use_zsad = enabled; }
}
void InjectRuntime::set_explicit_fps_cap(double fps) {
    if (auto impl = snapshot_impl()) {
        std::lock_guard<std::mutex> lock(impl->config_mutex);
        impl->config.explicit_fps_cap = (std::isfinite(fps) && fps > 0.0) ? fps : 0.0;
    }
}
void InjectRuntime::set_hud_protection(bool enabled) {
    if (auto impl = snapshot_impl()) { std::lock_guard<std::mutex> lock(impl->config_mutex); impl->config.hud_protection = enabled; }
}

void InjectRuntime::on_next_drawable_enter(CAMetalLayer* layer) {
    auto impl = snapshot_impl();
    if (!impl || !layer) return;
    {
        InternalHookGuard guard;
        if (layer.framebufferOnly) layer.framebufferOnly = NO;
        if (layer.maximumDrawableCount < 3) layer.maximumDrawableCount = 3;
    }
    auto sess = impl->get_or_create_session(layer);
    if (!sess) return;

    RuntimeConfig cfg = config();
    const bool wine_sleeping = impl->poll_and_publish_reflex_shm(*sess, cfg);
    sess->wine_reflex_sleeping.store(wine_sleeping, std::memory_order_release);
    // Do NOT sleep inside nextDrawable: renderers such as D3DMetal acquire the drawable
    // only at the end of a rendered frame, right before present. Pacing runs post-present.
    if (sess->last_frame_start_ns.load(std::memory_order_acquire) == 0) {
        const std::int64_t now = steady_now_ns();
        sess->last_frame_start_ns.store(now, std::memory_order_release);
        sess->low_latency.note_marker(sess->sequence_counter.load(std::memory_order_relaxed) + 1u,
                                      pacing::LatencyMarkerKind::simulation_start, now);
    }
}

void InjectRuntime::on_next_drawable_exit(CAMetalLayer* layer, id<CAMetalDrawable> drawable) {
    auto impl = snapshot_impl();
    if (!impl || !layer || !drawable) return;
    id<MTLTexture> tex = drawable.texture;
    std::lock_guard<std::mutex> lock(impl->state_mutex);
    if (impl->texture_to_layer.size() > 256 || impl->drawable_to_layer.size() > 256) impl->prune_dead_entries_locked();
    impl->drawable_to_layer[(__bridge const void*)drawable] = WeakLayerRef{layer};
    if (tex) impl->texture_to_layer[(__bridge const void*)tex] = WeakLayerRef{layer};
}

void InjectRuntime::on_frame_present_complete(CAMetalLayer* layer, bool fg_active_now) {
    auto impl = snapshot_impl();
    if (!impl || !layer) return;
    auto sess = impl->find_session(layer);
    if (!sess) return;
    RuntimeConfig cfg = config();
    const bool wine_sleeping = sess->wine_reflex_sleeping.load(std::memory_order_acquire);
    {
        std::lock_guard<std::mutex> lock(sess->mutex);
        sess->sync_low_latency_config_locked(cfg, fg_active_now);
    }
    // Pace AFTER Frame N is submitted and its drawable released, right before Frame N+1
    // samples input. When FG is OFF and no explicit FPS cap is set, remain zero-overhead passthrough.
    const bool should_pace = !wine_sleeping && cfg.low_latency != pacing::LowLatencyMode::off &&
                             (fg_active_now || cfg.explicit_fps_cap > 0.0);
    if (should_pace) {
        sess->low_latency.sleep_before_frame_start();
    }
    const std::int64_t next_start = steady_now_ns();
    sess->last_frame_start_ns.store(next_start, std::memory_order_release);
    sess->low_latency.note_marker(sess->sequence_counter.load(std::memory_order_relaxed) + 1u,
                                  pacing::LatencyMarkerKind::simulation_start, next_start);
}

void InjectRuntime::drain_pending_before_passthrough(CAMetalLayer* layer) {
    auto impl = snapshot_impl();
    if (!impl || !layer) return;
    auto sess = impl->find_session(layer);
    if (!sess || sess->queued_present_jobs.load(std::memory_order_acquire) == 0u) return;
    sess->cancel_pending_presents(true);
    std::unique_lock<std::mutex> lk(sess->wake_mutex);
    sess->wake_cv.wait_for(lk, std::chrono::milliseconds(35),
                           [&] { return sess->queued_present_jobs.load(std::memory_order_acquire) == 0u; });
}

void InjectRuntime::on_drawable_size_changed(CAMetalLayer* layer, CGSize new_size) {
    auto impl = snapshot_impl();
    if (!impl || !layer) return;
    auto sess = impl->find_session(layer);
    if (!sess) return;
    const bool valid_dims = std::isfinite(new_size.width) && std::isfinite(new_size.height) &&
                            new_size.width >= 0.0 && new_size.height >= 0.0 &&
                            new_size.width <= 65536.0 && new_size.height <= 65536.0;
    const auto nw = valid_dims ? static_cast<std::uint32_t>(std::lround(new_size.width)) : 0u;
    const auto nh = valid_dims ? static_cast<std::uint32_t>(std::lround(new_size.height)) : 0u;
    {
        std::lock_guard<std::mutex> lock(sess->mutex);
        // Ignore redundant per-frame setDrawableSize: calls with unchanged dimensions or already-reset (0,0).
        if (nw == sess->width && nh == sess->height) return;
        sess->reset_capture_ring_locked();
        sess->resize_resets.fetch_add(1, std::memory_order_relaxed);
    }
    sess->cancel_pending_presents(true);
}

CAMetalLayer* InjectRuntime::layer_for_texture(id<MTLTexture> texture) {
    auto impl = snapshot_impl();
    if (!impl || !texture) return nil;
    std::lock_guard<std::mutex> lock(impl->state_mutex);
    auto it = impl->texture_to_layer.find((__bridge const void*)texture);
    if (it == impl->texture_to_layer.end()) return nil;
    CAMetalLayer* strong = it->second.layer;
    if (!strong) impl->texture_to_layer.erase(it);
    return strong;
}

CAMetalLayer* InjectRuntime::layer_for_drawable(id<CAMetalDrawable> drawable) {
    auto impl = snapshot_impl();
    if (!impl || !drawable) return nil;
    std::lock_guard<std::mutex> lock(impl->state_mutex);
    auto it = impl->drawable_to_layer.find((__bridge const void*)drawable);
    if (it == impl->drawable_to_layer.end()) return nil;
    CAMetalLayer* strong = it->second.layer;
    if (!strong) impl->drawable_to_layer.erase(it);
    return strong;
}

bool InjectRuntime::should_intercept_present(CAMetalLayer* layer, id<CAMetalDrawable> drawable) {
    auto impl = snapshot_impl();
    if (!impl || !layer || !drawable) return false;
    RuntimeConfig cfg = config();
    if (!cfg.enabled) return false;
    id<MTLTexture> tex = drawable.texture;
    if (!tex || !classify_metal_format(tex.pixelFormat).supported) return false;
    auto sess = impl->find_session(layer);
    if (!sess) return false;
    std::lock_guard<std::mutex> lock(sess->mutex);
    return sess->has_prev_frame && sess->width == static_cast<std::uint32_t>(tex.width) &&
           sess->height == static_cast<std::uint32_t>(tex.height) && sess->pixel_format == tex.pixelFormat;
}

CapturedDrawableInfo InjectRuntime::capture_on_metal3_commit(CAMetalLayer* layer, id<MTLCommandBuffer> cb, id<CAMetalDrawable> drawable) {
    CapturedDrawableInfo out{};
    auto impl = snapshot_impl();
    if (!impl || !layer || !cb || !drawable || !drawable.texture) return out;
    id<MTLTexture> src_tex = drawable.texture;
    auto sess = impl->get_or_create_session(layer);
    if (!sess) return out;
    RuntimeConfig cfg = config();
    const std::int64_t submit_ns = steady_now_ns();

    std::uint32_t slot = 0;
    std::uint64_t cap_val = 0, seq = 0;
    {
        // Hold sess->mutex across slot selection, lightweight blit encoding, and event signaling
        // so concurrent captures or resizes cannot race on slots or capture_event ordering.
        std::lock_guard<std::mutex> lock(sess->mutex);
        id<MTLDevice> dev = layer.device ? layer.device : src_tex.device;
        if (!sess->ensure_device_locked(dev, cfg) || !sess->ensure_capture_ring_locked(src_tex)) return out;
        slot = sess->peek_capture_slot_locked();
        id<MTLTexture> dst_view = sess->capture_ring_views[slot];
        id<MTLSharedEvent> cap_ev = sess->capture_event;

        InternalHookGuard guard;
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        if (!blit) return out;
        cap_val = sess->next_capture_value++;
        seq = sess->sequence_counter.fetch_add(1, std::memory_order_relaxed) + 1u;
        sess->commit_capture_slot_locked(slot, cap_val, seq, submit_ns);
        [blit copyFromTexture:src_tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(src_tex.width, src_tex.height, 1) toTexture:dst_view
             destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
        [cb encodeSignalEvent:cap_ev value:cap_val];
        std::weak_ptr<LayerSession> weak_sess = sess;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
            if (auto s = weak_sess.lock()) {
                s->note_capture_gpu_completed(seq, media_sec_to_steady_ns(completed.GPUStartTime),
                                              media_sec_to_steady_ns(completed.GPUEndTime));
            }
        }];
    }
    sess->low_latency.note_frame_submitted(seq, submit_ns);
    sess->metal3_captures.fetch_add(1, std::memory_order_relaxed);
    return {slot, cap_val, submit_ns, false, false, true};
}

CapturedDrawableInfo InjectRuntime::capture_on_metal4_signal_drawable(
    CAMetalLayer* layer, id<MTL4CommandQueue> queue4, id<CAMetalDrawable> drawable) {
    CapturedDrawableInfo out{};
    auto impl = snapshot_impl();
    if (!impl || !layer || !queue4 || !drawable || !drawable.texture) return out;
    id<MTLTexture> src_tex = drawable.texture;
    auto sess = impl->get_or_create_session(layer);
    if (!sess) return out;
    RuntimeConfig cfg = config();
    const std::int64_t submit_ns = steady_now_ns();
    const bool fmt_ok = classify_metal_format(src_tex.pixelFormat).supported;

    std::uint32_t slot = 0;
    std::uint64_t cap_val = 0, seq = 0;
    bool will_intercept = false;

    {
        // Hold sess->mutex across allocator selection, capture encode, queue4 commit, and signalEvent
        // so concurrent threads cannot double-claim an allocator or signal capture_event out of order.
        std::lock_guard<std::mutex> lock(sess->mutex);
        id<MTLDevice> dev = layer.device ? layer.device : src_tex.device;
        if (!sess->ensure_device_locked(dev, cfg) || !sess->ensure_capture_ring_locked(src_tex) ||
            !sess->ensure_mtl4_slots_locked()) return out;

        Mtl4CaptureSlot* chosen = nullptr;
        std::uint32_t chosen_idx = 0;
        const std::uint64_t signaled = sess->capture_event.signaledValue;
        for (std::uint32_t step = 0; step < LayerSession::kMtl4CaptureSlots; ++step) {
            const std::uint32_t idx = (sess->mtl4_slot_cursor + step) % LayerSession::kMtl4CaptureSlots;
            if (signaled >= sess->mtl4_slots[idx].signaled_value) { chosen = &sess->mtl4_slots[idx]; chosen_idx = idx; break; }
        }
        if (!chosen) { sess->fail_open_frames.fetch_add(1, std::memory_order_relaxed); return out; }

        slot = sess->peek_capture_slot_locked();
        id<MTLTexture> dst_view = sess->capture_ring_views[slot];
        if (!chosen->residency_set || chosen->cached_src != src_tex || chosen->cached_dst != dst_view) {
            MTLResidencySetDescriptor* rsd = [[MTLResidencySetDescriptor alloc] init];
            rsd.initialCapacity = 4;
            id<MTLResidencySet> fresh = [dev newResidencySetWithDescriptor:rsd error:nil];
            if (!fresh) return out;
            [fresh addAllocation:src_tex];
            [fresh addAllocation:dst_view];
            [fresh commit];
            chosen->residency_set = fresh;
            chosen->cached_src = src_tex;
            chosen->cached_dst = dst_view;
        }
        will_intercept = cfg.enabled && fmt_ok && sess->has_prev_frame &&
                         sess->width == static_cast<std::uint32_t>(src_tex.width) &&
                         sess->height == static_cast<std::uint32_t>(src_tex.height) &&
                         sess->pixel_format == src_tex.pixelFormat;
        id<MTLSharedEvent> cap_ev = sess->capture_event;
        id<MTL4CommandBuffer> cap_cb = chosen->cb;
        id<MTL4CommandAllocator> cap_alloc = chosen->alloc;
        id<MTLResidencySet> cap_rs = chosen->residency_set;

        InternalHookGuard guard;
        [cap_alloc reset];
        [cap_cb beginCommandBufferWithAllocator:cap_alloc];
        [cap_cb useResidencySet:cap_rs];
        id<MTL4ComputeCommandEncoder> comp = [cap_cb computeCommandEncoder];
        if (!comp) { [cap_cb endCommandBuffer]; return out; }

        cap_val = sess->next_capture_value++;
        seq = sess->sequence_counter.fetch_add(1, std::memory_order_relaxed) + 1u;
        chosen->signaled_value = cap_val;
        sess->mtl4_slot_cursor = (chosen_idx + 1u) % LayerSession::kMtl4CaptureSlots;
        sess->commit_capture_slot_locked(slot, cap_val, seq, submit_ns);

        [comp barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
        [comp copyFromTexture:src_tex toTexture:dst_view];
        [comp endEncoding];
        [cap_cb endCommandBuffer];

        MTL4CommitOptions* opts = [[MTL4CommitOptions alloc] init];
        std::weak_ptr<LayerSession> weak_sess = sess;
        id<MTL4CommandAllocator> keep_alloc = cap_alloc;
        id<MTL4CommandBuffer> keep_cb = cap_cb;
        id<MTLResidencySet> keep_rs = cap_rs;
        id<MTLTexture> keep_src = src_tex, keep_dst = dst_view;
        [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
            (void)keep_alloc; (void)keep_cb; (void)keep_rs; (void)keep_src; (void)keep_dst;
            if (auto s = weak_sess.lock()) {
                s->note_capture_gpu_completed(seq, media_sec_to_steady_ns(fb.GPUStartTime),
                                              media_sec_to_steady_ns(fb.GPUEndTime));
            }
        }];
        [queue4 commit:&cap_cb count:1 options:opts];
        [queue4 signalEvent:cap_ev value:cap_val];
    }

    sess->low_latency.note_frame_submitted(seq, submit_ns);
    sess->metal4_captures.fetch_add(1, std::memory_order_relaxed);
    return {slot, cap_val, submit_ns, true, will_intercept, true};
}

void InjectRuntime::store_pending_drawable_capture(id<CAMetalDrawable> drawable, CAMetalLayer* layer, const CapturedDrawableInfo& info) {
    auto impl = snapshot_impl();
    if (!impl || !drawable || !layer || !info.valid) return;
    std::lock_guard<std::mutex> lock(impl->state_mutex);
    const std::uint64_t seq = ++impl->pending_seq;
    if (impl->pending_captures.size() > 64) impl->prune_dead_entries_locked();
    impl->pending_captures[(__bridge const void*)drawable] = PendingDrawableRecord{layer, info, seq};
}

bool InjectRuntime::take_pending_drawable_capture(id<CAMetalDrawable> drawable, CAMetalLayer** out_layer, CapturedDrawableInfo* out_info) {
    auto impl = snapshot_impl();
    if (!impl || !drawable) return false;
    std::lock_guard<std::mutex> lock(impl->state_mutex);
    auto it = impl->pending_captures.find((__bridge const void*)drawable);
    if (it == impl->pending_captures.end()) return false;
    CAMetalLayer* strong = it->second.layer;
    CapturedDrawableInfo info = it->second.info;
    impl->pending_captures.erase(it);
    if (!strong) return false;
    if (out_layer) *out_layer = strong;
    if (out_info) *out_info = info;
    return true;
}

void InjectRuntime::commit_passthrough_frame(CAMetalLayer* layer, id<CAMetalDrawable> drawable, const CapturedDrawableInfo& info) {
    (void)drawable;
    auto impl = snapshot_impl();
    if (!impl || !layer || !info.valid) return;
    auto sess = impl->find_session(layer);
    if (!sess) return;
    std::lock_guard<std::mutex> lock(sess->mutex);
    if (info.slot < LayerSession::kCaptureRingSize && sess->capture_ring[info.slot] != nil) {
        sess->prev_slot = info.slot;
        sess->has_prev_frame = true;
    }
    sess->passthrough_frames.fetch_add(1, std::memory_order_relaxed);
    sess->source_presented.fetch_add(1, std::memory_order_relaxed);
}

bool InjectRuntime::submit_and_present_async(CAMetalLayer* layer, id<CAMetalDrawable> drawable_B,
                                             const CapturedDrawableInfo& info,
                                             id<CAMetalDrawable> (^acquire_drawable)(CAMetalLayer*),
                                             PresentMode mode, double time_or_duration) {
    auto impl = snapshot_impl();
    auto sess = (impl && layer) ? impl->find_session(layer) : nullptr;
    auto fail_open = [&](id<MTLCommandQueue> q, id<MTLSharedEvent> cev, std::uint64_t cval) {
        if (sess) sess->fail_open_frames.fetch_add(1, std::memory_order_relaxed);
        if (!drawable_B) return;
        if (q) {
            InternalHookGuard guard;
            @autoreleasepool {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                if (cb) {
                    if (cev && cval > 0) [cb encodeWaitForEvent:cev value:cval];
                    present_drawable_on_cb(cb, drawable_B, mode, time_or_duration);
                    [cb commit];
                    if (sess) sess->source_presented.fetch_add(1, std::memory_order_relaxed);
                    return;
                }
            }
        }
        present_drawable_direct(drawable_B, mode, time_or_duration);
        if (sess) sess->source_presented.fetch_add(1, std::memory_order_relaxed);
    };

    if (!impl || !layer || !drawable_B || !info.valid || !sess) {
        id<MTLCommandQueue> q = nil;
        id<MTLSharedEvent> cev = nil;
        if (sess) { std::lock_guard<std::mutex> l(sess->mutex); q = sess->present_queue; cev = sess->capture_event; }
        fail_open(q, cev, info.valid ? info.capture_event_value : 0u);
        return false;
    }

    RuntimeConfig cfg = config();
    id<MTLCommandQueue> pqueue = nil;
    id<MTLSharedEvent> cap_ev = nil;
    id<MTLTexture> src_b_tex = nil;
    MTLPixelFormat dst_fmt = drawable_B.texture ? drawable_B.texture.pixelFormat : MTLPixelFormatInvalid;
    std::uint64_t b_seq = 0;
    std::uint64_t job_epoch = 0;
    std::uint64_t job_submit_seq = 0;
    std::uint64_t slot_token = 0;
    std::uint32_t prior_queued = 0;
    std::shared_ptr<GeneratedFrame> gen_holder;
    metal::EventPoint m_ev{};
    id<MTLTexture> m_native_tex = nil;
    double refresh_hz = 60.0;
    double ema_period_sec = 1.0 / 60.0;
    bool skip_fg_overload = false;

    // If the async presenter is already saturated (e.g. WindowServer/minimized drawable stall),
    // wake it and give it a bounded window to drain below kMaxQueuedPresentJobs before deciding.
    if (sess->queued_present_jobs.load(std::memory_order_acquire) >= LayerSession::kMaxQueuedPresentJobs) {
        sess->submitted_seq.fetch_add(1, std::memory_order_acq_rel);
        std::unique_lock<std::mutex> wlk(sess->wake_mutex);
        sess->wake_cv.notify_all();
        sess->wake_cv.wait_for(wlk, std::chrono::milliseconds(8), [&] {
            return sess->queued_present_jobs.load(std::memory_order_acquire) < LayerSession::kMaxQueuedPresentJobs;
        });
    }

    {
        std::unique_lock<std::mutex> lock(sess->mutex);
        pqueue = sess->present_queue;
        cap_ev = sess->capture_event;
        refresh_hz = std::clamp(sess->refresh_hz, 30.0, 240.0);
        ema_period_sec = sess->ema_source_period_sec;
        const bool bad = !cfg.enabled || !sess->has_prev_frame || !sess->generator ||
            info.slot >= LayerSession::kCaptureRingSize || sess->prev_slot >= LayerSession::kCaptureRingSize ||
            sess->prev_slot == info.slot || !sess->capture_ring[sess->prev_slot] || !sess->capture_ring[info.slot] ||
            !sess->capture_ring_views[info.slot] || dst_fmt == MTLPixelFormatInvalid;
        const auto fi = classify_metal_format(sess->pixel_format);
        if (bad || !fi.supported) {
            if (info.slot < LayerSession::kCaptureRingSize && sess->capture_ring[info.slot]) {
                sess->prev_slot = info.slot; sess->has_prev_frame = true;
            }
            lock.unlock();
            drain_pending_before_passthrough(layer);
            fail_open(pqueue, cap_ev, info.capture_event_value);
            return false;
        }

        // Hard cap on queued async jobs prevents capture-ring exhaustion under prolonged WindowServer stalls.
        prior_queued = sess->queued_present_jobs.load(std::memory_order_acquire);
        if (prior_queued >= LayerSession::kMaxQueuedPresentJobs) {
            sess->prev_slot = info.slot;
            sess->has_prev_frame = true;
            sess->needs_history_reset = true;
            sess->overload_skips.fetch_add(1, std::memory_order_relaxed);
            lock.unlock();
            fail_open(pqueue, cap_ev, info.capture_event_value);
            return false;
        }

        b_seq = sess->slot_sequence[info.slot];
        src_b_tex = sess->capture_ring_views[info.slot];

        // Bound to at most 1 active FG job so slow GPU frames never pile up
        // or starve the 3-drawable CAMetalLayer pool.
        if (prior_queued > 0u) {
            skip_fg_overload = true;
            sess->prev_slot = info.slot;
            sess->has_prev_frame = true;
            sess->needs_history_reset = true;
            sess->overload_skips.fetch_add(1, std::memory_order_relaxed);
        } else {
            id<MTLTexture> prev_tex = sess->capture_ring[sess->prev_slot], curr_tex = sess->capture_ring[info.slot];
            auto wrap_a = sess->fg_device.wrap_texture(prev_tex, fi.cs, fi.alpha, (__bridge const void*)prev_tex);
            auto wrap_b = sess->fg_device.wrap_texture(curr_tex, fi.cs, fi.alpha, (__bridge const void*)curr_tex);
            auto dep_res = sess->fg_device.make_event_dependency({cap_ev, info.capture_event_value});
            if (!wrap_a || !wrap_b || !dep_res) {
                sess->prev_slot = info.slot; sess->has_prev_frame = true;
                lock.unlock();
                fail_open(pqueue, cap_ev, info.capture_event_value);
                return false;
            }

            const std::uint64_t seq_a = sess->slot_sequence[sess->prev_slot];
            const std::int64_t ts_a = sess->slot_timestamp_ns[sess->prev_slot];
            const std::int64_t ts_b = (sess->slot_timestamp_ns[info.slot] > ts_a) ? sess->slot_timestamp_ns[info.slot] : (ts_a + 16'666'667);
            const std::int64_t dur = std::clamp<std::int64_t>(ts_b - ts_a, 1'000'000, 250'000'000);

            FrameSubmission sub{};
            sub.previous = {std::move(*wrap_a), {(seq_a < b_seq) ? seq_a : (b_seq > 0 ? b_seq - 1 : 0), ts_a, 1, dur}, {}, fi.meta};
            sub.current  = {std::move(*wrap_b), {b_seq, ts_b, 1, dur}, {}, fi.meta};
            sub.interpolation = 0.5f;
            sub.reset_history = sess->needs_history_reset;
            sub.gpu_dependencies.push_back(std::move(*dep_res));
            sub.hud_options.mode = cfg.hud_protection ? HudMode::automatic_protection : HudMode::no_hud_knowledge;
            sub.temporal_quality.policy = TemporalQualityPolicy::continuous_source_blend;

            const std::uint32_t prev_slot_used = sess->prev_slot;
            auto gen_res = sess->generator->submit(sub);
            sess->prev_slot = info.slot; sess->has_prev_frame = true;
            if (!gen_res) {
                log_message("FrameGenerator::submit failed (fail-open): %s", gen_res.error().message.c_str());
                sess->needs_history_reset = true;
                lock.unlock();
                fail_open(pqueue, cap_ev, info.capture_event_value);
                return false;
            }
            sess->needs_history_reset = false;
            sess->slot_fg_completion[prev_slot_used] = gen_res->completion;
            sess->slot_fg_completion[info.slot] = gen_res->completion;
            auto ev_res = sess->fg_device.event_point(*gen_res->completion);
            if (!ev_res) {
                lock.unlock();
                fail_open(pqueue, cap_ev, info.capture_event_value);
                return false;
            }
            m_native_tex = sess->fg_device.native_texture(gen_res->texture);
            m_ev = std::move(*ev_res);
            gen_holder = std::make_shared<GeneratedFrame>(std::move(*gen_res));
            sess->generated_submitted.fetch_add(1, std::memory_order_relaxed);
        }

        // Reserve slot ownership token, queue count, and sequence atomically under sess->mutex
        // so concurrent callers on the same layer can never double-admit overlapping FG jobs.
        slot_token = sess->next_present_token.fetch_add(1, std::memory_order_acq_rel);
        if (slot_token == 0u) slot_token = sess->next_present_token.fetch_add(1, std::memory_order_acq_rel);
        sess->slot_present_owner_token[info.slot].store(slot_token, std::memory_order_release);
        job_epoch = sess->present_epoch.load(std::memory_order_acquire);
        job_submit_seq = sess->submitted_seq.fetch_add(1, std::memory_order_acq_rel) + 1u;
        sess->queued_present_jobs.fetch_add(1, std::memory_order_acq_rel);
    }

    // Wake any earlier job sleeping between M and B (or waiting on a late M) so it completes immediately.
    if (prior_queued > 0u) {
        std::lock_guard<std::mutex> lk(sess->wake_mutex);
        sess->wake_cv.notify_all();
    }

    // Decoupled single-drawable presentation: do NOT retain `drawable_B` across the async FG wait.
    // Returning immediately recycles `drawable_B` to CAMetalLayer (avoiding 3-drawable pool starvation)
    // while `present_worker_queue` acquires at most ONE drawable at a time after GPU readiness.
    __weak CAMetalLayer* weak_layer = layer;
    std::weak_ptr<LayerSession> weak_sess = sess;
    id<CAMetalDrawable> (^acquire_copy)(CAMetalLayer*) = [acquire_drawable copy];
    const std::uint32_t slot_idx = info.slot;
    const std::uint64_t cap_val = info.capture_event_value;
    const bool is_m4_capture = info.is_metal4;

    dispatch_async(sess->present_worker_queue, ^{
        bool slot_handed_to_cbB = false;
        struct JobCleanup {
            std::weak_ptr<LayerSession> ws;
            std::uint32_t slot;
            std::uint64_t token;
            bool* handed;
            ~JobCleanup() {
                if (auto s = ws.lock()) {
                    if (!(*handed)) s->release_slot_present_token(slot, token);
                    s->queued_present_jobs.fetch_sub(1, std::memory_order_acq_rel);
                    std::lock_guard<std::mutex> lk(s->wake_mutex);
                    s->wake_cv.notify_all();
                }
            }
        } cleanup{weak_sess, slot_idx, slot_token, &slot_handed_to_cbB};

        auto s = weak_sess.lock();
        CAMetalLayer* live_layer = weak_layer;
        if (!s || !live_layer || !pqueue || !src_b_tex) return;

        auto present_texture_fresh = [&](id<MTLTexture> tex, bool is_interp,
                                         id<MTLSharedEvent> wait_ev, std::uint64_t wait_val,
                                         double min_dur_sec, bool release_slot_on_complete,
                                         bool record_b_present) -> bool {
            // Copy captured state into local values so escaping ObjC completion blocks
            // never capture the stack-allocated C++ lambda's `this` pointer.
            const std::weak_ptr<LayerSession> cb_weak = weak_sess;
            const std::uint32_t cb_slot = slot_idx;
            const std::uint64_t cb_token = slot_token;
            const std::uint64_t cb_b_seq = b_seq;
            const std::shared_ptr<GeneratedFrame> cb_gen = is_interp ? gen_holder : nullptr;
            InternalHookGuard guard;
            @autoreleasepool {
                id<CAMetalDrawable> drw = acquire_copy ? acquire_copy(live_layer) : [live_layer nextDrawable];
                if (!drw || !drw.texture ||
                    drw.texture.width != tex.width || drw.texture.height != tex.height) {
                    return false;
                }
                const MTLPixelFormat target_fmt = drw.texture.pixelFormat;
                const RuntimeConfig live_cfg = InjectRuntime::shared().config();
                const bool need_fmt_render = tex.pixelFormat != target_fmt &&
                                             storage_format_for_capture(target_fmt) != tex.pixelFormat;
                id<MTLTexture> tex_view = (tex.pixelFormat == target_fmt)
                    ? tex : [tex newTextureViewWithPixelFormat:target_fmt];
                const bool need_render_path = need_fmt_render || (tex_view == nil);
                id<MTLRenderPipelineState> bpso = nil, opso = nil;
                if (live_cfg.hud_overlay || need_render_path) {
                    std::lock_guard<std::mutex> lk(s->mutex);
                    if (s->ensure_blit_pso_locked(target_fmt)) {
                        bpso = s->blit_pso;
                        opso = s->overlay_only_pso;
                    }
                }
                if (need_render_path && bpso == nil) return false;

                id<MTLCommandBuffer> cb = [pqueue commandBuffer];
                if (!cb) return false;
                if (wait_ev && wait_val > 0u) [cb encodeWaitForEvent:wait_ev value:wait_val];

                const bool full_render = (need_render_path || (is_interp && live_cfg.hud_overlay)) && bpso != nil;
                if (full_render) {
                    MTLRenderPassDescriptor* rpd = [MTLRenderPassDescriptor renderPassDescriptor];
                    rpd.colorAttachments[0].texture = drw.texture;
                    rpd.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLRenderCommandEncoder> ren = [cb renderCommandEncoderWithDescriptor:rpd];
                    if (!ren) return false;
                    PresentOverlayUniforms u{live_cfg.hud_overlay ? 1u : 0u, is_interp ? 1u : 0u,
                                             (live_cfg.use_metal4 || is_m4_capture) ? 1u : 0u,
                                             static_cast<std::uint32_t>(live_cfg.low_latency)};
                    [ren setRenderPipelineState:bpso];
                    [ren setFragmentTexture:(tex_view ? tex_view : tex) atIndex:0];
                    [ren setFragmentBytes:&u length:sizeof(u) atIndex:0];
                    [ren drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [ren endEncoding];
                } else {
                    if (!tex_view) return false;
                    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                    if (!blit) return false;
                    [blit copyFromTexture:tex_view sourceSlice:0 sourceLevel:0
                             sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(tex.width, tex.height, 1)
                                toTexture:drw.texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                    [blit endEncoding];
                    if (!is_interp && live_cfg.hud_overlay && opso != nil &&
                        drw.texture.width >= 160 && drw.texture.height >= 40) {
                        MTLRenderPassDescriptor* rpd = [MTLRenderPassDescriptor renderPassDescriptor];
                        rpd.colorAttachments[0].texture = drw.texture;
                        rpd.colorAttachments[0].loadAction = MTLLoadActionLoad;
                        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
                        if (id<MTLRenderCommandEncoder> ren = [cb renderCommandEncoderWithDescriptor:rpd]) {
                            [ren setScissorRect:MTLScissorRect{14, 14, 142, 20}];
                            PresentOverlayUniforms u{1u, 0u, (live_cfg.use_metal4 || is_m4_capture) ? 1u : 0u,
                                                     static_cast<std::uint32_t>(live_cfg.low_latency)};
                            [ren setRenderPipelineState:opso];
                            [ren setFragmentBytes:&u length:sizeof(u) atIndex:0];
                            [ren drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                            [ren endEncoding];
                        }
                    }
                }

                if (min_dur_sec > 0.0) {
                    [cb presentDrawable:drw afterMinimumDuration:min_dur_sec];
                } else {
                    [cb presentDrawable:drw];
                }

                if (record_b_present) {
                    [drw addPresentedHandler:^(id<MTLDrawable> presented) {
                        if (auto ss = cb_weak.lock()) {
                            const std::int64_t pt = media_sec_to_steady_ns(presented.presentedTime);
                            ss->low_latency.note_frame_presented(cb_b_seq, pt > 0 ? pt : steady_now_ns());
                        }
                    }];
                }
                if (release_slot_on_complete) {
                    id<MTLTexture> keep_b = tex;
                    [cb addCompletedHandler:^(id<MTLCommandBuffer>) {
                        (void)keep_b;
                        if (auto ss = cb_weak.lock()) ss->release_slot_present_token(cb_slot, cb_token);
                    }];
                    slot_handed_to_cbB = true;
                } else if (is_interp) {
                    [cb addCompletedHandler:^(id<MTLCommandBuffer>) {
                        if (auto ss = cb_weak.lock()) {
                            ss->generated_completed.fetch_add(1, std::memory_order_relaxed);
                            if (cb_gen && cb_gen->completion) {
                                if (auto fg_ns = cb_gen->completion->gpu_execution_time_ns()) {
                                    ss->low_latency.note_fg_gpu_completed(static_cast<std::int64_t>(*fg_ns));
                                }
                            }
                        }
                    }];
                }
                [cb commit];
                return true;
            }
        };

        const double disp_sec = 1.0 / refresh_hz;
        const double disp_ms = disp_sec * 1000.0;
        bool presented_m = false;

        if (!skip_fg_overload && gen_holder && gen_holder->completion && m_native_tex && m_ev.event && m_ev.value > 0u) {
            // Wait asynchronously for MetalFX completion BEFORE acquiring drawable_M so
            // drawable_M is held for ~0.2 ms instead of 10-16 ms, with a hard deadline drop.
            auto m_ready = std::make_shared<std::atomic<bool>>(m_ev.event.signaledValue >= m_ev.value);
            if (!m_ready->load(std::memory_order_acquire) && s->event_listener) {
                [m_ev.event notifyListener:s->event_listener atValue:m_ev.value block:^(id<MTLSharedEvent>, uint64_t) {
                    m_ready->store(true, std::memory_order_release);
                    if (auto ss = weak_sess.lock()) {
                        std::lock_guard<std::mutex> lk(ss->wake_mutex);
                        ss->wake_cv.notify_all();
                    }
                }];
            }
            const auto m_budget_us = static_cast<std::int64_t>(std::clamp(disp_ms * 1.45, 10.0, 24.0) * 1000.0);
            const auto m_deadline = std::chrono::steady_clock::now() + std::chrono::microseconds(m_budget_us);
            {
                std::unique_lock<std::mutex> lk(s->wake_mutex);
                s->wake_cv.wait_until(lk, m_deadline, [&] {
                    return m_ready->load(std::memory_order_acquire) ||
                           m_ev.event.signaledValue >= m_ev.value ||
                           s->present_epoch.load(std::memory_order_acquire) != job_epoch ||
                           s->submitted_seq.load(std::memory_order_acquire) != job_submit_seq;
                });
            }

            const bool still_current = (s->present_epoch.load(std::memory_order_acquire) == job_epoch) &&
                                       (s->submitted_seq.load(std::memory_order_acquire) == job_submit_seq);
            const bool m_done = m_ready->load(std::memory_order_acquire) || (m_ev.event.signaledValue >= m_ev.value);
            if (m_done) {
                if (auto fg_ns = gen_holder->completion->gpu_execution_time_ns()) {
                    s->low_latency.note_fg_gpu_completed(static_cast<std::int64_t>(*fg_ns));
                }
            }
            // Note: on Metal 4, m_ev signals on the GPU before MTL4CommitOptions feedback updates
            // poll_status() from pending -> complete, so treat signaled + !failed as GPU-ready.
            if (still_current && m_done && gen_holder->completion->poll_status() != GpuCompletionStatus::failed) {
                presented_m = present_texture_fresh(m_native_tex, true, m_ev.event, m_ev.value, 0.0, false, false);
                if (presented_m) {
                    // Pace M -> B strictly under one display refresh (< 0.78 * disp_ms) so B lands
                    // on the very next vsync and NEVER triggers CoreAnimation's 2-vsync skip.
                    const double half_src_ms = ema_period_sec * 500.0;
                    const double wait_ms = std::clamp(std::min(half_src_ms, disp_ms) - 3.5, 2.0, disp_ms * 0.72);
                    const auto slot_deadline = std::chrono::steady_clock::now() +
                                               std::chrono::microseconds(static_cast<std::int64_t>(wait_ms * 1000.0));
                    std::unique_lock<std::mutex> lk(s->wake_mutex);
                    s->wake_cv.wait_until(lk, slot_deadline, [&] {
                        return s->present_epoch.load(std::memory_order_acquire) != job_epoch ||
                               s->submitted_seq.load(std::memory_order_acquire) != job_submit_seq;
                    });
                }
            } else if (s->present_epoch.load(std::memory_order_acquire) == job_epoch) {
                const auto drops = s->late_m_drops.fetch_add(1, std::memory_order_relaxed) + 1u;
                if (drops <= 8u) {
                    log_message("Dropped late/superseded M frame (drops=%llu m_done=%d still_current=%d)",
                                static_cast<unsigned long long>(drops), m_done ? 1 : 0, still_current ? 1 : 0);
                }
            }
        }

        // Present real source frame B from capture_ring with min_dur strictly < 1 display refresh
        // when M was presented (prevents same-vsync overwrite AND prevents 2-vsync jump).
        const double min_b_dur = presented_m ? std::clamp(disp_sec * 0.75, 0.003, 0.0125) : 0.0;
        if (present_texture_fresh(src_b_tex, false, cap_ev, cap_val, min_b_dur, true, true)) {
            s->source_presented.fetch_add(1, std::memory_order_relaxed);
        } else {
            s->fail_open_frames.fetch_add(1, std::memory_order_relaxed);
        }
    });
    return !skip_fg_overload;
}

std::string InjectRuntime::handle_ipc_command(const std::string& command) {
    std::istringstream iss(command);
    std::string verb, arg;
    iss >> verb;
    for (char& c : verb) if (c >= 'a' && c <= 'z') c = static_cast<char>(c - ('a' - 'A'));
    iss >> arg;
    auto arg_upper = arg;
    for (char& c : arg_upper) if (c >= 'a' && c <= 'z') c = static_cast<char>(c - ('a' - 'A'));

    if (verb == "STATUS" || verb == "STATS" || verb == "PING") return stats_json();
    if (verb == "ON" || verb == "ENABLE") { set_enabled(true); return stats_json(); }
    if (verb == "OFF" || verb == "DISABLE") { set_enabled(false); return stats_json(); }
    if (verb == "TOGGLE") { set_enabled(!config().enabled); return stats_json(); }
    if (verb == "LOW_LATENCY" || verb == "LOWLAT" || verb == "LL") {
        set_low_latency_mode((arg_upper == "0" || arg_upper == "OFF") ? pacing::LowLatencyMode::off
            : ((arg_upper == "2" || arg_upper == "BOOST" || arg_upper == "ON+BOOST")
                ? pacing::LowLatencyMode::on_plus_boost : pacing::LowLatencyMode::on));
        return stats_json();
    }
    if (verb == "OVERLAY") {
        set_hud_overlay((arg_upper == "ON" || arg_upper == "1") ? true
            : ((arg_upper == "OFF" || arg_upper == "0") ? false : !config().hud_overlay));
        return stats_json();
    }
    if (verb == "ZSAD") { set_zsad(arg_upper == "ON" || arg_upper == "1"); return stats_json(); }
    if (verb == "HUD_PROTECT") { set_hud_protection(!(arg_upper == "OFF" || arg_upper == "0")); return stats_json(); }
    if (verb == "FPS_CAP") {
        char* end = nullptr;
        const double fps = std::strtod(arg.c_str(), &end);
        if (end && end != arg.c_str() && *end == '\0' && std::isfinite(fps)) set_explicit_fps_cap(fps);
        return stats_json();
    }
    return "{\"error\":\"unknown_command\"}";
}

std::string InjectRuntime::stats_json() const {
    const RuntimeConfig cfg = config();
    std::uint64_t m3_cap = 0, m4_cap = 0, gen_sub = 0, gen_done = 0, src_pres = 0, pt = 0, fo = 0, rs = 0;
    std::uint64_t late_m = 0, ovl_skip = 0;
    std::size_t session_count = 0;
    pacing::LowLatencyTelemetry ll_tel{};
    std::uint64_t best_activity = 0;
    bool has_ll = false;

    if (auto impl = snapshot_impl()) {
        std::lock_guard<std::mutex> lock(impl->state_mutex);
        for (const auto& [_, s] : impl->sessions) {
            if (s->owner_layer == nil) continue;
            ++session_count;
            const auto s_m3 = s->metal3_captures.load(std::memory_order_relaxed);
            const auto s_m4 = s->metal4_captures.load(std::memory_order_relaxed);
            m3_cap += s_m3; m4_cap += s_m4;
            gen_sub += s->generated_submitted.load(std::memory_order_relaxed);
            gen_done += s->generated_completed.load(std::memory_order_relaxed);
            src_pres += s->source_presented.load(std::memory_order_relaxed);
            pt += s->passthrough_frames.load(std::memory_order_relaxed);
            fo += s->fail_open_frames.load(std::memory_order_relaxed);
            rs += s->resize_resets.load(std::memory_order_relaxed);
            late_m += s->late_m_drops.load(std::memory_order_relaxed);
            ovl_skip += s->overload_skips.load(std::memory_order_relaxed);
            if (!has_ll || s_m3 + s_m4 > best_activity) {
                ll_tel = s->low_latency.telemetry();
                best_activity = s_m3 + s_m4;
                has_ll = true;
            }
        }
    }

    constexpr const char* kFmt =
        "{\"pid\":%d,\"process\":\"%s\",\"enabled\":%s,\"metal4_enabled\":%s,"
        "\"zsad\":%s,\"hud_protection\":%s,\"hud_overlay\":%s,"
        "\"low_latency_mode\":%u,\"sessions\":%zu,"
        "\"metal3_captures\":%llu,\"metal4_captures\":%llu,"
        "\"generated_submitted\":%llu,\"generated_completed\":%llu,"
        "\"source_presented\":%llu,\"passthrough_frames\":%llu,"
        "\"fail_open_frames\":%llu,\"late_m_drops\":%llu,\"overload_skips\":%llu,"
        "\"resize_resets\":%llu,"
        "\"gpu_frame_ms\":%.3f,\"fg_gpu_ms\":%.3f,\"queue_wait_ms\":%.3f,"
        "\"sim_to_present_p50_ms\":%.3f,\"effective_source_cap_hz\":%.2f}";
    const auto& proc = cached_process_name_json();
    auto format_into = [&](char* dst, std::size_t cap) {
        return std::snprintf(
            dst, cap, kFmt,
            static_cast<int>(getpid()), proc.c_str(),
            cfg.enabled ? "true" : "false", cfg.use_metal4 ? "true" : "false",
            cfg.use_zsad ? "true" : "false", cfg.hud_protection ? "true" : "false",
            cfg.hud_overlay ? "true" : "false", static_cast<unsigned>(cfg.low_latency), session_count,
            static_cast<unsigned long long>(m3_cap), static_cast<unsigned long long>(m4_cap),
            static_cast<unsigned long long>(gen_sub), static_cast<unsigned long long>(gen_done),
            static_cast<unsigned long long>(src_pres), static_cast<unsigned long long>(pt),
            static_cast<unsigned long long>(fo), static_cast<unsigned long long>(late_m),
            static_cast<unsigned long long>(ovl_skip), static_cast<unsigned long long>(rs),
            static_cast<double>(ll_tel.gpu_frame_time_ema_ns) * 1e-6,
            static_cast<double>(ll_tel.fg_gpu_time_ema_ns) * 1e-6,
            static_cast<double>(ll_tel.estimated_render_queue_ns) * 1e-6,
            static_cast<double>(ll_tel.sim_to_present_p50_ns) * 1e-6,
            ll_tel.effective_source_cap_hz);
    };
    const int needed = format_into(nullptr, 0);
    if (needed <= 0) return "{}";
    std::string out(static_cast<std::size_t>(needed), '\0');
    (void)format_into(out.data(), out.size() + 1u);
    return out;
}

} // namespace framegen::inject
