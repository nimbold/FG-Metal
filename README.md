<div align="center">

# FG-Metal

**Smooth 2× frame generation and ultra-low-latency pacing for Windows games on Apple Silicon.**

[![Apple Silicon](https://img.shields.io/badge/Apple_Silicon-M1_to_M4+-000000?style=flat-square&logo=apple&logoColor=white)](https://support.apple.com/en-us/116943)
[![macOS](https://img.shields.io/badge/macOS-26%2B_%7C_Metal_4-0071E3?style=flat-square&logo=apple&logoColor=white)](ARCHITECTURE.md)
[![Universal](https://img.shields.io/badge/Binary-arm64_%2B_x86__64-2EA043?style=flat-square)](integrations/highball/README.md)
[![License](https://img.shields.io/badge/License-Apache_2.0-blue?style=flat-square)](LICENSE)

[Quick Start](#-quick-start) · [Performance](#-performance--latency) · [Controls](#-in-game-controls) · [Compatibility](#-compatibility) · [How It Works](#-how-it-works) · [Developers](#-for-developers--wrapper-authors)

</div>

---

## ✨ What Is FG-Metal?

FG-Metal uses **Apple's native Metal 4 and MetalFX hardware** to insert smooth intermediate frames into Windows games running on macOS — designed for **Highball**, **CrossOver**, **Whisky**, **Sikarugir**, and **GPTK 4**.

- **2× Smoother Motion, Zero Downloads:** Turns 30–60 FPS gameplay into 60–120 FPS right on your Mac's GPU using Apple MetalFX (no external AI model files required).
- **Snappy Controls (Reflex-Equivalent):** Built-in render-queue draining keeps input lag low instead of letting frames pile up behind the GPU.
- **Clean HUDs & Zero Screen Capture:** Protects health bars, minimaps, and subtitles automatically directly on the GPU — never records your screen.
- **Universal Rosetta 2 Ready:** Ships as a single `arm64 + x86_64` library that works seamlessly with Wine, D3DMetal (Metal 3 & Metal 4), DXMT, and DXVK.

> [!NOTE]
> **Current Status:** All automated verification suites pass across native `arm64`, Rosetta 2 `x86_64`, Metal 3, Metal 4 (`MTL4CommandQueue`), sRGB swapchains, DXMT, Tier 1 chained upscaling, and Wine Reflex shared-memory tests (`16/16` universal, `9/9` portable core, `22/22` rollback suite). Broad multi-title live gameplay validation in Highball / GPTK 4 is currently in progress.

---

## 📊 Performance & Latency

Measured on **Apple M3** (macOS 27.3.1, Xcode 27.3, Release universal build):

### GPU Frame-Generation Cost at `1472×960` (ms, lower is better)

```mermaid
xychart-beta
    title "GPU Time per Generated Frame on Apple M3 (1472x960, lower is better)"
    x-axis ["R189 Prototype (Est+MFX)", "Metal 3 FFX Baseline", "FG-Metal Metal 4 + Fused"]
    y-axis "Milliseconds (ms)" 0 --> 22
    bar [20.39, 7.12, 5.79]
```

### Input-to-Present Latency Under 3-Frame GPU Backlog (ms, lower is better)

```mermaid
xychart-beta
    title "Simulated Input-to-Present Latency (p50, lower is better)"
    x-axis ["Uncapped GPU Backlog", "FG-Metal Low-Latency ON", "FG-Metal Low-Latency BOOST"]
    y-axis "Latency (ms)" 0 --> 80
    bar [75.0, 21.0, 21.0]
```

| Optimization | Measured Impact |
| --- | --- |
| **Metal 4 + `1/8`-res MV + Fused Postprocess** | **`5.79 ms` p50** (`6.69 ms` p95) at `1472×960` on M3 (**-18.8%** vs Metal 3 baseline) |
| **Low-Latency Queue Drain (`LowLatencyController`)** | **`75.0 ms → 21.0 ms`** p50 (**-72%** latency; `0.00 ms` render queue wait) |
| **4-Slot Private `MTLHeap` Texture Pool** | **`0`** per-frame GPU texture allocations after warmup |
| **Temporal Luma-Pyramid Cache** | **-50%** pyramid compute (`10/10` steady-state hits) |
| **ZSAD Illumination-Invariant Optical Flow** | **`0.00 px`** error under `+20` luma flash (vs `3.59 px` standard SAD) |
| **Universal Interposer (Metal 3 + Metal 4, `arm64` & `x86_64`)** | **`0`** fail-open frames across sRGB, resize, and layer-recreate stress tests |

---

## 🚀 Quick Start

### 1. What You Need
- An **Apple Silicon Mac** (M1 / M2 / M3 / M4+)
- **macOS 26 or newer** (macOS 27+ recommended for full Metal 4 / MetalFX features)
- **Xcode Command Line Tools**, **CMake 3.25+**, and **Ninja** (`brew install cmake ninja`)

### 2. Build the Universal Binary (`arm64` + `x86_64`)

```sh
git clone https://github.com/nimbold/FG-Metal.git
cd FG-Metal

cmake -S . -B build/universal -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64"
cmake --build build/universal
```

### 3. Launch a Windows Game (Highball, CrossOver, Whisky, Wine)

```sh
./integrations/highball/fgmetal-launch.sh --low-latency on --overlay -- \
  /path/to/wine64 "C:\Path\To\YourGame.exe"
```

> [!TIP]
> Wine helper processes (`wineserver`, `wineboot`, `services.exe`, `steamwebhelper`, etc.) are automatically skipped so only the game renders through FG-Metal.

---

## 🎮 In-Game Controls

Toggle features live while your game is running — no restart needed:

| Shortcut | Action |
| --- | --- |
| **`Shift + F10`** | Toggle Frame Generation **ON / OFF** |
| **`Shift + F11`** | Toggle corner GPU status & 2× cadence pill **ON / OFF** |

Or control any running game from Terminal or a launcher UI via `fgmetal-ctl`:

```sh
./build/universal/adapters/metal-inject/fgmetal-ctl STATUS             # Live FPS, GPU ms & latency JSON
./build/universal/adapters/metal-inject/fgmetal-ctl TOGGLE             # Toggle frame generation
./build/universal/adapters/metal-inject/fgmetal-ctl LOW_LATENCY boost  # off | on | boost
./build/universal/adapters/metal-inject/fgmetal-ctl OVERLAY on         # Corner GPU indicator pill
./build/universal/adapters/metal-inject/fgmetal-ctl ZSAD on            # Flash-resistant optical flow
```

<details>
<summary><b>⚙️ Per-Game Profiles & Environment Variables</b></summary>

Create `~/.config/fgmetal/profiles/<process_name>.json` (or `default.json`):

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

| Variable | Default | Purpose |
| --- | --- | --- |
| `FGMETAL_ENABLE` | `1` | Enable (`1`) or start paused (`0`, toggleable live via IPC/hotkey) |
| `FGMETAL_LOW_LATENCY` | `on` | `off`, `on` (queue depth ≤ 1), or `boost` (tightest wake timing) |
| `FGMETAL_METAL4` | `1` | Prefer native Metal 4 (`MTL4CommandQueue` + `MTL4FXFrameInterpolator`) |
| `FGMETAL_HUD_MODE` | `auto` | `auto` (fused single-pass HUD protection) or `off` |
| `FGMETAL_HUD_OVERLAY` | `0` | Show minimal GPU-only top-left status & 2× cadence pill |
| `FGMETAL_ZSAD` | `0` | Illumination-invariant zero-mean SAD optical flow (helps during flashes) |
| `FGMETAL_FPS_CAP` | `0` | Explicit source FPS cap (`0` = automatic ProMotion/VRR FG cap) |
| `FGMETAL_CONTENT_RECT` | *(empty)* | `x,y,w,h` crop to exclude ultrawide/letterbox bars natively on macOS 27+ |
| `FGMETAL_DISABLE` | `0` | Hard bypass kill-switch (skips all hooking immediately) |

</details>

---

## 🧩 Compatibility

| Wrapper / Renderer | Integration Path | Metal 4 | Low-Latency Queue Drain | Status |
| --- | --- | :---: | :---: | --- |
| **Highball / CrossOver / Whisky / Sikarugir** | `libfgmetal_inject.dylib` + [Highball Manifest](integrations/highball/highball-manifest.json) | ✅ | ✅ Automatic + Reflex SHM | Ready for live testing |
| **D3DMetal (GPTK 4 `D3DM_MTL4=1`)** | `MTL4CommandQueue::signalDrawable:` interposer | ✅ | ✅ Automatic + Reflex SHM | Verified (synthetic `arm64` + `x86_64`) |
| **D3DMetal (Metal 3 `D3DM_MTL4=0`)** | `MTLCommandBuffer` / `CAMetalDrawable` interposer | — | ✅ Automatic + Reflex SHM | Verified (synthetic `arm64` + `x86_64`) |
| **DXMT (D3D11 / D3D12 → Metal)** | Interposer **or** clean C-ABI [DXMT Adapter](adapters/dxmt/fgmetal_dxmt_adapter.h) | ✅ | ✅ Built-in | Verified (synthetic + sRGB) |
| **DXVK / MoltenVK** | Interposer + [Swapchain A/B Ledger](adapters/dxvk/swapchain_ab_ledger.hpp) | ✅ | ✅ Automatic + Reflex SHM | Verified (synthetic) |
| **Streamline / DLSS / FSR 2–3 Proxies** | Tier 1 [UpscalerBridge](adapters/d3dmetal/upscaler_bridge.hpp) (`MTL4FXTemporalScaler` → `Interpolator`) | ✅ | ✅ [Wine Reflex SHM](adapters/wine-reflex/README.md) | Verified (chained + burst) |

---

## 🧠 How It Works

```mermaid
flowchart LR
    Game["Windows Game<br/>(Highball / CrossOver / Whisky)"]
    LL["Low-Latency Engine<br/>(Queue Drain + VRR Cap)"]
    Hook["Universal Metal 3 & 4 Interposer<br/>(Zero CPU Wait · GPU Blit)"]
    Tier1["Tier 1: Game MVs + Depth<br/>MTL4FXTemporalScaler → Interpolator"]
    Tier2["Tier 2: FFX Optical Flow v5<br/>(1/8-res MV · ZSAD · Pyramid Cache)"]
    MFX["Apple MTL4FXFrameInterpolator<br/>+ Single-Pass Fused HUD Protect"]
    Out["ProMotion / VRR Display<br/>Smooth 2× Cadence (M → B)"]

    Game -->|"Pre-frame JIT sleep"| LL
    Game -->|"Swapchain Present"| Hook
    Hook -->|"Engine MVs available"| Tier1
    Hook -->|"Color frames only"| Tier2
    Tier2 --> MFX
    Tier1 --> Out
    MFX --> Out
```

- **Tier 2 (Works in Any Game):** Captures consecutive frames purely on the GPU, computes coarse `1/8`-res optical flow + scene-cut detection, interpolates with Apple `MTL4FXFrameInterpolator`, and protects static HUD/text in one fused tile-cached compute pass.
- **Tier 1 (Zero-Ghosting Engine Motion):** When a game or proxy (e.g. MIT `DuolaD/MetalStream`) provides game motion vectors, depth, and UI layers, FG-Metal skips optical flow and chains `MTL4FXTemporalScaler` → `MTL4FXFrameInterpolator` directly on one Metal 4 command buffer.

---

## 🛠️ For Developers & Wrapper Authors

| Deliverable | Path | Description |
| --- | --- | --- |
| **Universal Interposer & CLI** | [adapters/metal-inject/](adapters/metal-inject/) | `libfgmetal_inject.dylib` + `fgmetal-ctl` (`arm64 + x86_64`) |
| **Highball Bundle Spec** | [integrations/highball/](integrations/highball/) | `highball-manifest.json`, `fgmetal-launch.sh`, wrapper guide |
| **Tier 1 Upscaler Bridge** | [adapters/d3dmetal/upscaler_bridge.hpp](adapters/d3dmetal/upscaler_bridge.hpp) | Chained `MTL[4]FXTemporalScaler` → `MTL[4]FXFrameInterpolator` |
| **Wine Reflex C ABI Bridge** | [adapters/wine-reflex/](adapters/wine-reflex/) | `libfgmetal_reflex.dylib` POSIX SHM bridge for `fakenvapi` / `dxvk-nvapi` / `MetalStream` |
| **DXMT Clean C-ABI Adapter** | [adapters/dxmt/fgmetal_dxmt_adapter.h](adapters/dxmt/fgmetal_dxmt_adapter.h) | License-isolated Apache-2.0 dynamic adapter (`libfgmetal_dxmt_adapter.dylib`) |
| **C++23 & C SDK** | [include/framegen/](include/framegen/) | Renderer-independent core, `LowLatencyController`, `VrrFramePacer`, `Metal` adapter |

<details>
<summary><b>🧪 Build Modes, Standalone Preview & Test Suites</b></summary>

```sh
# Run the standalone MetalFX preview app (no game or weights required)
cmake -S . -B build/preview -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build/preview --target framegen-test-metal
build/preview/adapters/test-metal/framegen-test-metal.app/Contents/MacOS/framegen-test-metal

# Run full universal test suite (16 tests)
ctest --test-dir build/universal --output-on-failure

# Build & test portable non-Metal C++23 core only (9 tests)
cmake -S . -B build/core -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DFRAMEGEN_BUILD_METAL=OFF -DFRAMEGEN_BUILD_TEST_METAL=OFF -DFRAMEGEN_BUILD_METAL_INJECT=OFF
cmake --build build/core && ctest --test-dir build/core --output-on-failure

# Optional: opt-in Practical-RIFE v4.26 neural backend
FRAMEGEN_METAL_BACKEND=RIFE FRAMEGEN_MODEL_WEIGHTS=/path/to/rife-v4.26.fgweights ...
```

</details>

---

## 📄 License & Provenance

FG-Metal is licensed under the **[Apache-2.0 License](LICENSE)**. Third-party components (MIT AMD FidelityFX Optical Flow v5, optional MIT Practical-RIFE v4.26) and clean-room algorithmic references (`LatencyFleX`, `AntiLag2-SDK`, `MetalFG`, `MetalStream`, `fakenvapi`) are tracked individually in [PROVENANCE.md](PROVENANCE.md).

[Architecture](ARCHITECTURE.md) · [Roadmap](ROADMAP.md) · [Highball Guide](integrations/highball/README.md) · [HUD Preservation](docs/HUD_PRESERVATION.md) · [Temporal Quality](docs/TEMPORAL_QUALITY.md) · [Contributing](CONTRIBUTING.md) · [Provenance](PROVENANCE.md)
