import AppKit
import TerminalUI

/// A press that becomes a pane move once the pointer has travelled far
/// enough. The pane's grab handle and its header both feed one of these, so
/// a plain click on either stays a click.
struct PaneGrabGesture {
  static let threshold: CGFloat = 4
  private var origin: NSPoint?
  private(set) var isMoving = false

  enum Step { case none, began, moved }

  mutating func press(at point: NSPoint) {
    origin = point
    isMoving = false
  }
  mutating func drag(to point: NSPoint) -> Step {
    guard let origin else { return .none }
    if isMoving { return .moved }
    guard hypot(point.x - origin.x, point.y - origin.y) >= Self.threshold else { return .none }
    isMoving = true
    return .began
  }
  /// True when the press had become a move.
  mutating func release() -> Bool {
    defer {
      origin = nil
      isMoving = false
    }
    return isMoving
  }
}

/// What a pane reports while it is being dragged. Points are in window
/// coordinates.
struct PaneMoveCallbacks {
  var began: (() -> Void)?
  var moved: ((NSPoint) -> Void)?
  var ended: ((NSPoint) -> Void)?
  /// A press on the grip that was released without moving.
  var released: (() -> Void)?
}

/// The pill at the top of a pane that starts a move. It is larger than the
/// pill it draws, so that it is easy to hit.
final class PaneGrabHandle: NSView {
  static let size = NSSize(width: 56, height: 16)
  private static let pill = NSSize(width: 36, height: 5)
  private var gesture = PaneGrabGesture()
  var callbacks = PaneMoveCallbacks()
  /// True from a press on the handle until its release.
  private(set) var isPressed = false

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    isHidden = true
    setAccessibilityElement(true)
    setAccessibilityRole(.handle)
    setAccessibilityLabel("Move Pane")
    setAccessibilityIdentifier("no.helgesverre.terminal.pane.grab-handle")
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) unsupported") }

  override func draw(_ dirtyRect: NSRect) {
    // A dark plate keeps the pill legible over a row of terminal text.
    let plate = bounds.insetBy(dx: 4, dy: 1)
    TerminalTheme.color(TerminalTheme.raised).withAlphaComponent(0.92).setFill()
    NSBezierPath(roundedRect: plate, xRadius: plate.height / 2, yRadius: plate.height / 2).fill()
    let pill = NSRect(
      x: (bounds.width - Self.pill.width) / 2,
      y: (bounds.height - Self.pill.height) / 2,
      width: Self.pill.width,
      height: Self.pill.height
    )
    TerminalTheme.color(TerminalTheme.secondary).setFill()
    NSBezierPath(roundedRect: pill, xRadius: Self.pill.height / 2, yRadius: Self.pill.height / 2)
      .fill()
  }

  override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
  /// A press on an unfocused window's handle starts the move at once.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func mouseDown(with event: NSEvent) {
    isPressed = true
    gesture.press(at: event.locationInWindow)
  }
  override func mouseDragged(with event: NSEvent) {
    switch gesture.drag(to: event.locationInWindow) {
    case .none: return
    case .began: callbacks.began?()
    case .moved: break
    }
    callbacks.moved?(event.locationInWindow)
  }
  override func mouseUp(with event: NSEvent) {
    isPressed = false
    // A press that never became a move still ends here, so that the pane
    // can put the handle away.
    let moved = gesture.release()
    if moved { callbacks.ended?(event.locationInWindow) } else { callbacks.released?() }
  }
}

/// Drawn over the window's panes for the length of a move: it shades the
/// pane being moved and marks the half of another pane it would take.
/// Pointer events pass through it.
final class PaneDropOverlay: NSView {
  var source = NSRect.zero { didSet { needsDisplay = true } }
  var destination: NSRect? { didSet { needsDisplay = true } }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func draw(_ dirtyRect: NSRect) {
    NSColor.black.withAlphaComponent(0.35).setFill()
    source.fill()
    guard let destination else { return }
    let accent = NSColor.controlAccentColor
    accent.withAlphaComponent(0.22).setFill()
    destination.fill()
    accent.setStroke()
    let outline = NSBezierPath(rect: destination.insetBy(dx: 1, dy: 1))
    outline.lineWidth = 2
    outline.stroke()
  }
}

/// One pane move in a window, from the first drag past the threshold to the
/// drop or its cancellation.
@MainActor
final class PaneDragController {
  private struct Drag {
    let pane: TerminalCanvasView
    let overlay: PaneDropOverlay
    let escapeMonitor: Any?
    var drop: (target: TerminalCanvasView, edge: PaneEdge)?
  }
  private weak var window: TerminalWindow?
  private var drag: Drag?
  var isDragging: Bool { drag != nil }
  /// Where the pane would land if released now.
  var pendingDrop: (target: TerminalCanvasView, edge: PaneEdge)? { drag?.drop }

  init(window: TerminalWindow) { self.window = window }

  func begin(_ pane: TerminalCanvasView) {
    guard drag == nil, let window, window.panes.count > 1 else { return }
    window.endPaneZoom()
    guard let presentation = window.panePresentation(for: pane) else { return }
    let overlay = PaneDropOverlay(frame: window.container.bounds)
    overlay.autoresizingMask = [.width, .height]
    window.container.addSubview(overlay)
    overlay.source = overlay.convert(presentation.bounds, from: presentation)
    let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard event.keyCode == 53, let self, self.isDragging else { return event }
      self.cancel()
      return nil
    }
    NSCursor.closedHand.push()
    drag = Drag(pane: pane, overlay: overlay, escapeMonitor: monitor, drop: nil)
  }

  /// `point` is in window coordinates.
  func move(to point: NSPoint) {
    guard var current = drag, let window else { return }
    current.drop = nil
    current.overlay.destination = nil
    for target in window.panes where target !== current.pane {
      guard let presentation = window.panePresentation(for: target) else { continue }
      let local = presentation.convert(point, from: nil)
      guard presentation.bounds.contains(local) else { continue }
      let edge = PaneEdge.nearest(to: local, in: presentation.bounds)
      current.drop = (target, edge)
      current.overlay.destination = current.overlay.convert(
        edge.half(of: presentation.bounds), from: presentation)
      break
    }
    drag = current
  }

  /// Drops the pane where `point` (window coordinates) puts it, or leaves
  /// the layout alone when that is not over another pane.
  func end(at point: NSPoint) {
    guard drag != nil else { return }
    move(to: point)
    let drop = drag?.drop
    let pane = drag?.pane
    finish()
    if let drop, let pane { window?.movePane(pane, to: drop.edge, of: drop.target) }
  }

  func cancel() { finish() }

  private func finish() {
    guard let current = drag else { return }
    drag = nil
    current.overlay.removeFromSuperview()
    if let monitor = current.escapeMonitor { NSEvent.removeMonitor(monitor) }
    NSCursor.pop()
  }
}
