import Foundation

package final class RendererMetrics: @unchecked Sendable {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var count: UInt64 = 0
  nonisolated(unsafe) private static var mismatchedDrawables: UInt64 = 0
  nonisolated(unsafe) private static var mismatchedPresents: UInt64 = 0
  nonisolated(unsafe) private static var droppedStaleFrames: UInt64 = 0
  nonisolated(unsafe) private static var visibleGlyphDrops: UInt64 = 0
  nonisolated(unsafe) private static var exactGlyphFallbacks: UInt64 = 0
  nonisolated(unsafe) private static var substituteGlyphFallbacks: UInt64 = 0
  nonisolated(unsafe) private static var inFlightGlyphs: UInt64 = 0
  nonisolated(unsafe) private static var oversizedGlyphFallbacks: UInt64 = 0
  nonisolated(unsafe) private static var peakGlyphFallbackBytes: UInt64 = 0
  nonisolated(unsafe) private static var peakGlyphFallbackCount: UInt64 = 0
  nonisolated(unsafe) private static var droppedQuadBuffers: UInt64 = 0
  nonisolated(unsafe) private static var peakAtlasPages: UInt64 = 0
  // A submission is recorded before command.commit().  Native diagnostics that
  // install a marked overlay need the complementary completion sequence to
  // distinguish that overlay's render from the preceding PTY snapshot.
  nonisolated(unsafe) private static var completedCount: UInt64 = 0
  nonisolated(unsafe) private static var preparation: [Double] = []
  nonisolated(unsafe) private static var gpu: [Double] = []
  nonisolated(unsafe) private static var errors = 0
  nonisolated(unsafe) private static var residency: [String: Any] = [:]
  nonisolated(unsafe) private static var currentGlyphRevision: UInt64 = 0
  nonisolated(unsafe) private static var currentGlyphSubstitutes: UInt64 = 0
  nonisolated(unsafe) private static var completedGlyphRevision: UInt64 = 0
  nonisolated(unsafe) private static var completedGlyphSubstitutes: UInt64 = 0
  static func beginGlyphFrame(revision: UInt64) {
    lock.lock()
    currentGlyphRevision = revision
    currentGlyphSubstitutes = 0
    lock.unlock()
  }
  static func completeGlyphFrame(revision: UInt64) {
    lock.lock()
    guard currentGlyphRevision == revision else { lock.unlock(); return }
    completedGlyphRevision = revision
    completedGlyphSubstitutes = currentGlyphSubstitutes
    lock.unlock()
  }
  static func recordResidency(_ value: GlyphResidency.Diagnostics) {
    lock.lock()
    residency = ["resident_bytes": value.residentBytes, "reservations": value.reservations,
      "direct_bytes": value.directFallbackBytes, "denied_allocations": value.deniedAllocations,
      "pending_jobs": value.pendingJobs, "queued_uploads": value.queuedUploads,
      "capacity_waiting": value.capacityWaiting, "quiescent": value.quiescent]
    lock.unlock()
  }
  /// Cells drawn without their glyph since the start, in every pane.
  static func missingGlyphs() -> (loading: UInt64, outlined: UInt64) {
    lock.lock()
    defer { lock.unlock() }
    return (inFlightGlyphs, substituteGlyphFallbacks)
  }
  static func record(preparationMs: Double) {
    lock.lock()
    count += 1
    if preparation.count == 128 { preparation.removeFirst() }
    preparation.append(preparationMs)
    lock.unlock()
  }
  static func completed(gpuMs: Double, error: Bool) {
    lock.lock()
    completedCount &+= 1
    if gpuMs > 0 {
      if gpu.count == 128 { gpu.removeFirst() }
      gpu.append(gpuMs)
    }
    if error { errors += 1 }
    lock.unlock()
  }
  static func recordDrawable(
    requestWidth: Int, requestHeight: Int, drawableWidth: Int, drawableHeight: Int
  ) -> Bool {
    let matches = requestWidth == drawableWidth && requestHeight == drawableHeight
    guard !matches else { return true }
    lock.lock()
    mismatchedDrawables += 1
    lock.unlock()
    return false
  }
  static func recordStaleFrameDrop() {
    lock.lock()
    droppedStaleFrames += 1
    lock.unlock()
  }
  // `--first-frame-file PATH` asks for the time of the process's first
  // presented frame, for startup measurement: one line, "frame <ns>", on the
  // CLOCK_UPTIME_RAW clock.
  nonisolated(unsafe) private static var firstFrameFile: String? = RenderingDiagnostics.firstFrameFile
  static func recordPresentation(
    requestWidth: Int, requestHeight: Int, drawableWidth: Int, drawableHeight: Int
  ) {
    lock.lock()
    let file = firstFrameFile
    firstFrameFile = nil
    lock.unlock()
    if let file {
      try? "frame \(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))\n".write(toFile: file, atomically: true, encoding: .utf8)
    }
    guard requestWidth != drawableWidth || requestHeight != drawableHeight else { return }
    lock.lock()
    mismatchedPresents += 1
    lock.unlock()
  }
  package static func mismatchedPresentations() -> UInt64 {
    lock.lock()
    defer { lock.unlock() }
    return mismatchedPresents
  }
  package static func staleFrameDropCount() -> UInt64 {
    lock.lock()
    defer { lock.unlock() }
    return droppedStaleFrames
  }
  static func recordVisibleGlyphDrop() {
    lock.lock()
    visibleGlyphDrops += 1
    lock.unlock()
  }
  static func recordExactGlyphFallback() {
    lock.lock()
    exactGlyphFallbacks += 1
    lock.unlock()
  }
  static func recordSubstituteGlyphFallback() {
    lock.lock()
    substituteGlyphFallbacks += 1
    currentGlyphSubstitutes += 1
    lock.unlock()
  }
  // An in-flight cell is not yet showing its glyph either, so it also counts
  // toward the frame's substitutes: readiness checks keep their meaning.
  static func recordInFlightGlyph() {
    lock.lock()
    inFlightGlyphs += 1
    currentGlyphSubstitutes += 1
    lock.unlock()
  }
  static func recordOversizedGlyphFallback() {
    lock.lock()
    oversizedGlyphFallbacks += 1
    lock.unlock()
  }
  static func recordGlyphFallbackFrame(bytes: Int, count: Int) {
    lock.lock()
    peakGlyphFallbackBytes = max(peakGlyphFallbackBytes, UInt64(bytes))
    peakGlyphFallbackCount = max(peakGlyphFallbackCount, UInt64(count))
    lock.unlock()
  }
  static func recordQuadBufferDrop(_ count: Int) {
    lock.lock()
    droppedQuadBuffers += UInt64(count)
    lock.unlock()
  }
  static func recordAtlasPages(_ count: Int) {
    lock.lock()
    peakAtlasPages = max(peakAtlasPages, UInt64(count))
    lock.unlock()
  }
  package static func submissions() -> UInt64 {
    lock.lock()
    defer { lock.unlock() }
    return count
  }
  package static func report() -> [String: Any] {
    lock.lock()
    defer { lock.unlock() }
    return [
      "submissions": count, "preparation_ms": preparation, "gpu_command_ms": gpu,
      "completed_submissions": completedCount,
      "command_errors": errors, "font": TerminalFont.family, "attachment": "BGRA8Unorm_sRGB",
      "glyph_atlas": "premultiplied linear RGBA8Unorm",
      "mismatched_drawables": mismatchedDrawables,
      "mismatched_presents": mismatchedPresents,
      "dropped_stale_frames": droppedStaleFrames,
      "visible_glyph_drops": visibleGlyphDrops,
      "exact_glyph_fallbacks": exactGlyphFallbacks,
      "substitute_glyph_fallbacks": substituteGlyphFallbacks,
      "in_flight_glyphs": inFlightGlyphs,
      "oversized_glyph_fallbacks": oversizedGlyphFallbacks,
      "peak_glyph_fallback_bytes": peakGlyphFallbackBytes,
      "peak_glyph_fallback_count": peakGlyphFallbackCount,
      "dropped_quad_buffers": droppedQuadBuffers,
      "peak_atlas_pages": peakAtlasPages,
      "last_completed_glyph_revision": completedGlyphRevision,
      "last_completed_substitutes": completedGlyphSubstitutes,
      "glyph_residency": residency,
    ]
  }
}
