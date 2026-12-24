// SPDX-License-Identifier: Apache-2.0
// Verifies end-to-end POSIX shared-memory Reflex bridge between the C ABI
// client (`fgmetal_reflex_*`) and `framegen::pacing::LowLatencyController`.
#include "fgmetal_reflex.h"
#include "../metal-inject/reflex_shm.hpp"
#include "framegen/low_latency.hpp"

#include <atomic>
#include <cstdint>
#include <fcntl.h>
#include <iostream>
#include <sys/mman.h>
#include <thread>
#include <unistd.h>

int main() {
    const int pid = static_cast<int>(getpid());
    fgmetal_reflex_ctx_t* host = fgmetal_reflex_open(pid, true);
    if (!host) {
        std::cerr << "[FAIL] fgmetal_reflex_open(create=true) failed\n";
        return 1;
    }

    // Open second client handle (simulating Wine Reflex shim attaching to host shm)
    fgmetal_reflex_ctx_t* client = fgmetal_reflex_open(pid, false);
    if (!client) {
        std::cerr << "[FAIL] fgmetal_reflex_open(create=false) failed\n";
        fgmetal_reflex_close(host);
        return 1;
    }

    // 1. Client sets Reflex On+Boost + 120 FPS cap (8333 us)
    fgmetal_reflex_sleep_params_t sp{};
    sp.low_latency_mode = true;
    sp.low_latency_boost = true;
    sp.minimum_interval_us = 8333;
    sp.use_markers_to_optimize = true;
    if (!fgmetal_reflex_set_sleep_mode(client, &sp)) {
        std::cerr << "[FAIL] set_sleep_mode failed\n";
        fgmetal_reflex_close(client);
        fgmetal_reflex_close(host);
        return 1;
    }

    // 2. Client pushes markers for 3 frames
    for (std::uint64_t f = 1; f <= 3; ++f) {
        const std::int64_t base = static_cast<std::int64_t>(f) * 16'666'667LL;
        fgmetal_reflex_set_marker(client, f, FGMETAL_MARKER_SIMULATION_START, base);
        fgmetal_reflex_set_marker(client, f, FGMETAL_MARKER_RENDER_SUBMIT_START, base + 2'000'000LL);
        fgmetal_reflex_set_marker(client, f, FGMETAL_MARKER_PRESENT_END, base + 14'000'000LL);
    }

    // 3. Host reads shm directly and feeds LowLatencyController
    char name[64]{};
    fgmetal_reflex_shm_name(pid, name, sizeof(name));
    int fd = shm_open(name, O_RDWR, 0600);
    if (fd < 0) {
        std::cerr << "[FAIL] host shm_open failed\n";
        fgmetal_reflex_close(client);
        fgmetal_reflex_close(host);
        return 1;
    }
    auto* shm = static_cast<FgMetalReflexShm*>(
        mmap(nullptr, sizeof(FgMetalReflexShm), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0));
    close(fd);
    if (shm == MAP_FAILED) {
        std::cerr << "[FAIL] host mmap failed\n";
        fgmetal_reflex_close(client);
        fgmetal_reflex_close(host);
        return 1;
    }

    framegen::pacing::LowLatencyController ll{};
    const std::uint64_t wseq = shm->marker_write_seq.load(std::memory_order_acquire);
    if (wseq != 9u || shm->sleep_mode.load(std::memory_order_acquire) != FGMETAL_SLEEP_ON_BOOST) {
        std::cerr << "[FAIL] marker_write_seq=" << wseq << " sleep_mode=" << shm->sleep_mode.load() << "\n";
        munmap(shm, sizeof(FgMetalReflexShm));
        fgmetal_reflex_close(client);
        fgmetal_reflex_close(host);
        return 1;
    }
    for (std::uint64_t i = 0; i < wseq; ++i) {
        const auto& m = shm->markers[i % FGMETAL_REFLEX_MARKER_RING];
        ll.note_marker(m.frame_id.load(std::memory_order_relaxed),
                       static_cast<framegen::pacing::LatencyMarkerKind>(m.kind.load(std::memory_order_relaxed)),
                       m.timestamp_ns.load(std::memory_order_relaxed));
    }

    // Publish telemetry back through shm -> client reads via fgmetal_reflex_get_latency
    const auto tel = ll.telemetry();
    shm->fg_active.store(1u, std::memory_order_relaxed);
    shm->recommended_sleep_us.store(2000u, std::memory_order_relaxed);
    shm->sim_to_present_p50_us.store(
        static_cast<std::uint64_t>(tel.sim_to_present_p50_ns / 1000LL), std::memory_order_relaxed);

    fgmetal_reflex_latency_report_t rep{};
    if (!fgmetal_reflex_get_latency(client, &rep) ||
        rep.fg_active != 1u ||
        rep.recommended_sleep_us != 2000u ||
        rep.sim_to_present_p50_us < 10000u) {
        std::cerr << "[FAIL] get_latency mismatch: fg=" << rep.fg_active
                  << " sleep_us=" << rep.recommended_sleep_us
                  << " p50_us=" << rep.sim_to_present_p50_us << "\n";
        munmap(shm, sizeof(FgMetalReflexShm));
        fgmetal_reflex_close(client);
        fgmetal_reflex_close(host);
        return 1;
    }

    // 4. Verify fgmetal_reflex_sleep waits ~2 ms (precision hybrid sleep)
    const uint64_t slept_us = fgmetal_reflex_sleep(client);
    if (slept_us < 1500u || slept_us > 15000u) {
        std::cerr << "[FAIL] fgmetal_reflex_sleep unexpected duration: " << slept_us << " us\n";
        munmap(shm, sizeof(FgMetalReflexShm));
        fgmetal_reflex_close(client);
        fgmetal_reflex_close(host);
        return 1;
    }

    munmap(shm, sizeof(FgMetalReflexShm));
    fgmetal_reflex_close(client);
    fgmetal_reflex_close(host);

    // 5. Regression: negative pid rejected, concurrent O_CREAT|O_EXCL exclusivity,
    //    and multi-thread fgmetal_reflex_set_marker zero-lost-write stress.
    if (fgmetal_reflex_open(-1, true) != nullptr) {
        std::cerr << "[FAIL] negative target_pid was not rejected\n";
        return 1;
    }
    fgmetal_reflex_ctx_t* h1 = fgmetal_reflex_open(pid, true);
    fgmetal_reflex_ctx_t* h2 = fgmetal_reflex_open(pid, true); // Must attach, not clobber or double-unlink!
    if (!h1 || !h2) {
        std::cerr << "[FAIL] concurrent O_CREAT|O_EXCL open failed\n";
        fgmetal_reflex_close(h2); fgmetal_reflex_close(h1);
        return 1;
    }
    std::thread w1([&] {
        for (std::uint64_t i = 1; i <= 200; ++i)
            fgmetal_reflex_set_marker(h1, i, FGMETAL_MARKER_SIMULATION_START, static_cast<std::int64_t>(i * 1000));
    });
    std::thread w2([&] {
        for (std::uint64_t i = 201; i <= 400; ++i)
            fgmetal_reflex_set_marker(h2, i, FGMETAL_MARKER_RENDER_SUBMIT_END, static_cast<std::int64_t>(i * 1000));
    });
    w1.join();
    w2.join();
    // Verify h2 closing does NOT unlink the segment owned by h1!
    fgmetal_reflex_close(h2);
    int check_fd = shm_open(name, O_RDWR, 0600);
    if (check_fd < 0) {
        std::cerr << "[FAIL] non-owner handle unlinked live SHM\n";
        fgmetal_reflex_close(h1);
        return 1;
    }
    auto* shm2 = static_cast<FgMetalReflexShm*>(
        mmap(nullptr, sizeof(FgMetalReflexShm), PROT_READ | PROT_WRITE, MAP_SHARED, check_fd, 0));
    close(check_fd);
    const auto final_seq = (shm2 != MAP_FAILED) ? shm2->marker_write_seq.load(std::memory_order_acquire) : 0ULL;
    if (shm2 != MAP_FAILED) munmap(shm2, sizeof(FgMetalReflexShm));
    fgmetal_reflex_close(h1);
    if (final_seq != 400ULL) {
        std::cerr << "[FAIL] multi-thread marker writes lost updates: seq=" << final_seq << " (expected 400)\n";
        return 1;
    }

    std::cout << "[PASS] Wine Reflex SHM Bridge (markers=" << wseq
              << " p50_us=" << rep.sim_to_present_p50_us
              << " slept_us=" << slept_us << ")\n";
    return 0;
}
