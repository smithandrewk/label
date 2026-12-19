import json
import math
import threading

import numpy as np
import pytest
from fastapi.testclient import TestClient

from label import db, events
from label.app import Settings, create_app
from label.cli import rebuild_y
from label.ingest import Duplicate, ingest, runs, to_ns
from label.store import FANOUT, TILE, Store, n_levels, write_recording


def synth(n, c=3, seed=0):
    rng = np.random.default_rng(seed)
    return np.cumsum(rng.normal(size=(n, c)), axis=0).astype(np.float32)


def header(name="r1", subject="S01", c=3, events_=()):
    return {"dataset": "test", "subject": subject, "name": name, "sample_rate_hz": 50.0,
            "channels": [f"ch{i}" for i in range(c)], "start": {"clock": "synthetic", "ns": 0},
            "events": list(events_)}


@pytest.fixture
def env(tmp_path):
    s = Settings(tmp_path, "tester")
    s.rec_root.mkdir(parents=True)
    db.init(s.db_path)
    return s, db.connect(s.db_path)


# ---------------------------------------------------------------- pyramid

@pytest.mark.parametrize("n", [1, 7, 1024, 1025, 8 * 1024 + 3, 70_001])
def test_pyramid_matches_brute_force(tmp_path, n):
    sig = synth(n, 2)
    levels = write_recording(tmp_path, sig)
    assert levels == n_levels(n)
    assert math.ceil(n / FANOUT ** (levels - 1)) <= TILE
    st = Store(tmp_path.parent)
    for k in range(1, levels):
        b = FANOUT ** k
        got = np.memmap(tmp_path / f"L{k}.f32", dtype=np.float32, mode="r").reshape(-1, 2, 2)
        for i in range(got.shape[0]):
            chunk = sig[i * b:(i + 1) * b]
            assert np.array_equal(got[i, :, 0], chunk.min(axis=0))
            assert np.array_equal(got[i, :, 1], chunk.max(axis=0))
    body, count = st.tile(tmp_path.name, 0, 0, n, 2)
    assert count == min(n, TILE)
    assert np.array_equal(np.frombuffer(body, np.float32).reshape(-1, 2), sig[:TILE])


def test_spike_survives_every_level(tmp_path):
    sig = np.zeros((200_000, 1), np.float32)
    sig[123_457, 0] = 9.0  # one sample, the kind of event uniform thinning drops
    levels = write_recording(tmp_path, sig)
    for k in range(1, levels):
        lk = np.memmap(tmp_path / f"L{k}.f32", dtype=np.float32, mode="r").reshape(-1, 1, 2)
        assert lk[:, 0, 1].max() == 9.0


# ---------------------------------------------------------------- ingest

def test_ingest_and_duplicates(env):
    s, c = env
    sig = synth(20_000)
    r = ingest(c, s.rec_root, header("a"), sig, "t")
    assert r.n_samples == 20_000
    with pytest.raises(Duplicate) as e:
        ingest(c, s.rec_root, header("b"), sig, "t")
    assert e.value.kind == "exact"
    with pytest.raises(Duplicate) as e:  # same opening, cut shorter: a re-cut copy
        ingest(c, s.rec_root, header("c"), sig[:12_000], "t")
    assert e.value.kind == "overlapping"
    r2 = ingest(c, s.rec_root, header("c"), sig[:12_000], "t", allow_duplicate=True)
    assert r2.duplicate_of == r.id
    assert len(list(s.rec_root.iterdir())) == 2


def test_failed_ingest_leaves_nothing(env):
    s, c = env
    bad = header("a", events_=[{"source": "x", "label": "l", "start_ns": 0, "end_ns": 10**15}])
    with pytest.raises(events.Invalid):
        ingest(c, s.rec_root, bad, synth(100), "t")
    assert list(s.rec_root.iterdir()) == []
    assert c.execute("SELECT COUNT(*) FROM recordings").fetchone()[0] == 0


def test_y_round_trip(env):
    s, c = env
    y = np.zeros(5000, np.int64)
    y[0:10] = y[100:2000] = y[4990:] = 1
    evs = [{"source": "self-report", "label": "smoking", "start_ns": to_ns(a, 50), "end_ns": to_ns(b, 50)}
           for a, b in runs(y == 1)]
    r = ingest(c, s.rec_root, header("a", events_=evs), synth(5000), "t")
    assert r.events == 3
    assert np.array_equal(rebuild_y(c, r.id, "self-report"), y)


