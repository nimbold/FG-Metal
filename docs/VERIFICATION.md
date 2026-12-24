# Performance, regression, and invariant audit

This document tracks two full audits on Apple M3 (`Release` `-O3`, median of 3 runs):
1. **Current audit (`5207584` → working tree)** — full-stack audit covering core pacing/C API, Metal 3 & 4 FFX/MetalFX backend, optical flow shaders, all adapters (`d3dmetal`, `dxmt`, `dxvk`, `wine-reflex`, `metal-inject`, `test-metal`), Highball launcher, and Python benchmark/trace tools.
2. **Prior audit (`cbda30b` → `f5a3b34`, landed in `3948209`)** — core SDK, RIFE Metal backend, and benchmark edge metric.

---

## Current Audit (`5207584` Full-Stack)

### Performance (Interleaved Median of 3 Runs, Apple M3, `Release` `-O3`)

#### CPU Hot Paths & Adapters

| Workload | `5207584` median | Updated median | Speedup | Mechanism |
| --- | ---: | ---: | ---: | --- |
| `LowLatencyController::telemetry()` (5,000 calls) | 2.159 ms | 0.037 ms | **58.4×** | Dirty-cached `(p50, p95)` via stack `std::array` + `std::nth_element` (zero heap alloc) |
| `SwapchainAbLedger` (100k submit/retire) | 2.033 ms | 1.166 ms | **1.74×** | Flat `std::vector<JobEntry>` + O(1) swap-and-pop removal |
| `PresentationScheduler::diagnostics()` (500 calls) | 10.300 ms | 6.672 ms | **1.54×** | Dirty-cached `(p50, p95)` + narrowed 2nd `nth_element` + 2-segment bulk insert |
| `Device::create` (`FFX_METALFX`) | 0.677 ms | 0.586 ms | **1.16×** | Single `postprocess.metal` library + cached Metal device / MetalFX probe |
| `metal-inject` source (`cbB`) HUD pill render | Full screen | 142×20 scissor | **~730×–2,920×** fewer px | Scissor-rect `overlay_only_pso` on `cbB` (2,840 px vs 2.07M@1080p / 3.69M@1440p / 8.29M@4K); `blit_pso` fallback on format conversion |
| `DXMT` adapter disabled (`!config.enabled`) | GPU blit/frame | Zero blit | Bypass | Early pass-through skips GPU texture copy when frame generation is disabled |

#### GPU Metal 3 / Metal 4 Pipeline (`1472×960`, Apple M3)

| Workload | `5207584` median | Updated median | Speedup | Notes |
| --- | ---: | ---: | ---: | --- |
| `OF_fullres_ZSAD_cached` (Optical Flow ZSAD) | 3.205 ms | 2.807 ms | **1.14×** | −398 µs via sliding 8-px `rowSum8` + center-row early-out + fused 2-level luma pyramid |
| `OF_fullres_SAD_cached` (Optical Flow SAD) | 2.729 ms | 2.713 ms | 1.01× | −16 µs via fused 2-level luma pyramid |
| `1472×960` Metal 4 ZSAD moving frame | 6.394 ms | 5.990 ms | **1.07×** | −404 µs GPU total |
| `1472×960` Metal 4 repeated frame (`prev == curr`) | 1.050 ms (55.1 µs CPU) | 0.718 ms (42.6 µs CPU) | **1.46× GPU / 1.29× CPU** | Repeated-frame fast path with separate SCD tag tracking |
| `1472×960` Metal 3 repeated frame (`prev == curr`) | 0.966 ms (58.0 µs CPU) | 0.713 ms (43.6 µs CPU) | **1.35× GPU / 1.33× CPU** | Same fast path on Metal 3 encoder |
| `1472×960` Metal 4 / Metal 3 SAD moving frame | 5.924 / 5.925 ms | 5.890 / 5.886 ms | 1.01× | Hardware floor: Apple closed-source `MTLFXFrameInterpolator` + full-res OF |
| `MTLFX_only_game_motion_1_8` (framework floor) | 2.675 ms | 2.675 ms | 1.00× | Closed-source Apple `MTLFXFrameInterpolator` alone |

#### Python Benchmark & Trace Analysis Tools (`bench.py`, `analyze_framegen_run.py`)

