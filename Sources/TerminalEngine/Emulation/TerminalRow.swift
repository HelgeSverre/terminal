#if !os(WASI)
import Foundation
#endif

// `TerminalCell` is the public/read projection of a terminal cell.  Rows do
// not retain one of these for every column: a String (and its ARC traffic) is
// far too expensive for the overwhelmingly scalar, blank grid.
struct TerminalStyle: Equatable {
  var foreground: UInt32 = 0; var background: UInt32 = 0; var underline: UInt32 = 0
  var flags: UInt16 = 0; var underlineKind: UInt8 = 0
  func erased() -> TerminalStyle { TerminalStyle(background: background) }
}
struct TerminalCell: Equatable {
  // 0 empty, 1 single-width lead, 2 double-width lead, 3 continuation,
  // 4 a single-column spacer left by a wide glyph that wrapped.
  var text = ""; var kind: UInt8 = 0; var style = TerminalStyle(); var link: String?
  var linkID: String? = nil
  var flags: UInt8 = 0; var protected = false
  /// Set on every cell of scaled text (OSC 66); see `TextScale`.
  var scale: TextScale? = nil
  static func erased(_ style: TerminalStyle = TerminalStyle()) -> TerminalCell {
    TerminalCell(text: "", kind: 0, style: style.erased())
  }
}

// The hot row representation: eight reference-free bytes per cell. Text is
// either the single Unicode scalar here, or an exceptional payload in the row
// dictionary below. The style is an index into the owning row's style table;
// zero is the default style, so plain rows carry no table at all.
// `hasScalar` distinguishes a real U+0000 from empty. A cell of scaled text
// has no scalar: its text is a payload, and `scalar` holds its `TextScale`.
private struct TerminalRowSlot: Equatable {
  var scalar: UInt32 = 0
  var style: UInt16 = 0
  var flags: UInt8 = 0
  // Cell kind in the low five bits; the top three record scalar presence,
  // protection, and whether the row's payload dictionary has an entry for
  // this cell. The last spares ordinary cells every dictionary probe.
  private var tag: UInt8 = 0
  private static let scalarBit: UInt8 = 0x80, protectedBit: UInt8 = 0x40, payloadBit: UInt8 = 0x20
  private static let kindMask: UInt8 = 0x1f

  init() {}
  init(scalar: UInt32 = 0, style: UInt16, hasScalar: Bool = false, kind: UInt8 = 0,
       flags: UInt8 = 0, protected: Bool = false, hasPayload: Bool = false) {
    self.scalar = scalar; self.style = style; self.flags = flags
    tag = (kind & Self.kindMask) | (hasScalar ? Self.scalarBit : 0) | (protected ? Self.protectedBit : 0)
      | (hasPayload ? Self.payloadBit : 0)
  }
  var hasPayload: Bool {
    get { tag & Self.payloadBit != 0 }
    set { tag = newValue ? tag | Self.payloadBit : tag & ~Self.payloadBit }
  }
  var kind: UInt8 {
    get { tag & Self.kindMask }
    set { tag = (tag & ~Self.kindMask) | (newValue & Self.kindMask) }
  }
  var hasScalar: Bool {
    get { tag & Self.scalarBit != 0 }
    set { tag = newValue ? tag | Self.scalarBit : tag & ~Self.scalarBit }
  }
  var protected: Bool { tag & Self.protectedBit != 0 }
  var scale: TextScale? { hasScalar ? nil : TextScale(raw: scalar) }

  // Bulk writes treat a slot as one 64-bit word whose low half is the scalar.
  // A field-by-field loop stores one cell per iteration; the word form lets
  // the compiler fill and widen with vector instructions.
  private var word: UInt64 { unsafeBitCast(self, to: UInt64.self) }

  /// UTF-8 bytes of the scalars held directly in `slots`.
  @inline(__always)
  static func scalarUTF8Bytes(in slots: UnsafeBufferPointer<TerminalRowSlot>) -> UInt64 {
    let raw = UnsafeRawBufferPointer(slots)
    // The scalar-presence mark is each word's top bit. One simple pass counts
    // the scalars and learns whether any is beyond ASCII; rows of plain ASCII,
    // the usual case, need nothing more.
    var present: UInt64 = 0, union: UInt64 = 0
    for index in 0..<slots.count {
      let word = raw.loadUnaligned(fromByteOffset: index &* 8, as: UInt64.self)
      present &+= word >> 63
      union |= word
    }
    if UInt32(truncatingIfNeeded: union) < 0x80 { return present }
    var total: UInt64 = 0
    for index in 0..<slots.count {
      let word = raw.loadUnaligned(fromByteOffset: index &* 8, as: UInt64.self)
      let scalar = UInt32(truncatingIfNeeded: word)
      let length: UInt64 = 1 + (scalar > 0x7f ? 1 : 0) + (scalar > 0x7ff ? 1 : 0) + (scalar > 0xffff ? 1 : 0)
      total &+= (word >> 63) &* length
    }
    return total
  }
  /// Sets every slot in `slots` to this value.
  func fill(_ slots: UnsafeMutableBufferPointer<TerminalRowSlot>) {
    let word = word
    let raw = UnsafeMutableRawBufferPointer(slots)
    for index in 0..<slots.count {
      raw.storeBytes(of: word, toByteOffset: index &* 8, as: UInt64.self)
    }
  }
  /// Writes one copy of this slot per byte, each carrying that byte as its scalar.
  func write(ascii bytes: UnsafeBufferPointer<UInt8>, to slots: UnsafeMutableBufferPointer<TerminalRowSlot>) {
    precondition(bytes.count <= slots.count)
    let template = word & ~UInt64(UInt32.max)
    let raw = UnsafeMutableRawBufferPointer(slots)
    for index in 0..<bytes.count {
      raw.storeBytes(of: template | UInt64(bytes[index]), toByteOffset: index &* 8, as: UInt64.self)
    }
  }
}

private struct TerminalRowPayload: Equatable {
  var text: String?
  var link: String?
  var linkID: String? = nil
  var utf8Bytes: UInt64 { UInt64(text?.utf8.count ?? 0) + UInt64(link?.utf8.count ?? 0) + UInt64(linkID?.utf8.count ?? 0) }
}

// The sparse payload owner keeps its resource charge with its entries.
// Every replacement/removal updates both atomically; scalar-only rows never
// enter this path. Reflow can therefore reserve an input generation without
// scanning every cell or retaining an uncharged history generation first.
//
// Plain multi-scalar cluster text lives in `texts` (24 bytes, one non-optional
// String) separate from rare OSC 8 hyperlink metadata in `links`. On the
// overwhelmingly common non-linked rows, `links` stays completely empty with
// zero optional link ARC traffic on write, copy, or scroll reset.
//
// Entries in both arrays are kept in column order. Printing writes left to
// right, so a new payload is nearly always an append, and a bulk overwrite
// removes one contiguous run; neither hashes anything.
private struct TerminalRowPayloads: Equatable {
  struct TextEntry: Equatable {
    var column: Int
    var text: String
  }
  struct LinkEntry: Equatable {
    var column: Int
    var link: String
    var linkID: String?
    @inline(__always) var utf8Bytes: UInt64 {
      UInt64(link.utf8.count) + UInt64(linkID?.utf8.count ?? 0)
    }
  }
  private(set) var texts: [TextEntry] = []
  private(set) var links: [LinkEntry] = []
  private(set) var utf8Bytes: UInt64 = 0
  // Distinct columns carrying either cluster text or a link.
  private(set) var count = 0
  // Reflow admission charges the capacity of the dictionary these entries
  // used to live in. That capacity grew to hold the most entries the row had
  // held at once and never shrank, so the same figure is kept here.
  private(set) var capacity = 0
  var isEmpty: Bool { count == 0 }

  static func == (lhs: TerminalRowPayloads, rhs: TerminalRowPayloads) -> Bool {
    lhs.texts == rhs.texts && lhs.links == rhs.links
  }
  @inline(__always)
  private mutating func grewCapacity() {
    if count > capacity { capacity = TerminalHistory.dictionaryCapacity(holding: count) }
  }

  /// Position of the first text entry at or right of `column`.
  @inline(__always) private func textPosition(of column: Int) -> Int {
    guard let last = texts.last, last.column >= column else { return texts.count }
    var lower = 0, upper = texts.count - 1
    while lower < upper {
      let middle = (lower + upper) / 2
      if texts[middle].column < column { lower = middle + 1 } else { upper = middle }
    }
    return lower
  }
  /// Position of the first link entry at or right of `column`.
  @inline(__always) private func linkPosition(of column: Int) -> Int {
    guard let last = links.last, last.column >= column else { return links.count }
    var lower = 0, upper = links.count - 1
    while lower < upper {
      let middle = (lower + upper) / 2
      if links[middle].column < column { lower = middle + 1 } else { upper = middle }
    }
    return lower
  }
  /// Distinct column count across two column-sorted slices.
  private static func unionCount(_ texts: ArraySlice<TextEntry>, _ links: ArraySlice<LinkEntry>) -> Int {
    var ti = texts.startIndex, li = links.startIndex, total = 0
    while ti < texts.endIndex && li < links.endIndex {
      let tc = texts[ti].column, lc = links[li].column
      if tc < lc { ti += 1 }
      else if lc < tc { li += 1 }
      else { ti += 1; li += 1 }
      total += 1
    }
    return total + (texts.endIndex - ti) + (links.endIndex - li)
  }

  @inline(__always) func text(at column: Int) -> String? {
    let position = textPosition(of: column)
    return position < texts.count && texts[position].column == column ? texts[position].text : nil
  }
  @inline(__always) func forEachLinkID(_ body: (Int, String) -> Void) {
    for entry in links {
      if let id = entry.linkID { body(entry.column, id) }
    }
  }

