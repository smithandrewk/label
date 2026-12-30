"""Event changes. Every change is one row update guarded by a version, plus one edit log row.

A client sends the version it last saw. If the row moved on since, the change is
refused (Conflict) instead of overwriting it, so two tabs can never silently undo
each other. Only events whose source is the current user can be changed; every
other source (self report, detectors, models) is read only.
"""
from __future__ import annotations

import json
import sqlite3
import uuid

from .db import now, tx

FIELDS = ("label", "start_ns", "end_ns", "note")


class Conflict(Exception):
    def __init__(self, current: dict | None):
        super().__init__("event changed since it was read")
        self.current = current


class NotFound(Exception):
    pass


class Forbidden(Exception):
    pass


class Invalid(ValueError):
    pass


def as_dict(row: sqlite3.Row | None) -> dict | None:
    if row is None:
        return None
    d = dict(row)
    d["deleted"] = bool(d["deleted"])
    return d


def _state(d: dict) -> str:
    return json.dumps({k: d[k] for k in ("recording_id", "source", "label", "start_ns", "end_ns",
                                          "note", "version", "deleted")}, sort_keys=True)


def _log(conn, op: str, before: dict | None, after: dict, by: str) -> None:
    conn.execute(
        "INSERT INTO edits (event_id, recording_id, op, before, after, by, at) VALUES (?,?,?,?,?,?,?)",
        (after["id"], after["recording_id"], op, _state(before) if before else None, _state(after), by, now()),
    )


def _recording(conn, rec_id: str) -> sqlite3.Row:
    rec = conn.execute("SELECT id, dataset, n_samples, sample_rate_hz FROM recordings WHERE id=?",
                       (rec_id,)).fetchone()
    if rec is None:
        raise NotFound(f"recording {rec_id}")
    return rec


def duration_ns(rec) -> int:
    return round(rec["n_samples"] * 1e9 / rec["sample_rate_hz"])


def _validate(conn, rec, label: str, start_ns: int, end_ns: int, layer: bool = False) -> None:
    if not isinstance(start_ns, int) or not isinstance(end_ns, int):
        raise Invalid("start_ns and end_ns must be integers")
    if not 0 <= start_ns < end_ns <= duration_ns(rec):
        raise Invalid(f"event [{start_ns}, {end_ns}) is outside the recording or empty")
    if not label:
        raise Invalid("label is required")
    _ensure_label(conn, rec["dataset"], label, layer)


PALETTE = ["#d1495b", "#2e86ab", "#3b8f4f", "#e09f3e", "#7b4ea3", "#1f9e89", "#c4573a", "#5c6ac4"]


def _ensure_label(conn, dataset: str, name: str, layer: bool = False) -> None:
    row = conn.execute("SELECT layer_only FROM labels WHERE dataset=? AND name=?", (dataset, name)).fetchone()
    if row:
        if row["layer_only"] and not layer:
            conn.execute("UPDATE labels SET layer_only=0 WHERE dataset=? AND name=?", (dataset, name))
        return
    n = conn.execute("SELECT COUNT(*) FROM labels WHERE dataset=?", (dataset,)).fetchone()[0]
    conn.execute("INSERT INTO labels (dataset, name, color, ord, layer_only) VALUES (?,?,?,?,?)",
                 (dataset, name, PALETTE[n % len(PALETTE)], n, int(layer)))


def get(conn, event_id: str) -> dict | None:
    return as_dict(conn.execute("SELECT * FROM events WHERE id=?", (event_id,)).fetchone())


def insert(conn, rec_id: str, source: str, label: str, start_ns: int, end_ns: int,
           note: str | None, by: str, op: str = "create", layer: bool = False) -> dict:
    """Insert inside an open transaction."""
    rec = _recording(conn, rec_id)
    _validate(conn, rec, label, start_ns, end_ns, layer)
    t = now()
    ev = {"id": "ev_" + uuid.uuid4().hex[:16], "recording_id": rec_id, "source": source,
          "label": label, "start_ns": start_ns, "end_ns": end_ns, "note": note, "version": 1,
          "deleted": False, "created_at": t, "updated_at": t}
    conn.execute(
        "INSERT INTO events (id, recording_id, source, label, start_ns, end_ns, note, version, deleted,"
        " created_at, updated_at) VALUES (:id,:recording_id,:source,:label,:start_ns,:end_ns,:note,"
        ":version,0,:created_at,:updated_at)", ev)
    _log(conn, op, None, ev, by)
    return ev


def create(conn, rec_id: str, user: str, label: str, start_ns: int, end_ns: int,
           note: str | None = None) -> dict:
    with tx(conn):
        return insert(conn, rec_id, user, label, start_ns, end_ns, note, user)


def copy(conn, rec_id: str, event_ids: list[str], user: str) -> list[dict]:
    """Copy events (from any source) of one recording into the user's layer, in one transaction."""
    out = []
    with tx(conn):
        for eid in event_ids:
            src = get(conn, eid)
            if src is None or src["deleted"] or src["recording_id"] != rec_id:
                raise NotFound(f"event {eid} in recording {rec_id}")
            out.append(insert(conn, src["recording_id"], user, src["label"], src["start_ns"],
                              src["end_ns"], src["note"], user))
    return out


def _change(conn, event_id: str, version: int, user: str, op: str, changes: dict) -> dict:
    with tx(conn):
        cur = get(conn, event_id)
        if cur is None:
            raise NotFound(f"event {event_id}")
        if cur["source"] != user:
            raise Forbidden(f"events from {cur['source']} are read only")
        if cur["version"] != version:
            raise Conflict(cur)
        new = {**cur, **changes, "version": version + 1, "updated_at": now()}
        if op == "update":
            _validate(conn, _recording(conn, cur["recording_id"]), new["label"], new["start_ns"], new["end_ns"])
        n = conn.execute(
            "UPDATE events SET label=?, start_ns=?, end_ns=?, note=?, deleted=?, version=?, updated_at=?"
            " WHERE id=? AND version=?",
            (new["label"], new["start_ns"], new["end_ns"], new["note"], int(new["deleted"]),
             new["version"], new["updated_at"], event_id, version)).rowcount
        if n != 1:  # cannot happen under BEGIN IMMEDIATE, but never write blind
            raise Conflict(get(conn, event_id))
        _log(conn, op, cur, new, user)
        return new


def update(conn, event_id: str, version: int, user: str, **fields) -> dict:
    changes = {k: v for k, v in fields.items() if k in FIELDS}
    if not changes:
        raise Invalid("nothing to change")
    return _change(conn, event_id, version, user, "update", changes)


def delete(conn, event_id: str, version: int, user: str) -> dict:
    return _change(conn, event_id, version, user, "delete", {"deleted": True})


def restore(conn, event_id: str, version: int, user: str) -> dict:
    return _change(conn, event_id, version, user, "restore", {"deleted": False})


def for_recording(conn, rec_id: str, include_deleted: bool = False) -> list[dict]:
    q = "SELECT * FROM events WHERE recording_id=?" + ("" if include_deleted else " AND deleted=0")
    return [as_dict(r) for r in conn.execute(q + " ORDER BY start_ns", (rec_id,))]


def history(conn, event_id: str) -> list[dict]:
    rows = conn.execute("SELECT * FROM edits WHERE event_id=? ORDER BY seq", (event_id,))
    return [{**dict(r), "before": json.loads(r["before"]) if r["before"] else None,
             "after": json.loads(r["after"])} for r in rows]
