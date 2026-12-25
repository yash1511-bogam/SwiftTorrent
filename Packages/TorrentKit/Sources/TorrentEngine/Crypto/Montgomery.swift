import Foundation

/// Fixed-width modular exponentiation using Montgomery multiplication (CIOS).
///
/// Only Message Stream Encryption needs big integers: a 768-bit Diffie-Hellman exchange with
/// a 160-bit private exponent. A tiny, constant-size implementation avoids a dependency.
struct MontgomeryModulus: Sendable {
  let limbs: Int
  private let n: [UInt32]
  private let nPrime: UInt32
  private let r2: [UInt32]

  /// - Parameter modulus: Big-endian bytes of an odd modulus.
  init(modulus: Data) {
    let n = Self.limbs(fromBigEndian: modulus, count: (modulus.count + 3) / 4)
    self.n = n
    limbs = n.count
    // Newton iteration for n[0]^-1 mod 2^32.
    var inverse: UInt32 = 1
    for _ in 0..<5 { inverse = inverse &* (2 &- n[0] &* inverse) }
    nPrime = 0 &- inverse
    // R^2 mod n, computed by doubling 1 a total of 2 * 32 * limbs times.
    var r = [UInt32](repeating: 0, count: n.count + 1)
    r[0] = 1
    for _ in 0..<(2 * 32 * n.count) {
      var carry: UInt32 = 0
      for i in r.indices {
        let next = r[i] >> 31
        r[i] = r[i] << 1 | carry
        carry = next
      }
      if Self.compare(r, n) >= 0 { Self.subtract(&r, n) }
    }
    r2 = Array(r.prefix(n.count))
  }

  /// Computes base^exponent mod n. Inputs and output are big-endian bytes.
  func power(_ base: Data, _ exponent: Data) -> Data {
    var b = Self.limbs(fromBigEndian: base.suffix(limbs * 4), count: limbs + 1)
    while Self.compare(b, n) >= 0 { Self.subtract(&b, n) }
    let baseM = multiply(Array(b.prefix(limbs)), r2)
    var one = [UInt32](repeating: 0, count: limbs)
    one[0] = 1
    var x = multiply(one, r2)  // R mod n
    for byte in exponent {
      for bit in (0..<8).reversed() {
        x = multiply(x, x)
        if byte >> UInt8(bit) & 1 == 1 { x = multiply(x, baseM) }
      }
    }
    let result = multiply(x, one)
    return Self.bigEndianBytes(result, byteCount: limbs * 4)
  }

  private func multiply(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
    let s = limbs
    var t = [UInt32](repeating: 0, count: s + 2)
    for i in 0..<s {
      var carry: UInt64 = 0
      let bi = UInt64(b[i])
      for j in 0..<s {
        let sum = UInt64(t[j]) + UInt64(a[j]) * bi + carry
        t[j] = UInt32(truncatingIfNeeded: sum)
        carry = sum >> 32
      }
      var sum = UInt64(t[s]) + carry
      t[s] = UInt32(truncatingIfNeeded: sum)
      t[s + 1] = UInt32(sum >> 32)

      let m = UInt64(t[0] &* nPrime)
      sum = UInt64(t[0]) + m * UInt64(n[0])
      carry = sum >> 32
      for j in 1..<s {
        sum = UInt64(t[j]) + m * UInt64(n[j]) + carry
        t[j - 1] = UInt32(truncatingIfNeeded: sum)
        carry = sum >> 32
      }
      sum = UInt64(t[s]) + carry
      t[s - 1] = UInt32(truncatingIfNeeded: sum)
      t[s] = t[s + 1] &+ UInt32(sum >> 32)
      t[s + 1] = 0
    }
    var result = Array(t.prefix(s + 1))
    if Self.compare(result, n) >= 0 { Self.subtract(&result, n) }
    return Array(result.prefix(s))
  }

  // MARK: Limb helpers (little-endian limbs)

  static func limbs(fromBigEndian bytes: Data, count: Int) -> [UInt32] {
    var limbs = [UInt32](repeating: 0, count: count)
    let raw = [UInt8](bytes)
    for (i, byte) in raw.reversed().enumerated() where i / 4 < count {
      limbs[i / 4] |= UInt32(byte) << UInt32(8 * (i % 4))
    }
    return limbs
  }

  static func bigEndianBytes(_ limbs: [UInt32], byteCount: Int) -> Data {
    var bytes = [UInt8](repeating: 0, count: byteCount)
    for i in 0..<byteCount {
      let limb = i / 4 < limbs.count ? limbs[i / 4] : 0
      bytes[byteCount - 1 - i] = UInt8(truncatingIfNeeded: limb >> UInt32(8 * (i % 4)))
    }
    return Data(bytes)
  }

  /// Compares `a` (possibly one limb longer) with `b`.
  static func compare(_ a: [UInt32], _ b: [UInt32]) -> Int {
    let length = max(a.count, b.count)
    for i in (0..<length).reversed() {
      let x = i < a.count ? a[i] : 0
      let y = i < b.count ? b[i] : 0
      if x != y { return x < y ? -1 : 1 }
    }
    return 0
  }

  static func subtract(_ a: inout [UInt32], _ b: [UInt32]) {
    var borrow: Int64 = 0
    for i in a.indices {
      let diff = Int64(a[i]) - Int64(i < b.count ? b[i] : 0) - borrow
      if diff < 0 {
        a[i] = UInt32(truncatingIfNeeded: diff + (1 << 32))
        borrow = 1
      } else {
        a[i] = UInt32(diff)
        borrow = 0
      }
    }
  }
}

/// The RC4 stream cipher, as required by Message Stream Encryption.
struct RC4: Sendable {
  private var state: [UInt8]
  private var i: UInt8 = 0
  private var j: UInt8 = 0

  init(key: Data) {
    state = (0...255).map { UInt8($0) }
    let k = [UInt8](key)
    var j: UInt8 = 0
    for i in 0..<256 {
      j = j &+ state[i] &+ k[i % k.count]
      state.swapAt(i, Int(j))
    }
  }

  mutating func process(_ data: Data) -> Data {
    var output = [UInt8](data)
    var i = self.i
    var j = self.j
    state.withUnsafeMutableBufferPointer { s in
      for index in output.indices {
        i = i &+ 1
        j = j &+ s[Int(i)]
        s.swapAt(Int(i), Int(j))
        output[index] ^= s[Int(s[Int(i)] &+ s[Int(j)])]
      }
    }
    self.i = i
    self.j = j
    return Data(output)
  }

  mutating func discard(_ count: Int) {
    _ = process(Data(count: count))
  }
}