  subscript(_ column: Int) -> TerminalRowPayload? {
    get {
      let textPos = textPosition(of: column)
      let text = textPos < texts.count && texts[textPos].column == column ? texts[textPos].text : nil
      if links.isEmpty {
        return text.map { TerminalRowPayload(text: $0, link: nil, linkID: nil) }
      }
      let linkPos = linkPosition(of: column)
      let linkEntry = linkPos < links.count && links[linkPos].column == column ? links[linkPos] : nil
      guard text != nil || linkEntry != nil else { return nil }
      return TerminalRowPayload(text: text, link: linkEntry?.link, linkID: linkEntry?.linkID)
    }
    set {
      let textPos = textPosition(of: column)
      let hasText = textPos < texts.count && texts[textPos].column == column
      let linkPos = links.isEmpty ? 0 : linkPosition(of: column)
      let hasLink = !links.isEmpty && linkPos < links.count && links[linkPos].column == column
      let existed = hasText || hasLink
      if let newValue {
        let willExist = newValue.text != nil || newValue.link != nil
        if let newText = newValue.text {
          if hasText {
            utf8Bytes -= UInt64(texts[textPos].text.utf8.count)
            texts[textPos].text = newText
          } else {
            let entry = TextEntry(column: column, text: newText)
            if textPos == texts.count { texts.append(entry) } else { texts.insert(entry, at: textPos) }
          }
          utf8Bytes += UInt64(newText.utf8.count)
        } else if hasText {
          utf8Bytes -= UInt64(texts.remove(at: textPos).text.utf8.count)
        }
        if let newLink = newValue.link {
          let entry = LinkEntry(column: column, link: newLink, linkID: newValue.linkID)
          if hasLink {
            utf8Bytes -= links[linkPos].utf8Bytes
            links[linkPos] = entry
          } else {
            if linkPos == links.count { links.append(entry) } else { links.insert(entry, at: linkPos) }
          }
          utf8Bytes += entry.utf8Bytes
        } else if hasLink {
          utf8Bytes -= links.remove(at: linkPos).utf8Bytes
        }
        if !existed && willExist {
          count += 1
          grewCapacity()
        } else if existed && !willExist {
          count -= 1
        }
      } else if existed {
        if hasText { utf8Bytes -= UInt64(texts.remove(at: textPos).text.utf8.count) }
        if hasLink { utf8Bytes -= links.remove(at: linkPos).utf8Bytes }
        count -= 1
      }
    }
  }
  @inline(__always)
  mutating func appendTextOnly(column: Int, text: String, utf8ByteCount: Int) {
    texts.append(TextEntry(column: column, text: text))
    utf8Bytes &+= UInt64(utf8ByteCount)
    count &+= 1
    grewCapacity()
  }
  @inline(__always)
  mutating func append(column: Int, text: String, link: String?, linkID: String?) {
    if link == nil && links.isEmpty {
      if texts.isEmpty || texts[texts.count - 1].column < column {
        texts.append(TextEntry(column: column, text: text))
        utf8Bytes += UInt64(text.utf8.count)
        count += 1
        grewCapacity()
        return
      }
    }
    self[column] = TerminalRowPayload(text: text, link: link, linkID: linkID)
  }
  mutating func removeValue(forKey column: Int) { self[column] = nil }
  mutating func removeAll(keepingCapacity: Bool = false) {
    if !texts.isEmpty || !keepingCapacity { texts.removeAll(keepingCapacity: keepingCapacity) }
    if !links.isEmpty || !keepingCapacity { links.removeAll(keepingCapacity: keepingCapacity) }
    utf8Bytes = 0
    count = 0
    if !keepingCapacity { capacity = 0 }
  }
  /// Leaves every column in `range` with a payload that is only `link`, or
  /// with none when `link` is nil.
  mutating func replace(in range: Range<Int>, link: String?, linkID: String? = nil) {
    guard !range.isEmpty else { return }
    if link == nil && isEmpty { return }
    let textLower = textPosition(of: range.lowerBound), textUpper = textPosition(of: range.upperBound)
    for position in textLower..<textUpper { utf8Bytes -= UInt64(texts[position].text.utf8.count) }
    guard let link else {
      if links.isEmpty {
        if textLower < textUpper {
          texts.removeSubrange(textLower..<textUpper)
          count -= textUpper - textLower
        }
        return
      }
      let linkLower = linkPosition(of: range.lowerBound), linkUpper = linkPosition(of: range.upperBound)
      for position in linkLower..<linkUpper { utf8Bytes -= links[position].utf8Bytes }
      let removed = Self.unionCount(texts[textLower..<textUpper], links[linkLower..<linkUpper])
      if textLower < textUpper { texts.removeSubrange(textLower..<textUpper) }
      if linkLower < linkUpper { links.removeSubrange(linkLower..<linkUpper) }
      count -= removed
      return
    }
    let linkLower = linkPosition(of: range.lowerBound), linkUpper = linkPosition(of: range.upperBound)
    for position in linkLower..<linkUpper { utf8Bytes -= links[position].utf8Bytes }
    let removed = Self.unionCount(texts[textLower..<textUpper], links[linkLower..<linkUpper])
    if textLower < textUpper { texts.removeSubrange(textLower..<textUpper) }
    let template = LinkEntry(column: 0, link: link, linkID: linkID)
    links.replaceSubrange(linkLower..<linkUpper, with: range.lazy.map { LinkEntry(column: $0, link: link, linkID: linkID) })
    utf8Bytes += UInt64(range.count) * template.utf8Bytes
    count += range.count - removed
    grewCapacity()
  }
  /// Drops every payload at or right of `column`. The modeled capacity
  /// starts over from the survivors, as the rebuilt dictionary's did.
  mutating func truncate(to column: Int) {
    let textLower = textPosition(of: column)
    for position in textLower..<texts.count { utf8Bytes -= UInt64(texts[position].text.utf8.count) }
    if links.isEmpty {
      if textLower < texts.count {
        count -= texts.count - textLower
        texts.removeSubrange(textLower...)
      }
      capacity = TerminalHistory.dictionaryCapacity(holding: count)
      return
    }
    let linkLower = linkPosition(of: column)
    for position in linkLower..<links.count { utf8Bytes -= links[position].utf8Bytes }
    let removed = Self.unionCount(texts[textLower..<texts.count], links[linkLower..<links.count])
    if textLower < texts.count { texts.removeSubrange(textLower...) }
    if linkLower < links.count { links.removeSubrange(linkLower...) }
    count -= removed
    capacity = TerminalHistory.dictionaryCapacity(holding: count)
  }
  /// Gives the columns `source` shifted by `offset` the payloads of `source`.
  /// Columns outside that target keep theirs.
  mutating func move(_ source: Range<Int>, by offset: Int) {
    guard !isEmpty, !source.isEmpty else { return }
    let srcTextLower = textPosition(of: source.lowerBound), srcTextUpper = textPosition(of: source.upperBound)
    let dstTextLower = textPosition(of: source.lowerBound + offset), dstTextUpper = textPosition(of: source.upperBound + offset)
    if links.isEmpty {
      let movedTexts = texts[srcTextLower..<srcTextUpper].map {
        TextEntry(column: $0.column + offset, text: $0.text)
      }
      for position in dstTextLower..<dstTextUpper { utf8Bytes -= UInt64(texts[position].text.utf8.count) }
      for entry in movedTexts { utf8Bytes += UInt64(entry.text.utf8.count) }
      count += movedTexts.count - (dstTextUpper - dstTextLower)
      texts.replaceSubrange(dstTextLower..<dstTextUpper, with: movedTexts)
      grewCapacity()
      return
    }
    let srcLinkLower = linkPosition(of: source.lowerBound), srcLinkUpper = linkPosition(of: source.upperBound)
    let dstLinkLower = linkPosition(of: source.lowerBound + offset), dstLinkUpper = linkPosition(of: source.upperBound + offset)
    let movedCount = Self.unionCount(texts[srcTextLower..<srcTextUpper], links[srcLinkLower..<srcLinkUpper])
    let overwrittenCount = Self.unionCount(texts[dstTextLower..<dstTextUpper], links[dstLinkLower..<dstLinkUpper])
    let movedTexts = texts[srcTextLower..<srcTextUpper].map {
      TextEntry(column: $0.column + offset, text: $0.text)
    }
    let movedLinks = links[srcLinkLower..<srcLinkUpper].map {
      LinkEntry(column: $0.column + offset, link: $0.link, linkID: $0.linkID)
    }
    for position in dstTextLower..<dstTextUpper { utf8Bytes -= UInt64(texts[position].text.utf8.count) }
    for position in dstLinkLower..<dstLinkUpper { utf8Bytes -= links[position].utf8Bytes }
    for entry in movedTexts { utf8Bytes += UInt64(entry.text.utf8.count) }
    for entry in movedLinks { utf8Bytes += entry.utf8Bytes }
    texts.replaceSubrange(dstTextLower..<dstTextUpper, with: movedTexts)
    links.replaceSubrange(dstLinkLower..<dstLinkUpper, with: movedLinks)
    count += movedCount - overwrittenCount
    grewCapacity()
  }
}

