import Foundation

/// What's moving right now, with combined progress, for the Dock icon and the Live Activity.
///
/// Uploading has no natural end, so its progress runs toward the transfer's seeding goal, or
/// toward sharing as much as was downloaded (a ratio of 1) when it has none.
public struct ActiveTransfers: Sendable, Equatable {
  public enum Direction: Sendable { case download, upload }

  public struct Item: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var direction: Direction
    /// 0…1, or nil while a magnet link's size is still unknown.
    public var progress: Double?
    public var rate: Double
    /// Bytes this transfer adds to the combined progress, or 0 if that isn't known.
    public var goal: Double

    public init(id: String, name: String, direction: Direction, progress: Double?, rate: Double, goal: Double) {
      self.id = id
      self.name = name
      self.direction = direction
      self.progress = progress.map(ActiveTransfers.clamp)
      self.rate = rate
      self.goal = max(goal, 0)
    }
  }

  /// Uploads slower than this don't count as uploading.
  public static let minimumUploadRate: Double = 1024

  /// Downloads first, then uploads, each in the order given.
  public let items: [Item]

  /// - Parameter recentUploads: Transfers that uploaded a moment ago. They still count, so a short
  ///   pause between requests doesn't make the icon flicker.
  /// - Parameter others: Downloads that aren't torrents.
  public init(_ torrents: [TorrentSnapshot], recentUploads: Set<TorrentID> = [], others: [Item] = []) {
    let downloads = torrents.filter { $0.activity == .downloading || $0.activity == .fetchingMetadata }.map {
      Item(
        id: $0.id.rawValue, name: $0.name, direction: .download, progress: $0.hasMetadata ? $0.progress : nil,
        rate: $0.downloadRate, goal: $0.hasMetadata ? Double($0.wantedSize) : 0)
    }
    let uploads = torrents.filter { Self.isUploading($0) || ($0.activity == .seeding && recentUploads.contains($0.id)) }.map {
      let goalRatio = $0.ratioLimit.flatMap { $0 > 0 ? $0 : nil } ?? 1
      return Item(
        id: $0.id.rawValue, name: $0.name, direction: .upload, progress: $0.ratio / goalRatio, rate: $0.uploadRate,
        goal: Double($0.completedSize) * goalRatio)
    }
    items = downloads + others + uploads
  }

  public static func isUploading(_ torrent: TorrentSnapshot) -> Bool {
    torrent.activity == .seeding && torrent.uploadRate >= minimumUploadRate
  }

  public var isEmpty: Bool { items.isEmpty }
  public var isDownloading: Bool { items.first?.direction == .download }

  /// Combined progress of every download, weighted by size, or of every upload when nothing is
  /// downloading. Nil while no size is known yet.
  public var progress: Double? {
    let counted = items.filter { $0.direction == items.first?.direction && $0.progress != nil }
    guard !counted.isEmpty else { return nil }
    let goal = counted.reduce(0) { $0 + $1.goal }
    guard goal > 0 else { return Self.clamp(counted.reduce(0) { $0 + ($1.progress ?? 0) } / Double(counted.count)) }
    return Self.clamp(counted.reduce(0) { $0 + ($1.progress ?? 0) * $1.goal } / goal)
  }

  /// Combined speed of the downloads.
  public var downloadRate: Double { items.filter { $0.direction == .download }.reduce(0) { $0 + $1.rate } }

  /// Seconds until every download whose size is known is done, or nil if nothing is arriving.
  public var eta: Double? {
    let sized = items.filter { $0.direction == .download && $0.progress != nil && $0.goal > 0 }
    let remaining = sized.reduce(0) { $0 + $1.goal * (1 - ($1.progress ?? 0)) }
    let rate = sized.reduce(0) { $0 + $1.rate }
    return rate >= 1 && remaining >= 1 ? remaining / rate : nil
  }

  private static func clamp(_ value: Double) -> Double { value.isFinite ? min(max(value, 0), 1) : 0 }
}
