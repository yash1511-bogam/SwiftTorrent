import Foundation
import Synchronization

/// An SFTP server, reached with the SSH client that comes with macOS. It knows every kind of key and
/// protects the connection with post-quantum key exchange wherever the server does too.
final class SFTPDrive: CloudDrive {
  /// Prints the password when SSH asks for it. The app keeps it in its Resources.
  nonisolated(unsafe) static var askpass = Bundle.main.url(forResource: "ssh-askpass", withExtension: "sh")

  private let connection: Connection

  init(_ account: CloudAccount, start: @escaping @Sendable (CloudAccount) async throws -> SSHSession = SSHSession.start) {
    connection = Connection(account, start)
  }

  /// The server's key, once connected, to save with the account.
  var hostKey: String? { get async { await connection.hostKey } }

  /// Connects when needed, and again if the connection was lost since.
  private actor Connection {
    private let account: CloudAccount
    private var client: SFTPClient?
    private var opening: Task<SFTPClient, any Error>?
    private(set) var hostKey: String?
    private let start: @Sendable (CloudAccount) async throws -> SSHSession

    init(_ account: CloudAccount, _ start: @escaping @Sendable (CloudAccount) async throws -> SSHSession) {
      self.account = account
      self.start = start
      hostKey = account.hostKey
    }

    func ready() async throws -> SFTPClient {
      if let client, !client.isClosed { return client }
      if let opening { return try await opening.value }
      var account = account
      account.hostKey = hostKey
      let task = Task { [account, start] in try await SFTPClient.connect(try await start(account)) }
      opening = task
      defer { opening = nil }
      let client = try await task.value
      self.client = client
      hostKey = client.hostKey ?? hostKey
      return client
    }

    func close() {
      client?.close()
      client = nil
    }
  }

  func list(_ folder: String) async throws -> [CloudItem] { try await connection.ready().list(folder) }

  func createFolder(_ path: String) async throws { try await connection.ready().createFolder(path) }

  func delete(_ item: CloudItem) async throws {
    let client = try await connection.ready()
    if item.isFolder {
      for child in try await client.list(item.path) { try await delete(child) }
      try await client.removeFolder(item.path)
    } else {
      try await client.removeFile(item.path)
    }
  }

  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data { try await connection.ready().read(item.path, range) }

  func write(
    to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> any CloudWriter {
    let client = try await connection.ready()
    if checkpoint == nil { try await client.createFolder(CloudPath.parent(path)) }
    let handle = try await client.open(path, keepingContent: checkpoint != nil)
    // The end of what arrived before a connection broke may have gaps, so a little is sent again.
    let start = checkpoint == nil ? 0 : max(try await client.size(of: handle) - 4 * 1_048_576, 0)
    return SFTPWriter(client, path: path, handle: handle, start: start, progress: progress)
  }

  func close() async { await connection.close() }
}

/// Sends a file in small blocks, many on their way at once so distance doesn't slow it down.
private actor SFTPWriter: CloudWriter {
  let start: Int64
  private let client: SFTPClient
  private let path: String
  private let handle: Data
  private let progress: @Sendable (Int64) -> Void
  private var offset: Int64
  private var arrived: Int64
  private var running: [(size: Int64, task: Task<Void, any Error>)] = []
  private static let block = 32_768
  private static let atOnce = 128

  init(_ client: SFTPClient, path: String, handle: Data, start: Int64, progress: @escaping @Sendable (Int64) -> Void) {
    self.client = client
    self.path = path
    self.handle = handle
    self.start = start
    self.progress = progress
    offset = start
    arrived = start
  }

  func write(_ data: Data) async throws {
    var rest = data[...]
    while !rest.isEmpty {
      let block = Data(rest.prefix(Self.block))
      rest = rest.dropFirst(Self.block)
      while running.count >= Self.atOnce { try await collect() }
      let position = offset
      offset += Int64(block.count)
      running.append((Int64(block.count), Task { [client, handle] in try await client.write(block, to: handle, at: position) }))
    }
  }

  private func collect() async throws {
    guard let first = running.first else { return }
    try await first.task.value
    running.removeFirst()
    arrived += first.size
    progress(arrived)
  }

  func finish() async throws {
    while !running.isEmpty { try await collect() }
    try await client.setSize(offset, of: handle)
    try await client.closeHandle(handle)
  }

  func cancel() async {
    for item in running { item.task.cancel() }
    running = []
    try? await client.closeHandle(handle)
    try? await client.removeFile(path)
  }

  func checkpoint() async -> CloudCheckpoint? { CloudCheckpoint(offset: arrived) }
}

/// Speaks SFTP, version 3, with a server at the other end of an SSH connection.
final class SFTPClient: Sendable {
  private struct State {
    var next: UInt32 = 1
    var waiting: [UInt32: CheckedContinuation<Reply, any Error>] = [:]
    var failure: (any Error)?
    /// Where the server puts people when they sign in. Everything is relative to it.
    var home = ""
    var hostKey: String?
  }
  private struct Reply: Sendable {
    var kind: UInt8
    var body: Data
  }

