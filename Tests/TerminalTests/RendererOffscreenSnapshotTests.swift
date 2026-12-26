#if GLYPH_RESIDENCY_TESTING
import CoreGraphics
import Metal
import Testing
@testable import TerminalEngine
@testable import TerminalHost
@testable import TerminalUI
import TerminalInterop

@Suite(.serialized) enum RendererOffscreenSnapshotTests {
  private static func renderPixels(
    _ request: RenderRequest, waitForGlyphs: Bool, using rendering: TerminalRendering
  ) async -> [UInt8]? {
    await withCheckedContinuation { continuation in
      rendering.renderOffscreenPixels(request, waitForGlyphs: waitForGlyphs) {
        continuation.resume(returning: $0)
      }
    }
  }

  private static func renderImage(
    _ request: RenderRequest, using rendering: TerminalRendering
  ) async -> CGImage? {
    await withCheckedContinuation { continuation in
      rendering.renderOffscreenImage(request) { continuation.resume(returning: $0) }
    }
  }

  private static func rgbaPixels(from image: CGImage) -> [UInt8]? {
    let width = image.width
    let height = image.height
    var rgba = [UInt8](repeating: 0, count: width * height * 4)
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(
        data: &rgba, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
      )
    else { return nil }
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return rgba
  }

  private static func litPixelCount(
    in bytes: [UInt8], width: Int, columns: Range<Int>, rows: Range<Int>,
    redOffset: Int, greenOffset: Int, blueOffset: Int
  ) -> Int {
    rows.reduce(0) { total, y in
      total + columns.filter { x in
        let offset = (y * width + x) * 4
        return bytes[offset + redOffset] > 180
          && bytes[offset + greenOffset] > 180
          && bytes[offset + blueOffset] > 180
      }.count
    }
  }

  @Test static func offscreenImageRendersTextAndColoredBackground() async throws {
    try #require(MTLCreateSystemDefaultDevice() != nil, "the local Metal gate requires a real GPU")
    let rendering = try TerminalRendering()
    let core = try #require(helge_terminal_create(12, 2))
    defer { helge_terminal_destroy(core) }
    SnapshotBridgeTests.feed(
      core,
      "\u{1b}]11;#112233\u{7}\u{1b}[38;2;255;255;255mHello\u{1b}[0m\r\n\u{1b}[48;2;255;0;0m  \u{1b}[48;2;0;0;255m  "
    )
    let snapshot = try #require(SnapshotBridge.read(core, scroll: 0, now: 0).snapshot)
    let cellWidth = 10, cellHeight = 20
    let width = cellWidth * 12, height = cellHeight * 2
    let request = RenderRequest(
      snapshot: snapshot, width: width, height: height, inset: 0,
      cellWidth: cellWidth, cellHeight: cellHeight, fontSize: 14,
      focused: true, linkUnderline: [], cursorVisible: false)

    let image = try #require(await renderImage(request, using: rendering))
    #expect(image.width == width)
    #expect(image.height == height)
    let rgba = try #require(rgbaPixels(from: image))

    // Unpainted cell on row 1 matches #112233.
    let bgOffset = ((cellHeight + cellHeight / 2) * width + cellWidth * 8) * 4
    #expect(abs(Int(rgba[bgOffset]) - 0x11) <= 2)
    #expect(abs(Int(rgba[bgOffset + 1]) - 0x22) <= 2)
    #expect(abs(Int(rgba[bgOffset + 2]) - 0x33) <= 2)

    // Colored background blocks preserve red vs blue ordering.
    let redOffset = ((cellHeight + cellHeight / 2) * width + cellWidth / 2) * 4
    #expect(rgba[redOffset] > 245 && rgba[redOffset + 1] < 10 && rgba[redOffset + 2] < 10)
    let blueOffset = ((cellHeight + cellHeight / 2) * width + cellWidth * 2 + cellWidth / 2) * 4
    #expect(rgba[blueOffset] < 10 && rgba[blueOffset + 1] < 10 && rgba[blueOffset + 2] > 245)

    // Single renderOffscreenImage call waits for missing glyphs across the word.
    let startInk = litPixelCount(
      in: rgba, width: width, columns: 0..<(cellWidth * 2), rows: 0..<cellHeight,
      redOffset: 0, greenOffset: 1, blueOffset: 2)
    let endInk = litPixelCount(
      in: rgba, width: width, columns: (cellWidth * 3)..<(cellWidth * 5), rows: 0..<cellHeight,
      redOffset: 0, greenOffset: 1, blueOffset: 2)
    #expect(startInk > 5, "expected rasterized ink in start of 'Hello', got \(startInk)")
    #expect(endInk > 5, "expected rasterized ink in end of 'Hello', got \(endInk)")
  }

