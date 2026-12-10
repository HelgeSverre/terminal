import AppKit
import TerminalUI

/// A press that becomes a pane move once the pointer has travelled far
/// enough, so that a plain click on a pane's grip stays a click.
struct PaneGrabGesture {
  static let threshold: CGFloat = 4
  private let origin: NSPoint
  private(set) var isMoving = false

  init(pressedAt origin: NSPoint) { self.origin = origin }

  /// True the one time the pointer first gets far enough from the press.
  mutating func begins(at point: NSPoint) -> Bool {
    guard !isMoving, hypot(point.x - origin.x, point.y - origin.y) >= Self.threshold else { return false }
    isMoving = true
    return true
  }
}

extension PaneEdge {
  /// The edge of `rect` closest to `point`, measured as a share of the
  /// rect's width and height so that a wide pane does not favour its top
  /// and bottom. `rect` is in a flipped coordinate system: `minY` is the top.
  static func nearest(to point: CGPoint, in rect: CGRect) -> PaneEdge {
    guard rect.width > 0, rect.height > 0 else { return .right }
    let x = (point.x - rect.minX) / rect.width
    let y = (point.y - rect.minY) / rect.height
    let distances: [(PaneEdge, CGFloat)] = [(.left, x), (.right, 1 - x), (.top, y), (.bottom, 1 - y)]
    return distances.min { $0.1 < $1.1 }!.0
  }
  /// The half of a flipped `rect` on this edge.
  func half(of rect: CGRect) -> CGRect {
    switch self {
    case .left: return CGRect(x: rect.minX, y: rect.minY, width: rect.width / 2, height: rect.height)
    case .right: return CGRect(x: rect.midX, y: rect.minY, width: rect.width / 2, height: rect.height)
    case .top: return CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height / 2)
    case .bottom: return CGRect(x: rect.minX, y: rect.midY, width: rect.width, height: rect.height / 2)
    }
  }
}

/// The pill at the top of a pane that starts a move. It is larger than the
/// pill it draws, so that it is easy to hit.
final class PaneGrabHandle: NSView {
  static let size = NSSize(width: 56, height: 16)
  private static let pill = NSSize(width: 36, height: 5)
  /// A press on the handle. What it becomes is the drag controller's business.
  var onPress: ((NSEvent) -> Void)?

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

  override func mouseDown(with event: NSEvent) { onPress?(event) }
}

/// Drawn over the window's panes for the length of a move: it shades the
/// place the pane left and marks the half of another pane it would take.
/// The mark glides from one half to the next. Pointer events pass through.
final class PaneDropOverlay: NSView {
  private let shade = CALayer()
  private let highlight = CALayer()
  var source = NSRect.zero { didSet { place(shade, source, animated: false) } }
  var destination: NSRect? {
    didSet {
      // It appears in place and glides only between two halves.
      let gliding = !highlight.isHidden && destination != nil
      if let destination { place(highlight, destination.insetBy(dx: 1, dy: 1), animated: gliding) }
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      highlight.isHidden = destination == nil
      CATransaction.commit()
    }
  }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    shade.backgroundColor = NSColor.black.withAlphaComponent(0.35).cgColor
    highlight.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.22).cgColor
    highlight.borderColor = NSColor.controlAccentColor.cgColor
    highlight.borderWidth = 2
    highlight.cornerRadius = 4
    highlight.isHidden = true
    layer?.addSublayer(shade)
    layer?.addSublayer(highlight)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) unsupported") }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  private func place(_ layer: CALayer, _ rect: NSRect, animated: Bool) {
    CATransaction.begin()
    CATransaction.setDisableActions(!animated)
    CATransaction.setAnimationDuration(0.14)
    CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
    layer.frame = rect
    CATransaction.commit()
  }
}

/// One pane move in a window, from the first drag past the threshold to the
/// drop or its cancellation.
@MainActor
final class PaneDragController {
  /// The share of its size at which a dragged pane follows the pointer.
  static let liftScale: CGFloat = 0.4

  /// A pane taken out of the split tree to follow the pointer. Its
  /// placeholder keeps its place, and its frame keeps its size, so the
  /// session is not resized: the host draws it smaller by scaling its bounds.
  struct Lift {
    let presentation: TerminalPanePresentationView
    let placeholder: NSView
    let host: NSView
    let id: PaneID
  }
  /// A press on a pane's grip, from the press to the release. The monitor
  /// follows the mouse for that long: a lifted pane leaves the window's view
  /// tree, and the view that took the press stops getting the drag.
  private struct Press {
    let pane: TerminalCanvasView
    var gesture: PaneGrabGesture
    let monitor: Any?
  }
  private struct Drag {
    let pane: TerminalCanvasView
    let overlay: PaneDropOverlay
    let escapeMonitor: Any?
    var lift: Lift?
    var drop: (target: TerminalCanvasView, edge: PaneEdge)?
  }
  private weak var window: TerminalWindow?
  private var press: Press?
  private var drag: Drag?
  var isDragging: Bool { drag != nil }
  /// Where the pane would land if released now.
  var pendingDrop: (target: TerminalCanvasView, edge: PaneEdge)? { drag?.drop }
  /// The pane that is out of the tree while it is dragged.
  var lift: Lift? { drag?.lift }