// Matches the old TerminalCell ABI stride without retaining a String, link,
// or style. It is used only to reproduce Array's old capacity rounding for
// the public history-byte budget; it is never row storage.
private struct TerminalLegacyCapacityCell {
  var a: UInt64 = 0; var b: UInt64 = 0; var c: UInt64 = 0; var d: UInt64 = 0
  var e: UInt64 = 0; var f: UInt64 = 0; var g: UInt64 = 0; var h: UInt64 = 0
}
/// A row of scaled text taller than one row cannot wrap: its cells must stay
/// under one another. When the screen becomes narrower than the row, the
/// cells from `column` on, which no longer fit, wait here and return when it
/// widens. They belong to the row as it was cut, `kept`: once the row is
/// edited they are no longer its text. The document holds these by row, so
/// that a row without any carries nothing for them.
struct TerminalRowOverflow {
  let kept: TerminalRow
  let column: Int
  let cells: TerminalRow
}
private final class TerminalRowStorage {
  @exclusivity(unchecked) var slots: [TerminalRowSlot]
  @exclusivity(unchecked) var payloads = TerminalRowPayloads()
  // Non-default styles used by this row; a slot's style index is its position
  // plus one. Entries are append-only between compactions, so an index stays
  // valid for the whole of one row edit.
  @exclusivity(unchecked) var styles: [TerminalStyle]
  @exclusivity(unchecked) var logicalCapacity: Int
  @exclusivity(unchecked) var detachCapacity: Int
  init(slots: [TerminalRowSlot], payloads: TerminalRowPayloads = TerminalRowPayloads(),
       styles: [TerminalStyle] = [], logicalCapacity: Int, detachCapacity: Int) {
    self.slots = slots; self.payloads = payloads; self.styles = styles
    self.logicalCapacity = logicalCapacity; self.detachCapacity = detachCapacity
  }
  /// A blank row whose every cell carries `style` (already reduced to its erased form).
  convenience init(blankColumns columns: Int, style: TerminalStyle, logicalCapacity: Int) {
    let plain = style == TerminalStyle()
    self.init(slots: Array(repeating: TerminalRowSlot(style: plain ? 0 : 1), count: columns),
              styles: plain ? [] : [style], logicalCapacity: logicalCapacity, detachCapacity: logicalCapacity)
  }
  @inline(__always) func compactStylesIfNeeded() {
    if styles.count >= 64 { compactStyles() }
  }
  @inline(__always) func style(_ index: UInt16) -> TerminalStyle {
    index == 0 ? TerminalStyle() : styles[Int(index) - 1]
  }
  @inline(__always) func payload(at index: Int) -> TerminalRowPayload? {
    slots[index].hasPayload ? payloads[index] : nil
  }
  /// Replaces one cell together with its exceptional payload, if any. Every
  /// single-cell write goes through here so the slot's payload mark stays exact.
  @inline(__always) func setSlot(_ slot: TerminalRowSlot, payload: TerminalRowPayload?, at index: Int) {
    var slot = slot
    if let payload {
      payloads[index] = payload
      slot.hasPayload = true
    } else {
      if slots[index].hasPayload { payloads.removeValue(forKey: index) }
      slot.hasPayload = false
    }
    slots[index] = slot
  }
  /// Prepares `range` for a bulk overwrite: every cell gets `link`, or loses its payload.
  @inline(__always) func replacePayloads(in range: Range<Int>, link: String?, linkID: String? = nil) {
    if payloads.isEmpty && link == nil { return }
    payloads.replace(in: range, link: link, linkID: linkID)
  }
  /// Index for `style`, appended when this row has not used it yet. Recently
  /// added styles are searched first: consecutive writes usually share one.
  @inline(__always)
  func intern(_ style: TerminalStyle) -> UInt16 {
    if style == TerminalStyle() { return 0 }
    var index = styles.count
    while index > 0 {
      if styles[index - 1] == style { return UInt16(index) }
      index -= 1
    }
    styles.append(style)
    return UInt16(styles.count)
  }
  /// Drops styles no cell uses once overwritten entries dominate the table.
  /// Runs only at the start of an edit, never between `intern` and its use.
  private func compactStyles() {
    guard styles.count >= 2 * slots.count else { return }
    var remap = [UInt16](repeating: 0, count: styles.count + 1)
    var kept: [TerminalStyle] = []
    for index in slots.indices {
      let old = Int(slots[index].style)
      guard old != 0 else { continue }
      if remap[old] == 0 { kept.append(styles[old - 1]); remap[old] = UInt16(kept.count) }
      slots[index].style = remap[old]
    }
    styles = kept
  }
  /// Fills every cell with a blank of `style` and forgets all other styles.
  func reset(style: TerminalStyle) {
    let plain = style == TerminalStyle()
    if !styles.isEmpty { styles.removeAll(keepingCapacity: true) }
    if !plain { styles.append(style) }
    slots.withUnsafeMutableBufferPointer { TerminalRowSlot(style: plain ? 0 : 1).fill($0) }
    if !payloads.isEmpty { payloads.removeAll(keepingCapacity: true) }
  }
}

struct TerminalRow: Equatable {
  private static let asciiStrings: [String] = (UInt32(0x20)...UInt32(0x7e)).map {
    String(Unicode.Scalar($0)!)
  }

  // Value-only observation: private reflow copies cannot invalidate live
  // selection, and no row retains a selection object or page generation.
  struct SelectionObservation {
    let generation: UInt64
    var columns: Range<Int>
    let observesSoftEdge: Bool
    var additionalColumns: [Range<Int>]? = nil
    var overwritten = false
    var changedSoftEdge = false
    mutating func write(_ range: Range<Int>) {
      guard !overwritten else { return }
      if columns.overlaps(range) { overwritten = true; return }
      guard let intervals = additionalColumns else { return }
      var lower = 0, upper = intervals.count
      while lower < upper {
        let middle = lower + (upper - lower) / 2
        if intervals[middle].upperBound <= range.lowerBound { lower = middle + 1 }
        else { upper = middle }
      }
      if lower < intervals.count && intervals[lower].overlaps(range) { overwritten = true }
    }
    mutating func softEdgeChanged() { if observesSoftEdge { changedSoftEdge = true } }
    // Reflow supplies monotonically ordered intervals. Keep the common
    // single interval allocation-free; coalesce adjacent selected runs.
    mutating func include(_ range: Range<Int>) {
      if additionalColumns == nil && range.lowerBound <= columns.upperBound {
        columns = columns.lowerBound..<max(columns.upperBound, range.upperBound)
      } else if let last = additionalColumns?.last, range.lowerBound <= last.upperBound {
        additionalColumns![additionalColumns!.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
      } else {
        if additionalColumns == nil { additionalColumns = [] }
        additionalColumns!.append(range)
      }
    }
    var allocationBytes: UInt64 { UInt64(additionalColumns?.capacity ?? 0) * UInt64(MemoryLayout<Range<Int>>.stride) }
  }
  var id: UInt64; var revision: UInt64
  var softWrapped = false {
    didSet { if oldValue != softWrapped, observation != nil { selectionObservation?.softEdgeChanged() } }
  }
  // Rows move on every scroll, and few are ever observed. Keeping the
  // observation behind one reference halves the row; the box is never mutated
  // after it is installed, so a copied row still observes independently.
  private final class ObservationBox {
    let value: SelectionObservation
    init(_ value: SelectionObservation) { self.value = value }
  }
  private var observation: ObservationBox?
  var selectionObservation: SelectionObservation? {
    get { observation?.value }
    set { observation = newValue.map(ObservationBox.init) }
  }
  /// The row's stride before the observation was boxed. Reflow admission keeps
  /// charging it so existing budget decisions do not move.
  static let admissionStride = 80
  private mutating func observeSelectionWrite(_ range: Range<Int>) {
    guard let current = observation?.value, !current.overwritten else { return }
    var updated = current
    updated.write(range)
    if updated.overwritten { observation = ObservationBox(updated) }
  }
  private var storage: TerminalRowStorage
  // `slots.capacity` is deliberately not the history contract: Swift rounds
  // Array capacity by element stride. Preserve the former 64-byte rich-cell
  // capacity independently without retaining a parallel rich-cell grid.

  init(id: UInt64 = 0, revision: UInt64 = 0, cells: [TerminalCell]) {
    self.id = id; self.revision = revision
    var slots: [TerminalRowSlot] = []
    // Keep the old array-capacity budget observable to history admission when
    // a caller supplies a deliberately over-reserved rich fixture.
    slots.reserveCapacity(cells.capacity)
    slots.append(contentsOf: repeatElement(TerminalRowSlot(), count: cells.count))
    self.storage = TerminalRowStorage(slots: slots, logicalCapacity: cells.capacity, detachCapacity: Self.blankLogicalCapacity(columns: cells.count))
    for (index, cell) in cells.enumerated() { setCell(cell, at: index) }
  }
  private init(id: UInt64, storage: TerminalRowStorage) {
    self.id = id; self.revision = 0; self.softWrapped = false; self.storage = storage
  }
  init(columns: Int, logicalCellCapacity: Int? = nil) {
    id = 0; revision = 0
    let capacity = logicalCellCapacity ?? Self.blankLogicalCapacity(columns: columns)
    // Fresh blank rows are already calibrated by their document geometry;
    // reuse that shape for a later COW detach rather than calibrating again.
    storage = TerminalRowStorage(slots: Array(repeating: TerminalRowSlot(), count: columns), logicalCapacity: capacity, detachCapacity: capacity)
  }
  static func erased(columns: Int, logicalCellCapacity: Int, style: TerminalStyle, id: UInt64 = 0) -> TerminalRow {
    TerminalRow(id: id, storage: TerminalRowStorage(blankColumns: columns, style: style.erased(),
                                                     logicalCapacity: logicalCellCapacity))
  }
  mutating func resetForReuse(columns: Int, logicalCellCapacity: Int,
                              style: TerminalStyle, id: UInt64) {
    selectionObservation = nil
    if storage.slots.count != columns || !isKnownUniquelyReferenced(&storage) {
      storage = TerminalRowStorage(blankColumns: columns, style: style.erased(),
                                   logicalCapacity: logicalCellCapacity)
      self.id = id; revision = 0; softWrapped = false
      return
    }
    storage.reset(style: style.erased())
    storage.logicalCapacity = logicalCellCapacity
    storage.detachCapacity = logicalCellCapacity
    self.id = id; revision = 0; softWrapped = false
  }

  // Read-only rich projection for publication, search, and compatibility at
  // the Core boundary. It retains value/COW snapshots of the two stores and
  // constructs a cell only for the requested subscript; editing must use the
  // narrow operations below and never retain this projection across mutation.
  struct Cells: RandomAccessCollection {
    typealias Index = Int
    typealias Element = TerminalCell
    private let storage: TerminalRowStorage
    fileprivate init(storage: TerminalRowStorage) {
      self.storage = storage
    }
    var startIndex: Int { storage.slots.startIndex }
    var endIndex: Int { storage.slots.endIndex }
    subscript(position: Int) -> TerminalCell {
      let slot = storage.slots[position]
      return TerminalRow.project(slot, storage.style(slot.style), storage.payload(at: position))
    }
  }
  var cells: Cells { Cells(storage: storage) }
  var count: Int { storage.slots.count }
  var payloadCount: Int { storage.payloads.count }
  var retainedCellCapacity: Int { storage.logicalCapacity }

  @inline(__always)
  private static func cellStyle(for style: TerminalStyle, palette: TerminalPalette) -> CellStyle {
    let resolved = palette.presentationStyle(style)
    let flags = resolved.flags
    return CellStyle(
      foreground: TerminalColor(packed: resolved.foreground),
      background: TerminalColor(packed: resolved.background),
      underline_color: TerminalColor(packed: resolved.underline),
      underline: Int(resolved.underlineKind),
      bold: flags & 1 != 0, faint: flags & 2 != 0, italic: flags & 4 != 0,
      inverse: flags & 8 != 0, conceal: flags & 16 != 0, strike: flags & 32 != 0,
      overline: flags & 64 != 0, blink: flags & 128 != 0)
  }

