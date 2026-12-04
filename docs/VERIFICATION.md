# Performance, regression, and invariant audit

Baseline commit `cbda30b`. Measurements used an Apple M3. The scope includes the checked-in SDK, Metal backend, benchmark, and retained alpha runtime. The historical inventory covers the seven commits with subjects beginning with `fix` reachable from local Git refs. Research reports and feature commits can contain additional fixes.

## Performance

| Workload | Baseline median | Updated median | Speedup |
| --- | ---: | ---: | ---: |
| Edge metric on a 64×48 mask within a 1472×956 image | 1084 ms | 4.95 ms | 219× |
| Edge metric with the full 1472×956 image enabled | 1088 ms | 1086 ms | 1.00× |
| Full synthetic-motion CLI run with the Metal backend | 6.685 s | 7.233 s | 0.92× |

The edge test used precomputed gradients containing two vertical edges displaced by one pixel. The CLI used the checked-in synthetic-motion manifest, five targets, one warmup per target, 100 measured iterations per target, and the same Metal runner binary for both versions. Each result is the median of three paired runs with alternating execution order. Both versions returned identical edge metrics in the microbenchmarks and identical `quality_frames` and `quality_by_region` in every CLI pair. The initial CLI measurement was 1.17× faster and the final series was 0.92×. Those results do not establish an end-to-end speedup. Live gameplay throughput and latency need a separate measurement.

## Code size

The baseline contains 56,368 lines in tracked source and build files under this count, including the research harnesses and tests. Halving that would remove 28,184 lines. The alpha observer alone accounts for 17,315 lines and provides the retained live integration. Obsolete benchmark parsers, unreachable pacing bookkeeping, and duplicated MetalFX configuration were removed. Restoring the capture fix and adding regression coverage increased the total to 57,003 lines.

To reproduce the source and build line count on a clean revision, run the following.

```sh
git ls-files -z '*.c' '*.cpp' '*.h' '*.hpp' '*.m' '*.mm' '*.metal' '*.py' '*.sh' '*.swift' '*.def' '*.in' 'CMakeLists.txt' '*/CMakeLists.txt' | xargs -0 wc -l
```

## Historical fixes

| Commit | Contract | Evidence |
| --- | --- | --- |
| `3283c5c` | A terminal GPU failure can retire only the matching suppressed SOURCE. A retired SOURCE cannot dispatch later. | 450 generated ownership cases exercise the production ledger with matching and stale sequences, ordinal mismatches, duplicates, collisions, and extreme keys. Runtime GPU failure injection remains outside this test. |
| `57b06dd` | An overwritten diagnostic record yields zero joined-only fields. | The historical R147 host self-test passed all 12 cases from its branch snapshot. This diagnostic formatter is absent from `main`. |
| `7568602` | CPU readback requires a successful capture blit. Pending GPU writes retain their destination if the writer times out. | Ported the branch fix. The focused test runs the real encoder and writer against fake Metal objects. It crosses three texture shapes with five copy outcomes, checks closing before submission and duplicate close, and completes two full ring slots out of order. |
| `458cc0b` | The first valid MetalFX pair after creation or reset yields output, with monotonically assigned output IDs. | All eight reset patterns across three successive boundaries passed on MetalFX, for 32 output frames including the first pair in each pattern. |
| `1709c32` | Native build identity binds the architecture and patched source. Failed builds retire safely. Wine launchers require managed-prefix admission. | Four historical source identity, architecture, and retirement cases passed in an isolated snapshot. The broader historical prefix suite still had one failure and five errors, including missing cleanup receipts. The storage policy was removed from the tracked tree in `b42177c`. |
| `c94b090` | DXGI test presents skip adapter work. Provider calls and fence failures preserve pass-through behavior. | The current proxy cross-compiled. Historical controlled matrix and failpoint scenarios exist in Git. The current launcher references the removed storage preflight, so this pass did not verify the live proxy contract. |
| `6cacb9e` | An expired generation ticket cannot report a generated present or count multiple deadline misses. Drops and bypasses remain distinct. | The C ABI suite exercises five report offsets at and after the deadline and retains the invalidation, cached-output, and GPU consumer lifetime cases. |

