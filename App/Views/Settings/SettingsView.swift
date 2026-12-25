import ServiceManagement
import SwiftUI
import TorrentEngine
import UserNotifications
import WidgetKit

/// The panes in Settings, grouped the way they appear in its sidebar.
enum SettingsPane: String, CaseIterable, Identifiable {
  case general, appearance, notifications, widgets
  case downloads, queue, bandwidth
  case connection, privacy
  case advanced
  case openSource

  static let storageKey = "settingsTab"
  static let app: [SettingsPane] = [.general, .appearance, .notifications, .widgets]
  static let transfers: [SettingsPane] = [.downloads, .queue, .bandwidth]
  static let network: [SettingsPane] = [.connection, .privacy, .advanced]
  static let about: [SettingsPane] = [.openSource]

  var id: String { rawValue }
  var title: String {
    switch self {
    case .general: String(localized: "General")
    case .appearance: String(localized: "Appearance")
    case .notifications: String(localized: "Notifications")
    case .widgets: String(localized: "Widgets")
    case .downloads: String(localized: "Downloads")
    case .queue: String(localized: "Queue")
    case .bandwidth: String(localized: "Bandwidth")
    case .connection: String(localized: "Connection")
    case .privacy: String(localized: "Privacy")
    case .advanced: String(localized: "Advanced")
    case .openSource: String(localized: "Open Source")
    }
  }
  /// Symbols of similar width, so the icons line up in the sidebar.
  var symbol: String {
    switch self {
    case .general: "gearshape"
    case .appearance: "circle.lefthalf.filled"
    case .notifications: "bell"
    case .widgets: "square.grid.2x2"
    case .downloads: "arrow.down.to.line"
    case .queue: "list.number"
    case .bandwidth: "gauge.with.dots.needle.67percent"
    case .connection: "network"
    case .privacy: "hand.raised"
    case .advanced: "slider.horizontal.3"
    case .openSource: "heart"
    }
  }
}

/// Settings, laid out like the main window: a floating Liquid Glass sidebar on the same canvas.
struct SettingsView: View {
  let notifier: CompletionNotifier
  let router: WindowRouter
  @AppStorage(SettingsPane.storageKey) private var pane: SettingsPane = .general

  private static let sidebarWidth: CGFloat = 210
  private static let formWidth: CGFloat = 540

  var body: some View {
    Group {
      switch pane {
      case .general: GeneralSettings(router: router)
      case .appearance: AppearanceSettings()
      case .notifications: NotificationSettings(notifier: notifier)
      case .widgets: WidgetSettings()
      case .downloads: DownloadSettings()
      case .queue: QueueSettings()
      case .bandwidth: BandwidthSettings()
      case .connection: ConnectionSettings()
      case .privacy: PrivacySettings()
      case .advanced: AdvancedSettings()
      case .openSource: OpenSourceSettings()
      }
    }
    .frame(width: Self.formWidth)
    .frame(minHeight: 480, idealHeight: 580, maxHeight: .infinity)
    .safeAreaInset(edge: .leading, spacing: 0) {
      SettingsSidebar(pane: $pane)
        .frame(width: Self.sidebarWidth)
        .panelMargins([.leading, .bottom, .top])
        .ignoresSafeArea(.container, edges: .top)
    }
    .containerBackground(Color.canvas, for: .window)
    .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
    .navigationTitle(pane.title)
    .toolbar {
      // Pushes the pane's title past the sidebar panel, as in the main window.
      ToolbarItem(placement: .navigation) {
        Color.clear
          .frame(width: Self.sidebarWidth - 71, height: 1)
          .accessibilityHidden(true)
      }
      .sharedBackgroundVisibility(.hidden)
    }
  }
}

private struct SettingsSidebar: View {
  @Binding var pane: SettingsPane

  var body: some View {
    FloatingPanel {
      VStack(spacing: 0) {
        List(selection: Binding(get: { pane }, set: { if let new = $0 { pane = new } })) {
          Section("App") { rows(SettingsPane.app) }
          Section("Transfers") { rows(SettingsPane.transfers) }
          Section("Network") { rows(SettingsPane.network) }
          Section("About") { rows(SettingsPane.about) }
        }
        .panelSidebarList()
      }
    }
  }

