import AppKit

/// What the Dock tile should communicate.
enum DockProgressState: Equatable, Sendable {
  /// Nothing is transferring. The Dock shows the system-rendered icon untouched.
  case idle
  /// Downloads are starting but their size is unknown (magnet links fetching metadata).
  case preparing
  /// Downloads are active; `fraction` is the combined progress of every download (0…1).
  case downloading(fraction: Double)
  /// Nothing is downloading, but data is being uploaded to peers.
  case uploading
}

/// Drives SwiftTorrent's Dock tile.
///
/// While transfers run, the whole icon becomes the indicator, as when the App Store installs
/// an app: the artwork dims and a ring fills around a direction arrow. The base artwork is the
/// icon the system renders for the person's chosen icon style (Default, Dark, Clear or
/// Tinted), and it's refreshed whenever the appearance changes. When idle, the custom tile is
/// removed so the Dock shows the live system icon.
///
/// The tile redraws only when the visible ring changes (in half-percent steps), never on a timer.
@MainActor
final class DockProgressController {
  private var tileView: DockProgressView?
  private var displayed: DockProgressState = .idle
  private var displayedStep: Int?
  private var appearanceObservation: NSKeyValueObservation?
  private var dockTile: NSDockTile { NSApp.dockTile }

  init() {}

  func update(_ state: DockProgressState) {
    switch state {
    case .idle:
      guard displayed != .idle else { return }
      displayed = .idle
      displayedStep = nil
      tileView = nil
      appearanceObservation = nil
      dockTile.contentView = nil
      dockTile.display()
    case .preparing, .uploading:
      guard displayed != state else { return }
      displayed = state
      displayedStep = nil
      installTileView().content = state == .preparing ? .preparing : .uploading
      dockTile.display()
    case .downloading(let fraction):
      let clamped = fraction.isFinite ? min(max(fraction, 0), 1) : 0
      let step = Int((clamped * 200).rounded(.down))
      if case .downloading = displayed, displayedStep == step { return }
      displayed = .downloading(fraction: clamped)
      displayedStep = step
      installTileView().content = .downloading(clamped)
      dockTile.display()
    }
  }

  private func installTileView() -> DockProgressView {
    if let tileView { return tileView }
    let view = DockProgressView(frame: NSRect(origin: .zero, size: dockTile.size))
    tileView = view
    dockTile.contentView = view
    // Re-render the base icon when Light/Dark or the icon style changes.
    appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
      Task { @MainActor in
        self?.tileView?.refreshIcon()
        self?.dockTile.display()
      }
    }
    return view
  }
}

/// Draws the progress state over the app icon. Uses AppKit drawing so `NSDockTile.display()`
/// renders synchronously and deterministically.
final class DockProgressView: NSView {
  enum Content: Equatable {
    case preparing
    case downloading(Double)
    case uploading
  }

  var content: Content = .preparing {
    didSet { if content != oldValue { needsDisplay = true } }
  }

  /// The icon beneath the indicator: by default, the icon as the system currently renders it.
  var iconImage: NSImage? = DockProgressView.systemIcon()

  /// The icon as IconServices renders it for the current icon style and appearance.
  static func systemIcon() -> NSImage {
    NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
  }

  func refreshIcon() {
    iconImage = Self.systemIcon()
    needsDisplay = true
  }

  override var isFlipped: Bool { false }

  override func draw(_ dirtyRect: NSRect) {
    let bounds = self.bounds
    iconImage?.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)

    // The artwork occupies the icon grid's rounded square (824 of 1024 points).
    let side = min(bounds.width, bounds.height)
    let art = NSRect(x: bounds.midX - side * 0.4023, y: bounds.midY - side * 0.4023, width: side * 0.8047, height: side * 0.8047)
    let corner = art.width * 0.2237

    // Dim the artwork so the indicator reads clearly in every icon style.
    NSColor.black.withAlphaComponent(0.42).setFill()
    NSBezierPath(roundedRect: art, xRadius: corner, yRadius: corner).fill()

    let center = NSPoint(x: art.midX, y: art.midY)
    let radius = art.width * 0.30
    let lineWidth = art.width * 0.062

    // Track.
    let track = NSBezierPath()
    track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
    track.lineWidth = lineWidth
    NSColor.white.withAlphaComponent(0.25).setStroke()
    track.stroke()

    // Indicator.
    let ring = NSBezierPath()
    ring.lineWidth = lineWidth
    ring.lineCapStyle = .round
    switch content {
    case .downloading(let fraction):
      if fraction > 0.002 {
        ring.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - 360 * min(fraction, 0.9999), clockwise: true)
        NSColor.white.setStroke()
        ring.stroke()
      }
    case .preparing:
      ring.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: -270, clockwise: true)
      let segment = (2 * .pi * radius) / 10
      ring.setLineDash([segment * 0.38, segment * 0.62], count: 2, phase: 0)
      NSColor.white.withAlphaComponent(0.9).setStroke()
      ring.stroke()
    case .uploading:
      ring.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
      NSColor.white.withAlphaComponent(0.9).setStroke()
      ring.stroke()
    }

    // Direction arrow inside the ring.
    let symbolName =
      switch content {
      case .uploading: "arrow.up"
      default: "arrow.down"
      }
    let configuration = NSImage.SymbolConfiguration(pointSize: art.width * 0.22, weight: .semibold)
      .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
    if let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
      .withSymbolConfiguration(configuration)
    {
      let size = symbol.size
      symbol.draw(in: NSRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height))
    }
  }
}
