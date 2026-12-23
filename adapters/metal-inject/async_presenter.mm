// SPDX-License-Identifier: Apache-2.0
#import "async_presenter.hpp"

#import <Foundation/Foundation.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/QuartzCore.h>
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
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <memory>
#include <mutex>
#include <sstream>
#include <string>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace framegen::inject {

namespace {

thread_local bool t_in_internal_hook = false;

std::int64_t steady_now_ns() noexcept {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

std::int64_t media_time_offset_ns() noexcept {
    static const std::int64_t offset = []() {
        const std::int64_t steady = steady_now_ns();
        const std::int64_t media = static_cast<std::int64_t>(CACurrentMediaTime() * 1e9);
        return steady - media;
    }();
    return offset;
}

std::int64_t media_sec_to_steady_ns(double sec) noexcept {
    if (!(sec > 0.0) || !std::isfinite(sec)) return 0;
    return static_cast<std::int64_t>(sec * 1e9) + media_time_offset_ns();
}

MTLPixelFormat storage_format_for_capture(MTLPixelFormat fmt) noexcept {
    if (fmt == MTLPixelFormatBGRA8Unorm_sRGB) return MTLPixelFormatBGRA8Unorm;
    if (fmt == MTLPixelFormatRGBA8Unorm_sRGB) return MTLPixelFormatRGBA8Unorm;
    return fmt;
}

void classify_metal_format(MTLPixelFormat fmt,
                           ColorSpace& out_cs,
                           AlphaMode& out_alpha,
                           FrameColorMetadata& out_meta,
                           bool& out_supported) noexcept {
    out_alpha = AlphaMode::opaque;
    out_supported = true;
    switch (fmt) {
        case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatRGBA8Unorm:
            out_cs = ColorSpace::linear_srgb;
            out_meta = {TransferFunction::linear, DynamicRange::sdr};
            break;
        case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Unorm_sRGB:
            out_cs = ColorSpace::srgb;
            out_meta = {TransferFunction::srgb, DynamicRange::sdr};
            break;
        case MTLPixelFormatRGB10A2Unorm:
        case MTLPixelFormatBGR10A2Unorm:
        case MTLPixelFormatRGBA16Float:
            out_cs = ColorSpace::linear_srgb;
            out_meta = {TransferFunction::linear, DynamicRange::hdr};
            break;
        default:
            out_cs = ColorSpace::unknown;
            out_meta = {};
            out_supported = false;
            break;
    }
}

NSString* const kPresentBlitShaderSource = @R"(
#include <metal_stdlib>
using namespace metal;

struct PresentOverlayUniforms {
    uint overlay_enabled;
    uint is_interpolated;
    uint is_metal4;
    uint low_latency_mode;
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex VertexOut fg_present_vs(uint vid [[vertex_id]]) {
    float2 pos[3] = {
        float2(-1.0, -1.0),
        float2( 3.0, -1.0),
        float2(-1.0,  3.0)
    };
    float2 uv[3] = {
        float2(0.0, 1.0),
        float2(2.0, 1.0),
        float2(0.0, -1.0)
    };
    VertexOut o;
    o.position = float4(pos[vid], 0.0, 1.0);
    o.uv = uv[vid];
    return o;
}

fragment float4 fg_present_fs(VertexOut in [[stage_in]],
                              texture2d<float> srcTex [[texture(0)]],
                              constant PresentOverlayUniforms& u [[buffer(0)]]) {
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    float4 col = srcTex.sample(s, in.uv);

    if (u.overlay_enabled != 0u) {
        float2 px = in.position.xy;
        // Minimal top-left GPU-only status pill (zero CPU font/AppKit overhead)
        if (px.x >= 14.0 && px.x <= 156.0 && px.y >= 14.0 && px.y <= 34.0) {
            float3 bg = float3(0.06, 0.08, 0.11);
            float2 d0 = px - float2(26.0, 24.0);
            float3 badge = (u.is_metal4 != 0u) ? float3(0.10, 0.88, 0.78) : float3(0.22, 0.68, 0.98);
            if (dot(d0, d0) <= 22.0) {
                col.rgb = mix(col.rgb, badge, 0.92);
            } else if (px.x >= 40.0 && px.x <= 92.0 && px.y >= 20.0 && px.y <= 28.0) {
                bool active_half = (u.is_interpolated != 0u) ? (px.x >= 66.0) : (px.x < 66.0);
                float3 bar = active_half ? float3(0.18, 0.92, 0.50) : float3(0.16, 0.24, 0.30);
                col.rgb = mix(col.rgb, bar, 0.90);
            } else if (px.x >= 102.0 && px.x <= 146.0 && px.y >= 20.0 && px.y <= 28.0) {
                float3 ll = (u.low_latency_mode == 2u) ? float3(1.00, 0.78, 0.18)
                          : (u.low_latency_mode == 1u) ? float3(0.95, 0.58, 0.15)
                                                       : float3(0.25, 0.28, 0.32);
                col.rgb = mix(col.rgb, ll, 0.90);
            } else {
                col.rgb = mix(col.rgb, bg, 0.76);
            }
        }
    }
    return col;
}
)";

struct PresentOverlayUniforms {
    std::uint32_t overlay_enabled{0};
    std::uint32_t is_interpolated{0};
    std::uint32_t is_metal4{0};
    std::uint32_t low_latency_mode{1};
};

double query_layer_refresh_hz(CAMetalLayer* layer) noexcept {
    Class nsScreenCls = objc_getClass("NSScreen");
    if (nsScreenCls) {
        id mainScreen = ((id(*)(id, SEL))objc_msgSend)(nsScreenCls, sel_registerName("mainScreen"));
        if (mainScreen && [mainScreen respondsToSelector:sel_registerName("maximumFramesPerSecond")]) {
            NSInteger fps = ((NSInteger(*)(id, SEL))objc_msgSend)(
                mainScreen, sel_registerName("maximumFramesPerSecond"));
            if (fps >= 30 && fps <= 240) {
                return static_cast<double>(fps);
            }
        }
    }
    (void)layer;
    return 60.0;
}

struct WeakLayerRef {
    __weak CAMetalLayer* layer{nil};
};

struct PendingDrawableRecord {
    __weak CAMetalLayer* layer{nil};
    CapturedDrawableInfo info{};
    std::uint64_t created_seq{0};
};

struct Mtl4CaptureSlot {
    __strong id<MTL4CommandBuffer> cb API_AVAILABLE(macos(26.0)) {nil};
    __strong id<MTL4CommandAllocator> alloc API_AVAILABLE(macos(26.0)) {nil};
    std::uint64_t signaled_value{0};
};

struct LayerSession {
    static constexpr std::uint32_t kCaptureRingSize = 3;
    static constexpr std::uint32_t kMtl4CaptureSlots = 8;

    mutable std::mutex mutex;
    __weak CAMetalLayer* owner_layer{nil};
    __strong id<MTLDevice> device{nil};
    __strong id<MTLCommandQueue> present_queue{nil};
    __strong id<MTLSharedEvent> capture_event{nil};
    __strong id<MTLSharedEvent> present_order_event{nil};

    std::uint64_t next_capture_value{1};
    std::uint64_t next_present_order_value{1};

    // Private GPU-resident capture ring (zero CPU readback).
    // `capture_ring_views` holds pixel-format views matching `pixel_format`
    // (critical when the swapchain is sRGB so Metal 3/4 blits match exact formats).
    std::array<__strong id<MTLTexture>, kCaptureRingSize> capture_ring{};
    std::array<__strong id<MTLTexture>, kCaptureRingSize> capture_ring_views{};
    std::array<std::uint64_t, kCaptureRingSize> slot_capture_val{};
    std::array<std::uint64_t, kCaptureRingSize> slot_sequence{};
    std::array<std::int64_t, kCaptureRingSize> slot_timestamp_ns{};
    std::uint32_t width{0};
    std::uint32_t height{0};
    MTLPixelFormat pixel_format{MTLPixelFormatInvalid};
    std::uint32_t next_slot{0};
    std::uint32_t prev_slot{0};
    bool has_prev_frame{false};
    bool needs_history_reset{true};
    std::atomic<std::uint64_t> sequence_counter{0};
    std::int64_t last_frame_ts_ns{0};
    double ema_source_period_sec{1.0 / 60.0};

    // Metal 4 capture slots (macOS 26+): independent CB + allocator + event fence per slot.
    std::array<Mtl4CaptureSlot, kMtl4CaptureSlots> mtl4_slots{};
    std::uint32_t mtl4_slot_cursor{0};
    __strong id<MTLResidencySet> mtl4_capture_residency API_AVAILABLE(macos(26.0)) {nil};
    std::unordered_set<const void*> mtl4_resident_ptrs;

    // Blit + HUD overlay pipeline (compiled lazily per pixelFormat)
    __strong id<MTLLibrary> blit_library{nil};
    __strong id<MTLRenderPipelineState> blit_pso{nil};
    MTLPixelFormat blit_pso_format{MTLPixelFormatInvalid};

    // Core FG-Metal device + generator
    metal::Device fg_device;
    std::unique_ptr<FrameGenerator> generator;
    bool generator_configured_metal4{true};
    bool generator_configured_zsad{false};
    std::uint32_t gen_crop_x{0}, gen_crop_y{0}, gen_crop_w{0}, gen_crop_h{0};

    // Low-latency queue-drain controller
    pacing::LowLatencyController low_latency;
    double refresh_hz{60.0};

    // Telemetry counters
    std::atomic<std::uint64_t> metal3_captures{0};
    std::atomic<std::uint64_t> metal4_captures{0};
    std::atomic<std::uint64_t> generated_submitted{0};
    std::atomic<std::uint64_t> generated_completed{0};
    std::atomic<std::uint64_t> source_presented{0};
    std::atomic<std::uint64_t> passthrough_frames{0};
    std::atomic<std::uint64_t> fail_open_frames{0};
    std::atomic<std::uint64_t> resize_resets{0};

    bool ensure_device_locked(id<MTLDevice> dev, const RuntimeConfig& cfg) {
        if (!dev) return false;
        if (device != dev) {
            device = dev;
            present_queue = [dev newCommandQueue];
            capture_event = [dev newSharedEvent];
            present_order_event = [dev newSharedEvent];
            blit_library = nil;
            blit_pso = nil;
            blit_pso_format = MTLPixelFormatInvalid;
            generator.reset();
            fg_device = metal::Device{};
            for (auto& s : mtl4_slots) s = Mtl4CaptureSlot{};
            reset_capture_ring_locked();
        }
        const bool need_rebuild =
            !generator ||
            generator_configured_metal4 != cfg.use_metal4 ||
            generator_configured_zsad != cfg.use_zsad ||
            gen_crop_x != cfg.content_offset_x ||
            gen_crop_y != cfg.content_offset_y ||
            gen_crop_w != cfg.content_width ||
            gen_crop_h != cfg.content_height;

        if (need_rebuild) {
            metal::FfxOptions opts{};
            opts.use_fused_postprocess = true;
            opts.use_metal4 = cfg.use_metal4;
            opts.use_zsad = cfg.use_zsad;
            opts.content_offset_x = cfg.content_offset_x;
            opts.content_offset_y = cfg.content_offset_y;
            opts.content_width = cfg.content_width;
            opts.content_height = cfg.content_height;
            auto dev_res = metal::Device::create_ffx(dev, opts);
            if (!dev_res.has_value()) {
                log_message("Device::create_ffx failed: %s", dev_res.error().message.c_str());
                return false;
            }
            auto gen_res = FrameGenerator::create(dev_res.value().backend());
            if (!gen_res.has_value()) {
                log_message("FrameGenerator::create failed: %s", gen_res.error().message.c_str());
                return false;
            }
            fg_device = std::move(dev_res.value());
            generator = std::make_unique<FrameGenerator>(std::move(gen_res.value()));
            generator_configured_metal4 = cfg.use_metal4;
            generator_configured_zsad = cfg.use_zsad;
            gen_crop_x = cfg.content_offset_x;
            gen_crop_y = cfg.content_offset_y;
            gen_crop_w = cfg.content_width;
            gen_crop_h = cfg.content_height;
            needs_history_reset = true;
        }
        return present_queue != nil && capture_event != nil && present_order_event != nil && generator != nullptr;
    }

    void reset_capture_ring_locked() {
        for (auto& t : capture_ring) t = nil;
        for (auto& v : capture_ring_views) v = nil;
        width = 0;
        height = 0;
        pixel_format = MTLPixelFormatInvalid;
        next_slot = 0;
        prev_slot = 0;
        has_prev_frame = false;
        needs_history_reset = true;
        if (@available(macOS 26.0, *)) {
            // Drop reference cleanly; in-flight Metal 4 capture CBs retain their own copy.
            mtl4_capture_residency = nil;
            mtl4_resident_ptrs.clear();
        }
    }

    bool ensure_capture_ring_locked(id<MTLTexture> sample_tex) {
        if (!device || !sample_tex) return false;
        const std::uint32_t w = static_cast<std::uint32_t>(sample_tex.width);
        const std::uint32_t h = static_cast<std::uint32_t>(sample_tex.height);
        const MTLPixelFormat fmt = sample_tex.pixelFormat;
        if (w < 64u || h < 64u) return false;

        if (width == w && height == h && pixel_format == fmt && capture_ring[0] != nil) {
            return true;
        }

        if (width != 0 || height != 0) {
            resize_resets.fetch_add(1, std::memory_order_relaxed);
        }
        reset_capture_ring_locked();

        const MTLPixelFormat storage_fmt = storage_format_for_capture(fmt);
        MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:storage_fmt
                                                                                      width:w
                                                                                     height:h
                                                                                  mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;

        for (std::uint32_t i = 0; i < kCaptureRingSize; ++i) {
            capture_ring[i] = [device newTextureWithDescriptor:td];
            if (!capture_ring[i]) {
                reset_capture_ring_locked();
                return false;
            }
            capture_ring_views[i] = (storage_fmt == fmt)
                                        ? capture_ring[i]
                                        : [capture_ring[i] newTextureViewWithPixelFormat:fmt];
            if (!capture_ring_views[i]) {
                reset_capture_ring_locked();
                return false;
            }
        }
        width = w;
        height = h;
        pixel_format = fmt;
        return true;
    }

    bool ensure_blit_pso_locked(MTLPixelFormat fmt) {
        if (!device) return false;
        if (blit_pso && blit_pso_format == fmt) return true;
        NSError* err = nil;
        if (!blit_library) {
            blit_library = [device newLibraryWithSource:kPresentBlitShaderSource options:nil error:&err];
            if (!blit_library) {
                log_message("present blit shader compile failed: %s",
                            err ? err.localizedDescription.UTF8String : "unknown");
                return false;
            }
        }
        id<MTLFunction> vs = [blit_library newFunctionWithName:@"fg_present_vs"];
        id<MTLFunction> fs = [blit_library newFunctionWithName:@"fg_present_fs"];
        MTLRenderPipelineDescriptor* p = [[MTLRenderPipelineDescriptor alloc] init];
        p.vertexFunction = vs;
        p.fragmentFunction = fs;
        p.colorAttachments[0].pixelFormat = fmt;
        blit_pso = [device newRenderPipelineStateWithDescriptor:p error:&err];
        if (!blit_pso) {
            log_message("present blit PSO creation failed: %s",
                        err ? err.localizedDescription.UTF8String : "unknown");
            return false;
        }
        blit_pso_format = fmt;
        return true;
    }

    bool ensure_mtl4_capture_locked(id<MTLTexture> drawable_tex) API_AVAILABLE(macos(26.0)) {
        if (!device || !drawable_tex) return false;
        if (!mtl4_slots[0].cb) {
            if (![device respondsToSelector:@selector(newCommandBuffer)] ||
                ![device respondsToSelector:@selector(newCommandAllocator)]) {
                return false;
            }
            for (auto& s : mtl4_slots) {
                s.cb = [device newCommandBuffer];
                s.alloc = [device newCommandAllocator];
                s.signaled_value = 0;
                if (!s.cb || !s.alloc) return false;
            }
        }
        if (!mtl4_capture_residency) {
            MTLResidencySetDescriptor* rsd = [[MTLResidencySetDescriptor alloc] init];
            rsd.initialCapacity = kCaptureRingSize * 2 + 8;
            NSError* err = nil;
            mtl4_capture_residency = [device newResidencySetWithDescriptor:rsd error:&err];
            if (!mtl4_capture_residency) return false;
            mtl4_resident_ptrs.clear();
            for (std::uint32_t i = 0; i < kCaptureRingSize; ++i) {
                if (capture_ring[i]) {
                    [mtl4_capture_residency addAllocation:capture_ring[i]];
                    mtl4_resident_ptrs.insert((__bridge const void*)capture_ring[i]);
                }
                if (capture_ring_views[i] && capture_ring_views[i] != capture_ring[i]) {
                    [mtl4_capture_residency addAllocation:capture_ring_views[i]];
                    mtl4_resident_ptrs.insert((__bridge const void*)capture_ring_views[i]);
                }
            }
            [mtl4_capture_residency commit];
        }
        const void* tex_ptr = (__bridge const void*)drawable_tex;
        if (mtl4_resident_ptrs.find(tex_ptr) == mtl4_resident_ptrs.end()) {
            // Adding an allocation never evicts existing in-flight allocations.
            [mtl4_capture_residency addAllocation:drawable_tex];
            [mtl4_capture_residency commit];
            mtl4_resident_ptrs.insert(tex_ptr);
        }
        return mtl4_slots[0].cb != nil && mtl4_capture_residency != nil;
    }

    void sync_low_latency_config_locked(const RuntimeConfig& cfg, bool fg_active_now) {
        pacing::LowLatencyConfig ll{};
        ll.mode = cfg.low_latency;
        ll.fg_active = fg_active_now;
        ll.fg_multiplier = std::max(1.5, cfg.multiplier);
        ll.display_refresh_hz = refresh_hz;
        ll.explicit_fps_cap = cfg.explicit_fps_cap;
        low_latency.set_config(ll);
    }
};

} // namespace

InternalHookGuard::InternalHookGuard() noexcept : previous(t_in_internal_hook) {
    t_in_internal_hook = true;
}

InternalHookGuard::~InternalHookGuard() noexcept {
    t_in_internal_hook = previous;
}

bool InternalHookGuard::active() noexcept {
    return t_in_internal_hook;
}

struct InjectRuntime::Impl {
    mutable std::mutex config_mutex;
    RuntimeConfig config{};

