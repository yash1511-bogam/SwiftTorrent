import AppIntents
import Foundation
import WidgetKit

/// Intents that widgets, the Control Center control and Shortcuts all use.
///
/// They run in whichever process the system chooses (often the widget extension), so they
/// never touch the engine directly: they queue a command for the running app, update the
/// shared snapshot optimistically, and ask WidgetKit to refresh.

struct PauseAllTransfersIntent: AppIntent {
  static let title: LocalizedStringResource = "Pause All Transfers"
  static let description = IntentDescription("Pauses every transfer in Swirl.")

  func perform() async throws -> some IntentResult {
    SharedCommands.send(.pauseAll)
    SharedTransferState.modify { state in
      state.downloadRate = 0
      state.uploadRate = 0
      for i in state.transfers.indices where !state.transfers[i].isPaused {
        state.transfers[i].isPaused = true
        state.transfers[i].downloadRate = 0
        state.transfers[i].uploadRate = 0
      }
    }
    WidgetCenter.shared.reloadAllTimelines()
    return .result()
  }
}

struct ResumeAllTransfersIntent: AppIntent {
  static let title: LocalizedStringResource = "Resume All Transfers"
  static let description = IntentDescription("Resumes every paused transfer in Swirl.")

  func perform() async throws -> some IntentResult {
    SharedCommands.send(.resumeAll)
    SharedTransferState.modify { state in
      for i in state.transfers.indices { state.transfers[i].isPaused = false }
    }
    WidgetCenter.shared.reloadAllTimelines()
    return .result()
  }
}

struct SetAlternativeSpeedsIntent: SetValueIntent {
  static let title: LocalizedStringResource = "Set Alternative Speed Limits"
  static let description = IntentDescription("Turns Swirl’s alternative speed limits on or off.")

  @Parameter(title: "Alternative Speed Limits")
  var value: Bool

  init() {}
  init(value: Bool) { self.value = value }

  func perform() async throws -> some IntentResult {
    SharedCommands.send(.setAlternativeSpeeds(value))
    SharedTransferState.modify { $0.alternativeSpeeds = value }
    WidgetCenter.shared.reloadAllTimelines()
    ControlCenter.shared.reloadAllControls()
    return .result()
  }
}

struct PauseTransferIntent: AppIntent {
  static let title: LocalizedStringResource = "Pause Transfer"
  static let isDiscoverable = false

  @Parameter(title: "Transfer Identifier")
  var transferID: String

  init() {}
  init(transferID: String) { self.transferID = transferID }

  func perform() async throws -> some IntentResult {
    SharedCommands.send(.pause(transferID))
    SharedTransferState.modify { state in
      if let i = state.transfers.firstIndex(where: { $0.id == transferID }) {
        state.transfers[i].isPaused = true
        state.transfers[i].downloadRate = 0
        state.transfers[i].uploadRate = 0
      }
    }
    WidgetCenter.shared.reloadAllTimelines()
    return .result()
  }
}

struct ResumeTransferIntent: AppIntent {
  static let title: LocalizedStringResource = "Resume Transfer"
  static let isDiscoverable = false

  @Parameter(title: "Transfer Identifier")
  var transferID: String

  init() {}
  init(transferID: String) { self.transferID = transferID }

  func perform() async throws -> some IntentResult {
    SharedCommands.send(.resume(transferID))
    SharedTransferState.modify { state in
      if let i = state.transfers.firstIndex(where: { $0.id == transferID }) { state.transfers[i].isPaused = false }
    }
    WidgetCenter.shared.reloadAllTimelines()
    return .result()
  }
}

struct OpenSwirlIntent: AppIntent {
  /// Shortcuts and controls people already set up know it by this name.
  static let persistentIdentifier = "OpenSwiftTorrentIntent"
  static let title: LocalizedStringResource = "Open Swirl"
  static let description = IntentDescription("Opens the Swirl window.")
  static let supportedModes: IntentModes = .foreground

  func perform() async throws -> some IntentResult {
    SharedCommands.send(.open(nil))
    return .result()
  }
}

struct OpenTransferIntent: AppIntent {
  static let title: LocalizedStringResource = "Open Transfer"
  static let isDiscoverable = false
  static let supportedModes: IntentModes = .foreground

  @Parameter(title: "Transfer Identifier")
  var transferID: String

  init() {}
  init(transferID: String) { self.transferID = transferID }

  func perform() async throws -> some IntentResult {
    SharedCommands.send(.open(transferID))
    return .result()
  }
}
