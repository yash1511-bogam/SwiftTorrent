import AppKit

/// What the Dock tile should communicate.
enum DockProgressState: Equatable, Sendable {
  /// Nothing is transferring. The Dock shows the system-rendered icon untouched.
  case idle
  /// Transfers are active; `fraction` is their combined progress (0…1), or nil while sizes are
  /// unknown (magnet links fetching metadata).
  case transferring(fraction: Double?)
}

/// Drives Swirl's Dock tile.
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
    didSet { hasDarkBackground = nil }
  }

  /// Found the first time it's needed.
  private var hasDarkBackground: Bool?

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

    // The part that's still to come is a grey, dimmed copy of the icon on top of the real one. Drawing the
    // icon once more as a mask keeps the copy inside its outline, whatever shape the system gives it.
    if filled < 1 {
      context.saveGState()
      context.clip(to: NSRect(x: bounds.minX, y: edge, width: bounds.width, height: bounds.maxY - edge))
      context.beginTransparencyLayer(auxiliaryInfo: nil)
      iconImage.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)
      context.setBlendMode(.saturation)
      context.setFillColor(CGColor(gray: 0.5, alpha: 0.85))
      context.fill(bounds)
      context.setBlendMode(.normal)
      context.setFillColor(CGColor(gray: 0, alpha: 0.5))
      context.fill(bounds)
      iconImage.draw(in: bounds, from: .zero, operation: .destinationIn, fraction: 1)
      context.endTransparencyLayer()
      context.restoreGState()
    }
    // The filled part has the icon's own colours. On a dark background a little white light just below the
    // surface shows where it is.
    if filled > 0, filled < 1, isDark(iconImage) {
      context.saveGState()
      context.clip(to: NSRect(x: art.minX, y: art.minY, width: art.width, height: edge - art.minY))
      context.setBlendMode(.sourceAtop)
      let colors = [CGColor(gray: 1, alpha: 0.20), CGColor(gray: 1, alpha: 0)] as CFArray
      if let gradient = CGGradient(colorsSpace: nil, colors: colors, locations: [0, 1]) {
        context.drawLinearGradient(
          gradient, start: CGPoint(x: art.midX, y: edge), end: CGPoint(x: art.midX, y: max(edge - art.height * 0.3, art.minY)), options: [])
      }
      context.restoreGState()
    }
  }

  /// Whether the icon's background, looked at in its upper right, is nearly black.
  private func isDark(_ image: NSImage) -> Bool {
    if let hasDarkBackground { return hasDarkBackground }
    var result = false
    if let sample = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    {
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: sample)
      image.draw(in: NSRect(x: 0, y: 0, width: 64, height: 64))
      NSGraphicsContext.restoreGraphicsState()
      if let background = sample.colorAt(x: 50, y: 14)?.usingColorSpace(.deviceRGB) { result = Self.luminance(background) < 0.3 }
    }
    hasDarkBackground = result
    return result
  }

  private static func luminance(_ color: NSColor) -> CGFloat {
    0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
  }
}
