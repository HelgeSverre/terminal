import Foundation
import os

package enum RendererMetrics {
  private struct State: Sendable {
    var count: UInt64 = 0
    var mismatchedDrawables: UInt64 = 0
    var mismatchedPresents: UInt64 = 0
    var droppedStaleFrames: UInt64 = 0
    var visibleGlyphDrops: UInt64 = 0
    var exactGlyphFallbacks: UInt64 = 0
    var substituteGlyphFallbacks: UInt64 = 0
    var inFlightGlyphs: UInt64 = 0
    var oversizedGlyphFallbacks: UInt64 = 0
    var peakGlyphFallbackBytes: UInt64 = 0
    var peakGlyphFallbackCount: UInt64 = 0
    var droppedQuadBuffers: UInt64 = 0
    var peakAtlasPages: UInt64 = 0
    // A submission is recorded before command.commit().  Native diagnostics that
    // install a marked overlay need the complementary completion sequence to
    // distinguish that overlay's render from the preceding PTY snapshot.
    var completedCount: UInt64 = 0
    var preparation: [Double] = []
    var gpu: [Double] = []
    var errors = 0
    var residency: GlyphResidency.Diagnostics?
    var currentGlyphRevision: UInt64 = 0
    var currentGlyphSubstitutes: UInt64 = 0
    var completedGlyphRevision: UInt64 = 0
    var completedGlyphSubstitutes: UInt64 = 0
    // `--first-frame-file PATH` asks for the time of the process's first
    // presented frame, for startup measurement: one line, "frame <ns>", on the
    // CLOCK_UPTIME_RAW clock.
    var firstFrameFile: String? = RenderingDiagnostics.firstFrameFile
  }

  private static let state = OSAllocatedUnfairLock(initialState: State())

  static func beginGlyphFrame(revision: UInt64) {
    state.withLock {
      $0.currentGlyphRevision = revision
      $0.currentGlyphSubstitutes = 0
    }
  }
  static func completeGlyphFrame(revision: UInt64) {
    state.withLock {
      guard $0.currentGlyphRevision == revision else { return }
      $0.completedGlyphRevision = revision
      $0.completedGlyphSubstitutes = $0.currentGlyphSubstitutes
    }
  }
  static func recordResidency(_ value: GlyphResidency.Diagnostics) {
    state.withLock { $0.residency = value }
  }
  /// Cells drawn without their glyph since the start, in every pane.
  static func missingGlyphs() -> (loading: UInt64, outlined: UInt64) {
    state.withLock { ($0.inFlightGlyphs, $0.substituteGlyphFallbacks) }
  }
  static func record(preparationMs: Double) {
    state.withLock {
      $0.count += 1
      if $0.preparation.count == 128 { $0.preparation.removeFirst() }
      $0.preparation.append(preparationMs)
    }
  }
  static func completed(gpuMs: Double, error: Bool) {
    state.withLock {
      $0.completedCount &+= 1
      if gpuMs > 0 {
        if $0.gpu.count == 128 { $0.gpu.removeFirst() }
        $0.gpu.append(gpuMs)
      }
      if error { $0.errors += 1 }
    }
  }
  static func recordDrawable(
    requestWidth: Int, requestHeight: Int, drawableWidth: Int, drawableHeight: Int
  ) -> Bool {
    let matches = requestWidth == drawableWidth && requestHeight == drawableHeight
    guard !matches else { return true }
    state.withLock { $0.mismatchedDrawables += 1 }
    return false
  }
  static func recordStaleFrameDrop() {
    state.withLock { $0.droppedStaleFrames += 1 }
  }
  static func recordPresentation(
    requestWidth: Int, requestHeight: Int, drawableWidth: Int, drawableHeight: Int
  ) {
    let file = state.withLock { current -> String? in
      let path = current.firstFrameFile
      current.firstFrameFile = nil
      return path
    }
    if let file {
      try? "frame \(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))\n".write(toFile: file, atomically: true, encoding: .utf8)
    }
    guard requestWidth != drawableWidth || requestHeight != drawableHeight else { return }
    state.withLock { $0.mismatchedPresents += 1 }
  }
  package static func mismatchedPresentations() -> UInt64 {
    state.withLock { $0.mismatchedPresents }
  }
  package static func staleFrameDropCount() -> UInt64 {
    state.withLock { $0.droppedStaleFrames }
  }
  static func recordVisibleGlyphDrop() {
    state.withLock { $0.visibleGlyphDrops += 1 }
  }
  static func recordExactGlyphFallback() {
    state.withLock { $0.exactGlyphFallbacks += 1 }
  }
  static func recordSubstituteGlyphFallback() {
    state.withLock {
      $0.substituteGlyphFallbacks += 1
      $0.currentGlyphSubstitutes += 1
    }
  }
  // An in-flight cell is not yet showing its glyph either, so it also counts
  // toward the frame's substitutes: readiness checks keep their meaning.
  static func recordInFlightGlyph() {
    state.withLock {
      $0.inFlightGlyphs += 1
      $0.currentGlyphSubstitutes += 1
    }
  }
  static func recordOversizedGlyphFallback() {
    state.withLock { $0.oversizedGlyphFallbacks += 1 }
  }
  static func recordGlyphFallbackFrame(bytes: Int, count: Int) {
    state.withLock {
      $0.peakGlyphFallbackBytes = max($0.peakGlyphFallbackBytes, UInt64(bytes))
      $0.peakGlyphFallbackCount = max($0.peakGlyphFallbackCount, UInt64(count))
    }
  }
  static func recordQuadBufferDrop(_ count: Int) {
    state.withLock { $0.droppedQuadBuffers += UInt64(count) }
  }
  static func recordAtlasPages(_ count: Int) {
    state.withLock { $0.peakAtlasPages = max($0.peakAtlasPages, UInt64(count)) }
  }
  package static func submissions() -> UInt64 {
    state.withLock { $0.count }
  }
  package static func report() -> [String: Any] {
    let snapshot = state.withLock { $0 }
    let residency: [String: Any] = snapshot.residency.map { value in
      ["resident_bytes": value.residentBytes, "reservations": value.reservations,
       "direct_bytes": value.directFallbackBytes, "denied_allocations": value.deniedAllocations,
       "pending_jobs": value.pendingJobs, "queued_uploads": value.queuedUploads,
       "capacity_waiting": value.capacityWaiting, "quiescent": value.quiescent]
    } ?? [:]
    return [
      "submissions": snapshot.count, "preparation_ms": snapshot.preparation, "gpu_command_ms": snapshot.gpu,
      "completed_submissions": snapshot.completedCount,
      "command_errors": snapshot.errors, "font": TerminalFont.family, "attachment": "BGRA8Unorm_sRGB",
      "glyph_atlas": "premultiplied linear RGBA8Unorm",
      "mismatched_drawables": snapshot.mismatchedDrawables,
      "mismatched_presents": snapshot.mismatchedPresents,
      "dropped_stale_frames": snapshot.droppedStaleFrames,
      "visible_glyph_drops": snapshot.visibleGlyphDrops,
      "exact_glyph_fallbacks": snapshot.exactGlyphFallbacks,
      "substitute_glyph_fallbacks": snapshot.substituteGlyphFallbacks,
      "in_flight_glyphs": snapshot.inFlightGlyphs,
      "oversized_glyph_fallbacks": snapshot.oversizedGlyphFallbacks,
      "peak_glyph_fallback_bytes": snapshot.peakGlyphFallbackBytes,
      "peak_glyph_fallback_count": snapshot.peakGlyphFallbackCount,
      "dropped_quad_buffers": snapshot.droppedQuadBuffers,
      "peak_atlas_pages": snapshot.peakAtlasPages,
      "last_completed_glyph_revision": snapshot.completedGlyphRevision,
      "last_completed_substitutes": snapshot.completedGlyphSubstitutes,
      "glyph_residency": residency,
    ]
  }
}
