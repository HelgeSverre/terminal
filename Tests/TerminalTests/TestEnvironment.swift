import Foundation
import Testing
@testable import TerminalApp
@testable import TerminalEngine
@testable import TerminalHost
@testable import TerminalUI

/// Where the tests find what the package built beside them.
enum TestEnvironment {
  /// The directory holding the built products, found from the test bundle.
  static let products = Bundle(for: Anchor.self).bundleURL.deletingLastPathComponent()
  /// Lives in the test bundle, so its bundle is the test bundle.
  private final class Anchor {}

  /// The repository checkout, for fixtures that live beside the sources.
  static let repository = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

  /// The launcher a session starts its child through.
  static let launcher = products.appendingPathComponent("TerminalLauncher").path

  /// A `/bin/sh -c` child in `/tmp`.
  static func shell(_ script: String) -> LaunchSpec {
    LaunchSpec(executable: "/bin/sh", arguments: ["/bin/sh", "-c", script], cwd: "/tmp", launcher: launcher)
  }

  /// Waits until `condition` holds or `seconds` pass, and returns whether it
  /// held. The wait suspends, so work queued on the main thread runs
  /// meanwhile: under `swift test` the main run loop cannot be spun from
  /// inside a test.
  ///
  /// Leave `seconds` out when the condition is expected to hold. The wait
  /// ends as soon as it does, so a long limit costs a passing test nothing,
  /// and a short one fails on a busy machine: much of what tests wait for
  /// runs on utility queues, which a loaded machine starves for seconds.
  /// Give `seconds` only to wait for something that must not happen.
  @MainActor static func wait(seconds: TimeInterval = 30, until condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition() && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    return condition()
  }

  /// Creates a unique temporary directory, passes its resolved URL to `body`,
  /// and removes it on exit.
  static func withTemporaryDirectory<T>(_ prefix: String, _ body: (URL) throws -> T) throws -> T {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
      .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    return try body(directory)
  }

  /// Creates a unique temporary directory, passes its resolved URL to `body`,
  /// and removes it on exit.
  static func withTemporaryDirectory<T>(
    _ prefix: String,
    isolation: isolated (any Actor)? = #isolation,
    _ body: (URL) async throws -> T
  ) async throws -> T {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
      .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    return try await body(directory)
  }
}

/// The sessions one test started, so it can close them and check that
/// their children were reaped.
@MainActor final class OwnedSessions {
  var sessions: [TerminalSession] = []

  @discardableResult
  func own(_ session: TerminalSession) -> TerminalSession {
    sessions.append(session)
    return session
  }

  func closeAll() { sessions.forEach { $0.close() } }

  func expectReaped(sourceLocation: SourceLocation = #_sourceLocation) async {
    closeAll()
    var unreaped = Set(sessions.indices)
    var inFlight = Set<Int>()
    var states: [Int: [String: Any]] = [:]
    let reaped = await TestEnvironment.wait {
      for index in unreaped where !inFlight.contains(index) {
        inFlight.insert(index)
        sessions[index].statistics { values in
          inFlight.remove(index)
          states[index] = values
          if values["child_reaped"] as? Bool == true { unreaped.remove(index) }
        }
      }
      return unreaped.isEmpty
    }
    #expect(
      reaped,
      "fixture children were not reaped: unreaped=\(unreaped.sorted()), states=\(states)",
      sourceLocation: sourceLocation)
  }
}

/// Defaults that live in memory. A real suite, even one removed again, leaves
/// a file in `~/Library/Preferences`: the preferences daemon writes an empty
/// one back some seconds after the test deletes it.
final class MemoryDefaults: UserDefaults {
  private var values: [String: Any] = [:]

  init() { super.init(suiteName: nil)! }

  override func object(forKey key: String) -> Any? { values[key] }
  override func set(_ value: Any?, forKey key: String) { values[key] = value }
  override func removeObject(forKey key: String) { values[key] = nil }
}
