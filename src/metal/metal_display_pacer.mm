// SPDX-License-Identifier: Apache-2.0
#import "metal_display_pacer.hpp"

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <algorithm>
#include <chrono>

namespace framegen::metal {
namespace {

std::int64_t steady_now_ns() noexcept {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

} // namespace

double query_main_display_refresh_hz() noexcept {
    double hz = 0.0;
    const CGDirectDisplayID display_id = CGMainDisplayID();
    if (CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display_id)) {
        hz = CGDisplayModeGetRefreshRate(mode);
        CGDisplayModeRelease(mode);
    }
    if (!(hz >= 30.0 && hz <= 480.0)) {
        Class screen_cls = objc_getClass("NSScreen");
        if (screen_cls) {
            id main_screen = reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(
                screen_cls, @selector(mainScreen));
            SEL max_fps_sel = @selector(maximumFramesPerSecond);
            if (main_screen && [main_screen respondsToSelector:max_fps_sel]) {
                const NSInteger max_fps = reinterpret_cast<NSInteger (*)(id, SEL)>(objc_msgSend)(
                    main_screen, max_fps_sel);
                if (max_fps >= 30 && max_fps <= 480) {
                    hz = static_cast<double>(max_fps);
                }
            }
        }
    }
    return (hz >= 30.0 && hz <= 480.0) ? hz : 60.0;
}

MetalDisplayPacer::MetalDisplayPacer() noexcept
    : refresh_hz_(query_main_display_refresh_hz()) {}

void MetalDisplayPacer::set_config(const pacing::VrrPacerConfig& cfg) noexcept {
    std::lock_guard<std::mutex> lock(mutex_);
    config_ = cfg;
    settings_changed_.notify_all();
}

pacing::VrrPacerConfig MetalDisplayPacer::config() const noexcept {
    std::lock_guard<std::mutex> lock(mutex_);
    return config_;
}

void MetalDisplayPacer::refresh_display_rate() noexcept {
    const double hz = query_main_display_refresh_hz();
    std::lock_guard<std::mutex> lock(mutex_);
    refresh_hz_ = hz;
    settings_changed_.notify_all();
}

double MetalDisplayPacer::display_refresh_hz() const noexcept {
    std::lock_guard<std::mutex> lock(mutex_);
    return refresh_hz_;
}

void MetalDisplayPacer::apply_sync_policy(CAMetalLayer* layer, bool game_requested_sync) const noexcept {
    if (!layer) return;
    pacing::VrrPacerConfig cfg{};
    {
        std::lock_guard<std::mutex> lock(mutex_);
        cfg = config_;
    }
    const auto policy = pacing::effective_vsync_policy(cfg);
    BOOL want = game_requested_sync ? YES : NO;
    if (policy == pacing::VSyncPolicy::force_on) want = YES;
    else if (policy == pacing::VSyncPolicy::force_off) want = NO;
    if (layer.displaySyncEnabled != want) {
        layer.displaySyncEnabled = want;
    }
}

void MetalDisplayPacer::pace_before_next_drawable(CAMetalLayer* layer, double multiplier_scale) {
    if (!layer) return;
    const CGSize sz = layer.drawableSize;
    if (sz.width < 64.0 || sz.height < 64.0) return;

    // Serialize the deadline and EMA together without blocking settings
    // updates while a drawable waits for its presentation slot.
    std::lock_guard<std::mutex> pacing_lock(pace_mutex_);
    std::unique_lock lock(mutex_);
    for (;;) {
        const double cap = pacing::effective_fps_cap(config_, refresh_hz_);
        const auto margin = std::max<std::int64_t>(config_.spin_margin_ns, 0);
        // Preview without consuming a slot. A settings update can cancel
        // even a very long sleep and recompute against the same last slot.
        auto preview = pacer_;
        const auto now = steady_now_ns();
        const auto deadline = preview.compute_wait_deadline_ns(now, cap, multiplier_scale);
        // Bound the non-interruptible tail even for an extreme spin setting.
        const auto tail = std::min<std::int64_t>(margin, 2'000'000);
        if (deadline <= now || deadline - now <= tail) {
            lock.unlock();
            pacer_.pace_now(cap, multiplier_scale, tail);
            break;
        }
        const auto sleep_ns = std::min<std::int64_t>(deadline - now - tail, 1'000'000'000);
        settings_changed_.wait_for(lock, std::chrono::nanoseconds(sleep_ns));
    }
    const double ema = pacer_.record_present_and_get_ema_fps(steady_now_ns(), multiplier_scale);
    measured_fps_.store(ema, std::memory_order_relaxed);
}

double MetalDisplayPacer::measured_fps() const noexcept {
    return measured_fps_.load(std::memory_order_relaxed);
}

} // namespace framegen::metal
