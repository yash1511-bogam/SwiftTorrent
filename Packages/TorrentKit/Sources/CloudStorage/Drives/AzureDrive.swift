import CryptoKit
import Foundation

/// Azure Blob Storage, with a storage account's name and one of its access keys.
final class AzureDrive: CloudDrive {
  private let account: String
  private let key: Data?
  private let container: String
  /// "https://name.blob.core.windows.net", or an emulator's address with the account's name in its path.
  private let endpoint: String
  private let partSize: Int64

  init(_ account: CloudAccount, endpoint: String? = nil, partSize: Int64 = 8 * 1024 * 1024) {
    self.account = account[.accountName].lowercased()
    key = Data(base64Encoded: account[.secretKey])
    container = account[.bucket]
    self.endpoint = endpoint ?? "https://\(CloudPath.escape(self.account)).blob.core.windows.net"
    self.partSize = partSize
  }

  func list(_ folder: String) async throws -> [CloudItem] {
    let prefix = folder.isEmpty ? "" : folder + "/"
    var folders = Set<String>()
    var files: [CloudItem] = []
    try await pages(prefix: prefix, delimiter: "/") { page in
      for group in page.all("BlobPrefix") {
        guard let name = group.text("Name"), name.count > prefix.count else { continue }
        folders.insert(String(name.dropLast()))
      }
      for blob in page.all("Blob") {
        guard let name = blob.text("Name"), name != prefix else { continue }
        // Other apps mark a folder with an empty file of the same name.
        if blob.text("Metadata/hdi_isfolder") == "true" {
          folders.insert(name)
          continue
        }
        files.append(
          CloudItem(
            path: name, isFolder: false, size: blob.text("Properties/Content-Length").flatMap(Int64.init),
            modified: blob.text("Properties/Last-Modified").flatMap(Self.date)))
      }
    }
    return folders.map { CloudItem(path: $0, isFolder: true) } + files
  }

  func createFolder(_ path: String) async throws {
    try await send("PUT", path + "/", headers: ["x-ms-blob-type": "BlockBlob", "x-ms-meta-hdi_isfolder": "true"], body: Data())
  }

  func delete(_ item: CloudItem) async throws {
    guard item.isFolder else {
      try await send("DELETE", item.path)
      return
    }
    var names: [String] = []
    try await pages(prefix: item.path + "/", delimiter: nil) { names += $0.all("Blob").compactMap { $0.text("Name") } }
    // Real folders, in accounts that have them, can only be deleted once they're empty.
    let depth = Dictionary(grouping: names) { $0.split(separator: "/").count }
    for level in depth.keys.sorted(by: >) { try await forEachConcurrently(depth[level] ?? []) { try await self.deleteIfThere($0) } }
    try await deleteIfThere(item.path)
  }

  private func deleteIfThere(_ path: String) async throws {
    do { try await send("DELETE", path) } catch CloudError.notFound {}
  }

  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data {
    try await send("GET", item.path, headers: ["x-ms-range": "bytes=\(range.lowerBound)-\(range.upperBound - 1)"]).data
  }

