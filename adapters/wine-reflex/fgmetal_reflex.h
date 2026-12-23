/* SPDX-License-Identifier: Apache-2.0
 * Wine / NVAPI Reflex & LatencyFleX Bridge C ABI for FG-Metal.
 *
 * Clean-room Apache-2.0 C interface compatible with MIT shims such as
 * optiscaler/fakenvapi, jp7677/dxvk-nvapi, and DuolaD/MetalStream.
 * Communicates over lock-free POSIX shared memory (`/fgmetal_rfx_<pid>`)
 * with `libfgmetal_inject.dylib`'s `LowLatencyController`.
 */
#ifndef FGMETAL_WINE_REFLEX_H
#define FGMETAL_WINE_REFLEX_H

#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct fgmetal_reflex_ctx fgmetal_reflex_ctx_t;

typedef struct fgmetal_reflex_sleep_params {
    bool low_latency_mode;
    bool low_latency_boost;
    uint32_t minimum_interval_us; /* 0 = auto VRR/FG cap, >0 = explicit frame cap */
    bool use_markers_to_optimize;
} fgmetal_reflex_sleep_params_t;

typedef struct fgmetal_reflex_latency_report {
    uint32_t fg_active;
    uint32_t recommended_sleep_us;
    uint64_t gpu_frame_time_us;
    uint64_t fg_gpu_time_us;
    uint64_t queue_wait_us;
    uint64_t sim_to_present_p50_us;
    uint64_t frames_paced;
} fgmetal_reflex_latency_report_t;

/* Opens (or creates if `create_if_missing` is true) the shared-memory bridge
 * for `target_pid` (0 = current process). */
fgmetal_reflex_ctx_t* fgmetal_reflex_open(int target_pid, bool create_if_missing);

/* Closes the handle (unlinks shm only if this context created it). */
void fgmetal_reflex_close(fgmetal_reflex_ctx_t* ctx);

/* Mirrors NvAPI_D3D_SetSleepMode. */
bool fgmetal_reflex_set_sleep_mode(fgmetal_reflex_ctx_t* ctx,
                                   const fgmetal_reflex_sleep_params_t* params);

/* Mirrors NvAPI_D3D_Sleep: executes just-in-time hybrid sleep before input
 * sampling to drain CPU->GPU render queues while honoring FG headroom.
 * Returns actual microseconds waited. */
uint64_t fgmetal_reflex_sleep(fgmetal_reflex_ctx_t* ctx);

/* Mirrors NvAPI_D3D_SetLatencyMarker (`kind` uses FgMetalReflexMarkerKind). */
bool fgmetal_reflex_set_marker(fgmetal_reflex_ctx_t* ctx,
                               uint64_t frame_id,
                               uint32_t kind,
                               int64_t timestamp_ns);

/* Mirrors NvAPI_D3D_GetLatency. */
bool fgmetal_reflex_get_latency(const fgmetal_reflex_ctx_t* ctx,
                                fgmetal_reflex_latency_report_t* out_report);

#ifdef __cplusplus
}
#endif

#endif /* FGMETAL_WINE_REFLEX_H */
