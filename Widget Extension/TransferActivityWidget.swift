import ActivityKit
import SwiftUI
import WidgetKit

/// The Live Activity for downloads and uploads. The menu bar shows only the app icon filling from
/// bottom to top; opening it lists the transfers with their speeds, and Pause.
@available(macOS 27.3, *)
struct TransferActivityWidget: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: TransferActivityAttributes.self) { context in
      TransferActivityDetails(state: context.state, isStale: context.isStale)
        .padding(14)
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

/// The menu bar icon. Like the Dock icon, it fills with the combined progress of every transfer.
struct TransferActivityIcon: View {
  let progress: Double?

  var body: some View {
    FillingAppIcon(progress: progress, size: 18)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("SwiftTorrent transfer progress")
      .accessibilityValue(progress.map { Format.percent($0) } ?? String(localized: "Preparing"))
  }
}

@available(macOS 27.3, *)
struct TransferActivityDetails: View {
  let state: TransferActivityAttributes.ContentState
  let isStale: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      HStack(spacing: 10) {
        FillingAppIcon(progress: state.progress, size: 34)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 1) {
          Text(state.title)
            .font(.headline)
            .lineLimit(1)
            .truncationMode(.middle)
          Text(subtitle)
            .font(.caption)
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
      if state.count > 1 {
        VStack(spacing: 5) {
          ForEach(state.items.indices, id: \.self) { TransferActivityRow(item: state.items[$0]) }
        }
      } else {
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
  }

  private var subtitle: String {
    if isStale { return String(localized: "Open SwiftTorrent to update") }
    var parts: [String] = []
    if let progress = state.progress, state.count > 1 { parts.append(Format.percent(progress)) }
    if state.isUploading {
      parts.append(String(localized: "Uploading"))
    } else if state.progress == nil {
      parts.append(String(localized: "Preparing…"))
    } else if let eta = state.eta {
      parts.append(String(localized: "\(Format.eta(eta)) remaining"))
    } else {
      parts.append(String(localized: "Downloading"))
    }
    let hidden = state.count - state.items.count
    if hidden > 0 { parts.append(String(localized: "and \(hidden) more")) }
    return parts.joined(separator: " · ")
  }
}

/// One transfer in the open activity, with its own filling icon.
@available(macOS 27.3, *)
private struct TransferActivityRow: View {
  let item: TransferActivityAttributes.ContentState.Item

  var body: some View {
    HStack(spacing: 8) {
      FillingAppIcon(progress: item.progress, size: 16)
        .accessibilityHidden(true)
      Text(item.name)
        .lineLimit(1)
        .truncationMode(.middle)
      Spacer(minLength: 4)
      Label(Format.rate(item.rate, idle: Format.zeroRate), systemImage: item.isUpload ? "arrow.up" : "arrow.down")
        .labelStyle(CompactRateLabelStyle())
        .foregroundStyle(.secondary)
      Text(item.progress.map { Format.percent($0) } ?? "—")
        .frame(minWidth: 34, alignment: .trailing)
    }
    .font(.caption)
    .monospacedDigit()
    .accessibilityElement(children: .combine)
  }
}

private struct CompactRateLabelStyle: LabelStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: 2) {
      configuration.icon.font(.caption2.weight(.semibold))
      configuration.title
    }
  }
}
