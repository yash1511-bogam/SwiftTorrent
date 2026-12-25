import Foundation

/// Messages of the peer wire protocol (BEP 3), the Fast extension (BEP 6), the extension
/// protocol (BEP 10) and v2 hash transfer (BEP 52).
enum PeerMessage: Sendable, Equatable {
  case keepAlive
  case choke
  case unchoke
  case interested
  case notInterested
  case have(Int)
  case bitfield(Data)
  case request(BlockRequest)
  case piece(index: Int, begin: Int, block: Data)
  case cancel(BlockRequest)
  case port(UInt16)
  case suggest(Int)
  case haveAll
  case haveNone
  case reject(BlockRequest)
  case allowedFast(Int)
  case extended(id: UInt8, payload: Data)
  case hashRequest(HashRequest)
  case hashes(HashRequest, hashes: Data)
  case hashReject(HashRequest)
  case unknown(id: UInt8)

  /// The largest message we accept: a 16 KiB block plus headers, generously rounded,
  /// or a large bitfield. Anything bigger is treated as hostile.
  static let maximumLength = 4 * 1024 * 1024

  func encoded() -> Data {
    var body = Data()
    func id(_ value: UInt8) { body.append(value) }
    func int(_ value: Int) { body.appendBE(UInt32(truncatingIfNeeded: value)) }
    switch self {
    case .keepAlive: break
    case .choke: id(0)
    case .unchoke: id(1)
    case .interested: id(2)
    case .notInterested: id(3)
    case .have(let index): id(4); int(index)
    case .bitfield(let bits): id(5); body.append(bits)
    case .request(let r): id(6); int(r.piece); int(r.offset); int(r.length)
    case .piece(let index, let begin, let block): id(7); int(index); int(begin); body.append(block)
    case .cancel(let r): id(8); int(r.piece); int(r.offset); int(r.length)
    case .port(let port): id(9); body.appendBE(port)
    case .suggest(let index): id(0x0D); int(index)
    case .haveAll: id(0x0E)
    case .haveNone: id(0x0F)
    case .reject(let r): id(0x10); int(r.piece); int(r.offset); int(r.length)
    case .allowedFast(let index): id(0x11); int(index)
    case .extended(let ext, let payload): id(20); body.append(ext); body.append(payload)
    case .hashRequest(let r): id(21); r.encode(into: &body)
    case .hashes(let r, let hashes): id(22); r.encode(into: &body); body.append(hashes)
    case .hashReject(let r): id(23); r.encode(into: &body)
    case .unknown(let value): id(value)
    }
    var out = Data(capacity: body.count + 4)
    out.appendBE(UInt32(body.count))
    out.append(body)
    return out
  }

  /// Decodes a message body (everything after the 4-byte length prefix).
  static func decode(_ body: Data) throws -> PeerMessage {
    guard let first = body.first else { return .keepAlive }
    let payload = body.dropFirst()
    func int(_ offset: Int) throws -> Int {
      guard payload.count >= offset + 4 else { throw ChannelError.protocolViolation("truncated message \(first)") }
      return Int(payload.uint32BE(at: offset))
    }
    func request() throws -> BlockRequest {
      guard payload.count == 12 else { throw ChannelError.protocolViolation("bad request length") }
      return BlockRequest(piece: try int(0), offset: try int(4), length: try int(8))
    }
    switch first {
    case 0: return .choke
    case 1: return .unchoke
    case 2: return .interested
    case 3: return .notInterested
    case 4: return .have(try int(0))
    case 5: return .bitfield(Data(payload))
    case 6: return .request(try request())
    case 7:
      guard payload.count >= 8 else { throw ChannelError.protocolViolation("short piece") }
      return .piece(index: try int(0), begin: try int(4), block: Data(payload.dropFirst(8)))
    case 8: return .cancel(try request())
    case 9:
      guard payload.count == 2 else { throw ChannelError.protocolViolation("bad port") }
      return .port(payload.uint16BE(at: 0))
    case 0x0D: return .suggest(try int(0))
    case 0x0E: return .haveAll
    case 0x0F: return .haveNone
    case 0x10: return .reject(try request())
    case 0x11: return .allowedFast(try int(0))
    case 20:
      guard let ext = payload.first else { throw ChannelError.protocolViolation("empty extended") }
      return .extended(id: ext, payload: Data(payload.dropFirst()))
    case 21, 22, 23:
      guard payload.count >= 48 else { throw ChannelError.protocolViolation("short hash message") }
      let request = HashRequest(
        piecesRoot: Data(payload.prefix(32)), baseLayer: try int(32), index: try int(36),
        length: try int(40), proofLayers: try int(44))
      switch first {
      case 21: return .hashRequest(request)
      case 22: return .hashes(request, hashes: Data(payload.dropFirst(48)))
      default: return .hashReject(request)
      }
    default: return .unknown(id: first)
    }
  }
}

