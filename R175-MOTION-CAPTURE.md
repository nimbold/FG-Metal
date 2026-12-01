# FG-Metal R175 — Moving-Subject Capture Design and Evidence

Date: 2026-11-17 (Asia/Baku)

## Current disposition

The current isolated capture-only candidate implements one fixed player-region A/M/B crop from the exact SOURCE A / INTERNAL M / SOURCE B provider group. It does not change MetalFX timing, replay the pair, or establish a visual quality result. The one supervised session authorized for earlier candidate `c3dd…` ran and was stopped without retry, but no authentic gameplay pixels were exported. The current rebuilt candidate is `0d4c2fdbc98895f931cc39642cf215518657e4fcef5e8b82cc12b1215bf457f2`; Terra approved it for offline review only. It remains unstaged, and the review did not authorize another preflight, stage, or game run.

Terra approved `c3ddf8733b51ecb6328edb5b4e38c92f3b19dc966dcd7283f3961bcc90de62ef` for a fresh read-only Highball preflight and conditionally approved one supervised session. That exact approval was used: Highball 0.10.28 and Elden Ring were launched under a journaled R175 stage, then stopped and restored. The old candidate's R175 log messages were routed through exhausted shared anomaly/unclassified sampling, so the arm outcome is indeterminate. The log contains controller `READY` and R127 ON/OFF records but no arm result or exported group. The R162 restore receipt says `RESTORED_TO_BASELINE=YES`, no warnings, and `HIGHBALL_SAFE_TO_LAUNCH_UNSTAGED=NO` because the pre-existing baseline has R136 capture flags enabled. No retry was performed.

Terra rejected interim candidate `98fe9ef4…` because it made every R175 record always visible and the reports still described a pre-live state. A follow-up review of `c592…` found that `FGMETAL_DIAG_SAMPLE=full` bypassed its 16-record cap and that the evidence could not prove a result line had been emitted. Current candidate `0d4c2fdb…` enforces the cap before the full-diagnostics shortcut, tests both modes, and describes the arm outcome as indeterminate. Terra approved this exact hash for offline review only. The earlier one-session authorization is consumed, so this package does not propose another live run.

## Capture scope and limits

The capture is raw SOURCE A, MetalFX INTERNAL M before R164 HUD protection, and SOURCE B, restricted to ROI `(x=480, y=222, width=512, height=512)` on exact `1472x956` textures. It admits one group per process arm. There is no arbitrary ROI, object detection, tracking, session recorder, R136 activation, full-frame export, or second MetalFX pass.

The arm is opt-in and starts disarmed. A request must match current session token and PID, fixed ROI preset, and `maxGroups=1`; the request cannot choose an output path. The controller reserves one candidate before queueing work. Any later candidate arriving while that reservation or the single readback is active is counted as a busy skip and is neither retained nor enqueued. The arm expires after five seconds. GPU readback has a separate three-second deadline.

The inherited budget is 24 MiB retained texture allocation and 16 MiB staging plus CPU working memory. The tested 1472x956 fixture textures report 22,609,920 B retained total. One ROI group uses 4,194,304 B aligned staging, 4,194,304 B compact raw output, and 65,536 B CPU reserve. Runtime recomputes `allocatedSize` and staging requirements and rejects any over-budget input before job allocation. The three raw crops total 4 MiB.

## Provenance and timestamp semantics

The manifest records SOURCE acquisition IDs, adjacent source-present ordinals, generation epochs, internal pair A/B IDs, internal runtime epoch and present ID, geometry and crop, pixel formats, actual fixed `deltaTime`, present method and timing arguments, and A/B `CLOCK_MONOTONIC` timestamps. It also records producer command-buffer identity, completed status, error-nil state, and completion timestamp for SOURCE A, SOURCE B, and INTERNAL M.

R131/R132 evidence shows acquisition IDs may descend in presentation order. The capture therefore requires distinct source IDs plus adjacent present ordinals and matching pair/epoch identity; it does not require `seqB > seqA`. Timestamps still have to increase in presentation order. The R130 observer integration passes `R175_PRESENT_ENTRY_METADATA_CARRY` through R133 pending-copy resolution for the `presentAfterMinimumDuration:` method and `0.016666667` timing argument.

The recorded source times are sampled at title drawable present-hook entry. They are attached to the exact drawable/source identity through the staged capture path, but their semantics remain call-arrival proxies. They are not proven simulation, render-completion, display, or source-cadence timestamps. The minimum-duration argument is provenance only. The runtime supplies fixed `1/60 s`; it does not use the hook-entry interval as MetalFX `deltaTime`. ROI A/M/B output lacks complete provider color/depth/motion inputs and history, so it cannot replay this pair under another interval.

## GPU lifetime, cancellation, and publication

A separate Metal queue performs asynchronous ROI readback. The job keeps source and internal textures and staging buffers alive until the real Metal completion callback, including after timeout or cancellation. CPU compaction and file writes start only after successful GPU completion and run away from the frame path.

Output files are synced in an exclusive temporary directory. The final no-replace directory rename runs while holding the job publication lock and inside the observer's `r127RuntimeLock` epoch-commit callback. Thus cancellation before rename invalidates the job before publication, while an epoch transition cannot race between the final epoch check and rename. If cancellation arrives after commit, the published group is retained as committed evidence. If the parent directory sync fails after rename, the job reports published-but-durability-uncertain and is not counted as a successful capture.

