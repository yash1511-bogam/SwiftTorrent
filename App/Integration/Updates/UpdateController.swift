import Foundation
import Observation
import Sparkle

/// Keeps SwiftTorrent up to date with Sparkle, the updater most apps outside the Mac App Store use.
///
/// Sparkle checks a feed (the appcast) attached to the newest GitHub release, verifies each download
/// against the public key in Info.plist, and installs it. This class exposes that to Settings, the
/// sidebar and the menus. See Docs/RELEASE.md for publishing an update.
@Observable
@MainActor
final class UpdateController: NSObject {
  /// A newer version, and how far along it is.
  struct AvailableUpdate: Equatable {
    var version: String
    /// Downloaded in the background and waiting for SwiftTorrent to restart.
    var isReadyToInstall = false
  }

  /// False until the project has a GitHub repository and signing key to check against.
  let isConfigured: Bool
  private(set) var available: AvailableUpdate?
  private(set) var canCheck = false
  private(set) var lastCheck: Date?

  var checksAutomatically: Bool {
    didSet { updater.automaticallyChecksForUpdates = checksAutomatically }
  }
  var installsAutomatically: Bool {
    didSet { updater.automaticallyDownloadsUpdates = installsAutomatically }
  }

  @ObservationIgnored private let relay: UpdateDelegate
  @ObservationIgnored private let sparkle: SPUStandardUpdaterController
  @ObservationIgnored private var canCheckObservation: NSKeyValueObservation?
  @ObservationIgnored private var installAndRelaunch: (() -> Void)?
  private var updater: SPUUpdater { sparkle.updater }

  override init() {
    let info = Bundle.main.infoDictionary ?? [:]
    isConfigured = Self.isConfigured(
      feed: info["SUFeedURL"] as? String, publicKey: info["SUPublicEDKey"] as? String)
    relay = UpdateDelegate()
    sparkle = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: relay, userDriverDelegate: relay)
    checksAutomatically = sparkle.updater.automaticallyChecksForUpdates
    installsAutomatically = sparkle.updater.automaticallyDownloadsUpdates
    super.init()
    relay.owner = self
  }

  /// The feed address has an empty repository name until one is set in the build settings.
  nonisolated static func isConfigured(feed: String?, publicKey: String?) -> Bool {
    guard let feed, let url = URL(string: feed), url.host() != nil, let publicKey, !publicKey.isEmpty else { return false }
    return !url.path().contains("//")
  }

  /// Starts scheduled checks. Sparkle shows an error if it starts without a feed, so it waits for one.
  func start() {
    guard isConfigured else { return }
    lastCheck = updater.lastUpdateCheckDate
    canCheckObservation = updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
      MainActor.assumeIsolated { self?.canCheck = updater.canCheckForUpdates }
    }
    sparkle.startUpdater()
  }

  /// Checks now, or continues with the update that's already been found.
  func checkForUpdates() {
    guard isConfigured else { return }
    if let installAndRelaunch {
      installAndRelaunch()
    } else {
      sparkle.checkForUpdates(nil)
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

/// Receives Sparkle's callbacks, which arrive on the main thread.
private final class UpdateDelegate: NSObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
  weak var owner: UpdateController?

  func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
    owner?.found(version: item.displayVersionString)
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
    owner?.readyToInstall(version: item.displayVersionString, install: immediateInstallHandler)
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
