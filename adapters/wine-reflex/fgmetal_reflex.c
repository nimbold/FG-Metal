/* SPDX-License-Identifier: Apache-2.0 */
#include "fgmetal_reflex.h"
#include "../metal-inject/reflex_shm.hpp"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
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
    _Atomic(int64_t) last_sleep_end_ns;
};

/* Serializes same-process multi-thread marker & sleep-mode writes. */
static pthread_mutex_t g_marker_write_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_sleep_mode_lock = PTHREAD_MUTEX_INITIALIZER;

static int64_t fgmetal_monotonic_ns(void) {
    struct timespec ts = {0, 0};
#ifdef CLOCK_UPTIME_RAW
    if (clock_gettime(CLOCK_UPTIME_RAW, &ts) != 0) return 0;
#else
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
#endif
    return (int64_t)ts.tv_sec * 1000000000LL + (int64_t)ts.tv_nsec;
}

static void fgmetal_sleep_tiny_us(long us) {
    struct timespec req = {0, us * 1000L};
    while (nanosleep(&req, &req) == -1 && errno == EINTR) {}
}

static int fgmetal_shm_open_retry(const char* name, int oflag, mode_t mode) {
    int fd;
    do { fd = shm_open(name, oflag, mode); } while (fd < 0 && errno == EINTR);
    return fd;
}

static int fgmetal_ftruncate_retry(int fd, off_t size) {
    int rc;
    do { rc = ftruncate(fd, size); } while (rc != 0 && errno == EINTR);
    return rc;
}

