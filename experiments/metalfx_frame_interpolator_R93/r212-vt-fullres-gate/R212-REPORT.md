# FG-Metal — R212 Report: Strictly Offline Quality-Decomposition & Sync-Boundary Gate for Full-Resolution `1472x960` Native `arm64` `VTFrameProcessor`

## 1. Executive Summary & Route Decision
- **Decision:** **`ROUTE_B_FULLRES_VT_QUALITY_REJECTED`** (independently approved: **`APPROVED_ROUTE_B`**)
- **Conclusion:** Full-resolution `1472x960` native `arm64` `VTLowLatencyFrameInterpolationConfiguration` is **permanently closed** for base M3 (`macOS 27.2.1`), completing total closure of `VTFrameProcessor` on base M3.
- **Why:**
  1. **API Format Lock (`ONLY_420V_SUPPORTED`):** `VTLowLatencyFrameInterpolationConfiguration` accepts **only** `'420v'` (`875704438`). All 13 other candidate formats (`420f`, `BGRA`, `ARGB`, `v308`, `v408`, `r408`, `444v`, `444f`, `x420`, `xf20`, `x422`, `x444`, `RGhA`) fail with `VTFrameProcessorErrorDomain error -19740`.
  2. **Zero Prior Conversion Bug:** R197/R208 `BGRA <-> 420v` shaders and attachments already used exact ITU-R BT.709, exact 8-bit video-range `[16..235]/[16..240]`, centered 2×2 box-average encode / bilinear decode, and exact `1470x956 -> 1472x960` edge-clamp padding/crop (R212 adds explicit `kCVImageBufferChromaLocation_Center` attachments).
  3. **Quality Breakdown Is Inherent to `VTFrameProcessor`, Not `4:2:0` Conversion:**
     - **R205 Slow-Pan (`512x512` `1.0x`):** `VT_FULLRES` Luma error (`maeY = 0.004637–0.004908`) is **~98% pure `VTFrameProcessor` reconstruction error** (`VT_vs_CONV(M_gt)` `maeY = 0.004566–0.004843`), **26×–53× worse** than `R189` (`maeRGB = 0.000118–0.000250`).
     - **R178 `bg_only` Mystery Solved:** R197's `0.051` regression is **99.7% pure `VTFrameProcessor` full-res breakdown/blur** (`bgMAE = 0.061969 / 0.062026`, `bgY = 0.046650`, `edgeRatio = 0.7374` vs. `CONV_ONLY(M_gt)` `bgMAE = 0.001337`, `bgY = 0.000936`).
     - **R176 Combat Foreground (`512x512` `1.0x`):** While `VT_FULLRES` preserves `sword_upper_blade` (`0.903 / 0.920`, `1` peak) and reduces `tarnished_helmet` peaks (`3 -> 2`), it blurs `tarnished_shoulders` (`0.747 / 0.708` vs `R189 = 0.781 / 0.787`) and `tarnished_torso_tabard` (`0.738 / 0.680` — **below `linear_blend = 0.751 / 0.750`**), dropping `fgEdgeRatio_Y` to `0.7869 < 0.80`.
     - **HUD / Chroma Bleed:** Known HUD/letterbox boxes restore cleanly via `RGB_COPY` (`R184_SOULS` `ov>0.02 = 0.00%`), but unprotected semi-transparent HUD (`R114 compass_top`) still suffers `6.88%` `ov>0.02` and `edgeRatio = 0.8555` (`R189 = 0.00%`, `0.9597`).
  4. **ANE Contention Win Cannot Rescue Quality:** `VT_FULLRES` holds `9.447 ms` p50 under calibrated GPU contention (`9.689 ms` with HUD copy) vs. `R189`'s `17.561 ms` and uses `4.96x` less GPU memory (`+17.58 MB` vs. `+87.11 MB`), but the quality regressions fail FG-Metal's bar.

