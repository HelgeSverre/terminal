#if os(macOS)
import AppKit
import QuartzCore
import Testing
import TerminalEngine
@testable import TerminalHost
@testable import TerminalUI

@Suite(.serialized) @MainActor struct CanvasEmbeddingTests {
  private final class KeyableWindow: NSWindow {
    var keyable = false
    var pointer = NSPoint.zero
    override var isKeyWindow: Bool { keyable }
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
  }

  private func keyEvent(
    _ key: String,
    modifiers: NSEvent.ModifierFlags,
    windowNumber: Int = 0
  ) throws -> NSEvent {
    try #require(NSEvent.keyEvent(
      with: .keyDown,
      location: .zero,
      modifierFlags: modifiers,
      timestamp: 0,
      windowNumber: windowNumber,
      context: nil,
      characters: key,
      charactersIgnoringModifiers: key,
      isARepeat: false,
      keyCode: 0))
  }

  @Test func keyWindowNotificationsUpdateFocusAndReportDECSET1004() async throws {
    _ = NSApplication.shared
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    let view = TerminalCanvasView(
      frame: NSRect(x: 0, y: 0, width: 600, height: 300),
      session: session,
      rendering: nil,
      clipboard: nil)
    let window = KeyableWindow(
      contentRect: view.frame,
      styleMask: .borderless,
      backing: .buffered,
      defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    defer {
      view.detach()
      session.close()
      window.contentView = nil
      window.close()
    }

    try #require(await TestEnvironment.wait { line.connection != nil })
    line.connection?.receive(Data("\u{1b}[?1004h".utf8))
    try #require(await TestEnvironment.wait { view.snapshot?.modes.focus == true })

    window.keyable = false
    #expect(window.makeFirstResponder(view))
    // Flush becomeFirstResponder's async updateFocus before starting assertions.
    try await Task.sleep(for: .milliseconds(20))
    #expect(!view.focused)
    line.clear()

    window.keyable = true
    NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
    #expect(await TestEnvironment.wait { view.focused && line.sent.contains("\u{1b}[I") }, "\(line.sent.debugDescription)")

    line.clear()
    window.keyable = false
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    #expect(await TestEnvironment.wait { !view.focused && line.sent.contains("\u{1b}[O") }, "\(line.sent.debugDescription)")
  }

  @Test func findBarLifecycleStateAndNonStealingDismiss() async throws {
    _ = NSApplication.shared
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    let view = TerminalCanvasView(
      frame: NSRect(x: 0, y: 0, width: 600, height: 300),
      session: session,
      rendering: nil,
      clipboard: nil)
    let container = NSView(frame: view.frame)
    let findBar = TerminalFindBar(frame: NSRect(x: 0, y: 0, width: 600, height: TerminalFindBar.height))
    let otherField = NSTextField(frame: NSRect(x: 0, y: 40, width: 120, height: 24))
    container.addSubview(view)
    container.addSubview(findBar)
    container.addSubview(otherField)
    view.attach(findBar: findBar)

    let window = KeyableWindow(
      contentRect: view.frame,
      styleMask: .borderless,
      backing: .buffered,
      defer: false)
    window.isReleasedWhenClosed = false
    window.keyable = true
    window.contentView = container
    defer {
      view.detach()
      session.close()
      window.contentView = nil
      window.close()
    }

    try #require(await TestEnvironment.wait { line.connection != nil })
    line.connection?.receive(Data("alpha needle beta\r\nneedle gamma".utf8))
    try #require(await TestEnvironment.wait { view.visibleText.contains("gamma") })

    #expect(!view.isFindVisible)
    #expect(!view.hasFindMatches)
    #expect(!view.canFindNext)
    #expect(!view.canFindPrevious)
    #expect(findBar.query.isEmpty)
    #expect(!findBar.hasMatches)
    #expect(findBar.matchCount == 0)
    #expect(findBar.currentMatchIndex == nil)

    view.find(nil)
    #expect(view.isFindVisible)
    let queryField = try #require(findBar.subviews.first {
      $0.accessibilityIdentifier() == "no.helgesverre.terminal.find.query"
    } as? NSTextField)
    queryField.stringValue = "needle"
    findBar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: queryField))

    #expect(await TestEnvironment.wait { view.hasFindMatches && findBar.hasMatches })
    #expect(findBar.query == "needle")
    #expect(findBar.matchCount == 2)
    #expect(findBar.currentMatchIndex == 1)
    #expect(view.canFindNext)
    #expect(view.canFindPrevious)

    // Dismissing while another view owns focus must not steal focus back.
    #expect(window.makeFirstResponder(otherField))
    let otherEditor = otherField.currentEditor()
    view.dismissFind()
    #expect(!view.isFindVisible)
    #expect(!view.hasFindMatches)
    #expect(!view.canFindNext)
    #expect(!view.canFindPrevious)
    #expect(!findBar.hasMatches)
    #expect(findBar.matchCount == 0)
    #expect(findBar.currentMatchIndex == nil)
    #expect(window.firstResponder === otherEditor || window.firstResponder === otherField)

    // Dismissing while the find bar's query owns focus restores the canvas.
    view.find(nil)
    #expect(await TestEnvironment.wait { view.hasFindMatches })
    let findEditor = try #require(window.firstResponder as? NSView)
    #expect(findEditor.isDescendant(of: findBar))
    findBar.dismiss()
    #expect(!view.isFindVisible)
    #expect(!view.hasFindMatches)
    #expect(window.firstResponder === view)
  }

  @Test func configurationFontZoomAndBackdropColor() throws {
    let customScheme = TerminalColorScheme(
      foreground: 0x112233,
      background: 0xfafafa,
      cursor: 0x2563eb)
    var config = TerminalViewConfiguration()
    config.fontSize = 18
    config.session.colors = customScheme

    let session = TerminalSession(transport: RecordingTransport())
    let view = TerminalCanvasView(
      frame: NSRect(x: 0, y: 0, width: 600, height: 300),
      session: session,
      rendering: nil,
      clipboard: nil,
      configuration: config)
    defer {
      view.detach()
      session.close()
    }

    #expect(view.configuration.fontSize == 18)
    #expect(view.fontSize == 18)
    #expect(view.layer?.backgroundColor == TerminalTheme.color(customScheme.background).cgColor)

    view.increaseFont(nil)
    #expect(view.fontSize == 19)
    #expect(view.configuration.fontSize == 18)
    view.decreaseFont(nil)
    view.decreaseFont(nil)
    #expect(view.fontSize == 17)
    view.resetFont(nil)
    #expect(view.fontSize == 18)

    // Changing only colors via apply(_:) preserves an active zoom and reset target.
    view.increaseFont(nil)
    #expect(view.fontSize == 19)
    var recolored = config
    let recoloredScheme = TerminalColorScheme(foreground: 0x222222, background: 0xf0f4f8, cursor: 0x0066cc)
    recolored.session.colors = recoloredScheme
    view.apply(recolored)
    #expect(view.configuration.fontSize == 18)
    #expect(view.fontSize == 19)
    #expect(view.layer?.backgroundColor == TerminalTheme.color(recoloredScheme.background).cgColor)
    view.resetFont(nil)
    #expect(view.fontSize == 18)

    // Explicitly changing configuration.fontSize via apply(_:) updates both base and active size.
    view.increaseFont(nil)
    #expect(view.fontSize == 19)
    var updated = config
    let darkScheme = TerminalColorScheme(foreground: 0xe6e6e6, background: 0x101820, cursor: 0xfacc15)
    updated.fontSize = 16
    updated.session.colors = darkScheme
    view.apply(updated)
    #expect(view.configuration.fontSize == 16)
    #expect(view.fontSize == 16)
    #expect(view.layer?.backgroundColor == TerminalTheme.color(darkScheme.background).cgColor)
  }

  @Test func linkHoverCallbackAndPreviewToggle() async throws {
    _ = NSApplication.shared
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    let view = TerminalCanvasView(
      frame: NSRect(x: 0, y: 0, width: 600, height: 300),
      session: session,
      rendering: nil,
      clipboard: nil)
    let window = KeyableWindow(
      contentRect: view.frame,
      styleMask: .borderless,
      backing: .buffered,
      defer: false)
    window.isReleasedWhenClosed = false
    window.keyable = true
    window.contentView = view
    defer {
      view.detach()
      session.close()
      window.contentView = nil
      window.close()
    }

    var hoveredTargets: [URL?] = []
    view.onHoverLink = { hoveredTargets.append($0) }

    try #require(await TestEnvironment.wait { line.connection != nil })
    let expectedURL = try #require(URL(string: "https://example.org/docs"))
    line.connection?.receive(Data("\u{1b}]8;;\(expectedURL.absoluteString)\u{1b}\\docs link\u{1b}]8;;\u{1b}\\".utf8))
    try #require(await TestEnvironment.wait { view.visibleText.contains("docs link") })

    window.pointer = view.convert(NSPoint(x: 20, y: 16), to: nil)
    let onLink = try #require(NSEvent.mouseEvent(
      with: .mouseMoved,
      location: window.pointer,
      modifierFlags: .command,
      timestamp: 0,
      windowNumber: window.windowNumber,
      context: nil,
      eventNumber: 1,
      clickCount: 0,
      pressure: 0))
    view.mouseMoved(with: onLink)
    #expect(hoveredTargets == [expectedURL])
    #expect(view.subviews.contains { $0 is LinkTargetPreview })

    let offLink = try #require(NSEvent.mouseEvent(
      with: .mouseMoved,
      location: view.convert(NSPoint(x: 400, y: 100), to: nil),
      modifierFlags: .command,
      timestamp: 0,
      windowNumber: window.windowNumber,
      context: nil,
      eventNumber: 2,
      clickCount: 0,
      pressure: 0))
    view.mouseMoved(with: offLink)
    #expect(hoveredTargets == [expectedURL, nil])
    #expect(!view.subviews.contains { $0 is LinkTargetPreview })

    view.mouseMoved(with: onLink)
    #expect(view.subviews.contains { $0 is LinkTargetPreview })
    view.showsLinkTargetPreview = false
    #expect(!view.subviews.contains { $0 is LinkTargetPreview })
    view.mouseMoved(with: offLink)
    view.mouseMoved(with: onLink)
    #expect(!view.subviews.contains { $0 is LinkTargetPreview })
    #expect(hoveredTargets == [expectedURL, nil, expectedURL, nil, expectedURL])
  }

  @Test func detachIsIdempotentAllowsReplacementAndProtectsFromLateDeinit() async throws {
    _ = NSApplication.shared
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    defer { session.close() }

    weak var weakOldView: TerminalCanvasView?
    let replacement: TerminalCanvasView = autoreleasepool {
      var oldView: TerminalCanvasView? = TerminalCanvasView(
        frame: NSRect(x: 0, y: 0, width: 600, height: 300),
        session: session,
        rendering: nil,
        clipboard: nil)
      weakOldView = oldView
      oldView?.detach()
      oldView?.detach()
      oldView = nil

      return TerminalCanvasView(
        frame: NSRect(x: 0, y: 0, width: 600, height: 300),
        session: session,
        rendering: nil,
        clipboard: nil)
    }
    #expect(weakOldView == nil)

    try #require(await TestEnvironment.wait { line.connection != nil })
    line.connection?.receive(Data("after replacement".utf8))
    #expect(await TestEnvironment.wait { replacement.visibleText.contains("after replacement") })

    let window = KeyableWindow(
      contentRect: replacement.frame,
      styleMask: .borderless,
      backing: .buffered,
      defer: false)
    window.isReleasedWhenClosed = false
    window.keyable = true
    window.contentView = replacement
    window.contentView = nil
    window.contentView = replacement
    replacement.detach()
    window.contentView = nil
    window.close()
  }

  @Test func shouldHandleKeyEquivalentOverridesDefaultTextOnlyKeys() throws {
    _ = NSApplication.shared
    let session = TerminalSession(transport: RecordingTransport())
    let view = TerminalCanvasView(
      frame: NSRect(x: 0, y: 0, width: 600, height: 300),
      session: session,
      rendering: nil,
      clipboard: nil)
    let window = KeyableWindow(
      contentRect: view.frame,
      styleMask: .borderless,
      backing: .buffered,
      defer: false)
    window.isReleasedWhenClosed = false
    window.keyable = true
    window.contentView = view
    defer {
      view.detach()
      session.close()
      window.contentView = nil
      window.close()
    }
    #expect(window.makeFirstResponder(view))

    let cmdZ = try keyEvent("z", modifiers: [.command], windowNumber: window.windowNumber)
    let cmdK = try keyEvent("k", modifiers: [.command], windowNumber: window.windowNumber)

    #expect(TerminalEditMenu.isTextOnlyKey(cmdZ))
    #expect(!TerminalEditMenu.isTextOnlyKey(cmdK))
    #expect(view.performKeyEquivalent(with: cmdZ))
    #expect(!view.performKeyEquivalent(with: cmdK))

    var seenKeys: [String] = []
    view.shouldHandleKeyEquivalent = { event in
      let key = event.charactersIgnoringModifiers ?? ""
      seenKeys.append(key)
      return key == "k"
    }
    #expect(!view.performKeyEquivalent(with: cmdZ))
    #expect(view.performKeyEquivalent(with: cmdK))
    #expect(seenKeys == ["z", "k"])
  }
}
#endif
