#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

extension TerminalEmulator {
  var selectionScreen: TerminalSelectionScreen { usingAlternate ? .alternate : .primary }
  func validatedSelection() {
    if selection.hasPendingWork {
      if pendingSelectionRevision != revision { selection.cancel(in: &document, preservePrevious: false); pendingSelectionRevision = nil }
      else { return }
    }
    if selection.hasSelection { selection.validate(in: document, lookup: TerminalSelectionLookup(document)) }
  }
  private func selectionFailure(_ reason: TerminalSelectionFailure) -> TerminalSelectionProgress {
    selection.report(reason); selectionViewChanged()
    return .rejected(reason)
  }
  private func selectionViewChanged() {
    let previous = revision
    revision &+= 1
    if pendingResize?.revision == previous { pendingResize?.revision = revision }
    if pendingSelectionRevision == previous { pendingSelectionRevision = revision }
  }
  package var hasActiveSelection: Bool { selection.hasSelection(selectionScreen) }
  package func beginSelection(_ action: TerminalSelectionAction) -> TerminalSelectionProgress {
    guard pendingPresentedContent == nil else { return .rejected(.busy) }
    guard pendingResize == nil else { return selectionFailure(.busy) }
    if let error = selection.begin(action, in: &document, screen: selectionScreen,
      documentGeneration: selectionDocumentGeneration, geometryEpoch: geometryEpoch, snapshotID: selectionSnapshotID) {
      return selectionFailure(error)
    }
    if selection.hasPendingWork { pendingSelectionRevision = revision; return .pending }
    selectionViewChanged()
    return .completed(copiedText: nil)
  }
  package func advanceSelection() -> TerminalSelectionProgress {
    guard let expected = pendingSelectionRevision else { return selectionFailure(.noSelection) }
    guard expected == revision else { selection.cancel(in: &document, preservePrevious: false); pendingSelectionRevision = nil; return selectionFailure(.staleTarget) }
    guard let result = selection.advance(in: &document) else { return .pending }
    pendingSelectionRevision = nil
    switch result {
    case .failure(let error): return selectionFailure(error)
    case .success(let text): selectionViewChanged(); return .completed(copiedText: text)
    }
  }
  package func cancelSelection() { selection.cancel(in: &document, preservePrevious: pendingSelectionRevision == revision); pendingSelectionRevision = nil }
  package func beginPresentedContent(_ content: TerminalPresentedContent) -> TerminalPresentedContentProgress {
    guard pendingPresentedContent == nil, pendingResize == nil, !selection.hasPendingWork else { return .rejected(.busy) }
    let context = TerminalPresentationContext(documentGeneration: selectionDocumentGeneration,
      screen: selectionScreen, geometryEpoch: geometryEpoch, snapshotID: selectionSnapshotID, columns: columns)
    switch TerminalPresentedContentValidator.begin(content, context: context) {
    case .failure(let error): return .rejected(error)
    case .success(let validator):
      pendingPresentedContent = PendingPresentedContent(revision: revision, historyEpoch: historyEpoch, validator: validator)
      return .pending
    }
  }
  package func advancePresentedContent() -> TerminalPresentedContentProgress {
    guard let pending = pendingPresentedContent else { return .rejected(.cancelled) }
    guard pending.revision == revision, pending.historyEpoch == historyEpoch else {
      pendingPresentedContent = nil; return .rejected(.staleTarget)
    }
    let result = pending.validator.advance(in: document)
    if case .pending = result {} else { pendingPresentedContent = nil }
    return result
  }
  package func cancelPresentedContent() { pendingPresentedContent = nil }
}
