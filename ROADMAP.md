# Roadmap

This roadmap is ordered by prerequisites. Dates and performance targets are intentionally omitted until there is a measured baseline. Completion of a phase does not authorize starting a later phase automatically.

## Current status — 2026-12-08

Framegen remains an experimental C++23/Metal library with a draft C ABI and **no supported adapter for an unmodified general game**. The Metal preview host, synthetic RIFE evaluation tools, and the new `FFX_METALFX` Metal backend work, and remain strictly separate from the supervised internal-alpha MetalFX runtime (`R189`).

- **`FFX_METALFX` Backend, VRR Pacer & Adapter Foundations (2026-12-08):** Added and verified `FfxOpticalFlowPipeline` (`src/metal/ffx_optical_flow.*`: MIT AMD FidelityFX Optical Flow v5 `8×8` + GPU SCD + clean-room Apache-2.0 separable `1×5`+`5×1` HUD stability + `MTLFXFrameInterpolator`; `7.06–7.12 ms` idle M3 p50 at `1472×960`; `x86_64` Rosetta & `arm64` native; zero external weights; `PROVENANCE.md` approved), selectable via `FRAMEGEN_METAL_BACKEND=FFX_METALFX` (with `RIFE` default). Added pure C++23 `VrrFramePacer` (`src/pacing/vrr_pacer.cpp`) + macOS `MetalDisplayPacer`, `adapters/d3dmetal/upscaler_bridge.hpp` (`encode_interpolate_with_game_motion`), `adapters/dxvk/swapchain_ab_ledger.hpp` (`SwapchainAbLedger`), and drop-in `FfxMetalFXLiveProvider` (`x86_64` + `arm64` smoke verified). `ALPHA_EXTERNAL_TEST_GATE = HOLD_FOR_FREEZE_ROOT_CAUSE` and `11E_READY = NO` remain unchanged pending live operator sessions.

- **Supervised internal-alpha runtime (`R189`, Apple M3, recommended `1440` in-game resolution / `1472.0×956.0` swapchain):** `R189` is the promoted supervised internal-alpha engineering prototype (with `R185` previous validated and `R172` immutable rollback), verified across a `20.4`-minute `720p` soak (`R202–R203`, `32,871` `SOURCE` presents, `~26.9` avg `SOURCE`/s, `0.272%` misses, `0.61%` total `droppedInternal`) and a **`10.0`-minute `1440` live combat validation (`R215`, `PID 19826`, `ROUTE_A_1440_CLEAN_AND_IMPROVED`)**: `14,914/14,914/0` `SOURCE`, `24.86` avg `SOURCE` FPS (`~2 FPS` trade-off vs. `720p`), `0` order violations, `0` `nextDrawableNil`, `38/14,853` (`0.256%`, `A=24, B=14`) `deadlineMisses`, `83/14,853` (`0.559%`) total `droppedInternal`, trailing-384 `estimatorGpuExec` `12.032 ms` p50 and separate `metalFXStartToEnd` `8.360 ms` p50, `PASS_ALIGNED` `R165`/`R170`/`R185` ROIs (`0/0/0` errors), and unanimous **`PREFER_FG_ON` across all 4 categories** (`CLEARLY_IMPROVED` ghosting vs. `720p`). `R214` promoted `r213_freeze_witness.py` (`8.104 s` vs. `30.0 s` timeout, `22.56 MB`, `96` unique threads) and established the healthy-vs-stalled thread baseline (`pid 87771` vs. `pid 24232` `w[18..21]` spin). **External alpha remains gated** (`ALPHA_EXTERNAL_TEST_GATE = HOLD_FOR_FREEZE_ROOT_CAUSE`; live freeze witness stacks provide *diagnostic evidence only*, and clearing the gate requires either (a) an identified root-cause fix plus sufficient validation or (b) a demonstrated bounded mitigation/recovery strategy with explicit, independently reviewed reliability-risk acceptance).
- **Base Apple M3 interpolation R&D (`R193–R212`):** Evaluated configurations across `R193–R212` failed combined quality, slow-pan, HUD, performance, or integration gates under tested conditions; further base-M3 interpolation R&D is **deferred for Alpha-1** on `R189` (not declared universally impossible). `R208` downscaled `<= 1280×720` native `arm64` `VTFrameProcessor` (`1104×720` / `1280×720`) is `REJECTED`, and `R212` closed full-resolution `1472×960` native `arm64` `VTFrameProcessor` (`ROUTE_B_FULLRES_VT_QUALITY_REJECTED`). See `DECISIONS.md` D-019–D-022.
- DXMT Step 10B.6.1: **STOP** the current CAMetalDisplayLink architecture; matched windowed and fullscreen runs failed presentation health. RIFE is not cleared. See the report (`experiments/dxmt_framegen/evidence/step10b6_1/report.md`).
- DXVK-MacOS Step 11C.1R2: **FULL PASS** for its WSI cadence/lifecycle gates. Step 11D.1 accepted the GPU-only single-source Vulkan→Metal→Vulkan transport. Step 11E is **NOT READY**: integrated AppFrame/backbuffer identity, cross-frame A/B ownership, two-source reset rejection, and release-ledger closure remain unproven; the rebuildable R5 integration source is absent from this checkout. See the [Step 11 closeout](docs/reports/step11-closeout/reconciliation.md).
- Native MoltenVK Step 11D.3-A: **CASE A2 — DIVERGENT / HEALTHY NATIVE BASELINE**. Thin x86_64 MoltenVK under Rosetta achieves 59.99–60.01 FPS with >99.79% of nextDrawable calls locked in 14–18 ms and 0 waits >= 50 ms. The presentation starvation of STEP 11D.2 does not reproduce in native control. See the Step 11D.3-A3 report (`experiments/dxvk_macos_step11d3a/STEP-11D3-A3-REPORT.md`).
- Bare Wine Vulkan Step 11D.3-B: **CASE B1**; BR9R scientific status remains **N3 — INCONCLUSIVE**, while the engineering investigation is **CLOSED / DEFERRED BY DIMINISHING RETURNS**. H6-A/H6-B and fresh lifecycle authorization passed; replay 1 stopped before launch at storage admission, preserving R5/T8 and replay-2 ineligibility. Further Finder/Native work and Step 11D.3-C are deferred. See the BR9R2 report (`experiments/dxvk_macos_step11d3b/STEP-11D3-BR9R2-REPORT.md`).