  init(window: TerminalWindow) { self.window = window }

  /// A grip of `pane` was pressed at `point` (window coordinates). The press
  /// becomes a move once the pointer has travelled past the threshold.
  func press(_ pane: TerminalCanvasView, at point: NSPoint) {
    release()
    guard drag == nil, let window, window.panes.count > 1 else { return }
    let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
      guard let self else { return event }
      return self.follow(event)
    }
    press = Press(pane: pane, gesture: PaneGrabGesture(pressedAt: point), monitor: monitor)
  }

  /// Nil when the event belonged to a move; the event itself when it is an
  /// ordinary drag or release that its view should still get.
  private func follow(_ event: NSEvent) -> NSEvent? {
    guard var current = press, event.window === window?.window else { return event }
    let point = event.locationInWindow
    if event.type == .leftMouseUp {
      let moved = isDragging
      if moved { end(at: point) }
      release()
      return moved ? nil : event
    }
    if isDragging {
      move(to: point)
      return nil
    }
    guard current.gesture.begins(at: point) else { return event }
    press = current
    begin(current.pane)
    move(to: point)
    return nil
  }

  private func release() {
    if let monitor = press?.monitor { NSEvent.removeMonitor(monitor) }
    press = nil
  }

  func begin(_ pane: TerminalCanvasView) {
    guard drag == nil, let window, window.panes.count > 1 else { return }
    window.endPaneZoom()
    guard let presentation = window.panePresentation(for: pane) else { return }
    let overlay = PaneDropOverlay(frame: window.container.bounds)
    overlay.autoresizingMask = [.width, .height]
    window.container.addSubview(overlay)
    overlay.source = overlay.convert(presentation.bounds, from: presentation)
    let escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard event.keyCode == 53, let self, self.isDragging else { return event }
      self.cancel()
      return nil
    }
    NSCursor.closedHand.push()
    drag = Drag(
      pane: pane,
      overlay: overlay,
      escapeMonitor: escape,
      lift: lift(presentation, of: pane, into: overlay),
      drop: nil
    )
  }

  private func lift(
    _ presentation: TerminalPanePresentationView, of pane: TerminalCanvasView, into overlay: PaneDropOverlay
  ) -> Lift? {
    let size = presentation.frame.size
    guard let id = UUID(uuidString: pane.automationID), let placeholder = presentation.leavePlaceholder() else {
      return nil
    }
    let host = NSView(frame: NSRect(origin: .zero, size: size))
    host.wantsLayer = true
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.6)
    shadow.shadowBlurRadius = 24
    shadow.shadowOffset = NSSize(width: 0, height: -10)
    host.shadow = shadow
    host.layer?.borderColor = NSColor.white.withAlphaComponent(0.25).cgColor
    host.layer?.borderWidth = 1
    host.alphaValue = 0.95
    overlay.addSubview(host)
    presentation.autoresizingMask = []
    presentation.frame = NSRect(origin: .zero, size: size)
    host.addSubview(presentation)
    return Lift(presentation: presentation, placeholder: placeholder, host: host, id: PaneID(id))
  }

  private func putBack(_ lift: Lift) {
    lift.presentation.takePlace(of: lift.placeholder)
    lift.host.removeFromSuperview()
  }

  /// `point` is in window coordinates.
  func move(to point: NSPoint) {
    guard var current = drag, let window else { return }
    current.drop = nil
    var destination: NSRect?
    for target in window.panes where target !== current.pane {
      guard let presentation = window.panePresentation(for: target) else { continue }
      let local = presentation.convert(point, from: nil)
      guard presentation.bounds.contains(local) else { continue }
      let edge = PaneEdge.nearest(to: local, in: presentation.bounds)
      current.drop = (target, edge)
      destination = current.overlay.convert(edge.half(of: presentation.bounds), from: presentation)
      break
    }
    current.overlay.destination = destination
    if let lift = current.lift {
      // Hung from the pointer by its top edge, and kept inside the window.
      let cursor = current.overlay.convert(point, from: nil)
      let full = lift.presentation.frame.size
      let size = NSSize(width: full.width * Self.liftScale, height: full.height * Self.liftScale)
      let bounds = current.overlay.bounds.insetBy(dx: 6, dy: 6)
      lift.host.frame = NSRect(
        x: max(bounds.minX, min(bounds.maxX - size.width, cursor.x - size.width / 2)),
        y: max(bounds.minY, min(bounds.maxY - size.height, cursor.y - size.height + 10)),
        width: size.width,
        height: size.height
      )
      lift.host.bounds = NSRect(origin: .zero, size: full)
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
    if let lift = current.lift { putBack(lift) }
    current.overlay.removeFromSuperview()
    if let monitor = current.escapeMonitor { NSEvent.removeMonitor(monitor) }
    NSCursor.pop()
  }
}
