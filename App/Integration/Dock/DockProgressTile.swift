import AppKit

/// What the Dock tile should communicate.
enum DockProgressState: Equatable, Sendable {
  /// Nothing is transferring. The Dock shows the system-rendered icon untouched.
  case idle
  /// Transfers are active; `fraction` is their combined progress (0…1), or nil while sizes are
  /// unknown (magnet links fetching metadata).
  case transferring(fraction: Double?)
}

/// Drives SwiftTorrent's Dock tile.
///
/// While transfers run, the icon itself is the indicator: it's dimmed and fills with its normal
/// colours from bottom to top. The base artwork is the icon the system renders for the person's
/// chosen icon style (Default, Dark, Clear or Tinted), and it's refreshed whenever the appearance
/// changes. When idle, the custom tile is removed so the Dock shows the live system icon.
///
/// The tile redraws only when the visible level changes (in half-percent steps), never on a timer.
@MainActor
final class DockProgressController {
  private var tileView: DockProgressView?
  private var displayedStep: Int?
  private var appearanceObservation: NSKeyValueObservation?
  private var dockTile: NSDockTile { NSApp.dockTile }

  init() {}

  func update(_ state: DockProgressState) {
    switch state {
    case .idle:
      guard tileView != nil else { return }
      displayedStep = nil
      tileView = nil
      appearanceObservation = nil
      dockTile.contentView = nil
      dockTile.display()
    case .transferring(let fraction):
      let level = fraction.map { $0.isFinite ? min(max($0, 0), 1) : 0 } ?? 0
      let step = Int((level * 200).rounded(.down))
      guard displayedStep != step else { return }
      displayedStep = step
      installTileView().level = level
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

/// Draws the app icon filled up to a level. Uses AppKit drawing so `NSDockTile.display()`
/// renders synchronously and deterministically.
final class DockProgressView: NSView {
  /// How much of the icon is filled, from the bottom (0…1).
  var level: Double = 0 {
    didSet { if level != oldValue { needsDisplay = true } }
  }

  /// The icon that fills: by default, the icon as the system currently renders it.
  var iconImage: NSImage? = DockProgressView.systemIcon() {
    didSet { glow = nil }
  }

  /// The colour that lifts the filled part of a dark icon, found the first time it's needed.
  private var glow: NSColor??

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
    guard let iconImage, let context = NSGraphicsContext.current?.cgContext else { return }
    iconImage.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)

    // The artwork occupies the icon grid's rounded square (824 of 1024 points).
    let side = min(bounds.width, bounds.height)
    let art = NSRect(x: bounds.midX - side * 0.4023, y: bounds.midY - side * 0.4023, width: side * 0.8047, height: side * 0.8047)
    // A transfer that has begun always shows a little, and one that isn't finished never looks full.
    let filled = level <= 0 ? 0 : level >= 1 ? 1 : min(max(level, 0.04), 0.96)
    let edge = art.minY + art.height * filled

    // Everything is drawn on top of the icon's own pixels, so its outline and shadow stay intact.
    if filled < 1 {
      context.saveGState()
      context.clip(to: NSRect(x: art.minX, y: edge, width: art.width, height: art.maxY - edge))
      context.addPath(CGPath(roundedRect: art, cornerWidth: art.width * 0.2237, cornerHeight: art.width * 0.2237, transform: nil))
      context.clip()
      context.setBlendMode(.saturation)
      context.setFillColor(CGColor(gray: 0.5, alpha: 0.85))
      context.fill(art)
      context.setBlendMode(.sourceAtop)
      context.setFillColor(CGColor(gray: 0, alpha: 0.5))
      context.fill(art)
      context.restoreGState()
    }
    if filled > 0, filled < 1, let glow = resolvedGlow(for: iconImage) {
      context.saveGState()
      context.clip(to: NSRect(x: art.minX, y: art.minY, width: art.width, height: edge - art.minY))
      context.setBlendMode(.sourceAtop)
      // Strongest at the surface, so the level is clear and the icon keeps its own look below.
      let colors = [glow.withAlphaComponent(0.5).cgColor, glow.withAlphaComponent(0.12).cgColor] as CFArray
      if let gradient = CGGradient(colorsSpace: nil, colors: colors, locations: [0, 1]) {
        context.drawLinearGradient(
          gradient, start: CGPoint(x: art.midX, y: edge), end: CGPoint(x: art.midX, y: max(edge - art.height * 0.6, art.minY)),
          options: [.drawsAfterEndLocation])
      }
      context.restoreGState()
    }
  }

  /// Dark icon styles are nearly black, so dimming alone barely shows the level. Their filled part
  /// is lifted with the colour of the mark itself, which suits any tint. Light styles need no help.
  private func resolvedGlow(for image: NSImage) -> NSColor? {
    if let glow { return glow }
    var result: NSColor?
    if let sample = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    {
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: sample)
      image.draw(in: NSRect(x: 0, y: 0, width: 64, height: 64))
      NSGraphicsContext.restoreGraphicsState()
      // The upper right of the background, and the core of the mark, slightly below the centre.
      let background = sample.colorAt(x: 50, y: 14)?.usingColorSpace(.deviceRGB)
      let mark = sample.colorAt(x: 31, y: 34)?.usingColorSpace(.deviceRGB)
      if let background, let mark, Self.luminance(background) < 0.3 { result = mark.withAlphaComponent(1) }
    }
    glow = .some(result)
    return result
  }

  private static func luminance(_ color: NSColor) -> CGFloat {
    0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
  }
}
