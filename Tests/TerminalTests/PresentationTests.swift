import AppKit
import Metal
import Testing
@testable import TerminalEngine
@testable import TerminalHost
@testable import TerminalUI
import TerminalInterop

@Suite enum PresentationTests {
  /// Rasterize the same device-pixel rectangles consumed by Metal. The test
  /// compares pixels, including gaps, rather than merely counting primitives.
  fileprivate static func pixels(kind: Int, width: Int = 12, height: Int = 20,
    scale: Int = 1, origin: Int = 0) -> [[Bool]] {
    var result = Array(repeating: Array(repeating: false, count: width), count: height)
    for rect in UnderlineGeometry.rectangles(kind: kind, x: origin, width: width, height: height, scale: scale) {
      for y in rect.y..<(rect.y + rect.height) {
        for x in rect.x..<(rect.x + rect.width) { result[y][x] = true }
      }
    }
    return result
  }

  @Test static func underlineStylePixels() {
    #expect(pixels(kind: 1)[17] == Array(repeating: true, count: 12))
    #expect(pixels(kind: 2)[16] == Array(repeating: true, count: 12))
    #expect(pixels(kind: 2)[17] == Array(repeating: false, count: 12))
    #expect(pixels(kind: 2)[18] == Array(repeating: true, count: 12))
    #expect(pixels(kind: 4)[17] == [true, false, true, false, true, false, true, false, true, false, true, false])
    #expect(pixels(kind: 5)[17] == [true, true, true, false, false, true, true, true, false, false, true, true])
    #expect(pixels(kind: 3)[16] == [true, false, false, false, true, false, false, false, true, false, false, false])
    #expect(Set((1...5).map { pixels(kind: $0).flatMap { $0 }.map { $0 ? "1" : "0" }.joined() }).count == 5)
  }