/// A BEP 52 request for a range of hashes from a file's Merkle tree.
struct HashRequest: Sendable, Equatable {
  var piecesRoot: Data
  var baseLayer: Int
  var index: Int
  var length: Int
  var proofLayers: Int

  func encode(into body: inout Data) {
    body.append(piecesRoot)
    for value in [baseLayer, index, length, proofLayers] { body.appendBE(UInt32(value)) }
  }
}

/// The 68-byte BitTorrent handshake.
struct Handshake: Sendable, Equatable {
  static let protocolString = Data("BitTorrent protocol".utf8)
  static let length = 68

  var reserved: Data
  var infoHash: Data
  var peerID: Data

  var supportsExtensionProtocol: Bool { reserved[reserved.startIndex + 5] & 0x10 != 0 }
  var supportsFastExtension: Bool { reserved[reserved.startIndex + 7] & 0x04 != 0 }
  var supportsDHT: Bool { reserved[reserved.startIndex + 7] & 0x01 != 0 }
  var supportsV2: Bool { reserved[reserved.startIndex + 7] & 0x10 != 0 }

  static func ours(infoHash: Data, peerID: Data, supportsV2: Bool) -> Handshake {
    var reserved = Data(count: 8)
    reserved[5] |= 0x10  // BEP 10 extension protocol
    reserved[7] |= 0x04  // BEP 6 Fast extension
    reserved[7] |= 0x01  // BEP 5 DHT
    if supportsV2 { reserved[7] |= 0x10 }  // BEP 52
    return Handshake(reserved: reserved, infoHash: infoHash, peerID: peerID)
  }

  func encoded() -> Data {
    var data = Data([19])
    data.append(Self.protocolString)
    data.append(reserved)
    data.append(infoHash)
    data.append(peerID)
    return data
  }

  /// Parses the 48 bytes following the protocol header: reserved, info hash, and peer ID
  /// when `includesPeerID` (the peer ID is read separately so incoming connections can be
  /// routed to their torrent first).
  static func decode(_ data: Data) throws -> Handshake {
    guard data.count == length, data.first == 19, data.dropFirst().prefix(19) == protocolString else {
      throw ChannelError.protocolViolation("bad handshake")
    }
    let base = data.startIndex
    return Handshake(
      reserved: data[(base + 20)..<(base + 28)],
      infoHash: data[(base + 28)..<(base + 48)],
      peerID: data[(base + 48)..<(base + 68)])
  }
}

/// Our peer ID and human-readable names for other clients' peer IDs.
enum PeerIdentity {
  static let clientVersion = "SwiftTorrent 1.0"

  /// Azureus-style ID: "-ST1000-" followed by 12 random characters.
  static func generate() -> Data {
    let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8)
    var generator = SystemRandomNumberGenerator()
    let suffix = (0..<12).map { _ in alphabet.randomElement(using: &generator)! }
    return Data("-ST1000-".utf8) + Data(suffix)
  }

  private static let clients: [String: String] = [
    "qB": "qBittorrent", "TR": "Transmission", "UT": "µTorrent", "UM": "µTorrent Mac", "lt": "libtorrent",
    "LT": "libTorrent", "DE": "Deluge", "AZ": "Vuze", "BT": "BitTorrent", "BI": "BiglyBT", "ST": "SwiftTorrent",
    "KT": "KTorrent", "FD": "Free Download Manager", "WW": "WebTorrent", "WD": "WebTorrent Desktop",
    "XL": "Xunlei", "SD": "Thunder", "TX": "Tixati", "PI": "PicoTorrent", "AG": "Ares", "FW": "FrostWire",
    "LW": "LimeWire", "MG": "MediaGet", "RT": "rTorrent", "BW": "BitWombat", "TT": "TuoTu", "QD": "QQDownload",
  ]

  static func clientName(for peerID: Data) -> String {
    let bytes = [UInt8](peerID)
    guard bytes.count == 20 else { return "Unknown" }
    if bytes[0] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-") {
      let code = String(decoding: bytes[1...2], as: UTF8.self)
      let version = bytes[3...6].map { b -> String in
        let c = Character(UnicodeScalar(b))
        return c.isLetter || c.isNumber ? String(c) : ""
      }
      let name = clients[code] ?? code
      let digits = version.filter { !$0.isEmpty }
      return digits.isEmpty ? name : "\(name) \(digits.prefix(3).joined(separator: "."))"
    }
    if bytes.starts(with: Array("exbc".utf8)) { return "BitComet" }
    if bytes[0] == UInt8(ascii: "M") { return "Mainline" }
    if bytes[0] == UInt8(ascii: "T") { return "BitTornado" }
    return "Unknown"
  }
}
