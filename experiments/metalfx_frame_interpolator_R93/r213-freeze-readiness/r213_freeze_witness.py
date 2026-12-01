#!/usr/bin/env python3
"""R213 Hardened, Bounded, Non-Invasive Host-Side Freeze Witness.

Derived from R195 (`r195_freeze_witness_candidate.py`, originally R171) with
minimal surgical reliability upgrades:
- Default `/usr/bin/sample` timeout raised from 15.0s to 30.0s (--sample-timeout).
- Preserves any partial `/usr/bin/sample` stdout/stderr written before timeout.
- Records explicit sample metadata fields (`sample_timeout_s`, `sample_elapsed_s`,
  `sample_timed_out`, `sample_stdout_bytes`, `sampled_unique_threads`).
- Keeps `-mayDie` removed and preserves all existing process/thread/CPU-delta/
  window/GPU-log capture.

Read-only host diagnostic tool for supervised FG-Metal sessions.
Never modifies runtime source, R123, R135, pacing, queue sizes, or bottle.json.
Never launches Highball or Elden Ring.
"""

from __future__ import annotations

import argparse
import csv
import ctypes
import datetime
import json
import os
import pathlib
import plistlib
import re
import subprocess
import sys
import tempfile
import time
from typing import Any, Dict, List, Optional, Tuple, Union
from unittest import mock


CLOCK_FIELDS = [
    "phase",
    "sample",
    "wall_utc",
    "wall_epoch_ns",
    "mono_uptime_ns",
    "mono_clock_ns",
    "uptime_minus_mono_ns",
    "wall_minus_mono_ns",
]

DEFAULT_SAMPLE_TIMEOUT_S = 30.0


def sample_clock_bracket(phase: str, samples: int = 3, interval_ms: int = 10) -> List[Dict[str, Any]]:
    """Sample synchronized timestamps across wall clock and distinct monotonic domains."""
    records = []
    for idx in range(samples):
        mono_uptime_before = time.monotonic_ns()
        mono_clock_before = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
        wall_ns = time.time_ns()
        mono_clock_after = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
        mono_uptime_after = time.monotonic_ns()

        mono_uptime_avg = (mono_uptime_before + mono_uptime_after) // 2
        mono_clock_avg = (mono_clock_before + mono_clock_after) // 2

        wall_utc = datetime.datetime.fromtimestamp(
            wall_ns / 1_000_000_000, tz=datetime.timezone.utc
        ).isoformat()

        records.append({
            "phase": phase,
            "sample": idx,
            "wall_utc": wall_utc,
            "wall_epoch_ns": wall_ns,
            "mono_uptime_ns": mono_uptime_avg,
            "mono_clock_ns": mono_clock_avg,
            "uptime_minus_mono_ns": mono_uptime_avg - mono_clock_avg,
            "wall_minus_mono_ns": wall_ns - mono_clock_avg,
        })
        if idx + 1 < samples and interval_ms > 0:
            time.sleep(interval_ms / 1000.0)
    return records


def parse_ps_time_ms(time_str: str) -> Optional[float]:
    """Parse macOS ps STIME/UTIME ('M:SS.cc' or 'H:MM:SS.cc') into milliseconds."""
    s = time_str.strip()
    if not s or s == "unknown":
        return None
    parts = s.split(":")
    try:
        if len(parts) == 2:
            mins = int(parts[0])
            secs = float(parts[1])
            return round((mins * 60.0 + secs) * 1000.0, 3)
        if len(parts) == 3:
            hours = int(parts[0])
            mins = int(parts[1])
            secs = float(parts[2])
            return round((hours * 3600.0 + mins * 60.0 + secs) * 1000.0, 3)
    except ValueError:
        return None
    return None


