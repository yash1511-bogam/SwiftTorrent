import CryptoKit
import Foundation

/// Amazon S3 and the services that speak its language: Backblaze B2, Cloudflare R2 and Google Cloud
/// Storage. Folders don't really exist there: they're the parts of a name before each "/".
final class S3Drive: CloudDrive {
  struct Endpoint: Sendable {
    var url: URL
    var region: String
  }

  private let keyID: String
  private let secret: String
  private let bucket: String
  private let endpoint: EndpointFinder
  /// Uploads larger than this are sent in parts of this size. S3's smallest is 5 MB.
  private let partSize: Int64

  convenience init(_ account: CloudAccount) {
    let bucket = account[.bucket]
    switch account.provider {
    case .backblaze:
      self.init(account, bucket: bucket, endpoint: EndpointFinder(backblaze: account[.keyID], key: account[.secretKey]))
    case .r2:
      // Buckets in a jurisdiction have their own address, which can be pasted instead of the account ID.
      let id = account[.accountID]
      let host = id.contains(".") ? (URL(string: id)?.host() ?? id.split(separator: "/").first.map(String.init) ?? id) : "\(id).r2.cloudflarestorage.com"
      self.init(account, bucket: bucket, endpoint: EndpointFinder(host: host, region: "auto"))
    case .gcs:
      self.init(account, bucket: bucket, endpoint: EndpointFinder(host: "storage.googleapis.com", region: "auto"))
    default:
      let region = account[.region].lowercased()
      self.init(
        account, bucket: bucket,
        endpoint: EndpointFinder(host: "s3.\(region).amazonaws.com" + (region.hasPrefix("cn-") ? ".cn" : ""), region: region))
    }
  }

  init(_ account: CloudAccount, bucket: String, endpoint: EndpointFinder, partSize: Int64 = 8 * 1024 * 1024) {
    keyID = account[.keyID]
    secret = account[.secretKey]
    self.bucket = bucket
    self.endpoint = endpoint
    self.partSize = partSize
  }

  // MARK: Files

  func list(_ folder: String) async throws -> [CloudItem] {
    let prefix = folder.isEmpty ? "" : folder + "/"
    var items: [CloudItem] = []
    try await pages(prefix: prefix, delimiter: "/") { page in
      for group in page.all("CommonPrefixes") {
        guard let key = group.text("Prefix"), key.count > prefix.count else { continue }
        items.append(CloudItem(path: String(key.dropLast()), isFolder: true))
      }
      for entry in page.all("Contents") {
        guard let key = entry.text("Key"), key != prefix else { continue }
        items.append(
          CloudItem(path: key, isFolder: false, size: entry.text("Size").flatMap(Int64.init), modified: entry.text("LastModified").flatMap(Self.date)))
      }
    }
    return items
  }

  func createFolder(_ path: String) async throws {
    // An empty object whose name ends in "/" is how every S3 app shows an empty folder.
    try await send("PUT", key: path + "/", body: Data())
  }

  func delete(_ item: CloudItem) async throws {
    guard item.isFolder else {
      try await send("DELETE", key: item.path)
      return
    }
    var keys: [String] = []
    try await pages(prefix: item.path + "/", delimiter: nil) { keys += $0.all("Contents").compactMap { $0.text("Key") } }
    try await forEachConcurrently(keys) { try await self.send("DELETE", key: $0) }
  }

  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data {
    let response = try await send("GET", key: item.path, headers: ["range": "bytes=\(range.lowerBound)-\(range.upperBound - 1)"])
    return response.http.statusCode == 206 ? response.data : response.data.dropFirst(Int(range.lowerBound)).prefix(range.count)
  }

  // MARK: Uploading

