<div align="center">

<img src="Docs/Images/app-icon.png" width="144" alt="Swirl's app icon: a layered neon arrow pointing down">

# Swirl

**A native BitTorrent client and media downloader for Mac.**

Built entirely in Swift for Apple silicon. No Electron, no web views.

[![Build](https://github.com/yash1511-bogam/Swirl/actions/workflows/build.yml/badge.svg)](https://github.com/yash1511-bogam/Swirl/actions/workflows/build.yml)
![macOS 26 or later](https://img.shields.io/badge/macOS-26%20or%20later-1f6feb)
![Apple silicon](https://img.shields.io/badge/Mac-Apple%20silicon-6e40c9)
![Swift 6](https://img.shields.io/badge/Swift-6-f05138)

[**Download the latest version**](https://github.com/yash1511-bogam/Swirl/releases/latest) · [Features](#features) · [Install](#install) · [Build from source](#build-from-source) · [Documentation](#documentation)

</div>

---

Swirl downloads torrents, and video and audio from the web, in an app that looks and behaves like the
rest of macOS. Files can go to your Mac or straight to your own cloud storage. Everything it needs is
inside the app, so there's nothing else to install.

## Features

### Transfers
- **Complete protocol support** — BitTorrent v1, v2 and hybrid torrents, magnet links, HTTP(S) and UDP
  trackers, DHT, peer exchange, Local Peer Discovery and encrypted connections.
- **Play while downloading** — start watching before a transfer finishes.
- **Priorities** — Highest, High, Medium and Low, for whole transfers and for single files.
- **Speed limits** — global, per transfer, alternative and on a schedule.
- **Safe restarts** — progress is saved as it goes and recovered after an interruption.
- **RSS feeds** — with rules that download new items automatically.

### Video and audio
- Paste one or more links, then choose a format and a quality the site offers.
- **Video** — MP4, MOV, MKV, WebM, AVI and FLV.
- **Audio** — MP3, M4A, AAC, WAV, FLAC, ALAC, Opus and OGG.

### Cloud storage
- Download directly to your own storage, without keeping a copy on the Mac.
- Browse files and play them. The player only fetches the parts it plays.
- Credentials are encrypted on disk with post-quantum cryptography (ML-KEM-1024 and AES-256-GCM).

| Object storage | Servers | Business drives |
| --- | --- | --- |
| Amazon S3, Backblaze B2, Cloudflare R2, Google Cloud Storage, Azure Blob Storage | SFTP, FTP and FTPS | Box, OneDrive for Business |

### Made for macOS
- **Liquid Glass interface** with Light Mode, Dark Mode and Increase Contrast.
- **Dock and menu bar** — the Dock icon fills up as transfers progress, and a menu bar item shows them at
  a glance.
- **Live Activities**, on macOS 27.3 or later.
- **Notifications, Shortcuts, widgets and Control Center controls.**
- **11 languages** — English, German, Spanish, French, Hindi, Italian, Japanese, Korean, Brazilian
  Portuguese, Russian and Simplified Chinese.

<div align="center">

<img src="Docs/Images/dock-progress.png" width="560" alt="The Dock icon filling from bottom to top as a download progresses">

*The Dock icon fills with its own colours as a download progresses.*

</div>

## Install

**Requirements:** a Mac with Apple silicon (M1 or later) and macOS 26 or later. Intel Macs aren't supported.

1. Download the disk image from the [latest release](https://github.com/yash1511-bogam/Swirl/releases/latest).
2. Open it and drag Swirl into Applications.
3. Open Swirl. These builds aren't notarized by Apple, so macOS blocks the first launch. Go to
   **System Settings › Privacy & Security** and click **Open Anyway**. You only need to do this once.

Each release includes a SHA-256 checksum for the disk image.

**Updates** — Swirl looks for new versions when it opens and every hour after that. When there is one, it
appears at the bottom of the sidebar. Every update's signature is checked before it's installed.

> [!NOTE]
> Widgets and Control Center controls need an App Group to show live data, which takes an Apple Developer
> certificate. In the builds published here they show “Open Swirl” instead. See
> [Releasing](Docs/RELEASE.md#2-enable-the-app-group-widgets-and-controls).

## App icon

Swirl's icon adapts to every icon style in macOS.

<div align="center">

<img src="Docs/Images/app-icon-appearances.png" width="760" alt="The app icon in the Default, Dark, Clear Light, Clear Dark, Tinted Light and Tinted Dark styles">

</div>

## Build from source

You need Xcode 27.2 or later. Clone the repository, open the project and run the **Swirl** scheme:

```sh
git clone https://github.com/yash1511-bogam/Swirl.git
cd Swirl
open Swirl.xcodeproj
```

The first build also prepares FFmpeg, yt-dlp and QuickJS, which takes about five minutes, once.

To run the tests:

```sh
cd Packages/TorrentKit
xcodebuild test -scheme TorrentKit-Package -destination platform=macOS,arch=arm64
```

## Project structure

| Folder | Contents |
| --- | --- |
| `App` | The interface and the parts that connect to macOS |
| `Packages/TorrentKit` | The torrent engine, media downloads and cloud storage, with their tests |
| `Media Service` | The separate process that runs yt-dlp and FFmpeg |
| `Widget Extension` | Widgets, Control Center controls and Live Activities |
| `Shared` | Code used by both the app and its widgets |
| `Scripts` | Building, packaging and releasing |

## Documentation

- [Architecture](Docs/ARCHITECTURE.md) — how the engine, interface and services fit together
- [Building and testing](Docs/BUILDING.md) — requirements, tests, debugging and profiling
- [Releasing](Docs/RELEASE.md) — signing, notarization, updates and automatic builds

## Acknowledgements

Swirl includes these open-source projects. Their licences are in the app under **Settings › Open Source**
and in [`App/Resources/Licenses`](App/Resources/Licenses).

- [Sparkle](https://sparkle-project.org) — app updates
- [yt-dlp](https://github.com/yt-dlp/yt-dlp) — video and audio from websites
- [FFmpeg](https://ffmpeg.org) — media conversion
- [QuickJS](https://github.com/quickjs-ng/quickjs) — the JavaScript engine yt-dlp uses

## Responsible use

Only download and share content you have the right to, and follow the terms of the sites and services you use.
