/* SPDX-License-Identifier: Apache-2.0
 * Clean C-ABI Metal Frame-Generation & Low-Latency Adapter for DXMT.
 *
 * Strictly license-separated dynamic/C boundary (Apache-2.0): DXMT (LGPL-2.1+)
 * can `dlopen` or link against `libfgmetal_dxmt_adapter.dylib` with zero
 * source-level coupling, passing GPU-resident `id<MTLTexture>` backbuffers and
 * `id<MTLSharedEvent>` sync points without `CAMetalDisplayLink` blocking or
 * CPU pixel readback.
 */
#ifndef FGMETAL_DXMT_ADAPTER_H
#define FGMETAL_DXMT_ADAPTER_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct fgmetal_dxmt_session fgmetal_dxmt_session_t;

typedef struct fgmetal_dxmt_config {
    bool enabled;
    bool use_metal4;
    bool hud_protection;
    bool use_zsad;
    uint32_t low_latency_mode; /* 0 = off, 1 = on, 2 = boost */
    double display_refresh_hz;
    double explicit_fps_cap;   /* 0 = auto VRR/FG cap */
} fgmetal_dxmt_config_t;

typedef struct fgmetal_dxmt_frame_submit {
    void* backbuffer_texture;    /* id<MTLTexture> (GPU-resident) */
    void* producer_event;        /* optional id<MTLSharedEvent> */
    uint64_t producer_event_val;
    uint64_t frame_sequence;
    int64_t timestamp_ns;
    bool reset_history;
} fgmetal_dxmt_frame_submit_t;

typedef struct fgmetal_dxmt_frame_result {
    bool generated;              /* false on first frame / passthrough / disabled */
    void* interpolated_texture;  /* borrowed id<MTLTexture> valid while session alive */
    void* completion_event;      /* borrowed id<MTLSharedEvent> */
    uint64_t completion_value;
    int64_t recommended_half_period_ns;
} fgmetal_dxmt_frame_result_t;

typedef struct fgmetal_dxmt_stats {
    uint64_t frames_submitted;
    uint64_t frames_generated;
    uint64_t passthrough_frames;
    uint64_t resize_resets;
    double gpu_frame_ms;
    double fg_gpu_ms;
    double queue_wait_ms;
    double effective_source_cap_hz;
} fgmetal_dxmt_stats_t;

fgmetal_dxmt_session_t* fgmetal_dxmt_create(void* native_mtl_device,
                                            const fgmetal_dxmt_config_t* config);

void fgmetal_dxmt_destroy(fgmetal_dxmt_session_t* session);

void fgmetal_dxmt_update_config(fgmetal_dxmt_session_t* session,
                                const fgmetal_dxmt_config_t* config);

/* Runs just-in-time low-latency queue-drain sleep before starting a frame.
 * Returns nanoseconds waited. */
int64_t fgmetal_dxmt_begin_frame(fgmetal_dxmt_session_t* session, uint64_t frame_sequence);

/* Submits a GPU-resident swapchain backbuffer asynchronously.
 * Copies into an immutable private GPU ring slot (zero CPU readback) when the
 * caller provides a command buffer, or wraps `backbuffer_texture` directly
 * when the caller guarantees distinct immutable ring backbuffers. */
bool fgmetal_dxmt_submit_present(fgmetal_dxmt_session_t* session,
                                 const fgmetal_dxmt_frame_submit_t* submit,
                                 fgmetal_dxmt_frame_result_t* out_result);

void fgmetal_dxmt_note_gpu_complete(fgmetal_dxmt_session_t* session,
                                    uint64_t frame_sequence,
                                    int64_t gpu_start_ns,
                                    int64_t gpu_end_ns);

void fgmetal_dxmt_reset(fgmetal_dxmt_session_t* session);

bool fgmetal_dxmt_get_stats(const fgmetal_dxmt_session_t* session,
                            fgmetal_dxmt_stats_t* out_stats);

#ifdef __cplusplus
}
#endif

#endif /* FGMETAL_DXMT_ADAPTER_H */
