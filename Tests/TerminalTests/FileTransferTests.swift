import Foundation
import Testing
@testable import TerminalHost

@Suite @MainActor struct FileTransferTests {
  private func packet(_ fields: String) -> Data { Data("\u{1b}]5113;\(fields)\u{1b}\\".utf8) }

  @Test func kittenOverLocalPTY() async throws {
    guard let executable = ProcessInfo.processInfo.environment["TERMINAL_TEST_KITTEN"] else { return }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = folder.appendingPathComponent("source.bin")
    let expected = Data((0..<8193).map { UInt8(truncatingIfNeeded: $0) })
    try expected.write(to: source)
    for direction in ["download", "upload"] {
      let target = folder.appendingPathComponent(direction + ".bin")
      let spec = LaunchSpec(executable: executable,
        arguments: [executable, "transfer", "--compress=never", "--direction=" + direction, source.path, target.path],
        cwd: folder.path, launcher: SessionTestHarness.spec("").launcher)
      let session = TerminalSession(launch: spec, startsAtFirstGrid: true)
      defer { session.close() }
      session.onFileTransfer = { offer, reply in reply(offer.direction == .open ? source : target) }
      session.resize(cols: 100, rows: 30, cellWidth: 9, cellHeight: 18)
      #expect(await TestEnvironment.wait(seconds: 12) { (try? Data(contentsOf: target)) == expected }, "\(direction)")
    }
  }

  @Test func approvedRoundTrip() async throws {
    let transport = RecordingTransport()
    let session = TerminalSession(transport: transport)
    defer { session.close() }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    session.onFileTransfer = { _, reply in reply(file) }
    try #require(await TestEnvironment.wait { transport.connection != nil })
    let connection = try #require(transport.connection)
    let start = packet("ac=send;id=a")
    connection.receive(Data(start.prefix(4)))
    connection.receive(Data(start.dropFirst(4)))
    try #require(await TestEnvironment.wait { transport.sent.contains("id=a;st=T0s=") })
    connection.receive(packet("ac=file;id=a;fid=1;n=L3g=;sz=4"))
    connection.receive(packet("ac=data;id=a;fid=1;d=AAE="))
    connection.receive(packet("ac=end_data;id=a;fid=1;d=Av8="))
    connection.receive(packet("ac=finish;id=a"))
    try #require(await TestEnvironment.wait { FileManager.default.fileExists(atPath: file.path) })
    #expect(try Data(contentsOf: file) == Data([0, 1, 2, 255]))
    connection.receive(packet("ac=receive;id=b;sz=1"))
    connection.receive(packet("ac=file;id=b;fid=2;n=L3g="))
    try #require(await TestEnvironment.wait { transport.sent.contains("id=b;st=T0s=;n=Lw==") })
    let name = Data(("/" + file.lastPathComponent).utf8).base64EncodedString()
    connection.receive(packet("ac=file;id=b;fid=3;n=\(name)"))
    #expect(await TestEnvironment.wait { transport.sent.contains("ac=end_data;id=b;fid=3;d=AAEC/w==") })
    connection.receive(packet("ac=finish;id=b"))
  }

  @Test func denialAndTraversal() async throws {
    #expect(!FileTransferState.validName("/file/../destination"))
    #expect(!FileTransferState.validID("x;id=y"))
    let transport = RecordingTransport()
    let session = TerminalSession(transport: transport)
    defer { session.close() }
    try #require(await TestEnvironment.wait { transport.connection != nil })
    transport.connection?.receive(packet("ac=send;id=reject"))
    #expect(await TestEnvironment.wait { transport.sent.contains("id=reject;st=RVBFUk0=") })
  }

  @Test func noOverwrite() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data([5]).write(to: file, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: file) }
    let state = FileTransferState(TerminalFileOffer(direction: .save, id: "s"))
    try state.approve(file)
    #expect(throws: (any Error).self) { try state.commit() }
    #expect(try Data(contentsOf: file) == Data([5]))
  }
}
