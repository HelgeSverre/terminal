import AppKit
import Testing
@testable import TerminalEngine
@testable import TerminalHost
@testable import TerminalUI

/// Font glyph coverage queries: mintty's OSC 7771 and the Glyph Protocol's APC 25a1.
@Suite(.serialized) @MainActor struct GlyphCoverageTests {
  private final class Line: TerminalTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var storedConnection: TerminalConnection?
    private var storedSent = Data()
    var connection: TerminalConnection? { lock.lock(); defer { lock.unlock() }; return storedConnection }
    var sent: String { lock.lock(); defer { lock.unlock() }; return String(decoding: storedSent, as: UTF8.self) }
    func start(_ connection: TerminalConnection, columns: Int, rows: Int) {
      lock.lock(); storedConnection = connection; lock.unlock()
    }
    func send(_ bytes: Data) { lock.lock(); storedSent.append(bytes); lock.unlock() }
  }
  private func ask(_ terminal: HeadlessTerminal, _ query: String) -> String {
    terminal.feed(query)
    return String(decoding: terminal.takeReplies(), as: UTF8.self)
  }

  @Test func bothProtocolsAnswerFromTheHostsFonts() throws {
    let terminal = try #require(HeadlessTerminal(columns: 10, rows: 2))
    #expect(ask(terminal, "\u{1b}]7771;?;65\u{7}").isEmpty && ask(terminal, "\u{1b}_25a1;s\u{1b}\\").isEmpty,
            "without fonts nothing is answered")
    terminal.core.glyphCoverage = { $0 < 0x80 || $0 == 0x2500 }
    #expect(ask(terminal, "\u{1b}]7771;?;65;9999;9472;x\u{7}") == "\u{1b}]7771;!;65;;9472;\u{1b}\\", "positional, empty where uncovered")
    #expect(ask(terminal, "\u{1b}_25a1;s\u{1b}\\") == "\u{1b}_25a1;s;fmt=\u{1b}\\")
    #expect(ask(terminal, "\u{1b}_25a1;q;cp=2500\u{1b}\\") == "\u{1b}_25a1;q;cp=2500;status=system\u{1b}\\")
    #expect(ask(terminal, "\u{1b}_25a1;q;cp=1F600\u{1b}\\") == "\u{1b}_25a1;q;cp=1f600;status=\u{1b}\\")
    let many = ask(terminal, "\u{1b}]7771;?;" + Array(repeating: "65", count: 300).joined(separator: ";") + "\u{7}")
    #expect(many.components(separatedBy: ";65").count - 1 == TerminalEmulator.maximumCoverageQueries)
    #expect(ask(terminal, "\u{1b}]7771;65\u{7}").isEmpty && ask(terminal, "\u{1b}_25a1;q;nothing\u{1b}\\").isEmpty)
    // Kitty graphics still reach their parser.
    #expect(ask(terminal, "\u{1b}_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\u{1b}\\").contains("i=31"))
  }

  @Test func theViewsFontsAndFallbacksAreLookedUp() {
    let coverage = GlyphCoverage(family: nil)
    #expect(coverage.covers(0x41) && coverage.covers(0x2500), "the font's own glyphs")
    #expect(coverage.covers(0xE0B0), "a powerline symbol from the bundled symbols")
    #expect(coverage.covers(0x0915), "Devanagari from a system fallback")
    #expect(!coverage.covers(0x07) && !coverage.covers(0x10FFFD), "controls and an unassigned private-use code point")
  }

  @Test func aProgramAsksThroughTheView() async {
    let line = Line()
    let session = TerminalSession(transport: line)
    defer { session.close() }
    let view = TerminalCanvasView(frame: .zero, session: session, rendering: nil, clipboard: nil)
    _ = view
    #expect(await TestEnvironment.wait { line.connection != nil })
    line.connection?.receive(Data("\u{1b}]7771;?;65;1114109\u{7}".utf8))
    #expect(await TestEnvironment.wait { line.sent.contains("\u{1b}]7771;!;65;\u{1b}\\") }, "\(line.sent.debugDescription)")
  }
}
