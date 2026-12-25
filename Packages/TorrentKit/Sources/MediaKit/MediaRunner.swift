import Foundation

/// Runs a command-line tool to completion.
enum Command {
  struct Failure: Error { var status: Int32; var output: String }

  static func run(_ path: String, _ arguments: [String]) async throws {
    let result = try await start(URL(filePath: path), arguments, environment: nil, folder: nil, handle: nil) { _ in }
    guard result.status == 0 else { throw MediaError.other("\((path as NSString).lastPathComponent) failed.") }
  }

  struct Result: Sendable {
    var status: Int32
    var output: Data
    var errors: String
  }

  /// - Parameters:
  ///   - handle: Receives the process once it's running, so that it can be stopped.
  ///   - line: Called with each line of standard output. When it's nil the output is collected instead.
  static func start(
    _ tool: URL, _ arguments: [String], environment: [String: String]?, folder: URL?, handle: ProcessHandle?,
    line: (@Sendable (String) -> Void)?
  ) async throws -> Result {
    let process = Process()
    process.executableURL = tool
    process.arguments = arguments
    if let environment { process.environment = environment }
    if let folder { process.currentDirectoryURL = folder }
    let output = Pipe()
    let errors = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = errors

    let exit = AsyncStream<Int32>.makeStream()
    process.terminationHandler = {
      exit.continuation.yield($0.terminationReason == .exit ? $0.terminationStatus : -1)
      exit.continuation.finish()
    }
    try process.run()
    handle?.attach(process)

    async let errorText = onThread {
      // Only the end matters, and a chatty tool shouldn't use much memory.
      var tail = Data()
      while true {
        let chunk = errors.fileHandleForReading.availableData
        if chunk.isEmpty { break }
        tail.append(chunk)
        if tail.count > 65_536 { tail = tail.suffix(32_768) }
      }
      return String(decoding: tail, as: UTF8.self)
    }
    async let collected = onThread { () -> Data in
      guard let line else { return output.fileHandleForReading.readDataToEndOfFile() }
      var pending = Data()
      while true {
        let chunk = output.fileHandleForReading.availableData
        if chunk.isEmpty { break }
        pending.append(chunk)
        while let end = pending.firstIndex(of: 10) {
          line(String(decoding: pending[pending.startIndex..<end], as: UTF8.self))
          pending = Data(pending[pending.index(after: end)...])
        }
      }
      return Data()
    }
    var status: Int32 = -1
    for await value in exit.stream { status = value }
    return await Result(status: status, output: collected, errors: errorText)
  }

  /// Reading a pipe waits for the tool, so it gets a thread of its own instead of holding up one of
  /// the few that Swift's tasks share.
  private static func onThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
      Thread { continuation.resume(returning: work()) }.start()
    }
  }
}

/// Stops a running tool, even when it's asked to before the tool has started.
final class ProcessHandle: @unchecked Sendable {
  private let lock = NSLock()
  private var process: Process?
  private var isCancelled = false

  var wasCancelled: Bool { lock.withLock { isCancelled } }

  func attach(_ process: Process) {
    let cancelled = lock.withLock {
      self.process = process
      return isCancelled
    }
    if cancelled { stop(process) }
  }

  func cancel() {
    let process = lock.withLock {
      isCancelled = true
      return self.process
    }
    if let process { stop(process) }
  }

  private func stop(_ process: Process) {
    guard process.isRunning else { return }
    // An interrupt lets yt-dlp stop FFmpeg and keep what it has, so the download can continue later.
    process.interrupt()
    DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if process.isRunning { process.terminate() } }
  }
}

