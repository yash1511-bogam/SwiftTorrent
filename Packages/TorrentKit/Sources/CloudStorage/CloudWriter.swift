import CryptoKit
import Foundation

/// Sends a file to cloud storage while it's still being made, from its first byte to its last. Nothing
/// is written to this Mac: what hasn't been sent yet is only in memory, and there's little of it.
public protocol CloudWriter: Sendable {
  /// Where the first bytes belong. After an interruption, that's as far as the file safely got.
  var start: Int64 { get async }
  /// Adds the next bytes. Waits while too much is still on its way, which slows down whoever makes them.
  func write(_ data: Data) async throws
  /// Sends what's left. The file appears in the storage once this returns.
  func finish() async throws
  /// Gives up and removes what was sent.
  func cancel() async
  /// Where to continue after an interruption, if the service can.
  func checkpoint() async -> CloudCheckpoint?
}

/// How far an unfinished file got. It holds the service's names for the parts, never any of the file.
public struct CloudCheckpoint: Codable, Sendable, Equatable {
  /// The bytes that have safely arrived, counted from the start.
  public var offset: Int64
  var id: String = ""
  var tags: [String] = []
  var partSize: Int64 = 0
}

/// How a service takes a file in parts.
struct PartService: Sendable {
  struct Part: Sendable {
    var index: Int
    var offset: Int64
    var data: Data
  }

  var partSize: Int64
  /// How many parts to send at once. Some services only take them in order.
  var atOnce = 3
  /// Whether finishing needs the whole file's checksum, which rules out continuing later.
  var needsDigest = false
  /// Sends a file that fits in one part.
  var whole: @Sendable (Data, _ sent: @escaping @Sendable (Int64) -> Void) async throws -> Void
  var begin: @Sendable () async throws -> String
  var part: @Sendable (_ id: String, Part, _ sent: @escaping @Sendable (Int64) -> Void) async throws -> String
  var complete: @Sendable (_ id: String, _ tags: [String], _ sha1: Data?) async throws -> Void
  var abort: @Sendable (_ id: String) async -> Void
}

/// Cuts a file into parts and sends several at a time.
actor PartWriter: CloudWriter {
  private let service: PartService
  private let progress: @Sendable (Int64) -> Void
  private var id: String?
  private var buffer = Data()
  /// What the service answered for each part that arrived, without gaps.
  private var tags: [String]
  private var running: [Task<String, any Error>] = []
  private var started: Int
  private var digest = Insecure.SHA1()
  private var isOver = false
  private let sent: PartProgress

  let start: Int64

  init(_ service: PartService, resuming checkpoint: CloudCheckpoint? = nil, progress: @escaping @Sendable (Int64) -> Void) {
    var service = service
    if let checkpoint { service.partSize = checkpoint.partSize }
    self.service = service
    self.progress = progress
    id = checkpoint?.id
    tags = checkpoint?.tags ?? []
    started = tags.count
    start = checkpoint?.offset ?? 0
    sent = PartProgress(before: checkpoint?.offset ?? 0)
  }

  func write(_ data: Data) async throws {
    guard !isOver else { throw CancellationError() }
    if service.needsDigest { digest.update(data: data) }
    buffer.append(data)
    // The last part is only known at the end, so one full part always waits.
    while buffer.count > service.partSize {
      let part = Data(buffer.prefix(Int(service.partSize)))
      buffer = Data(buffer.dropFirst(Int(service.partSize)))
      try await start(part)
    }
  }

  func finish() async throws {
    guard !isOver else { throw CancellationError() }
    if id == nil, started == 0 {
      try await service.whole(buffer, progress)
      progress(Int64(buffer.count))
    } else {
      if !buffer.isEmpty { try await start(buffer) }
      buffer = Data()
      while !running.isEmpty { try await collect() }
      guard let id else { return }
      try await service.complete(id, tags, service.needsDigest ? Data(digest.finalize()) : nil)
    }
    isOver = true
  }

  func cancel() async {
    isOver = true
    buffer = Data()
    for task in running { task.cancel() }
    for task in running { _ = try? await task.value }
    running = []
    if let id { await service.abort(id) }
  }

  func checkpoint() async -> CloudCheckpoint? {
    guard let id, !tags.isEmpty, !service.needsDigest else { return nil }
    return CloudCheckpoint(offset: Int64(tags.count) * service.partSize, id: id, tags: tags, partSize: service.partSize)
  }

  private func start(_ data: Data) async throws {
    while running.count >= service.atOnce { try await collect() }
    let id: String
    if let known = self.id { id = known } else {
      id = try await service.begin()
      self.id = id
    }
    let part = PartService.Part(index: started, offset: Int64(started) * service.partSize, data: data)
    started += 1
    running.append(
      Task { [service, progress, sent] in
        let tag = try await service.part(id, part) { progress(sent.update(part.index, $0)) }
        progress(sent.update(part.index, Int64(part.data.count)))
        return tag
      })
  }

  /// Waits for the oldest part. The others stay on their way.
  private func collect() async throws {
    guard let first = running.first else { return }
    let tag = try await withTaskCancellationHandler { try await first.value } onCancel: { first.cancel() }
    if running.first == first {
      running.removeFirst()
      tags.append(tag)
    }
  }
}

extension CloudDrive {
  /// Uploads a file from this Mac.
  public func upload(_ file: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws {
    guard let handle = try? FileHandle(forReadingFrom: file), let size = try? handle.seekToEnd() else {
      throw CloudError.fileMissing(file.lastPathComponent)
    }
    defer { try? handle.close() }
    try handle.seek(toOffset: 0)
    let writer = try await write(to: path, size: Int64(size), resuming: nil, progress: progress)
    do {
      while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty { try await writer.write(chunk) }
      try await writer.finish()
    } catch {
      await Task.detached { await writer.cancel() }.value
      throw error
    }
  }
}
