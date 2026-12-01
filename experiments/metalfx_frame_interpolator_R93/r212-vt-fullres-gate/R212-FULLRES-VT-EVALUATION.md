# FG-Metal R212 — Phase B & Phase C: Full-Resolution `VT_FULLRES` (`1.0×` `1472×960` / `512×512`) Quality, Error Decomposition & Contention Gate

- **Device / OS:** Apple M3 (`arm64`, `macOS 27.2.1` Build `26B131`)
- **Format Verdict (Phase A):** `ONLY_420V_SUPPORTED` (`VTLowLatencyFrameInterpolationConfiguration` accepts only `'420v'`, `kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`).
- **Phase B Runner:** [`r212_phaseb_fullres.mm`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/r212_phaseb_fullres.mm) -> [`r212_phaseb_fullres_arm64`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/r212_phaseb_fullres_arm64) (raw log: [`phaseb_fullres.log`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/phaseb_fullres.log))
- **Phase C Runner:** [`r212_phasec_bench.mm`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/r212_phasec_bench.mm) -> [`r212_phasec_bench_arm64`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/r212_phasec_bench_arm64) (raw log: [`phasec_bench.log`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/phasec_bench.log))
- **Conversion Shaders:** [`r212_color_conv.metal`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/r212_color_conv.metal) (strictly matched BT.709 video-range, centered 4:2:0 chroma siting).

---

## Executive Summary

```text
R212_FULLRES_VT_GATE = FAIL_QUALITY_DESPITE_ANE_CONTENTION_WIN
```

1. **Error Decomposition (`CONV_ONLY` vs `VT_FULLRES`):**
   - On **`R205` slow-pan (`512×512` native `1.0×`)**, `CONV_ONLY(M_gt)` (`BGRA -> 420v -> BGRA`) has a small conversion floor of `maeRGB = 0.002192–0.002218` (`maeY = 0.001077–0.001079`, `maeCbCr = 0.001676–0.001695`), whereas `VT_FULLRES` has `maeRGB = 0.006312–0.006623` (`maeY = 0.004637–0.004908`) — **4.3×–4.5× worse Luma MAE** than `CONV_ONLY(M_gt)` and **26×–53× worse** than `R189` (`maeRGB = 0.000118–0.000250`). Comparing `VT_FULLRES` directly against `CONV_ONLY(M_gt)` isolates `maeY = 0.004566–0.004843`: **~98% of the Luma slow-pan error is pure `VTFrameProcessor` reconstruction error, not `4:2:0` conversion.**
   - On **`R178/R179` (`1470×956 -> 1472×960`)**, `CONV_ONLY(M_gt)` on `bg_only` has `bgMAE = 0.001337–0.001345` (`bgY = 0.000936–0.000945`, `bgCbCr = 0.001019–0.001025`). `VT_FULLRES` has **`bgMAE = 0.061969–0.062026`** (`bgY = 0.046608–0.046650`, `edgeRatio_RGB = 0.7374–0.7418`). Thus **R197's `0.051` (`fullMAE = 0.0531`) regression at `1472×960` is 99.7% pure `VTFrameProcessor` full-res fallback/blur**, not `4:2:0` color conversion.
2. **Combat Foreground (`R176` `512×512` native `1.0×`):**
   - `VT_FULLRES` passes `PASS_NO_BLUR_MASKING` on RGB (`fgEdgeRatio_RGB = 0.8116`, `bgEdgeRatio_RGB = 0.9580`) **but drops below `0.80` on Luma-only (`fgEdgeRatio_Y = 0.7869`)**.
   - On **`sword_upper_blade`** (primary R211 combat check), `VT_FULLRES` preserves sharpness (`vsA_RGB = 0.903`, `vsA_Y = 0.920`, `bladeContrast = 0.0430`, `bladePeaks = 1`) vs `R189` (`0.848`, `0.0400`, `1` peak), and reduces `tarnished_helmet` ghosting peaks (`3 -> 2`, `peakLuma = 0.2341`). However, `VT_FULLRES` blurs `tarnished_shoulders` (`vsA_RGB = 0.747`, `vsA_Y = 0.708` vs `R189 = 0.781 / 0.787`) and `tarnished_torso_tabard` (`vsA_RGB = 0.738`, `vsA_Y = 0.680` — **below `linear_blend = 0.751 / 0.750`**).