  private let state = Mutex(State())
  private let session: SSHSession
  private let writing = DispatchQueue(label: "SwiftTorrent.sftp.write", qos: .utility)

  var isClosed: Bool { state.withLock { $0.failure != nil } }
  var hostKey: String? { state.withLock { $0.hostKey } }

  private init(_ session: SSHSession) { self.session = session }

  static func connect(_ session: SSHSession) async throws -> SFTPClient {
    let client = SFTPClient(session)
    do {
      let greeting = try await client.hello()
      guard greeting.kind == 2 else { throw CloudError.noFileAccess }
      let home = try await client.realPath(".")
      let key = client.session.hostKey()
      client.state.withLock {
        $0.home = home
        $0.hostKey = key
      }
      return client
    } catch {
      client.close()
      throw error
    }
  }

  func close() { fail(CloudError.offline) }

  private func fail(_ error: any Error) {
    let waiting = state.withLock { state in
      if state.failure == nil { state.failure = error }
      defer { state.waiting = [:] }
      return Array(state.waiting.values)
    }
    for continuation in waiting { continuation.resume(throwing: error) }
    session.stop()
  }

  // MARK: Files

  private func full(_ path: String) -> String {
    let home = state.withLock { $0.home }
    return path.isEmpty ? home : home == "/" ? "/" + path : home + "/" + path
  }

  func list(_ folder: String) async throws -> [CloudItem] {
    let name = CloudPath.name(folder)
    let handle = try handle(try await send(11) { $0.append(string: self.full(folder)) }, name)
    var items: [CloudItem] = []
    while true {
      let reply = try await send(12) { $0.append(string: handle) }
      guard reply.kind == 104 else {
        try check(reply, name, allowsEnd: true)
        break
      }
      var reader = SFTPReader(reply.body)
      for _ in 0..<(try reader.integer()) {
        let name = String(decoding: try reader.string(), as: UTF8.self)
        _ = try reader.string()
        let attributes = try reader.attributes()
        // Folders and files, and links, whose targets aren't looked up.
        guard CloudPath.isValidName(name) else { continue }
        let kind = (attributes.permissions ?? 0o100000) & 0o170000
        guard kind == 0o040000 || kind == 0o100000 else { continue }
        items.append(
          CloudItem(
            path: CloudPath.join(folder, name), isFolder: kind == 0o040000, size: kind == 0o040000 ? nil : attributes.size,
            modified: attributes.modified))
      }
    }
    try await closeHandle(handle)
    return items
  }

  func createFolder(_ path: String) async throws {
    guard !path.isEmpty else { return }
    if try await isFolder(path) { return }
    try await createFolder(CloudPath.parent(path))
    try check(
      try await send(14) {
        $0.append(string: self.full(path))
        $0.append(integer: 0)
      }, CloudPath.name(path))
  }

  private func isFolder(_ path: String) async throws -> Bool {
    let reply = try await send(17) { $0.append(string: self.full(path)) }
    guard reply.kind == 105 else { return false }
    var reader = SFTPReader(reply.body)
    return (try reader.attributes().permissions ?? 0) & 0o170000 == 0o040000
  }

  func removeFile(_ path: String) async throws { try check(try await send(13) { $0.append(string: self.full(path)) }, CloudPath.name(path)) }
  func removeFolder(_ path: String) async throws { try check(try await send(15) { $0.append(string: self.full(path)) }, CloudPath.name(path)) }

  func open(_ path: String, keepingContent: Bool) async throws -> Data {
    let name = CloudPath.name(path)
    let reply = try await send(3) {
      $0.append(string: self.full(path))
      $0.append(integer: keepingContent ? 0x0A : 0x1A)  // Write and create, and empty it first unless it's continued.
      $0.append(integer: 0)
    }
    return try handle(reply, name)
  }

