# SwiftTorrent Architecture

SwiftTorrent is a native, Apple Silicon–only macOS BitTorrent client written entirely in Swift 6
with strict concurrency. The only third-party dependency is
[Sparkle](https://sparkle-project.org), which installs app updates.

```
SwiftTorrent.app ─────────────── SwiftUI + AppKit interface, system integrations
 ├─ links TorrentKit (local Swift package)
 │   ├─ TorrentCore ──────────── pure protocol & data model (no networking)
 │   └─ TorrentEngine ────────── networking, peers, trackers, DHT, storage, session
 └─ embeds SwiftTorrent Widget Extension.appex ─ widgets + Control Center controls
       └─ shares only /Shared (snapshot model, intents, glyph) — never the engine
```

## Targets and folders

| Folder | Target | Purpose |
| --- | --- | --- |
| `Packages/TorrentKit/Sources/TorrentCore` | Swift package | Bencode, metainfo (v1/v2/hybrid), magnet links, bitfields, storage layout, Merkle verification, piece picker, bandwidth primitives, torrent creation |
| `Packages/TorrentKit/Sources/TorrentEngine` | Swift package | Network transport, peer wire protocol, encryption, trackers, DHT, Local Peer Discovery, disk storage, resume database, torrent controllers, session, streaming server |
| `App/` | SwiftTorrent | Interface, models, integrations (Dock, menu bar, notifications, widgets bridge), App Intents |
| `Widget Extension/` | Widget extension | Small/medium/large widgets, Control Center controls |
| `Shared/` | App + extension | App Group access, shared transfer snapshot, command queue, shared intents, formatting, brand glyph |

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
  connection-ID caching and retransmission; BEP 12 tiers announced in parallel with back-off.
- **DHT** — BEP 5 node: XOR routing table, iterative `get_peers` lookups, token-validated
  `announce_peer`, responses to incoming queries, routing table persisted across launches.
- **Local Peer Discovery** — BEP 14 multicast announcements for public torrents.
- **Storage** — `pread`/`pwrite` with a bounded descriptor cache; padding never touches disk; moves,
  renames, deletion to Trash, recheck, and `fsync` before progress is recorded.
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

- **Window** — native unified toolbar over a neutral canvas (near-black / white, pure black/white
  with Increase Contrast). Floating Liquid Glass panels: the sidebar (source list) and the
  inspector, both reaching the top edge; toolbar controls align with the panels. A floating glass
  overview capsule; a contextual action capsule morphs out of it on selection.
- **Transfers** — a native `Table` with sortable, customizable columns, context menus, keyboard
  shortcuts, drag and drop, paste and multi-selection.
- **Inspector** — General, Files (hierarchy, per-file priority, rename, play), Peers, Trackers,
  Pieces (availability map) and Activity (speed chart, events).
- **Colours** — the system accent colour (selection, downloads), system green (uploads/seeding),
  purple (checking) and red (errors); no custom accent overrides the person's setting.
- **Settings** — a window with the same glass sidebar as the main one, in three groups: App
  (General, Appearance, Notifications, Widgets), Transfers (Downloads, Queue, Bandwidth) and Network
  (Connection, Privacy, Advanced). It shares its state with the main window, so changes show in both.
- **Updates** — Sparkle checks GitHub Releases. A newer version appears above the storage bar in the
  sidebar, in Settings › General and in the menus. See RELEASE.md.
- **Language** — follows the system language, or the one chosen for SwiftTorrent in System Settings ›
  General › Language & Region. String Catalogs hold English, German, Spanish, French, Hindi, Italian,
  Japanese, Korean, Brazilian Portuguese, Russian and Simplified Chinese; other languages show
  English. Engine messages live in the app's catalog too, marked as manually managed, because Xcode
  doesn't extract them from the package.
- **First launch** — a permissions screen (notifications, download folder, local network, default
  app, open at login, menu bar), revisitable from Settings › General.

## System integration

| Feature | Implementation |
| --- | --- |
| Dock | `NSDockTile` content view only while transferring: the system-rendered icon for the current icon style, dimmed, with a progress ring (download) or up arrow (upload). Idle → native icon. |
| Menu bar | `NSStatusItem` showing only the vortex template glyph: click for a SwiftUI popover, right-click for a command menu. Optional. |
| Notifications | `UNUserNotificationCenter` with a Show in Finder action; provisional first, optional sound. |
| Widgets | WidgetKit small/medium/large with interactive pause/resume and an alternative-speeds toggle. |
| Control Center | `ControlWidgetToggle` (alternative speeds) and `ControlWidgetButton` (pause all), macOS 26+. |
| App Intents | Status, pause/resume all, toggle speeds, add magnet link, pause/resume a transfer entity. |
| Floating panel | A floating mini transfers window (`.windowLevel(.floating)`). |
| Live Activities | ActivityKit on macOS 27.3 and later: a progress icon in the menu bar while downloading, with details and Pause when opened. macOS only lets the frontmost app start one; updates continue in the background. Earlier versions use the menu bar item, Dock tile and floating panel. |

Widgets and controls never run the engine. They read a small JSON snapshot in the App Group
container and send commands through a file-locked queue plus a Darwin notification that wakes the
app.

## Performance notes
- No timers while idle: the session loop, Dock tile and menu bar only change on events.
- The Dock tile redraws in half-percent steps; widgets reload on meaningful changes and at most
  once a minute while active.
- Bounded resources: connection budget, per-torrent peers, request queues, file descriptors,
  message sizes, DHT tables and stored peers.
