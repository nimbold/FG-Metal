# Architecture

## Goals and constraints

Framegen is a reusable, renderer-agnostic library whose live path consumes and produces GPU textures. It aims to improve image quality first, then temporal stability, latency, HUD/text handling, frame pacing, and eventually compatibility with renderer stacks. These are priorities, not claims that the current placeholder achieves them.

The core has no dependency on Highball, Wine, D3DMetal, DXMT, or DXVK. Integrations for those environments live in adapters and communicate through the public GPU-resource contract. No screen-capture architecture is permitted. The implementation is independently designed and must not use or reproduce private Lossless Scaling/LSFG interfaces or behavior.

## Layering

```text
Renderer / Windows Game Wrapper (Highball, CrossOver, Whisky, Sikarugir)
        │
        ├── integrations/highball/   ── declarative bundle manifest + portable launcher
        ├── adapters/metal-inject/   ── universal Metal 3 & Metal 4 dylib interposer + IPC (`fgmetal-ctl`)
        ├── adapters/d3dmetal/       ── Tier 1 UpscalerBridge (chained MTL[4]FXTemporalScaler -> FrameInterpolator)
        ├── adapters/wine-reflex/    ── POSIX shared-memory Reflex / LatencyFleX C ABI shim (`/fgmetal_rfx_<pid>`)
        ├── adapters/dxmt/           ── clean Apache-2.0 C-ABI adapter for DXMT (`libfgmetal_dxmt_adapter.dylib`)
        └── adapters/dxvk/           ── SwapchainAbLedger ownership & release-ledger state machine
                │ imports or wraps renderer-owned GPU textures (zero CPU readback)
                ▼
include/framegen  ── public, opaque GPU-resource API + LowLatencyController
        │
src/core          ── validation, submission contract, lifecycle
        ├── src/pacing      ── PresentationScheduler, VrrFramePacer, LowLatencyController (queue drain)
        ├── src/quality     ── temporal quality & HUD protection policy
        ├── src/diagnostics ── metadata and hardware GPU timing diagnostics
        └── backend contract
                └── src/metal       ── Metal 4 / Metal 3 FFX Optical Flow (1/8-res MV + ZSAD) +
                                       MTL4FXFrameInterpolator + fused tile-cached postprocess +
                                       4-slot MTLHeap OutputTexturePool + optional RIFE backend
```

The core deals in opaque GPU resource references and explicit metadata such as dimensions, format, usage, frame timing, and synchronization state. Metal types and Apple framework imports belong in the Metal layer or a Metal-specific API header. This keeps the general contract independent of renderer and operating-system integration details while allowing the macOS path to process `MTLTexture` resources directly.

The backend boundary owns processing-specific GPU work. Core code validates requests, manages the public session/submission contract, and coordinates timing/diagnostics without assuming a particular interpolation algorithm. The Metal implementation may use Metal-specific APIs and shader code. Backend candidates under `backends/` are not selected merely by reserving a directory: RIFE, Core ML, and MetalFX require separate technical, quality, licensing, and redistribution evaluation before adoption.

## Resource flow and ownership

1. The producer renders or otherwise supplies two temporally ordered source textures and their timing/metadata.
2. A caller or adapter wraps/imports those existing GPU resources without routing pixels through CPU memory.
3. The API validates device/backend compatibility, texture descriptors, ordering, and synchronization preconditions. Before submission, the caller must ensure producer writes to both inputs are complete or provide GPU dependencies for every outstanding write; omitting a dependency asserts the inputs are ready for backend reads.
4. The selected backend schedules GPU work and returns a handle to the generated output texture plus the completion/presentation synchronization information required by the caller.
5. The consumer waits or schedules presentation using that synchronization contract; it retains resource ownership according to documented handle lifetime rules.