  func size(of handle: Data) async throws -> Int64 {
    let reply = try await send(8) { $0.append(string: handle) }
    guard reply.kind == 105 else { return 0 }
    var reader = SFTPReader(reply.body)
    return try reader.attributes().size ?? 0
  }

  func setSize(_ size: Int64, of handle: Data) async throws {
    // Only matters if a longer file was continued. Not every server allows it, so a refusal is fine.
    _ = try await send(10) {
      $0.append(string: handle)
      $0.append(integer: 1)
      $0.append(long: UInt64(size))
    }
  }

  func write(_ data: Data, to handle: Data, at offset: Int64) async throws {
    let reply = try await send(6) {
      $0.append(string: handle)
      $0.append(long: UInt64(offset))
      $0.append(string: data)
    }
    try check(reply, "", isWriting: true)
  }

  func closeHandle(_ handle: Data) async throws { try check(try await send(4) { $0.append(string: handle) }, "", isWriting: true) }

  func read(_ path: String, _ range: Range<Int64>) async throws -> Data {
    let name = CloudPath.name(path)
    let handle = try handle(
      try await send(3) {
        $0.append(string: self.full(path))
        $0.append(integer: 1)
        $0.append(integer: 0)
      }, name)
    let starts = stride(from: range.lowerBound, to: range.upperBound, by: 32_768)
    let result = try await withThrowingTaskGroup(of: (Int64, Data).self) { group in
      for start in starts {
        group.addTask { (start, try await self.readBlock(handle, start..<min(start + 32_768, range.upperBound), name)) }
      }
      var output = Data(count: range.count)
      var end = 0
      for try await (start, data) in group {
        let position = Int(start - range.lowerBound)
        output.replaceSubrange(position..<position + data.count, with: data)
        end = max(end, position + data.count)
      }
      return output.prefix(end)
    }
    try await closeHandle(handle)
    return Data(result)
  }

  /// Servers may send less than was asked for, so the rest is asked for again.
  private func readBlock(_ handle: Data, _ range: Range<Int64>, _ name: String) async throws -> Data {
    var data = Data()
    while data.count < range.count {
      let offset = range.lowerBound + Int64(data.count)
      let reply = try await send(5) {
        $0.append(string: handle)
        $0.append(long: UInt64(offset))
        $0.append(integer: UInt32(range.upperBound - offset))
      }
      guard reply.kind == 103 else {
        try check(reply, name, allowsEnd: true)
        break
      }
      var reader = SFTPReader(reply.body)
      let part = try reader.string()
      if part.isEmpty { break }
      data += part
    }
    return data
  }

  private func realPath(_ path: String) async throws -> String {
    let reply = try await send(16) { $0.append(string: path) }
    guard reply.kind == 104 else {
      try check(reply, "")
      return "/"
    }
    var reader = SFTPReader(reply.body)
    _ = try reader.integer()
    return String(decoding: try reader.string(), as: UTF8.self)
  }

  // MARK: Messages

  private func handle(_ reply: Reply, _ name: String) throws -> Data {
    guard reply.kind == 102 else {
      try check(reply, name)
      throw CloudError.busy
    }
    var reader = SFTPReader(reply.body)
    return try reader.string()
  }

  private func check(_ reply: Reply, _ name: String, allowsEnd: Bool = false, isWriting: Bool = false) throws {
    guard reply.kind == 101 else { return }
    var reader = SFTPReader(reply.body)
    let code = try reader.integer()
    let message = (try? reader.string()).map { String(decoding: $0, as: UTF8.self) } ?? ""
    switch code {
    case 0: return
    case 1 where allowsEnd: return
    case 2: throw CloudError.notFound(name)
    case 3: throw CloudError.accessDenied
    case 6, 7: throw CloudError.offline
    // Version 3 has no code of its own for a full disk.
    case 4 where isWriting || message.localizedCaseInsensitiveContains("space") || message.localizedCaseInsensitiveContains("quota"):
      throw CloudError.storageFull
    default: throw CloudError.server(message.isEmpty ? String(localized: "The server couldn’t do this.") : message)
    }
  }

  /// The first message, which has no number.
  private func hello() async throws -> Reply {
    startReading()
    return try await withCheckedThrowingContinuation { continuation in
      register(0, continuation)
      transmit(Data([1, 0, 0, 0, 3]))
    }
  }

