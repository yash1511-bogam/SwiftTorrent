import Foundation

/// Creates `.torrent` files from local content: BitTorrent v1, v2 or hybrid (BEP 52).
public struct TorrentCreator: Sendable {
  public enum Format: String, Sendable, CaseIterable, Codable {
    case v1, hybrid, v2
  }

  public struct Options: Sendable {
    public var format: Format = .hybrid
    public var pieceLength: Int?
    public var trackerTiers: [[String]] = []
    public var comment: String?
    public var isPrivate = false
    public var source: String?
    public var createdBy = "SwiftTorrent"
    public var creationDate: Date? = Date()
    public init() {}
  }

  public enum CreateError: Error, LocalizedError, Sendable {
    case noFiles
    case unreadable(String)
    public var errorDescription: String? {
      switch self {
      case .noFiles: String(localized: "There are no files to include in the torrent.")
      case .unreadable(let path): String(localized: "“\(path)” couldn’t be read.")
      }
    }
  }

  private struct InputFile {
    var url: URL
    var components: [String]
    var length: Int64
  }

  public init() {}

  /// A power-of-two piece size aiming for roughly 1,500–3,000 pieces.
  public static func recommendedPieceLength(totalSize: Int64) -> Int {
    var length = 16 * 1024
    while length < 16 * 1024 * 1024, totalSize / Int64(length) > 2_500 { length *= 2 }
    return length
  }

  /// Builds the torrent. `progress` receives values from 0 to 1 as content is hashed.
  public func create(
    from url: URL,
    options: Options,
    progress: @Sendable (Double) -> Void = { _ in }
  ) throws -> Data {
    let inputs = try collectFiles(at: url)
    guard !inputs.isEmpty else { throw CreateError.noFiles }
    let total = inputs.reduce(Int64(0)) { $0 + $1.length }
    let pieceLength = options.pieceLength ?? Self.recommendedPieceLength(totalSize: total)
    let isSingle = inputs.count == 1 && inputs[0].components.count == 1
    let name = url.lastPathComponent
    let usesV1 = options.format != .v2
    let usesV2 = options.format != .v1
    let blocksPerPiece = pieceLength / Merkle.blockSize

    var v1Pieces = Data()
    var v1Buffer = Data()
    var v1Files: [BencodeValue] = []
    var fileTree: [Data: BencodeValue] = [:]
    var pieceLayers: [Data: Data] = [:]
    var processed: Int64 = 0

    func flushV1(final: Bool) {
      while v1Buffer.count >= pieceLength || (final && !v1Buffer.isEmpty) {
        let take = min(pieceLength, v1Buffer.count)
        v1Pieces.append(Hashing.sha1(v1Buffer.prefix(take)))
        v1Buffer.removeFirst(take)
      }
    }

    for (index, input) in inputs.enumerated() {
      guard let handle = try? FileHandle(forReadingFrom: input.url) else {
        throw CreateError.unreadable(input.url.path)
      }
      defer { try? handle.close() }
      var leaves: [Data] = []
      var pieceRoots: [Data] = []
      var fileRead: Int64 = 0
      while fileRead < input.length {
        let chunkSize = Int(min(Int64(pieceLength), input.length - fileRead))
        guard let chunk = try handle.read(upToCount: chunkSize), chunk.count == chunkSize else {
          throw CreateError.unreadable(input.url.path)
        }
        fileRead += Int64(chunk.count)
        processed += Int64(chunk.count)
        if usesV1 {
          v1Buffer.append(chunk)
          flushV1(final: false)
        }
        if usesV2 {
          let chunkLeaves = Merkle.leafHashes(of: chunk)
          leaves.append(contentsOf: chunkLeaves)
          pieceRoots.append(Merkle.root(of: chunkLeaves, width: blocksPerPiece))
        }
        progress(total == 0 ? 1 : Double(processed) / Double(total))
      }

      if usesV2 {
        var entry: [Data: BencodeValue] = [Data("length".utf8): .integer(input.length)]
        if input.length > 0 {
          let root: Data
          if input.length <= Int64(pieceLength) {
            root = Merkle.root(of: leaves, width: Merkle.nextPowerOfTwo(leaves.count))
          } else {
            root = Merkle.root(
              of: pieceRoots, width: Merkle.nextPowerOfTwo(pieceRoots.count),
              padding: Merkle.zeroSubtreeHash(leafCount: blocksPerPiece))
            pieceLayers[root] = pieceRoots.reduce(into: Data()) { $0.append($1) }
          }
          entry[Data("pieces root".utf8)] = .bytes(root)
        }
        let treePath = isSingle ? [name] : input.components
        insert(into: &fileTree, path: treePath, leaf: .dictionary([Data(): .dictionary(entry)]))
      }

      if usesV1 {
        v1Files.append([
          "length": .integer(input.length),
          "path": .list(input.components.map(BencodeValue.string)),
        ])
        // Hybrid torrents align every file to a piece boundary with BEP 47 padding files.
        if options.format == .hybrid, index < inputs.count - 1 {
          let remainder = Int(input.length % Int64(pieceLength))
          if remainder != 0 {
            let pad = pieceLength - remainder
            v1Buffer.append(Data(count: pad))
            flushV1(final: false)
            v1Files.append([
              "attr": "p",
              "length": .integer(Int64(pad)),
              "path": .list([".pad", .string(String(pad))]),
            ])
          }
        }
      }
    }
    if usesV1 { flushV1(final: true) }

    var info: [Data: BencodeValue] = [
      Data("name".utf8): .string(name),
      Data("piece length".utf8): .int(pieceLength),
    ]
    if usesV1 {
      info[Data("pieces".utf8)] = .bytes(v1Pieces)
      if isSingle {
        info[Data("length".utf8)] = .integer(inputs[0].length)
      } else {
        info[Data("files".utf8)] = .list(v1Files)
      }
    }
    if usesV2 {
      info[Data("meta version".utf8)] = 2
      info[Data("file tree".utf8)] = .dictionary(fileTree)
    }
    if options.isPrivate { info[Data("private".utf8)] = 1 }
    if let source = options.source { info[Data("source".utf8)] = .string(source) }

    var root: [Data: BencodeValue] = [Data("info".utf8): .dictionary(info)]
    let tiers = options.trackerTiers.map { $0.filter(TrackerURL.isSupported) }.filter { !$0.isEmpty }
    if let first = tiers.first?.first { root[Data("announce".utf8)] = .string(first) }
    if tiers.count > 1 || (tiers.first?.count ?? 0) > 1 {
      root[Data("announce-list".utf8)] = .list(tiers.map { .list($0.map(BencodeValue.string)) })
    }
    if let comment = options.comment, !comment.isEmpty { root[Data("comment".utf8)] = .string(comment) }
    root[Data("created by".utf8)] = .string(options.createdBy)
    if let date = options.creationDate {
      root[Data("creation date".utf8)] = .integer(Int64(date.timeIntervalSince1970))
    }
    if usesV2, !pieceLayers.isEmpty {
      root[Data("piece layers".utf8)] = .dictionary(pieceLayers.mapValues { .bytes($0) })
    }
    progress(1)
    return Bencode.encode(.dictionary(root))
  }