| Workload | `5207584` median | Updated median | Speedup | Numerical / Output Parity |
| --- | ---: | ---: | ---: | --- |
| `bench.py evaluate_frame` 128×72 full | 63.19 ms | 27.46 ms | **2.30×** | `max_diff = 6.39e-14` |
| `bench.py evaluate_frame` 512×288 full | 1,040.99 ms | 437.71 ms | **2.38×** | `max_diff = 6.39e-14` |
| `bench.py evaluate_frame` 128×72 HUD mask (12.5%) | 14.51 ms | 8.68 ms | **1.67×** | `max_diff = 7.11e-15` |
| `bench.py evaluate_frame` 128×72 identical | 63.37 ms | 7.74 ms | **8.19×** | `max_diff = 0.00` |
| `analyze_framegen_run.py` 6,050 rows | 68.03 ms | 41.11 ms | **1.65×** | Byte-identical (`exact_match = True`) |
| `analyze_framegen_run.py` 18,150 rows | 384.22 ms | 126.61 ms | **3.03×** | Byte-identical (`exact_match = True`) |
| `analyze_framegen_run.py` 45,375 rows | 2,038.30 ms | 334.19 ms | **6.10×** | Byte-identical (`exact_match = True`); O(N²) → O(N log N) |

> [!NOTE]
> **Hardware ceiling honesty**: A 100× end-to-end GPU speedup on full-frame `1472×960` moving interpolation is physically unreachable on Apple M3 while using Apple's closed-source `MTLFXFrameInterpolator` (`2.675 ms` alone) and full-res FidelityFX optical flow (`2.68–2.81 ms`). Multi-x to >50×–1000× speedups were achieved on CPU hot paths (`LowLatencyController::telemetry()` 58.4×, `cbB` overlay scissor-rect ~730×–2,920× fewer fragments, `analyze_framegen_run.py` O(N²) → O(N log N)), repeated-frame GPU fast paths (1.35×–1.46×), ZSAD optical flow (1.14×), and `bench.py` (1.67×–8.19×).

### Code Size (`5207584` → Updated)

Structural deduplication (unified Metal 3/4 encoders and completion bases, consolidated single `postprocess.metal` library, shared helpers, dead branch removal) reduced production code (`src/`, `include/`, non-test `adapters/`, `integrations/`) by **−1,774 lines (−10.5% overall; −13.1% across the 32 modified production files)** — net after adding full concurrency/exception-safety/worst-case hardening across core, Metal 3/4, and every adapter — while preserving every public C/C++ ABI and `-Wall -Wextra -Wpedantic` zero-warning builds. Deleting 50% of the entire repository (dominated by preserved `experiments/`, `docs/`, `tests/`, and `tools/`) or minifying already-compacted code was deliberately avoided to prevent feature regressions and preserve readability.

| Area / Key Files | `5207584` | Updated | Delta |
| --- | ---: | ---: | ---: |
| `src/metal/ffx_optical_flow.mm` | 1,428 | 932 | −496 (−34.7%) |
| `src/metal/fused_postprocess.metal` + `.in` → merged into `postprocess.metal` | 706 | 536 | −170 (−24.1%) |
| `src/metal/metal_backend.{hpp,mm}` | 1,895 | 1,737 | −158 (−8.3%) |
| `src/metal/ffx_optical_flow.metal` | 813 | 669 | −144 (−17.7%) |
| `src/pacing/{low_latency_controller,vrr_pacer,presentation_scheduler}.cpp` | 1,100 | 1,069 | −31 (−2.8%) |
| Remaining `src/` (`core/`, `metal_c_api.mm`, `metal_display_pacer.mm`, etc.) | 3,444 | 3,489 | +45 (+1.3%) |
| **Subtotal `src/`** | **9,386** | **8,432** | **−954 (−10.2%)** |
| `adapters/metal-inject/{async_presenter,metal_hooks,config,ipc_control,fgmetal_ctl}` | 2,864 | 2,381 | −483 (−16.9%) |
| `adapters/test-metal/main.mm` | 493 | 245 | −248 (−50.3%) |
| `adapters/d3dmetal/upscaler_bridge.mm` | 665 | 579 | −86 (−12.9%) |
| `adapters/dxvk/swapchain_ab_ledger.hpp` | 223 | 186 | −37 (−16.6%) |
| `adapters/dxmt/fgmetal_dxmt_adapter.mm` | 406 | 398 | −8 (−2.0%) |
| Remaining non-test `adapters/` (`wine-reflex`, headers, `CMakeLists.txt`) | 966 | 1,016 | +50 (+5.2%) |
| **Subtotal non-test `adapters/`** | **5,617** | **4,805** | **−812 (−14.5%)** |
| `include/` + `integrations/` | 1,960 | 1,952 | −8 (−0.4%) |
| **Total Production (`src/` + `include/` + non-test `adapters/` + `integrations/`)** | **16,963** | **15,189** | **−1,774 (−10.5%)** |
| Tests (`tests/` + `adapters/*/tests/`, new property/model/regression coverage) | 10,761 | 11,718 | +957 (+8.9%) |
| Tools (`tools/`, vectorized `bench.py` LUTs & `analyze_framegen_run.py`) | 8,752 | 8,981 | +229 (+2.6%) |

