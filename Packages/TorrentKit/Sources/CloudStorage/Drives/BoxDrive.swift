import CryptoKit
import Foundation

/// Box, through a custom app's own credentials. It has its own storage in the company's account, or uses
/// that of the folders shared with it. Box finds things by number, so paths are looked up on the way.
final class BoxDrive: CloudDrive {
  struct Address: Sendable {
    var api = "https://api.box.com"
    var upload = "https://upload.box.com"
  }

  private let address: Address
  private let token: TokenSource
  private let folders = FolderCache()

  init(_ account: CloudAccount, address: Address = Address()) {
    self.address = address
    token = TokenSource(form: [
      "grant_type": "client_credentials", "client_id": account[.clientID], "client_secret": account[.clientSecret],
      "box_subject_type": "enterprise", "box_subject_id": account[.enterpriseID],
    ]) {
      URLRequest(url: URL(string: "\(address.api)/oauth2/token")!)
    }
  }

  private actor FolderCache {
    private var ids = ["": "0"]
    func id(_ path: String) -> String? { ids[path] }
    func set(_ path: String, _ id: String) { ids[path] = id }
    func forget(_ path: String) { ids = ids.filter { $0.key != path && !$0.key.hasPrefix(path + "/") } }
  }

  func list(_ folder: String) async throws -> [CloudItem] {
    let id = try await folderID(folder)
    var items: [CloudItem] = []
    var marker: String?
    repeat {
      var url = "\(address.api)/2.0/folders/\(id)/items?fields=id,type,name,size,modified_at&limit=1000&usemarker=true"
      if let marker { url += "&marker=\(CloudPath.escape(marker, keepingSlashes: false))" }
      let page = try await send("GET", url, name: CloudPath.name(folder)).data.json
      for entry in page?["entries"] as? [[String: Any]] ?? [] {
        guard let name = entry["name"] as? String, let id = entry["id"] as? String, let type = entry["type"] as? String, type != "web_link"
        else { continue }
        let path = CloudPath.join(folder, name)
        if type == "folder" { await folders.set(path, id) }
        items.append(
          CloudItem(
            path: path, isFolder: type == "folder", size: type == "folder" ? nil : (entry["size"] as? NSNumber)?.int64Value,
            modified: (entry["modified_at"] as? String).flatMap { try? Date($0, strategy: .iso8601) }, remoteID: id))
      }
      marker = page?["next_marker"] as? String
    } while marker?.isEmpty == false
    return items
  }

  func createFolder(_ path: String) async throws { _ = try await folderID(path, creating: true) }

  func delete(_ item: CloudItem) async throws {
    guard let id = try await identifier(of: item) else { throw CloudError.notFound(item.name) }
    try await send("DELETE", "\(address.api)/2.0/\(item.isFolder ? "folders/\(id)?recursive=true" : "files/\(id)")", name: item.name)
    if item.isFolder { await folders.forget(item.path) }
  }

  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data {
    guard let id = try await identifier(of: item) else { throw CloudError.notFound(item.name) }
    let answer = try await send("GET", "\(address.api)/2.0/files/\(id)/content", name: item.name, allowsRedirect: true)
    guard let location = answer.http.value(forHTTPHeaderField: "Location").flatMap(URL.init(string:)) else { throw CloudError.busy }
    return try await HTTPClient.readRange(range, of: location, name: item.name)
  }

