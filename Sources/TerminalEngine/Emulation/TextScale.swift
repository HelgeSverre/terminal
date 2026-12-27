/// What one cell of scaled text (OSC 66) knows: the block it belongs to and
/// where in that block it is. The text is drawn across `columns` by `scale`
/// cells, and every cell of the block carries the same values apart from its
/// own position, so a row can be drawn, scrolled into history or erased
/// without consulting the rows around it.
package struct TextScale: Equatable, Hashable, Decodable, Sendable {
  /// Never zero: the scale occupies the low bits and is at least one. A row
  /// slot without a scalar keeps this where the scalar would be.
  package let raw: UInt32

  init?(raw: UInt32) {
    guard raw & 7 != 0 else { return nil }
    self.raw = raw
  }
  /// The block of a cell at its top left. `width` counts unscaled cells.
  init(scale: Int, width: Int, numerator: Int = 0, denominator: Int = 0, vertical: Int = 0, horizontal: Int = 0) {
    let fraction = denominator > numerator && numerator > 0
    raw = UInt32(scale) | UInt32(width) << 3
      | (fraction ? UInt32(numerator) << 6 | UInt32(denominator) << 10 | UInt32(vertical) << 14 | UInt32(horizontal) << 16 : 0)
  }
  /// Rows the block spans, and the factor its text is enlarged by: 1...7.
  package var scale: Int { Int(raw & 7) }
  /// Columns the block spans.
  package var columns: Int { scale * Int(raw >> 3 & 7) }
  /// The size of the text inside the block, as a part of the block's size.
  package var fraction: Float { denominator == 0 ? 1 : Float(numerator) / Float(denominator) }
  /// Both zero unless the text is smaller than its block.
  var numerator: Int { Int(raw >> 6 & 15) }
  var denominator: Int { Int(raw >> 10 & 15) }
  /// The block as OSC 66 states it: the keys that draw it again.
  var keys: String {
    let block = "s=\(scale):w=\(columns / scale)"
    return denominator == 0 ? block : block + ":n=\(numerator):d=\(denominator):v=\(vertical):h=\(horizontal)"
  }
  /// The OSC 66 keys for drawing a sub-rectangle of this block. Omits `x`, `y`,
  /// `c`, `r` when they cover the full block, or when `c`/`r` reach the edge.
  func keys(x: Int, y: Int, columns partColumns: Int, rows partRows: Int) -> String {
    var result = keys
    if x == 0 && y == 0 && partColumns == columns && partRows == scale { return result }
    if x > 0 { result += ":x=\(x)" }
    if y > 0 { result += ":y=\(y)" }
    if x + partColumns < columns { result += ":c=\(partColumns)" }
    if y + partRows < scale { result += ":r=\(partRows)" }
    return result
  }
  /// Whether `other` belongs to the same logical scaled block parameters
  /// (ignoring cell position `column`/`row`).
  package func hasSameBlock(as other: TextScale) -> Bool {
    (raw & 0x3ffff) == (other.raw & 0x3ffff)
  }
  /// Where smaller text sits in the block: 0 top, 1 bottom, 2 centered.
  package var vertical: Int { Int(raw >> 14 & 3) }
  /// 0 left, 1 right, 2 centered.
  package var horizontal: Int { Int(raw >> 16 & 3) }
  /// This cell's position in the block, from its top left.
  package var column: Int { Int(raw >> 18 & 63) }
  package var row: Int { Int(raw >> 24 & 7) }
  /// The cells `text` takes at the terminal's own size, a character at a
  /// time. Smaller text is drawn that wide, scaled, inside its block.
  package static func cells(of text: String) -> Int {
    TerminalText.clusters(in: text).reduce(0) { $0 + max(1, TerminalText.cellWidth(of: $1)) }
  }
  /// The same block, seen from the cell at `column`, `row` of it.
  package func at(column: Int, row: Int) -> TextScale {
    TextScale(raw: raw & 0x3ffff | UInt32(column) << 18 | UInt32(row) << 24)!
  }
}

/// A sub-rectangle of a scaled block selected by OSC 66's `x`, `y`, `c`, `r` keys.
package struct TextScalePart: Equatable, Hashable, Sendable {
  package let x: Int
  package let y: Int
  package let columns: Int
  package let rows: Int
}
