import AppKit
import CloudStorage
import Foundation
import MediaKit
import Observation
import TorrentEngine

/// A video or audio download from the web.
struct MediaItem: Codable, Identifiable, Equatable {
  enum State: String, Codable { case waiting, downloading, converting, paused, finished, failed }

  var id = UUID().uuidString
  var url: String
  var title: String
  var author: String?
  var duration: Double?
  var thumbnail: String?
  var options: MediaOptions
  var isCompatible: Bool
  var folder: String
  var state: State = .waiting
  var fraction: Double?
  var receivedBytes: Int64 = 0
  var totalBytes: Int64?
  var file: String?
  /// Set when it goes straight to the cloud. Once it's finished, `path` is the file's own.
  var cloud: CloudLocation?
  var error: MediaError?
  var added = Date.now
  var lookup: String?

  // Only meaningful for a while, so these aren't saved.
  /// Where it can be played before it's downloaded.
  var stream: String?
  var bytesPerSecond: Double = 0
  var eta: Double?

  private enum CodingKeys: String, CodingKey {
    case id, url, title, author, duration, thumbnail, options, isCompatible, folder, state, fraction, receivedBytes, totalBytes, file, cloud, error
    case added
  }

  var isActive: Bool { state == .waiting || state == .downloading || state == .converting }
  var isRunning: Bool { state == .downloading || state == .converting }
  var fileURL: URL? { file.map { URL(filePath: $0) } }
}

/// Videos and audio downloaded from web pages with yt-dlp and FFmpeg.
@Observable
@MainActor
final class MediaStore {
  /// More at once rarely finishes sooner, and sites may slow down or block busy connections.
  private static let maximumRunning = 3
  /// How long the helper stays around after the last request.
  private static let idleDelay: Duration = .seconds(15)

  private(set) var items: [MediaItem] = []
  /// The last options chosen, which the next download starts with.
  var options: MediaOptions { didSet { saveOptions() } }

  @ObservationIgnored var onChange: (() -> Void)?
  @ObservationIgnored var onCompletion: ((MediaItem) -> Void)?
  @ObservationIgnored var onFailure: ((MediaItem, String) -> Void)?
  @ObservationIgnored var onRevealCloud: ((CloudLocation) -> Void)?
  @ObservationIgnored private let settings: AppSettings
  @ObservationIgnored private let cloud: CloudStore
  /// Names that uploads in progress will take, so two at once don't choose the same.
  @ObservationIgnored private var reservedNames: [String: CloudLocation] = [:]
  @ObservationIgnored private let storageURL: URL
  @ObservationIgnored private let client = MediaServiceClient()
  @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
  @ObservationIgnored private var lookups = 0
  @ObservationIgnored private var idle: Task<Void, Never>?
  @ObservationIgnored private var isShowingSamples = false

  init(settings: AppSettings, cloud: CloudStore, storageURL: URL) {
    self.settings = settings
    self.cloud = cloud
    self.storageURL = storageURL
    options =
      UserDefaults.standard.data(forKey: "mediaOptions").flatMap { try? JSONDecoder().decode(MediaOptions.self, from: $0) }
      ?? MediaOptions()
    client.onEvent = { [weak self] in self?.handle($0) }
  }

  func start() {
    guard let data = try? Data(contentsOf: storageURL), let saved = try? JSONDecoder().decode([MediaItem].self, from: data) else { return }
    // Anything that was running when the app quit carries on.
    items = saved.map { item in
      var item = item
      if item.isRunning { item.state = .waiting }
      return item
    }
    Task {
      await cloud.load()
      startNext()
    }
  }

  // MARK: Adding

  func info(for link: String) async throws -> MediaInfo {
    lookups += 1
    idle?.cancel()
    defer {
      lookups -= 1
      scheduleDisconnect()
    }
    return try await withTaskCancellationHandler {
      try await client.info(for: link)
    } onCancel: {
      Task { @MainActor in self.client.cancelLookups() }
    }
  }

  /// Adds one download, or one for each video in a playlist.
  func add(_ link: String, info: MediaInfo, options: MediaOptions, location: SaveLocation) {
    self.options = options
    let folder = if case .folder(let url) = location { url } else { settings.downloadFolder }
    let new: [MediaItem]
    if info.entries.isEmpty {
      new = [
        MediaItem(
          url: link, title: info.title.isEmpty ? link : info.title, author: info.author, duration: info.duration, thumbnail: info.thumbnail,
          options: options, isCompatible: info.isCompatible(maxHeight: options.maxHeight), folder: folder.path, lookup: info.lookup,
          stream: options.kind == .audio ? info.audioStream : info.videoStream)
      ]
    } else {
      // Details of each video aren't known yet. Most sites have H.264 up to 1080p.
      new = info.entries.map {
        MediaItem(
          url: $0.url, title: $0.title ?? $0.url, author: info.title, thumbnail: $0.thumbnail, options: options,
          isCompatible: (options.maxHeight ?? .max) <= 1080, folder: folder.path)
      }
    }
    items.insert(
      contentsOf: new.map {
        var item = $0
        item.cloud = location.cloud
        return item
      }, at: 0)
    changed()
    startNext()
  }

