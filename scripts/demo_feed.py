"""A made up sensor that is still running: today since midnight at 25 Hz, growing as you watch,
with holes, a stretch of averages and two read only layers. For trying what a growing recording
looks like, against a server started on demo data:

    uv run python scripts/demo_feed.py [--server http://127.0.0.1:8510] [--every 5] [--once]
"""
from __future__ import annotations

import argparse
import json
import time
import urllib.error
import urllib.request
from datetime import datetime
from zoneinfo import ZoneInfo

import numpy as np

RATE = 25
BLOCK = 60 * RATE       # noise is seeded per minute, so any stretch can be made again and comes out the same
HOLES = [(1.07, 1.24, "no signal"), (6.9, 7.65, "charging"), (9.51, 9.53, "no signal"), (13.2, 13.31, "no signal")]
AVERAGES = [(4.0, 4.6)]
WALKS = [(8.1, 8.45), (9.05, 9.12), (12.02, 12.4), (17.3, 17.9), (20.1, 20.2)]
ASLEEP = [(0.2, 1.07), (1.24, 6.6)]


def minute(k: int) -> np.ndarray:
    rng = np.random.default_rng(k)
    t = (k * BLOCK + np.arange(BLOCK)) / RATE
    h = t / 3600
    asleep = any(a <= h[0] < b for a, b in ASLEEP)
    pose = np.stack([np.sin(t / 7000 + p) * 0.6 + np.sin(t / 911 + 2 * p) * (0 if asleep else 0.3) for p in (0, 2.1, 4.2)], 1)
    x = pose + rng.normal(0, 0.004 if asleep else 0.03, (BLOCK, 3))
    if not asleep:
        for _ in range(rng.poisson(5)):         # reaching for something
            i, w = rng.integers(0, BLOCK - 80), int(rng.integers(20, 80))
            x[i:i + w] += np.hanning(w)[:, None] * rng.normal(0, 0.7, 3)
    for a, b in WALKS:
        on = (h >= a) & (h < b)
        x[on] += (np.sin(2 * np.pi * 1.8 * t[on]) * 0.5)[:, None] * [1, 0.6, 0.3] + rng.normal(0, 0.08, (on.sum(), 3))
    out = np.concatenate([x, np.zeros((BLOCK, 1))], 1).astype("<f4")
    for a, b in AVERAGES:
        on = (h >= a) & (h < b)
        if on.any():
            out[on, :3] = np.repeat(out[on, :3].reshape(-1, RATE, 3).mean(1), RATE, 0)
            out[on, 3] = 1
    for a, b, _ in HOLES:
        out[(h >= a) & (h < b)] = np.nan
    return out


def call(method: str, url: str, body, kind="application/json"):
    data = body if isinstance(body, bytes) else json.dumps(body).encode()
    req = urllib.request.Request(url, data=data, method=method, headers={"Content-Type": kind})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.load(r)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--server", default="http://127.0.0.1:8510")
    p.add_argument("--every", type=float, default=5)
    p.add_argument("--tz", default="America/New_York")
    p.add_argument("--once", action="store_true", help="send what there is by now and stop")
    a = p.parse_args()
    midnight = datetime.now(ZoneInfo(a.tz)).replace(hour=0, minute=0, second=0, microsecond=0)
    rec = call("POST", f"{a.server}/api/feeds", {
        "dataset": "demo", "subject": "D02", "name": midnight.strftime("%Y-%m-%d"), "sample_rate_hz": RATE,
        "channels": ["x", "y", "z", "average"], "approx": "average", "tz": a.tz,
        "start": {"clock": "wall", "ns": int(midnight.timestamp()) * 10**9}, "origin": "scripts/demo_feed.py"})
    n, url = rec["n_samples"], f"{a.server}/api/feeds/{rec['id']}"
    print(rec["id"], midnight)
    while True:
        end = int((time.time() - midnight.timestamp()) * RATE)
        while n < end:
            m = min(end, (n // BLOCK + 60) * BLOCK)
            part = np.concatenate([minute(k) for k in range(n // BLOCK, -(-m // BLOCK))])
            n0 = n // BLOCK * BLOCK
            n = call("POST", f"{url}/samples?start={n}", part[n - n0:m - n0].tobytes(), "application/octet-stream")["n_samples"]
        ns = lambda h: min(int(h * 3600 * RATE), n) * 10**9 // RATE  # noqa: E731
        layer = lambda xs: [{"label": x[2], "start_ns": ns(x[0]), "end_ns": ns(x[1])} for x in xs if ns(x[1]) > ns(x[0])]  # noqa: E731
        call("PUT", f"{url}/layers/sensor", {"events": layer(HOLES), "colors": {"no signal": "#8a94a0", "charging": "#c9a227"}})
        call("PUT", f"{url}/layers/sleep", {"events": layer([(*s, "asleep") for s in ASLEEP]), "colors": {"asleep": "#5c6ac4"}})
        if a.once:
            break
        time.sleep(a.every)


if __name__ == "__main__":
    main()
