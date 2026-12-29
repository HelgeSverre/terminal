import Foundation
import Testing
@testable import TerminalApp
@testable import TerminalEngine

/// Desktop notifications from programs: OSC 9, OSC 777 and Kitty's OSC 99.
@Suite struct ProgramNotificationTests {
  private func terminal() throws -> HeadlessTerminal {
    let terminal = try #require(HeadlessTerminal(columns: 20, rows: 4))
    terminal.core.notificationsAvailable = true
    return terminal
  }

  @Test func aHostThatDoesNotPostClaimsNothing() throws {
    let terminal = try #require(HeadlessTerminal(columns: 20, rows: 4))
    terminal.feed(osc("99;i=probe:p=?;") + osc("9;done") + osc("99;;done"))
    #expect(terminal.takeReplies().isEmpty && terminal.core.takeNotificationRequests().isEmpty)
  }
  @Test func extendedNotification() throws {
    let term = try terminal()
    term.core.setNotificationFeatures(actions: true, icons: true)
    let chunks = osc("99;i=build:w=500:c=1:a=report:s=c2lsZW50:d=0;Done")
      + osc("99;i=build:p=buttons;Open\u{2028}Dismiss")
    let result = try requests(chunks, into: term)
    let note = try #require(result.first)
    #expect(note.buttons == ["Open", "Dismiss"])
    #expect(note.expiryMilliseconds == 500 && note.reportsClose && note.sound == "silent")
    #expect(note.actionReport(2) == Data(osc("99;i=build;2").utf8))
    #expect(note.actionReport(3) == nil)
    #expect(try requests(osc("99;i=a:p=alive;"), into: term).first?.queriesAlive == true)
    #expect(try requests(osc("99;i=a:e=1:p=icon;!!!"), into: term).isEmpty)
  }

  private func osc(_ payload: String) -> String { "\u{1b}]\(payload)\u{1b}\\" }
  private func requests(_ output: String, into terminal: HeadlessTerminal? = nil) throws -> [TerminalNotificationRequest] {
    let terminal = try terminal ?? self.terminal()
    terminal.feed(output)
    return terminal.core.takeNotificationRequests()
  }

  @Test func iTermAndUrxvtFormsPostTitleAndBody() throws {
    let iterm = try requests(osc("9;Build finished"))
    #expect(iterm.map(\.title) == ["Build finished"] && iterm.first?.body == "")
    let urxvt = try requests("\u{1b}]777;notify;Tests;All 412 passed\u{7}")
    #expect(urxvt.first?.title == "Tests" && urxvt.first?.body == "All 412 passed")
    #expect(try requests(osc("777;notify;;only a body")).first?.title == "only a body", "no title: the body is the title")
    // ConEmu's numeric OSC 9 forms, such as the 9;4 progress report, are not notifications.
    for other in ["9;4;1;50", "9;4", "9;12", "777;preexec", "777;notify", "9;"] {
      #expect(try requests(osc(other)).isEmpty, "\(other)")
    }
  }

  @Test func kittyNotificationsAreAssembledFromChunks() throws {
    #expect(try requests(osc("99;;Hello world")).map(\.title) == ["Hello world"])
    let core = try terminal()
    #expect(try requests(osc("99;i=build-7:d=0;Build ") + osc("99;i=build-7:d=0;done"), into: core).isEmpty, "held until done")
    let body = Data("3 warnings".utf8).base64EncodedString()
    let done = try requests(osc("99;i=build-7:p=body:e=1:a=report,-focus:o=unfocused:u=0;\(body)"), into: core)
    #expect(done.count == 1)
    let request = try #require(done.first)
    #expect(request.identifier == "build-7" && request.title == "Build done" && request.body == "3 warnings")
    #expect(request.reportsActivation && !request.focusesOnActivation && request.occasion == .unfocused && request.urgency == .low)
    #expect(String(decoding: request.activationReport, as: UTF8.self) == "\u{1b}]99;i=build-7;\u{1b}\\")
    // Closing needs an identifier; i=0 means none.
    let closes = try requests(osc("99;i=build-7:p=close;") + osc("99;p=close;") + osc("99;i=0:p=close;"))
    #expect(closes.count == 1 && closes.first?.closes == true && closes.first?.identifier == "build-7")
    // Unknown payload types are ignored; an identifier with other characters is refused.
    #expect(try requests(osc("99;i=x:p=icon;AAAA") + osc("99;i=a b;title") + osc("99;e=1;not base64!")).isEmpty)
    #expect(try requests(osc("99;i=0;anonymous")).first?.identifier == nil)
  }

