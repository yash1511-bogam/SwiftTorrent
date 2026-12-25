import CloudStorage
import Foundation
import TorrentEngine

/// A folder in one of the connected cloud services.
struct CloudLocation: Codable, Hashable {
  var account: UUID
  /// "" for the connection's top folder.
  var path: String

  /// How the torrent engine keeps it: "account/path".
  var text: String { path.isEmpty ? account.uuidString : "\(account.uuidString)/\(path)" }

  init(account: UUID, path: String) {
    self.account = account
    self.path = path
  }

  init?(text: String) {
    let parts = text.split(separator: "/", maxSplits: 1)
    guard let first = parts.first, let account = UUID(uuidString: String(first)) else { return nil }
    self.init(account: account, path: parts.count > 1 ? String(parts[1]) : "")
  }
}

/// Where a download goes: a folder on this Mac, or straight to the cloud without being saved here.
enum SaveLocation: Hashable {
  case folder(URL)
  case cloud(CloudLocation)

  var cloud: CloudLocation? { if case .cloud(let location) = self { location } else { nil } }
}

extension AddTorrentOptions {
  mutating func save(to location: SaveLocation) {
    switch location {
    case .folder(let url): saveDirectory = url
    case .cloud(let location): destination = location.text
    }
  }
}

extension TorrentSnapshot {
  var cloud: CloudLocation? { destination.flatMap(CloudLocation.init(text:)) }
}
