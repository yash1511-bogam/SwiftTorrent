import ActivityKit
import AppIntents
import Foundation

/// The Live Activity shown while transfers download or upload. Native Live Activities need macOS 27.3;
/// macOS 26 only mirrors the ones from an iPhone.
@available(macOS 27.3, *)
struct TransferActivityAttributes: ActivityAttributes {
  struct ContentState: Codable, Hashable, Sendable {
    struct Item: Codable, Hashable, Sendable {
      var name: String
      var isUpload: Bool
      /// Nil while the size is still unknown (magnet links fetching metadata).
      var progress: Double?
      var rate: Double
    }

    /// The transfer's name, or a summary such as "3 downloads".
    var title: String
    var isUploading: Bool
    /// Combined progress, or nil while no size is known.
    var progress: Double?
    /// The first few transfers, and how many there are in all.
    var items: [Item]
    var count: Int
    var downloadRate: Double
    var uploadRate: Double
    var eta: Double?
  }
}

/// Pauses everything from the Live Activity. Unlike widget intents, this runs in the app's own
/// process, so it works even when the build has no App Group.
@available(macOS 27.3, *)
struct PauseAllFromActivityIntent: LiveActivityIntent {
  static let title: LocalizedStringResource = "Pause All Transfers"
  static let isDiscoverable = false

  func perform() async throws -> some IntentResult {
    SharedCommands.send(.pauseAll)
    return .result()
  }
}
