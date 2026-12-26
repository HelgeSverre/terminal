#if os(macOS)
import AppKit
import CoreGraphics
import Metal
import QuartzCore
import Testing
import TerminalEngine
@testable import TerminalHost
@testable import TerminalUI

@Suite(.serialized) @MainActor struct CanvasSnapshotAndPasteTests {
  @Test func pasteReadsFromConfiguredClipboardPasteboard() async throws {
    _ = NSApplication.shared
    let pasteboard = NSPasteboard(name: .init("no.helgesverre.terminal.test.paste.\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    let payload = "custom-paste-\(UUID().uuidString)"
    pasteboard.clearContents()
    #expect(pasteboard.setString(payload, forType: .string))

    let generalChangeCount = NSPasteboard.general.changeCount
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    let clipboard = ClipboardAccess(writingTo: pasteboard)
    let view = TerminalCanvasView(
      frame: NSRect(x: 0, y: 0, width: 400, height: 200),
      session: session,
      rendering: nil,
      clipboard: clipboard)
    defer {
      view.detach()
      session.close()
    }

    try #require(await TestEnvironment.wait { line.connection != nil })
    view.paste(nil)
    #expect(await TestEnvironment.wait { line.sent.contains(payload) }, "\(line.sent.debugDescription)")
    #expect(NSPasteboard.general.changeCount == generalChangeCount)
  }

  @Test func reattachingReplacementViewWithIdenticalBoundsReceivesLiveSnapshot() async throws {
    _ = NSApplication.shared
    let frame = NSRect(x: 0, y: 0, width: 600, height: 300)
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    let window = NSWindow(
      contentRect: frame,
      styleMask: .borderless,
      backing: .buffered,
      defer: false)
    window.isReleasedWhenClosed = false
    defer {
      window.contentView = nil
      window.close()
      session.close()
    }

    let first = TerminalCanvasView(frame: frame, session: session, rendering: nil, clipboard: nil)
    window.contentView = first
    let firstGrid = first.gridSize
    try #require(await TestEnvironment.wait { line.connection != nil })
    line.connection?.receive(Data("live idle snapshot".utf8))
    try #require(await TestEnvironment.wait { first.visibleText.contains("live idle snapshot") })

    first.detach()
    window.contentView = nil

    // Attach a brand-new view with identical bounds and send no new output.
    let second = TerminalCanvasView(frame: frame, session: session, rendering: nil, clipboard: nil)
    defer { second.detach() }
    window.contentView = second
    #expect(second.gridSize?.columns == firstGrid?.columns)
    #expect(second.gridSize?.rows == firstGrid?.rows)
    #expect(await TestEnvironment.wait { second.visibleText.contains("live idle snapshot") })
  }

  @Test func snapshotReturnsNilWithoutRenderer() async throws {
    _ = NSApplication.shared
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    let view = TerminalCanvasView(
      frame: NSRect(x: 0, y: 0, width: 320, height: 120),
      session: session,
      rendering: nil,
      clipboard: nil)
    defer {
      view.detach()
      session.close()
    }

    try #require(await TestEnvironment.wait { line.connection != nil })
    line.connection?.receive(Data("hello".utf8))
    try #require(await TestEnvironment.wait { view.visibleText.contains("hello") })

    #expect(await view.takeSnapshotImage() == nil)
    #expect(await view.takeSnapshot() == nil)

    var completionSawMain = false
    let cgResult: CGImage? = await withCheckedContinuation { continuation in
      view.takeSnapshotImage { image in
        completionSawMain = Thread.isMainThread
        continuation.resume(returning: image)
      }
    }
    #expect(completionSawMain)
    #expect(cgResult == nil)
  }

  #if GLYPH_RESIDENCY_TESTING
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

  @Test func snapshotRendersPixelsWithoutWindowAndKeepsFramebufferOnly() async throws {
    _ = NSApplication.shared
    try #require(MTLCreateSystemDefaultDevice() != nil, "the local Metal gate requires a real GPU")
    let rendering = try TerminalRendering()
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    var config = TerminalViewConfiguration()
    config.session.colors = TerminalColorScheme(
      foreground: 0xffffff,
      background: 0x112233,
      cursor: 0xffffff)
    let view = TerminalCanvasView(
      frame: NSRect(x: 0, y: 0, width: 320, height: 120),
      session: session,
      rendering: rendering,
      clipboard: nil,
      configuration: config)
    defer {
      view.detach()
      session.close()
    }

    let metalLayer = try #require(view.layer as? CAMetalLayer)
    #expect(metalLayer.framebufferOnly)

    try #require(await TestEnvironment.wait { line.connection != nil })
    line.connection?.receive(Data("\u{1b}[38;2;255;255;255mHello\u{1b}[0m".utf8))
    try #require(await TestEnvironment.wait { view.visibleText.contains("Hello") })

    let cgImage = try #require(await view.takeSnapshotImage())
    let expectedWidth = Int(view.bounds.width * view.scale)
    let expectedHeight = Int(view.bounds.height * view.scale)
    #expect(cgImage.width == expectedWidth)
    #expect(cgImage.height == expectedHeight)

    let rgba = try #require(Self.rgbaPixels(from: cgImage))
    // Bottom-right corner pixel reflects #112233 background.
    let bgOffset = ((expectedHeight - 4) * expectedWidth + (expectedWidth - 4)) * 4
    #expect(abs(Int(rgba[bgOffset]) - 0x11) <= 2)
    #expect(abs(Int(rgba[bgOffset + 1]) - 0x22) <= 2)
    #expect(abs(Int(rgba[bgOffset + 2]) - 0x33) <= 2)

    // Upper-left content band contains rasterized white text ink for "Hello".
    var litPixels = 0
    for y in 0..<min(expectedHeight, 80) {
      for x in 0..<min(expectedWidth, 160) {
        let offset = (y * expectedWidth + x) * 4
        if rgba[offset] > 180 && rgba[offset + 1] > 180 && rgba[offset + 2] > 180 {
          litPixels += 1
        }
      }
    }
    #expect(litPixels > 10, "expected rasterized text pixels, got \(litPixels)")

    let nsImage = try #require(await view.takeSnapshot())
    #expect(nsImage.size == view.bounds.size)
    #expect(nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil)

    var completionSawMain = false
    let completionImage: NSImage? = await withCheckedContinuation { continuation in
      view.takeSnapshot { image in
        completionSawMain = Thread.isMainThread
        continuation.resume(returning: image)
      }
    }
    #expect(completionSawMain)
    #expect(completionImage?.size == view.bounds.size)
    #expect(metalLayer.framebufferOnly)
  }

  @Test func snapshotWithRendererReturnsNilForZeroBoundsOrMissingSnapshot() async throws {
    _ = NSApplication.shared
    try #require(MTLCreateSystemDefaultDevice() != nil, "the local Metal gate requires a real GPU")
    let rendering = try TerminalRendering()

    let emptySession = TerminalSession(transport: RecordingTransport())
    let noSnapshotView = TerminalCanvasView(
      frame: NSRect(x: 0, y: 0, width: 320, height: 120),
      session: emptySession,
      rendering: rendering,
      clipboard: nil)
    defer {
      noSnapshotView.detach()
      emptySession.close()
    }
    #expect(await noSnapshotView.takeSnapshotImage() == nil)
    #expect(await noSnapshotView.takeSnapshot() == nil)

    let line = RecordingTransport()
    let liveSession = TerminalSession(transport: line)
    let zeroBoundsView = TerminalCanvasView(
      frame: .zero,
      session: liveSession,
      rendering: rendering,
      clipboard: nil)
    defer {
      zeroBoundsView.detach()
      liveSession.close()
    }
    try #require(await TestEnvironment.wait { line.connection != nil })
    line.connection?.receive(Data("zero".utf8))
    try #require(await TestEnvironment.wait { zeroBoundsView.visibleText.contains("zero") })

    #expect(await zeroBoundsView.takeSnapshotImage() == nil)
    #expect(await zeroBoundsView.takeSnapshot() == nil)
  }
  #endif
}
#endif
