import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import CloudStorage

/// Runs every driver from start to end. The web services are simulated in the test. SFTP talks to the
/// server program that comes with macOS, through a pipe instead of a network.
@Suite("Cloud drives", .serialized, .timeLimit(.minutes(2)))
struct DriveTests {
  enum Kind: String, CaseIterable, Sendable { case s3, azure, box, oneDrive, sftp }

  private static let root = FileManager.default.temporaryDirectory.appending(path: "sftp-\(UUID().uuidString)")
  private static let s3 = SimulatedS3()
  private static let ready: Void = {
    SimulatedServices.add(s3, at: "s3.test")
    SimulatedServices.add(SimulatedAzure(), at: "azure.test")
    SimulatedServices.add(SimulatedBox(), at: "box.test")
    SimulatedServices.add(SimulatedOneDrive(), at: "onedrive.test")
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }()

  private static func drive(_ kind: Kind, isWrong: Bool = false, bucket: String? = nil) -> any CloudDrive {
    _ = ready
    let secret = isWrong ? "d3Jvbmc=" : nil
    let app: [CloudField: String] = [.clientID: "client", .clientSecret: secret ?? "good+/= &"]
    switch kind {
    case .s3:
      return S3Drive(
        CloudAccount(provider: .s3, name: "", values: [.keyID: "key", .secretKey: secret ?? "good"]), bucket: bucket ?? "films",
        endpoint: EndpointFinder(host: "s3.test", region: "auto"), partSize: 5 * 1_048_576)
    case .azure:
      return AzureDrive(
        CloudAccount(provider: .azure, name: "", values: [.accountName: "films", .secretKey: secret ?? SimulatedAzure.key, .bucket: bucket ?? "container"]),
        endpoint: "https://azure.test", partSize: 1_048_576)
    case .box:
      return BoxDrive(
        CloudAccount(provider: .box, name: "", values: app.merging([.enterpriseID: "42"]) { $1 }),
        address: .init(api: "https://box.test", upload: "https://box.test"))
    case .oneDrive:
      return OneDriveDrive(
        CloudAccount(provider: .oneDrive, name: "", values: app.merging([.tenantID: "tenant", .userEmail: "me@example.com"]) { $1 }),
        address: .init(login: "https://onedrive.test", graph: "https://onedrive.test"))
    case .sftp:
      return SFTPDrive(CloudAccount(provider: .sftp, name: "")) { _ in
        try .direct(URL(filePath: "/usr/libexec/sftp-server"), ["-d", root.path])
      }
    }
  }

  private static func random(_ count: Int) -> Data {
    var generator = SystemRandomNumberGenerator()
    var data = Data(capacity: count + 8)
    while data.count < count { Swift.withUnsafeBytes(of: generator.next()) { data.append(contentsOf: $0) } }
    return data.prefix(count)
  }

  private static func download(_ drive: any CloudDrive, _ item: CloudItem) async throws -> Data {
    var data = Data()
    while let size = item.size, Int64(data.count) < size {
      let part = try await drive.read(item, range: Int64(data.count)..<min(Int64(data.count) + 3_000_000, size))
      try #require(!part.isEmpty)
      data += part
    }
    return data
  }