3. **Static `A == B`, HUD/Letterbox RGB Copy & Authentic `R184`/`R114` (`1470×956`):**
   - `CONV_ONLY` alone causes sharp 8 px HUD chroma bleed (`R197 maxChErr = 66/255`, `R204 maxChErr = 69.00/255`, `lboxLift_max = 0.129412`). `VT_FULLRES` increases this slightly (`R197 maxChErr = 74/255`, `R204 maxChErr = 72.00/255`, `lboxLift_max = 0.180392`).
   - **RGB HUD/letterbox box copy** (`VT_FULLRES+RGB_COPY`) restores protected boxes to `0.000000` `hud_MAE` / `lboxLift` and `ov_gt_0.02 = 0.00%` on `R184` Souls (`164×38`), **but** unprotected regions retain `4:2:0` + `VT` artifacts (`R197 gradMaxErr = 3/255`, `R204` unprotected `maxChErr = 34.00/255`, `R114 compass_top ov_gt_0.02 = 6.88%`, `edgeRatio = 0.8555` vs `R189` `0.00%` / `0.9597`).
4. **Phase C Sync-Boundary Timing & Contention (`1470×956 BGRA -> BGRA`):**
   - **Idle:** `R189` `p50 = 10.073 ms` (`combined_gpu = 8.948 ms`) vs `VT_FULLRES` `p50 = 9.148 ms` (`convTotal_gpu = 0.336 ms`, `vtOnly_wall = 7.969 ms`; `9.011 ms` with HUD copy).
   - **Contention (`2` worker threads, `8680` `0.376 ms` GPU slices):** `R189` degrades to **`p50 = 17.561 ms`** (`p95 = 20.611 ms`, `combined_gpu = 16.520 ms`), whereas `VT_FULLRES` holds steady at **`p50 = 9.447 ms`** (`p95 = 10.232 ms`, `convTotal_gpu = 0.502 ms`; `9.689 ms` with HUD copy) — **1.86× faster at `p50`** under GPU contention, with **4.96× less GPU memory** (`17.58 MB` vs `87.11 MB`).

---

## Phase B — Suite 1: Authentic `R176` (`512×512` Native `1.0×`, Zero Downscaling)

> **Disclosure:** Authentic `R176` (`512×512`) lacks ground-truth intermediate `M`. `CONV_ONLY(A)` applies `BGRA -> 420v -> BGRA` to frame `A`, and `CONV_ONLY(R189)` applies `BGRA -> 420v -> BGRA` to `R189`'s output to isolate pure `4:2:0` rounding/chroma subsampling loss.

### Per-ROI Edge Preservation (`vsA`), `madBlend`, and `madVsR189` (RGB and Luma-Only `Y`)

