import Darwin
import Foundation
import OSLog

/// A Mainline DHT node (BEP 5): finds peers for info hashes without trackers, and answers
/// other nodes' queries so the network stays healthy.
actor DHTNode {
  struct Node: Sendable, Hashable {
    var id: Data
    var address: PeerAddress
    var lastSeen: ContinuousClock.Instant
    var failures = 0

    static func == (a: Node, b: Node) -> Bool { a.id == b.id && a.address == b.address }
    func hash(into hasher: inout Hasher) {
      hasher.combine(id)
      hasher.combine(address)
    }
  }

  private struct Pending {
    var continuation: CheckedContinuation<BencodeValue?, Never>
    var address: PeerAddress
  }

  static let bootstrapHosts: [(String, UInt16)] = [
    ("router.bittorrent.com", 6881), ("dht.transmissionbt.com", 6881),
    ("router.utorrent.com", 6881), ("dht.libtorrent.org", 25401),
  ]
  private static let k = 8
  /// How many nodes to ask at once.
  private static let alpha = 8

  let nodeID: Data
  private var socket: UDPSocket?
  private var buckets: [[Node]] = Array(repeating: [], count: 160)
  private var pending: [Data: Pending] = [:]
  private var transactionCounter: UInt16 = 0
  private var storedPeers: [Data: [PeerAddress: ContinuousClock.Instant]] = [:]
  private var secret = Data.random(count: 16)
  private var previousSecret = Data.random(count: 16)
  private var secretRotated = ContinuousClock.now
  private var maintenance: Task<Void, Never>?
  private let logger = Logger(subsystem: "SwiftTorrent", category: "DHT")
  private(set) var isRunning = false

  init(nodeID: Data? = nil) {
    self.nodeID = nodeID ?? Data.random(count: 20)
  }

  var nodeCount: Int { buckets.reduce(0) { $0 + $1.count } }

  /// Known nodes, for saving and restoring the routing table across launches.
  func exportNodes() -> [PeerAddress] {
    buckets.flatMap { $0 }.filter { $0.failures == 0 }.map(\.address)
  }

  func start(port: UInt16, knownNodes: [PeerAddress]) {
    guard socket == nil else { return }
    do {
      socket = try UDPSocket(port: port, queue: DispatchQueue(label: "SwiftTorrent.dht")) { [weak self] data, from in
        guard let self else { return }
        Task { await self.receive(data, from: from) }
      }
      isRunning = true
    } catch {
      logger.error("DHT could not bind UDP port \(port): \(String(describing: error))")
      return
    }
    maintenance = Task { [weak self] in
      await self?.bootstrap(extra: knownNodes)
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(300))
        guard let self else { return }
        await self.rotateSecretIfNeeded()
        if await self.nodeCount < 30 { await self.bootstrap(extra: []) }
        await self.expireStoredPeers()
      }
    }
  }

  func stop() {
    maintenance?.cancel()
    maintenance = nil
    socket?.close()
    socket = nil
    isRunning = false
    for (_, p) in pending { p.continuation.resume(returning: nil) }
    pending.removeAll()
  }

  // MARK: Lookups

  private func bootstrap(extra: [PeerAddress]) async {
    var seeds = extra
    seeds += await withTaskGroup(of: [PeerAddress].self) { group in
      for (host, port) in Self.bootstrapHosts {
        group.addTask { await Self.resolveIPv4(host).map { PeerAddress(host: $0, port: port) } }
      }
      return await group.reduce(into: []) { $0 += $1 }
    }
    await lookup(target: nodeID, method: "find_node", seeds: seeds, announcePort: nil, infoHash: nil) { _ in }
  }

  /// Finds peers for an info hash, optionally announcing that we have it. Hands them over as they're
  /// found: a whole search can take most of a minute.
  func getPeers(infoHash: Data, announcePort: UInt16?, found: @Sendable ([PeerAddress]) async -> Void) async {
    guard socket != nil else { return }
    if nodeCount == 0 { await bootstrap(extra: []) }
    await lookup(
      target: infoHash, method: "get_peers", seeds: [], announcePort: announcePort, infoHash: infoHash, found: found)
  }

  /// What a search has learned so far.
  private struct Search {
    let target: Data
    /// Known nodes that weren't asked yet, by address. Those without an ID, to start from, go last.
    var waiting: [PeerAddress: Data] = [:]
    var asked = Set<PeerAddress>()
    var answers: [(distance: Data, address: PeerAddress, token: Data?)] = []
    var peers = Set<PeerAddress>()

    mutating func add(_ address: PeerAddress, id: Data?) {
      guard !asked.contains(address), waiting[address] == nil else { return }
      waiting[address] = id.map { DHTNode.xor($0, target) } ?? Data(repeating: 0xFF, count: 20)
    }

    mutating func answered(_ address: PeerAddress, id: Data, token: Data?) {
      answers.append((DHTNode.xor(id, target), address, token))
      answers.sort { $0.distance.lexicographicallyPrecedes($1.distance) }
    }

    /// The closest node to ask next, or nil once the closest known nodes have all answered.
    mutating func next() -> PeerAddress? {
      guard asked.count < 100, peers.count < 300,
        let closest = waiting.min(by: { $0.value.lexicographicallyPrecedes($1.value) }),
        answers.count < k || closest.value.lexicographicallyPrecedes(answers[k - 1].distance)
      else { return nil }
      waiting[closest.key] = nil
      asked.insert(closest.key)
      return closest.key
    }
  }

  private func lookup(
    target: Data, method: String, seeds: [PeerAddress], announcePort: UInt16?, infoHash: Data?,
    found: @Sendable ([PeerAddress]) async -> Void
  ) async {
    var start = Search(target: target)
    for node in closestNodes(to: target, count: 16) { start.add(node.address, id: node.id) }
    for address in seeds { start.add(address, id: nil) }
    let arguments: [Data: BencodeValue] =
      method == "get_peers" ? [Data("info_hash".utf8): .bytes(target)] : [Data("target".utf8): .bytes(target)]

    // A new question goes out whenever an answer arrives, rather than waiting for the slowest.
    let answers = await withTaskGroup(of: (PeerAddress, BencodeValue?).self) { [start] group in
      var search = start
      var pending = 0
      while true {
        while pending < Self.alpha, let address = search.next() {
          pending += 1
          group.addTask { (address, await self.query(address, method, arguments)) }
        }
        guard let (address, reply) = await group.next() else { break }
        pending -= 1
        guard let reply, let id = reply["id"]?.data, id.count == 20 else { continue }
        search.answered(address, id: id, token: reply["token"]?.data)
        for node in Self.parseNodes(reply["nodes"]?.data ?? Data()) { search.add(node.address, id: node.id) }
        var new: [PeerAddress] = []
        for value in reply["values"]?.list ?? [] {
          guard let data = value.data else { continue }
          for peer in PeerAddress.parseCompact(data) where peer.isValidPeer && search.peers.insert(peer).inserted { new.append(peer) }
        }
        if !new.isEmpty { await found(new) }
      }
      return search.answers
    }

    if let announcePort, let infoHash {
      for node in answers.filter({ $0.token != nil }).prefix(Self.k) {
        let args: [Data: BencodeValue] = [
          Data("info_hash".utf8): .bytes(infoHash), Data("port".utf8): .int(Int(announcePort)),
          Data("token".utf8): .bytes(node.token!), Data("implied_port".utf8): 0,
        ]
        Task { _ = await self.query(node.address, "announce_peer", args) }
      }
    }
  }

  // MARK: Messaging

  private func nextTransactionID() -> Data {
    transactionCounter &+= 1
    return Data([UInt8(transactionCounter >> 8), UInt8(transactionCounter & 0xFF)])
  }

  private func query(_ address: PeerAddress, _ method: String, _ arguments: [Data: BencodeValue]) async -> BencodeValue? {
    guard let socket, address.isValidPeer, !address.isIPv6 else { return nil }
    let transaction = nextTransactionID()
    var args = arguments
    args[Data("id".utf8)] = .bytes(nodeID)
    let message: BencodeValue = [
      "t": .bytes(transaction), "y": "q", "q": .string(method), "a": .dictionary(args), "v": "ST10",
    ]
    let reply = await withCheckedContinuation { (continuation: CheckedContinuation<BencodeValue?, Never>) in
      pending[transaction] = Pending(continuation: continuation, address: address)
      socket.send(Bencode.encode(message), to: address)
      Task { [weak self] in
        try? await Task.sleep(for: .seconds(3))
        await self?.timeOut(transaction)
      }
    }
    if reply == nil { markFailure(address) }
    return reply
  }

  private func timeOut(_ transaction: Data) {
    pending.removeValue(forKey: transaction)?.continuation.resume(returning: nil)
  }

  private func receive(_ data: Data, from address: PeerAddress) {
    guard data.count < 4096, let message = try? Bencode.decode(data, limits: .message),
      let transaction = message["t"]?.data, let type = message["y"]?.string
    else { return }
    switch type {
    case "r":
      guard let pendingQuery = pending[transaction], pendingQuery.address.host == address.host else { return }
      pending[transaction] = nil
      let reply = message["r"]
      if let id = reply?["id"]?.data, id.count == 20 { touch(id: id, address: address) }
      pendingQuery.continuation.resume(returning: reply)
    case "e":
      pending.removeValue(forKey: transaction)?.continuation.resume(returning: nil)
    case "q":
      handleQuery(message, transaction: transaction, from: address)
    default:
      break
    }
  }

  private func handleQuery(_ message: BencodeValue, transaction: Data, from address: PeerAddress) {
    guard let method = message["q"]?.string, let args = message["a"], let id = args["id"]?.data, id.count == 20 else {
      return
    }
    touch(id: id, address: address)
    var reply: [Data: BencodeValue] = [Data("id".utf8): .bytes(nodeID)]
    switch method {
    case "ping":
      break
    case "find_node":
      guard let target = args["target"]?.data, target.count == 20 else { return sendError(transaction, address, 203) }
      reply[Data("nodes".utf8)] = .bytes(compactNodes(closestNodes(to: target, count: Self.k)))
    case "get_peers":
      guard let infoHash = args["info_hash"]?.data, infoHash.count == 20 else { return sendError(transaction, address, 203) }
      reply[Data("token".utf8)] = .bytes(token(for: address.host, secret: secret))
      if let stored = storedPeers[infoHash], !stored.isEmpty {
        reply[Data("values".utf8)] = .list(stored.keys.prefix(50).compactMap { $0.compact.map(BencodeValue.bytes) })
      } else {
        reply[Data("nodes".utf8)] = .bytes(compactNodes(closestNodes(to: infoHash, count: Self.k)))
      }
    case "announce_peer":
      guard let infoHash = args["info_hash"]?.data, infoHash.count == 20, let token = args["token"]?.data,
        token == self.token(for: address.host, secret: secret) || token == self.token(for: address.host, secret: previousSecret)
      else { return sendError(transaction, address, 203) }
      let implied = args["implied_port"]?.integer == 1
      let port = implied ? Int(address.port) : (args["port"]?.int ?? 0)
      guard (1...65535).contains(port) else { return sendError(transaction, address, 203) }
      if storedPeers.count < 2000 || storedPeers[infoHash] != nil {
        var peers = storedPeers[infoHash] ?? [:]
        if peers.count < 200 { peers[PeerAddress(host: address.host, port: UInt16(port))] = .now }
        storedPeers[infoHash] = peers
      }
    default:
      return sendError(transaction, address, 204)
    }
    let response: BencodeValue = ["t": .bytes(transaction), "y": "r", "r": .dictionary(reply)]
    socket?.send(Bencode.encode(response), to: address)
  }

  private func sendError(_ transaction: Data, _ address: PeerAddress, _ code: Int) {
    let message: BencodeValue = ["t": .bytes(transaction), "y": "e", "e": [.int(code), "Protocol Error"]]
    socket?.send(Bencode.encode(message), to: address)
  }

  // MARK: Routing table

  private func bucketIndex(for id: Data) -> Int {
    let distance = Self.xor(id, nodeID)
    var prefix = 0
    for byte in distance {
      if byte == 0 { prefix += 8; continue }
      prefix += byte.leadingZeroBitCount
      break
    }
    return min(prefix, 159)
  }

  private func touch(id: Data, address: PeerAddress) {
    guard id != nodeID, address.isValidPeer, !address.isIPv6 else { return }
    let index = bucketIndex(for: id)
    if let existing = buckets[index].firstIndex(where: { $0.id == id }) {
      buckets[index][existing].lastSeen = .now
      buckets[index][existing].failures = 0
      buckets[index][existing].address = address
      return
    }
    let node = Node(id: id, address: address, lastSeen: .now)
    if buckets[index].count < Self.k {
      buckets[index].append(node)
    } else if let bad = buckets[index].firstIndex(where: { $0.failures >= 2 }) {
      buckets[index][bad] = node
    }
  }

  private func markFailure(_ address: PeerAddress) {
    for b in buckets.indices {
      if let i = buckets[b].firstIndex(where: { $0.address == address }) {
        buckets[b][i].failures += 1
        if buckets[b][i].failures >= 4 { buckets[b].remove(at: i) }
        return
      }
    }
  }

  private func closestNodes(to target: Data, count: Int) -> [Node] {
    buckets.flatMap { $0 }
      .filter { $0.failures < 2 }
      .sorted { Self.xor($0.id, target).lexicographicallyPrecedes(Self.xor($1.id, target)) }
      .prefix(count)
      .map { $0 }
  }

  private func compactNodes(_ nodes: [Node]) -> Data {
    nodes.reduce(into: Data()) { data, node in
      guard let compact = node.address.compact, compact.count == 6 else { return }
      data.append(node.id)
      data.append(compact)
    }
  }

  private func token(for host: String, secret: Data) -> Data {
    Hashing.sha1(Data(host.utf8) + secret).prefix(8)
  }

  private func rotateSecretIfNeeded() {
    guard ContinuousClock.now - secretRotated > .seconds(300) else { return }
    previousSecret = secret
    secret = Data.random(count: 16)
    secretRotated = .now
  }

  private func expireStoredPeers() {
    let cutoff = ContinuousClock.now - .seconds(1800)
    for (hash, peers) in storedPeers {
      let fresh = peers.filter { $0.value > cutoff }
      storedPeers[hash] = fresh.isEmpty ? nil : fresh
    }
  }

  // MARK: Helpers

  static func xor(_ a: Data, _ b: Data) -> Data { Data(zip(a, b).map { $0 ^ $1 }) }

  static func parseNodes(_ data: Data) -> [(id: Data, address: PeerAddress)] {
    var nodes: [(Data, PeerAddress)] = []
    var offset = data.startIndex
    while offset + 26 <= data.endIndex {
      let id = data[offset..<(offset + 20)]
      if let address = PeerAddress.parseCompact(data[(offset + 20)..<(offset + 26)]).first, address.isValidPeer {
        nodes.append((Data(id), address))
      }
      offset += 26
    }
    return nodes
  }

  static func resolveIPv4(_ host: String) async -> [String] {
    await Task.detached(priority: .utility) {
      var hints = addrinfo()
      hints.ai_family = AF_INET
      hints.ai_socktype = SOCK_DGRAM
      var result: UnsafeMutablePointer<addrinfo>?
      guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return [] }
      defer { freeaddrinfo(result) }
      var addresses: [String] = []
      var cursor: UnsafeMutablePointer<addrinfo>? = first
      while let info = cursor {
        if let raw = info.pointee.ai_addr, info.pointee.ai_family == AF_INET {
          let ip = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
          addresses.append("\(ip >> 24).\(ip >> 16 & 0xFF).\(ip >> 8 & 0xFF).\(ip & 0xFF)")
        }
        cursor = info.pointee.ai_next
      }
      return Array(Set(addresses))
    }.value
  }
}
