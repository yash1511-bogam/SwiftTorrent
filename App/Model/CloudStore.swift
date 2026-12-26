import CloudStorage
import Foundation
import OSLog
import Observation
import TorrentEngine

/// The connected cloud services. Their keys are only ever saved in an encrypted file: see `SecretFile`.
@Observable
@MainActor
final class CloudStore {
  private(set) var accounts: [CloudAccount] = []
  /// Set when saved connections couldn't be opened.
  private(set) var vaultProblem: CloudError?
  /// The folder to show in the browser, for when something else wants to point at it.
  var shownFolder: CloudLocation?

  /// The connections and services whose details are open, by their `id`.
  var openForms: Set<String> = []

  @ObservationIgnored let playback = CloudPlayback()
  @ObservationIgnored private let vault: SecretFile<[CloudAccount]>
  @ObservationIgnored private let drives = CloudDrives()
  @ObservationIgnored private var loading: Task<Void, Never>?
  private static let logger = Logger(subsystem: "SwiftTorrent", category: "Cloud")

  init(url: URL) { vault = SecretFile(url: url) }

  /// Unlocks the saved connections. Transfers that use them wait for this.
  func load() async {
    if let loading { return await loading.value }
    let task = Task {
      let result = await Task.detached { [vault] in Result { try vault.load() ?? [] } }.value
      switch result {
      case .success(let saved):
        accounts = saved
        drives.replace(with: saved)
      case .failure(let error):
        vaultProblem = error as? CloudError ?? .vaultDamaged
        Self.logger.error("Couldn't open the saved connections: \(String(describing: error), privacy: .public)")
      }
    }
    loading = task
    await task.value
  }

  func account(_ id: UUID?) -> CloudAccount? { accounts.first { $0.id == id } }
  func drive(_ id: UUID) -> (any CloudDrive)? { drives[id] }

  /// Checks a connection by really saving something there, then keeps it.
  /// - Returns: Whether its keys can also delete files.
  func connect(_ account: CloudAccount) async throws -> Bool {
    var account = account
    let drive = try account.makeDrive()
    let canDelete: Bool
    do { canDelete = try await drive.validate() } catch {
      await drive.close()
      throw error
    }
    try Task.checkCancellation()
    if let key = await drive.sftpHostKey { account.hostKey = key }
    var all = accounts
    if let index = all.firstIndex(where: { $0.id == account.id }) { all[index] = account } else { all.append(account) }
    // Nothing is worth keeping of connections that can't be opened anymore.
    if vaultProblem != nil { vault.setAside() }
    try await save(all)
    vaultProblem = nil
    drives.set(account.id, drive)
    return canDelete
  }

  func remove(_ id: UUID) async throws {
    try await save(accounts.filter { $0.id != id })
    if let drive = drives.remove(id) { await drive.close() }
  }

  private func save(_ all: [CloudAccount]) async throws {
    try await Task.detached { [vault] in if all.isEmpty { try vault.delete() } else { try vault.save(all) } }.value
    accounts = all
  }

  /// "Backblaze B2 › Films", for showing where something goes.
  func title(of location: CloudLocation) -> String {
    let name = account(location.account)?.name ?? String(localized: "Removed Connection")
    return location.path.isEmpty ? name : "\(name) › \(location.path.replacingOccurrences(of: "/", with: " › "))"
  }

  #if DEBUG
  func addSample(_ account: CloudAccount, _ drive: any CloudDrive) {
    accounts.append(account)
    drives.set(account.id, drive)
  }
  #endif

  /// Lets the torrent engine reach the connections.
  nonisolated var torrentDestinations: @Sendable (String) -> TorrentDestinationResult {
    { [drives] text in
      guard let location = CloudLocation(text: text), let drive = drives[location.account] else {
        return .unavailable(message: String(localized: "The cloud connection for this transfer was removed. Add it again, or remove the transfer and choose another place for it."))
      }
      return .ready(CloudTorrentDestination(drive: drive, folder: location.path)) { ($0 as? CloudError)?.isTemporary == true }
    }
  }
}

/// Open connections, for use from anywhere.
final class CloudDrives: Sendable {
  private let all = Locked<[UUID: any CloudDrive]>([:])

  subscript(id: UUID) -> (any CloudDrive)? { all.withLock { $0[id] } }
  func set(_ id: UUID, _ drive: any CloudDrive) { all.withLock { $0[id] = drive } }
  func remove(_ id: UUID) -> (any CloudDrive)? { all.withLock { $0.removeValue(forKey: id) } }
  func replace(with accounts: [CloudAccount]) {
    let drives = accounts.compactMap { account in (try? account.makeDrive()).map { (account.id, $0) } }
    all.withLock { $0 = Dictionary(uniqueKeysWithValues: drives) }
  }
}

/// Sends a torrent's files to a cloud folder.
struct CloudTorrentDestination: TorrentDestination {
  let drive: any CloudDrive
  let folder: String

  /// Kept between launches to continue a file. Some services put an address in it that lets anyone add to
  /// the upload, so it's encrypted.
  private struct Bookmark: Codable {
    var path: String
    var checkpoint: CloudCheckpoint
  }

  func open(_ path: [String], size: Int64, resuming data: Data?) async throws -> any TorrentFileSink {
    var target = path.reduce(folder, CloudPath.join)
    let bookmark = data.flatMap { try? SecretData.open($0) }.flatMap { try? JSONDecoder().decode(Bookmark.self, from: $0) }
    if let bookmark { target = bookmark.path } else {
      // A file that's already there is never replaced.
      let parent = CloudPath.parent(target)
      let taken: [String]
      do { taken = try await drive.list(parent).map(\.name) } catch CloudError.notFound { taken = [] }
      target = CloudPath.join(parent, CloudPath.available(CloudPath.name(target), among: taken))
    }
    let writer = try await drive.write(to: target, size: size, resuming: bookmark?.checkpoint) { _ in }
    return Sink(writer: writer, path: target)
  }

  private struct Sink: TorrentFileSink {
    let writer: any CloudWriter
    let path: String
    var start: Int64 { get async { await writer.start } }
    func write(_ data: Data) async throws { try await writer.write(data) }
    func finish() async throws { try await writer.finish() }
    func cancel() async { await writer.cancel() }
    func checkpoint() async -> Data? {
      guard let checkpoint = await writer.checkpoint(), let data = try? JSONEncoder().encode(Bookmark(path: path, checkpoint: checkpoint)) else { return nil }
      return try? SecretData.seal(data)
    }
  }
}
