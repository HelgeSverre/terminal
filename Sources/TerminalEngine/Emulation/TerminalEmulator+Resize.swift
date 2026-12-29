#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

extension TerminalEmulator {
  private var resizeGeometry: TerminalResizeGeometry {
    TerminalResizeGeometry(columns: columns, rows: rowCount, cellWidth: cellPixelWidth, cellHeight: cellPixelHeight)
  }
  package func beginResize(_ geometry: TerminalResizeGeometry) -> TerminalResizeProgress {
    guard geometry.isValid else { return .rejected(.invalidGeometry, retained: resizeGeometry) }
    guard pendingResize == nil, !selection.hasPendingWork, pendingPresentedContent == nil else { return .rejected(.resizeInProgress, retained: resizeGeometry) }
    if geometry.columns == columns && geometry.rows == rowCount {
      let changed = geometry.cellWidth != cellPixelWidth || geometry.cellHeight != cellPixelHeight
      cellPixelWidth = geometry.cellWidth; cellPixelHeight = geometry.cellHeight
      if changed { reportSizeInBand() }
      return .committed(resizeGeometry)
    }
    pendingResize = PendingResize(geometry: geometry, revision: revision,
      transaction: makeResizeTransaction(geometry))
    return .pending
  }
  private func makeResizeTransaction(_ geometry: TerminalResizeGeometry) -> DocumentReflowTransaction {
    validatedSelection()
    let promptStyle = !usingAlternate && geometry.columns != columns && primary.atPrompt && primary.promptRedraw
      ? eraseStyle() : nil
    return DocumentReflowTransaction(source: document, geometry: geometry,
      anchor: viewAnchor, promptEraseStyle: promptStyle, historyRows: historyLimit, historyBytes: historyByteLimit,
      primarySelection: selection.reflowInput(.primary), alternateSelection: selection.reflowInput(.alternate),
      graphicsAnchors: graphics.reflowAnchors, trackedRows: commandHistory.rowIDs)
  }
  package func advanceResize() -> TerminalResizeProgress {
    guard var pending = pendingResize else { return .rejected(.noOperation, retained: resizeGeometry) }
    guard pending.revision == revision else {
      pending.transaction.retire()
      pendingResize = nil
      return .rejected(.staleInput, retained: resizeGeometry)
    }
    if pending.relievingPressure {
      switch pending.transaction.relieveHistoryPressure(in: &document) {
      case .pending: return .pending
      case .rejected(let reason):
        pendingResize = nil
        return .rejected(reason, retained: resizeGeometry)
      case .evicted:
        didEvictHistory()
        changed(history: true, screen: false)
        pending.revision = revision
      case .ready:
        pending.transaction = makeResizeTransaction(pending.geometry)
        pending.relievingPressure = false
      }
      pendingResize = pending
      return .pending
    }
    let replacement: DocumentReflowTransaction.Replacement
    switch pending.transaction.advance() {
    case .pending: return .pending
    case .pressure:
      pending.relievingPressure = true
      pendingResize = pending
      return .pending
    case .rejected(let reason):
      pending.transaction.retire()
      pendingResize = nil
      return .rejected(reason, retained: resizeGeometry)
    case .ready(let value): replacement = value
    }
    let oldColumns = columns
    let geometry = pending.geometry
    document = replacement.document
    resetClusterBoundary()
    syncDeadline = nil
    columns = geometry.columns; rowCount = geometry.rows
    cellPixelWidth = geometry.cellWidth; cellPixelHeight = geometry.cellHeight
    if columns != oldColumns {
      graphics.applyReflow(replacement.mapping.graphics)
      commandHistory.remap(replacement.mapping.rows)
      tabs = Array(tabs.prefix(columns))
      if columns > oldColumns {
        tabs.append(contentsOf: (oldColumns..<columns).map { !tabsCleared && $0 > 0 && $0.isMultiple(of: 8) })
      }
    }
    if replacement.evictedHistory { didEvictHistory() }
    viewAnchor = replacement.mapping.anchor ?? viewAnchor
    resolveViewportAnchor(clamp: true)
    graphics.pruneAnchors(retaining: replacement.retainedRowIDs)
    changed(geometry: true)
    selection.applyReflow(replacement.selection, document: document,
      documentGeneration: selectionDocumentGeneration, geometryEpoch: geometryEpoch, snapshotID: selectionSnapshotID)
    pending.transaction.retire()
    pendingResize = nil
    reportSizeInBand()
    return .committed(resizeGeometry)
  }
  /// The in-band resize report of mode 2048, `CSI 48 ; rows ; columns ;
  /// height ; width t`, with the text area in pixels as XTWINOPS 14 gives it.
  func reportSizeInBand() {
    guard inBandResize else { return }
    replies.append(contentsOf:
      "\u{1b}[48;\(rowCount);\(columns);\(rowCount * cellPixelHeight);\(columns * cellPixelWidth)t".utf8)
  }
  package func cancelResize() { pendingResize?.transaction.retire(); pendingResize = nil }
  package func resize(columns nextColumns: Int, rows nextRows: Int) -> Bool {
    resize(columns: nextColumns, rows: nextRows, cellWidth: cellPixelWidth, cellHeight: cellPixelHeight)
  }
  package func resize(columns nextColumns: Int, rows nextRows: Int, cellWidth: Int, cellHeight: Int) -> Bool {
    var progress = beginResize(TerminalResizeGeometry(columns: nextColumns, rows: nextRows,
      cellWidth: cellWidth, cellHeight: cellHeight))
    while case .pending = progress { progress = advanceResize() }
    if case .committed = progress { return true }
    return false
  }
}
