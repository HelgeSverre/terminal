#if os(macOS)
import AppKit
import CoreGraphics
import QuartzCore

extension TerminalCanvasView {
  /// Renders the view's current frame offscreen into an sRGB `CGImage` without
  /// requiring Screen Recording permission or changing `layer.framebufferOnly`.
  /// Calls `completion` on the main actor.
  public func takeSnapshotImage(_ completion: @escaping @MainActor (CGImage?) -> Void) {
    let currentScale = scale
    let width = Int(bounds.width * currentScale)
    let height = Int(bounds.height * currentScale)
    guard let rendering, let value = presentationSnapshot, width > 0, height > 0 else {
      completion(nil)
      return
    }
    updateMetrics()
    let configuredCursorStyle = configuration.cursorStyle.flatMap {
      (1...6).contains(Int($0)) ? Int($0) : nil
    }
    let shape = configuredCursorStyle ?? value.cursor.shape
    let blink = TerminalBlinkPresentation(
      now: CACurrentMediaTime(),
      cursorEpoch: cursorBlinkEpoch,
      cursorShape: shape,
      cursor: value.cursor.visible && value.following_tail && focused,
      text: value.hasBlinkingText)
    let request = RenderRequest(
      snapshot: value,
      width: width,
      height: height,
      inset: insetPixels,
      cellWidth: cellWidth,
      cellHeight: cellHeight,
      fontSize: fontPoints * currentScale,
      focused: focused,
      linkUnderline: hoveredLink?.gridSegments ?? [],
      colors: configuration.session.colors,
      fontFamily: configuration.fontFamily,
      ligatures: configuration.ligatures,
      backingScale: max(1, Int(currentScale.rounded())),
      cursorVisible: blink.cursorVisible,
      textVisible: blink.textVisible,
      cursorShape: shape,
      scrollOffsetPixels: Float(presentationOffsetPixels),
      viewportRows: snapshot?.rows.count,
      viewportOverscanPixels: presentationOverscanPixels,
      preedit: preeditPresentation)
    rendering.renderOffscreenImage(request) { image in
      Task { @MainActor in
        completion(image)
      }
    }
  }

  /// Renders the view's current frame offscreen into an sRGB `CGImage` without
  /// requiring Screen Recording permission or changing `layer.framebufferOnly`.
  public func takeSnapshotImage() async -> CGImage? {
    await withCheckedContinuation { continuation in
      takeSnapshotImage { image in
        continuation.resume(returning: image)
      }
    }
  }

  /// Renders the view's current frame offscreen into an `NSImage` without
  /// requiring Screen Recording permission or changing `layer.framebufferOnly`.
  /// Calls `completion` on the main actor.
  public func takeSnapshot(_ completion: @escaping @MainActor (NSImage?) -> Void) {
    let size = bounds.size
    takeSnapshotImage { image in
      completion(image.map { NSImage(cgImage: $0, size: size) })
    }
  }

  /// Renders the view's current frame offscreen into an `NSImage` without
  /// requiring Screen Recording permission or changing `layer.framebufferOnly`.
  public func takeSnapshot() async -> NSImage? {
    let size = bounds.size
    guard let image = await takeSnapshotImage() else { return nil }
    return NSImage(cgImage: image, size: size)
  }
}
#endif

#if os(iOS)
import CoreGraphics
import QuartzCore
import UIKit

extension TerminalCanvasView {
  /// Renders the view's current frame offscreen into an sRGB `CGImage` without
  /// changing `layer.framebufferOnly`. Calls `completion` on the main actor.
  public func takeSnapshotImage(_ completion: @escaping @MainActor (CGImage?) -> Void) {
    let currentScale = scale
    let width = Int(bounds.width * currentScale)
    let height = Int(bounds.height * currentScale)
    guard let rendering, let snapshot, width > 0, height > 0 else {
      completion(nil)
      return
    }
    updateMetrics()
    let blink = TerminalBlinkPresentation(
      now: CACurrentMediaTime(),
      cursorShape: snapshot.cursor.shape,
      cursor: snapshot.cursor.visible && snapshot.following_tail && isFirstResponder,
      text: snapshot.hasBlinkingText)
    let request = RenderRequest(
      snapshot: snapshot,
      width: width,
      height: height,
      inset: insetPixels,
      cellWidth: cellWidth,
      cellHeight: cellHeight,
      fontSize: configuration.fontSize * currentScale,
      focused: isFirstResponder,
      linkUnderline: [],
      colors: configuration.session.colors,
      fontFamily: configuration.fontFamily,
      ligatures: configuration.ligatures,
      backingScale: max(1, Int(currentScale.rounded())),
      cursorVisible: blink.cursorVisible,
      textVisible: blink.textVisible,
      preedit: preeditPresentation)
    rendering.renderOffscreenImage(request) { image in
      Task { @MainActor in
        completion(image)
      }
    }
  }

  /// Renders the view's current frame offscreen into an sRGB `CGImage` without
  /// changing `layer.framebufferOnly`.
  public func takeSnapshotImage() async -> CGImage? {
    await withCheckedContinuation { continuation in
      takeSnapshotImage { image in
        continuation.resume(returning: image)
      }
    }
  }

  /// Renders the view's current frame offscreen into a `UIImage` without
  /// changing `layer.framebufferOnly`. Calls `completion` on the main actor.
  public func takeSnapshot(_ completion: @escaping @MainActor (UIImage?) -> Void) {
    let currentScale = scale
    takeSnapshotImage { image in
      completion(image.map { UIImage(cgImage: $0, scale: currentScale, orientation: .up) })
    }
  }

  /// Renders the view's current frame offscreen into a `UIImage` without
  /// changing `layer.framebufferOnly`.
  public func takeSnapshot() async -> UIImage? {
    let currentScale = scale
    guard let image = await takeSnapshotImage() else { return nil }
    return UIImage(cgImage: image, scale: currentScale, orientation: .up)
  }
}
#endif
