import Foundation

/// What a torrent is doing right now.
public enum TorrentActivity: String, Sendable, Codable, CaseIterable {
  case checking
  case fetchingMetadata
  case downloading
  case seeding
  case paused
  case stopped
  case queuedForDownload
  case queuedForSeeding
  case error

  public var isActive: Bool {
    switch self {
    case .checking, .fetchingMetadata, .downloading, .seeding: true
    default: false
    }
  }

  public var isQueued: Bool { self == .queuedForDownload || self == .queuedForSeeding }
}

/// How a transfer competes with other transfers for queue slots, bandwidth and peers.
public enum TransferPriority: Int, Sendable, Codable, CaseIterable, Comparable, Identifiable {
  case low = 1
  case normal = 2
  case high = 4
  case highest = 8

  public var id: Int { rawValue }
  /// Relative share of limited bandwidth (8 : 4 : 2 : 1).
  public var weight: Double { Double(rawValue) }
  /// Scales connection and upload-slot limits.
  public var connectionScale: Double {
    switch self {
    case .low: 0.6
    case .normal: 1
    case .high: 1.25
    case .highest: 1.5
    }
  }

  public static func < (lhs: TransferPriority, rhs: TransferPriority) -> Bool { lhs.rawValue < rhs.rawValue }
}

public enum PeerSource: String, Sendable, Codable {
  case tracker, dht, pex, lpd, incoming, manual, resume
}

public enum EncryptionMode: String, Sendable, Codable, CaseIterable {
  /// Prefer encrypted connections but accept plaintext peers.
  case prefer
  /// Only encrypted connections.
  case require
  /// Plaintext only.
  case disabled
}

/// A lightweight, frequently refreshed summary used by lists, widgets and the menu bar.
public struct TorrentSnapshot: Sendable, Identifiable, Hashable {
  public var id: TorrentID
  public var name: String
  public var activity: TorrentActivity
  public var hasMetadata: Bool
  /// Progress of the wanted data, 0…1.
  public var progress: Double
  /// Progress of a recheck, when checking.
  public var checkProgress: Double?
  /// Size of the wanted files.
  public var wantedSize: Int64
  /// Size of every file in the torrent.
  public var totalSize: Int64
  public var completedSize: Int64
  public var downloadRate: Double
  public var uploadRate: Double
  public var eta: TimeInterval?
  public var connectedSeeds: Int
  public var connectedPeers: Int
  public var swarmSeeds: Int?
  public var swarmLeechers: Int?
  public var uploadedTotal: Int64
  public var downloadedTotal: Int64
  public var ratio: Double
  public var addedDate: Date
  public var completedDate: Date?
  public var savePath: String
  public var errorMessage: String?
  public var isPrivate: Bool
  public var labels: [String]
  public var trackerHosts: [String]
  public var isSequential: Bool
  public var isForceStarted: Bool
  public var queuePosition: Int
  public var availability: Double
  public var infoHashV1: String?
  public var infoHashV2: String?
  public var version: TorrentVersion?
  public var downloadLimit: Int?
  public var uploadLimit: Int?
  public var magnetURI: String
  public var priority: TransferPriority
  /// The upload ratio at which seeding stops, if the transfer has one.
  public var ratioLimit: Double?

  public var isComplete: Bool { hasMetadata && progress >= 1 }
  /// Where files go instead of this Mac.
  public var destination: String?
  /// Why nothing is moving, when that's expected to pass by itself.
  public var notice: String?
  public var isStalled: Bool { activity == .downloading && downloadRate < 1 && connectedPeers + connectedSeeds == 0 }
}

public struct FileSnapshot: Sendable, Identifiable, Hashable {
  public var id: Int { index }
  public var index: Int
  public var path: [String]
  public var length: Int64
  public var progress: Double
  public var priority: FilePriority
  public var name: String { path.last ?? "" }

  public init(index: Int, path: [String], length: Int64, progress: Double, priority: FilePriority) {
    self.index = index
    self.path = path
    self.length = length
    self.progress = progress
    self.priority = priority
  }
}

public struct PeerSnapshot: Sendable, Identifiable, Hashable {
  public var id: String { address.description }
  public var address: PeerAddress
  public var client: String
  public var progress: Double
  public var downloadRate: Double
  public var uploadRate: Double
  public var downloaded: Int64
  public var uploaded: Int64
  public var isEncrypted: Bool
  public var isIncoming: Bool
  public var source: PeerSource
  public var isChokingUs: Bool
  public var isInterestedInUs: Bool
  public var amChoking: Bool
  public var amInterested: Bool
  public var isSnubbed: Bool
  public var isSeed: Bool
  public var connectedSince: Date

  /// The compact status flags shown in the peers table (similar to other clients).
  public var flags: String {
    var f = ""
    if amInterested && !isChokingUs { f += "D" } else if amInterested { f += "d" }
    if isInterestedInUs && !amChoking { f += "U" } else if isInterestedInUs { f += "u" }
    if isEncrypted { f += "E" }
    if isIncoming { f += "I" }
    if isSnubbed { f += "S" }
    switch source {
    case .dht: f += "H"
    case .pex: f += "X"
    case .lpd: f += "L"
    default: break
    }
    return f
  }
}