  @Test static func offscreenPixelsWaitsForMultipleGlyphsAndPreservesBGRA() async throws {
    try #require(MTLCreateSystemDefaultDevice() != nil, "the local Metal gate requires a real GPU")
    let rendering = try TerminalRendering()
    let core = try #require(helge_terminal_create(12, 2))
    defer { helge_terminal_destroy(core) }
    SnapshotBridgeTests.feed(
      core,
      "\u{1b}]11;#000000\u{7}\u{1b}[38;2;255;255;255mHello World\u{1b}[0m\r\n\u{1b}[48;2;255;0;0m  "
    )
    let snapshot = try #require(SnapshotBridge.read(core, scroll: 0, now: 0).snapshot)
    let cellWidth = 10, cellHeight = 20
    let width = cellWidth * 12, height = cellHeight * 2
    let request = RenderRequest(
      snapshot: snapshot, width: width, height: height, inset: 0,
      cellWidth: cellWidth, cellHeight: cellHeight, fontSize: 14,
      focused: true, linkUnderline: [], cursorVisible: false)

    let bgra = try #require(await renderPixels(request, waitForGlyphs: true, using: rendering))
    #expect(bgra.count == width * height * 4)

    // BGRA byte order: red block has B=0, G=0, R=255.
    let redOffset = ((cellHeight + cellHeight / 2) * width + cellWidth / 2) * 4
    #expect(bgra[redOffset] < 10 && bgra[redOffset + 1] < 10 && bgra[redOffset + 2] > 245)

    // Later columns ("World") must also be rasterized, not left blank after the first glyph.
    let worldInk = litPixelCount(
      in: bgra, width: width, columns: (cellWidth * 6)..<(cellWidth * 11), rows: 0..<cellHeight,
      redOffset: 2, greenOffset: 1, blueOffset: 0)
    #expect(worldInk > 10, "expected rasterized ink in 'World', got \(worldInk)")
  }

  @Test static func offscreenReturnsNilForZeroDimensions() async throws {
    try #require(MTLCreateSystemDefaultDevice() != nil, "the local Metal gate requires a real GPU")
    let rendering = try TerminalRendering()
    let core = try #require(helge_terminal_create(2, 1))
    defer { helge_terminal_destroy(core) }
    SnapshotBridgeTests.feed(core, "hi")
    let snapshot = try #require(SnapshotBridge.read(core, scroll: 0, now: 0).snapshot)

    let zeroWidth = RenderRequest(
      snapshot: snapshot, width: 0, height: 20, inset: 0,
      cellWidth: 10, cellHeight: 20, fontSize: 14, focused: true, linkUnderline: [])
    let zeroHeight = RenderRequest(
      snapshot: snapshot, width: 20, height: 0, inset: 0,
      cellWidth: 10, cellHeight: 20, fontSize: 14, focused: true, linkUnderline: [])

    #expect(await renderPixels(zeroWidth, waitForGlyphs: true, using: rendering) == nil)
    #expect(await renderPixels(zeroHeight, waitForGlyphs: false, using: rendering) == nil)
    #expect(await renderImage(zeroWidth, using: rendering) == nil)
    #expect(await renderImage(zeroHeight, using: rendering) == nil)
  }
}
#endif
