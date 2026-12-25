import Foundation

/// yt-dlp's command line and output.
public enum YTDLP {
  /// Only web addresses: yt-dlp also accepts search terms and local files, which this app doesn't.
  public static func webURL(_ text: String) -> URL? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.contains(where: \.isWhitespace) else { return nil }
    let candidate = trimmed.contains("://") ? trimmed : "https://" + trimmed
    guard let url = URL(string: candidate), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
      let host = url.host(), host.contains(".") || host == "localhost"
    else { return nil }
    return url
  }

  /// Options every run shares. The person's own yt-dlp settings, plug-ins and tools are ignored so
  /// that results don't depend on the Mac.
  static func common(tools: URL, cache: URL) -> [String] {
    [
      "--ignore-config", "--no-plugin-dirs", "--no-update", "--color", "never", "--no-js-runtimes", "--js-runtimes",
      "quickjs:" + tools.appending(path: "js/qjs").path, "--ffmpeg-location", tools.appending(path: "ffmpeg").path, "--cache-dir", cache.path,
      "--socket-timeout", "20",
    ]
  }

  static func infoArguments(_ url: URL) -> [String] {
    ["--dump-single-json", "--flat-playlist", "--no-playlist", "--playlist-end", "500", "--", url.absoluteString]
  }

  /// - Parameter details: A saved lookup of the same link, which saves looking it up again.
  static func downloadArguments(_ job: MediaJob, url: URL, folder: URL, details: URL? = nil) -> [String] {
    var arguments = ["--no-playlist", "--playlist-items", "1"] + progressArguments(job)
    arguments += ["--paths", folder.path, "--output", "%(title).150B.%(ext)s"]
    arguments += ["--print", "before_dl:\(OutputParser.total)%(filesize,filesize_approx)s"]
    arguments += job.options.kind == .video ? videoArguments(job) : audioArguments(job.options)
    // Raw AAC has nowhere to keep a title or artist.
    if job.options.kind == .video || job.options.audioFormat != .aac { arguments += ["--embed-metadata"] }
    arguments += details.map { ["--load-info-json", $0.path] } ?? ["--", url.absoluteString]
    return arguments
  }

  /// Reports progress the way `OutputParser` reads it, and keeps to a speed limit.
  static func progressArguments(_ job: MediaJob) -> [String] {
    let template = [
      "download:\(OutputParser.progress)%(progress.status)s", "%(progress.downloaded_bytes)s",
      "%(progress.total_bytes,progress.total_bytes_estimate)s", "%(progress.speed)s", "%(progress.eta)s", "%(info.format_id)s",
    ].joined(separator: "|")
    let limit = job.bytesPerSecond.flatMap { $0 > 0 ? ["--limit-rate", String($0)] : nil } ?? []
    return [
      "--no-simulate", "--no-quiet", "--progress", "--newline", "--no-mtime", "--progress-template", template, "--progress-template",
      "postprocess:\(OutputParser.processing)%(progress.status)s|%(progress.postprocessor)s",
    ] + limit
  }

  /// Copies the streams into the chosen container when they fit it, and converts them when they don't.
  private static func videoArguments(_ job: MediaJob) -> [String] {
    let options = job.options
    let size = options.maxHeight.map { "res:\($0)" } ?? "res"
    let compatible = ["--format-sort", "\(size),vcodec:h264,acodec:aac"]
    let hevc = "-c:v hevc_videotoolbox -q:v 62 -tag:v hvc1 -c:a aac_at -b:a 256k"
    func convert(to format: String, _ settings: String) -> [String] {
      ["--format-sort", size, "--merge-output-format", "mkv", "--recode-video", format, "--postprocessor-args", "VideoConvertor:" + settings]
    }
    switch options.videoFormat {
    case .mp4:
      if options.convertsForQuickTime, !job.isCompatible { return convert(to: "mp4", hevc) }
      return compatible + ["--merge-output-format", "mp4", "--remux-video", "mp4"]
    case .mov:
      return job.isCompatible ? compatible + ["--merge-output-format", "mov", "--remux-video", "mov"] : convert(to: "mov", hevc)
    case .flv:
      return job.isCompatible
        ? compatible + ["--merge-output-format", "flv", "--remux-video", "flv"]
        : convert(to: "flv", "-c:v h264_videotoolbox -q:v 65 -pix_fmt yuv420p -c:a aac_at -ar 44100 -ac 2 -b:a 192k")
    case .mkv:
      return ["--format-sort", size, "--merge-output-format", "mkv", "--remux-video", "mkv"]
    case .webm:
      return [
        "--format", "bv*[ext=webm]+ba[ext=webm]/b[ext=webm]/bv*+ba/b", "--format-sort", size, "--merge-output-format", "webm/mkv",
        "--recode-video", "webm", "--postprocessor-args",
        "VideoConvertor:-c:v libvpx-vp9 -crf 32 -b:v 0 -row-mt 1 -cpu-used 5 -c:a libopus -b:a 160k -ac 2",
      ]
    case .avi:
      return convert(to: "avi", "-c:v mpeg4 -vtag XVID -q:v 3 -c:a libmp3lame -q:a 2 -ac 2")
    case .original:
      return ["--format-sort", size]
    }
  }

  private static func audioArguments(_ options: MediaOptions) -> [String] {
    let format = options.audioFormat
    let name =
      switch format {
      case .original: "best"
      case .aac: "m4a"  // Unpacked into a plain .aac file below.
      default: format.rawValue
      }
    var arguments = ["--format", "ba/b", "--extract-audio", "--audio-format", name]
    let bitrate = format.hasBitrate ? options.audioBitrate : nil
    arguments += ["--audio-quality", bitrate.map { "\($0)K" } ?? "0"]
    // yt-dlp copies sound that's already in the right format. That's ideal for the best quality, but
    // it would ignore a chosen bit rate, so then a source in another format is preferred.
    switch format {
    case .m4a, .aac: arguments += ["--format-sort", bitrate == nil ? "acodec:aac" : "acodec:opus"]
    case .opus: arguments += ["--format-sort", bitrate == nil ? "acodec:opus" : "acodec:aac"]
    default: break
    }
    if format == .aac { arguments += ["--remux-video", "aac"] }
    // yt-dlp leaves out the encoder for this one, and FFmpeg would make it ordinary AAC.
    if format == .alac { arguments += ["--postprocessor-args", "ExtractAudio:-c:a alac"] }
    return arguments
  }

  // MARK: Details

  static func info(from data: Data) throws -> MediaInfo {
    let raw: RawInfo
    do {
      raw = try JSONDecoder().decode(RawInfo.self, from: data)
    } catch {
      throw MediaError.other("yt-dlp returned something unexpected.")
    }
    var info = MediaInfo(title: raw.title ?? raw.id ?? "")
    info.author = raw.uploader ?? raw.channel
    info.duration = raw.duration
    info.thumbnail = raw.thumbnail ?? raw.thumbnails?.last?.url ?? raw.entries?.lazy.compactMap { $0?.thumbnail ?? $0?.thumbnails?.last?.url }.first
    info.isLive = raw.live_status == "is_live" || raw.live_status == "is_upcoming"

    if raw._type == "playlist" || raw._type == "multi_video" {
      info.entries = (raw.entries ?? []).compactMap { entry in
        (entry?.url ?? entry?.webpage_url).flatMap { webURL($0) }.map {
          .init(url: $0.absoluteString, title: entry?.title, thumbnail: entry?.thumbnail ?? entry?.thumbnails?.last?.url)
        }
      }
      guard !info.entries.isEmpty else { throw MediaError.unavailable }
      return info
    }

    let formats = (raw.formats ?? []).filter { $0.ext != "mhtml" }
    let videos = formats.filter { $0.vcodec != "none" && ($0.vcodec != nil || $0.height != nil || $0.acodec != "none") && !$0.isAudioOnly }
    info.hasVideo = formats.isEmpty ? (raw.vcodec != "none") : !videos.isEmpty
    let sound = formats.filter(\.isAudioOnly).compactMap(\.bytes).max() ?? 0
    var best: [Int: MediaInfo.Quality] = [:]
    for format in videos {
      guard let height = format.height, height >= 100 else { continue }
      var quality = best[height] ?? .init(height: height)
      if let fps = format.fps, fps >= 1 { quality.fps = max(quality.fps ?? 0, Int(fps.rounded())) }
      if let bytes = format.bytes { quality.bytes = max(quality.bytes ?? 0, bytes + (format.acodec == "none" ? sound : 0)) }
      best[height] = quality
      if format.isH264 { info.compatibleHeight = max(info.compatibleHeight ?? 0, height) }
    }
    info.qualities = best.values.sorted { $0.height > $1.height }
    if best.isEmpty, videos.contains(where: \.isH264) { info.compatibleHeight = 0 }
    info.videoStream = videoStream(in: videos)
    info.audioStream = audioStream(in: formats) ?? info.videoStream
    return info
  }

  /// An address macOS's player can use: an HLS playlist, which adapts to the connection, or a file
  /// with both picture and sound in formats it knows.
  private static func videoStream(in formats: [RawInfo.Format]) -> String? {
    if let playlist = formats.first(where: { $0.isHLS && $0.isH264 && $0.manifest_url?.hasPrefix("https:") == true }) {
      return playlist.manifest_url
    }
    let hasSound = formats.filter { $0.isH264 && $0.acodec != "none" && $0.url?.hasPrefix("https:") == true }
    return (hasSound.first(where: \.isHLS) ?? hasSound.filter(\.isPlainFile).max { ($0.height ?? 0) < ($1.height ?? 0) })?.url
  }

  private static func audioStream(in formats: [RawInfo.Format]) -> String? {
    let playable = formats.filter { $0.isAudioOnly && $0.url?.hasPrefix("https:") == true }
    // Listed from the lowest quality to the highest.
    return (playable.last(where: \.isHLS) ?? playable.last { $0.isPlainFile && ["mp3", "m4a", "aac", "wav", "flac"].contains($0.ext) })?.url
  }

  /// The parts of yt-dlp's details this app uses. The names are yt-dlp's.
  private struct RawInfo: Decodable {
    struct Thumbnail: Decodable { var url: String? }
    struct Entry: Decodable {
      var url: String?
      var webpage_url: String?
      var title: String?
      var thumbnail: String?
      var thumbnails: [Thumbnail]?
    }
    struct Format: Decodable {
      var ext: String?
      var height: Int?
      var fps: Double?
      var vcodec: String?
      var acodec: String?
      var resolution: String?
      var filesize: Int64?
      var filesize_approx: Double?
      var url: String?
      var manifest_url: String?
      var `protocol`: String?
      var container: String?

      var isHLS: Bool { `protocol`?.hasPrefix("m3u8") == true }
      /// Not split into the separate fragments DASH players expect.
      var isPlainFile: Bool { `protocol`?.hasPrefix("http") == true && container?.contains("dash") != true }
      var bytes: Int64? { filesize ?? filesize_approx.map { Int64($0) } }
      var isAudioOnly: Bool {
        guard height == nil else { return false }
        return vcodec == "none" || resolution == "audio only" || ["m4a", "mp3", "aac", "opus", "ogg", "flac", "wav"].contains(ext)
      }
      /// Plain files often come without codec names; an MP4 is almost always H.264.
      var isH264: Bool {
        if let vcodec { return vcodec.hasPrefix("avc") || vcodec.hasPrefix("h264") }
        return ["mp4", "mov", "m4v"].contains(ext)
      }
    }
    var _type: String?
    var id: String?
    var title: String?
    var uploader: String?
    var channel: String?
    var duration: Double?
    var thumbnail: String?
    var thumbnails: [Thumbnail]?
    var live_status: String?
    var vcodec: String?
    var formats: [Format]?
    var entries: [Entry?]?
  }

  // MARK: Errors

  static func error(from output: String) -> MediaError {
    let lines = output.split(whereSeparator: \.isNewline).map(String.init)
    guard var message = lines.last(where: { $0.hasPrefix("ERROR:") }) else {
      return .other(lines.last ?? "yt-dlp stopped unexpectedly.")
    }
    message = String(message.dropFirst("ERROR:".count)).trimmingCharacters(in: .whitespaces)
    let text = message.lowercased()
    func has(_ options: String...) -> Bool { options.contains { text.contains($0) } }
    if has("drm") { return .protected }
    if has("unsupported url", "is not a valid url") { return .unsupportedSite }
    if has("sign in", "log in", "login required", "logged-in", "cookies", "private video", "members-only", "age-restricted") { return .needsSignIn }
    if has("unable to download webpage", "timed out", "failed to resolve", "connection", "network is unreachable") {
      return has("http error 404", "http error 410") ? .unavailable : .network
    }
    if has("unavailable", "not available", "has been removed", "http error 404", "no video", "does not exist") { return .unavailable }
    // "[site] id: reason" — people only need the reason.
    if message.hasPrefix("["), let colon = message.range(of: ": ") { message = String(message[colon.upperBound...]) }
    if let hint = message.range(of: "; please report") { message = String(message[..<hint.lowerBound]) }
    return .other(message)
  }
}

