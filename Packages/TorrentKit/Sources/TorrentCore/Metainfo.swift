import Foundation

public enum TorrentVersion: String, Sendable, Codable {
  case v1, v2, hybrid
}

public enum MetainfoError: Error, Equatable, Sendable, LocalizedError {
  case malformed(String)
  case missingField(String)
  case invalidField(String)
  case unsupported(String)
  case infoHashMismatch

  public var errorDescription: String? {
    switch self {
    case .malformed(let why): String(localized: "The torrent file is damaged (\(why)).")
    case .missingField(let f): String(localized: "The torrent file is missing “\(f)”.")
    case .invalidField(let f): String(localized: "The torrent file has an invalid “\(f)”.")
    case .unsupported(let why): String(localized: "This torrent isn’t supported: \(why).")
    case .infoHashMismatch: String(localized: "The torrent’s metadata doesn’t match its info hash.")
    }
  }
}

/// One file in a torrent, positioned in the torrent's contiguous "piece space".
/// Padding entries (BEP 47) are never written to disk; they read as zeros.
public struct TorrentFile: Sendable, Hashable, Codable, Identifiable {
  public var id: Int { index }
  public var index: Int
  /// Path components relative to the torrent's root folder (sanitized).
  public var path: [String]
  public var length: Int64
  /// Offset of the file's first byte within the torrent's piece space.
  public var offset: Int64
  public var isPadding: Bool
  public var isExecutable: Bool
  public var isHidden: Bool
  /// v2 Merkle root of the file, when available.
  public var piecesRoot: Data?

  public var name: String { path.last ?? "" }
  public var relativePath: String { path.joined(separator: "/") }
  public var endOffset: Int64 { offset + length }
}

/// The parsed `info` dictionary: everything that identifies a torrent's content.
public struct TorrentInfo: Sendable {
  public var name: String
  public var pieceLength: Int
  /// All entries in piece-space order, including padding.
  public var files: [TorrentFile]
  public var isMultiFile: Bool
  public var isPrivate: Bool
  public var source: String?
  public var version: TorrentVersion
  public var infoHashes: InfoHashes
  /// SHA-1 hashes for each piece (v1 and hybrid torrents).
  public var pieceHashesV1: [Data]
  /// Merkle checks for each piece (v2-only torrents), filled in once piece layers are known.
  public var pieceChecksV2: [V2PieceCheck?]
  /// The raw bencoded info dictionary, exactly as hashed.
  public var rawInfo: Data
  /// Total length of the piece space including padding.
  public var spanLength: Int64
  public var pieceCount: Int

  /// The size of the content people download, excluding padding.
  public var totalSize: Int64 { files.reduce(0) { $0 + ($1.isPadding ? 0 : $1.length) } }

  /// Files people care about, excluding padding.
  public var contentFiles: [TorrentFile] { files.filter { !$0.isPadding } }

  public func pieceSize(_ index: Int) -> Int {
    precondition(index >= 0 && index < pieceCount)
    if index == pieceCount - 1 {
      let remainder = Int(spanLength - Int64(index) * Int64(pieceLength))
      return remainder
    }
    return pieceLength
  }

  /// Whether every piece can be verified. v2-only torrents added from a magnet link need
  /// their piece layers before multi-piece files can be checked.
  public var canVerifyAllPieces: Bool {
    if version != .v2 { return true }
    return pieceChecksV2.allSatisfy { $0 != nil } || pieceCount == 0
  }

  /// Parses a raw `info` dictionary (for example, one received through metadata exchange).
  public static func parse(rawInfo: Data, pieceLayers: [Data: Data]? = nil) throws -> TorrentInfo {
    let value: BencodeValue
    do {
      value = try Bencode.decode(rawInfo)
    } catch {
      throw MetainfoError.malformed(String(describing: error))
    }
    return try TorrentInfo(value: value, raw: rawInfo, pieceLayers: pieceLayers)
  }

