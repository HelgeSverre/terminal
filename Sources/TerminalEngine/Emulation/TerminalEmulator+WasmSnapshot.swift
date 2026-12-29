#if os(WASI)

/// Reusable scratch buffers held by `TerminalWasm` so steady-state snapshots
/// perform zero heap allocations.
package final class WasmSnapshotScratch {
  package var paletteRevision: UInt64 = 0
  package var paletteRGB: [UInt32] = []
  var styleScratch: [PackedWasmStyle] = []
  package var stringBytes = ContiguousArray<UInt8>()
  var linkIntern: [String: (offset: UInt32, len: UInt16)] = [:]
  var visibleRowsScratch: [TerminalRow] = []
  package var selectionPresentation: TerminalSelectionPresentation?
  package var selectionRevision: UInt64 = 0
  package var mouseMode: Int = 0
  package var mouseEncoding: Int = 0

  package init() {
    paletteRGB.reserveCapacity(256)
    styleScratch.reserveCapacity(32)
    stringBytes.reserveCapacity(4096)
    visibleRowsScratch.reserveCapacity(64)
  }
}

extension TerminalEmulator {
  /// Directly packs the current viewport into the TWB1 binary format in
  /// `output` without constructing intermediate `TerminalSnapshot`,
  /// `RowSnapshot`, `CellSnapshot`, or `[[Int]]` palette arrays.
  ///
  /// Single-scalar cells set bit 25 in `packedAttrs` and store their Unicode
  /// scalar directly in the cell's `+16` word, eliminating UTF-8 encoding and
  /// JS `TextDecoder` overhead for 99.9% of terminal cells.
  package func packWasmSnapshot(
    now: UInt64,
    into output: inout ContiguousArray<UInt8>,
    scratch: WasmSnapshotScratch
  ) -> Bool {
    tick(now)
    guard !publicationGated else { return false }
    validatedSelection()

    let cols = columns
    let rows = rowCount
    guard TerminalSnapshot.geometryError(columns: cols, rows: rows) == nil else { return false }
    guard selectionSnapshotID < UInt64.max else { return false }
    selectionSnapshotID += 1

    // Collect the visible row window in O(rows) even when scrolled deep into history.
    let offset: Int
    let followingTail: Bool
    let visibleRows: [TerminalRow]
    if usingAlternate || viewOffset <= 0 {
      offset = 0
      followingTail = usingAlternate || viewAnchor == nil
      visibleRows = screen.rows
    } else {
      let clamped = min(viewOffset, history.count)
      offset = clamped
      followingTail = viewAnchor == nil
      let total = history.count + primary.rows.count
      let end = max(rows, total - clamped)
      let start = max(0, end - rows)
      scratch.visibleRowsScratch.removeAll(keepingCapacity: true)
      for idx in start..<end {
        if idx < history.count {
          scratch.visibleRowsScratch.append(history[idx])
        } else {
          scratch.visibleRowsScratch.append(primary.rows[idx - history.count])
        }
      }
      visibleRows = scratch.visibleRowsScratch
    }

    let visibleCount = visibleRows.count
    let totalCells = cols * visibleCount

    // Refresh cached packed 256-color palette only when palette revision changes.
    if scratch.paletteRevision != palette.revision || scratch.paletteRGB.count != 256 {
      palette.fillPackedPalette(&scratch.paletteRGB)
      scratch.paletteRevision = palette.revision
    }

    let defaultFg = palette.defaultForegroundRGB
    let defaultBg = palette.defaultBackgroundRGB
    let cursorColor = palette.cursorRGB
    let hasSpecial = palette.hasSpecialPresentationStyles
    let revVideo = reverseVideo

    let effectiveMouseEncoding = mouseEncoding != 0 ? mouseEncoding : (sgrMouse ? 1006 : 0)
    scratch.mouseMode = mouseMode
    scratch.mouseEncoding = effectiveMouseEncoding

    // Selection & search & graphics metadata (all O(1) when empty).
    let selectionSnap = selection.snapshot(screen: selectionScreen, rows: visibleRows)
    scratch.selectionRevision = selectionSnap.revision
    var presRows: [TerminalSelectionPresentation.Row] = []
    presRows.reserveCapacity(visibleCount)
    for r in visibleRows {
      presRows.append(.init(id: r.id, revision: r.revision, softWrapped: r.softWrapped))
    }
    scratch.selectionPresentation = TerminalSelectionPresentation(
      snapshotID: selectionSnapshotID,
      documentGeneration: selectionDocumentGeneration,
      screen: selectionScreen,
      geometryEpoch: geometryEpoch,
      columns: cols,
      rows: presRows)

    let selectionSegments = selectionSnap.segments
    let highlights: (current: [SearchHighlight], others: [SearchHighlight]) =
      searchHits != nil ? visibleSearchHighlights(in: visibleRows, offset: offset) : ([], [])
    let activeSearch = highlights.current
    let otherSearch = highlights.others
    let totalSearch = activeSearch.count + otherSearch.count
    let images: [KittyImagePlacement] = graphics.hasPlacements ? visibleImages(offset: offset) : []

    scratch.stringBytes.removeAll(keepingCapacity: true)
    if !scratch.linkIntern.isEmpty {
      scratch.linkIntern.removeAll(keepingCapacity: true)
    }

    @inline(__always)
    func internString(_ str: String) -> (offset: UInt32, len: UInt32) {
      guard !str.isEmpty else { return (0, 0) }
      let off = UInt32(scratch.stringBytes.count)
      scratch.stringBytes.append(contentsOf: str.utf8)
      return (off, UInt32(scratch.stringBytes.count) - off)
    }

    let titleEntry = internString(title)
    let cwdEntry = internString(currentDirectory ?? "")
    let pointerEntry = internString(currentPointerShape ?? "")

    let headerBytes = 128
    let cellsOffset = headerBytes
    let selectionOffset = cellsOffset + totalCells * 32
    let searchOffset = selectionOffset + selectionSegments.count * 12
    let imagesOffset = searchOffset + totalSearch * 16
    let stringsOffset = imagesOffset + images.count * 80

    // Resize output buffer in-place to hold the fixed sections, reusing capacity across frames.
    if output.count != stringsOffset {
      output.removeAll(keepingCapacity: true)
      if output.capacity < stringsOffset + 512 {
        output.reserveCapacity(stringsOffset + 4096)
      }
      output.append(contentsOf: repeatElement(UInt8(0), count: stringsOffset))
    }

    let cursor = screen
    var flags: UInt32 = 0
    if followingTail { flags |= 1 << 0 }
    if cursor.cursorVisible { flags |= 1 << 1 }
    if usingAlternate { flags |= 1 << 2 }
    if revVideo { flags |= 1 << 3 }
    if bracketedPaste { flags |= 1 << 4 }
    if focusReporting { flags |= 1 << 5 }
    if applicationCursor { flags |= 1 << 6 }
    if sgrMouse { flags |= 1 << 7 }
    if cursor.atPrompt { flags |= 1 << 8 }
    if cursor.inputReady { flags |= 1 << 9 }
    if selectionSnap.phase == .committed { flags |= 1 << 10 }
    if selectionSnap.mode == .rectangular { flags |= 1 << 11 }

    let defaultPackedStyle: PackedWasmStyle = {
      let fg = revVideo ? defaultBg : defaultFg
      let bg = revVideo ? defaultFg : defaultBg
      let bgPacked = bg | (revVideo ? 0 : 0x0100_0000)
      let ulPacked = fg | 0x0100_0000
      return PackedWasmStyle(fg: fg, bgPacked: bgPacked, ulPacked: ulPacked, attrBits: 0)
    }()

    output.withUnsafeMutableBytes { rawOut in
      guard let base = rawOut.baseAddress else { return }

      // Header (128 bytes)
      base.storeBytes(of: UInt32(0x3142_5754), toByteOffset: 0, as: UInt32.self) // "TWB1"
      base.storeBytes(of: UInt32(2), toByteOffset: 4, as: UInt32.self)
      base.storeBytes(of: UInt32(truncatingIfNeeded: revision), toByteOffset: 8, as: UInt32.self)
      base.storeBytes(of: UInt32(truncatingIfNeeded: revision >> 32), toByteOffset: 12, as: UInt32.self)
      base.storeBytes(of: Int32(cols), toByteOffset: 16, as: Int32.self)
      base.storeBytes(of: Int32(visibleCount), toByteOffset: 20, as: Int32.self)
      base.storeBytes(of: Int32(history.count), toByteOffset: 24, as: Int32.self)
      base.storeBytes(of: Int32(offset), toByteOffset: 28, as: Int32.self)
      base.storeBytes(of: Int32(cursor.cursorRow), toByteOffset: 32, as: Int32.self)
      base.storeBytes(of: Int32(cursor.cursorColumn), toByteOffset: 36, as: Int32.self)
      base.storeBytes(of: Int32(cursor.cursorShape), toByteOffset: 40, as: Int32.self)
      base.storeBytes(of: cursorColor, toByteOffset: 44, as: UInt32.self)
      base.storeBytes(of: defaultFg, toByteOffset: 48, as: UInt32.self)
      base.storeBytes(of: defaultBg, toByteOffset: 52, as: UInt32.self)
      base.storeBytes(of: flags, toByteOffset: 56, as: UInt32.self)
      base.storeBytes(of: Int32(mouseMode), toByteOffset: 60, as: Int32.self)
      base.storeBytes(of: Int32(effectiveMouseEncoding), toByteOffset: 64, as: Int32.self)
      base.storeBytes(of: titleEntry.offset, toByteOffset: 68, as: UInt32.self)
      base.storeBytes(of: titleEntry.len, toByteOffset: 72, as: UInt32.self)
      base.storeBytes(of: cwdEntry.offset, toByteOffset: 76, as: UInt32.self)
      base.storeBytes(of: cwdEntry.len, toByteOffset: 80, as: UInt32.self)
      base.storeBytes(of: pointerEntry.offset, toByteOffset: 84, as: UInt32.self)
      base.storeBytes(of: pointerEntry.len, toByteOffset: 88, as: UInt32.self)
      base.storeBytes(of: UInt32(selectionSegments.count), toByteOffset: 92, as: UInt32.self)
      base.storeBytes(of: UInt32(totalSearch), toByteOffset: 96, as: UInt32.self)
      base.storeBytes(of: UInt32(images.count), toByteOffset: 100, as: UInt32.self)
      base.storeBytes(of: UInt32(cellsOffset), toByteOffset: 104, as: UInt32.self)
      base.storeBytes(of: UInt32(selectionOffset), toByteOffset: 108, as: UInt32.self)
      base.storeBytes(of: UInt32(searchOffset), toByteOffset: 112, as: UInt32.self)
      base.storeBytes(of: UInt32(imagesOffset), toByteOffset: 116, as: UInt32.self)
      base.storeBytes(of: UInt32(stringsOffset), toByteOffset: 120, as: UInt32.self)

      // Cells (32 bytes each, written directly from packed row slots)
      let rowStride = cols &* 32
      scratch.paletteRGB.withUnsafeBufferPointer { palBuf in
        for r in 0..<visibleCount {
          let rowDest = base.advanced(by: cellsOffset &+ r &* rowStride)
          visibleRows[r].packWasmCells(
            into: rowDest,
            palette: palette,
            hasSpecial: hasSpecial,
            paletteRGB: palBuf,
            defaultFg: defaultFg,
            defaultBg: defaultBg,
            reverseVideo: revVideo,
            defaultStyle: defaultPackedStyle,
            styleScratch: &scratch.styleScratch,
            stringBytes: &scratch.stringBytes,
            linkIntern: &scratch.linkIntern)
        }
      }

      // Selection segments (12 bytes each)
      if !selectionSegments.isEmpty {
        var pos = selectionOffset
        for seg in selectionSegments {
          base.storeBytes(of: Int32(seg.row), toByteOffset: pos, as: Int32.self)
          base.storeBytes(of: Int32(seg.start), toByteOffset: pos &+ 4, as: Int32.self)
          base.storeBytes(of: Int32(seg.end), toByteOffset: pos &+ 8, as: Int32.self)
          pos &+= 12
        }
      }

      // Search highlights (16 bytes each)
      if totalSearch > 0 {
        var pos = searchOffset
        for hl in otherSearch {
          base.storeBytes(of: Int32(hl.row), toByteOffset: pos, as: Int32.self)
          base.storeBytes(of: Int32(hl.start), toByteOffset: pos &+ 4, as: Int32.self)
          base.storeBytes(of: Int32(hl.end), toByteOffset: pos &+ 8, as: Int32.self)
          base.storeBytes(of: UInt32(0), toByteOffset: pos &+ 12, as: UInt32.self)
          pos &+= 16
        }
        for hl in activeSearch {
          base.storeBytes(of: Int32(hl.row), toByteOffset: pos, as: Int32.self)
          base.storeBytes(of: Int32(hl.start), toByteOffset: pos &+ 4, as: Int32.self)
          base.storeBytes(of: Int32(hl.end), toByteOffset: pos &+ 8, as: Int32.self)
          base.storeBytes(of: UInt32(1), toByteOffset: pos &+ 12, as: UInt32.self)
          pos &+= 16
        }
      }

      // Visible images (80 bytes each)
      if !images.isEmpty {
        var pos = imagesOffset
        for img in images {
          base.storeBytes(of: img.image, toByteOffset: pos, as: UInt32.self)
          base.storeBytes(of: UInt32(truncatingIfNeeded: img.generation), toByteOffset: pos &+ 4, as: UInt32.self)
          base.storeBytes(of: UInt32(truncatingIfNeeded: img.generation >> 32), toByteOffset: pos &+ 8, as: UInt32.self)
          base.storeBytes(of: Int32(img.width), toByteOffset: pos &+ 12, as: Int32.self)
          base.storeBytes(of: Int32(img.height), toByteOffset: pos &+ 16, as: Int32.self)
          let srcX = img.source.count > 0 ? img.source[0] : 0
          let srcY = img.source.count > 1 ? img.source[1] : 0
          let srcW = img.source.count > 2 ? img.source[2] : img.width
          let srcH = img.source.count > 3 ? img.source[3] : img.height
          base.storeBytes(of: Int32(srcX), toByteOffset: pos &+ 20, as: Int32.self)
          base.storeBytes(of: Int32(srcY), toByteOffset: pos &+ 24, as: Int32.self)
          base.storeBytes(of: Int32(srcW), toByteOffset: pos &+ 28, as: Int32.self)
          base.storeBytes(of: Int32(srcH), toByteOffset: pos &+ 32, as: Int32.self)
          base.storeBytes(of: Int32(img.row), toByteOffset: pos &+ 36, as: Int32.self)
          base.storeBytes(of: Int32(img.column), toByteOffset: pos &+ 40, as: Int32.self)
          base.storeBytes(of: Int32(img.columns), toByteOffset: pos &+ 44, as: Int32.self)
          base.storeBytes(of: Int32(img.rows), toByteOffset: pos &+ 48, as: Int32.self)
          let offX = img.offset.count > 0 ? img.offset[0] : 0
          let offY = img.offset.count > 1 ? img.offset[1] : 0
          base.storeBytes(of: Int32(offX), toByteOffset: pos &+ 52, as: Int32.self)
          base.storeBytes(of: Int32(offY), toByteOffset: pos &+ 56, as: Int32.self)
          let extW = img.extent.flatMap { $0.count > 0 ? $0[0] : nil } ?? 0
          let extH = img.extent.flatMap { $0.count > 1 ? $0[1] : nil } ?? 0
          base.storeBytes(of: Int32(extW), toByteOffset: pos &+ 60, as: Int32.self)
          base.storeBytes(of: Int32(extH), toByteOffset: pos &+ 64, as: Int32.self)
          base.storeBytes(of: Int32(img.z), toByteOffset: pos &+ 68, as: Int32.self)
          var imgFlags: UInt32 = 0
          if img.natural { imgFlags |= 1 << 0 }
          if img.stretch == true { imgFlags |= 1 << 1 }
          base.storeBytes(of: imgFlags, toByteOffset: pos &+ 72, as: UInt32.self)
          base.storeBytes(of: UInt32(truncatingIfNeeded: img.placement), toByteOffset: pos &+ 76, as: UInt32.self)
          pos &+= 80
        }
      }

      base.storeBytes(of: UInt32(scratch.stringBytes.count), toByteOffset: 124, as: UInt32.self)
    }

    if !scratch.stringBytes.isEmpty {
      output.append(contentsOf: scratch.stringBytes)
    }
    return true
  }
}
#endif
