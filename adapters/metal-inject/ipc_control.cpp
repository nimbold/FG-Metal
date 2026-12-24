// SPDX-License-Identifier: Apache-2.0
#include "ipc_control.hpp"
#include "config.hpp"

#include <atomic>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <mutex>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>

namespace framegen::inject {
namespace {

std::mutex g_ipc_lifecycle_mutex;

void set_cloexec(int fd) noexcept {
    const int flags = ::fcntl(fd, F_GETFD);
    if (flags >= 0) (void)::fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
}

void set_nonblock(int fd, bool nonblock) noexcept {
    const int flags = ::fcntl(fd, F_GETFL);
    if (flags >= 0) (void)::fcntl(fd, F_SETFL, nonblock ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK));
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

std::string read_command_line(int fd) {
    std::string cmd;
    cmd.reserve(128);
    char buf[256];
    while (cmd.size() < 512) {
        const ssize_t n = ::read(fd, buf, std::min<std::size_t>(sizeof(buf), 512 - cmd.size()));
        if (n > 0) {
            cmd.append(buf, static_cast<std::size_t>(n));
            if (cmd.find('\n') != std::string::npos) break;
        } else if (n < 0 && errno == EINTR) continue;
        else break;
    }
    if (const auto nl = cmd.find('\n'); nl != std::string::npos) cmd.resize(nl);
    while (!cmd.empty() && (cmd.back() == '\r' || cmd.back() == ' ' || cmd.back() == '\t')) cmd.pop_back();
    return cmd;
}

} // namespace

struct IpcControlServer::Impl {
    int listen_fd{-1};
    int wake_pipe[2]{-1, -1};
    std::string path;
    std::atomic<bool> running{false};
    CommandHandler handler;
    std::thread worker;
};

IpcControlServer::~IpcControlServer() { stop(); }

bool IpcControlServer::start(CommandHandler handler) {
    std::lock_guard<std::mutex> lock(g_ipc_lifecycle_mutex);
    if (impl_) return false;
    auto* impl = new Impl{};
    impl->handler = std::move(handler);
    impl->path = "/tmp/fgmetal-ctl." + std::to_string(static_cast<int>(getpid())) + ".sock";
    bool bound = false;

    auto cleanup = [&] {
        if (impl->listen_fd >= 0) ::close(impl->listen_fd);
        if (impl->wake_pipe[0] >= 0) ::close(impl->wake_pipe[0]);
        if (impl->wake_pipe[1] >= 0) ::close(impl->wake_pipe[1]);
        if (bound) ::unlink(impl->path.c_str());
        delete impl;
        return false;
    };

    if (::pipe(impl->wake_pipe) != 0) return cleanup();
    for (int fd : impl->wake_pipe) { set_cloexec(fd); set_nonblock(fd, true); }
    impl->listen_fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    if (impl->listen_fd < 0 || impl->path.size() >= sizeof(addr.sun_path)) return cleanup();
    set_cloexec(impl->listen_fd);
    ::unlink(impl->path.c_str());
    std::strncpy(addr.sun_path, impl->path.c_str(), sizeof(addr.sun_path) - 1);
    const mode_t old_umask = ::umask(0177);
    const int bind_rc = ::bind(impl->listen_fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr));
    ::umask(old_umask);
    if (bind_rc != 0) return cleanup();
    bound = true;
    (void)::chmod(impl->path.c_str(), 0600);
    if (::listen(impl->listen_fd, 8) != 0) return cleanup();
    set_nonblock(impl->listen_fd, true);

    impl->running.store(true, std::memory_order_release);
    try {
        impl->worker = std::thread([impl] {
            pollfd pfds[2]{{impl->listen_fd, POLLIN, 0}, {impl->wake_pipe[0], POLLIN, 0}};
            while (impl->running.load(std::memory_order_acquire)) {
                pfds[0].revents = pfds[1].revents = 0;
                const int rc = ::poll(pfds, 2, -1);
                if (rc < 0) {
                    if (errno == EINTR) continue;
                    break;
                }
                if (rc == 0) continue;
                if ((pfds[1].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) ||
                    (pfds[0].revents & (POLLERR | POLLHUP | POLLNVAL)) ||
                    !impl->running.load(std::memory_order_acquire)) break;
                if (!(pfds[0].revents & POLLIN)) continue;
                const int client = ::accept(impl->listen_fd, nullptr, nullptr);
                if (client < 0) continue;
                // macOS/BSD accept() inherits O_NONBLOCK from listen_fd; restore blocking mode so SO_*TIMEO works.
                set_cloexec(client);
                set_nonblock(client, false);
                int nosig = 1;
                ::setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));
                timeval ctv{1, 0};
                ::setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &ctv, sizeof(ctv));
                ::setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &ctv, sizeof(ctv));
                if (const std::string cmd = read_command_line(client); !cmd.empty()) {
                    std::string resp = impl->handler ? impl->handler(cmd) : "{\"error\":\"no-handler\"}";
                    resp.push_back('\n');
                    (void)write_all(client, resp.data(), resp.size());
                }
                ::close(client);
            }
        });
    } catch (...) {
        impl->running.store(false, std::memory_order_release);
        return cleanup();
    }
    impl_ = impl;
    return true;
}

void IpcControlServer::stop() {
    Impl* impl = nullptr;
    {
        std::lock_guard<std::mutex> lock(g_ipc_lifecycle_mutex);
        impl = impl_;
        impl_ = nullptr;
    }
    if (!impl) return;
    impl->running.store(false, std::memory_order_release);
    // Wake poll() via self-pipe, join worker FIRST, then close fds (zero FD-reuse race).
    if (impl->wake_pipe[1] >= 0) {
        const char b = 1;
        (void)::write(impl->wake_pipe[1], &b, 1);
    }
    if (impl->worker.joinable()) impl->worker.join();
    if (impl->listen_fd >= 0) { ::close(impl->listen_fd); impl->listen_fd = -1; }
    for (int& fd : impl->wake_pipe) if (fd >= 0) { ::close(fd); fd = -1; }
    if (!impl->path.empty()) ::unlink(impl->path.c_str());
    delete impl;
}

std::string IpcControlServer::socket_path() const {
    std::lock_guard<std::mutex> lock(g_ipc_lifecycle_mutex);
    return impl_ ? impl_->path : std::string{};
}

} // namespace framegen::inject
