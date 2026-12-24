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
    const CGDirectDisplayID main_id = CGMainDisplayID();
    std::size_t cur_pw = 0, cur_ph = 0;
    if (CGDisplayModeRef mode = CGDisplayCopyDisplayMode(main_id)) {
        hz = CGDisplayModeGetRefreshRate(mode);
        cur_pw = CGDisplayModeGetPixelWidth(mode);
        cur_ph = CGDisplayModeGetPixelHeight(mode);
        CGDisplayModeRelease(mode);
    }
    // Thread-safe CoreGraphics fallback for ProMotion VRR displays where the active mode reports 0.0 Hz.
    if (!(hz >= 30.0 && hz <= 480.0)) {
        if (CFArrayRef modes = CGDisplayCopyAllDisplayModes(main_id, nullptr)) {
            const CFIndex count = CFArrayGetCount(modes);
            double best = 0.0;
            for (CFIndex i = 0; i < count; ++i) {
                auto m = static_cast<CGDisplayModeRef>(const_cast<void*>(CFArrayGetValueAtIndex(modes, i)));
                if (!m) continue;
                if (cur_pw > 0 && cur_ph > 0 &&
                    (CGDisplayModeGetPixelWidth(m) != cur_pw || CGDisplayModeGetPixelHeight(m) != cur_ph)) continue;
                const double r = CGDisplayModeGetRefreshRate(m);
                if (r >= 30.0 && r <= 480.0 && r > best) best = r;
            }
            CFRelease(modes);
            hz = best;
        }
    }
    // Only touch AppKit NSScreen on the main thread to avoid Main Thread Checker violations.
    if (!(hz >= 30.0 && hz <= 480.0) && [NSThread isMainThread]) {
        @try {
            if (Class screen_cls = objc_getClass("NSScreen")) {
                id main_screen = reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(screen_cls, @selector(mainScreen));
                SEL sel = @selector(maximumFramesPerSecond);
                if (main_screen && [main_screen respondsToSelector:sel]) {
                    const NSInteger max_fps = reinterpret_cast<NSInteger (*)(id, SEL)>(objc_msgSend)(main_screen, sel);
                    if (max_fps >= 30 && max_fps <= 480) hz = static_cast<double>(max_fps);
                }
            }
        } @catch (...) {}
    }
    return (hz >= 30.0 && hz <= 480.0) ? hz : 60.0;
}

MetalDisplayPacer::MetalDisplayPacer() noexcept : refresh_hz_(query_main_display_refresh_hz()) {}

void MetalDisplayPacer::set_config(const pacing::VrrPacerConfig& cfg) noexcept {
    std::lock_guard lock(mutex_);
    config_ = cfg;
    settings_changed_.notify_all();
}
pacing::VrrPacerConfig MetalDisplayPacer::config() const noexcept {
    std::lock_guard lock(mutex_);
    return config_;
}
void MetalDisplayPacer::refresh_display_rate() noexcept {
    const double hz = query_main_display_refresh_hz();
    std::lock_guard lock(mutex_);
    refresh_hz_ = hz;
    settings_changed_.notify_all();
}
double MetalDisplayPacer::display_refresh_hz() const noexcept {
    std::lock_guard lock(mutex_);
    return refresh_hz_;
}

void MetalDisplayPacer::apply_sync_policy(CAMetalLayer* layer, bool game_requested_sync) const noexcept {
    if (!layer) return;
    pacing::VrrPacerConfig cfg{};
    { std::lock_guard lock(mutex_); cfg = config_; }
    const auto policy = pacing::effective_vsync_policy(cfg);
    BOOL want = policy == pacing::VSyncPolicy::force_on ? YES
              : policy == pacing::VSyncPolicy::force_off ? NO
              : (game_requested_sync ? YES : NO);
    @try {
        if (layer.displaySyncEnabled != want) layer.displaySyncEnabled = want;
    } @catch (...) {}
}

void MetalDisplayPacer::pace_before_next_drawable(CAMetalLayer* layer, double multiplier_scale) {
    if (!layer) return;
    const CGSize sz = layer.drawableSize;
    if (sz.width < 64.0 || sz.height < 64.0) return;

    std::lock_guard pacing_lock(pace_mutex_);
    std::unique_lock lock(mutex_);
    for (;;) {
        const double cap = pacing::effective_fps_cap(config_, refresh_hz_);
        const auto tail = std::min<std::int64_t>(std::max<std::int64_t>(config_.spin_margin_ns, 0), 2'000'000);
        auto preview = pacer_;
        const auto now = steady_now_ns();
        const auto deadline = preview.compute_wait_deadline_ns(now, cap, multiplier_scale);
        if (deadline <= now || deadline - now <= tail) {
            lock.unlock();
            pacer_.pace_now(cap, multiplier_scale, tail);
            break;
        }
        settings_changed_.wait_for(lock, std::chrono::nanoseconds(std::min<std::int64_t>(deadline - now - tail, 1'000'000'000)));
    }
    measured_fps_.store(pacer_.record_present_and_get_ema_fps(steady_now_ns(), multiplier_scale), std::memory_order_relaxed);
}

double MetalDisplayPacer::measured_fps() const noexcept { return measured_fps_.load(std::memory_order_relaxed); }

} // namespace framegen::metal