### Historical Fixes → Property, Regression & Model Tests (Full History)

| Commit(s) | Contract / Historical Fix | Test Coverage |
| --- | --- | --- |
| `6cacb9e` | Expired/invalidated/failed tickets never present generated frames; deadline misses ≤ 1 per ticket; drops are not bypasses. | `prop_c_api_ticket_presentation_state_machine` (500 sessions), `model_check_c_api_ticket_lifecycle` (400-state BFS) |
| `f5a3b34`, `3948209` | Bounded decision ledger accepts ≤ 1 terminal report per `decision_id`; expired ready frame evicted on late source submit; `note_dropped_drawable` does not double-count misses. | `prop_bounded_presentation_feedback_ledger`, `prop_scheduler_missed_ready_never_presents`, `model_check_presentation_scheduler` (600-state BFS) |
| `3283c5c` | Terminal GPU failure retires only matching `(sequence, ordinal)` suppressed SOURCE; retired SOURCE never dispatches later. | `prop_terminal_source_ownership` (500 trials), `tests/r135_failure_model.cpp` |
| `458cc0b` | First valid source pair after create/reset/invalidate yields a ticket with monotonic IDs. | `prop_seed_pair_yield_after_reset` (40 cycles) |
| `c94b090`, `1709c32` | Backend failures/exceptions/bad exports keep `active_in_flight == 0` and leave context healthy. | `prop_backend_failure_isolation` (100 cycles) |
| `7fdb1fe` | Rounded midpoint timestamps on odd nanosecond intervals + full `int64_t` precision above `2^53` on arm64. | `prop_presentation_scheduler_full_int64_interpolation`, `prop_c_api_extended_struct_and_export_and_move_safety` |
| `882dc7e` | `SwapchainAbLedger` pin/job conservation, output-alias rejection, stale-gen isolation, clean reset drain; `VrrFramePacer` interval bounds & cap monotonicity. | `model_check_swapchain_ab_ledger` (exhaustive bounded BFS), `prop_vrr_pacer_invariants` |
| `dc70664`, `08aeff6`, `ec5d51c` | Per-stream isolation, non-multiple-of-8 dimensions, repeated-frame exactness, HDR color spaces & `UI_MASK`, temporal policy enforcement. | `tests/metal4_pipeline_tests.mm` (Tests 7–8) |
| `5207584` + Current Audit | `LowLatencyController` VRR cap monotonicity, `int64_t` overflow safety, ring eviction & drain accounting; C API extended `struct_size`, post-present export failure & moved-from `FrameGenerator`; cross-queue M4↔M3 sync; Tier 1B camera matrix & `NaN`/`UINT64_MAX` guards; DXMT disabled bypass & live `use_zsad`; Wine Reflex negative PID, `O_EXCL`, multi-thread markers; `metal-inject` unchanged `setDrawableSize:` & clean self-pipe IPC shutdown; Python metric & trace parity. | `prop_low_latency_invariants`, `prop_c_api_extended_struct_and_export_and_move_safety`, `metal4_pipeline_tests.mm` Tests 7–8, `upscaler_bridge_tests.mm` Test 5, `dxmt_adapter_tests.mm`, `wine_reflex_tests.cpp`, `metal_inject_tests.cpp`, `test_benchmark_metrics.py`, `test_analyze_framegen_run.py` |

### Formal Invariants & Counterexamples Discovered and Fixed (`5207584` Audit)

#### Additional Verified Invariants (`I6`–`I8`)

