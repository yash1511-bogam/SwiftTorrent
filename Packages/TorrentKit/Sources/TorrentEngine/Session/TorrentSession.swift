import Foundation
import Network
import OSLog
import Synchronization

public struct SessionUpdate: Sendable {
  public var torrents: [TorrentSnapshot]
  public var statistics: SessionStatistics

  public init(torrents: [TorrentSnapshot], statistics: SessionStatistics) {
    self.torrents = torrents
    self.statistics = statistics
  }
}

public enum SessionError: Error, LocalizedError, Sendable {
  case duplicate(String)
  case notFound
  case invalidTorrent(String)

  public var errorDescription: String? {
    switch self {
    case .duplicate(let name): String(localized: "“\(name)” is already in your transfers.")
    case .notFound: String(localized: "The torrent no longer exists.")
    case .invalidTorrent(let why): why
    }
  }
}

/// The BitTorrent engine's entry point. The app talks only to this actor.
public actor TorrentSession {
  public nonisolated let events: AsyncStream<SessionEvent>
  private let eventContinuation: AsyncStream<SessionEvent>.Continuation
  private var updateContinuations: [UUID: AsyncStream<SessionUpdate>.Continuation] = [:]

  private let configurationBox: Locked<SessionConfiguration>
  private let portBox = Locked<UInt16>(0)
  private let mseTable = Locked<[Data: Data]>([:])
  private let networkAvailable = Locked<Bool>(true)
  private var pathMonitor: NWPathMonitor?
  private var controllers: [TorrentID: TorrentController] = [:]
  private var order: [TorrentID] = []
  private let database: ResumeDatabase
  private let destinations = Locked<@Sendable (String) -> TorrentDestinationResult>({ _ in .unavailable(message: "") })
  private let peerID = PeerIdentity.generate()
  private let globalDownload = RateLimiter()
  private let globalUpload = RateLimiter()
  private let connections: ConnectionBudget
  private var dht: DHTNode?
  private var lpd: LocalPeerDiscovery?
  private var listener: NWListener?
  private var streamServer: StreamServer?
  private var loopTask: Task<Void, Never>?
  private var wakeContinuation: CheckedContinuation<Void, Never>?
  private var needsQueueUpdate = true
  private var lastPublished: SessionUpdate?
  /// How many calls to `remove` are under way.
  private var removals = 0
  private var statistics = SessionStatistics()
  private var allTimeBase: (down: Int64, up: Int64) = (0, 0)
  private var lastLPD = ContinuousClock.now - .seconds(600)
  private var lastScheduleCheck = ContinuousClock.now - .seconds(600)
  private var scheduleActive = false
  private var started = false
  private let logger = Logger(subsystem: "Swirl", category: "Session")

  public init(configuration: SessionConfiguration, databaseURL: URL) {
    configurationBox = Locked(configuration)
    connections = ConnectionBudget(limit: configuration.maxConnections)
    database = ResumeDatabase(url: databaseURL)
    (events, eventContinuation) = AsyncStream<SessionEvent>.makeStream(bufferingPolicy: .bufferingNewest(100))
  }

  /// Tells how to reach the places that torrents can go to instead of this Mac. Call it before `start`.
  public nonisolated func setDestinations(_ find: @escaping @Sendable (String) -> TorrentDestinationResult) {
    destinations.withLock { $0 = find }
  }

  /// Looks for the places that these torrents go to again. Those whose place is gone stop, and say why.
  public func destinationsChanged(for ids: [TorrentID]) async {
    for id in ids { await controllers[id]?.destinationChanged() }
  }

  public var configuration: SessionConfiguration { configurationBox.withLock { $0 } }

  /// The TCP port accepting peer connections.
  public var listeningPort: UInt16 { portBox.withLock { $0 } }

  // MARK: Startup and shutdown

  public func start() async {
    guard !started else { return }
    started = true
    if let data = await database.value(for: "stats"), let totals = try? JSONDecoder().decode([Int64].self, from: data),
      totals.count == 2
    {
      allTimeBase = (totals[0], totals[1])
    }
    applyLimits()
    await startListener()
    let knownNodes =
      (await database.value(for: "dht.nodes")).flatMap { try? JSONDecoder().decode([PeerAddress].self, from: $0) } ?? []
    if configuration.dhtEnabled { await startDHT(knownNodes: knownNodes) }
    if configuration.lpdEnabled { startLPD() }

    for stored in await database.loadAll() {
      do {
        try restore(stored)
      } catch {
        logger.error("Could not restore \(stored.id.rawValue): \(error.localizedDescription)")
      }
    }
    startPathMonitor()
    loopTask = Task { [weak self] in await self?.runLoop() }
  }

  /// Watches connectivity so transfers pause connection attempts while offline and resume
  /// immediately when the network returns.
  private func startPathMonitor() {
    let monitor = NWPathMonitor()
    monitor.pathUpdateHandler = { [weak self] path in
      let available = path.status == .satisfied
      Task { await self?.networkChanged(available: available) }
    }
    monitor.start(queue: DispatchQueue(label: "Swirl.path"))
    pathMonitor = monitor
  }

  private func networkChanged(available: Bool) async {
    let wasAvailable = networkAvailable.withLock { state -> Bool in
      defer { state = available }
      return state
    }
    guard available, !wasAvailable else { return }
    logger.info("Network restored")
    for id in order { await controllers[id]?.networkRestored() }
  }

  public func shutdown() async {
    loopTask?.cancel()
    loopTask = nil
    pathMonitor?.cancel()
    wake()
    // A removal that's under way still has files to delete.
    for _ in 0..<500 where removals > 0 { try? await Task.sleep(for: .milliseconds(10)) }
    let announcements = await withTaskGroup(of: Task<Void, Never>?.self) { group in
      for id in order {
        guard let controller = controllers[id] else { continue }
        group.addTask {
          let stopping = await controller.stop(announce: true)
          await stopping?.save.value
          await controller.persistNow()
          return stopping?.announce
        }
      }
      var tasks: [Task<Void, Never>] = []
      for await task in group { if let task { tasks.append(task) } }
      return tasks
    }
    if let dht {
      let nodes = await dht.exportNodes()
      if let data = try? JSONEncoder().encode(nodes) { await database.setValue(data, for: "dht.nodes") }
      await dht.stop()
    }
    await saveTotals().value
    lpd?.close()
    listener?.cancel()
    await streamServer?.stop()
    // Everything is saved. Trackers get a moment to hear that transfers stopped, but no longer.
    await Self.wait(for: announcements, atMost: .milliseconds(300))
    await database.close()
    for (_, continuation) in updateContinuations { continuation.finish() }
    eventContinuation.finish()
  }

  // MARK: Adding and removing

  @discardableResult
  public func add(torrentFile data: Data, options: AddTorrentOptions = AddTorrentOptions()) async throws -> TorrentID {
    let metainfo: Metainfo
    do {
      metainfo = try Metainfo(data: data)
    } catch {
      throw SessionError.invalidTorrent(error.localizedDescription)
    }
    let id = metainfo.info.infoHashes.id
    if let existing = controllers[id] {
      // Merge trackers into the existing torrent, like other clients do.
      for url in metainfo.trackerTiers.flatMap({ $0 }) { await existing.addTracker(url) }
      throw SessionError.duplicate(metainfo.info.name)
    }
    var resume = makeResume(name: metainfo.info.name, options: options)
    if !options.filePriorities.isEmpty {
      var priorities = Array(repeating: FilePriority.normal.rawValue, count: metainfo.info.files.count)
      for (index, priority) in options.filePriorities where priorities.indices.contains(index) {
        priorities[index] = priority.rawValue
      }
      resume.filePriorities = priorities
    }
    resume.trackers = metainfo.trackerTiers
    let controller = TorrentController(
      infoHashes: metainfo.info.infoHashes, metainfo: metainfo, rawInfo: nil, resume: resume, magnet: nil,
      environment: environment())
    register(controller, id: id, wire: metainfo.info.infoHashes)
    await database.add(id: id, metainfo: data, rawInfo: nil, resume: resume)
    // Existing data (re-adding a finished download) is found by a quick check.
    if !options.skipHashCheck, options.destination == nil, await Self.contentExists(info: metainfo.info, saveDirectory: URL(filePath: resume.savePath)) {
      await controller.recheck()
    }
    eventContinuation.yield(.added(id))
    requestQueueUpdate()
    return id
  }

  @discardableResult
  public func add(magnet: String, options: AddTorrentOptions = AddTorrentOptions()) async throws -> TorrentID {
    let link: MagnetLink
    do {
      link = try MagnetLink(magnet)
    } catch {
      throw SessionError.invalidTorrent(error.localizedDescription)
    }
    let id = link.infoHashes.id
    if let existing = controllers[id] {
      for url in link.trackers { await existing.addTracker(url) }
      throw SessionError.duplicate(link.displayName ?? id.rawValue)
    }
    var resume = makeResume(name: link.displayName ?? id.rawValue, options: options)
    resume.trackers = link.trackers.map { [$0] }
    resume.magnetURI = link.uri
    let controller = TorrentController(
      infoHashes: link.infoHashes, metainfo: nil, rawInfo: nil, resume: resume, magnet: link, environment: environment())
    register(controller, id: id, wire: link.infoHashes)
    await database.add(id: id, metainfo: nil, rawInfo: nil, resume: resume)
    eventContinuation.yield(.added(id))
    requestQueueUpdate()
    return id
  }

  private func makeResume(name: String, options: AddTorrentOptions) -> ResumeState {
    let config = configuration
    var resume = ResumeState(name: name, savePath: (options.saveDirectory ?? config.downloadDirectory).path)
    resume.destination = options.destination
    resume.userState = options.startPaused || !config.startTorrentsAutomatically ? .paused : .active
    resume.sequential = options.sequential
    resume.labels = options.labels
    resume.priority = options.priority == .normal ? nil : options.priority.rawValue
    resume.queuePosition = order.count
    resume.ratioLimit = config.defaultRatioLimit
    resume.seedTimeLimitMinutes = config.defaultSeedTimeLimitMinutes
    return resume
  }

  private func restore(_ stored: StoredTorrent) throws {
    let metainfo = try stored.metainfo.map { try Metainfo(data: $0) }
    let info = try stored.rawInfo.map { try TorrentInfo.parse(rawInfo: $0) }
    let magnet = stored.resume.magnetURI.flatMap { try? MagnetLink($0) }
    guard let hashes = metainfo?.info.infoHashes ?? info?.infoHashes ?? magnet?.infoHashes else {
      throw SessionError.invalidTorrent(String(localized: "Missing metadata"))
    }
    let controller = TorrentController(
      infoHashes: hashes, metainfo: metainfo, rawInfo: info, resume: stored.resume, magnet: metainfo == nil ? magnet : nil,
      environment: environment())
    register(controller, id: stored.id, wire: hashes)
  }

  private func register(_ controller: TorrentController, id: TorrentID, wire hashes: InfoHashes) {
    controllers[id] = controller
    if !order.contains(id) { order.append(id) }
    mseTable.withLock { table in
      for hash in [hashes.v1, hashes.v2Truncated].compactMap({ $0 }) {
        table[Hashing.sha1(Data("req2".utf8) + hash)] = hash
      }
    }
  }

  public func remove(_ ids: [TorrentID], deleteData: Bool) async {
    removals += 1
    defer { removals -= 1 }
    for id in ids {
      guard let controller = controllers.removeValue(forKey: id) else { continue }
      order.removeAll { $0 == id }
      // Before anything that takes longer, so that it's gone even if the app quits now.
      await database.delete(id: id)
      let stopping = await controller.stop(announce: true)
      await stopping?.save.value
      if deleteData { await controller.deleteData() }
      let hashes = controller.infoHashes
      mseTable.withLock { table in
        for hash in [hashes.v1, hashes.v2Truncated].compactMap({ $0 }) {
          table[Hashing.sha1(Data("req2".utf8) + hash)] = nil
        }
      }
      eventContinuation.yield(.removed(id))
    }
    requestQueueUpdate()
  }

  private static func contentExists(info: TorrentInfo, saveDirectory: URL) async -> Bool {
    let url = info.isMultiFile ? saveDirectory.appending(path: info.name) : saveDirectory.appending(path: info.files[0].name)
    return FileManager.default.fileExists(atPath: url.path)
  }

  // MARK: Torrent control

  public func pause(_ ids: [TorrentID]) async {
    for id in ids { await controllers[id]?.setUserState(.paused) }
    requestQueueUpdate()
  }

  public func resume(_ ids: [TorrentID]) async {
    for id in ids { await controllers[id]?.setUserState(.active, force: false) }
    requestQueueUpdate()
  }

  public func stop(_ ids: [TorrentID]) async {
    for id in ids { await controllers[id]?.setUserState(.stopped) }
    requestQueueUpdate()
  }

  public func forceStart(_ ids: [TorrentID]) async {
    for id in ids { await controllers[id]?.setUserState(.active, force: true) }
    requestQueueUpdate()
  }

  public func pauseAll() async { await pause(order) }
  public func resumeAll() async { await resume(order) }

  public func recheck(_ ids: [TorrentID]) async {
    for id in ids { await controllers[id]?.recheck() }
    wake()
  }

  public func reannounce(_ ids: [TorrentID]) async {
    for id in ids { await controllers[id]?.reannounce() }
  }

  public func move(_ id: TorrentID, to directory: URL) async throws {
    guard let controller = controllers[id] else { throw SessionError.notFound }
    try await controller.move(to: directory)
  }

  public func rename(_ id: TorrentID, to name: String) async throws {
    try await controllers[id]?.rename(to: name)
  }

  public func renameFile(_ id: TorrentID, index: Int, to name: String) async throws {
    try await controllers[id]?.renameFile(index, to: name)
  }

  public func setFilePriorities(_ id: TorrentID, _ priorities: [Int: FilePriority]) async {
    await controllers[id]?.setFilePriorities(priorities)
    requestQueueUpdate()
  }

  public func setSequential(_ ids: [TorrentID], _ sequential: Bool) async {
    for id in ids { await controllers[id]?.setSequential(sequential) }
  }

  public func setLimits(_ id: TorrentID, download: Int?, upload: Int?) async {
    await controllers[id]?.setLimits(download: download, upload: upload)
  }

  public func setSeedingGoals(_ id: TorrentID, ratio: Double?, minutes: Int?) async {
    await controllers[id]?.setSeedingGoals(ratio: ratio, minutes: minutes)
    requestQueueUpdate()
  }

  public func setPriority(_ ids: [TorrentID], _ priority: TransferPriority) async {
    for id in ids { await controllers[id]?.setPriority(priority) }
    requestQueueUpdate()
  }

  public func setLabels(_ id: TorrentID, _ labels: [String]) async {
    await controllers[id]?.setLabels(labels)
  }

  public func addTracker(_ id: TorrentID, url: String) async {
    await controllers[id]?.addTracker(url)
  }

  public func removeTracker(_ id: TorrentID, url: String) async {
    await controllers[id]?.removeTracker(url)
  }

  public func addPeer(_ id: TorrentID, address: PeerAddress) async {
    await controllers[id]?.addPeer(address)
  }

  /// Moves torrents within the queue (lower positions start first).
  public func moveInQueue(_ ids: [TorrentID], to position: Int) {
    let moving = order.filter { ids.contains($0) }
    order.removeAll { ids.contains($0) }
    let target = min(max(position, 0), order.count)
    order.insert(contentsOf: moving, at: target)
    requestQueueUpdate()
  }

  public func details(for id: TorrentID) async -> TorrentDetails? {
    await controllers[id]?.details()
  }

  public func magnetURI(for id: TorrentID) async -> String? {
    await controllers[id]?.snapshot().magnetURI
  }

  public func fileURL(for id: TorrentID, file index: Int) async -> URL? {
    await controllers[id]?.fileURL(index)
  }

  // MARK: Configuration

  public func updateConfiguration(_ new: SessionConfiguration) async {
    let old = configurationBox.withLock { config in
      let previous = config
      config = new
      return previous
    }
    connections.setLimit(new.maxConnections)
    applyLimits()
    if new.schedule != old.schedule { lastScheduleCheck = .now - .seconds(60) }
    if new.listenPort != old.listenPort {
      listener?.cancel()
      listener = nil
      await startListener()
      if let dht {
        await dht.stop()
        self.dht = nil
      }
    }
    if new.dhtEnabled, dht == nil { await startDHT(knownNodes: []) }
    if !new.dhtEnabled, let dht {
      await dht.stop()
      self.dht = nil
    }
    if new.lpdEnabled, lpd == nil { startLPD() }
    if !new.lpdEnabled { lpd?.close(); lpd = nil }
    requestQueueUpdate()
  }

  public func setAlternativeSpeeds(_ enabled: Bool) {
    configurationBox.withLock { $0.alternativeSpeedsEnabled = enabled }
    applyLimits()
    wake()
  }

  private func applyLimits() {
    let config = configuration
    globalDownload.setRate(config.effectiveDownloadLimit)
    globalUpload.setRate(config.effectiveUploadLimit)
  }

  private func environment() -> TorrentEnvironment {
    let configurationBox = self.configurationBox
    let portBox = self.portBox
    let continuation = eventContinuation
    let database = self.database
    return TorrentEnvironment(
      peerID: peerID, globalDownload: globalDownload, globalUpload: globalUpload, connections: connections, dht: dht,
      listenPort: { portBox.withLock { $0 } },
      isNetworkAvailable: { [networkAvailable] in networkAvailable.withLock { $0 } },
      configuration: { configurationBox.withLock { $0 } },
      emit: { continuation.yield($0) },
      stateChanged: { [weak self] in
        guard let self else { return }
        Task { await self.requestQueueUpdate() }
      },
      persist: { id, metainfo, rawInfo, resume in
        await database.save(id: id, metainfo: metainfo, rawInfo: rawInfo, resume: resume)
      },
      destination: { [destinations] id in destinations.withLock { $0 }(id) })
  }

  // MARK: Updates

  /// A stream of snapshots, sent when something changes (about once a second while active).
  public func updates() -> AsyncStream<SessionUpdate> {
    let (stream, continuation) = AsyncStream<SessionUpdate>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let id = UUID()
    updateContinuations[id] = continuation
    continuation.onTermination = { [weak self] _ in
      Task { await self?.removeSubscriber(id) }
    }
    if let lastPublished { continuation.yield(lastPublished) }
    wake()
    return stream
  }

  private func removeSubscriber(_ id: UUID) { updateContinuations[id] = nil }

  private func requestQueueUpdate() {
    needsQueueUpdate = true
    wake()
  }

  private func wake() {
    wakeContinuation?.resume()
    wakeContinuation = nil
  }

  private func runLoop() async {
    while !Task.isCancelled {
      let anyActive = await refresh()
      if needsQueueUpdate { continue }  // changed while refreshing; apply it right away
      if anyActive {
        try? await Task.sleep(for: .seconds(1))
      } else {
        // Nothing is transferring: sleep until something changes (or a schedule check is due).
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
          wakeContinuation = continuation
          Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            await self?.wake()
          }
        }
      }
    }
  }

  /// Applies the queue, refreshes snapshots and publishes an update. Returns whether any
  /// torrent is active (so the loop knows whether to keep ticking).
  private func refresh() async -> Bool {
    let now = ContinuousClock.now
    if let schedule = configuration.schedule, now - lastScheduleCheck > .seconds(20) {
      lastScheduleCheck = now
      let active = schedule.isActive(at: Date())
      if active != scheduleActive {
        scheduleActive = active
        configurationBox.withLock { $0.alternativeSpeedsEnabled = active }
        applyLimits()
      }
    } else if configuration.schedule == nil {
      scheduleActive = false
    }
    if needsQueueUpdate {
      needsQueueUpdate = false
      await manageQueue()
    }

    var snapshots: [TorrentSnapshot] = []
    snapshots.reserveCapacity(order.count)
    for id in order {
      if let controller = controllers[id] { snapshots.append(await controller.snapshot()) }
    }
    let anyActive = snapshots.contains { $0.activity.isActive }

    if configuration.lpdEnabled, let lpd, now - lastLPD > .seconds(300) {
      lastLPD = now
      var hashes: [Data] = []
      for id in order {
        guard let controller = controllers[id], await controller.isRunning, await !controller.isPrivate else { continue }
        hashes.append(controller.infoHashes.wire)
      }
      if !hashes.isEmpty { lpd.announce(infoHashes: hashes, listenPort: portBox.withLock { $0 }) }
    }

    await allocateBandwidth()

    var stats = statistics
    stats.downloadRate = snapshots.reduce(0) { $0 + $1.downloadRate }
    stats.uploadRate = snapshots.reduce(0) { $0 + $1.uploadRate }
    let downloadedNow = snapshots.reduce(Int64(0)) { $0 + $1.downloadedTotal }
    let uploadedNow = snapshots.reduce(Int64(0)) { $0 + $1.uploadedTotal }
    if statistics.sessionDownloaded == 0, statistics.sessionUploaded == 0, lastPublished == nil {
      sessionBase = (downloadedNow, uploadedNow)
    }
    stats.sessionDownloaded = max(downloadedNow - sessionBase.down, 0)
    stats.sessionUploaded = max(uploadedNow - sessionBase.up, 0)
    stats.allTimeDownloaded = allTimeBase.down + stats.sessionDownloaded
    stats.allTimeUploaded = allTimeBase.up + stats.sessionUploaded
    stats.dhtNodes = await dht?.nodeCount ?? 0
    stats.listenPort = portBox.withLock { $0 }
    stats.isListening = listener?.state == .ready
    stats.alternativeSpeedsActive = configuration.alternativeSpeedsEnabled
    stats.isScheduleActive = scheduleActive
    stats.connectedPeers = connections.used
    statistics = stats

    let update = SessionUpdate(torrents: snapshots, statistics: stats)
    if lastPublished?.torrents != update.torrents || lastPublished?.statistics != update.statistics {
      lastPublished = update
      for (_, continuation) in updateContinuations { continuation.yield(update) }
    }
    if anyActive, now - lastTotalsSave > .seconds(60) {
      lastTotalsSave = now
      saveTotals()
    }
    return anyActive
  }

  /// Shares the global limits between running transfers by priority (work-conserving).
  private func allocateBandwidth() async {
    let config = configuration
    var running: [(controller: TorrentController, priority: TransferPriority, use: (download: Double, upload: Double, wantsDownload: Bool, wantsUpload: Bool), shares: (Int?, Int?))] = []
    for id in order {
      guard let controller = controllers[id], await controller.isRunning else { continue }
      running.append((controller, await controller.priority, await controller.bandwidthUse,
        (await controller.downloadShare, await controller.uploadShare)))
    }
    func shares(limit: Int?, isDownload: Bool) -> [Int?] {
      guard let limit else { return running.map { _ in nil } }
      let claims = running.map { entry -> BandwidthAllocator.Claim in
        let wants = isDownload ? entry.use.wantsDownload : entry.use.wantsUpload
        let rate = isDownload ? entry.use.download : entry.use.upload
        let current = isDownload ? entry.shares.0 : entry.shares.1
        guard wants else { return BandwidthAllocator.Claim(weight: entry.priority.weight, demand: 0) }
        // A transfer running at its share could use more; otherwise it needs a bit above its rate.
        let saturated = current.map { rate >= Double($0) * 0.85 } ?? true
        return BandwidthAllocator.Claim(weight: entry.priority.weight, demand: saturated ? .infinity : max(rate * 1.25, 32 * 1024))
      }
      return BandwidthAllocator.allocate(limit: Double(limit), claims: claims).map { max(Int($0), 8 * 1024) }
    }
    let downloadShares = shares(limit: config.effectiveDownloadLimit, isDownload: true)
    let uploadShares = shares(limit: config.effectiveUploadLimit, isDownload: false)
    for (index, entry) in running.enumerated() {
      await entry.controller.setBandwidthShare(download: downloadShares[index], upload: uploadShares[index])
    }
  }

  private var sessionBase: (down: Int64, up: Int64) = (0, 0)
  private var lastTotalsSave = ContinuousClock.now

  @discardableResult
  private func saveTotals() -> Task<Void, Never> {
    let totals = [statistics.allTimeDownloaded, statistics.allTimeUploaded]
    let database = self.database
    return Task {
      guard let data = try? JSONEncoder().encode(totals) else { return }
      await database.setValue(data, for: "stats")
    }
  }

  private static func wait(for tasks: [Task<Void, Never>], atMost limit: Duration) async {
    guard !tasks.isEmpty else { return }
    let (finished, done) = AsyncStream<Void>.makeStream()
    let all = Task {
      for task in tasks { await task.value }
      done.finish()
    }
    let timer = Task {
      try? await Task.sleep(for: limit)
      done.finish()
    }
    for await _ in finished {}
    all.cancel()
    timer.cancel()
  }

  /// Decides which torrents run, honouring force-start, queue limits and seeding goals.
  private func manageQueue() async {
    let config = configuration
    var downloads = 0
    var seeds = 0
    var total = 0
    var ranked: [(id: TorrentID, position: Int, priority: TransferPriority)] = []
    for (position, id) in order.enumerated() {
      guard let controller = controllers[id] else { continue }
      await controller.setQueuePosition(position)
      ranked.append((id, position, await controller.priority))
    }
    ranked.sort { $0.priority != $1.priority ? $0.priority > $1.priority : $0.position < $1.position }
    for (id, _, _) in ranked {
      guard let controller = controllers[id] else { continue }
      let state = await controller.userState
      let forced = await controller.isForceStarted
      let finished = await controller.isFinished
      let failed = await controller.hasError
      if finished, state == .active, !forced {
        let ratioLimit = await controller.ratioLimit
        let timeLimit = await controller.seedTimeLimitMinutes
        if let ratioLimit, await controller.ratio >= ratioLimit {
          await controller.setUserState(.stopped)
          await controller.stop()
          continue
        }
        if let timeLimit, await controller.seedingMinutes >= timeLimit {
          await controller.setUserState(.stopped)
          await controller.stop()
          continue
        }
      }
      var run = false
      if state == .active, !failed {
        if forced {
          run = true
        } else if finished {
          run = seeds < config.maxActiveSeeds && total < config.maxActiveTorrents
        } else {
          run = downloads < config.maxActiveDownloads && total < config.maxActiveTorrents
        }
      }
      if run {
        if finished { seeds += 1 } else { downloads += 1 }
        total += 1
        await controller.start()
      } else {
        await controller.stop()
      }
    }
  }

  // MARK: Networking

  private func startListener() async {
    let config = configuration
    var port = config.listenPort
    if config.randomizePortOnLaunch || port == 0 { port = UInt16.random(in: 49152...65000) }
    for attempt in 0..<5 {
      let candidate = attempt == 0 ? port : UInt16.random(in: 49152...65000)
      guard let nwPort = NWEndpoint.Port(rawValue: candidate),
        let listener = try? NWListener(using: TCPChannel.parameters(timeout: 10), on: nwPort)
      else { continue }
      listener.newConnectionHandler = { [weak self] connection in
        guard let self else {
          connection.cancel()
          return
        }
        Task.detached(priority: .utility) { await self.acceptIncoming(connection) }
      }
      // Wait until the port is actually bound; a port in use fails here, not at creation.
      let (states, continuation) = AsyncStream<Bool>.makeStream()
      listener.stateUpdateHandler = { [weak self] state in
        switch state {
        case .ready: continuation.yield(true)
        case .failed:
          continuation.yield(false)
          Task { await self?.listenerFailed() }
        case .cancelled: continuation.yield(false)
        default: break
        }
      }
      listener.start(queue: DispatchQueue(label: "Swirl.listener"))
      var ready = false
      for await state in states {
        ready = state
        break
      }
      continuation.finish()
      guard ready else {
        listener.cancel()
        continue
      }
      self.listener = listener
      portBox.withLock { $0 = candidate }
      logger.info("Listening on port \(candidate)")
      return
    }
    logger.error("Could not open a listening port")
  }

  private func listenerFailed() {
    logger.error("Listener failed")
  }

  private nonisolated func acceptIncoming(_ connection: NWConnection) async {
    guard connections.reserve() else {
      connection.cancel()
      return
    }
    let channel = TCPChannel(accepted: connection)
    do {
      try await channel.open(timeout: .seconds(10))
      let limit = channel.closeAfter(.seconds(15))
      defer { limit.cancel() }
      let first = try await channel.receive(exactly: 20)
      let transport: PeerTransport
      let handshake: Handshake
      let encryption = configurationBox.withLock { $0.encryption }
      if first.first == 19, first.dropFirst() == Handshake.protocolString {
        guard encryption != .require else { throw ChannelError.protocolViolation("plaintext refused") }
        transport = PeerTransport(channel: channel)
        handshake = try Handshake.decode(first + (try await channel.receive(exactly: 48)))
      } else {
        guard encryption != .disabled else { throw ChannelError.protocolViolation("encryption disabled") }
        let table = mseTable
        let (encrypted, _) = try await MSE.respond(
          channel: channel, firstBytes: first, allowPlaintext: encryption == .prefer,
          lookup: { req2 in table.withLock { $0[req2] } })
        transport = encrypted
        handshake = try Handshake.decode(try await transport.read(exactly: Handshake.length))
      }
      guard let controller = await controller(forWireHash: handshake.infoHash), await controller.acceptsIncoming,
        let address = channel.remoteAddress
      else {
        throw ChannelError.protocolViolation("no matching torrent")
      }
      await controller.attach(transport: transport, handshake: handshake, address: address, incoming: true, source: .incoming)
    } catch {
      Trace.log("incoming failed: \(error)")
      channel.close()
      connections.release()
    }
  }

  private func controller(forWireHash hash: Data) -> TorrentController? {
    controllers.values.first { $0.infoHashes.matches(wireHash: hash) }
  }

  private func startDHT(knownNodes: [PeerAddress]) async {
    let node = DHTNode()
    await node.start(port: portBox.withLock { $0 }, knownNodes: knownNodes)
    guard await node.isRunning else { return }
    dht = node
    // Existing controllers keep the DHT they were created with; new ones get this node.
  }

  private func startLPD() {
    do {
      lpd = try LocalPeerDiscovery { [weak self] hash, peer in
        Task { await self?.localPeerFound(hash: hash, peer: peer) }
      }
    } catch {
      logger.notice("Local Peer Discovery unavailable: \(String(describing: error))")
    }
  }

  private func localPeerFound(hash: Data, peer: PeerAddress) async {
    guard let controller = controller(forWireHash: hash), await !controller.isPrivate else { return }
    await controller.discoveredLocalPeer(peer)
  }

  // MARK: Streaming

  /// A local HTTP URL that serves a file while it downloads, prioritizing what's being played.
  public func streamURL(for id: TorrentID, file index: Int) async -> URL? {
    guard let controller = controllers[id], let file = await controller.fileInfo(index) else { return nil }
    if streamServer == nil {
      let server = StreamServer { [weak self] id in await self?.controllers[id] }
      await server.start()
      streamServer = server
    }
    guard let port = await streamServer?.port else { return nil }
    let name = file.name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "file"
    return URL(string: "http://127.0.0.1:\(port)/\(id.rawValue)/\(index)/\(name)")
  }

  /// How many bytes are ready to play ahead of `offset`, for buffering feedback.
  public func bufferedBytes(for id: TorrentID, file index: Int, from offset: Int64) async -> Int64 {
    await controllers[id]?.contiguousBytes(file: index, from: offset) ?? 0
  }

  public func prioritizeForPlayback(_ id: TorrentID, file index: Int, offset: Int64) async {
    await controllers[id]?.focusStreaming(file: index, offset: offset)
  }
}
