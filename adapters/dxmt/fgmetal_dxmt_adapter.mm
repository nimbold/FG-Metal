// SPDX-License-Identifier: Apache-2.0
#import "fgmetal_dxmt_adapter.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "framegen/frame_generator.hpp"
#include "framegen/low_latency.hpp"
#include "framegen/metal.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <limits>
#include <memory>
#include <mutex>

namespace {

bool is_supported_dxmt_format(MTLPixelFormat fmt) noexcept {
    switch (fmt) {
        case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatRGBA8Unorm_sRGB:
        case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGB10A2Unorm:
        case MTLPixelFormatBGR10A2Unorm:
        case MTLPixelFormatRGBA16Float:
            return true;
        default:
            return false;
    }
}

std::int64_t sat_add_i64(std::int64_t a, std::int64_t b) noexcept {
    const __int128 s = static_cast<__int128>(a) + static_cast<__int128>(b);
    return static_cast<std::int64_t>(std::clamp<__int128>(
        s, std::numeric_limits<std::int64_t>::min() + 1, std::numeric_limits<std::int64_t>::max()));
}

std::int64_t steady_now_ns() noexcept {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

MTLPixelFormat storage_format_for_dxmt(MTLPixelFormat fmt) noexcept {
    if (fmt == MTLPixelFormatBGRA8Unorm_sRGB) return MTLPixelFormatBGRA8Unorm;
    if (fmt == MTLPixelFormatRGBA8Unorm_sRGB) return MTLPixelFormatRGBA8Unorm;
    return fmt;
}

framegen::ColorSpace classify_cs(MTLPixelFormat fmt) noexcept {
    return (fmt == MTLPixelFormatBGRA8Unorm_sRGB || fmt == MTLPixelFormatRGBA8Unorm_sRGB)
               ? framegen::ColorSpace::srgb : framegen::ColorSpace::linear_srgb;
}

framegen::FrameColorMetadata classify_meta(MTLPixelFormat fmt) noexcept {
    if (fmt == MTLPixelFormatBGRA8Unorm_sRGB || fmt == MTLPixelFormatRGBA8Unorm_sRGB) {
        return {framegen::TransferFunction::srgb, framegen::DynamicRange::sdr};
    }
    const bool hdr = fmt == MTLPixelFormatRGBA16Float || fmt == MTLPixelFormatRGB10A2Unorm ||
                     fmt == MTLPixelFormatBGR10A2Unorm;
    return {framegen::TransferFunction::linear, hdr ? framegen::DynamicRange::hdr : framegen::DynamicRange::sdr};
}

} // namespace

struct fgmetal_dxmt_session {
    static constexpr std::uint32_t kRingSize = 4;

    mutable std::mutex mutex;
    fgmetal_dxmt_config_t config{};
    __strong id<MTLDevice> device{nil};
    __strong id<MTLCommandQueue> copy_queue{nil};
    __strong id<MTLSharedEvent> copy_event{nil};
    std::uint64_t next_copy_val{1};

    std::array<__strong id<MTLTexture>, kRingSize> ring{}, ring_views{};
    std::array<std::uint64_t, kRingSize> ring_seq{};
    std::array<std::int64_t, kRingSize> ring_ts{};
    std::array<std::shared_ptr<framegen::GpuCompletion>, kRingSize> slot_fg_completion{};
    std::uint32_t width{0}, height{0}, next_slot{0}, prev_slot{0};
    MTLPixelFormat pixel_format{MTLPixelFormatInvalid};
    bool has_prev{false}, needs_reset{true};
    std::int64_t last_ts_ns{0};
    double ema_period_ns{16'666'667.0};

    framegen::metal::Device fg_device;
    std::unique_ptr<framegen::FrameGenerator> generator;
    std::array<std::shared_ptr<framegen::GeneratedFrame>, kRingSize> in_flight_gens{};
    std::array<std::uint64_t, kRingSize> in_flight_gen_ids{};
    std::uint64_t gen_cursor{0}, last_reported_gen_cursor{0};
    framegen::pacing::LowLatencyController low_latency;

