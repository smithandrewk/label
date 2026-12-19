"""Ingest rawdog .pt files: {X: float32 (n, 3), y: int64 (n,)} at 50 Hz, one folder per participant.

    uv run python converters/rawdog_pt.py /path/to/data P05 P08 [--dataset smoking]

The files carry no clock, so recordings get a synthetic start of 0. Runs of y == 1
become events from source "self-report" with label "smoking". After ingest, the
y rebuilt from those events is compared to the file's y and any mismatch is an
error, so a converter bug can't pass silently.
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

import numpy as np

from label import db
from label.app import Settings
from label.cli import rebuild_y
from label.ingest import Duplicate, ingest, runs, to_ns
from label.ptfile import load

RATE = 50.0


def main(argv=None):
    p = argparse.ArgumentParser()
    p.add_argument("root", type=Path)
    p.add_argument("participants", nargs="+", help="P05 for a whole folder, P13/32 for one file")
    p.add_argument("--dataset", default="smoking")
    p.add_argument("--data")
    p.add_argument("--allow-duplicate", action="store_true")
    a = p.parse_args(argv)

    s = Settings(a.data)
    s.rec_root.mkdir(parents=True, exist_ok=True)
    db.init(s.db_path)
    c = db.connect(s.db_path)
    bad = 0
    for pid in a.participants:
        if "/" in pid:  # a single file, e.g. P13/32
            pid, stem = pid.split("/")
            files = [a.root / pid / f"{stem}.pt"]
        else:
            files = sorted((a.root / pid).glob("*.pt"), key=lambda f: int(re.sub(r"\D", "", f.stem) or 0))
        for f in files:
            obj = load(f)
            X, y = obj["X"], np.asarray(obj["y"])
            header = {
                "dataset": a.dataset, "subject": pid, "name": f.stem,
                "sample_rate_hz": RATE, "channels": ["x", "y", "z"],
                "start": {"clock": "synthetic", "ns": 0},
                "origin": f"rawdog {pid}/{f.name}",
                "events": [{"source": "self-report", "label": "smoking",
                            "start_ns": to_ns(s0, RATE), "end_ns": to_ns(s1, RATE)} for s0, s1 in runs(y == 1)],
            }
            try:
                r = ingest(c, s.rec_root, header, X, "converter:rawdog_pt", allow_duplicate=a.allow_duplicate)
            except Duplicate as e:
                print(f"{pid}/{f.name}: refused, {e}")
                continue
            back = rebuild_y(c, r.id, "self-report")
            ok = np.array_equal(back, (y == 1).astype(np.int64))
            bad += not ok
            print(f"{pid}/{f.name} -> {r.id}  {r.n_samples} samples  {r.events} events  "
                  f"y rebuild {'exact' if ok else 'MISMATCH'}"
                  + (f"  duplicate of {r.duplicate_of}" if r.duplicate_of else ""))
    if bad:
        print(f"{bad} recordings did not rebuild y exactly", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
