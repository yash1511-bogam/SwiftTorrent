import SwiftUI

/// SwiftTorrent's built-in help, opened from the Help menu.
struct HelpView: View {
  var body: some View {
    Form {
      CardSection("Adding Transfers") {
        HelpTopic("Torrent files", "Choose File › Open Torrent File, or drag files into the window.")
        HelpTopic("Magnet links", "Choose File › Add Magnet Link, or paste a link into the transfer list.")
        HelpTopic("RSS feeds", "Choose File › Add RSS Feed to follow new torrents as they’re published.")
        HelpTopic("Video and audio", "Choose Video & Audio in the sidebar, paste a link, then choose a format and quality.")
      }
      CardSection("Menu Bar") {
        HelpTopic("Click the icon", "See speeds and active transfers, and pause or resume everything.")
        HelpTopic("Right-click the icon", "Add transfers, limit speeds, or open Settings.")
        if #available(macOS 27.3, *) {
          HelpTopic(
            "Live Activity",
            "An icon fills from bottom to top as transfers download or upload. It starts when SwiftTorrent is the active app. Turn it off in Settings › Appearance.")
        }
      }
      CardSection("If Downloads Are Slow") {
        HelpTopic("Check for limits", "Make sure Transfers › Alternative Speed Limits is off, and review Settings › Bandwidth.")
        HelpTopic("Find more peers", "Select a transfer and choose Transfers › Ask Trackers for More Peers.")
        HelpTopic("Raise its priority", "Choose Transfers › Priority to give a transfer more of the available bandwidth.")
      }
      CardSection("Keyboard Shortcuts") {
        LabeledContent("Open torrent file", value: "⌘O")
        LabeledContent("Add magnet link", value: "⌘U")
        LabeledContent("Download video or audio", value: "⌘D")
        LabeledContent("Find transfers", value: "⌘F")
        LabeledContent("Resume or pause selected", value: String(localized: "⌘R or ⌘."))
        LabeledContent("Resume or pause all", value: String(localized: "⌥⌘R or ⌥⌘."))
        LabeledContent("Show or hide sidebar", value: "⌃⌘S")
        LabeledContent("Show or hide inspector", value: "⌥⌘I")
        LabeledContent("Remove selected", value: "⌘⌫")
      }
    }
    .formStyle(.grouped)
    .scrollContentBackground(.hidden)
    .cardSections()
    .containerBackground(Color.canvas, for: .window)
    .frame(minWidth: 420, idealWidth: 480, minHeight: 400, idealHeight: 640)
  }
}

private struct HelpTopic: View {
  let title: LocalizedStringKey
  let detail: LocalizedStringKey

  init(_ title: LocalizedStringKey, _ detail: LocalizedStringKey) {
    self.title = title
    self.detail = detail
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title)
      Text(detail)
        .font(.callout)
        .foregroundStyle(.secondary)
    }
    .accessibilityElement(children: .combine)
  }
}
