import Foundation
import Testing
@testable import TorrentCore

/// Creates a temporary folder of files with deterministic pseudo-random content.
struct Fixture {
  let root: URL

  init(sizes: [String: Int]) throws {
    root = FileManager.default.temporaryDirectory
      .appending(path: "SwiftTorrentTests-\(UUID().uuidString)")
      .appending(path: "Content")
    for (path, size) in sizes {
      let url = root.appending(path: path)
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      var generator = SeededGenerator(seed: UInt64(truncatingIfNeeded: path.hashValue &+ size))
      let bytes = (0..<size).map { _ in UInt8.random(in: 0...255, using: &generator) }
      try Data(bytes).write(to: url)
    }
  }

  func cleanup() { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

  /// Reads a piece the way the storage layer would: file slices, zeros for padding.
  func readPiece(_ index: Int, info: TorrentInfo) throws -> Data {
    let layout = StorageLayout(info: info)
    var data = Data()
    for slice in layout.slices(piece: index) {
      if slice.isPadding {
        data.append(Data(count: slice.length))
        continue
      }
      let file = info.files[slice.fileIndex]
      let url = info.isMultiFile ? file.path.reduce(root) { $0.appending(path: $1) } : root
      let handle = try FileHandle(forReadingFrom: url)
      try handle.seek(toOffset: UInt64(slice.fileOffset))
      data.append(try handle.read(upToCount: slice.length) ?? Data())
      try handle.close()
    }
    return data
  }
}

struct SeededGenerator: RandomNumberGenerator {
  var state: UInt64
  init(seed: UInt64) { state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }
  mutating func next() -> UInt64 {
    state ^= state << 13
    state ^= state >> 7
    state ^= state << 17
    return state
  }
}

@Suite("Metainfo and creation")
struct MetainfoTests {
  static let sizes = [
    "Album/01 Intro.flac": 40_000,
    "Album/02 Theme.flac": 70_001,
    "Album/Art/cover.jpg": 9_000,
    "readme.txt": 0,
    "notes.txt": 16_384,
  ]

  @Test(arguments: TorrentCreator.Format.allCases)
  func createsAndVerifiesEveryPiece(format: TorrentCreator.Format) throws {
    let fixture = try Fixture(sizes: Self.sizes)
    defer { fixture.cleanup() }
    var options = TorrentCreator.Options()
    options.format = format
    options.pieceLength = 32 * 1024
    options.trackerTiers = [["udp://tracker.example.org:1337/announce"], ["https://t.example.com/announce"]]
    let data = try TorrentCreator().create(from: fixture.root, options: options)
    let metainfo = try Metainfo(data: data)
    let info = metainfo.info

    #expect(info.name == "Content")
    #expect(info.isMultiFile)
    #expect(info.contentFiles.count == Self.sizes.count)
    #expect(info.totalSize == Int64(Self.sizes.values.reduce(0, +)))
    #expect(metainfo.trackerTiers.count == 2)
    switch format {
    case .v1: #expect(info.version == .v1 && info.infoHashes.v2 == nil)
    case .v2: #expect(info.version == .v2 && info.infoHashes.v1 == nil)
    case .hybrid: #expect(info.version == .hybrid && info.infoHashes.isHybrid)
    }
    #expect(info.canVerifyAllPieces)
    for piece in 0..<info.pieceCount {
      let bytes = try fixture.readPiece(piece, info: info)
      #expect(bytes.count == info.pieceSize(piece))
      #expect(info.verify(piece: piece, data: bytes) == true, "piece \(piece) should verify")
    }
    // A corrupted piece must fail.
    var corrupted = try fixture.readPiece(0, info: info)
    corrupted[corrupted.startIndex] ^= 0xFF
    #expect(info.verify(piece: 0, data: corrupted) == false)
  }

