import Foundation
import Synchronization

/// How a web download becomes a file without ever being one on this Mac: yt-dlp fetches picture and
/// sound, FFmpeg puts them together, and each hands its bytes to the next.
struct MediaPipeline: Equatable {
  /// What yt-dlp fetches: one format, or picture and sound apart.
  var formats: [String]
  /// How FFmpeg makes the file, or nil to pass it on as it is.
  var conversion: [String]?
  var name: String
  /// Only known when nothing changes on the way.
  var size: Int64?

  /// What yt-dlp says about the formats it picked. The names are yt-dlp's.
  struct Selection: Decodable {
    struct Format: Decodable {
      var format_id: String
      var ext: String?
      var vcodec: String?
      var acodec: String?
      var filesize: Int64?
    }
    var title: String?
    var uploader: String?
    var channel: String?
    var format_id: String?
    var ext: String?
    var vcodec: String?
    var acodec: String?
    var filesize: Int64?
    var duration: Double?
    var requested_formats: [Format]?

    var parts: [Format] {
      requested_formats ?? [Format(format_id: format_id ?? "b", ext: ext, vcodec: vcodec, acodec: acodec, filesize: filesize)]
    }
  }

  /// Which formats to pick, best first.
  static func selection(_ job: MediaJob) -> [String] {
    let options = job.options
    guard options.kind == .video else {
      let sort: String? =
        switch options.audioFormat {
        case .m4a, .aac: options.audioBitrate == nil ? "acodec:aac" : nil
        case .opus: options.audioBitrate == nil ? "acodec:opus" : nil
        default: nil
        }
      return ["--format", "ba/b"] + (sort.map { ["--format-sort", $0] } ?? [])
    }
    let size = options.maxHeight.map { "res:\($0)" } ?? "res"
    switch options.videoFormat {
    case .mp4 where !options.convertsForQuickTime || job.isCompatible, .mov where job.isCompatible, .flv where job.isCompatible:
      return ["--format", "bv*+ba/b", "--format-sort", "\(size),vcodec:h264,acodec:aac"]
    case .webm:
      return ["--format", "bv*[ext=webm]+ba[ext=webm]/b[ext=webm]/bv*+ba/b", "--format-sort", size]
    default:
      return ["--format", "bv*+ba/b", "--format-sort", size]
    }
  }

