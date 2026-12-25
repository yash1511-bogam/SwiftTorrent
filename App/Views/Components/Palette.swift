import AppKit
import SwiftUI

/// Semantic colours, all drawn from the system palette so SwiftTorrent follows the accent
/// colour chosen in System Settings and adapts to light, dark and increased-contrast modes.
extension Color {
  /// Downloads and primary progress follow the person's accent colour.
  static var download: Color { .accentColor }
  /// Uploading and seeding.
  static var upload: Color { Color(nsColor: .systemGreen) }
  /// Verifying data on disk.
  static var checking: Color { Color(nsColor: .systemPurple) }
}

extension NSColor {
  /// The window canvas: neutral near-black in Dark Mode and a soft cool grey in Light Mode, where
  /// the white panels and cards on top of it stand out. Pure black or white when Increase Contrast
  /// is on. Unlike the standard window background, it isn't tinted by the desktop picture.
  static let canvas = NSColor(name: "SwiftTorrentCanvas") { appearance in
    switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
    case .accessibilityHighContrastDarkAqua: .black
    case .darkAqua: NSColor(srgbRed: 0.067, green: 0.067, blue: 0.071, alpha: 1)
    case .accessibilityHighContrastAqua: .white
    default: NSColor(srgbRed: 0.906, green: 0.918, blue: 0.937, alpha: 1)
    }
  }
}

extension Color {
  static var canvas: Color { Color(nsColor: .canvas) }
  /// Glass panels in Light Mode: white with a hint of the canvas's blue.
  fileprivate static let lightGlass = Color(red: 0.973, green: 0.980, blue: 0.992)
  fileprivate static let lightShadow = Color(red: 0.1, green: 0.15, blue: 0.25)
}

/// Surfaces that sit on the canvas. In Light Mode they're white with a fine edge and a soft shadow, so
/// they're clearly raised. In Dark Mode they're the plain system glass and fills. Glass follows the
/// tint chosen in System Settings in both.
extension View {
  /// A floating Liquid Glass panel or bar.
  func raisedGlass(in shape: some Shape, isInteractive: Bool = false) -> some View {
    modifier(RaisedGlass(shape: shape, glass: isInteractive ? .regular.interactive() : .regular))
  }

  /// A card with content in it. `darkOpacity` is how strong its fill is in Dark Mode.
  func card(cornerRadius: CGFloat, darkOpacity: Double) -> some View {
    modifier(CardBackground(shape: RoundedRectangle(cornerRadius: cornerRadius), darkOpacity: darkOpacity))
  }
}

private struct RaisedGlass<S: Shape>: ViewModifier {
  let shape: S
  let glass: Glass
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  /// Clear enough at the lowest setting to see content pass beneath, and nearly solid at the highest.
  private var lightFill: Double {
    reduceTransparency ? 1 : 0.55 + 0.4 * SystemGlass.shared.tint
  }

  func body(content: Content) -> some View {
    let isLight = colorScheme == .light
    content
      // A fill rather than a glass tint, which turns grey whenever the window isn't in front.
      .background { if isLight { shape.fill(Color.lightGlass.opacity(lightFill)) } }
      .glassEffect(glass, in: shape)
      .overlay { if isLight { shape.stroke(.black.opacity(0.09), lineWidth: 1).allowsHitTesting(false) } }
      .shadow(color: isLight ? Color.lightShadow.opacity(0.10) : .clear, radius: 9, y: 3)
  }
}

private struct CardBackground<S: Shape>: ViewModifier {
  let shape: S
  let darkOpacity: Double
  @Environment(\.colorScheme) private var colorScheme

  func body(content: Content) -> some View {
    if colorScheme == .light {
      content.background {
        shape.fill(.white)
          .shadow(color: .lightShadow.opacity(0.08), radius: 7, y: 2)
          .overlay { shape.stroke(.black.opacity(0.07), lineWidth: 1) }
      }
    } else {
      content.background(.quaternary.opacity(darkOpacity), in: shape)
    }
  }
}

/// How strongly macOS tints Liquid Glass, as chosen in System Settings › Appearance. System glass
/// follows it by itself, so this is only for the fill beneath it in Light Mode.
@Observable
@MainActor
private final class SystemGlass {
  static let shared = SystemGlass()
  private static let key = "NSGlassTintAmount"

  /// From 0, the clearest, to 1.
  private(set) var tint = 0.0
  @ObservationIgnored private var observers: [any NSObjectProtocol] = []

  private init() {
    refresh()
    // Changes arrive as they're made, or at the latest when the person comes back from System Settings.
    for name in [UserDefaults.didChangeNotification, NSApplication.didBecomeActiveNotification] {
      observers.append(
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.refresh() }
        })
    }
  }

  private func refresh() {
    let value = min(max(UserDefaults.standard.double(forKey: Self.key), 0), 1)
    if value != tint { tint = value }
  }
}
