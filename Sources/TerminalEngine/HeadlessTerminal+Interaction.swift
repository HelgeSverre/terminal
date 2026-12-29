#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

extension HeadlessTerminal {
  /// A position from a specific published screen. The terminal validates its
  /// row identity and revision before selecting it; stale points are rejected.
  public struct SelectionPoint {
    let hit: TerminalSelectionHit
  }

  /// Why a selection or copy operation could not be satisfied.
  public enum SelectionFailure: String, Error, Equatable, Sendable {
    /// A selection endpoint referred to an outdated screen revision or geometry.
    case staleTarget
    /// Document contents changed before the selection or copy completed.
    case changedContent
    /// Selected rows were evicted from scrollback before copy completed.
    case evicted
    /// No active selection exists to advance or copy.
    case noSelection
    /// Another selection or copy operation is already in progress.
    case busy
    /// The selection or copied text exceeded the engine's size limit.
    case limitExceeded
    /// The selection operation was cancelled before completion.
    case cancelled
  }
  /// Incremental status of a headless selection or copy request.
  public enum SelectionProgress: Equatable, Sendable {
    /// Bounded work remains; call `advanceSelection()` again.
    case pending
    /// Nil means a selection operation completed without copying. Empty text
    /// is a successful copy of an empty selection.
    case completed(text: String?)
    /// The operation failed with the reported reason.
    case rejected(SelectionFailure)
  }

  /// Snapshot of the terminal's current selection state.
  public struct Selection: Equatable, Sendable {
    /// A contiguous horizontal span of selected columns within one viewport row.
    public struct Segment: Equatable, Sendable {
      /// Zero-based viewport row index.
      public let row: Int
      /// Half-open column range covered by the selection on `row`.
      public let columns: Range<Int>
    }
    /// Monotonic revision identifying this selection for `copySelection(_:)`.
    public let revision: UInt64
    /// Visible selected segments in the current viewport.
    public let segments: [Segment]
    /// Whether the selection has been committed and can be copied.
    public let isCommitted: Bool
    /// Whether the selection uses rectangular (block) mode.
    public let isRectangular: Bool
    /// The most recent failure recorded for this selection, if any.
    public let issue: SelectionFailure?
    init(_ snapshot: TerminalSelectionSnapshot) {
      revision = snapshot.revision
      segments = snapshot.segments.map { Segment(row: $0.row, columns: $0.start..<$0.end) }
      isCommitted = snapshot.phase == .committed
      isRectangular = snapshot.mode == .rectangular
      issue = snapshot.issue.flatMap { SelectionFailure(rawValue: $0.rawValue) }
    }
  }

  /// Selects the half-open range between two snapshot points. Work is bounded
  /// per call: repeat `advanceSelection` while the result is `.pending`.
  /// Feeding or resizing cancels pending selection work before changing cells.
  public func select(from start: SelectionPoint, to end: SelectionPoint, rectangular: Bool = false) -> SelectionProgress {
    guard !selectionPending else { return .rejected(.busy) }
    return selectionResult(core.beginSelection(
      .range(start: start.hit, end: end.hit, mode: rectangular ? .rectangular : .linear)))
  }

  /// Advances a pending selection or copy operation by one bounded step.
  public func advanceSelection() -> SelectionProgress {
    guard selectionPending else { return .rejected(.noSelection) }
    return selectionResult(core.advanceSelection())
  }

  /// Copies exactly the selection revision seen in `screen.selection`, using
  /// the engine's 16 MiB copy limit. Stale revisions fail rather than copying
  /// a later selection. Repeat `advanceSelection` while pending.
  public func copySelection(_ selection: Selection) -> SelectionProgress {
    guard !selectionPending else { return .rejected(.busy) }
    return selectionResult(core.beginSelection(.copy(expectedSelectionRevision: selection.revision)))
  }

  /// Cancels any pending selection work and clears the active selection.
  public func clearSelection() {
    cancelPendingSelection()
    _ = selectionResult(core.beginSelection(.clear))
  }

