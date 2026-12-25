import Foundation
import Network
import OSLog
import UniformTypeIdentifiers

/// Serves torrent files over HTTP on the loopback interface so media players can start
/// playback before the download finishes.
///
/// Each read moves the torrent's deadline window to the requested position, so the pieces a
/// player needs next are fetched first. Seeking works naturally: the player issues a new
/// range request, and the window jumps with it. The rest of the torrent keeps downloading
/// in the background.
actor StreamServer {
  private var listener: NWListener?
  private(set) var port: UInt16?
  private let resolve: @Sendable (TorrentID) async -> TorrentController?
  private let logger = Logger(subsystem: "SwiftTorrent", category: "Streaming")

  init(resolve: @escaping @Sendable (TorrentID) async -> TorrentController?) {
    self.resolve = resolve
  }

  func start() async {
    guard listener == nil else { return }
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
    guard let listener = try? NWListener(using: parameters) else { return }
    let resolve = self.resolve
    listener.newConnectionHandler = { connection in
      Task.detached(priority: .userInitiated) {
        await StreamServer.serve(connection, resolve: resolve)
      }
    }
    let ready = AsyncStream<UInt16?>.makeStream()
    listener.stateUpdateHandler = { state in
      switch state {
      case .ready: ready.continuation.yield(listener.port?.rawValue)
      case .failed, .cancelled: ready.continuation.yield(nil)
      default: break
      }
    }
    listener.start(queue: DispatchQueue(label: "SwiftTorrent.stream"))
    self.listener = listener
    for await value in ready.stream {
      port = value
      break
    }
    logger.info("Streaming server on port \(self.port ?? 0)")
  }

  func stop() {
    listener?.cancel()
    listener = nil
    port = nil
  }

  private static func serve(
    _ connection: NWConnection, resolve: @Sendable (TorrentID) async -> TorrentController?
  ) async {
    let channel = TCPChannel(accepted: connection)
    defer { channel.close() }
    do {
      try await channel.open(timeout: .seconds(5))
      var header = Data()
      while header.range(of: Data("\r\n\r\n".utf8)) == nil {
        guard header.count < 16 * 1024 else { return }
        header.append(try await channel.receive(upTo: 4096))
      }
      guard let text = String(data: header, encoding: .utf8) else { return }
      let lines = text.components(separatedBy: "\r\n")
      let requestLine = lines.first?.split(separator: " ") ?? []
      guard requestLine.count >= 2 else { return }
      let method = String(requestLine[0])
      let parts = requestLine[1].split(separator: "/").map(String.init)
      guard parts.count >= 2, let index = Int(parts[1]), let controller = await resolve(TorrentID(rawValue: parts[0])),
        let file = await controller.fileInfo(index)
      else {
        try await channel.send(Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
        return
      }
      var start: Int64 = 0
      var end = file.length - 1
      var isRange = false
      for line in lines.dropFirst() where line.lowercased().hasPrefix("range:") {
        let spec = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
        guard spec.hasPrefix("bytes=") else { continue }
        let bounds = spec.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        if bounds.count == 2 {
          if bounds[0].isEmpty, let suffix = Int64(bounds[1]) {
            start = max(file.length - suffix, 0)
          } else {
            start = Int64(bounds[0]) ?? 0
            if let upper = Int64(bounds[1]) { end = min(upper, file.length - 1) }
          }
          isRange = true
        }
      }
      guard file.length > 0, start <= end, start < file.length else {
        try await channel.send(
          Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(file.length)\r\nConnection: close\r\n\r\n".utf8))
        return
      }
      let length = end - start + 1
      let mime = UTType(filenameExtension: (file.name as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
      var response = isRange ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
      response += "Content-Type: \(mime)\r\nAccept-Ranges: bytes\r\nContent-Length: \(length)\r\nConnection: close\r\n"
      if isRange { response += "Content-Range: bytes \(start)-\(end)/\(file.length)\r\n" }
      response += "Cache-Control: no-store\r\n\r\n"
      try await channel.send(Data(response.utf8))
      guard method != "HEAD" else { return }

      var position = start
      while position <= end {
        let chunk = Int(min(end - position + 1, 256 * 1024))
        await controller.focusStreaming(file: index, offset: position)
        // Wait for the pieces under the read head, up to two minutes.
        var waited = 0
        while await !controller.isAvailable(file: index, offset: position, length: Int64(chunk)) {
          if Task.isCancelled || waited > 600 { return }
          try await Task.sleep(for: .milliseconds(200))
          waited += 1
        }
        var sent = 0
        while sent < chunk {
          guard let data = await controller.readFileBytes(file: index, offset: position + Int64(sent), length: chunk - sent),
            !data.isEmpty
          else { return }
          try await channel.send(data)
          sent += data.count
        }
        position += Int64(chunk)
      }
    } catch {
      return
    }
  }
}
