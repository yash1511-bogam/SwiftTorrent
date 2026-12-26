import SwiftUI
import TorrentEngine

/// The source list, presented as a floating Liquid Glass panel.
struct SidebarPanel: View {
  @Environment(TorrentStore.self) private var store
  @Environment(FeedStore.self) private var feeds
  @Environment(MediaStore.self) private var media
  @Environment(CloudStore.self) private var cloud
  @Environment(UpdateController.self) private var updates
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    @Bindable var store = store
    FloatingPanel {
      VStack(spacing: 0) {
        List(selection: $store.sidebarSelection) {
          Section("Transfers") {
            ForEach(TransferFilter.allCases) { filter in
              Label(filter.title, systemImage: filter.systemImage)
                .badge(store.filterCounts[filter] ?? 0)
                .tag(SidebarItem.filter(filter))
            }
          }

          Section("From the Web") {
            Label("Video & Audio", systemImage: "play.rectangle.on.rectangle")
              .badge(media.items.count)
              .tag(SidebarItem.media)
          }

          Section("Cloud Storage") {
            Label("Connections", systemImage: "externaldrive.badge.icloud")
              .tag(SidebarItem.cloud)
            ForEach(cloud.accounts) { account in
              Label { Text(account.name) } icon: { CloudIcon(provider: account.provider, size: 18) }
                .lineLimit(1)
                .badge(store.unfinished(in: account.id).count + media.unfinished(in: account.id).count)
                .tag(SidebarItem.cloudAccount(account.id))
            }
          }

          if !store.labels.isEmpty {
            Section("Labels") {
              ForEach(store.labels, id: \.name) { label in
                Label(label.name, systemImage: "tag")
                  .badge(label.count)
                  .tag(SidebarItem.label(label.name))
                  .contextMenu {
                    Button("Remove Label from All Transfers") {
                      let ids = store.torrents.filter { $0.labels.contains(label.name) }.map(\.id)
                      store.setLabels(ids, adding: nil, removing: label.name)
                    }
                  }
              }
            }
          }

          if !store.trackers.isEmpty {
            Section("Trackers") {
              ForEach(store.trackers.prefix(12), id: \.host) { tracker in
                Label(tracker.host, systemImage: "antenna.radiowaves.left.and.right")
                  .lineLimit(1)
                  .badge(tracker.count)
                  .tag(SidebarItem.tracker(tracker.host))
              }
            }
          }

          Section("RSS") {
            Label("All Feeds", systemImage: "dot.radiowaves.up.forward")
              .badge(feeds.unreadCount)
              .tag(SidebarItem.feeds)
            ForEach(feeds.feeds) { feed in
              Label(feed.title, systemImage: "dot.radiowaves.left.and.right")
                .lineLimit(1)
                .badge(feeds.unreadCount(for: feed.id))
                .tag(SidebarItem.feed(feed.id))
            }
          }
        }
        .panelSidebarList()
        .animation(.smooth, value: store.labels.map(\.name))

        if let update = updates.available {
          UpdateNotice(update: update, install: updates.checkForUpdates)
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
        Divider()
          .padding(.horizontal, 14)
        HStack(spacing: 10) {
          StorageFooter()
            .frame(maxWidth: .infinity)
          HelpLink { openWindow(id: "help") }
            .controlSize(.small)
            .help("SwiftTorrent Help")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
      }
      .animation(.smooth, value: updates.available)
    }
  }
}

/// Appears above the storage footer when a newer version of SwiftTorrent is available.
private struct UpdateNotice: View {
  let update: UpdateController.AvailableUpdate
  let install: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Image(systemName: update.isReadyToInstall ? "arrow.trianglehead.clockwise" : "arrow.down.circle.fill")
          .foregroundStyle(.tint)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 1) {
          Text(update.isReadyToInstall ? "Ready to Update" : "Update Available")
            .font(.callout.weight(.semibold))
          Text("Version \(update.version)")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .lineLimit(1)
      }
      .accessibilityElement(children: .combine)
      Button(action: install) {
        Text(update.isReadyToInstall ? "Restart to Update" : "Update…")
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.small)
    }
    .padding(10)
    .card(cornerRadius: 12, darkOpacity: 0.6)
  }
}

