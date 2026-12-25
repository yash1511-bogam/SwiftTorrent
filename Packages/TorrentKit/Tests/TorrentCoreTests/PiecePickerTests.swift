import Foundation
import Testing
@testable import TorrentCore

@Suite("Piece picker")
struct PiecePickerTests {
  let blocksPerPiece = 4
  var pieceLength: Int { blocksPerPiece * PiecePicker.blockSize }

  func picker(pieces: Int = 8) -> PiecePicker {
    PiecePicker(pieceCount: pieces, pieceLength: pieceLength, lastPieceLength: pieceLength)
  }

  func full(_ count: Int = 8) -> Bitfield { Bitfield(count: count, allSet: true) }

  @Test func prefersRarestPiece() {
    var p = picker()
    var common = full()
    common[5] = false
    p.peerHas(common)
    p.peerHas(common)
    p.peerHas(full())  // piece 5 has availability 1, others 3
    let requests = p.nextRequests(for: 1, peerHas: full(), limit: 4)
    #expect(requests.allSatisfy { $0.piece == 5 })
    #expect(requests.count == 4)
  }

  @Test func sequentialModeIsInOrder() {
    var p = picker()
    p.mode = .sequential
    p.peerHas(full())
    let requests = p.nextRequests(for: 1, peerHas: full(), limit: 9)
    #expect(requests.map(\.piece) == [0, 0, 0, 0, 1, 1, 1, 1, 2])
  }

  @Test func respectsSkippedPieces() {
    var p = picker()
    p.mode = .sequential
    var priorities = [UInt8](repeating: 4, count: 8)
    priorities[0] = 0
    priorities[1] = 0
    p.setPriorities(priorities)
    let requests = p.nextRequests(for: 1, peerHas: full(), limit: 1)
    #expect(requests.first?.piece == 2)
  }

  @Test func highPriorityWins() {
    var p = picker()
    var priorities = [UInt8](repeating: 4, count: 8)
    priorities[6] = 7
    p.setPriorities(priorities)
    #expect(p.nextRequests(for: 1, peerHas: full(), limit: 1).first?.piece == 6)
  }

  @Test func deadlineWindowComesFirst() {
    var p = picker()
    p.mode = .rarestFirst
    p.deadlineWindow = 3..<5
    let requests = p.nextRequests(for: 1, peerHas: full(), limit: 8)
    #expect(requests.map(\.piece) == [3, 3, 3, 3, 4, 4, 4, 4])
  }

  @Test func completesPieceAndVerifies() {
    var p = picker()
    let requests = p.nextRequests(for: 1, peerHas: full(), limit: blocksPerPiece)
    var completed = false
    for request in requests {
      completed = p.received(request, from: 1).pieceComplete
    }
    #expect(completed)
    let piece = requests[0].piece
    p.markVerified(piece)
    #expect(p.have[piece])
    #expect(!p.piecesInProgress.contains(piece))
  }

  @Test func failedPieceReportsContributorsAndIsRetried() {
    var p = picker(pieces: 1)
    for request in p.nextRequests(for: 7, peerHas: full(1), limit: 10) {
      _ = p.received(request, from: 7)
    }
    #expect(p.markFailed(0) == [7])
    #expect(p.nextRequests(for: 8, peerHas: full(1), limit: 10).count == blocksPerPiece)
  }

  @Test func endGameDuplicatesOutstandingBlocks() {
    var p = picker(pieces: 1)
    let first = p.nextRequests(for: 1, peerHas: full(1), limit: 10)
    #expect(first.count == blocksPerPiece)
    let second = p.nextRequests(for: 2, peerHas: full(1), limit: 10)
    #expect(second.count == blocksPerPiece, "end-game should race the remaining blocks")
    let result = p.received(second[0], from: 2)
    #expect(result.cancelFrom == [1])
    #expect(p.received(first[0], from: 1).isDuplicate)
  }

  @Test func releasesRequestsOfDisconnectedPeer() {
    var p = picker(pieces: 1)
    _ = p.nextRequests(for: 1, peerHas: full(1), limit: 2)
    p.release(peer: 1)
    let retry = p.nextRequests(for: 2, peerHas: full(1), limit: 10)
    #expect(retry.count == blocksPerPiece)
    #expect(Set(retry.map(\.offset)).count == blocksPerPiece)
  }

  @Test func handlesShortLastPiece() {
    var p = PiecePicker(pieceCount: 2, pieceLength: pieceLength, lastPieceLength: 20_000)
    p.mode = .sequential
    let requests = p.nextRequests(for: 1, peerHas: full(2), limit: 10)
    let last = requests.filter { $0.piece == 1 }
    #expect(last.map(\.length) == [16_384, 20_000 - 16_384])
  }
}

@Suite("Bandwidth")
struct BandwidthTests {
  @Test func tokenBucketThrottles() async {
    let bucket = TokenBucket(rate: 200_000)
    let start = ContinuousClock.now
    for _ in 0..<10 { await bucket.acquire(40_000) }
    let elapsed = ContinuousClock.now - start
    // 400 KB at 200 KB/s with ~100 KB of burst allowance should take roughly 1.5 s.
    #expect(elapsed > .milliseconds(1_200))
    #expect(elapsed < .milliseconds(2_500))
  }

  @Test func unlimitedBucketNeverWaits() async {
    let bucket = TokenBucket(rate: nil)
    let start = ContinuousClock.now
    for _ in 0..<1000 { await bucket.acquire(1_000_000) }
    #expect(ContinuousClock.now - start < .milliseconds(200))
  }

  @Test func speedMeterAverages() {
    var meter = SpeedMeter()
    for second in 0..<5 { meter.record(1000, at: 100 + Double(second)) }
    let rate = meter.rate(at: 105.0)
    #expect(rate > 800 && rate < 1300)
  }
}
