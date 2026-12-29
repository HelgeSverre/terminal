#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// A bounded, immutable view of primary rows. Recovery never observes the
/// alternate screen or runs stored bytes through the escape parser.
///
/// Scaled text (OSC 66) is the one thing kept besides the characters: a
/// block is written once, from its top left cell, between three
/// noncharacters as `open keys middle text close`. They are not escape
/// codes, and restoring reads nothing but a block's size from them.
/// Unchecked Sendable: mutable cursor/buffer fields are created on the emulator
/// owner and then mutated exclusively by a single background recovery queue.
package final class TerminalRecoveryCapture: @unchecked Sendable {
  static let scaledOpen = Unicode.Scalar(0xFDD0)!, scaledMiddle = Unicode.Scalar(0xFDD1)!
  static let scaledClose = Unicode.Scalar(0xFDD2)!
  private let history: TerminalHistory
  private let primary: [TerminalRow]
  private let first: Int
  private var row: Int
  private var column = -1
  private var cellParts: [String] = []
  private var lines: [String] = []
  private var byteCount = 0
  private var exhausted = false
  package private(set) var capturedRows = 0
  private let maximumBytes: Int

  init(history: TerminalHistory, primary: [TerminalRow], limit: Int, maximumBytes: Int) {
    // Retain the two COW containers in constant time. Never materialize an
    // array of up to 50,000 rows on the interactive owner at capture start.
    self.history = history
    self.primary = primary
    self.maximumBytes = min(16 * 1024 * 1024, max(0, maximumBytes))
    let total = history.count + primary.count
    // The limit bounds history; the screen itself is always captured.
    first = max(0, history.count - limit)
    row = total - 1
    beginRow()
  }
  private func source(_ index: Int) -> TerminalRow {
    index < history.count ? history[index] : primary[index - history.count]
  }

  private func beginRow() {
    guard row >= first, byteCount < maximumBytes else { exhausted = true; return }
    let current = source(row)
    column = current.count - 1
    // Capture runs backwards. The line break is newer than every cell in
    // this row, so it gets the first byte even if only a suffix will fit.
    if !current.softWrapped {
      cellParts.append("\n")
      byteCount += 1
    }
  }

  /// At most 512 cells and approximately one millisecond per owner turn.
  /// Rows use value semantics, so output and input may proceed between turns.
  package func advance() -> String? {
    let deadline = EngineClock.uptimeNanoseconds + 1_000_000
    var units = 0
    while row >= first && !exhausted && units < 512 {
      if units.isMultiple(of: 32), EngineClock.uptimeNanoseconds >= deadline { return nil }
      units += 1
      if column >= 0 {
        let current = source(row)
        let cell = current.cell(column)
        let col = column
        column -= 1
        if let scale = cell.scale {
          guard current.hasScaledText(at: col), let run = current.scaledRun(at: col) else { continue }
          // Skip lower rows only when the row above has the exact same run
          // bounds and text (symmetric with the downward coalescing below).
          if scale.row > 0, row > first {
            let above = source(row - 1)
            if col < above.count, above.hasScaledText(at: col),
               above.scaledRun(at: col) == run,
               above.scale(at: col) == scale.at(column: scale.column, row: scale.row - 1),
               above.scaledText(at: col) == cell.text {
              continue
            }
          }
          let totalRows = history.count + primary.count
          var drawRows = 1
          while scale.row + drawRows < scale.scale, row + drawRows < totalRows {
            let below = source(row + drawRows)
            guard col < below.count, below.hasScaledText(at: col),
                  below.scaledRun(at: col) == run,
                  below.scale(at: col) == scale.at(column: scale.column, row: scale.row + drawRows),
                  below.scaledText(at: col) == cell.text else { break }
            drawRows += 1
          }
          let keys = scale.keys(x: scale.column, y: scale.row, columns: run.count, rows: drawRows)
          let value = "\(Self.scaledOpen)\(keys)\(Self.scaledMiddle)\(cell.text)\(Self.scaledClose)"
          guard value.utf8.count <= maximumBytes - byteCount else { exhausted = true; break }
          cellParts.append(value)
          byteCount += value.utf8.count
          continue
        }
        if cell.kind == 3 || cell.kind == 4 { continue }
        let value = cell.kind == 0 ? " " : cell.text
        // Only the newline has been kept so far. Padding at a hard end
        // costs nothing. A soft wrap keeps every space in the logical line.
        if !current.softWrapped, cellParts.count == 1, value == " " { continue }
        guard value.utf8.count <= maximumBytes - byteCount else { exhausted = true; break }
        cellParts.append(value)
        byteCount += value.utf8.count
      } else {
        finishRow()
        row -= 1
        beginRow()
      }
    }
    guard row < first || exhausted else { return nil }
    if !cellParts.isEmpty { finishRow() }
    return lines.reversed().joined()
  }

  private func finishRow() {
    lines.append(cellParts.reversed().joined())
    cellParts.removeAll(keepingCapacity: true)
    capturedRows += 1
  }
}
