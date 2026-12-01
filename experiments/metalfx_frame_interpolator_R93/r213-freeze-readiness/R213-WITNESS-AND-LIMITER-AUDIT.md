# FG-Metal R213 — Hardened Freeze Witness & External Frame-Limiter Audit

## Part 1 — Hardened Freeze Witness (`r213_freeze_witness.py`)

### 1.1 Surgical Upgrades Over `r195_freeze_witness_candidate.py`
Derived strictly from `r195_freeze_witness_candidate.py` (untouched) and stored at `experiments/metalfx_frame_interpolator_R93/r213-freeze-readiness/r213_freeze_witness.py` (SHA-256: `5b034a5df190ea1d78eb8a6d9fbc85685aa1dc0c870e3db48a7595e34c76810b`):

1. **Default `/usr/bin/sample` timeout raised `15.0 s -> 30.0 s`** (`DEFAULT_SAMPLE_TIMEOUT_S = 30.0`), overrideable via `--sample-timeout` (and `--sample-duration`, default `1` s). This addresses the narrow `~2.7 s` margin observed in the R211 healthy-Wine dry-run (`12.283 s` elapsed vs `15.0 s` timeout for `22.5 MB`, `100` unique threads).
2. **Partial stdout/stderr preservation on `subprocess.TimeoutExpired`:** `_to_bytes()` safely normalizes `exc.stdout` / `exc.stderr` (whether `bytes`, `str`, or `None`). Any partial stdout bytes written before timeout are persisted to `<sample_file>.partial_stdout.txt` (`partial_stdout_path`), partial `-file` bytes are preserved in `output_path`, and partial `stderr` (up to 500 chars) is recorded in JSON.
3. **Explicit JSON telemetry fields in `sample_result`:**
   - `sample_timeout_s` (float)
   - `sample_elapsed_s` (float)
   - `sample_timed_out` (bool)
   - `sample_stdout_bytes` (int)
   - `sampled_unique_threads` (int, counted via `\bThread_([0-9a-fA-F]+)\b`)
4. **Safety invariants preserved:** `-mayDie` remains removed from `/usr/bin/sample` arguments; all process/thread `ps -M` dual-snapshot CPU-delta, `osascript` + `CGWindowListCopyWindowInfo` + `lsappinfo` window/occlusion, observer log, and filtered Metal/IOGPU/AGX unified log capture remain intact.

### 1.2 Offline Verification Results
- **`py_compile`:** `PYTHONDONTWRITEBYTECODE=1 python3 -m py_compile r213_freeze_witness.py` — **PASS** (exit `0`).
- **Offline `--selftest`:** **PASS** (exit `0`), including:
  - Multi-domain clock bracket (`CLOCK_MONOTONIC` vs `CLOCK_UPTIME_RAW`),
  - Synthetic `ps -M` parser & CPU-delta unit test (`threads_with_cpu_delta=1`, `total_delta_cpu_ms=350.0`),
  - Simulated `subprocess.TimeoutExpired` partial-stdout preservation unit test (`status=TIMEOUT_PARTIAL`, `sample_timed_out=True`, `sample_timeout_s=30.0`, `sample_stdout_bytes=128`, `sampled_unique_threads=2`, `-mayDie` verified absent from command args, partial payload verified on disk),
  - Live focus, `CGWindowListCopyWindowInfo`, and self-process `ps -M` inspection.
- **Bounded `x86_64` Rosetta target test:**
  - Target: disposable `Mach-O 64-bit executable x86_64` 2-thread sleeper (`clang -arch x86_64`), cleaned up after run.
  - Result (`--sample-duration 1 --sample-timeout 30`): `WITNESS_EXIT=0`, `status="SUCCESS"`, `bytes=8771`, `sample_timeout_s=30.0`, `sample_elapsed_s=1.189`, `sample_timed_out=false`, `sample_stdout_bytes=0`, `sampled_unique_threads=3`, `witness_elapsed_s=3.755`.

---

## Part 2 — Read-Only Audit of Supported, Reversible External Frame-Limiter Options

**Scope & Constraints:** Strictly read-only inspection. Zero modifications to `bottle.json`, zero game executable patches, zero third-party DLL injections, zero live launches.

### 2.1 Inspected Sources
1. **Resting Highball `bottle.json`** (`~/Library/Application Support/Highball/bottles/Games/bottle.json`):
   - `"fpsCap": 0` (top-level integer; resting state is uncapped)
   - `"renderer": "d3dmetal"`
   - `"engineID": "x64-sikarugir10.0_6-r31"`
   - `"environment": {}`
   - `"frameGen": 2`, `"frameGenForceVsync": true` (Highball bottle metadata; FG-Metal is staged independently via `DYLD_INSERT_LIBRARIES` in `environment`)
