# SwiftTorrent

A native BitTorrent client for Macs with Apple silicon, written entirely in Swift with SwiftUI,
AppKit and Liquid Glass. No Electron and no web views. It uses [Sparkle](https://sparkle-project.org)
for app updates, and [yt-dlp](https://github.com/yt-dlp/yt-dlp), [FFmpeg](https://ffmpeg.org) and
[QuickJS](https://github.com/quickjs-ng/quickjs) for video and audio downloads. They're inside the app,
so there's nothing else to install.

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
- **Video and audio from the web** — paste one or more links and choose MP4, MOV, MKV, WebM, AVI, FLV,
  MP3, M4A, WAV, FLAC, ALAC, AAC, Opus, OGG or the original, in any quality the site offers. Plays
  while it downloads where the site allows it.
- **Cloud storage** — downloads straight to Backblaze B2, Cloudflare R2, Amazon S3, Azure, Google Cloud
  Storage, SFTP, FTP, Box or OneDrive for Business without saving anything on the Mac, with a file browser
  and a player that only fetches what it plays. Keys are kept with post-quantum encryption.
- **System integration** — Dock icon that fills from bottom to top, menu bar item, Live Activities (macOS 27.3), notifications, widgets, Control
  Center controls, App Intents and Shortcuts, RSS feeds with auto-download rules.
- **Languages** — follows the system language: English, German, Spanish, French, Hindi, Italian,
  Japanese, Korean, Brazilian Portuguese, Russian and Simplified Chinese.

## Documentation
- [Architecture](Docs/ARCHITECTURE.md)
- [Building and testing](Docs/BUILDING.md)
- [Releasing and notarization](Docs/RELEASE.md)