  private func rows(_ panes: [SettingsPane]) -> some View {
    ForEach(panes) { pane in
      Label(pane.title, systemImage: pane.symbol).tag(pane)
    }
  }
}

private struct SettingsForm<Content: View>: View {
  @ViewBuilder var content: Content
  var body: some View {
    Form { content }
      .formStyle(.grouped)
      .scrollContentBackground(.hidden)
      .cardSections()
  }
}

private struct KilobyteField: View {
  let title: LocalizedStringKey
  @Binding var value: Int

  var body: some View {
    LabeledContent(title) {
      HStack(spacing: 4) {
        TextField(title, value: Binding(get: { value }, set: { value = max($0, 0) }), format: .number)
          .labelsHidden()
          .multilineTextAlignment(.trailing)
          .frame(width: 90)
        Text("KB/s").foregroundStyle(.secondary)
      }
    }
  }
}

private struct GeneralSettings: View {
  let router: WindowRouter
  @Environment(AppSettings.self) private var settings
  // Both can change outside the app, so they're read again whenever it comes forward.
  @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
  @State private var isDefaultApp = false

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection {
        Toggle(
          "Open at login",
          isOn: Binding {
            launchAtLogin
          } set: { enabled in
            if enabled { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
            refresh()
          })
        Toggle("Show options when adding transfers", isOn: $settings.showAddOptions)
        Toggle("Ask before removing transfers", isOn: $settings.confirmRemoval)
      }
      SoftwareUpdateSection()
      CardSection {
        LabeledContent("SwiftTorrent Help") {
          Button("Open Help") { router.showHelp() }
        }
        LabeledContent("Permissions") {
          Button("Review Setup…") {
            // The welcome screen is a sheet on the main window, which may be closed.
            UserDefaults.standard.set(false, forKey: "hasCompletedOnboarding")
            router.showMainWindow()
          }
        }
      } footer: {
        Text("Shows the welcome screen again so you can review notifications, folders and other permissions.")
          .foregroundStyle(.secondary)
      }
      CardSection {
        LabeledContent("Default torrent app") {
          if isDefaultApp {
            Label("SwiftTorrent", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
          } else {
            Button("Make SwiftTorrent the Default") {
              Task {
                await DefaultTorrentApp.makeDefault()
                refresh()
              }
            }
          }
        }
      } footer: {
        Text("Opens .torrent files and magnet links in SwiftTorrent.").foregroundStyle(.secondary)
      }
    }
    .onAppear(perform: refresh)
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
  }

  private func refresh() {
    launchAtLogin = SMAppService.mainApp.status == .enabled
    isDefaultApp = DefaultTorrentApp.isDefault
  }
}

/// The installed version, how updates are handled and a button to look for one now.
private struct SoftwareUpdateSection: View {
  @Environment(UpdateController.self) private var updates

  var body: some View {
    @Bindable var updates = updates
    CardSection {
      Toggle("Automatically check for updates", isOn: $updates.checksAutomatically)
      if updates.installsUpdates {
        Toggle("Automatically download and install updates", isOn: $updates.installsAutomatically)
          .disabled(!updates.checksAutomatically)
      }
      LabeledContent {
        if let update = updates.available {
          Button(update.isReadyToInstall ? "Restart to Update" : "Update…", action: updates.checkForUpdates)
            .buttonStyle(.borderedProminent)
        } else {
          Button("Check for Updates…", action: updates.checkForUpdates)
            .disabled(updates.isChecking)
        }
      } label: {
        if let update = updates.available {
          Text(update.isReadyToInstall
            ? "SwiftTorrent \(update.version) is ready to install" : "SwiftTorrent \(update.version) is available")
        } else {
          Text("SwiftTorrent \(Bundle.main.shortVersion)")
        }
        if let date = updates.lastCheck {
          Text("Last checked \(date, format: .relative(presentation: .named))")
        }
      }
    } header: {
      Text("Software Update")
    } footer: {
      if !updates.installsUpdates {
        Text("New versions are downloaded from SwiftTorrent’s page on GitHub.").foregroundStyle(.secondary)
      } else if updates.installsAutomatically {
        Text("Updates install when you quit SwiftTorrent.").foregroundStyle(.secondary)
      }
    }
  }
}