| ROI | `linear_blend` `vsA` (`RGB` / `Y`) | `R189` `vsA` (`RGB` / `Y`) | `CONV_ONLY(A)` `vsA` (`RGB` / `Y`) | `CONV_ONLY(R189)` `vsA` (`RGB` / `Y`) | `VT_FULLRES` `vsA` (`RGB` / `Y`) | `VT_FULLRES` `madBlend` (`RGB` / `Y`) | `VT_FULLRES` `madR189` (`RGB` / `Y`) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`sword_upper_blade` (R211)** | `0.788 / 0.782` | `0.848 / 0.848` | `1.002 / 1.009` | `0.856 / 0.860` | **`0.903 / 0.920`** | `0.00759 / 0.00590` | `0.00652 / 0.00450` |
| `tarnished_helmet` | `0.857 / 0.854` | `0.898 / 0.895` | `1.018 / 1.006` | `0.915 / 0.903` | `0.858 / 0.839` | `0.03240 / 0.03228` | `0.01505 / 0.01481` |
| `tarnished_shoulders` | `0.690 / 0.692` | **`0.781 / 0.787`** | `1.030 / 1.003` | `0.821 / 0.794` | `0.747 / 0.708` | `0.02138 / 0.02188` | `0.01296 / 0.01260` |
| `tarnished_torso_tabard` | **`0.751 / 0.750`** | **`0.820 / 0.800`** | `1.035 / 1.014` | `0.854 / 0.816` | **`0.738 / 0.680`** | `0.01261 / 0.01250` | `0.01141 / 0.01069` |
| `bg_upper_left_flowers` | `0.717 / 0.711` | `0.859 / 0.859` | `0.976 / 1.002` | `0.842 / 0.862` | `0.841 / 0.882` | `0.01216 / 0.00968` | `0.01076 / 0.00758` |
| `bg_upper_right_rock` | `0.785 / 0.775` | `0.858 / 0.857` | `0.981 / 1.010` | `0.855 / 0.872` | `0.889 / 0.952` | `0.00750 / 0.00514` | `0.00683 / 0.00412` |
| `bg_right_ground` | `0.741 / 0.734` | `0.863 / 0.871` | `1.096 / 1.026` | `0.963 / 0.894` | `1.144 / 1.045` | `0.00447 / 0.00386` | `0.00371 / 0.00280` |

### Summary, `tarnished_helmet` & `sword_upper_blade` Peaks, and Anti-Blur Verdict

| Candidate | `fgEdgeRatio` (`RGB` / `Y`) | `bgEdgeRatio` (`RGB` / `Y`) | `fgMadBlend` (`RGB` / `Y`) | `helmet` (`peakX` / `peakLuma` / `peaks`) | `sword_upper_blade` (`peakX` / `contrast` / `peaks`) | Anti-Blur Verdict |
| :--- | :---: | :---: | :---: | :---: | :---: | :--- |
| `linear_blend` | `0.7715 / 0.7696` | `0.7478 / 0.7399` | `0.00000 / 0.00000` | `201 / 0.1911 / 3` | `302 / 0.0368 / 1` | `BLUR_DETECTED` |
| **`R189`** | **`0.8366 / 0.8326`** | **`0.8603 / 0.8624`** | `0.01649 / 0.01687` | `212 / 0.2123 / 3` | `302 / 0.0400 / 1` | **`PASS_NO_BLUR_MASKING`** |
| `CONV_ONLY(A)` | `1.0212 / 1.0081` | `1.0176 / 1.0124` | `0.01736 / 0.01742` | `231 / 0.2272 / 3` | `301 / 0.0411 / 1` | `PASS_NO_BLUR_MASKING` |
| `CONV_ONLY(R189)` | `0.8614 / 0.8433` | `0.8864 / 0.8760` | `0.01684 / 0.01702` | `212 / 0.2125 / 2` | `302 / 0.0398 / 1` | `PASS_NO_BLUR_MASKING` |
| **`VT_FULLRES`** | `0.8116 / 0.7869` | `0.9580 / 0.9598` | `0.01849 / 0.01814` | **`213 / 0.2341 / 2`** | **`302 / 0.0430 / 1`** | `PASS_NO_BLUR_MASKING` (RGB); `<0.80` on `Y` (`0.7869`) |

---

## Phase B — Suite 2: Exact R205 Shifted Slow-Pan Decomposition (`512×512` Native `1.0×`, ROI `[24..488]`)

Luma `Y = 0.2126R + 0.7152G + 0.0722B`; Chroma `maeCbCr = 0.5 * (|dCb| + |dCr|)` in `[0, 1]` scale.

