import CryptoKit
import Foundation
import Synchronization
@testable import CloudStorage

/// Answers requests inside the test, without a network. Each service checks what it's sent the way its
/// documentation describes, and keeps files in memory.
final class SimulatedServices: URLProtocol {
  struct Call {
    var method: String
    var url: URL
    var headers: [String: String]
    var body: Data
    /// Decoded, without the first "/".
    var path: String { String(url.path(percentEncoded: false).dropFirst()) }
    var query: [String: String] {
      Dictionary(
        (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
    }
    subscript(header: String) -> String { headers.first { $0.key.lowercased() == header.lowercased() }?.value ?? "" }
    var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:] }
    var form: [String: String] {
      Dictionary(
        String(decoding: body, as: UTF8.self).split(separator: "&").map {
          let pair = $0.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
          return (String(pair[0]), String(pair[1]).removingPercentEncoding ?? "")
        }, uniquingKeysWith: { $1 })
    }
  }
  struct Answer {
    var status = 200
    var body = Data()
    var headers: [String: String] = [:]

    static func json(_ value: Any, _ status: Int = 200) -> Answer {
      Answer(status: status, body: (try? JSONSerialization.data(withJSONObject: value)) ?? Data())
    }
    static func xml(_ text: String, _ status: Int = 200) -> Answer { Answer(status: status, body: Data(text.utf8)) }
    /// A file, or the part of it that was asked for.
    static func file(_ data: Data, _ range: String) -> Answer {
      guard let match = range.wholeMatch(of: /bytes=(\d+)-(\d+)/), let start = Int(match.1), let end = Int(match.2) else { return Answer(body: data) }
      return Answer(status: 206, body: Data(data.dropFirst(start).prefix(end - start + 1)))
    }
  }
  protocol Service: Sendable { func answer(_ call: Call) -> Answer }

  private static let services = Mutex<[String: any Service]>([:])
  /// Requests that fail once before they work, as happens on real networks.
  static let hiccups = Mutex(0)

  static func add(_ service: any Service, at host: String) {
    services.withLock { $0[host] = service }
    HTTPClient.session = HTTPClient.makeSession(simulating: [SimulatedServices.self])
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  override func startLoading() {
    guard let url = request.url, let service = Self.services.withLock({ $0[url.host() ?? ""] }) else {
      client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost, userInfo: [NSURLErrorFailingURLErrorKey: request.url as Any]))
      return
    }
    var body = request.httpBody ?? Data()
    if let stream = request.httpBodyStream {
      stream.open()
      var buffer = [UInt8](repeating: 0, count: 65_536)
      while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
      stream.close()
    }
    let fails = Self.hiccups.withLock { left in
      defer { left = max(left - 1, 0) }
      return left > 0
    }
    if fails {
      client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
      return
    }
    let answer = service.answer(Call(method: request.httpMethod ?? "GET", url: url, headers: request.allHTTPHeaderFields ?? [:], body: body))
    let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: answer.body)
    client?.urlProtocolDidFinishLoading(self)
  }
}

private func md5(_ data: Data) -> String { Data(Insecure.MD5.hash(data: data)).base64EncodedString() }
private func sha1(_ data: Data) -> String { "sha=" + Data(Insecure.SHA1.hash(data: data)).base64EncodedString() }
private func escapeXML(_ text: String) -> String {
  text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: "\"", with: "&quot;")
}

/// Splits names the way S3 and Azure do when they're asked for one folder.
private func listing(_ names: [String], prefix: String, delimiter: String?) -> (folders: [String], files: [String]) {
  var folders = Set<String>(), files: [String] = []
  for name in names.sorted() where name.hasPrefix(prefix) {
    if let delimiter, let end = name.dropFirst(prefix.count).range(of: delimiter) { folders.insert(String(name[..<end.upperBound])) } else { files.append(name) }
  }
  return (folders.sorted(), files)
}

