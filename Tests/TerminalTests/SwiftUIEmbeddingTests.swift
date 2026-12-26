import AppKit
import Testing
import TerminalEngine
@testable import TerminalHost
@testable import TerminalUI

@Suite(.serialized) @MainActor struct SwiftUIEmbeddingTests {
  @Test func viewConfigurationFullInitEquatableAndSendable() {
    func assertSendable<T: Sendable>(_: T.Type) {}
    func assertEquatable<T: Equatable>(_: T.Type) {}
    assertSendable(TerminalViewConfiguration.self)
    assertEquatable(TerminalViewConfiguration.self)
    assertSendable(TerminalSessionConfiguration.self)
    assertEquatable(TerminalSessionConfiguration.self)

    let sessionConfig = TerminalSessionConfiguration(historyRows: 2_000, followTailOnInput: false)
    let full = TerminalViewConfiguration(
      fontSize: 16,
      fontFamily: "Fira Code",
      ligatures: true,
      cursorStyle: 4,
      contentInset: 12,
      optionSendsEscape: true,
      leftOptionSendsEscape: true,
      rightOptionSendsEscape: false,
      session: sessionConfig)
    #expect(full.fontSize == 16)
    #expect(full.fontFamily == "Fira Code")
    #expect(full.ligatures == true)
    #expect(full.cursorStyle == 4)
    #expect(full.contentInset == 12)
    #expect(full.optionSendsEscape == true)
    #expect(full.leftOptionSendsEscape == true)
    #expect(full.rightOptionSendsEscape == false)
    #expect(full.session == sessionConfig)

    var copy = full
    #expect(copy == full)
    copy.ligatures = false
    #expect(copy != full)
    copy = full
    copy.cursorStyle = nil
    #expect(copy != full)
    copy = full
    copy.contentInset = 0
    #expect(copy != full)

    let defaults = TerminalViewConfiguration()
    #expect(defaults.fontSize == 14)
    #expect(defaults.fontFamily == nil)
    #expect(defaults.ligatures == false)
    #expect(defaults.cursorStyle == nil)
    #expect(defaults.contentInset == 8)
    #expect(defaults.optionSendsEscape == false)
    #expect(defaults.leftOptionSendsEscape == nil)
    #expect(defaults.rightOptionSendsEscape == nil)
  }

  @Test func terminalResourcesBundleIsAccessible() {
    let bundle: Bundle = TerminalResources.bundle
    #expect(bundle.resourceURL != nil)
  }

  @Test func clipboardInitializerDefaultsToGeneralAndAcceptsNil() {
    let defaultSession = TerminalSession(transport: RecordingTransport())
    defer { defaultSession.close() }
    let defaultTV = TerminalView(session: defaultSession, rendering: nil)
    let defaultView = defaultTV.make(coordinator: defaultTV.makeCoordinator())
    #expect(defaultView.clipboard === ClipboardAccess.general)

    let nilSession = TerminalSession(transport: RecordingTransport())
    defer { nilSession.close() }
    let nilTV = TerminalView(session: nilSession, rendering: nil, clipboard: nil)
    let nilView = nilTV.make(coordinator: nilTV.makeCoordinator())
    #expect(nilView.clipboard == nil)
  }

