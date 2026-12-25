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
  /// The window canvas: neutral near-black in Dark Mode and white in Light Mode, with pure
  /// black or white when Increase Contrast is on. Unlike the standard window background, it
  /// isn't tinted by the desktop picture, so content and glass read neutrally.
  static let canvas = NSColor(name: "SwiftTorrentCanvas") { appearance in
    switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
    case .accessibilityHighContrastDarkAqua: .black
    case .darkAqua: NSColor(srgbRed: 0.067, green: 0.067, blue: 0.071, alpha: 1)
    default: .white
    }
  }
}

extension Color {
  static var canvas: Color { Color(nsColor: .canvas) }
}
