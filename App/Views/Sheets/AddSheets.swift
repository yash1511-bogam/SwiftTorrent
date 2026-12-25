import SwiftUI
import TorrentEngine
import UniformTypeIdentifiers

/// Chooses where downloads go, remembering sandbox access to the chosen folder.
struct DestinationPicker: View {
  var title: LocalizedStringKey = "Save To"
  @Binding var folder: URL

  var body: some View {
    LabeledContent(title) {
      HStack(spacing: 6) {
        Image(nsImage: NSWorkspace.shared.icon(forFile: folder.path))
          .resizable()
          .frame(width: 16, height: 16)
          .accessibilityHidden(true)
        Text(FileManager.default.displayName(atPath: folder.path))
          .lineLimit(1)
          .truncationMode(.middle)
        Button("Choose…") {
          if let url = FolderAccess.choose(startingAt: folder) { folder = url }
        }
      }
    }
    .help(folder.path)
  }
}

struct AddTorrentSheet: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Environment(\.dismiss) private var dismiss
  let pending: PendingTorrent

  @State private var skipped: Set<Int> = []
  @State private var folder: URL = FolderAccess.defaultDownloadsFolder
  @State private var startNow = true
  @State private var sequential = false
  @State private var priority: TransferPriority = .normal

  private var info: TorrentInfo { pending.metainfo.info }
  private var selectedSize: Int64 {
    info.contentFiles.filter { !skipped.contains($0.index) }.reduce(0) { $0 + $1.length }
  }

  var body: some View {
    let files = info.contentFiles.map {
      FileSnapshot(index: $0.index, path: $0.path, length: $0.length, progress: 0, priority: skipped.contains($0.index) ? .skip : .normal)
    }
    NavigationStack {
      Form {
        Section {
          HStack(spacing: 12) {
            Image(systemName: info.isMultiFile ? "folder.fill" : "document.fill")
              .font(.largeTitle)
              .foregroundStyle(Color.accentColor)
              .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
              Text(info.name)
                .font(.headline)
                .lineLimit(2)
              Text(summary)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
          }
          .padding(.vertical, 4)
        }

        if info.contentFiles.count > 1 {
          Section {
            List {
              OutlineGroup(FileNode.tree(from: files), children: \.children) { node in
                Toggle(isOn: Binding(
                  get: { node.indices.contains { !skipped.contains($0) } },
                  set: { wanted in
                    if wanted { skipped.subtract(node.indices) } else { skipped.formUnion(node.indices) }
                  })
                ) {
                  HStack {
                    Text(node.name).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(Format.bytes(node.length)).foregroundStyle(.secondary).monospacedDigit()
                  }
                }
                .toggleStyle(.checkbox)
              }
            }
            .frame(minHeight: 160, maxHeight: 260)
          } header: {
            HStack {
              Text("Files")
              Spacer()
              Button("Select All") { skipped.removeAll() }
              Button("Select None") { skipped = Set(info.contentFiles.map(\.index)) }
            }
            .buttonStyle(.borderless)
          }
        }

        Section {
          DestinationPicker(folder: $folder)
          Picker("Priority", selection: $priority) {
            ForEach(TransferPriority.ordered) { Text($0.title).tag($0) }
          }
          Toggle("Start transfer immediately", isOn: $startNow)
          Toggle("Download sequentially", isOn: $sequential)
            .help("Downloads pieces in order, so files can be previewed sooner. Slightly less efficient for the swarm.")
        } footer: {
          Text("\(Format.bytes(selectedSize)) will be downloaded.")
            .foregroundStyle(.secondary)
        }
      }
      .formStyle(.grouped)
      .navigationTitle("Add Torrent")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Add") { add() }
            .disabled(selectedSize == 0 && !info.contentFiles.allSatisfy { $0.length == 0 })
        }
      }
    }
    .frame(width: 520, height: info.contentFiles.count > 1 ? 600 : 380)
    .onAppear {
      folder = settings.downloadFolder
      startNow = settings.startAutomatically
    }
  }

  private var summary: String {
    var parts = [Format.bytes(info.totalSize)]
    parts.append(String(localized: "\(info.contentFiles.count) files"))
    parts.append(info.version == .hybrid ? String(localized: "Hybrid") : info.version.rawValue.uppercased())
    if info.isPrivate { parts.append(String(localized: "Private")) }
    return parts.joined(separator: " · ")
  }

  private func add() {
    guard let folder = settings.folderForDownload(picked: folder, named: info.name) else { return }
    var options = AddTorrentOptions()
    options.saveDirectory = folder
    options.startPaused = !startNow
    options.sequential = sequential
    options.priority = priority
    for index in skipped { options.filePriorities[index] = .skip }
    store.add(data: pending.data, options: options)
    dismiss()
  }
}

