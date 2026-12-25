import Foundation
import Testing

@testable import MediaKit

@Suite("Media downloads")
struct MediaKitTests {
  private func job(_ change: (inout MediaOptions) -> Void, compatible: Bool = true, rate: Int? = nil) -> [String] {
    var options = MediaOptions()
    change(&options)
    let job = MediaJob(id: UUID().uuidString, url: "https://example.org/v", options: options, isCompatible: compatible, bytesPerSecond: rate)
    return YTDLP.downloadArguments(job, url: URL(string: "https://example.org/v")!, folder: URL(filePath: "/tmp/x"))
  }

  private func value(_ name: String, in arguments: [String]) -> String? {
    arguments.firstIndex(of: name).map { arguments[$0 + 1] }
  }

  @Test(arguments: ["https://youtu.be/abc", " youtube.com/watch?v=1 ", "http://example.org/a.mp4"])
  func acceptsWebLinks(_ text: String) { #expect(YTDLP.webURL(text) != nil) }

  @Test(arguments: ["", "ytsearch:cats", "file:///etc/passwd", "--exec=rm", "two words.com", "magnet:?xt=urn:btih:abc", "hello"])
  func rejectsEverythingElse(_ text: String) { #expect(YTDLP.webURL(text) == nil) }

  @Test func findsOnlyTheLinksInText() {
    func check(_ text: String, _ links: [String], other: Bool, magnet: Bool = false) {
      let pasted = PastedLinks(text)
      #expect(pasted.links == links, "\(text)")
      #expect(pasted.hasOtherText == other, "\(text)")
      #expect(pasted.hasMagnetLink == magnet, "\(text)")
    }
    check("https://youtu.be/abc", ["https://youtu.be/abc"], other: false)
    check("https://a.org/1\nhttps://a.org/2, https://a.org/1", ["https://a.org/1", "https://a.org/2"], other: false)
    check("Watch this: https://vimeo.com/76979871. It's great!", ["https://vimeo.com/76979871"], other: true)
    check("www.youtube.com/watch?v=1", ["https://www.youtube.com/watch?v=1"], other: false)
    check("just some notes", [], other: true)
    check("me@example.org", [], other: true)
    check("magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567", [], other: true, magnet: true)
    check("file:///Users/me/notes.txt", [], other: true)
    check("  \n ", [], other: false)
    #expect(PastedLinks((1...80).map { "https://a.org/\($0)" }.joined(separator: "\n")).links.count == PastedLinks.maximum)
  }

  @Test func theLinkIsNeverReadAsAnOption() {
    let arguments = job { _ in }
    #expect(arguments.suffix(2) == ["--", "https://example.org/v"])
  }

  @Test func videoFormatsCopyWhenTheyCanAndConvertWhenTheyMust() {
    let mp4 = job { $0.maxHeight = 1080 }
    #expect(value("--format-sort", in: mp4) == "res:1080,vcodec:h264,acodec:aac")
    #expect(value("--remux-video", in: mp4) == "mp4")
    #expect(!mp4.contains("--recode-video"))
    #expect(value("--recode-video", in: job({ $0.convertsForQuickTime = true }, compatible: false)) == "mp4")
    #expect(value("--remux-video", in: job { $0.videoFormat = .mov }) == "mov")
    #expect(value("--recode-video", in: job({ $0.videoFormat = .mov }, compatible: false)) == "mov")
    #expect(value("--recode-video", in: job { $0.videoFormat = .avi }) == "avi")
    #expect(!job { $0.videoFormat = .original }.contains { $0.hasPrefix("--re") || $0.hasPrefix("--merge") })
  }

  @Test(arguments: AudioFormat.allCases)
  func everyAudioFormat(_ format: AudioFormat) {
    let arguments = job { $0.kind = .audio; $0.audioFormat = format; $0.audioBitrate = 192 }
    #expect(arguments.contains("--extract-audio"))
    #expect(value("--audio-format", in: arguments) == ([.original: "best", .aac: "m4a"][format] ?? format.rawValue))
    #expect((value("--remux-video", in: arguments) == "aac") == (format == .aac))
    #expect(value("--audio-quality", in: arguments) == (format.hasBitrate ? "192K" : "0"))
  }

  @Test func speedLimitIsPassedOn() {
    #expect(value("--limit-rate", in: job({ _ in }, rate: 500_000)) == "500000")
    #expect(!job { _ in }.contains("--limit-rate"))
  }

  @Test func readsQualities() throws {
    let json = """
      {"_type":"video","title":"Clip","uploader":"Someone","duration":10.5,"formats":[
      {"ext":"mhtml","height":90,"vcodec":"none","acodec":"none"},
      {"ext":"m4a","vcodec":"none","acodec":"mp4a.40.2","filesize":1000},
      {"ext":"mp4","height":1080,"fps":30,"vcodec":"avc1.64","acodec":"none","filesize":5000},
      {"ext":"webm","height":2160,"fps":60,"vcodec":"vp9","acodec":"none","filesize":9000},
      {"ext":"mp4","height":1080,"fps":60,"vcodec":"av01","acodec":"none","filesize":4000}]}
      """
    let info = try YTDLP.info(from: Data(json.utf8))
    #expect(info.qualities.map(\.height) == [2160, 1080])
    #expect(info.qualities[1] == .init(height: 1080, fps: 60, bytes: 6000))
    #expect(info.hasVideo)
    #expect(info.compatibleHeight == 1080)
    #expect(info.isCompatible(maxHeight: 1080))
    #expect(info.isCompatible(maxHeight: 1440))
    #expect(!info.isCompatible(maxHeight: nil))
  }

  @Test func readsAudioPlainFilesAndPlaylists() throws {
    let audio = try YTDLP.info(from: Data(#"{"title":"Song","formats":[{"ext":"mp3","vcodec":"none","acodec":"mp3"}]}"#.utf8))
    #expect(!audio.hasVideo)
    let plain = try YTDLP.info(from: Data(#"{"title":"File","formats":[{"ext":"mp4","vcodec":null}]}"#.utf8))
    #expect(plain.hasVideo && plain.qualities.isEmpty && plain.isCompatible(maxHeight: nil))
    let list = try YTDLP.info(
      from: Data(#"{"_type":"playlist","title":"L","entries":[{"url":"https://a.org/1","title":"One","thumbnails":[{"url":"https://a.org/s.jpg"},{"url":"https://a.org/l.jpg"}]},null,{"url":"file:///x"}]}"#.utf8))
    #expect(list.entries.map(\.title) == ["One"])
    #expect(list.entries.first?.thumbnail == "https://a.org/l.jpg" && list.thumbnail == "https://a.org/l.jpg")
    #expect(throws: MediaError.unavailable) { try YTDLP.info(from: Data(#"{"_type":"playlist","entries":[]}"#.utf8)) }
  }

  @Test func findsStreamsMacOSCanPlay() throws {
    func info(_ formats: String) throws -> MediaInfo { try YTDLP.info(from: Data(#"{"title":"T","formats":[\#(formats)]}"#.utf8)) }
    let hls = #"{"ext":"mp4","height":720,"vcodec":"avc1.4","acodec":"none","protocol":"m3u8_native","url":"https://a/v","manifest_url":"https://a/m"}"#
    let muxed = #"{"ext":"mp4","height":360,"vcodec":"avc1.4","acodec":"mp4a","protocol":"https","url":"https://a/18"}"#
    let dash = #"{"ext":"m4a","vcodec":"none","acodec":"mp4a","protocol":"https","container":"m4a_dash","url":"https://a/140"}"#
    let song = #"{"ext":"mp3","vcodec":"none","acodec":"mp3","protocol":"https","url":"https://a/s.mp3"}"#
    let webm = #"{"ext":"webm","height":1080,"vcodec":"vp9","acodec":"opus","protocol":"https","url":"https://a/w"}"#
    #expect(try info([muxed, hls].joined(separator: ",")).videoStream == "https://a/m")
    #expect(try info([dash, muxed].joined(separator: ",")).videoStream == "https://a/18")
    #expect(try info([dash, muxed].joined(separator: ",")).audioStream == "https://a/18")
    #expect(try info(song).audioStream == "https://a/s.mp3")
    #expect(try info(webm).videoStream == nil)
    #expect(try info(muxed.replacingOccurrences(of: "https:", with: "http:")).videoStream == nil)
  }

  @Test func combinesPictureAndSoundProgress() {
    var parser = OutputParser()
    #expect(parser.parse("@TOTAL 1000") == nil)
    func fraction(_ line: String) -> Double? {
      guard case .progress(let p) = parser.parse(line) else { return nil }
      return p.fraction
    }
    #expect(fraction("@PROGRESS downloading|400|800|100|4|v") == 0.4)
    #expect(fraction("@PROGRESS finished|800|800|100|NA|v") == 0.8)
    #expect(fraction("@PROGRESS downloading|100|200|100|1|a") == 0.9)
    #expect(fraction("@PROGRESS downloading|0|NA|NA|NA|a") == 0.9)
    #expect(parser.parse("@PROCESS started|Merger") == .processing)
    #expect(parser.parse("@PROCESS started|MoveFiles") == nil)
    #expect(parser.parse("[youtube] Extracting URL") == nil)
  }

  @Test func unknownSizesHaveNoFraction() {
    var parser = OutputParser()
    _ = parser.parse("@TOTAL NA")
    guard case .progress(let p) = parser.parse("@PROGRESS downloading|400|NA|100|NA|0") else { Issue.record("no progress"); return }
    #expect(p.fraction == nil && p.receivedBytes == 400)
  }

  @Test func comparesVersions() {
    #expect(MediaTools.isNewer("2027.1.2", than: "2026.12.12"))
    #expect(MediaTools.isNewer("2026.12.12.1", than: "2026.12.12"))
    #expect(!MediaTools.isNewer("2026.12.12", than: "2026.12.12"))
    #expect(!MediaTools.isNewer("2026.9.30", than: "2026.12.12"))
  }

  @Test func explainsErrors() {
    #expect(YTDLP.error(from: "ERROR: Unsupported URL: https://example.com/") == .unsupportedSite)
    #expect(YTDLP.error(from: "WARNING: x\nERROR: [youtube] abc: This video is unavailable") == .unavailable)
    #expect(YTDLP.error(from: "ERROR: [youtube] a: Sign in to confirm you’re not a bot") == .needsSignIn)
    #expect(YTDLP.error(from: "ERROR: [x] a: This video is DRM protected") == .protected)
    #expect(YTDLP.error(from: "ERROR: [generic] Unable to download webpage: HTTP Error 404: Not Found") == .unavailable)
    #expect(YTDLP.error(from: "ERROR: [x] 1: Something odd; please report this issue") == .other("Something odd"))
  }
}
