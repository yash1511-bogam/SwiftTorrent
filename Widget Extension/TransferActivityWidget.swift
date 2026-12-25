import ActivityKit
import SwiftUI
import WidgetKit

/// The Live Activity for downloads. The menu bar shows only a small progress icon; names,
/// speeds and controls appear when it's opened.
@available(macOS 27.3, *)
struct TransferActivityWidget: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: TransferActivityAttributes.self) { context in
      TransferActivityDetails(state: context.state, isStale: context.isStale)
        .padding(16)
        .widgetURL(URL(string: "swifttorrent://open"))
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.bottom) {
          TransferActivityDetails(state: context.state, isStale: context.isStale)
        }
      } compactLeading: {
        TransferActivityIcon(progress: context.state.progress)
      } compactTrailing: {
        EmptyView()
      } minimal: {
        TransferActivityIcon(progress: context.state.progress)
      }
      .widgetURL(URL(string: "swifttorrent://open"))
    }
  }
}

/// A down arrow inside a progress ring, echoing the Dock icon while downloading.
private struct TransferActivityIcon: View {
  let progress: Double?

  var body: some View {
    ZStack {
      Circle()
        .stroke(.primary.opacity(0.3), lineWidth: 2)
      Circle()
        .trim(from: 0, to: min(max(progress ?? 0, 0), 1))
        .stroke(.primary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
        .rotationEffect(.degrees(-90))
      Image(systemName: "arrow.down")
        .font(.system(size: 7, weight: .heavy))
    }
    .frame(width: 15, height: 15)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("SwiftTorrent download progress")
    .accessibilityValue(progress.map { Format.percent($0) } ?? String(localized: "Preparing"))
  }
}

@available(macOS 27.3, *)
private struct TransferActivityDetails: View {
  let state: TransferActivityAttributes.ContentState
  let isStale: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 2) {
          Text(state.title)
            .font(.headline)
            .lineLimit(1)
            .truncationMode(.middle)
          Text(subtitle)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
        }
        Spacer(minLength: 0)
        Button(intent: PauseAllFromActivityIntent()) {
          Label("Pause All", systemImage: "pause.fill")
            .labelStyle(.iconOnly)
        }
        .buttonBorderShape(.circle)
      }
      ProgressView(value: min(max(state.progress ?? 0, 0), 1))
        .tint(.accentColor)
      HStack(spacing: 14) {
        Label(Format.rate(state.downloadRate, idle: Format.zeroRate), systemImage: "arrow.down")
        Label(Format.rate(state.uploadRate, idle: Format.zeroRate), systemImage: "arrow.up")
        Spacer(minLength: 0)
        if let progress = state.progress { Text(Format.percent(progress)) }
      }
      .font(.caption)
      .monospacedDigit()
      .foregroundStyle(.secondary)
    }
  }

  private var subtitle: String {
    if isStale { return String(localized: "Open SwiftTorrent to update") }
    guard state.progress != nil else { return String(localized: "Preparing…") }
    guard let eta = state.eta else { return String(localized: "Downloading") }
    return String(localized: "\(Format.eta(eta)) remaining")
  }
}