  /// Projects all slots directly to `CellSnapshot` values, resolving each
  /// distinct row style once and reusing pre-interned strings for printable ASCII.
  func snapshotCells(palette: TerminalPalette) -> [CellSnapshot]? {
    let defaultStyle = Self.cellStyle(for: TerminalStyle(), palette: palette)
    let resolvedStyles: [CellStyle]
    if storage.styles.isEmpty {
      resolvedStyles = []
    } else {
      var table: [CellStyle] = []
      table.reserveCapacity(storage.styles.count + 1)
      table.append(defaultStyle)
      for style in storage.styles {
        table.append(Self.cellStyle(for: style, palette: palette))
      }
      resolvedStyles = table
    }
    let textEntries = storage.payloads.texts
    let linkEntries = storage.payloads.links
    let hasLinks = !linkEntries.isEmpty
    var textCursor = 0
    var linkCursor = 0
    return storage.slots.withUnsafeBufferPointer { slots -> [CellSnapshot]? in
      var cells: [CellSnapshot] = []
      cells.reserveCapacity(slots.count)
      for index in 0..<slots.count {
        let slot = slots[index]
        guard let kind = CellKind(rawValue: slot.kind) else { return nil }
        let style = slot.style == 0 ? defaultStyle : resolvedStyles[Int(slot.style)]
        var payloadText: String? = nil
        var link: String? = nil
        var linkID: String? = nil
        if slot.hasPayload {
          while textCursor < textEntries.count && textEntries[textCursor].column < index {
            textCursor += 1
          }
          if textCursor < textEntries.count && textEntries[textCursor].column == index {
            payloadText = textEntries[textCursor].text
            textCursor += 1
          }
          if hasLinks {
            while linkCursor < linkEntries.count && linkEntries[linkCursor].column < index {
              linkCursor += 1
            }
            if linkCursor < linkEntries.count && linkEntries[linkCursor].column == index {
              let entry = linkEntries[linkCursor]
              link = entry.link
              linkID = entry.linkID
              linkCursor += 1
            }
          }
        }
        let text: String
        if let payloadText {
          text = payloadText
        } else if slot.hasScalar {
          let rawScalar = slot.scalar
          if rawScalar &- 0x20 < 0x5f {
            text = Self.asciiStrings[Int(rawScalar &- 0x20)]
          } else if let scalar = Unicode.Scalar(rawScalar) {
            text = String(scalar)
          } else {
            text = ""
          }
        } else {
          text = ""
        }
        cells.append(CellSnapshot(text: text, kind: kind, style: style,
                                  link: link, linkID: linkID, flags: Int(slot.flags), scale: slot.scale))
      }
      return cells
    }
  }

  /// Inspect the leading scalar without projecting styles, links or a String
  /// for ordinary cells. Graphics scans use this to skip non-placeholder text.
  func starts(with scalar: UInt32, at index: Int) -> Bool {
    let slot = storage.slots[index]
    if slot.hasScalar { return slot.scalar == scalar }
    guard slot.hasPayload else { return false }
    return storage.payloads.text(at: index)?.unicodeScalars.first?.value == scalar
  }

  func cell(_ index: Int) -> TerminalCell {
    let slot = storage.slots[index]
    return Self.project(slot, storage.style(slot.style), storage.payload(at: index))
  }
  private static func project(_ slot: TerminalRowSlot, _ style: TerminalStyle,
                              _ payload: TerminalRowPayload?) -> TerminalCell {
    let text: String
    if let payloadText = payload?.text { text = payloadText }
    else if slot.hasScalar, let scalar = Unicode.Scalar(slot.scalar) { text = String(scalar) }
    else { text = "" }
    return TerminalCell(text: text, kind: slot.kind, style: style,
                        link: payload?.link, linkID: payload?.linkID, flags: slot.flags, protected: slot.protected,
                        scale: slot.scale)
  }
  private mutating func ensureUniqueForCellEdit() {
    if !isKnownUniquelyReferenced(&storage) {
      storage = TerminalRowStorage(slots: storage.slots, payloads: storage.payloads, styles: storage.styles,
                                   logicalCapacity: storage.detachCapacity,
                                   detachCapacity: storage.detachCapacity)
    }
    storage.compactStylesIfNeeded()
  }
  /// Whether this row still holds the cells `other` does: the same row,
  /// not edited since.
  func hasCells(of other: TerminalRow) -> Bool {
    id == other.id && (storage === other.storage || (storage.slots == other.storage.slots
      && storage.styles == other.storage.styles && storage.payloads == other.storage.payloads))
  }
  /// Where to cut this row for a screen `limit` columns wide: at `limit`, or
  /// before the scaled text or wide character that would straddle it.
  func cut(atMost limit: Int) -> Int {
    guard limit < count else { return count }
    if let run = scaledRun(at: limit) { return run.lowerBound }
    return limit > 0 && kind(at: limit) == 3 ? limit - 1 : limit
  }

  mutating func setCell(_ cell: TerminalCell, at index: Int) {
    observeSelectionWrite(index..<(index + 1))
    ensureUniqueForCellEdit()
    var slot = TerminalRowSlot(scalar: 0, style: storage.intern(cell.style), hasScalar: false,
                               kind: cell.kind, flags: cell.flags, protected: cell.protected)
    var payload = TerminalRowPayload(text: nil, link: cell.link, linkID: cell.linkID)
    let scalars = cell.text.unicodeScalars
    if let scale = cell.scale {
      slot.scalar = scale.raw
      if !cell.text.isEmpty { payload.text = cell.text }
    } else if scalars.count == 1, let scalar = scalars.first {
      slot.scalar = scalar.value
      slot.hasScalar = true
    } else if !cell.text.isEmpty {
      payload.text = cell.text
    }
    storage.setSlot(slot, payload: payload.text != nil || payload.link != nil ? payload : nil, at: index)
  }

  mutating func setScalar(_ scalar: Unicode.Scalar, at index: Int, kind: UInt8,
                          style: TerminalStyle, link: String?, linkID: String? = nil, flags: UInt8, protected: Bool) {
    observeSelectionWrite(index..<(index + 1))
    ensureUniqueForCellEdit()
    let slot = TerminalRowSlot(scalar: scalar.value, style: storage.intern(style), hasScalar: true,
                               kind: kind, flags: flags, protected: protected)
    storage.setSlot(slot, payload: link.map { TerminalRowPayload(text: nil, link: $0, linkID: linkID) }, at: index)
  }

  /// Re-forms the cells of a multi-scalar cluster after it gained a scalar:
  /// its lead, and its continuation when it is two cells wide. The cluster's
  /// text follows in one `setClusterText` once the print transaction has seen
  /// its last scalar; until then the lead's text is stale.
  mutating func reformCluster(at index: Int, wide: Bool, style: TerminalStyle, link: String?, linkID: String? = nil,
                              flags: UInt8, protected: Bool) {
    let width = wide ? 2 : 1
    guard index >= 0, index + width <= storage.slots.count else { return }
    clearPairHalves(outside: index..<(index + width), eraseStyle: style.erased())
    observeSelectionWrite(index..<(index + 1))
    ensureUniqueForCellEdit()
    let styleIndex = storage.intern(style)
    storage.slots[index] = TerminalRowSlot(style: styleIndex, kind: wide ? 2 : 1, flags: flags,
                                           protected: protected, hasPayload: storage.slots[index].hasPayload)
    if wide {
      observeSelectionWrite((index + 1)..<(index + 2))
      storage.setSlot(TerminalRowSlot(style: styleIndex, kind: 3, flags: flags & ~UInt8(1), protected: protected),
                      payload: link.map { TerminalRowPayload(text: nil, link: $0, linkID: linkID) }, at: index + 1)
    }
    revision &+= 1
  }
  /// Reads the cell a cluster is about to grow from: its attributes, and its
  /// text as scalars in `scalars`.
  func clusterLead(at index: Int, scalars: inout [Unicode.Scalar]) -> TerminalDocument.ClusterLead {
    let slot = storage.slots[index]
    let payload = storage.payload(at: index)
    scalars.removeAll(keepingCapacity: true)
    if let text = payload?.text {
      for scalar in text.unicodeScalars { scalars.append(scalar) }
    } else if slot.hasScalar, let scalar = Unicode.Scalar(slot.scalar) {
      scalars.append(scalar)
    }
    return TerminalDocument.ClusterLead(style: storage.style(slot.style), link: payload?.link, linkID: payload?.linkID, flags: slot.flags,
                                        protected: slot.protected, wide: slot.kind == 2)
  }
  mutating func setClusterText(_ text: String, link: String?, linkID: String? = nil, at index: Int) {
    ensureUniqueForCellEdit()
    storage.payloads[index] = TerminalRowPayload(text: text, link: link, linkID: linkID)
    storage.slots[index].hasPayload = true
  }
  mutating func erase(at index: Int, style: TerminalStyle = TerminalStyle()) {
    observeSelectionWrite(index..<(index + 1))
    ensureUniqueForCellEdit()
    storage.setSlot(TerminalRowSlot(style: storage.intern(style.erased())), payload: nil, at: index)
  }
  mutating func copyCell(from source: TerminalRow, at sourceIndex: Int, to index: Int) {
    observeSelectionWrite(index..<(index + 1))
    ensureUniqueForCellEdit()
    var slot = source.storage.slots[sourceIndex]
    slot.style = storage.intern(source.storage.style(slot.style))
    storage.setSlot(slot, payload: source.storage.payload(at: sourceIndex), at: index)
  }
  // Width-one stored cells and intact unclipped wide pairs can move together
  // without Unicode reclassification or changing any style/link/protection
  // metadata, and so can the cells of scaled text. Clipped wide atoms and
  // boundary-straddling wide pairs remain with the reflow atom owner.
  func unchangedReflowRun(from start: Int, until limit: Int) -> Range<Int> {
    let end = storage.slots.withUnsafeBufferPointer { slots -> Int in
      let bound = min(limit, slots.count)
      var pos = start
      while pos < bound {
        let slot = slots[pos]
        // Ordinary text first: nearly every cell is one.
        if slot.hasScalar {
          let kind = slot.kind
          if kind == 1 && (slot.flags & 1) == 0 {
            pos &+= 1
            continue
          }
          if kind == 2 && (slot.flags & 1) == 0 && pos &+ 1 < bound {
            let next = slots[pos &+ 1]
            if next.kind == 3 && !next.hasScalar && next.scalar == 0 && !next.hasPayload && (next.flags & 1) == 0 {
              pos &+= 2
              continue
            }
          }
          break
        } else if slot.scale != nil {
          // Scaled text moves whole by horizontal run: a run that would not all
          // fit is left to the atom owner, which wraps before it (or drops it if
          // wider than the screen).
          guard hasScaledText(at: pos), let run = scaledRun(at: pos)?.count, pos + run <= bound else { break }
          pos &+= run
        } else if slot.kind == 1 && (slot.flags & 1) == 0 {
          pos &+= 1
        } else if slot.kind == 2 && (slot.flags & 1) == 0 && pos &+ 1 < bound {
          let next = slots[pos &+ 1]
          if next.kind == 3 && !next.hasScalar && next.scalar == 0 && !next.hasPayload && (next.flags & 1) == 0 {
            pos &+= 2
          } else {
            break
          }
        } else {
          break
        }
      }
      return pos
    }
    return start..<end
  }