  @Test func theQueryListsWhatIsImplemented() throws {
    let core = try terminal()
    core.feed(osc("99;i=probe:p=?;"))
    #expect(String(decoding: core.takeReplies(), as: UTF8.self)
      == "\u{1b}]99;i=probe:p=?;a=focus,report:o=always,unfocused,invisible:p=title,body,?,close:u=0,1,2\u{1b}\\")
    #expect(core.core.takeNotificationRequests().isEmpty, "a query posts nothing")
  }

  @Test func textIsCleanedAndBounded() throws {
    let cleaned = try requests(osc("777;notify;a\u{202e}b\u{7f}c;d\u{2066}e"))
    #expect(cleaned.first?.title == "abc" && cleaned.first?.body == "de", "control and bidi controls removed")
    let long = try requests(osc("777;notify;\(String(repeating: "t", count: 5000));\(String(repeating: "b", count: 9000))"))
    #expect(long.first?.title.utf8.count == TerminalNotificationParser.maximumTitleBytes)
    #expect(long.first?.body.utf8.count == TerminalNotificationParser.maximumBodyBytes)
    let flood = try requests(String(repeating: osc("9;again"), count: 20))
    #expect(flood.count == TerminalEmulator.maximumNotificationRequests, "a flood between two takes is cut")
    // At most four notifications are assembled at once; the oldest goes.
    var chunks = (1...5).map { osc("99;i=n\($0):d=0;part \($0)") }.joined()
    chunks += (1...5).map { osc("99;i=n\($0);") }.joined()
    #expect(try requests(chunks).compactMap(\.identifier) == ["n2", "n3", "n4", "n5"])
  }

  @Test func thePreferenceAndOccasionDecide() {
    var request = TerminalNotificationRequest()
    request.title = "done"
    for (focused, visible) in [(true, true), (false, true), (false, false)] {
      #expect(!ProgramNotificationPolicy.off.shows(request, focused: focused, visible: visible), "off posts nothing")
      #expect(ProgramNotificationPolicy.always.shows(request, focused: focused, visible: visible))
      #expect(ProgramNotificationPolicy.background.shows(request, focused: focused, visible: visible) == !focused)
    }
    request.occasion = .invisible
    #expect(!ProgramNotificationPolicy.always.shows(request, focused: false, visible: true))
    #expect(ProgramNotificationPolicy.always.shows(request, focused: false, visible: false))
    request.occasion = .unfocused
    #expect(!ProgramNotificationPolicy.always.shows(request, focused: true, visible: true))
  }

  @Test func aPaneIsRateLimited() {
    var gate = ProgramNotificationGate()
    let admitted = [100, 100, 100, 100.1, 104.9, 105.2, 105.3, .nan].map { gate.admit(now: $0) }
    #expect(admitted == [true, true, true, false, false, true, false, false],
            "a burst of three, then one every five seconds")
  }

  @Test func thePolicyIsSavedAndDefaultsToBackgroundPanes() throws {
    #expect(DesktopConfiguration.standard.notifications == .background)
    #expect(try DesktopConfiguration.decode(Data(#"{"notifications":"off"}"#.utf8)).notifications == .off)
    #expect(try DesktopConfiguration.decode(Data(#"{"visualBell":false}"#.utf8)).notifications == .background)
    #expect(throws: (any Error).self) { try DesktopConfiguration.decode(Data(#"{"notifications":"loud"}"#.utf8)) }
  }
}
