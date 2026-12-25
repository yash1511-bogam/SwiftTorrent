import SwiftUI
import TorrentEngine
import UniformTypeIdentifiers

extension UTType {
  static let torrent = UTType(importedAs: "org.bittorrent.torrent", conformingTo: .data)
}

/// Shared spacing and shape values for floating panels.
enum PanelMetrics {
  static let margin: CGFloat = 10
  static let cornerRadius: CGFloat = 22
  /// Panels follow the window's corners, inset by `margin`, so the gap between them stays even.
  static var panelShape: ConcentricRectangle { ConcentricRectangle(corners: .concentric(minimum: 12), isUniform: true) }
  static let sidebarWidth: CGFloat = 236
  static let inspectorWidth: CGFloat = 344
  /// Height of the toolbar row that panels extend beneath (traffic lights, panel toggles).
  static let toolbarZone: CGFloat = 42
  /// Where sidebar lists start: right below the window controls. They add their own space above
  /// the first header, so starting at `toolbarZone` would leave a gap.
  static let sidebarToolbarZone: CGFloat = 26
  /// Toolbar spacers that keep controls aligned with the panels below them.
  static let leadingToolbarSpacer: CGFloat = 124
  /// The inspector's title and close button fill the toolbar directly above the panel, plus a
  /// gap that keeps the neighbouring controls clear of it.
  static let inspectorHeaderWidth: CGFloat = inspectorWidth + 12
  static let searchFieldWidth: CGFloat = 150
  /// The narrowest transfer list that still leaves room for the title and toolbar controls above
  /// it. Any less and the inspector's header would move to the toolbar's overflow menu.
  static let minimumContentWidth: CGFloat = 547

  /// The window never gets narrower than its content, which would push the panels past its edges.
  static func minimumWindowWidth(sidebar: Bool, inspector: Bool) -> CGFloat {
    // Without the sidebar, the window controls and sidebar button still take up toolbar space.
    let leading = sidebar ? sidebarWidth + margin : 140
    let trailing = inspector ? inspectorWidth + margin : 0
    return max(980, leading + minimumContentWidth + trailing)
  }
  static var animation: Animation { .spring(duration: 0.42, bounce: 0.12) }
}