  /// Fast-path packing-plan scan for a row with no scaled text and no
  /// cursor/saved/prompt/selection boundaries inside it.
  func planSimpleReflow(
    end: Int,
    targetColumns: Int,
    plannedColumn: inout Int,
    plannedPayloadBytes: inout UInt64,
    plannedSparseCells: inout Int,
    onWrap: (UInt64, Int) -> Void
  ) {
    let hasPayloads = !storage.payloads.isEmpty
    storage.slots.withUnsafeBufferPointer { slots in
      let bound = min(end, slots.count)
      var cell = 0
      while cell < bound {
        let slot = slots[cell]
        let kind = slot.kind
        if kind == 3 || kind == 4 {
          cell &+= 1
          continue
        }
        let nominal = (kind == 2 || (slot.flags & 1) != 0) ? 2 : 1
        let width = nominal < targetColumns ? nominal : targetColumns
        if plannedColumn &+ width > targetColumns {
          onWrap(plannedPayloadBytes, plannedSparseCells)
          plannedColumn = 0
          plannedPayloadBytes = 0
          plannedSparseCells = 0
        }
        if kind != 0 {
          if !hasPayloads || !slot.hasPayload {
            if slot.hasScalar {
              plannedPayloadBytes &+= UInt64(Self.utf8Length(of: slot.scalar))
            }
            if width == 2 && hasPayloads && kind == 2 && cell &+ 1 < slots.count && slots[cell &+ 1].kind == 3 && slots[cell &+ 1].hasPayload {
              let cont = reflowCellStorage(at: cell &+ 1)
              plannedPayloadBytes &+= cont.linkBytes
              if cont.hasLink { plannedSparseCells &+= 1 }
            }
          } else {
            let st = reflowCellStorage(at: cell)
            plannedPayloadBytes &+= st.textBytes &+ st.linkBytes
            if st.sparse { plannedSparseCells &+= 1 }
            if width == 2 {
              let cont = (kind == 2 && cell &+ 1 < slots.count && slots[cell &+ 1].kind == 3)
                ? reflowCellStorage(at: cell &+ 1) : st
              plannedPayloadBytes &+= cont.linkBytes
              if cont.hasLink { plannedSparseCells &+= 1 }
            }
          }
        }
        plannedColumn &+= width
        cell &+= (kind == 2 ? 2 : 1)
      }
    }
  }

  /// One past the rightmost column carrying either non-empty content or a
  /// non-default background color. Scans right-to-left directly on packed slots.
  var reflowExtent: Int {
    let styles = storage.styles
    return storage.slots.withUnsafeBufferPointer { slots -> Int in
      var i = slots.count &- 1
      while i >= 0 {
        let slot = slots[i]
        if slot.kind != 0 || (slot.style != 0 && styles[Int(slot.style) &- 1].background != 0) {
          return i &+ 1
        }
        i &-= 1
      }
      return 0
    }
  }
  /// The cells that must stay together from `index` on when rows are
  /// rewrapped to `columns`: a horizontal run of scaled text from its head
  /// cell when it fits in `columns`, and otherwise one.
  func reflowRun(at index: Int, fitting columns: Int) -> Int {
    guard hasScaledText(at: index), let run = scaledRun(at: index), run.count <= columns else { return 1 }
    return run.count
  }
  /// Fills this blank row as row `line` of the scaled text whose first rows
  /// are in `head`: the same blocks, in the same columns.
  mutating func setLaterRow(_ line: Int, of head: TerminalRow) {
    for column in 0..<min(count, head.count) {
      guard let scale = head.scale(at: column), scale.row == 0, line < scale.scale else { continue }
      var cell = head.cell(column)
      cell.kind = 3
      cell.scale = scale.at(column: scale.column, row: line)
      setCell(cell, at: column)
    }
  }
  mutating func copyCells(from source: TerminalRow, range: Range<Int>, to destination: Int) {
    guard !range.isEmpty else { return }
    ensureUniqueForCellEdit()
    let count = range.count
    let target = destination..<(destination + count)
    observeSelectionWrite(target)
    // Style indices are row-local: translate each source index once per run.
    let srcStorage = source.storage
    let dstStorage = storage
    if srcStorage.payloads.isEmpty && dstStorage.payloads.isEmpty {
      var sourceStyle: UInt16 = 0
      var targetStyle: UInt16 = 0
      let lower = range.lowerBound
      srcStorage.slots.withUnsafeBufferPointer { srcSlots in
        dstStorage.slots.withUnsafeMutableBufferPointer { dstSlots in
          for offset in 0..<count {
            var slot = srcSlots[lower &+ offset]
            if slot.style != sourceStyle {
              sourceStyle = slot.style
              targetStyle = sourceStyle == 0 ? 0 : dstStorage.intern(srcStorage.style(sourceStyle))
            }
            slot.style = targetStyle
            dstSlots[destination &+ offset] = slot
          }
        }
      }
      return
    }
    var sourceStyle: UInt16 = 0, targetStyle: UInt16 = 0
    for offset in 0..<count {
      var slot = srcStorage.slots[range.lowerBound + offset]
      if slot.style != sourceStyle {
        sourceStyle = slot.style
        targetStyle = dstStorage.intern(srcStorage.style(sourceStyle))
      }
      slot.style = targetStyle
      dstStorage.setSlot(slot, payload: srcStorage.payload(at: range.lowerBound + offset), at: destination + offset)
    }
  }
  mutating func setKind(_ kind: UInt8, at index: Int) { observeSelectionWrite(index..<(index + 1)); ensureUniqueForCellEdit(); storage.slots[index].kind = kind }
  mutating func setFlags(_ flags: UInt8, at index: Int) { observeSelectionWrite(index..<(index + 1)); ensureUniqueForCellEdit(); storage.slots[index].flags = flags }
  mutating func addFlags(_ flags: UInt8, at index: Int) { observeSelectionWrite(index..<(index + 1)); ensureUniqueForCellEdit(); storage.slots[index].flags |= flags }
  mutating func clearText(at index: Int) {
    observeSelectionWrite(index..<(index + 1))
    ensureUniqueForCellEdit(); storage.slots[index].scalar = 0
    storage.slots[index].hasScalar = false
    if var payload = storage.payload(at: index) {
      payload.text = nil
      if payload.link != nil { storage.payloads[index] = payload }
      else { storage.payloads.removeValue(forKey: index); storage.slots[index].hasPayload = false }
    }
  }
  func kind(at index: Int) -> UInt8 { storage.slots[index].kind }
  func flags(at index: Int) -> UInt8 { storage.slots[index].flags }
  func style(at index: Int) -> TerminalStyle { storage.style(storage.slots[index].style) }
  func isProtected(at index: Int) -> Bool { storage.slots[index].protected }
  func isISOProtected(at index: Int) -> Bool { storage.slots[index].flags & 8 != 0 }
  func scale(at index: Int) -> TextScale? { storage.slots[index].scale }
  /// Reflow moves the cells of scaled text one by one, as they are.
  func reflowKind(at index: Int) -> UInt8 { storage.slots[index].scale == nil ? storage.slots[index].kind : 1 }
  /// The first column in `range` holding scaled text. Each row of scaled
  /// text keeps the text in a payload, so a row without payloads has none.
  func firstScaledColumn(in range: Range<Int>) -> Int? {
    guard !storage.payloads.isEmpty else { return nil }
    return storage.slots.withUnsafeBufferPointer { slots in
      (max(0, range.lowerBound)..<min(slots.count, range.upperBound)).first { slots[$0].scale != nil }
    }
  }
  /// Whether any scaled text here spans more than this row.
  var hasTallScaledText: Bool {
    guard !storage.payloads.isEmpty else { return false }
    return storage.slots.contains { ($0.scale?.scale ?? 1) > 1 }
  }
  /// Whether `index` is the head cell of a horizontal scaled-text run (carries
  /// non-empty payload text). Every horizontal run of scaled text keeps its
  /// text on its leftmost cell and empty text on its continuation cells.
  func hasScaledText(at index: Int) -> Bool {
    guard index >= 0, index < storage.slots.count else { return false }
    let slot = storage.slots[index]
    guard slot.scale != nil, slot.hasPayload else { return false }
    return storage.payloads.text(at: index).map { !$0.isEmpty } ?? false
  }
  /// The text of the scaled-text run containing `column`, or nil if `column`
  /// is not scaled text.
  func scaledText(at column: Int) -> String? {
    guard let run = scaledRun(at: column) else { return nil }
    return storage.payloads.text(at: run.lowerBound)
  }
  /// Removes only the payload text from a scaled cell (preserving `scale`,
  /// style, and link) when it merges into an adjacent run on the left.
  mutating func clearScaledPayloadText(at index: Int) {
    observeSelectionWrite(index..<(index + 1))
    ensureUniqueForCellEdit()
    if var payload = storage.payload(at: index) {
      payload.text = nil
      if payload.link != nil { storage.payloads[index] = payload }
      else { storage.payloads.removeValue(forKey: index); storage.slots[index].hasPayload = false }
    }
  }
  /// The cells of scaled text around `column` that belong together in this
  /// row: neighbours of one character, each in its place, starting at the run
  /// head carrying the text and stopping before any new run head.
  func scaledRun(at column: Int) -> Range<Int>? {
    guard column >= 0, column < count, let scale = scale(at: column) else { return nil }
    var lower = column
    while !hasScaledText(at: lower), lower > 0, scale.column - (column - lower) > 0,
          self.scale(at: lower - 1) == scale.at(column: scale.column - (column - lower) - 1, row: scale.row) {
      lower -= 1
    }
    var upper = column + 1
    while upper < count, scale.column + (upper - column) < scale.columns,
          !hasScaledText(at: upper),
          self.scale(at: upper) == scale.at(column: scale.column + (upper - column), row: scale.row) {
      upper += 1
    }
    return lower..<upper
  }
  func scalarCount(at index: Int) -> Int {
    let slot = storage.slots[index]
    if slot.hasPayload, let text = storage.payloads.text(at: index) { return text.unicodeScalars.count }
    return slot.hasScalar ? 1 : 0
  }
  mutating func appendScalar(_ scalar: Unicode.Scalar, at index: Int) {
    var cell = cell(index)
    cell.text.unicodeScalars.append(scalar)
    setCell(cell, at: index)
  }
  mutating func truncate(to newCount: Int) {
    if newCount < count { observeSelectionWrite(newCount..<count) }
    let next = Self.legacyCapacity(existingCount: storage.slots.count, capacity: storage.logicalCapacity, truncatingTo: newCount)
    if !isKnownUniquelyReferenced(&storage) { storage = TerminalRowStorage(slots: storage.slots, payloads: storage.payloads, styles: storage.styles, logicalCapacity: storage.logicalCapacity, detachCapacity: storage.detachCapacity) }
    storage.logicalCapacity = next; storage.detachCapacity = Self.blankLogicalCapacity(columns: newCount)
    storage.slots = Array(storage.slots.prefix(newCount))
    storage.payloads.truncate(to: newCount)
  }
  mutating func appendBlanks(_ count: Int) {
    guard count > 0 else { return }
    let next = Self.legacyCapacity(existingCount: storage.slots.count, capacity: storage.logicalCapacity, appending: count)
    if !isKnownUniquelyReferenced(&storage) { storage = TerminalRowStorage(slots: storage.slots, payloads: storage.payloads, styles: storage.styles, logicalCapacity: storage.logicalCapacity, detachCapacity: storage.detachCapacity) }
    storage.logicalCapacity = next; storage.detachCapacity = Self.blankLogicalCapacity(columns: storage.slots.count + count)
    storage.slots.append(contentsOf: repeatElement(TerminalRowSlot(), count: count))
  }
  mutating func copyRange(from source: TerminalRow, _ range: ClosedRange<Int>) {
    for index in range { copyCell(from: source, at: index, to: index) }
  }
  mutating func shiftCells(column: Int, right: Int, amount: Int, inserting: Bool) {
    observeSelectionWrite(column..<(right + 1))
    ensureUniqueForCellEdit()
    // A slot's payload mark travels with the slot.
    if inserting {
      storage.payloads.move(column..<(right - amount + 1), by: amount)
      for destination in stride(from: right, through: column + amount, by: -1) {
        storage.slots[destination] = storage.slots[destination - amount]
      }
    } else {
      storage.payloads.move((column + amount)..<(right + 1), by: -amount)
      for destination in column...(right - amount) {
        storage.slots[destination] = storage.slots[destination + amount]
      }
    }
  }
  mutating func replaceASCII<C: Collection>(at column: Int, scalars: C, style: TerminalStyle,
                                             link: String?, linkID: String? = nil, protected: Bool, isoProtected: Bool = false) where C.Element == Unicode.Scalar {
    let count = scalars.count
    guard count > 0, column >= 0, column + count <= storage.slots.count else { return }
    ensureUniqueForCellEdit()
    let range = column..<(column + count)
    observeSelectionWrite(range)
    storage.replacePayloads(in: range, link: link, linkID: linkID)
    let styleIndex = storage.intern(style)
    storage.slots.withUnsafeMutableBufferPointer { slots in
      var index = column
      for scalar in scalars {
        slots[index] = TerminalRowSlot(scalar: scalar.value, style: styleIndex, hasScalar: true,
                                       kind: 1, flags: (protected ? 2 : 0) | (isoProtected ? 8 : 0), protected: protected,
                                       hasPayload: link != nil)
        index += 1
      }
    }
  }

