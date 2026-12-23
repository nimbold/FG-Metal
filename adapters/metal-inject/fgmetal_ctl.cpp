// SPDX-License-Identifier: Apache-2.0
// CLI utility to control and inspect live FG-Metal injected processes.
// Usage: fgmetal-ctl [--pid <PID> | --list] <ON|OFF|TOGGLE|STATUS|STATS|LOW_LATENCY <off|on|boost>|OVERLAY <on|off>|ZSAD <on|off>|HUD_PROTECT <on|off>|FPS_CAP <hz>>

#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <signal.h>
#include <string>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#include <vector>

namespace {

struct SocketCandidate {
    std::string path;
    pid_t pid{-1};
    std::filesystem::file_time_type mtime{};
};

std::vector<SocketCandidate> discover_live_sockets() {
    std::vector<SocketCandidate> found;
    std::error_code ec;
    for (const auto& entry : std::filesystem::directory_iterator("/tmp", ec)) {
        const auto name = entry.path().filename().string();
        constexpr const char* kPrefix = "fgmetal-ctl.";
        constexpr const char* kSuffix = ".sock";
        if (name.rfind(kPrefix, 0) != 0 || !name.ends_with(kSuffix)) continue;
        const std::string pid_part = name.substr(
            std::strlen(kPrefix), name.size() - std::strlen(kPrefix) - std::strlen(kSuffix));
        char* end = nullptr;
        const long parsed = std::strtol(pid_part.c_str(), &end, 10);
        if (!end || *end != '\0' || parsed <= 0) continue;
        const pid_t pid = static_cast<pid_t>(parsed);
        // Skip stale sockets left behind by crashed / SIGKILL'd processes.
        if (::kill(pid, 0) != 0 && errno == ESRCH) continue;
        std::error_code tec;
        auto mt = entry.last_write_time(tec);
        found.push_back(SocketCandidate{entry.path().string(), pid, mt});
    }
    // Newest active process first.
    std::sort(found.begin(), found.end(), [](const SocketCandidate& a, const SocketCandidate& b) {
        return a.mtime > b.mtime;
    });
    return found;
}

bool write_all(int fd, const char* data, std::size_t len) noexcept {
    std::size_t sent = 0;
    while (sent < len) {
        const ssize_t n = ::write(fd, data + sent, len - sent);
        if (n > 0) sent += static_cast<std::size_t>(n);
        else if (n < 0 && errno == EINTR) continue;
        else return false;
    }
    return true;
}

bool send_command(const std::string& sock_path, const std::string& cmd, std::string& response) {
    const int fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return false;

    int nosig = 1;
    ::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));
    timeval tv{};
    tv.tv_sec = 2;
    ::setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    ::setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    if (sock_path.size() >= sizeof(addr.sun_path)) {
        ::close(fd);
        return false;
    }
    std::strncpy(addr.sun_path, sock_path.c_str(), sizeof(addr.sun_path) - 1);
    if (::connect(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0) {
        ::close(fd);
        return false;
    }

    const std::string payload = cmd + "\n";
    if (!write_all(fd, payload.data(), payload.size())) {
        ::close(fd);
        return false;
    }

    response.clear();
    char buf[1024];
    while (response.size() < 65536) {
        const ssize_t n = ::read(fd, buf, sizeof(buf));
        if (n > 0) {
            response.append(buf, static_cast<std::size_t>(n));
            if (response.find('\n') != std::string::npos) break;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
    ::close(fd);
    return !response.empty();
}

} // namespace

int main(int argc, char** argv) {
    std::string pid_str;
    std::string cmd;
    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--pid") == 0 && i + 1 < argc) {
            pid_str = argv[++i];
        } else if (std::strcmp(argv[i], "--list") == 0) {
            for (const auto& s : discover_live_sockets()) {
                std::printf("%s (pid=%d)\n", s.path.c_str(), static_cast<int>(s.pid));
            }
            return 0;
        } else {
            if (!cmd.empty()) cmd.push_back(' ');
            cmd += argv[i];
        }
    }
    if (cmd.empty()) {
        std::fprintf(
            stderr,
            "Usage: fgmetal-ctl [--pid <PID> | --list] "
            "<ON|OFF|TOGGLE|STATUS|STATS|LOW_LATENCY <off|on|boost>|OVERLAY <on|off>|ZSAD <on|off>|HUD_PROTECT <on|off>|FPS_CAP <hz>>\n");
        return 2;
    }

    std::string resp;
    if (!pid_str.empty()) {
        const std::string sock = "/tmp/fgmetal-ctl." + pid_str + ".sock";
        if (!send_command(sock, cmd, resp)) {
            std::fprintf(stderr, "Failed to communicate with %s\n", sock.c_str());
            return 1;
        }
        std::printf("%s", resp.c_str());
        return 0;
    }

    auto socks = discover_live_sockets();
    if (socks.empty()) {
        std::fprintf(stderr, "No active FG-Metal sockets found in /tmp\n");
        return 1;
    }
    for (const auto& s : socks) {
        if (send_command(s.path, cmd, resp)) {
            std::printf("%s", resp.c_str());
            return 0;
        }
    }
    std::fprintf(stderr, "Failed to communicate with any active FG-Metal socket\n");
    return 1;
}