/// The main window: the native toolbar on top, and below it the transfer list flanked by two
/// floating Liquid Glass panels (sources on the left, the inspector on the right).
struct MainWindow: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @AppStorage("showsSidebarPanel") private var showsSidebar = true
  @AppStorage("showsInspectorPanel") private var showsInspector = true
  @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
  @State private var isImporting = false
  @State private var isDropTargeted = false

  private var showsTransfers: Bool { store.sidebarSelection?.isTransferList != false }
  private var showsInspectorPanel: Bool { showsInspector && showsTransfers }
  private var panelAnimation: Animation { reduceMotion ? .easeInOut(duration: 0.15) : PanelMetrics.animation }

  var body: some View {
    @Bindable var store = store
    @Bindable var settings = settings
    Group {
      if showsTransfers {
        TransfersView()
      } else {
        FeedsView()
      }
    }
    .frame(minWidth: PanelMetrics.minimumContentWidth, maxWidth: .infinity, maxHeight: .infinity)
    .safeAreaInset(edge: .leading, spacing: 0) {
      if showsSidebar {
        SidebarPanel()
          .frame(width: PanelMetrics.sidebarWidth)
          .panelMargins([.leading, .bottom, .top])
          .ignoresSafeArea(.container, edges: .top)
          .transition(reduceMotion ? .opacity : .move(edge: .leading).combined(with: .opacity))
      }
    }
    .safeAreaInset(edge: .trailing, spacing: 0) {
      if showsInspectorPanel {
        InspectorPanel()
          .frame(width: PanelMetrics.inspectorWidth)
          .panelMargins([.trailing, .bottom, .top])
          .ignoresSafeArea(.container, edges: .top)
          .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
      }
    }
    .animation(panelAnimation, value: showsSidebar)
    .animation(panelAnimation, value: showsInspector)
    .overlay {
      if isDropTargeted {
        DropTargetOverlay()
          .transition(.opacity)
      }
    }
    .animation(.easeOut(duration: 0.18), value: isDropTargeted)
    .dropDestination(for: URL.self) { urls, _ in
      store.open(urls)
      return !urls.isEmpty
    } isTargeted: { isDropTargeted = $0 }
    .frame(
      minWidth: PanelMetrics.minimumWindowWidth(sidebar: showsSidebar, inspector: showsInspectorPanel), minHeight: 560)
    .containerBackground(Color.canvas, for: .window)
    .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
    .navigationTitle(store.sectionTitle)
    .navigationSubtitle(subtitle)
    .toolbar {
      ToolbarItem(placement: .navigation) {
        // Buttons rather than toggles: toolbar toggles can re-fire their binding when the
        // window builds its toolbar, silently flipping the setting.
        Button(showsSidebar ? "Hide Sidebar" : "Show Sidebar", systemImage: "sidebar.leading") {
          showsSidebar.toggle()
        }
        .help(showsSidebar ? "Hide the sidebar" : "Show the sidebar")
      }
      // On the open panel the button sits directly on the panel's glass, like the window controls.
      .sharedBackgroundVisibility(showsSidebar ? .hidden : .automatic)

      // Pushes the window title past the sidebar panel.
      if showsSidebar {
        ToolbarItem(placement: .navigation) {
          Color.clear
            .frame(width: PanelMetrics.leadingToolbarSpacer, height: 1)
            .accessibilityHidden(true)
        }
        .sharedBackgroundVisibility(.hidden)
      }

      ToolbarItem(placement: .primaryAction) {
        Menu {
          Button("Open Torrent File…", systemImage: "document.badge.plus") { isImporting = true }
          Button("Add Magnet Link…", systemImage: "link.badge.plus") { store.isAddingMagnet = true }
          Divider()
          Button("Create Torrent…", systemImage: "square.and.arrow.up") { store.isCreatingTorrent = true }
        } label: {
          Label("Add Transfer", systemImage: "plus")
        } primaryAction: {
          isImporting = true
        }
        .help("Add a torrent file or magnet link")
      }

      ToolbarItemGroup(placement: .primaryAction) {
        Button("Resume All", systemImage: "play.fill") { store.resumeAll() }
          .help("Resume all transfers")
        Button("Pause All", systemImage: "pause.fill") { store.pauseAll() }
          .help("Pause all transfers")
      }

      ToolbarItem(placement: .primaryAction) {
        Button {
          settings.alternativeSpeedsEnabled.toggle()
        } label: {
          Label("Alternative Speed Limits", systemImage: settings.alternativeSpeedsEnabled ? "tortoise.fill" : "tortoise")
            .foregroundStyle(settings.alternativeSpeedsEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        }
        .accessibilityValue(settings.alternativeSpeedsEnabled ? "On" : "Off")
        .accessibilityAddTraits(settings.alternativeSpeedsEnabled ? .isSelected : [])
        .help(settings.alternativeSpeedsEnabled ? "Alternative speed limits are on — click to turn off" : "Turn on alternative speed limits")
      }

      ToolbarItem(placement: .primaryAction) {
        ToolbarSearchField(
          text: $store.searchText, prompt: showsTransfers ? String(localized: "Search Transfers") : String(localized: "Search Feeds"),
          focusRequest: store.searchFocusRequest
        )
        .frame(width: PanelMetrics.searchFieldWidth)
      }

      // While open, the inspector's header takes the place of its toolbar button. It lives in the
      // toolbar so it lines up with the other controls and keeps them clear of the panel.
      if showsInspectorPanel {
        ToolbarItem(placement: .primaryAction) {
          InspectorToolbarHeader(close: { showsInspector = false })
            .frame(width: PanelMetrics.inspectorHeaderWidth)
        }
        .sharedBackgroundVisibility(.hidden)
      } else {
        ToolbarItem(placement: .primaryAction) {
          Button("Show Inspector", systemImage: "sidebar.trailing") { showsInspector = true }
            .disabled(!showsTransfers)
            .help("Show the inspector")
        }
      }
    }
    .fileImporter(isPresented: $isImporting, allowedContentTypes: [.torrent], allowsMultipleSelection: true) { result in
      if case .success(let urls) = result { store.open(urls) }
    }
    // `initial` covers requests made while the window was closed, such as from the menu bar item.
    .onChange(of: store.isImportingTorrentFile, initial: true) { _, requested in
      if requested {
        isImporting = true
        store.isImportingTorrentFile = false
      }
    }
    .sheet(isPresented: Binding(get: { !hasCompletedOnboarding }, set: { if !$0 { hasCompletedOnboarding = true } })) {
      PermissionsOnboardingView()
    }
    .sheet(item: Binding(get: { store.pendingTorrents.first }, set: { if $0 == nil, !store.pendingTorrents.isEmpty { store.pendingTorrents.removeFirst() } })) { pending in
      AddTorrentSheet(pending: pending)
    }
    .sheet(isPresented: $store.isAddingMagnet) { AddMagnetSheet() }
    .sheet(isPresented: $store.isCreatingTorrent) { CreateTorrentSheet() }
    .sheet(item: Binding(get: { store.labelEditorTarget.map(LabelTarget.init) }, set: { store.labelEditorTarget = $0?.ids })) { target in
      NewLabelSheet(ids: target.ids)
    }
    .confirmationDialog(
      removalTitle, isPresented: Binding(get: { store.removalRequest != nil }, set: { if !$0 { store.removalRequest = nil } }),
      presenting: store.removalRequest
    ) { request in
      if request.deleteData {
        Button("Remove and Delete Data", role: .destructive) { store.remove(request.ids, deleteData: true) }
      } else {
        Button("Remove", role: .destructive) { store.remove(request.ids, deleteData: false) }
        Button("Remove and Delete Data") { store.remove(request.ids, deleteData: true) }
      }
      Button("Cancel", role: .cancel) {}
    } message: { request in
      Text(request.deleteData
        ? "The downloaded files will be moved to the Trash."
        : "Downloaded files stay where they are. You can add the torrent again later.")
    }
    .alert(item: $store.presentedError) { error in
      Alert(title: Text(error.title), message: Text(error.message))
    }
    .onPasteCommand(of: [.url, .fileURL, .plainText]) { _ in store.paste() }
  }

  private var removalTitle: String {
    guard let request = store.removalRequest else { return "" }
    if request.names.count == 1 { return String(localized: "Remove “\(request.names[0])”?") }
    return String(localized: "Remove \(request.names.count) Transfers?")
  }

  private var subtitle: String {
    let stats = store.statistics
    if stats.downloadRate >= 1 || stats.uploadRate >= 1 {
      return "↓ \(Format.rate(stats.downloadRate))   ↑ \(Format.rate(stats.uploadRate))"
    }
    return String(localized: "\(store.visibleTorrents.count) transfers")
  }
}

