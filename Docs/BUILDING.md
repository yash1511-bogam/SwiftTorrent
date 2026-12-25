# Building and Testing SwiftTorrent

## Requirements
- A Mac with Apple silicon (arm64). Intel Macs are not supported.
- macOS 26 or later to run; Xcode 27.2 or later (macOS 27.3 SDK used during development).

## Build
Open `SwiftTorrent.xcodeproj` and run the **SwiftTorrent** scheme, or from the command line:

```sh
xcodebuild -project SwiftTorrent.xcodeproj -scheme SwiftTorrent -destination 'generic/platform=macOS' build
```

The project builds for `arm64` only (`ARCHS = arm64`, `EXCLUDED_ARCHS = x86_64`) with Swift 6
language mode and complete strict-concurrency checking. The widget extension and media service are
embedded automatically.

The first build prepares yt-dlp, FFmpeg and QuickJS in `Vendor`, which Git ignores. That includes
building FFmpeg from source, which takes about five minutes, once. It needs `python3`, which comes with
Xcode's command line tools. To update a tool, change its version and checksum in
`Scripts/fetch-media-tools.sh` or `Scripts/build-ffmpeg.sh`, and the versions in `App/Resources/Licenses`.

## Test
The engine lives in the `TorrentKit` Swift package. Run its tests from the package folder:

```sh
cd Packages/TorrentKit
xcodebuild test -scheme TorrentKit -destination platform=macOS
```

The suite covers bencode, metainfo (v1/v2/hybrid creation and per-piece verification), magnet
links, the piece picker and priorities, bandwidth allocation, encryption primitives, the wire
protocol, and real end-to-end transfers between two sessions over loopback (plaintext and
encrypted, `.torrent` and magnet link, restart, and recovery after an interruption).

Set `SWIFTTORRENT_TRACE=1` (or `TEST_RUNNER_SWIFTTORRENT_TRACE=1` with `xcodebuild`) to print
connection traces.

## Verify Apple Silicon
```sh
Scripts/verify-arm64.sh path/to/SwiftTorrent.app
```
Every Mach-O binary in the bundle (app, extension, frameworks) must be `arm64` only.

## Automatic builds
GitHub Actions tests, builds and publishes every push to `main`. See RELEASE.md.

## Debug-only tools
Debug builds include a **Developer** menu (Preview Dock Progress) and Darwin-notification hooks for
interface review, for example:

```sh
notifyutil -p app.bitrig.swifttorrent.debug.samples    # load sample transfers
notifyutil -p app.bitrig.swifttorrent.debug.snapshot   # write window snapshots to the app's tmp folder
```

Both are compiled out of Release builds.

## Profiling
Use Instruments (or `xctrace`) with the Time Profiler, Allocations, File Activity and Network
templates. Expect near-zero CPU while idle; during transfers, hashing and disk writes dominate.