public struct PieceMapSnapshot: Sendable, Hashable {
  public var pieceCount: Int
  public var pieceLength: Int
  public var have: Bitfield
  public var downloading: [Int: Double]
  public var availability: [UInt16]
  public var verifiedCount: Int { have.setCount }
}

public struct ActivityEvent: Sendable, Identifiable, Hashable {
  public enum Kind: String, Sendable { case info, warning, error }
  public var id = UUID()
  public var date: Date
  public var kind: Kind
  public var message: String
}

public struct SpeedSample: Sendable, Hashable {
  public var date: Date
  public var download: Double
  public var upload: Double
}

/// The full detail of one torrent, fetched on demand by the inspector.
public struct TorrentDetails: Sendable {
  public var snapshot: TorrentSnapshot
  public var files: [FileSnapshot]
  public var peers: [PeerSnapshot]
  public var trackers: [TrackerStatus]
  public var pieces: PieceMapSnapshot?
  public var events: [ActivityEvent]
  public var speedHistory: [SpeedSample]
  public var comment: String?
  public var createdBy: String?
  public var creationDate: Date?
  public var pieceLength: Int?
  public var contentURL: URL?
  public var wastedBytes: Int64
  public var hashFailures: Int
}

public struct SessionStatistics: Sendable, Hashable {
  public var downloadRate: Double = 0
  public var uploadRate: Double = 0
  public var sessionDownloaded: Int64 = 0
  public var sessionUploaded: Int64 = 0
  public var allTimeDownloaded: Int64 = 0
  public var allTimeUploaded: Int64 = 0
  public var dhtNodes = 0
  public var listenPort: UInt16 = 0
  public var isListening = false
  public var alternativeSpeedsActive = false
  /// Whether the alternative speed schedule currently applies.
  public var isScheduleActive = false
  public var connectedPeers = 0
  public init() {}
}

public enum SessionEvent: Sendable {
  case added(TorrentID)
  case removed(TorrentID)
  case metadataReceived(TorrentID, name: String)
  case completed(TorrentID, name: String)
  case failed(TorrentID, name: String, message: String)
}

public struct SpeedSchedule: Sendable, Codable, Hashable {
  /// Minutes after midnight.
  public var start: Int
  public var end: Int
  /// Weekdays (1 = Sunday … 7 = Saturday) when the schedule applies.
  public var days: Set<Int>

  public init(start: Int = 9 * 60, end: Int = 17 * 60, days: Set<Int> = [2, 3, 4, 5, 6]) {
    self.start = start
    self.end = end
    self.days = days
  }

  public func isActive(at date: Date, calendar: Calendar = .current) -> Bool {
    let components = calendar.dateComponents([.weekday, .hour, .minute], from: date)
    guard let weekday = components.weekday, days.contains(weekday) else { return false }
    let minute = (components.hour ?? 0) * 60 + (components.minute ?? 0)
    return start <= end ? (minute >= start && minute < end) : (minute >= start || minute < end)
  }
}

/// Engine settings. The app owns persistence (UserDefaults) and pushes changes in.
public struct SessionConfiguration: Sendable, Codable, Hashable {
  public var listenPort: UInt16 = 51413
  public var randomizePortOnLaunch = false
  public var downloadDirectory: URL
  public var downloadLimit: Int?
  public var uploadLimit: Int?
  public var alternativeDownloadLimit: Int? = 512 * 1024
  public var alternativeUploadLimit: Int? = 64 * 1024
  public var alternativeSpeedsEnabled = false
  public var schedule: SpeedSchedule?
  public var maxActiveDownloads = 5
  public var maxActiveSeeds = 10
  public var maxActiveTorrents = 15
  public var maxConnections = 400
  public var maxConnectionsPerTorrent = 80
  public var uploadSlotsPerTorrent = 6
  public var encryption: EncryptionMode = .prefer
  public var dhtEnabled = true
  public var pexEnabled = true
  public var lpdEnabled = true
  public var announceToAllTiers = true
  public var defaultRatioLimit: Double?
  public var defaultSeedTimeLimitMinutes: Int?
  public var startTorrentsAutomatically = true
  public var preallocateFiles = false

  public init(downloadDirectory: URL) {
    self.downloadDirectory = downloadDirectory
  }

  public var effectiveDownloadLimit: Int? { alternativeSpeedsEnabled ? alternativeDownloadLimit : downloadLimit }
  public var effectiveUploadLimit: Int? { alternativeSpeedsEnabled ? alternativeUploadLimit : uploadLimit }
}

/// Options when adding a torrent.
public struct AddTorrentOptions: Sendable {
  public var saveDirectory: URL?
  /// Somewhere other than this Mac, which `TorrentSession.setDestinations` knows how to reach. Nothing is
  /// saved here then.
  public var destination: String?
  public var startPaused = false
  public var sequential = false
  public var filePriorities: [Int: FilePriority] = [:]
  public var labels: [String] = []
  public var priority: TransferPriority = .normal
  public var skipHashCheck = false
  public init() {}
}
