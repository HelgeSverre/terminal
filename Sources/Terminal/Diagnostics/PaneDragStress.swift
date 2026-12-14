#if TERMINAL_DIAGNOSTICS
import AppKit
import TerminalEngine
import TerminalHost
import TerminalUI

extension PaneLayout {
  /// The same tree, with every ratio within `ratioTolerance` of the other's.
  /// A tolerance of 1 compares the shape alone.
  func matches(_ other: PaneLayout, ratioTolerance: Double) -> Bool {
    switch (self, other) {
    case let (.pane(a), .pane(b)): return a == b
    case let (.split(av, ar, a1, a2), .split(bv, br, b1, b2)):
      return av == bv && abs(ar - br) < ratioTolerance && a1.matches(b1, ratioTolerance: ratioTolerance)
        && a2.matches(b2, ratioTolerance: ratioTolerance)
    default: return false
    }
  }

  var depth: Int {
    switch self {
    case .pane: return 0
    case .split(_, _, let first, let second): return 1 + max(first.depth, second.depth)
    }
  }
}

/// Drags panes around a mosaic of streaming panes, a few hundred times.
///
/// Every pane runs `SmokeStream`. The window starts as six panes in splits
/// nested three deep. A seeded schedule then presses a pane's grip and sends
/// the mouse along a path to a random place: mostly onto a random half of
/// another pane, sometimes back onto its own place or off the panes, and
/// sometimes it ends with Escape or never leaves the grip. The events go
/// through the window and the application as a hand's would, without waiting
/// for any pane to catch up. The schedule is fixed by the seed; how it
/// interleaves with the streams is not.
///
/// Checked after every drag: the layout is the one `PaneLayout.moving`
/// describes, or the one before when nothing was dropped; a lifted pane kept
/// its grid; nothing of the drag is left in the window; every pane has its
/// minimum size and none overlaps another. Checked on every snapshot: the
/// numbered lines count up by one. Measured: the time the main thread spends
/// in each mouse event, how late a 4 ms timer on the main thread fires, the
/// time until every pane shows its new grid after a drop, and frames drawn.
@MainActor final class PaneDragStressTest {
  nonisolated static let flag = "--pane-drag-stress"

  private static let seed: UInt64 = 0xD2A6_2026_1210
  private static let paneCount = 6
  private static let drags = 240
  private static let heartbeatMs = 4.0
  /// Limits on the 95th percentile, in milliseconds. Each is three to eight
  /// times what an M2 Max measured on 2026-12-10 (move 0.5, lift 2.5, drop 25,
  /// settle 450), so that a run fails on a change in kind and not on noise.
  private static let p95Limits: [(measure: String, limit: Double)] = [
    ("move", 4), ("lift", 15), ("drop", 75), ("settle", 1_500),
  ]
  private static var active: PaneDragStressTest?

  private enum Kind: String, CaseIterable { case drop, cancel, miss, click }

  private final class PaneState {
    var latest: TerminalSnapshot?
    var order = SmokeStreamOrder()
    var gridChanges = 0
    /// The revision when the drags stopped; a later one shows a live stream.
    var revisionAtSettle: UInt64?
    var arrivedAfterSettle = false
  }

  private struct Drag {
    let kind: Kind
    let source: TerminalCanvasView
    let before: PaneLayout
    let columns: Int
    let rows: Int
    /// Where the mouse goes after the press, in window coordinates.
    let points: [NSPoint]
    var next = 0
    var lifted = false
  }

  private let controller: TerminalWindow
  private let path: String
  private var random = SmokeRandom(seed: seed)
  private var states: [ObjectIdentifier: PaneState] = [:]
  private var layoutCreated = false
  private var dragging = false
  private var settled = false
  private var finished = false
  private var step = 0
  private var current: Drag?
  private var eventNumber = 12_000
  /// True while this test dispatches one of its own events.
  private var sending = false
  private var foreignMonitor: Any?
  private var foreignEvents = 0
  private var firstForeignEvent: String?

