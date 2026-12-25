# SwiftTorrent

A native BitTorrent client for Macs with Apple silicon, written entirely in Swift with SwiftUI,
AppKit and Liquid Glass. No Electron, no web views, no third-party dependencies except
[Sparkle](https://sparkle-project.org) for app updates.

![App icon in every appearance](Docs/Images/app-icon-appearances.png)

## Highlights
- **Complete engine** — BitTorrent v1, v2 and hybrid; magnet links with metadata exchange; HTTP(S)
  and UDP trackers with tiers; DHT; peer exchange; Local Peer Discovery; Fast extension; encrypted
  connections; resume data with crash recovery; rechecking; streaming while downloading.
- **Priorities** — Highest, High, Medium and Low for transfers (queue order, share of limited
  bandwidth, connections and upload slots) and for files within a transfer (strict download order).
- **Bandwidth** — global, per-transfer, alternative and scheduled limits, shared by priority.
- **Interface** — floating Liquid Glass sidebar and inspector, customizable transfer table, file
  hierarchy, peers, trackers, piece map and live speed chart; native colours, Dark Mode, Light Mode
  and Increase Contrast.
- **System integration** — live Dock progress ring, menu bar item, Live Activities (macOS 27.3), notifications, widgets, Control
  Center controls, App Intents and Shortcuts, RSS feeds with auto-download rules.
- **Languages** — follows the system language: English, German, Spanish, French, Hindi, Italian,
  Japanese, Korean, Brazilian Portuguese, Russian and Simplified Chinese.

## Documentation
- [Architecture](Docs/ARCHITECTURE.md)
- [Building and testing](Docs/BUILDING.md)
- [Releasing and notarization](Docs/RELEASE.md)
