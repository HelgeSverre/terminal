#if !os(WASI)
import Foundation
#endif

/// A terminal with no window and no process: bytes go in, and the screen's
/// text and the terminal's replies come out. It suits tests, recordings and
/// a host that has its own transport and its own drawing.
///
/// An instance is not thread-safe. Use it from one thread or queue at a time.
public final class HeadlessTerminal {
  /// What is on screen at one moment.
  public struct Screen: Sendable {
    /// One string per row, top to bottom, without trailing spaces.
    public let rows: [String]
    /// The cursor's zero-based row within the viewport.
    public let cursorRow: Int
    /// The cursor's zero-based column within the viewport.
    public let cursorColumn: Int
    /// The title the program set, or an empty string.
    public let title: String
    /// The active cursor color, including OSC 12 overrides.
    public let cursorColor: UInt32
    /// Whether the program is using the alternate screen.
    public let isAlternateScreen: Bool
    /// The location the program last reported with OSC 7, as it sent it.
    public let workingDirectory: String?
    /// Every cell of every row, with its colors resolved. A wide character
    /// is followed by a cell with `isContinuation` set and no text.
    public let cells: [[Cell]]
    /// The pictures on screen: Kitty graphics, Sixel and iTerm2 inline
    /// images, in drawing order.
    public let images: [Image]
    /// Rows that have scrolled off the top and are kept.
    public let historyRows: Int
    /// Every visible search match highlight in the current viewport.
    public let searchHighlights: [SearchSegment]
    /// Visible highlights belonging to the currently active search match.
    public let activeSearchHighlights: [SearchSegment]
    /// The engine-owned selection, including the revision used by copy.
    public let selection: Selection
    /// Physical rows requiring text repaint relative to the supplied frame.
    public let changedRows: [Int]
    public let cursorVisible: Bool
    /// DECSCUSR cursor shape code.
    public let cursorShape: Int
    public let paletteRevision: UInt64
    fileprivate let defaults: [[Int]]
    fileprivate let reversed: Bool
    fileprivate let owner: FrameOwner
    fileprivate let presentation: TerminalSelectionPresentation?
    /// A boundary from this screen, with a zero-based row and a column in
    /// 0...columns. Wide-character boundaries are resolved by the engine.
    public func selectionPoint(row: Int, column: Int) -> SelectionPoint? {
      presentation?.hit(row: row, boundary: column).map { SelectionPoint(hit: $0) }
    }
    /// The rows joined by newlines.
    public var text: String { rows.joined(separator: "\n") }
  }

  /// A picture placed on the grid. `row` may be negative when its top has
  /// scrolled off. Its pixels come from `pixels(of:)`.
  public struct Image: Equatable, Sendable {
    /// Zero-based viewport row where the image starts (negative if partially scrolled off).
    public let row: Int
    /// Zero-based viewport column where the image starts.
    public let column: Int
    /// Number of grid columns covered by the image.
    public let columns: Int
    /// Number of grid rows covered by the image.
    public let rows: Int
    /// Intrinsic image width in pixels.
    public let pixelWidth: Int
    /// Intrinsic image height in pixels.
    public let pixelHeight: Int
    /// Pixel crop [x, y, width, height] and destination offset [x, y].
    public let source: [Int]
    public let offset: [Int]
    public let extent: [Int]?
    public let natural: Bool
    public let stretch: Bool
    /// Kitty z order. Negative values draw below text.
    public let z: Int
    public let placement: UInt64
    public let id: UInt32
    public let generation: UInt64
  }

  /// One cell of the grid.
  public struct Cell: Equatable, Sendable {
    /// The character, which may be several code points; empty for a blank
    /// cell and for the second cell of a wide character.
    public let text: String
    /// Whether this cell is the trailing half of a wide character.
    public let isContinuation: Bool
    /// Resolved foreground color (`0xRRGGBB`) with palette, reverse video, and faint applied.
    public let foreground: UInt32
    /// Resolved background color (`0xRRGGBB`) with palette and reverse video applied.
    public let background: UInt32
    /// Whether the cell is rendered bold.
    public let bold: Bool
    /// Whether the cell is rendered italic.
    public let italic: Bool
    /// Whether the cell has any underline decoration.
    public let underlined: Bool
    /// Whether the cell has strikethrough decoration.
    public let struckThrough: Bool
    /// Whether the cell's text is concealed (SGR 8).
    public let concealed: Bool
    /// The target of an OSC 8 hyperlink.
    public let link: String?
    /// OSC 8's optional logical anchor identifier, without changing `link`.
    public let linkID: String?
    /// SGR 4 subtype, with zero for no underline.
    public let underlineStyle: Int
    public let underlineColor: UInt32
    public let overline: Bool
    public let blink: Bool
    public let scale: TextScale?
  }

