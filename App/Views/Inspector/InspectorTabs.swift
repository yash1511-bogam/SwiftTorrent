import Charts
import SwiftUI
import TorrentEngine
import UniformTypeIdentifiers

// MARK: - Files

/// A node in a torrent's folder hierarchy.
struct FileNode: Identifiable, Hashable {
  var id: String
  var name: String
  var children: [FileNode]?
  var indices: [Int]
  var length: Int64
  var completed: Int64
  var file: FileSnapshot?

  var progress: Double { length == 0 ? 1 : Double(completed) / Double(length) }

  static func tree(from files: [FileSnapshot]) -> [FileNode] {
    final class Builder {
      var name: String
      var path: String
      var folders: [String: Builder] = [:]
      var order: [String] = []
      var files: [FileSnapshot] = []
      init(name: String, path: String) {
        self.name = name
        self.path = path
      }
    }
    let root = Builder(name: "", path: "")
    for file in files {
      var node = root
      for component in file.path.dropLast() {
        if node.folders[component] == nil {
          node.folders[component] = Builder(name: component, path: node.path + "/" + component)
          node.order.append(component)
        }
        node = node.folders[component]!
      }
      node.files.append(file)
    }
    func build(_ builder: Builder) -> [FileNode] {
      var nodes: [FileNode] = builder.order.map { key in
        let folder = builder.folders[key]!
        let children = build(folder)
        return FileNode(
          id: folder.path, name: folder.name, children: children, indices: children.flatMap(\.indices),
          length: children.reduce(0) { $0 + $1.length }, completed: children.reduce(0) { $0 + $1.completed }, file: nil)
      }
      nodes += builder.files.map { file in
        FileNode(
          id: "#\(file.index)", name: file.name, children: nil, indices: [file.index], length: file.length,
          completed: Int64(Double(file.length) * file.progress), file: file)
      }
      return nodes.sorted { a, b in
        if (a.children == nil) != (b.children == nil) { return a.children != nil }
        return a.name.localizedStandardCompare(b.name) == .orderedAscending
      }
    }
    return build(root)
  }
}

struct FilesTab: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.openWindow) private var openWindow
  let torrent: TorrentSnapshot
  let files: [FileSnapshot]
  @State private var renaming: FileSnapshot?
  @State private var newName = ""

  var body: some View {
    let nodes = FileNode.tree(from: files)
    let priorities = Dictionary(uniqueKeysWithValues: files.map { ($0.index, $0.priority) })
    Group {
      if files.isEmpty {
        ContentUnavailableView(
          torrent.hasMetadata ? "No Files" : "Waiting for Metadata", systemImage: "folder",
          description: Text(torrent.hasMetadata ? "" : "Files appear once peers share the torrent’s details."))
      } else {
        List {
          OutlineGroup(nodes, children: \.children) { node in
            FileRow(node: node, priorities: priorities, setPriority: { set(node.indices, $0) })
              .contextMenu { menu(for: node) }
          }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
      }
    }
    .safeAreaInset(edge: .bottom) {
      if !files.isEmpty {
        HStack {
          Button("Download All") { set(files.map(\.index), .normal) }
          Button("Skip All") { set(files.map(\.index), .skip) }
          Spacer()
          Text("\(files.filter { $0.priority != .skip }.count) of \(files.count) files")
            .foregroundStyle(.secondary)
        }
        .font(.caption)
        .buttonStyle(.borderless)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
      }
    }
    .alert("Rename File", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
      TextField("Name", text: $newName)
      Button("Rename") { rename() }
      Button("Cancel", role: .cancel) { renaming = nil }
    }
  }

  @ViewBuilder
  private func menu(for node: FileNode) -> some View {
    Menu("Priority") {
      ForEach(FilePriority.downloadable, id: \.self) { priority in
        Button(priority.title) { set(node.indices, priority) }
      }
      Divider()
      Button("Don’t Download") { set(node.indices, .skip) }
    }
    if let file = node.file {
      if file.isPlayable, torrent.destination == nil {
        Button("Play", systemImage: "play.rectangle") {
          openWindow(value: StreamRequest(torrentID: torrent.id.rawValue, fileIndex: file.index, name: file.name))
        }
      }
      Button("Rename…") {
        newName = file.name
        renaming = file
      }
      Button(torrent.destination == nil ? "Show in Finder" : "Show in Cloud Storage") {
        if torrent.destination != nil { return store.revealInFinder([torrent.id]) }
        Task {
          if let url = await store.session.fileURL(for: torrent.id, file: file.index) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
          }
        }
      }
    }
  }

  private func set(_ indices: [Int], _ priority: FilePriority) {
    let session = store.session
    let id = torrent.id
    let changes = Dictionary(uniqueKeysWithValues: indices.map { ($0, priority) })
    Task { await session.setFilePriorities(id, changes) }
  }

  private func rename() {
    guard let file = renaming else { return }
    let name = newName
    let session = store.session
    let id = torrent.id
    renaming = nil
    Task {
      do {
        try await session.renameFile(id, index: file.index, to: name)
      } catch {
        store.presentedError = PresentedError(title: String(localized: "Couldn’t Rename the File"), message: error.localizedDescription)
      }
    }
  }
}