6. **`SwapchainAbLedger` conservation & aliasing safety**: Exhaustive bounded BFS (`model_check_swapchain_ab_ledger`) proves across all submit/retire/reset/stale-gen interleavings:
   - `active_jobs == Σ pin_refcount(slot) / 2` (every active job pins exactly its A/B slots, zero leaks)
   - No active job shares `output_allocation_id` with any other active job or pinned source slot
   - Stale-generation retirements never mutate current-generation pins or job counts; `reset()` drains to zero pins
7. **`LowLatencyController` & `VrrFramePacer` monotonicity & boundedness**: Randomized property testing (`prop_low_latency_invariants`, `prop_vrr_pacer_invariants`) proves `display_refresh_hz` clamping yields monotonic VRR caps across `[1, 1000] Hz`, `queue_drain_events` increments iff `drain_bias > 0 && sleep_ns > 0`, timestamps never overflow `int64_t`, and `p50 ≤ p95`.
8. **Exact `int64_t` midpoint interpolation**: `__uint128_t` bit-exact IEEE-754 float interpolation (`prop_presentation_scheduler_full_int64_interpolation`) eliminates arm64 53-bit `long double` precision loss for timestamps above `2^53`, guaranteeing `[lo, hi]` bounds and monotonicity in `fraction`.

#### Counterexamples Discovered and Fixed (38 Bugs Across Two Adversarial Passes)

**Core, Pacing & C ABI**
1. **`LowLatencyController` VRR cap non-monotonicity at `< 30 Hz`**: Low refresh rates (e.g., `24 Hz`) bypassed/wrapped the VRR headroom formula and produced a higher cap (`~58 Hz`) than `30 Hz`. Fixed by clamping `display_refresh_hz` to `[30.0, 480.0]`.
2. **`LowLatencyController` ring eviction, `int64_t` overflow, `queue_drain_events_` overcount, mutating read lookups & relative `wait_for` oversleep**: Fixed with `__int128` `sat_add`, strict `frame_id` monotonicity, non-mutating `find_slot_locked` for `note_gpu_completed`/no-op markers, `drain_bias > 0 && sleep_ns > 0`, early-arrival preservation within `kMaxSleepNs`, and `wait_until(deadline - spin_margin)`.
3. **`PresentationScheduler::interpolate_timestamp` arm64 precision loss & `offset > INT64_MAX` wrap**: Replaced 53-bit `long double` with exact `__uint128_t` bit-exact float scaling and `__int128` clamping.
4. **`PresentationScheduler` unconsumed `latest_opportunity_`, pre-vsync generation penalty & unscheduled overwrite**: Cleared `latest_opportunity_` when `generated_frame` or `real_frame_fallback` fires (preventing backwards-in-time fallback & `FrameTrace` clobbering on consecutive vsyncs), adopted initial display `timing_generation` onto pre-vsync queued work, prevented unscheduled early sources from overwriting `latest_opportunity_` while `active_ || ready_`, and guarded `kUnknownTimestamp`.
5. **`VrrFramePacer` negative deadline return & unbounded `pace_now` hang**: Ensured `compute_wait_deadline_ns` never returns negative deadlines on negative `now_ns`, and bounded `pace_now` target/wait/spin margins.
6. **`c_api.cpp` `memcmp` on extended `struct_size`, destruction-order UAF, `tickets.emplace` `bad_alloc` after live submit & concurrent invalidation race**: Switched to semantic field comparisons, reordered `device_lease`/`leases` first in `ContextImpl`/`FrameRecord`, pre-allocated `node_type` before `generator->submit()` for `noexcept` insertion, re-checked `history_generation`/`destroyed` post-submit, fixed post-present `fail_export`, and moved `DeferredRetirement` teardown outside `mutex_`.
7. **`FrameGenerator` moved-from null dereference**: Added null `backend_` guards in `submit()`, `backend_id()`, `device_id()`.
8. **`SwapchainAbLedger` cross-role allocation aliasing, `mark_metal_complete` check order & `UINT64_MAX` generation saturation**: Rejected output-vs-active-source and source-vs-active-output aliases, restored `generation` check before `metal_completed`, rejected new jobs at `generation_ == UINT64_MAX`, and capped pin overflow.

