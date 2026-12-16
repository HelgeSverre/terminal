import AppKit
import Testing
@testable import TerminalEngine
@testable import TerminalUI

/// Mouse pointer shapes from programs: Kitty's OSC 22.
@Suite struct PointerShapeTests {
  private func osc(_ payload: String) -> String { "\u{1b}]22;\(payload)\u{1b}\\" }
  private func shape(_ terminal: HeadlessTerminal) -> String? {
    terminal.core.snapshotValue(scroll: nil, now: 0).snapshot?.modes.pointer_shape
  }
  private func ask(_ terminal: HeadlessTerminal, _ query: String) -> String {
    terminal.feed(osc("?" + query))
    return String(decoding: terminal.takeReplies(), as: UTF8.self)
  }

  @Test func shapesAreSetPushedAndPopped() throws {
    let terminal = try #require(HeadlessTerminal(columns: 10, rows: 3))
    #expect(shape(terminal) == nil && ask(terminal, "__current__") == osc("0"))
    terminal.feed(osc("pointer"))
    #expect(shape(terminal) == "pointer")
    terminal.feed(osc("=crosshair"))
    #expect(shape(terminal) == "crosshair", "a set replaces the current shape")
    terminal.feed(osc(">no-such-shape,grab,ew-resize"))
    #expect(shape(terminal) == "ew-resize" && ask(terminal, "__current__") == osc("ew-resize"))
    terminal.feed(osc("<") + osc("<"))
    #expect(shape(terminal) == "crosshair", "unknown names are not pushed")
    terminal.feed(osc(""))
    #expect(shape(terminal) == nil, "an empty set resets")
    terminal.feed(osc("<"))
    #expect(shape(terminal) == nil, "popping an empty stack does nothing")
    // The stack keeps sixteen, evicting from the bottom.
    terminal.feed(osc(">" + Array(repeating: "grab", count: 16).joined(separator: ",") + ",text"))
    terminal.feed(String(repeating: osc("<"), count: 15))
    #expect(shape(terminal) == "grab")
    terminal.feed(osc("<"))
    #expect(shape(terminal) == nil)
  }

  @Test func queriesReportSupport() throws {
    let terminal = try #require(HeadlessTerminal(columns: 10, rows: 3))
    #expect(ask(terminal, "pointer,crosshair,no-such-name,wait,text") == osc("1,1,0,0,1"))
    #expect(ask(terminal, "__default__,__grabbed__") == osc("text,text"))
    #expect(shape(terminal) == nil, "a query sets nothing")
  }

  @Test func eachScreenHasItsOwnStackAndResetEmptiesBoth() throws {
    let terminal = try #require(HeadlessTerminal(columns: 10, rows: 3))
    terminal.feed(osc("pointer") + "\u{1b}[?1049h" + osc("text"))
    #expect(shape(terminal) == "text")
    terminal.feed("\u{1b}[?1049l")
    #expect(shape(terminal) == "pointer", "the main screen's shape returns with it")
    terminal.feed("\u{1b}[?1049h")
    #expect(shape(terminal) == nil, "a new alternate screen starts with none")
    terminal.feed(osc("grab") + "\u{1b}c")
    #expect(shape(terminal) == nil)
    terminal.feed("\u{1b}[?1049l")
    #expect(shape(terminal) == nil, "RIS emptied the main stack too")
  }

  @MainActor @Test func everyAcceptedShapeHasAMacCursor() {
    // AppKit's standard cursors exist once there is an application.
    _ = NSApplication.shared
    for name in TerminalEmulator.pointerShapeNames {
      #expect(TerminalCanvasView.cursor(forPointerShape: name) != nil, "\(name)")
    }
    #expect(TerminalCanvasView.cursor(forPointerShape: "wait") == nil)
  }
}
