#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

// Owned presentation values; no grid pointers or session ownership cross this seam.
package enum CellKind: UInt8, Equatable, Decodable {
  case empty = 0
  case lead1 = 1
  case lead2 = 2
  case continuation = 3
  case wrapSpacer = 4

  package init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    switch try container.decode(String.self) {
    case "Empty": self = .empty
    case "Lead1": self = .lead1
    case "Lead2": self = .lead2
    case "Continuation": self = .continuation
    case "WrapSpacer": self = .wrapSpacer
    case let other:
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "Invalid CellKind: \(other)")
    }
  }
}
package struct CellSnapshot: Decodable, Equatable {
  package let text: String
  package let kind: CellKind
  package let style: CellStyle
  package let link: String?
  /// OSC 8's logical anchor identity; the URI remains `link`.
  package var linkID: String? = nil
  package let flags: Int
  /// Set on every cell of scaled text (OSC 66). The text is in the first
  /// cell of each of the block's rows.
  package var scale: TextScale? = nil
}
package struct TerminalColor: Decodable, Equatable {
  /// Top byte: 0 = default, 1 = indexed in low byte, 2 = RGB in low 24 bits.
  package let packed: UInt32
  package var isDefault: Bool { packed >> 24 == 0 }
  package var index: Int? { packed >> 24 == 1 ? Int(packed & 0xff) : nil }
  package var rgb: [Int]? {
    packed >> 24 == 2
      ? [Int((packed >> 16) & 0xff), Int((packed >> 8) & 0xff), Int(packed & 0xff)] : nil
  }
  package var rgbComponents: (UInt8, UInt8, UInt8)? {
    packed >> 24 == 2
      ? (UInt8((packed >> 16) & 0xff), UInt8((packed >> 8) & 0xff), UInt8(packed & 0xff)) : nil
  }
  package init(packed: UInt32) {
    switch packed >> 24 {
    case 1: self.packed = (1 << 24) | (packed & 0xff)
    case 2: self.packed = packed
    default: self.packed = 0
    }
  }
  package init(from decoder: Decoder) throws {
    if let single = try? decoder.singleValueContainer(), let s = try? single.decode(String.self),
      s == "Default"
    {
      packed = 0
      return
    }
    let c = try decoder.container(keyedBy: CodingKeys.self)
    if let rgb = try c.decodeIfPresent([Int].self, forKey: .Rgb), rgb.count == 3 {
      let r = UInt32(min(255, max(0, rgb[0])))
      let g = UInt32(min(255, max(0, rgb[1])))
      let b = UInt32(min(255, max(0, rgb[2])))
      packed = (2 << 24) | (r << 16) | (g << 8) | b
    } else if let idx = try c.decodeIfPresent(Int.self, forKey: .Indexed), (0...255).contains(idx) {
      packed = (1 << 24) | UInt32(idx)
    } else {
      packed = 0
    }
  }
  package enum CodingKeys: String, CodingKey { case Indexed, Rgb }
}
package struct CellStyle: Decodable, Equatable {
  package let foreground: TerminalColor
  package let background: TerminalColor
  package let underline_color: TerminalColor
  package let underline: Int
  package let bold: Bool
  package let faint: Bool
  package let italic: Bool
  package let inverse: Bool
  package let conceal: Bool
  package let strike: Bool
  package let overline: Bool
  package let blink: Bool
}
package struct RowSnapshot: Decodable, Equatable {
  package let cells: [CellSnapshot]
  package let soft_wrapped: Bool
  // Zero means legacy metadata without a usable owner identity.
  package var id: UInt64 = 0
  package var revision: UInt64 = 0
  package let hasBlinkingText: Bool
  package init(cells: [CellSnapshot], soft_wrapped: Bool, id: UInt64 = 0, revision: UInt64 = 0, hasBlinkingText: Bool? = nil) {
    self.cells = cells
    self.soft_wrapped = soft_wrapped
    self.id = id
    self.revision = revision
    self.hasBlinkingText = hasBlinkingText ?? cells.contains { $0.style.blink && !$0.style.conceal && !$0.text.isEmpty }
  }
}
extension RowSnapshot {
  package enum CodingKeys: String, CodingKey { case cells, soft_wrapped, id, revision }
  package init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    let decodedCells = try values.decode([CellSnapshot].self, forKey: .cells)
    cells = decodedCells
    soft_wrapped = try values.decode(Bool.self, forKey: .soft_wrapped)
    id = try values.decodeIfPresent(UInt64.self, forKey: .id) ?? 0
    revision = try values.decodeIfPresent(UInt64.self, forKey: .revision) ?? 0
    hasBlinkingText = decodedCells.contains { $0.style.blink && !$0.style.conceal && !$0.text.isEmpty }
  }
}