/// Free space on the download volume, like Finder's status bar.
private struct StorageFooter: View {
  @Environment(AppSettings.self) private var settings
  @State private var volume: (name: String, available: Int64, total: Int64)?

  var body: some View {
    // A stack rather than a `Group`: an empty group has no view for `task` to run on.
    VStack(spacing: 0) {
      if let volume, volume.total > 0 {
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 5) {
            Image(systemName: "internaldrive")
              .foregroundStyle(.secondary)
            Text(volume.name)
              .lineLimit(1)
            Spacer(minLength: 2)
            Text("\(Format.bytes(volume.available)) free")
              .monospacedDigit()
              .lineLimit(1)
              .fixedSize()
              .foregroundStyle(.secondary)
          }
          .font(.caption)
          ProgressView(value: Double(volume.total - volume.available), total: Double(volume.total))
            .progressViewStyle(.linear)
            .controlSize(.mini)
            .tint(Double(volume.available) / Double(volume.total) < 0.1 ? .orange : .secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(volume.name), \(Format.bytes(volume.available)) available")
        .help("Free space where new downloads are saved")
      }
    }
    .task(id: settings.downloadFolderPath) {
      while !Task.isCancelled {
        let url = settings.downloadFolder
        let values = try? url.resourceValues(forKeys: [
          .volumeNameKey, .volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey,
        ])
        if let values, let total = values.volumeTotalCapacity {
          volume = (values.volumeName ?? String(localized: "Disk"), values.volumeAvailableCapacityForImportantUsage ?? 0, Int64(total))
        }
        try? await Task.sleep(for: .seconds(60))
      }
    }
  }
}

/// The transfer list: a native table with sortable, customizable columns.
struct TorrentTable: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @SceneStorage("TransferTableColumns") private var columns = TableColumnCustomization<TorrentSnapshot>()
  @State private var sortOrder = [KeyPathComparator(\TorrentSnapshot.queuePosition)]

  var body: some View {
    @Bindable var store = store
    let rows = store.visibleTorrents.sorted(using: sortOrder)
    Table(rows, selection: $store.selection, sortOrder: $sortOrder, columnCustomization: $columns) {
      primaryColumns
      secondaryColumns
    }
    .tableStyle(.inset(alternatesRowBackgrounds: false))
    .scrollContentBackground(.hidden)
    .contextMenu(forSelectionType: TorrentID.self) { ids in
      TransferContextMenu(ids: Array(ids))
    } primaryAction: { ids in
      store.revealInFinder(Array(ids))
    }
    .onDeleteCommand { store.requestRemoval(Array(store.selection), deleteData: false) }
    .onKeyPress(.space) {
      guard !store.selection.isEmpty else { return .ignored }
      store.togglePause(Array(store.selection))
      return .handled
    }
  }
}

extension TorrentTable {
  typealias Comparator = KeyPathComparator<TorrentSnapshot>

  @TableColumnBuilder<TorrentSnapshot, Comparator>
  var primaryColumns: some TableColumnContent<TorrentSnapshot, Comparator> {
    TableColumn("Name", value: \.name) { NameCell(torrent: $0, compact: settings.compactRows) }
      .width(min: 180, ideal: 260)
      .customizationID("name")
      .disabledCustomizationBehavior(.visibility)

    TableColumn("Progress", value: \.progress) { ProgressCell(torrent: $0) }
      .width(min: 100, ideal: 132)
      .customizationID("progress")

    TableColumn("Priority", value: \.priority) { PriorityBadge(priority: $0.priority) }
      .width(min: PriorityBadge.columnWidth, ideal: PriorityBadge.columnWidth)
      .customizationID("priority")

    TableColumn("Status", value: \.activitySortKey) { StatusCell(torrent: $0) }
      .width(min: 70, ideal: 100)
      .customizationID("status")
      .defaultVisibility(.hidden)

    TableColumn("Size", value: \.wantedSize) { BytesCell(value: $0.wantedSize, known: $0.hasMetadata) }
      .width(min: 72, ideal: 76)
      .customizationID("size")

    TableColumn("Downloaded", value: \.completedSize) { BytesCell(value: $0.completedSize) }
      .width(min: 60, ideal: 90)
      .customizationID("downloaded")
      .defaultVisibility(.hidden)

    TableColumn("Download", value: \.downloadRate) { RateCell(rate: $0.downloadRate) }
      .width(min: 64, ideal: 78)
      .customizationID("downloadRate")

    TableColumn("Upload", value: \.uploadRate) { RateCell(rate: $0.uploadRate) }
      .width(min: 64, ideal: 78)
      .customizationID("uploadRate")
  }

