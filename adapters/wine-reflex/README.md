# Wine / NVAPI Reflex & LatencyFleX Bridge (`adapters/wine-reflex/`)

`libfgmetal_reflex` provides a clean Apache-2.0 C11 shared-memory bridge (`/fgmetal_rfx_<pid>`) that connects Windows NVIDIA Reflex / AMD Anti-Lag 2 / Streamline low-latency calls directly to `libfgmetal_inject.dylib`'s `LowLatencyController` on Apple Silicon.

## Why This Matters

Without game-side Reflex markers, `libfgmetal_inject.dylib` drains the GPU queue automatically at `nextDrawable` time (already eliminating multi-frame render-queue backlog). When a Windows game supports **NVIDIA Reflex** (`NvAPI_D3D_SetSleepMode`, `NvAPI_D3D_Sleep`, `NvAPI_D3D_SetLatencyMarker`, `NvAPI_D3D_GetLatency`) or **Streamline `sl.reflex`**, forwarding those markers through `libfgmetal_reflex` shifts the just-in-time sleep **before input sampling (`SIMULATION_START`)**, yielding full Reflex + DLSS-FG-equivalent input latency reduction.

## Open-Source Integration Paths (All MIT / Apache-2.0)

| Project | License | How to Wire |
|---|---|---|
| [`optiscaler/fakenvapi`](https://github.com/optiscaler/fakenvapi) | MIT | Forward `NvAPI_D3D_SetSleepMode` / `Sleep` / `SetLatencyMarker` / `GetLatency` to `fgmetal_reflex_*` via a Wine unixlib call. |
| [`jp7677/dxvk-nvapi`](https://github.com/jp7677/dxvk-nvapi) | MIT | Map LatencyFleX backend calls to `fgmetal_reflex_sleep()` and `fgmetal_reflex_set_marker()`. |
| [`DuolaD/MetalStream`](https://github.com/DuolaD/MetalStream) | MIT | Route `sl.reflex` markers directly to `fgmetal_reflex_set_marker()` and `sl.dlss` / `sl.dlss_g` game motion vectors + depth to [`adapters/d3dmetal/upscaler_bridge.hpp`](../d3dmetal/upscaler_bridge.hpp). |

## API Mapping

| NVIDIA Reflex / Streamline Call | `fgmetal_reflex.h` Equivalent |
|---|---|
| `NvAPI_D3D_SetSleepMode` | `fgmetal_reflex_set_sleep_mode(ctx, &params)` |
| `NvAPI_D3D_Sleep` | `fgmetal_reflex_sleep(ctx)` |
| `NvAPI_D3D_SetLatencyMarker` | `fgmetal_reflex_set_marker(ctx, frame_id, kind, ts_ns)` |
| `NvAPI_D3D_GetLatency` | `fgmetal_reflex_get_latency(ctx, &report)` |
