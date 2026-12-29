#if !os(WASI)
import Foundation
#endif

extension TerminalEmulator {
  package func recoveryCapture(maximumBytes: Int) -> TerminalRecoveryCapture {
    TerminalRecoveryCapture(history: history, primary: primary.rows, limit: historyLimit, maximumBytes: maximumBytes)
  }
  package func seedRecovery(_ text: String) {
    let saved = attributes
    pen.flags |= 2
    // Literal Unicode only. ESC, C0/C1 and DEL cannot become parser actions,
    // OSC clipboard requests, image transports or shell input on restoration.
    // A block of scaled text being read: its keys, then its text.
    var block: (keys: String, text: String?)?
    for scalar in text.unicodeScalars {
      if scalar == TerminalRecoveryCapture.scaledOpen { block = ("", nil) }
      else if scalar == TerminalRecoveryCapture.scaledMiddle, block != nil { block!.text = "" }
      else if scalar == TerminalRecoveryCapture.scaledClose {
        if let block, let text = block.text { applyTextSizing(block.keys + ";" + text) }
        block = nil
      } else if block != nil, scalar.value >= 32 {
        if block!.text == nil { block!.keys.unicodeScalars.append(scalar) } else { block!.text!.unicodeScalars.append(scalar) }
      }
      else if scalar.value == 10 { block = nil; carriageReturn(); lineFeed() }
      else if scalar.value == 9 { for _ in 0..<8 { put(" ") } }
      else if scalar.value >= 32 && !(127...159).contains(scalar.value) { put(scalar) }
    }
    if primary.cursorColumn != 0 { carriageReturn(); lineFeed() }
    attributes = saved
    forgetLastPrinted()
    changed(history: true)
  }
}