  private func send(_ kind: UInt8, _ fill: (inout Data) -> Void) async throws -> Reply {
    var fields = Data()
    fill(&fields)
    let body = fields
    return try await withCheckedThrowingContinuation { continuation in
      let id = state.withLock { state in
        defer { state.next &+= state.next == .max ? 2 : 1 }
        return state.next
      }
      register(id, continuation)
      var message = Data([kind])
      message.append(integer: id)
      transmit(message + body)
    }
  }

  private func register(_ id: UInt32, _ continuation: CheckedContinuation<Reply, any Error>) {
    let failure = state.withLock { state in
      if state.failure == nil { state.waiting[id] = continuation }
      return state.failure
    }
    if let failure { continuation.resume(throwing: failure) }
  }

  private func transmit(_ message: Data) {
    var packet = Data()
    packet.append(integer: UInt32(message.count))
    let whole = packet + message
    writing.async { [self] in
      do { try session.input.write(contentsOf: whole) } catch { fail(session.problem()) }
    }
  }

  private func startReading() {
    Thread.detachNewThread { [self] in
      func read(_ count: Int) -> Data? {
        var data = Data()
        while data.count < count {
          guard let part = try? session.output.read(upToCount: count - data.count), !part.isEmpty else { return nil }
          data += part
        }
        return data
      }
      while let header = read(4) {
        let length = Int(header.reduce(0) { $0 << 8 | UInt32($1) })
        guard (1...(4 * 1_048_576)).contains(length), let message = read(length) else { break }
        let kind = message[0]
        let isGreeting = kind == 2
        guard isGreeting || length >= 5 else { break }
        let id = isGreeting ? 0 : message[1..<5].reduce(0) { $0 << 8 | UInt32($1) }
        let continuation = state.withLock { $0.waiting.removeValue(forKey: id) }
        continuation?.resume(returning: Reply(kind: kind, body: Data(message.dropFirst(isGreeting ? 1 : 5))))
      }
      fail(session.problem())
    }
  }
}

private struct SFTPReader {
  private var data: Data
  init(_ data: Data) { self.data = data }

  mutating func take(_ count: Int) throws -> Data {
    guard count >= 0, data.count >= count else { throw CloudError.busy }
    defer { data = Data(data.dropFirst(count)) }
    return Data(data.prefix(count))
  }
  mutating func integer() throws -> UInt32 { try take(4).reduce(0) { $0 << 8 | UInt32($1) } }
  mutating func long() throws -> UInt64 { try take(8).reduce(0) { $0 << 8 | UInt64($1) } }
  mutating func string() throws -> Data { try take(Int(try integer())) }

  mutating func attributes() throws -> (size: Int64?, permissions: UInt32?, modified: Date?) {
    let flags = try integer()
    let size = flags & 1 != 0 ? Int64(clamping: try long()) : nil
    if flags & 2 != 0 { _ = try take(8) }
    let permissions = flags & 4 != 0 ? try integer() : nil
    var modified: Date?
    if flags & 8 != 0 {
      _ = try integer()
      modified = Date(timeIntervalSince1970: TimeInterval(try integer()))
    }
    if flags & 0x8000_0000 != 0 {
      for _ in 0..<(try integer()) {
        _ = try string()
        _ = try string()
      }
    }
    return (size, permissions, modified)
  }
}

extension Data {
  fileprivate mutating func append(integer: UInt32) { Swift.withUnsafeBytes(of: integer.bigEndian) { append(contentsOf: $0) } }
  fileprivate mutating func append(long: UInt64) { Swift.withUnsafeBytes(of: long.bigEndian) { append(contentsOf: $0) } }
  fileprivate mutating func append(string: Data) {
    append(integer: UInt32(string.count))
    append(string)
  }
  fileprivate mutating func append(string: String) { append(string: Data(string.utf8)) }
}

/// Runs macOS's SSH client. The password reaches it through a pipe and the private key through a key
/// agent of its own, so neither is ever in a file, a command line or the environment.
final class SSHSession: @unchecked Sendable {
  let input: FileHandle
  let output: FileHandle
  private let ssh: Process
  private let folder: URL
  private let errors: ErrorText
  private let host: String
  /// Stops offering the password, once it's no longer needed.
  private let signedIn: @Sendable () -> Void

