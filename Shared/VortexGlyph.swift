import CoreGraphics
import Foundation
import SwiftUI

/// SwiftTorrent's vortex mark — three streams spiralling into a core — drawn from the same
/// geometry as the app icon so every surface (menu bar, widgets, empty states) matches it.
enum VortexGeometry {
  struct Parameters {
    var outerRadius: CGFloat
    var innerRadius: CGFloat
    var headWidth: CGFloat
    var tailWidth: CGFloat
    var sweep: CGFloat
    var coreRadius: CGFloat
  }

  /// Proportions of the app icon artwork (in a 1024-point design space).
  static let icon = Parameters(outerRadius: 372, innerRadius: 150, headWidth: 150, tailWidth: 14, sweep: 150, coreRadius: 108)
  /// Bolder proportions that stay legible at menu bar sizes.
  static let glyph = Parameters(outerRadius: 360, innerRadius: 182, headWidth: 180, tailWidth: 48, sweep: 134, coreRadius: 116)

  private static let starts: [CGFloat] = [-100, 20, 140]

  /// The mark centred in a design space around the origin.
  static func path(_ p: Parameters) -> CGPath {
    let path = CGMutablePath()
    for start in starts { addArm(to: path, start: start, p) }
    path.addEllipse(in: CGRect(x: -p.coreRadius, y: -p.coreRadius, width: p.coreRadius * 2, height: p.coreRadius * 2))
    return path
  }

  /// The mark scaled to fit `rect`, optically centred, in y-down coordinates.
  static func path(in rect: CGRect, _ p: Parameters = glyph) -> CGPath {
    let base = path(p)
    let bounds = base.boundingBoxOfPath
    let scale = min(rect.width / bounds.width, rect.height / bounds.height)
    var transform = CGAffineTransform(translationX: rect.midX, y: rect.midY)
      .scaledBy(x: scale, y: scale)
      .translatedBy(x: -bounds.midX, y: -bounds.midY)
    return base.copy(using: &transform) ?? base
  }

  private static func addArm(to path: CGMutablePath, start: CGFloat, _ p: Parameters) {
    func center(_ t: CGFloat) -> CGPoint {
      let angle = (start + p.sweep * t) * .pi / 180
      let radius = p.outerRadius + (p.innerRadius - p.outerRadius) * pow(t, 0.9)
      return CGPoint(x: radius * cos(angle), y: radius * sin(angle))
    }
    func halfWidth(_ t: CGFloat) -> CGFloat {
      (p.tailWidth + (p.headWidth - p.tailWidth) * pow(1 - t, 1.15)) / 2
    }
    func frame(_ t: CGFloat) -> (point: CGPoint, tangent: CGPoint, normal: CGPoint) {
      let a = center(max(t - 0.0005, 0))
      let b = center(min(t + 0.0005, 1))
      let length = max(hypot(b.x - a.x, b.y - a.y), .ulpOfOne)
      let tangent = CGPoint(x: (b.x - a.x) / length, y: (b.y - a.y) / length)
      return (center(t), tangent, CGPoint(x: -tangent.y, y: tangent.x))
    }

    let steps = 96
    var left: [CGPoint] = []
    var right: [CGPoint] = []
    for i in 0...steps {
      let t = CGFloat(i) / CGFloat(steps)
      let f = frame(t)
      let w = halfWidth(t)
      left.append(CGPoint(x: f.point.x + f.normal.x * w, y: f.point.y + f.normal.y * w))
      right.append(CGPoint(x: f.point.x - f.normal.x * w, y: f.point.y - f.normal.y * w))
    }
    // Rounded head: a half circle from the right edge, around the back, to the left edge.
    let head = frame(0)
    let headRadius = halfWidth(0)
    path.move(to: right[0])
    for k in 0...24 {
      let a = CGFloat.pi * CGFloat(k) / 24
      path.addLine(to: CGPoint(
        x: head.point.x + (-head.normal.x * cos(a) - head.tangent.x * sin(a)) * headRadius,
        y: head.point.y + (-head.normal.y * cos(a) - head.tangent.y * sin(a)) * headRadius))
    }
    for point in left.dropFirst() { path.addLine(to: point) }
    // Rounded tail.
    let tail = frame(1)
    let tailRadius = halfWidth(1)
    for k in 0...12 {
      let a = CGFloat.pi * CGFloat(k) / 12
      path.addLine(to: CGPoint(
        x: tail.point.x + (tail.normal.x * cos(a) + tail.tangent.x * sin(a)) * tailRadius,
        y: tail.point.y + (tail.normal.y * cos(a) + tail.tangent.y * sin(a)) * tailRadius))
    }
    for point in right.reversed().dropLast() { path.addLine(to: point) }
    path.closeSubpath()
  }
}

/// The vortex mark as a SwiftUI shape; style it with `foregroundStyle`.
struct VortexGlyph: Shape {
  var proportions: VortexGeometry.Parameters = VortexGeometry.glyph

  func path(in rect: CGRect) -> Path {
    Path(VortexGeometry.path(in: rect, proportions))
  }
}
