#if DEBUG
import SwiftUI

/// Debug-only tools for exercising system integrations without a live transfer.
/// Compiled out of Release builds.
struct DeveloperCommands: Commands {
  let dockProgress: DockProgressController

  var body: some Commands {
    CommandMenu("Developer") {
      Button("Preview Dock Progress") {
        Task { @MainActor in
          dockProgress.update(.transferring(fraction: nil))
          try? await Task.sleep(for: .seconds(1.2))
          for step in 0...100 {
            dockProgress.update(.transferring(fraction: Double(step) / 100))
            try? await Task.sleep(for: .milliseconds(50))
          }
          try? await Task.sleep(for: .seconds(1))
          dockProgress.update(.idle)
        }
      }
    }
  }
}
#endif
