# R217 supervised Elden Ring test

This is the next offline Highball / D3DMetal candidate on the 60 Hz M3. The first gameplay run exposed severe stutter. The second run improved pacing but exposed queue buildup and reported input lag. The third run missed 4,058 generated frames. Adaptive pacing, completion wakeups and the new deadline checks await gameplay validation. R189 remains the gameplay baseline and a separate rollback build. The external freeze investigation stays open.

## Run the integration tests

On a supported MetalFX Mac, run these commands from the repository root. The tests use synthetic textures and require no game or Highball installation.

```sh
cmake -S . -B build/live -G Ninja -DCMAKE_BUILD_TYPE=Release -DFRAMEGEN_BUILD_R217=ON
cmake --build build/live
ctest --test-dir build/live -R r217 --output-on-failure
```

## Local operator setup

Run commands from the project root. The local Highball operator installation supplies the existing R190, R181 and R162 bottle helpers under the ignored evidence directories. The CMake tests run independently of those helpers.

```sh
live=experiments/metalfx_frame_interpolator_R93/r217-live
"$live/build.sh"
python3 "$live/candidate.py" status
python3 "$live/candidate.py" preflight
```

The build runs the x86_64 Release tests, copies the library to a directory named for its SHA-256, then stages and restores a private copy of the bottle. It writes the selection to `r217-evidence/tested.sha256` once the round trip passes. The selector checks the tested source fingerprint, architecture, library digest and game overrides before staging. Rebuild after source changes. A previously packaged candidate only needs status and preflight. Check the library path ends in `libfgmetal_r217.dylib`, the selected engine matches its sync metadata, and all three processes have stopped.

For an authorized gameplay run, use the following commands before starting Highball.

```sh
python3 "$live/candidate.py" prepare
python3 "$live/candidate.py" verify
```

Launch the existing offline Elden Ring pin. FG starts OFF. Check the actual game's `/tmp/fgmetal-r108-unattended/observer.<pid>.log` for `R217_BACKEND=LOADED`, `R127_RUNTIME_CONTROL=READY` with `mode=OFF`, and `R217_BACKEND=READY` with `engine=FFX_METALFX`, all three HUD flags set and the measured cap. If preparation fails the observer refuses ON. Wait for the player's open-world signal.

The existing runtime command protocol uses a positive increasing request ID. Publish a complete file on the same filesystem. Use ON only at the player's request, SUMMARY for a snapshot and OFF before exiting.

```sh
fgmetal_request() {
    case "$1" in ON|OFF|SUMMARY) ;; *) return 2 ;; esac
    control_dir=/tmp/fgmetal-r127
    request=$(mktemp "$control_dir/request.XXXXXX") || return 1
    request_id=$(python3 -c 'import time; print(time.time_ns())') &&
        printf '%s %s\n' "$1" "$request_id" > "$request" &&
        ln "$request" "$control_dir/control" || { rm -f "$request"; return 1; }
    rm -f "$request"
    printf 'Published %s request %s\n' "$1" "$request_id"
}
```

Wait for the matching request ID in the game log before issuing the next command. If publication fails, check for a pending command. Confirm the transition, accepted `R217_BACKEND=PAIR` entries and increasing `internalPresented` in `R217_SUMMARY`. The summary includes cumulative GPU nanoseconds and sample count for the **whole** FFX, MetalFX and HUD command buffer. Compare deltas between snapshots. R189's separate estimator and MetalFX medians cover a bounded early sample. They do not measure the same work. The old one-shot SUMMARY label FINAL can appear before shutdown.

When OFF completes, check `R130_RUNTIME_DISABLE=COMPLETE`, zero pending reservations, and resumed direct source display. After the game, Wine and Highball exit, preserve the PID log in the ignored session directory and restore the bottle.

```sh
python3 "$live/candidate.py" finish
python3 "$live/candidate.py" status
```

Confirm the original bottle hash, no active journal, and a safe unstaged launch. Recovery uses the same journal as R190, even without the package.

## What runs