final class SimulatedS3: SimulatedServices.Service {
  private struct State {
    var files: [String: Data] = [:]
    var uploads: [String: (key: String, parts: [Int: Data])] = [:]
  }
  private let state = Mutex(State())
  var unfinishedUploads: Int { state.withLock { $0.uploads.count } }

  func answer(_ call: SimulatedServices.Call) -> SimulatedServices.Answer {
    func problem(_ code: String, _ status: Int) -> SimulatedServices.Answer { .xml("<Error><Code>\(code)</Code><Message>\(code)</Message></Error>", status) }
    // Signs the request again with the right key, and expects the same result.
    var signed = ["content-md5": call["content-md5"], "range": call["range"]].filter { !$0.value.isEmpty }
    signed = signed.filter { call["Authorization"].contains($0.key) }
    let time = (try? Date(call["x-amz-date"], strategy: .iso8601.dateSeparator(.omitted).timeSeparator(.omitted))) ?? .distantPast
    let expected = try? S3Signer(keyID: "key", secret: "good", region: "auto").request(
      call.method, endpoint: URL(string: "https://s3.test")!, path: call.path, query: call.query, headers: signed, date: time)
    guard abs(time.timeIntervalSinceNow) < 900 else { return problem("RequestTimeTooSkewed", 403) }
    guard expected?.value(forHTTPHeaderField: "Authorization") == call["Authorization"] else { return problem("SignatureDoesNotMatch", 403) }
    if !call.body.isEmpty, call["content-md5"] != md5(call.body) { return problem("BadDigest", 400) }

    let parts = call.path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts[0] == "films" else { return problem("NoSuchBucket", 404) }
    let key = parts.count > 1 ? String(parts[1]) : "", query = call.query
    return state.withLock { state in
      switch call.method {
      case "GET" where key.isEmpty && query["uploads"] != nil:
        let list = state.uploads.filter { $0.value.key.hasPrefix(query["prefix"] ?? "") }
        return .xml("<R>" + list.map { "<Upload><Key>\(escapeXML($0.value.key))</Key><UploadId>\($0.key)</UploadId></Upload>" }.joined() + "</R>")
      case "GET" where key.isEmpty:
        // Two at a time, so asking for the next page is part of the test.
        let all = listing(Array(state.files.keys), prefix: query["prefix"] ?? "", delimiter: query["delimiter"])
        let rows = all.folders.map { "<CommonPrefixes><Prefix>\(escapeXML($0))</Prefix></CommonPrefixes>" }
          + all.files.map { "<Contents><Key>\(escapeXML($0))</Key><Size>\(state.files[$0]!.count)</Size><LastModified>2026-01-02T03:04:05.000Z</LastModified></Contents>" }
        let start = Int(query["continuation-token"] ?? "0") ?? 0, more = start + 2 < rows.count
        return .xml(
          "<ListBucketResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">" + rows.dropFirst(start).prefix(2).joined()
            + "<IsTruncated>\(more)</IsTruncated>" + (more ? "<NextContinuationToken>\(start + 2)</NextContinuationToken>" : "") + "</ListBucketResult>")
      case "GET": return state.files[key].map { .file($0, call["range"]) } ?? problem("NoSuchKey", 404)
      case "POST" where query["uploads"] != nil:
        let id = "id/\(state.uploads.count)+="
        state.uploads[id] = (key, [:])
        return .xml("<R><UploadId>\(id)</UploadId></R>")
      case "PUT" where query["uploadId"] != nil:
        guard state.uploads[query["uploadId"]!]?.key == key, let number = Int(query["partNumber"] ?? "") else { return problem("NoSuchUpload", 404) }
        state.uploads[query["uploadId"]!]!.parts[number] = call.body
        return .init(headers: ["ETag": "\"\(md5(call.body))\""])
      case "POST":
        guard let upload = state.uploads[query["uploadId"] ?? ""], let list = XMLElement.parse(call.body)?.all("Part") else { return problem("NoSuchUpload", 404) }
        let numbers = list.compactMap { $0.text("PartNumber").flatMap(Int.init) }
        for (number, part) in zip(numbers, list) {
          guard let data = upload.parts[number], part.text("ETag") == "\"\(md5(data))\"" else { return problem("InvalidPart", 400) }
          if number != numbers.last, data.count < 5 * 1_048_576 { return problem("EntityTooSmall", 400) }
        }
        guard numbers == Array(1...numbers.count) else { return problem("InvalidPartOrder", 400) }
        state.files[key] = numbers.reduce(into: Data()) { $0 += upload.parts[$1]! }
        state.uploads[query["uploadId"]!] = nil
        return .xml("<CompleteMultipartUploadResult/>")
      case "PUT":
        state.files[key] = call.body
        return .init()
      case "DELETE" where query["uploadId"] != nil:
        state.uploads[query["uploadId"]!] = nil
        return .init(status: 204)
      case "DELETE":
        state.files[key] = nil
        return .init(status: 204)
      default: return problem("MethodNotAllowed", 405)
      }
    }
  }
}