  /// Writes printable ASCII bytes as fresh width-one cells. The caller has
  /// bounded the run to this row and repaired wide pairs at its two edges.
  /// A print is about to own `range`: erase the half of a wide pair that it
  /// would leave behind just outside either edge. Cells inside the range are
  /// the caller's to write.
  @inline(__always)
  private mutating func clearPairHalves(outside range: Range<Int>, eraseStyle: TerminalStyle) {
    let lower = range.lowerBound, upper = range.upperBound
    let (clearsLeft, clearsRight) = storage.slots.withUnsafeBufferPointer { slots in
      let left = lower > 0 && slots[lower].kind == 3 && slots[lower - 1].kind == 2
      let right = upper < slots.count && slots[upper - 1].kind == 2 && slots[upper].kind == 3
      return (left, right)
    }
    // Cells of scaled text are no pair: their block is erased whole, elsewhere.
    if clearsLeft, storage.slots[lower].scale == nil { erase(at: lower - 1, style: eraseStyle) }
    if clearsRight, storage.slots[upper].scale == nil { erase(at: upper, style: eraseStyle) }
  }
  mutating func writeASCII(_ bytes: UnsafeBufferPointer<UInt8>, at column: Int, style: TerminalStyle,
                           link: String?, linkID: String? = nil, protected: Bool, isoProtected: Bool = false) {
    let count = bytes.count
    guard count > 0, column >= 0, column + count <= storage.slots.count else { return }
    let range = column..<(column + count)
    clearPairHalves(outside: range, eraseStyle: style.erased())
    ensureUniqueForCellEdit()
    observeSelectionWrite(range)
    storage.replacePayloads(in: range, link: link, linkID: linkID)
    let slot = TerminalRowSlot(scalar: 0, style: storage.intern(style), hasScalar: true, kind: 1,
                               flags: (protected ? 2 : 0) | (isoProtected ? 8 : 0), protected: protected, hasPayload: link != nil)
    storage.slots.withUnsafeMutableBufferPointer { slots in
      slot.write(ascii: bytes, to: UnsafeMutableBufferPointer(rebasing: slots[range]))
    }
    revision &+= UInt64(count)
  }

  var hasEmptyPayloads: Bool { storage.payloads.isEmpty }

  struct UTF8WriteOutcome {
    var consumedBytes: Int
    var endColumn: Int
    var lastWidth: Int
    var mutationCount: Int
    var lastScalar: UInt32
    var lastClusterText: String?
    var lastClusterScalarCount: Int
  }

  /// Single-pass UTF-8 direct slot writer for rows with no existing payloads
  /// and no active link. Caller guarantees `column < maxColumn` and
  /// `maxColumn < storage.slots.count`, so every admitted 1- or 2-cell glyph
  /// or widening cluster fits without wrapping or rollback.
  mutating func writeUTF8(
    _ bytes: UnsafeBufferPointer<UInt8>, at column: Int, maxColumn: Int,
    style: TerminalStyle, protected: Bool, isoProtected: Bool,
    segmenter: inout TerminalText.Segmenter,
    clusters: TerminalDocument.ClusterCache,
    clusterScalars: inout [Unicode.Scalar]
  ) -> UTF8WriteOutcome {
    guard let base = bytes.baseAddress else {
      return UTF8WriteOutcome(consumedBytes: 0, endColumn: column, lastWidth: 0, mutationCount: 0,
                              lastScalar: 0, lastClusterText: nil, lastClusterScalarCount: 0)
    }

    let limit = bytes.count
    let clearsLeft = column > 0 && storage.slots[column].kind == 3
    ensureUniqueForCellEdit()
    let styleIndex = storage.intern(style)
    let flags: UInt8 = (protected ? 2 : 0) | (isoProtected ? 8 : 0)
    let storage = self.storage

    var byteOffset = 0
    var col = column
    var leadCol = -1
    var leadByteOffset = 0
    var lastWidth = 0
    var mutations = 0
    var lastScalar: UInt32 = 0
    var lastClusterText: String? = nil
    var lastClusterScalarCount = 0
    var seg = segmenter

    storage.slots.withUnsafeMutableBufferPointer { slots in
      guard let slotPtr = slots.baseAddress, maxColumn < slots.count else { return }
      var narrowSlot = TerminalRowSlot(scalar: 0, style: styleIndex, hasScalar: true, kind: 1,
                                       flags: flags, protected: protected, hasPayload: false)
      var wideSlot = TerminalRowSlot(scalar: 0, style: styleIndex, hasScalar: true, kind: 2,
                                     flags: flags, protected: protected, hasPayload: false)
      let continuationSlot = TerminalRowSlot(style: styleIndex, kind: 3, flags: flags,
                                             protected: protected, hasPayload: false)
      let narrowClusterSlot = TerminalRowSlot(style: styleIndex, kind: 1, flags: flags,
                                              protected: protected, hasPayload: true)
      let wideClusterSlot = TerminalRowSlot(style: styleIndex, kind: 2, flags: flags,
                                            protected: protected, hasPayload: true)

      while byteOffset < limit, col < maxColumn {
        let lead = base[byteOffset]
        if lead < 0x80 {
          guard lead &- 0x20 < 0x5f, seg.printableASCIIStartsCluster else { break }
          seg.pushPrintableASCII()
          narrowSlot.scalar = UInt32(lead)
          slotPtr[col] = narrowSlot
          leadCol = col
          leadByteOffset = byteOffset
          lastWidth = 1
          lastScalar = UInt32(lead)
          lastClusterText = nil
          col &+= 1
          byteOffset &+= 1
          mutations &+= 1
          continue
        }
        guard let decoded = TerminalText.decodeUTF8Scalar(at: byteOffset, in: base, limit: limit) else { break }
        let scalar = Unicode.Scalar(decoded.value).unsafelyUnwrapped
        let scalarClass = TerminalText.scalarClass(of: scalar)
        if scalarClass.isPlainText, seg.isAfterPlainText {
          let width = scalarClass.width
          if width == 1 {
            narrowSlot.scalar = decoded.value
            slotPtr[col] = narrowSlot
            leadCol = col
            leadByteOffset = byteOffset
            lastWidth = 1
            col &+= 1
          } else if width == 2 {
            wideSlot.scalar = decoded.value
            slotPtr[col] = wideSlot
            slotPtr[col &+ 1] = continuationSlot
            leadCol = col
            leadByteOffset = byteOffset
            lastWidth = 2
            col &+= 2
          } else {
            break
          }
          lastScalar = decoded.value
          lastClusterText = nil
          byteOffset &+= decoded.length
          mutations &+= 1
          continue
        }
        guard !scalarClass.isUnprintedControl else { break }
        var next = seg
        if next.push(scalar, class: scalarClass) {
          guard !scalarClass.isDefaultIgnorable else { break }
          let width = scalarClass.width
          if width == 1 {
            narrowSlot.scalar = decoded.value
            slotPtr[col] = narrowSlot
            leadCol = col
            leadByteOffset = byteOffset
            lastWidth = 1
            col &+= 1
          } else if width == 2 {
            wideSlot.scalar = decoded.value
            slotPtr[col] = wideSlot
            slotPtr[col &+ 1] = continuationSlot
            leadCol = col
            leadByteOffset = byteOffset
            lastWidth = 2
            col &+= 2
          } else {
            break
          }
          seg = next
          lastScalar = decoded.value
          lastClusterText = nil
          byteOffset &+= decoded.length
          mutations &+= 1
          continue
        }
        // `scalar` joins the cluster whose lead was just written at `leadCol`.
        guard leadCol >= 0 else { break }
        var clusterEnd = byteOffset &+ decoded.length
        var clusterCount = 2
        while clusterEnd < limit {
          let nextByte = base[clusterEnd]
          if nextByte < 0x80 {
            if nextByte &- 0x20 < 0x5f, next.printableASCIIStartsCluster { break }
            if nextByte < 0x20 || nextByte == 0x7f { break }
            var following = next
            let nextScalar = Unicode.Scalar(nextByte)
            let nextClass = TerminalText.scalarClass(of: nextScalar)
            if nextClass.isUnprintedControl || following.push(nextScalar, class: nextClass) { break }
            next = following
            clusterEnd &+= 1
            clusterCount &+= 1
            continue
          }
          guard let followingDecoded = TerminalText.decodeUTF8Scalar(at: clusterEnd, in: base, limit: limit) else { break }
          let followingScalar = Unicode.Scalar(followingDecoded.value).unsafelyUnwrapped
          let followingClass = TerminalText.scalarClass(of: followingScalar)
          if followingClass.isUnprintedControl { break }
          if followingClass.isPlainText, next.isAfterPlainText { break }
          var following = next
          if following.push(followingScalar, class: followingClass) { break }
          next = following
          clusterEnd &+= followingDecoded.length
          clusterCount &+= 1
        }
        let clusterByteCount = clusterEnd &- leadByteOffset
        guard clusterCount <= TerminalDocument.ClusterCache.maximumScalars,
              let entry = clusters.lookupUTF8(base + leadByteOffset, count: clusterByteCount, scalarScratch: &clusterScalars),
              entry.onlyWidens else {
          // Leave `leadCol` as its already-committed single scalar; caller
          // will resume at `byteOffset` with the general cluster-extension path.
          break
        }
        storage.payloads.appendTextOnly(column: leadCol, text: entry.text, utf8ByteCount: clusterByteCount)
        if entry.width == 2 {
          slotPtr[leadCol] = wideClusterSlot
          slotPtr[leadCol &+ 1] = continuationSlot
          col = leadCol &+ 2
        } else {
          slotPtr[leadCol] = narrowClusterSlot
          col = leadCol &+ 1
        }
        lastWidth = entry.width
        lastClusterText = entry.text
        lastClusterScalarCount = clusterCount
        seg = next
        leadCol = -1
        byteOffset = clusterEnd
        mutations &+= clusterCount &- 1
      }
    }

    if col > column {
      if clearsLeft { erase(at: column - 1, style: style.erased()) }
      if col < storage.slots.count && storage.slots[col].kind == 3 {
        erase(at: col, style: style.erased())
      }
      observeSelectionWrite(column..<col)
      revision &+= UInt64(mutations)
      segmenter = seg
    }
    return UTF8WriteOutcome(
      consumedBytes: byteOffset, endColumn: col, lastWidth: lastWidth, mutationCount: mutations,
      lastScalar: lastScalar, lastClusterText: lastClusterText, lastClusterScalarCount: lastClusterScalarCount)
  }

