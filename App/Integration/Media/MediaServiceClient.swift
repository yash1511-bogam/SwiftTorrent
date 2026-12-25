import Foundation
import MediaKit

/// The app's side of the connection to the media service, a helper that runs yt-dlp and FFmpeg. macOS starts it with the first request, and it quits when the connection closes, so it
/// uses no memory unless something is being looked up or downloaded.
@MainActor
final class MediaServiceClient {
  var onEvent: ((MediaEvent) -> Void)?
  private var connection: NSXPCConnection?

  private func service(onFailure: @escaping @Sendable (any Error) -> Void) -> (any MediaServiceProtocol)? {
    let connection = self.connection ?? connect()
    return connection.remoteObjectProxyWithErrorHandler(onFailure) as? any MediaServiceProtocol
  }

  private func connect() -> NSXPCConnection {
    let name = (Bundle.main.bundleIdentifier ?? "") + ".media-service"
    let connection = NSXPCConnection(serviceName: name)
    connection.remoteObjectInterface = NSXPCInterface(with: (any MediaServiceProtocol).self)
    connection.exportedInterface = NSXPCInterface(with: (any MediaKit.MediaServiceClient).self)
    connection.exportedObject = EventReceiver { [weak self] event in
      Task { @MainActor in self?.onEvent?(event) }
    }
    connection.resume()
    self.connection = connection
    return connection
  }

  /// Ends the service. It stops anything it's still doing.
  func disconnect() {
    connection?.invalidate()
    connection = nil
  }

  func info(for link: String) async throws -> MediaInfo {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MediaInfo, any Error>) in
      guard let service = service(onFailure: { continuation.resume(throwing: Self.stopped($0)) }) else {
        return continuation.resume(throwing: Self.stopped(nil))
      }
      service.info(for: link) { info, error in
        if let info, let decoded = try? JSONDecoder().decode(MediaInfo.self, from: info) {
          continuation.resume(returning: decoded)
        } else {
          continuation.resume(throwing: Self.decode(error))
        }
      }
    }
  }

  /// Downloads and returns the finished file, open for reading.
  func download(_ job: MediaJob) async throws -> (file: FileHandle, name: String) {
    let data = try JSONEncoder().encode(job)
    return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(file: FileHandle, name: String), any Error>) in
      guard let service = service(onFailure: { continuation.resume(throwing: Self.stopped($0)) }) else {
        return continuation.resume(throwing: Self.stopped(nil))
      }
      service.download(data) { file, name, error in
        if let file, let name {
          continuation.resume(returning: (file, name))
        } else {
          continuation.resume(throwing: Self.decode(error))
        }
      }
    }
  }

  /// Starts a download that's read while it's made and never saved on this Mac.
  func stream(_ job: MediaJob) async throws -> (file: FileHandle, name: String, size: Int64?) {
    let data = try JSONEncoder().encode(job)
    return try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<(file: FileHandle, name: String, size: Int64?), any Error>) in
      guard let service = service(onFailure: { continuation.resume(throwing: Self.stopped($0)) }) else {
        return continuation.resume(throwing: Self.stopped(nil))
      }
      service.stream(data) { file, name, size, error in
        if let file, let name {
          continuation.resume(returning: (file, name, size >= 0 ? size : nil))
        } else {
          continuation.resume(throwing: Self.decode(error))
        }
      }
    }
  }

  /// Throws if a stream ended before the file was complete.
  func finishStream(_ id: String) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
      guard let service = service(onFailure: { continuation.resume(throwing: Self.stopped($0)) }) else {
        return continuation.resume(throwing: Self.stopped(nil))
      }
      service.finishStream(id) { error in
        if let error { continuation.resume(throwing: Self.decode(error)) } else { continuation.resume() }
      }
    }
  }

  func cancelLookups() { if connection != nil { service { _ in }?.cancelLookups() } }
  func cancel(_ id: String) { if connection != nil { service { _ in }?.cancel(id) } }
  func discard(_ id: String) { service { _ in }?.discard(id) }

  nonisolated private static func decode(_ error: Data?) -> MediaError {
    error.flatMap { try? JSONDecoder().decode(MediaError.self, from: $0) } ?? stopped(nil)
  }

  nonisolated private static func stopped(_ error: (any Error)?) -> MediaError {
    .other(error?.localizedDescription ?? String(localized: "The download helper stopped unexpectedly."))
  }
}

private final class EventReceiver: NSObject, MediaKit.MediaServiceClient {
  private let receive: @Sendable (MediaEvent) -> Void
  init(_ receive: @escaping @Sendable (MediaEvent) -> Void) { self.receive = receive }

  func mediaEvent(_ event: Data) {
    if let decoded = try? JSONDecoder().decode(MediaEvent.self, from: event) { receive(decoded) }
  }
}
