import Foundation
import Network
import Synchronization
import Testing
@testable import TorrentEngine

/// Transfers start as soon as anyone answers, however many trackers and people don't.
@Suite("Peer discovery", .timeLimit(.minutes(1)))
struct PeerDiscoveryTests {
  /// A UDP tracker on this Mac that knows one person, or one that never answers.
  private static func tracker(answers: Bool) throws -> (socket: UDPSocket, url: String) {
    let port = UInt16.random(in: 20000...39999)
    let shared = Shared<UDPSocket?>(nil)
    let socket = try UDPSocket(port: port, queue: DispatchQueue(label: "tracker")) { data, from in
      guard answers, data.count >= 16 else { return }
      var reply = Data()
      if data.count == 16 {
        reply.appendBE(UInt32(0))
        reply.append(data.dropFirst(12))
        reply.appendBE(UInt64(42))
      } else {
        reply.appendBE(UInt32(1))
        reply.append(data.dropFirst(12).prefix(4))
        for value: UInt32 in [1800, 0, 1] { reply.appendBE(value) }
        reply.append(contentsOf: [93, 184, 216, 34, 0x1A, 0xE1])
      }
      shared.value.withLock { $0 }?.send(reply, to: from)
    }
    shared.value.withLock { $0 = socket }
    return (socket, "udp://127.0.0.1:\(port)/announce")
  }

  private final class Shared<Value: Sendable>: Sendable {
    let value: Mutex<Value>
    init(_ value: Value) { self.value = Mutex(value) }
  }

  @Test func aSilentTrackerDoesNotHoldBackTheOthers() async throws {
    let silent = try Self.tracker(answers: false)
    let working = try Self.tracker(answers: true)
    defer {
      silent.socket.close()
      working.socket.close()
    }
    let announcer = TrackerAnnouncer(tiers: [[silent.url], [working.url]])
    let (found, continuation) = AsyncStream<[PeerAddress]>.makeStream()
    let start = ContinuousClock.now
    let announcing = Task {
      await announcer.announceDue(
        infoHash: Data(count: 20), peerID: Data(count: 20), port: 6881, uploaded: 0, downloaded: 0, left: 1,
        event: .started, numWant: 50
      ) { continuation.yield($0) }
    }
    defer { announcing.cancel() }
    let peers = await found.first { _ in true }
    #expect(peers == [PeerAddress(host: "93.184.216.34", port: 6881)])
    #expect(ContinuousClock.now - start < .seconds(3))
  }

  @Test func someoneWhoNeverSpeaksIsLetGo() async throws {
    let listener = try NWListener(using: .tcp)
    let connections = Shared<[NWConnection]>([])
    listener.newConnectionHandler = { connection in
      connection.start(queue: .global())
      connections.value.withLock { $0.append(connection) }
    }
    let (ready, continuation) = AsyncStream<UInt16>.makeStream()
    listener.stateUpdateHandler = { [weak listener] in if case .ready = $0, let port = listener?.port { continuation.yield(port.rawValue) } }
    listener.start(queue: .global())
    defer { listener.cancel() }
    let port = try #require(await ready.first { _ in true })

    let channel = TCPChannel(to: PeerAddress(host: "127.0.0.1", port: port))
    try await channel.open()
    let start = ContinuousClock.now
    let limit = channel.closeAfter(.milliseconds(300))
    defer { limit.cancel() }
    await #expect(throws: (any Error).self) { try await channel.receive(exactly: 1) }
    #expect(ContinuousClock.now - start < .seconds(3))
  }
}
