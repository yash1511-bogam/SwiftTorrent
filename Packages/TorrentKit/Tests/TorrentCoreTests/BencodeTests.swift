import Foundation
import Testing
@testable import TorrentCore

@Suite("Bencode")
struct BencodeTests {
  @Test func decodesScalarsAndContainers() throws {
    let value = try Bencode.decode(Data("d3:bar4:spam3:fooi42e4:listli1ei-2e3:xyzee".utf8))
    #expect(value["bar"]?.string == "spam")
    #expect(value["foo"]?.integer == 42)
    #expect(value["list"]?[0]?.integer == 1)
    #expect(value["list"]?[1]?.integer == -2)
    #expect(value["list"]?[2]?.string == "xyz")
  }

  @Test func roundTripsWithSortedKeys() throws {
    let value: BencodeValue = ["zeta": 1, "alpha": ["x", 2], "mid": "value"]
    let encoded = Bencode.encode(value)
    #expect(String(decoding: encoded, as: UTF8.self) == "d5:alphal1:xi2ee3:mid5:value4:zetai1ee")
    #expect(try Bencode.decode(encoded) == value)
  }

  @Test(arguments: ["i03e", "i-0e", "ie", "i12", "5:abc", "d3:fooe", "l", "x", "3:abcextra"])
  func rejectsMalformedInput(_ input: String) {
    #expect(throws: BencodeError.self) { try Bencode.decode(Data(input.utf8)) }
  }

  @Test func capturesRawInfoDictionary() throws {
    let raw = "d4:infod4:name4:test12:piece lengthi16384ee8:announce3:urle"
    let (_, info) = try Bencode.decode(Data(raw.utf8), capturingRawValueOf: "info")
    #expect(info.map { String(decoding: $0, as: UTF8.self) } == "d4:name4:test12:piece lengthi16384ee")
  }

  @Test func enforcesNestingLimit() {
    let deep = String(repeating: "l", count: 100) + String(repeating: "e", count: 100)
    #expect(throws: BencodeError.nestingTooDeep) {
      try Bencode.decode(Data(deep.utf8), limits: .init(maxDepth: 32))
    }
  }

  @Test func decodesPrefixWithTrailingPayload() throws {
    let data = Data("d8:msg_typei1e5:piecei0ee".utf8) + Data([1, 2, 3])
    let (value, length) = try Bencode.decodePrefix(data)
    #expect(value["msg_type"]?.integer == 1)
    #expect(data.count - length == 3)
  }

  @Test func binaryKeysSurvive() throws {
    let key = Data([0x00, 0xFF, 0x10])
    let value = BencodeValue.dictionary([key: .integer(7)])
    let decoded = try Bencode.decode(Bencode.encode(value))
    #expect(decoded.dictionary?[key]?.integer == 7)
  }
}

@Suite("Magnet links")
struct MagnetLinkTests {
  @Test func parsesHexV1LinkWithTrackers() throws {
    let link = try MagnetLink(
      "magnet:?xt=urn:btih:c12fe1c06bba254a9dc9f519b335aa7c1367a88a&dn=Example%20Name&tr=udp%3A%2F%2Ftracker.example.org%3A1337&tr=https%3A%2F%2Ft.example.com%2Fannounce"
    )
    #expect(link.infoHashes.v1?.hexString == "c12fe1c06bba254a9dc9f519b335aa7c1367a88a")
    #expect(link.displayName == "Example Name")
    #expect(link.trackers == ["udp://tracker.example.org:1337", "https://t.example.com/announce"])
  }

  @Test func parsesBase32Hash() throws {
    let link = try MagnetLink("magnet:?xt=urn:btih:YEX6DQDLXISUVHOJ6UM3GNNKPQJWPKEK")
    #expect(link.infoHashes.v1?.hexString == "c12fe1c06bba254a9dc9f519b335aa7c1367a88a")
  }

  @Test func parsesV2Multihash() throws {
    let hex = String(repeating: "ab", count: 32)
    let link = try MagnetLink("magnet:?xt=urn:btmh:1220\(hex)&so=0,2-4")
    #expect(link.infoHashes.v1 == nil)
    #expect(link.infoHashes.v2?.hexString == hex)
    #expect(link.infoHashes.wire.count == 20)
    #expect(link.selectedFiles == [0, 2, 3, 4])
  }

  @Test func rejectsLinksWithoutHash() {
    #expect(throws: MagnetLink.ParseError.self) { try MagnetLink("magnet:?dn=nothing") }
    #expect(throws: MagnetLink.ParseError.self) { try MagnetLink("https://example.com") }
  }

  @Test func roundTripsURI() throws {
    let original = try MagnetLink("magnet:?xt=urn:btih:c12fe1c06bba254a9dc9f519b335aa7c1367a88a&dn=A%26B")
    let again = try MagnetLink(original.uri)
    #expect(again == original)
  }
}

@Suite("Bitfield")
struct BitfieldTests {
  @Test func setsAndCountsBits() {
    var bits = Bitfield(count: 10)
    bits[0] = true
    bits[9] = true
    bits[9] = true
    #expect(bits.setCount == 2)
    #expect(bits.setIndices == [0, 9])
    #expect(bits.bytes == Data([0x80, 0x40]))
  }

  @Test func rejectsSpareBits() {
    #expect(Bitfield(bytes: Data([0xFF, 0xFF]), count: 10) == nil)
    #expect(Bitfield(bytes: Data([0xFF, 0xC0]), count: 10)?.isComplete == true)
    #expect(Bitfield(bytes: Data([0xFF]), count: 10) == nil)
  }

  @Test func detectsInterestingPieces() {
    var mine = Bitfield(count: 16)
    var theirs = Bitfield(count: 16)
    theirs[3] = true
    #expect(mine.lacksAny(of: theirs))
    mine[3] = true
    #expect(!mine.lacksAny(of: theirs))
  }
}
