import AppKit
import Testing
@testable import TerminalApp

@Suite struct PaneMoveTests {
  private let a = PaneID(), b = PaneID(), c = PaneID(), d = PaneID()

  /// Each edge decides the new split's direction and which child the moved
  /// pane becomes.
  @Test func edgeDecidesDirectionAndOrder() {
    let tree = PaneLayout.split(vertical: true, ratio: 0.3, first: .pane(a), second: .pane(b))
    #expect(tree.moving(a, to: .right, of: b)
      == .split(vertical: true, ratio: 0.5, first: .pane(b), second: .pane(a)))
    #expect(tree.moving(a, to: .left, of: b)
      == .split(vertical: true, ratio: 0.5, first: .pane(a), second: .pane(b)))
    #expect(tree.moving(a, to: .top, of: b)
      == .split(vertical: false, ratio: 0.5, first: .pane(a), second: .pane(b)))
    #expect(tree.moving(a, to: .bottom, of: b)
      == .split(vertical: false, ratio: 0.5, first: .pane(b), second: .pane(a)))
  }

  /// The split a pane leaves gives way to its other child, and splits that
  /// are not involved keep their ratios.
  @Test func moveAcrossSubtreesKeepsOtherRatios() {
    // a | (b / (c | d))
    let tree = PaneLayout.split(
      vertical: true,
      ratio: 0.25,
      first: .pane(a),
      second: .split(
        vertical: false,
        ratio: 0.6,
        first: .pane(b),
        second: .split(vertical: true, ratio: 0.4, first: .pane(c), second: .pane(d))
      )
    )
    // d goes above a: (d / a) | (b / c)
    #expect(tree.moving(d, to: .top, of: a) == .split(
      vertical: true,
      ratio: 0.25,
      first: .split(vertical: false, ratio: 0.5, first: .pane(d), second: .pane(a)),
      second: .split(vertical: false, ratio: 0.6, first: .pane(b), second: .pane(c))
    ))
    // a, a child of the root, goes right of c: b / ((c | a) | d)
    #expect(tree.moving(a, to: .right, of: c) == .split(
      vertical: false,
      ratio: 0.6,
      first: .pane(b),
      second: .split(
        vertical: true,
        ratio: 0.4,
        first: .split(vertical: true, ratio: 0.5, first: .pane(c), second: .pane(a)),
        second: .pane(d)
      )
    ))
  }

  @Test func everyMoveKeepsTheSameLeaves() {
    let tree = PaneLayout.split(
      vertical: true,
      ratio: 0.5,
      first: .split(vertical: false, ratio: 0.5, first: .pane(a), second: .pane(b)),
      second: .split(vertical: false, ratio: 0.5, first: .pane(c), second: .pane(d))
    )
    let leaves = Set(tree.panes)
    for pane in tree.panes {
      for target in tree.panes where target != pane {
        for edge in PaneEdge.allCases {
          let moved = tree.moving(pane, to: edge, of: target)
          #expect(moved != nil)
          #expect(moved.map { Set($0.panes) } == leaves)
          #expect(moved?.panes.count == leaves.count)
        }
      }
    }
  }

  @Test func impossibleMovesAreRefused() {
    let tree = PaneLayout.split(vertical: true, ratio: 0.5, first: .pane(a), second: .pane(b))
    #expect(tree.moving(a, to: .left, of: a) == nil)
    #expect(tree.moving(c, to: .left, of: a) == nil)
    #expect(tree.moving(a, to: .left, of: c) == nil)
    #expect(PaneLayout.pane(a).moving(a, to: .left, of: b) == nil)
  }

  /// The nearest edge is judged in shares of the pane's size, in a flipped
  /// coordinate system.
  @Test func nearestEdgeAndItsHalf() {
    let rect = CGRect(x: 100, y: 50, width: 800, height: 200)
    #expect(PaneEdge.nearest(to: CGPoint(x: 150, y: 150), in: rect) == .left)
    #expect(PaneEdge.nearest(to: CGPoint(x: 850, y: 150), in: rect) == .right)
    #expect(PaneEdge.nearest(to: CGPoint(x: 500, y: 60), in: rect) == .top)
    #expect(PaneEdge.nearest(to: CGPoint(x: 500, y: 240), in: rect) == .bottom)
    // 100 pt from the left of an 800 pt pane is nearer, as a share, than
    // 40 pt from the top of a 200 pt pane.
    #expect(PaneEdge.nearest(to: CGPoint(x: 200, y: 90), in: rect) == .left)

    #expect(PaneEdge.left.half(of: rect) == CGRect(x: 100, y: 50, width: 400, height: 200))
    #expect(PaneEdge.right.half(of: rect) == CGRect(x: 500, y: 50, width: 400, height: 200))
    #expect(PaneEdge.top.half(of: rect) == CGRect(x: 100, y: 50, width: 800, height: 100))
    #expect(PaneEdge.bottom.half(of: rect) == CGRect(x: 100, y: 150, width: 800, height: 100))
  }
}