  @Test func reencodingPreservesInfoHash() throws {
    let fixture = try Fixture(sizes: ["a.bin": 50_000])
    defer { fixture.cleanup() }
    let data = try TorrentCreator().create(from: fixture.root.appending(path: "a.bin"), options: .init())
    let original = try Metainfo(data: data)
    let reparsed = try Metainfo(data: original.encoded())
    #expect(reparsed.info.infoHashes == original.info.infoHashes)
    #expect(!reparsed.info.isMultiFile)
    #expect(reparsed.info.files.first?.name == "a.bin")
  }

  @Test func hybridAlignsFilesToPieces() throws {
    let fixture = try Fixture(sizes: ["x/one.bin": 20_000, "x/two.bin": 20_000])
    defer { fixture.cleanup() }
    var options = TorrentCreator.Options()
    options.pieceLength = 16_384
    let info = try Metainfo(data: TorrentCreator().create(from: fixture.root, options: options)).info
    for file in info.contentFiles {
      #expect(file.offset % 16_384 == 0)
      #expect(file.piecesRoot != nil)
    }
    #expect(info.files.contains { $0.isPadding })
  }

  @Test func v2InfoFromMagnetNeedsPieceLayers() throws {
    let fixture = try Fixture(sizes: ["big.bin": 100_000])
    defer { fixture.cleanup() }
    var options = TorrentCreator.Options()
    options.format = .v2
    options.pieceLength = 16_384
    let metainfo = try Metainfo(data: TorrentCreator().create(from: fixture.root.appending(path: "big.bin"), options: options))
    let bare = try TorrentInfo.parse(rawInfo: metainfo.info.rawInfo)
    #expect(!bare.canVerifyAllPieces)
    var restored = bare
    try restored.attachPieceLayers(metainfo.pieceLayers)
    #expect(restored.canVerifyAllPieces)
  }

  @Test func sanitizesHostilePaths() {
    #expect(PathSanitizer.path(["..", "etc", "passwd"]) == ["_", "etc", "passwd"])
    #expect(PathSanitizer.path([".", "a/b", ""]) == ["a_b"])
    #expect(PathSanitizer.component(String(repeating: "x", count: 300) + ".mkv")?.utf8.count == 255)
  }

  @Test func rejectsTruncatedPieces() throws {
    let info: BencodeValue = ["name": "x", "piece length": 16384, "length": 40000, "pieces": .bytes(Data(count: 39))]
    let torrent = Bencode.encode(["info": info])
    #expect(throws: MetainfoError.self) { try Metainfo(data: torrent) }
  }
}

@Suite("Storage layout")
struct StorageLayoutTests {
  @Test func mapsPiecesAcrossFiles() throws {
    let fixture = try Fixture(sizes: ["d/a": 10, "d/b": 0, "d/c": 30])
    defer { fixture.cleanup() }
    var options = TorrentCreator.Options()
    options.format = .v1
    options.pieceLength = 16 * 1024
    let info = try Metainfo(data: TorrentCreator().create(from: fixture.root, options: options)).info
    let layout = StorageLayout(info: info)
    let slices = layout.slices(piece: 0)
    #expect(slices.map(\.length) == [10, 30])
    #expect(slices.map(\.fileOffset) == [0, 0])
    #expect(layout.slices(spanOffset: 5, length: 10).map(\.length) == [5, 5])
    #expect(layout.pieceRange(ofFile: 1) == nil)
  }
}

@Suite("Merkle")
struct MerkleTests {
  @Test func nextPowerOfTwo() {
    #expect(Merkle.nextPowerOfTwo(1) == 1)
    #expect(Merkle.nextPowerOfTwo(3) == 4)
    #expect(Merkle.nextPowerOfTwo(64) == 64)
    #expect(Merkle.nextPowerOfTwo(65) == 128)
  }

  @Test func zeroPaddingMatchesExplicitZeroLeaves() {
    let leaves = [Hashing.sha256(Data([1])), Hashing.sha256(Data([2])), Hashing.sha256(Data([3]))]
    let explicit = Merkle.root(of: leaves + [Merkle.zeroLeaf], width: 4)
    #expect(Merkle.root(of: leaves, width: 4) == explicit)
  }
}