    mutable std::mutex state_mutex;
    std::unordered_map<const void*, std::shared_ptr<LayerSession>> sessions;
    std::unordered_map<const void*, WeakLayerRef> texture_to_layer;
    std::unordered_map<const void*, WeakLayerRef> drawable_to_layer;
    std::unordered_map<const void*, PendingDrawableRecord> pending_captures;
    std::uint64_t pending_seq{0};

    // Shared memory bridge for adapters/wine-reflex/
    int shm_fd{-1};
    std::string shm_name;
    FgMetalReflexShm* shm{nullptr};
    std::uint64_t shm_marker_read_seq{0};
    std::uint64_t shm_last_sleep_gen{0};

    void prune_dead_entries_locked() {
        for (auto it = sessions.begin(); it != sessions.end();) {
            if (it->second->owner_layer == nil) it = sessions.erase(it);
            else ++it;
        }
        for (auto it = texture_to_layer.begin(); it != texture_to_layer.end();) {
            if (it->second.layer == nil) it = texture_to_layer.erase(it);
            else ++it;
        }
        for (auto it = drawable_to_layer.begin(); it != drawable_to_layer.end();) {
            if (it->second.layer == nil) it = drawable_to_layer.erase(it);
            else ++it;
        }
        for (auto it = pending_captures.begin(); it != pending_captures.end();) {
            if (it->second.layer == nil || (pending_seq > 64 && it->second.created_seq + 64 < pending_seq)) {
                it = pending_captures.erase(it);
            } else {
                ++it;
            }
        }
    }

