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

  static func applicationAlert(minutes: Int) -> NSAlert {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Quit Helge Terminal?"
    if minutes > 0 {
      let duration = minutes == 1 ? "1 minute" : "\(minutes) minutes"
      alert.informativeText = "Quitting closes all windows. Running sessions will stay available for \(duration)."
    } else {
      alert.informativeText = "Quitting closes all windows and ends the programs running in them."
    }
    alert.addButton(withTitle: "Quit")
    alert.addButton(withTitle: "Cancel")
    return alert
  }

  static func resumeAlert() -> NSAlert {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Your terminal sessions are still running"
    alert.informativeText = "Resume your previous windows and tabs, or end those sessions and start fresh."
    alert.addButton(withTitle: "Resume Sessions")
    alert.addButton(withTitle: "Start Fresh")
    return alert
  }

  static func present(_ alert: NSAlert, on window: NSWindow?,
                      completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
    if let window {
      alert.beginSheetModal(for: window, completionHandler: completion)
    } else {
      completion(alert.runModal())
    }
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
      guard response == .alertFirstButtonReturn else { return }
      // AppKit ignores performClose while the sheet is still dismissing.
      DispatchQueue.main.async { [weak window] in window?.performClose(nil) }
    }
  }
}
