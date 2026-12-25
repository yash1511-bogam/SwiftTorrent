import Foundation

/// What can go wrong with cloud storage, sorted by what the person can do about it.
public enum CloudError: Error, Codable, Sendable, Equatable {
  case missingField(CloudField)
  /// The service doesn't know these keys, or they're mistyped.
  case invalidCredentials
  /// Backblaze's master key doesn't work with its S3 service.
  case masterKey
  /// The keys are right but aren't allowed to do this.
  case accessDenied
  /// The keys can look but not save.
  case readOnly
  case bucketNotFound(String)
  case userNotFound(String)
  case wrongRegion(String?)
  case wrongClock
  case hostNotFound(String)
  case refused(String)
  case offline
  case timedOut
  case untrustedCertificate
  case noEncryption
  /// The server allows SSH connections, but not for files.
  case noFileAccess
  /// An SFTP server's key is different from the one saved.
  case serverChanged
  case invalidPrivateKey
  case storageFull
  case notFound(String)
  case alreadyExists(String)
  case invalidName
  case fileTooLarge
  /// The service has to know a large file's size before it starts, and it isn't known.
  case sizeUnknown
  /// The file waiting to be uploaded is gone from this Mac.
  case fileMissing(String)
  case connectionRemoved
  case vaultUnavailable
  case vaultDamaged
  /// The service is overloaded or having trouble.
  case busy
  case server(String)

  /// Problems that pass by themselves, so it's worth trying again later without asking.
  public var isTemporary: Bool {
    switch self {
    case .offline, .timedOut, .hostNotFound, .refused, .busy: true
    default: false
    }
  }

  static func from(_ error: any Error, host: String = "") -> any Error {
    guard let error = error as? URLError else { return error }
    let host = error.failingURL?.host() ?? host
    return switch error.code {
    case .cancelled: CancellationError()
    case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff: CloudError.offline
    case .timedOut: CloudError.timedOut
    case .cannotFindHost, .dnsLookupFailed: CloudError.hostNotFound(host)
    case .cannotConnectToHost: CloudError.refused(host)
    case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
      .serverCertificateNotYetValid:
      CloudError.untrustedCertificate
    default: CloudError.server(error.localizedDescription)
    }
  }
}

extension CloudError: LocalizedError {
  public var errorDescription: String? {
    switch self {
    case .missingField: String(localized: "Fill in everything that’s needed to connect.")
    case .invalidCredentials:
      String(localized: "These credentials weren’t accepted. Check that they’re complete and haven’t been deleted or expired.")
    case .masterKey:
      String(localized: "Backblaze’s master key can’t be used here. Create an application key for your bucket and use that instead.")
    case .accessDenied:
      String(localized: "These credentials don’t have permission to do this. Change their permissions in your account’s settings.")
    case .readOnly: String(localized: "These credentials can see files but can’t save any. SwiftTorrent needs permission to read and write.")
    case .bucketNotFound(let name): String(localized: "There’s no bucket or container named “\(name)” in this account.")
    case .userNotFound(let name): String(localized: "“\(name)” doesn’t have a OneDrive in this organization.")
    case .wrongRegion(let region?): String(localized: "This bucket is in another region. Change the region to “\(region)”.")
    case .wrongRegion(nil): String(localized: "This bucket is in another region. Check its region in your account.")
    case .wrongClock:
      String(localized: "This Mac’s date and time are wrong, so the service refused the connection. Correct them in System Settings.")
    case .hostNotFound(let host):
      String(localized: "The server “\(host)” couldn’t be found. Check the address and your internet connection.")
    case .refused(let host): String(localized: "“\(host)” isn’t accepting connections. Check the address and port.")
    case .offline: String(localized: "The internet connection was lost.")
    case .timedOut: String(localized: "The server took too long to answer.")
    case .untrustedCertificate:
      String(localized: "The server’s identity couldn’t be verified, so nothing was sent. Its certificate may be expired or self-signed.")
    case .noEncryption: String(localized: "This server doesn’t offer an encrypted connection.")
    case .noFileAccess: String(localized: "This server doesn’t offer SFTP.")
    case .serverChanged:
      String(localized: "This server isn’t the one you connected to before. Its key has changed, which can mean that someone is impersonating it. If you know why it changed, remove the connection and add it again.")
    case .invalidPrivateKey:
      String(localized: "This private key couldn’t be read. Paste the whole key, including its first and last lines. If it has a passphrase, enter that as the password.")
    case .storageFull: String(localized: "There’s no space left in this storage, or it has reached its limit.")
    case .notFound(let name): String(localized: "“\(name)” no longer exists.")
    case .alreadyExists(let name): String(localized: "There’s already something named “\(name)” here.")
    case .invalidName: String(localized: "This name can’t be used. Names can’t be empty, very long or contain a slash.")
    case .fileTooLarge: String(localized: "This file is larger than the service allows.")
    case .sizeUnknown:
      String(localized: "This service only accepts large files when their size is known in advance, which isn’t possible for this download. Save it somewhere else.")
    case .fileMissing(let name): String(localized: "“\(name)” is no longer on this Mac, so it can’t be uploaded.")
    case .connectionRemoved: String(localized: "The connection was removed.")
    case .vaultUnavailable: String(localized: "This Mac can’t protect your keys with its Secure Enclave, so they weren’t saved.")
    case .vaultDamaged: String(localized: "Your saved connections couldn’t be unlocked. They only open on the Mac they were added on.")
    case .busy: String(localized: "The service is busy or having problems. Try again in a few minutes.")
    case .server(let reason): reason
    }
  }
}
