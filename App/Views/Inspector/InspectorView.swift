import SwiftUI
import TorrentEngine

enum InspectorTab: String, CaseIterable, Identifiable {
  case general, files, peers, trackers, pieces, activity
  var id: String { rawValue }
  var title: String {
    switch self {
    case .general: String(localized: "General")
    case .files: String(localized: "Files")
    case .peers: String(localized: "Peers")
    case .trackers: String(localized: "Trackers")
    case .pieces: String(localized: "Pieces")
    case .activity: String(localized: "Activity")
    }
  }
  var symbol: String {
    switch self {
    case .general: "info.circle"
    case .files: "folder"
    case .peers: "person.2"
    case .trackers: "antenna.radiowaves.left.and.right"
    case .pieces: "square.grid.3x3.fill"
    case .activity: "chart.xyaxis.line"
    }
  }
}

/// The inspector, presented as a floating Liquid Glass panel beside the transfer list.
struct InspectorPanel: View {
  @Environment(TorrentStore.self) private var store
  @AppStorage("inspectorTab") private var tab: InspectorTab = .general
  @State private var details: TorrentDetails?

  var body: some View {
    VStack(spacing: 0) {
      Color.clear.frame(height: PanelMetrics.toolbarZone)
      if let torrent = store.singleSelection {
        InspectorHeader(torrent: torrent)
          .padding(.horizontal, 18)
          .padding(.top, 6)

        Picker("Section", selection: $tab) {
          ForEach(InspectorTab.allCases) { tab in
            Label(tab.title, systemImage: tab.symbol)
              .labelStyle(.iconOnly)
              .help(tab.title)
              .tag(tab)
          }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 6)

        Group {
          if let details, details.snapshot.id == torrent.id {
            switch tab {
            case .general: GeneralTab(torrent: torrent, details: details)
            case .files: FilesTab(torrent: torrent, files: details.files)
            case .peers: PeersTab(torrent: torrent, peers: details.peers)
            case .trackers: TrackersTab(torrent: torrent, trackers: details.trackers)
            case .pieces: PiecesTab(pieces: details.pieces, torrent: torrent)
            case .activity: ActivityTab(details: details)
            }
          } else {
            ProgressView()
              .controlSize(.small)
              .frame(maxWidth: .infinity, maxHeight: .infinity)
          }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .transition(.opacity)
        .animation(.easeInOut(duration: 0.15), value: tab)

        InspectorActions(torrent: torrent)
          .padding(.horizontal, 14)
          .padding(.bottom, 14)
          .padding(.top, 6)
          .task(id: torrent.id) {
            // Refresh only while the panel is on screen for this transfer.
            while !Task.isCancelled {
              details = await store.details(for: torrent.id)
              try? await Task.sleep(for: .seconds(1))
            }
          }
      } else if store.selection.count > 1 {
        MultipleSelectionSummary(torrents: store.selectedTorrents)
      } else {
        InspectorEmptyState()
      }
    }
    .frame(maxHeight: .infinity, alignment: .top)
    .clipShape(PanelMetrics.panelShape)
    .raisedGlass(in: PanelMetrics.panelShape)
  }
}

/// The inspector's title and close button, shown in the toolbar row above the panel's content.
struct InspectorToolbarHeader: View {
  let close: () -> Void

  var body: some View {
    HStack {
      Text("Inspector")
        .font(.headline)
      Spacer()
      PanelCloseButton(title: "Close Inspector", action: close)
        .help("Hide the inspector")
    }
    // The title lines up with the panel's content, and the button sits the same distance from
    // the panel's top and trailing edges.
    .padding(.leading, 24)
    .padding(.trailing, PanelMetrics.margin + 3)
    .offset(y: PanelMetrics.margin - 7)
  }
}

/// The round close button in the corner of a floating panel.
struct PanelCloseButton: View {
  let title: LocalizedStringKey
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Image(systemName: "xmark")
        .font(.system(size: 12, weight: .semibold))
        .frame(width: 26, height: 26)
        .contentShape(.circle)
    }
    .buttonStyle(.plain)
    .glassEffect(.regular.interactive(), in: .circle)
    .accessibilityLabel(title)
  }
}

/// Shown when the inspector is open but nothing is selected.
private struct InspectorEmptyState: View {
  @Environment(TorrentStore.self) private var store