    void init_reflex_shm() {
        char name_buf[64]{};
        fgmetal_reflex_shm_name(static_cast<int>(getpid()), name_buf, sizeof(name_buf));
        shm_name = name_buf;
        shm_fd = shm_open(shm_name.c_str(), O_CREAT | O_RDWR, 0600);
        if (shm_fd < 0) return;
        if (ftruncate(shm_fd, static_cast<off_t>(sizeof(FgMetalReflexShm))) != 0) {
            close(shm_fd);
            shm_fd = -1;
            return;
        }
        void* p = mmap(nullptr, sizeof(FgMetalReflexShm), PROT_READ | PROT_WRITE, MAP_SHARED, shm_fd, 0);
        if (p == MAP_FAILED) {
            close(shm_fd);
            shm_fd = -1;
            return;
        }
        shm = static_cast<FgMetalReflexShm*>(p);
        std::memset(shm, 0, sizeof(FgMetalReflexShm));
        shm->version = FGMETAL_REFLEX_SHM_VERSION;
        shm->host_pid = static_cast<std::uint32_t>(getpid());
        shm->sleep_mode.store(static_cast<std::uint32_t>(config.low_latency), std::memory_order_relaxed);
        shm->magic.store(FGMETAL_REFLEX_SHM_MAGIC, std::memory_order_release);
    }

    void close_reflex_shm() {
        if (shm) {
            munmap(shm, sizeof(FgMetalReflexShm));
            shm = nullptr;
        }
        if (shm_fd >= 0) {
            close(shm_fd);
            shm_fd = -1;
        }
        if (!shm_name.empty()) {
            shm_unlink(shm_name.c_str());
            shm_name.clear();
        }
    }

    void poll_and_publish_reflex_shm(LayerSession& session, RuntimeConfig& cfg) {
        if (!shm || shm->magic.load(std::memory_order_acquire) != FGMETAL_REFLEX_SHM_MAGIC) return;

        // 1. Drain new game Reflex markers with seqlock post-read validation
        //    so ring overflow during heavy hitches can never feed torn entries.
        const std::uint64_t write_seq = shm->marker_write_seq.load(std::memory_order_acquire);
        if (write_seq > shm_marker_read_seq) {
            const std::uint64_t start = (write_seq - shm_marker_read_seq >= FGMETAL_REFLEX_MARKER_RING)
                                            ? (write_seq - (FGMETAL_REFLEX_MARKER_RING - 1u))
                                            : shm_marker_read_seq;
            for (std::uint64_t seq = start; seq < write_seq; ++seq) {
                const FgMetalReflexMarkerEntry local = shm->markers[seq % FGMETAL_REFLEX_MARKER_RING];
                std::atomic_thread_fence(std::memory_order_acquire);
                const std::uint64_t verify_seq = shm->marker_write_seq.load(std::memory_order_acquire);
                if (verify_seq - seq >= FGMETAL_REFLEX_MARKER_RING) {
                    // Writer lapped this slot while we copied it; discard torn sample.
                    continue;
                }
                if (local.kind <= FGMETAL_MARKER_FG_INTERPOLATED_PRESENT) {
                    session.low_latency.note_marker(
                        local.frame_id,
                        static_cast<pacing::LatencyMarkerKind>(local.kind),
                        local.timestamp_ns);
                }
            }
            shm_marker_read_seq = write_seq;
        }

        // 2. Honor game-side Reflex SetSleepMode toggles dynamically.
        const std::uint64_t gen = shm->sleep_mode_gen.load(std::memory_order_acquire);
        if (gen != shm_last_sleep_gen) {
            shm_last_sleep_gen = gen;
            const std::uint32_t m = std::min<std::uint32_t>(
                shm->sleep_mode.load(std::memory_order_relaxed), 2u);
            cfg.low_latency = static_cast<pacing::LowLatencyMode>(m);
            std::lock_guard<std::mutex> lock(config_mutex);
            config.low_latency = cfg.low_latency;
        }
        const std::uint32_t min_us = shm->min_interval_us.load(std::memory_order_relaxed);
        if (min_us > 0u && cfg.explicit_fps_cap <= 0.0) {
            cfg.explicit_fps_cap = 1e6 / static_cast<double>(min_us);
        }

        // 3. Publish live telemetry back to Wine Reflex GetLatency / Sleep.
        const auto tel = session.low_latency.telemetry();
        shm->fg_active.store(cfg.enabled ? 1u : 0u, std::memory_order_relaxed);
        shm->recommended_sleep_us.store(
            static_cast<std::uint32_t>(std::max<std::int64_t>(0, tel.last_sleep_ns / 1000)),
            std::memory_order_relaxed);
        shm->gpu_frame_time_us.store(
            static_cast<std::uint64_t>(std::max<std::int64_t>(0, tel.gpu_frame_time_ema_ns / 1000)),
            std::memory_order_relaxed);
        shm->fg_gpu_time_us.store(
            static_cast<std::uint64_t>(std::max<std::int64_t>(0, tel.fg_gpu_time_ema_ns / 1000)),
            std::memory_order_relaxed);
        shm->queue_wait_us.store(
            static_cast<std::uint64_t>(std::max<std::int64_t>(0, tel.estimated_render_queue_ns / 1000)),
            std::memory_order_relaxed);
        shm->sim_to_present_p50_us.store(
            static_cast<std::uint64_t>(std::max<std::int64_t>(0, tel.sim_to_present_p50_ns / 1000)),
            std::memory_order_relaxed);
        shm->frames_paced.store(tel.frames_paced, std::memory_order_relaxed);
    }

