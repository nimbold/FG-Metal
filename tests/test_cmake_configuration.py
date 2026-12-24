"""Exercise SDK selection and Metal build options without a GPU or model."""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("cmake") and shutil.which("ninja"),
                     "requires the macOS CMake/Ninja toolchain")
class AppleBuildTests(unittest.TestCase):
    root = Path(__file__).resolve().parents[1]

    def test_sdk_and_metal_toggle(self):
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
        with tempfile.TemporaryDirectory() as tmp:
            build = Path(tmp) / "build"
            # Use the actual SDK directory instead of xcrun's versioned symlink.
            sdk_root = str(Path(sdk).resolve())

            def configure(metal):
                subprocess.run(
                    ["cmake", "-S", self.root, "-B", build, "-G", "Ninja",
                     "-DCMAKE_EXPORT_COMPILE_COMMANDS=ON", f"-DFRAMEGEN_BUILD_METAL={metal}"],
                    env={**os.environ, "SDKROOT": sdk_root}, stdout=subprocess.PIPE, check=True,
                )
                return json.loads((build / "compile_commands.json").read_bytes())

            core = configure("OFF")
            self.assertIn(sdk_root, core[0]["command"])
            self.assertFalse(any(item["file"].endswith(".mm") for item in core))
            metal = [item for item in configure("ON") if item["file"].endswith(".mm")]
            self.assertTrue(any(item["file"].endswith("/metal_hooks.mm") for item in metal))
            for item in metal:
                self.assertRegex(item["command"], r"-std=(?:gnu|c)\+\+(?:2b|23)\b")
            self.assertFalse(any(item["file"].endswith(".mm") for item in configure("OFF")))

    def test_simulator_defaults_to_portable_core(self):
        sdk = subprocess.run(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"],
                             capture_output=True, text=True)
        if sdk.returncode:
            self.skipTest("iOS simulator SDK unavailable")
        with tempfile.TemporaryDirectory() as tmp:
            build = Path(tmp)
            subprocess.run(
                ["cmake", "-S", self.root, "-B", build, "-G", "Ninja", "-DCMAKE_SYSTEM_NAME=iOS",
                 f"-DCMAKE_OSX_SYSROOT={sdk.stdout.strip()}", "-DCMAKE_OSX_ARCHITECTURES=arm64",
                 "-DCMAKE_EXPORT_COMPILE_COMMANDS=ON"],
                stdout=subprocess.PIPE, check=True,
            )
            commands = json.loads((build / "compile_commands.json").read_bytes())
            self.assertTrue(any(item["file"].endswith("/frame_generator.cpp") for item in commands))
            self.assertFalse(any(item["file"].endswith(".mm") for item in commands))
