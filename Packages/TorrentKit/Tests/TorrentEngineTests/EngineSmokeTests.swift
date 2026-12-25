import Foundation
import Testing
@testable import TorrentEngine

@Suite("Wire protocol")
struct WireProtocolTests {
  @Test(arguments: [
    PeerMessage.keepAlive, .choke, .unchoke, .interested, .notInterested, .have(42), .bitfield(Data([0xF0, 0x01])),
    .request(BlockRequest(piece: 3, offset: 16_384, length: 16_384)), .piece(index: 1, begin: 0, block: Data([1, 2, 3])),
    .cancel(BlockRequest(piece: 9, offset: 0, length: 100)), .port(6881), .haveAll, .haveNone,
    .reject(BlockRequest(piece: 1, offset: 2, length: 3)), .allowedFast(7), .extended(id: 3, payload: Data("x".utf8)),
  ])
  func messagesRoundTrip(_ message: PeerMessage) throws {
    let encoded = message.encoded()
    #expect(Int(encoded.uint32BE(at: 0)) == encoded.count - 4)
    #expect(try PeerMessage.decode(encoded.dropFirst(4)) == message)
  }

  @Test func handshakeRoundTrip() throws {
    let ours = Handshake.ours(infoHash: Data(repeating: 7, count: 20), peerID: PeerIdentity.generate(), supportsV2: true)
    let decoded = try Handshake.decode(ours.encoded())
    #expect(decoded == ours)
    #expect(decoded.supportsExtensionProtocol && decoded.supportsFastExtension && decoded.supportsV2)
  }

  @Test func identifiesClients() {
    #expect(PeerIdentity.clientName(for: Data("-qB4630-abcdefghijkl".utf8)) == "qBittorrent 4.6.3")
    #expect(PeerIdentity.clientName(for: PeerIdentity.generate()).hasPrefix("SwiftTorrent"))
  }

  @Test func extensionMessages() throws {
    let handshake = ExtensionHandshake.ours(metadataSize: 31_000, listenPort: 6881, pexEnabled: true, uploadOnly: false)
    let parsed = try ExtensionHandshake(payload: handshake.encoded())
    #expect(parsed.messageIDs["ut_metadata"] == 1)
    #expect(parsed.messageIDs["ut_pex"] == 2)
    #expect(parsed.metadataSize == 31_000)
    #expect(parsed.listenPort == 6881)

    let data = MetadataMessage.data(piece: 1, totalSize: 20_000, payload: Data(repeating: 9, count: 3_616))
    #expect(try MetadataMessage(payload: data.encoded()) == data)

    let pex = PEXMessage(added: [PeerAddress(host: "10.0.0.1", port: 6881)], dropped: [PeerAddress(host: "10.0.0.2", port: 1)])
    let reparsed = try PEXMessage(payload: pex.encoded())
    #expect(reparsed.added == pex.added)
    #expect(reparsed.dropped == pex.dropped)
  }

  @Test func compactPeers() {
    let v4 = PeerAddress(host: "192.168.1.20", port: 51413)
    #expect(PeerAddress.parseCompact(v4.compact!) == [v4])
    let v6 = PeerAddress(host: "2001:db8::1", port: 443)
    #expect(PeerAddress.parseCompact6(v6.compact!) == [v6])
    #expect(!PeerAddress(host: "0.0.0.0", port: 80).isValidPeer)
    #expect(PeerAddress(host: "10.1.2.3", port: 80).isLocalNetwork)
  }
}

@Suite("Encryption primitives")
struct CryptoTests {
  @Test func rc4KnownVector() {
    var rc4 = RC4(key: Data("Key".utf8))
    #expect(rc4.process(Data("Plaintext".utf8)).hexString == "bbf316e8d940af0ad3")
  }

  @Test func montgomeryMatchesSmallModulus() {
    let modulus = MontgomeryModulus(modulus: Data([23]))
    #expect(modulus.power(Data([5]), Data([6])).last == 8)  // 5^6 mod 23 = 8
    let big = MontgomeryModulus(modulus: Data([0x01, 0x00, 0x00, 0x00, 0x0F]))  // 4294967311 (prime)
    // 3^(2^32+14) mod p == 1 (Fermat), and 3^1 == 3.
    #expect(big.power(Data([3]), Data([0x01, 0x00, 0x00, 0x00, 0x0E])) == Data([0, 0, 0, 0, 0, 0, 0, 1]))
    #expect(big.power(Data([3]), Data([1])).last == 3)
  }

  @Test func diffieHellmanAgrees() {
    let a = Data.random(count: 20)
    let b = Data.random(count: 20)
    let ya = MSE.modulus.power(Data([2]), a)
    let yb = MSE.modulus.power(Data([2]), b)
    #expect(ya.count == 96)
    #expect(MSE.modulus.power(yb, a) == MSE.modulus.power(ya, b))
  }
}

@Suite("Priorities")
struct PriorityTests {
  @Test func sharesLimitByWeight() {
    let shares = BandwidthAllocator.allocate(
      limit: 1_500, claims: [.init(weight: 8, demand: .infinity), .init(weight: 4, demand: .infinity), .init(weight: 2, demand: .infinity), .init(weight: 1, demand: .infinity)])
    #expect(shares.map { Int($0) } == [800, 400, 200, 100])
  }

  @Test func redistributesUnusedShare() {
    // The highest-priority transfer can only use 100; the rest flows to the others by weight.
    let shares = BandwidthAllocator.allocate(
      limit: 1_000, claims: [.init(weight: 8, demand: 100), .init(weight: 2, demand: .infinity), .init(weight: 1, demand: .infinity)])
    #expect(Int(shares[0]) == 100)
    #expect(Int(shares[1]) == 600)
    #expect(Int(shares[2]) == 300)
  }

  @Test func idleTransfersGetNothing() {
    let shares = BandwidthAllocator.allocate(limit: 1_000, claims: [.init(weight: 8, demand: 0), .init(weight: 1, demand: .infinity)])
    #expect(Int(shares[0]) == 0)
    #expect(Int(shares[1]) == 1_000)
  }

  @Test func highestFilePriorityIsRequestedFirst() {
    var picker = PiecePicker(pieceCount: 6, pieceLength: 16_384, lastPieceLength: 16_384)
    picker.setPriorities([4, 4, 1, 6, 7, 0])
    let order = (0..<5).compactMap { _ -> Int? in
      let piece = picker.nextRequests(for: 1, peerHas: Bitfield(count: 6, allSet: true), limit: 1).first?.piece
      if let piece { _ = picker.received(BlockRequest(piece: piece, offset: 0, length: 16_384), from: 1); picker.markVerified(piece) }
      return piece
    }
    #expect(order.prefix(2) == [4, 3])  // Highest, then High
    #expect(order.last == 2)  // Low last; the skipped piece is never requested
  }
}