# ---------------------------------------------------------------- events

def test_versioned_edits_and_log(env):
    s, c = env
    r = ingest(c, s.rec_root, header("a"), synth(5000), "t")
    e = events.create(c, r.id, "tester", "smoking", 0, 10**9)
    e2 = events.update(c, e["id"], 1, "tester", start_ns=5 * 10**8)
    assert e2["version"] == 2
    with pytest.raises(events.Conflict):  # a stale tab still holds version 1
        events.update(c, e["id"], 1, "tester", end_ns=2 * 10**9)
    events.delete(c, e["id"], 2, "tester")
    events.restore(c, e["id"], 3, "tester")
    ops = [h["op"] for h in events.history(c, e["id"])]
    assert ops == ["create", "update", "delete", "restore"]
    with pytest.raises(events.Invalid):
        events.update(c, e["id"], 4, "tester", end_ns=10**15)


def test_other_sources_are_read_only(env):
    s, c = env
    evs = [{"source": "self-report", "label": "smoking", "start_ns": 0, "end_ns": 10**9}]
    r = ingest(c, s.rec_root, header("a", events_=evs), synth(5000), "t")
    sr = events.for_recording(c, r.id)[0]
    with pytest.raises(events.Forbidden):
        events.update(c, sr["id"], 1, "tester", start_ns=1)
    mine = events.copy(c, r.id, [sr["id"]], "tester")
    other = ingest(c, s.rec_root, header("b"), synth(5000, seed=9), "t")
    with pytest.raises(events.NotFound):  # an event only copies within its own recording
        events.copy(c, other.id, [sr["id"]], "tester")
    assert mine[0]["source"] == "tester" and mine[0]["start_ns"] == 0


def test_concurrent_edits_lose_nothing(env):
    """Two tabs hammer the same events. Every accepted change is in the log, in order,
    and the final row equals the last accepted change. Refused changes changed nothing."""
    s, _ = env
    c0 = db.connect(s.db_path)
    r = ingest(c0, s.rec_root, header("a"), synth(50_000), "t")
    ids = [events.create(c0, r.id, "tester", "smoking", i * 10**9, (i + 1) * 10**9)["id"] for i in range(5)]
    accepted, refused = [], []
    lock = threading.Lock()

    def tab(seed):
        rng = np.random.default_rng(seed)
        c = db.connect(s.db_path)
        for _ in range(150):
            eid = ids[rng.integers(len(ids))]
            cur = events.get(c, eid)
            start = int(rng.integers(0, 900)) * 10**9
            try:
                new = events.update(c, eid, cur["version"], "tester", start_ns=start, end_ns=start + 10**9)
                with lock:
                    accepted.append((eid, new["version"], start))
            except events.Conflict:
                with lock:
                    refused.append(eid)

    threads = [threading.Thread(target=tab, args=(i,)) for i in range(4)]
    [t.start() for t in threads]
    [t.join() for t in threads]
    assert accepted
    for eid in ids:
        mine = sorted(v for e, v, _ in accepted if e == eid)
        log = [h for h in events.history(c0, eid) if h["op"] == "update"]
        assert [h["after"]["version"] for h in log] == mine == list(range(2, 2 + len(mine)))
        for prev, nxt in zip(log, log[1:]):  # each change was made on top of the one before it
            assert nxt["before"] == prev["after"]
        final = events.get(c0, eid)
        last = max((a for a in accepted if a[0] == eid), key=lambda a: a[1], default=None)
        if last:
            assert final["start_ns"] == last[2] and final["version"] == last[1]


# ---------------------------------------------------------------- HTTP