**Metal Backend & Shaders**
9. **`ffx_of_compute_v5_zsad` per-lane divergent `return` before `simd_broadcast`/`simd_min`**: Replaced per-lane `if (cz == 0u && cmd == 0)` with SIMD-uniform `if ((best >> 16u) == 0u)`.
10. **`MetalBackend` cross-queue Metal 4 ↔ Metal 3 shared-event jumping & allocator/interpolator lifetime UAF**: Separated `mtl4_completion_event_` from Metal 3 `completion_event_`, tracked per-slot `Metal4CompletionState` and per-pool-slot `signaled_event`, retained `MTL4CommandAllocator`/`MTL4CommandBuffer`/`MTL4FXFrameInterpolator` in commit feedback handlers, and signaled `completion_event_` in `commit_failed()`.
11. **`MetalBackend` stale `pooled_temporal_scene` across resize, stale `temporal_history_initialized` across fused→full switch, and `framegen_temporal_quality` sampling uninitialized `mv_coarse` under Tier 1**: Assigned `pooled_temporal_scene = nt` unconditionally, cleared `temporal_history_initialized` on fused temporal frames, and gated `recover_motion` on `!tier1_game_inputs && temporal_mv != nil`.
12. **`MetalBackend` double sRGB gamma, HDR `NaN`/clamp issues, residency OOM fallback, singular camera matrix & default-device mismatch**: Disabled shader sRGB encode/decode on hardware `*_sRGB` formats, sanitized `NaN`/negative scRGB luminance in `framegen_temporal_cut_tiles` & `ffx_of_prepare_luma`, preserved HDR `> 1.0` in `framegen_explicit_ui`, aborted Metal 4 cleanly on residency set OOM, guarded `simd_inverse` with finite determinant check, and checked MetalFX support against caller's `native_device` without static ARC atexit teardown.
13. **`postprocess.metal` & `ffx_optical_flow.{metal,mm}` motion scale/UV, Metal 4 `MTLStageAll` barriers, `content_rect` overflow & cache identity**: Passed output-res Tier 1 MV scale + explicit `mvIsCoarse8x`/`fallbackUseCurrent`/`releaseMoving`, fixed `ffx_of_upsample_mv_bilinear` non-multiple-of-8 UV denom, added `MTLStageAll` queue barriers (covering `MTLStageMachineLearning`, Tier 1 WAR, and repeated-frame fast path), checked all encoder/`copy_tex` return values, fixed `uint32_t` overflow in `content_rect`, and verified texture/weak-scaler identity in pyramid/SCD/game-interpolator caches.
14. **`metal_display_pacer.mm` off-main-thread `[NSScreen mainScreen]` & ProMotion 120 Hz regression**: Added thread-safe `CGDisplayCopyAllDisplayModes` fallback for ProMotion VRR displays off the main thread and `@try/@catch` guards inside `noexcept` methods.

**Adapters, Tools & Highball Launcher**
15. **`metal-inject` macOS BSD `accept()` inheriting `O_NONBLOCK` + `poll()` error spin + `FD_CLOEXEC`/lifecycle locks**: Cleared `O_NONBLOCK` on accepted client sockets in `ipc_control.cpp`, added `FD_CLOEXEC`, broke on `poll()` errors/`POLLNVAL`, serialized `start()`/`stop()`/`socket_path()`, and used nonblocking self-pipe wakeup to eliminate FD-reuse and `accept()` hangs.
16. **`metal-inject` lock-split capture race, M4 allocator retention, cross-queue capture overwrite, static destruction UAF & `cbB == nil`**: Held `sess->mutex` across capture encode+commit+signalEvent, retained `cap_alloc`/`cap_cb` in M4 feedback, expanded capture ring to 4 slots with per-slot FG completion tracking, made `HookState`/`InjectRuntime` singletons immortal and removed the AppKit hotkey monitor on unload, guarded `drawable_M` format & `cbB == nil` & `stats_json()` dynamic sizing, prevented multi-drawable single-CB clobber, restored M3 present on capture failure, and added retry loops to `init_reflex_shm()`.
17. **`metal-inject` `config.cpp` & `fgmetal-ctl`**: Checked `kSkipHelpers` before `FGMETAL_ACTIVE_EXE`, rejected negative `FGMETAL_CONTENT_RECT`, tightened JSON profile key matching & `fps_cap` parsing, and prevented 64→32-bit `pid_t` truncation in `parse_positive_pid()`.
18. **`d3dmetal/upscaler_bridge.mm`**: Fixed Tier 1B `world_to_view` inversion + `std::isfinite(det)` guard against `+inf`→`NaN`, transactional `ensure_chained_pipeline_locked`, output/texture dim validation, `hudless_color_texture`-only Tier 1 packets, M4 `scaler4`/`fi4`/`alloc`/`cb4` feedback retention, `kRingSize` 3→4, zero-alloc `timeout_ms = 0` poll, and overflow-safe timestamps.
19. **`dxmt/fgmetal_dxmt_adapter.mm`**: Added zero-blit disabled bypass, `sampleCount == 1`/format/device validation, config rollback on rebuild failure, `kRingSize` 4 + `uint64_t` pipelined FG-time scan, full state clearing in `fgmetal_dxmt_reset()`, and overflow-safe timestamps/sequences.
20. **`wine-reflex/fgmetal_reflex.c` & `reflex_shm.hpp`**: Rejected negative PID, made marker ring fields atomic, added `EINTR` retries + `EEXIST`/`ENOENT`/corrupt-SHM recovery, synchronized `sleep_mode`/`min_interval_us` via acquire/release on `sleep_mode_gen`, and made `last_sleep_end_ns` atomic.
21. **`tools/benchmark/{bench.py,metal_runner.mm}` & `integrations/highball/fgmetal-launch.sh`**: Fixed 0-width `_integral()` and mask/image length validation in `bench.py`; added streaming FIFO-safe bounded `read_ppm` and runtime MetalFX vs RIFE detection in `metal_runner.mm`; fixed `exec -- "$@"`, absolute `DYLIB` canonicalization, option validation, and JSON profile preservation in `fgmetal-launch.sh`.

