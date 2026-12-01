# FG-Metal — R213 Report: Strictly Offline Freeze-Readiness Hardening & R211–R212 Docs Closure

## 1. Executive Summary
- **Route Decision:** **`ROUTE_A_READY_FOR_USER_APPROVAL`**
- **Hard Stop:** **Zero `git commit` and zero `git push` executed** in this run.

## 2. Summary of Completed Work
1. **Hardened Freeze Witness Candidate ([`r213_freeze_witness.py`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r213-freeze-readiness/r213_freeze_witness.py)):**
   - Derived cleanly from `r195_freeze_witness_candidate.py` (which remains 100% unchanged, SHA-256 `2f555d3bf289b0aad7cb9394bf051fd4ef924ca83adb9eda6856d30565626e11`).
   - SHA-256: `5b034a5df190ea1d78eb8a6d9fbc85685aa1dc0c870e3db48a7595e34c76810b`.
   - Raised default `/usr/bin/sample` timeout from `15.0 s` to `30.0 s` (`--sample-timeout`, plus `--sample-duration` defaulting to `1`), preserves partial stdout/stderr on `subprocess.TimeoutExpired`, records `sample_timeout_s`, `sample_elapsed_s`, `sample_timed_out`, `sample_stdout_bytes`, and `sampled_unique_threads`, and keeps `-mayDie` removed.
   - Offline verification (verified in this run): `py_compile` PASS, `--selftest` (including simulated `TimeoutExpired` partial-stdout preservation: `TIMEOUT_PARTIAL`, `128` bytes, `2` threads) PASS, and bounded `x86_64` Rosetta 2-thread sleeper (`--sample-duration 1 --sample-timeout 30`) PASS (`exit=0`, `1.189 s` sample, `8771` bytes, `3` threads, `witness_elapsed_s=3.755`).
2. **Read-Only External Frame-Limiter Audit ([`R213-WITNESS-AND-LIMITER-AUDIT.md`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r213-freeze-readiness/R213-WITNESS-AND-LIMITER-AUDIT.md)):**
   - **`SUPPORTED_REVERSIBLE` (`D3DM_MAX_FPS` / Highball `fpsCap`):** `x64-sikarugir10.0_6-r31` `d3dmetal` `Read Me.rtf` and `D3DMetal.framework/D3DMetal` document `D3DM_MAX_FPS`. Resting `bottle.json` has `"fpsCap": 0`, `"renderer": "d3dmetal"`, `"environment": {}`.
   - Compatible with `r190_bottle_env.py` when set before `prepare` and restored after `finish` (do not mutate between `prepare` and `finish` as neither `D3DM_MAX_FPS` nor `fpsCap` is in `TOLERANT_TOP_LEVEL_KEYS`).
   - Controlled live A/B (`R189` uncapped vs. `R189` + `D3DM_MAX_FPS=30` vs. `FG-OFF`) is feasible without patching `eldenring.exe` or injecting third-party DLLs.
3. **R212 Binary Pruning & Canonical Docs Closure:**
   - Verified `r212-vt-fullres-gate/` contains `0` Mach-O executables or `.o` files (`0` bytes / `0` MiB reclaimed in this run; all `.md`, `.mm`, `.h`, `.metal`, `.log`, and `.err` files preserved).
   - Verified [`DECISIONS.md`](file:///Users/nima/Documents/Code/FG-Metal/DECISIONS.md), [`TASKS.md`](file:///Users/nima/Documents/Code/FG-Metal/TASKS.md), [`ROADMAP.md`](file:///Users/nima/Documents/Code/FG-Metal/ROADMAP.md), and [`README.md`](file:///Users/nima/Documents/Code/FG-Metal/README.md) (already closed at `HEAD` `770a739`) close `D-021` full-resolution `1472×960` native `arm64` `VTFrameProcessor` (`ROUTE_B_FULLRES_VT_QUALITY_REJECTED`), mark both R211 tasks complete, and preserve `ALPHA_EXTERNAL_TEST_GATE = HOLD_FOR_FREEZE_ROOT_CAUSE` and `D-022`.
   - Zero `/Users/nima/` paths in tracked docs; `git diff --check` PASS; `tests/test_benchmark_metrics.py` (`43` tests) PASS.

## 3. Authoritative Machine-Readable Verdict Block

```text
R213_ALL_PRESERVED_HASHES_UNCHANGED = YES
R213_HISTORICAL_DXVK_STORAGE_TREES_UNTOUCHED = YES
R213_PRODUCTION_CODE_CHANGED = NO
R213_USER_OWNED_CONFIG_CHANGED = NO
R213_LIVE_LAUNCHES_EXECUTED = 0
R213_HIGHBALL_TOUCHED = NO
R213_WITNESS_CANDIDATE_PATH_AND_SHA256 = experiments/metalfx_frame_interpolator_R93/r213-freeze-readiness/r213_freeze_witness.py 5b034a5df190ea1d78eb8a6d9fbc85685aa1dc0c870e3db48a7595e34c76810b
R213_WITNESS_SAMPLE_TIMEOUT_DEFAULT_S = 30.0
R213_WITNESS_PARTIAL_STDOUT_PRESERVED_TEST = PASS
R213_WITNESS_DUMMY_ROSETTA_TEST = PASS (1.189 s sample / 8771 bytes / 3 threads)
R213_EXTERNAL_FRAME_LIMITER_AUDIT = SUPPORTED_REVERSIBLE (D3DM_MAX_FPS in d3dmetal / Highball fpsCap; set before r190_bottle_env.py prepare and restore after finish)
R213_R212_DISPOSABLE_BINARIES_PRUNED = 0 (0 MiB reclaimed; directory already clean of Mach-O executables and .o files)
R213_DOCS_VERIFIED = DECISIONS.md,TASKS.md,ROADMAP.md,README.md (closed at HEAD 770a739)
R213_ZERO_LOCAL_USER_PATHS_IN_DOCS = YES
R213_GIT_DIFF_CHECK = PASS
R213_BENCHMARK_METRICS_PY_TEST = PASS (43 tests)
R213_GIT_COMMIT_EXECUTED = NO
R213_GIT_PUSH_EXECUTED = NO
R213_ROUTE_DECISION = ROUTE_A_READY_FOR_USER_APPROVAL
R213_PREFERRED_INTERNAL_CANDIDATE = R189
R213_PREVIOUS_VALIDATED_CANDIDATE = R185
R213_ROLLBACK_CANDIDATE = R172
ALPHA_EXTERNAL_TEST_GATE = HOLD_FOR_FREEZE_ROOT_CAUSE
```