  fileprivate final class FrameOwner: Sendable {}
  private let frameOwner = FrameOwner()
  let core: TerminalEmulator
  var selectionPending = false
  var searchToken: TerminalSearchToken?
  var searchResult: SearchResult = .cancelled
  /// Current grid width in columns.
  public private(set) var columns: Int
  /// Current grid height in rows.
  public private(set) var rows: Int

  /// Current retention after row and byte eviction.
  public var historyUsage: TerminalHistoryUsage { core.historyUsage }

  /// Apply both caps together, evicting the oldest rows first. Zero disables history.
  public func setHistoryLimits(rows: Int, bytes: Int) {
    core.setHistoryLimits(rows: rows, bytes: bytes)
  }

  /// Fails for a grid outside 1 to 4,096 columns and rows, or of more than
  /// 1,048,576 cells.
  public init?(columns: Int = 80, rows: Int = 24, identity: TerminalIdentity = .helgeTerminal,
               historyRows: Int = 50_000, historyBytes: Int = 64 * 1024 * 1024) {
    guard columns > 0, rows > 0, columns <= 4096, rows <= 4096, columns <= 1_048_576 / rows else { return nil }
    self.core = TerminalEmulator(columns: columns, rows: rows)
    self.core.setIdentity(identity)
    core.setHistoryLimits(rows: historyRows, bytes: historyBytes)
    self.columns = columns
    self.rows = rows
  }

  /// Interprets bytes a program wrote to the terminal. Returns when all of
  /// them have taken effect.
  public func feed(_ bytes: Data) {
    cancelPendingSelection()
    bytes.withUnsafeBytes { raw in
      let base = raw.bindMemory(to: UInt8.self).baseAddress
      var offset = 0
      // The emulator works in bounded steps, so a long repeat is finished by
      // asking again with nothing new.
      while true {
        let repeating = core.hasPendingWork
        guard offset < raw.count || repeating else { break }
        let consumed = core.feed(base.map { $0 + offset }, count: raw.count - offset, now: Self.now)
        offset += consumed
        // A step that only advanced a repeat consumes nothing and is progress.
        if consumed == 0, !repeating { break }
      }
    }
  }
  /// Interprets UTF-8 text as terminal output bytes.
  public func feed(_ text: String) { feed(Data(text.utf8)) }

  /// Takes completed OSC 1337 file downloads as data, in wire order. This
  /// terminal never writes them to disk. Up to four files and 32 MiB total
  /// wait here; further files are discarded until the caller takes these.
  /// Reset discards pending files; EOF discards only an incomplete transfer.
  public func takeDownloads() -> [TerminalDownload] { core.takeDownloads() }

  /// Takes pending OSC 133 command lifecycle events in wire order. Up to 256
  /// events wait here; newer events drop the oldest when full.
  public func takeCommandEvents() -> [TerminalCommandEvent] { core.takeCommandEvents() }

  /// Configures which numeric OSC codes are captured for `takeOSCEvents()`.
  /// Clipboard codes (`52` and `5522`) are always excluded.
  public func observeOSC(codes: Set<Int>) { core.setObservedOSCCodes(codes) }

  /// Takes observed OSC events in wire order. Payloads are sanitized and
  /// bounded to 8192 UTF-8 bytes; up to 256 events wait here before the
  /// oldest are dropped.
  public func takeOSCEvents() -> [TerminalOSCEvent] { core.takeOSCEvents() }

