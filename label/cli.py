"""label: ingest | serve | list | export | rebuild-y"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

import numpy as np

from . import db, events
from .app import Settings, create_app
from .ingest import Duplicate, ingest, read_dir, to_sample


def _settings(a) -> Settings:
    s = Settings(a.data, a.user)
    s.rec_root.mkdir(parents=True, exist_ok=True)
    db.init(s.db_path)
    return s


def cmd_ingest(a):
    s = _settings(a)
    c = db.connect(s.db_path)
    failed = 0
    for p in a.paths:
        header, signal = read_dir(Path(p))
        try:
            r = ingest(c, s.rec_root, header, signal, s.user, allow_duplicate=a.allow_duplicate)
            print(f"ingested {p} -> {r.id} ({r.n_samples} samples, {r.events} events"
                  + (f", flagged duplicate of {r.duplicate_of}" if r.duplicate_of else "") + ")")
        except Duplicate as e:
            print(f"refused {p}: {e}", file=sys.stderr)
            failed += 1
    return 1 if failed else 0


def cmd_serve(a):
    import uvicorn
    s = _settings(a)
    uvicorn.run(create_app(s), host=a.host, port=a.port, log_level="warning")


def cmd_list(a):
    s = _settings(a)
    c = db.connect(s.db_path)
    for r in c.execute("SELECT id, dataset, subject, name, n_samples, sample_rate_hz, duplicate_of"
                       " FROM recordings ORDER BY dataset, subject, created_at"):
        hours = r["n_samples"] / r["sample_rate_hz"] / 3600
        dup = f"  duplicate of {r['duplicate_of']}" if r["duplicate_of"] else ""
        print(f"{r['id']}  {r['dataset']}/{r['subject']}/{r['name']}  {hours:.2f} h{dup}")


def rebuild_y(c, rec_id: str, source: str) -> np.ndarray:
    """Per-sample 0/1 from one source's events: 1 inside [start, end)."""
    r = c.execute("SELECT n_samples, sample_rate_hz FROM recordings WHERE id=?", (rec_id,)).fetchone()
    y = np.zeros(r["n_samples"], dtype=np.int64)
    for e in events.for_recording(c, rec_id):
        if e["source"] == source:
            y[to_sample(e["start_ns"], r["sample_rate_hz"]):to_sample(e["end_ns"], r["sample_rate_hz"])] = 1
    return y


def cmd_rebuild_y(a):
    s = _settings(a)
    c = db.connect(s.db_path)
    y = rebuild_y(c, a.recording, a.source)
    np.save(a.out, y)
    print(f"wrote {a.out}: {len(y)} samples, {int(y.sum())} positive")


def main(argv=None):
    p = argparse.ArgumentParser(prog="label")
    p.add_argument("--data", help="data directory (default $LABEL_DATA or ./data)")
    p.add_argument("--user", help="your name as an event source (default $LABEL_USER or andrew)")
    sub = p.add_subparsers(dest="cmd", required=True)

    i = sub.add_parser("ingest", help="ingest recording directories (recording.json + signal.npy)")
    i.add_argument("paths", nargs="+")
    i.add_argument("--allow-duplicate", action="store_true", help="admit a re-cut copy (never an identical one)")
    i.set_defaults(fn=cmd_ingest)

    v = sub.add_parser("serve")
    v.add_argument("--host", default="127.0.0.1")
    v.add_argument("--port", type=int, default=8510)
    v.set_defaults(fn=cmd_serve)

    sub.add_parser("list").set_defaults(fn=cmd_list)

    y = sub.add_parser("rebuild-y", help="per-sample 0/1 array from one source's events")
    y.add_argument("recording")
    y.add_argument("--source", default="self-report")
    y.add_argument("--out", required=True)
    y.set_defaults(fn=cmd_rebuild_y)

    a = p.parse_args(argv)
    sys.exit(a.fn(a) or 0)


if __name__ == "__main__":
    main()
