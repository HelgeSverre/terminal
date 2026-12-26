/// What became of one frame handed to the renderer.
package enum DrawOutcome {
  case submitted
  /// The drawable was supplied for another viewport size; wait for a new
  /// request rather than re-acquiring the same wrong size.
  case staleDrawable
  /// Nothing can be drawn for this request, or the GPU refused it.
  case failed
}

/// Submission failures and size-mismatched drawables quiesce a surface until
/// explicit new view demand. Glyph completions cannot restart a stalled loop.
package struct RendererFailureGate {
  package private(set) var blocked = false
  package mutating func requested() { blocked = false }
  /// Both failures and stale drawables block until a newer request arrives.
  package mutating func finished(_ outcome: DrawOutcome, submittedGeneration: UInt64, currentGeneration: UInt64) {
    if outcome != .submitted { failed(submittedGeneration: submittedGeneration, currentGeneration: currentGeneration) }
  }
  package mutating func failed(submittedGeneration: UInt64, currentGeneration: UInt64) {
    if submittedGeneration == currentGeneration { blocked = true }
  }
}
