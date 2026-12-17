import AppKit
import Testing
@testable import TerminalEngine
@testable import TerminalHost
@testable import TerminalUI

/// Font glyph coverage queries: mintty's OSC 7771 and the Glyph Protocol's APC 25a1.
@Suite(.serialized) @MainActor struct GlyphCoverageTests {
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
    #expect(ask(terminal, "\u{1b}]7771;65\u{7}").isEmpty, "not a query")
    // A query it cannot answer gets a reason, with the code point when it has one.
    let malformed = "\u{1b}_25a1;q;reason=malformed_query\u{1b}\\"
    for query in ["nothing", "cp=", "cp=xyz", "cp=+41", "cp=41;cp=42", "cp=41;grapheme=41", "grapheme=", "grapheme=41,zz"] {
      #expect(ask(terminal, "\u{1b}_25a1;q;\(query)\u{1b}\\") == malformed, "\(query)")
    }
    #expect(ask(terminal, "\u{1b}_25a1;q;cp=D800\u{1b}\\") == "\u{1b}_25a1;q;cp=d800;reason=malformed_query\u{1b}\\", "a surrogate")
    #expect(ask(terminal, "\u{1b}_25a1;q;grapheme=1F468,200D,1F469\u{1b}\\")
      == "\u{1b}_25a1;q;grapheme=1f468,200d,1f469;reason=unsupported\u{1b}\\")
    // Nothing can be registered, and clearing the empty glossary succeeds.
    func apc(_ text: String) -> String { "\u{1b}_25a1;\(text)\u{1b}\\" }
    #expect(ask(terminal, apc("r;cp=100000;fmt=vg;AAAA")) == apc("r;cp=100000;status=1;reason=unsupported_format"))
    #expect(ask(terminal, apc("r;cp=e0a0;AAAA")) == apc("r;cp=e0a0;status=1;reason=out_of_namespace"))
    #expect(ask(terminal, apc("r;AAAA")) == apc("r;status=1;reason=out_of_namespace"))
    #expect(ask(terminal, apc("r;cp=100000;reply=0;AAAA")).isEmpty, "reply=0 is silent")
    #expect(ask(terminal, apc("r;cp=100000;reply=2;AAAA")) == apc("r;cp=100000;status=1;reason=unsupported_format"),
            "reply=2 still reports failures")
    #expect(ask(terminal, apc("c")) == apc("c;status=0"))
    #expect(ask(terminal, apc("c;cp=1003ff")) == apc("c;cp=1003ff;status=0"))
    #expect(ask(terminal, apc("c;cp=1003ff;reply=2")).isEmpty, "reply=2 hides success")
    #expect(ask(terminal, apc("c;cp=41")) == apc("c;cp=41;status=1;reason=out_of_namespace"))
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
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    defer { session.close() }
    let view = TerminalCanvasView(frame: .zero, session: session, rendering: nil, clipboard: nil)
    _ = view
    #expect(await TestEnvironment.wait { line.connection != nil })
    line.connection?.receive(Data("\u{1b}]7771;?;65;1114109\u{7}".utf8))
    #expect(await TestEnvironment.wait { line.sent.contains("\u{1b}]7771;!;65;\u{1b}\\") }, "\(line.sent.debugDescription)")
  }
}
