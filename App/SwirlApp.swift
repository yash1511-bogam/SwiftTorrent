import SwiftUI
import TorrentEngine

@main
struct SwirlApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

  var body: some Scene {
    Window("Swirl", id: "main") {
      MainWindow()
        .environment(appDelegate.store)
        .environment(appDelegate.settings)
        .environment(appDelegate.feeds)
        .environment(appDelegate.media)
        .environment(appDelegate.cloud)
        .environment(appDelegate.uploads)
        .environment(appDelegate.updates)
        .captureWindowRouter(appDelegate.router)
    }
    .defaultSize(width: 1180, height: 700)
    .windowToolbarStyle(.unified)
    .commands {
      TransferCommands(
        store: appDelegate.store, settings: appDelegate.settings, router: appDelegate.router, updates: appDelegate.updates)
      #if DEBUG
      DeveloperCommands(dockProgress: appDelegate.dockProgress)
      #endif
    }

    Window("Mini Transfers", id: "mini") {
      MiniTransfersPanel()
        .environment(appDelegate.store)
        .environment(appDelegate.media)
        .environment(appDelegate.cloud)
        .environment(appDelegate.settings)
    }
    .windowStyle(.hiddenTitleBar)
    .windowLevel(.floating)
    .windowResizability(.contentSize)
    .windowBackgroundDragBehavior(.enabled)
    .defaultLaunchBehavior(.suppressed)
    .restorationBehavior(.disabled)
    .defaultPosition(.topTrailing)
    // Window › Mini Transfers is defined in TransferCommands, with its shortcut.
    .commandsRemoved()

    Window("Swirl Help", id: "help") {
      HelpView()
        .groupedWithMainWindow()
    }
    .windowResizability(.contentMinSize)
    .defaultSize(width: 480, height: 640)
    .defaultLaunchBehavior(.suppressed)
    .restorationBehavior(.disabled)
    .commandsRemoved()

    WindowGroup("Player", id: "player", for: StreamRequest.self) { $request in
      if let request {
        PlayerView(request: request)
          .environment(appDelegate.store)
          .environment(appDelegate.media)
        .environment(appDelegate.cloud)
      }
    }
    .defaultSize(width: 960, height: 560)
    .restorationBehavior(.disabled)

    // A regular window rather than a `Settings` scene, which forces the old preferences toolbar.
    // ⌘, and the app menu's Settings item are defined in TransferCommands.
    Window("Settings", id: "settings") {
      SettingsView(notifier: appDelegate.notifier, router: appDelegate.router)
        .environment(appDelegate.store)
        .environment(appDelegate.updates)
        .environment(appDelegate.settings)
        .environment(appDelegate.cloud)
        .groupedWithMainWindow()
    }
    .windowToolbarStyle(.unified)
    .windowResizability(.contentSize)
    .defaultLaunchBehavior(.suppressed)
    .restorationBehavior(.disabled)
    .commandsRemoved()
  }
}

extension View {
  /// Hands the scene's `openWindow` action to AppKit-side controllers.
  func captureWindowRouter(_ router: WindowRouter) -> some View {
    modifier(WindowRouterCapture(router: router))
  }
}

private struct WindowRouterCapture: ViewModifier {
  @Environment(\.openWindow) private var openWindow
  let router: WindowRouter

  func body(content: Content) -> some View {
    content.onAppear {
      router.openWindow = openWindow
    }
  }
}