private struct FileRow: View {
  let node: FileNode
  let priorities: [Int: FilePriority]
  let setPriority: (FilePriority) -> Void

  var body: some View {
    let states = Set(node.indices.compactMap { priorities[$0] })
    let wanted = states.contains { $0 != .skip }
    let mixed = states.count > 1 && states.contains(.skip)
    HStack(spacing: 8) {
      Toggle(isOn: Binding(get: { wanted }, set: { setPriority($0 ? .normal : .skip) })) { EmptyView() }
        .toggleStyle(.checkbox)
        .labelsHidden()
        .accessibilityLabel(wanted ? "Download \(node.name)" : "Skip \(node.name)")
        .opacity(mixed ? 0.6 : 1)
      Image(systemName: node.children != nil ? "folder.fill" : node.file?.symbol ?? "document")
        .foregroundStyle(node.children != nil ? Color.accentColor : .secondary)
        .frame(width: 16)
      VStack(alignment: .leading, spacing: 2) {
        Text(node.name)
          .lineLimit(1)
          .truncationMode(.middle)
          .foregroundStyle(wanted ? .primary : .secondary)
        HStack(spacing: 6) {
          Text(Format.bytes(node.length))
          if wanted {
            Text("·")
            Text(Format.percent(node.progress))
          }
          if let priority = states.count == 1 ? states.first : nil, priority != .normal, priority != .skip {
            Text("·")
            Text(priority.title)
          }
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
      }
      Spacer(minLength: 0)
      if wanted, node.progress < 1 {
        ProgressView(value: node.progress)
          .progressViewStyle(.circular)
          .controlSize(.mini)
          .accessibilityLabel("Progress")
      } else if wanted {
        Image(systemName: "checkmark.circle.fill")
          .foregroundStyle(.green)
          .accessibilityLabel("Complete")
      }
    }
  }
}

extension FileSnapshot {
  var type: UTType? { UTType(filenameExtension: (name as NSString).pathExtension) }
  var isPlayable: Bool { type?.conforms(to: .audiovisualContent) ?? false }
  var symbol: String {
    guard let type else { return "document" }
    if type.conforms(to: .movie) { return "film" }
    if type.conforms(to: .audio) { return "music.note" }
    if type.conforms(to: .image) { return "photo" }
    if type.conforms(to: .archive) || type.conforms(to: .diskImage) { return "shippingbox" }
    if type.conforms(to: .text) { return "text.document" }
    return "document"
  }
}

// MARK: - Peers

struct PeersTab: View {
  @Environment(TorrentStore.self) private var store
  let torrent: TorrentSnapshot
  let peers: [PeerSnapshot]
  @State private var isAddingPeer = false
  @State private var peerAddress = ""

  var body: some View {
    Group {
      if peers.isEmpty {
        ContentUnavailableView(
          "No Peers", systemImage: "person.2",
          description: Text(torrent.activity.isActive ? "Looking for peers…" : "Peers appear while the transfer is active."))
      } else {
        List(peers) { peer in
          VStack(alignment: .leading, spacing: 4) {
            HStack {
              if peer.isEncrypted {
                Image(systemName: "lock.fill")
                  .font(.caption2)
                  .foregroundStyle(.secondary)
                  .accessibilityLabel("Encrypted")
              }
              Text(peer.client)
                .lineLimit(1)
              Spacer()
              Label(Format.rate(peer.downloadRate), systemImage: "arrow.down")
                .labelStyle(.titleAndIcon)
            }
            HStack {
              Text(peer.address.description)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
              Text(peer.flags)
                .font(.caption.monospaced())
                .foregroundStyle(.tertiary)
                .help("D/d downloading · U/u uploading · E encrypted · I incoming · H DHT · X PEX · L local")
              Spacer()
              Label(Format.rate(peer.uploadRate), systemImage: "arrow.up")
                .labelStyle(.titleAndIcon)
            }
            ProgressBar(value: peer.progress, tint: peer.isSeed ? .upload : .download, height: 4)
          }
          .font(.callout)
          .monospacedDigit()
          .accessibilityElement(children: .combine)
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
      }
    }
    .safeAreaInset(edge: .bottom) {
      HStack {
        Text("\(peers.count) connected · \(peers.filter(\.isSeed).count) seeds")
          .foregroundStyle(.secondary)
        Spacer()
        Button("Add Peer…") { isAddingPeer = true }
          .disabled(!torrent.activity.isActive)
      }
      .font(.caption)
      .buttonStyle(.borderless)
      .padding(.horizontal, 16)
      .padding(.vertical, 8)
    }
    .alert("Add Peer", isPresented: $isAddingPeer) {
      TextField("Address", text: $peerAddress, prompt: Text("192.168.1.20:51413"))
      Button("Add") { addPeer() }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Enter the IP address and port of a peer to connect to.")
    }
  }

  private func addPeer() {
    let parts = peerAddress.trimmingCharacters(in: .whitespaces).split(separator: ":")
    guard parts.count >= 2, let port = UInt16(parts.last!) else { return }
    let host = parts.dropLast().joined(separator: ":").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    let session = store.session
    let id = torrent.id
    Task { await session.addPeer(id, address: PeerAddress(host: host, port: port)) }
    peerAddress = ""
  }
}

// MARK: - Trackers

struct TrackersTab: View {
  @Environment(TorrentStore.self) private var store
  let torrent: TorrentSnapshot
  let trackers: [TrackerStatus]
  @State private var newTracker = ""

