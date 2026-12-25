import Foundation

/// A contiguous run of bytes within one file.
public struct FileSlice: Sendable, Hashable {
  public var fileIndex: Int
  public var fileOffset: Int64
  public var length: Int
  public var isPadding: Bool
}

/// Maps the torrent's contiguous piece space onto its files.
public struct StorageLayout: Sendable {
  public let pieceLength: Int
  public let pieceCount: Int
  public let spanLength: Int64
  public let files: [TorrentFile]
  private let offsets: [Int64]

  public init(info: TorrentInfo) {
    pieceLength = info.pieceLength
    pieceCount = info.pieceCount
    spanLength = info.spanLength
    files = info.files
    offsets = info.files.map(\.offset)
  }

  public func pieceSize(_ index: Int) -> Int {
    if index == pieceCount - 1 { return Int(spanLength - Int64(index) * Int64(pieceLength)) }
    return pieceLength
  }

  /// The file slices covering `length` bytes at `offset` within `piece`.
  public func slices(piece: Int, offset: Int = 0, length: Int? = nil) -> [FileSlice] {
    let start = Int64(piece) * Int64(pieceLength) + Int64(offset)
    let total = Int64(length ?? (pieceSize(piece) - offset))
    return slices(spanOffset: start, length: total)
  }

  public func slices(spanOffset: Int64, length: Int64) -> [FileSlice] {
    guard length > 0, spanOffset < spanLength else { return [] }
    var result: [FileSlice] = []
    var position = spanOffset
    var remaining = min(length, spanLength - spanOffset)
    var index = fileIndex(containing: position)
    while remaining > 0, index < files.count {
      let file = files[index]
      if file.length == 0 { index += 1; continue }
      let within = position - file.offset
      let take = min(remaining, file.length - within)
      if take > 0 {
        result.append(FileSlice(fileIndex: index, fileOffset: within, length: Int(take), isPadding: file.isPadding))
        position += take
        remaining -= take
      }
      index += 1
    }
    return result
  }

  /// Index of the file containing the span offset (binary search, skipping empty files).
  public func fileIndex(containing spanOffset: Int64) -> Int {
    var low = 0
    var high = offsets.count - 1
    while low < high {
      let mid = (low + high + 1) / 2
      if offsets[mid] <= spanOffset { low = mid } else { high = mid - 1 }
    }
    // Several zero-length files can share an offset; move to the first non-empty one.
    while low > 0, offsets[low - 1] == offsets[low], files[low - 1].length > 0 { low -= 1 }
    while low < files.count - 1, files[low].length == 0 { low += 1 }
    return low
  }

  /// The pieces overlapping a file, or nil for empty files.
  public func pieceRange(ofFile index: Int) -> ClosedRange<Int>? {
    let file = files[index]
    guard file.length > 0 else { return nil }
    let first = Int(file.offset / Int64(pieceLength))
    let last = Int((file.endOffset - 1) / Int64(pieceLength))
    return first...last
  }

  /// The piece containing a byte offset within a file.
  public func piece(forFile index: Int, offset: Int64) -> Int {
    let spanOffset = files[index].offset + min(max(offset, 0), max(files[index].length - 1, 0))
    return Int(spanOffset / Int64(pieceLength))
  }
}
