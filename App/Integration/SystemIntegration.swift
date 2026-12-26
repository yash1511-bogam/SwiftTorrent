import AppKit
import SwiftUI
import TorrentEngine
import UserNotifications
import WidgetKit

/// Opens app windows from AppKit contexts (menu bar, notifications, intents).
@MainActor
final class WindowRouter {
  var openWindow: OpenWindowAction?

  var hasMainWindow: Bool { NSApp.windows.contains { $0.identifier?.rawValue.hasPrefix("main") == true } }

  func showMainWindow() {
    NSApp.activate()
    WindowGrouping.dismissCompanions()
    if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) {
      window.makeKeyAndOrderFront(nil)
    } else if let openWindow {
      openWindow(id: "main")
    } else {
      // Before any SwiftUI view has appeared there's no `openWindow` action yet; the scene's
      // own Window menu item opens it the same way.
      openScene(titled: "Swirl")
    }
  }

  private func openScene(titled title: String) {
    guard let menu = NSApp.windowsMenu, let index = menu.items.firstIndex(where: { $0.title == title }) else { return }
    menu.performActionForItem(at: index)
  }

  func showMiniPanel() {
    openWindow?(id: "mini")
  }

  func showHelp() {
    NSApp.activate()
    openWindow?(id: "help")
  }

  func showSettings() {
    NSApp.activate()
    if let openWindow {
      openWindow(id: "settings")
    } else if let menu = NSApp.mainMenu?.items.first?.submenu, let index = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) {
      // Before the main window has appeared, use the app menu's own Settings item.
      menu.performActionForItem(at: index)
    }
  }
}

/// Whether Swirl opens torrent files and magnet links, as chosen in Settings or at setup.
@MainActor
enum DefaultTorrentApp {
  static var isDefault: Bool {
    NSWorkspace.shared.urlForApplication(toOpen: .torrent)?.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
  }

  static func makeDefault() async {
    let app = Bundle.main.bundleURL
    try? await NSWorkspace.shared.setDefaultApplication(at: app, toOpen: .torrent)
    try? await NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "magnet")
  }
}

/// Publishes the shared transfer summary for widgets, the control and Shortcuts.
///
/// Respects WidgetKit's refresh budget: timelines reload immediately for meaningful changes
/// (a transfer added, finished or paused) and at most once a minute for progress.
@MainActor
final class WidgetBridge {
  private var lastSignature = ""
  private var lastWrite = Date.distantPast
  private var lastReload = Date.distantPast

  func publish(_ update: SessionUpdate, alternativeSpeeds: Bool, includeCompleted: Bool) {
    let torrents = update.torrents
    func transfer(_ t: TorrentSnapshot) -> SharedTransferState.Transfer {
      SharedTransferState.Transfer(
        id: t.id.rawValue, name: t.name, progress: t.progress, downloadRate: t.downloadRate, uploadRate: t.uploadRate,
        eta: t.eta, activity: t.activity.rawValue, isPaused: t.activity == .paused || t.activity == .stopped,
        isComplete: t.isComplete)
    }
    let downloading = torrents.filter { $0.activity == .downloading || $0.activity == .fetchingMetadata }
    let wanted = downloading.reduce(Int64(0)) { $0 + $1.wantedSize }
    let ordered = torrents.sorted { a, b in
      let ra = a.activity == .downloading ? 0 : (a.activity.isActive ? 1 : 2)
      let rb = b.activity == .downloading ? 0 : (b.activity.isActive ? 1 : 2)
      return ra != rb ? ra < rb : a.downloadRate + a.uploadRate > b.downloadRate + b.uploadRate
    }
    var state = SharedTransferState()
    state.downloadRate = update.statistics.downloadRate
    state.uploadRate = update.statistics.uploadRate
    state.activeCount = torrents.filter { $0.activity.isActive }.count
    state.downloadingCount = downloading.count
    state.seedingCount = torrents.filter { $0.activity == .seeding }.count
    state.queuedCount = torrents.filter { $0.activity.isQueued }.count
    state.pausedCount = torrents.filter { $0.activity == .paused || $0.activity == .stopped }.count
    state.completedCount = torrents.filter(\.isComplete).count
    state.totalCount = torrents.count
    state.overallProgress =
      wanted > 0 ? Double(downloading.reduce(Int64(0)) { $0 + $1.completedSize }) / Double(wanted) : nil
    state.alternativeSpeeds = alternativeSpeeds
    state.sessionDownloaded = update.statistics.sessionDownloaded
    state.sessionUploaded = update.statistics.sessionUploaded
    state.appIsRunning = true
    state.transfers = ordered.filter { !$0.isComplete || $0.activity.isActive }.prefix(8).map(transfer)
    if includeCompleted {
      state.recentlyCompleted = torrents.filter { $0.completedDate != nil }
        .sorted { ($0.completedDate ?? .distantPast) > ($1.completedDate ?? .distantPast) }
        .prefix(4).map(transfer)
    }

    let signature = torrents.map { "\($0.id.rawValue):\($0.activity.rawValue):\($0.isComplete)" }.joined(separator: ",")
      + "|\(alternativeSpeeds)|\(includeCompleted)"
    let now = Date()
    let meaningful = signature != lastSignature
    if meaningful || now.timeIntervalSince(lastWrite) > 10 {
      state.write()
      lastWrite = now
    }
    if meaningful || (state.activeCount > 0 && now.timeIntervalSince(lastReload) > 60) {
      lastSignature = signature
      lastReload = now
      WidgetCenter.shared.reloadAllTimelines()
      ControlCenter.shared.reloadAllControls()
    }
  }

