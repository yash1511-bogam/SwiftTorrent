import MediaKit
import SwiftUI
import UniformTypeIdentifiers

/// Downloads from the web: a place to paste a link, with everything downloaded so far below it.
struct MediaView: View {
  @Environment(TorrentStore.self) private var store
  @Environment(MediaStore.self) private var media

  var body: some View {
    let items = media.items.filter {
      store.searchText.isEmpty || $0.title.localizedStandardContains(store.searchText)
        || $0.author?.localizedStandardContains(store.searchText) == true
    }
    GeometryReader { proxy in
      ScrollView {
        VStack(spacing: 28) {
          MediaComposer(isWelcoming: media.items.isEmpty)
          if !media.items.isEmpty { downloads(items) }
        }
        .frame(maxWidth: 760)
        .padding(.horizontal, 24)
        .padding(.top, 14)
        .padding(.bottom, media.items.isEmpty ? 60 : 24)
        // With nothing downloaded yet, the link bar sits in the middle of the page.
        .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: media.items.isEmpty ? .center : .top)
      }
      .scrollBounceBehavior(.basedOnSize)
    }
  }

  private func downloads(_ items: [MediaItem]) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("Downloads")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        Spacer()
        if media.items.contains(where: { $0.state == .finished }) {
          Button("Clear Finished") { media.removeFinished() }
            .buttonStyle(.borderless)
            .help("Files stay in their folder")
        }
      }
      .padding(.horizontal, 10)
      if items.isEmpty {
        ContentUnavailableView.search(text: store.searchText)
          .padding(.vertical, 30)
      } else {
        LazyVStack(spacing: 2) {
          ForEach(items) { MediaRow(item: $0) }
        }
        .card(cornerRadius: 18, darkOpacity: 0)
      }
    }
  }
}

private struct MediaRow: View {
  @Environment(MediaStore.self) private var media
  @Environment(\.openWindow) private var openWindow
  @State private var isHovered = false
  let item: MediaItem

  var body: some View {
    HStack(spacing: 14) {
      MediaThumbnail(address: item.thumbnail, file: item.fileURL, isAudio: item.options.kind == .audio, width: 88)
      VStack(alignment: .leading, spacing: 5) {
        Text(item.title)
          .fontWeight(.medium)
          .lineLimit(1)
          .truncationMode(.middle)
        if item.isActive || item.state == .paused {
          ProgressBar(value: item.fraction ?? 0, tint: item.state == .paused ? .secondary : .download, height: 4)
        }
        Text(MediaStatus.describe(item))
          .font(.callout)
          .foregroundStyle(item.state == .failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
          .monospacedDigit()
          .lineLimit(item.state == .failed ? 2 : 1)
      }
      .accessibilityElement(children: .combine)
      Spacer(minLength: 0)
      HStack(spacing: 4) { buttons }
        .buttonStyle(.borderless)
        .buttonBorderShape(.circle)
        .labelStyle(.iconOnly)
        .imageScale(.large)
    }
    .padding(10)
    .background(.quaternary.opacity(isHovered ? 0.5 : 0), in: .rect(cornerRadius: 14))
    .contentShape(.rect)
    .onHover { isHovered = $0 }
    .onTapGesture(count: 2, perform: play)
    .contextMenu { menu }
  }

  @ViewBuilder private var buttons: some View {
    switch item.state {
    case .finished:
      playButton
      revealButton.help(item.cloud == nil ? "Show in Finder" : "Show in Cloud Storage")
    case .paused, .failed:
      resumeButton.help(item.state == .failed ? "Try Again" : "Resume")
    default:
      if canStream { playButton }
      Button("Pause", systemImage: "pause.circle") { media.pause(item.id) }.help("Pause")
    }
    Button("Remove from List", systemImage: "xmark.circle") { media.remove(item.id) }.help("Remove from List")
  }

  @ViewBuilder private var menu: some View {
    if item.state == .finished {
      if item.cloud == nil {
        Button("Open", systemImage: "play") { media.open(item) }
        OpenWithMenu(item: item)
      } else {
        Button("Play", systemImage: "play", action: play)
      }
      revealButton
    } else if canStream {
      Button("Play Now", systemImage: "play", action: play)
    }
    if item.isActive { Button("Pause", systemImage: "pause") { media.pause(item.id) } }
    if item.state == .paused || item.state == .failed { resumeButton }
    Divider()
    Button("Copy Link", systemImage: "link") {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(item.url, forType: .string)
    }
    if let url = URL(string: item.url) {
      Button("Open in Browser", systemImage: "safari") { NSWorkspace.shared.open(url) }
    }
    Divider()
    Button("Remove from List", systemImage: "xmark", role: .destructive) { media.remove(item.id) }
  }

  /// Whether it can probably be played already. Whether the site really allows it shows when it's tried.
  private var canStream: Bool { item.state != .failed && (item.stream != nil || item.lookup == nil) }

  private var playButton: some View {
    Button("Play", systemImage: "play.circle.fill", action: play)
      .foregroundStyle(.tint)
      .help(item.state == .finished ? "Play" : "Play while it downloads")
  }

  /// A finished file opens in the person's own player. Before that, SwiftTorrent plays it from the site.
  private func play() {
    if item.state == .finished, item.cloud == nil { media.open(item) } else if canStream || item.state == .finished { openWindow(id: "player", value: StreamRequest(media: item)) }
  }

  private var revealButton: some View {
    Button(
      item.cloud == nil ? "Show in Finder" : "Show in Cloud Storage", systemImage: item.cloud == nil ? "folder" : "externaldrive.badge.icloud"
    ) {
      media.reveal(item)
    }
  }

  private var resumeButton: some View {
    Button(item.state == .failed ? "Try Again" : "Resume", systemImage: item.state == .failed ? "arrow.clockwise.circle" : "play.circle") {
      media.resume(item.id)
    }
  }
}

/// The apps that can open a file, like Finder's Open With menu: the default first, then the others.
private struct OpenWithMenu: View {
  @Environment(MediaStore.self) private var media
  let item: MediaItem

