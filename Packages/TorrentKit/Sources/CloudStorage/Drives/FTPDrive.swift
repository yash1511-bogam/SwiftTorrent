import CCurl
import Foundation
import Synchronization

/// An FTP server, protected with TLS unless the person chose otherwise.
final class FTPDrive: CloudDrive {
  private let server: FTPServer
  /// Looking around and playing happen side by side, so each has its own connection.
  private let browsing: FTPConnection
  private let reading: FTPConnection

  init(_ account: CloudAccount) {
    server = FTPServer(account)
    browsing = FTPConnection(server)
    reading = FTPConnection(server)
  }

  func list(_ folder: String) async throws -> [CloudItem] {
    let name = CloudPath.name(folder)
    do {
      let text = try await browsing.run(.init(path: folder, isFolder: true, listing: "MLSD"), name: name)
      return FTPListing.machine(String(decoding: text, as: UTF8.self), in: folder)
    } catch FTPServer.Unsupported.command {
      let text = try await browsing.run(.init(path: folder, isFolder: true), name: name)
      return FTPListing.unix(String(decoding: text, as: UTF8.self), in: folder)
    }
  }

  func createFolder(_ path: String) async throws {
    guard !path.isEmpty else { return }
    let parent = CloudPath.parent(path), name = CloudPath.name(path)
    if try await exists(path) { return }
    if !parent.isEmpty { try await createFolder(parent) }
    try await browsing.run(.init(command: "MKD \(path)"), name: name)
  }

  private func exists(_ folder: String) async throws -> Bool {
    do { return try await list(CloudPath.parent(folder)).contains { $0.path == folder && $0.isFolder } } catch CloudError.notFound { return false }
  }

  func delete(_ item: CloudItem) async throws {
    if item.isFolder {
      for child in try await list(item.path) { try await delete(child) }
      try await browsing.run(.init(command: "RMD \(item.path)"), name: item.name)
    } else {
      try await browsing.run(.init(command: "DELE \(item.path)"), name: item.name)
    }
  }

  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data {
    try await reading.run(.init(path: item.path, range: "\(range.lowerBound)-\(range.upperBound - 1)"), name: item.name)
  }

  func write(
    to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> any CloudWriter {
    var start: Int64 = 0
    if checkpoint != nil {
      // What the server really has is what counts.
      start = try await list(CloudPath.parent(path)).first { $0.path == path }?.size ?? 0
    } else {
      try await createFolder(CloudPath.parent(path))
    }
    return FTPWriter(FTPConnection(server), path: path, start: start, progress: progress) { [browsing] in
      _ = try? await browsing.run(.init(command: "DELE \(path)"), name: CloudPath.name(path))
    }
  }

  func close() async {
    browsing.close()
    reading.close()
  }
}

/// Where a server is and how to sign in.
struct FTPServer: Sendable {
  /// The server doesn't know a newer command, so an older one is tried.
  enum Unsupported: Error { case command }

  let host: String
  let port: Int?
  let security: FTPSecurity
  let user: String
  let password: String

  init(_ account: CloudAccount) {
    // People paste whole addresses, too.
    let text = account[.host]
    let url = text.contains("://") ? URL(string: text) : nil
    host = url?.host() ?? text.split(separator: "/").first.map(String.init) ?? text
    port = Int(account[.port]) ?? url?.port
    security = FTPSecurity(rawValue: account[.security]) ?? .explicitTLS
    user = account[.username]
    password = account[.password]
  }

  func url(_ path: String, isFolder: Bool) -> String {
    let scheme = security == .implicitTLS ? "ftps" : "ftp"
    let escaped = CloudPath.escape(path)
    return "\(scheme)://\(host.contains(":") ? "[\(host)]" : host)\(port.map { ":\($0)" } ?? "")/\(escaped)\(isFolder && !escaped.isEmpty ? "/" : "")"
  }

  func problem(_ code: Int32, reply: Int, name: String) -> any Error {
    switch code {
    case 6: CloudError.hostNotFound(host)
    case 7: CloudError.refused(host)
    case 28: CloudError.timedOut
    case 35 where security == .implicitTLS, 64: CloudError.noEncryption
    case 51, 58, 60, 77, 83, 90, 91: CloudError.untrustedCertificate
    case 67: CloudError.invalidCredentials
    case 70: CloudError.storageFull
    case 42: CancellationError()
    case 18, 52, 55, 56, 8, 12, 35: CloudError.offline
    default:
      switch reply {
      case 430, 530: CloudError.invalidCredentials
      case 452, 552: CloudError.storageFull
      case 500...504: Unsupported.command
      case 521: CloudError.alreadyExists(name)
      case 550 where code == 9 || code == 78 || code == 19: CloudError.notFound(name)
      case 532, 550, 553: CloudError.accessDenied
      case 421, 425, 426: CloudError.busy
      default: CloudError.busy
      }
    }
  }
}

/// One connection, which does one thing at a time.
final class FTPConnection: @unchecked Sendable {
  struct Request: Sendable {
    var path = ""
    var isFolder = false
    var listing: String?
    var command: String?
    var range: String?
    var append = false
  }

