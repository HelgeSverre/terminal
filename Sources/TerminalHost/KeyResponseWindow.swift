/// A heuristic for small, prompt replies. A PTY cannot identify an echo.
package struct KeyResponseWindow {
  private var keyTime: UInt64?
  package init() {}
  package mutating func record(at now: UInt64) { keyTime = now }
  package mutating func consume(at now: UInt64, bytes: Int) -> Bool {
    defer { keyTime = nil }
    guard let keyTime else { return false }
    return now &- keyTime <= 25_000_000 && (1...4096).contains(bytes)
  }
}
