"""Recording storage: a flat float32 signal plus a min/max pyramid, read as fixed-size tiles.

Layout of one recording directory:

    signal.f32   samples, shape (n, c), float32, C order
    L1.f32 ...   level k >= 1, shape (ceil(n / 8**k), c, 2): per bin (min, max)

Level k summarises FANOUT**k samples per bin. Levels are built until one tile
holds the whole recording, so the coarsest level is always a single tile.
A tile is TILE consecutive bins (or samples, at level 0) and never changes once
written, so clients may cache it forever.
"""
from __future__ import annotations

import math
import shutil
from collections import OrderedDict
from pathlib import Path
from threading import Lock

import numpy as np

FANOUT = 8
TILE = 1024
CHUNK = 1 << 20  # samples per write/reduce chunk; bounds memory on long recordings


def n_levels(n: int) -> int:
    """Levels 0..L-1 such that level L-1 fits in one tile."""
    levels = 1
    while math.ceil(n / FANOUT ** (levels - 1)) > TILE:
        levels += 1
    return levels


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
        step = CHUNK - CHUNK % FANOUT
        for s in range(0, n_prev, step):
            block = np.asarray(prev[s:s + step])
            lo = block if block.ndim == 2 else block[..., 0]
            hi = block if block.ndim == 2 else block[..., 1]
            m = block.shape[0]
            full = m - m % FANOUT
            b0 = s // FANOUT
            if full:
                cur[b0:b0 + full // FANOUT, :, 0] = lo[:full].reshape(-1, FANOUT, c).min(axis=1)
                cur[b0:b0 + full // FANOUT, :, 1] = hi[:full].reshape(-1, FANOUT, c).max(axis=1)
            if m % FANOUT:
                cur[b0 + full // FANOUT, :, 0] = lo[full:].min(axis=0)
                cur[b0 + full // FANOUT, :, 1] = hi[full:].max(axis=0)
        cur.flush()
        prev = cur
    return levels


def remove_recording(directory: Path) -> None:
    shutil.rmtree(directory, ignore_errors=True)


class Store:
    """Read side. Keeps a bounded set of memory maps open."""

    def __init__(self, root: Path, max_open: int = 64):
        self.root = root
        self._maps: OrderedDict[tuple[str, int], np.memmap] = OrderedDict()
        self._max_open = max_open
        self._lock = Lock()

    def dir(self, rec_id: str) -> Path:
        return self.root / rec_id

    def _map(self, rec_id: str, level: int, n: int, c: int) -> np.memmap:
        key = (rec_id, level)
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
