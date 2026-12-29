#if os(macOS)
import AppKit
import QuartzCore
import TerminalEngine
import TerminalHost

extension TerminalCanvasView {
  private func physicalEvent(_ mapped: NativeKeyMap.KeyEvent, event: UInt32) -> TerminalKeyEvent {
    TerminalKeyEvent(
      text: mapped.text, logical: mapped.logical, shifted: mapped.shifted,
      baseLayout: mapped.baseLayout, legacyText: mapped.legacyText, key: mapped.key,
      modifiers: mapped.modifiers, event: event)
  }
  @discardableResult private func sendKey(_ mapped: NativeKeyMap.KeyEvent, event: UInt32) -> Bool {
    let input = physicalEvent(mapped, event: event)
    return session.input(input)
  }
  // Scripted text is a committed text operation, not a synthetic key event.
  // Composition remains attached to the original pane. Session owns selection
  // transitions for accepted semantic input.
  @discardableResult package func submitAutomationText(_ text: String) -> Bool {
    let accepted = send(text)
    if accepted { cancelComposition() }
    return accepted
  }
  func modifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
    NativeKeyMap.modifiers(flags)
  }
  /// Handles hardware key presses, routing through IME composition or terminal key encoding.
  public override func keyDown(with event: NSEvent) {
    originatingKey = event
    defer { originatingKey = nil }
    if hasMarkedText() {
      interpretKeyEvents([event])
      return
    }
    switch NativeKeyMap.route(event, optionSendsEscape: NativeKeyMap.optionSendsEscape(event.modifierFlags, configuration: configuration)) {
    case .shortcut(let text):
      _ = session.shortcut(text)
    case .encoded(let mapped):
      if sendKey(mapped, event: event.isARepeat ? 1 : 0) {
        terminalKeys[event.keyCode] = DeliveredKey(
          key: mapped.key, text: mapped.text, logical: mapped.logical, shifted: mapped.shifted,
          baseLayout: mapped.baseLayout, legacyText: mapped.legacyText, consumedModifiers: 0)
      }
    case .inputMethod:
      interpretKeyEvents([event])
    }
  }
  /// ⌘Z, ⇧⌘Z and ⌘X belong to the Edit menu's text items, which would take
  /// them even while disabled. Typed into the terminal they go to its program.
  public override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard window?.firstResponder === self else {
      return super.performKeyEquivalent(with: event)
    }
    let handle = shouldHandleKeyEquivalent?(event) ?? TerminalEditMenu.isTextOnlyKey(event)
    if handle {
      keyDown(with: event)
      return true
    }
    return super.performKeyEquivalent(with: event)
  }
  /// Reports hardware key releases for programs using Kitty keyboard event reporting.
  public override func keyUp(with event: NSEvent) {
    guard let delivered = terminalKeys.removeValue(forKey: event.keyCode) else { return }
    session.input(TerminalKeyEvent(
      text: delivered.text, logical: delivered.logical, shifted: delivered.shifted,
      baseLayout: delivered.baseLayout, legacyText: delivered.legacyText, key: delivered.key,
      modifiers: modifiers(event.modifierFlags) & ~delivered.consumedModifiers, event: 2))
  }
  /// Updates Command-hover link preview and reports modifier transitions for Kitty keyboard protocol.
  public override func flagsChanged(with event: NSEvent) {
    updateLinkHoverForCurrentPointer(modifiers: event.modifierFlags)
    guard let modifier = NativeKeyMap.modifierEvent(event) else { return }
    guard let resolved = modifierState.resolve(modifier) else { return }
    _ = sendKey(resolved.event, event: resolved.release ? 2 : 0)
  }
  func releaseOwnedKeys() {
    let flags = modifiers(NSEvent.modifierFlags)
    for delivered in terminalKeys.values {
      session.input(TerminalKeyEvent(
        text: delivered.text, logical: delivered.logical, shifted: delivered.shifted,
        baseLayout: delivered.baseLayout, legacyText: delivered.legacyText, key: delivered.key,
        modifiers: flags & ~delivered.consumedModifiers, event: 2))
    }
    terminalKeys.removeAll()
    for release in modifierState.releaseAll(modifiers: flags) {
      session.input(TerminalKeyEvent(
        text: "", logical: "", shifted: "", baseLayout: "", legacyText: "", key: release.key,
        modifiers: release.modifiers, event: 2))
    }
  }
  /// Commits composed or typed text from AppKit's input manager to the terminal session.
  public func insertText(_ string: Any, replacementRange: NSRange) {
    guard !cancellingComposition else { return }
    let inserted = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
    guard let text = composition.committing(inserted, replacement: replacementRange) else { return }
    let composing = hasMarkedText()
    composition.clear()
    if !composing, text.unicodeScalars.count == 1, let event = originatingKey {
      let consumed: UInt32 =
        !NativeKeyMap.optionSendsEscape(event.modifierFlags, configuration: configuration) && event.modifierFlags.contains(.option)
        ? 2 : 0
      let mods = modifiers(event.modifierFlags) & ~consumed
      let mapped = NativeKeyMap.textEvent(event, text: text, modifiers: mods)
      if sendKey(mapped, event: event.isARepeat ? 1 : 0) {
        terminalKeys[event.keyCode] = DeliveredKey(
          key: mapped.key, text: mapped.text, logical: mapped.logical, shifted: mapped.shifted,
          baseLayout: mapped.baseLayout, legacyText: mapped.legacyText, consumedModifiers: consumed)
      }
    } else {
      send(text)
    }
    if composing { inputContext?.invalidateCharacterCoordinates() }
  }
  /// Updates in-progress IME preedit marked text displayed at the terminal cursor.
  public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
    guard !cancellingComposition else { return }
    let text = (string as? NSAttributedString) ?? NSAttributedString(string: (string as? String) ?? "")
    guard composition.update(text, selection: selectedRange, replacement: replacementRange) else { return }
    inputContext?.invalidateCharacterCoordinates()
    redraw()
  }
  /// Finalizes and commits any active IME marked text to the terminal session.
  public func unmarkText() {
    let text = composition.text.string
    composition.clear()
    if !cancellingComposition && !text.isEmpty { send(text) }
    redraw()
  }
  func cancelComposition() {
    guard !cancellingComposition else { return }
    cancellingComposition = true
    composition.clear()
    inputContext?.discardMarkedText()
    cancellingComposition = false
    inputContext?.invalidateCharacterCoordinates()
    redraw()
  }
  var preeditPresentation: PreeditPresentation? {
    guard hasMarkedText(), let snapshot else { return nil }
    if let cache = preeditCache, cache.revision == composition.revision,
      cache.columns == snapshot.cols, cache.rows == snapshot.rows.count,
      cache.row == snapshot.cursor.row, cache.column == snapshot.cursor.col { return cache.value }
    let value = PreeditPresentation(text: composition.text, selection: composition.selection,
      columns: snapshot.cols, rows: snapshot.rows.count,
      cursorRow: snapshot.cursor.row, cursorColumn: snapshot.cursor.col)
    preeditCache = (composition.revision, snapshot.cols, snapshot.rows.count,
      snapshot.cursor.row, snapshot.cursor.col, value)
    return value
  }
  /// Returns whether an IME composition preedit session is currently active.
  public func hasMarkedText() -> Bool { composition.hasText }
  /// Returns the character range of active IME marked text, or `NSNotFound` when inactive.
  public func markedRange() -> NSRange {
    hasMarkedText()
      ? NSRange(location: 0, length: composition.text.length) : NSRange(location: NSNotFound, length: 0)
  }
  /// Returns the selected range within active IME marked text.
  public func selectedRange() -> NSRange { composition.selection }
  /// Returns the attributed string keys supported for IME preedit styling.
  public func validAttributesForMarkedText() -> [NSAttributedString.Key] {
    [.underlineStyle, .markedClauseSegment]
  }
  /// Returns the attributed substring of active IME marked text for `range`.
  public func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?)
    -> NSAttributedString?
  {
    actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
    guard hasMarkedText(), range.location != NSNotFound, range.location >= 0,
      range.length >= 0, range.location <= composition.text.length else { return nil }
    let r = NSRange(location: range.location, length: min(range.length, composition.text.length - range.location))
    actualRange?.pointee = r
    return composition.text.attributedSubstring(from: r)
  }
  /// Returns the character index within active IME preedit text at screen `point`.
  public func characterIndex(for point: NSPoint) -> Int {
    guard let window, let preedit = preeditPresentation else { return NSNotFound }
    let local = convert(window.convertFromScreen(NSRect(origin: point, size: .zero)).origin, from: nil)
    guard bounds.contains(local) else { return NSNotFound }
    let row = presentationGeometry.row(at: local.y * scale)
    return preedit.characterIndex(row: row,
      column: Double((local.x * scale - CGFloat(insetPixels)) / CGFloat(cellWidth)))
  }
  /// Returns the screen rectangle for placing IME candidate windows beside the cursor or preedit range.
  public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
    actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
    let cursor = snapshot?.cursor
    let segment = preeditPresentation?.firstSegment(for: range)
    guard !hasMarkedText() || segment != nil else { return .zero }
    guard hasMarkedText() || range == NSRange(location: 0, length: 0) else { return .zero }
    actualRange?.pointee = segment?.range ?? NSRange(location: 0, length: 0)
    let pixels = presentationGeometry.rect(row: segment?.row ?? cursor?.row ?? 0,
      column: segment?.column ?? cursor?.col ?? 0, cells: max(1, segment?.cells ?? 1))
    let rect = NSRect(x: pixels.minX / scale, y: pixels.minY / scale,
      width: pixels.width / scale, height: pixels.height / scale)
    return window?.convertToScreen(convert(rect, to: nil)) ?? .zero
  }
  /// Translates AppKit standard editing commands (Return, Tab, Backspace, arrows, Escape) into terminal keys.
  public override func doCommand(by selector: Selector) {
    switch NSStringFromSelector(selector) {
    case "insertNewline:": send(key: 22)
    case "insertTab:": send(key: 21)
    case "deleteBackward:": send(key: 20)
    case "moveLeft:": send(key: 13)
    case "moveRight:": send(key: 12)
    case "moveUp:": send(key: 10)
    case "moveDown:": send(key: 11)
    case "cancelOperation:":
      cancelComposition()
      send(key: 23)
    default: break
    }
  }
}
#endif