  /// Ends a widget process left over from before an update, then has the new one draw every widget again.
  func appDidLaunch() {
    WidgetProcess.announceLaunch()
    Task {
      try? await Task.sleep(for: .seconds(2))
      WidgetCenter.shared.reloadAllTimelines()
      ControlCenter.shared.reloadAllControls()
    }
  }

  func appWillTerminate() {
    SharedTransferState.modify { state in
      state.appIsRunning = false
      state.downloadRate = 0
      state.uploadRate = 0
      for i in state.transfers.indices {
        state.transfers[i].downloadRate = 0
        state.transfers[i].uploadRate = 0
      }
    }
    WidgetCenter.shared.reloadAllTimelines()
  }
}

/// Receives commands from widgets, controls and intents via a Darwin notification.
@MainActor
final class CommandObserver {
  private let handler: ([SharedCommand]) -> Void

  init(handler: @escaping ([SharedCommand]) -> Void) {
    self.handler = handler
    for name in [SharedCommands.notificationName, SharedCommands.formerNotificationName] {
      CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(),
        { _, observer, _, _, _ in
          guard let observer else { return }
          let instance = Unmanaged<CommandObserver>.fromOpaque(observer).takeUnretainedValue()
          Task { @MainActor in instance.drain() }
        },
        name as CFString, nil, .deliverImmediately)
    }
  }

  func drain() {
    let commands = SharedCommands.drain()
    if !commands.isEmpty { handler(commands) }
  }
}

/// Native notifications for finished and failed transfers.
@MainActor
final class CompletionNotifier: NSObject, UNUserNotificationCenterDelegate {
  static let completedCategory = "TRANSFER_COMPLETE"
  static let revealAction = "REVEAL"
  var onOpen: ((TorrentID?) -> Void)?
  var onReveal: ((TorrentID) -> Void)?
  var onOpenMedia: (() -> Void)?
  var onRevealMedia: ((String) -> Void)?
  private let center = UNUserNotificationCenter.current()

  func configure() {
    center.delegate = self
    let reveal = UNNotificationAction(identifier: Self.revealAction, title: String(localized: "Show in Finder"), options: [.foreground])
    center.setNotificationCategories([
      UNNotificationCategory(identifier: Self.completedCategory, actions: [reveal], intentIdentifiers: [])
    ])
  }

  /// Asks for permission when the person turns notifications on in Settings.
  func requestAuthorization() async -> Bool {
    (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
  }

  var authorizationStatus: UNAuthorizationStatus {
    get async { await center.notificationSettings().authorizationStatus }
  }

  func post(title: String, body: String, id: TorrentID, sound: Bool, category: String? = nil) {
    post(title: title, body: body, info: ["torrent": id.rawValue], sound: sound, category: category)
  }

  func post(title: String, body: String, mediaID: String, sound: Bool) {
    post(title: title, body: body, info: ["media": mediaID], sound: sound, category: Self.completedCategory)
  }

  private func post(title: String, body: String, info: [String: String], sound: Bool, category: String?) {
    Task {
      var status = await center.notificationSettings().authorizationStatus
      if status == .notDetermined {
        // First event: deliver quietly to Notification Center without interrupting.
        _ = try? await center.requestAuthorization(options: [.alert, .sound, .provisional])
        status = await center.notificationSettings().authorizationStatus
      }
      guard status == .authorized || status == .provisional else { return }
      let content = UNMutableNotificationContent()
      content.title = title
      content.body = body
      content.userInfo = info
      content.threadIdentifier = "transfers"
      if let category { content.categoryIdentifier = category }
      if sound { content.sound = .default }
      try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification
  ) async -> UNNotificationPresentationOptions {
    [.banner, .list, .sound]
  }

  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
    let raw = response.notification.request.content.userInfo["torrent"] as? String
    let media = response.notification.request.content.userInfo["media"] as? String
    let action = response.actionIdentifier
    await MainActor.run {
      if let media {
        if action == Self.revealAction { onRevealMedia?(media) } else { onOpenMedia?() }
        return
      }
      let id = raw.map { TorrentID(rawValue: $0) }
      if action == Self.revealAction, let id {
        onReveal?(id)
      } else {
        onOpen?(id)
      }
    }
  }
}
