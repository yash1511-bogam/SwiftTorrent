import Darwin
import Foundation

public enum StorageError: Error, LocalizedError, Sendable {
  case io(String, path: String)
  case outsideRoot(String)
  case missingData

  public var errorDescription: String? {
    switch self {
    case .io(let why, let path): String(localized: "Couldn’t access “\((path as NSString).lastPathComponent)”: \(why)")
    case .outsideRoot(let path): String(localized: "Refused to use a path outside the download folder: \(path)")
    case .missingData: String(localized: "Downloaded data is missing.")
    }
  }
}

/// Reads and writes a torrent's content on disk.
///
/// Pieces map onto file slices through `StorageLayout`. Padding is never written and reads
/// as zeros. File descriptors are cached in a small LRU so large multi-file torrents don't
/// exhaust the process's descriptor table.
actor DiskStorage {
  let layout: StorageLayout
  private(set) var saveDirectory: URL
  private(set) var torrentName: String
  private let isMultiFile: Bool
  private var relativePaths: [[String]]
  private var descriptors: [Int: (fd: Int32, writable: Bool)] = [:]
  private var recentlyUsed: [Int] = []
  private static let maxOpenFiles = 48

  init(info: TorrentInfo, saveDirectory: URL, renames: [Int: [String]] = [:]) {
    layout = StorageLayout(info: info)
    self.saveDirectory = saveDirectory
    torrentName = info.name
    isMultiFile = info.isMultiFile
    relativePaths = info.files.map(\.path)
    for (index, path) in renames where relativePaths.indices.contains(index) {
      let safe = PathSanitizer.path(path)
      if !safe.isEmpty { relativePaths[index] = safe }
    }
  }

  /// The folder (multi-file) or file (single-file) holding the torrent's content.
  var contentURL: URL {
    isMultiFile ? saveDirectory.appending(path: torrentName, directoryHint: .isDirectory) : fileURL(0)
  }

  func fileURL(_ index: Int) -> URL {
    let base = isMultiFile ? saveDirectory.appending(path: torrentName, directoryHint: .isDirectory) : saveDirectory
    return relativePaths[index].reduce(base) { $0.appending(path: $1) }
  }

  var renames: [Int: [String]] {
    var result: [Int: [String]] = [:]
    for (index, file) in layout.files.enumerated() where relativePaths[index] != file.path {
      result[index] = relativePaths[index]
    }
    return result
  }

  // MARK: Reading and writing

  func write(piece: Int, offset: Int, data: Data) throws {
    var cursor = data.startIndex
    for slice in layout.slices(piece: piece, offset: offset, length: data.count) {
      defer { cursor += slice.length }
      if slice.isPadding { continue }
      let fd = try descriptor(for: slice.fileIndex, writable: true)
      let written = data[cursor..<(cursor + slice.length)].withUnsafeBytes { raw in
        pwrite(fd, raw.baseAddress, slice.length, off_t(slice.fileOffset))
      }
      guard written == slice.length else {
        throw StorageError.io(String(cString: strerror(errno)), path: fileURL(slice.fileIndex).path)
      }
    }
  }

  /// Reads bytes of a piece. Returns nil when the data doesn't exist on disk yet.
  func read(piece: Int, offset: Int, length: Int?) throws -> Data? {
    let total = length ?? (layout.pieceSize(piece) - offset)
    var output = Data(count: total)
    var cursor = 0
    for slice in layout.slices(piece: piece, offset: offset, length: total) {
      defer { cursor += slice.length }
      if slice.isPadding { continue }  // already zeros
      guard let fd = try? descriptor(for: slice.fileIndex, writable: false) else { return nil }
      let count = output.withUnsafeMutableBytes { raw in
        pread(fd, raw.baseAddress! + cursor, slice.length, off_t(slice.fileOffset))
      }
      guard count == slice.length else { return nil }
    }
    return output
  }

  /// Reads and verifies a piece against the torrent's hashes.
  func verify(piece: Int, info: TorrentInfo) -> Bool {
    guard let data = try? read(piece: piece, offset: 0, length: nil) else { return false }
    return info.verify(piece: piece, data: data) ?? false
  }

  /// Checks every piece on disk. `progress` receives the fraction checked.
  func recheck(info: TorrentInfo, progress: @Sendable (Double) -> Void) async -> Bitfield {
    var have = Bitfield(count: layout.pieceCount)
    // Skip pieces whose files don't exist at all; reading them would only fail.
    let missing = Set(layout.files.indices.filter { !layout.files[$0].isPadding && layout.files[$0].length > 0
      && !FileManager.default.fileExists(atPath: fileURL($0).path) })
    for piece in 0..<layout.pieceCount {
      if Task.isCancelled { break }
      let slices = layout.slices(piece: piece)
      if slices.contains(where: { missing.contains($0.fileIndex) }) { continue }
      if verify(piece: piece, info: info) { have[piece] = true }
      if piece % 32 == 0 {
        progress(Double(piece) / Double(max(layout.pieceCount, 1)))
        await Task.yield()
      }
    }
    progress(1)
    return have
  }

  /// Flushes written data to the disk so saved progress never claims data that a power
  /// loss could erase.
  func flush() {
    for (_, entry) in descriptors where entry.writable { fsync(entry.fd) }
  }

  /// Finds pieces that are on disk and valid but missing from `have` (written after the last
  /// progress save before an interruption). Only pieces whose files are long enough are read.
  func recoverMissing(info: TorrentInfo, have: Bitfield, progress: @Sendable (Double) -> Void) async -> [Int] {
    let sizes: [Int64] = layout.files.indices.map { index in
      guard !layout.files[index].isPadding else { return Int64.max }
      return ((try? FileManager.default.attributesOfItem(atPath: fileURL(index).path))?[.size] as? NSNumber)?.int64Value ?? -1
    }
    var recovered: [Int] = []
    let missing = (0..<layout.pieceCount).filter { !have[$0] }
    for (n, piece) in missing.enumerated() {
      if Task.isCancelled { break }
      let present = layout.slices(piece: piece).allSatisfy { slice in
        slice.isPadding || sizes[slice.fileIndex] >= slice.fileOffset + Int64(slice.length)
      }
      if present, verify(piece: piece, info: info) { recovered.append(piece) }
      if n % 32 == 0 {
        progress(Double(n) / Double(max(missing.count, 1)))
        await Task.yield()
      }
    }
    progress(1)
    return recovered
  }

  // MARK: File management

  /// Creates empty files for zero-length entries so the folder structure is complete.
  func materializeEmptyFiles(wanted: Set<Int>) {
    for index in layout.files.indices where layout.files[index].length == 0 && !layout.files[index].isPadding {
      guard wanted.contains(index) else { continue }
      let url = fileURL(index)
      try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      if !FileManager.default.fileExists(atPath: url.path) {
        FileManager.default.createFile(atPath: url.path, contents: nil)
      }
    }
  }

  func move(to newDirectory: URL) throws {
    closeAll()
    let fm = FileManager.default
    try fm.createDirectory(at: newDirectory, withIntermediateDirectories: true)
    let source = contentURL
    if fm.fileExists(atPath: source.path) {
      let destination = newDirectory.appending(path: source.lastPathComponent)
      if fm.fileExists(atPath: destination.path) { throw StorageError.io(String(localized: "An item with that name already exists"), path: destination.path) }
      try fm.moveItem(at: source, to: destination)
    }
    saveDirectory = newDirectory
  }

  func renameFile(_ index: Int, to newName: String) throws {
    guard let safe = PathSanitizer.component(newName) else { throw StorageError.outsideRoot(newName) }
    closeDescriptor(index)
    let old = fileURL(index)
    var path = relativePaths[index]
    path[path.count - 1] = safe
    relativePaths[index] = path
    let new = fileURL(index)
    if FileManager.default.fileExists(atPath: old.path) {
      try FileManager.default.moveItem(at: old, to: new)
    }
  }

  func renameTorrent(to newName: String) throws {
    guard let safe = PathSanitizer.component(newName) else { throw StorageError.outsideRoot(newName) }
    closeAll()
    let old = contentURL
    if isMultiFile {
      torrentName = safe
    } else {
      relativePaths[0] = [safe]
    }
    if FileManager.default.fileExists(atPath: old.path) {
      try FileManager.default.moveItem(at: old, to: contentURL)
    }
  }

  /// Deletes the torrent's files (moving them to the Trash when possible).
  func deleteData() {
    closeAll()
    let fm = FileManager.default
    let target = contentURL
    guard fm.fileExists(atPath: target.path) else { return }
    if (try? fm.trashItem(at: target, resultingItemURL: nil)) == nil {
      try? fm.removeItem(at: target)
    }
  }

  func closeAll() {
    for (_, entry) in descriptors { Darwin.close(entry.fd) }
    descriptors.removeAll()
    recentlyUsed.removeAll()
  }

  private func closeDescriptor(_ index: Int) {
    if let entry = descriptors.removeValue(forKey: index) { Darwin.close(entry.fd) }
    recentlyUsed.removeAll { $0 == index }
  }

  private func descriptor(for index: Int, writable: Bool) throws -> Int32 {
    if let entry = descriptors[index], entry.writable || !writable {
      recentlyUsed.removeAll { $0 == index }
      recentlyUsed.append(index)
      return entry.fd
    }
    closeDescriptor(index)
    let url = fileURL(index)
    // Defence in depth: never touch anything outside the save directory.
    let rootPath = saveDirectory.standardizedFileURL.path
    guard url.standardizedFileURL.path.hasPrefix(rootPath) else { throw StorageError.outsideRoot(url.path) }
    let fd: Int32
    if writable {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
    } else {
      fd = open(url.path, O_RDONLY | O_CLOEXEC)
    }
    guard fd >= 0 else { throw StorageError.io(String(cString: strerror(errno)), path: url.path) }
    if writable, layout.files[index].isExecutable { fchmod(fd, 0o755) }
    descriptors[index] = (fd, writable)
    recentlyUsed.append(index)
    if recentlyUsed.count > Self.maxOpenFiles, let oldest = recentlyUsed.first {
      closeDescriptor(oldest)
    }
    return fd
  }
}