    std::shared_ptr<LayerSession> get_or_create_session(CAMetalLayer* layer) {
        if (!layer) return nullptr;
        const void* key = (__bridge const void*)layer;
        std::lock_guard<std::mutex> lock(state_mutex);
        auto it = sessions.find(key);
        if (it != sessions.end()) {
            // Guard against pointer-address reuse after a previous CAMetalLayer deallocated.
            if (it->second->owner_layer == layer) return it->second;
            sessions.erase(it);
        }
        prune_dead_entries_locked();
        auto sess = std::make_shared<LayerSession>();
        sess->owner_layer = layer;
        sess->refresh_hz = query_layer_refresh_hz(layer);
        sessions.emplace(key, sess);
        return sess;
    }

    std::shared_ptr<LayerSession> find_session(CAMetalLayer* layer) const {
        if (!layer) return nullptr;
        const void* key = (__bridge const void*)layer;
        std::lock_guard<std::mutex> lock(state_mutex);
        auto it = sessions.find(key);
        if (it != sessions.end() && it->second->owner_layer == layer) {
            return it->second;
        }
        return nullptr;
    }
};

InjectRuntime& InjectRuntime::shared() {
    static InjectRuntime instance;
    return instance;
}

InjectRuntime::~InjectRuntime() {
    shutdown();
}

void InjectRuntime::initialize(RuntimeConfig config) {
    if (!impl_) {
        impl_ = new Impl();
    }
    {
        std::lock_guard<std::mutex> lock(impl_->config_mutex);
        impl_->config = std::move(config);
    }
    impl_->init_reflex_shm();
}

void InjectRuntime::shutdown() {
    if (!impl_) return;
    impl_->close_reflex_shm();
    {
        std::lock_guard<std::mutex> lock(impl_->state_mutex);
        impl_->pending_captures.clear();
        impl_->texture_to_layer.clear();
        impl_->drawable_to_layer.clear();
        impl_->sessions.clear();
    }
    delete impl_;
    impl_ = nullptr;
}

RuntimeConfig InjectRuntime::config() const {
    if (!impl_) return {};
    std::lock_guard<std::mutex> lock(impl_->config_mutex);
    return impl_->config;
}

void InjectRuntime::set_enabled(bool enabled) {
    if (!impl_) return;
    {
        std::lock_guard<std::mutex> lock(impl_->config_mutex);
        impl_->config.enabled = enabled;
    }
    std::lock_guard<std::mutex> slock(impl_->state_mutex);
    for (auto& [_, sess] : impl_->sessions) {
        std::lock_guard<std::mutex> l(sess->mutex);
        sess->needs_history_reset = true;
    }
}

void InjectRuntime::set_low_latency_mode(pacing::LowLatencyMode mode) {
    if (!impl_) return;
    RuntimeConfig cfg;
    {
        std::lock_guard<std::mutex> lock(impl_->config_mutex);
        impl_->config.low_latency = mode;
        cfg = impl_->config;
    }
    std::lock_guard<std::mutex> slock(impl_->state_mutex);
    for (auto& [_, sess] : impl_->sessions) {
        std::lock_guard<std::mutex> l(sess->mutex);
        sess->sync_low_latency_config_locked(cfg, cfg.enabled);
    }
}

void InjectRuntime::set_hud_overlay(bool enabled) {
    if (!impl_) return;
    std::lock_guard<std::mutex> lock(impl_->config_mutex);
    impl_->config.hud_overlay = enabled;
}

void InjectRuntime::set_zsad(bool enabled) {
    if (!impl_) return;
    std::lock_guard<std::mutex> lock(impl_->config_mutex);
    impl_->config.use_zsad = enabled;
}

void InjectRuntime::set_explicit_fps_cap(double fps) {
    if (!impl_) return;
    std::lock_guard<std::mutex> lock(impl_->config_mutex);
    impl_->config.explicit_fps_cap = std::max(0.0, fps);
}

void InjectRuntime::set_hud_protection(bool enabled) {
    if (!impl_) return;
    std::lock_guard<std::mutex> lock(impl_->config_mutex);
    impl_->config.hud_protection = enabled;
}

void InjectRuntime::on_next_drawable_enter(CAMetalLayer* layer) {
    if (!impl_ || !layer) return;

    {
        InternalHookGuard guard;
        if (layer.framebufferOnly) {
            layer.framebufferOnly = NO;
        }
        if (layer.maximumDrawableCount < 3) {
            layer.maximumDrawableCount = 3;
        }
    }

    auto sess = impl_->get_or_create_session(layer);
    if (!sess) return;

    RuntimeConfig cfg = config();
    impl_->poll_and_publish_reflex_shm(*sess, cfg);
    {
        std::lock_guard<std::mutex> lock(sess->mutex);
        sess->sync_low_latency_config_locked(cfg, cfg.enabled && sess->has_prev_frame);
    }

    if (cfg.low_latency != pacing::LowLatencyMode::off) {
        sess->low_latency.sleep_before_frame_start();
    }
    const std::uint64_t next_seq = sess->sequence_counter.load(std::memory_order_relaxed) + 1u;
    sess->low_latency.note_marker(next_seq, pacing::LatencyMarkerKind::simulation_start, steady_now_ns());
}

void InjectRuntime::on_next_drawable_exit(CAMetalLayer* layer, id<CAMetalDrawable> drawable) {
    if (!impl_ || !layer || !drawable) return;
    id<MTLTexture> tex = drawable.texture;
    std::lock_guard<std::mutex> lock(impl_->state_mutex);
    if (impl_->texture_to_layer.size() > 256 || impl_->drawable_to_layer.size() > 256) {
        impl_->prune_dead_entries_locked();
    }
    impl_->drawable_to_layer[(__bridge const void*)drawable] = WeakLayerRef{layer};
    if (tex) {
        impl_->texture_to_layer[(__bridge const void*)tex] = WeakLayerRef{layer};
    }
}

void InjectRuntime::on_drawable_size_changed(CAMetalLayer* layer, CGSize new_size) {
    (void)new_size;
    if (!impl_ || !layer) return;
    auto sess = impl_->find_session(layer);
    if (!sess) return;
    std::lock_guard<std::mutex> lock(sess->mutex);
    sess->reset_capture_ring_locked();
    sess->resize_resets.fetch_add(1, std::memory_order_relaxed);
}

CAMetalLayer* InjectRuntime::layer_for_texture(id<MTLTexture> texture) {
    if (!impl_ || !texture) return nil;
    std::lock_guard<std::mutex> lock(impl_->state_mutex);
    auto it = impl_->texture_to_layer.find((__bridge const void*)texture);
    if (it == impl_->texture_to_layer.end()) return nil;
    CAMetalLayer* strong = it->second.layer;
    if (!strong) impl_->texture_to_layer.erase(it);
    return strong;
}

CAMetalLayer* InjectRuntime::layer_for_drawable(id<CAMetalDrawable> drawable) {
    if (!impl_ || !drawable) return nil;
    std::lock_guard<std::mutex> lock(impl_->state_mutex);
    auto it = impl_->drawable_to_layer.find((__bridge const void*)drawable);
    if (it == impl_->drawable_to_layer.end()) return nil;
    CAMetalLayer* strong = it->second.layer;
    if (!strong) impl_->drawable_to_layer.erase(it);
    return strong;
}

bool InjectRuntime::should_intercept_present(CAMetalLayer* layer, id<CAMetalDrawable> drawable) {
    if (!impl_ || !layer || !drawable) return false;
    RuntimeConfig cfg = config();
    if (!cfg.enabled) return false;
    id<MTLTexture> tex = drawable.texture;
    if (!tex) return false;
    auto sess = impl_->find_session(layer);
    if (!sess) return false;

    ColorSpace cs{};
    AlphaMode am{};
    FrameColorMetadata meta{};
    bool supported = false;
    classify_metal_format(tex.pixelFormat, cs, am, meta, supported);
    if (!supported) return false;

    std::lock_guard<std::mutex> lock(sess->mutex);
    return sess->has_prev_frame &&
           sess->width == static_cast<std::uint32_t>(tex.width) &&
           sess->height == static_cast<std::uint32_t>(tex.height) &&
           sess->pixel_format == tex.pixelFormat;
}

CapturedDrawableInfo InjectRuntime::capture_on_metal3_commit(CAMetalLayer* layer,
                                                             id<MTLCommandBuffer> cb,
                                                             id<CAMetalDrawable> drawable) {
    CapturedDrawableInfo out{};
    if (!impl_ || !layer || !cb || !drawable) return out;
    id<MTLTexture> src_tex = drawable.texture;
    if (!src_tex) return out;

    auto sess = impl_->get_or_create_session(layer);
    if (!sess) return out;
    RuntimeConfig cfg = config();

    id<MTLTexture> dst_view = nil;
    id<MTLSharedEvent> cap_ev = nil;
    std::uint64_t cap_val = 0;
    std::uint32_t slot = 0;
    std::uint64_t seq = 0;
    const std::int64_t submit_ns = steady_now_ns();

    {
        std::lock_guard<std::mutex> lock(sess->mutex);
        id<MTLDevice> dev = layer.device ? layer.device : src_tex.device;
        if (!sess->ensure_device_locked(dev, cfg) || !sess->ensure_capture_ring_locked(src_tex)) {
            return out;
        }
        slot = sess->next_slot;
        sess->next_slot = (sess->next_slot + 1u) % LayerSession::kCaptureRingSize;
        if (sess->has_prev_frame && slot == sess->prev_slot) {
            slot = (slot + 1u) % LayerSession::kCaptureRingSize;
            sess->next_slot = (slot + 1u) % LayerSession::kCaptureRingSize;
        }
        cap_val = sess->next_capture_value++;
        seq = sess->sequence_counter.fetch_add(1, std::memory_order_relaxed) + 1u;

        std::int64_t ts_ns = submit_ns;
        if (ts_ns <= sess->last_frame_ts_ns) {
            ts_ns = sess->last_frame_ts_ns + 1'000'000;
        }
        if (sess->last_frame_ts_ns > 0) {
            const double dt = static_cast<double>(ts_ns - sess->last_frame_ts_ns) * 1e-9;
            if (dt > 0.002 && dt < 0.25) {
                sess->ema_source_period_sec = 0.85 * sess->ema_source_period_sec + 0.15 * dt;
            }
        }
        sess->last_frame_ts_ns = ts_ns;
        sess->slot_capture_val[slot] = cap_val;
        sess->slot_sequence[slot] = seq;
        sess->slot_timestamp_ns[slot] = ts_ns;

        dst_view = sess->capture_ring_views[slot];
        cap_ev = sess->capture_event;
    }

    {
        InternalHookGuard guard;
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        if (!blit) return out;
        [blit copyFromTexture:src_tex
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(src_tex.width, src_tex.height, 1)
                    toTexture:dst_view
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
        [cb encodeSignalEvent:cap_ev value:cap_val];

        std::weak_ptr<LayerSession> weak_sess = sess;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
            if (auto s = weak_sess.lock()) {
                const std::int64_t gs = media_sec_to_steady_ns(completed.GPUStartTime);
                const std::int64_t ge = media_sec_to_steady_ns(completed.GPUEndTime);
                if (ge > gs && gs > 0) {
                    s->low_latency.note_gpu_completed(seq, gs, ge, 0);
                }
            }
        }];
    }

