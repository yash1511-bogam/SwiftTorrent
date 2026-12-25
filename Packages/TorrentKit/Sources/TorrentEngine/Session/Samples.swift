import Foundation

/// Realistic sample data for SwiftUI previews and interface review. Never used by the engine.
extension TorrentSnapshot {
  public static let samples: [TorrentSnapshot] = {
    let now = Date()
    func make(
      _ index: Int, _ name: String, _ activity: TorrentActivity, progress: Double, size: Int64, down: Double = 0,
      up: Double = 0, seeds: Int = 0, peers: Int = 0, swarm: (Int, Int)? = nil, ratio: Double = 0, labels: [String] = [],
      trackers: [String] = ["tracker.opentrackr.org"], error: String? = nil, check: Double? = nil
    ) -> TorrentSnapshot {
      let hash = Hashing.sha1(Data(name.utf8))
      let completed = Int64(Double(size) * progress)
      return TorrentSnapshot(
        id: TorrentID(rawValue: hash.hexString), name: name, activity: activity, hasMetadata: activity != .fetchingMetadata,
        progress: progress, checkProgress: check, wantedSize: size, totalSize: size, completedSize: completed,
        downloadRate: down, uploadRate: up, eta: down > 0 ? Double(size - completed) / down : nil, connectedSeeds: seeds,
        connectedPeers: peers, swarmSeeds: swarm?.0, swarmLeechers: swarm?.1, uploadedTotal: Int64(Double(completed) * ratio),
        downloadedTotal: completed, ratio: ratio, addedDate: now.addingTimeInterval(-Double(index) * 86_400 * 1.7),
        completedDate: progress >= 1 ? now.addingTimeInterval(-Double(index) * 3_600 * 5) : nil,
        savePath: FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].path, errorMessage: error,
        isPrivate: false, labels: labels, trackerHosts: trackers, isSequential: false, isForceStarted: false,
        queuePosition: index, availability: activity == .downloading ? 3.42 : 12.0, infoHashV1: hash.hexString,
        infoHashV2: index % 2 == 0 ? Hashing.sha256(Data(name.utf8)).hexString : nil,
        version: index % 2 == 0 ? .hybrid : .v1, downloadLimit: nil, uploadLimit: nil,
        magnetURI: "magnet:?xt=urn:btih:\(hash.hexString)",
        priority: [TransferPriority.highest, .high, .normal, .low][index % 4])
    }
    return [
      make(0, "Ubuntu 26.04 LTS Desktop (arm64)", .downloading, progress: 0.724, size: 6_420_000_000, down: 18_400_000, up: 1_240_000, seeds: 38, peers: 12, swarm: (2_841, 312), ratio: 0.08, labels: ["Linux"]),
      make(1, "Blender Studio – Open Movie Collection", .downloading, progress: 0.413, size: 21_800_000_000, down: 6_300_000, up: 410_000, seeds: 17, peers: 24, swarm: (406, 189), ratio: 0.02, labels: ["Video"], trackers: ["tracker.example.org"]),
      make(2, "Fedora Workstation 44 Live", .seeding, progress: 1, size: 2_340_000_000, up: 2_100_000, seeds: 0, peers: 9, swarm: (1_204, 87), ratio: 1.84, labels: ["Linux"]),
      make(3, "Big Buck Bunny (4K, 60 fps)", .paused, progress: 0.182, size: 7_900_000_000, seeds: 0, peers: 0, swarm: (88, 12), labels: ["Video"]),
      make(4, "Debian 13 netinst", .seeding, progress: 1, size: 784_000_000, up: 320_000, peers: 3, swarm: (930, 44), ratio: 4.12, labels: ["Linux"]),
      make(5, "Internet Archive – Public Domain Audiobooks", .fetchingMetadata, progress: 0, size: 0, seeds: 0, peers: 4),
      make(6, "Arch Linux 2026.12.01", .queuedForDownload, progress: 0, size: 1_310_000_000, swarm: (512, 33), labels: ["Linux"]),
      make(7, "Sintel (2010) 1080p", .checking, progress: 0.66, size: 1_120_000_000, check: 0.66),
      make(8, "NASA Earth Observatory Imagery", .stopped, progress: 1, size: 48_200_000_000, ratio: 0.71, trackers: ["academictorrents.com"]),
      make(9, "OpenStreetMap Planet Extract", .error, progress: 0.31, size: 72_400_000_000, trackers: ["academictorrents.com"], error: "The disk is full. Free some space, then resume."),
    ]
  }()
}

