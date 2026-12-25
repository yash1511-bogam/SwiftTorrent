import Foundation
import Testing

@testable import TorrentEngine

@Suite("Active transfers")
struct ActiveTransfersTests {
  private func transfer(
    _ activity: TorrentActivity, size: Int64 = 1_000, progress: Double = 0, ratio: Double = 0, limit: Double? = nil,
    up: Double = 0, name: String = UUID().uuidString
  ) -> TorrentSnapshot {
    var snapshot = TorrentSnapshot.samples[0]
    snapshot.id = TorrentID(rawValue: name)
    snapshot.name = name
    snapshot.activity = activity
    snapshot.hasMetadata = activity != .fetchingMetadata
    snapshot.wantedSize = size
    snapshot.completedSize = Int64(Double(size) * progress)
    snapshot.progress = progress
    snapshot.ratio = ratio
    snapshot.ratioLimit = limit
    snapshot.uploadRate = up
    return snapshot
  }

  @Test func downloadsCombineBySize() {
    let active = ActiveTransfers([
      transfer(.downloading, size: 3_000, progress: 1.0 / 3), transfer(.downloading, size: 1_000, progress: 1),
      transfer(.paused, size: 9_000, progress: 0),
    ])
    #expect(active.items.count == 2)
    #expect(abs((active.progress ?? 0) - 0.5) < 0.001)
  }

  @Test func unknownSizesHaveNoProgressUntilOneIsKnown() {
    #expect(ActiveTransfers([transfer(.fetchingMetadata)]).progress == nil)
    let mixed = ActiveTransfers([transfer(.fetchingMetadata), transfer(.downloading, progress: 0.25)])
    #expect(mixed.items.count == 2)
    #expect(mixed.progress == 0.25)
  }

  @Test func uploadsFillTowardTheSeedingGoal() {
    let noGoal = ActiveTransfers([transfer(.seeding, progress: 1, ratio: 0.4, up: 5_000)])
    #expect(noGoal.progress == 0.4)
    let goal = ActiveTransfers([transfer(.seeding, progress: 1, ratio: 0.5, limit: 2, up: 5_000)])
    #expect(goal.progress == 0.25)
    #expect(ActiveTransfers([transfer(.seeding, progress: 1, ratio: 3, up: 5_000)]).progress == 1)
  }

  @Test func downloadsTakePrecedenceOverUploads() {
    let active = ActiveTransfers([
      transfer(.seeding, progress: 1, ratio: 0.9, up: 5_000, name: "up"), transfer(.downloading, progress: 0.2, name: "down"),
    ])
    #expect(active.items.map(\.name) == ["down", "up"])
    #expect(active.isDownloading)
    #expect(active.progress == 0.2)
  }

  @Test func idleSeedsOnlyCountWhenTheyUploadedRecently() {
    let seed = transfer(.seeding, progress: 1, ratio: 0.3, up: 0)
    #expect(ActiveTransfers([seed]).isEmpty)
    #expect(ActiveTransfers([seed], recentUploads: [seed.id]).progress == 0.3)
    let paused = transfer(.paused, progress: 1, ratio: 0.3)
    #expect(ActiveTransfers([paused], recentUploads: [paused.id]).isEmpty)
  }

  @Test func otherDownloadsJoinTheTotal() {
    let video = ActiveTransfers.Item(id: "v", name: "Video", direction: .download, progress: 0.5, rate: 100, goal: 1_000)
    let active = ActiveTransfers(
      [transfer(.downloading, size: 3_000, progress: 0.1), transfer(.seeding, progress: 1, up: 5_000)], others: [video])
    #expect(active.items.map(\.direction) == [.download, .download, .upload])
    #expect(abs((active.progress ?? 0) - 0.2) < 0.001)
    let alone = ActiveTransfers([], others: [video])
    #expect(alone.progress == 0.5 && alone.eta == 5 && alone.downloadRate == 100)
    let unknown = ActiveTransfers.Item(id: "u", name: "Live", direction: .download, progress: nil, rate: 0, goal: 0)
    #expect(ActiveTransfers([], others: [unknown]).progress == nil)
  }
}