    sess->low_latency.note_frame_submitted(seq, submit_ns);
    sess->metal3_captures.fetch_add(1, std::memory_order_relaxed);

    out.slot = slot;
    out.capture_event_value = cap_val;
    out.submit_ns = submit_ns;
    out.is_metal4 = false;
    out.valid = true;
    return out;
}

CapturedDrawableInfo InjectRuntime::capture_on_metal4_signal_drawable(CAMetalLayer* layer,
                                                                      id<MTL4CommandQueue> queue4,
                                                                      id<CAMetalDrawable> drawable) {
    CapturedDrawableInfo out{};
    if (!impl_ || !layer || !queue4 || !drawable) return out;
    id<MTLTexture> src_tex = drawable.texture;
    if (!src_tex) return out;

    auto sess = impl_->get_or_create_session(layer);
    if (!sess) return out;
    RuntimeConfig cfg = config();

    id<MTLTexture> dst_view = nil;
    id<MTLSharedEvent> cap_ev = nil;
    id<MTL4CommandBuffer> cap_cb = nil;
    id<MTL4CommandAllocator> cap_alloc = nil;
    id<MTLResidencySet> cap_rs = nil;
    std::uint64_t cap_val = 0;
    std::uint32_t slot = 0;
    std::uint64_t seq = 0;
    bool will_intercept = false;
    const std::int64_t submit_ns = steady_now_ns();

    ColorSpace cs{};
    AlphaMode am{};
    FrameColorMetadata meta{};
    bool format_supported = false;
    classify_metal_format(src_tex.pixelFormat, cs, am, meta, format_supported);

    {
        std::lock_guard<std::mutex> lock(sess->mutex);
        id<MTLDevice> dev = layer.device ? layer.device : src_tex.device;
        if (!sess->ensure_device_locked(dev, cfg) ||
            !sess->ensure_capture_ring_locked(src_tex) ||
            !sess->ensure_mtl4_capture_locked(src_tex)) {
            return out;
        }

        // Select a Metal 4 capture slot whose prior GPU commit has ALREADY finished.
        // Never reset a live allocator while GPU commands from it are still executing!
        const std::uint64_t signaled = sess->capture_event.signaledValue;
        Mtl4CaptureSlot* chosen = nullptr;
        for (std::uint32_t step = 0; step < LayerSession::kMtl4CaptureSlots; ++step) {
            const std::uint32_t idx = (sess->mtl4_slot_cursor + step) % LayerSession::kMtl4CaptureSlots;
            if (signaled >= sess->mtl4_slots[idx].signaled_value) {
                chosen = &sess->mtl4_slots[idx];
                sess->mtl4_slot_cursor = (idx + 1u) % LayerSession::kMtl4CaptureSlots;
                break;
            }
        }
        if (!chosen) {
            // Extreme worst-case stall (>8 frames backed up on GPU): fail open cleanly
            // without corrupting live Metal 4 command memory or blocking the game thread.
            sess->fail_open_frames.fetch_add(1, std::memory_order_relaxed);
            return out;
        }

        will_intercept = cfg.enabled && format_supported && sess->has_prev_frame &&
                         sess->width == static_cast<std::uint32_t>(src_tex.width) &&
                         sess->height == static_cast<std::uint32_t>(src_tex.height) &&
                         sess->pixel_format == src_tex.pixelFormat;

        slot = sess->next_slot;
        sess->next_slot = (sess->next_slot + 1u) % LayerSession::kCaptureRingSize;
        if (sess->has_prev_frame && slot == sess->prev_slot) {
            slot = (slot + 1u) % LayerSession::kCaptureRingSize;
            sess->next_slot = (slot + 1u) % LayerSession::kCaptureRingSize;
        }
        cap_val = sess->next_capture_value++;
        chosen->signaled_value = cap_val;
        seq = sess->sequence_counter.fetch_add(1, std::memory_order_relaxed) + 1u;

        std::int64_t ts_ns = submit_ns;
        if (ts_ns <= sess->last_frame_ts_ns) {
            ts_ns = sess->last_frame_ts_ns + 1'000'000;
        }
        if (sess->last_frame_ts_ns > 0) {
            const double dt = static_cast<double>(ts_ns - sess->last_frame_ts_ns) * 1e-9;
            if (dt > 0.002 && dt < 0.25) {
                sess->ema_source_period_sec = 0.85 * sess->ema_source_period_sec + 0.15 * dt;
            }
        }
        sess->last_frame_ts_ns = ts_ns;
        sess->slot_capture_val[slot] = cap_val;
        sess->slot_sequence[slot] = seq;
        sess->slot_timestamp_ns[slot] = ts_ns;

        dst_view = sess->capture_ring_views[slot];
        cap_ev = sess->capture_event;
        cap_cb = chosen->cb;
        cap_alloc = chosen->alloc;
        cap_rs = sess->mtl4_capture_residency;
    }

    {
        InternalHookGuard guard;
        [cap_alloc reset];
        [cap_cb beginCommandBufferWithAllocator:cap_alloc];
        [cap_cb useResidencySet:cap_rs];
        id<MTL4ComputeCommandEncoder> comp = [cap_cb computeCommandEncoder];
        if (!comp) {
            [cap_cb endCommandBuffer];
            return out;
        }
        // Metal 4 inter-CB consumer barrier: strictly wait for the game's render/compute
        // passes committed earlier on `queue4` to finish writing `src_tex` before copying!
        [comp barrierAfterQueueStages:MTLStageAll
                         beforeStages:MTLStageBlit
                    visibilityOptions:MTL4VisibilityOptionDevice];
        [comp copyFromTexture:src_tex toTexture:dst_view];
        [comp endEncoding];
        [cap_cb endCommandBuffer];

        MTL4CommitOptions* opts = [[MTL4CommitOptions alloc] init];
        std::weak_ptr<LayerSession> weak_sess = sess;
        // Retain cap_rs and dst_view through GPU execution so a concurrent resize never
        // frees residency while this capture CB is still in flight.
        id<MTLResidencySet> keep_rs = cap_rs;
        id<MTLTexture> keep_dst = dst_view;
        [opts addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
            (void)keep_rs;
            (void)keep_dst;
            if (auto s = weak_sess.lock()) {
                const std::int64_t gs = media_sec_to_steady_ns(feedback.GPUStartTime);
                const std::int64_t ge = media_sec_to_steady_ns(feedback.GPUEndTime);
                if (ge > gs && gs > 0) {
                    s->low_latency.note_gpu_completed(seq, gs, ge, 0);
                }
            }
        }];
        id<MTL4CommandBuffer> cbs[1] = {cap_cb};
        [queue4 commit:cbs count:1 options:opts];
        [queue4 signalEvent:cap_ev value:cap_val];
    }

    sess->low_latency.note_frame_submitted(seq, submit_ns);
    sess->metal4_captures.fetch_add(1, std::memory_order_relaxed);

    out.slot = slot;
    out.capture_event_value = cap_val;
    out.submit_ns = submit_ns;
    out.is_metal4 = true;
    out.suppressed_signal_drawable = will_intercept;
    out.valid = true;
    return out;
}

