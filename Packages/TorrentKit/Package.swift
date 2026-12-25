// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "TorrentKit",
  platforms: [.macOS(.v26)],
  products: [
    .library(name: "TorrentKit", targets: ["TorrentCore", "TorrentEngine"]),
  ],
  // Messages people can see use `String(localized:)`, which looks them up in the app's String Catalog
  // (App/Localizable.xcstrings). Add new ones there too.
  targets: [
    // Pure protocol and data model code: bencode, metainfo, magnet links, piece selection,
    // hashing and verification. No networking, no file I/O beyond torrent creation.
    .target(name: "TorrentCore"),
    // Networking, peer wire protocol, trackers, DHT, discovery, storage and the session.
    .target(
      name: "TorrentEngine",
      dependencies: ["TorrentCore"],
      linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    .testTarget(name: "TorrentCoreTests", dependencies: ["TorrentCore"]),
    .testTarget(name: "TorrentEngineTests", dependencies: ["TorrentEngine", "TorrentCore"]),
  ],
  swiftLanguageModes: [.v6]
)