The API must make texture lifetime, queue/command-buffer coordination, resource ownership, and completion explicit. It must not hide an implicit GPU-to-CPU image transfer. CPU-side descriptors and timing values are metadata, not image data. The host completion poll is nonblocking; a backend-reported completion is terminal only after success or failure is known, never merely because an output event might have signaled before command-buffer completion. CPU readback may be used by an isolated offline test/analyzer if specifically needed, but it is never part of the live frame-generation path and must not be used to conceal transfer costs in measurements.

The bootstrap implementation uses a simple GPU blend only to prove the resource contract. The Metal test host creates the Metal device and test input textures; the API yields a third texture for display. The host displays it through a Metal-backed view. The blend is not an interpolation-quality baseline and does not establish temporal quality or latency results.

## Public API shape

The host boundary is a provisional, versioned C ABI in `include/framegen/api.h`. It uses fixed-width values, opaque context/ticket handles, and renderer-owned GPU handles; C++ standard-library and Objective-C types stay behind the ABI. The ABI is explicitly a draft and is not permanently frozen. Top-level structures carry size/version fields; structures embedded by value are frozen for ABI v1 and need a new major or an extension mechanism to evolve. The C++ backend SPI remains internal-facing, and `framegen/metal_api.h` provides the Metal backend registration entry point.

Hosts query backend capabilities and supported pixel formats, then negotiate preferred/required capabilities and available optional inputs before submitting frames. Source/sample timestamps determine interpolation; the desired presentation timestamp and deadline are separate scheduling values in the same caller-defined clock domain. A pending ticket exposes its ID, output image, and producer completion point immediately, but the host waits to enqueue consumer work until it chooses to present that output. Ticket polling and context destruction do not block on GPU work. A presentation notification reports whether output was presented, bypassed, or dropped and supplies a consumer completion point when sampling is still in flight; Framegen retains resources through both producer and consumer completion.

The backend submission carries both source images, per-frame timing and color-transfer/range metadata, negotiated optional inputs, an interpolation fraction/sample time, a separate desired presentation time/deadline, HUD options, a history-reset flag, and GPU dependency points. The core validates matching backend/device and texture metadata, a shared clock domain, and increasing source/presentation times. For each input frame, its render-completion point orders writes to the color image and all attached optional images; a ready marker asserts that every image is ready for backend reads. A backend returns a distinct output texture and a completion point. `TextureResource::resource_identity()` lets adapters identify distinct wrappers of the same underlying resource.

## HUD preservation

HUD behavior is host-visible and defaults to no HUD knowledge. In explicit UI-plane mode, each source color is an opaque scene-only image and the matching `ui_texture` is a separate layer. Metal interpolates scene color first, then composites the selected endpoint UI using the declared alpha mode. The current placeholder supports matching RGBA8 SDR UI planes over sRGB or linear-sRGB scene color; each plane's declared transfer is decoded independently and composition is performed in linear light. UI dimensions and alpha mode must match across endpoints.

Automatic protection accepts already-composited frames. A GPU pass estimates a continuous confidence field using screen-position stability, local change disagreement, sharp edges, short-range high-frequency structure, and prior confidence at recurring fixed positions. The neighborhood-change signal is a scene-motion proxy, not optical flow. The detector keeps a per-pixel mask history with fast engagement, time-aware slower release, and a soft boundary. History is scoped to a `FrameGenerator` stream state, so separate generators sharing one Metal device do not exchange masks; copying a generator creates fresh history. History advances once per new chronological source pair; repeated requests for the same pair reuse the same prior-pair history, and out-of-order pairs cannot overwrite forward history. The host can select the previous, current, or nearest-presentation endpoint as the protected source. Nearest-presentation ties select the current endpoint. The mask is stateful and resets after a mode change, source-history reset, or resolution change. The opt-in temporal quality controller adds a GPU heuristic cut detector, but hosts must still explicitly reset after known cuts, seeks, device resets, and swapchain recreation. Debug views can expose the raw/stabilized masks, protected regions, interpolation confidence, or final output; debug views are disabled by default.

