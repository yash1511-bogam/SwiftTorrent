import SwiftUI
import TorrentEngine

@main
struct SwiftTorrentApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

  var body: some Scene {
    Window("SwiftTorrent", id: "main") {
      MainWindow()
        .environment(appDelegate.store)
        .environment(appDelegate.settings)
        .environment(appDelegate.feeds)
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

    Window("SwiftTorrent Help", id: "help") {
      HelpView()
    }
    .windowResizability(.contentMinSize)
    .defaultSize(width: 480, height: 640)
    .defaultLaunchBehavior(.suppressed)
    .restorationBehavior(.disabled)
    .commandsRemoved()

    WindowGroup("Player", id: "player", for: StreamRequest.self) { $request in
      if let request {
        StreamPlayerView(request: request)
          .environment(appDelegate.store)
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
  let router = WindowRouter()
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
  private var isTerminating = false
  #if DEBUG
  private var debugAutomation: DebugAutomation?
  #endif

  override init() {
    FolderAccess.restoreAccess()
    let settings = AppSettings()
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appending(path: "SwiftTorrent", directoryHint: .isDirectory)
    let session = TorrentSession(
      configuration: settings.sessionConfiguration, databaseURL: support.appending(path: "Library.sqlite"))
    self.settings = settings
    store = TorrentStore(session: session, settings: settings)
    feeds = FeedStore(store: store, storageURL: support.appending(path: "Feeds.json"))
    super.init()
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
    store.start()
    feeds.start()
    updates.start()

    notifier.configure()
    notifier.onOpen = { [weak self] id in
      if let id { self?.store.select(id) }
      self?.router.showMainWindow()
    }
    notifier.onReveal = { [weak self] id in self?.store.revealInFinder([id]) }

    #if DEBUG
    debugAutomation = DebugAutomation(store: store, settings: settings, router: router)
    #endif
    commands = CommandObserver { [weak self] list in self?.execute(list) }
    commands?.drain()
    updateStatusItem()
    observeMenuBarPreference()
    observeStatusPreferences()

    // Make sure the main window appears on a normal launch. At login, SwiftTorrent starts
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
    widgets.appWillTerminate()
    dockProgress.update(.idle)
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
    if settings.showDockProgress {
      let downloading = update.torrents.filter { $0.activity == .downloading || $0.activity == .fetchingMetadata }
      if downloading.isEmpty {
        dockProgress.update(update.statistics.uploadRate >= 1024 ? .uploading : .idle)
      } else if let progress = store.overallDownloadProgress {
        dockProgress.update(.downloading(fraction: progress))
      } else {
        dockProgress.update(.preparing)
      }
    } else {
      dockProgress.update(.idle)
    }
    statusItem?.update(downloadRate: update.statistics.downloadRate, uploadRate: update.statistics.uploadRate)
    liveActivity?.update(update.torrents, statistics: update.statistics, isEnabled: settings.showLiveActivity)
    widgets.publish(
      update, alternativeSpeeds: settings.alternativeSpeedsEnabled, includeCompleted: settings.widgetsIncludeCompleted)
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
      case .addMagnet(let link): store.addMagnet(link)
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
      statusItem = StatusItemController(content: view, menu: { [statusMenu] in statusMenu.makeMenu() })
      statusItem?.update(downloadRate: store.statistics.downloadRate, uploadRate: store.statistics.uploadRate)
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
