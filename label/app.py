"""HTTP API and the static web client."""
from __future__ import annotations

import csv
import io
import json
import os
from datetime import datetime, timezone
from pathlib import Path

import numpy as np
from fastapi import FastAPI, File, Form, HTTPException, Request, UploadFile
from fastapi.responses import FileResponse, JSONResponse, Response, StreamingResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel

from . import db, events
from .ingest import Duplicate, ingest
from .store import TILE, Store


class Settings:
    def __init__(self, data: Path | None = None, user: str | None = None):
        self.data = Path(data or os.environ.get("LABEL_DATA", "data")).expanduser().resolve()
        self.user = user or os.environ.get("LABEL_USER", "andrew")
        self.db_path = self.data / "label.sqlite"
        self.rec_root = self.data / "recordings"


class NewEvent(BaseModel):
    label: str
    start_ns: int
    end_ns: int
    note: str | None = None


class Change(BaseModel):
    version: int
    label: str | None = None
    start_ns: int | None = None
    end_ns: int | None = None
    note: str | None = None


class Versioned(BaseModel):
    version: int


class CopyRequest(BaseModel):
    event_ids: list[str]


class NewLabel(BaseModel):
    dataset: str
    name: str
    color: str | None = None


def recording_json(r) -> dict:
    d = dict(r)
    d["channels"] = json.loads(d["channels"])
    d["duration_ns"] = events.duration_ns(r)
    return d


