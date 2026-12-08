# FG-Metal

**GPU-native frame generation for macOS & Apple silicon — zero screen capture, strictly evidence-gated.**

[![License](https://img.shields.io/badge/License-Apache--2.0-blue.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/Platform-macOS%20%7C%20Apple%20Silicon-lightgrey.svg)](#quick-start)
[![C++23](https://img.shields.io/badge/C%2B%2B-23-00599C.svg)](CMakeLists.txt)
[![Tests](https://img.shields.io/badge/CTest-10%2F10%20Passing-brightgreen.svg)](docs/VERIFICATION.md)
[![Backends](https://img.shields.io/badge/Backends-FFX__METALFX%20%7C%20RIFE-7A4DFF.svg)](#backends--architecture)

FG-Metal turns 30 fps game/app frames into smoother ~60 fps output directly on Apple silicon GPUs.
It combines a renderer-independent **C++23 / Metal SDK** (supporting both **`FFX_METALFX`** — zero-weights MIT FidelityFX Optical Flow v5 + GPU SCD + separable HUD stability + `MTLFXFrameInterpolator` — and **Metal RIFE v4.26**), a **pure C++23 Auto-VRR frame pacer**, adapter foundations for **D3DMetal** and **DXVK**, and a supervised **MetalFX live prototype (`R189`)**.

> [!IMPORTANT]
> **Not a drop-in mod for arbitrary games.**
> The `R189` live prototype is scoped to one title (Elden Ring, offline), one translation stack (Highball / D3DMetal), and Apple M3 at 60 Hz.
> External alpha testing remains held (`HOLD_FOR_FREEZE_ROOT_CAUSE`), and Step 11E (`11E_READY = NO`) remains gated on a live integrated Wine/DXVK session.

---

## Backends & Architecture

- **Zero Screen Capture:** Apps hand over GPU textures directly — no desktop recording or CPU pixel readbacks.
- **`FFX_METALFX` Backend (`FRAMEGEN_METAL_BACKEND=FFX_METALFX`):** Runs identically in-process on both **`x86_64` (Rosetta 2)** and **`arm64` (native)** with **zero external model weights** — pairing `8×8` coarse-to-fine Optical Flow v5 (`2.60 ms` M3 p50 at `1472×960`), GPU Scene Change Detection (`0.04 ms`), `MTLFXFrameInterpolator`, and a clean-room separable `1×5`+`5×1` HUD stability pass (`0.28 ms`).
- **Game-Supplied Motion & Depth Path:** `encode_interpolate_with_game_motion` lets FSR 2 / DLSS / Streamline adapters pass engine motion vectors and depth directly to `MTLFXFrameInterpolator`, skipping optical flow.
- **Safety-First Pacing & Auto-VRR:** Bounded presentation scheduling with real-source fallback, plus `VrrFramePacer` / `MetalDisplayPacer` for hitch-safe `nextDrawable` pacing and ProMotion/FreeSync VRR caps.
- **Evidence-Gated:** Every performance and quality claim is backed by falsifiable measurements and formal property/model checks ([docs/VERIFICATION.md](docs/VERIFICATION.md)).

```mermaid
flowchart LR
    App["Game / Renderer"] -->|"GPU Textures (Zero Readback)"| ABI["C ABI & C++ SPI"]
    ABI --> Sched["Presentation Scheduler & VrrFramePacer"]
    Sched -->|"FFX_METALFX (x86_64 + arm64)"| FFX["OF v5 + GPU SCD -> MetalFX -> Separable HUD"]
    Sched -->|"Game MV + Depth"| GMV["MetalFX Direct + Separable HUD"]
    Sched -->|"RIFE"| RIFE["Metal RIFE v4.26 + Temporal Quality"]
    Sched -->|"Late Fallback"| Disp["Display (CAMetalLayer)"]
    FFX --> Disp
    GMV --> Disp
    RIFE --> Disp
```

---

## Status at a Glance

| Track | Status | Key Evidence |
| --- | --- | --- |
| **Core SDK & C ABI** (`src/`, `include/`) | **Verified** | **`10/10` CTest** (incl. property tests, BFS model checkers, Metal OF/SCD/HUD, VRR pacer, DXVK ledger), **`45/45` Python metric tests**, **`8/8` Core-only non-Metal CTest** |
| **`FFX_METALFX` Backend** (`src/metal/ffx_optical_flow.*`) | **Verified (`x86_64` + `arm64`)** | `7.06–7.12 ms` idle M3 p50 full pipeline at `1472×960` (`2.60 ms` OF v5 + `0.04 ms` SCD + `0.28 ms` HUD + MetalFX); collapses `R176` helmet ghosting `3 peaks → 1`; C ABI & `FrameGenerator` tested |
| **Auto-VRR Frame Pacer** (`src/pacing/`, `src/metal/`) | **Verified** | Pure C++23 `VrrFramePacer` + macOS `MetalDisplayPacer` (`60→58`, `120→116`, `144→139`, `240→232` Hz); wall-clock 120 Hz pacing verified (`42.15 ms` vs `41.67 ms`) |
| **Adapter Foundations** (`adapters/`) | **Core Verified** | `adapters/d3dmetal/upscaler_bridge.hpp` (`UpscalerFramePacket`); `adapters/dxvk/swapchain_ab_ledger.hpp` (`SwapchainAbLedger`, `5/5` tests); live Step 11E still `NOT READY` |
| **Metal RIFE v4.26 Backend** (`src/metal/rife_model.*`) | **Offline / Synthetic** | **8.61×** faster model load (`5.89 ms`), fused warp+postprocess kernel, [docs/TEMPORAL_QUALITY.md](docs/TEMPORAL_QUALITY.md) |
| **Live 30→60 Alpha (`R189` & `FfxMetalFXLiveProvider`)** | **Internal Prototype** | `R189` `1440` res: `14,914/14,914/0` `SOURCE`, `0.256%` misses, unanimous `PREFER_FG_ON` ([DECISIONS.md](DECISIONS.md)); drop-in `FfxMetalFXLiveProvider` smoke-verified on `x86_64` & `arm64` |
| **External Alpha Gate** | **HELD** | `HOLD_FOR_FREEZE_ROOT_CAUSE` — requires root-cause fix or bounded mitigation ([TASKS.md](TASKS.md)) |

---

## Performance & Code Size

Idle Apple M3 GPU pipeline comparison (`1472×960`, median GPU time) and core SDK startup optimizations (`Release` `-O3`):

```mermaid
xychart-beta
    title "1472x960 Apple M3 GPU Cost (ms — lower is better)"
    x-axis ["OF / Matcher", "HUD / Post", "Full Pipeline"]
    y-axis "Milliseconds (ms)" 0 --> 22
    bar [8.75, 0.0, 15.0]
    bar [2.60, 0.28, 7.06]
```

*`R189` cold baseline (`8.75 ms` `r110CoarseMatch`, `~15.0 ms` cold / `20.7 ms` late-session combined) vs. `FFX_METALFX` (`2.60 ms` `8×8` OF v5 + `0.04 ms` SCD + `0.28 ms` separable HUD + `MTLFXFrameInterpolator` = `7.06 ms` p50).*

```mermaid
xychart-beta
    title "Startup & Model Load Latency (ms — lower is better)"
    x-axis ["RIFE Weight Load", "Metal Device Create"]
    y-axis "Milliseconds (ms)" 0 --> 55
    bar [50.7, 51.1]
    bar [5.9, 6.5]
```

*Baseline (`f5a3b34`) vs. `RIFE` (`main`): `MetalRifeModel::load` **50.67 ms → 5.89 ms (8.61×)**; `Device::create` **51.10 ms → 6.46 ms (7.91×)**.*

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

# 2. Run all 10 C++ / Metal / property / model-checker test suites
ctest --test-dir build --output-on-failure

# 3. Run Python benchmark & metric unit tests (45 tests, stdlib only)
PYTHONDONTWRITEBYTECODE=1 python3 tests/test_benchmark_metrics.py
```

### Selecting the Metal Backend

```sh
# Zero-weights FidelityFX Optical Flow v5 + SCD + MetalFX + HUD stability (x86_64 & arm64):
export FRAMEGEN_METAL_BACKEND=FFX_METALFX

# Or default Practical-RIFE v4.26 (requires local .fgweights):
export FRAMEGEN_METAL_BACKEND=RIFE
export FRAMEGEN_METAL_MODEL_VARIANT=QUALITY   # or BALANCED
```

<details>
<summary>Optional: Core-only build (no Metal), Metal preview app, and synthetic benchmarks</summary>

**Core-only build (cross-platform, no Metal):**
```sh
cmake -S . -B build-core -G Ninja -DFRAMEGEN_BUILD_METAL=OFF -DFRAMEGEN_BUILD_TEST_METAL=OFF
cmake --build build-core
ctest --test-dir build-core --output-on-failure
```

**Metal preview app:**
```sh
open build/adapters/test-metal/framegen-test-metal.app
```

**Synthetic benchmark & pacing simulation:**
```sh
cmake -S . -B build-release -G Ninja -DCMAKE_BUILD_TYPE=Release -DFRAMEGEN_BUILD_TOOLS=ON
cmake --build build-release --target framegen-benchmark-metal
FRAMEGEN_METAL_BACKEND=FFX_METALFX python3 tools/benchmark/bench.py run \
  --corpus tools/benchmark/corpus/synthetic-motion/manifest.json \
  --backend build-release/tools/benchmark/framegen-benchmark-metal \
  --output test-results/benchmarks/ffx-metalfx-synthetic-motion.json

build-release/tests/framegen-pacing-host
```

</details>

---

## Repository Layout

```text
include/framegen/    Public C ABI, C++ backend SPI, and pure C++23 VrrFramePacer
src/                 Core, Metal backend (FFX_METALFX + RIFE + MetalDisplayPacer), pacing, quality
adapters/            test-metal preview host; d3dmetal upscaler contract; dxvk A/B ledger
backends/            Reserved algorithm candidates
tools/               Benchmark runner, synthetic corpus, RIFE conversion tools
tests/               10 CTest suites (incl. property/model, Metal OF/SCD/HUD, VRR, DXVK ledger) + Python checks
docs/                Architecture, verification, benchmark, HUD, temporal quality, provenance, round reports
experiments/         Live R127/R189/FfxMetalFXLiveProvider prototypes & local R&D harnesses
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
| [ROADMAP.md](ROADMAP.md) | Phase status, `FFX_METALFX` integration, and Step 11E reopen criteria |
| [docs/BENCHMARK.md](docs/BENCHMARK.md) | Synthetic corpus format, metrics, and evaluation limits |
| [docs/HUD_PRESERVATION.md](docs/HUD_PRESERVATION.md) | Explicit UI-plane and automatic HUD confidence masking |
| [docs/TEMPORAL_QUALITY.md](docs/TEMPORAL_QUALITY.md) | Synthetic temporal quality benchmarks |
| [PROVENANCE.md](PROVENANCE.md) | Third-party licenses, model weights, and rights records |

- **Clean-Room & Core Independence:** `src/` and `include/` never depend on Highball, Wine, D3DMetal, DXMT, or DXVK, and contain zero GPL-3.0 or proprietary frame-generation code.
- **Contributing:** See [CONTRIBUTING.md](CONTRIBUTING.md). Commits follow [Conventional Commits](https://www.conventionalcommits.org/).
- **License:** [Apache License 2.0](LICENSE).

---

## Credits & Acknowledgements

FG-Metal builds on and learned from the following open-source projects (all third-party provenance and license notices are tracked in [PROVENANCE.md](PROVENANCE.md)):

- **[AMD FidelityFX SDK](https://github.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK)** (MIT) — Optical Flow v5 (`ffx_opticalflow`) and histogram-based Scene Change Detection (`SCD`) compute algorithms ported to Metal Shading Language in [`src/metal/ffx_optical_flow.metal`](src/metal/ffx_optical_flow.metal).
- **[Practical-RIFE](https://github.com/hzwer/Practical-RIFE)** (MIT) — RIFE v4.26 `IFNet_HDv3` model architecture and reference weights used by the Metal RIFE backend.
- **[MetalGoose](https://github.com/Stallion77RepoOfficial/MetalGoose)** (GPL-3.0, architectural inspiration only — zero GPL code copied) — Inspired our Apple Silicon `VTMotionEstimationSession` Media Engine feasibility probe and clean-room Apache-2.0 stateless thin-stroke static HUD stability pass.
- **[fsr4-native-macos](https://github.com/UzenUPoZiTiV4ik/fsr4-native-macos)** (MIT display hook) — Inspired the Auto-VRR refresh-rate detection, `CAMetalLayer.displaySyncEnabled` policy management, and hybrid sleep/yield `nextDrawable` pacing in `VrrFramePacer` / `MetalDisplayPacer`.
- **[MetalDuck](https://github.com/Nycolazs/MetalDuck)** (MIT) — Reference for macOS Metal frame-generation pipelines and adaptive headroom pacing.
- **[rdr2-mac-framegen](https://github.com/harpjo60-lgtm/rdr2-mac-framegen)** (MIT) — Inspired the `UpscalerFramePacket` / game-supplied motion-vector & depth handoff to `MTLFXFrameInterpolator` in [`adapters/d3dmetal/upscaler_bridge.hpp`](adapters/d3dmetal/upscaler_bridge.hpp).
- **[lsfg-vk](https://git.lsfg-vk.dev/lsfg-vk-archive)** (`v1.0.0`, MIT) — Reference for Vulkan swapchain A/B slot interception and lifecycle design in [`adapters/dxvk/swapchain_ab_ledger.hpp`](adapters/dxvk/swapchain_ab_ledger.hpp) *(zero Lossless Scaling proprietary material is used or permitted)*.