  func write(
    to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> any CloudWriter {
    if let size, size > 5 * 1024 * 1024 * 1024 * 1024 { throw CloudError.fileTooLarge }
    if checkpoint == nil { await cancelUnfinishedUploads(of: path) }
    let service = PartService(
      partSize: Self.partSize(for: size, smallest: partSize, atMost: 10_000)
    ) { data, sent in
      try await self.send("PUT", key: path, body: data, attempts: 5, progress: sent)
    } begin: {
      let start = try await self.send("POST", key: path, query: ["uploads": ""], body: Data())
      guard let id = XMLElement.parse(start.data)?.text("UploadId") else { throw CloudError.busy }
      return id
    } part: { id, part, sent in
      let response = try await self.send(
        "PUT", key: path, query: ["partNumber": "\(part.index + 1)", "uploadId": id], body: part.data, attempts: 6, progress: sent)
      guard let tag = response.http.value(forHTTPHeaderField: "ETag") else { throw CloudError.busy }
      return tag
    } complete: { id, tags, _ in
      let list = tags.enumerated().map { "<Part><PartNumber>\($0.offset + 1)</PartNumber><ETag>\($0.element)</ETag></Part>" }.joined()
      let done = try await self.send(
        "POST", key: path, query: ["uploadId": id], body: Data("<CompleteMultipartUpload>\(list)</CompleteMultipartUpload>".utf8), attempts: 5)
      // S3 can answer "OK" first and report a problem inside the response.
      if let answer = XMLElement.parse(done.data), answer.name == "Error" { throw self.problem(answer, status: 500, http: done.http, key: path) }
    } abort: { id in
      // Parts that were already sent would be stored, and charged for, until they're cancelled.
      _ = try? await self.send("DELETE", key: path, query: ["uploadId": id])
    }
    return PartWriter(service, resuming: checkpoint, progress: progress)
  }

  /// The smallest size, in whole megabytes, that keeps a file within the number of parts allowed. When
  /// its size isn't known, there's room for more than any web download needs.
  static func partSize(for size: Int64?, smallest: Int64, atMost count: Int64) -> Int64 {
    guard let size else { return smallest * 2 }
    let needed = size / (count * 9 / 10)
    return needed < smallest ? smallest : (needed / 1_048_576 + 1) * 1_048_576
  }

  /// Cancels parts left over from when the app quit in the middle of uploading the same file.
  private func cancelUnfinishedUploads(of key: String) async {
    guard let answer = try? await send("GET", key: "", query: ["uploads": "", "prefix": key], attempts: 1) else { return }
    for upload in XMLElement.parse(answer.data)?.all("Upload") ?? [] where upload.text("Key") == key {
      if let id = upload.text("UploadId") { _ = try? await send("DELETE", key: key, query: ["uploadId": id], attempts: 1) }
    }
  }

  // MARK: Requests

  private func pages(prefix: String, delimiter: String?, _ each: (XMLElement) -> Void) async throws {
    var token: String?
    repeat {
      var query = ["list-type": "2", "prefix": prefix]
      query["delimiter"] = delimiter
      query["continuation-token"] = token
      let answer = try await send("GET", key: "", query: query)
      guard let page = XMLElement.parse(answer.data) else { throw CloudError.busy }
      each(page)
      token = page.text("IsTruncated") == "true" ? page.text("NextContinuationToken") : nil
    } while token != nil
  }

  @discardableResult
  private func send(
    _ method: String, key: String, query: [String: String] = [:], headers: [String: String] = [:], body: Data? = nil, attempts: Int = 3,
    progress: (@Sendable (Int64) -> Void)? = nil
  ) async throws -> HTTPClient.Response {
    let endpoint = try await endpoint.find()
    var headers = headers
    // Lets the service notice if anything was damaged on the way.
    if let body, !body.isEmpty { headers["content-md5"] = Data(Insecure.MD5.hash(data: body)).base64EncodedString() }
    let final = headers
    return try await HTTPClient.send(attempts: attempts, body: body, progress: progress) { response in
      response.http.isSuccess
        ? nil : self.problem(XMLElement.parse(response.data), status: response.http.statusCode, http: response.http, key: key)
    } request: {
      try S3Signer(keyID: self.keyID, secret: self.secret, region: endpoint.region)
        .request(method, endpoint: endpoint.url, path: key.isEmpty ? self.bucket : self.bucket + "/" + key, query: query, headers: final)
    }
  }

  private func problem(_ answer: XMLElement?, status: Int, http: HTTPURLResponse, key: String) -> CloudError {
    let message = answer?.text("Message") ?? ""
    switch answer?.text("Code") ?? "" {
    case "InvalidAccessKeyId", "SignatureDoesNotMatch", "InvalidToken", "ExpiredToken", "InvalidSecurity", "NotSignedUp", "Unauthorized":
      return .invalidCredentials
    case "NoSuchBucket", "InvalidBucketName": return .bucketNotFound(bucket)
    case "NoSuchKey": return .notFound(CloudPath.name(key))
    case "PermanentRedirect", "TemporaryRedirect", "AuthorizationHeaderMalformed", "IllegalLocationConstraintException":
      return .wrongRegion(http.value(forHTTPHeaderField: "x-amz-bucket-region") ?? answer?.text("Region"))
    case "RequestTimeTooSkewed", "RequestExpired": return .wrongClock
    case "QuotaExceeded", "ServiceQuotaExceeded", "InsufficientStorage", "StorageCapExceeded": return .storageFull
    case "EntityTooLarge": return .fileTooLarge
    // Backblaze says this when a spending cap was reached.
    case "AccessDenied" where message.localizedCaseInsensitiveContains("cap exceeded"): return .storageFull
    case "InternalError", "SlowDown", "ServiceUnavailable": return .busy
    default: break
    }
    switch status {
    case 301, 307: return .wrongRegion(http.value(forHTTPHeaderField: "x-amz-bucket-region"))
    case 401: return .invalidCredentials
    case 403: return .accessDenied
    case 404: return key.isEmpty ? .bucketNotFound(bucket) : .notFound(CloudPath.name(key))
    default: return .server(message.isEmpty ? HTTPURLResponse.localizedString(forStatusCode: status) : message)
    }
  }

  private static func date(_ text: String) -> Date? {
    try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains(".")))
  }
}