extension Bundle {
  fileprivate var shortVersion: String { infoDictionary?["CFBundleShortVersionString"] as? String ?? "" }
}

private struct DownloadSettings: View {
  @Environment(AppSettings.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection {
        Picker("When downloading", selection: $settings.asksWhereToSave) {
          Text("Save to the downloads folder").tag(false)
          Text("Ask where to save each download").tag(true)
        }
        .pickerStyle(.radioGroup)
        DestinationPicker(
          title: "Downloads folder",
          folder: Binding(get: { settings.downloadFolder }, set: { settings.downloadFolderPath = $0.path }))
      } footer: {
        Text(
          settings.asksWhereToSave
            ? "You choose a folder each time, starting from this one. Automatic RSS downloads and Shortcuts always save here."
            : "New transfers save here unless you choose another folder when adding them.")
          .foregroundStyle(.secondary)
      }
      CardSection {
        Toggle("Start transfers automatically", isOn: $settings.startAutomatically)
      }
    }
  }
}

private struct ConnectionSettings: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection("Listening Port") {
        LabeledContent("Port") {
          HStack {
            TextField("Port", value: Binding(get: { settings.listenPort }, set: { settings.listenPort = min(max($0, 1024), 65535) }), format: .number.grouping(.never))
              .labelsHidden()
              .frame(width: 80)
            Button("Random") { settings.listenPort = Int.random(in: 49152...65000) }
          }
        }
        Toggle("Pick a random port at launch", isOn: $settings.randomizePort)
        LabeledContent("Status") {
          Label(
            store.statistics.isListening ? "Accepting connections on \(store.statistics.listenPort.formatted(.number.grouping(.never)))" : "Not listening",
            systemImage: store.statistics.isListening ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
          .foregroundStyle(store.statistics.isListening ? .green : .orange)
        }
      }
      CardSection("Connections") {
        Stepper("Maximum connections: \(settings.maxConnections)", value: $settings.maxConnections, in: 20...2000, step: 20)
        Stepper("Per transfer: \(settings.maxConnectionsPerTorrent)", value: $settings.maxConnectionsPerTorrent, in: 5...500, step: 5)
        Stepper("Upload slots per transfer: \(settings.uploadSlots)", value: $settings.uploadSlots, in: 1...50)
      }
      CardSection {
        Picker("Encryption", selection: $settings.encryption) {
          ForEach([EncryptionMode.prefer, .require, .disabled], id: \.self) { Text($0.title).tag($0) }
        }
      } footer: {
        Text("Encrypted connections obscure BitTorrent traffic from network middleboxes. Requiring encryption may reduce available peers.")
          .foregroundStyle(.secondary)
      }
    }
  }
}

private struct BandwidthSettings: View {
  @Environment(AppSettings.self) private var settings

