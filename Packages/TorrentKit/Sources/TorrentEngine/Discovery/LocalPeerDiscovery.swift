import Foundation
import OSLog

/// Local Peer Discovery (BEP 14): finds peers for the same torrents on the local network
/// via multicast, so LAN transfers run at local speed.
final class LocalPeerDiscovery: Sendable {
  static let group = "239.192.152.143"
  static let port: UInt16 = 6771

  private let socket: UDPSocket
  private let cookie: String
  private let logger = Logger(subsystem: "SwiftTorrent", category: "LPD")

  /// - Parameter onPeer: Called with an info hash (20 bytes) and the announcing peer.
  init(onPeer: @escaping @Sendable (Data, PeerAddress) -> Void) throws {
    let cookie = Data.random(count: 6).hexString
    self.cookie = cookie
    socket = try UDPSocket(port: Self.port, reuse: true, queue: DispatchQueue(label: "SwiftTorrent.lpd")) { data, from in
      guard data.count < 2048, let text = String(data: data, encoding: .utf8), text.hasPrefix("BT-SEARCH") else { return }
      var port: UInt16?
      var hashes: [Data] = []
      var theirCookie: String?
      for line in text.components(separatedBy: "\r\n") {
        let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { continue }
        switch parts[0].lowercased() {
        case "port": port = UInt16(parts[1])
        case "infohash": if let hash = Data(hexString: parts[1]), hash.count == 20 { hashes.append(hash) }
        case "cookie": theirCookie = parts[1]
        default: break
        }
      }
      guard theirCookie != cookie, let port, port > 0 else { return }
      let peer = PeerAddress(host: from.host, port: port)
      for hash in hashes { onPeer(hash, peer) }
    }
    try socket.joinMulticastGroup(Self.group)
  }

  /// Announces info hashes (public torrents only) to the local network.
  func announce(infoHashes: [Data], listenPort: UInt16) {
    for chunk in stride(from: 0, to: infoHashes.count, by: 8).map({ Array(infoHashes[$0..<min($0 + 8, infoHashes.count)]) }) {
      var message = "BT-SEARCH * HTTP/1.1\r\nHost: \(Self.group):\(Self.port)\r\nPort: \(listenPort)\r\n"
      for hash in chunk { message += "Infohash: \(hash.hexString)\r\n" }
      message += "cookie: \(cookie)\r\n\r\n\r\n"
      socket.send(Data(message.utf8), to: PeerAddress(host: Self.group, port: Self.port))
    }
  }

  func close() { socket.close() }
}
