# Label

A fast labeler for wearable time series (accelerometer, gyroscope). Load a
recording, see it at any zoom without waiting, mark events on it.

This branch (`v3`) is a rewrite from scratch. The Flask app is on `main`; the
SQLite and React version described in the dissertation's Chapter 7 is on `v2`.

## How it works

- **Recordings never change.** Each one is stored once as a flat `float32`
  array plus a min/max pyramid (each level summarises 8 bins of the level
  below). The browser asks for fixed tiles of 1,024 columns, sent as raw
  binary and cached forever, so every zoom level costs about the same and a
  one-sample spike stays visible at any zoom.
- **Events are rows.** Each event has a source (you, `self-report`, a
  detector, later a model), a label, and start and end in nanoseconds from the
  start of the recording. Sources show up as layers; only your own layer is
  editable, and you can copy events from any other layer into yours.
- **No silent overwrites.** Every change carries the version it was made
  against; a stale change is refused (HTTP 409) and the page reloads. Every
  create, change and delete is kept in an append-only edit log.

## Run

```sh
uv sync
cd web && npm install && npm run build && cd ..
uv run label --data ./data serve --host 127.0.0.1 --port 8510
```

`LABEL_DATA` and `LABEL_USER` (your name as a source, default `andrew`) can be
set instead of `--data` and `--user`.

## Getting data in

One format: a directory with `recording.json` (header) and `signal.npy`
(`float32`, shape `(n_samples, n_channels)`), see `label/ingest.py`.

```sh
uv run label ingest path/to/recording-dir
```

The same over HTTP: `POST /api/ingest` with form fields `header` (JSON) and
`signal` (the `.npy` file). An identical signal is never stored twice, and a
signal whose opening samples match an existing recording is refused as a
re-cut copy unless `--allow-duplicate` is given.

Converters for other formats are small scripts that call `label.ingest`:

- `converters/rawdog_pt.py`: `.pt` files of `{X: (n, 3), y: (n,)}` at 50 Hz.
  Runs of `y == 1` become `self-report` events, and the converter checks that
  `y` rebuilt from those events matches the file exactly. Reads `.pt` without
  installing torch (`label/ptfile.py`).
- `scripts/demo.py`: synthetic recordings, for trying the app without data.

## Export

`GET /api/export/events.csv` (optionally `?dataset=` and `?source=`), or the
button on the list page. `uv run label rebuild-y <recording> --out y.npy`
writes the per-sample 0/1 array for one source.

## Keys

Press `?` in the labeler. Tab and Shift Tab step through events, `1` to `9`
pick a label, Shift drag (or a drag in your own lane) draws an event, `c` copies
the selected event into your layer, `u` and `U` undo and redo, `j` and `k` move
between recordings, `l` stacks channels in their own bands.

## Tests

```sh
uv run pytest
```
