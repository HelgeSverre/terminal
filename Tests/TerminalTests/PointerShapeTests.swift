import AppKit
import Testing
@testable import TerminalEngine
@testable import TerminalUI

/// Mouse pointer shapes from programs: Kitty's OSC 22.
@Suite struct PointerShapeTests {
  private func osc(_ payload: String) -> String { "\u{1b}]22;\(payload)\u{1b}\\" }
  /// A terminal whose host shows these shapes.
  private func terminal() throws -> HeadlessTerminal {
    let terminal = try #require(HeadlessTerminal(columns: 10, rows: 3))
    terminal.core.pointerShapes = ["default", "text", "pointer", "crosshair", "grab", "ew-resize"]
    return terminal
  }
  private func shape(_ terminal: HeadlessTerminal) -> String? {
    terminal.core.snapshotValue(scroll: nil, now: 0).snapshot?.modes.pointer_shape
  }
  private func ask(_ terminal: HeadlessTerminal, _ query: String) -> String {
    terminal.feed(osc("?" + query))
    return String(decoding: terminal.takeReplies(), as: UTF8.self)
  }

  @Test func shapesAreSetPushedAndPopped() throws {
    let terminal = try terminal()
    #expect(shape(terminal) == nil && ask(terminal, "__current__") == osc("0"))
    terminal.feed(osc("pointer"))
    #expect(shape(terminal) == "pointer")
    terminal.feed(osc("=crosshair"))
    #expect(shape(terminal) == "crosshair", "a set replaces the current shape")
    terminal.feed(osc(">no-such-shape,grab,ew-resize"))
    #expect(shape(terminal) == "ew-resize" && ask(terminal, "__current__") == osc("ew-resize"))
    terminal.feed(osc("<") + osc("<"))
    #expect(shape(terminal) == nil && ask(terminal, "__current__") == osc("0"),
            "a name the host cannot show stands for the pane's own pointer")
    terminal.feed(osc("<"))
    #expect(shape(terminal) == "crosshair", "and its pop matches its push")
    terminal.feed(osc("=wait"))
    #expect(shape(terminal) == nil, "setting a shape the host cannot show gives the pane's pointer")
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
    let terminal = try terminal()
    #expect(ask(terminal, "pointer,crosshair,no-such-name,wait,text") == osc("1,1,0,0,1"))
    #expect(ask(terminal, "__default__,__grabbed__") == osc("text,text"))
    #expect(shape(terminal) == nil, "a query sets nothing")
    let bare = try #require(HeadlessTerminal(columns: 10, rows: 3))
    bare.feed(osc("pointer"))
    #expect(ask(bare, "__current__").isEmpty && shape(bare) == nil, "without shapes from the host nothing is answered")
  }

  @Test func theShapesGoWithTheProgram() throws {
    let terminal = try terminal()
    terminal.feed(osc("pointer") + "\u{1b}[?1049h" + osc("grab"))
    terminal.core.finish()
    #expect(shape(terminal) == nil)
    terminal.feed("\u{1b}[?1049l")
    #expect(shape(terminal) == nil, "both screens' shapes are gone at the end of output")
  }

  @Test func eachScreenHasItsOwnStackAndResetEmptiesBoth() throws {
    let terminal = try terminal()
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

  /// The view offers exactly the CSS shapes it has a cursor for.
  @MainActor @Test func theViewOffersTheShapesItHasCursorsFor() {
    // AppKit's standard cursors exist once there is an application.
    _ = NSApplication.shared
    let css = ["alias", "cell", "copy", "crosshair", "default", "e-resize", "ew-resize", "grab", "grabbing", "help",
               "move", "n-resize", "ne-resize", "nesw-resize", "no-drop", "not-allowed", "ns-resize", "nw-resize",
               "nwse-resize", "pointer", "progress", "s-resize", "se-resize", "sw-resize", "text", "vertical-text",
               "w-resize", "wait", "zoom-in", "zoom-out"]
    for name in css {
      #expect((TerminalCanvasView.cursor(forPointerShape: name) != nil) == TerminalCanvasView.pointerShapes.contains(name), "\(name)")
    }
    #expect(TerminalCanvasView.pointerShapes.isSubset(of: css))
  }

}
