import AppIntents
import SwiftUI
import WidgetKit

struct TransfersEntry: TimelineEntry {
  var date: Date
  var state: SharedTransferState?
}

/// Reads the snapshot the app shares. The widget never runs the torrent engine.
struct TransfersProvider: TimelineProvider {
  func placeholder(in context: Context) -> TransfersEntry {
    WidgetProcess.endIfReplaced()
    return TransfersEntry(date: .now, state: .preview)
  }

  func getSnapshot(in context: Context, completion: @escaping (TransfersEntry) -> Void) {
    WidgetProcess.endIfReplaced()
    completion(TransfersEntry(date: .now, state: context.isPreview ? (SharedTransferState.read() ?? .preview) : SharedTransferState.read()))
  }

  func getTimeline(in context: Context, completion: @escaping (Timeline<TransfersEntry>) -> Void) {
    WidgetProcess.endIfReplaced()
    let state = SharedTransferState.read()
    // The app reloads timelines when transfers change; this is only a fallback refresh.
    let active = (state?.activeCount ?? 0) > 0 && state?.appIsRunning == true
    let next = Date.now.addingTimeInterval(active ? 5 * 60 : 30 * 60)
    completion(Timeline(entries: [TransfersEntry(date: .now, state: state)], policy: .after(next)))
  }
}

struct TransfersWidget: Widget {
  let kind = "TransfersWidget"

  var body: some WidgetConfiguration {
    StaticConfiguration(kind: kind, provider: TransfersProvider()) { entry in
      TransfersWidgetView(entry: entry)
        .containerBackground(.background, for: .widget)
        .widgetURL(URL(string: "swirl://open"))
    }
    .configurationDisplayName("Transfers")
    .description("Speeds, progress and quick controls for Swirl.")
    .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
  }
}

struct TransfersWidgetView: View {
  @Environment(\.widgetFamily) private var family
  let entry: TransfersEntry

