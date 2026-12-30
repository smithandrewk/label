"""Recording storage: a flat float32 signal plus a min/max pyramid, read as fixed-size tiles.

Layout of one recording directory:

    signal.f32   samples, shape (n, c), float32, C order
    L1.f32 ...   level k >= 1, shape (ceil(n / 8**k), c, 2): per bin (min, max)

Level k summarises FANOUT**k samples per bin. Levels are built until one tile
holds the whole recording, so the coarsest level is always a single tile.
A tile is TILE consecutive bins (or samples, at level 0). Once it is full it never
changes, so clients may cache it forever; `rev` counts the exception, see write_samples.

A hole is a sample that is NaN in every channel. A bin is NaN only when all of it is.
"""
from __future__ import annotations

import math
import os
import shutil
from collections import OrderedDict
from pathlib import Path
from threading import Lock

import numpy as np

FANOUT = 8
TILE = 1024
FILLING = "filling"     # a note next to the signal, there while holes are being filled
CHUNK = 1 << 20  # samples per write/reduce chunk; bounds memory on long recordings


def n_levels(n: int) -> int:
    """Levels 0..L-1 such that level L-1 fits in one tile."""
    levels = 1
    while math.ceil(n / FANOUT ** (levels - 1)) > TILE:
        levels += 1
    return levels


def _reduce(prev: np.ndarray, cur: np.ndarray, b0: int, b1: int) -> None:
    """Bins [b0, b1) of a level from the level below it: (n, c) samples or (n, c, 2) bins."""
    step = CHUNK // FANOUT
    for b in range(b0, b1, step):
        block = np.asarray(prev[b * FANOUT:min(b1, b + step) * FANOUT])
        at = np.arange(0, block.shape[0], FANOUT)
        # fmin and fmax skip NaN, so a hole only shows in a bin that holds nothing else
        cur[b:b + len(at), :, 0] = np.fmin.reduceat(block if block.ndim == 2 else block[..., 0], at, axis=0)
        cur[b:b + len(at), :, 1] = np.fmax.reduceat(block if block.ndim == 2 else block[..., 1], at, axis=0)


def write_samples(directory: Path, n: int, start: int, block: np.ndarray) -> tuple[int, int, int]:
    """Put block at sample `start` of a recording of n samples. Past the end it makes the recording
    longer. Before the end it only goes into holes: a sample that is there never changes.
    Returns the new length, the new number of levels, and how many holes were filled."""
    if not 0 <= start <= n:
        raise ValueError(f"samples must start at or before the end ({n}), not at {start}")
    m, c = block.shape
    end = max(n, start + m)
    raw = np.memmap(directory / "signal.f32", dtype=np.float32, mode="r+" if n else "w+", shape=(end, c))
    old = min(m, n - start)
    was = np.asarray(raw[start:start + old])
    fill = np.isnan(was).all(axis=1) & ~np.isnan(block[:old]).all(axis=1)
    if fill.any():              # old samples are about to change: if this dies halfway, mend() has to know where
        a, z = _unfinished(directory) or (start, start + old)
        with open(directory / (FILLING + ".new"), "w") as f:
            f.write(f"{min(a, start)} {max(z, start + old)}")
            f.flush()
            os.fsync(f.fileno())
        os.replace(f.name, directory / FILLING)
    raw[start:start + old][fill] = block[:old][fill]
    raw[start + old:start + m] = block[old:]
    raw.flush()
    _pyramid(directory, raw, n, start, start + m)
    return end, n_levels(end), int(fill.sum())


def _unfinished(directory: Path) -> tuple[int, int] | None:
    try:
        a, z = map(int, (directory / FILLING).read_text().split())
    except FileNotFoundError:
        return None
    return a, z


def mend(directory: Path, n: int, c: int) -> bool:
    """Finish a fill that never got to its end: the levels above those samples may not know of them yet, and a
    client may have cached a mixture. True if there was one, and then `rev` has to go up."""
    span = _unfinished(directory)
    if span:
        raw = np.memmap(directory / "signal.f32", dtype=np.float32, mode="r+", shape=(n, c))
        _pyramid(directory, raw, n, *span)
    return span is not None


