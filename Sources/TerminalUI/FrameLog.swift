import Foundation
import os
import QuartzCore

/// One line per drawable wait, drawn frame, finished GPU command and frame
/// that reached the display, for `dev render-stress`. Off unless
/// `RenderingDiagnostics.frameLogFile` names a file.
///
/// Every line is a letter, the pane's number, a time in seconds and values:
/// - `W` wait start: wait end, 1 when no drawable came
/// - `D` drawn: preparation ms, glyphs still loading and glyphs outlined
///   since the start in all panes, atlas bytes, images in the snapshot
/// - `G` GPU finished: GPU ms
/// - `P` presented, at submission: request time, time on screen or 0
/// - `X` dropped for its size: requested and drawable width and height
enum FrameLog {
  static var enabled: Bool { RenderingDiagnostics.frameLogFile != nil }
  /// When a request was made; not read unless the log is on.
  static var requestTime: CFTimeInterval { enabled ? CACurrentMediaTime() : 0 }

  // Unchecked Sendable: mutable `surfaces`, `lines`, and `timer` are guarded
  // exclusively by `FrameLog.state`.
  private struct State: @unchecked Sendable {
    var surfaces = 0
    var lines: [String] = []
    var timer: DispatchSourceTimer?
  }
  private static let state = OSAllocatedUnfairLock(initialState: State())

  static func nextSurface() -> Int {
    state.withLock { current in
      let id = current.surfaces
      current.surfaces += 1
      return id
    }
  }

  static func wait(_ surface: Int, from start: Double, to end: Double, failed: Bool) {
    add("W \(surface) \(start) \(end) \(failed ? 1 : 0)")
  }
  static func drew(_ surface: Int, preparationMs: Double, atlasBytes: Int, images: Int) {
    guard enabled else { return }
    let glyphs = RendererMetrics.missingGlyphs()
    add("D \(surface) \(CACurrentMediaTime()) \(preparationMs) \(glyphs.loading) \(glyphs.outlined) \(atlasBytes) \(images)")
  }
  static func gpuFinished(_ surface: Int, milliseconds: Double) {
    add("G \(surface) \(CACurrentMediaTime()) \(milliseconds)")
  }
  static func dropped(_ surface: Int, requested: (Int, Int), drawable: (Int, Int)) {
    add("X \(surface) \(CACurrentMediaTime()) \(requested.0) \(requested.1) \(drawable.0) \(drawable.1)")
  }
  /// Follows a drawable about to be submitted until it is on screen.
  static func follow(_ drawable: any CAMetalDrawable, surface: Int, requested: CFTimeInterval) {
    guard enabled else { return }
    let submitted = CACurrentMediaTime()
    drawable.addPresentedHandler { shown in
      add("P \(surface) \(submitted) \(requested) \(shown.presentedTime)")
    }
  }

  // Written once a second, off the render queue, so the log does not add
  // file access to the times it records.
  private static func add(_ line: @autoclosure () -> String) {
    guard let path = RenderingDiagnostics.frameLogFile else { return }
    let line = line()
    let startedTimer = state.withLock { current -> DispatchSourceTimer? in
      current.lines.append(line)
      guard current.timer == nil else { return nil }
      let source = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
      source.schedule(deadline: .now() + 1, repeating: 1)
      source.setEventHandler { flush(to: path) }
      current.timer = source
      return source
    }
    if let startedTimer {
      FileManager.default.createFile(atPath: path, contents: nil)
      startedTimer.resume()
    }
  }
  private static func flush(to path: String) {
    let batch = state.withLock { current -> [String] in
      let pending = current.lines
      current.lines = []
      return pending
    }
    guard !batch.isEmpty, let file = FileHandle(forWritingAtPath: path) else { return }
    defer { try? file.close() }
    _ = try? file.seekToEnd()
    try? file.write(contentsOf: Data((batch.joined(separator: "\n") + "\n").utf8))
  }
}
