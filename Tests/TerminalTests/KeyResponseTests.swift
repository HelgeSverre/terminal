import Testing
import TerminalHost

struct KeyResponseTests {
  @Test func oneSmallPromptResponse() {
    var window = KeyResponseWindow()
    let result1 = window.consume(at: 1, bytes: 2)
    #expect(!result1)
    window.record(at: 2)
    let result2 = window.consume(at: 3, bytes: 40)
    #expect(result2)
    let result3 = window.consume(at: 4, bytes: 40)
    #expect(!result3)
    window.record(at: 5)
    let result4 = window.consume(at: 6, bytes: 4097)
    #expect(!result4)
    let result5 = window.consume(at: 7, bytes: 2)
    #expect(!result5)
    window.record(at: 8)
    let result6 = window.consume(at: 26_000_000, bytes: 1)
    #expect(!result6)
  }
}