  private var kinds: [Kind: Int] = [:]
  private var edges: [PaneEdge: Int] = [:]
  private var events = 0
  private var pressMs: [Double] = []
  private var liftMs: [Double] = []
  private var moveMs: [Double] = []
  private var dropMs: [Double] = []
  private var cancelMs: [Double] = []
  private var settleMs: [Double] = []
  private var lateMs: [Double] = []
  private var heartbeat: DispatchSourceTimer?
  private var lastBeat: UInt64?
  /// The drop whose panes are awaited, and when it happened.
  private var awaitedDrop: (step: Int, since: UInt64)?
  private var started: UInt64 = 0
  private var seconds = 0.0
  private var footprints: [UInt64] = []
  private var submissions: [UInt64] = []
  private var deepest = 0
  private var contentSizes: [NSSize] = []

  private init(window: TerminalWindow, path: String) {
    controller = window
    self.path = path
  }

  static func start(window: TerminalWindow, path: String) {
    let test = PaneDragStressTest(window: window, path: path)
    active = test
    guard let first = window.panes.first else { return test.finish(["the window opened without a pane"]) }
    if let frame = window.window?.frame, let visible = window.window?.screen?.visibleFrame {
      let size = NSSize(width: min(visible.width, 1_500), height: min(visible.height, 950))
      window.window?.setFrame(
        NSRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height),
        display: true
      )
    }
    test.dropForeignMouseEvents()
    test.observe(first)
    DispatchQueue.main.asyncAfter(deadline: .now() + 150) { test.finish(["timed out"]) }
  }

  /// A mouse event this test did not send, from the real pointer, would be
  /// followed by the drag controller like any other and move the pane away
  /// from where the schedule put it. Such events are dropped and counted.
  private func dropForeignMouseEvents() {
    let mouse: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
    foreignMonitor = NSEvent.addLocalMonitorForEvents(matching: mouse) { [weak self] event in
      guard let self, !self.sending, !self.finished else { return event }
      self.foreignEvents += 1
      if self.firstForeignEvent == nil {
        self.firstForeignEvent =
          "type \(event.type.rawValue) subtype \(event.subtype.rawValue) at \(NSStringFromPoint(event.locationInWindow)) "
          + "number \(event.eventNumber) during drag \(self.step) dragging \(self.controller.paneDrag.isDragging)"
      }
      return nil
    }
  }

  static func seedNextStream(_ index: Int) { SmokeStream.seedNextPane(seed &+ UInt64(index)) }

  private func observe(_ pane: TerminalCanvasView) {
    let state = PaneState()
    states[ObjectIdentifier(pane)] = state
    pane.onObservedSnapshot = { [weak self] snapshot in
      guard let self, !self.finished else { return }
      if let latest = state.latest, latest.cols != snapshot.cols || latest.rows.count != snapshot.rows.count {
        state.gridChanges += 1
      }
      state.latest = snapshot
      state.order.check(snapshot)
      self.advance()
    }
  }

  private func advance() {
    if !layoutCreated {
      guard states.values.contains(where: { $0.order.linesChecked > 0 }) else { return }
      layoutCreated = true
      createLayout()
    } else if !dragging {
      guard controller.panes.count == Self.paneCount,
        controller.panes.allSatisfy({ (states[ObjectIdentifier($0)]?.order.linesChecked ?? 0) > 0 })
      else { return }
      dragging = true
      beginDrags()
    } else if awaitedDrop != nil {
      continueAfterDrop()
    } else if settled {
      finishIfSettled()
    }
  }

  /// A side by side split of two stacks, then one pane of each stack split
  /// again: six panes, the innermost under three splits.
  private func createLayout() {
    guard let window = controller.window else { return finish(["the window is gone"]) }
    let splits: [(pane: Int, vertical: Bool)] = [(0, true), (0, false), (1, false), (0, true), (3, true)]
    for (index, split) in splits.enumerated() {
      window.makeFirstResponder(controller.panes[split.pane])
      Self.seedNextStream(index + 1)
      if split.vertical { controller.splitVertical(nil) } else { controller.splitHorizontal(nil) }
    }
    for pane in controller.panes where states[ObjectIdentifier(pane)] == nil { observe(pane) }
    for (pane, choice) in zip(controller.panes, PaneColorChoice.palette.shuffled(using: &random)) {
      TerminalPanePresentationView.enclosing(pane)?.choose(choice.color)
    }
  }

  // MARK: Dragging

  private func beginDrags() {
    footprints.append(Self.footprint())
    submissions.append(RendererMetrics.submissions())
    started = DispatchTime.now().uptimeNanoseconds
    let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
    timer.schedule(deadline: .now(), repeating: .microseconds(Int(Self.heartbeatMs * 1_000)), leeway: .nanoseconds(0))
    timer.setEventHandler { [weak self] in
      guard let self else { return }
      let now = DispatchTime.now().uptimeNanoseconds
      if let last = self.lastBeat { self.lateMs.append(max(0, Double(now - last) / 1e6 - Self.heartbeatMs)) }
      self.lastBeat = now
    }
    timer.resume()
    heartbeat = timer
    nextDrag()
  }

  private func nextDrag() {
    guard !finished else { return }
    guard step < Self.drags else { return endDrags() }
    step += 1
    guard let window = controller.window, let content = window.contentView, let before = controller.layout()?.root
    else { return fail("the window has no layout") }
    deepest = max(deepest, before.depth)
    contentSizes.append(content.bounds.size)
    let panes = controller.panes
    let source = panes[random.pick(0...panes.count - 1)]
    guard let presentation = controller.panePresentation(for: source), let grid = source.gridForBounds else {
      return fail("a pane has no presentation or no grid")
    }
    let roll = random.pick(0...99)
    let kind: Kind = roll < 76 ? .drop : roll < 86 ? .cancel : roll < 94 ? .miss : .click

    // The handle shows while the pointer is in the pane's top strip; with
    // pane headers on, the header is the grip.
    presentation.pointerEnteredGrabBand(true)
    let handle = presentation.grabHandle
    let grip =
      handle.isHidden
      ? presentation.convert(NSPoint(x: 40, y: TerminalPanePresentationView.headerHeight / 2), to: nil)
      : handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)

    let last: NSPoint
    switch kind {
    case .click:
      last = NSPoint(x: grip.x + 2, y: grip.y + 1)
    case .miss where random.pick(0...1) == 0:
      // The window's title bar, above every pane.
      last = NSPoint(x: content.bounds.midX, y: content.bounds.maxY + 8)
    case .miss:
      last = presentation.convert(NSPoint(x: presentation.bounds.midX, y: presentation.bounds.midY), to: nil)
    case .drop, .cancel:
      let others = panes.filter { $0 !== source }
      guard let target = controller.panePresentation(for: others[random.pick(0...others.count - 1)]) else {
        return fail("a pane has no presentation")
      }
      last = target.convert(
        NSPoint(
          x: target.bounds.width * (0.03 + 0.94 * random.fraction()),
          y: target.bounds.height * (0.03 + 0.94 * random.fraction())
        ),
        to: nil
      )
    }
    var points: [NSPoint] = []
    if kind == .click {
      points = [last]
    } else {
      // By way of one to three random places in the window, in small steps.
      var corners = [grip]
      for _ in 0..<random.pick(1...3) {
        corners.append(
          NSPoint(
            x: content.bounds.width * (0.02 + 0.96 * random.fraction()),
            y: content.bounds.height * (0.02 + 0.96 * random.fraction())
          )
        )
      }
      corners.append(last)
      for (from, to) in zip(corners, corners.dropFirst()) {
        let steps = random.pick(3...14)
        for index in 1...steps {
          let share = CGFloat(index) / CGFloat(steps)
          points.append(NSPoint(x: from.x + (to.x - from.x) * share, y: from.y + (to.y - from.y) * share))
        }
      }
    }
    current = Drag(
      kind: kind,
      source: source,
      before: before,
      columns: grid.columns,
      rows: grid.rows,
      points: points
    )
    pressMs.append(timed { send(.leftMouseDown, at: grip, in: window) })
    deliver()
  }

  /// Sends the next point of the drag, then the release.
  private func deliver() {
    guard !finished, var drag = current, let window = controller.window else { return }
    guard drag.next < drag.points.count else { return release(drag, in: window) }
    let point = drag.points[drag.next]
    drag.next += 1
    let moving = controller.paneDrag.isDragging
    let elapsed = timed { send(.leftMouseDragged, at: point, in: window) }
    if moving {
      moveMs.append(elapsed)
    } else if controller.paneDrag.isDragging {
      liftMs.append(elapsed)
      drag.lifted = true
    }
    current = drag
    if drag.lifted, !follows(point) {
      return fail(
        "the lifted pane did not follow the pointer at event \(drag.next) of \(drag.points.count); dragging "
          + "\(controller.paneDrag.isDragging), key \(window.isKeyWindow), active \(NSApp.isActive), "
          + "current event \(NSApp.currentEvent.map { String(describing: $0.type.rawValue) } ?? "none")"
      )
    }
    // Mostly a few milliseconds apart, as a mouse reports; sometimes at once.
    let delay = random.pick(0...8)
    if delay == 0 {
      DispatchQueue.main.async { [weak self] in self?.deliver() }
    } else {
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in self?.deliver() }
    }
  }

  /// Whether the lifted pane hangs where a pointer at `point` (window
  /// coordinates) puts it.
  private func follows(_ point: NSPoint) -> Bool {
    guard let host = controller.paneDrag.lift?.host, let overlay = host.superview else { return false }
    let bounds = overlay.bounds.insetBy(dx: PaneDragController.edgeInset, dy: PaneDragController.edgeInset)
    let expected = max(
      bounds.minX,
      min(bounds.maxX - host.frame.width, overlay.convert(point, from: nil).x - host.frame.width / 2)
    )
    return abs(host.frame.minX - expected) < 0.5
  }

  private func release(_ drag: Drag, in window: NSWindow) {
    let pane = drag.source
    var dropped = false
    if drag.kind == .click {
      guard !controller.paneDrag.isDragging else { return fail("a drag of two points started a move") }
      send(.leftMouseUp, at: drag.points[drag.points.count - 1], in: window)
    } else {
      guard drag.lifted, controller.paneDrag.isDragging, let lift = controller.paneDrag.lift else {
        return fail("the drag did not lift the pane")
      }
      guard let grid = pane.gridForBounds, grid.columns == drag.columns, grid.rows == drag.rows else {
        return fail("the lifted pane's grid changed")
      }
      let scale = lift.host.frame.width / max(1, lift.presentation.frame.width)
      guard abs(scale - PaneDragController.liftScale) < 0.01 else {
        return fail("the lifted pane is drawn at \(scale) of its size")
      }
      let pending = controller.paneDrag.pendingDrop
      let point = drag.points[drag.points.count - 1]
      switch drag.kind {
      case .cancel:
        guard let escape = Self.escape(in: window) else { return fail("could not synthesize Escape") }
        cancelMs.append(timed { NSApp.sendEvent(escape) })
        guard !controller.paneDrag.isDragging else { return fail("Escape did not cancel the drag") }
        send(.leftMouseUp, at: point, in: window)
      case .miss:
        guard pending == nil else { return fail("a release away from every other pane found a target") }
        send(.leftMouseUp, at: point, in: window)
      case .click:
        break
      case .drop:
        guard let pending,
          let expected = drag.before.moving(Self.id(pane), to: pending.edge, of: Self.id(pending.target))
        else {
          let frames = controller.panes.compactMap { controller.panePresentation(for: $0) }
            .map { NSStringFromRect($0.convert($0.bounds, to: nil)) }
          return fail(
            "a release over another pane found no target at \(NSStringFromPoint(point)); pane frames \(frames)"
          )
        }
        dropMs.append(timed { send(.leftMouseUp, at: point, in: window) })
        guard let after = controller.layout()?.root, after.matches(expected, ratioTolerance: 1) else {
          return fail("the drop did not produce the layout the model describes")
        }
        guard controller.activePane === pane, window.firstResponder === pane else {
          return fail("the dropped pane does not hold focus")
        }
        edges[pending.edge, default: 0] += 1
        dropped = true
      }
    }
    if !dropped {
      guard let after = controller.layout()?.root, after.matches(drag.before, ratioTolerance: 0.005) else {
        return fail("the layout changed without a drop")
      }
    }
    if let problem = leftovers(in: window) { return fail(problem) }
    current = nil
    kinds[drag.kind, default: 0] += 1

    // Every eighth drop waits for the panes; the others are followed at once.
    if dropped, (kinds[.drop] ?? 0).isMultiple(of: 8) {
      let awaited = step
      awaitedDrop = (awaited, DispatchTime.now().uptimeNanoseconds)
      DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
        guard let self, self.awaitedDrop?.step == awaited else { return }
        self.fail("the panes did not show their views' grids within 5 seconds of the drop")
      }
      continueAfterDrop()
    } else {
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(random.pick(0...40))) { [weak self] in
        self?.nextDrag()
      }
    }
  }

  private func continueAfterDrop() {
    guard let awaited = awaitedDrop, controller.panes.allSatisfy({ showsViewGrid($0) }) else { return }
    awaitedDrop = nil
    settleMs.append(Double(DispatchTime.now().uptimeNanoseconds - awaited.since) / 1e6)
    DispatchQueue.main.async { [weak self] in self?.nextDrag() }
  }

  /// What a finished drag left wrong in the window, or nil.
  private func leftovers(in window: NSWindow) -> String? {
    if controller.paneDrag.isDragging || controller.paneDrag.lift != nil { return "the drag did not end" }
    let container = controller.container
    guard container.subviews.count == 1, container.subviews.first === controller.root else {
      return "the pane container holds \(container.subviews.count) views after the drag"
    }
    let ids = Set(controller.panes.map { Self.id($0) })
    guard controller.panes.count == Self.paneCount, ids.count == Self.paneCount,
      let tree = controller.layout()?.root, Set(tree.panes) == ids, tree.panes.count == Self.paneCount
    else { return "the layout does not hold every pane once" }
    let minimum = TerminalPanePresentationView.terminalMinimum
    var frames: [NSRect] = []
    for pane in controller.panes {
      guard let presentation = controller.panePresentation(for: pane), presentation.window === window else {
        return "a pane left the window"
      }
      frames.append(presentation.convert(presentation.bounds, to: container))
    }
    let bounds = container.bounds.insetBy(dx: -1, dy: -1)
    guard frames.allSatisfy({ $0.width >= minimum.width - 1 && $0.height >= minimum.height - 1 && bounds.contains($0) })
    else { return "a pane is smaller than its minimum or outside the window: \(frames.map(NSStringFromRect))" }
    let overlapping = frames.enumerated().contains { index, frame in
      frames.dropFirst(index + 1).contains { frame.intersection($0).width > 1 && frame.intersection($0).height > 1 }
    }
    return overlapping ? "panes overlap: \(frames.map(NSStringFromRect))" : nil
  }

  private func endDrags() {
    heartbeat?.cancel()
    heartbeat = nil
    seconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
    submissions.append(RendererMetrics.submissions())
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
      guard let self, !self.finished else { return }
      self.footprints.append(Self.footprint())
      for state in self.states.values { state.revisionAtSettle = state.latest?.revision }
      self.settled = true
      // A pane that never reaches its grid or whose stream has stopped fails here.
      DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.finish([]) }
    }
  }

  // MARK: Events

  @discardableResult
  private func send(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow) -> Bool {
    eventNumber += 1
    guard
      let event = NSEvent.mouseEvent(
        with: type,
        location: point,
        modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber,
        context: nil,
        eventNumber: eventNumber,
        clickCount: 1,
        pressure: type == .leftMouseUp ? 0 : 1
      )
    else { return false }
    events += 1
    sending = true
    defer { sending = false }
    // The press goes to the view under it. From then on the drag controller
    // follows the mouse through the application's event monitors, which only
    // see events the application dispatches.
    if type == .leftMouseDown { window.sendEvent(event) } else { NSApp.sendEvent(event) }
    return true
  }

  private static func escape(in window: NSWindow) -> NSEvent? {
    NSEvent.keyEvent(
      with: .keyDown,
      location: .zero,
      modifierFlags: [],
      timestamp: ProcessInfo.processInfo.systemUptime,
      windowNumber: window.windowNumber,
      context: nil,
      characters: "\u{1b}",
      charactersIgnoringModifiers: "\u{1b}",
      isARepeat: false,
      keyCode: 53
    )
  }

  /// Milliseconds the main thread spent in `work`.
  private func timed(_ work: () -> Void) -> Double {
    let start = DispatchTime.now().uptimeNanoseconds
    work()
    return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
  }

  private static func id(_ pane: TerminalCanvasView) -> PaneID { PaneID(UUID(uuidString: pane.automationID)!) }

  private static func footprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    return status == KERN_SUCCESS ? info.phys_footprint : 0
  }

  // MARK: Finishing

  private func showsViewGrid(_ pane: TerminalCanvasView) -> Bool {
    guard let grid = pane.gridForBounds, let snapshot = states[ObjectIdentifier(pane)]?.latest else { return false }
    return snapshot.cols == grid.columns && snapshot.rows.count == grid.rows
  }

  private func finishIfSettled() {
    for pane in controller.panes {
      guard let state = states[ObjectIdentifier(pane)], let snapshot = state.latest else { return }
      if let revision = state.revisionAtSettle, snapshot.revision > revision { state.arrivedAfterSettle = true }
      guard state.arrivedAfterSettle, showsViewGrid(pane) else { return }
    }
    finish([])
  }

  private func fail(_ problem: String) {
    let kind = current?.kind.rawValue ?? "between drags"
    finish(["drag \(step) (\(kind)): \(problem)"])
  }

  private static func percentile(_ sorted: [Double], _ share: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    return sorted[min(sorted.count - 1, Int((Double(sorted.count) * share).rounded(.up)) - 1)]
  }

  private static func rounded(_ value: Double) -> Double { (value * 1_000).rounded() / 1_000 }

  private static func summary(_ values: [Double]) -> [String: Any] {
    let sorted = values.sorted()
    return [
      "count": sorted.count,
      "median": rounded(percentile(sorted, 0.5)),
      "p95": rounded(percentile(sorted, 0.95)),
      "p99": rounded(percentile(sorted, 0.99)),
      "max": rounded(sorted.last ?? 0),
    ]
  }

  private func finish(_ problems: [String]) {
    guard !finished else { return }
    finished = true
    heartbeat?.cancel()
    if let foreignMonitor { NSEvent.removeMonitor(foreignMonitor) }
    controller.panes.forEach { $0.onObservedSnapshot = nil }
    var failures = problems
    if step < Self.drags, problems.isEmpty { failures.append("stopped after \(step) of \(Self.drags) drags") }
    let complete = step == Self.drags && current == nil && settled
    if complete {
      if Kind.allCases.contains(where: { (kinds[$0] ?? 0) == 0 }) {
        failures.append("the schedule did not end a drag in every way")
      }
      if PaneEdge.allCases.contains(where: { (edges[$0] ?? 0) == 0 }) {
        failures.append("the schedule did not drop on every edge")
      }
    }
    var panes: [[String: Any]] = []
    for (index, pane) in controller.panes.enumerated() {
      guard let state = states[ObjectIdentifier(pane)], let snapshot = state.latest else {
        failures.append("pane \(index) never presented a snapshot")
        continue
      }
      let grid = pane.gridForBounds
      if complete {
        if !showsViewGrid(pane) {
          failures.append(
            "pane \(index) shows \(snapshot.cols)x\(snapshot.rows.count), its view holds "
              + "\(grid?.columns ?? 0)x\(grid?.rows ?? 0)"
          )
        }
        if !state.arrivedAfterSettle { failures.append("pane \(index) stream stopped arriving") }
      }
      if let detail = state.order.firstViolation {
        failures.append("pane \(index): \(state.order.violations) order violations, first: \(detail)")
      }
      panes.append([
        "columns": snapshot.cols, "rows": snapshot.rows.count,
        "view_columns": grid?.columns ?? 0, "view_rows": grid?.rows ?? 0,
        "grid_changes": state.gridChanges,
        "snapshots_checked": state.order.snapshotsChecked, "lines_checked": state.order.linesChecked,
        "order_violations": state.order.violations,
        "stream_arriving_after_drags": state.arrivedAfterSettle,
      ])
    }
    let measured: [String: [Double]] = [
      "move": moveMs, "lift": liftMs, "drop": dropMs, "settle": settleMs,
    ]
    var budgets: [String: Any] = [:]
    for (measure, limit) in Self.p95Limits {
      let value = Self.percentile((measured[measure] ?? []).sorted(), 0.95)
      budgets[measure + "_p95_limit_ms"] = limit
      if complete, value > limit {
        failures.append("\(measure) p95 is \(Self.rounded(value)) ms, over its limit of \(limit) ms")
      }
    }
    let late = lateMs.sorted()
    let frames = submissions.count == 2 ? submissions[1] - submissions[0] : 0
    let report: [String: Any] = [
      "passed": failures.isEmpty,
      "failures": failures,
      "seed": String(Self.seed, radix: 16),
      "pane_count": controller.panes.count,
      "drags": step,
      "drags_by_end": Dictionary(uniqueKeysWithValues: Kind.allCases.map { ($0.rawValue, kinds[$0] ?? 0) }),
      "drops_by_edge": Dictionary(
        uniqueKeysWithValues: PaneEdge.allCases.map { (String(describing: $0), edges[$0] ?? 0) }
      ),
      "mouse_events": events,
      "foreign_mouse_events_dropped": foreignEvents,
      "first_foreign_mouse_event": firstForeignEvent ?? "",
      "seconds": Self.rounded(seconds),
      "deepest_split_nesting": deepest,
      "content_width_range_points": [contentSizes.map(\.width).min() ?? 0, contentSizes.map(\.width).max() ?? 0],
      "content_height_range_points": [contentSizes.map(\.height).min() ?? 0, contentSizes.map(\.height).max() ?? 0],
      "main_thread_ms": [
        "press": Self.summary(pressMs),
        "lift": Self.summary(liftMs),
        "move": Self.summary(moveMs),
        "drop": Self.summary(dropMs),
        "cancel": Self.summary(cancelMs),
      ],
      "settle_after_drop_ms": Self.summary(settleMs),
      "timer_lateness_ms": [
        "interval": Self.heartbeatMs,
        "summary": Self.summary(lateMs),
        "over_one_frame_at_60hz": late.filter { $0 > 16.7 }.count,
        "over_50": late.filter { $0 > 50 }.count,
        "over_100": late.filter { $0 > 100 }.count,
      ],
      "budgets": budgets,
      "frames_submitted": frames,
      "frames_submitted_per_second": seconds > 0 ? Self.rounded(Double(frames) / seconds) : 0,
      "physical_footprint_bytes": [
        "before": footprints.isEmpty ? 0 : footprints[0],
        "after": footprints.count == 2 ? footprints[1] : 0,
      ],
      "panes": panes,
      "note": "Seeded synthetic streams and synthetic mouse events; the report holds counts, times and geometry.",
    ]
    do {
      let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
      try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    } catch { NSLog("Pane drag stress report failed: %@", String(describing: error)) }
    Self.active = nil
    NSApp.terminate(nil)
  }
}
#endif
