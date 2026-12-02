import AppKit
import Testing

@testable import TerminalApp

@Suite(.serialized) @MainActor struct QuitConfirmationTests {
  @Test func alertOffersQuitAndCancel() {
    _ = NSApplication.shared
    let alert = QuitConfirmation.makeAlert()
    #expect(alert.buttons.map(\.title) == ["Quit", "Cancel"])
    #expect(alert.messageText == "Quit Helge Terminal?")
    #expect(alert.informativeText.contains("ends the programs"))
    #expect(alert.window.accessibilityIdentifier() == QuitConfirmation.accessibilityIdentifier)
  }

  @Test func preferenceOffQuitsWithoutAsking() {
    var presented = 0
    var answer: Bool?
    QuitConfirmation.confirm(
      window: nil, confirmBeforeQuit: false,
      present: { _, _, _ in presented += 1 },
      completion: { answer = $0 })
    #expect(presented == 0)
    #expect(answer == true)
  }

  @Test func onlyTheFirstButtonConfirms() {
    var handler: ((NSApplication.ModalResponse) -> Void)?
    var presented = 0
    var answer: Bool?
    let present:
      @MainActor (NSAlert, NSWindow?, @escaping (NSApplication.ModalResponse) -> Void) -> Void =
        { _, _, completion in
          presented += 1
          handler = completion
        }
    QuitConfirmation.confirm(window: nil, confirmBeforeQuit: true, present: present) { answer = $0 }
    #expect(presented == 1 && answer == nil)
    handler?(.alertSecondButtonReturn)
    #expect(answer == false)

    answer = nil
    QuitConfirmation.confirm(window: nil, confirmBeforeQuit: true, present: present) { answer = $0 }
    handler?(.alertFirstButtonReturn)
    #expect(answer == true)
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
    #expect(quit?.action == #selector(AppDelegate.quit(_:)))
  }
}
