#if DEBUG
import CloudStorage
import Foundation

/// A made-up cloud service in memory, for reviewing the interface and testing whole downloads.
actor SampleDrive: CloudDrive {
  static let account = CloudAccount(
    id: UUID(uuidString: "00000000-0000-0000-0000-00000000C10D")!, provider: .backblaze, name: "Backblaze B2",
    values: [.keyID: "SAMPLE-KEY-ID", .secretKey: "SAMPLE-SECRET", .bucket: "home-videos"])
  private var files: [String: Data] = [:]
  private var items: [CloudItem] = [
    CloudItem(path: "Films", isFolder: true), CloudItem(path: "Music", isFolder: true), CloudItem(path: "Linux Images", isFolder: true),
    CloudItem(path: "Sintel.mp4", isFolder: false, size: 129_241_752, modified: .now.addingTimeInterval(-90_000)),
    CloudItem(path: "Big Buck Bunny.mkv", isFolder: false, size: 276_134_947, modified: .now.addingTimeInterval(-600_000)),
    CloudItem(path: "Spring – Soundtrack.flac", isFolder: false, size: 48_312_004, modified: .now.addingTimeInterval(-3_000_000)),
    CloudItem(path: "readme.txt", isFolder: false, size: 1_204, modified: .now.addingTimeInterval(-9_000_000)),
    CloudItem(path: "Films/Open Movies", isFolder: true),
  ]

  func list(_ folder: String) async throws -> [CloudItem] {
    try await Task.sleep(for: .milliseconds(200))
    return items.filter { CloudPath.parent($0.path) == folder }
  }
  func createFolder(_ path: String) { items.append(CloudItem(path: path, isFolder: true)) }
  func delete(_ item: CloudItem) { items.removeAll { $0.path == item.path || $0.path.hasPrefix(item.path + "/") } }
  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data {
    guard let data = files[item.path] else { throw CloudError.notFound(item.name) }
    return data[Int(range.lowerBound)..<Int(range.upperBound)]
  }
  func write(to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void) -> any CloudWriter {
    Writer(drive: self, path: path)
  }
  private func save(_ data: Data, _ path: String) {
    files[path] = data
    items.removeAll { $0.path == path }
    items.append(CloudItem(path: path, isFolder: false, size: Int64(data.count), modified: .now))
    // For checking what arrived.
    let folder = FileManager.default.temporaryDirectory.appending(path: "Snapshots")
    try? "\(path) \(data.count) bytes\n".write(to: folder.appending(path: "cloud-\(CloudPath.name(path)).txt"), atomically: true, encoding: .utf8)
  }

  private actor Writer: CloudWriter {
    let start: Int64 = 0
    private let drive: SampleDrive
    private let path: String
    private var data = Data()
    init(drive: SampleDrive, path: String) {
      self.drive = drive
      self.path = path
    }
    func write(_ more: Data) { data += more }
    func finish() async { await drive.save(data, path) }
    func cancel() { data = Data() }
    func checkpoint() -> CloudCheckpoint? { nil }
  }
}

extension CloudStore {
  /// Adds the sample service without saving it.
  func showSample() {
    guard account(SampleDrive.account.id) == nil else { return }
    addSample(SampleDrive.account, SampleDrive())
  }
}
#endif