extension TerminalEmulator {
  package var handoffBoundary: Bool {
    guard case .ground = parser else { return false }
    return utf8.isIdle && repeatRemaining == 0 && syncDeadline == nil
  }
  /// The switches a handoff carries, under their names in its `modes`. A
  /// name stays with its switch for good: another build reads it.
  /// Immutable static table; key paths are only applied on the emulator's owning thread.
  nonisolated(unsafe) private static let handoffSwitches: [(name: String, value: ReferenceWritableKeyPath<TerminalEmulator, Bool>)] = [
    ("origin", \.originMode), ("leftRightMargins", \.leftRightMargins), ("autoWrap", \.autoWrap),
    ("reverseWrap", \.reverseWrap), ("reverseWrapUnlimited", \.reverseWrapUnlimited),
    ("cursesTabWrap", \.cursesTabWrap), ("isoEraseProtection", \.isoEraseProtection),
    ("insert", \.insertMode), ("newline", \.newlineMode),
    ("applicationCursor", \.applicationCursor), ("applicationKeypad", \.applicationKeypad),
    ("bracketedPaste", \.bracketedPaste), ("focusReporting", \.focusReporting),
    ("reverseVideo", \.reverseVideo), ("colorSchemeReports", \.colorSchemeReports),
    ("inBandResize", \.inBandResize), ("pasteEvents", \.pasteEvents),
    ("graphemeClustering", \.graphemeClustering),
    ("sixelDisplay", \.sixelDisplayMode), ("sixelCursorRight", \.sixelCursorRight),
    ("sixelPrivateColorRegisters", \.sixelPrivateColorRegisters),
  ]
  /// The same for settings with a number, and the numbers each may have.
  /// Immutable static table; key paths are only applied on the emulator's owning thread.
  nonisolated(unsafe) private static let handoffNumbers: [(name: String, value: ReferenceWritableKeyPath<TerminalEmulator, Int>, allowed: Set<Int>)] = [
    ("mouse", \.mouseMode, [0, 9, 1000, 1002, 1003]),
    ("mouseEncoding", \.mouseEncoding, [0, 1005, 1006, 1015, 1016]),
    ("modifyOtherKeys", \.modifyOtherKeys, [0, 1, 2]),
  ]
  private func handoffScreen(_ screen: TerminalScreen) -> TerminalHandoffState.Screen {
    let saved = screen.savedRendition
    return TerminalHandoffState.Screen(
      cursorRow: screen.cursorRow, cursorColumn: screen.cursorColumn, pendingWrap: screen.pendingWrap,
      savedRow: screen.savedRow, savedColumn: screen.savedColumn, savedPendingWrap: screen.savedPendingWrap,
      savedOrigin: saved.origin, savedStyle: .init(saved.style), savedLink: saved.link, savedLinkID: saved.linkID,
      savedProtected: saved.protected, savedCharsetSpecial: saved.charsetSpecial, savedCharsetSlot: saved.charsetSlot,
      keyboardFlags: screen.keyboardFlags, keyboardStack: screen.keyboardStack,
      cursorVisible: screen.cursorVisible, cursorShape: screen.cursorShape,
      top: screen.topMargin, bottom: screen.bottomMargin, left: screen.leftMargin, right: screen.rightMargin)
  }
  private func restore(_ state: TerminalHandoffState.Screen, into screen: inout TerminalScreen) {
    let lastRow = rowCount - 1, lastColumn = columns - 1
    func row(_ value: Int) -> Int { min(lastRow, max(0, value)) }
    func column(_ value: Int) -> Int { min(lastColumn, max(0, value)) }
    screen.cursorRow = row(state.cursorRow); screen.cursorColumn = column(state.cursorColumn)
    screen.pendingWrap = state.pendingWrap
    screen.savedRow = row(state.savedRow); screen.savedColumn = column(state.savedColumn)
    screen.savedPendingWrap = state.savedPendingWrap
    screen.savedRendition = SavedRendition(
      origin: state.savedOrigin, style: state.savedStyle.style, link: state.savedLink, linkID: state.savedLinkID,
      protected: state.savedProtected,
      charsetSpecial: state.savedCharsetSpecial.count == 2 ? state.savedCharsetSpecial : [false, false],
      charsetSlot: state.savedCharsetSlot == 1 ? 1 : 0)
    screen.keyboardFlags = state.keyboardFlags
    screen.keyboardStack = Array(state.keyboardStack.suffix(16))
    screen.cursorVisible = state.cursorVisible; screen.cursorShape = state.cursorShape
    if state.top < state.bottom, state.bottom <= lastRow, state.top >= 0 {
      screen.topMargin = state.top; screen.bottomMargin = state.bottom
    }
    if state.left < state.right, state.right <= lastColumn, state.left >= 0 {
      screen.leftMargin = state.left; screen.rightMargin = state.right
    }
  }
  package func captureHandoff() -> TerminalHandoff {
    var content = TerminalHandoffContent()
    content.paint(history: history, screen: primary.rows)
    if usingAlternate {
      content.paint(alternate: alternate.rows)
    }
    content.finish()
    var state = TerminalHandoffState()
    state.usingAlternate = usingAlternate
    state.primary = handoffScreen(primary)
    state.alternate = handoffScreen(alternate)
    state.pen = .init(attributes.style); state.penProtected = attributes.protected
    state.penLink = attributes.link; state.penLinkID = attributes.linkID
    state.charsetSpecial = charsetSpecial; state.charsetSlot = charsetSlot
    for entry in Self.handoffSwitches { state.modes[entry.name] = self[keyPath: entry.value] ? 1 : 0 }
    for entry in Self.handoffNumbers { state.modes[entry.name] = self[keyPath: entry.value] }
    state.savedPrivateModes = Dictionary(uniqueKeysWithValues: savedPrivateModes.map { (String($0.key), $0.value) })
    state.tabs = tabs; state.tabsCleared = tabsCleared
    state.title = title; state.iconTitle = iconTitle; state.directory = currentDirectory
    state.colors = palette.handoffCommands
    #if os(WASI)
    let encoded = Data()
    #else
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let encoded = (try? encoder.encode(state)) ?? Data()
    #endif
    return TerminalHandoff(columns: columns, rows: rowCount, content: content.bytes, state: encoded)
  }
  package func restoreHandoff(_ handoff: TerminalHandoff, now: UInt64) -> Bool {
    guard handoff.columns == columns, handoff.rows == rowCount else { return false }
    handoff.content.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
      guard let base = buffer.bindMemory(to: UInt8.self).baseAddress else { return }
      var offset = 0, stalled = 0
      while offset < buffer.count, stalled < 4 {
        let consumed = feed(base + offset, count: buffer.count - offset, now: now)
        offset += consumed
        stalled = consumed == 0 ? stalled + 1 : 0
      }
    }
    // Painting is this terminal's own text, and nothing in it asks a question.
    replies.removeAll(keepingCapacity: true)
    bells = 0
    defer { forgetLastPrinted(); changed(history: true) }
    guard let state = try? TerminalHandoffState.decode(handoff.state), state.version == 1 else {
      if usingAlternate { usingAlternate = false }
      return false
    }
    usingAlternate = state.usingAlternate
    var screen = primary; restore(state.primary, into: &screen); primary = screen
    screen = alternate; restore(state.alternate, into: &screen); alternate = screen
    attributes = TerminalDocument.PrintAttributes(style: state.pen.style, link: state.penLink,
      linkID: state.penLinkID, protected: state.penProtected)
    if state.charsetSpecial.count == 2 { charsetSpecial = state.charsetSpecial }
    charsetSlot = state.charsetSlot == 1 ? 1 : 0
    for entry in Self.handoffSwitches {
      if let value = state.modes[entry.name] { self[keyPath: entry.value] = value != 0 }
    }
    for entry in Self.handoffNumbers {
      if let value = state.modes[entry.name], entry.allowed.contains(value) { self[keyPath: entry.value] = value }
    }
    savedPrivateModes = Dictionary(uniqueKeysWithValues: state.savedPrivateModes.compactMap { key, value in
      Int(key).map { ($0, value) }
    })
    if state.tabs.count == columns { tabs = state.tabs; tabsCleared = state.tabsCleared }
    title = sanitizedTitle(state.title); iconTitle = sanitizedTitle(state.iconTitle)
    currentDirectory = state.directory
    for command in state.colors where command.count == 2 { palette.applyOSC(command: command[0], value: command[1]) }
    graphicsPaletteStale = true
    return true
  }
}
