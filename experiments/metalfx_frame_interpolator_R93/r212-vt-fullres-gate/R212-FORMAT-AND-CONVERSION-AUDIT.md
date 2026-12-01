# FG-Metal R212 — Phase A: VT Pixel-Format & BGRA↔420v Conversion Audit

- **Host / OS**: Apple M3 (`arm64`), `macOS 27.2.1` (Build `26B131`), Apple clang `21.0.0` (`arm64-apple-darwin27.2.0`)
- **Scope**: Clean-room `arm64` programmatic format query for `VTLowLatencyFrameInterpolationConfiguration`, read-only audit of R197 & R208 `BGRA <-> 420v` conversion shaders/attachments, and isolated `CONV_ONLY` vs `VT_FULLRES` (`A == B` static identity) verification.

---

## 1. Programmatic Supported-Format Query (`r212_format_query`)

- **Source**: `r212_format_query.mm`
- **Binary**: `r212_format_query` (`Mach-O 64-bit executable arm64`, verified via `file` and `lipo -info`)

### Verdict: **`ONLY_420V_SUPPORTED`**

`VTLowLatencyFrameInterpolationConfiguration` reports `VT_LLFI_SUPPORTED=1`, `MAX_DIM_1X=1920`, `MAX_PIXELS_1X=2073600`. Across `1472x960`, `1470x956`, and `512x512`, `frameSupportedPixelFormats` contains **only** `'420v'` (`kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`, `0x34323076` / `875704438`).

### Raw Attribute Dumps

```text
=== CONFIG 1472x960: OK ===
frameSupportedPixelFormats (count=1):
  - '420v' (0x34323076 / 875704438)
sourcePixelBufferAttributes:
{
    ExtendedPixelsBottom = 0;
    ExtendedPixelsRight = 0;
    Height = 960;
    IOSurfaceProperties =     {
    };
    PixelFormatType = 875704438;
    Width = 1472;
}
destinationPixelBufferAttributes:
{
    ExtendedPixelsBottom = 0;
    ExtendedPixelsRight = 0;
    Height = 960;
    IOSurfaceProperties =     {
    };
    PixelFormatType = 875704438;
    Width = 1472;
}

=== CONFIG 1470x956: OK ===
frameSupportedPixelFormats (count=1):
  - '420v' (0x34323076 / 875704438)
sourcePixelBufferAttributes:
{
    ExtendedPixelsBottom = 4;
    ExtendedPixelsRight = 2;
    Height = 956;
    IOSurfaceProperties =     {
    };
    PixelFormatType = 875704438;
    Width = 1470;
}
destinationPixelBufferAttributes:
{
    ExtendedPixelsBottom = 4;
    ExtendedPixelsRight = 2;
    Height = 956;
    IOSurfaceProperties =     {
    };
    PixelFormatType = 875704438;
    Width = 1470;
}
```

### Candidate Format Probe (`VTFrameProcessor` at `1472x960`)

Every candidate pixel format was checked against `frameSupportedPixelFormats`, `sourcePixelBufferAttributes`, `destinationPixelBufferAttributes`, and by executing `VTFrameProcessor` (`startSessionWithConfiguration:` + `processWithParameters:error:`):

| Format | In Supported / Src / Dst | `processWithParameters:error:` | Error |
| :--- | :---: | :---: | :--- |
| `420v` (`kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`) | `1 / 1 / 1` | **PASS (`1`)** | `none` |
| `420f` (`kCVPixelFormatType_420YpCbCr8BiPlanarFullRange`) | `0 / 0 / 0` | FAIL (`0`) | `VTFrameProcessorErrorDomain error -19740` |
| `BGRA` (`kCVPixelFormatType_32BGRA`) | `0 / 0 / 0` | FAIL (`0`) | `VTFrameProcessorErrorDomain error -19740` |
| `ARGB` (`kCVPixelFormatType_32ARGB`) | `0 / 0 / 0` | FAIL (`0`) | `VTFrameProcessorErrorDomain error -19740` |
| `v308` (`kCVPixelFormatType_444YpCbCr8`) | `0 / 0 / 0` | FAIL (`0`) | `VTFrameProcessorErrorDomain error -19740` |
| `v408` (`kCVPixelFormatType_4444YpCbCrA8`) | `0 / 0 / 0` | FAIL (`0`) | `VTFrameProcessorErrorDomain error -19740` |
| `r408` (`kCVPixelFormatType_4444YpCbCrA8R`) | `0 / 0 / 0` | FAIL (`0`) | `VTFrameProcessorErrorDomain error -19740` |
| `444v` (`kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange`) | `0 / 0 / 0` | FAIL (`0`) | `VTFrameProcessorErrorDomain error -19740` |
| `444f` (`kCVPixelFormatType_444YpCbCr8BiPlanarFullRange`) | `0 / 0 / 0` | FAIL (`0`) | `VTFrameProcessorErrorDomain error -19740` |
| `x420` (`kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange`) | `0 / 0 / 0` | FAIL (`0`) | `VTFrameProcessorErrorDomain error -19740` |
| `xf20` (`kCVPixelFormatType_420YpCbCr10BiPlanarFullRange`) | `0 / 0 / 0` | FAIL (`0`) | `VTFrameProcessorErrorDomain error -19740` |
| `x422` (`kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange`) | `0 / 0 / 0` | FAIL (`0`) | `VTFrameProcessorErrorDomain error -19740` |
| `x444` (`kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange`) | `0 / 0 / 0` | FAIL (`0`) | `VTFrameProcessorErrorDomain error -19740` |
| `RGhA` (`kCVPixelFormatType_64RGBAHalf`) | `0 / 0 / 0` | FAIL (`0`) | `VTFrameProcessorErrorDomain error -19740` |

