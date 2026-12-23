/* SPDX-License-Identifier: Apache-2.0 */
#include "fgmetal_reflex.h"
#include "../metal-inject/reflex_shm.hpp"

#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

struct fgmetal_reflex_ctx {
    int fd;
    bool owns_shm;
    char shm_name[64];
    FgMetalReflexShm* shm;
    int64_t last_sleep_end_ns;
};

static int64_t fgmetal_monotonic_ns(void) {
    struct timespec ts;
#ifdef CLOCK_UPTIME_RAW
    clock_gettime(CLOCK_UPTIME_RAW, &ts);
#else
    clock_gettime(CLOCK_MONOTONIC, &ts);
#endif
    return (int64_t)ts.tv_sec * 1000000000LL + (int64_t)ts.tv_nsec;
}

static void fgmetal_hybrid_sleep_ns(int64_t duration_ns) {
    if (duration_ns <= 0) return;
    const int64_t target_ns = fgmetal_monotonic_ns() + duration_ns;
    const int64_t spin_margin_ns = 150000LL; /* 0.15 ms precision spin tail */

    int64_t remaining = duration_ns;
    if (remaining > spin_margin_ns) {
        int64_t sleep_ns = remaining - spin_margin_ns;
        struct timespec req;
        req.tv_sec = (time_t)(sleep_ns / 1000000000LL);
        req.tv_nsec = (long)(sleep_ns % 1000000000LL);
        while (nanosleep(&req, &req) == -1 && errno == EINTR) {
        }
    }
    while (fgmetal_monotonic_ns() < target_ns) {
#if defined(__aarch64__)
        __asm__ volatile("yield" ::: "memory");
#elif defined(__x86_64__)
        __asm__ volatile("pause" ::: "memory");
#endif
    }
}

