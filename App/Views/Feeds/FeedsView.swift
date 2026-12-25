import SwiftUI

struct FeedsView: View {
  @Environment(TorrentStore.self) private var store
  @Environment(FeedStore.self) private var feeds

  private var selectedFeedID: UUID? {
    if case .feed(let id) = store.sidebarSelection { return id }
    return nil
  }

  var body: some View {
    @Bindable var store = store
    let items = feeds.items(for: selectedFeedID).filter {
      store.searchText.isEmpty || $0.title.localizedStandardContains(store.searchText)
    }
    Group {
      if feeds.feeds.isEmpty {
        ContentUnavailableView {
          Label("No Feeds", systemImage: "dot.radiowaves.up.forward")
        } description: {
          Text("Subscribe to an RSS or Atom feed to see new torrents as they’re published.")
        } actions: {
          Button("Add Feed…") { store.isAddingFeed = true }
            .controlSize(.large)
        }
      } else if items.isEmpty {
        ContentUnavailableView("No Items", systemImage: "tray", description: Text("New items appear when the feed updates."))
      } else {
        List(items) { item in
          FeedItemRow(item: item, feedTitle: feeds.feed(item.feedID)?.title ?? "")
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
      }
    }
    .safeAreaInset(edge: .bottom) {
      if let id = selectedFeedID, let feed = feeds.feed(id) {
        FeedRuleBar(feed: feed)
          .padding(.horizontal, 16)
          .padding(.bottom, 12)
      }
    }
    .toolbar {
      ToolbarItemGroup(placement: .primaryAction) {
        Button("Add Feed", systemImage: "plus") { store.isAddingFeed = true }
        Button("Refresh Feeds", systemImage: "arrow.clockwise") { Task { await feeds.refreshAll() } }
          .disabled(feeds.isRefreshing)
        Button("Mark All as Read", systemImage: "checkmark") { feeds.markAllRead(selectedFeedID) }
      }
    }
    .sheet(isPresented: $store.isAddingFeed) { AddFeedSheet() }
    .alert("Feed Error", isPresented: Binding(get: { feeds.lastError != nil }, set: { if !$0 { feeds.lastError = nil } })) {
      Button("OK") { feeds.lastError = nil }
    } message: {
      Text(feeds.lastError ?? "")
    }
  }
}

private struct FeedItemRow: View {
  @Environment(FeedStore.self) private var feeds
  let item: FeedItem
  let feedTitle: String

  var body: some View {
    HStack(spacing: 12) {
      Circle()
        .fill(item.isRead ? Color.clear : Color.accentColor)
        .frame(width: 8, height: 8)
        .accessibilityLabel(item.isRead ? "" : "Unread")
      VStack(alignment: .leading, spacing: 3) {
        Text(item.title)
          .fontWeight(item.isRead ? .regular : .semibold)
          .lineLimit(2)
        HStack(spacing: 6) {
          Text(feedTitle)
          if let date = item.published {
            Text("·")
            Text(date, format: .relative(presentation: .named))
          }
          if let size = item.size {
            Text("·")
            Text(Format.bytes(size))
          }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      Spacer()
      if item.isDownloaded {
        Label("Added", systemImage: "checkmark.circle.fill")
          .labelStyle(.iconOnly)
          .foregroundStyle(.green)
      } else {
        Button(String(localized: "Download (button)", defaultValue: "Download", comment: "Downloads a feed item. “Download” on its own is a speed label.")) {
          feeds.download(item)
        }
          .buttonStyle(.glass)
          .disabled(item.torrentURL == nil && item.link == nil)
      }
    }
    .padding(.vertical, 4)
    .contextMenu {
      Button(item.isRead ? "Mark as Unread" : "Mark as Read") { feeds.mark(item, read: !item.isRead) }
      if let link = item.link {
        Button("Open in Browser") { NSWorkspace.shared.open(link) }
      }
    }
  }
}

private struct FeedRuleBar: View {
  @Environment(FeedStore.self) private var feeds
  @Environment(TorrentStore.self) private var store
  let feed: Feed
  @State private var filter = ""

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "bolt.fill")
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      TextField("Automatically download items containing…", text: $filter)
        .textFieldStyle(.plain)
        .onSubmit { feeds.updateFilter(feed.id, filter: filter) }
      Button("Unsubscribe", role: .destructive) {
        feeds.remove(feed.id)
        store.sidebarSelection = .feeds
      }
      .buttonStyle(.borderless)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
    .glassEffect(.regular, in: .capsule)
    .onAppear { filter = feed.autoDownloadFilter }
    .onChange(of: feed.id) { filter = feed.autoDownloadFilter }
  }
}

private struct AddFeedSheet: View {
  @Environment(FeedStore.self) private var feeds
  @Environment(\.dismiss) private var dismiss
  @State private var address = ""
  @State private var filter = ""

  var body: some View {
    NavigationStack {
      Form {
        TextField("Feed URL", text: $address, prompt: Text("https://example.org/rss"))
        TextField("Auto-Download", text: $filter, prompt: Text("Optional keywords"))
      }
      .formStyle(.grouped)
      .navigationTitle("Add Feed")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Subscribe") {
            guard let url = URL(string: address.trimmingCharacters(in: .whitespaces)) else { return }
            let filter = self.filter
            Task { await feeds.addFeed(url: url, filter: filter) }
            dismiss()
          }
          .disabled(URL(string: address)?.scheme?.hasPrefix("http") != true)
        }
      }
    }
    .frame(width: 440, height: 220)
  }
}
