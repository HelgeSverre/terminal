import Foundation
import Testing
@testable import TerminalApp
@testable import TerminalEngine
import TerminalInterop
@testable import TerminalHost
@testable import TerminalUI

/// Session selection proofs, accessibility projection round-trips, link
/// activation across history, and resumable selection/link cancellation on close.
@Suite(.serialized) @MainActor final class SessionSelectionTests {
  let harness = SessionTestHarness()

  @Test func selectionThroughSession() async throws {
    defer { harness.closeOwned() }
    // Selection hits are proofs from the displayed snapshot. Let the child
    // overwrite the saved row before the owner sees the action, then exercise
    // a primary selection across an alternate-screen transition. The final
    // copy is followed in FIFO by a mode-changing PTY reply and an overwrite.
    let selectionScript = #"""
      STDOUT.sync = true
      system("stty raw -echo")
      print "STALE_TEXT"
      sleep 1
      print "\e[1;1HX"
      sleep 1
      print "\e[2J\e[HPRIMARY@TEXT"
      sleep 2
      print "\e[?1049hALT_TEXT"
      sleep 2
      print "\e[?1049l"
      input = STDIN.read(5)
      if input == "WORD\n"
        print "\e[?2004hRAW_CALLBACK_RECEIVED"
      end
      input = STDIN.read(1)
      if input == "q"
        print "ACCEPTED_INPUT_AFTER_COPY"
      end
      sleep 30
      """#
    let selectionSession = harness.own(TerminalSession(launch: SessionTestHarness.rubySpec(selectionScript, [])))
    var staleHit: TerminalSelectionHit?
    var staleRequested = false
    var staleRejected = false
    var primarySelectionRequested = false
    var primarySelectionCompleted = false
    var selectionWordProfileConfigured = false
    var accessibilityRangeRequested = false
    var accessibilityRangeCompleted = false
    var accessibilityCountersAreIndependent = false
    var accessibilityRequestedRange: NSRange?
    var accessibilityGetterCaptured = false
    var accessibilityRangeRoundTripped = false
    var accessibilityGetterRanges: [NSRange] = []
    var accessibilityGetterText: String?
    var selectionNonsemanticInputsSent = false
    var selectionNonsemanticOwnerProbe = false
    var selectionNonsemanticInputPreserved = false
    var alternateSelectionRequested = false
    var alternateSelectionCompleted = false
    var primaryRestored = false
    var selectionCopyRequested = false
    var selectionCopyText: String?
    var selectionCopyCompleted = false
    var selectionCopyBackpressureHeld = false
    var selectionCopyRawIssued = false
    var selectionCopyRawReached = false
    var selectionSemanticInputRequested = false
    var selectionModeAfterCopy = false
    var selectionClearedByAcceptedInput = false
    selectionSession.onSnapshot = { snapshot in
      if staleHit == nil, let row = SessionTestHarness.selectionRow(snapshot, containing: "STALE_TEXT") {
        staleHit = snapshot.selectionHit(row: row, boundary: 0)
      }
      if !staleRequested, let staleHit, snapshot.rows.indices.contains(staleHit.row),
         snapshot.rows[staleHit.row].revision != staleHit.rowRevision
      {
        staleRequested = selectionSession.selection(.begin(staleHit, granularity: .character)) { result in
          if case .failure(.staleTarget) = result { staleRejected = true }
        }
      }
      // This must use a received snapshot, not an independently constructed
      // presentation: snapshot revision tracks emulator mutations, whereas
      // presentation IDs identify immutable publications and intentionally
      // advance independently.
      if !snapshot.alternate, !accessibilityRangeRequested,
         let presentation = snapshot.selectionPresentation,
         presentation.snapshotID != snapshot.revision
      {
        let projection = AccessibilityProjection(snapshot: snapshot)
        if let stringRange = projection.text.range(of: "PRIMARY@TEXT") {
          let range = NSRange(stringRange, in: projection.text)
          if let request = projection.presentedRange(for: [range]) {
            accessibilityCountersAreIndependent = true
            accessibilityRequestedRange = range
            accessibilityRangeRequested = selectionSession.selection(
              .range(start: request.start, end: request.end, mode: request.mode)) { result in
                if case .success = result { accessibilityRangeCompleted = true }
              }
          }
        }
      }
      if !snapshot.alternate, accessibilityRangeCompleted, !accessibilityGetterCaptured,
         snapshot.selection.phase == .committed, !snapshot.selection.segments.isEmpty,
         let expectedRange = accessibilityRequestedRange
      {
        let projection = AccessibilityProjection(snapshot: snapshot)
        accessibilityGetterCaptured = true
        accessibilityGetterRanges = projection.selectedRanges()
        accessibilityGetterText = projection.selectedText()
        accessibilityRangeRoundTripped =
          accessibilityGetterRanges == [expectedRange]
          && accessibilityGetterText == "PRIMARY@TEXT"
      }
      if !snapshot.alternate, accessibilityGetterCaptured, !primarySelectionRequested,
         let row = SessionTestHarness.selectionRow(snapshot, containing: "PRIMARY@TEXT"),
         let hit = snapshot.selectionHit(row: row, boundary: "PRIMARY".utf8.count)
      {
        let profile = TerminalSelectionWordProfile(punctuation: "@")!
        selectionSession.configure(TerminalSessionConfiguration(selectionWordProfile: profile))
        selectionWordProfileConfigured = true
        primarySelectionRequested = selectionSession.selection(.begin(hit, granularity: .word)) { result in
          if case .success = result { primarySelectionCompleted = true }
        }
      }
      if snapshot.alternate, !alternateSelectionRequested,
         let row = SessionTestHarness.selectionRow(snapshot, containing: "ALT_TEXT"),
         let start = snapshot.selectionHit(row: row, boundary: 0),
         let end = snapshot.selectionHit(row: row, boundary: "ALT_TEXT".utf8.count)
      {
        alternateSelectionRequested = selectionSession.selection(.range(start: start, end: end, mode: .linear)) { result in
          if case .success = result { alternateSelectionCompleted = true }
        }
      }
      if !snapshot.alternate, primarySelectionCompleted, alternateSelectionCompleted,
         !snapshot.selection.segments.isEmpty
      {
        primaryRestored = true
        if !selectionCopyRequested {
          selectionCopyRequested = selectionSession.selection(
            .copy(expectedSelectionRevision: snapshot.selection.revision)) { result in
              if case .success(let text) = result {
                selectionCopyText = text
                selectionCopyCompleted = true
                selectionCopyRawIssued = true
                selectionSession.rawInput(Data("WORD\n".utf8))
              }
            }
          selectionCopyBackpressureHeld = !selectionSession.selection(
            .copy(expectedSelectionRevision: snapshot.selection.revision)) { _ in }
        }
      }
      if !snapshot.alternate, primarySelectionCompleted, !selectionNonsemanticInputsSent,
         !snapshot.selection.segments.isEmpty
      {
        selectionNonsemanticInputsSent =
          selectionSession.input(SessionTestHarness.shiftPress)
          && selectionSession.input(key: 2, event: 0)
          && selectionSession.input("r", key: 200, event: 2)
          && selectionSession.input("", key: 999)
        selectionSession.semanticProbe { _ in selectionNonsemanticOwnerProbe = true }
      }
      if !snapshot.alternate, selectionNonsemanticOwnerProbe, !snapshot.selection.segments.isEmpty {
        selectionNonsemanticInputPreserved = true
      }
      selectionModeAfterCopy = selectionModeAfterCopy
        || (snapshot.modes.bracketed_paste && SessionTestHarness.selectionRow(snapshot, containing: "RAW_CALLBACK_RECEIVED") != nil)
      selectionCopyRawReached = selectionCopyRawReached
        || SessionTestHarness.selectionRow(snapshot, containing: "RAW_CALLBACK_RECEIVED") != nil
      if selectionCopyRawReached, !selectionSemanticInputRequested {
        selectionSemanticInputRequested = selectionSession.input("q")
      }
      if SessionTestHarness.selectionRow(snapshot, containing: "ACCEPTED_INPUT_AFTER_COPY") != nil {
        selectionClearedByAcceptedInput = snapshot.selection.segments.isEmpty
      }
    }
    _ = await TestEnvironment.wait { staleRejected && selectionCopyCompleted && selectionCopyRawReached && selectionModeAfterCopy && selectionClearedByAcceptedInput }
    #expect(staleRequested && staleRejected, "stale selection: hit=\(staleHit != nil), requested=\(staleRequested), rejected=\(staleRejected)")
    #expect(primarySelectionRequested && primarySelectionCompleted && alternateSelectionRequested && alternateSelectionCompleted && primaryRestored, "cross-screen selection: primary=\(primarySelectionCompleted), alternate=\(alternateSelectionCompleted), restored=\(primaryRestored)")
    #expect(selectionCopyCompleted && selectionCopyText == "PRIMARY@TEXT" && selectionCopyRawReached, "selection copy: completed=\(selectionCopyCompleted), text=\(String(describing: selectionCopyText)), raw_receipt=\(selectionCopyRawReached)")
    #expect(selectionCopyCompleted && selectionModeAfterCopy, "selection mode FIFO: copy=\(selectionCopyCompleted), mode=\(selectionModeAfterCopy)")
    #expect(selectionWordProfileConfigured && primarySelectionCompleted && selectionCopyText == "PRIMARY@TEXT", "selection word profile: configured=\(selectionWordProfileConfigured), selected=\(primarySelectionCompleted), text=\(String(describing: selectionCopyText))")
    #expect(selectionNonsemanticInputsSent && selectionNonsemanticOwnerProbe && selectionNonsemanticInputPreserved, "selection nonsemantic input: sent=\(selectionNonsemanticInputsSent), probe=\(selectionNonsemanticOwnerProbe), preserved=\(selectionNonsemanticInputPreserved)")
    #expect(selectionCopyCompleted && selectionSemanticInputRequested && selectionClearedByAcceptedInput, "selection accepted input did not clear owner state: requested=\(selectionSemanticInputRequested), cleared=\(selectionClearedByAcceptedInput)")
    #expect(selectionCopyRawIssued && selectionCopyRawReached, "selection copy callback raw receipt: issued=\(selectionCopyRawIssued), received=\(selectionCopyRawReached)")
    #expect(selectionCopyRequested && selectionCopyBackpressureHeld, "selection copy completion did not retain its bounded delivery slot")
    #expect(accessibilityRangeRequested && accessibilityRangeCompleted && accessibilityCountersAreIndependent && accessibilityGetterCaptured && accessibilityRangeRoundTripped, "accessibility selection round trip: requested=\(accessibilityRangeRequested), completed=\(accessibilityRangeCompleted), independent_counters=\(accessibilityCountersAreIndependent), getter_snapshot=\(accessibilityGetterCaptured), expected=\(String(describing: accessibilityRequestedRange)), actual_ranges=\(accessibilityGetterRanges), actual_text=\(String(describing: accessibilityGetterText)), exact_getter=\(accessibilityRangeRoundTripped)")
    selectionSession.close()
    await harness.expectOwnedReaped()
  }

  @Test func linkActivationHistoryProof() async throws {
    defer { harness.closeOwned() }
    // Capture the activation only from the published link projection, then
    // let its unchanged row move into history before submitting it. Session
    // carries that exact URL plus immutable row proof; it must not reconstruct
    // a link from newer text or disturb the active selection state.
    let linkHistoryScript = #"""
      STDOUT.sync = true
      system("stty raw -echo")
      print "\e]8;;https://example.test/session-link\e\\https://example.test/session-link\e]8;;\e\\"
      if STDIN.read(1) == "h"
        print "\r\nfirst\r\nsecond\r\nLINK_HISTORY_READY"
      end
      sleep 30
      """#
    let linkHistory = harness.own(TerminalSession(launch: SessionTestHarness.rubySpec(linkHistoryScript, [])))
    var linkHistoryResizeRequested = false
    var linkHistoryActivation: VisibleLinkProjection.Activation?
    var linkHistoryOutputReceived = false
    var linkHistoryActivationRequested = false
    var linkHistoryAccepted = false
    var linkHistorySelectionBefore: TerminalSelectionSnapshot?
    var linkHistorySelectionPreserved = false
    linkHistory.onSnapshot = { snapshot in
      let text = snapshot.rows.flatMap { $0.cells }.map(\.text).joined()
      if !linkHistoryResizeRequested, text.contains("https://example.test/session-link") {
        linkHistoryResizeRequested = true
        linkHistory.resize(cols: 80, rows: 2)
        return
      }
      if linkHistoryActivation == nil, snapshot.rows.count == 2,
         let occurrence = VisibleLinkProjection(snapshot: snapshot).occurrences.first(where: {
           $0.target.absoluteString == "https://example.test/session-link"
         }), let activation = occurrence.activation
      {
        linkHistoryActivation = activation
        linkHistorySelectionBefore = snapshot.selection
        linkHistory.rawInput(Data("h".utf8))
      }
      if text.contains("LINK_HISTORY_READY") { linkHistoryOutputReceived = snapshot.history_rows > 0 }
      if linkHistoryOutputReceived, !linkHistoryActivationRequested, let activation = linkHistoryActivation {
        linkHistoryActivationRequested = linkHistory.activateLink(activation) { result in
          if case .success(let target) = result {
            linkHistoryAccepted = target.absoluteString == "https://example.test/session-link"
          }
        }
      }
      if linkHistoryAccepted, snapshot.selection == linkHistorySelectionBefore {
        linkHistorySelectionPreserved = true
      }
    }
    _ = await TestEnvironment.wait { linkHistoryAccepted && linkHistorySelectionPreserved }
    #expect(linkHistoryResizeRequested && linkHistoryActivation != nil && linkHistoryOutputReceived && linkHistoryActivationRequested && linkHistoryAccepted && linkHistorySelectionPreserved, "link history activation: resize=\(linkHistoryResizeRequested), proof=\(linkHistoryActivation != nil), history=\(linkHistoryOutputReceived), requested=\(linkHistoryActivationRequested), accepted=\(linkHistoryAccepted), selection_preserved=\(linkHistorySelectionPreserved)")
    linkHistory.close()
    await harness.expectOwnedReaped()
  }

  @Test func pendingLinkActivationClose() async throws {
    defer { harness.closeOwned() }
    // Use a large presented snapshot so validation has a pending turn. Post A
    // (admission) and B (close) from one owner turn: A queues Pump P behind
    // B, P begins and queues its continuation behind Close, so Close cancels
    // after begin but before any advance without timing assumptions.
    let pendingLinkScript = #"""
      STDOUT.sync = true
      system("stty raw -echo")
      print "\e]8;;https://example.test/pending-link\e\\https://example.test/pending-link\e]8;;\e\\"
      sleep 30
      """#
    let pendingLink = harness.own(TerminalSession(launch: SessionTestHarness.rubySpec(pendingLinkScript, [])))
    var pendingLinkResizeRequested = false
    var pendingLinkActivation: VisibleLinkProjection.Activation?
    nonisolated(unsafe) var pendingLinkAdmitted = false
    nonisolated(unsafe) var pendingLinkCloseRequested = false
    nonisolated(unsafe) var pendingLinkInputRejected = false
    nonisolated(unsafe) var pendingLinkCancelledCallbacks = 0
    var pendingLinkReaped = false
    pendingLink.onStatus = { status in
      if status.hasPrefix("Process exited") { pendingLinkReaped = true }
    }
    pendingLink.onSnapshot = { snapshot in
      let text = snapshot.rows.flatMap { $0.cells }.map(\.text).joined()
      if !pendingLinkResizeRequested, text.contains("https://example.test/pending-link") {
        pendingLinkResizeRequested = true
        pendingLink.resize(cols: 80, rows: 512)
        return
      }
      guard pendingLinkActivation == nil, snapshot.rows.count == 512,
            let occurrence = VisibleLinkProjection(snapshot: snapshot).occurrences.first(where: {
              $0.target.absoluteString == "https://example.test/pending-link"
            }), let activation = occurrence.activation
      else { return }
      pendingLinkActivation = activation
      pendingLink.queue.async {
        let admitted = pendingLink.activateLink(activation) { result in
          if case .failure(.cancelled) = result { pendingLinkCancelledCallbacks += 1 }
        }
        DispatchQueue.main.async { pendingLinkAdmitted = admitted }
        pendingLink.queue.async {
          pendingLink.close()
          let inputRejected = !pendingLink.input("x")
          DispatchQueue.main.async {
            pendingLinkCloseRequested = true
            pendingLinkInputRejected = inputRejected
          }
        }
      }
    }
    _ = await TestEnvironment.wait { pendingLinkReaped && pendingLinkCancelledCallbacks == 1 }
    #expect(pendingLinkResizeRequested && pendingLinkActivation != nil && pendingLinkAdmitted && pendingLinkCloseRequested && pendingLinkInputRejected && pendingLinkCancelledCallbacks == 1 && pendingLinkReaped, "pending link activation: resize=\(pendingLinkResizeRequested), proof=\(pendingLinkActivation != nil), admitted=\(pendingLinkAdmitted), close=\(pendingLinkCloseRequested), input_rejected=\(pendingLinkInputRejected), cancelled_callbacks=\(pendingLinkCancelledCallbacks), reaped=\(pendingLinkReaped)")
    await harness.expectOwnedReaped()
  }

  @Test func pendingSelectionClose() async throws {
    defer { harness.closeOwned() }
    // A 4,096-row selection makes both capture and copy resumable. Queue a
    // direct owner probe and urgent close behind the first copy pump: the
    // probe must run between bounded turns, while Close cancels the operation
    // before it can publish a copied string and reaps the owned PTY.
    let pendingSelectionScript = #"""
      STDOUT.sync = true
      system("stty raw -echo")
      print "SELECTION_RESIZE_READY"
      STDIN.read(1)
      row = "x" * 79
      4096.times { print row, "\r\n" }
      print "SELECTION_COPY_READY"
      sleep 30
      """#
    let pendingSelection = harness.own(TerminalSession(launch: SessionTestHarness.rubySpec(pendingSelectionScript, [])))
    var pendingSelectionResizeRequested = false
    var pendingSelectionCaptureRequested = false
    var pendingSelectionCaptureCompleted = false
    var pendingSelectionCopyRequested = false
    nonisolated(unsafe) var pendingSelectionCopyAdmitted = false
    nonisolated(unsafe) var pendingSelectionOwnerProbe = false
    nonisolated(unsafe) var pendingSelectionCloseRequested = false
    nonisolated(unsafe) var pendingSelectionInputRejected = false
    nonisolated(unsafe) var pendingSelectionCancelledCallbacks = 0
    var pendingSelectionReaped = false
    pendingSelection.onStatus = { status in
      if status.hasPrefix("Process exited") { pendingSelectionReaped = true }
    }
    pendingSelection.onSnapshot = { snapshot in
      if !pendingSelectionResizeRequested, SessionTestHarness.selectionRow(snapshot, containing: "SELECTION_RESIZE_READY") != nil {
        pendingSelectionResizeRequested = true
        pendingSelection.resize(cols: 80, rows: 4096)
        #expect(pendingSelection.input("g"), "pending selection fixture start was not admitted")
      }
      guard snapshot.rows.count == 4096,
            SessionTestHarness.selectionRow(snapshot, containing: "SELECTION_COPY_READY") != nil
      else { return }
      if !pendingSelectionCaptureRequested,
         let start = snapshot.selectionHit(row: 0, boundary: 0),
         let end = snapshot.selectionHit(row: snapshot.rows.count - 1, boundary: snapshot.cols)
      {
        pendingSelectionCaptureRequested = pendingSelection.selection(.range(start: start, end: end, mode: .linear)) { result in
          if case .success = result { pendingSelectionCaptureCompleted = true }
        }
      }
      guard pendingSelectionCaptureCompleted, !snapshot.selection.segments.isEmpty,
            !pendingSelectionCopyRequested
      else { return }
      pendingSelectionCopyRequested = true
      let copy = TerminalSelectionAction.copy(expectedSelectionRevision: snapshot.selection.revision)
      pendingSelection.queue.async {
        let admitted = pendingSelection.selection(copy) { result in
          if case .failure(.cancelled) = result { pendingSelectionCancelledCallbacks += 1 }
        }
        DispatchQueue.main.async { pendingSelectionCopyAdmitted = admitted }
        // A posts the copy admission, B posts C. A schedules the first pump P;
        // B schedules C after P. P begins/caches one bounded copy turn and
        // queues Q, then C runs before Q and queues urgent Close after it.
        pendingSelection.queue.async {
          pendingSelection.queue.async {
            DispatchQueue.main.async { pendingSelectionOwnerProbe = true }
            pendingSelection.close()
            let inputRejected = !pendingSelection.input("x")
            DispatchQueue.main.async {
              pendingSelectionCloseRequested = true
              pendingSelectionInputRejected = inputRejected
            }
          }
        }
      }
    }
    _ = await TestEnvironment.wait { pendingSelectionReaped && pendingSelectionCancelledCallbacks == 1 }
    #expect(pendingSelectionResizeRequested && pendingSelectionCaptureRequested && pendingSelectionCaptureCompleted && pendingSelectionCopyRequested && pendingSelectionCopyAdmitted && pendingSelectionOwnerProbe && pendingSelectionCloseRequested && pendingSelectionInputRejected && pendingSelectionCancelledCallbacks == 1 && pendingSelectionReaped, "pending selection: resize=\(pendingSelectionResizeRequested), capture=\(pendingSelectionCaptureCompleted), copy=\(pendingSelectionCopyAdmitted), probe=\(pendingSelectionOwnerProbe), close=\(pendingSelectionCloseRequested), input_rejected=\(pendingSelectionInputRejected), cancelled_callbacks=\(pendingSelectionCancelledCallbacks), reaped=\(pendingSelectionReaped)")
    await harness.expectOwnedReaped()
  }
}
