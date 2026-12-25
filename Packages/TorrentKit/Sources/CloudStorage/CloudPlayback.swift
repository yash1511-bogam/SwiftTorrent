import Foundation
import Network
import Synchronization
import UniformTypeIdentifiers

/// Lets a player on this Mac play a file from cloud storage. It fetches the part that's needed, a few
/// megabytes at a time and a little ahead, so playing and skipping around never wait for the whole file.
/// Nothing is saved.
public actor CloudPlayback {
  private var listener: NWListener?
  private var port: UInt16?
  private let files = Files()

  public init() {}

  private final class Files: Sendable {
    let readers = Mutex<[String: RangeReader]>([:])
    func reader(_ key: String) -> RangeReader? { readers.withLock { $0[key] } }
  }

  /// An address for a player. It has a random part, so nobody else on this Mac can guess it.
  public func address(for item: CloudItem, on drive: any CloudDrive) async throws -> URL {
    guard let size = item.size, size > 0 else { throw CloudError.notFound(item.name) }
    try await start()
    let key = UUID().uuidString, reader = RangeReader(drive, item, size: size)
    await reader.findIndex()
    files.readers.withLock { $0[key] = reader }
    let name = await reader.playlist == nil ? CloudPath.escape(item.name, keepingSlashes: false) : "index.m3u8"
    guard let port, let url = URL(string: "http://127.0.0.1:\(port)/\(key)/\(name)") else { throw CloudError.busy }
    return url
  }

  /// Forgets a file once its player is closed.
  public func stop(_ address: URL) {
    let key = address.pathComponents.dropFirst().first ?? ""
    let reader = files.readers.withLock { $0.removeValue(forKey: key) }
    Task { await reader?.stop() }
    if files.readers.withLock({ $0.isEmpty }) {
      listener?.cancel()
      listener = nil
      port = nil
    }
  }

  /// What went wrong while a file was being fetched, which players don't say.
  public func problem(at address: URL) async -> CloudError? {
    await files.reader(address.pathComponents.dropFirst().first ?? "")?.problem
  }

  private func start() async throws {
    guard listener == nil else { return }
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
    let listener = try NWListener(using: parameters), files = files
    listener.newConnectionHandler = { connection in
      Task.detached(priority: .userInitiated) { await PlaybackConnection(connection).serve { files.reader($0) } }
    }
    let ready = AsyncStream<UInt16?>.makeStream()
    listener.stateUpdateHandler = { [weak listener] state in
      switch state {
      case .ready: ready.continuation.yield(listener?.port?.rawValue)
      case .failed, .cancelled: ready.continuation.yield(nil)
      default: break
      }
    }
    listener.start(queue: DispatchQueue(label: "SwiftTorrent.cloud-playback"))
    self.listener = listener
    for await value in ready.stream {
      port = value
      break
    }
    guard port != nil else {
      self.listener = nil
      throw CloudError.busy
    }
  }
}

/// Reads one file in chunks, keeps the latest ones, and fetches the next ones early.
actor RangeReader {
  static let chunk: Int64 = 2 * 1_048_576
  private static let ahead = 4
  private static let kept = 16

  nonisolated let size: Int64
  nonisolated let name: String
  private let drive: any CloudDrive
  private let item: CloudItem
  private var chunks: [Int64: Task<Data, any Error>] = [:]
  /// The most recently used last.
  private var order: [Int64] = []
  private(set) var problem: CloudError?
  /// For an MP4 made while it was downloading. See `findIndex`.
  private(set) var playlist: Data?
  private var last: Int64 = -1

  init(_ drive: any CloudDrive, _ item: CloudItem, size: Int64) {
    self.drive = drive
    self.item = item
    self.size = size
    name = item.name
  }

  /// Bytes from `offset` to the end of its chunk, at most.
  func read(from offset: Int64, count: Int64) async throws -> Data {
    let index = offset / Self.chunk
    let data = try await chunk(index)
    // While it plays, the next ones are on their way by the time they're needed. Players also jump around
    // to look at a file, which shouldn't fetch what's never played.
    let isPlaying = index == last + 1 || index == last
    last = index
    if isPlaying { for next in 1...Self.ahead where (index + Int64(next)) * Self.chunk < size { _ = fetch(index + Int64(next)) } }
    let start = Int(offset - index * Self.chunk)
    guard data.count > start else { throw CloudError.busy }
    return data.dropFirst(start).prefix(Int(count))
  }

  private func chunk(_ index: Int64) async throws -> Data {
    for isRetry in [false, true] {
      do {
        let data = try await fetch(index).value
        problem = nil
        return data
      } catch {
        chunks[index] = nil
        if isRetry || error is CancellationError {
          problem = error as? CloudError ?? .busy
          throw error
        }
      }
    }
    throw CloudError.busy
  }

  private func fetch(_ index: Int64) -> Task<Data, any Error> {
    order.removeAll { $0 == index }
    order.append(index)
    if let known = chunks[index] { return known }
    let range = index * Self.chunk..<min((index + 1) * Self.chunk, size)
    let task = Task { [drive, item] in try await drive.read(item, range: range) }
    chunks[index] = task
    while order.count > Self.kept { chunks.removeValue(forKey: order.removeFirst())?.cancel() }
    return task
  }

  /// An MP4 that was made while it downloaded comes in fragments, with a list of them at its end. macOS's
  /// player ignores the list and reads the whole file to find them all. Given as a playlist, it only
  /// fetches what it plays.
  func findIndex() async {
    guard ["mp4", "m4v", "mov", "m4a"].contains((name as NSString).pathExtension.lowercased()), size > 32,
      let end = try? await drive.read(item, range: size - 16..<size), end.count == 16, MP4.type(end) == "mfro"
    else { return }
    let length = Int64(MP4.integer(end, 12))
    guard length > 16, length < min(size, 32 * 1_048_576), let index = try? await drive.read(item, range: size - length..<size),
      let start = try? await read(from: 0, count: min(size, Self.chunk))
    else { return }
    playlist = MP4.playlist(start: Data(start), index: Data(index), end: size - length)
  }

  func stop() {
    for task in chunks.values { task.cancel() }
    chunks = [:]
    order = []
  }
}

