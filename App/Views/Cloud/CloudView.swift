import CloudStorage
import SwiftUI
import TorrentEngine

/// Every connected cloud service, and those that can be added.
struct CloudView: View {
  @Environment(TorrentStore.self) private var store
  @Environment(CloudStore.self) private var cloud
  @State private var adding: CloudProvider?
  @State private var editing: CloudAccount?

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 28) {
        if let problem = cloud.vaultProblem {
          ProblemLabel(text: problem.localizedDescription + " " + String(localized: "Add your connections again to use them."), isWarning: true)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .card(cornerRadius: 14, darkOpacity: 0.5)
        }
        if cloud.accounts.isEmpty {
          introduction
        } else {
          section("Connected") {
            LazyVStack(spacing: 2) { ForEach(cloud.accounts) { ConnectionRow(account: $0, edit: { editing = $0 }) } }
              .card(cornerRadius: 18, darkOpacity: 0)
          }
        }
        section("Add Storage") {
          LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 12)], spacing: 12) {
            ForEach(CloudProvider.allCases) { provider in
              Button { adding = provider } label: {
                HStack(spacing: 12) {
                  CloudIcon(provider: provider)
                  Text(provider.title)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                  Spacer(minLength: 0)
                  Image(systemName: "plus").foregroundStyle(.secondary).accessibilityHidden(true)
                }
                .padding(12)
                .contentShape(.rect)
                .card(cornerRadius: 14, darkOpacity: 0.5)
              }
              .buttonStyle(.plain)
              .accessibilityLabel("Add \(provider.title)")
            }
          }
        }
        Label("Your keys are saved on this Mac only, protected by post-quantum encryption and its Secure Enclave.", systemImage: "lock.shield")
          .font(.callout)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 10)
      }
      .frame(maxWidth: 760)
      .padding(24)
      .frame(maxWidth: .infinity)
    }
    .scrollBounceBehavior(.basedOnSize)
    .sheet(item: $adding) { provider in
      ConnectionSheet(provider: provider) { store.sidebarSelection = .cloudAccount($0.id) }
    }
    .sheet(item: $editing) { ConnectionSheet(changing: $0) }
  }

  private var introduction: some View {
    VStack(spacing: 8) {
      Image(systemName: "externaldrive.badge.icloud")
        .font(.system(size: 40))
        .foregroundStyle(.tint)
        .padding(.bottom, 4)
        .accessibilityHidden(true)
      Text("Download Straight to the Cloud")
        .font(.title.weight(.semibold))
      Text("Connect your own storage, and torrents, videos and music go there without taking up space on this Mac.")
        .font(.title3)
        .foregroundStyle(.secondary)
    }
    .multilineTextAlignment(.center)
    .frame(maxWidth: .infinity)
    .padding(.vertical, 20)
  }

  private func section(_ title: LocalizedStringKey, @ViewBuilder content: () -> some View) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title)
        .font(.headline)
        .padding(.horizontal, 10)
        .accessibilityAddTraits(.isHeader)
      content()
    }
  }
}

private struct ConnectionRow: View {
  @Environment(TorrentStore.self) private var store
  let account: CloudAccount
  let edit: (CloudAccount) -> Void

  var body: some View {
    let active = store.unfinished(in: account.id).count + (store.media?.unfinished(in: account.id).count ?? 0)
    HStack(spacing: 14) {
      CloudIcon(provider: account.provider)
      VStack(alignment: .leading, spacing: 2) {
        Text(account.name).fontWeight(.medium)
        Text(active > 0 ? String(localized: "\(active) downloads on their way") : account.detail)
          .font(.callout)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      Spacer(minLength: 0)
      Button("Browse") { store.sidebarSelection = .cloudAccount(account.id) }
      ConnectionMenu(account: account, edit: edit)
    }
    .padding(12)
    .contentShape(.rect)
    .onTapGesture(count: 2) { store.sidebarSelection = .cloudAccount(account.id) }
  }
}

extension CloudAccount {
  /// Which part of the service it is, without anything secret.
  var detail: String {
    let place = [CloudField.bucket, .host, .userEmail].map { self[$0] }.first { !$0.isEmpty }
    return [name == provider.title ? nil : provider.title, place].compactMap { $0 }.joined(separator: " · ")
  }
}

/// What can be done with a connection as a whole.
struct ConnectionMenu: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Environment(CloudStore.self) private var cloud
  let account: CloudAccount
  let edit: (CloudAccount) -> Void
  @State private var isRemoving = false
  @State private var problem: String?

  var body: some View {
    let active = store.unfinished(in: account.id).count + (store.media?.unfinished(in: account.id).count ?? 0)
    Menu("More", systemImage: "ellipsis.circle") {
      Button("Edit Connection…", systemImage: "pencil") { edit(account) }
      Divider()
      Button("Remove Connection…", systemImage: "trash", role: .destructive) { isRemoving = true }
    }
    .labelStyle(.iconOnly)
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .confirmationDialog("Remove “\(account.name)”?", isPresented: $isRemoving) {
      Button(active > 0 ? "Stop Downloads and Remove" : "Remove", role: .destructive, action: remove)
      Button("Cancel", role: .cancel) {}
    } message: {
      if active > 0 {
        Text("\(active) downloads are still being saved there. They’ll stop, and unfinished files can’t be continued. Finished files stay in your storage.")
      } else {
        Text("Its keys are deleted from this Mac. Your files stay in your storage.")
      }
    }
    .alert("Couldn’t Remove the Connection", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
      Button("OK") {}
    } message: {
      Text(problem ?? "")
    }
  }

  private func remove() {
    Task {
      do {
        try await store.removeConnection(account.id)
        if store.sidebarSelection == .cloudAccount(account.id) { store.sidebarSelection = .cloud }
      } catch {
        problem = error.localizedDescription
      }
    }
  }
}
