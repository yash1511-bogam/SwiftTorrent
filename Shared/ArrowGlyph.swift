import CoreGraphics
import SwiftUI

/// Swirl's mark: the download arrow from the app icon, as one solid shape for the menu bar, widgets and
/// empty states.
enum ArrowGeometry {
  /// The corners of the outermost arrow in the icon's 1024-point artwork, and how round each one is.
  private static let corners: [(x: CGFloat, y: CGFloat, radius: CGFloat)] = [
    (374, 192, 62), (650, 192, 62), (650, 484, 34), (846, 484, 66), (512, 842, 70), (178, 484, 66), (374, 484, 34),
  ]

  /// The arrow scaled to fit `rect`, centred, in y-down coordinates.
  static func path(in rect: CGRect) -> CGPath {
    let path = CGMutablePath(), points = corners.map { CGPoint(x: $0.x, y: $0.y) }
    let last = points[points.count - 1]
    path.move(to: CGPoint(x: (last.x + points[0].x) / 2, y: (last.y + points[0].y) / 2))
    for (index, corner) in corners.enumerated() {
      path.addArc(tangent1End: points[index], tangent2End: points[(index + 1) % points.count], radius: corner.radius)
    }
    path.closeSubpath()
    let bounds = path.boundingBoxOfPath
    let scale = min(rect.width / bounds.width, rect.height / bounds.height)
    var transform = CGAffineTransform(translationX: rect.midX, y: rect.midY)
      .scaledBy(x: scale, y: scale)
      .translatedBy(x: -bounds.midX, y: -bounds.midY)
    return path.copy(using: &transform) ?? path
  }
}

/// The arrow as a SwiftUI shape; style it with `foregroundStyle`.
struct ArrowGlyph: Shape {
  func path(in rect: CGRect) -> Path { Path(ArrowGeometry.path(in: rect)) }
}
