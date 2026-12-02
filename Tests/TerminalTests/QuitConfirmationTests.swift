import AppKit
import Testing

@testable import TerminalApp

@Suite(.serialized) @MainActor struct QuitConfirmationTests {
  @Test func alertOffersQuitWindowAndCancel() {
    _ = NSApplication.shared
    let alert = QuitConfirmation.makeAlert()
    #expect(alert.buttons.map(\.title) == ["Quit Window", "Cancel"])
    #expect(alert.messageText == "Quit this terminal window?")
    #expect(alert.informativeText.contains("ends the programs"))
    #expect(alert.window.accessibilityIdentifier() == QuitConfirmation.accessibilityIdentifier)
  }

  private final class CloseTrackingWindow: NSWindow {
    var closeRequests = 0

    override func performClose(_ sender: Any?) { closeRequests += 1 }
  }

  @Test func preferenceOffClosesTheWindowWithoutAsking() {
    _ = NSApplication.shared
    let window = CloseTrackingWindow()
    var presented = 0
    QuitConfirmation.close(
      window: window, confirmBeforeQuit: false,
      present: { _, _, _ in presented += 1 })
    #expect(presented == 0)
    #expect(window.closeRequests == 1)
  }

  @Test func confirmationClosesOnlyTheWindowThatPrompted() throws {
    _ = NSApplication.shared
    let otherWindow = CloseTrackingWindow()
    let target = CloseTrackingWindow()
    var handler: ((NSApplication.ModalResponse) -> Void)?
    let present:
      @MainActor (NSAlert, NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void =
        { _, window, completion in
          #expect(window === target)
          handler = completion
        }

    QuitConfirmation.close(window: target, confirmBeforeQuit: true, present: present)
    #expect(target.closeRequests == 0)
    let cancel = try #require(handler)
    cancel(.alertSecondButtonReturn)
    #expect(target.closeRequests == 0)

    handler = nil
    QuitConfirmation.close(window: target, confirmBeforeQuit: true, present: present)
    let confirm = try #require(handler)
    confirm(.alertFirstButtonReturn)
    #expect(target.closeRequests == 1)
    #expect(otherWindow.closeRequests == 0)
  }

  @Test func preferenceRoundTripsAndDefaultsToOn() {
    let defaults = MemoryDefaults()
    #expect(TerminalPreferences.load(from: defaults).confirmBeforeQuit)
    var preferences = TerminalPreferences.load(from: defaults)
    preferences.confirmBeforeQuit = false
    preferences.save(to: defaults)
    #expect(defaults.object(forKey: "confirmBeforeQuit") as? Bool == false)
    #expect(!TerminalPreferences.load(from: defaults).confirmBeforeQuit)
    // Saving the default writes nothing, so the default can still change.
    let fresh = MemoryDefaults()
    TerminalPreferences.load(from: fresh).save(to: fresh)
    #expect(fresh.object(forKey: "confirmBeforeQuit") == nil)
  }

  @Test func quitMenuItemUsesTheGuard() {
    _ = NSApplication.shared
    let bar = MainMenu.build(
      delegate: nil, tabNavigation: TerminalTabNavigation { nil }, configuration: .standard
    ).bar
    func items(_ menu: NSMenu) -> [NSMenuItem] {
      menu.items.flatMap { [$0] + ($0.submenu.map(items) ?? []) }
    }
    let quit = items(bar).first {
      $0.keyEquivalent == "q" && $0.keyEquivalentModifierMask == .command
    }
    #expect(quit?.title == "Quit Window")
    #expect(quit?.action == #selector(AppDelegate.quit(_:)))
  }
}
