# FG-Metal R212 — Independent Read-Only Gate Review (`R212-INDEPENDENT-REVIEW.md`)

- **Reviewer:** Agent C (Mandatory Independent Read-Only Correctness, Color-Math, Clock-Domain & Final Gate Reviewer)
- **Workspace:** `/Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/`
- **Gate Verdict:** **`APPROVED_ROUTE_B`** (**`ROUTE_B_FULLRES_VT_QUALITY_REJECTED`**)

---

## 1. Hygiene, API & Environment Verification

### 1.1 Source-Code & API Hygiene (Verified Directly from Raw Files on Disk)
Inspected all 6 source files in `r212-vt-fullres-gate/`:
- [`r212_vt_probe.h`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/r212_vt_probe.h)
- [`r212_color_conv.metal`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/r212_color_conv.metal)
- [`r212_format_query.mm`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/r212_format_query.mm)
- [`r212_vt_probe_cli.mm`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/r212_vt_probe_cli.mm)
- [`r212_phaseb_fullres.mm`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/r212_phaseb_fullres.mm)
- [`r212_phasec_bench.mm`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/r212_phasec_bench.mm)

Findings:
- **Zero `ScreenCaptureKit`** imports or API calls.
- **Zero `x86_64 <-> arm64` IPC / Mach / XPC** code.
- **Clean-room Apple public APIs only** (`Foundation`, `CoreVideo`, `CoreMedia`, `IOSurface`, `VideoToolbox`, `Metal`, `MetalFX`, `CoreGraphics`, `ImageIO`, POSIX `pthread`/`clock_gettime_nsec_np`).

### 1.2 Shell-Dependent Checks (Verified by Coordinator)
- `shasum -a 256` on all 9 baseline files: confirmed 100% unchanged before and after R212.
- `git status` in `/Users/nima/Documents/Code/FG-Metal`: zero edits outside `r212-vt-fullres-gate/`.
- `df -k`: `>= 50 GiB` free disk confirmed.
- `file` / `lipo -info`: `arm64` confirmed on all R212 probe/benchmark binaries.

---

## 2. Technical Verification (Phase A, Phase B, Phase C)

