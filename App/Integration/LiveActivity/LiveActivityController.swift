import ActivityKit
import AppKit
import OSLog
import TorrentEngine

/// Shows transfer progress as a Live Activity, where the system supports it.
@MainActor
protocol TransferActivityPresenting: AnyObject {
  func update(_ active: ActiveTransfers, uploadRate: Double, isEnabled: Bool)
  func endAll() async
}

/// Drives the native Live Activity in the menu bar (or the Dynamic Island on Macs that have one).
///
/// macOS only lets the frontmost app start an activity, though it can be updated from the
/// background. Session updates arrive every second while transfers are active, so a transfer that
/// starts in the background gets its activity the next time SwiftTorrent comes forward.
@available(macOS 27.3, *)
@MainActor
final class LiveActivityController: TransferActivityPresenting {
  private typealias TransferActivity = Activity<TransferActivityAttributes>
  private static let logger = Logger(subsystem: "app.bitrig.swifttorrent", category: "LiveActivity")
  private static let updateInterval: TimeInterval = 3
  /// If the app stops updating (for example after a crash), the activity says it's out of date.
  nonisolated private static let staleInterval: TimeInterval = 60

  private var activity: TransferActivity?
  private var lastState: TransferActivityAttributes.ContentState?
  private var lastUpdate = Date.distantPast
  /// Set when the person hides the activity or the system refuses it, until these transfers end.
  private var isSuppressed = false

  init() {
    // Activities outlive the process, so clear any left behind by a crash or force quit.
    let orphans = Set(TransferActivity.activities.map(\.id))
    Task { await Self.end(orphans) }
  }

  func update(_ active: ActiveTransfers, uploadRate: Double, isEnabled: Bool) {
    guard isEnabled, !active.isEmpty else {
      isSuppressed = false
      end()
      return
    }
    if let activity, activity.activityState == .dismissed || activity.activityState == .ended {
      self.activity = nil
      isSuppressed = true
    }
    guard !isSuppressed else { return }

    let state = Self.state(for: active, uploadRate: uploadRate)
    if let activity {
      guard state != lastState, Date.now.timeIntervalSince(lastUpdate) >= Self.updateInterval else { return }
      remember(state)
      let id = activity.id
      Task { await Self.update(id, to: state) }
    } else if NSApp.isActive, ActivityAuthorizationInfo().areActivitiesEnabled {
      do {
        activity = try TransferActivity.request(attributes: TransferActivityAttributes(), content: Self.content(state))
        remember(state)
      } catch {
        isSuppressed = true
        Self.logger.error("Couldn’t start the Live Activity: \(error)")
      }
    }
  }

  func endAll() async {
    activity = nil
    await Self.end(Set(TransferActivity.activities.map(\.id)))
  }

  private func end() {
    guard let activity else { return }
    self.activity = nil
    lastState = nil
    let id = activity.id
    Task { await Self.end([id]) }
  }

  // `Activity` isn't Sendable, so asynchronous work looks activities up by their identifier.

  nonisolated private static func update(_ id: String, to state: TransferActivityAttributes.ContentState) async {
    for activity in TransferActivity.activities where activity.id == id { await activity.update(content(state)) }
  }

  nonisolated private static func end(_ ids: Set<String>) async {
    for activity in TransferActivity.activities where ids.contains(activity.id) {
      await activity.end(nil, dismissalPolicy: .immediate)
    }
  }

  private func remember(_ state: TransferActivityAttributes.ContentState) {
    lastState = state
    lastUpdate = .now
  }

  nonisolated private static func content(
    _ state: TransferActivityAttributes.ContentState
  ) -> ActivityContent<TransferActivityAttributes.ContentState> {
    ActivityContent(state: state, staleDate: .now + staleInterval)
  }

  private static func state(for active: ActiveTransfers, uploadRate: Double) -> TransferActivityAttributes.ContentState {
    let count = active.items.count
    let title =
      if count == 1 { shortened(active.items[0].name, bytes: 240) }
      else if active.items.allSatisfy({ $0.direction == .download }) { String(localized: "\(count) downloads") }
      else { String(localized: "\(count) transfers") }
    return TransferActivityAttributes.ContentState(
      title: title, isUploading: !active.isDownloading, progress: active.progress,
      items: active.items.prefix(visibleItems).map {
        .init(name: shortened($0.name, bytes: 160), isUpload: $0.direction == .upload, progress: $0.progress, rate: $0.rate)
      },
      count: count, downloadRate: active.downloadRate, uploadRate: uploadRate, eta: active.eta)
  }

  /// As many rows as fit in the height the system gives an activity.
  private static let visibleItems = 4

  /// Activity data is limited to 4 KB, so very long names are cut to a number of UTF-8 bytes.
  private static func shortened(_ name: String, bytes limit: Int) -> String {
    var used = 0
    return String(name.prefix { used += String($0).utf8.count; return used <= limit })
  }
}