def parse_ps_m_output(stdout: str, pid: int) -> List[Dict[str, Any]]:
    """Parse macOS `ps -M -p <pid>` output accurately across thread 0 and threads 1..N.

    Thread 0 format:  USER PID TT %CPU STAT PRI STIME UTIME COMMAND...
    Thread 1..N fmt:  PID %CPU STAT PRI STIME UTIME
    """
    lines = [l for l in stdout.splitlines() if l.strip()]
    if len(lines) <= 1:
        return []
    pid_str = str(pid)
    threads: List[Dict[str, Any]] = []
    for idx, line in enumerate(lines[1:]):
        parts = line.split()
        if len(parts) < 6:
            continue
        if parts[0] == pid_str:
            # Thread 1..N: USER, TT, COMMAND omitted
            user = None
            tt = None
            cpu_pct = parts[1]
            stat = parts[2]
            pri = parts[3]
            stime = parts[4]
            utime = parts[5]
        elif len(parts) >= 8 and parts[1] == pid_str:
            # Thread 0: USER PID TT %CPU STAT PRI STIME UTIME COMMAND
            user = parts[0]
            tt = parts[2]
            cpu_pct = parts[3]
            stat = parts[4]
            pri = parts[5]
            stime = parts[6]
            utime = parts[7]
        else:
            continue

        stime_ms = parse_ps_time_ms(stime)
        utime_ms = parse_ps_time_ms(utime)
        total_cpu_ms = (
            round(stime_ms + utime_ms, 3)
            if (stime_ms is not None and utime_ms is not None)
            else None
        )
        threads.append({
            "thread_index": idx,
            "user": user,
            "tt": tt,
            "cpu_pct": cpu_pct,
            "stat": stat,
            "pri": pri,
            "stime": stime,
            "utime": utime,
            "stime_ms": stime_ms,
            "utime_ms": utime_ms,
            "total_cpu_ms": total_cpu_ms,
        })
    return threads


def compute_thread_cpu_deltas(
    snap_a: List[Dict[str, Any]],
    snap_b: List[Dict[str, Any]],
) -> Tuple[List[Dict[str, Any]], Dict[str, Any]]:
    """Compute per-thread CPU-time deltas between two ps -M snapshots."""
    merged: List[Dict[str, Any]] = []
    stat_counts: Dict[str, int] = {}
    active_delta_threads = 0
    total_delta_cpu_ms = 0.0

    for idx, tb in enumerate(snap_b):
        ta = snap_a[idx] if idx < len(snap_a) else None
        delta_stime = None
        delta_utime = None
        delta_total = None
        if ta is not None:
            if ta["stime_ms"] is not None and tb["stime_ms"] is not None:
                delta_stime = round(max(0.0, tb["stime_ms"] - ta["stime_ms"]), 3)
            if ta["utime_ms"] is not None and tb["utime_ms"] is not None:
                delta_utime = round(max(0.0, tb["utime_ms"] - ta["utime_ms"]), 3)
            if ta["total_cpu_ms"] is not None and tb["total_cpu_ms"] is not None:
                delta_total = round(max(0.0, tb["total_cpu_ms"] - ta["total_cpu_ms"]), 3)
                if delta_total > 0.0:
                    active_delta_threads += 1
                    total_delta_cpu_ms = round(total_delta_cpu_ms + delta_total, 3)

        stat_key = tb["stat"]
        stat_counts[stat_key] = stat_counts.get(stat_key, 0) + 1

        entry = dict(tb)
        entry["delta_stime_ms"] = delta_stime
        entry["delta_utime_ms"] = delta_utime
        entry["delta_cpu_ms"] = delta_total
        merged.append(entry)

    summary = {
        "threads_snap_a": len(snap_a),
        "threads_snap_b": len(snap_b),
        "stat_counts": stat_counts,
        "threads_with_cpu_delta": active_delta_threads,
        "total_delta_cpu_ms": total_delta_cpu_ms,
    }
    return merged, summary


def get_frontmost_app() -> Dict[str, str]:
    """Query macOS for frontmost application and active window title."""
    try:
        app_proc = subprocess.run(
            ["osascript", "-e", 'tell application "System Events" to get name of first application process whose frontmost is true'],
            capture_output=True, text=True, timeout=2.0
        )
        front_app = app_proc.stdout.strip() if app_proc.returncode == 0 else "UNKNOWN"
    except Exception as exc:
        front_app = f"ERROR: {exc}"

    try:
        win_proc = subprocess.run(
            ["osascript", "-e", 'tell application "System Events" to get title of windows of (first application process whose frontmost is true)'],
            capture_output=True, text=True, timeout=2.0
        )
        win_title = win_proc.stdout.strip() if win_proc.returncode == 0 else "UNKNOWN"
    except Exception as exc:
        win_title = f"ERROR: {exc}"

    return {"frontmost_app": front_app, "window_title": win_title}


