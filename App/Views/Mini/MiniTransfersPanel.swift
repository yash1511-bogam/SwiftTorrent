import SwiftUI
import TorrentEngine

/// A small floating panel that stays above other windows while transfers run.
struct MiniTransfersPanel: View {
  @Environment(TorrentStore.self) private var store
  @Environment(MediaStore.self) private var media
  @Environment(\.dismissWindow) private var dismissWindow

  private var active: [TorrentSnapshot] {
    store.torrents.filter { $0.activity == .downloading || $0.activity == .fetchingMetadata || $0.activity == .checking }
      .sorted { $0.downloadRate > $1.downloadRate }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        SpeedSummary(download: store.downloadRate, upload: store.statistics.uploadRate)
        Spacer()
        PanelCloseButton(title: "Close") { dismissWindow(id: "mini") }
      }
      let videos = media.items.filter(\.isRunning).prefix(3)
      ForEach(videos) { MiniMediaRow(item: $0) }
      if active.isEmpty, videos.isEmpty {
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