/// Answers one player's requests.
private struct PlaybackConnection {
  private let connection: NWConnection
  init(_ connection: NWConnection) { self.connection = connection }

  func serve(_ reader: (String) -> RangeReader?) async {
    connection.start(queue: DispatchQueue(label: "SwiftTorrent.cloud-playback.connection"))
    defer { connection.cancel() }
    var received = Data()
    while true {
      let end = Data("\r\n\r\n".utf8)
      while received.range(of: end) == nil {
        guard received.count < 16_384, let more = await receive() else { return }
        received += more
      }
      let head = received.range(of: end)!
      let lines = String(decoding: received[..<head.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
      received = Data(received[head.upperBound...])
      let request = lines[0].split(separator: " ")
      guard request.count >= 2, let reader = reader(request[1].split(separator: "/").first.map(String.init) ?? "") else {
        _ = await send(Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
        return
      }
      guard await answer(String(request[0]), lines, reader) else { return }
    }
  }

  private func answer(_ method: String, _ lines: [String], _ reader: RangeReader) async -> Bool {
    if lines[0].contains("/index.m3u8 "), let playlist = await reader.playlist {
      let head = "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Length: \(playlist.count)\r\n\r\n"
      return await send(Data(head.utf8) + playlist)
    }
    let size = reader.size
    var start: Int64 = 0, last = size - 1, isPart = false
    if let line = lines.first(where: { $0.lowercased().hasPrefix("range:") }), let match = line.firstMatch(of: /bytes=(\d*)-(\d*)/) {
      if let from = Int64(match.1) {
        start = from
        last = min(Int64(match.2) ?? last, last)
      } else if let suffix = Int64(match.2) { start = max(size - suffix, 0) }
      isPart = true
    }
    guard start <= last else {
      return await send(Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\n\r\n".utf8))
    }
    let type = UTType(filenameExtension: (reader.name as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    var head = "HTTP/1.1 \(isPart ? "206 Partial Content" : "200 OK")\r\nContent-Type: \(type)\r\nAccept-Ranges: bytes\r\n"
    head += "Content-Length: \(last - start + 1)\r\nCache-Control: no-store\r\n"
    if isPart { head += "Content-Range: bytes \(start)-\(last)/\(size)\r\n" }
    guard await send(Data((head + "\r\n").utf8)) else { return false }
    guard method != "HEAD" else { return true }
    var position = start
    while position <= last {
      // A player that skips elsewhere closes the connection, which ends this.
      guard let data = try? await reader.read(from: position, count: last - position + 1), await send(data) else { return false }
      position += Int64(data.count)
    }
    return true
  }

  private func receive() async -> Data? {
    await withCheckedContinuation { continuation in
      connection.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { data, _, _, _ in
        continuation.resume(returning: data?.isEmpty == false ? data : nil)
      }
    }
  }

  private func send(_ data: Data) async -> Bool {
    await withCheckedContinuation { continuation in
      connection.send(content: data, completion: .contentProcessed { continuation.resume(returning: $0 == nil) })
    }
  }
}

/// Reads just enough of an MP4 to list its fragments.
enum MP4 {
  static func integer(_ data: Data, _ offset: Int, bytes: Int = 4) -> Int {
    guard offset >= 0, offset + bytes <= data.count else { return 0 }
    return data[data.startIndex + offset..<data.startIndex + offset + bytes].reduce(0) { $0 << 8 | Int($1) }
  }
  static func type(_ data: Data, _ offset: Int = 0) -> String {
    String(decoding: data.dropFirst(offset + 4).prefix(4), as: UTF8.self)
  }

  /// The boxes inside another, by where they start and end.
  static func boxes(_ data: Data, _ range: Range<Int>) -> [(type: String, body: Range<Int>, end: Int)] {
    var result: [(String, Range<Int>, Int)] = []
    var position = range.lowerBound
    while position + 8 <= range.upperBound {
      var size = integer(data, position), header = 8
      if size == 1 { (size, header) = (integer(data, position + 8, bytes: 8), 16) }
      guard size >= header else { break }
      result.append((type(data, position), position + header..<min(position + size, range.upperBound), position + size))
      position += size
    }
    return result
  }

  static func playlist(start: Data, index: Data, end: Int64) -> Data? {
    guard let movie = boxes(start, 0..<start.count).first(where: { $0.type == "moov" }), movie.end <= start.count else { return nil }
    // Times are counted in each track's own unit.
    var scales: [Int: Int] = [:]
    var pictures = Set<Int>()
    for track in boxes(start, movie.body) where track.type == "trak" {
      let inside = boxes(start, track.body)
      guard let header = inside.first(where: { $0.type == "tkhd" }), let media = inside.first(where: { $0.type == "mdia" }) else { continue }
      let id = integer(start, header.body.lowerBound + (integer(start, header.body.lowerBound, bytes: 1) == 1 ? 20 : 12))
      for box in boxes(start, media.body) {
        if box.type == "mdhd" {
          scales[id] = integer(start, box.body.lowerBound + (integer(start, box.body.lowerBound, bytes: 1) == 1 ? 20 : 12))
        } else if box.type == "hdlr", type(start, box.body.lowerBound + 4) == "vide" { pictures.insert(id) }
      }
    }
    var fragments: [(time: Double, offset: Int64)] = []
    guard let list = boxes(index, 0..<index.count).first(where: { $0.type == "mfra" }) else { return nil }
    for table in boxes(index, list.body) where table.type == "tfra" {
      let body = table.body.lowerBound, id = integer(index, body + 4)
      guard pictures.isEmpty || pictures.contains(id), let scale = scales[id], scale > 0, fragments.isEmpty else { continue }
      let isLong = integer(index, body, bytes: 1) == 1, sizes = integer(index, body + 8)
      let entry = (isLong ? 16 : 8) + (sizes >> 4 & 3) + (sizes >> 2 & 3) + (sizes & 3) + 3
      let count = integer(index, body + 12)
      guard count > 1, body + 16 + count * entry <= index.count else { continue }
      for number in 0..<count {
        let position = body + 16 + number * entry, bytes = isLong ? 8 : 4
        fragments.append((Double(integer(index, position, bytes: bytes)) / Double(scale), Int64(integer(index, position + bytes, bytes: bytes))))
      }
    }
    guard fragments.count > 1, zip(fragments, fragments.dropFirst()).allSatisfy({ $0.offset < $1.offset && $0.time <= $1.time }),
      fragments.last!.offset < end
    else { return nil }

    // A few seconds each, so a long film doesn't need thousands of requests.
    var parts: [(length: Double, offset: Int64, end: Int64)] = []
    var first = 0
    for next in 1..<fragments.count where fragments[next].time - fragments[first].time >= 4 {
      parts.append((fragments[next].time - fragments[first].time, fragments[first].offset, fragments[next].offset))
      first = next
    }
    // How long the last one is isn't listed. Like the others is close enough.
    let usual = (fragments.last!.time - fragments[0].time) / Double(fragments.count - 1)
    parts.append((fragments.last!.time - fragments[first].time + usual, fragments[first].offset, end))
    var text = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-INDEPENDENT-SEGMENTS\n"
    text += "#EXT-X-TARGETDURATION:\(Int((parts.map(\.length).max() ?? 4).rounded(.up)))\n#EXT-X-MAP:URI=\"file.mp4\",BYTERANGE=\"\(movie.end)@0\"\n"
    for part in parts {
      text += String(format: "#EXTINF:%.5f,\n", part.length) + "#EXT-X-BYTERANGE:\(part.end - part.offset)@\(part.offset)\nfile.mp4\n"
    }
    return Data((text + "#EXT-X-ENDLIST\n").utf8)
  }
}
