"""Make a synthetic demo recording: 6 h of 3-axis wrist-like signal at 50 Hz with
smoking-like bouts (slow hand-to-mouth pulses) and self-report events that are
deliberately a little off, so there is something to correct.

    uv run python scripts/demo.py [--data DIR]
"""
from __future__ import annotations

import argparse

import numpy as np

from label import db
from label.app import Settings
from label.ingest import ingest, to_ns

RATE = 50


def make(hours: float, seed: int):
    rng = np.random.default_rng(seed)
    n = int(hours * 3600 * RATE)
    t = np.arange(n) / RATE
    x = np.cumsum(rng.normal(0, 0.02, size=(n, 3)), axis=0)
    x -= np.convolve(x[:, 0], np.ones(5001) / 5001, mode="same")[:, None]
    x += rng.normal(0, 0.05, size=(n, 3)) + np.array([0.1, -0.9, 0.3])
    walk = (np.sin(2 * np.pi * t / 1800) > 0.6)
    x[walk] += 0.4 * np.sin(2 * np.pi * 1.8 * t[walk])[:, None] * np.array([1, 0.6, 0.3])
    bouts, reports = [], []
    for start in np.sort(rng.choice(np.arange(600, hours * 3600 - 900), size=int(hours * 1.3), replace=False)):
        dur = rng.uniform(240, 420)
        a, b = int(start * RATE), int((start + dur) * RATE)
        period = rng.uniform(25, 45)
        for p in np.arange(start + 5, start + dur - 5, period):
            i, w = int(p * RATE), int(rng.uniform(1.5, 2.5) * RATE)
            x[i:i + w] += np.hanning(w)[:, None] * np.array([0.9, 1.4, -0.6])
        bouts.append((a, b))
        lag = rng.uniform(-60, 90)
        reports.append((max(0, a + int(lag * RATE)), min(n, b + int(rng.uniform(-30, 120) * RATE))))
    return x.astype(np.float32), reports


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--data")
    a = p.parse_args()
    s = Settings(a.data)
    s.rec_root.mkdir(parents=True, exist_ok=True)
    db.init(s.db_path)
    c = db.connect(s.db_path)
    for i, hours in enumerate([6, 0.5]):
        x, reports = make(hours, i)
        r = ingest(c, s.rec_root, {
            "dataset": "demo", "subject": "D01", "name": f"synthetic-{i}", "sample_rate_hz": RATE,
            "channels": ["x", "y", "z"], "start": {"clock": "wall", "ns": 1765900800 * 10**9 + i * 86400 * 10**9},
            "origin": "scripts/demo.py",
            "events": [{"source": "self-report", "label": "smoking", "start_ns": to_ns(a_, RATE), "end_ns": to_ns(b_, RATE)}
                       for a_, b_ in reports]}, x, "demo")
        print(r)


if __name__ == "__main__":
    main()