def _bounds_overlap(a: Dict[str, Any], b: Dict[str, Any]) -> bool:
    """Return True if two CGWindowBounds rects have non-empty intersection."""
    try:
        ax, ay, aw, ah = float(a["X"]), float(a["Y"]), float(a["Width"]), float(a["Height"])
        bx, by, bw, bh = float(b["X"]), float(b["Y"]), float(b["Width"]), float(b["Height"])
    except (KeyError, TypeError, ValueError):
        return False
    if aw <= 0 or ah <= 0 or bw <= 0 or bh <= 0:
        return False
    return (ax < bx + bw) and (ax + aw > bx) and (ay < by + bh) and (ay + ah > by)


def get_window_state(target_pid: Optional[int]) -> Dict[str, Any]:
    """Read-only window/focus/occlusion inspection via CGWindowListCopyWindowInfo + lsappinfo."""
    info: Dict[str, Any] = {
        "lsappinfo_front": None,
        "lsappinfo_target": None,
        "cg_windows_total": 0,
        "target_windows": [],
        "frontmost_layer0_window": None,
    }

    try:
        ls_front = subprocess.run(["lsappinfo", "front"], capture_output=True, text=True, timeout=2.0)
        if ls_front.returncode == 0:
            info["lsappinfo_front"] = ls_front.stdout.strip()
    except Exception as exc:
        info["lsappinfo_front_error"] = str(exc)

    if target_pid is not None:
        try:
            ls_target = subprocess.run(
                ["lsappinfo", "info", "-only", "StatusLabel,ApplicationType,pid", "-pid", str(target_pid)],
                capture_output=True, text=True, timeout=2.0,
            )
            if ls_target.returncode == 0:
                info["lsappinfo_target"] = ls_target.stdout.strip()
        except Exception as exc:
            info["lsappinfo_target_error"] = str(exc)

    try:
        cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
        cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")

        cg.CGWindowListCopyWindowInfo.argtypes = [ctypes.c_uint32, ctypes.c_uint32]
        cg.CGWindowListCopyWindowInfo.restype = ctypes.c_void_p

        cf.CFPropertyListCreateData.argtypes = [
            ctypes.c_void_p, ctypes.c_void_p, ctypes.c_long, ctypes.c_ulong, ctypes.c_void_p
        ]
        cf.CFPropertyListCreateData.restype = ctypes.c_void_p
        cf.CFDataGetLength.argtypes = [ctypes.c_void_p]
        cf.CFDataGetLength.restype = ctypes.c_long
        cf.CFDataGetBytePtr.argtypes = [ctypes.c_void_p]
        cf.CFDataGetBytePtr.restype = ctypes.POINTER(ctypes.c_uint8)
        cf.CFRelease.argtypes = [ctypes.c_void_p]

        arr = cg.CGWindowListCopyWindowInfo(0, 0)  # kCGWindowListOptionAll, kCGNullWindowID
        if arr:
            data = cf.CFPropertyListCreateData(None, arr, 100, 0, None)  # XML v1.0
            if data:
                length = cf.CFDataGetLength(data)
                ptr = cf.CFDataGetBytePtr(data)
                raw = bytes(ptr[:length])
                cf.CFRelease(data)
                windows = plistlib.loads(raw)
            else:
                windows = []
            cf.CFRelease(arr)
        else:
            windows = []

        info["cg_windows_total"] = len(windows)
        for w in windows:
            if w.get("kCGWindowLayer") == 0 and w.get("kCGWindowIsOnscreen"):
                info["frontmost_layer0_window"] = {
                    "owner_name": w.get("kCGWindowOwnerName"),
                    "owner_pid": w.get("kCGWindowOwnerPID"),
                    "name": w.get("kCGWindowName"),
                    "bounds": w.get("kCGWindowBounds"),
                    "alpha": w.get("kCGWindowAlpha"),
                }
                break

        if target_pid is not None:
            target_wins = []
            for idx, w in enumerate(windows):
                if w.get("kCGWindowOwnerPID") != target_pid:
                    continue
                layer = w.get("kCGWindowLayer", 0)
                bounds = w.get("kCGWindowBounds", {})
                is_onscreen = bool(w.get("kCGWindowIsOnscreen", False))
                alpha = w.get("kCGWindowAlpha", 0.0)
                occluded_by = []
                if is_onscreen:
                    for front_w in windows[:idx]:
                        if (
                            front_w.get("kCGWindowOwnerPID") != target_pid
                            and front_w.get("kCGWindowIsOnscreen")
                            and float(front_w.get("kCGWindowAlpha", 0.0)) > 0.0
                            and front_w.get("kCGWindowLayer", 0) == layer
                            and _bounds_overlap(bounds, front_w.get("kCGWindowBounds", {}))
                        ):
                            occluded_by.append({
                                "owner_name": front_w.get("kCGWindowOwnerName"),
                                "owner_pid": front_w.get("kCGWindowOwnerPID"),
                                "bounds": front_w.get("kCGWindowBounds"),
                            })
                target_wins.append({
                    "window_number": w.get("kCGWindowNumber"),
                    "name": w.get("kCGWindowName"),
                    "layer": layer,
                    "is_onscreen": is_onscreen,
                    "alpha": alpha,
                    "bounds": bounds,
                    "occluded_by": occluded_by[:5],
                    "possibly_minimized_or_offscreen": not is_onscreen,
                })
            info["target_windows"] = target_wins
    except Exception as exc:
        info["cg_window_error"] = str(exc)

    return info


