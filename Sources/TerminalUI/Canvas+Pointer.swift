#if os(macOS)
import AppKit
import QuartzCore
import TerminalEngine
import TerminalHost

extension TerminalCanvasView {
  /// Rebuilds the view's tracking area for pointer motion, hover links, and cursor updates.
  public override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let area = NSTrackingArea(
      rect: .zero,
      options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self,
      userInfo: nil)
    addTrackingArea(area)
    tracking = area
  }
  /// Updates Command-hover link previews and reports mouse motion when mode 1003 is active.
  public override func mouseMoved(with event: NSEvent) {
    updateLinkHover(locationInWindow: event.locationInWindow, modifiers: event.modifierFlags)
    if !event.modifierFlags.contains(.command), snapshot?.modes.mouse == 1003 {
      _ = reportMouse(event, button: 35, release: false)
    }
  }
  /// Updates Command-hover link state when the pointer enters the view.
  public override func mouseEntered(with event: NSEvent) {
    updateLinkHover(locationInWindow: event.locationInWindow, modifiers: event.modifierFlags)
  }
  /// Clears active link hover and preview when the pointer exits the view.
  public override func mouseExited(with event: NSEvent) {
    if hoveredLink != nil {
      setHoveredLink(nil)
      updateLinkTargetPreview()
    }
  }
  /// False where an ancestor takes the press instead, such as the grab area
  /// of a split divider that reaches into this view. The cursor there is the
  /// ancestor's to choose.
  private func ownsPointer(locationInWindow: NSPoint) -> Bool {
    guard let window, let root = window.contentView?.superview ?? window.contentView else { return false }
    let point = root.superview.map { $0.convert(locationInWindow, from: nil) } ?? locationInWindow
    guard let hit = root.hitTest(point) else { return false }
    return hit === self || hit.isDescendant(of: self)
  }
  /// Applies the active OSC 22 cursor or pointing-hand cursor over hovered links.
  public override func cursorUpdate(with event: NSEvent) {
    guard ownsPointer(locationInWindow: event.locationInWindow) else { return }
    // Cursor invalidation must not turn into a synthetic pointer/key transition.
    // Mouse, modifier and snapshot events maintain the current hover target.
    (hoveredLink == nil ? textPointer : NSCursor.pointingHand).set()
  }
  /// Registers the default terminal text cursor over the view bounds.
  public override func resetCursorRects() { addCursorRect(bounds, cursor: textPointer) }

  /// The pointer over the text: the shape the program set with OSC 22, or
  /// the I-beam. A link under the pointer takes the pointing hand instead.
  var textPointer: NSCursor { snapshot?.modes.pointer_shape.flatMap(Self.cursor(forPointerShape:)) ?? .iBeam }

  /// The OSC 22 (CSS) pointer shapes this view shows: those with a macOS
  /// cursor, as `cursor(forPointerShape:)` maps them.
  static var pointerShapes: Set<String> {
    var shapes: Set<String> = [
      "default", "text", "vertical-text", "pointer", "crosshair", "grab", "grabbing", "not-allowed", "no-drop",
      "copy", "alias", "ew-resize", "e-resize", "w-resize", "ns-resize", "n-resize", "s-resize",
    ]
    if #available(macOS 15, *) {
      shapes.formUnion(["zoom-in", "zoom-out", "nw-resize", "ne-resize", "sw-resize", "se-resize", "nwse-resize", "nesw-resize"])
    }
    return shapes
  }

  /// The macOS cursor for an OSC 22 (CSS) pointer shape name.
  static func cursor(forPointerShape name: String) -> NSCursor? {
    switch name {
    case "default": return .arrow
    case "text": return .iBeam
    case "vertical-text": return .iBeamCursorForVerticalLayout
    case "pointer": return .pointingHand
    case "crosshair": return .crosshair
    case "grab": return .openHand
    case "grabbing": return .closedHand
    case "not-allowed", "no-drop": return .operationNotAllowed
    case "copy": return .dragCopy
    case "alias": return .dragLink
    case "ew-resize": return .resizeLeftRight
    case "e-resize": return .resizeRight
    case "w-resize": return .resizeLeft
    case "ns-resize": return .resizeUpDown
    case "n-resize": return .resizeUp
    case "s-resize": return .resizeDown
    default: break
    }
    guard #available(macOS 15, *) else { return nil }
    switch name {
    case "zoom-in": return .zoomIn
    case "zoom-out": return .zoomOut
    case "nw-resize": return .frameResize(position: .topLeft, directions: .outward)
    case "ne-resize": return .frameResize(position: .topRight, directions: .outward)
    case "sw-resize": return .frameResize(position: .bottomLeft, directions: .outward)
    case "se-resize": return .frameResize(position: .bottomRight, directions: .outward)
    case "nwse-resize": return .frameResize(position: .topLeft, directions: .all)
    case "nesw-resize": return .frameResize(position: .topRight, directions: .all)
    default: return nil
    }
  }

  /// Shows a pointer shape the program changed, if the pointer is over this pane.
  func pointerShapeChanged() {
    window?.invalidateCursorRects(for: self)
    guard let window, window.isKeyWindow, hoveredLink == nil else { return }
    let location = window.mouseLocationOutsideOfEventStream
    if bounds.contains(convert(location, from: nil)), ownsPointer(locationInWindow: location) { textPointer.set() }
  }

  private func linkOccurrence(locationInWindow: NSPoint) -> VisibleLinkProjection.Occurrence? {
    guard let snapshot, snapshot.cols > 0, !snapshot.rows.isEmpty else { return nil }
    let point = convert(locationInWindow, from: nil)
    let geometry = presentationGeometry
    let viewportY = point.y * scale - geometry.inset
    guard viewportY >= 0,
      viewportY < CGFloat(snapshot.rows.count) * geometry.cellHeight + CGFloat(presentationOverscanPixels)
    else { return nil }
    let column = geometry.column(at: point.x * scale)
    let row = geometry.row(at: point.y * scale)
    guard column >= 0, column < snapshot.cols,
      row >= 0, row < (presentationSnapshot?.rows.count ?? snapshot.rows.count) else { return nil }
    return accessible?.occurrence(atGrid: row * snapshot.cols + column)
  }
  /// The only UI boundary that opens links. Session first validates the
  /// immutable presentation proof on its owner queue; this view never
  /// reinterprets grid cells, labels, or a newer snapshot.
  func activateLink(_ activation: VisibleLinkProjection.Activation) -> Bool {
    let admitted = session.activateLink(activation) { [weak self] result in
      switch result {
      case .success(let target):
        self?.open(target)
      case .failure(let failure):
        self?.showSelectionNotice(failure)
      }
    }
    if !admitted { showSelectionNotice(.busy) }
    return admitted
  }
  func setHoveredLink(_ value: VisibleLinkProjection.Occurrence?) {
    let previousTarget = hoveredLink?.target
    if hoveredLink != value {
      hoveredLink = value
      redraw()
    }
    if previousTarget != value?.target {
      onHoverLink?(value?.target)
    }
  }
  func updateLinkHoverForCurrentPointer(modifiers: NSEvent.ModifierFlags) {
    guard let window else {
      setHoveredLink(nil)
      updateLinkTargetPreview()
      return
    }
    updateLinkHover(locationInWindow: window.mouseLocationOutsideOfEventStream, modifiers: modifiers)
  }
  func updateLinkHover(locationInWindow: NSPoint, modifiers: NSEvent.ModifierFlags) {
    let point = convert(locationInWindow, from: nil)
    let active = window?.isKeyWindow == true && bounds.contains(point)
      && ownsPointer(locationInWindow: locationInWindow)
    let value = active && modifiers.contains(.command)
      ? linkOccurrence(locationInWindow: locationInWindow) : nil
    setHoveredLink(value)
    updateLinkTargetPreview(pointer: point)
    if active { (value == nil ? textPointer : NSCursor.pointingHand).set() }
  }
  func updateLinkTargetPreview(pointer: NSPoint? = nil) {
    guard showsLinkTargetPreview, let target = hoveredLink?.target else {
      linkTargetPreview?.removeFromSuperview()
      linkTargetPreview = nil
      return
    }
    let preview = linkTargetPreview ?? LinkTargetPreview(frame: .zero)
    if linkTargetPreview == nil {
      linkTargetPreview = preview
      addSubview(preview)
    }
    preview.show(target, colors: TerminalChromeColors(configuration.session.colors))
    let location = pointer ?? window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) } ?? .zero
    preview.position(in: bounds, pointer: location)
  }

  private func cellIndex(_ event: NSEvent) -> Int {
    guard let value = snapshot else { return 0 }
    let p = convert(event.locationInWindow, from: nil)
    let geometry = presentationGeometry
    let row = max(0, min(value.rows.count - 1, geometry.row(at: p.y * scale)))
    let col = max(0, min(value.cols - 1, geometry.column(at: p.x * scale)))
    return row * value.cols + col
  }
  private func selectionHit(_ event: NSEvent) -> TerminalSelectionHit? {
    guard let value = presentationSnapshot, value.cols > 0, !value.rows.isEmpty else { return nil }
    let point = convert(event.locationInWindow, from: nil)
    let geometry = presentationGeometry
    let row = max(0, min(value.rows.count - 1, geometry.row(at: point.y * scale)))
    let boundary = max(0, min(value.cols, geometry.column(at: point.x * scale)))
    return value.selectionHit(row: row, boundary: boundary)
  }
  /// Handles left-click focus, Command-click link activation, mouse reporting, and selection start.
  public override func mouseDown(with event: NSEvent) {
    compositionMousePress = false
    localLinkPress = false
    dragging = false
    window?.makeFirstResponder(self)
    activatingPress = activatingClick == event.eventNumber
    activatingClick = nil
    // Neither select nor report the activating click to the terminal program.
    if activatingPress { return }
    if hasMarkedText() {
      // The input source gets first refusal for clause/caret clicks.
      if inputContext?.handleEvent(event) == true { compositionMousePress = true; return }
      cancelComposition()
    }
    if event.clickCount == 1, event.modifierFlags.contains(.command),
      let occurrence = linkOccurrence(locationInWindow: event.locationInWindow) {
      // Resolve against the displayed generation at the user gesture; a
      // previously hovered or cached target never drives activation.
      dragging = false
      localLinkPress = true
      guard let activation = occurrence.activation else {
        showSelectionNotice(.staleTarget)
        return
      }
      _ = activateLink(activation)
      return
    }
    if reportMouse(event, button: 0, release: false) { return }
    guard let hit = selectionHit(event) else { return }
    let granularity: TerminalSelectionGranularity = event.modifierFlags.contains(.option)
      ? .rectangular : event.clickCount >= 3 ? .line : event.clickCount == 2 ? .word : .character
    dragging = requestSelection(.begin(hit, granularity: granularity))
  }
  /// Extends active text selection or reports mouse drag events to the terminal program.
  public override func mouseDragged(with event: NSEvent) {
    if compositionMousePress { _ = inputContext?.handleEvent(event); return }
    if localLinkPress || activatingPress { return }
    if protocolDrag.gesture(event) { return }
    if dragging {
      if let hit = selectionHit(event) { requestSelection(.extend(hit)) }
    } else { _ = reportMouse(event, button: 32, release: false) }
  }
  /// Commits an active selection drag or reports left-button release to the terminal program.
  public override func mouseUp(with event: NSEvent) {
    protocolDrag.endGesture()
    if compositionMousePress {
      compositionMousePress = false
      _ = inputContext?.handleEvent(event)
      return
    }
    if activatingPress { activatingPress = false; return }
    if localLinkPress { localLinkPress = false; return }
    if dragging {
      dragging = false
      requestSelection(.commit)
    } else { _ = reportMouse(event, button: 0, release: true) }
  }
  /// The context menu as the host has left it.
  func contextMenu() -> NSMenu {
    let menu = NSMenu()
    menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
    menu.addItem(withTitle: "Paste", action: #selector(paste(_:)), keyEquivalent: "")
    menu.addItem(.separator())
    menu.addItem(withTitle: "Previous Command", action: #selector(previousCommand(_:)), keyEquivalent: "")
    menu.addItem(withTitle: "Next Command", action: #selector(nextCommand(_:)), keyEquivalent: "")
    onContextMenu?(menu)
    return menu
  }
  /// Scrolls the viewport to the previous retained OSC 133 command boundary.
  @objc public func previousCommand(_ sender: Any?) { session.navigateCommand(older: true) }
  /// Scrolls the viewport to the next retained OSC 133 command boundary or live output.
  @objc public func nextCommand(_ sender: Any?) { session.navigateCommand(older: false) }
  /// Hands a validated link to the host, or opens it. Returns whether the
  /// view opened it itself.
  @discardableResult func open(_ target: URL) -> Bool {
    if onOpenLink?(target) == true { return false }
    NSWorkspace.shared.open(target)
    return true
  }
  /// Reports right-click to mouse-tracking programs or displays the terminal context menu.
  public override func rightMouseDown(with event: NSEvent) {
    if !reportMouse(event, button: 2, release: false) {
      NSMenu.popUpContextMenu(contextMenu(), with: event, for: self)
    }
  }
  /// Reports right mouse button release when terminal mouse reporting is enabled.
  public override func rightMouseUp(with event: NSEvent) {
    _ = reportMouse(event, button: 2, release: true)
  }
  /// Reports right mouse drag motion when terminal mouse reporting is enabled.
  public override func rightMouseDragged(with event: NSEvent) {
    _ = reportMouse(event, button: 34, release: false)
  }
  /// Reports middle mouse button press when terminal mouse reporting is enabled.
  public override func otherMouseDown(with event: NSEvent) {
    if event.buttonNumber == 2 { _ = reportMouse(event, button: 1, release: false) }
  }
  /// Reports middle mouse button release when terminal mouse reporting is enabled.
  public override func otherMouseUp(with event: NSEvent) {
    if event.buttonNumber == 2 { _ = reportMouse(event, button: 1, release: true) }
  }
  /// Reports middle mouse drag motion when terminal mouse reporting is enabled.
  public override func otherMouseDragged(with event: NSEvent) {
    if event.buttonNumber == 2 { _ = reportMouse(event, button: 33, release: false) }
  }
  private func reportMouse(_ event: NSEvent, button: Int, release: Bool) -> Bool {
    guard let value = snapshot, value.modes.mouse != 0, !event.modifierFlags.contains(.shift) else {
      return false
    }
    let index = cellIndex(event)
    let x = index % value.cols + 1
    let y = index / value.cols + 1
    if button & 32 != 0 && value.modes.mouse < 1002 { return true }
    if release && value.modes.mouse == 9 { return true }
    let modifier =
      (event.modifierFlags.contains(.option) ? 8 : 0)
      + (event.modifierFlags.contains(.control) ? 16 : 0)
    let point = convert(event.locationInWindow, from: nil)
    let pixels = NativeMouseCoordinates.position(point, scale: scale, inset: insetPixels,
      width: value.cols * cellWidth, height: value.rows.count * cellHeight,
      yOffset: presentationOffsetPixels)
    let encoding = value.modes.mouse_encoding ?? (value.modes.sgr_mouse ? 1006 : 0)
    session.rawInput(TerminalMouseEncoder.encode(button: button, release: release, modifiers: modifier,
      column: x, row: y, pixelX: pixels.x, pixelY: pixels.y, encoding: encoding, x10: value.modes.mouse == 9))
    return true
  }
  /// Scrolls terminal history smoothly or forwards wheel ticks when mouse reporting is active.
  public override func scrollWheel(with event: NSEvent) {
    guard let value = snapshot else { return }
    if event.hasPreciseScrollingDeltas, !value.alternate, value.rows.count < 4096,
      value.modes.mouse == 0 || event.modifierFlags.contains(.shift) {
      let before = viewportPresentation.position
      let lines = viewportPresentation.scroll(delta: event.scrollingDeltaY,
        lineHeight: CGFloat(cellHeight) / scale, maximum: value.history_rows)
      if lines != 0 {
        viewportPresentation.awaitScroll(now: CACurrentMediaTime())
        session.scroll(lines)
      } else if viewportPresentation.position != before {
        // A scroll held at either end changes nothing to present.
        accessibleCache = nil
        updateLinkHoverForCurrentPointer(modifiers: event.modifierFlags)
        redraw()
      }
      return
    }
    // Line scrolling drops a fractional position; without one there is nothing to redo.
    if viewportPresentation.fraction != 0 || viewportPresentation.pending != nil {
      viewportPresentation.reset(offset: value.scroll_offset)
      accessibleCache = nil
      redraw()
    }
    let lines = scrollAccumulator.lines(for: event, lineHeight: CGFloat(cellHeight) / scale)
    guard lines != 0 else { return }
    if value.modes.mouse != 0 && !event.modifierFlags.contains(.shift) {
      for _ in 0..<abs(lines) {
        _ = reportMouse(event, button: lines > 0 ? 64 : 65, release: false)
      }
    } else {
      session.scroll(lines)
    }
  }
  /// Whether text is selected.
}
#endif
