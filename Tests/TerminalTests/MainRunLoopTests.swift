import CoreFoundation
import Testing

@Suite @MainActor struct MainRunLoopTests {
  /// Without `Tests/MainRunLoop` this ends the process with status 0, and the
  /// gate reports an incomplete run. AppKit does the same after a click on macOS 26.
  @Test func aStoppedMainRunLoopDoesNotEndTheTests() async throws {
    for _ in 0..<3 {
      await withCheckedContinuation { continuation in
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
          CFRunLoopStop(CFRunLoopGetMain())
          continuation.resume()
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
      }
      try await Task.sleep(for: .milliseconds(20))
    }
  }
}
