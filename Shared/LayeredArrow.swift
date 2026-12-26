import CoreGraphics
import SwiftUI
import WidgetKit

/// Swirl's mark: the six layered arrows from the app icon, drawn as shapes so they stay sharp from the menu
/// bar to an empty window. The icon's own artwork is in AppIcon.icon.
enum ArrowArtwork {
  struct Layer: Sendable {
    /// The size compared to the outermost arrow, and how far down the icon's artwork its middle is.
    let scale: CGFloat, middle: CGFloat
    let top: Tone, bottom: Tone
    /// How strongly it shows when the arrow has a single colour, as in the icon's tinted style.
    let strength: Double
  }

  /// A Display P3 colour.
  struct Tone: Sendable {
    let red: Double, green: Double, blue: Double
    var color: Color { Color(.displayP3, red: red, green: green, blue: blue) }
  }

  /// From the outermost, blue one to the gold one in front.
  static let layers = [
    Layer(scale: 1, middle: 500, top: Tone(red: 0.12, green: 0.52, blue: 0.86), bottom: Tone(red: 0.18, green: 0.33, blue: 0.80), strength: 0.30),
    Layer(scale: 0.802, middle: 552.5, top: Tone(red: 0.31, green: 0.21, blue: 0.82), bottom: Tone(red: 0.46, green: 0.18, blue: 0.72), strength: 0.24),
    Layer(scale: 0.625, middle: 599, top: Tone(red: 0.60, green: 0.17, blue: 0.79), bottom: Tone(red: 0.68, green: 0.17, blue: 0.56), strength: 0.28),
    Layer(scale: 0.471, middle: 639.5, top: Tone(red: 0.81, green: 0.19, blue: 0.48), bottom: Tone(red: 0.76, green: 0.18, blue: 0.29), strength: 0.34),
    Layer(scale: 0.334, middle: 675, top: Tone(red: 0.88, green: 0.25, blue: 0.21), bottom: Tone(red: 0.80, green: 0.36, blue: 0.10), strength: 0.45),
    Layer(scale: 0.216, middle: 707, top: Tone(red: 1.00, green: 0.88, blue: 0.47), bottom: Tone(red: 0.98, green: 0.70, blue: 0.22), strength: 1),
  ]

  /// The corners of the outermost arrow in the icon's 1024-point artwork, and how round each one is.
  private static let corners: [(x: CGFloat, y: CGFloat, radius: CGFloat)] = [
    (374, 192, 62), (650, 192, 62), (650, 484, 34), (846, 484, 66), (512, 842, 70), (178, 484, 66), (374, 484, 34),
  ]

  // Never changes once it's made, so any thread can read it.
  private nonisolated(unsafe) static let outermost: CGPath = {
    let path = CGMutablePath(), points = corners.map { CGPoint(x: $0.x, y: $0.y) }
    let last = points[points.count - 1]
    path.move(to: CGPoint(x: (last.x + points[0].x) / 2, y: (last.y + points[0].y) / 2))
    for (index, corner) in corners.enumerated() {
      path.addArc(tangent1End: points[index], tangent2End: points[(index + 1) % points.count], radius: corner.radius)
    }
    path.closeSubpath()
    return path
  }()

  /// The outermost arrow in the artwork's own coordinates.
  static let outline = Path(outermost)

  /// Where a layer starts and ends within the outermost arrow, from its top (0) to its tip (1).
  static func extent(of layer: Layer) -> (top: CGFloat, bottom: CGFloat) {
    let bounds = outermost.boundingBoxOfPath, middle = (layer.middle - bounds.minY) / bounds.height
    return (middle - layer.scale / 2, middle + layer.scale / 2)
  }

  /// One of the arrows in y-down coordinates, placed so that the outermost one fits `rect`, centred.
  static func path(_ layer: Layer, in rect: CGRect) -> CGPath {
    let bounds = outermost.boundingBoxOfPath
    let fit = min(rect.width / bounds.width, rect.height / bounds.height)
    var transform = CGAffineTransform(translationX: rect.midX, y: rect.midY + (layer.middle - bounds.midY) * fit)
      .scaledBy(x: fit * layer.scale, y: fit * layer.scale)
      .translatedBy(x: -bounds.midX, y: -bounds.midY)
    return outermost.copy(using: &transform) ?? outermost
  }

  /// Draws the arrow in one solid colour into a y-down context, for the menu bar. Every other layer, with a
  /// clear gap around each, still reads as arrows on top of one another there; all six would run together.
  static func drawSolid(in rect: CGRect, context: CGContext) {
    context.beginTransparencyLayer(auxiliaryInfo: nil)
    context.setFillColor(CGColor(gray: 0, alpha: 1))
    context.setLineJoin(.round)
    context.setLineWidth(rect.height / 8.5)
    for index in stride(from: 0, to: layers.count, by: 2) {
      let path = path(layers[index], in: rect)
      if index > 0 {
        context.setBlendMode(.clear)
        context.addPath(path)
        context.strokePath()
      }
      context.setBlendMode(.normal)
      context.addPath(path)
      context.fillPath()
    }
    context.endTransparencyLayer()
  }
}

/// One layer of the arrow, or the part of it below a level. Intersecting paths instead of masking a view also
/// works where the system draws the view from an archive, as it does for widgets and Live Activities.
private struct ArrowLayer: Shape {
  let layer: ArrowArtwork.Layer
  /// How much of the whole arrow shows, from its tip up (0…1).
  var level: CGFloat = 1

  func path(in rect: CGRect) -> Path {
    guard level > 0 else { return Path() }
    let full = Path(ArrowArtwork.path(layer, in: rect))
    guard level < 1 else { return full }
    let whole = ArrowArtwork.path(ArrowArtwork.layers[0], in: rect).boundingBoxOfPath
    let height = (whole.height * level * 2).rounded() / 2
    return full.intersection(Path(CGRect(x: rect.minX, y: whole.maxY - height, width: rect.width, height: height)))
  }
}

/// The app icon's arrow. In widgets that the system tints, it becomes shades of that one colour.
struct LayeredArrow: View {
  let size: CGFloat
  var level: CGFloat = 1
  /// Shades of white instead of the icon's colours.
  var isPlain = false
  @Environment(\.widgetRenderingMode) private var renderingMode

  var body: some View {
    ZStack {
      ForEach(ArrowArtwork.layers.indices, id: \.self) { index in
        let layer = ArrowArtwork.layers[index], shape = ArrowLayer(layer: layer, level: level)
        let extent = ArrowArtwork.extent(of: layer)
        if isPlain || renderingMode != .fullColor {
          shape.fill(.white.opacity(layer.strength))
        } else {
          shape.fill(
            LinearGradient(
              colors: [layer.top.color, layer.bottom.color], startPoint: UnitPoint(x: 0.5, y: extent.top),
              endPoint: UnitPoint(x: 0.5, y: extent.bottom)))
          // The glass edge of the icon's layers. Any smaller, it would only blur them.
          if size >= 28 {
            shape.stroke(.white.opacity(0.28), lineWidth: size / 110)
          }
        }
      }
    }
    .frame(width: size, height: size)
    .accessibilityHidden(true)
  }
}
