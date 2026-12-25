import Foundation
import Synchronization

/// Limits the total number of peer connections across the session.
final class ConnectionBudget: Sendable {
  private let state: Mutex<(used: Int, limit: Int)>

  init(limit: Int) { state = Mutex((0, limit)) }

  func setLimit(_ limit: Int) { state.withLock { $0.limit = max(limit, 1) } }

  func reserve() -> Bool {
    state.withLock { s in
      guard s.used < s.limit else { return false }
      s.used += 1
      return true
    }
  }

  func release() { state.withLock { $0.used = max($0.used - 1, 0) } }
  var used: Int { state.withLock { $0.used } }
}

/// Serializes writes to one peer so messages always leave in the order they were queued.
final class PeerOutbox: Sendable {
  private let continuation: AsyncStream<Data>.Continuation
  private let task: Task<Void, Never>

  init(transport: PeerTransport, onFailure: @escaping @Sendable () -> Void) {
    let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
    self.continuation = continuation
    task = Task.detached(priority: .utility) {
      for await data in stream {
        do {
          try await transport.write(data)
        } catch {
          onFailure()
          return
        }
      }
    }
  }

  func send(_ message: PeerMessage) { continuation.yield(message.encoded()) }

  /// Queues bytes that are not a length-prefixed message (the handshake).
  func sendRaw(_ data: Data) { continuation.yield(data) }

  func close() {
    continuation.finish()
    task.cancel()
  }
}

/// Per-connection protocol state. Owned and mutated only by its `TorrentController` actor.
final class PeerSession {
  let key: PeerKey
  let transport: PeerTransport
  let outbox: PeerOutbox
  let address: PeerAddress
  let isIncoming: Bool
  let source: PeerSource
  let peerID: Data
  let handshake: Handshake
  let connectedAt = Date()
  var client: String
  var extensions: ExtensionHandshake?
  var bitfield: Bitfield?
  var pendingBitfield: Data?
  var pendingHaveAll: Bool?
  var pendingHaves: [Int] = []

  var amChoking = true
  var amInterested = false
  var peerChoking = true
  var peerInterested = false
  var snubbed = false

  var outstanding: [BlockRequest: ContinuousClock.Instant] = [:]
  var uploadQueue: [BlockRequest] = []
  var isUploading = false
  var downloadMeter = SpeedMeter()
  var uploadMeter = SpeedMeter()
  var downloaded: Int64 = 0
  var uploaded: Int64 = 0
  var lastReceived = ContinuousClock.now
  var lastSent = ContinuousClock.now
  var lastPiece = ContinuousClock.now
  var hashFailures = 0
  var metadataRequests: [Int: ContinuousClock.Instant] = [:]
  var pexSent: Set<PeerAddress> = []
  var readTask: Task<Void, Never>?

  init(key: PeerKey, transport: PeerTransport, address: PeerAddress, isIncoming: Bool, source: PeerSource, handshake: Handshake)
  {
    self.key = key
    self.transport = transport
    self.address = address
    self.isIncoming = isIncoming
    self.source = source
    self.handshake = handshake
    peerID = handshake.peerID
    client = PeerIdentity.clientName(for: handshake.peerID)
    outbox = PeerOutbox(transport: transport, onFailure: {})
  }

  var supportsFast: Bool { handshake.supportsFastExtension }
  var isSeed: Bool { bitfield?.isComplete ?? (pendingHaveAll == true) }

  /// The address other peers can reach this peer at (for PEX).
  var connectableAddress: PeerAddress? {
    if !isIncoming { return address }
    guard let port = extensions?.listenPort else { return nil }
    return PeerAddress(host: address.host, port: port)
  }

  /// How many requests to keep in flight: enough to cover ~3 seconds at the current rate.
  func requestQueueDepth() -> Int {
    var meter = downloadMeter
    let rate = meter.rate()
    let byRate = Int(rate * 3 / Double(PiecePicker.blockSize)) + 4
    let limit = extensions?.requestQueueLength ?? 250
    return min(max(byRate, snubbed ? 1 : 8), limit, 500)
  }

  func send(_ message: PeerMessage) {
    lastSent = .now
    outbox.send(message)
  }

  func close() {
    readTask?.cancel()
    outbox.close()
    transport.close()
  }
}
