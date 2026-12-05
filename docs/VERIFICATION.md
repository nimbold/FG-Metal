# Performance, regression, and invariant audit

Baseline commit `cbda30b` (prior audit) and `f5a3b34` (core SDK + Metal backend audit). Measurements used an Apple M3 (`Release` `-O3`, median of 3 runs).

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
