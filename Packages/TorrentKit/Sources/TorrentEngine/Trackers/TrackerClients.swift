import Foundation
import Network
import Synchronization

enum TrackerEvent: String, Sendable {
  case none = ""
  case started
  case stopped
  case completed

  var udpCode: UInt32 {
    switch self {
    case .none: 0
    case .completed: 1
    case .started: 2
    case .stopped: 3
    }
  }
}

struct AnnounceRequest: Sendable {
  var infoHash: Data
  var peerID: Data
  var port: UInt16
  var uploaded: Int64
  var downloaded: Int64
  var left: Int64
  var event: TrackerEvent
  var numWant: Int
  var key: UInt32
}

struct AnnounceResponse: Sendable {
  var interval: Int
  var minInterval: Int?
  var peers: [PeerAddress]
  var seeders: Int?
  var leechers: Int?
  var warning: String?
}

enum TrackerError: Error, LocalizedError, Sendable {
  case failure(String)
  case invalidResponse
  case timedOut
  case network(String)

  var errorDescription: String? {
    switch self {
    case .failure(let reason): reason
    case .invalidResponse: String(localized: "The tracker sent an invalid response.")
    case .timedOut: String(localized: "The tracker didn’t respond.")
    case .network(let why): why
    }
  }
}

protocol TrackerClient: Sendable {
  func announce(_ request: AnnounceRequest) async throws -> AnnounceResponse
}

// MARK: - HTTP(S)

/// BEP 3 HTTP tracker, with compact peers (BEP 23) and IPv6 peers (BEP 7).
struct HTTPTrackerClient: TrackerClient {
  let url: URL

  static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 30
    configuration.timeoutIntervalForResource = 45
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.httpAdditionalHeaders = ["User-Agent": "SwiftTorrent/1.0", "Accept-Encoding": "gzip"]
    configuration.httpMaximumConnectionsPerHost = 4
    configuration.waitsForConnectivity = false
    return URLSession(configuration: configuration)
  }()

  static func percentEncode(_ data: Data) -> String {
    var out = ""
    for byte in data {
      let c = Character(UnicodeScalar(byte))
      if c.isASCII, c.isLetter || c.isNumber || "-_.~".contains(c) {
        out.append(c)
      } else {
        out += String(format: "%%%02X", byte)
      }
    }
    return out
  }

  func announce(_ request: AnnounceRequest) async throws -> AnnounceResponse {
    var query = [
      "info_hash=\(Self.percentEncode(request.infoHash))",
      "peer_id=\(Self.percentEncode(request.peerID))",
      "port=\(request.port)",
      "uploaded=\(request.uploaded)",
      "downloaded=\(request.downloaded)",
      "left=\(request.left)",
      "compact=1",
      "no_peer_id=1",
      "numwant=\(request.numWant)",
      "key=\(String(format: "%08X", request.key))",
      "supportcrypto=1",
    ]
    if request.event != .none { query.append("event=\(request.event.rawValue)") }
    let separator = url.absoluteString.contains("?") ? "&" : "?"
    guard let full = URL(string: url.absoluteString + separator + query.joined(separator: "&")) else {
      throw TrackerError.invalidResponse
    }
    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await Self.session.data(from: full)
    } catch let error as URLError where error.code == .timedOut {
      throw TrackerError.timedOut
    } catch {
      throw TrackerError.network(error.localizedDescription)
    }
    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
      throw TrackerError.failure("HTTP \(http.statusCode)")
    }
    guard data.count < 2 * 1024 * 1024, let value = try? Bencode.decode(data, limits: .message) else {
      throw TrackerError.invalidResponse
    }
    if let failure = value["failure reason"]?.string { throw TrackerError.failure(failure) }
    var peers: [PeerAddress] = []
    if let compact = value["peers"]?.data {
      peers = PeerAddress.parseCompact(compact)
    } else if let list = value["peers"]?.list {
      peers = list.compactMap { entry in
        guard let ip = entry["ip"]?.string, let port = entry["port"]?.int, (1...65535).contains(port) else { return nil }
        return PeerAddress(host: ip, port: UInt16(port))
      }
    }
    if let v6 = value["peers6"]?.data { peers += PeerAddress.parseCompact6(v6) }
    return AnnounceResponse(
      interval: max(value["interval"]?.int ?? 1800, 60),
      minInterval: value["min interval"]?.int,
      peers: peers.filter(\.isValidPeer),
      seeders: value["complete"]?.int,
      leechers: value["incomplete"]?.int,
      warning: value["warning message"]?.string)
  }
}