`candidate/staging/r175_bottle_env.py` pins the validated R162 helper SHA-256 (`fcc4db08e6589508aa7d9cf297462ba6dc37344f266ae47f26f5d4182ecbe945`), creates a fresh output root with mode `0700`, verifies every path component with `lstat`, rejects symlinks and untrusted group/world-writable parents, and binds a private marker to the candidate hash, helper hash, and root inode. Preflight requires the root to contain only that marker; stage requires the marker and its validated preflight receipt. Preflight records the current bottle and engine identity, checks engine ID/default synchronization and `d3dmetal`, and refuses enabled R123 no-present, R124 test, self-test, and listed R110/R111/R112/R114/R115/R116/R122/R137 diagnostic overrides. Stage repeats those checks. Before mutation it durably consumes the evidence root with a stage-attempt record. It compares the R162 journal's before-snapshot hash, metadata, candidate, engine, renderer, process state, and inherited overrides with the preflight receipt, then checks the exact staged environment. A mismatch or post-write stage error triggers journaled restore when the current bottle still matches a complete known state; unknown or partial bottle content is left untouched and refused. `candidate/staging/arm_r175_player_capture.py` repeats the root owner/mode/path checks and creates the one-shot request with exclusive file creation. It fixes `roiPreset=R175_PLAYER_CENTER_512x512_V1` and `maxGroups=1`.

## Verification

The candidate is under [R175 candidate source and tests](/Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r175-evidence/candidate). Its build script compiled the helper test, controller test, x86_64 dylib, and actual R130 observer integration. Current results are:

- Player-capture helper: 96 assertions, 0 failures.
- Controller: 97 assertions, 0 failures.
- R175 logger classification and sample-cap test: 59 assertions, 0 failures.
- R175 staging/arm fixture: 10 tests, 0 failures; checks exact journaled flags, helper identity, inherited override and engine/renderer gates, staged verification, preflight/stage mismatch restoration, post-write error/exception recovery, provenance presence, output-root freshness, and exclusive arm creation.
- Candidate rebuild reproducibility: two builds to the same path were byte-identical.
- R130/R131/R132/R133 and R172 integration cases: pass, including metadata carry, reverse acquisition order, and R172 ON/OFF behavior.
- Current candidate SHA-256: `0d4c2fdbc98895f931cc39642cf215518657e4fcef5e8b82cc12b1215bf457f2`.

The focused tests exercise synthetic Metal textures. They cover foreign-device B/M rejection, producer manifest fields, queue pressure, cancellation after GPU completion but before publication, epoch change at the same boundary, delayed GPU completion resource retention, the readback deadline when the controller timer is delayed, and one-group export. They do not demonstrate authentic player pixels or visual quality.

The inherited R158 design remains useful background only. Its HUD/compass request is not the R175 player ROI. Historical R158 caps and tests do not approve this changed candidate. R158's prior supervised attempt did not arm and yielded no authentic A/M/B images; its reported freeze cause remains unknown and is not evidence of an R175 freeze.

## Live attempt and current gate

The single supervised session was run under the one-session approval for candidate `c3dd…`. Highball 0.10.28 used engine `x64-sikarugir10.0_6-r31` with synchronized defaults and renderer `d3dmetal`. The runtime log showed the exact game process, R175 controller `READY`, and the R127 OFF→ON transition. After one arm request, no A/M/B group appeared and no controller arm outcome was visible. The old classifier sent R175 events through shared anomaly/unclassified sampling, whose budgets were exhausted in the log. The missing reason is indeterminate; there was no retry.

The observer log is `candidate/live-r175-20261117T1751Z/evidence/observer.77047.log` (SHA-256 `0ad0b9e515accf30532cdfe4186cf496a6829ed4d24d543e6ccf193dbc8fef85`). The evidence root has no arm request or A/M/B outputs after shutdown. R127 completed its OFF transition with no pending reservations. No freeze was intentionally induced, and the saved log contains no explicit freeze event.

The restore receipt `candidate/staging/state/receipts/r162-20261117T175213Z-c3a604c5.restore.json` records the exact baseline bottle SHA restored, unchanged inode and protected metadata, provenance still present, no warnings, and all processes stopped. `HIGHBALL_SAFE_TO_LAUNCH_UNSTAGED=NO`: the pre-existing baseline includes `FGMETAL_R136_MISS_CAPTURE=1`, `FGMETAL_R136_MISS_CAPTURE_LIMIT=16`, and `FGMETAL_R136_INJECT_CAPTURE_LIMIT=6`. Those baseline values were restored as journaled; the receipt must remain visible as an operational limitation.

The current candidate `0d4c2fdbc98895f931cc39642cf215518657e4fcef5e8b82cc12b1215bf457f2` replaces blanket R175 always-logging with a 16-record sample cap for repetitive request/skip/callback events, including in full-diagnostics mode. One-shot and terminal outcomes remain visible, and R127 summaries report R175 sample/suppression totals. Its 59-assertion logger suite and same-path rebuild comparison pass. Terra approved this exact hash for offline review only; it does not grant another preflight, stage, or live session. The prior one-session approval has been consumed.