  private let server: FTPServer
  private let queue = DispatchQueue(label: "SwiftTorrent.ftp", qos: .utility)
  /// Only touched on `queue`.
  private var handle: UnsafeMutableRawPointer?

  init(_ server: FTPServer) { self.server = server }
  deinit { if let handle { ccurl_close(handle) } }

  func close() {
    queue.async {
      if let handle = self.handle { ccurl_close(handle) }
      self.handle = nil
    }
  }

  fileprivate final class Exchange {
    var received = Data()
    let pipe: BytePipe?
    let isCancelled: () -> Bool
    let progress: ((Int64) -> Void)?
    init(pipe: BytePipe?, isCancelled: @escaping () -> Bool, progress: ((Int64) -> Void)?) {
      self.pipe = pipe
      self.isCancelled = isCancelled
      self.progress = progress
    }
  }

  @discardableResult
  func run(_ request: Request, name: String, sending pipe: BytePipe? = nil, progress: (@Sendable (Int64) -> Void)? = nil) async throws -> Data {
    // A line break would start another command.
    guard !(request.path + (request.command ?? "")).unicodeScalars.contains(where: { $0.value < 32 }) else { throw CloudError.invalidName }
    let cancelled = Flag()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
        queue.async {
          continuation.resume(
            with: Result { try self.perform(request, name, Exchange(pipe: pipe, isCancelled: { cancelled.isSet }, progress: progress)) })
        }
      }
    } onCancel: {
      cancelled.set()
      pipe?.stop()
    }
  }

  private func perform(_ request: Request, _ name: String, _ exchange: Exchange) throws -> Data {
    if handle == nil { handle = ccurl_open() }
    guard let handle else { throw CloudError.busy }
    let security: ccurl_security =
      switch server.security {
      case .none: ccurl_plain
      case .explicitTLS: ccurl_explicit_tls
      case .implicitTLS: ccurl_implicit_tls
      }
    var reply = 0
    let context = Unmanaged.passUnretained(exchange).toOpaque()
    let code = withStrings([server.url(request.path, isFolder: request.isFolder), server.user, server.password]) { base in
      withOptionalString(request.listing) { listing in
        withOptionalString(request.command) { command in
          withOptionalString(request.range) { range in
            var options = ccurl_request(
              url: base[0], user: base[1], password: base[2], security: security, listing: listing, command: command, range: range,
              upload: exchange.pipe == nil ? 0 : 1, append: request.append ? 1 : 0)
            return ccurl_perform(
              handle, &options,
              { bytes, count, context in
                let exchange = Unmanaged<Exchange>.fromOpaque(context!).takeUnretainedValue()
                exchange.received.append(UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self), count: count)
                return count
              },
              { bytes, count, context in
                let exchange = Unmanaged<Exchange>.fromOpaque(context!).takeUnretainedValue()
                return exchange.pipe?.read(into: UnsafeMutableRawBufferPointer(start: bytes, count: count)) ?? ccurl_stop
              },
              { context, uploaded in
                let exchange = Unmanaged<Exchange>.fromOpaque(context!).takeUnretainedValue()
                exchange.progress?(uploaded)
                return exchange.isCancelled() ? 1 : 0
              }, context, &reply)
          }
        }
      }
    }
    if code != 0 {
      let problem = server.problem(code, reply: reply, name: name)
      // After a failure the connection may be in any state, so the next request starts a new one.
      ccurl_close(handle)
      self.handle = nil
      throw problem
    }
    return exchange.received
  }

  private func withStrings<R>(_ strings: [String], _ body: ([UnsafePointer<CChar>]) -> R) -> R {
    let copies = strings.map { strdup($0)! }
    defer {
      // The password was in one of these.
      for copy in copies {
        memset_s(copy, strlen(copy), 0, strlen(copy))
        free(copy)
      }
    }
    return body(copies.map { UnsafePointer($0) })
  }

  private func withOptionalString<R>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
    if let string { string.withCString(body) } else { body(nil) }
  }
}

final class Flag: Sendable {
  private let value = Atomic(false)
  var isSet: Bool { value.load(ordering: .relaxed) }
  func set() { value.store(true, ordering: .relaxed) }
}

/// Hands bytes from async code to code that waits for them, holding only a few megabytes.
final class BytePipe: @unchecked Sendable {
  private let condition = NSCondition()
  private var chunks: [Data] = []
  private var count = 0
  private var isEnded = false
  private var isStopped = false
  private var waiting: [CheckedContinuation<Void, Never>] = []
  private let capacity: Int

  init(capacity: Int = 8 * 1_048_576) { self.capacity = capacity }

