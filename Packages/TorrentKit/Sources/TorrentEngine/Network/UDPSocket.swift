import Darwin
import Foundation
import Synchronization

/// A non-blocking IPv4 UDP socket driven by a dispatch read source.
///
/// The DHT and Local Peer Discovery exchange datagrams with many endpoints from one bound
/// port, which maps directly onto a BSD datagram socket. Reads are event-driven, so an idle
/// socket costs no CPU.
final class UDPSocket: @unchecked Sendable {
  private let fd: Int32
  private let source: DispatchSourceRead
  private let closed = Mutex(false)
  let localPort: UInt16

  enum SocketError: Error, CustomStringConvertible {
    case system(String, Int32)
    var description: String {
      switch self {
      case .system(let call, let code): "\(call) failed: \(String(cString: strerror(code)))"
      }
    }
  }

  /// - Parameters:
  ///   - port: Port to bind, or 0 for an ephemeral port.
  ///   - reuse: Allow other sockets to bind the same port (required for multicast listeners).
  init(
    port: UInt16, reuse: Bool = false, queue: DispatchQueue,
    handler: @escaping @Sendable (Data, PeerAddress) -> Void
  ) throws {
    let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard fd >= 0 else { throw SocketError.system("socket", errno) }
    var yes: Int32 = 1
    if reuse {
      setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
      setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
    }
    var bufferSize: Int32 = 1 << 20
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size))
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard bound == 0 else {
      let code = errno
      Darwin.close(fd)
      throw SocketError.system("bind", code)
    }
    var actual = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &actual) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    localPort = UInt16(bigEndian: actual.sin_port)
    self.fd = fd

    source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setEventHandler {
      var buffer = [UInt8](repeating: 0, count: 65_536)
      while true {
        var from = sockaddr_in()
        var fromLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = withUnsafeMutablePointer(to: &from) { pointer in
          pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            recvfrom(fd, &buffer, buffer.count, 0, $0, &fromLength)
          }
        }
        guard count > 0 else { break }
        let ip = UInt32(bigEndian: from.sin_addr.s_addr)
        let host = "\(ip >> 24).\(ip >> 16 & 0xFF).\(ip >> 8 & 0xFF).\(ip & 0xFF)"
        handler(Data(buffer[0..<count]), PeerAddress(host: host, port: UInt16(bigEndian: from.sin_port)))
      }
    }
    source.setCancelHandler { Darwin.close(fd) }
    source.resume()
  }

  func send(_ data: Data, to destination: PeerAddress) {
    guard !closed.withLock({ $0 }), let bytes = IPv4Bytes(destination.host) else { return }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = destination.port.bigEndian
    address.sin_addr = in_addr(
      s_addr: (UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])).bigEndian)
    data.withUnsafeBytes { raw in
      withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          _ = sendto(fd, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
    }
  }

  func joinMulticastGroup(_ group: String) throws {
    guard let bytes = IPv4Bytes(group) else { return }
    var request = ip_mreq()
    request.imr_multiaddr = in_addr(
      s_addr: (UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])).bigEndian)
    request.imr_interface = in_addr(s_addr: INADDR_ANY.bigEndian)
    guard setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &request, socklen_t(MemoryLayout<ip_mreq>.size)) == 0 else {
      throw SocketError.system("IP_ADD_MEMBERSHIP", errno)
    }
    var loop: UInt8 = 0
    setsockopt(fd, IPPROTO_IP, IP_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<UInt8>.size))
    var ttl: UInt8 = 1
    setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
  }

  func close() {
    let already = closed.withLock { value -> Bool in
      defer { value = true }
      return value
    }
    if !already { source.cancel() }
  }

  deinit { close() }
}
