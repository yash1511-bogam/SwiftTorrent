import CryptoKit
import Foundation

public enum Hashing {
  public static func sha1(_ data: Data) -> Data { Data(Insecure.SHA1.hash(data: data)) }
  public static func sha1<D: DataProtocol>(_ data: D) -> Data { Data(Insecure.SHA1.hash(data: data)) }
  public static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
  public static func sha256<D: DataProtocol>(_ data: D) -> Data { Data(SHA256.hash(data: data)) }
}

/// The identifiers of a torrent. A v1 torrent has a SHA-1 hash, a v2 torrent a SHA-256 hash,
/// and a hybrid torrent has both (BEP 52).
public struct InfoHashes: Sendable, Hashable, Codable {
  public var v1: Data?
  public var v2: Data?

  public init(v1: Data?, v2: Data?) {
    precondition(v1 != nil || v2 != nil, "A torrent needs at least one info hash")
    self.v1 = v1
    self.v2 = v2
  }

  /// The 20-byte hash used on the wire: the peer handshake, trackers and the DHT.
  /// v1 when available, otherwise the SHA-256 hash truncated to 20 bytes (BEP 52).
  public var wire: Data { v1 ?? v2!.prefix(20) }

  /// The truncated v2 hash, used to also reach v2-only peers of hybrid torrents.
  public var v2Truncated: Data? { v2?.prefix(20) }

  public var isHybrid: Bool { v1 != nil && v2 != nil }

  /// Stable identifier: the hex v1 hash, or the hex v2 hash for v2-only torrents.
  public var id: TorrentID { TorrentID(rawValue: (v1 ?? v2!).hexString) }

  /// Whether a 20-byte handshake hash identifies this torrent.
  public func matches(wireHash: Data) -> Bool {
    wireHash == v1 || wireHash == v2Truncated
  }
}

/// A stable, human-readable identifier for a torrent within a session.
public struct TorrentID: Sendable, Hashable, Codable, Comparable, CustomStringConvertible {
  public let rawValue: String
  public init(rawValue: String) { self.rawValue = rawValue.lowercased() }
  public var description: String { rawValue }
  public static func < (lhs: TorrentID, rhs: TorrentID) -> Bool { lhs.rawValue < rhs.rawValue }
}

extension Data {
  public var hexString: String {
    let digits = Array("0123456789abcdef".utf8)
    var out = [UInt8]()
    out.reserveCapacity(count * 2)
    for byte in self {
      out.append(digits[Int(byte >> 4)])
      out.append(digits[Int(byte & 0x0F)])
    }
    return String(decoding: out, as: UTF8.self)
  }

  public init?(hexString: String) {
    let chars = Array(hexString.utf8)
    guard chars.count % 2 == 0 else { return nil }
    var bytes = [UInt8]()
    bytes.reserveCapacity(chars.count / 2)
    func value(_ c: UInt8) -> UInt8? {
      switch c {
      case UInt8(ascii: "0")...UInt8(ascii: "9"): c - UInt8(ascii: "0")
      case UInt8(ascii: "a")...UInt8(ascii: "f"): c - UInt8(ascii: "a") + 10
      case UInt8(ascii: "A")...UInt8(ascii: "F"): c - UInt8(ascii: "A") + 10
      default: nil
      }
    }
    var i = 0
    while i < chars.count {
      guard let hi = value(chars[i]), let lo = value(chars[i + 1]) else { return nil }
      bytes.append(hi << 4 | lo)
      i += 2
    }
    self.init(bytes)
  }

  /// RFC 4648 base32 decoding (used by older magnet links for v1 info hashes).
  public init?(base32String: String) {
    let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
    var lookup = [UInt8: UInt8]()
    for (i, c) in alphabet.enumerated() { lookup[c] = UInt8(i) }
    var buffer: UInt64 = 0
    var bits = 0
    var out = [UInt8]()
    for c in base32String.uppercased().utf8 where c != UInt8(ascii: "=") {
      guard let v = lookup[c] else { return nil }
      buffer = (buffer << 5) | UInt64(v)
      bits += 5
      if bits >= 8 {
        bits -= 8
        out.append(UInt8((buffer >> UInt64(bits)) & 0xFF))
      }
    }
    self.init(out)
  }
}
