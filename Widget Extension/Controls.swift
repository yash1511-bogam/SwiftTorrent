import AppIntents
import SwiftUI
import WidgetKit

/// A Control Center and menu bar control for alternative speed limits (macOS 26+).
struct AlternativeSpeedsControl: ControlWidget {
  static let kind = "app.bitrig.new.4a9493cd-a8ca-4a1b-bc9c-1b0f0facd177.control.alternative-speeds"

  var body: some ControlWidgetConfiguration {
    StaticControlConfiguration(kind: Self.kind, provider: Provider()) { isOn in
      ControlWidgetToggle("Alternative Speeds", isOn: isOn, action: SetAlternativeSpeedsIntent()) { isOn in
        Label(isOn ? "Limited" : "Full Speed", systemImage: "tortoise")
      }
      .tint(.accentColor)
    }
    .displayName("Alternative Speeds")
    .description("Switch SwiftTorrent to its alternative speed limits.")
  }

  struct Provider: ControlValueProvider {
    var previewValue: Bool { false }
    func currentValue() async throws -> Bool { SharedTransferState.read()?.alternativeSpeeds ?? false }
  }
}

/// A Control Center button that pauses every transfer.
struct PauseAllControl: ControlWidget {
  static let kind = "app.bitrig.new.4a9493cd-a8ca-4a1b-bc9c-1b0f0facd177.control.pause-all"

  var body: some ControlWidgetConfiguration {
    StaticControlConfiguration(kind: Self.kind) {
      ControlWidgetButton(action: PauseAllTransfersIntent()) {
        Label("Pause All Transfers", systemImage: "pause.fill")
      }
    }
    .displayName("Pause All Transfers")
    .description("Pause everything SwiftTorrent is transferring.")
  }
}
