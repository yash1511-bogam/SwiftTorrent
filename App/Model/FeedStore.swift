import Foundation
import Observation
import OSLog
import TorrentEngine

struct Feed: Codable, Identifiable, Hashable {
  var id = UUID()
  var url: URL
  var title: String
  /// Items whose titles contain all of these words are downloaded automatically.
  var autoDownloadFilter: String = ""
  var lastRefreshed: Date?
}

struct FeedItem: Codable, Identifiable, Hashable {
  var id: String
  var feedID: UUID
  var title: String
  var link: URL?
  var torrentURL: String?
  var published: Date?
  var size: Int64?
  var isRead = false
  var isDownloaded = false
}

/// RSS and Atom subscriptions with optional automatic downloading.
@Observable
@MainActor
final class FeedStore {
  private(set) var feeds: [Feed] = []
  private(set) var items: [UUID: [FeedItem]] = [:]
  private(set) var isRefreshing = false
  var lastError: String?

  @ObservationIgnored private let store: TorrentStore
  @ObservationIgnored private let storageURL: URL
  @ObservationIgnored private var refreshTask: Task<Void, Never>?
  @ObservationIgnored private let logger = Logger(subsystem: "SwiftTorrent", category: "Feeds")

  private struct Archive: Codable {
    var feeds: [Feed]
    var items: [UUID: [FeedItem]]
  }

  init(store: TorrentStore, storageURL: URL) {
    self.store = store
    self.storageURL = storageURL
  }

  func start() {
    if let data = try? Data(contentsOf: storageURL), let archive = try? JSONDecoder().decode(Archive.self, from: data) {
      feeds = archive.feeds
      items = archive.items
    }
    refreshTask = Task { [weak self] in
      while !Task.isCancelled {
        await self?.refreshAll()
        try? await Task.sleep(for: .seconds(30 * 60))
      }
    }
  }

  var unreadCount: Int { items.values.reduce(0) { $0 + $1.filter { !$0.isRead }.count } }
  func unreadCount(for id: UUID) -> Int { items[id]?.filter { !$0.isRead }.count ?? 0 }

  func items(for selection: UUID?) -> [FeedItem] {
    let list = selection.map { items[$0] ?? [] } ?? items.values.flatMap { $0 }
    return list.sorted { ($0.published ?? .distantPast) > ($1.published ?? .distantPast) }
  }

  func feed(_ id: UUID) -> Feed? { feeds.first { $0.id == id } }

  func addFeed(url: URL, filter: String) async {
    guard !feeds.contains(where: { $0.url == url }) else { return }
    var feed = Feed(url: url, title: url.host ?? url.absoluteString, autoDownloadFilter: filter)
    feeds.append(feed)
    await refresh(&feed)
    save()
  }

  func remove(_ id: UUID) {
    feeds.removeAll { $0.id == id }
    items[id] = nil
    save()
  }

  func updateFilter(_ id: UUID, filter: String) {
    guard let index = feeds.firstIndex(where: { $0.id == id }) else { return }
    feeds[index].autoDownloadFilter = filter
    save()
  }

  func refreshAll() async {
    guard !feeds.isEmpty, !isRefreshing else { return }
    isRefreshing = true
    defer { isRefreshing = false }
    for index in feeds.indices {
      var feed = feeds[index]
      await refresh(&feed)
    }
    save()
  }

  private func refresh(_ feed: inout Feed) async {
    do {
      let (data, _) = try await URLSession.shared.data(from: feed.url)
      let parsed = FeedParser.parse(data)
      if let title = parsed.title, !title.isEmpty { feed.title = title }
      feed.lastRefreshed = Date()
      var existing = Dictionary(uniqueKeysWithValues: (items[feed.id] ?? []).map { ($0.id, $0) })
      var newItems: [FeedItem] = []
      for entry in parsed.items {
        let id = entry.guid ?? entry.torrentURL ?? entry.title
        if existing[id] != nil { continue }
        let item = FeedItem(
          id: id, feedID: feed.id, title: entry.title, link: entry.link.flatMap(URL.init(string:)),
          torrentURL: entry.torrentURL, published: entry.published, size: entry.size)
        existing[id] = item
        newItems.append(item)
      }
      items[feed.id] = Array(existing.values.sorted { ($0.published ?? .distantPast) > ($1.published ?? .distantPast) }.prefix(300))
      if let index = feeds.firstIndex(where: { $0.id == feed.id }) { feeds[index] = feed }
      applyRules(to: newItems, feed: feed)
      lastError = nil
    } catch {
      lastError = String(localized: "Couldn’t refresh “\(feed.title)”: \(error.localizedDescription)")
      logger.error("\(self.lastError ?? "", privacy: .public)")
    }
  }