| Shift `(dx, dy)` | Candidate | `maeRGB` | `maeY` | `maeCbCr` | `edgeRatio_RGB` | `edgeRatio_Y` |
| :---: | :--- | ---: | ---: | ---: | ---: | ---: |
| `(+2, 0)` | **`R189`** | **0.000146** | **0.000137** | **0.000051** | 0.9888 | 0.9889 |
| `(+2, 0)` | `CONV_ONLY(M_gt)` | 0.002192 | 0.001077 | 0.001676 | 1.0159 | 1.0107 |
| `(+2, 0)` | `VT_FULLRES` | 0.006332 | 0.004637 | 0.003028 | 1.0079 | 0.9960 |
| `(+2, 0)` | `VT_vs_CONV(M_gt)` | 0.005754 | 0.004566 | 0.002248 | 0.9922 | 0.9855 |
| `(+2, 2)` | **`R189`** | **0.000118** | **0.000111** | **0.000043** | 0.9918 | 0.9917 |
| `(+2, 2)` | `CONV_ONLY(M_gt)` | 0.002215 | 0.001078 | 0.001694 | 1.0161 | 1.0106 |
| `(+2, 2)` | `VT_FULLRES` | 0.006312 | 0.004667 | 0.003029 | 0.9603 | 0.9492 |
| `(+2, 2)` | `VT_vs_CONV(M_gt)` | 0.005752 | 0.004601 | 0.002246 | 0.9451 | 0.9393 |
| `(+4, 0)` | **`R189`** | **0.000176** | **0.000165** | **0.000058** | 0.9869 | 0.9872 |
| `(+4, 0)` | `CONV_ONLY(M_gt)` | 0.002197 | 0.001077 | 0.001680 | 1.0160 | 1.0108 |
| `(+4, 0)` | `VT_FULLRES` | 0.006357 | 0.004677 | 0.003033 | 0.9871 | 0.9756 |
| `(+4, 0)` | `VT_vs_CONV(M_gt)` | 0.005763 | 0.004610 | 0.002226 | 0.9716 | 0.9652 |
| `(+4, 2)` | **`R189`** | **0.000169** | **0.000159** | **0.000056** | 0.9889 | 0.9889 |
| `(+4, 2)` | `CONV_ONLY(M_gt)` | 0.002218 | 0.001079 | 0.001695 | 1.0158 | 1.0106 |
| `(+4, 2)` | `VT_FULLRES` | 0.006373 | 0.004708 | 0.003044 | 0.9706 | 0.9601 |
| `(+4, 2)` | `VT_vs_CONV(M_gt)` | 0.005804 | 0.004639 | 0.002256 | 0.9555 | 0.9500 |
| `(+8, 4)` | **`R189`** | **0.000250** | **0.000241** | **0.000070** | 0.9909 | 0.9908 |
| `(+8, 4)` | `CONV_ONLY(M_gt)` | 0.002207 | 0.001077 | 0.001688 | 1.0152 | 1.0106 |
| `(+8, 4)` | `VT_FULLRES` | 0.006623 | 0.004908 | 0.003131 | 0.9710 | 0.9619 |
| `(+8, 4)` | `VT_vs_CONV(M_gt)` | 0.006049 | 0.004843 | 0.002336 | 0.9565 | 0.9518 |

---

## Phase B — Suite 3: Controlled `R178/R179` (`1470×956 -> 1472×960`, Step-2 & Step-3)

- `R212_DARK_FG_SYNTHETIC_STATUS = NOT_IN_CORPUS`

