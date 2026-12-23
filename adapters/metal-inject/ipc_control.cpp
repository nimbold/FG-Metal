// SPDX-License-Identifier: Apache-2.0
#include "ipc_control.hpp"
#include "config.hpp"

#include <atomic>
#include <cerrno>
#include <cstring>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>

namespace framegen::inject {
namespace {

bool write_all(int fd, const char* data, std::size_t len) noexcept {
    std::size_t sent = 0;
    while (sent < len) {
        const ssize_t n = ::write(fd, data + sent, len - sent);
        if (n > 0) {
            sent += static_cast<std::size_t>(n);
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return false;
        }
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
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
    if (const auto nl = cmd.find('\n'); nl != std::string::npos) {
        cmd.resize(nl);
    }
    while (!cmd.empty() && (cmd.back() == '\r' || cmd.back() == ' ' || cmd.back() == '\t')) {
        cmd.pop_back();
    }
    return cmd;
}

} // namespace

struct IpcControlServer::Impl {
    int listen_fd{-1};
    std::string path;
    std::atomic<bool> running{false};
    CommandHandler handler;
    std::thread worker;
};

IpcControlServer::~IpcControlServer() { stop(); }

bool IpcControlServer::start(CommandHandler handler) {
    if (impl_) return false;
    auto* impl = new Impl{};
    impl->handler = std::move(handler);
    impl->path = "/tmp/fgmetal-ctl." + std::to_string(static_cast<int>(getpid())) + ".sock";

    ::unlink(impl->path.c_str());
    impl->listen_fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
    if (impl->listen_fd < 0) {
        delete impl;
        return false;
    }

    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    if (impl->path.size() >= sizeof(addr.sun_path)) {
        ::close(impl->listen_fd);
        delete impl;
        return false;
    }
    std::strncpy(addr.sun_path, impl->path.c_str(), sizeof(addr.sun_path) - 1);

    if (::bind(impl->listen_fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0) {
        ::close(impl->listen_fd);
        ::unlink(impl->path.c_str());
        delete impl;
        return false;
    }
    // Restrict socket access to the owning user only.
    (void)::chmod(impl->path.c_str(), 0600);

    if (::listen(impl->listen_fd, 8) != 0) {
        ::close(impl->listen_fd);
        ::unlink(impl->path.c_str());
        delete impl;
        return false;
    }

    // 250 ms accept timeout so stop() joins cleanly without hangs.
    timeval tv{};
    tv.tv_sec = 0;
    tv.tv_usec = 250'000;
    ::setsockopt(impl->listen_fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    impl->running.store(true, std::memory_order_release);
    impl_ = impl;
    impl->worker = std::thread([impl] {
        while (impl->running.load(std::memory_order_acquire)) {
            const int client = ::accept(impl->listen_fd, nullptr, nullptr);
            if (client < 0) continue;

            // Never let a disconnecting client trigger SIGPIPE in the host game process.
            int nosig = 1;
            ::setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));
            timeval ctv{};
            ctv.tv_sec = 1;
            ::setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &ctv, sizeof(ctv));
            ::setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &ctv, sizeof(ctv));

            const std::string cmd = read_command_line(client);
            if (!cmd.empty()) {
                std::string resp = impl->handler ? impl->handler(cmd) : "{\"error\":\"no-handler\"}";
                resp.push_back('\n');
                (void)write_all(client, resp.data(), resp.size());
            }
            ::close(client);
        }
    });
    return true;
}

void IpcControlServer::stop() {
    if (!impl_) return;
    impl_->running.store(false, std::memory_order_release);
    if (impl_->listen_fd >= 0) {
        ::shutdown(impl_->listen_fd, SHUT_RDWR);
        ::close(impl_->listen_fd);
        impl_->listen_fd = -1;
    }
    if (impl_->worker.joinable()) impl_->worker.join();
    if (!impl_->path.empty()) ::unlink(impl_->path.c_str());
    delete impl_;
    impl_ = nullptr;
}

std::string IpcControlServer::socket_path() const {
    return impl_ ? impl_->path : std::string{};
}

} // namespace framegen::inject
