import Darwin
import Foundation
import Testing
@testable import TerminalApp
@testable import TerminalEngine
import TerminalInterop
@testable import TerminalHost
@testable import TerminalUI

/// Core PTY session lifecycle, I/O FIFO ordering, startup integration, EOF
/// handling, notifications, and saturated cancellation tests.
/// Serialized: the scenarios own live PTYs and heavy child workloads.
@Suite(.serialized) @MainActor final class SessionTests {
  let harness = SessionTestHarness()

  @Test func splitInheritsCWD() async throws {
    defer { harness.closeOwned() }
    let splitFolder = FileManager.default.temporaryDirectory.appendingPathComponent("Terminal split 猫 #% \(UUID().uuidString)")
    do {
      try FileManager.default.createDirectory(at: splitFolder, withIntermediateDirectories: false)
    } catch {
      Issue.record("could not create split fixture: \(error)")
    }
    defer { try? FileManager.default.removeItem(at: splitFolder) }
    let splitAlias = splitFolder.appendingPathComponent("logical link")
    do {
      try FileManager.default.createSymbolicLink(atPath: splitAlias.path, withDestinationPath: splitFolder.path)
    } catch {
      Issue.record("could not create split alias: \(error)")
    }
    let splitURL = splitAlias.absoluteString
    let parent = harness.own(TerminalSession(launch: LaunchSpec(executable: "/bin/sh",
      arguments: ["/bin/sh", "-c", "stty -echo; cd -- \"$1\"; printf '\\033]7;%s\\007SPLIT_CWD_READY' \"$2\"; IFS= read -r line",
        "split-fixture", splitAlias.path, splitURL], cwd: "/tmp", launcher: SessionTestHarness.spec("").launcher)))
    var sibling: TerminalSession?
    var parentCWD: String?, childText = ""
    var parentEnded = false, siblingEnded = false, siblingMatched = false
    parent.onStatus = { if $0 == "Session finished" { parentEnded = true } }
    parent.onSnapshot = { snapshot in
      parentCWD = snapshot.cwd
      guard sibling == nil, snapshot.cwd == splitURL,
        snapshot.rows.flatMap({ $0.cells }).map({ $0.text }).joined().contains("SPLIT_CWD_READY")
      else { return }
      let launch = parent.siblingLaunch
      #expect(URL(fileURLWithPath: launch.cwd).resolvingSymlinksInPath().path == splitFolder.resolvingSymlinksInPath().path,
        "split sibling cwd resolved outside fixture: \(launch.cwd)")
      let child = self.harness.own(TerminalSession(launch: LaunchSpec(executable: "/bin/sh",
        arguments: ["/bin/sh", "-c", "printf 'SPLIT_CHILD_PWD=%s\\n' \"$PWD\""],
        cwd: launch.cwd, launcher: SessionTestHarness.spec("").launcher)))
      sibling = child
      child.onStatus = { if $0 == "Session finished" { siblingEnded = true } }
      child.onSnapshot = { snapshot in
        let text = snapshot.rows.flatMap { $0.cells }.map { $0.text }.joined()
        childText = text
        if let marker = text.range(of: "SPLIT_CHILD_PWD=") {
          let path = String(text[marker.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
          let actual = try? FileManager.default.attributesOfItem(atPath: path)
          let expected = try? FileManager.default.attributesOfItem(atPath: splitAlias.path)
          siblingMatched = siblingMatched || (path == splitAlias.path && actual?[.systemFileNumber] as? NSNumber != nil &&
            actual?[.systemFileNumber] as? NSNumber == expected?[.systemFileNumber] as? NSNumber)
        }
      }
      #expect(parent.input("\n"), "split parent rejected completion input")
    }
    _ = await TestEnvironment.wait { parentEnded && siblingEnded && siblingMatched }
    parent.close(); sibling?.close()
    #expect(siblingMatched, "split_inherits_cwd")
    #expect(parentEnded && siblingEnded, "split_children_reaped")
    #expect(parentEnded && siblingEnded && siblingMatched,
      "split cwd: parent=\(parentEnded), child=\(siblingEnded), match=\(siblingMatched), cwd=\(String(describing: parentCWD)), childText=\(childText)")
    await harness.expectOwnedReaped()
  }