  var body: some View {
    VStack(spacing: 0) {
      Spacer()
      VStack(spacing: 12) {
        Image(systemName: "sidebar.trailing")
          .font(.system(size: 34, weight: .light))
          .foregroundStyle(.tertiary)
        Text("No Selection")
          .font(.title3.weight(.semibold))
        Text("Select a transfer to see its files, peers, trackers and activity.")
          .font(.callout)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        if let first = store.visibleTorrents.first {
          Button("Inspect “\(first.name)”") { store.selection = [first.id] }
            .buttonStyle(.glass)
            .lineLimit(1)
            .padding(.top, 6)
        }
      }
      .padding(.horizontal, 28)
      Spacer()
      Spacer()
    }
  }
}

/// A ring showing progress, with the percentage inside.
struct ProgressRing: View {
  let value: Double
  let tint: Color
  var lineWidth: CGFloat = 5
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    ZStack {
      Circle()
        .stroke(.quaternary, lineWidth: lineWidth)
      Circle()
        .trim(from: 0, to: min(max(value, 0), 1))
        .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
        .rotationEffect(.degrees(-90))
        .animation(reduceMotion ? nil : .smooth(duration: 0.6), value: value)
      Text(Format.percent(value))
        .font(.system(.callout, design: .rounded, weight: .semibold))
        .monospacedDigit()
        .minimumScaleFactor(0.6)
        .contentTransition(.numericText())
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Progress")
    .accessibilityValue(Format.percent(value))
  }
}

private struct InspectorHeader: View {
  let torrent: TorrentSnapshot

  var body: some View {
    let value = torrent.activity == .checking ? (torrent.checkProgress ?? 0) : torrent.progress
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .top, spacing: 14) {
        ProgressRing(value: value, tint: TransferStatusText.tint(torrent.activity))
          .frame(width: 58, height: 58)
        VStack(alignment: .leading, spacing: 4) {
          Text(torrent.name)
            .font(.headline)
            .lineLimit(3)
            .textSelection(.enabled)
          Label(TransferStatusText.describe(torrent), systemImage: TransferStatusText.symbol(torrent.activity))
            .font(.subheadline)
            .foregroundStyle(torrent.activity == .error ? .red : .secondary)
            .lineLimit(2)
        }
        Spacer(minLength: 0)
      }
      Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
        GridRow {
          InspectorStat(title: "Download", value: Format.rate(torrent.downloadRate, idle: "—"), symbol: "arrow.down", tint: .accentColor)
          InspectorStat(title: "Upload", value: Format.rate(torrent.uploadRate, idle: "—"), symbol: "arrow.up", tint: Color.upload)
        }
        GridRow {
          InspectorStat(title: torrent.isComplete ? "Seeding Time" : "Remaining", value: torrent.isComplete ? "—" : Format.eta(torrent.eta))
          InspectorStat(title: "Ratio", value: Format.ratio(torrent.ratio))
        }
        GridRow {
          InspectorStat(title: "Size", value: torrent.hasMetadata ? Format.bytes(torrent.wantedSize) : "—")
          InspectorStat(title: "Peers", value: seedsAndPeers)
        }
      }
    }
  }

  private var seedsAndPeers: String {
    [String(localized: "\(torrent.connectedSeeds) seeds"), String(localized: "\(torrent.connectedPeers) peers")].joined(separator: " · ")
  }
}

private struct InspectorStat: View {
  let title: LocalizedStringKey
  let value: String
  var symbol: String?
  var tint: Color = .secondary

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title)
        .font(.caption)
        .foregroundStyle(.secondary)
      HStack(spacing: 3) {
        if let symbol {
          Image(systemName: symbol)
            .font(.caption.weight(.bold))
            .foregroundStyle(tint)
        }
        Text(value)
          .font(.callout.weight(.medium))
          .monospacedDigit()
          .lineLimit(1)
          .contentTransition(.numericText())
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }
}

/// Primary actions for the inspected transfer, grouped on glass.
private struct InspectorActions: View {
  @Environment(TorrentStore.self) private var store
  let torrent: TorrentSnapshot