  @Test static func wideAndRetinaUnderlinePixels() {
    for kind in 1...5 {
      let wide = pixels(kind: kind, width: 38, height: 40, scale: 2)
      let left = pixels(kind: kind, width: 19, height: 40, scale: 2)
      let right = pixels(kind: kind, width: 19, height: 40, scale: 2, origin: 19)
      #expect(zip(wide, zip(left, right)).allSatisfy { full, halves in full == halves.0 + halves.1 },
        "a wide-cell decoration has no seam or restarted pattern")
      #expect(wide.contains { $0.contains(true) })
      #expect(wide.prefix(28).allSatisfy { !$0.contains(true) })
    }
  }

  @Test static func blinkOnlySchedulesRelevantRequests() {
    for shape in [0, 2, 4, 6] {
      let state = TerminalBlinkPresentation(now: 0.75, cursorShape: shape, cursor: true, text: false)
      #expect(state.cursorVisible && state.nextDeadline == nil)
    }
    for shape in [1, 3, 5] {
      let state = TerminalBlinkPresentation(now: 0.75, cursorShape: shape, cursor: true, text: false)
      #expect(!state.cursorVisible && state.textVisible && state.nextDeadline == 1)
    }
    let text = TerminalBlinkPresentation(now: 1.25, cursorShape: 0, cursor: false, text: true)
    #expect(text.textVisible && text.nextDeadline == 1.5)
    let idle = TerminalBlinkPresentation(now: 1.75, cursorShape: 1, cursor: false, text: false)
    #expect(idle.nextDeadline == nil)
    // A cursor that moved at 1.7 is drawn at 1.75 and next changes at 2.2;
    // blinking text beside it stays on the shared clock and is hidden.
    let moved = TerminalBlinkPresentation(now: 1.75, cursorEpoch: 1.7, cursorShape: 1, cursor: true, text: true)
    #expect(moved.cursorVisible && !moved.textVisible && moved.nextDeadline == 2)
    let later = TerminalBlinkPresentation(now: 2.25, cursorEpoch: 1.7, cursorShape: 1, cursor: true, text: false)
    #expect(!later.cursorVisible && later.nextDeadline == 2.7)
  }

  // On the main actor, where the wake fires: its timers cannot run between two lines here.
  @Test @MainActor static func oneBlinkWakeIsPendingAndFiresOnce() async {
    let wake = BlinkWake()
    var fired = 0
    wake.schedule(10, now: 9.99) { fired += 1 }
    wake.schedule(10, now: 9.995) { fired += 100 }
    _ = await TestEnvironment.wait { fired != 0 }
    #expect(fired == 1, "asking again for the scheduled deadline keeps the first timer")
    wake.schedule(20, now: 19.99) { fired += 1 }
    wake.cancel()
    wake.schedule(30, now: 29.999) { fired += 10 }
    _ = await TestEnvironment.wait { fired >= 11 }
    #expect(fired == 11, "a cancelled wake never fires")
  }

  @Test static func scrollRequestsSurviveOutputUnderAPinnedViewport() {
    var viewport = ViewportPresentation()
    viewport.reset(offset: 10)
    #expect(viewport.scroll(delta: 30, lineHeight: 20, maximum: 100) == 2)
    viewport.awaitScroll(now: 0)
    #expect(viewport.pending == 12)
    // Output arrives before the scroll is applied: the pinned offset grows.
    viewport.publish(offset: 11, pinnedGrowth: 1, now: 0.01)
    #expect(viewport.pending == 13 && viewport.anchor == 13 && viewport.fraction == -0.5)
    viewport.publish(offset: 13, pinnedGrowth: 0, now: 0.02)
    #expect(viewport.pending == nil && viewport.anchor == 13 && viewport.fraction == -0.5)
    // Scroll and output in the same publication.
    #expect(viewport.scroll(delta: 20, lineHeight: 20, maximum: 100) == 1)
    viewport.awaitScroll(now: 1)
    viewport.publish(offset: 16, pinnedGrowth: 2, now: 1.01)
    #expect(viewport.pending == nil && viewport.anchor == 16)
    // Full history hides the growth; the wait ends by time instead of never.
    #expect(viewport.scroll(delta: 20, lineHeight: 20, maximum: 100) == 1)
    viewport.awaitScroll(now: 2)
    viewport.publish(offset: 19, pinnedGrowth: 0, now: 2.1)
    #expect(viewport.pending == 17, "an unexpected offset does not overwrite a fresh request")
    viewport.publish(offset: 19, pinnedGrowth: 0, now: 2.3)
    #expect(viewport.pending == nil && viewport.anchor == 19)
    // A request for the tail is not moved by growth.
    viewport.reset(offset: 1)
    #expect(viewport.scroll(delta: -20, lineHeight: 20, maximum: 100) == -1)
    viewport.awaitScroll(now: 3)
    viewport.publish(offset: 0, pinnedGrowth: 1, now: 3.01)
    #expect(viewport.pending == nil && viewport.anchor == 0)
  }

  @Test static func rowCrossingHoldsThePresentedFractionUntilItsSnapshot() {
    var viewport = ViewportPresentation()
    viewport.reset(offset: 5)
    #expect(viewport.scroll(delta: -12, lineHeight: 16, maximum: 100) == 0)
    #expect(viewport.presentedFraction == -0.75)
    // Crossing the row: the rows on screen are still the old ones.
    #expect(viewport.scroll(delta: -6, lineHeight: 16, maximum: 100) == -1)
    viewport.awaitScroll(now: 0)
    #expect(viewport.fraction == -0.125)
    #expect(viewport.presentedFraction == -0.75, "the old rows do not jump back to the row edge")
    // More movement, and a second crossing, before the snapshot arrives.
    #expect(viewport.scroll(delta: -2, lineHeight: 16, maximum: 100) == 0)
    #expect(viewport.scroll(delta: -16, lineHeight: 16, maximum: 100) == -1)
    viewport.awaitScroll(now: 0.001)
    #expect(viewport.presentedFraction == -0.75)
    viewport.publish(offset: 3, pinnedGrowth: 0, now: 0.01)
    #expect(viewport.pending == nil && viewport.fraction == -0.25)
    #expect(viewport.presentedFraction == -0.25)
  }

  @Test static func fractionalScrollAndGeometryAreInverse() {
    var viewport = ViewportPresentation()
    #expect(viewport.scroll(delta: 5, lineHeight: 20, maximum: 10) == 1)
    #expect(viewport.anchor == 1 && viewport.fraction == -0.75)
    #expect(viewport.scroll(delta: 10, lineHeight: 20, maximum: 10) == 0)
    #expect(viewport.fraction == -0.25)
    let geometry = ViewportGeometry(inset: 8, cellWidth: 10, cellHeight: 20, offset: -5)
    for row in 0..<5 {
      let rect = geometry.rect(row: row, column: 3, cells: 2)
      #expect(geometry.row(at: rect.midY) == row)
      #expect(geometry.column(at: rect.minX + 1) == 3)
      #expect(rect.width == 20)
    }
    #expect(geometry.row(at: 25) == 1, "selection/link hits follow the translated row boundary")
    #expect(viewport.scroll(delta: -15, lineHeight: 20, maximum: 10) == -1)
    #expect(viewport.position == 0 && viewport.fraction == 0)
    #expect(viewport.scroll(delta: 1_000_000, lineHeight: 20, maximum: 10) == 10)
    #expect(viewport.fraction == 0)
    viewport.reset(offset: 3)
    _ = viewport.scroll(delta: -5, lineHeight: 20, maximum: 10)
    viewport.reconcile(offset: 4)
    #expect(viewport.position == 3.75 && viewport.anchor == 4)
  }

  @Test static func failedSubmissionQuiescesUntilNewDemand() {
    var gate = RendererFailureGate()
    gate.failed(submittedGeneration: 1, currentGeneration: 1)
    #expect(gate.blocked)
    gate.requested()
    #expect(!gate.blocked)
    gate.failed(submittedGeneration: 1, currentGeneration: 2)
    #expect(!gate.blocked, "an older failed frame cannot suppress a new view request")
    gate.finished(.staleDrawable, submittedGeneration: 2, currentGeneration: 2)
    #expect(gate.blocked, "a size-mismatched drawable waits for a new request instead of spinning")
    gate.requested()
    #expect(!gate.blocked)
    gate.finished(.staleDrawable, submittedGeneration: 2, currentGeneration: 3)
    #expect(!gate.blocked, "an older stale drawable cannot suppress a newer request")
    gate.finished(.failed, submittedGeneration: 3, currentGeneration: 3)
    #expect(gate.blocked)
  }

  @Test static func surfacePresentationGateAdmitsThreeAndRecoversOnVisibility() {
    var gate = SurfacePresentationGate()
    #expect(gate.canAcquireDrawable)
    gate.submitted(1)
    gate.submitted(2)
    #expect(gate.canAcquireDrawable, "two unpresented frames still leave the third drawable")
    gate.submitted(3)
    #expect(!gate.canAcquireDrawable, "three unpresented frames pause drawable acquisition")
    let freedFirst = gate.presented(1)
    #expect(freedFirst)
    #expect(gate.canAcquireDrawable, "displaying one frame frees a slot")
    gate.submitted(4)
    #expect(!gate.canAcquireDrawable)
    // If macOS stops displaying frames, becoming visible resets the gate, and
    // stale presented callbacks from before the reset cannot underflow newer frames.
    gate.becameVisible()
    #expect(gate.canAcquireDrawable)
    gate.submitted(5)
    let ignoredStale = gate.presented(2)
    #expect(!ignoredStale, "stale presentation after visibility reset is ignored")
    #expect(gate.unpresented == [5])
    let freedFailed = gate.failed(5)
    #expect(freedFailed)
    #expect(gate.unpresented.isEmpty)
  }

  @Test static func overscanPreservesViewportAndActionProofs() throws {
    let core = try #require(helge_terminal_create(8, 2))
    defer { helge_terminal_destroy(core) }
    SnapshotBridgeTests.feed(core, "first\r\nsecond\r\nthird\r\nfourth")
    let base = try #require(SnapshotBridge.read(core, scroll: 1, now: 0).snapshot)
    let expanded = base.includingPresentationOverscan()
    #expect(base.rows.count == 2 && expanded.rows.count == 3)
    #expect(expanded.rows.prefix(2).elementsEqual(base.rows))
    #expect(expanded.selectionPresentation?.rows.count == 3)
    let hit = try #require(expanded.selectionHit(row: 2, boundary: 1))
    #expect(hit.rowID == expanded.rows[2].id && hit.rowRevision == expanded.rows[2].revision)
    #expect(expanded.rows[2].cells.prefix(6).map(\.text).joined() == "fourth")
    #expect(expanded.includingPresentationOverscan().rows.count == 3, "guard expansion is idempotent")
    let tail = try #require(SnapshotBridge.read(core, scroll: 0, now: 0).snapshot)
    #expect(tail.presentationOverscan == nil)
    // Further back, a second row covers the view below its last whole row.
    let deeper = try #require(SnapshotBridge.read(core, scroll: 2, now: 0).snapshot)
    let both = deeper.includingPresentationOverscan()
    #expect(deeper.rows.count == 2 && deeper.presentationOverscan?.rows.count == 2)
    #expect(both.rows.map { $0.cells.prefix(6).map(\.text).joined().trimmingCharacters(in: .whitespaces) }
      == ["first", "second", "third", "fourth"])
    #expect(both.selectionPresentation?.rows.count == 4)
    let last = try #require(both.selectionHit(row: 3, boundary: 1))
    #expect(last.rowID == both.rows[3].id && last.rowRevision == both.rows[3].revision)
  }

  @Test static func fastRenderBridgeDeduplicatesAndInvalidates() throws {
    let core = try #require(helge_terminal_create(8, 2))
    defer { helge_terminal_destroy(core) }
    SnapshotBridgeTests.feed(core, "hi")
    let first = try #require(SnapshotBridge.read(core, scroll: 0, now: 0).snapshot)

    let bridge = FastRenderBridge()
    var dispatched: [RenderRequest] = []
    bridge.attach { dispatched.append($0) }

    let style = FastRenderBridge.GeometryStyle(
      width: 160, height: 80, inset: 0, cellWidth: 10, cellHeight: 20,
      fontSize: 14, focused: true, colors: .standard, fontFamily: nil,
      ligatures: false, backingScale: 2, cursorStyle: nil)

    // No template yet: fast path declines and main-thread update must submit.
    #expect(!bridge.submitImmediate(first))
    #expect(bridge.updateAndShouldSubmit(
      style: style, snapshot: first, cursorVisible: true, textVisible: true, cursorShape: first.cursor.shape))

    // Matching tail-following snapshot submits directly; main-thread redraw deduplicates it.
    SnapshotBridgeTests.feed(core, "!")
    let second = try #require(SnapshotBridge.read(core, scroll: 0, now: 0).snapshot)
    #expect(bridge.submitImmediate(second))
    #expect(dispatched.count == 1 && dispatched[0].snapshot.revision == second.revision)
    #expect(!bridge.updateAndShouldSubmit(
      style: style, snapshot: second, cursorVisible: true, textVisible: true, cursorShape: second.cursor.shape))

    // Blink phase or style change on main thread forces a fresh submit.
    SnapshotBridgeTests.feed(core, "?")
    let third = try #require(SnapshotBridge.read(core, scroll: 0, now: 0).snapshot)
    #expect(bridge.submitImmediate(third))
    #expect(bridge.updateAndShouldSubmit(
      style: style, snapshot: third, cursorVisible: false, textVisible: true, cursorShape: third.cursor.shape))

    // Alternate-screen transition or scrolled-back snapshot falls back to main thread.
    SnapshotBridgeTests.feed(core, "\u{1b}[?1049h")
    let alt = try #require(SnapshotBridge.read(core, scroll: 0, now: 0).snapshot)
    #expect(!bridge.submitImmediate(alt))

    // clearTemplate() and detach() both disable direct submission.
    bridge.clearTemplate()
    #expect(!bridge.submitImmediate(third))
    #expect(bridge.updateAndShouldSubmit(
      style: style, snapshot: third, cursorVisible: true, textVisible: true, cursorShape: third.cursor.shape))
    bridge.detach()
    #expect(!bridge.submitImmediate(third))
  }

}