  @Test func modifiersWireThroughMakeAndUpdate() throws {
    let keyEvent = try #require(NSEvent.keyEvent(
      with: .keyDown,
      location: .zero,
      modifierFlags: .command,
      timestamp: 0,
      windowNumber: 0,
      context: nil,
      characters: "k",
      charactersIgnoringModifiers: "k",
      isARepeat: false,
      keyCode: 40))
    let url = try #require(URL(string: "https://example.com/docs"))

    // Verify make wires every modifier.
    let session1 = TerminalSession(transport: RecordingTransport())
    defer { session1.close() }
    let findBar1 = TerminalFindBar()
    var events1: [String] = []
    let tv1 = TerminalView(session: session1, rendering: nil, clipboard: nil)
      .onTerminalTitle { events1.append("title:\($0)") }
      .onOpenLink { events1.append("open:\($0.absoluteString)"); return true }
      .onContextMenu { menu in events1.append("menu:\(menu.title)") }
      .onActivated { events1.append("activated") }
      .onFocused { events1.append("focused") }
      .onHoverLink { events1.append("hover:\($0?.absoluteString ?? "nil")") }
      .showsLinkTargetPreview(false)
      .shouldHandleKeyEquivalent { event in events1.append("key:\(event.keyCode)"); return true }
      .findBar(findBar1)
    let coordinator1 = tv1.makeCoordinator()
    let view1 = tv1.make(coordinator: coordinator1)

    view1.onTitle?("hi")
    #expect(view1.onOpenLink?(url) == true)
    view1.onContextMenu?(NSMenu(title: "ctx"))
    view1.onActivated?()
    view1.onFocused?()
    view1.onHoverLink?(url)
    view1.onHoverLink?(nil)
    #expect(view1.showsLinkTargetPreview == false)
    #expect(view1.shouldHandleKeyEquivalent?(keyEvent) == true)
    #expect(coordinator1.attachedFindBar === findBar1)
    #expect(findBar1.onQuery != nil)
    #expect(events1 == [
      "title:hi",
      "open:https://example.com/docs",
      "menu:ctx",
      "activated",
      "focused",
      "hover:https://example.com/docs",
      "hover:nil",
      "key:40",
    ])

    // Verify update wires every modifier onto a bare view, and unset showsLinkTargetPreview preserves imperative value.
    let session2 = TerminalSession(transport: RecordingTransport())
    defer { session2.close() }
    let bare = TerminalView(session: session2, rendering: nil, clipboard: nil)
    let coordinator2 = bare.makeCoordinator()
    let view2 = bare.make(coordinator: coordinator2)
    #expect(view2.showsLinkTargetPreview == true)
    view2.showsLinkTargetPreview = false
    bare.update(view2, coordinator: coordinator2)
    #expect(view2.showsLinkTargetPreview == false, "unset modifier must not clobber imperative setting")

    let findBar2 = TerminalFindBar()
    var events2: [String] = []
    let configured = bare
      .onTerminalTitle { events2.append("title:\($0)") }
      .onOpenLink { events2.append("open:\($0.absoluteString)"); return false }
      .onContextMenu { menu in events2.append("menu:\(menu.title)") }
      .onActivated { events2.append("activated") }
      .onFocused { events2.append("focused") }
      .onHoverLink { events2.append("hover:\($0?.absoluteString ?? "nil")") }
      .showsLinkTargetPreview(true)
      .shouldHandleKeyEquivalent { event in events2.append("key:\(event.keyCode)"); return false }
      .findBar(findBar2)
    configured.update(view2, coordinator: coordinator2)

    view2.onTitle?("updated")
    #expect(view2.onOpenLink?(url) == false)
    view2.onContextMenu?(NSMenu(title: "ctx2"))
    view2.onActivated?()
    view2.onFocused?()
    view2.onHoverLink?(url)
    #expect(view2.showsLinkTargetPreview == true)
    #expect(view2.shouldHandleKeyEquivalent?(keyEvent) == false)
    #expect(coordinator2.attachedFindBar === findBar2)
    #expect(findBar2.onQuery != nil)
    #expect(events2 == [
      "title:updated",
      "open:https://example.com/docs",
      "menu:ctx2",
      "activated",
      "focused",
      "hover:https://example.com/docs",
      "key:40",
    ])
  }

  @Test func updateSkipsApplyWhenConfigurationIsUnchanged() {
    let session = TerminalSession(transport: RecordingTransport())
    defer { session.close() }
    let initial = TerminalViewConfiguration(fontSize: 13)
    let tv = TerminalView(session: session, rendering: nil, clipboard: nil, configuration: initial)
    let coordinator = tv.makeCoordinator()
    let view = tv.make(coordinator: coordinator)
    #expect(view.fontSize == 13)

    // User zooms font imperatively.
    view.increaseFont(nil)
    #expect(view.fontSize == 14)

    // Updating with an equal configuration preserves the zoomed font size.
    TerminalView(session: session, rendering: nil, clipboard: nil, configuration: initial)
      .update(view, coordinator: coordinator)
    #expect(view.fontSize == 14)

    // Changing the configuration applies it.
    var changed = initial
    changed.fontSize = 16
    TerminalView(session: session, rendering: nil, clipboard: nil, configuration: changed)
      .update(view, coordinator: coordinator)
    #expect(view.fontSize == 16)
    #expect(view.configuration == changed)
  }

  @Test func updateDoesNotReattachSameFindBar() {
    let session = TerminalSession(transport: RecordingTransport())
    defer { session.close() }
    let findBar = TerminalFindBar()
    let tv = TerminalView(session: session, rendering: nil, clipboard: nil).findBar(findBar)
    let coordinator = tv.makeCoordinator()
    let view = tv.make(coordinator: coordinator)
    #expect(coordinator.attachedFindBar === findBar)

    // Simulate an active match and install a sentinel onQuery closure. If update
    // re-calls view.attach(findBar:), it overwrites findBar.onQuery.
    findBar.show(.matches(index: 1, total: 3, capped: false))
    var sentinelCalls = 0
    findBar.onQuery = { _ in sentinelCalls += 1 }

    tv.update(view, coordinator: coordinator)
    findBar.onQuery?("probe")
    #expect(sentinelCalls == 1)
    #expect(findBar.result == .matches(index: 1, total: 3, capped: false))

    // Replacing with a different find bar does attach the new bar.
    let replacement = TerminalFindBar()
    TerminalView(session: session, rendering: nil, clipboard: nil)
      .findBar(replacement)
      .update(view, coordinator: coordinator)
    #expect(coordinator.attachedFindBar === replacement)
    #expect(replacement.onQuery != nil)
    #expect(replacement.hasMatches == false)
  }
}