  @Test func readBufferOwnedFIFOAndEOF() async throws {
    defer { harness.closeOwned() }
    // Queue many distinct read events behind resumable parser work. Every DSR
    // reply must preserve its original position command even after the next
    // PTY read reuses scratch storage; a final snapshot alone cannot prove it.
    let readBufferScript = #"""
      stty raw -echo
      exec /usr/bin/ruby -e '
      STDOUT.sync = true
      payload = "X\e[500000b"
      expected = ""
      8192.times do |i|
        row = i % 20 + 1
        column = i / 20 % 60 + 1
        payload << "\e[#{row};#{column}H\e[6n"
        expected << "\e[#{row};#{column}R"
      end
      STDOUT.write(payload)
      received = STDIN.read(expected.bytesize)
      marker = received == expected ? "READ_BUFFER_FIFO_OK" : "READ_BUFFER_FIFO_BAD"
      print "\e[2J\e[H#{marker}"
      '
      """#
    let readBuffer = harness.own(TerminalSession(launch: SessionTestHarness.spec(readBufferScript)))
    var readBufferOK = false, readBufferFinished = false
    var readBufferStats: [String: Any] = [:]
    readBuffer.onSnapshot = { snapshot in
      readBufferOK = snapshot.rows.flatMap { $0.cells }.map(\.text).joined().contains("READ_BUFFER_FIFO_OK")
    }
    readBuffer.onStatus = { if $0 == "Session finished" { readBufferFinished = true } }
    _ = await TestEnvironment.wait { readBufferOK && readBufferFinished }
    readBuffer.statistics { readBufferStats = $0 }
    _ = await TestEnvironment.wait { !readBufferStats.isEmpty }
    let receivedBytes = (readBufferStats["bytes_read"] as? NSNumber)?.uint64Value ?? 0
    let parsedBytes = (readBufferStats["bytes_parsed"] as? NSNumber)?.uint64Value ?? 0
    #expect(readBufferOK && readBufferFinished && receivedBytes > 65_536 && receivedBytes == parsedBytes && readBufferStats["read_ended"] as? Bool == true && readBufferStats["parser_ended"] as? Bool == true && (readBufferStats["queued_output_bytes"] as? Int) == 0, "read-buffer FIFO/EOF: marker=\(readBufferOK), finished=\(readBufferFinished), read=\(receivedBytes), parsed=\(parsedBytes), stats=\(readBufferStats)")
    readBuffer.close()
    await harness.expectOwnedReaped()
  }

  @Test func orderedModeEncodingAfterREP() async throws {
    defer { harness.closeOwned() }
    // A UI snapshot is deliberately coalesced, so it cannot timestamp parser order.
    // Check both sides of the resumable packet boundary directly, then exercise
    // Session's FIFO against a real PTY child below.
    if let orderingCore = helge_terminal_create(80, 24) {
      defer { helge_terminal_destroy(orderingCore) }
      let packet = Data("X\u{1b}[500000b\u{1b}[?2004h".utf8)
      let capture: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int) -> Void = {
        context, bytes, count in
        guard let context, let bytes, count > 0 else { return }
        Unmanaged<NSMutableData>.fromOpaque(context).takeUnretainedValue().append(bytes, length: count)
      }
      func encodePaste() -> Data {
        let encoded = NSMutableData()
        let accepted = "hello\nworld".withCString {
          helge_terminal_input(orderingCore, $0, 1, 0, 0, Unmanaged.passUnretained(encoded).toOpaque(), capture)
        }
        #expect(accepted, "ordering core rejected paste input")
        return encoded as Data
      }
      let firstAccepted = packet.withUnsafeBytes {
        helge_terminal_feed(orderingCore, $0.bindMemory(to: UInt8.self).baseAddress!, packet.count, 0)
      }
      #expect(firstAccepted < packet.count && helge_terminal_has_work(orderingCore),
        "REP packet did not yield before its mode suffix")
      #expect(encodePaste() == Data("hello\rworld".utf8), "input_before_mode_suffix_is_unbracketed")
      var accepted = firstAccepted
      packet.withUnsafeBytes { packet in
        let bytes = packet.bindMemory(to: UInt8.self)
        while accepted < packet.count || helge_terminal_has_work(orderingCore) {
          accepted += helge_terminal_feed(orderingCore, bytes.baseAddress!.advanced(by: accepted), packet.count - accepted, 0)
        }
      }
      #expect(encodePaste() == Data("\u{1b}[200~hello\rworld\u{1b}[201~".utf8), "input_after_accepted_output_is_bracketed")
    } else {
      Issue.record("could not create ordering core")
    }
    // The child validates the final PTY receipt, independent of snapshot cadence.
    let orderedScript =
      "stty raw -echo; exec /usr/bin/ruby -e 'STDOUT.sync=true; print \"X\\e[500000b\\e[?2004hREADY\"; s=STDIN.read(23); print(s==\"\\e[200~hello\\rworld\\e[201~\" ? \"\\r\\nORDERED_PASTE_OK\" : \"\\r\\nBAD_PASTE\")'"
    let ordered = harness.own(TerminalSession(launch: SessionTestHarness.spec(orderedScript)))
    var sent = false
    var done = false
    ordered.onSnapshot = { snapshot in
      let text = snapshot.rows.flatMap { $0.cells }.map { $0.text }.joined()
      if !sent && text.contains("X") {
        sent = true
        #expect(ordered.input("hello\nworld", key: 1), "input_admitted_for_ordered_output")
      }
      if text.contains("ORDERED_PASTE_OK") { done = true }
    }
    _ = await TestEnvironment.wait { done }
    #expect(done, "the child must receive the paste bracketed by the mode the earlier REP output set")
    ordered.close()
    await harness.expectOwnedReaped()
  }

  @Test func zshStartupGate() async throws {
    defer { harness.closeOwned() }
    // The bundled zsh integration emits A before its first line-init B. A
    // private FIFO makes that real boundary deterministic without a timer.
    let bundle = try SessionTestHarness.integrationBundle()
    defer { try? FileManager.default.removeItem(at: bundle.root) }
    zshFixture: do {
      let privateZdotdir = FileManager.default.temporaryDirectory
        .appendingPathComponent("terminal-zsh-ready-\(UUID().uuidString)", isDirectory: true)
      let releaseFIFO = privateZdotdir.appendingPathComponent("line-init-release")
      defer {
        try? FileManager.default.removeItem(at: privateZdotdir)
      }
      do {
        try FileManager.default.createDirectory(at: privateZdotdir, withIntermediateDirectories: true)
      } catch {
        Issue.record("could not create private ZDOTDIR fixture: \(error)")
      }
      guard mkfifo(releaseFIFO.path, 0o600) == 0 else {
        Issue.record("could not create startup FIFO: \(String(cString: strerror(errno)))")
        break zshFixture
      }
      let fifo = open(releaseFIFO.path, O_RDWR | O_NONBLOCK)
      guard fifo >= 0 else {
        Issue.record("could not open startup FIFO: \(String(cString: strerror(errno)))")
        break zshFixture
      }
      defer { close(fifo) }
      let quotedFIFO = "'" + releaseFIFO.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
      do {
        try """
          HISTFILE=/dev/null
          HISTSIZE=0
          SAVEHIST=0
          PROMPT='READY> '
          autoload -Uz add-zle-hook-widget
          typeset -g _terminal_ready_fifo=\(quotedFIFO)
          typeset -g _terminal_ready_fixture_waited=0
          function _terminal_ready_fixture_gate() {
            if (( ! _terminal_ready_fixture_waited )); then
              _terminal_ready_fixture_waited=1
              IFS= read -r _terminal_ready_release < "$_terminal_ready_fifo"
            fi
          }
          add-zle-hook-widget line-init _terminal_ready_fixture_gate
          """.write(
            to: privateZdotdir.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
      } catch {
        Issue.record("could not write private zsh fixture: \(error)")
        break zshFixture
      }
      let readyShell = harness.own(TerminalSession(launch: SessionTestHarness.zshSpec(
        launcher: bundle.launcher, environment: ["ZDOTDIR": privateZdotdir.path])))
      var sawDrawing = false
      var sawReady = false
      var startupCommandAttempts = 0
      var admittedAtA = false
      var releaseSent = false
      var startupDone = false
      var admittedAfterB = false
      let outputMarker = "ZSH_STARTUP_GATE_OK"
      func admitStartupCommand(after snapshot: TerminalSnapshot) -> Bool {
        guard snapshot.input_ready == true else { return false }
        startupCommandAttempts += 1
        return readyShell.input("printf '%s%s\\n' ZSH_STARTUP_GATE_ OK\r")
      }
      readyShell.onSnapshot = { snapshot in
        if snapshot.at_prompt && snapshot.input_ready != true {
          sawDrawing = true
          admittedAtA = admitStartupCommand(after: snapshot)
          if !releaseSent {
            let release = Array("go\n".utf8)
            releaseSent = release.withUnsafeBytes {
              Darwin.write(fifo, $0.baseAddress, $0.count) == release.count
            }
          }
        }
        if snapshot.input_ready == true && releaseSent {
          sawReady = true
          if startupCommandAttempts == 0 {
            admittedAfterB = admitStartupCommand(after: snapshot)
          }
        }
        startupDone = snapshot.rows.map { row in
          row.cells.map { $0.text }.joined().trimmingCharacters(in: .whitespaces)
        }.contains(outputMarker)
      }
      _ = await TestEnvironment.wait { startupDone }
      let commandRan = admittedAfterB && startupDone
      #expect(sawDrawing && releaseSent && sawReady && !admittedAtA && startupCommandAttempts == 1, "zsh startup gate did not observe A then B: drawing=\(sawDrawing), released=\(releaseSent), ready=\(sawReady)")
      #expect(commandRan, "zsh startup command was not executed after B")
      readyShell.close()
    }
    await harness.expectOwnedReaped()
  }

  @Test func finishedPTYRefusesInput() async throws {
    defer { harness.closeOwned() }
    let finished = harness.own(TerminalSession(launch: SessionTestHarness.spec("printf FINISHED_PTY_READY")))
    var finishedRead = false
    var statsInFlight = false
    _ = await TestEnvironment.wait {
      if !finishedRead && !statsInFlight {
        statsInFlight = true
        finished.statistics { stats in
          statsInFlight = false
          finishedRead = stats["read_ended"] as? Bool == true
        }
      }
      return finishedRead
    }
    #expect(finishedRead && !finished.input("unexpected input"), "a finished PTY must refuse text")
    var searchRetained = false
    finished.find("FINISHED_PTY_READY") { searchRetained = $0 == .found }
    _ = await TestEnvironment.wait { searchRetained }
    #expect(searchRetained, "a finished PTY must retain search")
    finished.close()
    await harness.expectOwnedReaped()
  }

  @Test func finishedPTYRetainsActions() async throws {
    defer { harness.closeOwned() }
    // EOF ends PTY input, not the read-only terminal owner. A final immutable
    // screen must still prove selection/copy and a projected link activation
    // after the short-lived child has been reaped; ordinary text remains
    // rejected because there is no writer.
    let finishedActions = harness.own(TerminalSession(launch: SessionTestHarness.rubySpec(#"""
      STDOUT.sync = true
      print "FINISHED_SELECT \e]8;;https://example.test/finished\e\\FINISHED_LINK\e]8;;\e\\"
      """#, [])))
    var finishedActionSnapshot: TerminalSnapshot?
    var finishedActionReadEnded = false
    var finishedActionReaped = false
    var finishedActionSelectionRequested = false
    var finishedActionSelectionCompleted = false
    var finishedActionSelectionPublished = false
    var finishedActionCopyRequested = false
    var finishedActionCopyText: String?
    var finishedActionLinkRequested = false
    var finishedActionLinkAccepted = false
    @MainActor final class SelectionBox { var value: TerminalSelectionSnapshot? }
    let finishedActionSelectionBeforeLink = SelectionBox()
    var finishedActionSelectionPreserved = false
    finishedActions.onStatus = { status in
      if status.hasPrefix("Process exited") { finishedActionReaped = true }
    }
    finishedActions.onSnapshot = { snapshot in
      let text = snapshot.rows.flatMap { $0.cells }.map(\.text).joined()
      if text.contains("FINISHED_SELECT") { finishedActionSnapshot = snapshot }
      if finishedActionSelectionCompleted, !snapshot.selection.segments.isEmpty {
        finishedActionSelectionPublished = true
      }
      if finishedActionLinkAccepted,
         snapshot.selection == finishedActionSelectionBeforeLink.value {
        finishedActionSelectionPreserved = true
      }
    }
    var statsInFlight = false
    _ = await TestEnvironment.wait {
      if !finishedActionReadEnded && !statsInFlight {
        statsInFlight = true
        finishedActions.statistics { stats in
          statsInFlight = false
          finishedActionReadEnded = stats["read_ended"] as? Bool == true
        }
      }
      return finishedActionReadEnded && finishedActionReaped && finishedActionSnapshot != nil
    }
    var finishedActionActivation: VisibleLinkProjection.Activation?
    if let snapshot = finishedActionSnapshot,
       let row = SessionTestHarness.selectionRow(snapshot, containing: "FINISHED_SELECT"),
       let start = snapshot.selectionHit(row: row, boundary: 0),
       let end = snapshot.selectionHit(row: row, boundary: "FINISHED_SELECT".utf8.count),
       let occurrence = VisibleLinkProjection(snapshot: snapshot).occurrences.first(where: {
         $0.target.absoluteString == "https://example.test/finished"
       })
    {
      finishedActionActivation = occurrence.activation
      finishedActionSelectionRequested = finishedActions.selection(
        .range(start: start, end: end, mode: .linear)) { result in
          if case .success = result { finishedActionSelectionCompleted = true }
        }
    }
    _ = await TestEnvironment.wait { finishedActionSelectionCompleted && finishedActionSelectionPublished }
    if let snapshot = finishedActionSnapshot, finishedActionSelectionCompleted,
       finishedActionSelectionPublished,
       !snapshot.selection.segments.isEmpty
    {
      finishedActionCopyRequested = finishedActions.selection(
        .copy(expectedSelectionRevision: snapshot.selection.revision)) { result in
          if case .success(let text) = result { finishedActionCopyText = text }
        }
    }
    _ = await TestEnvironment.wait { finishedActionCopyText != nil }
    if let activation = finishedActionActivation, finishedActionCopyText == "FINISHED_SELECT" {
      finishedActionSelectionBeforeLink.value = finishedActionSnapshot?.selection
      finishedActionLinkRequested = finishedActions.activateLink(activation) { result in
        if case .success(let target) = result {
          finishedActionLinkAccepted = target.absoluteString == "https://example.test/finished"
        }
      }
    }
    _ = await TestEnvironment.wait { finishedActionLinkAccepted && finishedActionSelectionPreserved }
    #expect(finishedActionReadEnded && finishedActionReaped && finishedActionSelectionRequested && finishedActionSelectionCompleted && finishedActionSelectionPublished && finishedActionCopyRequested && finishedActionCopyText == "FINISHED_SELECT" && finishedActionLinkRequested && finishedActionLinkAccepted && finishedActionSelectionPreserved, "finished PTY read-only actions: eof=\(finishedActionReadEnded), reaped=\(finishedActionReaped), selection=\(finishedActionSelectionCompleted), selection_published=\(finishedActionSelectionPublished), copy=\(String(describing: finishedActionCopyText)), link=\(finishedActionLinkAccepted), selection_preserved=\(finishedActionSelectionPreserved)")
    finishedActions.close()
    await harness.expectOwnedReaped()
  }

  @Test func aProgramsNotificationReachesTheHost() async throws {
    defer { harness.closeOwned() }
    let session = harness.own(TerminalSession(launch: SessionTestHarness.rubySpec(#"print "\e]99;i=s1:d=0;Session\e\\\e]99;i=s1:p=body;done\e\\"; sleep 0.5"#, [])))
    session.setNotificationsAvailable(true)
    var received: [TerminalNotificationRequest] = []
    session.onNotification = { received.append($0) }
    _ = await TestEnvironment.wait { !received.isEmpty }
    #expect(received.map(\.title) == ["Session"] && received.first?.body == "done" && received.first?.identifier == "s1")
    session.close()
    await harness.expectOwnedReaped()
  }

  @Test func saturatedPTYCancelClose() async throws {
    defer { harness.closeOwned() }
    // Fill a non-reading child's PTY. Urgent cancellation and closure must still run.
    let blocked = harness.own(TerminalSession(
      launch: SessionTestHarness.spec(#"stty raw -echo; printf '\033[?2004hBLOCK_READY'; exec /bin/sleep 30"#)))
    var started = false
    var reaped = false
    blocked.onStatus = { text in
      if text.hasPrefix("Process exited") { reaped = true }
    }
    blocked.onSnapshot = { snapshot in
      let text = snapshot.rows.flatMap { $0.cells }.map { $0.text }.joined()
      if !started && text.contains("BLOCK_READY") {
        started = true
        blocked.queue.suspend()
        #expect(blocked.input(String(repeating: "p", count: 1_048_576), key: 1), "a paste of one mebibyte must be accepted")
        #expect(!blocked.input(String(repeating: "p", count: 1_048_577), key: 1), "a paste over one mebibyte must be rejected")
        let slab = String(repeating: "f", count: 4096)
        for _ in 0..<1024 { if !blocked.input(slab) { break } }
        for _ in 0..<64 { if !blocked.input(key: 10) { break } }
        #expect(!blocked.input(key: 10), "ordinary input must report busy under ingress pressure")
        #expect(blocked.input("r", key: 200, event: 2), "a key release must be admitted under ingress pressure")
        blocked.queue.resume()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
          blocked.cancelPaste()
          blocked.close()
        }
      }
    }
    _ = await TestEnvironment.wait { reaped }
    #expect(reaped, "a saturated session must be reaped after cancel and close")
    blocked.close()
    await harness.expectOwnedReaped()
  }
}
