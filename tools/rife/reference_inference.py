#!/usr/bin/env python3
"""Run the official Practical-RIFE v4.26 CPU reference on a PPM frame pair."""

from __future__ import annotations

import argparse
import builtins
import sys
import types
from pathlib import Path

import numpy as np
import torch

from convert_checkpoint import (
    ConversionError,
    EXPECTED_CHECKPOINT_SHA256,
    load_state_dict,
    read_verified,
    validate_and_convert,
)
from artifact_io import output_path
from ppm_utils import read_ppm, write_ppm


MODEL_VERSION = "4.26"
UPSTREAM_COMMIT = "ec6aba965312eb9fd08301436145c8ac47ec545a"
WARPPLAYER_COMMIT = "bbfd2ea90910789a860ea3e2b32a240cd577b75e"
EXPECTED_IFNET_SHA256 = "655b4c772b037967b86c2dd31c8fa3b5323b79dd9a0e0088708d89149bbc8a32"
EXPECTED_WARPLAYER_SHA256 = "feb3af9475b724749b023d1913c3b135431eff13d0045b8efb472a699058385f"


def default_paths() -> dict[str, Path]:
    root = Path(__file__).resolve().parents[2]
    local = root / "models" / "local" / "rife-v4.26"
    fixture = root / "tests" / "fixtures" / "rife-v4.26"
    return {
        "checkpoint": local / "upstream" / "flownet.pkl",
        "ifnet": local / "upstream" / "IFNet_HDv3.py",
        "warplayer": local / "reference" / "model" / "warplayer.py",
        "frame_a": fixture / "frame_a.ppm",
        "frame_b": fixture / "frame_b.ppm",
        "out": local / "reference-output.ppm",
    }


def load_official_ifnet(ifnet_path: Path, warplayer_path: Path):
    # Compile only the verified snapshots. A path-based import can reopen
    # changed files, use cached bytecode, or reuse an unrelated model package.
    ifnet = read_verified(ifnet_path, EXPECTED_IFNET_SHA256, 6433)
    warp = read_verified(warplayer_path, EXPECTED_WARPLAYER_SHA256, 1209)
    warplayer = types.ModuleType("model.warplayer")
    exec(compile(warp, str(warplayer_path), "exec", dont_inherit=True), vars(warplayer))

    # Bind the pinned module only for IFNet's "from model.warplayer import warp".
    # Never change sys.modules or the process-wide import hook.
    def import_for_ifnet(name, globals=None, locals=None, fromlist=(), level=0):
        if name == "model.warplayer" and level == 0:
            return warplayer
        return builtins.__import__(name, globals, locals, fromlist, level)

    module = types.ModuleType("rife_v426_official_ifnet")
    module.__builtins__ = {**vars(builtins), "__import__": import_for_ifnet}
    exec(compile(ifnet, str(ifnet_path), "exec", dont_inherit=True), vars(module))
    module.device = torch.device("cpu")
    return module.IFNet


def ppm_tensor(width: int, height: int, raw: bytes) -> torch.Tensor:
    image = np.frombuffer(raw, dtype=np.uint8).reshape(height, width, 3).copy()
    tensor = torch.from_numpy(image).permute(2, 0, 1).unsqueeze(0).to(dtype=torch.float32).div_(255.0)
    pad_right = (-width) % 64
    pad_bottom = (-height) % 64
    if pad_right or pad_bottom:
        tensor = torch.nn.functional.pad(
            tensor, (0, pad_right, 0, pad_bottom), mode="replicate")
    return tensor


def main() -> int:
    paths = default_paths()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkpoint", type=Path, default=paths["checkpoint"])
    parser.add_argument("--ifnet", type=Path, default=paths["ifnet"])
    parser.add_argument("--warplayer", type=Path, default=paths["warplayer"])
    parser.add_argument("--frame-a", type=Path, default=paths["frame_a"])
    parser.add_argument("--frame-b", type=Path, default=paths["frame_b"])
    parser.add_argument("--out", type=Path, default=paths["out"])
    args = parser.parse_args()

    try:
        args.out = output_path(args.out)
        inputs = (args.checkpoint, args.ifnet, args.warplayer, args.frame_a, args.frame_b)
        if args.out.exists() and any(args.out.samefile(path) for path in inputs):
            raise ValueError("reference output must not overwrite an input")
        raw_state = load_state_dict(args.checkpoint)
        # Shares the converter's exact allowlist and shape checks; this safely
        # verifies all 158 inference tensors and all 40 known excluded tensors.
        tensors, excluded_keys = validate_and_convert(raw_state)
        inference_state = {name: torch.from_numpy(array) for name, array in tensors}

        torch.set_num_threads(1)
        torch.use_deterministic_algorithms(True)
        IFNet = load_official_ifnet(args.ifnet, args.warplayer)
        # The validated state already owns CPU tensors. Skip random parameter
        # initialization and the second copy of every convolution weight.
        with torch.device("meta"):
            model = IFNet()
        model.load_state_dict(inference_state, strict=True, assign=True)
        model.eval()

        width0, height0, raw0 = read_ppm(args.frame_a)
        width1, height1, raw1 = read_ppm(args.frame_b)
        if (width0, height0) != (width1, height1):
            raise ValueError("reference input frame dimensions must match")
        img0 = ppm_tensor(width0, height0, raw0)
        img1 = ppm_tensor(width1, height1, raw1)
        with torch.inference_mode():
            _, _, merged = model(
                torch.cat((img0, img1), dim=1),
                timestep=0.5,
                scale_list=[16, 8, 4, 2, 1],
            )
            result = merged[-1][0, :, :height0, :width0]
            result = result.clamp(0.0, 1.0).mul(255.0).round().to(torch.uint8)
            rgb = result.permute(1, 2, 0).contiguous().numpy().tobytes()

        output_sha = write_ppm(args.out, width0, height0, rgb)
        print(f"wrote {args.out} ({width0}x{height0}, Practical-RIFE v{MODEL_VERSION}, t=0.5, stages=5, CPU)")
        print(f"checkpoint_sha256={EXPECTED_CHECKPOINT_SHA256}")
        print(f"ifnet_sha256={EXPECTED_IFNET_SHA256}")
        print(f"warplayer_sha256={EXPECTED_WARPLAYER_SHA256} (upstream {WARPPLAYER_COMMIT})")
        print(f"excluded_training_tensors={len(excluded_keys)}")
        print(f"output_sha256={output_sha}")
        print(f"torch_version={torch.__version__} numpy_version={np.__version__}")
        return 0
    except (ConversionError, OSError, RuntimeError, ValueError, KeyError) as exc:
        print(f"reference_inference: error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
