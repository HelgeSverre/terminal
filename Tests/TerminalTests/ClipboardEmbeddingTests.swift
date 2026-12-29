import AppKit
import Foundation
import Testing
@testable import TerminalHost
import TerminalUI

/// Exercises the public `ClipboardAccess` surface without `@testable import TerminalUI`.
@Suite(.serialized) @MainActor struct ClipboardEmbeddingTests {
  private static func b64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
  private static func osc5522(_ payload: String) -> Data { Data("\u{1b}]5522;\(payload)\u{1b}\\".utf8) }
  private static func osc52(_ text: String) -> Data { Data("\u{1b}]52;c;\(b64(text))\u{07}".utf8) }
  private static func status(_ type: String, _ status: String) -> String {
    "\u{1b}]5522;type=\(type):status=\(status)\u{1b}\\"
  }
  private static func pasteboard(_ name: String) -> NSPasteboard {
    NSPasteboard(name: NSPasteboard.Name("no.helgesverre.terminal.tests.clipboard-embedding.\(name).\(UUID().uuidString)"))
  }

  @Test func sharedGeneralAndPublicMembers() {
    let general = ClipboardAccess.general
    #expect(general.pasteboard === NSPasteboard.general)
    #expect(!general.allowsReads)

    let defaultAsk: ClipboardAccess.ReadDecision = ClipboardAccess.askToRead
    _ = defaultAsk

    func requireSendable<T: Sendable>(_ value: T) -> T { value }
    _ = requireSendable(ClipboardReadAnswer.deny)
    _ = requireSendable(ClipboardReadAnswer.allowOnce)
    _ = requireSendable(ClipboardReadAnswer.alwaysAllow)
  }

  @Test func decidingReadsAllowsWritesAndGatesReads() async {
    let pb = Self.pasteboard("reads")
    defer { pb.releaseGlobally() }
    pb.clearContents()

    final class State {
      var asked: [[String]] = []
      var answer: ClipboardReadAnswer = .deny
      var remembered = 0
    }
    let state = State()
    let decideRead: ClipboardAccess.ReadDecision = { types, _, reply in
      state.asked.append(types)
      reply(state.answer)
    }
    let clipboard = ClipboardAccess(writingTo: pb, decidingReads: decideRead)
    #expect(clipboard.pasteboard === pb)
    #expect(!clipboard.allowsReads)
    clipboard.onAlwaysAllowReads = { state.remembered += 1 }

    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    defer { session.close() }
    let view = TerminalCanvasView(frame: .zero, session: session, rendering: nil, clipboard: clipboard)
    _ = view
    #expect(await TestEnvironment.wait { line.connection != nil })

    // Writes proceed without asking.
    line.connection?.receive(Self.osc52("written"))
    #expect(await TestEnvironment.wait { pb.string(forType: .string) == "written" })

    // Deny rejects the read.
    line.clear()
    line.connection?.receive(Self.osc5522("type=read;\(Self.b64("text/plain"))"))
    #expect(await TestEnvironment.wait { line.sent == Self.status("read", "EPERM") })
    #expect(state.asked == [["text/plain"]])

    // Allow once returns data without enabling always-allow.
    state.answer = .allowOnce
    line.clear()
    line.connection?.receive(Self.osc5522("type=read;\(Self.b64("text/plain"))"))
    #expect(await TestEnvironment.wait { line.sent.contains(Self.status("read", "DONE")) })
    #expect(line.sent.contains(";\(Self.b64("written"))"))
    #expect(!clipboard.allowsReads && state.remembered == 0 && state.asked.count == 2)

    // Always allow notifies the host once and skips future prompts.
    state.answer = .alwaysAllow
    for _ in 0..<2 {
      line.clear()
      line.connection?.receive(Self.osc5522("type=read;\(Self.b64("text/plain"))"))
      #expect(await TestEnvironment.wait { line.sent.contains(Self.status("read", "DONE")) })
      #expect(line.sent.contains(";\(Self.b64("written"))"))
    }
    #expect(clipboard.allowsReads && state.remembered == 1 && state.asked.count == 3)
  }