  private final class ErrorText: Sendable {
    private let text = Mutex("")
    func append(_ data: Data) { text.withLock { $0 += String(decoding: data, as: UTF8.self) } }
    var value: String { text.withLock { $0 } }
  }

  private init(
    ssh: Process, folder: URL, host: String, input: FileHandle, output: FileHandle, errors: ErrorText,
    signedIn: @escaping @Sendable () -> Void = {}
  ) {
    self.signedIn = signedIn
    self.ssh = ssh
    self.folder = folder
    self.host = host
    self.input = input
    self.output = output
    self.errors = errors
  }

  deinit { stop() }

  static func start(_ account: CloudAccount) async throws -> SSHSession {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try open(account) }) }
    }
  }

  private static func open(_ account: CloudAccount) throws -> SSHSession {
    let text = account[.host]
    let url = text.contains("://") ? URL(string: text) : nil
    let host = url?.host() ?? text.split(separator: "/").first.map(String.init) ?? text
    let user = account[.username]
    // Neither may look like one of SSH's options.
    guard !host.hasPrefix("-"), !user.hasPrefix("-"), !host.isEmpty, !(host + user).contains(where: \.isWhitespace) else {
      throw CloudError.hostNotFound(host)
    }
    guard let askpass = SFTPDrive.askpass else { throw CloudError.busy }

    // Names in it stay short: the agent's socket has a limit of about 100 characters.
    let folder = FileManager.default.temporaryDirectory.appending(path: "ssh-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var agent: Process?
    do {
      if let key = account.hostKey { try Data((key + "\n").utf8).write(to: folder.appending(path: "hosts")) }
      let environment = [
        "PATH": "/usr/bin:/bin", "HOME": folder.path, "SSH_ASKPASS": askpass.path, "SSH_ASKPASS_REQUIRE": "force",
        "SWIFTTORRENT_PIPE": folder.appending(path: "secret").path,
      ]
      let secret = SecretPipe(folder.appending(path: "secret"))

      func process(_ tool: String, _ arguments: [String], _ extra: [String: String] = [:]) -> Process {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/\(tool)")
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.environment = environment.merging(extra) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
      }

      let key = account[.privateKey]
      if !key.isEmpty {
        let running = process("ssh-agent", ["-D", "-a", "agent"])
        try running.run()
        agent = running
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: folder.appending(path: "agent").path) { usleep(20_000) }
        let adding = process("ssh-add", ["-q", "-t", "120", "-"], ["SSH_AUTH_SOCK": "agent"])
        let pipe = Pipe()
        adding.standardInput = pipe
        secret.offer(account[.password], isOnce: true)
        try adding.run()
        // Keys copied from elsewhere may have Windows line ends or lack the last one.
        try? pipe.fileHandleForWriting.write(contentsOf: Data((key.replacingOccurrences(of: "\r\n", with: "\n") + "\n").utf8))
        try? pipe.fileHandleForWriting.close()
        adding.waitUntilExit()
        secret.withdraw()
        guard adding.terminationStatus == 0 else { throw CloudError.invalidPrivateKey }
      }

      var options = [
        "-F", "/dev/null", "-T", "-x", "-a", "-o", "UserKnownHostsFile=hosts", "-o", "GlobalKnownHostsFile=/dev/null", "-o", "HashKnownHosts=no",
        "-o", "StrictHostKeyChecking=accept-new", "-o", "UpdateHostKeys=no", "-o", "NumberOfPasswordPrompts=1", "-o", "ConnectTimeout=20",
        "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=4", "-o", "IdentityFile=none", "-o", "LogLevel=ERROR",
        "-o", "PreferredAuthentications=\(key.isEmpty ? "" : "publickey,")password,keyboard-interactive",
      ]
      options += key.isEmpty ? ["-o", "IdentityAgent=none", "-o", "PubkeyAuthentication=no"] : ["-o", "IdentityAgent=agent"]
      if let port = Int(account[.port]) ?? url?.port { options += ["-p", "\(port)"] }
      let ssh = process("ssh", options + ["-l", user, "-s", "--", host, "sftp"])
      let input = Pipe(), output = Pipe(), error = Pipe()
      ssh.standardInput = input
      ssh.standardOutput = output
      ssh.standardError = error
      // Writing after SSH ended should be an error, not the end of the app.
      _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
      let errors = ErrorText()
      error.fileHandleForReading.readabilityHandler = { handle in
        let data = handle.availableData
        if data.isEmpty { handle.readabilityHandler = nil } else { errors.append(data) }
      }
      secret.offer(account[.password])
      ssh.terminationHandler = { _ in secret.withdraw() }
      try ssh.run()
      return SSHSession(
        ssh: ssh, folder: folder, host: host, input: input.fileHandleForWriting, output: output.fileHandleForReading, errors: errors,
        signedIn: { [agent] in
          secret.withdraw()
          // Its key isn't needed anymore either.
          if agent?.isRunning == true { agent?.terminate() }
        })
    } catch {
      agent?.terminate()
      try? FileManager.default.removeItem(at: folder)
      throw error
    }
  }

  /// Talks to a server program directly, without a network or signing in. For tests.
  static func direct(_ program: URL, _ arguments: [String]) throws -> SSHSession {
    let folder = FileManager.default.temporaryDirectory.appending(path: "direct-\(UUID().uuidString)")
    let process = Process(), input = Pipe(), output = Pipe()
    process.executableURL = program
    process.arguments = arguments
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    try process.run()
    return SSHSession(
      ssh: process, folder: folder, host: "", input: input.fileHandleForWriting, output: output.fileHandleForReading, errors: ErrorText())
  }

  func stop() {
    signedIn()
    if ssh.isRunning { ssh.terminate() }
    try? FileManager.default.removeItem(at: folder)
  }

  /// The server's key as SSH saved it. Asked for once signed in.
  func hostKey() -> String? {
    signedIn()
    guard let text = try? String(contentsOf: folder.appending(path: "hosts"), encoding: .utf8) else { return nil }
    return text.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") }.joined(separator: "\n")
  }

  /// Why the connection ended, from what SSH said about it.
  func problem() -> CloudError {
    // Its last words can arrive a moment after the connection is gone.
    for _ in 0..<20 where ssh.isRunning || errors.value.isEmpty { usleep(20_000) }
    let text = errors.value
    let reasons: [(String, CloudError)] = [
      ("IDENTIFICATION HAS CHANGED", .serverChanged), ("Host key verification failed", .serverChanged), ("Permission denied", .invalidCredentials),
      ("Too many authentication failures", .invalidCredentials), ("Could not resolve", .hostNotFound(host)), ("Connection refused", .refused(host)),
      ("timed out", .timedOut), ("Network is unreachable", .offline), ("No route to host", .offline), ("subsystem request failed", .noFileAccess),
      ("Unable to negotiate", .noEncryption),
    ]
    return reasons.first { text.localizedCaseInsensitiveContains($0.0) }?.1 ?? .offline
  }
}

