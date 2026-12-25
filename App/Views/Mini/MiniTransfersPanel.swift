import SwiftUI
import TorrentEngine

/// A small floating panel that stays above other windows while transfers run.
struct MiniTransfersPanel: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismissWindow) private var dismissWindow

  private var active: [TorrentSnapshot] {
    store.torrents.filter { $0.activity == .downloading || $0.activity == .fetchingMetadata || $0.activity == .checking }
      .sorted { $0.downloadRate > $1.downloadRate }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        SpeedSummary(download: store.statistics.downloadRate, upload: store.statistics.uploadRate)
        Spacer()
        PanelCloseButton(title: "Close") { dismissWindow(id: "mini") }
      }
      if active.isEmpty {
        Text("No active downloads")
          .font(.callout)
          .foregroundStyle(.secondary)
      } else {
        ForEach(active.prefix(5)) { MiniTransferRow(torrent: $0) }
      }
    }
    .padding(16)
    .frame(width: 300)
    .glassEffect(.regular, in: .rect(cornerRadius: 22))
    .padding(4)
  }
}
