import AVKit
import CloudStorage
import MediaKit
import SwiftUI
import TorrentEngine

/// Identifies something to play in a player window while it downloads.
struct StreamRequest: Codable, Hashable {
  var torrentID: String
  var fileIndex: Int
  var name: String
  /// Set for a download from the web instead of a torrent.
  var mediaID: String?

  init(torrentID: String, fileIndex: Int, name: String) {
    self.torrentID = torrentID
    self.fileIndex = fileIndex
    self.name = name
  }

  init(media item: MediaItem) {
    self.init(torrentID: "", fileIndex: 0, name: item.title)
    mediaID = item.id
    if item.state == .finished, let location = item.cloud {
      cloud = location
      size = item.totalBytes
    }
  }

  /// A file in cloud storage.
  var cloud: CloudLocation?
  var size: Int64?

  init(cloud item: CloudItem, account: UUID) {
    self.init(torrentID: "", fileIndex: 0, name: item.name)
    cloud = CloudLocation(account: account, path: item.path)
    size = item.size
  }
}

/// macOS's own player view, with its floating controls, full screen and picture in picture. SwiftUI's
/// `VideoPlayer` can crash while loading unless something else has loaded AVKit first.
private struct PlayerSurface: NSViewRepresentable {
  let player: AVPlayer

  func makeNSView(context: Context) -> AVPlayerView {
    let view = AVPlayerView()
    view.controlsStyle = .floating
    view.showsFullScreenToggleButton = true
    view.allowsPictureInPicturePlayback = true
    view.player = player
    return view
  }

  func updateNSView(_ view: AVPlayerView, context: Context) {
    if view.player !== player { view.player = player }
  }

  static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) { view.player = nil }
}

struct PlayerView: View {
  let request: StreamRequest

  var body: some View {
    if let location = request.cloud {
      CloudPlayerView(location: location, size: request.size, name: request.name)
    } else if let id = request.mediaID { MediaPlayerView(id: id, name: request.name) } else { StreamPlayerView(request: request) }
  }
}

/// Plays a web download straight from the site while the file arrives separately, so playback starts
/// right away and skipping ahead only has to buffer from there.
struct MediaPlayerView: View {
  @Environment(MediaStore.self) private var media
  let id: String
  let name: String
  @State private var player: AVPlayer?
  @State private var problem: String?
  @State private var isBuffering = true

  private var item: MediaItem? { media.items.first { $0.id == id } }

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      if let player {
        PlayerSurface(player: player)
          .ignoresSafeArea()
        if item?.options.kind == .audio {
          Image(systemName: "music.note")
            .font(.system(size: 64))
            .foregroundStyle(.white.opacity(0.5))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
      }
      if let problem {
        ContentUnavailableView("Can’t Play Yet", systemImage: "play.rectangle", description: Text(problem))
          .foregroundStyle(.white)
      } else if isBuffering {
        ProgressView()
          .controlSize(.large)
          .padding(20)
          .glassEffect(.regular, in: .rect(cornerRadius: 18))
          .accessibilityLabel("Buffering…")
      }
    }
    .navigationTitle(name)
    .navigationSubtitle(item.map { $0.state == .finished ? "" : MediaStatus.describe($0) } ?? "")
    .task { await play() }
    .task {
      while !Task.isCancelled {
        isBuffering = player?.timeControlStatus != .playing && player?.timeControlStatus != .paused
        try? await Task.sleep(for: .milliseconds(300))
      }
    }
    .onDisappear {
      player?.pause()
      player = nil
    }
  }

  private func play() async {
    // An address from an earlier lookup may have expired, so the second try asks for a new one.
    for isRetry in [false, true] {
      do {
        let asset = AVURLAsset(url: try await media.stream(for: id))
        guard try await asset.load(.isPlayable) else { throw MediaError.notStreamable }
        let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        self.player = player
        player.play()
        return
      } catch let error as MediaError {
        problem = error.message
        return
      } catch {
        media.forgetStream(for: id)
        if isRetry { problem = error.localizedDescription }
      }
    }
  }
}

/// Plays a file from cloud storage, fetching only the part that's being played and a little ahead.
struct CloudPlayerView: View {
  @Environment(CloudStore.self) private var cloud
  let location: CloudLocation
  let size: Int64?
  let name: String
  @State private var player: AVPlayer?
  @State private var address: URL?
  @State private var problem: String?
  /// It arrives fine, but macOS doesn't know the format.
  @State private var needsOtherApp = false
  @State private var isBuffering = true
  @State private var attempt = 0

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      if let player { PlayerSurface(player: player).ignoresSafeArea() }
      if needsOtherApp {
        ContentUnavailableView {
          Label("Can’t Play This Format", systemImage: "play.rectangle")
        } description: {
          Text("macOS can’t play this kind of file, but apps such as IINA and VLC can. They also only fetch what they play. Keep this window open meanwhile.")
        } actions: {
          Button("Play in Another App…", action: openInOtherApp)
        }
        .foregroundStyle(.white)
      } else if let problem {
        ContentUnavailableView {
          Label("Playback Stopped", systemImage: "exclamationmark.icloud")
        } description: {
          Text(problem)
        } actions: {
          Button("Try Again") { attempt += 1 }
        }
        .foregroundStyle(.white)
      } else if isBuffering {
        ProgressView()
          .controlSize(.large)
          .padding(20)
          .glassEffect(.regular, in: .rect(cornerRadius: 18))
          .accessibilityLabel("Buffering…")
      }
    }
    .navigationTitle(name)
    .navigationSubtitle(cloud.account(location.account)?.name ?? "")
    .task(id: attempt) { await play() }
    .task {
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(300))
        guard let player else { continue }
        isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        if problem == nil, let address, let reason = await cloud.playback.problem(at: address), isBuffering || player.currentItem?.status == .failed {
          problem = reason.localizedDescription
          player.pause()
        }
      }
    }
    .onDisappear {
      player?.pause()
      player = nil
      if let address { Task { await cloud.playback.stop(address) } }
    }
  }

  private func play() async {
    let position = player?.currentTime()
    problem = nil
    isBuffering = true
    do {
      await cloud.load()
      guard let drive = cloud.drive(location.account) else { throw CloudError.connectionRemoved }
      var size = size
      if size == nil { size = try await drive.list(CloudPath.parent(location.path)).first { $0.path == location.path }?.size }
      if let address { await cloud.playback.stop(address) }
      let address = try await cloud.playback.address(for: CloudItem(path: location.path, isFolder: false, size: size), on: drive)
      self.address = address
      let asset = AVURLAsset(url: address)
      guard (try? await asset.load(.isPlayable)) == true else {
        if let reason = await cloud.playback.problem(at: address) { throw reason }
        needsOtherApp = true
        return
      }
      let item = AVPlayerItem(asset: asset)
      item.preferredForwardBufferDuration = 30
      let player = AVPlayer(playerItem: item)
      if let position, position.isNumeric { await player.seek(to: position) }
      self.player = player
      player.play()
    } catch is CancellationError {
    } catch {
      problem = error.localizedDescription
    }
  }

  private func openInOtherApp() {
    guard let address else { return }
    let panel = NSOpenPanel()
    panel.directoryURL = URL(filePath: "/Applications")
    panel.allowedContentTypes = [.application]
    panel.prompt = String(localized: "Open")
    guard panel.runModal() == .OK, let app = panel.url else { return }
    NSWorkspace.shared.open([address], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
  }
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
        PlayerSurface(player: player)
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
