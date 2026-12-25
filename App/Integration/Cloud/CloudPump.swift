import CloudStorage
import Foundation

/// Moves bytes from a program's output to the cloud, no faster than the cloud takes them.
enum CloudPump {
  /// Returns how many there were.
  static func send(_ file: FileHandle, to writer: any CloudWriter) async throws -> Int64 {
    let descriptor = file.fileDescriptor
    var total: Int64 = 0
    while true {
      try Task.checkCancellation()
      let data = try await read(descriptor)
      if data.isEmpty { return total }
      try await writer.write(data)
      total += Int64(data.count)
    }
  }

  /// Waiting for a program holds up a thread, so it isn't one of the few that Swift's tasks share.
  private static let queue = DispatchQueue(label: "SwiftTorrent.cloud-pump", qos: .utility, attributes: .concurrent)

  private static func read(_ descriptor: Int32) async throws -> Data {
    try await withCheckedThrowingContinuation { continuation in
      queue.async {
        var data = Data(count: 262_144)
        let count = data.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
        if count < 0 {
          continuation.resume(throwing: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
        } else {
          continuation.resume(returning: data.prefix(count))
        }
      }
    }
  }
}