// MARK: - UDP

/// BEP 15 UDP tracker protocol over Network.framework.
final class UDPTrackerClient: TrackerClient {
  let host: String
  let port: UInt16
  private let cachedConnectionID = Mutex<(id: UInt64, expires: ContinuousClock.Instant)?>(nil)
  private static let protocolID: UInt64 = 0x417_2710_1980

  init?(url: URL) {
    guard let host = url.host, let port = url.port, (1...65535).contains(port) else { return nil }
    self.host = host
    self.port = UInt16(port)
  }

  func announce(_ request: AnnounceRequest) async throws -> AnnounceResponse {
    let connection = NWConnection(
      host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .udp)
    let mailbox = DatagramMailbox()
    connection.start(queue: DispatchQueue(label: "SwiftTorrent.udp-tracker"))
    Self.pump(connection, into: mailbox)
    defer {
      connection.cancel()
      mailbox.close()
    }

    let connectionID = try await obtainConnectionID(connection, mailbox: mailbox)
    let transaction = UInt32.random(in: .min ... .max)
    var packet = Data()
    packet.appendBE(connectionID)
    packet.appendBE(UInt32(1))
    packet.appendBE(transaction)
    packet.append(request.infoHash)
    packet.append(request.peerID)
    packet.appendBE(UInt64(max(request.downloaded, 0)))
    packet.appendBE(UInt64(max(request.left, 0)))
    packet.appendBE(UInt64(max(request.uploaded, 0)))
    packet.appendBE(request.event.udpCode)
    packet.appendBE(UInt32(0))
    packet.appendBE(request.key)
    packet.appendBE(UInt32(bitPattern: Int32(request.numWant)))
    packet.appendBE(request.port)

    let reply = try await exchange(packet, transaction: transaction, on: connection, mailbox: mailbox)
    guard reply.count >= 20, reply.uint32BE(at: 0) == 1 else { throw TrackerError.invalidResponse }
    let peerData = Data(reply.dropFirst(20))
    let isIPv6: Bool = {
      if case .hostPort(let h, _) = connection.currentPath?.remoteEndpoint, case .ipv6 = h { return true }
      return false
    }()
    let peers = isIPv6 ? PeerAddress.parseCompact6(peerData) : PeerAddress.parseCompact(peerData)
    return AnnounceResponse(
      interval: max(Int(reply.uint32BE(at: 8)), 60), minInterval: nil, peers: peers.filter(\.isValidPeer),
      seeders: Int(reply.uint32BE(at: 16)), leechers: Int(reply.uint32BE(at: 12)), warning: nil)
  }

  /// Continuously receives datagrams into the mailbox until the connection ends.
  private static func pump(_ connection: NWConnection, into mailbox: DatagramMailbox) {
    connection.receiveMessage { data, _, _, error in
      if let data, !data.isEmpty { mailbox.deliver(data) }
      if error == nil, !mailbox.isClosed { pump(connection, into: mailbox) } else { mailbox.close() }
    }
  }

  private func obtainConnectionID(_ connection: NWConnection, mailbox: DatagramMailbox) async throws -> UInt64 {
    if let cached = cachedConnectionID.withLock({ $0 }), cached.expires > .now { return cached.id }
    let transaction = UInt32.random(in: .min ... .max)
    var packet = Data()
    packet.appendBE(Self.protocolID)
    packet.appendBE(UInt32(0))
    packet.appendBE(transaction)
    let reply = try await exchange(packet, transaction: transaction, on: connection, mailbox: mailbox)
    guard reply.count >= 16, reply.uint32BE(at: 0) == 0 else { throw TrackerError.invalidResponse }
    let id = reply.uint64BE(at: 8)
    cachedConnectionID.withLock { $0 = (id, .now + .seconds(55)) }
    return id
  }

  /// Sends a request and waits for the matching reply, retransmitting with backoff.
  private func exchange(
    _ packet: Data, transaction: UInt32, on connection: NWConnection, mailbox: DatagramMailbox
  ) async throws -> Data {
    for attempt in 0..<3 {
      connection.send(content: packet, completion: .idempotent)
      let deadline = ContinuousClock.now + .seconds(4 * (attempt + 1))
      while ContinuousClock.now < deadline {
        guard let data = await mailbox.next(timeout: deadline - .now) else { break }
        guard data.count >= 8, data.uint32BE(at: 4) == transaction else { continue }
        if data.uint32BE(at: 0) == 3 {
          throw TrackerError.failure(String(decoding: data.dropFirst(8), as: UTF8.self))
        }
        return data
      }
      if mailbox.isClosed { break }
    }
    cachedConnectionID.withLock { $0 = nil }
    throw TrackerError.timedOut
  }
}

