import AppKit
import Foundation
import Observation
import TorrentEngine

/// Built-in transfer filters shown in the sidebar.
enum TransferFilter: String, CaseIterable, Identifiable, Hashable, Codable {
  case all, downloading, seeding, completed, active, paused, queued, checking, errors

  var id: String { rawValue }

  var title: String {
    switch self {
    case .all: String(localized: "All Transfers")
    case .downloading: String(localized: "Downloading")
    case .seeding: String(localized: "Seeding")
    case .completed: String(localized: "Completed")
    case .active: String(localized: "Active")
    case .paused: String(localized: "Paused")
    case .queued: String(localized: "Queued")
    case .checking: String(localized: "Checking")
    case .errors: String(localized: "Errors")
    }
  }

  var systemImage: String {
    switch self {
    case .all: "tray.full"
    case .downloading: "arrow.down.circle"
    case .seeding: "arrow.up.circle"
    case .completed: "checkmark.circle"
    case .active: "bolt"
    case .paused: "pause.circle"
    case .queued: "clock"
    case .checking: "arrow.clockwise.circle"
    case .errors: "exclamationmark.triangle"
    }
  }

  func matches(_ t: TorrentSnapshot) -> Bool {
    switch self {
    case .all: true
    case .downloading: t.activity == .downloading || t.activity == .fetchingMetadata || t.activity == .queuedForDownload
    case .seeding: t.activity == .seeding
    case .completed: t.isComplete
    case .active: t.downloadRate >= 1 || t.uploadRate >= 1 || t.activity == .checking || t.activity == .fetchingMetadata
    case .paused: t.activity == .paused || t.activity == .stopped
    case .queued: t.activity.isQueued
    case .checking: t.activity == .checking
    case .errors: t.activity == .error
    }
  }
}

enum SidebarItem: Hashable, Codable {
  case filter(TransferFilter)
  case label(String)
  case tracker(String)
  case feeds
  case feed(UUID)

  var isTransferList: Bool {
    switch self {
    case .feeds, .feed: false
    default: true
    }
  }
}

struct PresentedError: Identifiable {
  let id = UUID()
  var title: String
  var message: String
}

/// A torrent file waiting for the user to confirm its options.
struct PendingTorrent: Identifiable {
  let id = UUID()
  var data: Data
  var metainfo: Metainfo
  var sourceName: String
}

struct RemovalRequest: Identifiable {
  let id = UUID()
  var ids: [TorrentID]
  var deleteData: Bool
  var names: [String]
}

extension TorrentSnapshot {
  var canResume: Bool { activity == .paused || activity == .stopped || activity == .error }
  var canPause: Bool { !canResume }
}

/// The app's view of the engine: snapshots, selection, filters and user actions.
@Observable
@MainActor
final class TorrentStore {
  @ObservationIgnored let session: TorrentSession
  @ObservationIgnored let settings: AppSettings
  @ObservationIgnored var onUpdate: ((SessionUpdate) -> Void)?
  @ObservationIgnored var onCompletion: ((TorrentID, String) -> Void)?
  @ObservationIgnored var onFailure: ((TorrentID, String, String) -> Void)?
  @ObservationIgnored private var updatesTask: Task<Void, Never>?
  @ObservationIgnored private var eventsTask: Task<Void, Never>?

  private(set) var torrents: [TorrentSnapshot] = []
  private(set) var statistics = SessionStatistics()
  private(set) var filterCounts: [TransferFilter: Int] = [:]
  private(set) var labels: [(name: String, count: Int)] = []
  private(set) var trackers: [(host: String, count: Int)] = []
  private(set) var hasLoaded = false

