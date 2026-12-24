"""Run with the locked RIFE environment. No model download is needed."""

from __future__ import annotations

import hashlib
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest.mock import patch

import numpy as np

import compare_ppm
import convert_checkpoint as converter
import reference_inference as reference
from artifact_io import atomic_output, staged_outputs
from ppm_utils import read_ppm, write_ppm


class ConversionTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name)
        self.checkpoint = self.directory / "flownet.pkl"
        self.output = self.directory / "output.fgweights"

    def test_reject_before_deserialization_and_keep_existing_output(self):
        self.output.write_bytes(b"previous")
        with patch.object(converter.torch, "load") as load, patch.object(
            converter, "CHECKPOINT_SIZE", 4
        ):
            for data in (b"", b"abcd", b"abcde"):
                with self.subTest(data=data), redirect_stderr(io.StringIO()) as errors:
                    self.checkpoint.write_bytes(data)
                    status = converter.main(["--checkpoint", str(self.checkpoint), "--out", str(self.output)])
                    self.assertEqual(status, 2)
                    self.assertIn("SHA-256 mismatch", errors.getvalue())
                    self.assertEqual(self.output.read_bytes(), b"previous")
            load.assert_not_called()

    def test_verified_snapshot_and_no_pickle_fallback(self):
        data = b"original"
        self.checkpoint.write_bytes(data)

        def fail(stream, *, weights_only, map_location):
            self.checkpoint.write_bytes(b"replaced")
            raise RuntimeError("rejected")

        with patch.object(converter, "CHECKPOINT_SIZE", len(data)), patch.object(
            converter, "EXPECTED_CHECKPOINT_SHA256", hashlib.sha256(data).hexdigest()
        ), patch.object(converter.torch, "load", side_effect=fail) as load:
            with self.assertRaisesRegex(converter.ConversionError, "restricted"):
                converter.load_state_dict(self.checkpoint)
            load.assert_called_once()
            self.assertEqual(load.call_args.args[0].read(), data)
            self.assertEqual(load.call_args.kwargs, {"weights_only": True, "map_location": "cpu"})

    def test_model_import_uses_verified_sources_and_leaves_modules_alone(self):
        ifnet = b"from model.warplayer import warp\nIFNet = warp"
        warp = b"warp = 42"
        unrelated = object()
        with patch.dict(sys.modules, {"model.warplayer": unrelated}), patch.object(
            reference, "read_verified", side_effect=[ifnet, warp]
        ):
            self.assertEqual(reference.load_official_ifnet(Path("net"), Path("warp")), 42)
            self.assertIs(sys.modules["model.warplayer"], unrelated)

    def test_interrupted_write_and_layout_drift_do_not_publish(self):
        self.output.write_bytes(b"previous")
        with self.assertRaises(OSError):
            with atomic_output(self.output) as stream:
                stream.write(b"partial")
                raise OSError("write interrupted")
        self.checkpoint.touch()
        with patch.object(converter, "load_state_dict"), patch.object(
            converter, "validate_and_convert", return_value=([], [])
        ), redirect_stderr(io.StringIO()) as errors:
            status = converter.main(["--checkpoint", str(self.checkpoint), "--out", str(self.output)])
        self.assertEqual(status, 2)
        self.assertIn("differ from the pinned", errors.getvalue())
        self.assertEqual(self.output.read_bytes(), b"previous")
        self.assertEqual(set(self.directory.iterdir()), {self.output, self.checkpoint})

    def test_overlapping_writers_publish_whole_files(self):
        self.output.write_bytes(b"previous")
        with atomic_output(self.output) as first:
            first.write(b"first")
            with atomic_output(self.output) as second:
                second.write(b"second")
                self.assertEqual(self.output.read_bytes(), b"previous")
            self.assertEqual(self.output.read_bytes(), b"second")
        self.assertEqual(self.output.read_bytes(), b"first")
        self.assertEqual(list(self.directory.iterdir()), [self.output])

    def test_sidecar_sync_failure_keeps_both_prior_files(self):
        sidecar = self.output.with_suffix(".fgweights.json")
        self.output.write_bytes(b"old weights")
        sidecar.write_bytes(b"old manifest")
        with patch("artifact_io.os.fsync", side_effect=[None, OSError("disk full")]):
            with self.assertRaisesRegex(OSError, "disk full"):
                with staged_outputs(self.output, sidecar, private=True) as (weights, metadata):
                    weights.write(b"new weights")
                    metadata.write(b"new manifest")
        self.assertEqual(self.output.read_bytes(), b"old weights")
        self.assertEqual(sidecar.read_bytes(), b"old manifest")
        self.assertEqual(set(self.directory.iterdir()), {self.output, sidecar})

    @unittest.skipUnless(os.name == "posix", "requires POSIX symlinks and mode bits")
    def test_retargeting_parent_does_not_redirect_publication(self):
        original = self.directory / "original"
        other = self.directory / "other"
        original.mkdir()
        other.mkdir()
        link = self.directory / "link"
        link.symlink_to(original)
        name = "x" * 248
        (original / name).touch()
        (original / name).chmod(0o640)
        with atomic_output(link / name) as output:
            output.write(b"updated")
            link.unlink()
            link.symlink_to(other)
        self.assertEqual((original / name).read_bytes(), b"updated")
        self.assertEqual((original / name).stat().st_mode & 0o777, 0o640)
        self.assertEqual(list(other.iterdir()), [])

    def test_ppm_roundtrip_and_invalid_rasters(self):
        path = self.directory / "pixels.ppm"
        pixels = b"\n #"
        self.assertEqual(write_ppm(path, 1, 1, pixels), hashlib.sha256(path.read_bytes()).hexdigest())
        self.assertEqual(read_ppm(path), (1, 1, pixels))
        for separator in (b"\r", b"\r\n"):
            path.write_bytes(b"P6\n1 1\n255" + separator + pixels)
            self.assertEqual(read_ppm(path), (1, 1, pixels))
        for content in (b"P6\n16385 1\n255\n" + b"x" * (16385 * 3),
                        b"P6\n1_1 1\n255\n" + b"x" * 33, b"P6\n+1 1\n255\nabc",
                        b"P6\n1 1\n255\nab", b"P6\n1 1\n255\nabcd",
                        b"P6\n9999999999999 1\n255\n", b"P6\n#" + b"x" * 65536):
            path.write_bytes(content)
            with self.assertRaises(ValueError):
                read_ppm(path)

    @unittest.skipUnless(os.name == "posix", "requires POSIX named pipes")
    def test_fifo_input_rejected_without_waiting_for_a_writer(self):
        os.mkfifo(self.checkpoint)
        # Bound the regression test itself if a future change blocks on open.
        result = subprocess.run(
            [sys.executable, compare_ppm.__file__, self.checkpoint, self.checkpoint],
            capture_output=True, timeout=15,
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn(b"regular file", result.stderr)

    def test_local_model_conversion_and_reference(self):
        paths = reference.default_paths()
        if not all(paths[name].is_file() for name in ("checkpoint", "ifnet", "warplayer")):
            self.skipTest("optional pinned local RIFE assets unavailable")
        subprocess.run([sys.executable, converter.__file__, "--checkpoint", paths["checkpoint"],
                        "--out", self.output], check=True, stdout=subprocess.PIPE)
        manifest = json.loads(Path(str(self.output) + ".json").read_bytes())
        self.assertEqual(manifest["output"]["output_sha256"], hashlib.sha256(self.output.read_bytes()).hexdigest())
        self.assertEqual(manifest["format"]["tensor_count"], 158)
        self.assertEqual(manifest["excluded_checkpoint_entries"]["count"], 40)
        for suffix, digest in (
            ("", "9e6cf18371ec2ffe7d580077e34c066389cc75c8ff5c9cee62769d62cf0bd689"),
            ("_edge", "d8b24cf71be0fb666abaab56f678d70762087f60f47fd97cff8f42e612a529ec"),
        ):
            with self.subTest(suffix=suffix):
                fixture = paths["frame_a"].parent
                out = self.directory / "ref.ppm"
                subprocess.run([sys.executable, reference.__file__, "--out", out,
                                "--frame-a", fixture / f"frame_a{suffix}.ppm",
                                "--frame-b", fixture / f"frame_b{suffix}.ppm"],
                               check=True, stdout=subprocess.PIPE)
                self.assertEqual(hashlib.sha256(out.read_bytes()).hexdigest(), digest)


class ComparatorTests(unittest.TestCase):
    def test_no_broadcast_or_signed_overflow(self):
        a = np.array([-32768], dtype=np.int16)
        self.assertEqual(compare_ppm.global_errors(a, a * 0)["mae_8bit"], 32768.0)
        self.assertEqual(compare_ppm.global_errors(a * 0.0, np.array([0.25]))["mae_8bit"], 0.25)
        for metric in (compare_ppm.global_errors, compare_ppm.ssim_wang_11x11):
            with self.assertRaises(ValueError):
                metric(np.ones((11, 11, 1)), np.ones((11, 11, 3)))
            with self.assertRaises(ValueError):
                metric(np.empty((11, 11, 0)), np.empty((11, 11, 0)))

    def test_unsigned_extremes_and_fractional_percentile(self):
        black = np.zeros((11, 11, 3), dtype=np.uint8)
        white = np.full_like(black, 255)
        self.assertEqual(compare_ppm.global_errors(black, white)["psnr_db"], 0.0)
        self.assertEqual(compare_ppm.ssim_wang_11x11(white, white), 1.0)
        self.assertIsNone(compare_ppm.global_errors(white, white)["psnr_db"])
        self.assertAlmostEqual(compare_ppm.ssim_wang_11x11(white, black), 0.0001 / 1.0001)
        ramp = np.arange(12, dtype=np.uint8)
        self.assertAlmostEqual(compare_ppm.global_errors(ramp, ramp * 0)["p95_abs_error_8bit"], 10.45)

    def test_stripes_match_direct_weighted_ssim(self):
        # 65 valid rows exercise the final one-row stripe and its overlap.
        a, b = np.random.default_rng(42).integers(0, 256, (2, 75, 13, 3), dtype=np.uint8)
        axis = np.exp(-np.arange(-5, 6) ** 2 / (2 * 1.5**2))
        weights = np.outer(axis, axis)
        weights /= weights.sum()

        def average(values):
            return np.sum(values * weights, axis=(-2, -1))

        x, y = [np.lib.stride_tricks.sliding_window_view(image.astype(float), (11, 11), axis=(0, 1))
                for image in (a, b)]
        mx, my = average(x), average(y)
        dx, dy = x - mx[..., None, None], y - my[..., None, None]
        c1, c2 = 2.55**2, 7.65**2
        expected = ((2 * mx * my + c1) * (2 * average(dx * dy) + c2) /
                    ((mx**2 + my**2 + c1) * (average(dx**2) + average(dy**2) + c2)))
        self.assertAlmostEqual(compare_ppm.ssim_wang_11x11(a, b), float(expected.mean()), places=12)