  /// Writes a run of fresh clusters that the caller has admitted and that fits
  /// this row. Each scalar is a one- or two-cell cluster of its own (with its
  /// precomputed width in `widths`), except where `clusters` (in buffer order)
  /// names a longer one held in `texts`.
  mutating func replaceClusters(at column: Int, scalars: UnsafeBufferPointer<Unicode.Scalar>,
                                widths: UnsafeBufferPointer<UInt8>,
                                clusters: [TerminalDocument.PrintedCluster],
                                texts: borrowing TerminalDocument.ClusterCache, cellCount: Int,
                                style: TerminalStyle, link: String?, linkID: String? = nil, protected: Bool, isoProtected: Bool = false) {
    guard cellCount > 0, column >= 0, column + cellCount <= storage.slots.count else { return }
    let range = column..<(column + cellCount)
    clearPairHalves(outside: range, eraseStyle: style.erased())
    ensureUniqueForCellEdit()
    observeSelectionWrite(range)
    storage.replacePayloads(in: range, link: link, linkID: linkID)
    revision &+= UInt64(scalars.count)
    let styleIndex = storage.intern(style)
    let flags: UInt8 = (protected ? 2 : 0) | (isoProtected ? 8 : 0)
    let linked = link != nil
    let storage = self.storage
    storage.slots.withUnsafeMutableBufferPointer { slots in
      var narrowSlot = TerminalRowSlot(scalar: 0, style: styleIndex, hasScalar: true, kind: 1,
                                       flags: flags, protected: protected, hasPayload: linked)
      var wideSlot = TerminalRowSlot(scalar: 0, style: styleIndex, hasScalar: true, kind: 2,
                                     flags: flags, protected: protected, hasPayload: linked)
      let continuationSlot = TerminalRowSlot(style: styleIndex, kind: 3, flags: flags, protected: protected,
                                             hasPayload: linked)
      let narrowClusterSlot = TerminalRowSlot(style: styleIndex, kind: 1, flags: flags, protected: protected,
                                              hasPayload: true)
      let wideClusterSlot = TerminalRowSlot(style: styleIndex, kind: 2, flags: flags, protected: protected,
                                            hasPayload: true)
      var index = column, position = 0
      for cluster in clusters {
        let clusterStart = cluster.start
        while position < clusterStart {
          if widths[position] == 2 {
            wideSlot.scalar = scalars[position].value
            slots[index] = wideSlot
            slots[index + 1] = continuationSlot
            index += 2
          } else {
            narrowSlot.scalar = scalars[position].value
            slots[index] = narrowSlot
            index += 1
          }
          position += 1
        }
        storage.payloads.append(column: index, text: texts.text(in: cluster.slot), link: link, linkID: linkID)
        if cluster.wide {
          slots[index] = wideClusterSlot
          slots[index + 1] = continuationSlot
          index += 2
        } else {
          slots[index] = narrowClusterSlot
          index += 1
        }
        position = clusterStart + cluster.count
      }
      let scalarCount = scalars.count
      while position < scalarCount {
        if widths[position] == 2 {
          wideSlot.scalar = scalars[position].value
          slots[index] = wideSlot
          slots[index + 1] = continuationSlot
          index += 2
        } else {
          narrowSlot.scalar = scalars[position].value
          slots[index] = narrowSlot
          index += 1
        }
        position += 1
      }
    }
  }

  // Preserve the published history-byte contract across this physical storage
  // optimization. These are the old ABI strides (row 32, rich cell 64), not
  // an allocator or RSS estimate; payload bytes retain their old per-cell
  // ownership semantics.
  private static let logicalRowCharge: UInt64 = 32
  private static let logicalCellCharge: UInt64 = 64
  var retainedBaseCost: UInt64 { Self.logicalRowCharge + UInt64(storage.logicalCapacity) * Self.logicalCellCharge }
  // Temporary-operation admission follows the packed allocation, while the
  // public history budget deliberately retains its legacy 64-byte formula.
  var allocationBaseCost: UInt64 {
    allocationSlotCost
      + UInt64(storage.payloads.capacity) * 96 + UInt64(storage.payloads.count) * 64
  }
  // Admission keeps charging the 24 bytes a cell occupied before styles moved
  // into the row table. That over-covers the packed slots and their table for
  // ordinary rows and leaves every existing budget decision unchanged.
  private static let admissionSlotCharge = 24
  var allocationSlotCost: UInt64 { 64 + UInt64(storage.slots.capacity * Self.admissionSlotCharge) }
  var reflowAllocationBytes: UInt64 { allocationBaseCost + 2 * storage.payloads.utf8Bytes + (selectionObservation?.allocationBytes ?? 0) }
  func reflowCellStorage(at index: Int) -> (textBytes: UInt64, linkBytes: UInt64, sparse: Bool, hasLink: Bool) {
    let slot = storage.slots[index]
    let payload = storage.payload(at: index)
    return (slot.hasScalar ? UInt64(Self.utf8Length(of: slot.scalar)) : UInt64(payload?.text?.utf8.count ?? 0),
            UInt64(payload?.link?.utf8.count ?? 0) + UInt64(payload?.linkID?.utf8.count ?? 0), payload != nil, payload?.link != nil)
  }
  /// Enumerate sparse metadata without projecting ordinary scalar cells.
  func forEachLinkID(_ body: (Int, String) -> Void) {
    storage.payloads.forEachLinkID(body)
  }
  var retainedStorageCost: UInt64 {
    var bytes = Self.logicalRowCharge + UInt64(storage.logicalCapacity) * Self.logicalCellCharge
    bytes += storage.slots.withUnsafeBufferPointer { TerminalRowSlot.scalarUTF8Bytes(in: $0) }
    if storage.payloads.isEmpty { return bytes }
    return bytes + storage.payloads.utf8Bytes
  }
  @inline(__always) private static func utf8Length(of scalar: UInt32) -> Int {
    scalar <= 0x7f ? 1 : scalar <= 0x7ff ? 2 : scalar <= 0xffff ? 3 : 4
  }

  // Called once per document geometry (or by a direct test fixture), never by
  // normal blank-row allocation. That keeps the row hot path reference-free
  // and avoids a temporary 64-byte-per-column calibration array per scroll.
  static func blankLogicalCapacity(columns count: Int) -> Int {
    Array(repeating: TerminalLegacyCapacityCell(), count: count).capacity
  }
  private static func legacySeed(count: Int, capacity: Int) -> [TerminalLegacyCapacityCell] {
    var cells: [TerminalLegacyCapacityCell] = []
    cells.reserveCapacity(capacity)
    cells.append(contentsOf: repeatElement(TerminalLegacyCapacityCell(), count: count))
    return cells
  }
  private static func legacyCapacity(existingCount: Int, capacity: Int, truncatingTo count: Int) -> Int {
    Array(legacySeed(count: existingCount, capacity: capacity).prefix(count)).capacity
  }
  private static func legacyCapacity(existingCount: Int, capacity: Int, appending count: Int) -> Int {
    var cells = legacySeed(count: existingCount, capacity: capacity)
    cells.append(contentsOf: repeatElement(TerminalLegacyCapacityCell(), count: count))
    return cells.capacity
  }

