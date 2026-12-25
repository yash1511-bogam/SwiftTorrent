import Foundation

/// OneDrive for Business, through an app registered in the organization. Personal accounts can only be
/// used by signing in, so they aren't supported.
final class OneDriveDrive: CloudDrive {
  struct Address: Sendable {
    var login = "https://login.microsoftonline.com"
    var graph = "https://graph.microsoft.com"
  }

  private let drive: String
  private let user: String
  private let token: TokenSource
  private let links = LinkCache()

  init(_ account: CloudAccount, address: Address = Address()) {
    user = account[.userEmail]
    drive = "\(address.graph)/v1.0/users/\(CloudPath.escape(user, keepingSlashes: false))/drive"
    let tenant = CloudPath.escape(account[.tenantID], keepingSlashes: false)
    token = TokenSource(form: [
      "grant_type": "client_credentials", "client_id": account[.clientID], "client_secret": account[.clientSecret],
      "scope": "https://graph.microsoft.com/.default",
    ]) {
      guard let url = URL(string: "\(address.login)/\(tenant)/oauth2/v2.0/token") else { throw CloudError.invalidCredentials }
      return URLRequest(url: url)
    }
  }

  /// Addresses that files can be read from for a while, so playing one doesn't ask for each part.
  private actor LinkCache {
    private var links: [String: (url: URL, expires: Date)] = [:]
    func link(_ path: String) -> URL? { links[path].flatMap { $0.expires > .now ? $0.url : nil } }
    func set(_ path: String, _ url: URL) { links[path] = (url, .now + 15 * 60) }
    func forget(_ path: String) { links[path] = nil }
  }

  /// The address of something by its path, ready for "/children" and the like.
  private func item(_ path: String) -> String { path.isEmpty ? "\(drive)/root" : "\(drive)/root:/\(CloudPath.escape(path)):" }

  func list(_ folder: String) async throws -> [CloudItem] {
    var items: [CloudItem] = []
    var next: String? = "\(item(folder))/children?$top=200&$select=id,name,size,folder,lastModifiedDateTime"
    while let url = next {
      let page = try await send("GET", url, name: CloudPath.name(folder)).data.json
      for entry in page?["value"] as? [[String: Any]] ?? [] {
        guard let name = entry["name"] as? String else { continue }
        let isFolder = entry["folder"] != nil
        items.append(
          CloudItem(
            path: CloudPath.join(folder, name), isFolder: isFolder, size: isFolder ? nil : (entry["size"] as? NSNumber)?.int64Value,
            modified: (entry["lastModifiedDateTime"] as? String).flatMap { try? Date($0, strategy: .iso8601) }, remoteID: entry["id"] as? String))
      }
      next = page?["@odata.nextLink"] as? String
    }
    return items
  }

  func createFolder(_ path: String) async throws {
    guard !path.isEmpty else { return }
    let parent = CloudPath.parent(path)
    do {
      try await make(path)
    } catch CloudError.notFound where !parent.isEmpty {
      try await createFolder(parent)
      try await make(path)
    } catch CloudError.alreadyExists {}
  }

  private func make(_ path: String) async throws {
    try await send(
      "POST", "\(item(CloudPath.parent(path)))/children", name: CloudPath.name(path), headers: ["Content-Type": "application/json"],
      body: Data(json: ["name": CloudPath.name(path), "folder": [String: String](), "@microsoft.graph.conflictBehavior": "fail"]))
  }

  func delete(_ item: CloudItem) async throws {
    let url = self.item(item.path)
    try await send("DELETE", String(url.dropLast()), name: item.name)
  }

  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data {
    for isRetry in [false, true] {
      let link: URL
      if let known = await links.link(item.path) { link = known } else {
        let answer = try await send("GET", "\(self.item(item.path))/content", name: item.name, allowsRedirect: true)
        guard let url = answer.http.value(forHTTPHeaderField: "Location").flatMap(URL.init(string:)) else { throw CloudError.busy }
        await links.set(item.path, url)
        link = url
      }
      do { return try await HTTPClient.readRange(range, of: link, name: item.name) } catch CloudError.accessDenied where !isRetry {
        await links.forget(item.path)
      }
    }
    throw CloudError.accessDenied
  }

  func write(
    to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> any CloudWriter {
    let name = CloudPath.name(path)
    if checkpoint == nil { try await createFolder(CloudPath.parent(path)) }
    // Parts have to be multiples of 320 KB, one after another. Up to 250 MB also works in one go, which is
    // the only way when the size isn't known.
    let service = PartService(partSize: size == nil ? 200 * 1_048_576 : 10 * 1_048_576, atOnce: 1) { data, sent in
      try await self.send("PUT", "\(self.item(path))/content", name: name, body: data, attempts: 5, progress: sent)
    } begin: {
      guard size != nil else { throw CloudError.sizeUnknown }
      let session = try await self.send(
        "POST", "\(self.item(path))/createUploadSession", name: name, headers: ["Content-Type": "application/json"],
        body: Data(json: ["item": ["@microsoft.graph.conflictBehavior": "replace"]])
      ).data.json
      guard let url = session?["uploadUrl"] as? String else { throw CloudError.busy }
      return url
    } part: { upload, part, sent in
      guard let url = URL(string: upload), let size else { throw CloudError.busy }
      // This address already proves who's sending. It must not get the token as well.
      _ = try await HTTPClient.send(attempts: 6, body: part.data, progress: sent) { response in
        // 416 means this part arrived before, but the answer got lost.
        response.http.isSuccess || response.http.statusCode == 416 ? nil : self.problem(response, name)
      } request: {
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("bytes \(part.offset)-\(part.offset + Int64(part.data.count) - 1)/\(size)", forHTTPHeaderField: "Content-Range")
        return request
      }
      return "\(part.index)"
    } complete: { _, _, _ in
      // The file is there as soon as the last part is.
    } abort: { upload in
      guard let url = URL(string: upload) else { return }
      _ = try? await HTTPClient.send(attempts: 1) { _ in nil } request: {
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        return request
      }
    }
    return PartWriter(service, resuming: checkpoint, progress: progress)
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
        return self.problem(response, name)
      } request: {
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (header, value) in headers { request.setValue(value, forHTTPHeaderField: header) }
        request.setValue("Bearer \(try await self.token.value())", forHTTPHeaderField: "Authorization")
        return request
      }
    }
    do { return try await once() } catch CloudError.invalidCredentials {
      await token.forget()
      return try await once()
    }
  }

  private func problem(_ response: HTTPClient.Response, _ name: String) -> CloudError {
    let error = response.data.json?["error"] as? [String: Any]
    switch (error?["code"] as? String ?? "").lowercased() {
    case "quotalimitreached", "insufficientstorage": return .storageFull
    case "namealreadyexists": return .alreadyExists(name)
    case "invalidrequest" where response.http.statusCode == 400 && !CloudPath.isValidName(name): return .invalidName
    case "request_resourcenotfound", "resourcenotfound", "mysitenotfound", "invaliduser": return .userNotFound(user)
    default: break
    }
    switch response.http.statusCode {
    case 401: return .invalidCredentials
    case 403: return .accessDenied
    case 404: return .notFound(name)
    case 409: return .alreadyExists(name)
    case 507: return .storageFull
    default: return .server(error?["message"] as? String ?? HTTPURLResponse.localizedString(forStatusCode: response.http.statusCode))
    }
  }
}