  func write(
    to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> any CloudWriter {
    let service = PartService(
      partSize: S3Drive.partSize(for: size, smallest: partSize, atMost: 50_000)
    ) { data, sent in
      try await self.send("PUT", path, headers: ["x-ms-blob-type": "BlockBlob"], body: data, attempts: 5, progress: sent)
    } begin: {
      UUID().uuidString
    } part: { id, part, sent in
      let block = Data("\(id)-\(String(format: "%08d", part.index))".utf8).base64EncodedString()
      try await self.send("PUT", path, query: ["comp": "block", "blockid": block], body: part.data, attempts: 6, progress: sent)
      return block
    } complete: { _, blocks, _ in
      let list = "<BlockList>" + blocks.map { "<Latest>\($0)</Latest>" }.joined() + "</BlockList>"
      try await self.send("PUT", path, query: ["comp": "blocklist"], body: Data(list.utf8), attempts: 5)
    } abort: { _ in
      // Azure drops blocks that were never put together by itself, after a week.
    }
    return PartWriter(service, resuming: checkpoint, progress: progress)
  }

  // MARK: Requests

  private func pages(prefix: String, delimiter: String?, _ each: (XMLElement) -> Void) async throws {
    var marker: String?
    repeat {
      var query = ["restype": "container", "comp": "list", "prefix": prefix, "include": "metadata"]
      query["delimiter"] = delimiter
      query["marker"] = marker
      let answer = try await send("GET", "", query: query)
      guard let page = XMLElement.parse(answer.data) else { throw CloudError.busy }
      if let blobs = page["Blobs"] { each(blobs) }
      marker = page.text("NextMarker").flatMap { $0.isEmpty ? nil : $0 }
    } while marker != nil
  }

  @discardableResult
  private func send(
    _ method: String, _ path: String, query: [String: String] = [:], headers: [String: String] = [:], body: Data? = nil, attempts: Int = 3,
    progress: (@Sendable (Int64) -> Void)? = nil
  ) async throws -> HTTPClient.Response {
    guard let key else { throw CloudError.invalidCredentials }
    return try await HTTPClient.send(attempts: attempts, body: body, progress: progress) { response in
      response.http.isSuccess ? nil : self.problem(response, path)
    } request: {
      try self.request(method, path, query: query, headers: headers, body: body, key: key)
    }
  }

  private func request(
    _ method: String, _ path: String, query: [String: String], headers: [String: String], body: Data?, key: Data
  ) throws -> URLRequest {
    let location = "/" + CloudPath.escape(path.isEmpty ? container : container + "/" + path)
    let queryString = query.sorted { $0.key < $1.key }
      .map { "\(CloudPath.escape($0.key, keepingSlashes: false))=\(CloudPath.escape($0.value, keepingSlashes: false))" }.joined(separator: "&")
    guard let url = URL(string: endpoint + location + (queryString.isEmpty ? "" : "?" + queryString)) else { throw CloudError.invalidName }
    var headers = headers
    headers["x-ms-date"] = Self.httpDate.string(from: .now)
    headers["x-ms-version"] = "2023-11-03"
    let type = body == nil ? "" : "application/octet-stream"
    let md5 = body.flatMap { $0.isEmpty ? nil : Data(Insecure.MD5.hash(data: $0)).base64EncodedString() } ?? ""
    let length = body.map(\.count).flatMap { $0 == 0 ? nil : String($0) } ?? ""
    let canonicalHeaders = headers.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: "\n")
    let resource = "/\(account)\(url.path(percentEncoded: true))" + query.sorted { $0.key < $1.key }.map { "\n\($0.key):\($0.value)" }.joined()
    let toSign = [method, "", "", length, md5, type, "", "", "", "", "", "", canonicalHeaders, resource].joined(separator: "\n")
    let signature = Data(HMAC<SHA256>.authenticationCode(for: Data(toSign.utf8), using: SymmetricKey(data: key))).base64EncodedString()
    var request = URLRequest(url: url)
    request.httpMethod = method
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    if !type.isEmpty { request.setValue(type, forHTTPHeaderField: "Content-Type") }
    if !md5.isEmpty { request.setValue(md5, forHTTPHeaderField: "Content-MD5") }
    request.setValue("SharedKey \(account):\(signature)", forHTTPHeaderField: "Authorization")
    return request
  }

  private func problem(_ response: HTTPClient.Response, _ path: String) -> CloudError {
    let answer = XMLElement.parse(response.data)
    switch response.http.value(forHTTPHeaderField: "x-ms-error-code") ?? answer?.text("Code") ?? "" {
    case "AuthenticationFailed":
      return answer?.text("AuthenticationErrorDetail")?.contains("Request date header too old") == true ? .wrongClock : .invalidCredentials
    case "InvalidAuthenticationInfo", "AccountIsDisabled": return .invalidCredentials
    case "ContainerNotFound": return .bucketNotFound(container)
    case "InvalidResourceName": return path.isEmpty ? .bucketNotFound(container) : .invalidName
    case "BlobNotFound", "ResourceNotFound", "PathNotFound": return .notFound(CloudPath.name(path))
    case "RequestBodyTooLarge", "BlockCountExceedsLimit": return .fileTooLarge
    case "InsufficientAccountPermissions", "AuthorizationFailure", "AuthorizationPermissionMismatch", "KeyBasedAuthenticationNotPermitted":
      return .accessDenied
    default: break
    }
    switch response.http.statusCode {
    case 401: return .invalidCredentials
    case 403: return .accessDenied
    case 404: return path.isEmpty ? .bucketNotFound(container) : .notFound(CloudPath.name(path))
    default:
      let message = answer?.text("Message")?.split(whereSeparator: \.isNewline).first.map(String.init)
      return .server(message ?? HTTPURLResponse.localizedString(forStatusCode: response.http.statusCode))
    }
  }

  private static let httpDate: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .gmt
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    return formatter
  }()
  private static func date(_ text: String) -> Date? { httpDate.date(from: text) }
}
