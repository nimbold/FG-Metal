# FG-Metal R213 — Independent Read-Only Review

**Reviewer:** Agent C (Mandatory Independent Read-Only Correctness, Privacy/PII, Hash, Witness-Diff & Pre-Commit Reviewer)  
**Model / Alias:** Exact model/alias string is not exposed inside this subagent context.  
**Date:** 2026-11-22  
**Verdict:** `APPROVED_ROUTE_A`

---

## 1. Preserved Hashes (11/11) & Real `bottle.json` Integrity

All 11 preserved artifacts and the live Highball `bottle.json` were independently hashed via `shasum -a 256`:

| Artifact | Expected Prefix / Hash | Observed SHA-256 | Status |
| :--- | :--- | :--- | :--- |
| `R189` (`libfgmetal_r189_coarse_opt_dev_x86_64.dylib`) | `fbd774fc...94bb4cd4b` | `fbd774fc0d23be4d3d6b547406b1d086dd114eb6fbece779599448294bb4cd4b` | PASS |
| `R185` (`libfgmetal_r185_souls_dev_x86_64.dylib`) | `bc1c1cb2...d227a505` | `bc1c1cb29a8f5db67e09427f62939b188ccabf00c32877c4e649dd2fd227a505` | PASS |
| `R172` (`libfgmetal_r172_offctrl_dev_x86_64.dylib`) | `19498f69...b964f1fff` | `19498f694df9a5b1fcf53a59105b9d06e9550ea623b88308bb2fb64b964f1fff` | PASS |
| `r190_bottle_env.py` | `5322d338...81efad38` | `5322d3382a4dae3a76580282674d1956e8888c7e336e9582e1ebb08881efad38` | PASS |
| `r185_bottle_env.py` | `6e01f6af...38a894a9` | `6e01f6af6ca291d4371425d0ced95dc66b217a83052f8335c05c5fef38a894a9` | PASS |
| `r181_bottle_env.py` | `62ac8453...9ab11ad5` | `62ac845330dc7531d5ccb03c80466fd0ba1c3331c7f0d93c56d316e39ab11ad5` | PASS |
| `r195_freeze_witness_candidate.py` | `2f555d3b...65626e11` | `2f555d3bf289b0aad7cb9394bf051fd4ef924ca83adb9eda6856d30565626e11` | PASS |
| `r171_freeze_witness.py` | `da7c2523...53653fad8` | `da7c2523f308dd8c8437a50552b8451ca7f8c85d4f97e0e13116f853653fad8` | PASS |
| `INTERNAL-ALPHA-RUNBOOK.md` | `8f0f6c99...19e2b68be` | `8f0f6c99fd51607328f9c437519ab07f9116b1b8db3021dced73f2619e2b68be` | PASS |
| `bottle.pre-r201-cleanup.json` | `d4e355de...c040c89b05` | `d4e355deacc9d2f49ba52daadc2bba2298fb92242a55864123cb58c040c89b05` | PASS |
| `rife-v4.26.fgweights` | `26f43050...6031c7b53` | `26f43050da2e4ec186a491099536ebdf82886e3213a66443aeb9a326031c7b53` | PASS |
| Real Highball `bottle.json` | Prefix `4f0540ad` | `4f0540ada91fd8ee2b0b7a605df768176e4de098ca91fefb9e15edd70e5874e1` | PASS |

---

## 2. Witness Diff & Verification (`r195_freeze_witness_candidate.py` -> `r213_freeze_witness.py`)

Inspected `diff -u` between `r195_freeze_witness_candidate.py` and `r213_freeze_witness.py` plus lines `410–525` of `r213_freeze_witness.py`:

