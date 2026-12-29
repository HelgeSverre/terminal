import AppKit
import Testing
@testable import TerminalApp
@testable import TerminalEngine
@testable import TerminalHost
@testable import TerminalUI

/// Kitty's clipboard protocol (OSC 5522) and its paste events (mode 5522).
@Suite(.serialized) @MainActor struct KittyClipboardTests {
  private static func b64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
  private static func osc(_ payload: String) -> String { "\u{1b}]5522;\(payload)\u{1b}\\" }
  private static func status(_ type: String, _ status: String) -> String { osc("type=\(type):status=\(status)") }

  @Test func writesAreAssembledByTypeAndBounded() throws {
    let terminal = try #require(HeadlessTerminal(columns: 10, rows: 2))
    let core = terminal.core
    terminal.feed(Self.osc("type=write") + Self.osc("type=wdata:mime=\(Self.b64("text/plain"));\(Self.b64("Hel"))")
      + Self.osc("type=wdata:mime=\(Self.b64("text/plain"));\(Self.b64("lo"))")
      + Self.osc("type=wdata:mime=\(Self.b64("text/html"));\(Self.b64("<b>Hello</b>"))")
      + Self.osc("type=walias:mime=\(Self.b64("text/plain"));\(Self.b64("text/x-note"))") + Self.osc("type=wdata"))
    let writes = core.takeClipboardWrites()
    #expect(writes.count == 1)
    #expect(writes.first?.items == [
      ClipboardItem(mime: "text/plain", data: Data("Hello".utf8)), ClipboardItem(mime: "text/html", data: Data("<b>Hello</b>".utf8)),
      ClipboardItem(mime: "text/x-note", data: Data("Hello".utf8)),
    ])
    #expect(terminal.takeReplies().isEmpty, "answered when the host decides")
    #expect(core.completeClipboardRequest(try #require(writes.first?.id), allowed: false))
    #expect(String(decoding: terminal.takeReplies(), as: UTF8.self) == Self.status("write", "EPERM"))

    // An invalid packet fails the write, and the rest of it is ignored.
    terminal.feed(Self.osc("type=write") + Self.osc("type=wdata:mime=\(Self.b64("text/plain"));***")
      + Self.osc("type=wdata:mime=\(Self.b64("text/plain"));\(Self.b64("x"))") + Self.osc("type=wdata"))
    #expect(String(decoding: terminal.takeReplies(), as: UTF8.self) == Self.status("write", "EINVAL"))
    #expect(core.takeClipboardWrites().isEmpty)
    terminal.feed(Self.osc("type=write:loc=primary"))
    #expect(String(decoding: terminal.takeReplies(), as: UTF8.self) == Self.status("write", "ENOSYS"))
    let chunk = Data(repeating: 65, count: 4096).base64EncodedString()
    terminal.feed(Self.osc("type=write") + String(repeating: Self.osc("type=wdata:mime=\(Self.b64("text/plain"));\(chunk)"), count: 257))
    terminal.feed(Self.osc("type=wdata"))
    let largeWrites = core.takeClipboardWrites()
    #expect(largeWrites.count == 1)
    #expect(largeWrites.first?.items.first?.data.count == 257 * 4096)
    #expect(core.completeClipboardRequest(try #require(largeWrites.first?.id), allowed: true))
    #expect(String(decoding: terminal.takeReplies(), as: UTF8.self) == Self.status("write", "DONE"))

    // Oversized MIME names (>255 UTF-8 bytes) fail with EINVAL.
    let longMime = Self.b64("text/" + String(repeating: "a", count: 252))
    terminal.feed(Self.osc("type=write") + Self.osc("type=wdata:mime=\(longMime);\(Self.b64("x"))"))
    #expect(String(decoding: terminal.takeReplies(), as: UTF8.self) == Self.status("write", "EINVAL"))

    // Alias expansion counts toward the 64 MiB write budget and returns EFBIG when exceeded.
    var parser = KittyClipboard()
    #expect(parser.consume("type=write") == .none)
    let sixteenMiB = Data(repeating: 66, count: 16 * 1024 * 1024).base64EncodedString()
    #expect(parser.consume("type=wdata:mime=\(Self.b64("text/plain"));\(sixteenMiB)") == .none)
    #expect(parser.consume("type=walias:mime=\(Self.b64("text/plain"));\(Self.b64("a/1 a/2 a/3 a/4"))") == .none)
    #expect(parser.consume("type=wdata") == .reply(Self.status("write", "EFBIG")))

    // Pending queued OSC 5522 writes share the 64 MiB cap while OSC 52 keeps its 1 MiB cap.
    let halfMax = Data(repeating: 67, count: 33 * 1024 * 1024)
    #expect(core.enqueueClipboard([ClipboardItem(mime: "application/octet-stream", data: halfMax)], kitty: true))
    #expect(!core.enqueueClipboard([ClipboardItem(mime: "application/octet-stream", data: halfMax)], kitty: true))
    #expect(!core.enqueueClipboard([ClipboardItem.text(Data(repeating: 68, count: OSC52Decoder.maximumDecodedBytes + 1))], kitty: false))
    let queued = core.takeClipboardWrites()
    #expect(queued.count == 1)
    #expect(core.completeClipboardRequest(try #require(queued.first?.id), allowed: true))
    _ = terminal.takeReplies()
    #expect(core.enqueueClipboard([ClipboardItem(mime: "application/octet-stream", data: halfMax)], kitty: true))
    let drained = core.takeClipboardWrites()
    #expect(core.completeClipboardRequest(try #require(drained.first?.id), allowed: true))
    _ = terminal.takeReplies()
  }

  @Test func readsAreHandedToTheHost() throws {
    let terminal = try #require(HeadlessTerminal(columns: 10, rows: 2))
    terminal.feed(Self.osc("type=read;\(Self.b64("."))") + Self.osc("type=read:pw=\(Self.b64("s3cret")):name=\(Self.b64("Paste event"));\(Self.b64("text/plain image/png"))")
      + Self.osc("type=read:pw=\(Self.b64("nameless"));\(Self.b64("text/plain"))"))
    #expect(terminal.core.takeClipboardReads() == [
      KittyClipboard.Read(types: nil, password: nil), KittyClipboard.Read(types: ["text/plain", "image/png"], password: "s3cret"),
      KittyClipboard.Read(types: ["text/plain"], password: nil),
    ], "a password without a name does not count")
    terminal.feed(Self.osc("type=read:loc=primary;\(Self.b64("."))"))
    #expect(String(decoding: terminal.takeReplies(), as: UTF8.self) == Self.status("read", "ENOSYS"))
    // Data is sent in chunks of at most 4096 bytes before encoding.
    let reply = String(decoding: KittyClipboard.readReply(items: [ClipboardItem(mime: "text/plain", data: Data(count: 5000))]), as: UTF8.self)
    #expect(reply.components(separatedBy: "status=DATA").count == 3 && reply.hasSuffix(Self.status("read", "DONE")))
    #expect(String(decoding: KittyClipboard.readReply(items: nil), as: UTF8.self) == Self.status("read", "EPERM"))
  }

  @Test func pasteEventsAreAModeThatResets() throws {
    let terminal = try #require(HeadlessTerminal(columns: 10, rows: 2))
    func mode() -> String { terminal.feed("\u{1b}[?5522$p"); return String(decoding: terminal.takeReplies(), as: UTF8.self) }
    #expect(mode() == "\u{1b}[?5522;2$y")
    terminal.feed("\u{1b}[?5522h")
    #expect(mode() == "\u{1b}[?5522;1$y")
    #expect(terminal.core.snapshotValue(scroll: nil, now: 0).snapshot?.modes.paste_events == true)
    terminal.feed("\u{1b}[!p")
    #expect(mode() == "\u{1b}[?5522;2$y", "DECSTR resets it")
    terminal.feed("\u{1b}[?5522h\u{1b}c")
    #expect(mode() == "\u{1b}[?5522;2$y", "RIS resets it")
  }

  @Test func aProgramWritesReadsAndHandlesAPaste() async throws {
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("no.helgesverre.terminal.tests.kitty.\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    pasteboard.clearContents()
    // What the user is asked, and answers.
    final class User { var asked: [[String]] = []; var answer = ClipboardReadAnswer.allowOnce; var remembered = 0 }
    let user = User()
    let clipboard = ClipboardAccess(pasteboard: pasteboard, decideRead: { _, types, _, _, reply in
      user.asked.append(types); reply(user.answer); return nil
    })
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    defer { session.close() }
    let view = TerminalCanvasView(frame: .zero, session: session, rendering: nil, clipboard: clipboard)
    #expect(await TestEnvironment.wait { line.connection != nil })
    func program(_ text: String) { line.connection?.receive(Data(text.utf8)) }

    program(Self.osc("type=write") + Self.osc("type=wdata:mime=\(Self.b64("text/plain"));\(Self.b64("copied"))")
      + Self.osc("type=wdata:mime=\(Self.b64("text/html"));\(Self.b64("<i>copied</i>"))") + Self.osc("type=wdata"))
    #expect(await TestEnvironment.wait { line.sent.contains(Self.status("write", "DONE")) })
    #expect(pasteboard.string(forType: .string) == "copied" && pasteboard.string(forType: .html) == "<i>copied</i>")

    line.clear()
    program(Self.osc("type=read;\(Self.b64("."))"))
    #expect(await TestEnvironment.wait { line.sent.contains(Self.status("read", "DONE")) })
    #expect(line.sent.contains("mime=\(Self.b64("."));\(Self.b64("text/plain text/html"))"), "listing asks nobody")
    #expect(user.asked.isEmpty)

    // Allow Once answers one read without enabling Always Allow.
    line.clear()
    program(Self.osc("type=read;\(Self.b64("text/plain"))"))
    #expect(await TestEnvironment.wait { line.sent.contains(Self.status("read", "DONE")) })
    #expect(line.sent.contains(";\(Self.b64("copied"))") && user.asked == [["text/plain"]])

    // A paste where the program set mode 5522 announces the types with a
    // password that reads them once without asking.
    program("\u{1b}[?5522h")
    #expect(await TestEnvironment.wait { view.snapshot?.modes.paste_events == true })
    line.clear()
    view.paste(nil as Any?)
    #expect(await TestEnvironment.wait { line.sent.contains(":status=DONE:pw=") })
    let announcement = line.sent
    let start = try #require(announcement.range(of: "status=OK:pw=")).upperBound
    let password = String(announcement[start...].prefix { $0 != "\u{1b}" && $0 != ":" })
    line.clear()
    let read = Self.osc("type=read:pw=\(password):name=\(Self.b64("Paste event"));\(Self.b64("text/html"))")
    program(read)
    #expect(await TestEnvironment.wait { line.sent.contains(Self.status("read", "DONE")) })
    #expect(line.sent.contains(";\(Self.b64("<i>copied</i>"))") && user.asked.count == 1)

    // Reusing the spent password asks again; Deny silences this session's
    // later unauthenticated reads, while a fresh paste password still works.
    line.clear()
    user.answer = .deny
    program(read)
    #expect(await TestEnvironment.wait { line.sent == Self.status("read", "EPERM") }, "refused: \(line.sent)")
    #expect(user.asked.count == 2, "the password is used up")

    line.clear()
    program(Self.osc("type=read;\(Self.b64("text/plain"))"))
    #expect(await TestEnvironment.wait { line.sent == Self.status("read", "EPERM") })
    #expect(user.asked.count == 2, "denial silences later reads for the same session")

    line.clear()
    view.paste(nil as Any?)
    #expect(await TestEnvironment.wait { line.sent.contains(":status=DONE:pw=") })
    let secondAnnouncement = line.sent
    let secondStart = try #require(secondAnnouncement.range(of: "status=OK:pw=")).upperBound
    let secondPassword = String(secondAnnouncement[secondStart...].prefix { $0 != "\u{1b}" && $0 != ":" })
    line.clear()
    program(Self.osc("type=read:pw=\(secondPassword):name=\(Self.b64("Paste event"));\(Self.b64("text/html"))"))
    #expect(await TestEnvironment.wait { line.sent.contains(Self.status("read", "DONE")) })
    #expect(line.sent.contains(";\(Self.b64("<i>copied</i>"))") && user.asked.count == 2,
            "an explicit paste event still reads on a denied session")

    // Always Allow on another session is remembered: the host is told once,
    // and later reads ask nobody.
    let secondLine = RecordingTransport()
    let secondSession = TerminalSession(transport: secondLine)
    defer { secondSession.close() }
    let secondView = TerminalCanvasView(frame: .zero, session: secondSession, rendering: nil, clipboard: clipboard)
    #expect(await TestEnvironment.wait { secondLine.connection != nil })
    clipboard.onAlwaysAllowReads = { user.remembered += 1 }
    user.answer = .alwaysAllow
    for _ in 0..<2 {
      secondLine.clear()
      secondLine.connection?.receive(Data(Self.osc("type=read;\(Self.b64("text/plain"))").utf8))
      #expect(await TestEnvironment.wait { secondLine.sent.contains(Self.status("read", "DONE")) })
      #expect(secondLine.sent.contains(";\(Self.b64("copied"))"))
    }
    #expect(user.asked.count == 3 && user.remembered == 1 && clipboard.allowsReads)
    _ = secondView
  }

  @Test func readQueueBoundsPendingSilencesSessionAndDrainsOnAlwaysAllow() {
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("no.helgesverre.terminal.tests.kitty-queue.\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    pasteboard.clearContents()
    pasteboard.setString("secret", forType: .string)

    final class Prompt {
      let sessionID: UUID
      let types: [String]
      var waiting: [Int]
      var dismissed = false
      let answer: (ClipboardReadAnswer) -> Void
      init(sessionID: UUID, types: [String], waiting: Int, answer: @escaping (ClipboardReadAnswer) -> Void) {
        self.sessionID = sessionID; self.types = types; self.waiting = [waiting]; self.answer = answer
      }
    }
    var prompts: [Prompt] = []
    let clipboard = ClipboardAccess(pasteboard: pasteboard, decideRead: { sessionID, types, _, waiting, answer in
      let prompt = Prompt(sessionID: sessionID, types: types, waiting: waiting, answer: answer)
      prompts.append(prompt)
      return ClipboardAccess.ReadPromptHandle(
        dismiss: { prompt.dismissed = true },
        updateWaiting: { prompt.waiting.append($0) }
      )
    })

    func makeRead(sessionID: UUID, live: @escaping () -> Bool = { true }) -> (ClipboardReadRequest, () -> String) {
      var reply = ""
      let req = ClipboardReadRequest(
        sessionID: sessionID,
        read: KittyClipboard.Read(types: ["text/plain"], password: nil),
        live: live
      ) { reply = String(decoding: $0, as: UTF8.self) }
      return (req, { reply })
    }

    let sessionA = UUID(), sessionB = UUID(), sessionC = UUID()
    let (a1, a1Reply) = makeRead(sessionID: sessionA)
    let (a2, a2Reply) = makeRead(sessionID: sessionA)
    let (b1, b1Reply) = makeRead(sessionID: sessionB)
    let (c1, c1Reply) = makeRead(sessionID: sessionC)
    let (overflow, overflowReply) = makeRead(sessionID: sessionC)

    for req in [a1, a2, b1, c1, overflow] { clipboard.read(req, from: nil) }
    #expect(prompts.count == 1, "only one read prompt at a time")
    #expect(prompts[0].sessionID == sessionA && prompts[0].waiting == [0, 1, 2, 3])
    #expect(overflowReply() == Self.status("read", "EPERM"), "fifth pending read is rejected immediately")

    // Denying sessionA refuses a1, flushes queued a2, silences future sessionA
    // reads, and advances directly to sessionB (with 1 remaining in queue: c1).
    prompts[0].answer(.deny)
    #expect(a1Reply() == Self.status("read", "EPERM"))
    #expect(a2Reply() == Self.status("read", "EPERM"))
    #expect(prompts.count == 2 && prompts[1].sessionID == sessionB && prompts[1].waiting == [1])

    let (a3, a3Reply) = makeRead(sessionID: sessionA)
    clipboard.read(a3, from: nil)
    #expect(a3Reply() == Self.status("read", "EPERM") && prompts.count == 2)

    // Always Allow on sessionB answers b1 and drains queued c1 without prompting again.
    prompts[1].answer(.alwaysAllow)
    #expect(b1Reply().contains(";\(Self.b64("secret"))"))
    #expect(c1Reply().contains(";\(Self.b64("secret"))"))
    #expect(prompts.count == 2 && clipboard.allowsReads)
  }

  @Test func cancelDismissesActiveReadPromptClearsQueuedAndIgnoresLateAnswer() async {
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("no.helgesverre.terminal.tests.kitty-cancel.\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    pasteboard.clearContents()
    pasteboard.setString("clipboard-data", forType: .string)

    var prompts: [(sessionID: UUID, dismissed: Bool, waiting: [Int], answer: (ClipboardReadAnswer) -> Void)] = []
    let clipboard = ClipboardAccess(pasteboard: pasteboard, decideRead: { sessionID, _, _, waiting, answer in
      let index = prompts.count
      prompts.append((sessionID, false, [waiting], answer))
      return ClipboardAccess.ReadPromptHandle(
        dismiss: { prompts[index].dismissed = true },
        updateWaiting: { prompts[index].waiting.append($0) }
      )
    })

    let lineA = RecordingTransport(), lineB = RecordingTransport()
    let sessionA = TerminalSession(transport: lineA)
    let sessionB = TerminalSession(transport: lineB)
    defer { sessionA.close(); sessionB.close() }
    let viewA = TerminalCanvasView(frame: .zero, session: sessionA, rendering: nil, clipboard: clipboard)
    let viewB = TerminalCanvasView(frame: .zero, session: sessionB, rendering: nil, clipboard: clipboard)
    #expect(await TestEnvironment.wait { lineA.connection != nil && lineB.connection != nil })

    lineA.connection?.receive(Data(Self.osc("type=read;\(Self.b64("text/plain"))").utf8))
    #expect(await TestEnvironment.wait { prompts.count == 1 && prompts[0].sessionID == sessionA.clipboardSessionID })

    lineA.connection?.receive(Data(Self.osc("type=read;\(Self.b64("text/plain"))").utf8))
    lineB.connection?.receive(Data(Self.osc("type=read;\(Self.b64("text/plain"))").utf8))
    #expect(await TestEnvironment.wait { prompts[0].waiting.last == 2 })

    // Closing sessionA dismisses its active prompt, drops its queued read, and
    // advances immediately to sessionB.
    sessionA.close()
    #expect(await TestEnvironment.wait { prompts.count == 2 && prompts[0].dismissed })
    #expect(prompts[1].sessionID == sessionB.clipboardSessionID && prompts[1].waiting == [0])

    // A late answer for the dismissed prompt cannot interfere with sessionB.
    prompts[0].answer(.alwaysAllow)
    #expect(!clipboard.allowsReads)

    // Enabling allowsReads externally (e.g., via Settings) dismisses sessionB's
    // active prompt and satisfies the waiting read immediately.
    clipboard.allowsReads = true
    #expect(prompts[1].dismissed)
    #expect(await TestEnvironment.wait { lineB.sent.contains(";\(Self.b64("clipboard-data"))") })
    _ = (viewA, viewB)
  }

  @Test func clipboardReadStripUpdatesWaitingDismissesByTokenAndDoesNotStealFocus() {
    let strip = TerminalClipboardReadStrip(frame: NSRect(x: 0, y: 0, width: 420, height: TerminalClipboardReadStrip.height))
    #expect(!strip.isOffered)

    var answers: [ClipboardReadAnswer] = []
    var visibilityChanges = 0
    strip.onVisibilityChange = { visibilityChanges += 1 }

    let token1 = strip.present(types: ["text/plain", "image/png"], waitingCount: 0) { answers.append($0) }
    #expect(strip.isOffered && visibilityChanges == 1)
    #expect(strip.offeredText == "Read clipboard? text/plain, image/png")

    strip.updateWaiting(2, token: token1)
    #expect(strip.offeredText == "Read clipboard? text/plain, image/png · +2 waiting")
    #expect(strip.offeredToolTip?.contains("2 more requests waiting.") == true)

    // Stale tokens are ignored.
    let staleToken = UUID()
    strip.updateWaiting(0, token: staleToken)
    strip.dismiss(token: staleToken)
    #expect(strip.isOffered && strip.offeredText.contains("+2 waiting"))

    // Choosing clears before invoking the handler so a re-entrant next prompt stays visible.
    strip.choose(.allowOnce)
    #expect(answers == [.allowOnce] && !strip.isOffered && visibilityChanges == 2)

    let token2 = strip.present(types: ["text/plain"], waitingCount: 1) { answer in
      answers.append(answer)
      _ = strip.present(types: ["text/html"], waitingCount: 0) { answers.append($0) }
    }
    strip.choose(.allowOnce)
    #expect(strip.isOffered && strip.offeredText == "Read clipboard? text/html")

    strip.dismiss(token: token2)
    #expect(strip.isOffered, "dismissing an older token must not hide the replacement prompt")
    strip.dismiss()
    #expect(!strip.isOffered)

    // Presenting the strip in TerminalPanePresentationView overlays the canvas
    // without resizing the grid, shifts the find bar below it, and leaves firstResponder intact.
    final class FocusableCanvas: NSView {
      override var acceptsFirstResponder: Bool { true }
    }
    let canvas = FocusableCanvas(frame: NSRect(x: 0, y: 0, width: 480, height: 300))
    let presentation = TerminalPanePresentationView(canvas: canvas)
    presentation.frame = NSRect(x: 0, y: 0, width: 480, height: 300)
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 480, height: 300),
      styleMask: [.titled, .closable], backing: .buffered, defer: false
    )
    window.contentView = presentation
    #expect(window.makeFirstResponder(canvas))
    presentation.layoutSubtreeIfNeeded()
    let canvasFrameBefore = canvas.frame

    presentation.clipboardReadStrip.present(types: ["text/plain"], waitingCount: 0) { _ in }
    presentation.layoutSubtreeIfNeeded()
    #expect(canvas.frame == canvasFrameBefore, "clipboard strip must overlay without resizing the grid")
    #expect(presentation.clipboardReadStrip.frame.height == TerminalClipboardReadStrip.height)
    #expect(presentation.findBar.frame.minY == presentation.clipboardReadStrip.frame.maxY)
    #expect(window.firstResponder === canvas, "presenting clipboard strip must not steal focus")
    presentation.clipboardReadStrip.dismiss()
    presentation.layoutSubtreeIfNeeded()
    #expect(presentation.findBar.frame.minY == 0)
  }

  @Test func aRefusedWriteLeavesTheClipboardAlone() async throws {
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("no.helgesverre.terminal.tests.kitty.\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    pasteboard.clearContents()
    pasteboard.setString("mine", forType: .string)
    let clipboard = ClipboardAccess(pasteboard: pasteboard, decide: { _, _, completion in completion(.deny); return nil })
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    defer { session.close() }
    let view = TerminalCanvasView(frame: .zero, session: session, rendering: nil, clipboard: clipboard)
    #expect(await TestEnvironment.wait { line.connection != nil })
    line.connection?.receive(Data((Self.osc("type=write") + Self.osc("type=wdata:mime=\(Self.b64("text/plain"));\(Self.b64("theirs"))")
      + Self.osc("type=wdata")).utf8))
    #expect(await TestEnvironment.wait { line.sent.contains(Self.status("write", "EPERM")) }, "\(line.sent)")
    #expect(pasteboard.string(forType: .string) == "mine")
    _ = view
  }

  @Test func readingWithoutAskingIsSavedAndOffByDefault() throws {
    #expect(!DesktopConfiguration.standard.allowsClipboardReads)
    #expect(try DesktopConfiguration.decode(Data(#"{"allowsClipboardReads":true}"#.utf8)).allowsClipboardReads)
    #expect(try !DesktopConfiguration.decode(Data(#"{"visualBell":false}"#.utf8)).allowsClipboardReads)
  }
}