final class SimulatedAzure: SimulatedServices.Service {
  static let key = Data("a storage account key of 64 bytes".utf8).base64EncodedString()
  private struct State {
    var files: [String: (data: Data, isFolder: Bool)] = [:]
    var blocks: [String: Data] = [:]
  }
  private let state = Mutex(State())

  func answer(_ call: SimulatedServices.Call) -> SimulatedServices.Answer {
    func problem(_ code: String, _ status: Int) -> SimulatedServices.Answer { .init(status: status, headers: ["x-ms-error-code": code]) }
    // From "Authorize with Shared Key" in Azure's documentation.
    let own = call.headers.filter { $0.key.lowercased().hasPrefix("x-ms-") }.map { "\($0.key.lowercased()):\($0.value)" }.sorted().joined(separator: "\n")
    let resource = "/films" + call.url.path(percentEncoded: true) + call.query.sorted { $0.key < $1.key }.map { "\n\($0.key):\($0.value)" }.joined()
    let length = call.body.isEmpty ? "" : "\(call.body.count)"
    let text = "\(call.method)\n\n\n\(length)\n\(call["Content-MD5"])\n\(call["Content-Type"])\n\n\n\n\n\n\n\(own)\n\(resource)"
    let signature = Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: Data(base64Encoded: Self.key)!)))
    guard call["Authorization"] == "SharedKey films:\(signature.base64EncodedString())" else { return problem("AuthenticationFailed", 403) }
    if !call.body.isEmpty, call["Content-MD5"] != md5(call.body) { return problem("Md5Mismatch", 400) }

    let parts = call.path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts[0] == "container" else { return problem("ContainerNotFound", 404) }
    let name = parts.count > 1 ? String(parts[1]) : "", query = call.query
    return state.withLock { state in
      switch (call.method, query["comp"]) {
      case ("GET", "list"):
        let all = listing(Array(state.files.keys), prefix: query["prefix"] ?? "", delimiter: query["delimiter"])
        let rows = all.folders.map { "<BlobPrefix><Name>\(escapeXML($0))</Name></BlobPrefix>" }
          + all.files.map {
            let file = state.files[$0]!
            return "<Blob><Name>\(escapeXML($0))</Name><Properties><Last-Modified>Fri, 02 Jan 2026 03:04:05 GMT</Last-Modified><Content-Length>\(file.data.count)</Content-Length></Properties><Metadata>\(file.isFolder ? "<hdi_isfolder>true</hdi_isfolder>" : "")</Metadata></Blob>"
          }
        let start = Int(query["marker"] ?? "0") ?? 0, more = start + 2 < rows.count
        return .xml("<EnumerationResults><Blobs>\(rows.dropFirst(start).prefix(2).joined())</Blobs><NextMarker>\(more ? "\(start + 2)" : "")</NextMarker></EnumerationResults>")
      case ("GET", _): return state.files[name].map { .file($0.data, call["x-ms-range"]) } ?? problem("BlobNotFound", 404)
      case ("PUT", "block"):
        state.blocks[name + query["blockid"]!] = call.body
        return .init(status: 201)
      case ("PUT", "blocklist"):
        let ids = XMLElement.parse(call.body)?.all("Latest").map(\.text) ?? []
        guard ids.allSatisfy({ state.blocks[name + $0] != nil }) else { return problem("InvalidBlockList", 400) }
        state.files[name] = (ids.reduce(into: Data()) { $0 += state.blocks[name + $1]! }, false)
        return .init(status: 201)
      case ("PUT", _):
        guard call["x-ms-blob-type"] == "BlockBlob" else { return problem("MissingRequiredHeader", 400) }
        state.files[name] = (call.body, call["x-ms-meta-hdi_isfolder"] == "true")
        return .init(status: 201)
      case ("DELETE", _): return state.files.removeValue(forKey: name) == nil ? problem("BlobNotFound", 404) : .init(status: 202)
      default: return problem("UnsupportedHttpVerb", 405)
      }
    }
  }
}