def create_app(settings: Settings | None = None) -> FastAPI:
    s = settings or Settings()
    s.rec_root.mkdir(parents=True, exist_ok=True)
    db.init(s.db_path)
    store = Store(s.rec_root)
    app = FastAPI(title="Label", docs_url="/api/docs", openapi_url="/api/openapi.json")
    app.state.settings = s

    def conn():
        return db.connect(s.db_path)

    def rec_or_404(c, rec_id):
        r = c.execute("SELECT * FROM recordings WHERE id=?", (rec_id,)).fetchone()
        if r is None:
            raise HTTPException(404, f"no recording {rec_id}")
        return r

    @app.exception_handler(events.Conflict)
    def _conflict(_: Request, e: events.Conflict):
        return JSONResponse({"detail": str(e), "current": e.current}, status_code=409)

    @app.exception_handler(events.NotFound)
    def _nf(_: Request, e: events.NotFound):
        return JSONResponse({"detail": f"not found: {e}"}, status_code=404)

    @app.exception_handler(events.Forbidden)
    def _fb(_: Request, e: events.Forbidden):
        return JSONResponse({"detail": str(e)}, status_code=403)

    @app.exception_handler(events.Invalid)
    def _inv(_: Request, e: events.Invalid):
        return JSONResponse({"detail": str(e)}, status_code=422)

    @app.get("/api/me")
    def me():
        return {"user": s.user}

    @app.get("/api/recordings")
    def list_recordings(dataset: str | None = None, subject: str | None = None):
        c = conn()
        try:
            q, args = "SELECT * FROM recordings WHERE 1=1", []
            if dataset:
                q += " AND dataset=?"; args.append(dataset)
            if subject:
                q += " AND subject=?"; args.append(subject)
            rows = c.execute(q + " ORDER BY dataset, subject, created_at", args).fetchall()
            counts: dict[str, dict[str, int]] = {}
            for r in c.execute("SELECT recording_id, source, COUNT(*) n FROM events WHERE deleted=0"
                               " GROUP BY recording_id, source"):
                counts.setdefault(r["recording_id"], {})[r["source"]] = r["n"]
            return [{**recording_json(r), "event_counts": counts.get(r["id"], {})} for r in rows]
        finally:
            c.close()

    @app.get("/api/recordings/{rec_id}")
    def get_recording(rec_id: str):
        c = conn()
        try:
            r = rec_or_404(c, rec_id)
            labels = [dict(x) for x in c.execute(
                "SELECT name, color, ord FROM labels WHERE dataset=? ORDER BY ord", (r["dataset"],))]
            return {**recording_json(r), "tile": TILE, "labels": labels,
                    "events": events.for_recording(c, rec_id), "user": s.user}
        finally:
            c.close()

    @app.get("/api/recordings/{rec_id}/tiles/{level}/{index}")
    def tile(rec_id: str, level: int, index: int):
        c = conn()
        try:
            r = rec_or_404(c, rec_id)
        finally:
            c.close()
        if not 0 <= level < r["levels"] or index < 0:
            raise HTTPException(404, "no such tile")
        n_ch = len(json.loads(r["channels"]))
        body, count = store.tile(rec_id, level, index, r["n_samples"], n_ch)
        if count == 0:
            raise HTTPException(404, "no such tile")
        return Response(body, media_type="application/octet-stream", headers={
            "Cache-Control": "public, max-age=31536000, immutable", "X-Count": str(count)})

    @app.post("/api/recordings/{rec_id}/events", status_code=201)
    def create_event(rec_id: str, body: NewEvent):
        c = conn()
        try:
            return events.create(c, rec_id, s.user, body.label, body.start_ns, body.end_ns, body.note)
        finally:
            c.close()

    @app.post("/api/recordings/{rec_id}/copy", status_code=201)
    def copy_events(rec_id: str, body: CopyRequest):
        c = conn()
        try:
            return events.copy(c, rec_id, body.event_ids, s.user)
        finally:
            c.close()

    @app.patch("/api/events/{event_id}")
    def change_event(event_id: str, body: Change):
        c = conn()
        try:
            fields = body.model_dump(exclude_unset=True)
            version = fields.pop("version")
            return events.update(c, event_id, version, s.user, **fields)
        finally:
            c.close()

    @app.post("/api/events/{event_id}/delete")
    def delete_event(event_id: str, body: Versioned):
        c = conn()
        try:
            return events.delete(c, event_id, body.version, s.user)
        finally:
            c.close()

    @app.post("/api/events/{event_id}/restore")
    def restore_event(event_id: str, body: Versioned):
        c = conn()
        try:
            return events.restore(c, event_id, body.version, s.user)
        finally:
            c.close()

    @app.get("/api/events/{event_id}/history")
    def event_history(event_id: str):
        c = conn()
        try:
            return events.history(c, event_id)
        finally:
            c.close()

    @app.post("/api/labels", status_code=201)
    def add_label(body: NewLabel):
        c = conn()
        try:
            with db.tx(c):
                events._ensure_label(c, body.dataset, body.name)
                if body.color:
                    c.execute("UPDATE labels SET color=? WHERE dataset=? AND name=?",
                              (body.color, body.dataset, body.name))
            return [dict(x) for x in c.execute(
                "SELECT name, color, ord FROM labels WHERE dataset=? ORDER BY ord", (body.dataset,))]
        finally:
            c.close()

    @app.get("/api/export/events.csv")
    def export_events(dataset: str | None = None, source: str | None = None):
        c = conn()
        try:
            q = ("SELECT r.dataset, r.subject, r.name AS recording, r.id AS recording_id, r.clock,"
                 " r.start_ns AS recording_start_ns, e.source, e.label, e.start_ns, e.end_ns, e.note, e.id AS event_id,"
                 " e.version, e.updated_at FROM events e JOIN recordings r ON r.id=e.recording_id WHERE e.deleted=0")
            args = []
            if dataset:
                q += " AND r.dataset=?"; args.append(dataset)
            if source:
                q += " AND e.source=?"; args.append(source)
            rows = c.execute(q + " ORDER BY r.dataset, r.subject, r.name, e.start_ns", args).fetchall()
        finally:
            c.close()
        buf = io.StringIO()
        w = csv.writer(buf)
        w.writerow(rows[0].keys() if rows else ["dataset"])
        w.writerows([tuple(r) for r in rows])
        stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        return Response(buf.getvalue(), media_type="text/csv",
                        headers={"Content-Disposition": f'attachment; filename="events-{stamp}.csv"'})

    @app.post("/api/ingest", status_code=201)
    async def ingest_upload(header: str = Form(...), signal: UploadFile = File(...),
                            allow_duplicate: bool = Form(False)):
        """The HTTP door: header JSON plus a .npy file of shape (n_samples, n_channels)."""
        h = json.loads(header)
        arr = np.load(io.BytesIO(await signal.read()), allow_pickle=False)
        c = conn()
        try:
            res = ingest(c, s.rec_root, h, arr, s.user, allow_duplicate=allow_duplicate)
        except Duplicate as e:
            raise HTTPException(409, str(e))
        except ValueError as e:
            raise HTTPException(422, str(e))
        finally:
            c.close()
        return res.__dict__

    dist = Path(os.environ.get("LABEL_WEB", Path(__file__).resolve().parent.parent / "web" / "dist"))
    if dist.is_dir():
        app.mount("/assets", StaticFiles(directory=dist / "assets"), name="assets")

        @app.get("/")
        def index():
            return FileResponse(dist / "index.html", headers={"Cache-Control": "no-cache"})

    return app