  /// Returns false once the other side is gone.
  func write(_ data: Data) async -> Bool {
    guard !data.isEmpty else { return true }
    await withCheckedContinuation { continuation in
      condition.withLock {
        if isStopped || count < capacity { continuation.resume() } else { waiting.append(continuation) }
      }
    }
    return condition.withLock {
      guard !isStopped else { return false }
      chunks.append(data)
      count += data.count
      condition.signal()
      return true
    }
  }

  func end() {
    condition.withLock {
      isEnded = true
      condition.signal()
    }
  }

  func stop() {
    let released = condition.withLock {
      isStopped = true
      chunks = []
      condition.broadcast()
      defer { waiting = [] }
      return waiting
    }
    for continuation in released { continuation.resume() }
  }

  /// Waits for bytes. Returns 0 at the end.
  func read(into buffer: UnsafeMutableRawBufferPointer) -> Int {
    condition.lock()
    while chunks.isEmpty, !isEnded, !isStopped { condition.wait() }
    guard !isStopped else {
      condition.unlock()
      return ccurl_stop
    }
    guard let first = chunks.first else {
      condition.unlock()
      return 0
    }
    let length = min(first.count, buffer.count)
    first.copyBytes(to: buffer, count: length)
    if length == first.count { chunks.removeFirst() } else { chunks[0] = Data(first.dropFirst(length)) }
    count -= length
    let released = count < capacity ? waiting : []
    if !released.isEmpty { waiting = [] }
    condition.unlock()
    for continuation in released { continuation.resume() }
    return length
  }
}

/// Sends a file in one long upload.
private actor FTPWriter: CloudWriter {
  let start: Int64
  private let pipe = BytePipe()
  private let upload: Task<Void, any Error>
  private let connection: FTPConnection
  private let discard: @Sendable () async -> Void

  init(
    _ connection: FTPConnection, path: String, start: Int64, progress: @escaping @Sendable (Int64) -> Void,
    discard: @escaping @Sendable () async -> Void
  ) {
    self.connection = connection
    self.start = start
    self.discard = discard
    let pipe = pipe
    upload = Task {
      do {
        try await connection.run(.init(path: path, append: start > 0), name: CloudPath.name(path), sending: pipe) { progress(start + $0) }
      } catch {
        pipe.stop()
        throw error
      }
    }
  }

  func write(_ data: Data) async throws {
    // When the upload failed, its error says why.
    guard await pipe.write(data) else {
      try await upload.value
      throw CancellationError()
    }
  }

  func finish() async throws {
    pipe.end()
    try await withTaskCancellationHandler { try await upload.value } onCancel: { upload.cancel() }
    connection.close()
  }

  func cancel() async {
    upload.cancel()
    pipe.stop()
    _ = try? await upload.value
    connection.close()
    await discard()
  }

  /// The server knows how much it has, so there's nothing to remember but that it was started.
  func checkpoint() async -> CloudCheckpoint? { CloudCheckpoint(offset: start) }
}

/// Reads folder listings.
enum FTPListing {
  /// The standard format of newer servers: "type=file;size=12;modify=20260102030405; name".
  static func machine(_ text: String, in folder: String) -> [CloudItem] {
    text.split(whereSeparator: \.isNewline).compactMap { line in
      guard let space = line.firstIndex(of: " ") else { return nil }
      let name = String(line[line.index(after: space)...])
      var facts: [String: String] = [:]
      for fact in line[..<space].split(separator: ";") {
        let pair = fact.split(separator: "=", maxSplits: 1)
        if pair.count == 2 { facts[pair[0].lowercased()] = String(pair[1]) }
      }
      let type = facts["type"]?.lowercased() ?? "file"
      guard type == "file" || type == "dir", CloudPath.isValidName(name) else { return nil }
      return CloudItem(
        path: CloudPath.join(folder, name), isFolder: type == "dir", size: type == "dir" ? nil : facts["size"].flatMap(Int64.init),
        modified: facts["modify"].flatMap(date))
    }
  }

  /// What "ls -l" prints, which older servers send.
  static func unix(_ text: String, in folder: String) -> [CloudItem] {
    text.split(whereSeparator: \.isNewline).compactMap { line in
      let parts = line.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: true)
      guard parts.count == 9, let kind = parts[0].first, kind == "d" || kind == "-" else { return nil }
      let name = String(parts[8])
      guard CloudPath.isValidName(name) else { return nil }
      return CloudItem(path: CloudPath.join(folder, name), isFolder: kind == "d", size: kind == "d" ? nil : Int64(parts[4]))
    }
  }

  private static func date(_ text: String) -> Date? {
    let digits = text.prefix(14)
    guard digits.count == 14, let number = Int(digits) else { return nil }
    return DateComponents(
      calendar: Calendar(identifier: .gregorian), timeZone: .gmt, year: number / 10_000_000_000, month: number / 100_000_000 % 100,
      day: number / 1_000_000 % 100, hour: number / 10_000 % 100, minute: number / 100 % 100, second: number % 100
    ).date
  }
}
