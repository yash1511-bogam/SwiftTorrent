import SwiftUI

/// The open-source projects inside Swirl, with their licences.
struct OpenSourceSettings: View {
  private static let projects = [
    OpenSourceProject(
      name: "yt-dlp", purpose: "Finds and downloads video and audio", license: "Unlicense, GPLv3+", symbol: "arrow.down.circle",
      website: "https://github.com/yt-dlp/yt-dlp", file: "License-yt-dlp"),
    OpenSourceProject(
      name: "FFmpeg", purpose: "Merges and converts media files", license: "LGPLv3+", symbol: "film", website: "https://ffmpeg.org",
      file: "License-FFmpeg"),
    OpenSourceProject(
      name: "QuickJS-ng", purpose: "Runs the scripts some sites need", license: "MIT", symbol: "curlybraces",
      website: "https://github.com/quickjs-ng/quickjs", file: "License-QuickJS"),
    OpenSourceProject(
      name: "Sparkle", purpose: "Installs updates to Swirl", license: "MIT", symbol: "sparkles",
      website: "https://sparkle-project.org", file: "License-Sparkle"),
    OpenSourceProject(
      name: "Borel", purpose: "Shapes the handwritten welcome", license: "OFL 1.1", symbol: "signature",
      website: "https://github.com/RosaWagner/Borel", file: "License-Borel"),
  ]

  @State private var shown: OpenSourceProject?

  var body: some View {
    Form {
      CardSection {
        ForEach(Self.projects) { project in
          OpenSourceRow(project: project) { shown = project }
        }
      } header: {
        Text("Swirl is built with these open-source projects.")
          .font(.body)
          .foregroundStyle(.secondary)
      } footer: {
        Text("Thank you to everyone who contributes to them.")
          .foregroundStyle(.secondary)
      }
    }
    .formStyle(.grouped)
    .scrollContentBackground(.hidden)
    .cardSections()
    .sheet(item: $shown) { LicenseSheet(project: $0) }
  }
}

private struct OpenSourceProject: Identifiable {
  var name: String
  var purpose: LocalizedStringKey
  /// The licence's own name, which isn't translated.
  var license: String
  var symbol: String
  var website: String
  /// A text file in the app.
  var file: String
  var id: String { name }
}

private struct OpenSourceRow: View {
  let project: OpenSourceProject
  let showLicense: () -> Void

  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: project.symbol)
        .font(.title3)
        .foregroundStyle(.tint)
        .frame(width: 34, height: 34)
        .background(.tint.opacity(0.12), in: .rect(cornerRadius: 8))
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(verbatim: project.name)
          .fontWeight(.medium)
        Text(project.purpose)
          .font(.callout)
          .foregroundStyle(.secondary)
      }
      Spacer(minLength: 8)
      Button(action: showLicense) { Text(verbatim: project.license) }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        .help("Show License")
      if let url = URL(string: project.website) {
        Link(destination: url) {
          Image(systemName: "arrow.up.forward")
            .accessibilityLabel("Open Website")
        }
        .foregroundStyle(.secondary)
        .help(project.website)
      }
    }
    .padding(.vertical, 4)
  }
}

private struct LicenseSheet: View {
  let project: OpenSourceProject
  @Environment(\.dismiss) private var dismiss
  @State private var lines: [String] = []

  var body: some View {
    NavigationStack {
      ScrollView {
        // Some of these texts are thousands of lines long, so only the visible ones are laid out.
        LazyVStack(alignment: .leading, spacing: 0) {
          ForEach(lines.indices, id: \.self) { index in
            Text(verbatim: lines[index].isEmpty ? " " : lines[index])
              .font(.caption.monospaced())
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        .textSelection(.enabled)
        .padding(20)
      }
      .navigationTitle(project.name)
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
    .frame(width: 640, height: 500)
    .task {
      guard let url = Bundle.main.url(forResource: project.file, withExtension: "txt") else { return }
      lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").components(separatedBy: "\n")
    }
  }
}