  init(_ job: MediaJob, _ selection: Selection) {
    let parts = selection.parts
    formats = parts.map(\.format_id)
    let picture = parts.first { $0.vcodec != nil && $0.vcodec != "none" } ?? parts.first
    let sound = parts.last { $0.acodec != nil && $0.acodec != "none" }
    let video = picture?.vcodec ?? "", audio = sound?.acodec ?? ""

    var ext: String
    var arguments: [String]
    // Written in pieces that each say what's in them, because the start can't be filled in at the end.
    let fragments = ["-movflags", "frag_keyframe+empty_moov+default_base_moof"]
    if job.options.kind == .video {
      func has(_ codecs: String...) -> Bool { codecs.contains { video.hasPrefix($0) } }
      let hevc = "-c:v hevc_videotoolbox -q:v 62 -tag:v hvc1 -c:a aac_at -b:a 256k".split(separator: " ").map(String.init)
      let copy = ["-c", "copy"]
      switch job.options.videoFormat {
      case .mp4: (ext, arguments) = ("mp4", (job.options.convertsForQuickTime && !job.isCompatible ? hevc : copy) + fragments + ["-f", "mp4"])
      case .mov: (ext, arguments) = ("mov", (job.isCompatible ? copy : hevc) + fragments + ["-f", "mov"])
      case .mkv: (ext, arguments) = ("mkv", copy + ["-f", "matroska"])
      case .flv:
        let convert = "-c:v h264_videotoolbox -q:v 65 -pix_fmt yuv420p -c:a aac_at -ar 44100 -ac 2 -b:a 192k".split(separator: " ").map(String.init)
        (ext, arguments) = ("flv", (job.isCompatible ? copy : convert) + ["-f", "flv"])
      case .webm:
        let fits = has("vp8", "vp9", "vp09", "av01") && (audio.isEmpty || audio.hasPrefix("opus") || audio.hasPrefix("vorbis"))
        let convert = "-c:v libvpx-vp9 -crf 32 -b:v 0 -row-mt 1 -cpu-used 5 -c:a libopus -b:a 160k -ac 2".split(separator: " ").map(String.init)
        (ext, arguments) = ("webm", (fits ? copy : convert) + ["-f", "webm"])
      case .avi:
        (ext, arguments) = ("avi", "-c:v mpeg4 -vtag XVID -q:v 3 -c:a libmp3lame -q:a 2 -ac 2 -f avi".split(separator: " ").map(String.init))
      case .original:
        if parts.count == 1 { (ext, arguments) = (parts[0].ext ?? "mp4", []) } else if Set(parts.map(\.ext)) == ["webm"] {
          (ext, arguments) = ("webm", copy + ["-f", "webm"])
        } else {
          (ext, arguments) = ("mkv", copy + ["-f", "matroska"])
        }
      }
      if !arguments.isEmpty {
        arguments = (parts.count > 1 ? ["-map", "0:v:0", "-map", "1:a:0"] : ["-map", "0:v:0?", "-map", "0:a:0?"]) + arguments
      }
    } else {
      let rate = job.options.audioFormat.hasBitrate ? job.options.audioBitrate : nil
      func encode(_ encoder: String, best: [String]) -> [String] { ["-c:a", encoder] + (rate.map { ["-b:a", "\($0)k"] } ?? best) }
      func keep(_ codecs: String...) -> Bool { rate == nil && codecs.contains { audio.hasPrefix($0) } }
      let isAAC = audio.hasPrefix("mp4a.40") || audio.hasPrefix("aac")
      let aac = rate == nil && isAAC ? ["-c:a", "copy"] : encode("aac_at", best: ["-b:a", "256k"])
      switch job.options.audioFormat {
      case .mp3: (ext, arguments) = ("mp3", (keep("mp3") ? ["-c:a", "copy"] : encode("libmp3lame", best: ["-q:a", "0"])) + ["-f", "mp3"])
      case .m4a: (ext, arguments) = ("m4a", aac + fragments + ["-f", "mp4"])
      case .aac: (ext, arguments) = ("aac", aac + ["-f", "adts"])
      case .alac: (ext, arguments) = ("m4a", ["-c:a", "alac"] + fragments + ["-f", "mp4"])
      case .wav: (ext, arguments) = ("wav", ["-c:a", "pcm_s16le", "-f", "wav"])
      case .flac: (ext, arguments) = ("flac", ["-c:a", "flac", "-f", "flac"])
      case .opus: (ext, arguments) = ("opus", (keep("opus") ? ["-c:a", "copy"] : encode("libopus", best: ["-b:a", "192k"])) + ["-f", "opus"])
      case .vorbis: (ext, arguments) = ("ogg", (keep("vorbis") ? ["-c:a", "copy"] : encode("libvorbis", best: ["-q:a", "8"])) + ["-f", "ogg"])
      case .original:
        if audio.hasPrefix("opus") { (ext, arguments) = ("opus", ["-c:a", "copy", "-f", "opus"]) } else if audio.hasPrefix("vorbis") {
          (ext, arguments) = ("ogg", ["-c:a", "copy", "-f", "ogg"])
        } else if audio.hasPrefix("mp3") { (ext, arguments) = ("mp3", ["-c:a", "copy", "-f", "mp3"]) } else if isAAC {
          (ext, arguments) = ("m4a", ["-c:a", "copy"] + fragments + ["-f", "mp4"])
        } else {
          (ext, arguments) = ("mka", ["-c:a", "copy", "-f", "matroska"])
        }
      }
      arguments = ["-map", "0:a:0", "-vn"] + arguments
    }
    if arguments.isEmpty { size = parts[0].filesize } else if ext == "wav" {
      // Its title would come after the sound, where some players take it for noise.
      conversion = ["-map_metadata", "-1", "-fflags", "+bitexact"] + arguments
    } else {
      // Normally filled in at the end, when the start can't be changed anymore.
      if ["mkv", "webm", "mka"].contains(ext), let duration = selection.duration, duration > 0 {
        let whole = Int(duration)
        arguments += ["-metadata:s", String(format: "DURATION=%02d:%02d:%06.3f", whole / 3600, whole / 60 % 60, duration - Double(whole / 60 * 60))]
      }
      if let title = selection.title { arguments += ["-metadata", "title=\(title)"] }
      if let artist = selection.uploader ?? selection.channel { arguments += ["-metadata", "artist=\(artist)"] }
      conversion = arguments
    }
    name = Self.fileName(selection.title ?? "") + "." + ext
  }

  /// A title as a file name that works everywhere.
  static func fileName(_ title: String) -> String {
    var name = title.precomposedStringWithCanonicalMapping.map { "/\\:*?\"<>|".contains($0) || $0.unicodeScalars.contains { $0.value < 32 } ? "-" : $0 }
      .reduce(into: "") { $0.append($1) }.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".")))
    while name.utf8.count > 150 { name.removeLast() }
    return name.isEmpty ? "Download" : name
  }
}

/// Programs that hand their output to each other through pipes, with the last one's going to whoever
/// reads `output`. When that reader is slow, everything before it waits.
final class ProcessChain: Sendable {
  struct Step: Sendable {
    var tool: URL
    var arguments: [String]
  }

  private struct State {
    var running: [pid_t] = []
    var failed = false
    var wasCancelled = false
    var texts: [String] = []
    var left = 0
    var waiting: [CheckedContinuation<Void, Never>] = []
  }

  let output: FileHandle
  private let state = Mutex(State())
  private let environment: [String: String]
  private let folder: URL

