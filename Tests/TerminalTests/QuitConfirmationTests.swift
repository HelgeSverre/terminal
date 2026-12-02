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

  @Test func confirmationClosesOnlyTheWindowThatPrompted() async throws {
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
    #expect(await TestEnvironment.wait { target.closeRequests == 1 })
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

  @Test func appQuitAlertsExplainRetentionAndStartFresh() {
    _ = NSApplication.shared
    let retained = QuitConfirmation.applicationAlert(minutes: 10)
    #expect(retained.informativeText.contains("10 minutes"))
    let off = QuitConfirmation.applicationAlert(minutes: 0)
    #expect(off.informativeText.contains("ends the programs"))
    let resume = QuitConfirmation.resumeAlert()
    #expect(resume.buttons.map(\.title) == ["Resume Sessions", "Start Fresh"])
    #expect(resume.informativeText.contains("end those sessions"))
  }

  @Test func quitRetentionIsIndependentOfConfirmation() {
    let defaults = MemoryDefaults()
    var preferences = TerminalPreferences.load(from: defaults)
    #expect(preferences.quitRetentionMinutes == 10)
    preferences.confirmBeforeQuit = false
    preferences.quitRetentionMinutes = 23
    preferences.save(to: defaults)
    #expect(TerminalPreferences.load(from: defaults).quitRetentionMinutes == 23)
    preferences.quitRetentionMinutes = 0
    preferences.save(to: defaults)
    #expect(TerminalPreferences.load(from: defaults).quitRetentionMinutes == 0)
    #expect(!TerminalPreferences.load(from: defaults).confirmBeforeQuit)
  }

  @Test func onlyInteractiveLaunchesOfferRetainedSessions() {
    #expect(QuitHandoff.allowsPrompt(arguments: ["Terminal"]))
    #expect(QuitHandoff.allowsPrompt(arguments: ["Terminal", "--state-directory", "/private/state"]))
    #expect(!QuitHandoff.allowsPrompt(arguments: ["Terminal", "--execute", "/bin/sh"]))
    #expect(!QuitHandoff.allowsPrompt(arguments: ["Terminal", "--background"]))
    #expect(!QuitHandoff.allowsPrompt(arguments: ["Terminal", "/tmp/file.terminal"]))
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
    let appQuit = items(bar).first { $0.action == #selector(AppDelegate.quitApplication(_:)) }
    #expect(appQuit?.keyEquivalent == "")
  }
}