final class SimulatedBox: SimulatedServices.Service {
  private struct Item {
    var name: String
    var parent: String?
    var data: Data?
  }
  private struct State {
    var items = ["0": Item(name: "")]
    var sessions: [String: (name: String, parent: String, size: Int, parts: [Int: Data], asked: Int)] = [:]
    var count = 100

    mutating func add(_ item: Item) -> SimulatedServices.Answer {
      guard let parent = item.parent, items[parent] != nil else { return .json(["code": "not_found"], 404) }
      guard !items.values.contains(where: { $0.parent == parent && $0.name.lowercased() == item.name.lowercased() }) else {
        return .json(["code": "item_name_in_use"], 409)
      }
      count += 1
      items["\(count)"] = item
      return .json(["id": "\(count)"], 201)
    }
  }
  private let state = Mutex(State())
  private static let partSize = 8 * 1_048_576

  func answer(_ call: SimulatedServices.Call) -> SimulatedServices.Answer {
    let path = call.path
    if path == "oauth2/token" {
      let expected = [
        "grant_type": "client_credentials", "client_id": "client", "client_secret": "good+/= &", "box_subject_type": "enterprise", "box_subject_id": "42",
      ]
      return call.form == expected ? .json(["access_token": "token", "expires_in": 3600]) : .json(["error": "invalid_client"], 400)
    }
    return state.withLock { state in
      let parts = path.split(separator: "/").map(String.init)
      if parts.first == "download" {
        return call["Authorization"].isEmpty ? .file(state.items[parts[1]]!.data!, call["Range"]) : .json(["code": "keys sent to another server"], 400)
      }
      guard call["Authorization"] == "Bearer token" else { return .json([:], 401) }
      let missing = SimulatedServices.Answer.json(["code": "not_found"], 404)
      switch (call.method, parts.count) {
      case ("GET", 4) where parts[3] == "items":
        guard state.items[parts[2]]?.data == nil, state.items[parts[2]] != nil else { return missing }
        return .json([
          "entries": state.items.filter { $0.value.parent == parts[2] }.map { id, item in
            ["id": id, "name": item.name, "type": item.data == nil ? "folder" : "file", "size": item.data?.count ?? 0, "modified_at": "2026-01-02T03:04:05-08:00"]
              as [String: Any]
          }, "next_marker": "",
        ])
      case ("GET", 4): return state.items[parts[2]]?.data == nil ? missing : .init(status: 302, headers: ["Location": "https://box.test/download/\(parts[2])"])
      case ("POST", 2):
        return state.add(Item(name: call.json["name"] as! String, parent: (call.json["parent"] as! [String: String])["id"]))
      case ("DELETE", 3):
        guard state.items[parts[2]] != nil else { return missing }
        var doomed = [parts[2]]
        while let id = doomed.popLast() {
          let children = state.items.filter { $0.value.parent == id }.map(\.key)
          if !children.isEmpty, call.query["recursive"] != "true" { return .json(["code": "folder_not_empty"], 400) }
          doomed += children
          state.items[id] = nil
        }
        return .init(status: 204)
      case ("POST", 4) where parts[3] == "content":
        let boundary = Data(("--" + call["Content-Type"].split(separator: "boundary=")[1]).utf8), gap = Data("\r\n\r\n".utf8)
        let first = call.body.range(of: gap)!, second = call.body.range(of: boundary, in: first.upperBound..<call.body.endIndex)!
        let attributes = try! JSONSerialization.jsonObject(with: call.body[first.upperBound..<second.lowerBound - 2]) as! [String: Any]
        let start = call.body.range(of: gap, in: second.upperBound..<call.body.endIndex)!.upperBound
        let end = call.body.range(of: boundary, options: .backwards)!.lowerBound - 2
        return state.add(Item(name: attributes["name"] as! String, parent: (attributes["parent"] as! [String: String])["id"], data: Data(call.body[start..<end])))
      case ("POST", 4):
        guard let size = call.json["file_size"] as? Int, size >= 20_000_000 else { return .json(["code": "file_size_too_small"], 400) }
        state.count += 1
        state.sessions["\(state.count)"] = (call.json["file_name"] as! String, call.json["folder_id"] as! String, size, [:], 0)
        return .json(["id": "\(state.count)", "part_size": Self.partSize], 201)
      case ("PUT", 5):
        guard let session = state.sessions[parts[4]], let match = call["Content-Range"].wholeMatch(of: /bytes (\d+)-(\d+)\/(\d+)/) else { return missing }
        let start = Int(match.1)!, end = Int(match.2)!
        guard start % Self.partSize == 0, end - start + 1 == call.body.count, Int(match.3) == session.size, call["Digest"] == sha1(call.body) else {
          return .json(["code": "bad_digest"], 400)
        }
        state.sessions[parts[4]]!.parts[start] = call.body
        return .json(["part": ["part_id": "P\(start)", "offset": start, "size": call.body.count, "sha1": "x"]])
      case ("DELETE", 5): return state.sessions.removeValue(forKey: parts[4]) == nil ? missing : .init(status: 204)
      case ("POST", 6):
        guard let session = state.sessions[parts[4]] else { return missing }
        let whole = session.parts.sorted { $0.key < $1.key }.reduce(into: Data()) { $0 += $1.value }
        let listed = (call.json["parts"] as? [[String: Any]] ?? []).map { $0["offset"] as! Int }
        guard whole.count == session.size, call["Digest"] == sha1(whole), listed == session.parts.keys.sorted() else { return .json(["code": "bad_digest"], 400) }
        state.sessions[parts[4]]!.asked += 1
        if session.asked == 0 { return .init(status: 202, headers: ["Retry-After": "0"]) }
        return state.add(Item(name: session.name, parent: session.parent, data: whole))
      default: return .json(["code": "unknown request \(call.method) \(path)"], 400)
      }
    }
  }
}