  @TableColumnBuilder<TorrentSnapshot, Comparator>
  var secondaryColumns: some TableColumnContent<TorrentSnapshot, Comparator> {
    TableColumn("ETA", value: \.etaSortKey) { Text(Format.eta($0.eta)).monospacedDigit() }
      .width(min: 40, ideal: 58)
      .customizationID("eta")
      .defaultVisibility(.hidden)

    TableColumn("Seeds", value: \.connectedSeeds) { SwarmCount(connected: $0.connectedSeeds, total: $0.swarmSeeds) }
      .width(min: 56, ideal: 78)
      .customizationID("seeds")

    TableColumn("Peers", value: \.connectedPeers) { SwarmCount(connected: $0.connectedPeers, total: $0.swarmLeechers) }
      .width(min: 56, ideal: 78)
      .customizationID("peers")

    TableColumn("Ratio", value: \.ratio) { Text(Format.ratio($0.ratio)).monospacedDigit() }
      .width(min: 44, ideal: 56)
      .customizationID("ratio")

    TableColumn("Uploaded", value: \.uploadedTotal) { BytesCell(value: $0.uploadedTotal) }
      .width(min: 60, ideal: 90)
      .customizationID("uploaded")
      .defaultVisibility(.hidden)

    TableColumn("Added", value: \.addedDate) { Text($0.addedDate, format: .dateTime.day().month().year()) }
      .width(min: 70, ideal: 100)
      .customizationID("added")
      .defaultVisibility(.hidden)

    TableColumn("Labels", value: \.labelsSortKey) { Text($0.labels.joined(separator: ", ")).foregroundStyle(.secondary) }
      .width(min: 60, ideal: 100)
      .customizationID("labels")
      .defaultVisibility(.hidden)

    TableColumn("Queue", value: \.queuePosition) { Text(($0.queuePosition + 1).formatted()).monospacedDigit() }
      .width(min: 36, ideal: 50)
      .customizationID("queue")
      .defaultVisibility(.hidden)
  }
}

private struct NameCell: View {
  let torrent: TorrentSnapshot
  let compact: Bool

  var body: some View {
    HStack(spacing: 8) {
      StateSymbol(activity: torrent.activity)
        .font(compact ? .callout : .body)
      VStack(alignment: .leading, spacing: 1) {
        Text(torrent.name)
          .lineLimit(1)
          .truncationMode(.middle)
        if !compact {
          Text(TransferStatusText.describe(torrent))
            .font(.caption)
            .foregroundStyle(torrent.activity == .error ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            .lineLimit(1)
        }
      }
    }
    .padding(.vertical, compact ? 0 : 3)
    .help(torrent.name)
  }
}

private struct StatusCell: View {
  let torrent: TorrentSnapshot
  var body: some View {
    Text(TransferStatusText.title(torrent.activity))
      .foregroundStyle(torrent.activity == .error ? .red : .secondary)
  }
}

private struct BytesCell: View {
  let value: Int64
  var known = true
  var body: some View {
    Text(known ? Format.bytes(value) : "—").monospacedDigit()
  }
}

private struct RateCell: View {
  let rate: Double
  var body: some View {
    Text(Format.rate(rate))
      .monospacedDigit()
      .foregroundStyle(rate >= 1 ? .primary : .tertiary)
  }
}

private struct SwarmCount: View {
  let connected: Int
  let total: Int?

  var body: some View {
    HStack(spacing: 2) {
      Text(connected.formatted())
      if let total {
        Text("(\(total.formatted(.number.notation(.compactName))))").foregroundStyle(.tertiary)
      }
    }
    .monospacedDigit()
  }
}

extension TorrentSnapshot {
  var etaSortKey: Double { eta ?? .greatestFiniteMagnitude }
  var activitySortKey: String { activity.rawValue }
  var labelsSortKey: String { labels.joined(separator: ",") }
}

/// Actions for one or more selected transfers.
struct TransferContextMenu: View {
  @Environment(TorrentStore.self) private var store
  let ids: [TorrentID]

