import Foundation

/// Somewhere other than this Mac that a torrent's files go to, such as cloud storage.
public protocol TorrentDestination: Sendable {
  /// Starts a file, or continues it from a checkpoint.
  /// - Parameter path: The folders it's in, starting with the torrent's own, and its name.
  func open(_ path: [String], size: Int64, resuming checkpoint: Data?) async throws -> any TorrentFileSink
}

/// Takes one file from its first byte to its last.
public protocol TorrentFileSink: Sendable {
  /// Where the first bytes belong when a file is continued.
  var start: Int64 { get async }
  func write(_ data: Data) async throws
  func finish() async throws
  /// Gives up and removes what was sent.
  func cancel() async
  /// What's needed to continue later, if that's possible.
  func checkpoint() async -> Data?
}

/// What a torrent's content is kept in.
protocol TorrentStorage: Actor {
  var contentURL: URL { get }
  var renames: [Int: [String]] { get }
  func fileURL(_ index: Int) -> URL
  func write(piece: Int, offset: Int, data: Data) throws
  func read(piece: Int, offset: Int, length: Int?) throws -> Data?
  func verify(piece: Int, info: TorrentInfo) -> Bool
  func recheck(info: TorrentInfo, progress: @Sendable (Double) -> Void) async -> Bitfield
  func recoverMissing(info: TorrentInfo, have: Bitfield, progress: @Sendable (Double) -> Void) async -> [Int]
  func materializeEmptyFiles(wanted: Set<Int>)
  func move(to newDirectory: URL) throws
  func renameFile(_ index: Int, to newName: String) throws
  func renameTorrent(to newName: String) throws
  func deleteData() async
  func flush()
  func closeAll() async
}

extension DiskStorage: TorrentStorage {}

/// Which files have arrived at a destination, and how far the one after them got.
struct StreamProgress: Codable, Sendable, Equatable {
  var finished: Set<Int> = []
  var current: Int?
  var checkpoint: Data?
}

