# Practical-RIFE v4.26 provenance

Checked on 2026-10-01 for the first Metal backend implementation.

## Model and implementation

- Upstream repository: [hzwer/Practical-RIFE](https://github.com/hzwer/Practical-RIFE).
- Current upstream `main` HEAD checked on 2026-10-01: `bbfd2ea90910789a860ea3e2b32a240cd577b75e`.
- The upstream model-list revision that adds the v4.26 checkpoint and its download link is [`ec6aba965312eb9fd08301436145c8ac47ec545a`](https://github.com/hzwer/Practical-RIFE/commit/ec6aba965312eb9fd08301436145c8ac47ec545a).
- The current upstream README lists v4.26 as its latest full-size entry and recommends v4.25 as the default for most scenes. v4.26 is selected as the newest full-size checkpoint, not as a claim that it wins every scene or is the upstream default.
- Selected model: Practical-RIFE v4.26, archive `RIFEv4.26_0921.zip`, dated 2024-09-21.
- Architecture: `IFNet_HDv3` with an encoder `Head`, five iterative `IFBlock`s, and per-frame RGB feature warping. The checkpoint contains 158 inference tensors plus 40 training-only `teacher.*` and `caltime.*` tensors. The conversion tool validates and omits only those known training-only tensors.
- The archive's `train_log/IFNet_HDv3.py` SHA-256 is `655b4c772b037967b86c2dd31c8fa3b5323b79dd9a0e0088708d89149bbc8a32`; `RIFE_HDv3.py` SHA-256 is `81bbd0648e499de79e44768d284005d9d57d0f6eb7c30adae407f22675055730`.
- The official `model/warplayer.py` reference helper from the pinned source HEAD has SHA-256 `feb3af9475b724749b023d1913c3b135431eff13d0045b8efb472a699058385f`.
- `RIFE_HDv3.py` has a `Model.version = 4.25` field, while the official v4.26 model-list entry, archive name, checkpoint, and model definition identify this artifact as v4.26. The stale helper field is not used for provenance or model selection.
- Source license: MIT, copyright (c) 2021 hzwer. The exact text is retained in [`licenses/Practical-RIFE-MIT.txt`](licenses/Practical-RIFE-MIT.txt).
- The upstream README says the linked trained-model content is under the same MIT license as the project. This explicitly covers the checkpoint link; use, modification, and redistribution are permitted with the MIT notice.
- The training corpus is not included. The upstream model page does not identify training-data redistribution terms; this step uses the published checkpoint and does not redistribute training data.

## Checkpoint artifact

- Official weight source: [Google Drive model entry](https://drive.google.com/file/d/1gViYvvQrtETBgU1w8axZSsr7YUuw31uy/view?usp=sharing), linked from the pinned upstream README revision above.
- Downloaded archive name: `RIFEv4.26_0921.zip`.
- Archive byte size: 22,867,954.
- Archive SHA-256: `c2452dd2b244947d4be580156bbead60d6b72af5736860f7d6b3f99648c9c4cc`.
- Checkpoint member: `train_log/flownet.pkl`, 24,636,301 bytes.
- Extracted checkpoint SHA-256: `45c7f74156704769dc9f85cfcaf8552e1e926f9399dcfa3a553dee88fac6f53f`.
- Both files live under ignored `models/local/`; neither is committed. The MIT redistribution grant was verified, and the project still fetches and stores model assets separately from source.

## Locked offline environment (2026-12-24 UTC)

The [v1.1.0 converter](../../tools/rife/convert_checkpoint.py) and reference
tools were rechecked on Apple Silicon with CPython 3.15.3, PyTorch 2.16.0 and
NumPy 2.5.5. See the [lock](../../tools/rife/uv.lock) and [current commands](../../tools/rife/README.md).
Both the converted container and the 64×64 and 65×63 CPU images matched the
original local files byte for byte. The edge image SHA-256 was
`d8b24cf71be0fb666abaab56f678d70762087f60f47fd97cff8f42e612a529ec`.
The hashes below identify the updated tools. The remaining sections record
the original environment and measurements.

| Tool | SHA-256 |
| --- | --- |
| `convert_checkpoint.py` | `bfa1ce34b0465ad0a7735f4ab06201a22b02f92612614c2b6045229f1de87562` |
| `reference_inference.py` | `e5d25a5392c46ba91c787ed812b98d42ccabcf8a5da4f855d820f79570ea21d6` |
| `compare_ppm.py` | `f1d415be460bd89e8d8fb99a160a6ed121b839a198986a29c4098f1b7d0a71fc` |
| `ppm_utils.py` | `e7d86d1d5245c66f480f836ab98c9134797e53cd82cc94861606835036a38e0d` |
| `generate_reference_fixture.py` | `8f5815449ce8cabd4a5cd424e137bee05e135ca840a5eaa988c428f4c080a7e3` |
| `artifact_io.py` | `9fd740099132a0928b0b3f95a30262a09f8a99835fecff6e278e343e920d34bc` |

## Original conversion

- Script: [`tools/rife/convert_checkpoint.py`](../../tools/rife/convert_checkpoint.py), version 1.0.0.
- Output format: `FGRWGT1` little-endian tensor container, preserving canonical Practical-RIFE state-dict names and PyTorch dimension order as contiguous float32 values.
- The converter uses PyTorch's restricted `weights_only=True` loader, validates the complete v4.26 inference schema and the exact known training-only schema, and writes a JSON sidecar with input, output, and converter SHA-256 values plus tool versions.
- Converter version: 1.0.0; converter SHA-256: `94d1f0db4f3c67910f90ef460046a23ca630479922f294aa446f7cfcae8fa14c`.
- Converted weight file: `models/local/rife-v4.26/rife-v4.26.fgweights`; SHA-256: `26f43050da2e4ec186a491099536ebdf82886e3213a66443aeb9a326031c7b53`.
- Conversion environment: Python 3.11.16, PyTorch 2.5.1, NumPy 2.1.3 on arm64 macOS 27.0.1; the environment manager was `uv 0.12.19`.
- The generated ignored sidecar at `models/local/rife-v4.26/rife-v4.26.fgweights.json` records the same hashes, the 158 serialized tensors, and all 40 explicitly excluded training-only tensor names and their rationale.

## Deterministic reference fixture and output

- Project-authored inputs are generated by `tools/rife/generate_reference_fixture.py` using Python standard-library integer arithmetic only. The generator SHA-256 is `545cffd1411923a693de3692cf7f0254c6f9a8221784286134085b90a4f21fd4`; it generated the fixtures with Python 3.14.7.
- `tests/fixtures/rife-v4.26/frame_a.ppm` (64x64 P6 RGB) SHA-256: `409dc5f3c4314b374bd8f8b3f2ca97a986aa408ba62d130e6b49bc0eb3091cda`.
- `tests/fixtures/rife-v4.26/frame_b.ppm` (64x64 P6 RGB) SHA-256: `6d290027094b3f69f437562cfd4ef187100c4f0a72fcc7cebc158d828ae0c05b`.
- Exact reference command: `models/local/rife-v4.26/venv/bin/python tools/rife/reference_inference.py`.
- Reference runner SHA-256: `0cef7af0cbf25c1c0f083bba828ee2cf4be20eea13b3d071b4540ecd10984e54`; it verifies the pinned checkpoint, archive `IFNet_HDv3.py`, and `model/warplayer.py` hashes, uses `weights_only=True`, excludes only the validated 40 training-only entries, edge-pads inputs to multiples of 64, and executes the official five-stage CPU inference at timestep 0.5.
- Reference environment: Python 3.11.16, PyTorch 2.5.1, NumPy 2.1.3, CPU inference, one Torch CPU thread, deterministic algorithms enabled.
- Generated ignored reference output: `models/local/rife-v4.26/reference-output.ppm`; SHA-256 `9e6cf18371ec2ffe7d580077e34c066389cc75c8ff5c9cee62769d62cf0bd689`.
- PPM comparator: `tools/rife/compare_ppm.py`, SHA-256 `f85ceb1a341df636daa7bd6b8e89930c8dc268ac0416f4a373e11790ad16f72b`; comparator environment: Python 3.11.16 and NumPy 2.1.3. It reports absolute channel MAE, p95, max, RGB-sample PSNR with peak 255, and channel-averaged Wang SSIM using an 11x11 Gaussian (sigma 1.5), valid windows, and population moments. Self-comparison reports MAE/p95/max 0, SSIM 1, and infinite PSNR (`null` in strict JSON). Cross-backend measurements are recorded in the validation section below.

## Cross-backend validation

The official five-stage PyTorch CPU reference and the Metal QUALITY backend were run on two deterministic input pairs. The first pair is 64x64 (`frame_a.ppm`, `frame_b.ppm`; hashes are listed above). The second pair is 65x63 and exercises right/bottom mod-64 edge extension: `frame_a_edge.ppm` SHA-256 `33e3afd7db3b53e88d3fa2fb73ad444a03c5f3ac7c344a397d5d1529189463b9`, `frame_b_edge.ppm` SHA-256 `c95e9250f3fe64a6cab7b47f12286772d68fe99cf3069b288a28670bd412efe9`. The reference runner edge-replicates each pair to multiples of 64, runs inference, and crops back to the original dimensions.

| Input | Metal output SHA-256 | MAE (8-bit channel values) | p95 | max | PSNR | SSIM |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 64x64 QUALITY | `65e69a29e8ae0d91dbaabc146cf4a7f1906135d3b7768a23243d8fe0205a7019` | 0.0000814 | 0 | 1 | 89.026 dB | 0.999999982 |
| 65x63 QUALITY | `3d87f9744136cac55c594be02d9633afba4551e7f03232321e503e95fc5a25dd` | 0.0000814 | 0 | 1 | 89.025 dB | 0.999999971 |
| 64x64 BALANCED | `eacd14fa0c39cd5388ad52942c3b844379c22235677f219213c968d651461907` | 0.0659 | 1 | 8 | 58.847 dB | 0.999902563 |

QUALITY acceptance for these fixtures is MAE <= 0.01, p95 <= 1, max <= 1, and SSIM >= 0.99999. Both runs differ from the CPU reference by exactly one 8-bit channel value across the output; repeated QUALITY runs produced byte-identical PPM files. This tolerance is established on these deterministic fixtures and does not establish parity across every image or Metal device. BALANCED uses float16 and is compared separately because precision changes its numerical output.

The initial Metal output was black. Inspection found each purpose-built kernel dispatched before its texture/buffer bindings were encoded. The dispatch now follows the resource bindings; the repeated numerical comparison then met the stated QUALITY tolerance.

## Synthetic benchmark runs

The benchmark runner used project-authored 128x72 synthetic-motion v1, five midpoint targets, three warmups, and 100 measured samples per target on Apple M3. All figures below are serial offline-runner measurements; GPU allocation is the highest post-completion sample and is not a guaranteed peak.

| Run | All-image mean / p95 error | HUD mean / p95 error | HUD residual / flicker p95 | GPU p50 / p95 / p99 | CPU submit p50 / p95 / p99 | Completion p50 / p95 / p99 | GPU sampled max / host RSS | Deadline misses |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| QUALITY raw RIFE | 0.0249 / 0.2899 | 0.0329 / 0.2609 | 0.2644 / 0.5275 | 2.5858 / 3.0369 / 3.9180 ms | 0.9104 / 0.9895 / 1.1012 ms | 3.0915 / 3.5360 / 4.4197 ms | 42,205,184 / 91,684,864 bytes | 0/500 |
| QUALITY + automatic HUD | 0.0231 / 0.2742 | 0.0277 / 0.1695 | 0.1699 / 0.4013 | 2.5878 / 2.6722 / 3.3447 ms | 0.9287 / 1.0006 / 1.0895 ms | 3.1007 / 3.2423 / 3.8890 ms | 42,319,872 / 90,783,744 bytes | 0/500 |
| BALANCED raw RIFE | 0.0249 / 0.2899 | 0.0329 / 0.2608 | 0.2644 / 0.5281 | 2.2168 / 2.6702 / 3.3819 ms | 0.9189 / 1.0071 / 1.1075 ms | 2.7434 / 3.1734 / 3.8700 ms | 22,052,864 / 84,819,968 bytes | 0/500 |

The full raw, automatic-HUD, and BALANCED reports are `rife-v4.26-raw-synthetic-motion.md` (`../../test-results/benchmarks/rife-v4.26-raw-synthetic-motion.md`), `rife-v4.26-automatic-synthetic-motion.md` (`../../test-results/benchmarks/rife-v4.26-automatic-synthetic-motion.md`), and `rife-v4.26-balanced-raw-synthetic-motion.md` (`../../test-results/benchmarks/rife-v4.26-balanced-raw-synthetic-motion.md`). Automatic HUD reduced measured HUD p95 pixel error, temporal residual, and flicker on this corpus; the independent comparator still reports REGRESSION because some strict HUD pixels, scene/occlusion/thin-geometry regions, and temporal/edge tails worsen. See `rife-v4.26-raw-vs-automatic.md` (`../../test-results/benchmarks/rife-v4.26-raw-vs-automatic.md`) for its complete records. These synthetic results do not establish game footage quality, renderer pacing, or game FPS.

The GPU time field spans the first and final command-buffer GPU timestamps because MPSGraph can commit and continue. It can include gaps between GPU work and is not the sum of active kernel time. CPU submission p50 includes per-shape lazy MPSGraph compilation only on the first sample for that shape; the benchmark's three warmups exclude that compilation from reported measurements.

## Runtime boundary

The native runtime accepts `MTLTexture` inputs, preprocesses them with Metal, runs the model through MPSGraph and purpose-built Metal kernels, and writes an `MTLTexture` output. Image data does not pass through `CGImage`, image files, CPU RGB buffers, CPU readback, Vulkan, or Python on the live path. Python/PyTorch is limited to conversion and the CPU/GPU reference runner used during validation.

The model is color-only. QUALITY and BALANCED remain internal Metal settings. The external capability contract continues to advertise `FRAMEGEN_CAP_COLOR_ONLY`; no RIFE model, timestep, or quality-tier fields are added to the generic host ABI.

## Runtime memory bound

The Metal implementation estimates its intermediate buffer set from the padded mod-64 pixel count before it compiles an MPSGraph plan. One request is limited to 1280 MiB of RIFE scratch buffers, and the reusable scratch pool is limited to 2 GiB total across at most three sets. The implementation rejects a larger request before graph compilation; an allocation failure below the cap is still reported if the device cannot provide the memory. The byte estimate counts 82 scalar values per padded pixel and excludes MPSGraph temporary workspaces, source/output textures, and optional HUD textures. At 1920x1080, the padded float32 QUALITY scratch set is approximately 653 MiB; three such sets are approximately 1.91 GiB. At 3840x2160, one padded QUALITY set exceeds the per-request limit and is rejected. These are buffer-shape calculations, not measured total device-memory use. The checked-in benchmark corpus is 128x72 and provides no full-resolution throughput or total-memory evidence.
