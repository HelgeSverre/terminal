import AppKit

/// Confirms Command-Q against the terminal window that received it.
@MainActor enum QuitConfirmation {
  static let accessibilityIdentifier = "no.helgesverre.terminal.quit-confirmation"

  static func makeAlert() -> NSAlert {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Quit this terminal window?"
    alert.informativeText = "Closing this window ends the programs running in it."
    alert.addButton(withTitle: "Quit Window")
    alert.addButton(withTitle: "Cancel")
    alert.window.setAccessibilityIdentifier(accessibilityIdentifier)
    return alert
  }

  static func close(
    window: NSWindow,
    confirmBeforeQuit: Bool,
    present: @MainActor (NSAlert, NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void =
      { alert, window, completion in alert.beginSheetModal(for: window, completionHandler: completion) }
  ) {
    guard window.attachedSheet == nil else { return }
    guard confirmBeforeQuit else {
      window.performClose(nil)
      return
    }
    present(makeAlert(), window) { [weak window] response in
      if response == .alertFirstButtonReturn { window?.performClose(nil) }
    }
  }
}