  /// Sets the colors the terminal starts from and reports to programs
  /// that ask (OSC 4, 10 and 11).
  public func setColors(_ colors: TerminalColorScheme) {
    core.setColorScheme(colors)
  }
  /// The state mode 2027 starts in: grapheme clusters (true, the default)
  /// or one cell run per code point with a width (false).
  public func setGraphemeClustering(_ enabled: Bool) { core.setGraphemeClusteringDefault(enabled) }
  /// Whether DECRQCRA, the checksum of a rectangle of the screen, is
  /// answered (false, the default). A one-cell rectangle gives that cell's
  /// character, so a program can read the screen back; conformance suites
  /// such as esctest read it this way.
  public func setRectangleChecksums(_ enabled: Bool) { core.answersRectangleChecksums = enabled }
  /// Changes the grid dimensions and reflows the document. Returns `false` if
  /// the requested dimensions are rejected, leaving the previous size intact.
  @discardableResult public func resize(columns: Int, rows: Int) -> Bool {
    cancelPendingSelection()
    guard columns > 0, rows > 0, columns <= 4096, rows <= 4096,
      core.resize(columns: columns, rows: rows)
    else { return false }
    self.columns = columns
    self.rows = rows
    return true
  }

  /// A picture's pixels: four bytes each, red, green, blue and alpha, row
  /// by row, alpha not premultiplied. Nil once the picture is gone.
  public func pixels(of image: Image) -> Data? {
    core.imageRGBA(id: image.id, generation: image.generation)
  }

  /// Tells the terminal how large a cell is drawn, in pixels. Pictures are
  /// laid out in cells from it; 8 by 16 is assumed until it is set.
  @discardableResult public func setCellSize(width: Int, height: Int) -> Bool {
    guard width > 0, height > 0, width <= 512, height <= 512 else { return false }
    return core.resize(columns: columns, rows: rows, cellWidth: width, cellHeight: height)
  }

  /// The bytes `key` sends to the program in the terminal's current modes,
  /// for a host to write to its transport. Empty for a key the terminal
  /// does not know.
  public func encode(_ key: TerminalKey, modifiers: TerminalKeyModifiers = []) -> Data {
    guard let code = key.code else { return Data() }
    let character = key.character
    let shifted = modifiers.contains(.shift) ? character.uppercased() : ""
    let committed = modifiers.contains(.shift) ? shifted : character
    let metadata = TerminalInputEncoder.KeyMetadata(
      shifted: shifted.unicodeScalars.count == 1 ? Character(shifted.unicodeScalars.first!) : nil,
      baseLayout: character.unicodeScalars.count == 1 ? Character(character.unicodeScalars.first!) : nil,
      associatedText: committed.isEmpty ? nil : committed,
      legacyText: committed.isEmpty ? nil : committed)
    return core.input(character, key: code, modifiers: modifiers.rawValue, event: 0, metadata: metadata) ?? Data()
  }

  /// What the terminal has to say back to the program since the last call:
  /// answers to status and attribute queries. A host with a transport writes
  /// these to it.
  public func takeReplies() -> Data {
    core.takeReplies()
  }

  /// The screen as it stands, or nil while the program holds the display
  /// back with synchronized output.
  /// `scrolledBack` moves the window that many rows into the history.
  public func screen(scrolledBack: Int = 0) -> Screen? {
    makeScreen(scroll: max(0, scrolledBack))
  }

  /// Reads the viewport left by search navigation without changing its offset.
  public func currentScreen() -> Screen? { makeScreen(scroll: nil) }

  /// A complete, immutable screen sharing unchanged rows with the last painted
  /// frame. Pass nil for a full repaint. Keep the last frame during sync holds.
  /// Cursor, search, selection and image layers are refreshed independently.
  public func renderFrame(since previous: Screen? = nil, scrolledBack: Int? = nil) -> Screen? {
    makeScreen(scroll: scrolledBack.map { max(0, $0) }, previous: previous)
  }

