import Foundation
import Network
import Synchronization

/// A peer byte stream, optionally RC4-encrypted after a Message Stream Encryption handshake.
///
/// Reads come from a single task (the peer's read loop). Writes may come from several tasks,
/// so encryption and submission to the connection happen under one lock to keep the cipher
/// stream in the same order as the bytes on the wire.
final class PeerTransport: Sendable {
  let channel: TCPChannel
  let isEncrypted: Bool
  private let readState: Mutex<ReadState>
  private let writeCipher: Mutex<RC4?>

  private struct ReadState {
    var cipher: RC4?
    /// Bytes received from the wire but not yet consumed (still enciphered).
    var raw = Data()
    /// Bytes already deciphered (for example, the initial payload of an MSE handshake).
    var plain = Data()
  }

  init(channel: TCPChannel, encryptor: RC4? = nil, decryptor: RC4? = nil, raw: Data = Data(), plain: Data = Data()) {
    self.channel = channel
    isEncrypted = encryptor != nil
    readState = Mutex(ReadState(cipher: decryptor, raw: raw, plain: plain))
    writeCipher = Mutex(encryptor)
  }

  var remoteAddress: PeerAddress? { channel.remoteAddress }

  func read(exactly count: Int) async throws -> Data {
    guard count > 0 else { return Data() }
    var output = readState.withLock { state -> Data in
      var out = Data()
      if !state.plain.isEmpty {
        let take = min(count, state.plain.count)
        out.append(state.plain.prefix(take))
        state.plain.removeFirst(take)
      }
      if out.count < count, !state.raw.isEmpty {
        let take = min(count - out.count, state.raw.count)
        let chunk = Data(state.raw.prefix(take))
        state.raw.removeFirst(take)
        out.append(state.cipher.map { var c = $0; let d = c.process(chunk); state.cipher = c; return d } ?? chunk)
      }
      return out
    }
    if output.count < count {
      let received = try await channel.receive(exactly: count - output.count)
      let deciphered = readState.withLock { state -> Data in
        guard var cipher = state.cipher else { return received }
        let d = cipher.process(received)
        state.cipher = cipher
        return d
      }
      output.append(deciphered)
    }
    return output
  }

  func write(_ data: Data) async throws {
    let connection = channel.connection
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      writeCipher.withLock { cipher in
        var payload = data
        if var c = cipher {
          payload = c.process(data)
          cipher = c
        }
        connection.send(
          content: payload,
          completion: .contentProcessed { error in
            if let error {
              continuation.resume(throwing: ChannelError.refused(error.localizedDescription))
            } else {
              continuation.resume()
            }
          })
      }
    }
  }

  func close() { channel.close() }
}

/// Message Stream Encryption (the "Vuze/µTorrent" obfuscation protocol).
enum MSE {
  static let prime = Data(
    hexString:
      "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A63A36210000000000090563"
  )!
  static let modulus = MontgomeryModulus(modulus: prime)
  static let verificationConstant = Data(count: 8)
  static let maxPad = 512

  struct CryptoMethods: OptionSet, Sendable {
    let rawValue: UInt32
    static let plaintext = CryptoMethods(rawValue: 0x01)
    static let rc4 = CryptoMethods(rawValue: 0x02)
  }

  private static func keyPair() -> (privateKey: Data, publicKey: Data) {
    let privateKey = Data.random(count: 20)
    let publicKey = modulus.power(Data([2]), privateKey)
    return (privateKey, publicKey)
  }

  private static func sha1(_ parts: Data...) -> Data { Hashing.sha1(parts.reduce(Data(), +)) }

  private static func cipher(_ label: String, secret: Data, skey: Data) -> RC4 {
    var rc4 = RC4(key: sha1(Data(label.utf8), secret, skey))
    rc4.discard(1024)
    return rc4
  }

  private static func xor(_ a: Data, _ b: Data) -> Data { Data(zip(a, b).map { $0 ^ $1 }) }

  /// Reads until `pattern` appears within `limit` bytes. Returns any bytes after the pattern.
  private static func synchronize(on pattern: Data, channel: TCPChannel, initial: Data, limit: Int) async throws -> Data {
    var buffer = initial
    while true {
      if let range = buffer.range(of: pattern) {
        return Data(buffer[range.upperBound...])
      }
      guard buffer.count < limit + pattern.count else { throw ChannelError.protocolViolation("MSE sync not found") }
      buffer.append(try await channel.receive(upTo: 1024))
    }
  }