def inspect_process(pid: int, delta_interval_s: float = 0.5) -> Dict[str, Any]:
    """Gather process liveness and dual-snapshot per-thread state & CPU delta."""
    result: Dict[str, Any] = {
        "pid": pid,
        "alive": False,
        "process_line": "",
        "thread_summary": {},
        "threads": [],
    }
    try:
        os.kill(pid, 0)
        result["alive"] = True
    except OSError:
        result["alive"] = False
        return result

    try:
        ps_out = subprocess.run(
            ["ps", "-o", "pid,ppid,state,%cpu,%mem,command", "-p", str(pid)],
            capture_output=True, text=True, timeout=2.0
        )
        lines = ps_out.stdout.strip().splitlines()
        if len(lines) > 1:
            result["process_line"] = lines[1].strip()
    except Exception as exc:
        result["process_error"] = str(exc)

    try:
        ps_m_1 = subprocess.run(["ps", "-M", "-p", str(pid)], capture_output=True, text=True, timeout=2.0)
        snap_a = parse_ps_m_output(ps_m_1.stdout, pid)
        time.sleep(delta_interval_s)
        ps_m_2 = subprocess.run(["ps", "-M", "-p", str(pid)], capture_output=True, text=True, timeout=2.0)
        snap_b = parse_ps_m_output(ps_m_2.stdout, pid)
        merged, summary = compute_thread_cpu_deltas(snap_a, snap_b)
        summary["delta_interval_ms"] = round(delta_interval_s * 1000.0, 1)
        result["thread_summary"] = summary
        result["threads"] = merged
    except Exception as exc:
        result["thread_error"] = str(exc)

    return result


def _to_bytes(data: Union[bytes, str, None]) -> bytes:
    """Normalize subprocess stdout/stderr (bytes, str, or None) to bytes."""
    if data is None:
        return b""
    if isinstance(data, bytes):
        return data
    return data.encode("utf-8", errors="replace")


def _count_unique_sampled_threads(text: str) -> int:
    """Count unique Thread_<hex> entries in `/usr/bin/sample` output."""
    return len(set(re.findall(r"\bThread_([0-9a-fA-F]+)\b", text)))


