# FG-Metal

**GPU-native frame generation for macOS & Apple silicon — zero screen capture, strictly evidence-gated.**

[![License](https://img.shields.io/badge/License-Apache--2.0-blue.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/Platform-macOS%20%7C%20Apple%20Silicon-lightgrey.svg)](#quick-start)
[![C++23](https://img.shields.io/badge/C%2B%2B-23-00599C.svg)](CMakeLists.txt)
[![Tests](https://img.shields.io/badge/CTest-7%2F7%20Passing-brightgreen.svg)](docs/VERIFICATION.md)
[![Alpha Status](https://img.shields.io/badge/Alpha-R189%20Internal%20Baseline-orange.svg)](#live-3060-alpha-r189)

FG-Metal turns 30 fps game/app frames into smoother ~60 fps output directly on Apple silicon GPUs.
It combines a reusable **C++23 / Metal SDK** with a supervised **MetalFX live prototype (`R189`)**.

> [!IMPORTANT]
> **Not a drop-in mod for arbitrary games.**
> The `R189` live prototype is scoped to one title (Elden Ring, offline), one translation stack (Highball / D3DMetal), and Apple M3 at 60 Hz.
> External alpha testing is currently held (`HOLD_FOR_FREEZE_ROOT_CAUSE`).

---

## What is FG-Metal?

- **Zero Screen Capture:** Apps hand over GPU textures directly — no desktop recording or CPU pixel readbacks.
- **Safety-First Pacing:** If a generated frame misses its display deadline, the scheduler automatically falls back to the real frame.
- **HUD Protection:** Supports explicit UI-layer compositing and automatic screen-space HUD masking ([docs/HUD_PRESERVATION.md](docs/HUD_PRESERVATION.md)).
- **Evidence-Gated:** Every performance and quality claim is backed by falsifiable measurements and formal property/model checks ([docs/VERIFICATION.md](docs/VERIFICATION.md)).

```mermaid
flowchart LR
    App["Game / Renderer"] -->|"GPU Textures (Zero Readback)"| ABI["C ABI & C++ SPI"]
    ABI --> Sched["Presentation Scheduler"]
    Sched -->|"On-Time"| Metal["Metal Backend (RIFE / MetalFX)"]
    Sched -->|"Late Fallback"| Disp["Display (CAMetalLayer)"]
    Metal -->|"HUD + Quality Policy"| Disp
```

---

## Status at a Glance

| Track | Status | Key Evidence |
| --- | --- | --- |
| **Core SDK & C ABI** (`src/`, `include/`) | **Verified** | `7/7` CTest (incl. property tests & BFS model checkers), `45/45` Python metric tests, `src/` trimmed **−36.6%** (`8,056 → 5,107` lines) |
| **Metal RIFE v4.26 Backend** (`src/metal/`) | **Offline / Synthetic** | **8.61×** faster model load (`5.89 ms`), fused warp+postprocess kernel, [docs/TEMPORAL_QUALITY.md](docs/TEMPORAL_QUALITY.md) |
| **Live 30→60 Alpha (`R189`)** | **Internal Prototype** | `1440` res: `14,914/14,914/0` `SOURCE`, `0.256%` misses, unanimous `PREFER_FG_ON` ([DECISIONS.md](DECISIONS.md)) |
| **External Alpha Gate** | **HELD** | `HOLD_FOR_FREEZE_ROOT_CAUSE` — requires root-cause fix or bounded mitigation ([TASKS.md](TASKS.md)) |
| **Alternative Base-M3 Backends (`R193–R212`)** | **Deferred** | `VTFrameProcessor`, `Vision`, `0.25×` RIFE, & pyramid flow rejected on quality/perf gates |
| **DXMT / DXVK / 60→120 Hz** | **Stopped / Not Attempted** | DXMT `STOP`; DXVK `11E NOT READY` ([Step 11 Closeout](docs/reports/step11-closeout/reconciliation.md)) |

---

## Performance & Code Size

Recent core SDK and Metal backend optimizations (`Release` `-O3`, Apple M3, median of 3 runs):

```mermaid
xychart-beta
    title "Startup & Model Load Latency (ms — lower is better)"
    x-axis ["RIFE Weight Load", "Metal Device Create"]
    y-axis "Milliseconds (ms)" 0 --> 55
    bar [50.7, 51.1]
    bar [5.9, 6.5]
```

*Baseline (`f5a3b34`) vs. Current (`main`): `MetalRifeModel::load` **50.67 ms → 5.89 ms (8.61×)**; `Device::create` **51.10 ms → 6.46 ms (7.91×)**.*

```mermaid
xychart-beta
    title "Core Library Lines of Code (src/ — lower is better)"
    x-axis ["c_api.cpp", "metal_backend + shaders", "rife_model", "scheduler", "other core"]
    y-axis "Lines of Code" 0 --> 2500
    bar [2316, 2365, 1410, 758, 1207]
    bar [1260, 1295, 925, 638, 989]
```

*Total `src/` reduced from **8,056 → 5,107 lines (−36.6%)** while keeping the public C ABI intact and `-Wall -Wextra -Wpedantic` warning-free. See [docs/VERIFICATION.md](docs/VERIFICATION.md) for the full audit, hardware ceilings, and formal invariant proofs.*

---

## Quick Start

### Requirements

- **Mac:** Apple silicon (for Metal backend & preview app); core library builds on any C++23 host
- **Tools:** Clang, CMake `>= 3.25`, Ninja, Python 3

### Build & Run All Tests

```sh
# 1. Configure & build core library, Metal backend, and tests
cmake -S . -B build -G Ninja
cmake --build build

# 2. Run all 7 C++ / Metal / property / model-checker test suites
ctest --test-dir build --output-on-failure

# 3. Run Python benchmark & metric unit tests (45 tests, stdlib only)
PYTHONDONTWRITEBYTECODE=1 python3 tests/test_benchmark_metrics.py
```

<details>
<summary>Optional: Core-only build (no Metal), Metal preview app, and synthetic benchmarks</summary>

**Core-only build (cross-platform, no Metal):**
```sh
cmake -S . -B build-core -G Ninja -DFRAMEGEN_BUILD_METAL=OFF -DFRAMEGEN_BUILD_TEST_METAL=OFF
cmake --build build-core
ctest --test-dir build-core --output-on-failure
```

**Metal preview app** (requires local weights at `models/local/rife-v4.26/rife-v4.26.fgweights` or `FRAMEGEN_MODEL_WEIGHTS`):
```sh
open build/adapters/test-metal/framegen-test-metal.app
# Optional precision: FRAMEGEN_METAL_MODEL_VARIANT=QUALITY|BALANCED (default: QUALITY)
```

**Synthetic benchmark & pacing simulation:**
```sh
cmake -S . -B build -G Ninja -DFRAMEGEN_BUILD_TOOLS=ON
cmake --build build --target framegen-benchmark-metal
python3 tools/benchmark/bench.py run \
  --corpus tools/benchmark/corpus/synthetic-motion/manifest.json \
  --backend build/tools/benchmark/framegen-benchmark-metal \
  --output test-results/benchmarks/rife-v4.26-raw-synthetic-motion.json

build/tests/framegen-pacing-host
```

</details>

---

## Live 30→60 Alpha (`R189`)

The live integration in [`experiments/metalfx_frame_interpolator_R93/`](experiments/metalfx_frame_interpolator_R93/) captures source frames on the GPU, computes coarse-to-fine motion vectors, and interpolates via `MTLFXFrameInterpolator` directly into `CAMetalLayer`.

- **Recommended Setting (`R215`):** `1440` horizontal (`1440×956`) — gives `14,914/14,914/0` `SOURCE`, `0.256%` deadline misses, `0.559%` `droppedInternal`, and unanimous `PREFER_FG_ON` across all 4 test categories.
- **20.4-min Soak (`R189` at `1470×956`):** `32,871/32,871` `SOURCE`, `0` ordering violations, `0` `nextDrawableNil`, `8.75–9.07 ms` cold / `12.17 ms` late-session `estimatorGpuExec` median.
- **Protected Regions:** `R165` status bars, `R170` letterbox borders, and opt-in `R185` Souls counter ROI.
- **Open Blocker (`HOLD_FOR_FREEZE_ROOT_CAUSE`):** Opportunistic freeze witness capture (`r213_freeze_witness.py`) is diagnostic only; external alpha requires a root-cause fix or reviewed bounded mitigation.

<details>
<summary>R193–R212 Alternative Backend Evaluation & Historical Milestones (R121–R139)</summary>

| Rounds | Investigated Path | Outcome | Primary Rejection Reason |
| --- | --- | --- | --- |
| **R193–R194** | Single-scale `R108`/`R189` coarse block tuning | **Closed** | Fixing fast foreground ghosting broke `2–4 px` slow camera pans |
| **R196–R197** | Apple `VTFrameProcessor` (`x86_64`) & `Vision` flow | **Closed** | `VT` unsupported under Rosetta; `Vision` `18.3 ms` + `0.365` foreground error |
| **R199** | Post-MetalFX 6-hypothesis spatial MV repair | **Closed** | Regressed `tarnished_torso_tabard` (`0.812 < 0.820`) |
| **R200** | Full-res `1470×956` Metal FP16 RIFE (`rife-v4.26`) | **Closed** | `91.95 ms` GPU median and `+771 MiB` working set on Apple M3 |
| **R204–R205** | `0.25×` flow-only RIFE + `MTLFX` / warp | **Closed** | `29.7%–94.8%` slow-pan collapse + `12.6×` contended GPU scaling (`31.83 ms`) |
| **R206** | Stateless relative-contrast HUD mask | **Parked** | `ov=0` on single-frame `MTLFX` (`ROUTE_E` insufficient evidence) |
| **R207** | 3-level analytical pyramid flow + custom warp | **Closed** | `12.271 ms` idle GPU (`> 6.5 ms` stop) and worse `R176` EPE than `R189` |
| **R208** (`<= 720p`) | Downscaled native `arm64` ANE `VTFrameProcessor` | **`REJECTED`** | Blur, `MTLFXSpatialScaler` oversharpening, `30×–63×` slow-pan MAE, `151/255` HUD bleed |
| **R208 / R212** (`1472×960`) | Full-res native `arm64` `VTFrameProcessor` | **`REJECTED`** | `ONLY_420V_SUPPORTED`; `~98%` slow-pan error & `bg_only` breakdown |

- **R121–R122:** Overlapped GPU execution cut source cadence impact to `+0.01%`.
- **R123–R135:** Decoupled display pump, transactional source ownership, and fixed-latency 30→60 scheduling.
- **R136–R139:** Fixed `1.27 s` pump starvation (`183 ms` max gap post-fix) and built the first reversible D3DMetal alpha candidate.
- **Closed Renderer Routes:** GPTK4/D3DMetal proxy (`PARTIAL PASS`), DXMT (`STOP`), DXVK-MacOS ([Step 11 Closeout](docs/reports/step11-closeout/reconciliation.md)).

</details>

---

## Repository Layout

```text
include/framegen/    Public C ABI and C++ backend SPI
src/                 Core, Metal backend, pacing, quality, diagnostics
adapters/            test-metal preview host; d3dmetal, dxmt, dxvk reserved
backends/            Reserved algorithm candidates
tools/               Benchmark runner, synthetic corpus, RIFE conversion tools
tests/               7 CTest suites (incl. property tests & model checkers) + Python checks
docs/                Architecture, verification, benchmark, HUD, temporal quality, round reports
experiments/         Live R127/R189 alpha runtime & local R&D harnesses (evidence gitignored)
```

> [!NOTE]
> Large binary weights (`*.fgweights`), personal Highball configs, witness dumps, frame PNGs, raw logs, and probe binaries are excluded via [`.gitignore`](.gitignore) and remain strictly local.

---

## Documentation & License

| Document | Purpose |
| --- | --- |
| [ARCHITECTURE.md](ARCHITECTURE.md) | Module boundaries, resource ownership, synchronization, clock domains |
| [docs/VERIFICATION.md](docs/VERIFICATION.md) | Performance benchmarks, LOC audit, property tests, and formal invariant proofs |
| [DECISIONS.md](DECISIONS.md) | Accepted engineering constraints, `R189` promotion, and `R193–R208` deferral |
| [TASKS.md](TASKS.md) | Open external-alpha freeze gate (`HOLD_FOR_FREEZE_ROOT_CAUSE`) & Alpha-1 checks |
| [ROADMAP.md](ROADMAP.md) | Phase status, Alpha-1 deferral on `R189`, and reopen criteria |
| [docs/BENCHMARK.md](docs/BENCHMARK.md) | Synthetic corpus format, metrics, and evaluation limits |
| [docs/HUD_PRESERVATION.md](docs/HUD_PRESERVATION.md) | Explicit UI-plane and automatic HUD confidence masking |
| [docs/TEMPORAL_QUALITY.md](docs/TEMPORAL_QUALITY.md) | Synthetic temporal quality benchmarks |
| [PROVENANCE.md](PROVENANCE.md) | Third-party licenses, model weights, and rights records |

- **Clean-Room & Core Independence:** `src/` and `include/` never depend on Highball, Wine, D3DMetal, DXMT, or DXVK, and contain zero third-party GPL-3.0 or proprietary frame-generation code.
- **Contributing:** See [CONTRIBUTING.md](CONTRIBUTING.md). Commits follow [Conventional Commits](https://www.conventionalcommits.org/).
- **License:** [Apache License 2.0](LICENSE).
