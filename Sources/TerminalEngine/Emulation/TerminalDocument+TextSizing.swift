extension TerminalDocument {
  // MARK: Scaled text (OSC 66)

  /// Whether the row the next print lands in has scaled text at or after the
  /// cursor. The scalar transaction owns that case.
  @inline(never)
  static func meetsScaledText(in screen: borrowing TerminalScreen, wraps: Bool) -> Bool {
    let row = wraps ? min(screen.rows.count - 1, screen.cursorRow + 1) : screen.cursorRow
    return screen.rows[row].firstScaledColumn(in: (wraps ? 0 : screen.cursorColumn)..<screen.rows[row].count) != nil
  }

  /// Erases scaled text that would be torn by a horizontal shift (`ICH`/`DCH`/
  /// `DECIC`/`DECDC`/`SL`/`SR`/insert-mode) of `column...right` by `count`.
  /// Multi-line characters intersecting `column...right` are erased whole;
  /// single-line characters split by the shift edges or pushed partially past
  /// `right` are erased whole so intact single-line runs shift cleanly.
  static func eraseScaledTextForShift(in rows: inout [TerminalRow], row: Int, column: Int,
                                      right: Int, count: Int, inserting: Bool) {
    guard rows.indices.contains(row) else { return }
    eraseScaledText(in: &rows, row: row, columns: column..<(right + 1), tallOnly: true)
    // Single-line scaled runs:
    if inserting {
      // Split at `column` (starts before `column`, reaches into `column...`).
      if column > 0, let run = rows[row].scaledRun(at: column), run.lowerBound < column {
        eraseScaledText(in: &rows, row: row, columns: column..<(column + 1))
      }
      // Split at the cut-off edge `right - count + 1` (would be partially pushed past `right`).
      let cutoff = right - count + 1
      if cutoff > column, cutoff <= right, let run = rows[row].scaledRun(at: cutoff), run.lowerBound < cutoff {
        eraseScaledText(in: &rows, row: row, columns: cutoff..<(cutoff + 1))
      }
    } else {
      // Deleting `column..<(column + count)`: erase any single-line run intersecting it.
      eraseScaledText(in: &rows, row: row, columns: column..<(column + count))
    }
    // Single-line run crossing `right` into cells outside the margin.
    if right + 1 < rows[row].count, let run = rows[row].scaledRun(at: right), run.upperBound > right + 1 {
      eraseScaledText(in: &rows, row: row, columns: right..<(right + 1))
    }
  }

  /// Erases every character of scaled text that has a cell in `columns` of
  /// `row`, in all the rows it spans. Only cells with matching block metadata,
  /// relative position, and text are erased, so adjacent parts of different
  /// characters are left intact.
  static func eraseScaledText(in rows: inout [TerminalRow], row: Int, columns: Range<Int>,
                              tallOnly: Bool = false) {
    guard rows.indices.contains(row) else { return }
    var column = columns.lowerBound
    while let found = rows[row].firstScaledColumn(in: column..<columns.upperBound),
          let scale = rows[row].scale(at: found) {
      column = found + 1
      if tallOnly && scale.scale == 1 { continue }
      let targetText = rows[row].scaledText(at: found)
      let top = row - scale.row, left = found - scale.column
      for line in max(0, top)..<min(rows.count, top + scale.scale) {
        var erased = false
        let low = max(0, left), high = min(rows[line].count, left + scale.columns)
        var cell = low
        while cell < high {
          if rows[line].scale(at: cell) == scale.at(column: cell - left, row: line - top),
             let run = rows[line].scaledRun(at: cell) {
            if rows[line].scaledText(at: run.lowerBound) == targetText {
              for col in run { rows[line].erase(at: col) }
              erased = true
            }
            cell = run.upperBound
          } else {
            cell += 1
          }
        }
        if erased { rows[line].revision &+= 1 }
      }
    }
  }

  /// Looks again whether either screen holds scaled text: after a block was
  /// drawn or erased, or rows came back from history.
  mutating func noteScaledText() {
    printState.scaled = (primary.rows + alternate.rows).contains { $0.firstScaledColumn(in: 0..<$0.count) != nil }
  }

  /// After rows were rewrapped or cropped: repairs wide-character pairs next
  /// to scaled cells. Partial scaled blocks (horizontal or vertical) are valid
  /// and preserved; edits that tear a block erase it up front.
  func repairScaledText(_ rows: inout [TerminalRow]) {
    for index in rows.indices { Self.repairWidePairsInPlace(&rows[index], eraseStyle: TerminalStyle()) }
  }

  /// Adds a combining character to the text of the scaled character whose
  /// placed top left cell is at `row`, `column`, in each row of it.
  static func appendToScaledText(_ scalar: Unicode.Scalar, in rows: inout [TerminalRow], row: Int, column: Int) {
    guard rows.indices.contains(row), column < rows[row].count,
          let scale = rows[row].scale(at: column),
          let anchorRun = rows[row].scaledRun(at: column),
          let targetText = rows[row].scaledText(at: anchorRun.lowerBound),
          rows[row].scalarCount(at: anchorRun.lowerBound) < 4096 else { return }
    let top = row - scale.row, left = column - scale.column
    for line in max(0, top)..<min(rows.count, top + scale.scale) {
      let low = max(0, left), high = min(rows[line].count, left + scale.columns)
      var cell = low
      var modified = false
      while cell < high {
        if rows[line].scale(at: cell) == scale.at(column: cell - left, row: line - top),
           let run = rows[line].scaledRun(at: cell) {
          if rows[line].scaledText(at: run.lowerBound) == targetText {
            rows[line].appendScalar(scalar, at: run.lowerBound)
            modified = true
          }
          cell = run.upperBound
        } else {
          cell += 1
        }
      }
      if modified { rows[line].revision &+= 1 }
    }
  }

  /// Before the rows `top...bottom` of `left...right` scroll by `count`:
  /// erases scaled characters the scroll would cut across region edges, and
  /// those leaving at an edge other than the screen's. Text leaving at the
  /// top or bottom of the screen keeps the rows that remain.
  @inline(never)
  static func eraseScaledTextCut(in screen: inout TerminalScreen, top: Int, bottom: Int,
                                 left: Int, right: Int, count: Int, up: Bool) {
    let last = screen.rows.count - 1
    guard top <= bottom, bottom <= last, left <= right else { return }
    let fullWidth = left == 0 && right == screen.rows[top].count - 1
    if fullWidth && top == 0 && bottom == last { return }
    func continuesVertically(_ rowA: Int, _ rowB: Int, at col: Int, scaleA: TextScale, expectedRowB: Int) -> Bool {
      guard screen.rows.indices.contains(rowB), col < screen.rows[rowB].count,
            screen.rows[rowB].scale(at: col) == scaleA.at(column: scaleA.column, row: expectedRowB) else { return false }
      return screen.rows[rowA].scaledText(at: col) == screen.rows[rowB].scaledText(at: col)
    }
    func erase(_ row: Int, _ columns: Range<Int>, tallOnly: Bool = true, where cut: (Int, TextScale) -> Bool) {
      var column = columns.lowerBound
      while let found = screen.rows[row].firstScaledColumn(in: column..<columns.upperBound),
            let scale = screen.rows[row].scale(at: found) {
        column = found + 1
        if (!tallOnly || scale.scale > 1) && cut(found, scale) {
          eraseScaledText(in: &screen.rows, row: row, columns: found..<(found + 1))
        }
      }
    }
    let amount = min(count, bottom - top + 1)
    let leaving = up ? top..<(top + amount) : (bottom - amount + 1)..<(bottom + 1)
    if up ? top > 0 : bottom < last {
      for row in leaving { erase(row, left..<(right + 1)) { _, _ in true } }
    }
    if top > 0 {
      erase(top, left..<(right + 1)) { col, scale in
        scale.row > 0 && continuesVertically(top, top - 1, at: col, scaleA: scale, expectedRowB: scale.row - 1)
      }
    }
    if bottom < last {
      erase(bottom, left..<(right + 1)) { col, scale in
        scale.row + 1 < scale.scale && continuesVertically(bottom, bottom + 1, at: col, scaleA: scale, expectedRowB: scale.row + 1)
      }
    }
    if !fullWidth {
      for row in top...bottom {
        if left > 0, let run = screen.rows[row].scaledRun(at: left), run.lowerBound < left {
          eraseScaledText(in: &screen.rows, row: row, columns: left..<(left + 1))
        }
        if right + 1 < screen.rows[row].count, let run = screen.rows[row].scaledRun(at: right), run.upperBound > right + 1 {
          eraseScaledText(in: &screen.rows, row: row, columns: right..<(right + 1))
        }
      }
    }
  }
  mutating func eraseScaledTextCut(in screen: inout TerminalScreen, top: Int, bottom: Int, count: Int, up: Bool) {
    guard printState.scaled else { return }
    Self.eraseScaledTextCut(in: &screen, top: top, bottom: bottom, left: 0, right: columns - 1, count: count, up: up)
  }

  /// The column after the first cells in `columns` of `row` that belong to a
  /// row of scaled text after its block's first. Text drawn here moves past
  /// them; nil when there are none.
  func columnPastScaledText(in screen: TerminalScreen, row: Int, columns: Range<Int>) -> Int? {
    var column = columns.lowerBound
    while let found = screen.rows[row].firstScaledColumn(in: column..<columns.upperBound),
          let scale = screen.rows[row].scale(at: found) {
      if scale.row > 0 { return screen.rows[row].scaledRun(at: found)?.upperBound ?? (found + 1) }
      column = found + 1
    }
    return nil
  }

  /// Whether the cells at `row`, `column` for `part` already hold the exact
  /// same cells of the same scaled character (`text` and `scale`).
  func spanHasSameScaledCells(_ text: String, scale: TextScale, part: TextScalePart,
                              in screen: TerminalScreen, row: Int, column: Int) -> Bool {
    guard printState.scaled, row >= 0, column >= 0,
          row + part.rows <= screen.rows.count, column + part.columns <= columns else { return false }
    for dy in 0..<part.rows {
      let targetRow = screen.rows[row + dy]
      for dx in 0..<part.columns {
        let cell = column + dx
        guard targetRow.scale(at: cell) == scale.at(column: part.x + dx, row: part.y + dy),
              targetRow.scaledText(at: cell) == text else { return false }
      }
    }
    return true
  }

  /// Draws `text` as one block (or sub-rectangle `part`) of scaled text with
  /// its top left cell at `row`, `column`. Each contiguous horizontal run of
  /// the character keeps `text` in its first cell; drawing over the same cells
  /// of the same character replaces them in place without erasing its other
  /// cells, and adjacent matching runs on the same row merge seamlessly.
  mutating func placeScaledText(_ text: String, scale: TextScale, part: TextScalePart? = nil,
                                in screen: inout TerminalScreen,
                                row: Int, column: Int, attributes: PrintAttributes) {
    resetPrintCluster()
    let partX = part?.x ?? 0, partY = part?.y ?? 0
    let drawCols = part?.columns ?? scale.columns, drawRows = part?.rows ?? scale.scale
    let flags: UInt8 = (attributes.protected ? 2 : 0) | (attributes.isoProtected ? 8 : 0)
    for dy in 0..<drawRows where screen.rows.indices.contains(row + dy) {
      let targetRow = row + dy
      let blockY = partY + dy
      let end = min(columns, column + drawCols)
      guard column >= 0, column < end else { return }
      // Erase any conflicting scaled character in column..<end, keeping cells
      // that already belong to the exact same position of the same character.
      var check = column
      while let found = screen.rows[targetRow].firstScaledColumn(in: check..<end),
            let existing = screen.rows[targetRow].scale(at: found) {
        let expected = scale.at(column: partX + (found - column), row: blockY)
        if existing == expected && screen.rows[targetRow].scaledText(at: found) == text {
          check = found + 1
        } else {
          Self.eraseScaledText(in: &screen.rows, row: targetRow, columns: found..<(found + 1))
          check = found + 1
        }
      }
      // Check if we continue a matching run immediately to our left.
      let mergesLeft = column > 0 && partX > 0
        && screen.rows[targetRow].scale(at: column - 1) == scale.at(column: partX - 1, row: blockY)
        && screen.rows[targetRow].scaledText(at: column - 1) == text
      // Check if a matching run immediately to our right should merge into us.
      let mergesRight = end < columns && partX + (end - column) < scale.columns
        && screen.rows[targetRow].scale(at: end) == scale.at(column: partX + (end - column), row: blockY)
        && screen.rows[targetRow].scaledText(at: end) == text
      if mergesRight {
        screen.rows[targetRow].clearScaledPayloadText(at: end)
        screen.rows[targetRow].setKind(3, at: end)
      }
      for cell in column..<end {
        let isHead = !mergesLeft && cell == column
        screen.rows[targetRow].setCell(TerminalCell(
          text: isHead ? text : "",
          kind: isHead && blockY == 0 ? 1 : 3,
          style: attributes.style, link: attributes.link, linkID: attributes.linkID, flags: flags,
          protected: attributes.protected, scale: scale.at(column: partX + (cell - column), row: blockY)), at: cell)
      }
      // Set the run head's kind accurately (2 if multi-cell on row 0, 1 if 1-cell on row 0, 3 if row > 0).
      if blockY == 0, let run = screen.rows[targetRow].scaledRun(at: column) {
        screen.rows[targetRow].setKind(run.count > 1 ? 2 : 1, at: run.lowerBound)
      }
      Self.repairWidePairsInPlace(&screen.rows[targetRow], around: column..<end, eraseStyle: attributes.style.erased())
      screen.rows[targetRow].revision &+= 1
    }
    printState.scaledText = (row, column)
    printState.scaled = true
  }
}