| Sequence | Step | Candidate | `fullMAE` (`RGB` / `Y`) | `fgMAE` (`RGB` / `Y`) | `bgMAE` (`RGB` / `Y`) | `disoccMAE` (`RGB` / `Y`) | `bgCbCr` | `edgeRatio` (`RGB` / `Y`) |
| :--- | :---: | :--- | :---: | :---: | :---: | :---: | ---: | :---: |
| `bg_only` | 2 | **`R189`** | **0.001078 / 0.000814** | 0 / 0 | **0.001074 / 0.000813** | 0 / 0 | **0.000718** | 0.9902 / 0.9902 |
| `bg_only` | 2 | `CONV_ONLY(M_gt)` | 0.001343 / 0.000942 | 0 / 0 | 0.001337 / 0.000936 | 0 / 0 | 0.001019 | 1.0210 / 1.0250 |
| `bg_only` | 2 | `VT_FULLRES` | 0.053058 / 0.040881 | 0 / 0 | **0.061969 / 0.046650** | 0 / 0 | 0.038258 | **0.7374** / 0.9884 |
| `bg_only` | 2 | `VT_vs_CONV(M_gt)` | 0.052874 / 0.040872 | 0 / 0 | 0.061778 / 0.046637 | 0 / 0 | 0.038036 | 0.7222 / 0.9644 |
| `bg_only` | 3 | **`R189`** | **0.001078 / 0.000814** | 0 / 0 | **0.001076 / 0.000813** | 0 / 0 | **0.000719** | 0.9902 / 0.9902 |
| `bg_only` | 3 | `CONV_ONLY(M_gt)` | 0.001344 / 0.000942 | 0 / 0 | 0.001345 / 0.000945 | 0 / 0 | 0.001025 | 1.0210 / 1.0255 |
| `bg_only` | 3 | `VT_FULLRES` | 0.053195 / 0.040745 | 0 / 0 | **0.062026 / 0.046608** | 0 / 0 | 0.038321 | **0.7418** / 0.9874 |
| `bg_only` | 3 | `VT_vs_CONV(M_gt)` | 0.053011 / 0.040737 | 0 / 0 | 0.061830 / 0.046595 | 0 / 0 | 0.038096 | 0.7265 / 0.9628 |
| `thin_fg_fast` | 2 | `R189` | **0.001763 / 0.001458** | 0.196440 / 0.191385 | **0.003137 / 0.002385** | 0.293132 / 0.288100 | **0.001359** | 1.1067 / 1.1046 |
| `thin_fg_fast` | 2 | `CONV_ONLY(M_gt)` | 0.001349 / 0.000942 | 0.003284 / 0.001000 | 0.001353 / 0.000939 | 0.003651 / 0.001036 | 0.001025 | 1.0082 / 1.0077 |
| `thin_fg_fast` | 2 | `VT_FULLRES` | 0.051723 / 0.040058 | **0.037196 / 0.034350** | 0.028253 / 0.021963 | **0.056793 / 0.055974** | 0.017723 | 0.9753 / 0.9794 |
| `thin_fg_fast` | 2 | `VT_vs_CONV(M_gt)` | 0.051536 / 0.040049 | 0.036611 / 0.034325 | 0.028119 / 0.021981 | 0.056365 / 0.055891 | 0.017533 | 0.9674 / 0.9719 |
| `thin_fg_fast` | 3 | `R189` | **0.001363 / 0.001052** | 0.070863 / 0.064455 | **0.004401 / 0.002947** | 0.073438 / 0.071030 | **0.002456** | 1.1195 / 1.1060 |
| `thin_fg_fast` | 3 | `CONV_ONLY(M_gt)` | 0.001351 / 0.000943 | 0.003510 / 0.001044 | 0.001363 / 0.000937 | 0.003846 / 0.001056 | 0.001038 | 1.0101 / 1.0081 |
| `thin_fg_fast` | 3 | `VT_FULLRES` | 0.051769 / 0.039831 | **0.033916 / 0.029575** | 0.022815 / 0.017962 | **0.043741 / 0.043184** | 0.014261 | 0.9549 / 0.9623 |
| `thin_fg_fast` | 3 | `VT_vs_CONV(M_gt)` | 0.051582 / 0.039824 | 0.033367 / 0.029586 | 0.022747 / 0.018004 | 0.043321 / 0.043226 | 0.014065 | 0.9453 / 0.9546 |
| `mixed_boundary` | 2 | `R189` | **0.001257 / 0.000991** | 0.033362 / 0.032808 | **0.003361 / 0.002980** | 0.043031 / 0.044630 | **0.001325** | 1.1178 / 1.1260 |
| `mixed_boundary` | 2 | `CONV_ONLY(M_gt)` | 0.001356 / 0.000942 | 0.003967 / 0.001009 | 0.001355 / 0.000930 | 0.007082 / 0.001103 | 0.001031 | 1.0309 / 1.0066 |
| `mixed_boundary` | 2 | `VT_FULLRES` | 0.051083 / 0.039591 | **0.015808 / 0.013158** | 0.033835 / 0.027365 | **0.021285 / 0.021677** | 0.021321 | 0.9727 / 0.9825 |
| `mixed_boundary` | 2 | `VT_vs_CONV(M_gt)` | 0.050900 / 0.039583 | 0.015382 / 0.012963 | 0.033704 / 0.027397 | 0.021415 / 0.021579 | 0.021124 | 0.9435 / 0.9761 |
| `mixed_boundary` | 3 | `R189` | **0.001337 / 0.001075** | 0.051664 / 0.052494 | **0.002043 / 0.001551** | 0.097430 / 0.102671 | **0.001004** | 1.0393 / 1.0412 |
| `mixed_boundary` | 3 | `CONV_ONLY(M_gt)` | 0.001357 / 0.000943 | 0.003962 / 0.000997 | 0.001376 / 0.000937 | 0.007078 / 0.001081 | 0.001050 | 1.0292 / 1.0068 |
| `mixed_boundary` | 3 | `VT_FULLRES` | 0.051161 / 0.039509 | **0.017166 / 0.013547** | 0.035517 / 0.028377 | **0.024909 / 0.026034** | 0.022625 | 0.9552 / 0.9788 |
| `mixed_boundary` | 3 | `VT_vs_CONV(M_gt)` | 0.050978 / 0.039501 | 0.016873 / 0.013363 | 0.035380 / 0.028412 | 0.025300 / 0.025935 | 0.022381 | 0.9281 / 0.9722 |

