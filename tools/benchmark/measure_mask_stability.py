#!/usr/bin/env python3
"""Measure raw and stabilized HUD-mask changes over a synthetic source timeline."""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import tempfile
from typing import Any

if __package__:
    from . import bench
else:
    import bench


def parse_ppm(path: pathlib.Path, width: int, height: int) -> bytes:
    w, h, pixels = bench.read_image(path, width, height)
    if (w, h) != (width, height):
        raise ValueError(f"unexpected PPM dimensions: {path}")
    return pixels


def prepare_inputs(root: pathlib.Path, manifest: dict[str, Any], indices: list[int],
                   directory: pathlib.Path) -> tuple[list[pathlib.Path], list[bytes]]:
    """Stage the same validated inputs for both views without executing providers."""
    read = bench.corpus_reader(root)
    width = bench._positive_int(manifest["width"], "width")
    height = bench._positive_int(manifest["height"], "height")
    frames = {frame["index"]: frame for frame in manifest["frames"]}
    if len(frames) != len(manifest["frames"]) or any(
            type(frame["timestamp_ns"]) is not int or not 0 <= frame["timestamp_ns"] <= bench.MAX_TIMESTAMP_NS
            for frame in frames.values()):
        raise ValueError("invalid frame indices or timestamps")
    paths, masks = [], []
    for index in indices:
        path, data = read(frames[index]["path"], width * height * 3 + bench.NETPBM_HEADER_LIMIT_BYTES, "image")
        w, h, rgb = bench._parse_netpbm(data, path, b"P6", 3)
        if (w, h) != (width, height):
            raise ValueError(f"unexpected dimensions: {path}")
        staged = directory / f"input-{index}.ppm"
        bench._write_ppm(staged, w, h, rgb)
        paths.append(staged)
    for left, right in zip(indices, indices[1:]):
        midpoint, remainder = divmod(left + right, 2)
        if remainder or midpoint not in frames:
            raise ValueError(f"source pair {left},{right} has no exact midpoint HUD mask")
        path, data = read(frames[midpoint]["masks"]["hud"], width * height + bench.NETPBM_HEADER_LIMIT_BYTES, "hud")
        masks.append(bench._validate_mask_data(data, path, width, height, "hud", 0))
    return paths, masks