  init(value: BencodeValue, raw: Data, pieceLayers: [Data: Data]?) throws {
    guard case .dictionary = value else { throw MetainfoError.malformed(String(localized: "info is not a dictionary")) }
    rawInfo = raw

    guard let pieceLength = value["piece length"]?.int, pieceLength > 0, pieceLength <= 1 << 28 else {
      throw MetainfoError.invalidField("piece length")
    }
    self.pieceLength = pieceLength
    isPrivate = value["private"]?.integer == 1
    source = value["source"]?.string

    let rawName = value["name.utf-8"]?.string ?? value["name"]?.string ?? ""
    let hasV1 = value["pieces"]?.data != nil
    let hasV2 = value["meta version"]?.integer == 2 && value["file tree"]?.dictionary != nil
    guard hasV1 || hasV2 else {
      if let version = value["meta version"]?.integer, version > 2 {
        throw MetainfoError.unsupported(String(localized: "meta version \(version)"))
      }
      throw MetainfoError.missingField("pieces")
    }
    version = hasV1 && hasV2 ? .hybrid : (hasV2 ? .v2 : .v1)
    infoHashes = InfoHashes(v1: hasV1 ? Hashing.sha1(raw) : nil, v2: hasV2 ? Hashing.sha256(raw) : nil)
    name = PathSanitizer.component(rawName) ?? infoHashes.id.rawValue

    if hasV1 {
      let pieces = value["pieces"]!.data!
      guard pieces.count % 20 == 0 else { throw MetainfoError.invalidField("pieces") }
      pieceHashesV1 = stride(from: 0, to: pieces.count, by: 20).map {
        pieces.subdata(in: (pieces.startIndex + $0)..<(pieces.startIndex + $0 + 20))
      }
      (files, isMultiFile) = try Self.parseV1Files(value)
    } else {
      pieceHashesV1 = []
      guard pieceLength >= Merkle.blockSize, pieceLength & (pieceLength - 1) == 0 else {
        throw MetainfoError.invalidField("piece length")
      }
      (files, isMultiFile) = try Self.parseV2Files(value["file tree"]!, pieceLength: pieceLength)
    }

    if hasV2, hasV1 {
      // Attach v2 roots to the matching v1 entries of hybrid torrents.
      let v2 = try Self.parseV2Files(value["file tree"]!, pieceLength: pieceLength).0.filter { !$0.isPadding }
      var roots: [String: Data] = [:]
      for file in v2 { if let root = file.piecesRoot { roots[file.relativePath] = root } }
      for i in files.indices where !files[i].isPadding {
        files[i].piecesRoot = roots[files[i].relativePath]
      }
    }

    spanLength = files.last?.endOffset ?? 0
    guard spanLength >= 0, spanLength < 1 << 52 else { throw MetainfoError.invalidField("length") }
    pieceCount = Int((spanLength + Int64(pieceLength) - 1) / Int64(pieceLength))

    if hasV1 {
      guard pieceHashesV1.count == pieceCount else { throw MetainfoError.invalidField("pieces") }
    }
    pieceChecksV2 = Array(repeating: nil, count: version == .v2 ? pieceCount : 0)
    if version == .v2 {
      try attachPieceLayers(pieceLayers ?? [:])
    }
  }

  /// Installs v2 piece layers (from a .torrent file or received from peers) and derives the
  /// per-piece Merkle checks. Layers that fail validation are rejected.
  public mutating func attachPieceLayers(_ layers: [Data: Data]) throws {
    guard version == .v2 else { return }
    let blocksPerPiece = pieceLength / Merkle.blockSize
    for file in files where !file.isPadding && file.length > 0 {
      guard let root = file.piecesRoot else { throw MetainfoError.missingField("pieces root") }
      let firstPiece = Int(file.offset / Int64(pieceLength))
      if file.length <= Int64(pieceLength) {
        let blocks = Int((file.length + Int64(Merkle.blockSize) - 1) / Int64(Merkle.blockSize))
        pieceChecksV2[firstPiece] = V2PieceCheck(expected: root, leafCount: Merkle.nextPowerOfTwo(blocks))
        continue
      }
      guard let layer = layers[root] else { continue }
      let count = Int((file.length + Int64(pieceLength) - 1) / Int64(pieceLength))
      guard layer.count == count * 32 else { throw MetainfoError.invalidField("piece layers") }
      let hashes = stride(from: 0, to: layer.count, by: 32).map {
        layer.subdata(in: (layer.startIndex + $0)..<(layer.startIndex + $0 + 32))
      }
      guard Merkle.validate(pieceLayer: hashes, piecesRoot: root, pieceLength: pieceLength) else {
        throw MetainfoError.invalidField("piece layers")
      }
      for (i, hash) in hashes.enumerated() {
        pieceChecksV2[firstPiece + i] = V2PieceCheck(expected: hash, leafCount: blocksPerPiece)
      }
    }
  }

  /// Verifies a piece's bytes (padding included, as zeros) against the torrent's hashes.
  public func verify(piece index: Int, data: Data) -> Bool? {
    if !pieceHashesV1.isEmpty {
      return Hashing.sha1(data) == pieceHashesV1[index]
    }
    guard let check = pieceChecksV2[index] else { return nil }
    // v2 pieces belong to exactly one file; trailing alignment padding is not hashed.
    let pieceStart = Int64(index) * Int64(pieceLength)
    guard let file = files.first(where: { !$0.isPadding && $0.offset <= pieceStart && pieceStart < $0.endOffset }) else {
      return data.allSatisfy { $0 == 0 }
    }
    let usable = Int(min(Int64(data.count), file.endOffset - pieceStart))
    return check.verify(data.prefix(usable))
  }