/// A queue of received datagrams with a timed, cancellation-safe wait.
final class DatagramMailbox: Sendable {
  private struct State {
    var queue: [Data] = []
    var waiter: (id: UInt64, continuation: CheckedContinuation<Data?, Never>)?
    var nextID: UInt64 = 0
    var expiredThrough: UInt64 = 0
    var closed = false
  }
  private let state = Mutex(State())

  var isClosed: Bool { state.withLock { $0.closed } }

  func deliver(_ data: Data) {
    let waiter = state.withLock { s -> CheckedContinuation<Data?, Never>? in
      if let waiter = s.waiter {
        s.waiter = nil
        return waiter.continuation
      }
      if s.queue.count < 64 { s.queue.append(data) }
      return nil
    }
    waiter?.resume(returning: data)
  }

  func close() {
    let waiter = state.withLock { s -> CheckedContinuation<Data?, Never>? in
      s.closed = true
      defer { s.waiter = nil }
      return s.waiter?.continuation
    }
    waiter?.resume(returning: nil)
  }

  func next(timeout: Duration) async -> Data? {
    let id = state.withLock { s -> UInt64 in
      s.nextID += 1
      return s.nextID
    }
    let timer = Task { [weak self] in
      try? await Task.sleep(for: timeout)
      self?.expire(id)
    }
    defer { timer.cancel() }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
        let immediate = state.withLock { s -> Data?? in
          if !s.queue.isEmpty { return .some(s.queue.removeFirst()) }
          if s.closed || id <= s.expiredThrough { return .some(nil) }
          s.waiter = (id, continuation)
          return .none
        }
        if let immediate { continuation.resume(returning: immediate) }
      }
    } onCancel: {
      expire(id)
    }
  }

  private func expire(_ id: UInt64) {
    let waiter = state.withLock { s -> CheckedContinuation<Data?, Never>? in
      s.expiredThrough = max(s.expiredThrough, id)
      guard let w = s.waiter, w.id == id else { return nil }
      s.waiter = nil
      return w.continuation
    }
    waiter?.resume(returning: nil)
  }
}

// MARK: - Tiers

public struct TrackerStatus: Sendable, Hashable, Identifiable, Codable {
  public enum State: String, Sendable, Codable {
    case notContacted, updating, working, failed, disabled
  }
  public var id: String { url }
  public var url: String
  public var tier: Int
  public var state: State = .notContacted
  public var seeders: Int?
  public var leechers: Int?
  public var peersReceived = 0
  public var lastAnnounce: Date?
  public var nextAnnounce: Date?
  public var responseTime: TimeInterval?
  public var message: String?
}