void InjectRuntime::store_pending_drawable_capture(id<CAMetalDrawable> drawable,
                                                   CAMetalLayer* layer,
                                                   const CapturedDrawableInfo& info) {
    if (!impl_ || !drawable || !layer || !info.valid) return;
    std::lock_guard<std::mutex> lock(impl_->state_mutex);
    const std::uint64_t seq = ++impl_->pending_seq;
    if (impl_->pending_captures.size() > 64) {
        impl_->prune_dead_entries_locked();
    }
    impl_->pending_captures[(__bridge const void*)drawable] = PendingDrawableRecord{layer, info, seq};
}

bool InjectRuntime::take_pending_drawable_capture(id<CAMetalDrawable> drawable,
                                                  CAMetalLayer** out_layer,
                                                  CapturedDrawableInfo* out_info) {
    if (!impl_ || !drawable) return false;
    std::lock_guard<std::mutex> lock(impl_->state_mutex);
    auto it = impl_->pending_captures.find((__bridge const void*)drawable);
    if (it == impl_->pending_captures.end()) return false;
    CAMetalLayer* strong_layer = it->second.layer;
    CapturedDrawableInfo info = it->second.info;
    impl_->pending_captures.erase(it);
    if (!strong_layer) return false;
    if (out_layer) *out_layer = strong_layer;
    if (out_info) *out_info = info;
    return true;
}

void InjectRuntime::commit_passthrough_frame(CAMetalLayer* layer,
                                             id<CAMetalDrawable> drawable,
                                             const CapturedDrawableInfo& info) {
    (void)drawable;
    if (!impl_ || !layer || !info.valid) return;
    auto sess = impl_->find_session(layer);
    if (!sess) return;
    std::lock_guard<std::mutex> lock(sess->mutex);
    if (info.slot < LayerSession::kCaptureRingSize && sess->capture_ring[info.slot] != nil) {
        sess->prev_slot = info.slot;
        sess->has_prev_frame = true;
    }
    sess->passthrough_frames.fetch_add(1, std::memory_order_relaxed);
    sess->source_presented.fetch_add(1, std::memory_order_relaxed);
}

