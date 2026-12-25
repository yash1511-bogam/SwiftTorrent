@_exported import TorrentCore

import Foundation

/// Opt-in protocol tracing for debugging (set the `SWIFTTORRENT_TRACE` environment variable).
enum Trace {
  static let enabled = ProcessInfo.processInfo.environment["SWIFTTORRENT_TRACE"] != nil
  static func log(_ message: @autoclosure () -> String) {
    if enabled { print("[trace] \(message())") }
  }
}
