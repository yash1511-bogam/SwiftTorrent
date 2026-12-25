import AppKit
import Foundation
import Observation
import TorrentEngine

enum AppearancePreference: String, CaseIterable, Identifiable {
  case system, light, dark
  var id: String { rawValue }
  var title: String {
    switch self {
    case .system: String(localized: "System")
    case .light: String(localized: "Light")
    case .dark: String(localized: "Dark")
    }
  }
  var appearance: NSAppearance? {
    switch self {
    case .system: nil
    case .light: NSAppearance(named: .aqua)
    case .dark: NSAppearance(named: .darkAqua)
    }
  }
}

/// User preferences, persisted in UserDefaults and pushed to the engine when they change.
@Observable
@MainActor
final class AppSettings {
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored var onEngineSettingsChange: (() -> Void)?

  // General
  var showAddOptions: Bool { didSet { save(showAddOptions, "showAddOptions") } }
  var confirmRemoval: Bool { didSet { save(confirmRemoval, "confirmRemoval") } }
  var startAutomatically: Bool { didSet { save(startAutomatically, "startAutomatically"); engineChanged() } }

  // Downloads
  /// Asks for a folder with every download instead of always using `downloadFolder`.
  var asksWhereToSave: Bool { didSet { save(asksWhereToSave, "asksWhereToSave") } }
  var downloadFolderPath: String { didSet { save(downloadFolderPath, "downloadFolderPath"); engineChanged() } }
  /// Set when downloads go to the cloud instead of `downloadFolder`.
  var downloadCloud: CloudLocation? { didSet { defaults.set(try? JSONEncoder().encode(downloadCloud), forKey: "downloadCloud") } }

  // Connection
  var listenPort: Int { didSet { save(listenPort, "listenPort"); engineChanged() } }
  var randomizePort: Bool { didSet { save(randomizePort, "randomizePort"); engineChanged() } }
  var maxConnections: Int { didSet { save(maxConnections, "maxConnections"); engineChanged() } }
  var maxConnectionsPerTorrent: Int { didSet { save(maxConnectionsPerTorrent, "maxConnectionsPerTorrent"); engineChanged() } }
  var uploadSlots: Int { didSet { save(uploadSlots, "uploadSlots"); engineChanged() } }
  var encryption: EncryptionMode { didSet { save(encryption.rawValue, "encryption"); engineChanged() } }

  // Bandwidth (KB/s; 0 = unlimited)
  var downloadLimitEnabled: Bool { didSet { save(downloadLimitEnabled, "downloadLimitEnabled"); engineChanged() } }
  var downloadLimit: Int { didSet { save(downloadLimit, "downloadLimit"); engineChanged() } }
  var uploadLimitEnabled: Bool { didSet { save(uploadLimitEnabled, "uploadLimitEnabled"); engineChanged() } }
  var uploadLimit: Int { didSet { save(uploadLimit, "uploadLimit"); engineChanged() } }
  var alternativeDownloadLimit: Int { didSet { save(alternativeDownloadLimit, "altDownloadLimit"); engineChanged() } }
  var alternativeUploadLimit: Int { didSet { save(alternativeUploadLimit, "altUploadLimit"); engineChanged() } }
  var alternativeSpeedsEnabled: Bool {
    didSet {
      save(alternativeSpeedsEnabled, "altSpeedsEnabled")
      alternativeSpeedsFromSchedule = false
      engineChanged()
    }
  }
  /// True while the schedule, rather than the person, has the alternative limits turned on.
  private(set) var alternativeSpeedsFromSchedule: Bool {
    didSet { save(alternativeSpeedsFromSchedule, "altSpeedsFromSchedule") }
  }
  var scheduleEnabled: Bool {
    didSet {
      save(scheduleEnabled, "scheduleEnabled")
      if !scheduleEnabled, alternativeSpeedsFromSchedule { alternativeSpeedsEnabled = false }
      engineChanged()
    }
  }
  var scheduleStart: Int { didSet { save(scheduleStart, "scheduleStart"); engineChanged() } }
  var scheduleEnd: Int { didSet { save(scheduleEnd, "scheduleEnd"); engineChanged() } }
  var scheduleDays: Set<Int> { didSet { save(Array(scheduleDays), "scheduleDays"); engineChanged() } }