def sample_threads(
    pid: int,
    output_path: pathlib.Path,
    timeout_s: float = DEFAULT_SAMPLE_TIMEOUT_S,
    duration_s: int = 1,
) -> Dict[str, Any]:
    """Attempt a bounded non-destructive sample using `/usr/bin/sample <pid> <duration_s> 250 -file ...` (no -mayDie).

    Preserves any partial stdout/stderr written before timeout and records
    explicit timing, byte-count, and sampled-thread metadata.
    """
    t0 = time.monotonic()
    try:
        proc = subprocess.run(
            ["sample", str(pid), str(duration_s), "250", "-file", str(output_path)],
            capture_output=True, text=True, timeout=timeout_s
        )
        elapsed_s = round(time.monotonic() - t0, 3)
        stdout_bytes = len(_to_bytes(proc.stdout))
        file_bytes = output_path.stat().st_size if output_path.exists() else 0
        unique_threads = 0
        if output_path.exists() and file_bytes > 0:
            unique_threads = _count_unique_sampled_threads(
                output_path.read_text(encoding="utf-8", errors="replace")
            )
        elif stdout_bytes > 0 and proc.stdout:
            unique_threads = _count_unique_sampled_threads(proc.stdout)

        if proc.returncode == 0 and output_path.exists():
            return {
                "status": "SUCCESS",
                "path": str(output_path),
                "bytes": file_bytes,
                "sample_timeout_s": float(timeout_s),
                "sample_elapsed_s": elapsed_s,
                "sample_timed_out": False,
                "sample_stdout_bytes": stdout_bytes,
                "sampled_unique_threads": unique_threads,
            }
        return {
            "status": "FAILED",
            "code": proc.returncode,
            "path": str(output_path),
            "bytes": file_bytes,
            "sample_timeout_s": float(timeout_s),
            "sample_elapsed_s": elapsed_s,
            "sample_timed_out": False,
            "sample_stdout_bytes": stdout_bytes,
            "sampled_unique_threads": unique_threads,
            "stderr": (proc.stderr or "").strip()[:500],
        }
    except subprocess.TimeoutExpired as exc:
        elapsed_s = round(time.monotonic() - t0, 3)
        raw_stdout = _to_bytes(exc.stdout)
        raw_stderr = _to_bytes(exc.stderr)
        stdout_bytes = len(raw_stdout)

        partial_stdout_path: Optional[pathlib.Path] = None
        if raw_stdout:
            partial_stdout_path = output_path.with_suffix(".partial_stdout.txt")
            partial_stdout_path.write_bytes(raw_stdout)

        partial_file_bytes = output_path.stat().st_size if output_path.exists() else 0
        unique_threads = 0
        if output_path.exists() and partial_file_bytes > 0:
            unique_threads = _count_unique_sampled_threads(
                output_path.read_text(encoding="utf-8", errors="replace")
            )
        elif raw_stdout:
            unique_threads = _count_unique_sampled_threads(
                raw_stdout.decode("utf-8", errors="replace")
            )

        status = "TIMEOUT_PARTIAL" if (partial_file_bytes > 0 or stdout_bytes > 0) else "TIMEOUT"
        result: Dict[str, Any] = {
            "status": status,
            "path": str(output_path),
            "bytes": partial_file_bytes,
            "sample_timeout_s": float(timeout_s),
            "sample_elapsed_s": elapsed_s,
            "sample_timed_out": True,
            "sample_stdout_bytes": stdout_bytes,
            "sampled_unique_threads": unique_threads,
            "message": str(exc),
        }
        if partial_stdout_path is not None:
            result["partial_stdout_path"] = str(partial_stdout_path)
        if raw_stderr:
            result["stderr"] = raw_stderr.decode("utf-8", errors="replace").strip()[:500]
        return result
    except Exception as exc:
        elapsed_s = round(time.monotonic() - t0, 3)
        return {
            "status": "ERROR",
            "sample_timeout_s": float(timeout_s),
            "sample_elapsed_s": elapsed_s,
            "sample_timed_out": False,
            "sample_stdout_bytes": 0,
            "sampled_unique_threads": 0,
            "message": str(exc),
        }


def parse_latest_observer_log(log_path: pathlib.Path) -> Dict[str, Any]:
    """Parse key progression counters from observer log."""
    if not log_path.exists():
        return {"found": False, "path": str(log_path)}

    metrics: Dict[str, Any] = {
        "found": True,
        "path": str(log_path),
        "last_periodic_summary": None,
        "last_miss_summary": None,
        "last_preflight_failed": None,
        "last_sequence_seen": 0,
    }

    try:
        with log_path.open("r", encoding="utf-8", errors="replace") as f:
            for line in f:
                if "R127_RUNTIME_SUMMARY=PERIODIC" in line:
                    metrics["last_periodic_summary"] = line.strip()
                elif "R136_MISS_SUMMARY" in line:
                    metrics["last_miss_summary"] = line.strip()
                elif "ELDENRING_SOURCE_CAPTURE_PREFLIGHT=FAILED" in line:
                    metrics["last_preflight_failed"] = line.strip()
                elif "seq=" in line:
                    m = re.search(r"seq=(\d+)", line)
                    if m:
                        val = int(m.group(1))
                        if val > metrics["last_sequence_seen"]:
                            metrics["last_sequence_seen"] = val
    except Exception as exc:
        metrics["read_error"] = str(exc)

    return metrics


