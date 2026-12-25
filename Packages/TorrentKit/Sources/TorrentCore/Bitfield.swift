import Foundation

/// A fixed-size set of piece flags, stored most-significant-bit first as on the wire (BEP 3).
public struct Bitfield: Sendable, Hashable, Codable {
  public let count: Int
  private var storage: [UInt8]
  public private(set) var setCount: Int

  public init(count: Int, allSet: Bool = false) {
    precondition(count >= 0)
    self.count = count
    storage = Array(repeating: allSet ? 0xFF : 0, count: (count + 7) / 8)
    setCount = allSet ? count : 0
    if allSet { clearSpareBits() }
  }

  /// Decodes a wire bitfield. Returns nil when the length is wrong or spare bits are set.
  public init?(bytes: Data, count: Int) {
    guard bytes.count == (count + 7) / 8 else { return nil }
    self.count = count
    storage = [UInt8](bytes)
    let spare = storage.count * 8 - count
    if spare > 0, let last = storage.last, last & UInt8((1 << spare) - 1) != 0 { return nil }
    setCount = storage.reduce(0) { $0 + $1.nonzeroBitCount }
  }

  public var bytes: Data { Data(storage) }
  public var isComplete: Bool { setCount == count }
  public var isEmpty: Bool { setCount == 0 }
  public var fraction: Double { count == 0 ? 1 : Double(setCount) / Double(count) }

  public subscript(index: Int) -> Bool {
    get {
      precondition(index >= 0 && index < count, "Bitfield index out of range")
      return storage[index >> 3] & (0x80 >> UInt8(index & 7)) != 0
    }
    set {
      precondition(index >= 0 && index < count, "Bitfield index out of range")
      let mask: UInt8 = 0x80 >> UInt8(index & 7)
      let old = storage[index >> 3] & mask != 0
      guard old != newValue else { return }
      if newValue {
        storage[index >> 3] |= mask
        setCount += 1
      } else {
        storage[index >> 3] &= ~mask
        setCount -= 1
      }
    }
  }

  public mutating func setAll(_ value: Bool) {
    for i in storage.indices { storage[i] = value ? 0xFF : 0 }
    setCount = value ? count : 0
    if value { clearSpareBits() }
  }

  /// Indices of set bits, in ascending order.
  public var setIndices: [Int] {
    var result: [Int] = []
    result.reserveCapacity(setCount)
    for (byteIndex, byte) in storage.enumerated() where byte != 0 {
      for bit in 0..<8 where byte & (0x80 >> UInt8(bit)) != 0 {
        let i = byteIndex * 8 + bit
        if i < count { result.append(i) }
      }
    }
    return result
  }

  /// Whether `other` has any piece this bitfield lacks, restricted to `mask` when given.
  public func lacksAny(of other: Bitfield, within mask: Bitfield? = nil) -> Bool {
    guard other.count == count else { return false }
    for i in storage.indices {
      var candidate = other.storage[i] & ~storage[i]
      if let mask { candidate &= mask.storage[i] }
      if candidate != 0 { return true }
    }
    return false
  }

  private mutating func clearSpareBits() {
    let spare = storage.count * 8 - count
    if spare > 0 { storage[storage.count - 1] &= ~UInt8((1 << spare) - 1) }
  }
}
