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
    #expect(String(decoding: terminal.takeReplies(), as: UTF8.self) == Self.status("write", "EFBIG"), "OSC 52's 1 MiB")
  }

  @Test func readsAreHandedToTheHost() throws {
    let terminal = try #require(HeadlessTerminal(columns: 10, rows: 2))
    terminal.feed(Self.osc("type=read;\(Self.b64("."))") + Self.osc("type=read:pw=\(Self.b64("s3cret")):name=\(Self.b64("Paste event"));\(Self.b64("text/plain image/png"))")
      + Self.osc("type=read:pw=\(Self.b64("nameless"));\(Self.b64("text/plain"))"))
    #expect(terminal.core.takeClipboardReads() == [
      ClipboardReadRequest(types: nil, password: nil), ClipboardReadRequest(types: ["text/plain", "image/png"], password: "s3cret"),
      ClipboardReadRequest(types: ["text/plain"], password: nil),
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
    final class User { var asked: [[String]] = []; var answer = ClipboardReadAnswer.deny; var remembered = 0 }
    let user = User()
    let clipboard = ClipboardAccess(pasteboard: pasteboard, decideRead: { types, _, reply in
      user.asked.append(types); reply(user.answer)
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

    line.clear()
    program(Self.osc("type=read;\(Self.b64("text/plain"))"))
    #expect(await TestEnvironment.wait { line.sent == Self.status("read", "EPERM") }, "refused: \(line.sent)")
    #expect(user.asked == [["text/plain"]])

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
    line.clear()
    user.answer = .allowOnce
    program(read)
    #expect(await TestEnvironment.wait { line.sent.contains(Self.status("read", "DONE")) })
    #expect(user.asked.count == 2, "the password is used up")

    // Always Allow is remembered: the host is told once, and later reads
    // ask nobody.
    clipboard.onAlwaysAllowReads = { user.remembered += 1 }
    user.answer = .alwaysAllow
    for _ in 0..<2 {
      line.clear()
      program(Self.osc("type=read;\(Self.b64("text/plain"))"))
      #expect(await TestEnvironment.wait { line.sent.contains(Self.status("read", "DONE")) })
      #expect(line.sent.contains(";\(Self.b64("copied"))"))
    }
    #expect(user.asked.count == 3 && user.remembered == 1 && clipboard.allowsReads)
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