  // Queue
  var maxActiveDownloads: Int { didSet { save(maxActiveDownloads, "maxActiveDownloads"); engineChanged() } }
  var maxActiveSeeds: Int { didSet { save(maxActiveSeeds, "maxActiveSeeds"); engineChanged() } }
  var maxActiveTorrents: Int { didSet { save(maxActiveTorrents, "maxActiveTorrents"); engineChanged() } }
  var ratioLimitEnabled: Bool { didSet { save(ratioLimitEnabled, "ratioLimitEnabled"); engineChanged() } }
  var ratioLimit: Double { didSet { save(ratioLimit, "ratioLimit"); engineChanged() } }
  var seedTimeLimitEnabled: Bool { didSet { save(seedTimeLimitEnabled, "seedTimeLimitEnabled"); engineChanged() } }
  var seedTimeLimitMinutes: Int { didSet { save(seedTimeLimitMinutes, "seedTimeLimitMinutes"); engineChanged() } }

  // Privacy
  var dhtEnabled: Bool { didSet { save(dhtEnabled, "dhtEnabled"); engineChanged() } }
  var pexEnabled: Bool { didSet { save(pexEnabled, "pexEnabled"); engineChanged() } }
  var lpdEnabled: Bool { didSet { save(lpdEnabled, "lpdEnabled"); engineChanged() } }
  /// Local Peer Discovery waits until the person has seen why SwiftTorrent uses the local
  /// network, so the macOS permission prompt never appears without context.
  var localNetworkRequested: Bool { didSet { save(localNetworkRequested, "localNetworkRequested"); engineChanged() } }

  // Appearance
  var appearance: AppearancePreference { didSet { save(appearance.rawValue, "appearance"); applyAppearance() } }
  var compactRows: Bool { didSet { save(compactRows, "compactRows") } }
  var showMenuBarItem: Bool { didSet { save(showMenuBarItem, "showMenuBarItem") } }
  /// The Live Activity shown while downloading (macOS 27.3 and later).
  var showLiveActivity: Bool { didSet { save(showLiveActivity, "showLiveActivity") } }
  var showDockProgress: Bool { didSet { save(showDockProgress, "showDockProgress") } }

  // Notifications
  var notifyOnCompletion: Bool { didSet { save(notifyOnCompletion, "notifyOnCompletion") } }
  var playCompletionSound: Bool { didSet { save(playCompletionSound, "playCompletionSound") } }
  var notifyOnErrors: Bool { didSet { save(notifyOnErrors, "notifyOnErrors") } }

  // Widgets
  var widgetsIncludeCompleted: Bool { didSet { save(widgetsIncludeCompleted, "widgetsIncludeCompleted") } }

  // Advanced
  var announceToAllTiers: Bool { didSet { save(announceToAllTiers, "announceToAllTiers"); engineChanged() } }

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    func bool(_ key: String, _ fallback: Bool) -> Bool { defaults.object(forKey: key) as? Bool ?? fallback }
    func int(_ key: String, _ fallback: Int) -> Int { defaults.object(forKey: key) as? Int ?? fallback }
    func double(_ key: String, _ fallback: Double) -> Double { defaults.object(forKey: key) as? Double ?? fallback }

