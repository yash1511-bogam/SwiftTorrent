import ActivityKit
import AppKit
import OSLog
import TorrentEngine

/// Shows download progress as a Live Activity, where the system supports it.
@MainActor
protocol TransferActivityPresenting: AnyObject {
  func update(_ torrents: [TorrentSnapshot], statistics: SessionStatistics, isEnabled: Bool)
  func endAll() async
}

/// Drives the native Live Activity in the menu bar (or the Dynamic Island on Macs that have one).
///
/// macOS only lets the frontmost app start an activity, though it can be updated from the
/// background. Session updates arrive every second while transfers are active, so a download that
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
  /// Set when the person hides the activity or the system refuses it, until these downloads end.
  private var isSuppressed = false

  init() {
    // Activities outlive the process, so clear any left behind by a crash or force quit.
    let orphans = Set(TransferActivity.activities.map(\.id))
    Task { await Self.end(orphans) }
  }

  func update(_ torrents: [TorrentSnapshot], statistics: SessionStatistics, isEnabled: Bool) {
    let downloading = torrents.filter { $0.activity == .downloading || $0.activity == .fetchingMetadata }
    guard isEnabled, !downloading.isEmpty else {
      isSuppressed = false
      end()
      return
    }
    if let activity, activity.activityState == .dismissed || activity.activityState == .ended {
      self.activity = nil
      isSuppressed = true
    }
    guard !isSuppressed else { return }

    let state = Self.state(for: downloading, uploadRate: statistics.uploadRate)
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

  private static func state(
    for downloading: [TorrentSnapshot], uploadRate: Double
  ) -> TransferActivityAttributes.ContentState {
    let sized = downloading.filter(\.hasMetadata)
    let wanted = sized.reduce(Int64(0)) { $0 + $1.wantedSize }
    let done = sized.reduce(Int64(0)) { $0 + $1.completedSize }
    let rate = downloading.reduce(0) { $0 + $1.downloadRate }
    return TransferActivityAttributes.ContentState(
      // Activity data is limited to 4 KB, so very long names are cut.
      title: downloading.count == 1 ? String(downloading[0].name.prefix(120)) : String(localized: "\(downloading.count) downloads"),
      progress: wanted > 0 ? Double(done) / Double(wanted) : nil,
      downloadRate: rate, uploadRate: uploadRate,
      eta: rate >= 1 && wanted > done ? Double(wanted - done) / rate : nil)
  }
}
