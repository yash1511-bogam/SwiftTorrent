import Foundation
import Testing
@testable import TorrentEngine

/// A removed transfer stays removed when the app opens again.
@Suite("Removing transfers", .serialized, .timeLimit(.minutes(1)))
struct RemovalTests {
  private let workspace = LoopbackTransferTests.Workspace()

  private func open() async -> TorrentSession {
    let session = workspace.session("library", directory: workspace.seedDirectory, encryption: .disabled)
    await session.start()
    return session
  }

  private func saved() async -> [String] {
    let database = ResumeDatabase(url: workspace.root.appending(path: "library.sqlite"))
    defer { Task { await database.close() } }
    return await database.loadAll().map(\.resume.name)
  }

  /// Once at once and once after a moment, because what brought them back was a save that finished late.
  @Test(arguments: [false, true], [false, true])
  func staysRemoved(deletingData: Bool, paused: Bool) async throws {
    defer { workspace.cleanup() }
    for round in 1...2 {
      let content = try workspace.makeContent()
      let torrent = try TorrentCreator().create(from: content, options: TorrentCreator.Options())
      let session = await open()
      var options = AddTorrentOptions()
      options.startPaused = paused
      let id = try await session.add(torrentFile: torrent, options: options)
      if round.isMultiple(of: 2) { try await Task.sleep(for: .milliseconds(150)) }
      await session.remove([id], deleteData: deletingData)
      try await Task.sleep(for: .milliseconds(150))
      #expect(await saved().isEmpty, "It came back while the app was open, in round \(round)")
      await session.shutdown()
      #expect(await saved().isEmpty, "It came back after quitting, in round \(round)")
      #expect(FileManager.default.fileExists(atPath: content.appending(path: "notes.txt").path) == !deletingData)
      try? FileManager.default.removeItem(at: content)
    }
  }

  @Test func staysRemovedWhenQuittingAtOnce() async throws {
    defer { workspace.cleanup() }
    for round in 1...2 {
      let content = try workspace.makeContent()
      let torrent = try TorrentCreator().create(from: content, options: TorrentCreator.Options())
      let session = await open()
      let id = try await session.add(torrentFile: torrent)
      let removal = Task { await session.remove([id], deleteData: true) }
      await Task.yield()
      await session.shutdown()
      await removal.value
      #expect(await saved().isEmpty, "It came back after quitting, in round \(round)")
      #expect(!FileManager.default.fileExists(atPath: content.appending(path: "notes.txt").path), "Its files are still there, in round \(round)")
    }
  }

  /// Magnet links that are still looking for their details are removed the same way, and other transfers aren't touched.
  @Test func keepsTheOthers() async throws {
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    let torrent = try TorrentCreator().create(from: content, options: TorrentCreator.Options())
    var session = await open()
    let kept = try await session.add(torrentFile: torrent)
    let removed = try await session.add(magnet: "magnet:?xt=urn:btih:\(String(repeating: "ab", count: 20))&dn=Gone")
    await session.remove([removed], deleteData: false)
    await session.shutdown()
    session = await open()
    #expect(await session.details(for: kept) != nil)
    #expect(await session.details(for: removed) == nil)
    #expect(await saved() == ["Holiday Album"])
    // And it can be added again afterwards.
    let again = try await session.add(magnet: "magnet:?xt=urn:btih:\(String(repeating: "ab", count: 20))&dn=Gone")
    #expect(again == removed)
    await session.shutdown()
    #expect(await saved().sorted() == ["Gone", "Holiday Album"])
  }
}