def test_api_round_trip(tmp_path):
    s = Settings(tmp_path, "tester")
    client = TestClient(create_app(s))
    c = db.connect(s.db_path)
    sig = synth(300_000)
    r = ingest(c, s.rec_root, header("a"), sig, "t")
    rec = client.get(f"/api/recordings/{r.id}").json()
    assert rec["levels"] == n_levels(300_000) and rec["tile"] == TILE
    t = client.get(f"/api/recordings/{r.id}/tiles/{rec['levels'] - 1}/0")
    assert t.status_code == 200 and "immutable" in t.headers["cache-control"]
    assert int(t.headers["x-count"]) == math.ceil(300_000 / FANOUT ** (rec["levels"] - 1))
    assert client.get(f"/api/recordings/{r.id}/tiles/0/99999").status_code == 404

    e = client.post(f"/api/recordings/{r.id}/events", json={"label": "smoking", "start_ns": 0, "end_ns": 10**9}).json()
    assert client.patch(f"/api/events/{e['id']}", json={"version": 1, "end_ns": 2 * 10**9}).status_code == 200
    stale = client.patch(f"/api/events/{e['id']}", json={"version": 1, "end_ns": 3 * 10**9})
    assert stale.status_code == 409 and stale.json()["current"]["version"] == 2
    assert client.post(f"/api/events/{e['id']}/delete", json={"version": 2}).json()["deleted"] is True
    csv_text = client.get("/api/export/events.csv").text
    assert e["id"] not in csv_text  # deleted events are not exported
    lst = client.get("/api/recordings").json()
    assert lst[0]["id"] == r.id


def test_http_ingest(tmp_path):
    import io
    s = Settings(tmp_path, "tester")
    client = TestClient(create_app(s))
    buf = io.BytesIO()
    np.save(buf, synth(4000))
    res = client.post("/api/ingest", data={"header": json.dumps(header("h"))},
                      files={"signal": ("signal.npy", buf.getvalue())})
    assert res.status_code == 201, res.text
    again = client.post("/api/ingest", data={"header": json.dumps(header("h2"))},
                        files={"signal": ("signal.npy", buf.getvalue())})
    assert again.status_code == 409


def test_non_finite_signal_refused(env):
    s, c = env
    sig = synth(3000)
    sig[1234, 1] = np.nan
    with pytest.raises(ValueError, match="NaN"):
        ingest(c, s.rec_root, header("nan"), sig, "t")
    assert list(s.rec_root.iterdir()) == []


def test_ptfile_refuses_code(tmp_path):
    """A .pt whose pickle names anything but tensors and dicts must not load."""
    import os
    import pickle
    import zipfile
    from label.ptfile import load

    class Evil:
        def __reduce__(self):
            return (os.system, ("echo pwned",))

    p = tmp_path / "evil.pt"
    with zipfile.ZipFile(p, "w") as z:
        z.writestr("archive/data.pkl", pickle.dumps(Evil(), protocol=2))
    with pytest.raises(pickle.UnpicklingError):
        load(p)


def test_restore_and_labels_over_http(tmp_path):
    s = Settings(tmp_path, "tester")
    client = TestClient(create_app(s))
    c = db.connect(s.db_path)
    r = ingest(c, s.rec_root, header("a"), synth(5000), "t")
    e = client.post(f"/api/recordings/{r.id}/events", json={"label": "smoking", "start_ns": 0, "end_ns": 10**9}).json()
    client.post(f"/api/events/{e['id']}/delete", json={"version": 1})
    back = client.post(f"/api/events/{e['id']}/restore", json={"version": 2})
    assert back.status_code == 200 and back.json()["deleted"] is False
    labels = client.post("/api/labels", json={"dataset": "test", "name": "puff"}).json()
    assert [l["name"] for l in labels] == ["smoking", "puff"]
    end = events.duration_ns(c.execute("SELECT * FROM recordings").fetchone())
    ok = client.post(f"/api/recordings/{r.id}/events", json={"label": "puff", "start_ns": end - 10**8, "end_ns": end})
    past = client.post(f"/api/recordings/{r.id}/events", json={"label": "puff", "start_ns": end - 10**8, "end_ns": end + 1})
    assert ok.status_code == 201 and past.status_code == 422


def test_partial_tile_at_upper_level(tmp_path):
    n = 8 * 1024 * 3 + 77  # level 1 has 3 full tiles and a partial one
    sig = synth(n, 2)
    write_recording(tmp_path / "r", sig)
    st = Store(tmp_path)
    body, count = st.tile("r", 1, 3, n, 2)
    assert count == math.ceil(n / 8) - 3 * TILE
    got = np.frombuffer(body, np.float32).reshape(-1, 2, 2)
    assert np.array_equal(got[-1, :, 1], sig[(math.ceil(n / 8) - 1) * 8:].max(axis=0))