  var sidebarSelection: SidebarItem? = .filter(.all)
  var selection: Set<TorrentID> = []
  var searchText = ""
  var presentedError: PresentedError?
  var pendingTorrents: [PendingTorrent] = []
  var isImportingTorrentFile = false
  var isAddingMagnet = false
  var magnetDraft = ""
  var isCreatingTorrent = false
  var isAddingFeed = false
  var removalRequest: RemovalRequest?
  var labelEditorTarget: [TorrentID]?
  /// Incremented to move keyboard focus to the search field (⌘F).
  var searchFocusRequest = 0

  init(session: TorrentSession, settings: AppSettings) {
    self.session = session
    self.settings = settings
  }

  func start() {
    let session = self.session
    updatesTask = Task { [weak self] in
      await session.start()
      for await update in await session.updates() {
        self?.apply(update)
      }
    }
    eventsTask = Task { [weak self] in
      for await event in session.events {
        self?.handle(event)
      }
    }
  }

  /// Sample data shown instead of live transfers (Debug builds only).
  @ObservationIgnored private(set) var isShowingSamples = false

  #if DEBUG
  func showSamples() {
    isShowingSamples = true
    var stats = SessionStatistics()
    stats.downloadRate = 24_700_000
    stats.uploadRate = 4_070_000
    stats.sessionDownloaded = 38_400_000_000
    stats.sessionUploaded = 9_800_000_000
    stats.isListening = true
    stats.listenPort = 51413
    stats.dhtNodes = 312
    apply(SessionUpdate(torrents: TorrentSnapshot.samples, statistics: stats), fromSamples: true)
  }
  #endif

  /// Full details for the inspector.
  func details(for id: TorrentID) async -> TorrentDetails? {
    if isShowingSamples, let sample = torrents.first(where: { $0.id == id }) { return .sample(for: sample) }
    return await session.details(for: id)
  }

