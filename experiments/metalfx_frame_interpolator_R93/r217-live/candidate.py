#!/usr/bin/env python3
"""Package and stage the supervised R217 build using Highball's local R190 journal."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
STORE = HERE.parent / "r217-evidence"
HELPER = HERE.parent / "r190-evidence" / "r190_bottle_env.py"
BOTTLE = Path.home() / "Library/Application Support/Highball/bottles/Games/bottle.json"
BUILT = ROOT / "build/r217" / HERE.relative_to(ROOT) / "libfgmetal_r217.dylib"
PIN = STORE / "tested.sha256"
BUILD = ROOT / "build/r217"
REQUIRED = ["R123_PUMP", "R133_IN_CB_CAPTURE", "R135_CAPTURE_SYNC",
            "R164_HUD_BARS_PROTECT", "R169_LETTERBOX_PROTECT", "R184_SOULS_PROTECT"]


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def candidate(digest):
    if len(digest) != 64 or any(c not in "0123456789abcdef" for c in digest):
        raise SystemExit("Invalid R217 digest")
    return STORE / digest / "libfgmetal_r217.dylib"


def invoke(action, *options, fixture=None, mode=None):
    args = [sys.executable, str(HELPER), "--json", *options]
    if fixture is not None:
        args.extend(["--bottle", str(fixture), "--state-dir", str(fixture.parent / "state"),
                     "--write-mode", "in-place"])
    args.append(action)
    if mode:
        args.extend(["--mode", mode])
    result = subprocess.run(args, text=True, stdout=subprocess.PIPE)
    if result.returncode:
        sys.stderr.write(result.stdout)
        raise SystemExit(result.returncode)
    return json.loads(result.stdout)


def selection(digest):
    return ["--candidate", str(candidate(digest)), "--expected-candidate-sha256", digest,
            "--evidence-dir", str(STORE / "diagnostics")]


def inputs_digest():
    files = [ROOT / "CMakeLists.txt", HELPER, HERE.parent / "r181-evidence/r181_bottle_env.py",
             HERE.parent / "r162-evidence/r162_bottle_env.py"]
    for folder in (ROOT / "src", ROOT / "include"):
        files.extend(f for f in folder.rglob("*") if f.is_file() and not f.name.startswith("."))
    for folder in (HERE, HERE.parent / "r127-alpha-runtime", HERE.parent):
        files.extend(f for f in folder.iterdir() if f.suffix in {".m", ".mm", ".h", ".inc"})
    files.extend([HERE / "CMakeLists.txt", HERE / "candidate.py", HERE / "build.sh"])
    h = hashlib.sha256()
    for path in sorted(files):
        h.update(str(path.relative_to(ROOT)).encode() + b"\0" + sha(path).encode())
    return h.hexdigest()


def check_overrides(bottle):
    def visit(value):
        if isinstance(value, dict):
            for key, item in value.items():
                if key.upper().startswith(("DYLD_", "FGMETAL_", "FRAMEGEN_")):
                    raise SystemExit(f"Conflicting Highball game override: {key}")
                visit(item)
        elif isinstance(value, str) and "=" in value:
            key = value.split("=", 1)[0].strip()
            if key.upper().startswith(("DYLD_", "FGMETAL_", "FRAMEGEN_")):
                raise SystemExit(f"Conflicting Highball game override: {key}")
        elif isinstance(value, list):
            for item in value:
                visit(item)
    visit(bottle.get("gameEnvironment"))
    for pin in bottle.get("pins", []):
        # A Wine pin can contain either POSIX or Windows separators.
        if Path(pin.get("path", "").replace("\\", "/")).name.lower() == "eldenring.exe":
            visit(pin.get("environment"))


def check_staged(bottle, target):
    check_overrides(bottle)
    env = bottle["environment"]
    if (env.get("DYLD_INSERT_LIBRARIES") != str(target)
            or any(env.get("FGMETAL_" + key) != "1" for key in REQUIRED)):
        raise SystemExit("Incorrect staged R217 environment")


def package():
    if invoke("status")["activeJournalPath"] is not None:
        raise SystemExit("Cannot replace the selection during an active session")
    source = inputs_digest()
    cache = (BUILD / "CMakeCache.txt").read_text().splitlines()
    if not {"CMAKE_BUILD_TYPE:STRING=Release", "CMAKE_OSX_ARCHITECTURES:STRING=x86_64"}.issubset(cache):
        raise SystemExit("Run r217-live/build.sh to configure the Release build")
    subprocess.run(["cmake", "--build", BUILD, "--parallel", "5"], check=True, stdout=sys.stderr)
    digest = sha(BUILT)
    ctest = ["ctest", "--test-dir", BUILD]
    tests = json.loads(subprocess.check_output([*ctest, "--show-only=json-v1"]))["tests"]
    required = {"r217-air", "r217-motion", "r217-cadence", "r217-provider", "r217-observer", "r217-incomplete-profile"}
    if not required.issubset({test["name"] for test in tests}):
        raise SystemExit("Missing required R217 tests")
    with tempfile.TemporaryDirectory() as directory:
        from xml.etree import ElementTree
        report = Path(directory) / "tests.xml"
        subprocess.run([*ctest, "--output-on-failure", "--timeout", "120", "--output-junit", report],
                       check=True, stdout=sys.stderr)
        passed = {case.get("name") for case in ElementTree.parse(report).iter("testcase")
                  if case.get("status") == "run" and case.find("skipped") is None}
        if not required.issubset(passed):
            raise SystemExit("Required R217 tests did not run")
    target = candidate(digest)
    target.parent.mkdir(parents=True, exist_ok=True)
    if not target.exists():
        with tempfile.TemporaryDirectory(dir=target.parent) as temp:
            pending = Path(temp) / target.name
            shutil.copyfile(BUILT, pending)
            pending.chmod(0o555)
            os.link(pending, target)
    if target.is_symlink() or sha(target) != digest:
        raise SystemExit("Existing R217 artifact differs from its digest")
    subprocess.run(["lipo", "-verify_arch", "x86_64", str(target)], check=True)
    # Use the real guard, journal, staged verification and restore on a private copy.
    with tempfile.TemporaryDirectory(prefix="r217-bottle-") as temp:
        bottle = Path(temp).resolve() / "bottle.json"
        shutil.copyfile(BOTTLE, bottle)
        baseline = bottle.read_bytes()
        opts = selection(digest)
        prep = invoke("prepare", *opts, fixture=bottle)
        try:
            check_staged(json.loads(bottle.read_bytes()), target)
            if prep.get("HIGHBALL_SAFE_TO_LAUNCH_STAGED") != "YES":
                raise SystemExit("Fixture rejected by Highball staging guard")
        finally:
            finish = invoke("finish", fixture=bottle)
        if finish.get("RESTORED_TO_BASELINE") != "YES" or bottle.read_bytes() != baseline:
            raise SystemExit("R217 fixture restoration failed")
    if inputs_digest() != source or sha(BUILT) != digest or sha(target) != digest:
        raise SystemExit("R217 inputs or library changed during validation")
    with tempfile.NamedTemporaryFile(mode="w", dir=STORE, delete=False) as manifest:
        manifest.write(source + "\n")
    os.replace(manifest.name, target.parent / "inputs.sha256")
    with tempfile.NamedTemporaryFile(mode="w", dir=STORE, delete=False) as pin:
        pin.write(digest + "\n")
    os.replace(pin.name, PIN)
    return {"fixture": "PASS", "candidate": str(target), "sha256": digest}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["package", "status", "preflight", "prepare",
                                           "verify", "finish", "recover"])
    action = parser.parse_args().action
    if not HELPER.is_file():
        raise SystemExit("Highball staging requires the local R190 helper. "
                         "Use CMake with FRAMEGEN_BUILD_R217=ON for standalone tests.")
    STORE.mkdir(exist_ok=True)
    with (STORE / "selection.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        run(action)


def run(action):
    if action == "package":
        result = package()
    elif action in ("status", "finish", "recover"):
        # Recovery must remain possible if the build tree or pin is missing.
        result = invoke(action)
    else:
        if not PIN.is_file():
            raise SystemExit("Run r217-live/build.sh first")
        digest = PIN.read_text().strip()
        options = selection(digest)
        target = candidate(digest)
        manifest = target.parent / "inputs.sha256"
        if not manifest.is_file() or manifest.read_text().strip() != inputs_digest():
            raise SystemExit("Source changed since validation. Run r217-live/build.sh")
        if target.is_symlink() or sha(target) != digest:
            raise SystemExit("R217 candidate integrity check failed")
        check_overrides(json.loads(BOTTLE.read_bytes()))
        if action == "verify":
            result = invoke(action, *options, mode="staged")
            check_staged(json.loads(BOTTLE.read_bytes()), target)
        else:
            result = invoke(action, *options)
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
