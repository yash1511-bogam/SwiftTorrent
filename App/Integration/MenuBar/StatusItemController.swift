import AppKit
import SwiftUI

/// SwiftTorrent's optional menu bar item: just the icon. Clicking opens a popover with speeds,
/// transfers and quick actions; Control-clicking or right-clicking opens a menu of commands.
@MainActor
final class StatusItemController: NSObject {
  private let item: NSStatusItem
  private let popover = NSPopover()
  private let makeMenu: () -> NSMenu

  init<Content: View>(content: Content, menu: @escaping () -> NSMenu) {
    item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    makeMenu = menu
    super.init()
    if let button = item.button {
      button.image = Self.menuBarImage
      button.imagePosition = .imageOnly
      button.toolTip = "SwiftTorrent"
      button.target = self
      button.action = #selector(handleClick)
      button.sendAction(on: [.leftMouseUp, .rightMouseUp])
      button.setAccessibilityTitle("SwiftTorrent")
    }
    popover.behavior = .transient
    popover.animates = true
    let host = NSHostingController(rootView: content)
    host.sizingOptions = .preferredContentSize
    popover.contentViewController = host
  }

  /// The vortex mark as a template image, so the menu bar tints it for light, dark and
  /// tinted menu bars, matching the app icon.
  static let menuBarImage: NSImage = {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
      guard let context = NSGraphicsContext.current?.cgContext else { return false }
      context.addPath(VortexGeometry.path(in: rect.insetBy(dx: 1, dy: 1)))
      context.setFillColor(NSColor.black.cgColor)
      context.fillPath()
      return true
    }
    image.isTemplate = true
    image.accessibilityDescription = "SwiftTorrent"
    return image
  }()

  /// Speeds aren't drawn in the menu bar, but VoiceOver can still read them from the item.
  func update(downloadRate: Double, uploadRate: Double) {
    let active = downloadRate >= 1 || uploadRate >= 1
    item.button?.setAccessibilityValue(
      active
        ? String(localized: "Downloading at \(Format.rate(downloadRate)), uploading at \(Format.rate(uploadRate))")
        : String(localized: "Idle"))
  }

  @objc private func handleClick() {
    let event = NSApp.currentEvent
    if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
      showMenu()
    } else {
      togglePopover()
    }
  }

  private func showMenu() {
    popover.performClose(nil)
    // Attaching the menu only while it's open gives it the standard position and highlight,
    // and leaves ordinary clicks to the popover.
    item.menu = makeMenu()
    item.button?.performClick(nil)
    item.menu = nil
  }

  private func togglePopover() {
    guard let button = item.button else { return }
    if popover.isShown {
      popover.performClose(nil)
    } else {
      popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
      popover.contentViewController?.view.window?.makeKey()
    }
  }

  func closePopover() { popover.performClose(nil) }

  func remove() {
    popover.performClose(nil)
    NSStatusBar.system.removeStatusItem(item)
  }
}