  private let weekdays = Calendar.current.shortWeekdaySymbols

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection("Global Limits") {
        Toggle("Limit download speed", isOn: $settings.downloadLimitEnabled)
        if settings.downloadLimitEnabled { KilobyteField(title: "Download", value: $settings.downloadLimit) }
        Toggle("Limit upload speed", isOn: $settings.uploadLimitEnabled)
        if settings.uploadLimitEnabled { KilobyteField(title: "Upload", value: $settings.uploadLimit) }
      }
      CardSection {
        Toggle("Use alternative speed limits", isOn: $settings.alternativeSpeedsEnabled)
        KilobyteField(title: "Download", value: $settings.alternativeDownloadLimit)
        KilobyteField(title: "Upload", value: $settings.alternativeUploadLimit)
      } header: {
        Label("Alternative Speed Limits", systemImage: "tortoise")
      } footer: {
        Group {
          if settings.alternativeSpeedsFromSchedule {
            Text("On now because of the schedule below.")
          } else {
            Text("Turn these on from the toolbar, the menu bar, Control Center or a widget.")
          }
        }
        .foregroundStyle(.secondary)
      }
      CardSection("Schedule") {
        Toggle("Use alternative limits on a schedule", isOn: $settings.scheduleEnabled)
        if settings.scheduleEnabled {
          DatePicker("From", selection: minutesBinding(\.scheduleStart), displayedComponents: .hourAndMinute)
          DatePicker("To", selection: minutesBinding(\.scheduleEnd), displayedComponents: .hourAndMinute)
          LabeledContent("Days") {
            HStack(spacing: 4) {
              ForEach(1...7, id: \.self) { day in
                Toggle(weekdays[day - 1], isOn: Binding(
                  get: { settings.scheduleDays.contains(day) },
                  set: { if $0 { settings.scheduleDays.insert(day) } else { settings.scheduleDays.remove(day) } }))
                .toggleStyle(.button)
                .controlSize(.small)
              }
            }
          }
        }
      }
    }
  }

  private func minutesBinding(_ keyPath: ReferenceWritableKeyPath<AppSettings, Int>) -> Binding<Date> {
    Binding {
      Calendar.current.startOfDay(for: Date()).addingTimeInterval(TimeInterval(settings[keyPath: keyPath] * 60))
    } set: { date in
      let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
      settings[keyPath: keyPath] = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    }
  }
}

private struct QueueSettings: View {
  @Environment(AppSettings.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection {
        Stepper("Active downloads: \(settings.maxActiveDownloads)", value: $settings.maxActiveDownloads, in: 1...50)
        Stepper("Active seeds: \(settings.maxActiveSeeds)", value: $settings.maxActiveSeeds, in: 1...100)
        Stepper("Active transfers: \(settings.maxActiveTorrents)", value: $settings.maxActiveTorrents, in: 1...150)
      } header: {
        Text("Queue")
      } footer: {
        Text("Transfers beyond these limits wait in the queue. Force Start bypasses the queue.").foregroundStyle(.secondary)
      }
      CardSection("Seeding Goals") {
        Toggle("Stop seeding at ratio", isOn: $settings.ratioLimitEnabled)
        if settings.ratioLimitEnabled {
          LabeledContent("Ratio") {
            TextField("Ratio", value: $settings.ratioLimit, format: .number.precision(.fractionLength(1...2)))
              .labelsHidden()
              .frame(width: 70)
          }
        }
        Toggle("Stop seeding after a time", isOn: $settings.seedTimeLimitEnabled)
        if settings.seedTimeLimitEnabled {
          Stepper("\(settings.seedTimeLimitMinutes / 60) hours", value: $settings.seedTimeLimitMinutes, in: 60...(24 * 60 * 30), step: 60)
        }
      }
    }
  }
}

private struct PrivacySettings: View {
  @Environment(AppSettings.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection {
        Toggle("Distributed Hash Table (DHT)", isOn: $settings.dhtEnabled)
        Toggle("Peer Exchange (PEX)", isOn: $settings.pexEnabled)
        // Discovery also waits for the local network step in setup, so show whether it's really on.
        Toggle(
          "Local Peer Discovery",
          isOn: Binding {
            settings.lpdEnabled && settings.localNetworkRequested
          } set: { enabled in
            settings.lpdEnabled = enabled
            if enabled { settings.localNetworkRequested = true }
          })
      } header: {
        Text("Peer Discovery")
      } footer: {
        Text("These find peers without trackers. They’re always off for private torrents.").foregroundStyle(.secondary)
      }
      CardSection {
        LabeledContent("Peer encryption", value: settings.encryption.title)
      } footer: {
        Text("Your IP address is visible to peers in the swarm and to trackers. SwiftTorrent doesn’t collect analytics or send data anywhere else.")
          .foregroundStyle(.secondary)
      }
    }
  }
}