  private struct App: Identifiable {
    var url: URL
    var name: String
    var id: URL { url }
  }

  var body: some View {
    Menu("Open With", systemImage: "arrow.up.forward.app") {
      if let file = item.fileURL {
        let main = NSWorkspace.shared.urlForApplication(toOpen: file)
        let others = NSWorkspace.shared.urlsForApplications(toOpen: file).filter { $0 != main }.map(app)
          .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if let main {
          button(app(main), title: String(localized: "\(app(main).name) (default)"))
          Divider()
        }
        ForEach(others) { button($0, title: $0.name) }
        if !others.isEmpty { Divider() }
        Button("Other…", action: chooseApp)
      }
    }
  }

  private func app(_ url: URL) -> App {
    let name = FileManager.default.displayName(atPath: url.path)
    return App(url: url, name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name)
  }

  private func button(_ app: App, title: String) -> some View {
    Button { media.open(item, with: app.url) } label: {
      Label { Text(title) } icon: { Image(nsImage: icon(of: app.url)) }
    }
  }

  private func icon(of app: URL) -> NSImage {
    let icon = NSWorkspace.shared.icon(forFile: app.path)
    icon.size = NSSize(width: 16, height: 16)
    return icon
  }

  private func chooseApp() {
    let panel = NSOpenPanel()
    panel.directoryURL = URL(filePath: "/Applications")
    panel.allowedContentTypes = [.application]
    panel.prompt = String(localized: "Open")
    if panel.runModal() == .OK, let app = panel.url { media.open(item, with: app) }
  }
}

enum MediaStatus {
  static func describe(_ item: MediaItem) -> String {
    var parts: [String] = []
    switch item.state {
    case .waiting: parts.append(String(localized: "Waiting"))
    case .downloading:
      guard item.receivedBytes > 0 else { return String(localized: "Preparing…") }
      if let fraction = item.fraction { parts.append(Format.percent(fraction)) }
      parts.append(item.totalBytes.map { String(localized: "\(Format.bytes(item.receivedBytes)) of \(Format.bytes($0))") } ?? Format.bytes(item.receivedBytes))
      if item.bytesPerSecond >= 1 { parts.append(Format.rate(item.bytesPerSecond)) }
      if let eta = item.eta, eta >= 1 { parts.append(String(localized: "\(Format.eta(eta)) remaining")) }
      return parts.joined(separator: " · ")
    case .converting: parts.append(String(localized: "Converting…"))
    case .paused:
      parts.append(String(localized: "Paused"))
      if let fraction = item.fraction { parts.append(Format.percent(fraction)) }
    case .failed: return item.error?.message ?? String(localized: "Error")
    case .finished:
      if let author = item.author { parts.append(author) }
      if let duration = item.duration { parts.append(MediaFormat.duration(duration)) }
    }
    parts.append(MediaFormat.summary(item.options))
    if item.state == .finished, let bytes = item.totalBytes { parts.append(Format.bytes(bytes)) }
    return parts.joined(separator: " · ")
  }
}

/// A web download in the menu bar popover and the Mini Transfers panel.
struct MiniMediaRow: View {
  let item: MediaItem

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(alignment: .firstTextBaseline) {
        Text(item.title)
          .lineLimit(1)
          .truncationMode(.middle)
        Spacer(minLength: 8)
        Text(item.state == .converting ? String(localized: "Converting…") : Format.rate(item.bytesPerSecond))
          .font(.caption)
          .monospacedDigit()
          .foregroundStyle(.secondary)
      }
      .font(.callout)
      ProgressBar(value: item.fraction ?? 0, tint: .download, height: 4)
    }
    .accessibilityElement(children: .combine)
    .accessibilityValue(MediaStatus.describe(item))
  }
}
