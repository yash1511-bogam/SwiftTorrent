import Foundation
import OSLog

/// What a torrent needs from its session.
struct TorrentEnvironment: Sendable {
  var peerID: Data
  var globalDownload: RateLimiter
  var globalUpload: RateLimiter
  var connections: ConnectionBudget
  var dht: DHTNode?
  var listenPort: @Sendable () -> UInt16
  var isNetworkAvailable: @Sendable () -> Bool
  var configuration: @Sendable () -> SessionConfiguration
  var emit: @Sendable (SessionEvent) -> Void
  var stateChanged: @Sendable () -> Void
  var persist: @Sendable (TorrentID, Data?, Data?, ResumeState) async -> Void
  /// Finds the place a torrent's files go to, if they aren't saved on this Mac.
  var destination: @Sendable (String) -> TorrentDestinationResult
}

/// Whether a torrent's destination can be used.
public enum TorrentDestinationResult: Sendable {
  case ready(any TorrentDestination, isTemporary: @Sendable (any Error) -> Bool)
  case unavailable(message: String)
}

/// Drives one torrent: peers, piece selection, verification, uploads and announces.
///
/// Every piece of mutable state lives on this actor. Network reads and disk I/O happen off
/// the actor and hop back in with results, so one slow peer or disk never blocks the others.
actor TorrentController {
  let id: TorrentID
  let infoHashes: InfoHashes
  private(set) var info: TorrentInfo?
  private var metainfoData: Data?
  private var trackersFromMetainfo: Metainfo?
  private(set) var resume: ResumeState
  private let environment: TorrentEnvironment
  private let logger: Logger

  private var storage: (any TorrentStorage)?
  /// The same as `storage` for a torrent whose files go straight to a destination.
  private var stream: StreamingStorage?
  private var streamRetry: Task<Void, Never>?
  private var streamFailures = 0
  private var streamNotice: String?
  /// Counts the pieces handed to `stream`, to notice when an answer from it is out of date.
  private var acceptedPieces = 0
  private var picker: PiecePicker?
  private var filePriorities: [FilePriority] = []
  private var priorityMask: Bitfield?
  private var wantedPieceBytes: Int64 = 0
  private var haveWantedBytes: Int64 = 0
  private var wantedFileBytes: Int64 = 0

  private var peers: [PeerKey: PeerSession] = [:]
  private var candidates: [PeerAddress: Candidate] = [:]
  private var connecting: Set<PeerAddress> = []
  private var banned: Set<String> = []
  private var nextKey: PeerKey = 1
  private let trackers: TrackerAnnouncer
  private var isAnnouncing = false
  private var swarm: (seeders: Int?, leechers: Int?) = (nil, nil)

  private(set) var isRunning = false
  private var tickTask: Task<Void, Never>?
  private var checkProgress: Double?
  private var checkTask: Task<Void, Never>?
  private var errorMessage: String?
  private var downloadMeter = SpeedMeter()
  private var uploadMeter = SpeedMeter()
  private let torrentDownload = RateLimiter()
  private let torrentUpload = RateLimiter()
  /// This transfer's share of a global limit, set by the session from its priority.
  private let shareDownload = RateLimiter()
  private let shareUpload = RateLimiter()
  private(set) var downloadShare: Int?
  private(set) var uploadShare: Int?
  private var metadata: MetadataAssembler?
  private var events: [ActivityEvent] = []
  private var speedHistory: [SpeedSample] = []
  private var wastedBytes: Int64 = 0
  private var hashFailures = 0
  private var tickCount = 0
  private var optimisticPeer: PeerKey?
  private var lastDHT: ContinuousClock.Instant?
  private var resumeDirty = false
  private var selectedFiles: Set<Int>?

  /// How many addresses to try at once. Most of those a swarm hands out no longer answer, so a low
  /// number would spend minutes waiting for them.
  private static let maxConnecting = 40

  private struct Candidate {
    var source: PeerSource
    var failures = 0
    var retryAfter = ContinuousClock.now
  }

  private struct MetadataAssembler {
    let size: Int
    var pieces: [Data?]
    init(size: Int) {
      self.size = size
      pieces = Array(repeating: nil, count: (size + MetadataMessage.pieceSize - 1) / MetadataMessage.pieceSize)
    }
    var isComplete: Bool { pieces.allSatisfy { $0 != nil } }
  }

  // MARK: Lifecycle

  init(
    infoHashes: InfoHashes, metainfo: Metainfo?, rawInfo: TorrentInfo?, resume: ResumeState, magnet: MagnetLink?,
    environment: TorrentEnvironment
  ) {
    id = infoHashes.id
    self.infoHashes = infoHashes
    self.resume = resume
    self.environment = environment
    logger = Logger(subsystem: "Swirl", category: "Torrent")
    var tiers = resume.trackers
    if tiers.isEmpty {
      tiers = metainfo?.trackerTiers ?? magnet.map { $0.trackers.map { [$0] } } ?? []
      self.resume.trackers = tiers
    }
    trackers = TrackerAnnouncer(tiers: tiers)
    trackersFromMetainfo = metainfo
    metainfoData = metainfo?.encoded()
    selectedFiles = magnet?.selectedFiles
    for peer in magnet?.peers ?? [] {
      let parts = peer.split(separator: ":")
      if parts.count >= 2, let port = UInt16(parts.last!) {
        candidates[PeerAddress(host: parts.dropLast().joined(separator: ":"), port: port)] = Candidate(source: .manual)
      }
    }
    for address in resume.peers { candidates[address] = Candidate(source: .resume) }
    if let limit = resume.downloadLimit { torrentDownload.setRate(limit) }
    if let limit = resume.uploadLimit { torrentUpload.setRate(limit) }
    if let info = metainfo?.info ?? rawInfo {
      // Actor isolation: configure synchronously during init.
      let (storage, picker, priorities) = Self.prepare(info: info, resume: resume, selected: magnet?.selectedFiles)
      self.info = info
      self.storage = storage
      self.picker = picker
      filePriorities = priorities
      if metainfoData == nil { metainfoData = Metainfo(info: info, trackerTiers: tiers).encoded() }
    }
    events = [ActivityEvent(date: Date(), kind: .info, message: String(localized: "Added"))]
  }

  /// Derives piece priorities and byte counts the first time they are needed.
  private func ensurePrepared() {
    guard info != nil, priorityMask == nil else { return }
    applyPiecePriorities()
    recomputeWanted()
  }

  private static func prepare(
    info: TorrentInfo, resume: ResumeState, selected: Set<Int>?
  ) -> ((any TorrentStorage)?, PiecePicker, [FilePriority]) {
    // A destination is only opened when the torrent starts.
    let storage = resume.destination == nil
      ? DiskStorage(info: info, saveDirectory: URL(filePath: resume.savePath), renames: resume.renames) : nil
    var have: Bitfield?
    if let data = resume.have, resume.pieceCount == info.pieceCount {
      have = Bitfield(bytes: data, count: info.pieceCount)
    }
    var picker = PiecePicker(
      pieceCount: info.pieceCount, pieceLength: info.pieceLength,
      lastPieceLength: info.pieceCount > 0 ? info.pieceSize(info.pieceCount - 1) : 0, have: have)
    picker.mode = resume.sequential ? .sequential : .rarestFirst
    var priorities = Array(repeating: FilePriority.normal, count: info.files.count)
    if let saved = resume.filePriorities, saved.count == info.files.count {
      priorities = saved.map { FilePriority(rawValue: $0) ?? .normal }
    } else if let selected {
      let content = info.files.filter { !$0.isPadding }.map(\.index)
      for (ordinal, index) in content.enumerated() where !selected.contains(ordinal) { priorities[index] = .skip }
    }
    for i in info.files.indices where info.files[i].isPadding { priorities[i] = .skip }
    return (storage, picker, priorities)
  }

  // MARK: Running

  /// Starts transfers. Called by the session's queue manager.
  func start() {
    guard !isRunning, errorMessage == nil else { return }
    // There's no copy on this Mac to share once everything has arrived at a destination.
    guard resume.destination == nil || !isFinished else { return }
    isRunning = true
    applyPiecePriorities()
    recomputeWanted()
    log(.info, String(localized: "Started"))
    beginStream()
    let interrupted = resume.cleanlyStopped == false
    resume.cleanlyStopped = false
    if interrupted, info != nil, picker?.isFinished == false, resume.destination == nil {
      recoverInterruptedProgress()
    } else {
      saveResume()
    }
    if let storage {
      let wanted = Set(filePriorities.indices.filter { filePriorities[$0] != .skip })
      Task { await storage.materializeEmptyFiles(wanted: wanted) }
    }
    tickTask = Task { [weak self] in
      await self?.announce(event: .started)
      while !Task.isCancelled {
        await self?.tick()
        try? await Task.sleep(for: .seconds(1))
      }
    }
    environment.stateChanged()
  }

  /// Stops transfers, disconnecting every peer.
  /// Work that `stop` leaves running, for callers that need to know when it's done.
  struct Stopping: Sendable {
    var save: Task<Void, Never>
    /// Telling trackers. It can take as long as the slowest one.
    var announce: Task<Void, Never>?
  }

  @discardableResult
  func stop(announce: Bool = true) -> Stopping? {
    guard isRunning else { return nil }
    isRunning = false
    streamRetry?.cancel()
    streamRetry = nil
    streamNotice = nil
    tickTask?.cancel()
    tickTask = nil
    for key in Array(peers.keys) { disconnect(key, reason: nil) }
    connecting.removeAll()
    var announcement: Task<Void, Never>?
    if announce {
      let request = announceParameters(event: .stopped)
      let trackers = self.trackers
      announcement = Task {
        await trackers.announceDue(
          infoHash: request.infoHash, peerID: request.peerID, port: request.port, uploaded: request.uploaded,
          downloaded: request.downloaded, left: request.left, event: .stopped, numWant: 0)
      }
    }
    log(.info, String(localized: "Stopped"))
    resume.cleanlyStopped = true
    let save = saveResume(thenClose: true)
    environment.stateChanged()
    return Stopping(save: save, announce: announcement)
  }

  func setUserState(_ state: ResumeState.UserState, force: Bool? = nil) {
    resume.userState = state
    if let force { resume.forceStart = force }
    if state != .active { resume.forceStart = false }
    if state == .active, errorMessage != nil { errorMessage = nil }
    resumeDirty = true
    saveResume()
    environment.stateChanged()
  }

  func setQueuePosition(_ position: Int) {
    guard resume.queuePosition != position else { return }
    resume.queuePosition = position
    resumeDirty = true
  }

  var userState: ResumeState.UserState { resume.userState }
  var isForceStarted: Bool { resume.forceStart }
  var isFinished: Bool {
    ensurePrepared()
    guard info != nil, picker?.isFinished == true else { return false }
    return resume.destination == nil || wantedFiles.isSubset(of: resume.stream?.finished ?? [])
  }

  private var wantedFiles: Set<Int> {
    guard let info else { return [] }
    return Set(info.files.indices.filter { !info.files[$0].isPadding && filePriorities[$0] != .skip })
  }

  // MARK: Destinations

  /// Starts sending to the torrent's destination, once it's known what there is to send.
  private func beginStream() {
    guard let destination = resume.destination, isRunning, let info else { return }
    switch environment.destination(destination) {
    case .unavailable(let message): fail(message)
    case .ready(let target, let isTemporary):
      picker?.allowedPieces = []
      Task { await openStream(info, target, isTemporary) }
    }
  }

  /// The destination was removed, or can be reached in another way now.
  func destinationChanged() {
    guard isRunning, resume.destination != nil else { return }
    if info == nil, let destination = resume.destination, case .unavailable(let message) = environment.destination(destination) {
      return fail(message)
    }
    retryStream()
  }

  private func openStream(_ info: TorrentInfo, _ target: any TorrentDestination, _ isTemporary: @escaping @Sendable (any Error) -> Bool) async {
    // An earlier one knows best how far it got.
    if let stream {
      await stream.closeAll()
      resume.stream = await stream.progress
    }
    guard isRunning, streamRetry == nil else { return }
    let stream = StreamingStorage(
      info: info, destination: target, progress: resume.stream ?? StreamProgress(), renames: resume.renames, isTemporary: isTemporary
    ) { [weak self] event in
      Task { await self?.streamChanged(event) }
    }
    self.stream = stream
    storage = stream
    await stream.begin(wanted: wantedFiles)
  }

  private func streamChanged(_ event: StreamingStorage.Event) async {
    guard let stream, isRunning else { return }
    switch event {
    case .began:
      streamNotice = nil
      picker?.resetHave(await stream.have())
      recomputeWanted()
      await updateWindow()
    case .advanced:
      streamFailures = 0
      await updateWindow()
    case .finished:
      resume.stream = await stream.progress
      picker?.resetHave(await stream.sent())
      recomputeWanted()
      // An earlier event may already have ended it.
      guard isRunning, isFinished else { return }
      finished()
      resume.userState = .stopped
      stop()
    case .failed(let message, let isTemporary):
      resume.stream = await stream.progress
      picker?.allowedPieces = []
      guard isTemporary else { return fail(message) }
      // Usually the network. Everything that arrived is kept, so it continues from there.
      streamFailures += 1
      streamNotice = message
      log(.warning, message)
      saveResume()
      let delay = min(1 << min(streamFailures, 8), 300)
      streamRetry = Task { [weak self] in
        try? await Task.sleep(for: .seconds(delay))
        guard !Task.isCancelled else { return }
        await self?.retryStream()
      }
    }
    environment.stateChanged()
  }

  private func retryStream() {
    streamRetry?.cancel()
    streamRetry = nil
    beginStream()
  }

  /// Asks for the pieces the destination needs next.
  private func updateWindow() async {
    guard let stream else { return }
    let before = acceptedPieces
    let window = await stream.window()
    resume.stream = await stream.progress
    guard picker != nil else { return }
    // Something else was handed over meanwhile, and will lead to another update.
    if before == acceptedPieces { for piece in window where picker!.have[piece] { picker!.setHave(piece, false) } }
    picker!.allowedPieces = window
    resumeDirty = true
    for peer in peers.values {
      updateInterest(peer)
      fillRequests(peer)
    }
  }
  var hasError: Bool { errorMessage != nil }
  var ratio: Double {
    let denominator = max(Double(resume.downloadedTotal), Double(completedWantedBytes))
    return denominator > 0 ? Double(resume.uploadedTotal) / denominator : 0
  }
  var seedingMinutes: Int { Int(resume.seedingSeconds / 60) }
  var ratioLimit: Double? { resume.ratioLimit }
  var seedTimeLimitMinutes: Int? { resume.seedTimeLimitMinutes }
  var isPrivate: Bool { info?.isPrivate ?? false }

  private var completedWantedBytes: Int64 { min(haveWantedBytes, wantedPieceBytes) }

  // MARK: Tick

  private func tick() async {
    tickCount += 1
    let now = ContinuousClock.now
    var meterDown = downloadMeter
    var meterUp = uploadMeter
    let down = meterDown.rate()
    let up = meterUp.rate()
    downloadMeter = meterDown
    uploadMeter = meterUp
    speedHistory.append(SpeedSample(date: Date(), download: down, upload: up))
    if speedHistory.count > 300 { speedHistory.removeFirst(speedHistory.count - 300) }
    resume.activeSeconds += 1
    if isFinished { resume.seedingSeconds += 1 }

    for (key, peer) in peers {
      // Requests that never arrived go back to the pool; the peer is snubbed.
      let expired = peer.outstanding.filter { now - $0.value > .seconds(peer.snubbed ? 20 : 45) }
      if !expired.isEmpty {
        peer.snubbed = true
        for (request, _) in expired {
          peer.outstanding[request] = nil
          picker?.cancel(request, peer: key)
        }
      }
      if now - peer.lastReceived > .seconds(180) {
        disconnect(key, reason: "inactive")
        continue
      }
      if now - peer.lastSent > .seconds(90) { peer.send(.keepAlive) }
    }

    if tickCount % 10 == 1 { rechoke() }
    if info == nil { requestMetadata() } else { peers.values.forEach(fillRequests) }
    connectPeers()

    if !isAnnouncing { announce(event: .none) }
    let peerCount = peers.count
    if let dht = environment.dht, !isPrivate, environment.configuration().dhtEnabled,
      lastDHT == nil || now - lastDHT! > .seconds(peerCount == 0 ? 60 : peerCount < 10 ? 300 : 900)
    {
      lastDHT = now
      let hash = infoHashes.wire
      let port = environment.listenPort()
      Task { [weak self] in
        await dht.getPeers(infoHash: hash, announcePort: port) { [weak self] found in
          await self?.addCandidates(found, source: .dht)
        }
      }
    }
    if tickCount % 60 == 30, !isPrivate, environment.configuration().pexEnabled { sendPEX() }
    // Progress is saved every few seconds while it changes, so an interruption costs little.
    if tickCount % 120 == 0 || (resumeDirty && tickCount % 5 == 0) { saveResume() }
  }

  // MARK: Peers

  func addCandidates(_ addresses: [PeerAddress], source: PeerSource) {
    for address in addresses where address.isValidPeer && !banned.contains(address.host) {
      if candidates[address] == nil, candidates.count < 2000 {
        candidates[address] = Candidate(source: source)
      }
    }
    connectPeers()
  }

  var priority: TransferPriority { TransferPriority(rawValue: resume.priority ?? 2) ?? .normal }

  private var maxPeers: Int {
    max(Int(Double(environment.configuration().maxConnectionsPerTorrent) * priority.connectionScale), 4)
  }

  func setPriority(_ priority: TransferPriority) {
    resume.priority = priority.rawValue
    resumeDirty = true
    saveResume()
    environment.stateChanged()
  }

  /// Sets this transfer's portion of the global limits (nil = unlimited).
  func setBandwidthShare(download: Int?, upload: Int?) {
    if download != downloadShare {
      downloadShare = download
      shareDownload.setRate(download)
    }
    if upload != uploadShare {
      uploadShare = upload
      shareUpload.setRate(upload)
    }
  }

  /// Current use of bandwidth, for dividing limits between transfers.
  var bandwidthUse: (download: Double, upload: Double, wantsDownload: Bool, wantsUpload: Bool) {
    var down = downloadMeter
    var up = uploadMeter
    let wantsDownload = isRunning && info != nil && !isFinished && peers.values.contains { $0.amInterested }
    let wantsUpload = isRunning && peers.values.contains { $0.peerInterested }
    return (down.rate(), up.rate(), wantsDownload, wantsUpload)
  }

  private func connectPeers() {
    guard isRunning, checkProgress == nil, environment.isNetworkAvailable() else { return }
    Trace.log("connectPeers candidates=\(candidates.count) connecting=\(connecting.count) peers=\(peers.count)")
    let connectedAddresses = Set(peers.values.map(\.address))
    let now = ContinuousClock.now
    var budget = min(maxPeers - peers.count, Self.maxConnecting) - connecting.count
    guard budget > 0 else { return }
    let ready = candidates.filter {
      $0.value.retryAfter <= now && !connecting.contains($0.key) && !connectedAddresses.contains($0.key)
    }
    .sorted { $0.value.failures < $1.value.failures }
    for (address, candidate) in ready where budget > 0 {
      guard environment.connections.reserve() else { return }
      budget -= 1
      connecting.insert(address)
      connect(to: address, source: candidate.source)
    }
  }

  private func connect(to address: PeerAddress, source: PeerSource) {
    let hashes = infoHashes
    let ours = Handshake.ours(infoHash: hashes.wire, peerID: environment.peerID, supportsV2: hashes.v2 != nil)
    let encryption = environment.configuration().encryption
    let environment = self.environment
    Task.detached(priority: .utility) { [weak self] in
      do {
        let transport = try await Self.openOutgoing(address: address, handshake: ours, encryption: encryption)
        let theirs: Handshake
        do {
          let limit = transport.channel.closeAfter(.seconds(10))
          defer { limit.cancel() }
          theirs = try Handshake.decode(try await transport.read(exactly: Handshake.length))
          guard hashes.matches(wireHash: theirs.infoHash) else { throw ChannelError.protocolViolation("wrong torrent") }
          guard theirs.peerID != environment.peerID else { throw ChannelError.protocolViolation("connected to self") }
        } catch {
          transport.close()
          throw error
        }
        guard let self else {
          transport.close()
          environment.connections.release()
          return
        }
        await self.attach(transport: transport, handshake: theirs, address: address, incoming: false, source: source)
      } catch {
        Trace.log("connect \(address) failed: \(error)")
        environment.connections.release()
        await self?.connectionFailed(address)
      }
    }
  }

  private static func openOutgoing(address: PeerAddress, handshake: Handshake, encryption: EncryptionMode) async throws
    -> PeerTransport
  {
    if encryption != .disabled {
      let channel = TCPChannel(to: address)
      // Someone who can't be reached can't be reached without encryption either.
      try await channel.open()
      let limit = channel.closeAfter(.seconds(10))
      defer { limit.cancel() }
      do {
        return try await MSE.initiate(
          channel: channel, skey: handshake.infoHash, initialPayload: handshake.encoded(),
          allowPlaintext: encryption == .prefer)
      } catch {
        channel.close()
        if encryption == .require { throw error }
        // Fall back to a plaintext connection.
      }
    }
    let channel = TCPChannel(to: address)
    try await channel.open()
    let transport = PeerTransport(channel: channel)
    try await transport.write(handshake.encoded())
    return transport
  }

  private func connectionFailed(_ address: PeerAddress) {
    connecting.remove(address)
    guard var candidate = candidates[address] else { return }
    candidate.failures += 1
    if candidate.failures >= 5 {
      candidates[address] = nil
    } else {
      candidate.retryAfter = .now + .seconds(15 * (1 << (candidate.failures - 1)))
      candidates[address] = candidate
    }
  }

  /// Whether an incoming connection for this torrent should be accepted.
  var acceptsIncoming: Bool { isRunning && peers.count < maxPeers && checkProgress == nil }

  /// Attaches an established connection (outgoing or incoming) once handshakes are verified.
  func attach(transport: PeerTransport, handshake: Handshake, address: PeerAddress, incoming: Bool, source: PeerSource) {
    connecting.remove(address)
    guard isRunning, peers.count < maxPeers, !banned.contains(address.host),
      !peers.values.contains(where: { $0.peerID == handshake.peerID || ($0.address == address && !incoming) })
    else {
      transport.close()
      environment.connections.release()
      return
    }
    candidates[address]?.failures = 0
    let key = nextKey
    nextKey += 1
    let peer = PeerSession(
      key: key, transport: transport, address: address, isIncoming: incoming, source: source, handshake: handshake)
    peers[key] = peer
    if incoming {
      // Incoming peers sent their handshake first; reply with ours before anything else.
      let ours = Handshake.ours(infoHash: handshake.infoHash, peerID: environment.peerID, supportsV2: infoHashes.v2 != nil)
      peer.outbox.sendRaw(ours.encoded())
    }
    greet(peer)
  }

  private func greet(_ peer: PeerSession) {
    let config = environment.configuration()
    if peer.handshake.supportsExtensionProtocol {
      let ext = ExtensionHandshake.ours(
        metadataSize: info?.rawInfo.count, listenPort: environment.listenPort(),
        pexEnabled: config.pexEnabled && !isPrivate, uploadOnly: isFinished)
      peer.send(.extended(id: 0, payload: ext.encoded()))
    }
    // With nothing kept on this Mac, there's nothing to offer.
    if let picker, resume.destination == nil {
      if picker.have.isComplete, peer.supportsFast {
        peer.send(.haveAll)
      } else if picker.have.isEmpty {
        if peer.supportsFast { peer.send(.haveNone) }
      } else {
        peer.send(.bitfield(picker.have.bytes))
      }
    } else if peer.supportsFast {
      peer.send(.haveNone)
    }
    if peer.handshake.supportsDHT, config.dhtEnabled, !isPrivate {
      peer.send(.port(environment.listenPort()))
    }
    let key = peer.key
    let transport = peer.transport
    peer.readTask = Task.detached(priority: .utility) { [weak self] in
      do {
        while !Task.isCancelled {
          let header = try await transport.read(exactly: 4)
          let length = Int(header.uint32BE(at: 0))
          guard length <= PeerMessage.maximumLength else { throw ChannelError.protocolViolation("oversized message") }
          let body = try await transport.read(exactly: length)
          let message = try PeerMessage.decode(body)
          guard let self else { return }
          await self.handle(message, from: key, bytes: length + 4)
        }
      } catch {
        Trace.log("peer \(key) read loop ended: \(error)")
        await self?.disconnect(key, reason: String(describing: error))
      }
    }
  }

  private func disconnect(_ key: PeerKey, reason: String?) {
    guard let peer = peers.removeValue(forKey: key) else { return }
    peer.close()
    environment.connections.release()
    picker?.release(peer: key)
    if let bitfield = peer.bitfield { picker?.peerLost(bitfield) }
    if optimisticPeer == key { optimisticPeer = nil }
    if let address = peer.connectableAddress, candidates[address] == nil, !banned.contains(address.host) {
      var candidate = Candidate(source: peer.source)
      candidate.retryAfter = .now + .seconds(120)
      candidates[address] = candidate
    }
  }

  // MARK: Message handling

  private func handle(_ message: PeerMessage, from key: PeerKey, bytes: Int) async {
    guard let peer = peers[key] else { return }
    peer.lastReceived = .now
    switch message {
    case .keepAlive:
      break
    case .choke:
      peer.peerChoking = true
      if !peer.supportsFast {
        for request in peer.outstanding.keys { picker?.cancel(request, peer: key) }
        peer.outstanding.removeAll()
      }
    case .unchoke:
      peer.peerChoking = false
      fillRequests(peer)
    case .interested:
      peer.peerInterested = true
      // Use a free upload slot right away instead of waiting for the next rechoke.
      let unchoked = peers.values.filter { !$0.amChoking }.count
      let slots = max(Int(Double(environment.configuration().uploadSlotsPerTorrent) * priority.connectionScale), 1)
      if peer.amChoking, unchoked < slots, picker?.have.isEmpty == false, resume.destination == nil {
        peer.amChoking = false
        peer.send(.unchoke)
      }
    case .notInterested:
      peer.peerInterested = false
    case .have(let index):
      receiveHave(index, peer: peer)
    case .bitfield(let data):
      receiveBitfield(data, peer: peer)
    case .haveAll:
      receiveHaveAll(peer)
    case .haveNone:
      if let info { peer.bitfield = Bitfield(count: info.pieceCount) } else { peer.pendingHaveAll = false }
    case .request(let request):
      receiveRequest(request, peer: peer)
    case .piece(let index, let begin, let block):
      await receiveBlock(BlockRequest(piece: index, offset: begin, length: block.count), data: block, from: key)
    case .cancel(let request):
      peer.uploadQueue.removeAll { $0 == request }
    case .reject(let request):
      if peer.outstanding.removeValue(forKey: request) != nil { picker?.cancel(request, peer: key) }
    case .port, .suggest, .allowedFast, .unknown:
      break
    case .extended(let extID, let payload):
      receiveExtended(extID, payload: payload, peer: peer)
    case .hashRequest(let request):
      peer.send(.hashReject(request))
    case .hashes, .hashReject:
      break
    }
  }

  private func receiveHave(_ index: Int, peer: PeerSession) {
    guard let info else {
      if peer.pendingHaves.count < 100_000 { peer.pendingHaves.append(index) }
      return
    }
    guard index >= 0, index < info.pieceCount else { return disconnect(peer.key, reason: "bad have") }
    if peer.bitfield == nil { peer.bitfield = Bitfield(count: info.pieceCount) }
    guard peer.bitfield?[index] == false else { return }
    peer.bitfield?[index] = true
    picker?.peerHas(piece: index)
    updateInterest(peer)
    if peer.isSeed, isFinished { disconnect(peer.key, reason: "both seeding") }
  }

  private func receiveBitfield(_ data: Data, peer: PeerSession) {
    guard let info else {
      peer.pendingBitfield = data
      return
    }
    guard let bits = Bitfield(bytes: data, count: info.pieceCount) else { return disconnect(peer.key, reason: "bad bitfield") }
    if let old = peer.bitfield { picker?.peerLost(old) }
    peer.bitfield = bits
    picker?.peerHas(bits)
    updateInterest(peer)
    if bits.isComplete, isFinished { disconnect(peer.key, reason: "both seeding") }
  }

  private func receiveHaveAll(_ peer: PeerSession) {
    guard let info else {
      peer.pendingHaveAll = true
      return
    }
    let bits = Bitfield(count: info.pieceCount, allSet: true)
    if let old = peer.bitfield { picker?.peerLost(old) }
    peer.bitfield = bits
    picker?.peerHas(bits)
    updateInterest(peer)
    if isFinished { disconnect(peer.key, reason: "both seeding") }
  }

  /// Applies bitfield information received before the metadata was known.
  private func applyPendingAvailability(_ peer: PeerSession) {
    if peer.pendingHaveAll == true {
      receiveHaveAll(peer)
    } else if let data = peer.pendingBitfield {
      receiveBitfield(data, peer: peer)
    } else if peer.pendingHaveAll == false, let info {
      peer.bitfield = Bitfield(count: info.pieceCount)
    }
    for index in peer.pendingHaves { receiveHave(index, peer: peer) }
    peer.pendingBitfield = nil
    peer.pendingHaveAll = nil
    peer.pendingHaves = []
  }

  private func updateInterest(_ peer: PeerSession) {
    guard let picker, let bits = peer.bitfield, let priorityMask else { return }
    let interesting = picker.have.lacksAny(of: bits, within: priorityMask)
    if interesting != peer.amInterested {
      peer.amInterested = interesting
      peer.send(interesting ? .interested : .notInterested)
    }
    if interesting { fillRequests(peer) }
  }

  private func fillRequests(_ peer: PeerSession) {
    guard isRunning, var picker, !peer.peerChoking, peer.amInterested, let bits = peer.bitfield, checkProgress == nil
    else { return }
    let deficit = peer.requestQueueDepth() - peer.outstanding.count
    guard deficit > 0 else { return }
    let limiter = LimiterChain(limiters: [torrentDownload, shareDownload, environment.globalDownload])
    let available = limiter.available
    let allowed = available == Int.max ? deficit : min(deficit, available / PiecePicker.blockSize)
    guard allowed > 0 else { return }
    let requests = picker.nextRequests(for: peer.key, peerHas: bits, limit: allowed)
    self.picker = picker
    guard !requests.isEmpty else { return }
    let now = ContinuousClock.now
    var total = 0
    for request in requests {
      peer.outstanding[request] = now
      peer.send(.request(request))
      total += request.length
    }
    limiter.consume(total)
  }

  private func receiveBlock(_ request: BlockRequest, data: Data, from key: PeerKey) async {
    guard let peer = peers[key] else { return }
    guard peer.outstanding.removeValue(forKey: request) != nil, let storage else {
      wastedBytes += Int64(data.count)
      return
    }
    peer.downloadMeter.record(data.count)
    peer.downloaded += Int64(data.count)
    peer.snubbed = false
    peer.lastPiece = .now
    downloadMeter.record(data.count)
    resume.downloadedTotal += Int64(data.count)
    do {
      try await storage.write(piece: request.piece, offset: request.offset, data: data)
    } catch {
      fail(error.localizedDescription)
      return
    }
    guard let result = picker?.received(request, from: key) else { return }
    if result.isDuplicate { wastedBytes += Int64(data.count) }
    for other in result.cancelFrom {
      if let otherPeer = peers[other], otherPeer.outstanding.removeValue(forKey: request) != nil {
        otherPeer.send(.cancel(request))
      }
    }
    if result.pieceComplete { await verify(piece: request.piece) }
    if let peer = peers[key] { fillRequests(peer) }
  }

  private func verify(piece: Int) async {
    guard let info, let storage else { return }
    let passed: Bool
    if info.verify(piece: piece, data: Data()) == nil, info.pieceHashesV1.isEmpty, info.pieceChecksV2[piece] == nil {
      // v2 piece without its piece layer (magnet without hash exchange): accept, but note it.
      passed = true
    } else {
      passed = await storage.verify(piece: piece, info: info)
    }
    if passed, let stream {
      acceptedPieces += 1
      await stream.accept(piece: piece)
    }
    guard picker != nil else { return }
    if passed {
      picker!.markVerified(piece)
      if (priorityMask?[piece] ?? false) { haveWantedBytes += Int64(info.pieceSize(piece)) }
      resumeDirty = true
      for peer in peers.values {
        if stream == nil { peer.send(.have(piece)) }
        if peer.amInterested, peer.bitfield?[piece] == true { updateInterest(peer) }
      }
      if picker!.isFinished, stream == nil { finished() }
    } else {
      let contributors = picker!.markFailed(piece)
      hashFailures += 1
      wastedBytes += Int64(info.pieceSize(piece))
      log(.warning, String(localized: "Piece \(piece) failed verification"))
      for key in contributors {
        guard let peer = peers[key] else { continue }
        peer.hashFailures += 1
        if peer.hashFailures >= 3 || contributors.count == 1 && peer.hashFailures >= 2 {
          banned.insert(peer.address.host)
          log(.warning, String(localized: "Banned \(peer.address.host) for sending corrupt data"))
          disconnect(key, reason: "banned")
        }
      }
    }
  }

  private func finished() {
    let firstCompletion = resume.completedDate == nil
    if firstCompletion { resume.completedDate = Date() }
    log(.info, String(localized: "Download complete"))
    saveResume()
    if firstCompletion {
      environment.emit(.completed(id, name: resume.name))
      announce(event: .completed)
    }
    // Seeds have nothing to offer each other.
    for (key, peer) in peers where peer.isSeed { disconnect(key, reason: "both seeding") }
    for peer in peers.values where peer.amInterested {
      peer.amInterested = false
      peer.send(.notInterested)
    }
    environment.stateChanged()
  }

  private func fail(_ message: String) {
    guard errorMessage == nil else { return }
    errorMessage = message
    log(.error, message)
    environment.emit(.failed(id, name: resume.name, message: message))
    stop(announce: true)
  }

  // MARK: Uploading

  private func receiveRequest(_ request: BlockRequest, peer: PeerSession) {
    guard let picker, let info, request.piece >= 0, request.piece < info.pieceCount,
      picker.have[request.piece], request.length > 0, request.length <= 32 * 1024,
      request.offset >= 0, request.offset + request.length <= info.pieceSize(request.piece),
      !peer.amChoking, peer.uploadQueue.count < 500
    else {
      if peer.supportsFast { peer.send(.reject(request)) }
      return
    }
    peer.uploadQueue.append(request)
    if !peer.isUploading {
      peer.isUploading = true
      let key = peer.key
      let limiter = LimiterChain(limiters: [torrentUpload, shareUpload, environment.globalUpload])
      Task.detached(priority: .utility) { [weak self] in
        while let (request, storage) = await self?.nextUpload(key) {
          await limiter.acquire(request.length)
          guard let data = try? await storage.read(piece: request.piece, offset: request.offset, length: request.length)
          else { break }
          await self?.sendBlock(request, data: data, to: key)
        }
        await self?.uploadStopped(key)
      }
    }
  }

  private func nextUpload(_ key: PeerKey) -> (BlockRequest, any TorrentStorage)? {
    guard isRunning, let peer = peers[key], !peer.amChoking, !peer.uploadQueue.isEmpty, let storage else { return nil }
    return (peer.uploadQueue.removeFirst(), storage)
  }

  private func uploadStopped(_ key: PeerKey) {
    peers[key]?.isUploading = false
  }

  private func sendBlock(_ request: BlockRequest, data: Data, to key: PeerKey) {
    guard let peer = peers[key] else { return }
    peer.send(.piece(index: request.piece, begin: request.offset, block: data))
    peer.uploadMeter.record(data.count)
    peer.uploaded += Int64(data.count)
    uploadMeter.record(data.count)
    resume.uploadedTotal += Int64(data.count)
  }

  /// Tit-for-tat: unchoke the peers giving us the most (or, when seeding, those we serve
  /// fastest), plus one rotating optimistic slot so new peers get a chance.
  private func rechoke() {
    guard resume.destination == nil else { return }
    let slots = max(Int(Double(environment.configuration().uploadSlotsPerTorrent) * priority.connectionScale), 1)
    let seeding = isFinished
    let interested = peers.values.filter(\.peerInterested)
    let ranked = interested.sorted { a, b in
      var ma = seeding ? a.uploadMeter : a.downloadMeter
      var mb = seeding ? b.uploadMeter : b.downloadMeter
      return ma.rate() > mb.rate()
    }
    var unchoke = Set(ranked.prefix(slots).map(\.key))
    if tickCount % 30 == 1 || optimisticPeer.map({ peers[$0] == nil }) ?? true {
      optimisticPeer = interested.filter { !unchoke.contains($0.key) }.randomElement()?.key
    }
    if let optimisticPeer { unchoke.insert(optimisticPeer) }
    for peer in peers.values {
      let shouldUnchoke = unchoke.contains(peer.key)
      if shouldUnchoke, peer.amChoking {
        peer.amChoking = false
        peer.send(.unchoke)
      } else if !shouldUnchoke, !peer.amChoking {
        peer.amChoking = true
        peer.send(.choke)
        if peer.supportsFast { peer.uploadQueue.forEach { peer.send(.reject($0)) } }
        peer.uploadQueue.removeAll()
      }
    }
  }

  // MARK: Extensions

  private func receiveExtended(_ extID: UInt8, payload: Data, peer: PeerSession) {
    switch extID {
    case 0:
      guard let handshake = try? ExtensionHandshake(payload: payload) else { return }
      peer.extensions = handshake
      if let client = handshake.client, !client.isEmpty { peer.client = String(client.prefix(40)) }
      // Whoever answered first may have the size wrong, so it only counts once some of it arrived.
      if info == nil, metadata?.pieces.contains(where: { $0 != nil }) != true, let size = handshake.metadataSize, size <= 16 * 1024 * 1024,
        size > 0, size != metadata?.size, handshake.messageIDs["ut_metadata"] != nil
      {
        metadata = MetadataAssembler(size: size)
      }
      if info == nil { requestMetadata() }
    case ExtensionHandshake.ourMetadataID:
      guard let message = try? MetadataMessage(payload: payload) else { return }
      receiveMetadata(message, peer: peer)
    case ExtensionHandshake.ourPEXID:
      guard !isPrivate, let message = try? PEXMessage(payload: payload) else { return }
      addCandidates(message.added, source: .pex)
    default:
      break
    }
  }

  /// Asks for the missing parts of the file list. It's small, and nothing can start without it, so each
  /// part is asked of up to three people and the fastest one counts.
  private func requestMetadata() {
    guard info == nil, let assembler = metadata else { return }
    let now = ContinuousClock.now
    for peer in peers.values {
      guard let id = peer.extensions?.messageIDs["ut_metadata"], peer.extensions?.metadataSize == assembler.size else {
        continue
      }
      peer.metadataRequests = peer.metadataRequests.filter { now - $0.value < .seconds(10) }
      while peer.metadataRequests.count < 4 {
        let asked = peers.values.flatMap { $0.metadataRequests.keys }.reduce(into: [:]) { $0[$1, default: 0] += 1 }
        guard
          let piece = assembler.pieces.indices
            .filter({ assembler.pieces[$0] == nil && peer.metadataRequests[$0] == nil && asked[$0, default: 0] < 3 })
            .min(by: { (asked[$0, default: 0], $0) < (asked[$1, default: 0], $1) })
        else { break }
        peer.metadataRequests[piece] = now
        peer.send(.extended(id: id, payload: MetadataMessage.request(piece: piece).encoded()))
      }
    }
  }

  private func receiveMetadata(_ message: MetadataMessage, peer: PeerSession) {
    switch message {
    case .request(let piece):
      guard let info, let id = peer.extensions?.messageIDs["ut_metadata"] else { return }
      let start = piece * MetadataMessage.pieceSize
      guard start < info.rawInfo.count else {
        peer.send(.extended(id: id, payload: MetadataMessage.reject(piece: piece).encoded()))
        return
      }
      let chunk = info.rawInfo.subdata(in: start..<min(start + MetadataMessage.pieceSize, info.rawInfo.count))
      peer.send(.extended(id: id, payload: MetadataMessage.data(piece: piece, totalSize: info.rawInfo.count, payload: chunk).encoded()))
    case .data(let piece, let total, let payload):
      peer.metadataRequests[piece] = nil
      guard info == nil, var assembler = metadata, total == assembler.size, assembler.pieces.indices.contains(piece) else {
        return
      }
      let expected = min(MetadataMessage.pieceSize, assembler.size - piece * MetadataMessage.pieceSize)
      guard payload.count == expected else { return }
      assembler.pieces[piece] = payload
      metadata = assembler
      if assembler.isComplete {
        let raw = assembler.pieces.compactMap { $0 }.reduce(Data(), +)
        installMetadata(raw)
      } else {
        requestMetadata()
      }
    case .reject(let piece):
      peer.metadataRequests[piece] = nil
    }
  }

  private func installMetadata(_ raw: Data) {
    let matches =
      (infoHashes.v1 != nil && Hashing.sha1(raw) == infoHashes.v1) || (infoHashes.v2 != nil && Hashing.sha256(raw) == infoHashes.v2)
    guard matches, let parsed = try? TorrentInfo.parse(rawInfo: raw) else {
      log(.warning, String(localized: "Received invalid metadata; retrying"))
      metadata = nil
      return
    }
    metadata = nil
    info = parsed
    resume.name = parsed.name
    let (storage, picker, priorities) = Self.prepare(info: parsed, resume: resume, selected: selectedFiles)
    self.storage = storage
    self.picker = picker
    filePriorities = priorities
    metainfoData = Metainfo(info: parsed, trackerTiers: resume.trackers).encoded()
    applyPiecePriorities()
    recomputeWanted()
    log(.info, String(localized: "Metadata received: \(parsed.name)"))
    environment.emit(.metadataReceived(id, name: parsed.name))
    saveResume(includeMetainfo: true)
    let wanted = Set(filePriorities.indices.filter { filePriorities[$0] != .skip })
    Task { await storage?.materializeEmptyFiles(wanted: wanted) }
    beginStream()
    for peer in peers.values { applyPendingAvailability(peer) }
    environment.stateChanged()
  }

  private func sendPEX() {
    let current = Set(peers.values.compactMap(\.connectableAddress))
    for peer in peers.values {
      guard let id = peer.extensions?.messageIDs["ut_pex"] else { continue }
      let added = Array(current.subtracting(peer.pexSent).subtracting([peer.address]))
      let dropped = Array(peer.pexSent.subtracting(current))
      guard !added.isEmpty || !dropped.isEmpty else { continue }
      peer.send(.extended(id: id, payload: PEXMessage(added: added, dropped: dropped).encoded()))
      peer.pexSent = current.subtracting([peer.address])
    }
  }

  // MARK: Trackers

  private func announceParameters(event: TrackerEvent) -> AnnounceRequest {
    let left: Int64 = info == nil ? 1 : max(wantedPieceBytes - haveWantedBytes, 0)
    return AnnounceRequest(
      infoHash: infoHashes.wire, peerID: environment.peerID, port: environment.listenPort(),
      uploaded: resume.uploadedTotal, downloaded: resume.downloadedTotal, left: left, event: event,
      numWant: peers.count < maxPeers / 2 ? 200 : 30, key: 0)
  }

  private func announce(event: TrackerEvent) {
    guard isRunning || event == .stopped else { return }
    isAnnouncing = true
    let request = announceParameters(event: event)
    let trackers = self.trackers
    Task { [weak self] in
      await trackers.announceDue(
        infoHash: request.infoHash, peerID: request.peerID, port: request.port, uploaded: request.uploaded,
        downloaded: request.downloaded, left: request.left, event: event, numWant: request.numWant
      ) { [weak self] found in
        await self?.trackerAnswered(found, swarm: trackers.swarmCounts)
      }
      await self?.announceFinished(swarm: trackers.swarmCounts)
    }
  }

  private func trackerAnswered(_ found: [PeerAddress], swarm: (seeders: Int?, leechers: Int?)) {
    self.swarm = swarm
    addCandidates(found, source: .tracker)
  }

  private func announceFinished(swarm: (seeders: Int?, leechers: Int?)) {
    isAnnouncing = false
    self.swarm = swarm
  }

  func reannounce() async {
    await trackers.reannounce()
    lastDHT = nil
    announce(event: .none)
  }

  func addTracker(_ url: String) async {
    await trackers.add(url)
    resume.trackers = await trackers.trackerTiers
    resumeDirty = true
  }

  func removeTracker(_ url: String) async {
    await trackers.remove(url)
    resume.trackers = await trackers.trackerTiers
    resumeDirty = true
  }

  /// Local Peer Discovery found a peer on the LAN.
  func discoveredLocalPeer(_ address: PeerAddress) {
    addCandidates([address], source: .lpd)
  }

  // MARK: Settings

  func setFilePriorities(_ changes: [Int: FilePriority]) {
    guard info != nil else { return }
    for (index, priority) in changes where filePriorities.indices.contains(index) && !(info!.files[index].isPadding) {
      filePriorities[index] = priority
    }
    applyPiecePriorities()
    recomputeWanted()
    if let stream {
      let wanted = wantedFiles
      Task { await stream.change(wanted: wanted) }
    }
    peers.values.forEach(updateInterest)
    resumeDirty = true
    saveResume()
    environment.stateChanged()
  }

  func setSequential(_ sequential: Bool) {
    resume.sequential = sequential
    picker?.mode = sequential ? .sequential : .rarestFirst
    resumeDirty = true
  }

  func setLimits(download: Int?, upload: Int?) {
    resume.downloadLimit = download
    resume.uploadLimit = upload
    torrentDownload.setRate(download)
    torrentUpload.setRate(upload)
    resumeDirty = true
  }

  func setSeedingGoals(ratio: Double?, minutes: Int?) {
    resume.ratioLimit = ratio
    resume.seedTimeLimitMinutes = minutes
    resumeDirty = true
  }

  func setLabels(_ labels: [String]) {
    resume.labels = labels
    resumeDirty = true
    saveResume()
  }

  func addPeer(_ address: PeerAddress) {
    addCandidates([address], source: .manual)
  }

  func rename(to name: String) async throws {
    try await storage?.renameTorrent(to: name)
    resume.name = name
    resumeDirty = true
    saveResume()
  }

  func renameFile(_ index: Int, to name: String) async throws {
    guard let storage else { return }
    try await storage.renameFile(index, to: name)
    resume.renames = await storage.renames
    resumeDirty = true
    saveResume()
  }

  func move(to directory: URL) async throws {
    guard resume.destination == nil else { return }
    let wasRunning = isRunning
    if wasRunning { stop(announce: false) }
    try await storage?.move(to: directory)
    resume.savePath = directory.path
    resumeDirty = true
    saveResume()
    if wasRunning { start() }
  }

  /// The network came back: retry every known peer now and announce again.
  func networkRestored() async {
    guard isRunning else { return }
    let now = ContinuousClock.now
    for address in Array(candidates.keys) {
      candidates[address]?.failures = 0
      candidates[address]?.retryAfter = now
    }
    for address in resume.peers where candidates[address] == nil { candidates[address] = Candidate(source: .resume) }
    lastDHT = nil
    if streamNotice != nil {
      streamFailures = 0
      retryStream()
    }
    await trackers.resetBackoff()
    log(.info, String(localized: "Network restored; reconnecting"))
    announce(event: .none)
  }

  /// After an interruption, recovers pieces that reached the disk after the last progress save,
  /// so nothing already downloaded is fetched again.
  private func recoverInterruptedProgress() {
    guard let info, let storage, let picker, checkTask == nil else { return }
    checkProgress = 0
    log(.info, String(localized: "Resuming after an interruption; checking recent data"))
    environment.stateChanged()
    let have = picker.have
    let controller = self
    checkTask = Task {
      let recovered = await storage.recoverMissing(info: info, have: have) { fraction in
        Task { await controller.updateCheckProgress(fraction) }
      }
      await controller.recoveryFinished(recovered)
    }
  }

  private func recoveryFinished(_ pieces: [Int]) {
    checkTask = nil
    checkProgress = nil
    for piece in pieces { picker?.setHave(piece, true) }
    recomputeWanted()
    log(.info, pieces.isEmpty ? String(localized: "No additional data to recover") : String(localized: "Recovered \(pieces.count) pieces downloaded before the interruption"))
    if picker?.isFinished == true, resume.completedDate == nil { resume.completedDate = Date() }
    saveResume()
    environment.stateChanged()
  }

  /// Re-verifies all data on disk.
  func recheck() {
    guard let info, let storage, checkTask == nil, resume.destination == nil else { return }
    for key in Array(peers.keys) { disconnect(key, reason: "rechecking") }
    checkProgress = 0
    errorMessage = nil
    log(.info, String(localized: "Checking data"))
    environment.stateChanged()
    // The check holds the controller until it finishes, which is brief and intended.
    let controller = self
    checkTask = Task {
      let have = await storage.recheck(info: info) { fraction in
        Task { await controller.updateCheckProgress(fraction) }
      }
      await controller.recheckFinished(have)
    }
  }

  private func updateCheckProgress(_ fraction: Double) {
    if checkProgress != nil { checkProgress = fraction }
  }

  private func recheckFinished(_ have: Bitfield) {
    checkTask = nil
    checkProgress = nil
    picker?.resetHave(have)
    recomputeWanted()
    log(.info, String(localized: "Check complete: \(have.setCount) of \(have.count) pieces present"))
    saveResume()
    if picker?.isFinished == true, resume.completedDate == nil { resume.completedDate = Date() }
    environment.stateChanged()
  }

  /// Deletes the files, once it has stopped.
  func deleteData() async { await storage?.deleteData() }

  // MARK: Streaming

  /// Prioritizes the bytes a media player is about to read.
  func focusStreaming(file index: Int, offset: Int64, windowBytes: Int64 = 24 * 1024 * 1024) {
    guard resume.destination == nil, let info, var picker, info.files.indices.contains(index) else { return }
    let layout = StorageLayout(info: info)
    let first = layout.piece(forFile: index, offset: offset)
    let last = layout.piece(forFile: index, offset: min(offset + windowBytes, info.files[index].length - 1))
    picker.deadlineWindow = first..<(last + 1)
    self.picker = picker
    if filePriorities[index] == .skip {
      filePriorities[index] = .high
      applyPiecePriorities()
      recomputeWanted()
    }
    for peer in peers.values {
      updateInterest(peer)
      fillRequests(peer)
    }
  }

  func clearStreamingFocus() {
    picker?.deadlineWindow = nil
  }

  /// Whether every piece covering a byte range of a file is verified.
  func isAvailable(file index: Int, offset: Int64, length: Int64) -> Bool {
    guard let info, let picker, info.files.indices.contains(index), length > 0 else { return false }
    let layout = StorageLayout(info: info)
    let first = layout.piece(forFile: index, offset: offset)
    let last = layout.piece(forFile: index, offset: offset + length - 1)
    return (first...last).allSatisfy { picker.have[$0] }
  }

  /// Bytes available contiguously from `offset` within a file.
  func contiguousBytes(file index: Int, from offset: Int64) -> Int64 {
    guard let info, let picker, info.files.indices.contains(index) else { return 0 }
    let file = info.files[index]
    let layout = StorageLayout(info: info)
    var piece = layout.piece(forFile: index, offset: offset)
    let lastPiece = layout.piece(forFile: index, offset: file.length - 1)
    while piece <= lastPiece, picker.have[piece] { piece += 1 }
    let end = min(Int64(piece) * Int64(info.pieceLength) - file.offset, file.length)
    return max(end - offset, 0)
  }

  func readFileBytes(file index: Int, offset: Int64, length: Int) async -> Data? {
    guard let info, let storage, info.files.indices.contains(index) else { return nil }
    let span = info.files[index].offset + offset
    let piece = Int(span / Int64(info.pieceLength))
    let within = Int(span % Int64(info.pieceLength))
    let take = min(length, info.pieceSize(piece) - within)
    return try? await storage.read(piece: piece, offset: within, length: take)
  }

  func fileInfo(_ index: Int) -> TorrentFile? {
    guard let info, info.files.indices.contains(index) else { return nil }
    return info.files[index]
  }

  func fileURL(_ index: Int) async -> URL? { await storage?.fileURL(index) }

  // MARK: Priorities and progress

  private func applyPiecePriorities() {
    guard let info, picker != nil else { return }
    let layout = StorageLayout(info: info)
    var values = [UInt8](repeating: 0, count: info.pieceCount)
    for (index, file) in info.files.enumerated() where !file.isPadding {
      guard let range = layout.pieceRange(ofFile: index) else { continue }
      let priority = UInt8(filePriorities[index].rawValue)
      guard priority > 0 else { continue }
      for piece in range where values[piece] < priority { values[piece] = priority }
    }
    picker!.setPriorities(values)
    var mask = Bitfield(count: info.pieceCount)
    for piece in 0..<info.pieceCount where values[piece] > 0 { mask[piece] = true }
    priorityMask = mask
  }

  private func recomputeWanted() {
    guard let info, let picker, let priorityMask else {
      wantedPieceBytes = 0
      haveWantedBytes = 0
      wantedFileBytes = 0
      return
    }
    var wanted: Int64 = 0
    var have: Int64 = 0
    for piece in 0..<info.pieceCount where priorityMask[piece] {
      let size = Int64(info.pieceSize(piece))
      wanted += size
      if picker.have[piece] { have += size }
    }
    wantedPieceBytes = wanted
    haveWantedBytes = have
    wantedFileBytes = info.files.indices.reduce(Int64(0)) {
      $0 + (filePriorities[$1] != .skip && !info.files[$1].isPadding ? info.files[$1].length : 0)
    }
  }

  // MARK: Persistence

  @discardableResult
  private func saveResume(includeMetainfo: Bool = false, thenClose: Bool = false) -> Task<Void, Never> {
    resumeDirty = false
    if let picker, let info {
      resume.have = picker.have.bytes
      resume.pieceCount = info.pieceCount
      resume.filePriorities = filePriorities.map(\.rawValue)
    }
    resume.peers = Array(peers.values.compactMap(\.connectableAddress).prefix(50))
    resume.magnetURI = currentMagnet
    resume.errorMessage = errorMessage
    let state = resume
    let metainfo = includeMetainfo || metainfoData != nil ? metainfoData : nil
    let id = self.id
    let persist = environment.persist
    let storage = self.storage
    let stream = self.stream
    return Task {
      // Make the verified data durable before recording it as downloaded.
      await storage?.flush()
      await persist(id, metainfo, nil, await Self.adding(stream, to: state))
      if thenClose { await storage?.closeAll() }
    }
  }

  /// Records what safely arrived at a destination. Pieces waiting in memory don't count.
  private static func adding(_ stream: StreamingStorage?, to resume: ResumeState) async -> ResumeState {
    guard let stream else { return resume }
    var resume = resume
    resume.stream = await stream.remember()
    resume.have = await stream.sent().bytes
    return resume
  }

  /// Flushes data and writes progress, returning once both are on disk (used at quit).
  func persistNow() async {
    if let picker, let info {
      resume.have = picker.have.bytes
      resume.pieceCount = info.pieceCount
      resume.filePriorities = filePriorities.map(\.rawValue)
    }
    resume.magnetURI = currentMagnet
    resume.errorMessage = errorMessage
    await storage?.flush()
    await environment.persist(id, metainfoData, nil, await Self.adding(stream, to: resume))
    await storage?.closeAll()
  }

  private var currentMagnet: String {
    var link = (try? MagnetLink("magnet:?xt=urn:btih:\(String(repeating: "0", count: 40))"))!
    link.infoHashes = infoHashes
    link.displayName = resume.name
    link.trackers = resume.trackers.flatMap { $0 }
    return link.uri
  }

  // MARK: Snapshots

  private func log(_ kind: ActivityEvent.Kind, _ message: String) {
    events.append(ActivityEvent(date: Date(), kind: kind, message: message))
    if events.count > 200 { events.removeFirst(events.count - 200) }
    switch kind {
    case .error: logger.error("\(self.resume.name, privacy: .public): \(message, privacy: .public)")
    default: logger.debug("\(self.resume.name, privacy: .public): \(message, privacy: .public)")
    }
  }

  private var activity: TorrentActivity {
    if errorMessage != nil { return .error }
    if checkProgress != nil { return .checking }
    if !isRunning {
      switch resume.userState {
      case .paused: return .paused
      case .stopped: return .stopped
      case .active: return isFinished ? .queuedForSeeding : .queuedForDownload
      }
    }
    if info == nil { return .fetchingMetadata }
    return isFinished ? .seeding : .downloading
  }

  func snapshot() -> TorrentSnapshot {
    ensurePrepared()
    var down = downloadMeter
    var up = uploadMeter
    let downloadRate = isRunning ? down.rate() : 0
    let uploadRate = isRunning ? up.rate() : 0
    var progress = info == nil ? 0 : (wantedPieceBytes == 0 ? 1 : Double(haveWantedBytes) / Double(wantedPieceBytes))
    // It's done when the last file has arrived, not when it's been downloaded.
    if resume.destination != nil, !isFinished { progress = min(progress, 0.999) }
    let remaining = max(wantedPieceBytes - haveWantedBytes, 0)
    let eta: TimeInterval? = (activity == .downloading && downloadRate > 512) ? Double(remaining) / downloadRate : nil
    let seeds = peers.values.filter(\.isSeed).count
    let totalSize = info?.totalSize ?? 0
    var snapshot = TorrentSnapshot(
      id: id, name: resume.name, activity: activity, hasMetadata: info != nil, progress: min(progress, 1),
      checkProgress: checkProgress, wantedSize: wantedFileBytes, totalSize: totalSize,
      completedSize: min(Int64(progress * Double(wantedFileBytes)), wantedFileBytes),
      downloadRate: downloadRate, uploadRate: uploadRate, eta: eta, connectedSeeds: seeds,
      connectedPeers: peers.count - seeds, swarmSeeds: swarm.seeders, swarmLeechers: swarm.leechers,
      uploadedTotal: resume.uploadedTotal, downloadedTotal: resume.downloadedTotal, ratio: ratio,
      addedDate: resume.addedDate, completedDate: resume.completedDate, savePath: resume.savePath,
      errorMessage: errorMessage, isPrivate: isPrivate, labels: resume.labels,
      trackerHosts: resume.trackers.flatMap { $0 }.compactMap { URL(string: $0)?.host }.reduce(into: []) {
        if !$0.contains($1) { $0.append($1) }
      },
      isSequential: resume.sequential, isForceStarted: resume.forceStart, queuePosition: resume.queuePosition,
      availability: picker?.distributedCopies ?? 0, infoHashV1: infoHashes.v1?.hexString, infoHashV2: infoHashes.v2?.hexString,
      version: info?.version, downloadLimit: resume.downloadLimit, uploadLimit: resume.uploadLimit, magnetURI: currentMagnet,
      priority: priority, ratioLimit: ratioLimit)
    snapshot.destination = resume.destination
    snapshot.notice = streamNotice
    return snapshot
  }

  func details() async -> TorrentDetails {
    let snapshot = snapshot()
    var files: [FileSnapshot] = []
    var pieces: PieceMapSnapshot?
    if let info, let picker {
      let layout = StorageLayout(info: info)
      for file in info.files where !file.isPadding {
        var done: Int64 = 0
        if let range = layout.pieceRange(ofFile: file.index) {
          for piece in range where picker.have[piece] {
            let start = max(Int64(piece) * Int64(info.pieceLength), file.offset)
            let end = min(Int64(piece) * Int64(info.pieceLength) + Int64(info.pieceSize(piece)), file.endOffset)
            done += max(end - start, 0)
          }
        }
        files.append(
          FileSnapshot(
            index: file.index, path: resume.renames[file.index] ?? file.path, length: file.length,
            progress: file.length == 0 ? 1 : Double(done) / Double(file.length), priority: filePriorities[file.index]))
      }
      var downloading: [Int: Double] = [:]
      for piece in picker.piecesInProgress { downloading[piece] = picker.progress(ofPiece: piece) }
      pieces = PieceMapSnapshot(
        pieceCount: info.pieceCount, pieceLength: info.pieceLength, have: picker.have, downloading: downloading,
        availability: picker.availability)
    }
    let peerSnapshots = peers.values.map { peer -> PeerSnapshot in
      var down = peer.downloadMeter
      var up = peer.uploadMeter
      return PeerSnapshot(
        address: peer.address, client: peer.client, progress: peer.bitfield?.fraction ?? (peer.pendingHaveAll == true ? 1 : 0),
        downloadRate: down.rate(), uploadRate: up.rate(), downloaded: peer.downloaded, uploaded: peer.uploaded,
        isEncrypted: peer.transport.isEncrypted, isIncoming: peer.isIncoming, source: peer.source,
        isChokingUs: peer.peerChoking, isInterestedInUs: peer.peerInterested, amChoking: peer.amChoking,
        amInterested: peer.amInterested, isSnubbed: peer.snubbed, isSeed: peer.isSeed, connectedSince: peer.connectedAt)
    }
    return TorrentDetails(
      snapshot: snapshot, files: files, peers: peerSnapshots.sorted { $0.downloadRate + $0.uploadRate > $1.downloadRate + $1.uploadRate },
      trackers: await trackers.allStatuses, pieces: pieces, events: events.reversed(), speedHistory: speedHistory,
      comment: trackersFromMetainfo?.comment, createdBy: trackersFromMetainfo?.createdBy,
      creationDate: trackersFromMetainfo?.creationDate, pieceLength: info?.pieceLength,
      contentURL: resume.destination == nil ? await storage?.contentURL : nil, wastedBytes: wastedBytes, hashFailures: hashFailures)
  }
}
