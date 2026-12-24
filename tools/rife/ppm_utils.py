"""Small strict P6 PPM reader/writer shared by the RIFE fixture tools."""

from __future__ import annotations

import hashlib
import os
from pathlib import Path

from artifact_io import atomic_output, regular_input


# Match the maximum frame dimensions of the Metal C API.
MAX_DIMENSION = 16384


def _validate_size(width: int, height: int) -> None:
    if not (1 <= width <= MAX_DIMENSION and 1 <= height <= MAX_DIMENSION):
        raise ValueError(f"PPM width and height must be in 1..{MAX_DIMENSION}")


def _token(data: bytes, offset: int) -> tuple[bytes, int]:
    length = len(data)
    while offset < length:
        byte = data[offset]
        if byte in b" \t\r\n\v\f":
            offset += 1
            continue
        if byte == ord("#"):
            newline = data.find(b"\n", offset + 1)
            if newline < 0:
                raise ValueError("unterminated comment in PPM header")
            offset = newline + 1
            continue
        break

    start = offset
    while offset < length and data[offset] not in b" \t\r\n\v\f#":
        offset += 1
    if start == offset:
        raise ValueError("truncated PPM header")
    return data[start:offset], offset


def read_ppm(path: Path) -> tuple[int, int, bytes]:
    """Read an 8-bit binary RGB P6 PPM, rejecting truncated or trailing data."""
    with regular_input(path) as source:
        # Bound header parsing even for a malformed or sparse multi-GB file.
        data = source.read(64 * 1024)
        tokens: list[bytes] = []
        offset = 0
        for _ in range(4):
            value, offset = _token(data, offset)
            tokens.append(value)

        if tokens[0] != b"P6":
            raise ValueError(f"{path}: expected binary P6 PPM")
        if not all(token.isdigit() for token in tokens[1:]):
            raise ValueError(f"{path}: invalid PPM dimensions or maxval")
        width, height, maxval = map(int, tokens[1:])
        _validate_size(width, height)
        if maxval != 255:
            raise ValueError(f"{path}: expected maxval 255")

        # Skip only the required separator. The first sample can be whitespace.
        if offset >= len(data) or data[offset] not in b" \t\r\n\v\f":
            raise ValueError(f"{path}: missing PPM raster separator or header exceeds 64 KiB")
        expected = width * height * 3
        size = os.fstat(source.fileno()).st_size
        # A lone CR separator can also precede a 0x0a sample.
        crlf = data[offset:offset + 2] == b"\r\n" and size - offset == expected + 2
        offset += 2 if crlf else 1
        actual = size - offset
        if actual != expected:
            raise ValueError(f"{path}: expected {expected} raster bytes for {width}x{height}, got {actual}")
        source.seek(offset)
        raster = source.read(expected)
        if len(raster) != expected or source.read(1):
            raise ValueError(f"{path}: raster size changed during read")
    return width, height, raster


def write_ppm(path: Path, width: int, height: int, rgb: bytes) -> str:
    """Publish the PPM and return the digest of this writer's exact bytes."""
    _validate_size(width, height)
    expected_bytes = width * height * 3
    if len(rgb) != expected_bytes:
        raise ValueError(f"expected {expected_bytes} RGB bytes, got {len(rgb)}")
    data = f"P6\n{width} {height}\n255\n".encode("ascii") + rgb
    with atomic_output(path) as output:
        output.write(data)
    return hashlib.sha256(data).hexdigest()