### Step-2 -> Step-3 Temporal Stability (`|Step3 - Step2|`)

| Sequence | Candidate | `d_fgMAE` | `d_bgMAE` | `d_disoccMAE` | `d_edgeRatio` |
| :--- | :--- | ---: | ---: | ---: | ---: |
| `bg_only` | `R189` / `CONV_ONLY` / `VT_FULLRES` | `0 / 0 / 0` | `0.000001 / 0.000008 / 0.000057` | `0 / 0 / 0` | `0.0000 / 0.0000 / 0.0044` |
| `thin_fg_fast` | `R189` / `CONV_ONLY` / **`VT_FULLRES`** | `0.125577 / 0.000226 /` **`0.003280`** | `0.001264 / 0.000010 / 0.005438` | `0.219695 / 0.000195 /` **`0.013052`** | `0.0129 / 0.0019 / 0.0204` |
| `mixed_boundary` | `R189` / `CONV_ONLY` / **`VT_FULLRES`** | `0.018302 / 0.000005 /` **`0.001358`** | `0.001318 / 0.000022 / 0.001682` | `0.054399 / 0.000003 /` **`0.003624`** | `0.0785 / 0.0017 / 0.0175` |

---

## Phase B — Suite 4: Static `A == B` Identity, HUD/Letterbox RGB Copy & Authentic `R184`/`R114` (`1470×956`)

### 4A. R204 Static `A == B` HUD + Letterbox Pattern

| Candidate | `fullRGB_MAE` | `lumaY_MAE` | `maxChErr` | `lboxLift_mean` | `lboxLift_max` | `hud_MAE` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **`R189`** | **0.000057** | **0.000042** | **0.000239 (`0.06/255`)** | **0.000000** | **0.000000** | **0.000058** |
| `CONV_ONLY` | 0.001395 | 0.000796 | 0.270588 (`69.00/255`) | 0.000243 | 0.129412 | 0.009274 |
| `VT_FULLRES` | 0.001710 | 0.001240 | 0.282353 (`72.00/255`) | 0.001119 | 0.180392 | 0.014256 |
| `VT_FULLRES+RGB_COPY` | 0.001106 | 0.000748 | 0.133333 (`34.00/255`) | **0.000000** | **0.000000** | **0.000000** |

### 4B. R197 Sharp 8 px HUD-Edge Static `A == B`

