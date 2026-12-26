@_exported import TorrentCore

import Foundation

/// Opt-in protocol tracing for debugging (set the `SWIRL_TRACE` environment variable).
enum Trace {
  static let enabled = ProcessInfo.processInfo.environment["SWIRL_TRACE"] != nil
  static func log(_ message: @autoclosure () -> String) {
    if enabled { print("[trace] \(message())") }
  }
}
