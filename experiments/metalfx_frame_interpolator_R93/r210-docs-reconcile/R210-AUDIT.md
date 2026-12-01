# R210 Phase A — Read-Only Remote & Commit Audit

**Date:** 2026-11-21  
**Repo:** `FG-Metal` (`main` at `3b11aa0`, tracking `origin/main`)  
**Audited Range:** `6ed0c25..HEAD` (`bb9ee10`, `3b11aa0`)

## 1. Repository & Branch State

- **`git branch -vv`:** `main` at `3b11aa0` (`[origin/main] docs(alpha): codify R189 milestone, R193-R208 M3 closures, and harden .gitignore`).
- **Pre-existing dirty working-tree entries (`git status --short` before R210 edits):**
  - `M R175-MOTION-CAPTURE.md`
  - `M experiments/metalfx_frame_interpolator_R93/r127-alpha-runtime/R123DisplayPump.h`
  - `M experiments/metalfx_frame_interpolator_R93/r127-alpha-runtime/R123DisplayPump.m`
  - `M experiments/metalfx_frame_interpolator_R93/r127-alpha-runtime/R127SourceOwnership.h`
  - `M experiments/metalfx_frame_interpolator_R93/r127-alpha-runtime/observer-title-inprocess-r127.m`
  - `M experiments/metalfx_frame_interpolator_R93/r127-alpha-runtime/r123_pump_selftest.m`
  - `M experiments/metalfx_frame_interpolator_R93/r127-alpha-runtime/r130_observer_pre_capture_integration.m`
  - `M tests/CMakeLists.txt`
  - `?? tests/r135_failure_model.cpp`
- None of these pre-existing dirty files were touched in R210.

## 2. Commit Diff Summary (`6ed0c25..HEAD`)

1. **`bb9ee10`** (`2026-11-17`) — `docs(metal): document R175 player ROI capture POC`
   - `R175-MOTION-CAPTURE.md` (`+111` lines)
2. **`3b11aa0`** (`2026-11-21`) — `docs(alpha): codify R189 milestone, R193-R208 M3 closures, and harden .gitignore`
   - `.gitignore` (`+35/-...`)
   - `DECISIONS.md` (`+40`)
   - `README.md` (`317` lines changed)
   - `ROADMAP.md` (`7` lines changed)
   - `TASKS.md` (`+7`)

## 3. Sensitive Artifact, Binary, Secret, and Path Scan

- **Forbidden artifacts/binaries/secrets in `6ed0c25..HEAD`:**
  - `.fgweights`, `bottle*.json`, `stage/restore-receipt.json`, `witness-*.json`, `observer.*.log`, game PNGs, compiled Mach-O/`.dylib` binaries, or API/private keys: **NONE committed** (matches only appear as ignore patterns in `.gitignore` or prose references in `DECISIONS.md`, `R175-MOTION-CAPTURE.md`, and `README.md`).
- **`/Users/nima/` absolute paths in `6ed0c25..HEAD`:**
  - `DECISIONS.md`, `TASKS.md`, `ROADMAP.md`, `README.md`, `.gitignore`: **0 matches**.
  - **`R175-MOTION-CAPTURE.md`** (introduced in `bb9ee10`): **6 lines** contain `/Users/nima/` absolute paths:
    1. **Line 10:** ``The evidence packages are preserved in separate worktrees: R157 at `/Users/nima/.codex/worktrees/r157-hud-capture` and R158 at `/Users/nima/.codex/worktrees/r158-hud-capture`.``
    2. **Line 34:** ``See `R157HudCapture.m:835–855, 737–756, 1394–1435` in the [R158 worktree source](/Users/nima/.codex/worktrees/r158-hud-capture/experiments/metalfx_frame_interpolator_R93/r127-alpha-runtime/R157HudCapture.m).``
    3. **Line 36:** `The design and test limits are detailed in [R157-CAPTURE-SAFETY-DESIGN.md](/Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r157-evidence/R157-CAPTURE-SAFETY-DESIGN.md) and [R157-CAPTURE-VALIDATION.md](/Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r157-evidence/R157-CAPTURE-VALIDATION.md).`
    4. **Line 42:** `See [R158-CAPTURE-IMPLEMENTATION.md](/Users/nima/.codex/worktrees/r158-hud-capture/experiments/metalfx_frame_interpolator_R93/r158-evidence/R158-CAPTURE-IMPLEMENTATION.md), [R158-CAPTURE-VALIDATION.md](/Users/nima/.codex/worktrees/r158-hud-capture/experiments/metalfx_frame_interpolator_R93/r158-evidence/R158-CAPTURE-VALIDATION.md), and [R158-INDEPENDENT-REVIEW.md](/Users/nima/.codex/worktrees/r158-hud-capture/experiments/metalfx_frame_interpolator_R93/r158-evidence/R158-INDEPENDENT-REVIEW.md).`
    5. **Line 44:** `See [R158-REPORT.md](/Users/nima/.codex/worktrees/r158-hud-capture/experiments/metalfx_frame_interpolator_R93/r158-evidence/R158-REPORT.md) and [R158-HUD-ANALYSIS.md](/Users/nima/.codex/worktrees/r158-hud-capture/experiments/metalfx_frame_interpolator_R93/r158-evidence/R158-HUD-ANALYSIS.md).`
    6. **Line 74:** `The prototype is isolated in [capture-poc](/Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r175-evidence/capture-poc/README.md).`
  - **Action taken:** Recorded only (no history rewrite, no `git rebase`, no `git commit --amend`, no `git push --force`, and no edit to `R175-MOTION-CAPTURE.md` since it is outside the 4 canonical docs and has pre-existing local modifications).