| Candidate | `fullRGB_MAE` | `lumaY_MAE` | `maxChErr` | `lboxAllMax` | `lboxAllMAE` | `hudEdgeMAE` | `gradMAE` | `gradMaxErr` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **`R189`** | **0.000000** | **0.000000** | **0/255** | **0/255** | **0.000000** | **0.000000** | **0.000000** | **0/255** |
| `CONV_ONLY` | 0.001443 | 0.000865 | 66/255 | 46/255 | 0.000338 | 0.012466 | 0.001345 | 2/255 |
| `VT_FULLRES` | 0.001694 | 0.001213 | 74/255 | 52/255 | 0.001581 | 0.021544 | 0.001347 | 3/255 |
| `VT_FULLRES+RGB_COPY` | 0.001293 | 0.000846 | 52/255 | **0/255** | **0.000000** | **0.000000** | 0.001347 | 3/255 |

### 4C. Authentic `R184` Souls (`164×38` @ `(1273, 838)`) & `R114` `compass_top` (`325×60` @ `(575, 135)`)

| ROI | Candidate | `ov > 0.02` | `edgeRatio` | `maxChErr_vsBlend` | `maeVsBlend` | `maeVsR189` |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| `R184_SOULS` | **`R189`** | **0.00%** | **1.0169** | `0.0607 (15.5/255)` | 0.003193 | 0.000000 |
| `R184_SOULS` | `CONV_ONLY(A)` | 3.48% | 1.0204 | `0.0608 (15.5/255)` | 0.004833 | 0.007636 |
| `R184_SOULS` | `CONV_ONLY(R189)` | 3.29% | 1.0362 | `0.0608 (15.5/255)` | 0.004805 | 0.002635 |
| `R184_SOULS` | `VT_FULLRES` | **12.84%** | **0.8768** | `0.2431 (62.0/255)` | 0.010124 | 0.011590 |
| `R184_SOULS` | `VT_FULLRES+RGB_COPY` | **0.00%** | **0.9921** | `0.0000 (0.0/255)` | 0.000000 | 0.003193 |
| `R114_COMPASS` | **`R189`** | **0.00%** | **0.9597** | `0.1431 (36.5/255)` | 0.004863 | 0.000000 |
| `R114_COMPASS` | `CONV_ONLY(A)` | 5.79% | 0.9531 | `0.1431 (36.5/255)` | 0.006537 | 0.010812 |
| `R114_COMPASS` | `CONV_ONLY(R189)` | 5.68% | 0.9255 | `0.1431 (36.5/255)` | 0.006593 | 0.003620 |
| `R114_COMPASS` | `VT_FULLRES` | **6.88%** | **0.8555** | `0.1353 (34.5/255)` | 0.005142 | 0.007681 |

---

## Phase C — Apples-to-Apples Sync-Boundary Timing & Contention (`1470×956 BGRA -> BGRA`)

- **Boundary:** Identical GPU-resident `BGRA8Unorm` `A, B` (`1470×956`) -> final `BGRA8Unorm` `M` (`1470×956`) `waitUntilCompleted` (`15` warmup + `60` timed frames).
- **Peak GPU Memory Delta (`[device currentAllocatedSize]`):**
  - `R189`: **`+91,340,800 B` (`87.11 MB`)**
  - `VT_FULLRES`: **`+18,432,000 B` (`17.58 MB`)** (**4.96× lower**)
- **Contention Workload:** `2` worker threads dispatching `8680` fragmented `0.376 ms` Metal compute slices (`iters=120`, `512×1024` `float4` elements).