- The selected game process prepares an explicit SDK FFX device on the capture queue. It submits a synthetic pair at the drawable size and clears the warm-up history before reporting ready. Compiled kernels survive OFF/ON. The stream receives ordered source presentation ordinals, monotonic hook times and runtime epochs. Discontinuities reseed history. Late output must pass the pump's epoch check.
- The SDK executes the current packed-cost optical flow kernels, exact-match shortcuts, GPU scene detection, MetalFX interpolation, separable HUD stability, continuous source blending and automatic HUD protection. The repeated-texture shortcut applies when the source handles are identical. Independent capture copies generally have different identities.
- The R189 health/stamina, letterbox and Souls passes share the same command buffer. They use the SDK output format, with the original size and deadline checks. On tier 2 read/write texture devices, the live path applies the HUD passes directly to an exclusively owned private output when eligible. The copy path remains available for other outputs. The Souls pass requires a 1470×956 texture. The older R110 estimator receives no generation work.
- Auto-VRR sets the source acquisition interval to two output intervals. A 60 Hz display selects a 58 FPS output cap and a 29 FPS source cap. The pump owns display order and sync. OFF keeps the existing source limiter.
- The game's captured SDR color surfaces provide no authored HUD masks, separate UI plane, engine motion vectors, depth or HDR metadata. Automatic HUD and estimated motion are active. The separate RIFE engine and DXVK adapter are outside this D3DMetal path.

## Pacing and stall measurements

The revised pump primes with 2.5 output intervals of buffered source time (about 43 ms at 58 FPS). It follows an absolute output clock, filters source intervals over time and bounds phase corrections. Late wakes preserve absolute phase, with a recovery floor of three quarters of a slot reduced by recurring wake overhead, down to half a slot. If a midpoint is still in flight at its slot, the pump wakes on completion or cancellation. The source target adapts between 1.75 and 2.5 output intervals using measured capture-to-ready time plus 25% headroom. The pump adds headroom faster than it removes it. Unclaimed midpoints expire at 2.5 intervals after B. A worker can claim an eligible pair once within its epoch. Only claimed work can extend the wait up to three intervals after B, accounting for measured wake delay. Publication rechecks the deadline under the pump lock even when the worker wakes late. No wait holds the observer runtime lock. A missing midpoint cannot block the source indefinitely.

Check `R217_COVERAGE` at each snapshot. A full-coverage run requires nonzero pumpPairs, withoutMidpoint=0 and no source drops. The counter covers completed pump source pairs within the ON epoch and excludes the OFF drain. Check direct fallbacks, unexpected OFF transitions and physical display callbacks separately. Treat partial runs as unsuitable for evaluating sustained FG input response.

Look for `motionRecovery=1 initialLeadSlots=2.5 adaptiveLead=1 midpointWake=completion` at startup. The live temporal shader compares corresponding patches using estimated backward flow when a midpoint resembles a source pose. It retains the existing fallback on cuts, resets and inconsistent motion. Automatic HUD history releases strongly changing regions. No game animation state or input events are inspected.

On OFF, check `R127_LATENCY_SUMMARY` for source drawable acquisition and original present hook to Metal presentation. These bounded samples exclude upstream input processing and do not measure button-to-photon latency. Compare median and tail values with `sourceArrivalToDispatch` and the display gap counters. A few final display callbacks can arrive after the snapshot.

Use deltas of the cumulative `R217_INTERVAL` samples and 33/50/100 ms counts per stage. Compare committed source arrivals, dispatch calls, positive Metal presentation timestamps, drawable waits, copy completion waits and generation GPU durations. Each maximum identifies its source sequence. Delayed or duplicate presentation callbacks are counted separately and can inflate a preceding gap. These counters cannot measure animation content or guarantee physical scanout.

## Overload and recovery

The serial generation queue admits one active submission and one waiting source. Compare `skippedBusy` and `skippedExpiredOrMissing` deltas against pump deadline misses. An ordinal gap seeds from the latest valid source. A Metal completion timeout of 500 ms or three consecutive failed submissions in one epoch triggers `R217_BACKEND=FAILSAFE_OFF`. The pump drains its source reservations. Pending GPU resources stay quarantined until Metal finishes. A driver or Wine stall elsewhere can still prevent progress.

## Test boundary

The provider test links the built dylib and exercises the GPU, pacing, independent outputs and stale rejection. The observer test feeds 1470×956 Metal textures through the production generation code and pump, checks HUD completion, rejects stale data, drains, and re-enables with fresh history. A separate process checks that an incomplete HUD profile refuses activation. These tests do not measure Wine presentation, game frame pacing, combat quality or thermal behavior.