private struct LabelTarget: Identifiable {
  var ids: [TorrentID]
  var id: String { ids.map(\.rawValue).joined() }
}

/// A floating Liquid Glass panel container shared by the sidebar and inspector.
struct FloatingPanel<Content: View>: View {
  @ViewBuilder var content: Content

  var body: some View {
    content
      .frame(maxHeight: .infinity, alignment: .top)
      .clipShape(PanelMetrics.panelShape)
      .glassEffect(.regular, in: PanelMetrics.panelShape)
  }
}

extension View {
  /// Insets a floating panel from the window's edges and fills the gap around it with the window
  /// canvas, so list content scrolling beneath the glass doesn't show past the panel's border.
  func panelMargins(_ edges: Edge.Set) -> some View {
    padding(edges, PanelMetrics.margin)
      .background {
        Color.canvas
          .overlay {
            PanelMetrics.panelShape
              .padding(edges, PanelMetrics.margin)
              .blendMode(.destinationOut)
          }
          .compositingGroup()
      }
  }
}

extension View {
  /// Styles a panel's source list and places it just below the window controls. Don't clip or
  /// mask the list: that stops its icons from drawing.
  func panelSidebarList() -> some View {
    listStyle(.sidebar)
      .scrollContentBackground(.hidden)
      .contentMargins(.top, 0, for: .scrollContent)
      .listItemTint(.preferred(.accentColor))
      .padding(.top, PanelMetrics.sidebarToolbarZone)
  }
}

