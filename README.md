# Label

A fast labeler for wearable time series (accelerometer, gyroscope). Load a
recording, see it at any zoom without waiting, mark events on it.

This branch (`v3`) is a rewrite from scratch. The Flask app is on `main`; the
SQLite and React version described in the dissertation's Chapter 7 is on `v2`.

## How it works

- **Samples never change.** Each recording is stored once as a flat `float32`
  array plus a min/max pyramid (each level summarises 8 bins of the level
  below). The browser asks for fixed tiles of 1,024 columns, sent as raw
  binary and cached forever, so every zoom level costs about the same and a
  one-sample spike stays visible at any zoom.
- **A recording can still be growing.** A feed (below) adds samples at the end
  while you label. The start and the samples that are there stay put, so an
  event keeps meaning the same moment. The page looks for more every 20
  seconds and leaves your view where it is.
- **Holes look like holes.** A sample that is NaN in every channel is missing.
  It is drawn hatched, never bridged with a line or shown as zero. A recording
  can name its last channel as `approx`: where that is not 0 the values are
  averages, not samples, and the background is tinted.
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
- `scripts/demo_feed.py`: a synthetic recording of today that keeps growing.

## Recordings that grow

For a sensor that is still running, a program of yours (a feed) sends what is
new, as often as it likes:

| Call | What it does |
|---|---|
| `POST /api/feeds` | The header as JSON: finds the recording with this dataset, subject and name, or makes an empty one. Optional: `tz` (the zone its times are shown in), `approx` |
| `POST /api/feeds/{id}/samples?start=N` | Raw little endian `float32`, whole samples, from sample `N` on. Past the end they extend the recording; before it they only fill holes, and samples that are there stay as they are |
| `PUT /api/feeds/{id}/layers/{source}` | A read only layer, to hold exactly these events. Its labels are not offered for labeling |
| `POST /api/feeds/{id}/close` | Nothing more will come at the end. Holes can still be filled |

Sending the same samples twice does no harm. A call that does not fit what is
there gets a 409 with the current length, so a feed that lost its place knows
where to go on. A feed cannot write to a recording that was ingested whole, nor
to the layer of the person labeling.

## Links

`#/o/<dataset>/<subject>/<name>?at=<unix seconds>&for=<seconds>` opens a
recording by name, with that moment in the middle of a view that long. Without
`at` it opens the whole recording. The address follows you as you move, so a
reload or a copied link lands on the same place.

## Export

`GET /api/export/events.csv` (optionally `?dataset=` and `?source=`), or the
button on the list page. `uv run label rebuild-y <recording> --out y.npy`
writes the per-sample 0/1 array for one source.

## Keys

Press `?` in the labeler. Tab and Shift Tab step through events, `1` to `9`
pick a label, Shift drag (or a drag in your own lane) draws an event, `c` copies
the selected event into your layer, `u` and `U` undo and redo, `j` and `k` move
between recordings, `l` stacks channels in their own bands, `a` fits the height
to what is on screen.

With a finger: drag to move, pinch to zoom, tap **Draw** and drag to mark an
event. Tap an event first to pull its edges, or drag it in your own lane.

In the lanes, short pieces that run together on screen are drawn only as tall as
the share of the time they cover, so a few seconds here and there do not look
like ten minutes.

## iPhone

`ios/` is a native app for labeling on the phone, see [ios/README.md](ios/README.md).

## Tests

```sh
uv run pytest
```
