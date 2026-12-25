import Foundation

/// BEP 10 extension handshake and the extensions SwiftTorrent speaks.
struct ExtensionHandshake: Sendable, Equatable {
  /// Local message IDs we assign; peers send these IDs to us.
  static let ourMetadataID: UInt8 = 1
  static let ourPEXID: UInt8 = 2

  var messageIDs: [String: UInt8] = [:]
  var metadataSize: Int?
  var listenPort: UInt16?
  var client: String?
  var requestQueueLength: Int?
  var yourIP: Data?
  var isUploadOnly = false

  static func ours(metadataSize: Int?, listenPort: UInt16, pexEnabled: Bool, uploadOnly: Bool) -> ExtensionHandshake {
    var ids = ["ut_metadata": ourMetadataID]
    if pexEnabled { ids["ut_pex"] = ourPEXID }
    return ExtensionHandshake(
      messageIDs: ids, metadataSize: metadataSize, listenPort: listenPort, client: PeerIdentity.clientVersion,
      requestQueueLength: 500, yourIP: nil, isUploadOnly: uploadOnly)
  }

  func encoded() -> Data {
    var m: [Data: BencodeValue] = [:]
    for (name, id) in messageIDs { m[Data(name.utf8)] = .integer(Int64(id)) }
    var dict: [Data: BencodeValue] = [Data("m".utf8): .dictionary(m)]
    if let metadataSize { dict[Data("metadata_size".utf8)] = .int(metadataSize) }
    if let listenPort { dict[Data("p".utf8)] = .int(Int(listenPort)) }
    if let client { dict[Data("v".utf8)] = .string(client) }
    if let requestQueueLength { dict[Data("reqq".utf8)] = .int(requestQueueLength) }
    if let yourIP { dict[Data("yourip".utf8)] = .bytes(yourIP) }
    if isUploadOnly { dict[Data("upload_only".utf8)] = 1 }
    return Bencode.encode(.dictionary(dict))
  }

  init(
    messageIDs: [String: UInt8], metadataSize: Int?, listenPort: UInt16?, client: String?,
    requestQueueLength: Int?, yourIP: Data?, isUploadOnly: Bool
  ) {
    self.messageIDs = messageIDs
    self.metadataSize = metadataSize
    self.listenPort = listenPort
    self.client = client
    self.requestQueueLength = requestQueueLength
    self.yourIP = yourIP
    self.isUploadOnly = isUploadOnly
  }

  init(payload: Data) throws {
    let value = try Bencode.decode(payload, limits: .message)
    for (key, id) in value["m"]?.dictionary ?? [:] {
      guard let name = String(data: key, encoding: .utf8), let id = id.int, (0...255).contains(id) else { continue }
      if id > 0 { messageIDs[name] = UInt8(id) }
    }
    if let size = value["metadata_size"]?.int, size > 0, size < 64 * 1024 * 1024 { metadataSize = size }
    if let port = value["p"]?.int, (1...65535).contains(port) { listenPort = UInt16(port) }
    client = value["v"]?.string
    requestQueueLength = value["reqq"]?.int.map { min(max($0, 1), 2000) }
    yourIP = value["yourip"]?.data
    isUploadOnly = value["upload_only"]?.integer == 1
  }
}

/// BEP 9 metadata exchange messages.
enum MetadataMessage: Sendable, Equatable {
  static let pieceSize = 16 * 1024

  case request(piece: Int)
  case data(piece: Int, totalSize: Int, payload: Data)
  case reject(piece: Int)

  func encoded() -> Data {
    switch self {
    case .request(let piece): Bencode.encode(["msg_type": 0, "piece": .int(piece)])
    case .data(let piece, let total, let payload):
      Bencode.encode(["msg_type": 1, "piece": .int(piece), "total_size": .int(total)]) + payload
    case .reject(let piece): Bencode.encode(["msg_type": 2, "piece": .int(piece)])
    }
  }

  init(payload: Data) throws {
    let (header, length) = try Bencode.decodePrefix(payload)
    guard let type = header["msg_type"]?.int, let piece = header["piece"]?.int, piece >= 0 else {
      throw ChannelError.protocolViolation("bad ut_metadata message")
    }
    switch type {
    case 0: self = .request(piece: piece)
    case 1:
      let total = header["total_size"]?.int ?? 0
      self = .data(piece: piece, totalSize: total, payload: Data(payload.dropFirst(length)))
    case 2: self = .reject(piece: piece)
    default: throw ChannelError.protocolViolation("unknown ut_metadata type \(type)")
    }
  }
}

/// BEP 11 peer exchange.
struct PEXMessage: Sendable, Equatable {
  var added: [PeerAddress] = []
  var dropped: [PeerAddress] = []

  init(added: [PeerAddress], dropped: [PeerAddress]) {
    self.added = added
    self.dropped = dropped
  }

  init(payload: Data) throws {
    let value = try Bencode.decode(payload, limits: .message)
    added = PeerAddress.parseCompact(value["added"]?.data ?? Data())
      + PeerAddress.parseCompact6(value["added6"]?.data ?? Data())
    dropped = PeerAddress.parseCompact(value["dropped"]?.data ?? Data())
      + PeerAddress.parseCompact6(value["dropped6"]?.data ?? Data())
    // Guard against floods: BEP 11 suggests at most 50 added peers per message.
    if added.count > 200 { added = Array(added.prefix(200)) }
  }

  func encoded() -> Data {
    func pack(_ list: [PeerAddress], v6: Bool) -> Data {
      list.filter { $0.isIPv6 == v6 }.prefix(50).reduce(into: Data()) { $0.append($1.compact ?? Data()) }
    }
    let added4 = pack(added, v6: false)
    let added6 = pack(added, v6: true)
    return Bencode.encode([
      "added": .bytes(added4),
      "added.f": .bytes(Data(repeating: 0, count: added4.count / 6)),
      "added6": .bytes(added6),
      "added6.f": .bytes(Data(repeating: 0, count: added6.count / 18)),
      "dropped": .bytes(pack(dropped, v6: false)),
      "dropped6": .bytes(pack(dropped, v6: true)),
    ])
  }
}