bool InjectRuntime::submit_and_present_async(CAMetalLayer* layer,
                                             id<CAMetalDrawable> drawable_B,
                                             const CapturedDrawableInfo& info,
                                             id<CAMetalDrawable> (^acquire_drawable)(CAMetalLayer*),
                                             PresentMode mode,
                                             double time_or_duration) {
    if (!impl_ || !layer || !drawable_B || !info.valid) return false;
    auto sess = impl_->find_session(layer);
    if (!sess) return false;

    RuntimeConfig cfg = config();
    id<MTLCommandQueue> pqueue = nil;
    id<MTLSharedEvent> cap_ev = nil;
    id<MTLSharedEvent> order_ev = nil;
    std::uint64_t order_val = 0;

    auto fail_open = [&](id<MTLCommandQueue> q, id<MTLSharedEvent> cev, std::uint64_t cval) {
        sess->fail_open_frames.fetch_add(1, std::memory_order_relaxed);
        if (!q) return;
        InternalHookGuard guard;
        @autoreleasepool {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            if (cev && cval > 0) {
                [cb encodeWaitForEvent:cev value:cval];
            }
            if (mode == PresentMode::at_time) {
                [cb presentDrawable:drawable_B atTime:time_or_duration];
            } else if (mode == PresentMode::after_minimum_duration) {
                [cb presentDrawable:drawable_B afterMinimumDuration:time_or_duration];
            } else {
                [cb presentDrawable:drawable_B];
            }
            [cb commit];
        }
        sess->source_presented.fetch_add(1, std::memory_order_relaxed);
    };

    std::shared_ptr<GeneratedFrame> gen_holder;
    id<MTLTexture> m_native_tex = nil;
    id<MTLTexture> b_capture_tex = nil;
    metal::EventPoint m_event{};
    double half_period_sec = 0.008;
    std::uint64_t b_seq = 0;
    id<MTLRenderPipelineState> blit_pso = nil;

    {
        std::unique_lock<std::mutex> lock(sess->mutex);
        pqueue = sess->present_queue;
        cap_ev = sess->capture_event;
        order_ev = sess->present_order_event;

        if (!cfg.enabled || !sess->has_prev_frame || !sess->generator ||
            info.slot >= LayerSession::kCaptureRingSize ||
            sess->prev_slot >= LayerSession::kCaptureRingSize ||
            sess->prev_slot == info.slot ||
            !sess->capture_ring[sess->prev_slot] ||
            !sess->capture_ring[info.slot]) {
            if (info.slot < LayerSession::kCaptureRingSize && sess->capture_ring[info.slot]) {
                sess->prev_slot = info.slot;
                sess->has_prev_frame = true;
            }
            lock.unlock();
            fail_open(pqueue, cap_ev, info.capture_event_value);
            return false;
        }

        id<MTLTexture> prev_tex = sess->capture_ring[sess->prev_slot];
        id<MTLTexture> curr_tex = sess->capture_ring[info.slot];
        b_capture_tex = sess->capture_ring_views[info.slot];

        // Classify using the swapchain's declared format (`sess->pixel_format`) so
        // sRGB transfer metadata is preserved faithfully even when storage is non-sRGB.
        ColorSpace cs{};
        AlphaMode am{};
        FrameColorMetadata meta{};
        bool supported = false;
        classify_metal_format(sess->pixel_format, cs, am, meta, supported);
        if (!supported) {
            sess->prev_slot = info.slot;
            sess->has_prev_frame = true;
            lock.unlock();
            fail_open(pqueue, cap_ev, info.capture_event_value);
            return false;
        }

        auto wrap_a = sess->fg_device.wrap_texture(prev_tex, cs, am, (__bridge const void*)prev_tex);
        auto wrap_b = sess->fg_device.wrap_texture(curr_tex, cs, am, (__bridge const void*)curr_tex);
        auto dep_res = sess->fg_device.make_event_dependency(
            metal::EventPoint{cap_ev, info.capture_event_value});
        if (!wrap_a.has_value() || !wrap_b.has_value() || !dep_res.has_value()) {
            sess->prev_slot = info.slot;
            sess->has_prev_frame = true;
            lock.unlock();
            fail_open(pqueue, cap_ev, info.capture_event_value);
            return false;
        }

        const std::uint64_t seq_a = sess->slot_sequence[sess->prev_slot];
        const std::uint64_t seq_b = sess->slot_sequence[info.slot];
        const std::int64_t ts_a = sess->slot_timestamp_ns[sess->prev_slot];
        std::int64_t ts_b = sess->slot_timestamp_ns[info.slot];
        if (ts_b <= ts_a) ts_b = ts_a + 16'666'667;
        const std::int64_t dur = std::clamp<std::int64_t>(ts_b - ts_a, 1'000'000, 250'000'000);
        b_seq = seq_b;

        FrameSubmission sub{};
        sub.previous.texture = std::move(wrap_a.value());
        sub.previous.timing.sequence = (seq_a < seq_b) ? seq_a : (seq_b > 0 ? seq_b - 1 : 0);
        sub.previous.timing.timestamp_ns = ts_a;
        sub.previous.timing.clock_domain = 1;
        sub.previous.timing.duration_ns = dur;
        sub.previous.color_metadata = meta;

        sub.current.texture = std::move(wrap_b.value());
        sub.current.timing.sequence = seq_b;
        sub.current.timing.timestamp_ns = ts_b;
        sub.current.timing.clock_domain = 1;
        sub.current.timing.duration_ns = dur;
        sub.current.color_metadata = meta;

        sub.interpolation = 0.5f;
        sub.reset_history = sess->needs_history_reset;
        sub.gpu_dependencies.push_back(std::move(dep_res.value()));
        sub.hud_options.mode = cfg.hud_protection
                                   ? HudMode::automatic_protection
                                   : HudMode::no_hud_knowledge;

        auto gen_res = sess->generator->submit(sub);
        sess->prev_slot = info.slot;
        sess->has_prev_frame = true;

        if (!gen_res.has_value()) {
            log_message("FrameGenerator::submit failed (fail-open): %s",
                        gen_res.error().message.c_str());
            sess->needs_history_reset = true;
            lock.unlock();
            fail_open(pqueue, cap_ev, info.capture_event_value);
            return false;
        }
        sess->needs_history_reset = false;

        auto ev_res = sess->fg_device.event_point(*gen_res.value().completion);
        if (!ev_res.has_value()) {
            lock.unlock();
            fail_open(pqueue, cap_ev, info.capture_event_value);
            return false;
        }

        m_native_tex = sess->fg_device.native_texture(gen_res.value().texture);
        m_event = std::move(ev_res.value());
        gen_holder = std::make_shared<GeneratedFrame>(std::move(gen_res.value()));
        order_val = sess->next_present_order_value++;

        half_period_sec = std::clamp(sess->ema_source_period_sec * 0.5 - 0.001, 0.003, 0.020);
        if (cfg.hud_overlay) {
            if (sess->ensure_blit_pso_locked(drawable_B.texture.pixelFormat)) {
                blit_pso = sess->blit_pso;
            }
        }
    }

    InternalHookGuard guard;
    @autoreleasepool {
        id<CAMetalDrawable> drawable_M = acquire_drawable ? acquire_drawable(layer) : [layer nextDrawable];
        if (!drawable_M || !drawable_M.texture || !m_native_tex ||
            drawable_M.texture.width != m_native_tex.width ||
            drawable_M.texture.height != m_native_tex.height) {
            fail_open(pqueue, cap_ev, info.capture_event_value);
            return false;
        }

        id<MTLCommandBuffer> cbM = [pqueue commandBuffer];
        [cbM encodeWaitForEvent:m_event.event value:m_event.value];

        const bool use_render_M =
            (cfg.hud_overlay && blit_pso != nil) ||
            (m_native_tex.pixelFormat != drawable_M.texture.pixelFormat &&
             storage_format_for_capture(drawable_M.texture.pixelFormat) != m_native_tex.pixelFormat);
        if (use_render_M && blit_pso != nil) {
            MTLRenderPassDescriptor* rpd = [MTLRenderPassDescriptor renderPassDescriptor];
            rpd.colorAttachments[0].texture = drawable_M.texture;
            rpd.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> ren = [cbM renderCommandEncoderWithDescriptor:rpd];
            PresentOverlayUniforms u{};
            u.overlay_enabled = cfg.hud_overlay ? 1u : 0u;
            u.is_interpolated = 1u;
            u.is_metal4 = (cfg.use_metal4 || info.is_metal4) ? 1u : 0u;
            u.low_latency_mode = static_cast<std::uint32_t>(cfg.low_latency);
            [ren setRenderPipelineState:blit_pso];
            id<MTLTexture> sample_src = (m_native_tex.pixelFormat == drawable_M.texture.pixelFormat)
                                            ? m_native_tex
                                            : [m_native_tex newTextureViewWithPixelFormat:drawable_M.texture.pixelFormat];
            [ren setFragmentTexture:(sample_src ? sample_src : m_native_tex) atIndex:0];
            [ren setFragmentBytes:&u length:sizeof(u) atIndex:0];
            [ren drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [ren endEncoding];
        } else {
            id<MTLBlitCommandEncoder> blit = [cbM blitCommandEncoder];
            id<MTLTexture> copy_src = (m_native_tex.pixelFormat == drawable_M.texture.pixelFormat)
                                          ? m_native_tex
                                          : [m_native_tex newTextureViewWithPixelFormat:drawable_M.texture.pixelFormat];
            [blit copyFromTexture:(copy_src ? copy_src : m_native_tex)
                      sourceSlice:0
                      sourceLevel:0
                     sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(m_native_tex.width, m_native_tex.height, 1)
                        toTexture:drawable_M.texture
                 destinationSlice:0
                 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
        }

        [cbM encodeSignalEvent:order_ev value:order_val];
        [cbM presentDrawable:drawable_M];

        std::weak_ptr<LayerSession> weak_sess = sess;
        [cbM addCompletedHandler:^(id<MTLCommandBuffer> completed) {
            (void)completed;
            if (auto s = weak_sess.lock()) {
                s->generated_completed.fetch_add(1, std::memory_order_relaxed);
                if (gen_holder && gen_holder->completion) {
                    if (auto fg_ns = gen_holder->completion->gpu_execution_time_ns()) {
                        // Record FG GPU time independently so game GPU & queue-wait EMAs
                        // are never polluted by asynchronous MetalFX completion times.
                        s->low_latency.note_fg_gpu_completed(static_cast<std::int64_t>(*fg_ns));
                    }
                }
            }
            (void)gen_holder;
        }];
        [cbM commit];
        sess->generated_submitted.fetch_add(1, std::memory_order_relaxed);

        id<MTLCommandBuffer> cbB = [pqueue commandBuffer];
        [cbB encodeWaitForEvent:order_ev value:order_val];
        [cbB encodeWaitForEvent:cap_ev value:info.capture_event_value];

        if (cfg.hud_overlay && blit_pso != nil && b_capture_tex != nil) {
            MTLRenderPassDescriptor* rpd = [MTLRenderPassDescriptor renderPassDescriptor];
            rpd.colorAttachments[0].texture = drawable_B.texture;
            rpd.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> ren = [cbB renderCommandEncoderWithDescriptor:rpd];
            PresentOverlayUniforms u{};
            u.overlay_enabled = 1u;
            u.is_interpolated = 0u;
            u.is_metal4 = (cfg.use_metal4 || info.is_metal4) ? 1u : 0u;
            u.low_latency_mode = static_cast<std::uint32_t>(cfg.low_latency);
            [ren setRenderPipelineState:blit_pso];
            [ren setFragmentTexture:b_capture_tex atIndex:0];
            [ren setFragmentBytes:&u length:sizeof(u) atIndex:0];
            [ren drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [ren endEncoding];
        }

        if (mode == PresentMode::at_time && time_or_duration > 0.0) {
            [cbB presentDrawable:drawable_B atTime:time_or_duration];
        } else {
            const double dur = (mode == PresentMode::after_minimum_duration && time_or_duration > half_period_sec)
                                   ? time_or_duration
                                   : half_period_sec;
            [cbB presentDrawable:drawable_B afterMinimumDuration:dur];
        }

        [drawable_B addPresentedHandler:^(id<MTLDrawable> presented) {
            if (auto s = weak_sess.lock()) {
                const std::int64_t pt = media_sec_to_steady_ns(presented.presentedTime);
                s->low_latency.note_frame_presented(b_seq, pt > 0 ? pt : steady_now_ns());
            }
        }];
        [cbB commit];
        sess->source_presented.fetch_add(1, std::memory_order_relaxed);
    }

    return true;
}

std::string InjectRuntime::handle_ipc_command(const std::string& command) {
    std::istringstream iss(command);
    std::string verb;
    iss >> verb;
    for (char& c : verb) {
        if (c >= 'a' && c <= 'z') c = static_cast<char>(c - ('a' - 'A'));
    }

    if (verb == "STATUS" || verb == "STATS" || verb == "PING") {
        return stats_json();
    }
    if (verb == "ON" || verb == "ENABLE") {
        set_enabled(true);
        return stats_json();
    }
    if (verb == "OFF" || verb == "DISABLE") {
        set_enabled(false);
        return stats_json();
    }
    if (verb == "TOGGLE") {
        set_enabled(!config().enabled);
        return stats_json();
    }
    if (verb == "LOW_LATENCY" || verb == "LOWLAT" || verb == "LL") {
        std::string arg;
        iss >> arg;
        if (arg == "0" || arg == "OFF" || arg == "off") {
            set_low_latency_mode(pacing::LowLatencyMode::off);
        } else if (arg == "2" || arg == "BOOST" || arg == "boost") {
            set_low_latency_mode(pacing::LowLatencyMode::on_plus_boost);
        } else {
            set_low_latency_mode(pacing::LowLatencyMode::on);
        }
        return stats_json();
    }
    if (verb == "OVERLAY") {
        std::string arg;
        iss >> arg;
        if (arg == "ON" || arg == "on" || arg == "1") {
            set_hud_overlay(true);
        } else if (arg == "OFF" || arg == "off" || arg == "0") {
            set_hud_overlay(false);
        } else {
            set_hud_overlay(!config().hud_overlay);
        }
        return stats_json();
    }
    if (verb == "ZSAD") {
        std::string arg;
        iss >> arg;
        set_zsad(arg == "ON" || arg == "on" || arg == "1");
        return stats_json();
    }
    if (verb == "HUD_PROTECT") {
        std::string arg;
        iss >> arg;
        set_hud_protection(!(arg == "OFF" || arg == "off" || arg == "0"));
        return stats_json();
    }
    if (verb == "FPS_CAP") {
        double fps = 0.0;
        if (iss >> fps) {
            set_explicit_fps_cap(fps);
        }
        return stats_json();
    }
    return "{\"error\":\"unknown_command\"}";
}

std::string InjectRuntime::stats_json() const {
    const RuntimeConfig cfg = config();
    std::uint64_t m3_cap = 0, m4_cap = 0, gen_sub = 0, gen_done = 0, src_pres = 0, pt = 0, fo = 0, rs = 0;
    std::size_t session_count = 0;
    pacing::LowLatencyTelemetry ll_tel{};
    bool has_ll = false;

    if (impl_) {
        std::lock_guard<std::mutex> lock(impl_->state_mutex);
        for (const auto& [_, s] : impl_->sessions) {
            if (s->owner_layer == nil) continue;
            ++session_count;
            m3_cap += s->metal3_captures.load(std::memory_order_relaxed);
            m4_cap += s->metal4_captures.load(std::memory_order_relaxed);
            gen_sub += s->generated_submitted.load(std::memory_order_relaxed);
            gen_done += s->generated_completed.load(std::memory_order_relaxed);
            src_pres += s->source_presented.load(std::memory_order_relaxed);
            pt += s->passthrough_frames.load(std::memory_order_relaxed);
            fo += s->fail_open_frames.load(std::memory_order_relaxed);
            rs += s->resize_resets.load(std::memory_order_relaxed);
            if (!has_ll) {
                ll_tel = s->low_latency.telemetry();
                has_ll = true;
            }
        }
    }

    char buf[1024];
    std::snprintf(
        buf, sizeof(buf),
        "{\"pid\":%d,\"process\":\"%s\",\"enabled\":%s,\"metal4_enabled\":%s,"
        "\"zsad\":%s,\"hud_protection\":%s,\"hud_overlay\":%s,"
        "\"low_latency_mode\":%u,\"sessions\":%zu,"
        "\"metal3_captures\":%llu,\"metal4_captures\":%llu,"
        "\"generated_submitted\":%llu,\"generated_completed\":%llu,"
        "\"source_presented\":%llu,\"passthrough_frames\":%llu,"
        "\"fail_open_frames\":%llu,\"resize_resets\":%llu,"
        "\"gpu_frame_ms\":%.3f,\"fg_gpu_ms\":%.3f,\"queue_wait_ms\":%.3f,"
        "\"sim_to_present_p50_ms\":%.3f,\"effective_source_cap_hz\":%.2f}",
        static_cast<int>(getpid()),
        current_process_name().c_str(),
        cfg.enabled ? "true" : "false",
        cfg.use_metal4 ? "true" : "false",
        cfg.use_zsad ? "true" : "false",
        cfg.hud_protection ? "true" : "false",
        cfg.hud_overlay ? "true" : "false",
        static_cast<unsigned>(cfg.low_latency),
        session_count,
        static_cast<unsigned long long>(m3_cap),
        static_cast<unsigned long long>(m4_cap),
        static_cast<unsigned long long>(gen_sub),
        static_cast<unsigned long long>(gen_done),
        static_cast<unsigned long long>(src_pres),
        static_cast<unsigned long long>(pt),
        static_cast<unsigned long long>(fo),
        static_cast<unsigned long long>(rs),
        static_cast<double>(ll_tel.gpu_frame_time_ema_ns) * 1e-6,
        static_cast<double>(ll_tel.fg_gpu_time_ema_ns) * 1e-6,
        static_cast<double>(ll_tel.estimated_render_queue_ns) * 1e-6,
        static_cast<double>(ll_tel.sim_to_present_p50_ns) * 1e-6,
        ll_tel.effective_source_cap_hz);
    return std::string(buf);
}

} // namespace framegen::inject
