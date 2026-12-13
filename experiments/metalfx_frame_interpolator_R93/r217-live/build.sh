#!/bin/sh
# Build and test the same x86_64 library that the Highball helper will select.
set -eu
here="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
root="$(CDPATH= cd -- "$here/../../.." && pwd)"
build="$root/build/r217"
cmake -S "$root" -B "$build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=x86_64 -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 \
  -DFRAMEGEN_BUILD_METAL=ON -DFRAMEGEN_BUILD_TEST_METAL=OFF \
  -DFRAMEGEN_BUILD_R217=ON -DFRAMEGEN_BUILD_TESTS=ON
python3 "$here/candidate.py" package
