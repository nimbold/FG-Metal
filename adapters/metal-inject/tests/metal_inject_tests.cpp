// SPDX-License-Identifier: Apache-2.0
// End-to-end automated integration tests for libfgmetal_inject.dylib + fgmetal-ctl
// across Metal 3 (cb presentDrawable), Metal 3 (drawable present), Metal 4
// (MTL4CommandQueue signalDrawable), live IPC control, resize resets, and
// process-filter auto-skip.
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <iostream>
#include <signal.h>
#include <spawn.h>
#include <string>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>
#include <vector>

extern char** environ;

namespace {

bool extract_u64(const std::string& json, const std::string& key, std::uint64_t& out) {
    const std::string needle = "\"" + key + "\":";
    auto pos = json.find(needle);
    if (pos == std::string::npos) return false;
    pos += needle.size();
    char* end = nullptr;
    out = std::strtoull(json.c_str() + pos, &end, 10);
    return end != json.c_str() + pos;
}

bool extract_bool(const std::string& json, const std::string& key, bool& out) {
    const std::string needle = "\"" + key + "\":";
    auto pos = json.find(needle);
    if (pos == std::string::npos) return false;
    pos += needle.size();
    if (json.compare(pos, 4, "true") == 0) {
        out = true;
        return true;
    }
    if (json.compare(pos, 5, "false") == 0) {
        out = false;
        return true;
    }
    return false;
}

std::string run_ctl(const std::string& ctl_path, pid_t pid, const std::string& args) {
    std::string cmd = "\"" + ctl_path + "\" --pid " + std::to_string(pid) + " " + args + " 2>&1";
    FILE* pipe = popen(cmd.c_str(), "r");
    if (!pipe) return "";
    std::string out;
    char buf[512];
    while (std::fgets(buf, sizeof(buf), pipe) != nullptr) {
        out += buf;
    }
    pclose(pipe);
    return out;
}

struct SpawnedHost {
    pid_t pid{-1};
    int stdout_fd{-1};
};

SpawnedHost spawn_host(const std::string& host_path,
                       const std::string& dylib_path,
                       const std::vector<std::string>& host_args,
                       const std::vector<std::string>& extra_env) {
    int pipefd[2]{-1, -1};
    if (pipe(pipefd) != 0) return {};

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addclose(&actions, pipefd[0]);
    posix_spawn_file_actions_adddup2(&actions, pipefd[1], STDOUT_FILENO);
    posix_spawn_file_actions_addclose(&actions, pipefd[1]);

    std::vector<char*> argv;
    argv.push_back(const_cast<char*>(host_path.c_str()));
    for (const auto& a : host_args) argv.push_back(const_cast<char*>(a.c_str()));
    argv.push_back(nullptr);

    std::vector<std::string> env_store;
    for (char** e = environ; e && *e; ++e) {
        std::string s(*e);
        if (s.rfind("DYLD_INSERT_LIBRARIES=", 0) == 0) continue;
        if (s.rfind("FGMETAL_", 0) == 0) continue;
        env_store.push_back(std::move(s));
    }
    env_store.push_back("DYLD_INSERT_LIBRARIES=" + dylib_path);
    for (const auto& kv : extra_env) env_store.push_back(kv);

    std::vector<char*> envp;
    for (auto& s : env_store) envp.push_back(const_cast<char*>(s.c_str()));
    envp.push_back(nullptr);

    pid_t pid = -1;
    int rc = posix_spawn(&pid, host_path.c_str(), &actions, nullptr, argv.data(), envp.data());
    posix_spawn_file_actions_destroy(&actions);
    close(pipefd[1]);
    if (rc != 0) {
        close(pipefd[0]);
        return {};
    }
    return SpawnedHost{pid, pipefd[0]};
}

bool wait_for_stdout_token(int fd, const std::string& token, int timeout_ms, std::string& accum) {
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);
    char buf[512];
    while (std::chrono::steady_clock::now() < deadline) {
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n > 0) {
            accum.append(buf, static_cast<std::size_t>(n));
            if (accum.find(token) != std::string::npos) return true;
        } else {
            std::this_thread::sleep_for(std::chrono::milliseconds(5));
        }
    }
    return accum.find(token) != std::string::npos;
}