  /// - Parameters:
  ///   - sources: They run at the same time.
  ///   - join: Reads what the sources make, as "pipe:3" and "pipe:4". Without it, there's just one source.
  ///   - folder: Where the programs run.
  ///   - line: Called with each line the sources write about their progress.
  init(sources: [Step], join: Step?, environment: [String: String], folder: URL, line: @escaping @Sendable (String) -> Void) throws {
    self.environment = environment
    self.folder = folder
    var last: [Int32] = [0, 0]
    guard pipe(&last) == 0 else { throw MediaError.other(String(cString: strerror(errno))) }
    output = FileHandle(fileDescriptor: last[0], closeOnDealloc: true)
    defer { close(last[1]) }
    state.withLock {
      $0.left = sources.count + (join == nil ? 0 : 1)
      $0.texts = Array(repeating: "", count: $0.left)
    }
    guard let join else {
      try start(sources[0], index: 0, inputs: [], output: last[1], line: line)
      return
    }
    var reading: [Int32] = [], writing: [Int32] = []
    defer { for end in reading + writing { close(end) } }
    for _ in sources {
      var ends: [Int32] = [0, 0]
      guard pipe(&ends) == 0 else { throw MediaError.other(String(cString: strerror(errno))) }
      reading.append(ends[0])
      writing.append(ends[1])
    }
    do {
      try start(join, index: sources.count, inputs: reading, output: last[1], line: nil)
      for (index, source) in sources.enumerated() { try start(source, index: index, inputs: [], output: writing[index], line: line) }
    } catch {
      cancel()
      throw error
    }
  }

  /// Starts a program that gets just these pipes. Foundation's `Process` can only pass on three.
  private func start(_ step: Step, index: Int, inputs: [Int32], output: Int32, line: (@Sendable (String) -> Void)?) throws {
    var errors: [Int32] = [0, 0]
    guard pipe(&errors) == 0 else { throw MediaError.other(String(cString: strerror(errno))) }
    defer { close(errors[1]) }
    var actions: posix_spawn_file_actions_t?
    var attributes: posix_spawnattr_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawnattr_init(&attributes)
    defer {
      posix_spawn_file_actions_destroy(&actions)
      posix_spawnattr_destroy(&attributes)
    }
    // Everything else this app has open stays closed to it.
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF))
    var signals = sigset_t()
    sigfillset(&signals)
    posix_spawnattr_setsigdefault(&attributes, &signals)
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    // Out of the way first, so none of the numbers below is still in use.
    let copies = (inputs + [output, errors[1]]).map { fcntl($0, F_DUPFD_CLOEXEC, 32) }
    defer { for copy in copies { close(copy) } }
    posix_spawn_file_actions_adddup2(&actions, copies[inputs.count], 1)
    posix_spawn_file_actions_adddup2(&actions, copies[inputs.count + 1], 2)
    for number in inputs.indices { posix_spawn_file_actions_adddup2(&actions, copies[number], Int32(3 + number)) }
    posix_spawn_file_actions_addchdir(&actions, folder.path)

    var arguments: [UnsafeMutablePointer<CChar>?] = ([step.tool.path] + step.arguments).map { strdup($0) } + [nil]
    var variables: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { for text in arguments + variables { free(text) } }
    var id: pid_t = 0
    let status = posix_spawn(&id, step.tool.path, &actions, &attributes, &arguments, &variables)
    guard status == 0 else {
      close(errors[0])
      throw MediaError.other(String(cString: strerror(status)))
    }
    let isTooLate = state.withLock {
      $0.running.append(id)
      return $0.wasCancelled
    }
    if isTooLate { kill(id, SIGTERM) }
    let reader = FileHandle(fileDescriptor: errors[0], closeOnDealloc: true), child = id
    Thread.detachNewThread { [self] in
      var pending = Data()
      while case let chunk = reader.availableData, !chunk.isEmpty {
        pending += chunk
        while let end = pending.firstIndex(where: { $0 == 10 || $0 == 13 }) {
          let text = String(decoding: pending[pending.startIndex..<end], as: UTF8.self)
          pending = Data(pending[pending.index(after: end)...])
          line?(text)
          state.withLock { $0.texts[index] = String(($0.texts[index] + text + "\n").suffix(8_000)) }
        }
      }
      var status: Int32 = 0
      while waitpid(child, &status, 0) == -1, errno == EINTR {}
      let waiting = state.withLock { state in
        state.running.removeAll { $0 == child }
        if status != 0 { state.failed = true }
        state.left -= 1
        defer { if state.left == 0 { state.waiting = [] } }
        return state.left == 0 ? state.waiting : []
      }
      for continuation in waiting { continuation.resume() }
    }
  }

  func cancel() {
    state.withLock { state in
      state.wasCancelled = true
      for id in state.running { kill(id, SIGTERM) }
    }
  }

  /// Waits for every program to end. Returns what they said if one failed.
  func problem() async -> (wasCancelled: Bool, texts: [String])? {
    await withCheckedContinuation { continuation in
      let isOver = state.withLock { state in
        if state.left > 0 { state.waiting.append(continuation) }
        return state.left == 0
      }
      if isOver { continuation.resume() }
    }
    return state.withLock { $0.wasCancelled ? (true, []) : $0.failed ? (false, $0.texts) : nil }
  }
}
