import AppKit
import Darwin
import Foundation
import Testing
@testable import TerminalApp
import TerminalHost

/// The keeper holds descriptors for an app that is being replaced, and the
/// app's own rules decide where a handoff may be left and claimed.
@Suite(.serialized) struct SessionKeeperTests {
  private static let app = TestEnvironment.products.appendingPathComponent("TerminalApp").path
  private func socketPath() -> String {
    (NSTemporaryDirectory() as NSString).appendingPathComponent("hk-\(UUID().uuidString.prefix(8)).sock")
  }
  private func pipeEnds() throws -> (read: Int32, write: Int32) {
    var ends: [Int32] = [0, 0]
    try #require(pipe(&ends) == 0)
    return (ends[0], ends[1])
  }
  private func readable(_ descriptor: Int32, within milliseconds: Int32) -> Bool {
    var waiting = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
    return poll(&waiting, 1, milliseconds) > 0
  }

  @Test func aKeeperHoldsDescriptorsUntilTheyAreClaimed() throws {
    try #require(FileManager.default.isExecutableFile(atPath: Self.app))
    let first = try pipeEnds(), second = try pipeEnds()
    defer { close(first.read); close(second.read) }
    let path = socketPath()
    let keeper = try #require(SessionKeeper.start(executable: Self.app, socketPath: path, seconds: 30,
                                                  descriptors: [first.write, second.write]))
    // This process lets go; only the keeper keeps the pipes open.
    close(first.write); close(second.write)
    #expect(!readable(first.read, within: 200), "a held pipe has not ended")
    let claimed = try #require(SessionKeeper.claim(socketPath: path, count: 2))
    defer { claimed.forEach { close($0) } }
    #expect(claimed.count == 2)
    // The claimed descriptors are the same pipes, in order.
    for (descriptor, end, byte) in [(claimed[0], first.read, UInt8(65)), (claimed[1], second.read, UInt8(66))] {
      var out = byte, back: UInt8 = 0
      #expect(write(descriptor, &out, 1) == 1 && read(end, &back, 1) == 1 && back == byte)
    }
    var status: Int32 = 0
    #expect(waitpid(keeper, &status, 0) == keeper && status == 0, "the keeper leaves once acknowledged")
    #expect(!FileManager.default.fileExists(atPath: path))
    #expect(SessionKeeper.claim(socketPath: path, count: 2) == nil)
  }

  @Test func aKeeperToldToEndLetsGoAndRemovesItsSocket() throws {
    try #require(FileManager.default.isExecutableFile(atPath: Self.app))
    let ends = try pipeEnds()
    defer { close(ends.read) }
    let path = socketPath()
    let keeper = try #require(SessionKeeper.start(executable: Self.app, socketPath: path, seconds: 30,
                                                  descriptors: [ends.write]))
    close(ends.write)
    #expect(FileManager.default.fileExists(atPath: path))
    #expect(!readable(ends.read, within: 200), "finding out that the keeper listens takes nothing from it")
    kill(keeper, SIGTERM)
    var status: Int32 = 0
    #expect(waitpid(keeper, &status, 0) == keeper)
    #expect(readable(ends.read, within: 1000), "the pipe ends with the keeper")
    #expect(!FileManager.default.fileExists(atPath: path))
  }

  @Test func anUnclaimedKeeperLetsItsDescriptorsGo() throws {
    try #require(FileManager.default.isExecutableFile(atPath: Self.app))
    let ends = try pipeEnds()
    defer { close(ends.read) }
    let keeper = try #require(SessionKeeper.start(executable: Self.app, socketPath: socketPath(), seconds: 1,
                                                  descriptors: [ends.write]))
    close(ends.write)
    // End of file on the pipe is what a hung-up program would see.
    #expect(readable(ends.read, within: 5000))
    var byte: UInt8 = 0
    #expect(read(ends.read, &byte, 1) == 0)
    var status: Int32 = 0
    #expect(waitpid(keeper, &status, 0) == keeper)
  }

  @Test(arguments: [true, false])
  func quitKeeperDiscardsOrExpiresWithoutTransferringDescriptors(discard: Bool) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("quit-\(UUID().uuidString)")
    defer {
      try? FileManager.default.removeItem(at: directory)
      try? FileManager.default.removeItem(at: directory.appendingPathExtension("lock"))
    }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    // This child ignores SIGHUP, so the keeper must finish closing it.
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sh")
    child.arguments = ["-c", "trap '' HUP; printf ready; exec /bin/sleep 30"]
    let output = Pipe()
    child.standardOutput = output
    try child.run()
    defer {
      if child.isRunning { kill(child.processIdentifier, SIGKILL) }
      child.waitUntilExit()
    }
    let ready = try output.fileHandleForReading.read(upToCount: 5)
    #expect(ready == Data("ready".utf8))
    let started = try #require(ProcessIdentity.start(of: child.processIdentifier))
    let ends = try pipeEnds()
    defer { close(ends.read) }
    let path = socketPath()
    let keeper = SessionKeeper.start(executable: Self.app, socketPath: path,
      seconds: discard ? 15 : 2, descriptors: [ends.write], quitDirectory: directory)
    close(ends.write)
    let pid = try #require(keeper)
    defer { var status: Int32 = 0; waitpid(pid, &status, 0) }
    let id = PaneID()
    let layout = SessionLayout(appBuild: "1", windows: [WindowLayout(
      id: UUID(), frame: CGRect(x: 0, y: 0, width: 800, height: 600), root: .pane(id), activePane: id,
      panes: [PaneState(id: id, directory: "/tmp", title: "")], tabGroup: UUID(), tabIndex: 0,
      selectedTab: true, zoomed: false, fullScreen: false)], keyWindow: nil)
    let pane = HandoffManifest.Pane(id: id, index: 0, pid: child.processIdentifier, started: started,
      columns: 80, rows: 24, executable: "/bin/sleep", arguments: [], cwd: "/tmp", environment: [:])
    let manifest = HandoffManifest(appBuild: "1", socket: path, descriptorCount: 1, layout: layout, panes: [pane])
    try JSONEncoder().encode(manifest).write(to: directory.appendingPathComponent("manifest.json"))
    #expect(QuitHandoff.discover(directory: directory) == path)
    #expect(!readable(ends.read, within: 100), "discovery leaves the descriptor with the keeper")
    if discard { #expect(QuitHandoff.discard(directory: directory, socket: path)) }
    #expect(readable(ends.read, within: 5_000))
    child.waitUntilExit()
    #expect(!FileManager.default.fileExists(atPath: directory.path))
    #expect(QuitHandoff.claim(directory: directory, socket: path) == nil)
  }

  @Test func aKeeperNeedsAUsableSocketPathAndSomethingToHold() throws {
    let ends = try pipeEnds()
    defer { close(ends.read); close(ends.write) }
    let long = "/tmp/" + String(repeating: "x", count: 120) + ".sock"
    #expect(SessionKeeper.start(executable: Self.app, socketPath: long, seconds: 5, descriptors: [ends.write]) == nil)
    #expect(SessionKeeper.start(executable: Self.app, socketPath: socketPath(), seconds: 5, descriptors: []) == nil)
    #expect(SessionKeeper.claim(socketPath: socketPath(), count: 1) == nil)
  }

  @Test func handoffDirectoryFollowsThePreference() {
    let home = URL(fileURLWithPath: "/Users/someone")
    let installed = URL(fileURLWithPath: "/Applications/Helge Terminal.app")
    let built = URL(fileURLWithPath: "/Users/someone/code/terminal/dist/Terminal.app")
    func directory(_ arguments: [String], _ bundle: URL, enabled: Bool) -> String? {
      SessionHandoffLocation.directory(arguments: arguments, bundle: bundle, home: home, enabled: enabled)?.path
    }
    #expect(directory(["Terminal"], installed, enabled: false) == nil)
    #expect(directory(["Terminal"], installed, enabled: true)
      == "/Users/someone/Library/Application Support/no.helgesverre.terminal/Handoff")
    #expect(directory(["Terminal"], built, enabled: true) == nil, "a development build never shares the installed handoff")
    #expect(directory(["Terminal", "--handoff-directory", "/tmp/h"], built, enabled: false) == "/tmp/h")
    #expect(directory(["Terminal", "--handoff-directory"], built, enabled: true) == nil)
    #expect(directory(["Terminal", "--execute", "x", "--handoff-directory", "/tmp/h"], built, enabled: false) == nil)
  }

  @Test func aManifestWithoutAKeeperIsDiscarded() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-\(UUID().uuidString)")
    #expect(SessionHandoffCoordinator.claim(directory: directory) == nil)
    #expect(SessionHandoffCoordinator.claim(directory: nil) == nil)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let id = PaneID()
    let layout = SessionLayout(appBuild: "1", windows: [WindowLayout(
      id: UUID(), frame: CGRect(x: 0, y: 0, width: 800, height: 600), root: .pane(id), activePane: id,
      panes: [PaneState(id: id, directory: "/tmp", title: "")], tabGroup: UUID(), tabIndex: 0,
      selectedTab: true, zoomed: false, fullScreen: false)], keyWindow: nil)
    let manifest = HandoffManifest(appBuild: "1", socket: socketPath(), descriptorCount: 1, layout: layout, panes: [])
    try JSONEncoder().encode(manifest).write(to: directory.appendingPathComponent("manifest.json"))
    #expect(SessionHandoffCoordinator.claim(directory: directory) == nil, "nothing holds the PTYs any more")
    #expect(!FileManager.default.fileExists(atPath: directory.path), "a handoff is claimed once")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data("not a manifest".utf8).write(to: directory.appendingPathComponent("manifest.json"))
    #expect(SessionHandoffCoordinator.claim(directory: directory) == nil)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
  }

  /// Helper that writes a valid quit manifest for `socket` and a single pane.
  private func writeQuitManifest(in directory: URL, socket: String, pid: Int32, started: UInt64) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let id = PaneID()
    let layout = SessionLayout(appBuild: "1", windows: [WindowLayout(
      id: UUID(), frame: CGRect(x: 0, y: 0, width: 800, height: 600), root: .pane(id), activePane: id,
      panes: [PaneState(id: id, directory: "/tmp", title: "")], tabGroup: UUID(), tabIndex: 0,
      selectedTab: true, zoomed: false, fullScreen: false)], keyWindow: nil)
    let pane = HandoffManifest.Pane(id: id, index: 0, pid: pid, started: started,
      columns: 80, rows: 24, executable: "/bin/sleep", arguments: [], cwd: "/tmp", environment: [:])
    let manifest = HandoffManifest(appBuild: "1", socket: socket, descriptorCount: 1, layout: layout, panes: [pane])
    try JSONEncoder().encode(manifest).write(to: directory.appendingPathComponent("manifest.json"))
  }

  @Test @MainActor func aKilledKeeperLeavesNoStaleSocketBlockingDiscoveryOrHandoff() async throws {
    try #require(FileManager.default.isExecutableFile(atPath: Self.app))
    _ = NSApplication.shared
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("quit-killed-\(UUID().uuidString)")
    defer {
      try? FileManager.default.removeItem(at: directory)
      try? FileManager.default.removeItem(at: directory.appendingPathExtension("lock"))
    }

    // 1. Kill a keeper with SIGKILL so its socket stays behind, then verify discover cleans up.
    let firstEnds = try pipeEnds()
    defer { close(firstEnds.read) }
    let firstSocket = socketPath()
    defer { unlink(firstSocket) }
    let firstKeeper = try #require(SessionKeeper.start(executable: Self.app, socketPath: firstSocket,
      seconds: 30, descriptors: [firstEnds.write], quitDirectory: directory))
    close(firstEnds.write)
    try writeQuitManifest(in: directory, socket: firstSocket, pid: getpid(), started: 1)
    kill(firstKeeper, SIGKILL)
    var status: Int32 = 0
    #expect(waitpid(firstKeeper, &status, 0) == firstKeeper)
    #expect(FileManager.default.fileExists(atPath: firstSocket), "SIGKILL leaves the socket file behind")
    #expect(QuitHandoff.discover(directory: directory) == nil)
    #expect(!FileManager.default.fileExists(atPath: firstSocket), "discover removes a stale socket")
    #expect(!FileManager.default.fileExists(atPath: directory.path), "discover removes a stale manifest")

    // 2. Kill another keeper with SIGKILL (even with a live pid in its manifest),
    // then hand off a real window into the same directory.
    let secondEnds = try pipeEnds()
    defer { close(secondEnds.read) }
    let staleSocket = socketPath()
    defer { unlink(staleSocket) }
    let secondKeeper = try #require(SessionKeeper.start(executable: Self.app, socketPath: staleSocket,
      seconds: 30, descriptors: [secondEnds.write], quitDirectory: directory))
    close(secondEnds.write)
    let dummy = Process()
    dummy.executableURL = URL(fileURLWithPath: "/bin/sleep")
    dummy.arguments = ["30"]
    try dummy.run()
    defer {
      if dummy.isRunning { kill(dummy.processIdentifier, SIGKILL) }
      dummy.waitUntilExit()
    }
    let dummyStart = try #require(ProcessIdentity.start(of: dummy.processIdentifier))
    try writeQuitManifest(in: directory, socket: staleSocket, pid: dummy.processIdentifier, started: dummyStart)
    kill(secondKeeper, SIGKILL)
    #expect(waitpid(secondKeeper, &status, 0) == secondKeeper)
    #expect(FileManager.default.fileExists(atPath: staleSocket), "SIGKILL leaves the stale socket behind")

    let window = TerminalWindow(launch: TestEnvironment.shell("printf READY; exec /bin/sleep 30"))
    defer { window.panes.forEach { $0.session.close() } }
    let pane = try #require(window.panes.first)
    var sawReady = false
    pane.session.onSnapshot = { snapshot in
      if snapshot.rows.flatMap(\.cells).map(\.text).joined().contains("READY") { sawReady = true }
    }
    try #require(await TestEnvironment.wait { sawReady })

    var outcome: SessionHandoffCoordinator.Outcome?
    QuitHandoff.handOff(windows: [window], directory: directory, seconds: 15, executable: Self.app) {
      outcome = $0
    }
    try #require(await TestEnvironment.wait { outcome != nil })
    #expect(outcome == .handedOff, "handOff must recover from a killed keeper's stale socket")
    #expect(!FileManager.default.fileExists(atPath: staleSocket), "the stale socket is removed before handOff")
    let freshSocket = try #require(QuitHandoff.discover(directory: directory))
    #expect(freshSocket != staleSocket)
    #expect(QuitHandoff.discard(directory: directory, socket: freshSocket))
    #expect(!FileManager.default.fileExists(atPath: directory.path))
  }

  @Test @MainActor func aSlowLiveKeeperIsPreservedAcrossDiscoverDiscardAndHandOff() async throws {
    try #require(FileManager.default.isExecutableFile(atPath: Self.app))
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("quit-slow-\(UUID().uuidString)")
    defer {
      try? FileManager.default.removeItem(at: directory)
      try? FileManager.default.removeItem(at: directory.appendingPathExtension("lock"))
    }
    let ends = try pipeEnds()
    defer { close(ends.read) }
    let path = socketPath()
    defer { unlink(path) }
    let keeper = try #require(SessionKeeper.start(executable: Self.app, socketPath: path,
      seconds: 30, descriptors: [ends.write], quitDirectory: directory))
    close(ends.write)
    defer {
      kill(keeper, SIGCONT)
      kill(keeper, SIGTERM)
      var status: Int32 = 0
      waitpid(keeper, &status, 0)
    }
    let dummy = Process()
    dummy.executableURL = URL(fileURLWithPath: "/bin/sleep")
    dummy.arguments = ["30"]
    try dummy.run()
    defer {
      if dummy.isRunning { kill(dummy.processIdentifier, SIGKILL) }
      dummy.waitUntilExit()
    }
    let dummyStart = try #require(ProcessIdentity.start(of: dummy.processIdentifier))
    try writeQuitManifest(in: directory, socket: path, pid: dummy.processIdentifier, started: dummyStart)
    #expect(QuitHandoff.discover(directory: directory) == path)

    // Pause the live keeper so connecting succeeds but it cannot answer in time.
    kill(keeper, SIGSTOP)
    #expect(QuitHandoff.discover(directory: directory) == nil)
    #expect(FileManager.default.fileExists(atPath: path), "a slow keeper's socket must be preserved")
    #expect(FileManager.default.fileExists(atPath: directory.path), "a slow keeper's manifest must be preserved")

    var outcome: SessionHandoffCoordinator.Outcome?
    QuitHandoff.handOff(windows: [], directory: directory, seconds: 15, executable: Self.app) {
      outcome = $0
    }
    try #require(await TestEnvironment.wait { outcome != nil })
    #expect(outcome == .unchanged)
    #expect(FileManager.default.fileExists(atPath: path))
    #expect(FileManager.default.fileExists(atPath: directory.path))

    // Once resumed, the keeper answers probes again.
    kill(keeper, SIGCONT)
    #expect(QuitHandoff.discover(directory: directory) == path)

    // A discard sent while the keeper is paused also returns false and preserves state
    // until the keeper actually answers.
    kill(keeper, SIGSTOP)
    #expect(!QuitHandoff.discard(directory: directory, socket: path))
    #expect(FileManager.default.fileExists(atPath: path))
    #expect(FileManager.default.fileExists(atPath: directory.path))
    kill(keeper, SIGCONT)
    // Wait for the resumed keeper to process the queued discard and remove the manifest.
    #expect(await TestEnvironment.wait { !FileManager.default.fileExists(atPath: directory.path) })
  }
}