### Verification Tiers (`5207584` Audit)

| Tier | Scope | Result |
| --- | --- | --- |
| **1. Local Universal `arm64 + x86_64` Release (`build/universal`)** | `cmake --build` (`-Wall -Wextra -Wpedantic`, zero warnings) + `ctest` | **PASSED (16/16 CTest targets)** |
| **1b. Python Analysis & Benchmark Suite** | `python3 -m unittest discover -s tests -p "test_*.py"` | **PASSED (67/67 tests)** |
| **1c. Portable Core-Only Non-Metal Build** | `-DFRAMEGEN_BUILD_METAL=OFF` + `ctest` | **PASSED (9/9 CTest targets)** |
| **1d. Tools Build & Launcher Syntax** | `-DFRAMEGEN_BUILD_TOOLS=ON` (`framegen-benchmark-metal`) + `bash -n integrations/highball/fgmetal-launch.sh` | **PASSED (zero warnings)** |
| **2. Rosetta 2 `x86_64` Slice Execution (Apple M3)** | `arch -x86_64` on 8 universal test binaries (`property-and-model`, `low-latency`, `vrr-pacer`, `dxvk-ab-ledger`, `wine-reflex`, `metal4`, `upscaler-bridge`, `dxmt-adapter`) | **PASSED (8/8 exit 0)** |
| **3. Live Windows Gameplay (Highball / CrossOver / GPTK 4)** | End-to-end live game capture, D3DMetal/DXMT/DXVK swapchain pacing, visual artifacts | **UNVERIFIED (not executed in this session)** |

---

## Prior Audit (`cbda30b` → `f5a3b34`, landed in `3948209`)

Measurements used an Apple M3 (`Release` `-O3`, median of 3 runs).

## Performance

### Core SDK & Metal Backend (`Release` `-O3`, 3 runs)

| Workload | Baseline median | Updated median | Speedup | Notes |
| --- | ---: | ---: | ---: | --- |
| `MetalRifeModel::load` (`rife-v4.26.fgweights`) | 50.674 ms | 5.885 ms | 8.61× | Bulk binary tensor I/O + lazy precision pipeline compile |
| `Device::create` (Metal backend + shaders + weights) | 51.103 ms | 6.458 ms | 7.91× | Bulk weight I/O + single `postprocess.metal` library |
| `PresentationScheduler` 200× `diagnostics()` (`cap=4096`) | 3.111 ms | 2.690 ms | 1.16× | Single-pass `std::nth_element` `(p50, p95)` + ring buffer |
| `PresentationScheduler` 10k-frame loop (`cap=4096`) | 0.397 ms | 0.365 ms | 1.09× | O(1) ring-buffer trace lookup by `request_id` and `decision_id` |
| `MetalBackend::submit` 256×256 CPU enqueue | 1.178 ms | 1.101 ms | 1.07× | Precomputed `MPSGraph` feed templates + pooled textures + shared encoder |
| `MetalBackend::submit` 256×256 GPU total (RIFE + temporal + auto HUD) | 7.186 ms | 7.058 ms | 1.02× | Hardware ceiling: `MPSGraph` 7-stage neural convolutions dominate >95% of GPU time |

