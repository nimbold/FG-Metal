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
#include <memory>
#include <mutex>

namespace {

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
    switch (fmt) {
        case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Unorm_sRGB:
            return framegen::ColorSpace::srgb;
        default:
            return framegen::ColorSpace::linear_srgb;
    }
}

framegen::FrameColorMetadata classify_meta(MTLPixelFormat fmt) noexcept {
    switch (fmt) {
        case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Unorm_sRGB:
            return {framegen::TransferFunction::srgb, framegen::DynamicRange::sdr};
        case MTLPixelFormatRGBA16Float:
        case MTLPixelFormatRGB10A2Unorm:
        case MTLPixelFormatBGR10A2Unorm:
            return {framegen::TransferFunction::linear, framegen::DynamicRange::hdr};
        default:
            return {framegen::TransferFunction::linear, framegen::DynamicRange::sdr};
    }
}

} // namespace

struct fgmetal_dxmt_session {
    static constexpr std::uint32_t kRingSize = 3;

    mutable std::mutex mutex;
    fgmetal_dxmt_config_t config{};
    __strong id<MTLDevice> device{nil};
    __strong id<MTLCommandQueue> copy_queue{nil};
    __strong id<MTLSharedEvent> copy_event{nil};
    std::uint64_t next_copy_val{1};

    // Private 3-slot capture ring guaranteeing immutable A/B texture identity.
    std::array<__strong id<MTLTexture>, kRingSize> ring{};
    std::array<__strong id<MTLTexture>, kRingSize> ring_views{};
    std::array<std::uint64_t, kRingSize> ring_seq{};
    std::array<std::int64_t, kRingSize> ring_ts{};
    std::uint32_t width{0};
    std::uint32_t height{0};
    MTLPixelFormat pixel_format{MTLPixelFormatInvalid};
    std::uint32_t next_slot{0};
    std::uint32_t prev_slot{0};
    bool has_prev{false};
    bool needs_reset{true};
    double ema_period_ns{16'666'667.0};

    framegen::metal::Device fg_device;
    std::unique_ptr<framegen::FrameGenerator> generator;
    // Retain up to 3 pipelined GeneratedFrames so overlapping GPU display reads
    // never cause premature OutputTexturePool slot reuse.
    std::array<std::shared_ptr<framegen::GeneratedFrame>, kRingSize> in_flight_gens{};
    std::uint32_t gen_cursor{0};
    framegen::pacing::LowLatencyController low_latency;

    std::atomic<std::uint64_t> frames_submitted{0};
    std::atomic<std::uint64_t> frames_generated{0};
    std::atomic<std::uint64_t> passthrough_frames{0};
    std::atomic<std::uint64_t> resize_resets{0};

    void sync_ll_locked() {
        framegen::pacing::LowLatencyConfig ll{};
        ll.mode = static_cast<framegen::pacing::LowLatencyMode>(
            std::min<std::uint32_t>(config.low_latency_mode, 2u));
        ll.fg_active = config.enabled && has_prev;
        ll.fg_multiplier = 2.0;
        ll.display_refresh_hz = (config.display_refresh_hz >= 30.0) ? config.display_refresh_hz : 60.0;
        ll.explicit_fps_cap = std::max(0.0, config.explicit_fps_cap);
        low_latency.set_config(ll);
    }

    void reset_ring_locked() {
        for (auto& t : ring) t = nil;
        for (auto& v : ring_views) v = nil;
        width = 0;
        height = 0;
        pixel_format = MTLPixelFormatInvalid;
        next_slot = 0;
        prev_slot = 0;
        has_prev = false;
        needs_reset = true;
    }

    bool ensure_ring_locked(id<MTLTexture> src) {
        if (!device || !src) return false;
        const std::uint32_t w = static_cast<std::uint32_t>(src.width);
        const std::uint32_t h = static_cast<std::uint32_t>(src.height);
        const MTLPixelFormat fmt = src.pixelFormat;
        if (w < 64u || h < 64u) return false;
        if (width == w && height == h && pixel_format == fmt && ring[0] != nil) return true;
        if (width != 0 || height != 0) resize_resets.fetch_add(1, std::memory_order_relaxed);
        reset_ring_locked();

        const MTLPixelFormat storage_fmt = storage_format_for_dxmt(fmt);
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:storage_fmt
                                                                                     width:w
                                                                                    height:h
                                                                                 mipmapped:NO];
        d.storageMode = MTLStorageModePrivate;
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
        for (std::uint32_t i = 0; i < kRingSize; ++i) {
            ring[i] = [device newTextureWithDescriptor:d];
            if (!ring[i]) {
                reset_ring_locked();
                return false;
            }
            ring_views[i] = (storage_fmt == fmt) ? ring[i] : [ring[i] newTextureViewWithPixelFormat:fmt];
            if (!ring_views[i]) {
                reset_ring_locked();
                return false;
            }
        }
        width = w;
        height = h;
        pixel_format = fmt;
        return true;
    }
};

