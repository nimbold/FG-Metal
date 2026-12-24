// SPDX-License-Identifier: Apache-2.0
// Shared-memory IPC contract between Wine/DXGI Reflex/LatencyFleX shims
// (adapters/wine-reflex/) and the native macOS Metal interposer
// (adapters/metal-inject/). Pure C11/C++23 compatible header with zero
// proprietary dependencies.
#pragma once

#include <stdint.h>
#include <stddef.h>
#include <stdio.h>

#ifdef __cplusplus
#include <atomic>
#define FGMETAL_ATOMIC(T) std::atomic<T>
#else
#include <stdatomic.h>
#define FGMETAL_ATOMIC(T) _Atomic(T)
#endif

#define FGMETAL_REFLEX_SHM_MAGIC   0x46474D5258303032ULL /* "FGMRX002" */
#define FGMETAL_REFLEX_SHM_VERSION 2u
#define FGMETAL_REFLEX_MARKER_RING 64u

/* Mirror of framegen::pacing::LatencyMarkerKind for C callers */
enum FgMetalReflexMarkerKind {
    FGMETAL_MARKER_SIMULATION_START        = 0,
    FGMETAL_MARKER_SIMULATION_END          = 1,
    FGMETAL_MARKER_RENDER_SUBMIT_START     = 2,
    FGMETAL_MARKER_RENDER_SUBMIT_END       = 3,
    FGMETAL_MARKER_PRESENT_START           = 4,
    FGMETAL_MARKER_PRESENT_END             = 5,
    FGMETAL_MARKER_INPUT_SAMPLE            = 6,
    FGMETAL_MARKER_FG_INTERPOLATED_PRESENT = 7,
};

enum FgMetalReflexSleepMode {
    FGMETAL_SLEEP_OFF      = 0,
    FGMETAL_SLEEP_ON       = 1,
    FGMETAL_SLEEP_ON_BOOST = 2,
};

typedef struct FgMetalReflexMarkerEntry {
    FGMETAL_ATOMIC(uint64_t) frame_id;
    FGMETAL_ATOMIC(int64_t)  timestamp_ns;
    FGMETAL_ATOMIC(uint32_t) kind;
    FGMETAL_ATOMIC(uint32_t) reserved;
} FgMetalReflexMarkerEntry;

typedef struct FgMetalReflexShm {
    /* Published last with memory_order_release after zeroing the segment. */
    FGMETAL_ATOMIC(uint64_t) magic;
    uint32_t version;
    uint32_t host_pid;

    /* Written by Wine/game Reflex shim -> read by libfgmetal_inject */
    FGMETAL_ATOMIC(uint32_t) sleep_mode;       /* FgMetalReflexSleepMode */
    FGMETAL_ATOMIC(uint32_t) min_interval_us;  /* explicit FPS cap (0 = auto) */
    FGMETAL_ATOMIC(uint64_t) sleep_mode_gen;   /* incremented on SetSleepMode */
    FGMETAL_ATOMIC(uint64_t) marker_write_seq; /* monotonic index into markers[] */
    FGMETAL_ATOMIC(uint64_t) sleep_requests;   /* incremented by NvAPI_D3D_Sleep */

    /* Written by libfgmetal_inject -> read by Wine/game Reflex shim */
    FGMETAL_ATOMIC(uint32_t) fg_active;
    FGMETAL_ATOMIC(uint32_t) recommended_sleep_us;
    FGMETAL_ATOMIC(uint64_t) gpu_frame_time_us;
    FGMETAL_ATOMIC(uint64_t) fg_gpu_time_us;
    FGMETAL_ATOMIC(uint64_t) queue_wait_us;
    FGMETAL_ATOMIC(uint64_t) sim_to_present_p50_us;
    FGMETAL_ATOMIC(uint64_t) frames_paced;

    /* Lock-free SPSC marker ring (verified via post-read seq recheck) */
    FgMetalReflexMarkerEntry markers[FGMETAL_REFLEX_MARKER_RING];
} FgMetalReflexShm;

/* Builds the macOS POSIX shm name (fits well inside PSHMNAMLEN = 31). */
static inline int fgmetal_reflex_shm_name(int pid, char* buf, size_t buf_len) {
    return snprintf(buf, buf_len, "/fgmetal_rfx_%d", pid);
}