static void fgmetal_hybrid_sleep_ns(int64_t duration_ns) {
    if (duration_ns <= 0) return;
    const int64_t target_ns = fgmetal_monotonic_ns() + duration_ns;
    const int64_t spin_margin_ns = 150000LL;
    if (duration_ns > spin_margin_ns) {
        const int64_t sleep_ns = duration_ns - spin_margin_ns;
        struct timespec req = {(time_t)(sleep_ns / 1000000000LL), (long)(sleep_ns % 1000000000LL)};
        while (nanosleep(&req, &req) == -1 && errno == EINTR) {}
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
    if (target_pid < 0) return NULL;
    const int pid = (target_pid > 0) ? target_pid : (int)getpid();
    fgmetal_reflex_ctx_t* ctx = (fgmetal_reflex_ctx_t*)calloc(1, sizeof(*ctx));
    if (!ctx) return NULL;
    ctx->fd = -1;

    fgmetal_reflex_shm_name(pid, ctx->shm_name, sizeof(ctx->shm_name));
    int fd = -1;
    bool created = false;
    bool recovered_stale = false;
    for (int open_try = 0; open_try < 4; ++open_try) {
        fd = -1;
        created = false;
        if (create_if_missing) {
            fd = fgmetal_shm_open_retry(ctx->shm_name, O_CREAT | O_EXCL | O_RDWR, 0600);
            if (fd >= 0) {
                if (fgmetal_ftruncate_retry(fd, (off_t)sizeof(FgMetalReflexShm)) != 0) {
                    close(fd);
                    shm_unlink(ctx->shm_name);
                    free(ctx);
                    return NULL;
                }
                created = true;
            } else if (errno == EEXIST) {
                fd = fgmetal_shm_open_retry(ctx->shm_name, O_RDWR, 0600);
                if (fd < 0 && errno == ENOENT) continue;
            }
        } else {
            fd = fgmetal_shm_open_retry(ctx->shm_name, O_RDWR, 0600);
        }
        if (fd < 0) { free(ctx); return NULL; }

        if (!created) {
            struct stat st;
            bool sized_ok = false;
            for (int attempt = 0; attempt < 25; ++attempt) {
                if (fstat(fd, &st) == 0 && st.st_size >= (off_t)sizeof(FgMetalReflexShm)) {
                    sized_ok = true;
                    break;
                }
                fgmetal_sleep_tiny_us(200);
            }
            if (!sized_ok) {
                close(fd);
                if (create_if_missing && !recovered_stale) {
                    recovered_stale = true;
                    shm_unlink(ctx->shm_name);
                    continue;
                }
                free(ctx);
                return NULL;
            }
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
            atomic_store_explicit(&ctx->shm->magic, FGMETAL_REFLEX_SHM_MAGIC, memory_order_release);
            return ctx;
        }

        bool ready = false;
        for (int attempt = 0; attempt < 25; ++attempt) {
            if (atomic_load_explicit(&ctx->shm->magic, memory_order_acquire) == FGMETAL_REFLEX_SHM_MAGIC &&
                ctx->shm->version == FGMETAL_REFLEX_SHM_VERSION) {
                ready = true;
                break;
            }
            fgmetal_sleep_tiny_us(200);
        }
        if (ready) return ctx;

        munmap(ctx->shm, sizeof(FgMetalReflexShm));
        ctx->shm = NULL;
        close(fd);
        ctx->fd = -1;
        if (create_if_missing && !recovered_stale) {
            recovered_stale = true;
            shm_unlink(ctx->shm_name);
            continue;
        }
        free(ctx);
        return NULL;
    }
    free(ctx);
    return NULL;
}

void fgmetal_reflex_close(fgmetal_reflex_ctx_t* ctx) {
    if (!ctx) return;
    if (ctx->shm) { munmap(ctx->shm, sizeof(FgMetalReflexShm)); ctx->shm = NULL; }
    if (ctx->fd >= 0) { close(ctx->fd); ctx->fd = -1; }
    if (ctx->owns_shm && ctx->shm_name[0] != '\0') shm_unlink(ctx->shm_name);
    free(ctx);
}

bool fgmetal_reflex_set_sleep_mode(fgmetal_reflex_ctx_t* ctx, const fgmetal_reflex_sleep_params_t* params) {
    if (!ctx || !ctx->shm || !params) return false;
    const uint32_t mode = params->low_latency_mode
        ? (params->low_latency_boost ? FGMETAL_SLEEP_ON_BOOST : FGMETAL_SLEEP_ON)
        : FGMETAL_SLEEP_OFF;
    pthread_mutex_lock(&g_sleep_mode_lock);
    atomic_store_explicit(&ctx->shm->sleep_mode, mode, memory_order_relaxed);
    atomic_store_explicit(&ctx->shm->min_interval_us, params->minimum_interval_us, memory_order_relaxed);
    atomic_fetch_add_explicit(&ctx->shm->sleep_mode_gen, 1ULL, memory_order_release);
    pthread_mutex_unlock(&g_sleep_mode_lock);
    return true;
}

uint64_t fgmetal_reflex_sleep(fgmetal_reflex_ctx_t* ctx) {
    if (!ctx || !ctx->shm) return 0;
    /* Acquire on sleep_mode_gen synchronizes with release in set_sleep_mode. */
    (void)atomic_load_explicit(&ctx->shm->sleep_mode_gen, memory_order_acquire);
    const uint32_t mode = atomic_load_explicit(&ctx->shm->sleep_mode, memory_order_relaxed);
    const uint32_t min_us = atomic_load_explicit(&ctx->shm->min_interval_us, memory_order_relaxed);
    atomic_fetch_add_explicit(&ctx->shm->sleep_requests, 1ULL, memory_order_relaxed);
    if (mode == FGMETAL_SLEEP_OFF) {
        atomic_store_explicit(&ctx->last_sleep_end_ns, fgmetal_monotonic_ns(), memory_order_relaxed);
        return 0;
    }

    const int64_t start_ns = fgmetal_monotonic_ns();
    int64_t sleep_ns = (int64_t)atomic_load_explicit(&ctx->shm->recommended_sleep_us, memory_order_relaxed) * 1000LL;
    const int64_t prev_end = atomic_load_explicit(&ctx->last_sleep_end_ns, memory_order_relaxed);
    if (min_us > 0 && prev_end > 0) {
        const int64_t elapsed = start_ns - prev_end;
        const int64_t min_ns = (int64_t)min_us * 1000LL;
        if (elapsed < min_ns && (min_ns - elapsed) > sleep_ns) sleep_ns = min_ns - elapsed;
    }
    if (sleep_ns > 50000000LL) sleep_ns = 50000000LL;
    if (sleep_ns > 0) fgmetal_hybrid_sleep_ns(sleep_ns);

    const int64_t end_ns = fgmetal_monotonic_ns();
    atomic_store_explicit(&ctx->last_sleep_end_ns, end_ns, memory_order_relaxed);
    return (end_ns > start_ns) ? (uint64_t)((end_ns - start_ns) / 1000LL) : 0ULL;
}

bool fgmetal_reflex_set_marker(fgmetal_reflex_ctx_t* ctx, uint64_t frame_id, uint32_t kind, int64_t timestamp_ns) {
    if (!ctx || !ctx->shm || kind > FGMETAL_MARKER_FG_INTERPOLATED_PRESENT) return false;
    const int64_t ts = (timestamp_ns > 0) ? timestamp_ns : fgmetal_monotonic_ns();
    pthread_mutex_lock(&g_marker_write_lock);
    const uint64_t seq = atomic_load_explicit(&ctx->shm->marker_write_seq, memory_order_relaxed);
    FgMetalReflexMarkerEntry* slot = &ctx->shm->markers[seq % FGMETAL_REFLEX_MARKER_RING];
    atomic_store_explicit(&slot->frame_id, frame_id, memory_order_relaxed);
    atomic_store_explicit(&slot->timestamp_ns, ts, memory_order_relaxed);
    atomic_store_explicit(&slot->kind, kind, memory_order_relaxed);
    atomic_store_explicit(&slot->reserved, 0u, memory_order_relaxed);
    atomic_store_explicit(&ctx->shm->marker_write_seq, seq + 1ULL, memory_order_release);
    pthread_mutex_unlock(&g_marker_write_lock);
    return true;
}

bool fgmetal_reflex_get_latency(const fgmetal_reflex_ctx_t* ctx, fgmetal_reflex_latency_report_t* out_report) {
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