2. **D3DMetal (`x64-sikarugir10.0_6-r31/renderers/d3dmetal/`)**:
   - `Read Me.rtf` explicitly documents **`D3DM_MAX_FPS`**:
     > `D3DM_MAX_FPS - Unset by default. Setting this environment variable caps the application's frame rate to the specified frames per second.`
   - `D3DMetal.framework/D3DMetal` binary contains the `D3DM_MAX_FPS` symbol directly.
3. **Highball.app (`/Applications/Highball.app/Contents/MacOS/Highball`)**:
   - Binary strings include `"fpsCap"`, `"HB_PRESENT_PACE_FPS"`, `"VKD3D_FRAME_RATE"`, `"d3d11.preferredMaxFrameRate="`, `"D3DM_ENABLE_METALFX"`, `"MTL_HUD_ENABLED"`.
   - `D3DM_MAX_FPS` is **not** referenced in Highball's binary strings, indicating Highball's `"fpsCap"` setting drives its own/DXMT/VKD3D limiter strings (`HB_PRESENT_PACE_FPS`, `VKD3D_FRAME_RATE`, `d3d11.preferredMaxFrameRate=`), whereas `D3DMetal.framework` natively implements `D3DM_MAX_FPS` via standard environment variables.

### 2.2 Compatibility with `r190_bottle_env.py` (`prepare -> finish`)
Checked against `r190_bottle_env.py` -> `r181_bottle_env.py` -> `r162_bottle_env.py`:
- **`"fpsCap"` (top-level `bottle.json` key):** `r162_bottle_env.py` does **not** include `"fpsCap"` in `TOLERANT_TOP_LEVEL_KEYS` or `SAFE_ATTRIBUTABLE_TOP_LEVEL_KEYS`. Modifying `"fpsCap"` *between* `prepare` and `finish` triggers `unexpected.append("top-level:fpsCap")` and aborts restoration. However, setting `"fpsCap"` *before* `prepare` (and restoring *after* `finish`) is preserved cleanly in `before_doc`.
- **`D3DM_MAX_FPS` (in `bottle.json["environment"]`):** `r190_bottle_env.py` only stages `DYLD_INSERT_LIBRARIES`, `FGMETAL_EVIDENCE_DIR`, and `FGMETAL_*` keys. Any `D3DM_MAX_FPS` key present in `environment` *before* `prepare` is preserved untouched across `prepare -> finish` (and can be removed after `finish`), whereas mutating `environment.D3DM_MAX_FPS` *while staged* would trigger `unexpected.append("environment.D3DM_MAX_FPS")`.
- **Preferred mechanism:** **`D3DM_MAX_FPS`** (e.g., `D3DM_MAX_FPS=30` or `60`) set in `environment` before `r190_bottle_env.py prepare` (or Highball's native `"fpsCap"` set before `prepare`) is **supported, non-invasive, and 100% reversible**. `D3DM_MAX_FPS` is directly documented by Apple's D3DMetal `Read Me.rtf` and implemented inside `D3DMetal.framework` itself.

### 2.3 Interaction with `R189` `SOURCE` Cadence & Controlled A/B Feasibility
- **Interaction with `R189`:** `R189` stages `FGMETAL_R120_PACE_HZ=30` and `FGMETAL_R123_HALF_PERIOD_NS=16666667`, and in R202 averaged `~26.9` `SOURCE` presents/sec (`32,871` presents over `~20.4 min`) with `111` `maxDepth=8` queue-capacity evictions during variable-rate bursts.
  - Setting `D3DM_MAX_FPS=30` caps the game's `D3DMetal` `Present` submission rate at `<= 30` fps, aligning `SOURCE` input cadence with `R189`'s `30 -> 60` pacing target and potentially reducing `maxDepth=8` queue evictions and GPU contention spikes.
  - Setting `D3DM_MAX_FPS=60` leaves `SOURCE` uncapped below 60 Hz on base M3.
- **Controlled live A/B feasibility:** **FEASIBLE** (`R189` uncapped vs. `R189` + `D3DM_MAX_FPS=30` vs. `FG-OFF` / `D3DM_MAX_FPS=30`) without patching `eldenring.exe`, without third-party DLL injections, and without altering anti-cheat behavior (pure D3DMetal environment configuration, staged before `r190_bottle_env.py prepare` and cleaned after `finish`).
