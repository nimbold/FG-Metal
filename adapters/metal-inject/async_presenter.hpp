// SPDX-License-Identifier: Apache-2.0
#pragma once

#ifndef __OBJC__
#error "async_presenter.hpp must be included from Objective-C++"
#endif

#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include "config.hpp"

#include <cstdint>
#include <memory>
#include <mutex>
#include <string>

namespace framegen::inject {

enum class PresentMode : std::uint8_t {
    immediate = 0,
    at_time = 1,
    after_minimum_duration = 2,
};

struct CapturedDrawableInfo {
    std::uint32_t slot{0};
    std::uint64_t capture_event_value{0};
    std::int64_t submit_ns{0};
    bool is_metal4{false};
    bool suppressed_signal_drawable{false};
    bool valid{false};
};

/// Global runtime manager coordinating per-`CAMetalLayer` async frame-generation
/// sessions, `LowLatencyController` pacing, shared-memory Reflex telemetry, and
/// live IPC configuration changes.
class InjectRuntime final {
public:
    static InjectRuntime& shared();

    void initialize(RuntimeConfig config);
    void shutdown();

    [[nodiscard]] RuntimeConfig config() const;
    void set_enabled(bool enabled);
    void set_low_latency_mode(pacing::LowLatencyMode mode);
    void set_hud_overlay(bool enabled);
    void set_zsad(bool enabled);
    void set_explicit_fps_cap(double fps);
    void set_hud_protection(bool enabled);

    /// Invoked on entering `[CAMetalLayer nextDrawable]` (before calling original).
    void on_next_drawable_enter(CAMetalLayer* layer);

    /// Invoked on exiting `[CAMetalLayer nextDrawable]` with the returned drawable.
    void on_next_drawable_exit(CAMetalLayer* layer, id<CAMetalDrawable> drawable);

    /// Invoked immediately AFTER submitting a frame's present (when no drawable is held)
    /// to pace the start of the next frame cleanly before input sampling.
    void on_frame_present_complete(CAMetalLayer* layer, bool fg_active_now);

    /// Drains any pending decoupled async presentations on `layer` before a direct
    /// passthrough present so `ON -> OFF` transitions preserve strict display order.
    void drain_pending_before_passthrough(CAMetalLayer* layer);

    /// Invoked on `[CAMetalLayer setDrawableSize:]`.
    void on_drawable_size_changed(CAMetalLayer* layer, CGSize new_size);

    /// Looks up the `CAMetalLayer` that produced a drawable texture.
    CAMetalLayer* layer_for_texture(id<MTLTexture> texture);
    CAMetalLayer* layer_for_drawable(id<CAMetalDrawable> drawable);

    /// Metal 3: returns true if FG is ready to intercept `[cb presentDrawable:]`
    /// for `drawable` (i.e. enabled + matching prior frame A exists).
    [[nodiscard]] bool should_intercept_present(CAMetalLayer* layer, id<CAMetalDrawable> drawable);

    /// Metal 3: encodes a zero-CPU-copy GPU blit from `drawable.texture` into
    /// the layer's capture ring and signals the layer's `MTLSharedEvent` on `cb`.
    CapturedDrawableInfo capture_on_metal3_commit(CAMetalLayer* layer,
                                                  id<MTLCommandBuffer> cb,
                                                  id<CAMetalDrawable> drawable);

    /// Metal 4: encodes and commits a tiny 1-copy capture `MTL4CommandBuffer`
    /// on `queue4`, signals the layer's `MTLSharedEvent`, and attaches GPU
    /// feedback timing for `LowLatencyController`.
    /// Returns `{..., suppressed_signal_drawable = true}` when the caller
    /// should suppress `[queue4 signalDrawable:drawable]` so `present` can
    /// asynchronously schedule `D_M` followed by `drawable`.
    CapturedDrawableInfo capture_on_metal4_signal_drawable(CAMetalLayer* layer,
                                                           id<MTL4CommandQueue> queue4,
                                                           id<CAMetalDrawable> drawable)
        API_AVAILABLE(macos(26.0));

    /// Records a captured drawable awaiting `[drawable present]` (Case 2 / Metal 4).
    void store_pending_drawable_capture(id<CAMetalDrawable> drawable,
                                        CAMetalLayer* layer,
                                        const CapturedDrawableInfo& info);

    /// Consumes a previously captured drawable on `[drawable present*]`.
    bool take_pending_drawable_capture(id<CAMetalDrawable> drawable,
                                       CAMetalLayer** out_layer,
                                       CapturedDrawableInfo* out_info);

    /// Submits `M(A, B)` asynchronously to `FrameGenerator` and schedules
    /// `D_M -> drawable_B` purely on the GPU using `MTLSharedEvent` waits.
    /// Never blocks the calling thread on GPU completion.
    /// On any fail-open condition (nil drawable, backend error, size mismatch),
    /// presents `drawable_B` cleanly on `present_queue_` and returns false.
    bool submit_and_present_async(CAMetalLayer* layer,
                                  id<CAMetalDrawable> drawable_B,
                                  const CapturedDrawableInfo& info,
                                  id<CAMetalDrawable> (^acquire_drawable)(CAMetalLayer*),
                                  PresentMode mode,
                                  double time_or_duration);

    /// Records a passthrough presentation (FG off or first frame seeding A)
    /// so subsequent frames have frame `A` ready immediately.
    void commit_passthrough_frame(CAMetalLayer* layer,
                                  id<CAMetalDrawable> drawable,
                                  const CapturedDrawableInfo& info);

    /// Handles an IPC command from `IpcControlServer` (`STATUS`, `STATS`, `ON`,
    /// `OFF`, `LOW_LATENCY <0|1|2>`, `OVERLAY <ON|OFF>`, `ZSAD <ON|OFF>`, `FPS_CAP <N>`).
    [[nodiscard]] std::string handle_ipc_command(const std::string& command);

    /// Returns a JSON snapshot of runtime telemetry across active sessions.
    [[nodiscard]] std::string stats_json() const;

private:
    InjectRuntime() = default;
    ~InjectRuntime();

    struct Impl;
    std::shared_ptr<Impl> snapshot_impl() const noexcept;
    mutable std::mutex impl_mutex_;
    std::shared_ptr<Impl> impl_;
};

/// Thread-local reentrancy guard so internal `nextDrawable` / `commit` / `present`
/// calls made by `InjectRuntime` bypass all interposer hooks.
struct InternalHookGuard final {
    bool previous;
    InternalHookGuard() noexcept;
    ~InternalHookGuard() noexcept;
    static bool active() noexcept;
};

} // namespace framegen::inject