/// Sends a torrent's files somewhere else while it downloads, without writing any of it to this Mac.
///
/// Uploads go from the first byte to the last, so pieces are asked for in that order. The few that are
/// on their way or waiting are kept in memory, and no more are asked for until there's room. When the
/// upload is slower than the download, the download waits for it.
actor StreamingStorage: TorrentStorage {
  enum Event: Sendable {
    /// It started, and knows which pieces it doesn't need.
    case began
    /// Something was sent, so there's room for more pieces.
    case advanced
    case finished
    /// It stopped. `isTemporary` problems are worth trying again after a while.
    case failed(message: String, isTemporary: Bool)
  }

  let layout: StorageLayout
  private let destination: any TorrentDestination
  private var name: String
  private let isMultiFile: Bool
  private var paths: [[String]]
  private let isTemporary: @Sendable (any Error) -> Bool
  private let report: @Sendable (Event) -> Void
  /// How much may be waiting in memory.
  private let capacity: Int

  private var wanted: Set<Int> = []
  private(set) var progress: StreamProgress
  private var file: Int?
  private var position: Int64 = 0
  private var sink: (any TorrentFileSink)?
  /// Blocks of pieces that aren't complete, and complete ones that weren't sent yet.
  private var pieces: [Int: Data] = [:]
  private var verified: Set<Int> = []
  private var sending: Task<Void, Never>?
  /// Changes whenever sending starts afresh, so an older attempt notices that it's over.
  private var generation = 0

  init(
    info: TorrentInfo, destination: any TorrentDestination, progress: StreamProgress, renames: [Int: [String]] = [:], capacity: Int = 48 * 1_048_576,
    isTemporary: @escaping @Sendable (any Error) -> Bool, report: @escaping @Sendable (Event) -> Void
  ) {
    layout = StorageLayout(info: info)
    self.destination = destination
    self.progress = progress
    self.isTemporary = isTemporary
    self.report = report
    self.capacity = capacity
    name = info.name
    isMultiFile = info.isMultiFile
    paths = info.files.map(\.path)
    for (index, path) in renames where paths.indices.contains(index) {
      let safe = PathSanitizer.path(path)
      if !safe.isEmpty { paths[index] = safe }
    }
  }

  // MARK: Sending

  /// Opens the next file and works out what's needed. Whatever was in memory is dropped.
  func begin(wanted: Set<Int>) async {
    generation += 1
    let current = generation
    sending?.cancel()
    pieces = [:]
    verified = []
    sink = nil
    self.wanted = wanted
    do {
      try await openNext(current)
      if generation == current { report(file == nil ? .finished : .began) }
    } catch {
      await stopped(by: error, current)
    }
  }

  /// Other files were chosen. The one being sent is finished first.
  func change(wanted: Set<Int>) async {
    self.wanted = wanted
    if file == nil { await begin(wanted: wanted) } else { report(.advanced) }
  }

  private func announce() { report(file == nil ? .finished : .advanced) }

  private func openNext(_ current: Int) async throws {
    file = nil
    while let next = (progress.current.flatMap { wanted.contains($0) ? $0 : nil }) ?? nextFile {
      let checkpoint = progress.current == next ? progress.checkpoint : nil
      let path = isMultiFile ? [name] + paths[next] : paths[next]
      let size = layout.files[next].length
      let sink = try await destination.open(path, size: size, resuming: checkpoint)
      guard generation == current else { return }
      if size == 0 {
        try await sink.finish()
        progress.finished.insert(next)
        continue
      }
      let start = await sink.start
      guard generation == current else { return }
      if progress.current != next { progress = StreamProgress(finished: progress.finished, current: next) }
      self.sink = sink
      file = next
      position = min(start, size)
      return
    }
    progress.current = nil
    progress.checkpoint = nil
  }

  private var nextFile: Int? { wanted.subtracting(progress.finished).min() }

  /// The pieces to ask for now, the next ones first. Those that are here already aren't among them.
  func window() -> [Int] {
    guard let file else { return [] }
    let limit = max(capacity / layout.pieceLength, 4)
    var result: [Int] = []
    var seen = Set<Int>()
    func add(_ range: ClosedRange<Int>) -> Bool {
      for piece in range where seen.insert(piece).inserted {
        if !verified.contains(piece) { result.append(piece) }
        if seen.count == limit { return false }
      }
      return true
    }
    guard let range = layout.pieceRange(ofFile: file), add(layout.piece(forFile: file, offset: min(position, layout.files[file].length - 1))...range.upperBound)
    else { return result }
    for next in wanted.subtracting(progress.finished).subtracting([file]).sorted() {
      if let range = layout.pieceRange(ofFile: next), !add(range) { break }
    }
    return result
  }

  /// Pieces that don't have to be downloaded: they arrived, or are here waiting to be sent.
  func have() -> Bitfield {
    var have = sent()
    for piece in verified { have[piece] = true }
    return have
  }

  /// Pieces whose wanted parts have all arrived at the destination.
  func sent() -> Bitfield {
    var result = Bitfield(count: layout.pieceCount)
    for index in layout.files.indices where !layout.files[index].isPadding && layout.files[index].length > 0 {
      guard let range = layout.pieceRange(ofFile: index), progress.finished.contains(index) || index == file else { continue }
      if progress.finished.contains(index) {
        for piece in range { result[piece] = true }
      } else {
        let next = layout.piece(forFile: index, offset: min(position, layout.files[index].length - 1))
        for piece in range where piece < next { result[piece] = true }
      }
    }
    // A piece shared with a file that's still to come is needed again for that one.
    for index in wanted.subtracting(progress.finished) {
      guard let range = layout.pieceRange(ofFile: index) else { continue }
      if index != file { for piece in range { result[piece] = false } } else {
        let next = layout.piece(forFile: index, offset: min(position, layout.files[index].length - 1))
        for piece in range where piece >= next { result[piece] = false }
      }
    }
    return result
  }

  /// A piece passed its check, so it can be sent as soon as it's its turn.
  func accept(piece: Int) {
    guard pieces[piece] != nil else { return }
    verified.insert(piece)
    sendWhatIsReady()
  }

  private func sendWhatIsReady() {
    guard sending == nil, sink != nil else { return }
    let current = generation
    sending = Task(priority: .utility) {
      do { try await send(current) } catch { await stopped(by: error, current) }
      if generation == current { sending = nil }
    }
  }

  private func send(_ current: Int) async throws {
    while generation == current, let file, let sink {
      let length = layout.files[file].length
      let piece = layout.piece(forFile: file, offset: min(position, length - 1))
      guard verified.contains(piece), let data = pieces[piece] else { return }
      // The part of the piece that belongs to this file and wasn't sent before.
      let start = Int(layout.files[file].offset + position - Int64(piece) * Int64(layout.pieceLength))
      let count = Int(min(Int64(data.count - start), length - position))
      if count > 0 { try await sink.write(Data(data.dropFirst(start).prefix(count))) }
      guard generation == current else { return }
      position += Int64(count)
      if position == length {
        try await sink.finish()
        guard generation == current else { return }
        progress = StreamProgress(finished: progress.finished.union([file]))
        self.sink = nil
        try await openNext(current)
        guard generation == current else { return }
      }
      let next = self.file.map { layout.piece(forFile: $0, offset: min(position, layout.files[$0].length - 1)) }
      if next != piece {
        pieces[piece] = nil
        verified.remove(piece)
      }
      announce()
      if self.file == nil { return }
    }
  }

  private func stopped(by error: any Error, _ current: Int) async {
    guard generation == current else { return }
    await remember()
    guard generation == current else { return }
    generation += 1
    sink = nil
    pieces = [:]
    verified = []
    report(.failed(message: error.localizedDescription, isTemporary: isTemporary(error)))
  }

  /// Notes how far the current file safely got.
  @discardableResult
  func remember() async -> StreamProgress {
    if let sink, let file, let checkpoint = await sink.checkpoint(), progress.current == file { progress.checkpoint = checkpoint }
    return progress
  }

  // MARK: Pieces in memory

  func write(piece: Int, offset: Int, data: Data) {
    guard !verified.contains(piece) else { return }
    var content = pieces[piece] ?? Data(count: layout.pieceSize(piece))
    pieces[piece] = nil  // Leaves one copy to change.
    guard offset >= 0, offset + data.count <= content.count else { return }
    content.replaceSubrange(offset..<offset + data.count, with: data)
    pieces[piece] = content
  }

  func read(piece: Int, offset: Int, length: Int?) -> Data? {
    guard verified.contains(piece), let data = pieces[piece] else { return nil }
    return Data(data.dropFirst(offset).prefix(length ?? data.count - offset))
  }

  func verify(piece: Int, info: TorrentInfo) -> Bool {
    guard let data = pieces[piece] else { return false }
    let passed = info.verify(piece: piece, data: data) ?? false
    if !passed { pieces[piece] = nil }
    return passed
  }

  // MARK: Stopping

  /// Stops sending and forgets what's in memory. What arrived stays, and is continued next time.
  func closeAll() async {
    await remember()
    generation += 1
    sending?.cancel()
    sending = nil
    sink = nil
    pieces = [:]
    verified = []
  }

  /// Removes the unfinished file. Finished ones stay where the person wanted them.
  func deleteData() async {
    generation += 1
    sending?.cancel()
    sending = nil
    if let sink { await sink.cancel() }
    sink = nil
    pieces = [:]
    verified = []
  }

  // MARK: Things that only make sense on a disk

  var contentURL: URL { URL(filePath: "/") }
  func fileURL(_ index: Int) -> URL { URL(filePath: "/") }
  var renames: [Int: [String]] {
    Dictionary(uniqueKeysWithValues: layout.files.indices.filter { paths[$0] != layout.files[$0].path }.map { ($0, paths[$0]) })
  }
  func recheck(info: TorrentInfo, progress: @Sendable (Double) -> Void) async -> Bitfield { have() }
  func recoverMissing(info: TorrentInfo, have: Bitfield, progress: @Sendable (Double) -> Void) async -> [Int] { [] }
  func materializeEmptyFiles(wanted: Set<Int>) {}
  func move(to newDirectory: URL) {}
  func flush() {}

  /// Files that were already sent or started keep their names.
  func renameFile(_ index: Int, to newName: String) throws {
    guard let safe = PathSanitizer.component(newName) else { throw StorageError.outsideRoot(newName) }
    guard !progress.finished.contains(index), file != index else { return }
    paths[index][paths[index].count - 1] = safe
  }

  func renameTorrent(to newName: String) throws {
    guard let safe = PathSanitizer.component(newName) else { throw StorageError.outsideRoot(newName) }
    guard progress == StreamProgress(), file == nil else { return }
    if isMultiFile { name = safe } else { paths[0] = [safe] }
  }
}
