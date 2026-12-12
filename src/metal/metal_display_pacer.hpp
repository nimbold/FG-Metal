// SPDX-License-Identifier: Apache-2.0
#pragma once

#ifndef __OBJC__
#error "metal_display_pacer.hpp must be included from Objective-C++"
#endif

#import <QuartzCore/CAMetalLayer.h>

#include "framegen/vrr_pacer.hpp"

#include <atomic>
#include <condition_variable>
#include <mutex>

namespace framegen::metal {

/// Queries the main display's refresh rate via CoreGraphics, falling back to
/// NSScreen.mainScreen.maximumFramesPerSecond on ProMotion/VRR displays (60 Hz default).
[[nodiscard]] double query_main_display_refresh_hz() noexcept;

/// macOS CAMetalLayer display-sync and nextDrawable VRR frame pacer.
class MetalDisplayPacer final {
public:
    MetalDisplayPacer() noexcept;

    void set_config(const pacing::VrrPacerConfig& cfg) noexcept;
    [[nodiscard]] pacing::VrrPacerConfig config() const noexcept;

    void refresh_display_rate() noexcept;
    [[nodiscard]] double display_refresh_hz() const noexcept;

    void apply_sync_policy(CAMetalLayer* layer, bool game_requested_sync) const noexcept;
    void pace_before_next_drawable(CAMetalLayer* layer, double multiplier_scale = 1.0);

    [[nodiscard]] double measured_fps() const noexcept;

private:
    mutable std::mutex mutex_{};
    pacing::VrrPacerConfig config_{};
    std::mutex pace_mutex_{};
    std::condition_variable settings_changed_;
    pacing::VrrFramePacer pacer_{};
    double refresh_hz_{60.0};
    std::atomic<double> measured_fps_{0.0};
};

} // namespace framegen::metal
