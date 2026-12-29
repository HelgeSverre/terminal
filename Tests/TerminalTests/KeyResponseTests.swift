import Testing
import TerminalHost

struct KeyResponseTests {
  @Test func oneSmallPromptResponse() {
    var window = KeyResponseWindow()
    #expect(!window.consume(at: 1, bytes: 2))
    window.record(at: 2)
    #expect(window.consume(at: 3, bytes: 40))
    #expect(!window.consume(at: 4, bytes: 40))
    window.record(at: 5)
    #expect(!window.consume(at: 6, bytes: 4097))
    #expect(!window.consume(at: 7, bytes: 2))
    window.record(at: 8)
    #expect(!window.consume(at: 26_000_000, bytes: 1))
  }
}
