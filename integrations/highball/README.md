# Highball & macOS Windows Wrapper Integration (`integrations/highball/`)

`FG-Metal` integrates with **Highball**, **CrossOver**, **Whisky**, **Sikarugir**, and standalone **Wine / GPTK 4** via a clean, license-isolated process/IPC boundary (`DYLD_INSERT_LIBRARIES` + UNIX socket + POSIX shared memory). No GPL-3 or LGPL code is linked into `FG-Metal`.

## 1. Build a Universal Binary (`arm64` + `x86_64` for Rosetta 2 Wine)

Wine / GPTK processes frequently run `x86_64` under Rosetta 2 alongside native `arm64` helpers. Always build a universal fat dylib so `DYLD_INSERT_LIBRARIES` loads cleanly in both architectures:

```sh
cmake -S . -B build/universal -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64"
cmake --build build/universal --target fgmetal_inject fgmetal-ctl fgmetal_reflex fgmetal_dxmt_adapter
lipo -archs build/universal/adapters/metal-inject/libfgmetal_inject.dylib
# Expected: x86_64 arm64
```

## 2. Launching Games with Highball / CrossOver / Whisky

### Using the Portable Launcher

```sh
chmod +x integrations/highball/fgmetal-launch.sh

# D3DMetal (Metal 4 / GPTK 4 default: D3DM_MTL4=1) or Metal 3 (D3DM_MTL4=0)
./integrations/highball/fgmetal-launch.sh \
  --low-latency on \
  --overlay \
  -- /path/to/wine64 "C:\Games\MyGame\game.exe"
```

### Integrating Directly into Highball (`highball-manifest.json`)

Highball (or any Swift/AppKit wrapper) can bundle `libfgmetal_inject.dylib` and `fgmetal-ctl` as a standalone Apache-2.0 engine plugin using [`highball-manifest.json`](highball-manifest.json):

1. Inject `DYLD_INSERT_LIBRARIES=<bundle>/libfgmetal_inject.dylib` into the game launch environment (`Process.environment`).
2. Set desired `FGMETAL_*` variables (`FGMETAL_ENABLE=1`, `FGMETAL_LOW_LATENCY=on`, `FGMETAL_METAL4=1`, `FGMETAL_HUD_MODE=auto`). Wine background helper processes (`wineserver`, `wineboot`, `services.exe`, `steamwebhelper`, etc.) are automatically skipped.
3. Toggle settings or stream live telemetry (GPU frame ms, FG GPU ms, render-queue wait ms, P50 sim-to-present latency) in real time over `/tmp/fgmetal-ctl.<pid>.sock` or via `fgmetal-ctl`:

```sh
# Query active games & live JSON telemetry
./build/universal/adapters/metal-inject/fgmetal-ctl STATUS

# Toggle FG, low-latency Boost, or HUD overlay while the game is running
./build/universal/adapters/metal-inject/fgmetal-ctl OFF
./build/universal/adapters/metal-inject/fgmetal-ctl ON
./build/universal/adapters/metal-inject/fgmetal-ctl LOW_LATENCY boost
./build/universal/adapters/metal-inject/fgmetal-ctl OVERLAY on
```

In-game hotkeys (when AppKit is present):
- **`Shift + F10`** — Toggle Frame Generation ON/OFF
- **`Shift + F11`** — Toggle minimal GPU status & 2× cadence pill ON/OFF

## 3. Per-Game Profiles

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

## 4. Renderer Compatibility Matrix

| Renderer Stack | Interception Mechanism | Low-Latency Queue Drain | Optional Tier 1 Engine MVs |
|---|---|---|---|
| **D3DMetal (GPTK 4 `D3DM_MTL4=1`)** | `MTL4CommandQueue::signalDrawable:` + `CAMetalDrawable` | Automatic + `adapters/wine-reflex` SHM | `adapters/d3dmetal/upscaler_bridge.hpp` (+ `DuolaD/MetalStream`) |
| **D3DMetal (Metal 3 `D3DM_MTL4=0`)** | `MTLCommandBuffer::presentDrawable:` / `commit` | Automatic + `adapters/wine-reflex` SHM | `adapters/d3dmetal/upscaler_bridge.hpp` |
| **DXMT (D3D11/D3D12 → Metal)** | `libfgmetal_inject.dylib` OR direct C-ABI `libfgmetal_dxmt_adapter.dylib` | Automatic + `LowLatencyController` | Supported via `UpscalerBridge` |
| **DXVK / MoltenVK** | `CAMetalDrawable::present` / `MTLCommandBuffer` | Automatic + `adapters/wine-reflex` SHM | Supported via `UpscalerBridge` |