fgmetal_reflex_ctx_t* fgmetal_reflex_open(int target_pid, bool create_if_missing) {
    int pid = (target_pid > 0) ? target_pid : (int)getpid();
    fgmetal_reflex_ctx_t* ctx = (fgmetal_reflex_ctx_t*)calloc(1, sizeof(*ctx));
    if (!ctx) return NULL;
    ctx->fd = -1;

    fgmetal_reflex_shm_name(pid, ctx->shm_name, sizeof(ctx->shm_name));
    int fd = shm_open(ctx->shm_name, O_RDWR, 0600);
    bool created = false;
    if (fd < 0 && create_if_missing) {
        fd = shm_open(ctx->shm_name, O_CREAT | O_RDWR, 0600);
        if (fd >= 0) {
            if (ftruncate(fd, (off_t)sizeof(FgMetalReflexShm)) != 0) {
                close(fd);
                shm_unlink(ctx->shm_name);
                free(ctx);
                return NULL;
            }
            created = true;
        }
    }
    if (fd < 0) {
        free(ctx);
        return NULL;
    }

    void* mem = mmap(NULL, sizeof(FgMetalReflexShm), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (mem == MAP_FAILED) {
        close(fd);
        if (created) shm_unlink(ctx->shm_name);
        free(ctx);
        return NULL;
    }

    ctx->fd = fd;
    ctx->owns_shm = created;
    ctx->shm = (FgMetalReflexShm*)mem;
    if (created) {
        memset(ctx->shm, 0, sizeof(*ctx->shm));
        ctx->shm->version = FGMETAL_REFLEX_SHM_VERSION;
        ctx->shm->host_pid = (uint32_t)pid;
        /* Publish magic last with release semantics so concurrent readers never
         * observe a half-initialized segment. */
        atomic_store_explicit(&ctx->shm->magic, FGMETAL_REFLEX_SHM_MAGIC, memory_order_release);
    } else if (atomic_load_explicit(&ctx->shm->magic, memory_order_acquire) != FGMETAL_REFLEX_SHM_MAGIC ||
               ctx->shm->version != FGMETAL_REFLEX_SHM_VERSION) {
        munmap(ctx->shm, sizeof(FgMetalReflexShm));
        close(fd);
        free(ctx);
        return NULL;
    }
    return ctx;
}

void fgmetal_reflex_close(fgmetal_reflex_ctx_t* ctx) {
    if (!ctx) return;
    if (ctx->shm) {
        munmap(ctx->shm, sizeof(FgMetalReflexShm));
        ctx->shm = NULL;
    }
    if (ctx->fd >= 0) {
        close(ctx->fd);
        ctx->fd = -1;
    }
    if (ctx->owns_shm && ctx->shm_name[0] != '\0') {
        shm_unlink(ctx->shm_name);
    }
    free(ctx);
}

bool fgmetal_reflex_set_sleep_mode(fgmetal_reflex_ctx_t* ctx,
                                   const fgmetal_reflex_sleep_params_t* params) {
    if (!ctx || !ctx->shm || !params) return false;
    uint32_t mode = FGMETAL_SLEEP_OFF;
    if (params->low_latency_mode) {
        mode = params->low_latency_boost ? FGMETAL_SLEEP_ON_BOOST : FGMETAL_SLEEP_ON;
    }
    atomic_store_explicit(&ctx->shm->sleep_mode, mode, memory_order_relaxed);
    atomic_store_explicit(&ctx->shm->min_interval_us, params->minimum_interval_us, memory_order_relaxed);
    atomic_fetch_add_explicit(&ctx->shm->sleep_mode_gen, 1ULL, memory_order_release);
    return true;
}

uint64_t fgmetal_reflex_sleep(fgmetal_reflex_ctx_t* ctx) {
    if (!ctx || !ctx->shm) return 0;
    const uint32_t mode = atomic_load_explicit(&ctx->shm->sleep_mode, memory_order_acquire);
    atomic_fetch_add_explicit(&ctx->shm->sleep_requests, 1ULL, memory_order_relaxed);
    if (mode == FGMETAL_SLEEP_OFF) {
        ctx->last_sleep_end_ns = fgmetal_monotonic_ns();
        return 0;
    }

    const int64_t start_ns = fgmetal_monotonic_ns();
    int64_t sleep_ns = (int64_t)atomic_load_explicit(&ctx->shm->recommended_sleep_us, memory_order_relaxed) * 1000LL;

    /* Also honor explicit minimum_interval_us cap when running standalone. */
    const uint32_t min_us = atomic_load_explicit(&ctx->shm->min_interval_us, memory_order_relaxed);
    if (min_us > 0 && ctx->last_sleep_end_ns > 0) {
        const int64_t elapsed = start_ns - ctx->last_sleep_end_ns;
        const int64_t min_ns = (int64_t)min_us * 1000LL;
        if (elapsed < min_ns && (min_ns - elapsed) > sleep_ns) {
            sleep_ns = min_ns - elapsed;
        }
    }

    /* Cap individual Reflex sleep to 50 ms so UI never appears stalled. */
    if (sleep_ns > 50000000LL) sleep_ns = 50000000LL;
    if (sleep_ns > 0) {
        fgmetal_hybrid_sleep_ns(sleep_ns);
    }

    const int64_t end_ns = fgmetal_monotonic_ns();
    ctx->last_sleep_end_ns = end_ns;
    return (end_ns > start_ns) ? (uint64_t)((end_ns - start_ns) / 1000LL) : 0ULL;
}

bool fgmetal_reflex_set_marker(fgmetal_reflex_ctx_t* ctx,
                               uint64_t frame_id,
                               uint32_t kind,
                               int64_t timestamp_ns) {
    if (!ctx || !ctx->shm || kind > FGMETAL_MARKER_FG_INTERPOLATED_PRESENT) return false;
    const uint64_t seq = atomic_load_explicit(&ctx->shm->marker_write_seq, memory_order_relaxed);
    FgMetalReflexMarkerEntry* slot = &ctx->shm->markers[seq % FGMETAL_REFLEX_MARKER_RING];
    slot->frame_id = frame_id;
    slot->timestamp_ns = (timestamp_ns > 0) ? timestamp_ns : fgmetal_monotonic_ns();
    slot->kind = kind;
    slot->reserved = 0;
    atomic_store_explicit(&ctx->shm->marker_write_seq, seq + 1ULL, memory_order_release);
    return true;
}

bool fgmetal_reflex_get_latency(const fgmetal_reflex_ctx_t* ctx,
                                fgmetal_reflex_latency_report_t* out_report) {
    if (!ctx || !ctx->shm || !out_report) return false;
    out_report->fg_active = atomic_load_explicit(&ctx->shm->fg_active, memory_order_relaxed);
    out_report->recommended_sleep_us = atomic_load_explicit(&ctx->shm->recommended_sleep_us, memory_order_relaxed);
    out_report->gpu_frame_time_us = atomic_load_explicit(&ctx->shm->gpu_frame_time_us, memory_order_relaxed);
    out_report->fg_gpu_time_us = atomic_load_explicit(&ctx->shm->fg_gpu_time_us, memory_order_relaxed);
    out_report->queue_wait_us = atomic_load_explicit(&ctx->shm->queue_wait_us, memory_order_relaxed);
    out_report->sim_to_present_p50_us = atomic_load_explicit(&ctx->shm->sim_to_present_p50_us, memory_order_relaxed);
    out_report->frames_paced = atomic_load_explicit(&ctx->shm->frames_paced, memory_order_relaxed);
    return true;
}
