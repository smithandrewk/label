import sqlite3
import warnings

import numpy as np
import pytest
from fastapi.testclient import TestClient

from label import db
from label.app import Settings, create_app
from label.ingest import ingest
from label import store
from label.store import n_levels, write_recording, write_samples

from test_label import header, synth


def with_holes(n, c=3, seed=1):
    sig, rng = synth(n, c, seed), np.random.default_rng(seed)
    for a in rng.integers(0, n, 12):
        sig[a:a + rng.integers(1, 3000)] = np.nan
    return sig


def files(d, n, c):
    out = [np.fromfile(d / "signal.f32", np.float32)[:n * c]]
    for k in range(1, n_levels(n)):
        out.append(np.fromfile(d / f"L{k}.f32", np.float32)[:-(-n // 8 ** k) * c * 2])
    return out


def test_piece_by_piece_equals_whole(tmp_path):
    """Any way of cutting it up gives the very files one write gives, holes and pyramid included."""
    sig, rng, n = with_holes(90_001), np.random.default_rng(2), 0
    (tmp_path / "a").mkdir()
    with warnings.catch_warnings():
        warnings.simplefilter("error")
        while n < len(sig):
            m = int(rng.choice([1, 7, 8, 750, 9000]))
            n, levels, filled = write_samples(tmp_path / "a", n, n, sig[n:n + m])
            assert (levels, filled) == (n_levels(n), 0)
        write_recording(tmp_path / "b", sig)
    for x, y in zip(files(tmp_path / "a", n, 3), files(tmp_path / "b", n, 3)):
        assert np.array_equal(x, y, equal_nan=True)


def test_late_samples_only_go_into_holes(tmp_path):
    sig, n = with_holes(60_000), 60_000
    d = tmp_path / "a"
    write_recording(d, sig)
    late = synth(n + 500, 3, seed=9)
    end, _, filled = write_samples(d, n, 0, late)
    hole = np.isnan(sig[:, 0])
    want = np.concatenate([np.where(hole[:, None], late[:n], sig), late[n:]])
    assert (end, filled) == (n + 500, hole.sum())
    write_recording(tmp_path / "b", want)
    for x, y in zip(files(d, end, 3), files(tmp_path / "b", end, 3)):
        assert np.array_equal(x, y)
    assert write_samples(d, end, 100, late[:50])[2] == 0


@pytest.fixture
def app(tmp_path):
    s = Settings(tmp_path, "tester")
    return TestClient(create_app(s)), s


FEED = {"dataset": "d", "subject": "s", "name": "2026-01-01", "sample_rate_hz": 25.6, "channels": ["x", "y", "average"],
        "start": {"clock": "wall", "ns": 1767243600_000000000}, "tz": "America/New_York", "approx": "average"}


def send(web, rid, start, sig):
    return web.post(f"/api/feeds/{rid}/samples?start={start}", content=sig.astype("<f4").tobytes())


def test_feed_over_http(app):
    web, s = app
    r = web.post("/api/feeds", json=FEED).json()
    rid = r["id"]
    assert r["feed"] == "open" and web.get("/api/recordings").json() == []      # nothing in it yet
    assert web.post("/api/feeds", json=FEED).json()["id"] == rid
    assert web.post("/api/feeds", json={**FEED, "sample_rate_hz": 25}).status_code == 409
    sig = synth(5000)
    assert send(web, rid, 0, sig[:3000]).json() == {"n_samples": 3000, "levels": 2, "rev": 0, "filled": 0}
    # not at the end: refused with where the end is, so the feed can go on from there
    e = send(web, rid, 3001, sig[3001:])
    assert e.status_code == 409 and e.json()["n_samples"] == 3000
    # an event made now means the same moment after more has come in
    ev = web.post(f"/api/recordings/{rid}/events", json={"label": "a", "start_ns": 10**9, "end_ns": 2 * 10**9}).json()
    gap = np.full((100, 3), np.nan, np.float32)
    send(web, rid, 3000, gap)
    assert send(web, rid, 3000, sig[3000:]).json() == {"n_samples": 5000, "levels": 2, "rev": 1, "filled": 100}
    assert web.get(f"/api/recordings/{rid}").json()["events"] == [ev]
    # half a hole, infinity, half a sample
    bad = sig[:2].copy(); bad[0, 1] = np.nan
    assert send(web, rid, 5000, bad).status_code == 422
    bad[0, 1] = np.inf
    assert send(web, rid, 5000, bad).status_code == 422
    assert web.post(f"/api/feeds/{rid}/samples?start=5000", content=b"123456").status_code == 422
    assert web.post(f"/api/feeds/{rid}/close").status_code == 200
    assert send(web, rid, 5000, sig[:5]).status_code == 409
    assert send(web, rid, 4000, sig[4000:]).status_code == 200                  # nothing new, no hole: harmless
    assert web.get(f"/api/recordings/{rid}").json()["n_samples"] == 5000


def test_tiles_are_cached_only_when_they_cannot_change(app):
    web, _ = app
    rid = web.post("/api/feeds", json=FEED).json()["id"]
    send(web, rid, 0, synth(3000))
    cc = lambda q: web.get(f"/api/recordings/{rid}/tiles/{q}").headers["cache-control"]  # noqa: E731
    assert "immutable" in cc("0/0") and "immutable" in cc("0/2?n=3000") and "immutable" in cc("1/0?n=3000")
    assert cc("0/2") == cc("0/2?n=2900") == cc("1/0") == cc("0/0?rev=1") == "no-store"
    send(web, rid, 3000, synth(3000, seed=4))
    r = web.get(f"/api/recordings/{rid}/tiles/0/2?n=6000")
    assert r.headers["x-count"] == "1024" and "immutable" in r.headers["cache-control"]


def test_layers(app):
    web, s = app
    rid = web.post("/api/feeds", json=FEED).json()["id"]
    send(web, rid, 0, synth(5000))
    mine = web.post(f"/api/recordings/{rid}/events", json={"label": "mine", "start_ns": 0, "end_ns": 10**9}).json()
    put = lambda src, evs: web.put(f"/api/feeds/{rid}/layers/{src}", json={"events": evs, "colors": {"off": "#123456", "mine": "#000000"}})  # noqa: E731
    a, b = {"label": "off", "start_ns": 0, "end_ns": 10}, {"label": "off", "start_ns": 50, "end_ns": 90, "note": "n"}
    assert put("gaps", [a, b]).json() == {"events": 2, "added": 2, "removed": 0}
    ids = {e["start_ns"]: e["id"] for e in web.get(f"/api/recordings/{rid}").json()["events"] if e["source"] == "gaps"}
    assert put("gaps", [b]).json() == {"events": 1, "added": 0, "removed": 1}
    r = web.get(f"/api/recordings/{rid}").json()
    assert [e for e in r["events"] if e["source"] == "tester"] == [mine]
    assert [e["id"] for e in r["events"] if e["source"] == "gaps"] == [ids[50]]
    lab = {x["name"]: x for x in r["labels"]}
    assert (lab["off"]["layer_only"], lab["off"]["color"], lab["mine"]["layer_only"]) == (1, "#123456", 0)
    assert lab["mine"]["color"] != "#000000"
    assert put("tester", []).status_code == 403
    # copying one into your own layer makes its label yours to use
    web.post(f"/api/recordings/{rid}/copy", json={"event_ids": [ids[50]]})
    assert {x["name"]: x["layer_only"] for x in web.get(f"/api/recordings/{rid}").json()["labels"]} == {"off": 0, "mine": 0}


def test_a_feed_cannot_touch_what_was_ingested_whole(app):
    web, s = app
    c = db.connect(s.db_path)
    sig = with_holes(20_000)
    rid = ingest(c, s.rec_root, header("a"), sig, "t").id
    assert send(web, rid, 20_000, sig[:10]).status_code == 409
    assert send(web, rid, 0, synth(20_000)).status_code == 409
    assert web.put(f"/api/feeds/{rid}/layers/x", json={"events": []}).status_code == 409
    assert web.post(f"/api/feeds/{rid}/close").status_code == 409
    h = {**header("a"), "approx": None}
    assert web.post("/api/feeds", json=h).status_code == 409
    assert np.array_equal(np.fromfile(s.rec_root / rid / "signal.f32", np.float32).reshape(-1, 3), sig, equal_nan=True)


def test_old_database_is_carried_over(tmp_path):
    """A version 1 database keeps every row, and the new columns say: ingested whole."""
    s = Settings(tmp_path, "tester")
    s.rec_root.mkdir(parents=True)
    old = db.SCHEMA
    for line in ("feed ", "rev ", "tz ", "approx ", "layer_only "):
        old = "\n".join(x for x in old.splitlines() if not x.strip().startswith(line))
    c = sqlite3.connect(s.db_path)
    c.executescript(old + "PRAGMA user_version=1;")
    c.execute("INSERT INTO recordings VALUES ('r','d','s','n',50,'[\"x\"]',10,'wall',5,1,'h','f',NULL,'o','t')")
    c.execute("INSERT INTO labels VALUES ('d','walk','#fff',0)")
    c.execute("INSERT INTO events VALUES ('e','r','tester','walk',0,5,NULL,1,0,'t','t')")
    c.commit(); c.close()
    web = TestClient(create_app(s))
    r = web.get("/api/recordings/r").json()
    assert (r["feed"], r["rev"], r["name"], r["events"][0]["id"], r["labels"][0]["layer_only"]) == (None, 0, "n", "e", 0)
    db.init(s.db_path)          # and once is enough


@pytest.mark.parametrize("dies_in", ["_pyramid", "n_levels"])
def test_a_fill_that_died_halfway_is_finished(app, tmp_path, monkeypatch, dies_in):
    """The samples are in, the levels above them or the new rev are not. A client may have cached what it saw."""
    web, _ = app
    sig = synth(20_000, 3)[:]
    holes = sig.copy()
    holes[100:3000] = np.nan
    rid = web.post("/api/feeds", json={**header("grow"), "name": "died"}).json()["id"]
    send(web, rid, 0, holes)
    real, calls = getattr(store, dies_in), []

    def die(*a):
        calls.append(a)
        if dies_in == "_pyramid" or len(calls) == 3:        # after the levels, before the commit
            raise RuntimeError("power cut")
        return real(*a)
    monkeypatch.setattr(store, dies_in, die)
    with pytest.raises(RuntimeError):
        send(web, rid, 100, sig[100:3000])
    monkeypatch.setattr(store, dies_in, real)
    got = send(web, rid, 20_000, sig[:10]).json()           # not even the same samples again
    assert got["rev"] == 1
    want = np.concatenate([sig, sig[:10]])
    write_recording(tmp_path / "whole", want)
    folder = next(tmp_path.glob(f"**/{rid}"))
    for x, y in zip(files(folder, len(want), 3), files(tmp_path / "whole", len(want), 3)):
        assert np.array_equal(x, y)
    assert send(web, rid, 20_010, sig[:10]).json()["rev"] == 1


def test_a_feed_can_put_its_time_zone_right_and_nothing_else(app):
    web, _ = app
    h = {**header("grow"), "name": "zone"}
    assert web.post("/api/feeds", json={**h, "tz": "New York"}).status_code == 422
    assert web.post("/api/feeds", json={**h, "channels": []}).status_code == 422
    r = web.post("/api/feeds", json={**h, "tz": "America/Chicago"}).json()
    assert web.get(f"/api/recordings/{r['id']}/tiles/0/0").status_code == 404      # nothing in it yet
    assert web.post("/api/feeds", json={**h, "tz": "America/New_York"}).json()["tz"] == "America/New_York"
    other = "synthetic" if h["start"]["clock"] == "wall" else "wall"
    assert web.post("/api/feeds", json={**h, "start": {**h["start"], "clock": other}}).status_code == 409