  var body: some View {
    VStack(spacing: 0) {
      if trackers.isEmpty {
        ContentUnavailableView(
          "No Trackers", systemImage: "antenna.radiowaves.left.and.right",
          description: Text(torrent.isPrivate ? "" : "Peers are found through DHT, peer exchange and the local network."))
      } else {
        List(trackers) { tracker in
          VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
              Circle()
                .fill(color(tracker.state))
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
              Text(URL(string: tracker.url)?.host ?? tracker.url)
                .lineLimit(1)
              Spacer()
              Text("Tier \(tracker.tier + 1)")
                .font(.caption)
                .foregroundStyle(.tertiary)
            }
            Text(summary(tracker))
              .font(.caption)
              .foregroundStyle(tracker.state == .failed ? .red : .secondary)
              .lineLimit(2)
          }
          .help(tracker.url)
          .accessibilityElement(children: .combine)
          .contextMenu {
            Button("Copy URL") {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(tracker.url, forType: .string)
            }
            Button("Remove Tracker", role: .destructive) {
              let session = store.session
              let id = torrent.id
              Task { await session.removeTracker(id, url: tracker.url) }
            }
          }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
      }
      HStack(spacing: 8) {
        TextField("Add Tracker", text: $newTracker, prompt: Text("udp://tracker.example.org:1337/announce"))
          .textFieldStyle(.roundedBorder)
          .onSubmit(add)
        Button("Reannounce", systemImage: "arrow.clockwise") { store.reannounce([torrent.id]) }
          .labelStyle(.iconOnly)
          .help("Ask trackers for more peers")
          .disabled(!torrent.activity.isActive)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 10)
    }
  }

  private func add() {
    let url = newTracker.trimmingCharacters(in: .whitespaces)
    guard TrackerURL.isSupported(url) else { return }
    let session = store.session
    let id = torrent.id
    Task { await session.addTracker(id, url: url) }
    newTracker = ""
  }

  private func color(_ state: TrackerStatus.State) -> Color {
    switch state {
    case .working: .green
    case .updating: .yellow
    case .failed: .red
    case .notContacted, .disabled: .secondary
    }
  }

  private func summary(_ t: TrackerStatus) -> String {
    switch t.state {
    case .notContacted: return String(localized: "Not contacted yet")
    case .updating: return String(localized: "Announcing…")
    case .disabled: return String(localized: "Disabled")
    case .failed: return t.message ?? String(localized: "Couldn’t reach the tracker")
    case .working:
      var parts: [String] = []
      if let s = t.seeders { parts.append(String(localized: "\(s) seeds")) }
      if let l = t.leechers { parts.append(String(localized: "\(l) leechers")) }
      parts.append(String(localized: "\(t.peersReceived) peers received"))
      if let r = t.responseTime { parts.append(String(localized: "\(Int(r * 1000)) ms")) }
      if let next = t.nextAnnounce, next > Date() {
        parts.append(String(localized: "next \(next.formatted(.relative(presentation: .named)))"))
      }
      return parts.joined(separator: " · ")
    }
  }
}

// MARK: - Pieces

struct PiecesTab: View {
  let pieces: PieceMapSnapshot?
  let torrent: TorrentSnapshot