  // MARK: Parsing helpers

  private static func parseV1Files(_ info: BencodeValue) throws -> ([TorrentFile], Bool) {
    let name = PathSanitizer.component(info["name.utf-8"]?.string ?? info["name"]?.string ?? "") ?? "Torrent"
    if let length = info["length"]?.integer {
      guard length >= 0 else { throw MetainfoError.invalidField("length") }
      let file = TorrentFile(
        index: 0, path: [name], length: length, offset: 0, isPadding: false,
        isExecutable: info["attr"]?.string?.contains("x") ?? false,
        isHidden: info["attr"]?.string?.contains("h") ?? false, piecesRoot: nil)
      return ([file], false)
    }
    guard let list = info["files"]?.list, !list.isEmpty else { throw MetainfoError.missingField("files") }
    var files: [TorrentFile] = []
    files.reserveCapacity(list.count)
    var offset: Int64 = 0
    for (i, entry) in list.enumerated() {
      guard let length = entry["length"]?.integer, length >= 0 else { throw MetainfoError.invalidField("files.length") }
      let attr = entry["attr"]?.string ?? ""
      let rawPath = (entry["path.utf-8"]?.list ?? entry["path"]?.list)?.compactMap(\.string) ?? []
      let isPadding = attr.contains("p") || rawPath.first == ".pad"
      var path = PathSanitizer.path(rawPath)
      if path.isEmpty {
        guard isPadding else { throw MetainfoError.invalidField("files.path") }
        path = [".pad", String(i)]
      }
      files.append(
        TorrentFile(
          index: i, path: path, length: length, offset: offset, isPadding: isPadding,
          isExecutable: attr.contains("x"), isHidden: attr.contains("h"), piecesRoot: nil))
      let (sum, overflow) = offset.addingReportingOverflow(length)
      guard !overflow else { throw MetainfoError.invalidField("files.length") }
      offset = sum
    }
    return (files, true)
  }

  /// Walks a v2 `file tree`. Files are aligned to piece boundaries, so implicit padding
  /// entries are inserted between them to keep a single contiguous piece space.
  private static func parseV2Files(_ tree: BencodeValue, pieceLength: Int) throws -> ([TorrentFile], Bool) {
    var entries: [(path: [String], length: Int64, root: Data?, attr: String)] = []
    func walk(_ node: BencodeValue, path: [String], depth: Int) throws {
      guard depth < 64, let dict = node.dictionary else { throw MetainfoError.invalidField("file tree") }
      for key in dict.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
        let child = dict[key]!
        if key.isEmpty {
          guard let length = child["length"]?.integer, length >= 0 else {
            throw MetainfoError.invalidField("file tree length")
          }
          let root = child["pieces root"]?.data
          if length > 0 { guard root?.count == 32 else { throw MetainfoError.missingField("pieces root") } }
          entries.append((path, length, root, child["attr"]?.string ?? ""))
        } else {
          let component = String(data: key, encoding: .utf8) ?? key.hexString
          try walk(child, path: path + [component], depth: depth + 1)
        }
      }
    }
    try walk(tree, path: [], depth: 0)
    guard !entries.isEmpty else { throw MetainfoError.missingField("file tree") }

    let isMultiFile = !(entries.count == 1 && entries[0].path.count == 1)
    var files: [TorrentFile] = []
    var offset: Int64 = 0
    var index = 0
    for (n, entry) in entries.enumerated() {
      let path = PathSanitizer.path(entry.path)
      guard !path.isEmpty else { throw MetainfoError.invalidField("file tree path") }
      files.append(
        TorrentFile(
          index: index, path: path, length: entry.length, offset: offset, isPadding: false,
          isExecutable: entry.attr.contains("x"), isHidden: entry.attr.contains("h"), piecesRoot: entry.root))
      index += 1
      offset += entry.length
      let remainder = offset % Int64(pieceLength)
      if remainder != 0, n < entries.count - 1 {
        let pad = Int64(pieceLength) - remainder
        files.append(
          TorrentFile(
            index: index, path: [".pad", String(pad)], length: pad, offset: offset, isPadding: true,
            isExecutable: false, isHidden: true, piecesRoot: nil))
        index += 1
        offset += pad
      }
    }
    return (files, isMultiFile)
  }
}

/// A complete `.torrent` file: the info dictionary plus trackers and descriptive fields.
public struct Metainfo: Sendable {
  public var info: TorrentInfo
  public var trackerTiers: [[String]]
  public var webSeeds: [String]
  public var comment: String?
  public var createdBy: String?
  public var creationDate: Date?
  public var dhtNodes: [(host: String, port: UInt16)]
  public var pieceLayers: [Data: Data]