  private var chosen: [TorrentSnapshot] { store.torrents.filter { ids.contains($0.id) } }

  var body: some View {
    let inactive = chosen.contains { [.paused, .stopped, .error].contains($0.activity) }
    if inactive {
      Button("Resume", systemImage: "play.fill") { store.resume(ids) }
    } else {
      Button("Pause", systemImage: "pause.fill") { store.pause(ids) }
    }
    Button("Force Start", systemImage: "forward.end.fill") { store.forceStart(ids) }
    Button("Stop", systemImage: "stop.fill") { store.stop(ids) }

    Divider()

    TransferOrganizationItems(ids: ids)

    Divider()

    if !store.isInCloud(ids) { Button("Verify Local Data", systemImage: "checkmark.circle") { store.recheck(ids) } }
    Button("Ask Trackers for More Peers", systemImage: "antenna.radiowaves.left.and.right") { store.reannounce(ids) }
    if !store.isInCloud(ids) { Button("Move Files To…", systemImage: "folder") { store.chooseDestination(for: ids) } }

    Divider()

    Button("Copy Magnet Link", systemImage: "link") { store.copyMagnetLinks(ids) }
    RevealButton(ids: ids)

    Divider()

    Button("Remove…", systemImage: "trash", role: .destructive) { store.requestRemoval(ids, deleteData: false) }
    if !store.isInCloud(ids) {
      Button("Remove and Delete Data…", systemImage: "trash", role: .destructive) { store.requestRemoval(ids, deleteData: true) }
    }
  }
}

/// Shows transfers' files where they are: in Finder or in the cloud.
struct RevealButton: View {
  @Environment(TorrentStore.self) private var store
  let ids: [TorrentID]

  var body: some View {
    let isInCloud = store.isInCloud(ids)
    Button(isInCloud ? "Show in Cloud Storage" : "Show in Finder", systemImage: isInCloud ? "externaldrive.badge.icloud" : "folder") {
      store.revealInFinder(ids)
    }
    .help(isInCloud ? "Show in Cloud Storage" : "Show in Finder")
  }
}

/// Order, priority, label and queue controls shared by the context menu and the Transfers menu.
struct TransferOrganizationItems: View {
  @Environment(TorrentStore.self) private var store
  let ids: [TorrentID]

  private var chosen: [TorrentSnapshot] { store.torrents.filter { ids.contains($0.id) } }

  var body: some View {
    Toggle(
      "Download Sequentially",
      isOn: Binding(
        get: { !chosen.isEmpty && chosen.allSatisfy(\.isSequential) },
        set: { store.setSequential(ids, $0) }))

    Picker(
      "Priority",
      selection: Binding(
        get: { chosen.count == 1 ? chosen[0].priority : (Set(chosen.map(\.priority)).count == 1 ? chosen.first?.priority ?? .normal : .normal) },
        set: { store.setPriority(ids, $0) })
    ) {
      ForEach(TransferPriority.ordered) { priority in
        Label(priority.title, systemImage: priority.symbol).tag(priority)
      }
    }

    Menu("Labels") {
      ForEach(store.labels, id: \.name) { label in
        let applied = chosen.allSatisfy { $0.labels.contains(label.name) }
        Toggle(label.name, isOn: Binding(
          get: { applied },
          set: { store.setLabels(ids, adding: $0 ? label.name : nil, removing: $0 ? nil : label.name) }))
      }
      if !store.labels.isEmpty { Divider() }
      Button("New Label…") { store.labelEditorTarget = ids }
    }

    Menu("Queue") {
      Button("Move to Top") { store.moveInQueue(ids, to: 0) }
      Button("Move to Bottom") { store.moveInQueue(ids, to: Int.max) }
    }
  }
}

/// Creates a label and applies it to transfers.
struct NewLabelSheet: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  let ids: [TorrentID]
  @State private var name = ""

  var body: some View {
    Form {
      TextField("Label Name", text: $name, prompt: Text("Linux ISOs"))
    }
    .formStyle(.grouped)
    .frame(width: 340)
    .navigationTitle("New Label")
    .toolbar {
      ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
      ToolbarItem(placement: .confirmationAction) {
        Button("Add") {
          store.setLabels(ids, adding: name.trimmingCharacters(in: .whitespaces))
          dismiss()
        }
        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
      }
    }
  }
}
