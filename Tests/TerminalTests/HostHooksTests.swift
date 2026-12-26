import Foundation
import Testing
import TerminalEngine
@testable import TerminalHost
@testable import TerminalUI
#if os(macOS)
import AppKit
#endif

@Suite(.serialized) @MainActor struct HostHooksTests {
  private final class ByteTapRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(bytes: Data, timestamp: UInt64, isMainThread: Bool)] = []
    var onRecord: (@Sendable () -> Void)?

    func record(_ bytes: Data, timestamp: UInt64) {
      let main = Thread.isMainThread
      let callback: (@Sendable () -> Void)?
      lock.lock()
      entries.append((bytes, timestamp, main))
      callback = onRecord
      lock.unlock()
      callback?()
    }

    var allBytes: Data {
      lock.lock(); defer { lock.unlock() }
      var combined = Data()
      for entry in entries { combined.append(entry.bytes) }
      return combined
    }

    var timestamps: [UInt64] {
      lock.lock(); defer { lock.unlock() }
      return entries.map(\.timestamp)
    }

    var sawMainThread: Bool {
      lock.lock(); defer { lock.unlock() }
      return entries.contains(where: \.isMainThread)
    }

    var count: Int {
      lock.lock(); defer { lock.unlock() }
      return entries.count
    }

    func clear() {
      lock.lock(); entries.removeAll(); lock.unlock()
    }
  }

  private static func isMonotonic(_ timestamps: [UInt64]) -> Bool {
    guard timestamps.count > 1 else { return true }
    for index in 1..<timestamps.count {
      if timestamps[index] < timestamps[index - 1] { return false }
    }
    return true
  }

  // MARK: - #71 OSC 133 command events

  @Test func headlessCommandEventsEmitABCDAndBoundQueue() throws {
    let terminal = try #require(HeadlessTerminal(columns: 80, rows: 24))
    terminal.feed("\u{1b}]7;file://host/tmp/work\u{07}")
    terminal.feed("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}echo hi\u{1b}]133;C\u{07}\r\nhi\r\n\u{1b}]133;D;7\u{07}")

    let events = terminal.takeCommandEvents()
    #expect(events.count == 4)
    guard events.count == 4 else { return }

    let promptRowID: UInt64
    if case .promptStarted(let rowID, let directory) = events[0] {
      promptRowID = rowID
      #expect(directory == "file://host/tmp/work")
    } else {
      Issue.record("expected promptStarted, got \(events[0])")
      return
    }
    #expect(events[1] == .promptInputReady(rowID: promptRowID))
    if case .commandStarted(let record) = events[2] {
      #expect(record.promptRowID == promptRowID)
      #expect(record.commandRowID == promptRowID)
      #expect(record.directory == "file://host/tmp/work")
      #expect(record.completed == false)
      #expect(record.exitStatus == nil)
    } else {
      Issue.record("expected commandStarted, got \(events[2])")
    }
    if case .commandFinished(let record) = events[3] {
      #expect(record.promptRowID == promptRowID)
      #expect(record.completed == true)
      #expect(record.exitStatus == 7)
      #expect(record.endRowID != nil)
    } else {
      Issue.record("expected commandFinished, got \(events[3])")
    }
    #expect(terminal.takeCommandEvents().isEmpty)

    // Alternate screen ignores OSC 133 command history and events.
    terminal.feed("\u{1b}[?1049h\u{1b}]133;A\u{07}\u{1b}]133;B\u{07}\u{1b}]133;C\u{07}\u{1b}]133;D;0\u{07}\u{1b}[?1049l")
    #expect(terminal.takeCommandEvents().isEmpty)

    // Queue cap is 256 events, dropping oldest.
    for index in 0..<270 {
      terminal.feed("\u{1b}]7;file://host/\(index)\u{07}\u{1b}]133;A\u{07}")
    }
    let bounded = terminal.takeCommandEvents()
    #expect(bounded.count == 256)
    if case .promptStarted(_, let firstDirectory) = bounded.first,
       case .promptStarted(_, let lastDirectory) = bounded.last {
      #expect(firstDirectory == "file://host/14")
      #expect(lastDirectory == "file://host/269")
    } else {
      Issue.record("unexpected bounded events endpoints")
    }
  }

  @Test func sessionCommandEventsDeliverOnMainActor() async throws {
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    defer { session.close() }

    var received: [TerminalCommandEvent] = []
    session.onCommandEvent = { event in
      received.append(event)
    }

    try #require(await TestEnvironment.wait { line.connection != nil })
    line.connection?.receive(Data("\u{1b}]7;file://host/proj\u{07}\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}ls\u{1b}]133;C\u{07}\r\n\u{1b}]133;D;0\u{07}".utf8))
    #expect(await TestEnvironment.wait { received.count == 4 })

    if case .promptStarted(_, let dir) = received[0] {
      #expect(dir == "file://host/proj")
    } else {
      Issue.record("expected promptStarted")
    }
    if case .promptInputReady = received[1] {} else {
      Issue.record("expected promptInputReady")
    }
    if case .commandStarted(let started) = received[2] {
      #expect(!started.completed)
    } else {
      Issue.record("expected commandStarted")
    }
    if case .commandFinished(let finished) = received[3] {
      #expect(finished.completed && finished.exitStatus == 0)
    } else {
      Issue.record("expected commandFinished")
    }
  }

  // MARK: - #72 TerminalSession.reset()

  #if os(macOS)
  @Test func sessionResetRestoresModesAlternateScreenAndKittyFlagsWithAttachedView() async throws {
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    let view = TerminalCanvasView(
      frame: NSRect(x: 0, y: 0, width: 600, height: 300),
      session: session,
      rendering: nil,
      clipboard: nil)
    defer {
      view.detach()
      session.close()
    }

    try #require(await TestEnvironment.wait { line.connection != nil })
    // Enter alternate screen, set bold+red SGR, bracketed paste, app cursor, and Kitty keyboard flags, then query Kitty flags.
    line.connection?.receive(Data("\u{1b}[?1049h\u{1b}[?2004h\u{1b}[?1h\u{1b}[>5u\u{1b}[?u\u{1b}[1;31mALT TEXT".utf8))
    try #require(await TestEnvironment.wait {
      view.snapshot?.alternate == true
        && view.snapshot?.modes.bracketed_paste == true
        && view.snapshot?.modes.application_cursor == true
        && line.sent.contains("\u{1b}[?5u")
        && view.visibleText.contains("ALT TEXT")
    })
    let preResetGeneration = view.snapshot?.selectionPresentation?.documentGeneration

    line.clear()
    var commands: [TerminalCommandEvent] = []
    session.onCommandEvent = { commands.append($0) }
    view.resetTerminal(nil)

    try #require(await TestEnvironment.wait {
      view.snapshot?.alternate == false
        && view.snapshot?.modes.bracketed_paste == false
        && view.snapshot?.modes.application_cursor == false
        && view.snapshot?.selectionPresentation?.documentGeneration != preResetGeneration
        && !view.visibleText.contains("ALT TEXT")
    })

    // Confirm Kitty keyboard flags are reset to 0 via protocol query.
    line.connection?.receive(Data("\u{1b}[?u".utf8))
    #expect(await TestEnvironment.wait { line.sent.contains("\u{1b}[?0u") })

    // Confirm SGR reset by writing plain text and inspecting cell rendition.
    line.connection?.receive(Data("plain".utf8))
    try #require(await TestEnvironment.wait { view.visibleText.contains("plain") })
    let cell = try #require(view.snapshot?.rows.first?.cells.first)
    #expect(cell.text == "p")
    #expect(!cell.style.bold)
    #expect(cell.style.foreground.packed == 0)

    // Attached view remains functional for post-reset command events.
    line.connection?.receive(Data("\u{1b}]133;A\u{07}".utf8))
    #expect(await TestEnvironment.wait { commands.count == 1 })
  }
  #endif

  @Test func sessionResetClearsPendingQueuesAndInFlightEvents() async throws {
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    defer { session.close() }

    var downloads: [TerminalDownloadRequest] = []
    var oscEvents: [TerminalOSCEvent] = []
    session.setObservedOSCCodes([9999])
    session.onDownload = { downloads.append($0) }
    session.onOSCEvent = { oscEvents.append($0) }

    try #require(await TestEnvironment.wait { line.connection != nil })
    let base64 = Data("abc".utf8).base64EncodedString()
    let fileName = Data("note.txt".utf8).base64EncodedString()
    line.connection?.receive(Data("\u{1b}]1337;File=name=\(fileName):\(base64)\u{07}".utf8))
    try #require(await TestEnvironment.wait { downloads.count == 1 })
    #expect(downloads[0].isAvailable)

    // Reset invalidates pending download offers and discards queued pre-reset events.
    session.reset()
    try #require(await TestEnvironment.wait { !downloads[0].isAvailable })
    #expect(oscEvents.isEmpty)

    // Observer configuration survives hard reset.
    line.connection?.receive(Data("\u{1b}]9999;after-reset\u{07}".utf8))
    #expect(await TestEnvironment.wait { oscEvents == [TerminalOSCEvent(code: 9999, payload: "after-reset")] })
  }

  // MARK: - #73 Custom OSC observer hooks

  @Test func headlessCustomOSCObservationSecurityAndBounds() throws {
    let terminal = try #require(HeadlessTerminal(columns: 80, rows: 24))
    terminal.observeOSC(codes: [9, 52, 1337, 5522, 9999])

    // Unrecognized code.
    terminal.feed("\u{1b}]9999;hello=world\u{1b}\\")
    // ConEmu OSC 9;4 progress payload (notifications are off by default).
    terminal.feed("\u{1b}]9;4;1;42\u{07}")
    // Built-in OSC 1337 still answers queries while also emitting an observed event.
    terminal.feed("\u{1b}]1337;ReportCellSize\u{07}")
    let replies = String(decoding: terminal.takeReplies(), as: UTF8.self)
    #expect(replies.contains("1337;ReportCellSize="))

    // Clipboard codes must NEVER be observed under any numeric spelling.
    let secret = Data("secret-clipboard".utf8).base64EncodedString()
    terminal.feed("\u{1b}]52;c;\(secret)\u{07}")
    terminal.feed("\u{1b}]52;p;\(secret)\u{07}")
    terminal.feed("\u{1b}]052;c;\(secret)\u{07}")
    terminal.feed("\u{1b}]5522;type=write:d=1;\u{07}")
    terminal.feed("\u{1b}]005522;type=read;\u{07}")

    // Oversized payload is bounded to 8192 UTF-8 bytes.
    let oversized = String(repeating: "x", count: 12_000)
    terminal.feed("\u{1b}]9999;\(oversized)\u{07}")

    // Unobserved code is ignored.
    terminal.feed("\u{1b}]8888;ignored\u{07}")

    let events = terminal.takeOSCEvents()
    #expect(events.count == 4)
    #expect(events[0] == TerminalOSCEvent(code: 9999, payload: "hello=world"))
    #expect(events[1] == TerminalOSCEvent(code: 9, payload: "4;1;42"))
    #expect(events[2] == TerminalOSCEvent(code: 1337, payload: "ReportCellSize"))
    #expect(events[3].code == 9999)
    #expect(events[3].payload.utf8.count == TerminalOSCEvent.maximumPayloadBytes)
    #expect(events.allSatisfy { $0.code != 52 && $0.code != 5522 })

    // Queue cap is 256 events, dropping oldest.
    for index in 0..<270 {
      terminal.feed("\u{1b}]9999;\(index)\u{07}")
    }
    let bounded = terminal.takeOSCEvents()
    #expect(bounded.count == 256)
    #expect(bounded.first == TerminalOSCEvent(code: 9999, payload: "14"))
    #expect(bounded.last == TerminalOSCEvent(code: 9999, payload: "269"))
  }

  @Test func sessionCustomOSCObservationDeliversWithNotificationsOffAndExcludesClipboard() async throws {
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    defer { session.close() }

    session.setNotificationsAvailable(false)
    session.setObservedOSCCodes([9, 52, 5522, 9999])

    var notifications: [TerminalNotificationRequest] = []
    var events: [TerminalOSCEvent] = []
    session.onNotification = { notifications.append($0) }
    session.onOSCEvent = { events.append($0) }

    try #require(await TestEnvironment.wait { line.connection != nil })
    let secret = Data("nope".utf8).base64EncodedString()
    line.connection?.receive(Data("\u{1b}]9;4;2;80\u{07}\u{1b}]52;p;\(secret)\u{07}\u{1b}]5522;type=read;\u{07}\u{1b}]9999;ok\u{07}".utf8))

    #expect(await TestEnvironment.wait { events.count == 2 })
    #expect(events == [
      TerminalOSCEvent(code: 9, payload: "4;2;80"),
      TerminalOSCEvent(code: 9999, payload: "ok"),
    ])
    #expect(notifications.isEmpty)
  }

  // MARK: - #74 Resize, initial grid, onResize, transport resize hint

  @Test func sessionInitialGridPublicResizeOnResizeAndTransportResizeHint() async throws {
    let line = RecordingTransport()
    let session = TerminalSession(transport: line, initialColumns: 100, initialRows: 30)
    defer { session.close() }

    var committedSizes: [(Int, Int)] = []
    var requestedSizes: [(Int, Int)] = []
    session.onResize = { columns, rows in committedSizes.append((columns, rows)) }
    session.onTransportResizeRequest = { columns, rows in requestedSizes.append((columns, rows)) }

    try #require(await TestEnvironment.wait { line.connection != nil && !line.sizes.isEmpty })
    #expect(line.sizes.first == [100, 30])

    // Same grid size (and pixel-only change) must not emit onResize.
    session.resize(columns: 100, rows: 30)
    session.resize(columns: 100, rows: 30, cellWidth: 10, cellHeight: 20)
    try await Task.sleep(for: .milliseconds(30))
    #expect(committedSizes.isEmpty)

    // Changing grid size emits onResize and notifies transport.
    session.resize(columns: 120, rows: 40)
    #expect(await TestEnvironment.wait { committedSizes.count == 1 && line.sizes.contains([120, 40, 960, 640]) })
    #expect(committedSizes[0].0 == 120 && committedSizes[0].1 == 40)

    // Transport resize hints validate bounds and forward to onTransportResizeRequest.
    let connection = try #require(line.connection)
    connection.requestResize(columns: 0, rows: 24)
    connection.requestResize(columns: 4097, rows: 24)
    connection.requestResize(columns: 4096, rows: 4096)
    connection.requestResize(columns: 132, rows: 43)
    #expect(await TestEnvironment.wait { requestedSizes.count == 1 })
    #expect(requestedSizes[0].0 == 132 && requestedSizes[0].1 == 43)

    // Ended connections ignore further resize hints.
    connection.end()
    connection.requestResize(columns: 90, rows: 25)
    try await Task.sleep(for: .milliseconds(30))
    #expect(requestedSizes.count == 1)

    // startsAtFirstGrid still launches immediately when valid initial dimensions are provided.
    let earlyLine = RecordingTransport()
    let earlySession = TerminalSession(transport: earlyLine, startsAtFirstGrid: true, initialColumns: 96, initialRows: 28)
    defer { earlySession.close() }
    try #require(await TestEnvironment.wait { earlyLine.sizes.first == [96, 28] })

    // Invalid or partial initial dimensions fall back to 80x24.
    let invalidLine = RecordingTransport()
    let invalidSession = TerminalSession(transport: invalidLine, initialColumns: 5000, initialRows: 24)
    defer { invalidSession.close() }
    try #require(await TestEnvironment.wait { invalidLine.sizes.first == [80, 24] })
  }

  // MARK: - #75 Read-only stream taps (onOutput / opt-in onInput)

  @Test func streamTapsDeliverRawBytesOffMainThreadInOrder() async throws {
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    defer { session.close() }

    // onInput is disabled (nil) by default.
    #expect(session.onInput == nil)

    let outputTap = ByteTapRecorder()
    let inputTap = ByteTapRecorder()
    session.onOutput = { bytes, timestamp in
      outputTap.record(bytes, timestamp: timestamp)
    }

    try #require(await TestEnvironment.wait { line.connection != nil })
    // Send before enabling onInput; nothing should be recorded.
    #expect(session.send(text: "before"))
    try #require(await TestEnvironment.wait { line.sent.contains("before") })
    #expect(inputTap.count == 0)

    session.onInput = { bytes, timestamp in
      inputTap.record(bytes, timestamp: timestamp)
    }

    // Re-entering onOutput/onInput mutation from inside callback must not deadlock.
    outputTap.onRecord = { [weak session] in
      _ = session?.onOutput != nil
    }

    let chunks = ["one:", "two:", "three:", "four"]
    for chunk in chunks {
      line.connection?.receive(Data(chunk.utf8))
    }
    #expect(await TestEnvironment.wait { String(decoding: outputTap.allBytes, as: UTF8.self) == "one:two:three:four" })
    #expect(!outputTap.sawMainThread)
    #expect(Self.isMonotonic(outputTap.timestamps))

    line.clear()
    #expect(session.send(text: "abc"))
    #expect(session.send(.enter))
    #expect(session.paste("xyz"))
    session.rawInput(Data("RAW".utf8))

    #expect(await TestEnvironment.wait { line.sent == "abc\rxyzRAW" })
    #expect(await TestEnvironment.wait { String(decoding: inputTap.allBytes, as: UTF8.self) == "abc\rxyzRAW" })
    #expect(!inputTap.sawMainThread)
    #expect(Self.isMonotonic(inputTap.timestamps))
  }

  @Test func ptySessionOutputTapReceivesOrderedBytesOffMainThread() async throws {
    let spec = LaunchSpec(
      executable: "/bin/sh",
      arguments: ["/bin/sh", "-c", "printf 'PTY-ALPHA-'; printf 'PTY-BETA'"],
      cwd: NSTemporaryDirectory())
    let session = TerminalSession(launch: spec)
    defer { session.close() }

    let outputTap = ByteTapRecorder()
    session.onOutput = { bytes, timestamp in
      outputTap.record(bytes, timestamp: timestamp)
    }

    #expect(await TestEnvironment.wait {
      String(decoding: outputTap.allBytes, as: UTF8.self).contains("PTY-ALPHA-PTY-BETA")
    })
    #expect(!outputTap.sawMainThread)
    #expect(Self.isMonotonic(outputTap.timestamps))
  }

  // MARK: - SwiftUI modifiers

  #if os(macOS)
  @Test func swiftUIHookModifiersWireThroughMakeAndUpdate() async throws {
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    defer { session.close() }

    var commands: [TerminalCommandEvent] = []
    var oscEvents: [TerminalOSCEvent] = []
    var resizes: [(Int, Int)] = []

    let bare = TerminalView(session: session, rendering: nil, clipboard: nil)
    let coordinator = bare.makeCoordinator()
    let view = bare.make(coordinator: coordinator)
    defer { view.detach() }

    // Unset modifiers must not clobber imperative session callbacks.
    var imperativeCalled = false
    session.onCommandEvent = { _ in imperativeCalled = true }
    bare.update(view, coordinator: coordinator)
    try #require(await TestEnvironment.wait { line.connection != nil })
    line.connection?.receive(Data("\u{1b}]133;A\u{07}".utf8))
    #expect(await TestEnvironment.wait { imperativeCalled })

    let wired = bare
      .onCommandEvent { commands.append($0) }
      .observedOSCCodes([9999])
      .onOSCEvent { oscEvents.append($0) }
      .onTerminalResize { resizes.append(($0, $1)) }
    wired.update(view, coordinator: coordinator)

    line.connection?.receive(Data("\u{1b}]133;A\u{07}\u{1b}]9999;via-swiftui\u{07}".utf8))
    session.resize(columns: 92, rows: 31)
    #expect(await TestEnvironment.wait {
      commands.count == 1 && oscEvents == [TerminalOSCEvent(code: 9999, payload: "via-swiftui")]
        && resizes.count == 1 && resizes[0].0 == 92 && resizes[0].1 == 31
    })
  }
  #endif
}
