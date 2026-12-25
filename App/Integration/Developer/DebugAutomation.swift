#if DEBUG
import AppKit
import SwiftUI

/// Debug-only hooks for reviewing the interface from the command line:
/// `notifyutil -p app.bitrig.swifttorrent.debug.<action>`. Snapshots are written to the
/// app's temporary folder. Compiled out of Release builds.
@MainActor
final class DebugAutomation {
  static let prefix = "app.bitrig.swifttorrent.debug."
  private let store: TorrentStore
  private let settings: AppSettings
  private let router: WindowRouter
  private var handlers: [String: () -> Void] = [:]

  init(store: TorrentStore, settings: AppSettings, router: WindowRouter) {
    self.store = store
    self.settings = settings
    self.router = router
    handlers = [
      "snapshot": { [weak self] in self?.snapshot() },
      "samples": {
        store.media?.showSamples()
        store.showSamples()
      },
      "media": { store.sidebarSelection = .media },
      "addmedia": { store.downloadMedia() },
      "select": { if let first = store.torrents.first { store.selection = [first.id] } },
      "select2": { store.selection = Set(store.torrents.prefix(3).map(\.id)) },
      "deselect": { store.selection = [] },
      "inspector": { UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: "showsInspectorPanel"), forKey: "showsInspectorPanel") },
      "settings": { router.showSettings() },
      "mini": { router.showMiniPanel() },
      "magnet": { store.isAddingMagnet = true },
      "dark": { settings.appearance = .dark },
      "light": { settings.appearance = .light },
      "system": { settings.appearance = .system },
      "compact": { settings.compactRows.toggle() },
      "feeds": { store.sidebarSelection = .feeds },
      "all": { store.sidebarSelection = .filter(.all) },
      "wide": { NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }?.setFrame(NSRect(x: 80, y: 80, width: 1480, height: 900), display: true, animate: false) },
      "narrow": { NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }?.setFrame(NSRect(x: 80, y: 80, width: 1120, height: 720), display: true, animate: false) },
      "onboarding": { UserDefaults.standard.set(false, forKey: "hasCompletedOnboarding") },
      "onboarded": { UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding") },
      "icons": { [weak self] in self?.renderDockStates() },
      "onboardingshot": {
        let host = NSHostingView(rootView: PermissionsOnboardingView().environment(settings))
        host.frame = NSRect(x: 0, y: 0, width: 580, height: 640)
        host.appearance = NSApp.effectiveAppearance
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        Task { @MainActor in
          try? await Task.sleep(for: .milliseconds(600))
          guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
          host.cacheDisplay(in: host.bounds, to: rep)
          let url = URL(filePath: NSTemporaryDirectory()).appending(path: "Snapshots/onboarding.png")
          try? rep.representation(using: .png, properties: [:])?.write(to: url)
          _ = window
        }
      },
      "open": { router.showMainWindow() },
      "menuopen": {
        var log: [String] = []
        if let windowMenu = NSApp.windowsMenu {
          for (index, item) in windowMenu.items.enumerated() {
            log.append("\(index): \(item.title) action=\(item.action.map(NSStringFromSelector) ?? "-")")
          }
          if let item = windowMenu.items.first(where: { $0.title == "SwiftTorrent" }) {
            windowMenu.performActionForItem(at: windowMenu.index(of: item))
            log.append("performed")
          }
        } else {
          log.append("no windows menu")
        }
        let url = URL(filePath: NSTemporaryDirectory()).appending(path: "Snapshots/menu.txt")
        try? log.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
      },
      "update": {
        // Uses the menu item itself, so whether it's enabled is part of the check.
        let title = String(localized: "Check for Updates…")
        guard let menu = NSApp.mainMenu?.items.first?.submenu, let index = menu.items.firstIndex(where: { $0.title == title }) else { return }
        menu.update()
        if menu.items[index].isEnabled { menu.performActionForItem(at: index) }
      },
      "prefs": {
        let keys = ["showsSidebarPanel", "showsInspectorPanel", "hasCompletedOnboarding"]
        let text = keys.map { "\($0)=\(UserDefaults.standard.object(forKey: $0).map { "\($0)" } ?? "nil")" }.joined(separator: " ")
        let url = URL(filePath: NSTemporaryDirectory()).appending(path: "Snapshots/prefs.txt")
        let previous = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try? (previous + text + "\n").write(to: url, atomically: true, encoding: .utf8)
      },
      "windows": {
        let lines = NSApp.windows.map {
          "\($0.className) id=\($0.identifier?.rawValue ?? "-") title=\($0.title) visible=\($0.isVisible) frame=\(NSStringFromRect($0.frame)) level=\($0.level.rawValue)"
        }
        let url = URL(filePath: NSTemporaryDirectory()).appending(path: "Snapshots/windows.txt")
        try? (lines.joined(separator: "\n") + "\nrouter=\(router.openWindow != nil)").write(to: url, atomically: true, encoding: .utf8)
      },
      "activate": {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }?.makeKeyAndOrderFront(nil)
      },
    ]
    for tab in ["general", "files", "peers", "trackers", "pieces", "activity"] {
      handlers["tab." + tab] = { UserDefaults.standard.set(tab, forKey: "inspectorTab") }
    }
    for name in handlers.keys {
      CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(),
        { _, observer, name, _, _ in
          guard let observer, let raw = name?.rawValue as String? else { return }
          let instance = Unmanaged<DebugAutomation>.fromOpaque(observer).takeUnretainedValue()
          let action = String(raw.dropFirst(DebugAutomation.prefix.count))
          Task { @MainActor in instance.handlers[action]?() }
        }, (Self.prefix + name) as CFString, nil, .deliverImmediately)
    }
  }

  /// Renders the Dock tile in each state with the system-rendered icon.
  private func renderDockStates() {
    let folder = URL(filePath: NSTemporaryDirectory()).appending(path: "Snapshots")
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let states: [(String, Double?)] = [("idle", nil), ("preparing", 0), ("25", 0.25), ("50", 0.5), ("75", 0.75), ("full", 1)]
    for (name, level) in states {
      let view = DockProgressView(frame: NSRect(x: 0, y: 0, width: 256, height: 256))
      view.appearance = NSApp.effectiveAppearance
      if let level { view.level = level }
      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
      if level == nil {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        DockProgressView.systemIcon().draw(in: view.bounds)
        NSGraphicsContext.restoreGraphicsState()
      } else {
        view.cacheDisplay(in: view.bounds, to: rep)
      }
      try? rep.representation(using: .png, properties: [:])?.write(to: folder.appending(path: "dock-\(name).png"))
    }
  }

  /// Renders every visible window of this app into PNG files.
  private func snapshot() {
    let folder = URL(filePath: NSTemporaryDirectory()).appending(path: "Snapshots")
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")
    for (index, window) in NSApp.windows.enumerated() where window.isVisible && window.frame.width > 50 {
      var image: CGImage?
      if let symbol {
        let create = unsafeBitCast(symbol, to: CreateImage.self)
        // kCGWindowListOptionIncludingWindow = 1 << 3, kCGWindowImageBoundsIgnoreFraming = 1 << 0
        image = create(.null, 1 << 3, UInt32(window.windowNumber), 1 << 0)?.takeRetainedValue()
      }
      if image == nil, let view = window.contentView?.superview ?? window.contentView,
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
      {
        view.cacheDisplay(in: view.bounds, to: rep)
        image = rep.cgImage
      }
      guard let image else { continue }
      let name = window.title.isEmpty ? "window-\(index)" : window.title.replacingOccurrences(of: "/", with: "-")
      let rep = NSBitmapImageRep(cgImage: image)
      try? rep.representation(using: .png, properties: [:])?.write(to: folder.appending(path: "\(name).png"))
    }
  }
}
#endif
