/// Live scrollback above the primary screen, excluding images and checkpoint data.
public struct TerminalHistoryUsage: Equatable, Sendable {
  public let rows: Int
  /// The engine's logical charge, independent of process resident memory.
  public let bytes: UInt64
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
