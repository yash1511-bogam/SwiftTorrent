import ImageIO
import QuickLookThumbnailing
import SwiftUI

/// A small preview picture. Sites send large images, so it's reduced while decoding and kept on
/// disk at the size it's shown, which needs a few kilobytes instead of several megabytes.
struct MediaThumbnail: View {
  let address: String?
  /// The finished file, whose own frame or cover art is used when the site has no picture.
  var file: URL?
  let isAudio: Bool
  let width: CGFloat
  @State private var image: CGImage?

  var body: some View {
    ZStack {
      Rectangle().fill(.quaternary)
      if let image {
        Image(decorative: image, scale: 2)
          .resizable()
          .scaledToFill()
      } else {
        Image(systemName: isAudio ? "music.note" : "film")
          .font(.system(size: width * 0.2))
          .foregroundStyle(.secondary)
      }
    }
    .frame(width: width, height: (width * 9 / 16).rounded())
    .clipShape(.rect(cornerRadius: 6))
    .accessibilityHidden(true)
    .animation(.easeOut(duration: 0.2), value: image != nil)
    .task(id: [address, file?.path]) {
      guard image == nil else { return }
      if let address { image = await ThumbnailLoader.load(address) }
      if image == nil, let file { image = await ThumbnailLoader.preview(of: file) }
    }
  }
}

private enum ThumbnailLoader {
  private static let maximumPixels = 256

  /// Tries the site's picture, then a smaller one that YouTube has for every video.
  static func load(_ address: String) async -> CGImage? {
    // macOS blocks unencrypted downloads, and nearly every site has both.
    let secure = address.hasPrefix("//") ? "https:" + address : address.replacing(/^http:/, with: "https:")
    guard let url = URL(string: secure), url.scheme == "https" else { return nil }
    if let image = await fetch(url) { return image }
    guard url.host()?.hasSuffix("ytimg.com") == true, url.pathComponents.count > 2,
      let smaller = URL(string: "https://i.ytimg.com/vi/\(url.pathComponents[2])/hqdefault.jpg"), smaller != url
    else { return nil }
    return await fetch(smaller)
  }

  static func preview(of file: URL) async -> CGImage? {
    let size = CGSize(width: maximumPixels / 2, height: maximumPixels / 2)
    let request = QLThumbnailGenerator.Request(fileAt: file, size: size, scale: 2, representationTypes: .thumbnail)
    return try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage
  }

  @concurrent
  private static func fetch(_ url: URL) async -> CGImage? {
    let folder = URL.cachesDirectory.appending(path: "MediaThumbnails")
    let name = url.absoluteString.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
    let cached = folder.appending(path: String(name, radix: 16) + ".jpg")
    if let source = CGImageSourceCreateWithURL(cached as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
      return image
    }
    guard let (data, response) = try? await URLSession.shared.data(from: url), (response as? HTTPURLResponse)?.statusCode == 200,
      let source = CGImageSourceCreateWithData(data as CFData, nil)
    else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maximumPixels,
      kCGImageSourceCreateThumbnailWithTransform: true,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    if let destination = CGImageDestinationCreateWithURL(cached as CFURL, "public.jpeg" as CFString, 1, nil) {
      CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
      CGImageDestinationFinalize(destination)
    }
    return image
  }
}