## 2. Deliverables
- Format & Conversion Audit: [`R212-FORMAT-AND-CONVERSION-AUDIT.md`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/R212-FORMAT-AND-CONVERSION-AUDIT.md)
- Quality & Contention Evaluation: [`R212-FULLRES-VT-EVALUATION.md`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/R212-FULLRES-VT-EVALUATION.md)
- Independent Read-Only Review: [`R212-INDEPENDENT-REVIEW.md`](file:///Users/nima/Documents/Code/FG-Metal/experiments/metalfx_frame_interpolator_R93/r212-vt-fullres-gate/R212-INDEPENDENT-REVIEW.md)

## 3. Authoritative Machine-Readable Verdict Block

```text
R212_HARNESS = Google Antigravity Desktop
R212_ROOT_MODEL = Gemini 4 Hydrogen Medium
R212_AGENT_MODELS = Agent A: Gemini 4 Hydrogen Medium (Model=inherit); Agent B: Gemini 4 Hydrogen Medium (Model=inherit); Agent C: Gemini 4 Hydrogen Medium (Model=inherit); Agent D: Omitted
R212_MODEL_ASSIGNMENTS_VERIFIED = UNVERIFIED_ALIAS (Model=inherit used for Agents A/B/C; invoke_subagent does not expose a separate runtime model string)
R212_ALL_9_BASELINE_HASHES_UNCHANGED = YES
R212_CLEAN_ROOM_VERIFIED_NO_THIRD_PARTY_COPY = YES
R212_PRODUCTION_CODE_CHANGED = NO
R212_USER_OWNED_CONFIG_CHANGED = NO
R212_LIVE_LAUNCHES_EXECUTED = 0
R212_HIGHBALL_TOUCHED = NO
R212_FREE_DISK_GIB = 57.73
R212_PROBE_ARCH_VERIFIED = arm64_VERIFIED
R212_VT_SUPPORTED_PIXEL_FORMATS = ONLY_420V_SUPPORTED (frameSupportedPixelFormats=['420v' / 0x34323076 / 875704438]; sourcePixelBufferAttributes & destinationPixelBufferAttributes PixelFormatType=875704438; 13 alternate formats 420f/BGRA/ARGB/v308/v408/r408/444v/444f/x420/xf20/x422/x444/RGhA failed with -19740)
R212_R197_R208_CONVERSION_BUG_FOUND = NONE (R197/R208 used exact BT.709 matrix, 8-bit video-range [16..235]/[16..240], centered 2x2 box-avg + bilinear decode, exact 1470x956->1472x960 edge-clamp/crop; R212 added explicit kCVImageBufferChromaLocation_Center attachments)
R212_CONV_ONLY_FLOOR_1470X956 = R204 A==B fullRGB_MAE=0.001443 (0.3680/255) / lumaY_MAE=0.000516 / sharp8px_maxChErr=66/255 (R204_hud=69/255) / lboxAllMax=46/255 (R204 lboxLift_max=0.129412)
R212_R176_1X_SWORD_HELMET_TORSO_VS_R189 = sword_upper_blade vsA_RGB/Y 0.848/0.848 -> CONV_ONLY 0.996/0.999 -> VT_FULLRES 0.903/0.920 (1 peak); helmet peaks 3 -> 2 (vsA 0.898/0.895 -> 0.858/0.839); shoulders 0.781/0.787 -> 0.747/0.708; torso_tabard 0.820/0.822 -> 0.738/0.680 (below linear_blend 0.751/0.750); bgEdgeRatio 0.9604 -> 0.9580
R212_R176_1X_ANTI_BLUR_CHECK = PASS_NO_BLUR_MASKING (fgEdgeRatio_RGB=0.8116; note fgEdgeRatio_Y=0.7869 < 0.80)
R212_DARK_FG_SYNTHETIC_STATUS = NOT_IN_CORPUS
R212_R205_SLOW_PAN_DECOMPOSITION = (+2,0)..(+8,4) R189 fullRGB_MAE=0.000118-0.000250 lumaY_MAE=0.000111-0.000241 chroma_MAE=0.000043-0.000070 edgeRatio=0.9963-1.0007 / CONV_ONLY(M_gt) fullRGB_MAE=0.002192-0.002218 lumaY_MAE=0.001077-0.001079 chroma_MAE=0.001676-0.001695 edgeRatio=0.9628-0.9660 / VT_FULLRES fullRGB_MAE=0.006312-0.006623 lumaY_MAE=0.004637-0.004908 chroma_MAE=0.003028-0.003131 edgeRatio=0.9219-0.9293; net VT_vs_CONV_ONLY lumaY_MAE=0.004566-0.004843 (~98% pure VT error)
R212_R178_BG_ONLY_MYSTERY_ROOT_CAUSE = R189 bgMAE=0.001074/0.001076 (bgY=0.000813) vs CONV_ONLY(M_gt) bgMAE=0.001337/0.001345 (bgY=0.000936/0.000945) vs VT_FULLRES bgMAE=0.061969/0.062026 (bgY=0.046650/0.046608, edgeRatio=0.7374/0.7418); R197 0.051 is 99.7% pure VTFrameProcessor full-res model breakdown/blur on repeating background, not 4:2:0 conversion
R212_R178_R179_THIN_FG_AND_MIXED_STEP2_3 = thin_fg_fast Step2->3 fgMAE 0.1964->0.0709 / bgMAE 0.0020->0.0020 / disoccMAE 0.0973->0.0522 (R189) -> 0.0372->0.0339 / 0.0355->0.0355 / 0.0539->0.0538 (VT_FULLRES); mixed_boundary Step2->3 fgMAE 0.0767->0.0652 / bgMAE 0.0044->0.0044 / disoccMAE 0.0402->0.0405 (R189) -> 0.0612->0.0598 / 0.0228->0.0228 / 0.0407->0.0394 (VT_FULLRES)
R212_HUD_RGB_RESTORE_NEGATIVE_CONTROL = R204/R197 raw VT_FULLRES maxChErr=72-74/255 hud_MAE=0.014256 -> RGB_RESTORED maxChErr=0/255 hud_MAE=0.000000 on protected boxes (unprotected=34/255) vs R189 maxChErr=0.06/255 hud_MAE=0.000058; R184_SOULS ov>0.02 12.84%->0.00% edgeRatio 0.8768->0.9921 (R189 0.00% 1.0169); R114_COMPASS unprotected ov>0.02 6.88% edgeRatio 0.8555 (R189 0.00% 0.9597)
R212_IDLE_BGRA_TO_BGRA_MS = R189 (est_gpu p50=5.045/p95=5.658/p99=6.363, mfx_gpu p50=3.548/p95=4.420/p99=4.512, outBGRA_gpu p50=0.097, combined_gpu p50=8.948/p95=9.568/p99=10.291, Wall E2E p50=10.073/p95=10.713/p99=11.180) vs VT_FULLRES (conv+out_gpu p50=0.336/p95=1.407/p99=3.038, VT-only_wall p50=7.969/p95=8.189/p99=8.245, Wall E2E p50=9.148/p95=10.117/p99=12.038; HUD_COPY Wall E2E p50=9.011/p95=11.986/p99=12.288)
R212_CALIBRATED_CONTENDED_BGRA_TO_BGRA_MS = MTLFX_calib_scale=1.52x-1.86x_E2E (2 workers, 8680x0.376ms slices); R189 (est_gpu p50=10.106/p95=12.829/p99=14.026, mfx_gpu p50=5.398/p95=9.532/p99=19.163, combined_gpu p50=16.520/p95=19.782/p99=33.001, Wall E2E p50=17.561/p95=20.611/p99=34.438) vs VT_FULLRES (conv+out_gpu p50=0.502/p95=0.912/p99=1.400, VT-only_wall p50=8.517/p95=8.606/p99=8.659, Wall E2E p50=9.447/p95=10.232/p99=11.324; HUD_COPY Wall E2E p50=9.689/p95=10.589/p99=10.964)
R212_VT_FULLRES_GPU_MEMORY_DELTA_MIB = 17.58 (vs R189 87.11 MiB)
R212_ROUTE_DECISION = ROUTE_B_FULLRES_VT_QUALITY_REJECTED
R212_INDEPENDENT_REVIEW = APPROVED_ROUTE_B
R212_PREFERRED_INTERNAL_CANDIDATE = R189
R212_PREVIOUS_VALIDATED_CANDIDATE = R185
R212_ROLLBACK_CANDIDATE = R172
ALPHA_EXTERNAL_TEST_GATE = HOLD_FOR_FREEZE_ROOT_CAUSE
NEXT_HIGHEST_VALUE_ACTION = Close D-021 (VTFrameProcessor on base M3) in DECISIONS.md and focus R213 on R189 freeze root-cause forensics under ALPHA_EXTERNAL_TEST_GATE = HOLD_FOR_FREEZE_ROOT_CAUSE.
```