  private func applyRules(to newItems: [FeedItem], feed: Feed) {
    let words = feed.autoDownloadFilter.lowercased().split(separator: " ").map(String.init)
    guard !words.isEmpty else { return }
    for item in newItems where words.allSatisfy({ item.title.lowercased().contains($0) }) {
      download(item, isAutomatic: true)
    }
  }

  /// - Parameter isAutomatic: Whether a feed's rule chose it, rather than the person, who then isn't
  ///   asked where to save it.
  func download(_ item: FeedItem, isAutomatic: Bool = false) {
    guard let target = item.torrentURL ?? item.link?.absoluteString else { return }
    if target.lowercased().hasPrefix("magnet:") {
      var options = AddTorrentOptions()
      if isAutomatic { options.saveDirectory = store.settings.downloadFolder }
      store.addMagnet(target, options: options)
    } else if let url = URL(string: target) {
      Task { await store.downloadTorrent(from: url, isAutomatic: isAutomatic) }
    }
    mark(item, read: true, downloaded: true)
  }

  func mark(_ item: FeedItem, read: Bool, downloaded: Bool? = nil) {
    guard var list = items[item.feedID], let index = list.firstIndex(where: { $0.id == item.id }) else { return }
    list[index].isRead = read
    if let downloaded { list[index].isDownloaded = downloaded }
    items[item.feedID] = list
    save()
  }

  func markAllRead(_ feedID: UUID?) {
    for id in feedID.map({ [$0] }) ?? Array(items.keys) {
      items[id] = items[id]?.map { var item = $0; item.isRead = true; return item }
    }
    save()
  }

  private func save() {
    guard let data = try? JSONEncoder().encode(Archive(feeds: feeds, items: items)) else { return }
    try? FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: storageURL, options: .atomic)
  }
}

/// Parses RSS 2.0 and Atom feeds, including torrent-specific extensions.
final class FeedParser: NSObject, XMLParserDelegate {
  struct Entry {
    var title = ""
    var link: String?
    var guid: String?
    var torrentURL: String?
    var published: Date?
    var size: Int64?
  }

  private(set) var title: String?
  private(set) var items: [Entry] = []
  private var current: Entry?
  private var text = ""
  private var depthInItem = 0

  static func parse(_ data: Data) -> (title: String?, items: [Entry]) {
    let delegate = FeedParser()
    let parser = XMLParser(data: data)
    parser.delegate = delegate
    parser.shouldResolveExternalEntities = false
    parser.parse()
    return (delegate.title, delegate.items)
  }

  private static let rfc822: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
    return formatter
  }()

  func parser(
    _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
    attributes: [String: String] = [:]
  ) {
    text = ""
    let element = name.lowercased()
    if element == "item" || element == "entry" {
      current = Entry()
      return
    }
    guard current != nil else { return }
    if element == "enclosure", let url = attributes["url"] {
      if attributes["type"]?.contains("bittorrent") ?? true || url.hasSuffix(".torrent") { current?.torrentURL = url }
      if let length = attributes["length"].flatMap(Int64.init) { current?.size = length }
    }
    if element == "link", let href = attributes["href"] {
      if attributes["rel"] == "enclosure" || href.hasPrefix("magnet:") || href.hasSuffix(".torrent") {
        current?.torrentURL = href
      } else {
        current?.link = href
      }
    }
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

  func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let element = name.lowercased()
    if element == "item" || element == "entry" {
      if let current, !current.title.isEmpty, current.torrentURL != nil || current.link != nil { items.append(current) }
      current = nil
      return
    }
    guard current != nil else {
      if element == "title", title == nil { title = value }
      return
    }
    switch element {
    case "title": current?.title = value
    case "link" where !value.isEmpty:
      if value.hasPrefix("magnet:") || value.hasSuffix(".torrent") { current?.torrentURL = value } else { current?.link = value }
    case "guid", "id": current?.guid = value
    case "pubdate", "published", "updated": current?.published = Self.rfc822.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    case "torrent:magneturi", "magneturi": current?.torrentURL = value
    case "torrent:contentlength", "contentlength", "size": current?.size = Int64(value)
    default: break
    }
  }
}
