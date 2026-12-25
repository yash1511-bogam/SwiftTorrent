import Foundation
import Testing
@testable import TorrentEngine

/// The speed schedule reports when it takes effect, so the app can show it.
@Suite("Speed schedule", .timeLimit(.minutes(1)))
struct ScheduleTests {
  private let allDay = SpeedSchedule(start: 0, end: 24 * 60, days: Set(1...7))
  private let never = SpeedSchedule(start: 0, end: 24 * 60, days: [])

  private func waitForSchedule(_ session: TorrentSession, active: Bool) async -> Bool {
    for await update in await session.updates()
    where update.statistics.isScheduleActive == active && update.statistics.alternativeSpeedsActive == active {
      return true
    }
    return false
  }

  @Test func turnsAlternativeSpeedsOnAndOff() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "SwiftTorrentSchedule-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    var configuration = SessionConfiguration(downloadDirectory: root)
    configuration.listenPort = UInt16.random(in: 40000...60000)
    configuration.dhtEnabled = false
    configuration.lpdEnabled = false
    configuration.schedule = allDay
    let session = TorrentSession(configuration: configuration, databaseURL: root.appending(path: "library.sqlite"))
    await session.start()

    #expect(await waitForSchedule(session, active: true))

    // Editing the schedule applies right away rather than at the next periodic check.
    configuration.alternativeSpeedsEnabled = true
    configuration.schedule = never
    await session.updateConfiguration(configuration)
    #expect(await waitForSchedule(session, active: false))

    // Turning the schedule off and on again starts it afresh.
    configuration.alternativeSpeedsEnabled = false
    configuration.schedule = nil
    await session.updateConfiguration(configuration)
    configuration.schedule = allDay
    await session.updateConfiguration(configuration)
    #expect(await waitForSchedule(session, active: true))
    await session.shutdown()
  }
}
