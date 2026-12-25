import Foundation
import Testing
@testable import TorrentEngine

/// End-to-end transfers between two real sessions over the loopback interface.
@Suite("Loopback transfers", .serialized, .timeLimit(.minutes(2)))
struct LoopbackTransferTests {
  struct Workspace {
    let root = FileManager.default.temporaryDirectory.appending(path: "SwiftTorrentE2E-\(UUID().uuidString)")
    var seedDirectory: URL { root.appending(path: "seed") }
    var leechDirectory: URL { root.appending(path: "leech") }

    func makeContent() throws -> URL {
      let content = seedDirectory.appending(path: "Holiday Album")
      var generator = SystemRandomNumberGenerator()
      for (name, size) in [("photos/a.raw", 700_000), ("photos/b.raw", 333_333), ("notes.txt", 12_345), ("empty.txt", 0)] {
        let url = content.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((0..<size).map { _ in UInt8.random(in: 0...255, using: &generator) }).write(to: url)
      }
      return content
    }

    func session(_ name: String, directory: URL, encryption: EncryptionMode) -> TorrentSession {
      var configuration = SessionConfiguration(downloadDirectory: directory)
      configuration.listenPort = UInt16.random(in: 40000...60000)
      configuration.dhtEnabled = false
      configuration.lpdEnabled = false
      configuration.encryption = encryption
      return TorrentSession(configuration: configuration, databaseURL: root.appending(path: "\(name).sqlite"))
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
  }

  static func waitForCompletion(_ session: TorrentSession, id: TorrentID) async throws {
    let deadline = ContinuousClock.now + .seconds(45)
    while ContinuousClock.now < deadline {
      if let details = await session.details(for: id) {
        let t = details.snapshot
        if Trace.enabled {
          print("[\(t.name)] \(t.activity) progress=\(String(format: "%.3f", t.progress)) peers=\(details.peers.count) down=\(Int(t.downloadRate)) check=\(t.checkProgress ?? -1) events=\(details.events.prefix(3).map(\.message))")
        }
        if t.isComplete, t.activity == .seeding { return }
      }
      try await Task.sleep(for: .milliseconds(500))
    }
    Issue.record("Transfer did not complete in time")
  }

  static func assertIdentical(_ a: URL, _ b: URL) throws {
    let fm = FileManager.default
    let base = a.resolvingSymlinksInPath().path
    let files = try #require(fm.enumerator(at: a.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isRegularFileKey]))
    var count = 0
    for case let url as URL in files where (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
      let relative = String(url.resolvingSymlinksInPath().path.dropFirst(base.count))
      let other = URL(filePath: b.resolvingSymlinksInPath().path + relative)
      #expect(try Data(contentsOf: url) == Data(contentsOf: other), "\(relative) differs")
      count += 1
    }
    #expect(count == 4)
  }

  @Test(arguments: [EncryptionMode.disabled, .require], [TorrentCreator.Format.v1, .hybrid, .v2])
  func transfersTorrentFile(encryption: EncryptionMode, format: TorrentCreator.Format) async throws {
    let workspace = Workspace()
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    var options = TorrentCreator.Options()
    options.format = format
    options.pieceLength = 32 * 1024
    let torrent = try TorrentCreator().create(from: content, options: options)

    let seeder = workspace.session("seed", directory: workspace.seedDirectory, encryption: encryption)
    let leecher = workspace.session("leech", directory: workspace.leechDirectory, encryption: encryption)
    await seeder.start()
    await leecher.start()

    let id = try await seeder.add(torrentFile: torrent)
    try await Self.waitForCompletion(seeder, id: id)  // finds the existing data by rechecking it
    _ = try await leecher.add(torrentFile: torrent)
    await leecher.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort))
    try await Self.waitForCompletion(leecher, id: id)
    try Self.assertIdentical(content, workspace.leechDirectory.appending(path: "Holiday Album"))

    let details = try #require(await leecher.details(for: id))
    #expect(details.hashFailures == 0)
    #expect(details.files.allSatisfy { $0.progress == 1 })
    await seeder.shutdown()
    await leecher.shutdown()
  }

  @Test func transfersFromMagnetLinkWithMetadataExchange() async throws {
    let workspace = Workspace()
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    var options = TorrentCreator.Options()
    options.pieceLength = 16 * 1024
    let torrent = try TorrentCreator().create(from: content, options: options)
    let magnet = MagnetLink.magnetURI(for: try Metainfo(data: torrent).info, trackers: [])

    let seeder = workspace.session("seed", directory: workspace.seedDirectory, encryption: .prefer)
    let leecher = workspace.session("leech", directory: workspace.leechDirectory, encryption: .prefer)
    await seeder.start()
    await leecher.start()
    let id = try await seeder.add(torrentFile: torrent)
    try await Self.waitForCompletion(seeder, id: id)

    let leechID = try await leecher.add(magnet: magnet)
    #expect(leechID == id)
    await leecher.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort))
    try await Self.waitForCompletion(leecher, id: id)
    try Self.assertIdentical(content, workspace.leechDirectory.appending(path: "Holiday Album"))
    await seeder.shutdown()
    await leecher.shutdown()
  }

  @Test func recoversDownloadedDataAfterAnInterruption() async throws {
    let workspace = Workspace()
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    let torrent = try TorrentCreator().create(from: content, options: TorrentCreator.Options())

    // A session starts the download, then dies without shutting down (crash or power loss).
    var interrupted: TorrentSession? = workspace.session("leech", directory: workspace.leechDirectory, encryption: .prefer)
    await interrupted?.start()
    let id = try #require(try await interrupted?.add(torrentFile: torrent))
    try await Task.sleep(for: .seconds(2))
    // Data reached the disk after the last progress save.
    let destination = workspace.leechDirectory.appending(path: "Holiday Album")
    try? FileManager.default.removeItem(at: destination)
    try FileManager.default.copyItem(at: content, to: destination)
    interrupted = nil

    // On relaunch the data is recovered instead of downloaded again.
    let relaunched = workspace.session("leech", directory: workspace.leechDirectory, encryption: .prefer)
    await relaunched.start()
    try await Self.waitForCompletion(relaunched, id: id)
    let details = try #require(await relaunched.details(for: id))
    #expect(details.snapshot.downloadedTotal == 0, "nothing should have been downloaded again")
    #expect(details.events.contains { $0.message.hasPrefix("Recovered") })
    await relaunched.shutdown()
  }

  @Test func resumesFromDatabaseAfterRestart() async throws {
    let workspace = Workspace()
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    let torrent = try TorrentCreator().create(from: content, options: TorrentCreator.Options())
    var session = workspace.session("seed", directory: workspace.seedDirectory, encryption: .prefer)
    await session.start()
    let id = try await session.add(torrentFile: torrent)
    try await Self.waitForCompletion(session, id: id)
    await session.setLabels(id, ["Photos"])
    await session.shutdown()

    session = workspace.session("seed", directory: workspace.seedDirectory, encryption: .prefer)
    await session.start()
    let updates = await session.updates()
    for await update in updates {
      guard let restored = update.torrents.first(where: { $0.id == id }) else { continue }
      #expect(restored.progress == 1)
      #expect(restored.labels == ["Photos"])
      break
    }
    await session.shutdown()
  }
}