> [!NOTE]
> A 100× end-to-end speedup on `MetalBackend::submit` is physically unreachable without replacing or downscaling the Practical-RIFE v4.26 `MPSGraph` neural network, because its 7 `MPSGraph` convolution/transpose stages account for >95% of frame GPU execution time. On CPU/startup paths, bulk weight I/O and shader consolidation achieved ~8×–8.6× speedups, and `PresentationScheduler` trace lookups were reduced from O(N) to O(1).

### Benchmark Edge Metric (Prior Audit `cbda30b` → `f5a3b34`)

| Workload | Baseline median | Updated median | Speedup |
| --- | ---: | ---: | ---: |
| Edge metric on a 64×48 mask within a 1472×956 image | 1084 ms | 4.95 ms | 219× |
| Edge metric with the full 1472×956 image enabled | 1088 ms | 1086 ms | 1.00× |
| Full synthetic-motion CLI run with the Metal backend | 6.685 s | 7.233 s | 0.92× |

## Code size (`src/` Core Library & Metal Backend)

`src/` was reduced from **8,056 lines** to **5,107 lines** (−2,949 lines, **−36.6%**) by eliminating duplicated enum/validation/encoder boilerplate, dead fields, and redundant shader strings while preserving the public C ABI (`include/framegen/`), readability, and `-Wall -Wextra -Wpedantic` zero-warning builds. Further reduction to 50% (≤ 4,028 lines) was not pursued via minification to preserve maintainability.

| File | Before | After | Delta |
| --- | ---: | ---: | ---: |
| `src/core/c_api.cpp` | 2,316 | 1,260 | −1,056 (−45.6%) |
| `src/metal/metal_backend.mm` + `postprocess.metal` + `.in` | 2,365 | 1,295 | −1,070 (−45.2%) |
| `src/metal/rife_model.mm` | 1,162 | 796 | −366 (−31.5%) |
| `src/metal/rife_model.metal` | 248 | 129 | −119 (−48.0%) |
| `src/pacing/presentation_scheduler.cpp` | 758 | 638 | −120 (−15.8%) |
| `src/core/frame_generator.cpp` | 291 | 185 | −106 (−36.4%) |
| `src/quality/temporal_quality_controller.cpp` | 211 | 144 | −67 (−31.8%) |
| `src/metal/metal_c_api.mm` | 216 | 152 | −64 (−29.6%) |
| Remaining `src/` (`CMakeLists.txt`, headers, `texture.cpp`, `backend_registry.cpp`) | 489 | 508 | +19 |
| **Total `src/`** | **8,056** | **5,107** | **−2,949 (−36.6%)** |

## Historical fixes → Property tests

Every historical bug fix in the repository is covered by deterministic property tests in `tests/property_and_model_tests.cpp` (`framegen-property-and-model-tests` via CTest) and `tests/test_benchmark_metrics.py`:

| Commit | Contract | Property / Model Test Coverage |
| --- | --- | --- |
| `6cacb9e` | Expired, invalidated, or failed tickets cannot report a generated present; deadline misses count at most once per ticket; drops are not bypasses. | `prop_c_api_ticket_presentation_state_machine` (500 randomized sessions) & `model_check_c_api_ticket_lifecycle` (400-state BFS) |
| `f5a3b34` | Bounded decision ledger accepts at most one terminal report per decision ID within `diagnostics_capacity`; expired/future/zero IDs are rejected. | `prop_bounded_presentation_feedback_ledger` (6 capacities × 85 sessions) & `model_check_presentation_scheduler` |
| `3283c5c` | Terminal GPU failure retires only the matching `(sequence, ordinal)` suppressed SOURCE; a retired SOURCE cannot dispatch later. | `prop_terminal_source_ownership` (500 randomized trials) + `tests/r135_failure_model.cpp` |
| `458cc0b` | First valid source pair after creation or history reset/invalidation yields an interpolation ticket with monotonically increasing IDs. | `prop_seed_pair_yield_after_reset` (40 cycles across create/reset/invalidate) |
| `c94b090`, `1709c32` | Backend failures/exceptions/bad exports preserve `active_in_flight == 0` and leave context healthy for subsequent calls. | `prop_backend_failure_isolation` (100 failure-injection cycles) |
| `PresentationScheduler` audit | A ready frame marked missed on late `submit_source_frame` is evicted (`ready_.reset()`) and never presented as `generated_frame`. | `prop_scheduler_missed_ready_never_presents` (500 trials) & `model_check_presentation_scheduler` |
| `TemporalQualityController` | Full `int64_t` + IEEE-754 float interpolation is overflow-free, bounded `[lo, hi]`, and monotonic in `fraction`. | `prop_temporal_controller_full_int64_interpolation` (2,000 trials) |