package enum TerminalSelectionScreen: String, Codable, Sendable { case primary, alternate }
package enum TerminalSelectionAffinity: String, Codable { case before, after }
package enum TerminalSelectionGranularity: String, Codable { case character, word, line, rectangular }
package enum TerminalSelectionMode: String, Codable { case linear, rectangular }
package enum TerminalSelectionFailure: String, Codable, Error {
  case staleTarget, changedContent, evicted, noSelection, busy, limitExceeded, cancelled
}

/// The bounded row identities actually presented to the user. It retains no
/// terminal cells or history pages. Range gestures carry the interior proofs
/// too, so unchanged endpoints cannot conceal an overwritten middle row.
package struct TerminalSelectionPresentation: Equatable, Codable, Sendable {
  package struct Row: Equatable, Codable, Sendable {
    package let id: UInt64
    package let revision: UInt64
    package var softWrapped: Bool = false
  }
  package let snapshotID: UInt64
  package let documentGeneration: UUID
  package let screen: TerminalSelectionScreen
  package let geometryEpoch: UInt64
  package let columns: Int
  package let rows: [Row]

  package func hit(row: Int, boundary: Int, affinity: TerminalSelectionAffinity = .before) -> TerminalSelectionHit? {
    guard TerminalSnapshot.geometryError(columns: columns, rows: rows.count) == nil,
      snapshotID != 0, rows.indices.contains(row), rows[row].id != 0, (0...columns).contains(boundary)
    else { return nil }
    return TerminalSelectionHit(presentation: self, row: row, boundary: boundary, affinity: affinity)
  }
}

/// Metadata proving the visible content that supplied an action. Ranges are
/// ordered, one nonempty enclosing range per contributing physical row. The
/// owner also validates every intervening presented row; no cells are retained.
package struct TerminalPresentedContent: Equatable {
  package struct RowRange: Equatable {
    package let row: Int
    package let columns: Range<Int>
    package init(row: Int, columns: Range<Int>) {
      self.row = row
      self.columns = columns
    }
  }
  package let presentation: TerminalSelectionPresentation
  package let rows: [RowRange]
  package init(presentation: TerminalSelectionPresentation, rows: [RowRange]) {
    self.presentation = presentation
    self.rows = rows
  }
  package var retainedByteCount: Int? {
    let (proof, proofOverflow) = presentation.rows.capacity.multipliedReportingOverflow(
      by: MemoryLayout<TerminalSelectionPresentation.Row>.stride)
    let (ranges, rangeOverflow) = rows.capacity.multipliedReportingOverflow(by: MemoryLayout<RowRange>.stride)
    let (total, totalOverflow) = proof.addingReportingOverflow(ranges)
    let (retained, retainedOverflow) = total.addingReportingOverflow(MemoryLayout<Self>.stride)
    return proofOverflow || rangeOverflow || totalOverflow || retainedOverflow ? nil : retained
  }
}

package struct TerminalSelectionHit: Equatable, Codable {
  package let presentation: TerminalSelectionPresentation
  package let row: Int
  package let boundary: Int
  package let affinity: TerminalSelectionAffinity
  package var snapshotID: UInt64 { presentation.snapshotID }
  package var documentGeneration: UUID { presentation.documentGeneration }
  package var screen: TerminalSelectionScreen { presentation.screen }
  package var geometryEpoch: UInt64 { presentation.geometryEpoch }
  package var rowID: UInt64 { presentation.rows.indices.contains(row) ? presentation.rows[row].id : 0 }
  package var rowRevision: UInt64 { presentation.rows.indices.contains(row) ? presentation.rows[row].revision : 0 }
}

extension TerminalSelectionPresentation.Row {
  package enum CodingKeys: String, CodingKey { case id, revision, softWrapped }
  package init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    id = try values.decode(UInt64.self, forKey: .id)
    revision = try values.decode(UInt64.self, forKey: .revision)
    softWrapped = try values.decodeIfPresent(Bool.self, forKey: .softWrapped) ?? false
  }
}

