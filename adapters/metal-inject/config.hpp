// SPDX-License-Identifier: Apache-2.0
#pragma once

#include "framegen/low_latency.hpp"

#include <cstdint>
#include <string>

namespace framegen::inject {

struct RuntimeConfig {
    bool enabled{true};
    bool hud_protection{true};
    bool use_metal4{true};
    bool use_zsad{false};
    bool hud_overlay{false};
    double multiplier{2.0};
    double explicit_fps_cap{0.0};
    pacing::LowLatencyMode low_latency{pacing::LowLatencyMode::on};
    std::uint32_t content_offset_x{0};
    std::uint32_t content_offset_y{0};
    std::uint32_t content_width{0};
    std::uint32_t content_height{0};
    std::string target_process_filter;
    std::string log_path;
};

/// Resolves current process executable basename (lowercased).
[[nodiscard]] std::string current_process_name();

/// Returns true if the current process should be hooked (automatically skips
/// Wine/macOS background helper processes unless explicitly matched).
[[nodiscard]] bool should_attach_current_process(const RuntimeConfig& cfg);

/// Loads configuration from `FGMETAL_*` environment variables and optional
/// `~/.config/fgmetal/profiles/<process>.json`.
[[nodiscard]] RuntimeConfig load_runtime_config();

/// Opens the configured diagnostic log path (called only after process attach).
void open_log_file(const std::string& path);

/// Writes a bounded diagnostic line to the configured log path (or stderr).
void log_message(const char* fmt, ...) __attribute__((format(printf, 1, 2)));

} // namespace framegen::inject