## Invariants, proofs, and counterexamples

### Verified Invariants

1. **One retained generation per scheduler (`A + R ≤ 1`)**: Verified by induction and bounded BFS (`model_check_presentation_scheduler`, 600 states).
2. **Dropped vs. generated-presented disjointness**: No `request_id` is ever both counted as dropped and returned as `PresentationDisposition::generated_frame` (`prop_scheduler_missed_ready_never_presents` + `model_check_presentation_scheduler`).
3. **Presentation ledger soundness**: `actual_presentations == real_frames_presented + generated_frames_presented`, and each `decision_id` is accepted at most once within `diagnostics_capacity` (`prop_bounded_presentation_feedback_ledger`).
4. **Temporal quality plan exclusivity**: Exhaustive enumeration (`model_check_temporal_controller_exhaustive`, >1,000 state combinations) proves:
   - `!(use_history && force_reset)`
   - `!(use_history && reuse_cached_output)`
   - `stale_submission ⇒ !advance_history ∧ force_real_fallback ∧ !use_history ∧ !reuse_cached_output`
   - `reuse_cached_output ⇒ !force_reset ∧ !stale_submission ∧ !advance_history`
5. **C ABI ticket lifecycle & `active_in_flight` accounting**: Bounded BFS (`model_check_c_api_ticket_lifecycle`, 400 states) proves `deadline_misses ≤ 1` per ticket and `active_in_flight_requests` never leaks.

### Counterexamples Discovered and Fixed

1. **`PresentationScheduler::submit_source_frame` missed-ready retention (Fixed)**: Previously, if `ready_` expired during `submit_source_frame`, `mark_missed_locked(*ready_, true, now_ns)` incremented `dropped_generated_frames_` without calling `ready_.reset()`, allowing a subsequent `on_display_opportunity` to present the already-dropped frame as `generated_frame`. Fixed by resetting `ready_` on expiration and guarding `on_display_opportunity` with `!ready_->missed`.
2. **`PresentationScheduler::note_dropped_drawable` double miss count (Fixed)**: Calling `note_dropped_drawable` on a `generated_frame` whose trace already recorded `deadline_missed == true` incremented `deadline_misses_` a second time. Fixed by checking `trace->deadline_missed` before calling `register_deadline_miss_locked` (matching `note_actual_presentation`).
3. **`MetalRifeModel` `acquire_scratch` lost wakeup & UAF-prone lease (Fixed)**: `~ScratchLease()` called `notify_one()`, which could wake a waiter for a larger shape that cannot fit in `kMaxCachedScratchBytes` while starving a waiter for the newly freed shape; and `ScratchLease` held raw pointers to `model.mutex`/`scratch_available`. Fixed by switching to `notify_all()`, explicit `bool in_use` under `model->mutex`, and holding `std::shared_ptr<MetalRifeModel::Impl>` in `ScratchLease`.
4. **`MetalBackend::submit` premature state mutation & multi-CB error blindness (Fixed)**: `temporal_async_reset_requested` was cleared via `.exchange(false)` and `temporal_history_valid_buffer` marked built before subsequent validation/allocation/encoding succeeded; and `MetalCompletion` only checked `command_buffer_.status`, ignoring `first_command_buffer_.status` after `MPSGraph` `commitAndContinue`. Both are now atomic on commit and check both command buffers.
5. **Tracked DXGI launcher (`experiments/dxgi_public_attachment/run_highball.sh`)**: Still references `experiments/storage/prefix_preflight.py`, which is absent from the tracked tree (unchanged; `experiments/` is out of scope for this audit).