| Condition | Pipeline & Metric | `min` (ms) | `p50` (ms) | `p90` (ms) | `p95` (ms) | `p99` (ms) | `max` (ms) |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Idle** | `R189` `est_gpu` (`GPUEnd - GPUStart`) | 4.692 | **5.045** | 5.553 | 5.658 | 6.363 | 6.363 |
| **Idle** | `R189` `mfx_gpu` (`GPUEnd - GPUStart`) | 3.480 | **3.548** | 4.365 | 4.420 | 4.512 | 4.512 |
| **Idle** | `R189` `outBGRA_gpu` (`RGBA16F -> BGRA8`) | 0.095 | **0.097** | 0.110 | 0.114 | 0.496 | 0.496 |
| **Idle** | `R189` `combined_gpu` | 8.287 | **8.948** | 9.463 | 9.568 | 10.291 | 10.291 |
| **Idle** | `R189` **`wall_e2e`** (`CLOCK_MONOTONIC`) | 9.205 | **10.073** | 10.507 | 10.713 | 11.180 | 11.180 |
| **Idle** | `VT_FULLRES` `convIn_gpu` (`BGRA -> 420v`) | 0.097 | **0.180** | 0.239 | 0.362 | 2.862 | 2.862 |
| **Idle** | `VT_FULLRES` `convOut_gpu` (`420v -> BGRA`) | 0.083 | **0.159** | 0.177 | 0.605 | 2.859 | 2.859 |
| **Idle** | `VT_FULLRES` `convTotal_gpu` | 0.210 | **0.336** | 0.651 | 1.407 | 3.038 | 3.038 |
| **Idle** | `VT_FULLRES` `vtOnly_wall` (ANE) | 7.721 | **7.969** | 8.137 | 8.189 | 8.245 | 8.245 |
| **Idle** | `VT_FULLRES` **`wall_e2e`** (`CLOCK_MONOTONIC`) | 8.625 | **9.148** | 9.736 | 10.117 | 12.038 | 12.038 |
| **Idle** | `VT_FULLRES+HUDCOPY` `convTotal_gpu` | 0.275 | **0.387** | 1.137 | 3.067 | 3.652 | 3.652 |
| **Idle** | `VT_FULLRES+HUDCOPY` **`wall_e2e`** | 8.647 | **9.011** | 9.965 | 11.986 | 12.288 | 12.288 |
| **Contention** | `R189` `est_gpu` (`GPUEnd - GPUStart`) | 5.420 | **10.106** | 12.487 | 12.829 | 14.026 | 14.026 |
| **Contention** | `R189` `mfx_gpu` (`GPUEnd - GPUStart`) | 5.107 | **5.398** | 6.424 | 9.532 | 19.163 | 19.163 |
| **Contention** | `R189` `outBGRA_gpu` (`RGBA16F -> BGRA8`) | 0.313 | **0.377** | 0.392 | 0.695 | 1.379 | 1.379 |
| **Contention** | `R189` `combined_gpu` | 13.189 | **16.520** | 18.951 | 19.782 | 33.001 | 33.001 |
| **Contention** | `R189` **`wall_e2e`** (`CLOCK_MONOTONIC`) | 15.102 | **17.561** | 20.392 | 20.611 | 34.438 | 34.438 |
| **Contention** | `VT_FULLRES` `convIn_gpu` (`BGRA -> 420v`) | 0.133 | **0.168** | 0.176 | 0.179 | 0.605 | 0.605 |
| **Contention** | `VT_FULLRES` `convOut_gpu` (`420v -> BGRA`) | 0.203 | **0.334** | 0.457 | 0.695 | 1.258 | 1.258 |
| **Contention** | `VT_FULLRES` `convTotal_gpu` | 0.373 | **0.502** | 0.651 | 0.912 | 1.400 | 1.400 |
| **Contention** | `VT_FULLRES` `vtOnly_wall` (ANE) | 8.360 | **8.517** | 8.583 | 8.606 | 8.659 | 8.659 |
| **Contention** | `VT_FULLRES` **`wall_e2e`** (`CLOCK_MONOTONIC`) | 9.233 | **9.447** | 10.134 | 10.232 | 11.324 | 11.324 |
| **Contention** | `VT_FULLRES+HUDCOPY` `convTotal_gpu` | 0.586 | **0.692** | 1.112 | 1.562 | 1.632 | 1.632 |
| **Contention** | `VT_FULLRES+HUDCOPY` **`wall_e2e`** | 9.461 | **9.689** | 10.386 | 10.589 | 10.964 | 10.964 |
