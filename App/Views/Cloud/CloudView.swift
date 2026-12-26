import CloudStorage
import SwiftUI
import TorrentEngine

/// Every connected cloud service, and those that can be added.
struct CloudView: View {
  @Environment(TorrentStore.self) private var store
  @Environment(CloudStore.self) private var cloud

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
            rows(cloud.accounts) { ConnectionRow(account: $0) }
          }
        }
        section("Add Storage") {
          rows(CloudProvider.allCases) { ProviderRow(provider: $0) }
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
  }

  private func rows<Item: Identifiable>(_ items: [Item], @ViewBuilder row: @escaping (Item) -> some View) -> some View {
    VStack(spacing: 0) {
      ForEach(items) { item in
        if item.id != items.first?.id { Divider().padding(.leading, 58) }
        row(item)
      }
    }
    .card(cornerRadius: 18, darkOpacity: 0.5)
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

/// A row that opens to show more below it.
private struct ExpandingRow<Header: View, Accessory: View, Content: View>: View {
  @Environment(CloudStore.self) private var cloud
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let id: String
  let provider: CloudProvider
  /// What opening it is for.
  let action: Text
  @ViewBuilder let header: Header
  @ViewBuilder let accessory: Accessory
  @ViewBuilder let content: Content

  var body: some View {
    let isOpen = cloud.openForms.contains(id)
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 12) {
        Button(action: toggle) {
          HStack(spacing: 14) {
            CloudIcon(provider: provider)
            header
            Spacer(minLength: 0)
          }
          .padding(.vertical, 12)
          .contentShape(.rect)
        }
        .accessibilityLabel(action)
        .accessibilityValue(isOpen ? Text("Expanded") : Text("Collapsed"))
        accessory
        Button(action: toggle) {
          Image(systemName: "chevron.down")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .rotationEffect(.degrees(isOpen ? 180 : 0))
            .frame(width: 24, height: 32)
            .contentShape(.rect)
        }
        .accessibilityHidden(true)
      }
      .buttonStyle(.plain)
      if isOpen {
        content
          .padding(.leading, 46)
          .padding(.trailing, 6)
          .padding(.top, 4)
          .padding(.bottom, 16)
          .transition(.opacity)
      }
    }
    .padding(.horizontal, 12)
    .clipped()
  }

  private func toggle() {
    withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
      if cloud.openForms.remove(id) == nil { cloud.openForms.insert(id) }
    }
  }
}

/// A service that can be added. Opening it shows what it needs.
private struct ProviderRow: View {
  @Environment(TorrentStore.self) private var store
  @Environment(CloudStore.self) private var cloud
  let provider: CloudProvider

  var body: some View {
    ExpandingRow(id: provider.id, provider: provider, action: Text("Add \(provider.title)")) {
      Text(provider.title).fontWeight(.medium)
    } accessory: {
    } content: {
      ConnectionForm(provider: provider) {
        cloud.openForms.remove(provider.id)
        store.sidebarSelection = .cloudAccount($0.id)
      }
    }
  }
}

private struct ConnectionRow: View {
  @Environment(TorrentStore.self) private var store
  @Environment(CloudStore.self) private var cloud
  let account: CloudAccount

  var body: some View {
    let active = store.unfinished(in: account.id).count + (store.media?.unfinished(in: account.id).count ?? 0)
    ExpandingRow(id: account.id.uuidString, provider: account.provider, action: Text("Edit \(account.name)")) {
      VStack(alignment: .leading, spacing: 2) {
        Text(account.name).fontWeight(.medium)
        Text(active > 0 ? String(localized: "\(active) downloads on their way") : account.detail)
          .font(.callout)
          .foregroundStyle(.secondary)
      }
      .lineLimit(1)
    } accessory: {
      Button("Browse") { store.sidebarSelection = .cloudAccount(account.id) }.buttonStyle(.bordered)
      ConnectionMenu(account: account)
    } content: {
      ConnectionForm(changing: account) { _ in cloud.openForms.remove(account.id.uuidString) }
    }
  }
}

extension CloudAccount {
  /// Which part of the service it is, without anything secret.
  var detail: String {
    let place = [CloudField.bucket, .host].map { self[$0] }.first { !$0.isEmpty }
    return [name == provider.title ? nil : provider.title, place].compactMap { $0 }.joined(separator: " · ")
  }
}

/// What can be done with a connection as a whole.
struct ConnectionMenu: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Environment(CloudStore.self) private var cloud
  let account: CloudAccount
  @State private var isRemoving = false
  @State private var problem: String?

  var body: some View {
    let active = store.unfinished(in: account.id).count + (store.media?.unfinished(in: account.id).count ?? 0)
    Menu("More", systemImage: "ellipsis.circle") {
      Button("Edit Connection…", systemImage: "pencil") { store.editConnection(account.id) }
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
