import Foundation

/// BitTorrent v2 Merkle hashing (BEP 52).
///
/// Each file is split into 16 KiB blocks whose SHA-256 hashes form the leaves of a binary
/// tree. Leaves beyond the end of the file are 32 zero bytes. The `piece layers` field stores
/// the tree layer whose nodes each cover one piece.
public enum Merkle {
  public static let blockSize = 16 * 1024
  public static let zeroLeaf = Data(count: 32)

  public static func nextPowerOfTwo(_ n: Int) -> Int {
    guard n > 1 else { return 1 }
    return 1 << (Int.bitWidth - (n - 1).leadingZeroBitCount)
  }

  /// SHA-256 of each 16 KiB block of `data` (the last block may be shorter).
  public static func leafHashes(of data: Data) -> [Data] {
    guard !data.isEmpty else { return [] }
    var hashes: [Data] = []
    hashes.reserveCapacity((data.count + blockSize - 1) / blockSize)
    var offset = data.startIndex
    while offset < data.endIndex {
      let end = min(offset + blockSize, data.endIndex)
      hashes.append(Hashing.sha256(data[offset..<end]))
      offset = end
    }
    return hashes
  }

  /// Root of a tree built from `leaves`, padded with `padding` up to `width` leaves
  /// (`width` must be a power of two no smaller than `leaves.count`).
  public static func root(of leaves: [Data], width: Int, padding: Data = zeroLeaf) -> Data {
    precondition(width >= leaves.count && width & (width - 1) == 0)
    var layer = leaves
    var pad = padding
    var size = width
    if layer.isEmpty { layer = [pad] }
    while size > 1 {
      var next: [Data] = []
      next.reserveCapacity((layer.count + 1) / 2)
      var i = 0
      while i < layer.count {
        let left = layer[i]
        let right = i + 1 < layer.count ? layer[i + 1] : pad
        next.append(Hashing.sha256(left + right))
        i += 2
      }
      pad = Hashing.sha256(pad + pad)
      layer = next
      size /= 2
    }
    return layer[0]
  }

  /// The hash of a subtree with `leafCount` all-zero leaves.
  public static func zeroSubtreeHash(leafCount: Int) -> Data {
    var hash = zeroLeaf
    var size = leafCount
    while size > 1 {
      hash = Hashing.sha256(hash + hash)
      size /= 2
    }
    return hash
  }

  /// Validates a file's piece layer against its `pieces root`.
  public static func validate(pieceLayer: [Data], piecesRoot: Data, pieceLength: Int) -> Bool {
    let blocksPerPiece = pieceLength / blockSize
    let width = nextPowerOfTwo(pieceLayer.count)
    let padding = zeroSubtreeHash(leafCount: blocksPerPiece)
    return root(of: pieceLayer, width: width, padding: padding) == piecesRoot
  }
}

/// How to verify one piece of a v2 torrent: the expected subtree root and the number of
/// leaves the subtree spans.
public struct V2PieceCheck: Sendable, Hashable {
  public var expected: Data
  public var leafCount: Int

  public func verify(_ pieceData: Data) -> Bool {
    let leaves = Merkle.leafHashes(of: pieceData)
    guard leaves.count <= leafCount else { return false }
    return Merkle.root(of: leaves, width: leafCount) == expected
  }
}
