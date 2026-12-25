import Foundation

/// A decoded bencode value (BEP 3).
///
/// Dictionary keys are raw byte strings: BitTorrent v2 uses binary hashes as keys in
/// `piece layers`, so keys cannot be assumed to be UTF-8 text.
public enum BencodeValue: Sendable, Hashable {
  case integer(Int64)
  case bytes(Data)
  case list([BencodeValue])
  case dictionary([Data: BencodeValue])
}

public enum BencodeError: Error, Equatable, Sendable, CustomStringConvertible {
  case unexpectedEnd
  case invalidCharacter(offset: Int)
  case invalidInteger(offset: Int)
  case invalidLength(offset: Int)
  case nestingTooDeep
  case limitExceeded
  case trailingData(offset: Int)

  public var description: String {
    switch self {
    case .unexpectedEnd: String(localized: "Unexpected end of bencoded data")
    case .invalidCharacter(let o): String(localized: "Invalid character at offset \(o)")
    case .invalidInteger(let o): String(localized: "Invalid integer at offset \(o)")
    case .invalidLength(let o): String(localized: "Invalid string length at offset \(o)")
    case .nestingTooDeep: String(localized: "Bencoded data is nested too deeply")
    case .limitExceeded: String(localized: "Bencoded data exceeds safety limits")
    case .trailingData(let o): String(localized: "Unexpected data after offset \(o)")
    }
  }
}

// MARK: - Accessors

extension BencodeValue {
  public var integer: Int64? { if case .integer(let v) = self { v } else { nil } }
  public var int: Int? { integer.flatMap { Int(exactly: $0) } }
  public var data: Data? { if case .bytes(let v) = self { v } else { nil } }
  public var string: String? { data.flatMap { String(data: $0, encoding: .utf8) } }
  public var list: [BencodeValue]? { if case .list(let v) = self { v } else { nil } }
  public var dictionary: [Data: BencodeValue]? { if case .dictionary(let v) = self { v } else { nil } }

  public subscript(key: String) -> BencodeValue? {
    guard case .dictionary(let dict) = self else { return nil }
    return dict[Data(key.utf8)]
  }

  public subscript(index: Int) -> BencodeValue? {
    guard case .list(let items) = self, items.indices.contains(index) else { return nil }
    return items[index]
  }
}

extension BencodeValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
  ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
  public init(stringLiteral value: String) { self = .bytes(Data(value.utf8)) }
  public init(integerLiteral value: Int64) { self = .integer(value) }
  public init(arrayLiteral elements: BencodeValue...) { self = .list(elements) }
  public init(dictionaryLiteral elements: (String, BencodeValue)...) {
    var dict: [Data: BencodeValue] = [:]
    for (key, value) in elements { dict[Data(key.utf8)] = value }
    self = .dictionary(dict)
  }

  public static func string(_ value: String) -> BencodeValue { .bytes(Data(value.utf8)) }
  public static func int(_ value: Int) -> BencodeValue { .integer(Int64(value)) }
}

// MARK: - Decoding

public enum Bencode {
  /// Safety limits applied to untrusted input (torrent files, peer and DHT messages).
  public struct Limits: Sendable {
    public var maxDepth: Int
    public var maxElements: Int
    public init(maxDepth: Int = 64, maxElements: Int = 4_000_000) {
      self.maxDepth = maxDepth
      self.maxElements = maxElements
    }
    public static let standard = Limits()
    /// Tighter limits for small network messages (DHT, extension handshakes).
    public static let message = Limits(maxDepth: 16, maxElements: 20_000)
  }

  public static func decode(_ data: Data, limits: Limits = .standard) throws -> BencodeValue {
    var parser = Parser(bytes: [UInt8](data), limits: limits, captureKey: nil)
    let value = try parser.parseValue(depth: 0)
    guard parser.index == parser.bytes.count else { throw BencodeError.trailingData(offset: parser.index) }
    return value
  }

  /// Decodes a value that is followed by arbitrary trailing bytes (as in `ut_metadata` data
  /// messages, where the raw metadata piece follows the bencoded header).
  /// Returns the value and the number of bytes it occupied.
  public static func decodePrefix(_ data: Data, limits: Limits = .message) throws -> (BencodeValue, Int) {
    var parser = Parser(bytes: [UInt8](data), limits: limits, captureKey: nil)
    let value = try parser.parseValue(depth: 0)
    return (value, parser.index)
  }

  /// Decodes a top-level dictionary and also returns the exact raw bytes of the value stored
  /// under `key` (used to hash the `info` dictionary byte-for-byte as it appeared in the file).
  public static func decode(
    _ data: Data, capturingRawValueOf key: String, limits: Limits = .standard
  ) throws -> (value: BencodeValue, raw: Data?) {
    let bytes = [UInt8](data)
    var parser = Parser(bytes: bytes, limits: limits, captureKey: [UInt8](key.utf8))
    let value = try parser.parseValue(depth: 0)
    guard parser.index == bytes.count else { throw BencodeError.trailingData(offset: parser.index) }
    let raw = parser.capturedRange.map { Data(bytes[$0]) }
    return (value, raw)
  }

