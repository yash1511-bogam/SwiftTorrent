import ServiceManagement
import SwiftUI
import UserNotifications

/// Shown once on first launch: explains each permission SwiftTorrent can use and lets the
/// person grant it in context. Everything here can be changed later in Settings.
struct PermissionsOnboardingView: View {
  @Environment(AppSettings.self) private var settings
  @Environment(\.dismiss) private var dismiss
  @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false

  @State private var notificationStatus: UNAuthorizationStatus = .notDetermined
  @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
  @State private var isDefaultApp = false

  var body: some View {
    @Bindable var settings = settings
    VStack(spacing: 0) {
      VStack(spacing: 10) {
        Image(nsImage: NSApp.applicationIconImage)
          .resizable()
          .frame(width: 84, height: 84)
          .accessibilityHidden(true)
        Text("Welcome to SwiftTorrent")
          .font(.title.weight(.semibold))
        Text("Choose what SwiftTorrent can do. You can change any of these later in Settings.")
          .font(.callout)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }
      .padding(.top, 30)
      .padding(.horizontal, 40)
      .padding(.bottom, 20)

      ScrollView {
        VStack(spacing: 10) {
          PermissionRow(
            symbol: "bell.badge.fill", tint: .red, title: "Notifications",
            detail: "Know when a download finishes or needs attention."
          ) {
            switch notificationStatus {
            case .authorized, .provisional, .ephemeral:
              GrantedBadge()
            case .denied:
              Button("Open Settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                  NSWorkspace.shared.open(url)
                }
              }
            default:
              Button("Allow") {
                Task {
                  _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
                  await refreshNotificationStatus()
                }
              }
              .buttonStyle(.glassProminent)
            }
          }

          PermissionRow(
            symbol: "folder.fill", tint: .blue, title: "Download Location",
            detail: "Saving to \(FileManager.default.displayName(atPath: settings.downloadFolderPath)). Choose another folder to give SwiftTorrent access to it."
          ) {
            Button("Choose…") {
              let panel = NSOpenPanel()
              panel.canChooseDirectories = true
              panel.canChooseFiles = false
              panel.canCreateDirectories = true
              panel.directoryURL = settings.downloadFolder
              panel.prompt = String(localized: "Choose")
              if panel.runModal() == .OK, let url = panel.url {
                FolderAccess.remember(url)
                settings.downloadFolderPath = url.path
              }
            }
          }

          PermissionRow(
            symbol: "network", tint: .teal, title: "Local Network",
            detail: "Find peers on your network for faster transfers. macOS will ask for permission."
          ) {
            if settings.localNetworkRequested {
              GrantedBadge(title: "Requested")
            } else {
              Button("Allow") { settings.localNetworkRequested = true }
                .buttonStyle(.glassProminent)
            }
          }

          PermissionRow(
            symbol: "link", tint: .indigo, title: "Default Torrent App",
            detail: "Open .torrent files and magnet links in SwiftTorrent."
          ) {
            if isDefaultApp {
              GrantedBadge()
            } else {
              Button("Make Default") {
                Task {
                  await DefaultTorrentApp.makeDefault()
                  isDefaultApp = DefaultTorrentApp.isDefault
                }
              }
            }
          }

          PermissionRow(
            symbol: "power", tint: .green, title: "Open at Login",
            detail: "Keep seeding and finish downloads without opening SwiftTorrent yourself."
          ) {
            Toggle("Open at Login", isOn: $launchAtLogin)
              .labelsHidden()
              .toggleStyle(.switch)
          }

          PermissionRow(
            symbol: "menubar.rectangle", tint: .gray, title: "Menu Bar",
            detail: "Check speeds and control transfers from an icon in the menu bar."
          ) {
            Toggle("Show in Menu Bar", isOn: $settings.showMenuBarItem)
              .labelsHidden()
              .toggleStyle(.switch)
          }
        }
        .padding(.horizontal, 28)
      }
      .scrollBounceBehavior(.basedOnSize)

      HStack {
        Text("SwiftTorrent never collects analytics.")
          .font(.caption)
          .foregroundStyle(.secondary)
        Spacer()
        Button("Continue") { finish() }
          .buttonStyle(.glassProminent)
          .controlSize(.large)
          .keyboardShortcut(.defaultAction)
      }
      .padding(.horizontal, 28)
      .padding(.vertical, 20)
    }
    .frame(width: 580, height: 640)
    .interactiveDismissDisabled()
    .task {
      await refreshNotificationStatus()
      isDefaultApp = DefaultTorrentApp.isDefault
    }
    .onChange(of: launchAtLogin) { _, enabled in
      do {
        if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
      } catch {
        launchAtLogin = SMAppService.mainApp.status == .enabled
      }
    }
  }

  private func refreshNotificationStatus() async {
    notificationStatus = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
  }

  private func finish() {
    // Peers on the local network are part of normal operation; macOS asks for permission
    // the first time SwiftTorrent reaches them.
    if !settings.localNetworkRequested { settings.localNetworkRequested = true }
    hasCompletedOnboarding = true
    dismiss()
  }
}

/// One permission: an icon in a tinted rounded square, an explanation and its control.
private struct PermissionRow<Control: View>: View {
  let symbol: String
  let tint: Color
  let title: LocalizedStringKey
  let detail: LocalizedStringKey
  @ViewBuilder var control: Control

  var body: some View {
    HStack(spacing: 14) {
      Image(systemName: symbol)
        .font(.system(size: 17, weight: .semibold))
        .foregroundStyle(.white)
        .frame(width: 34, height: 34)
        .background(tint.gradient, in: .rect(cornerRadius: 8))
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.headline)
        Text(detail)
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 12)
      control
        .controlSize(.regular)
    }
    .padding(14)
    .background(.background.secondary, in: .rect(cornerRadius: 14))
    .accessibilityElement(children: .contain)
  }
}

private struct GrantedBadge: View {
  var title: LocalizedStringKey = "Allowed"

  var body: some View {
    Label(title, systemImage: "checkmark.circle.fill")
      .font(.callout.weight(.medium))
      .foregroundStyle(.green)
  }
}