/// Announces one torrent to its trackers following BEP 12 tiers. Every tier is announced in
/// parallel; within a tier, trackers are tried in order and a working tracker moves to the front.
actor TrackerAnnouncer {
  private var tiers: [[String]]
  private var statuses: [String: TrackerStatus] = [:]
  private var clients: [String: any TrackerClient] = [:]
  private var nextAnnounce: [Int: ContinuousClock.Instant] = [:]
  private var failures: [Int: Int] = [:]
  private let key = UInt32.random(in: .min ... .max)

  init(tiers: [[String]]) {
    self.tiers = tiers
    for (index, tier) in tiers.enumerated() {
      for url in tier { statuses[url] = TrackerStatus(url: url, tier: index) }
    }
  }

  var allStatuses: [TrackerStatus] {
    statuses.values.sorted { ($0.tier, tiers[$0.tier].firstIndex(of: $0.url) ?? 0) < ($1.tier, tiers[$1.tier].firstIndex(of: $1.url) ?? 0) }
  }

  var trackerTiers: [[String]] { tiers }

  func add(_ url: String, tier requested: Int? = nil) {
    guard TrackerURL.isSupported(url), statuses[url] == nil else { return }
    let tier = min(requested ?? tiers.count, tiers.count)
    if tier == tiers.count { tiers.append([url]) } else { tiers[tier].append(url) }
    statuses[url] = TrackerStatus(url: url, tier: tier)
    nextAnnounce[tier] = nil
  }

  func remove(_ url: String) {
    statuses[url] = nil
    clients[url] = nil
    for i in tiers.indices { tiers[i].removeAll { $0 == url } }
    let kept = tiers.enumerated().filter { !$0.element.isEmpty }
    tiers = kept.map(\.element)
    for (index, tier) in tiers.enumerated() {
      for url in tier { statuses[url]?.tier = index }
    }
    nextAnnounce.removeAll()
  }

  /// Forces every tier to announce on the next `announceDue` call.
  func reannounce() { nextAnnounce.removeAll() }

  /// Clears failure back-off, for example when the network comes back.
  func resetBackoff() {
    failures.removeAll()
    nextAnnounce.removeAll()
  }

  /// Announces to tiers whose interval has elapsed (or every tier when `event` is set).
  /// Hands over each tier's peers as soon as it answers, so a dead tracker, which can take half a
  /// minute to give up on, doesn't hold back the others.
  func announceDue(
    infoHash: Data, peerID: Data, port: UInt16, uploaded: Int64, downloaded: Int64, left: Int64,
    event: TrackerEvent, numWant: Int, found: @escaping @Sendable ([PeerAddress]) async -> Void = { _ in }
  ) async {
    let now = ContinuousClock.now
    let due = tiers.indices.filter { event != .none || (nextAnnounce[$0] ?? now) <= now }
    guard !due.isEmpty else { return }
    for tier in due { nextAnnounce[tier] = now + .seconds(60) }  // guard against overlapping announces
    let request = AnnounceRequest(
      infoHash: infoHash, peerID: peerID, port: port, uploaded: uploaded, downloaded: downloaded,
      left: left, event: event, numWant: event == .stopped ? 0 : numWant, key: key)
    await withTaskGroup(of: Void.self) { group in
      for tier in due {
        let urls = tiers[tier]
        group.addTask {
          let peers = await self.announce(tier: tier, urls: urls, request: request)
          if !peers.isEmpty { await found(peers) }
        }
      }
    }
  }

  private func client(for url: String) -> (any TrackerClient)? {
    if let existing = clients[url] { return existing }
    guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased() else { return nil }
    let made: (any TrackerClient)? =
      switch scheme {
      case "http", "https": HTTPTrackerClient(url: parsed)
      case "udp": UDPTrackerClient(url: parsed)
      default: nil
      }
    clients[url] = made
    return made
  }

  private func announce(tier: Int, urls: [String], request: AnnounceRequest) async -> [PeerAddress] {
    for url in urls {
      guard statuses[url] != nil, let client = client(for: url) else { continue }
      statuses[url]?.state = .updating
      let started = ContinuousClock.now
      do {
        let response = try await client.announce(request)
        let elapsed = ContinuousClock.now - started
        let interval = request.event == .stopped ? 0 : response.interval
        statuses[url]?.state = .working
        statuses[url]?.seeders = response.seeders
        statuses[url]?.leechers = response.leechers
        statuses[url]?.peersReceived = response.peers.count
        statuses[url]?.lastAnnounce = Date()
        statuses[url]?.nextAnnounce = Date().addingTimeInterval(TimeInterval(interval))
        statuses[url]?.responseTime = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        statuses[url]?.message = response.warning
        failures[tier] = 0
        nextAnnounce[tier] = .now + .seconds(max(interval, response.minInterval ?? 0, 60))
        // BEP 12: move the responsive tracker to the front of its tier.
        if tier < tiers.count, let position = tiers[tier].firstIndex(of: url), position > 0 {
          tiers[tier].remove(at: position)
          tiers[tier].insert(url, at: 0)
        }
        return response.peers
      } catch {
        statuses[url]?.state = .failed
        statuses[url]?.lastAnnounce = Date()
        statuses[url]?.message = error.localizedDescription
      }
    }
    // Every tracker in the tier failed: back off exponentially, up to an hour.
    let count = (failures[tier] ?? 0) + 1
    failures[tier] = count
    let delay = min(60 * (1 << min(count, 6)), 3600)
    nextAnnounce[tier] = .now + .seconds(delay)
    for url in urls { statuses[url]?.nextAnnounce = Date().addingTimeInterval(TimeInterval(delay)) }
    return []
  }

  /// Aggregate swarm size reported by trackers, for the torrent list.
  var swarmCounts: (seeders: Int?, leechers: Int?) {
    let working = statuses.values.filter { $0.state == .working }
    return (working.compactMap(\.seeders).max(), working.compactMap(\.leechers).max())
  }
}
