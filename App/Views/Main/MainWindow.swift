import SwiftUI
import TorrentEngine
import UniformTypeIdentifiers

extension UTType {
  static let torrent = UTType(importedAs: "org.bittorrent.torrent", conformingTo: .data)
}

/// Shared spacing and shape values for floating panels.
enum PanelMetrics {
  /// Between a panel and the window's edges. The positions below follow it.
  static let margin: CGFloat = 6
  /// Between the bar that floats over the list and the window's edges.
  static let barMargin: CGFloat = 10
  static let cornerRadius: CGFloat = 22
  /// Panels follow the window's corners, inset by `margin`, so the gap between them stays even.
  static var panelShape: ConcentricRectangle { ConcentricRectangle(corners: .concentric(minimum: 12), isUniform: true) }
  static let sidebarWidth: CGFloat = 236
  static let inspectorWidth: CGFloat = 344
  /// Height of the toolbar row that panels extend beneath (traffic lights, panel toggles).
  static let toolbarZone: CGFloat = 52 - margin
  /// Where sidebar lists start: right below the window controls. They add their own space above
  /// the first header, so starting at `toolbarZone` would leave a gap.
  static let sidebarToolbarZone: CGFloat = 36 - margin
  /// While the sidebar is open its toolbar button is this wide: it sits at the panel's right edge
  /// and pushes the window title past the panel, in line with the list.
  static let sidebarButtonWidth: CGFloat = 158 + margin
  /// From the button's right edge to the end of that space.
  static let sidebarButtonTrailing: CGFloat = 26
  /// The inspector's title and close button fill the toolbar directly above the panel, plus a
  /// gap that keeps the neighbouring controls clear of it.
  static let inspectorHeaderWidth: CGFloat = inspectorWidth + margin + 2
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
  static let spring = Spring(duration: 0.42, bounce: 0.12)
  static var animation: Animation { .spring(spring) }
}

