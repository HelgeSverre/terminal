import Foundation
import Testing
@testable import TerminalApp
@testable import TerminalEngine
import TerminalInterop
@testable import TerminalHost
@testable import TerminalUI

/// Shared PTY session ownership, launch fixtures, and cleanup verification for
/// the `Session*Tests` suites.
@MainActor final class SessionTestHarness {
  private let owned = OwnedSessions()

  @discardableResult
  func own(_ session: TerminalSession) -> TerminalSession {
    owned.own(session)
  }

  func closeOwned() {
    owned.closeAll()
  }

  /// A new directory of its own for a child's receipts. The caller removes it.
  static func fixtureDirectory(_ name: String) -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false) }
    catch { Issue.record("could not create the \(name) fixture: \(error)") }
    return directory
  }

  /// A scenario closes its sessions at its own boundary and again here, so a
  /// failed assertion cannot strand a PTY; then every child must be reaped.
  func expectOwnedReaped(sourceLocation: SourceLocation = #_sourceLocation) async {
    await owned.expectReaped(sourceLocation: sourceLocation)
  }

  static func pause(_ seconds: TimeInterval) async {
    try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
  }

  static func spec(_ script: String) -> LaunchSpec { TestEnvironment.shell(script) }

  static func zshSpec(launcher: String, environment: [String: String] = [:]) -> LaunchSpec {
    LaunchSpec(
      executable: "/bin/zsh", arguments: ["/bin/zsh", "-l"], cwd: "/tmp",
      launcher: launcher, environment: environment)
  }

  /// The spawner finds the shell integration beside the launcher, at
  /// `../Resources/ShellIntegration`, as in the app bundle. The package's
  /// build products have no such layout, so this builds a minimal one from
  /// symlinks to the real launcher and the repository's integration scripts.
  static func integrationBundle() throws -> (root: URL, launcher: String) {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("terminal-integration-bundle-\(UUID().uuidString)", isDirectory: true)
    let macOS = root.appendingPathComponent("Contents/MacOS", isDirectory: true)
    let resources = root.appendingPathComponent("Contents/Resources", isDirectory: true)
    try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    let launcher = macOS.appendingPathComponent("TerminalLauncher")
    try FileManager.default.createSymbolicLink(atPath: launcher.path, withDestinationPath: TestEnvironment.launcher)
    try FileManager.default.createSymbolicLink(
      atPath: resources.appendingPathComponent("ShellIntegration").path,
      withDestinationPath: TestEnvironment.repository.appendingPathComponent("Sources/TerminalHost/Resources/ShellIntegration").path)
    return (root, launcher.path)
  }

  static func rubySpec(_ script: String, _ arguments: [String]) -> LaunchSpec {
    LaunchSpec(
      executable: "/usr/bin/ruby", arguments: ["/usr/bin/ruby", "-e", script] + arguments,
      cwd: "/tmp", launcher: TestEnvironment.launcher)
  }

  static func selectionRow(_ snapshot: TerminalSnapshot, containing marker: String) -> Int? {
    snapshot.rows.firstIndex { row in row.cells.map(\.text).joined().contains(marker) }
  }

  static let shiftPress = TerminalKeyEvent(
    text: "", logical: "", shifted: "", baseLayout: "", legacyText: "", key: 400,
    modifiers: 1, event: 0)

  static let commandPress = TerminalKeyEvent(
    text: "", logical: "", shifted: "", baseLayout: "", legacyText: "", key: 403,
    modifiers: 9, event: 0)
}
