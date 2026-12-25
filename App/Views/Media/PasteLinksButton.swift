import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Pastes text from the clipboard, with the person's permission.
///
/// The first time, it reads the clipboard directly, which makes macOS ask. Once that's allowed it
/// becomes the system's own paste button, which never asks. Until then every click asks again.
struct PasteLinksButton: View {
  enum Result {
    case text(String)
    /// The clipboard is empty, or holds something other than text.
    case nothing
    case denied
    /// macOS doesn't ask any more, because it was turned off in System Settings.
    case turnedOff
  }

  let paste: @MainActor (Result) -> Void
  @AppStorage("mayReadClipboard") private var isAllowed = false

  var body: some View {
    Group {
      if isAllowed {
        PasteButton(supportedContentTypes: [.item]) { providers in
          Task { paste(await Self.text(from: providers)) }
        }
        .labelStyle(.titleOnly)
      } else {
        Button("Paste", action: askAndPaste)
          .buttonStyle(.bordered)
      }
    }
    .buttonBorderShape(.capsule)
  }

  private func askAndPaste() {
    let clipboard = NSPasteboard.general
    // What kinds of content there are can be checked without permission.
    guard clipboard.availableType(from: [.string, .URL]) != nil else { return paste(.nothing) }
    // macOS asks here, and waits for the answer.
    if let text = clipboard.string(forType: .string) ?? clipboard.string(forType: .URL) {
      isAllowed = true
      paste(.text(text))
    } else {
      paste(clipboard.accessBehavior == .alwaysDeny ? .turnedOff : .denied)
    }
  }

  private static func text(from providers: [NSItemProvider]) async -> Result {
    var parts: [String] = []
    for provider in providers {
      let part: String? = await withCheckedContinuation { continuation in
        if provider.canLoadObject(ofClass: String.self) {
          _ = provider.loadObject(ofClass: String.self) { text, _ in continuation.resume(returning: text) }
        } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier), provider.canLoadObject(ofClass: URL.self) {
          _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url?.absoluteString) }
        } else {
          continuation.resume(returning: nil)
        }
      }
      if let part { parts.append(part) }
    }
    return parts.isEmpty ? .nothing : .text(parts.joined(separator: "\n"))
  }
}