  // MARK: Actions

  var canPauseAny: Bool { items.contains(where: \.isActive) }
  var canResumeAny: Bool { items.contains { $0.state == .paused || $0.state == .failed } }

  func pause(_ id: String) {
    guard let index = index(of: id), items[index].isActive else { return }
    items[index].state = .paused
    settle(index)
    client.cancel(id)
    changed()
    startNext()
  }

  func resume(_ id: String) {
    guard let index = index(of: id), items[index].state == .paused || items[index].state == .failed else { return }
    items[index].state = .waiting
    items[index].error = nil
    changed()
    startNext()
  }

  func pauseAll() { for item in items where item.isActive { pause(item.id) } }
  func resumeAll() { for item in items where item.state == .paused { resume(item.id) } }

  /// Takes a download off the list. Finished files stay where they are.
  func remove(_ id: String) {
    guard let index = index(of: id) else { return }
    let item = items.remove(at: index)
    if item.isActive { client.cancel(id) }
    if item.state != .finished, !isShowingSamples {
      let running = tasks[id]
      Task {
        await running?.value
        client.discard(id)
        scheduleDisconnect()
      }
    }
    changed()
    startNext()
  }

  func removeFinished() {
    items.removeAll { $0.state == .finished }
    changed()
  }

  /// Stops what was on its way to a connection that's gone.
  func connectionRemoved(_ account: UUID) {
    for item in items where item.cloud?.account == account && item.isActive {
      guard let index = index(of: item.id) else { continue }
      items[index].state = .failed
      items[index].error = .other(CloudError.connectionRemoved.localizedDescription)
      settle(index)
      client.cancel(item.id)
    }
    changed()
    startNext()
  }

  /// Downloads that are still being saved to a connection.
  func unfinished(in account: UUID) -> [MediaItem] { items.filter { $0.cloud?.account == account && $0.state != .finished } }

  func reveal(_ item: MediaItem) {
    if let location = item.cloud {
      onRevealCloud?(item.state == .finished ? CloudLocation(account: location.account, path: CloudPath.parent(location.path)) : location)
      return
    }
    guard let url = item.fileURL else { return }
    if FileManager.default.fileExists(atPath: url.path) {
      NSWorkspace.shared.activateFileViewerSelecting([url])
    } else {
      NSWorkspace.shared.open(url.deletingLastPathComponent())
    }
  }

  func reveal(id: String) { if let item = items.first(where: { $0.id == id }) { reveal(item) } }

  /// Opens a finished file in its default app, or in another.
  func open(_ item: MediaItem, with app: URL? = nil) {
    if item.cloud != nil { return reveal(item) }
    guard let url = item.fileURL else { return }
    guard FileManager.default.fileExists(atPath: url.path) else { return reveal(item) }
    if let app {
      NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    } else {
      NSWorkspace.shared.open(url)
    }
  }

  /// Where a download can be played from the site while it's still arriving. Looks the link up again
  /// when the address isn't known, such as after reopening the app.
  func stream(for id: String) async throws -> URL {
    guard let item = items.first(where: { $0.id == id }) else { throw MediaError.unavailable }
    if let url = item.fileURL { return url }
    if item.state == .finished, let location = item.cloud {
      guard let drive = cloud.drive(location.account) else { throw MediaError.other(CloudError.connectionRemoved.localizedDescription) }
      return try await cloud.playback.address(
        for: CloudItem(path: location.path, isFolder: false, size: item.totalBytes), on: drive)
    }
    if let stream = item.stream, let url = URL(string: stream) { return url }
    let info = try await info(for: item.url)
    let stream = item.options.kind == .audio ? info.audioStream : info.videoStream
    if let index = index(of: id) { items[index].stream = stream }
    guard let stream, let url = URL(string: stream) else { throw MediaError.notStreamable }
    return url
  }

  /// Forgets an address the site no longer accepts.
  func forgetStream(for id: String) { if let index = index(of: id) { items[index].stream = nil } }

  // MARK: Combined progress

