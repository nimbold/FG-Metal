// SPDX-License-Identifier: Apache-2.0
#include "config.hpp"

#include <algorithm>
#include <array>
#include <cctype>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fcntl.h>
#include <fstream>
#include <mach-o/dyld.h>
#include <mutex>
#include <string_view>
#include <sys/sysctl.h>
#include <unistd.h>
#include <vector>

namespace framegen::inject {
namespace {

std::mutex g_log_mutex;
FILE* g_log_file = nullptr;

std::string to_lower(std::string s) {
    std::transform(s.begin(), s.end(), s.begin(), [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    return s;
}

std::string basename_lower(std::string_view path) {
    const std::size_t slash = path.find_last_of("/\\");
    std::string base = (slash == std::string_view::npos) ? std::string(path) : std::string(path.substr(slash + 1));
    return to_lower(std::move(base));
}

bool is_wine_loader_name(const std::string& proc) {
    return proc == "wine" || proc == "wine64" ||
           proc.find("wine-preloader") != std::string::npos ||
           proc.find("wine64-preloader") != std::string::npos;
}

bool read_current_process_args_lower(std::vector<std::string>& out_args) {
    out_args.clear();
    int mib[3] = {CTL_KERN, KERN_PROCARGS2, static_cast<int>(getpid())};
    std::size_t size = 0;
    if (::sysctl(mib, 3, nullptr, &size, nullptr, 0) != 0 || size < sizeof(int) || size > (1u << 20)) return false;
    size = std::min<std::size_t>(size + 1024u, 1u << 20);
    std::vector<char> buf(size);
    if (::sysctl(mib, 3, buf.data(), &size, nullptr, 0) != 0 || size < sizeof(int)) return false;

    int argc = 0;
    std::memcpy(&argc, buf.data(), sizeof(argc));
    if (argc <= 0 || argc > 4096) return false;

    const char* cur = buf.data() + sizeof(argc);
    const char* end = buf.data() + size;
    const std::size_t exec_len = ::strnlen(cur, static_cast<std::size_t>(end - cur));
    if (cur + exec_len >= end) return false;
    cur += exec_len + 1;
    while (cur < end && *cur == '\0') ++cur;

    out_args.reserve(static_cast<std::size_t>(argc));
    for (int i = 0; i < argc && cur < end; ++i) {
        const std::size_t rem = static_cast<std::size_t>(end - cur);
        const std::size_t len = ::strnlen(cur, rem);
        out_args.push_back(to_lower(std::string(cur, len)));
        if (len >= rem) break;
        cur += len + 1;
    }
    return !out_args.empty();
}

std::string extract_wine_exe_basename(const std::vector<std::string>& args) {
    for (std::size_t i = 0; i < args.size(); ++i) {
        if (args[i].empty() || args[i][0] == '-') continue;
        const std::string base = basename_lower(args[i]);
        if (i == 0 && is_wine_loader_name(base)) continue;
        return base;
    }
    return {};
}

bool parse_bool_env(const char* name, bool fallback) {
    const char* v = std::getenv(name);
    if (!v || !v[0]) return fallback;
    const std::string s = to_lower(v);
    if (s == "1" || s == "true" || s == "on" || s == "yes") return true;
    if (s == "0" || s == "false" || s == "off" || s == "no") return false;
    return fallback;
}

double parse_double_env(const char* name, double fallback) {
    const char* v = std::getenv(name);
    if (!v || !v[0]) return fallback;
    char* end = nullptr;
    const double parsed = std::strtod(v, &end);
    while (end && std::isspace(static_cast<unsigned char>(*end))) ++end;
    return (end && end != v && *end == '\0' && std::isfinite(parsed)) ? parsed : fallback;
}

void apply_json_profile(const std::filesystem::path& path, RuntimeConfig& cfg) {
    std::error_code ec;
    if (!std::filesystem::is_regular_file(path, ec) || ec) return;
    std::ifstream in(path);
    if (!in) return;
    const std::string content((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());

    auto find_val = [&](std::string_view key) -> std::string {
        const std::string needle = "\"" + std::string(key) + "\"";
        std::size_t search = 0;
        while (search < content.size()) {
            const auto pos = content.find(needle, search);
            if (pos == std::string::npos) return {};
            std::size_t after = pos + needle.size();
            while (after < content.size() && std::isspace(static_cast<unsigned char>(content[after]))) ++after;
            if (after >= content.size() || content[after] != ':') {
                search = pos + needle.size();
                continue;
            }
            std::size_t i = after + 1;
            while (i < content.size() && std::isspace(static_cast<unsigned char>(content[i]))) ++i;
            if (i >= content.size()) return {};
            if (content[i] == '"') {
                const auto end = content.find('"', i + 1);
                return end == std::string::npos ? std::string{} : content.substr(i + 1, end - i - 1);
            }
            std::size_t j = i;
            while (j < content.size() && content[j] != ',' && content[j] != '}' && !std::isspace(static_cast<unsigned char>(content[j]))) ++j;
            return content.substr(i, j - i);
        }
        return {};
    };
    auto apply_bool = [&](std::string_view k, bool& dst) {
        if (auto v = find_val(k); !v.empty()) {
            const auto lv = to_lower(v);
            if (lv == "true" || lv == "1" || lv == "on" || lv == "yes") dst = true;
            else if (lv == "false" || lv == "0" || lv == "off" || lv == "no") dst = false;
        }
    };
    apply_bool("enabled", cfg.enabled);
    apply_bool("hud_protection", cfg.hud_protection);
    apply_bool("use_metal4", cfg.use_metal4);
    apply_bool("use_zsad", cfg.use_zsad);
    apply_bool("hud_overlay", cfg.hud_overlay);
    if (auto v = find_val("fps_cap"); !v.empty()) {
        char* end = nullptr;
        const double d = std::strtod(v.c_str(), &end);
        if (end && end != v.c_str() && *end == '\0' && std::isfinite(d) && d >= 0.0) cfg.explicit_fps_cap = d;
    }
    if (auto v = find_val("low_latency"); !v.empty()) {
        const auto lv = to_lower(v);
        cfg.low_latency = (lv == "off" || lv == "0") ? pacing::LowLatencyMode::off
            : ((lv == "boost" || lv == "2") ? pacing::LowLatencyMode::on_plus_boost : pacing::LowLatencyMode::on);
    }
}

} // namespace

std::string current_process_name() {
    std::array<char, 4096> buf{};
    auto sz = static_cast<std::uint32_t>(buf.size());
    if (_NSGetExecutablePath(buf.data(), &sz) != 0) return {};
    return to_lower(std::filesystem::path(buf.data()).filename().string());
}

bool should_attach_current_process(const RuntimeConfig& cfg) {
    if (parse_bool_env("FGMETAL_DISABLE", false)) return false;
    const std::string proc = current_process_name();
    // Always exclude Wine/system helper processes before checking inherited target env filters.
    constexpr std::array<std::string_view, 22> kSkipHelpers{
        "wineserver", "wineboot", "wineboot.exe", "winecfg", "winecfg.exe",
        "wineconsole", "wineconsole.exe", "services.exe", "winedevice.exe",
        "plugplay.exe", "svchost.exe", "rpcss.exe", "explorer.exe",
        "steamwebhelper", "steamwebhelper.exe", "crashhandler", "crashhandler.exe",
        "conhost", "conhost.exe", "tabtip", "tabtip.exe", "winemenubuilder.exe"
    };
    constexpr std::array<std::string_view, 2> kHostSkipHelpers{"launchctl", "fgmetal-ctl"};
    for (auto helper : kSkipHelpers) if (proc.find(helper) != std::string::npos) return false;
    for (auto helper : kHostSkipHelpers) if (proc.find(helper) != std::string::npos) return false;

    std::vector<std::string> args;
    const bool have_args = read_current_process_args_lower(args);
    const bool wine_loader = is_wine_loader_name(proc);

    if (wine_loader && have_args) {
        // Under Wine, _NSGetExecutablePath is "wine"/"wine64-preloader" for every
        // Windows child process; identify helper binaries from argv basenames.
        const std::string wine_exe_base = extract_wine_exe_basename(args);
        if (!wine_exe_base.empty()) {
            for (auto helper : kSkipHelpers) {
                if (wine_exe_base == helper) return false;
            }
        }
    }

    if (!cfg.target_process_filter.empty()) {
        const std::string filt = to_lower(cfg.target_process_filter);
        if (proc.find(filt) != std::string::npos) return true;
        if (const char* wexe = std::getenv("FGMETAL_ACTIVE_EXE");
            wexe && to_lower(wexe).find(filt) != std::string::npos) return true;
        if (have_args) {
            for (const auto& arg : args) {
                if (arg.find(filt) != std::string::npos) return true;
            }
            return false;
        }
        if (!wine_loader) return false;
    }
    return true;
}

RuntimeConfig load_runtime_config() {
    RuntimeConfig cfg{};
    if (const char* home = std::getenv("HOME"); home && home[0]) {
        const auto base = std::filesystem::path(home) / ".config" / "fgmetal" / "profiles";
        apply_json_profile(base / "default.json", cfg);
        if (const auto proc = current_process_name(); !proc.empty()) {
            apply_json_profile(base / (proc + ".json"), cfg);
            if (is_wine_loader_name(proc)) {
                std::vector<std::string> args;
                if (read_current_process_args_lower(args)) {
                    if (const auto wexe = extract_wine_exe_basename(args); !wexe.empty()) {
                        apply_json_profile(base / (wexe + ".json"), cfg);
                    }
                }
            }
        }
    }

    cfg.enabled = parse_bool_env("FGMETAL_ENABLE", cfg.enabled);
    cfg.use_metal4 = parse_bool_env("FGMETAL_METAL4", cfg.use_metal4);
    cfg.use_zsad = parse_bool_env("FGMETAL_ZSAD", cfg.use_zsad);
    cfg.hud_overlay = parse_bool_env("FGMETAL_OVERLAY", cfg.hud_overlay);
    cfg.hud_overlay = parse_bool_env("FGMETAL_HUD_OVERLAY", cfg.hud_overlay);
    cfg.multiplier = std::clamp(parse_double_env("FGMETAL_MULTIPLIER", cfg.multiplier), 1.0, 4.0);
    cfg.explicit_fps_cap = std::max(0.0, parse_double_env("FGMETAL_FPS_CAP", cfg.explicit_fps_cap));

    if (const char* hud = std::getenv("FGMETAL_HUD_MODE"); hud && hud[0]) {
        const auto s = to_lower(hud);
        cfg.hud_protection = (s != "off" && s != "0" && s != "none");
    }
    if (const char* ll = std::getenv("FGMETAL_LOW_LATENCY"); ll && ll[0]) {
        const auto s = to_lower(ll);
        cfg.low_latency = (s == "off" || s == "0") ? pacing::LowLatencyMode::off
            : ((s == "boost" || s == "2" || s == "on+boost") ? pacing::LowLatencyMode::on_plus_boost : pacing::LowLatencyMode::on);
    }
    if (const char* rect = std::getenv("FGMETAL_CONTENT_RECT"); rect && rect[0]) {
        long long ox = 0, oy = 0, w = 0, h = 0;
        char extra = '\0';
        if (std::sscanf(rect, "%lld,%lld,%lld,%lld%c", &ox, &oy, &w, &h, &extra) == 4 &&
            ox >= 0 && oy >= 0 && ox <= 65536 && oy <= 65536 &&
            w >= 64 && h >= 64 && w <= 65536 && h <= 65536) {
            cfg.content_offset_x = static_cast<std::uint32_t>(ox);
            cfg.content_offset_y = static_cast<std::uint32_t>(oy);
            cfg.content_width = static_cast<std::uint32_t>(w);
            cfg.content_height = static_cast<std::uint32_t>(h);
        }
    }
    if (const char* filt = std::getenv("FGMETAL_TARGET_PROCESS"); filt && filt[0]) cfg.target_process_filter = filt;
    else if (const char* filt2 = std::getenv("FGMETAL_TARGET"); filt2 && filt2[0]) cfg.target_process_filter = filt2;
    if (const char* lp = std::getenv("FGMETAL_LOG_PATH"); lp && lp[0]) {
        cfg.log_path = lp;
    }
    return cfg;
}

void open_log_file(const std::string& path) {
    if (path.empty()) return;
    std::scoped_lock lock(g_log_mutex);
    if (!g_log_file) {
        const int fd = ::open(path.c_str(), O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
        if (fd >= 0) {
            g_log_file = ::fdopen(fd, "a");
            if (!g_log_file) ::close(fd);
        }
    }
}

void log_message(const char* fmt, ...) {
    std::scoped_lock lock(g_log_mutex);
    FILE* out = g_log_file ? g_log_file : stderr;
    std::fprintf(out, "[FG-Metal pid=%d] ", static_cast<int>(getpid()));
    va_list ap;
    va_start(ap, fmt);
    std::vfprintf(out, fmt, ap);
    va_end(ap);
    std::fputc('\n', out);
    std::fflush(out);
}

} // namespace framegen::inject