private struct AppearanceSettings: View {
  @Environment(AppSettings.self) private var settings
  @AppStorage("showsSidebarPanel") private var showsSidebar = true
  @AppStorage("showsInspectorPanel") private var showsInspector = true

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection {
        Picker("Appearance", selection: $settings.appearance) {
          ForEach(AppearancePreference.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
      } footer: {
        Text("SwiftTorrent uses the system’s Liquid Glass materials, which adapt to your wallpaper and accessibility settings.")
          .foregroundStyle(.secondary)
      }
      CardSection("Main Window") {
        Toggle("Show sidebar", isOn: $showsSidebar)
        Toggle("Show inspector", isOn: $showsInspector)
        Toggle("Compact transfer list", isOn: $settings.compactRows)
      }
      CardSection("Menu Bar and Dock") {
        Toggle("Show in menu bar", isOn: $settings.showMenuBarItem)
        if #available(macOS 27.3, *) {
          Toggle("Show a Live Activity while transferring", isOn: $settings.showLiveActivity)
        }
        Toggle("Show progress on the Dock icon", isOn: $settings.showDockProgress)
      }
    }
  }
}

private struct WidgetSettings: View {
  @Environment(AppSettings.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection {
        Toggle("Include recently completed transfers", isOn: $settings.widgetsIncludeCompleted)
        LabeledContent("Shared data") {
          if AppGroup.containerURL != nil {
            Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
          } else {
            Label("Unavailable in this build", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
          }
        }
        Button("Refresh Widgets") {
          WidgetCenter.shared.reloadAllTimelines()
          ControlCenter.shared.reloadAllControls()
        }
      } footer: {
        Text("To add a widget, Control-click the desktop and choose Edit Widgets, then search for SwiftTorrent. Widgets refresh when transfers change and about once a minute while downloading.")
          .foregroundStyle(.secondary)
      }
    }
  }
}

private struct NotificationSettings: View {
  @Environment(AppSettings.self) private var settings
  let notifier: CompletionNotifier
  @State private var status: UNAuthorizationStatus = .notDetermined

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection {
        Toggle("Notify when a download completes", isOn: $settings.notifyOnCompletion)
        Toggle("Play a sound", isOn: $settings.playCompletionSound)
          .disabled(!settings.notifyOnCompletion)
        Toggle("Notify when a transfer stops with an error", isOn: $settings.notifyOnErrors)
      }
      CardSection {
        switch status {
        case .denied:
          LabeledContent("Notifications are off for SwiftTorrent") {
            Button("Open System Settings") {
              if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                NSWorkspace.shared.open(url)
              }
            }
          }
        case .notDetermined, .provisional:
          LabeledContent("Show alerts as banners") {
            Button("Allow Notifications") {
              Task {
                _ = await notifier.requestAuthorization()
                status = await notifier.authorizationStatus
              }
            }
          }
        default:
          Label("Notifications are allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        }
      }
    }
    .task { status = await notifier.authorizationStatus }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      Task { status = await notifier.authorizationStatus }
    }
  }
}

private struct AdvancedSettings: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection {
        Toggle("Announce to every tracker tier", isOn: $settings.announceToAllTiers)
      }
      CardSection("Statistics") {
        LabeledContent("Downloaded (all time)", value: Format.bytes(store.statistics.allTimeDownloaded))
        LabeledContent("Uploaded (all time)", value: Format.bytes(store.statistics.allTimeUploaded))
        LabeledContent("DHT nodes", value: store.statistics.dhtNodes.formatted())
        LabeledContent("Connected peers", value: store.statistics.connectedPeers.formatted())
      }
      CardSection {
        Button("Show Library in Finder") {
          let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "SwiftTorrent")
          NSWorkspace.shared.activateFileViewerSelecting([url])
        }
      }
    }
  }
}

extension EncryptionMode {
  var title: String {
    switch self {
    case .prefer: String(localized: "Prefer Encrypted")
    case .require: String(localized: "Require Encryption")
    case .disabled: String(localized: "Allow Unencrypted Only")
    }
  }
}
