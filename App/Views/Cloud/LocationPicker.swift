import CloudStorage
import SwiftUI

/// Chooses where downloads go: a folder on this Mac, or one in a connected cloud service.
struct LocationMenu<Label: View>: View {
  @Environment(CloudStore.self) private var cloud
  @Environment(AppSettings.self) private var settings
  @Binding var location: SaveLocation
  @ViewBuilder var label: Label
  @State private var choosing: CloudAccount?

  var body: some View {
    Menu {
      Section("On This Mac") {
        Button(FileManager.default.displayName(atPath: settings.downloadFolder.path), systemImage: "folder") { location = .folder(settings.downloadFolder) }
        Button("Choose Folder…", systemImage: "folder.badge.questionmark") {
          let start = if case .folder(let url) = location { url } else { settings.downloadFolder }
          if let url = FolderAccess.choose(startingAt: start) { location = .folder(url) }
        }
      }
      if !cloud.accounts.isEmpty {
        Section("In the Cloud") {
          ForEach(cloud.accounts) { account in
            Button { choosing = account } label: { SwiftUI.Label { Text("\(account.name)…") } icon: { account.provider.logo } }
          }
        }
      }
    } label: {
      label
    }
    .sheet(item: $choosing) { account in
      CloudFolderPicker(account: account, start: location.cloud?.account == account.id ? location.cloud?.path ?? "" : "") {
        location = .cloud(CloudLocation(account: account.id, path: $0))
      }
    }
  }
}

/// Shows a place to save to by its icon and name.
struct LocationLabel: View {
  @Environment(CloudStore.self) private var cloud
  let location: SaveLocation

  var body: some View {
    switch location {
    case .folder(let url): Label(FileManager.default.displayName(atPath: url.path), systemImage: "folder")
    case .cloud(let place):
      Label { Text(cloud.title(of: place)) } icon: { cloud.account(place.account)?.provider.logo ?? Image(systemName: "exclamationmark.icloud") }
    }
  }
}

/// The place downloads go to, in a form.
struct DestinationPicker: View {
  @Environment(CloudStore.self) private var cloud
  var title: LocalizedStringKey = "Save To"
  @Binding var location: SaveLocation

  var body: some View {
    LabeledContent(title) {
      LocationMenu(location: $location) {
        LocationLabel(location: location).lineLimit(1).truncationMode(.middle)
      }
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: 260, alignment: .trailing)
    }
    .help(help)
    if let place = location.cloud {
      if cloud.account(place.account) == nil {
        ProblemLabel(text: String(localized: "This cloud connection was removed. Choose another place."))
      } else {
        Text("Files go straight there without being saved on this Mac, so torrents can’t be shared with others afterwards.")
          .font(.callout)
          .foregroundStyle(.secondary)
      }
    }
  }

  private var help: String {
    switch location {
    case .folder(let url): url.path
    case .cloud(let place): cloud.title(of: place)
    }
  }
}

/// Picks a folder in a cloud service, or makes a new one.
struct CloudFolderPicker: View {
  @Environment(CloudStore.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  let account: CloudAccount
  let start: String
  let choose: (String) -> Void
  @State private var folder = CloudFolder()
  @State private var isNaming = false
  @State private var name = ""
  @State private var problem: String?

  var body: some View {
    let folders = folder.items.filter(\.isFolder)
    NavigationStack {
      VStack(spacing: 0) {
        HStack {
          CloudPathBar(root: account.name, path: folder.path, open: show).frame(maxWidth: .infinity, alignment: .leading)
          if folder.isLoading { ProgressView().controlSize(.small) }
          Button("New Folder…", systemImage: "folder.badge.plus") {
            name = ""
            isNaming = true
          }
        }
        .padding(14)
        Divider()
        if let text = problem ?? folder.problem {
          ContentUnavailableView {
            Label("Something Went Wrong", systemImage: "exclamationmark.icloud")
          } description: {
            Text(text)
          } actions: {
            Button("Try Again") { show(folder.path) }
          }
        } else if folders.isEmpty, !folder.isLoading {
          ContentUnavailableView("No Folders Here", systemImage: "folder", description: Text("Save here, or make a new folder."))
        } else {
          List(folders) { item in
            Button { show(item.path) } label: {
              HStack {
                Label(item.name, systemImage: "folder").lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.tertiary).accessibilityHidden(true)
              }
              .contentShape(.rect)
            }
            .buttonStyle(.plain)
          }
        }
      }
      .navigationTitle("Choose a Folder")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save Here") {
            choose(folder.path)
            dismiss()
          }
          .disabled(folder.problem != nil)
        }
      }
    }
    .frame(width: 480, height: 420)
    .onAppear { show(start) }
    .alert("New Folder", isPresented: $isNaming) {
      TextField("Name", text: $name)
      Button("Create", action: create)
      Button("Cancel", role: .cancel) {}
    }
  }

  private func show(_ path: String) {
    problem = nil
    folder.show(path, on: cloud.drive(account.id))
  }

  private func create() {
    let name = name.trimmingCharacters(in: .whitespaces)
    let path = CloudPath.join(folder.path, name)
    Task {
      do {
        guard CloudPath.isValidName(name) else { throw CloudError.invalidName }
        guard let drive = cloud.drive(account.id) else { throw CloudError.connectionRemoved }
        try await drive.createFolder(path)
        show(path)
      } catch {
        problem = error.localizedDescription
      }
    }
  }
}