    std::atomic<std::uint64_t> frames_submitted{0}, frames_generated{0}, passthrough_frames{0}, resize_resets{0};

    bool rebuild_backend_locked() {
        framegen::metal::FfxOptions opts{};
        opts.use_fused_postprocess = true;
        opts.use_metal4 = config.use_metal4;
        opts.use_zsad = config.use_zsad;
        auto dev_res = framegen::metal::Device::create_ffx(device, opts);
        if (!dev_res) return false;
        auto gen_res = framegen::FrameGenerator::create(dev_res->backend());
        if (!gen_res) return false;
        fg_device = std::move(*dev_res);
        generator = std::make_unique<framegen::FrameGenerator>(std::move(*gen_res));
        needs_reset = true;
        return true;
    }

    void sync_ll_locked() {
        framegen::pacing::LowLatencyConfig ll{};
        ll.mode = static_cast<framegen::pacing::LowLatencyMode>(std::min<std::uint32_t>(config.low_latency_mode, 2u));
        ll.fg_active = config.enabled && has_prev;
        ll.fg_multiplier = 2.0;
        ll.display_refresh_hz = (std::isfinite(config.display_refresh_hz) && config.display_refresh_hz >= 30.0)
                                    ? config.display_refresh_hz : 60.0;
        ll.explicit_fps_cap = (std::isfinite(config.explicit_fps_cap) && config.explicit_fps_cap > 0.0)
                                  ? config.explicit_fps_cap : 0.0;
        low_latency.set_config(ll);
    }

    void reset_ring_locked() {
        ring = {}; ring_views = {};
        slot_fg_completion = {};
        width = height = next_slot = prev_slot = 0;
        pixel_format = MTLPixelFormatInvalid;
        has_prev = false; needs_reset = true;
    }

    bool ensure_ring_locked(id<MTLTexture> src) {
        if (!device || !src || src.device != device || src.textureType != MTLTextureType2D || src.sampleCount != 1) return false;
        const auto w = static_cast<std::uint32_t>(src.width), h = static_cast<std::uint32_t>(src.height);
        const MTLPixelFormat fmt = src.pixelFormat;
        if (w < 64u || h < 64u || !is_supported_dxmt_format(fmt)) return false;
        if (width == w && height == h && pixel_format == fmt && ring[0] != nil) return true;
        if (width != 0 || height != 0) resize_resets.fetch_add(1, std::memory_order_relaxed);
        reset_ring_locked();

        const MTLPixelFormat storage_fmt = storage_format_for_dxmt(fmt);
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:storage_fmt
                                                                                     width:w height:h mipmapped:NO];
        d.storageMode = MTLStorageModePrivate;
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
        for (std::uint32_t i = 0; i < kRingSize; ++i) {
            ring[i] = [device newTextureWithDescriptor:d];
            ring_views[i] = ring[i] ? ((storage_fmt == fmt) ? ring[i] : [ring[i] newTextureViewWithPixelFormat:fmt]) : nil;
            if (!ring[i] || !ring_views[i]) { reset_ring_locked(); return false; }
        }
        width = w; height = h; pixel_format = fmt;
        return true;
    }
};

