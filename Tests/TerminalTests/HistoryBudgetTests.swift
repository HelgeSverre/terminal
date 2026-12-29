import Foundation
import Testing
@testable import TerminalEngine
@testable import TerminalHost

@Suite(.serialized) struct HistoryBudgetTests {
  @Test func headlessRowAndByteBudgets() throws {
    let terminal = try #require(HeadlessTerminal(columns: 160, rows: 2, historyRows: 8, historyBytes: 24_000))
    func write(_ range: Range<Int>) {
      for i in range {
        terminal.feed("\(i) \u{1b}]8;;https://example.org/\(i)\u{7}🦊\u{1b}]8;;\u{7}\r\n")
      }
    }
    // Byte cap binds first at 160 columns (~10.3 KB/row -> 2 rows fit in 24,000 B).
    write(0..<10)
    #expect(terminal.historyUsage.rows == 2)
    #expect(terminal.historyUsage.bytes > 0 && terminal.historyUsage.bytes <= 24_000)

    // Raising the byte cap allows subsequent lines to retain up to the 8-row cap.
    terminal.setHistoryLimits(rows: 8, bytes: 200_000)
    write(10..<20)
    #expect(terminal.historyUsage.rows == 8)
    #expect(terminal.screen(scrolledBack: 8)?.rows.first?.hasPrefix("11 ") == true)

    // Lowering the row cap trims immediately while preserving consistency across reflow.
    terminal.setHistoryLimits(rows: 3, bytes: 200_000)
    #expect(terminal.historyUsage.rows == 3)
    #expect(terminal.resize(columns: 80, rows: 2))
    #expect(terminal.historyUsage.rows <= 3)

    // Zero byte budget disables history entirely.
    terminal.setHistoryLimits(rows: 8, bytes: 0)
    #expect(terminal.historyUsage == TerminalHistoryUsage(rows: 0, bytes: 0))

    // Configuration clamping and default preservation.
    #expect(TerminalSessionConfiguration().historyBytes == 64 * 1024 * 1024)
    #expect(TerminalSessionConfiguration(historyBytes: -1).historyBytes == 0)
    #expect(TerminalSessionConfiguration(historyRows: 99_999, historyBytes: 128).historyRows == 50_000)
  }

  @MainActor @Test func sessionAppliesLiveByteBudgetAndReportsUsage() async throws {
    let transport = RecordingTransport()
    let session = TerminalSession(transport: transport, initialColumns: 160, initialRows: 2)
    defer { session.close() }
    try #require(await TestEnvironment.wait { transport.connection != nil })
    let connection = try #require(transport.connection)

    session.configure(TerminalSessionConfiguration(historyRows: 10, historyBytes: 24_000))
    for i in 0..<10 {
      connection.receive(Data("line-\(i)\r\n".utf8))
    }

    var observed: TerminalHistoryUsage?
    let reached = await TestEnvironment.wait {
      session.historyUsage { observed = $0 }
      return observed?.rows == 2 && (observed?.bytes ?? 0) <= 24_000
    }
    #expect(reached, "byte cap should retain 2 rows in 24,000 bytes, got \(String(describing: observed))")

    session.configure(TerminalSessionConfiguration(historyRows: 10, historyBytes: 200_000))
    for i in 10..<20 {
      connection.receive(Data("line-\(i)\r\n".utf8))
    }
    let expanded = await TestEnvironment.wait {
      session.historyUsage { observed = $0 }
      return observed?.rows == 10
    }
    #expect(expanded, "raising byte budget should allow retaining 10 rows, got \(String(describing: observed))")

    session.close()
    var afterClose: TerminalHistoryUsage? = TerminalHistoryUsage(rows: 99, bytes: 99)
    var called = false
    session.historyUsage { value in
      afterClose = value
      called = true
    }
    #expect(await TestEnvironment.wait { called })
    #expect(afterClose == nil)
  }
}