  @Test func decidingWritesAndReadsSeparately() async {
    let pb = Self.pasteboard("both")
    defer { pb.releaseGlobally() }
    pb.clearContents()
    pb.setString("kept", forType: .string)

    var writes: [String] = []
    var reads: [[String]] = []
    let clipboard = ClipboardAccess(
      writingTo: pb,
      deciding: { text, decide in
        writes.append(text)
        decide(text == "ok")
      },
      decidingReads: { types, _, reply in
        reads.append(types)
        reply(.allowOnce)
      })
    #expect(clipboard.pasteboard === pb)

    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    defer { session.close() }
    let view = TerminalCanvasView(frame: .zero, session: session, rendering: nil, clipboard: clipboard)
    _ = view
    #expect(await TestEnvironment.wait { line.connection != nil })

    line.connection?.receive(Self.osc52("blocked"))
    #expect(await TestEnvironment.wait { writes == ["blocked"] })
    #expect(pb.string(forType: .string) == "kept")

    line.connection?.receive(Self.osc52("ok"))
    #expect(await TestEnvironment.wait { pb.string(forType: .string) == "ok" })
    #expect(writes == ["blocked", "ok"])

    line.clear()
    line.connection?.receive(Self.osc5522("type=read;\(Self.b64("text/plain"))"))
    #expect(await TestEnvironment.wait { line.sent.contains(Self.status("read", "DONE")) })
    #expect(line.sent.contains(";\(Self.b64("ok"))"))
    #expect(reads == [["text/plain"]])
  }

  @Test func singleTrailingClosureRemainsUnambiguous() async {
    let pb = Self.pasteboard("trailing")
    defer { pb.releaseGlobally() }
    pb.clearContents()

    var seen: [String] = []
    let writeOnly = ClipboardAccess(writingTo: pb) { text, decide in
      seen.append(text)
      decide(true)
    }
    let readOnly = ClipboardAccess(writingTo: pb) { types, _, reply in
      _ = types
      reply(.deny)
    }
    #expect(writeOnly.pasteboard === pb && readOnly.pasteboard === pb)

    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    defer { session.close() }
    let view = TerminalCanvasView(frame: .zero, session: session, rendering: nil, clipboard: writeOnly)
    _ = view
    #expect(await TestEnvironment.wait { line.connection != nil })

    line.connection?.receive(Self.osc52("trailing ok"))
    #expect(await TestEnvironment.wait { pb.string(forType: .string) == "trailing ok" })
    #expect(seen == ["trailing ok"])
  }

  @Test func customReadDecisionQueuesOneAtATimeAndDrainsOnAlwaysAllow() async {
    let pb = Self.pasteboard("queued-reads")
    defer { pb.releaseGlobally() }
    pb.clearContents()
    pb.setString("shared", forType: .string)

    var pendingReplies: [(ClipboardReadAnswer) -> Void] = []
    let clipboard = ClipboardAccess(writingTo: pb, decidingReads: { _, _, reply in
      pendingReplies.append(reply)
    })

    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    defer { session.close() }
    let view = TerminalCanvasView(frame: .zero, session: session, rendering: nil, clipboard: clipboard)
    _ = view
    #expect(await TestEnvironment.wait { line.connection != nil })

    let oneRead = Self.osc5522("type=read;\(Self.b64("text/plain"))")
    line.connection?.receive(oneRead + oneRead + oneRead)
    #expect(await TestEnvironment.wait { pendingReplies.count == 1 })

    // Answering Allow Once advances to the second queued read.
    pendingReplies.removeFirst()(.allowOnce)
    #expect(await TestEnvironment.wait { pendingReplies.count == 1 })

    // Answering Always Allow satisfies the second and third queued reads without a third prompt.
    pendingReplies.removeFirst()(.alwaysAllow)
    #expect(await TestEnvironment.wait {
      line.sent.components(separatedBy: Self.status("read", "DONE")).count == 4
    })
    #expect(pendingReplies.isEmpty && clipboard.allowsReads)
  }
}
