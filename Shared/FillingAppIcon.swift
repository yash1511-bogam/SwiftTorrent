import SwiftUI

/// SwiftTorrent's icon filling from bottom to top as data moves. It's built from solid shapes
/// instead of the detailed app icon so the level still reads at menu bar size, and it carries its
/// own background, so it looks the same on light and dark surfaces.
struct FillingAppIcon: View {
  /// 0…1, or nil while the size is unknown, which shows an empty icon.
  let progress: Double?
  let size: CGFloat

  var body: some View {
    ZStack {
      tile.fill(LinearGradient(colors: [Self.emptyTop, Self.emptyBottom], startPoint: .top, endPoint: .bottom))
      glyph.fill(.white.opacity(0.42))
      Filled(base: tile, level: level)
        .fill(LinearGradient(colors: [Self.fullTop, Self.fullBottom], startPoint: .top, endPoint: .bottom))
      Filled(base: glyph, level: level).fill(.white)
    }
    .frame(width: size, height: size)
  }

  private var tile: RoundedRectangle { RoundedRectangle(cornerRadius: size * 0.235, style: .continuous) }
  private var glyph: InsetGlyph { InsetGlyph(inset: size * 0.13) }

  /// The fill's height in whole half-points, which keeps its edge sharp. A transfer that has begun
  /// always shows a little, and one that isn't finished never looks full.
  private var level: CGFloat {
    guard let progress, progress.isFinite, progress > 0 else { return 0 }
    if progress >= 1 { return size }
    let step = max(size / 18, 1)
    return min(max((size * progress * 2).rounded() / 2, step), size - step)
  }

  private static let fullTop = Color(.displayP3, red: 0.27, green: 0.86, blue: 0.90)
  private static let fullBottom = Color(.displayP3, red: 0.04, green: 0.50, blue: 0.80)
  private static let emptyTop = Color(.displayP3, red: 0.25, green: 0.32, blue: 0.36)
  private static let emptyBottom = Color(.displayP3, red: 0.18, green: 0.24, blue: 0.28)
}

/// The part of a shape below the fill level. Intersecting paths instead of masking a view also
/// works where the system draws the view from an archive, as it does for Live Activities.
private struct Filled<Base: Shape>: Shape {
  let base: Base
  let level: CGFloat

  func path(in rect: CGRect) -> Path {
    guard level > 0 else { return Path() }
    let full = base.path(in: rect)
    guard level < rect.height else { return full }
    return full.intersection(Path(CGRect(x: rect.minX, y: rect.maxY - level, width: rect.width, height: level)))
  }
}

private struct InsetGlyph: Shape {
  let inset: CGFloat
  func path(in rect: CGRect) -> Path { VortexGlyph().path(in: rect.insetBy(dx: inset, dy: inset)) }
}