/// Looks up links and downloads them with yt-dlp and FFmpeg.
public actor MediaRunner {
  public let tools: MediaTools
  private let downloads: URL
  private let cache: URL
  private let lookups: URL
  private var running: [String: ProcessHandle] = [:]
  private var chains: [String: ProcessChain] = [:]

  /// - Parameters:
  ///   - folder: Holds unfinished downloads and other working files.
  ///   - tools: The tools inside the app.
  public init(folder: URL, tools: URL) {
    self.tools = MediaTools(bundled: tools, updates: folder.appending(path: "Updates"))
    downloads = folder.appending(path: "Unfinished")
    cache = folder.appending(path: "Cache")
    lookups = folder.appending(path: "Lookups")
  }

  public var isBusy: Bool { !running.isEmpty || !chains.isEmpty }

  private static let environment = [
    "PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8", "PYTHONUTF8": "1",
  ]

  /// Runs yt-dlp. If it fails in a way that a newer version might fix, and there is one, tries again.
  private func ytdlp(
    _ arguments: [String], folder: URL?, handle: ProcessHandle, line: (@Sendable (String) -> Void)?
  ) async throws -> Command.Result {
    let all = YTDLP.common(tools: tools.bundled, cache: cache) + arguments
    var result = try await Command.start(try await tools.ytdlp(), all, environment: Self.environment, folder: folder, handle: handle, line: line)
    if result.status != 0, !handle.wasCancelled, case .other = YTDLP.error(from: result.errors), await tools.updateAfterFailure() {
      result = try await Command.start(try await tools.ytdlp(), all, environment: Self.environment, folder: folder, handle: handle, line: line)
    }
    if handle.wasCancelled { throw MediaError.cancelled }
    return result
  }

  public func info(for link: String) async throws -> MediaInfo {
    guard let url = YTDLP.webURL(link) else { throw MediaError.invalidURL }
    let id = "info-" + UUID().uuidString
    let handle = begin(id)
    defer { running[id] = nil }
    let result = try await ytdlp(YTDLP.infoArguments(url), folder: nil, handle: handle, line: nil)
    guard result.status == 0 else { throw YTDLP.error(from: result.errors) }
    var info = try YTDLP.info(from: result.output)
    if info.entries.isEmpty, !info.isLive {
      let lookup = UUID().uuidString
      try? FileManager.default.createDirectory(at: lookups, withIntermediateDirectories: true)
      if (try? result.output.write(to: lookups.appending(path: lookup))) != nil { info.lookup = lookup }
    }
    return info
  }

  /// A saved lookup, unless it's old enough that the site's download links may have expired.
  private func details(_ lookup: String?) -> URL? {
    guard let lookup, let name = UUID(uuidString: lookup)?.uuidString else { return nil }
    let file = lookups.appending(path: name)
    guard let saved = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
      Date.now.timeIntervalSince(saved) < 60 * 60
    else { return nil }
    return file
  }

  /// Lookups are only useful for a while. Called when the service starts.
  func removeOldLookups() {
    for file in (try? FileManager.default.contentsOfDirectory(at: lookups, includingPropertiesForKeys: nil)) ?? []
    where details(file.lastPathComponent) == nil { try? FileManager.default.removeItem(at: file) }
  }

  /// Downloads into a folder of its own and returns the finished file. Starting the same job again
  /// continues where it stopped.
  public func download(_ job: MediaJob, events: @escaping @Sendable (MediaEvent) -> Void) async throws -> URL {
    guard let url = YTDLP.webURL(job.url) else { throw MediaError.invalidURL }
    let id = job.id
    let folder = try self.folder(for: id)
    let handle = begin(id)
    defer { if running[id] === handle { running[id] = nil } }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

    let output = OutputReader { update in
      switch update {
      case .progress(let progress): events(.downloading(id: id, progress))
      case .processing: events(.converting(id: id))
      }
    }
    func run(details: URL?) async throws -> Command.Result {
      try await ytdlp(
        YTDLP.downloadArguments(job, url: url, folder: folder, details: details), folder: folder, handle: handle, line: { output.read($0) })
    }
    let saved = details(job.lookup)
    var result = try await run(details: saved)
    // A site may refuse links from an earlier lookup, so look the video up afresh before giving up.
    if saved != nil, result.status != 0 { result = try await run(details: nil) }
    guard result.status == 0 else { throw YTDLP.error(from: result.errors) }
    guard let file = Self.finishedFile(in: folder) else { throw MediaError.other("The download finished without a file.") }
    return file
  }

  // MARK: Without saving

  /// Starts a download whose file is read from the returned handle while it's made, and never saved here.
  /// When the handle ends, `finishStream` tells whether that was the whole file.
  public func stream(_ job: MediaJob, events: @escaping @Sendable (MediaEvent) -> Void) async throws -> (file: FileHandle, name: String, size: Int64?) {
    guard let url = YTDLP.webURL(job.url) else { throw MediaError.invalidURL }
    guard UUID(uuidString: job.id) != nil else { throw MediaError.other("Invalid download.") }
    let id = job.id
    let handle = begin(id)
    defer { if running[id] === handle { running[id] = nil } }

    // yt-dlp picks the formats first. What it says about them is all that's written down, for a moment.
    let choose = MediaPipeline.selection(job) + ["--no-playlist", "--playlist-items", "1", "--dump-single-json"]
    let saved = details(job.lookup)
    var chosen = try await ytdlp(
      choose + (saved.map { ["--load-info-json", $0.path] } ?? ["--", url.absoluteString]), folder: nil, handle: handle, line: nil)
    if saved != nil, chosen.status != 0 { chosen = try await ytdlp(choose + ["--", url.absoluteString], folder: nil, handle: handle, line: nil) }
    guard chosen.status == 0 else { throw YTDLP.error(from: chosen.errors) }
    guard let selection = try? JSONDecoder().decode(MediaPipeline.Selection.self, from: chosen.output) else {
      throw MediaError.other("yt-dlp returned something unexpected.")
    }
    let pipeline = MediaPipeline(job, selection)
    try FileManager.default.createDirectory(at: lookups, withIntermediateDirectories: true)
    let details = lookups.appending(path: id)
    try chosen.output.write(to: details)

    let output = OutputReader { update in
      if case .progress(let progress) = update { events(.downloading(id: id, progress)) }
    }
    let total = selection.parts.compactMap(\.filesize).reduce(0, +)
    if total > 0 { output.read(OutputParser.total + "\(total)") }
    let common = YTDLP.common(tools: tools.bundled, cache: cache) + YTDLP.progressArguments(job)
    let tool = try await tools.ytdlp()
    let sources = pipeline.formats.map { format in
      // FFmpeg fetches videos that come in many small parts: yt-dlp would save each one for a moment.
      ProcessChain.Step(
        tool: tool,
        arguments: common + ["--downloader", "m3u8:ffmpeg", "--downloader", "dash:ffmpeg", "--format", format, "--output", "-", "--load-info-json", details.path])
    }
    let join = pipeline.conversion.map { conversion in
      ProcessChain.Step(
        tool: tools.bundled.appending(path: "ffmpeg"),
        arguments: ["-hide_banner", "-loglevel", "error", "-nostdin", "-y"] + pipeline.formats.indices.flatMap { ["-i", "pipe:\(3 + $0)"] }
          + conversion + ["pipe:1"])
    }
    if handle.wasCancelled { throw MediaError.cancelled }
    let chain = try ProcessChain(
      sources: sources, join: join, environment: Self.environment, folder: FileManager.default.temporaryDirectory, line: { output.read($0) })
    chains[id] = chain
    return (chain.output, pipeline.name, pipeline.size)
  }

  /// Waits until everything that made a stream has ended, and throws if it didn't end well.
  public func finishStream(_ id: String) async throws {
    guard let chain = chains[id] else { throw MediaError.cancelled }
    let problem = await chain.problem()
    chains[id] = nil
    try? FileManager.default.removeItem(at: lookups.appending(path: id))
    guard let problem else { return }
    if problem.wasCancelled { throw MediaError.cancelled }
    // yt-dlp's reason explains more than FFmpeg's, unless it only noticed that FFmpeg was gone.
    let reason = problem.texts.first { $0.contains("ERROR:") && !$0.contains("Broken pipe") }
    throw YTDLP.error(from: reason ?? problem.texts.last { !$0.isEmpty } ?? "")
  }

  private func begin(_ id: String) -> ProcessHandle {
    let handle = ProcessHandle()
    running[id] = handle
    return handle
  }

  public func cancel(_ id: String) {
    running[id]?.cancel()
    chains[id]?.cancel()
  }

  /// Stops looking up links, for when the person closes the sheet.
  public func cancelLookups() { for (id, handle) in running where id.hasPrefix("info-") { handle.cancel() } }

  public func cancelAll() {
    for handle in running.values { handle.cancel() }
    for chain in chains.values { chain.cancel() }
  }

  /// Deletes what a job left behind.
  public func discard(_ id: String) {
    guard let folder = try? folder(for: id) else { return }
    try? FileManager.default.removeItem(at: folder)
  }

  /// Job identifiers become folder names, so nothing but a UUID is accepted.
  private func folder(for id: String) throws -> URL {
    guard let uuid = UUID(uuidString: id) else { throw MediaError.other("Invalid download.") }
    return downloads.appending(path: uuid.uuidString)
  }

  static func finishedFile(in folder: URL) -> URL? {
    let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])) ?? []
    return files.filter { !["part", "ytdl", "temp"].contains($0.pathExtension) && !$0.lastPathComponent.contains(".part-") }
      .max { size($0) < size($1) }
  }

  private static func size(_ url: URL) -> Int { (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0 }
}

/// Parses output lines and passes on at most four progress updates a second.
private final class OutputReader: @unchecked Sendable {
  private let lock = NSLock()
  private let report: @Sendable (OutputParser.Update) -> Void
  private var parser = OutputParser()
  private var lastReport = Date.distantPast

  init(_ report: @escaping @Sendable (OutputParser.Update) -> Void) { self.report = report }

  func read(_ line: String) {
    lock.lock()
    let update = parser.parse(line)
    var passes = update != nil
    if case .progress = update {
      passes = Date.now.timeIntervalSince(lastReport) >= 0.25
      if passes { lastReport = .now }
    }
    lock.unlock()
    if passes, let update { report(update) }
  }
}
