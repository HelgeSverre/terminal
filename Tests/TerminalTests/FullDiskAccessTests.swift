import AppKit
import Testing
@testable import TerminalApp

@Suite struct FullDiskAccessTests {
  @Test func shouldPromptOnlyOnPlainSignedReleaseWithoutAccess() {
    func shouldPrompt(
      arguments: [String] = ["Terminal"],
      bundleID: String? = "no.helgesverre.terminal",
      signedForRelease: Bool = true,
      alreadyPrompted: Bool = false,
      isGranted: Bool = false
    ) -> Bool {
      FullDiskAccess.shouldPrompt(
        arguments: arguments,
        bundleIdentifier: bundleID,
        signedForRelease: signedForRelease,
        alreadyPrompted: alreadyPrompted,
        isGranted: isGranted
      )
    }

    #expect(shouldPrompt())
    #expect(!shouldPrompt(alreadyPrompted: true), "prompt is strictly one-time")
    #expect(!shouldPrompt(isGranted: true), "already has Full Disk Access")
    #expect(!shouldPrompt(signedForRelease: false), "ad-hoc local builds do not prompt")
    #expect(!shouldPrompt(bundleID: "no.helgesverre.terminal.automation-fixture"), "fixture bundles do not prompt")
    #expect(!shouldPrompt(bundleID: nil))
    #expect(!shouldPrompt(arguments: ["Terminal", "--background"]), "background runs do not prompt")
    #expect(!shouldPrompt(arguments: ["Terminal", "--execute", "/bin/sh"]), "command runs do not prompt")
    #expect(!shouldPrompt(arguments: ["Terminal", "--self-test", "report.json"]), "smoke runs do not prompt")
  }

  @Test func probeStopsOnFirstExistingResultAndFallsBackPastMissing() {
    var visited: [String] = []
    let granted = FullDiskAccess.probe(paths: ["/missing/TCC.db", "/present/TCC.db"]) { path in
      visited.append(path)
      return path == "/missing/TCC.db" ? .missing : .granted
    }
    #expect(granted)
    #expect(visited == ["/missing/TCC.db", "/present/TCC.db"])

    visited = []
    let denied = FullDiskAccess.probe(paths: ["/denied/TCC.db", "/other/TCC.db"]) { path in
      visited.append(path)
      return path == "/denied/TCC.db" ? .denied : .granted
    }
    #expect(!denied)
    #expect(visited == ["/denied/TCC.db"], "a denied existing file does not fall through")

    let allMissing = FullDiskAccess.probe(paths: ["/a", "/b"]) { _ in .missing }
    #expect(!allMissing)
  }

  @Test @MainActor func alertAndSettingsURLAreConfigured() {
    _ = NSApplication.shared
    #expect(FullDiskAccess.settingsURL.absoluteString == "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
    let alert = FullDiskAccess.makeAlert()
    #expect(alert.buttons.map(\.title) == ["Open System Settings", "Not Now"])
    #expect(alert.messageText.contains("Full Disk Access"))
  }
}
