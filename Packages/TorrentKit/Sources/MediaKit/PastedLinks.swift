import Foundation

/// The web links in some text, and whether there was anything else in it.
public struct PastedLinks: Equatable, Sendable {
  public static let maximum = 50

  /// In the order they appear, without repeats.
  public private(set) var links: [String] = []
  /// Whether there were words, or other kinds of addresses, besides the links.
  public private(set) var hasOtherText = false
  public private(set) var hasMagnetLink = false

  public init(_ text: String) {
    var rest = text
    if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
      let matches = detector.matches(in: text, range: NSRange(text.startIndex..., in: text))
      var seen: Set<String> = []
      for match in matches {
        guard let range = Range(match.range, in: text), let url = YTDLP.webURL(String(text[range])) else { continue }
        // An email address is a link too, but there's nothing to download from it.
        guard match.url?.scheme != "mailto" else { continue }
        let link = url.absoluteString
        if links.count < Self.maximum, seen.insert(link).inserted { links.append(link) }
      }
      // From the end, so that earlier ranges stay valid.
      for match in matches.reversed() where match.url?.scheme != "mailto" {
        if let range = Range(match.range, in: rest), YTDLP.webURL(String(rest[range])) != nil { rest.removeSubrange(range) }
      }
    }
    hasMagnetLink = rest.localizedCaseInsensitiveContains("magnet:?")
    hasOtherText = rest.contains { $0.isLetter || $0.isNumber }
  }
}