extern "C" {

fgmetal_dxmt_session_t* fgmetal_dxmt_create(void* native_mtl_device, const fgmetal_dxmt_config_t* config) {
    if (!native_mtl_device) return nullptr;
    id<MTLDevice> dev = (__bridge id<MTLDevice>)native_mtl_device;
    auto s = std::make_unique<fgmetal_dxmt_session>();
    s->device = dev;
    s->copy_queue = [dev newCommandQueue];
    s->copy_event = [dev newSharedEvent];
    if (!s->copy_queue || !s->copy_event) return nullptr;

    s->config = config ? *config : fgmetal_dxmt_config_t{true, true, true, false, 1, 60.0, 0.0};
    if (!s->rebuild_backend_locked()) return nullptr;
    s->sync_ll_locked();
    return s.release();
}

void fgmetal_dxmt_destroy(fgmetal_dxmt_session_t* session) { delete session; }

void fgmetal_dxmt_update_config(fgmetal_dxmt_session_t* session, const fgmetal_dxmt_config_t* config) {
    if (!session || !config) return;
    std::lock_guard<std::mutex> lock(session->mutex);
    const fgmetal_dxmt_config_t prev_cfg = session->config;
    const bool backend_changed = prev_cfg.use_metal4 != config->use_metal4 ||
                                 prev_cfg.use_zsad != config->use_zsad;
    const bool toggle_changed = prev_cfg.enabled != config->enabled;
    session->config = *config;
    if (backend_changed && !session->rebuild_backend_locked()) {
        // Keep backend-selection flags honest if backend rebuild failed.
        session->config.use_metal4 = prev_cfg.use_metal4;
        session->config.use_zsad = prev_cfg.use_zsad;
    }
    if (toggle_changed) session->needs_reset = true;
    session->sync_ll_locked();
}

int64_t fgmetal_dxmt_begin_frame(fgmetal_dxmt_session_t* session, uint64_t frame_sequence) {
    if (!session) return 0;
    bool should_sleep = false;
    {
        std::lock_guard<std::mutex> lock(session->mutex);
        session->sync_ll_locked();
        should_sleep = (session->config.low_latency_mode != 0u);
    }
    const std::int64_t waited = should_sleep ? session->low_latency.sleep_before_frame_start() : 0;
    session->low_latency.note_marker(frame_sequence, framegen::pacing::LatencyMarkerKind::simulation_start, steady_now_ns());
    return waited;
}

bool fgmetal_dxmt_submit_present(fgmetal_dxmt_session_t* session,
                                 const fgmetal_dxmt_frame_submit_t* submit,
                                 fgmetal_dxmt_frame_result_t* out_result) {
    if (!session || !submit || !out_result || !submit->backbuffer_texture) return false;
    *out_result = fgmetal_dxmt_frame_result_t{};

    id<MTLTexture> src = (__bridge id<MTLTexture>)submit->backbuffer_texture;
    id<MTLSharedEvent> prod_ev = (__bridge id<MTLSharedEvent>)submit->producer_event;
    std::lock_guard<std::mutex> lock(session->mutex);
    if (src.device != session->device || src.textureType != MTLTextureType2D || src.sampleCount != 1) return false;
    if (prod_ev && prod_ev.device && prod_ev.device != session->device) return false;

    const std::int64_t now_ns = (submit->timestamp_ns > 0) ? submit->timestamp_ns : steady_now_ns();
    std::int64_t ts_ns = (session->last_ts_ns > 0 && now_ns <= session->last_ts_ns)
                             ? sat_add_i64(session->last_ts_ns, 16'666'667LL) : now_ns;
    if (session->last_ts_ns > 0 && ts_ns > session->last_ts_ns) {
        const double dt = static_cast<double>(ts_ns - session->last_ts_ns);
        if (dt > 2'000'000.0 && dt < 250'000'000.0) session->ema_period_ns = 0.85 * session->ema_period_ns + 0.15 * dt;
    }
    session->last_ts_ns = ts_ns;
    session->frames_submitted.fetch_add(1, std::memory_order_relaxed);
    session->low_latency.note_frame_submitted(submit->frame_sequence, steady_now_ns());

    // Fast zero-blit bypass when FG is disabled: avoid ring allocation & full-res GPU copy.
    if (!session->config.enabled) {
        session->has_prev = false;
        session->needs_reset = true;
        session->passthrough_frames.fetch_add(1, std::memory_order_relaxed);
        out_result->generated = false;
        out_result->completion_event = submit->producer_event;
        out_result->completion_value = submit->producer_event_val;
        out_result->recommended_half_period_ns = static_cast<std::int64_t>(session->ema_period_ns * 0.5);
        return true;
    }

    if (!session->ensure_ring_locked(src)) return false;
    std::uint32_t slot = session->next_slot;
    bool picked = false;
    for (std::uint32_t step = 0; step < fgmetal_dxmt_session::kRingSize; ++step) {
        const std::uint32_t cand = (session->next_slot + step) % fgmetal_dxmt_session::kRingSize;
        if (session->has_prev && cand == session->prev_slot) continue;
        if (!session->slot_fg_completion[cand] || session->slot_fg_completion[cand]->is_complete()) {
            slot = cand; picked = true; break;
        }
    }
    if (!picked && session->has_prev && slot == session->prev_slot) {
        slot = (slot + 1u) % fgmetal_dxmt_session::kRingSize;
    }
    session->next_slot = (slot + 1u) % fgmetal_dxmt_session::kRingSize;

    const std::uint64_t copy_val = session->next_copy_val++;
    @autoreleasepool {
        id<MTLCommandBuffer> cb = [session->copy_queue commandBuffer];
        if (!cb) return false;
        if (prod_ev && submit->producer_event_val > 0) [cb encodeWaitForEvent:prod_ev value:submit->producer_event_val];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        if (!blit) return false;
        [blit copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(src.width, src.height, 1) toTexture:session->ring_views[slot]
             destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
        [cb encodeSignalEvent:session->copy_event value:copy_val];
        [cb commit];
    }

    session->ring_seq[slot] = submit->frame_sequence;
    session->ring_ts[slot] = ts_ns;

    if (!session->has_prev || submit->reset_history) {
        session->prev_slot = slot;
        session->has_prev = true;
        session->needs_reset = true;
        session->passthrough_frames.fetch_add(1, std::memory_order_relaxed);
        out_result->generated = false;
        out_result->completion_event = (__bridge void*)session->copy_event;
        out_result->completion_value = copy_val;
        out_result->recommended_half_period_ns = static_cast<std::int64_t>(session->ema_period_ns * 0.5);
        return true;
    }

    id<MTLTexture> prev_tex = session->ring[session->prev_slot], curr_tex = session->ring[slot];
    const auto cs = classify_cs(session->pixel_format);
    const auto meta = classify_meta(session->pixel_format);
    auto w_prev = session->fg_device.wrap_texture(prev_tex, cs, framegen::AlphaMode::opaque, (__bridge const void*)prev_tex);
    auto w_curr = session->fg_device.wrap_texture(curr_tex, cs, framegen::AlphaMode::opaque, (__bridge const void*)curr_tex);
    auto dep = session->fg_device.make_event_dependency(framegen::metal::EventPoint{session->copy_event, copy_val});
    if (!w_prev || !w_curr || !dep) { session->prev_slot = slot; session->has_prev = true; return false; }

    const std::uint64_t prev_seq = session->ring_seq[session->prev_slot];
    const std::uint64_t min_next = (prev_seq < std::numeric_limits<std::uint64_t>::max()) ? (prev_seq + 1u) : prev_seq;
    const std::uint64_t seq_b = std::max(submit->frame_sequence, min_next);
    const std::int64_t ts_a = session->ring_ts[session->prev_slot];
    const std::int64_t dur = std::clamp<std::int64_t>(ts_ns - ts_a, 1'000'000LL, 250'000'000LL);

    framegen::FrameSubmission sub{};
    sub.previous.texture = std::move(*w_prev);
    sub.previous.timing = {prev_seq, ts_a, 1, dur, framegen::unknown_timestamp_ns, framegen::unknown_timestamp_ns};
    sub.previous.color_metadata = meta;
    sub.current.texture = std::move(*w_curr);
    sub.current.timing = {seq_b, ts_ns, 1, dur, framegen::unknown_timestamp_ns, framegen::unknown_timestamp_ns};
    sub.current.color_metadata = meta;
    sub.interpolation = 0.5f;
    sub.reset_history = session->needs_reset;
    sub.gpu_dependencies.push_back(std::move(*dep));
    sub.hud_options.mode = session->config.hud_protection ? framegen::HudMode::automatic_protection
                                                          : framegen::HudMode::no_hud_knowledge;

    const std::uint32_t prev_slot_used = session->prev_slot;
    auto gen_res = session->generator->submit(sub);
    session->prev_slot = slot;
    session->has_prev = true;
    session->ring_seq[slot] = seq_b;
    if (!gen_res) { session->needs_reset = true; return false; }
    session->needs_reset = false;
    session->slot_fg_completion[prev_slot_used] = gen_res->completion;
    session->slot_fg_completion[slot] = gen_res->completion;

    auto ev = session->fg_device.event_point(*gen_res->completion);
    id<MTLTexture> m_tex = session->fg_device.native_texture(gen_res->texture);
    if (!m_tex || !ev) return false;
    const std::uint64_t gid = ++session->gen_cursor;
    const std::size_t gidx = static_cast<std::size_t>(gid % fgmetal_dxmt_session::kRingSize);
    session->in_flight_gens[gidx] = std::make_shared<framegen::GeneratedFrame>(std::move(*gen_res));
    session->in_flight_gen_ids[gidx] = gid;
    session->frames_generated.fetch_add(1, std::memory_order_relaxed);

    out_result->generated = true;
    out_result->interpolated_texture = (__bridge void*)m_tex;
    out_result->completion_event = (__bridge void*)ev->event;
    out_result->completion_value = ev->value;
    out_result->recommended_half_period_ns = static_cast<std::int64_t>(session->ema_period_ns * 0.5);
    return true;
}

void fgmetal_dxmt_note_gpu_complete(fgmetal_dxmt_session_t* session, uint64_t frame_sequence,
                                    int64_t gpu_start_ns, int64_t gpu_end_ns) {
    if (!session) return;
    std::int64_t fg_ns = 0;
    {
        std::lock_guard<std::mutex> lock(session->mutex);
        if (session->config.enabled) {
            // Scan all ring slots for the newest completed unreported generation (supports pipelining).
            std::uint64_t best_id = session->last_reported_gen_cursor;
            for (std::size_t i = 0; i < fgmetal_dxmt_session::kRingSize; ++i) {
                const std::uint64_t id = session->in_flight_gen_ids[i];
                const auto& g = session->in_flight_gens[i];
                if (id > best_id && g && g->completion) {
                    if (auto t = g->completion->gpu_execution_time_ns()) {
                        best_id = id;
                        fg_ns = static_cast<std::int64_t>(*t);
                    }
                }
            }
            if (best_id > session->last_reported_gen_cursor) {
                session->last_reported_gen_cursor = best_id;
            }
        }
    }
    session->low_latency.note_gpu_completed(frame_sequence, gpu_start_ns, gpu_end_ns, 0);
    if (fg_ns > 0) session->low_latency.note_fg_gpu_completed(fg_ns);
}

void fgmetal_dxmt_reset(fgmetal_dxmt_session_t* session) {
    if (!session) return;
    std::lock_guard<std::mutex> lock(session->mutex);
    session->reset_ring_locked();
    session->in_flight_gens = {};
    session->in_flight_gen_ids = {};
    session->gen_cursor = session->last_reported_gen_cursor = 0;
    session->last_ts_ns = 0;
    session->ema_period_ns = 16'666'667.0;
    session->low_latency.reset();
}

bool fgmetal_dxmt_get_stats(const fgmetal_dxmt_session_t* session, fgmetal_dxmt_stats_t* out_stats) {
    if (!session || !out_stats) return false;
    const auto tel = session->low_latency.telemetry();
    *out_stats = {
        session->frames_submitted.load(std::memory_order_relaxed),
        session->frames_generated.load(std::memory_order_relaxed),
        session->passthrough_frames.load(std::memory_order_relaxed),
        session->resize_resets.load(std::memory_order_relaxed),
        static_cast<double>(tel.gpu_frame_time_ema_ns) * 1e-6,
        static_cast<double>(tel.fg_gpu_time_ema_ns) * 1e-6,
        static_cast<double>(tel.estimated_render_queue_ns) * 1e-6,
        tel.effective_source_cap_hz,
    };
    return true;
}

} // extern "C"
