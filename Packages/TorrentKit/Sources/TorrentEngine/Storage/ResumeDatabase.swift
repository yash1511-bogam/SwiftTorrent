import Foundation
import OSLog
import SQLite3

/// Everything needed to restore a torrent across launches.
struct ResumeState: Codable, Sendable {
  enum UserState: String, Codable, Sendable { case active, paused, stopped }

  var name: String
  var savePath: String
  var have: Data?
  var pieceCount: Int?
  var filePriorities: [Int]?
  var renames: [Int: [String]] = [:]
  var userState: UserState = .active
  var forceStart = false
  var sequential = false
  var addedDate = Date()
  var completedDate: Date?
  var uploadedTotal: Int64 = 0
  var downloadedTotal: Int64 = 0
  var labels: [String] = []
  var downloadLimit: Int?
  var uploadLimit: Int?
  var trackers: [[String]] = []
  var peers: [PeerAddress] = []
  var queuePosition = 0
  var seedingSeconds: Double = 0
  var activeSeconds: Double = 0
  var ratioLimit: Double?
  var seedTimeLimitMinutes: Int?
  var errorMessage: String?
  var magnetURI: String?
  /// False while running; true after a clean stop. A torrent found running at launch was
  /// interrupted (crash, power loss), so pieces written after the last save are recovered.
  var cleanlyStopped: Bool?
  /// Transfer priority (raw `TransferPriority`); nil means normal.
  var priority: Int?
  /// Where files go instead of `savePath`, in the app's own words, and what has arrived there.
  var destination: String?
  var stream: StreamProgress?
}

struct StoredTorrent: Sendable {
  var id: TorrentID
  var metainfo: Data?
  var rawInfo: Data?
  var resume: ResumeState
}

/// The torrent library, stored in SQLite inside Application Support.
actor ResumeDatabase {
  private var db: OpaquePointer?
  private let logger = Logger(subsystem: "Swirl", category: "Database")
  private let encoder = JSONEncoder()
  private let decoder = JSONDecoder()

  init(url: URL) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    var handle: OpaquePointer?
    if sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK {
      db = handle
      _ = sqlite3_exec(handle, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;", nil, nil, nil)
      _ = sqlite3_exec(
        handle,
        """
        CREATE TABLE IF NOT EXISTS torrents (
          id TEXT PRIMARY KEY,
          metainfo BLOB,
          raw_info BLOB,
          resume BLOB NOT NULL,
          updated REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value BLOB);
        """, nil, nil, nil)
    } else {
      sqlite3_close(handle)
    }
  }

  func close() {
    sqlite3_close(db)
    db = nil
  }

  func loadAll() -> [StoredTorrent] {
    guard let db else { return [] }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, "SELECT id, metainfo, raw_info, resume FROM torrents", -1, &statement, nil) == SQLITE_OK else {
      return []
    }
    defer { sqlite3_finalize(statement) }
    var result: [StoredTorrent] = []
    while sqlite3_step(statement) == SQLITE_ROW {
      guard let idText = sqlite3_column_text(statement, 0) else { continue }
      let id = TorrentID(rawValue: String(cString: idText))
      let metainfo = Self.blob(statement, 1)
      let rawInfo = Self.blob(statement, 2)
      guard let resumeData = Self.blob(statement, 3), let resume = try? decoder.decode(ResumeState.self, from: resumeData) else {
        logger.error("Skipping unreadable resume record \(id.rawValue)")
        continue
      }
      result.append(StoredTorrent(id: id, metainfo: metainfo, rawInfo: rawInfo, resume: resume))
    }
    return result.sorted { $0.resume.queuePosition < $1.resume.queuePosition }
  }

  /// Puts a new transfer in the library.
  func add(id: TorrentID, metainfo: Data?, rawInfo: Data?, resume: ResumeState) {
    write("INSERT OR REPLACE INTO torrents (id, metainfo, raw_info, resume, updated) VALUES (?1, ?2, ?3, ?4, ?5)", id, metainfo, rawInfo, resume)
  }

  /// Records how far a transfer in the library has come. Transfers save themselves in the background, so this
  /// can arrive after one was removed, and must not bring it back.
  func save(id: TorrentID, metainfo: Data?, rawInfo: Data?, resume: ResumeState) {
    write(
      """
      UPDATE torrents SET metainfo = COALESCE(?2, metainfo), raw_info = COALESCE(?3, raw_info), resume = ?4, updated = ?5
      WHERE id = ?1
      """, id, metainfo, rawInfo, resume)
  }

  private func write(_ sql: String, _ id: TorrentID, _ metainfo: Data?, _ rawInfo: Data?, _ resume: ResumeState) {
    guard let db, let resumeData = try? encoder.encode(resume) else { return }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return }
    defer { sqlite3_finalize(statement) }
    sqlite3_bind_text(statement, 1, id.rawValue, -1, Self.transient)
    Self.bind(statement, 2, metainfo)
    Self.bind(statement, 3, rawInfo)
    Self.bind(statement, 4, resumeData)
    sqlite3_bind_double(statement, 5, Date().timeIntervalSince1970)
    if sqlite3_step(statement) != SQLITE_DONE {
      logger.error("Failed to save \(id.rawValue): \(String(cString: sqlite3_errmsg(db)))")
    }
  }

  func delete(id: TorrentID) {
    guard let db else { return }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, "DELETE FROM torrents WHERE id = ?", -1, &statement, nil) == SQLITE_OK else { return }
    defer { sqlite3_finalize(statement) }
    sqlite3_bind_text(statement, 1, id.rawValue, -1, Self.transient)
    sqlite3_step(statement)
  }

  func setValue(_ value: Data, for key: String) {
    guard let db else { return }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)", -1, &statement, nil) == SQLITE_OK
    else { return }
    defer { sqlite3_finalize(statement) }
    sqlite3_bind_text(statement, 1, key, -1, Self.transient)
    Self.bind(statement, 2, value)
    sqlite3_step(statement)
  }

  func value(for key: String) -> Data? {
    guard let db else { return nil }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, "SELECT value FROM settings WHERE key = ?", -1, &statement, nil) == SQLITE_OK else { return nil }
    defer { sqlite3_finalize(statement) }
    sqlite3_bind_text(statement, 1, key, -1, Self.transient)
    guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
    return Self.blob(statement, 0)
  }

  private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  private static func bind(_ statement: OpaquePointer?, _ index: Int32, _ data: Data?) {
    guard let data else {
      sqlite3_bind_null(statement, index)
      return
    }
    _ = data.withUnsafeBytes { raw in
      sqlite3_bind_blob(statement, index, raw.baseAddress, Int32(raw.count), transient)
    }
  }

  private static func blob(_ statement: OpaquePointer?, _ column: Int32) -> Data? {
    guard sqlite3_column_type(statement, column) != SQLITE_NULL, let bytes = sqlite3_column_blob(statement, column) else {
      return nil
    }
    return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
  }
}
