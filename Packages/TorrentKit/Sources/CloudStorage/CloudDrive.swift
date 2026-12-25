import Foundation

/// One connected service. Every path starts at the connection's top folder.
public protocol CloudDrive: Sendable {
  func list(_ folder: String) async throws -> [CloudItem]
  func createFolder(_ path: String) async throws
  /// Deletes a file, or a folder with everything in it.
  func delete(_ item: CloudItem) async throws
  /// Starts a file, replacing one that's already there. Folders on the way are created.
  /// - Parameters:
  ///   - size: How large it will be, where that's known. Some services need it for large files.
  ///   - checkpoint: Where an earlier writer for the same file left off.
  ///   - progress: Gets the bytes sent so far, which go back when part of it has to be sent again.
  func write(to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void) async throws
    -> any CloudWriter
  /// Reads part of a file, for playing it without downloading it.
  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data
  /// Lets go of connections that are kept open.
  func close() async
}

extension CloudDrive {
  public func close() async {}

  /// An SFTP server's key, to recognize it next time.
  public var sftpHostKey: String? { get async { await (self as? SFTPDrive)?.hostKey } }

  /// Makes sure files can really be saved here: looks around, then uploads and deletes a tiny file.
  /// Returns whether deleting works, which some keys aren't allowed to do.
  public func validate() async throws -> Bool {
    _ = try await list("")
    let name = "swifttorrent-test-\(UUID().uuidString.prefix(8).lowercased()).txt"
    let file = FileManager.default.temporaryDirectory.appending(path: name)
    try Data("SwiftTorrent checked that it can save files here. You can delete this file.\n".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    do {
      try await upload(file, to: name) { _ in }
    } catch CloudError.accessDenied {
      throw CloudError.readOnly
    }
    do {
      let item = try await list("").first { $0.name == name } ?? CloudItem(path: name, isFolder: false)
      try await delete(item)
      return true
    } catch CloudError.accessDenied {
      return false
    }
  }
}

extension CloudAccount {
  /// Opens a connection with this account's keys. Nothing is sent until it's used.
  public func makeDrive() throws -> any CloudDrive {
    if let field = missingField { throw CloudError.missingField(field) }
    return switch provider {
    case .backblaze, .r2, .s3, .gcs: S3Drive(self)
    case .azure: AzureDrive(self)
    case .box: BoxDrive(self)
    case .oneDrive: OneDriveDrive(self)
    case .ftp: FTPDrive(self)
    case .sftp: SFTPDrive(self)
    }
  }
}
