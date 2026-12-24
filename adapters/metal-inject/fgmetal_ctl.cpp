// SPDX-License-Identifier: Apache-2.0
// CLI utility to control and inspect live FG-Metal injected processes.
#include <algorithm>
#include <cctype>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <limits>
#include <signal.h>
#include <string>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <vector>

namespace {

struct SocketCandidate { std::string path; pid_t pid{-1}; std::filesystem::file_time_type mtime{}; };

bool parse_positive_pid(const std::string& s, pid_t& out) noexcept {
    if (s.empty() || !std::all_of(s.begin(), s.end(), [](unsigned char c) { return std::isdigit(c) != 0; })) return false;
    errno = 0;
    char* end = nullptr;
    const long v = std::strtol(s.c_str(), &end, 10);
    if (errno != 0 || !end || *end != '\0' || v <= 0 || v > static_cast<long>(std::numeric_limits<pid_t>::max())) return false;
    out = static_cast<pid_t>(v);
    return true;
}

std::vector<SocketCandidate> discover_live_sockets() {
    std::vector<SocketCandidate> found;
    std::error_code ec;
    constexpr const char *kPrefix = "fgmetal-ctl.", *kSuffix = ".sock";
    for (const auto& entry : std::filesystem::directory_iterator("/tmp", ec)) {
        const auto name = entry.path().filename().string();
        if (name.rfind(kPrefix, 0) != 0 || !name.ends_with(kSuffix)) continue;
        pid_t pid = -1;
        const auto pid_part = name.substr(std::strlen(kPrefix), name.size() - std::strlen(kPrefix) - std::strlen(kSuffix));
        if (!parse_positive_pid(pid_part, pid)) continue;
        if (::kill(pid, 0) != 0 && errno == ESRCH) continue;
        std::error_code tec;
        found.push_back({entry.path().string(), pid, entry.last_write_time(tec)});
    }
    std::sort(found.begin(), found.end(), [](const auto& a, const auto& b) { return a.mtime > b.mtime; });
    return found;
}

bool send_command(const std::string& sock_path, const std::string& cmd, std::string& response) {
    const int fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    if (fd < 0 || sock_path.size() >= sizeof(addr.sun_path)) { if (fd >= 0) ::close(fd); return false; }
    int nosig = 1;
    ::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));
    timeval tv{2, 0};
    ::setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    ::setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    std::strncpy(addr.sun_path, sock_path.c_str(), sizeof(addr.sun_path) - 1);
    if (::connect(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0) { ::close(fd); return false; }

    const std::string payload = cmd + "\n";
    for (std::size_t sent = 0; sent < payload.size();) {
        const ssize_t n = ::write(fd, payload.data() + sent, payload.size() - sent);
        if (n > 0) sent += static_cast<std::size_t>(n);
        else if (n < 0 && errno == EINTR) continue;
        else { ::close(fd); return false; }
    }
    response.clear();
    char buf[1024];
    while (response.size() < 65536) {
        const ssize_t n = ::read(fd, buf, sizeof(buf));
        if (n > 0) { response.append(buf, static_cast<std::size_t>(n)); if (response.find('\n') != std::string::npos) break; }
        else if (n < 0 && errno == EINTR) continue;
        else break;
    }
    ::close(fd);
    return !response.empty();
}

} // namespace

int main(int argc, char** argv) {
    std::string pid_str, cmd;
    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--pid") == 0) {
            if (i + 1 >= argc) { std::fprintf(stderr, "Missing argument for --pid\n"); return 2; }
            pid_str = argv[++i];
        } else if (std::strcmp(argv[i], "--list") == 0) {
            for (const auto& s : discover_live_sockets()) std::printf("%s (pid=%d)\n", s.path.c_str(), static_cast<int>(s.pid));
            return 0;
        } else {
            if (!cmd.empty()) cmd.push_back(' ');
            cmd += argv[i];
        }
    }
    if (cmd.empty()) {
        std::fprintf(stderr,
            "Usage: fgmetal-ctl [--pid <PID> | --list] "
            "<ON|OFF|TOGGLE|STATUS|STATS|LOW_LATENCY <off|on|boost>|OVERLAY <on|off>|ZSAD <on|off>|HUD_PROTECT <on|off>|FPS_CAP <hz>>\n");
        return 2;
    }

    std::string resp;
    if (!pid_str.empty()) {
        pid_t pid = -1;
        if (!parse_positive_pid(pid_str, pid)) {
            std::fprintf(stderr, "Invalid --pid value: %s\n", pid_str.c_str());
            return 2;
        }
        const std::string sock = "/tmp/fgmetal-ctl." + std::to_string(static_cast<int>(pid)) + ".sock";
        if (!send_command(sock, cmd, resp)) { std::fprintf(stderr, "Failed to communicate with %s\n", sock.c_str()); return 1; }
        std::printf("%s", resp.c_str());
        return 0;
    }
    const auto socks = discover_live_sockets();
    if (socks.empty()) { std::fprintf(stderr, "No active FG-Metal sockets found in /tmp\n"); return 1; }
    for (const auto& s : socks) {
        if (send_command(s.path, cmd, resp)) { std::printf("%s", resp.c_str()); return 0; }
    }
    std::fprintf(stderr, "Failed to communicate with any active FG-Metal socket\n");
    return 1;
}