Automatic protection is a conservative heuristic for screen-space UI, not a general motion estimator. A protected sample from a composited frame contains any scene color beneath translucent UI, so automatic mode can freeze or ghost that background. Stationary scene text, thin geometry, fences, and foliage can be mistaken for HUD; fast-moving, scrolling, flashing, or fading UI can be delayed, stepped, or missed; camera jitter, exposure changes, reflections, and temporal antialiasing can reduce confidence. Current synthetic midpoint tests lower HUD pixel-error, residual, and flicker p95 under automatic-current, but all-image and several scene/text/UI ROIs regress. The mask stability check reports a 37.3% lower transition MAE; at confidence 0.5, HUD-ROI proxy recall is 0.3119 and stabilized coverage increases over the sequence. These are synthetic measurements and the authored HUD ROI is not a confidence ground truth. See [HUD preservation results](docs/HUD_PRESERVATION.md) for A/B/nearest values, proxy limits, and known failure cases. These tests establish behavior against the placeholder backend only.

The Metal `Device` owns the Metal 3 and Metal 4 command queues (`MTLCommandQueue`, `MTL4CommandQueue` with a 4-slot `MTL4CommandAllocator` ring and `MTLResidencySet`), a 4-slot private `MTLHeap` `OutputTexturePool` (zero steady-state per-frame texture allocations), and the active backend (`FFX_METALFX` by default on supported Apple Silicon Macs, with `RIFE` opt-in via `FRAMEGEN_METAL_BACKEND=RIFE`). On the `FFX_METALFX` path:

- **Tier 1 (Engine Motion Vectors & Chained Upscaling):** When a host or upscaler proxy (`adapters/d3dmetal/upscaler_bridge.hpp`) supplies engine motion vectors, depth, jitter, camera matrices, and/or separate UI planes, `FG-Metal` bypasses optical flow and routes directly into `MTL4FXFrameInterpolator` (and chains `MTL4FXTemporalScaler` → `MTL4FXFrameInterpolator` in a single Metal 4 command buffer when `render_width < output_width`).
- **Tier 2 (Universal Optical Flow + Fused Postprocess):** When only swapchain color frames are available, `FfxOpticalFlowPipeline` executes MIT FidelityFX Optical Flow v5 (with temporal luma-pyramid caching and optional illumination-invariant ZSAD matching) + GPU Scene Change Detection (SCD), passes native `1/8`-resolution coarse motion vectors and depth directly into `MTL4FXFrameInterpolator` (`motionVectorScale = +(inputDim / outputDim)`), and finishes in a single tile-cached `half4` compute pass (`fg_fused_postprocess`) combining separable HUD stability, automatic temporal HUD protection, SCD fallback, and coarse-MV midpoint recovery.

Its `wrap_texture` method accepts renderer-supplied color-space and alpha metadata (including `BGRA8`/`RGBA8`/`RGB10A2`/`RGBA16F` color and `RG16F`/`RG32F`/`R32F`/`D32F` motion/depth formats); wrapping does not synchronize producer writes. `EventPoint` wraps an `MTLSharedEvent` and value for producer dependencies; `event_point()` extracts the output event/value so a consumer queue can wait before sampling the generated texture. The core forwards generic GPU sync points and never blocks on them.

## Synchronization, pacing, and low-latency queue drain

Frame generation is on the critical rendering/presentation path, so submissions must avoid unnecessary CPU waits and queue round trips. Integrations express producer completion and consumer dependencies with GPU-native `MTLSharedEvent` synchronization. Pacing and latency control live under `src/pacing/`:

- **`LowLatencyController` (`include/framegen/low_latency.hpp`):** Adaptive render-queue draining controller inspired by Apache-2.0 LatencyFleX and MIT Anti-Lag 2. Tracks per-frame CPU submission, hardware GPU start/end (`GPUStartTime`/`GPUEndTime`), MetalFX FG GPU time, and display presentation timestamps to sleep just-in-time before frame start—keeping CPU→GPU render queue depth `<= 1` and automatically computing FG-aware VRR/ProMotion source caps so `source_fps * multiplier` stays inside the display refresh budget without vsync queue buildup. Supports cooperative game markers via `/fgmetal_rfx_<pid>` POSIX shared memory (`adapters/wine-reflex/`).
- **`PresentationScheduler` (`include/framegen/pacing.hpp`):** Thread-safe policy state machine supporting `LatencyPolicy::ultra_low_latency`, `balanced`, and `quality`. Allows at most one active or ready generated output, enforces presentation deadlines, and falls back to real source frames on deadline misses.
- **`VrrFramePacer` (`include/framegen/vrr_pacer.hpp`):** Display-adaptive pacing helper for ProMotion / VRR macOS displays.

## Adapter boundaries

- `adapters/metal-inject/` builds `libfgmetal_inject.dylib` (universal `arm64` + `x86_64`) and `fgmetal-ctl`. Hooks `CAMetalLayer`, `CAMetalDrawable`, Metal 3 `MTLCommandBuffer`, and Metal 4 `MTL4CommandQueue::signalDrawable:` with zero CPU `dispatch_semaphore_wait` on frame generation or presentation, local `@autoreleasepool` drawable hygiene, fail-open safety, live UNIX-socket IPC, optional GPU-only status pill, and `Shift+F10`/`Shift+F11` hotkeys.
- `adapters/d3dmetal/` implements `UpscalerBridge` (`libframegen_d3dmetal_upscaler`) for Tier 1 chained `MTL[4]FXTemporalScaler` → `MTL[4]FXFrameInterpolator`, Tier 1 native-res game motion, and automatic Tier 2 optical-flow fallback.
- `adapters/wine-reflex/` implements `libfgmetal_reflex.dylib`, a clean C11 POSIX shared-memory Reflex / LatencyFleX bridge for MIT Wine shims (`fakenvapi`, `dxvk-nvapi`, `MetalStream`).
- `adapters/dxmt/` implements `libfgmetal_dxmt_adapter.dylib`, a clean Apache-2.0 C-ABI adapter boundary for DXMT (avoiding LGPL source coupling and `CAMetalDisplayLink` stalls).
- `adapters/dxvk/` provides `SwapchainAbLedger` for bounded A/B ownership and release-ledger tracking.
- `adapters/test-metal/` is a standalone macOS validation preview host.
- `integrations/highball/` provides a declarative `highball-manifest.json` and portable `fgmetal-launch.sh` wrapper (zero GPL coupling).
- No adapter may introduce screen capture as the live input path.

## Initial repository map

```text
framegen/
  CMakeLists.txt
  include/framegen/
  src/
    core/
    metal/
    pacing/
    quality/
    diagnostics/
  backends/
    rife/       # exploratory placeholder; no implementation commitment
    coreml/     # exploratory placeholder; no implementation commitment
    metalfx/    # exploratory placeholder; no implementation commitment
  adapters/
    test-metal/
    d3dmetal/   # future only
    dxmt/       # future only
    dxvk/       # future only
  tools/
    benchmark/
    analyzer/
  tests/
  models/provenance/
  docs/
```

Documentation and repository metadata live at the project root. Reserved directories do not imply that their implementation or dependencies have been approved.

## Quality and measurement boundaries

Quality evaluation must distinguish generated-image quality, temporal stability, HUD/text preservation, added latency, and frame pacing. Benchmarks should identify the device, SDK/toolchain, input format, resolution, synchronization mode, and whether timing includes presentation. Metrics and visual samples must identify algorithm/backend versions and asset provenance. The placeholder blend cannot be used to support claims about a future neural or system-provided backend.

## Dependency and provenance boundary

Project-authored code is Apache-2.0 unless a documented exception is approved. Third-party code, model implementations, weights, datasets, and runtime dependencies are tracked independently with license and redistribution-rights status in `PROVENANCE.md`. Do not add model assets or third-party code without recording the source and terms. No proprietary LSFG material may be used as code, model, interface, test oracle, or implementation specification.
