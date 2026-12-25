import AVKit
import SwiftUI
import TorrentEngine

/// Identifies a file to stream in a player window.
struct StreamRequest: Codable, Hashable {
  var torrentID: String
  var fileIndex: Int
  var name: String
}

/// Plays a file while it downloads. The engine's local stream server prioritizes the pieces
/// under the playhead; seeking moves that window.
struct StreamPlayerView: View {
  @Environment(TorrentStore.self) private var store
  let request: StreamRequest

  @State private var player: AVPlayer?
  @State private var buffered: Int64 = 0
  @State private var isPlayable = true
  @State private var isBuffering = true
  @State private var streamURL: URL?

  private var id: TorrentID { TorrentID(rawValue: request.torrentID) }

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      if let player, isPlayable {
        VideoPlayer(player: player)
          .ignoresSafeArea()
      } else if !isPlayable {
        ContentUnavailableView {
          Label("Can’t Play This Format", systemImage: "play.rectangle")
        } description: {
          Text("“\(request.name)” uses a format macOS can’t stream. You can open it in another app once it finishes downloading.")
        } actions: {
          if let streamURL {
            Button("Copy Stream Address") {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(streamURL.absoluteString, forType: .string)
            }
          }
        }
        .foregroundStyle(.white)
      }
      if isBuffering, isPlayable {
        VStack(spacing: 10) {
          ProgressView()
          Text("Buffering… \(Format.bytes(buffered)) ready")
            .font(.callout)
            .monospacedDigit()
        }
        .padding(20)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .accessibilityElement(children: .combine)
      }
    }
    .navigationTitle(request.name)
    .task { await prepare() }
    .task {
      // Buffering feedback, sampled while the window is open.
      while !Task.isCancelled {
        buffered = await store.session.bufferedBytes(for: id, file: request.fileIndex, from: 0)
        isBuffering = (player?.timeControlStatus ?? .waitingToPlayAtSpecifiedRate) == .waitingToPlayAtSpecifiedRate
        try? await Task.sleep(for: .milliseconds(500))
      }
    }
    .onDisappear { player?.pause() }
  }

  private func prepare() async {
    await store.session.prioritizeForPlayback(id, file: request.fileIndex, offset: 0)
    guard let url = await store.session.streamURL(for: id, file: request.fileIndex) else { return }
    streamURL = url
    let asset = AVURLAsset(url: url)
    let playable = (try? await asset.load(.isPlayable)) ?? false
    isPlayable = playable
    guard playable else { return }
    let item = AVPlayerItem(asset: asset)
    item.preferredForwardBufferDuration = 20
    let player = AVPlayer(playerItem: item)
    player.automaticallyWaitsToMinimizeStalling = true
    self.player = player
    player.play()
  }
}
