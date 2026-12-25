import Foundation
import Testing
@testable import TerminalApp
@testable import TerminalEngine
import TerminalInterop
@testable import TerminalHost
@testable import TerminalUI

/// Session history search, navigation, replacement cancellation, and close
/// cancellation tests.
@Suite(.serialized) @MainActor final class SessionSearchTests {
  let harness = SessionTestHarness()

  @Test func historySearch() async throws {
    defer { harness.closeOwned() }
    let searchable = harness.own(TerminalSession(launch: SessionTestHarness.spec(
      #"stty raw -echo; exec /usr/bin/ruby -e 'STDOUT.sync=true; 3000.times{|i| print(i==1000 ? "SEARCH_NEEDLE\r\n" : "row#{i}\r\n")}; print "SEARCH_READY"; STDIN.read(1)'"#)))
    var searchReady = false
    var searchFound = false
    var searchHighlighted = false
    searchable.onSnapshot = { snapshot in
      let text = snapshot.rows.flatMap { $0.cells }.map { $0.text }.joined()
      searchReady = searchReady || text.contains("SEARCH_READY")
      if !snapshot.search.isEmpty {
        searchHighlighted = !snapshot.following_tail && text.contains("SEARCH_NEEDLE")
      }
    }
    _ = await TestEnvironment.wait { searchReady }
    #expect(searchReady, "search fixture never reached ready marker")
    searchable.find("search_needle") { searchFound = $0 == .found }
    _ = await TestEnvironment.wait { searchFound && searchHighlighted }
    #expect(searchFound && searchHighlighted, "the search must be found and highlighted")
    // The accepted match set stays navigable and can be cleared.
    var navigated: HistorySearchPosition?
    var navigationAnswered = false
    searchable.searchNavigate(older: true) { navigated = $0; navigationAnswered = true }
    _ = await TestEnvironment.wait { navigationAnswered }
    #expect((navigated?.total ?? 0) >= 1 && navigated?.capped == false, "accepted matches must stay navigable")
    var clearedAnswered = false
    searchable.searchClear()
    searchable.searchNavigate(older: true) { clearedAnswered = $0 == nil }
    _ = await TestEnvironment.wait { clearedAnswered }
    #expect(clearedAnswered, "clearing a search must drop its matches")
    var replacementCancelled = false, latestCompleted = false, ownerProbeFast = false
    searchable.find("missing-query-one") { replacementCancelled = $0 == .cancelled }
    searchable.find("search_needle") { latestCompleted = $0 == .found }
    // The owner answers while the search runs on its own queue. The bound
    // is loose: it tells an owner held for the whole search from a busy machine.
    var probeAnswered = false
    searchable.semanticProbe { delay in ownerProbeFast = delay < 2_000; probeAnswered = true }
    _ = await TestEnvironment.wait { latestCompleted && probeAnswered }
    #expect(replacementCancelled, "a replaced search query must be cancelled")
    #expect(latestCompleted, "the latest search query must complete")
    #expect(ownerProbeFast, "the owner must answer a probe during a search")
    var closeCancelled = false
    searchable.find("missing-during-close") { closeCancelled = $0 == .cancelled }
    searchable.close()
    _ = await TestEnvironment.wait { closeCancelled }
    #expect(closeCancelled, "closing the session must cancel the running search")
    await harness.expectOwnedReaped()
  }
}
