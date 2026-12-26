import AppKit
import OSLog
import Observation
import Sparkle
import SwiftUI

/// Keeps SwiftTorrent up to date with Sparkle, the updater most apps outside the Mac App Store use.
///
/// Sparkle checks a feed (the appcast) attached to the newest GitHub release, verifies each download
/// against the public key in Info.plist, and installs it. Builds without a signing key can't install
/// updates by themselves, so they look at the project's releases on GitHub and offer the download. This
/// class exposes both to Settings, the sidebar and the menus. See Docs/RELEASE.md for publishing an update.
@Observable
@MainActor
final class UpdateController: NSObject {
  /// A newer version, and how far along it is.
  struct AvailableUpdate: Equatable {
    var version: String
    /// Downloaded in the background and waiting for SwiftTorrent to restart.
    var isReadyToInstall = false
    /// Where to get it, when it can't install itself.
    var download: URL?
  }

  /// Whether updates can install themselves, which takes a signing key.
  let installsUpdates: Bool
  private(set) var available: AvailableUpdate?
  private(set) var isChecking = false
  private(set) var lastCheck: Date?

  var checksAutomatically: Bool {
    didSet {
      updater.automaticallyChecksForUpdates = checksAutomatically
      if !installsUpdates { scheduleChecks() }
    }
  }
  var installsAutomatically: Bool {
    didSet { updater.automaticallyDownloadsUpdates = installsAutomatically }
  }

  @ObservationIgnored private let relay: UpdateDelegate
  @ObservationIgnored private let sparkle: SPUStandardUpdaterController
  /// The project on GitHub, such as "owner/name".
  @ObservationIgnored private let repository: String
  @ObservationIgnored private var scheduled: Task<Void, Never>?
  private static let logger = Logger(subsystem: "SwiftTorrent", category: "Updates")
  private static let lastCheckKey = "lastReleaseCheck"
  private static let interval: TimeInterval = 24 * 60 * 60
  @ObservationIgnored private var installAndRelaunch: (() -> Void)?
  private var updater: SPUUpdater { sparkle.updater }

  override init() {
    let info = Bundle.main.infoDictionary ?? [:]
    installsUpdates = Self.canInstall(feed: info["SUFeedURL"] as? String, publicKey: info["SUPublicEDKey"] as? String)
    repository = info["UpdateRepository"] as? String ?? ""
    relay = UpdateDelegate()
    sparkle = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: relay, userDriverDelegate: relay)
    checksAutomatically = sparkle.updater.automaticallyChecksForUpdates
    installsAutomatically = sparkle.updater.automaticallyDownloadsUpdates
    super.init()
    relay.owner = self
  }

  /// The feed address has an empty repository name until one is set in the build settings.
  nonisolated static func canInstall(feed: String?, publicKey: String?) -> Bool {
    guard let feed, let url = URL(string: feed), url.host() != nil, let publicKey, !publicKey.isEmpty else { return false }
    return !url.path().contains("//")
  }

  /// Starts scheduled checks. Sparkle shows an error if it starts without a feed, so it waits for one.
  func start() {
    guard installsUpdates else {
      lastCheck = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date
      scheduleChecks()
      return
    }
    lastCheck = updater.lastUpdateCheckDate
    sparkle.startUpdater()
  }

  /// Checks now and always answers: with the update, that there is none, or why it couldn't check.
  func checkForUpdates() {
    NSApp.activate()
    if let installAndRelaunch {
      installAndRelaunch()
    } else if installsUpdates {
      sparkle.checkForUpdates(nil)
    } else if !isChecking {
      Task { await checkReleases(isAsked: true) }
    }
  }

  // MARK: GitHub releases

  private var installed: (version: String, build: Int) {
    let info = Bundle.main.infoDictionary ?? [:]
    return (info["CFBundleShortVersionString"] as? String ?? "0", Int(info["CFBundleVersion"] as? String ?? "") ?? 0)
  }

  /// Looks once a day while the app is open. Only an answer someone asked for shows an alert.
  private func scheduleChecks() {
    scheduled?.cancel()
    guard checksAutomatically, !repository.isEmpty else { return }
    scheduled = Task { [weak self] in
      while !Task.isCancelled {
        let wait = max((self?.lastCheck?.timeIntervalSinceNow ?? -Self.interval) + Self.interval, 10)
        try? await Task.sleep(for: .seconds(wait))
        guard !Task.isCancelled, let self else { return }
        await self.checkReleases(isAsked: false)
        // Without a connection, look again in an hour rather than right away.
        if (self.lastCheck?.timeIntervalSinceNow ?? -Self.interval) <= -Self.interval { try? await Task.sleep(for: .seconds(3600)) }
      }
    }
  }

  private func checkReleases(isAsked: Bool) async {
    isChecking = true
    let progress = isAsked ? UpdateProgressPanel() : nil
    let result: Result<AppRelease, any Error>
    do { result = .success(try await ReleaseChecker.newest(in: repository)) } catch { result = .failure(error) }
    progress?.close()
    isChecking = false

    switch result {
    case .success(let release):
      lastCheck = .now
      UserDefaults.standard.set(lastCheck, forKey: Self.lastCheckKey)
      let installed = installed
      if release.isNewer(than: installed.version, build: installed.build) {
        available = AvailableUpdate(version: Self.name(release.version, release.build), download: release.download)
        if isAsked { await offer(release) }
      } else {
        available = nil
        if isAsked {
          await show(
            String(localized: "You’re Up to Date"),
            String(localized: "SwiftTorrent \(Self.name(installed.version, installed.build)) is the latest version."))
        }
      }
    case .failure(let error):
      Self.logger.error("Couldn't check for updates: \(String(describing: error), privacy: .public)")
      guard isAsked else { return }
      let isOffline = [URLError.notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .timedOut].contains((error as? URLError)?.code)
      let again = await show(
        String(localized: "Couldn’t Check for Updates"),
        isOffline
          ? String(localized: "Check your internet connection and try again.")
          : String(localized: "SwiftTorrent’s releases couldn’t be reached. Try again later."),
        buttons: [String(localized: "Try Again"), String(localized: "Cancel")], style: .warning)
      if again { await checkReleases(isAsked: true) }
    }
  }

  private func offer(_ release: AppRelease) async {
    let installed = installed
    let accepted = await show(
      String(localized: "SwiftTorrent \(Self.name(release.version, release.build)) Is Available"),
      String(localized: "You have \(Self.name(installed.version, installed.build)). Download the new version, open it, and drag SwiftTorrent into Applications to replace this one. Your transfers and settings stay as they are."),
      buttons: [String(localized: "Download Update"), String(localized: "Later")])
    if accepted { NSWorkspace.shared.open(release.download) }
  }

  /// "1.0 (6)", like in the About window.
  static func name(_ version: String, _ build: Int) -> String { build > 0 ? "\(version) (\(build))" : version }

  /// Shows an alert and returns whether its first button was chosen.
  @discardableResult
  private func show(
    _ title: String, _ message: String, buttons: [String] = [String(localized: "OK")], style: NSAlert.Style = .informational
  ) async -> Bool {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    alert.alertStyle = style
    for button in buttons { alert.addButton(withTitle: button) }
    NSApp.activate()
    // Started by the run loop: an alert that runs inside a task would hold up every other task, and
    // with them everything the app shows, until it's closed.
    return await withCheckedContinuation { continuation in
      RunLoop.main.perform(inModes: [.common]) {
        MainActor.assumeIsolated { continuation.resume(returning: alert.runModal() == .alertFirstButtonReturn) }
      }
    }
  }

  // MARK: Sparkle events

  fileprivate func found(version: String) {
    available = AvailableUpdate(version: version)
    lastCheck = .now
  }

  fileprivate func readyToInstall(version: String, install: @escaping () -> Void) {
    installAndRelaunch = install
    available = AvailableUpdate(version: version, isReadyToInstall: true)
  }

  fileprivate func clear() {
    installAndRelaunch = nil
    available = nil
  }

  fileprivate func finishedCheck() { lastCheck = updater.lastUpdateCheckDate }
}