struct AddMagnetSheet: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Environment(\.dismiss) private var dismiss
  @State private var text = ""
  @State private var folder: URL = FolderAccess.defaultDownloadsFolder
  @State private var startNow = true
  @State private var sequential = false
  @State private var priority: TransferPriority = .normal

  private var links: [String] {
    text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  }
  private var isValid: Bool { !links.isEmpty && links.allSatisfy { (try? MagnetLink($0)) != nil } }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("Magnet Links", text: $text, prompt: Text("magnet:?xt=urn:btih:…"), axis: .vertical)
            .lineLimit(3...6)
            .font(.body.monospaced())
            .labelsHidden()
        } footer: {
          if !text.isEmpty, !isValid {
            Label("One of these isn’t a valid magnet link.", systemImage: "exclamationmark.triangle")
              .foregroundStyle(.orange)
          } else {
            Text("Paste one link per line.")
              .foregroundStyle(.secondary)
          }
        }
        Section {
          DestinationPicker(folder: $folder)
          Picker("Priority", selection: $priority) {
            ForEach(TransferPriority.ordered) { Text($0.title).tag($0) }
          }
          Toggle("Start transfer immediately", isOn: $startNow)
          Toggle("Download sequentially", isOn: $sequential)
        }
      }
      .formStyle(.grouped)
      .navigationTitle("Add Magnet Link")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Add") {
            let name = links.count == 1 ? (try? MagnetLink(links[0]))?.displayName : nil
            guard let folder = settings.folderForDownload(picked: folder, named: name) else { return }
            var options = AddTorrentOptions()
            options.saveDirectory = folder
            options.startPaused = !startNow
            options.sequential = sequential
            options.priority = priority
            store.addMagnet(text, options: options)
            dismiss()
          }
          .disabled(!isValid)
        }
      }
    }
    .frame(width: 520, height: 380)
    .onAppear {
      folder = settings.downloadFolder
      startNow = settings.startAutomatically
      if text.isEmpty, let clip = NSPasteboard.general.string(forType: .string), clip.lowercased().hasPrefix("magnet:?") {
        text = clip
      }
    }
  }
}