- **Default `--sample-timeout`:** `DEFAULT_SAMPLE_TIMEOUT_S = 30.0`, wired to `--sample-timeout` (default `30.0`) and `sample_threads(..., timeout_s=args.sample_timeout, duration_s=args.sample_duration)`.
- **Partial stdout/stderr preservation on `TimeoutExpired`:** `_to_bytes()` normalizes `bytes`/`str`/`None`. On `subprocess.TimeoutExpired`, non-empty `exc.stdout` is written to `output_path.with_suffix(".partial_stdout.txt")` (`partial_stdout_path`), partial `-file` bytes in `output_path` are preserved, and `exc.stderr` (up to 500 chars) is recorded in `result["stderr"]`. Status is `TIMEOUT_PARTIAL` when either partial file or stdout bytes exist, else `TIMEOUT`.
- **Explicit JSON fields:** `sample_timeout_s`, `sample_elapsed_s`, `sample_timed_out`, `sample_stdout_bytes`, and `sampled_unique_threads` (counted via `\bThread_([0-9a-fA-F]+)\b`) are populated across `SUCCESS`, `FAILED`, `TIMEOUT_PARTIAL`/`TIMEOUT`, and `ERROR` branches.
- **`-mayDie` absent:** Command is `["sample", str(pid), str(duration_s), "250", "-file", str(output_path)]`; `-mayDie` is absent and asserted absent in `--selftest`.
- **Independent execution:**
  - `PYTHONDONTWRITEBYTECODE=1 python3 -m py_compile .../r213_freeze_witness.py`: **PASS** (exit `0`).
  - `PYTHONDONTWRITEBYTECODE=1 python3 .../r213_freeze_witness.py --selftest`: **PASS** (exit `0`, including `TimeoutExpired partial-stdout preservation unit test OK: status=TIMEOUT_PARTIAL, stdout_bytes=128, unique_threads=2`).

---

## 3. Factual Accuracy of Read-Only External Frame-Limiter Findings

Spot-checked `R213-WITNESS-AND-LIMITER-AUDIT.md` against live local files/binaries:

- **`bottle.json`:** Line 16 contains `"fpsCap": 0,` (resting uncapped state confirmed).
- **`D3DMetal.framework/D3DMetal`:** `strings -a` confirms `D3DM_MAX_FPS` is present in the D3DMetal binary.
- **`/Applications/Highball.app/Contents/MacOS/Highball`:** `strings -a` confirms `fpsCap`, `HB_PRESENT_PACE_FPS`, `VKD3D_FRAME_RATE`, `d3d11.preferredMaxFrameRate=`, `D3DM_ENABLE_METALFX`, and `MTL_HUD_ENABLED`, while `D3DM_MAX_FPS` is absent.

All claims in `R213-WITNESS-AND-LIMITER-AUDIT.md` match observed evidence without speculation.

---

## 4. Canonical Docs, Privacy/PII, R212 Pruning & Git State

- **Privacy/PII:** `grep -n "/Users/nima/" DECISIONS.md TASKS.md ROADMAP.md README.md` returned `NO_LOCAL_PATHS_FOUND`.
- **R211 & R212 closure in canonical docs:**
  - `DECISIONS.md` records `D-021` (`ROUTE_B_FULLRES_VT_QUALITY_REJECTED`, full-res `1472×960` `VTFrameProcessor` closed on base M3), `ALPHA_EXTERNAL_TEST_GATE = HOLD_FOR_FREEZE_ROOT_CAUSE`, and `D-022` reopen triggers intact.
  - `TASKS.md`, `ROADMAP.md`, and `README.md` accurately reflect R211 completion, R212 closure, and R213 witness hardening while keeping `ALPHA_EXTERNAL_TEST_GATE = HOLD_FOR_FREEZE_ROOT_CAUSE`.
- **`r212-vt-fullres-gate/` pruning:** `find ... -type f -exec file {} +` shows only `.h`, `.mm`, `.metal`, `.log`, `.err`, and `.md` files (0 Mach-O executables, 0 `.o` files).
- **Benchmark tests:** `PYTHONDONTWRITEBYTECODE=1 python3 tests/test_benchmark_metrics.py` passed (`Ran 43 tests in 1.747s`, `OK`).
- **Git state:** `git log -1 --oneline` shows `770a739 (HEAD -> main, origin/main, origin/HEAD) docs(r213): close D-021 full-res VT gate and record R211-R212 results`; `git diff --check` exited `0` with no whitespace/conflict issues; `git status -s` shows no unexpected R213 mutations.