extension TorrentDetails {
  /// Sample details matching a sample snapshot.
  public static func sample(for snapshot: TorrentSnapshot) -> TorrentDetails {
    let paths: [[String]] = [
      ["\(snapshot.name).iso"], ["Extras", "Release Notes.pdf"], ["Extras", "SHA256SUMS"], ["Extras", "Wallpapers", "Aurora.heic"],
      ["Extras", "Wallpapers", "Meadow.heic"],
    ]
    let sizes: [Int64] = [max(snapshot.wantedSize - 40_000_000, 0), 2_400_000, 1_200, 18_000_000, 19_600_000]
    let files = paths.enumerated().map { index, path in
      FileSnapshot(
        index: index, path: path, length: sizes[index], progress: index == 2 ? 1 : snapshot.progress,
        priority: index == 4 ? .skip : (index == 1 ? .high : .normal))
    }
    let clients = ["qBittorrent 5.1.2", "Transmission 4.1", "libtorrent 2.0.11", "Deluge 2.2", "µTorrent 3.6", "BiglyBT 4.0"]
    var peers: [PeerSnapshot] = []
    let sources: [PeerSource] = [.tracker, .dht, .pex, .lpd]
    for index in 0..<8 {
      let host = "203.0.113.\(20 + index * 7)"
      let port = UInt16(51_000 + index * 13)
      let progress: Double = index < 3 ? 1 : Double(index) / 9
      let down: Double = index < 5 ? snapshot.downloadRate / Double(index + 2) : 0
      let up: Double = index > 2 ? snapshot.uploadRate / Double(index + 1) : 0
      let since = Date().addingTimeInterval(-Double(index) * 240)
      peers.append(
        PeerSnapshot(
          address: PeerAddress(host: host, port: port), client: clients[index % clients.count], progress: progress,
          downloadRate: down, uploadRate: up, downloaded: 0, uploaded: 0, isEncrypted: index % 3 != 2,
          isIncoming: index % 4 == 1, source: sources[index % 4], isChokingUs: index > 5, isInterestedInUs: index > 2,
          amChoking: index < 3, amInterested: index < 6, isSnubbed: false, isSeed: index < 3, connectedSince: since))
    }
    var trackers = [
      TrackerStatus(url: "udp://tracker.opentrackr.org:1337/announce", tier: 0),
      TrackerStatus(url: "https://torrent.example.org/announce", tier: 1),
    ]
    trackers[0].state = .working
    trackers[0].seeders = snapshot.swarmSeeds
    trackers[0].leechers = snapshot.swarmLeechers
    trackers[0].peersReceived = 74
    trackers[0].responseTime = 0.084
    trackers[0].lastAnnounce = Date().addingTimeInterval(-300)
    trackers[0].nextAnnounce = Date().addingTimeInterval(1_500)
    trackers[1].state = .failed
    trackers[1].message = "Connection timed out"

    let pieceCount = 1_200
    var have = Bitfield(count: pieceCount)
    var generator = SystemRandomNumberGenerator()
    for piece in 0..<pieceCount where Double.random(in: 0...1, using: &generator) < snapshot.progress { have[piece] = true }
    var downloading: [Int: Double] = [:]
    for piece in (0..<pieceCount).filter({ !have[$0] }).prefix(14) { downloading[piece] = Double.random(in: 0.1...0.9, using: &generator) }
    let availability = (0..<pieceCount).map { _ in UInt16.random(in: 1...40, using: &generator) }

    let history = (0..<120).map { i -> SpeedSample in
      let wave = 0.75 + 0.25 * sin(Double(i) / 9)
      return SpeedSample(
        date: Date().addingTimeInterval(Double(i - 120) * 2.5), download: snapshot.downloadRate * wave,
        upload: snapshot.uploadRate * (0.8 + 0.2 * cos(Double(i) / 7)))
    }
    let events = [
      ActivityEvent(date: Date().addingTimeInterval(-40), kind: .info, message: "Piece 812 verified"),
      ActivityEvent(date: Date().addingTimeInterval(-300), kind: .warning, message: "Tracker torrent.example.org timed out"),
      ActivityEvent(date: Date().addingTimeInterval(-900), kind: .info, message: "Started"),
      ActivityEvent(date: Date().addingTimeInterval(-960), kind: .info, message: "Added"),
    ]
    return TorrentDetails(
      snapshot: snapshot, files: files, peers: peers, trackers: trackers,
      pieces: PieceMapSnapshot(pieceCount: pieceCount, pieceLength: 4_194_304, have: have, downloading: downloading, availability: availability),
      events: events, speedHistory: history, comment: "Official release image.", createdBy: "mktorrent 1.1",
      creationDate: Date().addingTimeInterval(-86_400 * 12), pieceLength: 4_194_304,
      contentURL: URL(filePath: snapshot.savePath).appending(path: snapshot.name), wastedBytes: 0, hashFailures: 0)
  }
}
