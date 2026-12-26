import SwiftUI
import WidgetKit

@main
struct SwirlWidgets: WidgetBundle {
  init() { WidgetProcess.watchForUpdates() }

  var body: some Widget {
    TransfersWidget()
    AlternativeSpeedsControl()
    PauseAllControl()
    if #available(macOS 27.3, *) {
      TransferActivityWidget()
    }
  }
}