    showAddOptions = bool("showAddOptions", true)
    confirmRemoval = bool("confirmRemoval", true)
    startAutomatically = bool("startAutomatically", true)
    asksWhereToSave = bool("asksWhereToSave", false)
    downloadCloud = defaults.data(forKey: "downloadCloud").flatMap { try? JSONDecoder().decode(CloudLocation?.self, from: $0) }
    downloadFolderPath = defaults.string(forKey: "downloadFolderPath") ?? FolderAccess.defaultDownloadsFolder.path
    listenPort = int("listenPort", 51413)
    randomizePort = bool("randomizePort", false)
    maxConnections = int("maxConnections", 400)
    maxConnectionsPerTorrent = int("maxConnectionsPerTorrent", 80)
    uploadSlots = int("uploadSlots", 6)
    encryption = EncryptionMode(rawValue: defaults.string(forKey: "encryption") ?? "") ?? .prefer
    downloadLimitEnabled = bool("downloadLimitEnabled", false)
    downloadLimit = int("downloadLimit", 5_000)
    uploadLimitEnabled = bool("uploadLimitEnabled", false)
    uploadLimit = int("uploadLimit", 1_000)
    alternativeDownloadLimit = int("altDownloadLimit", 500)
    alternativeUploadLimit = int("altUploadLimit", 50)
    // Limits left on by the schedule start off; the engine turns them back on if it still applies.
    alternativeSpeedsEnabled = bool("altSpeedsEnabled", false) && !bool("altSpeedsFromSchedule", false)
    alternativeSpeedsFromSchedule = false
    scheduleEnabled = bool("scheduleEnabled", false)
    scheduleStart = int("scheduleStart", 9 * 60)
    scheduleEnd = int("scheduleEnd", 17 * 60)
    scheduleDays = Set((defaults.array(forKey: "scheduleDays") as? [Int]) ?? [2, 3, 4, 5, 6])
    maxActiveDownloads = int("maxActiveDownloads", 5)
    maxActiveSeeds = int("maxActiveSeeds", 10)
    maxActiveTorrents = int("maxActiveTorrents", 15)
    ratioLimitEnabled = bool("ratioLimitEnabled", false)
    ratioLimit = double("ratioLimit", 2)
    seedTimeLimitEnabled = bool("seedTimeLimitEnabled", false)
    seedTimeLimitMinutes = int("seedTimeLimitMinutes", 24 * 60)
    dhtEnabled = bool("dhtEnabled", true)
    pexEnabled = bool("pexEnabled", true)
    lpdEnabled = bool("lpdEnabled", true)
    localNetworkRequested = bool("localNetworkRequested", false)
    appearance = AppearancePreference(rawValue: defaults.string(forKey: "appearance") ?? "") ?? .system
    compactRows = bool("compactRows", false)
    showMenuBarItem = bool("showMenuBarItem", true)
    showLiveActivity = bool("showLiveActivity", true)
    showDockProgress = bool("showDockProgress", true)
    notifyOnCompletion = bool("notifyOnCompletion", true)
    playCompletionSound = bool("playCompletionSound", true)
    notifyOnErrors = bool("notifyOnErrors", true)
    widgetsIncludeCompleted = bool("widgetsIncludeCompleted", true)
    announceToAllTiers = bool("announceToAllTiers", true)
  }

  /// Mirrors a change the engine's schedule made, so every control shows the limits in effect.
  func scheduleChangedAlternativeSpeeds(to enabled: Bool) {
    alternativeSpeedsEnabled = enabled
    alternativeSpeedsFromSchedule = enabled
  }

  private func save(_ value: Any, _ key: String) { defaults.set(value, forKey: key) }
  private func engineChanged() { onEngineSettingsChange?() }

  func applyAppearance() {
    NSApp?.appearance = appearance.appearance
  }

  var downloadFolder: URL { URL(filePath: downloadFolderPath, directoryHint: .isDirectory) }

  /// Where downloads go unless something else is chosen for them.
  var downloadLocation: SaveLocation {
    get { downloadCloud.map(SaveLocation.cloud) ?? .folder(downloadFolder) }
    set {
      switch newValue {
      case .folder(let url):
        downloadFolderPath = url.path
        downloadCloud = nil
      case .cloud(let location): downloadCloud = location
      }
    }
  }

  /// Where to save a download that's about to start: the place picked for it, the usual one, or the
  /// answer when the person wants to be asked. Nil means they cancelled.
  /// - Parameters:
  ///   - picked: The place shown with the download's options, which may still be the usual one.
  ///   - name: What's being downloaded, or nil for several things at once.
  func locationForDownload(picked: SaveLocation? = nil, named name: String?) -> SaveLocation? {
    if let picked, picked != downloadLocation { return picked }
    // Cloud folders are chosen beforehand: there's nothing on this Mac to pick from.
    guard asksWhereToSave, downloadCloud == nil else { return downloadLocation }
    return FolderAccess.choose(
      startingAt: downloadFolder,
      message: name.map { String(localized: "Choose where to save “\($0)”.") } ?? String(localized: "Choose where to save these downloads.")
    ).map(SaveLocation.folder)
  }

  /// The engine's configuration derived from these preferences.
  var sessionConfiguration: SessionConfiguration {
    var c = SessionConfiguration(downloadDirectory: downloadFolder)
    c.listenPort = UInt16(clamping: listenPort)
    c.randomizePortOnLaunch = randomizePort
    c.maxConnections = maxConnections
    c.maxConnectionsPerTorrent = maxConnectionsPerTorrent
    c.uploadSlotsPerTorrent = uploadSlots
    c.encryption = encryption
    c.downloadLimit = downloadLimitEnabled && downloadLimit > 0 ? downloadLimit * 1024 : nil
    c.uploadLimit = uploadLimitEnabled && uploadLimit > 0 ? uploadLimit * 1024 : nil
    c.alternativeDownloadLimit = alternativeDownloadLimit > 0 ? alternativeDownloadLimit * 1024 : nil
    c.alternativeUploadLimit = alternativeUploadLimit > 0 ? alternativeUploadLimit * 1024 : nil
    c.alternativeSpeedsEnabled = alternativeSpeedsEnabled
    c.schedule = scheduleEnabled ? SpeedSchedule(start: scheduleStart, end: scheduleEnd, days: scheduleDays) : nil
    c.maxActiveDownloads = maxActiveDownloads
    c.maxActiveSeeds = maxActiveSeeds
    c.maxActiveTorrents = maxActiveTorrents
    c.defaultRatioLimit = ratioLimitEnabled ? ratioLimit : nil
    c.defaultSeedTimeLimitMinutes = seedTimeLimitEnabled ? seedTimeLimitMinutes : nil
    c.dhtEnabled = dhtEnabled
    c.pexEnabled = pexEnabled
    c.lpdEnabled = lpdEnabled && localNetworkRequested
    c.startTorrentsAutomatically = startAutomatically
    c.announceToAllTiers = announceToAllTiers
    return c
  }
}