def query_gpu_system_log(pid: int, window_seconds: int = 180) -> List[str]:
    """Bounded query of macOS unified log for Metal/IOGPU/AGX markers, excluding runningboardd noise."""
    try:
        predicate = (
            f'(processID == {pid} AND (subsystem == "com.apple.Metal" '
            f'OR eventMessage CONTAINS "IOGPU" OR eventMessage CONTAINS "AGX")) '
            f'OR senderImagePath CONTAINS "IOGPU" OR senderImagePath CONTAINS "AGX"'
        )
        cmd = [
            "log", "show",
            "--predicate", predicate,
            "--style", "compact",
            "--last", f"{window_seconds}s"
        ]
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=5.0)
        if proc.returncode == 0:
            lines = [
                l.strip() for l in proc.stdout.splitlines()
                if l.strip() and not l.startswith("Filtering")
            ]
            return lines[-30:]
        return [f"log show returned code {proc.returncode}"]
    except Exception as exc:
        return [f"log query error: {exc}"]


def run_selftest() -> int:
    """Run offline self-test of witness functions without touching game or runtime."""
    print("=== R213 Witness Self-Test ===")
    b_start = sample_clock_bracket("witness_start", samples=2, interval_ms=5)
    b_end = sample_clock_bracket("witness_end", samples=2, interval_ms=5)
    assert len(b_start) == 2 and len(b_end) == 2
    print(f"Clock bracket OK: mono_clock_ns={b_start[0]['mono_clock_ns']}, mono_uptime_ns={b_start[0]['mono_uptime_ns']}")
    print(f"Clock offset (uptime - mono): {b_start[0]['uptime_minus_mono_ns']} ns")

    # Unit test ps -M thread-line parsing + CPU delta
    synthetic_a = (
        "USER   PID   TT   %CPU STAT PRI     STIME     UTIME COMMAND\n"
        "nima 49134   ??    0.0 S    46T   0:00.29   0:01.00 /path/eldenring.exe\n"
        "     49134         0.0 R    97R   0:01.00   0:02.00\n"
        "     49134         0.0 S    31T   0:00.10   0:00.20\n"
    )
    synthetic_b = (
        "USER   PID   TT   %CPU STAT PRI     STIME     UTIME COMMAND\n"
        "nima 49134   ??    0.0 S    46T   0:00.29   0:01.00 /path/eldenring.exe\n"
        "     49134         0.0 R    97R   0:01.10   0:02.25\n"
        "     49134         0.0 S    31T   0:00.10   0:00.20\n"
    )
    parsed_a = parse_ps_m_output(synthetic_a, 49134)
    parsed_b = parse_ps_m_output(synthetic_b, 49134)
    assert len(parsed_a) == 3 and parsed_a[0]["stat"] == "S" and parsed_a[1]["stat"] == "R"
    assert parsed_a[1]["pri"] == "97R" and parsed_a[2]["pri"] == "31T"
    merged, summary = compute_thread_cpu_deltas(parsed_a, parsed_b)
    assert merged[1]["delta_cpu_ms"] == 350.0 and merged[2]["delta_cpu_ms"] == 0.0
    assert summary["threads_with_cpu_delta"] == 1
    print(f"ps -M parser & CPU delta unit test OK: {summary}")

    # Unit test simulated TimeoutExpired partial-stdout preservation
    with tempfile.TemporaryDirectory() as tmpdir:
        out_file = pathlib.Path(tmpdir) / "sample-sim.txt"
        partial_payload = (
            b"Sampling process 99999 for 1 second\n"
            b"    5 Thread_1a2b3c   DispatchQueue_1: com.apple.main-thread\n"
            b"    5 Thread_4d5e6f   WineMain\n"
        )
        sim_exc = subprocess.TimeoutExpired(
            cmd=["sample", "99999", "1", "250", "-file", str(out_file)],
            timeout=30.0,
            output=partial_payload,
            stderr=b"symbolicating partial stacks...",
        )
        with mock.patch("subprocess.run", side_effect=sim_exc) as patched_run:
            res = sample_threads(99999, out_file, timeout_s=30.0)
            called_cmd = patched_run.call_args[0][0]
            assert "-mayDie" not in called_cmd, "-mayDie must remain removed"
        assert res["status"] == "TIMEOUT_PARTIAL"
        assert res["sample_timed_out"] is True
        assert res["sample_timeout_s"] == 30.0
        assert res["sample_stdout_bytes"] == len(partial_payload)
        assert res["sampled_unique_threads"] == 2
        assert res["stderr"] == "symbolicating partial stacks..."
        partial_path = pathlib.Path(res["partial_stdout_path"])
        assert partial_path.exists() and partial_path.read_bytes() == partial_payload
        print(
            f"TimeoutExpired partial-stdout preservation unit test OK: "
            f"status={res['status']}, stdout_bytes={res['sample_stdout_bytes']}, "
            f"unique_threads={res['sampled_unique_threads']}"
        )

    focus = get_frontmost_app()
    print(f"Focus check OK: frontmost={focus['frontmost_app']}, window={focus['window_title']}")

    self_pid = os.getpid()
    win_state = get_window_state(self_pid)
    print(f"Window state OK: cg_windows_total={win_state['cg_windows_total']}, front_ls={win_state['lsappinfo_front']}")

    proc_info = inspect_process(self_pid, delta_interval_s=0.1)
    assert proc_info["alive"] is True and len(proc_info["threads"]) >= 1
    print(f"Process inspection OK: pid={self_pid}, summary={proc_info['thread_summary']}")

    print("=== Self-Test PASSED ===")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="FG-Metal R213 Hardened Freeze Witness")
    parser.add_argument("--selftest", action="store_true", help="Run offline selftest without game")
    parser.add_argument("--pid", type=int, help="Target process PID to inspect")
    parser.add_argument("--observer-log", type=str, help="Path to observer log")
    parser.add_argument("--out-dir", type=str, default=".", help="Directory to store witness artifacts")
    parser.add_argument("--sample-threads", action="store_true", help="Attempt bounded short thread sample")
    parser.add_argument(
        "--sample-duration",
        type=int,
        default=1,
        help="Sampling duration in seconds for /usr/bin/sample (default: 1)",
    )
    parser.add_argument(
        "--sample-timeout",
        type=float,
        default=DEFAULT_SAMPLE_TIMEOUT_S,
        help=f"Timeout in seconds for /usr/bin/sample (default: {DEFAULT_SAMPLE_TIMEOUT_S})",
    )
    args = parser.parse_args()

    if args.selftest:
        return run_selftest()

    t_start = time.monotonic()
    out_dir = pathlib.Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    timestamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    report: Dict[str, Any] = {"witness_timestamp_utc": timestamp}

    # 1. Pre-collection clock bracket
    brackets_start = sample_clock_bracket("witness_start", samples=3)
    report["clock_bracket"] = brackets_start
    report["clock_bracket_start"] = brackets_start

    # 2. Focus & window/occlusion state
    focus = get_frontmost_app()
    report["focus"] = focus
    report["window_state"] = get_window_state(args.pid)

    # 3. Process & dual-snapshot thread inspection
    if args.pid:
        proc_info = inspect_process(args.pid, delta_interval_s=0.5)
        report["process"] = proc_info
        if args.sample_threads:
            sample_file = out_dir / f"sample-{args.pid}-{timestamp}.txt"
            report["sample_result"] = sample_threads(
                args.pid,
                sample_file,
                timeout_s=args.sample_timeout,
                duration_s=args.sample_duration,
            )

    # 4. Observer log inspection
    if args.observer_log:
        report["observer"] = parse_latest_observer_log(pathlib.Path(args.observer_log))

    # 5. Filtered GPU unified log query
    if args.pid:
        report["gpu_recent_logs"] = query_gpu_system_log(args.pid, window_seconds=180)

    # 6. Post-collection clock bracket
    brackets_end = sample_clock_bracket("witness_end", samples=3)
    report["clock_bracket_end"] = brackets_end
    report["witness_elapsed_s"] = round(time.monotonic() - t_start, 3)

    clock_csv = out_dir / f"clock-map-{timestamp}.csv"
    with clock_csv.open("w", encoding="ascii", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=CLOCK_FIELDS)
        writer.writeheader()
        writer.writerows(brackets_start + brackets_end)
    report["clock_csv"] = str(clock_csv)

    json_out = out_dir / f"witness-{timestamp}.json"
    with json_out.open("w", encoding="utf-8") as f:
        json.dump(report, f, indent=2)

    print(
        f"R213_WITNESS=COMPLETE json={json_out} focus={focus['frontmost_app']} "
        f"elapsed_s={report['witness_elapsed_s']}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
