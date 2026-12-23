// SPDX-License-Identifier: Apache-2.0
#pragma once

#include <functional>
#include <string>

namespace framegen::inject {

using CommandHandler = std::function<std::string(const std::string& command)>;

/// Lightweight per-PID UNIX domain socket server (`/tmp/fgmetal-ctl.<pid>.sock`)
/// enabling Highball, `fgmetal-ctl`, or automated tests to toggle frame generation,
/// low-latency mode, overlay, and query real-time JSON telemetry.
class IpcControlServer final {
public:
    IpcControlServer() = default;
    ~IpcControlServer();

    IpcControlServer(const IpcControlServer&) = delete;
    IpcControlServer& operator=(const IpcControlServer&) = delete;

    bool start(CommandHandler handler);
    void stop();
    [[nodiscard]] std::string socket_path() const;

private:
    struct Impl;
    Impl* impl_{nullptr};
};

} // namespace framegen::inject