struct CreateTorrentSheet: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  @State private var source: URL?
  @State private var format: TorrentCreator.Format = .hybrid
  @State private var pieceLength = 0
  @State private var trackers = ""
  @State private var comment = ""
  @State private var isPrivate = false
  @State private var startSeeding = true
  @State private var progress: Double?
  @State private var task: Task<Void, Never>?

  private let pieceSizes = [0, 16, 32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384]

  var body: some View {
    NavigationStack {
      Form {
        Section {
          LabeledContent("Content") {
            HStack {
              if let source {
                Image(nsImage: NSWorkspace.shared.icon(forFile: source.path))
                  .resizable()
                  .frame(width: 16, height: 16)
                Text(source.lastPathComponent).lineLimit(1).truncationMode(.middle)
              } else {
                Text("No file or folder chosen").foregroundStyle(.secondary)
              }
              Button("Choose…", action: chooseSource)
            }
          }
          Picker("Format", selection: $format) {
            Text("Hybrid (v1 + v2)").tag(TorrentCreator.Format.hybrid)
            Text("BitTorrent v1").tag(TorrentCreator.Format.v1)
            Text("BitTorrent v2").tag(TorrentCreator.Format.v2)
          }
          Picker("Piece Size", selection: $pieceLength) {
            ForEach(pieceSizes, id: \.self) { size in
              Text(size == 0 ? String(localized: "Automatic") : Format.bytes(Int64(size * 1024))).tag(size)
            }
          }
        } footer: {
          Text("Hybrid torrents work with every client and add BitTorrent v2’s stronger per-file verification.")
            .foregroundStyle(.secondary)
        }

        Section("Trackers") {
          TextField("Trackers", text: $trackers, prompt: Text("udp://tracker.example.org:1337/announce"), axis: .vertical)
            .lineLimit(3...6)
            .font(.body.monospaced())
            .labelsHidden()
          Text("One URL per line. Leave a blank line between tiers.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }

        Section {
          TextField("Comment", text: $comment)
          Toggle("Private torrent", isOn: $isPrivate)
            .help("Private torrents only use trackers, not DHT, peer exchange or local discovery.")
          Toggle("Start seeding after creating", isOn: $startSeeding)
        }

        if let progress {
          Section {
            ProgressView("Hashing content…", value: progress)
          }
        }
      }
      .formStyle(.grouped)
      .navigationTitle("Create Torrent")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") {
            task?.cancel()
            dismiss()
          }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Create…", action: create)
            .disabled(source == nil || progress != nil)
        }
      }
    }
    .frame(width: 540, height: 600)
  }

  private func chooseSource() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = true
    panel.prompt = String(localized: "Choose")
    panel.message = String(localized: "Choose the file or folder to share.")
    if panel.runModal() == .OK, let url = panel.url {
      FolderAccess.remember(url.hasDirectoryPath ? url : url.deletingLastPathComponent())
      source = url
    }
  }

  private func create() {
    guard let source else { return }
    let save = NSSavePanel()
    save.allowedContentTypes = [.torrent]
    save.nameFieldStringValue = source.lastPathComponent + ".torrent"
    guard save.runModal() == .OK, let destination = save.url else { return }

    var options = TorrentCreator.Options()
    options.format = format
    options.pieceLength = pieceLength == 0 ? nil : pieceLength * 1024
    options.comment = comment.isEmpty ? nil : comment
    options.isPrivate = isPrivate
    options.trackerTiers = trackers.components(separatedBy: "\n\n").map {
      $0.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }.filter { !$0.isEmpty }
    let seed = startSeeding
    let creatorOptions = options
    progress = 0
    task = Task {
      let reporter = ProgressRelay { value in progress = value }
      do {
        let data = try await Task.detached(priority: .userInitiated) {
          try TorrentCreator().create(from: source, options: creatorOptions) { value in reporter.send(value) }
        }.value
        try data.write(to: destination, options: .atomic)
        if seed {
          var add = AddTorrentOptions()
          add.saveDirectory = source.deletingLastPathComponent()
          store.add(data: data, options: add)
        }
        dismiss()
      } catch {
        progress = nil
        store.presentedError = PresentedError(title: String(localized: "Couldn’t Create the Torrent"), message: error.localizedDescription)
      }
    }
  }
}

/// Forwards progress from a background task to the main actor, throttled to whole percents.
final class ProgressRelay: Sendable {
  private let handler: @MainActor @Sendable (Double) -> Void
  private let last = Locked<Int>(-1)

  init(handler: @escaping @MainActor @Sendable (Double) -> Void) { self.handler = handler }

  func send(_ value: Double) {
    let percent = Int(value * 100)
    let changed = last.withLock { previous -> Bool in
      defer { previous = percent }
      return previous != percent
    }
    guard changed else { return }
    Task { @MainActor in handler(value) }
  }
}

/// A small lock-protected value usable from any thread.
final class Locked<Value: Sendable>: @unchecked Sendable {
  private var value: Value
  private let lock = NSLock()
  init(_ value: Value) { self.value = value }
  func withLock<R>(_ body: (inout Value) -> R) -> R {
    lock.lock()
    defer { lock.unlock() }
    return body(&value)
  }
}
