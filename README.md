<div align="center">

# FG-Metal

**Double your frame rate and cut input lag in Windows games on Apple Silicon — powered natively by Apple Metal 4 & MetalFX.**

[![Apple Silicon](https://img.shields.io/badge/Apple_Silicon-M1_to_M4+-000000?style=flat-square&logo=apple&logoColor=white)](https://support.apple.com/en-us/116943)
[![macOS](https://img.shields.io/badge/macOS-26%2B_%7C_Metal_4-0071E3?style=flat-square&logo=apple&logoColor=white)](ARCHITECTURE.md)
[![Universal](https://img.shields.io/badge/Universal-arm64_%2B_x86__64-2EA043?style=flat-square)](integrations/highball/README.md)
[![Verified](https://img.shields.io/badge/Local_Tests-16_CTest_%2B_69_Python-2EA043?style=flat-square)](docs/DEPENDENCIES.md#local-evidence)
[![License](https://img.shields.io/badge/License-Apache_2.0-blue?style=flat-square)](LICENSE)

[Why FG-Metal](#-why-fg-metal) · [Performance](#-performance--latency) · [Quick Start](#-quick-start) · [Controls](#-in-game-controls) · [Compatibility](#-compatibility) · [How It Works](#-how-it-works) · [FAQ](#-faq) · [Developers](#-for-developers)

</div>

---

## ✨ Why FG-Metal?

FG-Metal makes Windows games running on Mac feel smoother and more responsive using your Mac's built-in GPU — made for **Highball**, **CrossOver**, **Whisky**, **Sikarugir**, and **GPTK 4**.

- **2× Smoother Gameplay:** Turns 30–60 FPS into 60–120 FPS right on your Mac's GPU using Apple MetalFX.
- **Zero Extra Downloads:** Runs on built-in macOS frameworks — no giant AI model packs to hunt down.
- **Snappy Controls:** Built-in low-latency queue draining stops frames from piling up behind the GPU.
- **Clean HUDs & Private:** Keeps health bars, minimaps, and text sharp on the GPU — **never records your screen**.
- **Works Out of the Box Under Rosetta 2:** Ships as a single universal (`arm64 + x86_64`) library for Wine, D3DMetal, DXMT, and DXVK.

> [!NOTE]
> **Project Status — Active Development**
> - **Verified locally:** `16/16` universal CTest suites (unit, Metal 3/4, property tests & model checks), `9/9` portable core tests, `69/69` Python tests, and `15/15` Rosetta 2 `x86_64` checks pass with zero warnings.
> - **In progress:** Broad multi-title live Windows gameplay validation under Highball, CrossOver, and GPTK 4.

---

## 📊 Performance & Latency

Measured on **Apple M3** (`macOS 27.3.1`, `Xcode 27.3`, Release `-O3` universal build). Full data in [docs/VERIFICATION.md](docs/VERIFICATION.md).

### 1. Time to Generate One Frame (`1472×960` on Apple M3 — lower is better)

```mermaid
xychart-beta
    title "GPU Time per Generated Frame (ms, lower is better)"
    x-axis ["R189 Prototype", "Metal 3 Baseline", "Metal 4 ZSAD", "Metal 4 Fused", "Tier 1 Game MVs", "Static / Menu"]
    y-axis "Milliseconds (ms)" 0 --> 22
    bar [20.39, 7.12, 5.99, 5.89, 2.68, 0.72]
```

> **Takeaway:** A full moving frame takes **~5.89 ms** on an Apple M3 (`-71%` vs. the early R189 prototype). Static scenes/menus drop to **0.72 ms**, and games supplying engine motion vectors drop to **2.68 ms**.

### 2. Input-to-Present Lag Under GPU Load (lower is better)

```mermaid
xychart-beta
    title "Simulated Input-to-Present Latency (p50 ms, lower is better)"
    x-axis ["Uncapped 3-Frame Queue", "Low-Latency ON", "Low-Latency BOOST"]
    y-axis "Milliseconds (ms)" 0 --> 80
    bar [75.0, 21.0, 21.0]
```

> **Takeaway:** Draining the render queue cuts simulated input lag by **72%** (`75.0 ms → 21.0 ms`, with `0.00 ms` render-queue wait).

### 3. Measured Highlights

| Feature | Result | What It Means for You |
| --- | --- | --- |
| **Metal 4 + Fused HUD Pass** | **`5.89 ms`** p50 (`1472×960`, M3) | Fits comfortably inside a 120 Hz (`8.33 ms`) ProMotion frame budget |
| **Low-Latency Queue Drain** | **`75.0 → 21.0 ms`** (`-72%`) | Controls stay crisp even when your GPU is working at 100% |
| **Static / Menu Fast Path** | **`0.72 ms`** (`1.46×` faster) | Menus and pause screens barely touch your GPU |
| **ZSAD Flash-Proof Flow** | **`5.99 ms`** (`0.00 px` flash error) | Eliminates warping during explosions and muzzle flashes |
| **4-Slot Private GPU Heap** | **`0`** per-frame allocations | Prevents micro-stutters during sustained gameplay |
| **Scissor-Rect Status Pill** | **`~730×–2,920×`** fewer pixels | Corner overlay draws only `142×20` px instead of the whole screen |

---

## 🚀 Quick Start

### Step 1 — Check Requirements

- **Mac:** Apple Silicon (`M1`, `M2`, `M3`, `M4+`)
- **macOS:** macOS 26+ (`macOS 27+` recommended for full Metal 4 & `contentRect` features)
- **Build tools:** Xcode Command Line Tools, CMake 3.25+, and Ninja (`brew install cmake ninja`). See the [toolchain and dependency review](docs/DEPENDENCIES.md) for tested versions and platform coverage.

### Step 2 — Build FG-Metal

```sh
git clone https://github.com/nimbold/FG-Metal.git
cd FG-Metal

cmake -S . -B build/universal -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64"
cmake --build build/universal
```

### Step 3 — Launch Your Game

```sh
./integrations/highball/fgmetal-launch.sh --low-latency on --overlay -- \
  /path/to/wine64 "C:\Path\To\YourGame.exe"
```

> [!TIP]
> Background Wine and Steam helpers (`wineserver`, `wineboot`, `services.exe`, `steamwebhelper`, etc.) are automatically skipped so only the game window uses FG-Metal.

---

## 🎮 In-Game Controls

Change settings live while playing — no restart required:

| Shortcut | What It Does |
| --- | --- |
| **`Shift + F10`** | Turn Frame Generation **ON / OFF** |
| **`Shift + F11`** | Show or hide the corner status & 2× cadence pill |

You can also control any running game from Terminal (or a launcher UI) using `fgmetal-ctl`:

```sh
./build/universal/adapters/metal-inject/fgmetal-ctl --list             # Find running games
./build/universal/adapters/metal-inject/fgmetal-ctl STATUS             # Live FPS, GPU ms & latency JSON
./build/universal/adapters/metal-inject/fgmetal-ctl TOGGLE             # Toggle frame generation live
./build/universal/adapters/metal-inject/fgmetal-ctl LOW_LATENCY boost  # off | on | boost
./build/universal/adapters/metal-inject/fgmetal-ctl OVERLAY on         # Toggle corner indicator pill
./build/universal/adapters/metal-inject/fgmetal-ctl ZSAD on            # Flash-resistant optical flow
```

<details>
<summary><b>⚙️ Per-Game Profiles & Advanced Options</b></summary>

Save per-game defaults in `~/.config/fgmetal/profiles/<process_name>.json` (or `default.json`):

```json
{
  "enabled": true,
  "use_metal4": true,
  "low_latency": "on",
  "hud_protection": true,
  "hud_overlay": false,
  "use_zsad": false,
  "fps_cap": 0
}
```

| Environment Variable | Default | Purpose |
| --- | --- | --- |
| `FGMETAL_ENABLE` | `1` | Start enabled (`1`) or paused (`0`, toggle anytime via hotkey/IPC) |
| `FGMETAL_LOW_LATENCY` | `on` | `off`, `on` (queue depth ≤ 1), or `boost` (tightest wake timing) |
| `FGMETAL_METAL4` | `1` | Prefer native Metal 4 (`MTL4CommandQueue` + `MTL4FXFrameInterpolator`) |
| `FGMETAL_HUD_MODE` | `auto` | `auto` (fused GPU HUD protection) or `off` |
| `FGMETAL_HUD_OVERLAY` | `0` | Show compact `142×20` GPU status & 2× cadence pill |
| `FGMETAL_ZSAD` | `0` | Flash-resistant zero-mean SAD optical flow |
| `FGMETAL_FPS_CAP` | `0` | Manual source FPS cap (`0` = automatic ProMotion/VRR cap) |
| `FGMETAL_CONTENT_RECT` | *(empty)* | `x,y,w,h` crop to exclude black letterbox/pillarbox bars |
| `FGMETAL_TARGET_PROCESS` | *(empty)* | Restrict attachment to processes matching a name substring |
| `FGMETAL_DISABLE` | `0` | Hard kill-switch — skips all hooking immediately |

Launcher flags (`./integrations/highball/fgmetal-launch.sh --help`):
`--dylib PATH`, `--low-latency off|on|boost`, `--overlay`, `--zsad`, `--fps-cap HZ`, `--no-metal4`, `--target NAME`, `--log PATH`.

</details>

---

## 🧩 Compatibility

| Wrapper / Graphics Layer | How It Connects | Metal 4 | Low-Latency | Current Status |
| --- | --- | :---: | :---: | --- |
| **Highball / CrossOver / Whisky / Sikarugir** | `libfgmetal_inject.dylib` + [Highball Manifest](integrations/highball/highball-manifest.json) | ✅ | ✅ Auto + Reflex SHM | 🚧 Live multi-title testing in progress |
| **D3DMetal (GPTK 4 `D3DM_MTL4=1`)** | `MTL4CommandQueue::signalDrawable:` interposer | ✅ | ✅ Auto + Reflex SHM | ✅ Verified (synthetic `arm64` & `x86_64`) |
| **D3DMetal (Metal 3 `D3DM_MTL4=0`)** | `MTLCommandBuffer` / `CAMetalDrawable` interposer | — | ✅ Auto + Reflex SHM | ✅ Verified (synthetic `arm64` & `x86_64`) |
| **DXMT (D3D11 / D3D12 → Metal)** | Interposer or C-ABI [DXMT Adapter](adapters/dxmt/fgmetal_dxmt_adapter.h) | ✅ | ✅ Built-in | ✅ Verified (synthetic + sRGB) |
| **DXVK / MoltenVK** | Interposer + [Swapchain A/B Ledger](adapters/dxvk/swapchain_ab_ledger.hpp) | ✅ | ✅ Auto + Reflex SHM | ✅ Verified (synthetic + BFS model-checked) |
| **Streamline / DLSS / FSR Proxies** | Tier 1 [UpscalerBridge](adapters/d3dmetal/upscaler_bridge.hpp) | ✅ | ✅ [Wine Reflex SHM](adapters/wine-reflex/README.md) | ✅ Verified (chained + burst) |

---

## 🧠 How It Works

```mermaid
flowchart LR
    Game["Windows Game"] --> LL["Low-Latency Pacer"]
    LL --> Hook["Metal 3 & 4 Hook"]
    Hook -->|"Engine MVs"| T1["Tier 1: Temporal Scaler + MetalFX"]
    Hook -->|"Color Only"| T2["Tier 2: Optical Flow + MetalFX + HUD Guard"]
    T1 --> Display["ProMotion / VRR Display (2x FPS)"]
    T2 --> Display
```

- **Tier 2 — Works in Any Game:** Copies consecutive frames on the GPU (zero CPU wait), estimates motion with coarse `1/8`-res FidelityFX optical flow, generates the in-between frame with Apple MetalFX, and keeps HUD elements sharp in a single tile-cached pass.
- **Tier 1 — Zero-Ghosting Native Motion:** When a game or upscaler proxy (such as MIT `DuolaD/MetalStream`) provides real motion vectors, depth, and UI layers, FG-Metal skips optical flow and chains `MTL4FXTemporalScaler` directly into `MTL4FXFrameInterpolator`.

---

## 🛡️ Reliability & Verification

FG-Metal separates automated host/Rosetta verification from live Windows gameplay testing so status claims stay transparent:

| Verification Tier | Scope | Status |
| --- | --- | --- |
| **Universal `arm64 + x86_64` Release** | 16 CTest suites (unit, Metal 3/4 GPU, IPC, adapters, property tests, BFS model checks) | ✅ **16/16 Passed** (0 warnings) |
| **Portable Core (Non-Metal C++23)** | Core scheduler, C ABI, pacing, DXVK ledger, property & model tests | ✅ **9/9 Passed** (0 warnings) |
| **Python Analysis & Build Configuration** | Benchmark metrics, HUD masking, trace analysis, SDK selection | ✅ **69/69 Passed** |
| **Rosetta 2 `x86_64` Execution** | `arch -x86_64` on Apple M3, excluding the injection harness | ✅ **15/15 Passed** |
| **Live Windows Gameplay** | Multi-title gameplay soaks under Highball, CrossOver, and GPTK 4 | 🚧 **In Progress** |

<details>
<summary><b>🔬 Engineering Audit Highlights (Hardening, Speedups & Formal Invariants)</b></summary>

Two full-stack adversarial audits hardened concurrency, GPU synchronization, and edge-case invariants across the entire stack (full report in [docs/VERIFICATION.md](docs/VERIFICATION.md)):

- **38 verified root-cause fixes** across Metal 3/4 cross-queue event isolation, SIMD-uniform ZSAD optical flow, macOS BSD `accept()` nonblocking socket timeouts, immortal interposer singletons, `int64_t` overflow-free timestamp interpolation, and strict A/B swapchain aliasing checks.
- **CPU & tooling speedups:** `58.4×` faster `LowLatencyController::telemetry()`, `1.74×` faster `SwapchainAbLedger`, `6.10×` faster trace analysis (`O(N²) → O(N log N)`), and `8.19×` faster identical-frame benchmark evaluation.
- **Formal & randomized guarantees:** Exhaustive/bounded BFS model checkers verify scheduler `A + R ≤ 1`, ticket deadline accounting, temporal controller exclusivity, and `SwapchainAbLedger` pin conservation; every historical bug fix is locked down by a deterministic regression or property test.

</details>

---

## ❓ FAQ

<details>
<summary><b>Does FG-Metal record my screen or need Screen Recording permission?</b></summary>

No. FG-Metal works directly inside Metal on the GPU and never touches ScreenCaptureKit, screenshots, or CPU pixel readbacks.
</details>

<details>
<summary><b>How do I completely disable FG-Metal for a game if something looks wrong?</b></summary>

Press **`Shift + F10`** in-game to pause immediately, or set `FGMETAL_DISABLE=1` to bypass all hooking completely.
</details>

<details>
<summary><b>Do I need to download AI model weights?</b></summary>

No. The default backend (`FFX_METALFX`) runs entirely on Apple's built-in MetalFX framework. Practical-RIFE v4.26 remains available as an optional developer backend.
</details>

<details>
<summary><b>Will FG-Metal interfere with Steam, Wine helpers, or anti-cheat?</b></summary>

Helper processes (`steamwebhelper`, `wineserver`, `wineboot`, etc.) are skipped automatically. Do not inject third-party libraries into competitive multiplayer games with strict kernel/client anti-cheat.
</details>

---

## 🛠️ For Developers

| Component | Path | Purpose |
| --- | --- | --- |
| **Universal Interposer & CLI** | [adapters/metal-inject/](adapters/metal-inject/) | `libfgmetal_inject.dylib` + `fgmetal-ctl` (`arm64 + x86_64`) |
| **Highball Integration Pack** | [integrations/highball/](integrations/highball/) | `highball-manifest.json`, `fgmetal-launch.sh`, wrapper docs |
| **Tier 1 Upscaler Bridge** | [adapters/d3dmetal/upscaler_bridge.hpp](adapters/d3dmetal/upscaler_bridge.hpp) | Chained `MTL[4]FXTemporalScaler` → `MTL[4]FXFrameInterpolator` |
| **Wine Reflex C-ABI Bridge** | [adapters/wine-reflex/](adapters/wine-reflex/) | `libfgmetal_reflex.dylib` POSIX SHM bridge (`fakenvapi` / `dxvk-nvapi` / `MetalStream`) |
| **DXMT Clean C-ABI Adapter** | [adapters/dxmt/fgmetal_dxmt_adapter.h](adapters/dxmt/fgmetal_dxmt_adapter.h) | License-isolated Apache-2.0 dynamic adapter (`libfgmetal_dxmt_adapter.dylib`) |
| **Renderer-Independent SDK** | [include/framegen/](include/framegen/) | C++23 & C ABI core, `LowLatencyController`, `VrrFramePacer`, Metal adapter |

<details>
<summary><b>🧪 Preview App, Test Suites & Optional Backends</b></summary>

```sh
# Standalone MetalFX preview app (no game or weights required)
cmake -S . -B build/preview -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build/preview --target framegen-test-metal
build/preview/adapters/test-metal/framegen-test-metal.app/Contents/MacOS/framegen-test-metal

# Run full universal CTest suite (16 tests) + Python suite (69 tests)
ctest --test-dir build/universal --output-on-failure
python3 -m unittest discover -s tests -p "test_*.py"

# Build & test portable non-Metal C++23 core only (9 tests)
cmake -S . -B build/core -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DFRAMEGEN_BUILD_METAL=OFF
cmake --build build/core && ctest --test-dir build/core --output-on-failure

# Optional Practical-RIFE v4.26 neural backend
FRAMEGEN_METAL_BACKEND=RIFE FRAMEGEN_MODEL_WEIGHTS=/path/to/rife-v4.26.fgweights ...
```

See [RIFE setup](tools/rife/README.md) for the isolated Python environment,
checkpoint verification and 13 additional offline tests.

</details>

---

## 📄 License & Documentation

Licensed under **[Apache-2.0](LICENSE)**. Clean-room boundaries and third-party notices (MIT AMD FidelityFX Optical Flow v5, optional MIT Practical-RIFE v4.26) are documented in [PROVENANCE.md](PROVENANCE.md).

[Architecture](ARCHITECTURE.md) · [Verification Audit](docs/VERIFICATION.md) · [Roadmap](ROADMAP.md) · [Highball Guide](integrations/highball/README.md) · [HUD Preservation](docs/HUD_PRESERVATION.md) · [Temporal Quality](docs/TEMPORAL_QUALITY.md) · [Contributing](CONTRIBUTING.md) · [Provenance](PROVENANCE.md)
