import SwiftUI

/// Swirl's icon filling from bottom to top as data moves, like the icon in the Dock: the arrow is grey until
/// its colours reach it. It's drawn from shapes instead of the detailed app icon so the level still reads at
/// menu bar size, and it carries its own background, so it looks the same on light and dark surfaces.
struct FillingAppIcon: View {
  /// 0…1, or nil while the size is unknown, which shows an empty icon.
  let progress: Double?
  let size: CGFloat

  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: size * 0.235, style: .continuous)
        .fill(LinearGradient(colors: [Self.top, Self.bottom], startPoint: .top, endPoint: .bottom))
      LayeredArrow(size: size * 0.76, isPlain: true).opacity(level >= 1 ? 0 : 0.45)
      LayeredArrow(size: size * 0.76, level: level)
    }
    .frame(width: size, height: size)
  }

  /// A transfer that has begun always shows a little, and one that isn't finished never looks full.
  private var level: CGFloat {
    guard let progress, progress.isFinite, progress > 0 else { return 0 }
    return progress >= 1 ? 1 : min(max(progress, 0.1), 0.94)
  }

  private static let top = Color(.displayP3, red: 0.17, green: 0.17, blue: 0.19)
  private static let bottom = Color(.displayP3, red: 0.05, green: 0.05, blue: 0.06)
}