/// The main window: the native toolbar on top, and below it the transfer list flanked by two
/// floating Liquid Glass panels (sources on the left, the inspector on the right).
struct MainWindow: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Environment(MediaStore.self) private var media
  @Environment(CloudStore.self) private var cloud
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @AppStorage("showsSidebarPanel") private var showsSidebar = true
  @AppStorage("showsInspectorPanel") private var showsInspector = true
  @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
  @State private var isImporting = false
  @State private var isDropTargeted = false

  private var showsTransfers: Bool { store.sidebarSelection?.isTransferList != false }
  private var isShowingCloud: Bool {
    switch store.sidebarSelection {
    case .cloud, .cloudAccount: true
    default: false
    }
  }
  private var showsInspectorPanel: Bool { showsInspector && showsTransfers }
  private var panelAnimation: Animation { reduceMotion ? .easeInOut(duration: 0.15) : PanelMetrics.animation }

  var body: some View {
    @Bindable var store = store
    @Bindable var settings = settings
    Group {
      if showsTransfers {
        TransfersView()
      } else if store.sidebarSelection == .media {
        MediaView()
      } else if case .cloudAccount(let id) = store.sidebarSelection, let account = cloud.account(id) {
        CloudBrowser(account: account).id(id)
      } else if isShowingCloud {
        CloudView()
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
        SidebarToolbarButton(isOpen: showsSidebar) { showsSidebar.toggle() }
      }
      .sharedBackgroundVisibility(.hidden)

      // Two buttons rather than a menu with a primary action: that becomes a small segmented control,
      // whose highlight covers most of its background.
      ToolbarItemGroup(placement: .primaryAction) {
        Button {
          if store.sidebarSelection == .media { store.downloadMedia() } else { isImporting = true }
        } label: {
          Label("Add Transfer", systemImage: "plus")
        }
        .help(store.sidebarSelection == .media ? "Download video or audio from a link" : "Add a torrent file or magnet link")
        Menu {
          Button("Open Torrent File…", systemImage: "document.badge.plus") { isImporting = true }
          Button("Add Magnet Link…", systemImage: "link.badge.plus") { store.isAddingMagnet = true }
          Button("Download Video or Audio…", systemImage: "play.rectangle.on.rectangle") { store.downloadMedia() }
          Divider()
          Button("Create Torrent…", systemImage: "square.and.arrow.up") { store.isCreatingTorrent = true }
        } label: {
          Label("More Ways to Add", systemImage: "chevron.down")
            .imageScale(.small)
        }
        .menuIndicator(.hidden)
        .help("More ways to add transfers")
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
          // Only coloured while it's on. Any colour of its own would stop it dimming with the other buttons.
          if settings.alternativeSpeedsEnabled {
            Label("Alternative Speed Limits", systemImage: "tortoise.fill").foregroundStyle(.tint)
          } else {
            Label("Alternative Speed Limits", systemImage: "tortoise")
          }
        }
        .accessibilityValue(settings.alternativeSpeedsEnabled ? "On" : "Off")
        .accessibilityAddTraits(settings.alternativeSpeedsEnabled ? .isSelected : [])
        .help(settings.alternativeSpeedsEnabled ? "Alternative speed limits are on — click to turn off" : "Turn on alternative speed limits")
      }

      ToolbarItem(placement: .primaryAction) {
        ToolbarSearchField(
          text: $store.searchText, prompt: searchPrompt,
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
    .sheet(isPresented: Binding(get: { !hasCompletedOnboarding && !FirstLaunchIntro.shared.isShowing }, set: { if !$0 { hasCompletedOnboarding = true } })) {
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
      if store.isInCloud(request.ids) {
        Button("Remove", role: .destructive) { store.remove(request.ids, deleteData: true) }
      } else if request.deleteData {
        Button("Remove and Delete Data", role: .destructive) { store.remove(request.ids, deleteData: true) }
      } else {
        Button("Remove", role: .destructive) { store.remove(request.ids, deleteData: false) }
        Button("Remove and Delete Data") { store.remove(request.ids, deleteData: true) }
      }
      Button("Cancel", role: .cancel) {}
    } message: { request in
      Text(store.isInCloud(request.ids)
        ? "Finished files stay in your cloud storage. An unfinished one is removed from it."
        : request.deleteData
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

  private var searchPrompt: String {
    if showsTransfers { return String(localized: "Search Transfers") }
    return store.sidebarSelection == .media || isShowingCloud ? String(localized: "Search") : String(localized: "Search Feeds")
  }

  private var subtitle: String {
    // Nothing to count yet. Working it out anyway would hold up the window at launch.
    guard store.hasLoaded else { return "" }
    let download = store.downloadRate
    let upload = store.statistics.uploadRate
    if download >= 1 || upload >= 1 { return "↓ \(Format.rate(download))   ↑ \(Format.rate(upload))" }
    if store.sidebarSelection == .media { return String(localized: "\(media.items.count) items") }
    if isShowingCloud { return "" }
    return String(localized: "\(store.visibleTorrents.count) transfers")
  }
}

/// Shows or hides the sidebar. Closed, it's a toolbar button next to the window controls. Open, it's
/// at the panel's right edge, directly on its glass. It slides between the two with the panel: one
/// view changing size moves smoothly, which separate toolbar items don't.
///
/// A button rather than a toggle: toolbar toggles can re-fire their binding when the window builds
/// its toolbar, silently flipping the setting.
private struct SidebarToolbarButton: View {
  let isOpen: Bool
  let action: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// 0 while closed, 1 while open, and in between while it slides.
  @State private var position: CGFloat?
  private static let size: CGFloat = 36

  var body: some View {
    let position = position ?? (isOpen ? 1 : 0)
    Button(isOpen ? "Hide Sidebar" : "Show Sidebar", systemImage: "sidebar.leading", action: action)
      .labelStyle(.iconOnly)
      .buttonStyle(.plain)
      .imageScale(.large)
      .frame(width: Self.size, height: Self.size)
      .contentShape(.circle)
      .glassEffect(isOpen ? .identity : .regular.interactive(), in: .circle)
      .padding(.trailing, max(PanelMetrics.sidebarButtonTrailing * position, 0))
      .frame(width: max(Self.size + (PanelMetrics.sidebarButtonWidth - Self.size) * position, Self.size), alignment: .trailing)
      .help(isOpen ? "Hide the sidebar" : "Show the sidebar")
      .task(id: isOpen) { await slide(to: isOpen ? 1 : 0) }
  }

  /// Follows the panel's spring one frame at a time. The toolbar sizes its items by their final width
  /// and would skip an ordinary animation, moving the button and the window title in one jump.
  private func slide(to target: CGFloat) async {
    guard let start = position, start != target, !reduceMotion else {
      position = target
      return
    }
    let spring = PanelMetrics.spring
    let began = ContinuousClock.now
    while !Task.isCancelled {
      let elapsed = (ContinuousClock.now - began) / .seconds(1)
      guard elapsed < spring.settlingDuration else { break }
      position = start + spring.value(target: target - start, time: elapsed)
      try? await Task.sleep(for: .milliseconds(8))
    }
    if !Task.isCancelled { position = target }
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
      .raisedGlass(in: PanelMetrics.panelShape)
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
          .padding(.bottom, PanelMetrics.barMargin)
          .padding(.horizontal, PanelMetrics.barMargin)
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
        LayeredArrow(size: 64)
          // Where the first launch's animation ends.
          .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { FirstLaunchIntro.shared.arrowFrame = $0 }
      }
    } description: {
      Text("Drag a torrent file or magnet link here, or add one to get started.")
    } actions: {
      GlassEffectContainer(spacing: 10) {
        HStack(spacing: 10) {
          Button("Open Torrent File…", systemImage: "document.badge.plus") { store.isImportingTorrentFile = true }
          Button("Add Magnet Link…", systemImage: "link.badge.plus") { store.isAddingMagnet = true }
          Button("Download Video or Audio…", systemImage: "play.rectangle.on.rectangle") { store.downloadMedia() }
        }
        .buttonStyle(.glass)
        .controlSize(.large)
        .fixedSize()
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
      OverviewStat(title: "Download", value: Format.rate(store.downloadRate, idle: Format.zeroRate), symbol: "arrow.down", tint: .download)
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
    .raisedGlass(in: .capsule)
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
        RevealButton(ids: ids)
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
    .raisedGlass(in: .capsule, isInteractive: true)
  }
}
