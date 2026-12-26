import Foundation
import TerminalEngine

/// How a search of the screen and its history ended.
public enum HistorySearchOutcome: Equatable, Sendable {
  /// The newest match is selected and scrolled into view.
  case found
  /// Nothing in the screen or scrollback matched the query.
  case missing
  /// Output kept arriving while the search ran; run the search again.
  case changed
  /// A newer search, reset, or session close replaced this search.
  case cancelled
  /// The query was empty, longer than 4096 UTF-8 bytes, or used unsupported regex syntax.
  case invalidQuery
  /// A row, cell, proof set, or regex match exceeded a search bound.
  case resourceLimit
  /// Human-readable status summary describing this outcome.
  public var message: String {
    switch self {
    case .found: return "Match found"
    case .missing: return "No match"
    case .changed: return "Output changed during search; try again"
    case .cancelled: return "Search cancelled"
    case .invalidQuery: return "Invalid search expression (1–4096 UTF-8 bytes)"
    case .resourceLimit: return "Search exceeds a memory or match-length limit"
    }
  }
}

/// One-based position counted from the newest match. `capped` reports that
/// matches older than the retention bound are not included in `total`.
public struct HistorySearchPosition: Equatable, Sendable {
  /// One-based index of the active match, counted from the newest hit.
  public let index: Int
  /// Total number of retained matches.
  public let total: Int
  /// Whether older matches were dropped at the retention limit.
  public let capped: Bool
}

extension TerminalSession {
  /// Main-actor completion callback reporting a search outcome and optional match position.
  public typealias SearchCompletion = @MainActor (HistorySearchOutcome, HistorySearchPosition?) -> Void

  // This module owns worker scheduling, latest-query replacement, bounded work,
  // retries, lifetime and source validation. Canvas only submits a query and
  // receives an outcome; it never reconstructs history positions or epochs.
  // Unchecked Sendable: mutable `generation`, `request`, `job`, `working`, and
  // `scheduled` are confined to `session.queue` (the terminal owner queue).
  final class HistorySearch: @unchecked Sendable {
    private static let worker = DispatchQueue(label: "no.helgesverre.terminal.search", qos: .userInitiated)
    // Unchecked Sendable: immutable `token` and `generation` transferred
    // sequentially between `session.queue` and `HistorySearch.worker`.
    private final class Job: @unchecked Sendable {
      let token: TerminalSearchToken
      let generation: UInt64
      init(_ token: TerminalSearchToken, generation: UInt64) {
        self.token = token
        self.generation = generation
      }
    }
    private struct Request {
      let query: String
      let options: TerminalSearchOptions
      let completion: SearchCompletion
      var retries = 0
    }
    private weak var session: TerminalSession?
    private var generation: UInt64 = 0
    private var request: Request?
    private var job: Job?
    private var working = false
    private var scheduled = false
    init(session: TerminalSession) { self.session = session }
    func start(_ query: String, options: TerminalSearchOptions, completion: @escaping SearchCompletion) {
      cancel()
      request = Request(query: query, options: options, completion: completion)
      schedule()
    }
    func cancel() {
      generation &+= 1
      if let request { DispatchQueue.main.async { request.completion(.cancelled, nil) } }
      request = nil
      job = nil
    }
    private func schedule() {
      guard !working, !scheduled, request != nil, let session, !session.closed else { return }
      scheduled = true
      session.enqueue(.searchAdvance)
    }
    func advance() {
      scheduled = false
      guard !working, let request, let session, !session.closed, let core = session.core else { return }
      if job == nil {
        guard !request.query.isEmpty, request.query.utf8.count <= 4096,
              let token = core.createSearch(request.query, options: request.options) else {
          finish(.invalidQuery)
          return
        }
        job = Job(token, generation: generation)
      }
      guard let job else { return }
      switch core.fillSearch(job.token) {
      case .working:
        working = true
        let owner = session.readBroker!
        Self.worker.async { [weak self, job] in
          _ = TerminalEmulator.stepSearch(job.token)
          owner.submit { [weak self, job] in
            guard let self else { return }
            working = false
            if job.generation != generation { self.job = nil }
            schedule()
          }
        }
      case .complete:
        switch core.acceptSearch(job.token) {
        case .found: finish(.found)
        case .missing: finish(.missing)
        case .changed: retryOrFinish()
        case .resourceLimit: finish(.resourceLimit)
        case .working, .needsPage: schedule()
        }
      case .needsPage: schedule()
      case .changed: retryOrFinish()
      case .resourceLimit: finish(.resourceLimit)
      }
    }
    private func retryOrFinish() {
      guard var current = request else { return }
      guard current.retries < 2 else { finish(.changed); return }
      current.retries += 1
      request = current
      job = nil
      schedule()
    }
    private func finish(_ outcome: HistorySearchOutcome) {
      guard let request else { return }
      self.request = nil
      job = nil
      let position = outcome == .found ? session?.searchPosition() : nil
      DispatchQueue.main.async { request.completion(outcome, position) }
    }
  }

  private func searchPosition() -> HistorySearchPosition? {
    guard let value = core?.searchPosition() else { return nil }
    return HistorySearchPosition(index: value.position, total: value.total, capped: value.capped)
  }

  package func find(_ query: String, completion: @escaping @MainActor (HistorySearchOutcome) -> Void) {
    search(query) { outcome, _ in completion(outcome) }
  }

  /// Searches the screen and its history with bounded scalar matching.
  /// Replaces any search in flight. A hit selects the newest match,
  /// marks the others and reports its position among all retained matches.
  public func search(_ query: String, options: TerminalSearchOptions = .init(), completion: @escaping SearchCompletion) {
    readBroker.submit { [self] in
      guard !closed else {
        DispatchQueue.main.async { completion(.cancelled, nil) }
        return
      }
      enqueue(.find(query, options, completion))
    }
  }

  /// Moves to the adjacent match of the accepted search, wrapping at the ends.
  /// Nil means no accepted match is still valid; the caller searches again.
  public func searchNavigate(older: Bool, completion: @escaping @MainActor (HistorySearchPosition?) -> Void) {
    readBroker.submit { [self] in
      guard !closed else {
        DispatchQueue.main.async { completion(nil) }
        return
      }
      enqueue(.searchNavigate(older, completion))
    }
  }

  /// Cancels any search in flight and removes the match decorations.
  public func searchClear() {
    readBroker.submit { [self] in
      guard !closed else { return }
      enqueue(.searchClear)
    }
  }
}
