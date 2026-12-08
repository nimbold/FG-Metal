# Tasks

Task states: **Done** means the repository contains the work and it has passed the stated check; **In progress** means implementation is underway; **Open** means it remains future work. Verification claims belong with their evidence, not merely with a task marked done.

## Supervised internal alpha & base-M3 R&D status (R189–R215 & 2026-12-08)

- [x] **Done (2026-12-08 `FFX_METALFX` Backend, VRR Pacer & Adapter Foundations)** — Added MIT AMD FidelityFX Optical Flow v5 + GPU SCD + clean-room Apache-2.0 separable HUD stability (`src/metal/ffx_optical_flow.*`, `PROVENANCE.md` approved), wired into `MetalBackend` (`FRAMEGEN_METAL_BACKEND=FFX_METALFX`, zero external weights, `x86_64` + `arm64`, C ABI + C++ API verified), pure C++23 `VrrFramePacer` + `MetalDisplayPacer`, `adapters/d3dmetal/upscaler_bridge.hpp` (`encode_interpolate_with_game_motion`), `adapters/dxvk/swapchain_ab_ledger.hpp`, and `FfxMetalFXLiveProvider` (`x86_64` + `arm64` smoke verified). Verified across Debug (`10/10` CTest), Release `-O3` + tools (`10/10` CTest + `synthetic-motion` `bench.py`), Core-only non-Metal (`8/8` CTest), and Python (`45/45`). External alpha (`HOLD_FOR_FREEZE_ROOT_CAUSE`) and Step 11E (`11E_READY = NO`) remain gated on live operator sessions.