### 2.1 Phase A: Programmatic `VT` Pixel-Format Dump (`ONLY_420V_SUPPORTED`)
- Verified in [`r212_format_query.mm`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/r212_format_query.mm#L68-L183) and [`R212-FORMAT-AND-CONVERSION-AUDIT.md`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/R212-FORMAT-AND-CONVERSION-AUDIT.md#L13-L89).
- `VTLowLatencyFrameInterpolationConfiguration` reports `frameSupportedPixelFormats` containing only `'420v'` (`kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`, `0x34323076` / `875704438`) across `1472x960`, `1470x956` (`ExtendedPixelsRight = 2`, `ExtendedPixelsBottom = 4`), and `512x512`.
- All 13 non-`420v` candidate formats (`420f`, `BGRA`, `ARGB`, `v308`, `v408`, `r408`, `444v`, `444f`, `x420`, `xf20`, `x422`, `x444`, `RGhA`) fail `processWithParameters:error:` at `1472x960` with `VTFrameProcessorErrorDomain error -19740`.

### 2.2 Color-Math, Range, Siting & Padding/Crop Verification
Verified directly in [`r212_color_conv.metal`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/r212_color_conv.metal#L14-L77):
- **BT.709 Matrix:** Exact ITU-R BT.709 forward (`0.2126 R + 0.7152 G + 0.0722 B`, `Kb = 0.0722` -> `1.8556`, `Kr = 0.2126` -> `1.5748`) and exact inverse (`r = y + 1.5748*cr`, `g = y - 0.18732427*cb - 0.46812427*cr`, `b = y + 1.8556*cb`).
- **Video-Range Scaling:** Forward `(16 + 219*Y)/255` clamped `[16/255, 235/255]` and `(128 + 224*CbCr)/255` clamped `[16/255, 240/255]`; exact inverse `(ycc.x*255 - 16)/219` and `(ycc.yz*255 - 128)/224`.
- **Centered 4:2:0 Chroma Siting:** `bgra8To420v` computes a `2x2` box average (`cbcrSum * 0.25f`) per `2x2` luma block, placing chroma centers at `(x0 + 1.0, y0 + 1.0)`. `ycbcr420vToBgra8` samples `srcUV` (`padW/2 x padH/2`) with `filter::linear, address::clamp_to_edge` at `(float2(gid) + 0.5f) / float2(padW, padH)`, which aligns with centered chroma siting.
- **`CVPixelBuffer` Attachments:** Both `r212_phaseb_fullres.mm` and `r212_phasec_bench.mm` explicitly attach `ITU_R_709_2` primaries/transfer/matrix and `kCVImageBufferChromaLocation_Center` for top/bottom fields.
- **Padding & Crop (`1470x956 -> 1472x960`):** Encode edge-clamps via `min(px, srcW - 1u)` / `min(py, srcH - 1u)`; decode crops via `if (gid.x >= p.srcW || gid.y >= p.srcH) return;`. Zero coordinate shift or crop bug.

### 2.3 Phase B Error Decomposition (`CONV_ONLY` vs `VT_FULLRES`)
All metrics in [`R212-FULLRES-VT-EVALUATION.md`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/R212-FULLRES-VT-EVALUATION.md) match [`phaseb_fullres.log`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/phaseb_fullres.log) verbatim:
- **`R205` Slow-Pan (`512x512` `1.0x`):** `CONV_ONLY(M_gt)` has `maeY = 0.001077–0.001079` (`maeRGB = 0.002192–0.002218`, `maeCbCr = 0.001676–0.001695`). `VT_FULLRES` has `maeY = 0.004637–0.004908` (`maeRGB = 0.006312–0.006623`), and `VT_vs_CONV(M_gt)` isolates `maeY = 0.004566–0.004843`. ~98% of Luma slow-pan error is `VTFrameProcessor` reconstruction error, and `R189` (`maeRGB = 0.000118–0.000250`) is `26x–53x` more accurate.
- **`R178/R179` (`1470x956 -> 1472x960`) `bg_only` Root Cause:** `CONV_ONLY(M_gt)` has `bgMAE = 0.001337–0.001345` (`bgY = 0.000936–0.000945`), whereas `VT_FULLRES` has `bgMAE = 0.061969–0.062026` (`bgY = 0.046608–0.046650`, `edgeRatio_RGB = 0.7374–0.7418`). R197's `0.051` (`fullMAE = 0.0531`) regression is >99% `VTFrameProcessor` full-res reconstruction error, not `4:2:0` conversion. (`R212_DARK_FG_SYNTHETIC_STATUS = NOT_IN_CORPUS` is honestly disclosed.)
- **`R176` Combat Foreground (`512x512` `1.0x`):** `VT_FULLRES` preserves `sword_upper_blade` (`vsA_RGB = 0.903`, `vsA_Y = 0.920`, `bladeContrast = 0.0430`, `1` peak) and lowers `tarnished_helmet` peak count (`3 -> 2`, `peakLuma = 0.2341`), but blurs `tarnished_shoulders` (`vsA_RGB/Y = 0.747 / 0.708` vs `R189 = 0.781 / 0.787`) and `tarnished_torso_tabard` (`vsA_RGB/Y = 0.738 / 0.680`, below `linear_blend = 0.751 / 0.750`), pulling `fgEdgeRatio_Y` to `0.7869` (`< 0.80`).
- **Static `A == B` & Authentic `R184`/`R114` (`1470x956`):** `CONV_ONLY` alone causes `66–69/255` HUD chroma bleed and letterbox lift (`lboxLift_max = 0.129412` on `R204`, `46/255` on `R197`); `VT_FULLRES` worsens this to `72–74/255` and `0.180392` / `52/255`. Per-box RGB copy (`VT_FULLRES+RGB_COPY`) restores protected boxes to `0.000000` (`R184_SOULS` `ov_gt_0.02 = 0.00%`), but unprotected regions retain `4:2:0` + `VT` degradation (`R114_COMPASS` `ov_gt_0.02 = 6.88%`, `edgeRatio = 0.8555` vs `R189 = 0.00%` / `0.9597`).

### 2.4 Phase C Clock-Domain & Sync-Boundary Verification
Verified in [`r212_phasec_bench.mm`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/r212_phasec_bench.mm#L295-L458) and [`phasec_bench.log`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/phasec_bench.log#L1-L40):
- **Apples-to-Apples Boundary:** Both `R189` and `VT_FULLRES` consume GPU-resident `BGRA8Unorm` `sA, sB` (`1470x956`) and complete into `BGRA8Unorm` (`r189OutBGRA` / `vtOutBGRA`) with `waitUntilCompleted`.
- **Clock-Domain Separation:** Metal GPU execution (`GPUEndTime - GPUStartTime`) is strictly separated from `CLOCK_MONOTONIC` wall E2E and ANE `vtOnly_wall`.
- **Contention & Memory:** Under calibrated contention (`2` worker threads, `8680` `0.376 ms` slices), `VT_FULLRES` holds at `p50 = 9.447 ms` (`p95 = 10.232 ms`; `9.689 ms` with HUD copy) with `17.58 MB` GPU memory delta, while `R189` degrades from `p50 = 10.073 ms` (`combined_gpu = 8.948 ms`) to `p50 = 17.561 ms` (`combined_gpu = 16.520 ms`, `p95 = 20.611 ms`) at `87.11 MB` (`4.96x` higher). All reported numbers match `phasec_bench.log` verbatim.

---

## 3. Final Gate Verdict: **`APPROVED_ROUTE_B`** (`ROUTE_B_FULLRES_VT_QUALITY_REJECTED`)

Full-resolution `VTFrameProcessor` (`VTLowLatencyFrameInterpolationConfiguration`) is **rejected on quality**:
1. It is locked to `4:2:0` video-range `'420v'` (`ONLY_420V_SUPPORTED`), introducing irreducible `4:2:0` HUD/chroma bleed outside protected RGB copy boxes.
2. Even with strictly matched BT.709 centered-`4:2:0` conversion, `VTFrameProcessor` itself causes `~98%` of `R205` Luma slow-pan error, `99.7%` of `R178` `bg_only` error, `tarnished_torso_tabard` blurring below `linear_blend`, and `fgEdgeRatio_Y = 0.7869 < 0.80`.
3. Although ANE offload provides a `1.86x` `p50` latency win under GPU contention and `4.96x` lower GPU memory, FG-Metal cannot ship a quality regression of this magnitude. **Route B (`ROUTE_B_FULLRES_VT_QUALITY_REJECTED`) is approved.**