final class SimulatedOneDrive: SimulatedServices.Service {
  private struct State {
    /// Folders have no data.
    var files: [String: Data?] = ["": nil as Data?]
    var sessions: [(path: String, data: Data)] = []

    mutating func save(_ data: Data?, _ path: String) {
      var parent = CloudPath.parent(path)
      while !parent.isEmpty, files[parent] == nil {
        files.updateValue(nil, forKey: parent)
        parent = CloudPath.parent(parent)
      }
      files.updateValue(data, forKey: path)
    }
  }
  private let state = Mutex(State())

  func answer(_ call: SimulatedServices.Call) -> SimulatedServices.Answer {
    func problem(_ code: String, _ status: Int) -> SimulatedServices.Answer { .json(["error": ["code": code, "message": code]], status) }
    let path = call.path
    if path.hasSuffix("oauth2/v2.0/token") {
      let expected = [
        "grant_type": "client_credentials", "client_id": "client", "client_secret": "good+/= &", "scope": "https://graph.microsoft.com/.default",
      ]
      return path.hasPrefix("tenant/") && call.form == expected ? .json(["access_token": "token", "expires_in": 3600]) : .json(["error": "invalid_client"], 401)
    }
    return state.withLock { state in
      if path.hasPrefix("download/") {
        return call["Authorization"].isEmpty ? .file(state.files[String(path.dropFirst(9))]!!, call["Range"]) : problem("keys sent to another server", 400)
      }
      if path.hasPrefix("session/") {
        guard call["Authorization"].isEmpty else { return problem("token sent to an upload address", 401) }
        let index = Int(path.dropFirst(8))!
        guard call.method == "PUT", let match = call["Content-Range"].wholeMatch(of: /bytes (\d+)-(\d+)\/(\d+)/) else { return .init(status: 204) }
        let start = Int(match.1)!, end = Int(match.2)!, size = Int(match.3)!
        guard start == state.sessions[index].data.count else { return problem("invalidRange", 416) }
        guard call.body.count == end - start + 1, end + 1 == size || call.body.count % 327_680 == 0 else { return problem("invalidRequest", 400) }
        state.sessions[index].data += call.body
        guard end + 1 == size else { return .json([:], 202) }
        state.save(state.sessions[index].data, state.sessions[index].path)
        return .json(["id": "x"], 201)
      }
      guard call["Authorization"] == "Bearer token" else { return problem("InvalidAuthenticationToken", 401) }
      guard path.hasPrefix("v1.0/users/me@example.com/drive/root") else { return problem("Request_ResourceNotFound", 404) }
      var rest = path.dropFirst(36), target = "", action = ""
      if rest.hasPrefix(":/") {
        rest = rest.dropFirst(2)
        if let end = rest.range(of: ":/", options: .backwards) {
          target = String(rest[..<end.lowerBound])
          action = String(rest[end.upperBound...])
        } else { target = String(rest) }
      } else { action = String(rest.dropFirst()) }
      switch (call.method, action) {
      case ("POST", "createUploadSession"):
        state.sessions.append((target, Data()))
        return .json(["uploadUrl": "https://onedrive.test/session/\(state.sessions.count - 1)"])
      case ("PUT", "content"):
        state.save(call.body, target)
        return .json(["id": "x"], 201)
      case _ where state.files[target] == nil: return problem("itemNotFound", 404)
      case ("GET", "content"): return .init(status: 302, headers: ["Location": "https://onedrive.test/download/\(CloudPath.escape(target))"])
      case ("POST", "children"):
        let new = CloudPath.join(target, call.json["name"] as! String)
        guard state.files[new] == nil else { return problem("nameAlreadyExists", 409) }
        state.files.updateValue(nil, forKey: new)
        return .json(["id": "x"], 201)
      case ("GET", "children"):
        let all = state.files.keys.filter { !$0.isEmpty && CloudPath.parent($0) == target }.sorted()
        let skip = Int(call.query["skip"] ?? "0")!
        var page: [String: Any] = [
          "value": all.dropFirst(skip).prefix(1).map { name in
            let data = state.files[name]!
            var item: [String: Any] = ["id": name, "name": CloudPath.name(name), "size": data?.count ?? 0, "lastModifiedDateTime": "2026-01-02T03:04:05Z"]
            if data == nil { item["folder"] = ["childCount": 0] }
            return item
          }
        ]
        if skip + 1 < all.count { page["@odata.nextLink"] = "https://onedrive.test\(call.url.path(percentEncoded: true))?skip=\(skip + 1)" }
        return .json(page)
      case ("DELETE", ""):
        state.files = state.files.filter { $0.key != target && !$0.key.hasPrefix(target + "/") }
        return .init(status: 204)
      default: return problem("unknown request \(call.method) \(path)", 400)
      }
    }
  }
}
