import AppKit
import SwiftUI
import TorrentEngine

extension TransferPriority {
  var title: String {
    switch self {
    case .highest: String(localized: "Highest")
    case .high: String(localized: "High")
    case .normal: String(localized: "Medium")
    case .low: String(localized: "Low")
    }
  }

  var symbol: String {
    switch self {
    case .highest: "chevron.up.2"
    case .high: "chevron.up"
    case .normal: "minus"
    case .low: "chevron.down"
    }
  }

  static var ordered: [TransferPriority] { [.highest, .high, .normal, .low] }
}

extension FilePriority {
  var title: String {
    switch self {
    case .skip: String(localized: "Don’t Download")
    case .low: String(localized: "Low")
    case .normal: String(localized: "Medium")
    case .high: String(localized: "High")
    case .highest: String(localized: "Highest")
    }
  }

  static var downloadable: [FilePriority] { [.highest, .high, .normal, .low] }
}

/// A compact priority indicator for lists.
struct PriorityBadge: View {
  let priority: TransferPriority

  /// Wide enough for the longest title in the current language, beside its symbol.
  static let columnWidth: CGFloat = {
    let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
    let title = TransferPriority.ordered.map { ($0.title as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
    return max(88, (title + 40).rounded(.up))
  }()

  var body: some View {
    Label(priority.title, systemImage: priority.symbol)
      .labelStyle(.titleAndIcon)
      .foregroundStyle(priority > .normal ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
      .accessibilityLabel("\(priority.title) priority")
  }
}

/// The native macOS search field, for use in the toolbar.
struct ToolbarSearchField: NSViewRepresentable {
  @Binding var text: String
  var prompt: String
  var focusRequest: Int

  func makeNSView(context: Context) -> NSSearchField {
    let field = NSSearchField()
    field.placeholderString = prompt
    field.sendsSearchStringImmediately = true
    field.sendsWholeSearchString = false
    field.delegate = context.coordinator
    field.target = context.coordinator
    field.action = #selector(Coordinator.changed(_:))
    field.setAccessibilityLabel(prompt)
    return field
  }

  func updateNSView(_ field: NSSearchField, context: Context) {
    if field.stringValue != text { field.stringValue = text }
    field.placeholderString = prompt
    if context.coordinator.lastFocusRequest != focusRequest {
      context.coordinator.lastFocusRequest = focusRequest
      DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
    }
  }

  func makeCoordinator() -> Coordinator { Coordinator(text: $text, focusRequest: focusRequest) }

  @MainActor
  final class Coordinator: NSObject, NSSearchFieldDelegate {
    var text: Binding<String>
    var lastFocusRequest: Int
    init(text: Binding<String>, focusRequest: Int) {
      self.text = text
      lastFocusRequest = focusRequest
    }
    @objc func changed(_ sender: NSSearchField) { text.wrappedValue = sender.stringValue }
    func controlTextDidChange(_ notification: Notification) {
      if let field = notification.object as? NSSearchField { text.wrappedValue = field.stringValue }
    }
  }
}