  private func insert(into tree: inout [Data: BencodeValue], path: [String], leaf: BencodeValue) {
    guard let first = path.first else { return }
    let key = Data(first.utf8)
    if path.count == 1 {
      tree[key] = leaf
      return
    }
    var child = tree[key]?.dictionary ?? [:]
    insert(into: &child, path: Array(path.dropFirst()), leaf: leaf)
    tree[key] = .dictionary(child)
  }

  private func collectFiles(at url: URL) throws -> [InputFile] {
    let fm = FileManager.default
    var isDirectory: ObjCBool = false
    guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
      throw CreateError.unreadable(url.path)
    }
    if !isDirectory.boolValue {
      let size = (try fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
      return [InputFile(url: url, components: [url.lastPathComponent], length: size)]
    }
    guard
      let enumerator = fm.enumerator(
        at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
        options: [.skipsHiddenFiles, .skipsPackageDescendants])
    else { throw CreateError.unreadable(url.path) }
    var files: [InputFile] = []
    let basePath = url.standardizedFileURL.path
    for case let fileURL as URL in enumerator {
      let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
      guard values.isRegularFile == true else { continue }
      let relative = String(fileURL.standardizedFileURL.path.dropFirst(basePath.count + 1))
      files.append(
        InputFile(
          url: fileURL, components: relative.split(separator: "/").map(String.init),
          length: Int64(values.fileSize ?? 0)))
    }
    // v2 file trees are ordered by raw path bytes; use the same order for v1 so hybrids match.
    files.sort { a, b in
      let ka = a.components.joined(separator: "\u{0}")
      let kb = b.components.joined(separator: "\u{0}")
      return Array(ka.utf8).lexicographicallyPrecedes(Array(kb.utf8))
    }
    return files
  }
}