  var downloadRate: Double { items.reduce(0) { $0 + ($1.isRunning ? $1.bytesPerSecond : 0) } }

  /// Running downloads, for the Dock icon and Live Activity.
  var activeItems: [ActiveTransfers.Item] {
    items.filter(\.isRunning).map {
      .init(
        id: $0.id, name: $0.title, direction: .download, progress: $0.state == .converting ? 1 : $0.fraction, rate: $0.bytesPerSecond,
        goal: Double($0.totalBytes ?? 0))
    }
  }

  // MARK: Running

  private func index(of id: String) -> Int? { items.firstIndex { $0.id == id } }

  private func startNext() {
    guard !isShowingSamples else { return }
    // Oldest first: new items go to the top of the list.
    while items.count(where: \.isRunning) < Self.maximumRunning,
      let index = items.lastIndex(where: { $0.state == .waiting && tasks[$0.id] == nil })
    {
      items[index].state = .downloading
      let item = items[index]
      idle?.cancel()
      tasks[item.id] = Task { [weak self] in
        await self?.run(item)
        self?.finished(item.id)
      }
    }
    changed()
    scheduleDisconnect()
  }

  private func finished(_ id: String) {
    tasks[id] = nil
    startNext()
  }

  private var speedLimit: Int? {
    let limit =
      settings.alternativeSpeedsEnabled ? settings.alternativeDownloadLimit : (settings.downloadLimitEnabled ? settings.downloadLimit : 0)
    return limit > 0 ? limit * 1024 : nil
  }

  private func run(_ item: MediaItem) async {
    let job = MediaJob(
      id: item.id, url: item.url, options: item.options, isCompatible: item.isCompatible, bytesPerSecond: speedLimit, lookup: item.lookup)
    if item.cloud != nil { return await runToCloud(item, job) }
    do {
      let result = try await client.download(job)
      let saved = try await MediaFileSaver.save(result.file, named: result.name, in: URL(filePath: item.folder))
      client.discard(item.id)
      guard let index = index(of: item.id) else { return }
      items[index].state = .finished
      items[index].fraction = 1
      items[index].file = saved.path
      if let size = (try? saved.resourceValues(forKeys: [.fileSizeKey]))?.fileSize { items[index].totalBytes = Int64(size) }
      settle(index)
      onCompletion?(items[index])
    } catch {
      failed(item, error)
    }
    changed()
  }

  private func failed(_ item: MediaItem, _ error: any Error) {
    let reason = (error as? MediaError) ?? .other(error.localizedDescription)
    // Paused or removed, rather than failed.
    guard let index = index(of: item.id), items[index].isRunning else { return }
    items[index].state = .failed
    items[index].error = reason
    settle(index)
    onFailure?(items[index], reason.message)
  }

  /// Passes a download on to the cloud while it arrives, without saving any of it here.
  private func runToCloud(_ item: MediaItem, _ job: MediaJob) async {
    guard let location = item.cloud else { return }
    var writer: (any CloudWriter)?
    do {
      guard let drive = cloud.drive(location.account) else { throw CloudError.connectionRemoved }
      // Finds out about problems with the storage before anything is downloaded.
      let taken: [String]
      do { taken = try await drive.list(location.path).map(\.name) } catch CloudError.notFound { taken = [] }
      let stream = try await client.stream(job)
      defer { try? stream.file.close() }
      let reserved = reservedNames.values.filter { $0.account == location.account }.map(\.path)
        .filter { CloudPath.parent($0) == location.path }.map(CloudPath.name)
      let path = CloudPath.join(location.path, CloudPath.available(stream.name, among: taken + reserved))
      reservedNames[item.id] = CloudLocation(account: location.account, path: path)
      let sink = try await drive.write(to: path, size: stream.size, resuming: nil) { _ in }
      writer = sink
      let sent = try await CloudPump.send(stream.file, to: sink)
      try await client.finishStream(item.id)
      try await sink.finish()
      writer = nil
      reservedNames[item.id] = nil
      guard let index = index(of: item.id) else { return }
      items[index].state = .finished
      items[index].fraction = 1
      items[index].cloud = CloudLocation(account: location.account, path: path)
      items[index].totalBytes = sent
      settle(index)
      onCompletion?(items[index])
    } catch {
      reservedNames[item.id] = nil
      client.cancel(item.id)
      // Whatever was sent of it is removed again.
      if let writer { await writer.cancel() }
      // When the download itself went wrong, that says more than the upload ending early.
      var reason = error
      do { try await client.finishStream(item.id) } catch let problem as MediaError where problem != .cancelled && !(error is CloudError) {
        reason = problem
      } catch {}
      failed(item, reason)
    }
    changed()
  }

