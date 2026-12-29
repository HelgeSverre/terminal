/// Live scrollback retained above the primary screen, excluding images and
/// checkpoint buffers.
public struct TerminalHistoryUsage: Equatable, Sendable {
  /// Retained scrollback rows above the visible screen.
  public let rows: Int
  /// Logical accounting bytes charged to scrollback (independent of process RSS).
  public let bytes: UInt64

  /// Creates a scrollback usage value.
  public init(rows: Int, bytes: UInt64) {
    self.rows = rows
    self.bytes = bytes
  }
}

extension TerminalEmulator {
  package var historyUsage: TerminalHistoryUsage {
    TerminalHistoryUsage(rows: history.count, bytes: historyBytes())
  }

  package func setHistoryLimits(rows: Int, bytes: Int) {
    historyLimit = min(50_000, max(0, rows))
    setHistoryByteLimit(bytes)
  }
}
