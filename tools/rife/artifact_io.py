"""Regular-file input and same-directory publication for offline RIFE tools."""

from __future__ import annotations

import os
import stat
import tempfile
from collections.abc import Iterator
from contextlib import ExitStack, contextmanager
from pathlib import Path
from typing import BinaryIO


@contextmanager
def regular_input(path: Path) -> Iterator[BinaryIO]:
    # Check the open descriptor. A pre-open is_file() check alone can race a
    # replacement with a FIFO, which would then block indefinitely on open.
    def opener(name, flags):
        return os.open(name, flags | getattr(os, "O_NONBLOCK", 0))

    with open(path, "rb", opener=opener) as source:
        if not stat.S_ISREG(os.fstat(source.fileno()).st_mode):
            raise ValueError(f"expected a regular file: {path}")
        yield source


def output_path(path: Path) -> Path:
    """Anchor the parent before checking input aliases, without following a leaf symlink."""
    return path.parent.resolve() / path.name


@contextmanager
def staged_outputs(*paths: Path, private: bool = False) -> Iterator[list[BinaryIO]]:
    """Finish every write and fsync before renaming any member of a group.

    Each rename is atomic. Filesystems do not provide one rename for a pair.
    """
    parent = paths[0].parent.resolve()
    parent.mkdir(parents=True, exist_ok=True)
    if any(path.parent != paths[0].parent for path in paths):
        raise ValueError("grouped outputs must share a directory")
    destinations = [parent / path.name for path in paths]
    # A short private staging directory handles long destination basenames
    # and keeps temporary names isolated from concurrent writers.
    with tempfile.TemporaryDirectory(dir=parent, prefix=".rife-") as directory:
        staged = [Path(directory) / str(index) for index in range(len(paths))]
        with ExitStack() as files:
            streams = []
            for target, temporary in zip(destinations, staged, strict=True):
                try:
                    mode = target.lstat().st_mode
                except FileNotFoundError:
                    mode = None
                if mode is not None and not stat.S_ISREG(mode):
                    raise ValueError(f"output must be a regular file: {target}")
                stream = files.enter_context(temporary.open("xb"))
                if private:
                    temporary.chmod(0o600)
                elif mode is not None and os.name == "posix":
                    temporary.chmod(mode & 0o666)
                streams.append(stream)
            yield streams
            for stream in streams:
                stream.flush()
                os.fsync(stream.fileno())
        # Windows requires closed handles before replacement.
        for temporary, target in zip(staged, destinations, strict=True):
            os.replace(temporary, target)


@contextmanager
def atomic_output(path: Path) -> Iterator[BinaryIO]:
    with staged_outputs(path) as streams:
        yield streams[0]
