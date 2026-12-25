import AppKit
import TorrentEngine

/// The menu shown by right-clicking or Control-clicking the menu bar item.
@MainActor
final class StatusItemMenu: NSObject {
  private let store: TorrentStore
  private let settings: AppSettings
  private let router: WindowRouter
  private let updates: UpdateController

  init(store: TorrentStore, settings: AppSettings, router: WindowRouter, updates: UpdateController) {
    self.store = store
    self.settings = settings
    self.router = router
    self.updates = updates
  }

  /// Built each time it opens, so titles, checkmarks and availability are current.
  func makeMenu() -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false

    menu.addItem(.sectionHeader(title: summary))
    menu.addItem(command(String(localized: "Open SwiftTorrent"), "macwindow", #selector(openMainWindow)))
    menu.addItem(command(String(localized: "Mini Transfers"), "pip", #selector(openMiniPanel)))
    menu.addItem(.separator())

    menu.addItem(command(String(localized: "Open Torrent File…"), "document.badge.plus", #selector(openTorrentFile)))
    menu.addItem(command(String(localized: "Add Magnet Link…"), "link.badge.plus", #selector(addMagnetLink)))
    menu.addItem(command(String(localized: "Download Video or Audio…"), "play.rectangle.on.rectangle", #selector(downloadMedia)))
    menu.addItem(.separator())

    menu.addItem(command(String(localized: "Resume All"), "play.fill", #selector(resumeAll), enabled: store.canResumeAny))
    menu.addItem(command(String(localized: "Pause All"), "pause.fill", #selector(pauseAll), enabled: store.canPauseAny))
    let speeds = command(String(localized: "Alternative Speed Limits"), "tortoise", #selector(toggleAlternativeSpeeds))
    speeds.state = settings.alternativeSpeedsEnabled ? .on : .off
    menu.addItem(speeds)
    menu.addItem(.separator())

    if let update = updates.available {
      menu.addItem(command(String(localized: "Update to Version \(update.version)…"), "arrow.down.circle", #selector(checkForUpdates)))
    } else {
      menu.addItem(
        command(String(localized: "Check for Updates…"), "arrow.triangle.2.circlepath", #selector(checkForUpdates), enabled: !updates.isChecking))
    }
    menu.addItem(command(String(localized: "Settings…"), "gear", #selector(openSettings)))
    menu.addItem(command(String(localized: "SwiftTorrent Help"), "questionmark.circle", #selector(openHelp)))
    menu.addItem(command(String(localized: "Quit SwiftTorrent"), "power", #selector(quit)))
    return menu
  }

  private var summary: String {
    let downloading = store.filterCounts[.downloading] ?? 0
    let seeding = store.filterCounts[.seeding] ?? 0
    switch (downloading, seeding) {
    case (0, 0): return String(localized: "No Active Transfers")
    case (_, 0): return String(localized: "\(downloading) Downloading")
    case (0, _): return String(localized: "\(seeding) Seeding")
    default:
      return [String(localized: "\(downloading) Downloading"), String(localized: "\(seeding) Seeding")].formatted(.list(type: .and, width: .narrow))
    }
  }

  private func command(_ title: String, _ symbol: String, _ action: Selector, enabled: Bool = true) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
    item.target = self
    item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    item.isEnabled = enabled
    return item
  }

  @objc private func openMainWindow() { router.showMainWindow() }
  @objc private func openMiniPanel() { router.showMiniPanel() }
  @objc private func openTorrentFile() {
    router.showMainWindow()
    store.isImportingTorrentFile = true
  }
  @objc private func addMagnetLink() {
    router.showMainWindow()
    store.isAddingMagnet = true
  }
  @objc private func downloadMedia() {
    router.showMainWindow()
    store.downloadMedia()
  }
  @objc private func resumeAll() { store.resumeAll() }
  @objc private func pauseAll() { store.pauseAll() }
  @objc private func toggleAlternativeSpeeds() { store.toggleAlternativeSpeeds() }
  @objc private func checkForUpdates() { updates.checkForUpdates() }
  @objc private func openSettings() { router.showSettings() }
  @objc private func openHelp() { router.showHelp() }
  @objc private func quit() { NSApp.terminate(nil) }
}