extern "C" {

fgmetal_dxmt_session_t* fgmetal_dxmt_create(void* native_mtl_device,
                                            const fgmetal_dxmt_config_t* config) {
    if (!native_mtl_device) return nullptr;
    id<MTLDevice> dev = (__bridge id<MTLDevice>)native_mtl_device;
    auto* s = new fgmetal_dxmt_session();
    s->device = dev;
    s->copy_queue = [dev newCommandQueue];
    s->copy_event = [dev newSharedEvent];

    if (config) {
        s->config = *config;
    } else {
        s->config.enabled = true;
        s->config.use_metal4 = true;
        s->config.hud_protection = true;
        s->config.low_latency_mode = 1;
        s->config.display_refresh_hz = 60.0;
    }

    framegen::metal::FfxOptions opts{};
    opts.use_fused_postprocess = true;
    opts.use_metal4 = s->config.use_metal4;
    opts.use_zsad = s->config.use_zsad;
    auto dev_res = framegen::metal::Device::create_ffx(dev, opts);
    if (!dev_res) {
        delete s;
        return nullptr;
    }
    auto gen_res = framegen::FrameGenerator::create(dev_res->backend());
    if (!gen_res) {
        delete s;
        return nullptr;
    }
    s->fg_device = std::move(*dev_res);
    s->generator = std::make_unique<framegen::FrameGenerator>(std::move(*gen_res));
    s->sync_ll_locked();
    return s;
}

void fgmetal_dxmt_destroy(fgmetal_dxmt_session_t* session) {
    delete session;
}

void fgmetal_dxmt_update_config(fgmetal_dxmt_session_t* session,
                                const fgmetal_dxmt_config_t* config) {
    if (!session || !config) return;
    std::lock_guard<std::mutex> lock(session->mutex);
    const bool toggle_changed = (session->config.enabled != config->enabled);
    session->config = *config;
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
    session->low_latency.note_marker(
        frame_sequence, framegen::pacing::LatencyMarkerKind::simulation_start, steady_now_ns());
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
    if (!session->ensure_ring_locked(src)) return false;

    std::uint32_t slot = session->next_slot;
    session->next_slot = (slot + 1u) % fgmetal_dxmt_session::kRingSize;
    if (session->has_prev && slot == session->prev_slot) {
        slot = (slot + 1u) % fgmetal_dxmt_session::kRingSize;
        session->next_slot = (slot + 1u) % fgmetal_dxmt_session::kRingSize;
    }

    const std::int64_t now_ns = (submit->timestamp_ns > 0) ? submit->timestamp_ns : steady_now_ns();
    const std::uint64_t copy_val = session->next_copy_val++;

    // Async GPU copy backbuffer -> private immutable ring slot (zero CPU readback).
    @autoreleasepool {
        id<MTLCommandBuffer> cb = [session->copy_queue commandBuffer];
        if (prod_ev && submit->producer_event_val > 0) {
            [cb encodeWaitForEvent:prod_ev value:submit->producer_event_val];
        }
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:src
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(src.width, src.height, 1)
                    toTexture:session->ring_views[slot]
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
        [cb encodeSignalEvent:session->copy_event value:copy_val];
        [cb commit];
    }

    std::int64_t ts_ns = now_ns;
    if (session->has_prev && ts_ns <= session->ring_ts[session->prev_slot]) {
        ts_ns = session->ring_ts[session->prev_slot] + 16'666'667LL;
    }
    if (session->has_prev) {
        const double dt = static_cast<double>(ts_ns - session->ring_ts[session->prev_slot]);
        if (dt > 2'000'000.0 && dt < 250'000'000.0) {
            session->ema_period_ns = 0.85 * session->ema_period_ns + 0.15 * dt;
        }
    }
    session->ring_seq[slot] = submit->frame_sequence;
    session->ring_ts[slot] = ts_ns;
    session->frames_submitted.fetch_add(1, std::memory_order_relaxed);
    session->low_latency.note_frame_submitted(submit->frame_sequence, steady_now_ns());

    if (!session->config.enabled || !session->has_prev || submit->reset_history) {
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

    id<MTLTexture> prev_tex = session->ring[session->prev_slot];
    id<MTLTexture> curr_tex = session->ring[slot];
    const auto cs = classify_cs(session->pixel_format);
    const auto meta = classify_meta(session->pixel_format);

    auto w_prev = session->fg_device.wrap_texture(prev_tex, cs, framegen::AlphaMode::opaque, (__bridge const void*)prev_tex);
    auto w_curr = session->fg_device.wrap_texture(curr_tex, cs, framegen::AlphaMode::opaque, (__bridge const void*)curr_tex);
    auto dep = session->fg_device.make_event_dependency(framegen::metal::EventPoint{session->copy_event, copy_val});
    if (!w_prev || !w_curr || !dep) {
        session->prev_slot = slot;
        session->has_prev = true;
        return false;
    }

    const std::uint64_t seq_b = std::max(submit->frame_sequence, session->ring_seq[session->prev_slot] + 1u);
    const std::int64_t ts_a = session->ring_ts[session->prev_slot];
    const std::int64_t dur = std::clamp<std::int64_t>(ts_ns - ts_a, 1'000'000LL, 250'000'000LL);

    framegen::FrameSubmission sub{};
    sub.previous.texture = std::move(*w_prev);
    sub.previous.timing.sequence = session->ring_seq[session->prev_slot];
    sub.previous.timing.timestamp_ns = ts_a;
    sub.previous.timing.clock_domain = 1;
    sub.previous.timing.duration_ns = dur;
    sub.previous.color_metadata = meta;

    sub.current.texture = std::move(*w_curr);
    sub.current.timing.sequence = seq_b;
    sub.current.timing.timestamp_ns = ts_ns;
    sub.current.timing.clock_domain = 1;
    sub.current.timing.duration_ns = dur;
    sub.current.color_metadata = meta;

    sub.interpolation = 0.5f;
    sub.reset_history = session->needs_reset;
    sub.gpu_dependencies.push_back(std::move(*dep));
    sub.hud_options.mode = session->config.hud_protection
                               ? framegen::HudMode::automatic_protection
                               : framegen::HudMode::no_hud_knowledge;

    auto gen_res = session->generator->submit(sub);
    session->prev_slot = slot;
    session->has_prev = true;
    session->ring_seq[slot] = seq_b;
    if (!gen_res) {
        session->needs_reset = true;
        return false;
    }
    session->needs_reset = false;

    auto ev = session->fg_device.event_point(*gen_res->completion);
    id<MTLTexture> m_tex = session->fg_device.native_texture(gen_res->texture);
    session->in_flight_gens[session->gen_cursor % fgmetal_dxmt_session::kRingSize] =
        std::make_shared<framegen::GeneratedFrame>(std::move(*gen_res));
    session->gen_cursor++;
    session->frames_generated.fetch_add(1, std::memory_order_relaxed);

    out_result->generated = (m_tex != nil);
    out_result->interpolated_texture = (__bridge void*)m_tex;
    if (ev) {
        out_result->completion_event = (__bridge void*)ev->event;
        out_result->completion_value = ev->value;
    }
    out_result->recommended_half_period_ns = static_cast<std::int64_t>(session->ema_period_ns * 0.5);
    return out_result->generated;
}

void fgmetal_dxmt_note_gpu_complete(fgmetal_dxmt_session_t* session,
                                    uint64_t frame_sequence,
                                    int64_t gpu_start_ns,
                                    int64_t gpu_end_ns) {
    if (!session) return;
    std::int64_t fg_ns = 0;
    {
        std::lock_guard<std::mutex> lock(session->mutex);
        const std::uint32_t latest = (session->gen_cursor > 0)
                                         ? ((session->gen_cursor - 1u) % fgmetal_dxmt_session::kRingSize)
                                         : 0u;
        const auto& g = session->in_flight_gens[latest];
        if (g && g->completion) {
            if (auto t = g->completion->gpu_execution_time_ns()) {
                fg_ns = static_cast<std::int64_t>(*t);
            }
        }
    }
    session->low_latency.note_gpu_completed(frame_sequence, gpu_start_ns, gpu_end_ns, 0);
    if (fg_ns > 0) {
        session->low_latency.note_fg_gpu_completed(fg_ns);
    }
}

void fgmetal_dxmt_reset(fgmetal_dxmt_session_t* session) {
    if (!session) return;
    std::lock_guard<std::mutex> lock(session->mutex);
    session->reset_ring_locked();
    session->low_latency.reset();
}

bool fgmetal_dxmt_get_stats(const fgmetal_dxmt_session_t* session,
                            fgmetal_dxmt_stats_t* out_stats) {
    if (!session || !out_stats) return false;
    const auto tel = session->low_latency.telemetry();
    out_stats->frames_submitted = session->frames_submitted.load(std::memory_order_relaxed);
    out_stats->frames_generated = session->frames_generated.load(std::memory_order_relaxed);
    out_stats->passthrough_frames = session->passthrough_frames.load(std::memory_order_relaxed);
    out_stats->resize_resets = session->resize_resets.load(std::memory_order_relaxed);
    out_stats->gpu_frame_ms = static_cast<double>(tel.gpu_frame_time_ema_ns) * 1e-6;
    out_stats->fg_gpu_ms = static_cast<double>(tel.fg_gpu_time_ema_ns) * 1e-6;
    out_stats->queue_wait_ms = static_cast<double>(tel.estimated_render_queue_ns) * 1e-6;
    out_stats->effective_source_cap_hz = tel.effective_source_cap_hz;
    return true;
}

} // extern "C"