  private func apply(_ update: SessionUpdate, fromSamples: Bool = false) {
    if isShowingSamples, !fromSamples { return }
    torrents = update.torrents
    statistics = update.statistics
    hasLoaded = true
    var counts: [TransferFilter: Int] = [:]
    for filter in TransferFilter.allCases { counts[filter] = update.torrents.filter(filter.matches).count }
    filterCounts = counts
    var labelCounts: [String: Int] = [:]
    var trackerCounts: [String: Int] = [:]
    for torrent in update.torrents {
      for label in torrent.labels { labelCounts[label, default: 0] += 1 }
      for host in torrent.trackerHosts { trackerCounts[host, default: 0] += 1 }
    }
    labels = labelCounts.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }.map { ($0.key, $0.value) }
    trackers = trackerCounts.sorted { $0.value > $1.value }.map { ($0.key, $0.value) }
    let existing = Set(update.torrents.map(\.id))
    if !selection.isSubset(of: existing) { selection = selection.intersection(existing) }
    onUpdate?(update)
  }

  private func handle(_ event: SessionEvent) {
    switch event {
    case .completed(let id, let name): onCompletion?(id, name)
    case .failed(let id, let name, let message): onFailure?(id, name, message)
    case .added(let id): selection = [id]
    case .metadataReceived, .removed: break
    }
  }

  // MARK: Derived data

  var visibleTorrents: [TorrentSnapshot] {
    let query = searchText.trimmingCharacters(in: .whitespaces)
    return torrents.filter { torrent in
      let inSection: Bool =
        switch sidebarSelection ?? .filter(.all) {
        case .filter(let filter): filter.matches(torrent)
        case .label(let label): torrent.labels.contains(label)
        case .tracker(let host): torrent.trackerHosts.contains(host)
        case .feeds, .feed: true
        }
      guard inSection else { return false }
      guard !query.isEmpty else { return true }
      return torrent.name.localizedStandardContains(query) || torrent.labels.contains { $0.localizedStandardContains(query) }
        || torrent.id.rawValue.hasPrefix(query.lowercased())
    }
  }

  var selectedTorrents: [TorrentSnapshot] { torrents.filter { selection.contains($0.id) } }

  var singleSelection: TorrentSnapshot? {
    guard selection.count == 1, let id = selection.first else { return nil }
    return torrents.first { $0.id == id }
  }

  var sectionTitle: String {
    switch sidebarSelection ?? .filter(.all) {
    case .filter(let filter): filter.title
    case .label(let label): label
    case .tracker(let host): host
    case .feeds: String(localized: "Feeds")
    case .feed: String(localized: "Feed")
    }
  }

  var canResumeAny: Bool { torrents.contains(where: \.canResume) }
  var canPauseAny: Bool { torrents.contains(where: \.canPause) }

  var activeCount: Int { filterCounts[.active] ?? 0 }
  var completedCount: Int { filterCounts[.completed] ?? 0 }

  /// Combined progress of everything downloading, for the Dock and menu bar.
  var overallDownloadProgress: Double? {
    let downloading = torrents.filter { $0.activity == .downloading && $0.hasMetadata }
    let wanted = downloading.reduce(Int64(0)) { $0 + $1.wantedSize }
    guard wanted > 0 else { return nil }
    return Double(downloading.reduce(Int64(0)) { $0 + $1.completedSize }) / Double(wanted)
  }

  // MARK: Adding

  func open(_ urls: [URL]) {
    for url in urls {
      if url.scheme?.lowercased() == "swifttorrent" {
        continue  // Deep links from widgets only bring the window forward.
      } else if url.scheme?.lowercased() == "magnet" {
        addMagnet(url.absoluteString)
      } else if url.isFileURL {
        openTorrentFile(url)
      } else if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
        Task { await downloadTorrent(from: url) }
      }
    }
  }

  func openTorrentFile(_ url: URL) {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    do {
      let data = try Data(contentsOf: url)
      try enqueue(data: data, sourceName: url.lastPathComponent)
    } catch {
      presentedError = PresentedError(title: String(localized: "Couldn’t Open “\(url.lastPathComponent)”"), message: error.localizedDescription)
    }
  }

  func enqueue(data: Data, sourceName: String) throws {
    let metainfo = try Metainfo(data: data)
    if settings.showAddOptions {
      pendingTorrents.append(PendingTorrent(data: data, metainfo: metainfo, sourceName: sourceName))
    } else {
      add(data: data, options: AddTorrentOptions())
    }
  }

  func downloadTorrent(from url: URL) async {
    do {
      let (data, response) = try await URLSession.shared.data(from: url)
      if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
        throw URLError(.badServerResponse)
      }
      try enqueue(data: data, sourceName: url.lastPathComponent)
    } catch {
      presentedError = PresentedError(title: String(localized: "Couldn’t Download the Torrent"), message: error.localizedDescription)
    }
  }

  func add(data: Data, options: AddTorrentOptions) {
    Task {
      do {
        let id = try await session.add(torrentFile: data, options: options)
        selection = [id]
      } catch {
        presentedError = PresentedError(title: String(localized: "Couldn’t Add the Torrent"), message: error.localizedDescription)
      }
    }
  }

  func addMagnet(_ text: String, options: AddTorrentOptions = AddTorrentOptions()) {
    let links = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    Task {
      for link in links {
        do {
          let id = try await session.add(magnet: link, options: options)
          selection = [id]
        } catch {
          presentedError = PresentedError(title: String(localized: "Couldn’t Add the Magnet Link"), message: error.localizedDescription)
        }
      }
    }
  }

  /// Reads a magnet link or torrent URL from the pasteboard.
  func paste() {
    let pasteboard = NSPasteboard.general
    if let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], !urls.isEmpty {
      open(urls)
    } else if let text = pasteboard.string(forType: .string), text.lowercased().contains("magnet:?") {
      addMagnet(text)
    }
  }

  // MARK: Actions

  private func perform(_ work: @escaping @Sendable (TorrentSession) async -> Void) {
    let session = self.session
    Task { await work(session) }
  }

  func resume(_ ids: [TorrentID]) { perform { await $0.resume(ids) } }
  func pause(_ ids: [TorrentID]) { perform { await $0.pause(ids) } }
  func stop(_ ids: [TorrentID]) { perform { await $0.stop(ids) } }
  func forceStart(_ ids: [TorrentID]) { perform { await $0.forceStart(ids) } }
  func recheck(_ ids: [TorrentID]) { perform { await $0.recheck(ids) } }
  func reannounce(_ ids: [TorrentID]) { perform { await $0.reannounce(ids) } }
  func pauseAll() { perform { await $0.pauseAll() } }
  func resumeAll() { perform { await $0.resumeAll() } }
  func setSequential(_ ids: [TorrentID], _ value: Bool) { perform { await $0.setSequential(ids, value) } }
  func setPriority(_ ids: [TorrentID], _ priority: TransferPriority) { perform { await $0.setPriority(ids, priority) } }
  func moveInQueue(_ ids: [TorrentID], to position: Int) { perform { await $0.moveInQueue(ids, to: position) } }

  func toggleAlternativeSpeeds() {
    settings.alternativeSpeedsEnabled.toggle()
  }

  func togglePause(_ ids: [TorrentID]) {
    let chosen = torrents.filter { ids.contains($0.id) }
    if chosen.contains(where: { $0.activity == .paused || $0.activity == .stopped || $0.activity == .error }) {
      resume(ids)
    } else {
      pause(ids)
    }
  }

  func requestRemoval(_ ids: [TorrentID], deleteData: Bool) {
    guard !ids.isEmpty else { return }
    let names = torrents.filter { ids.contains($0.id) }.map(\.name)
    if settings.confirmRemoval || deleteData {
      removalRequest = RemovalRequest(ids: ids, deleteData: deleteData, names: names)
    } else {
      remove(ids, deleteData: false)
    }
  }

  func remove(_ ids: [TorrentID], deleteData: Bool) {
    selection.subtract(ids)
    perform { await $0.remove(ids, deleteData: deleteData) }
  }

  func setLabels(_ ids: [TorrentID], adding label: String?, removing removed: String? = nil) {
    let chosen = torrents.filter { ids.contains($0.id) }
    perform { session in
      for torrent in chosen {
        var labels = torrent.labels
        if let removed { labels.removeAll { $0 == removed } }
        if let label, !labels.contains(label) { labels.append(label) }
        await session.setLabels(torrent.id, labels)
      }
    }
  }

  func move(_ ids: [TorrentID], to directory: URL) {
    FolderAccess.remember(directory)
    let session = self.session
    Task {
      for id in ids {
        do {
          try await session.move(id, to: directory)
        } catch {
          presentedError = PresentedError(title: String(localized: "Couldn’t Move the Files"), message: error.localizedDescription)
        }
      }
    }
  }

  /// Asks for a folder, then moves the transfers' files there.
  func chooseDestination(for ids: [TorrentID]) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.prompt = String(localized: "Move")
    panel.message = String(localized: "Choose a new location for the downloaded files.")
    if panel.runModal() == .OK, let url = panel.url { move(ids, to: url) }
  }

  func revealInFinder(_ ids: [TorrentID]) {
    let session = self.session
    Task {
      var urls: [URL] = []
      for id in ids {
        if let details = await session.details(for: id), let url = details.contentURL {
          urls.append(FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent())
        } else if let torrent = torrents.first(where: { $0.id == id }) {
          urls.append(URL(filePath: torrent.savePath))
        }
      }
      NSWorkspace.shared.activateFileViewerSelecting(urls)
    }
  }

  func copyMagnetLinks(_ ids: [TorrentID]) {
    let links = torrents.filter { ids.contains($0.id) }.map(\.magnetURI)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(links.joined(separator: "\n"), forType: .string)
  }

  func select(_ id: TorrentID) {
    sidebarSelection = .filter(.all)
    selection = [id]
  }
}