@Suite @MainActor struct PaneGripTests {
  private func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, in window: NSWindow)
    -> NSEvent
  {
    NSEvent.mouseEvent(
      with: type,
      location: NSPoint(x: x, y: y),
      modifierFlags: [],
      timestamp: 0,
      windowNumber: window.windowNumber,
      context: nil,
      eventNumber: 0,
      clickCount: 1,
      pressure: type == .leftMouseUp ? 0 : 1
    )!
  }

  @Test func aPressBecomesAMoveOnlyPastTheThreshold() {
    var gesture = PaneGrabGesture()
    let beforePress = gesture.drag(to: NSPoint(x: 50, y: 50))
    #expect(beforePress == .none)
    gesture.press(at: NSPoint(x: 10, y: 10))
    let short = gesture.drag(to: NSPoint(x: 12, y: 11))
    #expect(short == .none)
    #expect(!gesture.isMoving)
    let far = gesture.drag(to: NSPoint(x: 10 + PaneGrabGesture.threshold, y: 10))
    #expect(far == .began)
    let back = gesture.drag(to: NSPoint(x: 11, y: 10))
    #expect(back == .moved)
    let moved = gesture.release()
    #expect(moved)
    let again = gesture.release()
    #expect(!again)
  }

  /// The handle is the grip only for a pane that can move and has no header.
  @Test func handleShowsInTheTopStripOfAMovablePaneWithoutAHeader() {
    let presentation = TerminalPanePresentationView(canvas: NSView())
    presentation.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    #expect(presentation.grabHandle.isHidden)

    presentation.configure(
      showHeader: false, active: true, inactiveDim: .five, defaultColor: .standard)
    presentation.pointerEnteredGrabBand(true)
    #expect(presentation.grabHandle.isHidden)

    presentation.configure(
      showHeader: false, active: true, inactiveDim: .five, defaultColor: .standard, canMove: true)
    #expect(!presentation.grabHandle.isHidden)
    presentation.layoutSubtreeIfNeeded()
    #expect(abs(presentation.grabHandle.frame.midX - 200) <= 0.5)
    #expect(presentation.grabHandle.frame.maxY <= TerminalPanePresentationView.grabBandHeight)

    presentation.pointerEnteredGrabBand(false)
    #expect(presentation.grabHandle.isHidden)

    presentation.pointerEnteredGrabBand(true)
    presentation.configure(
      showHeader: true, active: true, inactiveDim: .five, defaultColor: .standard, canMove: true)
    #expect(presentation.grabHandle.isHidden)
  }

  /// A click on the handle moves nothing; a drag reports its start, every
  /// point and its end, and the handle stays out while it is held.
  @Test func handleReportsADragAndIgnoresAClick() {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    let presentation = TerminalPanePresentationView(canvas: NSView())
    presentation.frame = window.contentView!.bounds
    window.contentView!.addSubview(presentation)
    presentation.configure(
      showHeader: false, active: true, inactiveDim: .five, defaultColor: .standard, canMove: true)
    presentation.pointerEnteredGrabBand(true)
    var began = 0
    var points: [NSPoint] = []
    var ended: [NSPoint] = []
    presentation.onMove = PaneMoveCallbacks(
      began: { began += 1 },
      moved: { points.append($0) },
      ended: { ended.append($0) }
    )
    let handle = presentation.grabHandle

    handle.mouseDown(with: mouse(.leftMouseDown, 200, 290, in: window))
    handle.mouseDragged(with: mouse(.leftMouseDragged, 201, 290, in: window))
    handle.mouseUp(with: mouse(.leftMouseUp, 201, 290, in: window))
    #expect(began == 0)
    #expect(points.isEmpty)
    #expect(ended.isEmpty)

    handle.mouseDown(with: mouse(.leftMouseDown, 200, 290, in: window))
    presentation.pointerEnteredGrabBand(false)
    #expect(!handle.isHidden)
    handle.mouseDragged(with: mouse(.leftMouseDragged, 210, 280, in: window))
    handle.mouseDragged(with: mouse(.leftMouseDragged, 300, 100, in: window))
    handle.mouseUp(with: mouse(.leftMouseUp, 300, 100, in: window))
    #expect(began == 1)
    #expect(points == [NSPoint(x: 210, y: 280), NSPoint(x: 300, y: 100)])
    #expect(ended == [NSPoint(x: 300, y: 100)])
    #expect(handle.isHidden)
  }
}
