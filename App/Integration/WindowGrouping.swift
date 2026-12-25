import AppKit
import Sparkle
import SwiftUI

/// Keeps Settings, Help and the update windows attached to the main window, so Mission Control and
/// Stage Manager show them together as one window instead of scattering them.
///
/// macOS groups a window with its child windows. Children also stay above the main window, move
/// with it, and follow it to other spaces. While one is open it keeps the focus: clicking the main
/// window behind it does nothing, and closing it hands the focus back. When the main window closes
/// they're released first, because closing a parent would hide them too.
@MainActor
final class WindowGrouping {
  static let shared = WindowGrouping()
  private var observers: [any NSObjectProtocol] = []
  private var clicks: Any?

  private init() {
    clicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
      let window = event.window
      let isBlocked = MainActor.assumeIsolated {
        guard let window, let front = Self.companion(inFrontOf: window) else { return false }
        front.makeKeyAndOrderFront(nil)
        return true
      }
      return isBlocked ? nil : event
    }
    observe(NSWindow.didBecomeKeyNotification) { [weak self] in self?.windowBecameKey($0) }
    observe(NSWindow.didChangeOcclusionStateNotification) { [weak self] in self?.windowAppeared($0) }
    observe(NSWindow.willCloseNotification) { [weak self] in self?.windowWillClose($0) }
  }

  private func observe(_ name: Notification.Name, handler: @escaping @MainActor (NSWindow) -> Void) {
    observers.append(
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { notification in
        let window = notification.object as? NSWindow
        MainActor.assumeIsolated { if let window { handler(window) } }
      })
  }

  /// Closes Settings and Help and returns to the main window, for commands that need it.
  static func dismissCompanions() {
    for window in NSApp.windows where window.isVisible && isOwn(window) { window.close() }
  }

  /// The window holding the focus in front of the main window or one of its sheets.
  private static func companion(inFrontOf window: NSWindow) -> NSWindow? {
    let main = window.sheetParent ?? window
    guard isMain(main) else { return nil }
    return main.childWindows?.last { $0.isVisible && isCompanion($0) }
  }

  private func windowBecameKey(_ window: NSWindow) {
    if let front = Self.companion(inFrontOf: window) {
      // Reached without a click, such as with ⌘` or by switching apps.
      DispatchQueue.main.async { if front.isVisible { front.makeKey() } }
    } else if Self.isMain(window) {
      // The main window opened after Settings, or came back from the Dock.
      for companion in NSApp.windows where companion.isVisible && Self.isCompanion(companion) {
        attach(companion, to: window, centered: false)
      }
    } else {
      windowAppeared(window)
    }
  }

  /// Windows can also open without the focus, such as while another app is in front.
  fileprivate func windowAppeared(_ window: NSWindow) {
    guard window.isVisible, window.parent == nil, Self.isCompanion(window),
      let main = NSApp.windows.first(where: { Self.isMain($0) && $0.isVisible && !$0.isMiniaturized })
    else { return }
    attach(window, to: main, centered: true)
  }

  private func windowWillClose(_ window: NSWindow) {
    if Self.isMain(window) {
      for child in window.childWindows ?? [] where Self.isCompanion(child) { window.removeChildWindow(child) }
    } else if let parent = window.parent, Self.isMain(parent), Self.isCompanion(window) {
      parent.removeChildWindow(window)
      DispatchQueue.main.async { if parent.isVisible, NSApp.isActive { parent.makeKeyAndOrderFront(nil) } }
    }
  }

  private func attach(_ window: NSWindow, to main: NSWindow, centered: Bool) {
    guard window.parent == nil, window.sheetParent == nil else { return }
    if centered { Self.center(window, over: main) }
    main.addChildWindow(window, ordered: .above)
  }

  /// Centres a window over the main one, without leaving the screen.
  private static func center(_ window: NSWindow, over main: NSWindow) {
    var frame = window.frame
    frame.origin = NSPoint(x: main.frame.midX - frame.width / 2, y: main.frame.midY - frame.height / 2)
    if let visible = main.screen?.visibleFrame {
      frame.origin.x = max(min(frame.origin.x, visible.maxX - frame.width), visible.minX)
      frame.origin.y = max(min(frame.origin.y, visible.maxY - frame.height), visible.minY)
    }
    window.setFrameOrigin(NSPoint(x: frame.origin.x.rounded(), y: frame.origin.y.rounded()))
  }

  private static func isMain(_ window: NSWindow) -> Bool { window.identifier?.rawValue.hasPrefix("main") == true }

  /// Settings and Help.
  private static func isOwn(_ window: NSWindow) -> Bool {
    ["settings", "help"].contains { window.identifier?.rawValue.hasPrefix($0) == true }
  }

  private static func isCompanion(_ window: NSWindow) -> Bool {
    if isOwn(window) { return true }
    // Sparkle's "update available" and progress windows.
    guard let controller = window.windowController else { return false }
    return Bundle(for: type(of: controller)) == Bundle(for: SPUUpdater.self)
  }
}

extension View {
  /// Groups this view's window with the main window as soon as it opens.
  func groupedWithMainWindow() -> some View { background(WindowFinder().accessibilityHidden(true)) }
}

private struct WindowFinder: NSViewRepresentable {
  final class FinderView: NSView {
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      // The window isn't on screen yet, so wait until it is.
      Task { @MainActor [weak self] in
        for _ in 0..<20 {
          guard let window = self?.window else { return }
          if window.isVisible { return WindowGrouping.shared.windowAppeared(window) }
          try? await Task.sleep(for: .milliseconds(25))
        }
      }
    }
  }

  func makeNSView(context: Context) -> FinderView { FinderView() }
  func updateNSView(_ view: FinderView, context: Context) {}
}