/// Shows that a check is under way, unless it's over almost at once.
@MainActor
private final class UpdateProgressPanel {
  private var panel: NSPanel?
  private var opening: Task<Void, Never>?

  init() {
    opening = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(500))
      guard !Task.isCancelled else { return }
      self?.open()
    }
  }

  private func open() {
    let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    panel.titlebarAppearsTransparent = true
    panel.isReleasedWhenClosed = false
    panel.contentView = NSHostingView(
      rootView: HStack(spacing: 14) {
        ProgressView().controlSize(.small)
        Text("Checking for updates…")
      }
      .padding(.horizontal, 28)
      .padding(.vertical, 22))
    panel.setContentSize(panel.contentView?.fittingSize ?? .zero)
    panel.center()
    panel.makeKeyAndOrderFront(nil)
    self.panel = panel
  }

  func close() {
    opening?.cancel()
    panel?.close()
    panel = nil
  }
}

/// Receives Sparkle's callbacks, which arrive on the main thread.
private final class UpdateDelegate: NSObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
  weak var owner: UpdateController?

  /// Automatic builds share a version, so the build number tells them apart.
  private static func name(_ item: SUAppcastItem) -> String {
    MainActor.assumeIsolated { UpdateController.name(item.displayVersionString, Int(item.versionString) ?? 0) }
  }

  func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
    owner?.found(version: Self.name(item))
  }

  func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) { owner?.clear() }

  func updater(
    _ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate item: SUAppcastItem, state: SPUUserUpdateState
  ) {
    // “Remind Me Later” keeps the sidebar notice; skipping the version removes it.
    if choice == .skip { owner?.clear() }
  }

  func updater(
    _ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
    immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
  ) -> Bool {
    owner?.readyToInstall(version: Self.name(item), install: immediateInstallHandler)
    return true
  }

  func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
    owner?.finishedCheck()
  }

  // Updates found in the background appear in the sidebar instead of interrupting with an alert,
  // unless SwiftTorrent has only just opened.
  var supportsGentleScheduledUpdateReminders: Bool { true }

  func standardUserDriverShouldHandleShowingScheduledUpdate(
    _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
  ) -> Bool { immediateFocus }
}