  var body: some View {
    if let pieces, pieces.pieceCount > 0 {
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          PieceMap(pieces: pieces)
            .frame(height: 220)
            .accessibilityLabel("Piece map")
            .accessibilityValue("\(pieces.verifiedCount) of \(pieces.pieceCount) pieces verified")
          HStack(spacing: 14) {
            LegendSwatch(color: .accentColor, title: "Verified")
            LegendSwatch(color: .accentColor.opacity(0.45), title: "Downloading")
            LegendSwatch(color: .secondary.opacity(0.25), title: "Missing")
          }
          .font(.caption)
          LabeledContent("Verified", value: "\(pieces.verifiedCount.formatted()) of \(pieces.pieceCount.formatted())")
          LabeledContent("Piece Size", value: Format.bytes(Int64(pieces.pieceLength)))
          LabeledContent("In Progress", value: pieces.downloading.count.formatted())
          LabeledContent("Availability", value: torrent.availability.formatted(.number.precision(.fractionLength(2))))
        }
        .font(.callout)
        .padding(16)
      }
    } else {
      ContentUnavailableView("No Pieces Yet", systemImage: "square.grid.3x3.fill")
    }
  }
}

/// A compact grid of the torrent's pieces. Large torrents are binned so each cell stays legible.
private struct PieceMap: View {
  let pieces: PieceMapSnapshot

  var body: some View {
    Canvas { context, size in
      let cellCount = min(pieces.pieceCount, 1_200)
      let columns = max(Int((size.width / 9).rounded(.down)), 1)
      let rows = Int(ceil(Double(cellCount) / Double(columns)))
      let cell = min(size.width / CGFloat(columns), size.height / CGFloat(max(rows, 1)))
      let perCell = Double(pieces.pieceCount) / Double(cellCount)
      let maxAvailability = Double(max(pieces.availability.max() ?? 1, 1))
      for index in 0..<cellCount {
        let start = Int(Double(index) * perCell)
        let end = max(Int(Double(index + 1) * perCell), start + 1)
        var have = 0
        var downloading = 0.0
        var available = 0.0
        for piece in start..<min(end, pieces.pieceCount) {
          if pieces.have[piece] { have += 1 }
          downloading += pieces.downloading[piece] ?? 0
          available += Double(pieces.availability[piece])
        }
        let count = Double(min(end, pieces.pieceCount) - start)
        let fraction = Double(have) / count
        let rect = CGRect(
          x: CGFloat(index % columns) * cell, y: CGFloat(index / columns) * cell, width: cell - 1.5, height: cell - 1.5)
        let path = Path(roundedRect: rect, cornerRadius: 1.5)
        if fraction >= 1 {
          context.fill(path, with: .color(.accentColor))
        } else if downloading > 0 || fraction > 0 {
          context.fill(path, with: .color(.accentColor.opacity(0.3 + 0.5 * max(fraction, downloading / count))))
        } else {
          let shade = 0.12 + 0.18 * min(available / count / maxAvailability, 1)
          context.fill(path, with: .color(.secondary.opacity(shade)))
        }
      }
    }
  }
}

private struct LegendSwatch: View {
  let color: Color
  let title: LocalizedStringKey

  var body: some View {
    HStack(spacing: 4) {
      RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
      Text(title).foregroundStyle(.secondary)
    }
  }
}

// MARK: - Activity

struct ActivityTab: View {
  let details: TorrentDetails

  var body: some View {
    List {
      Section("Speed") {
        Chart {
          ForEach(details.speedHistory, id: \.date) { sample in
            AreaMark(x: .value("Time", sample.date), y: .value("Download", sample.download))
              .foregroundStyle(.linearGradient(
                colors: [Color.accentColor.opacity(0.35), Color.accentColor.opacity(0.02)], startPoint: .top, endPoint: .bottom))
              .interpolationMethod(.monotone)
            LineMark(x: .value("Time", sample.date), y: .value("Download", sample.download), series: .value("Direction", "Download"))
              .foregroundStyle(Color.accentColor)
              .interpolationMethod(.monotone)
            LineMark(x: .value("Time", sample.date), y: .value("Upload", sample.upload), series: .value("Direction", "Upload"))
              .foregroundStyle(Color.upload)
              .interpolationMethod(.monotone)
          }
        }
        .chartYAxis {
          AxisMarks(position: .leading) { value in
            AxisGridLine()
            AxisValueLabel { if let v = value.as(Double.self) { Text(Format.compactRate(v)) } }
          }
        }
        .chartXAxis(.hidden)
        .frame(height: 140)
        .accessibilityLabel("Speed over the last five minutes")
        .listRowSeparator(.hidden)
      }
      Section("Events") {
        ForEach(details.events) { event in
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: event.kind == .error ? "exclamationmark.triangle.fill" : event.kind == .warning ? "exclamationmark.triangle" : "circle.fill")
              .font(event.kind == .info ? .system(size: 5) : .caption)
              .foregroundStyle(event.kind == .error ? .red : event.kind == .warning ? .orange : .secondary)
              .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
              Text(event.message)
              Text(event.date, format: .dateTime.hour().minute().second())
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
          }
          .font(.callout)
        }
      }
    }
    .listStyle(.inset)
    .scrollContentBackground(.hidden)
  }
}