/// Clear feedback while torrent files or magnet links are dragged over the window.
private struct DropTargetOverlay: View {
  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: PanelMetrics.cornerRadius)
        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
        .padding(PanelMetrics.margin)
      VStack(spacing: 10) {
        Image(systemName: "tray.and.arrow.down.fill")
          .font(.system(size: 34, weight: .medium))
          .foregroundStyle(.tint)
        Text("Drop to Add Transfers")
          .font(.title3.weight(.semibold))
        Text("Torrent files and magnet links")
          .font(.callout)
          .foregroundStyle(.secondary)
      }
      .padding(.horizontal, 34)
      .padding(.vertical, 26)
      .glassEffect(.regular, in: .rect(cornerRadius: PanelMetrics.cornerRadius))
    }
    .allowsHitTesting(false)
    .accessibilityElement(children: .combine)
  }
}

/// The transfer list, its empty state and the floating bottom bar.
struct TransfersView: View {
  @Environment(TorrentStore.self) private var store

  var body: some View {
    Group {
      if store.hasLoaded, store.torrents.isEmpty {
        EmptyLibraryView()
      } else if store.hasLoaded, store.visibleTorrents.isEmpty {
        if store.searchText.isEmpty {
          ContentUnavailableView(
            "No \(store.sectionTitle)", systemImage: "tray",
            description: Text("Transfers appear here when they match this filter."))
        } else {
          ContentUnavailableView.search(text: store.searchText)
        }
      } else {
        TorrentTable()
      }
    }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      if !store.torrents.isEmpty {
        FloatingBottomBar()
          .padding(.bottom, PanelMetrics.margin)
          .padding(.horizontal, PanelMetrics.margin)
      }
    }
  }
}

struct EmptyLibraryView: View {
  @Environment(TorrentStore.self) private var store

  var body: some View {
    ContentUnavailableView {
      Label {
        Text("No Transfers")
      } icon: {
        VortexGlyph()
          .frame(width: 44, height: 44)
          .foregroundStyle(.tertiary)
      }
    } description: {
      Text("Drag a torrent file or magnet link here, or add one to get started.")
    } actions: {
      GlassEffectContainer(spacing: 10) {
        HStack(spacing: 10) {
          Button("Open Torrent File…", systemImage: "document.badge.plus") { store.isImportingTorrentFile = true }
          Button("Add Magnet Link…", systemImage: "link.badge.plus") { store.isAddingMagnet = true }
        }
        .buttonStyle(.glass)
        .controlSize(.large)
      }
    }
  }
}

/// The session overview capsule, joined by a contextual action capsule while transfers
/// are selected. Both live in one glass container so the actions morph out of the bar.
struct FloatingBottomBar: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Namespace private var glass

  var body: some View {
    GlassEffectContainer(spacing: 10) {
      HStack(spacing: 10) {
        ViewThatFits(in: .horizontal) {
          TransferOverviewBar(density: .full)
          TransferOverviewBar(density: .compact)
          TransferOverviewBar(density: .minimal)
        }
        .glassEffectID("overview", in: glass)

        if !store.selection.isEmpty {
          SelectionActionBar(ids: Array(store.selection))
            .glassEffectID("actions", in: glass)
            .glassEffectTransition(.matchedGeometry)
        }
      }
    }
    .animation(reduceMotion ? nil : .spring(duration: 0.38, bounce: 0.18), value: store.selection.isEmpty)
  }
}

