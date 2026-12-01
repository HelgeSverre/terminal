import AppKit
import Darwin

/// Checks macOS Full Disk Access (`kTCCServiceSystemPolicyAllFiles`), offers a
/// one-time prompt on launch, and opens the corresponding System Settings pane.
///
/// macOS does not show a system consent dialog for Full Disk Access; without it,
/// child processes that touch another app's container trigger recurring
/// session-scoped "access data from other apps" prompts instead.
@MainActor enum FullDiskAccess {
  enum ProbeResult { case granted, denied, missing }

  static let promptedKey = "fullDiskAccessPrompted"
  static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
  nonisolated private static let releaseBundleIdentifier = "no.helgesverre.terminal"

  /// Probes whether this process can read a Full Disk Access–protected path.
  /// Opening `TCC.db` fails silently with `EPERM`/`EACCES` when access is
  /// absent and never triggers a system permission prompt.
  nonisolated static var isGranted: Bool {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return probe(paths: [
      home + "/Library/Application Support/com.apple.TCC/TCC.db",
      "/Library/Application Support/com.apple.TCC/TCC.db",
    ])
  }

  nonisolated static func probe(
    paths: [String],
    check: (String) -> ProbeResult = defaultProbe
  ) -> Bool {
    for path in paths {
      switch check(path) {
      case .granted: return true
      case .denied: return false
      case .missing: continue
      }
    }
    return false
  }

  nonisolated private static func defaultProbe(_ path: String) -> ProbeResult {
    let fd = Darwin.open(path, O_RDONLY)
    if fd >= 0 {
      Darwin.close(fd)
      return .granted
    }
    return errno == ENOENT ? .missing : .denied
  }

  /// Whether this launch should show the one-time Full Disk Access prompt.
  nonisolated static func shouldPrompt(
    arguments: [String],
    bundleIdentifier: String?,
    signedForRelease: Bool,
    alreadyPrompted: Bool,
    isGranted: Bool
  ) -> Bool {
    arguments.count <= 1
      && bundleIdentifier == releaseBundleIdentifier
      && signedForRelease
      && !alreadyPrompted
      && !isGranted
  }

  static func openSystemSettings() {
    NSWorkspace.shared.open(settingsURL)
  }

  /// Shows the one-time Full Disk Access prompt attached to `window` (or as a
  /// standalone alert if none is available) when this is an ordinary launch of
  /// a signed release without Full Disk Access.
  static func promptOnLaunchIfNeeded(
    window: NSWindow?,
    defaults: UserDefaults = .standard,
    isGranted: Bool = isGranted,
    openSettings: @escaping @MainActor () -> Void = { openSystemSettings() }
  ) {
    #if TERMINAL_DIAGNOSTICS
    if UpdateRehearsal.current != nil { return }
    #endif
    guard shouldPrompt(
      arguments: CommandLine.arguments,
      bundleIdentifier: Bundle.main.bundleIdentifier,
      signedForRelease: Updates.isSignedForRelease,
      alreadyPrompted: defaults.bool(forKey: promptedKey),
      isGranted: isGranted
    ) else { return }

    // Record before presenting so the prompt is strictly one-time even if the
    // app is quit while the sheet is open.
    defaults.set(true, forKey: promptedKey)

    let alert = makeAlert()
    let handle: (NSApplication.ModalResponse) -> Void = { response in
      if response == .alertFirstButtonReturn { openSettings() }
    }
    if let window {
      alert.beginSheetModal(for: window, completionHandler: handle)
    } else {
      handle(alert.runModal())
    }
  }

  static func makeAlert() -> NSAlert {
    let alert = NSAlert()
    alert.alertStyle = .informational
    alert.messageText = "Allow Full Disk Access?"
    alert.informativeText =
      "Without Full Disk Access, macOS repeatedly asks to access data from other apps when shells or tools run in the terminal.\n\n"
      + "Enable Helge Terminal in System Settings → Privacy & Security → Full Disk Access, then restart the app."
    alert.addButton(withTitle: "Open System Settings")
    alert.addButton(withTitle: "Not Now")
    return alert
  }
}