int wait_host_exit(SpawnedHost& h) {
    if (h.stdout_fd >= 0) {
        close(h.stdout_fd);
        h.stdout_fd = -1;
    }
    int status = 0;
    if (h.pid > 0) {
        waitpid(h.pid, &status, 0);
        h.pid = -1;
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

int test_mode(const std::string& label,
              const std::string& host_path,
              const std::string& dylib_path,
              const std::string& ctl_path,
              const std::string& mode_arg,
              bool expect_metal4,
              bool exercise_ipc_toggle) {
    auto host = spawn_host(
        host_path,
        dylib_path,
        {"--mode", mode_arg, "--frames", "20", "--delay-ms", "20", "--resize-frame", "10", "--hold-ms", "450"},
        {"FGMETAL_ENABLE=1", "FGMETAL_METAL4=1", "FGMETAL_LOW_LATENCY=1", "FGMETAL_OVERLAY=0"});
    if (host.pid <= 0) {
        std::cerr << "[FAIL] " << label << ": failed to spawn host\n";
        return 1;
    }

    std::string stdout_log;
    if (!wait_for_stdout_token(host.stdout_fd, "READY", 4000, stdout_log)) {
        std::cerr << "[FAIL] " << label << ": host did not emit READY\n";
        kill(host.pid, SIGKILL);
        wait_host_exit(host);
        return 1;
    }

    if (exercise_ipc_toggle) {
        // Test live IPC commands while frames are actively rendering
        std::string r_ov = run_ctl(ctl_path, host.pid, "OVERLAY ON");
        bool ov_on = false;
        if (!extract_bool(r_ov, "hud_overlay", ov_on) || !ov_on) {
            std::cerr << "[FAIL] " << label << ": OVERLAY ON failed: " << r_ov << "\n";
            wait_host_exit(host);
            return 1;
        }
        std::string r_off = run_ctl(ctl_path, host.pid, "OFF");
        bool en = true;
        if (!extract_bool(r_off, "enabled", en) || en) {
            std::cerr << "[FAIL] " << label << ": OFF failed: " << r_off << "\n";
            wait_host_exit(host);
            return 1;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
        std::string r_on = run_ctl(ctl_path, host.pid, "ON");
        if (!extract_bool(r_on, "enabled", en) || !en) {
            std::cerr << "[FAIL] " << label << ": ON failed: " << r_on << "\n";
            wait_host_exit(host);
            return 1;
        }
        std::string r_ll = run_ctl(ctl_path, host.pid, "LOWLAT boost");
        std::uint64_t llm = 0;
        if (!extract_u64(r_ll, "low_latency_mode", llm) || llm != 2) {
            std::cerr << "[FAIL] " << label << ": LOWLAT boost failed: " << r_ll << "\n";
            wait_host_exit(host);
            return 1;
        }
    }

    if (!wait_for_stdout_token(host.stdout_fd, "DONE_FRAMES", 8000, stdout_log)) {
        std::cerr << "[FAIL] " << label << ": host did not finish frames\n";
        kill(host.pid, SIGKILL);
        wait_host_exit(host);
        return 1;
    }

    // Wait briefly so final async cbM completed handlers settle before querying STATS.
    std::this_thread::sleep_for(std::chrono::milliseconds(150));
    std::string final_stats = run_ctl(ctl_path, host.pid, "STATS");
    const int exit_code = wait_host_exit(host);

    if (exit_code != 0) {
        std::cerr << "[FAIL] " << label << ": non-zero host exit code=" << exit_code << "\n";
        return 1;
    }

    std::uint64_t m3_cap = 0, m4_cap = 0, gen_sub = 0, gen_done = 0, src_pres = 0, fail_open = 0, resizes = 0;
    if (!extract_u64(final_stats, "metal3_captures", m3_cap) ||
        !extract_u64(final_stats, "metal4_captures", m4_cap) ||
        !extract_u64(final_stats, "generated_submitted", gen_sub) ||
        !extract_u64(final_stats, "generated_completed", gen_done) ||
        !extract_u64(final_stats, "source_presented", src_pres) ||
        !extract_u64(final_stats, "fail_open_frames", fail_open) ||
        !extract_u64(final_stats, "resize_resets", resizes)) {
        std::cerr << "[FAIL] " << label << ": malformed STATS JSON: " << final_stats << "\n";
        return 1;
    }

    const std::uint64_t expected_caps = expect_metal4 ? m4_cap : m3_cap;
    if (expected_caps < 12 || gen_sub < 6 || gen_done < 6 || src_pres < 12 || fail_open != 0 || resizes < 1) {
        std::cerr << "[FAIL] " << label << ": unexpected counters: " << final_stats << "\n";
        return 1;
    }

    std::cout << "[PASS] " << label
              << " (m3=" << m3_cap
              << " m4=" << m4_cap
              << " gen_sub=" << gen_sub
              << " gen_done=" << gen_done
              << " src=" << src_pres
              << " resizes=" << resizes
              << " fail_open=" << fail_open << ")\n";
    return 0;
}

int test_target_filter_skip(const std::string& host_path,
                            const std::string& dylib_path,
                            const std::string& ctl_path) {
    auto host = spawn_host(
        host_path,
        dylib_path,
        {"--mode", "metal3", "--frames", "5", "--delay-ms", "10", "--resize-frame", "0", "--hold-ms", "50"},
        {"FGMETAL_ENABLE=1", "FGMETAL_TARGET_PROCESS=some_other_game.exe"});
    if (host.pid <= 0) {
        std::cerr << "[FAIL] target_filter_skip: spawn failed\n";
        return 1;
    }
    std::string log;
    wait_for_stdout_token(host.stdout_fd, "READY", 3000, log);
    std::string sock = "/tmp/fgmetal-ctl." + std::to_string(host.pid) + ".sock";
    struct stat st{};
    const bool sock_exists = (stat(sock.c_str(), &st) == 0);
    wait_for_stdout_token(host.stdout_fd, "DONE_FRAMES", 4000, log);
    const int rc = wait_host_exit(host);
    (void)ctl_path;
    if (sock_exists || rc != 0) {
        std::cerr << "[FAIL] target_filter_skip: sock_exists=" << sock_exists << " rc=" << rc << "\n";
        return 1;
    }
    std::cout << "[PASS] target_filter_skip (non-matching process skipped cleanly)\n";
    return 0;
}

} // namespace

int test_srgb_and_layer_recreate(const std::string& label,
                                 const std::string& host_path,
                                 const std::string& dylib_path,
                                 const std::string& ctl_path,
                                 const std::string& mode_arg,
                                 bool expect_metal4) {
    auto host = spawn_host(
        host_path,
        dylib_path,
        {"--mode", mode_arg, "--frames", "16", "--delay-ms", "15",
         "--resize-frame", "0", "--srgb", "--recreate-layer", "--hold-ms", "350"},
        {"FGMETAL_ENABLE=1", "FGMETAL_METAL4=1", "FGMETAL_LOW_LATENCY=1"});
    if (host.pid <= 0) {
        std::cerr << "[FAIL] " << label << ": spawn failed\n";
        return 1;
    }
    std::string log;
    if (!wait_for_stdout_token(host.stdout_fd, "DONE_FRAMES", 8000, log)) {
        std::cerr << "[FAIL] " << label << ": host hung\n";
        kill(host.pid, SIGKILL);
        wait_host_exit(host);
        return 1;
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(120));
    std::string stats = run_ctl(ctl_path, host.pid, "STATS");
    const int rc = wait_host_exit(host);
    std::uint64_t m3 = 0, m4 = 0, gen_sub = 0, gen_done = 0, fail_open = 0;
    if (rc != 0 ||
        !extract_u64(stats, "metal3_captures", m3) ||
        !extract_u64(stats, "metal4_captures", m4) ||
        !extract_u64(stats, "generated_submitted", gen_sub) ||
        !extract_u64(stats, "generated_completed", gen_done) ||
        !extract_u64(stats, "fail_open_frames", fail_open) ||
        (expect_metal4 ? m4 : m3) < 6 || gen_sub < 4 || gen_done < 4 || fail_open != 0) {
        std::cerr << "[FAIL] " << label << ": rc=" << rc << " stats=" << stats << "\n";
        return 1;
    }
    std::cout << "[PASS] " << label << " (sRGB + layer recreate: gen=" << gen_done
              << " fail_open=" << fail_open << ")\n";
    return 0;
}

int main(int argc, char** argv) {
    if (argc < 4) {
        std::cerr << "Usage: framegen-metal-inject-tests <host> <dylib> <ctl>\n";
        return 2;
    }
    const std::string host_path = argv[1];
    const std::string dylib_path = argv[2];
    const std::string ctl_path = argv[3];

    int fails = 0;
    fails += test_mode("Metal3 cb presentDrawable + IPC + Resize",
                       host_path, dylib_path, ctl_path, "metal3", false, true);
    fails += test_mode("Metal3 drawable present + Resize",
                       host_path, dylib_path, ctl_path, "metal3-drawable", false, false);
    fails += test_mode("Metal4 MTL4CommandQueue signalDrawable + IPC + Resize",
                       host_path, dylib_path, ctl_path, "metal4", true, true);
    fails += test_srgb_and_layer_recreate("Metal3 sRGB + CAMetalLayer Destroy/Recreate",
                                          host_path, dylib_path, ctl_path, "metal3", false);
    fails += test_srgb_and_layer_recreate("Metal4 sRGB + CAMetalLayer Destroy/Recreate",
                                          host_path, dylib_path, ctl_path, "metal4", true);
    fails += test_target_filter_skip(host_path, dylib_path, ctl_path);

    // Regression: redundant per-frame setDrawableSize: with unchanged dims must NOT reset FG!
    {
        auto host = spawn_host(
            host_path, dylib_path,
            {"--mode", "metal3", "--frames", "12", "--delay-ms", "15", "--resize-frame", "0",
             "--redundant-set-size", "--hold-ms", "300"},
            {"FGMETAL_ENABLE=1", "FGMETAL_METAL4=1", "FGMETAL_LOW_LATENCY=1", "FGMETAL_CONTENT_RECT=-4,0,64,64"});
        std::string log;
        if (host.pid <= 0 || !wait_for_stdout_token(host.stdout_fd, "DONE_FRAMES", 6000, log)) {
            std::cerr << "[FAIL] redundant_set_size: host hung\n";
            if (host.pid > 0) { kill(host.pid, SIGKILL); wait_host_exit(host); }
            ++fails;
        } else {
            // Regression for macOS BSD accept() inheriting O_NONBLOCK:
            // Connect to the IPC socket, sleep 15ms BEFORE writing, and verify server waits & replies.
            bool delayed_ipc_ok = false;
            const std::string spath = "/tmp/fgmetal-ctl." + std::to_string(static_cast<int>(host.pid)) + ".sock";
            const int sfd = ::socket(AF_UNIX, SOCK_STREAM, 0);
            if (sfd >= 0) {
                sockaddr_un addr{};
                addr.sun_family = AF_UNIX;
                std::strncpy(addr.sun_path, spath.c_str(), sizeof(addr.sun_path) - 1);
                if (::connect(sfd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) == 0) {
                    std::this_thread::sleep_for(std::chrono::milliseconds(15));
                    const char msg[] = "STATUS\n";
                    if (::write(sfd, msg, sizeof(msg) - 1) == static_cast<ssize_t>(sizeof(msg) - 1)) {
                        char rbuf[512]{};
                        const ssize_t rn = ::read(sfd, rbuf, sizeof(rbuf) - 1);
                        delayed_ipc_ok = (rn > 0 && std::string(rbuf, static_cast<std::size_t>(rn)).find("\"pid\"") != std::string::npos);
                    }
                }
                ::close(sfd);
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(80));
            std::string stats = run_ctl(ctl_path, host.pid, "STATS");
            const int rc = wait_host_exit(host);
            std::uint64_t gen_sub = 0, resizes = 0, fail_open = 0;
            if (rc != 0 || !delayed_ipc_ok ||
                !extract_u64(stats, "generated_submitted", gen_sub) ||
                !extract_u64(stats, "resize_resets", resizes) ||
                !extract_u64(stats, "fail_open_frames", fail_open) ||
                gen_sub < 6 || resizes != 0 || fail_open != 0) {
                std::cerr << "[FAIL] redundant_set_size+delayed_ipc: rc=" << rc
                          << " delayed_ipc=" << delayed_ipc_ok << " stats=" << stats << "\n";
                ++fails;
            } else {
                std::cout << "[PASS] Redundant unchanged setDrawableSize + delayed blocking IPC + negative rect guard (gen="
                          << gen_sub << " resizes=" << resizes << ")\n";
            }
        }
    }

    // Regression: start with FGMETAL_ENABLE=0 (passthrough OFF), then toggle ON via fgmetal-ctl.
    {
        auto host = spawn_host(
            host_path, dylib_path,
            {"--mode", "metal3-drawable", "--frames", "24", "--delay-ms", "20", "--resize-frame", "0", "--hold-ms", "350"},
            {"FGMETAL_ENABLE=0", "FGMETAL_METAL4=1", "FGMETAL_LOW_LATENCY=on",
             "FGMETAL_TARGET_PROCESS=metal3-drawable"});
        std::string log;
        if (host.pid <= 0 || !wait_for_stdout_token(host.stdout_fd, "READY", 4000, log)) {
            std::cerr << "[FAIL] start_off_then_on: host did not emit READY\n";
            if (host.pid > 0) { kill(host.pid, SIGKILL); wait_host_exit(host); }
            ++fails;
        } else {
            std::this_thread::sleep_for(std::chrono::milliseconds(140));
            const std::string s_off = run_ctl(ctl_path, host.pid, "STATUS");
            bool en_off = true;
            std::uint64_t pt_off = 0, gen_off = 0;
            const bool off_ok = extract_bool(s_off, "enabled", en_off) && !en_off &&
                                extract_u64(s_off, "passthrough_frames", pt_off) && pt_off >= 2 &&
                                extract_u64(s_off, "generated_submitted", gen_off) && gen_off == 0;
            const std::string r_on = run_ctl(ctl_path, host.pid, "ON");
            bool en_on = false;
            const bool on_ok = extract_bool(r_on, "enabled", en_on) && en_on;
            const bool done_ok = wait_for_stdout_token(host.stdout_fd, "DONE_FRAMES", 8000, log);
            std::this_thread::sleep_for(std::chrono::milliseconds(150));
            const std::string s_final = run_ctl(ctl_path, host.pid, "STATS");
            const int rc = wait_host_exit(host);
            std::uint64_t gen_sub = 0, gen_done = 0, fail_open = 0;
            if (!off_ok || !on_ok || !done_ok || rc != 0 ||
                !extract_u64(s_final, "generated_submitted", gen_sub) ||
                !extract_u64(s_final, "generated_completed", gen_done) ||
                !extract_u64(s_final, "fail_open_frames", fail_open) ||
                gen_sub < 6 || gen_done < 6 || fail_open != 0) {
                std::cerr << "[FAIL] start_off_then_on: off=" << s_off << " final=" << s_final << " rc=" << rc << "\n";
                ++fails;
            } else {
                std::cout << "[PASS] Start OFF (argv-matched target) -> live ON via fgmetal-ctl (pt_off="
                          << pt_off << " gen_done=" << gen_done << " fail_open=" << fail_open << ")\n";
            }
        }
    }

    // Regression: D3DMetal-style presentAfterMinimumDuration:0.016666667 decoupled presentation
    // + zero-overhead OFF passthrough (must not stall or starve 3-drawable pool).
    {
        const auto t_off_0 = std::chrono::steady_clock::now();
        auto off_host = spawn_host(
            host_path, dylib_path,
            {"--mode", "metal3-drawable", "--present-min-dur", "0.016666667",
             "--frames", "18", "--delay-ms", "2", "--resize-frame", "0", "--hold-ms", "50"},
            {"FGMETAL_ENABLE=0", "FGMETAL_METAL4=1", "FGMETAL_LOW_LATENCY=on"});
        std::string off_log;
        if (off_host.pid <= 0 || !wait_for_stdout_token(off_host.stdout_fd, "DONE_FRAMES", 4000, off_log)) {
            std::cerr << "[FAIL] zero_overhead_off: host hung\n";
            if (off_host.pid > 0) { kill(off_host.pid, SIGKILL); wait_host_exit(off_host); }
            ++fails;
        } else {
            const auto off_elapsed_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::steady_clock::now() - t_off_0).count();
            const std::string st = run_ctl(ctl_path, off_host.pid, "STATS");
            const int rc = wait_host_exit(off_host);
            std::uint64_t pt = 0, gen = 0, fo = 0;
            if (rc != 0 || off_elapsed_ms > 500 ||
                !extract_u64(st, "passthrough_frames", pt) ||
                !extract_u64(st, "generated_submitted", gen) ||
                !extract_u64(st, "fail_open_frames", fo) ||
                pt < 15 || gen != 0 || fo != 0) {
                std::cerr << "[FAIL] zero_overhead_off: elapsed=" << off_elapsed_ms << "ms rc=" << rc << " stats=" << st << "\n";
                ++fails;
            } else {
                std::cout << "[PASS] Zero-overhead OFF passthrough (18 frames in " << off_elapsed_ms
                          << " ms, pt=" << pt << " gen=" << gen << ")\n";
            }
        }

        auto d3dm_host = spawn_host(
            host_path, dylib_path,
            {"--mode", "metal3-drawable", "--present-min-dur", "0.016666667",
             "--frames", "20", "--delay-ms", "20", "--resize-frame", "0", "--hold-ms", "400"},
            {"FGMETAL_ENABLE=1", "FGMETAL_METAL4=1", "FGMETAL_LOW_LATENCY=boost", "FGMETAL_OVERLAY=1"});
        std::string d3dm_log;
        if (d3dm_host.pid <= 0 || !wait_for_stdout_token(d3dm_host.stdout_fd, "READY", 4000, d3dm_log)) {
            std::cerr << "[FAIL] d3dmetal_min_dur_decoupled: did not emit READY\n";
            if (d3dm_host.pid > 0) { kill(d3dm_host.pid, SIGKILL); wait_host_exit(d3dm_host); }
            ++fails;
        } else {
            std::this_thread::sleep_for(std::chrono::milliseconds(160));
            (void)run_ctl(ctl_path, d3dm_host.pid, "OFF");
            std::this_thread::sleep_for(std::chrono::milliseconds(60));
            (void)run_ctl(ctl_path, d3dm_host.pid, "ON");
            const bool done = wait_for_stdout_token(d3dm_host.stdout_fd, "DONE_FRAMES", 8000, d3dm_log);
            std::this_thread::sleep_for(std::chrono::milliseconds(200));
            const std::string st = run_ctl(ctl_path, d3dm_host.pid, "STATS");
            const int rc = wait_host_exit(d3dm_host);
            std::uint64_t gen_done = 0, src = 0, fo = 0, late_m = 0, ovl = 0;
            if (!done || rc != 0 ||
                !extract_u64(st, "generated_completed", gen_done) ||
                !extract_u64(st, "source_presented", src) ||
                !extract_u64(st, "fail_open_frames", fo) ||
                !extract_u64(st, "late_m_drops", late_m) ||
                !extract_u64(st, "overload_skips", ovl) ||
                gen_done < 8 || src < 18 || fo != 0) {
                std::cerr << "[FAIL] d3dmetal_min_dur_decoupled: rc=" << rc << " stats=" << st << "\n";
                ++fails;
            } else {
                std::cout << "[PASS] D3DMetal presentAfterMinimumDuration decoupled presenter + ON->OFF->ON (gen_done="
                          << gen_done << " src=" << src << " late_m=" << late_m << " ovl=" << ovl << " fo=" << fo << ")\n";
            }
        }
    }

    // Worst-case stress: unthrottled burst (--delay-ms 0, low_latency=off) + mid-flight resize +
    // rapid ON/OFF/OVERLAY/ZSAD storm (stresses kMaxQueuedPresentJobs, token ABA safety, and drain).
    {
        auto storm = spawn_host(
            host_path, dylib_path,
            {"--mode", "metal3-drawable", "--present-min-dur", "0.016666667",
             "--frames", "36", "--delay-ms", "0", "--resize-frame", "16", "--hold-ms", "300"},
            {"FGMETAL_ENABLE=1", "FGMETAL_METAL4=1", "FGMETAL_LOW_LATENCY=off"});
        std::string storm_log;
        if (storm.pid <= 0 || !wait_for_stdout_token(storm.stdout_fd, "READY", 4000, storm_log)) {
            std::cerr << "[FAIL] burst_resize_toggle_storm: did not emit READY\n";
            if (storm.pid > 0) { kill(storm.pid, SIGKILL); wait_host_exit(storm); }
            ++fails;
        } else {
            const char* cmds[] = {"OVERLAY ON", "OFF", "ZSAD ON", "ON", "OVERLAY OFF", "OFF", "ON", "ZSAD OFF"};
            for (const char* c : cmds) {
                (void)run_ctl(ctl_path, storm.pid, c);
                std::this_thread::sleep_for(std::chrono::milliseconds(15));
            }
            const bool done = wait_for_stdout_token(storm.stdout_fd, "DONE_FRAMES", 8000, storm_log);
            std::this_thread::sleep_for(std::chrono::milliseconds(150));
            const std::string st = run_ctl(ctl_path, storm.pid, "STATS");
            const int rc = wait_host_exit(storm);
            std::uint64_t m3 = 0, src = 0, resizes = 0;
            if (!done || rc != 0 ||
                !extract_u64(st, "metal3_captures", m3) ||
                !extract_u64(st, "source_presented", src) ||
                !extract_u64(st, "resize_resets", resizes) ||
                m3 < 30 || src < 20 || resizes < 1) {
                std::cerr << "[FAIL] burst_resize_toggle_storm: done=" << done << " rc=" << rc << " stats=" << st << "\n";
                ++fails;
            } else {
                std::cout << "[PASS] Unthrottled burst + mid-flight resize + rapid ON/OFF/ZSAD/OVERLAY storm (m3="
                          << m3 << " src=" << src << " resizes=" << resizes << ")\n";
            }
        }
    }

    // Regression: fgmetal-ctl must reject 64->32 bit overflowing --pid values (4294967295 -> -1).
    {
        pid_t p = fork();
        if (p == 0) {
            int dn = open("/dev/null", O_WRONLY);
            if (dn >= 0) { dup2(dn, STDOUT_FILENO); dup2(dn, STDERR_FILENO); close(dn); }
            execl(ctl_path.c_str(), ctl_path.c_str(), "--pid", "4294967295", "STATUS", static_cast<char*>(nullptr));
            _exit(127);
        }
        int status = 0;
        waitpid(p, &status, 0);
        if (!WIFEXITED(status) || WEXITSTATUS(status) != 2) {
            std::cerr << "[FAIL] fgmetal-ctl overflow --pid did not exit 2\n";
            ++fails;
        } else {
            std::cout << "[PASS] fgmetal-ctl rejects 64->32 bit overflowing --pid\n";
        }
    }

    return fails == 0 ? 0 : 1;
}
