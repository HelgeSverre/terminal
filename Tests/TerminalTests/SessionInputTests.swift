import Foundation
import Testing
@testable import TerminalApp
@testable import TerminalEngine
import TerminalInterop
@testable import TerminalHost
@testable import TerminalUI

/// PTY input delivery, key metadata bounds, viewport anchoring, and snapshot
/// cadence under idle key input.
@Suite(.serialized) @MainActor final class SessionInputTests {
  let harness = SessionTestHarness()

  @Test func committedTextRoundTrip() async throws {
    defer { harness.closeOwned() }
    // Automation and IME commits use key=0: the C ABI must forward the full
    // committed string rather than silently reducing it to its first scalar.
    let committed = harness.own(TerminalSession(launch: SessionTestHarness.spec("stty raw -echo; exec /bin/cat")))
    var committedEchoed = false
    committed.onSnapshot = { snapshot in
      let text = snapshot.rows.flatMap { $0.cells }.map { $0.text }.joined()
      committedEchoed = committedEchoed || text.contains("AUTOMATION_TEXT")
    }
    #expect(committed.input("AUTOMATION_TEXT\n"), "committed text input was rejected")
    _ = await TestEnvironment.wait { committedEchoed }
    #expect(committedEchoed, "committed_text_round_trip")
    committed.close()
    await harness.expectOwnedReaped()
  }

