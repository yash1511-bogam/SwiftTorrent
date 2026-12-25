import AppIntents
import Foundation
import TorrentEngine

/// A transfer, as Shortcuts and Siri see it.
struct TransferEntity: AppEntity {
  static let typeDisplayRepresentation: TypeDisplayRepresentation = "Transfer"
  static let defaultQuery = TransferQuery()

  var id: String
  var name: String
  var progress: Double
  var isPaused: Bool

  var displayRepresentation: DisplayRepresentation {
    DisplayRepresentation(
      title: "\(name)", subtitle: isPaused ? "\(Format.percent(progress)) · Paused" : "\(Format.percent(progress))",
      image: .init(systemName: isPaused ? "pause.circle" : "arrow.down.circle"))
  }

  init(_ transfer: SharedTransferState.Transfer) {
    id = transfer.id
    name = transfer.name
    progress = transfer.progress
    isPaused = transfer.isPaused
  }
}

struct TransferQuery: EntityStringQuery {
  private var all: [TransferEntity] {
    guard let state = SharedTransferState.read() else { return [] }
    var seen = Set<String>()
    return (state.transfers + state.recentlyCompleted).filter { seen.insert($0.id).inserted }.map(TransferEntity.init)
  }

  func entities(for identifiers: [String]) async throws -> [TransferEntity] {
    all.filter { identifiers.contains($0.id) }
  }

  func entities(matching string: String) async throws -> [TransferEntity] {
    all.filter { $0.name.localizedStandardContains(string) }
  }

  func suggestedEntities() async throws -> [TransferEntity] { all }
}

struct PauseTransferShortcut: AppIntent {
  static let title: LocalizedStringResource = "Pause a Transfer"
  static let description = IntentDescription("Pauses one transfer.")

  @Parameter(title: "Transfer")
  var transfer: TransferEntity

  func perform() async throws -> some IntentResult & ProvidesDialog {
    SharedCommands.send(.pause(transfer.id))
    return .result(dialog: "Paused \(transfer.name).")
  }
}

struct ResumeTransferShortcut: AppIntent {
  static let title: LocalizedStringResource = "Resume a Transfer"
  static let description = IntentDescription("Resumes one transfer.")

  @Parameter(title: "Transfer")
  var transfer: TransferEntity

  func perform() async throws -> some IntentResult & ProvidesDialog {
    SharedCommands.send(.resume(transfer.id))
    return .result(dialog: "Resumed \(transfer.name).")
  }
}

struct ToggleAlternativeSpeedsIntent: AppIntent {
  static let title: LocalizedStringResource = "Toggle Alternative Speed Limits"
  static let description = IntentDescription("Switches SwiftTorrent between normal and alternative speed limits.")

  func perform() async throws -> some IntentResult & ProvidesDialog {
    let enabled = !(SharedTransferState.read()?.alternativeSpeeds ?? false)
    SharedCommands.send(.setAlternativeSpeeds(enabled))
    return .result(dialog: enabled ? "Alternative speed limits are on." : "Alternative speed limits are off.")
  }
}

struct AddMagnetLinkIntent: AppIntent {
  static let title: LocalizedStringResource = "Add Magnet Link"
  static let description = IntentDescription("Starts downloading a magnet link in SwiftTorrent.")

  @Parameter(title: "Magnet Link", requestValueDialog: "Which magnet link should SwiftTorrent download?")
  var link: String

  func perform() async throws -> some IntentResult & ProvidesDialog {
    guard let magnet = try? MagnetLink(link) else {
      return .result(dialog: "That isn’t a valid magnet link.")
    }
    SharedCommands.send(.addMagnet(magnet.uri))
    guard let name = magnet.displayName else { return .result(dialog: "Added the magnet link to SwiftTorrent.") }
    return .result(dialog: "Added \(name) to SwiftTorrent.")
  }
}

struct TransferStatusIntent: AppIntent {
  static let title: LocalizedStringResource = "Get Transfer Status"
  static let description = IntentDescription("Tells you what SwiftTorrent is downloading and how fast.")

  func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
    guard let state = SharedTransferState.read(), state.appIsRunning else {
      return .result(value: String(localized: "Not running"), dialog: "SwiftTorrent isn’t running.")
    }
    let summary: String
    if state.downloadingCount == 0 {
      summary = String(localized: "Nothing is downloading. \(state.seedingCount) transfers are seeding.")
    } else {
      let down = Format.rate(state.downloadRate, idle: Format.zeroRate)
      let up = Format.rate(state.uploadRate, idle: Format.zeroRate)
      summary = String(localized: "\(state.downloadingCount) downloading at \(down), uploading at \(up).")
    }
    return .result(value: summary, dialog: "\(summary)")
  }
}

struct SwiftTorrentShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: TransferStatusIntent(),
      phrases: ["What’s downloading in \(.applicationName)", "Get \(.applicationName) status"],
      shortTitle: "Transfer Status", systemImageName: "arrow.down.circle")
    AppShortcut(
      intent: PauseAllTransfersIntent(),
      phrases: ["Pause all transfers in \(.applicationName)", "Pause \(.applicationName)"],
      shortTitle: "Pause All", systemImageName: "pause.fill")
    AppShortcut(
      intent: ResumeAllTransfersIntent(),
      phrases: ["Resume all transfers in \(.applicationName)", "Resume \(.applicationName)"],
      shortTitle: "Resume All", systemImageName: "play.fill")
    AppShortcut(
      intent: ToggleAlternativeSpeedsIntent(),
      phrases: ["Toggle alternative speed limits in \(.applicationName)", "Slow down \(.applicationName)"],
      shortTitle: "Alternative Speeds", systemImageName: "tortoise")
    AppShortcut(
      intent: AddMagnetLinkIntent(),
      phrases: ["Add a magnet link to \(.applicationName)"],
      shortTitle: "Add Magnet Link", systemImageName: "link.badge.plus")
  }
}