  private func makeScreen(scroll: Int?, previous: Screen? = nil) -> Screen? {
    guard let snapshot = core.snapshotValue(scroll: scroll, now: Self.now).snapshot
    else { return nil }
    func rgb(_ color: TerminalColor, _ fallback: [Int]) -> UInt32 {
      switch color.packed >> 24 {
      case 2:
        return color.packed & 0x00ff_ffff
      case 1:
        let index = Int(color.packed & 0xff)
        let parts = snapshot.palette.indices.contains(index) ? snapshot.palette[index] : fallback
        guard parts.count == 3 else { return 0 }
        return parts.reduce(0) { $0 << 8 | UInt32(min(255, max(0, $1))) }
      default:
        guard fallback.count == 3 else { return 0 }
        return fallback.reduce(0) { $0 << 8 | UInt32(min(255, max(0, $1))) }
      }
    }
    let defaults = [snapshot.default_fg, snapshot.default_bg]
    let presentation = snapshot.selectionPresentation
    let reusable = previous.flatMap { old -> Screen? in
      guard old.owner === frameOwner, old.paletteRevision == snapshot.paletteRevision,
        old.defaults == defaults, old.reversed == snapshot.modes.reverse_video,
        let a = old.presentation, let b = presentation, a.documentGeneration == b.documentGeneration,
        a.screen == b.screen, a.geometryEpoch == b.geometryEpoch, a.columns == b.columns,
        a.rows.count == b.rows.count else { return nil }
      return old
    }
    var changed: [Int] = []
    var lines: [String] = []
    let cells = snapshot.rows.enumerated().map { index, row -> [Cell] in
      if let old = reusable, row.id != 0, old.presentation?.rows[index] == presentation?.rows[index] {
        lines.append(old.rows[index])
        return old.cells[index]
      }
      changed.append(index)
      var line = row.cells.map { $0.kind == .continuation ? "" : ($0.text.isEmpty ? " " : $0.text) }.joined()
      while line.hasSuffix(" ") { line.removeLast() }
      lines.append(line)
      return row.cells.map { cell -> Cell in
        var foreground = rgb(cell.style.foreground, snapshot.default_fg)
        var background = rgb(cell.style.background, snapshot.default_bg)
        if cell.style.inverse != snapshot.modes.reverse_video { swap(&foreground, &background) }
        if cell.style.faint {
          // The view draws faint text at 65 % of its linear brightness;
          // this is the same on the encoded value, to the nearest step.
          foreground = [16, 8, 0].reduce(0) { $0 | UInt32(Double((foreground >> $1) & 255) * 0.82) << $1 }
        }
        return Cell(
          text: cell.kind == .continuation ? "" : cell.text, isContinuation: cell.kind == .continuation,
          foreground: foreground, background: background, bold: cell.style.bold, italic: cell.style.italic,
          underlined: cell.style.underline != 0, struckThrough: cell.style.strike, concealed: cell.style.conceal,
          link: cell.link, linkID: cell.linkID, underlineStyle: cell.style.underline,
          underlineColor: cell.style.underline_color.isDefault ? foreground : rgb(cell.style.underline_color, snapshot.default_fg),
          overline: cell.style.overline, blink: cell.style.blink, scale: cell.scale)
      }
    }
    return Screen(
      rows: lines, cursorRow: snapshot.cursor.row, cursorColumn: snapshot.cursor.col, title: snapshot.title, cursorColor: snapshot.cursor_color ?? TerminalColorScheme.standard.cursor,
      isAlternateScreen: snapshot.alternate, workingDirectory: snapshot.cwd,
      cells: cells,
      images: snapshot.images.map {
        Image(row: $0.row, column: $0.col, columns: $0.columns, rows: $0.rows,
              pixelWidth: $0.width, pixelHeight: $0.height, source: $0.source, offset: $0.offset,
              extent: $0.extent, natural: $0.natural, stretch: $0.stretch ?? false,
              z: $0.z, placement: $0.placement, id: $0.image, generation: $0.generation)
      },
      historyRows: snapshot.history_rows,
      searchHighlights: (snapshot.search_matches + snapshot.search).map { SearchSegment(row: $0.row, columns: $0.start..<$0.end) },
      activeSearchHighlights: snapshot.search.map { SearchSegment(row: $0.row, columns: $0.start..<$0.end) },
      selection: Selection(snapshot.selection), changedRows: changed,
      cursorVisible: snapshot.cursor.visible, cursorShape: snapshot.cursor.shape,
      paletteRevision: snapshot.paletteRevision, defaults: defaults, reversed: snapshot.modes.reverse_video,
      owner: frameOwner, presentation: presentation)
  }

  private static var now: UInt64 { EngineClock.uptimeMilliseconds }
}