def run_mask_view(
    runner: pathlib.Path,
    inputs: tuple[list[pathlib.Path], list[bytes]],
    manifest: dict[str, Any],
    indices: list[int],
    debug_view: str,
    temporary_directory: pathlib.Path,
) -> tuple[list[float], list[float], list[dict[str, int]], dict[str, Any]]:
    frames = {frame["index"]: frame for frame in manifest["frames"]}
    source_paths, target_masks = inputs
    output_paths: list[pathlib.Path] = []
    jobs: list[str] = []
    for pair_number, (previous_index, current_index) in enumerate(
        zip(indices, indices[1:])
    ):
        previous = frames[previous_index]
        current = frames[current_index]
        target = frames[(previous_index + current_index) // 2]
        output_path = temporary_directory / f"{debug_view}-{pair_number}.ppm"
        output_paths.append(output_path)
        fields = (
            str(source_paths[pair_number]),
            str(source_paths[pair_number + 1]),
            str(output_path),
            "0.5",
            "0",
            "1",
            str(previous_index),
            str(current_index),
            str(previous["timestamp_ns"]),
            str(current["timestamp_ns"]),
            "1" if pair_number == 0 else "0",
            "automatic",
            "nearest",
            debug_view,
            str(target["timestamp_ns"]),
        )
        if any(any(ch in field for ch in "\r\n\t") for field in fields):
            raise ValueError("invalid backend request field")
        jobs.append("\t".join(fields))

    request = temporary_directory / "request.tsv"
    output = temporary_directory / "results.jsonl"
    request.write_text("\n".join(jobs) + "\n", encoding="utf-8")
    bench._run_backend_session(runner, request, output, temporary_directory / "errors.log", 600)
    rows = list(bench._iter_backend_json_lines(output, len(output_paths)))

    images = [
        parse_ppm(path, int(manifest["width"]), int(manifest["height"]))
        for path in output_paths
    ]
    transition_mae = [
        sum(abs(left - right) for left, right in zip(previous, current))
        / (len(previous) * 255.0)
        for previous, current in zip(images, images[1:])
    ]
    coverage = [
        sum(image[::3]) / (int(manifest["width"]) * int(manifest["height"]) * 255.0)
        for image in images
    ]
    threshold = 128
    detection_counts = []
    for image, hud_mask in zip(images, target_masks):
        true_positive = false_positive = false_negative = true_negative = 0
        for confidence, is_hud in zip(image[::3], hud_mask):
            predicted = confidence >= threshold
            actual = is_hud != 0
            if predicted and actual:
                true_positive += 1
            elif predicted:
                false_positive += 1
            elif actual:
                false_negative += 1
            else:
                true_negative += 1
        detection_counts.append({
            "true_positive": true_positive,
            "false_positive": false_positive,
            "false_negative": false_negative,
            "true_negative": true_negative,
        })
    return transition_mae, coverage, detection_counts, rows[0]


def summarize_detection(counts: list[dict[str, int]]) -> dict[str, float | int]:
    totals = {
        key: sum(frame[key] for frame in counts)
        for key in ("true_positive", "false_positive", "false_negative", "true_negative")
    }
    precision_denominator = totals["true_positive"] + totals["false_positive"]
    recall_denominator = totals["true_positive"] + totals["false_negative"]
    negative_denominator = totals["false_positive"] + totals["true_negative"]
    return {
        **totals,
        "precision": totals["true_positive"] / precision_denominator
            if precision_denominator else 0.0,
        "recall": totals["true_positive"] / recall_denominator
            if recall_denominator else 0.0,
        "false_positive_rate": totals["false_positive"] / negative_denominator
            if negative_denominator else 0.0,
    }


def summarize(values: list[float]) -> float:
    return sum(values) / len(values) if values else 0.0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--corpus", required=True, type=pathlib.Path)
    parser.add_argument("--backend", required=True, type=pathlib.Path)
    parser.add_argument("--output", required=True, type=pathlib.Path)
    args = parser.parse_args()

    corpus_path = args.corpus.resolve()
    root = corpus_path.parent
    manifest_bytes = bench._read_bounded(corpus_path, bench.MAX_MANIFEST_BYTES, "corpus manifest")
    manifest = json.loads(manifest_bytes)
    runner = args.backend.resolve()
    if not runner.is_file():
        parser.error(f"backend executable does not exist: {runner}")

    source_indices = [int(index) for index in manifest["source_indices"]]
    if len(source_indices) < 3 or source_indices != sorted(set(source_indices)):
        parser.error("corpus must provide at least three increasing source indices")
    frame_indices = {frame["index"] for frame in manifest["frames"]}
    if any(index not in frame_indices for index in source_indices):
        parser.error("source_indices must refer to declared corpus frames")

    with tempfile.TemporaryDirectory(prefix="framegen-hud-mask-") as temporary:
        temporary_directory = pathlib.Path(temporary)
        inputs = prepare_inputs(root, manifest, source_indices, temporary_directory)
        raw_change, raw_coverage, raw_detection, backend_record = run_mask_view(
            runner, inputs, manifest, source_indices, "raw-mask", temporary_directory
        )
        stabilized_change, stabilized_coverage, stabilized_detection, _ = run_mask_view(
            runner,
            inputs,
            manifest,
            source_indices,
            "stabilized-mask",
            temporary_directory,
        )

    raw_mean = summarize(raw_change)
    stabilized_mean = summarize(stabilized_change)
    reduction = (raw_mean - stabilized_mean) / raw_mean if raw_mean > 0 else 0.0
    result = {
        "schema_version": 1,
        "corpus": manifest["sequence_id"],
        "corpus_manifest_sha256": hashlib.sha256(manifest_bytes).hexdigest(),
        "source_indices": source_indices,
        "interpolation_t": 0.5,
        "backend": backend_record.get("backend_metadata", {}),
        "metric": "mean normalized RGB absolute difference between consecutive mask debug images",
        "raw_mask": {
            "mean_transition_mae": raw_mean,
            "per_transition_mae": raw_change,
            "per_frame_coverage": raw_coverage,
            "mean_coverage": summarize(raw_coverage),
            "detection_vs_midpoint_hud_roi_at_confidence_0_5":
                summarize_detection(raw_detection),
        },
        "stabilized_mask": {
            "mean_transition_mae": stabilized_mean,
            "per_transition_mae": stabilized_change,
            "per_frame_coverage": stabilized_coverage,
            "mean_coverage": summarize(stabilized_coverage),
            "detection_vs_midpoint_hud_roi_at_confidence_0_5":
                summarize_detection(stabilized_detection),
        },
        "transition_mae_reduction_fraction": reduction,
        "note": (
            "Detection precision and recall compare the 0.5 confidence threshold with "
            "the authored binary HUD ROI at each exact midpoint. The ROI is only a "
            "proxy for protected pixels, not ground-truth confidence. Lower transition "
            "difference can also mean slower response."
        ),
    }

    output_path = args.output.resolve()
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    summary_path = output_path.with_suffix(".md")
    summary_path.write_text(
        "\n".join(
            (
                "# HUD mask stability measurement",
                "",
                f"- Corpus: `{manifest['sequence_id']}` ({manifest['width']}×{manifest['height']})",
                f"- Source indices: `{source_indices}` at `t=0.5`",
                f"- Backend mode: `{result['backend'].get('hud_mode', 'unknown')}`; synthetic corpus only",
                f"- Raw mask transition MAE: {raw_mean:.6f}",
                f"- Stabilized mask transition MAE: {stabilized_mean:.6f}",
                f"- Transition-MAE reduction: {reduction * 100.0:.1f}%",
                f"- Raw HUD ROI precision/recall at confidence 0.5: `{summarize_detection(raw_detection)['precision']:.4f}` / `{summarize_detection(raw_detection)['recall']:.4f}`",
                f"- Stabilized HUD ROI precision/recall at confidence 0.5: `{summarize_detection(stabilized_detection)['precision']:.4f}` / `{summarize_detection(stabilized_detection)['recall']:.4f}`",
                f"- Raw per-frame coverage: `{[round(value, 6) for value in raw_coverage]}`",
                f"- Stabilized per-frame coverage: `{[round(value, 6) for value in stabilized_coverage]}`",
                "",
                "Detection scores compare a 0.5 confidence threshold with the authored binary HUD ROI at each exact midpoint. That ROI is a proxy for pixels intended for protection, not ground-truth confidence. Lower transition difference can also mean slower response.",
                "",
            )
        ),
        encoding="utf-8",
    )
    print(f"JSON: {output_path}")
    print(f"Summary: {summary_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
