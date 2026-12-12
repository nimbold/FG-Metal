#!/usr/bin/env python3
"""Regenerate the committed, entirely synthetic high-rate benchmark fixture."""

from __future__ import annotations

import json
import sys
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1] / "corpus" / "synthetic-motion"
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT))
from scene import HEIGHT, WIDTH, render

HIGH_RATE_FPS = 60.0


def generate(destination: Path) -> None:
    frames = []
    with zipfile.ZipFile(destination / "fixture.zip", "w") as archive:
        def add(path: str, magic: str, pixels: bytes) -> str:
            header = f"{magic}\n{WIDTH} {HEIGHT}\n255\n".encode("ascii")
            # Fixed timestamps keep repeated builds byte-identical.
            archive.writestr(zipfile.ZipInfo(path), header + pixels, zipfile.ZIP_DEFLATED)
            return path

        for index in range(11):
            rendered = render(float(index))
            frames.append({
                "index": index,
                "timestamp_ns": round(index * 1_000_000_000 / HIGH_RATE_FPS),
                "path": add(f"frames/f{index:03d}.ppm", "P6", rendered["rgb"]),
                "masks": {label: add(f"masks/f{index:03d}-{label}.pgm", "P5", data)
                          for label, data in rendered["masks"].items()},
            })

    manifest = {
        "schema_version": 1,
        "sequence_id": "synthetic-motion-v1",
        "title": "Synthetic motion, fast camera rotation, thin geometry, occlusion, and HUD fixture",
        "source": "Project-authored analytic scene; no third-party footage or assets.",
        "license": "Apache-2.0 (project-authored code and generated fixture)",
        "width": WIDTH,
        "height": HEIGHT,
        "high_rate_fps": HIGH_RATE_FPS,
        "low_rate_stride_frames": 2,
        "source_indices": [0, 2, 4, 6, 8, 10],
        "analytic_provider": "scene.py",
        "analytic_provider_function": "render",
        "frame_time_coordinate": "high-rate frame units; endpoints are two units apart",
        "mask_labels": ["hud", "text", "scene", "occlusion", "thin_geometry",
                        "crosshair", "crosshair_pixels", "weapon_sight", "minimap",
                        "static_text_pixels", "health_bar", "subtitle", "hud_counter", "timer",
                        "scrolling_text", "flashing_ui", "transparent_ui", "moving_menu"],
        "strict_pixel_labels": ["hud", "text", "thin_geometry", "crosshair",
                                "crosshair_pixels", "weapon_sight", "minimap", "health_bar",
                                "static_text_pixels", "subtitle", "hud_counter"],
        "category_catalog": "../catalog.json",
        "fixture_coverage": [
            "slow_camera_pan", "fast_camera_rotation",
            "third_person_character_movement", "foliage",
            "thin_geometry", "fences", "particles", "transparency",
            "reflections_specular_highlights", "weapon_sights", "crosshairs",
            "subtitles", "minimaps", "health_bars", "rapidly_changing_hud_counters",
            "timer", "scrolling_text", "flashing_ui", "transparent_ui", "moving_menu"
        ],
        "frames": frames,
    }
    (destination / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")


def main() -> None:
    # A failed render or interrupted ZIP write must leave the working fixture intact.
    with tempfile.TemporaryDirectory(dir=ROOT) as temporary:
        stage = Path(temporary)
        generate(stage)
        for name in ("fixture.zip", "manifest.json"):
            (stage / name).replace(ROOT / name)
    print(f"Wrote synthetic frames and masks to {ROOT}")


if __name__ == "__main__":
    main()