  func write(
    to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> any CloudWriter {
    let name = CloudPath.name(path)
    let parent = try await folderID(CloudPath.parent(path), creating: true)
    let whole: @Sendable (Data, @escaping @Sendable (Int64) -> Void) async throws -> Void = { data, sent in
      let boundary = "swifttorrent-\(UUID().uuidString)"
      var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"attributes\"\r\n\r\n".utf8)
      body += Data(json: ["name": name, "parent": ["id": parent]])
      body += Data("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"file\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
      body += data + Data("\r\n--\(boundary)--\r\n".utf8)
      try await self.send(
        "POST", "\(self.address.upload)/api/2.0/files/content", name: name, headers: ["Content-Type": "multipart/form-data; boundary=\(boundary)"],
        body: body, attempts: 5, progress: sent)
    }
    // Box takes files up to 50 MB in one go, and larger ones in parts whose size it chooses.
    guard let size, size > 20_000_000 else {
      let service = PartService(partSize: 48_000_000, whole: whole) {
        throw CloudError.sizeUnknown
      } part: { _, _, _ in "" } complete: { _, _, _ in } abort: { _ in }
      return PartWriter(service, progress: progress)
    }
    let session = try await send(
      "POST", "\(address.upload)/api/2.0/files/upload_sessions", name: name, headers: ["Content-Type": "application/json"],
      body: Data(json: ["folder_id": parent, "file_size": size, "file_name": name])
    ).data.json
    guard let id = session?["id"] as? String, let partSize = (session?["part_size"] as? NSNumber)?.int64Value else { throw CloudError.busy }
    let url = "\(address.upload)/api/2.0/files/upload_sessions/\(id)"
    let service = PartService(partSize: partSize, needsDigest: true, whole: whole) {
      id
    } part: { _, part, sent in
      let answer = try await self.send(
        "PUT", url, name: name,
        headers: [
          "Digest": "sha=\(Data(Insecure.SHA1.hash(data: part.data)).base64EncodedString())",
          "Content-Range": "bytes \(part.offset)-\(part.offset + Int64(part.data.count) - 1)/\(size)",
        ], body: part.data, attempts: 6, progress: sent)
      guard let part = answer.data.json?["part"] as? [String: Any] else { throw CloudError.busy }
      return String(decoding: Data(json: part), as: UTF8.self)
    } complete: { _, parts, sha1 in
      let body = Data("{\"parts\":[\(parts.joined(separator: ","))]}".utf8)
      let headers = ["Digest": "sha=\((sha1 ?? Data()).base64EncodedString())", "Content-Type": "application/json"]
      // Until every part is processed, Box answers "accepted" and wants to be asked again.
      for _ in 0..<60 {
        let answer = try await self.send("POST", url + "/commit", name: name, headers: headers, body: body, attempts: 5)
        guard answer.http.statusCode == 202 else { return }
        try await Task.sleep(for: .seconds(answer.http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 2))
      }
      throw CloudError.busy
    } abort: { _ in
      _ = try? await self.send("DELETE", url, name: name)
    }
    return PartWriter(service, progress: progress)
  }

  // MARK: Finding things

  private func identifier(of item: CloudItem) async throws -> String? {
    if let id = item.remoteID { return id }
    if item.isFolder { return try await folderID(item.path) }
    return try await list(CloudPath.parent(item.path)).first { $0.name == item.name && !$0.isFolder }?.remoteID
  }

  private func folderID(_ path: String, creating: Bool = false) async throws -> String {
    if let known = await folders.id(path) { return known }
    let parent = CloudPath.parent(path), name = CloudPath.name(path)
    let parentID = try await folderID(parent, creating: creating)
    if let found = try await list(parent).first(where: { $0.isFolder && $0.name.lowercased() == name.lowercased() })?.remoteID {
      await folders.set(path, found)
      return found
    }
    guard creating else { throw CloudError.notFound(name) }
    let made = try await send(
      "POST", "\(address.api)/2.0/folders", name: name, headers: ["Content-Type": "application/json"],
      body: Data(json: ["name": name, "parent": ["id": parentID]])
    ).data.json
    guard let id = made?["id"] as? String else { throw CloudError.busy }
    await folders.set(path, id)
    return id
  }

  // MARK: Requests

  @discardableResult
  private func send(
    _ method: String, _ url: String, name: String, headers: [String: String] = [:], body: Data? = nil, attempts: Int = 3,
    allowsRedirect: Bool = false, progress: (@Sendable (Int64) -> Void)? = nil
  ) async throws -> HTTPClient.Response {
    guard let url = URL(string: url) else { throw CloudError.invalidName }
    func once() async throws -> HTTPClient.Response {
      try await HTTPClient.send(attempts: attempts, body: body, progress: progress) { response in
        if response.http.isSuccess || (allowsRedirect && response.http.statusCode == 302) { return nil }
        return Self.problem(response, name)
      } request: {
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (header, value) in headers { request.setValue(value, forHTTPHeaderField: header) }
        request.setValue("Bearer \(try await self.token.value())", forHTTPHeaderField: "Authorization")
        return request
      }
    }
    do { return try await once() } catch CloudError.invalidCredentials {
      // Tokens can end early. If a fresh one doesn't help either, the credentials are the problem.
      await token.forget()
      return try await once()
    }
  }

  private static func problem(_ response: HTTPClient.Response, _ name: String) -> CloudError {
    let answer = response.data.json
    switch answer?["code"] as? String ?? "" {
    case "storage_limit_exceeded": return .storageFull
    case "item_name_in_use": return .alreadyExists(name)
    case "item_name_invalid", "item_name_too_long": return .invalidName
    case "file_size_limit_exceeded": return .fileTooLarge
    default: break
    }
    switch response.http.statusCode {
    case 401: return .invalidCredentials
    case 403: return .accessDenied
    case 404: return .notFound(name)
    case 409: return .alreadyExists(name)
    default: return .server(answer?["message"] as? String ?? HTTPURLResponse.localizedString(forStatusCode: response.http.statusCode))
    }
  }
}

extension HTTPClient {
  /// Reads part of a file from an address that needs no keys.
  static func readRange(_ range: Range<Int64>, of url: URL, name: String) async throws -> Data {
    let answer = try await send { response in
      response.http.isSuccess ? nil : response.http.statusCode == 404 ? .notFound(name) : .accessDenied
    } request: {
      var request = URLRequest(url: url)
      request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
      return request
    }
    return answer.http.statusCode == 206 ? answer.data : answer.data.dropFirst(Int(range.lowerBound)).prefix(range.count)
  }
}