  static func == (lhs: TerminalRow, rhs: TerminalRow) -> Bool {
    guard lhs.id == rhs.id, lhs.revision == rhs.revision,
          lhs.softWrapped == rhs.softWrapped, lhs.storage.slots.count == rhs.storage.slots.count else { return false }
    // Most comparisons preserve representation, so avoid projecting strings.
    if lhs.storage.slots == rhs.storage.slots && lhs.storage.styles == rhs.storage.styles
        && lhs.storage.payloads == rhs.storage.payloads { return true }
    // String equality is canonically equivalent; a scalar slot and an
    // exceptional multi-scalar payload can therefore be semantically equal.
    for index in lhs.storage.slots.indices where lhs.cell(index) != rhs.cell(index) { return false }
    return true
  }
}

#if os(WASI)
struct PackedWasmStyle {
  var fg: UInt32
  var bgPacked: UInt32
  var ulPacked: UInt32
  var attrBits: UInt32
}

extension TerminalRow {
  @inline(__always)
  private static func resolveWasmColor(
    _ packed: UInt32, palette: UnsafeBufferPointer<UInt32>, fallback: UInt32
  ) -> (rgb: UInt32, isDefault: Bool) {
    let tag = packed >> 24
    if tag == 2 { return (packed & 0x00FF_FFFF, false) }
    if tag == 1 {
      let idx = Int(packed & 0xFF)
      return (idx < palette.count ? palette[idx] : fallback, false)
    }
    return (fallback, true)
  }

  @inline(__always)
  private static func packWasmStyle(
    _ original: TerminalStyle,
    palette: TerminalPalette,
    hasSpecial: Bool,
    paletteRGB: UnsafeBufferPointer<UInt32>,
    defaultFg: UInt32,
    defaultBg: UInt32,
    reverseVideo: Bool
  ) -> PackedWasmStyle {
    let style = hasSpecial ? palette.presentationStyle(original) : original
    let rFg = resolveWasmColor(style.foreground, palette: paletteRGB, fallback: defaultFg)
    let rBg = resolveWasmColor(style.background, palette: paletteRGB, fallback: defaultBg)
    var fg = rFg.rgb
    var bg = rBg.rgb
    var bgIsDefault = rBg.isDefault
    if ((style.flags & 8) != 0) != reverseVideo {
      let tmp = fg; fg = bg; bg = tmp
      bgIsDefault = false
    }
    if (style.flags & 2) != 0 {
      let r = (((fg >> 16) & 0xFF) &* 166) >> 8
      let g = (((fg >> 8) & 0xFF) &* 166) >> 8
      let b = ((fg & 0xFF) &* 166) >> 8
      fg = (r << 16) | (g << 8) | b
    }
    let bgPacked = bg | (bgIsDefault ? 0x0100_0000 : 0)
    let rUL = resolveWasmColor(style.underline, palette: paletteRGB, fallback: fg)
    let ulPacked = rUL.rgb | (rUL.isDefault ? 0x0100_0000 : 0)
    let attrBits = (UInt32(style.underlineKind) << 8) | (UInt32(style.flags & 0xFF) << 16)
    return PackedWasmStyle(fg: fg, bgPacked: bgPacked, ulPacked: ulPacked, attrBits: attrBits)
  }

  /// Packs this row's slots directly into TWB1 32-byte cell records without
  /// building intermediate `CellSnapshot` / `String` values. Single-scalar
  /// cells set bit 25 (`inlineScalar`) and store the scalar directly at +16.
  func packWasmCells(
    into dest: UnsafeMutableRawPointer,
    palette: TerminalPalette,
    hasSpecial: Bool,
    paletteRGB: UnsafeBufferPointer<UInt32>,
    defaultFg: UInt32,
    defaultBg: UInt32,
    reverseVideo: Bool,
    defaultStyle: PackedWasmStyle,
    styleScratch: inout [PackedWasmStyle],
    stringBytes: inout ContiguousArray<UInt8>,
    linkIntern: inout [String: (offset: UInt32, len: UInt16)]
  ) {
    let rowFlagBits: UInt32 = softWrapped ? (1 << 24) : 0
    let rowStyles = storage.styles
    if !rowStyles.isEmpty {
      styleScratch.removeAll(keepingCapacity: true)
      styleScratch.append(defaultStyle)
      for s in rowStyles {
        styleScratch.append(
          Self.packWasmStyle(
            s, palette: palette, hasSpecial: hasSpecial,
            paletteRGB: paletteRGB, defaultFg: defaultFg, defaultBg: defaultBg,
            reverseVideo: reverseVideo))
      }
    }

    let hasPayloads = !storage.payloads.isEmpty
    let textEntries = storage.payloads.texts
    let linkEntries = storage.payloads.links
    let hasLinks = !linkEntries.isEmpty

    storage.slots.withUnsafeBufferPointer { slots in
      styleScratch.withUnsafeBufferPointer { stylesBuf in
        let stylePtr = stylesBuf.baseAddress
        let styleCount = stylesBuf.count
        let count = slots.count
        if !hasPayloads {
          // Fast path: pure scalar/empty row (99%+ of terminal output).
          for col in 0..<count {
            let slot = slots[col]
            let sIdx = Int(slot.style)
            let st = (sIdx == 0 || sIdx >= styleCount) ? defaultStyle : stylePtr![sIdx]
            let kind = slot.kind
            let isInline = slot.hasScalar && kind != 3
            let attrs = st.attrBits | UInt32(kind) | rowFlagBits | (isInline ? (1 << 25) : 0)
            let off = col &* 32
            dest.storeBytes(of: st.fg, toByteOffset: off, as: UInt32.self)
            dest.storeBytes(of: st.bgPacked, toByteOffset: off &+ 4, as: UInt32.self)
            dest.storeBytes(of: st.ulPacked, toByteOffset: off &+ 8, as: UInt32.self)
            dest.storeBytes(of: attrs, toByteOffset: off &+ 12, as: UInt32.self)
            dest.storeBytes(of: isInline ? slot.scalar : UInt32(0), toByteOffset: off &+ 16, as: UInt32.self)
            dest.storeBytes(of: UInt32(0), toByteOffset: off &+ 20, as: UInt32.self)
            dest.storeBytes(of: UInt32(0), toByteOffset: off &+ 24, as: UInt32.self)
            let scaleRaw: UInt32 = slot.hasScalar ? 0 : (slot.scalar != 0 ? (slot.scale?.raw ?? 0) : 0)
            dest.storeBytes(of: scaleRaw, toByteOffset: off &+ 28, as: UInt32.self)
          }
          return
        }

        // General path: row contains multi-scalar clusters, OSC 8 links, or OSC 66 scaled text.
        var textCursor = 0
        var linkCursor = 0
        for col in 0..<count {
          let slot = slots[col]
          let sIdx = Int(slot.style)
          let st = (sIdx == 0 || sIdx >= styleCount) ? defaultStyle : stylePtr![sIdx]
          let kind = slot.kind

          var payloadText: String? = nil
          var link: String? = nil
          if slot.hasPayload {
            while textCursor < textEntries.count && textEntries[textCursor].column < col {
              textCursor &+= 1
            }
            if textCursor < textEntries.count && textEntries[textCursor].column == col {
              payloadText = textEntries[textCursor].text
              textCursor &+= 1
            }
            if hasLinks {
              while linkCursor < linkEntries.count && linkEntries[linkCursor].column < col {
                linkCursor &+= 1
              }
              if linkCursor < linkEntries.count && linkEntries[linkCursor].column == col {
                link = linkEntries[linkCursor].link
                linkCursor &+= 1
              }
            }
          }

          var isInline = false
          var word4: UInt32 = 0 // inline scalar OR string table offset
          var textLen: UInt16 = 0
          if kind != 3 {
            if let text = payloadText, !text.isEmpty {
              word4 = UInt32(stringBytes.count)
              let utf8 = text.utf8
              let clamped = min(utf8.count, Int(UInt16.max))
              stringBytes.append(contentsOf: utf8.prefix(clamped))
              textLen = UInt16(clamped)
            } else if slot.hasScalar {
              isInline = true
              word4 = slot.scalar
            }
          }

          var linkOff: UInt32 = 0
          var linkLen: UInt16 = 0
          if let link, !link.isEmpty {
            if let existing = linkIntern[link] {
              linkOff = existing.offset
              linkLen = existing.len
            } else {
              let off = UInt32(stringBytes.count)
              let utf8 = link.utf8
              let clamped = min(utf8.count, Int(UInt16.max))
              stringBytes.append(contentsOf: utf8.prefix(clamped))
              let entry = (off, UInt16(clamped))
              linkIntern[link] = entry
              linkOff = off
              linkLen = UInt16(clamped)
            }
          }

          let attrs = st.attrBits | UInt32(kind) | rowFlagBits | (isInline ? (1 << 25) : 0)
          let scaleRaw: UInt32 = slot.hasScalar ? 0 : (slot.scalar != 0 ? (slot.scale?.raw ?? 0) : 0)
          let off = col &* 32
          dest.storeBytes(of: st.fg, toByteOffset: off, as: UInt32.self)
          dest.storeBytes(of: st.bgPacked, toByteOffset: off &+ 4, as: UInt32.self)
          dest.storeBytes(of: st.ulPacked, toByteOffset: off &+ 8, as: UInt32.self)
          dest.storeBytes(of: attrs, toByteOffset: off &+ 12, as: UInt32.self)
          dest.storeBytes(of: word4, toByteOffset: off &+ 16, as: UInt32.self)
          dest.storeBytes(of: UInt32(textLen) | (UInt32(linkLen) << 16), toByteOffset: off &+ 20, as: UInt32.self)
          dest.storeBytes(of: linkOff, toByteOffset: off &+ 24, as: UInt32.self)
          dest.storeBytes(of: scaleRaw, toByteOffset: off &+ 28, as: UInt32.self)
        }
      }
    }
  }
}
#endif