def filled(directory: Path) -> None:
    """Call once the new `rev` is committed."""
    (directory / FILLING).unlink(missing_ok=True)


def _pyramid(directory: Path, raw: np.ndarray, n: int, a: int, z: int) -> None:
    """Bring every level up to date for samples [a, z) of raw. n is how long the recording was before."""
    (end, c), had, prev = raw.shape, n_levels(n), raw
    n_k = end
    for k in range(1, n_levels(end)):
        n_k = math.ceil(n_k / FANOUT)
        a, z = a // FANOUT, min(n_k, math.ceil(z / FANOUT))
        cur = np.memmap(directory / f"L{k}.f32", dtype=np.float32, mode="r+" if k < had else "w+", shape=(n_k, c, 2))
        if k >= had:            # a level the recording was too short for until now
            a, z = 0, n_k
        _reduce(prev, cur, a, z)
        cur.flush()
        prev = cur


def write_recording(directory: Path, signal: np.ndarray) -> int:
    """Write signal and its pyramid into directory. Returns the number of levels."""
    n, c = signal.shape
    directory.mkdir(parents=True, exist_ok=True)
    raw = np.memmap(directory / "signal.f32", dtype=np.float32, mode="w+", shape=(n, c))
    for s in range(0, n, CHUNK):
        raw[s:s + CHUNK] = signal[s:s + CHUNK]
    raw.flush()

    levels = n_levels(n)
    prev = raw  # level k-1, as (n_prev, c) samples or (n_prev, c, 2) bins
    for k in range(1, levels):
        n_prev = prev.shape[0]
        n_k = math.ceil(n_prev / FANOUT)
        cur = np.memmap(directory / f"L{k}.f32", dtype=np.float32, mode="w+", shape=(n_k, c, 2))
        _reduce(prev, cur, 0, n_k)
        cur.flush()
        prev = cur
    return levels


def remove_recording(directory: Path) -> None:
    shutil.rmtree(directory, ignore_errors=True)


class Store:
    """Read side. Keeps a bounded set of memory maps open."""

    def __init__(self, root: Path, max_open: int = 64):
        self.root = root
        self._maps: OrderedDict[tuple[str, int, int], np.memmap] = OrderedDict()
        self._max_open = max_open
        self._lock = Lock()

    def dir(self, rec_id: str) -> Path:
        return self.root / rec_id

    def _map(self, rec_id: str, level: int, n: int, c: int) -> np.memmap:
        key = (rec_id, level, n)        # n too: a growing recording needs a longer map
        with self._lock:
            m = self._maps.get(key)
            if m is not None:
                self._maps.move_to_end(key)
                return m
            d = self.dir(rec_id)
            if level == 0:
                m = np.memmap(d / "signal.f32", dtype=np.float32, mode="r", shape=(n, c))
            else:
                n_k = math.ceil(n / FANOUT ** level)
                m = np.memmap(d / f"L{level}.f32", dtype=np.float32, mode="r", shape=(n_k, c, 2))
            self._maps[key] = m
            if len(self._maps) > self._max_open:
                self._maps.popitem(last=False)
            return m

    def tile(self, rec_id: str, level: int, index: int, n: int, c: int) -> tuple[bytes, int]:
        """Bytes of one tile and its length in bins (samples at level 0)."""
        m = self._map(rec_id, level, n, c)
        a = m[index * TILE:(index + 1) * TILE]
        return np.ascontiguousarray(a).tobytes(), a.shape[0]

    def signal(self, rec_id: str, n: int, c: int) -> np.memmap:
        return self._map(rec_id, 0, n, c)

    def forget(self, rec_id: str) -> None:
        with self._lock:
            for key in [k for k in self._maps if k[0] == rec_id]:
                del self._maps[key]
