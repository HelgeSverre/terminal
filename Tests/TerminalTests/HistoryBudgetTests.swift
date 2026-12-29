import Testing
import TerminalEngine
import TerminalHost

struct HistoryBudgetTests {
  @Test func budgets() throws {
    let terminal = try #require(HeadlessTerminal(columns: 160, rows: 2, historyRows: 8, historyBytes: 24_000))
    func write(_ range: Range<Int>) {
      for i in range { terminal.feed("\(i) \u{1b}]8;;https://example.org\u{7}🦊\u{1b}]8;;\u{7}\r\n") }
    }
    write(0..<10)
    #expect(terminal.historyUsage.rows == 2)
    #expect(terminal.historyUsage.bytes <= 24_000)
    terminal.setHistoryLimits(rows: 8, bytes: 200_000)
    write(10..<20)
    #expect(terminal.historyUsage.rows == 8)
    #expect(terminal.screen(scrolledBack: 8)?.rows.first?.hasPrefix("11 ") == true)
    terminal.setHistoryLimits(rows: 1, bytes: 200_000)
    #expect(terminal.historyUsage.rows == 1)
    terminal.resize(columns: 80, rows: 2)
    #expect(terminal.historyUsage.rows <= 1)
    terminal.setHistoryLimits(rows: 8, bytes: 0)
    #expect(terminal.historyUsage.bytes == 0)
    #expect(terminal.historyUsage.rows == 0)
    #expect(TerminalSessionConfiguration(historyBytes: -1).historyBytes == 0)
  }
}
