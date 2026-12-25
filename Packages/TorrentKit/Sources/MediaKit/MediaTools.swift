import CryptoKit
import Foundation

/// The tools that media downloads use: yt-dlp, FFmpeg and QuickJS, which are part of the app.
/// Scripts/fetch-media-tools.sh puts them there.
///
/// Sites change often, and yt-dlp follows with new releases. When a download fails in a way a newer
/// yt-dlp might fix, that one is fetched and used from then on, so nobody has to wait for an app
/// update. It must match the checksum published with the release.
public actor MediaTools {
  private struct Update: Codable {
    var version: String?
    var lastCheck: Date?
  }

  private static let releases = URL(string: "https://github.com/yt-dlp/yt-dlp/releases/")!
  private static let checkInterval: TimeInterval = 12 * 60 * 60

  /// Holds ffmpeg, js/qjs and yt-dlp.
  nonisolated let bundled: URL
  private let updates: URL
  private var update: Update
  private var repair: Task<Bool, Never>?

  /// - Parameters:
  ///   - bundled: The tools inside the app.
  ///   - updates: Where a newer yt-dlp is kept.
  init(bundled: URL, updates: URL) {
    self.bundled = bundled
    self.updates = updates
    update =
      (try? Data(contentsOf: updates.appending(path: "update.json"))).flatMap { try? JSONDecoder().decode(Update.self, from: $0) } ?? Update()
  }

  private var bundledVersion: String {
    let text = (try? String(contentsOf: bundled.appending(path: "yt-dlp/version"), encoding: .utf8)) ?? ""
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// The newest yt-dlp there is on this Mac.
  func ytdlp() throws -> URL {
    if let version = update.version, Self.isNewer(version, than: bundledVersion) {
      let tool = executable(ofVersion: version)
      if FileManager.default.isExecutableFile(atPath: tool.path) { return tool }
    }
    let tool = bundled.appending(path: "yt-dlp/yt-dlp_macos")
    guard FileManager.default.isExecutableFile(atPath: tool.path) else { throw MediaError.toolsMissing }
    return tool
  }

  private func executable(ofVersion version: String) -> URL { updates.appending(path: "yt-dlp-\(version)/yt-dlp_macos") }

  /// Versions are dates, such as 2026.12.12.
  static func isNewer(_ version: String, than other: String) -> Bool { version.compare(other, options: .numeric) == .orderedDescending }

  /// Fetches a newer yt-dlp if there is one. Returns whether it's worth trying again.
  func updateAfterFailure() async -> Bool {
    if let repair { return await repair.value }
    guard Date.now.timeIntervalSince(update.lastCheck ?? .distantPast) > Self.checkInterval else { return false }
    let task = Task { await fetchNewer() }
    repair = task
    defer { repair = nil }
    return await task.value
  }

  private func fetchNewer() async -> Bool {
    do {
      let latest = try await latestVersion()
      update.lastCheck = .now
      defer { save() }
      let current = update.version.map { Self.isNewer($0, than: bundledVersion) ? $0 : bundledVersion } ?? bundledVersion
      guard Self.isNewer(latest, than: current) else { return false }
      try await install(latest)
      update.version = latest
      return true
    } catch {
      return false
    }
  }

  /// Removes copies that are no longer the newest. Called when nothing is running yet.
  func removeOldVersions() {
    let keep = update.version.flatMap { Self.isNewer($0, than: bundledVersion) ? "yt-dlp-\($0)" : nil }
    for item in (try? FileManager.default.contentsOfDirectory(at: updates, includingPropertiesForKeys: nil)) ?? []
    where item.lastPathComponent != "update.json" && item.lastPathComponent != keep { try? FileManager.default.removeItem(at: item) }
  }

  private func save() {
    try? FileManager.default.createDirectory(at: updates, withIntermediateDirectories: true)
    try? JSONEncoder().encode(update).write(to: updates.appending(path: "update.json"), options: .atomic)
  }

  // MARK: Fetching

  private func latestVersion() async throws -> String {
    // The "latest" page redirects to the newest release's tag.
    let (_, response) = try await URLSession.shared.data(from: Self.releases.appending(path: "latest"), delegate: NoRedirects())
    guard let location = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"), let url = URL(string: location),
      url.path.contains("/tag/"), url.lastPathComponent.allSatisfy({ $0.isNumber || $0 == "." })
    else { throw URLError(.badServerResponse) }
    return url.lastPathComponent
  }

  private func install(_ version: String) async throws {
    let release = Self.releases.appending(path: "download/\(version)/")
    let name = "yt-dlp_macos.zip"
    let (sums, sumsResponse) = try await URLSession.shared.data(from: release.appending(path: "SHA2-256SUMS"))
    let line = String(decoding: sums, as: UTF8.self).split(whereSeparator: \.isNewline).first { $0.hasSuffix(" " + name) }
    guard (sumsResponse as? HTTPURLResponse)?.statusCode == 200, let checksum = line?.split(separator: " ").first else {
      throw URLError(.badServerResponse)
    }
    let work = updates.appending(path: "install-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }
    let (file, response) = try await URLSession.shared.download(from: release.appending(path: name))
    let archive = work.appending(path: name)
    try FileManager.default.moveItem(at: file, to: archive)
    guard (response as? HTTPURLResponse)?.statusCode == 200, try Self.sha256(of: archive) == checksum.lowercased() else {
      throw URLError(.cannotDecodeContentData)
    }
    // Unpacked, then copied without the Intel code, which halves its size.
    try await Command.run("/usr/bin/ditto", ["-xk", archive.path, work.appending(path: "all").path])
    try await Command.run("/usr/bin/ditto", ["--arch", "arm64", work.appending(path: "all").path, work.appending(path: "arm").path])
    let destination = updates.appending(path: "yt-dlp-\(version)")
    try? FileManager.default.removeItem(at: destination)
    try FileManager.default.moveItem(at: work.appending(path: "arm"), to: destination)
  }

  static func sha256(of file: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hash = SHA256()
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
  }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
  ) async -> URLRequest? { nil }
}