  var body: some View {
    let inactive = [.paused, .stopped, .error].contains(torrent.activity)
    GlassEffectContainer(spacing: 8) {
      HStack(spacing: 8) {
        Button {
          if inactive { store.resume([torrent.id]) } else { store.pause([torrent.id]) }
        } label: {
          Label(inactive ? "Resume" : "Pause", systemImage: inactive ? "play.fill" : "pause.fill")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        RevealButton(ids: [torrent.id])
          .labelStyle(.iconOnly)
          .buttonStyle(.glass)
        if torrent.destination == nil {
          Button("Verify Local Data", systemImage: "checkmark.circle") { store.recheck([torrent.id]) }
            .labelStyle(.iconOnly)
            .buttonStyle(.glass)
            .help("Verify local data")
        }
        Button("Remove", systemImage: "trash", role: .destructive) { store.requestRemoval([torrent.id], deleteData: false) }
          .labelStyle(.iconOnly)
          .buttonStyle(.glass)
          .help("Remove transfer")
      }
      .controlSize(.large)
    }
  }
}

private struct MultipleSelectionSummary: View {
  @Environment(TorrentStore.self) private var store
  let torrents: [TorrentSnapshot]

  var body: some View {
    let size = torrents.reduce(Int64(0)) { $0 + $1.wantedSize }
    let done = torrents.reduce(Int64(0)) { $0 + $1.completedSize }
    let ids = torrents.map(\.id)
    VStack(alignment: .leading, spacing: 16) {
      HStack(alignment: .top) {
        ProgressRing(value: size > 0 ? Double(done) / Double(size) : 0, tint: .accentColor)
          .frame(width: 58, height: 58)
        VStack(alignment: .leading, spacing: 4) {
          Text("\(torrents.count) Transfers")
            .font(.headline)
          Text("\(Format.bytes(done)) of \(Format.bytes(size))")
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .padding(.leading, 8)
        Spacer()
      }
      Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
        GridRow {
          InspectorStat(title: "Download", value: Format.rate(torrents.reduce(0) { $0 + $1.downloadRate }, idle: "—"), symbol: "arrow.down", tint: .accentColor)
          InspectorStat(title: "Upload", value: Format.rate(torrents.reduce(0) { $0 + $1.uploadRate }, idle: "—"), symbol: "arrow.up", tint: Color.upload)
        }
      }
      VStack(alignment: .leading, spacing: 8) {
        ForEach(torrents.prefix(8)) { torrent in
          HStack(spacing: 8) {
            StateSymbol(activity: torrent.activity)
            Text(torrent.name).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(Format.percent(torrent.progress)).monospacedDigit().foregroundStyle(.secondary)
          }
          .font(.callout)
        }
        if torrents.count > 8 {
          Text("and \(torrents.count - 8) more")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
      Spacer()
      GlassEffectContainer(spacing: 8) {
        HStack(spacing: 8) {
          Button("Resume", systemImage: "play.fill") { store.resume(ids) }
            .frame(maxWidth: .infinity)
          Button("Pause", systemImage: "pause.fill") { store.pause(ids) }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        .controlSize(.large)
      }
    }
    .padding(18)
  }
}

// MARK: - General

struct GeneralTab: View {
  @Environment(TorrentStore.self) private var store
  let torrent: TorrentSnapshot
  let details: TorrentDetails

  @State private var limitDownload = false
  @State private var limitUpload = false
  @State private var downloadKB = 1_000
  @State private var uploadKB = 100

  var body: some View {
    Form {
      Section("Transfer") {
        LabeledContent("Size", value: torrent.hasMetadata ? Format.bytes(torrent.wantedSize) : String(localized: "Unknown"))
        if torrent.totalSize != torrent.wantedSize, torrent.hasMetadata {
          LabeledContent("Total Size", value: Format.bytes(torrent.totalSize))
        }
        LabeledContent("Downloaded", value: Format.bytes(torrent.downloadedTotal))
        LabeledContent("Uploaded", value: Format.bytes(torrent.uploadedTotal))
        LabeledContent("Availability", value: torrent.availability.formatted(.number.precision(.fractionLength(2))))
        if details.wastedBytes > 0 {
          LabeledContent("Wasted", value: String(localized: "\(Format.bytes(details.wastedBytes)) (\(details.hashFailures) failed pieces)"))
        }
      }

      Section("Location") {
        LabeledContent("Save To") {
          Button {
            store.revealInFinder([torrent.id])
          } label: {
            Text(torrent.cloud.map { store.cloud?.title(of: $0) ?? "" } ?? (torrent.savePath as NSString).abbreviatingWithTildeInPath)
              .lineLimit(1)
              .truncationMode(.middle)
          }
          .buttonStyle(.link)
          .help(torrent.destination == nil ? "Show in Finder" : "Show in Cloud Storage")
        }
        LabeledContent("Added", value: torrent.addedDate.formatted(date: .abbreviated, time: .shortened))
        if let completed = torrent.completedDate {
          LabeledContent("Completed", value: completed.formatted(date: .abbreviated, time: .shortened))
        }
      }

      Section("Options") {
        Picker("Priority", selection: Binding(get: { torrent.priority }, set: { store.setPriority([torrent.id], $0) })) {
          ForEach(TransferPriority.ordered) { Text($0.title).tag($0) }
        }
        Toggle("Download Sequentially", isOn: Binding(get: { torrent.isSequential }, set: { store.setSequential([torrent.id], $0) }))
        Toggle("Limit Download Speed", isOn: $limitDownload)
        if limitDownload {
          TextField("Download Limit", value: $downloadKB, format: .number)
            .textFieldStyle(.roundedBorder)
            .overlay(alignment: .trailing) { Text("KB/s").foregroundStyle(.secondary).padding(.trailing, 6) }
        }
        Toggle("Limit Upload Speed", isOn: $limitUpload)
        if limitUpload {
          TextField("Upload Limit", value: $uploadKB, format: .number)
            .textFieldStyle(.roundedBorder)
            .overlay(alignment: .trailing) { Text("KB/s").foregroundStyle(.secondary).padding(.trailing, 6) }
        }
      }
      .onAppear(perform: loadLimits)
      .onChange(of: torrent.id) { loadLimits() }
      .onChange(of: [limitDownload, limitUpload]) { applyLimits() }
      .onChange(of: [downloadKB, uploadKB]) { applyLimits() }

      Section("Identity") {
        if let v1 = torrent.infoHashV1 { HashRow(title: "Info Hash v1", value: v1) }
        if let v2 = torrent.infoHashV2 { HashRow(title: "Info Hash v2", value: v2) }
        if let version = torrent.version {
          LabeledContent("Format", value: version == .hybrid ? String(localized: "Hybrid (v1 + v2)") : version.rawValue.uppercased())
        }
        if let length = details.pieceLength, let pieces = details.pieces {
          LabeledContent("Pieces", value: "\(pieces.pieceCount.formatted()) × \(Format.bytes(Int64(length)))")
        }
        LabeledContent("Privacy", value: torrent.isPrivate ? String(localized: "Private") : String(localized: "Public"))
        if let comment = details.comment, !comment.isEmpty {
          LabeledContent("Comment") { Text(comment).textSelection(.enabled) }
        }
        if let creator = details.createdBy { LabeledContent("Created By", value: creator) }
        if let date = details.creationDate { LabeledContent("Created", value: date.formatted(date: .abbreviated, time: .omitted)) }
      }
    }
    .formStyle(.grouped)
    .scrollContentBackground(.hidden)
  }

  private func loadLimits() {
    limitDownload = torrent.downloadLimit != nil
    limitUpload = torrent.uploadLimit != nil
    downloadKB = (torrent.downloadLimit ?? 1_024_000) / 1024
    uploadKB = (torrent.uploadLimit ?? 102_400) / 1024
  }

  private func applyLimits() {
    let down = limitDownload ? max(downloadKB, 1) * 1024 : nil
    let up = limitUpload ? max(uploadKB, 1) * 1024 : nil
    guard down != torrent.downloadLimit || up != torrent.uploadLimit else { return }
    let session = store.session
    let id = torrent.id
    Task { await session.setLimits(id, download: down, upload: up) }
  }
}

private struct HashRow: View {
  let title: LocalizedStringKey
  let value: String

  var body: some View {
    LabeledContent(title) {
      HStack(spacing: 4) {
        Text(value)
          .font(.caption.monospaced())
          .lineLimit(1)
          .truncationMode(.middle)
          .textSelection(.enabled)
        Button("Copy", systemImage: "document.on.document") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(value, forType: .string)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .help("Copy \(Text(title))")
      }
    }
  }
}
