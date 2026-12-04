#!/bin/sh
# R146: build and run the focused R136 readback-gating regression. The test
# imports the production observer, so the real writer, encoder and status
# object are exercised against fake Metal objects only at the API boundary.
set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/../../.." && pwd)"
R93_DIR="$ROOT/experiments/metalfx_frame_interpolator_R93"
OUT_DIR="${FGMETAL_R136_TEST_BUILD_DIR:-$R93_DIR/r146-evidence/dev-build/r136-readback-test}"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
SOURCE_DIR="$OUT_DIR/source"
EVIDENCE_DIR="$OUT_DIR/evidence"

mkdir -p "$OUT_DIR" "$SOURCE_DIR" "$EVIDENCE_DIR"

cp "$SCRIPT_DIR/r136_capture_readback_test.m" "$SOURCE_DIR/"
cp "$SCRIPT_DIR/observer-title-inprocess-r127.m" "$SOURCE_DIR/"
cp "$SCRIPT_DIR/R123DisplayPump.h" "$SOURCE_DIR/"
cp "$SCRIPT_DIR/R123DisplayPump.m" "$SOURCE_DIR/"
cp "$SCRIPT_DIR/R127LatencyStats.h" "$SOURCE_DIR/"
cp "$SCRIPT_DIR/R127SourceAck.h" "$SOURCE_DIR/"
cp "$SCRIPT_DIR/R127SourceOwnership.h" "$SOURCE_DIR/"
cp "$R93_DIR/r116_gate_kernels.h" "$SOURCE_DIR/"
cp "$R93_DIR/MetalFXFrameInterpolationProvider.h" "$SOURCE_DIR/"
cp "$R93_DIR/MetalFXFrameInterpolationProvider.m" "$SOURCE_DIR/"
shasum -a 256 "$SOURCE_DIR"/* > "$OUT_DIR/source-sha256.txt"
git -C "$ROOT" rev-parse HEAD > "$OUT_DIR/source-commit.txt"

xcrun --sdk macosx clang \
  -fobjc-arc -arch arm64 \
  -isysroot "$SDK" -mmacosx-version-min=26.0 \
  -Wall -Wextra -Wno-unused-parameter -Wno-unused-function \
  -I "$SOURCE_DIR" \
  -framework Foundation -framework Metal -framework MetalFX -framework QuartzCore -framework CoreGraphics -framework ImageIO \
  "$SOURCE_DIR/r136_capture_readback_test.m" \
  "$SOURCE_DIR/R123DisplayPump.m" \
  "$SOURCE_DIR/MetalFXFrameInterpolationProvider.m" \
  -o "$OUT_DIR/r136_capture_readback_test"

FGMETAL_EVIDENCE_DIR="$EVIDENCE_DIR" \
FGMETAL_R136_MISS_CAPTURE=1 \
FGMETAL_R136_MISS_CAPTURE_LIMIT=64 \
  "$OUT_DIR/r136_capture_readback_test"
