#if os(macOS)
import AppKit
import QuartzCore
import TerminalEngine
import TerminalHost

extension TerminalCanvasView {
  func accessibilityChanged(value: Bool = false, selection: Bool = false) {
    accessibilityValueChanged = accessibilityValueChanged || value
    accessibilitySelectionChanged = accessibilitySelectionChanged || selection
    guard !accessibilityNotificationScheduled else { return }
    accessibilityNotificationScheduled = true
    // Keep the latest projection immediately readable while coalescing noisy
    // output notifications. The trailing wake also announces the final frame.
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
      guard let self else { return }
      accessibilityNotificationScheduled = false
      let valueChanged = accessibilityValueChanged
      let selectionChanged = accessibilitySelectionChanged
      accessibilityValueChanged = false
      accessibilitySelectionChanged = false
      if valueChanged { NSAccessibility.post(element: self, notification: .valueChanged) }
      if selectionChanged {
        NSAccessibility.post(element: self, notification: .selectedTextChanged)
      }
    }
  }
  /// Returns the projected visible terminal text for VoiceOver and accessibility clients.
  public override func accessibilityValue() -> Any? { accessible?.text ?? "" }
  /// Returns the UTF-16 character length of the accessible viewport text.
  public override func accessibilityNumberOfCharacters() -> Int { accessible?.length ?? 0 }
  /// Returns the full accessible character range currently visible in the viewport.
  public override func accessibilityVisibleCharacterRange() -> NSRange {
    NSRange(location: 0, length: accessible?.length ?? 0)
  }
  /// Returns the selected text range or current cursor caret range in accessible coordinates.
  public override func accessibilitySelectedTextRange() -> NSRange {
    guard let accessible else { return NSRange(location: 0, length: 0) }
    let ranges = accessible.selectedRanges()
    if ranges.count == 1 { return ranges[0] }
    if ranges.count > 1 { return NSRange(location: NSNotFound, length: 0) }
    if snapshot?.selection.phase == .committed || snapshot?.following_tail == false {
      return NSRange(location: NSNotFound, length: 0)
    }
    let caret = (snapshot?.cursor.row ?? 0) * accessible.columns + (snapshot?.cursor.col ?? 0)
    return accessible.textRange(gridStart: caret, gridEnd: caret)
  }
  /// Returns all selected accessible character ranges, or the caret range if none are selected.
  public override func accessibilitySelectedTextRanges() -> [NSValue]? {
    guard let accessible else { return [] }
    let ranges = accessible.selectedRanges()
    if !ranges.isEmpty { return ranges.map { NSValue(range: $0) } }
    let caret = accessibilitySelectedTextRange()
    return caret.location == NSNotFound ? [] : [NSValue(range: caret)]
  }
  /// Updates the terminal selection to match an accessible character range.
  public override func setAccessibilitySelectedTextRange(_ range: NSRange) {
    setAccessibilitySelectedTextRanges([NSValue(range: range)])
  }
  /// Updates the terminal selection from one or more accessible character ranges.
  public override func setAccessibilitySelectedTextRanges(_ ranges: [NSValue]?) {
    let ranges = ranges?.map(\.rangeValue) ?? []
    if ranges.isEmpty || ranges.allSatisfy({ $0.length == 0 }) {
      requestSelection(.clear)
      return
    }
    guard let range = accessible?.presentedRange(for: ranges) else { return }
    requestSelection(.range(start: range.start, end: range.end, mode: range.mode))
  }
  /// Returns the currently selected text projected into accessible viewport coordinates.
  public override func accessibilitySelectedText() -> String? {
    accessible?.selectedText()
  }
  /// Returns the accessible substring for `range`.
  public override func accessibilityString(for range: NSRange) -> String? { accessible?.string(in: range) }
  /// Returns accessible child elements including visible links, selection notice, link preview, and history page.
  public override func accessibilityChildren() -> [Any]? {
    var children: [Any] = accessible?.linkElements(parent: self, activate: { [weak self] activation in
      self?.activateLink(activation) ?? false
    }) ?? []
    if let selectionNotice { children.append(selectionNotice) }
    if let linkTargetPreview { children.append(linkTargetPreview) }
    if let accessibleHistory { children.append(accessibleHistory) }
    return children
  }
  /// Exposes custom VoiceOver actions such as reading bounded output history.
  public override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
    [NSAccessibilityCustomAction(name: "Read output history", handler: { [weak self] in
      self?.readAccessibleHistory(.latest) ?? false
    })]
  }
  @discardableResult private func readAccessibleHistory(_ request: TerminalHistoryPageRequest) -> Bool {
    session.accessibilityHistory(request) { [weak self] page in
      guard let self else { return }
      guard let page else {
        NSAccessibility.post(element: self, notification: .announcementRequested,
          userInfo: [.announcement: "History position expired. Read output history again.",
                     .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        return
      }
      if let history = accessibleHistory { history.update(page) }
      else {
        accessibleHistory = AccessibleHistory(page: page, parent: self, navigate: { [weak self] request in
          self?.readAccessibleHistory(request) ?? false
        })
      }
      NSAccessibility.post(element: self, notification: .layoutChanged)
      if let history = accessibleHistory { NSAccessibility.post(element: history, notification: .valueChanged) }
      NSAccessibility.post(element: self, notification: .announcementRequested,
        userInfo: [.announcement: "Output history ready, \(page.rows.count) rows. Navigate to Terminal output history.",
                   .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
  }
  /// Returns an attributed string describing styled text and hyperlinks within `range`.
  public override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
    accessible?.attributedString(in: range, fontSize: fontPoints, fontFamily: configuration.fontFamily, parent: self, activate: { [weak self] activation in
      self?.activateLink(activation) ?? false
    })
  }
  /// Returns the contiguous style run range containing character `index`.
  public override func accessibilityStyleRange(for index: Int) -> NSRange {
    accessible?.styleRange(for: index) ?? NSRange(location: NSNotFound, length: 0)
  }
  /// Returns the character range representing the cell/grapheme at `index`.
  public override func accessibilityRange(for index: Int) -> NSRange {
    accessible?.range(for: index) ?? NSRange(location: NSNotFound, length: 0)
  }
  /// Returns the accessible character range spanning zero-based `line`.
  public override func accessibilityRange(forLine line: Int) -> NSRange {
    accessible?.range(forLine: line) ?? NSRange(location: NSNotFound, length: 0)
  }
  /// Returns the zero-based line index containing accessible character `index`.
  public override func accessibilityLine(for index: Int) -> Int { accessible?.line(for: index) ?? -1 }
  /// Returns the zero-based line index of the accessible insertion point.
  public override func accessibilityInsertionPointLineNumber() -> Int {
    accessibilityLine(for: accessibilitySelectedTextRange().location)
  }
  /// Returns the accessible character range located at screen coordinate `point`.
  public override func accessibilityRange(for point: NSPoint) -> NSRange {
    guard let window, let accessible else { return NSRange(location: NSNotFound, length: 0) }
    let local = convert(
      window.convertFromScreen(NSRect(origin: point, size: .zero)).origin, from: nil)
    guard bounds.contains(local) else { return NSRange(location: NSNotFound, length: 0) }
    let geometry = presentationGeometry
    let row = geometry.row(at: local.y * scale)
    guard row >= 0, row < (presentationSnapshot?.rows.count ?? 0) else {
      return NSRange(location: NSNotFound, length: 0)
    }
    let col = max(0, min(accessible.columns - 1, geometry.column(at: local.x * scale)))
    let index = row * accessible.columns + col
    let offset = accessible.textRange(gridStart: index, gridEnd: index).location
    return accessible.range(for: offset)
  }
  /// Returns the bounding screen rectangle covering accessible character `range`.
  public override func accessibilityFrame(for range: NSRange) -> NSRect {
    guard let window, let accessible else { return .zero }
    var frame = NSRect.null
    for span in accessible.spans(for: range) {
      let width = range.length == 0 ? 1 : max(1, span.cells * cellWidth)
      let pixels = presentationGeometry.rect(row: span.row, column: min(accessible.columns, span.column))
      let rect = NSRect(x: pixels.minX / scale, y: pixels.minY / scale,
        width: CGFloat(width) / scale, height: pixels.height / scale)
      frame = frame.union(rect)
    }
    guard !frame.isNull else { return .zero }
    frame = frame.intersection(bounds)
    guard !frame.isNull else { return .zero }
    return window.convertToScreen(convert(frame, to: nil))
  }
  /// Disallows direct accessible text mutation since terminal output is program-owned.
  public override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
    if selector == NSSelectorFromString("setAccessibilityValue:")
      || selector == NSSelectorFromString("setAccessibilitySelectedText:")
    {
      return false
    }
    return super.isAccessibilitySelectorAllowed(selector)
  }
}
#endif