#if GLYPH_RESIDENCY_TESTING
/// Offscreen Metal tests share the explicit driver-probe gate with residency
/// tests. CPU presentation geometry remains in PresentationTests.
@Suite(.serialized) enum PresentationMetalTests {
  private static func render(_ request: RenderRequest, using rendering: TerminalRendering) async -> [UInt8]? {
    await withCheckedContinuation { continuation in
      rendering.renderPixelsForTesting(request) { continuation.resume(returning: $0) }
    }
  }

  @Test static func metalUnderlinesMatchColoredWideAndRetinaPixels() async throws {
    try #require(MTLCreateSystemDefaultDevice() != nil, "the local Metal gate requires a real GPU")
    let rendering = try TerminalRendering()
    let core = try #require(helge_terminal_create(2, 1))
    defer { helge_terminal_destroy(core) }
    for scale in [1, 2] {
      let width = 12 * scale
      let height = 20 * scale
      for kind in 1...5 {
        SnapshotBridgeTests.feed(core,
          "\u{1b}[2J\u{1b}[H\u{1b}]11;#000000\u{7}\u{1b}[0;38;2;0;0;0;48;2;0;0;0;58;2;255;0;0;4:\(kind)m猫")
        let snapshot = try #require(SnapshotBridge.read(core, scroll: 0, now: 0).snapshot)
        let request = RenderRequest(snapshot: snapshot, width: width * 2, height: height,
          inset: 0, cellWidth: width, cellHeight: height, fontSize: CGFloat(14 * scale),
          focused: true, linkUnderline: [], backingScale: scale, cursorVisible: false)
        let result = try #require(await render(request, using: rendering))
        let expected = PresentationTests.pixels(kind: kind, width: width * 2, height: height, scale: scale)
        for y in 0..<height {
          for x in 0..<(width * 2) {
            let offset = (y * width * 2 + x) * 4
            #expect(result[offset] == 0 && result[offset + 1] == 0)
            #expect(result[offset + 2] == (expected[y][x] ? 255 : 0),
              "style \(kind), scale \(scale), pixel \(x),\(y)")
          }
        }
      }
    }
  }

  /// Scaled text (OSC 66) is one enlarged glyph, drawn a row of its block at
  /// a time: together the slices are the letter at twice the size.
  @Test static func scaledTextIsDrawnAcrossItsRows() async throws {
    try #require(MTLCreateSystemDefaultDevice() != nil, "the local Metal gate requires a real GPU")
    let rendering = try TerminalRendering()
    let core = try #require(helge_terminal_create(4, 2))
    defer { helge_terminal_destroy(core) }
    SnapshotBridgeTests.feed(core, "\u{1b}]11;#000000\u{7}\u{1b}[38;2;255;255;255m\u{1b}]66;s=2;A\u{7}")
    let snapshot = try #require(SnapshotBridge.read(core, scroll: 0, now: 0).snapshot)
    let cellWidth = 12, cellHeight = 20, width = cellWidth * 4, height = cellHeight * 2
    let request = RenderRequest(snapshot: snapshot, width: width, height: height, inset: 0,
      cellWidth: cellWidth, cellHeight: cellHeight, fontSize: 14, focused: true, linkUnderline: [],
      cursorVisible: false)
    // The glyph is rasterized off the render queue: draw until it is there.
    var result: [UInt8] = []
    for _ in 0..<400 {
      result = try #require(await render(request, using: rendering))
      if stride(from: 2, to: result.count, by: 4).contains(where: { result[$0] > 200 }) { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    let letter = TerminalFont.rasterize("A", font: TerminalFont.core(size: 28), width: cellWidth * 2,
      height: height, topInset: 4)
    var inked = [0, 0]
    for y in 0..<height {
      for x in 0..<width {
        let coverage = x < cellWidth * 2 ? letter.pixels[(y * cellWidth * 2 + x) * 4 + 3] : 0
        let drawn = result[(y * width + x) * 4 + 2]
        if coverage > 240 { inked[y / cellHeight] += 1 }
        if coverage > 240 { #expect(drawn > 200, "ink missing at \(x),\(y)") }
        if coverage < 8 { #expect(drawn < 64, "stray ink at \(x),\(y)") }
      }
    }
    #expect(inked[0] > 10 && inked[1] > 10, "the letter spans both rows: \(inked)")

    // Half-size text keeps its own width: two letters fill one cell, and a
    // right-aligned one sits at the right edge of its block.
    SnapshotBridgeTests.feed(core, "\u{1b}[2J\u{1b}[H\u{1b}]66;n=1:d=2:w=1;AA\u{7}\u{1b}]66;s=2:w=1:n=1:d=2:h=1;A\u{7}")
    let small = RenderRequest(snapshot: try #require(SnapshotBridge.read(core, scroll: 0, now: 0).snapshot),
      width: width, height: height, inset: 0, cellWidth: cellWidth, cellHeight: cellHeight, fontSize: 14,
      focused: true, linkUnderline: [], cursorVisible: false)
    func ink(_ columns: Range<Int>) -> Int {
      (0..<height).reduce(0) { total, y in total + columns.filter { result[(y * width + $0) * 4 + 2] > 128 }.count }
    }
    for _ in 0..<400 {
      result = try #require(await render(small, using: rendering))
      if ink(0..<cellWidth) > 0 && ink(cellWidth..<(cellWidth * 3)) > 0 { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(ink(0..<(cellWidth / 2)) > 0 && ink((cellWidth / 2)..<cellWidth) > 0, "two half-size letters in one cell")
    #expect(ink(cellWidth..<(cellWidth * 2)) == 0 && ink((cellWidth * 2)..<(cellWidth * 3)) > 0, "right-aligned")
  }

  /// A selection that holds one row of a block highlights all of it, and
  /// text too wide for its block is drawn smaller, inside it.
  @Test static func scaledTextIsHighlightedWholeAndShrinksToFit() async throws {
    try #require(MTLCreateSystemDefaultDevice() != nil, "the local Metal gate requires a real GPU")
    let rendering = try TerminalRendering()
    let terminal = try #require(HeadlessTerminal(columns: 6, rows: 2))
    terminal.feed("\u{1b}]11;#000000\u{7}\u{1b}[38;2;255;255;255m\u{1b}]66;s=2;A\u{7}\u{1b}]66;w=1;MMMM\u{7}")
    let screen = try #require(terminal.screen())
    var progress = terminal.select(from: try #require(screen.selectionPoint(row: 1, column: 0)),
      to: try #require(screen.selectionPoint(row: 1, column: 1)))
    while progress == .pending { progress = terminal.advanceSelection() }
    let snapshot = try #require(terminal.core.snapshotValue(scroll: 0, now: 0).snapshot)
    let cellWidth = 12, cellHeight = 20, width = cellWidth * 6
    let request = RenderRequest(snapshot: snapshot, width: width, height: cellHeight * 2, inset: 0,
      cellWidth: cellWidth, cellHeight: cellHeight, fontSize: 14, focused: true, linkUnderline: [],
      cursorVisible: false)
    var result: [UInt8] = []
    func lit(_ columns: Range<Int>, _ rows: Range<Int>) -> Int {
      rows.reduce(0) { total, y in total + columns.filter { result[(y * width + $0) * 4 + 2] > 128 }.count }
    }
    for _ in 0..<400 {
      result = try #require(await render(request, using: rendering))
      if lit((cellWidth * 2)..<(cellWidth * 3), 0..<cellHeight) > 0 { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    // The corner of the block's first row, which the selection did not touch.
    #expect(Array(result[4..<7]) != [0, 0, 0], "the whole block is highlighted")
    #expect(Array(result[((cellWidth * 5) * 4)..<((cellWidth * 5) * 4 + 3)]) == [0, 0, 0])
    #expect(lit((cellWidth * 2)..<(cellWidth * 3), 0..<cellHeight) > 0, "four letters, in the one cell")
    #expect(lit((cellWidth * 3)..<(cellWidth * 6), 0..<(cellHeight * 2)) == 0, "and nowhere else")
  }

  /// Partial blocks (OSC 66 x, y, c, r) render the exact same pixels as the
  /// corresponding cells of the complete block, and a standalone partial block
  /// keeps its ink and cursor highlight strictly inside its placed cells.
  @Test static func partialScaledBlocksMatchCompleteRender() async throws {
    try #require(MTLCreateSystemDefaultDevice() != nil, "the local Metal gate requires a real GPU")
    let rendering = try TerminalRendering()
    let cellWidth = 12, cellHeight = 20, cols = 4, rows = 2
    let width = cellWidth * cols, height = cellHeight * rows

    func renderTerminal(_ output: String) async throws -> [UInt8] {
      let terminal = try #require(HeadlessTerminal(columns: cols, rows: rows))
      terminal.feed("\u{1b}]11;#000000\u{7}\u{1b}[38;2;255;255;255m" + output)
      let snapshot = try #require(terminal.core.snapshotValue(scroll: 0, now: 0).snapshot)
      let request = RenderRequest(snapshot: snapshot, width: width, height: height, inset: 0,
        cellWidth: cellWidth, cellHeight: cellHeight, fontSize: 14, focused: true, linkUnderline: [],
        cursorVisible: false)
      var pixels: [UInt8] = []
      for _ in 0..<400 {
        pixels = try #require(await render(request, using: rendering))
        if stride(from: 2, to: pixels.count, by: 4).contains(where: { pixels[$0] > 200 }) { break }
        try await Task.sleep(for: .milliseconds(10))
      }
      return pixels
    }

    let whole = try await renderTerminal("\u{1b}]66;s=2;A\u{7}")
    let assembled = try await renderTerminal(
      "\u{1b}[1;1H\u{1b}]66;s=2:w=1:x=0:y=0:c=1:r=1;A\u{7}"
        + "\u{1b}[1;2H\u{1b}]66;s=2:w=1:x=1:y=0:c=1:r=1;A\u{7}"
        + "\u{1b}[2;1H\u{1b}]66;s=2:w=1:x=0:y=1:c=1:r=1;A\u{7}"
        + "\u{1b}[2;2H\u{1b}]66;s=2:w=1:x=1:y=1:c=1:r=1;A\u{7}")
    #expect(assembled == whole, "four 1x1 partial blocks must render identically to the complete 2x2 block")

    // Standalone bottom-right quadrant (x=1, y=1, c=1, r=1) at cell (0, 0).
    let corner = try await renderTerminal("\u{1b}[1;1H\u{1b}]66;s=2:w=1:x=1:y=1:c=1:r=1;A\u{7}")
    var cornerInk = 0, strayInk = 0
    for y in 0..<height {
      for x in 0..<width {
        let drawn = corner[(y * width + x) * 4 + 2]
        if x < cellWidth && y < cellHeight {
          let expected = whole[((y + cellHeight) * width + (x + cellWidth)) * 4 + 2]
          #expect(abs(Int(drawn) - Int(expected)) <= 2, "corner pixel mismatch at \(x),\(y)")
          if drawn > 128 { cornerInk += 1 }
        } else if drawn > 8 {
          strayInk += 1
        }
      }
    }
    #expect(cornerInk > 5 && strayInk == 0, "cornerInk=\(cornerInk) strayInk=\(strayInk)")
  }

  @Test static func metalFractionalViewportClipsGuardRowAndBlinkHidesInk() async throws {
    try #require(MTLCreateSystemDefaultDevice() != nil, "the local Metal gate requires a real GPU")
    let rendering = try TerminalRendering()
    let core = try #require(helge_terminal_create(2, 2))
    defer { helge_terminal_destroy(core) }
    SnapshotBridgeTests.feed(core,
      "\u{1b}]11;#000000\u{7}\u{1b}[48;2;255;0;0m  \r\n\u{1b}[48;2;0;255;0m  \r\n\u{1b}[48;2;0;0;255m  ")
    let snapshot = try #require(SnapshotBridge.read(core, scroll: 1, now: 0).snapshot)
    let request = RenderRequest(snapshot: snapshot.includingPresentationOverscan(), width: 20, height: 40,
      inset: 0, cellWidth: 10, cellHeight: 20, fontSize: 14, focused: true,
      linkUnderline: [], cursorVisible: false, scrollOffsetPixels: -5, viewportRows: 2)
    let result = try #require(await render(request, using: rendering))
    func pixel(_ y: Int) -> [UInt8] { Array(result[(y * 20 * 4)..<(y * 20 * 4 + 3)]) }
    #expect(pixel(0) == [0, 0, 255] && pixel(14) == [0, 0, 255])
    #expect(pixel(15) == [0, 255, 0] && pixel(34) == [0, 255, 0])
    #expect(pixel(35) == [255, 0, 0] && pixel(39) == [255, 0, 0])
    // A view taller than its rows shows the rows that follow in the remainder,
    // at rest and while translated, and nothing beyond the granted pixels.
    let tall = try #require(helge_terminal_create(2, 1))
    defer { helge_terminal_destroy(tall) }
    SnapshotBridgeTests.feed(tall,
      "\u{1b}]11;#000000\u{7}\u{1b}[48;2;255;0;0m  \r\n\u{1b}[48;2;0;255;0m  \r\n\u{1b}[48;2;0;0;255m  ")
    let scrolled = try #require(SnapshotBridge.read(tall, scroll: 2, now: 0).snapshot)
    for (offset, greenStart, blueStart) in [(0, 20, 40), (-15, 5, 25)] {
      let remainder = RenderRequest(snapshot: scrolled.includingPresentationOverscan(), width: 20, height: 40,
        inset: 0, cellWidth: 10, cellHeight: 20, fontSize: 14, focused: true,
        linkUnderline: [], cursorVisible: false, scrollOffsetPixels: Float(offset), viewportRows: 1,
        viewportOverscanPixels: 12)
      let pixels = try #require(await render(remainder, using: rendering))
      func color(_ y: Int) -> [UInt8] { Array(pixels[(y * 20 * 4)..<(y * 20 * 4 + 3)]) }
      for y in 0..<40 {
        let expected: [UInt8] = y >= 32 ? [0, 0, 0] : y >= blueStart ? [255, 0, 0] : y >= greenStart ? [0, 255, 0] : [0, 0, 255]
        #expect(color(y) == expected, "offset \(offset), row \(y)")
      }
    }
    SnapshotBridgeTests.feed(core, "\u{1b}[0m\u{1b}[2J\u{1b}[H\u{1b}[5;38;2;255;0;0m█")
    let blinking = try #require(SnapshotBridge.read(core, scroll: 0, now: 0).snapshot)
    let hidden = RenderRequest(snapshot: blinking, width: 20, height: 40, inset: 0,
      cellWidth: 10, cellHeight: 20, fontSize: 14, focused: true, linkUnderline: [],
      cursorVisible: false, textVisible: false)
    let hiddenPixels = try #require(await render(hidden, using: rendering))
    #expect(stride(from: 0, to: hiddenPixels.count, by: 4).allSatisfy {
      hiddenPixels[$0] == 0 && hiddenPixels[$0 + 1] == 0 && hiddenPixels[$0 + 2] == 0
    })
  }
}
#endif