/// Keeps access to folders the user chose, across launches, inside the App Sandbox.
enum FolderAccess {
  private static let key = "folderBookmarks"

  static var defaultDownloadsFolder: URL {
    FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].resolvingSymlinksInPath()
  }

  /// Saves a security-scoped bookmark for a folder chosen in an open panel.
  @MainActor
  static func remember(_ url: URL) {
    guard let bookmark = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    else { return }
    var all = UserDefaults.standard.dictionary(forKey: key) as? [String: Data] ?? [:]
    all[url.path] = bookmark
    UserDefaults.standard.set(all, forKey: key)
    _ = url.startAccessingSecurityScopedResource()
  }

  /// Asks for a folder and remembers access to it.
  @MainActor
  static func choose(startingAt folder: URL, message: String? = nil) -> URL? {
    let panel = NSOpenPanel()
    if let message { panel.message = message }
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.directoryURL = folder
    panel.prompt = String(localized: "Choose")
    guard panel.runModal() == .OK, let url = panel.url else { return nil }
    remember(url)
    return url
  }

  /// Re-opens access to every remembered folder. Call once at launch.
  static func restoreAccess() {
    let all = UserDefaults.standard.dictionary(forKey: key) as? [String: Data] ?? [:]
    for (_, bookmark) in all {
      var stale = false
      if let url = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale) {
        _ = url.startAccessingSecurityScopedResource()
      }
    }
  }
}
