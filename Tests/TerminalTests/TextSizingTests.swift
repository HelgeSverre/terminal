import Foundation
import Testing
@testable import TerminalEngine

/// Kitty's text sizing protocol (OSC 66): width, scale and fractional size.
@Suite struct TextSizingTests {
  private func sized(_ metadata: String, _ text: String) -> String { "\u{1b}]66;\(metadata);\(text)\u{7}" }
  private func screen(_ output: String, columns: Int = 20) throws -> HeadlessTerminal.Screen {
    let terminal = try #require(HeadlessTerminal(columns: columns, rows: 3))
    terminal.feed(output)
    return try #require(terminal.screen())
  }

  /// The protocol's probe: width moves the cursor two cells, and so does a
  /// space at twice the size.
  @Test func theDetectionProbeSeesWidthAndScale() throws {
    let terminal = try #require(HeadlessTerminal(columns: 20, rows: 3))
    func column() -> Int { terminal.feed("\u{1b}[6n"); return Int(String(decoding: terminal.takeReplies(), as: UTF8.self).split(separator: ";").last!.dropLast())! - 1 }
    terminal.feed("\r")
    #expect(column() == 0)
    terminal.feed(sized("w=2", " "))
    #expect(column() == 2)
    terminal.feed(sized("s=2", " "))
    #expect(column() == 4)
    // Drawing part of a block is not implemented: its keys are ignored, so
    // its probe sees the whole width.
    terminal.feed("\r" + sized("w=2:c=1", " "))
    #expect(column() == 2)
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
    // Characters keep their own cells as far as they fit; blanks fill the rest.
    line = try screen(sized("w=4", "wide") + "z")
    #expect(line.cells[0].prefix(5).map(\.text) == ["w", "i", "d", "e", "z"])
    line = try screen(sized("w=5", "a界") + "z")
    #expect(line.cells[0][0].text == "a" && line.cells[0][1].text == "界" && line.cells[0][3].text == " "
      && line.cells[0][5].text == "z")
    line = try screen(sized("w=2", "ab") + "z")
    #expect(line.cells[0].prefix(3).map(\.text) == ["a", "b", "z"])
    line = try screen(sized("w=3", "abcd") + "z")
    #expect(line.cells[0].prefix(4).map(\.text) == ["a", "b", "c", "z"], "clipped to its cells")
    #expect(try screen(sized("s=2:w=3", "ab")).cursorColumn == 6)
    // w=0 is ordinary text; fractional sizes keep the cells.
    #expect(try screen(sized("w=0", "界")).cursorColumn == 2)
    #expect(try screen(sized("n=1:d=2:w=1", "ab")).cursorColumn == 1)
  }

  @Test func aSizedCellWrapsAndOtherFormsAreIgnored() throws {
    let wrapped = try screen("xxxxxxxxx" + sized("w=2", "→"), columns: 10)
    #expect(wrapped.cells[1][0].text == "→" && wrapped.cells[1][1].isContinuation && wrapped.cursorRow == 1)
    for ignored in [sized("w=8", "x"), sized("s=8", "x"), sized("w=2", ""), "\u{1b}]66;w=2\u{7}", sized("w=-1", "x")] {
      #expect(try screen(ignored).cursorColumn == 0, "\(ignored.debugDescription)")
    }
    #expect(try screen(sized("w=1", "a\u{7f}")).cells[0][0].text == "a", "controls are dropped")
  }

  // MARK: Scale

  private func terminal(_ output: String = "", columns: Int = 12, rows: Int = 5) throws -> HeadlessTerminal {
    let terminal = try #require(HeadlessTerminal(columns: columns, rows: rows))
    terminal.feed(output)
    return terminal
  }
  /// The grid as the renderer gets it, with each cell's place in its block.
  private func cells(_ terminal: HeadlessTerminal, scrolledBack: Int = 0) throws -> [[CellSnapshot]] {
    try #require(terminal.core.snapshotValue(scroll: scrolledBack, now: 0).snapshot).rows.map(\.cells)
  }
  /// One letter per cell: the text of a block's first cell in each of its
  /// rows, `+` for its other cells, the text of ordinary cells and `.` for
  /// empty ones.
  private func picture(_ terminal: HeadlessTerminal, scrolledBack: Int = 0) throws -> [String] {
    try cells(terminal, scrolledBack: scrolledBack).map { row in
      row.map { cell in
        if let scale = cell.scale { return scale.column == 0 ? cell.text : "+" }
        return cell.kind == .empty ? "." : cell.text
      }.joined()
    }
  }

  @Test func scaledTextFillsABlockOfCells() throws {
    let double = try terminal(sized("s=2", "ab") + "z")
    #expect(try picture(double) == ["a+b+z.......", "a+b+........", "............", "............", "............"])
    let screen = try #require(double.screen())
    #expect(screen.cursorRow == 0 && screen.cursorColumn == 5)
    #expect(screen.rows[0] == "abz" && screen.rows[1] == "", "the text is read once")
    let grid = try cells(double)
    #expect(grid[0][0].kind == .lead2 && grid[0][1].kind == .continuation && grid[1][0].kind == .continuation)
    let corner = try #require(grid[1][3].scale)
    #expect(corner.scale == 2 && corner.columns == 2 && corner.column == 1 && corner.row == 1 && corner.fraction == 1)
    // `w=` is the width before scaling; a wide character takes two cells at scale 1.
    #expect(try picture(terminal(sized("s=3:w=2", "hi"), columns: 8)).prefix(4) == ["hi+++++..", "hi+++++..", "hi+++++..", "........"])
    #expect(try picture(terminal(sized("s=2", "界"), columns: 6)).prefix(2) == ["界+++..", "界+++.."])
  }

  @Test func smallerTextKeepsItsCells() throws {
    let half = try terminal(sized("n=1:d=2:w=1", "ab") + sized("n=1:d=2:v=1:h=2", "c") + "z")
    #expect(try picture(half)[0] == "abcz.........")
    let grid = try cells(half)
    let first = try #require(grid[0][0].scale), second = try #require(grid[0][1].scale)
    #expect(first.scale == 1 && first.columns == 1 && first.fraction == 0.5 && first.vertical == 0)
    #expect(second.vertical == 1 && second.horizontal == 2)
    #expect(grid[0][0].kind == .lead1 && grid[1][0].scale == nil)
    // Half-size text in a double block: normal size, with room around it.
    let padded = try #require(try cells(terminal(sized("s=2:n=1:d=2:v=2", "x")))[1][1].scale)
    #expect(padded.scale == 2 && padded.fraction == 0.5 && padded.vertical == 2)
    // A fraction that is not below one is no fraction.
    #expect(try cells(terminal(sized("n=2:d=2:w=1", "a")))[0][0].scale == nil)
    #expect(try cells(terminal(sized("s=2:n=3:d=2", "a")))[0][0].scale?.fraction == 1)
    #expect(try picture(terminal(sized("n=16:d=2", "a")))[0] == "............", "out of range is ignored")
  }

  @Test func aBlockWrapsScrollsOrIsDropped() throws {
    // Too wide for the rest of the line: the next line, or back to fit.
    #expect(try picture(terminal("xxxxxxxxxxx" + sized("s=2", "a"))).prefix(3) == ["xxxxxxxxxxx.", "a+..........", "a+.........."])
    let fixed = try terminal("\u{1b}[?7lxxxxxxxxxxx" + sized("s=2", "a"))
    #expect(try picture(fixed).prefix(2) == ["xxxxxxxxxxa+", "..........a+"])
    #expect(fixed.screen()?.cursorColumn == 11)
    // No room below: the screen scrolls, into history.
    let bottom = try terminal("one\r\ntwo\r\n" + sized("s=3", "a"), rows: 4)
    #expect(try picture(bottom) == ["two.........", "a++.........", "a++.........", "a++........."])
    #expect(bottom.screen()?.historyRows == 1 && bottom.screen()?.cursorRow == 1)
    // Larger than the screen in either direction: dropped.
    #expect(try picture(terminal(sized("s=3", "a"), columns: 12, rows: 2)) == ["............", "............"])
    #expect(try picture(terminal(sized("s=7:w=2", "a")))[0] == "............")
    // Inside a scrolling region only the region scrolls.
    let region = try terminal("top\u{1b}[2;4r\u{1b}[4;1H" + sized("s=2", "a"))
    #expect(try picture(region) == ["top.........", "............", "a+..........", "a+..........", "............"])
  }

  @Test func textOverABlockReplacesItOrMovesPast() throws {
    // In the first row of a block the block goes, whichever cell is written.
    #expect(try picture(terminal(sized("s=2", "ab") + "\rz")).prefix(2) == ["z.b+........", "..b+........"])
    #expect(try picture(terminal(sized("s=2", "ab") + "\u{1b}[1;4Hz")).prefix(2) == ["a+.z........", "a+.........."])
    // In a later row the text goes after the block's cells.
    let below = try terminal(sized("s=2", "ab") + "\r\nxyz")
    #expect(try picture(below).prefix(2) == ["a+b+........", "a+b+xyz....."])
    #expect(below.screen()?.rows[1] == "xyz", "the block's cells there hold no text")
    // With no room left on that line, on the next one.
    let full = try terminal(sized("s=2:w=3", "ab") + "\r\nxyz", columns: 6)
    #expect(try picture(full).prefix(3) == ["ab+++++", "ab+++++", "xyz..."])
    // A wide character needs both its cells free.
    #expect(try picture(terminal("\u{1b}[2;2H" + sized("s=2", "a") + "\u{1b}[3;1H界")).prefix(3)
      == ["............", ".a+.........", ".a+界......."])
    // So does another block: replaced from its first row, passed in a later one.
    #expect(try picture(terminal(sized("s=3", "a") + "\u{1b}[1;2H" + sized("s=2", "b"))).prefix(3)
      == [".b+.........", ".b+.........", "............"])
    #expect(try picture(terminal(sized("s=3", "a") + "\u{1b}[2;2H" + sized("s=2", "b"))).prefix(3)
      == ["a++.........", "a++b+.......", "a++b+......."])
    // A combining character after a block is not added to it.
    #expect(try cells(terminal(sized("s=2", "e") + "\u{301}"))[0][0].text == "e")
  }

  @Test func erasingAnyCellErasesTheBlock() throws {
    let blank = ["............", "............", "............"]
    for erase in ["\u{1b}[2;2H\u{1b}[X", "\u{1b}[2;4H\u{1b}[1K", "\u{1b}[3;1H\u{1b}[1J", "\u{1b}[2;1H\u{1b}[J",
                  "\u{1b}[2;1H\u{1b}[@", "\u{1b}[1;1H\u{1b}[P", "\u{1b}[2;1H\u{1b}[M", "\u{1b}[2;1H\u{1b}[L",
                  "\u{1b}[1;1;2;2$z", "\u{1b}[2J", "\u{1b}[1;2r\u{1b}[2;1H\n"] {
      let left = try Array(picture(terminal(sized("s=3:w=1", "a") + erase)).prefix(3))
      #expect(left == blank, "\(erase.debugDescription) left \(left)")
    }
    #expect(try picture(terminal(sized("s=3:w=1", "a") + "\u{1b}[88;2;1;2;1$x")).prefix(3) == ["............", "X...........", "............"])
    // Text of one row is erased with any of its cells, and moves whole.
    #expect(try picture(terminal(sized("n=1:d=2:w=3", "abc") + "z\u{1b}[1;2H\u{1b}[X"))[0] == "...z........")
    #expect(try picture(terminal("\u{1b}[1;3H" + sized("n=1:d=2:w=3", "abc") + "\r\u{1b}[2@"))[0] == "....abc++.....")
    #expect(try picture(terminal("\u{1b}[1;3H" + sized("n=1:d=2:w=3", "abc") + "\r\u{1b}[P"))[0].hasPrefix(".abc++"))
    #expect(try picture(terminal("\u{1b}[1;3H" + sized("n=1:d=2:w=3", "abc") + "\u{1b}[1;4H\u{1b}[P"))[0] == "............")
    // Lines moving together keep the block; index and line feed scroll it.
    #expect(try picture(terminal("\u{1b}[2;1H" + sized("s=2", "a") + "\u{1b}[1;1H\u{1b}[M")).prefix(3) == ["a+..........", "a+..........", "............"])
    let scrolled = try terminal(sized("s=2", "a") + "\u{1b}[5;1H\n")
    #expect(try picture(scrolled)[0] == "a+.........." && picture(scrolled)[1] == "............")
    #expect(try picture(scrolled, scrolledBack: 1).prefix(2) == ["a+..........", "a+.........."], "the rest is in history")
  }

  @Test func resizingKeepsABlockThatStillFits() throws {
    let heading = try terminal(sized("s=2", "abc") + "\r\n\r\nbody text here", columns: 12, rows: 5)
    #expect(heading.resize(columns: 20, rows: 5))
    #expect(try picture(heading).prefix(3) == ["a+b+c+..............", "a+b+c+..............", "body text here......"])
    #expect(heading.resize(columns: 8, rows: 6))
    let narrow = try picture(heading)
    #expect(narrow.prefix(2) == ["a+b+c+..", "a+b+c+.."] && narrow.contains("body tex"))
    // Narrower than the text: the blocks with no room wait, whole, and
    // return with the width. Ordinary text beside them does too.
    #expect(heading.resize(columns: 5, rows: 6))
    let cut = try picture(heading)
    #expect(cut.contains("a+b+."), "\(cut)")
    #expect(try picture(heading).allSatisfy { !$0.contains("c") })
    #expect(heading.resize(columns: 20, rows: 5))
    let back = try picture(heading)
    #expect(back.prefix(3) == ["a+b+c+..............", "a+b+c+..............", "body text here......"], "\(back)")
    let beside = try terminal(sized("s=2", "ab") + " beside\r\nbelow\r\n", columns: 16, rows: 4)
    let whole = try picture(beside)
    #expect(whole.prefix(2) == ["a+b+ beside.....", "a+b+below......."])
    #expect(beside.resize(columns: 3, rows: 4) && beside.resize(columns: 16, rows: 4))
    let restored = try picture(beside)
    #expect(restored == whole, "\(restored)")
    // In history as well.
    let scrolled = try terminal(sized("s=2", "abc") + "\r\n\r\n1\r\n2\r\n3\r\n4\r\n5", columns: 12, rows: 3)
    let before = try picture(scrolled, scrolledBack: 4)
    #expect(before.prefix(2) == ["a+b+c+......", "a+b+c+......"])
    #expect(scrolled.resize(columns: 4, rows: 3) && scrolled.resize(columns: 12, rows: 3))
    #expect(try picture(scrolled, scrolledBack: 4) == before)
    // What is kept aside belongs to the row as it was: an edit discards it.
    let edited = try terminal(sized("s=2", "ab") + " beside", columns: 16, rows: 4)
    #expect(edited.resize(columns: 4, rows: 4))
    edited.feed("\u{1b}[1;1H\u{1b}[K")
    #expect(edited.resize(columns: 16, rows: 4))
    let blank = try picture(edited)
    #expect(blank.allSatisfy { $0 == "................" }, "\(blank)")
    // The alternate screen is cropped, with the same rule.
    let alternate = try terminal("\u{1b}[?1049h" + sized("s=2", "ab"), columns: 12, rows: 5)
    #expect(alternate.resize(columns: 3, rows: 5))
    #expect(try picture(alternate).prefix(2) == ["a+.", "a+."])
  }

  @Test func handoffAndSelectionSeeTheBlockOnce() throws {
    let source = try terminal("x" + sized("s=2:n=1:d=2:v=2:h=1", "ab") + "y\r\nz")
    let copy = try #require(HeadlessTerminal(columns: 12, rows: 5))
    #expect(copy.core.restoreHandoff(source.core.captureHandoff(), now: 0))
    #expect(try cells(copy) == cells(source))
    #expect(try picture(copy).prefix(2) == ["xa+b+y......", "za+b+......."])
  }
}
