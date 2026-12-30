"""SQLite metadata: recordings, labels, events and the append-only edit log."""
from __future__ import annotations

import sqlite3
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path

SCHEMA_VERSION = 2

SCHEMA = """
CREATE TABLE recordings (
  id             TEXT PRIMARY KEY,
  dataset        TEXT NOT NULL,
  subject        TEXT NOT NULL,
  name           TEXT NOT NULL,
  sample_rate_hz REAL NOT NULL,
  channels       TEXT NOT NULL,          -- JSON list of channel names
  n_samples      INTEGER NOT NULL,
  clock          TEXT NOT NULL,          -- 'wall' (start_ns is unix ns) or 'synthetic'
  start_ns       INTEGER NOT NULL,
  levels         INTEGER NOT NULL,
  sha256         TEXT NOT NULL UNIQUE,
  fingerprint    TEXT NOT NULL,          -- hash of the opening samples, catches re-cut copies
  duplicate_of   TEXT REFERENCES recordings(id),
  origin         TEXT,                   -- free text: where the converter read it from
  created_at     TEXT NOT NULL,
  feed           TEXT,                   -- NULL: ingested once. 'open': still growing at its end. 'closed': done growing
  rev            INTEGER NOT NULL DEFAULT 0,  -- raised when holes are filled, the only change to samples already there
  tz             TEXT,                   -- IANA zone its clock is shown in, NULL for the viewer's own
  approx         TEXT,                   -- name of the last channel when it only says 1 = this sample is an average
  UNIQUE (dataset, subject, name)
);
CREATE INDEX recordings_fp ON recordings(fingerprint);

CREATE TABLE labels (
  dataset TEXT NOT NULL,
  name    TEXT NOT NULL,
  color   TEXT NOT NULL,
  ord     INTEGER NOT NULL,
  layer_only INTEGER NOT NULL DEFAULT 0, -- 1: only a feed's layers use it, so it is not offered for labeling
  PRIMARY KEY (dataset, name)
);

-- Times are nanoseconds from the start of the recording.
CREATE TABLE events (
  id           TEXT PRIMARY KEY,
  recording_id TEXT NOT NULL REFERENCES recordings(id),
  source       TEXT NOT NULL,
  label        TEXT NOT NULL,
  start_ns     INTEGER NOT NULL,
  end_ns       INTEGER NOT NULL,
  note         TEXT,
  version      INTEGER NOT NULL,
  deleted      INTEGER NOT NULL DEFAULT 0,
  created_at   TEXT NOT NULL,
  updated_at   TEXT NOT NULL,
  CHECK (end_ns > start_ns AND start_ns >= 0)
);
CREATE INDEX events_rec ON events(recording_id, source);

CREATE TABLE edits (
  seq          INTEGER PRIMARY KEY AUTOINCREMENT,
  event_id     TEXT NOT NULL,
  recording_id TEXT NOT NULL,
  op           TEXT NOT NULL,            -- import, create, update, delete, restore
  before       TEXT,                     -- JSON event state, NULL for create/import
  after        TEXT NOT NULL,            -- JSON event state
  by           TEXT NOT NULL,
  at           TEXT NOT NULL
);
CREATE INDEX edits_event ON edits(event_id);
CREATE INDEX edits_rec ON edits(recording_id, seq);
"""


MIGRATIONS = {
    1: """ALTER TABLE recordings ADD COLUMN feed TEXT;
          ALTER TABLE recordings ADD COLUMN rev INTEGER NOT NULL DEFAULT 0;
          ALTER TABLE recordings ADD COLUMN tz TEXT;
          ALTER TABLE recordings ADD COLUMN approx TEXT;
          ALTER TABLE labels ADD COLUMN layer_only INTEGER NOT NULL DEFAULT 0;""",
}


def now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds")


def connect(path: Path) -> sqlite3.Connection:
    conn = sqlite3.connect(path, timeout=10, isolation_level=None, check_same_thread=False)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA foreign_keys=ON")
    conn.execute("PRAGMA busy_timeout=10000")
    conn.execute("PRAGMA synchronous=NORMAL")
    return conn


def _script(conn, sql: str) -> None:
    """executescript() would commit the transaction we are in."""
    statement = ""
    for line in sql.splitlines(keepends=True):
        statement += line
        if sqlite3.complete_statement(statement):
            conn.execute(statement)
            statement = ""


def init(path: Path) -> None:
    conn = connect(path)
    try:
        with tx(conn):          # the version is read under the write lock: another process may be at the same thing
            version = conn.execute("PRAGMA user_version").fetchone()[0]
            if version == 0:
                _script(conn, SCHEMA)
                version = SCHEMA_VERSION
            while version in MIGRATIONS:
                _script(conn, MIGRATIONS[version])
                version += 1
            if version != SCHEMA_VERSION:
                raise RuntimeError(f"database schema {version}, this code expects {SCHEMA_VERSION}")
            conn.execute(f"PRAGMA user_version={version}")
    finally:
        conn.close()


@contextmanager
def tx(conn: sqlite3.Connection):
    """A write transaction that takes the write lock up front, so writers serialize."""
    conn.execute("BEGIN IMMEDIATE")
    try:
        yield conn
    except BaseException:
        conn.execute("ROLLBACK")
        raise
    else:
        conn.execute("COMMIT")
