"""The one way in: a signal array plus a header.

Header (recording.json):

    {"dataset": "treadmill", "subject": "machine-1", "name": "2026-12-07 06:11",
     "sample_rate_hz": 100, "channels": ["ax", "ay", "az"],
     "start": {"clock": "wall", "ns": 1765087890000000000},
     "origin": "free text, where this came from",
     "events": [{"source": "self-report", "label": "walk", "start_ns": 0, "end_ns": 1800000000000}]}

A sample that is missing is a hole: NaN in every channel. Recordings that arrive piece by
piece come in through label/feed.py instead.

Event times are nanoseconds from the start of the recording. clock is "wall"
when start.ns is a real unix time, "synthetic" when the source had no clock.

Duplicates: an identical signal is never stored twice. A signal whose opening
samples match an existing recording (a copy cut to a different length) is
refused unless allow_duplicate is set, and then it is stored with duplicate_of.
allow_duplicate never admits an identical signal: a second copy adds nothing.
"""
from __future__ import annotations

import hashlib
import json
import uuid
from dataclasses import dataclass
from pathlib import Path

import numpy as np

from . import events as ev
from .db import now, tx
from .store import CHUNK, remove_recording, write_recording

FINGERPRINT_SAMPLES = 5000


class Duplicate(Exception):
    def __init__(self, kind: str, existing: dict):
        self.kind, self.existing = kind, existing
        super().__init__(f"{kind} duplicate of {existing['dataset']}/{existing['subject']}/"
                         f"{existing['name']} ({existing['id']})")


@dataclass
class Result:
    id: str
    n_samples: int
    events: int
    duplicate_of: str | None = None


def _hashes(signal: np.ndarray) -> tuple[str, str]:
    full = hashlib.sha256()
    for s in range(0, signal.shape[0], CHUNK):
        full.update(np.ascontiguousarray(signal[s:s + CHUNK], dtype="<f4").tobytes())
    head = np.ascontiguousarray(signal[:FINGERPRINT_SAMPLES], dtype="<f4").tobytes()
    return full.hexdigest(), hashlib.sha256(head).hexdigest()


def check_header(h: dict, n_channels: int) -> None:
    for key in ("dataset", "subject", "name", "sample_rate_hz", "channels", "start"):
        if key not in h:
            raise ValueError(f"header is missing {key!r}")
    if not h["channels"]:
        raise ValueError("header names no channels")
    if len(h["channels"]) != n_channels:
        raise ValueError(f"header names {len(h['channels'])} channels, signal has {n_channels}")
    if not h["sample_rate_hz"] > 0:
        raise ValueError("sample_rate_hz must be positive")
    if h["start"].get("clock") not in ("wall", "synthetic"):
        raise ValueError("start.clock must be 'wall' or 'synthetic'")
    int(h["start"]["ns"])


def check_samples(block: np.ndarray) -> None:
    """A hole is NaN in every channel. Anything else that is not a number is a mistake."""
    nan = np.isnan(block)
    if np.isinf(block).any() or (nan.any(axis=1) != nan.all(axis=1)).any():
        raise ValueError("a sample is either finite in every channel or, for a hole, NaN in every channel")


def ingest(conn, root: Path, header: dict, signal: np.ndarray, by: str,
           allow_duplicate: bool = False) -> Result:
    if signal.ndim != 2 or signal.shape[0] == 0:
        raise ValueError(f"signal must be (n_samples, n_channels), got {signal.shape}")
    check_header(header, signal.shape[1])
    for s in range(0, signal.shape[0], CHUNK):
        check_samples(np.asarray(signal[s:s + CHUNK]))
    sha, fp = _hashes(signal)

    same = conn.execute("SELECT * FROM recordings WHERE sha256=?", (sha,)).fetchone()
    if same:
        raise Duplicate("exact", dict(same))
    near = conn.execute("SELECT * FROM recordings WHERE fingerprint=? AND duplicate_of IS NULL",
                        (fp,)).fetchone()
    head = np.asarray(signal[:FINGERPRINT_SAMPLES])
    flat = np.isnan(head).all() or float(np.nanstd(head)) < 1e-6
    if near and not flat and not allow_duplicate:
        raise Duplicate("overlapping", dict(near))
    clash = conn.execute("SELECT id FROM recordings WHERE dataset=? AND subject=? AND name=?",
                         (header["dataset"], header["subject"], header["name"])).fetchone()
    if clash:
        raise ValueError(f"{header['dataset']}/{header['subject']}/{header['name']} already exists")

    rec_id = "rec_" + uuid.uuid4().hex[:12]
    d = root / rec_id
    try:
        levels = write_recording(d, signal)
        n = 0
        with tx(conn):
            conn.execute(
                "INSERT INTO recordings (id, dataset, subject, name, sample_rate_hz, channels, n_samples,"
                " clock, start_ns, levels, sha256, fingerprint, duplicate_of, origin, created_at)"
                " VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                (rec_id, header["dataset"], header["subject"], header["name"], float(header["sample_rate_hz"]),
                 json.dumps(list(header["channels"])), int(signal.shape[0]), header["start"]["clock"],
                 int(header["start"]["ns"]), levels, sha, fp,
                 near["id"] if (near and not flat) else None, header.get("origin"), now()))
            for e in header.get("events", []):
                ev.insert(conn, rec_id, e["source"], e["label"], int(e["start_ns"]), int(e["end_ns"]),
                          e.get("note"), by, op="import")
                n += 1
    except BaseException:
        remove_recording(d)
        raise
    return Result(rec_id, int(signal.shape[0]), n, near["id"] if (near and not flat) else None)


def runs(mask: np.ndarray) -> list[tuple[int, int]]:
    """[start, end) sample ranges where mask is true."""
    m = np.asarray(mask).astype(np.int8)
    edges = np.flatnonzero(np.diff(np.concatenate(([0], m, [0]))))
    return list(zip(edges[::2].tolist(), edges[1::2].tolist()))


def to_ns(sample: int, rate: float) -> int:
    return round(sample * 1e9 / rate)


def to_sample(ns: int, rate: float) -> int:
    return round(ns * rate / 1e9)


def read_dir(path: Path) -> tuple[dict, np.ndarray]:
    """A recording directory: recording.json plus signal.npy."""
    header = json.loads((path / "recording.json").read_text())
    signal = np.load(path / "signal.npy", mmap_mode="r")
    return header, signal