## Roadmap checklist

- [x] Implement the renderer-independent GPU texture contract, Metal placeholder backend, preview host, and core tests.
- [x] Add synthetic image/temporal metrics and a bounded presentation scheduler with simulation coverage.
- [x] Run cooperative GPTK/D3DMetal and public DXGI feasibility experiments; document the partial and blocked routes.
- [x] Run the current DXMT and DXVK-MacOS feasibility investigations to their evidence-backed stop points; BR9R engineering work is closed while its scientific classification remains inconclusive.
- [x] Promote supervised internal-alpha `R189`, standardize reversible `r190_bottle_env.py` staging (`R201–R203`), defer base-M3 interpolation R&D for Alpha-1 (`R193–R212`, closing `VTFrameProcessor` on base M3 in `R212`), qualify & promote `r213_freeze_witness.py` with healthy-vs-stalled thread baseline (`R214`), and validate `1440` in-game resolution in live combat (`R215`, unanimous `PREFER_FG_ON` across all 4 categories); external alpha remains held on `HOLD_FOR_FREEZE_ROOT_CAUSE` (`DECISIONS.md` D-019–D-023).
- [ ] Complete essential Step 11 A/B source identity, cross-frame ownership, reset, and bounded-release proof; run Step 11E before selecting an integration strategy.
- [ ] Validate the public API, resource lifetime, and synchronization contract with an independent adapter consumer.
- [ ] Expand quality evaluation with documented, redistribution-cleared material and supported-hardware measurements.
- [ ] Select an inference backend after quality, latency, licensing, and redistribution review.
- [ ] Pass lifecycle, failure, sustained-soak, and clean-machine packaging checks before declaring any adapter supported.

The [Step 11 closeout record](docs/reports/step11-closeout/reconciliation.md) is authoritative for current Step 11 status. BR9R remains scientifically inconclusive and engineering-deferred; Step 11D.3-C is deferred, not an 11E prerequisite. RIFE implementation remains gated. The detailed phases below describe later project prerequisites and boundaries.

## Phase 0 — Bootstrap and boundaries

- Establish the repository, Apache-2.0 project-code licensing, contribution rules, and separate provenance records.
- Define an opaque GPU-resource submission/output contract.
- Build a minimal macOS Metal host that submits two textures, executes a GPU-only placeholder blend, and displays the returned output texture.
- Verify a clean checkout build, tests, host launch, and absence of CPU image readback in the live path.
- Record toolchain versions and any unavailable verification in the task report.

## Phase 1 — Contract and runtime foundations

- Finalize texture formats, device identity, ownership/lifetime, synchronization, command-buffer/queue ownership, and error semantics.
- Add deterministic API/descriptor validation and lifecycle tests.
- Establish GPU timing and diagnostics that measure submission and completion without adding hidden readbacks or avoidable waits.
- Define a reproducible visual and temporal quality evaluation corpus with independently documented sources and rights.

## Phase 2 — Quality research and backend evaluation

- Compare suitable interpolation approaches against the project's quality, temporal stability, latency, and HUD/text priorities.
- Evaluate RIFE-family implementations, Core ML deployment, and MetalFX only as candidates; document feasibility, quality, licensing, runtime, and redistribution findings before selecting any.
- Do not begin neural implementation or acquire/model weights until there is an explicit backend decision and provenance review.
- Measure on supported Apple hardware and report limitations across motion types, UI/text overlays, and frame pacing.

## Phase 3 — Renderer adapters

- Design an adapter contract and isolated validation fixtures.
- Evaluate D3DMetal/GPTK 4+, DXMT, and DXVK-MacOS integration feasibility one at a time through documented/public interfaces.
- Keep renderer-specific texture import, format translation, and synchronization in adapters. Preserve the core's independence.
- Do not reverse engineer D3DMetal or use screen capture.

## Phase 4 — Stabilization and later consumer integration

- Harden API/versioning, failure recovery, pacing, observability, and supported-device documentation.
- Validate clean-machine packaging and runtime dependency distribution rights.
- Consider Highball integration only through the clean public API, as a separate consumer of the library.

## Out of scope for Phase 0

- Neural-network implementation or weights.
- Selecting RIFE, Core ML, or MetalFX as a dependency.
- D3DMetal, DXMT, or DXVK integration.
- Highball integration.
- Screen capture, desktop duplication, or CPU image-buffer processing.
- Claims of production-quality frame interpolation.