---

## 2. Read-Only Audit of R197 & R208 `BGRA <-> 420v` Shaders & Attachments

Audited files:
- `r197-backend-probe/arm64-vt-llfi/vt_llfi_gate1_color.m` & `vt_llfi_gate2_quality.m`
- `r208-arm64-vt720-probe/r208_vt720_probe_arm64.mm` & `r208_phaseb_vt720.mm`

### Audit Findings

1. **Color Matrix (BT.709 vs BT.601)**: **NO MISMATCH / CLEAN**
   - Both R197 and R208 Metal shaders implement exact ITU-R BT.709 coefficients:
     - Encode: `y_full = 0.2126*r + 0.7152*g + 0.0722*b`, `cb_full = (b - y_full) / 1.8556`, `cr_full = (r - y_full) / 1.5748`.
     - Decode: `r = y + 1.5748*cr`, `g = y - 0.18732427*cb - 0.46812427*cr`, `b = y + 1.8556*cb`.
   - Both R197 and R208 `make420vPixelBuffer` set `CVBufferSetAttachment` with `kCVImageBufferColorPrimaries_ITU_R_709_2`, `kCVImageBufferTransferFunction_ITU_R_709_2`, and `kCVImageBufferYCbCrMatrix_ITU_R_709_2` (`kCVAttachmentMode_ShouldPropagate`).

2. **Video-Range Scaling**: **EXACT / CLEAN**
   - Encode: `y_vid = (16 + 219 * y_full) / 255` clamped `[16/255, 235/255]`; `cb_vid, cr_vid = (128 + 224 * cb/cr_full) / 255` clamped `[16/255, 240/255]`.
   - Decode: `y = (ycc.x * 255 - 16) / 219`, `cb = (ycc.y * 255 - 128) / 224`, `cr = (ycc.z * 255 - 128) / 224`.

3. **4:2:0 Chroma Siting**: **CENTERED & MATCHED BETWEEN ENCODE/DECODE (minor attachment omission)**
   - Encode (`bgra8To420v` in R197; `bgra8DownsampleTo420v` in R208): computes a 2x2 box average (`cbcrSum * 0.25f`) per `gid` (`2x2` luma block), placing chroma at the center `(x0 + 1.0, y0 + 1.0)` of each 2x2 block.
   - Decode (`ycbcr420vToBgra8` in R197; `ycbcr420vBicubicToBgra8` / `ycbcr420vToNativeBgra8` in R208): samples `srcUV` (`padW/2 x padH/2`) with `filter::linear, address::clamp_to_edge` at `(float2(gid) + 0.5f) / float2(padW, padH)`, which aligns with centered chroma siting.
   - **Minor omission**: Neither R197 nor R208 set `kCVImageBufferChromaLocationTopFieldKey` / `kCVImageBufferChromaLocationBottomFieldKey` to `kCVImageBufferChromaLocation_Center`. (`r212_vt_probe_cli.mm` explicitly sets both.)

4. **Padding & Crop (`1470x956 -> 1472x960`)**: **EXACT / CLEAN**
   - Encode clamps source coordinates via `min(px, srcW - 1u)` and `min(py, srcH - 1u)` when writing `1472x960` luma (`dstY`) and `736x480` chroma (`dstUV`).
   - Decode dispatches over `srcW x srcH` (`1470x956`), reading `srcY.read(gid)` and sampling `srcUV` at `(float2(gid) + 0.5f) / float2(padW, padH)`. No coordinate shift or crop bug exists.

**Summary**: R197 and R208 had **no** BT.709/BT.601 matrix bug, **no** video-range scaling bug, **no** 4:2:0 encode/decode siting mismatch, and **no** `1470x956 -> 1472x960` padding/crop bug.

---

## 3. Isolated `arm64` `CONV_ONLY` vs `VT_FULLRES` (`A == B`) Probe

### Artifacts in `r212-vt-fullres-gate/`
- `r212_vt_probe.h` — Shared parameter & quality-metric structs
- `r212_color_conv.metal` — Standalone BT.709 video-range `bgra8To420v` & `ycbcr420vToBgra8` Metal compute shaders
- `r212_vt_probe_cli.mm` / `r212_vt_probe_cli` (`Mach-O 64-bit executable arm64`) — Reusable CLI runner (`--mode conv_only|vt_fullres|both --src-w <W> --src-h <H> --vt-w <VW> --vt-h <VH>`)
- `r212_format_query.mm` / `r212_format_query` (`Mach-O 64-bit executable arm64`) — Format capability & `VTFrameProcessor` probe

### Verification Results (`A == B` Static Identity)

| Mode | Resolution | `PSNR_RGB` | `PSNR_Y` | `MAE_RGB` | `MAX_ABS` | `LB_MAE` | `HUD_MAE` | `HUD_MAX` | `ms` |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `CONV_ONLY` | `1470x956 -> 1472x960` | `44.83 dB` | `55.21 dB` | `0.3680` | `66.0` | `0.0862` | `3.1789` | `66.0` | `3.022` |
| `VT_FULLRES_A_EQ_B` | `1470x956 -> 1472x960` | `42.61 dB` | `44.67 dB` | `0.4320` | `74.0` | `0.4032` | `5.4936` | `74.0` | `13.415` |
| `CONV_ONLY` | `512x512 -> 512x512` | `39.84 dB` | `54.61 dB` | `0.4867` | `68.0` | `0.0770` | `3.4210` | `68.0` | `1.978` |
| `VT_FULLRES_A_EQ_B` | `512x512 -> 512x512` | `31.96 dB` | `35.16 dB` | `1.8393` | `143.0` | `0.5764` | `16.8462` | `143.0` | `2.356` |