/// Turns yt-dlp's output into progress. Picture and sound arrive as separate downloads, so their
/// bytes are added up into one figure that never moves backwards.
struct OutputParser {
  static let total = "@TOTAL "
  static let progress = "@PROGRESS "
  static let processing = "@PROCESS "

  enum Update: Equatable {
    case progress(MediaProgress)
    case processing
  }

  private var expected: Int64?
  /// What arrived of each format. They come one after another, or at the same time when nothing is saved.
  private var arrived: [String: Int64] = [:]
  private var fraction: Double = 0

  mutating func parse(_ line: String) -> Update? {
    if line.hasPrefix(Self.total) {
      expected = Double(line.dropFirst(Self.total.count)).map { Int64($0) }
      return nil
    }
    if line.hasPrefix(Self.processing) {
      let fields = line.dropFirst(Self.processing.count).split(separator: "|")
      let instant: Set<Substring> = ["MoveFiles", "Metadata"]
      return fields.count == 2 && fields[0] == "started" && !instant.contains(fields[1]) ? .processing : nil
    }
    guard line.hasPrefix(Self.progress) else { return nil }
    let fields = line.dropFirst(Self.progress.count).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
    guard fields.count == 6 else { return nil }
    let received = Int64(Double(fields[1]) ?? 0)
    let partTotal = Double(fields[2]).map { Int64($0) }
    let speed = Double(fields[3]) ?? 0
    let format = fields[5]
    let earlier = arrived.filter { $0.key != format }.values.reduce(0, +)
    arrived[format] = received
    let bytes = earlier + received
    // Sizes can be missing or wrong, so the total is never less than what's known to be coming.
    let total = max(expected ?? 0, earlier + (partTotal ?? 0), bytes)
    let isKnown = (expected ?? 0) > 0 || partTotal != nil
    if isKnown, total > 0 { fraction = max(fraction, min(Double(bytes) / Double(total), 1)) }
    return .progress(
      MediaProgress(
        fraction: isKnown ? fraction : nil, receivedBytes: bytes, totalBytes: isKnown ? total : nil, bytesPerSecond: speed,
        eta: isKnown && speed > 1 ? Double(total - bytes) / speed : nil))
  }
}
