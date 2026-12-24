#!/usr/bin/env python3
"""Compare two 8-bit RGB P6 PPM images with NumPy metrics."""

from __future__ import annotations

import argparse
import json
import math
from pathlib import Path

import numpy as np

from artifact_io import atomic_output, output_path
from ppm_utils import read_ppm


def global_errors(reference: np.ndarray, candidate: np.ndarray) -> dict[str, float | None]:
    if reference.shape != candidate.shape or not reference.size:
        raise ValueError("images must have matching nonempty shapes")
    # Widen before subtracting unsigned channels. Accumulate squares in
    # float64 without a second image-sized array of squared differences.
    dtype = np.int16 if reference.dtype == candidate.dtype == np.uint8 else np.float64
    delta = np.subtract(reference, candidate, dtype=dtype).ravel()
    np.abs(delta, out=delta)
    mse = float(np.einsum("i,i->", delta, delta, dtype=np.float64)) / delta.size
    psnr = None if mse == 0.0 else 20.0 * math.log10(255.0 / math.sqrt(mse))
    return {
        "mae_8bit": float(np.mean(delta)),
        "p95_abs_error_8bit": float(np.percentile(delta, 95.0, method="linear")),
        "max_abs_error_8bit": float(np.max(delta)),
        "psnr_db": psnr,
    }


def ssim_wang_11x11(reference: np.ndarray, candidate: np.ndarray) -> float:
    """Wang-style SSIM with an 11x11, sigma=1.5 Gaussian window, valid region."""
    if reference.shape != candidate.shape or reference.ndim < 2 or not reference.size:
        raise ValueError("SSIM requires matching nonempty images")
    if reference.shape[0] < 11 or reference.shape[1] < 11:
        raise ValueError("SSIM requires images at least 11x11")
    coordinates = np.arange(-5, 6, dtype=np.float64)
    one_d = np.exp(-(coordinates * coordinates) / (2.0 * 1.5 * 1.5))
    one_d /= np.sum(one_d)

    # Apply the separable Gaussian to each moment in two 1-D passes.
    # The original broadcast materialized 121 doubles per channel per window.
    def smooth(values: np.ndarray) -> np.ndarray:
        windows = np.lib.stride_tricks.sliding_window_view
        horizontal = np.vecdot(windows(values, 11, axis=1), one_d)
        return np.vecdot(windows(horizontal, 11, axis=0), one_d)

    c1 = (0.01 * 255.0) ** 2
    c2 = (0.03 * 255.0) ** 2
    total = 0.0
    count = 0
    # Include the last ten rows again for windows crossing stripe boundaries.
    stripe_rows = 64
    overlap = one_d.size - 1
    for top in range(0, reference.shape[0] - overlap, stripe_rows):
        stop = top + stripe_rows + overlap
        x = reference[top:stop].astype(np.float64)
        y = candidate[top:stop].astype(np.float64)
        mx, my = smooth(x), smooth(y)
        vx = smooth(x * x) - mx * mx
        vy = smooth(y * y) - my * my
        cov = smooth(x * y) - mx * my
        numerator = (2.0 * mx * my + c1) * (2.0 * cov + c2)
        denominator = (mx * mx + my * my + c1) * (vx + vy + c2)
        total += float(np.sum(numerator / denominator))
        count += numerator.size
    return total / count


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference", type=Path, help="official PyTorch reference PPM")
    parser.add_argument("candidate", type=Path, help="Metal host output PPM")
    parser.add_argument("--json-out", type=Path, help="optional path to write the metric JSON")
    args = parser.parse_args()

    try:
        if args.json_out is not None:
            args.json_out = output_path(args.json_out)
        if args.json_out is not None and args.json_out.exists() and any(
            args.json_out.samefile(path) for path in (args.reference, args.candidate)
        ):
            raise ValueError("metric output must not overwrite an input")
        reference_width, reference_height, reference_raw = read_ppm(args.reference)
        candidate_width, candidate_height, candidate_raw = read_ppm(args.candidate)
        if (reference_width, reference_height) != (candidate_width, candidate_height):
            raise ValueError(
                f"image dimensions differ: reference={reference_width}x{reference_height}, "
                f"candidate={candidate_width}x{candidate_height}"
            )
        shape = (reference_height, reference_width, 3)
        reference = np.frombuffer(reference_raw, dtype=np.uint8).reshape(shape)
        candidate = np.frombuffer(candidate_raw, dtype=np.uint8).reshape(shape)
        metrics = global_errors(reference, candidate)
        metrics["ssim_wang_11x11_gaussian_sigma_1_5"] = ssim_wang_11x11(reference, candidate)
        result = {
            "reference": str(args.reference),
            "candidate": str(args.candidate),
            "width": reference_width,
            "height": reference_height,
            "channels": 3,
            "metrics": metrics,
            "metric_definition": {
                "mae_p95_max": "absolute error over all 8-bit RGB channel samples; p95 uses NumPy linear percentile",
                "psnr": "20*log10(255/sqrt(MSE)); MSE over all RGB samples; null means identical images and infinite PSNR",
                "ssim": "channel-averaged Wang-style SSIM; 11x11 sigma-1.5 Gaussian, valid windows, population moments, C1=(0.01*255)^2, C2=(0.03*255)^2",
            },
        }
        document = json.dumps(result, indent=2, sort_keys=True, allow_nan=False)
        if args.json_out is not None:
            with atomic_output(args.json_out) as output:
                output.write((document + "\n").encode("utf-8"))
        print(document)
        return 0
    except (OSError, ValueError) as exc:
        parser.error(str(exc))
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