  /// Outgoing handshake. `initialPayload` (our BitTorrent handshake) rides along encrypted.
  static func initiate(
    channel: TCPChannel, skey: Data, initialPayload: Data, allowPlaintext: Bool
  ) async throws -> PeerTransport {
    let (xa, ya) = keyPair()
    try await channel.send(ya + Data.random(count: Int.random(in: 0...64)))
    let yb = try await channel.receive(exactly: 96)
    let secret = modulus.power(yb, xa)

    var encryptor = cipher("keyA", secret: secret, skey: skey)
    var decryptor = cipher("keyB", secret: secret, skey: skey)
    let provide: CryptoMethods = allowPlaintext ? [.rc4, .plaintext] : [.rc4]

    var plain = verificationConstant
    plain.appendBE(provide.rawValue)
    plain.appendBE(UInt16(0))  // len(PadC)
    plain.appendBE(UInt16(initialPayload.count))
    plain.append(initialPayload)
    let message = sha1(Data("req1".utf8), secret)
      + xor(sha1(Data("req2".utf8), skey), sha1(Data("req3".utf8), secret))
      + encryptor.process(plain)
    try await channel.send(message)

    // Find ENCRYPT(VC) in the responder's stream, after its random padding.
    var probe = decryptor
    let encryptedVC = probe.process(verificationConstant)
    let afterVC = try await synchronize(on: encryptedVC, channel: channel, initial: Data(), limit: maxPad)
    _ = decryptor.process(verificationConstant)

    var pending = afterVC
    func take(_ count: Int) async throws -> Data {
      while pending.count < count { pending.append(try await channel.receive(upTo: 4096)) }
      let chunk = Data(pending.prefix(count))
      pending.removeFirst(count)
      return decryptor.process(chunk)
    }
    let select = CryptoMethods(rawValue: try await take(4).uint32BE(at: 0))
    let padLength = Int(try await take(2).uint16BE(at: 0))
    guard padLength <= maxPad else { throw ChannelError.protocolViolation("MSE pad too long") }
    _ = try await take(padLength)

    if select == .rc4 {
      return PeerTransport(channel: channel, encryptor: encryptor, decryptor: decryptor, raw: pending)
    }
    guard select == .plaintext, allowPlaintext else { throw ChannelError.protocolViolation("MSE method rejected") }
    return PeerTransport(channel: channel, raw: pending)
  }

  /// Incoming handshake. `firstBytes` were already read while detecting the protocol.
  /// `lookup` maps SHA1("req2", SKEY) to the torrent's SKEY (its 20-byte info hash).
  static func respond(
    channel: TCPChannel, firstBytes: Data, allowPlaintext: Bool,
    lookup: @Sendable (Data) -> Data?
  ) async throws -> (transport: PeerTransport, skey: Data) {
    var ya = firstBytes
    if ya.count < 96 { ya.append(try await channel.receive(exactly: 96 - ya.count)) }
    let (xb, yb) = keyPair()
    try await channel.send(yb + Data.random(count: Int.random(in: 0...64)))
    let secret = modulus.power(ya.prefix(96), xb)

    let req1 = sha1(Data("req1".utf8), secret)
    var pending = try await synchronize(on: req1, channel: channel, initial: Data(ya.dropFirst(96)), limit: maxPad)
    while pending.count < 20 { pending.append(try await channel.receive(upTo: 4096)) }
    let obfuscated = Data(pending.prefix(20))
    pending.removeFirst(20)
    let req2 = xor(obfuscated, sha1(Data("req3".utf8), secret))
    guard let skey = lookup(req2) else { throw ChannelError.protocolViolation("MSE unknown torrent") }

    var decryptor = cipher("keyA", secret: secret, skey: skey)
    var encryptor = cipher("keyB", secret: secret, skey: skey)
    func take(_ count: Int) async throws -> Data {
      while pending.count < count { pending.append(try await channel.receive(upTo: 4096)) }
      let chunk = Data(pending.prefix(count))
      pending.removeFirst(count)
      return decryptor.process(chunk)
    }
    guard try await take(8) == verificationConstant else { throw ChannelError.protocolViolation("MSE bad VC") }
    let provide = CryptoMethods(rawValue: try await take(4).uint32BE(at: 0))
    let padC = Int(try await take(2).uint16BE(at: 0))
    guard padC <= maxPad else { throw ChannelError.protocolViolation("MSE pad too long") }
    _ = try await take(padC)
    let iaLength = Int(try await take(2).uint16BE(at: 0))
    guard iaLength <= 4096 else { throw ChannelError.protocolViolation("MSE IA too long") }
    let initialPayload = try await take(iaLength)

    let select: CryptoMethods
    if provide.contains(.rc4) {
      select = .rc4
    } else if provide.contains(.plaintext), allowPlaintext {
      select = .plaintext
    } else {
      throw ChannelError.protocolViolation("MSE no common method")
    }
    var reply = verificationConstant
    reply.appendBE(select.rawValue)
    reply.appendBE(UInt16(0))
    try await channel.send(encryptor.process(reply))

    if select == .rc4 {
      return (PeerTransport(channel: channel, encryptor: encryptor, decryptor: decryptor, raw: pending, plain: initialPayload), skey)
    }
    return (PeerTransport(channel: channel, raw: pending, plain: initialPayload), skey)
  }
}
