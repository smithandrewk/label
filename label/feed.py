"""Recordings that arrive piece by piece, from a sensor that is still running.

A feed opens a recording, adds samples to its end, keeps its own read only layers up to
date, and closes it when nothing more will come. The rules that keep labels safe:

- The start never moves, so an event's times keep meaning the same moment.
- A sample that is there never changes. Samples that come late may only fill holes.
- A feed can write layers of its own on recordings a feed made, never the layer of the
  person labeling, and nothing at all on a recording that was ingested whole.
"""
from __future__ import annotations

import json
import uuid
from pathlib import Path
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

import numpy as np

from . import events as ev
from .db import now, tx
from .ingest import check_header, check_samples
from .store import filled, mend, write_samples


class Refused(Exception):
    """The recording is not in the state the feed took it to be. n is how long it is."""

    def __init__(self, message: str, n: int | None = None):
        super().__init__(message)
        self.n = n


def open_recording(conn, root: Path, h: dict):
    """The feed's recording with this dataset, subject and name, made if it is not there yet."""
    check_header(h, len(h["channels"]))
    if h.get("approx") and h["approx"] != h["channels"][-1]:
        raise ValueError("approx must name the last channel")
    if h.get("tz"):
        try:
            ZoneInfo(h["tz"])
        except (ZoneInfoNotFoundError, ValueError, OSError):
            raise ValueError(f"tz must be a time zone like America/New_York, not {h['tz']!r}")
    with tx(conn):
        r = conn.execute("SELECT * FROM recordings WHERE dataset=? AND subject=? AND name=?",
                         (h["dataset"], h["subject"], h["name"])).fetchone()
        if r is None:
            rec_id = "rec_" + uuid.uuid4().hex[:12]
            (root / rec_id).mkdir(parents=True)
            conn.execute(
                "INSERT INTO recordings (id, dataset, subject, name, sample_rate_hz, channels, n_samples, clock,"
                " start_ns, levels, sha256, fingerprint, origin, created_at, feed, tz, approx)"
                " VALUES (?,?,?,?,?,?,0,?,?,1,?,?,?,?,'open',?,?)",
                (rec_id, h["dataset"], h["subject"], h["name"], float(h["sample_rate_hz"]), json.dumps(h["channels"]),
                 h["start"]["clock"], int(h["start"]["ns"]), f"feed:{rec_id}", f"feed:{rec_id}", h.get("origin"),
                 now(), h.get("tz"), h.get("approx")))
            r = conn.execute("SELECT * FROM recordings WHERE id=?", (rec_id,)).fetchone()
        same = (float(h["sample_rate_hz"]), h["channels"], h["start"]["clock"], int(h["start"]["ns"]), h.get("approx"))
        if r["feed"] is None or same != (r["sample_rate_hz"], json.loads(r["channels"]), r["clock"], r["start_ns"], r["approx"]):
            raise Refused(f"{h['dataset']}/{h['subject']}/{h['name']} is there already, and is not this feed's recording")
        if h.get("tz") != r["tz"]:      # only says how times are shown, so it may be put right
            conn.execute("UPDATE recordings SET tz=? WHERE id=?", (h.get("tz"), r["id"]))
            r = conn.execute("SELECT * FROM recordings WHERE id=?", (r["id"],)).fetchone()
    return r


def add(conn, root: Path, rec, start: int, body: bytes) -> dict:
    """Samples from `start` on: past the end they extend the recording, before it they only fill holes."""
    c = len(json.loads(rec["channels"]))
    if not body or len(body) % (4 * c):
        raise ValueError(f"the body must be whole samples of {c} float32")
    block = np.frombuffer(body, dtype="<f4").reshape(-1, c)
    check_samples(block)
    with tx(conn):              # files and row change together; a second writer waits here
        r = conn.execute("SELECT n_samples, levels, rev, feed FROM recordings WHERE id=?", (rec["id"],)).fetchone()
        n = r["n_samples"]
        if r["feed"] is None:
            raise Refused("this recording was ingested whole and never changes", n)
        if not 0 <= start <= n:
            raise Refused(f"the recording ends at {n}; samples from {start} would leave a gap nobody explained", n)
        if r["feed"] == "closed" and start + len(block) > n:
            raise Refused("the recording is closed: its holes can be filled, its end does not move", n)
        mended = mend(root / rec["id"], n, c) if n else False
        end, levels, new = write_samples(root / rec["id"], n, start, block)
        rev = r["rev"] + (new > 0 or mended)
        conn.execute("UPDATE recordings SET n_samples=?, levels=?, rev=? WHERE id=?", (end, levels, rev, rec["id"]))
    filled(root / rec["id"])
    return {"n_samples": end, "levels": levels, "rev": rev, "filled": new}


def close(conn, rec) -> dict:
    with tx(conn):
        if conn.execute("UPDATE recordings SET feed='closed' WHERE id=? AND feed IS NOT NULL", (rec["id"],)).rowcount != 1:
            raise Refused("not a feed's recording", rec["n_samples"])
    return {"feed": "closed"}


def set_layer(conn, rec, source: str, events: list[dict], colors: dict[str, str]) -> dict:
    """Make this layer hold exactly these events. What is there already stays as it is."""
    if rec["feed"] is None:
        raise Refused("this recording was ingested whole; a feed cannot write on it", rec["n_samples"])
    key = lambda e: (e["label"], e["start_ns"], e["end_ns"], e["note"])  # noqa: E731
    with tx(conn):
        have = {key(e): e for e in ev.for_recording(conn, rec["id"]) if e["source"] == source}
        want = {key(e): e for e in events}
        for k in have.keys() - want.keys():
            e = have[k]
            after = {**e, "deleted": True, "version": e["version"] + 1, "updated_at": now()}
            conn.execute("UPDATE events SET deleted=1, version=?, updated_at=? WHERE id=?",
                         (after["version"], after["updated_at"], e["id"]))
            ev._log(conn, "delete", e, after, source)
        for k in want.keys() - have.keys():
            ev.insert(conn, rec["id"], source, *k, source, op="import", layer=True)
        for name, color in colors.items():
            conn.execute("UPDATE labels SET color=? WHERE dataset=? AND name=? AND layer_only=1", (color, rec["dataset"], name))
    return {"events": len(want), "added": len(want.keys() - have.keys()), "removed": len(have.keys() - want.keys())}