- [ ] **Blocked (`ALPHA_EXTERNAL_TEST_GATE = HOLD_FOR_FREEZE_ROOT_CAUSE`)** — External-alpha promotion remains held. Capturing opportunistic live natural-stall witness stacks via `r213_freeze_witness.py` (promoted in `R214`; `r195_freeze_witness_candidate.py` retained as fallback) provides *diagnostic evidence only*; clearing the gate requires either (a) an identified root-cause fix plus sufficient validation, or (b) a demonstrated bounded mitigation/recovery strategy with explicit, independently reviewed reliability-risk acceptance (see `DECISIONS.md` D-019, D-022, D-023).
- [x] **Done (`R214` witness promotion & healthy-vs-stalled thread baseline)** — Live healthy-Wine qualification of `r213_freeze_witness.py` (`5b034a5d...`) passed (`PID 99350`, `sample_elapsed_s = 8.104 s` vs. `30.0 s` timeout, `22.56 MB`, `96` unique symbolicated threads across Wine/Rosetta, `D3DMetal`, `IOGPU`, and `libfgmetal_r189`), replacing `r195_freeze_witness_candidate.py` (`2f555d3b...`, retained as fallback). Phase A established the healthy-vs-stalled baseline: R211 healthy (`pid 87771`: `98` threads, `1,280 ms / 500 ms` across `34` active threads, single hot main loop `460 ms`, `GXRenderThread` `30 ms`, `GXWorker:1..7` `50–60 ms`, sleeping `QueueWorker` `0–10 ms`) vs. R190 Run A stalled (`pid 24232`: `91` threads, `3,010 ms / 500 ms`, all `8` `GX*` threads `0.0 ms`, `4` anomalous threads `w[18..21]` spinning at `490–500 ms` / `94.9–96.4%` alongside `w[1]` `320 ms`). `D3DM_MAX_FPS` / Highball `fpsCap` (`SUPPORTED_REVERSIBLE` in `R213`) remains deferred (`UNCLEAR_NEEDS_STALL_STACKS`) pending natural-stall stacks identifying `w[18..21]`.
- [x] **Done (`R215` `1440` live `R189` combat validation — `ROUTE_A_1440_CLEAN_AND_IMPROVED`)** — Supervised `10.0 min` live session (`PID 19826`) at `1440` in-game resolution (`1440×956` / `1440` horizontal; `1472.0×956.0` Metal swapchain; `1470×956` `R169` band match) shifted operator preference from R211 (`720p`: `PREFER_FG_OFF` combat / `MIXED_SITUATIONAL`) to **`PREFER_FG_ON` across all 4 categories** (Environment/Panning, Character Movement/Dodging, Combat/Weapon Swings, Overall Everyday Play), with ghosting **`CLEARLY_IMPROVED`** (upscaling `1280×720` into `1470×956` softens thin weapons/dark armor before `R189`'s `16×16` block matcher; weapon buff + hip lamp further lifted dark foreground luma cues). `R165` bars, `R170` 64-row letterbox, and `R185` Souls (`FGMETAL_R184_SOULS_PROTECT=1`) passed `PASS_ALIGNED` with `0/0/0` errors; `14,914/14,914/0` `SOURCE` (`24.86` avg `SOURCE` FPS vs. `~26.9` at `720p`), `0` `orderViolations`, `0` `nextDrawableNil`, `38/14,853` (`0.256%`, `A=24, B=14`) `deadlineMisses`, `83/14,853` (`0.559%`) total `droppedInternal`, trailing-384 `estimatorGpuExec` `12.032 ms` p50 (`p99=13.812`, `max=13.946 ms`), separate `metalFXStartToEnd` `8.360 ms` p50 (`p99=9.624`, `max=10.089 ms`), clean `R172 OFF`, and clean Highball restoration (`DECISIONS.md` D-023).
- [x] **Done (`R211` Alpha-1 operational & `720p` product check)** — Healthy-Wine `r195_freeze_witness_candidate.py` dry-run `PASS` (`12.283 s`, `22.5 MB`, `100` unique threads); `720p` combat preference recorded on `R189` (`PREFER_FG_ON` panning, `NEUTRAL` movement, `PREFER_FG_OFF` combat swings, `MIXED_SITUATIONAL` overall — superseded by `R215` `1440` validation).
- [x] **Done (`R212` `ROUTE_B_FULLRES_VT_QUALITY_REJECTED`)** — Isolated offline quality-decomposition gate closed full-resolution `1472×960` native `arm64` `VTFrameProcessor` on base M3 (`ONLY_420V_SUPPORTED`, zero conversion bug, `~98%` pure VT slow-pan luma error, `99.7%` pure VT `bg_only = 0.0620` breakdown, `torso_Y = 0.680 < 0.750 linear_blend`, `R114 compass 6.88%` overshoot despite `9.45–9.69 ms` contended ANE offload and cleaner `sword_upper_blade 0.920`; see `DECISIONS.md` D-021, D-022).
- [x] **Done (`R189` promoted)** — Promoted `R189` (`r110CoarseMatch` sample-outer loop inversion, `1470×956` Apple M3) as the preferred supervised internal-alpha candidate (`estimatorGpuExec` median `8.75–9.07 ms` cold / `12.173 ms` [`12.17 ms`, trailing 384-pair sample] late-session GPU-time degradation across a 20.4-min session, consistent with thermal or workload/scene effects and not directly proven thermal without GPU clock/temperature telemetry; separate `metalFXStartToEnd` `6.22–6.30 ms` cold / `8.536 ms` [`8.54 ms`, trailing 384-pair sample] late-session; `~26.9` avg `SOURCE` presentations/sec across `~20.4 min` [`32,871` presents, not locked 60 Hz output]; `droppedSource = 0` [`32,871/32,871`], `0` order violations, `0` GPU/protection errors, `89/32,718` [`0.272%`] deadline misses, `201/32,718` [`0.61%`] total `droppedInternal` [`89` misses + `111` `maxDepth=8` queue-capacity evictions + `1` `ON->OFF` flush discard]; audited `OFF`/FG-ON hooks; protected `R165` bars, `R170` letterbox, and opt-in `R185` Souls ROI). `R185` remains the previous validated candidate and `R172` the immutable rollback candidate.
- [x] **Done (`R201–R203` operational groundwork)** — Standardized journaled `r190_bottle_env.py` (`prepare → play → finish`) workflow, completed reversible R201 resting-bottle cleanup (21 obsolete R100–R136 overrides removed), verified a 20.4-minute live `R189` round-trip (`32,871` `SOURCE` presents, `~26.9` avg `SOURCE` presentations/sec, `droppedSource = 0`), and forensically verified `nextDrawableNil = 0` and exact `droppedInternal = 201/32,718` (`0.61%`) partitioning (`89/32,718` [`0.272%`] deadline misses + `111` `maxDepth=8` evictions + `1` `ON->OFF` flush discard).
- [x] **Done (`R193–R208` base-M3 interpolation R&D deferred for Alpha-1 on `R189`)** — Completed empirical evaluation across single-scale block-matching tuning (`R193–R194`), Rosetta/native `VTFrameProcessor` & `Vision` (`R196–R197`), post-MetalFX 6-hypothesis MV repair (`R199`), full-res Metal FP16 RIFE (`R200`), `0.25×` flow-only RIFE (`R204–R205`), Path 1 relative-contrast HUD mask (`R206`), Path 2 3-level analytical pyramid flow (`R207`), and Path 3 `R208` (`<= 1280×720` downscaled native `arm64` `VTFrameProcessor` `REJECTED`; full-res `1472×960` native `arm64` single-conversion `VTFrameProcessor` `CONDITIONAL_UNRESOLVED`). Evaluated configurations failed combined quality/slow-pan/HUD/performance/integration gates under tested conditions; further base-M3 interpolation R&D is **deferred for Alpha-1** on `R189` (not declared universally impossible) pending an explicit reopen trigger (D-022).

## Bootstrap step

- [x] **Done** — Create the initial project layout and CMake/Ninja targets using C++23 and the newest available macOS SDK/toolchain.
- [x] **Done** — Implement a small opaque GPU-resource public API with two ordered inputs and a returned output texture.
- [x] **Done** — Implement the Metal placeholder blend with GPU-only texture processing and explicit synchronization/lifetime behavior.
- [x] **Done** — Implement the `test-metal` host: create a Metal device and two input textures, submit them through the API, and display the returned third texture.
- [x] **Done** — Add focused API/core tests that do not require image readback in the live path.
- [x] **Done** — Complete `CONTRIBUTING.md`, `PROVENANCE.md`, and `LICENSE`; prohibit proprietary LSFG implementation material and track third-party/model/data/runtime rights separately.
- [x] **Done** — Review every initial diff for renderer coupling, hidden CPU copies, boundary compliance, and licensing/provenance issues.
- [x] **Done** — Build from a clean checkout; run all tests and the Metal host; record exact toolchain versions and evidence.
- [x] **Done** — Confirm the core has no Highball, Wine, LSFG, or renderer-specific dependency, and inspect the submission path for CPU image transfers.

### Bootstrap verification record

- Clean verification used a temporary Git source snapshot and clone outside the project directory; the cloned worktree was clean before configuration.
- Default macOS configure/build succeeded, CTest passed (1/1), and the native Metal test host launched and displayed `FrameGen Metal blend preview`.
- A separate core-only configure/build and CTest run also passed (1/1) with Metal disabled.
- Toolchain: macOS 27.0.1 (build 26A434), arm64, Apple Command Line Tools at `/Library/Developer/CommandLineTools`, macOS SDK 27.0, AppleClang 21.0.0.21000334, CMake 4.4.3, Ninja 1.13.2.
- Full Xcode, `xcodebuild`, the standalone `metal` compiler, and GPTK were not used. Runtime shader compilation through Metal succeeded. No neural backend or renderer adapter was started.

## Benchmark step

- [x] **Done** — Define a versioned high-rate corpus format, lower-rate source selection, ground-truth targets, arbitrary analytic-provider timestamps, and independently overlapping HUD/text/scene/occlusion masks.
- [x] **Done** — Implement image, temporal, flicker, sparse-pixel, and edge metrics with per-region, per-target, and strict critical-ROI pixel regression gates; keep PSNR diagnostic only.
- [x] **Done** — Add a rights-safe synthetic sequence, offline Metal placeholder runner, machine-readable JSON, human-readable Markdown, and compatible-run comparison.
- [x] **Done** — Capture a placeholder-backend baseline and document that its output and offline throughput are not interpolation-quality or game-performance claims.
- [ ] **Open** — Expand corpus coverage for racing, scene-cut and loading transitions, and richer subtitle cases; add real footage only when redistribution rights are documented. Fast camera rotation and moving menus are now in the synthetic fixture.

### Benchmark verification record

- The Python analyzer and metric tests require only the standard library. The Metal runner is an optional macOS-only build target.
- The checked-in fixture is project-authored synthetic content. No copyrighted game capture, third-party metric code, model, or weights are included.
- Results measure a serial offline backend path and must not be represented as renderer-integrated FPS, presentation pacing, or observed dropped frames.

## Temporal quality step

- [x] **Done** — Add an opt-in, model-independent post-interpolation confidence controller with endpoint/source fallback policies, temporal history isolation, GPU scene-cut detection, debug views, and reset handling.
- [x] **Done** — Benchmark raw RIFE, automatic HUD, each temporal policy, and each HUD-plus-temporal combination on the fast-rotation synthetic fixture; inspect the generated contact sheet and document both gains and regressions.
- [x] **Done** — Record the limited measured improvements and keep the controller disabled by default because strict comparisons still report regressions.

### Temporal quality verification record

- See [temporal quality results](docs/TEMPORAL_QUALITY.md) and the linked raw JSON/Markdown run and comparison artifacts.
- Apple M3, Practical-RIFE v4.26 QUALITY, 128×72; five targets, three warmups and 100 measured iterations per target for each of eight configurations. All six strict policy comparisons report `REGRESSION`.
- Endpoint fallback reduced HUD-region flicker p95 23.3% and weapon-sight flicker p95 16.6% versus raw RIFE, but whole-frame flicker p95 rose 3.7% and minimum thin-edge recall fell 0.7055→0.6090. HUD-plus-temporal was worse than HUD alone for HUD flicker. These results justify keeping the feature experimental and off by default, not a general quality claim.
- GPU same-histogram cut, no-false-positive rotation, real-frame cut/reset fallback, duplicate-target stability, and stale-request isolation were probed. Final verification: CMake build succeeded; CTest passed 4/4, including Metal C API smoke on Apple M3; benchmark metric tests passed 43/43.

## Presentation pacing step

- [x] **Done** — Add a model-independent 2x presentation scheduler with configurable interpolation fraction, QUALITY/BALANCED latency policies, bounded work/ready state, real-source fallback, and deadline-miss cooldown/recovery.
- [x] **Done** — Keep source production, backend generation, and display scheduling on separate paths; expose bounded event traces and queue/latency diagnostics.
- [x] **Done** — Use `CAMetalDisplayLink` target timing and `MTLDrawable` presentation feedback in the standalone Metal host; keep QuartzCore types out of the reusable scheduler.
- [x] **Done** — Add a standalone simulation host for 30→60, 40→80, and 60→120 under stable/jittery timing, long source frames, a slow generation backend, display timing changes, and late render-submit callbacks.
- [x] **Done** — Verify artificially slow generation drops generated work, continues real-frame presentation, recovers after cooldown, and keeps queue depth bounded.

### Presentation pacing verification record

- `framegen-pacing-host` completed all 18 cadence/disturbance scenarios plus interpolation-fraction, output-retirement, and concurrent source/presentation checks.
- The deliberately slow backend recorded deadline misses and generated-frame drops in all three cadence pairs, continued presenting real frames, attempted recovery after cooldown, and never exceeded queue depth 1.
- The host is a deterministic scheduler simulation. It does not establish physical panel cadence, renderer integration, neural interpolation performance, or zero added latency.

## GPTK 4 / D3DMetal feasibility (Step 8)

- [x] **Done** — Audit public Metal, QuartzCore, GPTK, and Wine/D3D12 boundaries; check the local tool/package inventory; document the transparent-adapter decision without inspecting private D3DMetal material.
- [ ] **Blocked** — Demonstrate a transparent Metal-texture adapter for an unmodified GPTK 4 D3DMetal game and run the 30-minute lifecycle soak. Step 8D partially validates a separate public DXGI/D3D12 proxy on a controlled app, but does not expose D3DMetal's final Metal texture or establish complete third-party-game interception. The missing public Metal per-swapchain hook and soak remain unresolved.

### Step 8 evidence record

- See [GPTK 4 / D3DMetal synthetic-presentation feasibility](docs/feasibility/gptk4-d3dmetal-synthetic-presentation.md) and decision D-013 in `DECISIONS.md`.
- The original Step 8 inventory found a standalone GPTK 3.0 package and no verified GPTK 4 runtime. Step 8B’s `com.gamemac.www` runner was later identified as GameHub/Proton rather than Highball; its package attribution was incorrect. Step 8C verifies the actual Highball 0.10.1 engine and D3DMetal 4.0b2 runtime in-process.
- Step 8C demonstrated cooperative D3D12 backbuffer access and credible 30→60 display delivery using synthetic GPU patterns. It did not run a transparent game adapter, RIFE, or the 30-minute soak. Drawable starvation and long-term memory growth remain **UNVERIFIED**; 60-second timing, errors, and memory observations are recorded in the Step 8C report.
- GPTK 4 and the app-owned MetalFX integration are publicly documented. The materials reviewed did not identify a supported per-swapchain frame and presentation hook for Framegen's current Metal adapter contract. The separate cooperative D3D12 experiment is recorded below and does not change this Metal-path decision.

## Public DXGI/D3D12 feasibility (Step 8B)

- [x] **Done** — Build a cooperative Win32 test app and explicit in-process D3D12 adapter using documented DXGI/D3D12 interfaces; inspect Wine module-load traces and GPTK package metadata only.
- [x] **Done** — Experimentally retrieve D3D12 backbuffers, copy to adapter-owned D3D12 resources, issue GPU-only work with barriers/fences, submit interleaved synthetic G Present requests at paced 30→60 and 60→120 rates, and exercise one resize/fullscreen sequence.
- [x] **Done** — Validate the cooperative path with Highball’s actual GPTK 4/D3DMetal runtime and public display-side presentation evidence; do not proceed to a D3D12 RIFE backend on this result alone.

### Step 8B evidence record

- See [the corrected Step 8B report](docs/feasibility/dxgi-d3d12-gptk4-step8b.md), [Step 8C report](docs/feasibility/dxgi-d3d12-gptk4-step8c.md), [Step 8D report](docs/feasibility/dxgi-d3d12-gptk4-step8d.md), probe source and run instructions (`experiments/dxgi_public_probe/README.md`), and decisions D-014/D-015.
- In Wine Proton 10.0 (x86-64), the cooperative probe requested 30→60 with 150 source frames, 149 G frames, and 299 successful Present/Present1 calls; 60→120 requested 300 source frames, 299 G frames, and 599 successful calls. `GetLastPresentCount` matched those call counts. These are submission counts, not proof of display delivery.
- In the final build, QPC call-gap median/p95/max were 16.673/19.209/26.164 ms for the 60 Hz request and 8.334/15.190/25.583 ms for the 120 Hz request. Wine logged its D3D12 `GetFrameStatistics` implementation as a stub and returned `E_NOTIMPL`; the available display is 60 Hz.
- Step 8B itself used the GameHub/Proton Wine builtins, had `GetFrameStatistics=E_NOTIMPL`, and did not validate Highball. Step 8C supersedes its runtime recommendation: on Highball GPTK 4, 1,799 G frames were presented within 3,599 source/G presentations, with one-image/one-refresh DXGI counter increments and Apple HUD present-interval timing.
- The Step 8C short lifecycle sequence resized, switched fullscreen/windowed, and moved focus to a helper window and back; all checked operations returned `S_OK`. Multiple swapchains, OS-level alt-tab, variable source FPS, `ResizeBuffers1`, long-term memory behavior, and the 30-minute soak remain **UNVERIFIED**.

## Highball GPTK 4 cooperative validation (Step 8C)

- [x] **Done** — Reproduce Highball’s public engine configuration in a disposable prefix and verify GPTK 4.0 beta 2 / D3DMetal 4.0b2 loaded in-process.
- [x] **Done** — Demonstrate GPU-only D3D12 backbuffer operations and synthetic 30→60 G presentations with DXGI monitor counters plus Apple Metal HUD timing.
- [x] **Done** — Exercise a short resize/fullscreen/focus lifecycle and record the limits; 60→120 was correctly not run on the available 60-Hz-only display.
- See [the Step 8C report](docs/feasibility/dxgi-d3d12-gptk4-step8c.md) and preserved run evidence (`experiments/dxgi_public_probe/evidence/`).
- **Decision at Step 8C:** PASS for the cooperative DXGI/D3D12 path. Step 8D was subsequently run and returned PARTIAL PASS for the controlled direct-factory transparent path. Do not implement RIFE or a product adapter based on either result alone.

## Transparent DXGI attachment (Steps 8D–8D.1)

- [x] **Done** — Build an app-local `dxgi.dll` proxy and typed public COM wrappers. On the tested Highball/Wine engine, provider forwarding works through public Win32 loader APIs; this remains engine-specific.
- [x] **Done** — Wrap the tested factory/adapter/output/swapchain identity graph, exercise all three factory creation exports, discover the D3D12 queue/device, and copy backbuffers GPU-only.
- [x] **Done** — Run A–E pass-through/copy/synthetic progression cases, fourteen GPU-work failpoints, current-source resize/fullscreen/`ResizeBuffers1`/focus/recreation, two swapchains, and a three-trial-per-condition pass-through overhead comparison.
- [x] **Done** — Test a public DirectComposition bootstrap; Device3 and Device2 both return `E_NOTIMPL` on the selected Highball runtime. Test and reject the local Deep Rock candidate without launching it because its tree contains a RUNE/Steam-emulator layer.
- **Unresolved limits:** Successful unknown `QueryInterface` interfaces and the decode-swapchain route may escape raw; provider-load/export failure is not fail-open; no provenance-clean third-party app was tested. Same-chain G passes only when the app queries its index each frame and breaks four local-index/fence/allocator policies.
- **Decision:** PARTIAL PASS. Stop this Step 8D experiment on the current runtime; do not modify Highball or implement RIFE. A targeted follow-up is not justified without a newly supported public composition route or another engine that exposes one. Use the planned DXMT reference integration as the next renderer-integration investigation. See [Step 8D.1 result](docs/feasibility/dxgi-d3d12-gptk4-step8d1.md), [earlier Step 8D result](docs/feasibility/dxgi-d3d12-gptk4-step8d.md), prototype and run instructions (`experiments/dxgi_public_attachment/README.md`), and decision D-015.

## DXMT Framegen integration (Step 10)

- [x] **Audit** — Pin the current upstream DXMT revision/license, map D3D11/D3D12 presentation ownership, and record adapter, timing, synchronization, lifecycle, and format constraints.
- [x] **10A baseline** — Build Framegen and the exact pinned DXMT revision, run the controlled isolated Wine/Metal D3D11 app, verify the native texture seam, and retain the display-link probe.
- [x] **10B diagnostics** — Add a test-only Metal blend provider through the generic Framegen SPI, build it for arm64/x86_64, retain a corrected-source 61-second arm64 trace, and cross-build DXMT with D3D12 enabled. These runs do not integrate with DXMT; their ordering and timing limits are documented.
- [x] **10B.3 architecture and runtime gates** — Add one CAMetalLayer presentation owner, same-command-buffer mandatory SourceEscrow, quiescent handoffs, source-only mode, optional failure matrix, a fresh 60-second run, and resize/focus/fullscreen/recreation/teardown evidence. The run is a source-safe partial pass; cadence and 363 A/G/B feedback brackets remain incomplete.
- [x] **10B.3 15-minute soak** — 27,001 app Presents completed successfully; all 27,000 accepted Framegen sources had safe terminal outcomes; presentation ownership and teardown drains completed without assertions. Cadence and complete A/G/B feedback remain below the final PASS requirement.
- [x] **10B.4 cadence and feedback investigation** — Add callback/drawable identities and a one-terminal-per-callback ledger; run standalone, static Presenter, source-only, and synthetic controls; compare midpoint-threshold and advance-B source policies; rerun lifecycle and four fault injections. Final candidate I kept all 1,796 accepted sources safe, with 60.045 callbacks/s, 59.726 submissions/s, and 57.079 positive feedback/s. Advance-B reduced no-output ticks 26→19, but p95 stayed at 45.183 ms; 269 positive G timestamps followed B's display target, and 56 lacked a complete positive A/G/B feedback bracket. The conditional 15-minute soak was skipped.
- [x] **10B.5–10B.6.1 display validation** — Compare matched windowed/fullscreen runs, test public display-property probes, and calibrate the Xcode Display export schema. The fresh validation retained abnormal Display durations and did not establish physical scanout or a durable fullscreen lane. The schema erratum is recorded in the Step 10B.5 report (`experiments/dxmt_framegen/evidence/step10b5/report.md`); the current architecture stop is in the Step 10B.6.1 report (`experiments/dxmt_framegen/evidence/step10b6_1/report.md`).
- **Decision:** **10A PASS; 10B.3–10B.4 PARTIAL PASS; 10B.6.1 FAIL / STOP.** Stop work on the current DXMT CAMetalDisplayLink architecture and return to renderer-strategy selection. Do not implement RIFE. See D-016 and the linked reports. Highball was not modified.

## DXVK-MacOS feasibility (Step 11)

- [x] **11C.1R2 WSI cadence/lifecycle gates** — The later report closes D3D9 baseline, 15→30 and 30→60 cadence, resize, failure isolation, pending-work teardown, and soak gates as **FULL PASS**. This does not prove R5 Metal-slot ownership. See the Step 11C.1R2 report (`experiments/dxvk_macos_step11c1r2/REPORT.md`).
- [x] **11D.1 single-source transport baseline** — Accept the GPU-only Vulkan→Metal→Vulkan transform and READY/DONE/CONSUMED ordering for the captured single-source path. It does not prove a two-source history job, flip backing allocation rotation, or full release-ledger closure. See the Step 11D.1 report (`experiments/dxvk_macos_step11dR/evidence/STEP11D1_REPORT.md`).
- [x] **11D.2 diagnostics and architecture chain** — Retain LOW WSI throughput around 44.9–45.6/s, HIGH around 58.1–59.0/s, a 722.783 ms source-ready submit observation, and an approximately 326 ms nativeDrawable wait stack in an x86_64-translated process. See the 11D.2 evidence report (`experiments/dxvk_macos_step11dR/evidence/STEP11D2_REPORT.md`).
- [x] **11D.3-A1 infrastructure audit** — Correct the primary control to x86_64, audit ring publication and trace joins, pass 2-million-event normal/TSan stress runs, and refresh Gate 0. The latest fresh BuildLease attempt reached Xcode but failed while loading the project under Seatbelt before compilation. The A result is **CASE A3 — INCONCLUSIVE**.
- [x] **11D.3-A native baseline** — Resolve Xcode project loading with least-privilege Seatbelt confinement, complete provenance-bound BuildLease 12, promote thin x86_64 artifacts to CAS, verify Rosetta translation under NativeRunLease probe 06, optimize TraceValidator lookup from 4.3h to 6.9s, pass 30s graphics smoke 06, and execute 3x independent ~5-minute baselines. In steady state, MoltenVK achieves 59.99–60.01 FPS with >99.79% in 14–18 ms and 0 waits >= 50 ms. Result: **CASE A2 — DIVERGENT / HEALTHY NATIVE BASELINE**. See the Step 11D.3-A3 report (`experiments/dxvk_macos_step11d3a/STEP-11D3-A3-REPORT.md`).
- [x] **11D.3-BR9R2 H6 closeout** — H6-A/H6-B READY; fresh Gate 0 and lifecycle-bound Wine authorization passed. Replay 1 stopped at fresh storage admission before launch; no replay PRE or Finder action occurred. Preserve R5 — INVALID / INCOMPLETE, T8 — INSUFFICIENT TIMING EVIDENCE, replay 2 ineligible/not run, and scientific **BR9R-N3 — INCONCLUSIVE**. BR9R engineering investigation is **CLOSED / DEFERRED BY DIMINISHING RETURNS**. Do not weaken storage policy or remove evidence to retry. See the latest BR9R2 report (`experiments/dxvk_macos_step11d3b/STEP-11D3-BR9R2-REPORT.md`).
- [ ] **11E — essential two-source transport and performance** — **NOT READY.** Before the real A/B run, bind AppFrameId to actual `FLIP_SEQUENTIAL`/`BufferCount=2` backing allocation; implement and retain distinct consecutive A/B sources through Metal completion; reject stale pairs across reset/discontinuity; prove bounded resource ownership and zero outstanding leases after drain. The active checkout lacks buildable R5 integrated DXVK/provider source. No product resolution matrix or 11E performance thresholds are defined; report this ambiguity rather than promoting the historical 640×360 diagnostic to a product target. See the [Step 11 closeout](docs/reports/step11-closeout/reconciliation.md).
- **11D.3-C and BR9R Native/Finder differential:** **DEFERRED**, not an 11E prerequisite. Preserve BR9R scientific N3 and the R5/T8 history. Do not start H7/H8, more Finder replay, or automatic Native differential work.

## Follow-on work (not authorized by completion of bootstrap)

- [ ] **Open** — Resolve the API and synchronization decisions listed in `DECISIONS.md`.
- [ ] **Open** — Identify a broader set of redistribution-cleared visual sequences and record their provenance and rights.
- [ ] **Open** — Evaluate algorithm/backend candidates without treating exploratory folders as approved dependencies.
- [ ] **Open** — Evaluate renderer adapters independently, starting only when authorized; use documented/public interfaces.
- [ ] **Open** — Consider a Highball consumer adapter only after the public API and core are stable.
