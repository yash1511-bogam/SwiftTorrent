import Foundation
import Testing
@testable import CloudStorage

/// Signs in to Rebex's public, read-only test server with FTP and SFTP. It needs the internet, so it only
/// runs when asked: CLOUD_TEST_PUBLIC=1 swift test --filter PublicServerTests
@Suite("Public test server", .enabled(if: ProcessInfo.processInfo.environment["CLOUD_TEST_PUBLIC"] != nil), .timeLimit(.minutes(2)))
struct PublicServerTests {
  private static let askpass = URL(filePath: #filePath).appending(path: "../../../../../App/Resources/ssh-askpass.sh").standardizedFileURL

  private static func account(_ provider: CloudProvider, _ changes: [CloudField: String] = [:]) -> CloudAccount {
    SFTPDrive.askpass = askpass
    let values: [CloudField: String] = [.host: "test.rebex.net", .username: "demo", .password: "password", .security: "explicitTLS"]
    return CloudAccount(provider: provider, name: "", values: values.merging(changes) { $1 })
  }

  static let connections: [CloudAccount] = [
    account(.sftp), account(.ftp), account(.ftp, [.security: "implicitTLS", .port: "990"]), account(.ftp, [.security: "none"]),
  ]

  @Test(arguments: connections) func looksAroundAndReads(_ account: CloudAccount) async throws {
    let drive = try account.makeDrive()
    let items = try await drive.list("")
    let file = try #require(items.first { $0.name == "readme.txt" })
    #expect(items.contains { $0.name == "pub" && $0.isFolder })
    let size = try #require(file.size)
    let whole = try await drive.read(file, range: 0..<size)
    #expect(whole.count == Int(size))
    #expect(try await drive.read(file, range: 10..<60) == whole[10..<60])
    #expect(try await drive.list("pub/example").count > 3)
    // Nothing can be saved there, and that's what it should say.
    await #expect(throws: CloudError.readOnly) { _ = try await drive.validate() }
    await #expect(throws: CloudError.notFound("nowhere")) { _ = try await drive.list("nowhere") }
    await drive.close()
  }

  @Test func rejectsWrongPasswords() async throws {
    for provider in [CloudProvider.sftp, .ftp] {
      let drive = try Self.account(provider, [.password: "wrong"]).makeDrive()
      await #expect(throws: CloudError.invalidCredentials) { _ = try await drive.list("") }
    }
  }

  @Test func noticesAnImpostor() async throws {
    let first = SFTPDrive(Self.account(.sftp))
    _ = try await first.list("")
    let key = try #require(await first.hostKey)
    await first.close()
    var account = Self.account(.sftp)
    account.hostKey = key
    let again = SFTPDrive(account)
    _ = try await again.list("")
    await again.close()
    // The same server with another key, as if someone took its place.
    let fields = key.split(separator: " ")
    account.hostKey = "\(fields[0]) \(fields[1]) " + (fields[2].contains("AAAAC3") ? "AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl" : String(fields[2].dropLast(8)) + "AAAAAAAA")
    await #expect(throws: CloudError.serverChanged) { _ = try await SFTPDrive(account).list("") }
  }

  @Test func explainsUnreachableServers() async throws {
    for provider in [CloudProvider.sftp, .ftp] {
      await #expect(throws: CloudError.hostNotFound("no-such-host.invalid")) {
        _ = try await Self.account(provider, [.host: "no-such-host.invalid"]).makeDrive().list("")
      }
      await #expect(throws: CloudError.refused("127.0.0.1")) {
        _ = try await Self.account(provider, [.host: "127.0.0.1", .port: "1"]).makeDrive().list("")
      }
    }
    // A key that needs its passphrase, which is only found out while it's opened.
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let make = Process()
    make.executableURL = URL(filePath: "/usr/bin/ssh-keygen")
    make.arguments = ["-q", "-t", "ed25519", "-N", "key phrase", "-f", folder.path]
    try make.run()
    make.waitUntilExit()
    defer { for name in [folder.path, folder.path + ".pub"] { try? FileManager.default.removeItem(atPath: name) } }
    let key = try String(contentsOf: folder, encoding: .utf8)
    for (phrase, expected) in [("key phrase", CloudError.refused("127.0.0.1")), ("wrong", .invalidPrivateKey)] {
      await #expect(throws: expected) {
        _ = try await Self.account(.sftp, [.host: "127.0.0.1", .port: "1", .privateKey: key, .password: phrase]).makeDrive().list("")
      }
    }
  }
}