  @Test(arguments: Kind.allCases) func worksFromStartToEnd(_ kind: Kind) async throws {
    let drive = Self.drive(kind)
    #expect(try await drive.validate())
    #expect(try await drive.list("").isEmpty)

    // Folders, and names that need escaping everywhere.
    let folder = "Films & Séries/100% #1 + \"it's\" 🎬"
    try await drive.createFolder(folder)
    #expect(try await drive.list("").map(\.path) == ["Films & Séries"])
    let inside = try await drive.list("Films & Séries")
    #expect(inside.map { $0.path.precomposedStringWithCanonicalMapping } == [folder] && inside[0].isFolder)

    // An empty file, a small one, and one in several parts, written in uneven pieces while the network has hiccups.
    let sizes = ["empty.txt": 0, "small one.bin": 12_345, "large+big=100%.bin": 23_000_001]
    var contents: [String: Data] = [:]
    for (name, size) in sizes {
      let data = Self.random(size)
      contents[name] = data
      let counter = Counter()
      let writer = try await drive.write(to: folder + "/" + name, size: Int64(size), resuming: nil) { counter.set($0) }
      if size > 1_000_000 { SimulatedServices.hiccups.withLock { $0 = 2 } }
      var rest = data[...]
      while !rest.isEmpty {
        let piece = Data(rest.prefix(Int.random(in: 1...900_000)))
        rest = rest.dropFirst(piece.count)
        try await writer.write(piece)
      }
      try await writer.finish()
      if size > 0 { #expect(counter.value == Int64(size)) }
    }
    let items = try await drive.list(folder)
    #expect(Set(items.map(\.name)) == Set(sizes.keys))
    for item in items {
      #expect(!item.isFolder && item.size == Int64(sizes[item.name] ?? -1) && item.modified != nil)
      #expect(try await Self.download(drive, item) == contents[item.name])
    }
    let large = try #require(items.first { $0.size ?? 0 > 1_000_000 }), original = try #require(contents[large.name])
    for start in [0, 4_999_999, 22_999_990] {
      let end = min(start + 70_000, 23_000_001)
      #expect(try await drive.read(large, range: Int64(start)..<Int64(end)) == original[start..<end])
    }

    try await drive.delete(large)
    #expect(try await drive.list(folder).count == 2)
    try await drive.delete(try #require(try await drive.list("").first))
    #expect(try await drive.list("").isEmpty)
    await drive.close()
  }

  /// Box is left out: it needs the checksum of the whole file, so it starts again.
  @Test(arguments: Kind.allCases.filter { $0 != .box }) func continuesAfterAnInterruption(_ kind: Kind) async throws {
    let data = Self.random(31_000_003), size = Int64(data.count)
    let first = Self.drive(kind)
    let writer = try await first.write(to: "again/file.bin", size: size, resuming: nil) { _ in }
    try await writer.write(data.prefix(24_000_000))
    try await Task.sleep(for: .seconds(1))
    let saved = try JSONEncoder().encode(try #require(await writer.checkpoint()))
    await first.close()  // As if the app quit: neither finished nor cancelled.

    let second = Self.drive(kind)
    let next = try await second.write(to: "again/file.bin", size: size, resuming: try JSONDecoder().decode(CloudCheckpoint.self, from: saved)) { _ in }
    let start = await next.start
    #expect(start > 0 && start <= 24_000_000)
    try await next.write(Data(data.dropFirst(Int(start))))
    try await next.finish()
    let item = try #require(try await second.list("again").first)
    #expect(try await Self.download(second, item) == data)
    try await second.delete(CloudItem(path: "again", isFolder: true))
    await second.close()
  }

  @Test(arguments: Kind.allCases) func leavesNothingBehindWhenCancelled(_ kind: Kind) async throws {
    let drive = Self.drive(kind)
    let writer = try await drive.write(to: "gone/file.bin", size: 40_000_000, resuming: nil) { _ in }
    try await writer.write(Self.random(16_000_000))
    await writer.cancel()
    #expect((try? await drive.list("gone").isEmpty) ?? true)
    if kind == .s3 { #expect(Self.s3.unfinishedUploads == 0) }
    for item in try await drive.list("") { try await drive.delete(item) }
    await drive.close()
  }

  @Test(arguments: Kind.allCases) func explainsProblems(_ kind: Kind) async throws {
    if kind != .sftp {
      await #expect(throws: CloudError.invalidCredentials) { _ = try await Self.drive(kind, isWrong: true).validate() }
    }
    if kind == .s3 || kind == .azure {
      await #expect(throws: CloudError.bucketNotFound("nowhere")) { _ = try await Self.drive(kind, bucket: "nowhere").list("") }
    }
    // S3 says that something is deleted even if it never existed.
    if kind != .s3 {
      await #expect(throws: CloudError.notFound("nothing.bin")) { try await Self.drive(kind).delete(CloudItem(path: "nothing.bin", isFolder: false)) }
    }
  }

  /// Without knowing the size, Box and OneDrive only take what fits in one go.
  @Test func acceptsFilesOfUnknownSize() async throws {
    for kind in Kind.allCases {
      let drive = Self.drive(kind), data = Self.random(17_000_000)
      let writer = try await drive.write(to: "unknown.bin", size: nil, resuming: nil) { _ in }
      try await writer.write(data)
      try await writer.finish()
      let item = try #require(try await drive.list("").first { $0.name == "unknown.bin" })
      #expect(try await Self.download(drive, item) == data)
      try await drive.delete(item)
      await drive.close()
    }
    let writer = try await Self.drive(.box).write(to: "too large.bin", size: nil, resuming: nil) { _ in }
    await #expect(throws: CloudError.sizeUnknown) {
      try await writer.write(Data(count: 60_000_000))
      try await writer.finish()
    }
  }
}

private final class Counter: Sendable {
  private let largest = Mutex<Int64>(0)
  var value: Int64 { largest.withLock { $0 } }
  func set(_ new: Int64) { largest.withLock { $0 = max($0, new) } }
}