  public static func encode(_ value: BencodeValue) -> Data {
    var out: [UInt8] = []
    out.reserveCapacity(256)
    encode(value, into: &out)
    return Data(out)
  }

  private static func encode(_ value: BencodeValue, into out: inout [UInt8]) {
    switch value {
    case .integer(let v):
      out.append(UInt8(ascii: "i"))
      out.append(contentsOf: Array(String(v).utf8))
      out.append(UInt8(ascii: "e"))
    case .bytes(let d):
      out.append(contentsOf: Array(String(d.count).utf8))
      out.append(UInt8(ascii: ":"))
      out.append(contentsOf: d)
    case .list(let items):
      out.append(UInt8(ascii: "l"))
      for item in items { encode(item, into: &out) }
      out.append(UInt8(ascii: "e"))
    case .dictionary(let dict):
      out.append(UInt8(ascii: "d"))
      // Keys must be sorted as raw byte strings.
      for key in dict.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
        encode(.bytes(key), into: &out)
        encode(dict[key]!, into: &out)
      }
      out.append(UInt8(ascii: "e"))
    }
  }

  private struct Parser {
    let bytes: [UInt8]
    let limits: Limits
    let captureKey: [UInt8]?
    var index = 0
    var elements = 0
    var capturedRange: Range<Int>?

    init(bytes: [UInt8], limits: Limits, captureKey: [UInt8]?) {
      self.bytes = bytes
      self.limits = limits
      self.captureKey = captureKey
    }

    mutating func parseValue(depth: Int) throws -> BencodeValue {
      guard depth <= limits.maxDepth else { throw BencodeError.nestingTooDeep }
      elements += 1
      guard elements <= limits.maxElements else { throw BencodeError.limitExceeded }
      guard index < bytes.count else { throw BencodeError.unexpectedEnd }
      switch bytes[index] {
      case UInt8(ascii: "i"): return .integer(try parseInteger())
      case UInt8(ascii: "0")...UInt8(ascii: "9"): return .bytes(try parseBytes())
      case UInt8(ascii: "l"):
        index += 1
        var items: [BencodeValue] = []
        while true {
          guard index < bytes.count else { throw BencodeError.unexpectedEnd }
          if bytes[index] == UInt8(ascii: "e") { index += 1; break }
          items.append(try parseValue(depth: depth + 1))
        }
        return .list(items)
      case UInt8(ascii: "d"):
        index += 1
        var dict: [Data: BencodeValue] = [:]
        while true {
          guard index < bytes.count else { throw BencodeError.unexpectedEnd }
          if bytes[index] == UInt8(ascii: "e") { index += 1; break }
          guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) else {
            throw BencodeError.invalidCharacter(offset: index)
          }
          let key = try parseBytes()
          let start = index
          let value = try parseValue(depth: depth + 1)
          if depth == 0, let captureKey, key.elementsEqual(captureKey) {
            capturedRange = start..<index
          }
          dict[key] = value
        }
        return .dictionary(dict)
      default:
        throw BencodeError.invalidCharacter(offset: index)
      }
    }

    mutating func parseInteger() throws -> Int64 {
      let start = index
      index += 1  // "i"
      var negative = false
      if index < bytes.count, bytes[index] == UInt8(ascii: "-") { negative = true; index += 1 }
      let digitsStart = index
      var value: Int64 = 0
      while index < bytes.count, bytes[index] != UInt8(ascii: "e") {
        let c = bytes[index]
        guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(c) else { throw BencodeError.invalidInteger(offset: start) }
        let (m, o1) = value.multipliedReportingOverflow(by: 10)
        let (a, o2) = m.addingReportingOverflow(Int64(c - UInt8(ascii: "0")))
        guard !o1, !o2 else { throw BencodeError.invalidInteger(offset: start) }
        value = a
        index += 1
      }
      guard index < bytes.count else { throw BencodeError.unexpectedEnd }
      let digitCount = index - digitsStart
      guard digitCount > 0 else { throw BencodeError.invalidInteger(offset: start) }
      // Reject leading zeros ("i03e") and negative zero ("i-0e").
      if digitCount > 1, bytes[digitsStart] == UInt8(ascii: "0") { throw BencodeError.invalidInteger(offset: start) }
      if negative, value == 0 { throw BencodeError.invalidInteger(offset: start) }
      index += 1  // "e"
      return negative ? -value : value
    }

    mutating func parseBytes() throws -> Data {
      let start = index
      var length = 0
      while index < bytes.count, bytes[index] != UInt8(ascii: ":") {
        let c = bytes[index]
        guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(c), index - start < 12 else {
          throw BencodeError.invalidLength(offset: start)
        }
        length = length * 10 + Int(c - UInt8(ascii: "0"))
        index += 1
      }
      guard index < bytes.count else { throw BencodeError.unexpectedEnd }
      guard index > start else { throw BencodeError.invalidLength(offset: start) }
      index += 1  // ":"
      guard length <= bytes.count - index else { throw BencodeError.unexpectedEnd }
      let data = Data(bytes[index..<(index + length)])
      index += length
      return data
    }
  }
}
