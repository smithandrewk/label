# Label on the iPhone

A native app for one person who labels: open a recording from your Label server, slide the signal under the
playhead, and mark what happened with one thumb.

![Marking, pulling, a conflict, offline, a whole day. All demo data.](screens.png)

- **Move**: drag. Pinch zooms where your fingers are, tapping twice zooms in there, tapping with two fingers zooms
  out. With one thumb: tap, then keep the second tap down and slide. The strip on top is the whole recording; tap or
  drag on it to jump.
- **Mark**: tap a label to start it at the playhead, move on, tap it again to end it. For a new one tap +, type any
  name, and it starts there.
- **Change**: tap a label to select it. Pull the handles, or hold it and slide it; both snap to other labels and to
  the playhead. The buttons below split it, start or end it at the playhead, rename or delete it. Tap the time to go
  to another one.
- **Read only layers** have a lock. Select one of their events to copy it to your own.

## What it promises

- **No samples on the phone.** Recordings are held in memory while they are open. There is no cache on disk, and
  the picture iOS keeps for the app switcher is taken without the signal. This holds for every dataset.
- **No edit is lost.** An edit is written to a file before it is sent, and stays there until the server has it, also
  when the app is closed. After a lost answer it first looks whether the edit arrived.
- **No edit overwrites.** Every edit goes out with the version it was made against, also when it waited offline. On a
  409 the other version stays, and yours is shown with the choice to add it as a label of its own.

## How it is put together

| | |
|---|---|
| `API.swift` | The server's API |
| `Edits.swift`, `Sync.swift` | The queue of edits (pure, tested) and what sends it |
| `Tiles.swift`, `Columns.swift` | Tiles in memory, and min and max for each column of pixels. Columns lie on a fixed grid, so moving never makes the signal shimmer |
| `Timeline.swift`, `Drawing.swift`, `Renderer.swift` | Fingers and motion, what a frame looks like, and Metal. A frame is one draw call |
| `Labeler.swift`, `LabelerScreen.swift` | Selection, marks, undo, and the controls |

## Build

Needs Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
cd ios
cp Signing.xcconfig.example Signing.xcconfig     # your bundle id and team
xcodegen generate && open Label.xcodeproj
```

On first start the app asks for the server's address. It talks plain http, so keep the server on a network you trust.

## Tests

`LabelTests` need nothing. `LabelUITests` put fingers on the real app and check the outcome on a server **with demo
data**; they delete the labels they find there and refuse a server where every recording is not a demo:

```sh
uv run python scripts/demo.py --data /tmp/demo
uv run label --data /tmp/demo serve --port 8571 &
uv run python scripts/demo_feed.py --server http://127.0.0.1:8571 &
```

## TestFlight

`fastlane/.env.example` lists what is needed; then `scripts/ship.sh`, or `scripts/ship.sh --dry` to sign and archive only.
