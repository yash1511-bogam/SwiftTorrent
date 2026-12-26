import Foundation

/// The services files can be saved to. Each one works with keys the person creates for SwiftTorrent.
/// Services that only offer a sign-in page aren't included.
public enum CloudProvider: String, Codable, Sendable, CaseIterable, Identifiable {
  case backblaze, r2, s3, azure, gcs, sftp, ftp, box, oneDrive

  public var id: String { rawValue }

  /// What it needs to connect, in the order it's asked for.
  public var fields: [CloudField] {
    switch self {
    case .backblaze: [.keyID, .secretKey, .bucket]
    case .r2: [.accountID, .keyID, .secretKey, .bucket]
    case .s3: [.keyID, .secretKey, .region, .bucket]
    case .gcs: [.keyID, .secretKey, .bucket]
    case .azure: [.accountName, .secretKey, .bucket]
    case .ftp: [.host, .port, .security, .username, .password]
    case .sftp: [.host, .port, .username, .password, .privateKey]
    case .box: [.clientID, .clientSecret, .enterpriseID]
    case .oneDrive: [.tenantID, .clientID, .clientSecret, .userEmail]
    }
  }

  /// Fields that can be left empty.
  public func isOptional(_ field: CloudField) -> Bool {
    switch (self, field) {
    case (_, .port), (.sftp, .password), (.sftp, .privateKey): true
    default: false
    }
  }
}

/// One piece of a connection's details.
public enum CloudField: String, Codable, Sendable, CaseIterable, Identifiable {
  case keyID, secretKey, accountID, accountName, region, bucket
  case host, port, security, username, password, privateKey
  case clientID, clientSecret, enterpriseID, tenantID, userEmail

  public var id: String { rawValue }

  /// Hidden while it's typed, and never shown again.
  public var isSecret: Bool {
    switch self {
    case .secretKey, .password, .privateKey, .clientSecret: true
    default: false
    }
  }

  /// Part of what signs in, so it isn't shown again once it's saved. The rest only says where files go.
  public var isCredential: Bool {
    switch self {
    case .region, .bucket, .host, .port, .security: false
    default: true
    }
  }
}

/// How an FTP connection is protected.
public enum FTPSecurity: String, Codable, Sendable, CaseIterable {
  /// Starts plain and switches to TLS before signing in. What most servers offer.
  case explicitTLS
  /// TLS from the first byte, usually on port 990.
  case implicitTLS
  /// The password and files can be read by anyone on the way.
  case none
}

/// A connected service. Only written to disk in a `SecretFile`, encrypted.
public struct CloudAccount: Codable, Sendable, Identifiable, Hashable {
  public var id: UUID
  public var provider: CloudProvider
  public var name: String
  private var values: [String: String]
  /// The SFTP server's key, saved the first time it's seen so an impostor can be told apart later.
  public var hostKey: String?
  public var added: Date

  public init(
    id: UUID = UUID(), provider: CloudProvider, name: String, values: [CloudField: String] = [:], hostKey: String? = nil, added: Date = .now
  ) {
    self.id = id
    self.provider = provider
    self.name = name
    self.values = Dictionary(uniqueKeysWithValues: values.map { ($0.key.rawValue, $0.value) })
    self.hostKey = hostKey
    self.added = added
  }

  public subscript(field: CloudField) -> String {
    get { (values[field.rawValue] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    set { values[field.rawValue] = newValue }
  }

  /// The first field that's needed but empty.
  public var missingField: CloudField? {
    if let field = provider.fields.first(where: { self[$0].isEmpty && !provider.isOptional($0) && $0 != .security }) { return field }
    if provider == .sftp, self[.password].isEmpty, self[.privateKey].isEmpty { return .password }
    return nil
  }
}

/// A file or folder in cloud storage.
public struct CloudItem: Codable, Sendable, Hashable, Identifiable {
  /// From the connection's top folder, such as "Films/Sintel.mp4". The top folder itself is "".
  public var path: String
  public var isFolder: Bool
  public var size: Int64?
  public var modified: Date?
  /// The service's own identifier, where it has one.
  public var remoteID: String?

  public var id: String { path }
  public var name: String { CloudPath.name(path) }

  public init(path: String, isFolder: Bool, size: Int64? = nil, modified: Date? = nil, remoteID: String? = nil) {
    self.path = path
    self.isFolder = isFolder
    self.size = size
    self.modified = modified
    self.remoteID = remoteID
  }
}

/// Paths in cloud storage: names separated by "/", without one at either end.
public enum CloudPath {
  public static func join(_ folder: String, _ name: String) -> String {
    folder.isEmpty ? name : name.isEmpty ? folder : folder + "/" + name
  }
  public static func name(_ path: String) -> String { path.split(separator: "/").last.map(String.init) ?? "" }
  public static func parent(_ path: String) -> String { path.split(separator: "/").dropLast().joined(separator: "/") }

  /// Whether a name works everywhere. Line breaks would even be read as commands by FTP servers.
  public static func isValidName(_ name: String) -> Bool {
    !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255 && !name.contains("/")
      && !name.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
  }

  /// A name that isn't taken: like Finder, a second "Clip.mp4" becomes "Clip 2.mp4".
  public static func available(_ name: String, among taken: some Sequence<String>) -> String {
    let taken = Set(taken.map { $0.lowercased() })
    guard taken.contains(name.lowercased()) else { return name }
    let ext = (name as NSString).pathExtension
    let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
    var number = 2
    while true {
      let next = ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
      if !taken.contains(next.lowercased()) { return next }
      number += 1
    }
  }

  /// Escapes everything but the characters no service treats specially.
  static func escape(_ text: String, keepingSlashes: Bool = true) -> String {
    var out = ""
    for byte in text.utf8 {
      switch byte {
      case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x7E: out.unicodeScalars.append(UnicodeScalar(byte))
      case 0x2F where keepingSlashes: out.append("/")
      default: out += String(format: "%%%02X", byte)
      }
    }
    return out
  }
}
