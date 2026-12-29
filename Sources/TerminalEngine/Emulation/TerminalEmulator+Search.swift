#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

extension TerminalEmulator {
  private func searchKind(_ kind: UInt8) -> TerminalSearchCellKind {
    switch kind {
    case 0: return .empty
    case 1: return .lead1
    case 2: return .lead2
    case 3: return .continuation
    default: return .wrapSpacer
    }
  }
  /// At most 64 rows, 32,768 cells and 65,536 UTF-16 units per owner turn.
  /// Lookup uses the history row index; no full history array is constructed.
  package func accessibilityHistoryPage(_ request: TerminalHistoryPageRequest) -> TerminalHistoryPage? {
    let historyCount = usingAlternate ? 0 : history.count
    let screenRows = usingAlternate ? alternate.rows : primary.rows
    let total = historyCount + screenRows.count
    func index(_ cursor: TerminalHistoryCursor) -> Int? {
      guard cursor.document == selectionDocumentGeneration, cursor.alternate == usingAlternate else { return nil }
      if !usingAlternate, let index = history.index(ofRowID: cursor.row) { return index }
      return screenRows.firstIndex(where: { $0.id == cursor.row }).map { historyCount + $0 }
    }
    let backwards: Bool, start: Int
    switch request {
    case .latest: backwards = true; start = total - 1
    case .older(let cursor):
      guard let anchor = index(cursor) else { return nil }
      backwards = true; start = anchor - 1
    case .newer(let cursor):
      guard let anchor = index(cursor) else { return nil }
      backwards = false; start = anchor + 1
    }
    var position = start, cellCount = 0, textCount = 0
    var result: [(Int, TerminalHistoryPage.Row)] = []
    while (0..<total).contains(position), result.count < 64 {
      let row = position < historyCount ? history[position] : screenRows[position - historyCount]
      guard cellCount + row.count <= 32_768, textCount < 65_472 else { break }
      var text = "", pendingSpaces = 0, rowTextCount = 0, truncated = false
      for cell in row.cells {
        if cell.kind == 3 || cell.kind == 4 { continue }
        if cell.kind == 0 { pendingSpaces += 1; continue }
        let remaining = 65_472 - textCount - rowTextCount
        guard remaining > pendingSpaces else { truncated = true; break }
        text += String(repeating: " ", count: pendingSpaces)
        rowTextCount += pendingSpaces
        pendingSpaces = 0
        let room = 65_472 - textCount - rowTextCount
        let units = Array(cell.text.utf16.prefix(room + 1))
        let clipped = units.count > room
        let admitted = units.prefix(room)
        let safe = admitted.last.map { (0xD800...0xDBFF).contains($0) } == true ? admitted.dropLast() : admitted
        text += String(decoding: safe, as: UTF16.self)
        rowTextCount += safe.count
        if clipped { truncated = true; break }
      }
      let cursor = TerminalHistoryCursor(document: selectionDocumentGeneration, alternate: usingAlternate, row: row.id)
      result.append((position, TerminalHistoryPage.Row(cursor: cursor, text: text, truncated: truncated)))
      cellCount += row.count
      textCount += rowTextCount + 1
      position += backwards ? -1 : 1
    }
    if backwards { result.reverse() }
    return TerminalHistoryPage(rows: result.map(\.1), hasOlder: (result.first?.0 ?? 0) > 0,
      hasNewer: (result.last?.0 ?? total - 1) < total - 1)
  }
  private func searchProjection(_ row: TerminalRow) -> TerminalSearchRow {
    // This conversion happens for one owner-admitted row only. In particular,
    // starting a search does not turn all retained scrollback into String
    // cells, and the worker retains just its current immutable page.
    var cells = row.cells.map { cell in
      TerminalSearchCell(cell.text, searchKind(cell.kind), hasBackground: cell.style.background != 0)
    }
    // A row cut for a narrower screen is searched with the text it keeps
    // aside. That text has no cells to show, so it is found in the last cell
    // the row still has before the cut; the blanks after it stand for nothing.
    if let overflow = document.overflow(of: row), !cells.isEmpty {
      let rest = overflow.cells, cut = min(overflow.column, cells.count)
      let last = cells[..<cut].lastIndex(where: \.participates) ?? 0
      var kept = ""
      for cell in 0..<rest.count {
        let kind = rest.kind(at: cell)
        kept += kind == 0 ? " " : (kind == 1 || kind == 2 ? rest.cell(cell).text : "")
      }
      while kept.hasSuffix(" ") { kept.removeLast() }
      let lead = cells[last].kind == .lead1 || cells[last].kind == .lead2
      let text = (lead ? cells[last].text : cut > 0 ? " " : "") + kept
      if !kept.isEmpty, text.utf8.count <= 4096 {
        cells[last] = TerminalSearchCell(text, lead ? cells[last].kind : .lead1, hasBackground: cells[last].hasBackground)
        for index in max(cut, last + 1)..<cells.count where cells[index].kind == .empty {
          cells[index] = TerminalSearchCell("", .wrapSpacer, hasBackground: cells[index].hasBackground)
        }
      }
    }
    return TerminalSearchRow(id: row.id, revision: row.revision, cells: cells, softWrapsToNext: row.softWrapped)
  }
  /// Resolves a captured search coordinate without materializing rich search
  /// cells. The source closures all route through this one ownership boundary.
  private func capturedSearchRow(_ index: Int, alternateMode: Bool, historyCount: Int) -> TerminalRow? {
    guard usingAlternate == alternateMode else { return nil }
    if alternateMode { return alternate.rows.indices.contains(index) ? alternate.rows[index] : nil }
    if index < historyCount { return history.indices.contains(index) ? history[index] : nil }
    let primaryIndex = index - historyCount
    return primary.rows.indices.contains(primaryIndex) ? primary.rows[primaryIndex] : nil
  }
  private func capturedSearchSoftNextID(_ index: Int, alternateMode: Bool, historyCount: Int) -> UInt64? {
    guard let row = capturedSearchRow(index, alternateMode: alternateMode, historyCount: historyCount),
          row.softWrapped else { return nil }
    return capturedSearchRow(index + 1, alternateMode: alternateMode, historyCount: historyCount)?.id
  }
  func searchSource() -> TerminalSearchSource {
    let alternateMode = usingAlternate
    let historyCount = history.count
    let rowCount = alternateMode ? alternate.rows.count : historyCount + primary.rows.count
    // Printing and scrollback admission advance the renderer publication
    // counters. Search instead follows captured row identities and verifies
    // row proofs at acceptance: later output must not make it chase rows, and
    // eviction/mutation still fails lookup/proof. Geometry/alternate changes
    // remain structural stamp boundaries.
    let stamp = TerminalSearchStamp(document: searchGeneration, history: 0,
                                 geometry: geometryEpoch, screen: 0,
                                 alternate: alternateMode)
    return TerminalSearchSource(
      stamp: stamp, rowCount: rowCount,
      rowAt: { [unowned self] index in
        guard let row = self.capturedSearchRow(index, alternateMode: alternateMode, historyCount: historyCount) else { return nil }
        return self.searchProjection(row)
      },
      rowIDAt: { [unowned self] index in
        self.capturedSearchRow(index, alternateMode: alternateMode, historyCount: historyCount)?.id
      },
      proofAt: { [unowned self] index in
        guard let row = self.capturedSearchRow(index, alternateMode: alternateMode, historyCount: historyCount) else { return nil }
        return TerminalSearchProof(id: row.id, revision: row.revision,
                                softNextID: self.capturedSearchSoftNextID(index, alternateMode: alternateMode, historyCount: historyCount))
      },
      softNextIDAt: { [unowned self] index in
        self.capturedSearchSoftNextID(index, alternateMode: alternateMode, historyCount: historyCount)
      },
      retainedBytesAt: { [unowned self] index in
        let row = self.capturedSearchRow(index, alternateMode: alternateMode, historyCount: historyCount)
        guard let row else { return nil }
        return row.retainedStorageCost > UInt64(Int.max) ? Int.max : Int(row.retainedStorageCost)
      })
  }
  package func createSearch(_ query: String, options: TerminalSearchOptions = .init()) -> TerminalSearchToken? {
    searchHits = nil
    return try? TerminalSearchToken(TerminalSearchTask(query: query, source: searchSource(), options: options))
  }
  package func fillSearch(_ token: TerminalSearchToken) -> TerminalSearchStatus {
    token.task.fill(from: searchSource())
  }
  package static func stepSearch(_ token: TerminalSearchToken) -> TerminalSearchStatus {
    // No core/document access: Session explicitly migrates this token to its
    // utility worker before calling this function.
    token.task.step()
  }
  package func acceptSearch(_ token: TerminalSearchToken) -> TerminalSearchAcceptance {
    let source = searchSource()
    let result = token.task.accept(in: source)
    if case .found(let matches, let capped) = result {
      var byRow: [UInt64: [(match: Int, span: Int)]] = [:]
      for (matchIndex, match) in matches.enumerated() {
        for (spanIndex, resolved) in match.spans.enumerated() where resolved.span.start < resolved.span.end {
          byRow[resolved.span.proof.id, default: []].append((matchIndex, spanIndex))
        }
      }
      // The newest match is the first stop; navigation then walks to older output.
      searchHits = SearchHits(stamp: source.stamp, matches: matches, current: matches.count - 1,
                              capped: capped, byRow: byRow)
      revealSearchMatch(matches[matches.count - 1])
    }
    return result
  }
  /// Centers the match. A find bar docked over the first rows would cover a
  /// match pinned to the top of the viewport.
  private func revealSearchMatch(_ match: TerminalSearchMatch) {
    // Boundary rows remain in the proof chain, but the viewport must reveal
    // the actual match. Zero-width matched newlines still count as content.
    let matchedRow = match.spans.firstIndex { !$0.span.isBoundaryOnly } ?? 0
    let anchor = match.anchor + matchedRow
    guard !usingAlternate else { return }
    setViewOffset(history.count - anchor + rowCount / 2)
  }
  /// Resolves a retained match against the live document, following history
  /// eviction. Nil means a contributing row changed or left the document.
  private func liveSearchAnchor(_ match: TerminalSearchMatch, in source: TerminalSearchSource,
    lookup: inout TerminalSelectionLookup?) -> Int? {
    guard let first = match.spans.first?.span.proof.id else { return nil }
    let anchor: Int
    if source.rowIDAt(match.anchor) == first { anchor = match.anchor }
    else {
      // Eviction can shift every match. Reuse the history index and build
      // the screen indexes at most once for this navigation request.
      if lookup == nil { lookup = TerminalSelectionLookup(document) }
      guard let found = lookup?.index(first, screen: selectionScreen, in: document) else { return nil }
      anchor = found
    }
    for (offset, resolved) in match.spans.enumerated() {
      guard source.rowIDAt(anchor + offset) == resolved.span.proof.id,
            source.proofAt(anchor + offset) == resolved.span.proof
      else { return nil }
    }
    return anchor
  }
  /// One-based position counted from the newest match, as a find bar shows it.
  package func searchPosition() -> (position: Int, total: Int, capped: Bool)? {
    guard let hits = searchHits, hits.stamp == searchSource().stamp else { return nil }
    return (hits.matches.count - hits.current, hits.matches.count, hits.capped)
  }
  /// Moves to the adjacent live match and reveals it, wrapping at either end.
  /// Stale matches are skipped; nil means no retained match is still valid.
  package func navigateSearch(older: Bool) -> (position: Int, total: Int, capped: Bool)? {
    guard var hits = searchHits else { return nil }
    let source = searchSource()
    guard hits.stamp == source.stamp else { searchHits = nil; return nil }
    let count = hits.matches.count
    var index = hits.current
    var lookup: TerminalSelectionLookup?
    for _ in 0..<count {
      index = (index + (older ? count - 1 : 1)) % count
      guard let anchor = liveSearchAnchor(hits.matches[index], in: source, lookup: &lookup) else { continue }
      hits.matches[index].anchor = anchor
      hits.current = index
      searchHits = hits
      revealSearchMatch(hits.matches[index])
      changed(document: false, screen: false)
      return (count - index, count, hits.capped)
    }
    clearSearch()
    return nil
  }
  package func clearSearch() {
    guard searchHits != nil else { return }
    searchHits = nil
    changed(document: false, screen: false)
  }
}