package struct TerminalSelectionSnapshot: Equatable, Codable {
  package enum Phase: String, Codable { case none, dragging, committed }
  package struct Segment: Equatable, Codable {
    package let row: Int
    package let start: Int
    package let end: Int
  }
  package var revision: UInt64 = 0
  package var phase: Phase = .none
  package var mode: TerminalSelectionMode = .linear
  // Sorted by row/start and disjoint within each row; renderers can walk the
  // immutable decoration in linear time without knowing selection semantics.
  // Linear selections can include zero-width endpoint markers so projections
  // retain selected hard-row separators. These markers paint no cells.
  package var segments: [Segment] = []
  package var issue: TerminalSelectionFailure?
  package static let none = TerminalSelectionSnapshot()
}
package struct CursorSnapshot: Decodable, Equatable {
  package let row: Int
  package let col: Int
  package let pending_wrap: Bool
  package let visible: Bool
  package let shape: Int
}
package struct ModesSnapshot: Decodable, Equatable {
  package let application_cursor: Bool
  package let bracketed_paste: Bool
  package let focus: Bool
  package let mouse: Int
  package let sgr_mouse: Bool
  /// Effective extended mouse encoding; absent in older serialized snapshots.
  package var mouse_encoding: Int? = nil
  package let reverse_video: Bool
  package let newline: Bool?
  /// The OSC 22 pointer shape the program set; nil leaves it to the host.
  package var pointer_shape: String? = nil
  /// Mode 5522: a paste announces the clipboard's MIME types instead.
  package var paste_events: Bool? = nil
}
package struct ImageKey: Hashable {
  package let id: UInt32
  package let generation: UInt64
}
package struct ImagePlacementSnapshot: Decodable, Equatable {
  package let image: UInt32
  package let generation: UInt64
  package let width: Int
  package let height: Int
  package let source: [Int]
  package let row: Int
  package let col: Int
  package let columns: Int
  package let rows: Int
  package let offset: [Int]
  package let natural: Bool
  package let z: Int
  package let placement: UInt64
  /// The drawn size in pixels, when it is not fitted to the cells.
  package var extent: [Int]? = nil
  /// Only iTerm's preserveAspectRatio=0 uses the whole requested box.
  package var stretch: Bool? = nil
  package var key: ImageKey { ImageKey(id: image, generation: generation) }
}
package final class ImagePixels: Sendable {
  package let data: Data
  package init(_ data: Data) { self.data = data }
}
package struct TerminalSnapshot: Decodable {
  // The publication contract is bounded independently of handle creation.
  // Keep this preflight usable without allocating or projecting a grid.
  package static func geometryError(columns: Int, rows: Int) -> String? {
    guard (1...4096).contains(columns), (1...4096).contains(rows),
          columns <= 1_048_576 / rows else { return "Invalid snapshot dimensions or palette" }
    return nil
  }
  package let at_prompt: Bool
  // Old persisted/remote snapshot metadata predates this field. Nil must not
  // be treated as shell readiness by callers.
  package let input_ready: Bool?
  package var search: [SearchHighlight]
  package var images: [ImagePlacementSnapshot]
  package var imagePixels: [ImageKey: ImagePixels] = [:]
  package enum CodingKeys: String, CodingKey {
    case at_prompt, input_ready, search, images, revision, geometry_epoch, document_epoch, history_epoch, screen_epoch,
      scroll_offset, following_tail, viewport_clamp_revision, cols, rows, cursor, modes, alternate, title, cwd,
      history_rows, palette, default_fg, default_bg, cursor_color, selectionPresentation, selection, search_matches
  }
  package let revision: UInt64
  package let geometry_epoch: UInt64
  package let document_epoch: UInt64
  package let history_epoch: UInt64
  package let screen_epoch: UInt64
  package let scroll_offset: Int
  package let following_tail: Bool
  package let viewport_clamp_revision: UInt64
  package let cols: Int
  package var rows: [RowSnapshot]
  package let cursor: CursorSnapshot
  package let modes: ModesSnapshot
  package let alternate: Bool
  package let title: String
  package let cwd: String?
  package let history_rows: Int
  package let palette: [[Int]]
  package let default_fg: [Int]
  package let default_bg: [Int]
  /// Non-zero when produced by `TerminalEmulator`; lets the renderer validate
  /// palette identity in O(1) without comparing all 256 RGB entries per frame.
  package var paletteRevision: UInt64 = 0
  package var cursor_color: UInt32? = nil
  package var selectionPresentation: TerminalSelectionPresentation? = nil
  package var selection: TerminalSelectionSnapshot = .none
  /// Visible matches other than the navigated one, which stays in `search`.
  package var search_matches: [SearchHighlight] = []
  /// Immutable rows beyond the advertised viewport, for fractional UI
  /// translation. Never changes the core snapshot's terminal dimensions.
  package var presentationOverscan: TerminalPresentationOverscan? = nil

  package func selectionHit(row: Int, boundary: Int, affinity: TerminalSelectionAffinity = .before) -> TerminalSelectionHit? {
    selectionPresentation?.hit(row: row, boundary: boundary, affinity: affinity)
  }
}