  func cancelPendingSelection() {
    if selectionPending { core.cancelSelection(); selectionPending = false }
  }

  private func selectionResult(_ progress: TerminalSelectionProgress) -> SelectionProgress {
    switch progress {
    case .pending: selectionPending = true; return .pending
    case .completed(let text): selectionPending = false; return .completed(text: text)
    case .rejected(let failure):
      selectionPending = false
      return .rejected(SelectionFailure(rawValue: failure.rawValue)!)
    }
  }

  /// A highlighted search match span on a single viewport row.
  public struct SearchSegment: Equatable, Sendable {
    /// Zero-based viewport row index.
    public let row: Int
    /// Half-open column range of the highlighted match on `row`.
    public let columns: Range<Int>
  }

  /// Position of the currently navigated match among retained search hits.
  public struct SearchPosition: Equatable, Sendable {
    /// One-based, counted from the newest retained match.
    public let index: Int
    /// Total number of retained matches.
    public let total: Int
    /// The oldest matches were dropped at the 10,000 match retention limit.
    public let capped: Bool
  }
  /// Incremental status of a headless history search.
  public enum SearchResult: Equatable, Sendable {
    /// Scanning continues; call `advanceSearch()` again.
    case working
    /// Search completed with at least one match.
    case found(SearchPosition)
    /// Search completed with no matches.
    case missing
    /// Terminal contents changed while scanning; restart the search if needed.
    case changed
    /// The query was empty, too long, or contained unsupported regex syntax.
    case invalidQuery
    /// Search exceeded the engine's bounded memory or work budget.
    case resourceLimit
    /// Search was cancelled before completion.
    case cancelled
  }

  /// Starts an incremental history search. Every advance lends at most one
  /// row and scans at most 64 scalars/cells; the host controls cancellation and
  /// scheduling. No history snapshot is retained. See docs/search.md for the
  /// supported regex syntax and explicit memory/match-length limits.
  public func beginSearch(_ query: String, options: TerminalSearchOptions = .init()) -> SearchResult {
    cancelSearch()
    core.clearSearch()
    guard !query.isEmpty, query.utf8.count <= 4096 else { searchResult = .invalidQuery; return searchResult }
    searchToken = core.createSearch(query, options: options)
    searchResult = searchToken == nil ? .invalidQuery : .working
    return searchResult
  }

  /// Advances an active search by one bounded step and returns its updated status.
  @discardableResult public func advanceSearch() -> SearchResult {
    guard let token = searchToken else { return searchResult }
    var status = core.fillSearch(token)
    if status == .working { status = TerminalEmulator.stepSearch(token) }
    switch status {
    case .working, .needsPage: return .working
    case .complete:
      switch core.acceptSearch(token) {
      case .found: searchResult = searchPosition.map(SearchResult.found) ?? .changed
      case .missing: searchResult = .missing
      case .resourceLimit: searchResult = .resourceLimit
      case .changed: searchResult = .changed
      case .working, .needsPage: return .working
      }
    case .resourceLimit: searchResult = .resourceLimit
    case .changed: searchResult = .changed
    }
    searchToken = nil
    return searchResult
  }

  /// Cancels an in-progress search without clearing previously accepted highlights.
  public func cancelSearch() {
    searchToken = nil
    searchResult = .cancelled
  }
  /// Cancels any active search and removes all retained search highlights.
  public func clearSearch() { cancelSearch(); core.clearSearch() }

  /// The current navigated search match position, or `nil` when no search hits are active.
  public var searchPosition: SearchPosition? {
    guard let value = core.searchPosition() else { return nil }
    return SearchPosition(index: value.position, total: value.total, capped: value.capped)
  }
  /// Moves to the next older or newer retained match, scrolling the viewport to reveal it.
  public func navigateSearch(older: Bool) -> SearchPosition? {
    guard let value = core.navigateSearch(older: older) else { return nil }
    return SearchPosition(index: value.position, total: value.total, capped: value.capped)
  }
}