The benchmark properties run with `python3 -m unittest discover -s tests`. The portable ledger and ABI properties run through CTest. For the R136 readback properties, run `experiments/metalfx_frame_interpolator_R93/r127-alpha-runtime/build_r136_capture_readback_test.sh` on macOS with a MetalFX-capable SDK. The provider smoke uses real MetalFX.

## Invariants and proofs

### Chamfer bounds

For points with coordinate differences `(dx, dy)`, define `a = max(|dx|, |dy|)` and `b = min(|dx|, |dy|)`. Each grid step changes the larger axis by at most one and the Manhattan distance by at most two. Any path with `n` steps and `d` diagonal steps satisfies `n ≥ a` and `n + d ≥ a + b`. Its cost is

```text
(n - d) + sqrt(2) d
= (2 - sqrt(2)) n + (sqrt(2) - 1) (n + d)
≥ (a - b) + sqrt(2) b
```

Taking `b` diagonal steps toward the destination and then `a - b` cardinal steps attains the bound. Those steps stay inside the rectangle between the endpoints. The mask bounding rectangle contains both endpoints of every directed edge query, so cropping to it preserves mathematical distances, capped means, and the one-pixel match predicate. The mask selects edge sites and queries. Traversal may still cross unmasked pixels inside the rectangle. A pairwise oracle checks the implementation on 400 generated cases including single-row and single-column images, holes, nonbinary masks, and empty edge sets.

### One retained generation per scheduler

Let `A` and `R` be 0 or 1 according to whether the active and ready slots are occupied. The invariant is `A + R ≤ 1`. Construction starts at `(0, 0)`. Source submission sets `A = 1` only when both slots are empty. Readiness clears `A` before it can set `R`. Presentation and display timing changes can clear `R`. Other transitions either preserve occupancy or clear a slot. Each transition runs under the scheduler mutex, so induction applies to any ordering of completed scheduler operations. This also makes the active and ready branches mutually exclusive during presentation selection.

### Exact terminal SOURCE ownership

Assume calls are serialized by the observer and each live acquisition receives a unique nonzero sequence within the process epoch. For a stored suppressed entry with nonzero ordinal, `MarkLost` changes only that entry's disposition, and only if the requested sequence and ordinal match. `MarkDispatched` requires a suppressed entry, and `MarkTitleDispatched` requires a direct entry. A lost entry satisfies neither predicate. `UndoProvisional` also requires a suppressed entry. `SetIfUnknown` returns the stored disposition for the same sequence, rejects any smaller colliding sequence, and may replace the terminal entry only with a larger colliding sequence. After replacement, the sequence check rejects all terminal operations for the old identity. These cases establish by induction that the lost sequence cannot dispatch through the ledger. This proof concerns the ledger only. It does not establish GPU completion, physical display, or liveness across queues.

### Presentation feedback is terminal within a bounded window

The baseline could count a decision as both presented and dropped after its terminal ID was evicted. The scheduler now accepts feedback only for the latest `diagnostics_capacity` issued decisions. Any two IDs in this window differ by less than the capacity, so they occupy distinct slots modulo the capacity. A first terminal report writes its ID into that slot. No other admissible report can overwrite it until the decision leaves the window, after which the age check rejects every replay. The pacing host tests reordered reports, duplicates, expired IDs, and future IDs at several capacities.

### Capture readback is bound to one blit

Each reservation enters its completion group before publication. Closing an event detaches it under the same lock used to append images. The writer shares one wait deadline across the event. It can only read bytes after a successful wait and a completion status that was recorded before the group was left. A ring slot with a pending group cannot be reused, and claiming an image for an event removes that destination from the ring. A timeout skips the image while the submitted blit still retains its destination. This establishes the readback ordering from CPU-visible Metal completion and does not establish whether a GPU command will eventually complete.

## Remaining counterexample

### The tracked DXGI launcher is not self-contained

`experiments/dxgi_public_attachment/run_highball.sh` requires `experiments/storage/prefix_preflight.py` before invoking Wine. The required script is absent from the tracked tree. A clean checkout therefore cannot reach Wine through this launcher, even with the expected renderer and a valid prefix. The original managed-prefix requirement is preserved in the historical commit.
