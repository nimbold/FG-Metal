#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Portable universal launcher for FG-Metal with Highball, CrossOver, Whisky,
# Sikarugir, or standalone Wine / GPTK 4 (Metal 3 & Metal 4).
#
# Usage:
#   ./fgmetal-launch.sh [options] -- <command> [args...]
#
# Options:
#   --dylib PATH         Path to libfgmetal_inject.dylib (auto-detected if omitted)
#   --low-latency MODE   off | on | boost
#   --overlay            Enable minimal GPU corner status pill
#   --zsad               Enable illumination-invariant ZSAD optical flow
#   --fps-cap HZ         Explicit source FPS cap (0 = auto VRR cap)
#   --no-metal4          Force Metal 3 path instead of Metal 4
#   --target NAME        Only attach to process matching substring NAME
#   --log PATH           Append diagnostic log lines to PATH

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/../.." && pwd)"

DYLIB="${FGMETAL_DYLIB:-}"
need_arg() {
  if [[ $2 -lt 2 || "$3" == "--" ]]; then
    echo "Error: option '$1' requires an argument." >&2
    exit 2
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dylib)       need_arg "$1" $# "${2:-}"; DYLIB="$2"; shift 2 ;;
    --low-latency) need_arg "$1" $# "${2:-}"; export FGMETAL_LOW_LATENCY="$2"; shift 2 ;;
    --overlay)     export FGMETAL_HUD_OVERLAY="1"; shift ;;
    --zsad)        export FGMETAL_ZSAD="1"; shift ;;
    --fps-cap)     need_arg "$1" $# "${2:-}"; export FGMETAL_FPS_CAP="$2"; shift 2 ;;
    --no-metal4)   export FGMETAL_METAL4="0"; shift ;;
    --target)      need_arg "$1" $# "${2:-}"; export FGMETAL_TARGET_PROCESS="$2"; shift 2 ;;
    --log)         need_arg "$1" $# "${2:-}"; export FGMETAL_LOG_PATH="$2"; shift 2 ;;
    --) shift; break ;;
    -h|--help)
      sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    -*)
      echo "Error: unknown option '$1'. Use '--' before the target command." >&2
      exit 2
      ;;
    *) break ;;
  esac
done

if [[ $# -eq 0 ]]; then
  echo "Usage: $0 [options] -- <game/wrapper command> [args...]" >&2
  exit 2
fi

if [[ -z "${DYLIB}" ]]; then
  for candidate in \
    "${SCRIPT_DIR}/libfgmetal_inject.dylib" \
    "${REPO_ROOT}/build/universal/adapters/metal-inject/libfgmetal_inject.dylib" \
    "${REPO_ROOT}/build/release/adapters/metal-inject/libfgmetal_inject.dylib" \
    "${REPO_ROOT}/build/preview/adapters/metal-inject/libfgmetal_inject.dylib"; do
    if [[ -f "${candidate}" ]]; then
      DYLIB="${candidate}"
      break
    fi
  done
fi

if [[ -z "${DYLIB}" || ! -f "${DYLIB}" ]]; then
  echo "Error: libfgmetal_inject.dylib not found. Build FG-Metal first or pass --dylib <path>." >&2
  exit 1
fi
# Canonicalize to an absolute path so child processes that chdir() still locate the dylib.
DYLIB="$(cd -- "$(dirname -- "${DYLIB}")" && pwd)/$(basename -- "${DYLIB}")"

if [[ -n "${DYLD_INSERT_LIBRARIES:-}" ]]; then
  case ":${DYLD_INSERT_LIBRARIES}:" in
    *":${DYLIB}:"*) ;;
    *) export DYLD_INSERT_LIBRARIES="${DYLIB}:${DYLD_INSERT_LIBRARIES}" ;;
  esac
else
  export DYLD_INSERT_LIBRARIES="${DYLIB}"
fi

exec -- "$@"
