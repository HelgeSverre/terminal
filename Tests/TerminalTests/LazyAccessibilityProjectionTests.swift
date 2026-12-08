import AppKit
import Testing
@testable import TerminalHost
@testable import TerminalUI

@Suite(.serialized) @MainActor enum LazyAccessibilityProjectionTests {
  private final class Line: TerminalTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var storedConnection: TerminalConnection?
    var connection: TerminalConnection? { lock.lock(); defer { lock.unlock() }; return storedConnection }
    func start(_ connection: TerminalConnection, columns: Int, rows: Int) {
      lock.lock(); storedConnection = connection; lock.unlock()
    }
    func send(_ bytes: Data) {}
  }

  /// Output alone must not project the grid for accessibility: the projection
  /// is built by the first query and reused until the next snapshot.
  @Test static func outputDoesNotBuildTheProjectionUntilQueried() async throws {
    _ = NSApplication.shared
    let line = Line()
    let session = TerminalSession(transport: line)
    let view = TerminalCanvasView(
      frame: NSRect(x: 0, y: 0, width: 600, height: 300),
      session: session,
      rendering: nil,
      clipboard: nil
    )
    defer { session.close() }
    try #require(await TestEnvironment.wait { line.connection != nil })

    line.connection?.receive(Data("first".utf8))
    try #require(await TestEnvironment.wait { view.visibleText.contains("first") })
    #expect(view.accessibilityProjectionBuilds == 0)

    #expect((view.accessibilityValue() as? String)?.contains("first") == true)
    #expect(view.accessibilityNumberOfCharacters() > 0)
    #expect(view.accessibilityString(for: NSRange(location: 0, length: 5)) == "first")
    #expect(view.accessibilityProjectionBuilds == 1)

    line.connection?.receive(Data(" second".utf8))
    try #require(await TestEnvironment.wait { view.visibleText.contains("second") })
    #expect(view.accessibilityProjectionBuilds == 1)
    #expect((view.accessibilityValue() as? String)?.contains("first second") == true)
    #expect(view.accessibilityProjectionBuilds == 2)
  }
}