/// Gives a secret to a program that asks for it, through a named pipe that never holds it on disk.
private final class SecretPipe: Sendable {
  private let url: URL
  private let current = Mutex<Flag?>(nil)

  init(_ url: URL) { self.url = url }

  /// Answers until it's withdrawn: SSH can ask once for each way of signing in.
  /// - Parameter isOnce: Whether to answer with nothing from the second time on, which makes a program
  ///   that would keep asking after a wrong answer give up.
  func offer(_ secret: String, isOnce: Bool = false) {
    guard mkfifo(url.path, 0o600) == 0 || errno == EEXIST else { return }
    let isOver = Flag()
    current.withLock { $0 = isOver }
    let path = url.path
    Thread.detachNewThread {
      var bytes = Array((secret + "\n").utf8)
      while !isOver.isSet {
        // Waits here until someone reads.
        let pipe = Darwin.open(path, O_WRONLY)
        guard pipe >= 0 else { return }
        _ = fcntl(pipe, F_SETNOSIGPIPE, 1)
        if !isOver.isSet { _ = bytes.withUnsafeBytes { Darwin.write(pipe, $0.baseAddress, $0.count) } }
        Darwin.close(pipe)
        if isOnce { bytes = Array("\n".utf8) }
        usleep(100_000)  // Lets the reader see the end before the next answer.
      }
    }
  }

  func withdraw() {
    guard let isOver = current.withLock({ flag in defer { flag = nil }; return flag }) else { return }
    isOver.set()
    let pipe = Darwin.open(url.path, O_RDONLY | O_NONBLOCK)
    guard pipe >= 0 else { return }
    usleep(20_000)
    Darwin.close(pipe)
  }
}