/// A restrained summary of the session that floats above the list on Liquid Glass.
struct TransferOverviewBar: View {
  enum Density { case full, compact, minimal }
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  var density: Density = .full

  var body: some View {
    let stats = store.statistics
    HStack(spacing: 18) {
      OverviewStat(title: "Download", value: Format.rate(stats.downloadRate, idle: Format.zeroRate), symbol: "arrow.down", tint: .download)
      OverviewStat(title: "Upload", value: Format.rate(stats.uploadRate, idle: Format.zeroRate), symbol: "arrow.up", tint: .upload)
      if density != .minimal {
        Divider().frame(height: 22)
        OverviewStat(title: "Active", value: store.activeCount.formatted())
        OverviewStat(title: "Completed", value: store.completedCount.formatted())
      }
      if density == .full {
        Divider().frame(height: 22)
        OverviewStat(title: "Downloaded", value: Format.bytes(stats.sessionDownloaded))
        OverviewStat(title: "Uploaded", value: Format.bytes(stats.sessionUploaded))
      }
      if settings.alternativeSpeedsEnabled {
        Image(systemName: "tortoise.fill")
          .foregroundStyle(.secondary)
          .help("Alternative speed limits are on")
          .accessibilityLabel("Alternative speed limits are on")
      }
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 9)
    .fixedSize()
    .glassEffect(.regular, in: .capsule)
    .help(stats.isListening ? "Listening on port \(stats.listenPort.formatted(.number.grouping(.never))) · \(stats.dhtNodes) DHT nodes" : "Not accepting incoming connections")
  }
}

private struct OverviewStat: View {
  let title: LocalizedStringKey
  let value: String
  var symbol: String?
  var tint: Color = .primary

  var body: some View {
    VStack(alignment: .leading, spacing: 1) {
      HStack(spacing: 3) {
        if let symbol {
          Image(systemName: symbol)
            .font(.caption.weight(.bold))
            .foregroundStyle(tint)
        }
        Text(value)
          .font(.callout.weight(.semibold))
          .monospacedDigit()
          .contentTransition(.numericText())
      }
      Text(title)
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
    .accessibilityElement(children: .combine)
  }
}

/// Quick actions for the selected transfers, in their own floating glass capsule.
private struct SelectionActionBar: View {
  @Environment(TorrentStore.self) private var store
  let ids: [TorrentID]

  var body: some View {
    let chosen = store.torrents.filter { ids.contains($0.id) }
    let canResume = chosen.contains { [.paused, .stopped, .error].contains($0.activity) }
    HStack(spacing: 4) {
      Text(ids.count == 1 ? "1 selected" : "\(ids.count) selected")
        .font(.callout.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.leading, 10)
        .padding(.trailing, 4)
      Group {
        if canResume {
          Button("Resume", systemImage: "play.fill") { store.resume(ids) }
            .help("Resume")
        } else {
          Button("Pause", systemImage: "pause.fill") { store.pause(ids) }
            .help("Pause")
        }
        Button("Show in Finder", systemImage: "folder") { store.revealInFinder(ids) }
          .help("Show in Finder")
        Button("Copy Magnet Link", systemImage: "link") { store.copyMagnetLinks(ids) }
          .help("Copy magnet link")
        Button("Remove", systemImage: "trash", role: .destructive) { store.requestRemoval(ids, deleteData: false) }
          .help("Remove")
      }
      .labelStyle(.iconOnly)
      .buttonStyle(.borderless)
      .controlSize(.large)
      .frame(width: 34, height: 34)
    }
    .padding(.horizontal, 6)
    .padding(.vertical, 5)
    .fixedSize()
    .glassEffect(.regular.interactive(), in: .capsule)
  }
}
