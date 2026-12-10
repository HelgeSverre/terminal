import CoreGraphics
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