/// Owns the engine and every app-lifetime integration (Dock, menu bar, notifications,
/// widgets and the command queue used by widgets, controls and Shortcuts).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  let settings: AppSettings
  let store: TorrentStore
  let feeds: FeedStore
  let media: MediaStore
  let cloud: CloudStore
  let uploads = CloudUploads()
  let router = WindowRouter()
  private let windowGroup = WindowGrouping.shared
  let dockProgress = DockProgressController()
  let notifier = CompletionNotifier()
  let updates = UpdateController()
  private let widgets = WidgetBridge()
  private var liveActivity: (any TransferActivityPresenting)?
  private lazy var statusMenu = StatusItemMenu(store: store, settings: settings, router: router, updates: updates)
  private var statusItem: StatusItemController?
  private var commands: CommandObserver?
  private var configurationPush: Task<Void, Never>?
  private var lastUpdate: SessionUpdate?
  private var lastUploads: [TorrentID: Date] = [:]
  private var uploadExpiry: Task<Void, Never>?
  private static let uploadHold: TimeInterval = 10
  private var isTerminating = false
  #if DEBUG
  private var debugAutomation: DebugAutomation?
  #endif

  override init() {
    FolderAccess.restoreAccess()
    let settings = AppSettings()
    // The app was first called SwiftTorrent. Its folder keeps that name, so nobody's transfers and settings are lost.
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appending(path: "SwiftTorrent", directoryHint: .isDirectory)
    let session = TorrentSession(
      configuration: settings.sessionConfiguration, databaseURL: support.appending(path: "Library.sqlite"))
    self.settings = settings
    store = TorrentStore(session: session, settings: settings)
    feeds = FeedStore(store: store, storageURL: support.appending(path: "Feeds.json"))
    cloud = CloudStore(url: support.appending(path: "Cloud.vault"))
    media = MediaStore(settings: settings, cloud: cloud, storageURL: support.appending(path: "Media.json"))
    super.init()
    store.media = media
    store.cloud = cloud
    store.uploads = uploads
  }

  private var launchedAsLoginItem = false

  func applicationWillFinishLaunching(_ notification: Notification) {
    let event = NSAppleEventManager.shared().currentAppleEvent
    launchedAsLoginItem =
      event?.eventID == AEEventID(kAEOpenApplication)
      && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    settings.applyAppearance()
    settings.onEngineSettingsChange = { [weak self] in self?.scheduleConfigurationPush() }

    if #available(macOS 27.3, *) { liveActivity = LiveActivityController() }
    store.onUpdate = { [weak self] update in self?.handle(update) }
    store.onCompletion = { [weak self] id, name in
      guard let self, self.settings.notifyOnCompletion else { return }
      self.notifier.post(
        title: String(localized: "Download Complete"), body: name, id: id, sound: self.settings.playCompletionSound,
        category: CompletionNotifier.completedCategory)
    }
    store.onFailure = { [weak self] id, name, message in
      guard let self, self.settings.notifyOnErrors else { return }
      self.notifier.post(title: String(localized: "“\(name)” Stopped"), body: message, id: id, sound: false)
    }
    media.onChange = { [weak self] in
      guard let self else { return }
      self.refreshStatus(self.lastUpdate ?? SessionUpdate(torrents: [], statistics: SessionStatistics()))
    }
    media.onCompletion = { [weak self] item in
      guard let self, self.settings.notifyOnCompletion else { return }
      self.notifier.post(
        title: String(localized: "Download Complete"), body: item.title, mediaID: item.id, sound: self.settings.playCompletionSound)
    }
    media.onFailure = { [weak self] item, message in
      guard let self, self.settings.notifyOnErrors else { return }
      self.notifier.post(title: String(localized: "“\(item.title)” Stopped"), body: message, mediaID: item.id, sound: false)
    }
    store.start()
    feeds.start()
    media.start()
    updates.start()

    notifier.configure()
    notifier.onOpen = { [weak self] id in
      if let id { self?.store.select(id) }
      self?.router.showMainWindow()
    }
    notifier.onReveal = { [weak self] id in self?.store.revealInFinder([id]) }
    notifier.onOpenMedia = { [weak self] in
      self?.store.sidebarSelection = .media
      self?.router.showMainWindow()
    }
    notifier.onRevealMedia = { [weak self] id in self?.media.reveal(id: id) }
    media.onRevealCloud = { [weak self] location in
      self?.store.show(location)
      self?.router.showMainWindow()
    }

    #if DEBUG
    debugAutomation = DebugAutomation(store: store, settings: settings, router: router)
    #endif
    commands = CommandObserver { [weak self] list in self?.execute(list) }
    commands?.drain()
    updateStatusItem()
    observeMenuBarPreference()
    observeStatusPreferences()

    // Make sure the main window appears on a normal launch. At login, Swirl starts
    // quietly in the menu bar instead.
    if !launchedAsLoginItem {
      Task { @MainActor [weak self] in
        try? await Task.sleep(for: .milliseconds(300))
        guard let self, !self.router.hasMainWindow else { return }
        self.router.showMainWindow()
      }
    }
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    store.open(urls)
    router.showMainWindow()
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    // Keep transferring in the background; the menu bar item and Dock stay available.
    false
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag { router.showMainWindow() }
    return true
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard !isTerminating else { return .terminateLater }
    isTerminating = true
    // Quitting looks instant; saving finishes out of sight.
    for window in NSApp.windows where window.isVisible { window.orderOut(nil) }
    statusItem?.remove()
    statusItem = nil
    widgets.appWillTerminate()
    dockProgress.update(.idle)
    media.shutdown()
    let session = store.session
    Task {
      await liveActivity?.endAll()
      await session.shutdown()
      NSApp.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }

  // MARK: Updates

  private func handle(_ update: SessionUpdate) {
    // The engine decides when the speed schedule starts and ends; mirror that in the preference.
    let isScheduleActive = update.statistics.isScheduleActive
    if isScheduleActive != lastUpdate?.statistics.isScheduleActive ?? false, isScheduleActive || settings.scheduleEnabled {
      settings.scheduleChangedAlternativeSpeeds(to: isScheduleActive)
    }
    lastUpdate = update
    refreshStatus(update)
  }

  /// Updates the Dock, menu bar, Live Activity and widgets.
  private func refreshStatus(_ update: SessionUpdate) {
    let active = activeTransfers(in: update.torrents)
    dockProgress.update(settings.showDockProgress && !active.isEmpty ? .transferring(fraction: active.progress) : .idle)
    statusItem?.update(downloadRate: store.downloadRate, uploadRate: update.statistics.uploadRate)
    liveActivity?.update(active, uploadRate: update.statistics.uploadRate, isEnabled: settings.showLiveActivity)
    widgets.publish(
      update, alternativeSpeeds: settings.alternativeSpeedsEnabled, includeCompleted: settings.widgetsIncludeCompleted)
  }

  /// What's transferring now. Uploads come and go as peers ask for pieces, so one that just went
  /// quiet still counts for a few seconds, which keeps the icons from flickering.
  private func activeTransfers(in torrents: [TorrentSnapshot]) -> ActiveTransfers {
    let now = Date.now
    for torrent in torrents where ActiveTransfers.isUploading(torrent) { lastUploads[torrent.id] = now }
    lastUploads = lastUploads.filter { now.timeIntervalSince($0.value) < Self.uploadHold }
    uploadExpiry?.cancel()
    uploadExpiry = nil
    if let next = lastUploads.values.min() {
      // The engine doesn't publish when nothing changes, so look again once the hold has passed.
      let delay = max(Self.uploadHold - now.timeIntervalSince(next), 0) + 0.1
      uploadExpiry = Task { [weak self] in
        try? await Task.sleep(for: .seconds(delay))
        guard !Task.isCancelled, let self, let update = self.lastUpdate else { return }
        self.refreshStatus(update)
      }
    }
    return ActiveTransfers(torrents, recentUploads: Set(lastUploads.keys), others: media.activeItems)
  }

  /// Coalesces rapid preference changes (typing in a field) into one engine update.
  private func scheduleConfigurationPush() {
    configurationPush?.cancel()
    let session = store.session
    configurationPush = Task { [settings] in
      try? await Task.sleep(for: .milliseconds(400))
      guard !Task.isCancelled else { return }
      await session.updateConfiguration(settings.sessionConfiguration)
    }
  }

  private func execute(_ list: [SharedCommand]) {
    for command in list {
      switch command {
      case .pauseAll: store.pauseAll()
      case .resumeAll: store.resumeAll()
      case .setAlternativeSpeeds(let enabled): settings.alternativeSpeedsEnabled = enabled
      case .toggleAlternativeSpeeds: settings.alternativeSpeedsEnabled.toggle()
      case .pause(let id): store.pause([TorrentID(rawValue: id)])
      case .resume(let id): store.resume([TorrentID(rawValue: id)])
      case .addMagnet(let link):
        // From Shortcuts, where nobody may be there to answer a question.
        var options = AddTorrentOptions()
        options.save(to: settings.downloadLocation)
        store.addMagnet(link, options: options)
      case .open(let id):
        if let id { store.select(TorrentID(rawValue: id)) }
        router.showMainWindow()
      }
    }
  }

  /// Applies these preferences right away; when nothing is transferring, the next engine update
  /// could be a long time coming.
  private func observeStatusPreferences() {
    withObservationTracking {
      _ = settings.showDockProgress
      _ = settings.showLiveActivity
      _ = settings.widgetsIncludeCompleted
      _ = settings.alternativeSpeedsEnabled
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self else { return }
        if let update = self.lastUpdate { self.refreshStatus(update) }
        self.observeStatusPreferences()
      }
    }
  }

  // MARK: Menu bar

  private func updateStatusItem() {
    if settings.showMenuBarItem, statusItem == nil {
      let view = MenuBarPopoverView(router: router, close: { [weak self] in self?.statusItem?.closePopover() })
        .environment(store)
        .environment(settings)
        .environment(media)
        .environment(cloud)
      statusItem = StatusItemController(content: view, menu: { [statusMenu] in statusMenu.makeMenu() })
      statusItem?.update(downloadRate: store.downloadRate, uploadRate: store.statistics.uploadRate)
    } else if !settings.showMenuBarItem, let item = statusItem {
      item.remove()
      statusItem = nil
    }
  }

  private func observeMenuBarPreference() {
    withObservationTracking {
      _ = settings.showMenuBarItem
      _ = settings.alternativeSpeedsEnabled
    } onChange: { [weak self] in
      Task { @MainActor in
        self?.updateStatusItem()
        self?.observeMenuBarPreference()
      }
    }
  }
}