  public init(data: Data) throws {
    let decoded: (value: BencodeValue, raw: Data?)
    do {
      decoded = try Bencode.decode(data, capturingRawValueOf: "info")
    } catch {
      throw MetainfoError.malformed(String(describing: error))
    }
    guard case .dictionary = decoded.value else { throw MetainfoError.malformed(String(localized: "not a dictionary")) }
    guard let infoValue = decoded.value["info"], let raw = decoded.raw else { throw MetainfoError.missingField("info") }
    pieceLayers = decoded.value["piece layers"]?.dictionary?.compactMapValues(\.data) ?? [:]
    info = try TorrentInfo(value: infoValue, raw: raw, pieceLayers: pieceLayers)

    var tiers: [[String]] = []
    if let list = decoded.value["announce-list"]?.list {
      for tier in list {
        let urls = (tier.list ?? []).compactMap(\.string).filter(TrackerURL.isSupported)
        if !urls.isEmpty { tiers.append(urls) }
      }
    }
    if tiers.isEmpty, let announce = decoded.value["announce"]?.string, TrackerURL.isSupported(announce) {
      tiers = [[announce]]
    }
    trackerTiers = tiers
    if let list = decoded.value["url-list"]?.list {
      webSeeds = list.compactMap(\.string)
    } else if let single = decoded.value["url-list"]?.string {
      webSeeds = [single]
    } else {
      webSeeds = []
    }
    comment = decoded.value["comment.utf-8"]?.string ?? decoded.value["comment"]?.string
    createdBy = decoded.value["created by"]?.string
    creationDate = decoded.value["creation date"]?.integer.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    dhtNodes = (decoded.value["nodes"]?.list ?? []).compactMap { node in
      guard let host = node[0]?.string, let port = node[1]?.int, (1...65535).contains(port) else { return nil }
      return (host, UInt16(port))
    }
  }

  public init(info: TorrentInfo, trackerTiers: [[String]] = [], comment: String? = nil) {
    self.info = info
    self.trackerTiers = trackerTiers
    webSeeds = []
    self.comment = comment
    createdBy = nil
    creationDate = nil
    dhtNodes = []
    pieceLayers = [:]
  }

  /// Re-encodes the metainfo, embedding the original info dictionary byte-for-byte.
  public func encoded() -> Data {
    var root: [Data: BencodeValue] = [:]
    if let first = trackerTiers.first?.first { root[Data("announce".utf8)] = .string(first) }
    if trackerTiers.count > 1 || (trackerTiers.first?.count ?? 0) > 1 {
      root[Data("announce-list".utf8)] = .list(trackerTiers.map { .list($0.map(BencodeValue.string)) })
    }
    if let comment { root[Data("comment".utf8)] = .string(comment) }
    if let createdBy { root[Data("created by".utf8)] = .string(createdBy) }
    if let creationDate { root[Data("creation date".utf8)] = .integer(Int64(creationDate.timeIntervalSince1970)) }
    if !pieceLayers.isEmpty { root[Data("piece layers".utf8)] = .dictionary(pieceLayers.mapValues { .bytes($0) }) }
    // Splice the raw info dictionary in (in sorted key order) so the info hash is preserved exactly.
    var output = Data("d".utf8)
    var keys = root.keys.map { $0 }
    keys.append(Data("info".utf8))
    for key in keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
      output.append(Bencode.encode(.bytes(key)))
      if key == Data("info".utf8) {
        output.append(info.rawInfo)
      } else {
        output.append(Bencode.encode(root[key]!))
      }
    }
    output.append(contentsOf: Array("e".utf8))
    return output
  }
}

public enum TrackerURL {
  public static func isSupported(_ string: String) -> Bool {
    guard let url = URL(string: string), let scheme = url.scheme?.lowercased() else { return false }
    return ["http", "https", "udp"].contains(scheme) && url.host != nil
  }
}

/// Makes untrusted path components from torrent files safe to use on disk.
public enum PathSanitizer {
  public static func component(_ raw: String) -> String? {
    var c = raw.replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "\0", with: "")
      .replacingOccurrences(of: "\\", with: "_")
    c = String(c.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }.map(Character.init))
    if c.isEmpty || c == "." { return nil }
    if c == ".." { return "_" }
    // Keep names within the 255-byte limit of APFS, preserving the extension where possible.
    if c.utf8.count > 255 {
      let ext = (c as NSString).pathExtension
      var stem = (c as NSString).deletingPathExtension
      while (stem.utf8.count + ext.utf8.count + 1) > 255, !stem.isEmpty { stem.removeLast() }
      c = ext.isEmpty ? stem : stem + "." + ext
    }
    return c
  }

  public static func path(_ components: [String]) -> [String] {
    components.compactMap(component)
  }
}
