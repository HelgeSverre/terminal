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
    // Drawing part of a block: w=2:c=1 moves the cursor one cell, not two.
    terminal.feed("\r" + sized("w=2:c=1", " "))
    #expect(column() == 1)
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
    // Text too wide for its cells is one block of them, drawn smaller.
    line = try screen(sized("w=3", "abcd") + "z")
    #expect(line.cells[0].prefix(4).map(\.text) == ["abcd", "", "", "z"] && line.cells[0][2].isContinuation)
    // Insert mode makes room for a block in the cursor's row.
    line = try screen("zz\r\u{1b}[4h" + sized("s=2", "a"))
    #expect(line.rows[0] == "azz" && line.cells[0][2].text == "z" && line.cells[1][1].isContinuation)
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
        if cell.scale != nil { return !cell.text.isEmpty ? cell.text : "+" }
        return cell.kind == .empty || cell.kind == .wrapSpacer ? "." : cell.text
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
    #expect(try cells(terminal(sized("n=2:d=2:w=1", "a")))[0][0].scale?.fraction == 1)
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
    // A combining character right after a block joins its text, in every
    // row of it, and leaves its size and the cursor alone.
    let accented = try terminal(sized("s=2", "e") + "\u{301}x")
    #expect(try cells(accented)[0][0].text == "e\u{301}" && cells(accented)[1][0].text == "e\u{301}")
    #expect(try picture(accented)[0] == "e\u{301}+x.........")
    // Not once the cursor has moved.
    #expect(try cells(terminal(sized("s=2", "e") + "\u{1b}[1;3H\u{301}"))[0][0].text == "e")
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

  @Test func aRowThatCannotRewrapKeepsItsColumns() throws {
    // Ordinary text under a block, beside its later rows, pins the rows:
    // what a narrower screen has no room for waits, whole blocks at a time,
    // and returns with the width.
    let beside = try terminal(sized("s=2", "ab") + " beside\r\nbelow\r\n", columns: 16, rows: 4)
    let whole = try picture(beside)
    #expect(whole.prefix(2) == ["a+b+ beside.....", "a+b+below......."])
    #expect(beside.resize(columns: 3, rows: 4))
    #expect(try picture(beside).prefix(2) == ["a+.", "a+."])
    #expect(beside.resize(columns: 16, rows: 4))
    #expect(try picture(beside) == whole)
    // What is kept aside belongs to the row as it was: an edit discards it.
    let edited = try terminal(sized("s=2", "ab") + " beside\r\nbelow", columns: 16, rows: 4)
    #expect(edited.resize(columns: 4, rows: 4))
    edited.feed("\u{1b}[1;1H\u{1b}[K")
    #expect(edited.resize(columns: 16, rows: 4))
    let blank = try picture(edited)
    #expect(blank.allSatisfy { $0 == "................" }, "\(blank)")
    // A block wider than the screen waits too.
    let wide = try terminal(sized("s=2:w=3", "ab") + "\r\n\r\nend", columns: 12, rows: 4)
    #expect(wide.resize(columns: 4, rows: 4))
    #expect(try picture(wide).prefix(3) == ["....", "....", "end."])
    #expect(wide.resize(columns: 12, rows: 4))
    let restored = try picture(wide)
    #expect(restored.prefix(3) == ["ab+++++......", "ab+++++......", "end........."], "\(restored)")
    // The alternate screen is cropped: blocks that lose cells are erased.
    let alternate = try terminal("\u{1b}[?1049h" + sized("s=2", "ab"), columns: 12, rows: 5)
    #expect(alternate.resize(columns: 3, rows: 5))
    #expect(try picture(alternate).prefix(2) == ["a+.", "a+."])
  }

  private func copied(_ terminal: HeadlessTerminal, from start: (row: Int, column: Int),
                      to end: (row: Int, column: Int)) throws -> String? {
    func finish(_ first: HeadlessTerminal.SelectionProgress) -> HeadlessTerminal.SelectionProgress {
      var progress = first
      while progress == .pending { progress = terminal.advanceSelection() }
      return progress
    }
    // A replaced selection gives its slot back on a utility queue.
    TerminalSelection.drainRetirementForTesting()
    let screen = try #require(terminal.screen())
    let from = try #require(screen.selectionPoint(row: start.row, column: start.column))
    let to = try #require(screen.selectionPoint(row: end.row, column: end.column))
    #expect(finish(terminal.select(from: from, to: to)) == .completed(text: nil))
    guard case .completed(let text) = finish(terminal.copySelection(try #require(terminal.screen()).selection)) else { return nil }
    return text
  }

  @Test func aSelectionCopiesABlockFromAnyOfItsRows() throws {
    let page = try terminal("top\r\n" + sized("s=3", "big") + " side\r\n\r\n\r\nend", columns: 16, rows: 6)
    #expect(try copied(page, from: (0, 0), to: (4, 3)) == "top\nbig side\n\n\nend", "once, from its first row")
    #expect(try copied(page, from: (2, 0), to: (4, 3)) == "big\n\nend", "from the first row selected")
    #expect(try copied(page, from: (3, 0), to: (4, 3)) == "big\nend")
    #expect(try copied(page, from: (4, 0), to: (4, 3)) == "end")
  }

  @Test func crashRecoveryKeepsScaledText() throws {
    let source = try terminal("x" + sized("s=2:n=1:d=2:v=2:h=1", "ab") + "y\r\nz\r\n" + sized("n=1:d=2:w=1", "hi") + "\r\n"
                              + sized("w=2", "W") + "last")
    let capture = source.core.recoveryCapture(maximumBytes: 1 << 20)
    var text: String?
    while text == nil { text = capture.advance() }
    // Taller, so the restored rows are not scrolled by the line after them.
    let copy = try #require(HeadlessTerminal(columns: 12, rows: 8))
    copy.core.seedRecovery(try #require(text))
    #expect(try picture(copy).prefix(4) == picture(source).prefix(4))
    #expect(try cells(copy)[1][2].scale == cells(source)[1][2].scale && cells(copy)[2][0].scale == cells(source)[2][0].scale)
    // Text given a width alone keeps it too.
    #expect(try cells(copy)[3][0].scale == TextScale(scale: 1, width: 2) && cells(source)[3][0].scale == cells(copy)[3][0].scale)
    // The marks are not escape codes: a damaged or foreign one draws nothing it was not given.
    let odd = try #require(HeadlessTerminal(columns: 12, rows: 5))
    let open = TerminalRecoveryCapture.scaledOpen, middle = TerminalRecoveryCapture.scaledMiddle
    let close = TerminalRecoveryCapture.scaledClose
    odd.core.seedRecovery("a\(open)s=9\(middle)no\(close)b\(open)s=2\nc\(close)d")
    #expect(try picture(odd).prefix(2) == ["ab..........", "cd.........."])
  }

  @Test func tallTextRewrapsAsABand() throws {
    let heading = try terminal(sized("s=2", "abcdef") + "\r\n\r\nbody", columns: 12, rows: 9)
    let wide = try picture(heading)
    #expect(wide.prefix(3) == ["a+b+c+d+e+f+", "a+b+c+d+e+f+", "body........"])
    // Blocks that no longer fit go under the others, with all their rows.
    #expect(heading.resize(columns: 8, rows: 9))
    #expect(try picture(heading).prefix(5) == ["a+b+c+d+", "a+b+c+d+", "e+f+....", "e+f+....", "body...."])
    #expect(try #require(heading.screen()).rows.prefix(5) == ["abcd", "", "ef", "", "body"], "still read once")
    #expect(heading.resize(columns: 5, rows: 9))
    let three = try picture(heading)
    #expect(three.prefix(7) == ["a+b+.", "a+b+.", "c+d+.", "c+d+.", "e+f+.", "e+f+.", "body."], "\(three)")
    #expect(heading.resize(columns: 12, rows: 9))
    #expect(try picture(heading) == wide)
    // Ordinary text beside the first row wraps on under the band, and returns.
    let beside = try terminal(sized("s=2", "ab") + " beside\r\n\r\nnext", columns: 16, rows: 6)
    let whole = try picture(beside)
    #expect(beside.resize(columns: 6, rows: 6))
    #expect(try picture(beside).prefix(4) == ["a+b+ b", "a+b+..", "eside.", "next.."])
    #expect(beside.resize(columns: 16, rows: 6))
    #expect(try picture(beside) == whole)
    // Blocks of different heights make a band as tall as the tallest in each row.
    let mixed = try terminal(sized("s=3", "A") + sized("s=2", "bc") + "\r\n\r\n\r\nend", columns: 10, rows: 9)
    let tall = try picture(mixed)
    #expect(tall.prefix(4) == ["A++b+c+...", "A++b+c+...", "A++.......", "end......."])
    #expect(mixed.resize(columns: 5, rows: 9))
    #expect(try picture(mixed).prefix(6) == ["A++b+", "A++b+", "A++..", "c+...", "c+...", "end.."])
    #expect(mixed.resize(columns: 10, rows: 9))
    #expect(try picture(mixed) == tall)
    // In history too.
    let scrolled = try terminal(sized("s=2", "abcd") + "\r\n\r\n1\r\n2\r\n3\r\n4\r\n5", columns: 8, rows: 3)
    let before = try picture(scrolled, scrolledBack: 4)
    #expect(scrolled.resize(columns: 4, rows: 3))
    let narrow = try (0...9).map { try picture(scrolled, scrolledBack: $0).first ?? "" }
    #expect(narrow.prefix(7) == ["3...", "2...", "1...", "c+d+", "c+d+", "a+b+", "a+b+"], "\(narrow)")
    #expect(scrolled.resize(columns: 8, rows: 3))
    #expect(try picture(scrolled, scrolledBack: 4) == before)
  }

  @Test func sizedTextOfOneRowWrapsWhole() throws {
    let line = try terminal("xxx" + sized("n=1:d=2:w=3", "abc") + "y", columns: 8, rows: 4)
    let whole = try picture(line)
    #expect(whole[0] == "xxxabc++y.")
    #expect(line.resize(columns: 5, rows: 4))
    let wrapped = try picture(line)
    #expect(wrapped.prefix(2) == ["xxx..", "abc++y."], "\(wrapped)")
    #expect(line.resize(columns: 8, rows: 4))
    let back = try picture(line)
    #expect(back == whole, "\(back)")
  }

  @Test func aCutRowCopiesTheTextKeptAside() throws {
    let page = try terminal(sized("s=2", "ab") + " beside\r\nbelow\r\n", columns: 16, rows: 4)
    #expect(page.resize(columns: 3, rows: 4))
    #expect(try picture(page)[0] == "a+.")
    #expect(try copied(page, from: (0, 0), to: (0, 3)) == "ab beside")
    // Find looks in it too, and shows the match at the end of the row.
    func found(_ query: String) -> Bool {
      var result = page.beginSearch(query)
      for _ in 0..<10_000 where result == .working { result = page.advanceSearch() }
      if case .found = result { return true }
      return false
    }
    #expect(found("beside") && found("ab be") && !found("nothing"))
    page.feed("\u{1b}[1;1HX")
    #expect(!found("beside"))
  }

  /// Scaled text under everything that edits, scrolls and resizes the grid:
  /// the cells stay sound and nothing traps.
  @Test func randomEditsAndResizesKeepScaledTextSound() throws {
    for seed in UInt64(1)...40 {
      var state = seed &* 0x9E3779B97F4A7C15
      func next(_ bound: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 33) % UInt64(bound))
      }
      let texts = ["a", "ab", "heading", "界", "e\u{301}", "🐈", " ", "xyz w", "long text that wraps over the edge"]
      let terminal = try #require(HeadlessTerminal(columns: 4 + next(40), rows: 2 + next(14)))
      for step in 0..<300 {
        let row = 1 + next(16), column = 1 + next(44), count = 1 + next(6)
        switch next(22) {
        case 0...5:
          let s = 1 + next(4)
          var keys = ["s=\(s)"]
          let w = next(2) == 0 ? next(5) : 0
          if w > 0 { keys.append("w=\(w)") }
          if next(3) == 0 { keys.append("n=\(next(4)):d=\(1 + next(4)):v=\(next(3)):h=\(next(3))") }
          if w > 0, next(2) == 0 {
            let bw = s * w
            let px = next(bw + 1), py = next(s + 1)
            let pc = next(bw + 2), pr = next(s + 2)
            keys.append("x=\(px):y=\(py):c=\(pc):r=\(pr)")
          }
          terminal.feed(sized(keys.joined(separator: ":"), texts[next(texts.count)]))
        case 6...8: terminal.feed(texts[next(texts.count)])
        case 9: terminal.feed("\r\n")
        case 10: terminal.feed("\u{1b}[\(row);\(column)H")
        case 11: terminal.feed("\u{1b}[\(count)" + ["@", "P", "X", "L", "M", "S", "T"][next(7)])
        case 12: terminal.feed("\u{1b}[\(next(3))" + ["J", "K"][next(2)])
        case 13: terminal.feed("\u{1b}[\(row);\(row + count)r")
        case 14: terminal.feed(["\u{1b}M", "\u{1b}D", "\u{1b}[?7l", "\u{1b}[?7h", "\u{1b}[4h", "\u{1b}[4l", "\u{1b}[r", "\u{301}"][next(8)])
        case 15: terminal.feed("\u{1b}[?69h\u{1b}[\(column);\(column + count + 2)s")
        case 16: terminal.feed("\u{1b}[\(row);\(column);\(row + count);\(column + count)$" + ["z", "v"][next(2)])
        case 17: terminal.feed(["\u{1b}[?1049h", "\u{1b}[?1049l", "\u{1b}7", "\u{1b}8"][next(4)])
        default:
          // Other suites share the process's reflow budget, so a resize
          // may be turned away here; the grid must be sound either way.
          terminal.resize(columns: 1 + next(48), rows: 1 + next(18))
        }
        guard terminal.core.isValid() else { Issue.record("seed \(seed) step \(step): cells unsound"); return }
      }
    }
  }

  @Test func handoffAndSelectionSeeTheBlockOnce() throws {
    let source = try terminal("x" + sized("s=2:n=1:d=2:v=2:h=1", "ab") + "y\r\nz")
    let copy = try #require(HeadlessTerminal(columns: 12, rows: 5))
    #expect(copy.core.restoreHandoff(source.core.captureHandoff(), now: 0))
    #expect(try cells(copy) == cells(source))
    #expect(try picture(copy).prefix(2) == ["xa+b+y......", "za+b+......."])
  }

  // MARK: Partial blocks (x, y, c, r)

  @Test func partialBlocksPlaceAtCursorAndValidateKeys() throws {
    // Bottom row of a double-sized 'A' at row 1, col 1.
    let bottom = try terminal("\u{1b}[2;2Hab\u{1b}[2;2H" + sized("s=2:w=1:y=1:r=1", "A"), columns: 6, rows: 3)
    let bottomScreen = try #require(bottom.screen())
    #expect(bottomScreen.cursorRow == 1 && bottomScreen.cursorColumn == 3)
    let bottomGrid = try cells(bottom)
    #expect(bottomGrid[0][1].scale == nil && bottomGrid[2][1].scale == nil)
    #expect(bottomGrid[1][1].scale == TextScale(scale: 2, width: 1).at(column: 0, row: 1))
    #expect(bottomGrid[1][2].scale == TextScale(scale: 2, width: 1).at(column: 1, row: 1))
    #expect(bottomGrid[1][1].text == "A" && bottomGrid[1][2].text.isEmpty)

    // Right columns of top two rows of a triple-sized wide char.
    let quarter = try terminal("\u{1b}[1;3H" + sized("s=3:w=2:x=4:y=0:c=2:r=2", "好"), columns: 8, rows: 4)
    #expect(try #require(quarter.screen()).cursorColumn == 4)
    let qGrid = try cells(quarter)
    for r in 0..<2 {
      #expect(qGrid[r][1].scale == nil && qGrid[r][4].scale == nil)
      #expect(qGrid[r][2].scale == TextScale(scale: 3, width: 2).at(column: 4, row: r))
      #expect(qGrid[r][3].scale == TextScale(scale: 3, width: 2).at(column: 5, row: r))
    }
    #expect(qGrid[2][2].scale == nil)

    // Right half of a wide char at scale 1.
    let half = try terminal(sized("w=2:x=1:c=1", "好"), columns: 4, rows: 2)
    #expect(try #require(half.screen()).cursorColumn == 1)
    let hGrid = try cells(half)
    #expect(hGrid[0][0].scale == TextScale(scale: 1, width: 2).at(column: 1, row: 0))
    #expect(hGrid[0][0].text == "好" && hGrid[0][1].scale == nil)

    // A 1-row part on the bottom row does not scroll the screen.
    let noScroll = try terminal("\u{1b}[2;1H" + sized("s=2:w=1:y=0:r=1", "A"), columns: 4, rows: 2)
    #expect(try #require(noScroll.screen()).historyRows == 0)
    #expect(try cells(noScroll)[1][0].scale == TextScale(scale: 2, width: 1).at(column: 0, row: 0))

    // Wraps as a block of width c.
    let wrap = try terminal("\u{1b}[1;4H" + sized("s=2:w=1:x=0:y=0:c=2:r=1", "A"), columns: 4, rows: 3)
    let wrapScreen = try #require(wrap.screen())
    #expect(wrapScreen.cursorRow == 1 && wrapScreen.cursorColumn == 2)
    #expect(try cells(wrap)[1][0].scale == TextScale(scale: 2, width: 1).at(column: 0, row: 0))

    // Invalid partial keys are ignored without moving cursor.
    for bad in [
      "x=1", "s=2:w=1:x=2", "s=2:w=1:y=2", "s=2:w=1:x=1:c=2", "s=2:w=1:y=1:r=2",
      "w=8:x=1", "s=8:w=1:x=1", "s=2:w=1:x=-1", "s=2:w=1:c=50", "s=2:w=1:r=8",
    ] {
      let t = try terminal(sized(bad, "A"), columns: 20, rows: 8)
      let sc = try #require(t.screen())
      let grid = try cells(t)
      #expect(sc.cursorRow == 0 && sc.cursorColumn == 0 && grid[0][0].scale == nil, "\(bad)")
    }
  }

  @Test func adjacentPartsFormSingleCharacterAndInPlaceRedrawKeepsRest() throws {
    // Parts drawn separately form one character and erase as a whole.
    let t = try terminal(
      "\u{1b}[3;2H" + sized("s=2:w=1:y=1:r=1", "A")
        + "\u{1b}[2;2H" + sized("s=2:w=1:x=0:y=0:c=1:r=1", "A")
        + "\u{1b}[2;3H" + sized("s=2:w=1:x=1:y=0:c=1:r=1", "A"),
      columns: 6, rows: 4)
    #expect(t.core.isValid())
    let before = try cells(t)
    #expect(before[1][1].text == "A" && before[1][2].text.isEmpty, "adjacent horizontal parts merge into one run")
    t.feed("\u{1b}[3;3H\u{1b}[X")
    let after = try cells(t)
    #expect(after[1][1].scale == nil && after[1][2].scale == nil && after[2][1].scale == nil && after[2][2].scale == nil)

    // Parts of different characters do NOT fuse on erase.
    let diff = try terminal(
      "\u{1b}[2;1H" + sized("s=2:w=1:y=0:r=1", "A")
        + "\u{1b}[3;1H" + sized("s=2:w=1:y=1:r=1", "B")
        + "\u{1b}[3;1H\u{1b}[X",
      columns: 6, rows: 4)
    #expect(try cells(diff)[1][0].scale != nil && cells(diff)[2][0].scale == nil)

    // Adjacent horizontal parts of different characters stay separate runs.
    let horizDiff = try terminal(
      sized("s=2:w=1:x=0:y=0:c=1:r=1", "A") + sized("s=2:w=1:x=1:y=0:c=1:r=1", "B"),
      columns: 6, rows: 3)
    #expect(horizDiff.core.isValid())
    let hdGrid = try cells(horizDiff)
    #expect(hdGrid[0][0].text == "A" && hdGrid[0][1].text == "B")
    horizDiff.feed("\u{1b}[1;2H\u{1b}[X")
    #expect(try cells(horizDiff)[0][0].text == "A" && cells(horizDiff)[0][1].scale == nil)

    // Misaligned vertical parts do NOT fuse.
    let misaligned = try terminal(
      "\u{1b}[2;1H" + sized("s=2:w=1:y=0:r=1", "A")
        + "\u{1b}[3;2H" + sized("s=2:w=1:y=1:r=1", "A")
        + "\u{1b}[3;2H\u{1b}[X",
      columns: 6, rows: 4)
    #expect(try cells(misaligned)[1][0].scale != nil && cells(misaligned)[2][1].scale == nil)

    // Redrawing same cells of same character replaces in place with new style without erasing other rows.
    let redraw = try terminal("\u{1b}[2;2H" + sized("s=2", "A"), columns: 6, rows: 4)
    redraw.feed("\u{1b}[1m\u{1b}[3;2H" + sized("s=2:w=1:y=1:r=1", "A"))
    let rGrid = try cells(redraw)
    #expect(!rGrid[1][1].style.bold && rGrid[2][1].style.bold && rGrid[2][2].style.bold)
    #expect(rGrid[1][1].scale == TextScale(scale: 2, width: 1).at(column: 0, row: 0))

    // Parts draw at cursor (erasing conflicting char rather than skipping lower rows).
    redraw.feed("\u{1b}[3;2H" + sized("s=2:w=1:y=1:r=1", "B"))
    let replaced = try cells(redraw)
    #expect(try #require(redraw.screen()).cursorColumn == 3)
    #expect(replaced[1][1].scale == nil && replaced[1][2].scale == nil)
    #expect(replaced[2][1].text == "B" && replaced[2][1].scale == TextScale(scale: 2, width: 1).at(column: 0, row: 1))

    // Complete chars and normal text still skip lower rows of standalone parts.
    let skip = try terminal(sized("s=2:w=1:y=1:r=1", "A") + "\rZ", columns: 6, rows: 3)
    let skipGrid = try cells(skip)
    #expect(skipGrid[0][0].scale == TextScale(scale: 2, width: 1).at(column: 0, row: 1))
    #expect(skipGrid[0][2].text == "Z")
  }

  @Test func partialBlockEditsShiftScrollAndCopy() throws {
    // ICH/DCH preserve intact single-line partial runs and erase split ones.
    let shift = try terminal("a" + sized("w=2:x=1:c=1", "好") + "b", columns: 6, rows: 2)
    shift.feed("\u{1b}[1;1H\u{1b}[@")
    #expect(shift.core.isValid())
    #expect(try cells(shift)[0][2].scale == TextScale(scale: 1, width: 2).at(column: 1, row: 0))
    #expect(try cells(shift)[0][2].text == "好")

    // Selection & copy: standalone bottom row copies once; unrelated row above does not suppress it.
    let solo = try terminal("top\r\n" + sized("s=2:w=1:y=1:r=1", "A"), columns: 6, rows: 3)
    #expect(try copied(solo, from: (1, 0), to: (1, 2)) == "A")
    #expect(try copied(solo, from: (0, 0), to: (1, 2)) == "top\nA")

    // Separately drawn top + bottom rows of the same char copy ONCE when both are selected.
    let joined = try terminal(
      sized("s=2:w=1:y=0:r=1", "A") + "\r\n" + sized("s=2:w=1:y=1:r=1", "A"),
      columns: 6, rows: 3)
    #expect(try copied(joined, from: (0, 0), to: (1, 2)) == "A\n")

    // Different chars stacked vertically copy BOTH.
    let stacked = try terminal(
      sized("s=2:w=1:y=0:r=1", "A") + "\r\n" + sized("s=2:w=1:y=1:r=1", "B"),
      columns: 6, rows: 3)
    #expect(try copied(stacked, from: (0, 0), to: (1, 2)) == "A\nB")
  }

  @Test func partialBlockHandoffAndRecoveryRoundTrip() throws {
    // Handoff preserves partial blocks AND per-row style changes from partial redraws.
    let source = try terminal(
      "x" + sized("s=2:w=1:y=1:r=1", "P") + "\r\n"
        + sized("s=2", "A") + "\u{1b}[1m\u{1b}[3;1H" + sized("s=2:w=1:y=1:r=1", "A") + "\u{1b}[m"
        + sized("w=2:x=1:c=1", "好"),
      columns: 10, rows: 5)
    let copy = try #require(HeadlessTerminal(columns: 10, rows: 5))
    #expect(copy.core.restoreHandoff(source.core.captureHandoff(), now: 0))
    #expect(copy.core.isValid())
    #expect(try cells(copy) == cells(source))

    // L-shaped partial block (row 0 has c=4, row 1 has x=0:c=2 and differently styled x=2:c=2).
    let lShaped = try terminal(
      sized("s=2:w=2:x=0:y=0:c=4:r=1", "W") + "\r\n"
        + sized("s=2:w=2:x=0:y=1:c=2:r=1", "W") + "\u{1b}[1m" + sized("s=2:w=2:x=2:y=1:c=2:r=1", "W") + "\u{1b}[m",
      columns: 10, rows: 4)
    let lCopy = try #require(HeadlessTerminal(columns: 10, rows: 4))
    #expect(lCopy.core.restoreHandoff(lShaped.core.captureHandoff(), now: 0))
    #expect(try cells(lCopy) == cells(lShaped))

    // Crash recovery round-trips standalone partial blocks and L-shaped blocks.
    let recSource = try terminal(
      sized("s=2:w=1:y=1:r=1", "Q") + "\r\n" + sized("w=2:x=1:c=1", "猫"),
      columns: 10, rows: 4)
    let capture = recSource.core.recoveryCapture(maximumBytes: 1 << 20)
    var recovered: String?
    while recovered == nil { recovered = capture.advance() }
    let restored = try #require(HeadlessTerminal(columns: 10, rows: 6))
    restored.core.seedRecovery(try #require(recovered))
    #expect(restored.core.isValid())
    let rGrid = try cells(restored)
    #expect(rGrid[0][0].scale == TextScale(scale: 2, width: 1).at(column: 0, row: 1) && rGrid[0][0].text == "Q")
    #expect(rGrid[1][0].scale == TextScale(scale: 1, width: 2).at(column: 1, row: 0) && rGrid[1][0].text == "猫")
  }
}
