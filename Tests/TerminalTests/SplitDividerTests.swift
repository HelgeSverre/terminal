import AppKit
import Testing
@testable import TerminalApp

@Suite @MainActor struct SplitDividerTests {
  /// The divider stays one point thin on screen; the area that starts a
  /// resize reaches into both neighbouring panes along the resize axis only.
  @Test func grabAreaIsWiderThanTheDrawnDivider() {
    let margin = TerminalSplitView.dividerGrabMargin
    #expect(margin > 0)

    let columns = TerminalSplitView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), vertical: true)
    #expect(columns.dividerThickness == 1)
    let upright = NSRect(x: 200, y: 0, width: 1, height: 300)
    #expect(
      columns.splitView(columns, effectiveRect: upright, forDrawnRect: upright, ofDividerAt: 0)
        == NSRect(x: 200 - margin, y: 0, width: 1 + 2 * margin, height: 300)
    )

    let rows = TerminalSplitView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), vertical: false)
    let level = NSRect(x: 0, y: 150, width: 400, height: 1)
    #expect(
      rows.splitView(rows, effectiveRect: level, forDrawnRect: level, ofDividerAt: 0)
        == NSRect(x: 0, y: 150 - margin, width: 400, height: 1 + 2 * margin)
    )
  }

  /// In a laid-out split, a press inside the grab area goes to the split
  /// view and not to the pane beneath it.
  @Test func pressesBesideTheDividerReachTheSplitView() throws {
    let margin = TerminalSplitView.dividerGrabMargin
    let split = TerminalSplitView(frame: NSRect(x: 0, y: 0, width: 401, height: 300), vertical: true)
    let left = NSView(frame: .zero)
    let right = NSView(frame: .zero)
    split.addArrangedSubview(left)
    split.addArrangedSubview(right)
    let window = NSWindow(
      contentRect: split.frame,
      styleMask: .borderless,
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    window.contentView = split
    defer { window.contentView = nil; window.close() }
    split.layoutSubtreeIfNeeded()
    split.setPosition(200, ofDividerAt: 0)
    split.layoutSubtreeIfNeeded()

    let grab = try #require(split.dividerGrabRects.first)
    #expect(split.dividerGrabRects.count == 1)
    #expect(grab == NSRect(x: 200 - margin, y: 0, width: 1 + 2 * margin, height: 300))
    #expect(split.hitTest(NSPoint(x: 200 - margin + 1, y: 150)) === split)
    #expect(split.hitTest(NSPoint(x: 200 + margin, y: 150)) === split)
    #expect(split.hitTest(NSPoint(x: 200 - margin - 2, y: 150)) === left)
    #expect(split.hitTest(NSPoint(x: 201 + margin + 2, y: 150)) === right)
  }
}
