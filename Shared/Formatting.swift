import Foundation

/// Consistent, locale-aware formatting for sizes, rates and durations.
enum Format {
  static func bytes(_ value: Int64) -> String {
    value.formatted(.byteCount(style: .file, allowedUnits: .all, spellsOutZero: false))
  }

  static func bytes(_ value: Double) -> String { bytes(Int64(max(value, 0))) }

  /// A transfer rate, or an em dash when idle.
  static func rate(_ bytesPerSecond: Double, idle: String = "—") -> String {
    guard bytesPerSecond >= 1 else { return idle }
    return String(localized: "\(bytes(bytesPerSecond))/s", comment: "A transfer rate, such as 1.2 MB/s")
  }

  /// The rate shown where an idle transfer still needs a number.
  static var zeroRate: String {
    let zero = Int64(0).formatted(.byteCount(style: .file, allowedUnits: .kb, spellsOutZero: false))
    return String(localized: "\(zero)/s", comment: "A transfer rate, such as 1.2 MB/s")
  }

  /// A compact rate for tight spaces such as the menu bar ("1.2 MB/s" → "1.2M").
  static func compactRate(_ bytesPerSecond: Double) -> String {
    let units = ["B", "K", "M", "G"]
    var value = max(bytesPerSecond, 0)
    var unit = 0
    while value >= 1000, unit < units.count - 1 {
      value /= 1000
      unit += 1
    }
    let number = value < 10 && unit > 0 ? value.formatted(.number.precision(.fractionLength(1))) : Int(value).formatted()
    return "\(number)\(units[unit])"
  }

  static func eta(_ seconds: Double?) -> String {
    guard let seconds, seconds.isFinite, seconds > 0 else { return "—" }
    if seconds > 60 * 60 * 24 * 30 { return "∞" }
    let duration = Duration.seconds(Int(seconds))
    if seconds < 60 { return duration.formatted(.units(allowed: [.seconds], width: .narrow)) }
    if seconds < 3600 { return duration.formatted(.units(allowed: [.minutes, .seconds], width: .narrow, maximumUnitCount: 2)) }
    if seconds < 86_400 { return duration.formatted(.units(allowed: [.hours, .minutes], width: .narrow, maximumUnitCount: 2)) }
    return duration.formatted(.units(allowed: [.days, .hours], width: .narrow, maximumUnitCount: 2))
  }

  static func percent(_ fraction: Double, precise: Bool = false) -> String {
    let clamped = min(max(fraction, 0), 1)
    return clamped.formatted(.percent.precision(.fractionLength(precise && clamped < 1 ? 1 : 0)))
  }

  static func ratio(_ value: Double) -> String {
    value.formatted(.number.precision(.fractionLength(2)))
  }
}
