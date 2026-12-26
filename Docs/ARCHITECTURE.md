# Swirl Architecture

Swirl is a native, Apple Silicon–only macOS BitTorrent client written entirely in Swift 6
with strict concurrency. The only third-party dependency is
[Sparkle](https://sparkle-project.org), which installs app updates.

```
Swirl.app ─────────────── SwiftUI + AppKit interface, system integrations
 ├─ links TorrentKit (local Swift package)
 │   ├─ TorrentCore ──────────── pure protocol & data model (no networking)
 │   └─ TorrentEngine ────────── networking, peers, trackers, DHT, storage, session
 └─ embeds Swirl Widget Extension.appex ─ widgets + Control Center controls
       └─ shares only /Shared (snapshot model, intents, glyph) — never the engine
```

## Targets and folders

| Folder | Target | Purpose |
| --- | --- | --- |
| `Packages/TorrentKit/Sources/TorrentCore` | Swift package | Bencode, metainfo (v1/v2/hybrid), magnet links, bitfields, storage layout, Merkle verification, piece picker, bandwidth primitives, torrent creation |
| `Packages/TorrentKit/Sources/TorrentEngine` | Swift package | Network transport, peer wire protocol, encryption, trackers, DHT, Local Peer Discovery, disk storage, resume database, torrent controllers, session, streaming server |
| `Packages/TorrentKit/Sources/MediaKit` | Swift package | Video and audio downloads: options, yt-dlp's arguments and output, running the tools, the media service's protocol |
| `Media Service/` | XPC service | Runs yt-dlp and FFmpeg for the app |
| `App/` | Swirl | Interface, models, integrations (Dock, menu bar, notifications, widgets bridge), App Intents |
| `Widget Extension/` | Widget extension | Small/medium/large widgets, Control Center controls |
| `Shared/` | App + extension | Shared folder, transfer snapshot, command queue, shared intents, formatting, brand glyph |

## Engine

### TorrentCore (pure, fully unit-tested)
- **Bencode** — strict decoder with depth/element limits for untrusted input; captures the raw `info`
  bytes so info hashes are computed byte-for-byte.
- **Metainfo** — BEP 3 (v1), BEP 52 (v2 file trees, piece layers, Merkle roots) and hybrid torrents
  with BEP 47 padding files. Untrusted path components are sanitized (no `..`, separators, control
  characters, over-long names).
- **MagnetLink** — `urn:btih` (hex and base32), `urn:btmh` (v2 multihash), trackers, peers, BEP 53 `so=`.
- **PiecePicker** — priority tiers (Highest → Low, Don't Download), rarest-first or sequential order,
  a streaming deadline window, end-game, and contributor tracking for banning peers that send bad data.
- **TorrentCreator** — v1, v2 and hybrid `.torrent` creation.

### TorrentEngine
- **Transport** — Network.framework `NWConnection`/`NWListener` for TCP; a BSD datagram socket with a
  dispatch read source for the DHT and multicast discovery (event-driven, zero idle CPU).
- **Peer wire** — BEP 3 messages, BEP 6 Fast extension, BEP 10 extension protocol, BEP 9 metadata
  exchange (magnet links), BEP 11 peer exchange. Writes are serialized per peer through an outbox so
  ordering is preserved; reads run off-actor.
- **Encryption** — Message Stream Encryption (768-bit Diffie-Hellman via a small Montgomery
  implementation, RC4 with discard), incoming and outgoing; modes Prefer / Require / Disabled.
- **Trackers** — HTTP(S) with compact IPv4/IPv6 peers (BEP 3/7/23) and UDP (BEP 15) with
  connection-ID caching and retransmission; BEP 12 tiers announced in parallel with back-off. Peers are
  used as each tracker answers, and `NSAllowsArbitraryLoads` lets the app reach `http://` trackers.
- **DHT** — BEP 5 node: XOR routing table, iterative `get_peers` lookups that hand peers over as they're found, token-validated
  `announce_peer`, responses to incoming queries, routing table persisted across launches.
- **Local Peer Discovery** — BEP 14 multicast announcements for public torrents.
- **Storage** — `pread`/`pwrite` with a bounded descriptor cache; padding never touches disk; moves,
  renames, deletion to Trash, recheck, and `fsync` before progress is recorded.
- **Destinations** — a torrent can go somewhere other than this Mac (`TorrentDestination`).
  `StreamingStorage` then keeps verified pieces in memory (48 MB at most), sends files from first byte to
  last, and only asks peers for the pieces that come next, so a slow upload slows the download. Bookmarks
  let it continue after an interruption. With no local copy, these torrents don't seed.
- **Resume database** — SQLite (system `libsqlite3`) in Application Support.
- **TorrentController** (one actor per torrent) — connections, choking (tit-for-tat + optimistic),
  request pipelining sized to throughput, hash verification, peer banning, uploads, metadata,
  PEX, announces, streaming focus, resume data and crash recovery.
- **TorrentSession** (actor) — public API, queue manager (priority, then position; force start;
  seeding goals), global/alternative/scheduled limits divided between transfers by priority with a
  work-conserving water-filling allocator, incoming listener, network-path monitoring, updates stream.
- **StreamServer** — loopback HTTP with byte ranges; each read moves the picker's deadline window,
  so playback and seeking fetch the needed pieces first.

### Concurrency model
All mutable engine state is isolated to actors (`TorrentSession`, `TorrentController`,
`DiskStorage`, `DHTNode`, `TrackerAnnouncer`, `ResumeDatabase`). Network reads and disk I/O run
off-actor and hop back with results. Rate limiting is non-blocking: request scheduling asks how many
bytes are available now and defers the rest to the next tick. The session's update loop ticks once
per second only while something is active and otherwise sleeps until woken.

### Reliability
- Progress is saved every few seconds while it changes, always after `fsync`, so saved progress
  never claims data a power loss could erase.
- A torrent found running at launch was interrupted; pieces written after the last save are
  recovered by verifying only what's missing (`recoversDownloadedDataAfterAnInterruption` test).
- Network loss pauses connection attempts; when the path is restored, peers are retried, back-off
  is reset and every transfer re-announces.

## Interface

- **Window** — native unified toolbar over a neutral canvas (near-black / soft grey, pure black/white
  with Increase Contrast). Floating Liquid Glass panels: the sidebar (source list) and the
  inspector, both reaching the top edge; toolbar controls align with the panels. A floating glass
  overview capsule; a contextual action capsule morphs out of it on selection.
- **Transfers** — a native `Table` with sortable, customizable columns, context menus, keyboard
  shortcuts, drag and drop, paste and multi-selection.
- **Inspector** — General, Files (hierarchy, per-file priority, rename, play), Peers, Trackers,
  Pieces (availability map) and Activity (speed chart, events).
- **Colours** — the system accent colour (selection, downloads), system green (uploads/seeding),
  purple (checking) and red (errors); no custom accent overrides the person's setting.
- **Help** — a window opened from the Help menu, the sidebar's ? button, Settings › General or the menu
  bar icon's menu.
- **Where downloads go** — the downloads folder, or a question each time (Settings › Downloads). RSS
  rules and Shortcuts never ask.
- **Colours in Light Mode** — a soft grey canvas with white panels and cards (`Palette.swift`). Glass
  follows the tint chosen in System Settings in both modes.
- **Video & Audio** — a link bar for one or more links, format and quality choices, and the downloads.
  Links are looked up a few at a time, each with its own result or error.
- **Settings** — a window with the same glass sidebar as the main one, in four groups: App
  (General, Appearance, Notifications, Widgets), Transfers (Downloads, Queue, Bandwidth), Network
  (Connection, Privacy, Advanced) and About (Open Source). It shares its state with the main window, so
  changes show in both. `WindowGrouping` attaches Settings, Help and Sparkle's windows to the main window:
  Mission Control shows them as one, and the front one keeps the focus until it closes.
- **Updates** — Sparkle checks GitHub Releases. A newer version appears above the storage bar in the
  sidebar, in Settings › General and in the menus. See RELEASE.md.
- **Language** — follows the system language, or the one chosen for Swirl in System Settings ›
  General › Language & Region. String Catalogs hold English, German, Spanish, French, Hindi, Italian,
  Japanese, Korean, Brazilian Portuguese, Russian and Simplified Chinese; other languages show
  English. Engine messages live in the app's catalog too, marked as manually managed, because Xcode
  doesn't extract them from the package.
- **First launch** — a permissions screen (notifications, download folder, local network, default
  app, open at login, menu bar), revisitable from Settings › General.

## Video and audio downloads

The app is sandboxed, which rules out running tools like yt-dlp and FFmpeg freely, so an XPC service
without a sandbox runs them. macOS starts it with the first lookup, and it quits 15 seconds after the
last one finishes, so it uses no memory otherwise.

- **Tools** — `Scripts/fetch-media-tools.sh` prepares pinned, checksummed versions in
  `Vendor/MediaTools`. `Scripts/build-ffmpeg.sh` builds FFmpeg from source with every decoder, demuxer
  and protocol but only the encoders and formats the app offers, and `Scripts/media-tools/shrink.py`
  repacks yt-dlp's Python modules. Together they take 53 MB instead of 113.
  `Scripts/embed-media-tools.sh` (a build phase) puts them inside the service.
  Sites change often, so when a download fails in a way a newer yt-dlp might fix, `MediaTools` fetches
  the latest release, checks it against its published checksum and tries once more.
- **YouTube** needs a JavaScript engine. `js/qjs` runs macOS's own, about ten times faster than
  QuickJS, which is the fallback. Those scripts get no network, no writing and no access to home folders.
- **Lookups** are saved for an hour, so a download starts without asking the site again.
- **Files** are finished in the service's folder and handed over as an open file. The app saves them
  with its own access, cloning instead of copying on the same disk, so the service never needs access
  to people's folders.
- **Playing early** uses the site's own stream (HLS, or a file with picture and sound) while the
  download continues separately. Sites without one can be played once the download is done.

## System integration

| Feature | Implementation |
| --- | --- |
| Dock | `NSDockTile` content view only while transferring: the system-rendered icon for the current icon style, dimmed and filling with its own colours from bottom to top. `ActiveTransfers` combines every download by size, or every upload toward its seeding goal (or a ratio of 1) when nothing is downloading. Idle → native icon. |
| Menu bar | `NSStatusItem` showing only the arrow from the app icon: click for a SwiftUI popover, right-click for a command menu. Optional. |
| Notifications | `UNUserNotificationCenter` with a Show in Finder action; provisional first, optional sound. |
| Widgets | WidgetKit small/medium/large with interactive pause/resume and an alternative-speeds toggle. |
| Control Center | `ControlWidgetToggle` (alternative speeds) and `ControlWidgetButton` (pause all), macOS 26+. |
| App Intents | Status, pause/resume all, toggle speeds, add magnet link, pause/resume a transfer entity. |
| Floating panel | A floating mini transfers window (`.windowLevel(.floating)`). |
| Live Activities | ActivityKit on macOS 27.3 and later: the app icon filling in the menu bar while transferring; opened, it lists up to four transfers with their speeds, and Pause. macOS only lets the frontmost app start one; updates continue in the background. Earlier versions use the menu bar item, Dock tile and floating panel. |

The first launch of a new install opens with a film over the whole screen (`App/Views/Intro`). It's drawn with
`Canvas` for any moment in time, waits until the app has finished opening behind it, and then shrinks into the main
window. Someone who reduces motion sees its last frame. To look at it again: `open -a Swirl --args -playIntro YES`.

Widgets and controls never run the engine. They read a small JSON snapshot in a folder that both
have an entitlement for (`SharedFolder`) and send commands through a file-locked queue plus a Darwin notification that wakes the
app.

## Performance notes
- Quitting hides the windows at once, waits for every save, and gives trackers at most 0.3 seconds.
- No timers while idle: the session loop, Dock tile and menu bar only change on events.
- The Dock tile redraws in half-percent steps; widgets reload on meaningful changes and at most
  once a minute while active.
- Bounded resources: connection budget, per-torrent peers, request queues, file descriptors,
  message sizes, DHT tables and stored peers.

## Cloud storage
`CloudStorage` in the package has a driver for each service (`CloudDrive`); the app adds the interface.

- **Services** — S3's protocol covers Amazon S3, Backblaze B2, Cloudflare R2 and Google Cloud Storage.
  Azure, Box and OneDrive for Business use their own APIs with an app's credentials. FTP uses macOS's
  libcurl, and SFTP macOS's `ssh`, which gets passwords through a pipe and keys through an agent of its
  own. Services that need a sign-in page aren't supported.
- **Keys** — connections are only ever written to disk in a `SecretFile`: ML-KEM-1024 with the private key
  in the Secure Enclave, and AES-256-GCM. There's no fallback to anything weaker.
  Fields that are part of signing in (`CloudField.isCredential`) are never shown again after connecting.
- **Writing** — a `CloudWriter` takes a file while it's still being made. `PartWriter` sends parts side by
  side, tries again after errors and remembers which ones arrived.
- **Web downloads** — `MediaPipeline` passes yt-dlp's output through FFmpeg straight to a writer with pipes.
- **Playing** — `CloudPlayback` serves a file to a player on this Mac in 2 MB chunks with read-ahead.
  Fragmented MP4s, which streaming produces, get an HLS playlist made from the index at their end.
- **Logos** — `Assets.xcassets/Cloud-*` holds each company's own artwork, from its website or icon package,
  only placed on a square. They're trademarks of their owners, so don't recolour or redraw them.
- **Tests** — the web services are simulated in the test process, and SFTP uses macOS's `sftp-server`
  without a network. `CLOUD_TEST_PUBLIC=1 swift test --filter PublicServerTests` also signs in to a public
  FTP and SFTP test server.
