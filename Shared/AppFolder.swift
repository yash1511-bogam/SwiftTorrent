import Foundation

/// The app's own folders. It was first called SwiftTorrent, so a folder that still has that name is renamed
/// the first time it's needed, with everything in it.
enum AppFolder {
  /// Transfers, feeds, cloud connections and web downloads.
  static let library = folder("Swirl", formerly: "SwiftTorrent", in: URL.applicationSupportDirectory)

  static func folder(_ name: String, formerly oldName: String, in base: URL) -> URL {
    let new = base.appending(path: name, directoryHint: .isDirectory), old = base.appending(path: oldName, directoryHint: .isDirectory)
    let files = FileManager.default
    guard files.fileExists(atPath: old.path), !files.fileExists(atPath: new.path) else { return new }
    do { try files.moveItem(at: old, to: new) } catch {
      // Keep using it under its old name rather than start without the person's transfers. If another
      // process renamed it in the meantime, the new one is there.
      return files.fileExists(atPath: new.path) ? new : old
    }
    return new
  }
}