package struct TerminalPresentationOverscan {
  /// A sub-row translation uncovers less than one row, and the view holds
  /// less than one row below its last whole one.
  package static let maximumRows = 2
  /// The rows that follow the viewport, nearest first. Never empty.
  package let rows: [RowSnapshot]
  package let images: [ImagePlacementSnapshot]
  package let selection: TerminalSelectionSnapshot
  package let search: [SearchHighlight]
  package let searchMatches: [SearchHighlight]
}

extension TerminalSnapshot {
  /// A UI-local projection. The guard rows carry the same generation and
  /// exact row proofs as the advertised rows; validation remains unchanged.
  package func includingPresentationOverscan() -> TerminalSnapshot {
    guard let overscan = presentationOverscan, let proof = selectionPresentation,
      Self.geometryError(columns: cols, rows: rows.count + overscan.rows.count) == nil else { return self }
    var value = self
    value.rows.append(contentsOf: overscan.rows)
    value.images = overscan.images
    value.selectionPresentation = TerminalSelectionPresentation(snapshotID: proof.snapshotID,
      documentGeneration: proof.documentGeneration, screen: proof.screen, geometryEpoch: proof.geometryEpoch,
      columns: proof.columns, rows: proof.rows + overscan.rows.map {
        .init(id: $0.id, revision: $0.revision, softWrapped: $0.soft_wrapped)
      })
    value.selection = overscan.selection
    value.search = overscan.search
    value.search_matches = overscan.searchMatches
    value.presentationOverscan = nil
    return value
  }
}
extension TerminalSnapshot {
  // Old diagnostic/persisted snapshots can still be read, but cannot create
  // actionable presented hits without the new owner identity metadata.
  package init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    at_prompt = try values.decode(Bool.self, forKey: .at_prompt)
    input_ready = try values.decodeIfPresent(Bool.self, forKey: .input_ready)
    search = try values.decode([SearchHighlight].self, forKey: .search)
    images = try values.decode([ImagePlacementSnapshot].self, forKey: .images)
    revision = try values.decode(UInt64.self, forKey: .revision)
    geometry_epoch = try values.decode(UInt64.self, forKey: .geometry_epoch)
    document_epoch = try values.decode(UInt64.self, forKey: .document_epoch)
    history_epoch = try values.decode(UInt64.self, forKey: .history_epoch)
    screen_epoch = try values.decode(UInt64.self, forKey: .screen_epoch)
    scroll_offset = try values.decode(Int.self, forKey: .scroll_offset)
    following_tail = try values.decode(Bool.self, forKey: .following_tail)
    viewport_clamp_revision = try values.decode(UInt64.self, forKey: .viewport_clamp_revision)
    cols = try values.decode(Int.self, forKey: .cols)
    rows = try values.decode([RowSnapshot].self, forKey: .rows)
    cursor = try values.decode(CursorSnapshot.self, forKey: .cursor)
    modes = try values.decode(ModesSnapshot.self, forKey: .modes)
    alternate = try values.decode(Bool.self, forKey: .alternate)
    title = try values.decode(String.self, forKey: .title)
    cwd = try values.decodeIfPresent(String.self, forKey: .cwd)
    history_rows = try values.decode(Int.self, forKey: .history_rows)
    palette = try values.decode([[Int]].self, forKey: .palette)
    default_fg = try values.decode([Int].self, forKey: .default_fg)
    default_bg = try values.decode([Int].self, forKey: .default_bg)
    cursor_color = try values.decodeIfPresent(UInt32.self, forKey: .cursor_color)
    selectionPresentation = try values.decodeIfPresent(TerminalSelectionPresentation.self, forKey: .selectionPresentation)
    selection = try values.decodeIfPresent(TerminalSelectionSnapshot.self, forKey: .selection) ?? .none
    search_matches = try values.decodeIfPresent([SearchHighlight].self, forKey: .search_matches) ?? []
  }
}
package struct SearchHighlight: Decodable, Equatable {
  package let row: Int
  package let start: Int
  package let end: Int
}