  private func settle(_ index: Int) {
    items[index].bytesPerSecond = 0
    items[index].eta = nil
  }

  private func handle(_ event: MediaEvent) {
    switch event {
    case .downloading(let id, let progress):
      guard let index = index(of: id), items[index].isRunning else { return }
      items[index].state = .downloading
      items[index].fraction = progress.fraction
      items[index].receivedBytes = progress.receivedBytes
      items[index].totalBytes = progress.totalBytes
      items[index].bytesPerSecond = progress.bytesPerSecond
      items[index].eta = progress.eta
      onChange?()
    case .converting(let id):
      guard let index = index(of: id), items[index].isRunning, items[index].state != .converting else { return }
      items[index].state = .converting
      settle(index)
      onChange?()
    }
  }

  /// Lets the helper quit once there's nothing for it to do.
  private func scheduleDisconnect() {
    idle?.cancel()
    guard tasks.isEmpty, lookups == 0 else { return }
    idle = Task { [weak self] in
      try? await Task.sleep(for: Self.idleDelay)
      guard !Task.isCancelled, let self, self.tasks.isEmpty, self.lookups == 0 else { return }
      self.client.disconnect()
    }
  }

  /// Stops the helper. Unfinished downloads continue the next time the app opens.
  func shutdown() {
    save()
    client.disconnect()
  }

  // MARK: Saving

  private func changed() {
    save()
    onChange?()
  }

  private func save() {
    guard !isShowingSamples else { return }
    if items.isEmpty {
      try? FileManager.default.removeItem(at: storageURL)
    } else if let data = try? JSONEncoder().encode(items) {
      try? data.write(to: storageURL, options: .atomic)
    }
  }

  private func saveOptions() {
    UserDefaults.standard.set(try? JSONEncoder().encode(options), forKey: "mediaOptions")
  }

  #if DEBUG
  /// Sample data for interface review.
  func showSamples() {
    isShowingSamples = true
    var audio = MediaOptions()
    audio.kind = .audio
    let folder = FolderAccess.defaultDownloadsFolder.path
    var first = MediaItem(
      url: "https://example.org/1", title: "Big Buck Bunny – 60 fps 4K", author: "Blender", duration: 635,
      thumbnail: "https://i.ytimg.com/vi/aqz-KE-bpKQ/hqdefault.jpg", options: MediaOptions(),
      isCompatible: true, folder: folder, state: .downloading, fraction: 0.58, receivedBytes: 181_000_000, totalBytes: 312_976_000)
    first.bytesPerSecond = 9_400_000
    first.eta = 14
    items = [
      first,
      MediaItem(
        url: "https://example.org/2", title: "Sprite Fright – Soundtrack", author: "Blender Studio", duration: 214,
        thumbnail: "https://i.ytimg.com/vi/_cMxraX_5RE/hqdefault.jpg", options: audio,
        isCompatible: true, folder: folder, state: .converting, fraction: 1, receivedBytes: 8_100_000, totalBytes: 8_100_000),
      MediaItem(
        url: "https://example.org/3", title: "Spring – Open Movie", author: "Blender Studio", duration: 464,
        thumbnail: "https://i.ytimg.com/vi/WhWc3b3KhnY/hqdefault.jpg", options: MediaOptions(),
        isCompatible: true, folder: folder, state: .finished, fraction: 1, totalBytes: 148_300_000, file: folder + "/Spring.mp4"),
      MediaItem(
        url: "https://example.org/4", title: "A Private Video", options: MediaOptions(), isCompatible: true, folder: folder, state: .failed,
        error: .needsSignIn),
    ]
    onChange?()
  }
  #endif
}

extension MediaError {
  /// What went wrong, in the person's language.
  var message: String {
    switch self {
    case .invalidURL: String(localized: "That isn’t a web address.")
    case .unsupportedSite: String(localized: "There’s no video or audio that can be downloaded at this address.")
    case .unavailable: String(localized: "This video isn’t available. It may have been removed or blocked in your region.")
    case .protected: String(localized: "This video is copy-protected and can’t be downloaded.")
    case .needsSignIn: String(localized: "The site only shows this to people who are signed in.")
    case .network: String(localized: "The site couldn’t be reached. Check your internet connection and try again.")
    case .toolsMissing: String(localized: "SwiftTorrent’s download tools are missing. Reinstall the app to fix this.")
    case .notStreamable: String(localized: "This site doesn’t offer a version that can play while it downloads. You can play it when it’s done.")
    case .cancelled: String(localized: "The download was stopped.")
    case .other(let reason): reason
    }
  }
}
