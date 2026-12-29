#if !os(WASI)
import Foundation
#endif

extension TerminalEmulator {
  func finishQuery() {
    let payload = String(decoding: sequenceBytes, as: UTF8.self)
    sequenceBytes.removeAll(keepingCapacity: sequenceBytes.capacity <= 65_536)
    if payload.hasPrefix("+q") {
      replies.append(contentsOf: TerminalQueries.termcap(String(payload.dropFirst(2)), applicationCursor: applicationCursor).utf8)
    } else if payload.hasPrefix("$q") {
      let s = screen
      replies.append(contentsOf: TerminalQueries.status(String(payload.dropFirst(2)), style: pen, protected: protectedOutput,
        top: s.topMargin, bottom: s.bottomMargin, left: s.leftMargin, right: s.rightMargin, cursorShape: s.cursorShape,
        rows: rowCount).utf8)
    }
  }
  func finishString() {
    if case .osc = parser {
      // OSC bytes are lossy UTF-8 decoded before command dispatch.
      let decoded = String(decoding: sequenceBytes, as: UTF8.self)
      sequenceBytes.removeAll(keepingCapacity: sequenceBytes.capacity <= 65_536)
      let parts = decoded.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
      let command = parts.first.map(String.init) ?? ""
      let value = parts.count > 1 ? String(parts[1]) : ""
      if command == "72", let dragControl {
        dragControl(value)
        return
      }
      if command == "5113", let fileTransferControl {
        fileTransferControl(value)
        return
      }
      if !command.isEmpty, let code = Int(command) {
        // Record observed numeric OSC payloads before built-in dispatch so
        // early returns (for example OSC 9;4 when notifications are off) do
        // not drop observed events. Clipboard codes 52/5522 stay excluded.
        customOSC.record(code: code, payload: value)
      }
      if command == "0" || command == "2" {
        title = sanitizedTitle(value); if command == "0" { iconTitle = title }
        changed(document: false, screen: false)
      }
      else if command == "1" { iconTitle = sanitizedTitle(value) }
      else if command == "7" {
        if value.utf8.count <= 8192 { currentDirectory = value }
      }
      else if command == "8" {
        if let parameterSeparator = value.firstIndex(of: ";") {
          let uri = String(value[value.index(after: parameterSeparator)...])
          if uri.utf8.count <= 8192 {
            currentLink = uri.isEmpty ? nil : uri
            if !uri.isEmpty {
              // OSC 8 parameters are colon-separated key=value pairs. Retain
              // only the defined id field; reject overlong/control IDs rather
              // than truncating two distinct identities to the same value.
              let parameters = value[..<parameterSeparator].split(separator: ":", omittingEmptySubsequences: false)
              if let field = parameters.first(where: { $0.hasPrefix("id=") }) {
                let id = String(field.dropFirst(3))
                if !id.isEmpty, id.utf8.count <= 256,
                   !id.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
                  attributes.linkID = id
                }
              }
            }
          }
        }
      }
      else if ["4", "5", "6", "10", "11", "12", "104", "105", "106", "110", "111", "112"].contains(command) {
        for reply in palette.applyOSC(command: command, value: value) { replies.append(contentsOf: reply.utf8) }
        refreshGraphicsPalette()
        changed(document: false, screen: false)
      }
      else if command == "133" {
        if !usingAlternate,
           let event = commandHistory.marker(value, row: screen.rows[screen.cursorRow].id, directory: currentDirectory) {
          recordCommandEvent(event)
        }
        let marker = value.split(separator: ";", omittingEmptySubsequences: false).first
        var current = screen
        switch marker {
        case "A", "B":
          if marker == "A" {
            current.promptPhase = .drawing
            current.promptRedraw = value.split(separator: ";", omittingEmptySubsequences: false).dropFirst().contains { $0 == "redraw=1" }
            current.promptAnchor = PromptAnchor(row: current.rows[current.cursorRow].id,
                                                column: current.cursorColumn,
                                                pendingWrap: current.pendingWrap)
          } else {
            current.promptPhase = .inputReady
          }
        case "C", "D": current.promptPhase = .none; current.retirePromptAnchor()
        default: break
        }
        screen = current
      }
      else if command == "5522" {
        switch kittyClipboard.consume(value) {
        case .none: break
        case .reply(let reply): replies.append(contentsOf: reply.utf8)
        case .write(let items):
          if !enqueueClipboard(items, kitty: true) {
            replies.append(contentsOf: KittyClipboard.status("write", "EBUSY").utf8)
          }
        case .read(let request):
          if clipboardReads.count < Self.maximumPendingClipboardRequests { clipboardReads.append(request) }
          else { replies.append(contentsOf: KittyClipboard.status("read", "EBUSY").utf8) }
        }
      }
      else if command == "7771" {
        answerFontCoverage(value)
      }
      else if command == "66" {
        applyTextSizing(value)
      }
      else if command == "22" {
        if let reply = applyPointerShape(value) { replies.append(contentsOf: reply.utf8) }
      }
      else if command == "9" || command == "777" || command == "99" {
        // A host that does not post notifications does not claim them either.
        guard notificationsAvailable else { return }
        let request: TerminalNotificationRequest?
        switch command {
        case "9": request = notificationParser.osc9(value)
        case "777": request = notificationParser.osc777(value)
        default:
          let (finished, reply) = notificationParser.osc99(value)
          if let reply { replies.append(contentsOf: reply.utf8) }
          request = finished
        }
        if let request, notificationRequests.count < Self.maximumNotificationRequests {
          notificationRequests.append(request)
        }
      }
      else if command == "1337" {
        if value.hasPrefix("MultipartFile=") {
          multipartImage = InlineImageDecoder(multipartHeader: String(value.dropFirst("MultipartFile=".count)))
        } else if value == "FileEnd" {
          let decoder = multipartImage; multipartImage = nil
          if let image = decoder?.finish(download: { [self] in _ = downloads.enqueue(name: $0, data: $1) }) {
            showInlineImage(image.request, width: image.width, height: image.height, rgba: image.rgba, frames: image.frames)
          }
        } else if value == "ReportCellSize" {
          replies.append(Data("\u{1b}]1337;ReportCellSize=\(cellPixelHeight);\(cellPixelWidth)\u{1b}\\".utf8))
        } else if value == "Capabilities" {
          // F is the File capability. Saving received bytes remains an explicit
          // host action; receipt never chooses or writes a filesystem path.
          replies.append(Data("\u{1b}]1337;Capabilities=T3LrBFSyHSx\u{1b}\\".utf8))
        }
      }
      return
    }
    guard case .apc = parser else {
      sequenceBytes.removeAll(keepingCapacity: sequenceBytes.capacity <= 65_536)
      return
    }
    let payload = Data(sequenceBytes)
    sequenceBytes.removeAll(keepingCapacity: sequenceBytes.capacity <= 65_536)
    if payload.starts(with: Self.glyphProtocolPrefix) {
      answerGlyphProtocol(String(decoding: payload.dropFirst(Self.glyphProtocolPrefix.count), as: UTF8.self))
      return
    }
    guard payload.first == 0x47 else { return }
    // Printing can move history rows, but the graphics protocol is the only
    // path that needs live anchor membership.  Pruning here keeps ordinary
    // scalar output O(1) while retaining the placement cap semantics.
    pruneGraphicsAnchors()
    if graphicsPaletteStale { refreshGraphicsPalette() }
    let s = screen
    let outcome = graphics.consume(payload, context: KittyGraphicsContext(
      alternate: usingAlternate, row: s.rows[s.cursorRow].id, column: s.cursorColumn,
      cellWidth: cellPixelWidth, cellHeight: cellPixelHeight, screenRows: s.rows.map(\.id),
      rowPositions: graphics.hasPlacements ? graphicsRowPositions(offset: 0) : [:],
      primaryRowPositions: usingAlternate && graphics.hasPlacements ? primaryGraphicsRowPositions() : [:],
      virtualOrigins: virtualParentOrigins(offset: 0)), now: clock)
    applyGraphicsOutcome(outcome)
  }
  func applyGraphicsOutcome(_ outcome: KittyGraphicsOutcome) {
    let s = screen
    if let reply = outcome.reply { replies.append(reply) }
    if let advance = outcome.advance {
      resetClusterBoundary()
      var moved = s
      moved.cursorColumn = min(columns - 1, moved.cursorColumn + advance.0)
      moved.cursorRow = min(rowCount - 1, moved.cursorRow + advance.1)
      moved.pendingWrap = false
      screen = moved
    }
    changed(document: false)
  }
  /// Shows a decoded picture at the cursor and moves the cursor past it.
  /// The screen scrolls as the picture needs, so all of it stays visible
  /// (it is anchored to its first row, which scrolls with the text).
  /// `below` leaves the cursor on the line after the picture, in the column
  /// it began in, as Sixel does; otherwise it ends on the picture's last
  /// row, to its right, as iTerm2's inline images do.
  func showSixel(width: Int, height: Int, rgba: Data) {
    if sixelDisplayMode {
      let s = screen
      _ = graphics.show(width: width, height: height, rgba: rgba, columns: 0, rows: 0,
        context: KittyGraphicsContext(alternate: usingAlternate, row: s.rows[0].id, column: 0,
          cellWidth: cellPixelWidth, cellHeight: cellPixelHeight, screenRows: s.rows.map(\.id),
          rowPositions: graphics.hasPlacements ? graphicsRowPositions(offset: 0) : [:],
          primaryRowPositions: usingAlternate && graphics.hasPlacements ? primaryGraphicsRowPositions() : [:],
          virtualOrigins: virtualParentOrigins(offset: 0)))
      changed()
    } else {
      showPicture(width: width, height: height, rgba: rgba, columns: 0, rows: 0, below: !sixelCursorRight)
    }
  }
  private func showPicture(width: Int, height: Int, rgba: Data, columns wanted: Int, rows wantedRows: Int, below: Bool,
                           frames: [InlineImageDecoder.Frame] = [], stretch: Bool = false) {
    pruneGraphicsAnchors()
    let s = screen
    guard s.rows.indices.contains(s.cursorRow), let cells = graphics.show(
      width: width, height: height, rgba: rgba, columns: wanted, rows: wantedRows,
      context: KittyGraphicsContext(
        alternate: usingAlternate, row: s.rows[s.cursorRow].id, column: s.cursorColumn,
        cellWidth: cellPixelWidth, cellHeight: cellPixelHeight, screenRows: s.rows.map(\.id),
        rowPositions: graphics.hasPlacements ? graphicsRowPositions(offset: 0) : [:],
        primaryRowPositions: usingAlternate && graphics.hasPlacements ? primaryGraphicsRowPositions() : [:],
        virtualOrigins: virtualParentOrigins(offset: 0)), animation: frames, stretch: stretch)
    else { return }
    resetClusterBoundary()
    for _ in 0..<(below ? cells.rows : cells.rows - 1) { index(reverse: false) }
    var moved = screen
    moved.cursorColumn = below ? s.cursorColumn : min(columns - 1, s.cursorColumn + cells.columns)
    moved.pendingWrap = false
    screen = moved
    changed()
  }
  /// Turns an inline image's `width` and `height` into cells. A picture
  /// wider than the room to the right of the cursor is scaled to fit it.
  func showInlineImage(_ request: InlineImageDecoder.Request, width: Int, height: Int, rgba: Data,
                       frames: [InlineImageDecoder.Frame] = []) {
    let cellWidth = max(1, cellPixelWidth), cellHeight = max(1, cellPixelHeight)
    func cells(_ size: InlineImageDecoder.Size, of total: Int, cell: Int) -> Int? {
      switch size {
      case .automatic: return nil
      case .cells(let count): return count
      case .pixels(let pixels): return max(1, (pixels + cell - 1) / cell)
      case .percent(let percent): return max(1, total * percent / 100)
      }
    }
    let room = max(1, columns - screen.cursorColumn)
    var wide = cells(request.width, of: columns, cell: cellWidth) ?? 0
    var tall = cells(request.height, of: rowCount, cell: cellHeight) ?? 0
    if wide == 0, tall == 0 {
      if (width + cellWidth - 1) / cellWidth > room { wide = room }
    } else if wide > 0, tall > 0, request.preservesAspectRatio {
      // The largest size of the picture's shape inside the box asked for.
      let boxWidth = wide * cellWidth, boxHeight = tall * cellHeight
      if boxWidth * height <= boxHeight * width {
        tall = max(1, (boxWidth * height / width + cellHeight - 1) / cellHeight)
      } else {
        wide = max(1, (boxHeight * width / height + cellWidth - 1) / cellWidth)
      }
    }
    showPicture(width: width, height: height, rgba: rgba, columns: min(wide, 4096), rows: min(tall, 4096), below: false,
      frames: frames, stretch: !request.preservesAspectRatio)
  }
  func enqueueClipboard(_ data: Data) { _ = enqueueClipboard([.text(data)]) }
  /// Queues a write for the host; false when as many as it may hold wait.
  func enqueueClipboard(_ items: [ClipboardItem], kitty: Bool = false) -> Bool {
    let cost = items.reduce(0) { $0 + $1.data.count }
    guard cost <= (kitty ? KittyClipboard.maximumBytes : OSC52Decoder.maximumDecodedBytes),
      cost <= KittyClipboard.maximumBytes - clipboardCosts.values.reduce(0, +),
      pendingClipboardRequests.count < Self.maximumPendingClipboardRequests else { return false }
    var requestID = nextClipboardRequestID
    repeat {
      nextClipboardRequestID &+= 1
      if nextClipboardRequestID == 0 { nextClipboardRequestID = 1 }
      if requestID != 0 && pendingClipboardRequests[requestID] == nil { break }
      requestID = nextClipboardRequestID
    } while true
    clipboardCosts[requestID] = cost
    if kitty { clipboardCredentials[requestID] = kittyClipboard.credential }
    pendingClipboardRequests[requestID] = kitty
    clipboardRequests.append((requestID, items))
    return true
  }
  /// mintty's Font Glyph Coverage Enquiry, `OSC 7771 ; ? ; cp ; cp … ST`
  /// with decimal code points: the answer repeats each field, empty where
  /// the fonts have no glyph.
  func answerFontCoverage(_ value: String) {
    guard let covers = glyphCoverage else { return }
    let fields = value.split(separator: ";", omittingEmptySubsequences: false)
    guard fields.first == "?" else { return }
    let answers = fields.dropFirst().prefix(Self.maximumCoverageQueries).map { field -> String in
      guard let value = UInt32(field), covers(value) else { return "" }
      return String(field)
    }
    replies.append(contentsOf: "\u{1b}]7771;!\(answers.map { ";" + $0 }.joined())\u{1b}\\".utf8)
  }

  static let glyphProtocolPrefix = Data("25a1;".utf8)
  /// The code points a program may register glyphs for (§4).
  static let glyphRegistrationBlock: ClosedRange<UInt32> = 0x100000...0x1003FF
  /// The Glyph Protocol, `APC 25a1 ; verb ; … ST`: `s` asks for support,
  /// answered with no registration formats, and `q ; cp=HEX` whether the
  /// fonts draw a code point, answered `status=system` or empty. A query
  /// it cannot answer gets a `reason=` instead (§5.4): `unsupported` for a
  /// grapheme cluster, `malformed_query` for anything but one valid `cp`.
  /// With no formats there is nothing to register: `r` is refused, as
  /// `out_of_namespace` outside the registration block and
  /// `unsupported_format` inside it, and `c` clears the empty glossary.
  /// Both follow the request's `reply=` (§6.1).
  func answerGlyphProtocol(_ value: String) {
    guard let covers = glyphCoverage else { return }
    let fields = value.split(separator: ";", omittingEmptySubsequences: false)
    func reply(_ text: String) { replies.append(contentsOf: "\u{1b}_25a1;\(text)\u{1b}\\".utf8) }
    func hex(_ digits: Substring) -> UInt32? {
      (1...8).contains(digits.count) && digits.allSatisfy(\.isHexDigit) ? UInt32(digits, radix: 16) : nil
    }
    switch fields.first {
    case "s":
      reply("s;fmt=")
    case "q":
      let keys = fields.dropFirst()
      let points = keys.filter { $0.hasPrefix("cp=") }, clusters = keys.filter { $0.hasPrefix("grapheme=") }
      if points.isEmpty, clusters.count == 1 {
        let scalars = clusters[0].dropFirst(9).split(separator: ",", omittingEmptySubsequences: false).map(hex)
        guard (1...32).contains(scalars.count), scalars.allSatisfy({ $0.flatMap(Unicode.Scalar.init) != nil }) else {
          return reply("q;reason=malformed_query")
        }
        return reply("q;grapheme=\(scalars.map { String($0!, radix: 16) }.joined(separator: ","));reason=unsupported")
      }
      guard points.count == 1, clusters.isEmpty, let value = hex(points[0].dropFirst(3)) else {
        return reply("q;reason=malformed_query")
      }
      let point = "cp=\(String(value, radix: 16))"
      guard Unicode.Scalar(value) != nil else { return reply("q;\(point);reason=malformed_query") }
      reply("q;\(point);status=\(covers(value) ? "system" : "")")
    case "r", "c":
      let verb = fields[0], keys = fields.dropFirst()
      let level = keys.first { $0.hasPrefix("reply=") }.map { $0.dropFirst(6) } ?? "1"
      let value = keys.first { $0.hasPrefix("cp=") }.flatMap { hex($0.dropFirst(3)) }
      let point = value.map { ";cp=\(String($0, radix: 16))" } ?? ""
      let failure: String?
      if value.map({ !Self.glyphRegistrationBlock.contains($0) }) ?? (verb == "r") {
        failure = "out_of_namespace"
      } else {
        failure = verb == "r" ? "unsupported_format" : nil
      }
      if let failure, level != "0" { reply("\(verb)\(point);status=1;reason=\(failure)") }
      else if failure == nil, level == "1" { reply("\(verb)\(point);status=0") }
    default: break
    }
  }

  /// Kitty's text sizing protocol, OSC 66. `w=` gives the number of cells
  /// the text occupies (1–7), whatever its Unicode width; without it each
  /// character takes its own. `s=` (1–7) draws the text that many times
  /// larger, in a block of `s·w` by `s` cells. `n=`/`d=` draw it at a
  /// fraction of that size inside the same cells, placed by `v=` and `h=`.
  /// `x=`, `y=`, `c=`, `r=` draw a sub-rectangle of the `s·w` by `s` block
  /// (requires `w > 0`).
  func applyTextSizing(_ value: String) {
    let parts = value.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts.count == 2, parts[1].utf8.count <= 4096 else { return }
    var width = 0, scale = 1, numerator = 0, denominator = 0, vertical = 0, horizontal = 0
    var partX = 0, partY = 0, partColumns = 0, partRows = 0
    for field in parts[0].split(separator: ":") {
      guard let equals = field.firstIndex(of: "=") else { continue }
      let key = field[..<equals], number = Int(field[field.index(after: equals)...])
      switch key {
      case "s": guard let number, (1...7).contains(number) else { return }; scale = number
      case "w": guard let number, (0...7).contains(number) else { return }; width = number
      case "n": guard let number, (0...15).contains(number) else { return }; numerator = number
      case "d": guard let number, (0...15).contains(number) else { return }; denominator = number
      case "v": guard let number, (0...2).contains(number) else { return }; vertical = number
      case "h": guard let number, (0...2).contains(number) else { return }; horizontal = number
      case "x": guard let number, (0...48).contains(number) else { return }; partX = number
      case "y": guard let number, (0...6).contains(number) else { return }; partY = number
      case "c": guard let number, (0...49).contains(number) else { return }; partColumns = number
      case "r": guard let number, (0...7).contains(number) else { return }; partRows = number
      default: break
      }
    }
    let hasPart = partX != 0 || partY != 0 || partColumns != 0 || partRows != 0
    var part: TextScalePart? = nil
    if hasPart {
      guard width > 0 else { return }
      let blockWidth = scale * width, blockHeight = scale
      guard partX < blockWidth, partY < blockHeight else { return }
      let drawColumns = partColumns == 0 ? blockWidth - partX : partColumns
      let drawRows = partRows == 0 ? blockHeight - partY : partRows
      guard partX + drawColumns <= blockWidth, partY + drawRows <= blockHeight else { return }
      part = TextScalePart(x: partX, y: partY, columns: drawColumns, rows: drawRows)
    }
    // Escape-code-safe text: controls are dropped.
    let text = String(String.UnicodeScalarView(parts[1].unicodeScalars.filter { $0.properties.generalCategory != .control }))
    guard !text.isEmpty else { return }
    if let part {
      let block = TextScale(scale: scale, width: width, numerator: numerator, denominator: denominator,
                            vertical: vertical, horizontal: horizontal)
      putScaled(text, scale: block, part: part)
      return
    }
    if scale > 1 || (numerator > 0 && denominator > numerator) {
      func block(_ cells: Int) -> TextScale {
        TextScale(scale: scale, width: cells, numerator: numerator, denominator: denominator,
                  vertical: vertical, horizontal: horizontal)
      }
      if width > 0 { putScaled(text, scale: block(width)); return }
      for cluster in TerminalText.clusters(in: text) {
        putScaled(cluster, scale: block(min(7, max(1, TerminalText.cellWidth(of: cluster)))))
      }
      return
    }
    if width == 0 {
      for scalar in text.unicodeScalars { put(scalar) }
      return
    }
    let clusters = TerminalText.clusters(in: text)
    let widths = clusters.map { max(1, TerminalText.cellWidth(of: $0)) }
    // One character, or text too wide for its cells, is one block of that
    // width: drawn from its left edge, and made smaller when it has to be.
    if clusters.count == 1 || widths.reduce(0, +) > width {
      putScaled(text, scale: TextScale(scale: 1, width: width))
      return
    }
    // Otherwise each character keeps its own cells, as many as fit, and
    // blanks fill the rest.
    resetClusterBoundary()
    var used = 0
    for (cluster, cells) in zip(clusters, widths) {
      guard used + cells <= width else { break }
      for scalar in cluster.unicodeScalars { put(scalar) }
      resetClusterBoundary()
      used += cells
    }
    for _ in used..<width { put(" ") }
    resetClusterBoundary()
  }

  static let maximumPointerShapes = 16

  /// Kitty's pointer shape protocol: `OSC 22 ; [=]name` sets the current
  /// shape (empty resets), `>names` pushes, `<` pops and `?names` queries.
  /// A name the host cannot show stands for the pane's own pointer, so a
  /// push and its pop still match. Without shapes from the host the
  /// protocol is not answered.
  func applyPointerShape(_ value: String) -> String? {
    guard !pointerShapes.isEmpty else { return nil }
    let operation = value.first.flatMap { "=><?".contains($0) ? $0 : nil }
    let names = (operation == nil ? Substring(value) : value.dropFirst()).split(separator: ",").map(String.init)
    func shown(_ name: String) -> String { pointerShapes.contains(name) ? name : "" }
    var s = screen
    switch operation {
    case "?":
      let answers = names.map { name -> String in
        switch name {
        case "__current__": return s.pointerShapes.last.flatMap { $0.isEmpty ? nil : $0 } ?? "0"
        // The pane shows the I-beam, also while a program reports the mouse.
        case "__default__", "__grabbed__": return "text"
        default: return pointerShapes.contains(name) ? "1" : "0"
        }
      }
      return "\u{1b}]22;\(answers.joined(separator: ","))\u{1b}\\"
    case ">":
      for name in names {
        if s.pointerShapes.count == Self.maximumPointerShapes { s.pointerShapes.removeFirst() }
        s.pointerShapes.append(shown(name))
      }
    case "<":
      if !s.pointerShapes.isEmpty { s.pointerShapes.removeLast() }
    default:
      if let name = names.first {
        if s.pointerShapes.isEmpty { s.pointerShapes.append(shown(name)) } else { s.pointerShapes[s.pointerShapes.count - 1] = shown(name) }
      } else {
        s.pointerShapes.removeAll()
      }
    }
    if s.pointerShapes != screen.pointerShapes {
      screen = s
      changed(document: false, screen: false)
    }
    return nil
  }
  /// The shape the program set, if the host shows it.
  var currentPointerShape: String? { screen.pointerShapes.last.flatMap { $0.isEmpty ? nil : $0 } }

  func sanitizedTitle(_ value: String) -> String { Self.sanitizedText(value, limit: 4096) }
  /// `value` without control scalars and the bidirectional controls that
  /// can disguise a host or path, cut at `limit` UTF-8 bytes.
  static func sanitizedText(_ value: String, limit: Int) -> String {
    var result = ""
    var byteCount = 0
    // Remove direction overrides, isolates and marks that can disguise a
    // host/path. Preserve other format scalars, including ZWJ and WORD JOINER.
    for scalar in value.unicodeScalars where scalar.properties.generalCategory != .control
      && ![0x061c, 0x200e, 0x200f, 0x202a, 0x202b, 0x202c, 0x202d, 0x202e, 0x2066, 0x2067, 0x2068, 0x2069].contains(scalar.value) {
      let nextCount = scalar.utf8.count
      guard byteCount + nextCount <= limit else { break }
      result.unicodeScalars.append(scalar)
      byteCount += nextCount
    }
    return result
  }
}