  var body: some View {
    if let state = entry.state {
      switch family {
      case .systemSmall: SmallTransfersView(state: state)
      case .systemMedium: MediumTransfersView(state: state)
      default: LargeTransfersView(state: state)
      }
    } else {
      VStack(spacing: 8) {
        ArrowGlyph()
          .fill(.tint)
          .frame(width: 30, height: 30)
          .widgetAccentable()
          .accessibilityHidden(true)
        Text("Open Swirl to see your transfers.")
          .font(.callout)
          .multilineTextAlignment(.center)
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }
}

// MARK: - Pieces

private struct WidgetSpeed: View {
  let symbol: String
  let rate: Double
  var font: Font = .title3

  var body: some View {
    HStack(spacing: 4) {
      Image(systemName: symbol)
        .font(.caption.weight(.bold))
        .foregroundStyle(.tint)
        .widgetAccentable()
      Text(Format.rate(rate, idle: Format.zeroRate))
        .font(font.weight(.semibold))
        .monospacedDigit()
        .minimumScaleFactor(0.7)
        .lineLimit(1)
        .contentTransition(.numericText())
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel(symbol == "arrow.down" ? "Download speed" : "Upload speed")
  }
}

private struct WidgetHeader: View {
  let state: SharedTransferState

  var body: some View {
    HStack(spacing: 5) {
      ArrowGlyph()
        .fill(.tint)
        .frame(width: 13, height: 13)
        .widgetAccentable()
        .accessibilityHidden(true)
      Text("Swirl")
        .fontWeight(.semibold)
      Spacer(minLength: 0)
      if state.alternativeSpeeds {
        Image(systemName: "tortoise.fill")
          .foregroundStyle(.secondary)
          .accessibilityLabel("Alternative speed limits on")
      }
    }
    .font(.caption)
  }
}

private struct WidgetTransferRow: View {
  let transfer: SharedTransferState.Transfer
  var showsControls = true

  var body: some View {
    HStack(spacing: 8) {
      VStack(alignment: .leading, spacing: 3) {
        HStack(alignment: .firstTextBaseline) {
          Text(transfer.name)
            .font(.caption.weight(.medium))
            .lineLimit(1)
          Spacer(minLength: 4)
          Text(detail)
            .font(.caption2)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        ProgressView(value: transfer.progress)
          .progressViewStyle(.linear)
          .tint(transfer.isPaused ? .secondary : .accentColor)
          .widgetAccentable()
      }
      if showsControls, !transfer.isComplete {
        if transfer.isPaused {
          Button(intent: ResumeTransferIntent(transferID: transfer.id)) {
            Image(systemName: "play.fill")
          }
          .accessibilityLabel("Resume \(transfer.name)")
        } else {
          Button(intent: PauseTransferIntent(transferID: transfer.id)) {
            Image(systemName: "pause.fill")
          }
          .accessibilityLabel("Pause \(transfer.name)")
        }
      }
    }
    .buttonStyle(.plain)
    .font(.caption)
  }

  private var detail: String {
    if transfer.isPaused { return String(localized: "Paused") }
    if transfer.isComplete { return transfer.uploadRate >= 1 ? "↑ \(Format.rate(transfer.uploadRate))" : String(localized: "Done") }
    if let eta = transfer.eta { return "\(Format.percent(transfer.progress)) · \(Format.eta(eta))" }
    return Format.percent(transfer.progress)
  }
}

// MARK: - Families

private struct SmallTransfersView: View {
  let state: SharedTransferState

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      WidgetHeader(state: state)
      Spacer(minLength: 0)
      WidgetSpeed(symbol: "arrow.down", rate: state.downloadRate)
      WidgetSpeed(symbol: "arrow.up", rate: state.uploadRate, font: .callout)
      Spacer(minLength: 0)
      if let progress = state.overallProgress {
        ProgressView(value: progress)
          .tint(.accentColor)
          .widgetAccentable()
      }
      Text(state.appIsRunning ? "\(state.activeCount) active · \(state.completedCount) done" : "Not running")
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
  }
}

private struct MediumTransfersView: View {
  let state: SharedTransferState

  var body: some View {
    HStack(spacing: 16) {
      VStack(alignment: .leading, spacing: 8) {
        WidgetHeader(state: state)
        Spacer(minLength: 0)
        WidgetSpeed(symbol: "arrow.down", rate: state.downloadRate)
        WidgetSpeed(symbol: "arrow.up", rate: state.uploadRate, font: .callout)
        Spacer(minLength: 0)
        Text("\(state.activeCount) active")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
      .frame(width: 120, alignment: .leading)

      VStack(alignment: .leading, spacing: 6) {
        let transfers = state.transfers.filter { !$0.isComplete }.prefix(3)
        if transfers.isEmpty {
          Spacer()
          Text("Nothing downloading")
            .font(.callout)
            .foregroundStyle(.secondary)
          Spacer()
        } else {
          ForEach(transfers) { WidgetTransferRow(transfer: $0) }
          Spacer(minLength: 0)
        }
      }
    }
  }
}

private struct LargeTransfersView: View {
  let state: SharedTransferState

  var body: some View {
    let transfers = state.transfers.filter { !$0.isComplete || $0.uploadRate >= 1 }
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 14) {
        WidgetHeader(state: state)
        WidgetSpeed(symbol: "arrow.down", rate: state.downloadRate, font: .callout)
        WidgetSpeed(symbol: "arrow.up", rate: state.uploadRate, font: .callout)
      }
      HStack(spacing: 14) {
        WidgetStat(title: "Downloading", value: state.downloadingCount)
        WidgetStat(title: "Seeding", value: state.seedingCount)
        WidgetStat(title: "Queued", value: state.queuedCount)
        WidgetStat(title: "Paused", value: state.pausedCount)
      }
      Divider()
      // As much as fits: finished transfers give way first, then the last of the active ones.
      ViewThatFits(in: .vertical) {
        list(transfers.prefix(5), completed: 2)
        list(transfers.prefix(5), completed: 1)
        list(transfers.prefix(5), completed: 0)
        list(transfers.prefix(4), completed: 0)
        list(transfers.prefix(3), completed: 0)
        list(transfers.prefix(2), completed: 0)
      }
      .frame(maxHeight: .infinity, alignment: .top)
      ViewThatFits(in: .horizontal) {
        controls.labelStyle(.titleAndIcon)
        controls.labelStyle(.iconOnly)
      }
    }
  }

  private func list(_ transfers: ArraySlice<SharedTransferState.Transfer>, completed: Int) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      if transfers.isEmpty {
        Text("No active transfers")
          .font(.callout)
          .foregroundStyle(.secondary)
      } else {
        ForEach(transfers) { WidgetTransferRow(transfer: $0) }
      }
      if completed > 0, !state.recentlyCompleted.isEmpty {
        Text("Completed")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        ForEach(state.recentlyCompleted.prefix(completed)) { transfer in
          Label(transfer.name, systemImage: "checkmark.circle.fill")
            .font(.caption)
            .lineLimit(1)
            .foregroundStyle(.secondary)
        }
      }
    }
  }

  private var controls: some View {
    HStack {
      Button(intent: PauseAllTransfersIntent()) { Label("Pause All", systemImage: "pause.fill") }
      Button(intent: ResumeAllTransfersIntent()) { Label("Resume All", systemImage: "play.fill") }
      Spacer(minLength: 0)
      // Only the tortoise, as in the app's toolbar; its name is too long for the space that's left.
      Button(intent: SetAlternativeSpeedsIntent(value: !state.alternativeSpeeds)) {
        Label("Alternative Speeds", systemImage: state.alternativeSpeeds ? "tortoise.fill" : "tortoise")
          .labelStyle(.iconOnly)
      }
      .accessibilityAddTraits(state.alternativeSpeeds ? .isSelected : [])
    }
    .font(.caption)
    .lineLimit(1)
  }
}

private struct WidgetStat: View {
  let title: LocalizedStringKey
  let value: Int

  var body: some View {
    VStack(alignment: .leading, spacing: 1) {
      Text(value.formatted())
        .font(.headline)
        .monospacedDigit()
      Text(title)
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }
    .accessibilityElement(children: .combine)
  }
}

#Preview(as: .systemLarge) {
  TransfersWidget()
} timeline: {
  TransfersEntry(date: .now, state: .preview)
}

#Preview(as: .systemMedium) {
  TransfersWidget()
} timeline: {
  TransfersEntry(date: .now, state: .preview)
}

#Preview(as: .systemSmall) {
  TransfersWidget()
} timeline: {
  TransfersEntry(date: .now, state: .preview)
}
