import AppKit

/// The guard between Command-Q and `NSApplication.terminate(_:)`.
///
/// Command-Q is the quit path a hand can take by accident, so the menu item
/// asks here first. Other termination paths (closing the last window, session
/// handoff, updates and Apple events) are unchanged.
@MainActor enum QuitConfirmation {
  static let accessibilityIdentifier = "no.helgesverre.terminal.quit-confirmation"

  static func makeAlert() -> NSAlert {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Quit Helge Terminal?"
    alert.informativeText =
      "Quitting closes all windows and ends the programs running in them."
    alert.addButton(withTitle: "Quit")
    alert.addButton(withTitle: "Cancel")
    alert.window.setAccessibilityIdentifier(accessibilityIdentifier)
    return alert
  }

  /// Calls `completion` with whether the app should quit. With the preference
  /// off there is nothing to confirm, so the answer is immediately yes.
  static func confirm(
    window: NSWindow?,
    confirmBeforeQuit: Bool,
    present:
      @MainActor (NSAlert, NSWindow?, @escaping (NSApplication.ModalResponse) -> Void) -> Void =
      presentAlert,
    completion: @MainActor @escaping (Bool) -> Void
  ) {
    guard confirmBeforeQuit else {
      completion(true)
      return
    }
    let alert = makeAlert()
    present(alert, window) { response in
      completion(response == .alertFirstButtonReturn)
    }
  }

  private static func presentAlert(
    _ alert: NSAlert,
    _ window: NSWindow?,
    completion: @escaping (NSApplication.ModalResponse) -> Void
  ) {
    if let window {
      alert.beginSheetModal(for: window, completionHandler: completion)
    } else {
      completion(alert.runModal())
    }
  }
}
