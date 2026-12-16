import Foundation
import Testing
@testable import TerminalEngine

/// Kitty's text sizing protocol (OSC 66), width at scale 1.
@Suite struct TextSizingTests {
  private func sized(_ metadata: String, _ text: String) -> String { "\u{1b}]66;\(metadata);\(text)\u{7}" }
  private func screen(_ output: String, columns: Int = 20) throws -> HeadlessTerminal.Screen {
    let terminal = try #require(HeadlessTerminal(columns: columns, rows: 3))
    terminal.feed(output)
    return try #require(terminal.screen())
  }

  /// ucs-detect's probe: width moves the cursor, scale does not.
  @Test func theDetectionProbeSeesWidthButNotScale() throws {
    let terminal = try #require(HeadlessTerminal(columns: 20, rows: 3))
    func column() -> Int { terminal.feed("\u{1b}[6n"); return Int(String(decoding: terminal.takeReplies(), as: UTF8.self).split(separator: ";").last!.dropLast())! - 1 }
    terminal.feed("\r")
    #expect(column() == 0)
    terminal.feed(sized("w=2", " "))
    #expect(column() == 2)
    terminal.feed(sized("s=2", " "))
    #expect(column() == 2, "scaled text is not drawn")
  }

  @Test func textTakesTheCellsItIsGiven() throws {
    var line = try screen("a" + sized("w=1", "ab") + "z")
    #expect(line.cells[0][1].text == "ab" && line.cells[0][2].text == "z" && line.cursorColumn == 3)
    line = try screen(sized("w=1", "🐈") + "z")
    #expect(line.cells[0][0].text == "🐈" && line.cells[0][1].text == "z", "an emoji in one cell")
    line = try screen(sized("w=2", "→") + "z")
    #expect(line.cells[0][0].text == "→" && line.cells[0][1].isContinuation && line.cursorColumn == 3)
    // Kitty's own example: ASCII as is, the cat in two cells.
    line = try screen("cool-" + sized("w=2", "🐈") + "|")
    #expect(line.cursorColumn == 8 && line.cells[0][7].text == "|")
    // Wider than two cells: the text fills two, blanks the rest.
    line = try screen(sized("w=4", "wide") + "z")
    #expect(line.cells[0][0].text == "wide" && line.cells[0][2].text == " " && line.cells[0][3].text == " " && line.cells[0][4].text == "z")
    // w=0 is ordinary text; fractional sizes keep the cells.
    #expect(try screen(sized("w=0", "界")).cursorColumn == 2)
    #expect(try screen(sized("n=1:d=2:w=1", "ab")).cursorColumn == 1)
  }

  @Test func aSizedCellWrapsAndOtherFormsAreIgnored() throws {
    let wrapped = try screen("xxxxxxxxx" + sized("w=2", "ab"), columns: 10)
    #expect(wrapped.cells[1][0].text == "ab" && wrapped.cells[1][1].isContinuation && wrapped.cursorRow == 1)
    for ignored in [sized("w=8", "x"), sized("s=3", "x"), sized("w=2", ""), "\u{1b}]66;w=2\u{7}", sized("w=-1", "x")] {
      #expect(try screen(ignored).cursorColumn == 0, "\(ignored.debugDescription)")
    }
    #expect(try screen(sized("w=1", "a\u{7f}")).cells[0][0].text == "a", "controls are dropped")
  }
}