  @Test func physicalKeyReachesPTY() async throws {
    defer { harness.closeOwned() }
    let physical = harness.own(TerminalSession(launch: SessionTestHarness.spec(
      #"stty raw -echo; exec /usr/bin/ruby -e 'STDOUT.sync=true; print "PHYSICAL_READY"; key=STDIN.read(1); print(key=="!" ? "\r\nPHYSICAL_KEY_OK" : "\r\nPHYSICAL_KEY_BAD")'"#)))
    var physicalSent = false, physicalDone = false, physicalAdmitted = false
    physical.onSnapshot = { snapshot in
      let text = snapshot.rows.flatMap { $0.cells }.map { $0.text }.joined()
      if !physicalSent && text.contains("PHYSICAL_READY") {
        physicalSent = true
        physicalAdmitted = physical.input(TerminalKeyEvent(
          text: "!", logical: "1", shifted: "!", baseLayout: "1", legacyText: "!", key: 200,
          modifiers: 1, event: 0))
      }
      physicalDone = physicalDone || text.contains("PHYSICAL_KEY_OK")
    }
    _ = await TestEnvironment.wait { physicalDone }
    #expect(physicalAdmitted && physicalDone, "the physical key event must reach the PTY as \"!\"")
    physical.close()
    await harness.expectOwnedReaped()
  }

  @Test func typedKeyMetadataBounds() async throws {
    defer { harness.closeOwned() }
    // Typed key metadata is retained across the owner queue. Enormous retained
    // or expanded wire input must be rejected before it can stall the PTY.
    let bounded = harness.own(TerminalSession(launch: SessionTestHarness.spec("sleep 1")))
    var boundedStatuses: [String] = []
    bounded.onStatus = { boundedStatuses.append($0) }
    let oversizedMetadata = TerminalKeyEvent(
      text: "", logical: String(repeating: "l", count: 2 * 1024 * 1024),
      shifted: "", baseLayout: "", legacyText: "", key: 200, modifiers: 0, event: 0)
    let oversizedLegacyMetadata = TerminalKeyEvent(
      text: "", logical: "", shifted: "", baseLayout: "",
      legacyText: String(repeating: "l", count: 2 * 1024 * 1024), key: 200, modifiers: 2, event: 0)
    let impossibleExpansion = TerminalKeyEvent(
      text: String(repeating: "x", count: 800_000), logical: "x",
      shifted: "", baseLayout: "x", legacyText: "", key: 200, modifiers: 0, event: 0)
    let shiftedKey = TerminalKeyEvent(
      text: "!", logical: "1", shifted: "!", baseLayout: "1", legacyText: "!", key: 200,
      modifiers: 1, event: 0)
    let modifierKey = TerminalKeyEvent(
      text: "", logical: "", shifted: "", baseLayout: "", legacyText: "", key: 400,
      modifiers: 1, event: 0)
    let metadataRejected = !bounded.input(oversizedMetadata)
    let legacyMetadataRejected = !bounded.input(oversizedLegacyMetadata)
    let expansionRejected = !bounded.input(impossibleExpansion)
    #expect(bounded.input(shiftedKey) && bounded.input(modifierKey), "typed key paths must be admitted")
    await SessionTestHarness.pause(0.05)
    #expect(metadataRejected && boundedStatuses.contains("Input busy"), "oversized typed metadata must be rejected")
    #expect(legacyMetadataRejected && boundedStatuses.contains("Input busy"), "oversized typed legacy metadata must be rejected")
    #expect(expansionRejected && boundedStatuses.contains("Key input exceeds write limit"), "an impossible expansion must be rejected")
    bounded.close()
    #expect(!SessionTestHarness.shiftPress.isKeyAction && !SessionTestHarness.commandPress.isKeyAction,
      "modifier-only key events were classified as typing")
    await harness.expectOwnedReaped()
  }

  @Test func modifierKeysPreserveViewport() async throws {
    defer { harness.closeOwned() }
    func preservesModifierViewport(kitty: Bool) async -> Bool {
      let mode = kitty ? "print \"\\e[=8u\"; " : ""
      let read = kitty ? 2 : 1
      let modifierView = harness.own(TerminalSession(launch: SessionTestHarness.spec(
        "stty raw -echo; exec /usr/bin/ruby -e 'STDOUT.sync=true; \(mode)30.times{|i| print \"modifier#{i}\\r\\n\"}; print \"MODIFIER_READY\"; STDIN.read(\(read)); print \"MODIFIER_TICK\"; sleep 1'")))
      var phase = 0
      var revision: UInt64 = 0
      var rows: [RowSnapshot] = []
      var passed = false
      modifierView.onSnapshot = { snapshot in
        let text = snapshot.rows.flatMap { $0.cells }.map { $0.text }.joined()
        switch phase {
        case 0 where text.contains("MODIFIER_READY"):
          phase = 1
          modifierView.scroll(3)
        case 1 where !snapshot.following_tail:
          phase = 2
          revision = snapshot.revision
          rows = snapshot.rows
          #expect(modifierView.input(SessionTestHarness.shiftPress), "shift modifier input was rejected")
          #expect(modifierView.input(SessionTestHarness.commandPress), "command modifier input was rejected")
          if !kitty { modifierView.rawInput(Data([0])) }
        case 2 where snapshot.revision > revision:
          passed = !snapshot.following_tail && snapshot.scroll_offset == 3 && snapshot.rows == rows
          phase = 3
        default: break
        }
      }
      _ = await TestEnvironment.wait { phase == 3 }
      modifierView.close()
      return phase == 3 && passed
    }
    let legacyPreserved = await preservesModifierViewport(kitty: false)
    let kittyPreserved = await preservesModifierViewport(kitty: true)
    #expect(legacyPreserved, "modifier keys must preserve the anchored viewport (legacy keyboard mode)")
    #expect(kittyPreserved, "modifier keys must preserve the anchored viewport (kitty keyboard mode)")
    await harness.expectOwnedReaped()
  }

  @Test func viewportAnchoringAndClosedInput() async throws {
    defer { harness.closeOwned() }
    // These events pass through the real owner FIFO and typed snapshot bridge.
    // Focus reports and a paired release must not make history jump to the tail.
    let view = harness.own(TerminalSession(launch: SessionTestHarness.spec(
      #"stty raw -echo; exec /usr/bin/ruby -e 'STDOUT.sync=true; 30.times{|i| print "row#{i}\r\n"}; print "VIEW_READY"; STDIN.read(1); print "\r\nVIEW_NEW_OUTPUT"'"#)))
    var viewPhase = 0
    var capturedRows: [RowSnapshot] = []
    view.onSnapshot = { snapshot in
      let text = snapshot.rows.flatMap { $0.cells }.map { $0.text }.joined()
      switch viewPhase {
      case 0 where text.contains("VIEW_READY"):
        viewPhase = 1
        view.scroll(3)
      case 1 where !snapshot.following_tail:
        #expect(snapshot.scroll_offset == 3, "scrolling must anchor the viewport")
        capturedRows = snapshot.rows
        viewPhase = 2
        #expect(view.input(key: 2, event: 1), "focus event was rejected")
        #expect(view.input("r", key: 200, event: 2), "key release event was rejected")
        // No-op inputs do not emit a redundant snapshot; a FIFO scroll(0)
        // barrier publishes the post-input state so phase 2 can verify it.
        view.scroll(0)
      case 2:
        #expect(!snapshot.following_tail && snapshot.scroll_offset == 3 && snapshot.rows == capturedRows, "focus and key release must preserve the anchored viewport")
        viewPhase = 3
        #expect(view.input("x", key: 200), "typing input was rejected")
      case 3 where text.contains("VIEW_NEW_OUTPUT"):
        #expect(snapshot.following_tail && snapshot.scroll_offset == 0, "typing must follow the tail")
        viewPhase = 4
      default: break
      }
    }
    _ = await TestEnvironment.wait { viewPhase == 4 }
    #expect(viewPhase == 4, "the viewport scenario stopped in phase \(viewPhase)")
    var shutdownStatuses: [String] = []
    view.onStatus = { shutdownStatuses.append($0) }
    view.close()
    #expect(!view.input(key: 2, event: 0), "closed session admitted focus event")
    #expect(!view.input("r", key: 200, event: 2), "closed session admitted key release")
    await SessionTestHarness.pause(0.05)
    #expect(!shutdownStatuses.contains { $0.hasPrefix("Input") }, "closed focus and key releases must be quiet")
    #expect(!view.input("user text"), "closed session admitted text")
    await SessionTestHarness.pause(0.05)
    #expect(shutdownStatuses.contains("Input closed"), "closed text input must be reported")
    await harness.expectOwnedReaped()
  }

  @Test func idleKeyInputDoesNotPublishSpuriousSnapshot() async throws {
    defer { harness.closeOwned() }
    // When already following the tail with no active selection, key input must
    // not trigger an immediate snapshot before the child's echo arrives; doing
    // so would consume the 8 ms leading-edge publish window and delay the echo.
    let session = harness.own(TerminalSession(launch: SessionTestHarness.spec(
      #"stty raw -echo; exec /usr/bin/ruby -e 'STDOUT.sync=true; print "IDLE_READY"; STDIN.read(1); sleep 0.05; print "ECHOED"'"#)))
    var ready = false
    var snapshotsBeforeEcho = 0
    var sawEcho = false
    session.onSnapshot = { snapshot in
      let text = snapshot.rows.flatMap { $0.cells }.map { $0.text }.joined()
      if !ready {
        if text.contains("IDLE_READY") {
          ready = true
          #expect(session.input(TerminalKeyEvent(
            text: "x", logical: "x", shifted: "", baseLayout: "x", legacyText: "x",
            key: 0, modifiers: 0, event: 0)), "idle key input was rejected")
        }
        return
      }
      if text.contains("ECHOED") {
        sawEcho = true
      } else {
        snapshotsBeforeEcho += 1
      }
    }
    _ = await TestEnvironment.wait { sawEcho }
    #expect(sawEcho, "child never echoed after idle key input")
    #expect(snapshotsBeforeEcho == 0, "idle key input published \(snapshotsBeforeEcho) spurious pre-echo snapshot(s)")
    session.close()
    await harness.expectOwnedReaped()
  }
}