/// Where a bucket's service is. Backblaze only says so after checking the key.
actor EndpointFinder {
  private var known: S3Drive.Endpoint?
  private let keyID: String
  private let key: String

  init(url: URL, region: String) {
    known = S3Drive.Endpoint(url: url, region: region)
    keyID = ""
    key = ""
  }

  init(host: String, region: String) {
    // An address that makes no sense leads to a host that doesn't exist, which has its own error.
    self.init(url: URL(string: "https://\(CloudPath.escape(host))") ?? URL(string: "https://invalid.invalid")!, region: region)
  }

  init(backblaze keyID: String, key: String) {
    self.keyID = keyID
    self.key = key
  }

  func find() async throws -> S3Drive.Endpoint {
    if let known { return known }
    // The master key's ID is the account's, 12 characters. Those of application keys are 25.
    if keyID.count == 12 { throw CloudError.masterKey }
    let credentials = Data("\(keyID):\(key)".utf8).base64EncodedString()
    let answer = try await HTTPClient.send { response in
      switch response.http.statusCode {
      case 200: nil
      case 401: .invalidCredentials
      case 403: .storageFull
      default: .server(HTTPURLResponse.localizedString(forStatusCode: response.http.statusCode))
      }
    } request: {
      var request = URLRequest(url: URL(string: "https://api.backblazeb2.com/b2api/v3/b2_authorize_account")!)
      request.setValue("Basic \(credentials)", forHTTPHeaderField: "Authorization")
      return request
    }
    struct Account: Decodable {
      struct Info: Decodable { var storageApi: Storage }
      struct Storage: Decodable { var s3ApiUrl: URL }
      var apiInfo: Info
    }
    guard let url = try? JSONDecoder().decode(Account.self, from: answer.data).apiInfo.storageApi.s3ApiUrl,
      let region = url.host()?.split(separator: ".").dropFirst().first
    else { throw CloudError.busy }
    let endpoint = S3Drive.Endpoint(url: url, region: String(region))
    known = endpoint
    return endpoint
  }
}

/// AWS Signature Version 4: proves who's asking without ever sending the secret key.
struct S3Signer: Sendable {
  var keyID: String
  var secret: String
  var region: String

  func request(
    _ method: String, endpoint: URL, path: String, query: [String: String] = [:], headers: [String: String] = [:],
    payloadHash: String = "UNSIGNED-PAYLOAD", date: Date = .now
  ) throws -> URLRequest {
    let time = date.formatted(Self.time), day = String(time.prefix(8))
    let uri = "/" + CloudPath.escape(path)
    let queryString = query.map { (CloudPath.escape($0.key, keepingSlashes: false), CloudPath.escape($0.value, keepingSlashes: false)) }
      .sorted { $0.0 < $1.0 }.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
    guard let host = endpoint.host(), let url = URL(string: "\(endpoint.scheme ?? "https")://\(host)\(endpoint.port.map { ":\($0)" } ?? "")\(uri)\(queryString.isEmpty ? "" : "?" + queryString)")
    else { throw CloudError.invalidName }
    var signed = headers
    signed["host"] = host + (endpoint.port.map { ":\($0)" } ?? "")
    signed["x-amz-date"] = time
    signed["x-amz-content-sha256"] = payloadHash
    let sorted = signed.sorted { $0.key < $1.key }
    let names = sorted.map(\.key).joined(separator: ";")
    let canonical = [method, uri, queryString, sorted.map { "\($0.key):\($0.value)\n" }.joined(), names, payloadHash].joined(separator: "\n")
    let scope = "\(day)/\(region)/s3/aws4_request"
    let toSign = ["AWS4-HMAC-SHA256", time, scope, Self.hex(SHA256.hash(data: Data(canonical.utf8)))].joined(separator: "\n")
    let key = [day, region, "s3", "aws4_request"].reduce(Data("AWS4\(secret)".utf8)) { Self.mac($1, $0) }
    var request = URLRequest(url: url)
    request.httpMethod = method
    for (name, value) in signed where name != "host" { request.setValue(value, forHTTPHeaderField: name) }
    request.setValue(
      "AWS4-HMAC-SHA256 Credential=\(keyID)/\(scope),SignedHeaders=\(names),Signature=\(Self.hex(Self.mac(toSign, key)))",
      forHTTPHeaderField: "Authorization")
    return request
  }

  private static func mac(_ text: String, _ key: Data) -> Data {
    Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: key)))
  }
  private static func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
  private static let time = Date.VerbatimFormatStyle(
    format: "\(year: .padded(4))\(month: .twoDigits)\(day: .twoDigits)T\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)Z",
    locale: Locale(identifier: "en_US_POSIX"), timeZone: .gmt, calendar: Calendar(identifier: .gregorian))
}
